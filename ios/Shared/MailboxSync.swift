// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

@MainActor
struct MailboxSync {
    let service: Service
    var clock: () -> Int64 = { milliseconds() }
    var readAttachment: (String) throws -> Data? = { _ in nil }

    func run(from initial: Profile, persist: (Profile) throws -> Void) async throws {
        var state = initial
        if state.purgeBurnMessages(now: clock()) { try persist(state) }
        let contacts = try await service.contacts()
        if state.contacts != contacts {
            state.contacts = contacts
            try persist(state)
        }
        Diagnostics.event(.mailbox, "directory.refresh", .ok, count: state.contacts.count)
        var directory = GroupDirectorySync(service: service)
        try await receive(into: &state, directory: &directory, persist: persist)
        try await acknowledge(in: &state, persist: persist)
        if try state.renewHistoryDeletions(now: clock()) { try persist(state) }
        let priorGroups = state.groups
        await directory.update(Set(state.outbox.compactMap(\.groupId)), in: &state)
        if priorGroups != state.groups { try persist(state) }
        let waiting = state.pendingAttachmentPackets
        try await submit(from: &state, deferredGroups: directory.deferred, eligible: { !waiting.contains($0) }, persist: persist)
        let uploadFailure = try await uploadAttachments(in: &state, deferredGroups: directory.deferred, persist: persist)
        let uploaded = waiting.subtracting(state.pendingAttachmentPackets)
        if !uploaded.isEmpty {
            try await submit(from: &state, deferredGroups: directory.deferred, eligible: uploaded.contains, persist: persist)
        }
        try await reconcile(in: &state, persist: persist)
        if let uploadFailure { throw uploadFailure }
    }

    private func receive(into state: inout Profile, directory: inout GroupDirectorySync, persist: (Profile) throws -> Void) async throws {
        let initialCursor = state.cursor
        let upgrading = state.groupMailboxVersion == nil
        if upgrading { state.cursor = 0; state.groupMailboxVersion = 1 }
        var boundary: Int64?
        let deferred = state.deferredGroupEnvelopes ?? []
        state.deferredGroupEnvelopes = nil
        await directory.update(Set(deferred.compactMap(\.groupId)), in: &state)
        for packet in deferred { try directory.consume(packet, into: &state, now: clock()) }
        repeat {
            let page = try await service.page(after: state.cursor, through: boundary)
            Diagnostics.event(.mailbox, "inbox.page", .ok, count: page.envelopes.count)
            boundary = page.through
            let now = clock()
            await directory.update(Set(page.envelopes.compactMap(\.groupId)), in: &state)
            for envelope in page.envelopes { try directory.consume(envelope, into: &state, now: now) }
            state.cursor = page.nextAfter
            if page.done { break }
        } while true
        // Publish only the complete snapshot, before issuing any acknowledgements.
        if upgrading || state.cursor != initialCursor || !deferred.isEmpty { try persist(state) }
        Diagnostics.event(.mailbox, "inbox.committed", .ok, count: state.acks.count)
    }

    private func acknowledge(in state: inout Profile, persist: (Profile) throws -> Void) async throws {
        for reference in state.acks {
            do { try await service.acknowledge(reference) }
            catch let failure as Service.Failure where [404, 410].contains(failure.status) {
                Diagnostics.failure(.mailbox, "ack.retired", failure, phase: .skip)
            }
            state.acks.remove(reference)
            try persist(state)
        }
    }

    private func submit(from state: inout Profile, deferredGroups: Set<UUID>, eligible: (UUID) -> Bool,
                        persist: (Profile) throws -> Void) async throws {
        for item in state.outbox where eligible(item.messageId) {
            if let id = item.groupId, deferredGroups.contains(id) { continue }
            let access = state.retryAccess(for: item)
            guard access == .available else {
                Diagnostics.event(.mailbox, "outbox.paused", .skip, reason: access.diagnosticReason)
                continue
            }
            do {
                let reference = try await service.submit(item)
                state.accept(item, reference: reference, now: clock())
            } catch let failure as Service.Failure where item.groupId != nil && [403,404].contains(failure.status) {
                Diagnostics.failure(.mailbox, "group.submit", failure, phase: .skip)
                continue
            } catch let failure as Service.Failure where failure.status == 409 {
                Diagnostics.failure(.mailbox, "outbox.conflict", failure, phase: .skip)
                continue
            } catch let failure as Service.Failure where failure.status == 400 && item.expiresAtMs <= clock() {
                state.outbox.removeAll { $0.messageId == item.messageId }
                if let group = item.groupId {
                    state.recordGroupDelivery(item.messageId, in: group, status: .unconfirmed)
                } else if let index = state.messages.firstIndex(where: { $0.outgoing && $0.id == item.messageId }) {
                    state.messages[index].status = .unconfirmed
                }
            }
            try persist(state)
        }
    }

    private func reconcile(in state: inout Profile, persist: (Profile) throws -> Void) async throws {
        for index in state.messages.indices where state.messages[index].status == .accepted {
            guard let ref = state.messages[index].reference else { continue }
            let outcome = try await deliveryStatus(ref)
            guard outcome != .accepted else { continue }
            state.messages[index].status = outcome
            try persist(state)
        }
        for group in state.groups ?? [] {
            let accepted = group.messages.flatMap { $0.deliveries ?? [] }.filter { $0.status == .accepted }
            for row in accepted {
                guard let reference = row.reference else { continue }
                let outcome = try await deliveryStatus(reference)
                if outcome != .accepted {
                    state.recordGroupDelivery(row.packetId, in: group.id, status: outcome)
                    try persist(state)
                }
            }
        }
    }

    private func deliveryStatus(_ ref: UUID) async throws -> Delivery {
        do { return try await service.outcome(ref) }
        catch let failure as Service.Failure where failure.status == 404 { return .unconfirmed }
    }
}

@MainActor
private struct GroupDirectorySync {
    let service: Service
    private(set) var deferred: Set<UUID> = []
    private var checked: Set<UUID> = []
    private var fetchedList: Bool?

    init(service: Service) { self.service = service }

    mutating func update(_ ids: Set<UUID>, in state: inout Profile) async {
        let newIDs = ids.subtracting(checked)
        guard !newIDs.isEmpty else { return }
        checked.formUnion(newIDs)
        if fetchedList == nil {
            do {
                try state.mergeGroups(await service.groups())
                fetchedList = true
            } catch {
                Diagnostics.failure(.mailbox, "group.directory", error, phase: .retry)
                fetchedList = false
            }
        }
        guard fetchedList == true else { deferred.formUnion(newIDs); return }
        for id in newIDs {
            guard state.groups?.first(where: { $0.id == id })?.descriptor != nil else { continue }
            do {
                try state.setGroupContacts(await service.groupContacts(id), for: id)
            } catch let failure as Service.Failure where [403,404].contains(failure.status) {
                try? state.setGroupContacts([], for: id)
            } catch {
                deferred.insert(id)
                Diagnostics.failure(.mailbox, "group.contacts", error, phase: .retry)
            }
        }
    }

    func consume(_ envelope: Incoming, into state: inout Profile, now: Int64) throws {
        if let id = envelope.groupId, deferred.contains(id), envelope.expiresAtMs > now {
            if state.deferredGroupEnvelopes == nil { state.deferredGroupEnvelopes = [] }
            if state.deferredGroupEnvelopes?.contains(where: { $0.reference == envelope.reference }) == false {
                state.deferredGroupEnvelopes?.append(envelope)
            }
        } else { try state.consume(envelope, now: now) }
    }
}
