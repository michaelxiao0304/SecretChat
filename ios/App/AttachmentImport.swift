// SPDX-License-Identifier: AGPL-3.0-only
import ImageIO
import Foundation
import UniformTypeIdentifiers

enum AttachmentImportIssue: LocalizedError {
    case unreadable, originalTooLarge, originalsExceedBatch

    var canSendCompressed: Bool {
        switch self {
        case .originalTooLarge, .originalsExceedBatch: return true
        case .unreadable: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unreadable: return "无法读取所选内容，请重新选择。"
        case .originalTooLarge: return "有原图超过 16 MiB。可以仅发送压缩图，或取消后重新选择。"
        case .originalsExceedBatch: return "本批图片连同原图超过 32 MiB。可以仅发送压缩图，或取消后减少图片数量。"
        }
    }
}

enum AttachmentImport {
    static func images(from items: [NSItemProvider], includeOriginals: Bool = true) async throws -> [AttachmentDraft] {
        guard (1...AttachmentDraft.maxCount).contains(items.count) else { throw AttachmentError.batch }
        var drafts: [AttachmentDraft] = []
        var size = 0
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let name = "照片-\(index + 1)"
            let suggested = item.suggestedName
            let draft = try await SystemImagePicker.readFile(from: item) { url in
                let preview = try jpeg(from: url)
                let original = includeOriginals ? try Self.original(from: url, suggested: suggested, fallback: name) : nil
                return try AttachmentDraft(kind: .image, name: name + ".jpg", bytes: preview, original: original)
            }
            size += draft.totalByteCount
            guard size <= AttachmentDraft.maxBatchBytes else {
                if includeOriginals { throw AttachmentImportIssue.originalsExceedBatch }
                throw AttachmentError.batch
            }
            drafts.append(draft)
        }
        return drafts
    }

    private static func original(from url: URL, suggested: String?, fallback: String) throws -> OriginalImageDraft {
        let bytes: Data
        do { bytes = try readBytes(url) }
        catch AttachmentError.size { throw AttachmentImportIssue.originalTooLarge }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let typeID = CGImageSourceGetType(source), let type = UTType(typeID as String),
              type.conforms(to: .image) else { throw AttachmentImportIssue.unreadable }
        let suggested = suggested?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = suggested.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
        let path = (name as NSString).lastPathComponent as NSString
        let ext = path.pathExtension
        if let declared = UTType(filenameExtension: ext), declared == type {
            return try OriginalImageDraft(name: path as String, bytes: bytes)
        }
        let stem = path.deletingPathExtension
        return try OriginalImageDraft(name: (stem.isEmpty ? fallback : stem) + "." + (type.preferredFilenameExtension ?? "img"),
                                      bytes: bytes)
    }

    static func jpeg(from url: URL) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let preview = try? Avatar.orientedPreview(source),
              let pixels = CGContext(data: nil, width: preview.width, height: preview.height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw AttachmentImportIssue.unreadable }
        let bounds = CGRect(x: 0, y: 0, width: preview.width, height: preview.height)
        pixels.setFillColor(gray: 1, alpha: 1)
        pixels.fill(bounds)
        pixels.draw(preview, in: bounds)
        let bytes = NSMutableData()
        guard let image = pixels.makeImage(),
              let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw AttachmentImportIssue.unreadable }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(writer), bytes.length <= AttachmentDraft.maxBytes else { throw AttachmentError.size }
        return bytes as Data
    }

    static func file(from url: URL) async throws -> AttachmentDraft {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<AttachmentDraft, Error> = .failure(AttachmentImportIssue.unreadable)
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { local in
            result = Result { try AttachmentDraft(kind: .file, name: url.lastPathComponent, bytes: readBytes(local)) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private static func readBytes(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw AttachmentImportIssue.unreadable }
        guard (values.fileSize ?? 0) <= AttachmentDraft.maxBytes else { throw AttachmentError.size }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var bytes = Data()
        repeat {
            try Task.checkCancellation()
            let limit = min(256 * 1024, AttachmentDraft.maxBytes - bytes.count + 1)
            guard let chunk = try reader.read(upToCount: limit), !chunk.isEmpty else { break }
            bytes.append(chunk)
            guard bytes.count <= AttachmentDraft.maxBytes else { throw AttachmentError.size }
        } while true
        return bytes
    }

    static func sizeLabel(_ size: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}
