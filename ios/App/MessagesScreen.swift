// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct MessagesScreen: View {
    @ObservedObject var model: DeviceModel
    let showContacts: () -> Void

    var body: some View {
        let conversations = model.profile?.conversationList ?? []
        List {
            ForEach(conversations) { row in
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
        .listStyle(.plain)
        .overlay {
            if conversations.isEmpty {
                ContentUnavailableView {
                    Label("还没有会话", systemImage: "bubble.left.and.bubble.right")
                } actions: { Button("去通讯录找朋友", action: showContacts).buttonStyle(.bordered) }
            }
        }
        .refreshable { await model.refreshGroupDirectory(); await model.refresh() }
    }
}
