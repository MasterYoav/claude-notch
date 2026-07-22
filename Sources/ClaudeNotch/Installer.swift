//
//  Installer.swift
//  Claude Notch
//
//  Wires Claude Notch's hooks into `~/.claude/settings.json` and takes them out again.
//
//  This edits a file the user owns and that their whole Claude Code setup depends on, so it is
//  deliberately careful: it writes a timestamped BACKUP first, preserves every key it doesn't
//  recognise, and only ever adds or removes entries it can identify as its own (`marker`). An
//  existing hook of someone else's on the same event is left completely alone.
//

import Foundation

enum Installer {

    /// Every hook command we install carries this, so uninstall can find exactly our entries and
    /// nothing else. Matching on the flag rather than the path survives the app being moved.
    private static let marker = "--hook"

    private static let events = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "Notification", "Stop",
        "PreCompact", "PermissionRequest", "SubagentStop",
    ]

    static var executablePath: String {
        Bundle.main.executablePath ?? CommandLine.arguments[0]
    }

    static var isInstalled: Bool {
        guard let settings = read() else { return false }
        guard let hooks = settings["hooks"] as? [String: Any] else { return false }
        return hooks.keys.contains { events.contains($0) && containsOurs(hooks[$0]) }
    }

    // MARK: Run

    static func run(uninstall: Bool) {
        NotchPaths.ensureStateDir()

        // We're running inside the user's own terminal right now — the one moment we can tell which
        // one they actually use. Never overwrite an explicit choice.
        if !uninstall {
            var config = NotchConfig.load()
            if config.terminalApp == nil, let host = TerminalApp.detectHost() {
                config.terminalApp = host
                config.save()
                print("Claude Notch: will open resumed sessions in \(TerminalApp.name(for: host)).")
            }
        }
        var settings = read() ?? [:]
        var hooks = settings["hooks"] as? [String: Any] ?? [:]

        for event in events {
            // Drop any previous Claude Notch entry for this event first, so re-running after moving
            // the app updates the path instead of stacking a second, stale hook.
            var matchers = strip(hooks[event])
            if !uninstall {
                matchers.append([
                    "hooks": [[
                        "type": "command",
                        "command": "\(shellQuoted(executablePath)) \(marker) \(event)",
                        "timeout": timeout(for: event),
                    ]]
                ])
            }
            if matchers.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = matchers }
        }

        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }

        guard backup() else {
            print("Claude Notch: could not back up settings.json — nothing was changed.")
            return
        }
        guard write(settings) else {
            print("Claude Notch: could not write settings.json.")
            return
        }
        print(uninstall
              ? "Claude Notch: hooks removed. Restart any running Claude Code sessions."
              : "Claude Notch: hooks installed. Restart any running Claude Code sessions.")
    }

    /// Every hook is a one-shot file write and wants to be quick — except PreToolUse, which is where
    /// the approval gate holds the call while the user decides. Its timeout has to outlast
    /// `approvalTimeout` or Claude Code would kill the hook mid-wait and the buttons would do nothing.
    private static func timeout(for event: String) -> Int {
        switch event {
        // The opt-in gate holds a call while the user decides — outlast its own timeout.
        case "PreToolUse":        return Int(NotchConfig.load().approvalTimeout) + 15
        // The real permission ask: Claude Code genuinely needs a human, so we can hold much longer.
        case "PermissionRequest": return Int(Hook.permissionTimeout) + 15
        default:                  return 5
        }
    }

    // MARK: Settings surgery

    static func stripForTest(_ value: Any?) -> [[String: Any]] { strip(value) }

    /// Return `event`'s matcher list with our own entries removed and everyone else's untouched.
    private static func strip(_ value: Any?) -> [[String: Any]] {
        guard let matchers = value as? [[String: Any]] else { return [] }
        return matchers.compactMap { matcher -> [String: Any]? in
            guard let inner = matcher["hooks"] as? [[String: Any]] else { return matcher }
            let kept = inner.filter { !isOurs($0) }
            if kept.isEmpty { return nil }              // the whole matcher was ours
            var copy = matcher
            copy["hooks"] = kept
            return copy
        }
    }

    private static func isOurs(_ hook: [String: Any]) -> Bool {
        guard let command = hook["command"] as? String else { return false }
        return command.contains("ClaudeNotch") && command.contains(marker)
    }

    private static func containsOurs(_ value: Any?) -> Bool {
        guard let matchers = value as? [[String: Any]] else { return false }
        return matchers.contains { ($0["hooks"] as? [[String: Any]])?.contains(where: isOurs) ?? false }
    }

    // MARK: File IO

    private static func read() -> [String: Any]? {
        guard let data = try? Data(contentsOf: NotchPaths.settings) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func write(_ settings: [String: Any]) -> Bool {
        guard let data = try? JSONSerialization.data(
            withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return false }
        return (try? data.write(to: NotchPaths.settings, options: .atomic)) != nil
    }

    /// Timestamped copy beside the original — never overwritten, so repeated runs can't erase the
    /// one good backup from before the first mistake.
    private static func backup() -> Bool {
        guard FileManager.default.fileExists(atPath: NotchPaths.settings.path) else { return true }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = NotchPaths.claudeHome.appendingPathComponent("settings.json.notch-backup-\(stamp)")
        do {
            try FileManager.default.copyItem(at: NotchPaths.settings, to: destination)
            print("Claude Notch: backed up settings.json → \(destination.lastPathComponent)")
            return true
        } catch {
            return false
        }
    }

    /// The executable path lands inside a shell command string, and an app bundle path routinely has
    /// spaces in it. Single-quote it, escaping any embedded single quote the POSIX way.
    private static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
