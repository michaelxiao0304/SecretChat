// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import XCTest
@testable import SecretChat

final class AttachmentTransferTests: XCTestCase {
    func testSealedAttachmentUsesIndependentKeysAndDetectsTampering() throws {
        let draft = try AttachmentDraft(kind: .file, name: "记录.txt", bytes: Data("明文内容".utf8))
        let (first, sealed) = try draft.seal()
        let (second, other) = try draft.seal()
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNotEqual(sealed, other)
        XCTAssertEqual(try first.open(sealed), draft.bytes)
        XCTAssertThrowsError(try first.open(other))
        var damaged = sealed
        damaged[damaged.startIndex] ^= 1
        XCTAssertThrowsError(try first.open(damaged))
        XCTAssertEqual(sealed.count, draft.bytes.count + 28)
        XCTAssertThrowsError(try AttachmentDraft(kind: .file, name: "../a", bytes: Data()))
    }
}
