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
LOCK_FILE="$KEYS_DIR/.sparkle-keys.flock"
LOCK_ACQUIRED=0
STAGING_DIR=""

cleanup() {
    if [ -n "$STAGING_DIR" ] && [ -d "$STAGING_DIR" ]; then
        rm -rf "$STAGING_DIR"
    fi
    if [ "$LOCK_ACQUIRED" -eq 1 ]; then
        /usr/bin/python3 -c 'import fcntl; fcntl.flock(8, fcntl.LOCK_UN)' 2>/dev/null || true
        { exec 8>&-; } 2>/dev/null || true
        LOCK_ACQUIRED=0
    fi
}
trap cleanup EXIT

echo "🔐 Sparkle Key Generator"
echo "======================="
echo ""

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

# Validate OpenSSL Ed25519 capability BEFORE creating .sparkle-keys/ or taking any lock.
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
exec 8<>"$LOCK_FILE"
if ! /usr/bin/python3 -c 'import fcntl; fcntl.flock(8, fcntl.LOCK_EX)' ; then
    echo "❌ Failed to acquire Sparkle key directory lock: $LOCK_FILE" >&2
    exit 1
fi
LOCK_ACQUIRED=1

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

# Back up previous pair into a unique per-generation directory before switching (P2-09).
BACKUP_DIR=""
if [ "$HAVE_EXISTING" -eq 1 ]; then
    mkdir -p "$KEYS_DIR/backups"
    chmod 700 "$KEYS_DIR/backups"
    BACKUP_DIR=$(umask 077 && mktemp -d "$KEYS_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    chmod 700 "$BACKUP_DIR"
    [ -e "$PRIVATE_KEY_FILE" ] && cp -p "$PRIVATE_KEY_FILE" "$BACKUP_DIR/"
    [ -e "$PUBLIC_KEY_FILE" ] && cp -p "$PUBLIC_KEY_FILE" "$BACKUP_DIR/"
    echo "📦 Previous keys backed up to: $BACKUP_DIR"
fi

# Switch active key pair cleanly with deferred HUP/INT/TERM handling and verified rollback
# so the active pair can never be split across two generations on error or signal (P2-09, B5-10).
rollback_private_key() {
    if [ -n "$BACKUP_DIR" ] && [ -e "$BACKUP_DIR/sparkle_private_key.pem" ]; then
        if ! cp -p "$BACKUP_DIR/sparkle_private_key.pem" "$PRIVATE_KEY_FILE"; then
            echo "❌ Failed to restore previous private key; manual recovery required from backup: $BACKUP_DIR" >&2
            return 1
        fi
        chmod 600 "$PRIVATE_KEY_FILE" || true
    else
        if ! rm -f "$PRIVATE_KEY_FILE"; then
            echo "❌ Failed to remove partial new private key: $PRIVATE_KEY_FILE" >&2
            return 1
        fi
    fi
    return 0
}

DEFERRED_SIG=0
trap 'DEFERRED_SIG=1' HUP
trap 'DEFERRED_SIG=2' INT
trap 'DEFERRED_SIG=15' TERM

if [ "$DEFERRED_SIG" -ne 0 ]; then
    echo "❌ Interrupted before activating candidate key pair; existing keys preserved." >&2
    exit $((128 + DEFERRED_SIG))
fi

if ! mv "$STAGE_PRIV" "$PRIVATE_KEY_FILE"; then
    echo "❌ Failed to activate new private key; existing key pair preserved." >&2
    exit 1
fi

if [ "$DEFERRED_SIG" -ne 0 ]; then
    echo "⚠️  Interrupted between private and public key activation; rolling back private key..." >&2
    rollback_private_key || true
    exit $((128 + DEFERRED_SIG))
fi

if ! mv "$STAGE_PUB" "$PUBLIC_KEY_FILE"; then
    echo "❌ Failed to activate new public key; restoring previous key pair..." >&2
    if ! rollback_private_key; then
        echo "❌ Key pair rollback incomplete; recover both keys from: ${BACKUP_DIR:-<no backup>}" >&2
    fi
    exit 1
fi

chmod 600 "$PRIVATE_KEY_FILE"
chmod 644 "$PUBLIC_KEY_FILE"
trap - HUP INT TERM
if [ "$DEFERRED_SIG" -ne 0 ]; then
    exit $((128 + DEFERRED_SIG))
fi

echo "✅ Candidate keys generated and verified successfully!"
echo ""
echo "📁 Location: $KEYS_DIR/"
echo ""
echo "🔑 Candidate Public Key (Info.plist SUPublicEDKey):"
echo "   $PUBLIC_KEY"
echo ""
echo "🔒 Candidate Private Key (keep secret!):"
echo "   $PRIVATE_KEY_FILE"
echo ""
echo "⚠️  IMPORTANT (Sparkle 2.9.3 rotation constraints):"
echo "   1. Sparkle 2.9.3's SUHost reads ONLY the single SUPublicEDKey string; listing multiple keys in"
echo "      SUPublicEDKeyChain does NOT allow older installations to verify archives signed with a new EdDSA key."
echo "   2. Keep your existing release signing account (SPARKLE_ACCOUNT) active unless you also have continuous"
echo "      Developer ID code-signing identity per Sparkle's official key-rotation documentation"
echo "      (https://sparkle-project.org/documentation/#rotating-signing-keys), or plan a manual DMG upgrade."
echo "   3. Generating candidate keys does NOT change SPARKLE_ACCOUNT until you explicitly import them."
echo "   4. Never commit .sparkle-keys/ to git (already in .gitignore)."
echo ""

cat > "$KEYS_DIR/README.md" <<EOF
# Sparkle Keys

Generated on: $(date -u +"%Y-%m-%dT%H:%M:%SZ")

## Files

- \`sparkle_public_key.txt\` - Public key for verifying updates (safe to share)
- \`sparkle_private_key.pem\` - Private key backup (KEEP SECRET, mode 0600)
- \`backups/\` - Unique per-generation rotated key backups (preserved for recovery)

## Usage & Key Rotation Policy

### Public Key
Configure \`Sources/Markdown/Info.plist\`:

\`\`\`xml
<key>SUPublicEDKey</key>
<string>$PUBLIC_KEY</string>
\`\`\`

**Important:** Sparkle 2.9.3 reads only the single \`SUPublicEDKey\` value. Rotating EdDSA signing keys
requires either a continuous Apple Developer ID code-signing identity (see
https://sparkle-project.org/documentation/#rotating-signing-keys) or instructing existing users to install
the next release manually via DMG/Homebrew. Do not rely on \`SUPublicEDKeyChain\` for old-client transitions.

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
echo "   1. Verify whether your distribution meets Sparkle's key-rotation requirements before switching keys"
echo "   2. Update Info.plist SUPublicEDKey and import into SPARKLE_ACCOUNT only when ready to transition"
echo "   3. Run 'make generate' to regenerate Xcode project"
echo ""
