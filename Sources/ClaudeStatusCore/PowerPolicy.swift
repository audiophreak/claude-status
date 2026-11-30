import Foundation

/// What the Power Guard holds.
public enum PowerLevel: String, Codable, Sendable, Comparable, CaseIterable {
    /// Nothing: normal macOS idle behaviour.
    case none
    /// `PreventUserIdleSystemSleep` only: the Mac stays awake, the display may sleep and lock.
    case system
    /// `PreventUserIdleDisplaySleep` + `PreventUserIdleSystemSleep`.
    case full

    var rank: Int { self == .none ? 0 : (self == .system ? 1 : 2) }
    public static func < (a: PowerLevel, b: PowerLevel) -> Bool { a.rank < b.rank }

    public var label: String {
        switch self {
        case .none: return "Not holding"
        case .system: return "Keeping the Mac awake (display may sleep)"
        case .full: return "Keeping the display and Mac awake"
        }
    }
}

public enum WorkloadKind: String, Codable, Sendable {
    /// A foreground turn is running.
    case foreground
    /// Claude Code reported background tasks still running.
    case background
    /// Subagent hook events arrived after the main turn ended.
    case subagent
    /// The session waits for the user while background work or subagents still run.
    case waitingWithBackground
    /// The session waits for the user (only with `holdWhileWaiting`).
    case waiting
    /// A one-shot scheduled wakeup is pending.
    case scheduledWakeup
    /// The turn ended without the `background_tasks` field: background work unknown.
    case unreportedBackground
    /// An explicit lease (`claude-power-guard lease` / `run`).
    case lease
    /// The user's manual keep-awake override.
    case manual
}

/// One reason to hold. Contains no project names, paths, prompts or commands: session
/// references are 8-character id prefixes, lease references their sanitized label.
public struct PowerWorkload: Codable, Equatable, Sendable {
    public var kind: WorkloadKind
    public var level: PowerLevel
    public var ref: String
    public var client: String?
    /// Background tasks (or wakeups / leases) this workload stands for.
    public var backgroundUnits: Int
    public var note: String

    public init(kind: WorkloadKind, level: PowerLevel, ref: String, client: String? = nil, backgroundUnits: Int = 0, note: String) {
        self.kind = kind; self.level = level; self.ref = ref; self.client = client
        self.backgroundUnits = backgroundUnits; self.note = note
    }
}

public struct PowerDecision: Equatable, Sendable {
    /// Level to hold now (workloads, manual hold and grace period combined).
    public var level: PowerLevel
    /// Level required by current workloads alone (no grace).
    public var workloadLevel: PowerLevel
    public var workloads: [PowerWorkload]
    public var activeSessions: Int
    public var backgroundWorkloads: Int
    /// Set while the hold continues only because of the grace period.
    public var graceUntil: Double?
    public var lastFullAt: Double?
    public var lastSystemAt: Double?
    public var manualHoldActive: Bool
}

/// Pure policy: which sessions, leases and holds keep the Mac awake, at what level.
///
/// It consumes the same evaluated session model as the menu bar (`Presentation.evaluate`),
/// so the Power Guard and the dashboard always agree on what is running. Rules:
/// * Foreground turns hold until Presentation declares them stale (no event for 20 min
///   without a tool, 60 min with only Bash, 2 h with another tool), Unknown or ended.
/// * Reported background work holds while the Claude process lives, up to
///   `backgroundMaxReportAgeSeconds` after the last report.
/// * `Stop` without `background_tasks` (metadata missing) is not "no background work": it
///   holds for `unreportedBackgroundHoldSeconds`; an explicitly empty array holds nothing.
/// * One-shot wakeups hold the display only when due soon, otherwise system sleep only.
/// * Unobserved processes, ended sessions, exited processes, interrupted or stale turns and
///   pure waiting hold nothing.
public enum PowerPolicy {
    /// Whether a foreground turn should be checked for an unreported interrupt: only Bash
    /// tools in flight and no hook event for `interruptedToolSeconds`.
    public static func needsToolProcessCheck(_ e: EffectiveSession, config: PowerGuardConfig) -> Bool {
        guard e.state == .working, e.activity == .foreground, !e.unobserved, e.record.pid != nil,
              config.interruptedToolSeconds > 0, e.silence >= config.interruptedToolSeconds else { return false }
        let r = e.record
        guard !r.inFlightTools.isEmpty else { return false }
        return r.inFlightTools.allSatisfy { r.inFlightToolNames?[$0] == "Bash" }
    }

    /// - Parameter toolProcessesAlive: for sessions where `needsToolProcessCheck` is true, whether
    ///   the Claude process has a live descendant started during the turn (nil = not checked).
    public static func classify(_ e: EffectiveSession, now: Double, config: PowerGuardConfig,
                                toolProcessesAlive: Bool? = nil) -> PowerWorkload? {
        if e.unobserved || e.ended || e.processExited { return nil }
        let r = e.record
        let ref = "session:" + String(r.sessionId.prefix(8))
        let client = r.client == .unknown ? nil : r.client.rawValue
        let bgCount = r.activeBackground?.count ?? 0
        // Subagent events count only when they are newer than the latest background report:
        // a later Stop / SubagentStop that reports the registry (for example empty) supersedes
        // them. Observed live: a background subagent's last tool events arrive a second or two
        // before the parent's Stop with `background_tasks: []`.
        let subagentRecent: Bool = {
            guard let t = r.backgroundActivityAt, config.subagentActivityWindowSeconds > 0 else { return false }
            if let reported = r.backgroundReportedAt, reported >= t { return false }
            return now - t >= -5 && now - t < config.subagentActivityWindowSeconds
        }()
        func backgroundFresh() -> Bool {
            guard config.backgroundMaxReportAgeSeconds > 0, let age = e.backgroundReportAge else { return true }
            return age <= config.backgroundMaxReportAgeSeconds
        }
        func w(_ k: WorkloadKind, _ l: PowerLevel, units: Int = 0, _ note: String) -> PowerWorkload {
            PowerWorkload(kind: k, level: l, ref: ref, client: client, backgroundUnits: units, note: note)
        }
        let subagentWorkload = subagentRecent ? w(.subagent, .full, units: max(1, r.activeSubagents), "subagent activity after the turn ended") : nil

        switch e.state {
        case .working:
            switch e.activity {
            case .foreground, .none:
                if toolProcessesAlive == false && needsToolProcessCheck(e, config: config) {
                    // The Bash command's processes are gone and Claude reported nothing:
                    // the tool was cancelled (Esc / Stop), which Claude Code does not report.
                    return subagentWorkload
                }
                return w(.foreground, .full, units: bgCount, "foreground turn running")
            case .background:
                if backgroundFresh() || subagentRecent {
                    return w(.background, .full, units: max(bgCount, 1), "\(bgCount) background task\(bgCount == 1 ? "" : "s") reported running")
                }
                return nil   // last report older than the configured limit
            case .scheduled:
                let n = max(r.schedules?.oneShot ?? 1, 1)
                guard let due = e.wakeupDueAt else {
                    // Wakeup time unknown (cron not parsed): keep the Mac (not the display) awake
                    // for a bounded time after the report.
                    let since = now - (r.lastCompletedAt ?? r.lastEventAt)
                    return since <= config.wakeupSystemHoldHorizonSeconds
                        ? w(.scheduledWakeup, .system, units: n, "scheduled wakeup (time unknown)") : subagentWorkload
                }
                let until = due - now
                if until < -config.wakeupOverdueToleranceSeconds { return subagentWorkload }
                if until <= config.wakeupLeadSeconds { return w(.scheduledWakeup, .full, units: n, "scheduled wakeup due soon") }
                if until <= config.wakeupSystemHoldHorizonSeconds {
                    return w(.scheduledWakeup, .system, units: n, "scheduled wakeup in \(Format.duration(until))")
                }
                return subagentWorkload
            }
        case .waiting:
            if (bgCount > 0 && backgroundFresh()) || r.activeSubagents > 0 || subagentRecent {
                return w(.waitingWithBackground, .full, units: max(bgCount, r.activeSubagents, 1), "waiting for the user while background work runs")
            }
            return config.holdWhileWaiting ? w(.waiting, .full, "waiting for the user") : nil
        case .error:
            if bgCount > 0 && backgroundFresh() { return w(.background, .full, units: bgCount, "background tasks after an API error") }
            return subagentWorkload
        case .unknown:
            if r.state == .complete && r.background == nil && !e.stale {
                let ended = r.lastCompletedAt ?? r.lastEventAt
                if now - ended < config.unreportedBackgroundHoldSeconds {
                    return w(.unreportedBackground, .full, units: 1, "background work not reported at the end of the turn")
                }
            }
            return subagentWorkload
        case .complete, .idle:
            return subagentWorkload
        }
    }

    /// Combine sessions, leases and the manual hold, then apply the grace period.
    /// `previous*At` are the last times a workload required each level (persisted across
    /// daemon restarts so the grace period survives them).
    public static func decide(sessions: [EffectiveSession], leases: [PowerLease], manualHold: ManualHold?,
                              config: PowerGuardConfig, now: Double,
                              previousFullAt: Double?, previousSystemAt: Double?,
                              toolProcessesAlive: [String: Bool] = [:]) -> PowerDecision {
        var workloads: [PowerWorkload] = []
        if config.enabled {
            for s in sessions {
                guard var w = classify(s, now: now, config: config, toolProcessesAlive: toolProcessesAlive[s.record.sessionId]) else { continue }
                if !config.preventDisplaySleep && w.level == .full { w.level = .system }
                workloads.append(w)
            }
            for l in leases {
                let lvl: PowerLevel = config.preventDisplaySleep ? .full : .system
                workloads.append(PowerWorkload(kind: .lease, level: lvl, ref: "lease:\(l.label)", backgroundUnits: 1,
                                               note: "lease until \(Format.timeOfDay(l.expiresAt))"))
            }
        }
        let manual = manualHold?.isActive(now: now) == true
        if manual {
            let note = manualHold?.until.map { "manual hold until \(Format.timeOfDay($0))" } ?? "manual hold until released"
            workloads.append(PowerWorkload(kind: .manual, level: .full, ref: "manual", note: note))
        }
        let workloadLevel = workloads.map(\.level).max() ?? .none
        let sessionsActive = Set(workloads.filter { $0.ref.hasPrefix("session:") }.map(\.ref)).count
        let background = workloads.filter { $0.kind != .manual && $0.kind != .waiting }.reduce(0) { $0 + $1.backgroundUnits }

        // Grace: keep each level for `graceSeconds` after a workload last required it. A
        // timestamp in the future (clock moved backwards) is discarded.
        func sane(_ t: Double?) -> Double? { t.flatMap { $0 <= now + 60 ? $0 : nil } }
        var fullAt = sane(previousFullAt)
        var systemAt = sane(previousSystemAt)
        if workloadLevel >= .full { fullAt = now }
        if workloadLevel >= .system { systemAt = now }
        if !config.enabled && !manual { fullAt = nil; systemAt = nil }   // disabling releases at once
        let grace = config.graceSeconds
        var level = workloadLevel
        var graceUntil: Double? = nil
        if level < .full, let f = fullAt, now - f < grace {
            level = .full
            graceUntil = f + grace
        } else if level < .system, let s = systemAt, now - s < grace {
            level = .system
            graceUntil = s + grace
        }
        return PowerDecision(level: level, workloadLevel: workloadLevel, workloads: workloads,
                             activeSessions: sessionsActive, backgroundWorkloads: background,
                             graceUntil: graceUntil, lastFullAt: fullAt, lastSystemAt: systemAt,
                             manualHoldActive: manual)
    }
}

/// Published daemon state (`power/state.json`). "Intended" fields are the daemon's decision;
/// `verified*` are read back from macOS (`IOPMCopyAssertionsByProcess`) after applying it.
public struct PowerGuardState: Codable, Equatable, Sendable {
    public static let schema = 1
    public enum Health: String, Codable, Sendable { case ok, degraded, error, stopped }

    public var schemaVersion = PowerGuardState.schema
    public var version: String
    public var daemonPid: Int32
    public var daemonStartTime: Double?
    public var startedAt: Double
    public var reconciledAt: Double
    public var reconcileCount: Int
    public var enabled: Bool
    public var preventDisplaySleep: Bool
    public var graceSeconds: Double
    public var reconcileSeconds: Double
    public var intendedLevel: PowerLevel
    public var workloadLevel: PowerLevel
    public var verifiedDisplay: Bool
    public var verifiedSystem: Bool
    public var activeSessions: Int
    public var backgroundWorkloads: Int
    public var leases: Int
    public var manualHold: Bool
    public var manualHoldUntil: Double?
    public var graceUntil: Double?
    public var lastFullAt: Double?
    public var lastSystemAt: Double?
    public var lastTransitionAt: Double?
    public var assertionRecoveries: Int
    public var workloads: [PowerWorkload]
    public var health: Health
    public var problems: [String]
    /// Name of the assertions in `pmset -g assertions` (nil = the default name).
    public var assertionName: String?

    public var verifiedLevel: PowerLevel {
        verifiedDisplay && verifiedSystem ? .full : (verifiedSystem ? .system : .none)
    }

    /// The display assertion also prevents idle system sleep, so `full` verified with only
    /// the display assertion is still treated as a mismatch: both are created explicitly.
    public var verifiedMatchesIntent: Bool { verifiedLevel == intendedLevel && (intendedLevel != .none || (!verifiedDisplay && !verifiedSystem)) }
}
