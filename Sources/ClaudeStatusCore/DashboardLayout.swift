import Foundation

/// Height decision for the menu bar dashboard (pure, unit-tested; the app measures, this decides).
///
/// The dashboard is header + session list + monitoring health + footer. The list takes its
/// natural height, so every row is fully shown and the panel grows and shrinks with the
/// sessions, until the whole panel would no longer fit in the height available below the menu
/// bar on the display that shows the menu bar item. Only then does the list scroll, filling
/// exactly the available height, while header, health and footer stay visible.
public enum DashboardLayout {
    /// Points kept free between the bottom of the panel and the bottom of the usable screen
    /// area (window shadow and a visible gap above the Dock or screen edge).
    public static let screenMargin: Double = 16
    /// Floor for the scrolling list on very small usable heights (about one session row).
    public static let minimumListHeight: Double = 56

    public struct Decision: Equatable, Sendable {
        /// Height given to the session list.
        public let listHeight: Double
        /// True when the list scrolls because its content exceeds `cap`.
        public let scrolls: Bool
        /// Largest list height that keeps the whole panel within the available height.
        public let cap: Double
    }

    /// - Parameters:
    ///   - contentHeight: natural height of all visible session rows (0 when none or not yet measured)
    ///   - chromeHeight: height of everything except the list (header, health, footer, dividers)
    ///   - availableHeight: from the panel's top edge to the bottom of the usable area of its display
    public static func decide(contentHeight: Double, chromeHeight: Double, availableHeight: Double) -> Decision {
        let content = max(0, contentHeight.rounded(.up))
        let room = (availableHeight - max(0, chromeHeight) - screenMargin).rounded(.down)
        let cap = max(minimumListHeight, room)
        return content <= cap
            ? Decision(listHeight: content, scrolls: false, cap: cap)
            : Decision(listHeight: cap, scrolls: true, cap: cap)
    }

    /// Height available to a panel whose top edge is at `panelTop` on a display whose usable
    /// area (menu bar and Dock excluded) spans `visibleMinY...visibleMaxY` (AppKit coordinates,
    /// y grows upwards). Without a placed panel, the full usable height.
    public static func availableHeight(panelTop: Double?, visibleMinY: Double, visibleMaxY: Double) -> Double {
        let top = min(panelTop ?? visibleMaxY, visibleMaxY)
        return max(0, top - visibleMinY)
    }
}
