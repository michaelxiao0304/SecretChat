// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class DeviceAttachmentTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testUnopenedBurnCachesOnlyCiphertextAndCannotReadUntilExplicitlyOpened() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let bytes = Data(repeating: 111, count: AttachmentUpload.chunkSize)
        let (ref, sealed) = try AttachmentDraft(kind: .file, name: "notes.txt", bytes: bytes).seal()
        var requests = [Int]()
        var now: Int64 = 100
        let model = DeviceModel(burnClock: { now }, openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { request in
                let index = try XCTUnwrap(request.url.flatMap { Int($0.lastPathComponent) })
                requests.append(index)
                let start = index * AttachmentUpload.chunkSize
                return try httpReply(200, sealed.subdata(in: start..<min(start + AttachmentUpload.chunkSize, sealed.count)))
            }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: Data([1]), blocked: false)
        let messageID = UUID()
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "local")
        state.server = URL(string: "https://example.test")
        state.contacts = [peer]
        state.messages = [ChatMessage(id: messageID, peer: peer.id, outgoing: false, text: nil, status: .received,
                                      burnDuration: .thirtySeconds, attachment: ref)]
        try model.save(state)
        try await model.prepareAttachment(ref)
        XCTAssertEqual(requests, [0, 1])
        XCTAssertEqual(try vault.attachmentCiphertext(tag: ref.cacheTag), sealed)
        do { _ = try await model.attachmentBytes(ref); XCTFail("An unopened attachment exposed its bytes") }
        catch AttachmentError.unavailable {}
        XCTAssertTrue(state.openBurnMessage(id: messageID, sender: peer.id, group: nil, now: now))
        try model.save(state)
        let opened = try await model.attachmentBytes(ref)
        XCTAssertEqual(opened, bytes)
        XCTAssertEqual(requests, [0, 1])
        now = 30_100
        model.purgeExpiredMessages()
        XCTAssertNil(try vault.attachmentCiphertext(tag: ref.cacheTag))
        do { _ = try await model.attachmentBytes(ref); XCTFail("An expired attachment was readable") }
        catch AttachmentError.unavailable {}
    }

    func testBatchIsCommittedOfflineInOrderWithIndependentlyDecryptableFiles() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { _ in throw URLError(.notConnectedToInternet) }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        let bundle = try ClientState().publicBundle()
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: bundle.identity, blocked: false)
        let me = UUID()
        state.account = Account(accountId: me, deviceId: UUID(), token: "local")
        state.server = URL(string: "https://example.test")
        state.contacts = [peer]
        _ = try state.crypto.prepare("existing session", from: me, to: peer.id, bundle: bundle)
        state.bind(peer)
        try model.save(state)
        let photo = try AttachmentDraft(kind: .image, name: "第一张.jpg", bytes: Data([1, 2, 3]))
        let emptyFile = try AttachmentDraft(kind: .file, name: "空.txt", bytes: Data())
        await model.perform { try await model.sendAttachments([photo, emptyFile], to: .direct(peer.id), burnDuration: nil) }
        let restored = try XCTUnwrap(vault.load())
        let attachments = restored.messages.compactMap(\.attachment)
        XCTAssertEqual(attachments.map(\.name), [photo.name, emptyFile.name])
        XCTAssertEqual(restored.attachmentUploads?.map(\.id), attachments.map(\.id))
        XCTAssertEqual(restored.outbox.map(\.messageId), restored.messages.map(\.id))
        for (draft, ref) in zip([photo, emptyFile], attachments) {
            let sealed = try XCTUnwrap(vault.attachmentCiphertext(tag: ref.cacheTag))
            XCTAssertNotEqual(sealed, draft.bytes)
            XCTAssertEqual(try ref.open(sealed), draft.bytes)
        }
    }

    func testContactBlockedDuringDownloadCannotRepopulateCacheOrReturnPlaintext() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let (ref, sealed) = try AttachmentDraft(kind: .file, name: "notes.txt", bytes: Data([42])).seal()
        var blockSender: (() throws -> Void)?
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { _ in
                try blockSender?()
                return try httpReply(200, sealed)
            }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: Data([1]), blocked: false)
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "local")
        state.server = URL(string: "https://example.test")
        state.contacts = [peer]
        state.messages = [ChatMessage(id: UUID(), peer: peer.id, outgoing: false, text: nil, status: .received, attachment: ref)]
        try model.save(state)
        blockSender = { [weak model] in
            state.contacts[0].blocked = true
            try model?.save(state)
        }
        do { _ = try await model.attachmentBytes(ref); XCTFail("Access was revoked while waiting for the service") }
        catch AttachmentError.unavailable {}
        XCTAssertNil(try vault.attachmentCiphertext(tag: ref.cacheTag))
    }

    func testSendValidatesBatchBeforeNetworkOrStorageWrites() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let model = DeviceModel(openVault: { vault }, makeService: { _, _ in
            XCTFail("Rejected drafts should never access the service")
            throw AttachmentError.unavailable
        })
        model.open()
        let draft = try AttachmentDraft(kind: .image, name: "photo.jpg", bytes: Data([42]))
        for batch in [[], Array(repeating: draft, count: 10)] {
            do { try await model.sendAttachments(batch, to: .direct(UUID()), burnDuration: nil); XCTFail("Invalid batch") }
            catch AttachmentError.batch {}
        }
        XCTAssertTrue(try XCTUnwrap(model.profile).outbox.isEmpty)
        XCTAssertTrue(try XCTUnwrap(model.profile).attachmentCacheTags.isEmpty)
    }
}
