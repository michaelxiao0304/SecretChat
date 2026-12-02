// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

@MainActor
final class AttachmentDownloads {
    private var requests: [String: Task<Data, Error>] = [:]

    func fetch(_ ref: AttachmentResource, service: Service) async throws -> Data {
        let tag = ref.cacheTag
        if let request = requests[tag] { return try await request.value }
        let task = Task { try await service.downloadAttachment(ref) }
        requests[tag] = task
        defer {
            if requests[tag] == task { requests[tag] = nil }
        }
        return try await task.value
    }

    func cancelAll() {
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }
}

extension DeviceModel {
    /// Called through perform, which serializes changes to Signal sessions and the durable outbox.
    func sendAttachments(_ drafts: [AttachmentDraft], to destination: ChatDestination, burnDuration: BurnDuration?) async throws {
        guard (1...AttachmentDraft.maxCount).contains(drafts.count),
              drafts.reduce(0, { $0 + (burnDuration == nil ? $1.totalByteCount : $1.bytes.count) }) <= AttachmentDraft.maxBatchBytes else { throw AttachmentError.batch }
        guard let vault, var state = profile, state.account != nil else { throw ClientError.missingAccount }
        let origin = workspaceID
        let api = try service()
        let peers: [Contact]
        let groupID: UUID?
        switch destination {
        case .direct(let id):
            guard let peer = state.contacts.first(where: { $0.id == id }) else { throw ContactAccess.missing }
            let permission = state.access(forSending: peer)
            guard permission == .available else { throw permission }
            peers = [peer]
            groupID = nil
        case .group(let id):
            guard let group = state.groups?.first(where: { $0.id == id }) else { throw GroupActionError.missing }
            if group.contacts == nil { try state.setGroupContacts(try await api.groupContacts(id), for: id) }
            peers = try state.groupRecipients(id)
            groupID = id
        }
        var bundles: [UUID: PublicBundle] = [:]
        for peer in peers where !state.crypto.hasSession(with: peer.id) {
            bundles[peer.id] = try await api.bundle(for: peer, groupID: groupID)
        }
        guard origin == workspaceID else { throw AttachmentError.unavailable }
        do {
            for draft in drafts {
                try Task.checkCancellation()
                let ref = try draft.seal(includeOriginal: burnDuration == nil) { resource, ciphertext in
                    try vault.cacheAttachment(ciphertext, tag: resource.cacheTag)
                }
                if let groupID {
                    try state.queueGroupAttachment(ref, groupID: groupID, bundles: bundles, now: burnClock(), burn: burnDuration)
                } else if let peer = peers.first {
                    try state.queueAttachment(ref, to: peer, bundle: bundles[peer.id], now: burnClock(), burn: burnDuration)
                }
                bundles.removeAll()
            }
            try save(state)
        } catch {
            if let profile { vault.pruneAttachments(in: profile) }
            throw error
        }
        Diagnostics.event(.mailbox, "attachment.queued", .ok, count: drafts.count)
        await refresh()
    }

    /// Authenticate and cache the ciphertext before starting a recipient's reading timer.
    func prepareAttachment(_ ref: ChatAttachment) async throws {
        _ = try await verifiedAttachment(ref, resource: ref.primary, includeUnopened: true)
    }

    func attachmentBytes(_ ref: ChatAttachment) async throws -> Data {
        try await verifiedAttachment(ref, resource: ref.primary, includeUnopened: false)
    }

    func originalImageBytes(_ ref: ChatAttachment) async throws -> Data {
        guard let original = ref.original else { throw AttachmentError.unavailable }
        return try await verifiedAttachment(ref, resource: original, includeUnopened: false)
    }

    private func verifiedAttachment(_ ref: ChatAttachment, resource: AttachmentResource, includeUnopened: Bool) async throws -> Data {
        let origin = workspaceID
        func permitted() -> Bool {
            origin == workspaceID && profile?.permitsAttachment(ref, now: burnClock(), includeUnopened: includeUnopened,
                                                                original: resource.id != ref.id) == true
        }
        guard let vault, permitted() else { throw AttachmentError.unavailable }
        let tag = resource.cacheTag
        if let cached = try vault.attachmentCiphertext(tag: tag) {
            do { return try resource.open(cached) }
            catch { Diagnostics.failure(.storage, "attachment.cache.verify", error, phase: .retry) }
        }
        let api = try service()
        let stage: StaticString = resource.id == ref.id ? "attachment.download" : "attachment.original.download"
        return try await Diagnostics.span(.network, stage) {
            guard permitted() else { throw AttachmentError.unavailable }
            // A preview may be shared with prefetch. The explicit original download belongs to
            // its requesting view so cancelling it immediately stops the remaining HTTP chunks.
            let sealed: Data
            if resource.id == ref.id { sealed = try await attachmentDownloads.fetch(resource, service: api) }
            else { sealed = try await api.downloadAttachment(resource) }
            try Task.checkCancellation()
            guard permitted() else { throw AttachmentError.unavailable }
            let clear = try resource.open(sealed)
            try vault.cacheAttachment(sealed, tag: tag)
            return clear
        }
    }

    func prefetchReceivedAttachments() async {
        guard let profile, let vault, let me = profile.account?.accountId else { return }
        let origin = workspaceID
        let cutoff = burnClock() - 14 * 24 * 60 * 60 * 1000
        let direct = profile.messages.compactMap { row in
            !row.outgoing && (row.activityAtMs ?? 0) >= cutoff ? row.attachment : nil
        }
        let grouped = (profile.groups ?? []).flatMap { group in
            group.messages.compactMap { row in row.sender != me && row.activityAtMs >= cutoff ? row.attachment : nil }
        }
        for ref in (direct + grouped).reversed() {
            guard !Task.isCancelled, origin == workspaceID else { return }
            guard !vault.hasAttachment(tag: ref.cacheTag),
                  self.profile?.permitsAttachment(ref, now: burnClock(), includeUnopened: true) == true else { continue }
            do { try await prepareAttachment(ref) }
            catch let error as Service.Failure where [403,404,410].contains(error.status) { continue }
            catch { return } // Resume on the next foreground or mailbox change.
        }
    }
}
