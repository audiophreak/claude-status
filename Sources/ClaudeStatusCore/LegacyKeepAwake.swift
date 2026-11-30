import Darwin
import Foundation

/// Migration from the earlier hand-installed keep-awake hooks (a `caffeinate -diu -t 14400`
/// started by `UserPromptSubmit` and killed by `Stop` / `StopFailure` / `SessionEnd`, one PID
/// file per session under `~/.claude/keepawake`). Those hooks released the assertion whenever
/// a foreground turn ended, even while background work continued, and capped it at 4 hours.
///
/// Removal is a structured, verified settings edit through `HookConfigurator`'s commit path
/// (backup, concurrency check, post-write verification). The removed handlers are recorded
/// verbatim so `restore` can put them back exactly.
public struct LegacyKeepAwake {
    public let configurator: HookConfigurator
    public let paths: StatusPaths

    public init(configurator: HookConfigurator, paths: StatusPaths) {
        self.configurator = configurator
        self.paths = paths
    }

    /// The legacy handlers: inline shell commands that manage `~/.claude/keepawake` PID files
    /// and `caffeinate`. Never matches Claude Status's own hook.
    public static func isLegacy(_ handler: JSONValue) -> Bool {
        guard handler["type"]?.stringValue == "command", let c = handler["command"]?.stringValue else { return false }
        if c.contains(ClaudeStatusVersion.hookMarker) { return false }
        return c.contains("/.claude/keepawake") && c.contains("caffeinate") && c.contains("session_id")
    }

    public struct Entry: Codable, Equatable, Sendable {
        public var event: String
        public var matcher: String?
        /// The handler object, serialised with its original key order.
        public var handlerJSON: String
    }

    public struct Record: Codable, Equatable, Sendable {
        public var removedAt: Double
        public var settingsPath: String
        public var backupPath: String?
        public var entries: [Entry]
    }

    static func entries(in root: JSONValue) -> [Entry] {
        var out: [Entry] = []
        for (event, groups) in root["hooks"]?.objectValue ?? [] {
            for g in groups.arrayValue ?? [] {
                for h in g["hooks"]?.arrayValue ?? [] where isLegacy(h) {
                    out.append(Entry(event: event, matcher: g["matcher"]?.stringValue,
                                     handlerJSON: OrderedJSONWriter.write(h, indent: 0)))
                }
            }
        }
        return out
    }

    /// Legacy handlers currently registered.
    public func audit() throws -> [Entry] {
        Self.entries(in: try HookConfigurator.parseRoot(try configurator.readBytes()))
    }

    public var recordsDir: URL { paths.powerDir.appendingPathComponent("migrations", isDirectory: true) }

    /// Remove the legacy handlers. Returns nil when there was nothing to remove.
    public func remove(dryRun: Bool = false, now: Date = Date()) throws -> Record? {
        let originalData = try configurator.readBytes()
        let original = try HookConfigurator.parseRoot(originalData)
        let found = Self.entries(in: original)
        guard !found.isEmpty else { return nil }
        let (updated, removed, _) = HookConfigurator.stripHandlers(original, matching: Self.isLegacy)
        // Verify: nothing legacy left, exactly the found handlers removed, Claude Status's own
        // registration untouched, and nothing else changed (compared with ours stripped too).
        guard Self.entries(in: updated).isEmpty, removed == found.count else {
            throw ConfigError.verificationFailed("legacy handlers remain after removal")
        }
        guard configurator.status(of: updated) == configurator.status(of: original) else {
            throw ConfigError.verificationFailed("Claude Status hook registration would change")
        }
        guard HookConfigurator.normalized(updated) == HookConfigurator.normalized(HookConfigurator.stripHandlers(original, matching: Self.isLegacy).0) else {
            throw ConfigError.verificationFailed("unrelated settings would change")
        }
        var record = Record(removedAt: now.timeIntervalSince1970, settingsPath: configurator.settingsURL.path,
                            backupPath: nil, entries: found)
        if dryRun { return record }
        record.backupPath = try configurator.commit(original: originalData, new: updated, now: now, tag: "keepawake-migrate")
        try paths.ensurePowerDirectories()
        try FileManager.default.createDirectory(at: recordsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = recordsDir.appendingPathComponent("legacy-keepawake-removed.\(f.string(from: now)).json")
        try SessionStore.atomicWrite(try enc.encode(record), to: url, mode: 0o600)
        return record
    }

    /// Re-register handlers from a removal record (rollback). Handlers already present are
    /// skipped; each restored handler is appended as its own group with its original matcher.
    public func restore(_ record: Record, dryRun: Bool = false, now: Date = Date()) throws -> Int {
        let originalData = try configurator.readBytes()
        let original = try HookConfigurator.parseRoot(originalData)
        guard case .object(var top) = original else { throw ConfigError.invalidStructure("top level is not an object") }
        var events: [(String, JSONValue)] = []
        let hIdx = top.lastIndex(where: { $0.0 == "hooks" })
        if let hIdx, case .object(let e) = top[hIdx].1 { events = e }
        var added = 0
        for entry in record.entries {
            guard let handler = try? OrderedJSONParser.parse(Data(entry.handlerJSON.utf8)), Self.isLegacy(handler) else {
                throw ConfigError.refused("record contains a handler that is not a legacy keep-awake hook")
            }
            var groups = events.first(where: { $0.0 == entry.event })?.1.arrayValue ?? []
            let present = groups.contains { g in (g["hooks"]?.arrayValue ?? []).contains(handler) }
            if present { continue }
            var g: [(String, JSONValue)] = []
            if let m = entry.matcher { g.append(("matcher", .string(m))) }
            g.append(("hooks", .array([handler])))
            groups.append(.object(g))
            if let i = events.firstIndex(where: { $0.0 == entry.event }) { events[i].1 = .array(groups) } else { events.append((entry.event, .array(groups))) }
            added += 1
        }
        guard added > 0 else { return 0 }
        if let hIdx { top[hIdx].1 = .object(events) } else { top.append(("hooks", .object(events))) }
        let updated = JSONValue.object(top)
        // Only legacy handlers may differ.
        guard HookConfigurator.stripHandlers(updated, matching: Self.isLegacy).0 == HookConfigurator.stripHandlers(original, matching: Self.isLegacy).0 else {
            throw ConfigError.verificationFailed("restore would change unrelated settings")
        }
        if dryRun { return added }
        _ = try configurator.commit(original: originalData, new: updated, now: now, tag: "keepawake-restore")
        return added
    }

    public static func loadRecord(_ url: URL) throws -> Record {
        guard let maybe = PowerControl.readFile(url, limit: 1024 * 1024), let data = maybe else {
            throw ConfigError.unreadable(url.path)
        }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    // MARK: Legacy caffeinate processes

    public struct LegacyProcess: Equatable, Sendable {
        public var pidFile: String
        public var pid: Int32?
        /// True only for the exact process the legacy hook started (see `isLegacyCaffeinate`).
        public var isLegacyCaffeinate: Bool
    }

    public static func keepawakeDir(home: URL = ClaudePaths.home()) -> URL {
        home.appendingPathComponent(".claude/keepawake", isDirectory: true)
    }

    /// The exact command the legacy hook ran, as reported by the kernel.
    public static let legacyArguments = ["/usr/bin/caffeinate", "-diu", "-t", "14400"]

    /// A same-user `/usr/bin/caffeinate -diu -t 14400` re-parented to launchd (the legacy hook
    /// started it with `nohup … &` and exited). Any other caffeinate is never matched.
    public static func isLegacyCaffeinate(pid: Int32) -> Bool {
        guard let info = ProcessInspector.info(pid), info.uid == getuid(), info.ppid == 1,
              ProcessInspector.executablePath(pid) == "/usr/bin/caffeinate",
              ProcessInspector.arguments(pid) == legacyArguments else { return false }
        return true
    }

    public static func scanProcesses(home: URL = ClaudePaths.home()) -> [LegacyProcess] {
        let dir = keepawakeDir(home: home)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return names.sorted().compactMap { name in
            guard name.hasSuffix(".pid"), Validate.sessionId(String(name.dropLast(4))) else { return nil }
            let url = dir.appendingPathComponent(name)
            let text = (PowerControl.readFile(url, limit: 64) ?? nil).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
            return LegacyProcess(pidFile: url.path, pid: pid, isLegacyCaffeinate: pid.map(isLegacyCaffeinate) ?? false)
        }
    }

    /// Terminate legacy caffeinate processes (verified identity only) and remove their PID
    /// files. Returns the number of processes signalled.
    @discardableResult
    public static func cleanUpProcesses(home: URL = ClaudePaths.home(), dryRun: Bool = false) -> (terminated: Int, filesRemoved: Int) {
        var terminated = 0, removed = 0
        for p in scanProcesses(home: home) {
            if p.isLegacyCaffeinate, let pid = p.pid {
                if !dryRun, isLegacyCaffeinate(pid: pid), kill(pid, SIGTERM) == 0 { terminated += 1 } else if dryRun { terminated += 1 }
            }
            if !dryRun {
                var st = stat()
                if lstat(p.pidFile, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, unlink(p.pidFile) == 0 { removed += 1 }
            } else { removed += 1 }
        }
        if !dryRun { _ = rmdir(keepawakeDir(home: home).path) }   // only if now empty
        return (terminated, removed)
    }
}

extension ProcessInspector {
    /// argv of a same-user process (`KERN_PROCARGS2`); nil if unavailable. Used only to
    /// identify a process, never logged.
    public static func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size < 1 << 20 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        guard argc > 0, argc < 4096 else { return nil }
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }        // executable path
        while i < size && buf[i] == 0 { i += 1 }        // padding
        var args: [String] = []
        while args.count < argc && i < size {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args.count == argc ? args : nil
    }
}
