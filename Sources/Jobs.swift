import Foundation
import Darwin

// MARK: - Heavy jobs: CI runners, builds, test runs
//
// Every poll Halo reads each of your processes' CPU time from the kernel (libproc, no admin rights),
// smooths it over ~10 s, and groups busy processes into jobs:
//   - a process tree whose root matches a pattern in the watch list (~/.halo/watch.txt) is one job,
//     named after the pattern, while the tree uses real CPU (an idle CI runner waiting for work is not);
//   - any other single process above 80% of a core for 30 s is a "heavy" job of its own.
// Coding agents (Claude Code, Codex) are shown as agents, not jobs; their children (builds and tests
// they start) count as the agent working.

struct ProcSample {
    let pid: Int32
    let ppid: Int32
    let name: String
    /// CPU used, in percent of one core, smoothed over ~10 s.
    let cpu: Double
    /// Since when it has been above the "heavy" threshold (for unlisted processes).
    let heavySince: Double?
}

struct Job: Equatable {
    let id: String
    let label: String
    let cpu: Double
}

/// Pure grouping logic (unit-tested): samples + command lines + watch list → jobs.
enum JobDetector {
    static let treeActive: Double = 25        // % of a core for a watched tree to count as running
    static let heavyAlone: Double = 80        // % of a core for an unlisted process...
    static let heavyFor: Double = 30          // ...for this many seconds
    static let busyFloor: Double = 3          // processes below this do not count towards a tree
    /// Never jobs: the agents themselves, Halo, and macOS's own busy daemons.
    static let ignored: Set<String> = ["Halo", "kernel_task", "WindowServer", "launchd", "claude", "Claude", "codex",
                                       "mds", "mds_stores", "mdworker", "mdworker_shared", "backupd", "coreaudiod",
                                       "photoanalysisd", "softwareupdated", "corespotlightd", "fileproviderd"]

    /// Virtual machines that run containers: their CPU is the container work (a CI runner building in
    /// Docker or OrbStack shows almost nothing in its own host processes).
    static let containerVMs: Set<String> = ["OrbStack Helper", "com.docker.backend", "com.docker.virtualization",
                                            "com.docker.krun", "qemu-system-aarch64", "qemu-system-x86_64",
                                            "com.apple.Virtualization.VirtualMachine", "limactl"]
    static let containerLaunchers: Set<String> = ["docker", "orb", "orbctl", "podman", "nerdctl", "colima", "limactl"]

    /// A pattern matches a whole path component or argument ("make" matches /usr/bin/make, not cmake);
    /// `*` is a wildcard ("*-ci" matches galac6-ci). Returns the matched component, used as the job's name.
    static func match(_ line: String, _ pattern: String) -> String? {
        for part in line.split(whereSeparator: { $0 == " " || $0 == "/" }) {
            let c = String(part)
            if fnmatch(pattern, c, FNM_CASEFOLD) == 0 { return c }
            if !pattern.contains("*"), c.lowercased().hasPrefix(pattern.lowercased() + ".") { return c }  // Runner.Worker.dll
        }
        return nil
    }

    static func jobs(samples: [ProcSample], commandLine: (Int32) -> String?, watch: [String],
                     agentPids: Set<Int32>, now: Double) -> [Job] {
        let byPid = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func ancestors(_ pid: Int32) -> [Int32] {
            var chain: [Int32] = [], p = pid, guardSteps = 0
            while let s = byPid[p], s.ppid > 1, s.ppid != p, guardSteps < 64 { chain.append(s.ppid); p = s.ppid; guardSteps += 1 }
            return chain
        }
        /// The OUTERMOST watched process in the chain: a CI runner that runs `npm test` is the CI runner's job.
        func watchedRoot(_ pid: Int32) -> (Int32, String)? {
            var found: (Int32, String)?
            for p in [pid] + ancestors(pid) {
                guard let line = commandLine(p) else { continue }
                if let name = watch.lazy.compactMap({ match(line, $0) }).first { found = (p, name) }
            }
            return found
        }
        var watched: [Int32: (label: String, cpu: Double)] = [:]
        var heavy: [Job] = []
        var containerCPU = 0.0
        for s in samples where s.cpu >= busyFloor {
            if containerVMs.contains(s.name) { containerCPU += s.cpu; continue }
            guard !ignored.contains(s.name), !s.name.hasPrefix("Claude"), !agentPids.contains(s.pid) else { continue }
            // Work started by an agent is the agent working.
            if ancestors(s.pid).contains(where: { agentPids.contains($0) }) { continue }
            if let (root, pattern) = watchedRoot(s.pid) {
                watched[root] = (pattern, (watched[root]?.cpu ?? 0) + s.cpu)
            } else if s.cpu >= heavyAlone, let since = s.heavySince, now - since >= heavyFor {
                heavy.append(Job(id: "heavy:\(s.pid)", label: "heavy: \(s.name)", cpu: s.cpu))
            }
        }
        var jobs = watched.filter { $0.value.cpu >= treeActive }
            .map { Job(id: "watch:\($0.key)", label: $0.value.label, cpu: $0.value.cpu) }
        if containerCPU >= treeActive {
            // Name the container work after the watched tool that launched the containers, if any.
            var owners: [String] = []
            for l in samples where containerLaunchers.contains(l.name) && !agentPids.contains(l.pid) {
                if let name = watchedRoot(l.pid)?.1, !owners.contains(name) { owners.append(name) }
            }
            let label = owners.isEmpty ? "containers" : owners.sorted().joined(separator: " + ") + " · containers"
            jobs.append(Job(id: "containers", label: label, cpu: containerCPU))
        }
        return (jobs + heavy).sorted { $0.cpu > $1.cpu }
    }

    static let defaultWatchList = """
    # Halo watch list: a process tree whose command line contains one of these words is shown as a job
    # while it uses CPU. One per line; lines starting with # are ignored. Edit freely.
    # Wildcards: * matches anything. These catch most self-hosted CI runners (galac6-ci, citadel-ci-runner…).
    *-ci
    *ci-runner*
    *-runner
    actions-runner
    Runner.Worker
    xcodebuild
    swift-build
    cargo
    gradle
    docker
    npm
    pnpm
    yarn
    bun
    pytest
    make
    ninja
    bazel
    """

    static func parseWatchList(_ text: String) -> [String] {
        text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}

/// Reads the process table and keeps the smoothing state between polls.
final class JobTracker {
    private var lastCPU: [Int32: (ns: UInt64, at: Double)] = [:]
    private var smoothed: [Int32: Double] = [:]
    private var heavySince: [Int32: Double] = [:]
    private var commandLines: [Int32: (start: UInt64, line: String?)] = [:]
    private let timebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, info.denom)
    }()
    private let me = getuid()

    var watchFile: URL { Env.home.appendingPathComponent("watch.txt") }

    func watchList() -> [String] {
        if !FileManager.default.fileExists(atPath: watchFile.path) {
            Env.ensureHome()
            try? JobDetector.defaultWatchList.write(to: watchFile, atomically: true, encoding: .utf8)
        }
        return JobDetector.parseWatchList((try? String(contentsOf: watchFile, encoding: .utf8)) ?? JobDetector.defaultWatchList)
    }

    /// One poll: CPU deltas since the previous call, smoothed (≈10 s at a 2 s poll).
    func sample(now: Double) -> [ProcSample] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        var out: [ProcSample] = []
        var seen = Set<Int32>()
        for pid in pids.prefix(Int(max(0, n))) where pid > 0 {
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0,
                  info.pbi_uid == me else { continue }
            var usage = rusage_info_v2()
            let ok = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            guard ok == 0 else { continue }
            seen.insert(pid)
            let ticks = usage.ri_user_time + usage.ri_system_time
            let ns = ticks * UInt64(timebase.numer) / UInt64(max(1, timebase.denom))
            var pct = 0.0
            if let last = lastCPU[pid], now > last.at, ns >= last.ns {
                pct = Double(ns - last.ns) / ((now - last.at) * 1e9) * 100
            }
            lastCPU[pid] = (ns, now)
            let s = (smoothed[pid] ?? pct) * 0.7 + pct * 0.3
            smoothed[pid] = s
            if s >= JobDetector.heavyAlone { heavySince[pid] = heavySince[pid] ?? now } else { heavySince[pid] = nil }
            let name = withUnsafePointer(to: info.pbi_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(2 * MAXCOMLEN)) { String(cString: $0) }
            }
            let comm = name.isEmpty ? withUnsafePointer(to: info.pbi_comm) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { String(cString: $0) }
            } : name
            out.append(ProcSample(pid: pid, ppid: Int32(info.pbi_ppid), name: comm, cpu: s, heavySince: heavySince[pid]))
            if commandLines[pid]?.start != info.pbi_start_tvsec { commandLines[pid] = (info.pbi_start_tvsec, nil) }
        }
        // Forget processes that are gone.
        for pid in lastCPU.keys where !seen.contains(pid) {
            lastCPU[pid] = nil; smoothed[pid] = nil; heavySince[pid] = nil; commandLines[pid] = nil
        }
        return out
    }

    /// Full command line, read once per process (sysctl KERN_PROCARGS2) and only when needed.
    func commandLine(_ pid: Int32) -> String? {
        if let cached = commandLines[pid], let line = cached.line { return line }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        // Layout: argc (Int32), executable path, NULs, then argv strings separated by NULs.
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var parts: [String] = []
        var i = MemoryLayout<Int32>.size
        func next() -> String? {
            while i < size && buf[i] == 0 { i += 1 }
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            return i > start ? String(decoding: buf[start..<i], as: UTF8.self) : nil
        }
        if let exe = next() { parts.append(exe) }
        for _ in 0..<max(0, Int(argc)) { if let a = next() { parts.append(a) } else { break } }
        let line = parts.joined(separator: " ")
        commandLines[pid] = (commandLines[pid]?.start ?? 0, line)
        return line
    }

    func jobs(now: Double, agentPids: Set<Int32>) -> [Job] {
        if Env.dryRun {
            // A simulation never looks at your real processes.
            guard let file = Env.fakeJobsFile, let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: " ")
                guard parts.count >= 2, let cpu = Double(parts.last!) else { return nil }
                let label = parts.dropLast().joined(separator: " ")
                return Job(id: "fake:" + label, label: label, cpu: cpu)
            }
        }
        let samples = sample(now: now)
        return JobDetector.jobs(samples: samples, commandLine: { self.commandLine($0) }, watch: watchList(),
                                agentPids: agentPids, now: now)
    }
}
