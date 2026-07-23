//
//  Hook.swift
//  Claude Notch
//
//  `ClaudeNotch --hook <EventName>` — the CLI half of the app. Claude Code runs it on every hook
//  event, pipes the event JSON on stdin, and it writes ONE session file (see Session.swift). It must
//  stay fast: PreToolUse fires before every single tool call, and every millisecond here is latency
//  the user feels. So: no AppKit, no network, one read + one write, and the process-tree walk (the
//  only expensive thing) runs on SessionStart alone.
//
//  It also never fails loudly — a broken notch must never break someone's Claude session. Every path
//  exits 0.
//

import Foundation

enum Hook {
    /// Run the hook and exit. Always exit 0: a hook that errors out would surface as noise inside
    /// Claude Code, and a status overlay is never worth interrupting real work for.
    static func run(event: String) -> Never {
        let payload = readStdinJSON()
        let sessionID = (payload["session_id"] as? String) ?? "unknown"
        NotchPaths.ensureStateDir()
        logEvent(event, payload)

        if event == "SessionEnd" {
            for url in [NotchPaths.file(for: sessionID),
                        NotchPaths.reply(for: sessionID),
                        NotchPaths.queue(for: sessionID)] {
                try? FileManager.default.removeItem(at: url)
            }
            exit(0)
        }

        var session = load(sessionID) ?? Session(
            id: sessionID, state: "idle", status: Status(),
            cwd: (payload["cwd"] as? String) ?? FileManager.default.currentDirectoryPath,
            pid: 0, tty: "", updated: 0)

        if let cwd = payload["cwd"] as? String { session.cwd = cwd }
        if let mode = payload["permission_mode"] as? String { session.mode = mode }

        switch event {
        case "SessionStart":
            // The only place we pay for the process walk — the pid and tty are fixed for the
            // session's life, so everything after this is a pure file write.
            session.pid = claudePID()
            session.tty = tty(of: session.pid)
            session.state = "idle"
            session.status = Status()

        case "UserPromptSubmit":
            session.state = "working"
            session.status = .thinking
            session.subagents = Session.nextSubagents(session.subagentCount, event: event, tool: nil)

        case "PreCompact":
            // Compaction runs between turns with no tool call to caption it, so without this the notch
            // just sits idle through a visibly-busy REPL. Claude Code emits no progress for it — the
            // terminal's live percentage is a TUI render, not hook data — so we can only say it's
            // happening, not how far along. `trigger` is "auto" (context filled) or "manual" (/compact).
            session.state = "working"
            let trigger = payload["trigger"] as? String
            session.status = Status(verb: "Compacting",
                                    detail: trigger == "manual" ? "" : "context is full")
            session.ask = nil

        case "PreToolUse":
            let tool = payload["tool_name"] as? String ?? ""
            let input = payload["tool_input"] as? [String: Any] ?? [:]
            session.state = "working"
            session.status = describe(tool: tool, input: input)
            session.ask = nil
            // Delegating to a subagent — count it so the notch can show one is running. The subagent's
            // own tool calls fire their own PreToolUse events, which caption the notch as usual; this
            // just marks that the work is happening one level down. SubagentStop clears it.
            session.subagents = Session.nextSubagents(session.subagentCount, event: event, tool: tool)

            // Opt-in: hold this call and let the user answer it from the notch.
            //
            // ⚠️ The gate CANNOT tell whether Claude Code would actually have prompted — that
            // decision happens after PreToolUse hooks return. So it can hold a call that would have
            // sailed through on an allow-rule, and then nothing on screen ever explains why the
            // session stalled. Everything below exists to bound that damage:
            //   · a mode that never prompts is skipped outright;
            //   · an ABSENT permission_mode is skipped too — assuming "default" here meant holding
            //     calls in sessions that prompt for nothing, which wedged every Bash call for the
            //     full timeout (found the hard way, 2026-07-20);
            //   · no overlay running means no UI to hold behind, so no gate;
            //   · and `gate` itself trips a breaker after repeated unanswered holds.
            let mode = payload["permission_mode"] as? String
            let prompts = mode.map { !["bypassPermissions", "dontAsk", "plan"].contains($0) } ?? false
            if NotchConfig.load().gates(tool), prompts, NotchPaths.appIsRunning() {
                gate(session, tool: tool)   // never returns
            }

        case "PermissionRequest":
            // The RIGHT hook for the approve/deny feature: Claude Code fires this ONLY when it
            // genuinely needs a permission decision — so unlike the PreToolUse gate there's no
            // guessing whether it would have prompted, no opt-in, and no breaker. It blocks on us for
            // a real allow/deny, which is exactly the hold the notch already knows how to answer.
            let tool = payload["tool_name"] as? String ?? ""
            let input = payload["tool_input"] as? [String: Any] ?? [:]
            session.state = "blocked"
            session.status = describe(tool: tool, input: input)
            holdForPermission(session, tool: tool)   // never returns

        case "Notification":
            // `notification_type` distinguishes "Claude is stuck on you" from "Claude is just sitting
            // idle". An idle prompt is the ONLY kind that doesn't want a human — everything else
            // (permission, elicitation, agent-needs-input, and any type we don't recognise) is a
            // choice the user has to make, so the notch reddens and offers it. Catching the unknown
            // types too is deliberate: the goal is that EVERY in-session choice reaches the notch, so
            // a new notification kind should surface by default rather than be silently dropped.
            let type = payload["notification_type"] as? String ?? "permission_prompt"
            let message = (payload["message"] as? String) ?? "needs your attention"
            if type == "permission_prompt" {
                // Claude Code fires BOTH a PermissionRequest (blocking, with the tool + a real
                // allow/deny) AND this Notification for one permission. PermissionRequest already
                // holds it with a reply-file answer; creating a second, keystroke-answered ask here
                // would fight it. So let PermissionRequest own permission prompts entirely.
                exit(0)
            } else if type == "idle_prompt" {
                session.state = "idle"
                session.status = Status()
            } else {
                session.state = "blocked"
                session.status = Status(verb: "Waiting", detail: message)
                // Offer the choice on the notch itself. Unlike a gated tool call there's no blocking
                // hook to emit a decision — the prompt is live in the TUI — so the app answers it with
                // a keystroke, which needs a tty. A no-tty (desktop app) session still reddens with
                // the message, just without buttons that couldn't do anything.
                if !session.tty.isEmpty {
                    session.ask = Ask(id: UUID().uuidString, tool: "", detail: message,
                                      expires: Date().timeIntervalSince1970 + 3600, kind: "prompt")
                } else {
                    session.ask = nil
                }
            }

        case "SubagentStop":
            // A delegated subagent finished — drop one from the count (floored at 0 in nextSubagents
            // so a missed start can't push it negative).
            session.subagents = Session.nextSubagents(session.subagentCount, event: event, tool: nil)
            // Do NOT force state back to "working". A SubagentStop can arrive AFTER the turn already
            // ended — Claude Code emits a trailing one a second or two past Stop (seen in events.log:
            // `Stop` then `SubagentStop`). Forcing "working" there resurrects a finished session to a
            // stuck orange notch that nothing ever clears. In the normal mid-turn case the state is
            // already "working" from the subagent's own tool calls, so leaving it untouched is right
            // in every case: working stays working, blocked stays blocked, done stays done.

        case "Stop":
            // A message typed into the notch for a terminal-less session waits here: this is the one
            // moment Claude Code will take new input from a hook. `stop_hook_active` means we already
            // blocked once for this turn — blocking again would loop the session forever.
            let alreadyBlocked = payload["stop_hook_active"] as? Bool ?? false
            if !alreadyBlocked, let queued = takeQueuedMessage(sessionID) {
                session.state = "working"
                session.status = Status(verb: "Sent", detail: queued)
                session.updated = Date().timeIntervalSince1970
                save(session)
                emit([
                    "decision": "block",
                    "reason": "Claude Notch is delivering a follow-up the user typed from the notch.",
                    "hookSpecificOutput": [
                        "hookEventName": "Stop",
                        "additionalContext": "The user sent this from Claude Notch: \(queued)",
                    ],
                ])
            }
            session.state = "done"
            session.status = Status(verb: "Done", detail: "")
            session.ask = nil
            session.subagents = Session.nextSubagents(session.subagentCount, event: "Stop", tool: nil)

        default:
            exit(0)   // an event we don't model — leave the file untouched
        }

        session.updated = Date().timeIntervalSince1970
        save(session)
        exit(0)
    }

    static func matchesForTest(reply: Reply, ask: Ask) -> Bool { reply.id == ask.id }

    // MARK: The approval gate

    /// Hold this tool call on the notch and wait for a click. The hook process itself is the hold —
    /// Claude Code blocks on it, so staying alive here IS the pause.
    ///
    /// On timeout we emit `defer`, NOT `deny`: the user simply didn't get to it, and the safe
    /// interpretation of silence is "ask me the normal way", never "refuse". Nothing is lost —
    /// Claude Code then shows its own prompt exactly as if Claude Notch weren't installed.
    private static func gate(_ session: Session, tool: String) -> Never {
        let config = NotchConfig.load()
        var session = session
        let ask = Ask(id: UUID().uuidString,
                      tool: tool,
                      detail: session.status.detail,
                      expires: Date().timeIntervalSince1970 + config.approvalTimeout)
        session.state = "blocked"
        session.ask = ask
        session.updated = Date().timeIntervalSince1970
        save(session)

        let deadline = Date().addingTimeInterval(config.approvalTimeout)
        let replyURL = NotchPaths.reply(for: session.id)
        while Date() < deadline {
            if let data = try? Data(contentsOf: replyURL),
               let reply = try? JSONDecoder().decode(Reply.self, from: data) {
                try? FileManager.default.removeItem(at: replyURL)
                // Ignore an answer to some earlier ask — a leftover reply must never silently
                // approve a different tool call than the one the user actually looked at.
                if reply.id == ask.id {
                    session.state = "working"
                    session.ask = nil
                    session.updated = Date().timeIntervalSince1970
                    save(session)
                    var answered = config
                    answered.unansweredHolds = 0      // somebody's there — reset the breaker
                    answered.save()
                    emit(decision: reply.approved ? "allow" : "deny",
                         reason: reply.approved ? "Approved from Claude Notch."
                                                : "Denied from Claude Notch.")
                }
            }
            usleep(120_000)   // 120ms — a click feels instant, and the poll costs nothing
        }

        session.state = "working"
        session.ask = nil

        // BREAKER. A hold that times out means nobody answered — and the most likely reason is that
        // Claude Code was never going to prompt for this tool, so there was nothing on the notch
        // worth looking at. A few of those in a row and the feature is doing nothing but adding
        // `approvalTimeout` to every call, so it turns ITSELF off rather than quietly wedging the
        // session. Answering anything resets the count.
        var timedOut = config
        timedOut.unansweredHolds += 1
        if timedOut.unansweredHolds >= NotchConfig.holdsBeforeGivingUp {
            timedOut.approveTools = []
            timedOut.unansweredHolds = 0
            session.status = Status(verb: "Approvals off", detail: "nothing answered them")
        }
        timedOut.save()

        session.updated = Date().timeIntervalSince1970
        save(session)
        emit(decision: "defer", reason: "Claude Notch timed out; using the normal permission flow.")
    }

    private static func emit(decision: String, reason: String) -> Never {
        emit(["hookSpecificOutput": [
            "hookEventName": "PreToolUse",
            "permissionDecision": decision,
            "permissionDecisionReason": reason,
        ]])
    }

    // MARK: The permission hold (PermissionRequest)

    /// How long to hold a PermissionRequest on the notch before handing back to Claude Code's own
    /// prompt. Long, unlike the PreToolUse gate's 20s: this fires only when Claude REALLY needs a
    /// human, and if the notch weren't here Claude would sit on its own prompt just as long — so
    /// waiting costs nothing that wasn't already going to be waited.
    static let permissionTimeout: Double = 120

    /// Hold a genuine permission request on the notch and answer it with the same Reply file the
    /// PreToolUse gate uses. Emits the PermissionRequest-shaped decision, or exits 0 on timeout so
    /// Claude Code falls back to its own prompt exactly as if the notch weren't installed.
    private static func holdForPermission(_ session: Session, tool: String) -> Never {
        // No overlay running means no UI to hold behind — hand straight back to Claude Code.
        guard NotchPaths.appIsRunning() else { exit(0) }
        var session = session
        let ask = Ask(id: UUID().uuidString, tool: tool, detail: session.status.detail,
                      expires: Date().timeIntervalSince1970 + permissionTimeout)
        session.state = "blocked"
        session.ask = ask
        session.updated = Date().timeIntervalSince1970
        save(session)

        let deadline = Date().addingTimeInterval(permissionTimeout)
        let replyURL = NotchPaths.reply(for: session.id)
        while Date() < deadline {
            if let data = try? Data(contentsOf: replyURL),
               let reply = try? JSONDecoder().decode(Reply.self, from: data) {
                try? FileManager.default.removeItem(at: replyURL)
                // A leftover reply to an earlier ask must never answer this one.
                if reply.id == ask.id {
                    session.state = "working"
                    session.ask = nil
                    session.updated = Date().timeIntervalSince1970
                    save(session)
                    emitPermission(behavior: reply.approved ? "allow" : "deny",
                                   message: reply.approved ? nil : "Denied from Claude Notch.")
                }
            }
            usleep(120_000)   // 120ms — a click feels instant, and the poll costs nothing
        }

        // Nobody answered in time: drop the hold and let Claude Code show its own prompt. The session
        // is still waiting on the user, just in the terminal now, so it stays blocked without buttons.
        session.ask = nil
        session.updated = Date().timeIntervalSince1970
        save(session)
        exit(0)
    }

    private static func emitPermission(behavior: String, message: String?) -> Never {
        var decision: [String: Any] = ["behavior": behavior]
        if let message { decision["message"] = message }
        emit(["hookSpecificOutput": [
            "hookEventName": "PermissionRequest",
            "decision": decision,
        ]])
    }

    private static func emit(_ object: [String: Any]) -> Never {
        if let data = try? JSONSerialization.data(withJSONObject: object) {
            FileHandle.standardOutput.write(data)
        }
        exit(0)
    }

    /// Take the queued message, if there is one, and remove it — delivery must happen exactly once.
    private static func takeQueuedMessage(_ sessionID: String) -> String? {
        let url = NotchPaths.queue(for: sessionID)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String, !text.isEmpty
        else { return nil }
        try? FileManager.default.removeItem(at: url)
        return text
    }

    // MARK: Tool → caption

    /// Turn a tool call into the notch's two-part caption. The verb is what Claude is DOING (a word a
    /// human reads at a glance from across the desk); the detail is the thing it's doing it to.
    static func describe(tool: String, input: [String: Any]) -> Status {
        let path = (input["file_path"] as? String).map(shorten)
        switch tool {
        case "Read":            return Status(verb: "Reading",   detail: path ?? "")
        case "Edit":            return Status(verb: "Editing",   detail: path ?? "")
        case "Write":           return Status(verb: "Writing",   detail: path ?? "")
        case "NotebookEdit":    return Status(verb: "Editing",   detail: path ?? "")
        case "Bash":            return Status(verb: "Running",   detail: oneLine(input["command"] as? String ?? ""))
        case "Grep":            return Status(verb: "Searching", detail: input["pattern"] as? String ?? "")
        case "Glob":            return Status(verb: "Looking",   detail: input["pattern"] as? String ?? "")
        case "WebFetch":        return Status(verb: "Fetching",  detail: host(input["url"] as? String ?? ""))
        case "WebSearch":       return Status(verb: "Searching", detail: input["query"] as? String ?? "")
        case "Task":            return Status(verb: "Delegating", detail: input["description"] as? String ?? "")
        case "TodoWrite":       return Status(verb: "Planning",  detail: "")
        case let t where t.hasPrefix("mcp__"):
            // "mcp__linear__create_issue" → "linear · create issue"
            let parts = t.dropFirst(5).split(separator: "_", omittingEmptySubsequences: true)
            return Status(verb: "Calling", detail: parts.joined(separator: " "))
        default:                return Status(verb: tool.isEmpty ? "Working" : tool, detail: "")
        }
    }

    /// Keep the last two path components — enough to identify the file, short enough for the notch.
    private static func shorten(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.suffix(2).joined(separator: "/")
    }

    /// Collapse a shell command to a single trimmed line (the notch caption is one row).
    private static func oneLine(_ command: String) -> String {
        command.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static func host(_ url: String) -> String { URL(string: url)?.host ?? url }

    // MARK: Process identity

    /// Walk up from this hook process to the `claude` that spawned it. Claude Code runs hook commands
    /// through a shell, so the parent is usually `sh`, not `claude` — hence the walk rather than a
    /// bare `getppid()`. Bounded so a surprising process tree can't spin.
    static func claudePID() -> Int32 {
        var pid = getppid()
        for _ in 0..<6 {
            guard pid > 1 else { break }
            let info = ps(["-o", "ppid=,comm=", "-p", "\(pid)"])
            let parts = info.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let parent = parts.first.flatMap({ Int32($0) }) else { break }
            let comm = parts.count > 1 ? String(parts[1]) : ""
            if comm.contains("claude") { return pid }
            pid = parent
        }
        return getppid()   // couldn't identify it — the immediate parent is the best guess
    }

    /// The controlling terminal of `pid`, as a device path — or "" when it has none (the Claude
    /// desktop app, a launchd job, a CI run). "" is the honest signal that send/focus can't work.
    static func tty(of pid: Int32) -> String {
        let name = ps(["-o", "tty=", "-p", "\(pid)"]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != "??", name != "-" else { return "" }
        return name.hasPrefix("/") ? name : "/dev/" + name
    }

    private static func ps(_ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Session file IO

    static func load(_ id: String) -> Session? {
        guard let data = try? Data(contentsOf: NotchPaths.file(for: id)) else { return nil }
        return try? JSONDecoder().decode(Session.self, from: data)
    }

    static func save(_ session: Session) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        // Atomic: the app's directory watcher can fire mid-write, and a half-written file would
        // decode to nil and blank the notch for a frame.
        try? data.write(to: NotchPaths.file(for: session.id), options: .atomic)
    }

    /// Append one line per hook to `events.log` when `logEvents` is on — a diagnostic for finding out
    /// what Claude Code actually emits (does a model-switch confirmation fire a hook, and if so which
    /// one?). Best-effort and silent: a logging failure must never disturb the session.
    private static func logEvent(_ event: String, _ payload: [String: Any]) {
        guard NotchConfig.load().logEvents == true else { return }
        let type = payload["notification_type"].map { " type=\($0)" } ?? ""
        let msg = (payload["message"] as? String).map { " msg=\($0)" } ?? ""
        let line = "\(Int(Date().timeIntervalSince1970)) \(event)\(type)\(msg)\n"
        let url = NotchPaths.stateDir.appendingPathComponent("events.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    private static func readStdinJSON() -> [String: Any] {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
