import Foundation
import Darwin

// MARK: - Claude Code's live registry (~/.claude/sessions/<pid>.json)
//
// Claude Code keeps one file per running session with its status: busy (a turn is running),
// waiting (a permission dialog, a question or a form waits for you), idle or shell (at its prompt).
// It is the most reliable signal: it changes the moment you answer, and it has no timeout.

struct RegistrySession: Equatable {
    let pid: Int32
    let sessionId: String
    let status: String
    let waitingFor: String?
    let statusSince: Double
    let name: String
    let cwd: String
    let alive: Bool
    /// When Claude Code wrote this session's file (s): used to tell a reused pid from the real process.
    var startedAt: Double = 0

    var label: String {
        if !name.isEmpty { return name }
        return cwd.isEmpty ? "Claude Code" : URL(fileURLWithPath: cwd).lastPathComponent
    }
}

enum ProcessCheck {
    static func exists(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    static func path(_ pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// When the process started (s since 1970), from the kernel.
    static func startTime(_ pid: Int32) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    /// Alive and really the Claude Code process that wrote the registry file. A crashed session leaves its
    /// file behind, and its pid can later belong to another program (an MCP server running node, say):
    /// that process started after the file was written, so it is not the session.
    static func isClaude(_ pid: Int32, startedAt: Double) -> Bool {
        guard exists(pid) else { return false }
        if Env.dryRun { return true }
        guard let p = path(pid)?.lowercased(),
              p.contains("claude") || p.hasSuffix("/node") || p.hasSuffix("/bun") else { return false }
        if let began = startTime(pid), isReused(processStart: began, fileStartedAt: startedAt) { return false }
        return true
    }

    /// The file was written by a process that started before it (a second or two). A process that started
    /// clearly after the file was written cannot be the one that wrote it.
    static func isReused(processStart: Double, fileStartedAt: Double) -> Bool {
        fileStartedAt > 0 && processStart > fileStartedAt + 5
    }
}

enum ClaudeRegistry {
    static var dir: URL { Env.claudeDir.appendingPathComponent("sessions", isDirectory: true) }

    static func read(dir: URL = ClaudeRegistry.dir,
                     alive: (Int32, Double) -> Bool = ProcessCheck.isClaude(_:startedAt:)) -> [RegistrySession] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.filter { $0.hasSuffix(".json") }.compactMap { f in
            guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent(f).path),
                  let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let pid = (j["pid"] as? NSNumber)?.int32Value,
                  let sid = j["sessionId"] as? String, !sid.isEmpty else { return nil }
            let since = (j["statusUpdatedAt"] as? NSNumber)?.doubleValue ?? (j["updatedAt"] as? NSNumber)?.doubleValue ?? 0
            let startedAt = ((j["startedAt"] as? NSNumber)?.doubleValue ?? 0) / 1000
            return RegistrySession(pid: pid, sessionId: sid, status: j["status"] as? String ?? "?",
                                   waitingFor: (j["waitingFor"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                   statusSince: since / 1000, name: j["name"] as? String ?? "",
                                   cwd: j["cwd"] as? String ?? "", alive: alive(pid, startedAt), startedAt: startedAt)
        }.sorted { $0.sessionId < $1.sessionId }
    }
}

// MARK: - Hook mode: `Halo --hook claude|codex`
//
// Claude Code and Codex run this on lifecycle events with a JSON payload on stdin. Halo keeps only
// what the light needs: event name, session id, notification type, error cause, folder.
// Never prompts, messages, tool input or output.

enum HookMode {
    static func run(agent: String) -> Never {
        let data = FileHandle.standardInput.readData(ofLength: 1 << 20)
        if let rec = record(from: data, agent: agent, now: Date().timeIntervalSince1970) { append(rec) }
        exit(0)  // never fail the agent's hook
    }

    /// Letters, digits, - and _ only, at most 80 characters.
    static func sanitize(_ s: String?, max: Int = 80) -> String? {
        guard let s, !s.isEmpty, s.count <= max,
              s.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" })
        else { return nil }
        return s
    }

    static func record(from data: Data, agent: String, now: Double) -> [String: Any]? {
        guard agent == "claude" || agent == "codex",
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ev = sanitize(o["hook_event_name"] as? String, max: 40),
              let sid = sanitize(o["session_id"] as? String) else { return nil }
        var rec: [String: Any] = ["ts": now, "agent": agent, "ev": ev, "sid": sid]
        if let nt = sanitize(o["notification_type"] as? String, max: 40) { rec["nt"] = nt }
        if ev == "StopFailure" { rec["err"] = sanitize(o["error"] as? String, max: 60) ?? "unknown" }
        if let tool = o["tool_name"] as? String, tool == "AskUserQuestion" { rec["tool"] = tool }
        if let cwd = o["cwd"] as? String, cwd.hasPrefix("/"), cwd.count <= 300 { rec["cwd"] = cwd }
        return rec
    }

    /// Appends one record as one line. Records are a few hundred bytes, so a single write(2) on an
    /// O_APPEND descriptor lands whole even when several agents fire hooks at the same moment.
    /// The log is private (0600) and never followed through a symlink.
    static func append(_ rec: [String: Any], to url: URL = Env.events) {
        guard let json = try? JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        let bytes = [UInt8](json) + [0x0A]
        func openLog() -> Int32 { open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600) }
        var fd = openLog()
        if fd == -1 && errno == ENOENT { Env.ensureHome(); fd = openLog() }
        guard fd != -1 else { return }
        // Hooks keep logging while Halo is not running: rotate here too, so the log stays small on disk.
        var st = stat()
        if fstat(fd, &st) == 0, st.st_size > EventLog.maxBytes {
            close(fd)
            EventLog.rotate(url: url)
            fd = openLog()
            guard fd != -1 else { return }
        }
        defer { close(fd) }
        bytes.withUnsafeBufferPointer { _ = write(fd, $0.baseAddress, $0.count) }
    }
}

// MARK: - Event log (~/.halo/events.jsonl)

struct HookEvent: Equatable {
    let ts: Double
    let agent: String
    let ev: String
    let sid: String
    let nt: String?
    let err: String?
    let tool: String?
    let cwd: String?

    init?(_ j: [String: Any]) {
        guard let ts = (j["ts"] as? NSNumber)?.doubleValue, let ev = j["ev"] as? String,
              let sid = j["sid"] as? String else { return nil }
        self.init(ts: ts, agent: j["agent"] as? String ?? "claude", ev: ev, sid: sid, nt: j["nt"] as? String,
                  err: j["err"] as? String, tool: j["tool"] as? String, cwd: j["cwd"] as? String)
    }

    init(ts: Double, agent: String = "claude", ev: String, sid: String, nt: String? = nil,
         err: String? = nil, tool: String? = nil, cwd: String? = nil) {
        self.ts = ts; self.agent = agent; self.ev = ev; self.sid = sid
        self.nt = nt; self.err = err; self.tool = tool; self.cwd = cwd
    }
}

/// Reads the hook log as it grows and keeps the last 24 hours of events in memory.
///
/// The log is never rewritten. When it gets large, `rotate` renames it to `events.1.jsonl` and the next
/// hook starts a fresh file. The reader holds the file open, so after a rotation it first finishes the
/// renamed file, then moves to the new one (detected by inode): no line is ever lost or read twice.
final class EventLog {
    let url: URL
    private(set) var events: [HookEvent] = []
    private var file: FileHandle?
    private var inode: UInt64 = 0
    private var pending = Data()   // bytes after the last newline (a hook still writing its line)
    private var started = false
    static let window: Double = 24 * 3600
    /// Rotation size: at most about twice this on disk (events.jsonl + events.1.jsonl).
    static let maxBytes: Int64 = 5_000_000

    init(url: URL = Env.events) { self.url = url }
    deinit { try? file?.close() }

    static func previous(of url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("1").appendingPathExtension(url.pathExtension)
    }

    func refresh(now: Double = Date().timeIntervalSince1970) {
        if !started {
            started = true
            // First read: the previous file (if a rotation happened) holds the older part of the window.
            if let old = try? FileHandle(forReadingFrom: Self.previous(of: url)) {
                ingest((try? old.readToEnd()) ?? Data(), now: now)
                ingest(Data([0x0A]), now: now)   // a torn last line there never joins the new file
                try? old.close()
            }
            attach()
        }
        if let f = file { ingest((try? f.readToEnd()) ?? Data(), now: now) }
        // Rotated or deleted under us: what we drained above was the old file's tail; switch over.
        let current = Self.inode(of: url)
        if file == nil || current != inode {
            if !pending.isEmpty { ingest(Data([0x0A]), now: now) }
            try? file?.close()
            file = nil
            if current != 0, attach(), let f = file { ingest((try? f.readToEnd()) ?? Data(), now: now) }
        }
        let cutoff = now - Self.window
        if let oldest = events.first, oldest.ts < cutoff { events.removeAll { $0.ts < cutoff } }
    }

    @discardableResult
    private func attach() -> Bool {
        guard let f = try? FileHandle(forReadingFrom: url) else { return false }
        file = f
        var st = stat()
        inode = fstat(f.fileDescriptor, &st) == 0 ? UInt64(st.st_ino) : 0
        return true
    }

    private static func inode(of url: URL) -> UInt64 {
        var st = stat()
        return lstat(url.path, &st) == 0 ? UInt64(st.st_ino) : 0
    }

    /// Adds every complete line; keeps an unfinished one for the next call.
    private func ingest(_ data: Data, now: Double) {
        guard !data.isEmpty else { return }
        pending.append(data)
        let cutoff = now - Self.window
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending = Data(pending[pending.index(after: newline)...])
            guard !line.isEmpty,
                  let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let event = HookEvent(object), event.ts >= cutoff else { continue }
            events.append(event)
        }
    }

    /// Past `maxBytes`, rename the log to events.1.jsonl (replacing an older one). Hooks that write
    /// during the rename still land in a file the reader drains.
    static func rotate(url: URL = Env.events, maxBytes: Int64 = EventLog.maxBytes) {
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_size > maxBytes else { return }
        let previous = previous(of: url)
        try? FileManager.default.removeItem(at: previous)
        _ = rename(url.path, previous.path)
    }
}

// MARK: - Hook sessions

enum HookState: String { case working, waiting, idle, ended }

struct HookSession: Equatable {
    let agent: String
    let sid: String
    var state: HookState = .idle
    var stateSince: Double = 0
    var lastEvent: Double = 0
    /// Last real work (prompt, tool, answer, end of turn). Not idle reminders or session start/end.
    var lastWork: Double?
    /// The last turn ended on an API error (Claude Code StopFailure) and nothing happened since.
    var failedAt: Double?
    var failure: String?
    var cwd: String?
    /// Last notification that asks for you (anything but the idle reminder).
    var lastNotice: Double?

    var key: String { agent + ":" + sid }
    var label: String {
        let base = agent == "codex" ? "Codex" : "Claude Code"
        return cwd.map { "\(base) · \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? base
    }
}

enum HookFold {
    static func fold(_ events: [HookEvent]) -> [HookSession] {
        var map: [String: HookSession] = [:]
        for e in events.sorted(by: { $0.ts < $1.ts }) {
            let key = e.agent + ":" + e.sid
            var s = map[key] ?? HookSession(agent: e.agent, sid: e.sid)
            func go(_ st: HookState) { if s.state != st { s.state = st; s.stateSince = e.ts } }
            func worked() { s.lastWork = e.ts; s.failedAt = nil; s.failure = nil }
            if let c = e.cwd { s.cwd = c }
            switch e.ev {
            case "UserPromptSubmit":
                go(.working); worked()
            case "PreToolUse" where e.tool == "AskUserQuestion":
                go(.waiting); worked()          // a question waits for you
            case "PreToolUse", "PostToolUse", "PostToolUseFailure":
                go(.working); worked()
            case "PermissionRequest":
                go(.waiting); worked()          // Codex asks before running something
            case "Notification":
                if e.nt == "idle_prompt" {
                    // Sent once the prompt has sat idle for a while: no turn is running any more (also after
                    // an Esc, which fires no Stop). A reminder, not work. A pending question or permission
                    // stays "waiting": missing a real request is worse than a late "needs you".
                    if s.state == .working { go(.idle) }
                } else {
                    if e.nt != nil { s.lastNotice = e.ts }
                    if e.nt == "permission_prompt" || e.nt == "elicitation_dialog" { go(.waiting) }
                }
            case "Stop":
                go(.idle); worked()
            case "Interrupt":
                go(.idle)
            case "StopFailure":
                go(.idle); s.lastWork = e.ts
                s.failedAt = e.ts
                s.failure = e.err ?? "API error"
            case "SessionEnd":
                go(.ended)   // keeps an API error: a one-shot run that failed must not look "done"
            case "SessionStart":
                if s.state == .ended { go(.idle) }
            default:
                break
            }
            s.lastEvent = e.ts
            map[key] = s
        }
        return map.values.sorted { $0.key < $1.key }
    }
}

// MARK: - What Halo remembers between polls (updated at every poll, lid open or closed)

struct Tracker: Equatable {
    /// Registry records ("pid:session") seen alive. A leftover file never seen alive is ignored.
    var seenAlive = Set<String>()
    /// Session → when Halo found it dead in the middle of a turn (busy or waiting, no clean exit).
    var diedAt: [String: Double] = [:]
    /// Last time any live Claude session was busy.
    var busySeenAt: Double?
    /// Session → when Halo first saw it waiting (used when the registry has no timestamp).
    var waitingSeen: [String: Double] = [:]

    mutating func observe(_ registry: [RegistrySession], now: Double) {
        var waitingNow = Set<String>()
        // One conversation can have several records (a background job and an interactive session):
        // a live record means the conversation is fine, whatever stale file sits next to it.
        let liveSessions = Set(registry.filter { $0.alive }.map { $0.sessionId })
        for r in registry {
            let record = "\(r.pid):\(r.sessionId)"
            if r.alive {
                seenAlive.insert(record)
                diedAt[r.sessionId] = nil
                if r.status == "busy" { busySeenAt = now }
                if r.status == "waiting" { waitingNow.insert(r.sessionId); waitingSeen[r.sessionId] = waitingSeen[r.sessionId] ?? now }
            } else if seenAlive.contains(record), !liveSessions.contains(r.sessionId),
                      r.status == "busy" || r.status == "waiting" {
                diedAt[r.sessionId] = diedAt[r.sessionId] ?? now
            }
        }
        waitingSeen = waitingSeen.filter { waitingNow.contains($0.key) }
        diedAt = diedAt.filter { now - $0.value < 24 * 3600 }
    }
}

// MARK: - The status (pure function)

struct StatusInputs {
    var registry: [RegistrySession] = []
    var hooks: [HookSession] = []
    var tracker = Tracker()
    /// Last time you looked: lid opened, or Halo turned on. "All done" counts work after it.
    var ackAt: Double = 0
    /// Errors count after this: ackAt, or the start of the current closed-lid period (you saw the screen until then).
    var errorAckAt: Double = 0
    var battery: Battery?
    var autoOffPercent = 15
    var awakeProblem: String?
    /// Heavy jobs running now (CI runners, builds), and the last time one was seen.
    var jobs: [Job] = []
    var jobSeenAt: Double?
    var now: Double = 0
}

struct AgentRow: Equatable {
    let id: String
    let label: String
    let state: String
    let attention: Bool
}

struct StatusResult: Equatable {
    var status: LogoStatus = .off
    /// Since when the oldest "needs you" has waited.
    var waitingSince: Double?
    var rows: [AgentRow] = []
    /// Why "error" (for the menu).
    var errorReason: String?
    /// Unplugged and close to the auto-off level: an overlay on the pattern, never hiding the agents.
    var lowBattery = false
    var jobs: [Job] = []
    static let empty = StatusResult()
}

enum StatusEngine {
    static let hookWaitingLimit: Double = 6 * 3600
    static let hookWorkingLimit: Double = 3600

    static func compute(_ i: StatusInputs) -> StatusResult {
        var needsYou = false, failed = false, working = false, worked = false
        var waitingSince: Double?
        var reason: String?
        var rows: [AgentRow] = []
        func waited(_ t: Double) { waitingSince = min(waitingSince ?? t, t) }

        // Claude Code registry: authoritative for the sessions it lists.
        for r in i.registry where r.alive {
            switch r.status {
            case "waiting":
                // "dialog open" is often a panel you opened yourself (/usage, /config): not a request,
                // unless Claude Code also sent a notification asking for you since it opened.
                let since = r.statusSince > 0 ? r.statusSince : (i.tracker.waitingSeen[r.sessionId] ?? i.now)
                let asked = i.hooks.contains { $0.agent == "claude" && $0.sid == r.sessionId && ($0.lastNotice ?? 0) >= since - 2 }
                if r.waitingFor == "dialog open" && !asked {
                    rows.append(AgentRow(id: r.sessionId, label: r.label, state: "dialog open", attention: false))
                    break
                }
                needsYou = true
                waited(since)
                rows.append(AgentRow(id: r.sessionId, label: r.label, state: "needs you" + (r.waitingFor.map { " (\($0))" } ?? ""), attention: true))
            case "busy":
                working = true
                rows.append(AgentRow(id: r.sessionId, label: r.label, state: "working", attention: false))
            default:
                rows.append(AgentRow(id: r.sessionId, label: r.label, state: "idle", attention: false))
            }
        }
        for (sid, t) in i.tracker.diedAt.sorted(by: { $0.key < $1.key }) {
            let label = i.registry.first { $0.sessionId == sid }?.label ?? "Claude Code"
            if t > i.errorAckAt { failed = true; reason = reason ?? "\(label) stopped in the middle of a turn" }
            if t > i.ackAt { rows.append(AgentRow(id: sid, label: label, state: "stopped mid-turn", attention: true)) }
        }
        if let b = i.tracker.busySeenAt, b > i.ackAt { worked = true }

        // Hooks: errors for everyone; states for sessions the registry does not list (Codex, older Claude Code).
        let listed = Set(i.registry.map { $0.sessionId })
        for h in i.hooks {
            if let w = h.lastWork, w > i.ackAt { worked = true }
            var row: AgentRow?
            if let f = h.failedAt, f > i.errorAckAt {
                failed = true
                reason = reason ?? "\(h.label): \(h.failure ?? "API error")"
                row = AgentRow(id: h.key, label: h.label, state: "error: \(h.failure ?? "API error")", attention: true)
            }
            let shadowed = h.agent == "claude" && listed.contains(h.sid)
            if !shadowed {
                if h.state == .waiting, i.now - h.stateSince < hookWaitingLimit {
                    needsYou = true
                    waited(h.stateSince)
                    row = AgentRow(id: h.key, label: h.label, state: "needs you", attention: true)
                } else if h.state == .working, i.now - h.lastEvent < hookWorkingLimit {
                    working = true
                    row = row ?? AgentRow(id: h.key, label: h.label, state: "working", attention: false)
                }
            }
            if let row, !shadowed || row.attention { rows.append(row) }
        }
        if let p = i.awakeProblem { failed = true; reason = reason ?? p }
        // A job that FINISHED since you looked counts as work done; one still running does not
        // (a dev server or CI runner may run for hours while the agent waits for you).
        if i.jobs.isEmpty, let j = i.jobSeenAt, j > i.ackAt { worked = true }

        let lowBattery: Bool = {
            guard let b = i.battery, b.onBattery else { return false }
            return b.percent < (i.autoOffPercent > 0 ? i.autoOffPercent + 5 : 20)
        }()

        // "All done" (your turn) beats a job still running in the background. Low battery never hides
        // anything: it is an overlay, and the whole pattern only when nothing else shows.
        let status: LogoStatus
        if needsYou { status = .needsYou }
        else if failed { status = .error }
        else if working { status = .working }
        else if worked { status = .allDone }
        else if !i.jobs.isEmpty { status = .job }
        else if lowBattery { status = .lowBattery }
        else { status = .off }
        return StatusResult(status: status, waitingSince: needsYou ? waitingSince : nil,
                            rows: rows.sorted { ($0.attention ? 0 : 1, $0.label) < ($1.attention ? 0 : 1, $1.label) },
                            errorReason: failed ? reason : nil, lowBattery: lowBattery, jobs: i.jobs)
    }
}
