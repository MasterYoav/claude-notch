//
//  SelfTest.swift
//  Claude Notch
//
//  `ClaudeNotch --self-test` — asserts over the logic that can silently do the WRONG thing rather
//  than obviously break: the AppleScript escaping (an injection boundary), the settings.json surgery
//  (it edits a file the user's whole setup depends on), the tool→caption mapping, and the session
//  picker. The animation and window code isn't here — that can only be judged on a real bezel.
//

import Foundation

enum SelfTest {

    static func run() -> Never {
        var failures = 0
        func check(_ label: String, _ condition: Bool) {
            if condition { print("  ok   \(label)") }
            else { print("  FAIL \(label)"); failures += 1 }
        }

        print("escaping")
        // The user's typed message crosses into an AppleScript string literal. If a quote survives
        // unescaped, the literal closes and the rest of the message becomes SCRIPT.
        check("quote is escaped",     TerminalBridge.escapeForTest("say \"hi\"") == #"say \"hi\""#)
        check("backslash is escaped", TerminalBridge.escapeForTest(#"a\b"#) == #"a\\b"#)
        // Backslash must be escaped BEFORE the quote, or the backslash introduced by escaping the
        // quote gets doubled and the literal breaks anyway.
        check("backslash before quote", TerminalBridge.escapeForTest(#"\""#) == #"\\\""#)
        // The property that actually matters: in the output, EVERY quote is preceded by an odd run
        // of backslashes — i.e. none of them can terminate the literal. Checking for a substring
        // instead would pass on escaped text too, and prove nothing.
        func noBareQuote(_ s: String) -> Bool {
            var backslashes = 0
            for c in s {
                if c == "\\" { backslashes += 1; continue }
                if c == "\"", backslashes % 2 == 0 { return false }
                backslashes = 0
            }
            return true
        }
        check("breakout attempt leaves no bare quote",
              noBareQuote(TerminalBridge.escapeForTest("\" & (do shell script \"id\") & \"")))
        // A message ending in a backslash would otherwise escape the literal's own closing quote and
        // swallow the rest of the script. Doubling it keeps that quote a real terminator.
        check("trailing backslash can't eat the closing quote",
              TerminalBridge.escapeForTest(#"ends with \"#).hasSuffix(#"\\"#))
        check("the check itself can catch a bare quote", !noBareQuote("a\"b"))

        print("tool captions")
        check("Read → file",   Hook.describe(tool: "Read", input: ["file_path": "/a/b/c/View.swift"])
                               == Status(verb: "Reading", detail: "c/View.swift"))
        check("Bash → 1 line", Hook.describe(tool: "Bash", input: ["command": "  ls -l\nrm x"])
                               == Status(verb: "Running", detail: "ls -l"))
        check("WebFetch → host", Hook.describe(tool: "WebFetch", input: ["url": "https://docs.example.com/a/b"])
                               == Status(verb: "Fetching", detail: "docs.example.com"))
        check("mcp → readable", Hook.describe(tool: "mcp__linear__create_issue", input: [:])
                               == Status(verb: "Calling", detail: "linear create issue"))
        check("unknown tool falls back", Hook.describe(tool: "Frobnicate", input: [:]).verb == "Frobnicate")
        check("missing input doesn't crash", Hook.describe(tool: "Read", input: [:]).detail == "")

        print("settings surgery")
        let ours: [String: Any] = ["hooks": [["type": "command", "command": "/Apps/ClaudeNotch --hook Stop"]]]
        let theirs: [String: Any] = ["hooks": [["type": "command", "command": "/usr/local/bin/notify"]]]
        // Uninstall must remove ONLY our entries — someone else's hook on the same event is theirs.
        let stripped = Installer.stripForTest([ours, theirs])
        check("ours removed",   stripped.count == 1)
        check("theirs survives",
              ((stripped.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String) == "/usr/local/bin/notify")
        // A matcher holding both must keep the foreign hook and lose ours, not be dropped whole.
        let mixed: [String: Any] = ["hooks": [["type": "command", "command": "/Apps/ClaudeNotch --hook Stop"],
                                              ["type": "command", "command": "/usr/local/bin/notify"]]]
        check("mixed matcher keeps the other hook",
              (Installer.stripForTest([mixed]).first?["hooks"] as? [[String: Any]])?.count == 1)

        print("approval gate")
        // A reply must only ever answer the ask it was written for. A leftover reply approving an
        // earlier call must NOT be applied to whatever is held now.
        let ask = Ask(id: "ask-1", tool: "Bash", detail: "rm -rf build/",
                      expires: Date().timeIntervalSince1970 + 60)
        check("a live ask is offered", Hook.matchesForTest(reply: Reply(id: "ask-1", approved: true), ask: ask))
        check("a stale reply is ignored", !Hook.matchesForTest(reply: Reply(id: "ask-0", approved: true), ask: ask))
        // Past its deadline the hook has already deferred, so the buttons must stop being live —
        // otherwise a click would answer a call Claude Code is already prompting for itself.
        let expired = Ask(id: "ask-2", tool: "Bash", detail: "", expires: Date().timeIntervalSince1970 - 1)
        var session = Session(id: "s", state: "blocked", status: Status(), cwd: "/", pid: 0, tty: "",
                              updated: 0, ask: expired)
        check("an expired ask goes dead", session.liveAsk == nil)
        session.ask = ask
        check("an unexpired ask stays live", session.liveAsk?.id == "ask-1")

        print("config")
        check("approvals are off by default", NotchConfig().approveTools.isEmpty)
        check("off means nothing is gated", !NotchConfig().gates("Bash"))
        check("only listed tools are gated",
              NotchConfig(approveTools: ["Bash"]).gates("Bash")
              && !NotchConfig(approveTools: ["Bash"]).gates("Read"))

        print("session picking")
        func s(_ id: String, _ state: String, _ updated: Double, ask: Ask? = nil) -> Session {
            Session(id: id, state: state, status: Status(), cwd: "/proj/" + id,
                    pid: 0, tty: "", updated: updated, ask: ask)
        }
        // Two sessions working at once: whichever reported last must NOT steal the notch, or the
        // display strobes between projects and STOP lands on whatever happened to be showing.
        let alpha = s("alpha", "working", 100)
        let betaNewer = s("beta", "working", 200)
        check("sticky holds through a newer sibling",
              SessionStore.pick([alpha, betaNewer], sticky: "alpha")?.id == "alpha")
        // Once it goes quiet the notch is free to move on.
        check("a finished sticky releases",
              SessionStore.pick([s("alpha", "done", 100), betaNewer], sticky: "alpha")?.id == "beta")
        check("a vanished sticky releases",
              SessionStore.pick([betaNewer], sticky: "alpha")?.id == "beta")
        // Busy always outranks idle, so an idle session can never mask a running one.
        check("busy beats a newer idle",
              SessionStore.pick([alpha, s("beta", "idle", 999)], sticky: nil)?.id == "alpha")
        // A held approval is blocking a human and cannot wait its turn behind a sticky sibling.
        let holding = s("gamma", "blocked", 50,
                        ask: Ask(id: "a", tool: "Bash", detail: "",
                                 expires: Date().timeIntervalSince1970 + 60))
        check("a held approval preempts the sticky",
              SessionStore.pick([alpha, holding], sticky: "alpha")?.id == "gamma")

        print("paths")
        // session_id lands in a file path — a traversal attempt must not escape the state directory.
        check("path traversal is neutralised",
              NotchPaths.file(for: "../../evil").deletingLastPathComponent().path == NotchPaths.stateDir.path)
        check("empty id is still a real file", NotchPaths.file(for: "").lastPathComponent == "unknown.json")
        // The three per-session files must never collide, or a reply could clobber session state.
        check("session/reply/queue are distinct files",
              Set([NotchPaths.file(for: "x"), NotchPaths.reply(for: "x"), NotchPaths.queue(for: "x")]).count == 3)
        check("reply is traversal-safe too",
              NotchPaths.reply(for: "../../evil").deletingLastPathComponent().path == NotchPaths.stateDir.path)

        print(failures == 0 ? "\nall passed" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
