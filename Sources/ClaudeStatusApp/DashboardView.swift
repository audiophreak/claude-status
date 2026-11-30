import AppKit
import ClaudeStatusCore
import SwiftUI

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @AppStorage(PrefKey.showCount) private var showCount = true
    @AppStorage(PrefKey.showElapsed) private var showElapsed = false

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: StatusStyle.menuBarImage(model.aggregate, activity: model.aggregateActivity))
            // The isolated acceptance-test instance reads "TEST". It is part of the same Text: a
            // MenuBarExtra label showed only its first Text (the count hid a separate "TEST").
            if let text = UIProbe.isActive ? ["TEST", labelText].compactMap({ $0 }).joined(separator: " ") : labelText {
                Text(text).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        // Acceptance probe only (no-ops otherwise): when the label changes relative to panel events.
        .onChange(of: labelText) { old, new in
            UIProbe.record("labelText", ["from": old ?? "", "to": new ?? "", "aggregate": model.aggregate.rawValue])
        }
        .onChange(of: model.aggregate) { old, new in UIProbe.record("labelState", ["from": old.rawValue, "to": new.rawValue]) }
        .onAppear { UIProbe.record("labelAppear", [:]) }
        .onDisappear { UIProbe.record("labelDisappear", [:]) }
    }

    private var labelText: String? {
        var parts: [String] = []
        if showCount && model.counts.executing > 0 { parts.append("\(model.counts.executing)") }
        if showElapsed, let e = model.elapsedMenuText { parts.append(e) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var accessibilityText: String {
        let c = model.counts
        var bits: [String] = ["Claude Status: \(model.aggregate.label)"]
        if c.waiting > 0 { bits.append("\(c.waiting) waiting for you") }
        if c.error > 0 { bits.append("\(c.error) with errors") }
        if c.working - c.background > 0 { bits.append("\(c.working - c.background) working") }
        if c.background - c.scheduled > 0 { bits.append("\(c.background - c.scheduled) working in the background") }
        if c.scheduled > 0 { bits.append("\(c.scheduled) with a continuation scheduled") }
        if c.unknown > 0 { bits.append("\(c.unknown) unknown") }
        return bits.joined(separator: ", ")
    }
}

/// Usable height for the dashboard when it is not hosted in the menu bar panel (offscreen
/// snapshots and layout checks). nil: measured from the panel's display.
private struct DashboardAvailableHeightKey: EnvironmentKey { static let defaultValue: CGFloat? = nil }
/// Whether the dashboard sizes the window that hosts it to its natural height (the menu bar
/// panel and the layout check; off for snapshot rendering, which sizes its own window).
private struct DashboardFitsWindowKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var dashboardAvailableHeight: CGFloat? {
        get { self[DashboardAvailableHeightKey.self] }
        set { self[DashboardAvailableHeightKey.self] = newValue }
    }
    var dashboardFitsWindow: Bool {
        get { self[DashboardFitsWindowKey.self] }
        set { self[DashboardFitsWindowKey.self] = newValue }
    }
}

private struct ListHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ChromeHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private struct TotalHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private extension View {
    func reportHeight<K: PreferenceKey>(_ key: K.Type) -> some View where K.Value == CGFloat {
        background(GeometryReader { g in Color.clear.preference(key: key, value: g.size.height) })
    }
}

struct DashboardView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dashboardAvailableHeight) private var availableOverride
    @Environment(\.dashboardFitsWindow) private var fitsWindow
    @AppStorage(PrefKey.showDirectories) private var showDirectories = false

    @State private var visible = false
    /// Natural height of all visible rows, and of header + health + footer (measured).
    @State private var listContentHeight: CGFloat = 0
    @State private var chromeHeight: CGFloat = 0
    /// Height from the panel's top to the bottom of its display's usable area.
    @State private var panelAvailableHeight: CGFloat?
    /// Natural height of the whole dashboard; the hosting panel window is sized to it.
    @State private var totalHeight: CGFloat = 0

    /// Most recent layout decision, for the layout checks and the UI acceptance probe.
    @MainActor static var lastLayout: [String: Double] = [:]

    /// Elapsed times tick once per second only while the dashboard is open.
    private var rows: some View {
        TimelineView(.periodic(from: .now, by: visible ? 1 : 3600)) { ctx in
            VStack(alignment: .leading, spacing: 0) {
                let shown = visibleSessions
                ForEach(shown) { s in
                    SessionRow(session: s, now: ctx.date.timeIntervalSince1970, showDirectory: showDirectories)
                    if s.id != shown.last?.id { Divider().padding(.leading, 38) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var visibleSessions: [EffectiveSession] { model.sessions.filter { !$0.dismissed } }

    private var layout: DashboardLayout.Decision {
        let available = availableOverride ?? panelAvailableHeight ?? NSScreen.main?.visibleFrame.height ?? 800
        return DashboardLayout.decide(contentHeight: Double(listContentHeight), chromeHeight: Double(chromeHeight),
                                      availableHeight: Double(available))
    }

    var body: some View {
        let d = layout
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header
                Divider()
            }
            .reportHeight(ChromeHeightKey.self)
            if visibleSessions.isEmpty {
                Text(model.hiddenCount > 0
                     ? "\(model.hiddenCount) finished session\(model.hiddenCount == 1 ? "" : "s") hidden. They reappear on their next event."
                     : "No Claude Code sessions detected.\nSessions appear when Claude Code starts or fires its next event.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .reportHeight(ChromeHeightKey.self)
            } else if d.scrolls {
                // Only when header + all rows + health + footer exceed the display's usable height.
                ScrollView { rows.reportHeight(ListHeightKey.self) }
                    .frame(height: CGFloat(d.listHeight))
            } else {
                // Natural height: the panel grows and shrinks with the sessions.
                rows.reportHeight(ListHeightKey.self)
            }
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                healthSection
                Divider()
                PowerGuardSection(power: model.power, visible: visible)
                Divider()
                footer
            }
            .reportHeight(ChromeHeightKey.self)
        }
        .frame(width: 380)
        // Ideal height whatever the window currently offers, so the measured total is the
        // dashboard's natural height even while the panel is still too short or too tall.
        .fixedSize(horizontal: false, vertical: true)
        .reportHeight(TotalHeightKey.self)
        .onPreferenceChange(TotalHeightKey.self) { h in
            if abs(h - totalHeight) > 0.5 { totalHeight = h }
        }
        .onPreferenceChange(ListHeightKey.self) { h in
            if abs(h - listContentHeight) > 0.5 { listContentHeight = h }
        }
        .onPreferenceChange(ChromeHeightKey.self) { h in
            if abs(h - chromeHeight) > 0.5 { chromeHeight = h }
        }
        .onChange(of: d) { _, new in Self.record(new, content: listContentHeight, chrome: chromeHeight) }
        .onChange(of: listContentHeight) { _, c in Self.record(layout, content: c, chrome: chromeHeight) }
        .onChange(of: chromeHeight) { _, c in Self.record(layout, content: listContentHeight, chrome: c) }
        .onChange(of: visibleSessions.isEmpty) { _, empty in if empty { listContentHeight = 0 } }
        // `onDisappear` does not reliably fire when the menu bar panel closes; without this the
        // hidden dashboard kept redrawing every second (measured ~0.5 % CPU after first open).
        .background(PanelWindowObserver(onVisibility: { isVisible in
            guard isVisible != visible else { return }
            visible = isVisible
            if isVisible {
                model.reload()
                model.refreshHealth()
            }
        }, onAvailableHeight: { h in
            if panelAvailableHeight.map({ abs($0 - h) > 0.5 }) ?? true { panelAvailableHeight = h }
        }, fitHeight: fitsWindow ? totalHeight : nil))
        .onAppear {
            visible = true
            model.reload()
            model.refreshHealth()
            Self.record(d, content: listContentHeight, chrome: chromeHeight)
        }
        .onDisappear { visible = false }
    }

    @MainActor private static func record(_ d: DashboardLayout.Decision, content: CGFloat, chrome: CGFloat) {
        lastLayout = ["list": d.listHeight, "cap": d.cap, "scrolls": d.scrolls ? 1 : 0,
                      "content": Double(content), "chrome": Double(chrome)]
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Claude Status").font(.headline)
            Spacer()
            let c = model.counts
            Text(Presentation.summary(c)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var healthSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let h = model.health {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: h.level == .ok ? "checkmark.shield" : (h.level == .warning ? "exclamationmark.triangle" : "xmark.shield"))
                        .foregroundStyle(h.level == .ok ? Color.green : (h.level == .warning ? Color.orange : Color.red))
                        .accessibilityHidden(true)
                    Text(h.summary).font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text(h.lastEventAt.map { "Last event \(Format.ago(Date().timeIntervalSince1970 - $0))" } ?? "No events yet")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize()
                }
                ForEach(h.problems.dropFirst(), id: \.self) { p in
                    Text("• \(p)").font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("\(h.coverageText) · \(h.backgroundVisibilityText)")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(h.hooksText(now: Date().timeIntervalSince1970))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.hiddenCount > 0 && !visibleSessions.isEmpty {
                    Text("\(model.hiddenCount) finished session\(model.hiddenCount == 1 ? "" : "s") hidden by Clear Finished; shown again on their next event.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.integrationNeedsSetup {
                    Button("Set Up Claude Code Hooks…") { IntegrationUI.confirmSetup(model) }
                        .controlSize(.small)
                        .padding(.top, 2)
                }
                if h.unobservedClaudeProcesses > 0 {
                    Text("Unobserved sessions show as Unknown until their next prompt, tool call or turn end. No restart is needed.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private var footer: some View {
        HStack {
            Text("v\(ClaudeStatusVersion.current)").font(.caption2).foregroundStyle(.tertiary)
            Spacer()
            Button("Clear Finished") { model.clearFinished() }
                .help("Remove ended sessions and hide finished ones. Working (including background), waiting and unknown sessions are kept.")
            Button("Preferences…") {
                openWindow(id: "preferences")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("Quit") { NSApp.terminate(nil) }
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

struct SessionRow: View {
    let session: EffectiveSession
    let now: Double
    let showDirectory: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            StateBadge(state: session.state, activity: session.activity, unobserved: session.unobserved).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if session.record.client != .unknown {
                        Text(session.record.client.label)
                            .font(.system(size: 9, weight: .medium))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Spacer(minLength: 6)
                    Text(Presentation.timeText(session, now: now))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
                // Background-only work is described by the foreground / background line below.
                Text(session.showsDimensions && session.activity == .background ? session.label : "\(session.label) — \(session.detail)")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                if session.showsDimensions {
                    Text("Foreground: \(session.foregroundSummary) · Background: \(session.backgroundSummary)")
                        .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(2)
                }
                if session.confidence != .confirmed && !session.unobserved {
                    Label(session.confidence == .partial ? "Partly observed" : "State uncertain", systemImage: "questionmark.circle.dashed")
                        .font(.system(size: 9)).foregroundStyle(.tertiary).labelStyle(.titleAndIcon)
                        .accessibilityLabel("Monitoring confidence: \(session.confidence.rawValue)")
                }
                if showDirectory, let cwd = session.record.cwd {
                    Text(abbreviate(cwd)).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 7)
        .accessibilityElement(children: .combine)
        .help(session.evidenceSummary(now: now) + (showDirectory ? "\n" + abbreviate(session.record.cwd ?? "") : ""))
    }

    private var title: String {
        let r = session.record
        if let wt = r.worktreeName { return "\(r.displayName) · \(wt)" }
        return r.displayName
    }

    private func abbreviate(_ p: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }
}


/// Observes the window hosting the dashboard: whether it is actually on screen (occlusion
/// state), so periodic redraws stop while the menu bar panel is closed, and the height from the
/// panel's top edge to the bottom of the usable area of the display it is on (the display of
/// the menu bar item), updated when it moves, resizes or the display configuration changes.
struct PanelWindowObserver: NSViewRepresentable {
    let onVisibility: (Bool) -> Void
    let onAvailableHeight: (CGFloat) -> Void
    /// Natural height of the dashboard. The MenuBarExtra panel grows to fit its content but does
    /// not shrink when the content gets smaller (measured on macOS 27: after removing sessions the
    /// panel kept its tallest height with the dashboard centred in blank space), so the observer
    /// sets the window's height to this, keeping its top edge under the menu bar item.
    var fitHeight: CGFloat? = nil

    func makeNSView(context: Context) -> NSView {
        let v = ObserverView()
        v.onVisibility = onVisibility
        v.onAvailableHeight = onAvailableHeight
        v.fitHeight = fitHeight
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let v = nsView as? ObserverView else { return }
        v.onVisibility = onVisibility
        v.onAvailableHeight = onAvailableHeight
        if v.fitHeight != fitHeight {
            v.fitHeight = fitHeight
            v.scheduleFit()
        }
    }

    final class ObserverView: NSView {
        var onVisibility: ((Bool) -> Void)?
        var onAvailableHeight: ((CGFloat) -> Void)?
        var fitHeight: CGFloat?
        private var observers: [NSObjectProtocol] = []
        private var fitScheduled = false

        /// Resize the hosting window to the dashboard's natural height on the next run-loop turn
        /// (after SwiftUI finishes the current update), top edge fixed. Public NSWindow API only.
        func scheduleFit() {
            guard !fitScheduled else { return }
            fitScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fitScheduled = false
                guard let w = self.window, w.isVisible, let h = self.fitHeight, h > 1 else { return }
                let content = w.contentRect(forFrameRect: w.frame)
                guard abs(content.height - h) > 0.5 else { return }
                var frame = w.frameRect(forContentRect: NSRect(x: content.minX, y: content.minY, width: content.width, height: h))
                frame.origin.y = w.frame.maxY - frame.height
                MainActor.assumeIsolated { UIProbe.record("fit", ["from": Double(content.height), "to": Double(h)]) }
                w.setFrame(frame, display: true)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let w = window else { reportVisibility(false); return }
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                self?.reportVisibility(w.occlusionState.contains(.visible) && w.isVisible)
                self?.reportAvailableHeight()
                self?.scheduleFit()
            })
            for name in [NSWindow.didChangeScreenNotification, NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                observers.append(nc.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in self?.reportAvailableHeight() })
            }
            for name in [NSApplication.didChangeScreenParametersNotification, UIProbe.screenLimitChanged] {
                observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.reportAvailableHeight() })
            }
            reportVisibility(w.occlusionState.contains(.visible) && w.isVisible)
            reportAvailableHeight()
            scheduleFit()
        }

        private func reportVisibility(_ visible: Bool) {
            let cb = onVisibility
            DispatchQueue.main.async { cb?(visible) }
        }

        private func reportAvailableHeight() {
            guard let w = window, let screen = w.screen ?? NSScreen.main else { return }
            let vf = screen.visibleFrame
            let placed = w.isVisible && vf.intersects(w.frame)
            var h = CGFloat(DashboardLayout.availableHeight(panelTop: placed ? Double(w.frame.maxY) : nil,
                                                            visibleMinY: Double(vf.minY), visibleMaxY: Double(vf.maxY)))
            if let limit = MainActor.assumeIsolated({ UIProbe.screenHeightLimit }) { h = min(h, limit) }
            let cb = onAvailableHeight
            DispatchQueue.main.async { cb?(h) }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
