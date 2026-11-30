// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct DirectoryScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var query = ""
    @State private var results: [DirectoryUser]?
    @State private var requests: [DirectoryUser] = []
    @State private var sent: Set<UUID> = []
    @State private var working = false
    @State private var error: String?
    @State private var loadedRequests = false

    var body: some View {
        List {
            Section {
                TextField("输入对方的完整昵称", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onChange(of: query) { results = nil }
                    .onSubmit { search() }
                Button("搜索", action: search).disabled(working || Nickname.normalize(query) == nil)
            } header: { Text("按昵称查找好友") } footer: { Text("同名时，可向朋友核对账号短号。") }
            if let results {
                Section("搜索结果") {
                    if results.isEmpty { Text("没有找到这个昵称").foregroundStyle(.secondary) }
                    ForEach(results) { user in
                        resultRow(user)
                    }
                }
            }
            Section {
                if loadedRequests && requests.isEmpty { Text("暂无好友申请").foregroundStyle(.secondary) }
                ForEach(requests) { user in
                    VStack(alignment: .leading, spacing: 8) {
                        identity(user)
                        HStack {
                            Button("同意") { respond(to: user.id, accept: true) }.buttonStyle(.borderedProminent)
                            Button("拒绝") { respond(to: user.id, accept: false) }.buttonStyle(.bordered)
                        }.disabled(working || model.busy)
                    }
                }
                Button("刷新申请") { Task { await loadRequests() } }.disabled(working)
            } header: { Text("收到的好友申请") }
            if working { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("添加好友")
        .task { await loadRequests() }
        .refreshable { await loadRequests() }
    }

    private func resultRow(_ user: DirectoryUser) -> some View {
        HStack {
            identity(user)
            Spacer()
            if model.profile?.contacts.contains(where: { $0.id == user.id }) == true {
                Text("已是联系人").foregroundStyle(.secondary)
            } else if requests.contains(where: { $0.id == user.id }) {
                Text("待你同意").foregroundStyle(.secondary)
            } else if sent.contains(user.id) {
                Text("申请已发送").foregroundStyle(.secondary)
            } else {
                Button("添加") { Task { await run {
                    try await model.service().requestContact(user.id)
                    sent.insert(user.id)
                } } }.buttonStyle(.bordered).disabled(working)
            }
        }
    }

    private func identity(_ user: DirectoryUser) -> some View {
        VStack(alignment: .leading) {
            Text(user.displayName).font(.headline)
            Text("账号短号 " + String(user.id.wire.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }

    private func search() {
        guard let name = Nickname.normalize(query) else { return }
        Task { await run {
            let matches = try await model.service().users(named: name)
            if Nickname.normalize(query) == name { results = matches }
        } }
    }

    private func loadRequests() async {
        await run {
            requests = try await model.service().incomingRequests()
            loadedRequests = true
        }
    }

    private func respond(to id: UUID, accept: Bool) {
        Task {
            await model.perform {
                do {
                    try await model.answerRequest(from: id, accept: accept)
                    requests.removeAll { $0.id == id }
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    @MainActor private func run(_ action: () async throws -> Void) async {
        guard !working else { return }
        working = true
        defer { working = false }
        error = nil
        do { try await action() } catch { self.error = error.localizedDescription }
    }
}

struct NicknameScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var draft: String
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    init(model: DeviceModel) {
        self.model = model
        _draft = State(initialValue: model.profile?.account?.nickname ?? "")
    }

    var body: some View {
        Form {
            Section {
                TextField("你的昵称", text: $draft).textContentType(.nickname)
            } footer: { Text("朋友可以按完整昵称找到你。改名后，已有联系人和聊天记录会保留。") }
            if let account = model.profile?.account {
                Section("我的账号短号") { Text(String(account.accountId.wire.prefix(8))).font(.body.monospaced()).textSelection(.enabled) }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            Button("保存昵称") { Task { await model.perform {
                do { try await model.updateNickname(draft); dismiss() }
                catch { issue = error.localizedDescription }
            } } }.disabled(model.busy || Nickname.normalize(draft) == nil)
        }
        .navigationTitle("我的昵称")
        .task {
            let prior = draft
            await model.perform {
                do {
                    try await model.reloadOwnNickname()
                    if draft == prior { draft = model.profile?.account?.nickname ?? "" }
                } catch { issue = error.localizedDescription }
            }
        }
    }
}
