// SPDX-License-Identifier: AGPL-3.0-only
import ImageIO
import Foundation
import UniformTypeIdentifiers

enum AttachmentImportIssue: LocalizedError {
    case unreadable

    var errorDescription: String? {
        switch self {
        case .unreadable: return "无法读取所选内容，请重新选择。"
        }
    }
}

enum AttachmentImport {
    static func images(from items: [NSItemProvider]) async throws -> [AttachmentDraft] {
        guard (1...AttachmentDraft.maxCount).contains(items.count) else { throw AttachmentError.batch }
        var drafts: [AttachmentDraft] = []
        var size = 0
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let bytes = try await SystemImagePicker.readFile(from: item) { try jpeg(from: $0) }
            size += bytes.count
            guard size <= AttachmentDraft.maxBatchBytes else { throw AttachmentError.batch }
            drafts.append(try AttachmentDraft(kind: .image, name: "照片-\(index + 1).jpg", bytes: bytes))
        }
        return drafts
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
            result = Result { try readFile(local, name: url.lastPathComponent) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private static func readFile(_ url: URL, name: String) throws -> AttachmentDraft {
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
        return try AttachmentDraft(kind: .file, name: name, bytes: bytes)
    }

    static func sizeLabel(_ size: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }
}
