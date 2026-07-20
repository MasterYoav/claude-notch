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
curl -fsSL https://raw.githubusercontent.com/MasterYoav/claude-notch/main/install.sh | sh
```

Universal (Apple Silicon + Intel), macOS 14+. The script downloads the latest release, verifies its
SHA-256, installs to `/Applications`, adds the hooks, and launches. Read it first — it's short, and
[it's right here](install.sh).

> **This build is ad-hoc signed, not notarized.** Notarizing needs a paid Apple developer account, so
> macOS refuses to open the app once it's been downloaded. The installer strips the quarantine
> attribute to get around that, which is a real Gatekeeper bypass: you're trusting it because you can
> read the source, not because Apple vouched for it. `CLAUDE_NOTCH_NO_HOOKS=1` installs the app
> without touching `settings.json`.

### Dependencies

**None.** The app links only against frameworks that ship with macOS (`otool -L` shows nothing
outside `/System` and `/usr/lib/swift`), so there's no runtime to install and Xcode isn't needed to
*run* it — only to build it.

The one thing worth having is **tmux**, and only for what it unlocks: it's the only way to type into
a Claude Code session running in Ghostty, Warp, Zed, VS Code or anything else without a scripting
interface. iTerm2 and Terminal.app are driven directly. The installer notices and offers.

```sh
brew install tmux
```

### Installing without an Apple developer account

Notarizing needs a paid account, so an unsigned app has three routes. All three end up in the same
place; they differ only in who you're trusting.

| | Effort | Gatekeeper |
|---|---|---|
| `curl … \| sh` | one command | script strips the quarantine flag — a bypass |
| Download + right-click → **Open** | four steps | macOS's own "I trust this" path, no bypass |
| Build from source | needs Xcode CLT | never involved — nothing is downloaded |

The middle one is the honest default if you're wary of piping a script to a shell: grab
`ClaudeNotch.zip` from [Releases](https://github.com/MasterYoav/claude-notch/releases), unzip, drag
to `/Applications`, then **right-click → Open** and confirm once. macOS remembers the choice. Then:

```sh
/Applications/ClaudeNotch.app/Contents/MacOS/ClaudeNotch --install-hooks
```

### Or build it yourself

```sh
git clone https://github.com/MasterYoav/claude-notch && cd claude-notch
./build.sh                                                    # → ClaudeNotch.app (compiles the icon)
./ClaudeNotch.app/Contents/MacOS/ClaudeNotch --install-hooks  # wires ~/.claude/settings.json
open ClaudeNotch.app
```

Nothing is downloaded and no quarantine bit is ever set, so Gatekeeper never comes into it.

`--install-hooks` backs `settings.json` up first (`settings.json.notch-backup-<timestamp>`), leaves
every other hook alone, and can be undone with `--uninstall-hooks`. Restart any Claude Code sessions
that were already running — hooks are read at session start.

To launch it at login: System Settings → General → Login Items → add `ClaudeNotch.app`.

Requires macOS 14+. A Mac without a notch gets the same overlay as a pill under the menu bar.

The app icon is `ClaudeNotch.icon`, an Icon Composer document. `build.sh` compiles it with `actool`,
which emits both a modern `Assets.car` and a legacy `.icns` so the icon still resolves on systems
older than the one it was authored for. Two things actool is silently fussy about, both found the
hard way: the `.icon` must be passed **directly** (not placed inside an `.xcassets`), and
`--minimum-deployment-target` must be **26.0** regardless of the app's own `LSMinimumSystemVersion` —
below that it reports success and produces no files at all. Building without the `.icon` present is
fine; you just get no icon.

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

### Which terminals work

There is **no universal way to type into a terminal emulator on macOS.** The one mechanism that
would be — `TIOCSTI`, which injects straight into a tty's line discipline and doesn't care which
emulator owns it — is blocked by the kernel (`EPERM`, even for a tty you own). So input can only go
through whatever control channel each terminal chooses to expose, and most expose none at all.

Claude Notch therefore resolves a **route** per session, by tty, in this order:

| Route | Send a message | Permission mode | Works in |
|---|---|---|---|
| **tmux** | ✅ | ✅ | **any terminal** — Ghostty, Warp, Zed, VS Code, Alacritty, kitty… |
| iTerm2 | ✅ | ✅ | iTerm2 |
| Terminal.app | ✅ | ❌ | Terminal.app |
| none | ❌ | ❌ | everything else |

**If your terminal isn't iTerm2 or Terminal.app, run Claude Code inside tmux** and everything works:

```sh
tmux new -s work            # then run claude inside it, in any terminal you like
```

tmux is the recommended route regardless — it's the only one that survives changing terminals, and
`tmux send-keys` delivers both text and raw keys. Ghostty, Warp and Zed have no scripting interface
for sending input to a running session, so without tmux the notch can still show status and stop the
run, but not type into it. Permission mode additionally needs a keystroke with no trailing Return,
which Terminal.app's `do script` cannot produce.

### Model, reasoning, mode and sessions

The input row carries two controls, each opening a drawer:

**Model** — the models, a **reasoning slider** beneath them, and the **permission mode** below that.
One control, because effort and mode only mean something relative to the session they apply to. What
each does was established against a live Claude Code session, not from the docs:

| Control | Mechanism |
|---|---|
| Model | `/model <name>` |
| Reasoning | `/effort <level>` |
| Permission mode | Shift-Tab cycle |

`/permission-mode` does not exist — Claude Code answers "Unknown command" — so mode rides the TUI's
Shift-Tab cycle (`manual → accept edits → plan → auto`). Because it's a *cycle*, reaching a specific
mode means stepping (target − current) times, which relies on knowing the current one. That comes
from the hooks. It refuses to move at all from an unknown mode rather than risk landing you in
`auto`. Model and reasoning also persist as your default for new sessions — that's Claude Code's own
behaviour.

**Session** — recent sessions, newest first, with the project and its path. Picking one resumes it
via `claude --resume` in a newly launched terminal. The button is labelled with the connected
session's project name, or "Session" when there's nothing attached.

Resuming *launches* a terminal rather than typing into one, so it works whatever terminal you use —
launching is the part that isn't gated.

#### Which terminal resume opens

Opening a `.command` plainly hands it to whatever macOS registered for shell scripts, which is
Terminal.app — so living in iTerm2 or Ghostty got you a Terminal window you never asked for. Instead
Claude Notch picks a terminal, in this order:

1. an explicit choice — `--set-terminal ghostty` (a name from the list below, or any bundle id);
2. **the terminal you ran `--install-hooks` from**, captured at install time by walking up the
   process tree — install from Ghostty and Ghostty is what resume uses;
3. any known terminal that's currently running;
4. the system default.

```sh
ClaudeNotch --set-terminal              # show what it will use
ClaudeNotch --set-terminal ghostty      # pin one
ClaudeNotch --test-terminal             # open a window there to prove it
```

Known for auto-detection: iTerm2, Ghostty, Warp, WezTerm, kitty, Alacritty, Hyper, Terminal.
Detection is limited to that list on purpose — the process walk finds whatever launched the
installer, and if you install from an editor or a chat app, handing a shell script to *that* is
worse than falling back.

Installing from inside tmux usually can't detect the terminal (the shell's parent is the tmux server,
which isn't attached to one), so `TERM_PROGRAM` is consulted as a second opinion and
`--set-terminal` is the reliable answer there.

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
