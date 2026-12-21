#!/bin/bash
# Resume publication of the exact artifacts recorded by release-manifest.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

mkdir -p build/artifacts
STATE_FILE="build/artifacts/publication-status.txt"
VERSIONED_STATE_FILE=""
STAGE=preflight
VERIFY_DIR=""
TMP_BASELINE=""
COMPLETED=0
NEW_FULL_VERSION="unknown"

record() {
    if [ -n "$VERSIONED_STATE_FILE" ]; then
        printf '%s\n' "$1" > "$VERSIONED_STATE_FILE"
    fi
    printf '%s\n' "$1" > "$STATE_FILE"
}

cleanup() {
    if [ -n "$VERIFY_DIR" ] && [ -d "$VERIFY_DIR" ]; then
        rm -rf "$VERIFY_DIR"
    fi
    if [ -n "$TMP_BASELINE" ] && [ -f "$TMP_BASELINE" ]; then
        rm -f "$TMP_BASELINE"
    fi
}

on_exit() {
    local code=$?
    trap - EXIT
    cleanup
    if [ "$COMPLETED" -ne 1 ]; then
        record "incomplete: $STAGE (v$NEW_FULL_VERSION, exit=$code)"
        echo "Publication incomplete at $STAGE (exit $code). Fix the error and rerun scripts/publish-release.sh; existing assets will be verified." >&2
    fi
    exit "$code"
}
trap on_exit EXIT

# Immediately invalidate any stale prior success BEFORE reading/validating .version (P3-13).
record "in-progress: $STAGE"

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
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
MACPORTS_TARBALL="build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz"
RELEASE_NOTES_FILE="release_notes_tmp.md"
VERSIONED_STATE_FILE="build/artifacts/publication-status-v${NEW_FULL_VERSION}.txt"
record "in-progress: $STAGE (v$NEW_FULL_VERSION)"

resolve_canonical_release_repo
verify_origin_matches_target_repo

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

# Verify appcast.xml baseline against the verified release tag (NOT mutable HEAD) so committed edits
# to unrelated historical items after the tag are rejected (P2-06).
TMP_BASELINE=$(mktemp)
git show "refs/tags/${TAG}:appcast.xml" > "$TMP_BASELINE"
python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" appcast.xml "$NEW_FULL_VERSION"

python3 "$SCRIPT_DIR/release-manifest.py" verify

# Freeze manifest digests and expected commit in memory before any network operation.
MANIFEST_PATH="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
if [ ! -f "$MANIFEST_PATH" ]; then
    MANIFEST_PATH="build/artifacts/release-manifest.json"
fi
MANIFEST_EXPORTS=$(python3 - "$MANIFEST_PATH" "$DMG_PATH" "$MACPORTS_TARBALL" "$RELEASE_NOTES_FILE" <<'PY'
import json, shlex, sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8'))
dmg, tar, notes = sys.argv[2:5]
sha = manifest['sha256']
print(f"FROZEN_COMMIT={shlex.quote(manifest['commit'])}")
print(f"FROZEN_DMG_SHA256={shlex.quote(sha[dmg])}")
print(f"FROZEN_TARBALL_SHA256={shlex.quote(sha[tar])}")
print(f"FROZEN_NOTES_SHA256={shlex.quote(sha[notes])}")
PY
)
eval "$MANIFEST_EXPORTS"

# Require exact local refs/tags/$TAG^{commit} (never a short ref that could match a branch).
EXPECTED_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
if [ "$EXPECTED_COMMIT" != "$FROZEN_COMMIT" ]; then
    echo "❌ Local tag refs/tags/$TAG ($EXPECTED_COMMIT) differs from frozen manifest commit ($FROZEN_COMMIT)" >&2
    exit 1
fi

verify_remote_tag_matches_commit() {
    local remote_info remote_commit
    remote_info=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")
    remote_commit=$(printf '%s\n' "$remote_info" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null \
        || printf '%s\n' "$remote_info" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}')
    if [ -z "$remote_commit" ]; then
        echo "❌ Remote tag refs/tags/$TAG does not exist on origin; refusing publication." >&2
        exit 1
    fi
    if [ "$remote_commit" != "$EXPECTED_COMMIT" ]; then
        echo "❌ Remote tag refs/tags/$TAG ($remote_commit) does not match prepared commit ($EXPECTED_COMMIT)" >&2
        exit 1
    fi
}

verify_remote_tag_matches_commit
verify_github_repo_access

./scripts/verify-release-entitlements.sh --expected-version "$NEW_FULL_VERSION" "$DMG_PATH"
# Fail before making a release public if signing key/packaged key/tag changelog or appcast conflicts occur.
APPCAST_REQUIRE_PACKAGED_KEY=1 APPCAST_REQUIRE_TAG_CHANGELOG=1 \
    ./scripts/generate-appcast.sh --from-tag --require-packaged-key "$DMG_PATH"
python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" --require-target appcast.xml "$NEW_FULL_VERSION"

STAGE=github
ASSETS=("$DMG_PATH" "$MACPORTS_TARBALL")
VERIFY_DIR=$(mktemp -d)

verify_release_by_id_and_downloads() {
    local release_id="$1"
    local expected_mode="$2" # draft | published
    local rel_json
    rel_json=$(gh api "repos/$TARGET_REPO/releases/$release_id")
    python3 - "$rel_json" "$TAG" "$expected_mode" "$RELEASE_NOTES_FILE" "$FROZEN_NOTES_SHA256" "${ASSETS[@]}" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

data = json.loads(sys.argv[1])
tag, expected_mode, notes_path, frozen_notes_sha = sys.argv[2:6]
expected_assets = [os.path.basename(p) for p in sys.argv[6:]]
expected_set = set(expected_assets)

if data.get("tag_name") != tag:
    sys.exit(f"❌ Release ID {data.get('id')} tag_name mismatch: expected {tag}, got {data.get('tag_name')!r}")
if bool(data.get("prerelease", False)):
    sys.exit("❌ Release is marked prerelease; refusing publication")
is_draft = bool(data.get("draft", False))
if expected_mode == "draft" and not is_draft:
    sys.exit("❌ Expected draft release before promotion, but release is no longer a draft")
if expected_mode == "published" and is_draft:
    sys.exit("❌ Expected published release, but release is still a draft")

notes_bytes = Path(notes_path).read_bytes()
if hashlib.sha256(notes_bytes).hexdigest() != frozen_notes_sha:
    sys.exit("❌ release_notes_tmp.md mutated after preflight")
expected_body = notes_bytes.decode("utf-8").strip()
remote_body = (data.get("body") or "").strip()
if expected_mode == "draft" and remote_body != expected_body:
    sys.exit("❌ Draft release body differs from frozen release notes before promotion")

remote_assets = [a["name"] for a in (data.get("assets") or []) if isinstance(a, dict) and a.get("name")]
if set(remote_assets) != expected_set or len(remote_assets) != len(expected_assets):
    sys.exit(f"❌ Remote release assets ({sorted(remote_assets)}) do not match exact expected set ({sorted(expected_assets)})")
PY

    # Download each remote asset and verify SHA-256 against the FROZEN manifest digest (not mutable disk bytes).
    for asset in "${ASSETS[@]}"; do
        local name expected_sha actual_sha
        name=$(basename "$asset")
        if [ "$asset" = "$DMG_PATH" ]; then
            expected_sha="$FROZEN_DMG_SHA256"
        else
            expected_sha="$FROZEN_TARBALL_SHA256"
        fi
        gh release download "$TAG" --repo "$TARGET_REPO" --pattern "$name" --dir "$VERIFY_DIR" --clobber
        actual_sha=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$VERIFY_DIR/$name")
        if [ "$actual_sha" != "$expected_sha" ]; then
            echo "❌ Downloaded remote asset $name digest ($actual_sha) does not match frozen manifest digest ($expected_sha)" >&2
            exit 1
        fi
    done
}

GH_VIEW_ERR=$(mktemp)
GH_VIEW_RC=0
GH_RELEASE_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,isPrerelease,body,assets 2>"$GH_VIEW_ERR") || GH_VIEW_RC=$?
GH_ERR_TEXT=$(cat "$GH_VIEW_ERR")
rm -f "$GH_VIEW_ERR"

if [ "$GH_VIEW_RC" -ne 0 ]; then
    if printf '%s' "$GH_ERR_TEXT" | grep -qiE 'release not found'; then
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
    expected_body = notes_bytes.decode("utf-8").strip()
    remote_body = (data.get("body") or "").strip()
    need_notes = "no"
    if not remote_body:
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

if [ "$MODE" = "draft" ] && [ "$NEED_NOTES" = "yes" ]; then
    gh release edit "$TAG" --repo "$TARGET_REPO" --notes-file "$RELEASE_NOTES_FILE"
fi
if [ "$MODE" = "draft" ] && [ -n "$MISSING" ]; then
    IFS=',' read -r -a MISSING_ARR <<< "$MISSING"
    for name in "${MISSING_ARR[@]}"; do
        for asset in "${ASSETS[@]}"; do
            if [ "$(basename "$asset")" = "$name" ]; then
                gh release upload "$TAG" "$asset" --repo "$TARGET_REPO"
            fi
        done
    done
fi

# Unified pre-promotion verification for BOTH fresh and resumed releases!
verify_release_by_id_and_downloads "$RELEASE_ID" "$MODE"

if [ "$MODE" = "draft" ]; then
    # Recheck remote tag immediately before promoting the immutable draft ID.
    verify_remote_tag_matches_commit
    gh api -X PATCH "repos/$TARGET_REPO/releases/$RELEASE_ID" -F draft=false >/dev/null
fi
record "github complete; sparkle and homebrew pending (v$NEW_FULL_VERSION)"

STAGE=sparkle
python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" --require-target appcast.xml "$NEW_FULL_VERSION"
# Commit only appcast.xml whether modified in worktree or already staged.
if ! git diff --quiet -- appcast.xml || ! git diff --cached --quiet -- appcast.xml; then
    git add -- appcast.xml
    git commit --only -m "chore(sparkle): update appcast.xml for $TAG" -- appcast.xml
fi
# Re-verify no non-release commits sit on master before pushing.
python3 "$SCRIPT_DIR/release-manifest.py" verify
git push origin HEAD:master
record "github and sparkle complete; homebrew pending (v$NEW_FULL_VERSION)"

STAGE=homebrew
./scripts/update-homebrew-cask.sh "$NEW_FULL_VERSION"
COMPLETED=1
record "github and sparkle complete; homebrew updater completed (v$NEW_FULL_VERSION)"
printf 'GitHub and Sparkle published: %s (%s)\nHomebrew updater completed; consult its channel-specific result.\n' "$TAG" "$TARGET_REPO"
# Retain the notes: the manifest binds their bytes and retries need them.
