#!/bin/bash
set -euo pipefail

VERSION_FILE=".version"
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
TAP_DIR="${HOMEBREW_TAP_DIR:-../homebrew-tap}"
CASK_REL="Casks/flux-markdown.rb"
OFFICIAL_REL="Drafts/flux-markdown-official.rb"
CASK_FILE="$TAP_DIR/$CASK_REL"
OFFICIAL_CASK_FILE="$TAP_DIR/$OFFICIAL_REL"
ALLOW_DIRTY=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--allow-dirty] [VERSION]"
            exit 0
            ;;
        *)
            shift
            ;;
    esac
done

if [ ! -f "$VERSION_FILE" ]; then
    echo "❌ Error: Version file not found: $VERSION_FILE" >&2
    exit 1
fi

VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Error: Invalid version format in $VERSION_FILE: '$VERSION'" >&2
    exit 1
fi

if [ ! -f "$DMG_PATH" ]; then
    echo "❌ Error: DMG not found at $DMG_PATH" >&2
    echo "Please build the DMG first with: make dmg" >&2
    exit 1
fi

# 1. Preflight tap repository, branch, tracked target files, and clean working state BEFORE modifying any file.
if [ ! -d "$TAP_DIR/.git" ] && ! git -C "$TAP_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    echo "❌ Error: homebrew-tap git repository not found at $TAP_DIR" >&2
    exit 1
fi

TAP_BRANCH=$(git -C "$TAP_DIR" branch --show-current)
if [ "$TAP_BRANCH" != "master" ]; then
    echo "❌ Error: homebrew-tap must be on branch 'master' (current: '${TAP_BRANCH:-detached}')." >&2
    exit 1
fi

for rel in "$CASK_REL" "$OFFICIAL_REL"; do
    if [ ! -f "$TAP_DIR/$rel" ]; then
        echo "❌ Error: Required Homebrew cask file missing: $TAP_DIR/$rel" >&2
        exit 1
    fi
    if ! git -C "$TAP_DIR" ls-files --error-unmatch "$rel" >/dev/null 2>&1; then
        echo "❌ Error: Required Homebrew cask file is not tracked in git: $rel" >&2
        exit 1
    fi
done

if [ "$ALLOW_DIRTY" -ne 1 ]; then
    TAP_STATUS=$(git -C "$TAP_DIR" status --porcelain --untracked-files=no)
    if [ -n "$TAP_STATUS" ]; then
        echo "❌ Error: homebrew-tap has pre-existing local tracked changes; clean or commit them before updating:" >&2
        printf '%s\n' "$TAP_STATUS" >&2
        exit 1
    fi
fi

echo "🍺 Updating Homebrew Cask for v$VERSION..."
echo ""

SHA256=$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')
if ! [[ "$SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "❌ Error: Failed to calculate valid 64-hex SHA256 for $DMG_PATH (got: '$SHA256')" >&2
    exit 1
fi
echo "✅ Calculated SHA256: $SHA256"
echo ""

if ! hdiutil imageinfo "$DMG_PATH" >/dev/null 2>&1; then
    echo "❌ Invalid DMG; refusing cask update" >&2
    exit 1
fi

verify_mount=$(mktemp -d)
cleanup_mount() {
    if [ -n "${verify_mount:-}" ] && [ -d "$verify_mount" ]; then
        hdiutil detach "$verify_mount" -quiet >/dev/null 2>&1 || true
        rmdir "$verify_mount" 2>/dev/null || true
    fi
}
trap cleanup_mount EXIT
hdiutil attach "$DMG_PATH" -mountpoint "$verify_mount" -nobrowse -readonly -quiet
if [ ! -x "$verify_mount/install-flux-markdown.sh" ]; then
    echo "❌ DMG lacks the executable vendor installer; refusing migration" >&2
    exit 1
fi
MOUNTED_APP="$verify_mount/FluxMarkdown.app"
if [ ! -d "$MOUNTED_APP" ]; then
    echo "❌ DMG lacks FluxMarkdown.app; refusing cask update" >&2
    exit 1
fi
MOUNTED_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
MOUNTED_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$MOUNTED_ID" != "com.xykong.Markdown" ] || [ "$MOUNTED_VER" != "$VERSION" ]; then
    echo "❌ Mounted DMG app mismatch (id='$MOUNTED_ID', version='$MOUNTED_VER', expected com.xykong.Markdown / $VERSION)" >&2
    exit 1
fi
cleanup_mount
trap - EXIT

# 2. Render AND strictly validate BOTH cask files in memory BEFORE writing either file atomically.
echo "🔧 Rendering, validating, and converging BOTH tap cask and official cask draft..."
python3 - "$VERSION" "$SHA256" "$CASK_FILE" "$OFFICIAL_CASK_FILE" <<'PY_CASK'
import os, pathlib, re, sys, tempfile

version, checksum, tap_path_str, official_path_str = sys.argv[1:5]
expected_url = 'https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg'

def validate_rendered_cask(label: str, content: str) -> None:
    versions = re.findall(r'^[ \t]*version[ \t]+"([^"]+)"[ \t]*$', content, re.MULTILINE)
    hashes = re.findall(r'^[ \t]*sha256[ \t]+"([^"]+)"[ \t]*$', content, re.MULTILINE)
    urls = re.findall(r'^[ \t]*url[ \t]+"([^"]+)"', content, re.MULTILINE)
    if versions != [version]:
        sys.exit(f"❌ {label} must contain exactly one version {version!r}, found {versions!r}")
    if hashes != [checksum]:
        sys.exit(f"❌ {label} must contain exactly one sha256 {checksum!r}, found {hashes!r}")
    if urls != [expected_url]:
        sys.exit(f"❌ {label} must contain expected release url {expected_url!r}, found {urls!r}")

def atomic_write(path: pathlib.Path, content: str) -> None:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise

template = pathlib.Path("scripts/homebrew/flux-markdown-installer.rb.in").read_text(encoding="utf-8")
expected_tap = template.replace("@VERSION@", version).replace("@SHA256@", checksum)

tap_path = pathlib.Path(tap_path_str)
official_path = pathlib.Path(official_path_str)
original_official = official_path.read_text(encoding="utf-8")

updated_official, v_subs = re.subn(
    r'^([ \t]*version[ \t]+)"[^"]*"', rf'\1"{version}"', original_official, flags=re.MULTILINE
)
updated_official, s_subs = re.subn(
    r'^([ \t]*sha256[ \t]+)"[^"]*"', rf'\1"{checksum}"', updated_official, flags=re.MULTILINE
)
if v_subs != 1 or s_subs != 1:
    sys.exit(
        f"❌ Official cask draft has malformed metadata fields (version replacements={v_subs}, sha256 replacements={s_subs}); refusing partial update"
    )

# Validate BOTH in memory before writing either file.
validate_rendered_cask(str(tap_path), expected_tap)
validate_rendered_cask(str(official_path), updated_official)

if tap_path.read_text(encoding="utf-8") != expected_tap:
    atomic_write(tap_path, expected_tap)
    print(f"✅ Tap cask updated: {tap_path}")
else:
    print(f"✅ Tap cask already matches template: {tap_path}")

if updated_official != original_official:
    atomic_write(official_path, updated_official)
    print(f"✅ Official cask updated: {official_path}")
else:
    print(f"✅ Official cask already up to date: {official_path}")
PY_CASK

echo ""

cd "$TAP_DIR"

TARGET_FILES=("$CASK_REL" "$OFFICIAL_REL")
CHANGED_FILES=()
for f in "${TARGET_FILES[@]}"; do
    if ! git diff --quiet -- "$f" || ! git diff --cached --quiet -- "$f"; then
        CHANGED_FILES+=("$f")
    fi
done

if [ "${#CHANGED_FILES[@]}" -gt 0 ]; then
    COMMIT_MSG="chore(cask): update flux-markdown to v$VERSION"
    COMMIT_CMD=(git commit --only -m "$COMMIT_MSG" -- "${CHANGED_FILES[@]}")

    print_manual_commands() {
        echo "   cd $(pwd)"
        echo "   git add -- ${CHANGED_FILES[*]}"
        printf '   git commit --only -m %q --' "$COMMIT_MSG"
        printf ' %q' "${CHANGED_FILES[@]}"
        printf '\n'
        echo "   git push origin HEAD:master"
    }

    echo "📝 Changes detected in: ${CHANGED_FILES[*]}"
    git diff -- "${CHANGED_FILES[@]}"
    git diff --cached -- "${CHANGED_FILES[@]}"
    echo ""

    if [ -n "${CI:-}" ] || [ ! -t 0 ]; then
        echo "⚠️  Non-interactive mode: skipping commit/push. Please commit manually:"
        print_manual_commands
        exit 2
    else
        REPLY="n"
        if ! read -p "👉 Commit and push changes? (y/n) " -n 1 -r; then
            REPLY="n"
        fi
        echo ""

        if [[ $REPLY =~ ^[Yy]$ ]]; then
            git add -- "${CHANGED_FILES[@]}"
            "${COMMIT_CMD[@]}"
            git push origin HEAD:master
            echo "✅ Changes committed and pushed to homebrew-tap"
        else
            echo "⚠️  Changes not committed. Please commit manually:"
            print_manual_commands
            exit 2
        fi
    fi
fi

# Even when no local diff existed, verify remote origin/master matches BOTH cask files.
git fetch origin master
if ! git diff --quiet FETCH_HEAD -- "${TARGET_FILES[@]}"; then
    echo "❌ Cask files differ from the published tap; commit/push the prepared changes before reporting success." >&2
    exit 2
fi
echo "✅ Both cask files match the published tap."

echo ""
echo "Cask changes completed. Verify the tap remote before announcing availability. Update command:"
echo "   brew update && brew upgrade --cask flux-markdown"
echo ""
echo "📋 To submit to official homebrew-cask:"
echo "   ./scripts/submit-to-homebrew.sh"
