// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UserNotifications

@main
struct SecretChatApp: App {
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var push
    @StateObject private var model = DeviceModel()
    @Environment(\.scenePhase) private var phase
    @State private var clockRevision = 0

    private struct AttachmentInbox: Equatable {
        let workspace: UUID
        let cursor: Int64
    }

    private var attachmentInbox: AttachmentInbox? {
        guard phase == .active, let state = model.profile, state.account != nil else { return nil }
        return AttachmentInbox(workspace: model.workspaceID, cursor: state.cursor)
    }

    private var pendingTransfers: UUID? {
        guard phase == .active, let state = model.profile else { return nil }
        return state.attachmentUploads?.isEmpty == false || state.needsHistoryDelivery(now: model.burnClock()) ? model.workspaceID : nil
    }

    private struct BurnAlarm: Equatable {
        let deadline: Int64
        let revision: Int
    }

    private var burnAlarm: BurnAlarm? {
        guard phase == .active, let deadline = model.burnCleanupDeadlineMs else { return nil }
        return BurnAlarm(deadline: deadline, revision: clockRevision)
    }

    var body: some Scene {
        WindowGroup {
            RootScreen(model: model)
                .id(model.workspaceID)
                .protectedSurface()
                .task {
                    AttachmentPreviewFile.cleanAbandonedPreviewsOnLaunch()
                    model.open()
                }
                .onChange(of: phase) {
                    switch phase {
                    case .active:
                        model.purgeExpiredMessages(checkAllServices: true)
                        Diagnostics.event(.lifecycle, "scene.foreground", .ok)
                    case .background: Diagnostics.event(.lifecycle, "scene.background", .ok)
                    default: break
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    model.purgeExpiredMessages(checkAllServices: true)
                    clockRevision &+= 1
                }
                .task(id: attachmentInbox) {
                    if attachmentInbox != nil { await model.prefetchReceivedAttachments() }
                }
                .task(id: pendingTransfers) {
                    guard let workspace = pendingTransfers else { return }
                    var interval = 10
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                        guard workspace == pendingTransfers else { return }
                        await model.refresh()
                        interval = min(60, interval * 2)
                    }
                }
                .task(id: phase == .active ? model.profile?.nextHistoryRenewal : nil) {
                    guard phase == .active, let deadline = model.profile?.nextHistoryRenewal else { return }
                    let interval = deadline - model.burnClock()
                    if interval > 0 {
                        do { try await Task.sleep(for: .milliseconds(interval)) } catch { return }
                    }
                    await model.refresh()
                }
                .task(id: burnAlarm) {
                    if let burnAlarm { await model.waitForBurnDeadline(burnAlarm.deadline) }
                }
                .task(id: phase == .active && model.profile?.account != nil ? model.workspaceID : nil) {
                    guard phase == .active, model.profile?.account != nil else { return }
                    if await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized {
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                    await model.listen()
                }
                .onReceive(push.$token.compactMap { $0 }) { value in Task { await model.tokenChanged(value) } }
        }
    }
}

private struct RootScreen: View {
    @ObservedObject var model: DeviceModel

    var body: some View {
        Group {
            switch AppStart(profile: model.profile) {
            case .tabs:
                MainScreen(model: model)
                    .onAppear { Diagnostics.event(.lifecycle, "tabs.appear", .ok) }
            case .registration:
                RegistrationScreen(model: model)
                    .onAppear { Diagnostics.event(.lifecycle, "registration.appear", .ok) }
            case .loading:
                if model.issue != nil {
                    ContentUnavailableView {
                        Label("无法打开本机数据", systemImage: "lock")
                    } actions: {
                        Button("重试") { model.open() }
                        DemoEntryButton()
                    }
                } else { ProgressView() }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let issue = model.issue {
                Text(issue).font(.footnote).frame(maxWidth: .infinity).padding(8).background(.regularMaterial)
            }
        }
        .tint(InvitationStyle.ink)
        .privacySensitive()
    }
}

private struct PrivateSurface: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured

    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active || captured { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
    }
}

extension View {
    func protectedSurface() -> some View { modifier(PrivateSurface()) }
}
