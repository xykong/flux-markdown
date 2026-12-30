#!/bin/bash
# Local developer installer for FluxMarkdown.
# Builds (unless SKIP_BUILD=true), copies to FLUX_INSTALL_APPDIR (default /Applications),
# performs inside-out ad-hoc signing with scoped entitlements in development mode,
# and registers Quick Look without overriding the user's default Markdown editor.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$DIR/.."
cd "$PROJECT_ROOT"

CONFIGURATION="${1:-Release}"
SKIP_BUILD="${2:-false}"
INSTALL_MODE="${3:-development}"
EXPLICIT_APP_PATH="${4:-}"

APP_DIR="${FLUX_INSTALL_APPDIR:-/Applications}"
LSREGISTER_BIN="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
PLUGINKIT_BIN="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
DEFAULTS_BIN="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"

echo "════════════════════════════════════════════════════════════════"
echo "  🚀 Installing FluxMarkdown - $CONFIGURATION ($INSTALL_MODE)"
echo "════════════════════════════════════════════════════════════════"

# 1. Build unless already built
if [ "$SKIP_BUILD" = "false" ]; then
    echo "📦 Building application in $CONFIGURATION mode..."
    make app CONFIGURATION="$CONFIGURATION"
fi

# 2. Locate built application
APP_PATH="$EXPLICIT_APP_PATH"
if [ -z "$APP_PATH" ]; then
    for candidate in \
        "$PROJECT_ROOT/build/DerivedData-Debug/Build/Products/$CONFIGURATION/FluxMarkdown.app" \
        "$HOME"/Library/Developer/Xcode/DerivedData/FluxMarkdown-*/Build/Products/"$CONFIGURATION"/FluxMarkdown.app; do
        if [ -d "$candidate" ]; then
            if [ -z "$APP_PATH" ] || [ "$candidate" -nt "$APP_PATH" ]; then
                APP_PATH="$candidate"
            fi
        fi
    done
fi

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ] || [ ! -x "$APP_PATH/Contents/MacOS/FluxMarkdown" ]; then
    echo "❌ Error: Could not find built FluxMarkdown.app ($CONFIGURATION)." >&2
    exit 1
fi

echo "📋 Source:  $APP_PATH"
echo "📋 Target:  $APP_DIR/FluxMarkdown.app"

mkdir -p "$APP_DIR"
INSTALLED_APP_PATH="$(cd "$APP_DIR" && pwd)/FluxMarkdown.app"

WORK_DIR="$(mktemp -d "$APP_DIR/.flux-dev-install.XXXXXX")"
TEMP_QUICKLOOK_ENTITLEMENTS=""
ACK_FILE=""
cleanup() {
    rm -rf "$WORK_DIR"
    [ -n "$TEMP_QUICKLOOK_ENTITLEMENTS" ] && rm -f "$TEMP_QUICKLOOK_ENTITLEMENTS"
    [ -n "$ACK_FILE" ] && rm -f "$ACK_FILE"
}
trap cleanup EXIT

STAGED_APP="$WORK_DIR/FluxMarkdown.app"
/usr/bin/ditto "$APP_PATH" "$STAGED_APP"

if [ "$INSTALL_MODE" = "development" ]; then
    APP_ENTITLEMENTS="$PROJECT_ROOT/Sources/Markdown/Markdown.entitlements"
    QUICKLOOK_ENTITLEMENTS="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreview.entitlements"
    SEARCH_LAUNCHER_ENTITLEMENTS="$PROJECT_ROOT/Sources/SearchLauncher/SearchLauncher.entitlements"

    QUICKLOOK_EXTENSION_PATH="$STAGED_APP/Contents/PlugIns/MarkdownPreview.appex"
    SEARCH_LAUNCHER_PATH="$QUICKLOOK_EXTENSION_PATH/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"

    BASE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$STAGED_APP/Contents/Info.plist")"
    DISPLAY_VERSION="${BASE_VERSION}-dev-$(date '+%Y%m%d-%H%M%S')"
    echo "📋 Development display version: $DISPLAY_VERSION"
    /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$STAGED_APP/Contents/Info.plist" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$STAGED_APP/Contents/Info.plist"

    EXTENSION_INFO_PLIST="$QUICKLOOK_EXTENSION_PATH/Contents/Info.plist"
    if [ -f "$EXTENSION_INFO_PLIST" ]; then
        /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST" 2>/dev/null || \
            /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST"
    fi

    echo "🔏 Re-signing development bundle inside-out..."
    TEMP_QUICKLOOK_ENTITLEMENTS="$(mktemp "$WORK_DIR/ql-entitlements.XXXXXX.plist")"
    /usr/bin/sed "s|\$HOME|$HOME|g" "$QUICKLOOK_ENTITLEMENTS" > "$TEMP_QUICKLOOK_ENTITLEMENTS"

    if [ -d "$SEARCH_LAUNCHER_PATH" ]; then
        /usr/bin/codesign --force --sign - --entitlements "$SEARCH_LAUNCHER_ENTITLEMENTS" "$SEARCH_LAUNCHER_PATH"
    fi
    if [ -d "$QUICKLOOK_EXTENSION_PATH" ]; then
        /usr/bin/codesign --force --sign - --entitlements "$TEMP_QUICKLOOK_ENTITLEMENTS" "$QUICKLOOK_EXTENSION_PATH"
    fi
    /usr/bin/codesign --force --sign - --entitlements "$APP_ENTITLEMENTS" "$STAGED_APP"
fi

# Atomic swap into target directory
if [ -e "$INSTALLED_APP_PATH" ] || [ -L "$INSTALLED_APP_PATH" ]; then
    mv "$INSTALLED_APP_PATH" "$WORK_DIR/previous.app"
fi
mv "$STAGED_APP" "$INSTALLED_APP_PATH"

if [ "$INSTALL_MODE" = "development" ]; then
    /usr/bin/codesign --verify --strict --deep "$INSTALLED_APP_PATH"
fi

echo "🔓 Clearing quarantine attribute..."
/usr/bin/xattr -cr "$INSTALLED_APP_PATH" >/dev/null 2>&1 || true

echo "🔧 Registering with LaunchServices & Quick Look..."
"$LSREGISTER_BIN" -f "$INSTALLED_APP_PATH" >/dev/null 2>&1 || true
qlmanage -r >/dev/null 2>&1 || true
"$PLUGINKIT_BIN" -e use -i com.xykong.Markdown.QuickLook >/dev/null 2>&1 || true

# Promote FluxMarkdown to the front of Quick Look displayOrder if the user hasn't customized it.
if "$DEFAULTS_BIN" domains 2>/dev/null | tr ',' '\n' | grep -Fq 'com.apple.preferences.extensions.QuickLook'; then
    "$DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array "com.xykong.Markdown.QuickLook" >/dev/null 2>&1 || true
fi

# Perform background registration handshake via `open` so macOS registers the nested appex cleanly.
ACK_TOKEN="flux-reg-$(date +%s)-$$"
ACK_FILE="$(mktemp "$WORK_DIR/register-ack.XXXXXX")"
if open -W -n -g --stdout "$ACK_FILE" --env "FLUX_REGISTER_ONLY_ACK_TOKEN=$ACK_TOKEN" "$INSTALLED_APP_PATH" --args --register-only >/dev/null 2>&1; then
    grep -Fq "flux_register_only_ack=$ACK_TOKEN" "$ACK_FILE" || true
fi

echo "✅ FluxMarkdown installed at $INSTALLED_APP_PATH"
