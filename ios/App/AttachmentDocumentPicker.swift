// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers

struct AttachmentDocumentPicker: UIViewControllerRepresentable {
    enum Mode { case export(URL) }
    private enum Action {
        case open((Result<PickedAttachmentFile?, Error>) -> Void)
        case export(URL, (URL?) -> Void)
    }
    private let action: Action

    init(open: @escaping (Result<PickedAttachmentFile?, Error>) -> Void) {
        action = .open(open)
    }

    init(mode: Mode, finish: @escaping (URL?) -> Void) {
        switch mode {
        case .export(let url): action = .export(url, finish)
        }
    }

    func makeCoordinator() -> Coordinator {
        switch action {
        case .open(let finish): return Coordinator(open: finish)
        case .export(_, let finish): return Coordinator(export: finish)
        }
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller: UIDocumentPickerViewController
        switch action {
        case .open: controller = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        case .export(let url, _): controller = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        }
        controller.allowsMultipleSelection = false
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let importing: Bool
        private var finish: (([URL]?) -> Void)?
        private var handled: Set<URL> = []

        init(open: @escaping (Result<PickedAttachmentFile?, Error>) -> Void) {
            importing = true
            finish = { urls in
                guard let urls else { open(.success(nil)); return }
                guard urls.count == 1, let url = urls.first else {
                    Set(urls).forEach(PickedAttachmentFile.discardPickerCopy)
                    open(.failure(AttachmentImportIssue.invalidDocumentSelection))
                    return
                }
                open(Result { try PickedAttachmentFile(pickerCopy: url) })
            }
        }

        init(export: @escaping (URL?) -> Void) {
            importing = false
            finish = { export($0?.first) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { complete(urls) }

        private func complete(_ urls: [URL]?) {
            guard let finish else {
                if importing, let urls {
                    for url in urls where handled.insert(url).inserted { PickedAttachmentFile.discardPickerCopy(url) }
                }
                return
            }
            self.finish = nil
            if importing, let urls { handled.formUnion(urls) }
            finish(urls)
        }
    }
}
