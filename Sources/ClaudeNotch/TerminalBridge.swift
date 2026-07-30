//
//  TerminalBridge.swift
//  Claude Notch
//
//  Reaching back into the session the notch is watching. Three verbs:
//
//    stop(_:)  — SIGINT to the `claude` process. Exactly what ⌃C does, works on EVERY session
//                (desktop app included), because it needs no terminal at all.
//    send(_:)  — type a line into the session. TTY-ONLY: we locate the iTerm2/Terminal.app tab whose
//                `tty` matches the session's and write into it through each app's PUBLIC scripting
//                interface. A session with no tty (the Claude desktop app) can't be typed into, and
//                the UI says so rather than silently dropping the message.
//    focus(_:) — bring that same tab to the front. Same tty match; falls back to activating the
//                Claude desktop app when there's no tty.
//
//  The AppleScript is built by interpolation, so every value that crosses into it goes through
//  `escaped(_:)` first — the user's typed message is arbitrary text and MUST NOT be able to close
//  the string literal and become script.
//

import AppKit

enum TerminalBridge {

    enum SendResult {
        case sent
        case noTTY           // desktop-app session — nothing to type into
        case notFound        // the tty is real but nothing we can drive claims it
        case failed(String)
    }

    /// How we reach a given session. Resolved by tty, tried in order of capability.
    ///
    /// ⚠️ There is NO universal way to type into an arbitrary terminal emulator on macOS. The one
    /// mechanism that would be — `TIOCSTI`, which injects straight into the tty's line discipline
    /// and is emulator-agnostic — is **blocked** (`EPERM`, verified 2026-07-20, even for a tty the
    /// caller owns). So input has to go through whatever control channel each terminal chooses to
    /// expose, and most expose none.
    ///
    /// Hence the order below: **tmux first**, because it's the only route that works in EVERY
    /// emulator — Ghostty, Warp, Zed, VS Code, Alacritty and the rest have no scripting interface at
    /// all, but they'll happily host a tmux session, and tmux gives us both text and raw keys.
    enum Route: Equatable {
        case tmux(pane: String)   // any emulator, text + raw keys
        case iterm                // text + raw keys
        case terminalApp          // text ONLY — `do script` always appends Return
        case none

        /// Can this route deliver a keystroke with no trailing Return? Permission-mode cycling
        /// needs it; Terminal.app cannot do it.
        var canSendKeys: Bool {
            switch self {
            case .tmux, .iterm: return true
            case .terminalApp, .none: return false
            }
        }

        var canSend: Bool { self != .none }
    }

    /// Work out how to reach this session. Cheap paths first: the tmux lookup is one short exec,
    /// while the AppleScript probes cost ~100ms each — so callers should cache this per session
    /// rather than recompute it per render.
    static func route(for session: Session) -> Route {
        guard session.hasTTY else { return .none }
        if let pane = tmuxPane(matching: session.tty) { return .tmux(pane: pane) }
        if appOwnsTTY(session.tty, bundleID: "com.googlecode.iterm2", isITerm: true) { return .iterm }
        if appOwnsTTY(session.tty, bundleID: "com.apple.Terminal", isITerm: false) { return .terminalApp }
        return .none
    }

    /// The tmux pane whose tty matches, or nil if this session isn't inside tmux. Matching on tty is
    /// exact — it's the same identifier the hook already recorded, so there's no name guessing.
    private static func tmuxPane(matching tty: String) -> String? {
        guard let output = shell("/usr/bin/env", ["tmux", "list-panes", "-a", "-F", "#{pane_id} #{pane_tty}"]),
              !output.isEmpty else { return nil }
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, String(parts[1]) == tty else { continue }
            return String(parts[0])
        }
        return nil
    }

    private static func appOwnsTTY(_ tty: String, bundleID: String, isITerm: Bool) -> Bool {
        let inner = isITerm
            ? """
                      repeat with s in sessions of t
                          if tty of s is theTTY then return "yes"
                      end repeat
              """
            : """
                      if tty of t is theTTY then return "yes"
              """
        let script = """
        set theTTY to "\(escaped(tty))"
        if application id "\(bundleID)" is running then
            tell application id "\(bundleID)"
                repeat with w in windows
                    repeat with t in tabs of w
        \(inner)
                    end repeat
                end repeat
            end tell
        end if
        return "no"
        """
        if case .success(let result) = runScript(script) { return result == "yes" }
        return false
    }

    private static func shell(_ launchPath: String, _ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Stop — the one that always works

    /// Interrupt the run. SIGINT to `claude` is the same signal ⌃C delivers, so the session survives
    /// and simply stops what it's doing.
    @discardableResult
    static func stop(_ session: Session) -> Bool {
        guard session.pid > 1 else { return false }
        return kill(session.pid, SIGINT) == 0
    }

    // MARK: Send

    static func send(_ text: String, to session: Session, route: Route? = nil) -> SendResult {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return .failed("empty") }
        guard session.hasTTY else { return .noTTY }

        switch route ?? Self.route(for: session) {
        case .none:
            return .notFound
        case .tmux(let pane):
            // -l is LITERAL: the text is delivered as typed, so a message containing something like
            // "C-c" can't be reinterpreted as a key name. Enter is sent separately. The `--` is
            // load-bearing: without it tmux parses a message that starts with "-" (e.g. "--help",
            // "-v") as its OWN flag and rejects the whole send, so the message silently never arrives.
            guard shell("/usr/bin/env", ["tmux", "send-keys", "-t", pane, "-l", "--", line]) != nil,
                  shell("/usr/bin/env", ["tmux", "send-keys", "-t", pane, "Enter"]) != nil
            else { return .failed("tmux refused the message") }
            return .sent
        case .iterm, .terminalApp:
            break   // the AppleScript below handles both
        }

        let script = """
        set theTTY to "\(escaped(session.tty))"
        set theText to "\(escaped(line))"

        if application id "com.googlecode.iterm2" is running then
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is theTTY then
                                tell s to write text theText
                                return "sent"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
        end if

        if application id "com.apple.Terminal" is running then
            tell application id "com.apple.Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        if tty of t is theTTY then
                            do script theText in t
                            return "sent"
                        end if
                    end repeat
                end repeat
            end tell
        end if

        return "notfound"
        """

        switch runScript(script) {
        case .success(let result): return result == "sent" ? .sent : .notFound
        case .failure(let error):  return .failed(error.localizedDescription)
        }
    }

    // MARK: Raw keystrokes (no Return)

    /// Send a key sequence WITHOUT a trailing newline — needed for Shift-Tab, which is how Claude
    /// Code cycles permission mode (there is no `/permission-mode` command; verified 2026-07-20).
    ///
    /// iTerm2 ONLY. Terminal.app's `do script` always appends Return, which would submit the
    /// sequence as a prompt instead of delivering it as a keypress, so it isn't attempted there.
    @discardableResult
    static func sendKeys(_ sequence: String, to session: Session, repeated: Int = 1,
                         route: Route? = nil) -> SendResult {
        guard session.hasTTY else { return .noTTY }
        guard repeated > 0 else { return .sent }

        switch route ?? Self.route(for: session) {
        case .none, .terminalApp:
            // Terminal.app's `do script` always appends Return, so a bare keystroke is impossible.
            return .notFound
        case .tmux(let pane):
            // tmux names this key, so we don't have to hand-roll the escape sequence.
            for _ in 0..<repeated {
                guard shell("/usr/bin/env", ["tmux", "send-keys", "-t", pane, "BTab"]) != nil else {
                    return .failed("tmux refused the keystroke")
                }
                usleep(120_000)
            }
            return .sent
        case .iterm:
            break
        }

        let script = """
        set theTTY to "\(escaped(session.tty))"
        set theKeys to "\(escaped(sequence))"

        if application id "com.googlecode.iterm2" is running then
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is theTTY then
                                repeat \(repeated) times
                                    tell s to write text theKeys newline NO
                                    delay 0.12
                                end repeat
                                return "sent"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
        end if

        return "notfound"
        """

        switch runScript(script) {
        case .success(let result): return result == "sent" ? .sent : .notFound
        case .failure(let error):  return .failed(error.localizedDescription)
        }
    }

    /// Shift-Tab. Claude Code's TUI reads this as "cycle permission mode".
    static let shiftTab = "\u{1B}[Z"

    // MARK: Reading the screen

    /// The visible text of the session's terminal — what a TUI dialog is drawn on. tmux and iTerm2
    /// only: no other emulator exposes its screen at all, which is the same wall `sendKeys` hits.
    static func capture(_ session: Session, route: Route? = nil) -> String? {
        switch route ?? Self.route(for: session) {
        case .none, .terminalApp:
            return nil
        case .tmux(let pane):
            return shell("/usr/bin/env", ["tmux", "capture-pane", "-p", "-t", pane])
        case .iterm:
            break
        }
        let script = """
        set theTTY to "\(escaped(session.tty))"
        if application id "com.googlecode.iterm2" is running then
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is theTTY then return contents of s
                        end repeat
                    end repeat
                end repeat
            end tell
        end if
        return ""
        """
        guard case .success(let text) = runScript(script), !text.isEmpty else { return nil }
        return text
    }

    /// Press one literal key with no trailing Return — how a numbered TUI menu is answered (Claude
    /// Code's dialogs act on the digit alone). tmux/iTerm2 only, same reason as `sendKeys`.
    @discardableResult
    static func press(_ key: String, to session: Session, route: Route? = nil) -> SendResult {
        let resolved = route ?? Self.route(for: session)
        if case .tmux(let pane) = resolved {
            // `--` so a key that starts with "-" isn't parsed as a tmux flag (see send()).
            return shell("/usr/bin/env", ["tmux", "send-keys", "-t", pane, "-l", "--", key]) != nil
                ? .sent : .failed("tmux refused the keystroke")
        }
        return sendKeys(key, to: session, route: resolved)   // iTerm writes it Return-free already
    }

    // MARK: Answering a live TUI prompt

    /// Answer a permission / elicitation prompt the app surfaced from a Notification hook. There's no
    /// blocking hook to decide it — the prompt is waiting in the terminal — so we press the key a
    /// human would: Return accepts the highlighted default (Claude Code's prompts default to the
    /// proceed/"Yes" option), Esc cancels.
    ///
    /// ponytail: Return=accept-default / Esc=cancel is the calibration for Claude Code's current
    /// prompt UI. If that UI ever defaults to a different option, this pair is the knob to retune.
    /// Esc needs a bare keystroke, so Deny is tmux/iTerm2 only; Terminal.app can still Approve
    /// (`do script ""` sends just Return).
    @discardableResult
    static func answerPrompt(approved: Bool, to session: Session, route: Route? = nil) -> SendResult {
        guard session.hasTTY else { return .noTTY }
        switch route ?? Self.route(for: session) {
        case .none:
            return .notFound
        case .tmux(let pane):
            let key = approved ? "Enter" : "Escape"
            return shell("/usr/bin/env", ["tmux", "send-keys", "-t", pane, key]) != nil
                ? .sent : .failed("tmux refused the keystroke")
        case .terminalApp where !approved:
            return .notFound   // `do script` always appends Return — a bare Esc is impossible here
        case .iterm, .terminalApp:
            break
        }

        // iTerm: Return is an empty line WITH newline; Esc is ASCII 27 WITHOUT one.
        // Terminal.app: only the approve branch reaches here — `do script ""` submits a bare Return.
        let itermAction = approved
            ? #"tell s to write text "" newline YES"#
            : "tell s to write text (ASCII character 27) newline NO"
        let script = """
        set theTTY to "\(escaped(session.tty))"

        if application id "com.googlecode.iterm2" is running then
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is theTTY then
                                \(itermAction)
                                return "sent"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
        end if

        if application id "com.apple.Terminal" is running then
            tell application id "com.apple.Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        if tty of t is theTTY then
                            do script "" in t
                            return "sent"
                        end if
                    end repeat
                end repeat
            end tell
        end if

        return "notfound"
        """

        switch runScript(script) {
        case .success(let result): return result == "sent" ? .sent : .notFound
        case .failure(let error):  return .failed(error.localizedDescription)
        }
    }

    // MARK: Focus — "take me to the session"

    /// Bring the session's terminal tab forward. With no tty there's no tab to raise, so we activate
    /// the Claude desktop app instead — which is where a tty-less session is running.
    static func focus(_ session: Session) {
        guard session.hasTTY else {
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            }
            return
        }

        let script = """
        set theTTY to "\(escaped(session.tty))"

        if application id "com.googlecode.iterm2" is running then
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            if tty of s is theTTY then
                                select w
                                select t
                                activate
                                return "ok"
                            end if
                        end repeat
                    end repeat
                end repeat
            end tell
        end if

        if application id "com.apple.Terminal" is running then
            tell application id "com.apple.Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        if tty of t is theTTY then
                            set selected tab of w to t
                            set index of w to 1
                            activate
                            return "ok"
                        end if
                    end repeat
                end repeat
            end tell
        end if

        return "notfound"
        """
        _ = runScript(script)
    }

    // MARK: Plumbing

    /// AppleScript string literals escape exactly two characters. Backslash FIRST — escaping the
    /// quote first would then double-escape the backslash it introduced.
    static func escapeForTest(_ s: String) -> String { escaped(s) }

    private static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func runScript(_ source: String) -> Result<String, Error> {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            return .failure(BridgeError("could not compile"))
        }
        let result = script.executeAndReturnError(&error)
        if let error {
            // -1743 is the Automation permission refusal — worth naming, it's the one the user can fix.
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            let message = error[NSAppleScript.errorMessage] as? String ?? "AppleScript error \(code)"
            return .failure(BridgeError(code == -1743 ? "needs Automation permission" : message))
        }
        return .success(result.stringValue ?? "")
    }

    private struct BridgeError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
