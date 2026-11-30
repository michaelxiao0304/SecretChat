// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class AppNavigationTests: XCTestCase {
    func testFreshInstallOpensRegistrationAndExistingAccountOpensMessages() throws {
        var profile = try Profile()
        XCTAssertEqual(AppStart(profile: nil), .loading)
        XCTAssertEqual(AppStart(profile: profile), .registration)
        profile.account = Account(accountId: UUID(), deviceId: UUID(), token: "device")
        XCTAssertEqual(AppStart(profile: profile), .tabs)
        XCTAssertEqual(MainTab.allCases.map(\.rawValue), ["消息", "通讯录", "我"])
        XCTAssertEqual(MainTab.initial, .messages)
    }

    func testConversationListUsesLastMessageAndShowsOnlyPeersWithAConversation() throws {
        let a = UUID(), b = UUID(), quiet = UUID()
        var state = try Profile()
        state.contacts = [(a, "小安"), (quiet, "小林")].map {
            Contact(accountId: $0.0, deviceId: UUID(), identityKey: Data([1]), blocked: false, nickname: $0.1)
        }
        state.messages = [
            ChatMessage(id: UUID(), peer: a, outgoing: true, text: "旧消息", status: .received),
            ChatMessage(id: UUID(), peer: b, outgoing: false, text: nil, status: .unreadable),
            ChatMessage(id: UUID(), peer: a, outgoing: false, text: "新消息", status: .received)
        ]
        let rows = state.conversationList
        XCTAssertEqual(rows.map(\.id), [.direct(a), .direct(b)])
        XCTAssertEqual(rows.map(\.title), ["小安", "联系人"])
        XCTAssertEqual(rows.map(\.preview), ["新消息", "无法解密"])
        state.messages[2].text = nil
        state.messages[2].recallState = .recalled
        XCTAssertEqual(state.conversationList.first?.preview, "对方撤回了一条消息")
    }
}

extension AppNavigationTests {
    func testDirectAndGroupWithSameIDHaveDistinctRoutesAndHistories() throws {
        var profile = try Profile()
        let id = UUID()
        profile.contacts = [Contact(accountId: id, deviceId: UUID(), identityKey: Data([1]),
                                    blocked: false, nickname: "小安")]
        profile.messages = [ChatMessage(id: UUID(), peer: id, outgoing: false, text: "私聊内容", status: .received,
                                        activityAtMs: 30)]
        profile.groups = [GroupConversation(id: id, title: "登山小组", messages: [
            GroupChatMessage(id: UUID(), sender: id, text: "群聊内容", activityAtMs: 40)
        ])]
        let restored = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        let rows = restored.conversationList
        XCTAssertEqual(rows.map(\.id), [.group(id), .direct(id)])
        XCTAssertEqual(rows.map(\.title), ["登山小组", "小安"])
        XCTAssertEqual(rows.map(\.preview), ["群聊内容", "私聊内容"])
    }

    func testOlderProfilesWithoutGroupAndTimestampFieldsRetainMessageOrder() throws {
        var profile = try Profile()
        let first = UUID(), second = UUID()
        profile.messages = [first, second].map {
            ChatMessage(id: UUID(), peer: $0, outgoing: false, text: "旧版", status: .received)
        }
        let data = try JSONEncoder().encode(profile)
        let restored = try JSONDecoder().decode(Profile.self, from: data)
        XCTAssertEqual(restored.conversationList.map(\.id), [.direct(second), .direct(first)])
    }
}

extension AppNavigationTests {
    func testGroupDraftCanRetryCreationAndRejectsBlockedPeersAndMalformedTitles() throws {
        let owner = UUID(), a = UUID(), b = UUID()
        var state = try Profile()
        state.account = Account(accountId: owner, deviceId: UUID(), token: "device")
        state.contacts = [a,b].map { Contact(accountId: $0, deviceId: UUID(), identityKey: Data([1]), blocked: false) }
        var draft = GroupDraft()
        draft.title = "  A\u{030a}队  "
        draft.invited = [a,b]
        let id = draft.id
        XCTAssertEqual(draft.name, "Å队")
        XCTAssertEqual(Set(try XCTUnwrap(draft.members(in: state))), [owner,a,b])
        XCTAssertEqual(draft.id, id)
        state.contacts[0].blocked = true
        XCTAssertNil(draft.members(in: state))
        draft.invited.remove(b)
        XCTAssertNotEqual(draft.id, id)
        XCTAssertNil(draft.members(in: state))
        for bad in [" ", "群\n名", String(repeating: "🙂", count: 65)] {
            draft.title = bad
            XCTAssertNil(draft.name)
        }
    }

    func testGroupDeliveryLabelCountsOnlyConfirmedRecipientDevices() {
        var chat = GroupChatMessage(id: UUID(), sender: UUID(), text: "hi", activityAtMs: 20)
        XCTAssertNil(chat.receiptLabel)
        chat.deliveries = [.init(recipient: UUID(), packetId: UUID(), status: .pending),
                           .init(recipient: UUID(), packetId: UUID(), status: .pending)]
        XCTAssertEqual(chat.receiptLabel, "待提交")
        chat.deliveries?[0].status = .accepted
        XCTAssertEqual(chat.receiptLabel, "对方设备已确认 0/2 · 1 份待提交")
        chat.deliveries?[0].status = .received
        chat.deliveries?[1].status = .expired
        XCTAssertEqual(chat.receiptLabel, "对方设备已确认 1/2 · 1 份未确认")
    }
}
