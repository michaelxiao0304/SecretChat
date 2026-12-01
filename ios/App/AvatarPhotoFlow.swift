// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

@MainActor
final class AvatarPhotoFlow: ObservableObject {
    struct Sheet: Identifiable {
        enum Page { case picker, editor(NSItemProvider) }
        let id = UUID()
        let target: AvatarEditTarget
        let trace: UUID
        let page: Page

        func log(_ stage: StaticString, _ phase: DiagnosticPhase) {
            Diagnostics.$traceID.withValue(trace) { Diagnostics.event(.account, stage, phase) }
        }
    }

    @Published var sheet: Sheet?
    private var active: Sheet?
    private var next: Sheet.Page?

    func begin(_ target: AvatarEditTarget) {
        guard active == nil else { return }
        present(Sheet(target: target, trace: UUID(), page: .picker))
    }

    func picked(_ provider: NSItemProvider?, from current: Sheet) {
        guard sheet?.id == current.id else { return }
        if let provider {
            current.log("avatar.picker.selected", .ok)
            next = .editor(provider)
        } else { current.log("avatar.picker.cancelled", .skip) }
        sheet = nil
    }

    func reselect(from current: Sheet) {
        guard sheet?.id == current.id else { return }
        current.log("avatar.picker.reselect", .retry)
        next = .picker
        sheet = nil
    }

    func close(_ current: Sheet) {
        guard sheet?.id == current.id else { return }
        sheet = nil
    }

    func didDismiss() {
        guard sheet == nil, let previous = active else { return }
        previous.log("avatar.sheet.dismissed", .ok)
        active = nil
        if let page = next {
            next = nil
            present(Sheet(target: previous.target, trace: previous.trace, page: page))
        }
    }

    private func present(_ incoming: Sheet) {
        active = incoming
        sheet = incoming
        switch incoming.page {
        case .picker: incoming.log("avatar.picker.present", .begin)
        case .editor: incoming.log("avatar.editor.present", .begin)
        }
    }
}
