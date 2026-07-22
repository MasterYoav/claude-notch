//
//  Selectors.swift
//  Claude Notch
//
//  Model · effort · permission-mode pickers for the open notch. Each one drives the LIVE session by
//  typing into its terminal — the same tty path `send` uses.
//
//  What each control actually does was established against a real Claude Code session in iTerm2 on
//  2026-07-20, not from the docs:
//
//    model   → `/model <name>`      · confirmed: "Set model to Sonnet 5 and saved as your default"
//    effort  → `/effort <level>`    · confirmed: "Set effort level to high"
//    mode    → Shift-Tab (ESC [ Z)  · `/permission-mode` DOES NOT EXIST ("Unknown command"), so the
//                                     only handle is the TUI's cycle. Confirmed order:
//                                     manual → acceptEdits → plan → auto → manual.
//
//  Consequences worth knowing before touching this:
//    · Mode needs a keystroke with NO trailing newline. iTerm2 can do that (`write text … newline
//      NO`); Terminal.app's `do script` always appends Return, so mode is iTerm2-only.
//    · Mode is a CYCLE, not a set — reaching a target means pressing (target − current) mod 4 times,
//      which relies on `session.permissionMode` being current. The hooks refresh it on every tool
//      call, so it's accurate right up until the user changes mode by hand mid-turn.
//    · Model and effort also persist as the user's default for new sessions. That's Claude Code's
//      behaviour, not ours, and the menus say so.
//

import SwiftUI
import AppKit

enum Picker {
    struct Option: Identifiable, Equatable {
        var id: String { value }
        let value: String       // what Claude Code is told
        let label: String       // what the notch shows
    }

    static let models = [
        Option(value: "opus", label: "Opus"),
        Option(value: "sonnet", label: "Sonnet"),
        Option(value: "haiku", label: "Haiku"),
    ]

    /// IN ASCENDING ORDER — the reasoning slider indexes straight into this, so the order is the
    /// scale. `max` and `ultracode` are deliberately absent: Claude Code documents both as
    /// session-only, and a slider that silently means something different at its top end is worse
    /// than a shorter slider.
    static let efforts = [
        Option(value: "low", label: "low"),
        Option(value: "medium", label: "medium"),
        Option(value: "high", label: "high"),
        Option(value: "xhigh", label: "xhigh"),
    ]

    static func effortIndex(_ value: String) -> Int {
        efforts.firstIndex { $0.value == value } ?? 2      // default to "high"
    }

    /// IN CYCLE ORDER — the index is what the Shift-Tab arithmetic counts with, so this array's
    /// order is load-bearing, not cosmetic. Values are Claude Code's `permission_mode` strings;
    /// labels match what its status line calls them.
    static let modes = [
        Option(value: "default", label: "manual"),
        Option(value: "acceptEdits", label: "accept edits"),
        Option(value: "plan", label: "plan"),
        Option(value: "auto", label: "auto"),
    ]

    /// Presses of Shift-Tab to get from `current` to `target`. Unknown current → nil, because
    /// guessing would cycle the user into a mode they didn't pick (and `auto` is not a mode to land
    /// in by accident).
    static func cycleSteps(from current: String, to target: String) -> Int? {
        guard let from = modes.firstIndex(where: { $0.value == current }),
              let to = modes.firstIndex(where: { $0.value == target }) else { return nil }
        return (to - from + modes.count) % modes.count
    }
}

/// The model picker's drop-down: the models, and the reasoning scale beneath them — one control,
/// because effort only means anything relative to the model you picked.
///
/// Drawn INLINE (the notch grows to fit) rather than in a real popover. A popover anchored to a
/// borderless non-activating panel is exactly the fiddly case, and growing the shell is both
/// reliable and how the rest of the notch already behaves.
struct ModelPickerPanel: View {
    let model: String
    let effort: String
    let mode: String
    let enabled: Bool
    /// Permission mode rides the Shift-Tab cycle, which Terminal.app can't deliver — so it can be
    /// unavailable while model and reasoning still work.
    let modeEnabled: Bool
    let onPickModel: (String) -> Void
    let onPickEffort: (String) -> Void
    let onPickMode: (String) -> Void

    /// Local, so dragging the slider is smooth — the session is only told on release. Sending a
    /// `/effort` command per intermediate value would spray four commands across one drag.
    @State private var draft: Double = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Model (left) and permission mode (right) share one row; the reasoning slider spans the
            // full width beneath them.
            HStack(alignment: .top, spacing: 12) {
                HStack(spacing: 6) {
                    ForEach(Picker.models) { option in
                        Button { onPickModel(option.value) } label: {
                            Text(option.label)
                                .font(.system(size: 11, weight: option.value == model ? .semibold : .regular))
                                .foregroundStyle(option.value == model ? .black.opacity(0.85) : .white.opacity(0.7))
                                .padding(.horizontal, 11).padding(.vertical, 4)
                                .background(Capsule().fill(option.value == model
                                                           ? AnyShapeStyle(Glow.claude)
                                                           : AnyShapeStyle(.white.opacity(0.10))))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    ForEach(Picker.modes) { option in
                        Button { onPickMode(option.value) } label: {
                            Text(option.label)
                                .font(.system(size: 10, weight: option.value == mode ? .semibold : .regular))
                                .foregroundStyle(option.value == mode ? .white.opacity(0.95) : .white.opacity(0.55))
                                .padding(.horizontal, 9).padding(.vertical, 3)
                                .background(Capsule().fill(.white.opacity(option.value == mode ? 0.22 : 0.08)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .disabled(!modeEnabled)
                .opacity(modeEnabled ? 1 : 0.35)
                .help(modeEnabled ? "Permission mode"
                                  : "Permission mode needs tmux or iTerm2 — Terminal.app can't send a bare keystroke")
            }

            HStack(spacing: 8) {
                Text("Reasoning")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
                    .fixedSize()
                Slider(value: $draft,
                       in: 0...Double(Picker.efforts.count - 1),
                       step: 1,
                       onEditingChanged: { editing in
                           // Fire on RELEASE only.
                           guard !editing else { return }
                           onPickEffort(Picker.efforts[Int(draft.rounded())].value)
                       })
                    .controlSize(.mini)
                    .tint(Glow.claude)
                Text(Picker.efforts[Int(draft.rounded())].label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 42, alignment: .leading)
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .onAppear { draft = Double(Picker.effortIndex(effort)) }
        .onChange(of: effort) { _, new in draft = Double(Picker.effortIndex(new)) }
    }
}

/// The settings drawer. First (and so far only) control: which terminal `resume` launches into.
/// Only terminals actually INSTALLED are offered — a pill for an app you don't have is a dead end.
struct SettingsPanel: View {
    let terminal: String?               // nil = whatever macOS defaults to
    let onPickTerminal: (String?) -> Void
    var soundAlerts: Bool = false
    var onToggleSound: (Bool) -> Void = { _ in }

    /// Resolved once on appear — `urlForApplication` hits Launch Services, too much to redo on every
    /// re-render (a pick tap re-renders this whole panel).
    @State private var installed: [(id: String, name: String)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Terminal")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.45))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    pill("Default", selected: terminal == nil) { onPickTerminal(nil) }
                    ForEach(installed, id: \.id) { app in
                        pill(app.name, selected: terminal == app.id) { onPickTerminal(app.id) }
                    }
                }
            }

            Toggle(isOn: Binding(get: { soundAlerts }, set: onToggleSound)) {
                Text("Sound alerts")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.8))
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Glow.claude)
            .help("Play a sound when a session needs you or finishes")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            installed = TerminalApp.known.filter {
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) != nil
            }
        }
    }

    private func pill(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? .black.opacity(0.85) : .white.opacity(0.7))
                .padding(.horizontal, 11).padding(.vertical, 4)
                .background(Capsule().fill(selected ? AnyShapeStyle(Glow.claude)
                                                    : AnyShapeStyle(.white.opacity(0.10))))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// A pill that toggles something open rather than opening a menu — used for the model, whose
/// drop-down is `ModelPickerPanel` and has to be drawn inline.
struct SelectorToggle: View {
    let label: String
    let open: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .rotationEffect(.degrees(open ? 180 : 0))
                    .opacity(0.5)
            }
            .foregroundStyle(.white.opacity(enabled ? 0.8 : 0.3))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(.white.opacity(open ? 0.16 : 0.10)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(enabled ? "Model and reasoning"
                      : "Needs a terminal session — the desktop app can't be typed into")
    }
}

/// One compact pill that opens a menu. Sized to disappear into the notch's top row rather than
/// announce itself — these sit either side of the camera and must not out-shout the status line.
struct SelectorPill: View {
    let title: String
    let options: [Picker.Option]
    let current: String
    /// nil disables the control — no terminal to type into, so the menu would be a lie.
    let onPick: ((String) -> Void)?

    private var label: String {
        options.first { $0.value == current }?.label ?? current
    }

    var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    onPick?(option.value)
                } label: {
                    // A tick beats a highlight here: the menu is tiny and the current value needs to
                    // be readable at a glance without colour.
                    Text(option.value == current ? "✓ \(option.label)" : "   \(option.label)")
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .opacity(0.5)
            }
            .foregroundStyle(.white.opacity(onPick == nil ? 0.3 : 0.8))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(.white.opacity(0.10)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
            .contentShape(Capsule())
        }
        // ⚠️ `.borderlessButton` draws its OWN chevron to the left of the label and swallows the
        // label's background — the pill vanished and the arrow appeared on the wrong side. The
        // button style is the one that renders the label exactly as given.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(onPick == nil)
        .help(onPick == nil
              ? "\(title) needs a terminal session — the desktop app can't be typed into"
              : title)
    }
}


/// The session picker's drop-down. LIVE sessions first, attention-sorted — each row shows its
/// phase, clicking it raises its terminal, and a session holding an approval gets inline ✓/✕ so a
/// sibling's permission never requires leaving the notch. Recent (resumable) sessions follow,
/// deduped against the live rows.
struct SessionPickerPanel: View {
    var live: [Session] = []
    let sessions: [SessionEntry]
    let currentID: String?
    var connectedCost: SessionCost? = nil
    let onResume: (SessionEntry) -> Void
    var onFocus: (Session) -> Void = { _ in }
    var onAnswerLive: (Session, Bool) -> Void = { _, _ in }

    var body: some View {
        // Scrolls: live rows stack on top of history and the drawer's height is fixed.
        ScrollView(.vertical, showsIndicators: false) {
        VStack(alignment: .leading, spacing: 2) {
            if let cost = connectedCost {
                HStack(spacing: 6) {
                    Text("This session")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                    Spacer(minLength: 6)
                    Text("~\(cost.dollars, format: .currency(code: "USD")) · \(cost.outputTokens / 1000)k out")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .padding(.horizontal, 7).padding(.bottom, 2)
                .help("Rough cumulative cost of this session — approximate, from list prices")
            }
            ForEach(live) { session in liveRow(session) }
            if live.isEmpty, sessions.isEmpty {
                Text("no recent sessions")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(sessions.filter { entry in !live.contains { $0.id == entry.id } }) { entry in
                let isCurrent = entry.id == currentID
                Button { if !isCurrent { onResume(entry) } } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(isCurrent ? AnyShapeStyle(Glow.claude) : AnyShapeStyle(.white.opacity(0.25)))
                            .frame(width: 5, height: 5)
                        Text(entry.project)
                            .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                            .foregroundStyle(.white.opacity(isCurrent ? 0.95 : 0.75))
                            .lineLimit(1)
                        Text(entry.cwd)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.3))
                            .lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 6)
                        Text(isCurrent ? "connected" : entry.age)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.white.opacity(isCurrent ? 0.6 : 0.35))
                            .fixedSize()
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5)
                        .fill(.white.opacity(isCurrent ? 0.10 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isCurrent ? "This is the session the notch is showing"
                                : "Resume in a new terminal window")
            }
        }
        }
    }

    /// A running session: phase dot · project · live status · its state (or inline ✓/✕ when it's
    /// holding an approval). Clicking the row raises its terminal.
    private func liveRow(_ session: Session) -> some View {
        let isCurrent = session.id == currentID
        let ask = session.liveAsk
        return Button { onFocus(session) } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor(session))
                    .frame(width: 5, height: 5)
                Text(session.project)
                    .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(.white.opacity(isCurrent ? 0.95 : 0.75))
                    .lineLimit(1)
                Text(ask.map { "\($0.tool) — needs approval" }
                     ?? "\(session.status.verb) \(session.status.detail)"
                        .trimmingCharacters(in: .whitespaces))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.white.opacity(ask == nil ? 0.3 : 0.55))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if let ask {
                    // Deny first, same order and same reasoning as the main approval row.
                    miniAnswer("xmark", approve: false, help: "Deny this \(ask.tool) call") {
                        onAnswerLive(session, false)
                    }
                    miniAnswer("checkmark", approve: true, help: "Allow this \(ask.tool) call once") {
                        onAnswerLive(session, true)
                    }
                } else {
                    Text(isCurrent ? "showing" : stateWord(session))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.white.opacity(isCurrent ? 0.6 : 0.35))
                        .fixedSize()
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(.white.opacity(isCurrent ? 0.10 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Bring this session's terminal to the front")
    }

    private func miniAnswer(_ symbol: String, approve: Bool, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(approve ? .black.opacity(0.85) : .white.opacity(0.75))
                .frame(width: 16, height: 16)
                .background(Circle().fill(approve ? AnyShapeStyle(Glow.claude)
                                                  : AnyShapeStyle(.white.opacity(0.14))))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func dotColor(_ session: Session) -> Color {
        switch session.phase {
        case .blocked:        return Glow.blocked[1]
        case .working:        return Glow.claude
        case .done:           return Glow.done[1]
        default:              return .white.opacity(0.3)
        }
    }

    private func stateWord(_ session: Session) -> String {
        switch session.phase {
        case .blocked: return "waiting"
        case .working: return "working"
        case .done:    return "done"
        default:       return "idle"
        }
    }
}
