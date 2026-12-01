// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class BurnWorkspaceTests: XCTestCase {
    private let first = URL(string: "https://a.example/chat")!
    private let second = URL(string: "https://b.example/chat")!

    func testUnreadBodyStaysOutOfListsAndOpenDeadlineSurvivesRelaunchAndStaleWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try Vault(directory: dir, key: SymmetricKey(size: .bits256))
        let sender = UUID(), directID = UUID(), groupID = UUID()
        var original = try Profile()
        original.server = first
        original.account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        original.messages = [ChatMessage(id: directID, peer: sender, outgoing: false, text: "私聊正文",
                                         status: .received, burnDuration: .thirtySeconds)]
        original.groups = [GroupConversation(id: sender, title: "一起出发", messages: [
            GroupChatMessage(id: groupID, sender: sender, text: "群聊正文", activityAtMs: 0, burnDuration: .fiveMinutes)
        ])]
        try vault.save(original)
        var now: Int64 = 100
        let model = DeviceModel(burnClock: { now }, openVault: { vault })
        model.open()
        XCTAssertEqual(model.profile?.conversationList.map(\.preview), ["阅后即焚消息", "阅后即焚消息"])
        XCTAssertNil(model.burnCleanupDeadlineMs)
        await model.openBurnMessage(id: directID, sender: sender, group: nil)
        XCTAssertEqual(try vault.load()?.messages.first?.burnDeadlineMs, 30_100)
        await model.openBurnMessage(id: groupID, sender: sender, group: sender)
        let stale = try XCTUnwrap(try vault.load())
        XCTAssertEqual(stale.groups?.first?.messages.first?.burnDeadlineMs, 300_100)
        XCTAssertEqual(stale.conversationList.map(\.preview), ["阅后即焚消息", "阅后即焚消息"])
        now = 30_100
        let restarted = DeviceModel(burnClock: { now }, openVault: { vault })
        restarted.open()
        XCTAssertEqual(restarted.profile?.messages.count, 0)
        XCTAssertEqual(try vault.load()?.messages.count, 0)
        try restarted.save(stale)
        XCTAssertEqual(try vault.load()?.messages.count, 0)
        XCTAssertEqual(restarted.burnCleanupDeadlineMs, 300_100)
        now = 300_100
        await restarted.waitForBurnDeadline(300_100)
        XCTAssertEqual(try vault.load()?.groups?.first?.messages.count, 0)
        XCTAssertNil(restarted.burnCleanupDeadlineMs)
    }

    func testPreferencesSeparateGroupDirectAndServerWhileInactiveHistoryStillExpires() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try Vault(directory: dir, key: SymmetricKey(size: .bits256))
        let id = UUID()
        var original = try Profile()
        original.server = first
        original.account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
        original.messages = [ChatMessage(id: UUID(), peer: id, outgoing: false, text: "切换服务后也到期",
                                         status: .received, burnDuration: .oneHour, burnDeadlineMs: 200)]
        try vault.save(original)
        var now: Int64 = 100
        let model = DeviceModel(burnClock: { now }, openVault: { vault })
        model.open()
        await model.setBurnDefault(.fiveMinutes, for: .direct(id))
        await model.setBurnDefault(.oneDay, for: .group(id))
        await model.switchService(to: second.absoluteString)
        XCTAssertNil(model.burnDefault(for: .direct(id)))
        XCTAssertNil(model.burnDefault(for: .group(id)))
        XCTAssertEqual(model.burnCleanupDeadlineMs, 200)
        now = 200
        await model.waitForBurnDeadline(200)
        XCTAssertEqual(try vault.load()?.messages.count, 0)
        await model.switchService(to: first.absoluteString)
        XCTAssertEqual(model.burnDefault(for: .direct(id)), .fiveMinutes)
        XCTAssertEqual(model.burnDefault(for: .group(id)), .oneDay)
        await model.setBurnDefault(nil, for: .direct(id))
        let reopened = DeviceModel(burnClock: { now }, openVault: { vault })
        reopened.open()
        XCTAssertNil(reopened.burnDefault(for: .direct(id)))
        XCTAssertEqual(reopened.burnDefault(for: .group(id)), .oneDay)
    }
}
