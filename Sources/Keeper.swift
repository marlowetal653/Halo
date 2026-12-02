import Foundation
import IOKit
import IOKit.ps

// MARK: - Reliable keep-awake: `Halo --keeper` (runs as root, started through launchd)
//
// `pmset -a disablesleep 1` is the dependable way to keep an Apple silicon MacBook awake with the lid
// closed (a no-password alternative, kPMSetClamshellSleepState, was tried and can be cleared behind the
// app's back). It needs root and it persists, even across a restart, so it is held by a tiny root
// "keeper" that gives it back as soon as anything is wrong:
//
//   - Halo turned off: the app deletes the lease file (~/.halo/keeper.lease). No password needed.
//   - The app quits, crashes or is killed: the keeper watches the app's process (kqueue) and stops at once.
//   - Too hot, or battery below the auto-off level: the keeper stops by itself, even if the app is stuck.
//   - Something else sets disablesleep back to 0: the keeper sets it again.
//
// The keeper is handed to launchd in memory only (`launchctl submit`): nothing is installed on disk and
// nothing survives a restart. launchd restarts it if it dies; restarted without a lease or a live app,
// it restores sleep and removes itself. As root it never reads or writes your files: it only checks
// whether the lease exists (lstat, owned by you, not a link).

enum Keeper {
    static let label = "app.halo.keeper"
    static var leaseFile: URL { Env.home.appendingPathComponent("keeper.lease") }

    /// pmset -a disablesleep, as macOS reports it (IOPMrootDomain "SleepDisabled").
    static var sleepDisabled: Bool {
        guard RootDomain.shared.service != 0 else { return false }
        return IORegistryEntryCreateCFProperty(RootDomain.shared.service, "SleepDisabled" as CFString,
                                               kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
    }

    /// Single-quoted for /bin/sh, whatever the text contains.
    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The command run once with administrator privileges when Halo turns on.
    static func submitCommand(binary: String, appPid: Int32, uid: uid_t, lease: String, autoOff: Int) -> String {
        let args = [binary, "--keeper", "\(appPid)", "\(uid)", lease, "\(autoOff)"].map(shellQuote).joined(separator: " ")
        return "/bin/launchctl remove \(label) 2>/dev/null; /bin/launchctl submit -l \(label) -- \(args)"
    }
}

/// The lease must be a regular file owned by the user, not a link (root never follows anything there).
func keeperLeaseValid(_ path: String, uid: uid_t) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == uid
}

/// Why the keeper should stop now, or nil to keep the Mac awake.
func keeperStopReason(leaseValid: Bool, appAlive: Bool, thermal: ProcessInfo.ThermalState,
                      battery: Battery?, autoOff: Int) -> String? {
    if !leaseValid { return "Halo turned off" }
    if !appAlive { return "the Halo app is gone" }
    if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return "too hot" }
    if autoOff > 0, let b = battery, b.onBattery, b.percent < autoOff { return "battery below \(autoOff)%" }
    return nil
}

func runKeeper(appPid: Int32, uid: uid_t, lease: String, autoOff: Int) -> Never {
    let dry = Env.dryRun
    for s in [SIGTERM, SIGINT, SIGHUP] { signal(s, SIG_IGN) }
    func log(_ s: String) {
        if dry { Env.simLog(["keeper": s]) } else { print(ISO8601DateFormatter().string(from: Date()), s); fflush(stdout) }
    }
    func pmset(_ on: Bool) {
        if dry { log("pmset -a disablesleep \(on ? 1 : 0) (dry run)"); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-a", "disablesleep", on ? "1" : "0"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }
    func appAlive() -> Bool { appPid > 0 && (kill(appPid, 0) == 0 || errno == EPERM) }
    func stop(_ why: String) -> Never {
        pmset(false)
        if !dry, Lid.hardwareClosed(), let led = LogoLED() { led.write(0) }  // never leave a frozen status
        log("stopped: \(why); sleep restored")
        if !dry {
            // Ends this launchd job, so launchd does not start it again.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["remove", Keeper.label]
            try? p.run()
            p.waitUntilExit()
        }
        exit(0)
    }

    // Started (or restarted by launchd) with nothing to guard: give sleep back and leave.
    guard keeperLeaseValid(lease, uid: uid), appAlive() else { stop("nothing to guard") }

    // Watch the app's process: when it exits, kqueue says so at once.
    let kq = kqueue()
    var change = kevent(ident: UInt(appPid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                        fflags: NOTE_EXIT, data: 0, udata: nil)
    if kq >= 0 { _ = kevent(kq, &change, 1, nil, 0, nil) }

    pmset(true)
    log("lid and idle sleep disabled for Halo (app \(appPid))")
    var lastCheck = Date().timeIntervalSince1970
    while true {
        var event = kevent()
        var timeout = timespec(tv_sec: 1, tv_nsec: 0)
        let n = kq >= 0 ? kevent(kq, nil, 0, &event, 1, &timeout) : { sleep(1); return 0 }()
        if n > 0 && event.filter == Int16(EVFILT_PROC) { stop("the Halo app exited") }
        if let why = keeperStopReason(leaseValid: keeperLeaseValid(lease, uid: uid), appAlive: appAlive(),
                                      thermal: ProcessInfo.processInfo.thermalState,
                                      battery: Battery.read(), autoOff: autoOff) {
            stop(why)
        }
        // Another tool or a manual pmset gave sleep back: take it again.
        let now = Date().timeIntervalSince1970
        if !dry, now - lastCheck >= 5 {
            lastCheck = now
            if !Keeper.sleepDisabled { log("disablesleep was reset; setting it again"); pmset(true) }
        }
    }
}
