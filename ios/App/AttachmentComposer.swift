// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

struct AttachmentComposerButton: View {
    @ObservedObject var flow: ComposerAttachmentFlow
    @ObservedObject var model: DeviceModel
    let destination: ChatDestination
    let duration: BurnDuration?
    let committed: () -> Void

    var body: some View {
        Menu {
            if duration == nil {
                Button("发送图片（含原图）", systemImage: "photo.on.rectangle") { begin(.photos(originals: true)) }
            }
            Button(duration == nil ? "只发压缩图" : "发送图片", systemImage: "photo") { begin(.photos(originals: false)) }
            Button("选择文件", systemImage: "doc") { begin(.file) }
        } label: {
            Image(systemName: "plus.circle").font(.title2).frame(width: 44, height: 44)
        }
        .accessibilityLabel("添加附件")
        .disabled(flow.phase != .idle)
        .sheet(item: $flow.picker) { request in
            switch request.choice {
            case .photos:
                SystemImagePicker(maxSelectionCount: AttachmentDraft.maxCount) { providers in
                    guard !providers.isEmpty else { cancel(request); return }
                    flow.selected(request, model: model, load: { originals in
                        try await AttachmentImport.images(from: providers, includeOriginals: originals)
                    }, committed: committed)
                }
                .ignoresSafeArea().protectedSurface()
            case .file:
                AttachmentDocumentPicker(open: { result in
                    switch result {
                    case .success(let file?):
                        flow.selected(request, model: model, load: { _ in [try await file.read()] }, committed: committed)
                    case .success(nil): cancel(request)
                    case .failure(let error): flow.pickerFailed(request, error: error)
                    }
                })
                .ignoresSafeArea().protectedSurface()
            }
        }
    }

    private func begin(_ choice: ComposerAttachmentFlow.Choice) {
        flow.begin(choice, to: destination, duration: duration, model: model)
    }

    private func cancel(_ request: ComposerAttachmentFlow.Request) {
        flow.selected(request, model: model, load: nil, committed: committed)
    }
}

struct AttachmentComposerStatus: View {
    @ObservedObject var flow: ComposerAttachmentFlow
    let model: DeviceModel
    let committed: () -> Void

    @ViewBuilder var body: some View {
        switch flow.phase {
        case .idle:
            EmptyView()
        case .reading, .sending:
            HStack {
                ProgressView()
                Text(progressLabel)
            }
            .font(.footnote)
        case .fileReady:
            if let file = flow.file {
                VStack(alignment: .leading, spacing: 3) {
                    Label(file.name, systemImage: "doc").lineLimit(2)
                    Text(AttachmentImport.sizeLabel(file.bytes.count)).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("取消") { flow.reset() }
                        Button("发送文件") { flow.sendPrepared(model: model, committed: committed) }
                            .buttonStyle(.borderedProminent)
                    }
                }.font(.subheadline)
            }
        case .failed(let message, let recovery):
            VStack(alignment: .leading, spacing: 4) {
                Label(message, systemImage: "exclamationmark.circle").font(.footnote)
                HStack {
                    Button("取消") { flow.reset() }
                    switch recovery {
                    case .compressed: Button("仅发送压缩图") { flow.sendCompressed(model: model, committed: committed) }
                    case .resend: Button("重试发送") { flow.sendPrepared(model: model, committed: committed) }
                    case .reselect: Button("重新选择") {
                        guard let request = flow.request else { return }
                        flow.reset()
                        flow.begin(request.choice, to: request.destination, duration: request.duration, model: model)
                    }
                    }
                }.buttonStyle(.bordered)
            }
        }
    }

    private var progressLabel: String {
        let file = flow.request?.choice == .file
        if flow.phase == .reading { return file ? "正在读取文件…" : "正在读取图片…" }
        return file ? "正在提交文件…" : "正在提交图片…"
    }
}

struct AttachmentUploadStatus: View {
    @ObservedObject var model: DeviceModel
    let attachment: ChatAttachment

    var body: some View {
        if let uploads = model.profile?.attachmentUploads {
            let pending = uploads.filter { $0.id == attachment.id || $0.id == attachment.original?.id }
            if !pending.isEmpty {
                HStack {
                    Text(pending.compactMap(\.lastFailure).first?.message ?? "附件待上传")
                    Button("重试上传") { Task { await model.refresh() } }
                        .disabled(model.busy)
                }.font(.caption)
            }
        }
    }
}
