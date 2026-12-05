// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct DemoEntryButton: View {
    @State private var presented = false
    @State private var session: DemoSession?

    var body: some View {
        Button { presented = true } label: {
            Label("体验演示 · Try Demo", systemImage: "bubble.left.and.bubble.right")
        }
        .accessibilityIdentifier("demo.enter")
        .fullScreenCover(isPresented: $presented, onDismiss: {
            session?.close()
            session = nil
            Diagnostics.event(.lifecycle, "demo.close", .ok)
        }) {
            DemoScreen(session: $session).protectedSurface()
        }
    }
}

private struct DemoScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var session: DemoSession?
    @State private var problem: String?
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("本机演示 · 联系人自动回复").font(.subheadline)
                Spacer()
                Button("退出演示") { dismiss() }
            }
            .padding(.horizontal).padding(.vertical, 8)
            Divider()
            if let session {
                DemoWorkspace(session: session, model: session.model)
            } else if let problem {
                ContentUnavailableView {
                    Label("无法开启演示", systemImage: "exclamationmark.bubble")
                } description: { Text(problem) } actions: {
                    Button("重试") { attempt += 1 }
                }
            } else {
                ProgressView("正在准备示例对话…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .tint(InvitationStyle.ink)
        .task(id: attempt) {
            guard session == nil else { return }
            problem = nil
            do {
                let created = try await DemoSession.start()
                guard !Task.isCancelled else { created.close(); return }
                session = created
                Diagnostics.event(.lifecycle, "demo.open", .ok)
            } catch {
                guard !Task.isCancelled else { return }
                Diagnostics.failure(.lifecycle, "demo.open", error)
                problem = error.localizedDescription
            }
        }
    }
}

private struct DemoWorkspace: View {
    let session: DemoSession
    @ObservedObject var model: DeviceModel
    @Environment(\.scenePhase) private var phase

    var body: some View {
        MainScreen(model: model)
            .environment(\.demoSession, session)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let issue = model.issue {
                    Text(issue).font(.footnote).padding(8).background(.regularMaterial)
                }
            }
            .task(id: phase) {
                guard phase == .active else { return }
                while !Task.isCancelled {
                    await session.synchronize()
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
            .task(id: model.profile?.cursor) {
                await model.prefetchReceivedAttachments()
            }
            .task(id: model.burnCleanupDeadlineMs) {
                if let deadline = model.burnCleanupDeadlineMs { await model.waitForBurnDeadline(deadline) }
            }
    }
}

private enum DemoSessionKey: EnvironmentKey {
    static let defaultValue: DemoSession? = nil
}

extension EnvironmentValues {
    var demoSession: DemoSession? {
        get { self[DemoSessionKey.self] }
        set { self[DemoSessionKey.self] = newValue }
    }
}

struct DemoInviteRegistration: View {
    let session: DemoSession
    let code: String
    @State private var nickname = ""
    @State private var registeredName: String?
    @State private var registering = false
    @State private var problem: String?

    var body: some View {
        if let registeredName {
            Text("「\(registeredName)」已用此邀请加入演示。回到通讯录搜索这个昵称，即可添加好友并对话。")
        } else {
            Text("体验邀请注册").font(.headline)
            TextField("新演示联系人的昵称", text: $nickname).textFieldStyle(.roundedBorder)
            Button("使用此邀请注册") {
                registering = true
                Task {
                    defer { registering = false }
                    do {
                        let user = try await session.redeemInvite(code, nickname: nickname)
                        registeredName = user.nickname ?? nickname
                    } catch { problem = error.localizedDescription }
                }
            }
            .disabled(registering || Nickname.normalize(nickname) == nil)
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        }
    }
}
