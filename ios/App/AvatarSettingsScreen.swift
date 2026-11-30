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

struct AvatarSettingsScreen: View {
    @ObservedObject var model: DeviceModel
    @State private var selection: PhotosPickerItem?
    @State private var updating = false
    @State private var issue: String?

    var body: some View {
        Form {
            if let own = model.profile?.account {
                Section {
                    AvatarView(model: model, id: own.accountId, nickname: own.nickname, version: own.avatarVersion, size: 100)
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                    PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .current) {
                        Label("从相册选择", systemImage: "photo")
                    }
                    if own.avatarVersion != nil {
                        Button("移除头像", role: .destructive) { Task { await changeAvatar { nil } } }
                    }
                } footer: { Text("头像会显示给你的好友。") }
            }
            if updating { ProgressView("正在更新头像") }
            if let issue { Text(issue).foregroundStyle(.red) }
        }
        .disabled(updating)
        .navigationTitle("我的头像")
        .task {
            await model.perform {
                do { try await model.reloadOwnNickname() }
                catch { issue = error.localizedDescription }
            }
        }
        .onChange(of: selection) { _, selected in
            guard let selected else { return }
            Task {
                await changeAvatar {
                    guard let avatar = try await selected.loadTransferable(type: SelectedAvatar.self) else { throw Avatar.invalid }
                    return avatar.jpeg
                }
                selection = nil
            }
        }
    }

    private func changeAvatar(_ image: () async throws -> Data?) async {
        guard !updating else { return }
        updating = true
        issue = nil
        defer { updating = false }
        do {
            let bytes = try await image()
            await model.perform {
                do { try await model.updateAvatar(bytes) }
                catch { issue = error.localizedDescription }
            }
        } catch {
            Diagnostics.failure(.account, "avatar.import", error)
            issue = Avatar.invalid.localizedDescription
        }
    }
}
