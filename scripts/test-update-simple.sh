#!/bin/bash
# Isolated Simple Update-Check Fixture
# Copies an existing FluxMarkdown.app into a disposable directory and lowers ONLY the copy's version.
# NEVER mutates /Applications/FluxMarkdown.app in place.
set -euo pipefail

SOURCE_APP="${1:-/Applications/FluxMarkdown.app}"
TEST_VERSION_ARG="${2:-}"
TEST_BUILD_ARG="${3:-}"

if [ ! -d "$SOURCE_APP" ] || [ ! -f "$SOURCE_APP/Contents/Info.plist" ]; then
    echo "❌ Application bundle not found: $SOURCE_APP" >&2
    exit 2
fi

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$BUNDLE_ID" != "com.xykong.Markdown" ]; then
    echo "❌ Expected FluxMarkdown bundle identifier (got: '$BUNDLE_ID')" >&2
    exit 2
fi

# Read and validate original version/build so the disposable copy is ALWAYS a strict downgrade (B8-26).
ORIG_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
ORIG_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
if ! [[ "$ORIG_BUILD" =~ ^[0-9]+$ ]]; then
    echo "❌ Invalid original CFBundleVersion in source app: '$ORIG_BUILD'" >&2
    exit 1
fi
# B29-29: Force base-10 conversion with `10#` so zero-padded decimal builds like `08` or `010`
# never fail or miscompute as octal in Bash arithmetic!
ORIG_BUILD_DEC=$((10#$ORIG_BUILD))
if [ "$ORIG_BUILD_DEC" -le 0 ]; then
    echo "❌ Cannot construct a strictly lower build below CFBundleVersion=$ORIG_BUILD." >&2
    exit 1
fi

if [ -n "$TEST_BUILD_ARG" ]; then
    TEST_BUILD="$TEST_BUILD_ARG"
else
    TEST_BUILD=$((ORIG_BUILD_DEC - 1))
fi
if ! [[ "$TEST_BUILD" =~ ^[0-9]+$ ]]; then
    echo "❌ Invalid test build number '$TEST_BUILD' (expected non-negative integer)." >&2
    exit 2
fi
TEST_BUILD_DEC=$((10#$TEST_BUILD))
if [ "$TEST_BUILD_DEC" -ge "$ORIG_BUILD_DEC" ]; then
    echo "❌ Test build ($TEST_BUILD) must be strictly lower than source app build ($ORIG_BUILD)." >&2
    exit 2
fi

if [ -n "$TEST_VERSION_ARG" ]; then
    TEST_VERSION="$TEST_VERSION_ARG"
else
    TEST_VERSION="0.0.${TEST_BUILD}"
fi
if ! [[ "$TEST_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    echo "❌ Invalid test version '$TEST_VERSION' (expected X.Y.Z)." >&2
    exit 2
fi
if [ "${BASH_REMATCH[3]}" != "$TEST_BUILD" ]; then
    echo "❌ Test version third component (${BASH_REMATCH[3]}) must match test build ($TEST_BUILD)." >&2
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

# Read back both modified plist keys before signing (B8-26).
READBACK_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$COPY_APP/Contents/Info.plist" 2>/dev/null || true)
READBACK_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$COPY_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$READBACK_VERSION" != "$TEST_VERSION" ] || [ "$READBACK_BUILD" != "$TEST_BUILD" ]; then
    echo "❌ Info.plist readback mismatch (expected $TEST_VERSION/$TEST_BUILD, got $READBACK_VERSION/$READBACK_BUILD)." >&2
    exit 1
fi

/usr/bin/codesign --force --deep --sign - "$COPY_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$COPY_APP"

SUCCESS=1
echo "✅ Disposable update-check fixture prepared (original $SOURCE_APP v$ORIG_VERSION build $ORIG_BUILD untouched)."
echo "⚠️  ACCOUNT ISOLATION WARNING (B7-36): Launching this copy uses CFBundleIdentifier=com.xykong.Markdown"
echo "   and shares user defaults, Sparkle caches, and launchd job labels with the installed app."
echo "   Only launch inside a dedicated test macOS user account or snapshot VM."
echo "   Copy path:    $COPY_APP"
echo "   Copy version: $TEST_VERSION (build $TEST_BUILD, downgraded from $ORIG_BUILD)"
echo ""
echo "🧪 Launch the disposable copy (inside an isolated test account / VM only):"
printf '   open %q\n' "$COPY_APP"
echo ""
echo "🗑️  Cleanup when finished:"
printf '   rm -rf %q\n' "$WORK_DIR"
