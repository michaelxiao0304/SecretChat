// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation

/// An in-process transport for the demo phones. Signal encryption and attachment encryption run on each phone.
@MainActor
final class DemoRelay {
    static let base = "https://demo.invalid"
    let directory = DemoDirectory()
    private(set) var revision: UInt64 = 0

    private struct Device {
        let account: Account
        let bundle: PublicBundle
        var available: [OneTimePrekey] = []
        var published: Set<UInt32> = []
    }
    private struct Letter {
        let recipient: UUID
        var envelope: Incoming
        let digest: SHA256.Digest
        // Empty ciphertext is rejected on submission. Acknowledgement erases it but preserves retry and outcome metadata.
        var acknowledged: Bool { envelope.ciphertext.isEmpty }

        mutating func acknowledge() {
            guard !acknowledged else { return }
            envelope = Incoming(sequence: envelope.sequence, reference: envelope.reference, messageId: envelope.messageId,
                                senderAccountId: envelope.senderAccountId, senderDeviceId: envelope.senderDeviceId,
                                expiresAtMs: envelope.expiresAtMs, ciphertext: Data(), groupId: envelope.groupId)
        }
    }
    private struct Scope: Codable, Equatable {
        let byteCount: Int
        let recipientAccountId: UUID?
        let groupId: UUID?
    }
    private struct Blob {
        let owner: UUID
        let scope: Scope
        let expires: Int64
    }
    private var devices: [UUID: Device] = [:]
    private var accountsByToken: [String: UUID] = [:]
    private var letters: [UUID: Letter] = [:]
    private var sequence: Int64 = 0
    private var blobs: [UUID: Blob] = [:]
    private let folder = FileManager.default.temporaryDirectory.appending(path: "SecretChatDemo-" + UUID().wire)
    private var closed = false

    deinit { try? FileManager.default.removeItem(at: folder) }

    func close() {
        closed = true
        devices.removeAll()
        accountsByToken.removeAll()
        letters.removeAll()
        blobs.removeAll()
        directory.clear()
        try? FileManager.default.removeItem(at: folder)
    }

    func add(_ account: Account, bundle: PublicBundle, autoAcceptRequests: Bool = true) throws {
        guard !closed, !account.token.isEmpty, accountsByToken[account.token].map({ $0 == account.accountId }) != false else {
            throw ClientError.invalidEnvelope
        }
        if let prior = devices[account.accountId] {
            guard prior.account.deviceId == account.deviceId, prior.bundle.identity == bundle.identity,
                  prior.account.token == account.token else { throw ClientError.changedContact }
            return
        }
        var device = Device(account: account, bundle: bundle)
        if let first = bundle.oneTime { device.available.append(first); device.published.insert(first.id) }
        devices[account.accountId] = device
        accountsByToken[account.token] = account.accountId
        directory.add(account, identity: bundle.identity, autoAcceptRequests: autoAcceptRequests)
        revision &+= 1
    }

    func service(_ base: String, _ token: String?) throws -> Service {
        guard base == Self.base || base == Self.base + "/" else { throw ClientError.invalidServer }
        guard let token, let id = accountsByToken[token], let user = devices[id]?.account else { throw ClientError.missingAccount }
        return try Service(base: Self.base, token: token) { request in
            try self.handle(request, user: user)
        }
    }

    private typealias Reply = (Int, Data)
    private func json<T: Encodable>(_ value: T, status: Int = 200) throws -> Reply {
        (status, try JSONEncoder().encode(value))
    }

    private func handle(_ request: URLRequest, user: Account) throws -> (Data, URLResponse) {
        guard !closed else { throw ClientError.missingAccount }
        guard let url = request.url, url.scheme == "https", url.host == "demo.invalid", url.port == nil,
              url.user == nil, url.password == nil,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer " + user.token else { throw ClientError.invalidServer }
        let method = request.httpMethod ?? "GET"
        if let result = try directory.handle(request, user: user) {
            recordWrite(method, status: (result.1 as? HTTPURLResponse)?.statusCode)
            return result
        }
        let path = url.path.split(separator: "/").map(String.init)
        let reply: Reply
        if path.starts(with: ["api", "mailbox"]) {
            reply = try mailbox(Array(path.dropFirst(2)), method: method, request: request, user: user)
        } else if path.starts(with: ["api", "attachments"]) {
            reply = try attachment(Array(path.dropFirst(2)), method: method, request: request, user: user)
        } else if path == ["api", "keys", "one-time"] {
            reply = try oneTimeKeys(method: method, request: request, user: user)
        } else if method == "POST", path.last == "prekeys" {
            reply = try prekeys(path, user: user)
        } else {
            reply = (404, Data())
        }
        guard let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: "HTTP/1.1", headerFields: nil) else {
            throw ClientError.invalidEnvelope
        }
        recordWrite(method, status: reply.0)
        return (reply.1, response)
    }

    private func recordWrite(_ method: String, status: Int?) {
        if method != "GET", method != "HEAD", let status, (200..<300).contains(status) { revision &+= 1 }
    }

    private func oneTimeKeys(method: String, request: URLRequest, user: Account) throws -> Reply {
        guard var device = devices[user.accountId] else { return (401, Data()) }
        if method == "POST" {
            struct Batch: Decodable { let keys: [OneTimePrekey] }
            guard let data = request.httpBody, let batch = try? JSONDecoder().decode(Batch.self, from: data),
                  batch.keys.count <= 100 else { return (400, Data()) }
            for key in batch.keys where device.published.insert(key.id).inserted { device.available.append(key) }
            devices[user.accountId] = device
        } else if method != "GET" { return (404, Data()) }
        return try json(["remaining": device.available.count])
    }

    private func prekeys(_ path: [String], user: Account) throws -> Reply {
        let group: UUID?
        if path.count == 4, path.starts(with: ["api", "contacts"]) { group = nil }
        else if path.count == 6, path.starts(with: ["api", "groups"]), path[3] == "contacts",
                let id = UUID(uuidString: path[2]) { group = id }
        else { return (404, Data()) }
        guard let recipient = UUID(uuidString: path[path.count - 2]),
              directory.permits(from: user.accountId, to: recipient, group: group),
              var peer = devices[recipient] else { return (404, Data()) }
        struct ProtocolKeys: Encodable { let registrationId: UInt32; let kyber: PublicPrekey }
        struct Bundle: Encodable {
            let accountId: UUID, deviceId: UUID
            let identityKey: Data, signedPrekey: Data, protocolPrekeys: Data
            let oneTimePrekey: OneTimePrekey?
        }
        let encoder = JSONEncoder()
        let oneTime = peer.available.isEmpty ? nil : peer.available.removeFirst()
        let reply = try json(Bundle(accountId: recipient, deviceId: peer.account.deviceId, identityKey: peer.bundle.identity,
                                    signedPrekey: encoder.encode(peer.bundle.signed),
                                    protocolPrekeys: encoder.encode(ProtocolKeys(registrationId: peer.bundle.registrationId,
                                                                                kyber: peer.bundle.kyber)),
                                    oneTimePrekey: oneTime))
        devices[recipient] = peer
        return reply
    }

    private func mailbox(_ path: [String], method: String, request: URLRequest, user: Account) throws -> Reply {
        if path == ["push-token"], method == "PUT" { return (204, Data()) }
        if path == ["envelopes"] {
            if method == "POST" { return try submit(request, user: user) }
            if method == "GET", let url = request.url { return try page(url, user: user) }
            return (404, Data())
        }
        guard path.count >= 2, let reference = UUID(uuidString: path[1]), let letter = letters[reference] else { return (404, Data()) }
        let envelope = letter.envelope
        if path.count == 2, path[0] == "outcomes", method == "GET", envelope.senderAccountId == user.accountId {
            let status: Delivery = letter.acknowledged ? .received : (envelope.expiresAtMs <= milliseconds() ? .expired : .accepted)
            return try json(["reference": reference.wire, "status": status.rawValue])
        }
        guard path[0] == "envelopes", letter.recipient == user.accountId else { return (404, Data()) }
        if path.count == 3, path[2] == "ack", method == "POST" {
            guard letter.acknowledged || envelope.expiresAtMs > milliseconds() else { return (410, Data()) }
            letters[reference]?.acknowledge()
            return (204, Data())
        }
        guard path.count == 2, method == "GET", !letter.acknowledged, envelope.expiresAtMs > milliseconds() else { return (404, Data()) }
        return try json(envelope)
    }

    private func submit(_ request: URLRequest, user: Account) throws -> Reply {
        struct Receipt: Encodable { let reference: UUID; let expiresAtMs: Int64 }
        guard let data = request.httpBody, let item = try? JSONDecoder().decode(Outgoing.self, from: data),
              item.expiresAtMs > milliseconds(), (1...65535).contains(item.ciphertext.count) else { return (400, Data()) }
        let peer = item.recipientAccountId
        guard devices[peer]?.account.deviceId == item.recipientDeviceId,
              directory.permits(from: user.accountId, to: peer, group: item.groupId) else { return (404, Data()) }
        if let prior = letters.values.first(where: { $0.envelope.senderDeviceId == user.deviceId && $0.envelope.messageId == item.messageId }) {
            let original = prior.envelope
            guard prior.recipient == peer, prior.digest == SHA256.hash(data: item.ciphertext),
                  original.groupId == item.groupId, original.expiresAtMs == item.expiresAtMs else { return (409, Data()) }
            return try json(Receipt(reference: original.reference, expiresAtMs: item.expiresAtMs), status: 202)
        }
        sequence += 1
        let envelope = Incoming(sequence: sequence, reference: UUID(), messageId: item.messageId,
                                senderAccountId: user.accountId, senderDeviceId: user.deviceId, expiresAtMs: item.expiresAtMs,
                                ciphertext: item.ciphertext, groupId: item.groupId)
        letters[envelope.reference] = Letter(recipient: peer, envelope: envelope, digest: SHA256.hash(data: item.ciphertext))
        return try json(Receipt(reference: envelope.reference, expiresAtMs: item.expiresAtMs), status: 202)
    }

    private func page(_ url: URL, user: Account) throws -> Reply {
        struct Page: Encodable { let through: Int64; let nextAfter: Int64; let done: Bool; let envelopes: [Incoming] }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
        guard let after = value("after").flatMap(Int64.init), let limit = value("limit").flatMap(Int.init),
              (1...100).contains(limit), after >= 0 else { return (400, Data()) }
        let through: Int64
        if let raw = value("through") {
            guard let parsed = Int64(raw) else { return (400, Data()) }
            through = parsed
        } else { through = sequence }
        guard after <= through, through <= sequence else { return (400, Data()) }
        let now = milliseconds()
        let eligible = letters.values.compactMap { letter -> Incoming? in
            let e = letter.envelope
            guard letter.recipient == user.accountId, !letter.acknowledged, e.expiresAtMs > now,
                  e.sequence > after, e.sequence <= through else { return nil }
            return e
        }.sorted { $0.sequence < $1.sequence }
        let items = Array(eligible.prefix(limit))
        let done = eligible.count <= limit
        return try json(Page(through: through, nextAfter: done ? through : items.last?.sequence ?? after,
                             done: done, envelopes: items))
    }

    private func canUpload(_ scope: Scope, owner: UUID) -> Bool {
        if let group = scope.groupId { return directory.isMember(owner, of: group) }
        guard let peer = scope.recipientAccountId else { return false }
        return directory.permits(from: owner, to: peer, group: nil)
    }

    private func attachment(_ path: [String], method: String, request: URLRequest, user: Account) throws -> Reply {
        guard let raw = path.first, let id = UUID(uuidString: raw) else { return (404, Data()) }
        let now = milliseconds()
        if path.count == 1, method == "PUT" {
            guard let data = request.httpBody, let scope = try? JSONDecoder().decode(Scope.self, from: data),
                  (28...(AttachmentDraft.maxBytes + 28)).contains(scope.byteCount),
                  (scope.recipientAccountId == nil) != (scope.groupId == nil) else { return (400, Data()) }
            guard canUpload(scope, owner: user.accountId) else { return (404, Data()) }
            for (expiredID, record) in blobs where record.expires <= now {
                try? FileManager.default.removeItem(at: folder.appending(path: expiredID.wire))
                blobs.removeValue(forKey: expiredID)
            }
            if let prior = blobs[id] { return (prior.owner == user.accountId && prior.scope == scope ? 204 : 409, Data()) }
            guard blobs.values.reduce(0, { $0 + $1.scope.byteCount }) + scope.byteCount <= 128 * 1024 * 1024 else { return (429, Data()) }
            try FileManager.default.createDirectory(at: folder.appending(path: id.wire), withIntermediateDirectories: true)
            blobs[id] = Blob(owner: user.accountId, scope: scope, expires: now + 14 * 86_400_000)
            return (204, Data())
        }
        guard path.count == 3, path[1] == "chunks", let index = Int(path[2]), let blob = blobs[id],
              blob.expires > now, index >= 0, index <= (blob.scope.byteCount - 1) / AttachmentUpload.chunkSize else { return (404, Data()) }
        let file = folder.appending(path: id.wire).appending(path: String(index))
        if method == "PUT" {
            guard blob.owner == user.accountId, canUpload(blob.scope, owner: user.accountId) else { return (404, Data()) }
            let expected = min(AttachmentUpload.chunkSize, blob.scope.byteCount - index * AttachmentUpload.chunkSize)
            guard let bytes = request.httpBody, bytes.count == expected else { return (400, Data()) }
            if FileManager.default.fileExists(atPath: file.path) { return (try Data(contentsOf: file) == bytes ? 204 : 409, Data()) }
            try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return (204, Data())
        }
        guard method == "GET", FileManager.default.fileExists(atPath: file.path) else { return (404, Data()) }
        if user.accountId != blob.owner {
            guard blob.scope.groupId != nil || blob.scope.recipientAccountId == user.accountId,
                  directory.permits(from: blob.owner, to: user.accountId, group: blob.scope.groupId) else { return (404, Data()) }
        }
        return (200, try Data(contentsOf: file))
    }
}
