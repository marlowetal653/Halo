import Foundation

/// Paths and test switches. Every switch is off in normal use.
///
/// Values are read from the live environment each time (with getenv), so the self-test can point
/// everything at temporary folders before anything touches the disk.
enum Env {
    /// Set by `--simulate`: fake lid, fake LED, no real keep-awake override, isolated preferences.
    nonisolated(unsafe) static var simulating = false

    static func get(_ key: String) -> String? { getenv(key).map { String(cString: $0) } }

    private static func folder(_ value: String?) -> URL? {
        guard let v = value, v.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: v, isDirectory: true)
    }

    static var userHome: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// Apps opened from the Dock or at login do not see variables exported in a shell profile, only
    /// what `launchctl setenv` set. Read once, on first use (never in hook mode).
    private static let launchdValues: [String: String] = {
        var out: [String: String] = [:]
        for key in ["CLAUDE_CONFIG_DIR", "CODEX_HOME"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["getenv", key]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { continue }
            p.waitUntilExit()
            let v = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { out[key] = v }
        }
        return out
    }()
    private static func agentFolder(_ key: String) -> URL? { folder(get(key)) ?? folder(launchdValues[key]) }
    /// Halo's own data: the hook event log (and the simulation status log).
    static var home: URL { folder(get("HALO_HOME")) ?? userHome.appendingPathComponent(".halo", isDirectory: true) }
    static var events: URL { home.appendingPathComponent("events.jsonl") }
    /// Claude Code configuration folder (settings.json, sessions/).
    static var claudeDir: URL {
        folder(get("HALO_CLAUDE_DIR")) ?? agentFolder("CLAUDE_CONFIG_DIR") ?? userHome.appendingPathComponent(".claude", isDirectory: true)
    }
    /// Codex configuration folder (hooks.json).
    static var codexHome: URL {
        folder(get("HALO_CODEX_HOME")) ?? agentFolder("CODEX_HOME") ?? userHome.appendingPathComponent(".codex", isDirectory: true)
    }

    /// No real hardware side effects: the keep-awake helper only pretends, the real LED is never used.
    static var dryRun: Bool { simulating || get("HALO_DRYRUN") == "1" }
    /// Simulation only: a file containing "closed" or "open" replaces the lid sensor.
    static var fakeLidFile: String? { dryRun ? get("HALO_FAKE_LID") : nil }
    /// Simulation only: a file containing e.g. "18 battery" or "80 ac" replaces the battery reading.
    static var fakeBatteryFile: String? { dryRun ? get("HALO_FAKE_BATTERY") : nil }
    static var fakeLED: Bool { dryRun && get("HALO_FAKE_LED") == "1" }
    /// Simulation only: jobs come from this file ("label cpu" per line), never from your real processes.
    static var fakeJobsFile: String? { dryRun ? get("HALO_FAKE_JOBS") : nil }
    static var pollInterval: Double { dryRun ? (get("HALO_POLL").flatMap(Double.init) ?? 2) : 2 }
    static var escalateAfter: Double { dryRun ? (get("HALO_ESCALATE_AFTER").flatMap(Double.init) ?? 600) : 600 }

    /// Private folder: it holds which agents ran and when.
    static func ensureHome() {
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    /// Simulation: one JSON line per event in <HALO_HOME>/sim-status.jsonl.
    static func simLog(_ object: [String: Any]) {
        guard dryRun else { return }   // the simulated app, and its dry-run keeper child
        var o = object
        o["t"] = Date().timeIntervalSince1970
        guard var line = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        let url = home.appendingPathComponent("sim-status.jsonl")
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: url)
        }
    }
}
