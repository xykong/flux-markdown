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

# R51 F-01: Reject redirected Git environments and cross-checkout invocations BEFORE any repo
# resolution, remote query, lock acquisition, or deletion journal access.
require_unredirected_release_checkout_or_subdir "$SCRIPT_DIR/.." "release deletion"

resolve_canonical_release_repo

# B20-03: Resolve and bind to the primary repository checkout root once so running delete_release.sh
# from a nested subdirectory (e.g. scripts/) never misses root deletion journals or appcast.xml,
# and running from a linked worktree cannot split recovery history across checkouts!
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || {
    echo "❌ Error: delete_release.sh must be run inside a Git checkout of $TARGET_REPO." >&2
    exit 1
}
if [ -z "$REPO_ROOT" ] || [ ! -d "$REPO_ROOT" ]; then
    echo "❌ Error: Could not resolve checkout root for $TARGET_REPO." >&2
    exit 1
fi
cd "$REPO_ROOT"
GIT_DIR_ABS=$(cd "$(git rev-parse --git-dir)" && pwd -P)
GIT_COMMON_ABS=$(cd "$(git rev-parse --git-common-dir)" && pwd -P)
if [ "$GIT_DIR_ABS" != "$GIT_COMMON_ABS" ]; then
    MAIN_ROOT=$(cd "$GIT_COMMON_ABS/.." && pwd -P)
    if [ -d "$MAIN_ROOT" ] && [ -e "$MAIN_ROOT/.git" ]; then
        echo "❌ Error: Running delete_release.sh from a linked worktree ($REPO_ROOT) could split deletion recovery journals from the primary checkout ($MAIN_ROOT). Re-run from $MAIN_ROOT." >&2
        exit 1
    fi
fi

verify_origin_matches_target_repo
verify_github_repo_access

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
elif ! is_definitive_gh_release_not_found "$(cat "$GH_ERR_FILE")"; then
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

# B31-02: Refuse symbolic local tags BEFORE confirmation (including dangling symbolic refs)
# so `git update-ref -d` can never follow a symbolic tag to a target branch like refs/heads/master!
if SYM_TAG_TARGET=$(git symbolic-ref --quiet "refs/tags/$TAG" 2>/dev/null); then
    echo "❌ Error: Local tag refs/tags/$TAG is a symbolic ref targeting '$SYM_TAG_TARGET'." >&2
    echo "   Refusing deletion to avoid modifying the target ref; inspect and remove the symbolic tag manually." >&2
    exit 1
fi

# Capture exact local tag object ID AND peeled commit OID, distinguishing confirmed absence
# from a Git query failure (B23-21).
HAS_LOCAL_TAG=false
LOCAL_TAG_OID=""
LOCAL_TAG_COMMIT=""
LOCAL_SHOW_REF_RC=0
LOCAL_SHOW_REF_OUT=$(git show-ref --verify "refs/tags/$TAG" 2>"$GH_ERR_FILE") || LOCAL_SHOW_REF_RC=$?
if [ "$LOCAL_SHOW_REF_RC" -eq 0 ]; then
    LOCAL_TAG_OID=$(printf '%s\n' "$LOCAL_SHOW_REF_OUT" | awk '{print $1}' | head -n 1)
    if ! [[ "$LOCAL_TAG_OID" =~ ^[0-9a-f]{40}$ ]]; then
        echo "❌ Error: Unexpected local tag OID from git show-ref: '$LOCAL_TAG_OID'" >&2
        exit 1
    fi
    HAS_LOCAL_TAG=true
    LOCAL_TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
elif [ "$LOCAL_SHOW_REF_RC" -ne 1 ] && [ "$LOCAL_SHOW_REF_RC" -ne 128 ]; then
    echo "❌ Error: Failed to query local tag refs/tags/$TAG (rc=$LOCAL_SHOW_REF_RC):" >&2
    cat "$GH_ERR_FILE" >&2
    exit 1
elif [ "$LOCAL_SHOW_REF_RC" -eq 128 ]; then
    # git show-ref --verify returns 128 when ref does not exist in some Git versions; verify repo health!
    if ! git rev-parse --git-dir >/dev/null 2>&1 || ! grep -qi 'not a valid ref' "$GH_ERR_FILE"; then
        echo "❌ Error: Git query error while checking local tag refs/tags/$TAG:" >&2
        cat "$GH_ERR_FILE" >&2
        exit 1
    fi
fi

if [ "$HAS_REMOTE_TAG" = true ] && [ "$HAS_LOCAL_TAG" = true ] && [ "$REMOTE_TAG_COMMIT" != "$LOCAL_TAG_COMMIT" ]; then
    echo "❌ Error: Local tag refs/tags/$TAG ($LOCAL_TAG_COMMIT) and remote tag ($REMOTE_TAG_COMMIT) point to different commits." >&2
    echo "   Refusing deletion until tag divergence is resolved manually." >&2
    exit 1
fi

# B17-13: Check Sparkle appcast.xml UNDER the release lock immediately before confirmation
# using namespace-aware XML parsing with trimmed element/attribute values, warning explicitly on
# unreadable or malformed feeds so multiline or edited entries are never silently missed!
if [ -e "appcast.xml" ] || [ -L "appcast.xml" ]; then
    python3 - "appcast.xml" "$VERSION" <<'PY_CHECK_APPCAST' >&2
from __future__ import annotations
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

feed_path, target_version = Path(sys.argv[1]), sys.argv[2]
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_SHORT = f"{{{SPARKLE_NS}}}shortVersionString"

try:
    root = ET.fromstring(feed_path.read_bytes())
except Exception as exc:
    print(
        f"⚠️  WARNING: Could not read or parse {feed_path} ({exc}); "
        f"verify Sparkle feed references for {target_version} manually before confirming deletion."
    )
    raise SystemExit(0)

matched = False
channels = root.findall("channel") or [root]
for channel in channels:
    for item in channel.findall("item"):
        sv = item.find(SPARKLE_SHORT)
        if sv is not None and (sv.text or "").strip() == target_version:
            matched = True
            break
        enc = item.find("enclosure")
        if enc is not None and (enc.attrib.get(SPARKLE_SHORT) or "").strip() == target_version:
            matched = True
            break
    if matched:
        break

if matched:
    print(
        f"⚠️  WARNING: {feed_path} currently references {target_version}. "
        "Remember to update Sparkle/Homebrew/MacPorts metadata consistently."
    )
PY_CHECK_APPCAST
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

if SYM_TAG_RECHECK=$(git symbolic-ref --quiet "refs/tags/$TAG" 2>/dev/null); then
    echo "❌ Local tag refs/tags/$TAG became a symbolic ref targeting '$SYM_TAG_RECHECK' while awaiting confirmation; aborting." >&2
    exit 1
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
    elif ! is_definitive_gh_release_not_found "$(cat "$GH_ERR_FILE")"; then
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
if not isinstance(data, dict):
    sys.exit("❌ Release metadata response is not a JSON object; aborting before deletion")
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
# B22-34: Require complete, typed recovery metadata (explicit body field with null/str semantics
# and strictly typed assets list) BEFORE writing initial recovery plan or issuing irreversible DELETE!
if 'body' not in data:
    sys.exit(f"❌ Incomplete release metadata for id={rid}: missing required 'body' field; refusing irreversible deletion.")
if data['body'] is not None and not isinstance(data['body'], str):
    sys.exit(f"❌ Malformed release metadata for id={rid}: 'body' must be string or null (got {type(data['body']).__name__}); refusing deletion.")
if 'assets' not in data or not isinstance(data['assets'], list):
    sys.exit(f"❌ Incomplete release metadata for id={rid}: missing or non-list 'assets' field; refusing irreversible deletion.")
for idx, asset in enumerate(data['assets']):
    if not isinstance(asset, dict):
        sys.exit(f"❌ Malformed asset entry #{idx} for release id={rid}: expected object; refusing deletion.")
    aid = asset.get('id')
    aname = asset.get('name')
    asize = asset.get('size')
    if type(aid) is not int or aid <= 0:
        sys.exit(f"❌ Malformed asset entry #{idx} for release id={rid}: invalid id={aid!r}; refusing deletion.")
    if not isinstance(aname, str) or not aname.strip():
        sys.exit(f"❌ Malformed asset entry #{idx} for release id={rid}: invalid name={aname!r}; refusing deletion.")
    if type(asize) is not int or asize < 0:
        sys.exit(f"❌ Malformed asset entry #{idx} for release id={rid}: invalid size={asize!r}; refusing deletion.")
PY
fi

# Persist a structured step-by-step recovery record BEFORE the first remote mutation so any
# interruption after deleting the GitHub release leaves full identity/body/asset/tag evidence (B7-09).
# Across retries for the same repo + version + release identity (or post-delete tag cleanup), preserve
# immutable pre-deletion metadata and append transitions (B8-02). When a DIFFERENT recreated release ID
# appears for the same version, archive the previous recovery log and start a fresh chain so the new
# release's body/assets/tags are never dropped or mixed with the old record (B9-18, B9-19).
mkdir -p build/artifacts
SAFE_DELETE_REPO=$(printf '%s' "$CANONICAL_TARGET_REPO" | tr -c 'a-z0-9._-' '_')
DELETE_RECOVERY_FILE="build/artifacts/delete-recovery-${SAFE_DELETE_REPO}-v${VERSION}.json"
LEGACY_RECOVERY_FILE="build/artifacts/delete-recovery-v${VERSION}.json"
DELETE_ATTEMPT_ID=$(python3 -c 'import datetime, uuid; print(datetime.datetime.utcnow().strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8])')
update_delete_recovery() {
    local gh_status="$1"
    local remote_tag_status="$2"
    local local_tag_status="$3"
    local note="${4:-}"
    python3 - "$DELETE_RECOVERY_FILE" "$LEGACY_RECOVERY_FILE" "$SAFE_DELETE_REPO" "$VERSION" "$TAG" "$TARGET_REPO" "${RELEASE_ID:-}" "${RELEASE_DRAFT:-}" "${RECHECK_JSON:-}" "${REMOTE_TAG_OID:-}" "${REMOTE_TAG_COMMIT:-}" "${LOCAL_TAG_OID:-}" "${LOCAL_TAG_COMMIT:-}" "$gh_status" "$remote_tag_status" "$local_tag_status" "$DELETE_ATTEMPT_ID" "$note" <<'PY_DEL_REC'
import datetime, json, os, shutil, sys, tempfile
from pathlib import Path

(
    out_path, legacy_path, safe_repo, version, tag, repo, rid, draft, rel_json,
    remote_oid, remote_commit, local_oid, local_commit, gh_st, rt_st, lt_st, attempt_id, note
) = sys.argv[1:19]

target = Path(out_path)
legacy = Path(legacy_path)

# B10-11: Stop BEFORE any mutation if a previously present recovery journal cannot be decoded or
# attributed to this exact (repo, version), preserving its exact original bytes on disk.
existing = None
for candidate in (target, legacy):
    if not candidate.is_file():
        continue
    try:
        parsed_existing = json.loads(candidate.read_text(encoding="utf-8"))
    except Exception as exc:
        sys.exit(
            f"❌ Existing deletion recovery journal {candidate} is damaged/undecodable ({exc}); "
            f"preserving original bytes and aborting before any mutation."
        )
    if not isinstance(parsed_existing, dict):
        sys.exit(
            f"❌ Existing deletion recovery journal {candidate} is not a JSON object; "
            f"preserving original bytes and aborting before any mutation."
        )
    rec_repo = str(parsed_existing.get("repo") or "").strip().lower()
    rec_ver = parsed_existing.get("version")
    if rec_repo != repo.lower() or rec_ver != version:
        sys.exit(
            f"❌ Existing deletion recovery journal {candidate} belongs to ({rec_repo or '<unknown>'}, v{rec_ver}) "
            f"rather than ({repo.lower()}, v{version}); preserving original bytes and aborting before any mutation."
        )
    if candidate == target:
        existing = parsed_existing
    elif existing is None:
        existing = parsed_existing

body = ""
assets = []
if rel_json:
    try:
        parsed = json.loads(rel_json)
    except Exception as exc:
        sys.exit(f"❌ Could not decode release metadata JSON for recovery snapshot ({exc}); refusing deletion.")
    if not isinstance(parsed, dict) or "body" not in parsed or (parsed["body"] is not None and not isinstance(parsed["body"], str)):
        sys.exit("❌ Incomplete or malformed release 'body' in recovery snapshot metadata; refusing deletion.")
    raw_assets = parsed.get("assets")
    if not isinstance(raw_assets, list):
        sys.exit("❌ Incomplete or non-list release 'assets' in recovery snapshot metadata; refusing deletion.")
    body = parsed["body"] if parsed["body"] is not None else ""
    for idx, a in enumerate(raw_assets):
        if (
            not isinstance(a, dict)
            or type(a.get("id")) is not int or a["id"] <= 0
            or not isinstance(a.get("name"), str) or not a["name"].strip()
            or type(a.get("size")) is not int or a["size"] < 0
        ):
            sys.exit(f"❌ Malformed asset #{idx} in recovery snapshot metadata ({a!r}); refusing deletion.")
        assets.append({"id": a["id"], "name": a["name"], "size": a["size"]})

cur_release_id = int(rid) if rid.isdigit() else None
cur_release_draft = (draft == "true") if draft in ("true", "false") else None
cur_remote_oid = remote_oid or None
cur_remote_commit = remote_commit or None
cur_local_oid = local_oid or None
cur_local_commit = local_commit or None

cur_snapshot = {
    "release_id": cur_release_id,
    "release_draft": cur_release_draft,
    "release_body": body,
    "release_assets": assets,
    "remote_tag_oid": cur_remote_oid,
    "remote_tag_commit": cur_remote_commit,
    "local_tag_oid": cur_local_oid,
    "local_tag_commit": cur_local_commit,
}

# B10-10: Detect a new release/tag incarnation and archive the prior chain intact whenever:
# - a different numeric release_id appears, OR
# - a real release_id appears after a tag-only recovery chain (prev_id is None), OR
# - remote/local tag OID or peeled commit changes from the recorded incarnation!
if existing is not None:
    prev_snap = existing.get("initial_snapshot") if isinstance(existing.get("initial_snapshot"), dict) else {}
    prev_id = existing.get("release_id") if existing.get("release_id") is not None else prev_snap.get("release_id")
    prev_rt_oid = existing.get("remote_tag_oid") or prev_snap.get("remote_tag_oid")
    prev_rt_commit = existing.get("remote_tag_commit") or prev_snap.get("remote_tag_commit")
    prev_lt_oid = existing.get("local_tag_oid") or prev_snap.get("local_tag_oid")
    prev_lt_commit = existing.get("local_tag_commit") or prev_snap.get("local_tag_commit")

    new_incarnation = (
        (prev_id is not None and cur_release_id is not None and prev_id != cur_release_id)
        or (prev_id is None and cur_release_id is not None)
        or (prev_rt_oid is not None and cur_remote_oid is not None and prev_rt_oid != cur_remote_oid)
        or (prev_rt_commit is not None and cur_remote_commit is not None and prev_rt_commit != cur_remote_commit)
        or (prev_lt_oid is not None and cur_local_oid is not None and prev_lt_oid != cur_local_oid)
        or (prev_lt_commit is not None and cur_local_commit is not None and prev_lt_commit != cur_local_commit)
    )
    if new_incarnation:
        # B12-17 & B14-04: Preserve unresolved GitHub release IDs across rotation while subtracting
        # every release ID already confirmed reconciled (404/deleted) so a previously confirmed-absent
        # replacement ID is NEVER re-added from an aggregate status!
        prior_reconciled_ids = [
            int(x) for x in (existing.get("reconciled_release_ids") or [])
            if isinstance(x, int) and x > 0
        ]
        prior_id_statuses = existing.get("release_id_statuses") if isinstance(existing.get("release_id_statuses"), dict) else {}
        for k_id, v_st in prior_id_statuses.items():
            if str(k_id).isdigit() and int(k_id) > 0 and v_st == "deleted":
                kid_int = int(k_id)
                if kid_int not in prior_reconciled_ids:
                    prior_reconciled_ids.append(kid_int)
        prior_reconciled_set = set(prior_reconciled_ids)
        prior_unresolved_ids = [
            int(x) for x in (existing.get("unresolved_release_ids") or [])
            if isinstance(x, int) and x > 0 and int(x) not in prior_reconciled_set
        ]
        prior_gh_st = (existing.get("steps") or {}).get("github_release")
        if prior_gh_st in ("pending", "unknown", "still-present"):
            if (
                isinstance(prev_id, int)
                and prev_id > 0
                and prev_id not in prior_reconciled_set
                and prev_id not in prior_unresolved_ids
            ):
                prior_unresolved_ids.append(prev_id)
        label = f"id{prev_id}" if prev_id is not None else "tagonly"
        archive_path = target.parent / f"delete-recovery-{safe_repo}-v{version}-{label}-{attempt_id}.json"
        if not archive_path.exists():
            src_to_archive = target if target.is_file() else legacy
            if src_to_archive.is_file():
                # B21-16: Stage archival copy outside the `delete-recovery-*.json` glob, verify
                # exact bytes and valid JSON, fsync, and publish atomically BEFORE replacing the
                # primary recovery journal so an interrupted copy can never leave a partial archive!
                src_bytes = src_to_archive.read_bytes()
                parsed_src = json.loads(src_bytes.decode("utf-8"))
                if not isinstance(parsed_src, dict):
                    raise ValueError(f"Prior recovery journal {src_to_archive} is not a JSON object")
                afd, atmp = tempfile.mkstemp(
                    prefix=f".{archive_path.name}.",
                    suffix=".tmp",
                    dir=str(archive_path.parent),
                )
                try:
                    with os.fdopen(afd, "wb") as afh:
                        if os.environ.get("FLUX_TEST_FAIL_DELETE_ARCHIVE_COPY") == "1":
                            afh.write(src_bytes[:max(1, len(src_bytes) // 3)])
                            afh.flush()
                            raise OSError("injected partial deletion archive copy failure")
                        afh.write(src_bytes)
                        afh.flush()
                        os.fsync(afh.fileno())
                    staged_bytes = Path(atmp).read_bytes()
                    if staged_bytes != src_bytes or not isinstance(json.loads(staged_bytes.decode("utf-8")), dict):
                        raise ValueError(f"Staged deletion archive {atmp} failed byte/JSON verification")
                    os.replace(atmp, archive_path)
                    _adfd = os.open(str(archive_path.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
                    try:
                        os.fsync(_adfd)
                    finally:
                        os.close(_adfd)
                except BaseException:
                    try:
                        os.unlink(atmp)
                    except OSError:
                        pass
                    raise
        existing = None
    else:
        prior_reconciled_ids = [
            int(x) for x in (existing.get("reconciled_release_ids") or [])
            if isinstance(x, int) and x > 0
        ]
        prior_reconciled_set = set(prior_reconciled_ids)
        prior_unresolved_ids = [
            int(x) for x in (existing.get("unresolved_release_ids") or [])
            if isinstance(x, int) and x > 0 and int(x) not in prior_reconciled_set
        ]
else:
    prior_reconciled_ids = []
    prior_unresolved_ids = []

# Preserve immutable pre-deletion snapshot for this incarnation and merge last-known non-null
# fields across partial retries so a tag-only retry NEVER resets release_id/body/assets to null/empty (B8-02, B10-10).
if existing is not None:
    initial_snapshot = existing.get("initial_snapshot")
    if not isinstance(initial_snapshot, dict):
        initial_snapshot = {
            "release_id": existing.get("release_id"),
            "release_draft": existing.get("release_draft"),
            "release_body": existing.get("release_body") or "",
            "release_assets": existing.get("release_assets") or [],
            "remote_tag_oid": existing.get("remote_tag_oid"),
            "remote_tag_commit": existing.get("remote_tag_commit"),
            "local_tag_oid": existing.get("local_tag_oid"),
            "local_tag_commit": existing.get("local_tag_commit"),
        }

    def first_non_null(*vals):
        for v in vals:
            if v is not None:
                return v
        return None

    final_release_id = first_non_null(existing.get("release_id"), initial_snapshot.get("release_id"), cur_release_id)
    final_release_draft = first_non_null(existing.get("release_draft"), initial_snapshot.get("release_draft"), cur_release_draft)
    existing_body = existing.get("release_body") or initial_snapshot.get("release_body") or ""
    final_release_body = existing_body if (existing.get("release_id") is not None or initial_snapshot.get("release_id") is not None or existing_body) else body
    existing_assets = existing.get("release_assets") if existing.get("release_assets") else (initial_snapshot.get("release_assets") or [])
    final_release_assets = existing_assets if (existing.get("release_id") is not None or initial_snapshot.get("release_id") is not None or existing_assets) else assets
    final_remote_oid = first_non_null(existing.get("remote_tag_oid"), initial_snapshot.get("remote_tag_oid"), cur_remote_oid)
    final_remote_commit = first_non_null(existing.get("remote_tag_commit"), initial_snapshot.get("remote_tag_commit"), cur_remote_commit)
    final_local_oid = first_non_null(existing.get("local_tag_oid"), initial_snapshot.get("local_tag_oid"), cur_local_oid)
    final_local_commit = first_non_null(existing.get("local_tag_commit"), initial_snapshot.get("local_tag_commit"), cur_local_commit)

    prior_steps = existing.get("steps") if isinstance(existing.get("steps"), dict) else {}
    # Never let a later "skipped" turn an unresolved ("pending"/"unknown"/"still-present"/"moved"),
    # unrecognized/unsupported (B27-15), or already "deleted" step outcome into "skipped" (B8-02, B11-20, B22-35).
    prev_gh_st = prior_steps.get("github_release")
    if gh_st == "skipped" and isinstance(prev_gh_st, str) and prev_gh_st != "skipped":
        effective_gh_st = prev_gh_st if prev_gh_st in ("deleted", "unknown", "pending", "still-present") else "unknown"
    else:
        effective_gh_st = gh_st
    prev_rt_st = prior_steps.get("remote_tag")
    if rt_st == "skipped" and isinstance(prev_rt_st, str) and prev_rt_st != "skipped":
        effective_rt_st = prev_rt_st if prev_rt_st in ("deleted", "unknown", "pending", "still-present", "moved") else "unknown"
    else:
        effective_rt_st = rt_st
    prev_lt_st = prior_steps.get("local_tag")
    if lt_st == "skipped" and isinstance(prev_lt_st, str) and prev_lt_st != "skipped":
        effective_lt_st = prev_lt_st if prev_lt_st in ("deleted", "unknown", "pending", "still-present", "moved") else "unknown"
    else:
        effective_lt_st = lt_st
    transitions = list(existing.get("transitions") or []) if isinstance(existing.get("transitions"), list) else []
else:
    initial_snapshot = dict(cur_snapshot)
    final_release_id = cur_release_id
    final_release_draft = cur_release_draft
    final_release_body = body
    final_release_assets = assets
    final_remote_oid = cur_remote_oid
    final_remote_commit = cur_remote_commit
    final_local_oid = cur_local_oid
    final_local_commit = cur_local_commit
    effective_gh_st, effective_rt_st, effective_lt_st = gh_st, rt_st, lt_st
    transitions = []

entry = {
    "attempt_id": attempt_id,
    "timestamp": datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
    "observed_release_id": cur_release_id,
    "observed_snapshot": cur_snapshot,
    "steps": {
        "github_release": gh_st,
        "remote_tag": rt_st,
        "local_tag": lt_st,
    },
}
if note:
    entry["note"] = note
transitions.append(entry)

reconciled_ids = list(prior_reconciled_ids)
if existing is not None:
    for x in (existing.get("reconciled_release_ids") or []):
        if isinstance(x, int) and x > 0 and x not in reconciled_ids:
            reconciled_ids.append(x)
# Also incorporate cross-archive reconciled AND unresolved IDs supplied by the startup scanner so
# archive-only unresolved IDs are persisted into every journal write (preventing MISSING_ID on retry!)
# and already-confirmed reconciled IDs are subtracted atomically (B14-04, B26-13).
env_extra_reconciled = os.environ.get("FLUX_ALL_RECONCILED_RELEASE_IDS", "").strip()
for tok in env_extra_reconciled.split(","):
    tok = tok.strip()
    if tok.isdigit() and int(tok) > 0 and int(tok) not in reconciled_ids:
        reconciled_ids.append(int(tok))

env_extra_unresolved = os.environ.get("FLUX_ALL_UNRESOLVED_RELEASE_IDS", "").strip()
for tok in env_extra_unresolved.split(","):
    tok = tok.strip()
    if tok.isdigit() and int(tok) > 0:
        uid_int = int(tok)
        if uid_int not in reconciled_ids and uid_int not in prior_unresolved_ids:
            prior_unresolved_ids.append(uid_int)

id_statuses = {}
if existing is not None and isinstance(existing.get("release_id_statuses"), dict):
    for k_id, v_st in existing["release_id_statuses"].items():
        if str(k_id).isdigit() and isinstance(v_st, str):
            id_statuses[str(k_id)] = v_st
for rid in reconciled_ids:
    id_statuses[str(rid)] = "deleted"

if note == "reconcile-confirmed-404" or note == "readback-confirmed-404":
    reconciled_target = os.environ.get("FLUX_RECONCILED_RELEASE_ID", "").strip()
    if reconciled_target.isdigit() and int(reconciled_target) > 0:
        rid_int = int(reconciled_target)
        prior_unresolved_ids = [x for x in prior_unresolved_ids if x != rid_int]
        if rid_int not in reconciled_ids:
            reconciled_ids.append(rid_int)
        id_statuses[str(rid_int)] = "deleted"
    elif isinstance(final_release_id, int) and final_release_id > 0:
        prior_unresolved_ids = [x for x in prior_unresolved_ids if x != final_release_id]
        if final_release_id not in reconciled_ids:
            reconciled_ids.append(final_release_id)
        id_statuses[str(final_release_id)] = "deleted"
    # B13-16: When reconciling the LAST remaining unresolved ID leaves no pending IDs,
    # commit steps.github_release="deleted" atomically in the SAME journal replacement!
    reconciled_set = set(reconciled_ids)
    prior_unresolved_ids = [x for x in prior_unresolved_ids if x not in reconciled_set]
    if note == "reconcile-confirmed-404" and not prior_unresolved_ids and gh_st == "deleted":
        effective_gh_st = "deleted"
elif effective_gh_st in ("pending", "unknown", "still-present") and isinstance(final_release_id, int) and final_release_id > 0:
    if final_release_id not in prior_unresolved_ids and final_release_id not in reconciled_ids:
        prior_unresolved_ids.append(final_release_id)
    if final_release_id not in reconciled_ids:
        id_statuses[str(final_release_id)] = effective_gh_st
reconciled_set = set(reconciled_ids)
prior_unresolved_ids = [x for x in prior_unresolved_ids if x not in reconciled_set]

payload = json.dumps({
    "version": version,
    "tag": tag,
    "repo": repo,
    "release_id": final_release_id,
    "unresolved_release_ids": prior_unresolved_ids,
    "reconciled_release_ids": reconciled_ids,
    "release_id_statuses": id_statuses,
    "release_draft": final_release_draft,
    "release_body": final_release_body,
    "release_assets": final_release_assets,
    "remote_tag_oid": final_remote_oid,
    "remote_tag_commit": final_remote_commit,
    "local_tag_oid": final_local_oid,
    "local_tag_commit": final_local_commit,
    "initial_snapshot": initial_snapshot,
    "steps": {
        "github_release": effective_gh_st,
        "remote_tag": effective_rt_st,
        "local_tag": effective_lt_st,
    },
    "transitions": transitions,
}, indent=2, sort_keys=True) + "\n"
fd, tmp = tempfile.mkstemp(prefix=".delete-rec-", suffix=".tmp", dir=str(target.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(payload)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, target)
    _tdfd = os.open(str(target.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(_tdfd)
    finally:
        os.close(_tdfd)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY_DEL_REC
}

verify_release_id_deleted_readback() {
    local target_rid="$1"
    READBACK_VERDICT="unknown"
    READBACK_DETAIL=""
    local rb_err_file rb_out="" rb_rc=0 rb_err="" rb_status=""
    rb_err_file=$(mktemp)
    rb_out=$(gh api "repos/$TARGET_REPO/releases/$target_rid" --include 2>"$rb_err_file") || rb_rc=$?
    rb_err=$(cat "$rb_err_file")
    rm -f "$rb_err_file"
    if [ "$rb_rc" -eq 0 ]; then
        READBACK_VERDICT="still-present"
        READBACK_DETAIL="readback-still-present"
        return 0
    fi
    rb_status=$(python3 - "$rb_out" "$rb_err" <<'PY_RB_STATUS'
import json, re, sys

stdout_text, stderr_text = sys.argv[1], sys.argv[2]
statuses = []

# B21-15: Parse BOTH versioned (`HTTP/2 404`, `HTTP/1.1 503`) AND unversioned (`HTTP 404`)
# status codes consistently across BOTH stdout and stderr so conflicting transport statuses
# (e.g. `HTTP/2 404` on stdout + `HTTP/2 503` on stderr, or vice versa) are NEVER treated as
# unambiguous proof of deletion!
def _collect_http_statuses(text: str, *, allow_redirect_chain: bool) -> list[int]:
    found: list[int] = []
    # Extract leading HTTP response header status lines (if present) so 1xx/3xx redirect hops
    # preceding a final status line do not pollute the verdict, while any conflicting 4xx/5xx
    # status line is ALWAYS preserved.
    header_lines = re.findall(r'(?m)^HTTP/[0-9.]+\s+([1-5][0-9]{2})\b', text)
    if header_lines:
        codes = [int(c) for c in header_lines]
        if allow_redirect_chain:
            non_redirect = [c for c in codes if not (100 <= c < 200 or 300 <= c < 400)]
            found.extend(non_redirect if non_redirect else [codes[-1]])
        else:
            found.extend(codes)
    for m in re.finditer(r'(?i)\bHTTP(?:/[0-9.]+)?\s+([1-5][0-9]{2})\b', text):
        code = int(m.group(1))
        if allow_redirect_chain and header_lines and (100 <= code < 200 or 300 <= code < 400):
            continue
        found.append(code)
    return found

statuses.extend(_collect_http_statuses(stdout_text, allow_redirect_chain=True))
statuses.extend(_collect_http_statuses(stderr_text, allow_redirect_chain=False))

# 3. Structured JSON `"status": "404"` or `"status": 404` in response body.
body_candidate = stdout_text
if "\r\n\r\n" in body_candidate:
    body_candidate = body_candidate.split("\r\n\r\n", 1)[1]
elif "\n\n" in body_candidate:
    body_candidate = body_candidate.split("\n\n", 1)[1]
try:
    parsed = json.loads(body_candidate)
    if isinstance(parsed, dict) and parsed.get("status") is not None:
        st = str(parsed["status"]).strip()
        if re.fullmatch(r'[1-5][0-9]{2}', st):
            statuses.append(int(st))
except Exception:
    pass

unique = sorted(set(statuses))
if unique == [404]:
    print("404")
else:
    print("unknown")
PY_RB_STATUS
    )
    if [ "$rb_status" != "404" ]; then
        READBACK_VERDICT="unknown"
        READBACK_DETAIL="readback-inconclusive-error"
        [ -n "$rb_err" ] && printf '%s\n' "$rb_err" >&2
        return 0
    fi
    if ! verify_github_repo_access >/dev/null 2>&1; then
        READBACK_VERDICT="unknown"
        READBACK_DETAIL="readback-repo-access-unverified"
        return 0
    fi
    READBACK_VERDICT="deleted"
    READBACK_DETAIL="readback-confirmed-404"
    return 0
}

# B11-20, B12-17, B13-02, B13-17, B15-19: Validate EVERY active, legacy, AND archived matching
# deletion recovery journal strictly BEFORE initial plan; halt immediately with the exact failing
# path on unreadable, malformed, non-object, or misattributed archives instead of skipping them!
PRIOR_UNRESOLVED_RELEASE_IDS=()
PRIOR_UNRESOLVED_MISSING_ID=false
PRIOR_SCAN_OUT=$(python3 - "$DELETE_RECOVERY_FILE" "$LEGACY_RECOVERY_FILE" "$TARGET_REPO" "$VERSION" "$SAFE_DELETE_REPO" "${RELEASE_ID:-}" <<'PY_PRIOR_UNRES'
import json, sys
from pathlib import Path
rec_p, leg_p, repo, ver, safe_repo, live_rid_raw = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3].lower(), sys.argv[4], sys.argv[5], sys.argv[6]
live_rid = int(live_rid_raw) if live_rid_raw.isdigit() else None
candidates = [rec_p, leg_p]
if rec_p.parent.is_dir():
    candidates.extend(sorted(rec_p.parent.glob(f"delete-recovery-{safe_repo}-v{ver}-*.json")))

def _require_pos_int(val, field_name, cand_path):
    if isinstance(val, bool) or not isinstance(val, int) or val <= 0:
        sys.exit(
            f"❌ Malformed {field_name} entry ({val!r}) in deletion recovery journal {cand_path}; "
            "expected positive integer (non-boolean). Preserving evidence and aborting."
        )
    return val

def _validate_id_list(data_obj, key, cand_path):
    raw = data_obj.get(key)
    if raw is None:
        return []
    if not isinstance(raw, list):
        sys.exit(
            f"❌ Malformed {key} ({raw!r}) in deletion recovery journal {cand_path}; "
            "expected JSON array of positive integers. Preserving evidence and aborting."
        )
    return [_require_pos_int(item, key, cand_path) for item in raw]

parsed_records = []
for cand in candidates:
    if not cand.exists() and not cand.is_symlink():
        continue
    if cand.is_symlink() or not cand.is_file():
        sys.exit(f"❌ Matching deletion recovery journal {cand} is not a regular file; preserving evidence and aborting.")
    try:
        data = json.loads(cand.read_text(encoding="utf-8"))
    except Exception as exc:
        sys.exit(f"❌ Matching deletion recovery journal {cand} is unreadable or malformed ({exc}); preserving evidence and aborting.")
    if not isinstance(data, dict):
        sys.exit(f"❌ Matching deletion recovery journal {cand} is not a JSON object; preserving evidence and aborting.")
    rec_repo = str(data.get("repo") or "").strip().lower()
    rec_ver = data.get("version")
    if rec_repo != repo or rec_ver != ver:
        sys.exit(
            f"❌ Matching deletion recovery journal {cand} is misattributed to ({rec_repo or '<unknown>'}, v{rec_ver}) "
            f"instead of ({repo}, v{ver}); preserving evidence and aborting."
        )
    # B25-12: Validate EVERY recovery array, release_id, and steps map strictly BEFORE aggregation!
    steps_obj = data.get("steps")
    if steps_obj is not None and not isinstance(steps_obj, dict):
        sys.exit(f"❌ Malformed steps map in deletion recovery journal {cand}; preserving evidence and aborting.")
    raw_rid = data.get("release_id")
    validated_rid = None if raw_rid is None else _require_pos_int(raw_rid, "release_id", cand)
    validated_reconciled = _validate_id_list(data, "reconciled_release_ids", cand)
    validated_unresolved = _validate_id_list(data, "unresolved_release_ids", cand)
    gh_step = (steps_obj or {}).get("github_release")
    if gh_step is not None and not isinstance(gh_step, str):
        sys.exit(f"❌ Malformed steps.github_release ({gh_step!r}) in deletion recovery journal {cand}; preserving evidence and aborting.")
    # B27-15 & B28-15: Validate every persisted step state against allowed values; any unsupported,
    # whitespace-corrupted, or missing/null github_release status on a journal carrying a positive
    # release_id MUST be treated as unresolved unless independently confirmed deleted!
    ALLOWED_GH_STEPS = {"pending", "deleted", "skipped", "unknown", "still-present"}
    if gh_step is None and validated_rid is not None:
        gh_step = "unknown"
    elif gh_step is not None and gh_step not in ALLOWED_GH_STEPS:
        gh_step = "unknown"
    for tag_step_key in ("remote_tag", "local_tag"):
        tval = (steps_obj or {}).get(tag_step_key)
        if tval is not None and not isinstance(tval, str):
            sys.exit(f"❌ Malformed steps.{tag_step_key} ({tval!r}) in deletion recovery journal {cand}; preserving evidence and aborting.")
    parsed_records.append((cand, data, validated_rid, validated_reconciled, validated_unresolved, gh_step))

reconciled = set()
unresolved_ids = []
missing_id_unresolved = False

for _cand, _data, rid, rec_ids, _unres_ids, st in parsed_records:
    for r in rec_ids:
        reconciled.add(r)
    if st == "deleted" and rid is not None:
        reconciled.add(rid)

for _cand, _data, rid, _rec_ids, record_carried_ids, st in parsed_records:
    for uid in record_carried_ids:
        if uid != live_rid and uid not in reconciled and uid not in unresolved_ids:
            unresolved_ids.append(uid)
    if st in ("pending", "unknown", "still-present"):
        if rid is not None:
            if rid != live_rid and rid not in reconciled and rid not in unresolved_ids:
                unresolved_ids.append(rid)
        elif not record_carried_ids:
            # B13-17: Propagate an unidentified unresolved record independently of any aggregate IDs!
            missing_id_unresolved = True

for uid in unresolved_ids:
    print(f"ID:{uid}")
for rid in sorted(reconciled):
    print(f"RECONCILED:{rid}")
if missing_id_unresolved:
    print("MISSING_ID")
PY_PRIOR_UNRES
)
PRIOR_RECONCILED_CSV=""
PRIOR_UNRESOLVED_CSV=""
while IFS= read -r line; do
    case "$line" in
        ID:*)
            _unres_id="${line#ID:}"
            PRIOR_UNRESOLVED_RELEASE_IDS+=("$_unres_id")
            PRIOR_UNRESOLVED_CSV="${PRIOR_UNRESOLVED_CSV:+${PRIOR_UNRESOLVED_CSV},}${_unres_id}"
            ;;
        RECONCILED:*)
            _rec_id="${line#RECONCILED:}"
            PRIOR_RECONCILED_CSV="${PRIOR_RECONCILED_CSV:+${PRIOR_RECONCILED_CSV},}${_rec_id}"
            ;;
        MISSING_ID) PRIOR_UNRESOLVED_MISSING_ID=true ;;
    esac
done <<< "$PRIOR_SCAN_OUT"
export FLUX_ALL_RECONCILED_RELEASE_IDS="$PRIOR_RECONCILED_CSV"
export FLUX_ALL_UNRESOLVED_RELEASE_IDS="$PRIOR_UNRESOLVED_CSV"

if [ "$PRIOR_UNRESOLVED_MISSING_ID" = true ]; then
    echo "❌ Prior delete recovery journal has an unresolved GitHub release state without a positive release_id; refusing automatic tag deletion (manual recovery required). Inspect $DELETE_RECOVERY_FILE" >&2
    exit 1
fi

GH_STEP_STATUS=$([ "$HAS_GH_RELEASE" = true ] && echo "pending" || { [ "${#PRIOR_UNRESOLVED_RELEASE_IDS[@]}" -gt 0 ] && echo "unknown" || echo "skipped"; })
REMOTE_TAG_STEP_STATUS=$([ "$HAS_REMOTE_TAG" = true ] && echo "pending" || echo "skipped")
LOCAL_TAG_STEP_STATUS=$([ "$HAS_LOCAL_TAG" = true ] && echo "pending" || echo "skipped")
update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "initial-plan"

if [ "$HAS_GH_RELEASE" = true ]; then
    echo "🗑️  Deleting verified GitHub Release id=$RELEASE_ID (draft=$RELEASE_DRAFT) on $TARGET_REPO..."
    DELETE_RC=0
    DELETE_ERR_FILE=$(mktemp)
    gh api -X DELETE "repos/$TARGET_REPO/releases/$RELEASE_ID" 2>"$DELETE_ERR_FILE" || DELETE_RC=$?
    DELETE_ERR=$(cat "$DELETE_ERR_FILE")
    rm -f "$DELETE_ERR_FILE"
    if [ "$DELETE_RC" -ne 0 ]; then
        GH_STEP_STATUS="unknown"
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "delete-transport-or-api-error"
        echo "❌ GitHub DELETE call for release id=$RELEASE_ID failed (rc=$DELETE_RC); recorded unknown state and stopping before touching tags. Inspect $DELETE_RECOVERY_FILE" >&2
        [ -n "$DELETE_ERR" ] && printf '%s\n' "$DELETE_ERR" >&2
        exit 1
    fi
    # Confirm deletion by definite HTTP 404 status code extracted from the readback response so
    # 5xx/proxy bodies mentioning "Not Found" (e.g. `HTTP 502`) are NEVER mistaken for 404 (B7-09, B8-05, B9-03).
    verify_release_id_deleted_readback "$RELEASE_ID"
    if [ "$READBACK_VERDICT" = "still-present" ]; then
        GH_STEP_STATUS="still-present"
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "$READBACK_DETAIL"
        echo "❌ GitHub Release id=$RELEASE_ID still present after DELETE; inspect $DELETE_RECOVERY_FILE" >&2
        exit 1
    elif [ "$READBACK_VERDICT" != "deleted" ]; then
        GH_STEP_STATUS="unknown"
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "$READBACK_DETAIL"
        echo "❌ Post-DELETE readback for release id=$RELEASE_ID returned an inconclusive error ($READBACK_DETAIL); stopping before deleting tags. Inspect $DELETE_RECOVERY_FILE" >&2
        exit 1
    fi
    if [ "${#PRIOR_UNRESOLVED_RELEASE_IDS[@]}" -gt 0 ]; then
        GH_STEP_STATUS="unknown"
    else
        GH_STEP_STATUS="deleted"
    fi
    FLUX_RECONCILED_RELEASE_ID="$RELEASE_ID" update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "$READBACK_DETAIL"
    echo "   ✅ GitHub Release id=$RELEASE_ID deleted."
fi

# B13-02 & B13-16: Always reconcile ALL prior unresolved release IDs (even after deleting a
# replacement live release B!), committing steps.github_release="deleted" atomically with the
# last confirmed ID so a crash right after readback never strands automatic recovery.
if [ "${#PRIOR_UNRESOLVED_RELEASE_IDS[@]}" -gt 0 ]; then
    REMAINING_COUNT="${#PRIOR_UNRESOLVED_RELEASE_IDS[@]}"
    for PRIOR_UNRESOLVED_RELEASE_ID in "${PRIOR_UNRESOLVED_RELEASE_IDS[@]}"; do
        echo "🔍 Reconciling unresolved prior GitHub Release id=$PRIOR_UNRESOLVED_RELEASE_ID from recovery journal..."
        verify_release_id_deleted_readback "$PRIOR_UNRESOLVED_RELEASE_ID"
        if [ "$READBACK_VERDICT" = "still-present" ]; then
            GH_STEP_STATUS="still-present"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "reconcile-still-present"
            echo "❌ Prior GitHub Release id=$PRIOR_UNRESOLVED_RELEASE_ID is still present; refusing tag deletion. Inspect $DELETE_RECOVERY_FILE" >&2
            exit 1
        elif [ "$READBACK_VERDICT" != "deleted" ]; then
            GH_STEP_STATUS="unknown"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "reconcile-$READBACK_DETAIL"
            echo "❌ Could not confirm deletion of prior GitHub Release id=$PRIOR_UNRESOLVED_RELEASE_ID ($READBACK_DETAIL); refusing tag deletion. Inspect $DELETE_RECOVERY_FILE" >&2
            exit 1
        fi
        REMAINING_COUNT=$((REMAINING_COUNT - 1))
        if [ "$REMAINING_COUNT" -eq 0 ]; then
            GH_STEP_STATUS="deleted"
        else
            GH_STEP_STATUS="unknown"
        fi
        PRIOR_RECONCILED_CSV="${PRIOR_RECONCILED_CSV:+${PRIOR_RECONCILED_CSV},}${PRIOR_UNRESOLVED_RELEASE_ID}"
        export FLUX_ALL_RECONCILED_RELEASE_IDS="$PRIOR_RECONCILED_CSV"
        FLUX_RECONCILED_RELEASE_ID="$PRIOR_UNRESOLVED_RELEASE_ID" update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "reconcile-confirmed-404"
        echo "   ✅ Prior GitHub Release id=$PRIOR_UNRESOLVED_RELEASE_ID confirmed deleted (HTTP 404)."
    done
elif [ "$HAS_GH_RELEASE" = false ]; then
    echo "   ⚠️  GitHub Release not found (skipping)."
fi

if [ "$HAS_REMOTE_TAG" = true ] || [ "$HAS_LOCAL_TAG" = true ]; then
    # B13-02: Require empty unresolved_release_ids in recovery journal before either tag deletion!
    python3 - "$DELETE_RECOVERY_FILE" <<'PY_VERIFY_EMPTY_UNRES'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
if p.is_file():
    data = json.loads(p.read_text(encoding="utf-8"))
    rem = data.get("unresolved_release_ids") or []
    if rem:
        sys.exit(f"❌ Refusing tag deletion while unresolved GitHub release IDs remain: {rem!r}")
PY_VERIFY_EMPTY_UNRES
    # B11-19 & B13-03: Re-verify NO GitHub release exists for $TAG immediately before deleting any
    # tag using strict absence classification + repo-access check so mixed 502/not-found errors never
    # authorize tag deletion!
    TAG_PRE_VIEW_ERR=$(mktemp)
    TAG_PRE_VIEW_RC=0
    TAG_PRE_VIEW_OUT=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName 2>"$TAG_PRE_VIEW_ERR") || TAG_PRE_VIEW_RC=$?
    TAG_PRE_VIEW_ERR_TEXT=$(cat "$TAG_PRE_VIEW_ERR")
    rm -f "$TAG_PRE_VIEW_ERR"
    if [ "$TAG_PRE_VIEW_RC" -eq 0 ]; then
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "aborted-new-release-reuses-tag"
        echo "❌ A GitHub release for $TAG now exists ($TAG_PRE_VIEW_OUT); aborting tag deletion to avoid orphaning it. Inspect $DELETE_RECOVERY_FILE" >&2
        exit 1
    elif ! is_definitive_gh_release_not_found "$TAG_PRE_VIEW_ERR_TEXT"; then
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "aborted-inconclusive-pre-tag-release-check"
        echo "❌ Could not confirm release absence for $TAG before tag deletion: $TAG_PRE_VIEW_ERR_TEXT" >&2
        exit 1
    fi
fi

if [ "$HAS_REMOTE_TAG" = true ]; then
    echo "🗑️  Deleting Remote Tag refs/tags/$TAG (expected oid=$REMOTE_TAG_OID)..."
    PUSH_RC=0
    git push --force-with-lease="refs/tags/$TAG:$REMOTE_TAG_OID" origin ":refs/tags/$TAG" || PUSH_RC=$?
    if [ "$PUSH_RC" -ne 0 ]; then
        # B22-35: A nonzero push does NOT prove the server ignored the delete (e.g. dropped reply
        # after deletion, or moved replacement tag!). Record transport uncertainty FIRST, then
        # reconcile via git ls-remote against the exact expected REMOTE_TAG_OID!
        REMOTE_TAG_STEP_STATUS="unknown"
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-push-uncertain"
        POST_REMOTE_OUT=""
        POST_REMOTE_RC=0
        POST_REMOTE_OUT=$(git ls-remote --tags origin "refs/tags/$TAG" 2>"$GH_ERR_FILE") || POST_REMOTE_RC=$?
        if [ "$POST_REMOTE_RC" -ne 0 ]; then
            update_delete_recovery "$GH_STEP_STATUS" "unknown" "$LOCAL_TAG_STEP_STATUS" "remote-tag-reconcile-failed"
            echo "❌ Remote tag push failed (rc=$PUSH_RC) and git ls-remote reconciliation failed (rc=$POST_REMOTE_RC); recorded unknown state. Inspect $DELETE_RECOVERY_FILE" >&2
            cat "$GH_ERR_FILE" >&2
            exit 1
        fi
        POST_REMOTE_OID=$(printf '%s\n' "$POST_REMOTE_OUT" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
        if [ -z "$POST_REMOTE_OID" ]; then
            REMOTE_TAG_STEP_STATUS="deleted"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-confirmed-absent-after-push-error"
            echo "   ✅ Remote tag confirmed absent after transport error (deleted on origin)."
        elif [ "$POST_REMOTE_OID" = "$REMOTE_TAG_OID" ]; then
            REMOTE_TAG_STEP_STATUS="still-present"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-still-present-after-push-error"
            echo "❌ Failed to delete remote tag refs/tags/$TAG (still at $POST_REMOTE_OID); inspect recovery log: $DELETE_RECOVERY_FILE" >&2
            exit 1
        else
            REMOTE_TAG_STEP_STATUS="moved"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-moved-to-${POST_REMOTE_OID}"
            echo "❌ Remote tag refs/tags/$TAG moved from $REMOTE_TAG_OID to replacement $POST_REMOTE_OID; refusing to delete replacement. Inspect $DELETE_RECOVERY_FILE" >&2
            exit 1
        fi
    else
        # B11-19: Confirm remote tag is actually absent on origin before recording deleted or deleting local tag.
        POST_REMOTE_OUT=$(git ls-remote --tags origin "refs/tags/$TAG" 2>"$GH_ERR_FILE") || {
            REMOTE_TAG_STEP_STATUS="unknown"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-postcheck-failed"
            echo "❌ Failed to confirm remote tag deletion via git ls-remote; stopping before deleting local tag." >&2
            cat "$GH_ERR_FILE" >&2
            exit 1
        }
        POST_REMOTE_OID=$(printf '%s\n' "$POST_REMOTE_OUT" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
        if [ -n "$POST_REMOTE_OID" ]; then
            if [ "$POST_REMOTE_OID" = "$REMOTE_TAG_OID" ]; then
                REMOTE_TAG_STEP_STATUS="still-present"
                update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-still-advertised"
            else
                REMOTE_TAG_STEP_STATUS="moved"
                update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-moved-to-${POST_REMOTE_OID}"
            fi
            echo "❌ Remote tag refs/tags/$TAG is still advertised ($POST_REMOTE_OID) after push delete; stopping before deleting local tag. Inspect $DELETE_RECOVERY_FILE" >&2
            exit 1
        fi
        REMOTE_TAG_STEP_STATUS="deleted"
        update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-confirmed-absent"
        echo "   ✅ Remote tag deleted."
    fi
else
    # B22-35 & B23-21: If a prior attempt left remote_tag in ANY unresolved state (`unknown`,
    # `still-present`, `moved`, `pending`), re-observe origin and transition cleanly to `deleted`!
    PRIOR_RT_STATUS=$(python3 - "$DELETE_RECOVERY_FILE" <<'PY_PRIOR_RT' 2>/dev/null || true
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
if p.is_file():
    d = json.loads(p.read_text(encoding="utf-8"))
    print((d.get("steps") or {}).get("remote_tag") or "")
PY_PRIOR_RT
    )
    case "$PRIOR_RT_STATUS" in
        unknown|still-present|moved|pending)
            REMOTE_TAG_STEP_STATUS="deleted"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "remote-tag-reconciled-absent"
            echo "   ✅ Prior unresolved remote tag ($PRIOR_RT_STATUS) confirmed absent on origin."
            ;;
        *)
            echo "   ⚠️  Remote tag not found (skipping)."
            ;;
    esac
fi

confirm_local_tag_state() {
    # Sets LOCAL_PROBE_STATE to: absent | present | symbolic | error, and LOCAL_PROBE_OID when present.
    # B31-02: Explicitly detect symbolic refs (including dangling symbolic tags!) before reporting absent.
    LOCAL_PROBE_STATE="error"
    LOCAL_PROBE_OID=""
    local err_f rc=0 out="" sym_target=""
    if sym_target=$(git symbolic-ref --quiet "refs/tags/$TAG" 2>/dev/null); then
        LOCAL_PROBE_STATE="symbolic"
        LOCAL_PROBE_OID="$sym_target"
        return 0
    fi
    err_f=$(mktemp)
    out=$(git show-ref --verify "refs/tags/$TAG" 2>"$err_f") || rc=$?
    if [ "$rc" -eq 0 ]; then
        LOCAL_PROBE_OID=$(printf '%s\n' "$out" | awk '{print $1}' | head -n 1)
        if [[ "$LOCAL_PROBE_OID" =~ ^[0-9a-f]{40}$ ]]; then
            LOCAL_PROBE_STATE="present"
        fi
    elif [ "$rc" -eq 1 ]; then
        if git rev-parse --git-dir >/dev/null 2>&1; then
            LOCAL_PROBE_STATE="absent"
        fi
    elif [ "$rc" -eq 128 ]; then
        if git rev-parse --git-dir >/dev/null 2>&1 && grep -qi 'not a valid ref' "$err_f"; then
            LOCAL_PROBE_STATE="absent"
        fi
    fi
    rm -f "$err_f"
}

if [ "$HAS_LOCAL_TAG" = true ]; then
    echo "🗑️  Deleting Local Tag refs/tags/$TAG (expected oid=$LOCAL_TAG_OID)..."
    LOCAL_DEL_RC=0
    # B31-02: Always use --no-deref so a last-instant symbolic tag replacement can NEVER delete its target branch!
    git update-ref --no-deref -d "refs/tags/$TAG" "$LOCAL_TAG_OID" || LOCAL_DEL_RC=$?
    confirm_local_tag_state
    if [ "$LOCAL_DEL_RC" -ne 0 ] || [ "$LOCAL_PROBE_STATE" != "absent" ]; then
        if [ "$LOCAL_PROBE_STATE" = "error" ]; then
            LOCAL_TAG_STEP_STATUS="unknown"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-postcheck-git-error"
        elif [ "$LOCAL_PROBE_STATE" = "symbolic" ]; then
            LOCAL_TAG_STEP_STATUS="moved"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-became-symbolic"
        elif [ "$LOCAL_PROBE_STATE" = "absent" ]; then
            LOCAL_TAG_STEP_STATUS="unknown"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-update-ref-error-now-absent"
        elif [ "$LOCAL_PROBE_OID" = "$LOCAL_TAG_OID" ]; then
            LOCAL_TAG_STEP_STATUS="still-present"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-still-present"
        else
            LOCAL_TAG_STEP_STATUS="moved"
            update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-moved-to-${LOCAL_PROBE_OID}"
        fi
        echo "❌ Local tag refs/tags/$TAG deletion failed (rc=$LOCAL_DEL_RC, state=$LOCAL_PROBE_STATE, current oid=${LOCAL_PROBE_OID:-absent}); inspect $DELETE_RECOVERY_FILE" >&2
        exit 1
    fi
    LOCAL_TAG_STEP_STATUS="deleted"
    update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-confirmed-absent"
    echo "   ✅ Local tag deleted (pointed to $LOCAL_TAG_COMMIT)."
else
    # B23-21: Explicitly reconcile prior unresolved local_tag status (`unknown`, `still-present`,
    # `moved`, `pending`) when confirmed absent via clean Git query before reporting success!
    PRIOR_LT_STATUS=$(python3 - "$DELETE_RECOVERY_FILE" <<'PY_PRIOR_LT' 2>/dev/null || true
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
if p.is_file():
    d = json.loads(p.read_text(encoding="utf-8"))
    print((d.get("steps") or {}).get("local_tag") or "")
PY_PRIOR_LT
    )
    case "$PRIOR_LT_STATUS" in
        unknown|still-present|moved|pending)
            confirm_local_tag_state
            if [ "$LOCAL_PROBE_STATE" = "absent" ]; then
                LOCAL_TAG_STEP_STATUS="deleted"
                update_delete_recovery "$GH_STEP_STATUS" "$REMOTE_TAG_STEP_STATUS" "$LOCAL_TAG_STEP_STATUS" "local-tag-reconciled-absent"
                echo "   ✅ Prior unresolved local tag ($PRIOR_LT_STATUS) confirmed absent."
            else
                echo "❌ Could not confirm absence of prior unresolved local tag refs/tags/$TAG (state=$LOCAL_PROBE_STATE); inspect $DELETE_RECOVERY_FILE" >&2
                exit 1
            fi
            ;;
        *)
            echo "   ⚠️  Local tag not found (skipping)."
            ;;
    esac
fi

# B23-21 & B28-15: Verify ALL mandatory persisted steps in $DELETE_RECOVERY_FILE are present
# and terminally resolved (deleted|skipped) BEFORE announcing completion!
python3 - "$DELETE_RECOVERY_FILE" <<'PY_VERIFY_COMPLETE'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
steps = data.get("steps")
if not isinstance(steps, dict):
    sys.exit(f"❌ Refusing to report deletion complete with missing/malformed steps map ({p})")
required_keys = ("github_release", "remote_tag", "local_tag")
missing_keys = [k for k in required_keys if k not in steps]
if missing_keys:
    sys.exit(f"❌ Refusing to report deletion complete with missing mandatory step key(s): {missing_keys!r} ({p})")
unresolved = {k: v for k, v in steps.items() if v not in ("deleted", "skipped")}
if unresolved:
    sys.exit(f"❌ Refusing to report deletion complete while persisted steps remain unresolved: {unresolved!r} ({p})")
if data.get("unresolved_release_ids"):
    sys.exit(f"❌ Refusing to report deletion complete while unresolved_release_ids remain: {data['unresolved_release_ids']!r} ({p})")
PY_VERIFY_COMPLETE

echo ""
echo "✅ Release $TAG deletion steps completed on $TARGET_REPO (audit log: $DELETE_RECOVERY_FILE)."
echo ""
echo "ℹ️  Local Git history was NOT modified (no destructive git reset --hard)."
if [ -n "$LOCAL_TAG_COMMIT" ]; then
    echo "   To undo the release commit safely on master without rewriting shared history:"
    echo "     git revert $LOCAL_TAG_COMMIT"
fi
