//
//  SessionStore.swift
//  Claude Notch
//
//  The app's brain — the counterpart to Sentient's CommandCoordinator, but far dumber, because the
//  work happens in `claude` and we only ever REPORT it. It watches the state directory, picks the
//  session the notch should show, and owns the phase the window renders.
//
//  Watching is a DispatchSource vnode watch on the DIRECTORY (not per-file): hooks create and delete
//  files constantly, and a per-file watch would need constant re-arming. One directory event → re-read
//  every file. There are only ever a handful.
//

import AppKit
import Observation

@MainActor
@Observable
final class SessionStore {

    /// What the notch renders right now.
    private(set) var phase: NotchPhase = .hidden
    /// The session the notch is speaking for.
    private(set) var active: Session?
    /// How many live sessions there are. Above one, the notch names the project it's showing —
    /// otherwise STOP and the input box would be aimed at something the user can't identify.
    private(set) var liveCount: Int = 0
    /// Every live session, attention-sorted (see `order`) — the sessions drawer's top half. The
    /// notch still SPEAKS for one session (`active`); this is the overview of all of them.
    private(set) var liveSessions: [Session] = []
    /// The active session's context-window usage, read from its transcript. Drives the context
    /// meter — nil while there's no session or no readable usage yet.
    private(set) var usage: SessionUsage?
    private var usageID: String?
    private var lastUsageAt = Date.distantPast
    /// A transient one-liner that overrides the caption (e.g. "no terminal to send to").
    private(set) var notice: String?
    /// The cursor is over the idle notch — the shell swells (see NotchView).
    private(set) var hovering = false
    /// The full panel is open. While Claude is working the notch RESTS compact — just the glow
    /// around the real cutout — and only a press opens the status line, STOP and the buttons.
    /// Leaving the notch closes it again, so it can never be left stuck open.
    private(set) var expanded = false
    /// The notch auto-opened to announce a new attention event (a permission ask, a finish) with no
    /// hover — vibe-notch's "notification slides out". A timed flag: it reads exactly like a
    /// hover-peek in the view, then retracts on its own. Lives here (not view state) because the
    /// window controller hit-tests the live silhouette and has to know the notch grew.
    private(set) var autoPeek = false
    private var autoPeekToken = 0
    /// The model/reasoning drawer is open, growing the notch. Lives HERE rather than as view state
    /// because the window controller hit-tests against the live silhouette — if it didn't know the
    /// notch had grown, the whole drawer would be click-dead.
    /// Which drawer is open under the input field. Only ever one — two open at once would push the
    /// notch halfway down the screen.
    enum Drawer { case none, model, sessions, settings }
    private(set) var drawer: Drawer = .none
    /// Snapshotted when the sessions drawer opens: scanning transcripts touches the disk, so it must
    /// not happen on every render.
    private(set) var recentSessions: [SessionEntry] = []
    /// The connected session's rough cumulative cost, computed when the sessions drawer opens — a
    /// whole-transcript read, too heavy for the live path, so it's shown only where you'd look for it.
    private(set) var connectedCost: SessionCost?

    var status: Status {
        if let notice { return Status(verb: "", detail: notice) }
        if let menu { return Status(verb: "Choose", detail: menu.question) }
        return active?.status ?? Status()
    }

    /// How many delegated subagents the active session is running — drives the caption's subagent
    /// badge. Zero while there's nothing delegated.
    var subagentCount: Int { active?.subagentCount ?? 0 }

    /// A numbered choice dialog scraped off the terminal screen (a `/model` confirmation and its
    /// kin fire NO hook — see TUIMenu). While one is up it owns the notch: phase reads blocked and
    /// the options render as buttons.
    private(set) var menu: TUIMenu?
    private var menuPollTask: Task<Void, Never>?
    /// When the notch last SENT a slash command — the one moment a confirmation dialog is genuinely
    /// likely to appear. The screen capture is a ~140ms AppleScript on iTerm (measured), so it polls
    /// fast only in the short window after a command (or while a dialog is up) and slowly otherwise.
    private var lastCommandAt = Date.distantPast

    /// The tool call currently held at the gate — this is what puts Approve/Deny on the notch.
    /// Suppressed while a notice is up so a flash can't sit on top of the buttons, and once we've
    /// answered it: a prompt-kind ask isn't cleared by any hook, so its file lingers until Claude's
    /// next event — `dismissedAskID` keeps the answered buttons from re-appearing in that window.
    var pendingAsk: Ask? {
        guard notice == nil, let ask = active?.liveAsk, ask.id != dismissedAskID else { return nil }
        return ask
    }
    /// The last ask we answered, held so its stale file doesn't re-offer buttons before a hook clears it.
    private var dismissedAskID: String?

    /// Whether the notch is currently grown to fit the approval row. The window controller needs
    /// this too — its cursor hit-test runs against the live silhouette, so it has to agree with
    /// what's actually drawn or the buttons would sit in a click-dead strip.
    /// Buttons appear once the notch is showing its caption — either hovered open (the peek) or
    /// clicked into the full panel. Compact-at-rest is glow-only by definition.
    /// The full text a blocked notch is showing. The view and the window's silhouette hit-test must
    /// agree on its wrapped HEIGHT, so both derive it from this one string.
    var blockedMessage: String? {
        guard phase == .blocked else { return nil }
        let joined = [status.verb, status.detail].filter { !$0.isEmpty }.joined(separator: "  ")
        return joined.isEmpty ? nil : joined
    }

    var showsApprovalButtons: Bool {
        (pendingAsk != nil || menu != nil) && (hovering || autoPeek || expanded) && phase == .blocked
    }

    /// Bumped on every phase change; a delayed transition only fires if it still holds the latest
    /// token, so a slow "retract after done" can never clobber a newer run that started meanwhile.
    private var phaseToken = 0
    /// The session the notch has committed to. Held until it stops being busy — see `reload`.
    private var stickyID: String?
    /// Finishes we've already played the green flourish for, as "id@updated".
    ///
    /// "done" is an EVENT, but the hook leaves it sitting in the session file as a resting state —
    /// so without this, every later reload (a hover, dismissing the field, a sibling session
    /// updating) re-reads "done" and replays the flourish. The notch flashed green every time it
    /// collapsed. The timestamp is part of the key so the NEXT finish still celebrates.
    private var flourished: Set<String> = []
    private var watcher: DispatchSourceFileSystemObject?
    private var dirFD: CInt = -1

    // MARK: Lifecycle

    func start() {
        NotchPaths.ensureStateDir()
        reload()
        watch()
        pollMenus()
    }

    private func watch() {
        dirFD = open(NotchPaths.stateDir.path, O_EVTONLY)
        guard dirFD >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: dirFD, eventMask: [.write, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
        source.setCancelHandler { [dirFD] in close(dirFD) }
        source.resume()
        watcher = source
    }

    // MARK: Reading the world

    /// Re-read every session file and re-derive the phase. Cheap by construction — one small JSON per
    /// live `claude`, and this only runs when the directory actually changed.
    private func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: NotchPaths.stateDir, includingPropertiesForKeys: nil)) ?? []
        let sessions = files
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> Session? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(Session.self, from: data)
            }

        let live = Self.live(sessions, now: Date().timeIntervalSince1970)
        for stale in sessions where !live.contains(stale) {
            try? FileManager.default.removeItem(at: NotchPaths.file(for: stale.id))
        }

        liveCount = live.count
        liveSessions = Self.order(live)

        let next = Self.pick(live, sticky: stickyID)
        stickyID = next?.phase.isBusy == true ? next?.id : nil

        // Forget receipts for sessions that are gone, so the set can't grow without bound.
        let liveReceipts = Set(live.map(Self.receipt))
        flourished.formIntersection(liveReceipts)

        active = next
        refreshUsage()
        // Don't yank the field out from under the user — UNLESS a session is holding a live prompt
        // that needs them. A permission/elicitation choice is exactly the thing the input field must
        // yield to (and it's how a model change made FROM the notch surfaces its confirmation).
        if phase == .typing, next?.liveAsk == nil { return }
        // A scraped menu owns the phase until it leaves the screen — the session files know nothing
        // of it, so re-deriving from them here would collapse the notch mid-choice.
        if menu != nil { return }

        // A finish we've already celebrated is just an idle session — don't flash green again.
        var resolved = next?.phase ?? .hidden
        if let next, resolved == .done {
            if flourished.contains(Self.receipt(next)) { resolved = .hidden }
            else { flourished.insert(Self.receipt(next)) }
        }
        apply(resolved)
    }

    /// Re-read the active session's context usage off the transcript. THROTTLED: reload fires on
    /// every hook event (a tool call apiece), and each read tails 512KB of disk — recomputing more
    /// than every couple of seconds is pure waste since the number barely moves that fast. Runs off
    /// the main actor so the notch keeps animating. Clears immediately when the session changes so a
    /// stale meter never rides a new session.
    private func refreshUsage() {
        guard let active else { usage = nil; usageID = nil; return }
        // A new session drops the stale meter AND forces an immediate re-read — otherwise the 2s
        // throttle below could leave the switched-to session's meter blank for up to two seconds.
        if active.id != usageID { usage = nil; usageID = active.id; lastUsageAt = .distantPast }
        guard Date().timeIntervalSince(lastUsageAt) > 2 else { return }
        lastUsageAt = Date()
        let id = active.id
        Task { @MainActor [weak self] in
            let found = await Task.detached { SessionHistory.usage(forSession: id) }.value
            guard let self, self.active?.id == id else { return }           // session moved on
            self.usage = found
        }
    }

    /// Identifies one particular finish: the session AND the moment it finished.
    private nonisolated static func receipt(_ session: Session) -> String {
        "\(session.id)@\(session.updated)"
    }

    /// How long an UNVERIFIABLE session may go without a hook writing to it before we call it dead.
    /// Generous on purpose: it only has to be shorter than "forever", and any live session rewrites
    /// its file on every single hook event, so real silence this long means the process is gone.
    nonisolated static let staleAfter: TimeInterval = 2 * 60 * 60

    /// Which session files still describe a running `claude`. A process that died without SessionEnd
    /// (a crash, a `kill -9`, a force-quit terminal) leaves its file behind, and a dead run would
    /// glow forever — so this is what stops the notch showing ghosts. Pure and static so the
    /// self-test asserts the REAL rule rather than a copy of it that can drift.
    ///
    /// Two cases, because only one of them can be asked about:
    ///   · a REAL pid — ask the kernel; that's authoritative. (EPERM still means alive: the process
    ///     exists, we just don't own it.)
    ///   · `pid <= 1` — no SessionStart ever ran for this session, which is exactly what happens when
    ///     the hooks are installed MID-SESSION. There's no pid to ask about, and these used to be
    ///     kept unconditionally — which made them IMMORTAL. One that then died without SessionEnd
    ///     left a file saying "working" that outlived the process, the app, and reboots: a notch
    ///     stuck glowing with nothing left in the world able to clear it. Bound those by staleness.
    nonisolated static func live(_ sessions: [Session], now: TimeInterval) -> [Session] {
        sessions.filter { session in
            guard session.pid > 1 else { return now - session.updated < staleAfter }
            return kill(session.pid, 0) == 0 || errno == EPERM
        }
    }

    /// Which session the notch speaks for. Pure and static so the self-test asserts the REAL rule
    /// rather than a copy of it that can drift.
    ///
    /// STICKY is the whole point: with two sessions working at once, "most recently updated" flips on
    /// every single tool call — the notch would strobe between projects, and STOP would land on
    /// whichever one happened to be showing at the instant of the click. So once the notch commits to
    /// a session it keeps it until that session stops being busy.
    nonisolated static func pick(_ live: [Session], sticky: String?) -> Session? {
        // A held approval always wins: it's blocking on a human and can't wait its turn.
        if let held = live.first(where: { $0.liveAsk != nil }) { return held }
        if let stuck = sticky.flatMap({ id in live.first { $0.id == id } }), stuck.phase.isBusy {
            return stuck
        }
        // Otherwise: busy outranks idle (an idle session must never mask a running one), then
        // most-recently-active.
        return live.sorted {
            $0.phase.isBusy == $1.phase.isBusy ? $0.updated > $1.updated : $0.phase.isBusy
        }.first
    }

    /// The drawer's sort: whoever needs a human first. A held ask outranks everything (it's
    /// blocking), then blocked, then working, then the idle rest — newest first within a rank.
    /// Static and pure so the self-test asserts the real rule.
    nonisolated static func order(_ live: [Session]) -> [Session] {
        func rank(_ s: Session) -> Int {
            if s.liveAsk != nil { return 0 }
            switch s.phase {
            case .blocked: return 1
            case .working: return 2
            default:       return 3
            }
        }
        return live.sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0.updated > $1.updated }
    }

    // MARK: Phase transitions

    private func apply(_ next: NotchPhase) {
        guard next != phase else { return }
        setPhase(next)
        // `done` is a flourish, not a resting state: hold the green tick, then retract.
        if next == .done { hide(after: 2.0) }
        // Announce the event by popping open on its own — a permission ask stays out long enough to
        // read and click; a finish just flashes its caption alongside the green retract.
        if next == .blocked { popOpen(for: 10); playAlert(.blocked) }
        else if next == .done { popOpen(for: 2); playAlert(.done) }
    }

    /// A system sound for an attention event — opt-in (`config.soundAlerts`), so silence is the
    /// default. Reads config per event: these fire rarely and the file is tiny. `blocked` gets an
    /// alerting tone, `done` a softer completion chime.
    private func playAlert(_ phase: NotchPhase) {
        guard NotchConfig.load().soundAlerts == true else { return }
        let name: NSSound.Name = phase == .blocked ? "Funk" : "Glass"
        NSSound(named: name)?.play()
    }

    /// Auto-open the notch for `seconds`, then retract — unless a newer pop or a phase change has
    /// superseded this one (the token guards that, like `hide`).
    private func popOpen(for seconds: Double) {
        autoPeek = true
        autoPeekToken &+= 1
        let token = autoPeekToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.autoPeekToken == token else { return }
            self.autoPeek = false
        }
    }

    private func setPhase(_ next: NotchPhase) {
        phase = next
        phaseToken &+= 1
        if next != .hidden { notice = nil }
        if next == .hidden { expanded = false }   // never reopen already-expanded on the next run
        if next == .hidden || next == .typing { autoPeek = false }
        if next != .typing { drawer = .none }
    }

    private func hide(after seconds: Double) {
        let token = phaseToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.phaseToken == token else { return }
            self.setPhase(.hidden)
        }
    }

    /// Show a message on the notch for a beat, then get out of the way.
    private func flash(_ message: String) {
        notice = message
        let token = phaseToken &+ 1
        phaseToken = token
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard let self, self.phaseToken == token else { return }
            self.notice = nil
            self.reload()
        }
    }

    // MARK: Intent from the notch

    func setHovering(_ value: Bool) { hovering = value }

    /// Answer a held tool call. The hook is sitting in a poll loop waiting for exactly this file;
    /// the id goes with it so a reply can never be applied to a different call than the one shown.
    /// `in:` targets a session other than the active one — the drawer's inline ✓/✕ on a sibling.
    func answer(_ ask: Ask, approved: Bool, in session: Session? = nil) {
        guard let target = session ?? active else { return }
        dismissedAskID = ask.id
        autoPeek = false          // the user took over — let the popup retract
        autoPeekToken &+= 1
        // The cached route only fits the ACTIVE session; a sibling resolves its own.
        let targetRoute = target.id == active?.id ? route : TerminalBridge.route(for: target)
        // A prompt-kind ask is a live TUI choice, not a gated tool call — answer it with a keystroke
        // into the terminal rather than a Reply file that only the (long-gone) blocking hook reads.
        if ask.isPrompt {
            switch TerminalBridge.answerPrompt(approved: approved, to: target, route: targetRoute) {
            case .sent:      flash(approved ? "approved" : "denied")
            case .noTTY:     flash("needs a terminal session")
            case .notFound:  flash(approved ? "couldn’t reach its terminal"
                                            : "can’t deny here — answer in the terminal")
            case .failed(let reason): flash(reason)
            }
            return
        }
        guard let data = try? JSONEncoder().encode(Reply(id: ask.id, approved: approved)) else { return }
        try? data.write(to: NotchPaths.reply(for: target.id), options: .atomic)
        flash(approved ? "approved" : "denied")
    }

    /// Raise a specific session's terminal — the drawer row's click. If the session has no
    /// terminal (desktop-app session), open one in the background via `claude --resume` so
    /// shell wrappers like headroom stay alive rather than opening the Claude desktop app.
    func focus(_ session: Session) {
        if session.hasTTY {
            TerminalBridge.focus(session)
        } else {
            let entry = SessionEntry(id: session.id, cwd: session.cwd,
                                     modified: Date(timeIntervalSince1970: session.updated))
            _ = SessionHistory.resume(entry)
        }
    }

    // MARK: TUI menus — the screen scrape

    /// Slash-command confirmations (`/model` …) fire no hook at all, so the terminal screen itself
    /// is the only signal. SMART polling, not a constant tail: capture only while the session is
    /// QUIET — a dialog can only be sitting there waiting for the user then — never while Claude
    /// works (hooks own that), and back off once the session has been quiet a while.
    /// How long after a notch-sent command to keep polling fast for its confirmation dialog. A
    /// confirmation appears within a second; 30s is generous slack.
    static let confirmationWindow: Double = 30

    /// The capture cadence, as a pure function so the self-test pins it. Fast (1.2s) only when a
    /// confirmation is expected or one is already on screen; otherwise a lazy 8s — enough to catch a
    /// dialog typed straight into the terminal without paying ~140ms of AppleScript every couple of
    /// seconds through every idle stretch.
    nonisolated static func menuPollInterval(expectingConfirmation: Bool, menuShowing: Bool) -> Double {
        expectingConfirmation || menuShowing ? 1.2 : 8.0
    }

    private func pollMenus() {
        menuPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Fast only when a confirmation is likely (just sent a command, or one is already
                // showing); slow otherwise, since the capture is a ~140ms AppleScript on iTerm and a
                // spontaneous terminal-typed dialog can wait a few seconds to surface.
                let expecting = Date().timeIntervalSince(self.lastCommandAt) < Self.confirmationWindow
                let interval = Self.menuPollInterval(expectingConfirmation: expecting,
                                                     menuShowing: self.menu != nil)
                try? await Task.sleep(for: .seconds(interval))
                await self.scanForMenu()
            }
        }
    }

    /// Is there any point capturing right now?
    private var menuPollEligible: Bool {
        switch phase {
        case .working: return false            // Claude is running — hooks own this
        case .blocked: return menu != nil      // a hook-held ask isn't ours to scrape over
        case .hidden, .done, .typing: return true
        }
    }

    private func scanForMenu() async {
        guard menuPollEligible, let session = active else {
            if menu != nil { menuGone() }
            return
        }
        let r = route
        guard r.canSendKeys else { return }    // capture works exactly where keys do: tmux/iTerm2
        // The capture execs tmux / runs AppleScript — off the main actor, the notch keeps animating.
        let screen = await Task.detached { TerminalBridge.capture(session, route: r) }.value
        // The active session can switch WHILE the capture is in flight. Acting on this screen now
        // would pin a menu to the wrong session — and `choose` would then fire a keystroke into a
        // terminal the user never saw the dialog in. Drop a stale read.
        guard active?.id == session.id else { return }
        guard let screen else { return }
        if let found = TUIMenu.parse(screen) { menuFound(found) }
        else if menu != nil { menuGone() }
    }

    private func menuFound(_ found: TUIMenu) {
        if found.sameChoice(as: menu) { menu = found; return }   // just the cursor moving
        let isNew = menu == nil
        menu = found
        setPhase(.blocked)
        popOpen(for: 20)
        if isNew { playAlert(.blocked) }   // a fresh dialog is an attention event, same as a hook ask
    }

    /// The dialog left the screen — answered in the terminal, or cancelled. Fall back to whatever
    /// the session files say is really happening.
    private func menuGone() {
        menu = nil
        reload()
    }

    /// Answer the on-screen dialog: press the option's number key — Claude Code menus act on the
    /// digit alone, no Return needed.
    func choose(_ option: TUIMenu.Option) {
        guard let active else { return }
        autoPeek = false
        autoPeekToken &+= 1
        switch TerminalBridge.press(String(option.number), to: active, route: route) {
        case .sent:
            menu = nil
            flash(option.label)
        case .noTTY, .notFound:
            flash("couldn’t reach its terminal")
        case .failed(let reason):
            flash(reason)
        }
    }

    /// Pressing the notch. Idle → the input field. Busy → open the full panel from compact.
    func notchClicked() {
        if phase == .hidden { setPhase(.typing) } else { expanded = true }
    }

    func dismissTyping() {
        guard phase == .typing else { return }
        setPhase(.hidden)
        // Reload on the NEXT turn, not this one. A run may have finished while the field was open, and
        // a synchronous reload here would coalesce typing→hidden→done into a single observed change —
        // SwiftUI then animates one giant typing→done cross-fade (selectors + picker fading over the
        // caption, the picker's height still reserved) instead of two clean adjacent transitions.
        Task { @MainActor [weak self] in self?.reload() }
    }

    /// Back to compact. Called when the cursor leaves the open panel, on Esc, and whenever the
    /// notch goes away — an expanded panel must never outlive what it was showing.
    func collapse() { expanded = false }

    func toggleDrawer(_ which: Drawer) {
        if drawer == which { drawer = .none; return }
        if which == .sessions {
            recentSessions = SessionHistory.recent()
            connectedCost = nil
            // Cost is a whole-transcript read — do it off the main actor so opening the drawer stays
            // instant, and drop the result if the session moved on before it lands.
            if let id = active?.id {
                Task { @MainActor [weak self] in
                    let cost = await Task.detached { SessionHistory.cost(forSession: id) }.value
                    guard let self, self.active?.id == id else { return }
                    self.connectedCost = cost
                }
            }
        }
        drawer = which
    }

    func resume(_ entry: SessionEntry) {
        drawer = .none
        setPhase(.hidden)
        if !SessionHistory.resume(entry) { flash("couldn’t open that session") }
    }

    // MARK: Settings

    /// The terminal `resume` launches into, nil = system default. Read from config per access — the
    /// settings drawer is rarely open and the file is tiny.
    var currentTerminal: String? { NotchConfig.load().terminalApp }

    func setTerminal(_ bundleID: String?) {
        var config = NotchConfig.load()
        config.terminalApp = bundleID
        config.save()
    }

    /// Whether a system sound plays on an attention event. Read from config per access — the
    /// settings drawer is rarely open.
    var soundAlerts: Bool { NotchConfig.load().soundAlerts == true }

    func setSoundAlerts(_ on: Bool) {
        var config = NotchConfig.load()
        config.soundAlerts = on
        config.save()
        if on { NSSound(named: "Glass")?.play() }   // a preview, so the toggle isn't a silent guess
    }

    // MARK: Model / effort / mode

    /// How we can reach the active session, cached — resolving it probes tmux and AppleScript, far
    /// too costly to redo per render. Keyed by session id + tty so it re-resolves when either moves
    /// (e.g. the user attaches the session to tmux mid-flight).
    private var routeCache: (key: String, route: TerminalBridge.Route)?

    var route: TerminalBridge.Route {
        guard let active, active.hasTTY else { return .none }
        let key = "\(active.id)@\(active.tty)"
        if let cached = routeCache, cached.key == key { return cached.route }
        let resolved = TerminalBridge.route(for: active)
        routeCache = (key, resolved)
        return resolved
    }

    /// Can the selectors do anything? They drive the session by typing into its terminal, so a
    /// session we can't reach gets them disabled rather than silently doing nothing.
    var canSteer: Bool { route.canSend }
    /// Permission mode needs a bare keystroke, which Terminal.app can't deliver.
    var canCycleMode: Bool { route.canSendKeys }

    /// Model and effort aren't reported by any hook, so the displayed value comes from
    /// settings.json — which is exactly where Claude Code saves them when `/model` or `/effort`
    /// runs, so it tracks. Re-read per access; it's a small file and this is only read while the
    /// panel is open. Permission mode is different — that DOES come from the hooks.
    var currentModel: String { Self.settingsValue("model", default: "opus") }
    var currentEffort: String { Self.settingsValue("effortLevel", default: "high") }

    private nonisolated static func settingsValue(_ key: String, default fallback: String) -> String {
        guard let data = try? Data(contentsOf: NotchPaths.settings),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object[key] as? String
        else { return fallback }
        // settings.json carries full ids like "claude-fable-5[1m]"; the menu speaks in short names.
        let short = Picker.models.first { raw.localizedCaseInsensitiveContains($0.value) }
        return short?.value ?? raw
    }

    func setModel(_ value: String) { runCommand("/model \(value)", note: "model → \(value)") }
    func setEffort(_ value: String) { runCommand("/effort \(value)", note: "effort → \(value)") }

    /// Permission mode has no command — Claude Code only exposes it as a Shift-Tab CYCLE — so
    /// getting to a specific mode means pressing the right number of times from where we are.
    /// If we don't know the current mode we do nothing: cycling blind could land the session in
    /// `auto`, which is not a mode to end up in by accident.
    func setMode(_ value: String) {
        guard let active, active.hasTTY else { flash("needs a terminal session"); return }
        guard let steps = Picker.cycleSteps(from: active.permissionMode, to: value) else {
            flash("can’t tell the current mode")
            return
        }
        guard steps > 0 else { return }
        switch TerminalBridge.sendKeys(TerminalBridge.shiftTab, to: active, repeated: steps,
                                       route: route) {
        case .sent:      flash("mode → \(value)")
        case .noTTY:     flash("needs a terminal session")
        case .notFound:  flash("couldn’t find its terminal window")
        case .failed(let reason): flash(reason)
        }
    }

    private func runCommand(_ command: String, note: String) {
        guard let active, active.hasTTY else { flash("needs a terminal session"); return }
        lastCommandAt = Date()   // a command often summons a confirmation — poll fast for it now
        switch TerminalBridge.send(command, to: active, route: route) {
        case .sent:      flash(note)
        case .noTTY:     flash("needs a terminal session")
        case .notFound:  flash("couldn’t find its terminal window")
        case .failed(let reason): flash(reason)
        }
    }

    /// The left-hand mark: jump to wherever this session actually lives.
    func revealSession() {
        guard let active else { return }
        TerminalBridge.focus(active)
    }

    func stop() {
        guard let active, active.phase.isBusy else { return }
        if TerminalBridge.stop(active) {
            flash("stopped")
        } else {
            flash("couldn’t reach that session")
        }
    }

    func submit(_ text: String) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { dismissTyping(); return }
        guard let active else { flash("no Claude session running"); return }

        // Retract ONLY once the message is on its way. Doing it up front (as this once did) hid the
        // notch before the flash could land, so every failure looked like the input just vanishing.

        // No terminal attached. Open one in the background via `claude --resume` — this respects
        // shell wrappers like headroom (the interactive login shell sources the user's rc, so
        // aliases/functions that wrap `claude` stay alive). If Claude is still mid-run, queue
        // the message for the Stop hook to hand over; otherwise the terminal opens and the user
        // can send from there once Claude initialises.
        guard active.hasTTY else {
            let entry = SessionEntry(id: active.id, cwd: active.cwd,
                                     modified: Date(timeIntervalSince1970: active.updated))
            _ = SessionHistory.resume(entry)
            if active.phase.isBusy, queue(line, for: active) {
                flash("queued — Claude will pick it up when it finishes")
            } else {
                flash("opened terminal in \(active.project)")
            }
            return
        }

        switch TerminalBridge.send(line, to: active, route: route) {
        case .sent:
            // Don't fake a working phase — the session's own UserPromptSubmit hook will raise the
            // notch a beat later, and that's the honest signal that Claude actually received it.
            setPhase(.hidden)
        case .noTTY:
            flash("that session has no terminal — open it to reply")
        case .notFound:
            flash("couldn’t find its terminal window")
        case .failed(let reason):
            flash(reason)
        }
    }

    /// Park a message for the Stop hook to hand over. One slot per session: a second message
    /// replaces the first rather than stacking, because two follow-ups delivered as one blob at an
    /// unpredictable moment is worse than the most recent thing the user meant to say.
    private func queue(_ text: String, for session: Session) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: ["text": text]) else { return false }
        return (try? data.write(to: NotchPaths.queue(for: session.id), options: .atomic)) != nil
    }
}
