// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "claude-status",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ClaudeStatus", targets: ["ClaudeStatusApp"]),
        .executable(name: "claude-status-hook", targets: ["ClaudeStatusHook"]),
        .executable(name: "claude-status-ctl", targets: ["ClaudeStatusCtl"]),
        .executable(name: "claude-power-guard", targets: ["ClaudeStatusPowerGuard"]),
    ],
    targets: [
        // Pure logic shared by every executable: event parsing, state machine,
        // session store, settings.json editing, diagnostics. No UI.
        .target(name: "ClaudeStatusCore"),
        // Invoked by Claude Code for each lifecycle event. Always exits 0, prints nothing.
        .executableTarget(name: "ClaudeStatusHook", dependencies: ["ClaudeStatusCore"]),
        // Install/uninstall/verify hooks, diagnostics, session listing.
        .executableTarget(name: "ClaudeStatusCtl", dependencies: ["ClaudeStatusCore"]),
        // Power Guard: launchd-supervised service holding IOKit power assertions while
        // Claude Code work runs, plus its control commands (hold, release, lease, run).
        .executableTarget(name: "ClaudeStatusPowerGuard", dependencies: ["ClaudeStatusCore"]),
        // SwiftUI menu bar application.
        .executableTarget(name: "ClaudeStatusApp", dependencies: ["ClaudeStatusCore"]),
        .testTarget(name: "ClaudeStatusCoreTests", dependencies: ["ClaudeStatusCore"]),
    ],
    swiftLanguageModes: [.v5]
)
