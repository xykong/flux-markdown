#!/bin/bash
# Resume publication of the exact artifacts recorded by release-manifest.py.
set -euo pipefail

NEW_FULL_VERSION=$(tr -d '[:space:]' < .version)
TAG="v$NEW_FULL_VERSION"
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
MACPORTS_TARBALL="build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz"
RELEASE_NOTES_FILE="release_notes_tmp.md"
STATE_FILE="build/artifacts/publication-status.txt"
STAGE=preflight
VERIFY_DIR=""

record() { printf '%s\n' "$1" > "$STATE_FILE"; }
cleanup() {
    if [ -n "$VERIFY_DIR" ] && [ -d "$VERIFY_DIR" ]; then
        rm -rf "$VERIFY_DIR"
    fi
}
failed() {
    code=$?
    cleanup
    record "incomplete: $STAGE"
    echo "Publication incomplete at $STAGE. Fix the error and rerun scripts/publish-release.sh; existing assets will be verified." >&2
    exit "$code"
}
trap failed ERR
trap cleanup EXIT

# Verify branch and staged cleanliness before any remote mutation.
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

python3 scripts/release-manifest.py verify
./scripts/verify-release-entitlements.sh --expected-version "$NEW_FULL_VERSION" "$DMG_PATH"
# Fail before making a release public if the signing tool/key is unavailable or appcast conflicts.
./scripts/generate-appcast.sh "$DMG_PATH"

STAGE=github
ASSETS=("$DMG_PATH" "$MACPORTS_TARBALL")
EXPECTED_COMMIT=$(git rev-parse "$TAG^{commit}")

# Verify remote tag exists and resolves to the exact prepared commit.
REMOTE_TAG_INFO=$(git ls-remote origin "refs/tags/$TAG^{}" "refs/tags/$TAG")
REMOTE_TAG_COMMIT=$(printf '%s\n' "$REMOTE_TAG_INFO" | awk '$2 == "refs/tags/'"$TAG"'^{}" {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null || printf '%s\n' "$REMOTE_TAG_INFO" | awk '$2 == "refs/tags/'"$TAG"'" {print $1}')
if [ -n "$REMOTE_TAG_COMMIT" ] && [ "$REMOTE_TAG_COMMIT" != "$EXPECTED_COMMIT" ]; then
    echo "❌ Remote tag $TAG ($REMOTE_TAG_COMMIT) does not match local prepared commit ($EXPECTED_COMMIT)" >&2
    exit 1
fi

GH_VIEW_ERR=$(mktemp)
GH_VIEW_RC=0
GH_RELEASE_JSON=$(gh release view "$TAG" --json isDraft,isPrerelease,body,assets 2>"$GH_VIEW_ERR") || GH_VIEW_RC=$?
GH_ERR_TEXT=$(cat "$GH_VIEW_ERR")
rm -f "$GH_VIEW_ERR"

if [ "$GH_VIEW_RC" -eq 0 ]; then
    VERIFY_DIR=$(mktemp -d)
    # Inspect draft/published state, body consistency, unexpected extra assets, and missing assets.
    RELEASE_ACTIONS=$(python3 - "$GH_RELEASE_JSON" "$RELEASE_NOTES_FILE" "${ASSETS[@]}" <<'PY'
import json, os, sys

data = json.loads(sys.argv[1])
notes_path = sys.argv[2]
expected_assets = [os.path.basename(p) for p in sys.argv[3:]]
expected_set = set(expected_assets)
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
    expected_body = open(notes_path, "r", encoding="utf-8").read().strip()
    remote_body = (data.get("body") or "").strip()
    need_notes = "no"
    if not remote_body:
        need_notes = "yes"
    elif remote_body != expected_body:
        sys.exit("❌ Existing draft body differs from release_notes_tmp.md; resolve conflict manually")
    missing = [name for name in expected_assets if name not in remote_set]
    present = [name for name in expected_assets if name in remote_set]
    print("MODE=draft")
    print("NEED_NOTES=" + need_notes)
    print("MISSING=" + ",".join(missing))
    print("PRESENT=" + ",".join(present))
else:
    missing = [name for name in expected_assets if name not in remote_set]
    if missing:
        sys.exit(f"❌ Published release {','.join(missing)} asset(s) missing; refusing silent mutation of published release")
    print("MODE=published")
    print("NEED_NOTES=no")
    print("MISSING=")
    print("PRESENT=" + ",".join(expected_assets))
PY
    )
    eval "$RELEASE_ACTIONS"

    if [ "$MODE" = "draft" ] && [ "$NEED_NOTES" = "yes" ]; then
        gh release edit "$TAG" --notes-file "$RELEASE_NOTES_FILE"
    fi
    if [ "$MODE" = "draft" ] && [ -n "$MISSING" ]; then
        IFS=',' read -r -a MISSING_ARR <<< "$MISSING"
        for name in "${MISSING_ARR[@]}"; do
            for asset in "${ASSETS[@]}"; do
                if [ "$(basename "$asset")" = "$name" ]; then
                    gh release upload "$TAG" "$asset"
                fi
            done
        done
    fi
    for asset in "${ASSETS[@]}"; do
        name=$(basename "$asset")
        gh release download "$TAG" --pattern "$name" --dir "$VERIFY_DIR" --clobber
        cmp "$asset" "$VERIFY_DIR/$name"
    done
    if [ "$MODE" = "draft" ]; then
        gh release edit "$TAG" --draft=false
    fi
elif printf '%s' "$GH_ERR_TEXT" | grep -qiE 'release not found|HTTP 404'; then
    gh release create "$TAG" "${ASSETS[@]}" --verify-tag \
        --title "$TAG" --notes-file "$RELEASE_NOTES_FILE" --draft --prerelease=false
    gh release edit "$TAG" --draft=false
else
    echo "❌ Failed to query GitHub release $TAG: $GH_ERR_TEXT" >&2
    exit 1
fi
record 'github complete; sparkle and homebrew pending'

STAGE=sparkle
# Commit only appcast.xml whether modified in worktree or already staged.
if ! git diff --quiet -- appcast.xml || ! git diff --cached --quiet -- appcast.xml; then
    git add appcast.xml
    git commit --only appcast.xml -m "chore(sparkle): update appcast.xml for $TAG"
fi
# Re-verify no non-release commits sit on master before pushing.
python3 scripts/release-manifest.py verify
git push origin HEAD:master
record 'github and sparkle complete; homebrew pending'

STAGE=homebrew
./scripts/update-homebrew-cask.sh "$NEW_FULL_VERSION"
record 'github and sparkle complete; homebrew updater completed'
printf 'GitHub and Sparkle published: %s\nHomebrew updater completed; consult its channel-specific result.\n' "$TAG"
# Retain the notes: the manifest binds their bytes and retries need them.
