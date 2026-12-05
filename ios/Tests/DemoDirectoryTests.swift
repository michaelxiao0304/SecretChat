// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
import CoreGraphics
@testable import SecretChat

@MainActor
final class DemoDirectoryTests: XCTestCase {
    private let base = "https://demo.invalid"

    private func account(_ name: String, in directory: DemoDirectory) -> Account {
        let user = Account(accountId: UUID(), deviceId: UUID(), token: UUID().wire, nickname: name)
        directory.add(user, identity: Data(user.deviceId.wire.utf8))
        return user
    }

    private func service(_ user: Account, _ directory: DemoDirectory) throws -> Service {
        try Service(base: base, token: user.token) { request in
            try XCTUnwrap(directory.handle(request, user: user))
        }
    }

    func testProfilesSearchAndSimulatedRequestsUseStableAccountsAndDeviceIdentities() async throws {
        let directory = DemoDirectory()
        let me = account("体验者", in: directory)
        let bob = account("A+B & 月", in: directory), other = account("A+B & 月", in: directory)
        directory.add(me, identity: Data(me.deviceId.wire.utf8), autoAcceptRequests: false)
        let api = try service(me, directory), bobAPI = try service(bob, directory)
        let found = try await api.users(named: "A+B & 月")
        XCTAssertEqual(Set(found.map(\.id)), [bob.accountId, other.accountId])
        try await bobAPI.requestContact(me.accountId)
        let pending = try await api.incomingRequests()
        XCTAssertEqual(pending.map(\.id), [bob.accountId])
        try await api.respond(to: bob.accountId, accept: false)
        let declined = try await api.incomingRequests()
        XCTAssertTrue(declined.isEmpty)
        XCTAssertFalse(directory.permits(from: me.accountId, to: bob.accountId, group: nil))
        directory.requestFriendship(from: bob.accountId, to: me.accountId)
        try await api.respond(to: bob.accountId, accept: true)
        try await bobAPI.setNickname(" 新昵称 ")
        let renamed = try await bobAPI.myAccount()
        XCTAssertEqual(renamed, DirectoryUser(accountId: bob.accountId, nickname: "新昵称"))
        let contacts = try await api.contacts()
        XCTAssertEqual(contacts, [Contact(accountId: bob.accountId, deviceId: bob.deviceId,
            identityKey: Data(bob.deviceId.wire.utf8), blocked: false, nickname: "新昵称")])
        try await api.requestContact(other.accountId)
        try await api.requestContact(other.accountId)
        let after = try await api.contacts()
        XCTAssertEqual(Set(after.map(\.id)), [bob.accountId, other.accountId])
        let invite = try await api.invite()
        XCTAssertTrue(invite.hasPrefix("DEMO-LOCAL-"))
        XCTAssertThrowsError(try directory.consumeInvite(invite, issuer: other.accountId))
        try directory.consumeInvite(invite, issuer: me.accountId)
        XCTAssertThrowsError(try directory.consumeInvite(invite, issuer: me.accountId))
        XCTAssertThrowsError(try DemoDirectory().consumeInvite(invite, issuer: me.accountId))
    }

    func testGroupMembersSeeDirectoryAndScopedRoutingRequiresMembership() async throws {
        let directory = DemoDirectory()
        let owner = account("自己", in: directory), a = account("甲", in: directory)
        let b = account("乙", in: directory), outsider = account("群外", in: directory)
        let api = try service(owner, directory), aAPI = try service(a, directory)
        directory.befriend(owner.accountId, a.accountId)
        directory.befriend(owner.accountId, b.accountId)
        let roster = [owner.accountId, a.accountId, b.accountId], id = UUID()
        let group = try await api.createGroup(id: id, title: "散步", members: roster)
        let retry = try await api.createGroup(id: id, title: "散步", members: roster.reversed())
        XCTAssertEqual(retry, group)
        let groups = try await aAPI.groups()
        XCTAssertEqual(groups, [group])
        let members = try await aAPI.groupContacts(id)
        XCTAssertEqual(Set(members.map(\.id)), [owner.accountId, b.accountId])
        XCTAssertTrue(directory.permits(from: a.accountId, to: b.accountId, group: id))
        XCTAssertFalse(directory.permits(from: a.accountId, to: b.accountId, group: nil))
        XCTAssertFalse(directory.isMember(outsider.accountId, of: id))
        do {
            _ = try await service(outsider, directory).groupContacts(id)
            XCTFail("群外成员不应收到群目录")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        do {
            _ = try await api.createGroup(id: id, title: "不同的群名", members: roster)
            XCTFail("同一个 ID 不应覆盖已建群")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 409) }
    }

    func testAvatarIsVersionedVisibleToFriendsAndRemovedFromDirectory() async throws {
        let directory = DemoDirectory()
        let me = account("自己", in: directory), peer = account("好友", in: directory)
        let api = try service(me, directory), peerAPI = try service(peer, directory)
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bytes = try Avatar.jpeg(XCTUnwrap(context.makeImage()), crop: AvatarCrop(width: 32, height: 32))
        let version = Avatar.version(of: bytes)
        try await api.setAvatar(bytes)
        let info = try await api.myAccount()
        XCTAssertEqual(info.avatarVersion, version)
        do {
            _ = try await peerAPI.avatar(for: me.accountId, version: version)
            XCTFail("未建联的账号不应读取头像")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        directory.befriend(me.accountId, peer.accountId)
        let image = try await peerAPI.avatar(for: me.accountId, version: version)
        XCTAssertEqual(image, bytes)
        try await api.setAvatar(nil)
        let contacts = try await peerAPI.contacts()
        XCTAssertNil(contacts.first?.avatarVersion)
        do {
            _ = try await peerAPI.avatar(for: me.accountId, version: version)
            XCTFail("旧头像版本应随删除失效")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
    }

    func testInvalidGroupCannotGrantRelayAccessAndClosingClearsInvitesAndCredentials() async throws {
        let directory = DemoDirectory()
        let owner = account("我", in: directory), first = account("好友", in: directory)
        let other = account("路人", in: directory), id = UUID()
        let api = try service(owner, directory)
        directory.befriend(owner.accountId, first.accountId)
        let roster = [owner.accountId, first.accountId, other.accountId]
        do {
            _ = try await api.createGroup(id: id, title: "测试", members: roster)
            XCTFail("未建联的成员不能被加入群")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 404) }
        XCTAssertFalse(directory.isMember(owner.accountId, of: id))
        directory.befriend(owner.accountId, other.accountId)
        do {
            _ = try await api.createGroup(id: id, title: "测试", members: [owner.accountId, first.accountId, first.accountId])
            XCTFail("不能用重复账号凑足群人数")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 400) }
        _ = try await api.createGroup(id: id, title: "测试", members: roster)
        let invite = try await api.invite()
        directory.clear()
        XCTAssertThrowsError(try directory.consumeInvite(invite, issuer: owner.accountId))
        XCTAssertFalse(directory.isMember(first.accountId, of: id))
        XCTAssertFalse(directory.permits(from: owner.accountId, to: first.accountId, group: nil))
        do {
            _ = try await api.myAccount()
            XCTFail("关闭后旧令牌应当失效")
        } catch let failure as Service.Failure { XCTAssertEqual(failure.status, 401) }
    }

    func testTransportLeavesRelayPathsAloneAndRequiresTheDemoDeviceToken() throws {
        let directory = DemoDirectory(), peer = UUID()
        let me = account("我", in: directory)
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/api/groups/\(UUID().wire)/contacts/\(peer.wire)/prekeys")))
        request.httpMethod = "POST"
        request.setValue("Bearer " + me.token, forHTTPHeaderField: "Authorization")
        XCTAssertNil(try directory.handle(request, user: me))
        let foreign = URLRequest(url: try XCTUnwrap(URL(string: "https://outside.invalid/api/accounts/me")))
        XCTAssertNil(try directory.handle(foreign, user: me))
        let unauthorized = URLRequest(url: try XCTUnwrap(URL(string: base + "/api/accounts/me")))
        let result = try XCTUnwrap(directory.handle(unauthorized, user: me))
        XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 401)
    }
}
