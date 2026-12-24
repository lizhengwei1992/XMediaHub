import AppKit
import XCTest
@testable import XMediaHub

final class WorkspaceWindowPlacementTests: XCTestCase {
    func testReviewSheetKeepsPreferredSizeWhenDisplayHasRoom() {
        XCTAssertEqual(WorkspaceWindowPlacement.reviewSheetSize(
            preferred: NSSize(width: 940, height: 680),
            visibleFrame: NSRect(x: -1504, y: 50, width: 1504, height: 771)),
                       NSSize(width: 940, height: 680))
    }

    func testReviewSheetFitsSmallDisplayWithoutForcingOldMinimum() {
        let visible = NSRect(x: 0, y: 50, width: 800, height: 600)
        let size = WorkspaceWindowPlacement.reviewSheetSize(preferred: NSSize(width: 940, height: 680), visibleFrame: visible)
        XCTAssertEqual(size, NSSize(width: 752, height: 528))
        XCTAssertLessThan(size.width, visible.width)
        XCTAssertLessThan(size.height, visible.height)
    }

    func testPreviouslyOversizedWindowFitsAboveDock() {
        let visible = NSRect(x: 0, y: 50, width: 1504, height: 771)
        // Actual previous window: 1488 × 868, extending below this Mac's screen.
        let old = NSRect(x: 16, y: -47, width: 1488, height: 868)
        let fitted = WorkspaceWindowPlacement.fitted(old, visibleFrame: visible)
        XCTAssertTrue(visible.contains(fitted))
        XCTAssertEqual(fitted.minY, 62)
        XCTAssertEqual(fitted.height, 747)
        XCTAssertEqual(fitted.width, 1480)
    }

    func testValidUserPlacementDoesNotChange() {
        let frame = NSRect(x: 80, y: 90, width: 1200, height: 680)
        XCTAssertEqual(WorkspaceWindowPlacement.fitted(frame, visibleFrame: NSRect(x: 0, y: 50, width: 1504, height: 771)), frame)
    }

    func testSideDockAndSecondaryScreenWithNegativeOrigin() {
        let visible = NSRect(x: -1850, y: -900, width: 1770, height: 1055)
        let frame = NSRect(x: -2000, y: -1100, width: 1900, height: 1200)
        XCTAssertTrue(visible.insetBy(dx: 12, dy: 12).contains(WorkspaceWindowPlacement.fitted(frame, visibleFrame: visible)))
    }

    func testDisconnectedDisplayRecoversWindowOnAvailableScreen() {
        let visible = NSRect(x: 0, y: 64, width: 1280, height: 711)
        let fitted = WorkspaceWindowPlacement.fitted(NSRect(x: 2300, y: 1200, width: 1150, height: 650), visibleFrame: visible)
        XCTAssertTrue(visible.contains(fitted))
        XCTAssertEqual(fitted.size, NSSize(width: 1150, height: 650))
    }

    func testMinimumContentSizeIncludesNativeTitlebarAndFitsSmallDisplay() {
        let visible = NSRect(x: 0, y: 50, width: 1024, height: 580)
        let minimum = WorkspaceWindowPlacement.minimumContentSize(in: visible, titlebarHeight: 28)
        XCTAssertEqual(minimum, NSSize(width: 1000, height: 528))
        XCTAssertLessThanOrEqual(minimum.height + 28 + 24, visible.height)
    }

    func testFitActionRepairsAnUndersizedTiledWindow() {
        let visible = NSRect(x: 0, y: 50, width: 1504, height: 771)
        let frame = WorkspaceWindowPlacement.fitted(NSRect(x: 12, y: 430, width: 741, height: 374),
                                                   visibleFrame: visible, minimumFrameSize: NSSize(width: 1080, height: 628))
        XCTAssertEqual(frame.size, NSSize(width: 1080, height: 628))
        XCTAssertTrue(visible.contains(frame))
    }
}
