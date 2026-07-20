# Claude Notch

Keep an eye on your Claude Code session from the notch.

The notch glows **orange** while Claude works, **red** when it needs you, **green** when it's done,
then retracts back into the bezel. The light drifts slowly around the rim like smoke rather than
sitting still. Hover it to expand: the live status line and a STOP button while Claude is working, an
input box and SEND when it isn't. The Claude mark on the left takes you to the session.

Turn on approvals and a held tool call shows **Approve / Deny** buttons under the message when you
hover — answer it without leaving what you're doing.

<!-- screenshots: drop them in docs/ and link here -->

## Install

```sh
./build.sh                                                    # → ClaudeNotch.app
./ClaudeNotch.app/Contents/MacOS/ClaudeNotch --install-hooks  # wires ~/.claude/settings.json
open ClaudeNotch.app
```

`--install-hooks` backs `settings.json` up first (`settings.json.notch-backup-<timestamp>`), leaves
every other hook alone, and can be undone with `--uninstall-hooks`. Restart any Claude Code sessions
that were already running — hooks are read at session start.

To launch it at login: System Settings → General → Login Items → add `ClaudeNotch.app`.

Requires macOS 14+. A Mac without a notch gets the same overlay as a pill under the menu bar.

## How it works

```
claude ──hooks──► ClaudeNotch --hook <Event> ──► ~/.claude/claude-notch/<session>.json
                                                          │ (directory watch)
                       SIGINT / AppleScript ◄── the app ──┘
```

Claude Code's hooks report what's happening; each writes one small JSON file per session (one file
each, so concurrent sessions can't race). The app watches that directory and picks one session to
speak for.

**With several sessions running**, the notch **sticks** to the one it's showing until that session
goes quiet, then moves on — otherwise "most recently updated" would flip on every tool call and STOP
would land on whichever project happened to be showing at the instant you clicked. While more than
one session is live the notch names the project on the right, so you always know what STOP and SEND
are aimed at. A session holding an approval jumps the queue: it's blocking on you.

| Hook | Notch |
|---|---|
| `SessionStart` | records the session's pid + tty |
| `UserPromptSubmit` | orange — *Thinking* |
| `PreToolUse` | orange — *Reading `src/foo.swift`*, *Running `npm test`*, … |
| `Notification` | red when `permission_prompt` / `agent_needs_input`; an `idle_prompt` just goes quiet |
| `Stop` | green ✓, then retracts — also where a queued message gets delivered |
| `SessionEnd` | clears the session |

**STOP** sends `SIGINT` to the `claude` process — exactly what ⌃C does — so it works for every
session, including ones running in the Claude desktop app.

### Sending

**In a terminal**, the notch finds the iTerm2 or Terminal.app tab whose `tty` matches the session's
and types the line into it (macOS asks for Automation permission the first time). Other terminals
(Ghostty, Warp, VS Code) aren't supported yet — they'd need the same tty→tab lookup through their own
scripting interface.

**In the Claude desktop app** there is no tty and no local port to talk to, so nothing can type into
it directly. What works instead: while Claude is *still working*, a message you send is **queued**,
and the `Stop` hook hands it over the moment Claude finishes — the one point where Claude Code will
accept new input from a hook. So "type a follow-up while it works" works everywhere; "interrupt an
already-idle desktop session" does not, and the notch tells you so rather than swallowing it.

### Model, reasoning and permission mode

The input row carries two controls. **Model** opens a drawer with the models and a **reasoning
slider** underneath — one control, because an effort level only means something relative to the
model it applies to. **Permission mode** is a separate pill on the right.

All three drive the *live* session by typing into its terminal, so they're disabled when the session
has none. What each one does was established against a real Claude Code session, not from the docs:

| Control | Mechanism | Works in |
|---|---|---|
| Model | `/model <name>` | iTerm2, Terminal.app |
| Reasoning | `/effort <level>` | iTerm2, Terminal.app |
| Permission mode | Shift-Tab (`ESC [ Z`) | **iTerm2 only** |

`/permission-mode` does not exist — Claude Code answers "Unknown command". The only handle on mode is
the TUI's Shift-Tab cycle (`manual → accept edits → plan → auto`), which needs a keystroke with no
trailing newline. iTerm2 can send that; Terminal.app's `do script` always appends Return.

Because mode is a *cycle*, reaching a specific one means pressing (target − current) times, which
relies on knowing the current mode. That comes from the hooks and refreshes on every tool call — if
you change mode by hand mid-turn the next pick can land a step off until a tool call resyncs it. It
refuses to move at all from an unknown mode rather than risk cycling you into `auto`.

Model and reasoning also persist as your default for new sessions. That's Claude Code's own
behaviour, not something Claude Notch adds.

### Approving from the notch

Off by default. Turn it on per-tool:

```sh
ClaudeNotch --enable-approvals Bash,Write,Edit    # or no argument for a sensible default set
ClaudeNotch --disable-approvals
```

A listed tool is **held** by the PreToolUse hook — the notch turns red, and hovering reveals
Approve / Deny. The hook process itself is the pause, so this works in the desktop app too.

> ### ⚠️ Read this before enabling
>
> **The gate cannot tell whether Claude Code would have prompted at all.** That decision is made
> *after* PreToolUse hooks return, so a listed tool is held unconditionally — including calls that
> your allow-rules would have waved straight through, and including sessions that prompt for nothing.
>
> In a session where everything is auto-approved, every listed call therefore stops and waits for a
> click you have no reason to make, with nothing on screen explaining the stall. This is not
> hypothetical — enabling it for `Bash` wedged a live session on 2026-07-20, which is why the
> guardrails below exist:
>
> - a `permission_mode` that never prompts (`bypassPermissions`, `dontAsk`, `plan`) is skipped, and
>   so is an **absent** mode — assuming "default" was the original bug;
> - nothing is held unless the overlay is actually running;
> - `approvalTimeout` defaults to a short **20s**, and a timeout returns **`defer`**, never `deny` —
>   Claude Code then prompts exactly as it would without Claude Notch;
> - after **3** unanswered holds the gate **switches itself off** rather than keep taxing every call.
>
> Keep the list short, and prefer tools you genuinely get prompted for. If a session starts feeling
> sluggish, `--disable-approvals` is the first thing to try.

**If the app isn't running, nothing is held.** The gate first checks an advisory `flock` the app
holds for its lifetime — no overlay, no gate, and the call goes straight through to the normal
permission flow in ~20ms. The kernel releases that lock however the app dies (quit, crash, `kill -9`),
so a dead app can never leave gated calls stalling behind a UI that isn't there.

Settings live in `~/.claude/claude-notch/config.json` (`approveTools`, `approvalTimeout`).

## Development

```sh
swift build
./.build/debug/ClaudeNotch --self-test    # escaping, settings surgery, tool captions, paths
```

To try it without touching your real config, point it at a throwaway directory — both the app and the
hook honour `CLAUDE_CONFIG_DIR`:

```sh
export CLAUDE_CONFIG_DIR=/tmp/fake-claude
./ClaudeNotch.app/Contents/MacOS/ClaudeNotch &
echo '{"session_id":"demo","tool_name":"Read","tool_input":{"file_path":"/a/b.swift"}}' \
  | ./ClaudeNotch.app/Contents/MacOS/ClaudeNotch --hook PreToolUse
```

The window and animation code can only really be judged on a physical bezel — `swift build` proves it
compiles, not that it looks right. `NotchView.swift` carries SwiftUI previews for the static states.

## License

**AGPL-3.0.** The notch overlay is derived from [Sentient OS](https://github.com/Sentient-OS-Labs/sentient-os)
(AGPL-3.0), so Claude Notch inherits that license — see [NOTICE](NOTICE) for exactly what came from
where. Unofficial; not affiliated with Anthropic.
