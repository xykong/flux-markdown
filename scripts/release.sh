#!/bin/bash
set -euo pipefail

VERSION_FILE=".version"
CHANGELOG_FILE="CHANGELOG.md"
APPCAST_FILE="appcast.xml"
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
MANIFEST_FILE="build/artifacts/release-manifest.json"

if ! command -v gh &> /dev/null; then
    echo "❌ Error: 'gh' (GitHub CLI) is not installed." >&2
    exit 1
fi

if [ -n "${LOCAL_DEPLOYMENT_TARGET:-}" ]; then
    echo "❌ Error: LOCAL_DEPLOYMENT_TARGET must not be set during release preparation." >&2
    echo "   Use RELEASE_REMOTE_BUILD=1 (recommended) or Xcode 16.4 targeting macOS 11.0." >&2
    exit 1
fi

RESUME=false
if [ "${1:-}" = "--resume" ]; then RESUME=true; fi
BUMP_TYPE=${1:-minor}
if $RESUME; then BUMP_TYPE=patch; fi

if [ "$(git branch --show-current)" != "master" ]; then
    echo "Release requires master" >&2
    exit 1
fi
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "Commit tracked changes before release preparation" >&2
    exit 1
fi
if [ "$(git rev-parse --is-shallow-repository 2>/dev/null || echo false)" = "true" ]; then
    echo "❌ Error: Shallow clone detected. Fetch full git history before preparing a release so Sparkle build numbers remain monotonic." >&2
    exit 1
fi

if [[ "$BUMP_TYPE" == "minus" ]]; then
    BUMP_TYPE="minor"
fi

if [[ "$BUMP_TYPE" != "major" && "$BUMP_TYPE" != "minor" && "$BUMP_TYPE" != "patch" ]]; then
    echo "❌ Error: Invalid bump type '$BUMP_TYPE'. Use major, minor, or patch." >&2
    exit 1
fi

if [ ! -f "$VERSION_FILE" ]; then
    echo "1.0.0" > "$VERSION_FILE"
fi

CURRENT_FULL_VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
if ! [[ "$CURRENT_FULL_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    echo "❌ Error: Invalid version format in $VERSION_FILE: '$CURRENT_FULL_VERSION' (expected X.Y.Z)" >&2
    exit 1
fi
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
prev_build="${BASH_REMATCH[3]}"

# Get current git commit count for build number alignment
COMMIT_COUNT=$(git rev-list --count HEAD)
if ! [[ "$COMMIT_COUNT" =~ ^[0-9]+$ ]]; then
    echo "❌ Error: Invalid git commit count: '$COMMIT_COUNT'" >&2
    exit 1
fi

if [[ "$BUMP_TYPE" == "major" ]]; then
    major=$((major + 1))
    minor=0
    build=$COMMIT_COUNT
    echo "🚀 Bumping Major Version: $CURRENT_FULL_VERSION -> $major.$minor.$build (aligned with commit #$COMMIT_COUNT)"
elif [[ "$BUMP_TYPE" == "minor" ]]; then
    minor=$((minor + 1))
    build=$COMMIT_COUNT
    echo "🚀 Bumping Minor Version: $CURRENT_FULL_VERSION -> $major.$minor.$build (aligned with commit #$COMMIT_COUNT)"
elif [[ "$BUMP_TYPE" == "patch" ]]; then
    build=$COMMIT_COUNT
    echo "🚀 Patch Version: $CURRENT_FULL_VERSION -> $major.$minor.$build (aligned with commit #$COMMIT_COUNT)"
fi

NEW_FULL_VERSION="$major.$minor.$build"

check_remote_release_not_published() {
    local tag="$1"
    local gh_out gh_err err_file rc=0
    err_file=$(mktemp)
    gh_out=$(gh release view "$tag" --json isDraft,assets 2>"$err_file") || rc=$?
    gh_err=$(cat "$err_file")
    rm -f "$err_file"
    if [ "$rc" -eq 0 ]; then
        python3 - "$tag" "$gh_out" <<'PY'
import json, sys
tag, raw = sys.argv[1], sys.argv[2]
data = json.loads(raw)
if not data.get("isDraft", False):
    sys.exit(f"❌ Refusing to re-prepare already published release {tag}. Use scripts/publish-release.sh or metadata correction only.")
if data.get("assets"):
    sys.exit(f"❌ Refusing to re-prepare {tag}: draft release already has uploaded assets. Use scripts/publish-release.sh to verify/resume.")
PY
    elif printf '%s' "$gh_err" | grep -qiE 'release not found|HTTP 404'; then
        return 0
    else
        echo "❌ Error: Failed to verify GitHub release state for $tag: $gh_err" >&2
        exit 1
    fi
}

if $RESUME; then
    NEW_FULL_VERSION="$CURRENT_FULL_VERSION"
    git rev-parse "v$NEW_FULL_VERSION^{commit}" >/dev/null
    [ "$(git show "v$NEW_FULL_VERSION:.version")" = "$NEW_FULL_VERSION" ] || exit 1
    git merge-base --is-ancestor "v$NEW_FULL_VERSION" HEAD
    if ! git diff --quiet "v$NEW_FULL_VERSION" -- Sources web-renderer project.yml Makefile scripts; then
        echo "Build inputs differ from the prepared tag; resume from an isolated checkout of that tag." >&2
        exit 1
    fi
    [ -f release_notes_tmp.md ] || { echo "Missing prepared release notes; recover them before resuming" >&2; exit 1; }
    check_remote_release_not_published "v$NEW_FULL_VERSION"
    if [ -f "$MANIFEST_FILE" ]; then
        echo "❌ Existing $MANIFEST_FILE found for v$NEW_FULL_VERSION. Do not overwrite local release evidence; use scripts/publish-release.sh or archive the prior attempt explicitly." >&2
        exit 1
    fi
else
    # Ensure monotonic Sparkle build number against previous .version and existing appcast.xml.
    if [ "$build" -le "$prev_build" ]; then
        echo "❌ Error: Computed build ($build) is not greater than previous build ($prev_build)." >&2
        exit 1
    fi
    if [ -f "$APPCAST_FILE" ]; then
        python3 - "$APPCAST_FILE" "$build" <<'PY'
import sys, xml.etree.ElementTree as ET
path, new_build = sys.argv[1], int(sys.argv[2])
NS = {'s': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
root = ET.parse(path).getroot()
max_build = 0
for item in root.findall('./channel/item'):
    val = item.findtext('s:version', namespaces=NS)
    if val and val.isdigit():
        max_build = max(max_build, int(val))
if new_build <= max_build:
    sys.exit(f"❌ Error: New Sparkle build ({new_build}) must exceed highest published appcast build ({max_build}).")
PY
    fi
    if git rev-parse --verify "refs/tags/v$NEW_FULL_VERSION" >/dev/null 2>&1; then
        echo "Tag already exists. Use scripts/release.sh --resume to rebuild the prepared version." >&2
        exit 1
    fi
    check_remote_release_not_published "v$NEW_FULL_VERSION"
    echo "🎯 Target Version: $NEW_FULL_VERSION"

    echo "📝 Extracting user-facing release notes..."
    RELEASE_NOTES_FILE="release_notes_tmp.md"

    python3 - "$CHANGELOG_FILE" > "$RELEASE_NOTES_FILE" <<'PY'
import re, sys

BLACKLIST = ['架构', 'Architecture', '内部', 'Internal', '构建', 'Build', '测试', 'Test', 'CI', 'Refactor']
PLACEHOLDERS = {'_无待发布的变更_', '_No unreleased changes_', '无待发布的变更'}

def is_user_facing(line):
    match = re.search(r'\*\*(.*?)\*\*:', line)
    if match:
        scope = match.group(1)
        for b in BLACKLIST:
            if b in scope:
                return False
    return True

with open(sys.argv[1], 'r', encoding='utf-8') as f:
    content = f.read()

pattern = r'^## \[Unreleased\]\n(.*?)(?=\n## \[|\Z)'
match = re.search(pattern, content, re.DOTALL | re.MULTILINE)
if not match:
    sys.exit('❌ Error: Missing ## [Unreleased] section in CHANGELOG.md.')

raw_notes = match.group(1).strip()
filtered_lines = []
for line in raw_notes.split('\n'):
    stripped = line.strip()
    if stripped in PLACEHOLDERS:
        continue
    if stripped.startswith('-'):
        if is_user_facing(line):
            filtered_lines.append(line)
    else:
        filtered_lines.append(line)

final_notes = re.sub(r'\n{3,}', '\n\n', '\n'.join(filtered_lines)).strip()
if not final_notes or not any(l.strip().startswith('-') for l in final_notes.splitlines()):
    sys.exit('❌ Error: CHANGELOG.md [Unreleased] section has no user-facing entries. Document changes before releasing.')
print(final_notes)
PY

    echo "✅ Release notes extracted:"
    cat "$RELEASE_NOTES_FILE"
    echo "----------------------------------------"

    echo "$NEW_FULL_VERSION" > "$VERSION_FILE"

    DATE_STR=$(date "+%Y-%m-%d")
    TEMP_CHANGELOG=$(mktemp)
    sed "s/^## \[Unreleased\]$/## [Unreleased]\\
_无待发布的变更_\\
\\
## [$NEW_FULL_VERSION] - $DATE_STR/" "$CHANGELOG_FILE" > "$TEMP_CHANGELOG"
    mv "$TEMP_CHANGELOG" "$CHANGELOG_FILE"

    echo "💾 Committing changes..."
    git add "$VERSION_FILE" "$CHANGELOG_FILE"
    if git ls-files --error-unmatch .build_number >/dev/null 2>&1; then
        git rm .build_number
    fi
    if git ls-files --error-unmatch scripts/increment_version.sh >/dev/null 2>&1; then
        git rm scripts/increment_version.sh
    fi

    git commit -m "chore(release): bump version to $NEW_FULL_VERSION"
    git tag "v$NEW_FULL_VERSION"
fi

# Both first preparation and resume synchronize the existing tag before building.
git push origin master
git push origin "v$NEW_FULL_VERSION"

echo "🔨 Building project and DMG..."
if [ "${RELEASE_REMOTE_BUILD:-0}" = 1 ]; then
    RELEASE_APP_PATH=$(./scripts/build-release-remotely.sh "v$NEW_FULL_VERSION")
    export RELEASE_APP_PATH
fi
make dmg

if [ ! -f "$DMG_PATH" ]; then
    echo "❌ Error: DMG not found at $DMG_PATH" >&2
    exit 1
fi

echo "📦 Building MacPorts source tarball..."
MACPORTS_TARBALL="build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz"
if ./scripts/create_macports_tarball.sh "$NEW_FULL_VERSION"; then
    echo "✅ MacPorts tarball created: $MACPORTS_TARBALL"
    if [ -f "macports/Portfile" ]; then
        git add macports/Portfile
        if ! git diff --cached --quiet; then
            git commit -m "chore(macports): update Portfile checksums for v$NEW_FULL_VERSION"
        fi
        git push origin master
        echo "✅ macports/Portfile committed"
    fi
else
    echo "❌ MacPorts tarball creation failed; release preparation stopped" >&2
    exit 1
fi

python3 scripts/release-manifest.py write
# Default to prepare-only so final artifacts are always verified before public release.
if [ "${RELEASE_PREPARE_ONLY:-1}" != 0 ]; then
    echo "Release artifacts prepared. Validate installation, then run scripts/publish-release.sh."
    exit 0
fi
./scripts/publish-release.sh
