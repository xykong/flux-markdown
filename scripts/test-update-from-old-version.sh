#!/bin/bash
# Isolated Old-Version Sparkle Smoke Test
# Downloads and verifies an older release into a disposable directory; NEVER modifies /Applications/FluxMarkdown.app.
set -euo pipefail

# Default to a verified post-rename FluxMarkdown release (FluxMarkdown.dmg / FluxMarkdown.app).
# Pre-rename releases (< 1.13.156, e.g. 1.6.96) automatically map to MarkdownPreviewEnhanced.dmg /
# "Markdown Preview Enhanced.app" unless overridden with --asset-name / --bundle-name.
OLD_VERSION="1.44.761"
EXPECTED_SHA256=""
ASSET_NAME_OVERRIDE=""
BUNDLE_NAME_OVERRIDE=""
LOCAL_DMG_PATH=""
PRINT_METADATA_ONLY=0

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
        --asset-name)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --asset-name" >&2; exit 2; }
            ASSET_NAME_OVERRIDE="$2"
            shift 2
            ;;
        --bundle-name)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --bundle-name" >&2; exit 2; }
            BUNDLE_NAME_OVERRIDE="$2"
            shift 2
            ;;
        --local-dmg)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --local-dmg" >&2; exit 2; }
            LOCAL_DMG_PATH="$2"
            shift 2
            ;;
        --print-metadata)
            PRINT_METADATA_ONLY=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--version X.Y.Z] [--sha256 64HEX] [--asset-name FILE.dmg] [--bundle-name Name.app] [--local-dmg PATH] [--print-metadata]"
            echo "Downloads/verifies an older release DMG into a disposable temp folder without touching /Applications."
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

# Resolve package asset and bundle names across the v1.13.156 brand rename boundary.
RESOLVED_META=$(python3 - "$OLD_VERSION" "$ASSET_NAME_OVERRIDE" "$BUNDLE_NAME_OVERRIDE" <<'PY'
from __future__ import annotations

import shlex, sys

ver_str, asset_override, bundle_override = sys.argv[1:4]
parts = tuple(int(p) for p in ver_str.split('.'))
rename_boundary = (1, 13, 156)

if parts < rename_boundary:
    default_asset = "MarkdownPreviewEnhanced.dmg"
    default_bundle = "Markdown Preview Enhanced.app"
else:
    default_asset = "FluxMarkdown.dmg"
    default_bundle = "FluxMarkdown.app"

asset = asset_override or default_asset
bundle = bundle_override or default_bundle
url = f"https://github.com/xykong/flux-markdown/releases/download/v{ver_str}/{asset}"
print(f"ASSET_NAME={shlex.quote(asset)}")
print(f"BUNDLE_NAME={shlex.quote(bundle)}")
print(f"OLD_DMG_URL={shlex.quote(url)}")
PY
)
eval "$RESOLVED_META"

if [ "$PRINT_METADATA_ONLY" -eq 1 ]; then
    printf 'version=%s\nasset=%s\nbundle=%s\nurl=%s\n' "$OLD_VERSION" "$ASSET_NAME" "$BUNDLE_NAME" "$OLD_DMG_URL"
    exit 0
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

OLD_DMG="$WORK_DIR/${OLD_VERSION}-${ASSET_NAME}"

echo "🧪 Isolated Old-Version Sparkle Smoke Fixture (v$OLD_VERSION)"
echo "   Disposable directory: $WORK_DIR"
echo "   Expected package:     $ASSET_NAME -> $BUNDLE_NAME"
echo "   Note: /Applications/FluxMarkdown.app is NOT touched."
echo ""
if [ -n "$LOCAL_DMG_PATH" ]; then
    [ -f "$LOCAL_DMG_PATH" ] || { echo "❌ Local DMG not found: $LOCAL_DMG_PATH" >&2; exit 2; }
    echo "📦 Using local DMG fixture: $LOCAL_DMG_PATH"
    cp "$LOCAL_DMG_PATH" "$OLD_DMG"
else
    echo "📦 Downloading $OLD_DMG_URL ..."
    curl -fsSL "$OLD_DMG_URL" -o "$OLD_DMG"
fi

ACTUAL_SHA256=$(shasum -a 256 "$OLD_DMG" | awk '{print $1}')
echo "   SHA-256: $ACTUAL_SHA256"
if [ -n "$EXPECTED_SHA256" ] && [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    echo "❌ Downloaded DMG SHA-256 ($ACTUAL_SHA256) does not match expected ($EXPECTED_SHA256)" >&2
    exit 1
fi

mkdir -p "$MOUNT_DIR"
hdiutil attach "$OLD_DMG" -mountpoint "$MOUNT_DIR" -nobrowse -readonly -quiet
MOUNTED_APP="$MOUNT_DIR/$BUNDLE_NAME"
[ -d "$MOUNTED_APP" ] && [ -f "$MOUNTED_APP/Contents/Info.plist" ] || {
    echo "❌ Mounted DMG does not contain $BUNDLE_NAME" >&2
    exit 1
}

ACTUAL_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
ACTUAL_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$ACTUAL_ID" != "com.xykong.Markdown" ] || [ "$ACTUAL_VER" != "$OLD_VERSION" ]; then
    echo "❌ Mounted bundle mismatch (id='$ACTUAL_ID', version='$ACTUAL_VER', expected com.xykong.Markdown / $OLD_VERSION)" >&2
    exit 1
fi
/usr/bin/codesign --verify --deep --strict "$MOUNTED_APP"

ISOLATED_APP="$WORK_DIR/${BUNDLE_NAME%.app}-${OLD_VERSION}.app"
/usr/bin/ditto "$MOUNTED_APP" "$ISOLATED_APP"
hdiutil detach "$MOUNT_DIR" -quiet
rmdir "$MOUNT_DIR"
/usr/bin/codesign --verify --deep --strict "$ISOLATED_APP"

SUCCESS=1
echo ""
echo "✅ Verified isolated old version ready at: $ISOLATED_APP"
echo "⚠️  ACCOUNT ISOLATION WARNING (B7-36): Launching this copy keeps CFBundleIdentifier=com.xykong.Markdown"
echo "   and shares user defaults, Sparkle caches, and launchd job labels with the installed app."
echo "   Only launch inside a dedicated test macOS user account or snapshot VM."
echo "   Launch with: open '$ISOLATED_APP'"
echo "   Cleanup:     rm -rf '$WORK_DIR'"
