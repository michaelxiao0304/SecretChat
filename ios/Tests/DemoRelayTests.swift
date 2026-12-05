// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

@MainActor
final class DemoRelayTests: XCTestCase {
    private struct Phone {
        var profile: Profile
        let account: Account
        let contact: Contact
        let api: Service

        @MainActor init(_ relay: DemoRelay) throws {
            profile = try Profile()
            account = Account(accountId: UUID(), deviceId: UUID(), token: UUID().wire)
            profile.account = account
            let bundle = try profile.crypto.publicBundle()
            contact = Contact(accountId: account.accountId, deviceId: account.deviceId, identityKey: bundle.identity, blocked: false)
            try relay.add(account, bundle: bundle)
            api = try relay.service(DemoRelay.base, account.token)
        }
    }

    func testEncryptedMessageRequiresRecipientAcknowledgementAndRetriesHaveStableReferences() async throws {
        let relay = DemoRelay()
        var alice = try Phone(relay), bob = try Phone(relay)
        let outsider = try Phone(relay)
        relay.directory.befriend(alice.contact.id, bob.contact.id)
        alice.profile.contacts = try await alice.api.contacts()
        bob.profile.contacts = try await bob.api.contacts()
        let keys = try bob.profile.crypto.preparePrekeys()
        try await bob.api.upload(prekeys: keys)
        let bundle = try await alice.api.bundle(for: bob.contact)
        XCTAssertNotNil(bundle.oneTime)
        try await bob.api.upload(prekeys: keys)
        let remaining = try await bob.api.remainingPrekeys()
        XCTAssertEqual(Int(remaining), keys.count - 1)
        let packet = try alice.profile.queue("演示密文", for: bob.contact, bundle: bundle, now: milliseconds())
        let reference = try await alice.api.submit(packet)
        let retry = try await alice.api.submit(packet)
        XCTAssertEqual(reference, retry)
        let page = try await bob.api.page(after: 0, through: nil)
        XCTAssertEqual(page.envelopes.map(\.reference), [reference])
        let replay = try await bob.api.envelope(reference)
        try bob.profile.consume(replay, now: milliseconds())
        XCTAssertEqual(bob.profile.messages.map(\.text), ["演示密文"])
        let beforeAck = try await alice.api.outcome(reference)
        XCTAssertEqual(beforeAck, .accepted)
        do { try await outsider.api.acknowledge(reference); XCTFail("A third device acknowledged the message") }
        catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        try await bob.api.acknowledge(reference)
        try await bob.api.acknowledge(reference)
        let afterLostReceipt = try await alice.api.submit(packet)
        XCTAssertEqual(afterLostReceipt, reference)
        let conflicting = Outgoing(recipientAccountId: bob.contact.id, recipientDeviceId: bob.contact.deviceId,
                                   messageId: packet.messageId, expiresAtMs: packet.expiresAtMs, ciphertext: Data([0x23]))
        do { _ = try await alice.api.submit(conflicting); XCTFail("Conflicting reuse of an acknowledged message ID") }
        catch let failure as Service.Failure { XCTAssertEqual(failure.status, 409) }
        let afterAck = try await alice.api.outcome(reference)
        XCTAssertEqual(afterAck, .received)
        let drained = try await bob.api.page(after: 0, through: page.through)
        XCTAssertTrue(drained.envelopes.isEmpty)
        XCTAssertThrowsError(try relay.service("https://example.com", alice.account.token))
        XCTAssertThrowsError(try relay.service("https://demo.invalid.example.com", alice.account.token))
        XCTAssertThrowsError(try relay.service(DemoRelay.base, "unknown"))
    }

    func testScopedChunkDownloadSupportsRetryAndOnlyTheIntendedDeviceCanDecrypt() async throws {
        let relay = DemoRelay()
        let alice = try Phone(relay), bob = try Phone(relay), outsider = try Phone(relay)
        relay.directory.befriend(alice.contact.id, bob.contact.id)
        let bytes = Data(repeating: 0x53, count: AttachmentUpload.chunkSize + 17)
        let (file, sealed) = try AttachmentDraft(kind: .file, name: "演示.bin", bytes: bytes).seal()
        let upload = AttachmentUpload(id: file.id, cacheTag: file.cacheTag, sealedCount: sealed.count,
                                      recipientAccountId: bob.contact.id, groupId: nil, packets: [])
        try await alice.api.reserveAttachment(upload)
        for index in 0..<upload.chunkCount {
            let start = index * AttachmentUpload.chunkSize, end = min(start + AttachmentUpload.chunkSize, sealed.count)
            let chunk = sealed.subdata(in: start..<end)
            try await alice.api.putAttachmentChunk(chunk, id: upload.id, index: index)
            try await alice.api.putAttachmentChunk(chunk, id: upload.id, index: index)
        }
        let download = try await bob.api.downloadAttachment(file)
        XCTAssertEqual(try file.open(download), bytes)
        do { _ = try await outsider.api.downloadAttachment(file); XCTFail("An unrelated account read the attachment") }
        catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        relay.close()
        do { _ = try await bob.api.downloadAttachment(file); XCTFail("Closing the demo must invalidate existing clients") }
        catch ClientError.missingAccount {}
    }

    func testGroupScopeAllowsAFellowMemberButNotADirectConversationOrUnrelatedGroup() async throws {
        let relay = DemoRelay()
        let owner = try Phone(relay), alice = try Phone(relay), bob = try Phone(relay)
        relay.directory.befriend(owner.contact.id, alice.contact.id)
        relay.directory.befriend(owner.contact.id, bob.contact.id)
        let group = try await owner.api.createGroup(id: UUID(), title: "示例群", members: [owner.contact.id, alice.contact.id, bob.contact.id])
        let scoped = try await alice.api.bundle(for: bob.contact, groupID: group.id)
        XCTAssertEqual(scoped.identity, bob.contact.identityKey)
        do { _ = try await alice.api.bundle(for: bob.contact); XCTFail("Group membership did not establish a direct contact") }
        catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        do { _ = try await alice.api.bundle(for: bob.contact, groupID: UUID()); XCTFail("Unknown group") }
        catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        let (file, sealed) = try AttachmentDraft(kind: .file, name: "群文件", bytes: Data()).seal()
        let manifest = AttachmentUpload(id: file.id, cacheTag: file.cacheTag, sealedCount: sealed.count,
                                        recipientAccountId: nil, groupId: group.id, packets: [])
        try await alice.api.reserveAttachment(manifest)
        try await alice.api.putAttachmentChunk(sealed, id: file.id, index: 0)
        let fromGroup = try await bob.api.downloadAttachment(file)
        XCTAssertEqual(fromGroup, sealed)
    }

    func testPaginationKeepsItsSnapshotWhileNewLettersArrive() async throws {
        let relay = DemoRelay()
        let alice = try Phone(relay), bob = try Phone(relay)
        relay.directory.befriend(alice.contact.id, bob.contact.id)
        func sendPacket() async throws -> UUID {
            let packet = Outgoing(recipientAccountId: bob.contact.id, recipientDeviceId: bob.contact.deviceId, messageId: UUID(),
                                  expiresAtMs: milliseconds() + 60_000, ciphertext: Data([1, 2, 3]))
            return try await alice.api.submit(packet)
        }
        var references: [UUID] = []
        for _ in 0..<51 { references.append(try await sendPacket()) }
        let first = try await bob.api.page(after: 0, through: nil)
        XCTAssertFalse(first.done)
        XCTAssertEqual(first.envelopes.map(\.reference), Array(references.prefix(50)))
        let late = try await sendPacket()
        let last = try await bob.api.page(after: first.nextAfter, through: first.through)
        XCTAssertTrue(last.done)
        XCTAssertEqual(last.envelopes.map(\.reference), Array(references.suffix(1)))
        let next = try await bob.api.page(after: last.nextAfter, through: nil)
        XCTAssertEqual(next.envelopes.map(\.reference), [late])
    }

    func testIdleReadsAndRejectedWritesLeaveTheSynchronizationRevisionUnchanged() async throws {
        let relay = DemoRelay()
        let alice = try Phone(relay), bob = try Phone(relay)
        let idle = relay.revision
        _ = try await alice.api.contacts()
        _ = try await alice.api.page(after: 0, through: nil)
        do { _ = try await alice.api.bundle(for: bob.contact); XCTFail("No relationship") }
        catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        XCTAssertEqual(relay.revision, idle)
        try await alice.api.setNickname("演示访客")
        XCTAssertGreaterThan(relay.revision, idle)
        let edit = relay.revision
        try await alice.api.bind(token: Data([1, 2]))
        XCTAssertGreaterThan(relay.revision, edit)
    }
}
