import Foundation

// Installs the Claude Code hooks that feed AttentionMonitor.
// Writes: ~/Library/Application Support/AI Usage Menu/attention-hook.sh, and the "hooks" entries in
//   ~/.claude/settings.json that call it (after a one-time backup to settings.json.ai-usage-menu-backup).
//   Other settings and hooks are kept as they are.

enum AttentionHooks {
    static let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AI Usage Menu")
    static let script = support.appendingPathComponent("attention-hook.sh")

    static var settingsURL: URL {
        if let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath).appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    /// Saves the hook's JSON with the time it fired, written to a temporary name and then moved, so the app
    /// never reads half a file. It never fails the hook and prints nothing, so Claude Code is never held up.
    static let scriptSource = """
    #!/bin/sh
    # AI Usage Menu: saves each Claude Code hook event so the app can tell when a session needs you.
    dir="$HOME/Library/Application Support/AI Usage Menu/attention"
    mkdir -p "$dir" 2>/dev/null || exit 0
    now=$(date +%s)
    tmp="$dir/.$now-$$.tmp"
    { printf '{"ts":%s,"payload":' "$now"; tr -d '\\n\\r'; printf '}\\n'; } > "$tmp" 2>/dev/null && mv "$tmp" "$dir/$now-$$.json" 2>/dev/null
    rm -f "$tmp" 2>/dev/null
    exit 0

    """

    /// Event name → matcher (nil for events that take none).
    static let events: [(event: String, matcher: String?)] = [
        ("UserPromptSubmit", nil),
        ("PermissionRequest", "*"),
        ("Notification", "permission_prompt|elicitation_dialog"),
        ("PreToolUse", "AskUserQuestion|ExitPlanMode"),
        ("PostToolUse", "*"),
        ("Stop", nil),
        ("SessionEnd", nil),
    ]

    /// The command line, quoted because the path has spaces.
    static func command(for script: URL = script) -> String { "\"" + script.path + "\"" }

    // MARK: Settings, as plain JSON values so unknown keys survive

    static func isOurs(_ group: Any, command: String) -> Bool {
        guard let hooks = (group as? [String: Any])?["hooks"] as? [[String: Any]] else { return false }
        return hooks.contains { $0["command"] as? String == command }
    }

    static func installed(in settings: [String: Any], command: String) -> Bool {
        guard let hooks = settings["hooks"] as? [String: Any] else { return false }
        return events.allSatisfy { entry in (hooks[entry.event] as? [Any] ?? []).contains { isOurs($0, command: command) } }
    }

    /// The settings with this app's hooks added (replacing any older copy of them).
    static func adding(to settings: [String: Any], command: String) -> [String: Any] {
        var result = removing(from: settings, command: command)
        var hooks = result["hooks"] as? [String: Any] ?? [:]
        for entry in events {
            var group: [String: Any] = ["hooks": [["type": "command", "command": command, "async": true, "timeout": 10]]]
            if let matcher = entry.matcher { group["matcher"] = matcher }
            hooks[entry.event] = (hooks[entry.event] as? [Any] ?? []) + [group]
        }
        result["hooks"] = hooks
        return result
    }

    /// The settings without this app's hooks. Events left empty are removed, and "hooks" too if nothing is left.
    static func removing(from settings: [String: Any], command: String) -> [String: Any] {
        var result = settings
        guard var hooks = result["hooks"] as? [String: Any] else { return result }
        for (event, value) in hooks {
            guard let groups = value as? [Any] else { continue }
            let kept = groups.filter { !isOurs($0, command: command) }
            if kept.count != groups.count { hooks[event] = kept.isEmpty ? nil : kept }
        }
        result["hooks"] = hooks.isEmpty ? nil : hooks
        return result
    }

    // MARK: Files

    enum Failure: LocalizedError {
        case unreadableSettings
        var errorDescription: String? { "~/.claude/settings.json isn’t valid JSON, so it was left unchanged." }
    }

    static func readSettings(_ url: URL = settingsURL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadableSettings }
        return object
    }

    static func writeSettings(_ settings: [String: Any], to url: URL = settingsURL) throws {
        let manager = FileManager.default
        let backup = url.appendingPathExtension("ai-usage-menu-backup")
        if manager.fileExists(atPath: url.path), !manager.fileExists(atPath: backup.path) { try manager.copyItem(at: url, to: backup) }
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    static var isInstalled: Bool {
        guard FileManager.default.isExecutableFile(atPath: script.path), let settings = try? readSettings() else { return false }
        return installed(in: settings, command: command())
    }

    static func install() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: support.appendingPathComponent("attention"), withIntermediateDirectories: true)
        try Data(scriptSource.utf8).write(to: script, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try writeSettings(adding(to: readSettings(), command: command()))
    }

    static func uninstall() throws {
        try writeSettings(removing(from: readSettings(), command: command()))
    }
}
