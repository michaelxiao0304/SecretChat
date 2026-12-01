// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import SecretChat

final class AttachmentInterfaceTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testPhotoSelectionKeepsOrderOrientsSamplesAndStripsPrivateMetadata() async throws {
        func provider(width: Int, height: Int) throws -> NSItemProvider {
            let url = directory.appending(path: "\(width).jpg")
            let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, try XCTUnwrap(canvas.makeImage()), [
                kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 22.5]
            ] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            let item = NSItemProvider()
            item.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { reply in
                reply(url, false, nil)
                return nil
            }
            return item
        }
        let images = try await AttachmentImport.images(from: [provider(width: 4096, height: 2048), provider(width: 100, height: 40)])
        XCTAssertEqual(images.map(\.name), ["照片-1.jpg", "照片-2.jpg"])
        for (index, image) in images.enumerated() {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(image.bytes as CFData, nil))
            let tags = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertEqual(tags[kCGImagePropertyPixelWidth] as? Int, index == 0 ? 1024 : 40)
            XCTAssertEqual(tags[kCGImagePropertyPixelHeight] as? Int, index == 0 ? 2048 : 100)
            XCTAssertNil(tags[kCGImagePropertyGPSDictionary])
            XCTAssertEqual(tags[kCGImagePropertyOrientation] as? Int ?? 1, 1)
        }
    }

    func testDocumentImportPreservesBytesAndRejectsOversizeRegularFile() async throws {
        let url = directory.appending(path: "会议记录.txt")
        let bytes = Data("测试".utf8)
        try bytes.write(to: url)
        let selected = try await AttachmentImport.file(from: url)
        XCTAssertEqual(selected.bytes, bytes)
        XCTAssertEqual(selected.name, "会议记录.txt")
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(AttachmentDraft.maxBytes + 1))
        try handle.close()
        do { _ = try await AttachmentImport.file(from: url); XCTFail("oversize document accepted") }
        catch AttachmentError.size {}
    }

    @MainActor
    func testOpeningDirectAndGroupBurnAttachmentsWaitsForAvailableCiphertext() async throws {
        let vault = try Vault(directory: directory, key: SymmetricKey(size: .bits256))
        let model = DeviceModel(openVault: { vault }, makeService: { _, _ in throw URLError(.notConnectedToInternet) })
        model.open()
        var profile = try XCTUnwrap(model.profile)
        let me = UUID(), sender = UUID(), group = UUID()
        profile.account = Account(accountId: me, deviceId: UUID(), token: "fixture")
        profile.server = URL(string: "https://fixture.example/secretchat")
        let peer = Contact(accountId: sender, deviceId: UUID(), identityKey: Data([1]), blocked: false)
        profile.contacts = [peer]
        profile.groups = [GroupConversation(id: group, title: "测试", messages: [], ownerId: me,
                                            members: [me, sender, UUID()], contacts: [peer], directoryActive: true)]
        for groupID in [nil, Optional(group)] {
            let (ref, ciphertext) = try AttachmentDraft(kind: .file, name: "文档", bytes: Data("内容".utf8)).seal()
            let id = UUID()
            if groupID == nil {
                profile.messages.append(ChatMessage(id: id, peer: sender, outgoing: false, text: nil, status: .received,
                                                    burnDuration: .thirtySeconds, attachment: ref))
            } else {
                profile.groups?[0].messages.append(GroupChatMessage(id: id, sender: sender, text: "", activityAtMs: 10,
                                                                    burnDuration: .thirtySeconds, attachment: ref))
            }
            try model.save(profile)
            do { try await openChatMessage(model: model, attachment: ref, id: id, sender: sender, group: groupID)
                XCTFail("unavailable ciphertext started the timer")
            } catch {}
            let state = try XCTUnwrap(model.profile)
            XCTAssertFalse(state.readableAttachment(ref, now: milliseconds()))
            XCTAssertNil(groupID == nil ? state.messages.last?.burnDeadlineMs : state.groups?[0].messages.last?.burnDeadlineMs)
            try XCTUnwrap(model.vault).cacheAttachment(ciphertext, tag: ref.cacheTag)
            try await openChatMessage(model: model, attachment: ref, id: id, sender: sender, group: groupID)
            profile = try XCTUnwrap(model.profile)
            XCTAssertTrue(profile.readableAttachment(ref, now: milliseconds()))
        }
    }

    func testProtectedPreviewNeverOpensASealedOrExpiredMessage() {
        XCTAssertNil(AttachmentPreviewPolicy(duration: .thirtySeconds, deadline: nil, outgoing: false, now: 10))
        XCTAssertEqual(AttachmentPreviewPolicy(duration: .thirtySeconds, deadline: nil, outgoing: true, now: 10)?.timed, true)
        XCTAssertEqual(AttachmentPreviewPolicy(duration: .thirtySeconds, deadline: 100, outgoing: false, now: 99)?.deadline, 100)
        XCTAssertNil(AttachmentPreviewPolicy(duration: .thirtySeconds, deadline: 100, outgoing: false, now: 100))
        XCTAssertEqual(AttachmentPreviewPolicy(duration: nil, deadline: nil, outgoing: false, now: 10)?.timed, false)
    }

    func testUnsupportedFileRequiresOrdinarySending() async throws {
        let draft = try AttachmentDraft(kind: .file, name: "数据.bin", bytes: Data([0, 1, 2]))
        let timed = await ProtectedDocument.canSend(draft, duration: .thirtySeconds)
        let ordinary = await ProtectedDocument.canSend(draft, duration: nil)
        XCTAssertFalse(timed)
        XCTAssertTrue(ordinary)
    }

    func testProtectedTextPagesAndOrdinaryPreviewFileCleanup() throws {
        let value = String(repeating: "春", count: 4097)
        guard case .text(let pages) = ProtectedDocument(data: Data(value.utf8)) else { return XCTFail("text preview missing") }
        XCTAssertEqual(pages.count, 2)
        XCTAssertEqual(pages.joined(), value)
        guard case .unsupported = ProtectedDocument(data: Data([0, 1, 2])) else { return XCTFail("unexpected binary preview") }
        var file: AttachmentPreviewFile? = try AttachmentPreviewFile(name: "文本.txt", bytes: Data(value.utf8))
        let url = try XCTUnwrap(file?.url)
        XCTAssertEqual(try Data(contentsOf: url), Data(value.utf8))
        file = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
