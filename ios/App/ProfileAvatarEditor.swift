// SPDX-License-Identifier: AGPL-3.0-only
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct SelectedAvatar: Transferable {
    let image: CGImage

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            guard let source = CGImageSourceCreateWithURL(file.file as CFURL, nil) else { throw Avatar.invalid }
            return SelectedAvatar(image: try Avatar.orientedPreview(source))
        }
    }
}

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

    @State private var editing: AvatarEditTarget?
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
                        editing = target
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
        .sheet(item: $editing) { target in
            AvatarPhotoPicker(model: model, target: target).protectedSurface()
        }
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

private struct AvatarPhotoPicker: View {
    @ObservedObject var model: DeviceModel
    let target: AvatarEditTarget
    @Environment(\.dismiss) private var dismiss
    @State private var selection: PhotosPickerItem?
    @State private var photo: SelectedAvatar?
    @State private var importIssue: String?

    var body: some View {
        NavigationStack {
            if let photo {
                AvatarCropScreen(image: photo.image, chooseAgain: {
                    selection = nil
                    self.photo = nil
                }) { crop in
                    try await target.save(Avatar.jpeg(photo.image, crop: crop), using: model)
                }
            } else {
                VStack {
                    if let importIssue { Text(importIssue).foregroundStyle(.red).font(.footnote) }
                    if selection != nil { ProgressView("正在读取照片") }
                    PhotosPicker("选择照片", selection: $selection, matching: .images, preferredItemEncoding: .current)
                        .photosPickerStyle(.inline)
                }
                .navigationTitle("选择照片")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                }
            }
        }
        .task(id: selection) {
            guard let item = selection else { return }
            importIssue = nil
            do {
                guard let loaded = try await item.loadTransferable(type: SelectedAvatar.self) else { throw Avatar.invalid }
                guard !Task.isCancelled, target.isCurrent(in: model) else { return }
                photo = loaded
            } catch {
                guard !Task.isCancelled, target.isCurrent(in: model) else { return }
                Diagnostics.failure(.account, "avatar.import", error)
                importIssue = Avatar.invalid.localizedDescription
                selection = nil
            }
        }
    }
}
