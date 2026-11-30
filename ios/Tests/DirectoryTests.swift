// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class DirectoryTests: XCTestCase {
    func testNicknameRequiredForRegistrationAndMeasuredInNormalizedUnicodeScalars() {
        var draft = RegistrationDraft(server: "https://example.test", development: true)
        draft.email = "a@example.test"
        draft.invite = "one-use"
        XCTAssertFalse(draft.canRegister)
        draft.nickname = "  A\u{030A}朋友  "
        XCTAssertTrue(draft.canRegister)
        XCTAssertEqual(Nickname.normalize(draft.nickname)?.unicodeScalars.first?.value, 0xC5)
        for input in [" ", "\n换行", "有\u{0000}控制符", String(repeating: "🙂", count: 33)] {
            draft.nickname = input
            XCTAssertFalse(draft.canRegister)
        }
        XCTAssertNotNil(Nickname.normalize(String(repeating: "🙂", count: 32)))
    }

    func testRenameUpdatesDisplayWithoutChangingRecipientOrCryptographicBinding() throws {
        let id = UUID()
        var profile = try Profile()
        let original = Contact(accountId: id, deviceId: UUID(), identityKey: Data([1]), blocked: false)
        var updated = original
        updated.nickname = "阿青"
        profile.contacts = [updated]
        XCTAssertEqual(profile.access(forSending: original), .available)
        XCTAssertEqual(updated.displayName, "阿青")
        XCTAssertEqual(original.displayName, "未设置昵称")
        let legacy = try JSONDecoder().decode(Contact.self, from: JSONEncoder().encode(original))
        XCTAssertEqual(legacy.id, updated.id)
        XCTAssertNil(legacy.nickname)
    }

    func testDirectoryUsesAuthenticatedAccountIDsForActionsAndPreservesDuplicateNames() async throws {
        let a = DirectoryUser(accountId: UUID(), nickname: "A&B + 月")
        let b = DirectoryUser(accountId: UUID(), nickname: a.nickname)
        var actions: [String] = []
        let api = try Service(base: "https://example.test/chat", token: "token") { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            let url = try XCTUnwrap(request.url)
            switch (request.httpMethod, url.path) {
            case ("GET", "/chat/api/users"):
                let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                XCTAssertEqual(query, [URLQueryItem(name: "nickname", value: a.nickname)])
                XCTAssertFalse(url.absoluteString.contains("+"), "A literal plus must survive form-style query decoding")
                return try httpReply(200, JSONEncoder().encode([a, b]))
            case ("GET", "/chat/api/contact-requests"): return try httpReply(200, JSONEncoder().encode([b]))
            case ("GET", "/chat/api/accounts/me"): return try httpReply(200, JSONEncoder().encode(a))
            case ("PUT", "/chat/api/accounts/me/nickname"):
                XCTAssertEqual(try JSONDecoder().decode([String:String].self, from: XCTUnwrap(request.httpBody)), ["nickname":a.nickname!])
            default:
                XCTAssertEqual(url.path, "/chat/api/contact-requests/" + b.id.wire)
                actions.append(try XCTUnwrap(request.httpMethod))
            }
            return try httpReply(204, Data())
        }
        let results = try await api.users(named: a.nickname!)
        XCTAssertEqual(results.map(\.id), [a.id, b.id])
        let incoming = try await api.incomingRequests()
        XCTAssertEqual(incoming.map(\.id), [b.id])
        let me = try await api.myAccount()
        XCTAssertEqual(me.id, a.id)
        try await api.setNickname(a.nickname!)
        try await api.requestContact(b.id)
        try await api.respond(to: b.id, accept: true)
        try await api.respond(to: b.id, accept: false)
        XCTAssertEqual(actions, ["POST","PUT","DELETE"])
    }
}
