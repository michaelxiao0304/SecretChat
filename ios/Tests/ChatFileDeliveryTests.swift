// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class ChatFileDeliveryTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testDirectBinaryFileSpansTwoHTTPChunksAndOpensOnAnotherDevice() async throws {
        var bytes = Data(repeating: 0xff, count: FileDeliveryRelay.chunkBytes + 73)
        bytes[0] = 0
        bytes[FileDeliveryRelay.chunkBytes] = 17
        try await deliver(bytes, name: "采样记录.scblob", inGroup: false)
    }

    func testGroupEmptyFileReachesBothMembersOnceAfterLostEnvelopeResponseAndRestart() async throws {
        try await deliver(Data(), name: "空文件", inGroup: true)
    }

    private func deliver(_ bytes: Data, name: String, inGroup: Bool) async throws {
        let relay = FileDeliveryRelay()
        var devices: [DeviceModel] = []
        var vaults: [Vault] = []
        for _ in 0..<(inGroup ? 3 : 2) {
            let account = Account(accountId: UUID(), deviceId: UUID(), token: UUID().wire)
            let vault = try Vault(directory: directory.appending(path: account.deviceId.wire), key: SymmetricKey(size: .bits256))
            let model = DeviceModel(openVault: { vault }, makeService: relay.service)
            model.open()
            var state = try XCTUnwrap(model.profile)
            state.server = URL(string: "https://service.test/secretchat")
            state.account = account
            try relay.add(account, bundle: state.crypto.publicBundle())
            try model.save(state)
            devices.append(model)
            vaults.append(vault)
        }
        let ids = relay.contacts.map(\.id)
        if inGroup { relay.group = GroupDescriptor(id: UUID(), title: "文件交换", ownerId: ids[0], members: ids) }
        for model in devices {
            await model.refresh()
            XCTAssertNil(model.issue)
            if let group = relay.group {
                var state = try XCTUnwrap(model.profile)
                try state.installGroup(group)
                try model.save(state)
            }
        }
        let destination: ChatDestination = relay.group.map { .group($0.id) } ?? .direct(ids[1])
        let source = directory.appending(path: name)
        try bytes.write(to: source)
        let draft = try await AttachmentImport.file(from: source)
        relay.loseNextEnvelopeReply = inGroup
        let sender = devices[0]
        await sender.perform {
            try await sender.sendAttachments([draft], to: destination, burnDuration: nil)
        }
        if inGroup {
            XCTAssertNotNil(sender.issue)
            XCTAssertEqual(relay.attempts.count, 1)
            XCTAssertEqual(try vaults[0].load()?.outbox.count, 2)
            let durable = vaults[0]
            let restarted = DeviceModel(openVault: { durable }, makeService: relay.service)
            restarted.open()
            await restarted.refresh()
            XCTAssertNil(restarted.issue)
            XCTAssertEqual(relay.attempts.count, 3)
            XCTAssertEqual(relay.attempts.first, relay.attempts.dropFirst().first)
            devices[0] = restarted
        } else { XCTAssertNil(sender.issue) }
        XCTAssertTrue(try XCTUnwrap(devices[0].profile).outbox.isEmpty)
        let sent: ChatAttachment
        if inGroup {
            sent = try XCTUnwrap(devices[0].profile?.groups?.first?.messages.first?.attachment)
        } else {
            sent = try XCTUnwrap(devices[0].profile?.messages.first?.attachment)
        }
        XCTAssertEqual(relay.reservations.count, 1)
        let reservation = try XCTUnwrap(relay.reservations[sent.id])
        XCTAssertEqual(reservation.byteCount, bytes.count + 28)
        XCTAssertEqual(reservation.recipientAccountId, inGroup ? nil : ids[1])
        XCTAssertEqual(reservation.groupId, relay.group?.id)
        let sizes = inGroup ? [28] : [FileDeliveryRelay.chunkBytes, 73 + 28]
        XCTAssertEqual(relay.uploadSizes, sizes)
        for index in 1..<devices.count {
            let model = devices[index]
            await model.refresh()
            await model.refresh()
            XCTAssertNil(model.issue)
            let state = try XCTUnwrap(model.profile)
            let received: ChatAttachment
            if inGroup {
                let rows = try XCTUnwrap(state.groups?.first?.messages)
                XCTAssertTrue(state.messages.isEmpty)
                XCTAssertEqual(rows.count, 1)
                XCTAssertEqual(rows.first?.sender, ids[0])
                received = try XCTUnwrap(rows.first?.attachment)
            } else {
                XCTAssertEqual(state.messages.count, 1)
                XCTAssertEqual(state.messages.first?.peer, ids[0])
                received = try XCTUnwrap(state.messages.first?.attachment)
            }
            XCTAssertEqual(received.kind, .file)
            XCTAssertEqual(received.id, sent.id)
            XCTAssertEqual(received.name, name)
            XCTAssertFalse(vaults[index].hasAttachment(tag: received.cacheTag))
            let opened = try await model.attachmentBytes(received)
            XCTAssertEqual(opened, bytes)
            XCTAssertEqual(relay.downloads[ids[index]], Array(sizes.indices))
        }
        let sendingDevice = devices[0]
        await sendingDevice.refresh()
        XCTAssertNil(sendingDevice.issue)
        if inGroup {
            let deliveries = try XCTUnwrap(sendingDevice.profile?.groups?.first?.messages.first?.deliveries)
            XCTAssertEqual(deliveries.map(\.status), [.received, .received])
        } else {
            XCTAssertEqual(sendingDevice.profile?.messages.first?.status, .received)
        }
    }
}

// Only the HTTP boundary is simulated. Each phone uses its own vault, Signal keys and mailbox cursor.
@MainActor
private final class FileDeliveryRelay {
    // Size accepted by the service's raw PUT /chunks/{index} contract.
    static let chunkBytes = 524_288

    struct Reservation: Decodable {
        let byteCount: Int
        let recipientAccountId: UUID?
        let groupId: UUID?
    }

    var contacts: [Contact] = []
    var group: GroupDescriptor?
    var loseNextEnvelopeReply = false
    private(set) var attempts: [Outgoing] = []
    private(set) var reservations: [UUID: Reservation] = [:]
    private(set) var uploadSizes: [Int] = []
    private(set) var downloads: [UUID: [Int]] = [:]
    private var devices: [String: Account] = [:]
    private var publicKeys: [UUID: Data] = [:]
    private var mailbox: [UUID: [Incoming]] = [:]
    private var acknowledged: Set<UUID> = []
    private var chunks: [UUID: [Int: Data]] = [:]

    func add(_ account: Account, bundle: PublicBundle) throws {
        devices[account.token] = account
        contacts.append(Contact(accountId: account.accountId, deviceId: account.deviceId, identityKey: bundle.identity, blocked: false))
        let encoder = JSONEncoder()
        let keys = try JSONSerialization.data(withJSONObject: ["registrationId": bundle.registrationId,
            "kyber": JSONSerialization.jsonObject(with: encoder.encode(bundle.kyber))])
        publicKeys[account.accountId] = try JSONSerialization.data(withJSONObject: [
            "accountId": account.accountId.wire, "deviceId": account.deviceId.wire, "identityKey": bundle.identity.base64EncodedString(),
            "signedPrekey": encoder.encode(bundle.signed).base64EncodedString(), "protocolPrekeys": keys.base64EncodedString()])
    }

    func service(_ base: String, _ token: String?) throws -> Service {
        let user = try XCTUnwrap(token.flatMap { devices[$0] })
        return try Service(base: base, token: token) { request in
            try self.handle(request, user: user)
        }
    }

    private func handle(_ request: URLRequest, user: Account) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url), path = url.path
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + user.token)
        let peers = contacts.filter { $0.id != user.accountId }
        switch (request.httpMethod, path) {
        case ("GET", "/secretchat/api/contacts"):
            return try httpReply(200, JSONEncoder().encode(peers))
        case ("GET", "/secretchat/api/keys/one-time"):
            return try httpReply(200, Data(#"{"remaining":16}"#.utf8))
        case ("GET", "/secretchat/api/groups"):
            return try httpReply(200, JSONEncoder().encode([XCTUnwrap(group)]))
        case ("GET", _) where path.hasSuffix("/contacts"):
            XCTAssertEqual(path, "/secretchat/api/groups/" + (try XCTUnwrap(group)).id.wire + "/contacts")
            return try httpReply(200, JSONEncoder().encode(peers))
        case ("POST", _) where path.hasSuffix("/prekeys"):
            let id = try XCTUnwrap(UUID(uuidString: url.deletingLastPathComponent().lastPathComponent))
            return try httpReply(200, XCTUnwrap(publicKeys[id]))
        case ("POST", "/secretchat/api/mailbox/envelopes"):
            return try submit(request, user: user)
        case ("GET", "/secretchat/api/mailbox/envelopes"):
            let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = try XCTUnwrap(args.first { $0.name == "after" }?.value.flatMap(Int64.init))
            let queue = mailbox[user.accountId] ?? []
            let envelopes = queue.filter { $0.sequence > cursor && !acknowledged.contains($0.reference) }
            let through = queue.last?.sequence ?? 0
            return try httpReply(200, JSONSerialization.data(withJSONObject: ["done": true, "through": through,
                "nextAfter": through, "envelopes": JSONSerialization.jsonObject(with: JSONEncoder().encode(envelopes))]))
        case ("POST", _) where path.hasSuffix("/ack"):
            let ref = try XCTUnwrap(UUID(uuidString: url.deletingLastPathComponent().lastPathComponent))
            acknowledged.insert(ref)
            return try httpReply(204, Data())
        case ("GET", _) where path.contains("/outcomes/"):
            let ref = try XCTUnwrap(UUID(uuidString: url.lastPathComponent))
            return try httpReply(200, JSONEncoder().encode(["reference": ref.wire, "status": acknowledged.contains(ref) ? "received" : "accepted"]))
        default:
            return try attachment(request, user: user, url: url)
        }
    }

    private func submit(_ request: URLRequest, user: Account) throws -> (Data, URLResponse) {
        let item = try JSONDecoder().decode(Outgoing.self, from: XCTUnwrap(request.httpBody))
        let reservation = try XCTUnwrap(reservations.first)
        XCTAssertEqual(chunks[reservation.key]?.values.reduce(0) { $0 + $1.count }, reservation.value.byteCount)
        attempts.append(item)
        var queue = mailbox[item.recipientAccountId] ?? []
        let envelope: Incoming
        if let prior = queue.first(where: { $0.messageId == item.messageId && $0.senderDeviceId == user.deviceId }) {
            XCTAssertEqual(prior.ciphertext, item.ciphertext)
            envelope = prior
        } else {
            envelope = Incoming(sequence: Int64(queue.count + 1), reference: UUID(), messageId: item.messageId,
                                senderAccountId: user.accountId, senderDeviceId: user.deviceId, expiresAtMs: item.expiresAtMs,
                                ciphertext: item.ciphertext, groupId: item.groupId)
            queue.append(envelope)
            mailbox[item.recipientAccountId] = queue
        }
        if loseNextEnvelopeReply {
            loseNextEnvelopeReply = false
            throw URLError(.networkConnectionLost)
        }
        return try httpReply(202, JSONSerialization.data(withJSONObject: [
            "reference": envelope.reference.wire, "expiresAtMs": envelope.expiresAtMs]))
    }

    private func attachment(_ request: URLRequest, user: Account, url: URL) throws -> (Data, URLResponse) {
        let parts = url.pathComponents
        guard parts.starts(with: ["/", "secretchat", "api", "attachments"]), parts.count >= 5,
              let id = UUID(uuidString: parts[4]) else { throw ClientError.invalidEnvelope }
        if parts.count == 5, request.httpMethod == "PUT" {
            reservations[id] = try JSONDecoder().decode(Reservation.self, from: XCTUnwrap(request.httpBody))
            return try httpReply(204, Data())
        }
        guard parts.count == 7, parts[5] == "chunks", let index = Int(parts[6]),
              let scope = reservations[id] else { throw ClientError.invalidEnvelope }
        if request.httpMethod == "PUT" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            let data = try XCTUnwrap(request.httpBody)
            XCTAssertEqual(data.count, min(Self.chunkBytes, scope.byteCount - index * Self.chunkBytes))
            chunks[id, default: [:]][index] = data
            uploadSizes.append(data.count)
            return try httpReply(204, Data())
        }
        let inGroup = group.map { scope.groupId == $0.id && $0.members.contains(user.accountId) } ?? false
        guard request.httpMethod == "GET", scope.recipientAccountId == user.accountId || inGroup else {
            return try httpReply(404, Data())
        }
        downloads[user.accountId, default: []].append(index)
        return try httpReply(200, XCTUnwrap(chunks[id]?[index]))
    }
}
