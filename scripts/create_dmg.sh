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
TMP_COMMIT_SRC_DIR=""
TMP_DMG=""
TMP_DMG_STAGE_DIR=""
TMP_DMG_STAGE_DIR_ID=""
TMP_BG_DIR=""
VERIFY_MOUNT=""
VERIFY_DEV=""
RETAIN_TMP_DMG_ON_EXIT=false
PINNED_OID=""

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
    if [ -n "${VERIFY_MOUNT:-}" ] || [ -n "${TMP_DMG:-}" ] || [ -n "${VERIFY_DEV:-}" ]; then
        if detach_dmg_mount_verified "${VERIFY_MOUNT:-}" "${TMP_DMG:-}" "${VERIFY_DEV:-}"; then
            VERIFY_MOUNT=""
            VERIFY_DEV=""
        else
            detach_ok=false
        fi
    fi
    # Retain staged DMG backing image & private stage dir while a mount remains active OR when
    # attach failure explicitly promised to preserve the failed image for inspection (B11-09, B13-18, B13-19, B17-30, B22-12).
    if [ "$detach_ok" = true ] && [ "${RETAIN_TMP_DMG_ON_EXIT:-false}" != true ]; then
        if [ -n "${TMP_DMG_STAGE_DIR:-}" ] && [ -n "${TMP_DMG_STAGE_DIR_ID:-}" ] && [ -d "$TMP_DMG_STAGE_DIR" ] && [ ! -L "$TMP_DMG_STAGE_DIR" ]; then
            local cur_stage_id="" cur_stage_uid=""
            cur_stage_id=$(/usr/bin/stat -f '%d:%i' "$TMP_DMG_STAGE_DIR" 2>/dev/null || true)
            cur_stage_uid=$(/usr/bin/stat -f '%u' "$TMP_DMG_STAGE_DIR" 2>/dev/null || true)
            if [ "$cur_stage_id" = "$TMP_DMG_STAGE_DIR_ID" ] && [ "$cur_stage_uid" = "$(id -u)" ]; then
                if [ -n "${TMP_DMG:-}" ] && [ -f "$TMP_DMG" ]; then
                    rm -f "$TMP_DMG"
                fi
                rm -rf "$TMP_DMG_STAGE_DIR"
            else
                echo "⚠️  Refusing to delete staging directory $TMP_DMG_STAGE_DIR: identity or ownership changed." >&2
            fi
        elif [ -n "${TMP_DMG:-}" ] && [ -f "$TMP_DMG" ] && [ -z "${TMP_DMG_STAGE_DIR:-}" ]; then
            rm -f "$TMP_DMG"
        fi
    elif [ "$detach_ok" != true ] && [ -n "${TMP_DMG:-}" ] && [ -f "$TMP_DMG" ]; then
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
    if [ -n "$TMP_COMMIT_SRC_DIR" ] && [ -d "$TMP_COMMIT_SRC_DIR" ]; then
        rm -rf "$TMP_COMMIT_SRC_DIR"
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

# B14-09: Resolve --commit and its .version BEFORE building or validating any app so standalone
# `create_dmg.sh --commit A` in checkout B never mixes B's app/version with A's installer.
if [ -n "$PACKAGE_COMMIT" ]; then
    PINNED_OID=$(git rev-parse --verify "${PACKAGE_COMMIT}^{commit}")
    EXPECTED_VERSION="$(git show "${PINNED_OID}:.version" | tr -d '[:space:]')"
    if [ -z "$EXPECTED_VERSION" ]; then
        echo "❌ Could not read .version from pinned commit ${PINNED_OID}" >&2
        exit 1
    fi
else
    EXPECTED_VERSION="$(tr -d '[:space:]' < .version 2>/dev/null || true)"
fi
if [ -n "$EXPECTED_VERSION" ] && { [ "$HOLDING_LOCK" != "1" ] || [ -n "${FLUX_DMG_DIGEST_OUT:-}" ]; }; then
    python3 - "$DMG_OUTPUT" "$EXPECTED_VERSION" "${FLUX_DMG_DIGEST_OUT:-}" "$HOLDING_LOCK" <<'PY_FROZEN_DMG'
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


dmg_target_canon = canonical_path(sys.argv[1])
version = sys.argv[2]
digest_raw = sys.argv[3].strip() if len(sys.argv) > 3 else ""
holding_lock = (len(sys.argv) > 4 and sys.argv[4] == "1")
digest_target_canon = canonical_path(digest_raw) if digest_raw else None

art_dir = repo_root / "build/artifacts"
if not art_dir.is_dir():
    raise SystemExit(0)

candidates = sorted(art_dir.glob("release-manifest-v*.json"))
latest = art_dir / "release-manifest.json"
if latest.is_file():
    candidates.append(latest)

# B25-02: Protect release evidence files (manifests, checkpoints, prep records, status files)
# from ever being overwritten by FLUX_DMG_DIGEST_OUT!
if digest_target_canon is not None:
    reserved_evidence = list(candidates)
    reserved_evidence.extend(sorted(art_dir.glob("publication-checkpoint-v*.json")))
    reserved_evidence.extend(sorted(art_dir.glob("prep-v*.json")))
    reserved_evidence.extend(sorted(art_dir.glob("publication-status*.txt")))
    reserved_evidence.extend(sorted(art_dir.glob("homebrew-verified-v*.json")))
    for ev in reserved_evidence:
        if same_target(digest_target_canon, canonical_path(str(ev))):
            sys.exit(
                f"❌ Refusing to write FLUX_DMG_DIGEST_OUT to release evidence file {digest_target_canon} (matches {ev})."
            )

targets_to_check: list[tuple[str, Path]] = []
if not holding_lock:
    targets_to_check.append(("DMG output", dmg_target_canon))
if digest_target_canon is not None:
    targets_to_check.append(("FLUX_DMG_DIGEST_OUT", digest_target_canon))

for mf in candidates:
    try:
        mf_bytes = mf.read_bytes()
        data = json.loads(mf_bytes.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("manifest root is not a JSON object")
    except Exception as exc:
        sys.exit(
            f"❌ Unreadable release manifest {mf} ({exc}); refusing DMG/receipt write."
        )
    mf_sha = hashlib.sha256(mf_bytes).hexdigest()
    sha_map = data.get("sha256") or {}
    bound_paths = [canonical_path(k) for k in sha_map.keys()]
    if data.get("dmg_path"):
        bound_paths.append(canonical_path(str(data["dmg_path"])))
    for label, target_canon in targets_to_check:
        if any(same_target(target_canon, bp) for bp in bound_paths):
            mver = str(data.get("version") or version)
            # B15-15 & B25-02: Manifest-bound paths (and ALL frozen artifacts for FLUX_DMG_DIGEST_OUT)
            # remain immutable so neither --output nor FLUX_DMG_DIGEST_OUT can overwrite frozen evidence!
            if label == "FLUX_DMG_DIGEST_OUT":
                sys.exit(
                    f"❌ Refusing to overwrite manifest-bound artifact {target_canon} via FLUX_DMG_DIGEST_OUT (manifest {mf})."
                )
            versioned_dir = canonical_path(f"build/artifacts/v{mver}")
            is_versioned_artifact = (target_canon.parent == versioned_dir) or (
                target_canon.parent.name.startswith("v") and target_canon.parent.parent == canonical_path("build/artifacts")
            )
            if is_versioned_artifact:
                sys.exit(
                    f"❌ Refusing to overwrite versioned manifest-bound DMG {target_canon} (manifest {mf}): "
                    f"versioned release artifacts remain immutable across all channel states. "
                    f"Pass --output build/artifacts/standalone/FluxMarkdown.dmg for standalone packaging."
                )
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
                        and cp_data.get("homebrew") == "complete"
                    ):
                        published = True
                except Exception as exc:
                    sys.exit(
                        f"❌ Unreadable publication checkpoint {cp} ({exc}); refusing to overwrite {target_canon}."
                    )
            if not published:
                sys.exit(
                    f"❌ Refusing to overwrite {target_canon}: path is bound by frozen release manifest {mf}. "
                    f"Pass --output build/artifacts/standalone/FluxMarkdown.dmg for standalone packaging."
                )
PY_FROZEN_DMG
fi

echo "🚀 Starting DMG creation for ${APP_NAME}..."

# 1. Ensure a fresh Release build into an isolated invocation-private output directory so
# ambient CONFIGURATION=Debug, stale DerivedData Release bundles, or a mismatched checkout
# under --commit can never leak in (B9-07, B14-09).
echo "📦 Building application..."
APP_PATH="${RELEASE_APP_PATH:-}"
if [ -n "$APP_PATH" ] && [ -n "$PINNED_OID" ]; then
    SUPPLIED_COMMIT="${RELEASE_APP_COMMIT:-}"
    if [ -z "$SUPPLIED_COMMIT" ]; then
        echo "❌ Refusing to pair supplied RELEASE_APP_PATH with --commit ${PINNED_OID:0:12} without matching RELEASE_APP_COMMIT provenance." >&2
        exit 1
    fi
    SUPPLIED_OID=$(git rev-parse --verify "${SUPPLIED_COMMIT}^{commit}" 2>/dev/null || true)
    if [ "$SUPPLIED_OID" != "$PINNED_OID" ]; then
        echo "❌ Supplied RELEASE_APP_COMMIT (${SUPPLIED_OID:-$SUPPLIED_COMMIT}) does not match --commit ${PINNED_OID}; refusing mixed-revision DMG." >&2
        exit 1
    fi
fi
if [ -z "$APP_PATH" ]; then
    HOST_ARCH="$(uname -m)"
    TMP_BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/flux-dmg-build.XXXXXX")
    if [ -n "$PINNED_OID" ]; then
        TMP_COMMIT_SRC_DIR=$(mktemp -d "${TMPDIR:-/tmp}/flux-dmg-src.XXXXXX")
        echo "📂 Extracting isolated source tree for pinned commit ${PINNED_OID:0:12}..."
        git archive "$PINNED_OID" | tar -x -C "$TMP_COMMIT_SRC_DIR"
        (
            cd "$TMP_COMMIT_SRC_DIR"
            make check_toolchain generate
            xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Release \
                -destination "platform=macOS,arch=${HOST_ARCH}" \
                CONFIGURATION_BUILD_DIR="$TMP_BUILD_DIR" \
                build -quiet
        )
    else
        make check_toolchain generate
        xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Release \
            -destination "platform=macOS,arch=${HOST_ARCH}" \
            CONFIGURATION_BUILD_DIR="$TMP_BUILD_DIR" \
            build -quiet
    fi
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

# 5. Create DMG inside a private 0700 staging directory on the destination filesystem, capture its
# exact (dev, ino, size, sha256) BEFORE attach, verify it, and require identical identity + digest
# immediately before atomic placement (B13-18, B13-19).
echo "💿 Creating styled DMG using create-dmg..."
TMP_DMG_STAGE_DIR=$(umask 077 && mktemp -d "$DMG_OUTPUT_DIR/.${DMG_OUTPUT_NAME}.stage.XXXXXX")
TMP_DMG_STAGE_DIR_ID=$(/usr/bin/stat -f '%d:%i' "$TMP_DMG_STAGE_DIR" 2>/dev/null || true)
TMP_DMG="$TMP_DMG_STAGE_DIR/${DMG_OUTPUT_NAME}"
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

STAGED_DMG_SNAPSHOT=$(python3 - "$TMP_DMG" <<'PY_PRE_ATTACH_DMG'
import hashlib, json, os, stat, sys
p = sys.argv[1]
st = os.lstat(p)
if not stat.S_ISREG(st.st_mode):
    sys.exit(f"❌ Staged DMG is not a regular file before attach: {p}")
h = hashlib.sha256()
with open(p, "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
print(json.dumps({"dev": st.st_dev, "ino": st.st_ino, "size": st.st_size, "sha256": h.hexdigest()}))
PY_PRE_ATTACH_DMG
)

echo "🔐 Verifying release entitlements and packaged contents on staged DMG (single mount)..."
VERIFY_MOUNT=$(umask 077 && mktemp -d)
VERIFY_DEV=""
RETAIN_TMP_DMG_ON_EXIT=false
ATTACH_RC=0
attach_dmg_mount_bounded "$TMP_DMG" "$VERIFY_MOUNT" "${FLUX_HDIUTIL_CMD_TIMEOUT:-60}" || ATTACH_RC=$?
VERIFY_DEV="$ATTACHED_DMG_DEV"
if [ "$ATTACH_RC" -ne 0 ]; then
    RETAIN_TMP_DMG_ON_EXIT=true
    echo "❌ Failed to attach staged DMG for verification (rc=$ATTACH_RC); preserving staged image at $TMP_DMG" >&2
    exit "$ATTACH_RC"
fi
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
DETACH_RC=0
detach_dmg_mount_verified "$VERIFY_MOUNT" "$TMP_DMG" "$VERIFY_DEV" || DETACH_RC=$?
if [ "$DETACH_RC" -ne 0 ]; then
    # B24-12: Retain staged DMG image and preserve unresolved status (125) on explicit detach failure!
    RETAIN_TMP_DMG_ON_EXIT=true
    echo "❌ Failed to detach staged DMG mount $VERIFY_MOUNT (rc=$DETACH_RC); preserving staged image at $TMP_DMG" >&2
    exit "$DETACH_RC"
fi
VERIFY_MOUNT=""
VERIFY_DEV=""

# B12-35, B13-18, B23-01, B24-10, B24-11, B25-01, B25-02, B25-08:
# Verify staged file identity & SHA-256 right before placement, re-verify FLUX_DMG_DIGEST_OUT
# is not bound by any frozen release manifest, journal intended pair before mutation, rollback
# first-time placement (verified inode only) on receipt failure, and NEVER delete prev_backup
# when rollback restoration fails!
DMG_DIGEST_OUT="${FLUX_DMG_DIGEST_OUT:-}"
python3 - "$TMP_DMG" "$DMG_OUTPUT" "$STAGED_DMG_SNAPSHOT" "$DMG_DIGEST_OUT" <<'PY_PUB_DMG'
from __future__ import annotations
import hashlib, json, os, stat, sys, tempfile
from pathlib import Path
src, dst, snap_raw, digest_out = sys.argv[1:5]
expected = json.loads(snap_raw)
st_src = os.lstat(src)
if not stat.S_ISREG(st_src.st_mode):
    sys.exit(f"❌ Staged DMG is not a regular file: {src}")
h = hashlib.sha256()
with open(src, "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
actual_sha = h.hexdigest()
if (
    st_src.st_dev != expected["dev"]
    or st_src.st_ino != expected["ino"]
    or st_src.st_size != expected["size"]
    or actual_sha != expected["sha256"]
):
    sys.exit(
        f"❌ Staged DMG at {src} changed during mount verification "
        f"(expected dev:ino={expected['dev']}:{expected['ino']} size={expected['size']} sha={expected['sha256'][:12]}, "
        f"got dev:ino={st_src.st_dev}:{st_src.st_ino} size={st_src.st_size} sha={actual_sha[:12]}); refusing placement"
    )
if os.path.isdir(dst) and not os.path.islink(dst):
    sys.exit(f"❌ Refusing to publish DMG onto directory destination: {dst}")

repo_root = Path.cwd().resolve()

def _canon_for_collision(p: Path) -> str:
    parent_real = os.path.realpath(str(p.parent if str(p.parent) else "."))
    cand = os.path.join(parent_real, p.name)
    return os.path.realpath(cand) if os.path.lexists(cand) else os.path.normpath(cand)

def _canonical_path(raw: str) -> Path:
    p = Path(raw)
    if not p.is_absolute():
        p = repo_root / p
    existing = p
    tail_parts = []
    while not existing.exists() and existing != existing.parent:
        tail_parts.append(existing.name)
        existing = existing.parent
    resolved = existing.resolve()
    for part in reversed(tail_parts):
        resolved = resolved / part
    return resolved

def _same_target(p1: Path, p2: Path) -> bool:
    if p1 == p2:
        return True
    try:
        if p1.exists() and p2.exists():
            s1, s2 = os.stat(p1), os.stat(p2)
            return s1.st_dev == s2.st_dev and s1.st_ino == s2.st_ino
    except OSError:
        pass
    return False

dst_p = Path(dst)
dp: Path | None = None
dtmp: str | None = None
if digest_out:
    dp = Path(digest_out)
    if dp.is_symlink() or (dp.exists() and dp.is_dir()):
        sys.exit(f"❌ Invalid FLUX_DMG_DIGEST_OUT destination (symlink or directory): {digest_out}")
    c_dst = _canon_for_collision(dst_p)
    c_dp = _canon_for_collision(dp)
    same_parent_case = (
        os.path.dirname(c_dst) == os.path.dirname(c_dp)
        and os.path.basename(c_dst).casefold() == os.path.basename(c_dp).casefold()
    )
    if c_dst == c_dp or same_parent_case:
        sys.exit(f"❌ FLUX_DMG_DIGEST_OUT ({digest_out}) collides with DMG output path ({dst})")
    # B25-02: Re-verify FLUX_DMG_DIGEST_OUT against frozen manifests & evidence immediately before placement!
    art_dir = repo_root / "build/artifacts"
    if art_dir.is_dir():
        dp_canon = _canonical_path(digest_out)
        mfs = sorted(art_dir.glob("release-manifest-v*.json"))
        latest_mf = art_dir / "release-manifest.json"
        if latest_mf.is_file():
            mfs.append(latest_mf)
        for ev in mfs + sorted(art_dir.glob("publication-checkpoint-v*.json")) + sorted(art_dir.glob("prep-v*.json")) + sorted(art_dir.glob("homebrew-verified-v*.json")):
            if _same_target(dp_canon, _canonical_path(str(ev))):
                sys.exit(f"❌ Refusing to overwrite release evidence file via FLUX_DMG_DIGEST_OUT: {dp_canon}")
        for mf in mfs:
            try:
                mdata = json.loads(mf.read_text(encoding="utf-8"))
            except Exception as exc:
                sys.exit(f"❌ Unreadable release manifest {mf} ({exc}); refusing receipt write to {dp_canon}")
            if isinstance(mdata, dict):
                bpaths = [_canonical_path(k) for k in (mdata.get("sha256") or {}).keys()]
                if mdata.get("dmg_path"):
                    bpaths.append(_canonical_path(str(mdata["dmg_path"])))
                if any(_same_target(dp_canon, bp) for bp in bpaths):
                    sys.exit(f"❌ Refusing to overwrite frozen manifest-bound artifact via FLUX_DMG_DIGEST_OUT: {dp_canon} (manifest {mf})")
    # B24-11: Stage and fsync the digest receipt BEFORE touching the existing DMG at dst!
    dp.parent.mkdir(parents=True, exist_ok=True)
    dfd, dtmp = tempfile.mkstemp(prefix=".dmg-sha.", suffix=".tmp", dir=str(dp.parent))
    try:
        payload = json.dumps({"dmg_path": dst, "sha256": actual_sha, "size": expected["size"]}, sort_keys=True) + "\n"
        with os.fdopen(dfd, "w", encoding="utf-8") as dh:
            dh.write(payload)
            dh.flush()
            os.fsync(dh.fileno())
    except BaseException:
        try:
            os.unlink(dtmp)
        except OSError:
            pass
        raise

# Preserve any pre-existing DMG in a sibling backup slot until BOTH DMG and receipt are placed!
prev_backup: str | None = None
prev_backup_dev_ino: tuple[int, int] | None = None
pub_intent_path: Path | None = None
dst_p.parent.mkdir(parents=True, exist_ok=True)
if os.path.lexists(dst) and dp is not None:
    st_prev = os.lstat(dst)
    prev_backup_dev_ino = (st_prev.st_dev, st_prev.st_ino)
    bfd, prev_backup = tempfile.mkstemp(prefix=".dmg-prev.", suffix=".bak", dir=str(dst_p.parent))
    os.close(bfd)
    os.unlink(prev_backup)
    os.replace(dst, prev_backup)

# B25-08: Persist publication intent before placing DMG when a receipt is paired so an abrupt stop
# between DMG placement and receipt rename leaves explicit recovery evidence!
if dp is not None:
    pub_intent_path = dst_p.parent / f".{dst_p.name}.pub-intent.json"
    ifd, itmp = tempfile.mkstemp(prefix=".dmg-intent.", suffix=".tmp", dir=str(dst_p.parent))
    try:
        with os.fdopen(ifd, "w", encoding="utf-8") as ih:
            ih.write(json.dumps({
                "dmg_path": str(dst_p),
                "digest_path": str(dp),
                "staged_dev": st_src.st_dev,
                "staged_ino": st_src.st_ino,
                "sha256": actual_sha,
                "size": expected["size"],
                "prev_backup": prev_backup,
            }, sort_keys=True) + "\n")
            ih.flush()
            os.fsync(ih.fileno())
        os.replace(itmp, pub_intent_path)
    except BaseException:
        try:
            os.unlink(itmp)
        except OSError:
            pass
        raise

dmg_replaced = False
publication_committed = False
rollback_verified = False
try:
    os.replace(src, dst)
    dmg_replaced = True
    st_dst = os.lstat(dst)
    if not stat.S_ISREG(st_dst.st_mode) or (st_dst.st_dev, st_dst.st_ino) != (st_src.st_dev, st_src.st_ino):
        raise RuntimeError(f"Published DMG at {dst} does not match staged file identity")
    if dp is not None and dtmp is not None:
        if os.environ.get("FLUX_TEST_STOP_AFTER_DMG_PLACE") == "1":
            # Simulate hard stop between DMG placement and receipt rename (leaving intent journal intact).
            os._exit(99)
        if os.environ.get("FLUX_TEST_FAIL_DMG_RECEIPT_RENAME") == "1":
            raise OSError("injected DMG receipt rename failure")
        os.replace(dtmp, dp)
        dtmp = None
    publication_committed = True
    if pub_intent_path is not None:
        pub_intent_path.unlink(missing_ok=True)
        pub_intent_path = None
except BaseException:
    if dtmp is not None:
        try:
            os.unlink(dtmp)
        except OSError:
            pass
    if prev_backup is not None and os.path.lexists(prev_backup):
        try:
            if dmg_replaced and os.path.lexists(dst):
                # Restore displaced previous DMG so previous image+receipt pair stays intact!
                os.replace(dst, src)
            if os.environ.get("FLUX_TEST_FAIL_DMG_ROLLBACK_RESTORE") == "1":
                raise OSError("injected DMG rollback restore failure")
            os.replace(prev_backup, dst)
            st_restored = os.lstat(dst)
            if prev_backup_dev_ino is None or (st_restored.st_dev, st_restored.st_ino) == prev_backup_dev_ino:
                rollback_verified = True
                prev_backup = None
                if pub_intent_path is not None:
                    pub_intent_path.unlink(missing_ok=True)
                    pub_intent_path = None
            else:
                raise OSError("restored DMG identity verification mismatch")
        except OSError as rb_exc:
            sys.stderr.write(
                f"⚠️  Could not restore previous DMG from {prev_backup} to {dst} ({rb_exc}); "
                f"preserving backup at {prev_backup}.\n"
            )
    elif dmg_replaced and dp is not None and os.path.lexists(dst):
        # B25-08: First-time DMG publication failed at receipt rename! Verify `dst` still holds
        # ONLY our exact newly installed inode before rolling it back so no orphan DMG remains!
        try:
            st_cur = os.lstat(dst)
            if stat.S_ISREG(st_cur.st_mode) and (st_cur.st_dev, st_cur.st_ino) == (st_src.st_dev, st_src.st_ino):
                try:
                    os.replace(dst, src)
                except OSError:
                    os.unlink(dst)
                rollback_verified = not os.path.lexists(dst)
                if rollback_verified and pub_intent_path is not None:
                    pub_intent_path.unlink(missing_ok=True)
                    pub_intent_path = None
        except OSError as rb_first_exc:
            sys.stderr.write(
                f"⚠️  Could not roll back first-time DMG at {dst} after receipt failure ({rb_first_exc}); "
                f"preserving publication intent at {pub_intent_path}.\n"
            )
    raise
finally:
    # B25-01: NEVER delete prev_backup unless publication committed OR restoration was verified!
    if (publication_committed or rollback_verified) and prev_backup is not None and os.path.lexists(prev_backup):
        try:
            os.unlink(prev_backup)
        except OSError:
            pass
PY_PUB_DMG
TMP_DMG=""
rmdir "$TMP_DMG_STAGE_DIR" 2>/dev/null || true
TMP_DMG_STAGE_DIR=""

echo ""
echo "✅ DMG created successfully at: $DMG_OUTPUT"
echo ""
