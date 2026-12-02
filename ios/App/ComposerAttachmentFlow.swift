// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

@MainActor
final class ComposerAttachmentFlow: ObservableObject {
    enum Choice: Equatable { case photos(originals: Bool), file }
    enum Recovery: Equatable { case reselect, compressed, resend }
    enum Phase: Equatable { case idle, reading, fileReady, sending, failed(String, Recovery) }

    struct Request: Identifiable {
        let id = UUID()
        let workspace: UUID
        let destination: ChatDestination
        let version: UInt64?
        let peer: Contact?
        let duration: BurnDuration?
        let choice: Choice

        @MainActor func validate(_ model: DeviceModel) throws {
            guard model.workspaceID == workspace, let profile = model.profile else { throw ComposerFileError.workspaceChanged }
            guard profile.historyVersion(for: destination) == version else { throw ComposerFileError.historyChanged }
            if let peer {
                let access = profile.access(forSending: peer)
                guard access == .available else { throw access }
            }
        }
    }

    typealias Loader = (Bool) async throws -> [AttachmentDraft]
    // SwiftUI owns this presentation binding. A delegate result can arrive after the binding becomes nil.
    @Published var picker: Request?
    @Published private(set) var phase = Phase.idle
    private(set) var request: Request?
    private(set) var work: Task<Void, Never>?
    private var reader: Loader?
    private var drafts = [AttachmentDraft]()
    var file: AttachmentDraft? { drafts.first }

    @discardableResult
    func begin(_ choice: Choice, to destination: ChatDestination, duration: BurnDuration?, model: DeviceModel) -> Request? {
        guard picker == nil, phase == .idle else { return nil }
        let peer: Contact?
        if case .direct(let id) = destination { peer = model.profile?.contacts.first { $0.id == id } }
        else { peer = nil }
        let next = Request(workspace: model.workspaceID, destination: destination,
                           version: model.profile?.historyVersion(for: destination), peer: peer,
                           duration: duration, choice: choice)
        request = next
        picker = next
        Diagnostics.$traceID.withValue(next.id) { Diagnostics.event(.lifecycle, "attachment.picker", .begin) }
        return next
    }

    func selected(_ selection: Request, model: DeviceModel, load: Loader?, committed: @escaping () -> Void) {
        guard request?.id == selection.id, phase == .idle else { return }
        picker = nil
        Diagnostics.$traceID.withValue(selection.id) {
            Diagnostics.event(.lifecycle, "attachment.picker", load == nil ? .skip : .ok)
        }
        guard let load, selection.workspace == model.workspaceID else { reset(); return }
        reader = load
        let originals = selection.choice == .photos(originals: true) && selection.duration == nil
        read(selection, originals: originals, model: model, committed: committed)
    }

    func pickerFailed(_ selection: Request, error: Error) {
        guard request?.id == selection.id, phase == .idle else { return }
        picker = nil
        Diagnostics.$traceID.withValue(selection.id) { Diagnostics.failure(.storage, "attachment.picker", error) }
        phase = .failed(error.localizedDescription, .reselect)
    }

    func sendCompressed(model: DeviceModel, committed: @escaping () -> Void) {
        guard let request, case .failed(_, .compressed) = phase else { return }
        read(request, originals: false, model: model, committed: committed)
    }

    private func read(_ selection: Request, originals: Bool, model: DeviceModel, committed: @escaping () -> Void) {
        guard let reader else { return }
        phase = .reading
        work = Task {
            do {
                let loaded = try await Diagnostics.$traceID.withValue(selection.id) {
                    try await Diagnostics.span(.storage, "attachment.import") {
                        try selection.validate(model)
                        let loaded = try await reader(originals)
                        guard !loaded.isEmpty else { throw AttachmentImportIssue.unreadable }
                        if selection.choice == .file {
                            guard loaded.count == 1, let file = loaded.first, file.kind == .file else { throw AttachmentImportIssue.unreadable }
                            guard await ProtectedDocument.canSend(file, duration: selection.duration) else {
                                throw ComposerFileError.unsupportedTimedFormat
                            }
                        } else {
                            guard loaded.allSatisfy({ $0.kind == .image }) else { throw AttachmentImportIssue.unreadable }
                        }
                        return loaded
                    }
                }
                guard request?.id == selection.id else { return }
                try selection.validate(model)
                self.reader = nil
                drafts = loaded
                if selection.choice == .file { phase = .fileReady }
                else { await commit(selection, model: model, committed: committed) }
            } catch {
                guard request?.id == selection.id else { return }
                let fallback = originals && (error as? AttachmentImportIssue)?.canSendCompressed == true
                if !fallback { self.reader = nil }
                phase = .failed(error.localizedDescription, fallback ? .compressed : .reselect)
            }
        }
    }

    func sendPrepared(model: DeviceModel, committed: @escaping () -> Void) {
        guard let request, !drafts.isEmpty else { return }
        switch phase {
        case .fileReady, .failed(_, .resend): break
        default: return
        }
        phase = .sending
        work = Task { await commit(request, model: model, committed: committed) }
    }

    private func commit(_ selection: Request, model: DeviceModel, committed: @escaping () -> Void) async {
        guard request?.id == selection.id else { return }
        phase = .sending
        await model.perform {
            guard request?.id == selection.id else { return }
            do {
                try await Diagnostics.$traceID.withValue(selection.id) {
                    try await Diagnostics.span(.mailbox, "attachment.send") {
                        try selection.validate(model)
                        try await model.sendAttachments(drafts, to: selection.destination, burnDuration: selection.duration)
                    }
                }
                // sendAttachments returns after the durable commit while perform owns the writer.
                // A later transfer failure is retried from that outbox, never by submitting these drafts again.
                reset()
                committed()
            } catch {
                if (try? selection.validate(model)) == nil {
                    drafts.removeAll()
                    phase = .failed(error.localizedDescription, .reselect)
                } else {
                    phase = .failed(error.localizedDescription, .resend)
                }
            }
        }
        if request?.id == selection.id, phase == .sending {
            phase = .failed(AttachmentError.unavailable.localizedDescription, .reselect)
        }
    }

    func reset() {
        request = nil
        picker = nil
        reader = nil
        drafts.removeAll()
        phase = .idle
    }
}

private enum ComposerFileError: LocalizedError {
    case unsupportedTimedFormat, historyChanged, workspaceChanged

    var errorDescription: String? {
        switch self {
        case .unsupportedTimedFormat: return "此格式无法作为阅后即焚文件发送。请取消选择，关闭本条消息的阅后即焚后再选择文件。"
        case .historyChanged: return "会话记录已清空。请重新选择要发送的附件。"
        case .workspaceChanged: return "服务或账号已切换。请重新选择要发送的附件。"
        }
    }
}
