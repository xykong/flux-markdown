#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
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

ALLOW_HOST_ARCH=0
SKIP_SOURCE_KEY_MATCH=0
EXPECTED_VERSION="${EXPECTED_VERSION:-}"
EXPECTED_SPARKLE_KEY="${EXPECTED_SPARKLE_KEY:-}"
EXPECTED_FEED_URL="${EXPECTED_FEED_URL:-https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml}"
EXPECTED_INSTALLER_SHA256="${EXPECTED_INSTALLER_SHA256:-}"
TARGET_PATH=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --expected-version)
            [ "$#" -ge 2 ] || { echo "Missing value for --expected-version" >&2; exit 2; }
            EXPECTED_VERSION="$2"
            shift 2
            ;;
        --expected-sparkle-key)
            [ "$#" -ge 2 ] || { echo "Missing value for --expected-sparkle-key" >&2; exit 2; }
            EXPECTED_SPARKLE_KEY="$2"
            shift 2
            ;;
        --expected-feed-url)
            [ "$#" -ge 2 ] || { echo "Missing value for --expected-feed-url" >&2; exit 2; }
            EXPECTED_FEED_URL="$2"
            shift 2
            ;;
        --expected-installer-sha256)
            [ "$#" -ge 2 ] || { echo "Missing value for --expected-installer-sha256" >&2; exit 2; }
            EXPECTED_INSTALLER_SHA256="$2"
            shift 2
            ;;
        --allow-host-arch)
            ALLOW_HOST_ARCH=1
            shift
            ;;
        --skip-source-key-match)
            SKIP_SOURCE_KEY_MATCH=1
            shift
            ;;
        *)
            if [ -z "$TARGET_PATH" ]; then
                TARGET_PATH="$1"
                shift
            else
                echo "Usage: $0 [--expected-version X.Y.Z] [--expected-sparkle-key KEY] [--expected-feed-url URL] [--expected-installer-sha256 SHA256 (DMG targets only)] [--allow-host-arch] [--skip-source-key-match] [APP_OR_DMG]" >&2
                exit 2
            fi
            ;;
    esac
done

TARGET_PATH="${TARGET_PATH:-build/artifacts/FluxMarkdown.dmg}"
# R62 B-F15: Reject --expected-installer-sha256 for non-DMG targets before doing any verification!
if [ -n "$EXPECTED_INSTALLER_SHA256" ] && [[ "$TARGET_PATH" != *.dmg ]]; then
    echo "Usage: $0 [--expected-version X.Y.Z] [--expected-sparkle-key KEY] [--expected-feed-url URL] [--expected-installer-sha256 SHA256 (DMG targets only)] [--allow-host-arch] [--skip-source-key-match] [APP_OR_DMG]" >&2
    echo "❌ --expected-installer-sha256 is only valid for .dmg targets (got: $TARGET_PATH)" >&2
    exit 2
fi
APP_NAME="FluxMarkdown.app"
APPEX_RELATIVE_PATH="Contents/PlugIns/MarkdownPreview.appex"
LAUNCHER_RELATIVE_PATH="$APPEX_RELATIVE_PATH/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
REQUIRED_ENTITLEMENT="com.apple.security.app-sandbox"
FORBIDDEN_RELEASE_ENTITLEMENTS=(
    "com.apple.security.get-task-allow"
    "com.apple.security.temporary-exception.files.absolute-path.read-only"
)

cleanup_mount=""
cleanup_dmg_snapshot_dir=""
cleanup_dmg_snapshot=""
cleanup_dev=""

fail() {
    echo "❌ $1" >&2
    exit 1
}

cleanup() {
    local code=$?
    local detach_ok=true
    local detach_rc=0
    if [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        detach_ok=false
        detach_rc=125
    elif [ -n "$cleanup_mount" ] || [ -n "$cleanup_dmg_snapshot" ] || [ -n "$cleanup_dev" ]; then
        detach_dmg_mount_verified "${cleanup_mount:-}" "${cleanup_dmg_snapshot:-}" "${cleanup_dev:-}" || detach_rc=$?
        if [ "$detach_rc" -eq 0 ]; then
            cleanup_mount=""
            cleanup_dev=""
        else
            detach_ok=false
        fi
    fi
    if [ "$detach_ok" = true ] && [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -ne 1 ] && [ -n "$cleanup_dmg_snapshot_dir" ] && [ -d "$cleanup_dmg_snapshot_dir" ]; then
        rm -rf "$cleanup_dmg_snapshot_dir" 2>/dev/null || true
        cleanup_dmg_snapshot_dir=""
        cleanup_dmg_snapshot=""
    fi
    if [ "$detach_ok" != true ] && [ "$code" -eq 0 ]; then
        exit "${detach_rc:-1}"
    fi
}
trap cleanup EXIT

if [ ! -e "$TARGET_PATH" ]; then
    fail "Release artifact not found: $TARGET_PATH"
fi

if [[ "$TARGET_PATH" == *.dmg ]]; then
    cleanup_dmg_snapshot_dir=$(umask 077 && mktemp -d)
    cleanup_dmg_snapshot="$cleanup_dmg_snapshot_dir/verify.dmg"
    make_private_dmg_snapshot "$TARGET_PATH" "$cleanup_dmg_snapshot"
    cleanup_mount=$(mktemp -d)
    echo "🔍 Mounting DMG for release bundle and entitlement verification: $TARGET_PATH"
    attach_rc=0
    attach_dmg_mount_bounded "$cleanup_dmg_snapshot" "$cleanup_mount" "${FLUX_HDIUTIL_CMD_TIMEOUT:-60}" || attach_rc=$?
    cleanup_dev="$ATTACHED_DMG_DEV"
    if [ "$attach_rc" -ne 0 ]; then
        if [ "$attach_rc" -eq 125 ]; then
            echo "❌ Unresolved hdiutil process group while attaching DMG for release verification (rc=125): $TARGET_PATH; preserving private snapshot at $cleanup_dmg_snapshot" >&2
            exit 125
        fi
        if [ "$attach_rc" -eq 124 ]; then
            echo "❌ Timed out attaching DMG for release verification: $TARGET_PATH" >&2
            exit 124
        fi
        fail "Failed to attach DMG for release verification (rc=$attach_rc): $TARGET_PATH"
    fi
    APP_PATH="$cleanup_mount/$APP_NAME"
    # B23-01: When publishing/verifying a release DMG, also verify the mounted vendor installer
    # script exists as an executable regular file matching the pinned release commit's blob digest!
    if [ -n "$EXPECTED_INSTALLER_SHA256" ]; then
        MOUNTED_INSTALLER="$cleanup_mount/install-flux-markdown.sh"
        if [ -L "$MOUNTED_INSTALLER" ] || [ ! -f "$MOUNTED_INSTALLER" ] || [ ! -x "$MOUNTED_INSTALLER" ]; then
            fail "Mounted DMG is missing executable regular file install-flux-markdown.sh: $TARGET_PATH"
        fi
        ACTUAL_INSTALLER_SHA=$(shasum -a 256 "$MOUNTED_INSTALLER" | awk '{print $1}')
        if [ "$ACTUAL_INSTALLER_SHA" != "$EXPECTED_INSTALLER_SHA256" ]; then
            fail "Mounted DMG install-flux-markdown.sh SHA-256 ($ACTUAL_INSTALLER_SHA) does not match pinned release commit ($EXPECTED_INSTALLER_SHA256)"
        fi
    fi
else
    APP_PATH="$TARGET_PATH"
fi

APPEX_PATH="$APP_PATH/$APPEX_RELATIVE_PATH"
LAUNCHER_PATH="$APP_PATH/$LAUNCHER_RELATIVE_PATH"

[ -d "$APP_PATH" ] || fail "App bundle not found in artifact: $APP_PATH"
[ -d "$APPEX_PATH" ] || fail "QuickLook extension not found: $APPEX_PATH"
[ -d "$LAUNCHER_PATH" ] || fail "Search launch service is missing from the release extension: $LAUNCHER_PATH"

SOURCE_INFO_PLIST=""
if [ "$SKIP_SOURCE_KEY_MATCH" -eq 0 ] && [ -f "$PROJECT_ROOT/Sources/Markdown/Info.plist" ]; then
    SOURCE_INFO_PLIST="$PROJECT_ROOT/Sources/Markdown/Info.plist"
fi

echo "🔐 Verifying bundle identifiers, versions, builds, minimum OS plist keys, Sparkle configuration, and release flags..."
python3 - "$APP_PATH" "$APPEX_PATH" "$LAUNCHER_PATH" "$EXPECTED_VERSION" "$EXPECTED_SPARKLE_KEY" "$EXPECTED_FEED_URL" "$SOURCE_INFO_PLIST" "$ALLOW_HOST_ARCH" <<'PY'
import base64, plistlib, re, sys
from pathlib import Path

(
    app_path,
    appex_path,
    launcher_path,
    expected_version,
    expected_sparkle_key,
    expected_feed_url,
    source_info_plist,
    allow_host_arch_raw,
) = sys.argv[1:9]
allow_host_arch = allow_host_arch_raw == "1"

bundles = [
    ("FluxMarkdown.app", Path(app_path) / "Contents/Info.plist", "com.xykong.Markdown", "FluxMarkdown"),
    ("MarkdownPreview.appex", Path(appex_path) / "Contents/Info.plist", "com.xykong.Markdown.QuickLook", "MarkdownPreview"),
    ("FluxMarkdownSearchLauncher.xpc", Path(launcher_path) / "Contents/Info.plist", "com.xykong.Markdown.SearchLauncher", "FluxMarkdownSearchLauncher"),
]
versions = set()
builds = set()
app_info = None
for label, plist_path, expected_id, expected_exec in bundles:
    if not plist_path.is_file():
        sys.exit(f"Missing Info.plist for {label}: {plist_path}")
    info = plistlib.loads(plist_path.read_bytes())
    if label == "FluxMarkdown.app":
        app_info = info
    bundle_id = info.get("CFBundleIdentifier")
    if bundle_id != expected_id:
        sys.exit(f"{label} CFBundleIdentifier mismatch: expected {expected_id}, got {bundle_id!r}")
    # B22-19: Bind CFBundleExecutable to the exact expected bundle binary layout so lipo/vtool
    # can NEVER inspect an unused file while Info.plist declares a different executable!
    bundle_exec = info.get("CFBundleExecutable")
    if not isinstance(bundle_exec, str) or bundle_exec != expected_exec or "/" in bundle_exec or "\\" in bundle_exec:
        sys.exit(f"{label} CFBundleExecutable mismatch: expected {expected_exec!r}, got {bundle_exec!r}")
    exec_path = plist_path.parent / "MacOS" / bundle_exec
    if not exec_path.is_file() or exec_path.is_symlink():
        sys.exit(f"{label} declared CFBundleExecutable missing or symlinked: {exec_path}")
    if "FMDisplayVersion" in info:
        sys.exit(f"{label} contains development FMDisplayVersion marker; refusing release validation")
    # R61 B-F18: Require actual string plist types for BOTH CFBundleShortVersionString and
    # CFBundleVersion across all 3 nested bundles (matching publish-release.sh / generate-appcast.sh)
    # instead of silently coercing integers or booleans via str().
    raw_short_v = info.get("CFBundleShortVersionString")
    raw_build_v = info.get("CFBundleVersion")
    if not isinstance(raw_short_v, str) or not re.fullmatch(r"\d+\.\d+\.\d+", raw_short_v):
        sys.exit(
            f"{label} invalid CFBundleShortVersionString (expected string MAJOR.MINOR.BUILD): "
            f"{raw_short_v!r} ({type(raw_short_v).__name__})"
        )
    if not isinstance(raw_build_v, str):
        sys.exit(
            f"{label} invalid CFBundleVersion (expected string): "
            f"{raw_build_v!r} ({type(raw_build_v).__name__})"
        )
    short_v = raw_short_v
    build_v = raw_build_v
    expected_build = short_v.split(".")[2]
    if build_v != expected_build:
        sys.exit(f"{label} CFBundleVersion ({build_v!r}) does not match version build ({expected_build!r})")
    # B12-16: Validate launch-time LSMinimumSystemVersion (and any per-arch overrides) in packaged
    # app and extension plists alongside Mach-O minos checks.
    if not allow_host_arch:
        if label in ("FluxMarkdown.app", "MarkdownPreview.appex"):
            ls_min = info.get("LSMinimumSystemVersion")
            if not isinstance(ls_min, str) or ls_min.strip() != "11.0":
                sys.exit(f"{label} LSMinimumSystemVersion must be '11.0' (got {ls_min!r})")
        else:
            ls_min = info.get("LSMinimumSystemVersion")
            if ls_min is not None and (not isinstance(ls_min, str) or ls_min.strip() != "11.0"):
                sys.exit(f"{label} LSMinimumSystemVersion must be '11.0' when present (got {ls_min!r})")
        by_arch = info.get("LSMinimumSystemVersionByArchitecture")
        if by_arch is not None:
            if not isinstance(by_arch, dict):
                sys.exit(f"{label} LSMinimumSystemVersionByArchitecture must be a dictionary (got {type(by_arch).__name__})")
            for arch_key, arch_min in by_arch.items():
                if not isinstance(arch_min, str) or arch_min.strip() != "11.0":
                    sys.exit(f"{label} LSMinimumSystemVersionByArchitecture[{arch_key!r}] must be '11.0' (got {arch_min!r})")
    versions.add(short_v)
    builds.add(build_v)

if len(versions) != 1 or len(builds) != 1:
    sys.exit(f"Version/build mismatch across nested bundles: versions={sorted(versions)} builds={sorted(builds)}")
actual_version = next(iter(versions))
if expected_version and actual_version != expected_version:
    sys.exit(f"Release version mismatch: expected {expected_version}, got {actual_version}")

# Validate packaged Sparkle key and feed URL inside FluxMarkdown.app/Contents/Info.plist.
feed_url = app_info.get("SUFeedURL")
if not isinstance(feed_url, str) or feed_url != expected_feed_url:
    sys.exit(f"FluxMarkdown.app SUFeedURL mismatch: expected {expected_feed_url!r}, got {feed_url!r}")

pub_key = app_info.get("SUPublicEDKey")
if not isinstance(pub_key, str) or not pub_key.strip() or pub_key == "SPARKLE_PUBLIC_KEY_PLACEHOLDER":
    sys.exit(f"FluxMarkdown.app has missing or placeholder SUPublicEDKey: {pub_key!r}")
try:
    raw_pub = base64.b64decode(pub_key, validate=True)
except Exception as exc:
    sys.exit(f"FluxMarkdown.app SUPublicEDKey is not valid base64: {exc}")
if len(raw_pub) != 32:
    sys.exit(f"FluxMarkdown.app SUPublicEDKey must decode to 32 bytes, got {len(raw_pub)}")

key_chain = app_info.get("SUPublicEDKeyChain")
if key_chain is not None:
    if not isinstance(key_chain, list) or not all(isinstance(k, str) for k in key_chain):
        sys.exit("FluxMarkdown.app SUPublicEDKeyChain must be an array of strings")
    for entry in key_chain:
        try:
            decoded = base64.b64decode(entry, validate=True)
        except Exception as exc:
            sys.exit(f"FluxMarkdown.app SUPublicEDKeyChain contains invalid base64: {exc}")
        if len(decoded) != 32:
            sys.exit(f"FluxMarkdown.app SUPublicEDKeyChain entry must decode to 32 bytes, got {len(decoded)}")
    if pub_key not in key_chain:
        sys.exit("FluxMarkdown.app SUPublicEDKey must be included in SUPublicEDKeyChain")

if expected_sparkle_key and pub_key != expected_sparkle_key:
    sys.exit(f"FluxMarkdown.app SUPublicEDKey ({pub_key!r}) does not match expected key ({expected_sparkle_key!r})")

if not expected_sparkle_key and source_info_plist:
    src_info = plistlib.loads(Path(source_info_plist).read_bytes())
    src_key = src_info.get("SUPublicEDKey")
    if not isinstance(src_key, str) or not src_key.strip() or src_key == "SPARKLE_PUBLIC_KEY_PLACEHOLDER":
        sys.exit(f"Source Info.plist has missing or placeholder SUPublicEDKey: {src_key!r}")
    if pub_key != src_key:
        sys.exit(f"Packaged SUPublicEDKey ({pub_key!r}) differs from source Info.plist ({src_key!r})")
PY

echo "🔐 Verifying exact architectures and per-slice macOS 11.0 minimum deployment target..."
APP_EXEC=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_PATH/Contents/Info.plist")
APPEX_EXEC=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APPEX_PATH/Contents/Info.plist")
LAUNCHER_EXEC=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$LAUNCHER_PATH/Contents/Info.plist")
BINARIES=(
    "$APP_PATH/Contents/MacOS/$APP_EXEC"
    "$APPEX_PATH/Contents/MacOS/$APPEX_EXEC"
    "$LAUNCHER_PATH/Contents/MacOS/$LAUNCHER_EXEC"
)
if [ "$ALLOW_HOST_ARCH" -eq 1 ]; then
    REQUIRED_ARCHS=("$(uname -m)")
else
    REQUIRED_ARCHS=("arm64" "x86_64")
fi

for binary in "${BINARIES[@]}"; do
    [ -x "$binary" ] || fail "Missing executable binary: $binary"
    actual_archs=$(/usr/bin/lipo -archs "$binary") || fail "Unable to inspect architectures via lipo: $binary"
    python3 - "$binary" "$ALLOW_HOST_ARCH" "$actual_archs" "${REQUIRED_ARCHS[@]}" <<'PY'
import sys

binary = sys.argv[1]
allow_host_arch = sys.argv[2] == "1"
actual = sorted(sys.argv[3].split())
required = sorted(sys.argv[4:])

if not allow_host_arch:
    if actual != required:
        sys.exit(f"Binary architecture set mismatch for {binary}: expected exact {required}, got {actual}")
else:
    allowed = {"arm64", "x86_64"}
    if not set(required).issubset(set(actual)):
        sys.exit(f"Binary missing required host architecture {required} in {binary}: got {actual}")
    unexpected = sorted(set(actual) - allowed)
    if unexpected:
        sys.exit(f"Binary contains unexpected architecture slice(s) {unexpected} in {binary}: got {actual}")
PY

    if [ "$ALLOW_HOST_ARCH" -eq 0 ]; then
        for arch in "${REQUIRED_ARCHS[@]}"; do
            vtool_out=$(/usr/bin/xcrun vtool -arch "$arch" -show-build "$binary") \
                || fail "Failed to inspect build metadata via vtool for $arch slice of $binary"
            python3 - "$binary" "$arch" "$vtool_out" <<'PY'
import re, sys

binary, arch, text = sys.argv[1:4]
platform_matches = re.findall(r'^\s*platform\s+(\S+)\s*$', text, re.MULTILINE)
minos_matches = re.findall(r'^\s*minos\s+(\S+)\s*$', text, re.MULTILINE)
if len(platform_matches) != 1 or platform_matches[0] != "MACOS":
    sys.exit(f"Unexpected macOS platform metadata for {arch} slice of {binary}: {platform_matches!r}")
if len(minos_matches) != 1 or minos_matches[0] != "11.0":
    sys.exit(f"Deployment target for {arch} slice of {binary} is not macOS 11.0 (got {minos_matches!r})")
PY
        done
    fi
done

# B31-14: Verify packaged embedded Sparkle.framework Mach-O and required update helpers cover all
# required host architectures and have a macOS minimum OS compatible with macOS 11.0 (<= 11.0)!
echo "🔐 Verifying embedded Sparkle.framework runtime architectures and minimum OS..."
SPARKLE_FW="$APP_PATH/Contents/Frameworks/Sparkle.framework"
[ -d "$SPARKLE_FW" ] && [ ! -L "$SPARKLE_FW" ] || fail "Missing embedded Sparkle.framework at $SPARKLE_FW"
SPARKLE_VER_DIR=$(python3 - "$SPARKLE_FW" <<'PY_SPK_DIR'
from pathlib import Path
import sys
fw = Path(sys.argv[1]).resolve()
cur = fw / "Versions" / "Current"
target = cur.resolve() if cur.exists() else (fw / "Versions" / "B").resolve()
try:
    target.relative_to(fw)
except ValueError:
    sys.exit(f"Sparkle.framework Versions/Current escapes framework bundle: {target}")
if not target.is_dir():
    sys.exit(f"Missing Sparkle.framework versioned directory under {fw}")
print(str(target))
PY_SPK_DIR
)
# R62 B-F06: Bind each nested Sparkle helper bundle's Info.plist CFBundleExecutable to the exact
# expected executable basename and confirm it is a regular non-symlink executable before running
# lipo/vtool so a helper cannot declare a different binary than the one verified!
python3 - "$SPARKLE_VER_DIR" <<'PY_SPK_EXEC'
import os, plistlib, sys
from pathlib import Path

ver_dir = Path(sys.argv[1])
helpers = [
    ("Sparkle Updater.app", ver_dir / "Updater.app", "Updater"),
    ("Sparkle Downloader.xpc", ver_dir / "XPCServices" / "Downloader.xpc", "Downloader"),
    ("Sparkle Installer.xpc", ver_dir / "XPCServices" / "Installer.xpc", "Installer"),
]
for label, bundle_dir, expected_exec in helpers:
    if bundle_dir.is_symlink() or not bundle_dir.is_dir():
        sys.exit(f"Missing or symlinked {label} bundle: {bundle_dir}")
    plist_path = bundle_dir / "Contents" / "Info.plist"
    if plist_path.is_symlink() or not plist_path.is_file():
        sys.exit(f"Missing or symlinked Info.plist for {label}: {plist_path}")
    info = plistlib.loads(plist_path.read_bytes())
    bundle_exec = info.get("CFBundleExecutable")
    if not isinstance(bundle_exec, str) or bundle_exec != expected_exec or "/" in bundle_exec or "\\" in bundle_exec:
        sys.exit(f"{label} CFBundleExecutable mismatch: expected {expected_exec!r}, got {bundle_exec!r}")
    exec_path = bundle_dir / "Contents" / "MacOS" / bundle_exec
    if exec_path.is_symlink() or not exec_path.is_file() or not os.access(exec_path, os.X_OK):
        sys.exit(f"{label} declared CFBundleExecutable missing, symlinked, or non-executable: {exec_path}")
PY_SPK_EXEC
SPARKLE_BINARIES=(
    "$SPARKLE_VER_DIR/Sparkle"
    "$SPARKLE_VER_DIR/Autoupdate"
    "$SPARKLE_VER_DIR/Updater.app/Contents/MacOS/Updater"
    "$SPARKLE_VER_DIR/XPCServices/Downloader.xpc/Contents/MacOS/Downloader"
    "$SPARKLE_VER_DIR/XPCServices/Installer.xpc/Contents/MacOS/Installer"
)
for spk_bin in "${SPARKLE_BINARIES[@]}"; do
    [ -f "$spk_bin" ] && [ ! -L "$spk_bin" ] || fail "Missing required Sparkle binary: $spk_bin"
    spk_archs=$(/usr/bin/lipo -archs "$spk_bin") || fail "Unable to inspect architectures via lipo: $spk_bin"
    python3 - "$spk_bin" "$ALLOW_HOST_ARCH" "$spk_archs" "${REQUIRED_ARCHS[@]}" <<'PY_SPK_ARCH'
import sys
binary = sys.argv[1]
allow_host_arch = sys.argv[2] == "1"
actual = sorted(sys.argv[3].split())
required = sorted(sys.argv[4:])
if not allow_host_arch:
    if actual != required:
        sys.exit(f"Sparkle binary architecture mismatch for {binary}: expected exact {required}, got {actual}")
else:
    allowed = {"arm64", "x86_64"}
    if not set(required).issubset(set(actual)):
        sys.exit(f"Sparkle binary missing required host architecture {required} in {binary}: got {actual}")
    unexpected = sorted(set(actual) - allowed)
    if unexpected:
        sys.exit(f"Sparkle binary contains unexpected architecture slice(s) {unexpected} in {binary}: got {actual}")
PY_SPK_ARCH
    if [ "$ALLOW_HOST_ARCH" -eq 0 ]; then
        for arch in "${REQUIRED_ARCHS[@]}"; do
            spk_vtool=$(/usr/bin/xcrun vtool -arch "$arch" -show-build "$spk_bin") \
                || fail "Failed to inspect Sparkle build metadata via vtool for $arch slice of $spk_bin"
            python3 - "$spk_bin" "$arch" "$spk_vtool" <<'PY_SPK_MINOS'
import re, sys

binary, arch, text = sys.argv[1:4]
def parse_ver(s: str) -> tuple[int, ...]:
    parts = [int(p) for p in s.strip().split(".")]
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts[:3])

# Accept LC_BUILD_VERSION (platform MACOS + minos <= 11.0) OR legacy LC_VERSION_MIN_MACOSX (version <= 11.0).
if "LC_BUILD_VERSION" in text:
    platforms = re.findall(r'^\s*platform\s+(\S+)\s*$', text, re.MULTILINE)
    minos = re.findall(r'^\s*minos\s+([0-9]+(?:\.[0-9]+)*)\s*$', text, re.MULTILINE)
    if len(platforms) != 1 or platforms[0] != "MACOS" or len(minos) != 1:
        sys.exit(f"Unexpected macOS build metadata for {arch} slice of Sparkle binary {binary}: {text!r}")
    if parse_ver(minos[0]) > (11, 0, 0):
        sys.exit(f"Sparkle binary {binary} ({arch}) requires macOS {minos[0]} > 11.0")
elif "LC_VERSION_MIN_MACOSX" in text:
    vers = re.findall(r'^\s*version\s+([0-9]+(?:\.[0-9]+)*)\s*$', text, re.MULTILINE)
    if len(vers) != 1:
        sys.exit(f"Unexpected LC_VERSION_MIN_MACOSX metadata for {arch} slice of Sparkle binary {binary}: {text!r}")
    if parse_ver(vers[0]) > (11, 0, 0):
        sys.exit(f"Sparkle binary {binary} ({arch}) requires macOS {vers[0]} > 11.0")
else:
    sys.exit(f"Missing macOS deployment target load command for {arch} slice of Sparkle binary {binary}")
PY_SPK_MINOS
        done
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

    # Reserve stdin exclusively for the extracted XML plist by invoking the standalone Python validator.
    printf '%s\n' "$raw_entitlements" | python3 "$SCRIPT_DIR/verify-entitlements-plist.py" "$role" "$arch"
}

echo "🔐 Verifying exact per-architecture release entitlements for all three bundles..."
for arch in "${REQUIRED_ARCHS[@]}"; do
    verify_entitlements_for_arch "$APP_PATH" "FluxMarkdown.app" "$arch"
    verify_entitlements_for_arch "$APPEX_PATH" "MarkdownPreview.appex" "$arch"
    verify_entitlements_for_arch "$LAUNCHER_PATH" "FluxMarkdownSearchLauncher.xpc" "$arch"
done

# Explicitly detach any mounted DMG BEFORE reporting success so a busy mount or unmounted device fails verification (B11-09, B17-12, B24-12).
if [ -n "$cleanup_mount" ] || [ -n "$cleanup_dmg_snapshot" ] || [ -n "$cleanup_dev" ]; then
    explicit_detach_rc=0
    detach_dmg_mount_verified "${cleanup_mount:-}" "${cleanup_dmg_snapshot:-}" "${cleanup_dev:-}" || explicit_detach_rc=$?
    if [ "$explicit_detach_rc" -ne 0 ]; then
        echo "❌ Failed to detach temporary DMG mount ${cleanup_mount:-$cleanup_dmg_snapshot} (rc=$explicit_detach_rc); refusing to report clean verification." >&2
        exit "$explicit_detach_rc"
    fi
    cleanup_mount=""
    cleanup_dev=""
    if [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -ne 1 ] && [ -n "$cleanup_dmg_snapshot_dir" ] && [ -d "$cleanup_dmg_snapshot_dir" ]; then
        rm -rf "$cleanup_dmg_snapshot_dir" 2>/dev/null || true
        cleanup_dmg_snapshot_dir=""
        cleanup_dmg_snapshot=""
    fi
fi

echo "✅ Release artifact verified across all bundles, architectures, versions, Sparkle config, and entitlements"
