// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UserNotifications

struct MyProfileScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var notificationNote: String?

    var body: some View {
        List {
            if let account = model.profile?.account {
                Section {
                    NavigationLink { AvatarSettingsScreen(model: model) } label: {
                        HStack(spacing: 14) {
                            AvatarView(model: model, id: account.accountId, nickname: account.nickname,
                                       version: account.avatarVersion, size: 60)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(account.nickname ?? "未设置昵称").font(.title3.bold())
                                Text("设置头像").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 6)
                    }
                    NavigationLink { NicknameScreen(model: model) } label: {
                        LabeledContent("昵称", value: account.nickname ?? "设置昵称")
                    }
                }
            }
            Section {
                NavigationLink { ServerSettingsScreen(model: model) } label: {
                    Label("服务端地址", systemImage: "server.rack")
                }
                DisclosureGroup("通知设置") { notificationControls }
            }
        }
    }

    @ViewBuilder private var notificationControls: some View {
        Button("启用新消息通知") {
            Task { await model.perform {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                Diagnostics.event(.push, "apns.permission", allowed ? .ok : .skip)
                if allowed { UIApplication.shared.registerForRemoteNotifications() }
                notificationNote = allowed ? "已允许通知" : "通知权限已关闭，可在系统设置中更改。"
            } }
        }
        if let notificationNote { Text(notificationNote).font(.caption) }
        Toggle("在通知中显示正文", isOn: Binding(get: { model.profile?.settings.showBody == true },
            set: { value in Task { await model.setPreview(value) } })).disabled(model.busy)
    }
}
