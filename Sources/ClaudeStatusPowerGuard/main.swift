import ClaudeStatusCore
import Darwin
import Foundation

// claude-power-guard: keeps the Mac (and its display) from idle-sleeping while local Claude
// Code work is running, using the Claude Status session store as its source of truth.
// `daemon` runs under launchd; every other command is a control or inspection command.

let usage = """
usage: claude-power-guard <command> [options]

  status [--json]            Power Guard state, workloads and assertion verification
  verify                     Exit 0 only if macOS reports exactly the intended assertions
  hold [--for DURATION | --until-released]
                             Manual keep-awake override (default --for 1h)
  release                    End the manual hold (automatic management continues)
  enable | disable           Turn automatic (workload-driven) management on or off
  config show | set KEY VALUE | reset
  lease acquire --label L [--pid PID] [--ttl DURATION]
                             Register work Claude Code does not report; prints the lease id.
                             With --pid the lease ends when that process exits.
  lease release ID | lease list
  run [--label L] [--ttl DURATION] -- COMMAND [ARGS...]
                             Run COMMAND holding a lease for exactly its lifetime
  daemon                     Run the service (started by launchd; not for interactive use)
  version

DURATION: 90s, 30m, 4h, 2d (plain numbers are seconds).
State: ~/Library/Application Support/ClaudeStatus/power (CLAUDE_STATUS_HOME overrides, tests only).
"""

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { FileHandle.standardError.write(Data(usage.utf8)); exit(64) }
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }
func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8)); exit(code)
}
func warnIfNotRunning(_ paths: StatusPaths) {
    let r = PowerGuardReport.read(paths: paths)
    if !r.daemonRunning {
        FileHandle.standardError.write(Data("warning: the Power Guard service is not running; the change takes effect when it starts\n".utf8))
    }
}

let env = ProcessInfo.processInfo.environment
let paths = StatusPaths.fromEnvironment(env)
let control = PowerControl(paths: paths)

/// A test instance (CLAUDE_STATUS_HOME set) may use a distinct assertion name so it can be
/// told apart from the real service in `pmset -g assertions`.
func assertionName() -> String {
    if env["CLAUDE_STATUS_HOME"] != nil, let n = env["CLAUDE_POWER_GUARD_ASSERTION_NAME"],
       n.hasPrefix(IOKitPowerAssertions.defaultName), n.count <= 64,
       n.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) {
        return n
    }
    return IOKitPowerAssertions.defaultName
}

// MARK: - Daemon

final class Daemon {
    let engine: PowerGuardEngine
    let queue = DispatchQueue.main
    var timer: DispatchSourceTimer?
    var timerInterval: Double = 0
    var watchers: [URL: DispatchSourceFileSystemObject] = [:]
    var signals: [DispatchSourceSignal] = []
    var pending = false
    let executable: String?
    let executableIdentity: String?

    init() {
        engine = PowerGuardEngine(paths: paths, backend: IOKitPowerAssertions(name: assertionName()))
        executable = Bundle.main.executablePath
        executableIdentity = executable.flatMap(Daemon.identity)
    }

    static func identity(_ path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec)"
    }

    func watch(_ url: URL) {
        if let old = watchers[url] { old.cancel() }
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { watchers[url] = nil; return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if src.data.contains(.delete) || src.data.contains(.rename) { self.watch(url) }
            self.scheduleReconcile()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watchers[url] = src
    }

    func watchAll() {
        try? paths.ensurePowerDirectories()
        for u in [paths.sessionsDir, paths.powerDir, paths.powerLeasesDir] where watchers[u] == nil { watch(u) }
    }

    /// Hook writes arrive in bursts (every tool call); coalesce them.
    func scheduleReconcile() {
        guard !pending else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.pending = false
            self?.reconcile()
        }
    }

    func reconcile() {
        let s = engine.reconcile()
        if s.reconcileSeconds != timerInterval { armTimer(s.reconcileSeconds) }
    }

    func armTimer(_ interval: Double) {
        timer?.cancel()
        timerInterval = interval
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func tick() {
        // The installed helper was replaced (upgrade): exit cleanly so launchd starts the new one.
        if let exe = executable, let id = executableIdentity, let now = Daemon.identity(exe), now != id {
            engine.shutdown(reason: "executable-updated")
            exit(0)
        }
        watchAll()   // re-arm watchers for directories that were missing or replaced
        reconcile()
    }

    func stop(_ reason: String) -> Never {
        engine.shutdown(reason: reason)
        exit(0)
    }

    func run() -> Never {
        for (sig, name) in [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT")] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            s.setEventHandler { [weak self] in self?.stop(name) }
            s.resume()
            signals.append(s)
        }
        signal(SIGHUP, SIG_IGN)
        let hup = DispatchSource.makeSignalSource(signal: SIGHUP, queue: queue)
        hup.setEventHandler { [weak self] in self?.reconcile() }
        hup.resume()
        signals.append(hup)
        signal(SIGPIPE, SIG_IGN)

        watchAll()
        let first = engine.reconcile()
        armTimer(first.reconcileSeconds)
        let iso = ISO8601DateFormatter().string(from: Date())
        DiagnosticsLog(url: paths.powerLog).append("\(iso) started version=\(ClaudeStatusVersion.current) pid=\(getpid()) interval=\(Int(first.reconcileSeconds))s grace=\(Int(first.graceSeconds))s")
        dispatchMain()
    }
}

var daemonLockFD: Int32 = -1
var runningDaemon: Daemon?

/// Single instance per state root: a second daemon waits for the first to exit.
func acquireDaemonLock() -> Int32 {
    do { try paths.ensurePowerDirectories() } catch { fail("cannot create state directory: \(error)") }
    let fd = open(paths.powerDaemonLock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { fail("cannot open daemon lock: errno \(errno)") }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let iso = ISO8601DateFormatter().string(from: Date())
        DiagnosticsLog(url: paths.powerLog).append("\(iso) waiting: another Power Guard instance holds the lock")
        while flock(fd, LOCK_EX) != 0 { if errno != EINTR { fail("daemon lock: errno \(errno)") } }
    }
    return fd
}

// MARK: - Commands

func printStatus(json: Bool) -> Int32 {
    let r = PowerGuardReport.read(paths: paths)
    if json {
        var obj: [String: Any] = [
            "health": r.health.rawValue, "agentInstalled": r.agentInstalled, "daemonRunning": r.daemonRunning,
            "fresh": r.fresh, "intendedLevel": r.intendedLevel.rawValue, "verifiedLevel": r.verifiedLevel.rawValue,
            "problems": r.problems, "headline": r.headline,
        ]
        if let s = r.state, let d = try? JSONEncoder().encode(s), let o = try? JSONSerialization.jsonObject(with: d) {
            obj["state"] = o
        }
        if let g = r.graceRemaining { obj["graceRemainingSeconds"] = Int(g.rounded()) }
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        print(String(decoding: data, as: UTF8.self))
    } else {
        print(r.diagnostics())
    }
    switch r.health {
    case .ok, .warning: return 0
    case .error: return 1
    case .notInstalled: return 3
    }
}

func runWithLease() -> Never {
    guard let sep = args.firstIndex(of: "--"), sep + 1 < args.count else { fail("usage: claude-power-guard run [--label L] [--ttl D] -- COMMAND [ARGS...]", code: 64) }
    let cmd = Array(args[(sep + 1)...])
    let before = Array(args[..<sep])
    func opt(_ n: String) -> String? { before.firstIndex(of: n).flatMap { $0 + 1 < before.count ? before[$0 + 1] : nil } }
    let ttl = opt("--ttl").map { DurationText.parseSeconds($0) ?? -1 } ?? 24 * 3600
    guard ttl > 0 else { fail("invalid --ttl", code: 64) }
    let label = opt("--label") ?? (cmd[0] as NSString).lastPathComponent
    let lease: PowerLease
    do { lease = try control.acquireLease(label: label, pid: getpid(), ttl: ttl) } catch { fail("could not register lease: \(error)") }
    warnIfNotRunning(paths)

    var pid: pid_t = 0
    let cargs: [UnsafeMutablePointer<CChar>?] = cmd.map { strdup($0) } + [nil]
    defer { for p in cargs { free(p) } }
    let rc = posix_spawnp(&pid, cmd[0], nil, nil, cargs, environ)
    guard rc == 0 else {
        _ = try? control.releaseLease(lease.id)
        fail("cannot run \(cmd[0]): \(String(cString: strerror(rc)))", code: 127)
    }
    // Forward termination requests to the child; Ctrl-C reaches it through the process group.
    for sig in [SIGTERM, SIGHUP, SIGINT] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
        s.setEventHandler { if sig != SIGINT { kill(pid, sig) } }
        s.resume()
        _ = Unmanaged.passRetained(s as AnyObject)
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 { if errno != EINTR { break } }
    _ = try? control.releaseLease(lease.id)
    let low = status & 0x7f
    if low == 0 { exit((status >> 8) & 0xff) }
    exit(128 + low)
}

switch command {
case "daemon":
    daemonLockFD = acquireDaemonLock()   // held for the life of the process
    runningDaemon = Daemon()
    runningDaemon?.run()

case "status":
    exit(printStatus(json: flag("--json")))

case "verify":
    let r = PowerGuardReport.read(paths: paths)
    let intended = r.state?.intendedLevel.rawValue ?? "unknown"
    print("intended: \(intended) · verified by macOS: \(r.verifiedLevel.rawValue) (display=\(r.independentlyVerified.display) system=\(r.independentlyVerified.system)) · daemon running: \(r.daemonRunning)")
    exit(r.daemonRunning && r.fresh && r.state.map { $0.intendedLevel == r.verifiedLevel } == true ? 0 : 1)

case "hold":
    var duration: Double? = 3600
    if flag("--until-released") { duration = nil }
    if let f = option("--for") {
        guard let d = DurationText.parseSeconds(f), d > 0 else { fail("invalid --for duration", code: 64) }
        duration = d
    }
    do {
        let h = try control.setManualHold(duration: duration)
        print(h.until.map { "Manual hold until \(Format.timeOfDay($0))." } ?? "Manual hold until released (claude-power-guard release).")
        warnIfNotRunning(paths)
    } catch { fail("\(error)") }

case "release":
    do { print(try control.clearManualHold() ? "Manual hold released." : "No manual hold was set.") } catch { fail("\(error)") }

case "enable", "disable":
    do {
        let c = try control.updateConfig { $0.enabled = command == "enable" }
        print("Automatic power management \(c.enabled ? "enabled" : "disabled").")
        warnIfNotRunning(paths)
    } catch { fail("\(error)") }

case "config":
    let sub = args.first ?? "show"
    switch sub {
    case "show":
        let (c, problem) = control.loadConfig()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: (try? enc.encode(c)) ?? Data(), as: UTF8.self))
        if let p = problem { FileHandle.standardError.write(Data("warning: \(p)\n".utf8)) }
    case "set":
        guard args.count >= 3 else { fail("usage: config set KEY VALUE (keys: \(PowerGuardConfig.settableKeys.joined(separator: ", ")))", code: 64) }
        let key = args[1], value = args[2]
        guard control.loadConfig().config.setting(key, to: value) != nil else { fail("unknown key or invalid value: \(key)", code: 64) }
        do {
            let c = try control.updateConfig { $0 = $0.setting(key, to: value) ?? $0 }
            print("\(key) set. Effective: enabled=\(c.enabled) graceSeconds=\(Int(c.graceSeconds)) reconcileSeconds=\(Int(c.reconcileSeconds)) preventDisplaySleep=\(c.preventDisplaySleep)")
        } catch { fail("\(error)") }
    case "reset":
        do { try control.saveConfig(PowerGuardConfig()); print("Configuration reset to defaults.") } catch { fail("\(error)") }
    default:
        fail("usage: config show | set KEY VALUE | reset", code: 64)
    }

case "lease":
    let sub = args.first ?? ""
    switch sub {
    case "acquire":
        let label = option("--label") ?? "lease"
        let ttl = option("--ttl").map { DurationText.parseSeconds($0) ?? -1 } ?? PowerLease.defaultTTL
        guard ttl > 0 else { fail("invalid --ttl", code: 64) }
        var pid: Int32? = nil
        if let p = option("--pid") { guard let v = Int32(p), v > 1 else { fail("invalid --pid", code: 64) }; pid = v }
        do {
            let l = try control.acquireLease(label: label, pid: pid, ttl: ttl)
            print(l.id)
            warnIfNotRunning(paths)
        } catch { fail("\(error)") }
    case "release":
        guard args.count >= 2 else { fail("usage: lease release ID", code: 64) }
        do { print(try control.releaseLease(args[1]) ? "Lease released." : "No such lease.") } catch { fail("\(error)") }
    case "list":
        let now = Date().timeIntervalSince1970
        let leases = control.loadLeases().leases
        if leases.isEmpty { print("No leases.") }
        for l in leases {
            let v = l.validity(now: now) { ProcessInspector.isAlive(pid: $0, startTime: $1) }
            print("\(l.id)  \(l.label)  pid=\(l.pid.map(String.init) ?? "-")  expires \(Format.timeOfDay(l.expiresAt))  \(v.rawValue)")
        }
    default:
        fail("usage: lease acquire|release|list", code: 64)
    }

case "run":
    runWithLease()

case "version", "--version":
    print("claude-power-guard \(ClaudeStatusVersion.current)")

default:
    FileHandle.standardError.write(Data(usage.utf8))
    exit(64)
}
