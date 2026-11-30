import Darwin
import Foundation

/// One reconciliation pass: read sessions, leases and the manual hold, decide, apply the
/// assertions, read them back from macOS and publish `power/state.json`. Idempotent: the
/// outcome depends only on the current files, the clock and process liveness, so duplicate,
/// missing or reordered hook events can never leave a stale hold behind — at worst they
/// change *when* it is released, bounded by the policy's limits.
public final class PowerGuardEngine {
    public let paths: StatusPaths
    public let backend: PowerAssertionBackend
    let control: PowerControl
    let store: SessionStore
    let log: DiagnosticsLog
    /// Process liveness with PID-reuse protection (PID + start time).
    var alive: (Int32, Double?) -> Bool
    var lastWake: () -> Double?
    /// Whether the process has a live descendant started at or after the given time.
    var hasDescendantSince: (Int32, Double) -> Bool

    public private(set) var state: PowerGuardState
    private var lastLoggedSignature = ""
    private var lastWorkloadSignature = ""

    public init(paths: StatusPaths, backend: PowerAssertionBackend, now: Double = Date().timeIntervalSince1970,
                daemonPid: Int32 = getpid(),
                alive: @escaping (Int32, Double?) -> Bool = { ProcessInspector.isAlive(pid: $0, startTime: $1) },
                lastWake: @escaping () -> Double? = { SystemClock.effectiveWake(observed: nil) },
                hasDescendantSince: ((Int32, Double) -> Bool)? = nil) {
        self.paths = paths
        self.backend = backend
        self.control = PowerControl(paths: paths)
        self.store = SessionStore(paths: paths)
        self.log = DiagnosticsLog(url: paths.powerLog)
        self.alive = alive
        self.lastWake = lastWake
        self.hasDescendantSince = hasDescendantSince ?? { pid, since in
            ProcessInspector.descendants(of: pid).contains { $0.startTime >= since - 2 }
        }
        let previous = PowerControl(paths: paths).loadState()
        let cfg = PowerControl(paths: paths).loadConfig().config
        state = PowerGuardState(version: ClaudeStatusVersion.current, daemonPid: daemonPid,
                                daemonStartTime: ProcessInspector.info(daemonPid)?.startTime, startedAt: now,
                                reconciledAt: 0, reconcileCount: 0, enabled: cfg.enabled,
                                preventDisplaySleep: cfg.preventDisplaySleep, graceSeconds: cfg.graceSeconds,
                                reconcileSeconds: cfg.reconcileSeconds, intendedLevel: .none, workloadLevel: .none,
                                verifiedDisplay: false, verifiedSystem: false, activeSessions: 0, backgroundWorkloads: 0,
                                leases: 0, manualHold: false, manualHoldUntil: nil, graceUntil: nil,
                                // Carried over so a restart (upgrade, crash, launchd restart) keeps the grace period.
                                lastFullAt: previous?.lastFullAt, lastSystemAt: previous?.lastSystemAt,
                                lastTransitionAt: nil, assertionRecoveries: 0, workloads: [], health: .ok, problems: [],
                                assertionName: (backend as? IOKitPowerAssertions)?.name)
    }

    public var config: PowerGuardConfig { control.loadConfig().config }

    func logLine(_ s: String, now: Double) {
        let iso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now))
        log.append("\(iso) \(s)")
    }

    /// Evaluate every stored session exactly as the menu bar does.
    func evaluatedSessions(now: Double) -> (sessions: [EffectiveSession], corrupt: Int) {
        let (records, corrupt) = store.loadAll()
        let wake = lastWake()
        let sessions = records.map { r -> EffectiveSession in
            let a: Bool? = r.pid.map { alive($0, r.pidStartTime) }
            return Presentation.evaluate(r, now: now, alive: a, lastWake: wake)
        }
        return (sessions, corrupt.count)
    }

    @discardableResult
    public func reconcile(now: Double = Date().timeIntervalSince1970) -> PowerGuardState {
        var problems: [String] = []
        try? paths.ensurePowerDirectories()
        let (cfg, cfgProblem) = control.loadConfig()
        if let p = cfgProblem { problems.append(p) }

        let (sessions, corrupt) = evaluatedSessions(now: now)
        if corrupt > 0 { problems.append("\(corrupt) unreadable session record\(corrupt == 1 ? "" : "s") ignored") }

        // Leases: drop expired ones and those whose process is gone (PID + start time).
        let (allLeases, badLeases) = control.loadLeases()
        for name in badLeases { control.removeLeaseFile(name) }
        var leases: [PowerLease] = []
        for l in allLeases {
            switch l.validity(now: now, alive: alive) {
            case .valid: leases.append(l)
            case .expired, .processGone:
                control.removeLeaseFile("\(l.id).json")
                logLine("lease-ended label=\(l.label) reason=\(l.validity(now: now, alive: alive).rawValue)", now: now)
            }
        }

        // Manual hold: clear an expired one (only if it is still the same hold).
        var hold = control.loadManualHold()
        if let h = hold, !h.isActive(now: now) {
            _ = try? control.withLock {
                if control.loadManualHold() == h { _ = unlink(paths.powerManualHold.path) }
            }
            logLine("manual-hold-expired", now: now)
            hold = nil
        }

        // Unreported interrupts: for silent turns with only Bash in flight, look for the
        // command's processes (descendants of the Claude process started during the turn).
        var toolAlive: [String: Bool] = [:]
        for s in sessions where PowerPolicy.needsToolProcessCheck(s, config: cfg) {
            guard let pid = s.record.pid else { continue }
            toolAlive[s.record.sessionId] = hasDescendantSince(pid, s.record.turnStartedAt ?? s.record.lastEventAt)
        }

        let d = PowerPolicy.decide(sessions: sessions, leases: leases, manualHold: hold, config: cfg, now: now,
                                   previousFullAt: state.lastFullAt, previousSystemAt: state.lastSystemAt,
                                   toolProcessesAlive: toolAlive)

        // Apply and verify against what macOS reports; recover once if they disagree.
        problems += backend.apply(level: d.level, watchdogSeconds: cfg.assertionWatchdogSeconds)
        var verified = backend.verify()
        var recoveries = state.assertionRecoveries
        if verified.level != d.level || (d.level == .none && (verified.display || verified.system)) {
            recoveries += 1
            logLine("assertion-mismatch intended=\(d.level.rawValue) verified=\(verified.level.rawValue); re-creating", now: now)
            backend.releaseAll()
            problems += backend.apply(level: d.level, watchdogSeconds: cfg.assertionWatchdogSeconds)
            verified = backend.verify()
        }
        let matches = verified.level == d.level && (d.level != .none || (!verified.display && !verified.system))
        if !matches { problems.append("macOS reports \(verified.level.rawValue) but \(d.level.rawValue) is intended") }

        let previousLevel = state.intendedLevel
        var s = state
        s.reconciledAt = now
        s.reconcileCount += 1
        s.enabled = cfg.enabled
        s.preventDisplaySleep = cfg.preventDisplaySleep
        s.graceSeconds = cfg.graceSeconds
        s.reconcileSeconds = cfg.reconcileSeconds
        s.intendedLevel = d.level
        s.workloadLevel = d.workloadLevel
        s.verifiedDisplay = verified.display
        s.verifiedSystem = verified.system
        s.activeSessions = d.activeSessions
        s.backgroundWorkloads = d.backgroundWorkloads
        s.leases = leases.count
        s.manualHold = d.manualHoldActive
        s.manualHoldUntil = d.manualHoldActive ? hold?.until : nil
        s.graceUntil = d.graceUntil
        s.lastFullAt = d.lastFullAt
        s.lastSystemAt = d.lastSystemAt
        s.assertionRecoveries = recoveries
        s.workloads = Array(d.workloads.prefix(64))
        s.problems = problems
        s.health = !matches ? .error : (problems.isEmpty ? .ok : .degraded)
        if previousLevel != d.level || state.reconcileCount == 0 { s.lastTransitionAt = now }
        state = s
        try? control.saveState(s)

        // Log transitions and workload-set changes only (bounded, no session content).
        let sig = "\(d.level.rawValue)|\(verified.level.rawValue)|\(s.health.rawValue)|\(d.graceUntil != nil)"
        let wsig = d.workloads.map { "\($0.kind.rawValue):\($0.level.rawValue)" }.sorted().joined(separator: ",")
        if sig != lastLoggedSignature || wsig != lastWorkloadSignature {
            let kinds = Dictionary(grouping: d.workloads, by: \.kind.rawValue).map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: ",")
            logLine("level=\(d.level.rawValue) workload=\(d.workloadLevel.rawValue) verified=\(verified.level.rawValue) sessions=\(d.activeSessions) bg=\(d.backgroundWorkloads) leases=\(leases.count) manual=\(d.manualHoldActive ? 1 : 0) grace=\(d.graceUntil.map { "\(Int(($0 - now).rounded()))s" } ?? "-") health=\(s.health.rawValue) [\(kinds)]\(problems.isEmpty ? "" : " problems=\(problems.count)")", now: now)
            lastLoggedSignature = sig
            lastWorkloadSignature = wsig
        }
        return s
    }

    /// Release everything and publish a final "stopped" state (normal shutdown).
    public func shutdown(now: Double = Date().timeIntervalSince1970, reason: String) {
        backend.releaseAll()
        var s = state
        s.reconciledAt = now
        s.intendedLevel = .none
        s.verifiedDisplay = false
        s.verifiedSystem = false
        s.health = .stopped
        s.problems = []
        s.graceUntil = nil
        state = s
        try? control.saveState(s)
        logLine("stopped reason=\(reason)", now: now)
    }
}
