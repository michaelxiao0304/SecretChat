// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct MessagesScreen: View {
    @ObservedObject var model: DeviceModel
    let showContacts: () -> Void
    @State private var deletion: ConversationDeletionTarget?

    var body: some View {
        let conversations = model.profile?.conversationList ?? []
        let pending = model.pendingHistoryConfirmations
        List {
            ForEach(conversations) { row in
                if let target = model.deletionTarget(for: row) {
                    conversationLink(row)
                        .contextMenu {
                            Button(role: .destructive) { deletion = target } label: {
                                Label("删除会话", systemImage: "trash")
                            }
                        }
                        .accessibilityAction(named: Text("删除会话")) { deletion = target }
                } else {
                    conversationLink(row)
                }
            }
            if !pending.isEmpty {
                Section("待确认的删除请求") {
                    ForEach(pending) { target in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(target.title).font(.headline)
                                Text("等待对方设备确认").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            Spacer()
                            Button("重试") { Task { await model.retryHistoryDeletion(target) } }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("重试发送给" + target.title + "的删除请求")
                                .disabled(model.busy)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if conversations.isEmpty && pending.isEmpty {
                ContentUnavailableView {
                    Label("还没有会话", systemImage: "bubble.left.and.bubble.right")
                } actions: { Button("去通讯录找朋友", action: showContacts).buttonStyle(.bordered) }
            }
        }
        .refreshable { await model.refreshGroupDirectory(); await model.refresh() }
        .alert(item: $deletion) { target in
            Alert(title: Text(target.question), message: Text(target.explanation),
                  primaryButton: .destructive(Text("删除会话")) { Task { await model.deleteConversation(target) } },
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    private func conversationLink(_ row: ConversationRow) -> some View {
        NavigationLink(value: row.id) {
            HStack(spacing: 12) {
                AvatarView(model: model, id: row.avatarID, nickname: row.avatarName, version: row.avatarVersion)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(row.title).font(.headline)
                        if case .group = row.id { Text("群聊").font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(row.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }.padding(.vertical, 3)
        }
    }
}
