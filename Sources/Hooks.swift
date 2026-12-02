import Foundation

// MARK: - Hook installers (Claude Code settings.json, Codex hooks.json)
//
// Both files use the same shape: { "hooks": { "<Event>": [ { "matcher"?: "...", "hooks": [ { "type": "command",
// "command": "...", "timeout": <seconds> } ] } ] } }. Halo adds its own entries next to yours, never touches
// a file it cannot parse, keeps a one-time backup, and writes through a symlink (dotfiles stay linked).

struct HookSpec: Equatable {
    let event: String
    let matcher: String?
    let timeout: Int
}

struct HookTarget {
    let name: String
    let agent: String
    let file: URL
    let specs: [HookSpec]
    let binary: String

    /// Quoted for /bin/sh; never fails the agent's hook, even if Halo was deleted.
    var command: String {
        "'" + binary.replacingOccurrences(of: "'", with: "'\\''") + "' --hook \(agent) 2>/dev/null || true"
    }

    static var currentBinary: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

    static func claude(binary: String = currentBinary) -> HookTarget {
        HookTarget(name: "Claude Code", agent: "claude", file: Env.claudeDir.appendingPathComponent("settings.json"), specs: [
            HookSpec(event: "UserPromptSubmit", matcher: nil, timeout: 5),
            HookSpec(event: "PreToolUse", matcher: "AskUserQuestion", timeout: 5),
            HookSpec(event: "Notification", matcher: nil, timeout: 5),
            HookSpec(event: "Stop", matcher: nil, timeout: 5),
            HookSpec(event: "StopFailure", matcher: nil, timeout: 5),
            HookSpec(event: "SessionEnd", matcher: nil, timeout: 5),
        ], binary: binary)
    }

    static func codex(binary: String = currentBinary) -> HookTarget {
        HookTarget(name: "Codex", agent: "codex", file: Env.codexHome.appendingPathComponent("hooks.json"), specs: [
            HookSpec(event: "UserPromptSubmit", matcher: nil, timeout: 5),
            HookSpec(event: "PermissionRequest", matcher: nil, timeout: 5),
            HookSpec(event: "PostToolUse", matcher: nil, timeout: 5),
            HookSpec(event: "Stop", matcher: nil, timeout: 5),
            HookSpec(event: "SessionEnd", matcher: nil, timeout: 2),
            HookSpec(event: "Interrupt", matcher: nil, timeout: 2),
        ], binary: binary)
    }
}

enum HookInstallState: Equatable { case absent, partial, installed, unreadable }

enum HookInstaller {
    struct Unreadable: Error {}

    typealias Object = [String: Any]

    static func isOurs(_ handler: Object, agent: String) -> Bool {
        guard let c = handler["command"] as? String else { return false }
        return c.contains("--hook \(agent)") && c.contains("Halo")
    }

    /// [:] if the file is missing; nil if it exists but is not a JSON object.
    private static func load(_ url: URL) -> Object? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        guard let d = try? Data(contentsOf: url) else { return nil }
        if d.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: d)) as? Object
    }

    static func state(_ t: HookTarget) -> HookInstallState {
        guard let doc = load(t.file) else { return .unreadable }
        let hooks = doc["hooks"] as? Object ?? [:]
        let complete = t.specs.allSatisfy { spec in
            ((hooks[spec.event] as? [Object]) ?? []).contains { group in
                (group["matcher"] as? String) == spec.matcher &&
                ((group["hooks"] as? [Object]) ?? []).contains { ($0["command"] as? String) == t.command }
            }
        }
        if complete { return .installed }
        let anyOurs = hooks.values.contains { value in
            ((value as? [Object]) ?? []).contains { (($0["hooks"] as? [Object]) ?? []).contains { isOurs($0, agent: t.agent) } }
        }
        return anyOurs ? .partial : .absent
    }

    static func install(_ t: HookTarget) throws { try rewrite(t, add: true) }
    static func uninstall(_ t: HookTarget) throws { try rewrite(t, add: false) }

    private static func rewrite(_ t: HookTarget, add: Bool) throws {
        guard var doc = load(t.file) else { throw Unreadable() }
        guard doc["hooks"] == nil || doc["hooks"] is Object else { throw Unreadable() }
        var hooks = doc["hooks"] as? Object ?? [:]
        // Drop every Halo entry (older versions included), keep yours untouched.
        for (event, value) in hooks {
            guard let groups = value as? [Object] else { continue }
            var kept: [Object] = []
            for g in groups {
                guard let handlers = g["hooks"] as? [Object] else { kept.append(g); continue }
                let others = handlers.filter { !isOurs($0, agent: t.agent) }
                if others.count == handlers.count { kept.append(g) }
                else if !others.isEmpty { var g2 = g; g2["hooks"] = others; kept.append(g2) }
            }
            hooks[event] = kept.isEmpty ? nil : kept
        }
        if add {
            for spec in t.specs {
                var group: Object = ["hooks": [["type": "command", "command": t.command, "timeout": spec.timeout]]]
                if let m = spec.matcher { group["matcher"] = m }
                hooks[spec.event] = ((hooks[spec.event] as? [Object]) ?? []) + [group]
            }
        }
        if hooks.isEmpty { doc.removeValue(forKey: "hooks") } else { doc["hooks"] = hooks }
        try save(doc, to: t.file)
    }

    /// Atomic write to the real file behind any symlink, one-time backup, permissions kept.
    private static func save(_ doc: Object, to url: URL) throws {
        let fm = FileManager.default
        let real = url.resolvingSymlinksInPath()
        try fm.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let existed = fm.fileExists(atPath: real.path)
        let perms = (try? fm.attributesOfItem(atPath: real.path))?[.posixPermissions] as? NSNumber
        if existed {
            let backup = real.deletingLastPathComponent().appendingPathComponent(real.lastPathComponent + ".halo-backup")
            if !fm.fileExists(atPath: backup.path) { try fm.copyItem(at: real, to: backup) }
        }
        let data = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data([0x0A])).write(to: real, options: .atomic)
        try fm.setAttributes([.posixPermissions: perms ?? NSNumber(value: 0o600)], ofItemAtPath: real.path)
    }
}
