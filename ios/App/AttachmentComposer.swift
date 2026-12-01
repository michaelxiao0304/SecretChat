// SPDX-License-Identifier: AGPL-3.0-only
import UniformTypeIdentifiers
import SwiftUI

private struct AttachmentSelection: Identifiable {
    enum Source { case photos([NSItemProvider]), file(URL) }

    let id: UUID
    let workspace: UUID
    let source: Source
    let duration: BurnDuration?

    func load() async throws -> [AttachmentDraft] {
        try await Diagnostics.$traceID.withValue(id) {
            try await Diagnostics.span(.storage, "attachment.import") {
                switch source {
                case .photos(let items): return try await AttachmentImport.images(from: items)
                case .file(let url): return [try await AttachmentImport.file(from: url)]
                }
            }
        }
    }
}

struct AttachmentComposerButton: View {
    @ObservedObject var model: DeviceModel
    let destination: ChatDestination
    let duration: BurnDuration?
    let committed: () -> Void
    private struct PickerRequest: Identifiable {
        let id = UUID()
        let workspace: UUID
        let kind: AttachmentKind
        let duration: BurnDuration?
    }
    @State private var picker: PickerRequest?
    @State private var pending: AttachmentSelection?
    @State private var selection: AttachmentSelection?

    var body: some View {
        Menu {
            Button("选择图片", systemImage: "photo.on.rectangle") { begin(.image) }
            Button("选择文件", systemImage: "doc") { begin(.file) }
        } label: {
            Image(systemName: "plus.circle").font(.title2).frame(width: 44, height: 44)
        }
        .accessibilityLabel("添加附件")
        .sheet(item: $picker, onDismiss: {
            if let pending, pending.workspace == model.workspaceID { selection = pending }
            pending = nil
        }) { request in
            switch request.kind {
            case .image:
                SystemImagePicker(maxSelectionCount: AttachmentDraft.maxCount) { providers in
                    finish(request, source: providers.isEmpty ? nil : .photos(providers))
                }
                .ignoresSafeArea().protectedSurface()
            case .file:
                AttachmentDocumentPicker(mode: .open) { url in finish(request, source: url.map(AttachmentSelection.Source.file)) }
                    .ignoresSafeArea().protectedSurface()
            }
        }
        .sheet(item: $selection) { selection in
            AttachmentReview(model: model, destination: destination, selection: selection, committed: committed)
                .protectedSurface()
        }
    }

    private func begin(_ kind: AttachmentKind) {
        guard picker == nil, selection == nil else { return }
        let request = PickerRequest(workspace: model.workspaceID, kind: kind, duration: duration)
        Diagnostics.$traceID.withValue(request.id) { Diagnostics.event(.lifecycle, "attachment.picker", .begin) }
        picker = request
    }

    private func finish(_ current: PickerRequest, source: AttachmentSelection.Source?) {
        guard picker?.id == current.id else { return }
        if let source, model.workspaceID == current.workspace {
            pending = AttachmentSelection(id: current.id, workspace: current.workspace, source: source, duration: current.duration)
        }
        Diagnostics.$traceID.withValue(current.id) { Diagnostics.event(.lifecycle, "attachment.picker", pending == nil ? .skip : .ok) }
        picker = nil
    }
}

struct AttachmentDocumentPicker: UIViewControllerRepresentable {
    enum Mode { case open, export(URL) }
    let mode: Mode
    let finish: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller: UIDocumentPickerViewController
        switch mode {
        case .open: controller = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        case .export(let url): controller = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        }
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: (URL?) -> Void
        init(_ finish: @escaping (URL?) -> Void) { self.finish = finish }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(urls.first) }
    }
}

private struct AttachmentReview: View {
    @ObservedObject var model: DeviceModel
    let destination: ChatDestination
    let selection: AttachmentSelection
    let committed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [AttachmentDraft] = []
    @State private var issue: String?
    @State private var sending = false
    @State private var canPreview = true
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(drafts.indices, id: \.self) { index in
                        let draft = drafts[index]
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(draft.name)
                                Text(AttachmentImport.sizeLabel(draft.bytes.count)).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            if draft.kind == .image, let image = AttachmentImages.thumbnail(draft.bytes, pixels: 96) {
                                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 48, height: 48)
                            } else { Image(systemName: "doc") }
                        }
                    }
                    if drafts.isEmpty && issue == nil { ProgressView("正在读取附件") }
                } footer: {
                    Text(selection.duration.map { "本批每个附件均使用阅后即焚 · " + $0.label } ?? "本批将作为普通附件发送。")
                }
                if selection.duration != nil, case .file = selection.source {
                    if canPreview {
                        Text("阅后即焚文件仅在应用内查看，支持图片、PDF 和纯文本。").font(.footnote)
                    } else {
                        Label("此文件无法在阅后即焚模式中打开。请取消，将本条时长设为关闭后，再选择文件。", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    }
                }
                if let issue {
                    Text(issue).foregroundStyle(.red)
                    if drafts.isEmpty { Button("重新读取") { self.issue = nil; attempt += 1 } }
                }
            }
            .navigationTitle("确认发送附件").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(sending) }
                ToolbarItem(placement: .confirmationAction) {
                    if sending { ProgressView("正在发送") }
                    else { Button("发送") { confirm() }.disabled(drafts.isEmpty || !canPreview || model.busy) }
                }
            }
        }
        .interactiveDismissDisabled(sending)
        .task(id: attempt) {
            do {
                let loaded = try await selection.load()
                guard let first = loaded.first else { throw AttachmentError.batch }
                let supported = await ProtectedDocument.canSend(first, duration: selection.duration)
                guard !Task.isCancelled, selection.workspace == model.workspaceID else { return }
                canPreview = supported
                drafts = loaded
            } catch {
                guard !Task.isCancelled, selection.workspace == model.workspaceID else { return }
                issue = error.localizedDescription
            }
        }
    }

    private func confirm() {
        guard !sending, !drafts.isEmpty, canPreview, model.workspaceID == selection.workspace else { return }
        sending = true
        issue = nil
        Task {
            var didCommit = false
            await model.perform {
                guard model.workspaceID == selection.workspace else { return }
                do {
                    try await Diagnostics.$traceID.withValue(selection.id) {
                        try await Diagnostics.span(.mailbox, "attachment.send") {
                            try await model.sendAttachments(drafts, to: destination, burnDuration: selection.duration)
                        }
                    }
                    didCommit = true
                    committed()
                    dismiss()
                } catch { issue = error.localizedDescription }
            }
            if !didCommit { sending = false }
        }
    }
}
