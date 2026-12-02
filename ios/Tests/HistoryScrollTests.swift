// SPDX-License-Identifier: AGPL-3.0-only
import XCTest
@testable import SecretChat

final class HistoryScrollTests: XCTestCase {
    private func layout(height: CGFloat = 1800, viewport: CGFloat = 620, bottom: CGFloat) -> HistoryLayout {
        HistoryLayout(lastID: "same-last-row", outgoing: false, height: height, viewport: viewport, bottom: bottom)
    }

    func testFastFlickOvershootAndSettleLeaveTheNativeOffsetAlone() {
        let samples = [1120, 740, 625, 594, 604, 620].map { layout(bottom: CGFloat($0)) }
        for (before, after) in zip(samples, samples.dropFirst()) {
            XCTAssertFalse(after.shouldScroll(after: before))
        }
    }

    func testInteractiveKeyboardDismissalDoesNotInterruptDeceleration() {
        let pinned = layout(viewport: 370, bottom: 370)
        let midDismissal = layout(viewport: 480, bottom: 450)
        let settled = layout(viewport: 620, bottom: 620)
        XCTAssertFalse(midDismissal.shouldScroll(after: pinned))
        XCTAssertFalse(settled.shouldScroll(after: midDismissal))
    }

    func testPinnedLastRowGrowingAfterFlickStaysFullyVisible() {
        let settled = layout(bottom: 620)
        let expanded = layout(height: 1880, bottom: 700)
        XCTAssertTrue(expanded.shouldScroll(after: settled))
        XCTAssertTrue(expanded.shouldScroll(after: layout(bottom: 592)))
        XCTAssertFalse(layout(height: 1880, bottom: 620).shouldScroll(after: expanded))
    }

    func testResizingWhileReadingOlderRowsOrDraggingAwayDoesNotJumpToBottom() {
        XCTAssertFalse(layout(height: 1900, bottom: 1050).shouldScroll(after: layout(bottom: 950)))
        // The extra 24 points beyond row growth came from panning towards older messages.
        XCTAssertFalse(layout(height: 1830, bottom: 674).shouldScroll(after: layout(bottom: 620)))
    }

    func testGrowingFromAShortHistoryAndComposerShrinkingViewportFollowTheEnd() {
        XCTAssertTrue(layout(height: 650, bottom: 650).shouldScroll(after: layout(height: 510, bottom: 510)))
        XCTAssertTrue(layout(viewport: 550, bottom: 620).shouldScroll(after: layout(bottom: 620)))
        XCTAssertFalse(layout(height: 1900, viewport: 720, bottom: 720).shouldScroll(after: layout(bottom: 620)))
    }

    func testFastFlickToEndFollowsFileStatusGrowthEvenWhenItStartsSeveralRowsAway() {
        let scroll = HistoryScrollMemory()
        _ = scroll.update(layout(bottom: 1120))
        scroll.recordTarget(velocity: 1800, targetBottom: 1800, contentHeight: 1800, viewport: 620)
        XCTAssertFalse(scroll.update(layout(height: 1890, bottom: 940))) // Still decelerating.
        XCTAssertTrue(scroll.update(layout(height: 1890, bottom: 710))) // At the former bottom.
        XCTAssertFalse(scroll.update(layout(height: 1890, bottom: 620)))
    }

    func testShortFlickReversalAndInterruptedFlickKeepTheirReadingPosition() {
        let scroll = HistoryScrollMemory()
        _ = scroll.update(layout(bottom: 920))
        scroll.recordTarget(velocity: 300, targetBottom: 1690, contentHeight: 1800, viewport: 620)
        XCTAssertFalse(scroll.update(layout(height: 1890, bottom: 820)))
        scroll.recordTarget(velocity: 1100, targetBottom: 1890, contentHeight: 1890, viewport: 620)
        XCTAssertFalse(scroll.update(layout(height: 1980, bottom: 995))) // Moved towards older rows.
        XCTAssertFalse(scroll.update(layout(height: 1980, bottom: 710)))
        scroll.recordTarget(velocity: 1700, targetBottom: 1980, contentHeight: 1980, viewport: 620)
        scroll.cancelTarget()
        XCTAssertFalse(scroll.update(layout(height: 2050, bottom: 690)))
    }

    func testNativeDecelerationSettlingShortOfAnUnchangedFileRowCorrectsOnlyOnce() {
        let scroll = HistoryScrollMemory()
        _ = scroll.update(layout(bottom: 940))
        scroll.recordTarget(velocity: 1500, targetBottom: 1800, contentHeight: 1800, viewport: 620)
        scroll.beginDeceleration()
        XCTAssertFalse(scroll.update(layout(bottom: 585))) // The file was visible during overshoot.
        XCTAssertFalse(scroll.update(layout(bottom: 652)))
        XCTAssertTrue(scroll.finishDeceleration(hiddenBelow: 32))
        XCTAssertFalse(scroll.finishDeceleration(hiddenBelow: 32))
    }

    func testNativeDecelerationRespectsNewTouchAndAnAlreadyVisibleEnd() {
        let scroll = HistoryScrollMemory()
        scroll.recordTarget(velocity: 1200, targetBottom: 1800, contentHeight: 1800, viewport: 620)
        scroll.beginDeceleration()
        XCTAssertFalse(scroll.finishDeceleration(hiddenBelow: 0))
        scroll.recordTarget(velocity: 1200, targetBottom: 1800, contentHeight: 1800, viewport: 620)
        scroll.beginDeceleration()
        scroll.cancelTarget()
        XCTAssertFalse(scroll.finishDeceleration(hiddenBelow: 120))
    }
}
