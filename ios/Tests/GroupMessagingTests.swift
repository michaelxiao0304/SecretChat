// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class GroupMessagingTests: XCTestCase {
    private struct Fixture {
        let group: GroupDescriptor
        var devices: [Profile]
        var peers: [Contact]

        init() throws {
            var states = try (0..<3).map { _ in try Profile() }
            let accounts = (0..<3).map { index in Account(accountId: UUID(), deviceId: UUID(), token: String(index)) }
            peers = try zip(states, accounts).map { profile, account in
                Contact(accountId: account.accountId, deviceId: account.deviceId,
                        identityKey: try profile.crypto.publicBundle().identity, blocked: false)
            }
            group = GroupDescriptor(id: UUID(), title: "山野小队", ownerId: accounts[0].accountId, members: accounts.map(\.accountId))
            for i in states.indices {
                states[i].account = accounts[i]
                try states[i].installGroup(group)
                try states[i].setGroupContacts(peers.filter { $0.id != accounts[i].accountId }, for: group.id)
            }
            devices = states
        }

        mutating func send(_ text: String, from index: Int, now: Int64 = 1) throws -> [Outgoing] {
            let bundles = try Dictionary(uniqueKeysWithValues: devices.indices.filter { $0 != index }.map {
                (peers[$0].id, try devices[$0].crypto.publicBundle())
            })
            let previous = devices[index].outbox.count
            try devices[index].queueGroup(text, groupID: group.id, bundles: bundles, now: now)
            return Array(devices[index].outbox.dropFirst(previous))
        }

        func incoming(_ packet: Outgoing, from index: Int, groupID: UUID?) -> Incoming {
            Incoming(sequence: 1, reference: UUID(), messageId: packet.messageId, senderAccountId: peers[index].id,
                     senderDeviceId: peers[index].deviceId, expiresAtMs: packet.expiresAtMs, ciphertext: packet.ciphertext,
                     groupId: groupID)
        }
    }

    func testThreeMembersDecryptIntoTheSameGroupWithoutCreatingDirectChats() throws {
        var f = try Fixture()
        let first = try f.send("第一条", from: 0), second = try f.send("第二条", from: 0, now: 2)
        XCTAssertEqual(Set(first.map(\.messageId)).count, 2)
        for i in [1, 2] {
            let newest = try XCTUnwrap(second.first { $0.recipientAccountId == f.peers[i].id })
            let oldest = try XCTUnwrap(first.first { $0.recipientAccountId == f.peers[i].id })
            for packet in [newest, oldest, newest] {
                let incoming = f.incoming(packet, from: 0, groupID: f.group.id)
                try f.devices[i].consume(incoming, now: 3)
            }
            let messages = try XCTUnwrap(f.devices[i].groups?.first?.messages)
            XCTAssertEqual(messages.map(\.text), ["第二条","第一条"])
            XCTAssertEqual(Set(messages.map(\.id)), Set(f.devices[0].groups!.first!.messages.map(\.id)))
            XCTAssertTrue(f.devices[i].messages.isEmpty)
        }
        let reply = try f.send("收到", from: 1)
        let packet = try XCTUnwrap(reply.first { $0.recipientAccountId == f.peers[0].id })
        let envelope = f.incoming(packet, from: 1, groupID: f.group.id)
        try f.devices[0].consume(envelope, now: 4)
        XCTAssertEqual(f.devices[0].groups?.first?.messages.last?.text, "收到")
    }

    func testRejectsRouteSwapsAndChangedRosterWithoutLosingTheValidPacket() throws {
        var f = try Fixture()
        let packets = try f.send("群专用", from: 0)
        let packet = try XCTUnwrap(packets.first { $0.recipientAccountId == f.peers[1].id })
        f.devices[1].contacts = [f.peers[0]]
        let stripped = f.incoming(packet, from: 0, groupID: nil)
        try f.devices[1].consume(stripped, now: 3)
        XCTAssertTrue(f.devices[1].messages.isEmpty)
        let valid = f.incoming(packet, from: 0, groupID: f.group.id)
        try f.devices[1].consume(valid, now: 3)
        XCTAssertEqual(f.devices[1].groups?.first?.messages.count, 1)
        var altered = f.group.members
        altered[2] = UUID()
        let forged = GroupDescriptor(id: f.group.id, title: f.group.title, ownerId: f.group.ownerId, members: altered)
        try f.devices[1].mergeGroups([forged])
        XCTAssertThrowsError(try f.devices[1].groupRecipients(f.group.id))
        XCTAssertEqual(f.devices[1].groups?.first?.messages.first?.text, "群专用")
    }

    func testRecipientChangePausesTheWholeFanoutAndReceiptNeverMutatesDirectHistory() throws {
        var f = try Fixture()
        let first = try f.send("未确认", from: 0)
        let firstCopy = first[0]
        f.devices[0].accept(firstCopy, reference: UUID())
        XCTAssertEqual(f.devices[0].outbox, [first[1]])
        XCTAssertTrue(f.devices[0].messages.isEmpty)
        let restored = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(f.devices[0]))
        XCTAssertEqual(restored.outbox, f.devices[0].outbox)
        var peers = [f.peers[1], f.peers[2]]
        peers[1].blocked = true
        try f.devices[0].setGroupContacts(peers, for: f.group.id)
        XCTAssertThrowsError(try f.devices[0].queueGroup("暂停", groupID: f.group.id, bundles: [:], now: 5))
        XCTAssertEqual(f.devices[0].groups?.first?.messages.count, 1)
        XCTAssertFalse(f.devices[0].canRetry(first[1]))
    }

    func testAuthenticatedGroupBindingAndDirectTextMustAgreeWithTransport() throws {
        let f = try Fixture()
        let alice = f.peers[0], bob = f.peers[1]
        var sender = f.devices[0], receiver = f.devices[1]
        sender.contacts = [bob]
        receiver.contacts = [alice]
        let bundle = try receiver.crypto.publicBundle()
        let direct = try sender.queue("不属于群", for: bob, bundle: bundle, now: 1)
        try receiver.consume(f.incoming(direct, from: 0, groupID: f.group.id), now: 2)
        XCTAssertTrue(receiver.groups![0].messages.isEmpty)
        try receiver.consume(f.incoming(direct, from: 0, groupID: nil), now: 2)
        XCTAssertEqual(receiver.messages.first?.text, "不属于群")

        let incorrect = GroupText(groupId: f.group.id, groupMessageId: UUID(),
                                  rosterHash: String(repeating: "0", count: 64), text: "错误的名单")
        let encrypted = try sender.crypto.prepare(.groupText(incorrect), from: alice.id, to: bob.id)
        let packet = Outgoing(recipientAccountId: bob.id, recipientDeviceId: bob.deviceId, messageId: encrypted.id,
                              expiresAtMs: 3000, ciphertext: encrypted.ciphertext, groupId: f.group.id)
        try receiver.consume(f.incoming(packet, from: 0, groupID: f.group.id), now: 3)
        XCTAssertTrue(receiver.groups![0].messages.isEmpty)
        XCTAssertEqual(receiver.messages.count, 1)
    }

    func testFanoutRollsBackEarlierRatchetsWhenAnotherPrekeyIsInvalid() throws {
        var f = try Fixture()
        let sorted = try f.devices[0].groupRecipients(f.group.id)
        let bundle = try XCTUnwrap(f.devices.first { $0.account?.accountId == sorted[0].id }).crypto.publicBundle()
        // The first peer can be encrypted successfully, but the following peer's key is wrong.
        let keys = [sorted[0].id:bundle, sorted[1].id:bundle]
        XCTAssertThrowsError(try f.devices[0].queueGroup("不会被部分提交", groupID: f.group.id, bundles: keys, now: 1))
        XCTAssertTrue(f.devices[0].outbox.isEmpty)
        XCTAssertTrue(f.devices[0].groups![0].messages.isEmpty)
        XCTAssertFalse(f.devices[0].crypto.hasSession(with: sorted[0].id))
    }

    @MainActor func testGroupDirectoryOutageDefersOnlyGroupCiphertextAcrossRestart() async throws {
        var f = try Fixture()
        let now = milliseconds()
        let packets = try f.send("延后解密", from: 0, now: now)
        let groupPacket = try XCTUnwrap(packets.first { $0.recipientAccountId == f.peers[1].id })
        f.devices[0].contacts = [f.peers[1]]
        let direct = try f.devices[0].queue("先显示这条", for: f.peers[1], bundle: nil, now: now)
        let first = f.incoming(groupPacket, from: 0, groupID: f.group.id)
        var second = f.incoming(direct, from: 0, groupID: nil)
        second = Incoming(sequence: 2, reference: second.reference, messageId: second.messageId,
                          senderAccountId: second.senderAccountId, senderDeviceId: second.senderDeviceId,
                          expiresAtMs: second.expiresAtMs, ciphertext: second.ciphertext)
        var restored = false
        var acked: Set<String> = []
        let api = try Service(base: "https://test.invalid") { request in
            let url = try XCTUnwrap(request.url)
            if url.path.hasPrefix("/api/mailbox/envelopes") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-SecretChat-Groups"), "1")
            }
            switch url.path {
            case "/api/contacts": return try httpReply(200, JSONEncoder().encode([f.peers[0]]))
            case "/api/groups":
                return try restored ? httpReply(200, JSONEncoder().encode([f.group])) : httpReply(404, Data())
            case "/api/groups/" + f.group.id.wire + "/contacts":
                return try httpReply(200, JSONEncoder().encode([f.peers[0], f.peers[2]]))
            case "/api/mailbox/envelopes":
                let letters = restored ? [] : [first, second]
                let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(letters))
                return try httpReply(200, JSONSerialization.data(withJSONObject: [
                    "envelopes":body, "through":2, "nextAfter":2, "done":true]))
            default:
                XCTAssertTrue(url.path.hasSuffix("/ack"))
                acked.insert(url.pathComponents[url.pathComponents.count-2])
                return try httpReply(204, Data())
            }
        }
        var state = f.devices[1]
        try await MailboxSync(service: api).run(from: state) { state = $0 }
        XCTAssertEqual(acked, [second.reference.wire])
        XCTAssertEqual(state.cursor, 2)
        XCTAssertEqual(state.messages.first?.text, "先显示这条")
        XCTAssertEqual(state.deferredGroupEnvelopes?.count, 1)
        restored = true
        state = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(state))
        try await MailboxSync(service: api).run(from: state) { state = $0 }
        XCTAssertEqual(acked, [first.reference.wire, second.reference.wire])
        XCTAssertEqual(state.groups?.first?.messages.first?.text, "延后解密")
        XCTAssertNil(state.deferredGroupEnvelopes)
    }

    @MainActor func testUpgradeRescansOldMixedMailboxExactlyOnceAfterDurableSnapshot() async throws {
        var state = try Profile()
        state.cursor = 9
        let snapshot = try JSONEncoder().encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
        object.removeValue(forKey: "groupMailboxVersion")
        state = try JSONDecoder().decode(Profile.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(state.groupMailboxVersion)
        var cursors: [String] = []
        let api = try Service(base: "https://test.invalid") { request in
            let url = try XCTUnwrap(request.url)
            if url.path == "/api/contacts" { return try httpReply(200, Data("[]".utf8)) }
            XCTAssertEqual(url.path, "/api/mailbox/envelopes")
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            cursors.append(try XCTUnwrap(query.first { $0.name == "after" }?.value))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SecretChat-Groups"), "1")
            return try httpReply(200, Data(#"{"envelopes":[],"through":9,"nextAfter":9,"done":true}"#.utf8))
        }
        let sync = MailboxSync(service: api)
        do {
            try await sync.run(from: state) { _ in throw CocoaError(.fileWriteOutOfSpace) }
            XCTFail("Expected a failed snapshot")
        } catch { XCTAssertNil(state.groupMailboxVersion) }
        try await sync.run(from: state) { state = $0 }
        XCTAssertEqual(state.groupMailboxVersion, 1)
        state = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(state))
        try await sync.run(from: state) { state = $0 }
        XCTAssertEqual(cursors, ["0", "0", "9"])
    }

    func testNoticeFetchAdvertisesGroupCapabilityAndTransportIncludesOnlyItsGroupID() async throws {
        var f = try Fixture()
        let packet = try XCTUnwrap(f.send("hello", from: 0).first)
        let incoming = f.incoming(packet, from: 0, groupID: f.group.id)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(packet)) as? [String:Any])
        XCTAssertEqual(object["groupId"] as? String, f.group.id.wire)
        XCTAssertNil(object["rosterHash"])
        XCTAssertNil(object["groupMessageId"])
        let api = try Service(base: "https://test.invalid") { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-SecretChat-Groups"), "1")
            return try httpReply(200, JSONEncoder().encode(incoming))
        }
        let decoded = try await api.envelope(incoming.reference)
        XCTAssertEqual(decoded.groupId, f.group.id)
    }
}
