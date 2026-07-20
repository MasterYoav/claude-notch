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
    /// A transient one-liner that overrides the caption (e.g. "no terminal to send to").
    private(set) var notice: String?
    /// The cursor is over the idle notch — the shell swells (see NotchView).
    private(set) var hovering = false

    var status: Status { notice.map { Status(verb: "", detail: $0) } ?? active?.status ?? Status() }

    /// The tool call currently held at the gate — this is what puts Approve/Deny on the notch.
    /// Suppressed while a notice is up so a flash can't sit on top of the buttons.
    var pendingAsk: Ask? { notice == nil ? active?.liveAsk : nil }

    /// Whether the notch is currently grown to fit the approval row. The window controller needs
    /// this too — its cursor hit-test runs against the live silhouette, so it has to agree with
    /// what's actually drawn or the buttons would sit in a click-dead strip.
    var showsApprovalButtons: Bool { pendingAsk != nil && hovering && phase == .blocked }

    /// Bumped on every phase change; a delayed transition only fires if it still holds the latest
    /// token, so a slow "retract after done" can never clobber a newer run that started meanwhile.
    private var phaseToken = 0
    /// The session the notch has committed to. Held until it stops being busy — see `reload`.
    private var stickyID: String?
    private var watcher: DispatchSourceFileSystemObject?
    private var dirFD: CInt = -1

    // MARK: Lifecycle

    func start() {
        NotchPaths.ensureStateDir()
        reload()
        watch()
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

        // A session whose process died leaves its file behind (SessionEnd never ran — a crash, a
        // `kill -9`). Drop those, or a dead run would glow forever.
        let live = sessions.filter { $0.pid <= 1 || kill($0.pid, 0) == 0 || errno == EPERM }
        for stale in sessions where !live.contains(stale) {
            try? FileManager.default.removeItem(at: NotchPaths.file(for: stale.id))
        }

        liveCount = live.count

        let next = Self.pick(live, sticky: stickyID)
        stickyID = next?.phase.isBusy == true ? next?.id : nil

        active = next
        guard phase != .typing else { return }   // don't yank the field out from under the user
        apply(next?.phase ?? .hidden)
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

    // MARK: Phase transitions

    private func apply(_ next: NotchPhase) {
        guard next != phase else { return }
        setPhase(next)
        // `done` is a flourish, not a resting state: hold the green tick, then retract.
        if next == .done { hide(after: 2.0) }
    }

    private func setPhase(_ next: NotchPhase) {
        phase = next
        phaseToken &+= 1
        if next != .hidden { notice = nil }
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
    func answer(_ ask: Ask, approved: Bool) {
        guard let active else { return }
        guard let data = try? JSONEncoder().encode(Reply(id: ask.id, approved: approved)) else { return }
        try? data.write(to: NotchPaths.reply(for: active.id), options: .atomic)
        flash(approved ? "approved" : "denied")
    }

    /// Clicking the idle notch opens the input field. While a run is in flight the notch is already
    /// showing it — a click there does nothing (STOP and the mark are the controls).
    func notchClicked() {
        guard phase == .hidden else { return }
        setPhase(.typing)
    }

    func dismissTyping() {
        guard phase == .typing else { return }
        setPhase(.hidden)
        reload()   // a run may have started while the field was open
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

        setPhase(.hidden)

        // No terminal to type into (the Claude desktop app) — but if Claude is still working there
        // IS one moment it will accept new input: its own Stop hook. Queue it for that handover.
        // Once the session has gone quiet that moment has passed, and saying so beats pretending.
        guard active.hasTTY else {
            if active.phase.isBusy, queue(line, for: active) {
                flash("queued — Claude will pick it up when it finishes")
            } else {
                flash("that session has no terminal — open it to reply")
            }
            return
        }

        switch TerminalBridge.send(line, to: active) {
        case .sent:
            // Don't fake a working phase — the session's own UserPromptSubmit hook will raise the
            // notch a beat later, and that's the honest signal that Claude actually received it.
            break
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
