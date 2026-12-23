#!/bin/bash
# Resume publication of the exact artifacts recorded by release-manifest.py.
set -euo pipefail

FEED_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --feed-only)
            FEED_ONLY=1
            shift
            ;;
        -h|--help)
            echo "Usage: scripts/publish-release.sh [--feed-only]" >&2
            exit 0
            ;;
        *)
            echo "❌ Unknown option for publish-release.sh: '$1'" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

mkdir -p build/artifacts
STATE_FILE="build/artifacts/publication-status.txt"
VERSIONED_STATE_FILE=""
CHECKPOINT_FILE=""
MANIFEST_SHA256=""
HAS_DURABLE_COMPLETE_CHECKPOINT=0
DURABLE_GITHUB_STATUS="pending"
DURABLE_SPARKLE_STATUS="pending"
DURABLE_HOMEBREW_STATUS="pending"
STAGE=preflight
VERIFY_DIR=""
TMP_BASELINE=""
TMP_NOTES_PATCH=""
TMP_APPCAST_DIGEST=""
COMPLETED=0
LOCK_HELD=0
CHECKOUT_LOCK_HELD=0
LOCK_ACQUIRE_ATTEMPTED=0
GITHUB_CHANNEL_STATUS="pending"
SPARKLE_CHANNEL_STATUS="pending"
HOMEBREW_CHANNEL_STATUS="pending"
NEW_FULL_VERSION="unknown"
FROZEN_TAG_OID=""

atomic_write_status() {
    local target="$1"
    local line="$2"
    local tmp
    tmp=$(mktemp "$(dirname "$target")/.status.XXXXXX")
    printf '%s\n' "$line" > "$tmp"
    mv "$tmp" "$target"
}

load_existing_checkpoint() {
    HAS_DURABLE_COMPLETE_CHECKPOINT=0
    DURABLE_GITHUB_STATUS="pending"
    DURABLE_SPARKLE_STATUS="pending"
    DURABLE_HOMEBREW_STATUS="pending"
    local mf_path="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
    if [ ! -f "$mf_path" ]; then
        mf_path="build/artifacts/release-manifest.json"
    fi
    if [ ! -f "$mf_path" ]; then
        return 0
    fi
    MANIFEST_SHA256=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$mf_path" 2>/dev/null || true)
    if [ -n "$CHECKPOINT_FILE" ] && [ -f "$CHECKPOINT_FILE" ] && [ -n "$MANIFEST_SHA256" ]; then
        local cp_exports=""
        if cp_exports=$(python3 - "$CHECKPOINT_FILE" "$NEW_FULL_VERSION" "$MANIFEST_SHA256" <<'PY_CP_LOAD'
import json, shlex, sys
from pathlib import Path
cp = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
if isinstance(cp, dict) and cp.get("version") == sys.argv[2] and cp.get("manifest_sha256") == sys.argv[3]:
    gh = str(cp.get("github") or "pending")
    sp = str(cp.get("sparkle") or "pending")
    hb = str(cp.get("homebrew") or "pending")
    print(f"DURABLE_GITHUB_STATUS={shlex.quote(gh)}")
    print(f"DURABLE_SPARKLE_STATUS={shlex.quote(sp)}")
    print(f"DURABLE_HOMEBREW_STATUS={shlex.quote(hb)}")
    if gh == "complete" and sp == "complete":
        print("HAS_DURABLE_COMPLETE_CHECKPOINT=1")
    raise SystemExit(0)
raise SystemExit(1)
PY_CP_LOAD
        ); then
            eval "$cp_exports"
        fi
    fi
}

write_durable_checkpoint() {
    if [ "$LOCK_HELD" -ne 1 ] || [ -z "$CHECKPOINT_FILE" ] || [ -z "$MANIFEST_SHA256" ]; then
        return 0
    fi
    # Monotonically merge verified channel results per manifest so a retry never downgrades
    # a previously completed channel back to pending (B11-10).
    local merged_exports
    merged_exports=$(python3 - "$CHECKPOINT_FILE" "$NEW_FULL_VERSION" "$MANIFEST_SHA256" "$GITHUB_CHANNEL_STATUS" "$SPARKLE_CHANNEL_STATUS" "$HOMEBREW_CHANNEL_STATUS" <<'PY_CP_SAVE'
import json, os, shlex, sys, tempfile
from pathlib import Path

out, ver, msha, gh, sp, hb = sys.argv[1:7]
target = Path(out)
prev = {}
if target.is_file():
    try:
        parsed = json.loads(target.read_text(encoding="utf-8"))
        if isinstance(parsed, dict) and parsed.get("version") == ver and parsed.get("manifest_sha256") == msha:
            prev = parsed
    except Exception:
        prev = {}

def merge_channel(prev_val, cur_val):
    if prev_val == "complete" or cur_val == "complete":
        return "complete"
    if cur_val and cur_val != "pending":
        return cur_val
    return prev_val or cur_val or "pending"

merged_gh = merge_channel(prev.get("github"), gh)
merged_sp = merge_channel(prev.get("sparkle"), sp)
merged_hb = merge_channel(prev.get("homebrew"), hb)

payload = json.dumps({
    "version": ver,
    "manifest_sha256": msha,
    "github": merged_gh,
    "sparkle": merged_sp,
    "homebrew": merged_hb,
}, indent=2, sort_keys=True) + "\n"
target.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".pub-cp-", suffix=".tmp", dir=str(target.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(payload)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, target)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
print(f"DURABLE_GITHUB_STATUS={shlex.quote(merged_gh)}")
print(f"DURABLE_SPARKLE_STATUS={shlex.quote(merged_sp)}")
print(f"DURABLE_HOMEBREW_STATUS={shlex.quote(merged_hb)}")
PY_CP_SAVE
    )
    eval "$merged_exports"
}

record() {
    # Persist last-attempt status separately from durable verified channel checkpoints so a refused
    # retry or mid-retry failure never downgrades previously completed channels (B7-08, B9-11, B10-08, B11-10).
    local line="$1"
    local is_verified_channel="${2:-0}"
    if [ "$LOCK_HELD" -ne 1 ] && [ "$CHECKOUT_LOCK_HELD" -ne 1 ]; then
        return 0
    fi
    atomic_write_status "$STATE_FILE" "$line"
    if [ "$is_verified_channel" -eq 1 ]; then
        write_durable_checkpoint
        if [ "$DURABLE_GITHUB_STATUS" = "complete" ] && [ "$DURABLE_SPARKLE_STATUS" = "complete" ]; then
            HAS_DURABLE_COMPLETE_CHECKPOINT=1
        fi
    fi
    if [ -n "$VERSIONED_STATE_FILE" ] && [ "$LOCK_HELD" -eq 1 ]; then
        if [ "$is_verified_channel" -eq 1 ]; then
            atomic_write_status "$VERSIONED_STATE_FILE" "github=$DURABLE_GITHUB_STATUS sparkle=$DURABLE_SPARKLE_STATUS homebrew=$DURABLE_HOMEBREW_STATUS (v$NEW_FULL_VERSION)"
        elif [ "$HAS_DURABLE_COMPLETE_CHECKPOINT" -ne 1 ]; then
            atomic_write_status "$VERSIONED_STATE_FILE" "$line"
        fi
    fi
}

cleanup() {
    if [ -n "$VERIFY_DIR" ] && [ -d "$VERIFY_DIR" ]; then
        rm -rf "$VERIFY_DIR"
    fi
    if [ -n "$TMP_BASELINE" ] && [ -f "$TMP_BASELINE" ]; then
        rm -f "$TMP_BASELINE"
    fi
    if [ -n "$TMP_NOTES_PATCH" ] && [ -f "$TMP_NOTES_PATCH" ]; then
        rm -f "$TMP_NOTES_PATCH"
    fi
    if [ -n "$TMP_APPCAST_DIGEST" ] && [ -f "$TMP_APPCAST_DIGEST" ]; then
        rm -f "$TMP_APPCAST_DIGEST"
    fi
    release_release_operation_lock
    LOCK_HELD=0
    CHECKOUT_LOCK_HELD=0
}

on_exit() {
    local code=$?
    trap - EXIT
    if [ "$COMPLETED" -ne 1 ] && [ "$LOCK_HELD" -eq 1 ]; then
        if [ "$STAGE" = "homebrew" ] && [ "$GITHUB_CHANNEL_STATUS" = "complete" ] && [ "$SPARKLE_CHANNEL_STATUS" = "complete" ]; then
            if [ "$code" -eq 2 ]; then
                HOMEBREW_CHANNEL_STATUS="pending-manual-commit"
                record "github=complete sparkle=complete homebrew=pending-manual-commit (v$NEW_FULL_VERSION, exit=2)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap changes are modified locally and require manual commit/push (exit 2)." >&2
            elif [ "$code" -eq 3 ]; then
                HOMEBREW_CHANNEL_STATUS="pending-manual-push"
                record "github=complete sparkle=complete homebrew=pending-manual-push (v$NEW_FULL_VERSION, exit=3)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap commit is ready locally and awaits git push (exit 3)." >&2
            elif [ "$code" -eq 4 ]; then
                HOMEBREW_CHANNEL_STATUS="remote-conflict"
                record "github=complete sparkle=complete homebrew=remote-conflict (v$NEW_FULL_VERSION, exit=4)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap remote origin/master diverges from rendered v$NEW_FULL_VERSION casks. Inspect the remote diff manually (exit 4)." >&2
            elif [ "$code" -eq 5 ]; then
                HOMEBREW_CHANNEL_STATUS="preflight-failed"
                record "incomplete: $STAGE github=$GITHUB_CHANNEL_STATUS sparkle=$SPARKLE_CHANNEL_STATUS homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=5)" 1
                echo "GitHub and Sparkle are complete; Homebrew updater failed preflight validation (e.g. version mismatch) without modifying the tap (exit 5)." >&2
            else
                record "incomplete: $STAGE github=$GITHUB_CHANNEL_STATUS sparkle=$SPARKLE_CHANNEL_STATUS homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=$code)" 1
                echo "Publication incomplete at $STAGE (exit $code). Fix the error and rerun scripts/publish-release.sh; existing assets will be verified." >&2
            fi
        else
            record "incomplete: $STAGE github=$GITHUB_CHANNEL_STATUS sparkle=$SPARKLE_CHANNEL_STATUS homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=$code)"
            echo "Publication incomplete at $STAGE (exit $code). Fix the error and rerun scripts/publish-release.sh; existing assets will be verified." >&2
        fi
    elif [ "$COMPLETED" -ne 1 ] && [ "$CHECKOUT_LOCK_HELD" -eq 1 ] && [ "$STAGE" != "repo-validation" ]; then
        # Checkout lock is held and target repo validated (no active sibling publisher): safe to invalidate stale shared status (P3-13, B9-11).
        atomic_write_status "$STATE_FILE" "incomplete: $STAGE (v$NEW_FULL_VERSION, exit=$code)"
    elif [ "$COMPLETED" -ne 1 ]; then
        # Never overwrite shared publication-status.txt without holding the checkout lock or on invalid repo args;
        # write an isolated per-attempt preflight notice instead (B9-11).
        atomic_write_status "build/artifacts/publication-preflight-failed-$$.txt" "incomplete: $STAGE (v$NEW_FULL_VERSION, exit=$code)"
    fi
    cleanup
    exit "$code"
}
trap on_exit EXIT

# Acquire repo-independent checkout lock (FD 7) FIRST before validating .version or RELEASE_TARGET_REPO
# so a failing concurrent invocation can never overwrite an active publisher's status file (B9-11).
LOCK_ACQUIRE_ATTEMPTED=1
acquire_checkout_release_lock ""
CHECKOUT_LOCK_HELD=1

if [ ! -f .version ]; then
    echo "❌ Missing .version file" >&2
    exit 1
fi
NEW_FULL_VERSION=$(tr -d '[:space:]' < .version)
if ! [[ "$NEW_FULL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Invalid version in .version: '$NEW_FULL_VERSION'" >&2
    exit 1
fi

TAG="v$NEW_FULL_VERSION"
DMG_PATH="build/artifacts/v${NEW_FULL_VERSION}/FluxMarkdown.dmg"
if [ ! -f "$DMG_PATH" ]; then
    DMG_PATH="build/artifacts/FluxMarkdown.dmg"
fi
MACPORTS_TARBALL="build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz"
RELEASE_NOTES_FILE="release_notes_tmp.md"
VERSIONED_STATE_FILE="build/artifacts/publication-status-v${NEW_FULL_VERSION}.txt"
CHECKPOINT_FILE="build/artifacts/publication-checkpoint-v${NEW_FULL_VERSION}.json"

STAGE="repo-validation"
resolve_canonical_release_repo
# Formal publication pins the canonical Homebrew tap identity and rejects local-origin bypasses (B11-15).
if [ "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" = "1" ]; then
    echo "❌ Error: FLUX_ALLOW_LOCAL_TAP_ORIGIN=1 is forbidden during formal release publication." >&2
    exit 1
fi
CANONICAL_HOMEBREW_TAP_REPO="xykong/homebrew-tap"
if [ -n "${HOMEBREW_TAP_REPO:-}" ]; then
    if [ "$(printf '%s' "$HOMEBREW_TAP_REPO" | tr '[:upper:]' '[:lower:]')" != "$CANONICAL_HOMEBREW_TAP_REPO" ]; then
        echo "❌ Error: Alternate HOMEBREW_TAP_REPO '$HOMEBREW_TAP_REPO' is forbidden during formal release publication (expected $CANONICAL_HOMEBREW_TAP_REPO)." >&2
        exit 1
    fi
fi
if [ -n "${HOMEBREW_TAP_DIR:-}" ]; then
    verify_origin_matches_target_repo "$CANONICAL_HOMEBREW_TAP_REPO" "$HOMEBREW_TAP_DIR"
fi
STAGE="preflight"
verify_origin_matches_target_repo
acquire_release_operation_lock "$TARGET_REPO" "$NEW_FULL_VERSION"
LOCK_HELD=1
load_existing_checkpoint
record "in-progress: $STAGE (v$NEW_FULL_VERSION)"

# Verify branch, staged cleanliness, and unstaged cleanliness before any remote mutation.
CURRENT_BRANCH=$(git branch --show-current)
if [ "$CURRENT_BRANCH" != "master" ]; then
    echo "❌ Refusing publication from non-master branch: '${CURRENT_BRANCH:-detached}'" >&2
    exit 1
fi

STAGED_NON_APPCAST=$(git diff --cached --name-only | awk '$0 != "appcast.xml" && $0 != ""')
if [ -n "$STAGED_NON_APPCAST" ]; then
    echo "❌ Refusing publication with unrelated staged files:" >&2
    printf '%s\n' "$STAGED_NON_APPCAST" >&2
    exit 1
fi

UNSTAGED_NON_APPCAST=$(git diff --name-only | awk '$0 != "appcast.xml" && $0 != ""')
if [ -n "$UNSTAGED_NON_APPCAST" ]; then
    echo "❌ Refusing publication with unrelated unstaged modifications (e.g. CHANGELOG.md):" >&2
    printf '%s\n' "$UNSTAGED_NON_APPCAST" >&2
    exit 1
fi

# B19-11: Reject staged-only appcast.xml edits (where index differs from BOTH HEAD and working copy)
# BEFORE generate-appcast.sh or staging can ever overwrite them, and pin the preflight index digest!
PREFLIGHT_INDEX_APPCAST_SHA=$(git show :appcast.xml 2>/dev/null | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
PREFLIGHT_HEAD_APPCAST_SHA=$(git show HEAD:appcast.xml 2>/dev/null | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
PREFLIGHT_WORK_APPCAST_SHA=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' appcast.xml)
if [ "$PREFLIGHT_INDEX_APPCAST_SHA" != "$PREFLIGHT_HEAD_APPCAST_SHA" ] && [ "$PREFLIGHT_INDEX_APPCAST_SHA" != "$PREFLIGHT_WORK_APPCAST_SHA" ]; then
    echo "❌ Refusing publication: staged index contents of appcast.xml differ from both HEAD and working tree; preserve or resolve your staged appcast.xml changes first." >&2
    exit 1
fi

# B18-07: Validate EVERY individual commit in base..tip for --feed-only recovery using linear
# ancestry + NUL-delimited per-commit diff-tree so canceling local commits (e.g. add+revert README)
# can NEVER be pushed to origin/master alongside appcast.xml!
verify_feed_only_commit_range() {
    local base_oid="$1"
    local tip_oid="$2"
    python3 - "$base_oid" "$tip_oid" <<'PY_FEED_RANGE'
import subprocess, sys

base_oid, tip_oid = sys.argv[1:3]
if base_oid == tip_oid:
    raise SystemExit(0)
if subprocess.run(["git", "merge-base", "--is-ancestor", base_oid, tip_oid]).returncode != 0:
    sys.exit(f"❌ Refusing --feed-only recovery: {base_oid[:12]} is not an ancestor of {tip_oid[:12]}.")
commits = [
    line.strip()
    for line in subprocess.check_output(["git", "rev-list", "--reverse", f"{base_oid}..{tip_oid}"], text=True).splitlines()
    if line.strip()
]
for oid in commits:
    parents = subprocess.check_output(["git", "show", "-s", "--format=%P", oid], text=True).strip().split()
    if len(parents) != 1:
        sys.exit(f"❌ Refusing --feed-only recovery with non-linear/merge commit {oid[:12]} after origin/master ({base_oid[:12]}).")
    raw_paths = subprocess.check_output(
        ["git", "diff-tree", "--no-commit-id", "--name-only", "-r", "-z", "--root", oid]
    )
    paths = [p.decode("utf-8", "surrogateescape") for p in raw_paths.split(b"\0") if p]
    disallowed = [p for p in paths if p != "appcast.xml"]
    if disallowed:
        sys.exit(
            f"❌ Refusing --feed-only recovery: local commit {oid[:12]} after origin/master ({base_oid[:12]}) "
            f"touches non-appcast file(s): {', '.join(disallowed)}"
        )
PY_FEED_RANGE
}

# Verify appcast.xml baseline against the verified release tag (normal mode) or current origin/master
# (--feed-only recovery after an already-published GitHub release when origin/master moved later, B16-01).
PREFLIGHT_HEAD_OID=$(git rev-parse --verify HEAD)
TMP_BASELINE=$(mktemp)
if [ "$FEED_ONLY" -eq 1 ]; then
    FEED_BASE_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
    if [ -z "$FEED_BASE_OID" ] || ! [[ "$FEED_BASE_OID" =~ ^[0-9a-f]{40}$ ]]; then
        echo "❌ Remote refs/heads/master is unavailable on origin; cannot perform --feed-only recovery." >&2
        exit 1
    fi
    if ! git cat-file -e "${FEED_BASE_OID}^{commit}" 2>/dev/null || ! git merge-base --is-ancestor "$FEED_BASE_OID" "$PREFLIGHT_HEAD_OID" 2>/dev/null; then
        echo "❌ Local HEAD is not descended from remote origin/master ($FEED_BASE_OID); fetch and fast-forward/rebase master before running --feed-only." >&2
        exit 1
    fi
    git show "${FEED_BASE_OID}:appcast.xml" > "$TMP_BASELINE"
    python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" appcast.xml "$NEW_FULL_VERSION"
    # Verify artifacts & tag bindings without rejecting unrelated post-tag source commits already on origin/master;
    # require that the release tag commit is in HEAD's ancestry and every commit in FEED_BASE_OID..HEAD only touches appcast.xml.
    TAG_COMMIT_OID=$(git rev-parse --verify "refs/tags/${TAG}^{commit}")
    if ! git merge-base --is-ancestor "$TAG_COMMIT_OID" "$PREFLIGHT_HEAD_OID" 2>/dev/null; then
        echo "❌ Refusing --feed-only recovery: tag $TAG ($TAG_COMMIT_OID) is not an ancestor of HEAD." >&2
        exit 1
    fi
    python3 "$SCRIPT_DIR/release-manifest.py" verify --history-commit "$TAG_COMMIT_OID" --feed-base "$FEED_BASE_OID"
    verify_feed_only_commit_range "$FEED_BASE_OID" "$PREFLIGHT_HEAD_OID"
else
    git show "refs/tags/${TAG}:appcast.xml" > "$TMP_BASELINE"
    python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" appcast.xml "$NEW_FULL_VERSION"
    # B18-06: Validate explicit PREFLIGHT_HEAD_OID (including outgoing macports/Portfile and full
    # post-tag history) BEFORE any GitHub draft creation, upload, or promotion!
    python3 "$SCRIPT_DIR/release-manifest.py" verify --target-commit "$PREFLIGHT_HEAD_OID"
fi

# Freeze manifest digests and expected commit in memory before any network operation.
MANIFEST_PATH="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
if [ ! -f "$MANIFEST_PATH" ]; then
    MANIFEST_PATH="build/artifacts/release-manifest.json"
fi
MANIFEST_SHA256=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$MANIFEST_PATH")
MANIFEST_EXPORTS=$(python3 - "$MANIFEST_PATH" "$DMG_PATH" "$MACPORTS_TARBALL" "$RELEASE_NOTES_FILE" <<'PY'
import json, shlex, sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
dmg, tar, notes = sys.argv[2:5]
sha = manifest['sha256']
bound_dmg = manifest.get('dmg_path')
if not bound_dmg:
    for k in sha.keys():
        if k.endswith('.dmg'):
            bound_dmg = k
            break
dmg = bound_dmg or dmg
print(f"DMG_PATH={shlex.quote(dmg)}")
print(f"FROZEN_COMMIT={shlex.quote(manifest['commit'])}")
print(f"FROZEN_TAG_OID={shlex.quote(str(manifest.get('tag_oid') or ''))}")
print(f"FROZEN_DMG_SHA256={shlex.quote(sha[dmg])}")
print(f"FROZEN_TARBALL_SHA256={shlex.quote(sha[tar])}")
print(f"FROZEN_NOTES_SHA256={shlex.quote(sha[notes])}")
PY
)
eval "$MANIFEST_EXPORTS"

# Require exact local refs/tags/$TAG^{commit} and exact tag object OID when bound (B11-29).
EXPECTED_TAG_OID=$(git rev-parse --verify "refs/tags/$TAG")
EXPECTED_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
if [ "$EXPECTED_COMMIT" != "$FROZEN_COMMIT" ]; then
    echo "❌ Local tag refs/tags/$TAG ($EXPECTED_COMMIT) differs from frozen manifest commit ($FROZEN_COMMIT)" >&2
    exit 1
fi
if [ -n "$FROZEN_TAG_OID" ] && [ "$EXPECTED_TAG_OID" != "$FROZEN_TAG_OID" ]; then
    echo "❌ Local tag object refs/tags/$TAG ($EXPECTED_TAG_OID) differs from frozen manifest tag_oid ($FROZEN_TAG_OID)" >&2
    exit 1
fi

verify_remote_tag_matches_commit() {
    local remote_info remote_tag_oid remote_commit
    remote_info=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")
    remote_tag_oid=$(printf '%s\n' "$remote_info" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
    remote_commit=$(printf '%s\n' "$remote_info" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null \
        || printf '%s\n' "$remote_tag_oid")
    if [ -z "$remote_commit" ]; then
        echo "❌ Remote tag refs/tags/$TAG does not exist on origin; refusing publication." >&2
        exit 1
    fi
    if [ "$remote_commit" != "$EXPECTED_COMMIT" ]; then
        echo "❌ Remote tag refs/tags/$TAG ($remote_commit) does not match prepared commit ($EXPECTED_COMMIT)" >&2
        exit 1
    fi
    if [ -n "$FROZEN_TAG_OID" ] && [ "$remote_tag_oid" != "$FROZEN_TAG_OID" ]; then
        echo "❌ Remote tag object refs/tags/$TAG ($remote_tag_oid) differs from frozen manifest tag_oid ($FROZEN_TAG_OID)" >&2
        exit 1
    fi
}

verify_remote_master_pushable_for_sparkle() {
    local remote_master_oid
    remote_master_oid=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
    if [ -z "$remote_master_oid" ] || ! [[ "$remote_master_oid" =~ ^[0-9a-f]{40}$ ]]; then
        echo "❌ Remote refs/heads/master is unavailable or invalid on origin ('${remote_master_oid:-<empty>}'); refusing publication before mutating GitHub." >&2
        exit 1
    fi
    if ! git cat-file -e "${remote_master_oid}^{commit}" 2>/dev/null \
       || ! git merge-base --is-ancestor "$remote_master_oid" HEAD 2>/dev/null; then
        echo "❌ Remote origin/master ($remote_master_oid) has diverged from local HEAD ($(git rev-parse HEAD)); pushing the Sparkle feed commit would fail non-fast-forward." >&2
        echo "   Refusing to create or promote the GitHub release while origin/master is diverged." >&2
        echo "   If the GitHub release was already published earlier, fetch origin/master, update master cleanly, and run: scripts/publish-release.sh --feed-only" >&2
        exit 1
    fi
}

verify_remote_tag_matches_commit
verify_remote_master_pushable_for_sparkle
verify_github_repo_access

./scripts/verify-release-entitlements.sh --expected-version "$NEW_FULL_VERSION" "$DMG_PATH"
# B20-02: Compute exact expected artifact delivery metadata from the frozen DMG and bind
# FROZEN_APPCAST_SHA256 to the exact bytes written or matched UNDER the appcast lock during
# generation (never re-hashing an unlocked live file after generation returns!).
EXPECTED_DMG_LENGTH=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$DMG_PATH")
EXPECTED_BUILD_NUM=$(printf '%s' "$NEW_FULL_VERSION" | cut -d'.' -f3)
EXPECTED_ENCLOSURE_URL="https://github.com/${TARGET_REPO}/releases/download/${TAG}/FluxMarkdown.dmg"
EXPECTED_RELEASE_LINK="https://github.com/${TARGET_REPO}/releases/tag/${TAG}"
TMP_APPCAST_DIGEST=$(mktemp)
# Fail before making a release public if signing key/packaged key/tag changelog or appcast conflicts occur.
APPCAST_REQUIRE_PACKAGED_KEY=1 APPCAST_REQUIRE_TAG_CHANGELOG=1 APPCAST_DIGEST_OUT="$TMP_APPCAST_DIGEST" \
    ./scripts/generate-appcast.sh --from-tag --require-packaged-key "$DMG_PATH"
FROZEN_APPCAST_SHA256=$(tr -d '[:space:]' < "$TMP_APPCAST_DIGEST" 2>/dev/null || true)
if ! [[ "$FROZEN_APPCAST_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "❌ Appcast generation did not record a verified locked SHA-256 digest ('$FROZEN_APPCAST_SHA256'); refusing publication." >&2
    exit 1
fi
python3 "$SCRIPT_DIR/write-appcast-item.py" \
    --verify-baseline "$TMP_BASELINE" \
    --require-target \
    --expected-sha256 "$FROZEN_APPCAST_SHA256" \
    --expected-enclosure-url "$EXPECTED_ENCLOSURE_URL" \
    --expected-enclosure-length "$EXPECTED_DMG_LENGTH" \
    --expected-build "$EXPECTED_BUILD_NUM" \
    --expected-link "$EXPECTED_RELEASE_LINK" \
    appcast.xml "$NEW_FULL_VERSION"

STAGE=github
ASSETS=("$DMG_PATH" "$MACPORTS_TARBALL")
VERIFY_DIR=$(mktemp -d)
FROZEN_ASSET_SNAPSHOT=""

verify_release_metadata_by_id() {
    local release_id="$1"
    local expected_mode="$2" # draft | published | just-published
    local expected_snapshot="${3:-}"
    local rel_json
    rel_json=$(gh api "repos/$TARGET_REPO/releases/$release_id")
    python3 - "$rel_json" "$release_id" "$TAG" "$expected_mode" "$RELEASE_NOTES_FILE" "$FROZEN_NOTES_SHA256" "$expected_snapshot" "$SCRIPT_DIR/render-release-notes.cjs" "$NEW_FULL_VERSION" "${ASSETS[@]}" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

data = json.loads(sys.argv[1])
expected_id = int(sys.argv[2])
tag, expected_mode, notes_path, frozen_notes_sha, expected_snapshot_raw, notes_verifier, version = sys.argv[3:10]
expected_assets = [os.path.basename(p) for p in sys.argv[10:]]
expected_set = set(expected_assets)

if data.get("id") != expected_id:
    sys.exit(f"❌ Release ID mismatch: expected {expected_id}, got {data.get('id')!r}")
if data.get("tag_name") != tag:
    sys.exit(f"❌ Release ID {expected_id} tag_name mismatch: expected {tag}, got {data.get('tag_name')!r}")
raw_pre = data.get("prerelease", False)
if type(raw_pre) is not bool or raw_pre:
    sys.exit(f"❌ Release prerelease flag invalid or true: {raw_pre!r}")
raw_draft = data.get("draft")
if type(raw_draft) is not bool:
    sys.exit(f"❌ Release draft flag is not a strict boolean: {raw_draft!r}")
if expected_mode == "draft" and not raw_draft:
    sys.exit("❌ Expected draft release before promotion, but release is no longer a draft")
if expected_mode in ("published", "just-published") and raw_draft:
    sys.exit("❌ Expected published release, but release is still a draft")

notes_bytes = Path(notes_path).read_bytes()
if hashlib.sha256(notes_bytes).hexdigest() != frozen_notes_sha:
    sys.exit("❌ release_notes_tmp.md mutated after preflight")


def normalize_outer_blank_lines(text: str) -> str:
    # B15-13: Normalize only line endings and outer blank lines, preserving leading horizontal
    # indentation on content lines (e.g. 4-space indented code blocks)!
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    return "\n".join(lines)


raw_remote_body = data.get("body") or ""
expected_body = normalize_outer_blank_lines(notes_bytes.decode("utf-8"))
remote_body = normalize_outer_blank_lines(raw_remote_body)
if expected_mode in ("draft", "just-published"):
    if remote_body != expected_body:
        sys.exit(f"❌ {expected_mode} release body differs from frozen release notes")
else:
    # B9-16 & B15-13: On resumed already-published releases, pass raw body to structural verifier
    # so leading code-block indentation is preserved and verified faithfully.
    if not remote_body.strip():
        sys.exit("❌ Published release body is empty; manual review required before marking GitHub complete")
    if remote_body != expected_body:
        if Path(notes_verifier).is_file() and (Path(notes_verifier).parent.parent / "web-renderer/node_modules/markdown-it").is_dir():
            with tempfile.NamedTemporaryFile(prefix=".pub-body-", suffix=".md", mode="w", encoding="utf-8", delete=False) as tf:
                tf.write(raw_remote_body)
                tmp_body = tf.name
            try:
                chk = subprocess.run(["node", notes_verifier, "--verify-published-body", tmp_body, notes_path, version], capture_output=True, text=True)
                if chk.returncode != 0:
                    sys.exit(chk.stderr.strip() or chk.stdout.strip() or "❌ Published release body failed content verification")
            finally:
                Path(tmp_body).unlink(missing_ok=True)
        else:
            # Lightweight fallback when markdown-it is absent in minimal test fixtures: require
            # non-empty content lines (including leading horizontal indentation!) to match verbatim.
            remote_lines = remote_body.split("\n")
            for line in expected_body.split("\n"):
                if line.strip() and line not in remote_lines:
                    sys.exit("❌ Published release body is missing frozen release-note content; manual review required")

raw_assets = [a for a in (data.get("assets") or []) if isinstance(a, dict) and a.get("name")]
remote_names = [a["name"] for a in raw_assets]
if len(remote_names) != len(set(remote_names)):
    sys.exit(f"❌ Duplicate remote asset names detected: {remote_names!r}")
remote_set = set(remote_names)

missing = sorted(expected_set - remote_set)
if missing:
    sys.exit(f"❌ Remote release missing required asset(s): {missing!r}")

extra = sorted(remote_set - expected_set)
if expected_mode == "draft":
    if extra:
        sys.exit(f"❌ Draft release contains unexpected assets: {extra!r}")
else:
    # Already-published releases may include required celebration WebP artwork alongside strictly bound
    # DMG and MacPorts tarball assets (B7-07); reject any non-WebP unexpected asset.
    bad_extra = [name for name in extra if not name.lower().endswith(".webp")]
    if bad_extra:
        sys.exit(f"❌ Published release contains unexpected non-artwork assets: {bad_extra!r}")

# Freeze exact asset identity (id, name, state, size, digest) for every required release artifact (B7-02).
snapshot = {}
for a in raw_assets:
    name = a["name"]
    if name not in expected_set:
        continue
    asset_id = a.get("id")
    asset_state = a.get("state")
    if asset_state is not None and asset_state != "uploaded":
        sys.exit(f"❌ Remote asset {name} is not in uploaded state (state={asset_state!r})")
    snapshot[name] = {
        "id": asset_id,
        "name": name,
        "state": asset_state or "uploaded",
        "size": a.get("size"),
        "digest": a.get("digest"),
        "updated_at": a.get("updated_at"),
    }

if expected_snapshot_raw:
    expected_snapshot = json.loads(expected_snapshot_raw)
    if snapshot != expected_snapshot:
        sys.exit(
            f"❌ Remote release asset snapshot mutated after verification! "
            f"expected={expected_snapshot!r}, actual={snapshot!r}"
        )

print(json.dumps(snapshot, sort_keys=True))
PY
}

verify_release_by_id_and_downloads() {
    local release_id="$1"
    local expected_mode="$2" # draft | published
    local snap_before snap_after
    snap_before=$(verify_release_metadata_by_id "$release_id" "$expected_mode" "$FROZEN_ASSET_SNAPSHOT")
    if [ -z "$FROZEN_ASSET_SNAPSHOT" ]; then
        FROZEN_ASSET_SNAPSHOT="$snap_before"
    fi

    # Download each remote asset and verify SHA-256 against the FROZEN manifest digest (not mutable disk bytes).
    for asset in "${ASSETS[@]}"; do
        local name expected_sha actual_sha asset_id
        name=$(basename "$asset")
        if [ "$asset" = "$DMG_PATH" ]; then
            expected_sha="$FROZEN_DMG_SHA256"
        else
            expected_sha="$FROZEN_TARBALL_SHA256"
        fi
        asset_id=$(python3 - "$FROZEN_ASSET_SNAPSHOT" "$name" <<'PY'
import json, sys
snap = json.loads(sys.argv[1])
aid = snap.get(sys.argv[2], {}).get("id")
print("" if aid is None else str(aid))
PY
        )
        # Prefer downloading by immutable asset ID when present; fall back to tag+pattern when mocks omit numeric IDs.
        if [ -n "$asset_id" ] && [ "${FLUX_DOWNLOAD_BY_ASSET_ID:-1}" = "1" ]; then
            if ! gh api -H "Accept: application/octet-stream" "repos/$TARGET_REPO/releases/assets/$asset_id" > "$VERIFY_DIR/$name" 2>/dev/null || [ ! -s "$VERIFY_DIR/$name" ]; then
                gh release download "$TAG" --repo "$TARGET_REPO" --pattern "$name" --dir "$VERIFY_DIR" --clobber
            fi
        else
            gh release download "$TAG" --repo "$TARGET_REPO" --pattern "$name" --dir "$VERIFY_DIR" --clobber
        fi
        actual_sha=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$VERIFY_DIR/$name")
        if [ "$actual_sha" != "$expected_sha" ]; then
            echo "❌ Downloaded remote asset $name digest ($actual_sha) does not match frozen manifest digest ($expected_sha)" >&2
            exit 1
        fi
    done

    # Re-read the immutable release ID AFTER asset downloads complete and compare the FULL asset
    # snapshot (including asset IDs, sizes, states, digests) so a same-name replacement aborts (B7-02, P2-03).
    snap_after=$(verify_release_metadata_by_id "$release_id" "$expected_mode" "$FROZEN_ASSET_SNAPSHOT")
    if [ "$snap_after" != "$FROZEN_ASSET_SNAPSHOT" ]; then
        echo "❌ Remote release asset snapshot changed during download verification" >&2
        exit 1
    fi
}

GH_VIEW_ERR=$(mktemp)
GH_VIEW_RC=0
GH_RELEASE_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,isPrerelease,body,assets 2>"$GH_VIEW_ERR") || GH_VIEW_RC=$?
GH_ERR_TEXT=$(cat "$GH_VIEW_ERR")
rm -f "$GH_VIEW_ERR"

if [ "$GH_VIEW_RC" -ne 0 ]; then
    if is_definitive_gh_release_not_found "$GH_ERR_TEXT"; then
        if [ "$FEED_ONLY" -eq 1 ]; then
            echo "❌ --feed-only recovery requires an already-published GitHub release for $TAG (release not found); refusing to create a draft." >&2
            exit 1
        fi
        gh release create "$TAG" "${ASSETS[@]}" --repo "$TARGET_REPO" --verify-tag \
            --title "$TAG" --notes-file "$RELEASE_NOTES_FILE" --draft --prerelease=false
        GH_RELEASE_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,isPrerelease,body,assets)
    else
        echo "❌ Failed to query GitHub release $TAG on $TARGET_REPO: $GH_ERR_TEXT" >&2
        exit 1
    fi
fi

# Inspect existing or newly created release uniformly by immutable databaseId.
RELEASE_ACTIONS=$(python3 - "$GH_RELEASE_JSON" "$TAG" "$RELEASE_NOTES_FILE" "$FROZEN_NOTES_SHA256" "${ASSETS[@]}" <<'PY'
import hashlib, json, os, shlex, sys
from pathlib import Path

data = json.loads(sys.argv[1])
tag, notes_path, frozen_notes_sha = sys.argv[2:5]
expected_assets = [os.path.basename(p) for p in sys.argv[5:]]
expected_set = set(expected_assets)

release_id = data.get("databaseId")
if not isinstance(release_id, int) or release_id <= 0:
    sys.exit(f"❌ Missing immutable databaseId for release {tag}: {release_id!r}")
if data.get("tagName") != tag:
    sys.exit(f"❌ Release tagName mismatch: expected {tag}, got {data.get('tagName')!r}")
is_draft = bool(data.get("isDraft", False))
is_prerelease = bool(data.get("isPrerelease", False))
if is_prerelease:
    sys.exit("❌ Existing GitHub release is marked prerelease; refusing publication")

remote_assets = [a["name"] for a in (data.get("assets") or []) if isinstance(a, dict) and a.get("name")]
remote_set = set(remote_assets)

if is_draft:
    extra = sorted(remote_set - expected_set)
    if extra:
        sys.exit(f"❌ Existing draft contains unexpected assets: {', '.join(extra)}")
    notes_bytes = Path(notes_path).read_bytes()
    if hashlib.sha256(notes_bytes).hexdigest() != frozen_notes_sha:
        sys.exit("❌ release_notes_tmp.md mutated after preflight")
    def _norm_outer_blanks(t: str) -> str:
        ls = t.replace("\r\n", "\n").replace("\r", "\n").split("\n")
        while ls and not ls[0].strip():
            ls.pop(0)
        while ls and not ls[-1].strip():
            ls.pop()
        return "\n".join(ls)
    expected_body = _norm_outer_blanks(notes_bytes.decode("utf-8"))
    remote_body = _norm_outer_blanks(data.get("body") or "")
    need_notes = "no"
    if not remote_body.strip():
        need_notes = "yes"
    elif remote_body != expected_body:
        sys.exit("❌ Existing draft body differs from release_notes_tmp.md; resolve conflict manually")
    missing = [name for name in expected_assets if name not in remote_set]
    print(f"RELEASE_ID={release_id}")
    print("MODE=draft")
    print(f"NEED_NOTES={shlex.quote(need_notes)}")
    print(f"MISSING={shlex.quote(','.join(missing))}")
else:
    missing = [name for name in expected_assets if name not in remote_set]
    if missing:
        sys.exit(f"❌ Published release {','.join(missing)} asset(s) missing; refusing silent mutation of published release")
    print(f"RELEASE_ID={release_id}")
    print("MODE=published")
    print("NEED_NOTES=no")
    print("MISSING=")
PY
)
eval "$RELEASE_ACTIONS"

if [ "$FEED_ONLY" -eq 1 ] && [ "$MODE" != "published" ]; then
    echo "❌ --feed-only recovery requires an already-published GitHub release for $TAG (found mode=$MODE id=$RELEASE_ID); refusing draft repair or promotion." >&2
    exit 1
fi

# B11-12: Re-verify immutable RELEASE_ID, tag, draft flag, and still-missing target field immediately
# before EVERY repair mutation, and address both notes edits and asset uploads to immutable RELEASE_ID.
recheck_draft_before_repair() {
    local expected_repair="$1" # notes | asset:<name>
    local cur_json
    cur_json=$(gh api "repos/$TARGET_REPO/releases/$RELEASE_ID")
    python3 - "$cur_json" "$RELEASE_ID" "$TAG" "$expected_repair" <<'PY_DRAFT_GUARD'
import json, sys

data = json.loads(sys.argv[1])
expected_id, expected_tag, repair = int(sys.argv[2]), sys.argv[3], sys.argv[4]
if data.get("id") != expected_id:
    sys.exit(f"❌ Draft repair aborted: release ID mismatch (expected {expected_id}, got {data.get('id')!r})")
if data.get("tag_name") != expected_tag:
    sys.exit(f"❌ Draft repair aborted: tag_name mismatch (expected {expected_tag}, got {data.get('tag_name')!r})")
if data.get("draft") is not True:
    sys.exit(f"❌ Draft repair aborted: release id={expected_id} is no longer a draft (draft={data.get('draft')!r})")
if data.get("prerelease") is True:
    sys.exit(f"❌ Draft repair aborted: release id={expected_id} is marked prerelease")
if repair == "notes":
    if (data.get("body") or "").strip():
        sys.exit(f"❌ Draft repair aborted: release id={expected_id} body is no longer empty")
elif repair.startswith("asset:"):
    asset_name = repair.split(":", 1)[1]
    remote_names = {a.get("name") for a in (data.get("assets") or []) if isinstance(a, dict)}
    if asset_name in remote_names:
        sys.exit(f"❌ Draft repair aborted: asset {asset_name} already exists on release id={expected_id}")
PY_DRAFT_GUARD
}

if [ "$MODE" = "draft" ] && [ "$NEED_NOTES" = "yes" ]; then
    recheck_draft_before_repair "notes"
    TMP_NOTES_PATCH=$(mktemp)
    python3 - "$RELEASE_NOTES_FILE" "$FROZEN_NOTES_SHA256" "$TMP_NOTES_PATCH" <<'PY_NOTES_JSON'
import hashlib, json, sys
from pathlib import Path
notes_bytes = Path(sys.argv[1]).read_bytes()
if hashlib.sha256(notes_bytes).hexdigest() != sys.argv[2]:
    sys.exit("❌ release_notes_tmp.md mutated before draft notes repair")
Path(sys.argv[3]).write_text(json.dumps({"body": notes_bytes.decode("utf-8")}), encoding="utf-8")
PY_NOTES_JSON
    gh api -X PATCH "repos/$TARGET_REPO/releases/$RELEASE_ID" --input "$TMP_NOTES_PATCH" >/dev/null
    rm -f "$TMP_NOTES_PATCH"
    TMP_NOTES_PATCH=""
fi
if [ "$MODE" = "draft" ] && [ -n "$MISSING" ]; then
    IFS=',' read -r -a MISSING_ARR <<< "$MISSING"
    for name in "${MISSING_ARR[@]}"; do
        for asset in "${ASSETS[@]}"; do
            if [ "$(basename "$asset")" = "$name" ]; then
                recheck_draft_before_repair "asset:$name"
                ENCODED_NAME=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$name")
                gh api -X POST \
                    -H "Content-Type: application/octet-stream" \
                    "https://uploads.github.com/repos/$TARGET_REPO/releases/$RELEASE_ID/assets?name=${ENCODED_NAME}" \
                    --input "$asset" >/dev/null
            fi
        done
    done
fi

# Unified pre-promotion verification for BOTH fresh and resumed releases!
verify_release_by_id_and_downloads "$RELEASE_ID" "$MODE"

if [ "$MODE" = "draft" ]; then
    if [ "$FEED_ONLY" -eq 1 ]; then
        echo "❌ --feed-only recovery requires an already-published GitHub release for $TAG (found draft id=$RELEASE_ID); refusing promotion." >&2
        exit 1
    fi
    # Recheck remote tag, pinned local HEAD, remote origin/master pushability, and immutable draft ID +
    # complete asset snapshot immediately before promotion so GitHub never publishes ahead of a moved
    # local HEAD or diverged master (B7-02, P2-03, B16-01, B18-06).
    if [ "$(git rev-parse --verify HEAD)" != "$PREFLIGHT_HEAD_OID" ]; then
        echo "❌ Local HEAD moved since preflight validation (expected $PREFLIGHT_HEAD_OID, got $(git rev-parse --verify HEAD)); refusing GitHub promotion." >&2
        exit 1
    fi
    verify_remote_tag_matches_commit
    verify_remote_master_pushable_for_sparkle
    verify_release_metadata_by_id "$RELEASE_ID" "draft" "$FROZEN_ASSET_SNAPSHOT" >/dev/null
    PATCH_RESP=$(gh api -X PATCH "repos/$TARGET_REPO/releases/$RELEASE_ID" -F draft=false)
    python3 - "$PATCH_RESP" "$RELEASE_ID" "$TAG" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
expected_id, expected_tag = int(sys.argv[2]), sys.argv[3]
if (
    data.get("id") != expected_id
    or data.get("tag_name") != expected_tag
    or data.get("draft") is not False
    or data.get("prerelease") is True
):
    sys.exit(f"❌ GitHub PATCH response did not confirm published release {expected_tag} (id={expected_id}): {data!r}")
PY
    # Read back published release state (verifying frozen body verbatim right after promotion) AND
    # verify final published asset bytes before advancing Sparkle feed (B7-02, B9-16).
    verify_release_by_id_and_downloads "$RELEASE_ID" "just-published"
fi
GITHUB_CHANNEL_STATUS="complete"
record "github=complete sparkle=pending homebrew=pending (v$NEW_FULL_VERSION)" 1

STAGE=sparkle
CURRENT_APPCAST_SHA256=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' appcast.xml)
if [ "$CURRENT_APPCAST_SHA256" != "$FROZEN_APPCAST_SHA256" ]; then
    echo "❌ appcast.xml changed after preflight validation (expected $FROZEN_APPCAST_SHA256, got $CURRENT_APPCAST_SHA256); refusing commit/push." >&2
    exit 1
fi
python3 "$SCRIPT_DIR/write-appcast-item.py" \
    --verify-baseline "$TMP_BASELINE" \
    --require-target \
    --expected-sha256 "$FROZEN_APPCAST_SHA256" \
    --expected-enclosure-url "$EXPECTED_ENCLOSURE_URL" \
    --expected-enclosure-length "$EXPECTED_DMG_LENGTH" \
    --expected-build "$EXPECTED_BUILD_NUM" \
    --expected-link "$EXPECTED_RELEASE_LINK" \
    appcast.xml "$NEW_FULL_VERSION"
# Commit only appcast.xml whether modified in worktree or already staged, rechecking pinned index
# right before staging so a concurrent staged-only appcast edit is NEVER overwritten (B19-11).
if ! git diff --quiet -- appcast.xml || ! git diff --cached --quiet -- appcast.xml; then
    CUR_INDEX_APPCAST_SHA=$(git show :appcast.xml 2>/dev/null | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
    if [ "$CUR_INDEX_APPCAST_SHA" != "$PREFLIGHT_INDEX_APPCAST_SHA" ] && [ "$CUR_INDEX_APPCAST_SHA" != "$FROZEN_APPCAST_SHA256" ]; then
        echo "❌ Refusing publication: staged index contents of appcast.xml changed mid-publication; preserving staged blob." >&2
        exit 1
    fi
    git add -- appcast.xml
    STAGED_APPCAST_SHA256=$(git show :appcast.xml | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
    if [ "$STAGED_APPCAST_SHA256" != "$FROZEN_APPCAST_SHA256" ]; then
        echo "❌ Staged appcast.xml blob differs from frozen preflight digest; refusing commit." >&2
        exit 1
    fi
    git commit --only -m "chore(sparkle): update appcast.xml for $TAG" -- appcast.xml
fi
# Pin the exact publication commit OID ONCE, validate appcast.xml, macports/Portfile, and post-tag
# history at that immutable OID, push ONLY that OID, and verify remote origin/master readback (P2-04, B10-05).
SPARKLE_PUSH_COMMIT=$(git rev-parse --verify HEAD)
PINNED_APPCAST_SHA256=$(git show "${SPARKLE_PUSH_COMMIT}:appcast.xml" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
if [ "$PINNED_APPCAST_SHA256" != "$FROZEN_APPCAST_SHA256" ]; then
    echo "❌ Committed ${SPARKLE_PUSH_COMMIT}:appcast.xml ($PINNED_APPCAST_SHA256) differs from frozen preflight digest ($FROZEN_APPCAST_SHA256); refusing push." >&2
    exit 1
fi
if [ "$FEED_ONLY" -eq 1 ]; then
    python3 "$SCRIPT_DIR/release-manifest.py" verify --history-commit "$EXPECTED_COMMIT" --feed-base "$FEED_BASE_OID"
    verify_feed_only_commit_range "$FEED_BASE_OID" "$SPARKLE_PUSH_COMMIT"
else
    python3 "$SCRIPT_DIR/release-manifest.py" verify --target-commit "$SPARKLE_PUSH_COMMIT"
fi
# B13-20: Re-verify remote tag object AND peeled commit immediately before pushing Sparkle appcast!
verify_remote_tag_matches_commit
git push origin "${SPARKLE_PUSH_COMMIT}:refs/heads/master"
REMOTE_MASTER_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
if [ -z "$REMOTE_MASTER_OID" ] || [ "$REMOTE_MASTER_OID" != "$SPARKLE_PUSH_COMMIT" ]; then
    echo "❌ Remote origin/master (${REMOTE_MASTER_OID:-<empty>}) does not match pushed Sparkle commit ($SPARKLE_PUSH_COMMIT)." >&2
    exit 1
fi
# B13-20: Re-verify remote tag object AND peeled commit in post-push readback before recording completion!
verify_remote_tag_matches_commit
SPARKLE_CHANNEL_STATUS="complete"
record "github=complete sparkle=complete homebrew=pending (v$NEW_FULL_VERSION)" 1

STAGE=homebrew
# Pin canonical tap identity and reject local-origin bypasses; pass frozen manifest DMG path & SHA-256 (B7-04, B10-04, B11-15).
HOMEBREW_TAP_REPO="$CANONICAL_HOMEBREW_TAP_REPO" \
FLUX_ALLOW_LOCAL_TAP_ORIGIN=0 \
FLUX_DMG_PATH="$DMG_PATH" \
FLUX_EXPECTED_DMG_SHA256="$FROZEN_DMG_SHA256" \
    ./scripts/update-homebrew-cask.sh "$NEW_FULL_VERSION"
HOMEBREW_CHANNEL_STATUS="complete"
COMPLETED=1
record "github=complete sparkle=complete homebrew=complete (v$NEW_FULL_VERSION)" 1
printf 'GitHub and Sparkle published: %s (%s)\nHomebrew updater completed; consult its channel-specific result.\n' "$TAG" "$TARGET_REPO"
# Retain the notes: the manifest binds their bytes and retries need them.
