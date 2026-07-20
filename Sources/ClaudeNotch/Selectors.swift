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

    static let efforts = [
        Option(value: "low", label: "low"),
        Option(value: "medium", label: "medium"),
        Option(value: "high", label: "high"),
        Option(value: "xhigh", label: "xhigh"),
    ]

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
