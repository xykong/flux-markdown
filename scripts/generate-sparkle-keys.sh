#!/bin/bash

set -euo pipefail
umask 077

ROTATE=0
if [ "${1:-}" = "--rotate" ]; then
    ROTATE=1
    shift
fi
if [ "$#" -gt 0 ]; then
    echo "Usage: $0 [--rotate]" >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
KEYS_DIR="$PROJECT_ROOT/.sparkle-keys"
PUBLIC_KEY_FILE="$KEYS_DIR/sparkle_public_key.txt"
PRIVATE_KEY_FILE="$KEYS_DIR/sparkle_private_key.pem"
STAGING_DIR=""

cleanup() {
    if [ -n "$STAGING_DIR" ] && [ -d "$STAGING_DIR" ]; then
        rm -rf "$STAGING_DIR"
    fi
}
trap cleanup EXIT

echo "🔐 Sparkle Key Generator"
echo "======================="
echo ""

HAVE_EXISTING=0
if [ -e "$PUBLIC_KEY_FILE" ] || [ -e "$PRIVATE_KEY_FILE" ]; then
    HAVE_EXISTING=1
    echo "⚠️  Existing Sparkle key file(s) found in $KEYS_DIR:" >&2
    [ -e "$PUBLIC_KEY_FILE" ] && echo "   Public key:  $PUBLIC_KEY_FILE" >&2
    [ -e "$PRIVATE_KEY_FILE" ] && echo "   Private key: $PRIVATE_KEY_FILE" >&2
    if [ "$ROTATE" -ne 1 ]; then
        echo "❌ Refusing to overwrite existing key material. Pass --rotate explicitly to rotate keys." >&2
        exit 1
    fi
    echo ""
    REPLY="n"
    if ! read -p "Do you want to rotate and REPLACE existing keys (existing pair will be backed up)? (y/N): " -n 1 -r; then
        REPLY="n"
    fi
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "❌ Cancelled. Existing keys preserved." >&2
        exit 1
    fi
    echo ""
fi

openssl_supports_ed25519() {
    local bin="$1"
    [ -n "$bin" ] && [ -x "$bin" ] || return 1
    local ver
    ver=$("$bin" version 2>/dev/null || true)
    if [ -z "$ver" ] || printf '%s\n' "$ver" | grep -qi "LibreSSL"; then
        return 1
    fi
    local probe_key
    probe_key=$(mktemp "${TMPDIR:-/tmp}/flux-ed25519-cap.XXXXXX")
    rm -f "$probe_key"
    if "$bin" genpkey -algorithm ed25519 -out "$probe_key" >/dev/null 2>&1 && [ -s "$probe_key" ]; then
        rm -f "$probe_key"
        return 0
    fi
    rm -f "$probe_key"
    return 1
}

OPENSSL_BIN=""
if [ -n "${FLUX_OPENSSL_BIN:-}" ]; then
    if openssl_supports_ed25519 "$FLUX_OPENSSL_BIN"; then
        OPENSSL_BIN="$FLUX_OPENSSL_BIN"
    else
        echo "❌ FLUX_OPENSSL_BIN ($FLUX_OPENSSL_BIN) does not exist or does not support Ed25519 key generation (requires OpenSSL 3)." >&2
        exit 1
    fi
else
    for candidate in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl "$(command -v openssl 2>/dev/null || true)" /usr/bin/openssl; do
        if openssl_supports_ed25519 "$candidate"; then
            OPENSSL_BIN="$candidate"
            break
        fi
    done
fi
if [ -z "$OPENSSL_BIN" ]; then
    echo "❌ No OpenSSL 3 binary supporting Ed25519 key generation was found (macOS LibreSSL does not support Ed25519 genpkey)." >&2
    echo "   Install OpenSSL 3 (e.g. 'brew install openssl@3') or set FLUX_OPENSSL_BIN=/path/to/openssl." >&2
    exit 1
fi

mkdir -p "$KEYS_DIR"
chmod 700 "$KEYS_DIR"

# Generate and validate the new Ed25519 key pair in an isolated private staging directory
# BEFORE touching or backing up any currently active keys.
STAGING_DIR=$(mktemp -d "$KEYS_DIR/.staging.XXXXXX")
chmod 700 "$STAGING_DIR"
STAGE_PRIV="$STAGING_DIR/sparkle_private_key.pem"
STAGE_PUB="$STAGING_DIR/sparkle_public_key.txt"

echo "📝 Generating new EdDSA key pair in isolated staging directory..."
echo ""

"$OPENSSL_BIN" genpkey -algorithm ed25519 -out "$STAGE_PRIV"
chmod 600 "$STAGE_PRIV"

PUB_DER="$STAGING_DIR/pub.der"
"$OPENSSL_BIN" pkey -in "$STAGE_PRIV" -pubout -outform DER -out "$PUB_DER"

PUBLIC_KEY=$(python3 - "$PUB_DER" "$STAGE_PUB" <<'PY'
import base64, sys
from pathlib import Path

der = Path(sys.argv[1]).read_bytes()
prefix = bytes.fromhex("302a300506032b6570032100")
if len(der) != 44 or not der.startswith(prefix):
    sys.exit(f"❌ Unexpected Ed25519 SPKI DER output (len={len(der)})")
raw_pub = der[len(prefix):]
b64 = base64.b64encode(raw_pub).decode("ascii")
Path(sys.argv[2]).write_text(b64 + "\n", encoding="ascii")
print(b64)
PY
)
chmod 644 "$STAGE_PUB"

# Round-trip sign + verify self-check using the staged key pair before activating.
PROBE_MSG="$STAGING_DIR/probe.bin"
PROBE_SIG="$STAGING_DIR/probe.sig"
printf 'flux-sparkle-key-self-check' > "$PROBE_MSG"
"$OPENSSL_BIN" pkeyutl -sign -inkey "$STAGE_PRIV" -rawin -in "$PROBE_MSG" -out "$PROBE_SIG"
SIG_B64=$(python3 -c 'import base64, pathlib, sys; print(base64.b64encode(pathlib.Path(sys.argv[1]).read_bytes()).decode("ascii"))' "$PROBE_SIG")
python3 "$SCRIPT_DIR/verify-ed25519.py" "$PROBE_MSG" "$SIG_B64" "$PUBLIC_KEY"

# Back up previous pair on rotation before atomic activation.
BACKUP_DIR=""
if [ "$HAVE_EXISTING" -eq 1 ]; then
    BACKUP_DIR="$KEYS_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ)"
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    [ -e "$PRIVATE_KEY_FILE" ] && cp -p "$PRIVATE_KEY_FILE" "$BACKUP_DIR/"
    [ -e "$PUBLIC_KEY_FILE" ] && cp -p "$PUBLIC_KEY_FILE" "$BACKUP_DIR/"
    echo "📦 Previous keys backed up to: $BACKUP_DIR"
fi

mv "$STAGE_PRIV" "$PRIVATE_KEY_FILE"
mv "$STAGE_PUB" "$PUBLIC_KEY_FILE"
chmod 600 "$PRIVATE_KEY_FILE"
chmod 644 "$PUBLIC_KEY_FILE"

echo "✅ Keys generated and verified successfully!"
echo ""
echo "📁 Location: $KEYS_DIR/"
echo ""
echo "🔑 Public Key (add to Info.plist):"
echo "   $PUBLIC_KEY"
echo ""
echo "🔒 Private Key (keep secret!):"
echo "   $PRIVATE_KEY_FILE"
echo ""
echo "⚠️  IMPORTANT:"
echo "   1. Keep both the previous and new public keys in SUPublicEDKeyChain during key rotation"
echo "      so existing installations can upgrade across the transition."
echo "   2. Import the new key into your Keychain Sparkle signing account (SPARKLE_ACCOUNT)"
echo "      before running ./scripts/generate-appcast.sh."
echo "   3. Never commit .sparkle-keys/ to git (already in .gitignore)."
echo ""

cat > "$KEYS_DIR/README.md" <<EOF
# Sparkle Keys

Generated on: $(date -u +"%Y-%m-%dT%H:%M:%SZ")

## Files

- \`sparkle_public_key.txt\` - Public key for verifying updates (safe to share)
- \`sparkle_private_key.pem\` - Private key backup (KEEP SECRET, mode 0600)
- \`backups/\` - Previous rotated key pairs (preserved for recovery)

## Usage

### Public Key
Configure \`Sources/Markdown/Info.plist\`:

\`\`\`xml
<key>SUPublicEDKey</key>
<string>$PUBLIC_KEY</string>
\`\`\`

During key rotation, keep both old and new keys in \`SUPublicEDKeyChain\` until clients have upgraded.

### Signing Releases
Publication signs via Sparkle's Keychain account (\`SPARKLE_ACCOUNT\`), verified against the packaged \`SUPublicEDKey\`:

\`\`\`bash
SPARKLE_ACCOUNT=<your-sparkle-account> ./scripts/generate-appcast.sh build/artifacts/FluxMarkdown.dmg
\`\`\`

## Security

⚠️ **NEVER commit the private key to version control!**

The \`.sparkle-keys/\` directory is in \`.gitignore\`.
EOF

if ! grep -q "^\.sparkle-keys/" "$PROJECT_ROOT/.gitignore" 2>/dev/null; then
    echo ".sparkle-keys/" >> "$PROJECT_ROOT/.gitignore"
    echo "📝 Added .sparkle-keys/ to .gitignore"
fi

echo "✨ Done! Next steps:"
echo "   1. Update Info.plist SUPublicEDKey / SUPublicEDKeyChain"
echo "   2. Import the key into your Sparkle Keychain signing account (SPARKLE_ACCOUNT)"
echo "   3. Run 'make generate' to regenerate Xcode project"
echo ""
