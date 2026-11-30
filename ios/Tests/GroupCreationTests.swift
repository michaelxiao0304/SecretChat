// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class GroupCreationTests: XCTestCase {
    func testRetryAfterLostCreateResponseKeepsOneGroupAndValidatesCreator() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = try Vault(directory: url, key: SymmetricKey(size: .bits256))
        let owner = UUID(), a = UUID(), b = UUID()
        var draft = GroupDraft()
        draft.title = "读书会"
        draft.invited = [a,b]
        let requestID = draft.id
        var state = try Profile()
        state.account = Account(accountId: owner, deviceId: UUID(), token: "for-current-service")
        state.server = URL(string: "https://example.test/chat")
        state.contacts = [a,b].map { Contact(accountId: $0, deviceId: UUID(), identityKey: Data([2]), blocked: false) }
        try vault.save(state)
        var attempts = 0
        var replyOwner = owner
        let model = DeviceModel(openVault: { vault }) { base, token in
            try Service(base: base, token: token) { request in
                attempts += 1
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/chat/api/groups")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer for-current-service")
                let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String:Any])
                XCTAssertEqual(fields["id"] as? String, requestID.wire)
                XCTAssertEqual(Set(try XCTUnwrap(fields["members"] as? [String])), [owner.wire,a.wire,b.wire])
                if attempts == 1 { throw URLError(.networkConnectionLost) }
                return try httpReply(200, JSONEncoder().encode(GroupDescriptor(id: requestID, title: "读书会",
                                                                             ownerId: replyOwner, members: [a,b,owner])))
            }
        }
        model.open()
        do { _ = try await model.createGroup(draft); XCTFail() } catch is URLError {}
        XCTAssertTrue(model.profile?.groups?.isEmpty ?? true)
        replyOwner = b
        do { _ = try await model.createGroup(draft); XCTFail() } catch ClientError.invalidEnvelope {}
        XCTAssertTrue(model.profile?.groups?.isEmpty ?? true)
        replyOwner = owner
        let id = try await model.createGroup(draft)
        XCTAssertEqual(id, requestID)
        let duplicate = try await model.createGroup(draft)
        XCTAssertEqual(duplicate, id)
        let stored = try XCTUnwrap(vault.load())
        XCTAssertEqual(stored.groups?.count, 1)
        XCTAssertEqual(stored.conversationList.first?.id, .group(id))
        XCTAssertEqual(stored.conversationList.first?.title, "读书会")
    }
}
