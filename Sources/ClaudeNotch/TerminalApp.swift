//
//  TerminalApp.swift
//  Claude Notch
//
//  Which terminal to LAUNCH when resuming a session.
//
//  Opening a `.command` file plainly hands it to whatever macOS has registered for that type, which
//  is Terminal.app on a stock machine — so someone living in iTerm2 or Ghostty got a Terminal window
//  they never asked for. Instead we resolve a specific app and open the script *with* it.
//
//  Resolution order:
//    1. an explicit choice in config (`--set-terminal`) — always wins;
//    2. the terminal Claude Notch was INSTALLED from, captured at `--install-hooks` time, when we're
//       running inside the user's own terminal and can just look up the process tree;
//    3. a terminal that's currently running;
//    4. nothing — fall back to the system default handler.
//
//  Detection is deliberately limited to a known list. The process walk finds whatever app launched
//  the installer, which for someone running it from an editor or a chat app would be that app, not a
//  terminal — handing a shell script to something that isn't a terminal is worse than defaulting.
//

import AppKit

enum TerminalApp {

    /// Bundle identifiers we're willing to auto-detect, with the name shown in messages.
    /// Order matters only for the "currently running" fallback — earlier entries win.
    static let known: [(id: String, name: String)] = [
        ("com.googlecode.iterm2", "iTerm2"),
        ("com.mitchellh.ghostty", "Ghostty"),
        ("dev.warp.Warp-Stable", "Warp"),
        ("com.github.wez.wezterm", "WezTerm"),
        ("net.kovidgoyal.kitty", "kitty"),
        ("org.alacritty", "Alacritty"),
        ("co.zeit.hyper", "Hyper"),
        ("com.apple.Terminal", "Terminal"),
    ]

    static func name(for bundleID: String) -> String {
        known.first { $0.id == bundleID }?.name
            ?? (NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                    .map { $0.deletingPathExtension().lastPathComponent } ?? bundleID)
    }

    /// The terminal to launch into, or nil to let macOS pick.
    static func resolve(config: NotchConfig) -> String? {
        if let chosen = config.terminalApp, !chosen.isEmpty { return chosen }
        return firstRunning()
    }

    /// A known terminal that's running right now. Used when nothing was captured at install time —
    /// if they've got a terminal open, that's a far better guess than the system default.
    static func firstRunning() -> String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        return known.first { running.contains($0.id) }?.id
    }

    // MARK: Detection at install time

    /// The terminal the current process was launched from, by walking up the process tree until we
    /// hit an app bundle we recognise.
    ///
    /// Inside tmux this usually fails — the shell's parent is the tmux SERVER, which is detached from
    /// any terminal — so `TERM_PROGRAM` is consulted as a second opinion.
    static func detectHost() -> String? {
        if let viaTree = walkUpForKnownApp() { return viaTree }
        return fromTermProgram()
    }

    private static func walkUpForKnownApp() -> String? {
        var pid = getpid()
        let ours = Bundle.main.bundleIdentifier
        for _ in 0..<12 {
            guard pid > 1 else { break }
            if let bundleID = bundleIdentifier(ofPID: pid), bundleID != ours,
               known.contains(where: { $0.id == bundleID }) {
                return bundleID
            }
            guard let parent = parentPID(of: pid), parent != pid else { break }
            pid = parent
        }
        return nil
    }

    /// TERM_PROGRAM as set by the terminal itself. Note tmux overwrites it with "tmux", which is why
    /// this is the fallback rather than the primary signal.
    private static func fromTermProgram() -> String? {
        guard let value = ProcessInfo.processInfo.environment["TERM_PROGRAM"] else { return nil }
        switch value {
        case "iTerm.app":       return "com.googlecode.iterm2"
        case "Apple_Terminal":  return "com.apple.Terminal"
        case "ghostty":         return "com.mitchellh.ghostty"
        case "WarpTerminal":    return "dev.warp.Warp-Stable"
        case "WezTerm":         return "com.github.wez.wezterm"
        default:                return nil
        }
    }

    /// The bundle id of the app owning `pid`, if it lives in one. `proc_pidpath` gives the
    /// executable; the bundle is three levels up from `…/Foo.app/Contents/MacOS/foo`.
    private static func bundleIdentifier(ofPID pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        guard let range = path.range(of: ".app/Contents/MacOS/") else { return nil }
        let bundlePath = String(path[path.startIndex..<range.lowerBound]) + ".app"
        return Bundle(path: bundlePath)?.bundleIdentifier
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }

    // MARK: Launching

    /// Open `script` in the chosen terminal, falling back to the system default handler.
    ///
    /// `open -a`-style launching works for any terminal that accepts a file argument, which is the
    /// broadest mechanism available — unlike *typing into* a running session, launching isn't gated
    /// behind per-app scripting support.
    @discardableResult
    static func launch(script: URL, bundleID: String?, activates: Bool = true) -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates

        guard let bundleID,
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            NSWorkspace.shared.open(script)          // system default handler
            return true
        }
        NSWorkspace.shared.open([script], withApplicationAt: app, configuration: configuration) { _, error in
            // A terminal that refuses to open a file argument still shouldn't swallow the request.
            if error != nil { DispatchQueue.main.async { NSWorkspace.shared.open(script) } }
        }
        return true
    }
}
