#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
if [ -f "$SCRIPT_DIR/release-repo-guard.sh" ]; then
    # shellcheck source=scripts/release-repo-guard.sh
    source "$SCRIPT_DIR/release-repo-guard.sh"
else
    resolve_canonical_release_repo() {
        local requested_repo="${RELEASE_TARGET_REPO:-xykong/flux-markdown}"
        CANONICAL_TARGET_REPO=$(printf '%s' "$requested_repo" | tr '[:upper:]' '[:lower:]')
        if [ "$CANONICAL_TARGET_REPO" != "xykong/flux-markdown" ]; then
            echo "❌ Error: Alternate RELEASE_TARGET_REPO '$requested_repo' is unsupported; release distribution is canonical-only (xykong/flux-markdown)." >&2
            return 1
        fi
        TARGET_REPO="xykong/flux-markdown"
        export TARGET_REPO CANONICAL_TARGET_REPO
    }
    require_unredirected_git_env() {
        local context="${1:-appcast generation}"
        local var_name
        for var_name in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE; do
            if [ "${!var_name+x}" = "x" ] && [ -n "${!var_name}" ]; then
                echo "❌ Error: Redirected Git environment variable ${var_name} is not supported during ${context}; unset ${var_name} and run from the target checkout." >&2
                return 1
            fi
        done
        unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE
    }
    require_unredirected_release_checkout() {
        local expected_root="$1"
        local context="${2:-appcast generation}"
        require_unredirected_git_env "$context" || return 1
        if [ "${GIT_INDEX_FILE+x}" = "x" ] && [ -n "${GIT_INDEX_FILE}" ]; then
            echo "❌ Error: Redirected Git environment variable GIT_INDEX_FILE is not supported during ${context}." >&2
            return 1
        fi
        local phys_expected phys_cwd git_top phys_top
        phys_expected=$(cd "$expected_root" && pwd -P) || return 1
        phys_cwd=$(pwd -P)
        if [ "$phys_cwd" != "$phys_expected" ]; then
            echo "❌ Error: ${context} must run from repository root ${phys_expected} (current working directory is ${phys_cwd})." >&2
            return 1
        fi
        git_top=$(git rev-parse --show-toplevel 2>/dev/null) || {
            echo "❌ Error: Could not resolve Git repository top-level during ${context}." >&2
            return 1
        }
        phys_top=$(cd "$git_top" && pwd -P) || return 1
        if [ "$phys_top" != "$phys_expected" ] || [ "$phys_top" != "$phys_cwd" ]; then
            echo "❌ Error: Git top-level (${phys_top}) disagrees with checkout root (${phys_expected}) during ${context}; refusing cross-checkout operation." >&2
            return 1
        fi
    }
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
APPCAST_FILE="$PROJECT_ROOT/appcast.xml"
EXPECTED_FEED_URL="${EXPECTED_FEED_URL:-https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml}"
# R51 F-03: Reject inherited Git redirection variables immediately before repository resolution,
# .version reads, or any appcast/digest writes.
require_unredirected_git_env "appcast generation"
resolve_canonical_release_repo

REQUIRE_PACKAGED_KEY="${APPCAST_REQUIRE_PACKAGED_KEY:-0}"
REQUIRE_TAG_CHANGELOG="${APPCAST_REQUIRE_TAG_CHANGELOG:-0}"
ALLOW_BACKFILL="${APPCAST_ALLOW_BACKFILL:-0}"
CHANGELOG_FILE_OVERRIDE=""
PACKAGED_INFO_PLIST_OVERRIDE=""
OUTPUT_SHA256_FILE="${APPCAST_DIGEST_OUT:-}"
DMG_FILE=""
DMG_ARG_PROVIDED=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --changelog-file)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "❌ Missing or empty value for --changelog-file" >&2; exit 2; }
            CHANGELOG_FILE_OVERRIDE="$2"
            shift 2
            ;;
        --from-tag)
            REQUIRE_TAG_CHANGELOG=1
            shift
            ;;
        --packaged-info-plist)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "❌ Missing or empty value for --packaged-info-plist" >&2; exit 2; }
            PACKAGED_INFO_PLIST_OVERRIDE="$2"
            shift 2
            ;;
        --require-packaged-key)
            REQUIRE_PACKAGED_KEY=1
            shift
            ;;
        --allow-backfill)
            ALLOW_BACKFILL=1
            shift
            ;;
        --output-sha256-file)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "❌ Missing or empty value for --output-sha256-file" >&2; exit 2; }
            OUTPUT_SHA256_FILE="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [--from-tag] [--changelog-file PATH] [--require-packaged-key] [--packaged-info-plist PATH] [--allow-backfill] [--output-sha256-file PATH] <path-to-dmg>"
            exit 0
            ;;
        -*)
            echo "❌ Error: Unknown option: $1" >&2
            exit 2
            ;;
        *)
            if [ "$DMG_ARG_PROVIDED" -eq 0 ]; then
                [ -n "$1" ] || { echo "❌ Error: DMG path must not be empty" >&2; exit 2; }
                DMG_FILE="$1"
                DMG_ARG_PROVIDED=1
                shift
            else
                echo "❌ Error: Unexpected argument: $1" >&2
                exit 2
            fi
            ;;
    esac
done

if [ -z "$DMG_FILE" ]; then
    echo "❌ Error: DMG file not specified" >&2
    echo "Usage: $0 <path-to-dmg>" >&2
    exit 1
fi

# R51 F-03: Bind physical script root, current directory, and Git top-level (for any Git checkout
# or `--from-tag` invocation) BEFORE reading `.version`, touching appcast, or writing receipts.
if [ "$REQUIRE_TAG_CHANGELOG" = "1" ] || git -C "$PROJECT_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    require_unredirected_release_checkout "$PROJECT_ROOT" "appcast generation"
else
    if [ "${GIT_INDEX_FILE+x}" = "x" ] && [ -n "${GIT_INDEX_FILE}" ]; then
        echo "❌ Error: Redirected Git environment variable GIT_INDEX_FILE is not supported during appcast generation." >&2
        exit 1
    fi
    PHYS_PROJECT_ROOT=$(cd "$PROJECT_ROOT" && pwd -P)
    PHYS_CWD=$(pwd -P)
    if [ "$PHYS_CWD" != "$PHYS_PROJECT_ROOT" ]; then
        echo "❌ Error: appcast generation must run from repository root ${PHYS_PROJECT_ROOT} (current working directory is ${PHYS_CWD})." >&2
        exit 1
    fi
fi

if [ ! -f "$DMG_FILE" ]; then
    echo "❌ Error: DMG file not found: $DMG_FILE" >&2
    exit 1
fi

if [ "$REQUIRE_PACKAGED_KEY" = "1" ] && [ "${SPARKLE_SKIP_KEY_VERIFY:-0}" = "1" ]; then
    echo "❌ Error: SPARKLE_SKIP_KEY_VERIFY=1 is forbidden during release publication." >&2
    exit 1
fi

# B21-13, B22-27 & B27-17: Resolve ALL effective inputs (including implicit default Sources/Markdown/Info.plist!),
# reject APPCAST_DIGEST_OUT aliasing ANY input or unrelated non-empty file, AND snapshot the original
# receipt identity/bytes at entry so even the identical-item fast path uses checked receipt publication!
SOURCE_INFO_PLIST="$PROJECT_ROOT/Sources/Markdown/Info.plist"
APPCAST_RECEIPT_SNAPSHOT_JSON=""
if [ -n "$OUTPUT_SHA256_FILE" ]; then
    APPCAST_RECEIPT_SNAPSHOT_JSON=$(python3 - "$OUTPUT_SHA256_FILE" "$APPCAST_FILE" "${APPCAST_FILE}.lock" "$DMG_FILE" "${CHANGELOG_FILE_OVERRIDE:-}" "${PACKAGED_INFO_PLIST_OVERRIDE:-}" "$SOURCE_INFO_PLIST" "$PROJECT_ROOT/CHANGELOG.md" "$PROJECT_ROOT/.version" <<'PY_CHECK_OUT_ALIAS'
import base64, json, os, re, stat, sys
from pathlib import Path

out_raw = sys.argv[1]
out_p = Path(out_raw)
if os.path.lexists(out_raw):
    pre_st = os.lstat(out_p)
    if not stat.S_ISREG(pre_st.st_mode):
        sys.exit(f"❌ Refusing to write appcast digest to {out_raw!r}: destination must be a regular file, not a symlink, directory, or special file.")
out_real = os.path.realpath(out_raw)
protected = [
    ("appcast feed", sys.argv[2]),
    ("appcast lock", sys.argv[3]),
    ("DMG input", sys.argv[4]),
    ("changelog input", sys.argv[5]),
    ("packaged Info.plist", sys.argv[6]),
    ("default source Info.plist", sys.argv[7]),
    ("CHANGELOG.md", sys.argv[8]),
    (".version", sys.argv[9]),
]
for label, cand in protected:
    if cand and out_real == os.path.realpath(cand):
        sys.exit(f"❌ Refusing to write appcast digest to {out_raw!r}: path aliases protected {label} ({cand!r}).")
# Also guard hidden lock path `.appcast.xml.lock` used by write-appcast-item.py!
appcast_p = Path(sys.argv[2])
hidden_lock = os.path.realpath(str(appcast_p.parent / f".{appcast_p.name}.lock"))
if out_real == hidden_lock:
    sys.exit(f"❌ Refusing to write appcast digest to {out_raw!r}: path aliases appcast lock ({hidden_lock!r}).")
parent_real = os.path.realpath(str(out_p.parent))
parent_st = os.stat(parent_real) if os.path.isdir(parent_real) else None
snap = {
    "raw_path": out_raw,
    "path_real": out_real,
    "parent_real": parent_real,
    "parent_dev_ino": [parent_st.st_dev, parent_st.st_ino] if parent_st is not None else None,
    "existed": False,
    "dev_ino": None,
    "bytes_b64": "",
}
if os.path.lexists(out_raw):
    st = os.lstat(out_p)
    if not stat.S_ISREG(st.st_mode):
        sys.exit(f"❌ Refusing to write appcast digest to {out_raw!r}: destination must be a regular file, not a symlink, directory, or special file.")
    if st.st_size > 128:
        sys.exit(f"❌ Refusing to overwrite existing unrelated non-empty file {out_raw!r} as APPCAST_DIGEST_OUT.")
    with open(out_p, "rb") as rf:
        existing_raw = rf.read(129)
    if len(existing_raw) > 128 or (existing_raw and not re.fullmatch(rb'[0-9a-f]{64}\r?\n?', existing_raw)):
        sys.exit(f"❌ Refusing to overwrite existing unrelated non-empty file {out_raw!r} as APPCAST_DIGEST_OUT.")
    snap = {
        "raw_path": out_raw,
        "path_real": out_real,
        "parent_real": parent_real,
        "parent_dev_ino": [parent_st.st_dev, parent_st.st_ino] if parent_st is not None else None,
        "existed": True,
        "dev_ino": [st.st_dev, st.st_ino],
        "bytes_b64": base64.b64encode(existing_raw).decode("ascii"),
    }
print(json.dumps(snap, sort_keys=True))
PY_CHECK_OUT_ALIAS
    )
    export APPCAST_RECEIPT_SNAPSHOT_JSON
fi

TMP_WORK=""
DMG_MOUNT=""
DMG_SNAPSHOT_DIR=""
DMG_SNAPSHOT=""
DMG_DEV=""
ATTACH_ATTEMPTED=0
cleanup() {
    local code=$?
    local detach_ok=true
    local detach_rc=0
    if [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        detach_ok=false
        detach_rc=125
    elif [ "${ATTACH_ATTEMPTED:-0}" -eq 1 ] || [ -n "$DMG_MOUNT" ] || [ -n "$DMG_DEV" ]; then
        if detach_dmg_mount_verified "${DMG_MOUNT:-}" "${DMG_SNAPSHOT:-}" "${DMG_DEV:-}"; then
            DMG_MOUNT=""
            DMG_DEV=""
            ATTACH_ATTEMPTED=0
        else
            detach_rc=$?
            detach_ok=false
        fi
    fi
    if [ "$detach_ok" = true ] && [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -ne 1 ] && [ -n "$DMG_SNAPSHOT_DIR" ] && [ -d "$DMG_SNAPSHOT_DIR" ]; then
        rm -rf "$DMG_SNAPSHOT_DIR" 2>/dev/null || true
        DMG_SNAPSHOT_DIR=""
        DMG_SNAPSHOT=""
    fi
    if [ -n "$TMP_WORK" ] && [ -d "$TMP_WORK" ]; then
        rm -rf "$TMP_WORK"
    fi
    if [ "$detach_ok" != true ] && [ "$code" -eq 0 ]; then
        if [ "$detach_rc" -eq 125 ] || [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
            exit 125
        fi
        exit 1
    fi
}
trap cleanup EXIT

# Find sign_update tool from Sparkle (prefer explicit env, project root, or project-scoped DerivedData).
SIGN_UPDATE=""
if [ -n "${SPARKLE_SIGN_UPDATE:-}" ]; then
    SIGN_UPDATE="$SPARKLE_SIGN_UPDATE"
elif [ -x "$PROJECT_ROOT/sign_update" ]; then
    SIGN_UPDATE="$PROJECT_ROOT/sign_update"
else
    CANDIDATES=()
    while IFS= read -r candidate; do
        [ -n "$candidate" ] && [ ! -L "$candidate" ] && CANDIDATES+=("$candidate")
    done < <(find ~/Library/Developer/Xcode/DerivedData/FluxMarkdown-* -path "*/Sparkle/bin/sign_update" -type f -perm +111 2>/dev/null | sort -u)
    if [ "${#CANDIDATES[@]}" -eq 1 ]; then
        SIGN_UPDATE="${CANDIDATES[0]}"
    elif [ "${#CANDIDATES[@]}" -gt 1 ]; then
        SIGN_DEDUP_OUT=""
        SIGN_DEDUP_RC=0
        SIGN_DEDUP_OUT=$(python3 - "${CANDIDATES[@]}" <<'PY_DEDUP_SIGN_UPDATE'
import hashlib, os, sys
paths = sys.argv[1:]
digests = {}
ordered = []
for p in paths:
    if os.path.islink(p) or not os.path.isfile(p):
        continue
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    d = h.hexdigest()
    digests.setdefault(d, []).append(p)
    ordered.append((p, d))
if len(digests) == 1 and ordered:
    only_digest = next(iter(digests))
    print(f"IDENTICAL\t{only_digest}\t{ordered[0][0]}")
    sys.exit(0)
for p, d in ordered:
    print(f"DIFF\t{d[:12]}\t{p}")
sys.exit(1)
PY_DEDUP_SIGN_UPDATE
        ) || SIGN_DEDUP_RC=$?
        if [ "$SIGN_DEDUP_RC" -eq 0 ]; then
            IFS=$'\t' read -r _SIGN_KIND _SIGN_SHA SIGN_UPDATE <<< "$SIGN_DEDUP_OUT"
            echo "ℹ️  Found ${#CANDIDATES[@]} identical sign_update binaries in DerivedData (sha256=${_SIGN_SHA:0:12}); using ${SIGN_UPDATE}" >&2
        else
            echo "❌ Error: Multiple different sign_update binaries found in DerivedData; set SPARKLE_SIGN_UPDATE explicitly:" >&2
            while IFS=$'\t' read -r _k _d _p; do
                [ -n "$_p" ] && printf '   %s (sha256=%s)\n' "$_p" "$_d" >&2
            done <<< "$SIGN_DEDUP_OUT"
            exit 1
        fi
    fi
fi

if [ -z "$SIGN_UPDATE" ] || [ ! -x "$SIGN_UPDATE" ]; then
    echo "❌ Error: sign_update tool not found" >&2
    echo "   Expected locations:" >&2
    echo "   - SPARKLE_SIGN_UPDATE=/path/to/sign_update" >&2
    echo "   - Project root: ./sign_update" >&2
    echo "   - Project DerivedData: ~/Library/Developer/Xcode/DerivedData/FluxMarkdown-.../Sparkle/bin/sign_update" >&2
    exit 1
fi

VERSION_FILE="$PROJECT_ROOT/.version"
if [ ! -f "$VERSION_FILE" ]; then
    echo "❌ Error: Version file not found: $VERSION_FILE" >&2
    exit 1
fi

FULL_VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
if ! [[ "$FULL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Error: Invalid version format in $VERSION_FILE: '$FULL_VERSION'" >&2
    exit 1
fi
BUILD_NUMBER=$(echo "$FULL_VERSION" | cut -d'.' -f3)
# B22-25: Snapshot the DMG ONCE into a private 0700 staging directory, verify its digest against
# FLUX_EXPECTED_DMG_SHA256 when provided, and use THAT EXACT private snapshot for size, sign_update,
# DMG mounting, and Ed25519 verification so a same-size replacement mid-generation can NEVER split
# what Sparkle signs from what was verified!
DMG_SNAPSHOT_DIR=$(umask 077 && mktemp -d)
DMG_SNAPSHOT="$DMG_SNAPSHOT_DIR/appcast-source.dmg"
make_private_dmg_snapshot "$DMG_FILE" "$DMG_SNAPSHOT"
chmod 0444 "$DMG_SNAPSHOT" 2>/dev/null || true
SNAPSHOT_DMG_SHA256=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$DMG_SNAPSHOT")
if [ -n "${FLUX_EXPECTED_DMG_SHA256:-}" ] && [ "$SNAPSHOT_DMG_SHA256" != "$FLUX_EXPECTED_DMG_SHA256" ]; then
    echo "❌ Error: Private DMG snapshot SHA-256 ($SNAPSHOT_DMG_SHA256) disagrees with expected frozen SHA-256 ($FLUX_EXPECTED_DMG_SHA256); refusing appcast generation." >&2
    exit 1
fi
# F-09: If a release manifest exists for $FULL_VERSION, verify that the private DMG snapshot matches
# its recorded SHA-256 digest before signing or modifying appcast.xml!
python3 - "$PROJECT_ROOT" "$FULL_VERSION" "$SNAPSHOT_DMG_SHA256" <<'PY_VERIFY_MANIFEST_DMG'
import json, re, sys
from pathlib import Path

root = Path(sys.argv[1])
version = sys.argv[2]
actual_sha = sys.argv[3]
versioned = root / "build" / "artifacts" / f"release-manifest-v{version}.json"
latest = root / "build" / "artifacts" / "release-manifest.json"


def _strict_object_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"Duplicate JSON key {k!r}")
        out[k] = v
    return out


def _load_strict_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=_strict_object_pairs)


candidate = None
manifest = None
if versioned.exists() or versioned.is_symlink():
    if versioned.is_symlink() or not versioned.is_file():
        sys.exit(f"❌ Error: Release manifest {versioned} is not a regular file; refusing appcast generation.")
    candidate = versioned
    try:
        manifest = _load_strict_json(candidate)
    except Exception as exc:
        sys.exit(f"❌ Error: Unreadable or malformed release manifest {candidate}: {exc}")
elif latest.exists() or latest.is_symlink():
    if latest.is_symlink() or not latest.is_file():
        sys.exit(f"❌ Error: Release manifest {latest} is not a regular file; refusing appcast generation.")
    try:
        probe = _load_strict_json(latest)
    except Exception as exc:
        sys.exit(f"❌ Error: Unreadable or malformed release manifest {latest}: {exc}")
    if isinstance(probe, dict) and probe.get("version") == version:
        candidate = latest
        manifest = probe
if candidate is not None:
    if not isinstance(manifest, dict) or manifest.get("version") != version:
        sys.exit(f"❌ Error: Release manifest {candidate} version disagrees with v{version}; refusing appcast generation.")
    sha_map = manifest.get("sha256")
    if not isinstance(sha_map, dict):
        sys.exit(f"❌ Error: Release manifest {candidate} is missing a valid sha256 map; refusing appcast generation.")
    # R44 F-08: Mirror release-manifest.py & verify-release-correction.py canonical DMG resolution:
    # honor explicit `dmg_path` when present, and fall back to a unique `.dmg` entry in `sha256`
    # ONLY when top-level `dmg_path` is absent (rejecting ambiguous 2+ DMGs or mismatched paths).
    if "dmg_path" in manifest and manifest.get("dmg_path") is not None:
        dmg_path = manifest.get("dmg_path")
        if not isinstance(dmg_path, str) or not dmg_path.strip():
            sys.exit(f"❌ Error: Release manifest {candidate} has invalid dmg_path ({dmg_path!r}); refusing appcast generation.")
    else:
        dmg_keys = [k for k in sha_map.keys() if isinstance(k, str) and k.endswith(".dmg")]
        if len(dmg_keys) != 1:
            sys.exit(
                f"❌ Error: Release manifest {candidate} omits dmg_path and has {len(dmg_keys)} .dmg entries "
                f"in sha256 ({dmg_keys!r}); refusing appcast generation."
            )
        dmg_path = dmg_keys[0]
    expected_sha = sha_map.get(dmg_path)
    if not isinstance(expected_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", expected_sha):
        sys.exit(f"❌ Error: Release manifest {candidate} is missing a valid DMG SHA-256 digest for {dmg_path!r}; refusing appcast generation.")
    if actual_sha != expected_sha:
        sys.exit(
            f"❌ Error: Private DMG snapshot SHA-256 ({actual_sha}) disagrees with verified release manifest "
            f"{candidate} digest ({expected_sha}) for v{version}; refusing appcast generation."
        )
PY_VERIFY_MANIFEST_DMG
# Portable byte count across macOS (BSD) and Linux (GNU) on the immutable private snapshot.
ACTUAL_SIZE=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$DMG_SNAPSHOT")

echo "📝 Generating Sparkle signature for v$FULL_VERSION..."
echo "   Using: $SIGN_UPDATE"
echo "   DMG: $DMG_FILE ($ACTUAL_SIZE bytes, sha256=${SNAPSHOT_DMG_SHA256:0:12})"
echo ""

# Avoid empty-array expansion under macOS /bin/bash 3.2 with set -u.
if [ -n "${SPARKLE_ACCOUNT:-}" ]; then
    SIGN_OUTPUT=$("$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" "$DMG_SNAPSHOT" 2>&1)
else
    SIGN_OUTPUT=$("$SIGN_UPDATE" "$DMG_SNAPSHOT" 2>&1)
fi

ED_SIGNATURE=$(printf '%s\n' "$SIGN_OUTPUT" | grep -o 'sparkle:edSignature="[^"]*"' | head -n 1 | cut -d'"' -f2 || true)
FILE_SIZE=$(printf '%s\n' "$SIGN_OUTPUT" | grep -o 'length="[^"]*"' | head -n 1 | cut -d'"' -f2 || true)

if [ -z "$ED_SIGNATURE" ]; then
    echo "❌ Failed to parse signature from output:" >&2
    echo "$SIGN_OUTPUT" >&2
    exit 1
fi

if ! [[ "$FILE_SIZE" =~ ^[0-9]+$ ]] || [ "$FILE_SIZE" != "$ACTUAL_SIZE" ]; then
    echo "❌ Error: Signature length ('$FILE_SIZE') does not match actual DMG size ($ACTUAL_SIZE bytes)." >&2
    exit 1
fi

read_plist_sparkle_config() {
    python3 - "$1" "$EXPECTED_FEED_URL" "${2:-}" "${3:-}" <<'PY'
import base64, plistlib, sys
from pathlib import Path

plist_path = Path(sys.argv[1])
expected_feed = sys.argv[2]
expected_version = sys.argv[3] if len(sys.argv) > 3 else ""
expected_build = sys.argv[4] if len(sys.argv) > 4 else ""
if not plist_path.is_file():
    sys.exit(f"Missing Info.plist: {plist_path}")
info = plistlib.loads(plist_path.read_bytes())
pub_key = info.get("SUPublicEDKey")
feed_url = info.get("SUFeedURL")
if not isinstance(pub_key, str) or not pub_key.strip() or pub_key == "SPARKLE_PUBLIC_KEY_PLACEHOLDER":
    sys.exit(f"Missing or placeholder SUPublicEDKey in {plist_path}: {pub_key!r}")
try:
    decoded = base64.b64decode(pub_key, validate=True)
except Exception as exc:
    sys.exit(f"Invalid base64 SUPublicEDKey in {plist_path}: {exc}")
if len(decoded) != 32:
    sys.exit(f"SUPublicEDKey in {plist_path} must decode to 32 bytes, got {len(decoded)}")
if not isinstance(feed_url, str) or feed_url != expected_feed:
    sys.exit(f"SUFeedURL mismatch in {plist_path}: expected {expected_feed!r}, got {feed_url!r}")
if expected_version:
    short_ver = info.get("CFBundleShortVersionString")
    if not isinstance(short_ver, str) or short_ver.strip() != expected_version:
        sys.exit(
            f"Packaged CFBundleShortVersionString mismatch in {plist_path}: "
            f"expected {expected_version!r}, got {short_ver!r}"
        )
if expected_build:
    bundle_ver = info.get("CFBundleVersion")
    if not isinstance(bundle_ver, str) or bundle_ver.strip() != expected_build:
        sys.exit(
            f"Packaged CFBundleVersion mismatch in {plist_path}: "
            f"expected {expected_build!r}, got {bundle_ver!r}"
        )
print(pub_key)
PY
}

# Verify cryptographic Ed25519 signature against packaged and/or source SUPublicEDKey.
SOURCE_INFO_PLIST="$PROJECT_ROOT/Sources/Markdown/Info.plist"
SHOULD_VERIFY_KEY=0
if [ "$REQUIRE_PACKAGED_KEY" = "1" ] || [ -n "$PACKAGED_INFO_PLIST_OVERRIDE" ]; then
    SHOULD_VERIFY_KEY=1
elif [ -f "$SOURCE_INFO_PLIST" ] && [ "${SPARKLE_SKIP_KEY_VERIFY:-0}" != "1" ]; then
    SHOULD_VERIFY_KEY=1
fi

if [ "$SHOULD_VERIFY_KEY" -eq 1 ]; then
    VERIFY_PUBKEY=""
    APPROVED_SOURCE_KEY=""

    if [ "$REQUIRE_TAG_CHANGELOG" = "1" ] && git -C "$PROJECT_ROOT" rev-parse --verify "refs/tags/v$FULL_VERSION" >/dev/null 2>&1; then
        TMP_WORK=${TMP_WORK:-$(mktemp -d)}
        TAG_INFO_PLIST="$TMP_WORK/tag-Info.plist"
        if git -C "$PROJECT_ROOT" show "refs/tags/v$FULL_VERSION:Sources/Markdown/Info.plist" > "$TAG_INFO_PLIST" 2>/dev/null; then
            APPROVED_SOURCE_KEY=$(read_plist_sparkle_config "$TAG_INFO_PLIST")
        fi
    elif [ -f "$SOURCE_INFO_PLIST" ]; then
        APPROVED_SOURCE_KEY=$(read_plist_sparkle_config "$SOURCE_INFO_PLIST")
    fi

    if [ -n "$PACKAGED_INFO_PLIST_OVERRIDE" ]; then
        VERIFY_PUBKEY=$(read_plist_sparkle_config "$PACKAGED_INFO_PLIST_OVERRIDE" "$FULL_VERSION" "$BUILD_NUMBER")
    elif [ "$REQUIRE_PACKAGED_KEY" = "1" ]; then
        DMG_MOUNT=$(mktemp -d)
        ATTACH_ATTEMPTED=1
        ATTACH_RC=0
        attach_dmg_mount_bounded "$DMG_SNAPSHOT" "$DMG_MOUNT" "${FLUX_HDIUTIL_CMD_TIMEOUT:-60}" || ATTACH_RC=$?
        DMG_DEV="$ATTACHED_DMG_DEV"
        if [ "$ATTACH_RC" -ne 0 ]; then
            if [ "$ATTACH_RC" -eq 124 ]; then
                echo "❌ Error: Timed out attaching DMG to verify packaged SUPublicEDKey: $DMG_FILE" >&2
            else
                echo "❌ Error: Failed to attach DMG to verify packaged SUPublicEDKey (rc=$ATTACH_RC): $DMG_FILE" >&2
            fi
            exit "$ATTACH_RC"
        fi
        PACKAGED_PLIST="$DMG_MOUNT/FluxMarkdown.app/Contents/Info.plist"
        VERIFY_PUBKEY=$(read_plist_sparkle_config "$PACKAGED_PLIST" "$FULL_VERSION" "$BUILD_NUMBER")
        DETACH_RC=0
        detach_dmg_mount_verified "${DMG_MOUNT:-}" "${DMG_SNAPSHOT:-}" "${DMG_DEV:-}" || DETACH_RC=$?
        if [ "$DETACH_RC" -ne 0 ]; then
            exit "$DETACH_RC"
        fi
        DMG_MOUNT=""
        DMG_DEV=""
        ATTACH_ATTEMPTED=0
    else
        VERIFY_PUBKEY="$APPROVED_SOURCE_KEY"
    fi

    if [ -z "$VERIFY_PUBKEY" ]; then
        echo "❌ Error: Unable to determine SUPublicEDKey for Sparkle signature verification." >&2
        exit 1
    fi

    if [ -n "$APPROVED_SOURCE_KEY" ] && [ "$VERIFY_PUBKEY" != "$APPROVED_SOURCE_KEY" ]; then
        echo "❌ Error: Packaged SUPublicEDKey ($VERIFY_PUBKEY) differs from approved source configuration ($APPROVED_SOURCE_KEY)." >&2
        exit 1
    fi

    VERIFY_RC=0
    VERIFY_OUT=""
    VERIFY_OUT=$(python3 "$SCRIPT_DIR/verify-ed25519.py" "$DMG_SNAPSHOT" "$ED_SIGNATURE" "$VERIFY_PUBKEY" 2>&1) || VERIFY_RC=$?
    if [ "$VERIFY_RC" -ne 0 ]; then
        if [ "$VERIFY_RC" -eq 1 ] && printf '%s\n' "$VERIFY_OUT" | grep -q 'VERIFICATION_RESULT=INVALID'; then
            echo "❌ Sparkle signature does NOT verify against packaged SUPublicEDKey. Check your Keychain signing account before publishing." >&2
            exit 1
        fi
        echo "❌ Error: Ed25519 verification tool failed or is unsupported on this system (exit $VERIFY_RC):" >&2
        [ -n "$VERIFY_OUT" ] && printf '%s\n' "$VERIFY_OUT" >&2
        exit 2
    fi
    echo "✅ Signature cryptographically verified against SUPublicEDKey"
fi

PUB_DATE=$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")

echo ""
echo "📦 Release Info:"
echo "   Version: $FULL_VERSION"
echo "   Build:   $BUILD_NUMBER"
echo "   Size:    $FILE_SIZE bytes"
echo "   Date:    $PUB_DATE"
echo "   Signature: ${ED_SIGNATURE:0:50}..."
echo ""

DOWNLOAD_URL="https://github.com/${TARGET_REPO}/releases/download/v$FULL_VERSION/FluxMarkdown.dmg"
RELEASE_URL="https://github.com/${TARGET_REPO}/releases/tag/v$FULL_VERSION"

if [ ! -f "$APPCAST_FILE" ]; then
    echo "❌ Error: Appcast file not found: $APPCAST_FILE" >&2
    exit 1
fi

# Resolve changelog input (prefer immutable tag changelog during publication).
CHANGELOG_INPUT="$PROJECT_ROOT/CHANGELOG.md"
if [ -n "$CHANGELOG_FILE_OVERRIDE" ]; then
    CHANGELOG_INPUT="$CHANGELOG_FILE_OVERRIDE"
elif [ "$REQUIRE_TAG_CHANGELOG" = "1" ]; then
    TMP_WORK=${TMP_WORK:-$(mktemp -d)}
    CHANGELOG_INPUT="$TMP_WORK/CHANGELOG-v$FULL_VERSION.md"
    git -C "$PROJECT_ROOT" show "refs/tags/v$FULL_VERSION:CHANGELOG.md" > "$CHANGELOG_INPUT"
fi

# Render the user-facing version section with the shared Markdown extractor/parser (filtering internal
# categories consistently with GitHub Release Notes) BEFORE checking existing appcast equality.
CHANGELOG_HTML=$(node "$SCRIPT_DIR/render-release-notes.cjs" "$CHANGELOG_INPUT" "$FULL_VERSION")

# B19-12, B20-02, B22-29, B22-30: Read appcast.xml ONCE into raw_bytes under the shared appcast lock,
# hash AND parse ET.fromstring(raw_bytes) from that EXACT SAME buffer, enforce feed-wide version/build
# uniqueness across ALL items (even on identical shortcut!), and recheck live bytes before writing digest!
EXISTING_STATE=$(python3 - "$APPCAST_FILE" "$FULL_VERSION" "$BUILD_NUMBER" "$DOWNLOAD_URL" "$RELEASE_URL" "$FILE_SIZE" "$ED_SIGNATURE" "$CHANGELOG_HTML" "$ALLOW_BACKFILL" "$OUTPUT_SHA256_FILE" "${APPCAST_FORCE_REPLACE:-0}" "$SCRIPT_DIR/write-appcast-item.py" <<'PY'
import atexit, email.utils, fcntl, hashlib, importlib.util, json, os, re, sys, tempfile, xml.etree.ElementTree as ET
from pathlib import Path

path, version, build, url, release_url, length, sig, expected_html, allow_backfill = sys.argv[1:10]
out_sha_file = sys.argv[10] if len(sys.argv) > 10 else ""
force_replace = sys.argv[11] if len(sys.argv) > 11 else "0"
wai_path = sys.argv[12] if len(sys.argv) > 12 and sys.argv[12] else str(Path(__file__).resolve().parent / "write-appcast-item.py") if "__file__" in globals() else "scripts/write-appcast-item.py"

_wai = None
if Path(wai_path).is_file():
    _wai_spec = importlib.util.spec_from_file_location("_write_appcast_item", wai_path)
    _wai = importlib.util.module_from_spec(_wai_spec)
    _wai_spec.loader.exec_module(_wai)

_appcast_p = Path(path)
if _wai is not None and hasattr(_wai, 'acquire_appcast_lock_fd'):
    _lock_fd, _lock_path = _wai.acquire_appcast_lock_fd(_appcast_p)
else:
    import errno as _errno_ga, math as _math_ga, time as _time_ga
    _raw_to = os.environ.get('FLUX_RELEASE_LOCK_TIMEOUT', '60').strip()
    try:
        _to_val = float(_raw_to)
    except ValueError:
        sys.exit(f'❌ Invalid FLUX_RELEASE_LOCK_TIMEOUT: {_raw_to!r}')
    if not _math_ga.isfinite(_to_val) or _to_val < 0 or _to_val > 86400:
        sys.exit(f'❌ FLUX_RELEASE_LOCK_TIMEOUT must be finite in [0, 86400], got {_raw_to!r}')
    _dl = _time_ga.monotonic() + _to_val
    _lock_path = _appcast_p.parent / f'.{_appcast_p.name}.lock'
    _lock_path.parent.mkdir(parents=True, exist_ok=True)
    _lock_fd = os.open(str(_lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    _first = True
    while True:
        if not _first and _time_ga.monotonic() >= _dl:
            os.close(_lock_fd)
            sys.exit(f'❌ Timed out after {_to_val}s waiting for appcast lock {_lock_path}')
        _first = False
        try:
            fcntl.flock(_lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if _to_val > 0 and _time_ga.monotonic() > _dl:
                fcntl.flock(_lock_fd, fcntl.LOCK_UN)
                os.close(_lock_fd)
                sys.exit(f'❌ Timed out after {_to_val}s waiting for appcast lock {_lock_path}')
            break
        except OSError as _le:
            if _le.errno not in (_errno_ga.EWOULDBLOCK, _errno_ga.EAGAIN):
                os.close(_lock_fd)
                raise
        _rem = _dl - _time_ga.monotonic()
        if _rem <= 0:
            os.close(_lock_fd)
            sys.exit(f'❌ Timed out after {_to_val}s waiting for appcast lock {_lock_path}')
        _time_ga.sleep(min(0.05, _rem))
def _release_appcast_lock():
    try:
        fcntl.flock(_lock_fd, fcntl.LOCK_UN)
    finally:
        os.close(_lock_fd)
atexit.register(_release_appcast_lock)
raw_bytes = _appcast_p.read_bytes()
initial_sha = hashlib.sha256(raw_bytes).hexdigest()

NS = {'s': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
RFC2822_ENGLISH_RE = re.compile(
    r'^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} [+-]\d{4}$'
)
root = ET.fromstring(raw_bytes)
try:
    if _wai is not None:
        _wai._require_single_rss_channel(root, context='Appcast inspection')
        _wai._locate_xml_structure_spans(raw_bytes)
    elif root.tag != 'rss' or len(root.findall('./channel')) != 1:
        raise ValueError(f'Appcast inspection failed: expected unqualified <rss> with 1 direct <channel>')
except ValueError as exc:
    sys.exit(f"❌ {exc}")
items = root.findall('./channel/item')

build_int = int(build)
max_other_build = 0
matches = []
seen_other_versions = set()
seen_other_builds = {}

SPARKLE_VER_ATTR = f"{{{NS['s']}}}version"
SPARKLE_SHORT_ATTR = f"{{{NS['s']}}}shortVersionString"
for idx, item in enumerate(items, start=1):
    enclosures = item.findall('enclosure')
    if len(enclosures) > 1:
        sys.exit(f"❌ Appcast item #{idx} contains multiple <enclosure> elements")
    # B23-20: Canonical shortVersionString reader inspecting BOTH item-level elements and legacy
    # enclosure attributes, rejecting multiplicity, nested children/attrs, or conflicting values!
    sv_elems = item.findall('s:shortVersionString', namespaces=NS)
    if len(sv_elems) > 1:
        sys.exit(f"❌ Appcast item #{idx} contains duplicate <sparkle:shortVersionString> elements ({len(sv_elems)}); refusing appcast update")
    sv_candidates = []
    for sve in sv_elems:
        if list(sve):
            sys.exit(f"❌ Appcast item #{idx} <sparkle:shortVersionString> contains nested XML children; refusing appcast update")
        if sve.attrib:
            sys.exit(f"❌ Appcast item #{idx} <sparkle:shortVersionString> contains unexpected attributes; refusing appcast update")
        sv_candidates.append((sve.text or '').strip())
    for enc in enclosures:
        if SPARKLE_SHORT_ATTR in enc.attrib:
            sv_candidates.append((enc.attrib[SPARKLE_SHORT_ATTR] or '').strip())
    if len(set(sv_candidates)) > 1:
        sys.exit(f"❌ Appcast item #{idx} has conflicting sparkle:shortVersionString values ({sv_candidates!r}); refusing appcast update")
    if sv_candidates and not sv_candidates[0]:
        sys.exit(f"❌ Appcast item #{idx} has empty sparkle:shortVersionString; refusing appcast update")
    raw_ver = sv_candidates[0] if sv_candidates else None
    item_ver = raw_ver or ''
    ver_elems = item.findall('s:version', namespaces=NS)
    attr_vals = [e.attrib[SPARKLE_VER_ATTR] for e in enclosures if SPARKLE_VER_ATTR in e.attrib]
    if item_ver == version:
        matches.append(item)
    else:
        if item_ver:
            if item_ver in seen_other_versions:
                sys.exit(f"❌ Duplicate historical Sparkle version {item_ver!r} in appcast.xml; refusing appcast update")
            seen_other_versions.add(item_ver)
        # B14-05, B15-12, B22-30: Enumerate ALL direct <sparkle:version> elements and enclosure attributes,
        # rejecting duplicates (including historical-vs-historical!), nested child markup, unexpected attributes, or conflicting builds.
        if len(ver_elems) > 1:
            sys.exit(f"❌ Historical appcast item #{idx} ({raw_ver!r}) contains duplicate <sparkle:version> elements ({len(ver_elems)}); refusing appcast update")
        raw_candidates = []
        for ve in ver_elems:
            if list(ve):
                sys.exit(f"❌ Historical appcast item #{idx} ({raw_ver!r}) <sparkle:version> contains nested XML children; refusing appcast update")
            if ve.attrib:
                sys.exit(f"❌ Historical appcast item #{idx} ({raw_ver!r}) <sparkle:version> contains unexpected attributes; refusing appcast update")
            raw_candidates.append(ve.text or '')
        raw_candidates.extend(attr_vals)
        if not raw_candidates:
            continue
        parsed = set()
        for raw_build in raw_candidates:
            trimmed_build = raw_build.strip()
            if not re.fullmatch(r'[0-9]+', trimmed_build):
                sys.exit(f"❌ Historical appcast item #{idx} ({raw_ver!r}) has invalid <sparkle:version> ({raw_build!r}); refusing appcast update")
            parsed.add(int(trimmed_build))
        if len(parsed) != 1:
            sys.exit(f"❌ Historical appcast item #{idx} ({raw_ver!r}) has conflicting sparkle:version values ({raw_candidates!r}); refusing appcast update")
        other_build_int = next(iter(parsed))
        if other_build_int == build_int:
            sys.exit(f"❌ Duplicate Sparkle build number {build_int}: already used by version {item_ver!r} (raw {raw_candidates[0]!r})")
        if other_build_int in seen_other_builds:
            sys.exit(
                f"❌ Duplicate historical Sparkle build number {other_build_int}: shared by "
                f"{seen_other_builds[other_build_int]!r} and {item_ver!r}; refusing appcast update"
            )
        seen_other_builds[other_build_int] = item_ver
        max_other_build = max(max_other_build, other_build_int)

if not matches:
    if allow_backfill != "1" and max_other_build > 0 and build_int <= max_other_build:
        sys.exit(f"❌ Non-monotonic Sparkle build ({build_int}) does not exceed highest existing appcast build ({max_other_build})")
    print(f"absent {initial_sha}")
    raise SystemExit(0)

if len(matches) > 1:
    print(f"conflict {initial_sha}")
    raise SystemExit(0)

item = matches[0]
required_single_tags = [
    ('title', None),
    ('link', None),
    ('pubDate', None),
    ('description', None),
    ('s:version', NS),
    ('s:shortVersionString', NS),
    ('s:minimumSystemVersion', NS),
    ('enclosure', None),
]
allowed_child_tags = {
    'title',
    'link',
    'pubDate',
    'description',
    f'{{{NS["s"]}}}version',
    f'{{{NS["s"]}}}shortVersionString',
    f'{{{NS["s"]}}}minimumSystemVersion',
    'enclosure',
}
allowed_enc_attrs = {'url', 'length', 'type', f'{{{NS["s"]}}}edSignature'}
schema_ok = (
    not item.attrib
    and not (item.text or '').strip()
    and all(child.tag in allowed_child_tags for child in list(item))
    and all(not (child.tail or '').strip() for child in list(item))
    and all(len(list(child)) == 0 for child in list(item))
    and all((child.tag == 'enclosure') or not child.attrib for child in list(item))
)
cardinality_ok = schema_ok and all(
    len(item.findall(tag, namespaces=ns) if ns else item.findall(tag)) == 1
    for tag, ns in required_single_tags
)
enclosures = item.findall('enclosure')
enc = enclosures[0] if len(enclosures) == 1 else None
enc_attrs_ok = (
    enc is not None
    and set(enc.attrib.keys()) == allowed_enc_attrs
    and len(list(enc)) == 0
    and not (enc.text or '').strip()
)
def normalize_cdata_wrapper(raw: str) -> str:
    return raw.replace("\r\n", "\n").strip()

norm_desc = normalize_cdata_wrapper(item.findtext('description') or "")
norm_expected = normalize_cdata_wrapper(expected_html)
pub_date_text = (item.findtext('pubDate') or "").strip()
valid_pub_date = bool(RFC2822_ENGLISH_RE.match(pub_date_text))
if valid_pub_date:
    try:
        email.utils.parsedate_to_datetime(pub_date_text)
    except Exception:
        valid_pub_date = False

if (
    cardinality_ok
    and enc_attrs_ok
    and valid_pub_date
    and (item.findtext('title') or '').strip() == f'Version {version}'
    and item.findtext('s:shortVersionString', namespaces=NS) == version
    and item.findtext('s:version', namespaces=NS) == build
    and item.findtext('s:minimumSystemVersion', namespaces=NS) == '12.0'
    and item.findtext('link') == release_url
    and enc is not None
    and enc.get('url') == url
    and enc.get('length') == length
    and enc.get('type') == 'application/octet-stream'
    and enc.get(f'{{{NS["s"]}}}edSignature') == sig
    and norm_desc == norm_expected
):
    if force_replace != "1" and out_sha_file:
        # B21-13, B22-27, B22-29, B27-17 & R42 F-15: Reuse the FULL shared snapshot loader
        # `_wai._snapshot_digest_output` (which parses APPCAST_RECEIPT_SNAPSHOT_JSON AND preserves
        # `path_real`, `parent_real`, and `parent_dev_ino`) so parent directory rotation/symlink
        # retargeting is rejected identically on the identical-entry fast path!
        if _appcast_p.read_bytes() != raw_bytes:
            sys.exit("❌ Concurrent external replacement of appcast.xml detected before recording identical digest; refusing stale verdict.")
        try:
            _snap = _wai._snapshot_digest_output(_appcast_p, Path(out_sha_file))
            _wai._verify_digest_snapshot_unchanged(_appcast_p, Path(out_sha_file), _snap)
            _wai._atomic_publish_checked_digest(Path(out_sha_file), initial_sha, _snap)
        except Exception as _pub_exc:
            sys.exit(f"❌ {_pub_exc}")
    print(f"identical {initial_sha}")
else:
    print(f"conflict {initial_sha}")
PY
)
read -r EXISTING_STATE INITIAL_APPCAST_SHA256 <<EOF
$EXISTING_STATE
EOF

if [ "$EXISTING_STATE" = "identical" ] && [ "${APPCAST_FORCE_REPLACE:-0}" != "1" ]; then
    echo "✅ Appcast already contains an identical entry for v$FULL_VERSION; preserving existing item."
    exit 0
fi

if [ "$EXISTING_STATE" = "conflict" ]; then
    echo "⚠️  Warning: Version $FULL_VERSION already exists in appcast.xml with different metadata, minimum OS, description, or signature." >&2
    if [ "${APPCAST_FORCE_REPLACE:-0}" != "1" ]; then
        if [ -n "${CI:-}" ] || [ "${FLUX_NONINTERACTIVE:-0}" = "1" ]; then
            echo "❌ Cancelled replacement of conflicting appcast item (non-interactive mode requires APPCAST_FORCE_REPLACE=1)." >&2
            exit 1
        fi
        APPCAST_PROMPT_TIMEOUT="${FLUX_PROMPT_TIMEOUT_SECONDS:-120}"
        if ! [[ "$APPCAST_PROMPT_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$APPCAST_PROMPT_TIMEOUT" -gt 3600 ]; then
            echo "❌ Invalid FLUX_PROMPT_TIMEOUT_SECONDS='$APPCAST_PROMPT_TIMEOUT' (expected integer 0..3600)." >&2
            exit 1
        fi
        REPLY="n"
        if [ "$APPCAST_PROMPT_TIMEOUT" -gt 0 ]; then
            if ! read -t "$APPCAST_PROMPT_TIMEOUT" -p "   Do you want to replace it? (y/N): " -n 1 -r; then
                REPLY="n"
            fi
        else
            if ! read -p "   Do you want to replace it? (y/N): " -n 1 -r; then
                REPLY="n"
            fi
        fi
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "❌ Cancelled replacement of conflicting appcast item." >&2
            exit 1
        fi
    fi
fi

TEMP_ITEM=$(cat <<EOF
        <item>
            <title>Version $FULL_VERSION</title>
            <link>$RELEASE_URL</link>
            <sparkle:version>$BUILD_NUMBER</sparkle:version>
            <sparkle:shortVersionString>$FULL_VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>12.0</sparkle:minimumSystemVersion>
            <pubDate>$PUB_DATE</pubDate>
            <enclosure
                url="$DOWNLOAD_URL"
                sparkle:edSignature="$ED_SIGNATURE"
                length="$FILE_SIZE"
                type="application/octet-stream" />
            <description><![CDATA[
                $CHANGELOG_HTML
            ]]></description>
        </item>
        
EOF
)

# Pass content through stdin, never interpolate release text into executable code; enforce
# shared-lock input digest verification and record the exact written SHA-256 under lock (B19-12, B20-02).
if [ -n "$OUTPUT_SHA256_FILE" ]; then
    printf '%s\n' "$TEMP_ITEM" | python3 "$SCRIPT_DIR/write-appcast-item.py" \
        --expected-input-sha256 "$INITIAL_APPCAST_SHA256" \
        --output-sha256-file "$OUTPUT_SHA256_FILE" \
        "$APPCAST_FILE" "$FULL_VERSION"
else
    printf '%s\n' "$TEMP_ITEM" | python3 "$SCRIPT_DIR/write-appcast-item.py" \
        --expected-input-sha256 "$INITIAL_APPCAST_SHA256" \
        "$APPCAST_FILE" "$FULL_VERSION"
fi

echo "✅ Appcast updated successfully!"
echo ""
echo "📄 File: $APPCAST_FILE"
