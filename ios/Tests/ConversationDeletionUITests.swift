// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class ConversationDeletionUITests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func offlineDevice(_ vault: Vault) -> DeviceModel {
        DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { _ in throw URLError(.notConnectedToInternet) }
        })
    }

    func testChoosingConversationLeavesHistoryIntactAndOnlyConfirmationQueuesDeletion() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let model = offlineDevice(vault)
        model.open()
        var state = try XCTUnwrap(model.profile)
        state.server = URL(string: "https://service.invalid")
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        let bundle = try ClientState().publicBundle()
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: bundle.identity, blocked: false, nickname: "林声")
        state.contacts = [peer]
        let packet = try state.queue("旧消息", for: peer, bundle: bundle, now: milliseconds())
        try model.save(state)

        let row = try XCTUnwrap(model.profile?.conversationList.first)
        let choice = try XCTUnwrap(model.deletionTarget(for: row))
        XCTAssertEqual(choice.id, peer.id)
        XCTAssertTrue(choice.question.contains("林声"))
        XCTAssertTrue(choice.explanation.contains("上线"))
        XCTAssertTrue(choice.explanation.contains("支持"))
        XCTAssertEqual(try vault.load()?.messages.map(\.id), [packet.messageId])
        XCTAssertTrue(model.pendingHistoryConfirmations.isEmpty)

        await model.deleteConversation(choice)
        var saved = try XCTUnwrap(vault.load())
        XCTAssertTrue(saved.conversationList.isEmpty)
        XCTAssertEqual(saved.contacts.map(\.id), [peer.id])
        XCTAssertEqual(model.pendingHistoryConfirmations.map(\.title), ["林声"])
        let request = try XCTUnwrap(saved.outbox.first)
        saved.accept(request, reference: UUID())
        try model.save(saved)
        XCTAssertEqual(model.pendingHistoryConfirmations.map(\.id), [peer.id])

        let restarted = offlineDevice(vault)
        restarted.open()
        XCTAssertEqual(restarted.pendingHistoryConfirmations.map(\.id), [peer.id])
        var resumed = try XCTUnwrap(restarted.profile)
        _ = try resumed.queue("新消息", for: peer, bundle: nil, now: milliseconds())
        try restarted.save(resumed)
        XCTAssertEqual(restarted.profile?.conversationList.map(\.preview), ["新消息"])
        XCTAssertEqual(restarted.pendingHistoryConfirmations.map(\.id), [peer.id])
        // A confirmation captured from a different workspace cannot delete the new conversation.
        await restarted.deleteConversation(choice)
        XCTAssertEqual(try vault.load()?.conversationList.map(\.preview), ["新消息"])
        resumed.confirmHistoryDeletion(from: peer.id, version: try XCTUnwrap(resumed.historyVersion(for: .direct(peer.id))))
        try restarted.save(resumed)
        XCTAssertTrue(restarted.pendingHistoryConfirmations.isEmpty)
        XCTAssertEqual(restarted.profile?.conversationList.map(\.preview), ["新消息"])
    }

    func testGroupHasNoDeletionActionAndAStaleConfirmationCannotClearNewerDirectHistory() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let model = offlineDevice(vault)
        model.open()
        var state = try XCTUnwrap(model.profile)
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        state.server = URL(string: "https://service.invalid")
        let bundle = try ClientState().publicBundle()
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: bundle.identity, blocked: false)
        state.contacts = [peer]
        state.groups = [GroupConversation(id: peer.id, title: "同标识群聊", messages: [
            GroupChatMessage(id: UUID(), sender: peer.id, text: "群内消息", activityAtMs: 1)
        ])]
        _ = try state.queue("之前的记录", for: peer, bundle: bundle, now: 1)
        try model.save(state)
        let group = try XCTUnwrap(state.conversationList.first { $0.id == .group(peer.id) })
        XCTAssertNil(model.deletionTarget(for: group))
        let direct = try XCTUnwrap(state.conversationList.first { $0.id == .direct(peer.id) })
        let selection = try XCTUnwrap(model.deletionTarget(for: direct))
        // The other device has cleared the same conversation while the confirmation was visible.
        state.clearDirectHistory(with: peer.id, version: 1)
        _ = try state.queue("重新开始", for: peer, bundle: nil, now: 3)
        try model.save(state)
        await model.deleteConversation(selection)
        XCTAssertEqual(model.profile?.conversationList.map(\.preview), ["重新开始", "群内消息"])
        XCTAssertTrue(model.pendingHistoryConfirmations.isEmpty)
    }

    func testUnavailablePrekeysLeaveExistingHistoryIntactAndDoNotClaimARequestWasSent() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        var requests: [String] = []
        let model = DeviceModel(openVault: { vault }, makeService: { base, token in
            try Service(base: base, token: token) { request in
                requests.append(try XCTUnwrap(request.url?.path))
                throw URLError(.notConnectedToInternet)
            }
        })
        model.open()
        var state = try XCTUnwrap(model.profile)
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        state.server = URL(string: "https://service.invalid")
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: try ClientState().publicBundle().identity, blocked: false)
        state.contacts = [peer]
        state.messages = [ChatMessage(id: UUID(), peer: peer.id, outgoing: false, text: nil, status: .unreadable)]
        try model.save(state)
        let choice = try XCTUnwrap(model.deletionTarget(for: XCTUnwrap(state.conversationList.first)))
        await model.deleteConversation(choice)
        XCTAssertEqual(requests, ["/api/contacts/\(peer.id.wire)/prekeys"])
        XCTAssertNotNil(model.issue)
        XCTAssertEqual(try vault.load()?.messages.map(\.id), state.messages.map(\.id))
        XCTAssertTrue(model.pendingHistoryConfirmations.isEmpty)
    }
}
