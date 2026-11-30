import AppKit
import ClaudeStatusCore
import SwiftUI

/// Menu bar side of the Power Guard. The service (`claude-power-guard daemon`, run by launchd)
/// works without the app; this model only reads its published state, verifies its assertions
/// independently with macOS, and writes control files (manual hold, configuration).
///
/// Kept separate from `AppModel` so the menu bar label never re-renders for Power Guard
/// updates, and published only on meaningful changes (not on every 10-second reconciliation).
@MainActor
final class PowerGuardModel: ObservableObject {
    @Published private(set) var report: PowerGuardReport?
    private var latest: PowerGuardReport?
    private var latestAt: Double = 0
    private var watcher: DirectoryWatcher?
    private var isPreview = false
    let paths: StatusPaths
    private var control: PowerControl { PowerControl(paths: paths) }

    init(paths: StatusPaths) { self.paths = paths }

    func start() {
        try? paths.ensurePowerDirectories()
        watcher = DirectoryWatcher(url: paths.powerStatusDir) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        watcher?.start()
        refresh()
    }

    func refresh() {
        guard !isPreview else { return }
        let r = PowerGuardReport.read(paths: paths)
        latest = r
        latestAt = r.now
        if r.signature != report?.signature { report = r }
        if !(watcher?.isActive ?? true) { watcher?.start() }
    }

    /// Fresh values for a view that is visible and ticking (re-read at most once a second).
    /// Called during view evaluation, so it never publishes synchronously: a meaningful change
    /// is published on the next main-queue turn.
    func current(now: Double) -> PowerGuardReport? {
        if !isPreview && now - latestAt >= 1 {
            let r = PowerGuardReport.read(paths: paths)
            latest = r
            latestAt = r.now
            if r.signature != report?.signature {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let l = self.latest, l.signature != self.report?.signature else { return }
                    self.report = l
                }
            }
        }
        return latest ?? report
    }

    func loadPreview(_ r: PowerGuardReport) {
        isPreview = true
        latest = r
        report = r
    }

    /// Snapshots and layout checks show defaults, never this Mac's configuration.
    var config: PowerGuardConfig { isPreview ? PowerGuardConfig() : control.loadConfig().config }

    // MARK: Actions (each writes one control file; the service reacts within a second)

    @discardableResult
    func hold(_ duration: Double?) -> String? { perform { _ = try control.setManualHold(duration: duration) } }
    @discardableResult
    func release() -> String? { perform { try control.clearManualHold() } }
    @discardableResult
    func update(_ f: @escaping (inout PowerGuardConfig) -> Void) -> String? { perform { _ = try control.updateConfig(f) } }

    private func perform(_ body: () throws -> Void) -> String? {
        do { try body(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.refresh() }; return nil }
        catch { return "\(error)" }
    }

    /// Install (or repair) the service: helpers from this bundle, then the launch agent.
    func installService() -> (ok: Bool, message: String) {
        guard let helpers = HelperInstaller.bundledHelpersDirectory(),
              FileManager.default.isExecutableFile(atPath: helpers.appendingPathComponent("claude-power-guard").path) else {
            return (false, "This copy of Claude Status does not include the Power Guard helper. Install it with scripts/install.sh.")
        }
        do {
            try HelperInstaller.install(from: helpers, paths: paths)
            let r = try LaunchAgent.install(executable: paths.powerGuardExecutable.path)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refresh() }
            return (true, r.message)
        } catch {
            return (false, "\(error)")
        }
    }

    func removeService() -> (ok: Bool, message: String) {
        do {
            let m = try LaunchAgent.uninstall()
            refresh()
            return (true, m)
        } catch { return (false, "\(error)") }
    }
}

extension PowerGuardReport {
    /// Fields whose change is worth re-rendering the panel for (not the reconcile timestamp).
    var signature: String {
        let s = state
        return [health.rawValue, headline, intendedLevel.rawValue, verifiedLevel.rawValue, "\(daemonRunning)", "\(fresh)",
                "\(s?.activeSessions ?? -1)", "\(s?.backgroundWorkloads ?? -1)", "\(s?.leases ?? -1)", "\(s?.manualHold ?? false)",
                "\(s?.manualHoldUntil ?? 0)", "\(s?.graceUntil != nil)", "\(s?.enabled ?? false)", "\(s?.preventDisplaySleep ?? false)",
                problems.joined(separator: "|")].joined(separator: ";")
    }
}

/// The Power Guard block in the menu bar panel.
struct PowerGuardSection: View {
    @ObservedObject var power: PowerGuardModel
    let visible: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: visible ? 1 : 3600)) { ctx in
            content(power.current(now: ctx.date.timeIntervalSince1970) ?? power.report)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    @ViewBuilder
    private func content(_ r: PowerGuardReport?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let r {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: icon(r))
                        .foregroundStyle(color(r))
                        .accessibilityHidden(true)
                    Text(r.headline).font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if r.daemonRunning {
                        Label(r.verifiedLevel == r.state?.intendedLevel ? "Verified" : "Not verified",
                              systemImage: r.verifiedLevel == r.state?.intendedLevel ? "checkmark.seal" : "exclamationmark.triangle")
                            .labelStyle(.titleAndIcon)
                            .font(.caption2)
                            .foregroundStyle(r.verifiedLevel == r.state?.intendedLevel ? Color.secondary : Color.orange)
                            .help(r.verificationText + ". Read back from macOS power management (pmset), not just the service's intent.")
                            .fixedSize()
                    }
                }
                .accessibilityElement(children: .combine)
                if !r.detailLine.isEmpty {
                    Text(r.detailLine).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(r.problems.prefix(2), id: \.self) { p in
                    Text("• \(p)").font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                controls(r)
            }
        }
    }

    private func icon(_ r: PowerGuardReport) -> String {
        if r.health == .error || r.health == .notInstalled { return "bolt.slash" }
        switch r.verifiedLevel {
        case .full: return "bolt.fill"
        case .system: return "bolt"
        case .none: return "moon.zzz"
        }
    }

    private func color(_ r: PowerGuardReport) -> Color {
        switch r.health {
        case .error: return .red
        case .warning, .notInstalled: return .orange
        case .ok: return r.verifiedLevel == .none ? .secondary : .blue
        }
    }

    @ViewBuilder
    private func controls(_ r: PowerGuardReport) -> some View {
        HStack(spacing: 10) {
            if r.health == .notInstalled || (!r.daemonRunning && !r.agentInstalled) {
                Button("Install Power Guard…") { PowerGuardUI.confirmInstall(power) }
            } else {
                Menu(r.state?.manualHold == true ? "Kept Awake" : "Keep Awake") {
                    Button("For 1 Hour") { PowerGuardUI.report(power.hold(3600)) }
                    Button("For 4 Hours") { PowerGuardUI.report(power.hold(4 * 3600)) }
                    Button("Until Released") { PowerGuardUI.report(power.hold(nil)) }
                    Divider()
                    Button("Release Manual Hold") { PowerGuardUI.report(power.release()) }
                        .disabled(r.state?.manualHold != true)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Manual override: keep the display and Mac awake regardless of Claude activity. Releasing it returns to automatic management.")
                let enabled = r.state?.enabled ?? true
                Button(enabled ? "Pause Automatic" : "Resume Automatic") {
                    PowerGuardUI.report(power.update { $0.enabled = !enabled })
                }
                .help(enabled ? "Stop holding assertions for Claude work (a manual hold still applies)." : "Hold assertions again while Claude works.")
            }
            Spacer()
            Button("Diagnostics…") { PowerGuardUI.showDiagnostics(power) }
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .controlSize(.small)
        .padding(.top, 2)
    }
}

@MainActor
enum PowerGuardUI {
    static func report(_ error: String?) {
        guard let error else { return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Power Guard: not changed"
        a.informativeText = error
        a.runModal()
    }

    static func confirmInstall(_ power: PowerGuardModel) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Install the Claude Power Guard?"
        a.informativeText = """
        A per-user background service (launchd agent, no administrator rights) keeps the display and the Mac \
        from idle-sleeping while Claude Code works, including background tasks, and releases it \
        \(Int(power.config.graceSeconds)) seconds after all work ends.

        While it holds, the screen saver and the idle screen lock do not start: an unattended Mac stays \
        unlocked. Lock it yourself (Control-Command-Q) when you step away; manual locking always works.
        """
        a.addButton(withTitle: "Install")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let r = power.installService()
        let done = NSAlert()
        done.alertStyle = r.ok ? .informational : .warning
        done.messageText = r.ok ? "Power Guard installed" : "Power Guard: not installed"
        done.informativeText = r.message
        done.runModal()
    }

    static func showDiagnostics(_ power: PowerGuardModel) {
        NSApp.activate(ignoringOtherApps: true)
        power.refresh()
        let text = power.report?.diagnostics() ?? "No Power Guard state."
        let a = NSAlert()
        a.messageText = "Power Guard diagnostics"
        a.informativeText = "Session references are id prefixes; no prompts, paths or commands are recorded. Log: \((power.paths.powerLog.path as NSString).abbreviatingWithTildeInPath)"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 260))
        scroll.hasVerticalScroller = true
        let tv = NSTextView(frame: scroll.bounds)
        tv.isEditable = false
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.string = text
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        a.accessoryView = scroll
        a.addButton(withTitle: "Close")
        a.addButton(withTitle: "Copy")
        a.addButton(withTitle: "Show Log")
        switch a.runModal() {
        case .alertSecondButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .alertThirdButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([power.paths.powerLog])
        default: break
        }
    }
}

/// Power Guard settings in Preferences.
struct PowerGuardPreferences: View {
    @ObservedObject var power: PowerGuardModel
    @State private var config = PowerGuardConfig()
    @State private var message: String?

    private let graceChoices: [(String, Double)] = [("30 seconds", 30), ("1 minute", 60), ("2 minutes", 120), ("5 minutes", 300), ("10 minutes", 600)]

    var body: some View {
        Section("Power Guard") {
            Toggle("Keep the Mac awake while Claude Code works", isOn: Binding(
                get: { config.enabled }, set: { v in set { $0.enabled = v } }))
            Toggle("Also keep the display awake (prevents the screen saver and idle lock)", isOn: Binding(
                get: { config.preventDisplaySleep }, set: { v in set { $0.preventDisplaySleep = v } }))
                .disabled(!config.enabled)
            Picker("Release after work ends", selection: Binding(
                get: { config.graceSeconds }, set: { v in set { $0.graceSeconds = v } })) {
                ForEach(graceChoices, id: \.1) { Text($0.0).tag($0.1) }
                if !graceChoices.contains(where: { $0.1 == config.graceSeconds }) {
                    Text("\(Int(config.graceSeconds)) seconds").tag(config.graceSeconds)
                }
            }
            .disabled(!config.enabled)
            LabeledContent("Service", value: serviceText)
            HStack {
                Button(power.report?.daemonRunning == true ? "Repair Service…" : "Install Service…") { PowerGuardUI.confirmInstall(power) }
                Button("Diagnostics…") { PowerGuardUI.showDiagnostics(power) }
            }
            if let m = message { Text(m).font(.caption).foregroundStyle(.red) }
            Text("While the Power Guard holds, an unattended Mac stays unlocked. Lock it manually (Control-Command-Q) when you leave it; manual locking and closing the lid always work.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { config = power.config }
    }

    private var serviceText: String {
        guard let r = power.report else { return "Checking…" }
        switch r.health {
        case .notInstalled: return "Not installed"
        case .error: return r.daemonRunning ? "Running, problem detected" : "Not running"
        case .warning: return "Running (warning)"
        case .ok: return r.verifiedLevel == .none ? "Running · nothing held" : "Running · verified with macOS"
        }
    }

    private func set(_ f: @escaping (inout PowerGuardConfig) -> Void) {
        message = power.update(f)
        config = power.config
    }
}
