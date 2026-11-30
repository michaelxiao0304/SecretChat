import XCTest
@testable import SecretChat

final class MailboxTests: XCTestCase {
    var alice = Account(accountId: UUID(), deviceId: UUID(), token: "alice-test")
    var bob = Account(accountId: UUID(), deviceId: UUID(), token: "bob-test")

    private func partners() throws -> (sender: Profile, receiver: Profile, peer: Contact) {
        var sender = try Profile(), receiver = try Profile()
        sender.account = alice
        receiver.account = bob
        let peer = Contact(accountId: bob.accountId, deviceId: bob.deviceId,
                           identityKey: try receiver.crypto.publicBundle().identity, blocked: false)
        sender.contacts = [peer]
        receiver.contacts = [Contact(accountId: alice.accountId, deviceId: alice.deviceId,
                                     identityKey: try sender.crypto.publicBundle().identity, blocked: false)]
        return (sender, receiver, peer)
    }

    private func letter(_ item: Outgoing, from account: Account) -> Incoming {
        Incoming(sequence: 1, reference: UUID(), messageId: item.messageId, senderAccountId: account.accountId,
                 senderDeviceId: account.deviceId, expiresAtMs: item.expiresAtMs, ciphertext: item.ciphertext)
    }

    func testOfflineRecallInEitherOrderSurvivesRestartAndNeedsPeerProcessingReceipt() throws {
        for recallFirst in [true, false] {
            var (sender, receiver, peer) = try partners()
            let queued = try sender.queue("待撤回的正文", for: peer, bundle: receiver.crypto.publicBundle(), now: 0)
            let original = try XCTUnwrap(sender.messages.first)
            try sender.recall(original, for: peer, now: 2)
            try sender.recall(original, for: peer, now: 3)
            XCTAssertEqual(sender.outbox.count, 1)
            let request = try XCTUnwrap(sender.outbox.last)
            XCTAssertNotEqual(request.messageId, queued.messageId)
            sender.accept(request, reference: UUID())
            XCTAssertTrue(sender.outbox.isEmpty)
            XCTAssertNil(sender.messages.first?.text)
            XCTAssertEqual(sender.messages.first?.recallState, .requested)
            let text = letter(queued, from: alice), control = letter(request, from: alice)
            XCTAssertEqual(try receiver.notificationBody(for: control, now: 4), .recall(original.id))
            if !recallFirst { try receiver.consume(text, now: 4) }
            try receiver.consume(control, now: 5)
            receiver = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(receiver))
            XCTAssertNil(try receiver.notificationBody(for: text, now: 6))
            try receiver.consume(text, now: 7)
            try receiver.consume(letter(request, from: alice), now: 8)
            XCTAssertEqual(receiver.messages.map(\.id), [original.id])
            XCTAssertNil(receiver.messages.first?.text)
            XCTAssertEqual(receiver.messages.first?.recallState, .recalled)
            XCTAssertEqual(receiver.outbox.count, 1)
            let receipt = letter(try XCTUnwrap(receiver.outbox.first), from: bob)
            try sender.consume(receipt, now: 9)
            try sender.consume(receipt, now: 10)
            XCTAssertEqual(sender.messages.map(\.id), [original.id])
            XCTAssertEqual(sender.messages.first?.recallState, .processed)
            XCTAssertNil(sender.messages.first?.text)
        }
    }

    func testRecallAndReceiptsRequireTheOriginalDirectionPeerAndExistingRequest() throws {
        var (sender, receiver, peer) = try partners()
        let item = try sender.queue("本人发出", for: peer, bundle: receiver.crypto.publicBundle(), now: 0)
        let original = try XCTUnwrap(sender.messages.first)
        try receiver.consume(letter(item, from: alice), now: 1)
        let incoming = try XCTUnwrap(receiver.messages.first)
        let contact = try XCTUnwrap(receiver.contacts.first)
        XCTAssertThrowsError(try receiver.recall(incoming, for: contact, now: 2))
        func control(_ body: MessageBody, from account: Account, using keys: inout ClientState) throws -> Incoming {
            let packet = try keys.prepare(body, from: account.accountId, to: alice.accountId,
                                          bundle: sender.crypto.publicBundle())
            return Incoming(sequence: 1, reference: UUID(), messageId: packet.id, senderAccountId: account.accountId,
                            senderDeviceId: account.deviceId, expiresAtMs: 100, ciphertext: packet.ciphertext)
        }
        for body: MessageBody in [.recall(original.id), .recallAck(original.id)] {
            let envelope = try control(body, from: bob, using: &receiver.crypto)
            try sender.consume(envelope, now: 3)
            XCTAssertNil(sender.messages.first?.recallState)
            XCTAssertEqual(sender.messages.map(\.text), ["本人发出"])
            XCTAssertEqual(sender.outbox, [item])
        }
        try sender.recall(original, for: peer, now: 4)
        let third = Account(accountId: UUID(), deviceId: UUID(), token: "other-test")
        var keys = try ClientState()
        sender.contacts.append(Contact(accountId: third.accountId, deviceId: third.deviceId,
                                       identityKey: try keys.publicBundle().identity, blocked: false))
        for body: MessageBody in [.recallAck(original.id), .recall(original.id)] {
            let envelope = try control(body, from: third, using: &keys)
            try sender.consume(envelope, now: 5)
            XCTAssertEqual(sender.messages.map(\.recallState), [.requested])
        }
    }

    func testLegacyMessageStillLoadsAndSupportsRecallWhenContactBecomesAvailable() throws {
        var (sender, receiver, peer) = try partners()
        _ = try sender.queue("旧版本消息", for: peer, bundle: receiver.crypto.publicBundle(), now: 0)
        let json = try JSONEncoder().encode(sender)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("recallState"))
        sender = try JSONDecoder().decode(Profile.self, from: json)
        let old = try XCTUnwrap(sender.messages.first)
        let pending = sender.outbox
        sender.contacts[0].blocked = true
        XCTAssertThrowsError(try sender.recall(old, for: peer, now: 1))
        XCTAssertEqual(sender.outbox, pending)
        XCTAssertEqual(sender.messages.first?.text, old.text)
        sender.contacts[0].blocked = false
        try sender.recall(old, for: peer, now: 2)
        XCTAssertEqual(sender.messages.first?.recallState, .requested)
        XCTAssertNil(sender.messages.first?.text)
    }

    @MainActor
    func testRecallAcrossPagesCommitsDeletionBeforePublishingOrAcknowledging() async throws {
        var (sender, receiver, peer) = try partners()
        let now = milliseconds()
        let item = try sender.queue("不能短暂显示", for: peer, bundle: receiver.crypto.publicBundle(), now: now)
        try sender.recall(try XCTUnwrap(sender.messages.first), for: peer, now: now)
        let control = try XCTUnwrap(sender.outbox.last)
        let contacts = try JSONEncoder().encode(receiver.contacts)
        var submitted = 0
        var acknowledgements = 0
        let api = try Service(base: "https://test.invalid") { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/api/contacts" { return try httpReply(200, contacts) }
            if url.path.hasSuffix("/ack") {
                acknowledgements += 1
                return try httpReply(204, Data())
            }
            if request.httpMethod == "POST" {
                submitted += 1
                XCTAssertEqual(receiver.messages.map(\.recallState), [.recalled])
                let ack = try JSONDecoder().decode(Outgoing.self, from: XCTUnwrap(request.httpBody))
                let response: [String: Any] = ["reference": UUID().wire, "expiresAtMs": ack.expiresAtMs]
                return try httpReply(202, try JSONSerialization.data(withJSONObject: response))
            }
            let isLast = url.query?.contains("through=") == true
            let outgoing = isLast ? control : item
            let sequence = isLast ? 2 : 1
            let envelope: [String: Any] = [
                "sequence":sequence, "reference":UUID().wire, "messageId":outgoing.messageId.wire,
                "senderAccountId":self.alice.accountId.wire, "senderDeviceId":self.alice.deviceId.wire,
                "expiresAtMs":outgoing.expiresAtMs, "ciphertext":outgoing.ciphertext.base64EncodedString()
            ]
            let response: [String: Any] = ["through":2, "nextAfter":sequence, "done":isLast, "envelopes":[envelope]]
            return try httpReply(200, try JSONSerialization.data(withJSONObject: response))
        }
        do {
            try await MailboxSync(service: api).run(from: receiver) { _ in throw CocoaError(.fileWriteOutOfSpace) }
            XCTFail("Expected a failed commit")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteOutOfSpace)
        }
        XCTAssertTrue(receiver.messages.isEmpty)
        XCTAssertEqual(acknowledgements, 0)
        XCTAssertEqual(submitted, 0)
        try await MailboxSync(service: api).run(from: receiver) { next in
            XCTAssertEqual(next.cursor, 2)
            XCTAssertEqual(next.messages.map(\.recallState), [.recalled])
            XCTAssertNil(next.messages.first?.text)
            receiver = next
        }
        XCTAssertEqual(acknowledgements, 2)
        XCTAssertEqual(submitted, 1)
        XCTAssertTrue(receiver.outbox.isEmpty)
    }

    func testSubmissionIsStableAcrossRestartAndOnlyCiphertextGoesOnWire() throws {
        var me = try Profile()
        me.account = alice
        let other = try Profile()
        let bundle = try other.crypto.publicBundle()
        let peer = Contact(accountId: bob.accountId, deviceId: bob.deviceId, identityKey: bundle.identity, blocked: false)
        me.contacts = [peer]
        let prepared = try me.queue("secret payload", for: peer, bundle: bundle, now: 1000)
        let reopened = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(me))
        let pending = try XCTUnwrap(reopened.outbox.first)
        XCTAssertEqual(pending, prepared)
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String: Any]
        XCTAssertEqual(Set(body?.keys.map { $0 } ?? []), ["recipientAccountId","recipientDeviceId","messageId","expiresAtMs","ciphertext"])
        XCTAssertEqual(body?["messageId"] as? String, prepared.messageId.wire)
        XCTAssertEqual(body?["recipientAccountId"] as? String, bob.accountId.wire)
        XCTAssertEqual(prepared.expiresAtMs, 1000 + 6 * 24 * 60 * 60 * 1000)
        XCTAssertEqual(reopened.messages.first?.status, .pending)
        me.accept(prepared, reference: UUID())
        XCTAssertEqual(me.messages.first?.status, .accepted)
        XCTAssertTrue(me.outbox.isEmpty)
    }

    func testIdentityDeviceAndBlockingGateNewAndQueuedMessages() throws {
        var me = try Profile()
        me.account = alice
        let bundle = try ClientState().publicBundle()
        let peer = Contact(accountId: bob.accountId, deviceId: bob.deviceId, identityKey: bundle.identity, blocked: false)
        me.contacts = [peer]
        let pending = try me.queue("private", for: peer, bundle: bundle, now: 0)
        for changed in [
            Contact(accountId: bob.accountId, deviceId: UUID(), identityKey: bundle.identity, blocked: false),
            Contact(accountId: bob.accountId, deviceId: bob.deviceId, identityKey: Data([1]), blocked: false),
            Contact(accountId: bob.accountId, deviceId: bob.deviceId, identityKey: bundle.identity, blocked: true)
        ] {
            me.contacts = [changed]
            XCTAssertFalse(me.canRetry(pending))
            XCTAssertThrowsError(try me.queue("next", for: changed, bundle: nil, now: 1))
        }
        me.contacts = []
        XCTAssertFalse(me.canRetry(pending))
    }

    func testCommittedPageCanBeReplayedWithoutRedisplayAndAckSurvivesRestart() throws {
        var sender = try Profile(), receiver = try Profile()
        sender.account = alice
        receiver.account = bob
        let bundle = try receiver.crypto.publicBundle()
        let target = Contact(accountId: bob.accountId, deviceId: bob.deviceId, identityKey: bundle.identity, blocked: false)
        sender.contacts = [target]
        let outbound = try sender.queue("only once", for: target, bundle: bundle, now: 0)
        receiver.contacts = [try Contact(accountId: alice.accountId, deviceId: alice.deviceId,
                                          identityKey: sender.crypto.publicBundle().identity, blocked: false)]
        let envelope = Incoming(sequence: 3, reference: UUID(), messageId: outbound.messageId, senderAccountId: alice.accountId,
                                senderDeviceId: alice.deviceId, expiresAtMs: outbound.expiresAtMs, ciphertext: outbound.ciphertext)
        XCTAssertEqual(try receiver.notificationBody(for: envelope, now: 1), .text("only once"))
        XCTAssertTrue(receiver.messages.isEmpty)
        try receiver.consume(envelope, now: 1)
        receiver = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(receiver))
        try receiver.consume(envelope, now: 2)
        XCTAssertEqual(receiver.messages.map(\.text), ["only once"])
        XCTAssertEqual(receiver.acks, [envelope.reference])
        XCTAssertNil(try receiver.notificationBody(for: envelope, now: 2))
    }

    func testExpiredBlockedAndUnknownSendersLeaveOnlyAck() throws {
        var profile = try Profile()
        profile.account = bob
        func envelope() -> Incoming {
            Incoming(sequence: 1, reference: UUID(), messageId: UUID(), senderAccountId: alice.accountId,
                     senderDeviceId: alice.deviceId, expiresAtMs: 20, ciphertext: Data([0]))
        }
        let unknown = envelope(), blocked = envelope(), expired = envelope()
        try profile.consume(unknown, now: 0)
        profile.contacts = [Contact(accountId: alice.accountId, deviceId: alice.deviceId, identityKey: Data(), blocked: true)]
        try profile.consume(blocked, now: 1)
        profile.contacts[0].blocked = false
        try profile.consume(expired, now: 20)
        XCTAssertNil(try profile.notificationBody(for: envelope(), now: 20))
        XCTAssertEqual(profile.acks, [unknown.reference, blocked.reference, expired.reference])
        XCTAssertTrue(profile.messages.isEmpty)
    }

    func testUndecryptableEnvelopeIsRecordedOnceWithoutBody() throws {
        var profile = try Profile()
        profile.account = bob
        profile.contacts = [Contact(accountId: alice.accountId, deviceId: alice.deviceId, identityKey: Data(), blocked: false)]
        let letter = Incoming(sequence: 1, reference: UUID(), messageId: UUID(), senderAccountId: alice.accountId,
                              senderDeviceId: alice.deviceId, expiresAtMs: 20, ciphertext: Data([0]))
        try profile.consume(letter, now: 1)
        try profile.consume(letter, now: 2)
        XCTAssertEqual(profile.messages.map(\.status), [.unreadable])
        XCTAssertNil(profile.messages.first?.text)
    }
}

extension MailboxTests {
    func testFirstDecryptionMustMatchDirectoryIdentityBeforePreviewOrStore() throws {
        var sender = try ClientState(), receiver = try Profile()
        receiver.account = bob
        let packet = try sender.prepare("identity mismatch", from: alice.accountId, to: bob.accountId,
                                        bundle: receiver.crypto.publicBundle())
        let letter = Incoming(sequence: 1, reference: UUID(), messageId: packet.id, senderAccountId: alice.accountId,
                              senderDeviceId: alice.deviceId, expiresAtMs: 200, ciphertext: packet.ciphertext)
        receiver.contacts = [Contact(accountId: alice.accountId, deviceId: alice.deviceId,
                                     identityKey: try ClientState().publicBundle().identity, blocked: false)]
        XCTAssertThrowsError(try receiver.notificationBody(for: letter, now: 1))
        try receiver.consume(letter, now: 1)
        XCTAssertFalse(receiver.crypto.hasSession(with: alice.accountId))
        XCTAssertEqual(receiver.messages.map(\.status), [.unreadable])
        XCTAssertNil(receiver.messages.first?.text)
        XCTAssertEqual(receiver.acks, [letter.reference])
    }
}
