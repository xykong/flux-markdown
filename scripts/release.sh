#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

VERSION_FILE=".version"
CHANGELOG_FILE="CHANGELOG.md"
APPCAST_FILE="appcast.xml"
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
ISOLATED_BUILD_DIR=""

cleanup() {
    if [ -n "$ISOLATED_BUILD_DIR" ] && [ -d "$ISOLATED_BUILD_DIR" ]; then
        rm -rf "$ISOLATED_BUILD_DIR"
    fi
}
trap cleanup EXIT

if ! command -v gh &> /dev/null; then
    echo "❌ Error: 'gh' (GitHub CLI) is not installed." >&2
    exit 1
fi

if [ -n "${LOCAL_DEPLOYMENT_TARGET:-}" ]; then
    echo "❌ Error: LOCAL_DEPLOYMENT_TARGET must not be set during release preparation." >&2
    echo "   Use RELEASE_REMOTE_BUILD=1 (recommended) or Xcode 16.4 targeting macOS 11.0." >&2
    exit 1
fi

if [ "$#" -gt 1 ]; then
    echo "❌ Error: Too many arguments. Usage: $0 [major|minor|patch|--resume]" >&2
    exit 2
fi

RESUME=false
if [ "${1:-}" = "--resume" ]; then
    RESUME=true
    BUMP_TYPE="patch"
else
    BUMP_TYPE="${1:-minor}"
fi

if [[ "$BUMP_TYPE" != "major" && "$BUMP_TYPE" != "minor" && "$BUMP_TYPE" != "patch" ]]; then
    echo "❌ Error: Invalid bump type '$BUMP_TYPE'. Use major, minor, or patch." >&2
    exit 2
fi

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

resolve_canonical_release_repo
verify_origin_matches_target_repo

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
    verify_github_repo_access
    err_file=$(mktemp)
    gh_out=$(gh release view "$tag" --repo "$TARGET_REPO" --json databaseId,isDraft,assets 2>"$err_file") || rc=$?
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
    elif printf '%s' "$gh_err" | grep -qiE 'release not found'; then
        return 0
    else
        echo "❌ Error: Failed to verify GitHub release state for $tag on $TARGET_REPO: $gh_err" >&2
        exit 1
    fi
}

check_remote_tag_absent() {
    local tag="$1"
    local remote_out
    remote_out=$(git ls-remote --tags origin "refs/tags/$tag" "refs/tags/$tag^{}")
    if [ -n "$remote_out" ]; then
        echo "❌ Error: Remote tag refs/tags/$tag already exists on origin. Use --resume only for a prepared local tag, or investigate the conflict before releasing." >&2
        exit 1
    fi
}

if $RESUME; then
    NEW_FULL_VERSION="$CURRENT_FULL_VERSION"
    TAG="v$NEW_FULL_VERSION"
    TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
    [ "$(git show "refs/tags/$TAG:.version" | tr -d '[:space:]')" = "$NEW_FULL_VERSION" ] || {
        echo "❌ Tag $TAG .version does not match $NEW_FULL_VERSION" >&2
        exit 1
    }
    # Validate complete post-tag commit history BEFORE any push or build.
    python3 scripts/release-manifest.py verify-history "$TAG_COMMIT"

    VERSIONED_MANIFEST="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
    PREP_FILE="build/artifacts/prep-v${NEW_FULL_VERSION}.json"
    if [ -f "$VERSIONED_MANIFEST" ]; then
        echo "❌ Existing $VERSIONED_MANIFEST found for $TAG. Do not overwrite local release evidence; use scripts/publish-release.sh or archive the prior attempt explicitly." >&2
        exit 1
    fi
    [ -f "$PREP_FILE" ] || {
        echo "❌ Missing per-version preparation metadata $PREP_FILE; recover frozen preparation evidence before resuming." >&2
        exit 1
    }
    [ -f release_notes_tmp.md ] || {
        echo "❌ Missing prepared release notes; recover them before resuming" >&2
        exit 1
    }
    python3 - "$PREP_FILE" "$NEW_FULL_VERSION" "$TAG_COMMIT" "release_notes_tmp.md" <<'PY'
import hashlib, json, sys
from pathlib import Path

prep_path, version, tag_commit, notes_path = sys.argv[1:5]
prep = json.loads(Path(prep_path).read_text(encoding='utf-8'))
if prep.get('version') != version or prep.get('commit') != tag_commit:
    sys.exit(f"❌ Preparation metadata in {prep_path} does not match v{version} ({tag_commit})")
notes_bytes = Path(notes_path).read_bytes()
if not notes_bytes.strip():
    sys.exit("❌ release_notes_tmp.md is empty; refusing resume")
actual_sha = hashlib.sha256(notes_bytes).hexdigest()
if actual_sha != prep.get('notes_sha256'):
    sys.exit(f"❌ release_notes_tmp.md digest ({actual_sha}) differs from frozen preparation digest ({prep.get('notes_sha256')})")
PY

    # If remote tag exists, ensure it points to the exact same commit before pushing.
    REMOTE_TAG_INFO=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")
    REMOTE_TAG_COMMIT=$(printf '%s\n' "$REMOTE_TAG_INFO" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null || printf '%s\n' "$REMOTE_TAG_INFO" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}')
    if [ -n "$REMOTE_TAG_COMMIT" ] && [ "$REMOTE_TAG_COMMIT" != "$TAG_COMMIT" ]; then
        echo "❌ Remote tag $TAG ($REMOTE_TAG_COMMIT) differs from local tag ($TAG_COMMIT)" >&2
        exit 1
    fi
    check_remote_release_not_published "$TAG"
else
    TAG="v$NEW_FULL_VERSION"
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
    if git rev-parse --verify "refs/tags/$TAG" >/dev/null 2>&1; then
        echo "Tag already exists. Use scripts/release.sh --resume to rebuild the prepared version." >&2
        exit 1
    fi
    check_remote_tag_absent "$TAG"
    check_remote_release_not_published "$TAG"
    echo "🎯 Target Version: $NEW_FULL_VERSION"

    echo "📝 Extracting user-facing release notes and validating CHANGELOG.md..."
    mkdir -p build/artifacts
    TMP_NOTES=$(mktemp "build/artifacts/.release-notes-v${NEW_FULL_VERSION}.XXXXXX")
    DATE_STR=$(date "+%Y-%m-%d")
    TEMP_CHANGELOG=$(mktemp "build/artifacts/.changelog-v${NEW_FULL_VERSION}.XXXXXX")

    if ! python3 - "$CHANGELOG_FILE" "$NEW_FULL_VERSION" "$DATE_STR" "$TEMP_CHANGELOG" > "$TMP_NOTES" <<'PY'
import re, sys
from pathlib import Path

changelog_path, new_version, date_str, out_changelog_path = sys.argv[1:5]
INTERNAL_CATEGORIES = {
    '架构', 'architecture', '内部', 'internal', '构建', 'build',
    '测试', 'test', 'tests', 'ci', 'refactor', 'chore', 'infra',
}
PLACEHOLDERS = {'_无待发布的变更_', '_No unreleased changes_', '无待发布的变更'}

def is_user_facing(line: str) -> bool:
    # Parse ONLY explicit leading bullet category markers with ASCII `:` or full-width `：`
    # so normal words like `ASCII` are never falsely matched by substring `CI` (P2-06).
    m = re.match(r'^-[ \t]+\*\*([^*\r\n]+?)\*\*[ \t]*[:：]', line)
    if not m:
        m = re.match(r'^-[ \t]+([^:\r\n：]{1,40})[ \t]*[:：]', line)
    if not m:
        return True
    raw_scope = m.group(1).strip()
    tokens = [tok.strip().lower() for tok in re.split(r'[/&+,、|·]+', raw_scope) if tok.strip()]
    return not any(tok in INTERNAL_CATEGORIES for tok in tokens)

content = Path(changelog_path).read_text(encoding='utf-8')

# Reject missing/duplicate ## [Unreleased] headings and pre-existing target version sections
# BEFORE modifying .version, CHANGELOG.md, committing, or tagging (B5-17, P2-05).
unreleased_matches = list(re.finditer(r'^## \[Unreleased\][ \t]*$', content, re.MULTILINE))
if len(unreleased_matches) != 1:
    sys.exit(
        f'❌ Error: CHANGELOG.md must contain exactly 1 "## [Unreleased]" heading '
        f'(found {len(unreleased_matches)}).'
    )

existing_version_matches = list(
    re.finditer(rf'^## \[{re.escape(new_version)}\](?:[ \t]|$)', content, re.MULTILINE)
)
if existing_version_matches:
    sys.exit(f'❌ Error: CHANGELOG.md already contains a section for [{new_version}].')

u = unreleased_matches[0]
after_u = content[u.end():]
# Strip only the single line break immediately following `## [Unreleased]`, then slice up to
# the very next `^## [` heading so an immediately adjacent `## [1.0.1]` yields an empty section
# instead of borrowing the previous release's entries (P2-05).
if after_u.startswith('\r\n'):
    body_slice = after_u[2:]
elif after_u.startswith('\n'):
    body_slice = after_u[1:]
else:
    body_slice = after_u
next_heading = re.search(r'^## \[', body_slice, re.MULTILINE)
raw_notes = (body_slice[:next_heading.start()] if next_heading else body_slice).strip()

# Filter bullet items as whole blocks: when a top-level bullet (`- ...`) is excluded as internal,
# also drop all immediately following indented continuation lines and nested child bullets (B5-18).
filtered_lines = []
skipping_internal_block = False
for line in raw_notes.split('\n'):
    stripped = line.strip()
    if stripped in PLACEHOLDERS:
        skipping_internal_block = False
        continue
    is_top_bullet = bool(re.match(r'^-[ \t]+', line))
    is_indented = bool(re.match(r'^[ \t]+\S', line))
    if is_top_bullet:
        if is_user_facing(line):
            skipping_internal_block = False
            filtered_lines.append(line)
        else:
            skipping_internal_block = True
    elif skipping_internal_block:
        if stripped == '' or is_indented:
            continue
        skipping_internal_block = False
        filtered_lines.append(line)
    else:
        filtered_lines.append(line)

final_notes = re.sub(r'\n{3,}', '\n\n', '\n'.join(filtered_lines)).strip()
if not final_notes or not any(re.match(r'^-[ \t]+', l) for l in final_notes.splitlines()):
    sys.exit('❌ Error: CHANGELOG.md [Unreleased] section has no top-level user-facing entries. Document changes before releasing.')

# Prepare updated CHANGELOG in a temp file so we can pre-render it BEFORE committing or tagging (B5-17).
updated_changelog = (
    content[:u.start()]
    + f"## [Unreleased]\n_无待发布的变更_\n\n## [{new_version}] - {date_str}"
    + content[u.end():]
)
Path(out_changelog_path).write_text(updated_changelog, encoding='utf-8')
print(final_notes)
PY
    then
        rm -f "$TMP_NOTES" "$TEMP_CHANGELOG"
        exit 1
    fi

    # Dry-run the actual Sparkle release notes renderer against the staged CHANGELOG BEFORE writing
    # .version or tagging; fail closed if the renderer script or markdown-it dependency is missing (P2-05).
    if [ ! -f "scripts/render-release-notes.cjs" ] || [ ! -d "web-renderer/node_modules/markdown-it" ]; then
        echo "❌ Error: Required Sparkle release-notes preflight dependency missing (scripts/render-release-notes.cjs or web-renderer/node_modules/markdown-it); run 'cd web-renderer && npm ci' before releasing." >&2
        rm -f "$TMP_NOTES" "$TEMP_CHANGELOG"
        exit 1
    fi
    if ! node scripts/render-release-notes.cjs "$TEMP_CHANGELOG" "$NEW_FULL_VERSION" >/dev/null; then
        echo "❌ Error: Staged CHANGELOG.md failed render-release-notes.cjs preflight; aborting before touching .version or git." >&2
        rm -f "$TMP_NOTES" "$TEMP_CHANGELOG"
        exit 1
    fi

    VERSIONED_NOTES="build/artifacts/release-notes-v${NEW_FULL_VERSION}.md"
    mv "$TMP_NOTES" "$VERSIONED_NOTES"
    TMP_COPY=$(mktemp ".release_notes_tmp.XXXXXX")
    cp "$VERSIONED_NOTES" "$TMP_COPY"
    mv "$TMP_COPY" release_notes_tmp.md

    echo "✅ Release notes extracted:"
    cat release_notes_tmp.md
    echo "----------------------------------------"

    echo "$NEW_FULL_VERSION" > "$VERSION_FILE"
    mv "$TEMP_CHANGELOG" "$CHANGELOG_FILE"

    echo "💾 Committing version bump (path-limited)..."
    COMMIT_PATHS=("$VERSION_FILE" "$CHANGELOG_FILE")
    git add -- "$VERSION_FILE" "$CHANGELOG_FILE"
    if git ls-files --error-unmatch .build_number >/dev/null 2>&1; then
        git rm -- .build_number
        COMMIT_PATHS+=(".build_number")
    fi
    if git ls-files --error-unmatch scripts/increment_version.sh >/dev/null 2>&1; then
        git rm -- scripts/increment_version.sh
        COMMIT_PATHS+=("scripts/increment_version.sh")
    fi

    git commit --only -m "chore(release): bump version to $NEW_FULL_VERSION" -- "${COMMIT_PATHS[@]}"
    git tag "$TAG"
    TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")

    # Persist immutable per-version preparation metadata atomically at tag creation.
    python3 - "build/artifacts/prep-v${NEW_FULL_VERSION}.json" "$NEW_FULL_VERSION" "$TAG" "$TAG_COMMIT" "$VERSIONED_NOTES" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

prep_path, version, tag, commit, notes_path = sys.argv[1:6]
notes_sha = hashlib.sha256(Path(notes_path).read_bytes()).hexdigest()
changelog_sha = hashlib.sha256(subprocess.check_output(['git', 'show', f'refs/tags/{tag}:CHANGELOG.md'])).hexdigest()
payload = json.dumps({
    'version': version,
    'tag': tag,
    'commit': commit,
    'notes_path': notes_path,
    'notes_sha256': notes_sha,
    'changelog_sha256': changelog_sha,
}, indent=2, sort_keys=True) + '\n'
target = Path(prep_path)
target.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix='.prep-', suffix='.tmp', dir=str(target.parent))
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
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
PY
fi

# Atomically synchronize master and tag to origin before building.
git push --atomic origin HEAD:master "refs/tags/$TAG"

echo "🔨 Building project and DMG from exact tag $TAG..."
if [ "${RELEASE_REMOTE_BUILD:-0}" = 1 ]; then
    RELEASE_APP_PATH=$(./scripts/build-release-remotely.sh "refs/tags/$TAG")
    export RELEASE_APP_PATH
else
    # Never inherit an unverified ambient RELEASE_APP_PATH or build from a working tree containing untracked files.
    unset RELEASE_APP_PATH
    ISOLATED_BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/flux-release-build-v${NEW_FULL_VERSION}.XXXXXX")
    echo "📂 Extracting clean isolated checkout of $TAG into $ISOLATED_BUILD_DIR..."
    git archive "refs/tags/$TAG" | tar -x -C "$ISOLATED_BUILD_DIR"
    (
        cd "$ISOLATED_BUILD_DIR"
        make generate
        xcodebuild build \
            -project FluxMarkdown.xcodeproj \
            -scheme Markdown \
            -configuration Release \
            -destination 'generic/platform=macOS' \
            ARCHS='arm64 x86_64' \
            ONLY_ACTIVE_ARCH=NO \
            CONFIGURATION_BUILD_DIR="$ISOLATED_BUILD_DIR/build/release" \
            CODE_SIGN_IDENTITY=- \
            -quiet
    )
    RELEASE_APP_PATH="$ISOLATED_BUILD_DIR/build/release/FluxMarkdown.app"
    ./scripts/verify-release-entitlements.sh --expected-version "$NEW_FULL_VERSION" "$RELEASE_APP_PATH"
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
        STAGED_OTHER=$(git diff --cached --name-only | awk '$0 != "macports/Portfile" && $0 != ""')
        if [ -n "$STAGED_OTHER" ]; then
            echo "❌ Error: Unrelated staged files detected before committing macports/Portfile:" >&2
            printf '%s\n' "$STAGED_OTHER" >&2
            exit 1
        fi
        if ! git diff --quiet -- macports/Portfile || ! git diff --cached --quiet -- macports/Portfile; then
            git add -- macports/Portfile
            git commit --only -m "chore(macports): update Portfile checksums for $TAG" -- macports/Portfile
            git push origin HEAD:master
            echo "✅ macports/Portfile committed"
        fi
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
