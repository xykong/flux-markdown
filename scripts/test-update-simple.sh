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
# B29-29 & B30-31: Compare arbitrary-length decimal build strings after normalizing leading zeros
# so zero-padded builds (`08`, `010`) work AND overflowing 64-bit values (`18446744073709551616`)
# can NEVER wrap to 0 in Bash integer arithmetic and pass as a downgrade!
normalize_decimal() {
    local s="$1"
    while [[ "$s" == 0?* ]]; do
        s="${s#0}"
    done
    printf '%s' "$s"
}

decimal_lt() {
    local a="$1" b="$2"
    if [ "${#a}" -ne "${#b}" ]; then
        [ "${#a}" -lt "${#b}" ]
        return
    fi
    [[ "$a" < "$b" ]]
}

decimal_decrement() {
    local s="$1"
    local len="${#s}"
    local out="" borrow=1 i d
    for ((i = len - 1; i >= 0; i--)); do
        d="${s:i:1}"
        if [ "$borrow" -eq 1 ]; then
            if [ "$d" -eq 0 ]; then
                out="9${out}"
            else
                out="$((d - 1))${out}"
                borrow=0
            fi
        else
            out="${d}${out}"
        fi
    done
    normalize_decimal "$out"
}

ORIG_BUILD_NORM=$(normalize_decimal "$ORIG_BUILD")
if [ "$ORIG_BUILD_NORM" = "0" ]; then
    echo "❌ Cannot construct a strictly lower build below CFBundleVersion=$ORIG_BUILD." >&2
    exit 1
fi

if [ -n "$TEST_BUILD_ARG" ]; then
    TEST_BUILD="$TEST_BUILD_ARG"
else
    TEST_BUILD=$(decimal_decrement "$ORIG_BUILD_NORM")
fi
if ! [[ "$TEST_BUILD" =~ ^[0-9]+$ ]]; then
    echo "❌ Invalid test build number '$TEST_BUILD' (expected non-negative integer)." >&2
    exit 2
fi
TEST_BUILD_NORM=$(normalize_decimal "$TEST_BUILD")
if ! decimal_lt "$TEST_BUILD_NORM" "$ORIG_BUILD_NORM"; then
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
