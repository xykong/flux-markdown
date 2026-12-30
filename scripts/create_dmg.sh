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
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "❌ Missing or empty value for --output" >&2; exit 2; }
            DMG_OUTPUT="$2"
            shift 2
            ;;
        --commit)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "❌ Missing or empty value for --commit" >&2; exit 2; }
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

case "$DMG_OUTPUT" in
    ""|*/)
        echo "❌ --output must be a non-empty file path without a trailing slash: $DMG_OUTPUT" >&2
        exit 2
        ;;
esac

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
                    # B26-02 & B27-02: Only remove TMP_DMG if its (dev:ino) matches our parsed
                    # staged snapshot (failing closed on parse/stat errors — zero f-string backslashes!).
                    local ok_rm_tmp=true
                    if [ -n "${STAGED_DMG_SNAPSHOT:-}" ]; then
                        local cur_dmg_id="" exp_dmg_id=""
                        cur_dmg_id=$(/usr/bin/stat -f '%d:%i' "$TMP_DMG" 2>/dev/null || true)
                        exp_dmg_id=$(python3 - "$STAGED_DMG_SNAPSHOT" <<'PY_PARSE_DMG_SNAP' 2>/dev/null || true
import json, sys
try:
    d = json.loads(sys.argv[1])
    if isinstance(d, dict) and type(d.get("dev")) is int and type(d.get("ino")) is int:
        print(str(d["dev"]) + ":" + str(d["ino"]))
except Exception:
    pass
PY_PARSE_DMG_SNAP
                        )
                        if [ -z "$cur_dmg_id" ] || [ -z "$exp_dmg_id" ] || [ "$cur_dmg_id" != "$exp_dmg_id" ]; then
                            ok_rm_tmp=false
                            echo "⚠️  Refusing to delete staged DMG $TMP_DMG: identity (${cur_dmg_id:-<unreadable>}) does not match owned stage (${exp_dmg_id:-<unparseable>})." >&2
                        fi
                    fi
                    if [ "$ok_rm_tmp" = true ]; then
                        rm -f "$TMP_DMG"
                        rmdir "$TMP_DMG_STAGE_DIR" 2>/dev/null || true
                    fi
                else
                    rmdir "$TMP_DMG_STAGE_DIR" 2>/dev/null || true
                fi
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

# B12-35 & R62 PC-F06: Reject symlink and directory destinations up front before building or staging.
if [ -L "$DMG_OUTPUT" ] || [ -d "$DMG_OUTPUT" ]; then
    echo "❌ --output must be a regular file path, not a symlink or existing directory: $DMG_OUTPUT" >&2
    exit 2
fi

# R51 F-04: Reject redirected Git environments and verify physical script root, cwd, and Git
# top-level BEFORE acquiring the checkout lock, reading `--commit`/`.version`, or staging outputs.
require_unredirected_git_env "DMG packaging"
PROJECT_ROOT=$(cd "$SCRIPT_DIR/.." && pwd -P)
if [ -n "$PACKAGE_COMMIT" ] || git -C "$PROJECT_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    require_unredirected_release_checkout "$PROJECT_ROOT" "DMG packaging"
else
    if [ "${GIT_INDEX_FILE+x}" = "x" ] && [ -n "${GIT_INDEX_FILE}" ]; then
        echo "❌ Error: Redirected Git environment variable GIT_INDEX_FILE is not supported during DMG packaging." >&2
        exit 1
    fi
    PHYS_CWD=$(pwd -P)
    if [ "$PHYS_CWD" != "$PROJECT_ROOT" ]; then
        echo "❌ Error: DMG packaging must run from repository root ${PROJECT_ROOT} (current working directory is ${PHYS_CWD})." >&2
        exit 1
    fi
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
import hashlib, json, os, re, sys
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
    if p1.parent == p2.parent and p1.name.casefold() == p2.name.casefold():
        return True
    try:
        if p1.exists() and p2.exists():
            s1, s2 = os.stat(p1), os.stat(p2)
            return s1.st_dev == s2.st_dev and s1.st_ino == s2.st_ino
    except OSError:
        pass
    return False


def is_recognized_dmg_digest_receipt(path: Path) -> bool:
    raw = path.read_text(encoding="utf-8", errors="replace").strip()
    if not raw:
        return True
    try:
        obj = json.loads(raw)
    except Exception:
        return False
    if not isinstance(obj, dict):
        return False
    if set(obj.keys()) != {"dmg_path", "sha256", "size"}:
        return False
    return (
        isinstance(obj.get("dmg_path"), str)
        and bool(obj["dmg_path"].strip())
        and isinstance(obj.get("sha256"), str)
        and bool(re.fullmatch(r"[0-9a-f]{64}", obj["sha256"]))
        and isinstance(obj.get("size"), int)
        and not isinstance(obj.get("size"), bool)
        and obj["size"] >= 0
    )


dmg_target_canon = canonical_path(sys.argv[1])
version = sys.argv[2]
digest_raw = sys.argv[3].strip() if len(sys.argv) > 3 else ""
holding_lock = (len(sys.argv) > 4 and sys.argv[4] == "1")
digest_target_canon = canonical_path(digest_raw) if digest_raw else None

# B26-11: Validate FLUX_DMG_DIGEST_OUT BEFORE staging even when build/artifacts does not yet exist!
if digest_target_canon is not None:
    if os.path.islink(digest_target_canon) or (digest_target_canon.exists() and digest_target_canon.is_dir()):
        sys.exit(f"❌ Invalid FLUX_DMG_DIGEST_OUT destination (symlink or directory): {digest_raw}")
    if same_target(digest_target_canon, dmg_target_canon):
        sys.exit(f"❌ FLUX_DMG_DIGEST_OUT ({digest_raw}) collides with DMG output path ({sys.argv[1]}).")
    pub_intent_canon = dmg_target_canon.parent / f".{dmg_target_canon.name}.pub-intent.json"
    if same_target(digest_target_canon, pub_intent_canon):
        sys.exit(
            f"❌ Refusing to write FLUX_DMG_DIGEST_OUT to DMG publication intent path {pub_intent_canon}."
        )
    if digest_target_canon.is_file() and not is_recognized_dmg_digest_receipt(digest_target_canon):
        sys.exit(
            f"❌ Refusing to overwrite unrecognized file at FLUX_DMG_DIGEST_OUT ({digest_target_canon}); "
            "destination must be absent, empty, or an existing DMG digest receipt."
        )

art_dir = repo_root / "build/artifacts"
if not art_dir.is_dir():
    raise SystemExit(0)

candidates = sorted(art_dir.glob("release-manifest-v*.json"))
latest = art_dir / "release-manifest.json"
if latest.is_file():
    candidates.append(latest)

# B25-02 & B26-11: Protect ALL release evidence files (including prep-intent-v*.json, manifests,
# checkpoints, prep records, status files, and Homebrew receipts) from FLUX_DMG_DIGEST_OUT!
if digest_target_canon is not None:
    reserved_evidence = list(candidates)
    reserved_evidence.extend(sorted(art_dir.glob("publication-checkpoint-v*.json")))
    reserved_evidence.extend(sorted(art_dir.glob("prep-v*.json")))
    reserved_evidence.extend(sorted(art_dir.glob("prep-intent-v*.json")))
    reserved_evidence.extend(sorted(art_dir.glob("publication-status*.txt")))
    reserved_evidence.extend(sorted(art_dir.glob("homebrew-verified*.json")))
    reserved_evidence.append(art_dir / f"prep-intent-v{version}.json")
    reserved_evidence.append(art_dir / f"prep-v{version}.json")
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
# B32-05: Load verified app receipt (explicit RELEASE_APP_RECEIPT or adjacent .remote-app-receipt.json
# emitted by build-release-remotely.sh) so the private staged copy AND mounted DMG app are verified
# against the exact pre-verified app bundle tree digest!
EXPECTED_APP_TREE_SHA256=""
APP_RECEIPT_FILE="${RELEASE_APP_RECEIPT:-}"
if [ -z "$APP_RECEIPT_FILE" ] && [ -n "$APP_PATH" ]; then
    CANDIDATE_ADJ_RECEIPT="$(dirname "$APP_PATH")/.remote-app-receipt.json"
    if [ -f "$CANDIDATE_ADJ_RECEIPT" ] && [ ! -L "$CANDIDATE_ADJ_RECEIPT" ]; then
        APP_RECEIPT_FILE="$CANDIDATE_ADJ_RECEIPT"
    fi
fi
if [ -n "$APP_RECEIPT_FILE" ]; then
    EXPECTED_APP_TREE_SHA256=$(python3 - "$APP_RECEIPT_FILE" "$APP_PATH" "${PINNED_OID:-}" "$EXPECTED_VERSION" <<'PY_LOAD_APP_RECEIPT'
import json, os, re, sys
from pathlib import Path
rp, app_p, pinned_oid, exp_ver = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
if rp.is_symlink() or not rp.is_file():
    sys.exit(f"❌ Missing or invalid RELEASE_APP_RECEIPT: {rp}")
rec = json.loads(rp.read_text(encoding="utf-8"))
if not isinstance(rec, dict):
    sys.exit(f"❌ Malformed RELEASE_APP_RECEIPT: {rp}")
if pinned_oid and rec.get("commit") != pinned_oid:
    sys.exit(f"❌ RELEASE_APP_RECEIPT commit ({rec.get('commit')!r}) disagrees with pinned commit ({pinned_oid!r}).")
if rec.get("version") != exp_ver:
    sys.exit(f"❌ RELEASE_APP_RECEIPT version ({rec.get('version')!r}) disagrees with expected ({exp_ver!r}).")
if app_p and os.path.realpath(str(rec.get("app_path") or "")) != os.path.realpath(app_p):
    sys.exit(f"❌ RELEASE_APP_RECEIPT app_path ({rec.get('app_path')!r}) disagrees with RELEASE_APP_PATH ({app_p!r}).")
sha = str(rec.get("app_tree_sha256") or "").strip().lower()
if not re.fullmatch(r"[0-9a-f]{64}", sha):
    sys.exit(f"❌ RELEASE_APP_RECEIPT has invalid app_tree_sha256: {sha!r}")
print(sha)
PY_LOAD_APP_RECEIPT
    )
fi
if [ -n "$APP_PATH" ] && [ -n "$PINNED_OID" ] && [ -z "$EXPECTED_APP_TREE_SHA256" ]; then
    echo "❌ Refusing pinned --commit ${PINNED_OID:0:12} DMG packaging with external RELEASE_APP_PATH without a verified app receipt (set RELEASE_APP_RECEIPT or provide an adjacent .remote-app-receipt.json)." >&2
    exit 1
fi

verify_app_bundle_tree_digest() {
    local bundle_path="$1"
    local expected_digest="$2"
    local stage_label="$3"
    if [ -z "$expected_digest" ]; then
        if [ -n "${PINNED_OID:-}" ] && [ -n "${RELEASE_APP_PATH:-}" ]; then
            echo "❌ Refusing to accept ${stage_label} without a verified app bundle tree digest under pinned --commit packaging." >&2
            return 1
        fi
        return 0
    fi
    python3 - "$bundle_path" "$expected_digest" "$stage_label" <<'PY_VERIFY_APP_TREE'
import hashlib, os, sys
from pathlib import Path
root, expected, label = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
if root.is_symlink() or not root.is_dir():
    sys.exit(f"❌ Invalid app bundle directory at {label}: {root}")
h = hashlib.sha256()
def _onerr(exc: OSError) -> None:
    raise exc
for cur_dir, dirnames, filenames in os.walk(root, topdown=True, followlinks=False, onerror=_onerr):
    dirnames.sort(); filenames.sort()
    cur_p = Path(cur_dir)
    for name in dirnames + filenames:
        fp = cur_p / name
        rel = fp.relative_to(root).as_posix()
        st = os.lstat(fp)
        h.update(rel.encode("utf-8", "surrogateescape") + b"\0")
        if os.path.islink(fp):
            h.update(b"L" + os.readlink(fp).encode("utf-8", "surrogateescape") + b"\0")
        elif os.path.isdir(fp):
            h.update(b"D\0")
        elif os.path.isfile(fp):
            ex = "x" if (st.st_mode & 0o111) else "-"
            fh = hashlib.sha256()
            with open(fp, "rb") as fobj:
                for chunk in iter(lambda: fobj.read(65536), b""):
                    fh.update(chunk)
            h.update(f"F:{ex}:{st.st_size}:".encode("ascii") + fh.digest() + b"\0")
        else:
            sys.exit(f"❌ Unsupported special file in {label} app bundle: {fp}")
got = h.hexdigest()
if got != expected:
    sys.exit(
        f"❌ {label} app bundle tree digest ({got[:12]}) disagrees with verified app receipt "
        f"({expected[:12]}); refusing to package or accept substituted build."
    )
PY_VERIFY_APP_TREE
}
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
cp -R "${APP_PATH%/}" "$TMP_DIR/$APP_BUNDLE"
# B32-05: Verify private staged app copy immediately after copy (eliminating TOCTOU swap window!).
verify_app_bundle_tree_digest "$TMP_DIR/$APP_BUNDLE" "$EXPECTED_APP_TREE_SHA256" "private staged DMG copy"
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
# B32-05: Verify the mounted DMG app bundle matches the verified app receipt tree digest!
verify_app_bundle_tree_digest "$VERIFY_MOUNT/$APP_BUNDLE" "$EXPECTED_APP_TREE_SHA256" "mounted DMG app"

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

# B12-35, B13-18, B23-01, B24-10, B24-11, B25-01, B25-02, B25-08, B26-02, B26-09, B26-10, B26-11:
# Verify staged file identity & SHA-256 right before placement, re-verify FLUX_DMG_DIGEST_OUT
# against ALL frozen artifacts, prep-intent-v*.json, .pub-intent.json, and non-receipt files,
# reconcile any existing pub-intent before reusing it, persist planned backup + identities BEFORE
# displacing any prior DMG, isolate live occupants into a preserved quarantine on rollback (never
# moving a foreign replacement into `src` where exit cleanup deletes it!), and separate receipt
# commit from post-commit intent cleanup!
DMG_DIGEST_OUT="${FLUX_DMG_DIGEST_OUT:-}"
python3 - "$TMP_DMG" "$DMG_OUTPUT" "$STAGED_DMG_SNAPSHOT" "$DMG_DIGEST_OUT" <<'PY_PUB_DMG'
from __future__ import annotations
import ctypes, hashlib, json, os, re, stat, sys, tempfile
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
if os.path.islink(dst) or os.path.isdir(dst):
    sys.exit(f"❌ Refusing to publish DMG onto symlink or directory destination: {dst}")

_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
_libc.renameatx_np.restype = ctypes.c_int

def _rename_swap(a: str, b: str) -> bool:
    return _libc.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 0x00000002) == 0

def _rename_excl(a: str, b: str) -> bool:
    return _libc.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 0x00000004) == 0

def _file_sha256(p: Path) -> str:
    hh = hashlib.sha256()
    with open(p, "rb") as fh:
        for ch in iter(lambda: fh.read(1024 * 1024), b""):
            hh.update(ch)
    return hh.hexdigest()

def _parse_dmg_digest_receipt(p: Path) -> dict | None:
    try:
        raw = p.read_text(encoding="utf-8", errors="strict").strip()
    except (OSError, UnicodeDecodeError):
        return None
    if not raw:
        return {}
    try:
        obj = json.loads(raw)
    except Exception:
        return None
    if not isinstance(obj, dict) or set(obj.keys()) != {"dmg_path", "sha256", "size"}:
        return None
    if (
        not isinstance(obj.get("dmg_path"), str)
        or not obj["dmg_path"].strip()
        or not isinstance(obj.get("sha256"), str)
        or not re.fullmatch(r"[0-9a-f]{64}", obj["sha256"])
        or not isinstance(obj.get("size"), int)
        or isinstance(obj.get("size"), bool)
        or obj["size"] < 0
    ):
        return None
    return obj

repo_root = Path.cwd().resolve()

def _canon_for_collision(p: Path) -> str:
    parent_real = os.path.realpath(str(p.parent if str(p.parent) else "."))
    cand = os.path.join(parent_real, p.name)
    return os.path.realpath(cand) if os.path.lexists(cand) else os.path.normpath(cand)

def _collides(p1: Path, p2: Path) -> bool:
    c1, c2 = _canon_for_collision(p1), _canon_for_collision(p2)
    return c1 == c2 or (
        os.path.dirname(c1) == os.path.dirname(c2)
        and os.path.basename(c1).casefold() == os.path.basename(c2).casefold()
    )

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
    if p1.parent == p2.parent and p1.name.casefold() == p2.name.casefold():
        return True
    try:
        if p1.exists() and p2.exists():
            s1, s2 = os.stat(p1), os.stat(p2)
            return s1.st_dev == s2.st_dev and s1.st_ino == s2.st_ino
    except OSError:
        pass
    return False

def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


class _DmgReceiptDirSyncError(OSError):
    """Raised when parent-directory fsync fails AFTER placing the DMG digest receipt (R59 B-F05).
    Outer recovery MUST NOT infer confirmed durability or discard backup DMG / publication intent."""


class _DmgReceiptPreSwapError(OSError):
    """R62 PC-F01: Receipt publication failed before installing our staged receipt at `target_dp`.
    Outer recovery MUST roll back the DMG and MUST NOT infer `publication_committed`."""


class _DmgReceiptReversedConflictError(OSError):
    """R62 PC-F01: Concurrent receipt conflict or inspection error occurred and reverse-swap cleanly
    restored the original receipt at `target_dp`. Outer recovery MUST roll back the DMG."""


class _DmgReceiptUnreversedConflictError(OSError):
    """R62 PC-F01: Post-swap receipt conflict or inspection error occurred and reverse-swap could
    not restore `target_dp`. Outer recovery MUST preserve live DMG, receipt, displaced copy,
    `prev_backup`, and `pub_intent_path` without inferring `publication_committed`."""


class _DmgReceiptConcurrentMatchError(OSError):
    """R62 PC-F01 & R42 F-05: Exclusive receipt insertion failed because a concurrent file already
    occupies `target_dp` with exact matching receipt bytes. Outer recovery MUST preserve the
    already-matching live DMG+receipt pair AND keep `prev_backup` and `pub_intent_path` untouched
    (never inferring `publication_committed = True` and never rolling back the matching live DMG)."""


def _publish_checked_dmg_receipt(rtmp_path: str, target_dp: Path, orig_snap, payload_bytes: bytes) -> tuple[int, int]:
    """B30-16, B31-03, R57 F-01, R59 B-F05 & R62 PC-F01: Takes EXCLUSIVE ownership of `rtmp_path`
    before publishing DMG digest receipt via exclusive insertion when absent or reversible RENAME_SWAP
    with displaced identity+bytes verification when pre-existing, followed by checked parent-dir fsync.
    Returns `(st_dev, st_ino)` of our durably committed receipt ONLY after `_fsync_dir` succeeds."""
    try:
        st_r = os.lstat(rtmp_path)
        rtmp_id = (st_r.st_dev, st_r.st_ino)
    except OSError as stat_err:
        try:
            os.unlink(rtmp_path)
        except OSError:
            pass
        raise _DmgReceiptPreSwapError(f"Could not stat staged DMG receipt {rtmp_path}: {stat_err}") from stat_err
    except BaseException:
        try:
            os.unlink(rtmp_path)
        except OSError:
            pass
        raise
    if orig_snap is None:
        if not _rename_excl(rtmp_path, str(target_dp)):
            try:
                os.unlink(rtmp_path)
            except OSError:
                pass
            concurrent_matches = False
            try:
                if target_dp.is_file() and not target_dp.is_symlink() and target_dp.read_bytes() == payload_bytes:
                    concurrent_matches = True
            except OSError:
                concurrent_matches = False
            if concurrent_matches:
                raise _DmgReceiptConcurrentMatchError(
                    f"Concurrent matching receipt appeared at FLUX_DMG_DIGEST_OUT ({target_dp}) before commit"
                )
            raise _DmgReceiptPreSwapError(f"Concurrent file appeared at FLUX_DMG_DIGEST_OUT ({target_dp}) before commit")
        try:
            _fsync_dir(target_dp.parent)
        except OSError as sync_err:
            raise _DmgReceiptDirSyncError(
                f"Receipt parent-directory fsync failed for {target_dp}: {sync_err}"
            ) from sync_err
        return rtmp_id
    if not _rename_swap(rtmp_path, str(target_dp)):
        try:
            os.unlink(rtmp_path)
        except OSError:
            pass
        raise _DmgReceiptPreSwapError(f"Pre-existing DMG receipt {target_dp} changed or disappeared before atomic swap")
    # B31-03: Swap succeeded — `rtmp_path` now holds whatever was at `target_dp`! Default to
    # preserving `rtmp_path` across ANY inspection or reverse-swap error until positively proven safe.
    preserve_rtmp = True
    try:
        try:
            disp_st = os.lstat(rtmp_path)
            disp_bytes = Path(rtmp_path).read_bytes()
        except OSError as inspect_err:
            # Inspection failed after swap: attempt verified reverse swap only if target_dp still
            # holds our exact generated receipt; otherwise keep `preserve_rtmp = True`!
            rev_ok = False
            try:
                ls = os.lstat(target_dp)
                if (ls.st_dev, ls.st_ino) == rtmp_id and target_dp.read_bytes() == payload_bytes:
                    if _rename_swap(rtmp_path, str(target_dp)):
                        if Path(rtmp_path).read_bytes() == payload_bytes:
                            _fsync_dir(target_dp.parent)
                            preserve_rtmp = False
                            rev_ok = True
            except OSError:
                rev_ok = False
            err_cls = _DmgReceiptReversedConflictError if rev_ok else _DmgReceiptUnreversedConflictError
            raise err_cls(
                f"Could not verify displaced DMG receipt for {target_dp} ({inspect_err})"
                + ("; restored original receipt untouched" if rev_ok else f"; preserved displaced copy at {rtmp_path}")
            ) from inspect_err
        if (disp_st.st_dev, disp_st.st_ino) != (orig_snap[0], orig_snap[1]) or disp_bytes != orig_snap[2]:
            live_ok = False
            rev_ok = False
            try:
                ls = os.lstat(target_dp)
                live_ok = (ls.st_dev, ls.st_ino) == rtmp_id and target_dp.read_bytes() == payload_bytes
            except OSError:
                live_ok = False
            if live_ok and _rename_swap(rtmp_path, str(target_dp)):
                try:
                    if Path(rtmp_path).read_bytes() == payload_bytes:
                        _fsync_dir(target_dp.parent)
                        preserve_rtmp = False
                        rev_ok = True
                except OSError:
                    preserve_rtmp = True
                    rev_ok = False
            err_cls = _DmgReceiptReversedConflictError if rev_ok else _DmgReceiptUnreversedConflictError
            raise err_cls(
                f"Pre-existing DMG receipt {target_dp} was modified concurrently before commit"
                + (f"; preserved competing copy at {rtmp_path}" if preserve_rtmp else "; restored competing copy untouched")
            )
        # Displaced file positively verified identical to `orig_snap`! Durably sync parent dir
        # BEFORE retiring `rtmp_path` so final receipt placement is crash-durable (R57 F-01, R59 B-F05).
        try:
            _fsync_dir(target_dp.parent)
        except OSError as sync_err:
            raise _DmgReceiptDirSyncError(
                f"Receipt parent-directory fsync failed for {target_dp} (displaced receipt preserved at {rtmp_path}): {sync_err}"
            ) from sync_err
        preserve_rtmp = False
        return rtmp_id
    finally:
        if not preserve_rtmp:
            try:
                if os.path.lexists(rtmp_path):
                    os.unlink(rtmp_path)
            except OSError:
                pass


def _write_pub_intent_atomic(target: Path, payload: dict) -> None:
    ifd, itmp = tempfile.mkstemp(prefix=".dmg-intent.", suffix=".tmp", dir=str(target.parent))
    try:
        with os.fdopen(ifd, "w", encoding="utf-8") as ih:
            ih.write(json.dumps(payload, sort_keys=True) + "\n")
            ih.flush()
            os.fsync(ih.fileno())
        os.replace(itmp, target)
        _fsync_dir(target.parent)
    except BaseException:
        try:
            os.unlink(itmp)
        except OSError:
            pass
        raise


dst_p = Path(dst)
pub_intent_candidate = dst_p.parent / f".{dst_p.name}.pub-intent.json"
dp: Path | None = None
dtmp: str | None = None
dp_orig_snap: tuple[int, int, bytes] | None = None
if digest_out:
    dp = Path(digest_out)
    if dp.is_symlink() or (dp.exists() and dp.is_dir()):
        sys.exit(f"❌ Invalid FLUX_DMG_DIGEST_OUT destination (symlink or directory): {digest_out}")
    if _collides(dst_p, dp):
        sys.exit(f"❌ FLUX_DMG_DIGEST_OUT ({digest_out}) collides with DMG output path ({dst})")
    if _collides(pub_intent_candidate, dp):
        sys.exit(f"❌ FLUX_DMG_DIGEST_OUT ({digest_out}) aliases DMG publication intent path ({pub_intent_candidate})")
    if dp.is_file():
        if _parse_dmg_digest_receipt(dp) is None:
            sys.exit(
                f"❌ Refusing to overwrite unrecognized regular file at FLUX_DMG_DIGEST_OUT ({digest_out}); "
                "destination must be absent, empty, or an existing DMG digest receipt."
            )
        st_dp = os.lstat(dp)
        dp_orig_snap = (st_dp.st_dev, st_dp.st_ino, dp.read_bytes())
    # B25-02 & B26-11: Re-verify FLUX_DMG_DIGEST_OUT against ALL frozen manifests & evidence
    # (including prep-intent-v*.json, publication-status*.txt, homebrew-verified*.json) right before placement!
    art_dir = repo_root / "build/artifacts"
    if art_dir.is_dir():
        dp_canon = _canonical_path(digest_out)
        mfs = sorted(art_dir.glob("release-manifest-v*.json"))
        latest_mf = art_dir / "release-manifest.json"
        if latest_mf.is_file():
            mfs.append(latest_mf)
        reserved_ev = (
            mfs
            + sorted(art_dir.glob("publication-checkpoint-v*.json"))
            + sorted(art_dir.glob("prep-v*.json"))
            + sorted(art_dir.glob("prep-intent-v*.json"))
            + sorted(art_dir.glob("publication-status*.txt"))
            + sorted(art_dir.glob("homebrew-verified*.json"))
        )
        for ev in reserved_ev:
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

    # B26-09, B26-10, B27-06, B27-08, B27-09, B27-10: Always reconcile any pre-existing
    # destination publication intent BEFORE choosing receipt vs standalone mode so an unbound
    # run never overwrites a pending receipt-backed transaction!
    pass

# Reconcile pre-existing destination publication intent unconditionally (even when dp is None, B27-09 & R61 B-F04).
if os.path.islink(pub_intent_candidate) or os.path.isdir(pub_intent_candidate):
    sys.exit(f"❌ Invalid existing DMG publication intent (symlink or directory): {pub_intent_candidate}")
if pub_intent_candidate.is_file():
    try:
        old_int = json.loads(pub_intent_candidate.read_text(encoding="utf-8"))
    except Exception as exc:
        sys.exit(f"❌ Unreadable prior DMG publication intent {pub_intent_candidate} ({exc}); refusing to overwrite.")
    if not isinstance(old_int, dict) or not isinstance(old_int.get("sha256"), str):
        sys.exit(f"❌ Malformed prior DMG publication intent {pub_intent_candidate}; refusing to overwrite.")
    old_dp_raw = old_int.get("digest_path")
    old_is_standalone = (old_dp_raw is None)
    if dp is None and not old_is_standalone:
        sys.exit(
            f"❌ Unresolved receipt-backed DMG publication intent exists at {pub_intent_candidate}; "
            "re-run with FLUX_DMG_DIGEST_OUT to reconcile it before running standalone packaging."
        )
    old_sha = old_int["sha256"]
    old_size = old_int.get("size")
    old_prev = old_int.get("prev_backup")
    old_prev_dev = old_int.get("prev_dev")
    old_prev_ino = old_int.get("prev_ino")
    old_had_prev = bool(old_int.get("had_prev")) or bool(old_prev) or (old_prev_dev is not None and old_prev_ino is not None)
    old_stg_path = old_int.get("staged_path")
    old_stg_dev = old_int.get("staged_dev")
    old_stg_ino = old_int.get("staged_ino")
    old_dp = Path(old_dp_raw) if isinstance(old_dp_raw, str) and old_dp_raw else (None if old_is_standalone else dp)

    def _cleanup_verified_old_prev() -> tuple[bool, str]:
        """B30-18: Return `(True, '')` ONLY when any verified predecessor backup is absent or
        cleanly unlinked; retain intent on unlink error or identity mismatch."""
        if not isinstance(old_prev, str) or not old_prev or not os.path.lexists(old_prev):
            return True, ""
        if os.path.islink(old_prev) or os.path.isdir(old_prev):
            return False, f"unexpected backup type at {old_prev}"
        if old_prev_dev is not None and old_prev_ino is not None:
            try:
                st_op = os.lstat(old_prev)
            except OSError as exc:
                return False, f"could not stat backup {old_prev}: {exc}"
            if (st_op.st_dev, st_op.st_ino) != (old_prev_dev, old_prev_ino):
                return False, f"backup {old_prev} identity changed"
        try:
            if os.environ.get("FLUX_TEST_FAIL_DMG_BACKUP_UNLINK") == "1":
                raise OSError("injected DMG backup unlink failure")
            os.unlink(old_prev)
            return True, ""
        except OSError as exc:
            return False, f"failed to unlink backup {old_prev}: {exc}"

    def _remove_verified_unused_candidate() -> None:
        try:
            if os.path.lexists(src) and not os.path.islink(src):
                st_cur_src = os.lstat(src)
                if stat.S_ISREG(st_cur_src.st_mode) and (st_cur_src.st_dev, st_cur_src.st_ino) == (st_src.st_dev, st_src.st_ino):
                    os.unlink(src)
        except OSError:
            pass

    # Case 1 (B26-10, B27-08 & B30-18 cleanup-only retry): Both live DMG and live receipt already
    # match old_int AND old_rec binds this exact destination! Keep committed pair intact and retain
    # intent whenever verified backup unlink fails!
    live_dst_matches_old = (
        dst_p.is_file()
        and not dst_p.is_symlink()
        and dst_p.stat().st_size == old_size
        and _file_sha256(dst_p) == old_sha
    )
    old_rec = _parse_dmg_digest_receipt(old_dp) if (old_dp is not None and old_dp.is_file() and not old_dp.is_symlink()) else None
    live_dp_matches_old = (
        not old_is_standalone
        and isinstance(old_rec, dict)
        and old_rec.get("sha256") == old_sha
        and old_rec.get("size") == old_size
        and isinstance(old_rec.get("dmg_path"), str)
        and _same_target(_canonical_path(old_rec["dmg_path"]), _canonical_path(str(dst_p)))
    )
    same_requested_receipt = (
        old_is_standalone and dp is None
    ) or (
        old_dp is not None and dp is not None and _same_target(_canonical_path(str(old_dp)), _canonical_path(str(dp)))
    )
    # B35-15: Record and verify BOTH staged candidate DMG and staged receipt temporary file so
    # EVERY recoverable intent branch removes verified unused staged artifacts and empty private
    # staging directories before retiring the intent, while preserving any mismatched paths!
    old_rcpt_path = old_int.get("staged_receipt_path")
    old_rcpt_dev = old_int.get("staged_receipt_dev")
    old_rcpt_ino = old_int.get("staged_receipt_ino")
    old_stg_dir = old_int.get("staged_parent_dir")

    def _cleanup_verified_planned_stage_artifacts() -> None:
        mismatches: list[str] = []
        same_as_current_src = False
        if isinstance(old_stg_path, str) and old_stg_path and os.path.lexists(old_stg_path):
            try:
                st_os = os.lstat(old_stg_path)
                if (st_os.st_dev, st_os.st_ino) == (st_src.st_dev, st_src.st_ino):
                    # Retry is reusing this exact staged DMG as its current candidate input; do not delete it!
                    same_as_current_src = True
                elif (
                    not stat.S_ISLNK(st_os.st_mode)
                    and stat.S_ISREG(st_os.st_mode)
                    and old_stg_dev is not None
                    and old_stg_ino is not None
                    and (st_os.st_dev, st_os.st_ino) == (old_stg_dev, old_stg_ino)
                    and st_os.st_size == old_size
                    and _file_sha256(Path(old_stg_path)) == old_sha
                ):
                    os.unlink(old_stg_path)
                else:
                    mismatches.append(f"staged DMG {old_stg_path}")
            except OSError as exc:
                mismatches.append(f"staged DMG {old_stg_path} ({exc})")
        if isinstance(old_rcpt_path, str) and old_rcpt_path and os.path.lexists(old_rcpt_path):
            try:
                st_or = os.lstat(old_rcpt_path)
                if (
                    not stat.S_ISLNK(st_or.st_mode)
                    and stat.S_ISREG(st_or.st_mode)
                    and old_rcpt_dev is not None
                    and old_rcpt_ino is not None
                    and (st_or.st_dev, st_or.st_ino) == (old_rcpt_dev, old_rcpt_ino)
                ):
                    os.unlink(old_rcpt_path)
                else:
                    mismatches.append(f"staged receipt {old_rcpt_path}")
            except OSError as exc:
                mismatches.append(f"staged receipt {old_rcpt_path} ({exc})")
        if (
            not same_as_current_src
            and isinstance(old_stg_dir, str)
            and old_stg_dir
            and os.path.isdir(old_stg_dir)
            and not os.path.islink(old_stg_dir)
        ):
            old_stg_p = Path(old_stg_dir)
            if (
                old_stg_p.parent == dst_p.parent
                and (old_stg_p.name.startswith(f".{dst_p.name}.stage.") or old_stg_p.name.startswith(".dmg-stage."))
            ):
                try:
                    os.rmdir(old_stg_dir)
                except OSError:
                    pass
        if mismatches:
            sys.stderr.write(
                f"⚠️  Preserved mismatched staged artifact(s) during DMG intent recovery: {', '.join(mismatches)}\n"
            )

    if live_dst_matches_old and (live_dp_matches_old or old_is_standalone):
        # R59 B-F05, R60 B-F02 & R61 B-F04: Ensure both DMG and (if any) receipt parent directories
        # are durably synced BEFORE retiring the prior DMG backup and publication intent.
        try:
            _fsync_dir(dst_p.parent)
            if old_dp is not None:
                old_dp_parent = Path(old_dp).parent
                if not _same_target(_canonical_path(str(old_dp_parent)), _canonical_path(str(dst_p.parent))):
                    _fsync_dir(old_dp_parent)
        except OSError as rec_sync_err:
            _remove_verified_unused_candidate()
            sys.stderr.write(
                f"❌ Committed DMG and receipt pair is readable, but directory fsync failed during recovery "
                f"({rec_sync_err}); keeping prior backup and publication intent {pub_intent_candidate} intact.\n"
            )
            raise SystemExit(1)
        bak_cleaned, bak_err = _cleanup_verified_old_prev()
        if not bak_cleaned:
            _remove_verified_unused_candidate()
            sys.stderr.write(
                f"❌ Committed DMG and receipt pair is intact, but prior backup cleanup is still pending "
                f"({bak_err}); retained publication intent {pub_intent_candidate} for retry.\n"
            )
            raise SystemExit(1)
        pub_intent_candidate.unlink(missing_ok=True)
        if old_sha == actual_sha and old_size == expected["size"]:
            if same_requested_receipt:
                # B27-08: Exact same destination + receipt (or standalone) already committed; verify & remove
                # our unused rebuilt stage DMG before succeeding!
                _remove_verified_unused_candidate()
                raise SystemExit(0)
            if dp is not None:
                # Requested receipt path changed (or added)! Write the requested receipt via checked placement
                # and verify & remove our unused rebuilt stage DMG instead of skipping the receipt!
                dp.parent.mkdir(parents=True, exist_ok=True)
                rfd, rtmp = tempfile.mkstemp(prefix=".dmg-sha.", suffix=".tmp", dir=str(dp.parent))
                try:
                    rpayload_bytes = (json.dumps({"dmg_path": dst, "sha256": actual_sha, "size": expected["size"]}, sort_keys=True) + "\n").encode("utf-8")
                    with os.fdopen(rfd, "wb") as rh:
                        rh.write(rpayload_bytes)
                        rh.flush()
                        os.fsync(rh.fileno())
                    _publish_checked_dmg_receipt(rtmp, dp, dp_orig_snap, rpayload_bytes)
                except BaseException:
                    try:
                        if os.path.lexists(rtmp) and Path(rtmp).read_bytes() == rpayload_bytes:
                            os.unlink(rtmp)
                    except OSError:
                        pass
                    raise
                _remove_verified_unused_candidate()
                raise SystemExit(0)
        # Refresh pre-existing receipt snapshot if dp was updated by the reconciled commit.
        if dp is not None and dp.is_file():
            st_dp = os.lstat(dp)
            dp_orig_snap = (st_dp.st_dev, st_dp.st_ino, dp.read_bytes())
    elif not os.path.lexists(dst_p) and old_had_prev and isinstance(old_prev, str) and old_prev and os.path.isfile(old_prev) and not os.path.islink(old_prev):
        # Case 2 (B26-09 & B35-15 interrupted between backup move and candidate placement): restore verified backup
        # and remove verified unused staged candidate + staged receipt before retiring the intent!
        st_op = os.lstat(old_prev)
        if old_prev_dev is not None and old_prev_ino is not None and (st_op.st_dev, st_op.st_ino) != (old_prev_dev, old_prev_ino):
            sys.exit(f"❌ Prior DMG backup {old_prev} identity mismatch during intent recovery; preserving untouched.")
        if not _rename_excl(old_prev, str(dst_p)):
            sys.exit(f"❌ Could not restore prior DMG backup {old_prev} to {dst_p} during intent recovery; preserving untouched.")
        _fsync_dir(dst_p.parent)
        _cleanup_verified_planned_stage_artifacts()
        pub_intent_candidate.unlink(missing_ok=True)
    elif (
        not os.path.lexists(dst_p)
        and not old_had_prev
        and (
            (
                isinstance(old_stg_path, str)
                and old_stg_path
                and os.path.isfile(old_stg_path)
                and not os.path.islink(old_stg_path)
                and old_stg_dev is not None
                and old_stg_ino is not None
                and (os.lstat(old_stg_path).st_dev, os.lstat(old_stg_path).st_ino) == (old_stg_dev, old_stg_ino)
                and os.lstat(old_stg_path).st_size == old_size
                and _file_sha256(Path(old_stg_path)) == old_sha
            )
            or (
                isinstance(old_stg_path, str)
                and old_stg_path
                and not os.path.lexists(old_stg_path)
            )
        )
        and not live_dp_matches_old
    ):
        # Case 2b (B27-06 & B35-15): Interrupted first publication BEFORE candidate placement.
        _cleanup_verified_planned_stage_artifacts()
        pub_intent_candidate.unlink(missing_ok=True)
    elif (
        dst_p.is_file()
        and not dst_p.is_symlink()
        and old_had_prev
        and old_prev_dev is not None
        and old_prev_ino is not None
        and (os.lstat(dst_p).st_dev, os.lstat(dst_p).st_ino) == (old_prev_dev, old_prev_ino)
        and (not old_prev or not os.path.lexists(old_prev))
    ):
        # Case 3 (B35-15 interrupted before displacing previous DMG): clean verified unused staged
        # candidate + staged receipt before retiring stale planned intent!
        _cleanup_verified_planned_stage_artifacts()
        pub_intent_candidate.unlink(missing_ok=True)
    elif (
        dst_p.is_file()
        and not dst_p.is_symlink()
        and old_stg_dev is not None
        and old_stg_ino is not None
        and (os.lstat(dst_p).st_dev, os.lstat(dst_p).st_ino) == (old_stg_dev, old_stg_ino)
        and _file_sha256(dst_p) == old_sha
    ):
        # Case 4 (interrupted after placing candidate DMG before receipt rename): roll back safely!
        # B27-10: If a predecessor was recorded (`old_had_prev`), verify that backup is present,
        # non-symlinked, regular, and matches `(old_prev_dev, old_prev_ino)` BEFORE quarantining
        # or removing the sole remaining candidate DMG!
        if old_had_prev:
            if not (isinstance(old_prev, str) and old_prev and os.path.isfile(old_prev) and not os.path.islink(old_prev)):
                sys.exit(
                    f"❌ Prior DMG backup {old_prev!r} is missing or non-regular during intent recovery; "
                    f"preserving placed candidate {dst_p} and intent {pub_intent_candidate} untouched."
                )
            st_op_pre = os.lstat(old_prev)
            if old_prev_dev is not None and old_prev_ino is not None and (st_op_pre.st_dev, st_op_pre.st_ino) != (old_prev_dev, old_prev_ino):
                sys.exit(
                    f"❌ Prior DMG backup {old_prev} identity mismatch during intent recovery; "
                    f"preserving placed candidate {dst_p} and intent {pub_intent_candidate} untouched."
                )
        q_dir = Path(tempfile.mkdtemp(prefix=".dmg-reconcile.", dir=str(dst_p.parent)))
        q_file = q_dir / dst_p.name
        if not _rename_excl(str(dst_p), str(q_file)):
            try:
                q_dir.rmdir()
            except OSError:
                pass
            sys.exit(f"❌ Could not quarantine uncommitted DMG {dst_p} during intent recovery; preserving untouched.")
        st_q = os.lstat(q_file)
        if (st_q.st_dev, st_q.st_ino) != (old_stg_dev, old_stg_ino) or _file_sha256(q_file) != old_sha:
            if _rename_excl(str(q_file), str(dst_p)):
                _fsync_dir(dst_p.parent)
            sys.exit(f"❌ Live DMG at {dst_p} changed during intent recovery; preserving untouched.")
        if old_had_prev:
            if not isinstance(old_prev, str):
                if _rename_excl(str(q_file), str(dst_p)):
                    _fsync_dir(dst_p.parent)
                sys.exit(f"❌ Missing prior DMG backup path for {dst_p}; preserving untouched.")
            if not _rename_excl(old_prev, str(dst_p)):
                if _rename_excl(str(q_file), str(dst_p)):
                    _fsync_dir(dst_p.parent)
                sys.exit(f"❌ Could not restore prior DMG backup {old_prev} to {dst_p}; preserving untouched.")
            _fsync_dir(dst_p.parent)
        else:
            _fsync_dir(dst_p.parent)
        try:
            q_file.unlink(missing_ok=True)
            q_dir.rmdir()
        except OSError:
            pass
        _cleanup_verified_planned_stage_artifacts()
        pub_intent_candidate.unlink(missing_ok=True)
    else:
        sys.exit(
            f"❌ Unresolved ambiguous DMG publication intent exists at {pub_intent_candidate}; "
            "resolve manually before overwriting."
        )

if dp is not None:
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

# B26-09 & B33-34: Cover backup planning, intent persistence, AND placement with ONE owned-temp
# cleanup scope so a failure during backup planning or intent rename NEVER strands `.dmg-sha.*.tmp`!
prev_backup: str | None = None
prev_backup_dev_ino: tuple[int, int] | None = None
prev_displaced = False
pub_intent_path: Path | None = None
intent_installed_by_this_run = False
dmg_replaced = False
publication_committed = False
rollback_verified = False
displaced_conflict_recorded = False
receipt_payload_bytes: bytes | None = None
commit_deferred_sigs: list[int] = []
try:
    dst_p.parent.mkdir(parents=True, exist_ok=True)
    # R60 B-F01: Preserve any pre-existing destination DMG via an exclusive backup INDEPENDENTLY
    # of optional `FLUX_DMG_DIGEST_OUT` so a post-replace verification or directory-fsync failure
    # in standalone `make dmg` / `--output` restores the original image cleanly instead of deleting both!
    if os.path.lexists(dst):
        st_prev = os.lstat(dst)
        prev_backup_dev_ino = (st_prev.st_dev, st_prev.st_ino)
        bfd, prev_backup = tempfile.mkstemp(prefix=".dmg-prev.", suffix=".bak", dir=str(dst_p.parent))
        os.close(bfd)
        os.unlink(prev_backup)

    # R61 B-F04: Persist and sync the destination/candidate/predecessor publication intent for
    # standalone replacement as well as receipt-backed publication so an interruption right after
    # moving the previous DMG to `.dmg-prev.*.bak` reconciles cleanly on retry!
    if dp is not None or prev_backup is not None:
        st_dtmp_intent = os.lstat(dtmp) if dtmp is not None else None
        src_parent_dir = str(Path(src).parent)
        ifd, itmp = tempfile.mkstemp(prefix=".dmg-intent.", suffix=".tmp", dir=str(dst_p.parent))
        try:
            with os.fdopen(ifd, "w", encoding="utf-8") as ih:
                ih.write(json.dumps({
                    "dmg_path": str(dst_p),
                    "digest_path": str(dp) if dp is not None else None,
                    "standalone": (dp is None),
                    "staged_path": str(src),
                    "staged_parent_dir": src_parent_dir,
                    "staged_dev": st_src.st_dev,
                    "staged_ino": st_src.st_ino,
                    "staged_receipt_path": dtmp,
                    "staged_receipt_dev": st_dtmp_intent.st_dev if st_dtmp_intent else None,
                    "staged_receipt_ino": st_dtmp_intent.st_ino if st_dtmp_intent else None,
                    "sha256": actual_sha,
                    "size": expected["size"],
                    "had_prev": (prev_backup is not None),
                    "prev_backup": prev_backup,
                    "prev_dev": prev_backup_dev_ino[0] if prev_backup_dev_ino else None,
                    "prev_ino": prev_backup_dev_ino[1] if prev_backup_dev_ino else None,
                }, sort_keys=True) + "\n")
                ih.flush()
                os.fsync(ih.fileno())
            if os.environ.get("FLUX_TEST_FAIL_DMG_INTENT_RENAME") == "1":
                raise OSError("injected DMG intent rename failure")
            os.replace(itmp, pub_intent_candidate)
            _fsync_dir(pub_intent_candidate.parent)
            pub_intent_path = pub_intent_candidate
            intent_installed_by_this_run = True
            if os.environ.get("FLUX_TEST_STOP_AFTER_DMG_INTENT") == "1":
                os._exit(97)
        except BaseException:
            try:
                os.unlink(itmp)
            except OSError:
                pass
            raise

    if prev_backup is not None:
        if not _rename_excl(dst, prev_backup):
            raise OSError(f"Could not displace previous DMG {dst} to exclusive backup {prev_backup}")
        # B30-11: Mark displacement IMMEDIATELY after the backup move so no exception path can
        # drop the recovery intent while a displaced DMG exists at `prev_backup`!
        prev_displaced = True
        _fsync_dir(dst_p.parent)
        st_bak = os.lstat(prev_backup)
        actual_bak_id = (st_bak.st_dev, st_bak.st_ino)
        if prev_backup_dev_ino is not None and actual_bak_id != prev_backup_dev_ino:
            # Verify BOTH exclusive restore return AND restored destination identity before clearing
            # intent; on conflict (dst reoccupied) retain an explicit conflict record with BOTH paths!
            restored_excl = _rename_excl(prev_backup, dst)
            restored_id_ok = False
            if restored_excl:
                try:
                    _fsync_dir(dst_p.parent)
                    st_rest = os.lstat(dst)
                    restored_id_ok = (st_rest.st_dev, st_rest.st_ino) == actual_bak_id
                except OSError:
                    restored_id_ok = False
            if restored_excl and restored_id_ok:
                prev_displaced = False
                prev_backup = None
                if intent_installed_by_this_run and pub_intent_path is not None:
                    pub_intent_path.unlink(missing_ok=True)
                    pub_intent_path = None
                raise RuntimeError(
                    f"Displaced previous DMG identity changed before backup (expected {prev_backup_dev_ino}, "
                    f"observed {actual_bak_id}); restored concurrent DMG back to {dst}"
                )
            displaced_conflict_recorded = True
            if pub_intent_path is not None:
                try:
                    _write_pub_intent_atomic(pub_intent_path, {
                        "status": "displaced_conflict",
                        "dmg_path": str(dst_p),
                        "digest_path": str(dp) if dp is not None else None,
                        "staged_path": str(src),
                        "staged_dev": st_src.st_dev,
                        "staged_ino": st_src.st_ino,
                        "sha256": actual_sha,
                        "size": expected["size"],
                        "had_prev": True,
                        "prev_backup": prev_backup,
                        "prev_dev": actual_bak_id[0],
                        "prev_ino": actual_bak_id[1],
                        "expected_prev_dev": prev_backup_dev_ino[0],
                        "expected_prev_ino": prev_backup_dev_ino[1],
                    })
                except OSError:
                    pass
            raise RuntimeError(
                f"Displaced previous DMG identity changed and exclusive restore to {dst} failed (destination occupied); "
                f"preserving live occupant at {dst}, displaced replacement at {prev_backup}"
                + (f", and conflict record at {pub_intent_path}" if pub_intent_path is not None else "")
            )
        if os.environ.get("FLUX_TEST_STOP_AFTER_DMG_BACKUP") == "1":
            os._exit(98)

    if not _rename_excl(src, dst):
        raise OSError(f"Refusing to overwrite concurrent DMG occupant at {dst}")
    dmg_replaced = True
    _fsync_dir(dst_p.parent)

    if os.environ.get("FLUX_TEST_DMG_READY_FILE"):
        Path(os.environ["FLUX_TEST_DMG_READY_FILE"]).write_text("ready\n", encoding="utf-8")
    if os.environ.get("FLUX_TEST_DMG_RELEASE_FILE"):
        import time as _t_dmg
        _dl_dmg = _t_dmg.monotonic() + 10.0
        while _t_dmg.monotonic() < _dl_dmg and not Path(os.environ["FLUX_TEST_DMG_RELEASE_FILE"]).exists():
            _t_dmg.sleep(0.02)

    st_dst = os.lstat(dst)
    if (
        not stat.S_ISREG(st_dst.st_mode)
        or (st_dst.st_dev, st_dst.st_ino) != (st_src.st_dev, st_src.st_ino)
        or st_dst.st_size != expected["size"]
        or _file_sha256(dst_p) != actual_sha
    ):
        raise RuntimeError(f"Published DMG at {dst} does not match staged file identity or content digest")
    if dp is not None and dtmp is not None:
        if os.environ.get("FLUX_TEST_STOP_AFTER_DMG_PLACE") == "1":
            # Simulate hard stop between DMG placement and receipt rename (leaving intent journal intact).
            os._exit(99)
        if os.environ.get("FLUX_TEST_FAIL_DMG_RECEIPT_RENAME") == "1":
            raise OSError("injected DMG receipt rename failure")
        # B31-03 & B35-09: Transfer exclusive cleanup ownership of `dtmp` AND defer catchable
        # signals across receipt installation/exchange AND the `publication_committed = True` handoff
        # so SIGINT right after installing the receipt can NEVER roll back the DMG while stranding the receipt!
        receipt_tmp_owned = dtmp
        receipt_payload_bytes = Path(receipt_tmp_owned).read_bytes()
        receipt_committed_dev_ino: tuple[int, int] | None = None
        receipt_durably_committed = False
        dtmp = None
        import signal as _dmg_signal
        _prev_commit_handlers: dict[int, object] = {}
        def _on_commit_sig(signum, _frame):
            commit_deferred_sigs.append(signum)
        for _sn in ("SIGINT", "SIGTERM", "SIGHUP"):
            _s = getattr(_dmg_signal, _sn, None)
            if _s is not None:
                try:
                    _prev_commit_handlers[_s] = _dmg_signal.getsignal(_s)
                    _dmg_signal.signal(_s, _on_commit_sig)
                except (ValueError, OSError):
                    pass
        try:
            receipt_committed_dev_ino = _publish_checked_dmg_receipt(receipt_tmp_owned, dp, dp_orig_snap, receipt_payload_bytes)
            receipt_durably_committed = True
            if os.environ.get("FLUX_TEST_SIGINT_AFTER_DMG_RECEIPT_COMMIT") == "1":
                os.kill(os.getpid(), _dmg_signal.SIGINT)
            elif os.environ.get("FLUX_TEST_SIGTERM_AFTER_DMG_RECEIPT_COMMIT") == "1":
                os.kill(os.getpid(), _dmg_signal.SIGTERM)
            elif os.environ.get("FLUX_TEST_SIGHUP_AFTER_DMG_RECEIPT_COMMIT") == "1":
                os.kill(os.getpid(), _dmg_signal.SIGHUP)
            publication_committed = True
        finally:
            for _s, _h in _prev_commit_handlers.items():
                try:
                    _dmg_signal.signal(_s, _h)
                except (ValueError, OSError):
                    pass
    else:
        publication_committed = True
except BaseException as outer_exc:
    # R59 B-F05, R42 F-05 & R62 PC-F01: Distinguish a post-placement receipt dir-sync failure,
    # an un-reversed post-swap receipt conflict, OR a concurrent matching receipt at `target_dp`
    # from a confirmed durable commit! NEVER roll back a matching live pair and NEVER infer
    # `publication_committed` or discard `prev_backup` / `pub_intent_path`!
    if isinstance(outer_exc, (_DmgReceiptDirSyncError, _DmgReceiptUnreversedConflictError, _DmgReceiptConcurrentMatchError)):
        if dtmp is not None:
            try:
                os.unlink(dtmp)
            except OSError:
                pass
        sys.stderr.write(
            f"⚠️  DMG receipt commit was not finalized cleanly ({outer_exc}); keeping live DMG ({dst}), "
            f"receipt ({dp}), prior backup ({prev_backup}), and publication intent ({pub_intent_path}) intact.\n"
        )
        raise
    # B35-09, R42 F-05 & R62 PC-F01: Only infer `publication_committed = True` when
    # `_publish_checked_dmg_receipt` actually returned a durably synced `(dev, ino)` AND both the
    # live receipt inode+bytes and live DMG inode+digest still match! Pre-swap / reversed-conflict
    # failures must ALWAYS fall through to DMG rollback without discarding `prev_backup`.
    if (
        not publication_committed
        and not isinstance(outer_exc, (_DmgReceiptPreSwapError, _DmgReceiptReversedConflictError))
        and locals().get("receipt_durably_committed") is True
        and locals().get("receipt_committed_dev_ino") is not None
        and dp is not None
        and receipt_payload_bytes is not None
        and dmg_replaced
        and dp.is_file()
        and not dp.is_symlink()
        and dst_p.is_file()
        and not dst_p.is_symlink()
    ):
        pair_already_committed = False
        try:
            st_live_dmg = os.lstat(dst_p)
            st_live_dp = os.lstat(dp)
            if (
                (st_live_dp.st_dev, st_live_dp.st_ino) == locals().get("receipt_committed_dev_ino")
                and dp.read_bytes() == receipt_payload_bytes
                and (st_live_dmg.st_dev, st_live_dmg.st_ino) == (st_src.st_dev, st_src.st_ino)
                and _file_sha256(dst_p) == actual_sha
            ):
                pair_already_committed = True
        except OSError:
            pair_already_committed = False
        if pair_already_committed:
            publication_committed = True
    if dtmp is not None:
        try:
            os.unlink(dtmp)
        except OSError:
            pass
    if publication_committed:
        # R42 F-05: Verified committed pair MUST exclude ALL pre-commit rollback/quarantine,
        # including if backup or intent cleanup fails. Clean up verified backup/intent best-effort
        # while keeping intent intact on any cleanup error, then re-raise the triggering exception.
        backup_cleanup_ok = True
        if prev_displaced and prev_backup is not None and os.path.lexists(prev_backup):
            try:
                if os.path.islink(prev_backup) or os.path.isdir(prev_backup):
                    raise OSError(f"unexpected backup type at {prev_backup}")
                st_pb = os.lstat(prev_backup)
                if prev_backup_dev_ino is not None and (st_pb.st_dev, st_pb.st_ino) != prev_backup_dev_ino:
                    raise OSError(f"backup {prev_backup} identity changed before cleanup")
                if os.environ.get("FLUX_TEST_FAIL_DMG_BACKUP_UNLINK") == "1":
                    raise OSError("injected DMG backup unlink failure")
                os.unlink(prev_backup)
            except OSError as bak_rm_exc:
                backup_cleanup_ok = False
                sys.stderr.write(
                    f"⚠️  DMG and receipt are committed and verified, but failed to remove prior DMG backup "
                    f"{prev_backup} ({bak_rm_exc}); keeping verified pair and intent intact.\n"
                )
        if backup_cleanup_ok and intent_installed_by_this_run and pub_intent_path is not None:
            try:
                if os.environ.get("FLUX_TEST_FAIL_DMG_INTENT_UNLINK") == "1":
                    raise OSError("injected DMG intent unlink failure")
                pub_intent_path.unlink(missing_ok=True)
                pub_intent_path = None
            except OSError as cleanup_exc:
                sys.stderr.write(
                    f"⚠️  DMG and receipt are committed and verified, but failed to retire publication intent "
                    f"{pub_intent_path} ({cleanup_exc}); keeping verified pair and intent intact.\n"
                )
        raise
    if dmg_replaced and os.path.lexists(dst):
        # B26-02: Isolate whatever currently occupies `dst` into a preserved quarantine via
        # exclusive rename and check its identity THERE before allowing cleanup or restoring
        # `prev_backup`! NEVER move another writer's replacement into `src`!
        q_dir: Path | None = None
        q_file: Path | None = None
        try:
            q_dir = Path(tempfile.mkdtemp(prefix=".dmg-quarantine.", dir=str(dst_p.parent)))
            q_file = q_dir / dst_p.name
            if not _rename_excl(dst, str(q_file)):
                raise OSError(f"Could not quarantine live DMG at {dst}")
            st_q = os.lstat(q_file)
            if (
                stat.S_ISREG(st_q.st_mode)
                and (st_q.st_dev, st_q.st_ino) == (st_src.st_dev, st_src.st_ino)
                and st_q.st_size == expected["size"]
                and _file_sha256(q_file) == actual_sha
            ):
                # B27-10: If a predecessor was displaced (`prev_displaced`), verify `prev_backup`
                # still exists as a regular non-symlink matching `prev_backup_dev_ino` BEFORE
                # unlinking or moving away the sole remaining placed candidate!
                if prev_displaced:
                    if not (prev_backup is not None and os.path.isfile(prev_backup) and not os.path.islink(prev_backup)):
                        raise OSError(f"Required prior DMG backup {prev_backup!r} disappeared before rollback; preserving placed candidate and intent")
                    st_pb_chk = os.lstat(prev_backup)
                    if prev_backup_dev_ino is not None and (st_pb_chk.st_dev, st_pb_chk.st_ino) != prev_backup_dev_ino:
                        raise OSError(f"Prior DMG backup {prev_backup} identity mismatch before rollback; preserving placed candidate and intent")
                # Verified OUR unmodified staged DMG! Move back to src (or unlink) and restore prev_backup exclusively!
                if not _rename_excl(str(q_file), src):
                    q_file.unlink(missing_ok=True)
                try:
                    q_dir.rmdir()
                except OSError:
                    pass
                q_dir = None
                q_file = None
                if prev_displaced:
                    if prev_backup is None:
                        raise OSError("Missing displaced previous DMG backup path during rollback")
                    if os.environ.get("FLUX_TEST_FAIL_DMG_ROLLBACK_RESTORE") == "1":
                        raise OSError("injected DMG rollback restore failure")
                    if not _rename_excl(prev_backup, dst):
                        raise OSError(f"Destination {dst} reoccupied concurrently before backup restore")
                    _fsync_dir(dst_p.parent)
                    st_restored = os.lstat(dst)
                    if prev_backup_dev_ino is None or (st_restored.st_dev, st_restored.st_ino) == prev_backup_dev_ino:
                        rollback_verified = True
                        prev_backup = None
                        if intent_installed_by_this_run and pub_intent_path is not None:
                            pub_intent_path.unlink(missing_ok=True)
                            pub_intent_path = None
                    else:
                        raise OSError("restored DMG identity verification mismatch")
                else:
                    _fsync_dir(dst_p.parent)
                    rollback_verified = not os.path.lexists(dst)
                    if rollback_verified and intent_installed_by_this_run and pub_intent_path is not None:
                        pub_intent_path.unlink(missing_ok=True)
                        pub_intent_path = None
            else:
                # B26-02: Foreign replacement by another writer! Restore it to `dst` without
                # overwriting any third occupant; if `dst` is already reoccupied, preserve it in `q_file`!
                if _rename_excl(str(q_file), dst):
                    try:
                        _fsync_dir(dst_p.parent)
                    except OSError:
                        pass
                    try:
                        q_dir.rmdir()
                    except OSError:
                        pass
                    preserved_foreign = dst
                else:
                    preserved_foreign = str(q_file)
                sys.stderr.write(
                    f"⚠️  Concurrent replacement detected at {dst} during DMG rollback; preserved replacement at {preserved_foreign}"
                    + (f" and preserving backup at {prev_backup}." if (prev_displaced and prev_backup) else ".")
                    + "\n"
                )
        except OSError as rb_exc:
            if q_file is not None and q_file.exists():
                if _rename_excl(str(q_file), dst):
                    try:
                        _fsync_dir(dst_p.parent)
                    except OSError:
                        pass
                    try:
                        if q_dir is not None:
                            q_dir.rmdir()
                    except OSError:
                        pass
            if prev_displaced and prev_backup is not None and os.path.lexists(prev_backup):
                sys.stderr.write(
                    f"⚠️  Could not restore previous DMG from {prev_backup} to {dst} ({rb_exc}); "
                    f"preserving backup at {prev_backup}.\n"
                )
            else:
                sys.stderr.write(
                    f"⚠️  Could not roll back DMG at {dst} after receipt failure ({rb_exc}); "
                    f"preserving publication intent at {pub_intent_path}.\n"
                )
    elif prev_displaced and not displaced_conflict_recorded and prev_backup is not None and os.path.lexists(prev_backup):
        try:
            if os.environ.get("FLUX_TEST_FAIL_DMG_ROLLBACK_RESTORE") == "1":
                raise OSError("injected DMG rollback restore failure")
            if not _rename_excl(prev_backup, dst):
                raise OSError(f"Destination {dst} occupied before backup restore")
            _fsync_dir(dst_p.parent)
            st_restored = os.lstat(dst)
            if prev_backup_dev_ino is None or (st_restored.st_dev, st_restored.st_ino) == prev_backup_dev_ino:
                rollback_verified = True
                prev_backup = None
                if intent_installed_by_this_run and pub_intent_path is not None:
                    pub_intent_path.unlink(missing_ok=True)
                    pub_intent_path = None
            else:
                raise OSError("restored DMG identity verification mismatch")
        except OSError as rb_exc:
            sys.stderr.write(
                f"⚠️  Could not restore previous DMG from {prev_backup} to {dst} ({rb_exc}); "
                f"preserving backup at {prev_backup}.\n"
            )
    elif not dmg_replaced and not prev_displaced and intent_installed_by_this_run and pub_intent_path is not None:
        try:
            pub_intent_path.unlink(missing_ok=True)
            pub_intent_path = None
        except OSError:
            pass
    raise
finally:
    # B25-01, B26-10 & B30-18: Only clean up rollback-verified backup in `finally`; post-commit
    # backup cleanup runs explicitly below so unlink errors NEVER silently retire `pub_intent_path`!
    if rollback_verified and prev_displaced and prev_backup is not None and os.path.lexists(prev_backup):
        try:
            st_pb = os.lstat(prev_backup)
            if prev_backup_dev_ino is None or (st_pb.st_dev, st_pb.st_ino) == prev_backup_dev_ino:
                os.unlink(prev_backup)
        except OSError:
            pass

# B26-10 & B30-18: Post-commit backup removal and intent retirement happen strictly AFTER the
# commit point and rollback block. Retain `pub_intent_path` (with backup identity) and report
# pending cleanup if removing `prev_backup` fails!
if publication_committed:
    if prev_displaced and prev_backup is not None and os.path.lexists(prev_backup):
        try:
            if os.path.islink(prev_backup) or os.path.isdir(prev_backup):
                raise OSError(f"unexpected backup type at {prev_backup}")
            st_pb = os.lstat(prev_backup)
            if prev_backup_dev_ino is not None and (st_pb.st_dev, st_pb.st_ino) != prev_backup_dev_ino:
                raise OSError(f"backup {prev_backup} identity changed before cleanup")
            if os.environ.get("FLUX_TEST_FAIL_DMG_BACKUP_UNLINK") == "1":
                raise OSError("injected DMG backup unlink failure")
            os.unlink(prev_backup)
        except OSError as bak_rm_exc:
            if dp is not None:
                sys.stderr.write(
                    f"❌ DMG and receipt were committed and verified, but failed to remove prior DMG backup "
                    f"{prev_backup} ({bak_rm_exc}); keeping verified pair intact and retaining publication intent "
                    f"{pub_intent_path} for cleanup-only retry.\n"
                )
            else:
                sys.stderr.write(
                    f"❌ DMG was committed and verified at {dst}, but failed to remove prior DMG backup "
                    f"{prev_backup} ({bak_rm_exc}); keeping committed DMG, prior backup, and publication intent "
                    f"{pub_intent_path} intact.\n"
                )
            raise SystemExit(1)
    if intent_installed_by_this_run and pub_intent_path is not None:
        try:
            if os.environ.get("FLUX_TEST_FAIL_DMG_INTENT_UNLINK") == "1":
                raise OSError("injected DMG intent unlink failure")
            pub_intent_path.unlink(missing_ok=True)
        except OSError as cleanup_exc:
            sys.stderr.write(
                f"❌ DMG and receipt were committed and verified, but failed to retire publication intent "
                f"{pub_intent_path} ({cleanup_exc}); keeping verified pair intact for cleanup-only retry.\n"
            )
            raise SystemExit(1)
    # R42 F-16: After preserving the verified pair and completing safe bookkeeping, propagate any
    # deferred catchable signal (INT=130, TERM=143, HUP=129) so cancellation is never swallowed
    # into a false success banner!
    if commit_deferred_sigs:
        sig_num = commit_deferred_sigs[0]
        sys.stderr.write(
            f"⚠️  DMG and receipt were committed and verified, but publication was interrupted by signal {sig_num}; "
            f"exiting {128 + sig_num} without success banner.\n"
        )
        raise SystemExit(128 + sig_num)
PY_PUB_DMG
TMP_DMG=""
rmdir "$TMP_DMG_STAGE_DIR" 2>/dev/null || true
TMP_DMG_STAGE_DIR=""

echo ""
echo "✅ DMG created successfully at: $DMG_OUTPUT"
echo ""
