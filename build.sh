#!/bin/bash
# Build ClaudeNotch.app. SwiftPM makes the binary; this wraps it in the bundle macOS needs for an
# agent app (LSUIElement) and ad-hoc signs it so the Automation permission grant STICKS — an unsigned
# binary gets a new identity on every rebuild and macOS re-asks every single time.
set -euo pipefail
cd "$(dirname "$0")"

APP="ClaudeNotch.app"
CONFIG="${1:-release}"

swift build -c "$CONFIG"
BIN=".build/$CONFIG/ClaudeNotch"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/ClaudeNotch"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>Claude Notch</string>
    <key>CFBundleIdentifier</key>        <string>dev.claudenotch.app</string>
    <key>CFBundleExecutable</key>        <string>ClaudeNotch</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
    <!-- Agent app: no Dock icon, no menu bar. The notch is the whole UI. -->
    <key>LSUIElement</key>               <true/>
    <!-- Shown in the Automation prompt when we script iTerm2 / Terminal to deliver a message. -->
    <key>NSAppleEventsUsageDescription</key>
    <string>Claude Notch needs to control your terminal to send messages to the Claude Code session running in it.</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" 2>/dev/null \
  || echo "warning: ad-hoc signing failed — macOS will re-ask for Automation permission after each build"

echo "built $APP"
echo "  install hooks:  ./$APP/Contents/MacOS/ClaudeNotch --install-hooks"
echo "  run:            open $APP"
