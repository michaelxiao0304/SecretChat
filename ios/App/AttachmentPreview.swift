// SPDX-License-Identifier: AGPL-3.0-only
import ImageIO
import QuickLook
import SwiftUI

@MainActor
func openChatMessage(model: DeviceModel, attachment: ChatAttachment?, id: UUID, sender: UUID, group: UUID?) async throws {
    let workspace = model.workspaceID
    if let attachment { try await model.prepareAttachment(attachment) }
    try Task.checkCancellation()
    guard workspace == model.workspaceID else { throw CancellationError() }
    await model.openBurnMessage(id: id, sender: sender, group: group)
    try Task.checkCancellation()
    guard workspace == model.workspaceID else { throw CancellationError() }
    if let attachment, model.profile?.readableAttachment(attachment, now: model.burnClock()) != true {
        throw AttachmentError.unavailable
    }
}

enum AttachmentMessageLocation {
    case direct(peer: UUID, id: UUID, outgoing: Bool)
    case group(id: UUID, sender: UUID, message: UUID)

    func policy(for attachment: ChatAttachment, in profile: Profile?, now: Int64) -> AttachmentPreviewPolicy? {
        guard let profile, profile.readableAttachment(attachment, now: now) else { return nil }
        switch self {
        case let .direct(peer, id, outgoing):
            guard let row = profile.messages.first(where: { $0.peer == peer && $0.id == id && $0.outgoing == outgoing }),
                  row.attachment == attachment, row.recallState == nil,
                  outgoing || profile.access(to: profile.contacts.first { $0.id == peer }) == .available else { return nil }
            return AttachmentPreviewPolicy(duration: row.burnDuration, deadline: row.burnDeadlineMs, outgoing: outgoing, now: now)
        case let .group(id, sender, message):
            guard let group = profile.groups?.first(where: { $0.id == id }),
                  let row = group.messages.first(where: { $0.id == message && $0.sender == sender }),
                  row.attachment == attachment else { return nil }
            let outgoing = sender == profile.account?.accountId
            if !outgoing {
                guard let peer = profile.groupPeer(id, accountID: sender), profile.groupAccess(to: peer) == .available else { return nil }
            }
            return AttachmentPreviewPolicy(duration: row.burnDuration, deadline: row.burnDeadlineMs, outgoing: outgoing, now: now)
        }
    }
}

struct AttachmentPreviewPolicy {
    let timed: Bool
    let deadline: Int64?

    init?(duration: BurnDuration?, deadline: Int64?, outgoing: Bool, now: Int64) {
        if let deadline, deadline <= now { return nil }
        if duration != nil && !outgoing && deadline == nil { return nil }
        self.timed = duration != nil || deadline != nil
        self.deadline = deadline
    }
}

struct MessageAttachmentButton: View {
    @ObservedObject var model: DeviceModel
    let attachment: ChatAttachment
    let location: AttachmentMessageLocation
    @Binding var presented: Bool
    @State private var thumbnail: CGImage?

    var body: some View {
        let policy = location.policy(for: attachment, in: model.profile, now: milliseconds())
        Button { presented = true } label: {
            HStack(spacing: 10) {
                if let thumbnail, policy != nil {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable().scaledToFill().frame(width: 64, height: 64).clipped()
                } else { Image(systemName: attachment.kind == .image ? "photo" : "doc").font(.title2) }
                VStack(alignment: .leading, spacing: 4) {
                    if policy != nil {
                        Text(attachment.name).lineLimit(2)
                        Text(AttachmentImport.sizeLabel(attachment.byteCount)).font(.caption).foregroundStyle(.secondary)
                    } else { Text("附件当前不可用") }
                }
            }
            .padding(12).background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .disabled(policy == nil)
        .accessibilityHint("查看附件")
        .onChange(of: policy != nil) { if policy == nil { thumbnail = nil; presented = false } }
        .sheet(isPresented: $presented) {
            AttachmentPreview(model: model, attachment: attachment, location: location, workspace: model.workspaceID,
                              thumbnailLoaded: { thumbnail = $0 }).protectedSurface()
        }
    }
}

private struct AttachmentPreview: View {
    @ObservedObject var model: DeviceModel
    let attachment: ChatAttachment
    let location: AttachmentMessageLocation
    @State var workspace: UUID
    let thumbnailLoaded: (CGImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var preview: LoadedAttachment?
    @State private var issue: String?
    @State private var attempt = 0

    private func policy(at date: Date) -> AttachmentPreviewPolicy? {
        guard workspace == model.workspaceID else { return nil }
        return location.policy(for: attachment, in: model.profile, now: milliseconds(date))
    }

    var body: some View {
        let deadline = policy(at: .now)?.deadline.map(BurnMessageDisplay.date(milliseconds:))
        TimelineView(.explicit([Date.distantPast] + [deadline].compactMap { $0 })) { context in
            if let current = policy(at: max(context.date, Date.now)) {
                NavigationStack {
                    Group {
                        if !current.timed || (phase == .active && !captured) { contents }
                    }
                    .navigationTitle(current.timed ? "阅后即焚附件" : attachment.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { dismiss() } }
                }
                .task(id: attempt) { await load(current) }
            } else {
                Color.clear.onAppear { clear(); dismiss() }
            }
        }
        .onDisappear { clear() }
    }

    @ViewBuilder private var contents: some View {
        if let preview {
            switch preview {
            case .image(let image):
                Image(decorative: image, scale: 1).resizable().scaledToFit().accessibilityLabel("图片预览")
            case .restricted(let document):
                ProtectedDocumentView(document: document)
            case .file(let file):
                OrdinaryFilePreview(file: file)
            }
        } else if let issue {
            ContentUnavailableView {
                Label("无法打开附件", systemImage: "doc")
            } description: { Text(issue) } actions: { Button("重试") { attempt += 1 } }
        } else { ProgressView("正在读取附件") }
    }

    private func load(_ current: AttachmentPreviewPolicy) async {
        guard preview == nil else { return }
        issue = nil
        do {
            let data = try await model.attachmentBytes(attachment)
            try Task.checkCancellation()
            guard policy(at: .now) != nil else { return }
            let loaded = try await LoadedAttachment.make(data: data, attachment: attachment, timed: current.timed)
            try Task.checkCancellation()
            guard policy(at: .now) != nil else { return }
            Diagnostics.event(.storage, "attachment.preview", .ok)
            preview = loaded
            if case .image = loaded, let icon = AttachmentImages.thumbnail(data, pixels: 160) { thumbnailLoaded(icon) }
        } catch {
            guard !Task.isCancelled, policy(at: .now) != nil else { return }
            Diagnostics.failure(.storage, "attachment.preview", error)
            issue = error.localizedDescription
        }
    }

    private func clear() {
        if case .file(let file) = preview { file.remove() }
        preview = nil
    }
}

private enum LoadedAttachment {
    case image(CGImage), restricted(ProtectedDocument), file(AttachmentPreviewFile)

    static func make(data: Data, attachment: ChatAttachment, timed: Bool) async throws -> Self {
        if attachment.kind == .image {
            guard let image = AttachmentImages.thumbnail(data, pixels: 2048) else { throw AttachmentImportIssue.unreadable }
            return .image(image)
        }
        if timed { return .restricted(ProtectedDocument(data: data)) }
        return .file(try AttachmentPreviewFile(name: attachment.name, bytes: data))
    }
}

enum AttachmentImages {
    static func thumbnail(_ data: Data, pixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
                                     kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }
}

// Each ordinary Quick Look item owns its temporary file. Timed attachments never enter this path.
final class AttachmentPreviewFile {
    private static let root: URL = {
        let root = FileManager.default.temporaryDirectory.appending(path: "SecretChatDocumentPreviews", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: root)
        return root
    }()
    static func cleanAbandonedPreviewsOnLaunch() { _ = root }
    let url: URL
    private let directory: URL

    init(name: String, bytes: Data) throws {
        directory = Self.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        url = directory.appending(component: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: FileProtectionType.complete])
        do { try bytes.write(to: url, options: [.atomic, .completeFileProtection]) }
        catch { remove(); throw error }
    }

    deinit { remove() }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private struct OrdinaryFilePreview: View {
    let file: AttachmentPreviewFile
    @State private var exporting = false
    var body: some View {
        Group {
            if QLPreviewController.canPreview(file.url as NSURL) { QuickLookDocument(url: file.url) }
            else { ContentUnavailableView("此格式可保存到文件", systemImage: "doc") }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("存储到文件", systemImage: "square.and.arrow.down") { exporting = true }
            }
        }
        .sheet(isPresented: $exporting) {
            AttachmentDocumentPicker(mode: .export(file.url)) { _ in exporting = false }
        }
    }
}

private struct QuickLookDocument: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
