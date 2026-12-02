// SPDX-License-Identifier: AGPL-3.0-only
import Darwin
import ImageIO
import Foundation
import UniformTypeIdentifiers

enum AttachmentImportIssue: LocalizedError {
    case unreadable, invalidDocumentSelection, originalTooLarge, originalsExceedBatch

    var canSendCompressed: Bool {
        switch self {
        case .originalTooLarge, .originalsExceedBatch: return true
        case .unreadable, .invalidDocumentSelection: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .unreadable: return "无法读取所选内容，请重新选择。"
        case .invalidDocumentSelection: return "未收到一份有效文件，请重新选择。"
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
                return try AttachmentDraft(kind: .image, name: name + ".jpg", bytes: preview.bytes, original: original,
                                           previewDimensions: preview.dimensions)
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

    private static func jpeg(from url: URL) throws -> (bytes: Data, dimensions: ImagePreviewDimensions?) {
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
        return (bytes as Data, ImagePreviewDimensions(width: image.width, height: image.height))
    }

    static func file(from url: URL) async throws -> AttachmentDraft {
        try ProviderDocument(url).read()
    }

    fileprivate static func readBytes(_ url: URL) throws -> Data {
        let descriptor = openForReading(url)
        guard descriptor >= 0 else { throw AttachmentImportIssue.unreadable }
        let reader = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? reader.close() }
        return try readBytes(reader)
    }

    fileprivate static func openForReading(_ url: URL) -> Int32 {
        url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
    }

    fileprivate static func readBytes(_ reader: FileHandle) throws -> Data {
        try Task.checkCancellation()
        var info = stat()
        guard fstat(reader.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw AttachmentImportIssue.unreadable
        }
        guard info.st_size <= AttachmentDraft.maxBytes else { throw AttachmentError.size }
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

// Keep a provider's security scope from handoff through its coordinated read.
private final class ProviderDocument {
    private let url: URL
    private let scoped: Bool

    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }

    func read() throws -> AttachmentDraft {
        try Task.checkCancellation()
        var coordinationError: NSError?
        var result: Result<AttachmentDraft, Error> = .failure(AttachmentImportIssue.unreadable)
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { local in
            result = Result { try AttachmentDraft(kind: .file, name: self.url.lastPathComponent,
                                                  bytes: AttachmentImport.readBytes(local)) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}

// UIKit's import picker supplies a local copy. Holding its open descriptor across sheet
// dismissal lets us unlink the copy immediately, even if the user cancels before reading.
actor PickedAttachmentFile {
    private enum Source { case imported(FileHandle), borrowed(ProviderDocument) }

    private let name: String
    private var source: Source?

    init(pickerCopy url: URL) throws {
        guard url.isFileURL else { throw AttachmentImportIssue.unreadable }
        name = url.lastPathComponent
        guard Self.isImportLocation(url) else {
            // A provider URL outside the app's import locations is never ours to delete.
            source = .borrowed(ProviderDocument(url))
            return
        }
        let descriptor = AttachmentImport.openForReading(url)
        let removed = Self.unlinkCopy(url)
        guard descriptor >= 0 else { throw AttachmentImportIssue.unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard removed else { throw AttachmentImportIssue.unreadable }
        source = .imported(handle)
    }

    func read() async throws -> AttachmentDraft {
        guard let source else { throw AttachmentImportIssue.unreadable }
        self.source = nil
        try Task.checkCancellation()
        switch source {
        case .imported(let handle):
            defer { try? handle.close() }
            return try AttachmentDraft(kind: .file, name: name, bytes: AttachmentImport.readBytes(handle))
        case .borrowed(let document):
            return try document.read()
        }
    }

    static func discardPickerCopy(_ url: URL) {
        if isImportLocation(url) { _ = unlinkCopy(url) }
    }

    private static func isImportLocation(_ url: URL) -> Bool {
        guard url.isFileURL, !url.lastPathComponent.isEmpty else { return false }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let manager = FileManager.default
        let roots = [manager.temporaryDirectory] + manager.urls(for: .documentDirectory, in: .userDomainMask).map {
            $0.appending(component: "Inbox", directoryHint: .isDirectory)
        }
        return roots.contains { root in
            parent.starts(with: root.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
        }
    }

    // unlink only removes a single directory entry and can never recursively delete a folder.
    private static func unlinkCopy(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            if Darwin.unlink(path) == 0 || errno == ENOENT { return true }
            Diagnostics.event(.storage, "attachment.import.cleanup", .failed, reason: .file, code: Int(errno))
            return false
        }
    }
}
