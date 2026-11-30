// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct DirectorySearchResults: View {
    @ObservedObject var model: DeviceModel
    let name: String
    @Binding var sent: Set<UUID>
    @State private var matches: [DirectoryUser]?
    @State private var incoming: Set<UUID> = []
    @State private var sending: UUID?
    @State private var issue: String?

    var body: some View {
        Section("注册用户") {
            if let matches {
                if matches.isEmpty { Text("没有找到这个昵称").foregroundStyle(.secondary) }
                ForEach(matches) { user in
                    HStack {
                        DirectoryIdentity(user: user)
                        Spacer()
                        action(for: user)
                    }
                }
            } else if issue == nil {
                ProgressView("正在搜索")
            }
            if let issue {
                Text(issue).foregroundStyle(.red)
                if matches == nil { Button("重新搜索") { Task { await search() } } }
            }
        }
        .task(id: name) { await search() }
    }

    @ViewBuilder private func action(for user: DirectoryUser) -> some View {
        if model.profile?.contacts.contains(where: { $0.id == user.id }) == true {
            Text("已是好友").foregroundStyle(.secondary)
        } else if incoming.contains(user.id) {
            NavigationLink("处理申请") { DirectoryScreen(model: model) }
        } else if sent.contains(user.id) {
            Text("申请已发送").foregroundStyle(.secondary)
        } else {
            Button("添加") { Task { await request(user.id) } }
                .buttonStyle(.bordered).disabled(sending != nil)
        }
    }

    @MainActor private func search() async {
        issue = nil
        do {
            let api = try model.service()
            async let users = api.users(named: name)
            async let requests = api.incomingRequests()
            let (found, pending) = try await (users, requests)
            try Task.checkCancellation()
            incoming = Set(pending.map(\.id))
            matches = found
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    @MainActor private func request(_ id: UUID) async {
        guard sending == nil else { return }
        sending = id
        defer { sending = nil }
        issue = nil
        do {
            try await model.service().requestContact(id)
            sent.insert(id)
        } catch { issue = error.localizedDescription }
    }
}

struct DirectoryScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var requests: [DirectoryUser]?
    @State private var working = false
    @State private var issue: String?

    var body: some View {
        List {
            if let requests {
                if requests.isEmpty {
                    ContentUnavailableView("暂无好友申请", systemImage: "person.badge.plus")
                }
                ForEach(requests) { user in
                    VStack(alignment: .leading, spacing: 8) {
                        DirectoryIdentity(user: user)
                        HStack {
                            Button("同意") { respond(to: user.id, accept: true) }.buttonStyle(.borderedProminent)
                            Button("拒绝") { respond(to: user.id, accept: false) }.buttonStyle(.bordered)
                        }.disabled(working || model.busy)
                    }
                }
            }
            if working { ProgressView() }
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .navigationTitle("好友申请")
        .task { await loadRequests() }
        .refreshable { await loadRequests() }
        .toolbar { Button("刷新申请", systemImage: "arrow.clockwise") { Task { await loadRequests() } }.disabled(working) }
    }

    @MainActor private func loadRequests() async {
        guard !working else { return }
        working = true
        defer { working = false }
        issue = nil
        do { requests = try await model.service().incomingRequests() }
        catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func respond(to id: UUID, accept: Bool) {
        Task {
            guard !working else { return }
            working = true
            defer { working = false }
            await model.perform {
                do {
                    try await model.answerRequest(from: id, accept: accept)
                    requests?.removeAll { $0.id == id }
                    issue = nil
                } catch { issue = error.localizedDescription }
            }
        }
    }
}

private struct DirectoryIdentity: View {
    let user: DirectoryUser

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(user.displayName).font(.headline)
            Text("账号短号 " + String(user.id.wire.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
        }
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
