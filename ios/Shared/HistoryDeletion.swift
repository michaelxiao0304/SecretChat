// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

enum ChatDestination: Hashable {
    case direct(UUID)
    case group(UUID)
}

// A version identifies all direct messages written after the same deletion.
// Simultaneous deletes advance to the same version, without depending on either phone's clock.
struct HistoryDeletionState: Codable, Equatable {
    struct Request: Codable, Equatable {
        let packetID: UUID
        let expiresAtMs: Int64
    }
    let peerID: UUID
    let version: UInt64
    var pending: Request?
    var destination: ChatDestination { .direct(peerID) }
    var awaitingConfirmation: Bool { pending != nil }
}

extension Profile {
    func historyVersion(for destination: ChatDestination) -> UInt64? {
        guard case .direct(let id) = destination else { return nil }
        return historyDeletions?.first { $0.peerID == id }?.version
    }

    func canDeleteHistory(_ destination: ChatDestination) -> Bool {
        guard account != nil, case .direct(let peerID) = destination else { return false }
        return access(to: contacts.first { $0.id == peerID }) == .available
    }

    mutating func beginHistoryDeletion(_ destination: ChatDestination, bundle: PublicBundle? = nil,
                                       now: Int64) throws {
        guard let me = account?.accountId, case .direct(let id) = destination,
              let peer = contacts.first(where: { $0.id == id }) else { throw ContactAccess.missing }
        let access = access(forSending: peer)
        guard access == .available else { throw access }
        guard bundle == nil || bundle?.identity == peer.identityKey else { throw ClientError.changedContact }
        let old = historyVersion(for: destination) ?? 0
        guard old < UInt64.max - 1 else { throw ClientError.invalidEnvelope }
        let version = old + 1
        let packet = try crypto.prepare(.deleteHistory, from: me, to: id, bundle: bundle, historyVersion: version)
        bind(peer)
        clearDirectHistory(with: id, version: version)
        trackHistoryRequest(enqueue(packet, for: peer, now: now), version: version)
        Diagnostics.event(.mailbox, "history.clear.requested", .ok)
    }

    /// The contact, pinned identity, Signal ratchet and group messages survive a direct history clear.
    mutating func clearDirectHistory(with peer: UUID, version: UInt64) {
        messages.removeAll { $0.peer == peer }
        outbox.removeAll { $0.groupId == nil && $0.recipientAccountId == peer }
        attachmentUploads?.removeAll { $0.groupId == nil && $0.recipientAccountId == peer }
        var entries = historyDeletions ?? []
        entries.removeAll { $0.peerID == peer }
        entries.append(HistoryDeletionState(peerID: peer, version: version))
        historyDeletions = entries
        Diagnostics.event(.storage, "history.clear.applied", .ok)
    }

    private mutating func trackHistoryRequest(_ item: Outgoing, version: UInt64) {
        guard let index = historyDeletions?.firstIndex(where: { $0.peerID == item.recipientAccountId && $0.version == version })
        else { return }
        historyDeletions?[index].pending = .init(packetID: item.messageId, expiresAtMs: item.expiresAtMs)
    }

    mutating func confirmHistoryDeletion(from peer: UUID, version: UInt64) {
        guard let index = historyDeletions?.firstIndex(where: { $0.peerID == peer && $0.version == version }),
              let pending = historyDeletions?[index].pending else { return }
        outbox.removeAll { $0.groupId == nil && $0.recipientAccountId == peer && $0.messageId == pending.packetID }
        historyDeletions?[index].pending = nil
        Diagnostics.event(.mailbox, "history.clear.confirmed", .ok)
    }

    var nextHistoryRenewal: Int64? {
        (historyDeletions ?? []).compactMap { entry in
            canDeleteHistory(entry.destination) ? entry.pending?.expiresAtMs : nil
        }.min()
    }

    func needsHistoryDelivery(now: Int64) -> Bool {
        guard let historyDeletions else { return false }
        let pendingIDs = Set(historyDeletions.compactMap { $0.pending?.packetID })
        return outbox.contains { pendingIDs.contains($0.messageId) && canRetry($0) } || nextHistoryRenewal.map { $0 <= now } == true
    }

    /// An older client can acknowledge the envelope without understanding the deletion.
    /// Retrying after it upgrades reuses the version, so newer messages on either phone survive.
    mutating func retryHistoryDeletion(_ destination: ChatDestination, version: UInt64, now: Int64) throws -> Bool {
        guard let me = account?.accountId, case .direct(let id) = destination,
              let peer = contacts.first(where: { $0.id == id }) else { throw ContactAccess.missing }
        let access = access(forSending: peer)
        guard access == .available else { throw access }
        guard let record = historyDeletions?.first(where: { $0.peerID == id && $0.version == version }),
              let pending = record.pending else { return false }
        if pending.expiresAtMs > now && outbox.contains(where: { $0.messageId == pending.packetID }) { return false }
        let packet = try crypto.prepare(.deleteHistory, from: me, to: peer.id, historyVersion: version)
        outbox.removeAll { $0.recipientAccountId == id && $0.groupId == nil && $0.messageId == pending.packetID }
        trackHistoryRequest(enqueue(packet, for: peer, now: now), version: version)
        Diagnostics.event(.mailbox, "history.clear.renewed", .ok)
        return true
    }

    // A mailbox receipt only confirms transport. Renew the encrypted command if its lifetime elapsed
    // without an application-level receipt, including when the other phone upgrades after expiry.
    mutating func renewHistoryDeletions(now: Int64) throws -> Bool {
        var renewed = false
        for entry in historyDeletions ?? [] {
            guard let pending = entry.pending, pending.expiresAtMs <= now, canDeleteHistory(entry.destination) else { continue }
            if try retryHistoryDeletion(entry.destination, version: entry.version, now: now) { renewed = true }
        }
        return renewed
    }
}
