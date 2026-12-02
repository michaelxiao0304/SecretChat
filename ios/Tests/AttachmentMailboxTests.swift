// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

final class AttachmentMailboxTests: XCTestCase {
    private final class Device {
        var profile: Profile
        let contact: Contact

        init() throws {
            profile = try Profile()
            let account = Account(accountId: UUID(), deviceId: UUID(), token: "unit-test")
            profile.account = account
            contact = Contact(accountId: account.accountId, deviceId: account.deviceId,
                              identityKey: try profile.crypto.publicBundle().identity, blocked: false)
        }

        func envelope(_ packet: Outgoing, group: UUID? = nil) -> Incoming {
            Incoming(sequence: 1, reference: UUID(), messageId: packet.messageId, senderAccountId: contact.id,
                     senderDeviceId: contact.deviceId, expiresAtMs: packet.expiresAtMs,
                     ciphertext: packet.ciphertext, groupId: group)
        }
    }

    func testDirectEncryptedFileCanBeOpenedAndRecalledEvenWhenItsOfferIsReplayed() throws {
        let alice = try Device(), bob = try Device()
        alice.profile.contacts = [bob.contact]
        bob.profile.contacts = [alice.contact]
        let bytes = Data("仅收件人可打开的文档".utf8)
        let (file, sealed) = try AttachmentDraft(kind: .file, name: "meeting-notes.txt", bytes: bytes).seal()
        try alice.profile.queueAttachment(file, to: bob.contact, bundle: bob.profile.crypto.publicBundle(), now: 1, burn: nil)
        let packet = try XCTUnwrap(alice.profile.outbox.first)
        let outgoing = try XCTUnwrap(alice.profile.messages.first)
        XCTAssertNil(packet.groupId)
        XCTAssertNil(packet.ciphertext.range(of: Data(file.name.utf8)))
        XCTAssertNil(packet.ciphertext.range(of: bytes))
        try bob.profile.consume(alice.envelope(packet), now: 2)
        let received = try XCTUnwrap(bob.profile.messages.first?.attachment)
        XCTAssertEqual(received, file)
        XCTAssertEqual(try received.open(sealed), bytes)
        XCTAssertTrue(bob.profile.readableAttachment(received, now: 2))

        try alice.profile.recall(outgoing, for: bob.contact, now: 3)
        let recall = try XCTUnwrap(alice.profile.outbox.first)
        XCTAssertNotEqual(recall.messageId, packet.messageId)
        XCTAssertTrue(alice.profile.attachmentUploads?.isEmpty == true)
        XCTAssertFalse(alice.profile.readableAttachment(file, now: 3))
        try bob.profile.consume(alice.envelope(recall), now: 4)
        try bob.profile.consume(alice.envelope(packet), now: 5)
        XCTAssertEqual(bob.profile.messages.count, 1)
        XCTAssertEqual(bob.profile.messages.first?.recallState, .recalled)
        XCTAssertNil(bob.profile.messages.first?.attachment)
        XCTAssertFalse(bob.profile.readableAttachment(received, now: 5))
        try alice.profile.consume(bob.envelope(try XCTUnwrap(bob.profile.outbox.first)), now: 6)
        XCTAssertEqual(alice.profile.messages.first?.recallState, .processed)
    }

    func testDirectBurnFileIsReadableOnlyBetweenExplicitOpenAndDeadline() throws {
        let alice = try Device(), bob = try Device()
        alice.profile.contacts = [bob.contact]
        bob.profile.contacts = [alice.contact]
        let (file, _) = try AttachmentDraft(kind: .file, name: "timed.txt", bytes: Data([1, 2])).seal()
        try alice.profile.queueAttachment(file, to: bob.contact, bundle: bob.profile.crypto.publicBundle(),
                                          now: 1, burn: .thirtySeconds)
        let packet = try XCTUnwrap(alice.profile.outbox.first)
        try bob.profile.consume(alice.envelope(packet), now: 2)
        XCTAssertFalse(bob.profile.readableAttachment(file, now: 100_000))
        XCTAssertNil(bob.profile.nextBurnDeadlineMs)
        XCTAssertTrue(bob.profile.openBurnMessage(id: packet.messageId, sender: alice.contact.id, group: nil, now: 100_000))
        XCTAssertTrue(bob.profile.readableAttachment(file, now: 129_999))
        XCTAssertFalse(bob.profile.readableAttachment(file, now: 130_000))
        XCTAssertTrue(bob.profile.purgeBurnMessages(now: 130_000))
        XCTAssertTrue(bob.profile.messages.isEmpty)
        XCTAssertFalse(bob.profile.attachmentCacheTags.contains(file.cacheTag))
    }

    func testGroupPhotoRequiresTheEncryptedRosterAndBurnsIndependentlyForEachRecipient() throws {
        let alice = try Device(), bob = try Device(), cara = try Device()
        let devices = [alice, bob, cara], members = devices.map(\.contact)
        let group = GroupDescriptor(id: UUID(), title: "附件", ownerId: alice.contact.id, members: members.map(\.id))
        for device in devices {
            device.profile.contacts = members.filter { $0.id != device.contact.id }
            try device.profile.installGroup(group)
            try device.profile.setGroupContacts(device.profile.contacts, for: group.id)
        }
        let bytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX8sAAAAASUVORK5CYII="))
        let (photo, sealed) = try AttachmentDraft(kind: .image, name: "group-photo.jpg", bytes: bytes).seal()
        let bundles = try Dictionary(uniqueKeysWithValues: [bob, cara].map { ($0.contact.id, try $0.profile.crypto.publicBundle()) })
        try alice.profile.queueGroupAttachment(photo, groupID: group.id, bundles: bundles, now: 10, burn: .thirtySeconds)
        let packets = alice.profile.outbox
        let local = try XCTUnwrap(alice.profile.groups?.first?.messages.first)
        let upload = try XCTUnwrap(alice.profile.attachmentUploads?.first)
        XCTAssertEqual(alice.profile.attachmentUploads?.count, 1)
        XCTAssertEqual(upload.groupId, group.id)
        XCTAssertNil(upload.recipientAccountId)
        XCTAssertEqual(upload.packets, Set(packets.map(\.messageId)))
        XCTAssertEqual(Set(packets.map(\.ciphertext)).count, 2)

        for recipient in [bob, cara] {
            let packet = try XCTUnwrap(packets.first { $0.recipientAccountId == recipient.contact.id })
            try recipient.profile.consume(alice.envelope(packet), now: 11)
            XCTAssertTrue(recipient.profile.messages.isEmpty)
            XCTAssertTrue(recipient.profile.groups?.first?.messages.isEmpty == true)
            try recipient.profile.consume(alice.envelope(packet, group: group.id), now: 12)
            let row = try XCTUnwrap(recipient.profile.groups?.first?.messages.first)
            XCTAssertEqual(row.id, local.id)
            XCTAssertEqual(row.sender, alice.contact.id)
            XCTAssertEqual(try XCTUnwrap(row.attachment).open(sealed), bytes)
            XCTAssertFalse(recipient.profile.readableAttachment(photo, now: 12))
        }
        let forged = AttachmentGroupRoute(id: group.id, messageID: UUID(), rosterHash: String(repeating: "0", count: 64))
        let wrongRoster = AttachmentOffer(attachment: photo, burnDuration: nil, group: forged)
        let wrongPacket = try alice.profile.crypto.prepare(.attachment(wrongRoster), from: alice.contact.id, to: bob.contact.id)
        let wrongEnvelope = alice.profile.enqueue(wrongPacket, for: bob.contact, now: 13, groupID: group.id)
        try bob.profile.consume(alice.envelope(wrongEnvelope, group: group.id), now: 14)
        XCTAssertEqual(bob.profile.groups?.first?.messages.map(\.id), [local.id])
        XCTAssertTrue(bob.profile.openBurnMessage(id: local.id, sender: alice.contact.id, group: group.id, now: 20))
        XCTAssertTrue(bob.profile.readableAttachment(photo, now: 30_019))
        XCTAssertFalse(bob.profile.readableAttachment(photo, now: 30_020))
        XCTAssertTrue(bob.profile.purgeBurnMessages(now: 30_020))
        XCTAssertTrue(bob.profile.groups?.first?.messages.isEmpty == true)
        XCTAssertFalse(cara.profile.purgeBurnMessages(now: 30_020))
        XCTAssertTrue(cara.profile.openBurnMessage(id: local.id, sender: alice.contact.id, group: group.id, now: 30_021))
        XCTAssertTrue(cara.profile.readableAttachment(photo, now: 30_021))

        let route = AttachmentGroupRoute(id: group.id, messageID: local.id, rosterHash: group.rosterHash)
        let replay = AttachmentOffer(attachment: photo, burnDuration: .thirtySeconds, group: route)
        let newPacket = try alice.profile.crypto.prepare(.attachment(replay), from: alice.contact.id, to: bob.contact.id)
        let reencrypted = alice.profile.enqueue(newPacket, for: bob.contact, now: 30_022, groupID: group.id)
        try bob.profile.consume(alice.envelope(reencrypted, group: group.id), now: 30_023)
        XCTAssertTrue(bob.profile.groups?.first?.messages.isEmpty == true)
    }

    func testAttachmentManifestRejectsPlaintextFallbackInvalidKeyAndWrongRoster() throws {
        let (file, _) = try AttachmentDraft(kind: .file, name: "a.txt", bytes: Data([1])).seal()
        let route = AttachmentGroupRoute(id: UUID(), messageID: UUID(), rosterHash: String(repeating: "a", count: 64))
        let offer = AttachmentOffer(attachment: file, burnDuration: .fiveMinutes, group: route)
        let content = try MessageContent(sender: UUID(), recipient: UUID(), body: .attachment(offer))
        let encoded = try JSONEncoder().encode(content)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["id", "sender", "recipient", "kind", "offer"])
        XCTAssertEqual(try JSONDecoder().decode(MessageContent.self, from: encoded).body, .attachment(offer))
        let mixed = try JSONSerialization.data(withJSONObject: json.merging(["text": file.name]) { _, new in new })
        XCTAssertThrowsError(try JSONDecoder().decode(MessageContent.self, from: mixed))

        let fields = try XCTUnwrap(json["offer"] as? [String: Any])
        var invalidFile = try XCTUnwrap(fields["attachment"] as? [String: Any])
        invalidFile["key"] = Data([0]).base64EncodedString()
        let invalidOffer = fields.merging(["attachment": invalidFile]) { _, new in new }
        let invalid = try JSONSerialization.data(withJSONObject: json.merging(["offer": invalidOffer]) { _, new in new })
        XCTAssertThrowsError(try JSONDecoder().decode(MessageContent.self, from: invalid))

        let badRoute = AttachmentGroupRoute(id: route.id, messageID: route.messageID, rosterHash: "bad")
        XCTAssertThrowsError(try MessageContent(sender: content.sender, recipient: content.recipient,
            body: .attachment(AttachmentOffer(attachment: file, burnDuration: nil, group: badRoute))))
    }

    @MainActor
    func testInterruptedChunkResumesFromEncryptedSnapshotWhileOtherMailIsDelivered() async throws {
        let alice = try Device(), bob = try Device()
        alice.profile.contacts = [bob.contact]
        bob.profile.contacts = [alice.contact]
        let draft = try AttachmentDraft(kind: .file, name: "private-name.bin",
                                        bytes: Data(repeating: 0x75, count: AttachmentUpload.chunkSize + 64))
        let (file, sealed) = try draft.seal()
        try alice.profile.queueAttachment(file, to: bob.contact, bundle: bob.profile.crypto.publicBundle(), now: 1, burn: nil)
        let manifest = try XCTUnwrap(alice.profile.outbox.first)
        let ordinary = try alice.profile.queue("同一会话的新消息", for: bob.contact, bundle: nil, now: 2)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = try Vault(directory: url, key: SymmetricKey(size: .bits256))
        try vault.cacheAttachment(sealed, tag: file.cacheTag)
        try vault.save(alice.profile)

        let reservation = "/api/attachments/" + file.id.wire
        var chunkAttempts: [Int] = [], submitted: [Outgoing] = []
        var remote: [Int: Data] = [:]
        var disconnected = false
        let service = try Service(base: "https://unit.invalid") { request in
            let path = try XCTUnwrap(request.url?.path)
            if path == "/api/contacts" { return try httpReply(200, JSONEncoder().encode([bob.contact])) }
            if path == reservation {
                XCTAssertTrue(submitted.contains(ordinary))
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
                XCTAssertEqual(Set(fields.keys), ["byteCount", "recipientAccountId"])
                XCTAssertEqual(fields["recipientAccountId"] as? String, bob.contact.id.wire)
                XCTAssertEqual(fields["byteCount"] as? Int, sealed.count)
                return try httpReply(204, Data())
            }
            if path.hasPrefix(reservation + "/chunks/") {
                let index = try XCTUnwrap(Int(path.components(separatedBy: "/").last ?? ""))
                if request.httpMethod == "GET" { return try httpReply(200, XCTUnwrap(remote[index])) }
                chunkAttempts.append(index)
                let chunk = try XCTUnwrap(request.httpBody)
                if let accepted = remote[index] { XCTAssertEqual(accepted, chunk) }
                remote[index] = chunk
                if index == 1 && !disconnected {
                    disconnected = true
                    throw URLError(.networkConnectionLost)
                }
                return try httpReply(204, Data())
            }
            if path == "/api/mailbox/envelopes", request.httpMethod == "POST" {
                let packet = try JSONDecoder().decode(Outgoing.self, from: XCTUnwrap(request.httpBody))
                submitted.append(packet)
                return try httpReply(202, JSONSerialization.data(withJSONObject: [
                    "reference": packet.messageId.wire, "expiresAtMs": packet.expiresAtMs
                ]))
            }
            if path == "/api/mailbox/envelopes" {
                return try httpReply(200, Data(#"{"through":0,"nextAfter":0,"done":true,"envelopes":[]}"#.utf8))
            }
            if path.hasPrefix("/api/mailbox/outcomes/") {
                return try httpReply(200, JSONSerialization.data(withJSONObject: [
                    "reference": String(path.suffix(36)), "status": "received"
                ]))
            }
            XCTFail("Unexpected mailbox request")
            throw ClientError.invalidEnvelope
        }
        let sync = MailboxSync(service: service, clock: { 3 }, readAttachment: vault.attachmentCiphertext)
        do { try await sync.run(from: alice.profile, persist: vault.save); XCTFail("Expected lost chunk response") }
        catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertEqual(submitted, [ordinary])
        XCTAssertEqual(chunkAttempts, [0, 1])
        let snapshot = try XCTUnwrap(vault.load())
        XCTAssertEqual(snapshot.attachmentUploads?.first?.nextChunk, 1)
        XCTAssertEqual(snapshot.attachmentUploads?.first?.lastFailure, .network)
        XCTAssertEqual(snapshot.outbox, [manifest])
        XCTAssertEqual(snapshot.messages.first { $0.id == ordinary.messageId }?.status, .received)

        let resumed = MailboxSync(service: service, clock: { 4 }, readAttachment: vault.attachmentCiphertext)
        try await resumed.run(from: snapshot, persist: vault.save)
        XCTAssertEqual(chunkAttempts, [0, 1, 1])
        XCTAssertEqual(submitted, [ordinary, manifest])
        XCTAssertTrue(try XCTUnwrap(vault.load()).outbox.isEmpty)
        XCTAssertTrue(try XCTUnwrap(vault.load()?.attachmentUploads).isEmpty)
        for packet in submitted { try bob.profile.consume(alice.envelope(packet), now: 5) }
        XCTAssertEqual(bob.profile.messages.first?.text, "同一会话的新消息")
        let received = try XCTUnwrap(bob.profile.messages.last?.attachment)
        let download = try await service.downloadAttachment(received)
        XCTAssertEqual(download, sealed)
        XCTAssertEqual(try received.open(download), draft.bytes)
    }
}
