// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation

enum AttachmentKind: String, Codable { case image, file }

enum AttachmentError: LocalizedError {
    case size, batch, invalidName, damaged, unavailable

    var errorDescription: String? {
        switch self {
        case .size: return "每份附件最大为 16 MiB。"
        case .batch: return "一次最多发送 9 份附件，总量最大为 32 MiB。"
        case .invalidName: return "文件名无效，请重命名后再试。"
        case .damaged: return "附件未通过完整性校验，请重新下载。"
        case .unavailable: return "当前无法读取此附件。"
        }
    }
}

struct AttachmentDraft {
    static let maxBytes = 16 * 1024 * 1024
    static let maxBatchBytes = 32 * 1024 * 1024
    static let maxCount = 9
    let kind: AttachmentKind
    let name: String
    let bytes: Data

    init(kind: AttachmentKind, name: String, bytes: Data) throws {
        guard bytes.count <= Self.maxBytes else { throw AttachmentError.size }
        self.kind = kind
        self.name = try ChatAttachment.checkedName(name)
        self.bytes = bytes
    }

    func seal() throws -> (ChatAttachment, Data) {
        let key = SymmetricKey(size: .bits256)
        let ref = ChatAttachment(id: UUID(), kind: kind, name: name, byteCount: bytes.count,
                                 key: key.withUnsafeBytes { Data($0) })
        let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(ref.id.wire.utf8))
        guard let sealed = box.combined else { throw AttachmentError.damaged }
        return (ref, sealed)
    }
}

struct ChatAttachment: Codable, Equatable, Identifiable {
    let id: UUID
    let kind: AttachmentKind
    let name: String
    let byteCount: Int
    private let key: Data
    var sealedCount: Int { byteCount + 28 }

    // Distinct authenticated offers cannot replace each other's local ciphertext, even with a reused UUID.
    let cacheTag: String
    private enum CodingKeys: String, CodingKey { case id, kind, name, byteCount, key }

    private static func cacheTag(id: UUID, key: Data) -> String {
        SHA256.hash(data: Data(id.wire.utf8) + key).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate init(id: UUID, kind: AttachmentKind, name: String, byteCount: Int, key: Data) {
        self.id = id
        self.kind = kind
        self.name = name
        self.byteCount = byteCount
        self.key = key
        cacheTag = Self.cacheTag(id: id, key: key)
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        kind = try fields.decode(AttachmentKind.self, forKey: .kind)
        name = try Self.checkedName(fields.decode(String.self, forKey: .name))
        byteCount = try fields.decode(Int.self, forKey: .byteCount)
        key = try fields.decode(Data.self, forKey: .key)
        guard (0...AttachmentDraft.maxBytes).contains(byteCount), key.count == 32 else { throw AttachmentError.damaged }
        cacheTag = Self.cacheTag(id: id, key: key)
    }

    fileprivate static func checkedName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...255).contains(name.utf8.count), name != ".", name != "..",
              name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
        else { throw AttachmentError.invalidName }
        return name
    }

    func open(_ bytes: Data) throws -> Data {
        guard bytes.count == sealedCount else { throw AttachmentError.damaged }
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: SymmetricKey(data: key),
                                    authenticating: Data(id.wire.utf8))
        } catch { throw AttachmentError.damaged }
    }
}

// Contains ciphertext location and delivery state only. Decryption keys live in the message history.
struct AttachmentUpload: Codable {
    static let chunkSize = 512 * 1024
    let id: UUID
    let cacheTag: String
    let sealedCount: Int
    let recipientAccountId: UUID?
    let groupId: UUID?
    let packets: Set<UUID>
    var nextChunk = 0
    var chunkCount: Int { (sealedCount + Self.chunkSize - 1) / Self.chunkSize }
}
