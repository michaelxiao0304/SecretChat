import XCTest
@testable import SecretChat

final class ConversationTests: XCTestCase {
    let alice = UUID()
    let bob = UUID()

    func testTwoIndependentDevicesCanExchangeAndResumeAfterRestart() throws {
        var sender = try ClientState()
        var receiver = try ClientState()
        let bundle = try receiver.publicBundle()
        let first = try sender.prepare("你好 👋", from: alice, to: bob, bundle: bundle)
        XCTAssertNil(first.ciphertext.range(of: Data("你好 👋".utf8)))
        XCTAssertEqual(try receiver.receive(first, from: alice, to: bob), .text("你好 👋"))
        receiver = try JSONDecoder().decode(ClientState.self, from: JSONEncoder().encode(receiver))
        let reply = try receiver.prepare("收到了", from: bob, to: alice, bundle: nil)
        XCTAssertEqual(try sender.receive(reply, from: bob, to: alice), .text("收到了"))
    }

    func testOutOfOrderAndRepeatedDelivery() throws {
        var sender = try ClientState()
        var receiver = try ClientState()
        let first = try sender.prepare("first", from: alice, to: bob, bundle: receiver.publicBundle())
        let second = try sender.prepare("second", from: alice, to: bob, bundle: nil)
        XCTAssertEqual(try receiver.receive(second, from: alice, to: bob), .text("second"))
        XCTAssertEqual(try receiver.receive(first, from: alice, to: bob), .text("first"))
        XCTAssertNil(try receiver.receive(second, from: alice, to: bob))
    }


}

extension ConversationTests {
    func testRecallPayloadsShareTheTextEnvelopeAndRejectAmbiguousBodies() throws {
        let id = UUID(), target = UUID()
        let common = ["id": id.wire, "sender": alice.wire, "recipient": bob.wire]
        for (body, extra): (MessageBody, [String: String]) in [
            (.text("你好"), ["text": "你好"]),
            (.recall(target), ["kind": "recall", "targetMessageId": target.wire]),
            (.recallAck(target), ["kind": "recallAck", "targetMessageId": target.wire])
        ] {
            let json = try JSONEncoder().encode(MessageContent(id: id, sender: alice, recipient: bob, body: body))
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: json), common.merging(extra) { _, new in new })
            XCTAssertEqual(try JSONDecoder().decode(MessageContent.self, from: json).body, body)
        }
        for invalid in [["kind":"other", "targetMessageId":target.wire], ["kind":"recall"],
                        ["kind":"recall", "text":"伪装正文", "targetMessageId":target.wire],
                        ["kind":"recallAck", "targetMessageId":id.wire], ["text":"伪装正文", "targetMessageId":target.wire]] {
            let json = try JSONEncoder().encode(common.merging(invalid) { _, new in new })
            XCTAssertThrowsError(try JSONDecoder().decode(MessageContent.self, from: json))
        }
    }

    func testModifiedCiphertextAndMismatchedIDsDoNotConsumeValidMessage() throws {
        var sender = try ClientState()
        var receiver = try ClientState()
        let original = try sender.prepare("original", from: alice, to: bob, bundle: receiver.publicBundle())
        var corrupted = original.ciphertext
        corrupted[corrupted.count - 1] ^= 1
        for invalid in [Packet(id: UUID(), ciphertext: original.ciphertext),
                        Packet(id: original.id, ciphertext: corrupted),
                        Packet(id: original.id, ciphertext: Data()),
                        Packet(id: original.id, ciphertext: Data([0]))] {
            XCTAssertThrowsError(try receiver.receive(invalid, from: alice, to: bob))
        }
        XCTAssertEqual(try receiver.receive(original, from: alice, to: bob), .text("original"))
    }

    func testRejectsMissingSessionAndInvalidText() throws {
        var sender = try ClientState()
        let bundle = try ClientState().publicBundle()
        XCTAssertThrowsError(try sender.prepare("hello", from: alice, to: bob, bundle: nil))
        for invalid in ["  \n", String(repeating: "字", count: 6000)] {
            XCTAssertThrowsError(try sender.prepare(invalid, from: alice, to: bob, bundle: bundle))
        }
        XCTAssertFalse(sender.hasSession(with: bob))
    }

    func testInvalidPrekeySignatureCannotEstablishSession() throws {
        var sender = try ClientState()
        var bundle = try ClientState().publicBundle()
        bundle.signed.signature[0] ^= 1
        XCTAssertThrowsError(try sender.prepare("hello", from: alice, to: bob, bundle: bundle))
        XCTAssertFalse(sender.hasSession(with: bob))
    }
}

extension ConversationTests {
    func testOneTimeKeyBatchIsDurableUntilUploadAndConsumedOnlyByApp() throws {
        var recipient = try ClientState()
        let beforeUpload = try recipient.preparePrekeys()
        XCTAssertEqual(beforeUpload.count, 16)
        recipient = try JSONDecoder().decode(ClientState.self, from: JSONEncoder().encode(recipient))
        XCTAssertEqual(try recipient.preparePrekeys(), beforeUpload)
        recipient.didUploadPrekeys()
        XCTAssertTrue(recipient.pendingPrekeys.isEmpty)
        var sender = try ClientState()
        var bundle = try recipient.publicBundle()
        bundle.oneTime = beforeUpload[0]
        let envelope = try sender.prepare("one time", from: alice, to: bob, bundle: bundle)
        var snapshot = recipient
        XCTAssertEqual(try snapshot.receive(envelope, from: alice, to: bob), .text("one time"))
        XCTAssertEqual(try recipient.receive(envelope, from: alice, to: bob), .text("one time"))
        let next = try recipient.preparePrekeys()
        XCTAssertTrue(Set(next.map(\.id)).isDisjoint(with: beforeUpload.map(\.id)))
        var impostor = try ClientState()
        let third = UUID()
        let reuse = try impostor.prepare("reused", from: third, to: bob, bundle: bundle)
        XCTAssertThrowsError(try recipient.receive(reuse, from: third, to: bob))
    }
}
