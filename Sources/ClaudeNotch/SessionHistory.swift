//
//  SessionHistory.swift
//  Claude Notch
//
//  Claude Code's past sessions, for the notch's session picker.
//
//  They live as transcripts at `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`.
//
//  ⚠️ Do NOT decode the working directory from that folder name. The encoding replaces `/` with `-`
//  and is therefore LOSSY: `-Users-me-Developer-claude-notch` decodes naively to
//  `/Users/me/Developer/claude/notch`, which is a different (nonexistent) path — any folder with a
//  hyphen in its name breaks it. The real `cwd` is recorded inside the transcript, so we read a few
//  lines and take it from there.
//
//  Transcripts run to tens of megabytes, so nothing here ever reads a whole file: the listing is
//  built from filesystem metadata plus the first handful of lines of each.
//

import Foundation
import AppKit

struct SessionEntry: Identifiable, Equatable {
    let id: String              // Claude Code's session id — what `--resume` takes
    let cwd: String
    let modified: Date

    var project: String { (cwd as NSString).lastPathComponent }

    /// "3m" / "4h" / "2d" — compact enough for a notch row.
    var age: String {
        let seconds = Int(Date().timeIntervalSince(modified))
        switch seconds {
        case ..<60:    return "now"
        case ..<3600:  return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default:       return "\(seconds / 86400)d"
        }
    }
}

/// How full a session's context window is, read from its transcript. The number that actually
/// matters on the notch: it's what climbs toward the auto-compaction the notch already announces.
struct SessionUsage: Equatable {
    var context: Int            // input + cache-read + cache-creation of the latest turn
    var output: Int             // output tokens of the latest turn

    /// All current Claude models expose a 200k context window; the meter reads against that. A
    /// larger window just means the meter fills slower — never over 100%.
    static let window = 200_000
    var fraction: Double { min(Double(context) / Double(Self.window), 1) }
    var percent: Int { min(Int((fraction * 100).rounded()), 100) }

    /// The LATEST usage entry in a transcript is the current context footprint — every turn resends
    /// the whole context, so the newest assistant message's input side is how full the window is.
    /// Pure over the lines so the self-test can feed a fixture instead of a file.
    static func parse(transcriptLines lines: [Substring]) -> SessionUsage? {
        for line in lines.reversed() {
            guard line.contains("\"usage\""),
                  let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = object["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any]
            else { continue }
            func n(_ key: String) -> Int { usage[key] as? Int ?? 0 }
            let context = n("input_tokens") + n("cache_read_input_tokens")
                        + n("cache_creation_input_tokens")
            guard context > 0 else { continue }          // a usage with no input side isn't a turn
            return SessionUsage(context: context, output: n("output_tokens"))
        }
        return nil
    }
}

enum SessionHistory {

    /// Current context usage for a live session, or nil if its transcript can't be found/read. Reads
    /// only the TAIL — the latest usage sits near the end, and these files reach tens of megabytes.
    static func usage(forSession id: String) -> SessionUsage? {
        guard let file = transcript(for: id),
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        // ponytail: last 512KB. A session whose final transcript line is itself bigger than this
        // (a giant tool result) shows no meter until the next assistant turn — acceptable, and the
        // knob to turn if it ever bites.
        let tail: UInt64 = 512 * 1024
        try? handle.seek(toOffset: size > tail ? size - tail : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return SessionUsage.parse(
            transcriptLines: String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline))
    }

    /// Locate a session's transcript by id. The project folder is a lossy encoding of the cwd (see
    /// the file header), so we don't reconstruct it — we look for `<id>.jsonl` under each project.
    private static func transcript(for id: String) -> URL? {
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !safe.isEmpty else { return nil }
        let root = NotchPaths.claudeHome.appendingPathComponent("projects")
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return nil }
        for project in projects {
            let candidate = project.appendingPathComponent(safe + ".jsonl")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// Most recently touched first. `limit` keeps both the listing and the drawer short.
    static func recent(limit: Int = 6) -> [SessionEntry] {
        let root = NotchPaths.claudeHome.appendingPathComponent("projects")
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        else { return [] }

        var entries: [SessionEntry] = []
        for project in projects {
            guard let files = try? fm.contentsOfDirectory(
                at: project, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                guard let cwd = workingDirectory(in: file) else { continue }
                entries.append(SessionEntry(id: file.deletingPathExtension().lastPathComponent,
                                            cwd: cwd, modified: modified))
            }
        }
        return entries.sorted { $0.modified > $1.modified }.prefix(limit).map { $0 }
    }

    /// Pull `cwd` out of the first few transcript lines. Bounded hard — these files reach tens of
    /// megabytes and this runs for every session in the list.
    private static func workingDirectory(in file: URL, maxLines: Int = 40) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: 64 * 1024) else { return nil }
        var seen = 0
        for line in String(decoding: chunk, as: UTF8.self).split(whereSeparator: \.isNewline) {
            seen += 1
            if seen > maxLines { break }
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cwd = object["cwd"] as? String, !cwd.isEmpty
            else { continue }
            return cwd
        }
        return nil
    }

    /// Reopen a past session. Nothing can inject into an arbitrary terminal (see TerminalBridge), so
    /// resuming means LAUNCHING one: a throwaway `.command` script, handed to the user's own
    /// terminal (see TerminalApp). Launching works whatever terminal they use — the thing we can't
    /// do generically is type into one that's already running.
    @discardableResult
    static func resume(_ entry: SessionEntry) -> Bool {
        // Resume THROUGH the user's INTERACTIVE login shell, not this bare script: `claude` is often a
        // wrapper (headroom and the like) defined as an alias/function in the user's rc, and a plain
        // `exec claude` here — non-interactive, rc never sourced — would run the raw binary and kill
        // the wrapper. `$SHELL -ic` sources the rc and expands the alias, so the wrapper stays alive.
        // The id rides in an env var to sidestep nested single-quoting inside the `-ic` string.
        let script = """
        #!/bin/zsh
        cd \(shellQuoted(entry.cwd)) || exit 1
        export CLAUDE_NOTCH_RESUME=\(shellQuoted(entry.id))
        exec "${SHELL:-/bin/zsh}" -ic 'claude --resume "$CLAUDE_NOTCH_RESUME"'
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-notch-resume-\(entry.id.prefix(8)).command")
        guard (try? script.write(to: url, atomically: true, encoding: .utf8)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        // Background: connecting from the notch shouldn't yank a terminal window in front of you — the
        // point is to drive the session FROM the notch. It comes up behind, registers its tty, and the
        // next message the notch sends lands in it.
        return TerminalApp.launch(script: url,
                                  bundleID: TerminalApp.resolve(config: NotchConfig.load()),
                                  activates: false)
    }

    /// Single-quote for the shell, escaping any embedded quote the POSIX way. Both values are
    /// filesystem/ID strings we didn't author, and they land in an executable script.
    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
