import AppKit
import ClaudeStatusCore
import SwiftUI

/// `ClaudeStatus --layout-check` hosts the real `DashboardView` (the same view and code path as
/// the menu bar panel) in offscreen windows with synthetic sessions and checks the adaptive
/// height rules: 0, 1, 2, 6, 10, 20 and 24 sessions, variable-height rows, long project names,
/// a monitoring-health warning, sessions added and removed in the same view, limited usable
/// heights, light and dark appearance. Prints PASS/FAIL lines; exit status 1 on any failure.
///
/// This is regression coverage for the layout logic. It does not replace the production
/// MenuBarExtra acceptance test (scripts/acceptance/dashboard_layout.py).
@MainActor
enum LayoutCheck {
    static var failures = 0

    static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        print((ok ? "PASS " : "FAIL ") + name + (detail.isEmpty ? "" : " — " + detail))
    }

    /// Synthetic sessions of every row shape (neutral names, no real data).
    static func sessions(_ n: Int, now: Double) -> [SessionRecord] {
        let names = ["acme-web", "payments-api", "mobile-backend", "docs-site", "data-pipeline", "ios-app", "release-notes",
                     "search-service", "billing-worker", "design-system", "analytics", "auth-gateway"]
        return (0..<n).map { i in
            var x = SessionRecord(sessionId: "layout-\(i)", timestamp: now - 3600)
            x.gitRepoName = names[i % names.count]
            x.client = i % 2 == 0 ? .desktop : .cli
            x.observedMidSession = false
            x.lastEventAt = now - 4
            x.turnObservedFromStart = true
            switch i % 10 {
            case 0: x.state = .working; x.turnStartedAt = now - 600; x.inFlightTools = ["t"]
            case 1: x.state = .complete; x.lastCompletedAt = now - 300; x.lastTurnDuration = 90; x.lastTurnDurationExact = true
            case 2:
                x.state = .complete; x.lastCompletedAt = now - 200
                x.background = [BackgroundTaskInfo(id: "a", type: "shell", status: "running"),
                                BackgroundTaskInfo(id: "b", type: "subagent", status: "running")]
                x.backgroundTasks = 2; x.backgroundReportedAt = now - 200
            case 3: x.state = .waiting; x.reason = .permission; x.turnStartedAt = now - 60
            case 4: x.state = .error; x.reason = .apiError; x.errorCategory = "rate_limit"; x.lastEventAt = now - 95
            case 5:
                x.state = .complete; x.lastCompletedAt = now - 120
                x.schedules = ScheduleCounts(oneShot: 1, recurring: 0, nextOneShotAt: now + 720)
            case 6:
                x.gitRepoName = "a-very-long-project-name-for-dashboard-layout-testing-\(i)"
                x.worktreeName = "feature-with-a-long-worktree-name"
                x.state = .working; x.turnStartedAt = now - 40; x.activeSubagents = 2
            case 7: x.state = .working; x.turnStartedAt = now - 2000; x.inFlightTools = ["t"]; x.lastEventAt = now - 1500
            case 8:
                x.state = .complete; x.lastCompletedAt = now - 100
                x.background = ["shell", "shell", "subagent", "monitor", "monitor", "subagent"].enumerated().map {
                    BackgroundTaskInfo(id: "m\($0.offset)", type: $0.element, status: "running")
                }
                x.backgroundTasks = 6; x.backgroundReportedAt = now - 4000
            default: x.state = .idle; x.reason = .interrupted; x.lastEventAt = now - 50
            }
            return x
        }
    }

    static func health(now: Double, warning: Bool) -> MonitoringHealth {
        var h = MonitoringHealth(
            hookStatus: HookInstallStatus(kind: warning ? .partial : .installed,
                                          installedEvents: warning ? ["Stop"] : HookEventName.registered.map(\.rawValue),
                                          missingEvents: warning ? HookEventName.registered.map(\.rawValue).filter { $0 != "Stop" } : [],
                                          duplicateEvents: [], mismatchedCommand: false, detail: nil),
            hookExecutablePresent: true, storeAccessible: true, lastEventAt: now - 4, corruptRecords: 0,
            unobservedClaudeProcesses: warning ? 2 : 0,
            problems: warning ? ["Hooks are only partly installed: 11 of 12 events are missing",
                                 "Monitoring incomplete: 2 of 8 running sessions not yet observed",
                                 "A long monitoring warning that must wrap onto further lines instead of being truncated in the panel"] : [])
        h.runningClaudeProcesses = 8
        h.hookLastRanAt = now - 4
        h.backgroundVisibility = .supported
        return h
    }

    struct Measure {
        let height: CGFloat
        let scrollViews: [(visible: CGFloat, document: CGFloat)]
        let layout: [String: Double]
        var scrolls: Bool { scrollViews.contains { $0.document > $0.visible + 0.5 } }
    }

    @MainActor final class Host {
        let model = AppModel()
        let window: NSWindow
        let host: NSHostingView<AnyView>

        init(available: CGFloat, appearance: NSAppearance.Name) {
            let app = NSAppearance(named: appearance)!
            host = NSHostingView(rootView: AnyView(DashboardView(model: model)
                .environment(\.dashboardAvailableHeight, available)
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)))
            host.appearance = app
            window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 380, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = app
            window.contentView = host
            window.orderFrontRegardless()
        }

        func load(_ n: Int, warning: Bool = false, resizeWindow: Bool = true) -> Measure {
            let now = Date().timeIntervalSince1970
            model.loadPreview(records: LayoutCheck.sessions(n, now: now), health: LayoutCheck.health(now: now, warning: warning), now: now, power: .demo(now: now))
            return settle(resizeWindow: resizeWindow)
        }

        var windowContentHeight: CGFloat { window.contentRect(forFrameRect: window.frame).height }

        /// Lay out until the measured height is stable (measurement → decision → relayout).
        /// `resizeWindow: false` leaves the window size to the dashboard itself, like the panel.
        func settle(resizeWindow: Bool = true) -> Measure {
            var last: CGFloat = -1
            for _ in 0..<20 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                let size = host.fittingSize
                if resizeWindow { window.setContentSize(size) }
                host.layoutSubtreeIfNeeded()
                if abs(size.height - last) < 0.5 { break }
                last = size.height
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            return Measure(height: host.fittingSize.height,
                           scrollViews: scrollViews(in: host).map { ($0.contentView.bounds.height, $0.documentView?.frame.height ?? 0) },
                           layout: DashboardView.lastLayout)
        }

        func close() { window.orderOut(nil) }

        private func scrollViews(in v: NSView) -> [NSScrollView] {
            ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap { scrollViews(in: $0) }
        }
    }

    static func run() -> Int32 {
        let counts = [0, 1, 2, 6, 10, 20, 24]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let tag = appearance == .aqua ? "light" : "dark"
            // A tall display: everything up to 24 sessions should fit without scrolling.
            let tall = Host(available: 3000, appearance: appearance)
            var heights: [Int: CGFloat] = [:]
            for n in counts {
                let m = tall.load(n)
                heights[n] = m.height
                check("\(tag) \(n) sessions, 3000 pt available: no scrolling", !m.scrolls,
                      "panel \(Int(m.height)) pt, list \(Int(m.layout["list"] ?? 0)) of \(Int(m.layout["content"] ?? 0)) pt")
                if n > 0 {
                    check("\(tag) \(n) sessions: every row fully shown",
                          abs((m.layout["list"] ?? -1) - (m.layout["content"] ?? -2)) <= 1)
                }
            }
            // From one session on (the empty state shows a two-line message instead of rows).
            let up = counts.dropFirst().compactMap { heights[$0] }
            check("\(tag) panel grows with each added session set (1→2→6→10→20→24)", zip(up, up.dropFirst()).allSatisfy { $1 > $0 },
                  up.map { "\(Int($0))" }.joined(separator: " → "))
            // Removals and re-additions in the same view.
            let back2 = tall.load(2).height, back10 = tall.load(10).height, back0 = tall.load(0).height
            check("\(tag) removal 24→2 matches a fresh 2-session panel", abs(back2 - heights[2]!) <= 1, "\(Int(back2)) vs \(Int(heights[2]!))")
            check("\(tag) addition 2→10 matches a fresh 10-session panel", abs(back10 - heights[10]!) <= 1, "\(Int(back10)) vs \(Int(heights[10]!))")
            check("\(tag) removal to 0 matches a fresh empty panel", abs(back0 - heights[0]!) <= 1)
            // Health warning: taller, wraps, still no scrolling for six sessions.
            let warn = tall.load(6, warning: true)
            check("\(tag) health warning adds height (text wraps, not truncated)", warn.height > heights[6]! + 20,
                  "\(Int(warn.height)) vs \(Int(heights[6]!))")
            check("\(tag) health warning with 6 sessions does not scroll", !warn.scrolls)
            tall.close()

            // The MenuBarExtra panel grows with its content but does not shrink by itself; the
            // dashboard must size its window back down. Simulate a panel left at a taller size.
            let fit = Host(available: 3000, appearance: appearance)
            _ = fit.load(10)
            fit.window.setContentSize(NSSize(width: 380, height: 1500))
            let shrunk = fit.load(2, resizeWindow: false)
            check("\(tag) a taller window shrinks to the dashboard after removals (10→2)",
                  abs(fit.windowContentHeight - heights[2]!) <= 1, "window \(Int(fit.windowContentHeight)) pt, natural \(Int(shrunk.height)) pt")
            let grown = fit.load(6, resizeWindow: false)
            check("\(tag) the window follows the dashboard when sessions are added again (2→6)",
                  abs(fit.windowContentHeight - heights[6]!) <= 1, "window \(Int(fit.windowContentHeight)) pt, natural \(Int(grown.height)) pt")
            fit.close()

            // Limited usable heights: the panel never exceeds them and the list scrolls inside.
            for available in [CGFloat(900), 700, 520, 300] {
                let h = Host(available: available, appearance: appearance)
                let m = h.load(24)
                let limit = available - CGFloat(DashboardLayout.screenMargin)
                let floorHeight = CGFloat(m.layout["chrome"] ?? 0) + CGFloat(DashboardLayout.minimumListHeight)
                check("\(tag) 24 sessions, \(Int(available)) pt available: list scrolls", m.scrolls && m.scrollViews.count == 1)
                check("\(tag) 24 sessions, \(Int(available)) pt available: panel fits (header, health, footer visible)",
                      m.height <= max(limit, floorHeight) + 1, "panel \(Int(m.height)) pt")
                check("\(tag) 24 sessions, \(Int(available)) pt available: list uses the room",
                      m.height >= min(limit, heights[24]!) - 2 || m.height <= floorHeight + 1, "panel \(Int(m.height)) pt")
                let few = h.load(2)
                check("\(tag) 2 sessions, \(Int(available)) pt available: no scrolling when they fit",
                      // Decided by the natural height: the capped panel height equals the limit
                      // exactly when the content does not fit.
                      heights[2]! > limit ? few.scrolls : !few.scrolls, "panel \(Int(few.height)) pt, natural \(Int(heights[2]!)) pt")
                h.close()
            }
        }
        print("\(failures == 0 ? "layout check passed" : "layout check FAILED: \(failures) failure(s)")")
        return failures == 0 ? 0 : 1
    }
}
