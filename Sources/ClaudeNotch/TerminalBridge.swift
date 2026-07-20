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
        case notFound        // the tty is real but no iTerm2/Terminal tab claims it
        case failed(String)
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

    static func send(_ text: String, to session: Session) -> SendResult {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return .failed("empty") }
        guard session.hasTTY else { return .noTTY }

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
    static func sendKeys(_ sequence: String, to session: Session, repeated: Int = 1) -> SendResult {
        guard session.hasTTY else { return .noTTY }
        guard repeated > 0 else { return .sent }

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
