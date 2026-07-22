#!/bin/bash
#
# Cut a release: build universal, zip, checksum, publish to GitHub.
#
#   ./release.sh v0.1.0
#
# The zip is what install.sh downloads, and the .sha256 beside it is what install.sh verifies
# against — so both assets have to be uploaded together or the installer refuses to proceed.
#
set -euo pipefail
cd "$(dirname "$0")"

TAG="${1:-}"
[ -n "$TAG" ] || { echo "usage: ./release.sh vX.Y.Z" >&2; exit 1; }
case "$TAG" in v*) ;; *) echo "tag should look like v0.1.0" >&2; exit 1;; esac

command -v gh >/dev/null || { echo "gh CLI required" >&2; exit 1; }

echo "==> Building universal"
# The tag is the only place a version number is written down; build.sh stamps it into Info.plist.
UNIVERSAL=1 VERSION="${TAG#v}" ./build.sh >/dev/null
ARCHS="$(lipo -archs ClaudeNotch.app/Contents/MacOS/ClaudeNotch)"
case "$ARCHS" in
  *arm64*x86_64*|*x86_64*arm64*) echo "    $ARCHS" ;;
  *) echo "refusing to ship a single-architecture build ($ARCHS)" >&2; exit 1 ;;
esac

echo "==> Self-test"
./ClaudeNotch.app/Contents/MacOS/ClaudeNotch --self-test | tail -1

echo "==> Packaging"
rm -rf dist && mkdir -p dist
# ditto, not zip: it preserves the bundle's symlinks, resource forks and signature. A plain `zip`
# can quietly break the code signature, and then the app won't launch at all.
ditto -c -k --sequesterRsrc --keepParent ClaudeNotch.app dist/ClaudeNotch.zip
( cd dist && shasum -a 256 ClaudeNotch.zip > ClaudeNotch.zip.sha256 )
echo "    $(cd dist && cat ClaudeNotch.zip.sha256)"
echo "    $(du -h dist/ClaudeNotch.zip | cut -f1)"

echo "==> Verifying the packaged app still runs"
rm -rf dist/verify && mkdir -p dist/verify
ditto -x -k dist/ClaudeNotch.zip dist/verify
dist/verify/ClaudeNotch.app/Contents/MacOS/ClaudeNotch --self-test | tail -1
codesign -v dist/verify/ClaudeNotch.app 2>&1 && echo "    signature intact"

echo "==> Publishing $TAG"
gh release create "$TAG" \
  dist/ClaudeNotch.zip dist/ClaudeNotch.zip.sha256 \
  --title "Claude Notch $TAG" \
  --notes "$(cat <<NOTES
Install:

\`\`\`sh
curl -fsSL https://raw.githubusercontent.com/MasterYoav/claude-notch/main/install.sh | sh
\`\`\`

Universal (Apple Silicon + Intel), macOS 14+.

**This build is ad-hoc signed, not notarized.** macOS will refuse to open it after download, so the
installer strips the quarantine flag — a Gatekeeper bypass you're accepting on the basis of readable
source rather than an Apple signature. Build it yourself if you'd rather not: \`./build.sh\`.

The installer adds hooks to \`~/.claude/settings.json\` after taking a timestamped backup, leaves any
other hooks alone, and can be undone with \`--uninstall-hooks\`.
NOTES
)"

echo
echo "Done. Install with:"
echo "  curl -fsSL https://raw.githubusercontent.com/MasterYoav/claude-notch/main/install.sh | sh"
