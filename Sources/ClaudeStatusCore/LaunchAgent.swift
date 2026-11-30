import Darwin
import Foundation

/// The per-user launchd agent that keeps `claude-power-guard daemon` running: started at
/// login (`RunAtLoad`), restarted if it exits (`KeepAlive`), independent of the menu bar app
/// and of Claude. No root privileges: it lives in `~/Library/LaunchAgents` and the `gui/<uid>`
/// domain.
public enum LaunchAgent {
    public static let label = "io.github.audiophreak.ClaudeStatus.PowerGuard"

    /// The account's real home directory (from the user database, not `$HOME`).
    public static func accountHome() -> String? {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return nil }
        return String(cString: dir)
    }

    public static func plistURL(home: URL = ClaudePaths.home()) -> URL {
        home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// launchctl may only be driven for the real account home. An isolated test `HOME` gets
    /// the plist file but never touches the user's real launchd domain.
    public static func mayControlLaunchd(home: URL) -> Bool {
        accountHome().map { URL(fileURLWithPath: $0).standardizedFileURL.path == home.standardizedFileURL.path } ?? false
    }

    public static func plistData(executable: String) throws -> Data {
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "daemon"],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Adaptive",
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    public struct LaunchctlResult: Sendable { public var status: Int32; public var output: String }

    @discardableResult
    public static func launchctl(_ args: [String]) -> LaunchctlResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return LaunchctlResult(status: -1, output: "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return LaunchctlResult(status: p.terminationStatus, output: String(decoding: data.prefix(256 * 1024), as: UTF8.self))
    }

    static var domain: String { "gui/\(getuid())" }
    static var service: String { "\(domain)/\(label)" }

    public struct Status: Equatable, Sendable {
        public var loaded: Bool
        public var running: Bool
        public var pid: Int32?
        public var lastExit: String?
    }

    public static func status() -> Status {
        let r = launchctl(["print", service])
        guard r.status == 0 else { return Status(loaded: false, running: false, pid: nil, lastExit: nil) }
        var pid: Int32?
        var state = ""
        var lastExit: String?
        for raw in r.output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("pid = ") { pid = Int32(line.dropFirst(6)) }
            if line.hasPrefix("state = ") { state = String(line.dropFirst(8)) }
            if line.hasPrefix("last exit code = ") { lastExit = String(line.dropFirst(17)) }
        }
        return Status(loaded: true, running: state == "running", pid: pid, lastExit: lastExit)
    }

    public enum InstallOutcome: Equatable, Sendable { case unchanged, written }

    /// Write the plist (only if it differs) and, when allowed, (re)load the agent.
    public static func install(executable: String, home: URL = ClaudePaths.home(), load: Bool = true,
                               dryRun: Bool = false) throws -> (outcome: InstallOutcome, message: String) {
        let url = plistURL(home: home)
        let data = try plistData(executable: executable)
        let current = FileManager.default.contents(atPath: url.path)
        let outcome: InstallOutcome = current == data ? .unchanged : .written
        if dryRun {
            return (outcome, outcome == .unchanged ? "launch agent up to date: \(url.path)" : "would write \(url.path)")
        }
        if outcome == .written {
            var st = stat()
            if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK { throw StoreError.io("refusing to replace symlink \(url.path)") }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SessionStore.atomicWrite(data, to: url, mode: 0o644)
        }
        guard load, mayControlLaunchd(home: home) else {
            return (outcome, "plist \(outcome == .written ? "written" : "unchanged"); launchd not touched (isolated home or --no-load)")
        }
        let st = status()
        if st.loaded && outcome == .unchanged {
            if !st.running { launchctl(["kickstart", service]) }
            return (outcome, "launch agent already loaded")
        }
        if st.loaded { launchctl(["bootout", service]); usleep(300_000) }
        launchctl(["enable", service])
        let r = launchctl(["bootstrap", domain, url.path])
        guard r.status == 0 else { throw StoreError.io("launchctl bootstrap failed (\(r.status)): \(r.output.prefix(300))") }
        return (outcome, "launch agent loaded")
    }

    /// Unload and remove the plist (exact path only). Assertions die with the daemon.
    public static func uninstall(home: URL = ClaudePaths.home(), dryRun: Bool = false) throws -> String {
        let url = plistURL(home: home)
        let exists = FileManager.default.fileExists(atPath: url.path)
        if dryRun { return exists ? "would unload and remove \(url.path)" : "launch agent not installed" }
        if mayControlLaunchd(home: home) && status().loaded {
            launchctl(["bootout", service])
        }
        if exists {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { throw StoreError.io("unexpected file type at \(url.path)") }
            guard unlink(url.path) == 0 else { throw StoreError.io("unlink \(url.path): errno \(errno)") }
        }
        return exists ? "launch agent removed" : "launch agent not installed"
    }

    /// Restart the daemon (e.g. after its helper was replaced).
    @discardableResult
    public static func restart() -> Bool {
        launchctl(["kickstart", "-k", service]).status == 0
    }
}
