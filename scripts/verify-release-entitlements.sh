#!/bin/bash
set -euo pipefail

ALLOW_HOST_ARCH=0
EXPECTED_VERSION="${EXPECTED_VERSION:-}"
TARGET_PATH=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --expected-version)
            [ "$#" -ge 2 ] || { echo "Missing value for --expected-version" >&2; exit 2; }
            EXPECTED_VERSION="$2"
            shift 2
            ;;
        --allow-host-arch)
            ALLOW_HOST_ARCH=1
            shift
            ;;
        *)
            if [ -z "$TARGET_PATH" ]; then
                TARGET_PATH="$1"
                shift
            else
                echo "Usage: $0 [--expected-version X.Y.Z] [--allow-host-arch] [APP_OR_DMG]" >&2
                exit 2
            fi
            ;;
    esac
done

TARGET_PATH="${TARGET_PATH:-build/artifacts/FluxMarkdown.dmg}"
APP_NAME="FluxMarkdown.app"
APPEX_RELATIVE_PATH="Contents/PlugIns/MarkdownPreview.appex"
LAUNCHER_RELATIVE_PATH="$APPEX_RELATIVE_PATH/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
REQUIRED_ENTITLEMENT="com.apple.security.app-sandbox"
FORBIDDEN_RELEASE_ENTITLEMENTS=(
    "com.apple.security.get-task-allow"
    "com.apple.security.temporary-exception.files.absolute-path.read-only"
)

cleanup_mount=""

fail() {
    echo "❌ $1" >&2
    exit 1
}

cleanup() {
    if [ -n "$cleanup_mount" ] && [ -d "$cleanup_mount" ]; then
        hdiutil detach "$cleanup_mount" -quiet >/dev/null 2>&1 || true
        rmdir "$cleanup_mount" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

if [ ! -e "$TARGET_PATH" ]; then
    fail "Release artifact not found: $TARGET_PATH"
fi

if [[ "$TARGET_PATH" == *.dmg ]]; then
    cleanup_mount=$(mktemp -d)
    echo "🔍 Mounting DMG for release bundle and entitlement verification: $TARGET_PATH"
    hdiutil attach "$TARGET_PATH" -mountpoint "$cleanup_mount" -nobrowse -readonly >/dev/null
    APP_PATH="$cleanup_mount/$APP_NAME"
else
    APP_PATH="$TARGET_PATH"
fi

APPEX_PATH="$APP_PATH/$APPEX_RELATIVE_PATH"
LAUNCHER_PATH="$APP_PATH/$LAUNCHER_RELATIVE_PATH"

[ -d "$APP_PATH" ] || fail "App bundle not found in artifact: $APP_PATH"
[ -d "$APPEX_PATH" ] || fail "QuickLook extension not found: $APPEX_PATH"
[ -d "$LAUNCHER_PATH" ] || fail "Search launch service is missing from the release extension: $LAUNCHER_PATH"

echo "🔐 Verifying bundle identifiers, versions, builds, and release flags..."
python3 - "$APP_PATH" "$APPEX_PATH" "$LAUNCHER_PATH" "$EXPECTED_VERSION" <<'PY'
import plistlib, re, sys
from pathlib import Path

app_path, appex_path, launcher_path, expected_version = sys.argv[1:5]
bundles = [
    ("FluxMarkdown.app", Path(app_path) / "Contents/Info.plist", "com.xykong.Markdown"),
    ("MarkdownPreview.appex", Path(appex_path) / "Contents/Info.plist", "com.xykong.Markdown.QuickLook"),
    ("FluxMarkdownSearchLauncher.xpc", Path(launcher_path) / "Contents/Info.plist", "com.xykong.Markdown.SearchLauncher"),
]
versions = set()
builds = set()
for label, plist_path, expected_id in bundles:
    if not plist_path.is_file():
        sys.exit(f"Missing Info.plist for {label}: {plist_path}")
    info = plistlib.loads(plist_path.read_bytes())
    bundle_id = info.get("CFBundleIdentifier")
    if bundle_id != expected_id:
        sys.exit(f"{label} CFBundleIdentifier mismatch: expected {expected_id}, got {bundle_id!r}")
    if "FMDisplayVersion" in info:
        sys.exit(f"{label} contains development FMDisplayVersion marker; refusing release validation")
    short_v = str(info.get("CFBundleShortVersionString") or "")
    build_v = str(info.get("CFBundleVersion") or "")
    if not re.fullmatch(r"\d+\.\d+\.\d+", short_v):
        sys.exit(f"{label} invalid CFBundleShortVersionString: {short_v!r}")
    expected_build = short_v.split(".")[2]
    if build_v != expected_build:
        sys.exit(f"{label} CFBundleVersion ({build_v!r}) does not match version build ({expected_build!r})")
    versions.add(short_v)
    builds.add(build_v)

if len(versions) != 1 or len(builds) != 1:
    sys.exit(f"Version/build mismatch across nested bundles: versions={sorted(versions)} builds={sorted(builds)}")
actual_version = next(iter(versions))
if expected_version and actual_version != expected_version:
    sys.exit(f"Release version mismatch: expected {expected_version}, got {actual_version}")
PY

echo "🔐 Verifying universal architectures and macOS 11.0 minimum deployment target..."
BINARIES=(
    "$APP_PATH/Contents/MacOS/FluxMarkdown"
    "$APPEX_PATH/Contents/MacOS/MarkdownPreview"
    "$LAUNCHER_PATH/Contents/MacOS/FluxMarkdownSearchLauncher"
)
if [ "$ALLOW_HOST_ARCH" -eq 1 ]; then
    REQUIRED_ARCHS=("$(uname -m)")
else
    REQUIRED_ARCHS=("arm64" "x86_64")
fi

for binary in "${BINARIES[@]}"; do
    [ -x "$binary" ] || fail "Missing executable binary: $binary"
    for arch in "${REQUIRED_ARCHS[@]}"; do
        /usr/bin/lipo "$binary" -verify_arch "$arch" || fail "Binary missing required architecture $arch: $binary"
    done
    if [ "$ALLOW_HOST_ARCH" -eq 0 ]; then
        vtool_out=$(/usr/bin/xcrun vtool -show-build "$binary")
        minos_count=$(printf '%s\n' "$vtool_out" | /usr/bin/awk '$1 == "minos" && $2 == "11.0" {n++} END {print n+0}')
        if [ "$minos_count" -ne "${#REQUIRED_ARCHS[@]}" ]; then
            fail "Binary deployment target is not macOS 11.0 across all slices ($minos_count/${#REQUIRED_ARCHS[@]}): $binary"
        fi
    fi
done

echo "🔐 Verifying app signature..."
/usr/bin/codesign --verify --strict --deep --verbose=2 "$APP_PATH"

verify_entitlements_for_arch() {
    local target_bundle="$1"
    local role="$2"
    local arch="$3"
    local raw_entitlements

    # Never swallow codesign extraction failures.
    raw_entitlements=$(/usr/bin/codesign -d --arch "$arch" --entitlements - --xml "$target_bundle" 2>/dev/null) \
        || fail "$role ($arch): failed to extract entitlements via codesign"

    for forbidden in "${FORBIDDEN_RELEASE_ENTITLEMENTS[@]}"; do
        if printf '%s\n' "$raw_entitlements" | grep -q "$forbidden"; then
            fail "$role ($arch) release entitlements must not include $forbidden"
        fi
    done

    if printf '%s\n' "$raw_entitlements" | grep -q "/Users/"; then
        fail "$role ($arch) release entitlements must not include build-machine home paths"
    fi

    if [ "$role" = "MarkdownPreview.appex" ] && ! printf '%s\n' "$raw_entitlements" | grep -q "$REQUIRED_ENTITLEMENT"; then
        fail "MarkdownPreview.appex ($arch) is missing $REQUIRED_ENTITLEMENT"
    fi

    printf '%s\n' "$raw_entitlements" | python3 - "$role" "$arch" <<'PY'
import plistlib, sys

role, arch = sys.argv[1], sys.argv[2]
raw = sys.stdin.buffer.read()
if not raw.strip():
    sys.exit(f"{role} ({arch}): empty entitlements plist")
entitlements = plistlib.loads(raw)

expected_map = {
    "FluxMarkdown.app": {
        "com.apple.security.files.user-selected.read-only": True,
        "com.apple.security.network.client": True,
        "com.apple.security.cs.allow-jit": True,
        "com.apple.security.print": True,
        "com.apple.security.files.downloads.read-write": True,
    },
    "MarkdownPreview.appex": {
        "com.apple.security.app-sandbox": True,
        "com.apple.security.files.user-selected.read-only": True,
        "com.apple.security.files.bookmarks.document-scope": True,
        "com.apple.security.temporary-exception.files.home-relative-path.read-only": ["/"],
        "com.apple.security.temporary-exception.files.home-relative-path.read-write": [
            "/Library/Application Support/FluxMarkdown/Telemetry/",
        ],
        "com.apple.security.network.client": True,
        "com.apple.security.cs.allow-jit": True,
        "com.apple.security.print": True,
        "com.apple.security.files.downloads.read-only": True,
    },
    "FluxMarkdownSearchLauncher.xpc": {
        "com.apple.security.app-sandbox": True,
        "com.apple.security.files.user-selected.read-only": True,
        "com.apple.security.network.client": True,
        "com.apple.security.temporary-exception.files.home-relative-path.read-write": [
            "/Library/Application Support/FluxMarkdown/Telemetry/",
            "/Library/Application Support/FluxMarkdown/FeedbackTransfers/",
        ],
    },
}

expected = expected_map[role]
if entitlements != expected:
    missing = sorted(set(expected) - set(entitlements))
    extra = sorted(set(entitlements) - set(expected))
    diff = {
        k: (expected[k], entitlements[k])
        for k in set(expected) & set(entitlements)
        if expected[k] != entitlements[k] or type(expected[k]) is not type(entitlements[k])
    }
    sys.exit(
        f"{role} ({arch}) release entitlements differ from audited policy: "
        f"missing={missing} extra={extra} changed={diff}"
    )
PY
}

echo "🔐 Verifying exact per-architecture release entitlements for all three bundles..."
for arch in "${REQUIRED_ARCHS[@]}"; do
    verify_entitlements_for_arch "$APP_PATH" "FluxMarkdown.app" "$arch"
    verify_entitlements_for_arch "$APPEX_PATH" "MarkdownPreview.appex" "$arch"
    verify_entitlements_for_arch "$LAUNCHER_PATH" "FluxMarkdownSearchLauncher.xpc" "$arch"
done

echo "✅ Release artifact verified across all bundles, architectures, versions, and entitlements"
