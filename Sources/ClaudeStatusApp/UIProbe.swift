import AppKit
import ClaudeStatusCore
import SwiftUI

/// Acceptance-test aid for the real `MenuBarExtra` panel (scripts/acceptance/dashboard_layout.py).
///
/// Active only when `CLAUDE_STATUS_UI_PROBE` names a directory inside a `CLAUDE_STATUS_HOME`
/// override, i.e. in an isolated test instance; inert in normal use. The test writes request
/// files (`request-NNN.json`) into that directory; the probe switches appearance, limits the
/// usable screen height, refreshes monitoring health, measures the open panel window and its
/// scroll views, and draws the panel window into a PNG. Results go to `request-NNN.result.json`.
/// It cannot open the panel: SwiftUI has no API to present a MenuBarExtra and the status item is
/// hosted by the system, so a person opens it with a real click (the test instance's menu bar
/// item reads "TEST"). Nothing here uses private API or needs Accessibility permission.
/// It reads no Claude state of its own and, while active, the app does not scan for Claude
/// processes, so no unrelated session can appear in a capture.
@MainActor
enum UIProbe {
    static let directory: URL? = {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["CLAUDE_STATUS_HOME"], home.hasPrefix("/"), let dir = env["CLAUDE_STATUS_UI_PROBE"],
              dir.hasPrefix(home + "/"), !dir.contains("/../"), !dir.contains("\0") else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
    }()

    static var isActive: Bool { directory != nil }

    /// Simulated usable screen height (points) for limited-space tests; nil = the real screen.
    static var screenHeightLimit: CGFloat?
    static let screenLimitChanged = Notification.Name("ClaudeStatusUIProbeScreenLimitChanged")


    private static var timer: Timer?
    private static weak var model: AppModel?
    /// Window events of this process since the last measurement (when and why the panel closed).
    private static var events: [[String: Any]] = []
    private static var eventObservers: [NSObjectProtocol] = []

    static func start(model: AppModel) {
        self.model = model
        guard let dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let t = Timer(timeInterval: 0.2, repeats: true) { _ in MainActor.assumeIsolated { poll() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let names: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                          NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                                          NSWindow.didResizeNotification]
        for name in names {
            eventObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let w = note.object as? NSWindow else { return }
                let cls = String(describing: type(of: w))
                MainActor.assumeIsolated {
                    events.append(["t": Date().timeIntervalSince1970, "event": note.name.rawValue, "class": cls,
                                   "visible": w.isVisible, "occluded": !w.occlusionState.contains(.visible),
                                   "frame": rect(w.frame)])
                    if events.count > 200 { events.removeFirst(events.count - 200) }
                }
            })
        }
        write(["ready": true, "pid": Double(getpid())], to: dir.appendingPathComponent("ready.json"))
    }

    private static func poll() {
        guard let dir = directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names.sorted() where name.hasPrefix("request-") && name.hasSuffix(".json") && !name.hasSuffix(".result.json") {
            let url = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            try? FileManager.default.removeItem(at: url)
            var result = handle(req, dir: dir)
            result["request"] = req
            write(result, to: dir.appendingPathComponent(String(name.dropLast(5)) + ".result.json"))
        }
    }

    private static func handle(_ req: [String: Any], dir: URL) -> [String: Any] {
        switch req["action"] as? String ?? "" {
        case "appearance":
            NSApp.appearance = (req["value"] as? String) == "dark" ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
            return ["ok": true]
        case "screenHeight":
            screenHeightLimit = (req["value"] as? Double).map { CGFloat($0) }
            NotificationCenter.default.post(name: screenLimitChanged, object: nil)
            return ["ok": true]
        case "measure":
            return measure()
        case "refreshHealth":
            model?.refreshHealth()
            return ["ok": model != nil]
        case "capture":
            var m = measure()
            let file = sanitizedFileName(req["name"] as? String ?? "capture") + ".png"
            m["png"] = capturePanel(to: dir.appendingPathComponent(file)) ? file : nil
            return m
        default:
            return ["ok": false, "error": "unknown action"]
        }
    }

    // MARK: Finding our own windows

    private static func statusButton() -> NSButton? {
        for w in NSApp.windows where String(describing: type(of: w)).contains("StatusBarWindow") {
            if let b = find(NSButton.self, in: w.contentView) { return b }
        }
        return nil
    }

    /// The open MenuBarExtra panel: our visible window that hosts the dashboard.
    static func panel() -> NSWindow? {
        if let w = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).hasPrefix("MenuBarExtraWindow") }) {
            return w
        }
        return NSApp.windows.first { w in
            w.isVisible && !String(describing: type(of: w)).contains("StatusBarWindow")
                && w.title != "Claude Status Preferences" && w.frame.width > 100
        }
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let v = view as? T { return v }
        for s in view.subviews { if let f = find(type, in: s) { return f } }
        return nil
    }

    private static func all<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    // MARK: Measurement and capture

    private static func rect(_ r: NSRect) -> [String: Double] {
        ["x": r.origin.x, "y": r.origin.y, "width": r.width, "height": r.height]
    }

    private static func measure() -> [String: Any] {
        var out: [String: Any] = ["ok": true, "layout": DashboardView.lastLayout, "windowEvents": events,
                                  "screens": NSScreen.screens.map { s -> [String: Any] in
                                      ["frame": rect(s.frame), "visibleFrame": rect(s.visibleFrame), "scale": s.backingScaleFactor]
                                  }]
        if let b = statusButton(), let bw = b.window {
            out["statusItem"] = rect(bw.frame)
            out["statusItemScreenIndex"] = bw.screen.flatMap { s in NSScreen.screens.firstIndex(of: s) } ?? -1
        }
        events.removeAll()
        out["windows"] = NSApp.windows.map { w -> [String: Any] in
            ["class": String(describing: type(of: w)), "visible": w.isVisible, "frame": rect(w.frame)]
        }
        guard let w = panel() else { out["panelOpen"] = false; return out }
        out["panelOpen"] = true
        out["panelClass"] = String(describing: type(of: w))
        out["panelFrame"] = rect(w.frame)
        out["panelScreenIndex"] = w.screen.flatMap { s in NSScreen.screens.firstIndex(of: s) } ?? -1
        if let s = w.screen {
            out["panelScreenVisibleFrame"] = rect(s.visibleFrame)
            out["panelScreenScale"] = s.backingScaleFactor
        }
        out["appearance"] = w.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "?"
        out["scrollViews"] = all(NSScrollView.self, in: w.contentView).map { sv -> [String: Any] in
            let clip = sv.contentView.bounds.height
            let doc = sv.documentView?.frame.height ?? 0
            return ["visibleHeight": clip, "documentHeight": doc, "frame": rect(sv.frame),
                    "needsScrolling": doc > clip + 0.5,
                    "verticalScrollerShown": sv.hasVerticalScroller && !(sv.verticalScroller?.isHidden ?? true)]
        }
        return out
    }

    /// Draw the panel's own window content (the app draws its own window; no Screen Recording).
    private static func capturePanel(to url: URL) -> Bool {
        guard let w = panel(), let view = w.contentView?.superview ?? w.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    private static func sanitizedFileName(_ s: String) -> String {
        let ok = s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        return String(String.UnicodeScalarView(ok)).prefix(64).description
    }

    private static func write(_ obj: [String: Any], to url: URL) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]) else { return }
        try? SessionStore.atomicWrite(d, to: url, mode: 0o600)
    }
}
