// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation

struct GroupDescriptor: Codable, Equatable {
    let id: UUID
    let title: String
    let ownerId: UUID
    let members: [UUID]

    func isValid(for me: UUID) -> Bool {
        let roster = Set(members)
        return (3...32).contains(members.count) && roster.count == members.count &&
            roster.contains(me) && roster.contains(ownerId) && !title.isEmpty && title.unicodeScalars.count <= 64
    }

    static func isRosterHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var rosterHash: String {
        let fields = ["secretchat-group-v1", ownerId.wire] + members.map(\.wire).sorted()
        return SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct GroupConversation: Codable, Identifiable, Equatable {
    let id: UUID
    var title: String
    var messages: [GroupChatMessage]
    var ownerId: UUID? = nil
    var members: [UUID]? = nil
    var contacts: [Contact]? = nil
    var directoryActive: Bool? = nil
    var burnedMessages: Set<BurnedGroupMessage>? = nil

    var descriptor: GroupDescriptor? {
        guard directoryActive == true, let ownerId, let members else { return nil }
        return GroupDescriptor(id: id, title: title, ownerId: ownerId, members: members)
    }
}

struct GroupChatMessage: Codable, Identifiable, Equatable {
    let id: UUID
    let sender: UUID
    private let ordinaryText: String
    private let burnText: String?
    var text: String { burnDuration == nil ? ordinaryText : (burnText ?? "") }
    let activityAtMs: Int64
    var deliveries: [GroupDelivery]? = nil
    let burnDuration: BurnDuration?
    var burnDeadlineMs: Int64?
    var attachment: ChatAttachment?
    var rowID: String { sender.wire + "/" + id.wire }

    private enum CodingKeys: String, CodingKey {
        case id, sender, activityAtMs, deliveries, burnDuration, burnDeadlineMs, burnText, attachment
        case ordinaryText = "text"
    }

    init(id: UUID, sender: UUID, text: String, activityAtMs: Int64, deliveries: [GroupDelivery]? = nil,
         burnDuration: BurnDuration? = nil, burnDeadlineMs: Int64? = nil, attachment: ChatAttachment? = nil) {
        self.id = id
        self.sender = sender
        self.activityAtMs = activityAtMs
        self.deliveries = deliveries
        self.burnDuration = burnDuration
        self.burnDeadlineMs = burnDeadlineMs
        self.attachment = attachment
        // Old vault readers require a String at "text" even though they cannot display timed bodies.
        self.ordinaryText = burnDuration == nil ? text : ""
        self.burnText = burnDuration == nil ? nil : text
    }
}

struct GroupDelivery: Codable, Equatable {
    let recipient: UUID
    let packetId: UUID
    var status: Delivery
    var reference: UUID?
}

enum GroupMessagingError: LocalizedError {
    case unavailable, membershipChanged, incompleteDirectory
    var errorDescription: String? {
        switch self {
        case .unavailable: return "当前账号无法访问此群。"
        case .membershipChanged: return "群成员信息与本机记录不符，已暂停发送。"
        case .incompleteDirectory: return "部分群成员设备不可用，已暂停发送。"
        }
    }
}
