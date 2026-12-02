// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

struct ConversationDeletionTarget: Identifiable {
    let id: UUID
    let title: String
    let workspace: UUID
    let version: UInt64?

    var question: String { "删除与「\(title)」的会话？" }

    var explanation: String {
        "本机会清除这段聊天记录，并向对方发送删除请求。对方使用支持此功能的版本上线后会处理请求。之后的新消息会重新出现在消息列表。"
    }
}

extension DeviceModel {
    func deletionTarget(for row: ConversationRow) -> ConversationDeletionTarget? {
        guard case .direct(let peer) = row.id, let profile, profile.canDeleteHistory(row.id) else { return nil }
        return ConversationDeletionTarget(id: peer, title: row.title, workspace: workspaceID,
                                          version: profile.historyVersion(for: row.id))
    }

    var pendingHistoryConfirmations: [ConversationDeletionTarget] {
        guard let profile else { return [] }
        return (profile.historyDeletions ?? []).reversed().compactMap { record in
            guard record.awaitingConfirmation else { return nil }
            let title = profile.contacts.first { $0.id == record.peerID }?.displayName ?? "联系人"
            return ConversationDeletionTarget(id: record.peerID, title: title, workspace: workspaceID, version: record.version)
        }
    }

    private func historySelected(_ target: ConversationDeletionTarget) -> Profile? {
        guard target.workspace == workspaceID, let profile,
              profile.historyVersion(for: .direct(target.id)) == target.version,
              profile.messages.contains(where: { $0.peer == target.id }) else { return nil }
        return profile
    }

    func retryHistoryDeletion(_ target: ConversationDeletionTarget) async {
        guard target.workspace == workspaceID, let version = target.version else { return }
        await perform {
            guard var state = profile else { throw ClientError.missingAccount }
            if try state.retryHistoryDeletion(.direct(target.id), version: version, now: burnClock()) { try save(state) }
            await refresh()
        }
    }

    func deleteConversation(_ target: ConversationDeletionTarget) async {
        await perform {
            guard let initial = historySelected(target) else { return }
            guard let peer = initial.contacts.first(where: { $0.id == target.id }) else { throw ContactAccess.missing }
            let access = initial.access(forSending: peer)
            guard access == .available else { throw access }
            let bundle = initial.crypto.hasSession(with: peer.id) ? nil : try await service().bundle(for: peer)
            try Task.checkCancellation()
            guard var state = historySelected(target) else { return }
            let currentAccess = state.access(forSending: peer)
            guard currentAccess == .available else { throw currentAccess }
            try state.beginHistoryDeletion(.direct(peer.id), bundle: bundle, now: burnClock())
            try save(state)
            Diagnostics.event(.mailbox, "history.delete.committed", .ok)
            await refresh()
        }
    }
}
