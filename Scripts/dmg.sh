#!/usr/bin/env bash
# Wrap a built Agentbar.app into a drag-to-install Agentbar.dmg.
#
# Usage:  Scripts/dmg.sh [path/to/Agentbar.app]   (defaults to dist/Agentbar.app)
# Output: dist/Agentbar.dmg
#
# Note: this only packages the .app — it does not sign or notarize. For a
# Gatekeeper-clean download, build the app via Scripts/release.sh first
# (Developer ID + notarization), then point this at dist/Agentbar.app.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$REPO/dist/Agentbar.app}"
DMG="$REPO/dist/Agentbar.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

[ -d "$APP" ] || { echo "ERROR: app not found: $APP (run Scripts/build.sh first)"; exit 1; }

echo "==> staging $APP"
cp -R "$APP" "$STAGE/Agentbar.app"
ln -s /Applications "$STAGE/Applications"

echo "==> building $DMG"
rm -f "$DMG"
hdiutil create -volname "Agentbar" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

echo "==> done: $DMG"
hdiutil verify "$DMG" >/dev/null && echo "==> verified"
