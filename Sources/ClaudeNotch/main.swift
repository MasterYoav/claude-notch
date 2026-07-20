//
//  main.swift
//  Claude Notch
//
//  One binary, three modes:
//    ClaudeNotch                  → the overlay (an agent app: no Dock icon, no menu bar)
//    ClaudeNotch --hook <Event>   → what Claude Code runs on every hook event (see Hook.swift)
//    ClaudeNotch --install-hooks  → wire those hooks into ~/.claude/settings.json
//
//  The hook mode must return BEFORE any AppKit is touched — it runs on every tool call, and paying
//  for NSApplication there would put real latency into someone's session.
//

import AppKit
import SwiftUI

let args = CommandLine.arguments

if let i = args.firstIndex(of: "--hook") {
    Hook.run(event: i + 1 < args.count ? args[i + 1] : "")   // never returns
}

// Debug: drive the REAL TerminalBridge against a live session, so send behaviour is verified
// through the same code path the notch uses rather than a hand-copied script.
if let i = args.firstIndex(of: "--send"), i + 2 < args.count {
    let id = args[i + 1], text = args[i + 2]
    guard let data = try? Data(contentsOf: NotchPaths.file(for: id)),
          let session = try? JSONDecoder().decode(Session.self, from: data) else {
        print("no such session: \(id)\n  looked at: \(NotchPaths.file(for: id).path)\n  exists: \(FileManager.default.fileExists(atPath: NotchPaths.file(for: id).path))"); exit(1)
    }
    print("tty=\(session.tty) -> \(TerminalBridge.send(text, to: session))")
    exit(0)
}

if args.contains("--list-sessions") {
    for e in SessionHistory.recent(limit: 8) {
        print("  \(e.age.padding(toLength: 5, withPad: " ", startingAt: 0)) \(e.project)  —  \(e.cwd)  [\(e.id.prefix(8))]")
    }
    exit(0)
}

if let i = args.firstIndex(of: "--set-terminal") {
    var config = NotchConfig.load()
    if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
        let wanted = args[i + 1]
        // Accept either a bundle id or a friendly name, so `--set-terminal ghostty` works.
        let match = TerminalApp.known.first {
            $0.id.caseInsensitiveCompare(wanted) == .orderedSame
                || $0.name.caseInsensitiveCompare(wanted) == .orderedSame
        }
        let resolved = match?.id
            ?? (NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted) != nil ? wanted : nil)
        guard let resolved else {
            print("Claude Notch: don't recognise \"\(wanted)\".")
            print("Known: \(TerminalApp.known.map(\.name).joined(separator: ", "))")
            print("Or pass any app's bundle identifier.")
            exit(1)
        }
        config.terminalApp = resolved
        config.save()
        print("Claude Notch: resumed sessions will open in \(TerminalApp.name(for: resolved)).")
    } else {
        let current = TerminalApp.resolve(config: config)
        print("Claude Notch: resumed sessions open in " +
              (current.map(TerminalApp.name(for:)) ?? "the system default"))
        print("Set one with: --set-terminal <name|bundle-id>")
        print("Known: \(TerminalApp.known.map(\.name).joined(separator: ", "))")
    }
    exit(0)
}

// Diagnostic: prove which terminal a resumed session will actually land in, without starting a real
// Claude session. Opens a window there that says so.
if args.contains("--test-terminal") {
    let target = TerminalApp.resolve(config: NotchConfig.load())
    let name = target.map(TerminalApp.name(for:)) ?? "the system default"
    let script = [
        "#!/bin/zsh",
        "echo 'Claude Notch: resumed sessions will open in THIS terminal.'",
        "echo 'Expected: \(name)'",
        "echo 'Press any key to close.'",
        "read -k1 -s",
    ].joined(separator: "\n")
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-notch-test.command")
    try? script.write(to: url, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    TerminalApp.launch(script: url, bundleID: target)
    print("Claude Notch: opening a window in \(name)…")
    // ⚠️ Spin the run loop — do NOT Thread.sleep. NSWorkspace.open is asynchronous and needs the
    // run loop to make progress; blocking the main thread means the launch never happens at all,
    // which is exactly what made this diagnostic report a false failure the first time.
    RunLoop.main.run(until: Date().addingTimeInterval(3))
    exit(0)
}

if args.contains("--self-test") {
    SelfTest.run()   // never returns
}

if args.contains("--install-hooks") {
    Installer.run(uninstall: false)
    exit(0)
}

if args.contains("--uninstall-hooks") {
    Installer.run(uninstall: true)
    exit(0)
}

// Approvals are opt-in because turning them on makes the notch the permission prompt for the listed
// tools — see NotchConfig.approveTools. Changing the list re-runs the installer so PreToolUse's hook
// timeout keeps outlasting the wait.
if let i = args.firstIndex(of: "--enable-approvals") {
    var config = NotchConfig.load()
    let list = i + 1 < args.count && !args[i + 1].hasPrefix("--")
        ? args[i + 1] : "Bash,Write,Edit,MultiEdit,NotebookEdit"
    config.approveTools = list.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    config.save()
    print("Claude Notch: approving from the notch for \(config.approveTools.joined(separator: ", ")).")
    print("These tools will now ask on the notch instead of using your normal permission rules.")
    if Installer.isInstalled { Installer.run(uninstall: false) }
    exit(0)
}

if args.contains("--disable-approvals") {
    var config = NotchConfig.load()
    config.approveTools = []
    config.save()
    print("Claude Notch: approvals off — back to observing only.")
    if Installer.isInstalled { Installer.run(uninstall: false) }
    exit(0)
}

// MARK: - The app

/// NSApplication holds its delegate WEAKLY, so something else has to own it or the whole app —
/// store, window controller, watchers — is deallocated the moment launch finishes.
nonisolated(unsafe) var delegateBox: AnyObject?

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = SessionStore()
    private var controller: NotchWindowController?
    /// Held open for the process's lifetime — closing it would release the "app is running" lock.
    private var lockFD: CInt?

    func applicationDidFinishLaunching(_ notification: Notification) {
        store.start()
        let controller = NotchWindowController(store: store)
        controller.start()
        self.controller = controller

        // Announce that the overlay is up, so the approval gate knows there's a UI to hold calls
        // behind. Claimed after the window controller starts, and the fd is held for the process's
        // whole life — the kernel drops it however we exit, so there's nothing to clean up.
        lockFD = NotchPaths.claimAppLock()

        // Debug affordance: open a state directly so the layout can be photographed without a
        // click (computer-use can't target an LSUIElement app). Drives the real code path.
        if ProcessInfo.processInfo.environment["CLAUDE_NOTCH_DEMO"] == "quit" {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                controller.confirmQuitForTest()
            }
        }

        if ProcessInfo.processInfo.environment["CLAUDE_NOTCH_DEMO"] == "typing" {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                store.notchClicked()
                if let which = ProcessInfo.processInfo.environment["CLAUDE_NOTCH_DEMO_PICKER"] {
                    try? await Task.sleep(for: .seconds(0.6))
                    store.toggleDrawer(which == "sessions" ? .sessions : .model)
                }
            }
        }

        if !Installer.isInstalled {
            FileHandle.standardError.write(Data("""
            Claude Notch: hooks are not installed yet — the notch will stay dark.
            Run:  \(Bundle.main.executablePath ?? "ClaudeNotch") --install-hooks\n
            """.utf8))
        }
    }

}

// main.swift's top level is nonisolated, but it only ever runs on the main thread — which is exactly
// what `assumeIsolated` asserts. Everything AppKit touches happens inside.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // no Dock icon — the notch IS the UI
    delegateBox = delegate                // the delegate is held weakly by NSApplication
    app.run()
}
