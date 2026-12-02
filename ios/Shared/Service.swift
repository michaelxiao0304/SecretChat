// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct MailPage: Decodable {
    let envelopes: [Incoming]
    let through: Int64
    let nextAfter: Int64
    let done: Bool

    func validate(after: Int64, through expected: Int64?) throws {
        guard expected == nil || expected == through, through >= after,
              after <= nextAfter, nextAfter <= through else { throw ClientError.invalidEnvelope }
        var previous = after
        for item in envelopes {
            guard item.sequence > previous, item.sequence <= nextAfter else { throw ClientError.invalidEnvelope }
            previous = item.sequence
        }
        guard done ? nextAfter == through : (nextAfter > after && previous == nextAfter && nextAfter < through) else {
            throw ClientError.invalidEnvelope
        }
    }
}

struct Service {
    struct Failure: LocalizedError {
        let status: Int
        let requestID: UUID?
        var errorDescription: String? {
            let message = "服务请求失败（HTTP \(status)）。"
            return requestID.map { message + " 请求编号 " + $0.wire } ?? message
        }
    }

    typealias Exchange = (URLRequest) async throws -> (Data, URLResponse)
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    let base: URL
    private let token: String?
    private let exchange: Exchange

    init(base: String, token: String? = nil, exchange: Exchange? = nil) throws {
        self.base = try Self.validatedBase(base)
        self.token = token
        self.exchange = exchange ?? { request in
            try await Self.session.data(for: request)
        }
    }

    static func validatedBase(_ base: String) throws -> URL {
        guard let url = URL(string: base), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { throw ClientError.invalidServer }
        return url
    }

    private func makeRequest(_ path: String, method: String = "GET", query: [URLQueryItem] = [],
                             body: Data? = nil, contentType: String = "application/json") throws -> URLRequest {
        var url = base.appending(path: path)
        if !query.isEmpty {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw ClientError.invalidServer }
            parts.queryItems = query
            // Servlet query parameters decode an unescaped plus as a space.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let encoded = parts.url else { throw ClientError.invalidServer }
            url = encoded
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if path == "api/mailbox/envelopes" || path.hasPrefix("api/mailbox/envelopes/") {
            request.setValue("1", forHTTPHeaderField: "X-SecretChat-Groups")
        }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func data(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil,
                      status: Int = 200, contentType: String = "application/json", operation: StaticString = #function) async throws -> Data {
        try await Diagnostics.span(.network, operation) {
            let (data, response) = try await exchange(makeRequest(path, method: method, query: query, body: body, contentType: contentType))
            guard let http = response as? HTTPURLResponse else { throw ClientError.invalidEnvelope }
            let requestID = http.value(forHTTPHeaderField: "X-Request-ID").flatMap(UUID.init(uuidString:))
            guard http.statusCode == status else { throw Failure(status: http.statusCode, requestID: requestID) }
            Diagnostics.event(.network, "http.response", .ok, code: http.statusCode, requestID: requestID)
            return data
        }
    }

    func challenge(email: String) async throws -> UUID {
        struct Challenge: Decodable { let challengeId: UUID }
        let body = try JSONEncoder().encode(["purpose":"register", "email":email])
        let bytes = try await data("api/challenges", method: "POST", body: body)
        return try JSONDecoder().decode(Challenge.self, from: bytes).challengeId
    }

    private struct ProtocolKeys: Codable {
        let registrationId: UInt32
        let kyber: PublicPrekey
    }

    func register(email: String, invite: String, challenge: UUID?, code: String, bundle: PublicBundle, nickname: String) async throws -> Account {
        guard let name = Nickname.normalize(nickname) else { throw Nickname.invalid }
        let protocolKeys = ProtocolKeys(registrationId: bundle.registrationId, kyber: bundle.kyber)
        var fields = try ["inviteCode":invite, "nickname":name, "identityKey":bundle.identity.base64EncodedString(),
            "signedPrekey":JSONEncoder().encode(bundle.signed).base64EncodedString(),
            "protocolPrekeys":JSONEncoder().encode(protocolKeys).base64EncodedString()]
        if let challenge {
            fields["challengeId"] = challenge.wire
            fields["code"] = code
        } else { fields["email"] = email }
        let bytes = try await data("api/accounts", method: "POST", body: JSONEncoder().encode(fields), status: 201)
        return try JSONDecoder().decode(Account.self, from: bytes)
    }

    func myAccount() async throws -> DirectoryUser {
        try await JSONDecoder().decode(DirectoryUser.self, from: data("api/accounts/me"))
    }

    func setNickname(_ input: String) async throws {
        guard let name = Nickname.normalize(input) else { throw Nickname.invalid }
        _ = try await data("api/accounts/me/nickname", method: "PUT", body: JSONEncoder().encode(["nickname":name]), status: 204)
    }

    func avatar(for accountID: UUID, version: String) async throws -> Data {
        guard Avatar.isVersion(version) else { throw Avatar.invalid }
        let bytes = try await data("api/accounts/\(accountID.wire)/avatar", query: [URLQueryItem(name: "version", value: version)])
        guard Avatar.isValidJPEG(bytes), Avatar.version(of: bytes) == version else { throw Avatar.invalid }
        return bytes
    }

    func setAvatar(_ bytes: Data?) async throws {
        if let bytes, !Avatar.isValidJPEG(bytes) { throw Avatar.invalid }
        do {
            _ = try await data("api/accounts/me/avatar", method: bytes == nil ? "DELETE" : "PUT",
                               body: bytes, status: 204, contentType: "image/jpeg")
        } catch let error as Failure where error.status == 404 {
            throw Avatar.missingEndpoint(requestID: error.requestID)
        }
    }

    func users(named input: String) async throws -> [DirectoryUser] {
        guard let name = Nickname.normalize(input) else { throw Nickname.invalid }
        let bytes = try await data("api/users", query: [URLQueryItem(name: "nickname", value: name)])
        return try JSONDecoder().decode([DirectoryUser].self, from: bytes)
    }

    func incomingRequests() async throws -> [DirectoryUser] {
        try await JSONDecoder().decode([DirectoryUser].self, from: data("api/contact-requests"))
    }

    func requestContact(_ id: UUID) async throws {
        _ = try await data("api/contact-requests/\(id.wire)", method: "POST", status: 204)
    }

    func respond(to id: UUID, accept: Bool) async throws {
        _ = try await data("api/contact-requests/\(id.wire)", method: accept ? "PUT" : "DELETE", status: 204)
    }

    func groups() async throws -> [GroupDescriptor] {
        try await JSONDecoder().decode([GroupDescriptor].self, from: data("api/groups"))
    }

    func createGroup(id: UUID, title: String, members: [UUID]) async throws -> GroupDescriptor {
        struct Creation: Encodable { let id: String; let title: String; let members: [String] }
        let body = try JSONEncoder().encode(Creation(id: id.wire, title: title, members: members.map(\.wire)))
        let bytes = try await data("api/groups", method: "POST", body: body)
        let group = try JSONDecoder().decode(GroupDescriptor.self, from: bytes)
        guard group.id == id, Set(group.members) == Set(members), group.members.count == members.count else {
            throw ClientError.invalidEnvelope
        }
        return group
    }

    func groupContacts(_ id: UUID) async throws -> [Contact] {
        try await JSONDecoder().decode([Contact].self, from: data("api/groups/\(id.wire)/contacts"))
    }

    func contacts() async throws -> [Contact] {
        try await JSONDecoder().decode([Contact].self, from: data("api/contacts"))
    }

    func invite() async throws -> String {
        struct Invite: Decodable { let code: String }
        return try await JSONDecoder().decode(Invite.self, from: data("api/invites", method: "POST")).code
    }

    func bundle(for peer: Contact, groupID: UUID? = nil) async throws -> PublicBundle {
        struct Response: Decodable {
            let accountId: UUID
            let deviceId: UUID
            let identityKey: Data
            let signedPrekey: Data
            let oneTimePrekey: OneTimePrekey?
            let protocolPrekeys: Data
        }
        let scope = groupID.map { "api/groups/\($0.wire)/contacts" } ?? "api/contacts"
        let bytes = try await data("\(scope)/\(peer.id.wire)/prekeys", method: "POST")
        let reply = try JSONDecoder().decode(Response.self, from: bytes)
        guard reply.accountId == peer.id, reply.deviceId == peer.deviceId, reply.identityKey == peer.identityKey else {
            throw ClientError.changedContact
        }
        let extra = try JSONDecoder().decode(ProtocolKeys.self, from: reply.protocolPrekeys)
        return try PublicBundle(registrationId: extra.registrationId, identity: reply.identityKey,
            signed: JSONDecoder().decode(PublicPrekey.self, from: reply.signedPrekey), kyber: extra.kyber, oneTime: reply.oneTimePrekey)
    }

    private struct PrekeyCount: Decodable { let remaining: UInt32 }

    func remainingPrekeys() async throws -> UInt32 {
        try await JSONDecoder().decode(PrekeyCount.self, from: data("api/keys/one-time")).remaining
    }

    func upload(prekeys: [OneTimePrekey]) async throws {
        let bytes = try await data("api/keys/one-time", method: "POST", body: JSONEncoder().encode(["keys":prekeys]))
        _ = try JSONDecoder().decode(PrekeyCount.self, from: bytes)
    }

    func submit(_ packet: Outgoing) async throws -> UUID {
        struct Receipt: Decodable { let reference: UUID; let expiresAtMs: Int64 }
        let bytes = try await data("api/mailbox/envelopes", method: "POST", body: JSONEncoder().encode(packet), status: 202)
        let receipt = try JSONDecoder().decode(Receipt.self, from: bytes)
        guard receipt.expiresAtMs == packet.expiresAtMs else { throw ClientError.invalidEnvelope }
        return receipt.reference
    }

    func page(after: Int64, through: Int64?) async throws -> MailPage {
        var query = [URLQueryItem(name: "after", value: String(after)), URLQueryItem(name: "limit", value: "50")]
        if let through { query.append(URLQueryItem(name: "through", value: String(through))) }
        let page = try await JSONDecoder().decode(MailPage.self, from: data("api/mailbox/envelopes", query: query))
        try page.validate(after: after, through: through)
        return page
    }

    func acknowledge(_ ref: UUID) async throws {
        _ = try await data("api/mailbox/envelopes/\(ref.wire)/ack", method: "POST", status: 204)
    }

    func envelope(_ ref: UUID) async throws -> Incoming {
        let envelope = try await JSONDecoder().decode(Incoming.self, from: data("api/mailbox/envelopes/\(ref.wire)"))
        guard envelope.reference == ref else { throw ClientError.invalidEnvelope }
        return envelope
    }

    func outcome(_ ref: UUID) async throws -> Delivery {
        struct Outcome: Decodable { let reference: UUID; let status: Delivery }
        let reply = try await JSONDecoder().decode(Outcome.self, from: data("api/mailbox/outcomes/\(ref.wire)"))
        guard reply.reference == ref, [.accepted, .received, .expired].contains(reply.status) else { throw ClientError.invalidEnvelope }
        return reply.status
    }

    func bind(token: Data) async throws {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        _ = try await data("api/mailbox/push-token", method: "PUT", body: JSONEncoder().encode(["token":hex]), status: 204)
    }

    func listen(onGroupsChanged: () async -> Void = {}, onWake: () async -> Void) async throws {
        let request = try makeRequest("ws")
        guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidServer
        }
        parts.scheme = "wss"
        var upgrade = request
        upgrade.url = parts.url
        let socket = Self.session.webSocketTask(with: upgrade)
        Diagnostics.event(.network, "socket.connect", .begin)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try await withTaskCancellationHandler {
            while !Task.isCancelled {
                let message = try await socket.receive()
                if case .string(let json) = message,
                   let hint = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) {
                    if ["ready", "groups"].contains(hint["type"]) { await onGroupsChanged() }
                    if ["ready", "available", "outcome"].contains(hint["type"]) {
                        Diagnostics.event(.network, "socket.wake", .ok)
                        await onWake()
                    }
                }
            }
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
    }
}

extension Service {
    func reserveAttachment(_ upload: AttachmentUpload) async throws {
        struct Reservation: Encodable {
            let byteCount: Int
            let recipientAccountId: String?
            let groupId: String?
        }
        let body = Reservation(byteCount: upload.sealedCount, recipientAccountId: upload.recipientAccountId?.wire,
                               groupId: upload.groupId?.wire)
        _ = try await data("api/attachments/" + upload.id.wire, method: "PUT",
                           body: JSONEncoder().encode(body), status: 204)
    }

    func putAttachmentChunk(_ chunk: Data, id: UUID, index: Int) async throws {
        _ = try await data("api/attachments/\(id.wire)/chunks/\(index)", method: "PUT",
                           body: chunk, status: 204, contentType: "application/octet-stream")
    }

    func downloadAttachment(_ ref: ChatAttachment) async throws -> Data {
        try await downloadAttachment(ref.primary)
    }

    func downloadAttachment(_ ref: AttachmentResource) async throws -> Data {
        var sealed = Data()
        sealed.reserveCapacity(ref.sealedCount)
        var index = 0
        while sealed.count < ref.sealedCount {
            try Task.checkCancellation()
            let chunk = try await data("api/attachments/\(ref.id.wire)/chunks/\(index)")
            guard chunk.count == min(AttachmentUpload.chunkSize, ref.sealedCount - sealed.count) else {
                throw AttachmentError.damaged
            }
            sealed.append(chunk)
            index += 1
        }
        return sealed
    }
}
