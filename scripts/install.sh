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

APP_DIR="${FLUX_INSTALL_APPDIR:-/Applications}"
DEFAULTS_BIN="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"
LSREGISTER_BIN="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
PLUGINKIT_BIN="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
LOCK_TIMEOUT="${FLUX_INSTALL_LOCK_TIMEOUT:-60}"

TEMP_QUICKLOOK_ENTITLEMENTS=""
STAGE_DIR=""
SWIFT_TMP_DIR=""
LOCK_FILE="$APP_DIR/.flux-install.flock"
LOCK_ACQUIRED=false
TARGET_APP="$APP_DIR/FluxMarkdown.app"
STAGED_OBJECT_ID=""
PLACED=false
QL_PREFS_SNAPSHOT=""
QL_PREFS_MODIFIED=false

# OS-managed exclusive flock(2) on inherited FD 9 (shared with install-flux-markdown.sh).
acquire_install_lock() {
    mkdir -p "$APP_DIR"
    if [ -L "$LOCK_FILE" ] || [ -d "$LOCK_FILE" ]; then
        echo "❌ Refusing unsafe installer lock path: $LOCK_FILE" >&2
        return 1
    fi
    exec 9<>"$LOCK_FILE"
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=time,sleep -e '
        my $timeout = shift @ARGV;
        open(my $fh, "+<&=", 9) or die "fdopen 9 failed: $!\n";
        my $deadline = time() + $timeout;
        while (1) {
            exit 0 if flock($fh, LOCK_EX | LOCK_NB);
            exit 11 if time() >= $deadline;
            sleep 0.1;
        }
    ' "$LOCK_TIMEOUT"; then
        exec 9>&- 2>/dev/null || true
        echo "❌ Timed out waiting for concurrent installer lock: $LOCK_FILE" >&2
        return 1
    fi
    LOCK_ACQUIRED=true
    return 0
}

release_install_lock() {
    if [ "$LOCK_ACQUIRED" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
        LOCK_ACQUIRED=false
    fi
}

snapshot_ql_keys() {
    local out_json="$1"
    python3 - "$DEFAULTS_BIN" "$out_json" <<'PY'
from __future__ import annotations

import json, plistlib, subprocess, sys
from pathlib import Path

defaults_bin, out_path = sys.argv[1:3]
domain = "com.apple.preferences.extensions.QuickLook"
res = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True)

if res.returncode == 0:
    if not res.stdout:
        sys.stderr.write("❌ Quick Look preferences export succeeded with empty output.\n")
        raise SystemExit(1)
    try:
        data = plistlib.loads(res.stdout)
    except Exception as exc:
        sys.stderr.write(f"❌ Failed to parse exported Quick Look preferences: {exc}\n")
        raise SystemExit(1)
    if not isinstance(data, dict):
        sys.stderr.write("❌ Exported Quick Look preferences root is not a dictionary.\n")
        raise SystemExit(1)
    snapshot = {
        "state": "ok",
        "hasDisplayOrder": "displayOrder" in data,
        "displayOrder": data.get("displayOrder") if isinstance(data.get("displayOrder"), list) else None,
        "hasUserHasOrdered": "userHasOrdered" in data,
        "userHasOrdered": data.get("userHasOrdered") if isinstance(data.get("userHasOrdered"), bool) else None,
    }
    Path(out_path).write_text(json.dumps(snapshot), encoding="utf-8")
    raise SystemExit(0)

err_text = (res.stderr.decode("utf-8", "replace") + "\n" + res.stdout.decode("utf-8", "replace")).strip()
if "does not exist" in err_text.lower():
    dom = subprocess.run([defaults_bin, "domains"], capture_output=True, text=True)
    if dom.returncode == 0:
        listed = {item.strip() for item in dom.stdout.split(",") if item.strip()}
        if domain not in listed:
            snapshot = {
                "state": "absent",
                "hasDisplayOrder": False,
                "displayOrder": None,
                "hasUserHasOrdered": False,
                "userHasOrdered": None,
            }
            Path(out_path).write_text(json.dumps(snapshot), encoding="utf-8")
            raise SystemExit(0)

sys.stderr.write(f"❌ Failed to snapshot Quick Look preferences ({domain}): {err_text or f'exit {res.returncode}'}\n")
raise SystemExit(1)
PY
}

restore_ql_keys() {
    local snap_json="$1"
    python3 - "$DEFAULTS_BIN" "$snap_json" <<'PY'
from __future__ import annotations

import json, subprocess, sys
from pathlib import Path

defaults_bin, snap_path = sys.argv[1:3]
domain = "com.apple.preferences.extensions.QuickLook"
snap = json.loads(Path(snap_path).read_text(encoding="utf-8"))
if snap.get("state") not in ("ok", "absent"):
    sys.stderr.write("⚠️  Quick Look preference rollback refused: initial snapshot was incomplete.\n")
    raise SystemExit(1)

errors = []

if snap.get("hasDisplayOrder") and isinstance(snap.get("displayOrder"), list):
    items = [x for x in snap["displayOrder"] if isinstance(x, str)]
    r = subprocess.run([defaults_bin, "write", domain, "displayOrder", "-array", *items], capture_output=True, text=True)
    if r.returncode != 0:
        errors.append(f"displayOrder restore failed: {r.stderr.strip()}")
elif not snap.get("hasDisplayOrder"):
    r = subprocess.run([defaults_bin, "delete", domain, "displayOrder"], capture_output=True, text=True)
    if r.returncode != 0 and "does not exist" not in (r.stderr + r.stdout).lower():
        errors.append(f"displayOrder delete failed: {r.stderr.strip()}")

if snap.get("hasUserHasOrdered") and isinstance(snap.get("userHasOrdered"), bool):
    val = "true" if snap["userHasOrdered"] else "false"
    r = subprocess.run([defaults_bin, "write", domain, "userHasOrdered", "-bool", val], capture_output=True, text=True)
    if r.returncode != 0:
        errors.append(f"userHasOrdered restore failed: {r.stderr.strip()}")
elif not snap.get("hasUserHasOrdered"):
    r = subprocess.run([defaults_bin, "delete", domain, "userHasOrdered"], capture_output=True, text=True)
    if r.returncode != 0 and "does not exist" not in (r.stderr + r.stdout).lower():
        errors.append(f"userHasOrdered delete failed: {r.stderr.strip()}")

if errors:
    sys.stderr.write("⚠️  Quick Look preference rollback warning: " + "; ".join(errors) + "\n")
    raise SystemExit(1)
PY
}

cleanup() {
    local status=$?
    trap - EXIT
    local keep_stage=false
    if [ -n "$TEMP_QUICKLOOK_ENTITLEMENTS" ] && [ -f "$TEMP_QUICKLOOK_ENTITLEMENTS" ]; then
        rm -f "$TEMP_QUICKLOOK_ENTITLEMENTS"
    fi
    if [ -n "$SWIFT_TMP_DIR" ] && [ -d "$SWIFT_TMP_DIR" ]; then
        rm -rf "$SWIFT_TMP_DIR"
    fi
    if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        if [ "$status" -ne 0 ]; then
            if [ "$PLACED" = true ] && { [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; }; then
                local current_id
                current_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                if [ -n "$STAGED_OBJECT_ID" ] && [ "$current_id" = "$STAGED_OBJECT_ID" ]; then
                    rm -rf "$TARGET_APP"
                else
                    keep_stage=true
                    echo "⚠️  $TARGET_APP ownership changed during rollback; leaving current target untouched and preserving backup at $STAGE_DIR/previous.app" >&2
                fi
            fi
            if [ "$keep_stage" = false ] && { [ -e "$STAGE_DIR/previous.app" ] || [ -L "$STAGE_DIR/previous.app" ]; }; then
                if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ]; then
                    if mv "$STAGE_DIR/previous.app" "$TARGET_APP"; then
                        echo "⚠️  Installation failed; previous $TARGET_APP restored." >&2
                    else
                        keep_stage=true
                        echo "❌ Installation failed and automatic restore failed; previous app preserved at $STAGE_DIR/previous.app" >&2
                    fi
                else
                    keep_stage=true
                    echo "⚠️  $TARGET_APP already exists; preserving previous app backup at $STAGE_DIR/previous.app" >&2
                fi
            fi
            if [ "$QL_PREFS_MODIFIED" = true ] && [ -n "$QL_PREFS_SNAPSHOT" ] && [ -f "$QL_PREFS_SNAPSHOT" ]; then
                if ! restore_ql_keys "$QL_PREFS_SNAPSHOT"; then
                    keep_stage=true
                    echo "⚠️  Quick Look preference rollback failed; snapshot preserved at $QL_PREFS_SNAPSHOT" >&2
                fi
            fi
        fi
        if [ "$keep_stage" = false ]; then
            rm -rf "$STAGE_DIR"
        fi
    fi
    release_install_lock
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

# Validate required nested components exist before touching target app directory
[ -x "$APP_PATH/Contents/MacOS/FluxMarkdown" ] || { echo "❌ Missing host binary in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex" ] || { echo "❌ Missing MarkdownPreview.appex in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc" ] || { echo "❌ Missing FluxMarkdownSearchLauncher.xpc in $APP_PATH" >&2; exit 1; }

echo "📋 Found app at: $APP_PATH"
echo "📋 Configuration: $CONFIGURATION"
echo "📋 Acquiring installer lock and staging bundle on target volume..."

acquire_install_lock
STAGE_DIR=$(umask 077 && mktemp -d "$APP_DIR/.flux-dev-install.XXXXXX")
QL_PREFS_SNAPSHOT="$STAGE_DIR/ql-prefs-snapshot.json"
# Resolve Quick Look preference snapshot errors BEFORE touching target app or preferences.
snapshot_ql_keys "$QL_PREFS_SNAPSHOT"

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

# 3. Remove quarantine attribute on staged bundle, record object identity, then swap atomically with backup
echo "🔓 Removing quarantine attribute and swapping into $APP_DIR..."
/usr/bin/xattr -cr "$INSTALLED_APP_PATH"
STAGED_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$INSTALLED_APP_PATH")
if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
    mv "$TARGET_APP" "$STAGE_DIR/previous.app"
fi
if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
    echo "❌ Target $TARGET_APP unexpectedly reappeared before placement; aborting." >&2
    exit 1
fi
mv "$INSTALLED_APP_PATH" "$TARGET_APP"
PLACED=true

# 4. Register with LaunchServices
echo "🔧 Registering with system..."
"$LSREGISTER_BIN" -f "$TARGET_APP"

# 5. Reset QuickLook cache (before launching app)
echo "🔄 Resetting QuickLook cache..."
qlmanage -r

# 5a. Enable QuickLook extension (required on macOS Ventura+)
echo "🔌 Enabling QuickLook extension..."
"$PLUGINKIT_BIN" -e use -i com.xykong.Markdown.QuickLook

# 5b. Ensure FluxMarkdown is FIRST in the QuickLook extension display order (even if already present later in the list).
echo "📋 Setting QuickLook extension priority..."
PRIORITY_OK=false
QL_PREFS_MODIFIED=true
if python3 - "$DEFAULTS_BIN" "$QL_PREFS_SNAPSHOT" <<'PY'
from __future__ import annotations

import json, plistlib, subprocess, sys
from pathlib import Path

defaults_bin, snap_path = sys.argv[1:3]
domain = "com.apple.preferences.extensions.QuickLook"
target = "com.xykong.Markdown.QuickLook"
snap = json.loads(Path(snap_path).read_text(encoding="utf-8"))
res = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True)
if res.returncode == 0 and res.stdout:
    data = plistlib.loads(res.stdout)
elif snap.get("state") == "absent":
    data = {}
else:
    sys.exit("Failed to read current Quick Look displayOrder before updating")
current = data.get("displayOrder")
order = [item for item in (current if isinstance(current, list) else []) if isinstance(item, str) and item != target]
new_order = [target] + order
subprocess.run([defaults_bin, "write", domain, "displayOrder", "-array", *new_order], check=True)
subprocess.run([defaults_bin, "write", domain, "userHasOrdered", "-bool", "true"], check=True)
verify = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True, check=True)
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
echo "   ✓ Application staged, verified, and installed to $TARGET_APP"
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
