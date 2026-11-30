// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct ConversationScreen: View {
    @ObservedObject var model: DeviceModel
    let id: UUID
    @State private var firstVisibleIndex: Int
    @State private var scrollMemory = HistoryScrollMemory()
    @State private var draft = ""

    init(model: DeviceModel, id: UUID) {
        self.model = model
        self.id = id
        let count = model.profile?.messages.filter { $0.peer == id }.count ?? 0
        _firstVisibleIndex = State(initialValue: max(0, count - 80))
    }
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
                    Image(systemName: "person.crop.rectangle").font(.largeTitle).foregroundStyle(InvitationStyle.ink)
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
        let thread = messages
        return GeometryReader { viewport in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 16) {
                        if thread.isEmpty {
                            Text("向对方说第一句话").font(.headline)
                            Text("首次建立会话需要联网。").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if firstVisibleIndex > 0 {
                            Button("查看更早消息") { firstVisibleIndex = max(0, firstVisibleIndex - 80) }
                        }
                        ForEach(thread.dropFirst(firstVisibleIndex), id: \.rowID) { message in
                            MessageBubble(message: message, access: access, latest: message.rowID == thread.last?.rowID) {
                                guard let peer else { return }
                                Task { await model.perform {
                                    do { try await model.recall(message, for: peer) }
                                    catch { actionIssue = error.localizedDescription; throw error }
                                } }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background {
                        GeometryReader { content in
                            Color.clear.preference(key: HistoryLayoutKey.self, value: HistoryLayout(
                                lastID: thread.last?.rowID, outgoing: thread.last?.outgoing == true,
                                height: content.size.height, viewport: viewport.size.height,
                                bottom: content.frame(in: .named("history")).maxY))
                        }
                    }
                    Color.clear.frame(height: 1).id("history-end")
                }
                .coordinateSpace(name: "history")
                .scrollDismissesKeyboard(.interactively)
                .onPreferenceChange(HistoryLayoutKey.self) { layout in
                    guard let layout, layout.viewport > 0 else { return }
                    let shouldScroll = layout.shouldScroll(after: scrollMemory.previous)
                    scrollMemory.previous = layout
                    if shouldScroll { scroll.scrollTo("history-end", anchor: .bottom) }
                }
            }
        }
    }

    private func composer(for peer: Contact) -> some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("文字消息", text: $draft, axis: .vertical)
                .lineLimit(1...6).padding(.horizontal, 14).padding(.vertical, 11)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
            Button {
                let text = draft
                Task { await model.perform {
                    try await model.send(text, to: peer)
                    if draft == text { draft = "" }
                } }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 34)).frame(width: 44, height: 44)
            }.accessibilityLabel("发送")
                .disabled(model.busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.padding(.horizontal).padding(.vertical, 8)
    }
}

struct HistoryLayout: Equatable {
    let lastID: String?
    let outgoing: Bool
    let height: CGFloat
    let viewport: CGFloat
    let bottom: CGFloat

    func shouldScroll(after previous: Self?) -> Bool {
        guard lastID != nil, height > viewport else { return false }
        guard let previous, previous.lastID != nil else { return true }
        let wasAtBottom = previous.bottom - previous.viewport <= 16
        if previous.lastID != lastID { return outgoing || wasAtBottom }
        return previous.viewport != viewport && wasAtBottom
    }
}

// Keep scroll samples without invalidating the conversation on every scroll offset change.
private final class HistoryScrollMemory { var previous: HistoryLayout? }

private struct HistoryLayoutKey: PreferenceKey {
    static var defaultValue: HistoryLayout? { nil }
    static func reduce(value: inout HistoryLayout?, nextValue: () -> HistoryLayout?) {
        if let next = nextValue() { value = next }
    }
}

private extension ChatMessage {
    var rowID: String { (outgoing ? "out-" : "in-") + id.wire }
}

private struct MessageBubble: View {
    let message: ChatMessage
    let access: ContactAccess
    let latest: Bool
    let recall: () -> Void
    @State private var expanded: Bool?

    var body: some View {
        let outgoing = message.outgoing
        VStack(alignment: outgoing ? .trailing : .leading, spacing: 5) {
            if let state = message.recallState {
                Label(state.label, systemImage: "arrow.uturn.backward")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                textBubble
            }
            if outgoing && message.recallState == nil {
                deliveryDetails
            }
        }
        .padding(outgoing ? .leading : .trailing, 40)
        .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
    }

    private var pending: Bool { message.outgoing && message.status == .pending }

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
            .contextMenu {
                if message.outgoing && access == .available {
                    Button("撤回消息", systemImage: "arrow.uturn.backward", role: .destructive, action: recall)
                }
            }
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
