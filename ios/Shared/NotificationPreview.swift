// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import UserNotifications

enum NotificationPreview {
    private static let identifierKey = "secretchatMessage"

    static func identifier(peer: UUID, message: UUID) -> String { peer.wire + "/" + message.wire }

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
                  let body = try latest.notificationBody(for: envelope, now: milliseconds()) else {
                Diagnostics.event(.push, "preview.policy", .fallback, reason: .ineligible)
                return fallback
            }
            switch body {
            case .text(let text):
                Diagnostics.event(.push, "preview.render", .ok)
                let nickname = latest.contacts.first { $0.id == envelope.senderAccountId }?.nickname
                return content(sender: envelope.senderAccountId, text: text, showBody: latest.settings.showBody,
                               message: envelope.messageId, nickname: nickname)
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
                        nickname: String? = nil) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = sender == nil ? "SecretChat" : (nickname.flatMap(Nickname.normalize) ?? "联系人")
        content.body = sender != nil && showBody ? text ?? "你有一条新消息" : "你有一条新消息"
        if let sender, let message { content.userInfo[identifierKey] = identifier(peer: sender, message: message) }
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
