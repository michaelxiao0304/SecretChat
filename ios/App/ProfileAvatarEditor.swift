// SPDX-License-Identifier: AGPL-3.0-only
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct SelectedAvatar: Transferable {
    let jpeg: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            guard let source = CGImageSourceCreateWithURL(file.file as CFURL, nil) else { throw Avatar.invalid }
            return SelectedAvatar(jpeg: try Avatar.prepare(source))
        }
    }
}

struct ProfileAvatarEditor: View {
    @ObservedObject var model: DeviceModel
    let account: Account

    @State private var picking = false
    @State private var selection: PhotosPickerItem?
    @State private var updating = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Menu {
                    Button("编辑头像", systemImage: "photo") {
                        issue = nil
                        picking = true
                    }
                    if account.avatarVersion != nil {
                        Button("移除头像", systemImage: "trash", role: .destructive) {
                            Task { await changeAvatar { nil } }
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
                .disabled(updating)
                Text(account.nickname ?? "未设置昵称").font(.title3.bold())
            }
            if updating { ProgressView("正在更新头像").font(.footnote) }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(.vertical, 6)
        .photosPicker(isPresented: $picking, selection: $selection, matching: .images, preferredItemEncoding: .current)
        .task(id: selection) {
            guard let selection else { return }
            defer { self.selection = nil }
            await changeAvatar {
                guard let avatar = try await selection.loadTransferable(type: SelectedAvatar.self) else { throw Avatar.invalid }
                return avatar.jpeg
            }
        }
        .task {
            await model.perform {
                do { try await model.reloadOwnNickname() }
                catch { Diagnostics.failure(.account, "profile.refresh", error) }
            }
        }
    }

    @MainActor
    private func changeAvatar(_ image: () async throws -> Data?) async {
        guard !updating else { return }
        let workspace = model.workspaceID
        updating = true
        issue = nil
        defer { updating = false }
        do {
            let bytes = try await image()
            guard !Task.isCancelled, workspace == model.workspaceID else { return }
            await model.perform {
                do { try await model.updateAvatar(bytes) }
                catch { issue = error.localizedDescription }
            }
        } catch {
            guard !Task.isCancelled else { return }
            Diagnostics.failure(.account, "avatar.import", error)
            issue = Avatar.invalid.localizedDescription
        }
    }
}
