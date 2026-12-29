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
SPARKLE_LOCK_TIMEOUT="${FLUX_SPARKLE_LOCK_TIMEOUT:-30}"
SPARKLE_LOCK_RC=0
/usr/bin/python3 - "$SPARKLE_LOCK_TIMEOUT" "$LOCK_FILE" <<'PY_SPARKLE_LOCK' || SPARKLE_LOCK_RC=$?
import errno, fcntl, math, sys, time
raw_t, lock_path = sys.argv[1], sys.argv[2]
try:
    timeout = float(raw_t)
except ValueError:
    sys.stderr.write(f"❌ Invalid FLUX_SPARKLE_LOCK_TIMEOUT={raw_t!r}; expected finite number in [0, 86400].\n")
    raise SystemExit(2)
if not math.isfinite(timeout) or timeout < 0 or timeout > 86400:
    sys.stderr.write(f"❌ Out-of-range FLUX_SPARKLE_LOCK_TIMEOUT={raw_t!r}; expected finite number in [0, 86400].\n")
    raise SystemExit(2)
deadline = time.monotonic() + timeout
while True:
    try:
        fcntl.flock(8, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if timeout > 0 and time.monotonic() > deadline:
            fcntl.flock(8, fcntl.LOCK_UN)
            raise SystemExit(124)
        raise SystemExit(0)
    except OSError as exc:
        if exc.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
            sys.stderr.write(f"❌ Failed to acquire Sparkle key directory lock {lock_path}: {exc}\n")
            raise SystemExit(1)
        if timeout == 0:
            raise SystemExit(124)
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise SystemExit(124)
        time.sleep(min(0.05, rem))
PY_SPARKLE_LOCK
if [ "$SPARKLE_LOCK_RC" -eq 124 ]; then
    echo "❌ Timed out after ${SPARKLE_LOCK_TIMEOUT}s waiting for Sparkle key directory lock: $LOCK_FILE (another key maintenance process is active; leaving its state untouched)." >&2
    exit 124
elif [ "$SPARKLE_LOCK_RC" -ne 0 ]; then
    echo "❌ Failed to acquire Sparkle key directory lock: $LOCK_FILE" >&2
    exit "$SPARKLE_LOCK_RC"
fi
LOCK_ACQUIRED=1

HAVE_EXISTING=0
ACTIVATION_INTENT_FILE="$KEYS_DIR/.activation-intent.json"

# B22-22: Reconcile any incomplete Sparkle key-pair activation left by a hard stop (SIGKILL/power loss)
# under FD 8 lock BEFORE inspecting existing keys or starting a new generation!
python3 - "$ACTIVATION_INTENT_FILE" "$PRIVATE_KEY_FILE" "$PUBLIC_KEY_FILE" "$KEYS_DIR/active-generation.json" <<'PY_RECONCILE_INTENT'
from __future__ import annotations

import hashlib, json, os, shutil, stat, sys, tempfile
from pathlib import Path

intent_path = Path(sys.argv[1])
priv_target = Path(sys.argv[2])
pub_target = Path(sys.argv[3])
active_gen_path = Path(sys.argv[4])
keys_dir = priv_target.parent.resolve()
cleanup_record_path = keys_dir / ".staging-cleanup-pending.json"

if not os.path.lexists(intent_path):
    raise SystemExit(0)
if intent_path.is_symlink() or not intent_path.is_file():
    sys.exit(f"❌ Invalid Sparkle activation intent path {intent_path}; inspect and recover manually.")

try:
    intent = json.loads(intent_path.read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"❌ Corrupt Sparkle activation intent {intent_path} ({exc}); inspect and recover manually.")
if not isinstance(intent, dict):
    sys.exit(f"❌ Malformed Sparkle activation intent {intent_path}; inspect manually.")

def sha256_or_none(p: Path) -> str | None:
    if not p.is_file() or p.is_symlink():
        return None
    return hashlib.sha256(p.read_bytes()).hexdigest()

def atomic_write(target: Path, payload: bytes, mode: int) -> None:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=str(target.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, target)
        dfd = os.open(str(target.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise

new_priv_sha = intent.get("new_priv_sha256")
new_pub_sha = intent.get("new_pub_sha256")
old_priv_sha = intent.get("old_priv_sha256")
old_pub_sha = intent.get("old_pub_sha256")
old_gen_sha = intent.get("old_active_generation_sha256")
old_gen_backup = Path(intent["old_active_generation_backup"]) if isinstance(intent.get("old_active_generation_backup"), str) and intent.get("old_active_generation_backup") else None
had_existing = intent.get("had_existing")
backup_dir = Path(intent["backup_dir"]) if isinstance(intent.get("backup_dir"), str) and intent.get("backup_dir") else None
stage_priv = Path(intent["staging_priv"]) if isinstance(intent.get("staging_priv"), str) and intent.get("staging_priv") else None
stage_pub = Path(intent["staging_pub"]) if isinstance(intent.get("staging_pub"), str) and intent.get("staging_pub") else None
stage_dir_recorded = Path(intent["staging_dir"]) if isinstance(intent.get("staging_dir"), str) and intent.get("staging_dir") else (stage_priv.parent if stage_priv is not None else None)
stage_dir_dev_ino = intent.get("staging_dir_dev_ino") if isinstance(intent.get("staging_dir_dev_ino"), str) else ""
stage_file_inventory = intent.get("staging_file_inventory") if isinstance(intent.get("staging_file_inventory"), dict) else None
gen_id = intent.get("generation")

if not isinstance(new_priv_sha, str) or not isinstance(new_pub_sha, str) or type(had_existing) is not bool or not isinstance(gen_id, str):
    sys.exit(f"❌ Incomplete Sparkle activation intent {intent_path}; inspect and recover manually.")

def cleanup_verified_staging_dir() -> None:
    """B28-18: Remove ONLY a verified owned staging directory directly under keys_dir matching
    its recorded dev:ino and exact regular-file inventory; preserve changed/replaced/unknown
    contents untouched and retain a cleanup record!"""
    if stage_dir_recorded is None or not os.path.lexists(stage_dir_recorded):
        return
    def _record_unresolved(reason: str) -> None:
        sys.stderr.write(f"⚠️  Preserving Sparkle staging path {stage_dir_recorded} untouched ({reason}); recorded at {cleanup_record_path}.\n")
        rec_bytes = (json.dumps({
            "schema_version": 1,
            "generation": gen_id,
            "staging_dir": str(stage_dir_recorded),
            "expected_dev_ino": stage_dir_dev_ino or None,
            "reason": reason,
        }, indent=2, sort_keys=True) + "\n").encode("utf-8")
        try:
            atomic_write(cleanup_record_path, rec_bytes, 0o600)
        except OSError:
            pass
    try:
        st = os.lstat(stage_dir_recorded)
    except OSError as exc:
        _record_unresolved(f"lstat failed: {exc}")
        return
    if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode):
        _record_unresolved("not a regular directory")
        return
    if stage_dir_recorded.parent.resolve() != keys_dir or not stage_dir_recorded.name.startswith(".staging."):
        _record_unresolved("unexpected parent directory or prefix")
        return
    if st.st_uid != os.getuid():
        _record_unresolved(f"owner uid mismatch ({st.st_uid} != {os.getuid()})")
        return
    live_dev_ino = f"{st.st_dev}:{st.st_ino}"
    if not stage_dir_dev_ino or live_dev_ino != stage_dir_dev_ino:
        _record_unresolved(f"directory identity mismatch (live={live_dev_ino}, expected={stage_dir_dev_ino or '<unrecorded>'})")
        return
    try:
        entries = sorted(os.listdir(stage_dir_recorded))
    except OSError as exc:
        _record_unresolved(f"listdir failed: {exc}")
        return
    known_names = set(stage_file_inventory.keys()) if stage_file_inventory is not None else {
        "sparkle_private_key.pem", "sparkle_public_key.txt", "pub.der", "probe.bin", "probe.sig"
    }
    verified_files: list[Path] = []
    for name in entries:
        fp = stage_dir_recorded / name
        if name not in known_names:
            _record_unresolved(f"unexpected entry {name!r} inside staging directory")
            return
        try:
            fst = os.lstat(fp)
        except OSError as exc:
            _record_unresolved(f"could not inspect entry {name!r}: {exc}")
            return
        if not stat.S_ISREG(fst.st_mode):
            _record_unresolved(f"non-regular entry {name!r} inside staging directory")
            return
        if stage_file_inventory is not None:
            exp_meta = stage_file_inventory.get(name)
            if not isinstance(exp_meta, dict):
                _record_unresolved(f"malformed inventory entry for {name!r}")
                return
            exp_fsha = exp_meta.get("sha256")
            if isinstance(exp_fsha, str) and sha256_or_none(fp) != exp_fsha:
                _record_unresolved(f"modified staging file {name!r}")
                return
        verified_files.append(fp)
    for fp in verified_files:
        try:
            fp.unlink()
        except OSError as exc:
            _record_unresolved(f"failed to unlink verified staging file {fp.name!r}: {exc}")
            return
    try:
        os.rmdir(stage_dir_recorded)
    except OSError as exc:
        _record_unresolved(f"failed to rmdir staging directory: {exc}")
        return

def restore_prior_generation_metadata() -> None:
    """B23-19: Ensure active-generation.json matches the restored pre-activation pair and never
    advertises a rolled-back generation (or a generation whose files do not exist)."""
    if not active_gen_path.exists() and not active_gen_path.is_symlink():
        return
    try:
        cur_meta = json.loads(active_gen_path.read_text(encoding="utf-8"))
    except Exception:
        cur_meta = None
    if not isinstance(cur_meta, dict) or cur_meta.get("generation") != gen_id:
        return
    if old_gen_backup is not None and old_gen_backup.is_file() and (not old_gen_sha or sha256_or_none(old_gen_backup) == old_gen_sha):
        atomic_write(active_gen_path, old_gen_backup.read_bytes(), 0o600)
    else:
        active_gen_path.unlink(missing_ok=True)

cur_priv_sha = sha256_or_none(priv_target)
cur_pub_sha = sha256_or_none(pub_target)

# B25-04: Classify BOTH live targets against the recorded old and new generation digests BEFORE
# performing any unlink or overwrite! If either path is a symlink, non-regular file, or holds an
# independently restored / unknown generation, refuse immediately and preserve all artifacts!
def is_unknown_live_occupant(p: Path, cur_sha: str | None, allowed_shas: set[str | None]) -> bool:
    if os.path.lexists(p):
        if p.is_symlink() or not p.is_file():
            return True
    return cur_sha not in allowed_shas

allowed_priv_shas: set[str | None] = {None, new_priv_sha}
allowed_pub_shas: set[str | None] = {None, new_pub_sha}
if had_existing:
    allowed_priv_shas.add(old_priv_sha)
    allowed_pub_shas.add(old_pub_sha)

if is_unknown_live_occupant(priv_target, cur_priv_sha, allowed_priv_shas) or is_unknown_live_occupant(pub_target, cur_pub_sha, allowed_pub_shas):
    sys.exit(
        f"❌ Refusing automatic Sparkle activation recovery ({intent_path}): live key path(s) contain an "
        f"independently restored or unknown generation (priv={cur_priv_sha or '<absent-or-invalid>'}, "
        f"pub={cur_pub_sha or '<absent-or-invalid>'}). Preserving live keys, intent, and backup {backup_dir or '<none>'} untouched."
    )

# Case 1: Both active files ALREADY equal the complete new generation -> finish active-generation.json & retire intent!
if cur_priv_sha == new_priv_sha and cur_pub_sha == new_pub_sha:
    gen_meta = json.dumps({
        "generation": gen_id,
        "private_sha256": new_priv_sha,
        "public_sha256": new_pub_sha,
        "backup_dir": str(backup_dir) if backup_dir else None,
    }, indent=2, sort_keys=True) + "\n"
    atomic_write(active_gen_path, gen_meta.encode("utf-8"), 0o600)
    intent_path.unlink(missing_ok=True)
    cleanup_verified_staging_dir()
    sys.stderr.write(f"ℹ️  Completed interrupted Sparkle key generation record ({gen_id}) from intent.\n")
    raise SystemExit(0)

# Case 2: Both active files ALREADY match the complete pre-activation state -> repair metadata if stale, clean staging & retire intent!
if (not had_existing and cur_priv_sha is None and cur_pub_sha is None) or (
    had_existing and cur_priv_sha == old_priv_sha and cur_pub_sha == old_pub_sha
):
    restore_prior_generation_metadata()
    intent_path.unlink(missing_ok=True)
    cleanup_verified_staging_dir()
    sys.stderr.write("ℹ️  Cleaned incomplete Sparkle activation intent; previous key generation remained intact.\n")
    raise SystemExit(0)

# Case 3: Interrupted mid-activation (mixed pair or single key on initial setup; BOTH live paths
# are already verified to belong strictly to the recorded old/new generation!).
# Prefer rolling back to the verified pre-activation generation so previous backups stay untouched
# and active files are guaranteed 100% old (or absent on initial setup); if backup is unavailable
# but staged new files are intact, roll forward to the complete verified new generation.
if not had_existing:
    for p, expected_new_sha in ((priv_target, new_priv_sha), (pub_target, new_pub_sha)):
        if os.path.lexists(p):
            if sha256_or_none(p) != expected_new_sha:
                sys.exit(f"❌ Live Sparkle key {p} changed away from interrupted generation {gen_id}; refusing rollback deletion.")
            p.unlink()
    if os.path.lexists(priv_target) or os.path.lexists(pub_target):
        sys.exit(f"❌ Failed to roll back partial initial Sparkle key pair from {intent_path}.")
    restore_prior_generation_metadata()
    intent_path.unlink(missing_ok=True)
    cleanup_verified_staging_dir()
    sys.stderr.write("ℹ️  Rolled back incomplete initial Sparkle key pair activation cleanly.\n")
    raise SystemExit(0)

if backup_dir is not None and backup_dir.is_dir():
    bak_priv = backup_dir / priv_target.name
    bak_pub = backup_dir / pub_target.name
    if sha256_or_none(bak_priv) == old_priv_sha and sha256_or_none(bak_pub) == old_pub_sha:
        if is_unknown_live_occupant(priv_target, sha256_or_none(priv_target), allowed_priv_shas) or is_unknown_live_occupant(pub_target, sha256_or_none(pub_target), allowed_pub_shas):
            sys.exit(f"❌ Live Sparkle key(s) changed during rollback preparation ({intent_path}); refusing overwrite.")
        if old_priv_sha is not None:
            atomic_write(priv_target, bak_priv.read_bytes(), 0o600)
        elif os.path.lexists(priv_target):
            priv_target.unlink()
        if old_pub_sha is not None:
            atomic_write(pub_target, bak_pub.read_bytes(), 0o644)
        elif os.path.lexists(pub_target):
            pub_target.unlink()
        if sha256_or_none(priv_target) != old_priv_sha or sha256_or_none(pub_target) != old_pub_sha:
            sys.exit(f"❌ Post-rollback verification failed for Sparkle keys from {backup_dir}.")
        restore_prior_generation_metadata()
        intent_path.unlink(missing_ok=True)
        cleanup_verified_staging_dir()
        sys.stderr.write(f"ℹ️  Restored consistent previous Sparkle key pair from {backup_dir} after interrupted activation.\n")
        raise SystemExit(0)

if (
    stage_priv is not None and stage_pub is not None
    and (cur_priv_sha == new_priv_sha or sha256_or_none(stage_priv) == new_priv_sha)
    and (cur_pub_sha == new_pub_sha or sha256_or_none(stage_pub) == new_pub_sha)
):
    if cur_priv_sha != new_priv_sha:
        atomic_write(priv_target, stage_priv.read_bytes(), 0o600)
    if cur_pub_sha != new_pub_sha:
        atomic_write(pub_target, stage_pub.read_bytes(), 0o644)
    if sha256_or_none(priv_target) != new_priv_sha or sha256_or_none(pub_target) != new_pub_sha:
        sys.exit(f"❌ Failed to roll forward interrupted Sparkle activation from {intent_path}.")
    gen_meta = json.dumps({
        "generation": gen_id,
        "private_sha256": new_priv_sha,
        "public_sha256": new_pub_sha,
        "backup_dir": str(backup_dir) if backup_dir else None,
    }, indent=2, sort_keys=True) + "\n"
    atomic_write(active_gen_path, gen_meta.encode("utf-8"), 0o600)
    intent_path.unlink(missing_ok=True)
    cleanup_verified_staging_dir()
    sys.stderr.write(f"ℹ️  Rolled forward interrupted Sparkle activation to consistent generation {gen_id}.\n")
    raise SystemExit(0)

sys.exit(
    f"❌ Cannot automatically reconcile interrupted Sparkle key activation ({intent_path}); "
    f"inspect active keys and backup {backup_dir or '<none>'} manually."
)
PY_RECONCILE_INTENT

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
    [ -e "$KEYS_DIR/active-generation.json" ] && cp -p "$KEYS_DIR/active-generation.json" "$BACKUP_DIR/"
    echo "📦 Previous keys backed up to: $BACKUP_DIR"
fi

# Switch active key pair cleanly inside a single signal-shielded Python transaction backed by
# a durable restartable activation intent (P2-07, P2-09, B5-10, B22-22).
python3 - "$STAGE_PRIV" "$STAGE_PUB" "$PRIVATE_KEY_FILE" "$PUBLIC_KEY_FILE" "$BACKUP_DIR" "$ACTIVATION_INTENT_FILE" <<'PY'
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
import time

stage_priv = Path(sys.argv[1])
stage_pub = Path(sys.argv[2])
priv_target = Path(sys.argv[3])
pub_target = Path(sys.argv[4])
backup_dir = Path(sys.argv[5]) if sys.argv[5] else None
intent_path = Path(sys.argv[6])

active_gen_path = priv_target.parent / "active-generation.json"
new_priv_bytes = stage_priv.read_bytes()
new_pub_bytes = stage_pub.read_bytes()
old_priv_bytes = priv_target.read_bytes() if priv_target.exists() else None
old_pub_bytes = pub_target.read_bytes() if pub_target.exists() else None
old_gen_bytes = active_gen_path.read_bytes() if active_gen_path.exists() else None
old_gen_sha = hashlib.sha256(old_gen_bytes).hexdigest() if old_gen_bytes is not None else None
old_gen_backup = (backup_dir / "active-generation.json") if (backup_dir is not None and (backup_dir / "active-generation.json").is_file()) else None
new_priv_sha = hashlib.sha256(new_priv_bytes).hexdigest()
new_pub_sha = hashlib.sha256(new_pub_bytes).hexdigest()
old_priv_sha = hashlib.sha256(old_priv_bytes).hexdigest() if old_priv_bytes is not None else None
old_pub_sha = hashlib.sha256(old_pub_bytes).hexdigest() if old_pub_bytes is not None else None
gen_id = f"{int(time.time())}-{new_pub_sha[:12]}"
committed = False


def atomic_write(target: Path, payload: bytes, mode: int) -> None:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=str(target.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, target)
        dfd = os.open(str(target.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def restore_both() -> bool:
    ok = True
    for target, old_bytes, mode in (
        (priv_target, old_priv_bytes, 0o600),
        (pub_target, old_pub_bytes, 0o644),
        (active_gen_path, old_gen_bytes, 0o600),
    ):
        try:
            if old_bytes is not None:
                if not target.exists() or target.read_bytes() != old_bytes:
                    atomic_write(target, old_bytes, mode)
            else:
                if target.exists():
                    target.unlink()
        except OSError as exc:
            ok = False
            sys.stderr.write(f"❌ Failed to restore {target}: {exc}\n")
    # Verify final disk state matches exact pre-transaction state on all files including active-generation.json!
    for target, old_bytes in ((priv_target, old_priv_bytes), (pub_target, old_pub_bytes), (active_gen_path, old_gen_bytes)):
        try:
            if old_bytes is None:
                if target.exists():
                    ok = False
            elif not target.exists() or target.read_bytes() != old_bytes:
                ok = False
        except OSError:
            ok = False
    return ok


deferred_sig: list[int] = []
prev_handlers: dict[int, object] = {}


def _defer(signum: int, _frame: object) -> None:
    if not deferred_sig:
        deferred_sig.append(signum)


for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    prev_handlers[sig] = signal.getsignal(sig)
    signal.signal(sig, _defer)

try:
    if deferred_sig:
        sys.stderr.write("❌ Interrupted before activating candidate key pair; existing keys preserved.\n")
        raise SystemExit(128 + deferred_sig[0])

    # B22-22 & B28-18: Persist restartable activation intent INCLUDING staging directory dev:ino
    # and exact staging file inventory BEFORE replacing either active key!
    stage_dir = stage_priv.parent
    stage_dir_st = os.lstat(stage_dir)
    stage_file_inv = {}
    for fname in sorted(os.listdir(stage_dir)):
        fp = stage_dir / fname
        if fp.is_file() and not fp.is_symlink():
            stage_file_inv[fname] = {"sha256": hashlib.sha256(fp.read_bytes()).hexdigest()}
    intent_payload = json.dumps({
        "schema_version": 1,
        "state": "activating",
        "generation": gen_id,
        "staging_dir": str(stage_dir),
        "staging_dir_dev_ino": f"{stage_dir_st.st_dev}:{stage_dir_st.st_ino}",
        "staging_file_inventory": stage_file_inv,
        "staging_priv": str(stage_priv),
        "staging_pub": str(stage_pub),
        "new_priv_sha256": new_priv_sha,
        "new_pub_sha256": new_pub_sha,
        "had_existing": (old_priv_bytes is not None or old_pub_bytes is not None),
        "old_priv_sha256": old_priv_sha,
        "old_pub_sha256": old_pub_sha,
        "old_active_generation_sha256": old_gen_sha,
        "old_active_generation_backup": str(old_gen_backup) if old_gen_backup else None,
        "backup_dir": str(backup_dir) if backup_dir else None,
    }, indent=2, sort_keys=True) + "\n"
    atomic_write(intent_path, intent_payload.encode("utf-8"), 0o600)

    # Copy-write via atomic_write instead of destructive os.replace on stage_priv/stage_pub so staged
    # files remain available if a hard stop hits mid-activation (B22-22).
    atomic_write(priv_target, new_priv_bytes, 0o600)
    if os.environ.get("FLUX_TEST_KILL_AFTER_PRIV_ACTIVATE") == "1":
        os._exit(137)
    if deferred_sig:
        sys.stderr.write("⚠️  Interrupted between private and public key activation; rolling back both keys...\n")
        if not restore_both():
            sys.stderr.write(
                f"❌ Key pair rollback incomplete after signal {deferred_sig[0]}; "
                f"recover consistent keys from backup: {backup_dir or '<no backup>'}\n"
            )
            raise SystemExit(1)
        intent_path.unlink(missing_ok=True)
        raise SystemExit(128 + deferred_sig[0])

    atomic_write(pub_target, new_pub_bytes, 0o644)
    if os.environ.get("FLUX_TEST_KILL_AFTER_PUB_ACTIVATE") == "1":
        os._exit(137)

    # Record immutable generation metadata atomically after both keys verify identical on disk (B7-12).
    if priv_target.read_bytes() != new_priv_bytes or pub_target.read_bytes() != new_pub_bytes:
        raise RuntimeError("Post-activation disk verification failed for candidate key pair")
    gen_dir = priv_target.parent / "generations"
    gen_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    gen_meta = json.dumps({
        "generation": gen_id,
        "private_sha256": new_priv_sha,
        "public_sha256": new_pub_sha,
        "backup_dir": str(backup_dir) if backup_dir else None,
    }, indent=2, sort_keys=True) + "\n"
    atomic_write(active_gen_path, gen_meta.encode("utf-8"), 0o600)
    # B23-19: active-generation.json publication is the commit point! Once committed, treat
    # intent cleanup failure as retryable cleanup — NEVER roll back committed active keys!
    committed = True
    try:
        if os.environ.get("FLUX_TEST_FAIL_SPARKLE_INTENT_UNLINK") == "1":
            raise OSError("injected Sparkle activation intent unlink failure")
        intent_path.unlink(missing_ok=True)
    except OSError as unlink_err:
        sys.stderr.write(
            f"⚠️  New Sparkle key generation ({gen_id}) is active and committed, but retiring "
            f"intent {intent_path} failed ({unlink_err}); next invocation will clean up the intent.\n"
        )
except SystemExit:
    raise
except BaseException as exc:
    if committed:
        sys.stderr.write(f"⚠️  New Sparkle key generation ({gen_id}) already committed; ignoring post-commit cleanup error ({exc}).\n")
    else:
        sys.stderr.write(f"❌ Failed to activate candidate key pair ({exc}); restoring previous key pair...\n")
        if restore_both():
            try:
                intent_path.unlink(missing_ok=True)
            except OSError:
                pass
        else:
            sys.stderr.write(f"❌ Key pair rollback incomplete; recover both keys from: {backup_dir or '<no backup>'}\n")
        raise SystemExit(1)
finally:
    for sig, handler in prev_handlers.items():
        signal.signal(sig, handler)

if deferred_sig:
    # Both files are verified active as the complete new generation; honor signal after consistent commit.
    raise SystemExit(128 + deferred_sig[0])
PY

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
