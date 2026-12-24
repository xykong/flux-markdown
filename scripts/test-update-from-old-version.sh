#!/bin/bash
# Isolated Old-Version Sparkle Smoke Test
# Downloads and verifies an older release into a disposable directory; NEVER modifies /Applications/FluxMarkdown.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$SCRIPT_DIR/release-repo-guard.sh" ]; then
    # shellcheck source=scripts/release-repo-guard.sh
    source "$SCRIPT_DIR/release-repo-guard.sh"
else
    detach_dmg_mount_verified() {
        local mount_point="$1" attempt=1
        [ -n "$mount_point" ] && [ -d "$mount_point" ] || return 0
        while [ "$attempt" -le 5 ]; do
            if hdiutil detach "$mount_point" -quiet >/dev/null 2>&1; then
                rmdir "$mount_point" 2>/dev/null || true
                return 0
            fi
            sleep 0.4
            attempt=$((attempt + 1))
        done
        if hdiutil detach -force "$mount_point" -quiet >/dev/null 2>&1; then
            rmdir "$mount_point" 2>/dev/null || true
            return 0
        fi
        echo "⚠️  Failed to detach DMG mount: $mount_point" >&2
        return 1
    }
fi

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
# B28-08: Validate --asset-name and --bundle-name strictly as single filenames (no `/`, `\`, `.`,
# `..`, or NUL/control characters) and percent-encode the asset segment ONCE in the download URL
# while keeping the literal filename locally!
RESOLVED_META=$(python3 - "$OLD_VERSION" "$ASSET_NAME_OVERRIDE" "$BUNDLE_NAME_OVERRIDE" <<'PY'
from __future__ import annotations

import shlex, sys, urllib.parse

ver_str, asset_override, bundle_override = sys.argv[1:4]
parts = tuple(int(p) for p in ver_str.split('.'))
rename_boundary = (1, 13, 156)

if parts < rename_boundary:
    default_asset = "MarkdownPreviewEnhanced.dmg"
    default_bundle = "Markdown Preview Enhanced.app"
else:
    default_asset = "FluxMarkdown.dmg"
    default_bundle = "FluxMarkdown.app"

def _validate_single_filename(name: str, flag: str) -> str:
    if (
        not name
        or name in (".", "..")
        or "/" in name
        or "\\" in name
        or "\x00" in name
        or any(ord(ch) < 32 or ord(ch) == 127 for ch in name)
    ):
        sys.stderr.write(f"❌ Invalid {flag} {name!r}: expected a single filename without path separators or control characters.\n")
        raise SystemExit(2)
    return name

asset = _validate_single_filename(asset_override or default_asset, "--asset-name")
bundle = _validate_single_filename(bundle_override or default_bundle, "--bundle-name")
encoded_asset = urllib.parse.quote(asset, safe='')
url = f"https://github.com/xykong/flux-markdown/releases/download/v{ver_str}/{encoded_asset}"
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

CONNECT_TIMEOUT="${FLUX_OLD_VERSION_CONNECT_TIMEOUT:-30}"
MAX_TIME="${FLUX_OLD_VERSION_MAX_TIME:-300}"
ATTACH_TIMEOUT="${FLUX_OLD_VERSION_ATTACH_TIMEOUT:-${FLUX_HDIUTIL_CMD_TIMEOUT:-60}}"

# B29-28: Validate all timeout parameters BEFORE allocating WORK_DIR with mktemp so invalid
# invocations fail cleanly without leaking temporary directories!
python3 - "$CONNECT_TIMEOUT" "$MAX_TIME" "$ATTACH_TIMEOUT" <<'PY_VAL_TO'
import math, sys
for name, raw in (
    ("FLUX_OLD_VERSION_CONNECT_TIMEOUT", sys.argv[1]),
    ("FLUX_OLD_VERSION_MAX_TIME", sys.argv[2]),
    ("FLUX_OLD_VERSION_ATTACH_TIMEOUT", sys.argv[3]),
):
    try:
        v = float(raw)
    except ValueError:
        sys.exit(f"❌ Invalid {name}={raw!r}: expected finite positive number <= 3600")
    if not (math.isfinite(v) and 0 < v <= 3600):
        sys.exit(f"❌ Invalid {name}={raw!r}: expected finite positive number <= 3600")
PY_VAL_TO

WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-old-version-test.XXXXXX")
MOUNT_DIR="$WORK_DIR/mount"
MOUNT_ATTEMPTED=0
ATTACHED_DMG_DEV_SAVED=""
SUCCESS=0

cleanup() {
    local code=$?
    local detach_ok=true
    # B18-10 & B24-12: Always reconcile attachment state whenever MOUNT_ATTEMPTED=1, and NEVER
    # discard WORK_DIR if an earlier hdiutil process group remained unresolved (rc=125)!
    if [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        detach_ok=false
    elif [ "$MOUNT_ATTEMPTED" -eq 1 ]; then
        if detach_dmg_mount_verified "$MOUNT_DIR" "${OLD_DMG:-}" "${ATTACHED_DMG_DEV_SAVED:-}"; then
            MOUNT_ATTEMPTED=0
            ATTACHED_DMG_DEV_SAVED=""
        else
            detach_ok=false
        fi
    fi
    # Never delete WORK_DIR while MOUNT_DIR or an attached disk device remains active (B11-09, B18-10, B24-12).
    if [ "$SUCCESS" -ne 1 ] && [ "$detach_ok" = true ] && [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -ne 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    elif [ "$detach_ok" != true ] && [ -d "$WORK_DIR" ]; then
        echo "⚠️  Retaining $WORK_DIR while mount/device (${ATTACHED_DMG_DEV_SAVED:-$MOUNT_DIR}) remains active or unresolved." >&2
        echo "   Detach and clean up manually:" >&2
        printf '   hdiutil detach -force %q && rm -rf %q\n' "${ATTACHED_DMG_DEV_SAVED:-$MOUNT_DIR}" "$WORK_DIR" >&2
        if [ "$code" -eq 0 ]; then
            code=125
        fi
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
    echo "📦 Downloading $OLD_DMG_URL (connect-timeout=${CONNECT_TIMEOUT}s, max-time=${MAX_TIME}s) ..."
    curl -fsSL --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" "$OLD_DMG_URL" -o "$OLD_DMG"
fi

ACTUAL_SHA256=$(shasum -a 256 "$OLD_DMG" | awk '{print $1}')
echo "   SHA-256: $ACTUAL_SHA256"
if [ -n "$EXPECTED_SHA256" ] && [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
    echo "❌ Downloaded DMG SHA-256 ($ACTUAL_SHA256) does not match expected ($EXPECTED_SHA256)" >&2
    exit 1
fi

mkdir -p "$MOUNT_DIR"
# Record mount attempt BEFORE bounded hdiutil attach so timeout/failure/interrupt ALWAYS reconciles
# by mount path, backing image, and captured dev-entry (B13-19, B18-10).
MOUNT_ATTEMPTED=1
ATTACH_RC=0
attach_dmg_mount_bounded "$OLD_DMG" "$MOUNT_DIR" "$ATTACH_TIMEOUT" || ATTACH_RC=$?
ATTACHED_DMG_DEV_SAVED="${ATTACHED_DMG_DEV:-}"
if [ "$ATTACH_RC" -ne 0 ]; then
    if [ "$ATTACH_RC" -eq 124 ]; then
        echo "❌ Timed out attaching DMG $OLD_DMG after ${ATTACH_TIMEOUT}s." >&2
    else
        echo "❌ Failed to attach DMG $OLD_DMG (rc=$ATTACH_RC)." >&2
    fi
    exit "$ATTACH_RC"
fi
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
DETACH_RC=0
detach_dmg_mount_verified "$MOUNT_DIR" "$OLD_DMG" "$ATTACHED_DMG_DEV_SAVED" || DETACH_RC=$?
if [ "$DETACH_RC" -ne 0 ]; then
    echo "❌ Failed to detach DMG mount $MOUNT_DIR (rc=$DETACH_RC); refusing to declare fixture ready." >&2
    exit "$DETACH_RC"
fi
MOUNT_ATTEMPTED=0
ATTACHED_DMG_DEV_SAVED=""
/usr/bin/codesign --verify --deep --strict "$ISOLATED_APP"

SUCCESS=1
echo ""
echo "✅ Verified isolated old version ready at: $ISOLATED_APP"
echo "⚠️  ACCOUNT ISOLATION WARNING (B7-36): Launching this copy keeps CFBundleIdentifier=com.xykong.Markdown"
echo "   and shares user defaults, Sparkle caches, and launchd job labels with the installed app."
echo "   Only launch inside a dedicated test macOS user account or snapshot VM."
printf '   Launch with: open %q\n' "$ISOLATED_APP"
printf '   Cleanup:     rm -rf %q\n' "$WORK_DIR"
