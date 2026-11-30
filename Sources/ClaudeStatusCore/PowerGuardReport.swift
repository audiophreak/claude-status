import Foundation

/// The Power Guard as seen from outside the daemon (menu bar app, `claude-power-guard status`):
/// the published state, whether the daemon that wrote it is still that same running process,
/// and an independent read-back of its assertions from macOS.
public struct PowerGuardReport: Equatable, Sendable {
    public enum Health: String, Sendable { case ok, warning, error, notInstalled }

    public var state: PowerGuardState?
    public var agentInstalled: Bool
    public var daemonRunning: Bool
    /// Last reconciliation is recent (within 3 intervals + 5 s).
    public var fresh: Bool
    /// Read back from macOS by this process, independently of the daemon's own claim.
    public var independentlyVerified: VerifiedAssertions
    public var health: Health
    public var problems: [String]
    public var now: Double

    public var intendedLevel: PowerLevel { daemonRunning && fresh ? (state?.intendedLevel ?? .none) : .none }
    public var verifiedLevel: PowerLevel { independentlyVerified.level }

    public var graceRemaining: Double? {
        guard let g = state?.graceUntil, daemonRunning else { return nil }
        return max(0, g - now)
    }

    public static func read(paths: StatusPaths, now: Double = Date().timeIntervalSince1970,
                            agentPlist: URL? = LaunchAgent.plistURL(),
                            assertions: [AssertionInspector.Assertion]? = nil,
                            alive: (Int32, Double?) -> Bool = { ProcessInspector.isAlive(pid: $0, startTime: $1) }) -> PowerGuardReport {
        let state = PowerControl(paths: paths).loadState()
        let installed = agentPlist.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        var problems: [String] = []
        var running = false
        var fresh = false
        var verified = VerifiedAssertions()
        if let s = state, s.health != .stopped {
            running = alive(s.daemonPid, s.daemonStartTime)
            fresh = now - s.reconciledAt <= max(s.reconcileSeconds, 2) * 3 + 5
            if running {
                verified = AssertionInspector.verified(pid: s.daemonPid, name: s.assertionName ?? IOKitPowerAssertions.defaultName, in: assertions)
            }
        }
        let health: Health
        if !installed && (state == nil || state?.health == .stopped) {
            // Never installed, or uninstalled (its last state says it stopped).
            health = .notInstalled
        } else if !running {
            problems.append(installed ? "Power Guard service is not running" : "Power Guard service is not installed")
            health = .error
        } else if !fresh {
            problems.append("Power Guard has not reconciled for \(Format.duration(now - (state?.reconciledAt ?? 0)))")
            health = .error
        } else if let s = state, verified.level != s.intendedLevel {
            problems.append("macOS reports \(verified.level.rawValue) assertions; \(s.intendedLevel.rawValue) intended")
            health = .error
        } else {
            problems += state?.problems ?? []
            health = (state?.health == .ok && problems.isEmpty) ? .ok : .warning
        }
        return PowerGuardReport(state: state, agentInstalled: installed, daemonRunning: running, fresh: fresh,
                                independentlyVerified: verified, health: health, problems: problems, now: now)
    }

    /// Demo report for screenshots and layout checks (no files, no processes).
    public static func demo(now: Double) -> PowerGuardReport {
        let workloads = [
            PowerWorkload(kind: .foreground, level: .full, ref: "session:demo0001", client: "desktop", note: "foreground turn running"),
            PowerWorkload(kind: .background, level: .full, ref: "session:demo0006", client: "desktop", backgroundUnits: 2, note: "2 background tasks reported running"),
            PowerWorkload(kind: .foreground, level: .full, ref: "session:demo0005", client: "cli", note: "foreground turn running"),
            PowerWorkload(kind: .scheduledWakeup, level: .full, ref: "session:demo0007", client: "cli", backgroundUnits: 1, note: "scheduled wakeup due soon"),
        ]
        let s = PowerGuardState(version: ClaudeStatusVersion.current, daemonPid: 1, daemonStartTime: nil, startedAt: now - 7200,
                                reconciledAt: now - 4, reconcileCount: 720, enabled: true, preventDisplaySleep: true,
                                graceSeconds: 120, reconcileSeconds: 10, intendedLevel: .full, workloadLevel: .full,
                                verifiedDisplay: true, verifiedSystem: true, activeSessions: 4, backgroundWorkloads: 3,
                                leases: 0, manualHold: false, manualHoldUntil: nil, graceUntil: nil, lastFullAt: now - 4,
                                lastSystemAt: now - 4, lastTransitionAt: now - 3000, assertionRecoveries: 0,
                                workloads: workloads, health: .ok, problems: [], assertionName: nil)
        return PowerGuardReport(state: s, agentInstalled: true, daemonRunning: true, fresh: true,
                                independentlyVerified: VerifiedAssertions(display: true, system: true),
                                health: .ok, problems: [], now: now)
    }

    /// One-line headline for the menu bar panel.
    public var headline: String {
        switch health {
        case .notInstalled: return "Power Guard not installed"
        case .error where !daemonRunning: return "Power Guard not running"
        default: break
        }
        guard let s = state else { return "Power Guard state unavailable" }
        if !s.enabled && !s.manualHold { return "Power Guard off · normal sleep" }
        switch verifiedLevel {
        case .full: return s.manualHold && s.workloadLevel == .full && s.workloads.count == 1 ? "Kept awake manually" : "Keeping display and Mac awake"
        case .system: return "Keeping the Mac awake · display may sleep"
        case .none: return "Not holding · normal sleep and lock"
        }
    }

    /// "2 sessions · 3 background · grace 1:45 · checked 4s ago"
    public var detailLine: String {
        guard let s = state, daemonRunning else { return problems.first ?? "" }
        var parts: [String] = []
        parts.append("\(s.activeSessions) active session\(s.activeSessions == 1 ? "" : "s")")
        parts.append("\(s.backgroundWorkloads) background")
        if s.leases > 0 { parts.append("\(s.leases) lease\(s.leases == 1 ? "" : "s")") }
        if let g = graceRemaining { parts.append("grace \(Format.clock(g))") }
        if s.manualHold { parts.append(s.manualHoldUntil.map { "manual until \(Format.timeOfDay($0))" } ?? "manual hold") }
        parts.append("checked \(Format.ago(now - s.reconciledAt))")
        return parts.joined(separator: " · ")
    }

    /// "Verified by macOS" vs "Intended only".
    public var verificationText: String {
        guard daemonRunning, let s = state else { return "No assertions" }
        if s.intendedLevel == .none && verifiedLevel == .none { return "No assertions held (verified)" }
        if verifiedLevel == s.intendedLevel { return "Assertions verified with macOS" }
        return "Intended \(s.intendedLevel.rawValue), macOS reports \(verifiedLevel.rawValue)"
    }

    /// Multi-line diagnostics (no session content: id prefixes, kinds and counts only).
    public func diagnostics(systemWide: [String: Int] = AssertionInspector.systemWide()) -> String {
        var lines: [String] = []
        lines.append("Claude Power Guard — \(headline)")
        lines.append("health: \(health.rawValue)\(problems.isEmpty ? "" : " — " + problems.joined(separator: "; "))")
        lines.append("launch agent installed: \(agentInstalled ? "yes" : "no") · daemon running: \(daemonRunning ? "yes" : "no")")
        if let s = state {
            lines.append("daemon: pid \(s.daemonPid) · version \(s.version) · started \(Format.ago(now - s.startedAt)) · reconciliations \(s.reconcileCount)")
            lines.append("last reconciliation: \(Format.ago(now - s.reconciledAt)) (\(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: s.reconciledAt))))")
            lines.append("automatic: \(s.enabled ? "enabled" : "disabled") · display: \(s.preventDisplaySleep ? "held for workloads" : "not held") · grace \(Int(s.graceSeconds))s · interval \(Int(s.reconcileSeconds))s")
            lines.append("intended: \(s.intendedLevel.rawValue) (workloads: \(s.workloadLevel.rawValue)) · daemon-verified: \(s.verifiedLevel.rawValue) · independently verified: \(verifiedLevel.rawValue)")
            lines.append("sessions: \(s.activeSessions) · background: \(s.backgroundWorkloads) · leases: \(s.leases) · manual: \(s.manualHold ? (s.manualHoldUntil.map { "until " + Format.timeOfDay($0) } ?? "until released") : "off")")
            if let g = graceRemaining { lines.append("grace: \(Format.clock(g)) remaining") }
            lines.append("assertion recoveries: \(s.assertionRecoveries)")
            for w in s.workloads {
                lines.append("  - \(w.kind.rawValue) [\(w.level.rawValue)] \(w.ref)\(w.client.map { " (\($0))" } ?? ""): \(w.note)")
            }
        }
        let keys = ["PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep"]
        lines.append("system-wide: " + keys.map { "\($0)=\(systemWide[$0] ?? 0)" }.joined(separator: " "))
        return lines.joined(separator: "\n")
    }
}
