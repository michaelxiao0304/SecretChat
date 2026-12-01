// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class DisappearingMessagesTests: XCTestCase {
    private struct Device {
        var profile: Profile
        let contact: Contact

        init() throws {
            profile = try Profile()
            let account = Account(accountId: UUID(), deviceId: UUID(), token: "test")
            profile.account = account
            contact = Contact(accountId: account.accountId, deviceId: account.deviceId,
                              identityKey: try profile.crypto.publicBundle().identity, blocked: false)
        }

        func envelope(_ packet: Outgoing) -> Incoming {
            Incoming(sequence: 1, reference: UUID(), messageId: packet.messageId, senderAccountId: contact.id,
                     senderDeviceId: contact.deviceId, expiresAtMs: packet.expiresAtMs,
                     ciphertext: packet.ciphertext, groupId: packet.groupId)
        }
    }

    func testDirectTimersStartOnAcceptanceAndExplicitOpenAndCannotRestart() throws {
        var alice = try Device(), bob = try Device()
        alice.profile.contacts = [bob.contact]
        bob.profile.contacts = [alice.contact]
        let queued = try alice.profile.queue("定时内容", for: bob.contact, bundle: bob.profile.crypto.publicBundle(),
                                             now: 100, burnDuration: .thirtySeconds)
        let incoming = alice.envelope(queued)
        XCTAssertNil(alice.profile.nextBurnDeadlineMs)
        XCTAssertFalse(alice.profile.openBurnMessage(id: queued.messageId, sender: bob.contact.id, group: nil, now: 700))
        XCTAssertNil(try bob.profile.notificationBody(for: incoming, now: 800))
        try bob.profile.consume(incoming, now: 800)
        XCTAssertNil(bob.profile.nextBurnDeadlineMs)
        XCTAssertFalse(bob.profile.purgeBurnMessages(now: 60_000))
        XCTAssertFalse(bob.profile.openBurnMessage(id: queued.messageId, sender: UUID(), group: nil, now: 60_000))
        XCTAssertTrue(bob.profile.openBurnMessage(id: queued.messageId, sender: alice.contact.id, group: nil, now: 60_000))
        XCTAssertFalse(bob.profile.openBurnMessage(id: queued.messageId, sender: alice.contact.id, group: nil, now: 65_000))
        alice.profile.accept(queued, reference: UUID(), now: 200)
        alice.profile.accept(queued, reference: UUID(), now: 5_000)
        XCTAssertEqual(alice.profile.nextBurnDeadlineMs, 30_200)
        XCTAssertFalse(alice.profile.purgeBurnMessages(now: 30_199))
        XCTAssertTrue(alice.profile.purgeBurnMessages(now: 30_200))
        bob.profile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(bob.profile))
        XCTAssertEqual(bob.profile.nextBurnDeadlineMs, 90_000)
        XCTAssertTrue(bob.profile.purgeBurnMessages(now: 90_000))
        let saved = try JSONEncoder().encode(bob.profile)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("定时内容"))
        bob.profile = try JSONDecoder().decode(Profile.self, from: saved)
        try bob.profile.consume(alice.envelope(queued), now: 100_000)
        XCTAssertTrue(bob.profile.messages.isEmpty)
        XCTAssertNil(bob.profile.nextBurnDeadlineMs)
    }

    func testGroupFirstAcceptanceStartsOnlyTheSenderAndLaterDeliveriesRemainUsable() throws {
        var alice = try Device(), bob = try Device(), cara = try Device()
        let contacts = [alice.contact, bob.contact, cara.contact]
        let group = GroupDescriptor(id: UUID(), title: "测试群", ownerId: alice.contact.id, members: contacts.map(\.id))
        try alice.profile.installGroup(group)
        try bob.profile.installGroup(group)
        try cara.profile.installGroup(group)
        try alice.profile.setGroupContacts(contacts, for: group.id)
        try bob.profile.setGroupContacts(contacts, for: group.id)
        try cara.profile.setGroupContacts(contacts, for: group.id)
        let bundles = try [bob.contact.id: bob.profile.crypto.publicBundle(), cara.contact.id: cara.profile.crypto.publicBundle()]
        let now = milliseconds()
        try alice.profile.queueGroup("各自打开后计时", groupID: group.id, bundles: bundles, now: now, burnDuration: .fiveMinutes)
        let forBob = try XCTUnwrap(alice.profile.outbox.first { $0.recipientAccountId == bob.contact.id })
        let forCara = try XCTUnwrap(alice.profile.outbox.first { $0.recipientAccountId == cara.contact.id })
        let id = try XCTUnwrap(alice.profile.groups?.first?.messages.first?.id)
        let bobLetter = alice.envelope(forBob)
        XCTAssertNil(try bob.profile.notificationBody(for: bobLetter, now: now))
        try bob.profile.consume(bobLetter, now: now)
        XCTAssertFalse(bob.profile.openBurnMessage(id: id, sender: cara.contact.id, group: group.id, now: now))
        XCTAssertFalse(bob.profile.openBurnMessage(id: id, sender: alice.contact.id, group: UUID(), now: now))
        XCTAssertTrue(bob.profile.openBurnMessage(id: id, sender: alice.contact.id, group: group.id, now: now + 500))
        alice.profile.accept(forBob, reference: UUID(), now: now + 100)
        alice.profile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(alice.profile))
        XCTAssertEqual(alice.profile.nextBurnDeadlineMs, now + 300_100)
        XCTAssertEqual(bob.profile.nextBurnDeadlineMs, now + 300_500)
        XCTAssertTrue(alice.profile.purgeBurnMessages(now: now + 300_100))
        XCTAssertEqual(alice.profile.outbox, [forCara])
        XCTAssertTrue(alice.profile.canRetry(forCara))
        try cara.profile.consume(alice.envelope(forCara), now: now + 300_200)
        XCTAssertEqual(cara.profile.groups?.first?.messages.first?.burnDuration, .fiveMinutes)
        XCTAssertNil(cara.profile.nextBurnDeadlineMs)
        alice.profile.accept(forCara, reference: UUID(), now: now + 300_200)
        XCTAssertTrue(alice.profile.outbox.isEmpty)
        XCTAssertEqual(alice.profile.groups?.first?.messages.count, 0)
        XCTAssertTrue(bob.profile.purgeBurnMessages(now: now + 300_500))
        bob.profile = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(bob.profile))
        let replay = GroupText(groupId: group.id, groupMessageId: id, rosterHash: group.rosterHash,
                               text: "重新加密的原文", burnDuration: .oneDay)
        let fresh = try alice.profile.crypto.prepare(.groupText(replay), from: alice.contact.id, to: bob.contact.id)
        let envelope = Incoming(sequence: 2, reference: UUID(), messageId: fresh.id, senderAccountId: alice.contact.id,
                                senderDeviceId: alice.contact.deviceId, expiresAtMs: forBob.expiresAtMs,
                                ciphertext: fresh.ciphertext, groupId: group.id)
        try bob.profile.consume(envelope, now: now + 300_501)
        XCTAssertEqual(bob.profile.groups?.first?.messages.count, 0)
        XCTAssertNil(bob.profile.nextBurnDeadlineMs)
    }

    func testOldTextDecodersCannotExposeTimedBodiesAndInvalidDurationsNeverBecomeOrdinaryText() throws {
        struct OldText: Decodable { let text: String }
        let sender = UUID(), peer = UUID()
        for duration in BurnDuration.allCases {
            let group = GroupText(groupId: UUID(), groupMessageId: UUID(), rosterHash: String(repeating: "a", count: 64),
                                  text: "不可降级的正文", burnDuration: duration)
            for (body, kind): (MessageBody, String) in [(.burnText("不可降级的正文", duration), "burnText"),
                                                       (.groupText(group), "groupBurnText")] {
                let message = try MessageContent(sender: sender, recipient: peer, body: body)
                let data = try JSONEncoder().encode(message)
                XCTAssertThrowsError(try JSONDecoder().decode(OldText.self, from: data))
                XCTAssertEqual(try JSONDecoder().decode(MessageContent.self, from: data).body, body)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(json["kind"] as? String, kind)
                XCTAssertEqual(json["burnSeconds"] as? Int, duration.rawValue)
                for change: [String: Any] in [["text":"普通正文"], ["burnSeconds":31], ["kind":"groupText"],
                                               ["burnSeconds":NSNull()], ["burnText":"  "]] {
                    let invalid = try JSONSerialization.data(withJSONObject: json.merging(change) { _, new in new })
                    XCTAssertThrowsError(try JSONDecoder().decode(MessageContent.self, from: invalid))
                }
            }
        }
        let ordinary = try MessageContent(sender: sender, recipient: peer, body: .text("普通正文"))
        XCTAssertEqual(try JSONDecoder().decode(OldText.self, from: JSONEncoder().encode(ordinary)).text, "普通正文")
    }

    func testMixedTextKindsArrivingOutOfOrderPreserveOrdinaryPreviewsAndNeverPreviewTimedText() async throws {
        var alice = try Device(), bob = try Device()
        alice.profile.contacts = [bob.contact]
        bob.profile.contacts = [alice.contact]
        bob.profile.settings.showBody = true
        bob.profile.server = URL(string: "https://server.invalid")
        let now = milliseconds()
        let first = try alice.profile.queue("常规消息一", for: bob.contact, bundle: bob.profile.crypto.publicBundle(), now: now)
        let timed = try alice.profile.queue("任何通知不得显示", for: bob.contact, bundle: nil, now: now, burnDuration: .oneHour)
        let last = try alice.profile.queue("常规消息二", for: bob.contact, bundle: nil, now: now)
        for packet in [last, timed, first] {
            let letter = alice.envelope(packet)
            let preview = await NotificationPreview.render(reference: letter.reference, load: { bob.profile },
                                                          fetch: { _, _, _ in letter })
            switch packet.messageId {
            case timed.messageId:
                XCTAssertEqual(preview.title, "SecretChat")
                XCTAssertEqual(preview.body, "你有一条新消息")
                XCTAssertTrue(preview.userInfo.isEmpty)
            default:
                XCTAssertEqual(preview.body, packet == first ? "常规消息一" : "常规消息二")
            }
            try bob.profile.consume(letter, now: now + 1)
        }
        XCTAssertEqual(bob.profile.messages.map(\.burnDuration), [nil, .oneHour, nil])
        XCTAssertEqual(bob.profile.messages.map(\.text), ["常规消息二", "任何通知不得显示", "常规消息一"])
        XCTAssertFalse(bob.profile.openBurnMessage(id: first.messageId, sender: alice.contact.id, group: nil, now: now))
        XCTAssertTrue(bob.profile.openBurnMessage(id: timed.messageId, sender: alice.contact.id, group: nil, now: now))
        XCTAssertTrue(bob.profile.purgeBurnMessages(now: now + 3_600_000))
        XCTAssertEqual(bob.profile.messages.map(\.text), ["常规消息二", "常规消息一"])
        let reply = try bob.profile.queue("回复", for: alice.contact, bundle: nil, now: now)
        try alice.profile.consume(bob.envelope(reply), now: now)
        XCTAssertEqual(alice.profile.messages.last?.text, "回复")
    }

    func testOlderVaultReadersCanStillOpenBothChatsWithoutExposingTimedBodies() throws {
        struct OldDirect: Codable {
            let id, peer: UUID
            let outgoing: Bool
            let text: String?
            let status: Delivery
        }
        struct OldGroup: Codable {
            let id, sender: UUID
            let text: String
            let activityAtMs: Int64
        }
        let id = UUID(), sender = UUID(), encoder = JSONEncoder(), decoder = JSONDecoder()
        let oldDirect = OldDirect(id: id, peer: sender, outgoing: false, text: "普通消息", status: .received)
        let oldGroup = OldGroup(id: id, sender: sender, text: "普通群消息", activityAtMs: 1)
        let ordinary = try decoder.decode(ChatMessage.self, from: encoder.encode(oldDirect))
        let ordinaryGroup = try decoder.decode(GroupChatMessage.self, from: encoder.encode(oldGroup))
        XCTAssertEqual(ordinary.text, "普通消息")
        XCTAssertEqual(ordinaryGroup.text, "普通群消息")
        XCTAssertNil(ordinary.burnDuration)
        XCTAssertNil(ordinaryGroup.burnDuration)
        XCTAssertEqual(try decoder.decode(OldDirect.self, from: encoder.encode(ordinary)).text, oldDirect.text)
        XCTAssertEqual(try decoder.decode(OldGroup.self, from: encoder.encode(ordinaryGroup)).text, oldGroup.text)
        let timed = ChatMessage(id: id, peer: sender, outgoing: false, text: "单聊定时",
                                status: .received, burnDuration: .oneDay, burnDeadlineMs: 123)
        let timedGroup = GroupChatMessage(id: id, sender: sender, text: "群聊定时", activityAtMs: 4,
                                          burnDuration: .fiveMinutes, burnDeadlineMs: 456)
        let directData = try encoder.encode(timed), groupData = try encoder.encode(timedGroup)
        XCTAssertNil(try decoder.decode(OldDirect.self, from: directData).text)
        XCTAssertEqual(try decoder.decode(OldGroup.self, from: groupData).text, "")
        let reopened = try decoder.decode(ChatMessage.self, from: directData)
        XCTAssertEqual(reopened.text, timed.text)
        XCTAssertEqual(reopened.burnDeadlineMs, 123)
        XCTAssertEqual(try decoder.decode(GroupChatMessage.self, from: groupData), timedGroup)
    }
}
