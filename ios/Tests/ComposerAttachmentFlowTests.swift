// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class ComposerAttachmentFlowTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func context() throws -> (DeviceModel, ChatDestination) {
        let vault = try Vault(directory: root, key: SymmetricKey(size: .bits256))
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { _ in throw URLError(.notConnectedToInternet) }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        let bundle = try ClientState().publicBundle()
        let contact = Contact(accountId: UUID(), deviceId: UUID(), identityKey: bundle.identity, blocked: false)
        let owner = UUID()
        state.account = Account(accountId: owner, deviceId: UUID(), token: "test")
        state.server = URL(string: "https://unit.invalid")
        state.contacts = [contact]
        _ = try state.crypto.prepare("已有会话", from: owner, to: contact.id, bundle: bundle)
        state.bind(contact)
        try model.save(state)
        return (model, .direct(contact.id))
    }

    func testPhotoPickerCompletionAfterSheetDismissesCommitsOrderedSelectionOnce() async throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let req = try XCTUnwrap(flow.begin(.photos(originals: true), to: chat, duration: nil, model: model))
        flow.picker = nil  // The system dismissed its sheet before delivering the delegate result.
        let drafts = try ["一.jpg", "二.jpg"].map { try AttachmentDraft(kind: .image, name: $0, bytes: Data([3])) }
        var commits = 0
        flow.selected(req, model: model, load: { include in XCTAssertTrue(include); return drafts }, committed: { commits += 1 })
        flow.selected(req, model: model, load: { _ in XCTFail("duplicate picker callback"); return drafts }, committed: { commits += 1 })
        await flow.work?.value
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(model.profile?.messages.compactMap { $0.attachment?.name }, ["一.jpg", "二.jpg"])
        XCTAssertEqual(flow.phase, .idle)
    }

    func testFileCanBeSentDuringAnotherOperationAndDoubleTapDoesNotResend() async throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let req = try XCTUnwrap(flow.begin(.file, to: chat, duration: nil, model: model))
        flow.picker = nil
        let file = try AttachmentDraft(kind: .file, name: "sample.bin", bytes: Data([0,255]))
        var commits = 0
        flow.selected(req, model: model, load: { _ in [file] }, committed: { commits += 1 })
        await flow.work?.value
        XCTAssertEqual(flow.phase, .fileReady)
        XCTAssertTrue(model.profile?.messages.isEmpty == true)
        await model.perform {
            flow.sendPrepared(model: model) { commits += 1 }
            flow.sendPrepared(model: model) { commits += 1 }
            await Task.yield()
            XCTAssertEqual(flow.phase, .sending)
        }
        await flow.work?.value
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(model.profile?.messages.compactMap { $0.attachment?.name }, ["sample.bin"])
    }

    func testCancelledOrSupersededSelectionDoesNotSendAndPickerErrorsAreVisible() throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let old = try XCTUnwrap(flow.begin(.file, to: chat, duration: nil, model: model))
        flow.picker = nil
        let current = try XCTUnwrap(flow.begin(.file, to: chat, duration: nil, model: model))
        flow.selected(old, model: model, load: { _ in XCTFail("stale callback"); return [] }, committed: {})
        flow.pickerFailed(current, error: AttachmentImportIssue.unreadable)
        guard case .failed(_, .reselect) = flow.phase else { return XCTFail("Missing file selection error") }
        XCTAssertTrue(model.profile?.outbox.isEmpty == true)
        flow.reset()
        let cancelled = try XCTUnwrap(flow.begin(.file, to: chat, duration: nil, model: model))
        flow.selected(cancelled, model: model, load: nil, committed: {})
        XCTAssertEqual(flow.phase, .idle)
    }

    func testOversizedOriginalOffersCompressedRetryWithoutReopeningPicker() async throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let request = try XCTUnwrap(flow.begin(.photos(originals: true), to: chat, duration: nil, model: model))
        var attempts = [Bool]()
        var committed = 0
        flow.selected(request, model: model, load: { include in
            attempts.append(include)
            if include { throw AttachmentImportIssue.originalTooLarge }
            return [try AttachmentDraft(kind: .image, name: "照片.jpg", bytes: Data([1]))]
        }, committed: { committed += 1 })
        await flow.work?.value
        guard case .failed(_, .compressed) = flow.phase else { return XCTFail("Missing compressed fallback") }
        XCTAssertTrue(model.profile?.messages.isEmpty == true)
        flow.sendCompressed(model: model) { committed += 1 }
        await flow.work?.value
        XCTAssertEqual(attempts, [true, false])
        XCTAssertEqual(committed, 1)
        XCTAssertEqual(model.profile?.messages.count, 1)
    }

    func testTimedPhotoOnlyLoadsPreviewAndKeepsTimer() async throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let request = try XCTUnwrap(flow.begin(.photos(originals: true), to: chat, duration: .thirtySeconds, model: model))
        flow.selected(request, model: model, load: { include in
            XCTAssertFalse(include)
            return [try AttachmentDraft(kind: .image, name: "照片.jpg", bytes: Data([1]))]
        }, committed: {})
        await flow.work?.value
        XCTAssertEqual(model.profile?.messages.first?.burnDuration, .thirtySeconds)
        XCTAssertNil(model.profile?.messages.first?.attachment?.original)
    }

    func testFileReadErrorAndUnsupportedTimedBinaryAreVisibleInComposer() async throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let unreadable = try XCTUnwrap(flow.begin(.file, to: chat, duration: nil, model: model))
        flow.selected(unreadable, model: model, load: { _ in throw AttachmentError.size }, committed: { XCTFail() })
        await flow.work?.value
        XCTAssertEqual(flow.phase, .failed(AttachmentError.size.localizedDescription, .reselect))
        flow.reset()
        let timed = try XCTUnwrap(flow.begin(.file, to: chat, duration: .thirtySeconds, model: model))
        flow.selected(timed, model: model, load: { _ in
            [try AttachmentDraft(kind: .file, name: "data", bytes: Data([0,255]))]
        }, committed: { XCTFail() })
        await flow.work?.value
        guard case .failed(let message, .reselect) = flow.phase else { return XCTFail("Missing format error") }
        XCTAssertTrue(message.contains("阅后即焚"))
        XCTAssertTrue(model.profile?.outbox.isEmpty == true)
    }

    func testClearedConversationCannotReceiveEarlierPreparedFile() async throws {
        let (model, chat) = try context()
        let flow = ComposerAttachmentFlow()
        let req = try XCTUnwrap(flow.begin(.file, to: chat, duration: nil, model: model))
        flow.selected(req, model: model, load: { _ in
            [try AttachmentDraft(kind: .file, name: "sample", bytes: Data([1]))]
        }, committed: { XCTFail() })
        await flow.work?.value
        var state = try XCTUnwrap(model.profile)
        guard case .direct(let peer) = chat else { return XCTFail() }
        state.clearDirectHistory(with: peer, version: 1)
        try model.save(state)
        flow.sendPrepared(model: model) { XCTFail() }
        await flow.work?.value
        guard case .failed(_, .reselect) = flow.phase else { return XCTFail("Stale draft retained") }
        XCTAssertTrue(model.profile?.messages.isEmpty == true)
    }
}
