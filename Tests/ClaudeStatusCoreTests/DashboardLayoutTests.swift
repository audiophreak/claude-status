import XCTest
@testable import ClaudeStatusCore

/// Adaptive dashboard height (v1.1.1): rows take their natural height until the panel would not
/// fit below the menu bar on its display; only then does the list scroll, filling the room.
final class DashboardLayoutTests: XCTestCase {
    /// Row heights measured from the real SessionRow (`ClaudeStatus --layout-check`): plain rows
    /// 46–61 pt, background / scheduled rows with a two-line detail 75–90 pt.
    let rowHeights: [Double] = [61, 46, 75, 61, 61, 90, 61, 61, 46, 90]
    let chrome: Double = 157          // header + health + footer + dividers, healthy monitoring
    let laptop: Double = 1080 - 25    // 1080 pt usable height below a 25 pt menu bar (example)

    func content(_ n: Int) -> Double { (0..<n).reduce(0) { $0 + rowHeights[$1 % rowHeights.count] } }

    func testZeroOneTwoSixAndTenSessionsFitWithoutScrolling() {
        var last = -1.0
        for n in [0, 1, 2, 6, 10] {
            let d = DashboardLayout.decide(contentHeight: content(n), chromeHeight: chrome, availableHeight: laptop)
            XCTAssertFalse(d.scrolls, "\(n) sessions")
            XCTAssertEqual(d.listHeight, content(n), "\(n) sessions: every row fully shown")
            XCTAssertGreaterThan(d.listHeight, last, "\(n) sessions: grows with each added session")
            last = d.listHeight
        }
    }

    func testTwentyFourSessionsScrollOnlyWhenTheyExceedTheUsableHeight() {
        let d = DashboardLayout.decide(contentHeight: content(24), chromeHeight: chrome, availableHeight: laptop)
        XCTAssertTrue(d.scrolls)
        XCTAssertEqual(d.listHeight, laptop - chrome - DashboardLayout.screenMargin)
        XCTAssertLessThanOrEqual(d.listHeight + chrome, laptop, "header, health and footer stay on screen")
        let tall = DashboardLayout.decide(contentHeight: content(24), chromeHeight: chrome, availableHeight: 2160)
        XCTAssertFalse(tall.scrolls, "a taller display shows all 24 rows")
        XCTAssertEqual(tall.listHeight, content(24))
    }

    func testTheOldFixedCapIsGone() {
        // v1.1.0 capped the list at 380 pt; six sessions (≈ 450 pt) must not scroll on a laptop.
        let d = DashboardLayout.decide(contentHeight: content(6) + 60, chromeHeight: chrome, availableHeight: laptop)
        XCTAssertFalse(d.scrolls)
        XCTAssertGreaterThan(d.listHeight, 380)
    }

    func testSwitchesToScrollingExactlyAtTheBoundary() {
        let cap = laptop - chrome - DashboardLayout.screenMargin
        XCTAssertFalse(DashboardLayout.decide(contentHeight: cap, chromeHeight: chrome, availableHeight: laptop).scrolls)
        let over = DashboardLayout.decide(contentHeight: cap + 1, chromeHeight: chrome, availableHeight: laptop)
        XCTAssertTrue(over.scrolls)
        XCTAssertEqual(over.listHeight, cap)
    }

    func testFractionalHeightsNeverClipARow() {
        let d = DashboardLayout.decide(contentHeight: 365.2, chromeHeight: chrome, availableHeight: laptop)
        XCTAssertEqual(d.listHeight, 366, "rounded up, so the last row is never cut by a fraction of a point")
    }

    func testHealthWarningsShrinkTheRoomForTheList() {
        let healthy = DashboardLayout.decide(contentHeight: content(24), chromeHeight: chrome, availableHeight: laptop)
        let warning = DashboardLayout.decide(contentHeight: content(24), chromeHeight: chrome + 110, availableHeight: laptop)
        XCTAssertEqual(healthy.cap - warning.cap, 110)
        XCTAssertLessThanOrEqual(warning.listHeight + chrome + 110, laptop)
    }

    func testLimitedVerticalSpace() {
        for available in [700.0, 520, 300] {
            let d = DashboardLayout.decide(contentHeight: content(10), chromeHeight: chrome, availableHeight: available)
            XCTAssertTrue(d.scrolls, "\(available)")
            XCTAssertLessThanOrEqual(d.listHeight + chrome + DashboardLayout.screenMargin, available, "\(available)")
        }
        // Absurdly small: at least about one row remains visible and scrollable.
        let tiny = DashboardLayout.decide(contentHeight: content(10), chromeHeight: chrome, availableHeight: 150)
        XCTAssertTrue(tiny.scrolls)
        XCTAssertEqual(tiny.listHeight, DashboardLayout.minimumListHeight)
    }

    func testAdditionsAndRemovalsAreStateless() {
        // Same inputs → same decision, whichever direction the session count changed from.
        for n in [2, 10, 24, 6, 0, 20, 1] {
            let a = DashboardLayout.decide(contentHeight: content(n), chromeHeight: chrome, availableHeight: laptop)
            let b = DashboardLayout.decide(contentHeight: content(n), chromeHeight: chrome, availableHeight: laptop)
            XCTAssertEqual(a, b)
        }
    }

    func testAvailableHeightUsesThePanelsDisplay() {
        // Built-in display 1117 pt high: usable area y 0…1084 (menu bar above). Panel top at 1080.
        XCTAssertEqual(DashboardLayout.availableHeight(panelTop: 1080, visibleMinY: 0, visibleMaxY: 1084), 1080)
        // External display to the right/above with its own origin and a Dock at the bottom (y 70).
        XCTAssertEqual(DashboardLayout.availableHeight(panelTop: 2500, visibleMinY: 1187, visibleMaxY: 2510), 1313)
        // Not yet placed: the display's whole usable height.
        XCTAssertEqual(DashboardLayout.availableHeight(panelTop: nil, visibleMinY: 70, visibleMaxY: 1084), 1014)
        // A panel top above the usable area (during a move) is clamped.
        XCTAssertEqual(DashboardLayout.availableHeight(panelTop: 1200, visibleMinY: 0, visibleMaxY: 1084), 1084)
    }
}
