// SPDX-License-Identifier: AGPL-3.0-only
import ImageIO
import SwiftUI

struct AvatarEditTarget: Identifiable {
    let workspaceID: UUID
    let accountID: UUID
    var id: UUID { workspaceID }

    @MainActor
    func isCurrent(in model: DeviceModel) -> Bool {
        workspaceID == model.workspaceID && accountID == model.profile?.account?.accountId
    }

    @MainActor
    func save(_ bytes: Data?, using model: DeviceModel) async throws {
        var result: Result<Void, Error> = .failure(CancellationError())
        await model.perform {
            guard isCurrent(in: model) else { return }
            do {
                try await model.updateAvatar(bytes)
                result = .success(())
            } catch { result = .failure(error) }
        }
        try result.get()
    }
}

struct ProfileAvatarEditor: View {
    @ObservedObject var model: DeviceModel
    let account: Account

    let edit: (AvatarEditTarget) -> Void

    @State private var removing = false
    @State private var issue: String?

    private var target: AvatarEditTarget {
        AvatarEditTarget(workspaceID: model.workspaceID, accountID: account.accountId)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Menu {
                    Button("编辑头像", systemImage: "photo") {
                        issue = nil
                        edit(target)
                    }
                    if account.avatarVersion != nil {
                        Button("移除头像", systemImage: "trash", role: .destructive) {
                            let selected = target
                            Task { await remove(using: selected) }
                        }
                    }
                } label: {
                    AvatarView(model: model, id: account.accountId, nickname: account.nickname,
                               version: account.avatarVersion, size: 60)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .buttonStyle(.borderless)
                .accessibilityLabel("我的头像")
                .accessibilityHint("显示头像编辑选项")
                .disabled(removing)
                Text(account.nickname ?? "未设置昵称").font(.title3.bold())
            }
            if removing { ProgressView("正在移除头像").font(.footnote) }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(.vertical, 6)
        .task {
            await model.perform {
                do { try await model.reloadOwnNickname() }
                catch { Diagnostics.failure(.account, "profile.refresh", error) }
            }
        }
    }

    @MainActor
    private func remove(using target: AvatarEditTarget) async {
        guard !removing else { return }
        removing = true
        issue = nil
        defer { removing = false }
        do { try await target.save(nil, using: model) }
        catch is CancellationError { return }
        catch { issue = error.localizedDescription }
    }
}

struct AvatarImportScreen: View {
    let model: DeviceModel
    let route: AvatarPhotoFlow.Sheet
    let provider: NSItemProvider
    let chooseAgain: () -> Void
    let close: () -> Void

    @State private var image: CGImage?
    @State private var importIssue = false
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            if let image {
                AvatarCropScreen(image: image, chooseAgain: chooseAgain, cancel: cancel) { crop in
                    try await Diagnostics.$traceID.withValue(route.trace) {
                        try await Diagnostics.span(.account, "avatar.crop.save") {
                            try await route.target.save(Avatar.jpeg(image, crop: crop), using: model)
                        }
                    }
                    close()
                }
                .onAppear { route.log("avatar.crop.appear", .ok) }
            } else {
                VStack(spacing: 16) {
                    if importIssue {
                        Text(Avatar.invalid.localizedDescription)
                        Button("重试读取") { attempt += 1 }
                        Button("重新选择照片", action: chooseAgain)
                    } else { ProgressView("正在读取照片") }
                }
                .navigationTitle("裁剪头像")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancel) } }
            }
        }
        .task(id: attempt) {
            guard route.target.isCurrent(in: model) else { close(); return }
            importIssue = false
            do {
                let loaded = try await Diagnostics.$traceID.withValue(route.trace) {
                    try await Diagnostics.span(.account, "avatar.import") { try await AvatarPhotoImport.load(provider) }
                }
                guard !Task.isCancelled, route.target.isCurrent(in: model) else { return }
                image = loaded
            } catch {
                guard !Task.isCancelled, route.target.isCurrent(in: model) else { return }
                importIssue = true
            }
        }
    }

    private func cancel() {
        route.log("avatar.edit.cancelled", .skip)
        close()
    }
}

enum AvatarPhotoImport {
    static func load(_ provider: NSItemProvider) async throws -> CGImage {
        try await SystemImagePicker.readFile(from: provider) { url in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw Avatar.invalid }
            return try Avatar.orientedPreview(source)
        }
    }
}
