// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

extension MailboxSync {
    /// The Signal manifest is eligible for delivery only after every encrypted chunk is durable on the service.
    func uploadAttachments(in state: inout Profile, deferredGroups: Set<UUID>, persist: (Profile) throws -> Void) async throws -> Error? {
        var firstFailure: Error?
        for upload in state.attachmentUploads ?? [] {
            let packets = state.outbox.filter { upload.packets.contains($0.messageId) }
            if packets.allSatisfy({ $0.expiresAtMs <= clock() }) {
                state.retireAttachmentUpload(upload)
                try persist(state)
                continue
            }
            if let id = upload.groupId, deferredGroups.contains(id) { continue }
            guard packets.allSatisfy({ state.canRetry($0) }) else { continue }
            let sealed: Data
            do {
                guard let bytes = try readAttachment(upload.cacheTag), bytes.count == upload.sealedCount else {
                    throw AttachmentError.unavailable
                }
                sealed = bytes
                try await service.reserveAttachment(upload)
            } catch {
                Diagnostics.failure(.mailbox, "attachment.reserve", error, phase: .retry)
                try state.recordUploadFailure(error, for: upload.id, persist: persist)
                firstFailure = firstFailure ?? error
                continue
            }
            for chunkIndex in upload.nextChunk..<upload.chunkCount {
                let start = chunkIndex * AttachmentUpload.chunkSize
                let end = min(start + AttachmentUpload.chunkSize, sealed.count)
                do {
                    try await service.putAttachmentChunk(sealed.subdata(in: start..<end), id: upload.id, index: chunkIndex)
                } catch {
                    Diagnostics.failure(.mailbox, "attachment.upload", error, phase: .retry)
                    try state.recordUploadFailure(error, for: upload.id, persist: persist)
                    firstFailure = firstFailure ?? error
                    break
                }
                guard let record = state.attachmentUploads?.firstIndex(where: { $0.id == upload.id }) else {
                    throw ClientError.invalidEnvelope
                }
                if chunkIndex + 1 == upload.chunkCount {
                    state.attachmentUploads?.remove(at: record)
                    Diagnostics.event(.mailbox, "attachment.upload", .ok, count: upload.chunkCount)
                } else {
                    state.attachmentUploads?[record].lastFailure = nil
                    state.attachmentUploads?[record].nextChunk = chunkIndex + 1
                }
                try persist(state)
            }
        }
        return firstFailure
    }
}

extension Profile {
    var pendingAttachmentPackets: Set<UUID> {
        (attachmentUploads ?? []).reduce(into: Set<UUID>()) { $0.formUnion($1.packets) }
    }

    fileprivate mutating func recordUploadFailure(_ error: Error, for id: UUID, persist: (Profile) throws -> Void) throws {
        let failure = AttachmentUploadFailure(error)
        guard let index = attachmentUploads?.firstIndex(where: { $0.id == id }),
              attachmentUploads?[index].lastFailure != failure else { return }
        attachmentUploads?[index].lastFailure = failure
        try persist(self)
    }

    fileprivate mutating func retireAttachmentUpload(_ upload: AttachmentUpload) {
        for packet in outbox where upload.packets.contains(packet.messageId) {
            if let group = packet.groupId {
                recordGroupDelivery(packet.messageId, in: group, status: .unconfirmed)
            } else if let index = messages.firstIndex(where: { $0.outgoing && $0.id == packet.messageId }) {
                messages[index].status = .unconfirmed
            }
        }
        outbox.removeAll { upload.packets.contains($0.messageId) }
        attachmentUploads?.removeAll { $0.id == upload.id }
    }
}
