// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct GroupConversationScreen: View {
    @ObservedObject var model: DeviceModel
    let id: UUID
    @State private var draft = ""
    @State private var nextBurn = NextMessageBurn.useDefault
    @State private var issue: String?
    @State private var showingMembers = false
    @State private var previewedRow: String?
    private var group: GroupConversation? { model.profile?.groups?.first { $0.id == id } }
    private var me: UUID? { model.profile?.account?.accountId }

    private var restriction: String? {
        guard let group, group.descriptor != nil else { return "群已不可用，无法发送消息。" }
        guard group.contacts != nil, let state = model.profile else { return nil }
        do { _ = try state.groupRecipients(id); return nil }
        catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(spacing: 0) {
            ChatHistory(rows: group?.messages ?? [], id: \.rowID, deadline: \.burnDeadlineMs, outgoing: { $0.sender == me }) {
                Text("群聊已创建").font(.headline)
                Text("发出第一条群消息").font(.subheadline).foregroundStyle(.secondary)
            } row: { message, _ in bubble(message) }
            if let issue {
                Text(issue).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            if let restriction {
                Text(restriction).font(.footnote).padding()
            } else {
                ChatComposer(model: model, destination: .group(id), draft: $draft, next: $nextBurn, onFailure: {
                    issue = $0.localizedDescription
                }) { text, duration in
                    try await model.sendGroup(text, id: id, burnDuration: duration)
                    issue = nil
                }
            }
        }
        .background(InvitationStyle.paper)
        .navigationTitle(group?.title ?? "群聊").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("群成员", systemImage: "person.3") { showingMembers = true }
            }
        }
        .task(id: id) {
            await model.perform {
                do { try await model.loadGroupMembers(id); issue = nil }
                catch { issue = error.localizedDescription }
            }
        }
        .sheet(isPresented: $showingMembers) {
            NavigationStack {
                List(group?.members ?? [], id: \.self) { member in
                    HStack {
                        AvatarView(model: model, id: member, nickname: nickname(member), version: avatarVersion(member), size: 36)
                        Text(member == me ? "我" : (nickname(member) ?? "未设置昵称"))
                        Spacer()
                        if member == group?.ownerId { Text("群主").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .navigationTitle("群成员").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showingMembers = false } }
            }.protectedSurface()
        }
    }

    private func contact(_ sender: UUID) -> Contact? {
        model.profile?.contacts.first { $0.id == sender } ?? group?.contacts?.first { $0.id == sender }
    }

    private func nickname(_ sender: UUID) -> String? {
        sender == me ? model.profile?.account?.nickname : contact(sender)?.nickname
    }

    private func avatarVersion(_ sender: UUID) -> String? {
        sender == me ? model.profile?.account?.avatarVersion : contact(sender)?.avatarVersion
    }

    private func bubble(_ message: GroupChatMessage) -> some View {
        let own = message.sender == me
        return VStack(alignment: own ? .trailing : .leading, spacing: 4) {
            Text(own ? "我" : (nickname(message.sender) ?? "群成员")).font(.caption).foregroundStyle(.secondary)
            BurnMessageView(duration: message.burnDuration, deadlineMs: message.burnDeadlineMs, outgoing: own, open: {
                try await openChatMessage(model: model, attachment: message.attachment,
                                          id: message.id, sender: message.sender, group: id)
                if message.attachment != nil { previewedRow = message.rowID }
            }) {
                if let attachment = message.attachment {
                    MessageAttachmentButton(model: model, attachment: attachment,
                        location: .group(id: id, sender: message.sender, message: message.id),
                        presented: Binding(get: { previewedRow == message.rowID }, set: { visible in
                            if visible { previewedRow = message.rowID }
                            else if previewedRow == message.rowID { previewedRow = nil }
                        }))
                } else {
                    Text(message.text).padding(.horizontal, 14).padding(.vertical, 10)
                        .foregroundStyle(own ? Color.white : Color.primary)
                        .background(own ? InvitationStyle.blue : Color(uiColor: .secondarySystemBackground),
                                    in: RoundedRectangle(cornerRadius: 15))
                }
            }
            if own, let attachment = message.attachment {
                AttachmentUploadStatus(model: model, attachment: attachment)
            }
            if own, let receipt = message.receiptLabel {
                Text(receipt).font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: own ? .trailing : .leading)
    }
}
