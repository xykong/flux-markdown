#!/bin/bash
# Isolated Simple Update-Check Fixture
# Copies an existing FluxMarkdown.app into a disposable directory and lowers ONLY the copy's version.
# NEVER mutates /Applications/FluxMarkdown.app in place.
set -euo pipefail

SOURCE_APP="${1:-/Applications/FluxMarkdown.app}"
TEST_VERSION="${2:-1.6.90}"
TEST_BUILD="${3:-90}"

if [ ! -d "$SOURCE_APP" ] || [ ! -f "$SOURCE_APP/Contents/Info.plist" ]; then
    echo "❌ Application bundle not found: $SOURCE_APP" >&2
    exit 2
fi

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$BUNDLE_ID" != "com.xykong.Markdown" ]; then
    echo "❌ Expected FluxMarkdown bundle identifier (got: '$BUNDLE_ID')" >&2
    exit 2
fi

WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-simple-update-test.XXXXXX")
SUCCESS=0
cleanup() {
    local code=$?
    if [ "$SUCCESS" -ne 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    exit "$code"
}
trap cleanup EXIT

COPY_APP="$WORK_DIR/FluxMarkdown-check-only.app"
/usr/bin/ditto "$SOURCE_APP" "$COPY_APP"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $TEST_VERSION" "$COPY_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $TEST_BUILD" "$COPY_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$COPY_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$COPY_APP"

SUCCESS=1
echo "✅ Disposable update-check fixture prepared (original $SOURCE_APP untouched)."
echo "⚠️  ACCOUNT ISOLATION WARNING (B7-36): Launching this copy uses CFBundleIdentifier=com.xykong.Markdown"
echo "   and shares user defaults, Sparkle caches, and launchd job labels with the installed app."
echo "   Only launch inside a dedicated test macOS user account or snapshot VM."
echo "   Copy path:    $COPY_APP"
echo "   Copy version: $TEST_VERSION (build $TEST_BUILD)"
echo ""
echo "🧪 Launch the disposable copy (inside an isolated test account / VM only):"
echo "   open '$COPY_APP'"
echo ""
echo "🗑️  Cleanup when finished:"
echo "   rm -rf '$WORK_DIR'"
