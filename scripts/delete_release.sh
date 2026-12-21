#!/bin/bash
set -euo pipefail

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

if [ -f "appcast.xml" ] && grep -Fq "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" appcast.xml; then
    echo "⚠️  WARNING: appcast.xml currently references $VERSION. Remember to update Sparkle/Homebrew/MacPorts metadata consistently." >&2
fi

# Probe remote GitHub release and remote tag BEFORE deleting anything; stop on query/auth/network errors.
GH_ERR_FILE=$(mktemp)
trap 'rm -f "$GH_ERR_FILE"' EXIT
HAS_GH_RELEASE=false
GH_RC=0
gh release view "$TAG" --json tagName >/dev/null 2>"$GH_ERR_FILE" || GH_RC=$?
if [ "$GH_RC" -eq 0 ]; then
    HAS_GH_RELEASE=true
elif ! grep -qiE 'release not found|HTTP 404' "$GH_ERR_FILE"; then
    echo "❌ Error: Could not query GitHub release $TAG (stopping to avoid split state):" >&2
    cat "$GH_ERR_FILE" >&2
    exit 1
fi

HAS_REMOTE_TAG=false
LS_REMOTE_OUT=""
LS_RC=0
LS_REMOTE_OUT=$(git ls-remote --tags origin "refs/tags/$TAG" 2>"$GH_ERR_FILE") || LS_RC=$?
if [ "$LS_RC" -ne 0 ]; then
    echo "❌ Error: Could not query remote tag refs/tags/$TAG:" >&2
    cat "$GH_ERR_FILE" >&2
    exit 1
fi
if printf '%s\n' "$LS_REMOTE_OUT" | awk -v ref="refs/tags/$TAG" '$2 == ref {found=1} END {exit !found}'; then
    HAS_REMOTE_TAG=true
fi

HAS_LOCAL_TAG=false
if git rev-parse --verify "refs/tags/$TAG" >/dev/null 2>&1; then
    HAS_LOCAL_TAG=true
fi

echo "⚠️  DANGER: You are about to DELETE release $TAG"
echo "   Found:"
echo "   - GitHub Release: $HAS_GH_RELEASE"
echo "   - Remote tag refs/tags/$TAG: $HAS_REMOTE_TAG"
echo "   - Local tag refs/tags/$TAG: $HAS_LOCAL_TAG"
echo ""
confirm="n"
if ! read -p "❓ Are you sure you want to continue? (y/N) " confirm; then
    confirm="n"
fi
if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "Aborted."
    exit 0
fi

if [ "$HAS_GH_RELEASE" = true ]; then
    echo "🗑️  Deleting GitHub Release..."
    gh release delete "$TAG" --yes
    echo "   ✅ GitHub Release deleted."
else
    echo "   ⚠️  GitHub Release not found (skipping)."
fi

if [ "$HAS_REMOTE_TAG" = true ]; then
    echo "🗑️  Deleting Remote Tag..."
    git push origin ":refs/tags/$TAG"
    echo "   ✅ Remote tag deleted."
else
    echo "   ⚠️  Remote tag not found (skipping)."
fi

if [ "$HAS_LOCAL_TAG" = true ]; then
    echo "🗑️  Deleting Local Tag..."
    TAG_COMMIT=$(git rev-parse "refs/tags/$TAG^{commit}")
    git tag -d "$TAG"
    echo "   ✅ Local tag deleted (pointed to $TAG_COMMIT)."
else
    TAG_COMMIT=""
    echo "   ⚠️  Local tag not found (skipping)."
fi

echo ""
echo "✅ Release $TAG deletion steps completed."
echo ""
echo "ℹ️  Local Git history was NOT modified (no destructive git reset --hard)."
if [ -n "$TAG_COMMIT" ]; then
    echo "   To undo the release commit safely on master without rewriting shared history:"
    echo "     git revert $TAG_COMMIT"
fi
