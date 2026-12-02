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

struct OriginalImageDraft {
    let name: String
    let bytes: Data

    init(name: String, bytes: Data) throws {
        guard bytes.count <= AttachmentDraft.maxBytes else { throw AttachmentError.size }
        self.name = try AttachmentResource.checkedName(name)
        self.bytes = bytes
    }
}

struct ImagePreviewDimensions: Equatable {
    let width: Int
    let height: Int

    init?(width: Int?, height: Int?) {
        guard let width, let height, (1...2048).contains(width), (1...2048).contains(height) else { return nil }
        self.width = width
        self.height = height
    }
}

struct AttachmentDraft {
    static let maxBytes = 16 * 1024 * 1024
    static let maxBatchBytes = 32 * 1024 * 1024
    static let maxCount = 9
    let kind: AttachmentKind
    let name: String
    let bytes: Data
    let original: OriginalImageDraft?
    let previewDimensions: ImagePreviewDimensions?
    var totalByteCount: Int { bytes.count + (original?.bytes.count ?? 0) }

    init(kind: AttachmentKind, name: String, bytes: Data, original: OriginalImageDraft? = nil,
         previewDimensions: ImagePreviewDimensions? = nil) throws {
        guard bytes.count <= Self.maxBytes else { throw AttachmentError.size }
        guard kind == .image || original == nil else { throw AttachmentError.damaged }
        self.kind = kind
        self.name = try AttachmentResource.checkedName(name)
        self.bytes = bytes
        self.original = original
        self.previewDimensions = kind == .image ? previewDimensions : nil
    }

    // A caller collecting a single ciphertext must never silently drop a requested original.
    func seal() throws -> (ChatAttachment, Data) {
        guard original == nil else { throw AttachmentError.damaged }
        let (primary, sealed) = try AttachmentResource.seal(bytes, name: name)
        return (ChatAttachment(kind: kind, primary: primary, original: nil, previewDimensions: previewDimensions), sealed)
    }

    func seal(includeOriginal: Bool, cache: (AttachmentResource, Data) throws -> Void) throws -> ChatAttachment {
        let (primary, sealed) = try AttachmentResource.seal(bytes, name: name)
        try cache(primary, sealed)
        var originalResource: AttachmentResource?
        if includeOriginal, let original {
            let (resource, ciphertext) = try AttachmentResource.seal(original.bytes, name: original.name)
            try cache(resource, ciphertext)
            originalResource = resource
        }
        return ChatAttachment(kind: kind, primary: primary, original: originalResource, previewDimensions: previewDimensions)
    }
}

struct AttachmentResource: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let byteCount: Int
    fileprivate let key: Data
    var sealedCount: Int { byteCount + 28 }
    let cacheTag: String

    private enum CodingKeys: String, CodingKey { case id, name, byteCount, key }

    private init(id: UUID, name: String, byteCount: Int, key: Data) {
        self.id = id
        self.name = name
        self.byteCount = byteCount
        self.key = key
        cacheTag = SHA256.hash(data: Data(id.wire.utf8) + key).map { String(format: "%02x", $0) }.joined()
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let byteCount = try fields.decode(Int.self, forKey: .byteCount)
        let key = try fields.decode(Data.self, forKey: .key)
        guard (0...AttachmentDraft.maxBytes).contains(byteCount), key.count == 32 else { throw AttachmentError.damaged }
        try self.init(id: fields.decode(UUID.self, forKey: .id),
                      name: Self.checkedName(fields.decode(String.self, forKey: .name)), byteCount: byteCount, key: key)
    }

    fileprivate static func checkedName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...255).contains(name.utf8.count), name != ".", name != "..",
              name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
        else { throw AttachmentError.invalidName }
        return name
    }

    fileprivate static func seal(_ bytes: Data, name: String) throws -> (AttachmentResource, Data) {
        let key = SymmetricKey(size: .bits256)
        let resource = AttachmentResource(id: UUID(), name: name, byteCount: bytes.count,
                                          key: key.withUnsafeBytes { Data($0) })
        let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(resource.id.wire.utf8))
        guard let ciphertext = box.combined else { throw AttachmentError.damaged }
        return (resource, ciphertext)
    }

    func open(_ bytes: Data) throws -> Data {
        guard bytes.count == sealedCount else { throw AttachmentError.damaged }
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: SymmetricKey(data: key),
                                    authenticating: Data(id.wire.utf8))
        } catch { throw AttachmentError.damaged }
    }
}

struct ChatAttachment: Codable, Equatable, Identifiable {
    let kind: AttachmentKind
    let primary: AttachmentResource
    let original: AttachmentResource?
    let previewDimensions: ImagePreviewDimensions?

    // Older clients decode the primary resource from the top-level fields.
    private enum CodingKeys: String, CodingKey { case kind, original, previewWidth, previewHeight }

    var resources: [AttachmentResource] { original.map { [primary, $0] } ?? [primary] }

    var id: UUID { primary.id }
    var name: String { primary.name }
    var byteCount: Int { primary.byteCount }
    var cacheTag: String { primary.cacheTag }
    var sealedCount: Int { primary.sealedCount }
    func open(_ bytes: Data) throws -> Data { try primary.open(bytes) }

    fileprivate init(kind: AttachmentKind, primary: AttachmentResource, original: AttachmentResource?,
                     previewDimensions: ImagePreviewDimensions?) {
        self.kind = kind
        self.primary = primary
        self.original = original
        self.previewDimensions = previewDimensions
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        kind = try fields.decode(AttachmentKind.self, forKey: .kind)
        primary = try AttachmentResource(from: decoder)
        if kind == .image {
            let width = try? fields.decode(Int.self, forKey: .previewWidth)
            let height = try? fields.decode(Int.self, forKey: .previewHeight)
            previewDimensions = ImagePreviewDimensions(width: width, height: height)
        } else { previewDimensions = nil }
        original = try fields.decodeIfPresent(AttachmentResource.self, forKey: .original)
        if let original {
            guard kind == .image, original.id != primary.id, original.key != primary.key else { throw AttachmentError.damaged }
        }
    }

    func encode(to encoder: Encoder) throws {
        try primary.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(kind, forKey: .kind)
        try fields.encodeIfPresent(original, forKey: .original)
        try fields.encodeIfPresent(previewDimensions?.width, forKey: .previewWidth)
        try fields.encodeIfPresent(previewDimensions?.height, forKey: .previewHeight)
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
    var lastFailure: AttachmentUploadFailure?
    var nextChunk = 0
    var chunkCount: Int { (sealedCount + Self.chunkSize - 1) / Self.chunkSize }
}

enum AttachmentUploadFailure: Codable, Equatable {
    case service(Int, UUID?), network, unavailable, other

    init(_ error: Error) {
        switch error {
        case let failure as Service.Failure: self = .service(failure.status, failure.requestID)
        case is URLError: self = .network
        case AttachmentError.unavailable: self = .unavailable
        default: self = .other
        }
    }

    var message: String {
        switch self {
        case .service(let status, let id): return Service.Failure(status: status, requestID: id).localizedDescription
        case .network: return "附件上传遇到网络错误。"
        case .unavailable: return "暂时无法读取本机的附件副本。"
        case .other: return "上次上传未完成。"
        }
    }
}
