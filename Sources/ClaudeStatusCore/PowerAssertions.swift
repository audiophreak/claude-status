import Darwin
import Foundation
import IOKit.pwr_mgt

/// What macOS reports for one assertion owner.
public struct VerifiedAssertions: Codable, Equatable, Sendable {
    public var display: Bool
    public var system: Bool
    public init(display: Bool = false, system: Bool = false) { self.display = display; self.system = system }
    public var level: PowerLevel { display && system ? .full : (system ? .system : .none) }
}

/// Holds power assertions on behalf of the Power Guard. A protocol so the engine can be
/// tested without touching the real power state.
public protocol PowerAssertionBackend: AnyObject {
    /// Make the held assertions match `level`, renewing the watchdog timeout. Returns problems.
    func apply(level: PowerLevel, watchdogSeconds: Double) -> [String]
    /// Read the assertions macOS attributes to this owner.
    func verify() -> VerifiedAssertions
    /// Drop everything (and forget handles that macOS already released).
    func releaseAll()
}

/// Direct IOKit assertions (`IOPMAssertionCreateWithDescription`). They belong to this
/// process, so macOS releases them automatically if it exits or crashes; a renewable
/// timeout (`kIOPMAssertionTimeoutKey`, action release) also releases them if it hangs.
/// No other process's assertions are ever touched.
public final class IOKitPowerAssertions: PowerAssertionBackend {
    public static let defaultName = "Claude Power Guard"
    public static let displayType = kIOPMAssertPreventUserIdleDisplaySleep as String   // "PreventUserIdleDisplaySleep"
    public static let systemType = kIOPMAssertPreventUserIdleSystemSleep as String     // "PreventUserIdleSystemSleep"

    public let name: String
    private var displayID: IOPMAssertionID?
    private var systemID: IOPMAssertionID?

    public init(name: String = IOKitPowerAssertions.defaultName) { self.name = name }

    deinit { releaseAll() }

    private func create(_ type: String, watchdog: Double) -> IOPMAssertionID? {
        var id: IOPMAssertionID = 0
        let details = "Claude Code work in progress. Inspect with: claude-power-guard status"
        let r = IOPMAssertionCreateWithDescription(type as CFString, name as CFString, details as CFString, nil, nil,
                                                    watchdog, kIOPMAssertionTimeoutActionRelease as CFString, &id)
        return r == kIOReturnSuccess ? id : nil
    }

    /// Re-arm the watchdog. Fails when macOS no longer knows the assertion (it timed out).
    private func renew(_ id: IOPMAssertionID, watchdog: Double) -> Bool {
        IOPMAssertionSetProperty(id, kIOPMAssertionTimeoutKey as CFString, watchdog as CFNumber) == kIOReturnSuccess
    }

    private func ensure(_ id: inout IOPMAssertionID?, type: String, wanted: Bool, watchdog: Double, problems: inout [String]) {
        if wanted {
            if let cur = id, renew(cur, watchdog: watchdog) { return }
            if let cur = id { IOPMAssertionRelease(cur); id = nil }
            id = create(type, watchdog: watchdog)
            if id == nil { problems.append("could not create \(type) assertion") }
        } else if let cur = id {
            IOPMAssertionRelease(cur)
            id = nil
        }
    }

    public func apply(level: PowerLevel, watchdogSeconds: Double) -> [String] {
        var problems: [String] = []
        ensure(&systemID, type: Self.systemType, wanted: level >= .system, watchdog: watchdogSeconds, problems: &problems)
        ensure(&displayID, type: Self.displayType, wanted: level >= .full, watchdog: watchdogSeconds, problems: &problems)
        return problems
    }

    public func verify() -> VerifiedAssertions {
        AssertionInspector.verified(pid: getpid(), name: name)
    }

    public func releaseAll() {
        if let d = displayID { IOPMAssertionRelease(d) }
        if let s = systemID { IOPMAssertionRelease(s) }
        displayID = nil
        systemID = nil
    }
}

/// Read-only view of power assertions (no permissions needed). Used by the daemon to verify
/// its own assertions, and by the app and CLI to verify the daemon's independently.
public enum AssertionInspector {
    public struct Assertion: Equatable, Sendable {
        public var pid: Int32
        public var type: String
        public var name: String
    }

    public static func all() -> [Assertion] {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess, let u = unmanaged else { return [] }
        let dict = u.takeRetainedValue() as NSDictionary
        var out: [Assertion] = []
        for (k, v) in dict {
            guard let pid = (k as? NSNumber)?.int32Value, let list = v as? [NSDictionary] else { continue }
            for a in list {
                let type = a[kIOPMAssertionTypeKey as String] as? String ?? ""
                let name = a[kIOPMAssertionNameKey as String] as? String ?? ""
                out.append(Assertion(pid: pid, type: type, name: name))
            }
        }
        return out
    }

    public static func verified(pid: Int32, name: String, in list: [Assertion]? = nil) -> VerifiedAssertions {
        let mine = (list ?? all()).filter { $0.pid == pid && $0.name == name }
        return VerifiedAssertions(display: mine.contains { $0.type == IOKitPowerAssertions.displayType },
                                  system: mine.contains { $0.type == IOKitPowerAssertions.systemType })
    }

    /// System-wide aggregate (`pmset -g assertions` "Assertion status system-wide").
    public static func systemWide() -> [String: Int] {
        var unmanaged: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&unmanaged) == kIOReturnSuccess, let u = unmanaged else { return [:] }
        var out: [String: Int] = [:]
        for (k, v) in u.takeRetainedValue() as NSDictionary {
            if let key = k as? String, let n = (v as? NSNumber)?.intValue { out[key] = n }
        }
        return out
    }
}

/// In-memory backend for tests.
public final class FakePowerAssertions: PowerAssertionBackend {
    public var held = VerifiedAssertions()
    public var failCreate = false
    /// Simulates macOS dropping the assertions (watchdog fired, powerd restarted).
    public var dropOnNextVerify = false
    public private(set) var applyCount = 0
    public init() {}
    public func apply(level: PowerLevel, watchdogSeconds: Double) -> [String] {
        applyCount += 1
        if failCreate && level > .none { held = VerifiedAssertions(); return ["could not create assertion"] }
        held = VerifiedAssertions(display: level >= .full, system: level >= .system)
        return []
    }
    public func verify() -> VerifiedAssertions {
        if dropOnNextVerify { dropOnNextVerify = false; held = VerifiedAssertions() }
        return held
    }
    public func releaseAll() { held = VerifiedAssertions() }
}
