// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct ServerSettingsScreen: View {
    @ObservedObject var model: DeviceModel

    @State private var address = ""
    @State private var switching = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if !model.knownServers.isEmpty {
                Section("已保存的服务") {
                    ForEach(model.knownServers, id: \.self) { server in
                        Button {
                            Task { await choose(server.absoluteString) }
                        } label: {
                            HStack {
                                Text(server.absoluteString)
                                Spacer()
                                if (try? ServerAddress.parse(model.profile?.server?.absoluteString ?? "")) == server {
                                    Image(systemName: "checkmark").accessibilityLabel("当前服务")
                                }
                            }
                        }
                    }
                }
            }
            Section {
                TextField("HTTPS 服务地址（含部署前缀）", text: $address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("切换服务") { Task { await choose(address) } }
                    .disabled((try? ServerAddress.parse(address)) == nil)
            } header: { Text("其他服务") } footer: {
                Text("每个服务独立保存账号和聊天记录。首次使用新服务时，需要凭该服务的邀请码注册。")
            }
            if model.profile?.account != nil {
                Section {
                    NavigationLink("开发联调") { RegistrationSettingsForm(initial: .load()) }
                }
            }
            if switching { ProgressView("正在切换服务") }
            if let issue = model.issue { Text(issue).foregroundStyle(.red) }
        }
        .disabled(switching)
        .navigationTitle("服务端地址").navigationBarTitleDisplayMode(.inline)
    }

    private func choose(_ address: String) async {
        guard !switching else { return }
        switching = true
        defer { switching = false }
        if let current = model.profile?.server,
           let target = try? ServerAddress.parse(address), target == (try? ServerAddress.parse(current.absoluteString)) {
            dismiss()
        } else {
            await model.switchService(to: address)
        }
    }
}

struct RegistrationSettingsForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var settings: RegistrationServiceSettings
    @State private var error: String?
    private let saved: ((RegistrationServiceSettings) -> Void)?

    init(initial: RegistrationServiceSettings, saved: ((RegistrationServiceSettings) -> Void)? = nil) {
        _settings = State(initialValue: initial)
        self.saved = saved
    }

    var body: some View {
        Form {
            Section {
                TextField("HTTPS 服务根地址（含部署前缀）", text: $settings.server)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onChange(of: settings.server) { error = nil }
                Toggle("服务已开启免验证码联调", isOn: $settings.development)
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
                else { Text("仅在测试服务已开启免验证码注册时打开。") }
            }
        }
        .navigationTitle("开发联调").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成", action: save) } }
    }

    private func save() {
        do {
            let value = try settings.save()
            Diagnostics.event(.account, "registration.settings.saved", .ok)
            if let saved { saved(value) } else { dismiss() }
        } catch {
            self.error = "请填写 HTTPS 主机和路径，例如 example.com/secretchat。地址中不能包含空格、账号或查询参数。"
            Diagnostics.failure(.account, "registration.settings.saved", error)
        }
    }
}
