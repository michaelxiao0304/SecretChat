// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

extension Vault {
    private var attachmentDirectory: URL { file.deletingLastPathComponent().appending(path: "attachments", directoryHint: .isDirectory) }

    func hasAttachment(tag: String) -> Bool {
        FileManager.default.fileExists(atPath: attachmentDirectory.appending(path: tag).path)
    }

    func attachmentCiphertext(tag: String) throws -> Data? {
        let url = attachmentDirectory.appending(path: tag)
        do { return try Data(contentsOf: url, options: .mappedIfSafe) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
    }

    func cacheAttachment(_ bytes: Data, tag: String) throws {
        try FileManager.default.createDirectory(at: attachmentDirectory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try bytes.write(to: attachmentDirectory.appending(path: tag), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func pruneAttachments(in state: Profile) {
        do {
            let files = try FileManager.default.contentsOfDirectory(at: attachmentDirectory, includingPropertiesForKeys: nil)
            guard !files.isEmpty else { return }
            let keep = state.attachmentCacheTags
            for file in files where !keep.contains(file.lastPathComponent) { try FileManager.default.removeItem(at: file) }
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { return }
        catch { Diagnostics.failure(.storage, "attachment.prune", error, phase: .retry) }
    }
}

extension Profile {
    var attachmentCacheTags: Set<String> {
        var tags = Set((attachmentUploads ?? []).map(\.cacheTag))
        func retain(_ attachment: ChatAttachment?) {
            guard let attachment else { return }
            tags.insert(attachment.cacheTag)
            if let original = attachment.original { tags.insert(original.cacheTag) }
        }
        for row in messages { retain(row.attachment) }
        for group in groups ?? [] {
            for row in group.messages { retain(row.attachment) }
        }
        return tags
    }
}
