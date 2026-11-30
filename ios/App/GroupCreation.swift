// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

struct GroupDraft {
    var id = UUID()
    var title = "" { didSet { if title != oldValue { id = UUID() } } }
    var invited: Set<UUID> = [] { didSet { if invited != oldValue { id = UUID() } } }

    var name: String? {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !title.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              (1...64).contains(value.unicodeScalars.count) else { return nil }
        return value
    }

    func members(in profile: Profile) -> [UUID]? {
        guard name != nil, let owner = profile.account?.accountId,
              !invited.contains(owner), (2...31).contains(invited.count) else { return nil }
        let eligible = Set(profile.contacts.filter { profile.allows($0) }.map(\.id))
        guard invited.isSubset(of: eligible) else { return nil }
        return invited.union([owner]).sorted { $0.wire < $1.wire }
    }
}

enum GroupActionError: LocalizedError {
    case invalidSelection, missing, directoryUnavailable
    var errorDescription: String? {
        switch self {
        case .invalidSelection: return "请填写 1 至 64 个字符的群名，并选择 2 至 31 位可联系的好友。"
        case .missing: return "此群已不在当前服务的群目录中。"
        case .directoryUnavailable: return "此服务尚未支持群聊，请更新服务端。"
        }
    }
}
