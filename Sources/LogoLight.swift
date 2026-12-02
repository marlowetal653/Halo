import Foundation
import IOKit
import IOKit.pwr_mgt
import os

// MARK: - The light language
//
// MacBook Pro models with a PROLED XDR display have a lit Apple logo on the lid: a white LED driven
// by PWM (IORegistry node `bklb-backlight`). macOS lights it while the lid is open and switches it off
// when the lid closes. While Halo is on and the lid is closed, Halo drives it to show what your agents do.
// One LED, white only: every state has its own rhythm, and the most urgent state wins.

enum LogoStatus: String, CaseIterable {
    case needsYou, error, lowBattery, working, job, allDone, off

    var label: String {
        switch self {
        case .needsYou: return "an agent needs you"
        case .error: return "an agent hit an error"
        case .lowBattery: return "battery low"
        case .working: return "agents working"
        case .job: return "a job is running"
        case .allDone: return "all done"
        case .off: return "nothing running"
        }
    }
}

enum LogoPattern: String, CaseIterable {
    case needsYou, needsYouEscalated, error, lowBattery, working, job, allDone, off, armed

    var label: String {
        switch self {
        case .needsYou: return "double flash — an agent needs you"
        case .needsYouEscalated: return "fast double flash — waiting for over 10 min"
        case .error: return "3 blinks — an agent hit an error"
        case .lowBattery: return "short blip — battery low"
        case .working: return "breathing — agents working"
        case .job: return "soft tick every 2 s — a job is running"
        case .allDone: return "steady glow — all done"
        case .off: return "dark — nothing running"
        case .armed: return "3 slow fades — armed"
        }
    }

    /// Brightness 0…1 at `t` seconds since the pattern started.
    static func level(_ p: LogoPattern, at t: Double) -> Double {
        switch p {
        case .needsYou:
            let x = t.truncatingRemainder(dividingBy: 1.5)
            return (x < 0.12 || (x >= 0.25 && x < 0.37)) ? 1 : 0.03
        case .needsYouEscalated:
            let x = t.truncatingRemainder(dividingBy: 0.75)
            return (x < 0.08 || (x >= 0.16 && x < 0.24)) ? 1 : 0.03
        case .error:
            let x = t.truncatingRemainder(dividingBy: 4)
            return [0, 0.3, 0.6].contains { x >= $0 && x < $0 + 0.1 } ? 0.9 : 0
        case .lowBattery:
            return t.truncatingRemainder(dividingBy: 6) < 0.15 ? 0.25 : 0
        case .working:
            return 0.15 + 0.55 * (1 - cos(2 * .pi * t / 3)) / 2
        case .job:
            // A dim floor and one soft 0.5 s pulse every 2 s: a tick, not a wave like "working".
            let x = t.truncatingRemainder(dividingBy: 2)
            return x < 0.5 ? 0.06 + 0.4 * sin(.pi * x / 0.5) * sin(.pi * x / 0.5) : 0.06
        case .allDone:
            return 0.35
        case .off:
            return 0
        case .armed:
            return t < armedDuration ? 0.7 * (1 - cos(2 * .pi * t / armedDuration)) / 2 : 0
        }
    }

    static let armedDuration: Double = 1

    /// Seconds between frames: fast enough for the flashes, slow when nothing moves.
    var frameInterval: Double {
        switch self {
        case .allDone, .off: return 0.5
        case .lowBattery: return 0.05
        default: return 1.0 / 30
        }
    }

    /// The pattern for a status. "Needs you" speeds up after `escalateAfter` seconds without an answer.
    static func pattern(for status: LogoStatus, waitingFor: Double?, escalation: Bool, escalateAfter: Double) -> LogoPattern {
        switch status {
        case .needsYou:
            if escalation, let w = waitingFor, w >= escalateAfter { return .needsYouEscalated }
            return .needsYou
        case .error: return .error
        case .lowBattery: return .lowBattery
        case .working: return .working
        case .job: return .job
        case .allDone: return .allDone
        case .off: return .off
        }
    }

    /// "Play test patterns": every pattern once, in a loop.
    static let demo: [(LogoPattern, Double)] = [(.working, 9), (.job, 8), (.needsYou, 6), (.needsYouEscalated, 6), (.error, 8),
                                               (.lowBattery, 7), (.allDone, 4), (.off, 2)]
    static func demoPattern(at t: Double) -> LogoPattern {
        let cycle = demo.reduce(0) { $0 + $1.1 }
        var x = t.truncatingRemainder(dividingBy: cycle)
        for (p, d) in demo { if x < d { return p }; x -= d }
        return .off
    }
}

// MARK: - Hardware

struct LogoReading { let enabled: Bool; let level: Double }

protocol LogoOutput: AnyObject {
    func read() -> LogoReading?
    @discardableResult func write(_ level: Double) -> Bool
    /// Writes with the lid open are refused unless the controller is in a lid-open drive.
    var openLidWrites: Bool { get set }
    /// True if the readback shows `level` (within one PWM step).
    func shows(_ level: Double, _ r: LogoReading) -> Bool
}

/// The real LED. Duty cycle goes in as a fraction of 2^32; the node reports it back as high/low
/// periods in PWM clock ticks (24 MHz / 25 kHz = 960 ticks on Mac17,10). Plain IOKit, no admin rights.
final class LogoLED: LogoOutput, @unchecked Sendable {  // immutable IOKit handle, used from the main thread
    static let nodePath = "IODeviceTree:/arm-io/pwm1/bklb-backlight"
    private static let dutyOne = Double(UInt64(1) << 32)
    private let node: io_registry_entry_t
    private let hz: Double
    private let period: Double
    var openLidWrites = false

    init?() {
        let n = IORegistryEntryFromPath(kIOMainPortDefault, Self.nodePath)
        guard n != 0 else { return nil }
        guard IOObjectConformsTo(n, "AppleARMPWMDevice") != 0,
              let clock = Self.number(n, "pwm-frequency")?.doubleValue, clock > 0 else {
            IOObjectRelease(n)
            return nil
        }
        var hz = 25_000.0
        if let d = IORegistryEntryCreateCFProperty(n, "default-hz" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data, d.count >= 4 {
            let v = d.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            if (10_000...100_000).contains(v) { hz = Double(v) }
        }
        node = n
        self.hz = hz
        period = clock / hz
    }

    deinit { IOObjectRelease(node) }

    static var isPresent: Bool {
        let n = IORegistryEntryFromPath(kIOMainPortDefault, nodePath)
        defer { if n != 0 { IOObjectRelease(n) } }
        return n != 0 && IOObjectConformsTo(n, "AppleARMPWMDevice") != 0
    }

    func read() -> LogoReading? {
        guard let enabled = Self.number(node, "enabled")?.boolValue,
              let high = Self.number(node, "high-period")?.doubleValue,
              let low = Self.number(node, "low-period")?.doubleValue else { return nil }
        return LogoReading(enabled: enabled, level: enabled && high + low > 0 ? high / (high + low) : 0)
    }

    /// Never writes while the physical lid is open: macOS owns the LED then.
    @discardableResult
    func write(_ level: Double) -> Bool {
        guard openLidWrites || Lid.hardwareClosed() else { return false }
        let l = min(1, max(0, level.isFinite ? level : 0))
        let duty = min(UInt64((l * Self.dutyOne).rounded()), UInt64(Self.dutyOne) - 1)
        return IORegistryEntrySetCFProperties(node, [
            "set-duty-cycle": NSNumber(value: duty),
            "set-hz": NSNumber(value: hz),
            "set-enabled": NSNumber(value: duty > 0)
        ] as CFDictionary) == KERN_SUCCESS
    }

    func shows(_ level: Double, _ r: LogoReading) -> Bool {
        let l = min(1, max(0, level))
        let lit = UInt64((l * Self.dutyOne).rounded()) > 0
        guard r.enabled == lit else { return false }
        return !lit || abs(r.level - l) * period <= 2
    }

    private static func number(_ e: io_registry_entry_t, _ key: String) -> NSNumber? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
    }
}

/// Simulation and self-test LED: records levels, touches no hardware.
final class FakeLogoLED: LogoOutput {
    private(set) var level = 0.0
    private(set) var writes = 0
    func read() -> LogoReading? { LogoReading(enabled: level > 0, level: level) }
    var openLidWrites = false
    func write(_ level: Double) -> Bool { self.level = min(1, max(0, level)); writes += 1; return true }
    func shows(_ level: Double, _ r: LogoReading) -> Bool { abs(r.level - min(1, max(0, level))) < 0.001 }
    /// What macOS does when the lid closes: switches its own logo off.
    func macOSSwitchesOff() { level = 0 }
}

// MARK: - Controller

/// Drives the logo while Halo is on and the lid is closed. The app sets the pattern every poll;
/// the controller animates on its own timer.
@MainActor
final class LogoLight {
    enum Phase: String { case released, settling, armed, showing }

    let output: LogoOutput?
    private let lidClosed: () -> Bool
    private let clock: () -> Double
    /// Brightness cap 0…1 (setting and quiet hours).
    var cap: () -> Double = { 1 }
    /// "Show status with the lid open" setting.
    var lidOpenMode: () -> Bool = { false }
    /// Battery low: a dark gap and one blip every 10 s on top of the pattern (the agents stay visible).
    var lowBatteryOverlay = false
    /// macOS's own logo level, saved when a lid-open drive starts and put back when it ends.
    private var macOSLevel: Double?
    private var drivingOpen = false
    static let openSettle: Double = 1
    /// macOS keeps switching its logo off for ~10 s after the lid closes, and again later (when the display
    /// sleeps). Instead of waiting, Halo shows the status at once and, while macOS fights, writes in a fast
    /// burst so macOS's off-gaps last milliseconds.
    static let burstAfterClose: Double = 12
    static let burstHold: Double = 1.5
    static let burstInterval: Double = 1.0 / 240
    private var lastReclaimAt: Double = 0

    private(set) var phase: Phase = .released
    private(set) var pattern: LogoPattern = .off
    private(set) var lastLevel: Double?   // last level written; nil = LED left to macOS
    private(set) var writes = 0
    private(set) var failures = 0
    /// Times macOS switched the LED off under us (normal for ~10 s after the lid closes).
    private(set) var reclaims = 0
    private var active = false
    private var demoStart: Double?
    private(set) var demoUntil: Double?
    private var closedAt: Double?
    private var phaseSince: Double = 0
    private var patternSince: Double = 0
    private var lastWriteAt: Double = 0
    private var timer: Timer?
    private var timerInterval: Double = 0
    /// Once a minute while the lid is closed: frames, the largest gap between frames, writes, reclaims and
    /// failures, in the system log at notice level, so it is kept on disk
    /// (`log show --predicate 'subsystem == "app.halo.Halo"' --last 1h`).
    private var statsSince: Double?
    private var statsFrames = 0
    private var statsMaxGap: Double = 0
    private var statsLastFrame: Double?
    private var statsBase = (writes: 0, reclaims: 0, failures: 0)
    private static let log = Logger(subsystem: "app.halo.Halo", category: "logo")

    var isSupported: Bool { output != nil }
    var demoRunning: Bool { (demoUntil ?? 0) > clock() }

    init(output: LogoOutput?, lidClosed: @escaping () -> Bool = { Lid.closed() },
         clock: @escaping () -> Double = { Date().timeIntervalSince1970 }) {
        self.output = output
        self.lidClosed = lidClosed
        self.clock = clock
    }

    /// The LED to use: the real one, a fake one in simulation, never the real one in a dry run.
    nonisolated static func defaultOutput() -> LogoOutput? {
        if Env.dryRun { return Env.fakeLED ? FakeLogoLED() : nil }
        return LogoLED()
    }

    /// Halo on (and the logo light enabled) or off.
    func setActive(_ on: Bool) {
        active = on
        frame()
    }

    func update(_ p: LogoPattern) {
        if p != pattern {
            pattern = p
            patternSince = clock()
        }
        frame()
    }

    /// Plays every pattern in a loop for `seconds` (shown only while the lid is closed).
    func startDemo(seconds: Double) {
        demoStart = nil
        demoUntil = clock() + seconds
        frame()
    }

    func stopDemo() {
        demoUntil = nil
        demoStart = nil
        frame()
    }

    /// Quit or signal: switch the LED off if we lit it, then hand it back.
    func shutdown() {
        active = false
        demoUntil = nil
        release()
    }

    /// One step: choose the phase, write the LED if needed, schedule the next step.
    func frame() {
        let now = clock()
        if let end = demoUntil, end <= now { demoUntil = nil; demoStart = nil }
        let closed = lidClosed()
        guard active || demoUntil != nil, let out = output, closed || lidOpenMode() else {
            if closedAt != nil || phase != .released || lastLevel != nil || drivingOpen { release() }
            return
        }
        if closed {
            if drivingOpen {
                // Lid just closed during a lid-open drive: macOS takes the logo away for ~10 s; settle as usual.
                drivingOpen = false
                out.openLidWrites = false
                macOSLevel = nil
                lastLevel = nil
                phase = .released
            }
            if closedAt == nil { closedAt = now; enter(.armed, now) }   // no waiting: show at once
        } else if !drivingOpen {
            // Lid open with the lid-open setting: give macOS a moment (it restores its own level when the lid
            // opens), remember that level, then drive the logo.
            closedAt = nil
            drivingOpen = true
            lastLevel = nil
            enter(.settling, now)
        }
        recordFrame(now)
        let reading = out.read()

        // macOS switched it off behind our back: count it and write again at once.
        if let last = lastLevel, last > 0, let r = reading, !r.enabled { reclaims += 1; lastWriteAt = 0; lastReclaimAt = now }

        var level: Double?
        switch phase {
        case .released:
            enter(.settling, now)
        case .settling where drivingOpen:
            if now - phaseSince >= Self.openSettle {
                macOSLevel = reading.map { $0.enabled ? $0.level : 0 }
                out.openLidWrites = true
                enter(.showing, now)
            }
        case .settling:
            enter(.armed, now)
        case .armed:
            if now - phaseSince >= LogoPattern.armedDuration {
                enter(.showing, now)
                patternSince = now
            } else {
                level = LogoPattern.level(.armed, at: now - phaseSince)
            }
        case .showing:
            break
        }
        var current = pattern
        if phase == .showing {
            if demoUntil != nil {
                let start = demoStart ?? now
                demoStart = start
                current = LogoPattern.demoPattern(at: now - start)
                level = LogoPattern.level(current, at: now - start)
            } else {
                level = LogoPattern.level(pattern, at: now - patternSince)
                if lowBatteryOverlay, pattern != .lowBattery {
                    let x = now.truncatingRemainder(dividingBy: 10)
                    if x < 0.4 { level = 0 } else if x < 0.55 { level = 0.25 }
                }
            }
        }

        if let want = level.map({ $0 * min(1, max(0, cap())) }) {
            let changed = lastLevel.map { abs($0 - want) > 0.002 } ?? true
            let stale = now - lastWriteAt >= 1   // re-assert once a second even if nothing changed
            let wrong = reading.map { !out.shows(lastLevel ?? 0, $0) } ?? true
            if changed || stale || wrong {
                if out.write(want) { writes += 1; lastLevel = want } else { failures += 1 }
                lastWriteAt = now
            }
        }
        let fighting = !drivingOpen && closedAt != nil
            && (now - (closedAt ?? now) < Self.burstAfterClose || now - lastReclaimAt < Self.burstHold)
        switch phase {
        case .settling: schedule(0.25)
        case _ where fighting: schedule(Self.burstInterval)
        case .armed: schedule(1.0 / 30)
        default: schedule(lowBatteryOverlay ? min(current.frameInterval, 0.05) : current.frameInterval)
        }
    }

    private func enter(_ p: Phase, _ now: Double) { phase = p; phaseSince = now }

    /// Lid opened, Halo off, or quitting. If we lit the LED, switch it off: the real LED refuses
    /// when the physical lid is open, and macOS then takes it back by itself.
    private func release() {
        if let closed = closedAt {
            Self.log.notice("logo handed back to macOS after \(Int(self.clock() - closed), privacy: .public)s lid closed, writes=\(self.writes, privacy: .public) reclaims=\(self.reclaims, privacy: .public) failures=\(self.failures, privacy: .public)")
        }
        statsSince = nil
        statsLastFrame = nil
        timer?.invalidate()
        timer = nil
        timerInterval = 0
        if let out = output {
            if drivingOpen, !lidClosed() {
                // Lid-open drive ends: put macOS's own level back (it also re-takes the logo on its next change).
                if let saved = macOSLevel { _ = out.write(saved) }
            } else if let last = lastLevel, last > 0 {
                _ = out.write(0)
            }
            out.openLidWrites = false
        }
        drivingOpen = false
        macOSLevel = nil
        lastLevel = nil
        closedAt = nil
        lastReclaimAt = 0
        phase = .released
    }

    private func recordFrame(_ now: Double) {
        if let last = statsLastFrame { statsMaxGap = max(statsMaxGap, now - last) }
        statsLastFrame = now
        statsFrames += 1
        guard let since = statsSince else {
            statsSince = now
            statsBase = (writes, reclaims, failures)
            return
        }
        guard now - since >= 60 else { return }
        Self.log.notice("""
            lid closed \(Int(now - (self.closedAt ?? now)), privacy: .public)s phase=\(self.phase.rawValue, privacy: .public) \
            pattern=\(self.pattern.rawValue, privacy: .public) frames=\(self.statsFrames, privacy: .public) \
            maxGap=\(String(format: "%.3f", self.statsMaxGap), privacy: .public)s writes=\(self.writes - self.statsBase.writes, privacy: .public) \
            reclaims=\(self.reclaims - self.statsBase.reclaims, privacy: .public) failures=\(self.failures - self.statsBase.failures, privacy: .public)
            """)
        statsSince = now
        statsFrames = 0
        statsMaxGap = 0
        statsBase = (writes, reclaims, failures)
    }

    private func schedule(_ interval: Double) {
        guard timer == nil || timerInterval != interval else { return }
        timer?.invalidate()
        timerInterval = interval
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.frame() }
        }
        t.tolerance = interval / 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
}

// MARK: - `Halo --logo-test <seconds>`: every pattern on the real LED, with hardware readback

/// Close the lid and watch; prints one JSON line per half second. Uses no saved preferences.
/// It does not keep the Mac awake itself: use Play Test Patterns in the Halo menu for that, or disable
/// sleep by hand first (`sudo pmset -a disablesleep 1`, and `0` afterwards).
@MainActor
func runLogoTest(seconds: Double) -> Never {
    guard let led = LogoLED() else { print("{\"error\":\"no lit logo on this Mac\"}"); exit(2) }
    guard Keeper.sleepDisabled else {
        print("{\"error\":\"Closing the lid would put the Mac to sleep. Use Play Test Patterns in the Halo menu, or run sudo pmset -a disablesleep 1 first (and 0 afterwards).\"}")
        exit(2)
    }
    let light = LogoLight(output: led, lidClosed: { Lid.hardwareClosed() })
    func finish(_ why: String) -> Never {
        light.shutdown()
        print("{\"end\":\"\(why)\",\"writes\":\(light.writes),\"failures\":\(light.failures),\"reclaims\":\(light.reclaims)}")
        exit(0)
    }
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { MainActor.assumeIsolated { finish("signal \(sig)") } }
        s.resume()
        sources.append(s)
    }
    print("{\"start\":true,\"lidClosed\":\(Lid.hardwareClosed())}")
    let start = Date().timeIntervalSince1970
    light.setActive(true)
    light.startDemo(seconds: seconds)
    let ticker = Timer(timeInterval: 0.5, repeats: true) { _ in
        MainActor.assumeIsolated {
            let t = Date().timeIntervalSince1970 - start
            if t >= seconds { finish("done") }
            let r = led.read()
            print(String(format: "{\"t\":%.1f,\"lidClosed\":%@,\"phase\":\"%@\",\"want\":%.3f,\"enabled\":%@,\"level\":%.3f,\"reclaims\":%d,\"failures\":%d}",
                         t, Lid.hardwareClosed() ? "true" : "false", light.phase.rawValue, light.lastLevel ?? -1,
                         r?.enabled == true ? "true" : "false", r?.level ?? -1, light.reclaims, light.failures))
            fflush(stdout)
        }
    }
    RunLoop.main.add(ticker, forMode: .common)
    withExtendedLifetime(sources) { RunLoop.main.run() }
    exit(0)
}
