// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class HistoryDeletionTests: XCTestCase {
    private struct Phone {
        var state: Profile
        let peer: Contact

        init() throws {
            state = try Profile()
            let me = Account(accountId: UUID(), deviceId: UUID(), token: "test")
            state.account = me
            peer = try Contact(accountId: me.accountId, deviceId: me.deviceId, identityKey: state.crypto.publicBundle().identity, blocked: false)
        }

        func letter(_ q: Outgoing) -> Incoming {
            Incoming(sequence: 1, reference: UUID(), messageId: q.messageId, senderAccountId: peer.id,
                     senderDeviceId: peer.deviceId, expiresAtMs: q.expiresAtMs, ciphertext: q.ciphertext, groupId: q.groupId)
        }
    }

    func testClearSurvivesRestartOldMailAndReorderedNewMessage() throws {
        var a = try Phone(), b = try Phone()
        a.state.contacts = [b.peer]
        b.state.contacts = [a.peer]
        let old = try a.state.queue("旧", for: b.peer, bundle: b.state.crypto.publicBundle(), now: 10)
        try b.state.consume(a.letter(old), now: 11)
        let late = try b.state.queue("删除前离线待发", for: a.peer, bundle: nil, now: 12)
        try a.state.beginHistoryDeletion(.direct(b.peer.id), now: 13)
        let control = try XCTUnwrap(a.state.outbox.first)
        XCTAssertTrue(a.state.messages.isEmpty)
        XCTAssertTrue(a.state.historyDeletions?.first?.awaitingConfirmation == true)
        a.state.accept(control, reference: UUID(), now: 14)
        a.state = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(a.state))
        XCTAssertNil(try a.state.notificationBody(for: b.letter(late), now: 15))
        try a.state.consume(b.letter(late), now: 16)
        XCTAssertTrue(a.state.conversationList.isEmpty)
        let fresh = try a.state.queue("新会话", for: b.peer, bundle: nil, now: 17)
        try b.state.consume(a.letter(fresh), now: 18)
        try b.state.consume(a.letter(control), now: 19)
        XCTAssertEqual(b.state.messages.compactMap(\.text), ["新会话"])
        XCTAssertFalse(b.state.outbox.contains(late))
        let receipt = try XCTUnwrap(b.state.outbox.first)
        try a.state.consume(b.letter(receipt), now: 20)
        XCTAssertTrue(a.state.historyDeletions?.first?.awaitingConfirmation == false)
        try b.state.consume(a.letter(old), now: 21)
        XCTAssertEqual(b.state.messages.compactMap(\.text), ["新会话"])
        XCTAssertEqual(a.state.contacts, [b.peer])
    }

    func testLostDeleteIsRenewedAfterMailboxRetentionWithoutRemovingNewHistory() throws {
        var a = try Phone(), b = try Phone()
        a.state.contacts = [b.peer]
        b.state.contacts = [a.peer]
        let first = try a.state.queue("旧", for: b.peer, bundle: b.state.crypto.publicBundle(), now: 100)
        try b.state.consume(a.letter(first), now: 101)
        try a.state.beginHistoryDeletion(.direct(b.peer.id), now: 102)
        let clear = try XCTUnwrap(a.state.outbox.first)
        a.state.accept(clear, reference: UUID(), now: 103)
        _ = try a.state.queue("新", for: b.peer, bundle: nil, now: 104)
        XCTAssertFalse(try a.state.renewHistoryDeletions(now: 105))
        XCTAssertTrue(try a.state.renewHistoryDeletions(now: clear.expiresAtMs + 1))
        let renewed = try XCTUnwrap(a.state.outbox.last)
        XCTAssertNotEqual(renewed.messageId, clear.messageId)
        XCTAssertGreaterThan(renewed.expiresAtMs, clear.expiresAtMs)
        try b.state.consume(a.letter(renewed), now: clear.expiresAtMs + 2)
        XCTAssertTrue(b.state.messages.isEmpty)
        XCTAssertEqual(a.state.messages.compactMap(\.text), ["新"])
        XCTAssertFalse(try a.state.renewHistoryDeletions(now: clear.expiresAtMs + 3))
    }
    func testOnlyTheNamedDirectConversationAndItsUploadsAreRemoved() throws {
        var a = try Phone(), b = try Phone()
        let c = try Phone()
        let contacts = [a.peer, b.peer, c.peer]
        let group = GroupDescriptor(id: UUID(), title: "小组", ownerId: a.peer.id, members: contacts.map(\.id))
        a.state.contacts = [b.peer, c.peer]
        b.state.contacts = [a.peer]
        try a.state.installGroup(group)
        try a.state.setGroupContacts(contacts, for: group.id)
        try b.state.installGroup(group)
        try b.state.setGroupContacts(contacts, for: group.id)
        let bundles = try [b.peer.id: b.state.crypto.publicBundle(), c.peer.id: c.state.crypto.publicBundle()]
        try a.state.queueGroup("保留群聊", groupID: group.id, bundles: bundles, now: 1)
        _ = try a.state.queue("保留另一位好友", for: c.peer, bundle: nil, now: 2)
        let (ref, _) = try AttachmentDraft(kind: .file, name: "旧记录.txt", bytes: Data([7])).seal()
        try a.state.queueAttachment(ref, to: b.peer, bundle: nil, now: 3, burn: nil)
        XCTAssertFalse(a.state.canDeleteHistory(.group(group.id)))
        XCTAssertThrowsError(try a.state.beginHistoryDeletion(.group(group.id), now: 4))
        try a.state.beginHistoryDeletion(.direct(b.peer.id), now: 5)
        XCTAssertFalse(a.state.attachmentCacheTags.contains(ref.cacheTag))
        XCTAssertTrue(a.state.attachmentUploads?.isEmpty == true)
        XCTAssertEqual(a.state.groups?.first?.messages.first?.text, "保留群聊")
        XCTAssertEqual(a.state.messages.compactMap(\.text), ["保留另一位好友"])
        XCTAssertEqual(a.state.outbox.filter { $0.groupId == group.id }.count, 2)
        let control = try XCTUnwrap(a.state.outbox.last)

        var wrongRoute = a.letter(control)
        wrongRoute.groupId = group.id
        try b.state.consume(wrongRoute, now: 6)
        XCTAssertNil(b.state.historyVersion(for: .direct(a.peer.id)))
        b.state.contacts[0].blocked = true
        try b.state.consume(a.letter(control), now: 7)
        XCTAssertNil(b.state.historyVersion(for: .direct(a.peer.id)))
        XCTAssertFalse(b.state.canDeleteHistory(.direct(a.peer.id)))
    }

    func testSimultaneousClearsAndDuplicateCommandsPreserveNewMessages() throws {
        var a = try Phone(), b = try Phone()
        a.state.contacts = [b.peer]
        b.state.contacts = [a.peer]
        let old = try a.state.queue("旧", for: b.peer, bundle: b.state.crypto.publicBundle(), now: 1)
        try b.state.consume(a.letter(old), now: 2)
        try a.state.beginHistoryDeletion(.direct(b.peer.id), now: 3)
        try b.state.beginHistoryDeletion(.direct(a.peer.id), now: 3)
        let aClear = try XCTUnwrap(a.state.outbox.last)
        let bClear = try XCTUnwrap(b.state.outbox.last)
        let fresh = try b.state.queue("清除后", for: a.peer, bundle: nil, now: 4)
        try a.state.consume(b.letter(fresh), now: 5)
        try a.state.consume(b.letter(bClear), now: 6)
        try b.state.consume(a.letter(aClear), now: 6)
        let aAck = try XCTUnwrap(a.state.outbox.last)
        let bAck = try XCTUnwrap(b.state.outbox.last)
        try a.state.consume(b.letter(bAck), now: 7)
        try b.state.consume(a.letter(aAck), now: 7)
        try a.state.consume(b.letter(bClear), now: 8)
        XCTAssertEqual(a.state.messages.compactMap(\.text), ["清除后"])
        XCTAssertEqual(b.state.messages.compactMap(\.text), ["清除后"])
        XCTAssertTrue(a.state.historyDeletions?.first?.awaitingConfirmation == false)
        XCTAssertTrue(b.state.historyDeletions?.first?.awaitingConfirmation == false)
    }

    func testNotificationCleanupDistinguishesOldAndNewDirectMessages() throws {
        let peer = UUID()
        let old = NotificationPreview.content(sender: peer, text: "旧", showBody: true, message: UUID())
        let fresh = NotificationPreview.content(sender: peer, text: "新", showBody: true, message: UUID(), historyVersion: 1)
        XCTAssertTrue(NotificationPreview.belongsToHistory(old, peer: peer, before: 1))
        XCTAssertFalse(NotificationPreview.belongsToHistory(old, peer: UUID(), before: 1))
        XCTAssertFalse(NotificationPreview.belongsToHistory(fresh, peer: peer, before: 1))
        XCTAssertTrue(NotificationPreview.belongsToHistory(fresh, peer: peer, before: 2))
        XCTAssertThrowsError(try MessageContent(sender: UUID(), recipient: peer, body: .deleteHistory))
        XCTAssertThrowsError(try MessageContent(sender: UUID(), recipient: peer, body: .historyDeleted, historyVersion: 0))
    }

    func testManualRetryAfterPeerUpgradeDoesNotAdvanceVersionOrEraseFreshHistory() throws {
        var a = try Phone(), b = try Phone()
        a.state.contacts = [b.peer]
        b.state.contacts = [a.peer]
        let old = try a.state.queue("旧", for: b.peer, bundle: b.state.crypto.publicBundle(), now: 10)
        try b.state.consume(a.letter(old), now: 11)
        let chat = ChatDestination.direct(b.peer.id)
        try a.state.beginHistoryDeletion(chat, now: 12)
        XCTAssertFalse(try a.state.retryHistoryDeletion(chat, version: 1, now: 13))
        a.state.accept(try XCTUnwrap(a.state.outbox.first), reference: UUID(), now: 13)
        _ = try a.state.queue("新", for: b.peer, bundle: nil, now: 14)
        XCTAssertTrue(try a.state.retryHistoryDeletion(chat, version: 1, now: 15))
        let retry = try XCTUnwrap(a.state.outbox.last)
        XCTAssertEqual(a.state.historyVersion(for: chat), 1)
        XCTAssertFalse(try a.state.retryHistoryDeletion(chat, version: 1, now: 16))
        XCTAssertEqual(a.state.messages.compactMap(\.text), ["新"])
        try b.state.consume(a.letter(retry), now: 17)
        XCTAssertTrue(b.state.messages.isEmpty)
    }

    func testPhotoSentAfterDeleteSurvivesWhenItArrivesBeforeTheCommand() throws {
        var a = try Phone(), b = try Phone()
        a.state.contacts = [b.peer]
        b.state.contacts = [a.peer]
        let old = try a.state.queue("旧", for: b.peer, bundle: b.state.crypto.publicBundle(), now: 10)
        try b.state.consume(a.letter(old), now: 11)
        try a.state.beginHistoryDeletion(.direct(b.peer.id), now: 12)
        let clear = try XCTUnwrap(a.state.outbox.first)
        let original = try OriginalImageDraft(name: "拍摄原图.heic", bytes: Data([1, 2, 3]))
        let draft = try AttachmentDraft(kind: .image, name: "照片.jpg", bytes: Data([4]), original: original)
        let photo = try draft.seal(includeOriginal: true) { _, _ in }
        try a.state.queueAttachment(photo, to: b.peer, bundle: nil, now: 13, burn: nil)
        let fresh = try XCTUnwrap(a.state.outbox.last)
        try b.state.consume(a.letter(fresh), now: 14)
        try b.state.consume(a.letter(clear), now: 15)
        XCTAssertEqual(b.state.messages.compactMap(\.attachment), [photo])
        XCTAssertEqual(b.state.messages.count, 1)
        XCTAssertTrue(b.state.readableAttachment(photo, now: 16))
    }

}
