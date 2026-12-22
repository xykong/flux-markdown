#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

APP_NAME="FluxMarkdown"
APP_BUNDLE="${APP_NAME}.app"
DMG_NAME="FluxMarkdown.dmg"
OUTPUT_DIR="build/artifacts"
DMG_OUTPUT="${RELEASE_DMG_OUTPUT:-$OUTPUT_DIR/$DMG_NAME}"
PACKAGE_COMMIT="${RELEASE_PACKAGE_COMMIT:-}"
HOLDING_LOCK="${RELEASE_HOLDING_LOCK:-0}"
ACQUIRED_LOCAL_LOCK=false
TMP_DIR=""
TMP_BUILD_DIR=""
TMP_DMG=""
TMP_BG_DIR=""
VERIFY_MOUNT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --output)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --output" >&2; exit 2; }
            DMG_OUTPUT="$2"
            shift 2
            ;;
        --commit)
            [ "$#" -ge 2 ] || { echo "❌ Missing value for --commit" >&2; exit 2; }
            PACKAGE_COMMIT="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--output PATH] [--commit OID]"
            exit 0
            ;;
        *)
            echo "❌ Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

cleanup() {
    local code=$?
    local detach_ok=true
    if [ -n "$VERIFY_MOUNT" ] && [ -d "$VERIFY_MOUNT" ]; then
        if detach_dmg_mount_verified "$VERIFY_MOUNT"; then
            VERIFY_MOUNT=""
        else
            detach_ok=false
        fi
    fi
    # Retain staged DMG backing image while a mount remains active (B11-09).
    if [ "$detach_ok" = true ] && [ -n "$TMP_DMG" ] && [ -f "$TMP_DMG" ]; then
        rm -f "$TMP_DMG"
    elif [ "$detach_ok" != true ] && [ -n "$TMP_DMG" ] && [ -f "$TMP_DMG" ]; then
        echo "⚠️  Retaining staged DMG $TMP_DMG while mount $VERIFY_MOUNT remains active." >&2
    fi
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
    fi
    if [ -n "$TMP_BG_DIR" ] && [ -d "$TMP_BG_DIR" ]; then
        rm -rf "$TMP_BG_DIR"
    fi
    if [ -n "$TMP_BUILD_DIR" ] && [ -d "$TMP_BUILD_DIR" ]; then
        rm -rf "$TMP_BUILD_DIR"
    fi
    if [ "$ACQUIRED_LOCAL_LOCK" = true ]; then
        release_checkout_release_lock
        ACQUIRED_LOCAL_LOCK=false
    fi
    if [ "$detach_ok" != true ] && [ "$code" -eq 0 ]; then
        exit 1
    fi
}
trap cleanup EXIT

if [ -n "${LOCAL_DEPLOYMENT_TARGET:-}" ]; then
    echo "❌ Refusing to package a DMG with LOCAL_DEPLOYMENT_TARGET=${LOCAL_DEPLOYMENT_TARGET} set." >&2
    exit 1
fi

# B12-35: Reject directory destinations up front before building or staging.
if [ -d "$DMG_OUTPUT" ]; then
    echo "❌ --output must be a file path, not an existing directory: $DMG_OUTPUT" >&2
    exit 2
fi

# Coordinate standalone DMG packaging with release preparation/publication via the shared checkout
# lock and refuse overwriting a DMG path already bound by a frozen release manifest (B10-04).
if [ "$HOLDING_LOCK" != "1" ]; then
    acquire_checkout_release_lock ""
    ACQUIRED_LOCAL_LOCK=true
fi

EXPECTED_VERSION="$(tr -d '[:space:]' < .version 2>/dev/null || true)"
if [ "$HOLDING_LOCK" != "1" ] && [ -n "$EXPECTED_VERSION" ]; then
    python3 - "$DMG_OUTPUT" "$EXPECTED_VERSION" <<'PY_FROZEN_DMG'
import hashlib, json, os, sys
from pathlib import Path

repo_root = Path.cwd().resolve()


def canonical_path(raw: str) -> Path:
    p = Path(raw)
    if not p.is_absolute():
        p = repo_root / p
    # Canonicalize existing parent directories (e.g. /var -> /private/var or symlinked parents)
    # even if the target file does not yet exist (B11-08).
    existing = p
    tail_parts = []
    while not existing.exists() and existing != existing.parent:
        tail_parts.append(existing.name)
        existing = existing.parent
    resolved = existing.resolve()
    for part in reversed(tail_parts):
        resolved = resolved / part
    return resolved


def same_target(p1: Path, p2: Path) -> bool:
    if p1 == p2:
        return True
    try:
        if p1.exists() and p2.exists():
            s1, s2 = os.stat(p1), os.stat(p2)
            return s1.st_dev == s2.st_dev and s1.st_ino == s2.st_ino
    except OSError:
        pass
    return False


target_canon = canonical_path(sys.argv[1])
version = sys.argv[2]
art_dir = repo_root / "build/artifacts"
if not art_dir.is_dir():
    raise SystemExit(0)
candidates = sorted(art_dir.glob("release-manifest-v*.json"))
latest = art_dir / "release-manifest.json"
if latest.is_file():
    candidates.append(latest)
for mf in candidates:
    try:
        mf_bytes = mf.read_bytes()
        data = json.loads(mf_bytes.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("manifest root is not a JSON object")
    except Exception as exc:
        sys.exit(
            f"❌ Unreadable release manifest {mf} ({exc}); refusing standalone DMG write to {target_canon}."
        )
    mf_sha = hashlib.sha256(mf_bytes).hexdigest()
    sha_map = data.get("sha256") or {}
    bound_paths = [canonical_path(k) for k in sha_map.keys()]
    if data.get("dmg_path"):
        bound_paths.append(canonical_path(str(data["dmg_path"])))
    if any(same_target(target_canon, bp) for bp in bound_paths):
        mver = str(data.get("version") or version)
        cp = art_dir / f"publication-checkpoint-v{mver}.json"
        published = False
        if cp.is_file():
            try:
                cp_data = json.loads(cp.read_text(encoding="utf-8"))
                if (
                    isinstance(cp_data, dict)
                    and cp_data.get("version") == mver
                    and cp_data.get("manifest_sha256") == mf_sha
                    and cp_data.get("github") == "complete"
                    and cp_data.get("sparkle") == "complete"
                ):
                    published = True
            except Exception as exc:
                sys.exit(
                    f"❌ Unreadable publication checkpoint {cp} ({exc}); refusing to overwrite {target_canon}."
                )
        if not published:
            sys.exit(
                f"❌ Refusing to overwrite {target_canon}: path is bound by frozen unpublished release manifest {mf}. "
                f"Pass --output build/artifacts/standalone/FluxMarkdown.dmg for standalone packaging."
            )
PY_FROZEN_DMG
fi

echo "🚀 Starting DMG creation for ${APP_NAME}..."

# 1. Ensure a fresh Release build into an isolated invocation-private output directory so
# ambient CONFIGURATION=Debug or stale DerivedData Release bundles can never leak in (B9-07).
echo "📦 Building application..."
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

# 3. Create output directory
DMG_OUTPUT_DIR="$(dirname "$DMG_OUTPUT")"
DMG_OUTPUT_NAME="$(basename "$DMG_OUTPUT")"
mkdir -p "$DMG_OUTPUT_DIR"

# 4. Prepare temporary folder (extracting installer & artwork from pinned commit when releasing — B10-07)
TMP_DIR=$(mktemp -d)
echo "📂 Preparing DMG content in $TMP_DIR..."
cp -R "$APP_PATH" "$TMP_DIR/"
mkdir -p "$TMP_DIR/.background"
BG_TIFF_PATH="assets/dmg/background.tiff"
if [ -n "$PACKAGE_COMMIT" ]; then
    PINNED_OID=$(git rev-parse --verify "${PACKAGE_COMMIT}^{commit}")
    TMP_BG_DIR=$(mktemp -d)
    git show "${PINNED_OID}:scripts/install-flux-markdown.sh" > "$TMP_DIR/install-flux-markdown.sh"
    chmod 0755 "$TMP_DIR/install-flux-markdown.sh"
    git show "${PINNED_OID}:assets/dmg/background@2x.png" > "$TMP_DIR/.background/background@2x.png"
    git show "${PINNED_OID}:assets/dmg/background.tiff" > "$TMP_BG_DIR/background.tiff"
    BG_TIFF_PATH="$TMP_BG_DIR/background.tiff"
else
    cp scripts/install-flux-markdown.sh "$TMP_DIR/install-flux-markdown.sh"
    chmod +x "$TMP_DIR/install-flux-markdown.sh"
    cp assets/dmg/background@2x.png "$TMP_DIR/.background/background@2x.png"
fi

# 5. Create DMG into a staging path, verify it, then atomically replace DMG_OUTPUT.
echo "💿 Creating styled DMG using create-dmg..."
TMP_DMG="$DMG_OUTPUT_DIR/.${DMG_OUTPUT_NAME}.staging.$$.dmg"
rm -f "$TMP_DMG"

# Volume name must change to bypass Finder cache for the layout
VOLUME_NAME="Install ${APP_NAME}"
create-dmg \
  --volname "${VOLUME_NAME}" \
  --background "$BG_TIFF_PATH" \
  --window-pos 200 120 \
  --window-size 660 468 \
  --icon-size 100 \
  --icon "${APP_BUNDLE}" 180 220 \
  --app-drop-link 480 220 \
  --icon ".background" 120 120 \
  "$TMP_DMG" \
  "$TMP_DIR/"

echo "🔐 Verifying release entitlements and packaged contents on staged DMG (single mount)..."
VERIFY_MOUNT=$(mktemp -d)
hdiutil attach "$TMP_DMG" -mountpoint "$VERIFY_MOUNT" -nobrowse -readonly -quiet
./scripts/verify-release-entitlements.sh --expected-version "$EXPECTED_VERSION" "$VERIFY_MOUNT/$APP_BUNDLE"

if [ -n "$PACKAGE_COMMIT" ]; then
    echo "🔐 Verifying packaged installer bytes against pinned commit ${PINNED_OID:0:12}..."
    if [ ! -x "$VERIFY_MOUNT/install-flux-markdown.sh" ]; then
        echo "❌ Staged DMG is missing executable install-flux-markdown.sh" >&2
        exit 1
    fi
    EXPECTED_INSTALLER_SHA=$(git show "${PINNED_OID}:scripts/install-flux-markdown.sh" | shasum -a 256 | awk '{print $1}')
    ACTUAL_INSTALLER_SHA=$(shasum -a 256 "$VERIFY_MOUNT/install-flux-markdown.sh" | awk '{print $1}')
    if [ "$ACTUAL_INSTALLER_SHA" != "$EXPECTED_INSTALLER_SHA" ]; then
        echo "❌ Staged DMG installer bytes ($ACTUAL_INSTALLER_SHA) differ from pinned commit ${PINNED_OID:0:12} ($EXPECTED_INSTALLER_SHA)" >&2
        exit 1
    fi
fi
detach_dmg_mount_verified "$VERIFY_MOUNT" || exit 1
VERIFY_MOUNT=""

# B12-35: Atomic file-replacement semantics (os.replace refuses overwriting a directory) + staged dev:ino check.
python3 - "$TMP_DMG" "$DMG_OUTPUT" <<'PY_PUB_DMG'
import os, stat, sys
src, dst = sys.argv[1], sys.argv[2]
st_src = os.lstat(src)
if not stat.S_ISREG(st_src.st_mode):
    sys.exit(f"❌ Staged DMG is not a regular file: {src}")
if os.path.isdir(dst) and not os.path.islink(dst):
    sys.exit(f"❌ Refusing to publish DMG onto directory destination: {dst}")
os.replace(src, dst)
st_dst = os.lstat(dst)
if not stat.S_ISREG(st_dst.st_mode) or (st_dst.st_dev, st_dst.st_ino) != (st_src.st_dev, st_src.st_ino):
    sys.exit(f"❌ Published DMG at {dst} does not match staged file identity")
PY_PUB_DMG
TMP_DMG=""

echo ""
echo "✅ DMG created successfully at: $DMG_OUTPUT"
echo ""
