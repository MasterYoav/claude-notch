//
//  NotchWindowController.swift
//  Claude Notch
//
//  Adapted from Sentient OS (AGPL-3.0) — 'Notch Magic/NotchWindowController.swift'. This is the file
//  where all their hard-won bugs live, so the invariants below are copied deliberately and should not
//  be "simplified" without reading their doc first:
//
//    · FIXED CANVAS. The panel is sized once, larger than the biggest notch state, pinned top-flush at
//      the bezel, and NEVER resized during a morph — the shape animates inside it. Resizing per phase
//      makes the notch visibly detach from the bezel mid-animation.
//    · CLICK-THROUGH BY CURSOR POSITION. macOS catches a click on ANY non-transparent pixel (the glow
//      bloom counts) before hitTest runs, and a nil hitTest then SWALLOWS it instead of passing it on.
//      So a static hitTest cannot make the glow click-through: instead a cursor poll clears
//      `ignoresMouseEvents` only while the cursor is over the actual notch SILHOUETTE.
//    · RE-ASSERT collectionBehavior ON EVERY REVEAL — macOS drops `.canJoinAllSpaces` on re-order.
//    · NSEvent MONITORS INSTALL AFTER LAUNCH. Registered during app init they wedge the process's
//      event routing for its entire life; guard on `NSApp?.isRunning`.
//    · THE SCREEN'S TOP EDGE MUST STAY CLICKABLE. A cursor slammed against the top reports exactly the
//      boundary coordinate, and Path.contains / NSRect.contains both EXCLUDE it — hence the clamp
//      2pt into the shape and the +2 overhang on every cursor rect.
//
//  Simplified against theirs: one anchor (the built-in notch), no voice phases, no onboarding gate.
//

import SwiftUI
import AppKit

@MainActor
final class NotchWindowController {
    private let store: SessionStore
    private var panel: NotchPanel?
    private var host: NotchHostingView?
    private var metrics = NotchMetrics(hardwareNotch: nil)
    private var metricsDisplayID: CGDirectDisplayID = 0
    private var observers: [NSObjectProtocol] = []
    private var sizeToken = 0
    private var typingKeyAt = Date.distantPast
    private var mouseTimer: Timer?
    private var mouseTimerInterval: TimeInterval = 0
    private var keyMonitor: Any?
    private var hoverMonitors: [Any] = []
    private var hoverInstallTimer: Timer?
    private var hovering = false
    private var hoverEntryRect: NSRect = .null

    /// Room around the largest state so the morph's overshoot and the glow bloom never clip.
    private static let canvasHSlack: CGFloat = 140
    private static let canvasVSlack: CGFloat = 90
    /// Let the retract animation finish merging into the cutout before the window orders out.
    private static let settleDelay: Double = 0.6

    private static let collectionBehavior: NSWindow.CollectionBehavior =
        [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

    init(store: SessionStore) { self.store = store }

    func start() {
        Task { @MainActor [weak self] in
            self?.build()
            self?.installObservers()
            self?.installKeyMonitor()
            self?.installHoverMonitorsWhenReady()
            self?.observePhase()
            self?.applyPhase()
        }
    }

    // MARK: Build

    private func build() {
        guard panel == nil, let screen = Self.activeScreen() else { return }
        metrics = NotchMetrics(hardwareNotch: screen.notchSize)
        metricsDisplayID = screen.displayID
        refreshHoverEntryRect()
        let frame = windowFrame(for: canvasSize, on: screen)
        let panel = NotchPanel(contentRect: frame,
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.ignoresMouseEvents = false
        panel.animationBehavior = .none
        panel.level = .mainMenu + 3
        panel.collectionBehavior = Self.collectionBehavior
        let host = NotchHostingView(store: store, metrics: metrics)
        host.frame = NSRect(origin: .zero, size: frame.size)
        host.onRightClick = { [weak self] in self?.confirmQuit() }
        panel.contentView = host
        self.panel = panel
        self.host = host
    }

    /// Right-clicking the notch asks whether to quit.
    ///
    /// The panel is `.nonactivatingPanel` and the app is an accessory, so it normally can't come
    /// forward — without activating first, the alert would appear BEHIND whatever the user is
    /// working in and look like a hang. Quitting also releases the approval-gate flock (the kernel
    /// does that for us), so no held tool call can outlive the app.
    func confirmQuitForTest() { confirmQuit() }

    private func confirmQuit() {
        let alert = NSAlert()
        alert.messageText = "Close Claude Notch?"
        alert.informativeText = """
            The notch will stop showing your Claude Code sessions.

            Your hooks stay installed — reopen the app and it picks up where it left off. To remove \
            the hooks entirely, run ClaudeNotch --uninstall-hooks.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Close")     // first button = default = return key
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSApp.terminate(nil)
        }
    }

    /// Esc is LOCAL-ONLY, and must stay that way: a GLOBAL keyDown monitor needs Accessibility and a
    /// keyDown CGEventTap is Input-Monitoring-gated — either would drag a scary permission dialog into
    /// a status overlay. A local monitor sees only events already routed to us, needs nothing, and
    /// fires BEFORE the text field so dismissing the input never beeps.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }   // 53 = Esc
            // Resolve to a Bool inside the isolated block — never hand the (non-Sendable) NSEvent
            // across the isolation boundary.
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                if self.store.phase == .typing { self.store.dismissTyping(); return true }
                if self.store.expanded { self.store.collapse(); return true }
                return false
            }
            return handled ? nil : event                      // swallow it when we acted
        }
    }

    // MARK: Phase → window

    private func observePhase() {
        withObservationTracking {
            _ = store.phase
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyPhase()
                self?.observePhase()     // re-arm
            }
        }
    }

    private func applyPhase() {
        guard let panel else { return }
        sizeToken &+= 1
        let token = sizeToken

        // Hover is idle-only: the instant a real phase opens the notch, the phase owns the shape.
        if store.phase != .hidden, hovering { clearHover() }

        if store.phase != .hidden || hovering {
            startMouseTracking()
        } else {
            stopMouseTracking()
            panel.ignoresMouseEvents = true
        }

        if store.phase != .hidden {
            placeCanvas()
            reveal(makeKey: store.phase == .typing)
        } else if !hovering {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.settleDelay))
                guard let self, self.sizeToken == token, self.store.phase == .hidden,
                      !self.hovering else { return }
                self.panel?.orderOut(nil)          // idle → no window at all
            }
        }
    }

    /// `makeKey` (typing only) lets the field take keystrokes. It's a non-activating panel, so this
    /// never brings the app forward over whatever you're actually using.
    private func reveal(makeKey: Bool = false) {
        guard let panel else { return }
        panel.collectionBehavior = Self.collectionBehavior   // macOS drops this on re-order
        if makeKey {
            panel.makeKeyAndOrderFront(nil)
            typingKeyAt = Date()
        } else {
            panel.orderFrontRegardless()
        }
        NotchSpace.shared?.pin(panel)
    }

    // MARK: Geometry

    private var canvasSize: CGSize {
        let phases: [NotchPhase] = [.working, .blocked, .done, .typing]
        let maxW = phases.map { metrics.size(for: $0).width }.max() ?? 400
        // The drawer is the tallest the notch ever gets — the canvas never resizes per state, so it
        // has to be sized for the maximum or the open picker would clip at the window edge.
        let maxH = max(phases.map { metrics.size(for: $0).height }.max() ?? 100,
                       metrics.size(for: .typing,
                                    pickerHeight: metrics.pickerHeight(for: .sessions)).height,
                       // A blocked notch at its tallest: the full wrapped message plus the buttons.
                       metrics.size(for: .blocked, showingButtons: true,
                                    messageHeight: metrics.maxMessageHeight).height)
        return CGSize(width: maxW + Self.canvasHSlack, height: maxH + Self.canvasVSlack)
    }

    private func windowFrame(for size: CGSize, on screen: NSScreen) -> NSRect {
        NSRect(x: floor(screen.frame.midX - size.width / 2),
               y: screen.frame.maxY - size.height,          // top flush with the screen's edge
               width: size.width, height: size.height)
    }

    private func placeCanvas() {
        guard let panel, let screen = Self.activeScreen() else { return }
        if screen.displayID != metricsDisplayID { applyMetrics(for: screen) }
        let frame = windowFrame(for: canvasSize, on: screen)
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: true, animate: false)
        host?.frame = NSRect(origin: .zero, size: frame.size)
    }

    private func applyMetrics(for screen: NSScreen) {
        metrics = NotchMetrics(hardwareNotch: screen.notchSize)
        metricsDisplayID = screen.displayID
        host?.update(metrics: metrics)
    }

    // MARK: Click-through

    /// Crisp while the cursor is near the notch, lazy when it's across the screen — the far tick is a
    /// single rect test, and the hover monitors bump it back to crisp the instant the cursor
    /// re-approaches, so the lazy tier never delays a STOP click.
    private static let pollNear: TimeInterval = 1.0 / 60.0
    private static let pollFar: TimeInterval = 1.0 / 10.0

    private func startMouseTracking() {
        updateMousePassthrough()
        retuneMouseTimer()
    }

    private func stopMouseTracking() {
        mouseTimer?.invalidate()
        mouseTimer = nil
        mouseTimerInterval = 0
    }

    private func mouseTick() {
        updateMousePassthrough()
        if mouseTimer != nil { retuneMouseTimer() }   // a hover exit may have just stopped the poll
    }

    private func retuneMouseTimer() {
        let interval = cursorNearNotch() ? Self.pollNear : Self.pollFar
        guard mouseTimerInterval != interval else { return }
        mouseTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.mouseTick() }
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)      // keep ticking during tracking loops
        mouseTimer = timer
        mouseTimerInterval = interval
    }

    /// ⚠️ +2 above the screen top: `NSRect.contains` excludes the max edge, and a cursor pinned at the
    /// top of the screen reports EXACTLY that coordinate — without the overhang the notch's top row
    /// goes click-dead.
    private var nearZone: NSRect {
        guard let panel else { return .null }
        var zone = panel.frame
        zone.size.height += 2
        return zone
    }

    private func cursorNearNotch() -> Bool { nearZone.contains(NSEvent.mouseLocation) }

    private func updateMousePassthrough() {
        guard let panel else { return }
        if hovering, store.phase == .hidden, !cursorStillHovering() { endHover(); return }
        let interactive = store.phase != .hidden || hovering
        // The canvas box gates the expensive silhouette test, so a far cursor never pays for a Path.
        let over = cursorNearNotch() && cursorOverSilhouette()
        let receive = interactive && over

        // While the notch is OPEN, hover is just "is the cursor on it". No window choreography
        // here: unlike the idle swell (which has to summon the panel), the window is already up, so
        // the poll alone can own the flag.
        if store.phase != .hidden, store.hovering != over { store.setHovering(over) }
        // Moving off an expanded panel closes it back to compact. The panel is large and the
        // silhouette test carries hysteresis, so leaving it is always deliberate — and this way an
        // open panel can never be left stranded over the user's work.
        // CLAUDE_NOTCH_DEMO pins the panel open so the documentation screenshots don't depend on
        // where the cursor happens to be. Never set in normal use.
        if store.expanded, store.phase != .typing, !over,
           ProcessInfo.processInfo.environment["CLAUDE_NOTCH_DEMO"] == nil {
            store.collapse()
        }

        if panel.ignoresMouseEvents == receive { panel.ignoresMouseEvents = !receive }
    }

    /// Screen coordinates throughout — no view-flip guesswork. Bounding box first, then the exact
    /// path test.
    private func cursorOverSilhouette() -> Bool {
        guard let screen = Self.activeScreen() else { return false }
        let compact = store.phase != .hidden && store.phase != .typing && !store.expanded
        // Idle-hover just swells.
        let idleSwell = hovering && store.phase == .hidden
        // Caption is always visible when Claude is active (mirrors NotchContent): the silhouette
        // must match, or the status row and hover-revealed buttons would sit in a click-dead strip.
        let open = store.expanded || compact
        let picker = store.phase == .typing ? metrics.pickerHeight(for: store.drawer) : 0
        // The full wrapped message grows the notch — the silhouette must grow with it (mirrors
        // NotchContent) or the lower lines and the buttons under them would be click-dead.
        let messageH = store.phase == .blocked && open
            ? metrics.messageHeight(store.blockedMessage) : nil
        let s = idleSwell ? metrics.hoverSize
                          : metrics.size(for: store.phase, expanded: open,
                                         showingButtons: store.showsApprovalButtons,
                                         messageHeight: messageH, pickerHeight: picker)
        let p = NSEvent.mouseLocation                        // origin bottom-left
        let localX = p.x - (screen.frame.midX - s.width / 2)
        let depthFromTop = screen.frame.maxY - p.y           // 0 at the bezel, increasing downward
        // Hysteresis on the way out: revealing the buttons GROWS the notch, so a cursor resting near
        // the old bottom edge would otherwise toggle the row on and off against its own new height.
        let slack: CGFloat = store.hovering ? 4 : 0
        guard localX >= -slack, localX <= s.width + slack,
              depthFromTop >= 0, depthFromTop <= s.height + slack else { return false }
        let radii = idleSwell ? metrics.hoverRadii : metrics.radii(for: store.phase, expanded: open)
        // ⚠️ Clamp 2pt INTO the shape at BOTH ends: `contains` excludes boundary points, so at depth 0
        // (cursor slammed against the bezel) the top edge went click-dead, and at the bottom edge the
        // same exclusion would drop the cursor mid-gesture. The screen edge IS part of the notch —
        // macOS's own menu bar behaves this way. x stays exact so the rounded corners don't
        // over-claim; only the vertical extent is forgiving.
        let y = min(max(depthFromTop, 2), s.height - 2)
        return NotchShape(topCornerRadius: radii.top, bottomCornerRadius: radii.bottom)
            .path(in: CGRect(x: 0, y: 0, width: s.width, height: s.height))
            .contains(CGPoint(x: localX, y: y))
    }

    // MARK: Hover

    /// ⚠️ Install only once the app is running. An NSEvent monitor registered during app init (NSApp
    /// can still be nil mid-NSApplicationMain) wedges event routing for the LIFE of the process —
    /// windows draw, the main thread idles, and no input is ever delivered. A Timer can only fire once
    /// the run loop is pumping, so the retry path is safe by construction.
    private func installHoverMonitorsWhenReady() {
        installHoverMonitors()
        guard hoverMonitors.isEmpty, hoverInstallTimer == nil else { return }
        hoverInstallTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.installHoverMonitors()
                if !self.hoverMonitors.isEmpty {
                    self.hoverInstallTimer?.invalidate()
                    self.hoverInstallTimer = nil
                }
            }
        }
    }

    /// ENTRY detection only, so idle costs one rect test per mouse move — no timers while nothing is
    /// happening. Mouse monitors are not keyboard-class: zero TCC contact, no permission dialog.
    private func installHoverMonitors() {
        guard hoverMonitors.isEmpty, NSApp?.isRunning == true else { return }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.hoverMouseMoved(at: Self.screenLocation(of: event))
        }) { hoverMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.hoverMouseMoved(at: Self.screenLocation(of: event))
            return event
        }) { hoverMonitors.append(local) }
    }

    /// The event's own location — spares a window-server round-trip on every single mouse move.
    private static func screenLocation(of event: NSEvent) -> NSPoint {
        guard let window = event.window else { return event.locationInWindow }
        return window.convertPoint(toScreen: event.locationInWindow)
    }

    private func hoverMouseMoved(at location: NSPoint) {
        if mouseTimerInterval == Self.pollFar, nearZone.contains(location) { retuneMouseTimer() }
        guard !hovering, store.phase == .hidden, hoverEntryRect.contains(location) else { return }
        beginHover()
    }

    /// The hardware cutout in screen coords — the entry zone. `.null` (matches nothing) when there's
    /// no notched display: clamshell mode, or a Mac without a notch.
    private func refreshHoverEntryRect() {
        guard let screen = Self.builtInNotchScreen(), let notch = screen.notchSize else {
            hoverEntryRect = .null
            return
        }
        hoverEntryRect = NSRect(x: screen.frame.midX - notch.width / 2,
                                y: screen.frame.maxY - notch.height,
                                width: notch.width, height: notch.height + 2)   // +2: see nearZone
    }

    /// Exit uses the GROWN box plus a margin while entry uses the tight cutout — that hysteresis is
    /// what stops the swollen lip flickering under a cursor resting on the hardware boundary.
    private func cursorStillHovering() -> Bool {
        guard let screen = Self.activeScreen() else { return false }
        let s = metrics.hoverSize
        let m: CGFloat = 4
        let rect = NSRect(x: screen.frame.midX - s.width / 2 - m,
                          y: screen.frame.maxY - s.height - m,
                          width: s.width + m * 2, height: s.height + m + 2)
        return rect.contains(NSEvent.mouseLocation)
    }

    /// The panel arrives at the EXACT hardware silhouette — black over the black cutout, so you never
    /// see it appear — and then springs to the grown shape. The dismiss retract, played in reverse.
    private func beginHover() {
        guard panel != nil else { return }
        hovering = true
        sizeToken &+= 1                       // cancel a pending orderOut from a just-finished retract
        store.setHovering(true)
        placeCanvas()
        reveal()
        startMouseTracking()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// The wait is LONGER than `settleDelay`: the hover exit is a slower, fully-damped spring whose
    /// tail is still outside the cutout at 0.6s, and ordering out then would visibly snip it.
    private func endHover() {
        guard hovering else { return }
        hovering = false
        store.setHovering(false)
        guard store.phase == .hidden else { return }   // an open notch owns the window now
        stopMouseTracking()
        panel?.ignoresMouseEvents = true
        sizeToken &+= 1
        let token = sizeToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.0))
            guard let self, self.sizeToken == token, self.store.phase == .hidden,
                  !self.hovering else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func clearHover() {
        hovering = false
        store.setHovering(false)
    }

    // MARK: Observers

    private func installObservers() {
        let nc = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        func add(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated(body)
            })
        }
        add(nc, NSApplication.didChangeScreenParametersNotification) { [weak self] in self?.reposition() }
        add(ws, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] in self?.reposition() }
        add(ws, NSWorkspace.didWakeNotification) { [weak self] in self?.reposition() }
        add(ws, NSWorkspace.didActivateApplicationNotification) { [weak self] in
            guard let self, self.store.phase != .hidden else { return }
            self.reveal(makeKey: self.store.phase == .typing)
        }

        // Click-away closes the input field.
        // ⚠️ A REAL click-away can land inside the 0.4s focus-setup grace. Swallowing it outright
        // BRICKS the field: a non-activating panel never re-keys itself, and a non-key window can
        // never fire another resign, so no later click could ever dismiss it. So a resign inside the
        // grace schedules ONE re-check just past it — still typing and STILL not key means it was a
        // real click-away (the genuine setup transient re-keys itself before the re-check lands).
        if let panel {
            observers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification,
                                            object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.store.phase == .typing else { return }
                    if Date().timeIntervalSince(self.typingKeyAt) > 0.4 {
                        self.store.dismissTyping()
                    } else {
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(for: .seconds(0.5))
                            guard let self, self.store.phase == .typing,
                                  self.panel?.isKeyWindow == false,
                                  Date().timeIntervalSince(self.typingKeyAt) > 0.4 else { return }
                            self.store.dismissTyping()
                        }
                    }
                }
            })
        }
    }

    private func reposition() {
        guard panel != nil else { return }
        if hovering { endHover() }                  // the display changed under the cursor
        refreshHoverEntryRect()
        guard let screen = Self.activeScreen() else { panel?.orderOut(nil); return }
        applyMetrics(for: screen)
        placeCanvas()
        if store.phase != .hidden { reveal(makeKey: store.phase == .typing) }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        hoverMonitors.forEach { NSEvent.removeMonitor($0) }
    }

    // MARK: Screens

    static func menuBarScreen() -> NSScreen? {
        let id = CGMainDisplayID()
        return NSScreen.screens.first { $0.displayID == id } ?? NSScreen.screens.first
    }

    /// The only screen a physical notch can be on. nil in clamshell mode or on a notch-less Mac.
    static func builtInNotchScreen() -> NSScreen? {
        NSScreen.screens.first { $0.notchSize != nil }
    }

    /// The notch always lives on the physical bezel when there is one — so it stays a real notch even
    /// when an external display is primary. Falls back to the menu-bar screen (a fallback pill).
    static func activeScreen() -> NSScreen? { builtInNotchScreen() ?? menuBarScreen() }
}

// MARK: - Panel + host

/// canBecomeKey so the input field can take keystrokes; non-activating, so making it key never
/// brings the app forward over what you're using.
final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    /// Don't let macOS push us below the menu bar — the notch sits flush at the very top edge.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class NotchHostingView: NSHostingView<NotchView> {
    private let store: SessionStore
    private var metrics: NotchMetrics
    /// Right-click → quit. SwiftUI gestures don't see the right button, so it's caught here.
    var onRightClick: (() -> Void)?

    init(store: SessionStore, metrics: NotchMetrics) {
        self.store = store
        self.metrics = metrics
        super.init(rootView: NotchView(store: store, metrics: metrics))
    }

    /// The app has no Dock icon and no menu bar, so this is the ONLY way to quit it short of
    /// killing the process — worth keeping wired up.
    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("not implemented") }
    @MainActor required init(rootView: NotchView) { fatalError("use init(store:metrics:)") }

    func update(metrics: NotchMetrics) {
        self.metrics = metrics
        rootView = NotchView(store: store, metrics: metrics)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // STOP fires on first click

    /// The window only RECEIVES a click while the cursor is over the silhouette (the controller gates
    /// that), so anything arriving here is a real notch click — resolve the button, else absorb.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) ?? self }
}

// MARK: - Screen helpers

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// The physical notch's size, or nil if this display has none.
    var notchSize: CGSize? {
        guard let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea else { return nil }
        let width = frame.width - (left.width + right.width)
        guard width > 0 else { return nil }
        return CGSize(width: width, height: left.height)
    }
}
