// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

/// The demo workspace owns this directory. Its devices, contact graph and invitations live in memory.
@MainActor
final class DemoDirectory {
    private struct Participant {
        var account: Account
        var identity: Data
        var autoAcceptRequests: Bool
        var friends: Set<UUID> = []
        var incoming: Set<UUID> = []
        var avatar: Data?

        func summary(includeAvatar: Bool = false) -> DirectoryUser {
            DirectoryUser(accountId: account.accountId, nickname: account.nickname,
                          avatarVersion: includeAvatar ? account.avatarVersion : nil)
        }

        func contact(includeAvatar: Bool) -> Contact {
            Contact(accountId: account.accountId, deviceId: account.deviceId, identityKey: identity,
                    blocked: false, nickname: account.nickname, avatarVersion: includeAvatar ? account.avatarVersion : nil)
        }
    }

    private var participants: [UUID: Participant] = [:]
    private var groups: [UUID: GroupDescriptor] = [:]
    private var invites: [String: UUID] = [:]

    func clear() {
        participants.removeAll()
        groups.removeAll()
        invites.removeAll()
    }

    func add(_ account: Account, identity: Data, autoAcceptRequests: Bool = true) {
        var entry = participants[account.accountId] ?? Participant(account: account, identity: identity, autoAcceptRequests: autoAcceptRequests)
        entry.account = account
        entry.account.avatarVersion = entry.avatar.map(Avatar.version(of:))
        entry.identity = identity
        entry.autoAcceptRequests = autoAcceptRequests
        participants[account.accountId] = entry
    }

    func befriend(_ a: UUID, _ b: UUID) {
        guard a != b, participants[a] != nil, participants[b] != nil else { return }
        participants[a]?.friends.insert(b)
        participants[b]?.friends.insert(a)
        participants[a]?.incoming.remove(b)
        participants[b]?.incoming.remove(a)
    }

    func requestFriendship(from sender: UUID, to recipient: UUID) {
        guard sender != recipient, participants[sender] != nil, let target = participants[recipient],
              !target.friends.contains(sender) else { return }
        participants[recipient]?.incoming.insert(sender)
    }

    func isMember(_ user: UUID, of group: UUID) -> Bool {
        groups[group]?.members.contains(user) == true
    }

    func permits(from sender: UUID, to recipient: UUID, group: UUID?) -> Bool {
        guard sender != recipient else { return false }
        if let group { return isMember(sender, of: group) && isMember(recipient, of: group) }
        return participants[sender]?.friends.contains(recipient) == true
    }

    func consumeInvite(_ code: String, issuer: UUID) throws {
        guard invites[code] == issuer else { throw Service.Failure(status: 404, requestID: UUID()) }
        invites.removeValue(forKey: code)
    }

    private struct Reply {
        let status: Int
        var data = Data()
        var mime = "application/json"

        static func json<T: Encodable>(_ value: T) throws -> Self {
            try Self(status: 200, data: JSONEncoder().encode(value))
        }
    }

    func handle(_ request: URLRequest, user: Account) throws -> (Data, URLResponse)? {
        guard let url = request.url, url.scheme == "https", url.host == "demo.invalid",
              url.port == nil, url.user == nil, url.password == nil else { return nil }
        let parts = Array(url.pathComponents.dropFirst())
        guard parts.first == "api", parts.count >= 2 else { return nil }
        let answer: Reply
        if let viewer = participants[user.accountId], viewer.account.deviceId == user.deviceId,
           request.value(forHTTPHeaderField: "Authorization") == "Bearer " + viewer.account.token {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let result = try route(request, path: Array(parts.dropFirst()), query: query, viewer: viewer) else { return nil }
            answer = result
        } else {
            answer = Reply(status: 401)
        }
        let headers = ["Content-Type": answer.mime, "Cache-Control": "no-store", "X-Request-ID": UUID().wire]
        guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { throw ClientError.invalidEnvelope }
        return (answer.data, response)
    }

    private func route(_ request: URLRequest, path: [String], query: [URLQueryItem], viewer: Participant) throws -> Reply? {
        let method = request.httpMethod ?? "GET", me = viewer.account.accountId
        switch path.first {
        case "accounts":
            return try profile(request, path: path, query: query, viewer: viewer)
        case "contact-requests":
            return try friendship(method, path: path, viewer: viewer)
        case "groups":
            return try groupRoute(request, path: path, viewer: viewer)
        case "users" where path.count == 1 && method == "GET":
            guard let raw = query.first(where: { $0.name == "nickname" })?.value,
                  let name = Nickname.normalize(raw) else { return Reply(status: 400) }
            let matches = participants.values.filter { $0.account.accountId != me && $0.account.nickname == name }
            return try .json(matches.map { $0.summary() }.sorted { $0.id.wire < $1.id.wire })
        case "contacts" where path.count == 1 && method == "GET":
            return try .json(contacts(viewer.friends, for: viewer))
        case "invites" where path.count == 1 && method == "POST":
            let code = "DEMO-LOCAL-" + UUID().wire
            invites[code] = me
            return try .json(["code": code])
        default:
            return nil
        }
    }

    private func profile(_ request: URLRequest, path: [String], query: [URLQueryItem], viewer: Participant) throws -> Reply? {
        let me = viewer.account.accountId
        switch (request.httpMethod, path) {
        case ("GET", ["accounts", "me"]):
            return try .json(viewer.summary(includeAvatar: true))
        case ("PUT", ["accounts", "me", "nickname"]):
            guard let input = try? JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data()),
                  let value = input["nickname"], let name = Nickname.normalize(value) else { return Reply(status: 400) }
            participants[me]?.account.nickname = name
        case ("PUT", ["accounts", "me", "avatar"]):
            guard request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg" else { return Reply(status: 415) }
            guard let bytes = request.httpBody, Avatar.isValidJPEG(bytes) else { return Reply(status: 400) }
            participants[me]?.avatar = bytes
            participants[me]?.account.avatarVersion = Avatar.version(of: bytes)
        case ("DELETE", ["accounts", "me", "avatar"]):
            participants[me]?.avatar = nil
            participants[me]?.account.avatarVersion = nil
        default:
            guard request.httpMethod == "GET", path.count == 3, path[2] == "avatar",
                  let id = UUID(uuidString: path[1]) else { return nil }
            guard id == me || viewer.friends.contains(id), let target = participants[id], let bytes = target.avatar,
                  let version = query.first(where: { $0.name == "version" })?.value,
                  version == target.account.avatarVersion else { return Reply(status: 404) }
            return Reply(status: 200, data: bytes, mime: "image/jpeg")
        }
        return Reply(status: 204)
    }

    private func friendship(_ method: String, path: [String], viewer: Participant) throws -> Reply? {
        if path.count == 1, method == "GET" {
            let pending = viewer.incoming.compactMap { participants[$0]?.summary() }
            return try .json(pending.sorted { $0.id.wire < $1.id.wire })
        }
        guard path.count == 2, let id = UUID(uuidString: path[1]) else { return nil }
        let me = viewer.account.accountId
        guard id != me else { return Reply(status: 400) }
        guard let target = participants[id] else { return Reply(status: 404) }
        switch method {
        case "POST":
            if target.autoAcceptRequests { befriend(me, id) }
            else { requestFriendship(from: me, to: id) }
        case "PUT":
            guard viewer.incoming.contains(id) || viewer.friends.contains(id) else { return Reply(status: 404) }
            befriend(me, id)
        case "DELETE":
            participants[me]?.incoming.remove(id)
        default: return nil
        }
        return Reply(status: 204)
    }

    private func groupRoute(_ request: URLRequest, path: [String], viewer: Participant) throws -> Reply? {
        let me = viewer.account.accountId
        if path.count == 1 {
            switch request.httpMethod {
            case "GET": return try .json(groups.values.filter { $0.members.contains(me) }.sorted { $0.id.wire < $1.id.wire })
            case "POST":
                do { return try .json(createGroup(request.httpBody, by: viewer)) }
                catch let failure as Service.Failure { return Reply(status: failure.status) }
            default: return nil
            }
        }
        guard request.httpMethod == "GET", path.count == 3, path[2] == "contacts", let id = UUID(uuidString: path[1]) else { return nil }
        guard let group = groups[id], isMember(me, of: id) else { return Reply(status: 404) }
        return try .json(contacts(group.members.filter { $0 != me }, for: viewer))
    }

    private func contacts(_ ids: some Sequence<UUID>, for viewer: Participant) -> [Contact] {
        ids.compactMap { participants[$0]?.contact(includeAvatar: viewer.friends.contains($0)) }
            .sorted { $0.id.wire < $1.id.wire }
    }

    private func createGroup(_ body: Data?, by owner: Participant) throws -> GroupDescriptor {
        struct Creation: Decodable { let id: UUID; let title: String; let members: [UUID] }
        guard let input = try? JSONDecoder().decode(Creation.self, from: body ?? Data()),
              let title = GroupDraft(title: input.title).name else { throw Service.Failure(status: 400, requestID: nil) }
        let me = owner.account.accountId
        let group = GroupDescriptor(id: input.id, title: title, ownerId: me, members: input.members.sorted { $0.wire < $1.wire })
        guard group.isValid(for: me) else { throw Service.Failure(status: 400, requestID: nil) }
        if let existing = groups[group.id] {
            guard existing == group else { throw Service.Failure(status: 409, requestID: nil) }
            return existing
        }
        guard Set(group.members).subtracting([me]).isSubset(of: owner.friends) else {
            throw Service.Failure(status: 404, requestID: nil)
        }
        groups[group.id] = group
        return group
    }
}
