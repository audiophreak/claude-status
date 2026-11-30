import Darwin
import Foundation

// Claude Power Guard: on-disk configuration, manual hold, leases and published state.
//
// Everything lives under `<state root>/power` (mode 0700); every file is written atomically
// with mode 0600 and read with O_NOFOLLOW and a size bound. There is no socket or other IPC
// endpoint: control commands write files, the daemon watches the directory.

extension StatusPaths {
    public var powerDir: URL { root.appendingPathComponent("power", isDirectory: true) }
    public var powerConfig: URL { powerDir.appendingPathComponent("config.json") }
    /// Published daemon state. In its own directory so the daemon's directory watcher on
    /// `power/` never wakes itself up with its own writes.
    public var powerStatusDir: URL { powerDir.appendingPathComponent("status", isDirectory: true) }
    public var powerState: URL { powerStatusDir.appendingPathComponent("state.json") }
    public var powerManualHold: URL { powerDir.appendingPathComponent("manual-hold.json") }
    public var powerLeasesDir: URL { powerDir.appendingPathComponent("leases", isDirectory: true) }
    public var powerControlLock: URL { powerDir.appendingPathComponent(".control.lock") }
    public var powerDaemonLock: URL { powerDir.appendingPathComponent(".daemon.lock") }
    public var powerLog: URL { logsDir.appendingPathComponent("power-guard.log") }
    public var powerGuardExecutable: URL { binDir.appendingPathComponent("claude-power-guard") }

    public func powerLeaseFile(_ id: String) -> URL { powerLeasesDir.appendingPathComponent("\(id).json") }

    /// Create `power/`, `power/leases/` and `power/status/` (0700) and tighten their mode if they already exist.
    public func ensurePowerDirectories() throws {
        try ensureDirectories()
        let fm = FileManager.default
        for dir in [powerDir, powerLeasesDir, powerStatusDir] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            var st = stat()
            if lstat(dir.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFDIR else { throw StoreError.io("\(dir.lastPathComponent) is not a directory") }
                if st.st_mode & 0o077 != 0 { _ = chmod(dir.path, 0o700) }
            }
        }
    }
}

/// Tunables. Every field is optional on disk; missing fields take the defaults below and
/// out-of-range values are clamped (`clamped()`), so a hand-edited file can never disable
/// the safety bounds.
public struct PowerGuardConfig: Codable, Equatable, Sendable {
    public static let schema = 1
    public var schemaVersion = PowerGuardConfig.schema
    /// Automatic (workload-driven) power management. Manual holds work either way.
    public var enabled = true
    /// Keep holding this long after the last workload ends.
    public var graceSeconds: Double = 120
    /// Periodic reconciliation (hook events also trigger one immediately).
    public var reconcileSeconds: Double = 10
    /// Prevent idle display sleep (and with it the screen saver / idle lock) for workloads.
    /// When false only idle *system* sleep is prevented.
    public var preventDisplaySleep = true
    /// Hold while a session only waits for the user (approval, question). Off by default:
    /// nothing executes, and an unattended unlocked screen is a physical-security risk.
    public var holdWhileWaiting = false
    /// A one-shot wakeup due within this many seconds holds the display too.
    public var wakeupLeadSeconds: Double = 600
    /// A wakeup due later than the lead but within this horizon holds only system sleep, so
    /// the Mac is awake when it fires without keeping the display on; beyond it, nothing.
    public var wakeupSystemHoldHorizonSeconds: Double = 6 * 3600
    /// An overdue wakeup keeps the hold this long past its due time.
    public var wakeupOverdueToleranceSeconds: Double = 900
    /// Background work last reported longer ago than this no longer holds (0 = no limit).
    /// Claude Code reports background tasks only at turn ends, so a forgotten server could
    /// otherwise keep the Mac awake indefinitely.
    public var backgroundMaxReportAgeSeconds: Double = 6 * 3600
    /// A turn that ended without the documented `background_tasks` field (metadata missing,
    /// not "none") holds this long after the turn ended.
    public var unreportedBackgroundHoldSeconds: Double = 900
    /// Subagent hook events after the main turn ended count as background work for this long.
    public var subagentActivityWindowSeconds: Double = 120
    /// Claude Code reports no event when Esc or Stop cancels a running tool. While only Bash
    /// tools are in flight and no hook event arrived for this long, the turn is treated as
    /// interrupted if the Claude process has no live descendant started during the turn
    /// (the command's shell is gone).
    public var interruptedToolSeconds: Double = 30

    public init() {}

    enum CodingKeys: String, CodingKey {
        case schemaVersion, enabled, graceSeconds, reconcileSeconds, preventDisplaySleep, holdWhileWaiting
        case wakeupLeadSeconds, wakeupSystemHoldHorizonSeconds, wakeupOverdueToleranceSeconds
        case backgroundMaxReportAgeSeconds, unreportedBackgroundHoldSeconds, subagentActivityWindowSeconds
        case interruptedToolSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PowerGuardConfig()
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? d.schemaVersion
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        graceSeconds = try c.decodeIfPresent(Double.self, forKey: .graceSeconds) ?? d.graceSeconds
        reconcileSeconds = try c.decodeIfPresent(Double.self, forKey: .reconcileSeconds) ?? d.reconcileSeconds
        preventDisplaySleep = try c.decodeIfPresent(Bool.self, forKey: .preventDisplaySleep) ?? d.preventDisplaySleep
        holdWhileWaiting = try c.decodeIfPresent(Bool.self, forKey: .holdWhileWaiting) ?? d.holdWhileWaiting
        wakeupLeadSeconds = try c.decodeIfPresent(Double.self, forKey: .wakeupLeadSeconds) ?? d.wakeupLeadSeconds
        wakeupSystemHoldHorizonSeconds = try c.decodeIfPresent(Double.self, forKey: .wakeupSystemHoldHorizonSeconds) ?? d.wakeupSystemHoldHorizonSeconds
        wakeupOverdueToleranceSeconds = try c.decodeIfPresent(Double.self, forKey: .wakeupOverdueToleranceSeconds) ?? d.wakeupOverdueToleranceSeconds
        backgroundMaxReportAgeSeconds = try c.decodeIfPresent(Double.self, forKey: .backgroundMaxReportAgeSeconds) ?? d.backgroundMaxReportAgeSeconds
        unreportedBackgroundHoldSeconds = try c.decodeIfPresent(Double.self, forKey: .unreportedBackgroundHoldSeconds) ?? d.unreportedBackgroundHoldSeconds
        subagentActivityWindowSeconds = try c.decodeIfPresent(Double.self, forKey: .subagentActivityWindowSeconds) ?? d.subagentActivityWindowSeconds
        interruptedToolSeconds = try c.decodeIfPresent(Double.self, forKey: .interruptedToolSeconds) ?? d.interruptedToolSeconds
    }

    static func clamp(_ v: Double, _ lo: Double, _ hi: Double, _ def: Double) -> Double {
        v.isFinite ? min(max(v, lo), hi) : def
    }

    /// Values forced into safe ranges.
    public func clamped() -> PowerGuardConfig {
        var c = self
        let d = PowerGuardConfig()
        c.graceSeconds = Self.clamp(graceSeconds, 0, 3600, d.graceSeconds)
        c.reconcileSeconds = Self.clamp(reconcileSeconds, 2, 300, d.reconcileSeconds)
        c.wakeupLeadSeconds = Self.clamp(wakeupLeadSeconds, 0, 3600, d.wakeupLeadSeconds)
        c.wakeupSystemHoldHorizonSeconds = Self.clamp(wakeupSystemHoldHorizonSeconds, 0, 7 * 86400, d.wakeupSystemHoldHorizonSeconds)
        c.wakeupOverdueToleranceSeconds = Self.clamp(wakeupOverdueToleranceSeconds, 0, 6 * 3600, d.wakeupOverdueToleranceSeconds)
        c.backgroundMaxReportAgeSeconds = Self.clamp(backgroundMaxReportAgeSeconds, 0, 30 * 86400, d.backgroundMaxReportAgeSeconds)
        c.unreportedBackgroundHoldSeconds = Self.clamp(unreportedBackgroundHoldSeconds, 0, 6 * 3600, d.unreportedBackgroundHoldSeconds)
        c.subagentActivityWindowSeconds = Self.clamp(subagentActivityWindowSeconds, 0, 3600, d.subagentActivityWindowSeconds)
        c.interruptedToolSeconds = Self.clamp(interruptedToolSeconds, 0, 3600, d.interruptedToolSeconds)
        return c
    }

    /// Watchdog timeout set on every assertion and renewed at each reconciliation: if the
    /// daemon ever hangs, macOS releases its assertions on its own.
    public var assertionWatchdogSeconds: Double { max(60, reconcileSeconds * 6) }

    /// Settable keys for `claude-power-guard config set`.
    public static let settableKeys: [String] = [
        "enabled", "graceSeconds", "reconcileSeconds", "preventDisplaySleep", "holdWhileWaiting",
        "wakeupLeadSeconds", "wakeupSystemHoldHorizonSeconds", "wakeupOverdueToleranceSeconds",
        "backgroundMaxReportAgeSeconds", "unreportedBackgroundHoldSeconds", "subagentActivityWindowSeconds",
        "interruptedToolSeconds",
    ]

    /// Apply `key = value` from the command line. Returns nil for an unknown key or bad value.
    public func setting(_ key: String, to value: String) -> PowerGuardConfig? {
        var c = self
        func bool() -> Bool? {
            switch value.lowercased() { case "true", "1", "yes", "on": return true; case "false", "0", "no", "off": return false; default: return nil }
        }
        func secs() -> Double? { DurationText.parseSeconds(value) }
        switch key {
        case "enabled": guard let b = bool() else { return nil }; c.enabled = b
        case "preventDisplaySleep": guard let b = bool() else { return nil }; c.preventDisplaySleep = b
        case "holdWhileWaiting": guard let b = bool() else { return nil }; c.holdWhileWaiting = b
        case "graceSeconds": guard let s = secs() else { return nil }; c.graceSeconds = s
        case "reconcileSeconds": guard let s = secs() else { return nil }; c.reconcileSeconds = s
        case "wakeupLeadSeconds": guard let s = secs() else { return nil }; c.wakeupLeadSeconds = s
        case "wakeupSystemHoldHorizonSeconds": guard let s = secs() else { return nil }; c.wakeupSystemHoldHorizonSeconds = s
        case "wakeupOverdueToleranceSeconds": guard let s = secs() else { return nil }; c.wakeupOverdueToleranceSeconds = s
        case "backgroundMaxReportAgeSeconds": guard let s = secs() else { return nil }; c.backgroundMaxReportAgeSeconds = s
        case "unreportedBackgroundHoldSeconds": guard let s = secs() else { return nil }; c.unreportedBackgroundHoldSeconds = s
        case "subagentActivityWindowSeconds": guard let s = secs() else { return nil }; c.subagentActivityWindowSeconds = s
        case "interruptedToolSeconds": guard let s = secs() else { return nil }; c.interruptedToolSeconds = s
        default: return nil
        }
        return c.clamped()
    }
}

/// Duration strings: "90", "90s", "30m", "4h", "2d".
public enum DurationText {
    public static func parseSeconds(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty, t.count <= 16 else { return nil }
        let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600, "d": 86400]
        var num = t
        var mult = 1.0
        if let last = t.last, let u = units[last] { mult = u; num = String(t.dropLast()) }
        guard let v = Double(num), v.isFinite, v >= 0 else { return nil }
        return v * mult
    }
}

/// An explicit keep-awake request from the user ("Keep Awake" in the menu, `claude-power-guard hold`).
public struct ManualHold: Codable, Equatable, Sendable {
    public var setAt: Double
    /// nil = until released.
    public var until: Double?
    public init(setAt: Double, until: Double?) { self.setAt = setAt; self.until = until }
    public func isActive(now: Double) -> Bool { until.map { now < $0 } ?? true }
}

/// A registration for work Claude Code does not report (a detached build, a GUI test run
/// started with `nohup`, a server). Valid while it has not expired and, when it names a
/// process, while that exact process (PID and start time) is alive.
public struct PowerLease: Codable, Equatable, Sendable {
    public static let schema = 1
    public static let maxTTL: Double = 7 * 86400
    public static let defaultTTL: Double = 4 * 3600
    public var schemaVersion = PowerLease.schema
    public var id: String
    /// Short label (letters, digits, `_ - . :`), never a command line.
    public var label: String
    public var pid: Int32?
    public var pidStartTime: Double?
    public var createdAt: Double
    public var expiresAt: Double

    public init(id: String, label: String, pid: Int32?, pidStartTime: Double?, createdAt: Double, expiresAt: Double) {
        self.id = id; self.label = label; self.pid = pid; self.pidStartTime = pidStartTime
        self.createdAt = createdAt; self.expiresAt = expiresAt
    }

    public enum Validity: String, Sendable { case valid, expired, processGone }

    public func validity(now: Double, alive: (Int32, Double?) -> Bool) -> Validity {
        if now >= expiresAt { return .expired }
        if let pid, !alive(pid, pidStartTime) { return .processGone }
        return .valid
    }

    /// Labels are sanitized to a token; anything else becomes "lease".
    public static func sanitizeLabel(_ s: String) -> String {
        let cut = String(s.prefix(48))
        return Validate.token(cut, maxLength: 48) ? cut : "lease"
    }
}

/// File operations for configuration, manual hold and leases. Mutations are serialised by
/// an advisory lock on `power/.control.lock`; reads need no lock (writes are atomic renames).
public struct PowerControl: Sendable {
    public let paths: StatusPaths
    public static let maxFileBytes = 64 * 1024
    public init(paths: StatusPaths) { self.paths = paths }

    public func withLock<T>(timeout: Double = 2.0, _ body: () throws -> T) throws -> T {
        try paths.ensurePowerDirectories()
        let fd = open(paths.powerControlLock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw StoreError.io("open lock: errno \(errno)") }
        defer { close(fd) }
        let deadline = Date().timeIntervalSince1970 + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno != EWOULDBLOCK && errno != EINTR { throw StoreError.io("flock: errno \(errno)") }
            if Date().timeIntervalSince1970 > deadline { throw StoreError.lockTimeout }
            usleep(2_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    public enum ReadResult<T> { case missing, invalid, value(T) }

    public static func readFile(_ url: URL, limit: Int = PowerControl.maxFileBytes) -> Data?? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { return errno == ENOENT ? .some(nil) : nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let d = try? h.read(upToCount: limit + 1), d.count <= limit else { return nil }
        return .some(d)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ url: URL) -> ReadResult<T> {
        guard let maybe = readFile(url) else { return .invalid }
        guard let data = maybe else { return .missing }
        guard let v = try? JSONDecoder().decode(T.self, from: data) else { return .invalid }
        return .value(v)
    }

    func write<T: Encodable>(_ v: T, to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        try SessionStore.atomicWrite(try enc.encode(v), to: url, mode: 0o600)
    }

    // MARK: Config

    /// The effective configuration and, if the file was unreadable, a problem description.
    public func loadConfig() -> (config: PowerGuardConfig, problem: String?) {
        switch Self.decode(PowerGuardConfig.self, paths.powerConfig) {
        case .missing: return (PowerGuardConfig(), nil)
        case .invalid: return (PowerGuardConfig(), "config.json is invalid; defaults in use")
        case .value(let c):
            if c.schemaVersion > PowerGuardConfig.schema { return (c.clamped(), "config.json is from a newer version") }
            return (c.clamped(), nil)
        }
    }

    public func saveConfig(_ c: PowerGuardConfig) throws {
        try withLock { try write(c.clamped(), to: paths.powerConfig) }
    }

    public func updateConfig(_ f: (inout PowerGuardConfig) -> Void) throws -> PowerGuardConfig {
        try withLock {
            var c = loadConfig().config
            f(&c)
            c = c.clamped()
            try write(c, to: paths.powerConfig)
            return c
        }
    }

    // MARK: Manual hold

    public func loadManualHold() -> ManualHold? {
        if case .value(let h) = Self.decode(ManualHold.self, paths.powerManualHold) { return h }
        return nil
    }

    /// `duration` nil = until released.
    public func setManualHold(duration: Double?, now: Double = Date().timeIntervalSince1970) throws -> ManualHold {
        let hold = ManualHold(setAt: now, until: duration.map { now + min(max($0, 1), PowerLease.maxTTL) })
        try withLock { try write(hold, to: paths.powerManualHold) }
        return hold
    }

    @discardableResult
    public func clearManualHold() throws -> Bool {
        try withLock {
            if unlink(paths.powerManualHold.path) == 0 { return true }
            if errno == ENOENT { return false }
            throw StoreError.io("unlink manual hold: errno \(errno)")
        }
    }

    // MARK: Leases

    public static func isLeaseId(_ s: String) -> Bool {
        s.count == 36 && UUID(uuidString: s) != nil && s == s.lowercased()
    }

    public func acquireLease(label: String, pid: Int32?, ttl: Double, now: Double = Date().timeIntervalSince1970) throws -> PowerLease {
        var startTime: Double? = nil
        if let pid {
            guard let info = ProcessInspector.info(pid), info.uid == getuid() else {
                throw StoreError.io("process \(pid) not found or not owned by this user")
            }
            startTime = info.startTime
        }
        let lease = PowerLease(id: UUID().uuidString.lowercased(), label: PowerLease.sanitizeLabel(label), pid: pid,
                               pidStartTime: startTime, createdAt: now,
                               expiresAt: now + min(max(ttl, 1), PowerLease.maxTTL))
        try withLock { try write(lease, to: paths.powerLeaseFile(lease.id)) }
        return lease
    }

    @discardableResult
    public func releaseLease(_ id: String) throws -> Bool {
        guard Self.isLeaseId(id) else { return false }
        return try withLock {
            if unlink(paths.powerLeaseFile(id).path) == 0 { return true }
            if errno == ENOENT { return false }
            throw StoreError.io("unlink lease: errno \(errno)")
        }
    }

    /// Valid lease files; names of unreadable files are returned for removal.
    public func loadLeases() -> (leases: [PowerLease], invalid: [String]) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: paths.powerLeasesDir.path) else { return ([], []) }
        var out: [PowerLease] = []
        var bad: [String] = []
        for name in names where !name.hasPrefix(".") {
            guard name.hasSuffix(".json"), Self.isLeaseId(String(name.dropLast(5))) else { bad.append(name); continue }
            let id = String(name.dropLast(5))
            switch Self.decode(PowerLease.self, paths.powerLeaseFile(id)) {
            case .value(let l) where l.id == id && l.schemaVersion == PowerLease.schema: out.append(l)
            case .missing: break
            default: bad.append(name)
            }
        }
        return (out.sorted { $0.createdAt < $1.createdAt }, bad)
    }

    /// Remove a lease file by exact name (only `<uuid>.json` or another plain file directly in leases/).
    public func removeLeaseFile(_ name: String) {
        guard !name.contains("/"), !name.hasPrefix("."), !name.isEmpty else { return }
        var st = stat()
        let p = paths.powerLeasesDir.appendingPathComponent(name).path
        guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        _ = unlink(p)
    }

    // MARK: State

    public func loadState() -> PowerGuardState? {
        if case .value(let s) = Self.decode(PowerGuardState.self, paths.powerState) { return s }
        return nil
    }

    public func saveState(_ s: PowerGuardState) throws {
        try write(s, to: paths.powerState)
    }
}
