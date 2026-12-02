// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import UserNotifications

enum NotificationPreview {
    private static let identifierKey = "secretchatMessage"

    static func identifier(peer: UUID, message: UUID) -> String { peer.wire + "/" + message.wire }

    static func removeHistory(peer: UUID, before version: UInt64) async {
        let center = UNUserNotificationCenter.current()
        let requests = await center.deliveredNotifications().map(\.request)
        let removed = requests.filter { belongsToHistory($0.content, peer: peer, before: version) }.map(\.identifier)
        if !removed.isEmpty { center.removeDeliveredNotifications(withIdentifiers: removed) }
    }

    static func belongsToHistory(_ content: UNNotificationContent, peer: UUID, before version: UInt64) -> Bool {
        guard let tag = content.userInfo[identifierKey] as? String, tag.hasPrefix(peer.wire + "/") else { return false }
        let generation = (content.userInfo["secretchatHistoryVersion"] as? NSNumber)?.uint64Value ?? 0
        return generation < version
    }

    static func removeDelivered(_ identifiers: Set<String>) async {
        guard !identifiers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let requests = await center.deliveredNotifications().map(\.request)
        let removed = requests.filter { request in
            guard let value = request.content.userInfo[identifierKey] as? String else { return false }
            return identifiers.contains(value)
        }.map(\.identifier)
        if !removed.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: removed)
            Diagnostics.event(.push, "preview.removed", .ok, count: removed.count)
        }
    }

    static func render(reference: UUID, load: () throws -> Profile?,
                       remove: (Set<String>) async -> Void = removeDelivered,
                       clear: (UUID, UInt64) async -> Void = removeHistory,
                       fetch: (URL, Account, UUID) async throws -> Incoming) async -> UNNotificationContent {
        let fallback = content(sender: nil, text: nil, showBody: false)
        do {
            guard let initial = try load(), let base = initial.server, let account = initial.account else {
                Diagnostics.event(.push, "preview.profile", .fallback, reason: .unavailable)
                return fallback
            }
            let envelope = try await fetch(base, account, reference)
            // A block, account change or foreground receipt during fetch must take effect immediately.
            guard let latest = try load(), latest.server == base, latest.account?.accountId == account.accountId,
                  latest.account?.deviceId == account.deviceId,
                  envelope.reference == reference,
                  let message = try latest.notificationContent(for: envelope, now: milliseconds()) else {
                Diagnostics.event(.push, "preview.policy", .fallback, reason: .ineligible)
                return fallback
            }
            switch message.body {
            case .deleteHistory:
                if let version = message.historyVersion { await clear(envelope.senderAccountId, version) }
                return fallback
            case .historyDeleted: return fallback
            case .text(let text):
                Diagnostics.event(.push, "preview.render", .ok)
                let nickname = latest.contacts.first { $0.id == envelope.senderAccountId }?.nickname
                return content(sender: envelope.senderAccountId, text: text, showBody: latest.settings.showBody,
                               message: envelope.messageId, nickname: nickname, historyVersion: message.historyVersion)
            case .recall(let target):
                await remove([identifier(peer: envelope.senderAccountId, message: target)])
                return fallback
            case .attachment, .burnText, .groupText, .recallAck:
                return fallback
            }
        } catch {
            Diagnostics.failure(.push, "preview.render", error, phase: .fallback)
            return fallback
        }
    }

    static func content(sender: UUID?, text: String?, showBody: Bool, message: UUID? = nil,
                        nickname: String? = nil, historyVersion: UInt64? = nil) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = sender == nil ? "SecretChat" : (nickname.flatMap(Nickname.normalize) ?? "联系人")
        content.body = sender != nil && showBody ? text ?? "你有一条新消息" : "你有一条新消息"
        if let sender, let message { content.userInfo[identifierKey] = identifier(peer: sender, message: message) }
        if let historyVersion { content.userInfo["secretchatHistoryVersion"] = NSNumber(value: historyVersion) }
        return content
    }
}

final class NotificationCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?

    init(_ handler: @escaping (UNNotificationContent) -> Void) { self.handler = handler }

    func finish(_ content: UNNotificationContent) {
        let callback = lock.withLock {
            defer { handler = nil }
            return handler
        }
        callback?(content)
    }
}
