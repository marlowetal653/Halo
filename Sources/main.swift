import AppKit

let arguments = CommandLine.arguments
func argument(after flag: String) -> String? {
    guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

// Hook mode first: Claude Code and Codex wait for it, it must exit fast without any UI.
if let agent = argument(after: "--hook") { HookMode.run(agent: agent) }
// The root keeper (started through launchd when Halo turns on): --keeper <appPid> <uid> <lease> <autoOff%>
if let i = arguments.firstIndex(of: "--keeper"), i + 4 < arguments.count,
   let appPid = Int32(arguments[i + 1]), let uid = uid_t(arguments[i + 2]), let autoOff = Int(arguments[i + 4]) {
    runKeeper(appPid: appPid, uid: uid, lease: arguments[i + 3], autoOff: autoOff)
}

/// --logo-test drives the logo itself, so it would fight a running Halo for the LED.
func refuseWhileHaloRuns(_ what: String) {
    let me = getpid()
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.halo.Halo")
        .filter { $0.processIdentifier != me }
    if !others.isEmpty {
        print("{\"error\":\"Quit the Halo menu-bar app first: \(what) drives the logo too.\"}")
        exit(2)
    }
}
if let secs = argument(after: "--jobs").flatMap(Double.init) {
    // Debug: what Halo would call a job right now (samples every 2 s).
    let tracker = JobTracker()
    let agents = Set(ClaudeRegistry.read().filter { $0.alive }.map { $0.pid })
    let end = Date().addingTimeInterval(min(secs, 120))
    while Date() < end {
        let t0 = Date()
        let found = tracker.jobs(now: Date().timeIntervalSince1970, agentPids: agents)
        let ms = Date().timeIntervalSince(t0) * 1000
        print(String(format: "sample %.1f ms: ", ms) + (found.isEmpty ? "no jobs" : found.map { "\($0.label) \(Int($0.cpu))%" }.joined(separator: ", ")))
        fflush(stdout)
        Thread.sleep(forTimeInterval: 2)
    }
    exit(0)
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
