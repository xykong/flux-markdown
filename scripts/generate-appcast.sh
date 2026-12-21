#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APPCAST_FILE="$PROJECT_ROOT/appcast.xml"
DMG_FILE="${1:-}"

if [ -z "$DMG_FILE" ]; then
    echo "❌ Error: DMG file not specified" >&2
    echo "Usage: $0 <path-to-dmg>" >&2
    exit 1
fi

if [ ! -f "$DMG_FILE" ]; then
    echo "❌ Error: DMG file not found: $DMG_FILE" >&2
    exit 1
fi

# Find sign_update tool from Sparkle (prefer explicit env, project root, or project-scoped DerivedData).
SIGN_UPDATE=""
if [ -n "${SPARKLE_SIGN_UPDATE:-}" ]; then
    SIGN_UPDATE="$SPARKLE_SIGN_UPDATE"
elif [ -x "$PROJECT_ROOT/sign_update" ]; then
    SIGN_UPDATE="$PROJECT_ROOT/sign_update"
else
    CANDIDATES=()
    while IFS= read -r candidate; do
        [ -n "$candidate" ] && CANDIDATES+=("$candidate")
    done < <(find ~/Library/Developer/Xcode/DerivedData/FluxMarkdown-* -path "*/Sparkle/bin/sign_update" -type f -perm +111 2>/dev/null | sort -u)
    if [ "${#CANDIDATES[@]}" -eq 1 ]; then
        SIGN_UPDATE="${CANDIDATES[0]}"
    elif [ "${#CANDIDATES[@]}" -gt 1 ]; then
        echo "❌ Error: Multiple sign_update binaries found in DerivedData; set SPARKLE_SIGN_UPDATE explicitly:" >&2
        printf '   %s\n' "${CANDIDATES[@]}" >&2
        exit 1
    fi
fi

if [ -z "$SIGN_UPDATE" ] || [ ! -x "$SIGN_UPDATE" ]; then
    echo "❌ Error: sign_update tool not found" >&2
    echo "   Expected locations:" >&2
    echo "   - SPARKLE_SIGN_UPDATE=/path/to/sign_update" >&2
    echo "   - Project root: ./sign_update" >&2
    echo "   - Project DerivedData: ~/Library/Developer/Xcode/DerivedData/FluxMarkdown-.../Sparkle/bin/sign_update" >&2
    exit 1
fi

VERSION_FILE="$PROJECT_ROOT/.version"
if [ ! -f "$VERSION_FILE" ]; then
    echo "❌ Error: Version file not found: $VERSION_FILE" >&2
    exit 1
fi

FULL_VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
if ! [[ "$FULL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Error: Invalid version format in $VERSION_FILE: '$FULL_VERSION'" >&2
    exit 1
fi
BUILD_NUMBER=$(echo "$FULL_VERSION" | cut -d'.' -f3)
ACTUAL_SIZE=$(stat -f %z "$DMG_FILE")

echo "📝 Generating Sparkle signature for v$FULL_VERSION..."
echo "   Using: $SIGN_UPDATE"
echo "   DMG: $DMG_FILE ($ACTUAL_SIZE bytes)"
echo ""

SIGN_ARGS=()
if [ -n "${SPARKLE_ACCOUNT:-}" ]; then
    SIGN_ARGS+=(--account "$SPARKLE_ACCOUNT")
fi
SIGN_OUTPUT=$("$SIGN_UPDATE" "${SIGN_ARGS[@]}" "$DMG_FILE" 2>&1)

ED_SIGNATURE=$(printf '%s\n' "$SIGN_OUTPUT" | grep -o 'sparkle:edSignature="[^"]*"' | head -n 1 | cut -d'"' -f2 || true)
FILE_SIZE=$(printf '%s\n' "$SIGN_OUTPUT" | grep -o 'length="[^"]*"' | head -n 1 | cut -d'"' -f2 || true)

if [ -z "$ED_SIGNATURE" ]; then
    echo "❌ Failed to parse signature from output:" >&2
    echo "$SIGN_OUTPUT" >&2
    exit 1
fi

if ! [[ "$FILE_SIZE" =~ ^[0-9]+$ ]] || [ "$FILE_SIZE" != "$ACTUAL_SIZE" ]; then
    echo "❌ Error: Signature length ('$FILE_SIZE') does not match actual DMG size ($ACTUAL_SIZE bytes)." >&2
    exit 1
fi

# When the shipped Info.plist is present, cryptographically verify that the signature matches SUPublicEDKey.
INFO_PLIST="$PROJECT_ROOT/Sources/Markdown/Info.plist"
if [ -f "$INFO_PLIST" ] && [ "${SPARKLE_SKIP_KEY_VERIFY:-0}" != "1" ]; then
    EXPECTED_PUBKEY=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$INFO_PLIST" 2>/dev/null || true)
    if [ -n "$EXPECTED_PUBKEY" ] && [ "$EXPECTED_PUBKEY" != "SPARKLE_PUBLIC_KEY_PLACEHOLDER" ]; then
        python3 - "$DMG_FILE" "$ED_SIGNATURE" "$EXPECTED_PUBKEY" <<'PY'
import base64, subprocess, sys, tempfile
from pathlib import Path

dmg_path, sig_b64, pub_b64 = sys.argv[1:4]
try:
    sig = base64.b64decode(sig_b64, validate=True)
    pub = base64.b64decode(pub_b64, validate=True)
except Exception as exc:
    sys.exit(f"❌ Invalid base64 in Sparkle signature or SUPublicEDKey: {exc}")
if len(pub) != 32 or len(sig) != 64:
    sys.exit(f"❌ Unexpected Ed25519 key/signature length (pub={len(pub)}, sig={len(sig)})")

# DER SubjectPublicKeyInfo prefix for raw 32-byte Ed25519 public key (RFC 8410)
spki = bytes.fromhex("302a300506032b6570032100") + pub
pem = (
    "-----BEGIN PUBLIC KEY-----\n"
    + base64.b64encode(spki).decode("ascii")
    + "\n-----END PUBLIC KEY-----\n"
)
with tempfile.TemporaryDirectory() as tmp:
    pub_file = Path(tmp) / "pub.pem"
    sig_file = Path(tmp) / "sig.bin"
    pub_file.write_text(pem, encoding="ascii")
    sig_file.write_bytes(sig)
    res = subprocess.run(
        ["/usr/bin/openssl", "pkeyutl", "-verify", "-pubin", "-inkey", str(pub_file),
         "-rawin", "-in", dmg_path, "-sigfile", str(sig_file)],
        capture_output=True, text=True
    )
    if res.returncode != 0:
        sys.exit(
            "❌ Sparkle signature does NOT verify against SUPublicEDKey in Sources/Markdown/Info.plist. "
            "Check your Keychain signing account before publishing."
        )
PY
        echo "✅ Signature verified against Info.plist SUPublicEDKey"
    fi
fi

PUB_DATE=$(date -u +"%a, %d %b %Y %H:%M:%S +0000")

echo ""
echo "📦 Release Info:"
echo "   Version: $FULL_VERSION"
echo "   Build:   $BUILD_NUMBER"
echo "   Size:    $FILE_SIZE bytes"
echo "   Date:    $PUB_DATE"
echo "   Signature: ${ED_SIGNATURE:0:50}..."
echo ""

DOWNLOAD_URL="https://github.com/xykong/flux-markdown/releases/download/v$FULL_VERSION/FluxMarkdown.dmg"
RELEASE_URL="https://github.com/xykong/flux-markdown/releases/tag/v$FULL_VERSION"

if [ ! -f "$APPCAST_FILE" ]; then
    echo "❌ Error: Appcast file not found: $APPCAST_FILE" >&2
    exit 1
fi

# Check whether this version already exists in appcast.xml and distinguish identical reuse from conflict.
EXISTING_STATE=$(python3 - "$APPCAST_FILE" "$FULL_VERSION" "$BUILD_NUMBER" "$DOWNLOAD_URL" "$FILE_SIZE" "$ED_SIGNATURE" <<'PY'
import sys, xml.etree.ElementTree as ET
path, version, build, url, length, sig = sys.argv[1:7]
NS = {'s': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
root = ET.parse(path).getroot()
matches = [
    item for item in root.findall('./channel/item')
    if item.findtext('s:shortVersionString', namespaces=NS) == version
]
if not matches:
    print("absent")
    raise SystemExit(0)
if len(matches) > 1:
    print("conflict")
    raise SystemExit(0)
item = matches[0]
enc = item.find('enclosure')
if (
    item.findtext('s:version', namespaces=NS) == build
    and enc is not None
    and enc.get('url') == url
    and enc.get('length') == length
    and enc.get(f'{{{NS["s"]}}}edSignature') == sig
):
    print("identical")
else:
    print("conflict")
PY
)

if [ "$EXISTING_STATE" = "identical" ] && [ "${APPCAST_FORCE_REPLACE:-0}" != "1" ]; then
    echo "✅ Appcast already contains an identical entry for v$FULL_VERSION; preserving existing item."
    exit 0
fi

if [ "$EXISTING_STATE" = "conflict" ]; then
    echo "⚠️  Warning: Version $FULL_VERSION already exists in appcast.xml with different metadata or signature." >&2
    if [ "${APPCAST_FORCE_REPLACE:-0}" != "1" ]; then
        REPLY="n"
        if ! read -p "   Do you want to replace it? (y/N): " -n 1 -r; then
            REPLY="n"
        fi
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "❌ Cancelled replacement of conflicting appcast item." >&2
            exit 1
        fi
    fi
fi

# Render the complete version section with the existing Markdown parser.
CHANGELOG_HTML=$(node "$SCRIPT_DIR/render-release-notes.cjs" "$PROJECT_ROOT/CHANGELOG.md" "$FULL_VERSION")

TEMP_ITEM=$(cat <<EOF
        <item>
            <title>Version $FULL_VERSION</title>
            <link>$RELEASE_URL</link>
            <sparkle:version>$BUILD_NUMBER</sparkle:version>
            <sparkle:shortVersionString>$FULL_VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>
            <pubDate>$PUB_DATE</pubDate>
            <enclosure
                url="$DOWNLOAD_URL"
                sparkle:edSignature="$ED_SIGNATURE"
                length="$FILE_SIZE"
                type="application/octet-stream" />
            <description><![CDATA[
                $CHANGELOG_HTML
            ]]></description>
        </item>
        
EOF
)

# Pass content through stdin, never interpolate release text into executable code.
printf '%s\n' "$TEMP_ITEM" | python3 "$SCRIPT_DIR/write-appcast-item.py" "$APPCAST_FILE" "$FULL_VERSION"

echo "✅ Appcast updated successfully!"
echo ""
echo "📄 File: $APPCAST_FILE"
