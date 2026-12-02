// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import SwiftUI
import XCTest
@testable import SecretChat

@MainActor
final class FileHistoryLayoutTests: XCTestCase {
    func testLastSentFileStaysAboveComposerWhenUploadStatusWrapsAndReceiptPreservesOlderReadingPosition() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().wire)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = try Vault(directory: dir, key: SymmetricKey(size: .bits256))
        let model = DeviceModel(openVault: { vault })
        model.open()
        var state = try XCTUnwrap(model.profile)
        state.account = Account(accountId: UUID(), deviceId: UUID(), token: "layout-test")
        let keys = try ClientState().publicBundle()
        let peer = Contact(accountId: UUID(), deviceId: UUID(), identityKey: keys.identity, blocked: false, nickname: "林声")
        state.contacts = [peer]
        state.messages = (0..<36).map { index in
            ChatMessage(id: UUID(), peer: peer.id, outgoing: index.isMultiple(of: 2),
                        text: "第\(index + 1)条文字记录。下午三点前我把文件发给你，这里保留之前讨论的内容。",
                        status: .received, activityAtMs: Int64(index))
        }
        let name = "会议整理与交付清单_第二次校对后的完整附件_供项目成员确认的最终归档版本.pdf"
        let (file, sealed) = try AttachmentDraft(kind: .file, name: name, bytes: Data([0, 42, 255])).seal()
        try vault.cacheAttachment(sealed, tag: file.cacheTag)
        try state.queueAttachment(file, to: peer, bundle: keys, now: milliseconds(), burn: nil)
        try model.save(state)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        // A narrow phone layout makes the server failure with its request ID wrap in the real upload row.
        let host = UIHostingController(rootView: NavigationStack {
            ConversationScreen(model: model, id: peer.id)
        }.frame(maxWidth: 330).dynamicTypeSize(.xLarge))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        let mounted = await settles(in: window, samples: 1) { self.history(in: host.view) != nil && self.composer(in: host.view) != nil }
        XCTAssertTrue(mounted, "The conversation needs a scrollable history and its real text input")
        let history = try XCTUnwrap(history(in: host.view))
        let input = try XCTUnwrap(composer(in: host.view))
        let initiallyAtEnd = await settles(in: window) { abs(self.gapBelow(history)) <= 2 }
        XCTAssertTrue(initiallyAtEnd, "Opening the conversation should reveal the entire outgoing file row")
        let originalHeight = history.contentSize.height
        var updated = try XCTUnwrap(model.profile)
        updated.attachmentUploads?[0].lastFailure = .service(503, UUID())
        try model.save(updated)
        let expandedAtEnd = await settles(in: window) {
            history.contentSize.height > originalHeight + 2 && abs(self.gapBelow(history)) <= 2
        }
        XCTAssertTrue(expandedAtEnd, "The upload error actually expanded the last row and the viewport should follow it")
        let endInWindow = history.convert(CGPoint(x: 0, y: history.contentSize.height), to: window)
        let inputInWindow = input.convert(input.bounds, to: window)
        XCTAssertGreaterThan(inputInWindow.height, 0)
        XCTAssertLessThanOrEqual(endInWindow.y, inputInWindow.minY + 1, "The end of the file row must fit above the composer")

        let expandedHeight = history.contentSize.height
        let readingY = history.contentOffset.y - history.bounds.height * 1.5
        history.setContentOffset(CGPoint(x: history.contentOffset.x, y: readingY), animated: false)
        let readingOlder = await settles(in: window) { abs(history.contentOffset.y - readingY) <= 2 }
        XCTAssertTrue(readingOlder)
        updated.attachmentUploads = []
        let packet = try XCTUnwrap(updated.outbox.first)
        updated.accept(packet, reference: UUID())
        updated.messages[updated.messages.count - 1].status = .received
        try model.save(updated)
        let stayedAtReadingPosition = await settles(in: window) {
            history.contentSize.height < expandedHeight - 2 && abs(history.contentOffset.y - readingY) <= 2 &&
                self.gapBelow(history) > history.bounds.height / 2
        }
        XCTAssertTrue(stayedAtReadingPosition, "Receiving the file receipt must preserve the earlier reading position")
    }

    private func gapBelow(_ scroll: UIScrollView) -> CGFloat {
        scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.maxY
    }

    private func history(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, !(scroll is UITextView), scroll.bounds.height > 0,
           scroll.contentSize.height > 2 * scroll.bounds.height { return scroll }
        for child in view.subviews { if let found = history(in: child) { return found } }
        return nil
    }

    private func composer(in view: UIView) -> UIView? {
        if (view is UITextView || view is UITextField), view.bounds.height > 0 { return view }
        for child in view.subviews { if let found = composer(in: child) { return found } }
        return nil
    }

    private func settles(in window: UIWindow, samples: Int = 4, condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(15)
        var consecutive = 0
        while ContinuousClock.now < deadline {
            window.layoutIfNeeded()
            consecutive = condition() ? consecutive + 1 : 0
            if consecutive == samples { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
