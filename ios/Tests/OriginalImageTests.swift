// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

final class OriginalImageTests: XCTestCase {
    private struct LegacyAttachment: Codable {
        let kind: AttachmentKind
        let id: UUID
        let name: String
        let key: Data
        let byteCount: Int
    }

    private func draft() throws -> AttachmentDraft {
        let original = try OriginalImageDraft(name: "拍摄原图.heic", bytes: Data([0, 255, 0, 1, 7]))
        return try AttachmentDraft(kind: .image, name: "预览.jpg", bytes: Data([10, 20, 30]), original: original,
                                   previewDimensions: .init(width: 75, height: 150))
    }

    private func prepare(_ draft: AttachmentDraft, includeOriginal: Bool = true) throws -> (ChatAttachment, [UUID: Data]) {
        var ciphertexts: [UUID: Data] = [:]
        let message = try draft.seal(includeOriginal: includeOriginal) { ciphertexts[$0.id] = $1 }
        return (message, ciphertexts)
    }

    func testLegacyClientOpensPreviewAndNewClientRestoresBothIndependentResources() throws {
        let draft = try draft()
        let (ref, parts) = try prepare(draft)
        let json = try JSONEncoder().encode(ref)
        let legacy = try JSONDecoder().decode(LegacyAttachment.self, from: json)
        let sealed = try XCTUnwrap(parts[legacy.id])
        let oldBytes = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: SymmetricKey(data: legacy.key),
                                        authenticating: Data(legacy.id.wire.utf8))
        XCTAssertEqual(legacy.name, draft.name)
        XCTAssertEqual(legacy.kind, .image)
        XCTAssertEqual(oldBytes, draft.bytes)
        let oldMessage = try JSONDecoder().decode(ChatAttachment.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(oldMessage.original)
        XCTAssertNil(oldMessage.previewDimensions)
        XCTAssertEqual(oldMessage.primary, ref.primary)

        let restored = try JSONDecoder().decode(ChatAttachment.self, from: json)
        let source = try XCTUnwrap(restored.original)
        let original = try XCTUnwrap(draft.original)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(restored, ref)
        XCTAssertEqual(restored.previewDimensions, ImagePreviewDimensions(width: 75, height: 150))
        XCTAssertEqual(source.name, original.name)
        XCTAssertEqual(source.byteCount, original.bytes.count)
        XCTAssertEqual(try source.open(XCTUnwrap(parts[source.id])), original.bytes)
        XCTAssertNotEqual(source.id, ref.id)
        XCTAssertNotEqual(source.cacheTag, ref.cacheTag)
        XCTAssertThrowsError(try ref.open(XCTUnwrap(parts[source.id])))
        XCTAssertThrowsError(try source.open(sealed))
    }

    func testInvalidOrIncompleteDimensionsFallBackWithoutLosingTheAttachment() throws {
        let (ref, _) = try prepare(draft(), includeOriginal: false)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ref)) as? [String: Any])
        let malformed: [(Any?, Any?)] = [(0, 10), (1, 2049), ("huge", 1), (24, nil)]
        for (width, height) in malformed {
            var fields = encoded
            fields["previewWidth"] = width
            fields["previewHeight"] = height
            let decoded = try JSONDecoder().decode(ChatAttachment.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertNil(decoded.previewDimensions)
            XCTAssertEqual(decoded.primary, ref.primary)
        }
    }

    func testManifestRejectsMixedKindsReusedIDsOrKeysAndOriginalOnTimedMessages() throws {
        let draft = try draft()
        let (dual, _) = try prepare(draft)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(dual)) as? [String: Any])
        let source = try XCTUnwrap(json["original"] as? [String: Any])
        for key in ["id", "key"] {
            var duplicate = source
            duplicate[key] = json[key]
            json["original"] = duplicate
            XCTAssertThrowsError(try JSONDecoder().decode(ChatAttachment.self, from: JSONSerialization.data(withJSONObject: json)))
        }
        json["original"] = source
        json["kind"] = "file"
        XCTAssertThrowsError(try JSONDecoder().decode(ChatAttachment.self, from: JSONSerialization.data(withJSONObject: json)))

        let timed = AttachmentOffer(attachment: dual, burnDuration: .thirtySeconds, group: nil)
        XCTAssertThrowsError(try MessageContent(sender: UUID(), recipient: UUID(), body: .attachment(timed)))
        let (previewOnly, ciphertexts) = try prepare(draft, includeOriginal: false)
        XCTAssertEqual(ciphertexts.count, 1)
        XCTAssertNil(previewOnly.original)
        let valid = try MessageContent(sender: UUID(), recipient: UUID(),
            body: .attachment(AttachmentOffer(attachment: previewOnly, burnDuration: .thirtySeconds, group: nil)))
        XCTAssertEqual(try JSONDecoder().decode(MessageContent.self, from: JSONEncoder().encode(valid)).body, valid.body)
        XCTAssertThrowsError(try AttachmentDraft(kind: .file, name: "file", bytes: Data(), original: draft.original))
        XCTAssertThrowsError(try OriginalImageDraft(name: "../secret", bytes: Data()))
        XCTAssertThrowsError(try OriginalImageDraft(name: "large.jpg", bytes: Data(count: AttachmentDraft.maxBytes + 1)))
    }

    @MainActor
    func testPreviewPrefetchLeavesOriginalOnServerThenExplicitDownloadUsesSameAccessAndBothFilesArePruned() async throws {
        let draft = try draft()
        let (ref, ciphertexts) = try prepare(draft)
        let original = try XCTUnwrap(ref.original)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        var requested: [UUID] = []
        var duringRequest: (() async throws -> Void)?
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { request in
                let path = try XCTUnwrap(request.url?.pathComponents)
                XCTAssertEqual(path.suffix(2), ["chunks", "0"])
                let id = try XCTUnwrap(UUID(uuidString: path[path.count - 3]))
                requested.append(id)
                try await duringRequest?()
                return try httpReply(200, XCTUnwrap(ciphertexts[id]))
            }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: Data([5]), blocked: false)
        state.server = URL(string: "https://unit.invalid")
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        state.contacts = [peer]
        state.messages = [ChatMessage(id: UUID(), peer: peer.id, outgoing: false, text: nil, status: .received,
                                      activityAtMs: milliseconds(), attachment: ref)]
        try model.save(state)
        await model.prefetchReceivedAttachments()
        let preview = try await model.attachmentBytes(ref)
        XCTAssertEqual(preview, draft.bytes)
        XCTAssertEqual(requested, [ref.id])
        XCTAssertFalse(vault.hasAttachment(tag: original.cacheTag))

        duringRequest = {
            state.contacts[0].blocked = true
            try model.save(state)
        }
        do { _ = try await model.originalImageBytes(ref); XCTFail("A revoked download returned original bytes") }
        catch AttachmentError.unavailable {}
        XCTAssertFalse(vault.hasAttachment(tag: original.cacheTag))

        duringRequest = nil
        state.contacts[0].blocked = false
        try model.save(state)
        let bytes = try await model.originalImageBytes(ref)
        let cached = try await model.originalImageBytes(ref)
        XCTAssertEqual(bytes, draft.original?.bytes)
        XCTAssertEqual(cached, bytes)
        XCTAssertEqual(requested, [ref.id, original.id, original.id])
        XCTAssertEqual(try vault.attachmentCiphertext(tag: original.cacheTag), ciphertexts[original.id])
        let row = try XCTUnwrap(state.messages.first)
        state.messages.removeAll()
        try model.save(state)
        XCTAssertFalse(vault.hasAttachment(tag: original.cacheTag))
        XCTAssertFalse(vault.hasAttachment(tag: ref.cacheTag))
        do { _ = try await model.originalImageBytes(ref); XCTFail("A deleted message returned its original") }
        catch AttachmentError.unavailable {}

        state.messages = [row]
        try model.save(state)
        let workspace = model.workspaceID
        duringRequest = { await model.switchService(to: "other.unit.invalid") }
        do { _ = try await model.originalImageBytes(ref); XCTFail("A previous service returned its original") }
        catch AttachmentError.unavailable {}
        catch is CancellationError {}
        duringRequest = nil
        XCTAssertNotEqual(model.workspaceID, workspace)
        XCTAssertFalse(vault.hasAttachment(tag: original.cacheTag))
    }

    func testGroupUsesOneMessageAndBothUploadsHoldEveryRecipientPacket() throws {
        let (ref, _) = try prepare(draft())
        var members = try (0..<3).map { _ in try Profile() }
        let contacts = try members.indices.map { i in
            let account = Account(accountId: UUID(), deviceId: UUID(), token: "device")
            members[i].account = account
            return Contact(accountId: account.accountId, deviceId: account.deviceId,
                           identityKey: try members[i].crypto.publicBundle().identity, blocked: false)
        }
        let group = GroupDescriptor(id: UUID(), title: "原图", ownerId: contacts[0].id, members: contacts.map(\.id))
        for i in members.indices {
            try members[i].installGroup(group)
            try members[i].setGroupContacts(contacts.filter { $0.id != contacts[i].id }, for: group.id)
        }
        let bundles = try Dictionary(uniqueKeysWithValues: (1...2).map { (contacts[$0].id, try members[$0].crypto.publicBundle()) })
        try members[0].queueGroupAttachment(ref, groupID: group.id, bundles: bundles, now: 1, burn: nil)
        let packets = members[0].outbox
        let uploads = try XCTUnwrap(members[0].attachmentUploads)
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(uploads.map(\.id), ref.resources.map(\.id))
        XCTAssertTrue(uploads.allSatisfy { $0.groupId == group.id && $0.packets == Set(packets.map(\.messageId)) })
        XCTAssertEqual(members[0].groups?.first?.messages.map(\.attachment), [ref])
        for i in 1...2 {
            let packet = try XCTUnwrap(packets.first { $0.recipientAccountId == contacts[i].id })
            let envelope = Incoming(sequence: 1, reference: UUID(), messageId: packet.messageId, senderAccountId: contacts[0].id,
                                    senderDeviceId: contacts[0].deviceId, expiresAtMs: packet.expiresAtMs,
                                    ciphertext: packet.ciphertext, groupId: group.id)
            try members[i].consume(envelope, now: 2)
            XCTAssertEqual(members[i].groups?.first?.messages.map(\.attachment), [ref])
            XCTAssertTrue(members[i].messages.isEmpty)
        }
    }

    @MainActor
    func testOriginalCountsTowardBatchLimitAndTimedSendNeverCachesOrQueuesIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try Vault(directory: folder, key: SymmetricKey(size: .bits256))
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { _ in throw URLError(.notConnectedToInternet) }
        })
        model.open()
        var profile = try XCTUnwrap(model.profile)
        let receiver = try ClientState().publicBundle()
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: receiver.identity, blocked: false)
        let sender = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        profile.account = sender
        profile.server = URL(string: "https://unit.invalid")
        profile.contacts = [peer]
        _ = try profile.crypto.prepare("establish", from: sender.accountId, to: peer.id, bundle: receiver)
        profile.bind(peer)
        try model.save(profile)
        let original = try OriginalImageDraft(name: "full.png", bytes: Data(count: AttachmentDraft.maxBytes))
        let large = try AttachmentDraft(kind: .image, name: "preview.jpg", bytes: Data([1]), original: original)
        XCTAssertEqual(large.totalByteCount, AttachmentDraft.maxBytes + 1)
        do { try await model.sendAttachments([large, large], to: .direct(peer.id), burnDuration: nil); XCTFail("Expected batch limit") }
        catch AttachmentError.batch {}
        XCTAssertTrue(model.profile?.outbox.isEmpty == true)
        await model.perform { try await model.sendAttachments([large, large], to: .direct(peer.id), burnDuration: .thirtySeconds) }
        let committed = try XCTUnwrap(vault.load())
        XCTAssertEqual(committed.messages.count, 2)
        XCTAssertTrue(committed.messages.allSatisfy { $0.burnDuration == .thirtySeconds && $0.attachment?.original == nil })
        XCTAssertEqual(committed.attachmentUploads?.count, 2)
        XCTAssertEqual(committed.attachmentCacheTags.count, 2)
    }

    @MainActor
    func testEitherIncompleteResourceHoldsTheManifestAcrossRestartWithoutReuploadingTheOther() async throws {
        try await checkInterruptedUpload(failOriginal: true)
        try await checkInterruptedUpload(failOriginal: false)
    }

    @MainActor
    private func checkInterruptedUpload(failOriginal: Bool) async throws {
        let draft = try draft()
        let (file, ciphertexts) = try prepare(draft)
        let original = try XCTUnwrap(file.original)
        var sender = try Profile(), receiver = try Profile()
        let from = Account(accountId: UUID(), deviceId: UUID(), token: "sender")
        let to = Account(accountId: UUID(), deviceId: UUID(), token: "recipient")
        sender.account = from
        receiver.account = to
        let peer = Contact(accountId: to.accountId, deviceId: to.deviceId, identityKey: try receiver.crypto.publicBundle().identity, blocked: false)
        receiver.contacts = [Contact(accountId: from.accountId, deviceId: from.deviceId, identityKey: try sender.crypto.publicBundle().identity, blocked: false)]
        sender.contacts = [peer]
        try sender.queueAttachment(file, to: peer, bundle: receiver.crypto.publicBundle(), now: 1, burn: nil)
        let manifest = try XCTUnwrap(sender.outbox.first)
        let pending = try XCTUnwrap(sender.attachmentUploads)
        XCTAssertEqual(pending.map(\.packets), [[manifest.messageId], [manifest.messageId]])
        let interrupted = failOriginal ? original.id : file.id
        var interruptUpload = true
        var blobs: [UUID: Data] = [:]
        var chunks: [UUID] = []
        var submitted: [Outgoing] = []
        let service = try Service(base: "https://unit.invalid") { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/api/contacts" { return try httpReply(200, JSONEncoder().encode([peer])) }
            if url.path.hasPrefix("/api/attachments/") {
                let id = try XCTUnwrap(UUID(uuidString: url.pathComponents[3]))
                if url.path.hasSuffix("/chunks/0") {
                    chunks.append(id)
                    if id == interrupted && interruptUpload { throw URLError(.networkConnectionLost) }
                    blobs[id] = try XCTUnwrap(request.httpBody)
                }
                return try httpReply(204, Data())
            }
            if url.path == "/api/mailbox/envelopes" && request.httpMethod == "POST" {
                XCTAssertEqual(blobs.count, 2)
                submitted.append(try JSONDecoder().decode(Outgoing.self, from: XCTUnwrap(request.httpBody)))
                return try httpReply(202, JSONSerialization.data(withJSONObject: [
                    "reference": manifest.messageId.wire, "expiresAtMs": manifest.expiresAtMs
                ]))
            }
            if url.path == "/api/mailbox/envelopes" {
                return try httpReply(200, Data(#"{"through":0,"nextAfter":0,"done":true,"envelopes":[]}"#.utf8))
            }
            if url.path.hasPrefix("/api/mailbox/outcomes/") {
                return try httpReply(200, JSONSerialization.data(withJSONObject: ["reference": manifest.messageId.wire, "status": "accepted"]))
            }
            throw ClientError.invalidEnvelope
        }
        let sync = MailboxSync(service: service, clock: { 2 }, readAttachment: { tag in
            file.resources.first(where: { $0.cacheTag == tag }).flatMap { ciphertexts[$0.id] }
        })
        do { try await sync.run(from: sender) { sender = $0 }; XCTFail("Expected interrupted upload") }
        catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertEqual(sender.pendingAttachmentPackets, [manifest.messageId])
        XCTAssertEqual(sender.attachmentUploads?.map(\.id), [interrupted])
        sender = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(sender))
        interruptUpload = false
        try await sync.run(from: sender) { sender = $0 }
        XCTAssertEqual(submitted, [manifest])
        XCTAssertEqual(chunks, [file.id, original.id, interrupted])
        XCTAssertTrue(sender.pendingAttachmentPackets.isEmpty)

        let envelope = Incoming(sequence: 1, reference: UUID(), messageId: manifest.messageId,
            senderAccountId: from.accountId, senderDeviceId: from.deviceId, expiresAtMs: manifest.expiresAtMs, ciphertext: manifest.ciphertext)
        try receiver.consume(envelope, now: 3)
        XCTAssertEqual(receiver.messages.count, 1)
        let received = try XCTUnwrap(receiver.messages.first?.attachment)
        XCTAssertEqual(try received.open(XCTUnwrap(blobs[received.id])), draft.bytes)
        XCTAssertEqual(try XCTUnwrap(received.original).open(XCTUnwrap(blobs[original.id])), draft.original?.bytes)
    }
    @MainActor
    func testCancellingOriginalStopsBeforeRequestingTheNextChunk() async throws {
        let raw = try OriginalImageDraft(name: "original.png", bytes: Data(repeating: 3, count: AttachmentUpload.chunkSize))
        let (photo, parts) = try prepare(AttachmentDraft(kind: .image, name: "preview.jpg", bytes: Data([5]), original: raw))
        let original = try XCTUnwrap(photo.original)
        let sealed = try XCTUnwrap(parts[original.id])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        var cancel: (() -> Void)?
        var chunks = [Int]()
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { request in
                let index = try XCTUnwrap(request.url.flatMap { Int($0.lastPathComponent) })
                chunks.append(index)
                cancel?()
                let offset = index * AttachmentUpload.chunkSize
                return try httpReply(200, sealed.subdata(in: offset..<min(offset + AttachmentUpload.chunkSize, sealed.count)))
            }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: Data([8]), blocked: false)
        state.contacts = [peer]
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "session")
        state.server = URL(string: "https://unit.invalid")
        state.messages = [ChatMessage(id: UUID(), peer: peer.id, outgoing: false, text: nil, status: .received, attachment: photo)]
        try model.save(state)
        let download = Task { try await model.originalImageBytes(photo) }
        cancel = { download.cancel() }
        do { _ = try await download.value; XCTFail("Cancelled download returned data") }
        catch is CancellationError {}
        XCTAssertEqual(chunks, [0])
        XCTAssertFalse(vault.hasAttachment(tag: original.cacheTag))
    }

}
