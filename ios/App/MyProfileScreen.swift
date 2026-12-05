// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UserNotifications

struct MyProfileScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var notificationNote: String?
    @StateObject private var avatars = AvatarPhotoFlow()

    var body: some View {
        List {
            if let account = model.profile?.account {
                Section {
                    ProfileAvatarEditor(model: model, account: account, edit: avatars.begin)
                    NavigationLink { NicknameScreen(model: model) } label: {
                        LabeledContent("昵称", value: account.nickname ?? "设置昵称")
                    }
                }
            }
            Section {
                if model.isDemo {
                    LabeledContent("服务端地址", value: "本机演示")
                    Text("演示消息在此设备内传递。系统推送在连接真实服务后可用。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    NavigationLink { ServerSettingsScreen(model: model) } label: {
                        Label("服务端地址", systemImage: "server.rack")
                    }
                    DisclosureGroup("通知设置") { notificationControls }
                    DemoEntryButton()
                }
            }
        }
        .sheet(item: $avatars.sheet, onDismiss: avatars.didDismiss) { route in
            switch route.page {
            case .picker:
                SystemImagePicker { avatars.picked($0, from: route) }.ignoresSafeArea().protectedSurface()
            case .editor(let provider):
                AvatarImportScreen(model: model, route: route, provider: provider,
                    chooseAgain: { avatars.reselect(from: route) }, close: { avatars.close(route) })
                    .protectedSurface()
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
