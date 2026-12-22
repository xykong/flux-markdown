#!/bin/bash
set -euo pipefail

APP_NAME="FluxMarkdown"
APP_BUNDLE="${APP_NAME}.app"
DMG_NAME="FluxMarkdown.dmg"
OUTPUT_DIR="build/artifacts"
TMP_DIR=""
TMP_BUILD_DIR=""
TMP_DMG=""

cleanup() {
    if [ -n "$TMP_DMG" ] && [ -f "$TMP_DMG" ]; then
        rm -f "$TMP_DMG"
    fi
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
    if [ -n "$TMP_BUILD_DIR" ] && [ -d "$TMP_BUILD_DIR" ]; then
        rm -rf "$TMP_BUILD_DIR"
    fi
}
trap cleanup EXIT

if [ -n "${LOCAL_DEPLOYMENT_TARGET:-}" ]; then
    echo "❌ Refusing to package a DMG with LOCAL_DEPLOYMENT_TARGET=${LOCAL_DEPLOYMENT_TARGET} set." >&2
    exit 1
fi

echo "🚀 Starting DMG creation for ${APP_NAME}..."

# 1. Ensure a fresh Release build into an isolated invocation-private output directory so
# ambient CONFIGURATION=Debug or stale DerivedData Release bundles can never leak in (B9-07).
echo "📦 Building application..."
EXPECTED_VERSION="$(tr -d '[:space:]' < .version 2>/dev/null || true)"
APP_PATH="${RELEASE_APP_PATH:-}"
if [ -z "$APP_PATH" ]; then
    HOST_ARCH="$(uname -m)"
    TMP_BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/flux-dmg-build.XXXXXX")
    make check_toolchain generate
    xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Release \
        -destination "platform=macOS,arch=${HOST_ARCH}" \
        CONFIGURATION_BUILD_DIR="$TMP_BUILD_DIR" \
        build -quiet
    APP_PATH="$TMP_BUILD_DIR/${APP_BUNDLE}"
fi

# 2. Validate the exact built app
[ -d "$APP_PATH" ] || { echo "Missing release application: $APP_PATH" >&2; exit 1; }
actual_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist")
[ "$actual_version" = "$EXPECTED_VERSION" ] || { echo 'Release application version mismatch' >&2; exit 1; }
if /usr/libexec/PlistBuddy -c 'Print :FMDisplayVersion' "$APP_PATH/Contents/Info.plist" >/dev/null 2>&1; then
    echo 'Refusing to package a development acceptance application' >&2; exit 1
fi
./scripts/verify-release-entitlements.sh --expected-version "$EXPECTED_VERSION" "$APP_PATH"

echo "✅ Found app at: $APP_PATH"

# 3. Create artifacts directory
mkdir -p "$OUTPUT_DIR"

# 4. Prepare temporary folder
TMP_DIR=$(mktemp -d)
echo "📂 Preparing DMG content in $TMP_DIR..."
cp -R "$APP_PATH" "$TMP_DIR/"
cp scripts/install-flux-markdown.sh "$TMP_DIR/install-flux-markdown.sh"
chmod +x "$TMP_DIR/install-flux-markdown.sh"
# 4.5. Pre-seed the background directory with Retina asset for Finder
mkdir -p "$TMP_DIR/.background"
cp assets/dmg/background@2x.png "$TMP_DIR/.background/background@2x.png"

# 5. Create DMG into a staging path, verify it, then atomically replace OUTPUT_DIR/DMG_NAME.
echo "💿 Creating styled DMG using create-dmg..."
TMP_DMG="$OUTPUT_DIR/.${DMG_NAME}.staging.$$.dmg"
rm -f "$TMP_DMG"

# Volume name must change to bypass Finder cache for the layout
VOLUME_NAME="Install ${APP_NAME}"
create-dmg \
  --volname "${VOLUME_NAME}" \
  --background "assets/dmg/background.tiff" \
  --window-pos 200 120 \
  --window-size 660 468 \
  --icon-size 100 \
  --icon "${APP_BUNDLE}" 180 220 \
  --app-drop-link 480 220 \
  --icon ".background" 120 120 \
  "$TMP_DMG" \
  "$TMP_DIR/"

echo "🔐 Verifying release entitlements on staged DMG..."
./scripts/verify-release-entitlements.sh --expected-version "$EXPECTED_VERSION" "$TMP_DMG"
mv -f "$TMP_DMG" "$OUTPUT_DIR/$DMG_NAME"
TMP_DMG=""

echo ""
echo "✅ DMG created successfully at: $OUTPUT_DIR/$DMG_NAME"
echo ""
