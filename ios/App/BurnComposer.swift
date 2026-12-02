// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

enum NextMessageBurn: Hashable {
    case useDefault
    case override(BurnDuration?)

    func effective(default duration: BurnDuration?) -> BurnDuration? {
        switch self {
        case .useDefault: return duration
        case .override(let value): return value
        }
    }
}

struct ChatComposer: View {
    @ObservedObject var model: DeviceModel
    let destination: ChatDestination
    @Binding var draft: String
    @Binding var next: NextMessageBurn
    let onFailure: (Error) -> Void
    let send: (String, BurnDuration?) async throws -> Void

    @StateObject private var attachments = ComposerAttachmentFlow()
    @State private var showsSettings = false
    @State private var sending = false

    private var defaultDuration: BurnDuration? { model.burnDefault(for: destination) }
    private var duration: BurnDuration? { next.effective(default: defaultDuration) }
    private var effectiveLabel: String { duration.map { "本条阅后即焚 · " + $0.label } ?? "本条为普通消息" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if duration != nil || next != .useDefault {
                Text(effectiveLabel).font(.footnote.weight(.medium))
                if duration != nil {
                    Text(destination.burnTimingSummary + " 旧版需更新。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            AttachmentComposerStatus(flow: attachments, model: model) { next = .useDefault }
            HStack(alignment: .bottom, spacing: 6) {
                durationMenu
                TextField("文字消息", text: $draft, axis: .vertical)
                    .lineLimit(1...6).padding(.horizontal, 14).padding(.vertical, 11)
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                Button(action: sendDraft) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 34)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("发送")
                .disabled(model.busy || sending || attachments.phase != .idle || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                AttachmentComposerButton(flow: attachments, model: model, destination: destination, duration: duration,
                                         committed: { next = .useDefault })
                    .disabled(sending)
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .sheet(isPresented: $showsSettings) {
            BurnSettings(model: model, destination: destination).protectedSurface()
        }
    }

    private var durationMenu: some View {
        Menu {
            Section("仅下一条消息") {
                Picker("本条时长", selection: $next) {
                    Text("沿用默认（\(defaultDuration?.label ?? "关闭")）").tag(NextMessageBurn.useDefault)
                    Text("关闭").tag(NextMessageBurn.override(nil))
                    ForEach(BurnDuration.allCases, id: \.self) { duration in
                        Text(duration.label).tag(NextMessageBurn.override(duration))
                    }
                }.pickerStyle(.inline)
            }
            Button("会话默认设置", systemImage: "slider.horizontal.3") { showsSettings = true }
        } label: {
            Image(systemName: "timer").font(.title3)
                .foregroundStyle(duration == nil ? Color.secondary : InvitationStyle.ink)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("阅后即焚")
        .accessibilityValue(effectiveLabel)
        .accessibilityIdentifier("burn.next")
        .disabled(sending || attachments.phase != .idle)
    }

    private func sendDraft() {
        guard !sending else { return }
        let text = draft
        let selected = duration
        sending = true
        Task {
            await model.perform {
                do { try await send(text, selected) }
                catch { onFailure(error); throw error }
                if draft == text { draft = "" }
                next = .useDefault
            }
            sending = false
        }
    }
}

private struct BurnSettings: View {
    @ObservedObject var model: DeviceModel
    let destination: ChatDestination
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("默认时长", selection: Binding(
                        get: { model.burnDefault(for: destination) },
                        set: { value in Task { await model.setBurnDefault(value, for: destination) } }
                    )) {
                        Text("关闭").tag(nil as BurnDuration?)
                        ForEach(BurnDuration.allCases, id: \.self) { duration in
                            Text(duration.label).tag(Optional(duration))
                        }
                    }.pickerStyle(.inline).disabled(model.busy)
                } header: {
                    Text("会话默认 · 仅我发出的消息")
                } footer: {
                    Text("在输入框旁点时钟，可以单独设置下一条消息。")
                }

                Section("何时开始计时") {
                    Text(destination.burnTimingSummary)
                    Text("时间到了，消息会从对应设备的会话中移除。")
                }
                Section {
                    Text("收件人需将 SecretChat 更新到支持阅后即焚的版本，才能查看这类消息。")
                }
                if let issue = model.issue { Text(issue).foregroundStyle(.secondary) }
            }
            .navigationTitle("阅后即焚").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}

private extension ChatDestination {
    var burnTimingSummary: String {
        switch self {
        case .direct: return "我从服务端接收后计时，对方从首次点开时计时。"
        case .group: return "我从服务端接收首份消息后计时，每位成员从自己首次点开时计时。"
        }
    }
}
