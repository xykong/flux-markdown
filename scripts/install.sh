#!/bin/bash

# Markdown QuickLook Installation Script
set -euo pipefail

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$DIR/.."
cd "$PROJECT_ROOT"

CONFIGURATION=${1:-Release}
SKIP_BUILD=${2:-false}
INSTALL_MODE=${3:-development}
EXPLICIT_APP_PATH=${4:-${APP_PATH:-}}

TEMP_QUICKLOOK_ENTITLEMENTS=""
STAGE_DIR=""
SWIFT_TMP_DIR=""
TARGET_APP="/Applications/FluxMarkdown.app"
SWAPPED=false

cleanup() {
    local status=$?
    trap - EXIT
    if [ -n "$TEMP_QUICKLOOK_ENTITLEMENTS" ] && [ -f "$TEMP_QUICKLOOK_ENTITLEMENTS" ]; then
        rm -f "$TEMP_QUICKLOOK_ENTITLEMENTS"
    fi
    if [ -n "$SWIFT_TMP_DIR" ] && [ -d "$SWIFT_TMP_DIR" ]; then
        rm -rf "$SWIFT_TMP_DIR"
    fi
    if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        if [ "$status" -ne 0 ] && { [ "$SWAPPED" = true ] || [ -e "$STAGE_DIR/previous.app" ]; }; then
            rm -rf "$TARGET_APP"
            if [ -e "$STAGE_DIR/previous.app" ]; then
                if mv "$STAGE_DIR/previous.app" "$TARGET_APP"; then
                    echo "⚠️  Installation failed; previous /Applications/FluxMarkdown.app restored." >&2
                else
                    echo "❌ Installation failed and automatic restore failed; previous app preserved at $STAGE_DIR/previous.app" >&2
                    exit "$status"
                fi
            fi
        fi
        rm -rf "$STAGE_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT

echo "════════════════════════════════════════════════════════════════"
echo "  🚀 Installing Markdown QuickLook - $CONFIGURATION Configuration"
echo "════════════════════════════════════════════════════════════════"
echo ""

# 1. Build the app (skip if already built by make debug)
if [ "$SKIP_BUILD" = "false" ]; then
    echo "📦 Building application in $CONFIGURATION mode..."
    make app CONFIGURATION="$CONFIGURATION"
else
    echo "📦 Skipping build (already completed)..."
fi

# 2. Locate the built application for THIS checkout via Xcode build settings (never glob unrelated checkouts)
echo "🔍 Locating built application..."
APP_PATH="$EXPLICIT_APP_PATH"
if [ -z "$APP_PATH" ]; then
    APP_PATH="$(xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration "$CONFIGURATION" -showBuildSettings -json 2>/dev/null | python3 -c 'import json,sys; s=next(x["buildSettings"] for x in json.load(sys.stdin) if x["target"]=="Markdown"); print(s["TARGET_BUILD_DIR"]+"/"+s["FULL_PRODUCT_NAME"])')"
fi

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "❌ Error: Could not find built application at expected build path: ${APP_PATH:-<empty>}" >&2
    echo "   Please check if the build succeeded." >&2
    exit 1
fi

# Validate required nested components exist before touching /Applications
[ -x "$APP_PATH/Contents/MacOS/FluxMarkdown" ] || { echo "❌ Missing host binary in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex" ] || { echo "❌ Missing MarkdownPreview.appex in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc" ] || { echo "❌ Missing FluxMarkdownSearchLauncher.xpc in $APP_PATH" >&2; exit 1; }

echo "📋 Found app at: $APP_PATH"
echo "📋 Configuration: $CONFIGURATION"
echo "📋 Staging bundle on target volume before replacing existing installation..."

STAGE_DIR=$(umask 077 && mktemp -d "/Applications/.flux-dev-install.XXXXXX")
INSTALLED_APP_PATH="$STAGE_DIR/FluxMarkdown.app"
/usr/bin/ditto "$APP_PATH" "$INSTALLED_APP_PATH"

if [ "$INSTALL_MODE" = "development" ]; then
    APP_ENTITLEMENTS="$PROJECT_ROOT/Sources/Markdown/Markdown.entitlements"
    QUICKLOOK_EXTENSION_PATH="$INSTALLED_APP_PATH/Contents/PlugIns/MarkdownPreview.appex"
    QUICKLOOK_ENTITLEMENTS="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreview.entitlements"

    BASE_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED_APP_PATH/Contents/Info.plist")
    DISPLAY_VERSION="${BASE_VERSION}-dev-$(date '+%Y%m%d-%H%M%S')"
    echo "📋 Development display version: $DISPLAY_VERSION"
    /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$INSTALLED_APP_PATH/Contents/Info.plist" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$INSTALLED_APP_PATH/Contents/Info.plist"

    EXTENSION_INFO_PLIST="$INSTALLED_APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist"
    if [ -f "$EXTENSION_INFO_PLIST" ]; then
        /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST" 2>/dev/null || \
            /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST"
    fi

    echo "🔏 Re-signing staged development install..."
    TEMP_QUICKLOOK_ENTITLEMENTS=$(mktemp)
    /usr/bin/sed "s|\$HOME|$HOME|g" "$QUICKLOOK_ENTITLEMENTS" > "$TEMP_QUICKLOOK_ENTITLEMENTS"
    SEARCH_LAUNCHER_PATH="$QUICKLOOK_EXTENSION_PATH/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
    SEARCH_LAUNCHER_ENTITLEMENTS="$PROJECT_ROOT/Sources/SearchLauncher/SearchLauncher.entitlements"
    [ -d "$SEARCH_LAUNCHER_PATH" ] || { echo "❌ Missing SearchLauncher XPC inside staged bundle" >&2; exit 1; }
    [ -d "$QUICKLOOK_EXTENSION_PATH" ] || { echo "❌ Missing MarkdownPreview.appex inside staged bundle" >&2; exit 1; }
    /usr/bin/codesign --force --sign - --entitlements "$SEARCH_LAUNCHER_ENTITLEMENTS" "$SEARCH_LAUNCHER_PATH"
    /usr/bin/codesign --force --sign - --entitlements "$TEMP_QUICKLOOK_ENTITLEMENTS" "$QUICKLOOK_EXTENSION_PATH"
    /usr/bin/codesign --force --sign - --entitlements "$APP_ENTITLEMENTS" "$INSTALLED_APP_PATH"
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$INSTALLED_APP_PATH"
else
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$INSTALLED_APP_PATH"
fi

# 3. Remove quarantine attribute on staged bundle, then swap atomically with backup
echo "🔓 Removing quarantine attribute and swapping into /Applications..."
/usr/bin/xattr -cr "$INSTALLED_APP_PATH"
if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
    mv "$TARGET_APP" "$STAGE_DIR/previous.app"
fi
SWAPPED=true
mv "$INSTALLED_APP_PATH" "$TARGET_APP"

# 4. Register with LaunchServices
echo "🔧 Registering with system..."
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET_APP"

# 5. Reset QuickLook cache (before launching app)
echo "🔄 Resetting QuickLook cache..."
qlmanage -r

# 5a. Enable QuickLook extension (required on macOS Ventura+)
echo "🔌 Enabling QuickLook extension..."
pluginkit -e use -i com.xykong.Markdown.QuickLook

# 5b. Ensure FluxMarkdown is FIRST in the QuickLook extension display order (even if already present later in the list).
echo "📋 Setting QuickLook extension priority..."
PRIORITY_OK=false
if python3 - <<'PY'
import plistlib, subprocess, sys
domain = "com.apple.preferences.extensions.QuickLook"
target = "com.xykong.Markdown.QuickLook"
res = subprocess.run(["defaults", "export", domain, "-"], capture_output=True)
data = plistlib.loads(res.stdout) if res.returncode == 0 and res.stdout else {}
current = data.get("displayOrder")
order = [item for item in (current if isinstance(current, list) else []) if isinstance(item, str) and item != target]
new_order = [target] + order
subprocess.run(["defaults", "write", domain, "displayOrder", "-array", *new_order], check=True)
subprocess.run(["defaults", "write", domain, "userHasOrdered", "-bool", "true"], check=True)
verify = subprocess.run(["defaults", "export", domain, "-"], capture_output=True, check=True)
updated = plistlib.loads(verify.stdout).get("displayOrder")
if not isinstance(updated, list) or not updated or updated[0] != target:
    sys.exit("displayOrder verification failed")
PY
then
    PRIORITY_OK=true
else
    echo "   ⚠️  Failed to verify QuickLook displayOrder priority." >&2
fi
qlmanage -r cache

# 6. Launch app once to complete system registration
echo "🚀 Launching application to complete registration..."
open -g "$TARGET_APP" --args --register-only
sleep 2

# 7. Set as default handler for .md files (isolated private temp dir if falling back to Swift)
echo "🔗 Setting as default handler for Markdown files..."
BUNDLE_ID="com.xykong.Markdown"
DEFAULT_HANDLER_OK=true

if command -v duti >/dev/null 2>&1; then
    echo "   Using duti to set default associations..."
    for uti in net.daringfireball.markdown .md .markdown .mdown; do
        if ! duti -s "$BUNDLE_ID" "$uti" all; then
            echo "   ⚠️  duti failed for $uti" >&2
            DEFAULT_HANDLER_OK=false
        fi
    done
    if [ "$DEFAULT_HANDLER_OK" = true ]; then
        echo "   ✓ Default associations set via duti"
    fi
else
    echo "   Using Swift LaunchServices API (duti not available)..."
    SWIFT_TMP_DIR=$(umask 077 && mktemp -d)
    SWIFT_HELPER="$SWIFT_TMP_DIR/set_default_handler.swift"
    cat << 'EOF' > "$SWIFT_HELPER"
import Foundation
import CoreServices

func setDefaultHandler(bundleId: String, contentType: String) -> Bool {
    let cfBundleId = bundleId as CFString
    let cfContentType = contentType as CFString
    let result = LSSetDefaultRoleHandlerForContentType(cfContentType, LSRolesMask.all, cfBundleId)
    return result == noErr
}

let bundleId = "com.xykong.Markdown"
let types = ["net.daringfireball.markdown", "public.markdown"]

var allSuccess = true
for type in types {
    if setDefaultHandler(bundleId: bundleId, contentType: type) {
        print("   ✓ Set handler for \(type)")
    } else {
        print("   ⚠ Failed for \(type)")
        allSuccess = false
    }
}
exit(allSuccess ? 0 : 1)
EOF
    if ! swift "$SWIFT_HELPER"; then
        DEFAULT_HANDLER_OK=false
        echo "   ⚠️  Automatic default app setting failed." >&2
        echo "   📝 You can set it manually or install duti: brew install duti" >&2
    fi
fi

echo ""
echo "════════════════════════════════════════════════════════════════"
echo "  ✅ Installation Complete - $CONFIGURATION Configuration"
echo "════════════════════════════════════════════════════════════════"
echo ""
echo "📋 What was done:"
echo "   ✓ Application staged, verified, and installed to /Applications"
echo "   ✓ Quarantine attribute removed (xattr -cr)"
echo "   ✓ Registered with system LaunchServices"
echo "   ✓ QuickLook extension enabled (pluginkit)"
if [ "$PRIORITY_OK" = true ]; then
    echo "   ✓ QuickLook extension prioritized first in displayOrder"
else
    echo "   ⚠ QuickLook extension displayOrder could not be confirmed"
fi
echo "   ✓ QuickLook cache reset"
echo "   ✓ Launched once to complete registration"
if [ "$DEFAULT_HANDLER_OK" = true ]; then
    echo "   ✓ Set as default handler for .md files"
else
    echo "   ⚠ Default handler for .md files was NOT fully applied (see warnings above)"
fi
echo ""
echo "🧪 Test the installation:"
echo "   qlmanage -p Tests/fixtures/feature-validation.md"
echo "   Or press Space on any .md file in Finder"
echo ""
