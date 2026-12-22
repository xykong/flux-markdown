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
    release_release_operation_lock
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
    # Serialize prepare/resume/publish/delete for the same repo + version via shared OS flock (B7-01).
    acquire_release_operation_lock "$TARGET_REPO" "$NEW_FULL_VERSION"

    VERSIONED_MANIFEST="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
    PREP_FILE="build/artifacts/prep-v${NEW_FULL_VERSION}.json"
    INTENT_FILE="build/artifacts/prep-intent-v${NEW_FULL_VERSION}.json"

    if [ -f "$VERSIONED_MANIFEST" ]; then
        echo "❌ Existing $VERSIONED_MANIFEST found for $TAG. Do not overwrite local release evidence; use scripts/publish-release.sh or archive the prior attempt explicitly." >&2
        exit 1
    fi

    # Recover cleanly from an interruption between commit, tag creation, and prep-file persistence
    # when an unambiguous pre-bump intent record exists for this exact unpublished version (B7-06).
    if [ ! -f "$PREP_FILE" ] || ! git rev-parse --verify "refs/tags/$TAG^{commit}" >/dev/null 2>&1; then
        if [ -f "$INTENT_FILE" ]; then
            check_remote_release_not_published "$TAG"
            python3 - "$INTENT_FILE" "$PREP_FILE" "$NEW_FULL_VERSION" "$TAG" <<'PY_RECOVER_INTENT'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

intent_path, prep_path, version, tag = sys.argv[1:5]
intent = json.loads(Path(intent_path).read_text(encoding='utf-8'))
if intent.get('version') != version or intent.get('tag') != tag:
    sys.exit(f"❌ Preparation intent {intent_path} does not match target v{version}; refusing automatic recovery.")

head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
parent = subprocess.check_output(['git', 'rev-parse', 'HEAD^'], text=True).strip()
if parent != intent.get('base_commit'):
    sys.exit(f"❌ HEAD^ ({parent}) does not match recorded pre-bump base commit ({intent.get('base_commit')}); resolve manually.")

head_version = subprocess.check_output(['git', 'show', 'HEAD:.version'], text=True).strip()
if head_version != version:
    sys.exit(f"❌ HEAD:.version ({head_version}) does not match intended version ({version}).")

head_changelog_sha = hashlib.sha256(subprocess.check_output(['git', 'show', 'HEAD:CHANGELOG.md'])).hexdigest()
if head_changelog_sha != intent.get('changelog_sha256'):
    sys.exit("❌ HEAD:CHANGELOG.md digest differs from recorded pre-bump intent; refusing automatic recovery.")

notes_path = Path(intent['notes_path'])
if not notes_path.is_file() or hashlib.sha256(notes_path.read_bytes()).hexdigest() != intent.get('notes_sha256'):
    sys.exit(f"❌ Versioned notes {notes_path} missing or modified since intent capture.")
if not Path('release_notes_tmp.md').is_file() or hashlib.sha256(Path('release_notes_tmp.md').read_bytes()).hexdigest() != intent.get('notes_sha256'):
    sys.exit("❌ release_notes_tmp.md missing or modified since intent capture.")

tag_check = subprocess.run(['git', 'rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}'], capture_output=True, text=True)
if tag_check.returncode == 0:
    if tag_check.stdout.strip() != head:
        sys.exit(f"❌ Existing local tag {tag} ({tag_check.stdout.strip()}) differs from HEAD ({head}).")
else:
    subprocess.run(['git', 'tag', tag, head], check=True)

payload = json.dumps({
    'version': version,
    'tag': tag,
    'commit': head,
    'notes_path': intent['notes_path'],
    'notes_sha256': intent['notes_sha256'],
    'changelog_sha256': head_changelog_sha,
}, indent=2, sort_keys=True) + '\n'
target = Path(prep_path)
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
Path(intent_path).unlink(missing_ok=True)
PY_RECOVER_INTENT
        fi
    fi

    TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
    [ "$(git show "refs/tags/$TAG:.version" | tr -d '[:space:]')" = "$NEW_FULL_VERSION" ] || {
        echo "❌ Tag $TAG .version does not match $NEW_FULL_VERSION" >&2
        exit 1
    }
    # Validate complete post-tag commit history BEFORE any push or build.
    python3 scripts/release-manifest.py verify-history "$TAG_COMMIT"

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
    # Serialize prepare/resume/publish/delete for the same repo + version via shared OS flock (B7-01).
    acquire_release_operation_lock "$TARGET_REPO" "$NEW_FULL_VERSION"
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

    # Fail closed if the pinned markdown-it / Sparkle notes renderer dependency is missing BEFORE parsing CHANGELOG (B7-11).
    if [ ! -f "scripts/render-release-notes.cjs" ] || [ ! -d "web-renderer/node_modules/markdown-it" ]; then
        echo "❌ Error: Required Sparkle release-notes preflight dependency missing (scripts/render-release-notes.cjs or web-renderer/node_modules/markdown-it); run 'cd web-renderer && npm ci' before releasing." >&2
        exit 1
    fi

    echo "📝 Extracting user-facing release notes and validating CHANGELOG.md..."
    mkdir -p build/artifacts
    TMP_NOTES=$(mktemp "build/artifacts/.release-notes-v${NEW_FULL_VERSION}.XXXXXX")
    DATE_STR=$(date "+%Y-%m-%d")
    TEMP_CHANGELOG=$(mktemp "build/artifacts/.changelog-v${NEW_FULL_VERSION}.XXXXXX")

    # Parse CHANGELOG.md using pinned markdown-it AST tokens so fenced code examples and HTML comments
    # containing fake headings or `- ...` bullets can never fool heading boundaries or user-facing gates (B7-11).
    if ! node - "$CHANGELOG_FILE" "$NEW_FULL_VERSION" "$DATE_STR" "$TEMP_CHANGELOG" > "$TMP_NOTES" <<'NODE_CHANGELOG'
const fs = require('fs');
const path = require('path');
const MarkdownIt = require(path.resolve('web-renderer/node_modules/markdown-it'));

const [changelogPath, newVersion, dateStr, outChangelogPath] = process.argv.slice(2);
const INTERNAL_CATEGORIES = new Set([
    '架构', 'architecture', '内部', 'internal', '构建', 'build',
    '测试', 'test', 'tests', 'ci', 'refactor', 'chore', 'infra',
]);
const PLACEHOLDERS = new Set(['_无待发布的变更_', '_No unreleased changes_', '无待发布的变更']);

function isUserFacing(firstLine) {
    let m = firstLine.match(/^-[ \t]+\*\*([^*\r\n]+?)\*\*[ \t]*[:：]/);
    if (!m) m = firstLine.match(/^-[ \t]+([^:\r\n：]{1,40})[ \t]*[:：]/);
    if (!m) return true;
    const tokens = m[1].trim().split(/[/&+,、|·]+/).map((t) => t.trim().toLowerCase()).filter(Boolean);
    return !tokens.some((tok) => INTERNAL_CATEGORIES.has(tok));
}

const content = fs.readFileSync(changelogPath, 'utf8');
const lines = content.split(/\r?\n/);
const md = new MarkdownIt({ html: true });
const tokens = md.parse(content, {});

// Identify true top-level CommonMark H2 headings (excluding code fences, HTML blocks/comments, blockquotes).
const h2Headings = [];
for (let i = 0; i < tokens.length; i++) {
    const t = tokens[i];
    if (t.type === 'heading_open' && t.tag === 'h2' && t.level === 0 && t.map) {
        const inlineTok = tokens[i + 1];
        const headingText = inlineTok && inlineTok.type === 'inline' ? inlineTok.content.trim() : '';
        h2Headings.push({ text: headingText, startLine: t.map[0], endLine: t.map[1] });
    }
}

const unreleased = h2Headings.filter((h) => h.text === '[Unreleased]');
if (unreleased.length !== 1) {
    console.error(`❌ Error: CHANGELOG.md must contain exactly 1 "## [Unreleased]" heading (found ${unreleased.length}).`);
    process.exit(1);
}
const dupVersion = h2Headings.filter((h) => h.text === `[${newVersion}]` || h.text.startsWith(`[${newVersion}] `));
if (dupVersion.length > 0) {
    console.error(`❌ Error: CHANGELOG.md already contains a section for [${newVersion}].`);
    process.exit(1);
}

const uIdx = h2Headings.indexOf(unreleased[0]);
const bodyStartLine = unreleased[0].endLine;
const bodyEndLine = (uIdx + 1 < h2Headings.length) ? h2Headings[uIdx + 1].startLine : lines.length;
const sectionRaw = lines.slice(bodyStartLine, bodyEndLine).join('\n');

// Parse ONLY the [Unreleased] section with markdown-it and extract real top-level list items and
// non-comment/non-code narrative blocks while ignoring HTML comments and fenced examples!
const secLines = sectionRaw.split('\n');
const secTokens = md.parse(sectionRaw, {});
const keptBlocks = [];
let userItemCount = 0;

for (let i = 0; i < secTokens.length; i++) {
    const t = secTokens[i];
    if (t.level !== 0) continue;
    if (t.type === 'html_block') {
        // Ignore pure HTML comment blocks (`<!-- ... -->`) in the user-facing gate.
        const rawBlock = t.content.trim();
        if (/^<!--[\s\S]*-->$/.test(rawBlock)) continue;
        keptBlocks.push(rawBlock);
        continue;
    }
    if (t.type === 'bullet_list_open' || t.type === 'ordered_list_open') {
        // Walk direct child list_item_open tokens at level 1
        let depth = 0;
        let j = i;
        while (j < secTokens.length) {
            const cur = secTokens[j];
            if (cur.type === 'bullet_list_open' || cur.type === 'ordered_list_open') depth++;
            if (cur.type === 'bullet_list_close' || cur.type === 'ordered_list_close') {
                depth--;
                if (depth === 0) break;
            }
            if (cur.type === 'list_item_open' && depth === 1 && cur.map) {
                const itemLines = secLines.slice(cur.map[0], cur.map[1]);
                const firstLine = itemLines[0] || '';
                if (isUserFacing(firstLine)) {
                    userItemCount++;
                    keptBlocks.push(itemLines.join('\n').trimEnd());
                }
            }
            j++;
        }
        i = j;
        continue;
    }
    if (t.type === 'heading_open' && t.map) {
        keptBlocks.push(secLines.slice(t.map[0], t.map[1]).join('\n').trimEnd());
    } else if (t.type === 'paragraph_open' && t.map) {
        const para = secLines.slice(t.map[0], t.map[1]).join('\n').trim();
        if (!PLACEHOLDERS.has(para)) {
            keptBlocks.push(para);
        }
    }
}

const finalNotes = keptBlocks.join('\n\n').replace(/\n{3,}/g, '\n\n').trim();
if (userItemCount === 0 || !finalNotes) {
    console.error('❌ Error: CHANGELOG.md [Unreleased] section has no top-level user-facing entries. Document changes before releasing.');
    process.exit(1);
}

// Splice updated CHANGELOG at the exact verified H2 [Unreleased] line index!
const lineEnding = content.includes('\r\n') ? '\r\n' : '\n';
const updatedLines = [
    ...lines.slice(0, unreleased[0].startLine),
    '## [Unreleased]',
    '_无待发布的变更_',
    '',
    `## [${newVersion}] - ${dateStr}`,
    ...lines.slice(unreleased[0].endLine),
];
fs.writeFileSync(outChangelogPath, updatedLines.join(lineEnding), 'utf8');
process.stdout.write(finalNotes + '\n');
NODE_CHANGELOG
    then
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

    # Persist pre-bump intent record BEFORE committing or tagging so any interruption between
    # commit, tag, and prep-file creation has an unambiguous, verifiable recovery path (B7-06).
    BASE_COMMIT=$(git rev-parse HEAD)
    INTENT_FILE="build/artifacts/prep-intent-v${NEW_FULL_VERSION}.json"
    python3 - "$INTENT_FILE" "$NEW_FULL_VERSION" "$TAG" "$BASE_COMMIT" "$TEMP_CHANGELOG" "$VERSIONED_NOTES" <<'PY_INTENT'
import hashlib, json, os, sys, tempfile
from pathlib import Path

intent_path, version, tag, base_commit, staged_cl, notes_path = sys.argv[1:7]
payload = json.dumps({
    'version': version,
    'tag': tag,
    'base_commit': base_commit,
    'notes_path': notes_path,
    'notes_sha256': hashlib.sha256(Path(notes_path).read_bytes()).hexdigest(),
    'changelog_sha256': hashlib.sha256(Path(staged_cl).read_bytes()).hexdigest(),
}, indent=2, sort_keys=True) + '\n'
target = Path(intent_path)
target.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix='.prep-intent-', suffix='.tmp', dir=str(target.parent))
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
PY_INTENT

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

    # Persist immutable per-version preparation metadata atomically at tag creation and retire intent file.
    python3 - "build/artifacts/prep-v${NEW_FULL_VERSION}.json" "$NEW_FULL_VERSION" "$TAG" "$TAG_COMMIT" "$VERSIONED_NOTES" "$INTENT_FILE" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

prep_path, version, tag, commit, notes_path, intent_path = sys.argv[1:7]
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
Path(intent_path).unlink(missing_ok=True)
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
