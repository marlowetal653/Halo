import AppKit

let arguments = CommandLine.arguments
func argument(after flag: String) -> String? {
    guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

// Hook mode first: Claude Code and Codex wait for it, it must exit fast without any UI.
if let agent = argument(after: "--hook") { HookMode.run(agent: agent) }
if arguments.contains("--lid-guard") { runLidGuard() }

/// The hardware checks and --lid-reset clear the system-wide lid-sleep override when they end, which
/// would silently undo a running Halo. Refuse while the menu-bar app runs.
func refuseWhileHaloRuns(_ what: String) {
    let me = getpid()
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.halo.Halo")
        .filter { $0.processIdentifier != me }
    if !others.isEmpty {
        print("{\"error\":\"Quit the Halo menu-bar app first: \(what) resets the lid-sleep override it holds.\"}")
        exit(2)
    }
}
if arguments.contains("--lid-check") { refuseWhileHaloRuns("--lid-check"); runLidCheck() }
if arguments.contains("--lid-reset") {
    refuseWhileHaloRuns("--lid-reset")
    let kr = RootDomain.shared.setLidSleepDisabled(false)
    print(kr == KERN_SUCCESS ? "lid sleep restored" : "failed (\(kr))")
    exit(kr == KERN_SUCCESS ? 0 : 1)
}
if arguments.contains("--selftest") { MainActor.assumeIsolated { runSelfTest() } }
if arguments.contains("--logo-test") {
    refuseWhileHaloRuns("--logo-test")
    let secs = min(1800, argument(after: "--logo-test").flatMap(Double.init) ?? 120)
    MainActor.assumeIsolated { runLogoTest(seconds: secs) }
}

/// `--simulate <seconds>`: the real app with a fake lid, a fake LED, no real keep-awake override and
/// throw-away preferences (driven by tests/simulate.py).
let simulateSeconds = argument(after: "--simulate").flatMap(Double.init)
if simulateSeconds != nil { Env.simulating = true }
// Simulation: preferences in memory, seeded from launch arguments (-quietHours <false/> …), nothing written.
let settings = Settings(store: Env.simulating
    ? MemoryStore(UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain))
    : UserDefaults.standard)

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate(settings: settings, simulateSeconds: simulateSeconds) }
app.delegate = delegate
app.run()
