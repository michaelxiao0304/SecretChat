// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

// Rendering stays in memory. A timed document never becomes a Quick Look URL or a share item.
enum ProtectedDocument {
    case image(CGImage), pdf(CGPDFDocument), text([String]), unsupported

    init(data: Data) {
        if data.starts(with: Data("%PDF-".utf8)) {
            guard let provider = CGDataProvider(data: data as CFData),
                  let pdf = CGPDFDocument(provider), pdf.isUnlocked, pdf.numberOfPages > 0 else {
                self = .unsupported
                return
            }
            self = .pdf(pdf)
        } else if let image = AttachmentImages.thumbnail(data, pixels: 2048) {
            self = .image(image)
        } else if let text = String(data: data, encoding: .utf8),
                  !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) {
            var pages: [String] = []
            var start = text.startIndex
            while start < text.endIndex {
                let end = text.index(start, offsetBy: 4096, limitedBy: text.endIndex) ?? text.endIndex
                pages.append(String(text[start..<end]))
                start = end
            }
            self = .text(pages.isEmpty ? [""] : pages)
        } else { self = .unsupported }
    }

    static func canSend(_ draft: AttachmentDraft, duration: BurnDuration?) async -> Bool {
        guard duration != nil, draft.kind == .file else { return true }
        if case .unsupported = Self(data: draft.bytes) { return false }
        return true
    }

    var pageCount: Int {
        switch self {
        case .pdf(let pdf): return pdf.numberOfPages
        case .text(let pages): return pages.count
        case .image, .unsupported: return 1
        }
    }

    static func render(_ pdf: CGPDFDocument, page index: Int) async -> CGImage? {
        guard let page = pdf.page(at: index) else { return nil }
        let bounds = page.getBoxRect(.cropBox)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return nil }
        let longest = max(bounds.width, bounds.height)
        let rotated = page.rotationAngle % 180 != 0
        let width = max(1, Int(((rotated ? bounds.height : bounds.width) / longest * 1600).rounded()))
        let height = max(1, Int(((rotated ? bounds.width : bounds.height) / longest * 1600).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(target)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }
}

struct ProtectedDocumentView: View {
    let document: ProtectedDocument
    @State private var page = 0
    @State private var rendered: CGImage?

    var body: some View {
        VStack {
            switch document {
            case .image(let image):
                Image(decorative: image, scale: 1).resizable().scaledToFit().accessibilityLabel("图片预览")
            case .pdf(let pdf):
                Group {
                    if let rendered {
                        Image(decorative: rendered, scale: 1).resizable().scaledToFit().accessibilityLabel("PDF 页面")
                    } else { ProgressView() }
                }.task(id: page) {
                    let image = await ProtectedDocument.render(pdf, page: page + 1)
                    if !Task.isCancelled { rendered = image }
                }
            case .text(let pages):
                ScrollView { Text(verbatim: pages[page]).frame(maxWidth: .infinity, alignment: .leading).padding() }.id(page)
            case .unsupported:
                ContentUnavailableView("此格式无法在阅后即焚模式中预览", systemImage: "doc")
            }
            if document.pageCount > 1 {
                HStack {
                    Button("上一页") { rendered = nil; page -= 1 }.disabled(page == 0)
                    Spacer()
                    Text("第 \(page + 1) / \(document.pageCount) 页").monospacedDigit()
                    Spacer()
                    Button("下一页") { rendered = nil; page += 1 }.disabled(page + 1 >= document.pageCount)
                }.padding()
            }
        }
        .textSelection(.disabled)
    }
}
