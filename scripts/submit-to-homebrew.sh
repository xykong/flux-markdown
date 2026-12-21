#!/bin/bash
set -euo pipefail

OFFICIAL_CASK_FILE="../homebrew-tap/Drafts/flux-markdown-official.rb"
VERSION_FILE=".version"
LOCAL_DMG_PATH="build/artifacts/FluxMarkdown.dmg"
CHECK_ONLY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --check-only)
            CHECK_ONLY=1
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/submit-to-homebrew.sh [--check-only]

Submits ../homebrew-tap/Drafts/flux-markdown-official.rb to Homebrew/homebrew-cask.
Refuses to submit unless the referenced release DMG is signed with Apple Developer ID
and passes macOS Gatekeeper + notarization validation.

Options:
  --check-only   Run cask style, SHA256, signing, and notarization preflight checks without
                 forking, cloning, or opening a GitHub PR.
EOF
            exit 0
            ;;
        *)
            echo "❌ Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [ ! -f "$VERSION_FILE" ]; then
    echo "❌ Error: Version file not found. Run from project root." >&2
    exit 1
fi

if [ ! -f "$OFFICIAL_CASK_FILE" ]; then
    echo "❌ Error: Official cask not found at $OFFICIAL_CASK_FILE" >&2
    echo "Run ./scripts/update-homebrew-cask.sh first." >&2
    exit 1
fi

VERSION=$(cat "$VERSION_FILE")
CASK_VERSION=$(sed -n 's/^[[:space:]]*version "\([^"]*\)"/\1/p' "$OFFICIAL_CASK_FILE" | head -n 1)
CASK_SHA256=$(sed -n 's/^[[:space:]]*sha256 "\([^"]*\)"/\1/p' "$OFFICIAL_CASK_FILE" | head -n 1)
CASK_URL=$(sed -n 's/^[[:space:]]*url "\([^"]*\)"/\1/p' "$OFFICIAL_CASK_FILE" | head -n 1)
CASK_URL="${CASK_URL//\#\{version\}/$CASK_VERSION}"

if [ -z "$CASK_VERSION" ] || [ -z "$CASK_SHA256" ] || [ -z "$CASK_URL" ]; then
    echo "❌ Error: Failed to parse version, sha256, or url from $OFFICIAL_CASK_FILE" >&2
    exit 1
fi

if [ "$CASK_VERSION" != "$VERSION" ]; then
    echo "❌ Error: Official cask draft version ($CASK_VERSION) does not match .version ($VERSION)." >&2
    echo "Run ./scripts/update-homebrew-cask.sh first." >&2
    exit 1
fi

WORK_DIR=$(mktemp -d)
MOUNT_DIR=""
cleanup() {
    if [ -n "$MOUNT_DIR" ] && [ -d "$MOUNT_DIR" ]; then
        hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || true
        rmdir "$MOUNT_DIR" >/dev/null 2>&1 || true
    fi
    if [ "$CHECK_ONLY" -eq 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

# Freeze an immutable snapshot of the official cask so concurrent edits cannot diverge checked vs submitted content.
FROZEN_CASK="$WORK_DIR/frozen-flux-markdown.rb"
cp "$OFFICIAL_CASK_FILE" "$FROZEN_CASK"

echo "🔍 Checking official cask style..."
mkdir -p "$WORK_DIR/style-check/Casks/f"
cp "$FROZEN_CASK" "$WORK_DIR/style-check/Casks/f/flux-markdown.rb"
brew style "$WORK_DIR/style-check/Casks/f/flux-markdown.rb"
echo "✅ Cask style check passed"

echo ""
echo "🔐 Verifying public download URL, SHA256, Apple Developer ID signing, and notarization for v$CASK_VERSION..."
DMG_FILE="$WORK_DIR/FluxMarkdown.dmg"
echo "   Downloading public release DMG: $CASK_URL"
curl -fsSL "$CASK_URL" -o "$DMG_FILE"
DOWNLOADED_SHA=$(shasum -a 256 "$DMG_FILE" | awk '{print $1}')
if [ "$DOWNLOADED_SHA" != "$CASK_SHA256" ]; then
    echo "❌ Error: Downloaded DMG SHA256 ($DOWNLOADED_SHA) does not match cask ($CASK_SHA256)." >&2
    exit 1
fi
if [ -f "$LOCAL_DMG_PATH" ]; then
    LOCAL_SHA=$(shasum -a 256 "$LOCAL_DMG_PATH" | awk '{print $1}')
    if [ "$LOCAL_SHA" != "$CASK_SHA256" ]; then
        echo "⚠️  Note: Local DMG differs from public release DMG; continuing with verified public DMG." >&2
    fi
fi

MOUNT_DIR=$(mktemp -d)
hdiutil attach "$DMG_FILE" -mountpoint "$MOUNT_DIR" -nobrowse -readonly -quiet
APP_PATH="$MOUNT_DIR/FluxMarkdown.app"
if [ ! -d "$APP_PATH" ]; then
    echo "❌ Error: FluxMarkdown.app not found inside $DMG_FILE" >&2
    exit 1
fi

CODESIGN_INFO=$(codesign -dvv "$APP_PATH" 2>&1 || true)
if echo "$CODESIGN_INFO" | grep -q "Signature=adhoc" || ! echo "$CODESIGN_INFO" | grep -q "Authority=Developer ID Application:"; then
    echo "❌ Error: FluxMarkdown v$CASK_VERSION is NOT signed with an Apple Developer ID Application certificate." >&2
    echo "   Official Homebrew/homebrew-cask CI rejects unsigned/ad-hoc signed apps (see Homebrew/homebrew-cask#259976)." >&2
    echo "   See docs/release/HOMEBREW_SUBMISSION.md; use the personal tap until releases are Developer ID signed and notarized:" >&2
    echo "     brew install --cask xykong/tap/flux-markdown" >&2
    exit 1
fi

if ! spctl -a -vvv -t exec "$APP_PATH" >/dev/null 2>&1; then
    echo "❌ Error: FluxMarkdown.app failed macOS Gatekeeper (spctl) assessment." >&2
    echo "   Ensure the release is Developer ID signed and notarized before submitting to Homebrew/homebrew-cask." >&2
    exit 1
fi

if ! xcrun stapler validate "$APP_PATH" >/dev/null 2>&1 && ! xcrun stapler validate "$DMG_FILE" >/dev/null 2>&1; then
    echo "❌ Error: Neither FluxMarkdown.app nor FluxMarkdown.dmg has a valid stapled notarization ticket." >&2
    echo "   Notarize and staple the release before submitting to Homebrew/homebrew-cask." >&2
    exit 1
fi

hdiutil detach "$MOUNT_DIR" -quiet
rmdir "$MOUNT_DIR"
MOUNT_DIR=""
echo "✅ Developer ID signature, Gatekeeper, and notarization ticket verified"

if [ "$CHECK_ONLY" -eq 1 ]; then
    echo ""
    echo "✅ Preflight checks passed for flux-markdown v$CASK_VERSION (--check-only)."
    exit 0
fi

GITHUB_USER=$(gh api user --jq '.login' 2>/dev/null || echo "")

if [ -z "$GITHUB_USER" ]; then
    echo "❌ Error: gh CLI not authenticated. Run: gh auth login" >&2
    exit 1
fi

echo ""
echo "🍺 Preparing to submit flux-markdown v$VERSION to Homebrew/homebrew-cask"
echo "   GitHub user: $GITHUB_USER"
echo ""

if ! gh repo view "$GITHUB_USER/homebrew-cask" &>/dev/null 2>&1; then
    echo "🔀 Forking Homebrew/homebrew-cask (this takes a moment)..."
    gh repo fork Homebrew/homebrew-cask --clone=false
    sleep 5
fi

echo "📥 Cloning your fork..."
gh repo clone "$GITHUB_USER/homebrew-cask" "$WORK_DIR/homebrew-cask"
cd "$WORK_DIR/homebrew-cask"

git remote add upstream https://github.com/Homebrew/homebrew-cask.git 2>/dev/null || true
git fetch upstream
git checkout master
git merge upstream/master

BRANCH="add-flux-markdown-${VERSION}"
git checkout -b "$BRANCH"

mkdir -p Casks/f
cp "$FROZEN_CASK" "Casks/f/flux-markdown.rb"

echo ""
echo "📄 Cask to be submitted:"
echo "─────────────────────────────────"
cat Casks/f/flux-markdown.rb
echo "─────────────────────────────────"
echo ""

brew style Casks/f/flux-markdown.rb
echo "✅ Final style check passed"
brew audit --cask --new --online Casks/f/flux-markdown.rb
echo "✅ Online cask audit passed"
echo ""

INSTALL_CHECK_MARK=" "
if [ "${HOMEBREW_INSTALL_VERIFIED:-0}" = "1" ]; then
    INSTALL_CHECK_MARK="x"
fi

git add Casks/f/flux-markdown.rb
git commit -m "Add flux-markdown"

git push origin "$BRANCH"

echo ""
echo "🚀 Creating PR to Homebrew/homebrew-cask..."

PR_URL=$(gh pr create \
    --repo Homebrew/homebrew-cask \
    --title "Add flux-markdown" \
    --body "## flux-markdown

- **Name:** FluxMarkdown
- **Homepage:** https://github.com/xykong/flux-markdown
- **Desc:** Markdown previews in Finder QuickLook with diagrams and math
- **License:** GPL-3.0

**Checklist:**
- [x] I have read the [contribution guidelines](https://github.com/Homebrew/homebrew-cask/blob/master/CONTRIBUTING.md)
- [x] Release bundle is signed with Apple Developer ID and notarized (\`codesign\`, \`spctl\`, and \`xcrun stapler validate\` verified)
- [x] \`brew style Casks/f/flux-markdown.rb\` passes
- [x] \`brew audit --cask --new --online Casks/f/flux-markdown.rb\` passes
- [${INSTALL_CHECK_MARK}] Verified install works cleanly on macOS

**About:**
FluxMarkdown is a native macOS Markdown Quick Look extension and standalone document viewer supporting GitHub Flavored Markdown, Mermaid, Graphviz, Vega-Lite, Typst, MathJax/KaTeX math, syntax highlighting, table of contents, and PDF/HTML export.")

echo ""
echo "🎉 PR created: $PR_URL"
echo ""
echo "📝 Temp work dir: $WORK_DIR/homebrew-cask"
echo "   Cleanup: rm -rf $WORK_DIR"
