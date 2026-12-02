// SPDX-License-Identifier: AGPL-3.0-only
import ImageIO
import Photos
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import SecretChat

final class ImageMessageTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func setUpWithError() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func cameraPhoto(oversize: Bool = false) throws -> (provider: NSItemProvider, bytes: Data) {
        let url = directory.appending(path: "camera-temporary.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        if oversize {
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: UInt64(AttachmentDraft.maxBytes + 1))
            try file.close()
        }
        let item = NSItemProvider()
        item.suggestedName = "湖边合影.PNG"
        item.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .all) { reply in
            reply(url, false, nil)
            return nil
        }
        return (item, try Data(contentsOf: url))
    }

    func testOversizeOriginalNeedsExplicitCompressedOnlyConsent() async throws {
        let photo = try cameraPhoto(oversize: true)
        do {
            _ = try await AttachmentImport.images(from: [photo.provider])
            XCTFail("超过 16 MiB 的原图被静默接受或降级")
        } catch AttachmentImportIssue.originalTooLarge {}
        let compressed = try await AttachmentImport.images(from: [photo.provider], includeOriginals: false)
        XCTAssertFalse(compressed[0].bytes.isEmpty)
        XCTAssertNil(compressed[0].original)
        XCTAssertEqual(compressed[0].previewDimensions, ImagePreviewDimensions(width: 40, height: 120))
    }

    func testOriginalKeepsSelectedNameFormatAndEveryByteWhilePreviewIsJPEG() async throws {
        let photo = try cameraPhoto()
        let drafts = try await AttachmentImport.images(from: [photo.provider])
        let original = try XCTUnwrap(drafts.first?.original)
        XCTAssertEqual(original.name, "湖边合影.PNG")
        XCTAssertEqual(original.bytes, photo.bytes)
        let preview = try XCTUnwrap(CGImageSourceCreateWithData(drafts[0].bytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(preview) as String?, UTType.jpeg.identifier)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(preview, 0, nil) as? [CFString: Any])
        let dimensions = try XCTUnwrap(drafts[0].previewDimensions)
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, dimensions.width)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, dimensions.height)
        let file = try await AttachmentPreviewFile.originalImage(name: original.name, bytes: original.bytes)
        XCTAssertEqual(file.url.lastPathComponent, original.name)
        XCTAssertEqual(try Data(contentsOf: file.url), photo.bytes)
        file.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
    }

    @MainActor
    func testBubbleKeepsItsRenderedSizeWhileLoadingDisplayingFailingAndReleasingPixels() throws {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 200, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        func measured(_ dimensions: ImagePreviewDimensions?, image: CGImage?, failed: Bool = false) -> CGSize {
            var size = CGSize.zero
            let content = InlineChatImageContent(dimensions: dimensions, image: image, failed: failed)
            ImageRenderer(content: content).render { value, _ in size = value }
            return size
        }
        let cases: [(ImagePreviewDimensions?, CGSize)] = [
            (.init(width: 200, height: 50), CGSize(width: 212, height: 53)),
            (.init(width: 300, height: 1200), CGSize(width: 60, height: 240)),
            (.init(width: 2048, height: 1), CGSize(width: 212, height: 44)),
            (nil, CGSize(width: 148, height: 108))
        ]
        for (dimensions, expected) in cases {
            XCTAssertEqual(measured(dimensions, image: nil), expected)
            XCTAssertEqual(measured(dimensions, image: bitmap), expected)
            XCTAssertEqual(measured(dimensions, image: nil, failed: true), expected)
            XCTAssertEqual(measured(dimensions, image: nil), expected)
        }
    }

    func testImageLoadStartsWithoutScrollGeometryAndSkipsOffscreenRows() {
        let size = CGSize(width: 212, height: 100)
        XCTAssertTrue(ChatImageLayout.isVisible(size, in: nil))
        XCTAssertTrue(ChatImageLayout.isVisible(size, in: .zero))
        XCTAssertTrue(ChatImageLayout.isVisible(size, in: CGRect(x: 0, y: 80, width: 240, height: 500)))
        XCTAssertFalse(ChatImageLayout.isVisible(size, in: CGRect(x: 0, y: 140, width: 240, height: 500)))
    }

    @MainActor
    func testAlbumSaveRequestsOnlyAddAccessAndUsesOriginalFile() async throws {
        let photo = try cameraPhoto()
        let original = try await AttachmentPreviewFile.originalImage(name: "照片.png", bytes: photo.bytes)
        var added: Data?
        let album = OriginalPhotoLibrary(requestAccess: { level in
            XCTAssertEqual(level, .addOnly)
            return .authorized
        }, addFile: { url in added = try Data(contentsOf: url) })
        try await album.save(original.url, allowed: { true })
        XCTAssertEqual(added, photo.bytes)
    }

    @MainActor
    func testAlbumDenialAndRevocationDuringPromptNeverWrite() async throws {
        let url = directory.appending(path: "普通.png")
        let denied = OriginalPhotoLibrary(requestAccess: { _ in .denied }, addFile: { _ in XCTFail("unexpected save") })
        do { try await denied.save(url, allowed: { true }); XCTFail("denial reported as success") }
        catch OriginalPhotoLibrary.SaveError.permission {}
        var allowed = true
        let changed = OriginalPhotoLibrary(requestAccess: { _ in allowed = false; return .authorized },
                                           addFile: { _ in XCTFail("unexpected save after access changed") })
        do { try await changed.save(url, allowed: { allowed }); XCTFail("revoked image was saved") }
        catch is CancellationError {}
    }
}
