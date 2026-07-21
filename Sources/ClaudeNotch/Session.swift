//
//  Session.swift
//  Claude Notch
//
//  The Claude side of the notch: what a session IS, and the on-disk protocol the hooks speak.
//
//  ONE FILE PER SESSION (`~/.claude/claude-notch/<session_id>.json`), never a shared file — several
//  `claude` processes fire hooks concurrently, and separate files make the write race impossible
//  instead of merely unlikely. The app watches the directory and re-reads; the newest `updated`
//  wins the notch.
//

import Foundation

/// What the notch is showing. Drives the shape, the glow colour, and the right-hand control.
enum NotchPhase: Equatable {
    case hidden      // idle — collapsed into the hardware cutout, no glow
    case working     // orange glow, status caption, STOP
    case blocked     // red glow — Claude needs you (permission / input)
    case done        // green glow, ✓ — auto-retracts
    case typing      // the input field + send

    /// Is a real task in flight? (`blocked` counts — the run is alive, just waiting on the user.)
    var isBusy: Bool { self == .working || self == .blocked }
}

/// The status caption: a highlighted verb + a mono detail — "Reading  src/notch/View.swift".
struct Status: Equatable, Codable {
    var verb: String = ""
    var detail: String = ""

    var isEmpty: Bool { verb.isEmpty && detail.isEmpty }
    static let thinking = Status(verb: "Thinking", detail: "")
}

/// A tool call held at the gate, waiting for the user to approve or deny it from the notch. Written
/// by the blocking PreToolUse hook; answered by the app writing a `Reply` with the same `id`.
struct Ask: Codable, Equatable {
    var id: String                  // unique per held call, so a stale reply can never answer a new ask
    var tool: String
    var detail: String
    var expires: TimeInterval       // when the hook gives up and defers to Claude Code's own prompt
    /// nil / "gate" = a tool call held by the blocking PreToolUse hook, answered by a `Reply` file it
    /// polls. "prompt" = a TUI-native choice (permission / elicitation) surfaced from a Notification
    /// hook — there's no blocking process to decide it, so the notch answers by sending a keystroke.
    /// Optional for the same reason `Session.mode` is (see there): older files must still decode.
    var kind: String? = nil
    var isPrompt: Bool { kind == "prompt" }
}

/// The user's answer to an `Ask`.
struct Reply: Codable, Equatable {
    var id: String
    var approved: Bool
}

/// One live `claude` process, as last reported by its hooks.
struct Session: Codable, Equatable, Identifiable {
    var id: String                  // Claude Code's session_id
    var state: String               // "working" | "blocked" | "done" | "idle"
    var status: Status
    var cwd: String
    var pid: Int32                  // the `claude` process — SIGINT here is what STOP sends
    var tty: String                 // "/dev/ttysNNN", or "" when the session has no tty (desktop app)
    var updated: TimeInterval
    /// Set only while a tool call is held at the gate — this is what puts buttons on the notch.
    var ask: Ask? = nil
    /// Claude Code's live permission mode, straight from the hook payload — so the mode selector
    /// shows what the session is ACTUALLY in rather than what settings.json defaults to.
    ///
    /// ⚠️ OPTIONAL ON PURPOSE. A default value does NOT make a Codable property optional — the
    /// synthesized decoder still demands the key, so declaring this as a plain `String` made every
    /// session file written by an older build fail to decode, and those sessions silently vanished
    /// from the notch. Every field added here from now on must be Optional for the same reason.
    var mode: String?

    /// The permission mode to display, falling back for files that predate the field.
    var permissionMode: String { mode ?? "default" }

    /// How many delegated `Task` subagents are running right now. Incremented when Claude delegates,
    /// decremented on SubagentStop, and reset each turn so a missed stop can't leave it stuck.
    /// Optional so older files still decode (see `mode`).
    var subagents: Int?

    var subagentCount: Int { subagents ?? 0 }

    /// Next subagent count after a lifecycle event. Pure so the hook's increment/decrement/reset is
    /// asserted rather than trusted: a drifting count would mislabel the notch, and a decrement that
    /// went negative would keep the badge stuck on forever.
    static func nextSubagents(_ current: Int, event: String, tool: String?) -> Int {
        switch event {
        case "PreToolUse" where tool == "Task": return current + 1
        case "SubagentStop":                    return max(0, current - 1)
        case "UserPromptSubmit", "Stop":        return 0        // turn boundary — self-heal
        default:                                 return current
        }
    }

    var hasTTY: Bool { !tty.isEmpty }

    /// A held call is only actionable until the hook times out; past that the hook has already
    /// deferred and any button press would answer nothing.
    var liveAsk: Ask? {
        guard let ask, ask.expires > Date().timeIntervalSince1970 else { return nil }
        return ask
    }

    /// Last path component of `cwd` — what a human calls the project.
    var project: String { (cwd as NSString).lastPathComponent }

    var phase: NotchPhase {
        switch state {
        case "working": return .working
        case "blocked": return .blocked
        case "done":    return .done
        default:        return .hidden
        }
    }
}

// MARK: - The shared directory

enum NotchPaths {
    /// Honours CLAUDE_CONFIG_DIR so a non-default Claude Code config still lines up.
    static var claudeHome: URL {
        if let custom = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    }

    static var stateDir: URL { claudeHome.appendingPathComponent("claude-notch") }
    static var settings: URL { claudeHome.appendingPathComponent("settings.json") }
    static var config: URL { stateDir.appendingPathComponent("config.json") }

    /// A lock file the running app holds open. The approval gate checks it before holding a tool
    /// call: with no app there is no UI, and holding would just stall the call for the full timeout
    /// behind nothing at all.
    static var appLock: URL { stateDir.appendingPathComponent("app.lock") }

    static func file(for sessionID: String) -> URL { file(for: sessionID, suffix: "json") }

    /// The app's answer to a held tool call. A separate file from the session state so the hook
    /// (polling for it) and the hooks writing status never contend for the same file.
    static func reply(for sessionID: String) -> URL { file(for: sessionID, suffix: "reply.json") }

    /// A message typed into the notch for a session with no terminal, waiting to be handed over by
    /// the Stop hook the next time Claude finishes.
    static func queue(for sessionID: String) -> URL { file(for: sessionID, suffix: "queue.json") }

    private static func file(for sessionID: String, suffix: String) -> URL {
        // session_id comes from Claude Code (a UUID), but it lands in a path — so keep it to
        // characters that cannot escape the directory, no matter what upstream ever sends.
        let safe = sessionID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return stateDir.appendingPathComponent((safe.isEmpty ? "unknown" : safe) + "." + suffix)
    }

    static func ensureStateDir() {
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    }

    /// Claim the "app is running" lock for as long as this process lives. Returns the fd, which must
    /// simply be held — never closed — since closing releases the lock.
    ///
    /// An advisory flock beats a pid file here because the KERNEL releases it however the process
    /// dies: clean quit, crash, `kill -9`, power loss. There is no stale state to reap and no pid
    /// to be recycled out from under us.
    @discardableResult
    static func claimAppLock() -> CInt? {
        ensureStateDir()
        let fd = open(appLock.path, O_CREAT | O_WRONLY, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }

    /// Is the overlay up? Taking the lock means nobody is holding it — so nobody is home.
    static func appIsRunning() -> Bool {
        let fd = open(appLock.path, O_CREAT | O_WRONLY, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return true }   // held by the app
        flock(fd, LOCK_UN)
        return false
    }
}

// MARK: - Config

/// Claude Notch's own settings, separate from `settings.json` so enabling a feature never means
/// rewriting the file the user's whole Claude Code setup depends on.
struct NotchConfig: Codable, Equatable {
    /// Tools the notch will hold and ask about. EMPTY BY DEFAULT — while it's empty Claude Notch is
    /// purely an observer and never touches permission flow.
    ///
    /// ⚠️ For any tool listed here the notch BECOMES the permission prompt: the call is held before
    /// Claude Code applies its own allow-rules, so a tool you'd normally auto-allow will still stop
    /// and wait. That's the trade for being able to approve from the notch, and it's why this is
    /// opt-in rather than on by default.
    var approveTools: [String] = []

    /// How long a held call waits for a click before giving up and handing the decision back to
    /// Claude Code's own prompt. Deliberately SHORT: the gate can't know whether Claude Code would
    /// have prompted at all, so this is the price every gated call pays in the worst case, on top of
    /// doing nothing useful. 60s made a misfire feel like a hang.
    var approvalTimeout: Double = 20

    /// Consecutive holds that timed out with nobody answering. Reset by any answer.
    var unansweredHolds: Int = 0

    /// Bundle id of the terminal to launch when resuming a session. Captured at install time from
    /// whichever terminal ran the installer; `--set-terminal` overrides it. Optional so a config
    /// written by an older build still decodes (see Session.mode for why that matters).
    var terminalApp: String?

    /// Append every hook invocation to `claude-notch/events.log` — a diagnostic for discovering which
    /// events Claude Code actually emits (e.g. whether a model-switch confirmation fires a hook at
    /// all). Off by default; Optional so older config files still decode (see `Session.mode`).
    var logEvents: Bool?

    /// Play a system sound when a session needs you (blocked) or finishes (done). OFF by default —
    /// an unprompted noise is exactly the thing to opt into. Optional so older config files still
    /// decode (see `Session.mode`).
    var soundAlerts: Bool?

    /// After this many unanswered holds the gate switches itself off — see `Hook.gate`.
    static let holdsBeforeGivingUp = 3

    static func load() -> NotchConfig {
        guard let data = try? Data(contentsOf: NotchPaths.config),
              let config = try? JSONDecoder().decode(NotchConfig.self, from: data)
        else { return NotchConfig() }
        return config
    }

    func save() {
        NotchPaths.ensureStateDir()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: NotchPaths.config, options: .atomic)
    }

    func gates(_ tool: String) -> Bool { approveTools.contains(tool) }
}
