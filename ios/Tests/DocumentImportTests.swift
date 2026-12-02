// SPDX-License-Identifier: AGPL-3.0-only
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import SecretChat

@MainActor
final class DocumentImportTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testPickedBytesSurviveDismissalAndAnotherFileAtSamePath() async throws {
        let source = directory.appending(component: "原件.txt")
        let copy = directory.appending(component: "会议记录.txt")
        let bytes = Data("第一次选中的文件".utf8)
        try bytes.write(to: source)
        try FileManager.default.copyItem(at: source, to: copy)
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        var results: [Result<PickedAttachmentFile?, Error>] = []
        var delegate: AttachmentDocumentPicker.Coordinator? = AttachmentDocumentPicker(open: { results.append($0) }).makeCoordinator()
        delegate?.documentPicker(controller, didPickDocumentsAt: [copy])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        let replacement = Data("新的同名文件".utf8)
        try replacement.write(to: copy)
        delegate?.documentPicker(controller, didPickDocumentsAt: [copy])
        delegate?.documentPickerWasCancelled(controller)
        delegate = nil
        XCTAssertEqual(results.count, 1)
        let picked = try XCTUnwrap(try results.first?.get())
        let draft = try await picked.read()
        XCTAssertEqual(draft.kind, .file)
        XCTAssertEqual(draft.name, "会议记录.txt")
        XCTAssertEqual(draft.bytes, bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: copy), replacement)
    }

    func testEmptyAndMultipleResultsReportErrorAndCancelCleansLateImport() throws {
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        let files = [directory.appending(component: "一"), directory.appending(component: "二")]
        for url in files { try Data([1]).write(to: url) }
        for urls in [[URL](), files] {
            var result: Result<PickedAttachmentFile?, Error>?
            let delegate = AttachmentDocumentPicker(open: { result = $0 }).makeCoordinator()
            delegate.documentPicker(controller, didPickDocumentsAt: urls)
            XCTAssertThrowsError(try XCTUnwrap(result).get()) { XCTAssertTrue($0 is AttachmentImportIssue) }
        }
        XCTAssertTrue(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        let late = directory.appending(component: "迟到的副本")
        try Data([2]).write(to: late)
        var results: [Result<PickedAttachmentFile?, Error>] = []
        let delegate = AttachmentDocumentPicker(open: { results.append($0) }).makeCoordinator()
        delegate.documentPickerWasCancelled(controller)
        delegate.documentPicker(controller, didPickDocumentsAt: [late])
        XCTAssertEqual(results.count, 1)
        XCTAssertNil(try XCTUnwrap(results.first).get())
        XCTAssertFalse(FileManager.default.fileExists(atPath: late.path))
    }

    func testOversizeAndCancelledReadLeaveNoPlaintextPath() async throws {
        let url = directory.appending(component: "文件.bin")
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(AttachmentDraft.maxBytes + 1))
        try handle.close()
        let large = try PickedAttachmentFile(pickerCopy: url)
        do { _ = try await large.read(); XCTFail("oversize file accepted") } catch AttachmentError.size {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        try Data([1, 2, 3]).write(to: url)
        let abandoned = try PickedAttachmentFile(pickerCopy: url)
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await abandoned.read()
        }
        do { _ = try await read.value; XCTFail("cancelled import completed") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testUnexpectedProviderLocationIsBorrowedAndNeverDeleted() async throws {
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let fixture = caches.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let original = fixture.appending(component: "外部原件.txt")
        let bytes = Data("原件保留".utf8)
        try bytes.write(to: original)
        let picked = try PickedAttachmentFile(pickerCopy: original)
        PickedAttachmentFile.discardPickerCopy(original)
        let result = try await picked.read()
        XCTAssertEqual(result.bytes, bytes)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testExportReportsChosenDestinationOnceAndPreservesBothFiles() throws {
        let source = directory.appending(component: "待导出.txt")
        let target = directory.appending(component: "已导出.txt")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: source)
        try bytes.write(to: target)
        let controller = UIDocumentPickerViewController(forExporting: [source], asCopy: true)
        var destinations: [URL?] = []
        let delegate = AttachmentDocumentPicker(mode: .export(source)) { destinations.append($0) }.makeCoordinator()
        delegate.documentPicker(controller, didPickDocumentsAt: [target])
        delegate.documentPickerWasCancelled(controller)
        delegate.documentPicker(controller, didPickDocumentsAt: [source])
        XCTAssertEqual(destinations, [target])
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
    }
}
