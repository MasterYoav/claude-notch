//
//  NotchView.swift
//  Claude Notch
//
//  The notch's content. Adapted from Sentient OS (AGPL-3.0) — 'Notch Magic/NotchView.swift'; the
//  morph spring, the depth bed, the three-layer skirt glow, the retract-into-the-cutout dismiss and
//  the asymmetric hover springs are all theirs, and every one of them is load-bearing (their doc
//  lists the bug each was born from). What changed is what the notch SAYS: Claude's two states
//  instead of Sentient's voice pipeline.
//
//  Two states, per the brief:
//    working/blocked/done — the Claude mark (left) · STOP (right) · the live status line
//    idle, opened         — the Claude mark (left) · SEND (right) · a text field (⏎ sends)
//
//  Everything animates off one spring on `phase`, so nothing ever hard-cuts.
//

import SwiftUI
import AppKit

// MARK: - Sizing

struct NotchMetrics: Equatable {
    var hardwareNotch: CGSize?              // nil = this display has no physical notch

    var hasPhysicalNotch: Bool { hardwareNotch != nil }
    var baseWidth: CGFloat { max(hardwareNotch?.width ?? 0, 200) }
    var baseHeight: CGFloat { max(hardwareNotch?.height ?? 0, 32) }

    var topRowHeight: CGFloat { baseHeight }   // the camera band — mark/control sit at its level
    var captionHeight: CGFloat { 20 }
    var centerGap: CGFloat { 64 }              // keep the mark and the control clear of the camera
    var hPad: CGFloat { 18 }
    var controlSlot: CGFloat { 17 }            // the square BOTH flanks fill, so they twin exactly
    var bottomPad: CGFloat { 5 }
    var fieldRowHeight: CGFloat { 30 }
    var buttonRowHeight: CGFloat { 30 }        // the Approve / Deny row, revealed on hover
    /// Tall enough for the taller of the two drawers: model + reasoning + mode (three rows), or six
    /// session rows. One number keeps the canvas maths simple and the two drawers the same size.
    var pickerHeight: CGFloat { 132 }

    var expandedWidth: CGFloat { max(baseWidth + 190, 400) }
    var typingWidth: CGFloat { max(baseWidth + 260, 500) }

    /// The grown silhouette while the cursor rests on the idle notch. Reads mostly sideways — extra
    /// depth looks like the notch drooping, not like a button.
    var hoverSize: CGSize {
        let base = hardwareNotch ?? CGSize(width: baseWidth, height: baseHeight)
        return CGSize(width: base.width + 22, height: base.height + 3)
    }

    var hoverRadii: (top: CGFloat, bottom: CGFloat) {
        let r = hoverSize.height / 3
        return (top: max(r - 4, 0), bottom: r)
    }

    /// The resting shape while Claude works: the hardware cutout itself, plus a hair of cover.
    /// `auxiliaryTopLeftArea` reports a touch shallower than the real black cutout, so without the
    /// cover the hardware lip peeks out below the shell.
    var compactSize: CGSize {
        let base = hardwareNotch ?? CGSize(width: baseWidth, height: baseHeight)
        return CGSize(width: base.width, height: base.height + notchBottomCover)
    }
    var notchBottomCover: CGFloat { 2 }

    /// `showingButtons` grows the notch DOWN to make room for the approval row — the caption stays
    /// exactly where it was so the message doesn't jump when the buttons appear under it.
    func size(for phase: NotchPhase, expanded: Bool = true, showingButtons: Bool = false,
              showingPicker: Bool = false) -> CGSize {
        switch phase {
        case .hidden:
            // Retract target: the EXACT hardware cutout, so the black shell merges into the real
            // notch and then orders out invisibly. A physical "suck back in", never a fade.
            return hardwareNotch ?? CGSize(width: baseWidth, height: baseHeight)
        case .working, .blocked, .done:
            // Compact: sized to the real cutout, so the shell is invisible against it and all you
            // see is the coloured light around the notch.
            guard expanded else { return compactSize }
            let buttons = showingButtons ? buttonRowHeight : 0
            return CGSize(width: expandedWidth, height: baseHeight + captionHeight + buttons + bottomPad)
        case .typing:
            let picker = showingPicker ? pickerHeight : 0
            return CGSize(width: typingWidth,
                          height: baseHeight + fieldRowHeight + picker + bottomPad + 4)
        }
    }

    func radii(for phase: NotchPhase, expanded: Bool = true) -> (top: CGFloat, bottom: CGFloat) {
        // The genuine notch radius — used for the collapse target AND for compact, so the resting
        // shell traces the physical cutout exactly instead of sitting proud of it.
        let real = baseHeight / 3
        let genuine = (top: max(real - 4, 0), bottom: real)
        if phase == .hidden { return genuine }
        if phase != .typing, !expanded { return genuine }        // compact traces the cutout too
        let h = size(for: phase, expanded: expanded).height
        return (top: 8, bottom: min(max(h * 0.24, 8), 18))
    }

    static let preview = NotchMetrics(hardwareNotch: CGSize(width: 200, height: 37))
}

// MARK: - Binder

struct NotchView: View {
    let store: SessionStore
    let metrics: NotchMetrics

    var body: some View {
        NotchContent(phase: store.phase,
                     status: store.status,
                     hovering: store.hovering,
                     ask: store.pendingAsk,
                     // Only when there's something to disambiguate — with one session the project
                     // name is noise, and the notch has very little room to spend on noise.
                     project: store.liveCount > 1 ? store.active?.project : nil,
                     expanded: store.expanded,
                     model: store.currentModel,
                     effort: store.currentEffort,
                     mode: store.active?.permissionMode ?? "default",
                     onPickModel: store.canSteer ? { store.setModel($0) } : nil,
                     onPickEffort: store.canSteer ? { store.setEffort($0) } : nil,
                     onPickMode: store.canSteer ? { store.setMode($0) } : nil,
                     drawer: store.drawer,
                     modeEnabled: store.canCycleMode,
                     sessions: store.recentSessions,
                     sessionID: store.active?.id,
                     projectName: store.active?.project,
                     onToggleDrawer: { store.toggleDrawer($0) },
                     onResume: { store.resume($0) },
                     metrics: metrics,
                     onStop: { store.stop() },
                     onSubmit: { store.submit($0) },
                     onReveal: { store.revealSession() },
                     onNotchClick: { store.notchClicked() },
                     onAnswer: { ask, approved in store.answer(ask, approved: approved) })
    }
}

// MARK: - The visual

struct NotchContent: View {
    let phase: NotchPhase
    let status: Status
    var hovering: Bool = false
    /// A tool call held at the gate. Its presence is what offers the buttons; hovering reveals them.
    var ask: Ask? = nil
    /// Set only when more than one session is live — names which one STOP and SEND would hit.
    var project: String? = nil
    /// The full panel is open. False = compact: the cutout-sized shell and its glow, nothing else.
    var expanded: Bool = true
    /// Live values for the selectors, and nil handlers when there's no terminal to steer.
    var model: String = "opus"
    var effort: String = "high"
    var mode: String = "default"
    var onPickModel: ((String) -> Void)? = nil
    var onPickEffort: ((String) -> Void)? = nil
    var onPickMode: ((String) -> Void)? = nil
    var drawer: SessionStore.Drawer = .none
    var modeEnabled: Bool = true
    var sessions: [SessionEntry] = []
    var sessionID: String? = nil
    var projectName: String? = nil
    var onToggleDrawer: (SessionStore.Drawer) -> Void = { _ in }
    var onResume: (SessionEntry) -> Void = { _ in }
    let metrics: NotchMetrics
    var onStop: () -> Void = {}
    var onSubmit: (String) -> Void = { _ in }
    var onReveal: () -> Void = {}
    var onNotchClick: () -> Void = {}
    var onAnswer: (Ask, Bool) -> Void = { _, _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        // Compact is the resting state while Claude works — the shell sits exactly on the physical
        // cutout, so only the coloured light reads. Hovering it swells slightly (the same "press
        // me" affordance the idle notch uses); pressing opens the panel.
        let compact = phase != .hidden && phase != .typing && !expanded
        let swell = hovering && (phase == .hidden || compact)
        let showButtons = ask != nil && expanded && phase == .blocked
        let showPicker = drawer != .none && phase == .typing
        let size  = swell ? metrics.hoverSize
                          : metrics.size(for: phase, expanded: expanded,
                                         showingButtons: showButtons, showingPicker: showPicker)
        let radii = swell ? metrics.hoverRadii
                          : metrics.radii(for: phase, expanded: expanded)
        let visible = phase != .hidden

        ZStack(alignment: .top) {
            // The depth bed: an identical silhouette casting a shadow, at the very BOTTOM of the
            // stack so it sits BEHIND the glow — the colour then reads against darkness instead of
            // the user's wallpaper. Its own fill never shows; only the shadow escapes.
            NotchShape(topCornerRadius: radii.top, bottomCornerRadius: radii.bottom)
                .fill(.black)
                .shadow(color: .black.opacity(0.55), radius: 9, y: 3)
                .opacity(visible || swell ? 1 : 0)
                .allowsHitTesting(false)

            // Three layers make the light read as thick and lit rather than as an outline: a wide
            // diffuse cloud, a denser halo hugging the edge, and (over the fill) a crisp rim that
            // gives the shape a defined lip. The widest one carries most of the "milky" character.
            glow(radii, lineWidth: 20, blur: 24, strength: 0.80)   // wide soft cloud, behind the fill
            glow(radii, lineWidth: 8,  blur: 8,  strength: 0.95)   // denser halo hugging the edge

            NotchShape(topCornerRadius: radii.top, bottomCornerRadius: radii.bottom)
                .fill(.black)
                // ⚠️ A click pinned against the screen's top edge lands ON the path boundary, which
                // SwiftUI's hit-testing excludes — so the notch's top row goes click-dead without
                // this generous contentShape. The window gate keeps it from over-claiming.
                .contentShape(Rectangle().inset(by: -4))
                .onTapGesture(perform: onNotchClick)
                // Pressable whenever the notch is resting — that press is what opens the panel.
                .allowsHitTesting(phase == .hidden || compact)

            glow(radii, lineWidth: 3, blur: 0.6, strength: 1.0)    // crisp bright rim, over the fill

            content(size: size)
                .opacity(visible && !compact ? 1 : 0)
                .clipShape(NotchShape(topCornerRadius: radii.top, bottomCornerRadius: radii.bottom))
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11yLabel)
        .scaleEffect(visible || swell ? 1 : 0.94, anchor: .top)
        .opacity(shellOpacity)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(morph, value: phase)
        .animation(morph, value: expanded)
        .animation(morph, value: drawer)
        .animation(hoverMorph, value: hovering)
        .onChange(of: phase) { _, next in
            if next == .typing {
                draft = ""
                DispatchQueue.main.async { fieldFocused = true }   // focus once the panel is key
            } else {
                fieldFocused = false
            }
        }
    }

    /// Fast out of the gate, then a gentle overshoot and settle — the Dynamic Island "alive" curve.
    private var morph: Animation {
        reduceMotion ? .easeInOut(duration: 0.24) : .spring(response: 0.52, dampingFraction: 0.72)
    }

    /// The hover swell. Entry bounces once; the EXIT is slower and fully damped, because a shrink's
    /// overshoot lands inside the black cutout where you can't see it — a bouncy exit therefore reads
    /// as a hard cut, and the slower damped glide is what actually FEELS symmetric.
    private var hoverMorph: Animation {
        if reduceMotion { return .easeOut(duration: 0.18) }
        return hovering ? .spring(response: 0.38, dampingFraction: 0.6)
                        : .spring(response: 0.52, dampingFraction: 0.95)
    }

    // MARK: Content

    private func content(size: CGSize) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ClaudeMark(size: metrics.controlSlot, phase: phase, onTap: onReveal)
                // The selectors ride the camera band either side of the notch's centre: model to
                // the left of the camera, the session picker to its right. Only in the input state —
                // while Claude is mid-run, changing them would be a lever you can't see the effect
                // of, and the row belongs to the status line.
                if phase == .typing {
                    SelectorToggle(label: modelLabel, open: drawer == .model,
                                   enabled: onPickModel != nil,
                                   action: { onToggleDrawer(.model) })
                    .padding(.leading, 8)
                }
                Spacer(minLength: phase == .typing ? 8 : metrics.centerGap)
                if phase == .typing {
                    // Named after the session it's connected to — "Session" only when there isn't one.
                    SelectorToggle(label: projectName ?? "Session", open: drawer == .sessions,
                                   enabled: true, action: { onToggleDrawer(.sessions) })
                        .padding(.trailing, 8)
                }
                rightControl
                    .frame(width: metrics.controlSlot, height: metrics.controlSlot)
                    .id(phase == .typing ? 1 : 0)          // send ⇄ stop cross-fades
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
            .frame(height: metrics.topRowHeight)

            if phase == .typing {
                typingField.frame(height: metrics.fieldRowHeight).transition(.opacity)
                switch drawer {
                case .model:
                    ModelPickerPanel(model: model, effort: effort, mode: mode,
                                     enabled: onPickModel != nil, modeEnabled: modeEnabled,
                                     onPickModel: { onPickModel?($0) },
                                     onPickEffort: { onPickEffort?($0) },
                                     onPickMode: { onPickMode?($0) })
                        .frame(height: metrics.pickerHeight, alignment: .top)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                case .sessions:
                    SessionPickerPanel(sessions: sessions, currentID: sessionID, onResume: onResume)
                        .frame(height: metrics.pickerHeight, alignment: .top)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                case .none:
                    EmptyView()
                }
            } else if phase != .hidden {
                caption
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: metrics.captionHeight)
                    .transition(.opacity)
                if let ask, hovering, phase == .blocked {
                    approvalButtons(ask)
                        .frame(height: metrics.buttonRowHeight)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, metrics.hPad)
        .padding(.bottom, metrics.bottomPad)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    @ViewBuilder private var rightControl: some View {
        switch phase {
        case .typing:
            Button(action: { submit() }) {
                Image(systemName: "return")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(draft.isEmpty ? 0.3 : 0.75))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(draft.isEmpty)
            .help("Send")
        case .working, .blocked:
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(.white.opacity(0.16)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Stop Claude")
        case .done:
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Glow.done[1])
                .allowsHitTesting(false)
        case .hidden:
            Color.clear.frame(width: 1, height: 18)
        }
    }

    private func submit() {
        let text = draft
        draft = ""
        onSubmit(text)
    }

    private var typingField: some View {
        ZStack(alignment: .leading) {
            if draft.isEmpty {
                Text("What can I take over for you?")
                    .font(.system(size: 13, design: .serif)).italic()
                    .foregroundStyle(.white.opacity(0.4))
                    .allowsHitTesting(false)
            }
            TextField("", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .tint(Glow.claude)
                .focused($fieldFocused)
                .onSubmit { submit() }
        }
    }

    /// The status row: a coloured verb + the mono detail it applies to — "Reading  Session.swift".
    /// `.contentTransition(.interpolate)` morphs only the glyphs that CHANGED, so a shared prefix
    /// between two consecutive tool calls stays put instead of the whole line flickering.
    private var caption: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !status.verb.isEmpty {
                Text(status.verb)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(verbGradient)
                    .fixedSize()
                    .contentTransition(.interpolate)
            }
            if !status.detail.isEmpty {
                Text(status.detail)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1).truncationMode(.middle)
                    .contentTransition(.interpolate)
            }
            if let project {
                Spacer(minLength: 8)
                // Pinned right, dimmer than the status, and it holds its width against a long
                // detail line — knowing WHICH session you're about to stop matters more than
                // seeing the last few characters of a file path.
                Text(project)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.38))
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.3), value: status)
        .allowsHitTesting(false)
    }

    /// Answer the held tool call without leaving what you're doing. Deny is the wider, plainer
    /// button and sits FIRST: approving is the consequential half, so it shouldn't be the thing your
    /// cursor lands on by reflex on its way down from the caption.
    private func approvalButtons(_ ask: Ask) -> some View {
        HStack(spacing: 8) {
            Button(action: { onAnswer(ask, false) }) {
                Text("Deny")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    .background(Capsule().fill(.white.opacity(0.12)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Deny this \(ask.tool) call")

            Button(action: { onAnswer(ask, true) }) {
                Text("Approve")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.85))
                    .padding(.horizontal, 14).padding(.vertical, 5)
                    .background(Capsule().fill(Glow.claude))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .help("Allow this \(ask.tool) call once")

            Spacer(minLength: 0)

            Text(ask.tool)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.35))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The pill carries both values — the picker merged them, so the label has to say both or the
    /// reasoning level becomes invisible until you open the drawer.
    private var modelLabel: String {
        let name = Picker.models.first { $0.value == model }?.label ?? model
        return "\(name) · \(effort)"
    }

    private var verbGradient: LinearGradient {
        LinearGradient(colors: Array(Glow.stops(for: phase).prefix(3)),
                       startPoint: .leading, endPoint: .trailing)
    }

    // MARK: Edge glow

    private func glow(_ radii: (top: CGFloat, bottom: CGFloat),
                      lineWidth: CGFloat, blur: CGFloat, strength: Double) -> some View {
        glowLayer(radii, lineWidth: lineWidth, blur: blur)
            .opacity(glowStrength * strength)
            .allowsHitTesting(false)
    }

    /// The rotating band, MASKED by the notch SKIRT's stroke — sides and rounded bottom, never the
    /// flat top edge, so the glow warps into the concave corners without lighting the bezel line.
    ///
    /// ⚠️ Two invariants from Sentient's doc, both bug-born:
    ///   · the mask shape lives HERE in the body, not inside the TimelineView — otherwise it snaps to
    ///     its final geometry during a morph and the glow pops in as a separate object;
    ///   · the gradient must extend past stroke+blur on EVERY edge (grow the layer, inset the mask),
    ///     or the bottom edge — which sits right at the frame edge — renders thinner than the sides.
    private func glowLayer(_ radii: (top: CGFloat, bottom: CGFloat),
                           lineWidth: CGFloat, blur: CGFloat) -> some View {
        let m = lineWidth / 2 + blur + 6
        return SmokeGlow(stops: Glow.stops(for: phase), reduceMotion: reduceMotion)
        .mask(
            NotchSkirtShape(topCornerRadius: radii.top, bottomCornerRadius: radii.bottom)
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .padding(m)
        )
        .blur(radius: blur)
        .padding(-m)
    }

    /// Hover deliberately has NO glow — the drop shadow alone says "solid, pressable". Colour is
    /// reserved for Claude actually doing something.
    private var glowStrength: Double {
        switch phase {
        case .hidden: return 0
        case .done:   return 0.9
        default:      return 1.0
        }
    }

    /// On a real notch the shell stays OPAQUE through the dismiss so it merges into the physical
    /// cutout; only the content fades. With no notch there's nothing to merge into, so it fades.
    private var shellOpacity: Double {
        if phase != .hidden { return 1 }
        return metrics.hasPhysicalNotch ? 1 : 0
    }

    private var a11yLabel: String {
        switch phase {
        case .hidden:  return hovering ? "Claude Notch — click to send a message" : ""
        case .typing:  return "Message Claude"
        case .working: return "Claude is working. \(status.verb) \(status.detail)"
        case .blocked: return "Claude needs you. \(status.detail)"
        case .done:    return "Claude finished"
        }
    }
}

// MARK: - Previews

private struct Stage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack(alignment: .top) {
            LinearGradient(colors: [Color(white: 0.18), .black], startPoint: .top, endPoint: .bottom)
            content
        }
        .frame(width: 560, height: 230)
    }
}

#Preview("hover") {
    Stage { NotchContent(phase: .hidden, status: Status(), hovering: true, metrics: .preview) }
}
#Preview("working") {
    Stage { NotchContent(phase: .working, status: Status(verb: "Reading", detail: "Notch Magic/NotchView.swift"), metrics: .preview) }
}
#Preview("blocked") {
    Stage { NotchContent(phase: .blocked, status: Status(verb: "Waiting", detail: "permission to run rm -rf build/"), metrics: .preview) }
}
#Preview("done") {
    Stage { NotchContent(phase: .done, status: Status(verb: "Done", detail: ""), metrics: .preview) }
}
#Preview("typing") {
    Stage { NotchContent(phase: .typing, status: Status(), metrics: .preview) }
}
