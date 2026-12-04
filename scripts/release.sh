#!/usr/bin/env bash
set -euo pipefail

# Build a DMG and publish it as a GitHub release.
#
# USAGE:
#   ./scripts/release.sh v0.1.0
#
# Requires the `gh` CLI, authenticated (`gh auth status`), and the Developer ID setup described in
# notarize.sh. There is no ad-hoc fallback on purpose: macOS ties permissions to the signature, so
# a release signed differently from the last one loses its users' Accessibility grant.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="VoxKey"
REPO="georgecristea/VoxKey"
cd "$ROOT_DIR"

TAG="${1:-}"
if [[ -z "$TAG" ]]; then
    echo "Usage: ./scripts/release.sh <tag>   e.g. ./scripts/release.sh v0.1.0" >&2
    exit 1
fi

# Build, sign with Developer ID, notarize, and make the DMG. Fails without the certificate.
"$ROOT_DIR/scripts/notarize.sh"

DMG="$ROOT_DIR/dist/$APP_NAME.dmg"
[[ -f "$DMG" ]] || { echo "No DMG at $DMG" >&2; exit 1; }

# Never publish a DMG whose app can't start (0.1.3 couldn't) or isn't Developer ID signed.
CHECK="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$CHECK/mnt" "$DMG" >/dev/null
trap 'hdiutil detach "$CHECK/mnt" >/dev/null 2>&1 || true; rm -rf "$CHECK"' EXIT
APP="$CHECK/mnt/$APP_NAME.app"
spctl --assess --type execute "$APP" || { echo "Gatekeeper rejects the app; not releasing." >&2; exit 1; }
# spctl accepted 0.1.6, yet a downloaded copy got "Move to Bin": Apple's distribution check also
# rejects load paths outside the bundle.
syspolicy_check distribution "$APP" || { echo "The app fails Apple's distribution check; not releasing." >&2; exit 1; }
"$APP/Contents/MacOS/$APP_NAME" --demo --snapshot "$CHECK/launch.png" &
LAUNCH=$!
for _ in $(seq 1 30); do [[ -s "$CHECK/launch.png" ]] && break; sleep 0.5; done
kill "$LAUNCH" 2>/dev/null || true
[[ -s "$CHECK/launch.png" ]] || { echo "The app in the DMG does not start; not releasing." >&2; exit 1; }

VERSION="${TAG#v}"

# Self-update: the stapled app as a zip, plus the feed the installed apps read from
# releases/latest/download/appcast.xml.
UPDATE_ZIP="$ROOT_DIR/dist/$APP_NAME-$VERSION.zip"
rm -f "$UPDATE_ZIP"
ditto -c -k --keepParent "$ROOT_DIR/dist/$APP_NAME.app" "$UPDATE_ZIP"
"$ROOT_DIR/scripts/make-appcast.sh" "$UPDATE_ZIP" \
    "https://github.com/$REPO/releases/download/$TAG/$APP_NAME-$VERSION.zip"
NOTES="$(cat <<EOF
**Install:** download **$APP_NAME.dmg**, open it, and drag $APP_NAME into Applications.

On first run, grant **Microphone** and **Accessibility** when asked: VoxKey needs them to hear
you and to paste the text.
EOF
)"

gh release create "$TAG" "$DMG" "$UPDATE_ZIP" "$ROOT_DIR/dist/appcast.xml" \
    --repo "$REPO" \
    --title "$APP_NAME $VERSION" \
    --notes "$NOTES" \
    --latest

echo "✅ Released $TAG → https://github.com/$REPO/releases/tag/$TAG"
