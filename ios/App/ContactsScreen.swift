// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct ContactsScreen: View {
    @ObservedObject var model: DeviceModel
    @Environment(\.demoSession) private var demo
    @State private var invite: String?
    @State private var invitePresented = false
    @State private var query = ""
    @State private var submittedName: String?
    @State private var sentRequests: Set<UUID> = []
    @State private var sections: [AddressBookSection] = []

    var body: some View {
        List {
            if query.isEmpty {
                addressBook
            } else if let name = Nickname.normalize(query) {
                if submittedName == name {
                    DirectorySearchResults(model: model, name: name, sent: $sentRequests).id(name)
                } else {
                    Button { submittedName = name } label: { Label("搜索注册用户「\(name)」", systemImage: "magnifyingglass") }
                }
            } else {
                Text(Nickname.invalid.localizedDescription).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("通讯录")
        .scrollContentBackground(.hidden).background(InvitationStyle.paper)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "输入完整昵称，搜索注册用户")
        .onSubmit(of: .search) { submittedName = Nickname.normalize(query) }
        .onChange(of: query) {
            if Nickname.normalize(query) != submittedName { submittedName = nil }
        }
        .onChange(of: model.profile?.contacts ?? [], initial: true) { _, contacts in
            sections = AddressBookSection.group(contacts)
        }
        .refreshable { await model.refresh() }
        .sheet(isPresented: $invitePresented) {
            if let invite {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Image(systemName: "envelope.open").font(.largeTitle).foregroundStyle(InvitationStyle.ink)
                            Text("把邀请交给对方").font(.title.bold())
                            Text(model.isDemo ? "此邀请仅用于当前本机演示。" : "请发给准备注册的朋友。这个邀请码只能使用一次。")
                            Divider()
                            Text(invite).font(.title3.monospaced().weight(.semibold))
                                .textSelection(.enabled).privacySensitive()
                            Divider()
                            if let demo {
                                DemoInviteRegistration(session: demo, code: invite)
                            }
                            if !model.isDemo, let server = model.profile?.server {
                                ShareLink(item: SharedInvitation(code: invite, server: server).text) {
                                    Label("分享邀请", systemImage: "square.and.arrow.up")
                                }.buttonStyle(InvitationAction())
                                Text("邀请包含以下服务地址。朋友可在 SecretChat 首页粘贴整张邀请。")
                                    .font(.footnote).foregroundStyle(.secondary)
                                Text(server.absoluteString).font(.callout.monospaced()).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                    }
                    .navigationTitle("单次邀请").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { invitePresented = false } }
                }.protectedSurface()
            }
        }
    }

    @ViewBuilder private var addressBook: some View {
        Section {
            NavigationLink { DirectoryScreen(model: model) } label: {
                Label("好友申请", systemImage: "person.badge.plus")
            }
            inviteButton
        }
        if sections.isEmpty {
            ContentUnavailableView("通讯录为空", systemImage: "person.2", description: Text("搜索朋友的昵称添加好友，或生成邀请码邀请对方注册。"))
        } else {
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.contacts) { peer in
                        NavigationLink(value: ChatDestination.direct(peer.id)) {
                            HStack(spacing: 12) {
                                AvatarView(model: model, id: peer.id, nickname: peer.nickname, version: peer.avatarVersion, size: 42)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(peer.displayName).font(.headline)
                                    if section.id == .unnamed {
                                        Text(peer.id.wire).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    Text((model.profile?.access(to: peer) ?? .missing).title)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var inviteButton: some View {
        if invite != nil {
            Button { invitePresented = true } label: { Label("查看并分享邀请码", systemImage: "envelope") }
        }
        Button {
            Task { await model.perform {
                invite = try await model.issueInvite()
                invitePresented = true
            } }
        } label: {
            Label(invite == nil ? "生成单次邀请码" : "签发新邀请码", systemImage: "envelope.badge")
        }.disabled(model.busy)
    }

}
