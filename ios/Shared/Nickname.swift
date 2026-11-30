// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

enum Nickname: LocalizedError {
    case invalid
    var errorDescription: String? { "昵称需为 1 至 32 个字符，不能包含控制字符。" }

    static func normalize(_ input: String) -> String? {
        let scalars = input.unicodeScalars
        func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }
        guard !scalars.contains(where: { $0.properties.generalCategory == .control }),
              let first = scalars.firstIndex(where: isNameCharacter),
              let last = scalars.lastIndex(where: isNameCharacter) else { return nil }
        let value = String(scalars[first...last]).precomposedStringWithCanonicalMapping
        return value.unicodeScalars.count <= 32 ? value : nil
    }
}

struct DirectoryUser: Codable, Identifiable, Equatable {
    let accountId: UUID
    let nickname: String?
    var avatarVersion: String? = nil
    var id: UUID { accountId }
    var displayName: String { nickname.flatMap(Nickname.normalize) ?? "未设置昵称" }
}
