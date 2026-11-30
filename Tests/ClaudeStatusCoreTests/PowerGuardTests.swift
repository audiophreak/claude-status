import Darwin
import XCTest
@testable import ClaudeStatusCore

/// Power Guard: policy (which work holds, at what level), grace period, leases, manual hold,
/// the reconcile engine against a fake assertion backend, and the control store.
final class PowerPolicyTests: TempDirTestCase {
    let shell = BackgroundTaskInfo(id: "t1", type: "shell", status: "running")
    let cfg = PowerGuardConfig()

    func stop(_ t: Double, _ bg: [BackgroundTaskInfo]?, crons: ScheduleCounts? = ScheduleCounts(), sid: String = "s1") -> HookEvent {
        var e = ev(.stop, sid, t: t)
        e.backgroundTasks = bg
        e.schedules = bg == nil ? nil : crons
        return e
    }

    func view(_ r: SessionRecord, now: Double, alive: Bool? = true) -> EffectiveSession {
        Presentation.evaluate(r, now: now, alive: alive, lastWake: nil)
    }

    func level(_ r: SessionRecord, now: Double, alive: Bool? = true, config: PowerGuardConfig? = nil) -> PowerLevel? {
        PowerPolicy.classify(view(r, now: now, alive: alive), now: now, config: config ?? cfg)?.level
    }

    func decide(_ sessions: [EffectiveSession], now: Double, leases: [PowerLease] = [], hold: ManualHold? = nil,
                config: PowerGuardConfig? = nil, fullAt: Double? = nil, systemAt: Double? = nil) -> PowerDecision {
        PowerPolicy.decide(sessions: sessions, leases: leases, manualHold: hold, config: config ?? cfg, now: now,
                           previousFullAt: fullAt, previousSystemAt: systemAt)
    }

    // MARK: Classification

    func testForegroundTurnHoldsDisplayAndSystem() {
        let r = apply([ev(.sessionStart, t: 1, source: "startup"), ev(.userPromptSubmit, t: 2)])
        XCTAssertEqual(level(r, now: 10), .full)
        XCTAssertEqual(PowerPolicy.classify(view(r, now: 10), now: 10, config: cfg)?.kind, .foreground)
    }

    func testCompletedTurnWithoutBackgroundHoldsNothing() {
        let r = apply([ev(.userPromptSubmit, t: 2), stop(5, [])])
        XCTAssertNil(level(r, now: 10))
    }

    func testBackgroundWorkAfterStopKeepsHolding() {
        // The root cause of the old hooks' failure: Stop with background work still running.
        let r = apply([ev(.userPromptSubmit, t: 2), stop(5, [shell])])
        let w = PowerPolicy.classify(view(r, now: 3600), now: 3600, config: cfg)
        XCTAssertEqual(w?.level, .full)
        XCTAssertEqual(w?.kind, .background)
        XCTAssertEqual(w?.backgroundUnits, 1)
    }

    func testBackgroundReportOlderThanLimitStopsHolding() {
        let r = apply([ev(.userPromptSubmit, t: 2), stop(5, [shell])])
        XCTAssertEqual(level(r, now: 5 + 6 * 3600 - 10), .full)
        XCTAssertNil(level(r, now: 5 + 6 * 3600 + 10))
        var unlimited = cfg
        unlimited.backgroundMaxReportAgeSeconds = 0
        XCTAssertEqual(level(r, now: 5 + 48 * 3600, config: unlimited), .full)
    }

    func testMissingBackgroundMetadataDiffersFromExplicitlyEmpty() {
        let missing = apply([ev(.userPromptSubmit, t: 2), stop(5, nil)])
        let empty = apply([ev(.userPromptSubmit, t: 2), stop(5, [])])
        XCTAssertEqual(PowerPolicy.classify(view(missing, now: 60), now: 60, config: cfg)?.kind, .unreportedBackground)
        XCTAssertNil(level(empty, now: 60))
        XCTAssertNil(level(missing, now: 5 + cfg.unreportedBackgroundHoldSeconds + 1), "bounded")
    }

    func testScheduledWakeupLevels() {
        func rec(dueIn: Double, now: Double) -> SessionRecord {
            apply([ev(.userPromptSubmit, t: 2), stop(5, [], crons: ScheduleCounts(oneShot: 1, recurring: 0, nextOneShotAt: now + dueIn))])
        }
        XCTAssertEqual(level(rec(dueIn: 120, now: 100), now: 100), .full, "due soon: display too")
        XCTAssertEqual(level(rec(dueIn: 3600, now: 100), now: 100), .system, "later: Mac only, display may sleep")
        XCTAssertNil(level(rec(dueIn: 12 * 3600, now: 100), now: 100), "distant: nothing")
        XCTAssertNil(level(rec(dueIn: -2 * 3600, now: 100), now: 100), "long overdue: nothing")
        let recurringOnly = apply([ev(.userPromptSubmit, t: 2), stop(5, [], crons: ScheduleCounts(oneShot: 0, recurring: 2))])
        XCTAssertNil(level(recurringOnly, now: 60), "recurring schedules are not work in progress")
    }

    func testWaitingHoldsOnlyWithBackgroundOrWhenConfigured() {
        let waiting = apply([ev(.userPromptSubmit, t: 2), ev(.permissionRequest, t: 3, tool: "Bash")])
        XCTAssertNil(level(waiting, now: 10))
        var c = cfg
        c.holdWhileWaiting = true
        XCTAssertEqual(level(waiting, now: 10, config: c), .full)
        let withBg = apply([ev(.userPromptSubmit, t: 2), stop(4, [shell]), ev(.userPromptSubmit, t: 5),
                            ev(.permissionRequest, t: 6, tool: "Bash")])
        XCTAssertEqual(PowerPolicy.classify(view(withBg, now: 10), now: 10, config: cfg)?.kind, .waitingWithBackground)
    }

    func testExitedEndedUnobservedAndStaleHoldNothing() {
        let working = apply([ev(.userPromptSubmit, t: 2)])
        XCTAssertNil(level(working, now: 10, alive: false), "Claude process gone")
        let ended = apply([ev(.userPromptSubmit, t: 2), ev(.sessionEnd, t: 3)])
        XCTAssertNil(level(ended, now: 10))
        XCTAssertNil(level(working, now: 2 + 21 * 60), "foreground silent beyond the stale limit")
        let ghost = Presentation.unobservedSessions([DetectedProcess(pid: 99, startTime: 1, client: .cli, cwd: nil)], now: 10)
        XCTAssertNil(PowerPolicy.classify(ghost[0], now: 10, config: cfg))
    }

    func testInterruptedTurnReleases() {
        let r = apply([ev(.userPromptSubmit, t: 2), ev(.preToolUse, t: 3, tool: "Bash", toolUseId: "x"),
                       ev(.postToolUseFailure, t: 4, tool: "Bash", toolUseId: "x", interrupt: true)])
        XCTAssertNil(level(r, now: 10))
    }

    func testSubagentActivityAfterStopHoldsBriefly() {
        var r = apply([ev(.userPromptSubmit, t: 2), stop(5, [])])
        r = apply([ev(.preToolUse, t: 20, agent: "agent-1", tool: "Read", toolUseId: "r1")], from: r)
        XCTAssertEqual(PowerPolicy.classify(view(r, now: 30), now: 30, config: cfg)?.kind, .subagent)
        XCTAssertNil(level(r, now: 20 + cfg.subagentActivityWindowSeconds + 1))
    }

    func testUnreportedToolInterruptDetectedFromProcesses() {
        // Esc during a foreground Bash tool fires no event (observed live, CLI 2.1.326).
        var r = apply([ev(.userPromptSubmit, t: 2), ev(.preToolUse, t: 3, tool: "Bash", toolUseId: "b")])
        r.pid = 4242
        func cls(_ now: Double, _ alive: Bool?) -> PowerLevel? {
            PowerPolicy.classify(view(r, now: now), now: now, config: cfg, toolProcessesAlive: alive)?.level
        }
        XCTAssertTrue(PowerPolicy.needsToolProcessCheck(view(r, now: 40), config: cfg))
        XCTAssertNil(cls(40, false), "command's processes gone, silent for 37 s: interrupted")
        XCTAssertEqual(cls(40, true), .full, "command still running")
        XCTAssertEqual(cls(40, nil), .full, "not checked: keep holding")
        XCTAssertFalse(PowerPolicy.needsToolProcessCheck(view(r, now: 10), config: cfg), "too early to tell")
        XCTAssertEqual(cls(10, false), .full)
        var mcp = apply([ev(.userPromptSubmit, t: 2), ev(.preToolUse, t: 3, tool: "mcp__x__y", toolUseId: "m")])
        mcp.pid = 4242
        XCTAssertFalse(PowerPolicy.needsToolProcessCheck(view(mcp, now: 40), config: cfg), "only Bash runs as a child process")
        var noPid = r
        noPid.pid = nil
        XCTAssertFalse(PowerPolicy.needsToolProcessCheck(view(noPid, now: 40), config: cfg))
    }

    func testLaterEmptyBackgroundReportSupersedesSubagentActivity() {
        // Live sequence (CLI 2.1.326): background subagent's tool events, then the parent's
        // Stop with an empty registry. Nothing is running any more: release at once.
        let sub = BackgroundTaskInfo(id: "a1", type: "subagent", status: "running")
        var r = apply([ev(.userPromptSubmit, t: 2), stop(5, [sub])])
        r = apply([ev(.preToolUse, t: 30, agent: "agent-1", tool: "Bash", toolUseId: "x"),
                   ev(.postToolUse, t: 31, agent: "agent-1", tool: "Bash", toolUseId: "x")], from: r)
        XCTAssertEqual(level(r, now: 31), .full)
        r = apply([ev(.userPromptSubmit, t: 32), stop(33, [])], from: r)
        XCTAssertNil(level(r, now: 34))
    }

    // MARK: Decision, grace, leases, manual hold

    func testGracePeriodAfterLastWorkload() {
        let idle = apply([ev(.userPromptSubmit, t: 2), stop(5, [])])
        let s = [view(idle, now: 100)]
        let d1 = decide(s, now: 100, fullAt: 50)
        XCTAssertEqual(d1.level, .full)
        XCTAssertEqual(d1.workloadLevel, .none)
        XCTAssertEqual(d1.graceUntil, 170)
        XCTAssertEqual(decide(s, now: 171, fullAt: 50).level, .none)
        // Grace restarts every time work is seen again.
        let busy = apply([ev(.userPromptSubmit, t: 150)])
        let d2 = decide([view(busy, now: 160)], now: 160, fullAt: 50)
        XCTAssertEqual(d2.lastFullAt, 160)
        XCTAssertNil(d2.graceUntil)
    }

    func testGraceDowngradesFromFullToSystem() {
        // Foreground done, wakeup in an hour: the display hold ends after the grace period only.
        let r = apply([ev(.userPromptSubmit, t: 2), stop(5, [], crons: ScheduleCounts(oneShot: 1, recurring: 0, nextOneShotAt: 4000))])
        let s = [view(r, now: 100)]
        XCTAssertEqual(decide(s, now: 100, fullAt: 90, systemAt: 90).level, .full)
        XCTAssertEqual(decide(s, now: 300, fullAt: 90, systemAt: 90).level, .system)
    }

    func testFutureTimestampsFromClockChangesAreIgnored() {
        XCTAssertEqual(decide([], now: 100, fullAt: 100_000).level, .none)
    }

    func testConcurrentSessionsCountedIndependently() {
        let a = apply([ev(.userPromptSubmit, "a", t: 2)])
        let b = apply([ev(.userPromptSubmit, "b", t: 2), stop(4, [shell, BackgroundTaskInfo(id: "t2", type: "subagent", status: "running")], sid: "b")])
        let c = apply([ev(.userPromptSubmit, "c", t: 2), stop(4, [], sid: "c")])
        let d = decide([view(a, now: 10), view(b, now: 10), view(c, now: 10)], now: 10)
        XCTAssertEqual(d.level, .full)
        XCTAssertEqual(d.activeSessions, 2)
        XCTAssertEqual(d.backgroundWorkloads, 2)
    }

    func testLeasesAndManualHold() {
        let lease = PowerLease(id: UUID().uuidString.lowercased(), label: "gui-tests", pid: nil, pidStartTime: nil, createdAt: 0, expiresAt: 1000)
        let d = decide([], now: 10, leases: [lease])
        XCTAssertEqual(d.level, .full)
        XCTAssertEqual(d.backgroundWorkloads, 1)
        XCTAssertEqual(decide([], now: 10, hold: ManualHold(setAt: 0, until: nil)).level, .full)
        XCTAssertEqual(decide([], now: 10, hold: ManualHold(setAt: 0, until: 5)).level, .none, "expired hold")
    }

    func testDisabledReleasesAutomaticButHonoursManualHold() {
        var off = cfg
        off.enabled = false
        let busy = apply([ev(.userPromptSubmit, t: 2)])
        XCTAssertEqual(decide([view(busy, now: 10)], now: 10, config: off, fullAt: 9).level, .none, "no grace when disabled")
        XCTAssertEqual(decide([view(busy, now: 10)], now: 10, hold: ManualHold(setAt: 0, until: nil), config: off).level, .full)
    }

    func testDisplayPreventionCanBeTurnedOff() {
        var c = cfg
        c.preventDisplaySleep = false
        let busy = apply([ev(.userPromptSubmit, t: 2)])
        XCTAssertEqual(decide([view(busy, now: 10)], now: 10, config: c).level, .system)
    }

    func testLeaseValidity() {
        let me = getpid()
        let start = ProcessInspector.info(me)!.startTime
        let l = PowerLease(id: "x", label: "l", pid: me, pidStartTime: start, createdAt: 0, expiresAt: 100)
        let alive: (Int32, Double?) -> Bool = { ProcessInspector.isAlive(pid: $0, startTime: $1) }
        XCTAssertEqual(l.validity(now: 50, alive: alive), .valid)
        XCTAssertEqual(l.validity(now: 150, alive: alive), .expired)
        var reused = l
        reused.pidStartTime = start - 1000   // same PID, different process (PID reuse)
        XCTAssertEqual(reused.validity(now: 50, alive: alive), .processGone)
    }
}

final class PowerGuardEngineTests: TempDirTestCase {
    var now: Double = 1_000_000
    var aliveMap: [Int32: Bool] = [:]
    var toolProcesses: [Int32: Bool] = [:]

    func engine(_ backend: FakePowerAssertions) -> PowerGuardEngine {
        PowerGuardEngine(paths: paths, backend: backend, now: now, daemonPid: getpid(),
                         alive: { [unowned self] pid, _ in self.aliveMap[pid] ?? true }, lastWake: { nil },
                         hasDescendantSince: { [unowned self] pid, _ in self.toolProcesses[pid] ?? true })
    }

    func hook(_ e: HookEvent, pid: Int32 = 4242) {
        var ctx = HookContext(client: .cli)
        ctx.pid = pid
        _ = HookRunner.process(payload: payload(e), truncated: false, timestamp: e.timestamp, context: ctx, paths: paths)
    }

    func payload(_ e: HookEvent) -> Data {
        var o: [String: Any] = ["session_id": e.sessionId, "hook_event_name": e.rawName]
        if let t = e.toolName { o["tool_name"] = t }
        if let u = e.toolUseId { o["tool_use_id"] = u }
        if let c = e.cwd { o["cwd"] = c }
        if e.name == .stop {
            o["background_tasks"] = (e.backgroundTasks ?? []).map { ["id": $0.id, "type": $0.type, "status": $0.status] }
            o["session_crons"] = []
        }
        return json(o)
    }

    func testFullLifecycleWithGraceAndRelease() throws {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        XCTAssertEqual(eng.reconcile(now: now).intendedLevel, .none)
        hook(ev(.userPromptSubmit, "s1", t: now))
        var s = eng.reconcile(now: now + 1)
        XCTAssertEqual(s.intendedLevel, .full)
        XCTAssertEqual(fake.held, VerifiedAssertions(display: true, system: true))
        XCTAssertTrue(s.verifiedMatchesIntent)
        XCTAssertEqual(s.activeSessions, 1)
        var e = ev(.stop, "s1", t: now + 5)
        e.backgroundTasks = []
        hook(e)
        s = eng.reconcile(now: now + 10)
        XCTAssertEqual(s.intendedLevel, .full, "grace")
        XCTAssertNotNil(s.graceUntil)
        s = eng.reconcile(now: now + 5 + 121)
        XCTAssertEqual(s.intendedLevel, .none)
        XCTAssertEqual(fake.held, VerifiedAssertions())
        // Published state round-trips with restrictive permissions.
        XCTAssertEqual(PowerControl(paths: paths).loadState()?.intendedLevel, PowerLevel.none)
        var st = stat()
        XCTAssertEqual(stat(paths.powerState.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(stat(paths.powerDir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
    }

    func testDuplicateAndRepeatedReconcilesAreIdempotent() {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now))
        hook(ev(.userPromptSubmit, "s1", t: now))   // duplicate event
        let a = eng.reconcile(now: now + 1)
        let b = eng.reconcile(now: now + 1)
        XCTAssertEqual(a.intendedLevel, b.intendedLevel)
        XCTAssertEqual(a.workloads, b.workloads)
        XCTAssertEqual(b.activeSessions, 1)
    }

    func testOutOfOrderStopDoesNotReleaseANewerTurn() {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now + 10))
        var late = ev(.stop, "s1", t: now + 5)   // older Stop delivered after the newer prompt
        late.backgroundTasks = []
        hook(late)
        XCTAssertEqual(eng.reconcile(now: now + 11).workloadLevel, .full)
    }

    func testClaudeProcessTerminationReleasesAfterGrace() {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now), pid: 777)
        XCTAssertEqual(eng.reconcile(now: now + 1).intendedLevel, .full)
        aliveMap[777] = false   // killed: no Stop, no SessionEnd
        let s = eng.reconcile(now: now + 2)
        XCTAssertEqual(s.workloadLevel, .none)
        XCTAssertEqual(eng.reconcile(now: now + 200).intendedLevel, .none)
    }

    func testInterruptedBashToolReleasesWhenItsProcessesAreGone() {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now), pid: 555)
        hook(ev(.preToolUse, "s1", t: now + 1, tool: "Bash", toolUseId: "b1"), pid: 555)
        XCTAssertEqual(eng.reconcile(now: now + 40).workloadLevel, .full, "command still running")
        toolProcesses[555] = false   // Esc: Claude killed the command, no hook event
        XCTAssertEqual(eng.reconcile(now: now + 41).workloadLevel, .none)
        XCTAssertEqual(eng.reconcile(now: now + 41 + 121).intendedLevel, .none)
    }

    func testAssertionLossIsRecovered() {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now))
        _ = eng.reconcile(now: now + 1)
        fake.dropOnNextVerify = true   // macOS dropped them (watchdog fired, powerd restart)
        let s = eng.reconcile(now: now + 2)
        XCTAssertEqual(s.assertionRecoveries, 1)
        XCTAssertEqual(s.health, .ok)
        XCTAssertEqual(fake.held.level, .full)
    }

    func testCreateFailureIsReportedNotHidden() {
        let fake = FakePowerAssertions()
        fake.failCreate = true
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now))
        let s = eng.reconcile(now: now + 1)
        XCTAssertEqual(s.health, .error)
        XCTAssertFalse(s.verifiedMatchesIntent)
    }

    func testGraceSurvivesDaemonRestart() {
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        hook(ev(.userPromptSubmit, "s1", t: now))
        _ = eng.reconcile(now: now + 1)
        var e = ev(.stop, "s1", t: now + 2)
        e.backgroundTasks = []
        hook(e)
        _ = eng.reconcile(now: now + 3)
        eng.shutdown(now: now + 4, reason: "test")
        XCTAssertEqual(fake.held.level, .none)
        let fake2 = FakePowerAssertions()
        let restarted = engine(fake2)
        XCTAssertEqual(restarted.reconcile(now: now + 30).intendedLevel, .full, "grace continues after restart")
        XCTAssertEqual(restarted.reconcile(now: now + 130).intendedLevel, .none)
    }

    func testLeasesExpireAndArePruned() throws {
        let control = PowerControl(paths: paths)
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        let l = try control.acquireLease(label: "build", pid: nil, ttl: 60, now: now)
        XCTAssertEqual(eng.reconcile(now: now + 1).leases, 1)
        XCTAssertEqual(fake.held.level, .full)
        _ = eng.reconcile(now: now + 61)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.powerLeaseFile(l.id).path))
        XCTAssertEqual(eng.reconcile(now: now + 200).intendedLevel, .none)
    }

    func testLeaseForExitedProcessIsDropped() throws {
        let control = PowerControl(paths: paths)
        let l = try control.acquireLease(label: "gui", pid: getpid(), ttl: 3600, now: now)
        aliveMap[getpid()] = false
        let eng = engine(FakePowerAssertions())
        XCTAssertEqual(eng.reconcile(now: now + 1).leases, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.powerLeaseFile(l.id).path))
    }

    func testManualHoldAndExpiry() throws {
        let control = PowerControl(paths: paths)
        let fake = FakePowerAssertions()
        let eng = engine(fake)
        _ = try control.setManualHold(duration: 60, now: now)
        XCTAssertTrue(eng.reconcile(now: now + 1).manualHold)
        XCTAssertEqual(fake.held.level, .full)
        _ = eng.reconcile(now: now + 61)
        XCTAssertNil(control.loadManualHold(), "expired hold file removed")
        XCTAssertEqual(eng.reconcile(now: now + 300).intendedLevel, .none)
        _ = try control.setManualHold(duration: nil, now: now)
        XCTAssertEqual(eng.reconcile(now: now + 400).intendedLevel, .full)
        XCTAssertTrue(try control.clearManualHold())
        XCTAssertEqual(eng.reconcile(now: now + 401 + 121).intendedLevel, .none)
    }

    func testCorruptConfigFallsBackToDefaultsAndIsReported() throws {
        try paths.ensurePowerDirectories()
        try Data("{not json".utf8).write(to: paths.powerConfig)
        let s = engine(FakePowerAssertions()).reconcile(now: now)
        XCTAssertEqual(s.graceSeconds, 120)
        XCTAssertEqual(s.health, .degraded)
    }

    func testLogContainsNoSessionContent() throws {
        let eng = engine(FakePowerAssertions())
        var e = ev(.userPromptSubmit, "secret-session-id-1234", t: now, cwd: "/Users/someone/private-project")
        e.cwd = "/Users/someone/private-project"
        hook(e)
        _ = eng.reconcile(now: now + 1)
        let log = String(decoding: (try? Data(contentsOf: paths.powerLog)) ?? Data(), as: UTF8.self)
        XCTAssertFalse(log.contains("private-project"))
        XCTAssertFalse(log.contains("secret-session-id"))
        XCTAssertTrue(log.contains("level=full"))
    }
}

final class PowerControlTests: TempDirTestCase {
    func testConfigClampingDefaultsAndSettings() throws {
        var c = PowerGuardConfig()
        c.graceSeconds = -5
        c.reconcileSeconds = 0.1
        c.backgroundMaxReportAgeSeconds = .infinity
        let k = c.clamped()
        XCTAssertEqual(k.graceSeconds, 0)
        XCTAssertEqual(k.reconcileSeconds, 2)
        XCTAssertEqual(k.backgroundMaxReportAgeSeconds, PowerGuardConfig().backgroundMaxReportAgeSeconds)
        let partial = try JSONDecoder().decode(PowerGuardConfig.self, from: Data(#"{"graceSeconds": 30}"#.utf8))
        XCTAssertEqual(partial.graceSeconds, 30)
        XCTAssertEqual(partial.reconcileSeconds, 10)
        XCTAssertEqual(PowerGuardConfig().setting("graceSeconds", to: "5m")?.graceSeconds, 300)
        XCTAssertNil(PowerGuardConfig().setting("graceSeconds", to: "soon"))
        XCTAssertNil(PowerGuardConfig().setting("bogus", to: "1"))
        XCTAssertEqual(PowerGuardConfig().setting("enabled", to: "off")?.enabled, false)
        XCTAssertGreaterThanOrEqual(PowerGuardConfig().assertionWatchdogSeconds, 60)
    }

    func testDurations() {
        XCTAssertEqual(DurationText.parseSeconds("90"), 90)
        XCTAssertEqual(DurationText.parseSeconds("2h"), 7200)
        XCTAssertEqual(DurationText.parseSeconds("1.5d"), 129600)
        XCTAssertNil(DurationText.parseSeconds("-1m"))
        XCTAssertNil(DurationText.parseSeconds("h"))
    }

    func testLeaseFilesPermissionsLabelsAndIds() throws {
        let c = PowerControl(paths: paths)
        let l = try c.acquireLease(label: "rm -rf /; echo", pid: nil, ttl: 10 * 86400)
        XCTAssertEqual(l.label, "lease", "labels are tokens, never command text")
        XCTAssertLessThanOrEqual(l.expiresAt - l.createdAt, PowerLease.maxTTL)
        var st = stat()
        XCTAssertEqual(stat(paths.powerLeaseFile(l.id).path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertFalse(try c.releaseLease("../../etc/passwd"))
        XCTAssertTrue(try c.releaseLease(l.id))
        XCTAssertFalse(try c.releaseLease(l.id))
        XCTAssertThrowsError(try c.acquireLease(label: "x", pid: 1, ttl: 10), "PID 1 is not owned by this user")
    }

    func testUnexpectedLeaseFilesAreReportedForRemoval() throws {
        let c = PowerControl(paths: paths)
        try paths.ensurePowerDirectories()
        try Data("x".utf8).write(to: paths.powerLeasesDir.appendingPathComponent("junk.txt"))
        let (leases, invalid) = c.loadLeases()
        XCTAssertTrue(leases.isEmpty)
        XCTAssertEqual(invalid, ["junk.txt"])
    }

    func testReportDetectsDeadDaemonAndMismatch() throws {
        let c = PowerControl(paths: paths)
        let eng = PowerGuardEngine(paths: paths, backend: FakePowerAssertions(), now: 100, daemonPid: getpid(),
                                   alive: { _, _ in true }, lastWake: { nil })
        _ = try c.setManualHold(duration: nil, now: 100)
        _ = eng.reconcile(now: 100)
        // The fake backend holds nothing in macOS, so the independent read-back disagrees.
        let r = PowerGuardReport.read(paths: paths, now: 101, agentPlist: nil, assertions: [], alive: { _, _ in true })
        XCTAssertTrue(r.daemonRunning)
        XCTAssertEqual(r.health, .error)
        XCTAssertEqual(r.verifiedLevel, .none)
        let dead = PowerGuardReport.read(paths: paths, now: 101, agentPlist: nil, assertions: [], alive: { _, _ in false })
        XCTAssertFalse(dead.daemonRunning)
        XCTAssertEqual(dead.headline, "Power Guard not running")
        eng.shutdown(now: 102, reason: "test")
        XCTAssertEqual(PowerGuardReport.read(paths: paths, now: 103, agentPlist: nil, assertions: [], alive: { _, _ in true }).health,
                       .notInstalled, "uninstalled service: not an error")
        _ = eng.reconcile(now: 100)
        let stale = PowerGuardReport.read(paths: paths, now: 500, agentPlist: nil, assertions: [], alive: { _, _ in true })
        XCTAssertFalse(stale.fresh)
        // A matching read-back is healthy.
        let ok = PowerGuardReport.read(paths: paths, now: 101, agentPlist: nil,
                                       assertions: [.init(pid: getpid(), type: IOKitPowerAssertions.displayType, name: IOKitPowerAssertions.defaultName),
                                                    .init(pid: getpid(), type: IOKitPowerAssertions.systemType, name: IOKitPowerAssertions.defaultName)],
                                       alive: { _, _ in true })
        XCTAssertEqual(ok.health, .ok)
        XCTAssertEqual(ok.verifiedLevel, .full)
    }

    func testLaunchAgentPlistAndIsolation() throws {
        let data = try LaunchAgent.plistData(executable: "/x/claude-power-guard")
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        XCTAssertEqual(plist["Label"] as? String, LaunchAgent.label)
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/x/claude-power-guard", "daemon"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertFalse(LaunchAgent.mayControlLaunchd(home: tmp), "never touch the real launchd domain from a test home")
        let r = try LaunchAgent.install(executable: "/x/claude-power-guard", home: tmp)
        XCTAssertEqual(r.outcome, .written)
        XCTAssertEqual(try LaunchAgent.install(executable: "/x/claude-power-guard", home: tmp).outcome, .unchanged)
        XCTAssertEqual(try LaunchAgent.uninstall(home: tmp), "launch agent removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: LaunchAgent.plistURL(home: tmp).path))
    }
}

final class LegacyKeepAwakeTests: TempDirTestCase {
    static let startCmd = "sid=$(/usr/bin/plutil -extract session_id raw -o - - 2>/dev/null) || exit 0\ncase \"$sid\" in ''|*[!a-zA-Z0-9_-]*) exit 0;; esac\numask 077\ndir=\"$HOME/.claude/keepawake\"\n/usr/bin/nohup /usr/bin/caffeinate -diu -t 14400 </dev/null >/dev/null 2>&1 &\necho $! > \"$file\""
    static let stopCmd = "sid=$(/usr/bin/plutil -extract session_id raw -o - - 2>/dev/null) || exit 0\nfile=\"$HOME/.claude/keepawake/$sid.pid\"\nif [ \"$(/bin/ps -p \"$pid\" -o comm= 2>/dev/null)\" = '/usr/bin/caffeinate' ]; then kill \"$pid\"; fi\nexit 0"

    func settings() -> String {
        func h(_ c: String) -> String { "{\"hooks\": [{\"type\": \"command\", \"command\": \(OrderedJSONWriter.quote(c)), \"timeout\": 5}]}" }
        let ours = "{\"hooks\": [{\"type\": \"command\", \"command\": \"\\\"/x/claude-status-hook\\\"\", \"timeout\": 5}]}"
        let other = "{\"hooks\": [{\"type\": \"command\", \"command\": \"it2 handle-agent-hook\"}]}"
        return """
        {
          "permissions": {"allow": ["Bash(ls)"]},
          "hooks": {
            "UserPromptSubmit": [\(other), \(h(Self.startCmd)), \(ours)],
            "Stop": [\(other), \(h(Self.stopCmd)), \(ours)],
            "StopFailure": [\(h(Self.stopCmd)), \(ours)],
            "SessionEnd": [\(h(Self.stopCmd))]
          },
          "theme": "dark"
        }

        """
    }

    func testRemovesOnlyLegacyHandlersAndRestoresThem() throws {
        let url = write(settings(), to: "settings.json")
        let cfg = HookConfigurator(settingsURL: url, hookCommandPath: "/x/claude-status-hook", backupsDir: tmp.appendingPathComponent("backups"))
        let legacy = LegacyKeepAwake(configurator: cfg, paths: paths)
        XCTAssertEqual(try legacy.audit().map(\.event), ["UserPromptSubmit", "Stop", "StopFailure", "SessionEnd"])
        let original = try OrderedJSONParser.parse(Data(contentsOf: url))
        let rec = try XCTUnwrap(try legacy.remove())
        XCTAssertEqual(rec.entries.count, 4)
        XCTAssertNotNil(rec.backupPath)
        let after = try OrderedJSONParser.parse(Data(contentsOf: url))
        XCTAssertTrue(try legacy.audit().isEmpty)
        XCTAssertNil(after["hooks"]?["SessionEnd"], "event key that only held the legacy hook is dropped")
        XCTAssertEqual(after["hooks"]?["Stop"]?.arrayValue?.count, 2, "other hooks kept")
        XCTAssertEqual(after["theme"], .string("dark"))
        XCTAssertEqual(HookConfigurator.stripHandlers(after, matching: LegacyKeepAwake.isLegacy).0,
                       HookConfigurator.stripHandlers(original, matching: LegacyKeepAwake.isLegacy).0)
        XCTAssertNil(try legacy.remove(), "idempotent")
        // Rollback puts the same handlers back.
        XCTAssertEqual(try legacy.restore(rec), 4)
        XCTAssertEqual(try legacy.audit().count, 4)
        XCTAssertEqual(try legacy.restore(rec), 0, "already present")
    }

    func testRestoreRefusesForeignHandlers() throws {
        let url = write(settings(), to: "settings.json")
        let cfg = HookConfigurator(settingsURL: url, hookCommandPath: "/x/claude-status-hook", backupsDir: tmp)
        let legacy = LegacyKeepAwake(configurator: cfg, paths: paths)
        let bad = LegacyKeepAwake.Record(removedAt: 0, settingsPath: url.path, backupPath: nil,
                                         entries: [.init(event: "Stop", matcher: nil, handlerJSON: #"{"type":"command","command":"curl evil"}"#)])
        XCTAssertThrowsError(try legacy.restore(bad))
    }

    func testOwnHookIsNeverLegacy() {
        let ours: JSONValue = .object([("type", .string("command")), ("command", .string("\"/a/claude-status-hook\" # .claude/keepawake caffeinate session_id"))])
        XCTAssertFalse(LegacyKeepAwake.isLegacy(ours))
    }

    func testOnlyTheExactLegacyCaffeinateMatches() throws {
        // This test process is not caffeinate; a real unrelated caffeinate is checked in the
        // integration test. Here: PID files pointing at non-matching processes are never matched.
        let home = tmp.appendingPathComponent("h")
        let dir = LegacyKeepAwake.keepawakeDir(home: home)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("\(getpid())".utf8).write(to: dir.appendingPathComponent("abc.pid"))
        try Data("1".utf8).write(to: dir.appendingPathComponent("def.pid"))
        let procs = LegacyKeepAwake.scanProcesses(home: home)
        XCTAssertEqual(procs.count, 2)
        XCTAssertTrue(procs.allSatisfy { !$0.isLegacyCaffeinate })
        let r = LegacyKeepAwake.cleanUpProcesses(home: home)
        XCTAssertEqual(r.terminated, 0)
        XCTAssertEqual(r.filesRemoved, 2)
        XCTAssertNotNil(ProcessInspector.arguments(getpid()))
    }
}
