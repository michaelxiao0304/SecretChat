// SPDX-License-Identifier: AGPL-3.0-only
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum ChatImageLayout {
    static func isVisible(_ size: CGSize, in viewport: CGRect?) -> Bool {
        guard let viewport, !viewport.isEmpty, !viewport.isNull else { return true }
        return viewport.intersects(CGRect(origin: .zero, size: size))
    }

    static func bubbleSize(for dimensions: ImagePreviewDimensions?) -> CGSize {
        guard let dimensions else { return CGSize(width: 148, height: 108) }
        let width = CGFloat(dimensions.width), height = CGFloat(dimensions.height)
        let scale = min(212 / width, 240 / height)
        return CGSize(width: max(44, width * scale), height: max(44, height * scale))
    }
}

struct InlineChatImageContent: View {
    let dimensions: ImagePreviewDimensions?
    let image: CGImage?
    let failed: Bool

    var body: some View {
        let size = ChatImageLayout.bubbleSize(for: dimensions)
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if failed {
                ViewThatFits {
                    Label("点按重新载入图片", systemImage: "arrow.clockwise")
                    Image(systemName: "arrow.clockwise")
                }
            } else {
                ViewThatFits {
                    ProgressView("正在读取图片")
                    ProgressView()
                }
            }
        }
        .font(.footnote)
        .frame(width: size.width, height: size.height)
    }
}

struct InlineChatImage: View {
    @ObservedObject var model: DeviceModel
    let attachment: ChatAttachment
    let location: AttachmentMessageLocation
    let revision: Int
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var captured
    @State private var visible = true
    @State private var image: CGImage?
    @State private var failed = false

    private struct Load: Equatable { let workspace: UUID; let revision: Int }

    var body: some View {
        let eligible = visible && phase == .active && !captured
        let load = eligible ? Load(workspace: model.workspaceID, revision: revision) : nil
        InlineChatImageContent(dimensions: attachment.previewDimensions, image: eligible ? image : nil, failed: failed)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 15))
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(failed ? "图片未载入，点按重试" : "图片")
            .onGeometryChange(for: Bool.self) { geometry in
                ChatImageLayout.isVisible(geometry.size, in: geometry.bounds(of: .scrollView))
            } action: { visible = $0 }
            .task(id: load) {
                guard let load else { image = nil; failed = false; return }
                guard image == nil else { return }
                failed = false
                do {
                    let bytes = try await model.attachmentBytes(attachment)
                    try Task.checkCancellation()
                    let thumbnail = try await AttachmentImages.chatThumbnail(bytes)
                    try Task.checkCancellation()
                    guard readable(in: load.workspace) else { return }
                    image = thumbnail
                    Diagnostics.event(.storage, "photo.bubble.render", .ok)
                } catch {
                    guard !Task.isCancelled, readable(in: load.workspace) else { return }
                    Diagnostics.failure(.storage, "photo.bubble.render", error)
                    failed = true
                }
            }
    }

    private func readable(in workspace: UUID) -> Bool {
        workspace == model.workspaceID && location.policy(for: attachment, in: model.profile, now: model.burnClock()) != nil
    }
}

private extension AttachmentImages {
    static func chatThumbnail(_ bytes: Data) async throws -> CGImage {
        guard let image = thumbnail(bytes, pixels: 720) else { throw AttachmentImportIssue.unreadable }
        return image
    }
}

struct ChatImageDetail: View {
    @ObservedObject var model: DeviceModel
    let attachment: ChatAttachment
    let preview: CGImage
    let canOfferOriginal: Bool
    let canReadOriginal: () -> Bool
    @State private var request = 0
    @State private var loading = false
    @State private var file: AttachmentPreviewFile?
    @State private var issue: String?

    var body: some View {
        if let file, canOfferOriginal {
            VStack {
                OrdinaryFilePreview(file: file, saveLabel: "存储到文件")
                SaveOriginalToPhotos(file: file, allowed: canReadOriginal)
            }
        } else {
            VStack(spacing: 12) {
                ZoomableChatImage(image: preview).frame(maxWidth: .infinity, maxHeight: .infinity)
                if canOfferOriginal, let original = attachment.original {
                    if loading {
                        ProgressView("正在下载原图")
                        Button("取消下载") { request = 0; loading = false }
                    } else {
                        if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
                        Button {
                            issue = nil
                            loading = true
                            request += 1
                        } label: {
                            Label((issue == nil ? "查看原图" : "重新下载原图") + " · " + AttachmentImport.sizeLabel(original.byteCount),
                                  systemImage: "arrow.down.circle")
                        }
                    }
                }
            }
            .padding(.bottom)
            .task(id: request) {
                guard request != 0, canOfferOriginal, canReadOriginal(), let original = attachment.original else { return }
                let workspace = model.workspaceID
                do {
                    let bytes = try await Diagnostics.span(.storage, "photo.original.view") {
                        try await model.originalImageBytes(attachment)
                    }
                    try Task.checkCancellation()
                    guard model.workspaceID == workspace, canReadOriginal() else { return }
                    let ready = try await AttachmentPreviewFile.originalImage(name: original.name, bytes: bytes)
                    try Task.checkCancellation()
                    guard model.workspaceID == workspace, canReadOriginal() else { return }
                    file = ready
                    loading = false
                } catch {
                    guard !Task.isCancelled, model.workspaceID == workspace, canReadOriginal() else { return }
                    Diagnostics.failure(.storage, "photo.original.preview", error)
                    loading = false
                    issue = error.localizedDescription
                }
            }
        }
    }
}

extension AttachmentPreviewFile {
    static func originalImage(name: String, bytes: Data) async throws -> AttachmentPreviewFile {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let typeID = CGImageSourceGetType(source), UTType(typeID as String)?.conforms(to: .image) == true,
              CGImageSourceGetCount(source) > 0 else { throw AttachmentImportIssue.unreadable }
        return try AttachmentPreviewFile(name: name, bytes: bytes)
    }
}

private struct SaveOriginalToPhotos: View {
    let file: AttachmentPreviewFile
    let allowed: () -> Bool
    @State private var saving = false
    @State private var saved = false
    @State private var issue: String?

    var body: some View {
        VStack(spacing: 6) {
            if let issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
            Button {
                issue = nil
                saving = true
            } label: {
                Label(saved ? "已保存到相册" : saving ? "正在保存" : "保存原图到相册",
                      systemImage: saved ? "checkmark" : "square.and.arrow.down")
            }.disabled(saving || saved)
        }
        .padding(.bottom)
        .task(id: saving) {
            guard saving else { return }
            defer { saving = false }
            do {
                try await Diagnostics.span(.storage, "photo.original.album") {
                    try await OriginalPhotoLibrary.system.save(file.url, allowed: allowed)
                }
                if !Task.isCancelled && allowed() { saved = true }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled, allowed() else { return }
                issue = (error as? OriginalPhotoLibrary.SaveError)?.localizedDescription ?? "原图未能保存到相册，请重试。"
            }
        }
    }
}

private struct ZoomableChatImage: UIViewRepresentable {
    let image: CGImage

    func makeUIView(context: Context) -> ImageScrollView {
        ImageScrollView(image: image)
    }
    func updateUIView(_ view: ImageScrollView, context: Context) {}

    final class ImageScrollView: UIScrollView, UIScrollViewDelegate {
        private let photo: UIImageView
        private var previousSize = CGSize.zero

        init(image: CGImage) {
            photo = UIImageView(image: UIImage(cgImage: image))
            super.init(frame: .zero)
            addSubview(photo)
            contentSize = photo.bounds.size
            delegate = self
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            isAccessibilityElement = true
            accessibilityTraits = .image
            accessibilityLabel = "图片预览"
        }

        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0, let size = photo.image?.size else { return }
            if previousSize != bounds.size {
                previousSize = bounds.size
                let fit = min(bounds.width / size.width, bounds.height / size.height)
                minimumZoomScale = fit
                maximumZoomScale = max(1, minimumZoomScale * 5)
                setZoomScale(minimumZoomScale, animated: false)
            }
            photo.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                   y: max(bounds.height, contentSize.height) / 2)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
    }
}
