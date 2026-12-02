import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settings: Settings
    let simulateSeconds: Double?
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let awake = KeepAwake()
    let logo: LogoLight
    let events = EventLog()
    var tracker = Tracker()
    var registry: [RegistrySession] = []
    var hookSessions: [HookSession] = []
    var result = StatusResult.empty
    var battery: Battery?
    let jobTracker = JobTracker()
    var jobs: [Job] = []
    var jobSeenAt: Double?

    var ackAt = Date().timeIntervalSince1970
    var closedSince: Double?
    var lidWasClosed = false
    /// Why Halo turned itself off, and when the Mac slept anyway while Halo was on.
    var safetyNote: String?
    var sleepNote: String?
    var sleptAt: Date?
    var lastSafetyCheck: Double = 0
    var lastRotate: Double = 0
    var sleepStuck = false
    var demoKeptAwake = false
    var demoEnd: DispatchWorkItem?
    let started = Date().timeIntervalSince1970
    var pollTimer: Timer?
    var lidTimer: Timer?
    var signalSources: [DispatchSourceSignal] = []
    var shuttingDown = false
    /// Held while Halo is on: App Nap must not throttle the safety checks or the logo animation.
    var activity: NSObjectProtocol?

    lazy var iconOn: NSImage? = Self.icon("MenuBarIcon", fallback: "circle.circle")
    lazy var iconOff: NSImage? = Self.icon("MenuBarIconOff", fallback: "circle.dashed")

    init(settings: Settings, simulateSeconds: Double?) {
        self.settings = settings
        self.simulateSeconds = simulateSeconds
        logo = LogoLight(output: LogoLight.defaultOutput())
        super.init()
        logo.cap = { [weak self] in self?.settings.cap(at: Date()) ?? 1 }
        awake.autoOff = { [weak self] in self?.settings.batteryAutoOff ?? 15 }
        logo.lidOpenMode = { [weak self] in self?.settings.logoLidOpen ?? false }
        awake.onGiveUp = { [weak self] why in
            guard let self else { return }
            self.safetyNote = "Halo turned off: \(why)."
            Env.simLog(["event": "safetyOff", "reason": why])
            self.turnOff(remember: true)
        }
    }

    static func icon(_ name: String, fallback: String) -> NSImage? {
        let image = Bundle.main.image(forResource: name)
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: "Halo")
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        return image
    }

    // MARK: Launch and quit

    func applicationDidFinishLaunching(_ note: Notification) {
        // One Halo at a time (Open at Login + a manual launch would fight over the lid-sleep override).
        if simulateSeconds == nil, let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
            exit(0)
        }
        Env.ensureHome()
        EventLog.rotate()
        // A keeper from a previous run stops by itself (it guards one app process). Sleep left disabled
        // without a keeper (crash, restart, another tool) is offered for repair in the menu.
        sleepStuck = simulateSeconds == nil && KeepAwake.sleepStuck
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self
        statusItem.button?.setAccessibilityLabel("Halo")

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { MainActor.assumeIsolated { self.shutdown(); exit(0) } }
            s.resume()
            signalSources.append(s)
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.awake.isOn == true { self?.sleptAt = Date() } }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }
        // React to heat at once instead of at the next periodic check.
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.safetyCheck(now: Date().timeIntervalSince1970, force: true) }
        }

        lidWasClosed = Lid.closed()
        if lidWasClosed { closedSince = Date().timeIntervalSince1970 }
        if settings.haloOn || simulateSeconds != nil { turnOn() }
        if simulateSeconds == nil { checkHooksAtLaunch() }

        let t = Timer(timeInterval: Env.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.tolerance = Env.pollInterval / 4
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
        // The lid itself is checked 4 times a second (one cheap IOKit read): the logo reacts at once.
        let lid = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, Lid.closed() != self.lidWasClosed { self.poll() } }
        }
        lid.tolerance = 0.05
        RunLoop.main.add(lid, forMode: .common)
        lidTimer = lid
        poll()
    }

    func applicationWillTerminate(_ note: Notification) { shutdown() }

    /// Quit, logout, SIGTERM: LED off and handed back, lid sleep restored. "On" stays remembered.
    func shutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        logo.shutdown()
        awake.disable()
        holdActivity(false)
        if let led = logo.output as? FakeLogoLED { Env.simLog(["event": "shutdown", "led": led.level]) }
    }

    // MARK: On / off

    func turnOn() {
        demoKeptAwake = false  // a helper started for the test patterns becomes Halo's own
        if awake.isOn || awake.enable() {
            settings.haloOn = true
            safetyNote = nil
            sleepNote = nil
            ackAt = Date().timeIntervalSince1970
            logo.setActive(settings.logoEnabled)
            holdActivity(true)
        } else {
            settings.haloOn = false
            safetyNote = awake.problem
        }
        updateIcon()
    }

    /// `remember`: the choice is saved (manual off, safety off). Quitting does not use this.
    func turnOff(remember: Bool) {
        // Turning off also ends a running test-pattern demo: "off" must mean normal sleep, now.
        demoEnd?.cancel()
        demoEnd = nil
        logo.stopDemo()
        demoKeptAwake = false
        logo.setActive(false)
        awake.disable()
        holdActivity(false)
        if remember { settings.haloOn = false }
        updateIcon()
    }

    func holdActivity(_ on: Bool) {
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Halo watches battery, heat and agents, and drives the lid logo")
        } else if !on, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    /// Battery and heat: Halo turns itself off rather than drain or overheat a Mac under a closed lid.
    func safetyCheck(now: Double, force: Bool = false) {
        guard awake.isOn, !demoKeptAwake, force || now - lastSafetyCheck >= (Env.dryRun ? 0 : 10) else { return }
        lastSafetyCheck = now
        awake.verify()
        if let why = Safety.stopReason(battery: battery ?? Battery.read(), autoOffPercent: settings.batteryAutoOff,
                                       thermal: ProcessInfo.processInfo.thermalState) {
            safetyNote = "Halo turned off: \(why)."
            Env.simLog(["event": "safetyOff", "reason": why])
            turnOff(remember: true)
        }
    }

    @objc func toggle() {
        if awake.isOn && !demoKeptAwake { turnOff(remember: true) } else { turnOn() }
    }

    func didWake() {
        guard let s = sleptAt else { return }
        sleptAt = nil
        let mins = max(1, Int(Date().timeIntervalSince(s) / 60))
        let f = DateFormatter(); f.timeStyle = .short
        let reason = Env.dryRun ? nil : RootDomain.shared.lastSleepReason
        sleepNote = "The Mac slept at \(f.string(from: s)) for \(mins) min while Halo was on" + (reason.map { " (\($0))." } ?? ".")
        Env.simLog(["event": "slept", "minutes": mins])
        awake.verify()
    }

    // MARK: Poll (every 2 s, lid open or closed)

    func poll() {
        let now = Date().timeIntervalSince1970
        let closed = Lid.closed()
        if closed != lidWasClosed {
            lidWasClosed = closed
            if closed { closedSince = now } else { closedSince = nil; ackAt = now }
        }
        if now - lastRotate > 3600 { lastRotate = now; EventLog.rotate() }
        events.refresh(now: now)
        registry = ClaudeRegistry.read()
        tracker.observe(registry, now: now)
        hookSessions = HookFold.fold(events.events)
        battery = Battery.read()
        // Heavy jobs (CI runners, builds): sampled only while Halo is on (about 5 ms per poll).
        if settings.showJobs && haloIsOn {
            jobs = jobTracker.jobs(now: now, agentPids: Set(registry.filter { $0.alive }.map { $0.pid }))
            if !jobs.isEmpty { jobSeenAt = now }
        } else {
            jobs = []
        }

        awake.verify()          // the keeper may have stopped by itself (heat, battery, killed): Halo is then off
        safetyCheck(now: now)

        var i = StatusInputs()
        i.registry = registry
        i.hooks = hookSessions
        i.tracker = tracker
        i.ackAt = ackAt
        i.errorAckAt = max(ackAt, closedSince ?? 0)
        i.battery = battery
        i.autoOffPercent = settings.batteryAutoOff
        i.awakeProblem = awake.isOn ? awake.problem : nil
        i.jobs = jobs
        i.jobSeenAt = jobSeenAt
        i.now = now
        result = StatusEngine.compute(i)
        let pattern = LogoPattern.pattern(for: result.status, waitingFor: result.waitingSince.map { now - $0 },
                                          escalation: settings.escalation, escalateAfter: Env.escalateAfter)
        logo.lowBatteryOverlay = result.lowBattery && result.status != .lowBattery
        logo.update(pattern)
        updateIcon()
        if simulateSeconds != nil { simulationStep(now: now, pattern: pattern) }
    }

    /// Halo itself is on (a helper kept only for the test patterns does not count).
    var haloIsOn: Bool { awake.isOn && !demoKeptAwake }

    func updateIcon() {
        guard let b = statusItem.button else { return }
        b.image = haloIsOn ? iconOn : iconOff
        b.toolTip = haloIsOn ? "Halo is on — \(result.status.label)"
            : (demoKeptAwake ? "Halo test patterns — the Mac stays awake until they end" : "Halo is off")
    }

    // MARK: Hooks

    var claudeHooks: HookTarget { .claude() }
    var codexHooks: HookTarget { .codex() }

    func checkHooksAtLaunch() {
        // An earlier Halo hook set, or Halo moved: you already agreed, refresh quietly. Hooks you removed
        // yourself ("partial") are never re-added silently: the menu offers a repair instead.
        if HookInstaller.state(claudeHooks) == .outdated { _ = install(claudeHooks, quiet: true) }
        if HookInstaller.state(codexHooks) == .outdated { _ = install(codexHooks, quiet: true) }
        // Only ask people who use Claude Code (its folder exists), and only once.
        guard !settings.hooksAsked, FileManager.default.fileExists(atPath: Env.claudeDir.path),
              HookInstaller.state(claudeHooks) == .absent else { return }
        settings.hooksAsked = true
        DispatchQueue.main.async { self.askForClaudeHooks() }
    }

    func askForClaudeHooks() {
        let a = NSAlert()
        a.messageText = "Let Halo see your Claude Code agents?"
        a.informativeText = """
        Halo reads Claude Code's session list to know when an agent works or waits for you. \
        To also catch API errors and questions, it adds a few hooks to \(Self.tilde(claudeHooks.file.path)) \
        (your own hooks are kept and a backup is made).

        The hooks record event names, session ids, times, error codes and the project folder in ~/.halo. \
        Never your prompts, messages or code.

        You can add or remove them later in Settings.
        """
        a.addButton(withTitle: "Add Hooks")
        a.addButton(withTitle: "Don't Add")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { _ = install(claudeHooks) }
    }

    /// Returns true when the hooks are in place. Every failure says what really went wrong.
    @discardableResult
    func install(_ t: HookTarget, quiet: Bool = false) -> Bool {
        do {
            try HookInstaller.install(t)
            return true
        } catch {
            if !quiet { alert("Could not change \(Self.tilde(t.file.path))", error.localizedDescription) }
            return false
        }
    }

    func uninstall(_ t: HookTarget) {
        do { try HookInstaller.uninstall(t) }
        catch { alert("Could not remove the \(t.name) hooks from \(Self.tilde(t.file.path))", error.localizedDescription) }
    }

    @objc func installClaudeHooks() { install(claudeHooks) }
    @objc func removeClaudeHooks() { uninstall(claudeHooks) }
    @objc func installCodexHooks() {
        guard install(codexHooks) else { return }
        alert("Codex hooks added", "Open Codex and trust them with /hooks (Settings → Hooks in the Codex app). Codex skips new hooks until you do.")
    }
    @objc func removeCodexHooks() { uninstall(codexHooks) }

    // MARK: Test patterns

    @objc func playTestPatterns() {
        if !awake.isOn {
            guard awake.enable() else { alert("Could not keep the Mac awake", awake.problem ?? ""); return }
            demoKeptAwake = true
        }
        holdActivity(true)
        logo.startDemo(seconds: 90)
        demoEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logo.stopDemo()
                if self.demoKeptAwake {
                    self.demoKeptAwake = false
                    if !self.settings.haloOn { self.awake.disable(); self.holdActivity(false) }
                }
                self.updateIcon()
            }
        }
        demoEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: end)
        updateIcon()
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let on = haloIsOn
        if demoKeptAwake {
            let left = max(0, Int((logo.demoUntil ?? 0) - Date().timeIntervalSince1970))
            menu.addItem(info("Test patterns — the Mac stays awake for \(left) s more"))
        } else {
            menu.addItem(info(on ? "Halo is on — the Mac stays awake with the lid closed" : "Halo is off — normal sleep"))
        }
        menu.addItem(action(on ? "Turn Halo Off" : "Turn Halo On", #selector(toggle), key: "t"))
        for note in [awake.problem, safetyNote, sleepNote].compactMap({ $0 }) { menu.addItem(info("⚠︎ " + note)) }
        if !on && sleepStuck {
            menu.addItem(info("⚠︎ Sleep is disabled by a leftover setting (pmset disablesleep)"))
            menu.addItem(action("   Repair: Give Sleep Back to the Mac…", #selector(repairSleep)))
        }
        if on, settings.batteryAutoOff > 0 {
            menu.addItem(info("Turns off below \(settings.batteryAutoOff)% battery or if the Mac gets too hot"))
        }

        menu.addItem(.separator())
        if logo.isSupported {
            menu.addItem(info("Logo: " + logoLine()))
            if logo.demoRunning {
                let left = Int((logo.demoUntil ?? 0) - Date().timeIntervalSince1970)
                menu.addItem(info(lidWasClosed ? "Test patterns playing (\(left) s left)" : "Close the lid to see the test patterns (\(left) s left)"))
            } else {
                menu.addItem(action("Play Test Patterns", #selector(playTestPatterns)))
            }
        } else {
            menu.addItem(info("No lit logo on this Mac"))
        }

        menu.addItem(.separator())
        if result.rows.isEmpty {
            menu.addItem(info("No agents running"))
        } else {
            menu.addItem(info("Agents"))
            for r in result.rows.prefix(12) {
                menu.addItem(info("\(r.attention ? "◉" : (r.state == "working" ? "●" : "○")) \(r.label.count > 40 ? String(r.label.prefix(39)) + "…" : r.label) · \(r.state)"))
            }
        }

        if !jobs.isEmpty {
            menu.addItem(.separator())
            menu.addItem(info("Jobs"))
            for j in jobs.prefix(6) { menu.addItem(info("▸ \(j.label) · \(Int(j.cpu.rounded()))% CPU")) }
        }

        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let s = NSMenu()
        if logo.isSupported {
            s.addItem(check("Logo Light", settings.logoEnabled, #selector(toggleLogo)))
            s.addItem(check("   Show Status With the Lid Open", settings.logoLidOpen, #selector(toggleLidOpen)))
            for pct in [100, 60, 30] {
                let it = check("   Brightness \(pct)%", Int((settings.brightness * 100).rounded()) == pct, #selector(setBrightness(_:)))
                it.tag = pct
                s.addItem(it)
            }
            s.addItem(check("Quiet Hours (\(Settings.clock(settings.quietStart))–\(Settings.clock(settings.quietEnd)), 30%)", settings.quietHours, #selector(toggleQuiet)))
            s.addItem(check("Flash Faster After 10 min Waiting", settings.escalation, #selector(toggleEscalation)))
            s.addItem(.separator())
        }
        s.addItem(check("Show Jobs in Progress (CI Runners, Builds)", settings.showJobs, #selector(toggleJobs)))
        s.addItem(action("   Edit Watch List…", #selector(editWatchList)))
        s.addItem(.separator())
        s.addItem(info("Turn Off on Battery Below"))
        for pct in [10, 15, 20, 0] {
            let it = check(pct == 0 ? "   Never" : "   \(pct)%", settings.batteryAutoOff == pct, #selector(setBatteryAutoOff(_:)))
            it.tag = pct
            s.addItem(it)
        }
        s.addItem(.separator())
        addHookItems(s, claudeHooks, #selector(installClaudeHooks), #selector(removeClaudeHooks))
        addHookItems(s, codexHooks, #selector(installCodexHooks), #selector(removeCodexHooks))
        s.addItem(.separator())
        s.addItem(check("Open at Login", SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        settingsItem.submenu = s
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        menu.addItem(action("Quit Halo", #selector(quit), key: "q"))
    }

    func logoLine() -> String {
        if !(awake.isOn || logo.demoRunning) { return "off (Halo is off)" }
        if !settings.logoEnabled && !logo.demoRunning { return "off (turned off in Settings)" }
        if !lidWasClosed && !settings.logoLidOpen { return "\(result.status.label) · shows when the lid is closed" }
        switch logo.phase {
        case .released, .settling: return "lid closed, waiting for macOS to dim its logo…"
        case .armed: return LogoPattern.armed.label
        case .showing: return logo.demoRunning ? "test patterns" : logo.pattern.label
        }
    }

    func addHookItems(_ menu: NSMenu, _ t: HookTarget, _ add: Selector, _ remove: Selector) {
        switch HookInstaller.state(t) {
        case .installed:
            menu.addItem(info("\(t.name) hooks: installed ✓"))
            menu.addItem(action("   Remove \(t.name) Hooks", remove))
        case .unreadable:
            menu.addItem(info("\(t.name) hooks: \(Self.tilde(t.file.path)) cannot be read as JSON"))
        case .partial:
            menu.addItem(info("\(t.name) hooks: incomplete (some were removed)"))
            menu.addItem(action("   Repair \(t.name) Hooks", add))
            menu.addItem(action("   Remove \(t.name) Hooks", remove))
        case .outdated:
            menu.addItem(action("Update \(t.name) Hooks", add))
        case .absent:
            menu.addItem(action("Add \(t.name) Hooks…", add))
        }
        menu.addItem(info("   Folder: \(Self.tilde(t.file.deletingLastPathComponent().path))"))
        if t.agent == "codex" { menu.addItem(info("   Trust them in Codex with /hooks (untested)")) }
    }

    @objc func toggleLogo() { settings.logoEnabled.toggle(); logo.setActive(awake.isOn && !demoKeptAwake && settings.logoEnabled) }
    @objc func toggleJobs() { settings.showJobs.toggle() }
    @objc func editWatchList() {
        _ = jobTracker.watchList()   // writes the default list on first use
        NSWorkspace.shared.open(jobTracker.watchFile)
    }
    @objc func toggleLidOpen() { settings.logoLidOpen.toggle(); logo.frame() }
    @objc func setBrightness(_ sender: NSMenuItem) { settings.brightness = Double(sender.tag) / 100 }
    @objc func toggleQuiet() { settings.quietHours.toggle() }
    @objc func toggleEscalation() { settings.escalation.toggle() }
    @objc func setBatteryAutoOff(_ sender: NSMenuItem) { settings.batteryAutoOff = sender.tag }
    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        do { if svc.status == .enabled { try svc.unregister() } else { try svc.register() } }
        catch { alert("Could not change Open at Login", error.localizedDescription) }
    }
    @objc func quit() { shutdown(); NSApp.terminate(nil) }
    @objc func repairSleep() {
        if let failure = KeepAwake.repair() { alert("Could not give sleep back", failure) }
        sleepStuck = KeepAwake.sleepStuck
    }

    /// A clickable menu row that calls back into this delegate.
    func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let row = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        row.target = self
        return row
    }
    func check(_ title: String, _ on: Bool, _ sel: Selector) -> NSMenuItem {
        let it = action(title, sel)
        it.state = on ? .on : .off
        return it
    }
    /// A grey, read-only line of information.
    func info(_ title: String) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        row.isEnabled = false
        return row
    }
    func alert(_ title: String, _ text: String) {
        guard simulateSeconds == nil else { Env.simLog(["alert": title, "text": text]); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
    static func tilde(_ path: String) -> String {
        path.replacingOccurrences(of: Env.userHome.path, with: "~")
    }

    // MARK: Simulation (tests/simulate.py)

    func simulationStep(now: Double, pattern: LogoPattern) {
        let led = logo.output as? FakeLogoLED
        Env.simLog(["tick": true, "on": awake.isOn, "keeper": awake.pid.map { Int($0) } ?? 0,
                    "lidClosed": lidWasClosed, "status": result.status.rawValue, "pattern": pattern.rawValue,
                    "phase": logo.phase.rawValue, "logoPattern": logo.pattern.rawValue, "level": logo.lastLevel ?? -1,
                    "led": led?.level ?? -1, "writes": logo.writes, "failures": logo.failures,
                    "rows": result.rows.map { "\($0.label)|\($0.state)" }, "error": result.errorReason ?? "",
                    "safety": safetyNote ?? ""])
        let stop = Env.home.appendingPathComponent("sim-stop")
        if FileManager.default.fileExists(atPath: stop.path) || now - started > (simulateSeconds ?? 0) {
            try? FileManager.default.removeItem(at: stop)
            shutdown()
            Env.simLog(["event": "exit"])
            exit(0)
        }
        let toggleFile = Env.home.appendingPathComponent("sim-toggle")
        if FileManager.default.fileExists(atPath: toggleFile.path) {
            try? FileManager.default.removeItem(at: toggleFile)
            toggle()
        }
    }
}
