#!/bin/sh
#
# Claude Notch installer.
#
#   curl -fsSL https://raw.githubusercontent.com/MasterYoav/claude-notch/main/install.sh | sh
#
# Read this before running it — that's the whole point of a script you can read. In short it:
#   · downloads the latest release from github.com/MasterYoav/claude-notch and checks its SHA-256;
#   · installs it to /Applications (replacing any existing copy);
#   · REMOVES THE QUARANTINE FLAG, which is a Gatekeeper bypass — see below;
#   · adds hooks to ~/.claude/settings.json, after taking a timestamped backup;
#   · launches the app.
#
# ⚠️ Gatekeeper. Claude Notch is ad-hoc signed, not signed with an Apple Developer ID and not
# notarized (that needs a paid Apple developer account). macOS therefore refuses to open it once
# it's been downloaded, so this script strips the quarantine attribute. That is genuinely a
# Gatekeeper bypass: you are choosing to trust this build because you can read its source, not
# because Apple vouched for it. If you'd rather not, build it yourself — it's three commands, and
# the README says how.
#
# Environment:
#   CLAUDE_NOTCH_NO_HOOKS=1   install the app but don't touch settings.json
#   CLAUDE_NOTCH_VERSION=vX   install a specific tag instead of the latest
#
set -eu

REPO="MasterYoav/claude-notch"
APP_DIR="/Applications/ClaudeNotch.app"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT INT TERM

say()  { printf '  %s\n' "$1"; }
fail() { printf '\nclaude-notch: %s\n' "$1" >&2; exit 1; }

printf '\nClaude Notch\n\n'

# --- checks ------------------------------------------------------------------

[ "$(uname -s)" = "Darwin" ] || fail "this is macOS-only (found $(uname -s))."

MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
[ "$MAJOR" -ge 14 ] 2>/dev/null || fail "needs macOS 14 or newer (found $(sw_vers -productVersion))."

command -v curl >/dev/null 2>&1 || fail "curl is required."
command -v shasum >/dev/null 2>&1 || fail "shasum is required."

# --- work out which release to fetch -----------------------------------------

if [ -n "${CLAUDE_NOTCH_VERSION:-}" ]; then
  TAG="$CLAUDE_NOTCH_VERSION"
else
  say "Finding the latest release…"
  # Plain text parsing rather than jq, which isn't on a stock macOS.
  TAG="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
         | sed -n 's/.*"tag_name" *: *"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$TAG" ] || fail "couldn't find a release. Is one published yet?"
fi

BASE="https://github.com/$REPO/releases/download/$TAG"
say "Version: $TAG"

# --- download and verify -----------------------------------------------------

say "Downloading…"
curl -fsSL "$BASE/ClaudeNotch.zip" -o "$TMP/ClaudeNotch.zip" \
  || fail "download failed. Check https://github.com/$REPO/releases"
curl -fsSL "$BASE/ClaudeNotch.zip.sha256" -o "$TMP/expected" \
  || fail "couldn't fetch the checksum."

EXPECTED="$(cut -d' ' -f1 < "$TMP/expected")"
ACTUAL="$(shasum -a 256 "$TMP/ClaudeNotch.zip" | cut -d' ' -f1)"
if [ "$EXPECTED" != "$ACTUAL" ]; then
  fail "checksum mismatch — refusing to install.
  expected $EXPECTED
  got      $ACTUAL"
fi
# Worth being straight about what this proves: the checksum lives in the same release as the zip, so
# it catches a corrupted or truncated download and a tampered-with asset — not a compromise of the
# repository itself.
say "Checksum OK"

# --- install -----------------------------------------------------------------

ditto -x -k "$TMP/ClaudeNotch.zip" "$TMP/unpacked" || fail "couldn't unpack the download."
[ -d "$TMP/unpacked/ClaudeNotch.app" ] || fail "the archive didn't contain ClaudeNotch.app."

if pgrep -f 'ClaudeNotch.app/Contents/MacOS/ClaudeNotch' >/dev/null 2>&1; then
  say "Quitting the running copy…"
  pkill -f 'ClaudeNotch.app/Contents/MacOS/ClaudeNotch' || true
  sleep 1
fi

rm -rf "$APP_DIR"
mv "$TMP/unpacked/ClaudeNotch.app" "$APP_DIR" || fail "couldn't write to /Applications."

# The Gatekeeper bypass, called out rather than done quietly.
say "Removing the download quarantine (Gatekeeper bypass — this build isn't notarized)"
xattr -dr com.apple.quarantine "$APP_DIR" 2>/dev/null || true

say "Installed to $APP_DIR"

# --- hooks -------------------------------------------------------------------

if [ "${CLAUDE_NOTCH_NO_HOOKS:-0}" = "1" ]; then
  say "Skipping hooks (CLAUDE_NOTCH_NO_HOOKS=1) — the notch will stay dark until you run:"
  say "  $APP_DIR/Contents/MacOS/ClaudeNotch --install-hooks"
else
  printf '\n  Adding hooks to ~/.claude/settings.json (a timestamped backup is made first,\n'
  printf '  other hooks are left alone, and --uninstall-hooks undoes it):\n\n'
  "$APP_DIR/Contents/MacOS/ClaudeNotch" --install-hooks 2>&1 | sed 's/^/  /'
fi

# --- go ----------------------------------------------------------------------

open "$APP_DIR" || true

cat <<'DONE'

  Done. The notch lights up when Claude Code is working.

  Restart any Claude Code sessions that were already running — hooks are read
  at session start.

  Right-click the notch to quit it.
  Launch at login:  System Settings → General → Login Items

DONE
