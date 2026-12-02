import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Helper process: `Halo --lid-guard`
//
// The lid-sleep override is system-wide and survives the process that set it. So it lives in a tiny
// helper that holds a "lease": a pipe from the app on its stdin. When the lease closes (Halo turned off,
// app quit, app crashed or killed) or the helper gets SIGTERM/SIGINT/SIGHUP, it sets the override back
// to 0 and exits. If the helper itself dies, the app notices and restores the setting.

nonisolated(unsafe) private var guardStopRequested: sig_atomic_t = 0

/// Exit codes the app understands. `tooHot` is a safety stop: the app turns Halo off and does not restart it.
enum GuardExit {
    static let refused: Int32 = 3
    static let leaseBroken: Int32 = 4
    static let appGone: Int32 = 5
    static let tooHot: Int32 = 6
}

func runLidGuard() -> Never {
    let dry = Env.dryRun
    guardStopRequested = 0
    for s in [SIGTERM, SIGINT, SIGHUP] { signal(s) { _ in guardStopRequested = 1 } }
    signal(SIGPIPE, SIG_IGN)
    var assertion: IOPMAssertionID = 0

    func finish(_ code: Int32) -> Never {
        if !dry {
            RootDomain.shared.setLidSleepDisabled(false)
            // The app may have died with the logo lit under a closed lid: never leave a frozen status.
            if Lid.hardwareClosed(), let led = LogoLED() { led.write(0) }
        }
        if assertion != 0 { IOPMAssertionRelease(assertion) }
        exit(code)
    }
    /// To the app over stdout. A broken pipe means the app already gave up on this helper: stop.
    func tell(_ line: String) -> Bool {
        let bytes = Array((line + "\n").utf8)
        return bytes.withUnsafeBufferPointer { write(STDOUT_FILENO, $0.baseAddress, $0.count) } == bytes.count
    }

    // A slow start (login storm, memory pressure) can outlast the app's patience: check before acting.
    if guardStopRequested != 0 { exit(0) }
    if !dry {
        guard RootDomain.shared.setLidSleepDisabled(true) == KERN_SUCCESS else {
            _ = tell("refused")
            finish(GuardExit.refused)
        }
        // Lid open and idle: stay awake too (the display may still sleep).
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "Halo keeps the Mac awake while agents work" as CFString, &assertion)
    }
    if guardStopRequested != 0 || !tell(dry ? "ready dry" : "ready") { finish(GuardExit.appGone) }

    var lastAssert = Date().timeIntervalSince1970
    while true {
        if guardStopRequested != 0 { finish(0) }
        var p = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, 1000)
        var reassertNow = false
        if r > 0 {
            var byte: UInt8 = 0
            if read(STDIN_FILENO, &byte, 1) <= 0 { finish(0) }  // lease closed: Halo off, quit or gone
            reassertNow = true                                  // the app asks after a wake or a lid change
        } else if r < 0 && errno != EINTR {
            finish(GuardExit.leaseBroken)
        }
        // A Mac kept awake under a closed lid must not cook in a bag, even if the app is stalled.
        if !dry, ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            _ = tell("too hot")
            finish(GuardExit.tooHot)
        }
        // Something else (--lid-check, another tool) may have cleared the override. Setting a bit that is
        // already set changes nothing, so re-assert unconditionally instead of trusting a flag that only
        // reads true while the lid is closed.
        let now = Date().timeIntervalSince1970
        if !dry, reassertNow || now - lastAssert >= 10 {
            lastAssert = now
            RootDomain.shared.setLidSleepDisabled(true)
        }
    }
}

// MARK: - App side

/// Halo's "on" switch: keeps the Mac awake with the lid closed, through the helper above.
@MainActor
final class LidAwake {
    private var process: Process?
    private var lease: FileHandle?
    private var stopping = false
    private var respawned = false
    /// What went wrong, for the menu.
    private(set) var problem: String?
    /// Called when the helper died twice: Halo is off.
    var onGiveUp: ((String) -> Void)?

    var isOn: Bool { process?.isRunning == true }
    var helperPid: Int32? { process.map { $0.processIdentifier } }
    /// The helper reported that it only pretends (simulation).
    private(set) var helperDry = false

    /// A helper killed with SIGKILL together with the app cannot clean up: clear it at launch.
    static func clearLeftover() {
        if !Env.dryRun { RootDomain.shared.setLidSleepDisabled(false) }
    }

    func enable() -> Bool {
        if isOn { return true }
        respawned = false
        problem = nil
        return spawn()
    }

    func disable() {
        guard let p = process else { return }
        stopping = true
        lease?.closeFile()
        lease = nil
        for _ in 0..<30 where p.isRunning { usleep(100_000) }
        if p.isRunning { p.terminate(); for _ in 0..<20 where p.isRunning { usleep(100_000) } }
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            if !Env.dryRun { RootDomain.shared.setLidSleepDisabled(false) }
        }
        process = nil
        stopping = false
        problem = nil
    }

    /// Checks that macOS really stopped sleeping on lid close. AppleClamshellCausesSleep is only
    /// meaningful while the lid is closed (it can read No with the lid open even without any override),
    /// so this checks only then; a sleep that gets through anyway is caught on wake (see didWake).
    func verify() {
        guard isOn, !Env.dryRun, RootDomain.shared.lidClosed else { return }
        if RootDomain.shared.lidCausesSleep == true {
            problem = "macOS still sleeps when the lid closes (the override was refused or reset)."
        } else if problem?.hasPrefix("macOS still sleeps") == true {
            problem = nil
        }
    }

    private func spawn() -> Bool {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--lid-guard"]
        if Env.dryRun {
            // `simulating` is not inherited: tell the helper explicitly to leave the real override alone.
            var env = ProcessInfo.processInfo.environment
            env["HALO_DRYRUN"] = "1"
            p.environment = env
        }
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] ended in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.helperExited(ended) } }
        }
        do { try p.run() } catch {
            problem = "Could not start the keep-awake helper."
            return false
        }
        input.fileHandleForReading.closeFile()
        output.fileHandleForWriting.closeFile()
        let reader = output.fileHandleForReading
        var got = Data()
        var pfd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !got.contains(0x0A) {
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            got.append(chunk)
        }
        reader.closeFile()
        helperDry = String(decoding: got, as: UTF8.self).hasPrefix("ready dry")
        guard String(decoding: got, as: UTF8.self).hasPrefix("ready") else {
            // Too slow or refused. A late helper may still set the override after we gave up, so make
            // sure it is gone and the override is cleared before telling the user Halo is off.
            input.fileHandleForWriting.closeFile()   // its lease ends: a healthy helper resets and exits
            for _ in 0..<20 where p.isRunning { usleep(50_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
            if !Env.dryRun { RootDomain.shared.setLidSleepDisabled(false) }
            problem = String(decoding: got, as: UTF8.self).hasPrefix("refused")
                ? "macOS refused to keep the Mac awake with the lid closed."
                : "The keep-awake helper did not start."
            return false
        }
        process = p
        lease = input.fileHandleForWriting
        verify()
        return true
    }

    /// Asks the helper to re-assert the override now (after a wake or a lid change). Never blocks.
    func nudge() {
        guard let fd = lease?.fileDescriptor, isOn else { return }
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var byte: UInt8 = 0x72  // "r"
        _ = write(fd, &byte, 1)
    }

    private func helperExited(_ ended: Process) {
        guard ended === process, !stopping else { return }
        process = nil
        lease?.closeFile()
        lease = nil
        if !Env.dryRun { RootDomain.shared.setLidSleepDisabled(false) }
        if ended.terminationReason == .exit && ended.terminationStatus == GuardExit.tooHot {
            let why = "the Mac got too hot (thermal pressure serious or critical)"
            problem = nil
            onGiveUp?(why)
            return
        }
        if !respawned {
            respawned = true
            if spawn() { return }
        }
        let why = "the keep-awake helper stopped twice"
        problem = nil
        onGiveUp?(why)
    }
}

// MARK: - `Halo --lid-check`: what can be checked with the lid open (no admin rights)
//
// macOS only reports whether a closed lid causes sleep while the lid is closed, so the full proof is
// closing the lid with Halo on. This checks the parts around it: the kernel accepts the override,
// the helper starts, it exits (and clears the override) when its lease closes, and the app-side reset
// works after the helper was killed with SIGKILL.

func runLidCheck() -> Never {
    let root = RootDomain.shared
    func start() -> (Process, FileHandle)? {
        let p = Process()
        p.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        p.arguments = ["--lid-guard"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let line = output.fileHandleForReading.readData(ofLength: 6)
        guard String(decoding: line, as: UTF8.self).hasPrefix("ready") else { return nil }
        return (p, input.fileHandleForWriting)
    }
    let lidClosed = root.lidClosed
    guard let (p1, lease1) = start() else {
        print("{\"ok\":false,\"error\":\"the helper did not start, or macOS refused the override\"}")
        exit(1)
    }
    let helperPid = p1.processIdentifier
    lease1.closeFile()
    let deadline = Date().addingTimeInterval(3)
    while p1.isRunning && Date() < deadline { usleep(50_000) }
    let exitedOnLease = !p1.isRunning
    if p1.isRunning { p1.terminate() }
    var resetAfterKill: Int32 = -1
    if let (p2, _) = start() {
        kill(p2.processIdentifier, SIGKILL)
        p2.waitUntilExit()
        resetAfterKill = root.setLidSleepDisabled(false)
    }
    let ok = exitedOnLease && resetAfterKill == KERN_SUCCESS
    print("{\"lidClosed\":\(lidClosed),\"helperStarted\":true,\"helperPid\":\(helperPid),\"helperExitedWhenLeaseClosed\":\(exitedOnLease),"
          + "\"resetAfterHelperKilled9\":\(resetAfterKill == KERN_SUCCESS),\"lidCausesSleepNow\":\(root.lidCausesSleep.map { "\($0)" } ?? "null"),"
          + "\"note\":\"macOS reports lid sleep only while the lid is closed: close it with Halo on for the full proof\",\"ok\":\(ok)}")
    exit(ok ? 0 : 1)
}
