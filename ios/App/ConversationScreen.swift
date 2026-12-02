// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct ConversationScreen: View {
    @ObservedObject var model: DeviceModel
    let id: UUID
    @State private var draft = ""
    @State private var nextBurn = NextMessageBurn.useDefault
    @State private var showIdentity = false
    @State private var actionIssue: String?

    private var peer: Contact? { model.profile?.contacts.first { $0.id == id } }
    private var access: ContactAccess { model.profile?.access(to: peer) ?? .missing }
    private var messages: [ChatMessage] { model.profile?.messages.filter { $0.peer == id } ?? [] }
    private var shortID: String { String(id.wire.prefix(8)) }

    var body: some View {
        VStack(spacing: 0) {
            history
            if access == .available, let peer {
                composer(for: peer).background(InvitationStyle.paper)
            } else {
                Button { showIdentity = true } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(access.title, systemImage: "exclamationmark.shield").font(.headline)
                        if access == .identityChanged {
                            Text("目录中的设备身份与本机记录不一致。").font(.subheadline)
                        }
                        Text("新消息和待发重试已暂停。查看详情").font(.subheadline)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                }.buttonStyle(.plain).background(.regularMaterial)
            }
        }
        .background(InvitationStyle.paper)
        .navigationTitle(peer?.displayName ?? "联系人").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("联系详情", systemImage: "info.circle") { showIdentity = true }
            }
        }
        .onChange(of: access, initial: true) {
            if access != .available { Diagnostics.event(.mailbox, "conversation.paused", .skip, reason: access.diagnosticReason) }
        }
        .alert("消息操作未完成", isPresented: Binding(
            get: { actionIssue != nil }, set: { if !$0 { actionIssue = nil } }
        )) { Button("好") { actionIssue = nil } } message: { Text(actionIssue ?? "") }
        .sheet(isPresented: $showIdentity) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 16) {
                    AvatarView(model: model, id: id, nickname: peer?.nickname, version: peer?.avatarVersion, size: 60)
                    Text(peer?.displayName ?? "联系人").font(.title.bold())
                    Text("账号短号 " + shortID).font(.callout.monospaced())
                    Text(access.title).font(.headline)
                    Text(access.explanation)
                    Spacer()
                }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                .navigationTitle("联系详情").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showIdentity = false } }
            }.protectedSurface().presentationDetents([.medium, .large])
        }
    }

    private var history: some View {
        ChatHistory(rows: messages, id: \.rowID, deadline: \.burnDeadlineMs, outgoing: { $0.outgoing }) {
            Text("向对方说第一句话").font(.headline)
            Text("首次建立会话需要联网。").font(.subheadline).foregroundStyle(.secondary)
        } row: { message, latest in
            MessageBubble(model: model, message: message, access: access, latest: latest, open: {
                try await openChatMessage(model: model, attachment: message.attachment,
                                          id: message.id, sender: message.peer, group: nil)
            }) {
                guard let peer else { return }
                Task { await model.perform {
                    do { try await model.recall(message, for: peer) }
                    catch { actionIssue = error.localizedDescription; throw error }
                } }
            }
        }
    }

    private func composer(for peer: Contact) -> some View {
        ChatComposer(model: model, destination: .direct(id), draft: $draft, next: $nextBurn, onFailure: {
            actionIssue = $0.localizedDescription
        }) { text, duration in
            try await model.send(text, to: peer, burnDuration: duration)
        }
    }
}

private extension ChatMessage {
    var rowID: String { (outgoing ? "out-" : "in-") + id.wire }
}

private struct MessageBubble: View {
    @ObservedObject var model: DeviceModel
    let message: ChatMessage
    let access: ContactAccess
    let latest: Bool
    let open: () async throws -> Void
    let recall: () -> Void
    @State private var expanded: Bool?
    @State private var showAttachment = false

    var body: some View {
        let outgoing = message.outgoing
        VStack(alignment: outgoing ? .trailing : .leading, spacing: 5) {
            if let state = message.recallState {
                Label(state.label, systemImage: "arrow.uturn.backward")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                BurnMessageView(duration: message.burnDuration, deadlineMs: message.burnDeadlineMs,
                                outgoing: outgoing, open: {
                    try await open()
                    if message.attachment != nil { showAttachment = true }
                }) {
                    messageContent
                }
            }
            if outgoing && message.recallState == nil {
                if let attachment = message.attachment, pending {
                    AttachmentUploadStatus(model: model, attachment: attachment)
                }
                deliveryDetails
            }
        }
        .padding(outgoing ? .leading : .trailing, 40)
        .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
    }

    private var pending: Bool { message.outgoing && message.status == .pending }

    @ViewBuilder private var messageContent: some View {
        if message.outgoing && access == .available {
            if message.burnDuration != nil || message.burnDeadlineMs != nil {
                payload.contextMenu {
                    recallButton
                } preview: {
                    Label("阅后即焚消息", systemImage: "timer")
                        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
                }
                .accessibilityAction(named: "撤回消息", recall)
            } else {
                payload.contextMenu { recallButton }
            }
        } else {
            payload
        }
    }

    @ViewBuilder private var payload: some View {
        if let attachment = message.attachment {
            MessageAttachmentButton(model: model, attachment: attachment,
                                    location: .direct(peer: message.peer, id: message.id, outgoing: message.outgoing),
                                    presented: $showAttachment)
        } else { textBubble }
    }

    private var recallButton: some View {
        Button("撤回消息", systemImage: "arrow.uturn.backward", role: .destructive, action: recall)
    }

    private var textBubble: some View {
        Text(message.text ?? "无法解密")
            .foregroundStyle(message.outgoing && !pending ? Color.white : Color.primary)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(fill, in: RoundedRectangle(cornerRadius: 15))
            .overlay {
                if pending {
                    RoundedRectangle(cornerRadius: 15).strokeBorder(InvitationStyle.ink, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 15))
    }

    @ViewBuilder private var deliveryDetails: some View {
        let showExplanation = expanded ?? (latest && pending)
        Button { expanded = !showExplanation } label: {
            Label(message.status.label, systemImage: message.status.symbol)
                .font(.footnote.weight(.medium)).padding(.vertical, 5)
        }.buttonStyle(.plain).foregroundStyle(InvitationStyle.ink)
            .accessibilityHint("展开或收起投递说明")
        if showExplanation {
            Text(message.status.explanation(access: access)).font(.footnote)
                .multilineTextAlignment(.trailing).foregroundStyle(.secondary)
        }
    }

    private var fill: Color {
        guard message.outgoing else { return Color(uiColor: .secondarySystemBackground) }
        return message.status == .pending ? InvitationStyle.ink.opacity(0.08) : InvitationStyle.blue
    }
}

private extension RecallState {
    var label: String {
        switch self {
        case .requested: return "已请求撤回，等待对方设备确认"
        case .processed: return "对方设备已处理撤回"
        case .recalled: return "对方撤回了一条消息"
        }
    }
}
