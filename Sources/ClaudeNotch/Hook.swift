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

        case "PreToolUse":
            let tool = payload["tool_name"] as? String ?? ""
            let input = payload["tool_input"] as? [String: Any] ?? [:]
            session.state = "working"
            session.status = describe(tool: tool, input: input)
            session.ask = nil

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

        case "Notification":
            // `notification_type` distinguishes "Claude is stuck on you" from "Claude is just sitting
            // idle". Reddening the notch for an idle prompt would cry wolf, so only the ones that
            // genuinely need a human turn it red.
            let type = payload["notification_type"] as? String ?? "permission_prompt"
            let message = (payload["message"] as? String) ?? "needs your attention"
            switch type {
            case "permission_prompt", "agent_needs_input", "elicitation_dialog":
                session.state = "blocked"
                session.status = Status(verb: "Waiting", detail: message)
            case "idle_prompt":
                session.state = "idle"
                session.status = Status()
            default:
                exit(0)                     // nothing the notch should react to
            }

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

    private static func readStdinJSON() -> [String: Any] {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
