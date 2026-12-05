// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

@MainActor
final class DemoSessionTests: XCTestCase {
    func testSeededDirectoryRealReceiptsAndOneReplyPerNewMessage() async throws {
        let session = try await DemoSession.start()
        defer { session.close() }
        let model = session.model
        let initial = try XCTUnwrap(model.profile)
        let me = try XCTUnwrap(initial.account?.accountId)
        let friend = try XCTUnwrap(initial.contacts.first { $0.nickname == "林夏" })
        XCTAssertEqual(Set(initial.contacts.compactMap(\.nickname)), ["林夏", "陈舟"])
        XCTAssertFalse(initial.messages.filter { $0.peer == friend.id && !$0.outgoing }.isEmpty)
        let api = try model.service()
        let requests = try await api.incomingRequests()
        let matches = try await api.users(named: "许宁")
        XCTAssertEqual(requests.map(\.nickname), ["周遥"])
        XCTAssertEqual(matches.map(\.nickname), ["许宁"])
        XCTAssertFalse(initial.contacts.contains { $0.id == matches.first?.id })
        let group = try XCTUnwrap(initial.groups?.first)
        XCTAssertEqual(group.title, "周末徒步")
        let checklist = try XCTUnwrap(group.messages.first { $0.sender != me && $0.attachment?.name == "徒步清单.txt" }?.attachment)
        let checklistBytes = try await model.attachmentBytes(checklist)
        XCTAssertTrue(String(decoding: checklistBytes, as: UTF8.self).contains("游客中心"))
        await session.synchronize()
        XCTAssertEqual(model.profile?.messages.count, initial.messages.count)
        XCTAssertEqual(model.profile?.groups?.first?.messages.count, group.messages.count)

        await model.perform { try await model.send("单聊测试", to: friend) }
        await model.perform { try await model.sendGroup("群聊测试", id: group.id) }
        await session.synchronize()
        let updated = try XCTUnwrap(model.profile)
        let rows = try XCTUnwrap(updated.groups?.first?.messages)
        XCTAssertEqual(updated.messages.last { $0.text == "单聊测试" }?.status, .received)
        XCTAssertEqual(updated.messages.filter { !$0.outgoing }.count, initial.messages.filter { !$0.outgoing }.count + 1)
        let sent = try XCTUnwrap(rows.first { $0.sender == me && $0.text == "群聊测试" })
        XCTAssertEqual(sent.deliveries?.map(\.status), [.received, .received])
        XCTAssertEqual(rows.filter { $0.sender != me }.count, group.messages.filter { $0.sender != me }.count + 1)
        await session.synchronize()
        XCTAssertEqual(model.profile?.messages.count, updated.messages.count)
        XCTAssertEqual(model.profile?.groups?.first?.messages.count, rows.count)
        var events: [DiagnosticRecord] = []
        await Diagnostics.$observer.withValue({ events.append($0) }) { await session.synchronize() }
        XCTAssertFalse(events.contains { $0.stage.description == "sync" })
    }

    func testRecallBurnAndDeletionNeverReplayOrQuotePrivateContent() async throws {
        let session = try await DemoSession.start()
        defer { session.close() }
        let model = session.model
        let initial = try XCTUnwrap(model.profile)
        let friend = try XCTUnwrap(initial.contacts.first)
        await model.perform { try await model.send("即将撤回", to: friend) }
        let row = try XCTUnwrap(model.profile?.messages.last { $0.text == "即将撤回" })
        await model.perform { try await model.recall(row, for: friend) }
        await session.synchronize()
        let recalled = try XCTUnwrap(model.profile?.messages.first { $0.id == row.id })
        XCTAssertEqual(recalled.recallState, .processed)
        XCTAssertNil(recalled.text)
        XCTAssertEqual(model.profile?.messages.filter { !$0.outgoing }.count, initial.messages.filter { !$0.outgoing }.count)

        let privateText = "DEMO_PRIVATE_CONTENT"
        await model.perform { try await model.send(privateText, to: friend, burnDuration: .thirtySeconds) }
        await session.synchronize()
        let reply = try XCTUnwrap(model.profile?.messages.last { !$0.outgoing && $0.peer == friend.id })
        XCTAssertEqual(reply.burnDuration, .thirtySeconds)
        XCTAssertNil(reply.burnDeadlineMs)
        XCTAssertFalse(reply.text?.contains(privateText) == true)

        let target = ConversationDeletionTarget(id: friend.id, title: friend.displayName, workspace: model.workspaceID,
                                                version: model.profile?.historyVersion(for: .direct(friend.id)))
        await model.perform { try await model.send("删除前发送", to: friend) }
        await model.deleteConversation(target)
        await session.synchronize()
        await session.synchronize()
        XCTAssertFalse(model.profile?.messages.contains { $0.peer == friend.id } == true)
        XCTAssertFalse(model.profile?.historyDeletions?.first { $0.peerID == friend.id }?.awaitingConfirmation == true)
    }

    func testInvitationsCreateSearchablePeersAndEachCodeWorksOnce() async throws {
        let session = try await DemoSession.start()
        defer { session.close() }
        let model = session.model
        let first = try await model.issueInvite()
        let second = try await model.issueInvite()
        XCTAssertNotEqual(first, second)
        do { _ = try await session.redeemInvite("invalid", nickname: "新伙伴"); XCTFail("accepted an unknown invitation") }
        catch let error as Service.Failure { XCTAssertEqual(error.status, 404) }
        do { _ = try await session.redeemInvite(first, nickname: "  "); XCTFail("accepted an invalid nickname") }
        catch Nickname.invalid {}
        let newcomer = try await session.redeemInvite(first, nickname: "新伙伴")
        do { _ = try await session.redeemInvite(first, nickname: "第二位"); XCTFail("accepted an invitation twice") }
        catch let error as Service.Failure { XCTAssertEqual(error.status, 404) }
        let other = try await session.redeemInvite(second, nickname: "另一位伙伴")
        XCTAssertNotEqual(other.id, newcomer.id)
        let api = try model.service()
        let matches = try await api.users(named: "新伙伴")
        XCTAssertEqual(matches, [newcomer])
        try await api.requestContact(newcomer.id)
        await session.synchronize()
        let peer = try XCTUnwrap(model.profile?.contacts.first { $0.id == newcomer.id })
        await model.perform { try await model.send("你好", to: peer) }
        await session.synchronize()
        XCTAssertEqual(model.profile?.messages.filter { $0.peer == peer.id && !$0.outgoing }.count, 1)
    }

    func testClosingErasesOnlyThisSessionAndNewDemoUsesFreshIdentity() async throws {
        let first = try await DemoSession.start()
        let oldID = try XCTUnwrap(first.model.profile?.account?.accountId)
        let oldKey = try XCTUnwrap(first.model.profile?.crypto.publicBundle().identity)
        let file = try XCTUnwrap(first.model.vault?.file)
        defer { first.close() }
        let second = try await DemoSession.start()
        defer { second.close() }
        let otherFile = try XCTUnwrap(second.model.vault?.file)
        XCTAssertNotEqual(file, otherFile)
        XCTAssertNotEqual(oldID, second.model.profile?.account?.accountId)
        XCTAssertNotEqual(oldKey, try second.model.profile?.crypto.publicBundle().identity)
        let api = try first.model.service()
        first.close()
        first.close()
        first.model.open()
        await first.synchronize()
        do { _ = try await api.contacts(); XCTFail("retained service kept running after exit") } catch {}
        do { _ = try await first.redeemInvite("invalid", nickname: "已退出"); XCTFail("closed demo created a phone") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherFile.path))
        XCTAssertNil(first.model.profile)
    }
}
