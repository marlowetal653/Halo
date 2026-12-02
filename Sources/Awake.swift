import Foundation

// MARK: - Halo's "on" switch, app side
//
// Turning Halo on asks for your password once and hands the root keeper (Keeper.swift) to launchd.
// The keeper sets `pmset -a disablesleep 1`, so the Mac stays awake with the lid closed, and gives sleep
// back the moment Halo turns off, the app goes away, the Mac gets too hot or the battery runs low.
// Turning Halo off needs no password: the app deletes the lease file and the keeper does the rest.

@MainActor
final class KeepAwake {
    /// What went wrong, for the menu.
    private(set) var problem: String?
    /// The keeper stopped on its own (heat, battery, killed): Halo is off.
    var onGiveUp: ((String) -> Void)?
    /// Battery auto-off level handed to the keeper (0 = never).
    var autoOff: () -> Int = { 15 }

    private var keeperPid: Int32?
    private var dryKeeper: Process?   // simulation: the keeper runs as a normal child and only logs

    var pid: Int32? { keeperPid }

    var isOn: Bool {
        guard FileManager.default.fileExists(atPath: Keeper.leaseFile.path) else { return false }
        if Env.dryRun { return dryKeeper?.isRunning == true }
        return keeperPid.map(Self.alive) ?? false
    }

    private static func alive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    /// A keeper started by an earlier run (the app was relaunched by build.sh, say).
    static func runningKeeper() -> Int32? {
        let out = runCommand("/usr/bin/pgrep", ["-f", "MacOS/Halo --keeper "])
        return out.split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }.first
    }

    /// Sleep is disabled but no keeper holds it: left over from a crash, a restart or another tool.
    static var sleepStuck: Bool { !Env.dryRun && Keeper.sleepDisabled && runningKeeper() == nil }

    func enable() -> Bool {
        if isOn { return true }
        problem = nil
        Env.ensureHome()
        let lease = Keeper.leaseFile
        try? FileManager.default.removeItem(at: lease)
        guard FileManager.default.createFile(atPath: lease.path, contents: Data(),
                                             attributes: [.posixPermissions: 0o600]) else {
            problem = "Could not write \(lease.path)."
            return false
        }
        let binary = Bundle.main.executablePath ?? CommandLine.arguments[0]
        if Env.dryRun {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = ["--keeper", "\(getpid())", "\(getuid())", lease.path, "\(autoOff())"]
            var env = ProcessInfo.processInfo.environment
            env["HALO_DRYRUN"] = "1"   // `simulating` is not inherited: the child must know it only pretends
            p.environment = env
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { problem = "Could not start the keeper."; return false }
            dryKeeper = p
            keeperPid = p.processIdentifier
            return true
        }

        let command = Keeper.submitCommand(binary: binary, appPid: getpid(), uid: getuid(), lease: lease.path, autoOff: autoOff())
        let script = "do shell script \(Self.appleScriptString(command)) with prompt "
            + "\"Halo needs your password to keep the Mac awake with the lid closed.\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        if let error {
            try? FileManager.default.removeItem(at: lease)
            if (error[NSAppleScript.errorNumber] as? Int) != -128 {   // -128: you clicked Cancel
                problem = (error[NSAppleScript.errorMessage] as? String) ?? "macOS refused to start the keeper."
            }
            return false
        }
        // Trust, but verify: macOS must report sleep as disabled, and the keeper must be running.
        for _ in 0..<50 {
            if Keeper.sleepDisabled, let pid = Self.runningKeeper() { keeperPid = pid; return true }
            usleep(100_000)
        }
        try? FileManager.default.removeItem(at: lease)   // a late keeper finds no lease and gives sleep back
        problem = "The password was accepted, but macOS did not disable sleep. Nothing is active."
        return false
    }

    /// No password: delete the lease, the keeper restores sleep within a second.
    func disable() {
        try? FileManager.default.removeItem(at: Keeper.leaseFile)
        if let p = dryKeeper {
            for _ in 0..<30 where p.isRunning { usleep(100_000) }
            if p.isRunning { p.terminate() }
            dryKeeper = nil
        } else if let pid = keeperPid {
            for _ in 0..<40 where Self.alive(pid) || Keeper.sleepDisabled { usleep(100_000) }
            if Keeper.sleepDisabled {
                problem = "Sleep is still disabled. Choose Repair in the Halo menu."
            }
        }
        keeperPid = nil
    }

    /// Called every few seconds while on: the keeper may have stopped by itself.
    func verify() {
        guard FileManager.default.fileExists(atPath: Keeper.leaseFile.path), keeperPid != nil, !isOn else { return }
        keeperPid = nil
        dryKeeper = nil
        try? FileManager.default.removeItem(at: Keeper.leaseFile)
        let thermal = ProcessInfo.processInfo.thermalState
        let why: String
        if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            why = "the Mac got too hot (thermal pressure \(thermal == .critical ? "critical" : "serious"))"
        } else if autoOff() > 0, let b = Battery.read(), b.onBattery, b.percent < autoOff() {
            why = "battery below \(autoOff())%"
        } else {
            why = "the keeper stopped"
        }
        onGiveUp?(why)
    }

    /// Restores sleep left disabled by a crash, a restart or another tool (asks for the password).
    static func repair() -> String? {
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"/usr/bin/pmset -a disablesleep 0\" with prompt "
                      + "\"Halo will give sleep back to your Mac.\" with administrator privileges")?
            .executeAndReturnError(&error)
        guard let error else { return nil }
        return (error[NSAppleScript.errorNumber] as? Int) == -128 ? nil : (error[NSAppleScript.errorMessage] as? String ?? "Failed.")
    }

    static func appleScriptString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

/// Runs a short command and returns its output; gives up after `timeout` seconds. For tiny outputs only
/// (pgrep): the output is read once the command has ended.
func runCommand(_ path: String, _ args: [String], timeout: Double = 5) -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = args
    let output = Pipe()
    task.standardOutput = output
    task.standardError = FileHandle.nullDevice
    let ended = DispatchSemaphore(value: 0)
    task.terminationHandler = { _ in ended.signal() }
    guard (try? task.run()) != nil else { return "" }
    if ended.wait(timeout: .now() + timeout) == .timedOut {
        task.terminate()
        return ""
    }
    return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}
