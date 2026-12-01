// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import ImageIO
import PhotosUI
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

    private func centerJPEG(_ source: CGImageSource) throws -> Data {
        let image = try Avatar.orientedPreview(source)
        return try Avatar.jpeg(image, crop: AvatarCrop(width: image.width, height: image.height))
    }

    func testAvatarIsSquareBoundedJPEGAndStripsOriginalLocation() throws {
        let original = try photo()
        let source = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let before = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any])
        XCTAssertNotNil(before[kCGImagePropertyGPSDictionary])
        let avatar = try centerJPEG(source)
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

    func testCropClampsMovementAndZoomToImagePixels() {
        var crop = AvatarCrop(width: 601, height: 301)
        XCTAssertEqual(crop.rect, CGRect(x: 150, y: 0, width: 301, height: 301))
        crop.move(by: CGSize(width: 700, height: 190), in: 300)
        XCTAssertEqual(crop.rect.origin, .zero)
        crop.setZoom(100)
        XCTAssertEqual(crop.zoom, 4)
        crop.move(by: CGSize(width: -9999, height: -9999), in: 300)
        XCTAssertEqual(crop.rect, CGRect(x: 526, y: 226, width: 75, height: 75))
        crop.setZoom(0)
        XCTAssertEqual(crop.rect, CGRect(x: 300, y: 0, width: 301, height: 301))
        var interior = AvatarCrop(width: 400, height: 200)
        interior.setZoom(2)
        interior.move(by: CGSize(width: 30, height: -20), in: 200)
        XCTAssertEqual(interior.rect, CGRect(x: 135, y: 60, width: 100, height: 100))
        interior.move(by: CGSize(width: 1, height: 1), in: 0)
        XCTAssertEqual(interior.rect.origin, CGPoint(x: 135, y: 60))
        var tiny = AvatarCrop(width: 1, height: 2)
        tiny.setZoom(4)
        XCTAssertEqual(tiny.rect.width, 1)
    }

    func testPanningAnEXIFRotatedPhotoEncodesChosenPixelsAndStripsTags() throws {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 600, height: 200, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for (x, red, blue) in [(0, 1.0, 0.0), (200, 0.0, 0.0), (400, 0.0, 1.0)] {
            canvas.setFillColor(red: red, green: 0, blue: blue, alpha: 1)
            canvas.fill(CGRect(x: x, y: 0, width: 200, height: 200))
        }
        let original = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(original, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(canvas.makeImage()),
            [kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 23.4]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let input = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let preview = try Avatar.orientedPreview(input)
        XCTAssertEqual(preview.height, preview.width * 3)
        for (drag, channel) in [(1000.0, 0), (-1000.0, 2)] {
            var crop = AvatarCrop(width: preview.width, height: preview.height)
            crop.setZoom(2)
            crop.move(by: CGSize(width: 0, height: drag), in: 100)
            let bytes = try Avatar.jpeg(preview, crop: crop)
            XCTAssertTrue(Avatar.isValidJPEG(bytes))
            let output = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            let tags = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(output, 0, nil) as? [CFString: Any])
            XCTAssertNil(tags[kCGImagePropertyGPSDictionary])
            XCTAssertEqual(tags[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            pixel.draw(try XCTUnwrap(CGImageSourceCreateImageAtIndex(output, 0, nil)), in: CGRect(x: 0, y: 0, width: 1, height: 1))
            XCTAssertGreaterThan(try XCTUnwrap(pixel.data).assumingMemoryBound(to: UInt8.self)[channel], 225)
        }
    }

    func testExportReplacesPixelsOutsideCircularPreviewWithWhite() throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil))
        let encoded = try centerJPEG(source)
        let jpeg = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(jpeg, 0, nil))
        func rgb(x: Int, y: Int) throws -> [UInt8] {
            let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
            let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let values = try XCTUnwrap(pixel.data).assumingMemoryBound(to: UInt8.self)
            return [values[0], values[1], values[2]]
        }
        for x in [2, image.width - 3] {
            for y in [2, image.height - 3] {
                XCTAssertTrue(try rgb(x: x, y: y).allSatisfy { $0 >= 245 })
            }
        }
        let center = try rgb(x: image.width / 2, y: image.height / 2)
        XCTAssertLessThan(center[1], 80)
        XCTAssertGreaterThan(center[0], 100)
        XCTAssertGreaterThan(center[2], 180)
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
        let own = UUID(), peer = UUID(), bytes = try centerJPEG(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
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
        let bytes = try centerJPEG(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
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
    func testImagePickerPreservesOrderedMultiSelectAndReportsCancellationOnce() {
        var cancelled: [Bool] = []
        let single = SystemImagePicker { cancelled.append($0 == nil) }
        XCTAssertEqual(single.configuration.selectionLimit, 1)
        let coordinator = single.makeCoordinator()
        let picker = PHPickerViewController(configuration: single.configuration)
        coordinator.picker(picker, didFinishPicking: [])
        coordinator.picker(picker, didFinishPicking: [])
        XCTAssertEqual(cancelled, [true])
        let multiple = SystemImagePicker(maxSelectionCount: 3) { _ in }
        XCTAssertEqual(multiple.configuration.selectionLimit, 3)
        XCTAssertEqual(multiple.configuration.selection, .ordered)
    }

    func testPhotoImportCanRetryTheSameConcreteRepresentationAfterReadFailure() async throws {
        let original = try photo()
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().wire + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { done in
            if FileManager.default.fileExists(atPath: url.path) { done(url, false, nil) }
            else { done(nil, false, CocoaError(.fileNoSuchFile)) }
            return nil
        }
        do { _ = try await AvatarPhotoImport.load(provider); XCTFail("Missing source should allow retry") } catch {}
        try original.write(to: url)
        let image = try await AvatarPhotoImport.load(provider)
        XCTAssertEqual(image.width * 2, image.height * 3)
        do { _ = try await AvatarPhotoImport.load(NSItemProvider()); XCTFail("Expected unsupported image") }
        catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadUnknown) }
    }

    @MainActor
    func testPickerMustDismissBeforeCropAndStalePickerCannotDismissTheCrop() throws {
        let flow = AvatarPhotoFlow()
        let target = AvatarEditTarget(workspaceID: UUID(), accountID: UUID())
        let selected = NSItemProvider()
        var records: [DiagnosticRecord] = []
        try Diagnostics.$observer.withValue({ records.append($0) }) {
            flow.begin(target)
            let first = try XCTUnwrap(flow.sheet)
            flow.picked(selected, from: first)
            XCTAssertNil(flow.sheet)
            flow.begin(target)
            flow.picked(nil, from: first)
            XCTAssertNil(flow.sheet)
            flow.didDismiss()
            let editor = try XCTUnwrap(flow.sheet)
            guard case let .editor(provider) = editor.page else { return XCTFail("Expected crop editor") }
            XCTAssertTrue(provider === selected)
            XCTAssertEqual(editor.trace, first.trace)
            XCTAssertNotEqual(editor.id, first.id)
            flow.didDismiss()
            flow.close(first)
            flow.reselect(from: first)
            flow.picked(nil, from: first)
            XCTAssertEqual(flow.sheet?.id, editor.id)

            flow.reselect(from: editor)
            XCTAssertNil(flow.sheet)
            flow.didDismiss()
            let second = try XCTUnwrap(flow.sheet)
            guard case .picker = second.page else { return XCTFail("Expected picker") }
            flow.picked(nil, from: second)
            flow.didDismiss()
            XCTAssertNil(flow.sheet)
            XCTAssertEqual(Set(records.map(\.trace)), [first.trace.wire])
            XCTAssertTrue(records.contains { $0.stage.description == "avatar.picker.selected" })
            XCTAssertTrue(records.contains { $0.stage.description == "avatar.picker.cancelled" })

            flow.begin(target)
            flow.picked(selected, from: try XCTUnwrap(flow.sheet))
            flow.didDismiss()
            let repicked = try XCTUnwrap(flow.sheet)
            XCTAssertNotEqual(repicked.trace, first.trace)
            flow.close(repicked)
            flow.didDismiss()
            XCTAssertNil(flow.sheet)
        }
    }

    @MainActor
    func testCancelledOrStaleEditsNeverUploadAndFailedConfirmationCanRetry() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try Vault(directory: folder, key: SymmetricKey(size: .bits256))
        let owner = UUID(), old = String(repeating: "a", count: 64)
        var state = try Profile()
        state.server = try ServerAddress.parse("first.example")
        state.account = Account(accountId: owner, deviceId: UUID(), token: "first", avatarVersion: old)
        try vault.save(state)
        var status = 503
        var requests: [Data?] = []
        let model = DeviceModel(openVault: { vault }) { base, token in
            try Service(base: base, token: token) { request in
                XCTAssertEqual(request.url?.host, "first.example")
                XCTAssertEqual(request.httpMethod, "PUT")
                requests.append(request.httpBody)
                return try httpReply(status, Data())
            }
        }
        model.open()
        let target = AvatarEditTarget(workspaceID: model.workspaceID, accountID: owner)
        let preview = try Avatar.orientedPreview(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
        var crop = AvatarCrop(width: preview.width, height: preview.height)
        crop.setZoom(2)
        let bytes = try Avatar.jpeg(preview, crop: crop)
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(model.profile?.account?.avatarVersion, old)

        let cancelled = Task { @MainActor in try await target.save(bytes, using: model) }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled edit uploaded") } catch is CancellationError {}
        XCTAssertTrue(requests.isEmpty)

        do { try await target.save(bytes, using: model); XCTFail("Expected failed save") }
        catch let error as Service.Failure { XCTAssertEqual(error.status, 503) }
        XCTAssertEqual(model.profile?.account?.avatarVersion, old)
        status = 204
        try await target.save(bytes, using: model)
        XCTAssertEqual(model.profile?.account?.avatarVersion, Avatar.version(of: bytes))

        await model.switchService(to: "second.example")
        var other = try XCTUnwrap(model.profile)
        other.account = Account(accountId: owner, deviceId: UUID(), token: "second")
        try model.save(other)
        do { try await target.save(bytes, using: model); XCTFail("Upload crossed services") }
        catch is CancellationError {}
        XCTAssertNil(model.profile?.account?.avatarVersion)
        XCTAssertEqual(requests, [bytes, bytes])
    }

    @MainActor
    func testUnavailableAvatarRouteExplainsFailureAndKeepsSavedAvatar() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try Vault(directory: folder, key: SymmetricKey(size: .bits256))
        let owner = UUID(), requestID = UUID()
        let bytes = try centerJPEG(XCTUnwrap(CGImageSourceCreateWithData(photo() as CFData, nil)))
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
