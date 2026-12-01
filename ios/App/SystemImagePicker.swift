// SPDX-License-Identifier: AGPL-3.0-only
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// The presenter owns dismissal, including the transition to a separate editor.
struct SystemImagePicker: UIViewControllerRepresentable {
    private let maxSelectionCount: Int
    private let onFinish: ([NSItemProvider]) -> Void

    init(onFinish: @escaping (NSItemProvider?) -> Void) {
        self.init(maxSelectionCount: 1) { onFinish($0.first) }
    }

    init(maxSelectionCount: Int, onFinish: @escaping ([NSItemProvider]) -> Void) {
        self.maxSelectionCount = maxSelectionCount
        self.onFinish = onFinish
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    var configuration: PHPickerConfiguration {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = maxSelectionCount
        if maxSelectionCount != 1 { config.selection = .ordered }
        config.preferredAssetRepresentationMode = .current
        return config
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    /// The picker owns the file. Decode or copy it inside read, before its callback returns.
    nonisolated static func readFile<T>(from provider: NSItemProvider, _ read: @escaping (URL) throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true })
        else { throw CocoaError(.fileReadUnknown) }
        let progress = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let request = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                    do {
                        if let error { throw error }
                        guard let url else { throw CocoaError(.fileReadUnknown) }
                        continuation.resume(returning: try read(url))
                    } catch { continuation.resume(throwing: error) }
                }
                progress.addChild(request, withPendingUnitCount: 1)
                if progress.isCancelled { request.cancel() }
            }
        } onCancel: { progress.cancel() }
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private var onFinish: (([NSItemProvider]) -> Void)?

        init(onFinish: @escaping ([NSItemProvider]) -> Void) { self.onFinish = onFinish }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let complete = onFinish
            onFinish = nil
            complete?(results.map(\.itemProvider))
        }
    }
}
