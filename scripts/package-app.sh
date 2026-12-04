#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="VoxKey"
APP_DIR="$ROOT_DIR/dist/$APP_NAME.app"
BUILD_ARTIFACT_DIR="$ROOT_DIR/builds/latest"
BUILD_ARTIFACT_ZIP="$BUILD_ARTIFACT_DIR/$APP_NAME.app.zip"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

cd "$ROOT_DIR"

if swift build -c release --arch arm64 --arch x86_64; then
    # Ask SwiftPM: the universal output folder moved between toolchains, and a hard-coded
    # path silently picks up a stale build.
    BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
    BINARY_PATH="$BIN_DIR/$APP_NAME"
else
    echo "Universal build failed; falling back to host-architecture release build." >&2
    swift build -c release
    BIN_DIR="$(swift build -c release --show-bin-path)"
    BINARY_PATH="$BIN_DIR/$APP_NAME"
fi

if [[ ! -f "$BINARY_PATH" ]]; then
    echo "Could not find built binary at $BINARY_PATH" >&2
    exit 1
fi

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BINARY_PATH" "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/Packaging/Info.plist" "$CONTENTS_DIR/Info.plist"
if [[ -f "$ROOT_DIR/Packaging/VoxKey.icns" ]]; then
    cp "$ROOT_DIR/Packaging/VoxKey.icns" "$RESOURCES_DIR/VoxKey.icns"
fi
chmod +x "$MACOS_DIR/$APP_NAME"

# Embed the whisper.cpp framework (binary target) — the executable looks for it on the
# @executable_path/../lib rpath.
PRODUCTS_DIR="$(dirname "$BINARY_PATH")"
LIB_DIR="$CONTENTS_DIR/lib"
if [[ -d "$PRODUCTS_DIR/whisper.framework" ]]; then
    mkdir -p "$LIB_DIR"
    cp -R "$PRODUCTS_DIR/whisper.framework" "$LIB_DIR/"
    # Newer SwiftPM universal builds only emit @loader_path, so add the rpath ourselves
    # (before signing); without it dyld can't find whisper.framework and the app dies at launch.
    if ! otool -l "$MACOS_DIR/$APP_NAME" | grep -q "@executable_path/../lib"; then
        install_name_tool -add_rpath "@executable_path/../lib" "$MACOS_DIR/$APP_NAME"
    fi
fi

# Sparkle (self-updates) lives in Contents/Frameworks. Its XPC services are only needed by sandboxed
# apps, and Sparkle's documentation allows removing them otherwise.
if [[ -d "$PRODUCTS_DIR/Sparkle.framework" ]]; then
    mkdir -p "$CONTENTS_DIR/Frameworks"
    ditto "$PRODUCTS_DIR/Sparkle.framework" "$CONTENTS_DIR/Frameworks/Sparkle.framework"
    rm -rf "$CONTENTS_DIR/Frameworks/Sparkle.framework/Versions/B/XPCServices" \
        "$CONTENTS_DIR/Frameworks/Sparkle.framework/XPCServices"
    if ! otool -l "$MACOS_DIR/$APP_NAME" | grep -q "@executable_path/../Frameworks"; then
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$MACOS_DIR/$APP_NAME"
    fi
fi

# SwiftPM also adds the Xcode toolchain's Swift folder as an rpath, searched before ../lib. Gatekeeper
# rejects a downloaded app that may load libraries from outside its bundle ("Move to Bin"), so drop it.
otool -l "$MACOS_DIR/$APP_NAME" | awk '/LC_RPATH/{getline; getline; print $2}' | sort -u |
    { grep '^/Applications/Xcode' || true; } | while read -r rpath; do
        install_name_tool -delete_rpath "$rpath" "$MACOS_DIR/$APP_NAME"
    done

if [[ -d "$BIN_DIR/VoxKey_VoxKey.bundle" ]]; then
    cp -R "$BIN_DIR/VoxKey_VoxKey.bundle" "$RESOURCES_DIR/"
elif [[ -d "$BIN_DIR/VoxKey_VoxKey.resources" ]]; then
    cp -R "$BIN_DIR/VoxKey_VoxKey.resources/." "$RESOURCES_DIR/"
fi

if command -v codesign >/dev/null 2>&1; then
    SIGN_IDENTITY="${CODE_SIGN_IDENTITY:-}"
    # Developer ID first: the one identity that is the same on every Mac and in every release,
    # so local and released builds share their permission grants.
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="$(
            security find-identity -v -p codesigning |
                sed -n 's/.*"\(Developer ID Application:.*\)".*/\1/p' |
                head -n 1
        )"
    fi
    # Otherwise prefer the local self-signed certificate (scripts/setup-signing.sh): it never changes, so
    # the Accessibility grant survives rebuilds. Apple Development certificates expire yearly.
    LOCAL_SIGN_NAME="${LOCAL_SIGN_NAME:-Local Code Signing}"
    if [[ -z "$SIGN_IDENTITY" ]] && security find-certificate -c "$LOCAL_SIGN_NAME" >/dev/null 2>&1; then
        SIGN_IDENTITY="$LOCAL_SIGN_NAME"
    fi
    if [[ -z "$SIGN_IDENTITY" ]] && command -v security >/dev/null 2>&1; then
        SIGN_IDENTITY="$(
            security find-identity -v -p codesigning |
                sed -n 's/.*"\(Apple Development:.*\)".*/\1/p' |
                head -n 1
        )"
    fi
    SIGN_IDENTITY="${SIGN_IDENTITY:--}"
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        echo "WARNING: no signing certificate found, signing ad-hoc. macOS will drop the" >&2
        echo "Accessibility grant on every rebuild. Run ./scripts/setup-signing.sh once." >&2
    fi
    echo "Signing with: $SIGN_IDENTITY"
    "$ROOT_DIR/scripts/sign-app.sh" "$APP_DIR" "$SIGN_IDENTITY" "$ROOT_DIR/Packaging/VoxKey.entitlements"
fi

mkdir -p "$BUILD_ARTIFACT_DIR"
rm -f "$BUILD_ARTIFACT_ZIP"
(
    cd "$ROOT_DIR/dist"
    zip -qry -X "$BUILD_ARTIFACT_ZIP" "$APP_NAME.app"
)

echo "Packaged $APP_DIR"
echo "Wrote $BUILD_ARTIFACT_ZIP"
