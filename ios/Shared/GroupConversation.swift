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

    var descriptor: GroupDescriptor? {
        guard directoryActive == true, let ownerId, let members else { return nil }
        return GroupDescriptor(id: id, title: title, ownerId: ownerId, members: members)
    }
}

struct GroupChatMessage: Codable, Identifiable, Equatable {
    let id: UUID
    let sender: UUID
    let text: String
    let activityAtMs: Int64
    var deliveries: [GroupDelivery]? = nil
    var rowID: String { sender.wire + "/" + id.wire }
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
