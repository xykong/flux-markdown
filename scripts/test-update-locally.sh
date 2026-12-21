#!/bin/bash
# Isolated Local Sparkle Update Testing Script
# Never modifies git worktree, stash, index, .version, or /Applications/FluxMarkdown.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SOURCE_APP="${1:-}"
WORK_DIR=""
SUCCESS=0

cleanup() {
    local code=$?
    if [ "$SUCCESS" -ne 1 ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    exit "$code"
}
trap cleanup EXIT

if [ -z "$SOURCE_APP" ]; then
    if [ -d "/Applications/FluxMarkdown.app" ]; then
        SOURCE_APP="/Applications/FluxMarkdown.app"
    else
        echo "❌ Usage: $0 [/path/to/built/FluxMarkdown.app]" >&2
        echo "   Provide a built FluxMarkdown.app (or build first with 'make app LOCAL_DEPLOYMENT_TARGET=12.0')." >&2
        exit 2
    fi
fi

[ -d "$SOURCE_APP" ] && [ -f "$SOURCE_APP/Contents/Info.plist" ] || {
    echo "❌ Invalid application bundle: $SOURCE_APP" >&2
    exit 2
}

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
[ "$BUNDLE_ID" = "com.xykong.Markdown" ] || {
    echo "❌ Expected FluxMarkdown bundle identifier (got: '$BUNDLE_ID')" >&2
    exit 2
}

ORIG_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist")
ORIG_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SOURCE_APP/Contents/Info.plist")
if ! [[ "$ORIG_BUILD" =~ ^[0-9]+$ ]]; then
    echo "❌ Invalid CFBundleVersion in source app: '$ORIG_BUILD'" >&2
    exit 1
fi

OLD_BUILD=$((ORIG_BUILD > 1 ? ORIG_BUILD - 1 : 0))
OLD_VERSION="0.0.${OLD_BUILD}"

WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-sparkle-local-test.XXXXXX")
OLD_APP="$WORK_DIR/FluxMarkdown-old.app"
NEW_APP="$WORK_DIR/FluxMarkdown-new.app"
UPDATE_ZIP="$WORK_DIR/FluxMarkdown-update.zip"

echo "════════════════════════════════════════════════════════════════"
echo "  🧪 Isolated Local Sparkle Update Fixture"
echo "════════════════════════════════════════════════════════════════"
echo "   Source app (read-only): $SOURCE_APP (v$ORIG_VERSION, build $ORIG_BUILD)"
echo "   Disposable workspace:   $WORK_DIR"
echo "   Note: git worktree, stash, index, and /Applications are NEVER modified."
echo ""

# 1. Create disposable old & new app copies (signed with an ephemeral Ed25519 key pair)
/usr/bin/ditto "$SOURCE_APP" "$NEW_APP"
/usr/bin/ditto "$SOURCE_APP" "$OLD_APP"

# Generate ephemeral Ed25519 key pair for this disposable test run.
OPENSSL_BIN=""
for candidate in "${FLUX_OPENSSL_BIN:-}" /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl "$(command -v openssl 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ] && "$candidate" version 2>/dev/null | grep -vq "LibreSSL"; then
        OPENSSL_BIN="$candidate"
        break
    fi
done
if [ -z "$OPENSSL_BIN" ]; then
    echo "❌ OpenSSL 3 is required to sign the disposable local Sparkle archive (install with: brew install openssl@3)." >&2
    exit 1
fi

KEY_PRIV="$WORK_DIR/ephemeral-ed25519.pem"
KEY_PUB_DER="$WORK_DIR/ephemeral-ed25519.pub.der"
"$OPENSSL_BIN" genpkey -algorithm ed25519 -out "$KEY_PRIV" >/dev/null 2>&1
chmod 600 "$KEY_PRIV"
"$OPENSSL_BIN" pkey -in "$KEY_PRIV" -pubout -outform DER -out "$KEY_PUB_DER" >/dev/null 2>&1

EPHEMERAL_PUBKEY=$(python3 - "$KEY_PUB_DER" <<'PY'
import base64, sys
from pathlib import Path
der = Path(sys.argv[1]).read_bytes()
prefix = bytes.fromhex("302a300506032b6570032100")
assert len(der) == 44 and der.startswith(prefix)
print(base64.b64encode(der[len(prefix):]).decode("ascii"))
PY
)

# Configure new app copy with ephemeral public key and re-sign ad-hoc so archive is self-consistent.
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $EPHEMERAL_PUBKEY" "$NEW_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $EPHEMERAL_PUBKEY" "$NEW_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$NEW_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$NEW_APP"

# Package disposable update zip and sign it with the ephemeral Ed25519 key.
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$NEW_APP" "$UPDATE_ZIP"
UPDATE_SIZE=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$UPDATE_ZIP")
SIG_BIN="$WORK_DIR/update.sig"
"$OPENSSL_BIN" pkeyutl -sign -inkey "$KEY_PRIV" -rawin -in "$UPDATE_ZIP" -out "$SIG_BIN"
UPDATE_SIG=$(python3 -c 'import base64, pathlib, sys; print(base64.b64encode(pathlib.Path(sys.argv[1]).read_bytes()).decode("ascii"))' "$SIG_BIN")
python3 "$SCRIPT_DIR/verify-ed25519.py" "$UPDATE_ZIP" "$UPDATE_SIG" "$EPHEMERAL_PUBKEY"

# Write disposable local appcast.xml with RFC-compliant file:// URIs, proper XML serialization,
# locale-independent English RFC-2822 pubDate, and post-write XML parse verification.
APPCAST_PATH="$WORK_DIR/appcast.xml"
PUB_DATE=$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")
APPCAST_FEED_URI=$(python3 - "$APPCAST_PATH" "$UPDATE_ZIP" "$ORIG_VERSION" "$ORIG_BUILD" "$PUB_DATE" "$UPDATE_SIG" "$UPDATE_SIZE" <<'PY'
from __future__ import annotations

from pathlib import Path
import sys
import xml.etree.ElementTree as ET

appcast_path = Path(sys.argv[1]).resolve()
update_zip_path = Path(sys.argv[2]).resolve()
orig_version, orig_build, pub_date, update_sig, update_size = sys.argv[3:8]

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE_NS)

rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "FluxMarkdown (Isolated Local Test)"
item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Version {orig_version}"
ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = orig_build
ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = orig_version
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = "11.0"
ET.SubElement(item, "pubDate").text = pub_date
ET.SubElement(
    item,
    "enclosure",
    {
        "url": update_zip_path.as_uri(),
        f"{{{SPARKLE_NS}}}edSignature": update_sig,
        "length": update_size,
        "type": "application/octet-stream",
    },
)
ET.SubElement(item, "description").text = "<h2>Isolated Local Update Fixture</h2>"

xml_bytes = ET.tostring(rss, encoding="utf-8", xml_declaration=True)
appcast_path.write_bytes(xml_bytes)

# Validate round-trip XML parse and enclosure URL before succeeding.
parsed = ET.fromstring(appcast_path.read_bytes())
enc = parsed.find("./channel/item/enclosure")
if enc is None or enc.get("url") != update_zip_path.as_uri():
    sys.exit("❌ Generated local appcast.xml failed XML validation")
print(appcast_path.as_uri())
PY
)

# Configure disposable old app copy with lower version, ephemeral key, and encoded local feed URL, then re-sign ad-hoc.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $OLD_VERSION" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $OLD_BUILD" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $EPHEMERAL_PUBKEY" "$OLD_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $EPHEMERAL_PUBKEY" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $APPCAST_FEED_URI" "$OLD_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $APPCAST_FEED_URI" "$OLD_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$OLD_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$OLD_APP"

SUCCESS=1
echo "✅ Isolated local update fixture prepared (zero mutations to repo or /Applications)."
echo ""
echo "   Disposable old app: $OLD_APP (v$OLD_VERSION, build $OLD_BUILD)"
echo "   Signed update zip:  $UPDATE_ZIP (v$ORIG_VERSION, build $ORIG_BUILD, $UPDATE_SIZE bytes)"
echo "   Local appcast:      $APPCAST_PATH"
echo ""
echo "🧪 To run manually:"
echo "   open '$OLD_APP'"
echo ""
echo "🗑️  Cleanup when finished:"
echo "   rm -rf '$WORK_DIR'"
