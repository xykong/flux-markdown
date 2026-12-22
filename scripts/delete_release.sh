#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

VERSION="${1:-}"

if [ -z "$VERSION" ]; then
    echo "❌ Error: Please specify a version to delete." >&2
    echo "Usage: ./scripts/delete_release.sh <version>" >&2
    echo "Example: ./scripts/delete_release.sh 1.0.0" >&2
    exit 1
fi

VERSION="${VERSION#v}"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Error: Invalid version format '$VERSION' (expected X.Y.Z)." >&2
    exit 1
fi
TAG="v$VERSION"

resolve_canonical_release_repo
verify_origin_matches_target_repo
verify_github_repo_access

if [ -f "appcast.xml" ] && grep -Fq "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" appcast.xml; then
    echo "⚠️  WARNING: appcast.xml currently references $VERSION. Remember to update Sparkle/Homebrew/MacPorts metadata consistently." >&2
fi

GH_ERR_FILE=$(mktemp)
cleanup_delete() {
    rm -f "$GH_ERR_FILE"
    release_release_operation_lock
}
trap cleanup_delete EXIT

# Coordinate publish and delete for the same repo + version via shared OS flock (P1-01).
acquire_release_operation_lock "$TARGET_REPO" "$VERSION"

# Capture immutable GitHub release identity (databaseId) BEFORE prompting.
HAS_GH_RELEASE=false
RELEASE_ID=""
RELEASE_DRAFT=""
GH_RC=0
GH_RELEASE_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,targetCommitish 2>"$GH_ERR_FILE") || GH_RC=$?
if [ "$GH_RC" -eq 0 ]; then
    HAS_GH_RELEASE=true
    # Avoid nested `eval "$(python3 ...)"` which triggers a syntax error in macOS /bin/bash 3.2.57 (P2-04).
    PARSED_RELEASE=""
    if ! PARSED_RELEASE=$(python3 - "$GH_RELEASE_JSON" "$TAG" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
tag = sys.argv[2]
if data.get('tagName') != tag:
    sys.exit(f"❌ Release tagName mismatch: expected {tag}, got {data.get('tagName')!r}")
rid = data.get('databaseId')
if not isinstance(rid, int) or rid <= 0:
    sys.exit(f"❌ Missing immutable databaseId for release {tag}")
draft = 'true' if bool(data.get('isDraft', False)) else 'false'
print(f"{rid} {draft}")
PY
    ); then
        exit 1
    fi
    read -r RELEASE_ID RELEASE_DRAFT <<EOF
$PARSED_RELEASE
EOF
    if ! [[ "$RELEASE_ID" =~ ^[0-9]+$ ]] || [[ "$RELEASE_DRAFT" != "true" && "$RELEASE_DRAFT" != "false" ]]; then
        echo "❌ Error: Failed to parse release identity from GitHub metadata." >&2
        exit 1
    fi
elif ! grep -qiE 'release not found' "$GH_ERR_FILE"; then
    echo "❌ Error: Could not query GitHub release $TAG on $TARGET_REPO (stopping to avoid split state):" >&2
    cat "$GH_ERR_FILE" >&2
    exit 1
fi

# Capture exact remote tag object ID AND peeled commit OID.
HAS_REMOTE_TAG=false
REMOTE_TAG_OID=""
REMOTE_TAG_COMMIT=""
LS_RC=0
LS_REMOTE_OUT=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}" 2>"$GH_ERR_FILE") || LS_RC=$?
if [ "$LS_RC" -ne 0 ]; then
    echo "❌ Error: Could not query remote tag refs/tags/$TAG:" >&2
    cat "$GH_ERR_FILE" >&2
    exit 1
fi
REMOTE_TAG_OID=$(printf '%s\n' "$LS_REMOTE_OUT" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
REMOTE_TAG_PEELED=$(printf '%s\n' "$LS_REMOTE_OUT" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1}' | head -n 1)
if [ -n "$REMOTE_TAG_OID" ]; then
    HAS_REMOTE_TAG=true
    REMOTE_TAG_COMMIT="${REMOTE_TAG_PEELED:-$REMOTE_TAG_OID}"
fi

# Capture exact local tag object ID AND peeled commit OID.
HAS_LOCAL_TAG=false
LOCAL_TAG_OID=""
LOCAL_TAG_COMMIT=""
if LOCAL_TAG_OID=$(git rev-parse --verify "refs/tags/$TAG" 2>/dev/null); then
    HAS_LOCAL_TAG=true
    LOCAL_TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
fi

if [ "$HAS_REMOTE_TAG" = true ] && [ "$HAS_LOCAL_TAG" = true ] && [ "$REMOTE_TAG_COMMIT" != "$LOCAL_TAG_COMMIT" ]; then
    echo "❌ Error: Local tag refs/tags/$TAG ($LOCAL_TAG_COMMIT) and remote tag ($REMOTE_TAG_COMMIT) point to different commits." >&2
    echo "   Refusing deletion until tag divergence is resolved manually." >&2
    exit 1
fi

echo "⚠️  DANGER: You are about to DELETE release $TAG"
echo "   Repository: $TARGET_REPO"
echo "   Found:"
if [ "$HAS_GH_RELEASE" = true ]; then
    echo "   - GitHub Release: id=$RELEASE_ID (draft=$RELEASE_DRAFT)"
else
    echo "   - GitHub Release: none"
fi
if [ "$HAS_REMOTE_TAG" = true ]; then
    echo "   - Remote tag refs/tags/$TAG: oid=$REMOTE_TAG_OID commit=$REMOTE_TAG_COMMIT"
else
    echo "   - Remote tag refs/tags/$TAG: none"
fi
if [ "$HAS_LOCAL_TAG" = true ]; then
    echo "   - Local tag refs/tags/$TAG:  oid=$LOCAL_TAG_OID commit=$LOCAL_TAG_COMMIT"
else
    echo "   - Local tag refs/tags/$TAG:  none"
fi
echo ""
confirm="n"
if ! read -p "❓ Are you sure you want to continue? (y/N) " confirm; then
    confirm="n"
fi
if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "Aborted."
    exit 0
fi

# Re-verify ALL target identities BEFORE issuing the first destructive delete operation (P1-01):
# 1. Verify remote and local Git tag OIDs FIRST (so no network check runs between final GitHub
#    release verification and the DELETE call).
# 2. Immediately BEFORE the first destructive delete, re-verify GitHub release presence/identity
#    by tag (catching releases that newly appeared after initial check) AND by immutable ID with
#    strict boolean draft validation.
if [ "$HAS_REMOTE_TAG" = true ]; then
    RECHECK_REMOTE_OUT=$(git ls-remote --tags origin "refs/tags/$TAG" 2>"$GH_ERR_FILE") || {
        echo "❌ Error: Failed to re-verify remote tag refs/tags/$TAG before deletion:" >&2
        cat "$GH_ERR_FILE" >&2
        exit 1
    }
    RECHECK_REMOTE_OID=$(printf '%s\n' "$RECHECK_REMOTE_OUT" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
    if [ "$RECHECK_REMOTE_OID" != "$REMOTE_TAG_OID" ]; then
        echo "❌ Remote tag refs/tags/$TAG changed while awaiting confirmation (expected $REMOTE_TAG_OID, got ${RECHECK_REMOTE_OID:-<absent>}); aborting." >&2
        exit 1
    fi
else
    RECHECK_REMOTE_OUT=$(git ls-remote --tags origin "refs/tags/$TAG" 2>"$GH_ERR_FILE") || {
        echo "❌ Error: Failed to re-verify absence of remote tag refs/tags/$TAG before deletion:" >&2
        cat "$GH_ERR_FILE" >&2
        exit 1
    }
    RECHECK_REMOTE_OID=$(printf '%s\n' "$RECHECK_REMOTE_OUT" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
    if [ -n "$RECHECK_REMOTE_OID" ]; then
        echo "❌ Remote tag refs/tags/$TAG appeared while awaiting confirmation ($RECHECK_REMOTE_OID); aborting." >&2
        exit 1
    fi
fi

if [ "$HAS_LOCAL_TAG" = true ]; then
    RECHECK_LOCAL_OID=$(git rev-parse --verify "refs/tags/$TAG" 2>/dev/null || true)
    if [ "$RECHECK_LOCAL_OID" != "$LOCAL_TAG_OID" ]; then
        echo "❌ Local tag refs/tags/$TAG changed while awaiting confirmation (expected $LOCAL_TAG_OID, got ${RECHECK_LOCAL_OID:-<absent>}); aborting." >&2
        exit 1
    fi
else
    if git rev-parse --verify "refs/tags/$TAG" >/dev/null 2>&1; then
        echo "❌ Local tag refs/tags/$TAG appeared while awaiting confirmation; aborting." >&2
        exit 1
    fi
fi

RECHECK_VIEW_RC=0
RECHECK_VIEW_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,targetCommitish 2>"$GH_ERR_FILE") || RECHECK_VIEW_RC=$?
if [ "$HAS_GH_RELEASE" = false ]; then
    if [ "$RECHECK_VIEW_RC" -eq 0 ]; then
        echo "❌ GitHub Release for $TAG appeared after initial check while awaiting confirmation; aborting deletion." >&2
        exit 1
    elif ! grep -qiE 'release not found' "$GH_ERR_FILE"; then
        echo "❌ Error: Could not re-verify absence of GitHub release $TAG before deletion:" >&2
        cat "$GH_ERR_FILE" >&2
        exit 1
    fi
else
    if [ "$RECHECK_VIEW_RC" -ne 0 ]; then
        echo "❌ GitHub Release $TAG changed or could not be re-verified by tag before deletion:" >&2
        cat "$GH_ERR_FILE" >&2
        exit 1
    fi
    python3 - "$RECHECK_VIEW_JSON" "$RELEASE_ID" "$TAG" "$RELEASE_DRAFT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
rid, tag, expected_draft = int(sys.argv[2]), sys.argv[3], sys.argv[4]
raw_draft = data.get('isDraft')
expected_draft_bool = (expected_draft == 'true')
if (
    type(raw_draft) is not bool
    or data.get('databaseId') != rid
    or data.get('tagName') != tag
    or raw_draft is not expected_draft_bool
):
    sys.exit(
        f"❌ Release {tag} changed before deletion "
        f"(expected id={rid}, tag={tag}, draft={expected_draft_bool}; "
        f"got id={data.get('databaseId')!r}, tag={data.get('tagName')!r}, draft={raw_draft!r}); aborting"
    )
PY
    RECHECK_JSON=$(gh api "repos/$TARGET_REPO/releases/$RELEASE_ID")
    python3 - "$RECHECK_JSON" "$RELEASE_ID" "$TAG" "$RELEASE_DRAFT" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
rid, tag, expected_draft = int(sys.argv[2]), sys.argv[3], sys.argv[4]
raw_draft = data.get('draft')
expected_draft_bool = (expected_draft == 'true')
if (
    type(raw_draft) is not bool
    or data.get('id') != rid
    or data.get('tag_name') != tag
    or raw_draft is not expected_draft_bool
):
    sys.exit(
        f"❌ Release {rid} changed while awaiting confirmation "
        f"(expected id={rid}, tag={tag}, draft={expected_draft_bool}; "
        f"got id={data.get('id')!r}, tag={data.get('tag_name')!r}, draft={raw_draft!r}); aborting"
    )
PY
fi

# Persist a structured step-by-step recovery record BEFORE the first remote mutation so any
# interruption after deleting the GitHub release leaves full identity/body/asset/tag evidence (B7-09).
mkdir -p build/artifacts
DELETE_RECOVERY_FILE="build/artifacts/delete-recovery-v${VERSION}.json"
update_delete_recovery() {
    local gh_status="$1"
    local remote_tag_status="$2"
    local local_tag_status="$3"
    python3 - "$DELETE_RECOVERY_FILE" "$VERSION" "$TAG" "$TARGET_REPO" "${RELEASE_ID:-}" "${RELEASE_DRAFT:-}" "${RECHECK_JSON:-}" "${REMOTE_TAG_OID:-}" "${LOCAL_TAG_OID:-}" "${LOCAL_TAG_COMMIT:-}" "$gh_status" "$remote_tag_status" "$local_tag_status" <<'PY_DEL_REC'
import json, os, sys, tempfile
from pathlib import Path

out_path, version, tag, repo, rid, draft, rel_json, remote_oid, local_oid, local_commit, gh_st, rt_st, lt_st = sys.argv[1:14]
body = ""
assets = []
if rel_json:
    try:
        parsed = json.loads(rel_json)
        body = parsed.get("body") or ""
        assets = [
            {"id": a.get("id"), "name": a.get("name"), "size": a.get("size")}
            for a in (parsed.get("assets") or [])
            if isinstance(a, dict)
        ]
    except Exception:
        pass
payload = json.dumps({
    "version": version,
    "tag": tag,
    "repo": repo,
    "release_id": int(rid) if rid.isdigit() else None,
    "release_draft": draft == "true" if draft in ("true", "false") else None,
    "release_body": body,
    "release_assets": assets,
    "remote_tag_oid": remote_oid or None,
    "local_tag_oid": local_oid or None,
    "local_tag_commit": local_commit or None,
    "steps": {
        "github_release": gh_st,
        "remote_tag": rt_st,
        "local_tag": lt_st,
    },
}, indent=2, sort_keys=True) + "\n"
target = Path(out_path)
fd, tmp = tempfile.mkstemp(prefix=".delete-rec-", suffix=".tmp", dir=str(target.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(payload)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, target)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY_DEL_REC
}

GH_STEP_STATUS=$([ "$HAS_GH_RELEASE" = true ] && echo "pending" || echo "skipped")
REMOTE_TAG_STEP_STATUS=$([ "$HAS_REMOTE_TAG" = true ] && echo "pending" || echo "skipped")
LOCAL_TAG_STEP_STATUS=$([ "$HAS_LOCAL_TAG" = true ] && echo "pending" || echo "skipped")
update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS"

if [ "$HAS_GH_RELEASE" = true ]; then
    echo "🗑️  Deleting verified GitHub Release id=$RELEASE_ID (draft=$RELEASE_DRAFT) on $TARGET_REPO..."
    gh api -X DELETE "repos/$TARGET_REPO/releases/$RELEASE_ID"
    # Confirm deletion by readback before marking github_release deleted (B7-09).
    if gh api "repos/$TARGET_REPO/releases/$RELEASE_ID" >/dev/null 2>&1; then
        echo "❌ GitHub Release id=$RELEASE_ID still present after DELETE; inspect $DELETE_RECOVERY_FILE" >&2
        exit 1
    fi
    GH_STEP_STATUS="deleted"
    update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS"
    echo "   ✅ GitHub Release id=$RELEASE_ID deleted."
else
    echo "   ⚠️  GitHub Release not found (skipping)."
fi

if [ "$HAS_REMOTE_TAG" = true ]; then
    echo "🗑️  Deleting Remote Tag refs/tags/$TAG (expected oid=$REMOTE_TAG_OID)..."
    if ! git push --force-with-lease="refs/tags/$TAG:$REMOTE_TAG_OID" origin ":refs/tags/$TAG"; then
        REMOTE_TAG_STEP_STATUS="failed"
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS"
        echo "❌ Failed to delete remote tag refs/tags/$TAG; inspect recovery log: $DELETE_RECOVERY_FILE" >&2
        exit 1
    fi
    REMOTE_TAG_STEP_STATUS="deleted"
    update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS"
    echo "   ✅ Remote tag deleted."
else
    echo "   ⚠️  Remote tag not found (skipping)."
fi

if [ "$HAS_LOCAL_TAG" = true ]; then
    echo "🗑️  Deleting Local Tag refs/tags/$TAG (expected oid=$LOCAL_TAG_OID)..."
    git update-ref -d "refs/tags/$TAG" "$LOCAL_TAG_OID"
    if git rev-parse --verify "refs/tags/$TAG" >/dev/null 2>&1; then
        echo "❌ Local tag refs/tags/$TAG still exists after update-ref -d; inspect $DELETE_RECOVERY_FILE" >&2
        exit 1
    fi
    LOCAL_TAG_STEP_STATUS="deleted"
    update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS"
    echo "   ✅ Local tag deleted (pointed to $LOCAL_TAG_COMMIT)."
else
    echo "   ⚠️  Local tag not found (skipping)."
fi

echo ""
echo "✅ Release $TAG deletion steps completed on $TARGET_REPO (audit log: $DELETE_RECOVERY_FILE)."
echo ""
echo "ℹ️  Local Git history was NOT modified (no destructive git reset --hard)."
if [ -n "$LOCAL_TAG_COMMIT" ]; then
    echo "   To undo the release commit safely on master without rewriting shared history:"
    echo "     git revert $LOCAL_TAG_COMMIT"
fi
