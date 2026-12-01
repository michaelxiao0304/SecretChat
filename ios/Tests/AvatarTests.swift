// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import SecretChat

final class AvatarTests: XCTestCase {
    private func photo() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.5, green: 0.1, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let bytes = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        let tags: [CFString:Any] = [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 23.4, kCGImagePropertyGPSLatitudeRef: "N"]]
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), tags as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    func testAvatarIsSquareBoundedJPEGAndStripsOriginalLocation() throws {
        let original = try photo()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let before = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any])
        XCTAssertNotNil(before[kCGImagePropertyGPSDictionary])
        let avatar = try Avatar.prepare(source)
        let output = try XCTUnwrap(CGImageSourceCreateWithData(avatar as CFData, nil))
        let after = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString:Any])
        XCTAssertEqual(CGImageSourceGetType(output) as String?, UTType.jpeg.identifier)
        XCTAssertEqual(after[kCGImagePropertyPixelWidth] as? Int, 256)
        XCTAssertEqual(after[kCGImagePropertyPixelHeight] as? Int, 256)
        XCTAssertNil(after[kCGImagePropertyGPSDictionary])
        XCTAssertLessThanOrEqual(avatar.count, 65_536)
        XCTAssertFalse(Avatar.isValidJPEG(original))
        XCTAssertFalse(Avatar.isValidJPEG(Data(repeating: 0, count: 65_537)))
        XCTAssertFalse(Avatar.isValidJPEG(Data([0xff, 0xd8, 0xff, 0xd9])))
    }

    func testInitialIsAWholeNicknameCharacterOrAccountIDPrefix() {
        let id = UUID(uuidString: "abc00000-0000-0000-0000-000000000000")!
        XCTAssertEqual(Avatar.initial(nickname: " 👩🏽‍💻云 ", id: id), "👩🏽‍💻")
        XCTAssertEqual(Avatar.initial(nickname: "陈航", id: id), "陈")
        XCTAssertEqual(Avatar.initial(nickname: nil, id: id), "A")
    }

    @MainActor
    func testAvatarUsesAuthenticatedVersionedRouteAndEncryptedOfflineCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try Vault(directory: folder, key: SymmetricKey(size: .bits256))
        let own = UUID(), peer = UUID(), bytes = try Avatar.prepare(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
        let version = Avatar.version(of: bytes)
        var state = try Profile()
        state.server = URL(string: "https://test.invalid/chat")
        state.account = Account(accountId: own, deviceId: UUID(), token: "device-token")
        state.contacts = [Contact(accountId: peer, deviceId: UUID(), identityKey: Data([3]), blocked: false, nickname: "林", avatarVersion: version)]
        try vault.save(state)
        var calls: [String] = []
        let services: (String, String?) throws -> Service = { base, token in
            try Service(base: base, token: token) { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer device-token")
                let method = try XCTUnwrap(request.httpMethod)
                calls.append(method)
                if method == "GET" {
                    XCTAssertEqual(request.url?.path, "/chat/api/accounts/" + peer.wire + "/avatar")
                    XCTAssertEqual(request.url?.query, "version=" + version)
                    return try httpReply(200, bytes)
                }
                XCTAssertEqual(request.url?.path, "/chat/api/accounts/me/avatar")
                if method == "PUT" {
                    XCTAssertEqual(request.httpBody, bytes)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
                }
                return try httpReply(204, Data())
            }
        }
        let model = DeviceModel(openVault: { vault }, makeService: services)
        model.open()
        let first = try await model.avatar(for: peer, version: version)
        XCTAssertEqual(first, bytes)
        try await model.updateAvatar(bytes)
        XCTAssertEqual(try vault.load()?.account?.avatarVersion, version)
        let restarted = DeviceModel(openVault: { vault }, makeService: services)
        restarted.open()
        let cached = try await restarted.avatar(for: peer, version: version)
        XCTAssertEqual(cached, bytes)
        let ours = try await restarted.avatar(for: own, version: version)
        XCTAssertEqual(ours, bytes)
        var hidden = try XCTUnwrap(restarted.profile)
        hidden.contacts[0].blocked = true
        try restarted.save(hidden)
        let blocked = try await restarted.avatar(for: peer, version: version)
        XCTAssertNil(blocked)
        try await restarted.updateAvatar(nil)
        XCTAssertNil(try vault.load()?.account?.avatarVersion)
        XCTAssertEqual(calls, ["GET", "PUT", "DELETE"])
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.hasDirectoryPath == false {
            XCTAssertNil(try Data(contentsOf: file).range(of: bytes))
        }
    }

    func testAvatarRejectsAResponseForAnotherRevisionAndInvalidUpload() async throws {
        let bytes = try Avatar.prepare(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
        var requests = 0
        let api = try Service(base: "https://test.invalid", token: "t") { _ in
            requests += 1
            return try httpReply(200, bytes)
        }
        do { _ = try await api.avatar(for: UUID(), version: String(repeating: "0", count: 64)); XCTFail() } catch Avatar.invalid {}
        do { try await api.setAvatar(Data([0])); XCTFail() } catch Avatar.invalid {}
        XCTAssertEqual(requests, 1)
    }

    @MainActor
    func testUnavailableAvatarRouteExplainsFailureAndKeepsSavedAvatar() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try Vault(directory: folder, key: SymmetricKey(size: .bits256))
        let owner = UUID(), requestID = UUID()
        let bytes = try Avatar.prepare(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
        var state = try Profile()
        let version = Avatar.version(of: bytes)
        state.account = Account(accountId: owner, deviceId: UUID(), token: "test", avatarVersion: version)
        state.server = URL(string: "https://test.invalid")
        try vault.save(state)
        vault.cacheAvatar(bytes, for: owner)
        var status = 404
        let model = DeviceModel(openVault: { vault }) { base, token in
            try Service(base: base, token: token) { _ in
                try httpReply(status, Data(), headers: ["X-Request-ID": requestID.wire])
            }
        }
        model.open()
        for change in [Optional(bytes), nil] {
            do { try await model.updateAvatar(change); XCTFail("Expected HTTP 404") }
            catch {
                XCTAssertTrue(error.localizedDescription.contains("头像接口"))
                XCTAssertTrue(error.localizedDescription.contains(requestID.wire))
            }
        }
        status = 503
        do { try await model.updateAvatar(nil); XCTFail("Expected HTTP 503") }
        catch let error as Service.Failure {
            XCTAssertEqual(error.status, 503)
            XCTAssertEqual(error.requestID, requestID)
        }
        XCTAssertEqual(model.profile?.account?.avatarVersion, version)
        XCTAssertEqual(try vault.load()?.account?.avatarVersion, version)
        XCTAssertEqual(vault.cachedAvatar(for: owner, version: version), bytes)
    }
}
