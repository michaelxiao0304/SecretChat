// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

@MainActor
final class ServerWorkspaceTests: XCTestCase {
    func testDemoCannotSwitchToLiveServerOrRegisterForPush() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        var state = try Profile()
        state.server = try ServerAddress.parse("demo.invalid")
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "local")
        try root.save(state)
        let model = DeviceModel(isDemo: true, openVault: { root }, makeService: { _, _ in
            XCTFail("System push and WebSocket callbacks must not create a demo service")
            throw ClientError.invalidServer
        })
        model.open()
        await model.tokenChanged(Data([1]))
        await model.listen()
        await model.switchService(to: "https://another.example")
        XCTAssertEqual(model.profile?.server, state.server)
        XCTAssertEqual(model.profile?.account?.accountId, state.account?.accountId)
        model.closeDemo()
        model.open()
        XCTAssertNil(model.profile)
        XCTAssertNil(model.vault)
    }

    func testLegacyAccountAndNewServerKeepCredentialsMessagesAndKeysAcrossRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        var first = try Profile()
        let a = try ServerAddress.parse("https://A.example:443/chat/")
        let b = try ServerAddress.parse("https://b.example/prefix")
        first.server = a
        let device = UUID()
        first.account = Account(accountId: UUID(), deviceId: device, token: "first-secret")
        first.messages = [ChatMessage(id: UUID(), peer: UUID(), outgoing: true, text: "原账号", status: .accepted)]
        try root.save(first)
        var requests: [String] = []
        let service: (String,String?) throws -> Service = { base, token in
            try Service(base: base, token: token) { request in
                requests.append(base + " " + (request.value(forHTTPHeaderField: "Authorization") ?? "anonymous"))
                return try httpReply(200, Data("[]".utf8))
            }
        }
        let model = DeviceModel(openVault: { root }, makeService: service)
        model.open()
        let originalKey = try XCTUnwrap(model.profile?.crypto.publicBundle().identity)
        _ = try await model.service().contacts()
        await model.switchService(to: b.absoluteString)
        let secondKey = try XCTUnwrap(model.profile?.crypto.publicBundle().identity)
        XCTAssertNotEqual(originalKey, secondKey)
        XCTAssertNil(model.profile?.account)
        XCTAssertEqual(model.profile?.messages.count, 0)
        XCTAssertThrowsError(try model.service())
        var second = try XCTUnwrap(model.profile)
        second.account = Account(accountId: UUID(), deviceId: device, token: "second-secret")
        second.messages = [ChatMessage(id: UUID(), peer: UUID(), outgoing: true, text: "另一个账号", status: .pending)]
        try model.save(second)
        _ = try await model.service().contacts()
        XCTAssertThrowsError(try model.save(first))
        let ref = UUID(uuidString: "c10f8d8a-cb15-4b0e-aedb-1c1dd0e66615")!
        XCTAssertNil(try root.notificationProfile(reference: ref, route: nil))
        XCTAssertNil(try root.notificationProfile(reference: ref, route: "3f61c6a36a07c781b2b2e98010acef00b1302d80df7e0c1131b87e1a72e6fbeb"))
        XCTAssertEqual(try root.notificationProfile(reference: ref, route: "307ca208b149446a2b2d0676ad75ac44556889abb7a04b360e2939aba33cfaf0")?.account?.token, "second-secret")
        let restored = DeviceModel(openVault: { root }, makeService: service)
        restored.open()
        XCTAssertEqual(restored.profile?.messages.first?.text, "另一个账号")
        await restored.switchService(to: "HTTPS://A.example:443/chat/")
        XCTAssertEqual(restored.profile?.messages.first?.text, "原账号")
        XCTAssertEqual(try restored.profile?.crypto.publicBundle().identity, originalKey)
        _ = try await restored.service().contacts()
        await restored.switchService(to: b.absoluteString)
        XCTAssertEqual(try restored.profile?.crypto.publicBundle().identity, secondKey)
        XCTAssertEqual(restored.knownServers.count, 2)
        XCTAssertEqual(requests, [a.absoluteString+" Bearer first-secret", b.absoluteString+" Bearer second-secret", a.absoluteString+" Bearer first-secret"])
    }

    func testPushRouteMatchesSharedServerVector() throws {
        let ref = try XCTUnwrap(UUID(uuidString: "12345678-1234-4567-89ab-123456789abc"))
        let route = "d3608dfb03733efb1b63091de3dd4bdb19e8119c9ae2d68a6c15e2a4ed909027"
        XCTAssertTrue(PushRoute.matches(route, reference: ref, token: "sample-device-token"))
        XCTAssertFalse(PushRoute.matches(route, reference: ref, token: "other-device-token"))
        XCTAssertFalse(PushRoute.matches(route.uppercased(), reference: ref, token: "sample-device-token"))
    }

    func testServerAddressKeepsDistinctPrefixesAndRejectsUnsafeInputs() throws {
        XCTAssertEqual(try ServerAddress.parse(" example.test:443/chat/ "), try ServerAddress.parse("https://EXAMPLE.test/chat"))
        XCTAssertNotEqual(try ServerAddress.parse("example.test/Chat"), try ServerAddress.parse("example.test/chat"))
        for value in ["http://example.test", "https://user@host", "https://host?q=a", "https://host/#abc", " ", "/relative"] {
            XCTAssertThrowsError(try ServerAddress.parse(value), value)
        }
    }

    func testSingleLegacyPushStillWorksAndMultipleServicesFilterByActiveDevice() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        var old = try Profile()
        let a = try ServerAddress.parse("a.example/a")
        old.server = a
        let device = UUID()
        old.account = Account(accountId: UUID(), deviceId: device, token: "only-A")
        try root.save(old)
        let ref = UUID(uuidString: "c10f8d8a-cb15-4b0e-aedb-1c1dd0e66615")!
        let tag = "0731d0ac76d4a505edcdb3019f9d3e7103665648038b834850a989a645720942"
        XCTAssertEqual(try root.notificationProfile(reference: ref, route: nil)?.account?.token, "only-A")
        XCTAssertNil(try root.notificationProfile(reference: UUID(), route: tag))
        XCTAssertNil(try root.notificationProfile(reference: ref, route: "malformed"))
        let model = DeviceModel(openVault: { root })
        model.open()
        await model.switchService(to: "b.example/b")
        XCTAssertNil(try root.notificationProfile(reference: ref, route: tag))
        await model.switchService(to: a.absoluteString)
        XCTAssertEqual(try root.notificationProfile(reference: ref, route: tag)?.account?.token, "only-A")
        XCTAssertNil(try root.notificationProfile(reference: ref, route: nil))
    }
}
