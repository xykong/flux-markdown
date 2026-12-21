#!/bin/bash
# Isolated Old-Version Sparkle Smoke Test
# Downloads and verifies an older release into a disposable directory; NEVER modifies /Applications/FluxMarkdown.app.
set -euo pipefail

OLD_VERSION="1.6.96"
EXPECTED_SHA256=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --version" >&2; exit 2; }
            OLD_VERSION="$2"
            shift 2
            ;;
        --sha256)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --sha256" >&2; exit 2; }
            EXPECTED_SHA256="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--version X.Y.Z] [--sha256 64HEX]"
            echo "Downloads an older release DMG into a disposable temp folder without touching /Applications."
            exit 0
            ;;
        *)
            echo "❌ Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if ! [[ "$OLD_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Invalid version: '$OLD_VERSION'" >&2
    exit 2
fi
if [ -n "$EXPECTED_SHA256" ] && ! [[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "❌ Invalid SHA-256 digest: '$EXPECTED_SHA256'" >&2
    exit 2
fi

WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-old-version-test.XXXXXX")
MOUNT_DIR="$WORK_DIR/mount"
SUCCESS=0

cleanup() {
    local code=$?
    if [ -d "$MOUNT_DIR" ]; then
        hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
        rmdir "$MOUNT_DIR" >/dev/null 2>&1 || true
    fi
    if [ "$SUCCESS" -ne 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    exit "$code"
}
trap cleanup EXIT

OLD_DMG_URL="https://github.com/xykong/flux-markdown/releases/download/v${OLD_VERSION}/FluxMarkdown.dmg"
OLD_DMG="$WORK_DIR/FluxMarkdown-${OLD_VERSION}.dmg"

echo "🧪 Isolated Old-Version Sparkle Smoke Fixture (v$OLD_VERSION)"
echo "   Disposable directory: $WORK_DIR"
echo "   Note: /Applications/FluxMarkdown.app is NOT touched."
echo ""
echo "📦 Downloading $OLD_DMG_URL ..."
curl -fsSL "$OLD_DMG_URL" -o "$OLD_DMG"

ACTUAL_SHA256=$(shasum -a 256 "$OLD_DMG" | awk '{print $1}')
echo "   SHA-256: $ACTUAL_SHA256"
if [ -n "$EXPECTED_SHA256" ] && [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    echo "❌ Downloaded DMG SHA-256 ($ACTUAL_SHA256) does not match expected ($EXPECTED_SHA256)" >&2
    exit 1
fi

mkdir -p "$MOUNT_DIR"
hdiutil attach "$OLD_DMG" -mountpoint "$MOUNT_DIR" -nobrowse -readonly -quiet
MOUNTED_APP="$MOUNT_DIR/FluxMarkdown.app"
[ -d "$MOUNTED_APP" ] && [ -f "$MOUNTED_APP/Contents/Info.plist" ] || {
    echo "❌ Mounted DMG does not contain FluxMarkdown.app" >&2
    exit 1
}

ACTUAL_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
ACTUAL_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$ACTUAL_ID" != "com.xykong.Markdown" ] || [ "$ACTUAL_VER" != "$OLD_VERSION" ]; then
    echo "❌ Mounted bundle mismatch (id='$ACTUAL_ID', version='$ACTUAL_VER', expected com.xykong.Markdown / $OLD_VERSION)" >&2
    exit 1
fi
/usr/bin/codesign --verify --deep --strict "$MOUNTED_APP"

ISOLATED_APP="$WORK_DIR/FluxMarkdown-${OLD_VERSION}.app"
/usr/bin/ditto "$MOUNTED_APP" "$ISOLATED_APP"
hdiutil detach "$MOUNT_DIR" -quiet
rmdir "$MOUNT_DIR"
/usr/bin/codesign --verify --deep --strict "$ISOLATED_APP"

SUCCESS=1
echo ""
echo "✅ Verified isolated old version ready at: $ISOLATED_APP"
echo "   Launch with: open '$ISOLATED_APP'"
echo "   Cleanup:     rm -rf '$WORK_DIR'"
