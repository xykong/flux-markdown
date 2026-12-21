#!/bin/bash
set -euo pipefail

VERSION_FILE=".version"
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
CASK_FILE="../homebrew-tap/Casks/flux-markdown.rb"
OFFICIAL_CASK_FILE="../homebrew-tap/Drafts/flux-markdown-official.rb"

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

if [ ! -f "$CASK_FILE" ]; then
    echo "❌ Error: Homebrew Cask file not found at $CASK_FILE" >&2
    echo "Please ensure homebrew-tap repository is cloned at ../homebrew-tap" >&2
    exit 1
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
    echo "Invalid DMG; refusing cask update" >&2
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
    echo "DMG lacks the vendor installer; refusing migration" >&2
    exit 1
fi
cleanup_mount
trap - EXIT

# Always render and converge BOTH the tap cask and the official cask draft so retries repair partial updates.
echo "🔧 Converging tap cask and official cask draft..."
python3 - "$VERSION" "$SHA256" "$CASK_FILE" "$OFFICIAL_CASK_FILE" <<'PY_CASK'
import pathlib, re, sys

version, checksum, tap_path_str, official_path_str = sys.argv[1:5]
template = pathlib.Path("scripts/homebrew/flux-markdown-installer.rb.in").read_text(encoding="utf-8")
expected_tap = template.replace("@VERSION@", version).replace("@SHA256@", checksum)

tap_path = pathlib.Path(tap_path_str)
if tap_path.read_text(encoding="utf-8") != expected_tap:
    tap_path.write_text(expected_tap, encoding="utf-8")
    print(f"✅ Tap cask updated: {tap_path}")
else:
    print(f"✅ Tap cask already matches template: {tap_path}")

official_path = pathlib.Path(official_path_str)
if official_path.is_file():
    original = official_path.read_text(encoding="utf-8")
    updated = re.sub(r'^([ \t]*version\s+)"[^"]*"', rf'\1"{version}"', original, count=1, flags=re.MULTILINE)
    updated = re.sub(r'^([ \t]*sha256\s+)"[^"]*"', rf'\1"{checksum}"', updated, count=1, flags=re.MULTILINE)
    if updated != original:
        official_path.write_text(updated, encoding="utf-8")
        print(f"✅ Official cask updated: {official_path}")
    else:
        print(f"✅ Official cask already up to date: {official_path}")
PY_CASK

echo ""

cd "$(dirname "$CASK_FILE")/.."

TAP_BRANCH=$(git branch --show-current)
if [ "$TAP_BRANCH" != "master" ]; then
    echo "❌ Error: homebrew-tap must be on branch 'master' (current: '${TAP_BRANCH:-detached}')." >&2
    exit 1
fi

TARGET_FILES=("Casks/flux-markdown.rb")
if [ -f "Drafts/flux-markdown-official.rb" ]; then
    TARGET_FILES+=("Drafts/flux-markdown-official.rb")
fi

CHANGED_FILES=()
for f in "${TARGET_FILES[@]}"; do
    if ! git diff --quiet -- "$f" || ! git diff --cached --quiet -- "$f"; then
        CHANGED_FILES+=("$f")
    fi
done

if [ "${#CHANGED_FILES[@]}" -gt 0 ]; then
    echo "📝 Changes detected in: ${CHANGED_FILES[*]}"
    git diff -- "${CHANGED_FILES[@]}"
    git diff --cached -- "${CHANGED_FILES[@]}"
    echo ""

    if [ -n "${CI:-}" ] || [ ! -t 0 ]; then
        echo "⚠️  Non-interactive mode: skipping commit/push. Please commit manually:"
        echo "   cd $(pwd)"
        echo "   git add -- ${CHANGED_FILES[*]}"
        echo "   git commit --only -- ${CHANGED_FILES[*]} -m 'chore(cask): update flux-markdown to v$VERSION'"
        echo "   git push origin HEAD:master"
        exit 2
    else
        REPLY="n"
        if ! read -p "👉 Commit and push changes? (y/n) " -n 1 -r; then
            REPLY="n"
        fi
        echo ""

        if [[ $REPLY =~ ^[Yy]$ ]]; then
            git add -- "${CHANGED_FILES[@]}"
            git commit --only -- "${CHANGED_FILES[@]}" -m "chore(cask): update flux-markdown to v$VERSION"
            git push origin HEAD:master
            echo "✅ Changes committed and pushed to homebrew-tap"
        else
            echo "⚠️  Changes not committed. Please commit manually:"
            echo "   cd $(pwd)"
            echo "   git add -- ${CHANGED_FILES[*]}"
            echo "   git commit --only -- ${CHANGED_FILES[*]} -m 'chore(cask): update flux-markdown to v$VERSION'"
            echo "   git push origin HEAD:master"
            exit 2
        fi
    fi
fi

# Even when no local diff existed, verify remote origin/master matches both cask files.
git fetch origin master
if ! git diff --quiet FETCH_HEAD -- "${TARGET_FILES[@]}"; then
    echo "Cask files differ from the published tap; commit/push the prepared changes before reporting success." >&2
    exit 2
fi
echo "Cask files match the published tap."

echo ""
echo "Cask changes completed. Verify the tap remote before announcing availability. Update command:"
echo "   brew update && brew upgrade --cask flux-markdown"
echo ""
echo "📋 To submit to official homebrew-cask:"
echo "   ./scripts/submit-to-homebrew.sh"
