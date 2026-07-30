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
        // Sound is an unprompted side effect — it must stay off until explicitly opted into, and a
        // config file that predates the field (nil) must read as off, not on.
        check("sound alerts off by default", NotchConfig().soundAlerts != true)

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

        print("message sizing")
        // A decision message must be shown in full — the row grows with the wrapped text — but a
        // pathological message must not swallow the screen, and the canvas is cut for the cap.
        let nm = NotchMetrics.preview
        check("no message keeps the caption height", nm.messageHeight(nil) == nm.captionHeight)
        check("a short message keeps the caption height",
              nm.messageHeight("approved") == nm.captionHeight)
        check("a long message grows the row",
              nm.messageHeight(String(repeating: "decide something ", count: 20)) > nm.captionHeight)
        check("growth is capped",
              nm.messageHeight(String(repeating: "x", count: 5000)) <= nm.maxMessageHeight)
        check("the blocked shell grows with the message",
              nm.size(for: .blocked, showingButtons: true, messageHeight: 100).height
              == nm.size(for: .blocked, showingButtons: true).height + 100 - nm.captionHeight)

        print("subagent count")
        // Delegating raises the count; each SubagentStop lowers it; a turn boundary zeroes it so a
        // missed stop can't leave the badge stuck on.
        var agents = Session.nextSubagents(0, event: "PreToolUse", tool: "Task")
        check("a Task delegation counts", agents == 1)
        agents = Session.nextSubagents(agents, event: "PreToolUse", tool: "Task")
        check("parallel delegations stack", agents == 2)
        check("a plain tool doesn't count",
              Session.nextSubagents(agents, event: "PreToolUse", tool: "Read") == 2)
        agents = Session.nextSubagents(agents, event: "SubagentStop", tool: nil)
        check("SubagentStop drops one", agents == 1)
        check("a stop never goes negative",
              Session.nextSubagents(0, event: "SubagentStop", tool: nil) == 0)
        check("a new prompt zeroes a stuck count",
              Session.nextSubagents(3, event: "UserPromptSubmit", tool: nil) == 0)
        check("finishing the turn zeroes it",
              Session.nextSubagents(3, event: "Stop", tool: nil) == 0)

        print("session liveness")
        // A session with no SessionStart (hooks installed mid-session) has pid 0 — nothing to ask the
        // kernel about. Those were kept unconditionally, so one that died without SessionEnd left a
        // "working" file that outlived the process AND reboots: a permanently stuck glow. Staleness
        // is the only signal available, and a live session rewrites its file on every hook event.
        let nowT = Date().timeIntervalSince1970
        func unverifiable(_ id: String, agedBy seconds: TimeInterval) -> Session {
            Session(id: id, state: "working", status: Status(), cwd: "/p", pid: 0, tty: "",
                    updated: nowT - seconds)
        }
        check("a fresh unverifiable session is live",
              SessionStore.live([unverifiable("fresh", agedBy: 0)], now: nowT).count == 1)
        check("an unverifiable session still writing is live",
              SessionStore.live([unverifiable("busy", agedBy: SessionStore.staleAfter / 2)],
                                now: nowT).count == 1)
        check("an abandoned unverifiable session is dropped (no immortal stuck glow)",
              SessionStore.live([unverifiable("ghost", agedBy: SessionStore.staleAfter + 60)],
                                now: nowT).isEmpty)
        // Our own pid is unambiguously alive, and must never be aged out — a real pid is
        // authoritative, so staleness must not apply to it at all.
        check("a real live pid is kept however old the file is",
              SessionStore.live([Session(id: "real", state: "working", status: Status(), cwd: "/p",
                                         pid: getpid(), tty: "",
                                         updated: nowT - SessionStore.staleAfter * 10)],
                                now: nowT).count == 1)

        print("live session order")
        // The drawer sorts by who needs a human first — a held approval must never sit below an
        // idle session, or the one row that's blocking goes unseen.
        let ordered = SessionStore.order([s("idle-new", "idle", 999),
                                          s("busy", "working", 100),
                                          holding,                       // blocked, holds a live ask
                                          s("quiet-block", "blocked", 500)])
        check("a held ask floats to the top", ordered.first?.id == "gamma")
        check("blocked outranks working", ordered.map(\.id) == ["gamma", "quiet-block", "busy", "idle-new"])
        check("working outranks a newer idle",
              SessionStore.order([s("idle-new", "idle", 999), s("busy", "working", 1)])
                  .first?.id == "busy")

        print("forward compatibility")
        // A default value does NOT make a Codable property optional — the synthesized decoder still
        // requires the key. Adding a non-optional field therefore breaks every session file an older
        // build wrote, and those sessions vanish from the notch. This is the regression guard.
        let oldFile = """
        {"id":"x","state":"working","status":{"verb":"Reading","detail":"a.swift"},
         "cwd":"/p","pid":0,"tty":"","updated":1.0}
        """
        let decoded = try? JSONDecoder().decode(Session.self, from: Data(oldFile.utf8))
        check("a session file from an older build still decodes", decoded != nil)
        check("a missing field falls back sanely", decoded?.permissionMode == "default")

        print("mode cycling")
        // Permission mode is a CYCLE, so reaching a target is arithmetic — off-by-one here silently
        // puts the session in the wrong mode, and one of those modes is `auto`.
        check("no move when already there", Picker.cycleSteps(from: "default", to: "default") == 0)
        check("forward one", Picker.cycleSteps(from: "default", to: "acceptEdits") == 1)
        check("wraps around the end", Picker.cycleSteps(from: "auto", to: "default") == 1)
        check("longest way round is 3", Picker.cycleSteps(from: "acceptEdits", to: "default") == 3)
        // Guessing from an unknown mode could land the user in `auto` by accident.
        check("unknown current refuses to guess", Picker.cycleSteps(from: "???", to: "plan") == nil)
        check("unknown target refuses to guess", Picker.cycleSteps(from: "plan", to: "???") == nil)
        check("every step stays in range",
              Picker.modes.allSatisfy { a in Picker.modes.allSatisfy { b in
                  (Picker.cycleSteps(from: a.value, to: b.value) ?? -1) < Picker.modes.count } })

        print("reasoning scale")
        // The slider indexes straight into this array, so its ORDER is the scale — a reorder would
        // silently move every level one notch.
        check("scale is ascending", Picker.efforts.map(\.value) == ["low", "medium", "high", "xhigh"])
        check("round-trips through the slider index",
              Picker.efforts.allSatisfy { Picker.efforts[Picker.effortIndex($0.value)].value == $0.value })
        // An unknown level must land somewhere sane rather than crash the slider's array access.
        let unknown = Picker.effortIndex("ultracode")
        check("unknown level stays in range", unknown >= 0 && unknown < Picker.efforts.count)

        print("terminal routes")
        // Terminal.app's `do script` always appends Return, so it can never deliver a bare
        // keystroke — permission-mode cycling must stay disabled there rather than silently no-op.
        check("tmux can do both",   TerminalBridge.Route.tmux(pane: "%0").canSend
                                 && TerminalBridge.Route.tmux(pane: "%0").canSendKeys)
        check("iTerm2 can do both", TerminalBridge.Route.iterm.canSend
                                 && TerminalBridge.Route.iterm.canSendKeys)
        check("Terminal.app: text only", TerminalBridge.Route.terminalApp.canSend
                                      && !TerminalBridge.Route.terminalApp.canSendKeys)
        check("no route does nothing", !TerminalBridge.Route.none.canSend
                                    && !TerminalBridge.Route.none.canSendKeys)

        print("tui menus")
        // The /model confirmation fires NO hook, so it's recognised off the screen — this is the
        // shape Claude Code draws (bordered, ❯ cursor, numbered rows).
        let confirm = """
        some earlier output

        ╭──────────────────────────────╮
        │ Switch model to Haiku 4.5?   │
        │                              │
        │ ❯ 1. Yes                     │
        │   2. No                      │
        ╰──────────────────────────────╯
        """
        let dialog = TUIMenu.parse(confirm)
        check("a confirm dialog is recognised", dialog != nil)
        check("its question survives the frame", dialog?.question == "Switch model to Haiku 4.5?")
        check("options in order", dialog?.options.map(\.label) == ["Yes", "No"])
        check("the cursor row is selected", dialog?.selected == 1)
        // A numbered list in Claude's PROSE has no ❯ cursor — it must never become buttons.
        check("a plain list is not a menu",
              TUIMenu.parse("Here are the steps:\n 1. do this\n 2. do that\n") == nil)
        check("numbering must start at 1", TUIMenu.parse("pick one\n❯ 2. b\n  3. c\n") == nil)
        check("one option is not a menu", TUIMenu.parse("sure?\n❯ 1. Yes\n") == nil)
        // Arrow keys move ❯ between rows; that's the SAME dialog, not a new announcement.
        check("cursor moves are the same choice",
              TUIMenu.parse("q\n❯ 1. a\n  2. b\n")?
                  .sameChoice(as: TUIMenu.parse("q\n  1. a\n❯ 2. b\n")) == true)
        // A dialog buried under fresh output is no longer live — only the bottom of the screen counts.
        check("a scrolled-away dialog is dead",
              TUIMenu.parse("q\n❯ 1. a\n  2. b\n" + String(repeating: "later output\n", count: 6)) == nil)

        print("token usage")
        // The current context footprint is the LATEST turn's input side (input + both cache reads),
        // because every turn resends the whole context. A later turn must win over an earlier one.
        let transcript = [
            Substring(#"{"type":"assistant","message":{"usage":{"input_tokens":5,"cache_read_input_tokens":1000,"cache_creation_input_tokens":2000,"output_tokens":40}}}"#),
            Substring(#"{"type":"user","message":{"role":"user","content":"hi"}}"#),
            Substring(#"{"type":"assistant","message":{"usage":{"input_tokens":9,"cache_read_input_tokens":90000,"cache_creation_input_tokens":10000,"output_tokens":120}}}"#),
        ]
        let u = SessionUsage.parse(transcriptLines: transcript)
        check("reads the latest turn's context", u?.context == 100009)
        check("keeps the latest output", u?.output == 120)
        check("percent is against the 200k window", u?.percent == 50)
        check("a transcript with no usage yields nil",
              SessionUsage.parse(transcriptLines: [Substring(#"{"type":"user"}"#)]) == nil)
        // Cache-read heavy turns still count — a resumed session is mostly cache-read, and ignoring
        // it would read as an almost-empty window when it's actually nearly full.
        check("never exceeds 100%",
              SessionUsage(context: 500_000, output: 0).percent == 100)
        check("the bar never fully empties at low usage",
              SessionUsage(context: 100, output: 0).fraction < 0.01)

        print("menu poll cadence")
        // The capture is a ~140ms AppleScript on iTerm (measured), so it may only poll fast when a
        // confirmation is actually likely — otherwise an idle notch would burn it every couple of
        // seconds forever.
        check("fast right after a command",
              SessionStore.menuPollInterval(expectingConfirmation: true, menuShowing: false) == 1.2)
        check("fast while a dialog is up",
              SessionStore.menuPollInterval(expectingConfirmation: false, menuShowing: true) == 1.2)
        check("lazy when idle with nothing expected",
              SessionStore.menuPollInterval(expectingConfirmation: false, menuShowing: false) == 8.0)

        print("session cost")
        // Cost sums every turn priced by THAT turn's model — a session that switches models mustn't
        // be flat-rated. Two turns: 1M output on Opus ($75) + 1M output on Haiku ($4) = $79.
        let costLines = [
            Substring(#"{"type":"assistant","message":{"model":"claude-opus-4-8","usage":{"input_tokens":0,"output_tokens":1000000}}}"#),
            Substring(#"{"type":"user","message":{"content":"hi"}}"#),
            Substring(#"{"type":"assistant","message":{"model":"claude-haiku-4-5","usage":{"input_tokens":0,"output_tokens":1000000}}}"#),
        ]
        let cost = SessionCost.parse(transcriptLines: costLines)
        check("output tokens accumulate", cost?.outputTokens == 2_000_000)
        check("each turn priced by its own model", (cost?.dollars ?? 0) == 79.0)
        check("no usage yields nil cost",
              SessionCost.parse(transcriptLines: [Substring(#"{"type":"user"}"#)]) == nil)
        // Model classification drives the price — a misclassified model would misprice every token.
        check("opus is premium", Pricing.forModel("claude-opus-4-8") == .premium)
        check("sonnet is mid",   Pricing.forModel("claude-sonnet-5") == .mid)
        check("haiku is cheap",  Pricing.forModel("claude-haiku-4-5") == .cheap)
        check("unknown model falls back to premium (never under-counts)",
              Pricing.forModel("claude-something-new") == .premium)
        // Cache reads are ~10× cheaper than fresh input on premium — the split has to be applied,
        // not lumped, or a mostly-cached session reads as far pricier than it is.
        check("cache tiers price separately",
              Pricing.premium.cost(input: 0, output: 0, cacheWrite: 0, cacheRead: 1_000_000) == 1.5)

        print("session history")
        // The project folder name is a LOSSY encoding of the cwd — any directory with a hyphen
        // decodes wrong — which is why cwd is read from inside the transcript instead.
        let entry = SessionEntry(id: "abc", cwd: "/Users/me/Developer/claude-notch", modified: Date())
        check("project name comes from the real cwd", entry.project == "claude-notch")
        check("fresh session reads as now", entry.age == "now")
        check("age is compact",
              SessionEntry(id: "x", cwd: "/p", modified: Date().addingTimeInterval(-7200)).age == "2h")

        print("terminal preference")
        // An explicit choice must beat detection — otherwise --set-terminal silently does nothing
        // whenever another terminal happens to be running.
        var configured = NotchConfig()
        configured.terminalApp = "com.mitchellh.ghostty"
        check("explicit choice wins", TerminalApp.resolve(config: configured) == "com.mitchellh.ghostty")
        // An empty string is what a hand-edited config yields; it must not be treated as a choice.
        configured.terminalApp = ""
        check("blank is not a choice", TerminalApp.resolve(config: configured) != "")
        check("no duplicate bundle ids",
              Set(TerminalApp.known.map(\.id)).count == TerminalApp.known.count)
        check("Terminal.app is last resort",
              TerminalApp.known.last?.id == "com.apple.Terminal")
        check("unknown id degrades to itself", TerminalApp.name(for: "com.nope.nope") == "com.nope.nope")
        check("known id gives a friendly name",
              TerminalApp.name(for: "com.googlecode.iterm2") == "iTerm2")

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
