// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

enum ChatDestination: Hashable {
    case direct(UUID)
    case group(UUID)
}

struct ConversationRow: Identifiable {
    let id: ChatDestination
    let title: String
    let avatarName: String?
    let avatarVersion: String?
    let preview: String
    let activityAtMs: Int64?

    var avatarID: UUID {
        switch id {
        case .direct(let id), .group(let id): return id
        }
    }
}

extension Profile {
    var conversationList: [ConversationRow] {
        let people = Dictionary(contacts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<UUID> = []
        var rows: [ConversationRow] = []
        for last in messages.reversed() where seen.insert(last.peer).inserted {
            let peer = people[last.peer]
            rows.append(ConversationRow(id: .direct(last.peer), title: peer?.displayName ?? "联系人",
                avatarName: peer?.nickname, avatarVersion: peer?.avatarVersion, preview: last.preview,
                activityAtMs: last.activityAtMs))
        }
        for group in groups ?? [] {
            let last = group.messages.last
            rows.append(ConversationRow(id: .group(group.id), title: group.title,
                avatarName: group.title, avatarVersion: nil, preview: last?.preview ?? "暂无消息",
                activityAtMs: last?.activityAtMs))
        }
        // A stable sort preserves the stored message order for pre-timestamp histories.
        return rows.sorted { ($0.activityAtMs ?? .min) > ($1.activityAtMs ?? .min) }
    }
}

extension ChatMessage {
    var preview: String {
        switch recallState {
        case .requested: return "已请求撤回"
        case .processed: return "对方设备已处理撤回"
        case .recalled: return "对方撤回了一条消息"
        case nil: return burnDuration == nil ? attachment?.listLabel ?? text ?? "无法解密" : "阅后即焚消息"
        }
    }
}

extension GroupChatMessage {
    var preview: String { burnDuration == nil ? attachment?.listLabel ?? text : "阅后即焚消息" }

    var receiptLabel: String? {
        guard let deliveries, !deliveries.isEmpty else { return nil }
        let received = deliveries.filter { $0.status == .received }.count
        let pending = deliveries.filter { $0.status == .pending }.count
        if pending == deliveries.count { return "待提交" }
        let expired = deliveries.filter { $0.status == .expired || $0.status == .unconfirmed }.count
        var label = "对方设备已确认 \(received)/\(deliveries.count)"
        if pending > 0 { label += " · \(pending) 份待提交" }
        if expired > 0 { label += " · \(expired) 份未确认" }
        return label
    }
}

private extension ChatAttachment {
    var listLabel: String { kind == .image ? "[图片]" : "[文件]" }
}
