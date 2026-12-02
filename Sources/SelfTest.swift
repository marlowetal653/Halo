import Foundation

/// `Halo --selftest`: unit checks in temporary folders. Your real ~/.claude, ~/.codex, ~/.halo and
/// preferences are never touched. Prints "OK …" / "KO …", exits 1 on any failure.
@MainActor
func runSelfTest() -> Never {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("halo-selftest-\(getpid())", isDirectory: true)
    try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    setenv("HALO_HOME", tmp.appendingPathComponent("halo").path, 1)
    setenv("HALO_CLAUDE_DIR", tmp.appendingPathComponent("claude").path, 1)
    setenv("HALO_CODEX_HOME", tmp.appendingPathComponent("codex").path, 1)
    Env.ensureHome()
    var failed = 0, passed = 0
    func ok(_ name: String, _ cond: Bool) {
        print((cond ? "OK " : "KO ") + name)
        if cond { passed += 1 } else { failed += 1 }
    }
    func json(_ url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    // MARK: Patterns
    func risingEdges(_ p: LogoPattern, over secs: Double, above: Double) -> Int {
        var n = 0, was = false
        for t in stride(from: 0.0, to: secs, by: 0.005) {
            let on = LogoPattern.level(p, at: t) >= above
            if on && !was { n += 1 }
            was = on
        }
        return n
    }
    ok("pattern: needs you = 2 flashes per 1.5 s", risingEdges(.needsYou, over: 1.5, above: 0.9) == 2)
    ok("pattern: needs you (escalated) = 4 flashes per 1.5 s", risingEdges(.needsYouEscalated, over: 1.5, above: 0.9) == 4)
    ok("pattern: error = 3 blinks per 4 s", risingEdges(.error, over: 4, above: 0.5) == 3)
    ok("pattern: low battery = 1 dim blip per 6 s", risingEdges(.lowBattery, over: 6, above: 0.2) == 1
       && stride(from: 0.0, to: 6, by: 0.01).allSatisfy { LogoPattern.level(.lowBattery, at: $0) <= 0.25 })
    ok("pattern: working breathes between 15% and 70%",
       stride(from: 0.0, to: 6, by: 0.01).allSatisfy { (0.149...0.701).contains(LogoPattern.level(.working, at: $0)) }
       && abs(LogoPattern.level(.working, at: 1.5) - 0.7) < 0.001 && abs(LogoPattern.level(.working, at: 0) - 0.15) < 0.001)
    ok("pattern: all done steady, off dark", stride(from: 0.0, to: 6, by: 0.1).allSatisfy {
        LogoPattern.level(.allDone, at: $0) == 0.35 && LogoPattern.level(.off, at: $0) == 0 })
    ok("pattern: armed = 1 quick fade then dark", risingEdges(.armed, over: 1.5, above: 0.6) == 1 && LogoPattern.level(.armed, at: 1.1) == 0)
    ok("pattern: escalates only after 10 min, only if enabled",
       LogoPattern.pattern(for: .needsYou, waitingFor: 599, escalation: true, escalateAfter: 600) == .needsYou
       && LogoPattern.pattern(for: .needsYou, waitingFor: 600, escalation: true, escalateAfter: 600) == .needsYouEscalated
       && LogoPattern.pattern(for: .needsYou, waitingFor: 5000, escalation: false, escalateAfter: 600) == .needsYou
       && LogoPattern.pattern(for: .working, waitingFor: 5000, escalation: true, escalateAfter: 600) == .working)
    ok("pattern: demo plays every status pattern", Set(stride(from: 0.0, to: 50, by: 0.5).map { LogoPattern.demoPattern(at: $0) })
       == Set([.working, .job, .needsYou, .needsYouEscalated, .error, .lowBattery, .allDone, .off]))

    // MARK: Settings
    let settings = Settings(store: MemoryStore())
    ok("settings: defaults (off, logo on, 100%, quiet hours 23–7, escalation, auto-off 15%)",
       !settings.haloOn && settings.logoEnabled && settings.brightness == 1 && settings.quietHours
       && settings.quietStart == 1380 && settings.quietEnd == 420 && settings.escalation && settings.batteryAutoOff == 15)
    ok("quiet hours: wrap midnight", Settings.inQuietHours(minute: 23 * 60 + 30, start: 1380, end: 420)
       && Settings.inQuietHours(minute: 3 * 60, start: 1380, end: 420)
       && !Settings.inQuietHours(minute: 7 * 60, start: 1380, end: 420)
       && !Settings.inQuietHours(minute: 12 * 60, start: 1380, end: 420)
       && Settings.inQuietHours(minute: 13 * 60, start: 12 * 60, end: 14 * 60)
       && !Settings.inQuietHours(minute: 13 * 60, start: 600, end: 600))
    var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
    let night = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 1))!
    let noon = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 12))!
    settings.brightness = 0.6
    ok("quiet hours: cap 30% at night, setting by day",
       settings.quietActive(at: night, calendar: cal) && !settings.quietActive(at: noon, calendar: cal)
       && min(settings.brightness, Settings.quietCap) == 0.3)
    settings.quietHours = false
    ok("quiet hours: off → no cap", !settings.quietActive(at: night, calendar: cal))

    // MARK: Safety
    ok("safety: too hot → off", Safety.stopReason(battery: nil, autoOffPercent: 15, thermal: .serious) != nil
       && Safety.stopReason(battery: nil, autoOffPercent: 15, thermal: .critical) != nil
       && Safety.stopReason(battery: nil, autoOffPercent: 15, thermal: .fair) == nil)
    ok("safety: battery below the limit, unplugged → off; plugged in or 'never' → stays on",
       Safety.stopReason(battery: Battery(percent: 14, onBattery: true), autoOffPercent: 15, thermal: .nominal) != nil
       && Safety.stopReason(battery: Battery(percent: 14, onBattery: false), autoOffPercent: 15, thermal: .nominal) == nil
       && Safety.stopReason(battery: Battery(percent: 3, onBattery: true), autoOffPercent: 0, thermal: .nominal) == nil
       && Safety.stopReason(battery: Battery(percent: 15, onBattery: true), autoOffPercent: 15, thermal: .nominal) == nil)

    // MARK: Hook mode: privacy and file
    let payload = #"{"hook_event_name":"UserPromptSubmit","session_id":"abc-123","prompt":"my secret plan","cwd":"/Users/x/proj","transcript_path":"/t.jsonl","message":"hi","tool_input":{"command":"rm"}}"#
    let rec = HookMode.record(from: Data(payload.utf8), agent: "claude", now: 1)
    ok("hook: keeps only event, session, folder", rec?["ev"] as? String == "UserPromptSubmit" && rec?["sid"] as? String == "abc-123"
       && rec?["cwd"] as? String == "/Users/x/proj" && rec?["prompt"] == nil && rec?["message"] == nil
       && rec?["tool_input"] == nil && rec?["transcript_path"] == nil)
    ok("hook: tool name kept only for AskUserQuestion",
       HookMode.record(from: Data(#"{"hook_event_name":"PreToolUse","session_id":"s","tool_name":"Bash"}"#.utf8), agent: "claude", now: 1)?["tool"] == nil
       && HookMode.record(from: Data(#"{"hook_event_name":"PreToolUse","session_id":"s","tool_name":"AskUserQuestion"}"#.utf8), agent: "claude", now: 1)?["tool"] as? String == "AskUserQuestion")
    let fail = HookMode.record(from: Data(#"{"hook_event_name":"StopFailure","session_id":"s","error":"rate_limit","last_assistant_message":"secret"}"#.utf8), agent: "claude", now: 1)
    ok("hook: StopFailure keeps the cause, not the message", fail?["err"] as? String == "rate_limit" && fail?["last_assistant_message"] == nil)
    ok("hook: notification type kept", HookMode.record(from: Data(#"{"hook_event_name":"Notification","session_id":"s","notification_type":"permission_prompt","message":"x"}"#.utf8), agent: "claude", now: 1)?["nt"] as? String == "permission_prompt")
    ok("hook: unsafe session id, unknown agent or bad JSON → nothing",
       HookMode.record(from: Data(#"{"hook_event_name":"Stop","session_id":"../../etc"}"#.utf8), agent: "claude", now: 1) == nil
       && HookMode.record(from: Data(#"{"hook_event_name":"Stop","session_id":"\#(String(repeating: "a", count: 81))"}"#.utf8), agent: "claude", now: 1) == nil
       && HookMode.record(from: Data(#"{"hook_event_name":"Stop","session_id":"s"}"#.utf8), agent: "other", now: 1) == nil
       && HookMode.record(from: Data("not json".utf8), agent: "claude", now: 1) == nil)

    /// Starts `Halo --hook <agent>` with `body` on stdin (does not wait).
    func startHook(_ agent: String, _ body: String) -> Process? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        p.arguments = ["--hook", agent]
        var env = ProcessInfo.processInfo.environment
        env["HALO_HOME"] = Env.home.path
        p.environment = env
        let pipe = Pipe()
        p.standardInput = pipe
        p.standardOutput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        pipe.fileHandleForWriting.write(Data(body.utf8))
        try? pipe.fileHandleForWriting.close()
        return p
    }
    try? fm.removeItem(at: Env.events)
    // 20 hook processes running at the same time, like a burst of events from several agents.
    let burst = (0..<20).compactMap { startHook("claude", #"{"hook_event_name":"Stop","session_id":"par\#($0)"}"#) }
    burst.forEach { $0.waitUntilExit() }
    let codes = burst.map { $0.terminationStatus } + (burst.count == 20 ? [] : [-1])
    let garbageProcess = startHook("claude", "garbage")
    garbageProcess?.waitUntilExit()
    let garbage = garbageProcess?.terminationStatus ?? -1
    let lines = ((try? String(contentsOf: Env.events, encoding: .utf8)) ?? "").split(separator: "\n")
    let perms = ((try? fm.attributesOfItem(atPath: Env.events.path))?[.posixPermissions] as? NSNumber)?.intValue
    ok("hook mode: 20 concurrent hooks → 20 whole lines", lines.count == 20
       && lines.allSatisfy { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) != nil })
    ok("hook mode: always exits 0, even on garbage", garbage == 0 && codes.allSatisfy { $0 == 0 })
    ok("hook mode: events.jsonl is private (600)", perms == 0o600)

    // MARK: Event log
    let log = EventLog(url: Env.events)
    log.refresh()
    if let h = try? FileHandle(forWritingTo: Env.events) {
        h.seekToEndOfFile()
        h.write(Data(#"{"ts":\#(Date().timeIntervalSince1970),"agent":"claude","ev":"Stop","#.utf8))
        log.refresh()
        h.write(Data(#""sid":"half"}"#.utf8 + [0x0A]))
        try? h.close()
    }
    log.refresh()
    ok("event log: a half-written line is read once whole", log.events.filter { $0.sid == "half" }.count == 1 && log.events.count == 21)
    // Rotation: the log is renamed, never rewritten; readers follow it without losing or repeating a line.
    let rot = tmp.appendingPathComponent("rotation/events.jsonl")
    try? fm.createDirectory(at: rot.deletingLastPathComponent(), withIntermediateDirectories: true)
    let tNow = Date().timeIntervalSince1970
    func logRecord(_ sid: String, _ ts: Double, pad: Int = 0) -> [String: Any] {
        ["ts": ts, "agent": "claude", "ev": "Stop", "sid": sid, "pad": String(repeating: "x", count: pad)]
    }
    for i in 0..<400 { HookMode.append(logRecord("stale", tNow - 3 * 86400 + Double(i), pad: 300), to: rot) }
    HookMode.append(logRecord("before", tNow - 60), to: rot)
    let rlog = EventLog(url: rot)
    rlog.refresh(now: tNow)
    ok("event log: only the last 24 h stay in memory", rlog.events.map { $0.sid } == ["before"])
    EventLog.rotate(url: rot, maxBytes: 100_000)
    ok("event log: a large log is renamed to events.1.jsonl, not rewritten",
       !fm.fileExists(atPath: rot.path) && fm.fileExists(atPath: EventLog.previous(of: rot).path))
    HookMode.append(logRecord("late", tNow - 30), to: EventLog.previous(of: rot))  // a hook that opened just before the rename
    HookMode.append(logRecord("after", tNow - 10), to: rot)
    rlog.refresh(now: tNow)
    ok("event log: reader drains the renamed file, then follows the new one", rlog.events.map { $0.sid } == ["before", "late", "after"])
    rlog.refresh(now: tNow)
    ok("event log: nothing read twice", rlog.events.count == 3)
    let fresh = EventLog(url: rot)
    fresh.refresh(now: tNow); fresh.refresh(now: tNow)
    ok("event log: a new reader starts with the renamed file", fresh.events.map { $0.sid } == ["before", "late", "after"])
    let hookSide = tmp.appendingPathComponent("hookside/events.jsonl")
    try? fm.createDirectory(at: hookSide.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data(repeating: 0x0A, count: Int(EventLog.maxBytes) + 10).write(to: hookSide)
    HookMode.append(logRecord("fresh", tNow), to: hookSide)
    let hookSideNow = (try? String(contentsOf: hookSide, encoding: .utf8)) ?? ""
    ok("event log: hooks rotate a full log themselves (stays small while Halo is not running)",
       hookSideNow.contains("fresh") && hookSideNow.count < 1000 && fm.fileExists(atPath: EventLog.previous(of: hookSide).path))
    let missingLog = EventLog(url: tmp.appendingPathComponent("rotation/missing.jsonl"))
    missingLog.refresh(now: tNow); missingLog.refresh(now: tNow)
    ok("event log: no log yet → empty, no error", missingLog.events.isEmpty)

    // MARK: Hook sessions
    func E(_ t: Double, _ ev: String, agent: String = "claude", sid: String = "a", nt: String? = nil, err: String? = nil, tool: String? = nil) -> HookEvent {
        HookEvent(ts: t, agent: agent, ev: ev, sid: sid, nt: nt, err: err, tool: tool)
    }
    func fold(_ evs: [HookEvent]) -> HookSession? { HookFold.fold(evs).first }
    var seq = [E(100, "UserPromptSubmit")]
    ok("hooks: prompt → working", fold(seq)?.state == .working && fold(seq)?.lastWork == 100)
    seq.append(E(110, "PreToolUse", tool: "AskUserQuestion"))
    ok("hooks: AskUserQuestion → waiting", fold(seq)?.state == .waiting)
    seq.append(E(120, "Notification", nt: "idle_prompt"))
    ok("hooks: idle_prompt is not work and never clears a pending question", fold(seq)?.state == .waiting && fold(seq)?.lastWork == 110)
    ok("hooks: idle_prompt after an interrupted turn → idle (no Stop came)",
       fold([E(100, "UserPromptSubmit"), E(170, "Notification", nt: "idle_prompt")])?.state == .idle)
    ok("hooks: answered question → working again",
       fold([E(100, "UserPromptSubmit"), E(110, "PreToolUse", tool: "AskUserQuestion"), E(130, "PostToolUse", tool: "AskUserQuestion")])?.state == .working)
    let oneShot = fold([E(100, "UserPromptSubmit"), E(110, "StopFailure", err: "rate_limit"), E(111, "SessionEnd")])
    ok("hooks: SessionEnd right after an API error keeps the error", oneShot?.state == .ended && oneShot?.failedAt == 110 && oneShot?.failure == "rate_limit")
    seq.append(E(130, "Stop"))
    seq.append(E(140, "UserPromptSubmit"))
    seq.append(E(150, "Notification", nt: "permission_prompt"))
    ok("hooks: permission prompt → waiting", fold(seq)?.state == .waiting && fold(seq)?.stateSince == 150)
    seq.append(E(160, "Notification", nt: "elicitation_dialog"))
    ok("hooks: MCP form → still waiting since the first wait", fold(seq)?.state == .waiting && fold(seq)?.stateSince == 150)
    seq.append(E(170, "StopFailure", err: "overloaded"))
    ok("hooks: StopFailure → idle with the cause", fold(seq)?.state == .idle && fold(seq)?.failedAt == 170 && fold(seq)?.failure == "overloaded")
    seq.append(E(180, "UserPromptSubmit"))
    ok("hooks: later work clears the error", fold(seq)?.failedAt == nil)
    seq.append(E(190, "SessionEnd"))
    ok("hooks: SessionEnd → ended", fold(seq)?.state == .ended)
    let codex = HookFold.fold([E(100, "UserPromptSubmit", agent: "codex", sid: "c"), E(110, "PermissionRequest", agent: "codex", sid: "c")])
    ok("hooks: Codex PermissionRequest → waiting", codex.first?.state == .waiting && codex.first?.agent == "codex")
    let codex2 = HookFold.fold([E(100, "UserPromptSubmit", agent: "codex", sid: "c"), E(110, "PermissionRequest", agent: "codex", sid: "c"),
                                E(120, "PostToolUse", agent: "codex", sid: "c"), E(130, "Interrupt", agent: "codex", sid: "c")])
    ok("hooks: Codex answer → working, Interrupt → idle", HookFold.fold(Array([E(100, "UserPromptSubmit", agent: "codex", sid: "c"),
        E(110, "PermissionRequest", agent: "codex", sid: "c"), E(120, "PostToolUse", agent: "codex", sid: "c")])).first?.state == .working
       && codex2.first?.state == .idle && codex2.first?.lastWork == 120)
    ok("hooks: same session id, different agents stay apart",
       HookFold.fold([E(1, "UserPromptSubmit", agent: "codex", sid: "x"), E(2, "Stop", agent: "claude", sid: "x")]).count == 2)

    // MARK: Registry and tracker
    let reg = Env.claudeDir.appendingPathComponent("sessions", isDirectory: true)
    try? fm.createDirectory(at: reg, withIntermediateDirectories: true)
    try? Data(#"{"pid":111,"sessionId":"s1","status":"waiting","waitingFor":"permission","statusUpdatedAt":1000000,"name":"Fix login","cwd":"/p/app"}"#.utf8).write(to: reg.appendingPathComponent("111.json"))
    try? Data(#"{"pid":222,"sessionId":"s2","status":"busy","statusUpdatedAt":2000000,"cwd":"/p/api"}"#.utf8).write(to: reg.appendingPathComponent("222.json"))
    try? Data("{broken".utf8).write(to: reg.appendingPathComponent("333.json"))
    try? Data(#"{"pid":444}"#.utf8).write(to: reg.appendingPathComponent("444.json"))
    let read = ClaudeRegistry.read(dir: reg, alive: { pid, _ in pid == 111 })
    ok("registry: reads sessions, skips broken files", read.count == 2 && read[0].sessionId == "s1" && read[0].waitingFor == "permission"
       && read[0].statusSince == 1000 && read[0].alive && !read[1].alive && read[1].label == "api" && read[0].label == "Fix login")

    func R(_ sid: String, _ status: String, alive: Bool = true, since: Double = 0, waitingFor: String? = nil) -> RegistrySession {
        RegistrySession(pid: 1, sessionId: sid, status: status, waitingFor: waitingFor, statusSince: since, name: sid, cwd: "", alive: alive)
    }
    var tr = Tracker()
    tr.observe([R("ghost", "busy", alive: false)], now: 100)
    ok("tracker: a leftover file never seen alive is not a death", tr.diedAt.isEmpty)
    tr.observe([R("a", "busy")], now: 200)
    tr.observe([R("a", "busy", alive: false)], now: 300)
    tr.observe([R("a", "busy", alive: false)], now: 400)
    ok("tracker: seen alive, then dead mid-turn → death recorded once", tr.diedAt["a"] == 300 && tr.busySeenAt == 200)
    tr.observe([R("a", "busy")], now: 500)
    ok("tracker: alive again → death cleared", tr.diedAt["a"] == nil)
    tr.observe([R("b", "idle")], now: 600)
    tr.observe([R("b", "idle", alive: false)], now: 700)
    ok("tracker: dead at its prompt is a normal exit", tr.diedAt["b"] == nil)

    // MARK: Status engine
    func S(_ i: StatusInputs) -> StatusResult { StatusEngine.compute(i) }
    let T0 = 1_000_000.0
    var base = StatusInputs(); base.now = T0; base.ackAt = T0 - 600; base.errorAckAt = T0 - 600
    ok("status: nothing → off", S(base).status == .off)

    var i1 = base; i1.registry = [R("s", "waiting", since: T0 - 2 * 3600, waitingFor: "permission")]
    let r1 = S(i1)
    ok("status: registry waiting 2 h ago → still needs you (no timeout)", r1.status == .needsYou && r1.waitingSince == T0 - 7200)
    ok("status: agent row shows what it waits for", r1.rows.first?.state == "needs you (permission)" && r1.rows.first?.attention == true)
    var i2 = base; i2.registry = [R("s", "shell"), R("t", "idle")]
    ok("status: shell / idle are not waiting or working", S(i2).status == .off)
    var i3 = base; i3.registry = [R("s", "busy")]
    ok("status: registry busy → working", S(i3).status == .working)
    var i4 = base; i4.registry = [R("s", "busy")]
    i4.hooks = [HookSession(agent: "claude", sid: "s", state: .waiting, stateSince: T0 - 10, lastEvent: T0 - 10)]
    ok("status: registry wins over hooks for the same session", S(i4).status == .working)
    var i5 = base; i5.tracker.diedAt = ["s": T0 - 60]; i5.registry = [R("s", "busy", alive: false)]
    ok("status: agent died mid-turn → error with a reason", S(i5).status == .error && S(i5).errorReason?.contains("stopped") == true)
    i5.errorAckAt = T0 - 30
    ok("status: death before you last looked → no error", S(i5).status != .error)
    var i6 = base; i6.hooks = [HookSession(agent: "claude", sid: "h", state: .idle, stateSince: T0 - 50, lastEvent: T0 - 50,
                                           lastWork: T0 - 50, failedAt: T0 - 50, failure: "rate_limit")]
    ok("status: StopFailure → error naming the cause", S(i6).status == .error && S(i6).errorReason?.contains("rate_limit") == true)
    i6.errorAckAt = T0 - 10
    ok("status: error seen with the lid open is not replayed after closing", S(i6).status == .allDone)
    var i7 = base; i7.hooks = [HookSession(agent: "codex", sid: "c", state: .waiting, stateSince: T0 - 5 * 3600, lastEvent: T0 - 5 * 3600)]
    ok("status: Codex waiting 5 h → needs you", S(i7).status == .needsYou)
    i7.hooks[0].stateSince = T0 - 7 * 3600; i7.hooks[0].lastEvent = T0 - 7 * 3600
    ok("status: hook-only waiting over 6 h → no longer trusted", S(i7).status == .off)
    var i8 = base; i8.hooks = [HookSession(agent: "codex", sid: "c", state: .working, stateSince: T0 - 1800, lastEvent: T0 - 1800, lastWork: T0 - 1800)]
    ok("status: Codex working 30 min ago → working", S(i8).status == .working)
    i8.hooks[0].lastEvent = T0 - 2 * 3600; i8.hooks[0].lastWork = T0 - 2 * 3600
    ok("status: hook-only working over 1 h, before you looked → off", S(i8).status == .off)
    var i9 = base; i9.hooks = [HookSession(agent: "claude", sid: "d", state: .idle, stateSince: T0 - 100, lastEvent: T0 - 100, lastWork: T0 - 100)]
    ok("status: work finished since you looked → all done", S(i9).status == .allDone)
    i9.hooks[0].lastWork = T0 - 900
    i9.hooks[0].lastEvent = T0 - 100   // an idle_prompt or SessionEnd later is not work
    ok("status: only reminders since you looked → off", S(i9).status == .off)
    var i10 = base; i10.tracker.busySeenAt = T0 - 30
    ok("status: registry busy seen since you looked → all done", S(i10).status == .allDone)
    var i11 = base; i11.battery = Battery(percent: 18, onBattery: true); i11.registry = [R("s", "busy")]
    ok("status: low battery never hides working (shown as an overlay)", S(i11).status == .working && S(i11).lowBattery)
    var i11b = base; i11b.battery = Battery(percent: 18, onBattery: true)
    ok("status: low battery alone → the low-battery pattern", S(i11b).status == .lowBattery)
    i11.battery = Battery(percent: 18, onBattery: false)
    ok("status: plugged in → no low battery", S(i11).status == .working)
    i11.battery = Battery(percent: 21, onBattery: true)
    ok("status: low battery threshold = auto-off + 5", S(i11).status == .working)
    var i12 = base; i12.awakeProblem = "refused"; i12.registry = [R("s", "busy")]
    ok("status: keep-awake problem → error", S(i12).status == .error)
    var i13 = base
    i13.registry = [R("s", "waiting", since: T0 - 30), R("t", "busy")]
    i13.tracker.diedAt = ["u": T0 - 20]
    i13.battery = Battery(percent: 10, onBattery: true)
    ok("status: needs you beats everything", S(i13).status == .needsYou)
    var i14 = base
    i14.registry = [R("s", "waiting", since: T0 - 900)]
    i14.hooks = [HookSession(agent: "codex", sid: "c", state: .waiting, stateSince: T0 - 100, lastEvent: T0 - 100)]
    ok("status: escalation counts from the oldest wait", S(i14).waitingSince == T0 - 900)

    // Review fixes: reused pids, panels you opened, several records for one conversation.
    let myStart = ProcessCheck.startTime(getpid()) ?? 0
    ok("registry: kernel start time of this process is sane", myStart > Date().timeIntervalSince1970 - 3600 && myStart <= Date().timeIntervalSince1970)
    ok("registry: a process started after the file was written is a reused pid", ProcessCheck.isReused(processStart: 2000, fileStartedAt: 1000))
    ok("registry: the writer started just before its file → same process", !ProcessCheck.isReused(processStart: 998.5, fileStartedAt: 1000))
    ok("registry: no startedAt in the file → no verdict", !ProcessCheck.isReused(processStart: 2000, fileStartedAt: 0))
    var iDialog = base
    iDialog.registry = [R("p", "waiting", since: T0 - 120, waitingFor: "dialog open")]
    ok("status: a panel you opened (dialog open) is not 'needs you'", S(iDialog).status != .needsYou && S(iDialog).rows.first?.state == "dialog open")
    iDialog.hooks = [HookSession(agent: "claude", sid: "p", state: .idle, stateSince: T0 - 130, lastEvent: T0 - 110, lastNotice: T0 - 110)]
    ok("status: dialog open plus a notification asking for you → needs you", S(iDialog).status == .needsYou)
    var twin = Tracker()
    let alive1 = RegistrySession(pid: 10, sessionId: "same", status: "busy", waitingFor: nil, statusSince: 0, name: "", cwd: "", alive: true)
    let bg = RegistrySession(pid: 11, sessionId: "same", status: "busy", waitingFor: nil, statusSince: 0, name: "", cwd: "", alive: true)
    twin.observe([alive1, bg], now: 100)
    let bgDead = RegistrySession(pid: 11, sessionId: "same", status: "busy", waitingFor: nil, statusSince: 0, name: "", cwd: "", alive: false)
    twin.observe([alive1, bgDead], now: 110)
    twin.observe([alive1, bgDead], now: 120)
    ok("tracker: a dead record next to a live one of the same conversation is not a death", twin.diedAt.isEmpty)

    // MARK: Hook installers
    let claudeSettings = Env.claudeDir.appendingPathComponent("settings.json")
    let dot = tmp.appendingPathComponent("linked-config/claude-settings.json")
    try? fm.createDirectory(at: dot.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data(#"{"theme":"solarized","hooks":{"Stop":[{"hooks":[{"type":"command","command":"say done"}]}]}}"#.utf8).write(to: dot)
    try? fm.removeItem(at: claudeSettings)
    try? fm.createSymbolicLink(at: claudeSettings, withDestinationURL: dot)
    let fakeBin = "/Applications/Halo.app/Contents/MacOS/Halo"
    let ct = HookTarget.claude(binary: fakeBin)
    ok("installer: absent at first", HookInstaller.state(ct) == .absent)
    let installedOK = (try? HookInstaller.install(ct)) != nil
    ok("installer: Claude hooks installed", installedOK && HookInstaller.state(ct) == .installed)
    let doc = json(dot) ?? [:]
    let hk = doc["hooks"] as? [String: Any] ?? [:]
    ok("installer: your hooks and settings kept", doc["theme"] as? String == "solarized"
       && ((hk["Stop"] as? [[String: Any]]) ?? []).contains { ((($0["hooks"] as? [[String: Any]])?.first?["command"]) as? String) == "say done" })
    ok("installer: settings.json stays a symlink", (try? fm.destinationOfSymbolicLink(atPath: claudeSettings.path)) != nil)
    ok("installer: PreToolUse limited to AskUserQuestion, StopFailure present",
       ((hk["PreToolUse"] as? [[String: Any]])?.first?["matcher"] as? String) == "AskUserQuestion" && hk["StopFailure"] != nil
       && ((hk["Stop"] as? [[String: Any]])?.last?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int == 5)
    ok("installer: command never fails the agent", ct.command.hasSuffix("--hook claude 2>/dev/null || true"))
    let backup = dot.deletingLastPathComponent().appendingPathComponent(dot.lastPathComponent + ".halo-backup")
    let firstBackup = try? Data(contentsOf: backup)
    try? HookInstaller.install(ct)
    let stopGroups = (((json(dot)?["hooks"] as? [String: Any])?["Stop"]) as? [Any])?.count
    ok("installer: idempotent (no duplicates)", stopGroups == 2)
    try? HookInstaller.uninstall(ct); try? HookInstaller.install(ct)
    ok("installer: backup made once, never overwritten", firstBackup != nil && (try? Data(contentsOf: backup)) == firstBackup
       && String(decoding: firstBackup ?? Data(), as: UTF8.self).contains("say done"))
    let moved = HookTarget.claude(binary: "/Users/x/Applications/Halo.app/Contents/MacOS/Halo")
    ok("installer: Halo moved → outdated (refreshed quietly at launch)", HookInstaller.state(moved) == .outdated)
    // Upgrades are quiet only for sets Halo itself installed; hooks you removed are never re-added silently.
    let upFile = tmp.appendingPathComponent("upgrade/settings.json")
    let cur = HookTarget.claude(binary: fakeBin)
    let v010 = HookTarget(name: cur.name, agent: "claude", file: upFile,
                          specs: cur.specs.filter { $0.event != "PostToolUse" }, binary: fakeBin)
    let curHere = HookTarget(name: cur.name, agent: "claude", file: upFile, specs: cur.specs, binary: fakeBin)
    try? HookInstaller.install(v010)
    ok("installer: the 0.1.0 hook set → outdated (updated quietly)", HookInstaller.state(curHere) == .outdated)
    try? HookInstaller.install(curHere)
    ok("installer: update adds PostToolUse", HookInstaller.state(curHere) == .installed)
    if var doc = json(upFile), var hooks = doc["hooks"] as? [String: Any] {
        hooks["StopFailure"] = nil; doc["hooks"] = hooks
        try? JSONSerialization.data(withJSONObject: doc).write(to: upFile)
    }
    ok("installer: a hook you removed by hand → partial (repair offered, never re-added silently)", HookInstaller.state(curHere) == .partial)
    try? HookInstaller.install(moved)
    let cmds = ((json(dot)?["hooks"] as? [String: Any]) ?? [:]).values.flatMap { (($0 as? [[String: Any]]) ?? []).flatMap { (($0["hooks"] as? [[String: Any]]) ?? []).compactMap { $0["command"] as? String } } }
    ok("installer: upgrade replaces old entries", HookInstaller.state(moved) == .installed && !cmds.contains { $0.contains("/Applications/Halo.app/") && !$0.contains("/Users/x/") })
    try? HookInstaller.uninstall(moved)
    let after = json(dot) ?? [:]
    ok("installer: uninstall leaves only your hooks", HookInstaller.state(moved) == .absent
       && ((after["hooks"] as? [String: Any])?.keys.sorted() ?? []) == ["Stop"] && after["theme"] as? String == "solarized")
    let broken = Data(#"{"theme": "solarized",,"#.utf8)
    try? broken.write(to: dot)
    let threw = (try? HookInstaller.install(ct)) == nil
    ok("installer: invalid JSON → refused, file untouched", threw && (try? Data(contentsOf: dot)) == broken && HookInstaller.state(ct) == .unreadable)
    let cx = HookTarget.codex(binary: fakeBin)
    let codexOK = (try? HookInstaller.install(cx)) != nil
    let cdoc = json(Env.codexHome.appendingPathComponent("hooks.json"))?["hooks"] as? [String: Any] ?? [:]
    func timeout(_ ev: String) -> Int? { ((cdoc[ev] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int }
    ok("installer: Codex hooks.json created with its events", codexOK && HookInstaller.state(cx) == .installed
       && Set(cdoc.keys) == Set(["UserPromptSubmit", "PermissionRequest", "PostToolUse", "Stop", "SessionEnd", "Interrupt"]))
    ok("installer: Codex SessionEnd/Interrupt timeout 2 s, others 5 s", timeout("SessionEnd") == 2 && timeout("Interrupt") == 2 && timeout("Stop") == 5)
    let cperm = ((try? fm.attributesOfItem(atPath: Env.codexHome.appendingPathComponent("hooks.json").path))?[.posixPermissions] as? NSNumber)?.intValue
    ok("installer: a new hooks file is private (600)", cperm == 0o600)

    // MARK: Heavy jobs (CI runners, builds)
    ok("jobs: a pattern matches a whole path component", JobDetector.match("/usr/bin/make -j8", "make") == "make"
       && JobDetector.match("/opt/homebrew/bin/cmake ..", "make") == nil && JobDetector.match("/usr/bin/bundle exec", "bun") == nil)
    ok("jobs: wildcards name the job after the matched folder",
       JobDetector.match("/bin/bash /Users/me/Library/Application Support/galac6-ci/supervisor.sh web-1", "*-ci") == "galac6-ci")
    ok("jobs: Runner.Worker.dll matches Runner.Worker", JobDetector.match("/opt/runner/bin/Runner.Worker.dll spawnclient", "Runner.Worker") != nil)
    func P(_ pid: Int32, _ ppid: Int32, _ name: String, _ cpu: Double, heavySince: Double? = nil) -> ProcSample {
        ProcSample(pid: pid, ppid: ppid, name: name, cpu: cpu, heavySince: heavySince)
    }
    let jobLines: [Int32: String] = [
        10: "/bin/bash /Users/me/Library/Application Support/citadel-ci-runner/supervisor.sh 1",
        11: "/usr/bin/caffeinate -s /bin/bash supervisor.sh",
        12: "/opt/homebrew/bin/npm test",
        13: "/usr/local/bin/node jest",
        20: "/Users/me/.local/bin/claude",
        21: "/usr/bin/swift build",
        30: "/Applications/OrbStack.app/Contents/Frameworks/OrbStack Helper.app/Contents/MacOS/OrbStack Helper vmgr",
        31: "/usr/local/bin/docker run --rm web",
        40: "/usr/local/bin/ffmpeg -i in.mov out.mp4",
    ]
    let watch = JobDetector.parseWatchList(JobDetector.defaultWatchList)
    func J(_ samples: [ProcSample], agents: Set<Int32> = [], now: Double = 1000) -> [Job] {
        JobDetector.jobs(samples: samples, commandLine: { jobLines[$0] }, watch: watch, agentPids: agents, now: now)
    }
    let ciTree = [P(10, 1, "bash", 0), P(11, 10, "caffeinate", 0), P(12, 10, "npm", 5), P(13, 12, "node", 140)]
    ok("jobs: a busy CI runner tree is one job, named after the outermost watched process",
       J(ciTree).map { $0.label } == ["citadel-ci-runner"] && Int(J(ciTree).first?.cpu ?? 0) == 145)
    ok("jobs: an idle CI runner waiting for work is not a job", J([P(10, 1, "bash", 0.5), P(11, 10, "caffeinate", 0)]).isEmpty)
    ok("jobs: work started by an agent is the agent working, not a job", J([P(20, 1, "claude", 30), P(21, 20, "swift", 200)], agents: [20]).isEmpty)
    ok("jobs: an unlisted process at 90% for 40 s is a heavy job",
       J([P(40, 1, "ffmpeg", 90, heavySince: 960)]).first?.label == "heavy: ffmpeg")
    ok("jobs: …but not after only 10 s", J([P(40, 1, "ffmpeg", 90, heavySince: 990)]).isEmpty)
    ok("jobs: container work counts, named after the watched launcher",
       J([P(30, 1, "OrbStack Helper", 120), P(10, 1, "bash", 0), P(31, 10, "docker", 0)]).first?.label == "citadel-ci-runner · containers")
    ok("jobs: a quiet container VM is not a job", J([P(30, 1, "OrbStack Helper", 12)]).isEmpty)
    ok("jobs: Halo and the Claude app are never jobs",
       J([P(50, 1, "Halo", 99, heavySince: 900), P(51, 1, "Claude Helper (Renderer)", 99, heavySince: 900)]).isEmpty)
    ok("pattern: a job = one soft tick every 2 s over a dim floor", risingEdges(.job, over: 6, above: 0.3) == 3
       && stride(from: 0.0, to: 6, by: 0.01).allSatisfy { (0.059...0.461).contains(LogoPattern.level(.job, at: $0)) }
       && abs(LogoPattern.level(.job, at: 1.5) - 0.06) < 0.001)
    var iJob = base
    iJob.jobs = [Job(id: "x", label: "citadel-ci-runner", cpu: 150)]
    iJob.jobSeenAt = T0
    ok("status: a job alone → job", S(iJob).status == .job)
    iJob.registry = [R("s", "busy")]
    ok("status: agents working outrank a job", S(iJob).status == .working)
    var iJobDone = base
    iJobDone.jobSeenAt = T0 - 30
    ok("status: a job finished since you looked → all done", S(iJobDone).status == .allDone)
    var iTurn = base
    iTurn.tracker.busySeenAt = T0 - 60                      // the agent worked, then finished
    iTurn.jobs = [Job(id: "dev", label: "npm", cpu: 40)]     // a dev server keeps running
    iTurn.jobSeenAt = T0
    ok("status: agent done + a job still running → all done (your turn beats the job)", S(iTurn).status == .allDone)
    iTurn.ackAt = T0 - 10                                   // you opened the lid since: seen
    ok("status: …after you looked, the running job shows", S(iTurn).status == .job)

    // MARK: Reliable keep-awake (root keeper)
    let leaseDir = tmp.appendingPathComponent("lease")
    try? fm.createDirectory(at: leaseDir, withIntermediateDirectories: true)
    let leasePath = leaseDir.appendingPathComponent("keeper.lease").path
    ok("keeper: no lease → not valid", !keeperLeaseValid(leasePath, uid: getuid()))
    fm.createFile(atPath: leasePath, contents: Data())
    ok("keeper: your regular lease file → valid", keeperLeaseValid(leasePath, uid: getuid()))
    ok("keeper: a lease owned by someone else → not valid", !keeperLeaseValid(leasePath, uid: getuid() + 1))
    let linkPath = leaseDir.appendingPathComponent("link.lease").path
    try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: leasePath)
    ok("keeper: a symlinked lease → not valid (root never follows links)", !keeperLeaseValid(linkPath, uid: getuid()))
    let calm = ProcessInfo.ThermalState.nominal
    ok("keeper: everything fine → keeps the Mac awake",
       keeperStopReason(leaseValid: true, appAlive: true, thermal: calm, battery: Battery(percent: 50, onBattery: true), autoOff: 15) == nil)
    ok("keeper: lease gone → stops", keeperStopReason(leaseValid: false, appAlive: true, thermal: calm, battery: nil, autoOff: 15) != nil)
    ok("keeper: app gone → stops", keeperStopReason(leaseValid: true, appAlive: false, thermal: calm, battery: nil, autoOff: 15) != nil)
    ok("keeper: serious heat → stops", keeperStopReason(leaseValid: true, appAlive: true, thermal: .serious, battery: nil, autoOff: 15) == "too hot")
    ok("keeper: battery below auto-off → stops",
       keeperStopReason(leaseValid: true, appAlive: true, thermal: calm, battery: Battery(percent: 12, onBattery: true), autoOff: 15) != nil
       && keeperStopReason(leaseValid: true, appAlive: true, thermal: calm, battery: Battery(percent: 12, onBattery: false), autoOff: 15) == nil
       && keeperStopReason(leaseValid: true, appAlive: true, thermal: calm, battery: Battery(percent: 5, onBattery: true), autoOff: 0) == nil)
    let cmd = Keeper.submitCommand(binary: "/Apps/My Halo's/Halo", appPid: 42, uid: 501, lease: "/Users/o'neil/.halo/keeper.lease", autoOff: 15)
    ok("keeper: launchd command quotes paths with spaces and quotes",
       cmd.contains(#"'/Apps/My Halo'\''s/Halo' '--keeper' '42' '501' '/Users/o'\''neil/.halo/keeper.lease' '15'"#)
       && cmd.hasPrefix("/bin/launchctl remove app.halo.keeper"))
    ok("keeper: AppleScript string escapes quotes and backslashes", KeepAwake.appleScriptString(#"a "b" \c"#) == #""a \"b\" \\c""#)

    // MARK: Logo controller (fake LED, manual clock and lid)
    let led = FakeLogoLED()
    var now = 5000.0, closed = false, cap = 1.0
    let light = LogoLight(output: led, lidClosed: { closed }, clock: { now })
    light.cap = { cap }
    light.setActive(true)
    light.update(.working)
    ok("logo: lid open → no write", led.writes == 0 && light.phase == .released)
    closed = true; light.frame()
    ok("logo: lid closed → armed at once, no waiting", light.phase == .armed)
    now += 0.5; light.frame()
    ok("logo: armed writes the LED", led.level > 0.6)
    led.macOSSwitchesOff(); now += 0.004; light.frame()
    ok("logo: macOS fighting right after the close → rewritten at once (burst)", led.level > 0 && light.reclaims >= 1)
    now += 0.6; light.frame()
    ok("logo: then the status pattern within ~1 s of the close", light.phase == .showing && (0.149...0.701).contains(led.level))
    light.update(.needsYou)
    ok("logo: new pattern starts at its beginning", led.level == 1)
    now += 0.2; light.frame()
    let reclaimsBefore = light.reclaims
    led.macOSSwitchesOff()
    now += 0.01; light.frame()
    ok("logo: LED switched off by macOS → lit again and counted", light.reclaims == reclaimsBefore + 1 && led.level > 0)
    cap = 0.3
    light.update(.allDone); now += 0.1; light.frame()
    ok("logo: brightness cap applied", abs(led.level - 0.35 * 0.3) < 0.001)
    let writesBefore = led.writes
    closed = false; light.frame()
    // The off-write is refused by the real LED once the physical lid is open; macOS takes it back.
    ok("logo: lid opened → handed back to macOS", light.phase == .released && led.writes == writesBefore + 1 && light.lastLevel == nil)
    closed = true; led.macOSSwitchesOff(); light.frame(); now += 1.1; light.frame()
    ok("logo: closed again → armed again, then shown", light.phase == .showing && led.level > 0)
    light.setActive(false)
    ok("logo: Halo off with the lid closed → LED off and released", led.level == 0 && light.phase == .released)
    now += 30; light.frame()
    ok("logo: stays dark while off", led.level == 0 && light.phase == .released)
    light.startDemo(seconds: 90)
    now += 0.1; light.frame(); now += 1.1; light.frame()
    ok("logo: test patterns play even while off", light.phase == .showing && light.demoRunning)
    now += 100; light.frame()
    ok("logo: test patterns end by themselves", !light.demoRunning && led.level == 0 && light.phase == .released)
    light.setActive(true); light.update(.working); now += 11; light.frame(); now += 3.1; light.frame()
    let litBeforeQuit = led.level > 0
    light.shutdown()
    ok("logo: quit → LED off", litBeforeQuit && led.level == 0 && light.phase == .released)
    // Lid-open mode: drives the logo with the lid open, then puts macOS's own level back.
    let openLED = FakeLogoLED()
    _ = openLED.write(0.8)                        // macOS's own glow with the lid open
    var openNow = 9000.0, openClosed = false, openMode = true
    let openLight = LogoLight(output: openLED, lidClosed: { openClosed }, clock: { openNow })
    openLight.lidOpenMode = { openMode }
    openLight.setActive(true); openLight.update(.working)
    ok("logo: lid-open mode waits a moment before driving", openLight.phase == .settling && openLED.level == 0.8)
    openNow += 1.1; openLight.frame()
    ok("logo: lid-open mode shows the status with the lid open", openLight.phase == .showing && (0.149...0.701).contains(openLED.level)
       && openLED.openLidWrites)
    openMode = false; openNow += 0.1; openLight.frame()
    ok("logo: lid-open mode off → macOS's own level is put back", openLight.phase == .released && openLED.level == 0.8
       && !openLED.openLidWrites)
    openMode = true; openNow += 0.1; openLight.frame(); openNow += 1.1; openLight.frame()
    openClosed = true; openLED.macOSSwitchesOff(); openNow += 0.1; openLight.frame()
    ok("logo: lid closed during a lid-open drive → armed like a normal close", openLight.phase == .armed && !openLED.openLidWrites)
    openLight.shutdown()
    // Low battery overlay: a dark gap and a blip every 10 s, the pattern in between.
    let batLED = FakeLogoLED()
    var batNow = 20_000.0
    let batLight = LogoLight(output: batLED, lidClosed: { true }, clock: { batNow })
    batLight.setActive(true); batLight.update(.allDone)
    batNow += 0.6; batLight.frame(); batNow += 3.1; batLight.frame()
    batLight.lowBatteryOverlay = true
    batNow = 20_010.2; batLight.frame()
    let gap = batLED.level
    batNow = 20_010.45; batLight.frame()
    let blip = batLED.level
    batNow = 20_013.0; batLight.frame()
    ok("logo: low battery overlay = dark gap, blip, then the pattern", gap == 0 && abs(blip - 0.25) < 0.001 && abs(batLED.level - 0.35) < 0.001)
    batLight.shutdown()
    let none = LogoLight(output: nil, lidClosed: { true }, clock: { now })
    none.setActive(true); none.update(.needsYou)
    ok("logo: Mac without the lit logo → nothing happens", !none.isSupported && none.phase == .released && none.writes == 0)
    ok("logo: never the real LED in a dry run", { setenv("HALO_DRYRUN", "1", 1); defer { unsetenv("HALO_DRYRUN") }
        return !(LogoLight.defaultOutput() is LogoLED) }())

    try? fm.removeItem(at: tmp)
    print(failed == 0 ? "selftest: all \(passed) checks OK" : "selftest: \(failed) failed, \(passed) passed")
    exit(failed == 0 ? 0 : 1)
}
