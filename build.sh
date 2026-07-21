#!/bin/bash
# Build ClaudeNotch.app. SwiftPM makes the binary; this wraps it in the bundle macOS needs for an
# agent app (LSUIElement) and ad-hoc signs it so the Automation permission grant STICKS — an unsigned
# binary gets a new identity on every rebuild and macOS re-asks every single time.
set -euo pipefail
cd "$(dirname "$0")"

APP="ClaudeNotch.app"
CONFIG="${1:-release}"

# UNIVERSAL=1 builds a fat binary for release — a curl-installed app has to run on Intel Macs too,
# and the default build is whatever the build machine happens to be.
if [ "${UNIVERSAL:-0}" = "1" ]; then
  swift build -c "$CONFIG" --arch arm64 --arch x86_64
  BIN=".build/apple/Products/$(echo "$CONFIG" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')/ClaudeNotch"
else
  swift build -c "$CONFIG"
  BIN=".build/$CONFIG/ClaudeNotch"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ClaudeNotch"

# Icon. ClaudeNotch.icon is an Icon Composer document (icon.json + layered assets), which has to be
# COMPILED — copying it in does nothing. actool emits both a modern Assets.car and a legacy .icns,
# so the icon still resolves on systems older than the one it was authored for.
#
# ⚠️ Two things actool is fussy about, both found by it silently emitting nothing:
#   · the .icon must be passed DIRECTLY, not placed inside an .xcassets;
#   · --minimum-deployment-target must be 26.0 (where .icon exists), regardless of the app's own
#     LSMinimumSystemVersion. Below that it compiles "successfully" and produces no files at all.
ICON_NAME=""
if [ -d "ClaudeNotch.icon" ]; then
  if xcrun actool ClaudeNotch.icon \
        --compile "$APP/Contents/Resources" \
        --app-icon ClaudeNotch \
        --output-partial-info-plist /tmp/claude-notch-icon.plist \
        --platform macosx --minimum-deployment-target 26.0 \
        --target-device mac >/dev/null 2>&1 \
     && [ -f "$APP/Contents/Resources/ClaudeNotch.icns" ]; then
    ICON_NAME="ClaudeNotch"
    echo "icon: compiled ClaudeNotch.icon"
  else
    echo "warning: ClaudeNotch.icon failed to compile — building without an icon"
  fi
fi

ICON_KEYS=""
if [ -n "$ICON_NAME" ]; then
  # CFBundleIconFile picks up the .icns; CFBundleIconName the Assets.car entry.
  ICON_KEYS="    <key>CFBundleIconFile</key>          <string>$ICON_NAME</string>
    <key>CFBundleIconName</key>          <string>$ICON_NAME</string>"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>Claude Notch</string>
    <key>CFBundleIdentifier</key>        <string>dev.claudenotch.app</string>
    <key>CFBundleExecutable</key>        <string>ClaudeNotch</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION:-0.0.0-dev}</string>
    <key>LSMinimumSystemVersion</key>    <string>14.0</string>
$ICON_KEYS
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
