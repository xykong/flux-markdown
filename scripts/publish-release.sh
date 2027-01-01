#!/bin/bash
# Resume publication of the exact artifacts recorded by release-manifest.py.
set -euo pipefail

PUBLISH_MODE="full"
FEED_ONLY=0
AUTO_YES=0
NON_INTERACTIVE=0
FINALIZE_HOMEBREW_SET=0
FINALIZE_HOMEBREW_VERSION=""
EXPECTED_VERSION_SET=0
EXPECTED_VERSION=""
while [ $# -gt 0 ]; do
    case "$1" in
        --feed-only)
            if [ "$FINALIZE_HOMEBREW_SET" -eq 1 ]; then
                echo "❌ Incompatible options: --feed-only cannot be combined with --finalize-homebrew" >&2
                exit 1
            fi
            if [ "$AUTO_YES" -eq 1 ]; then
                echo "❌ Incompatible options: --feed-only cannot be combined with --yes" >&2
                exit 1
            fi
            FEED_ONLY=1
            PUBLISH_MODE="feed-only"
            shift
            ;;
        -y|--yes)
            if [ "$NON_INTERACTIVE" -eq 1 ]; then
                echo "❌ Incompatible options: --yes cannot be combined with --non-interactive" >&2
                exit 1
            fi
            if [ "$FEED_ONLY" -eq 1 ]; then
                echo "❌ Incompatible options: --yes cannot be combined with --feed-only" >&2
                exit 1
            fi
            if [ "$FINALIZE_HOMEBREW_SET" -eq 1 ]; then
                echo "❌ Incompatible options: --yes cannot be combined with --finalize-homebrew" >&2
                exit 1
            fi
            AUTO_YES=1
            shift
            ;;
        --non-interactive)
            if [ "$AUTO_YES" -eq 1 ]; then
                echo "❌ Incompatible options: --non-interactive cannot be combined with --yes" >&2
                exit 1
            fi
            if [ "$FINALIZE_HOMEBREW_SET" -eq 1 ]; then
                echo "❌ Incompatible options: --non-interactive cannot be combined with --finalize-homebrew" >&2
                exit 1
            fi
            NON_INTERACTIVE=1
            shift
            ;;
        --expected-version)
            [ "$#" -ge 2 ] || { echo "❌ Missing version argument for --expected-version" >&2; exit 1; }
            if [ "$EXPECTED_VERSION_SET" -eq 1 ]; then
                echo "❌ Repeated option: --expected-version may only be specified once" >&2
                exit 1
            fi
            if [ "$FINALIZE_HOMEBREW_SET" -eq 1 ]; then
                echo "❌ Incompatible options: --expected-version cannot be combined with --finalize-homebrew" >&2
                exit 1
            fi
            if [ -z "$2" ] || ! [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "❌ Invalid version for --expected-version: '$2'" >&2
                exit 1
            fi
            EXPECTED_VERSION_SET=1
            EXPECTED_VERSION="$2"
            shift 2
            ;;
        --finalize-homebrew)
            [ "$#" -ge 2 ] || { echo "❌ Missing version argument for --finalize-homebrew" >&2; exit 1; }
            if [ "$FINALIZE_HOMEBREW_SET" -eq 1 ]; then
                echo "❌ Repeated option: --finalize-homebrew may only be specified once" >&2
                exit 1
            fi
            if [ "$FEED_ONLY" -eq 1 ]; then
                echo "❌ Incompatible options: --finalize-homebrew cannot be combined with --feed-only" >&2
                exit 1
            fi
            if [ "$AUTO_YES" -eq 1 ] || [ "$NON_INTERACTIVE" -eq 1 ]; then
                echo "❌ Incompatible options: --finalize-homebrew cannot be combined with --yes or --non-interactive" >&2
                exit 1
            fi
            if [ "$EXPECTED_VERSION_SET" -eq 1 ]; then
                echo "❌ Incompatible options: --finalize-homebrew cannot be combined with --expected-version" >&2
                exit 1
            fi
            if [ -z "$2" ] || ! [[ "$2" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "❌ Invalid version for --finalize-homebrew: '$2'" >&2
                exit 1
            fi
            FINALIZE_HOMEBREW_SET=1
            FINALIZE_HOMEBREW_VERSION="$2"
            PUBLISH_MODE="finalize-homebrew"
            shift 2
            ;;
        -h|--help)
            echo "Usage: scripts/publish-release.sh [--expected-version VERSION] [--yes | --non-interactive] [--feed-only] | --finalize-homebrew VERSION" >&2
            exit 0
            ;;
        *)
            echo "❌ Unknown option for publish-release.sh: '$1'" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

# R45 F-03: Bind publication and finalization strictly to their own unredirected checkout
# BEFORE directory creation, locking, status writes, or appcast marker reconciliation!
if [ "$PUBLISH_MODE" = "finalize-homebrew" ]; then
    REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
    cd "$REPO_ROOT"
    require_unredirected_git_env "Homebrew checkpoint finalization"
    require_default_git_index_for_repo "$REPO_ROOT" "Homebrew checkpoint finalization"
    # If REPO_ROOT is inside a Git checkout, require REPO_ROOT to be that checkout's physical top-level.
    if FINALIZE_REPO_GIT_TOP="$(git -C "$REPO_ROOT" rev-parse --show-toplevel 2>/dev/null)"; then
        FINALIZE_PHYS_REPO="$(cd "$REPO_ROOT" && pwd -P)"
        FINALIZE_PHYS_TOP="$(cd "$FINALIZE_REPO_GIT_TOP" && pwd -P)"
        if [ "$FINALIZE_PHYS_TOP" != "$FINALIZE_PHYS_REPO" ]; then
            echo "❌ Error: Git top-level (${FINALIZE_PHYS_TOP}) disagrees with checkout root (${FINALIZE_PHYS_REPO}) during Homebrew checkpoint finalization; refusing cross-checkout operation." >&2
            exit 1
        fi
    fi
    if ! [[ "$FINALIZE_HOMEBREW_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "❌ Invalid version for --finalize-homebrew: '$FINALIZE_HOMEBREW_VERSION'" >&2
        exit 1
    fi
    if [ "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" = "1" ]; then
        echo "❌ Error: FLUX_ALLOW_LOCAL_TAP_ORIGIN=1 is forbidden during formal Homebrew checkpoint finalization." >&2
        exit 1
    fi
    CANONICAL_HOMEBREW_TAP_REPO="xykong/homebrew-tap"
    if [ -n "${HOMEBREW_TAP_REPO:-}" ]; then
        if [ "$(printf '%s' "$HOMEBREW_TAP_REPO" | tr '[:upper:]' '[:lower:]')" != "$CANONICAL_HOMEBREW_TAP_REPO" ]; then
            echo "❌ Error: Alternate HOMEBREW_TAP_REPO '$HOMEBREW_TAP_REPO' is forbidden during formal Homebrew checkpoint finalization (expected $CANONICAL_HOMEBREW_TAP_REPO)." >&2
            exit 1
        fi
    fi
    FINALIZE_TAP_DIR="${HOMEBREW_TAP_DIR:-$REPO_ROOT/../homebrew-tap}"
    if [ ! -d "$FINALIZE_TAP_DIR/.git" ] && ! git -C "$FINALIZE_TAP_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        echo "❌ Error: Canonical homebrew-tap checkout required for formal finalization (not found at $FINALIZE_TAP_DIR)." >&2
        exit 1
    fi
    FINALIZE_TAP_TOP="$(git -C "$FINALIZE_TAP_DIR" rev-parse --show-toplevel 2>/dev/null)" || {
        echo "❌ Error: Could not resolve Git top-level for homebrew-tap at $FINALIZE_TAP_DIR." >&2
        exit 1
    }
    if [ "$(cd "$FINALIZE_TAP_TOP" && pwd -P)" != "$(cd "$FINALIZE_TAP_DIR" && pwd -P)" ]; then
        echo "❌ Error: Homebrew tap Git top-level (${FINALIZE_TAP_TOP}) disagrees with tap directory (${FINALIZE_TAP_DIR})." >&2
        exit 1
    fi
    require_default_git_index_for_repo "$FINALIZE_TAP_DIR" "Homebrew checkpoint finalization (tap)"
    verify_origin_matches_target_repo "$CANONICAL_HOMEBREW_TAP_REPO" "$FINALIZE_TAP_DIR"
    acquire_checkout_release_lock ""
    acquire_release_operation_lock "xykong/flux-markdown" "$FINALIZE_HOMEBREW_VERSION"
    trap 'release_release_operation_lock' EXIT
    python3 - "$REPO_ROOT/build/artifacts" "$FINALIZE_HOMEBREW_VERSION" "$FINALIZE_TAP_DIR" "$CANONICAL_HOMEBREW_TAP_REPO" <<'PY_FINALIZE_HB'
from __future__ import annotations
import fcntl, hashlib, json, os, re, subprocess, sys, tempfile
from pathlib import Path

art_dir, ver, tap_dir_str, canonical_tap_repo = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
versioned_mf_path = art_dir / f"release-manifest-v{ver}.json"
used_versioned_mf = False
if versioned_mf_path.is_file() and not versioned_mf_path.is_symlink():
    mf_path = versioned_mf_path
    used_versioned_mf = True
else:
    latest_mf = art_dir / "release-manifest.json"
    if latest_mf.is_file() and not latest_mf.is_symlink():
        mf_path = latest_mf
    else:
        sys.exit(f"❌ Missing release manifest for v{ver} under {art_dir}; refusing Homebrew checkpoint finalization.")
orig_mf_bytes = mf_path.read_bytes()
mf_sha = hashlib.sha256(orig_mf_bytes).hexdigest()
def _no_dup_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out
try:
    mf = json.loads(orig_mf_bytes.decode("utf-8"), object_pairs_hook=_no_dup_pairs)
except ValueError as exc:
    sys.exit(f"❌ Release manifest {mf_path} is malformed or contains duplicate keys ({exc}).")
if not isinstance(mf, dict) or mf.get("version") != ver:
    sys.exit(f"❌ Release manifest {mf_path} does not match v{ver}.")
sha_map = mf.get("sha256")
if not isinstance(sha_map, dict):
    sys.exit(f"❌ Release manifest {mf_path} is missing a valid sha256 map.")
# B27-21: Require a unique, valid 64-hex DMG digest bound in the manifest and compare it
# unconditionally against BOTH the Homebrew receipt and both remote casks!
explicit_dmg_path = mf.get("dmg_path")
if explicit_dmg_path is not None:
    if not isinstance(explicit_dmg_path, str) or not explicit_dmg_path.strip():
        sys.exit(f"❌ Release manifest {mf_path} has invalid dmg_path ({explicit_dmg_path!r}).")
    dmg_key = explicit_dmg_path
else:
    dmg_keys = [k for k in sha_map if isinstance(k, str) and k.endswith(".dmg")]
    if len(dmg_keys) != 1:
        sys.exit(f"❌ Release manifest {mf_path} has ambiguous or missing DMG sha256 entries ({dmg_keys!r}).")
    dmg_key = dmg_keys[0]
manifest_dmg_sha = sha_map.get(dmg_key)
if not (isinstance(manifest_dmg_sha, str) and re.fullmatch(r"[0-9a-f]{64}", manifest_dmg_sha)):
    sys.exit(
        f"❌ Release manifest {mf_path} lacks a valid 64-hex DMG sha256 for {dmg_key!r} "
        f"(got {manifest_dmg_sha!r}); refusing Homebrew checkpoint finalization."
    )

receipt_path = art_dir / f"homebrew-verified-v{ver}.json"
if not receipt_path.is_file() or receipt_path.is_symlink():
    sys.exit(f"❌ Missing verified canonical Homebrew completion receipt {receipt_path}; run update-homebrew-cask.sh --resume-manual {ver} against {canonical_tap_repo} first.")
orig_receipt_bytes = receipt_path.read_bytes()
try:
    receipt = json.loads(orig_receipt_bytes.decode("utf-8"), object_pairs_hook=_no_dup_pairs)
except Exception as exc:
    sys.exit(f"❌ Homebrew completion receipt {receipt_path} is malformed or contains duplicate keys ({exc}).")
if not isinstance(receipt, dict) or receipt.get("version") != ver:
    sys.exit(f"❌ Homebrew completion receipt {receipt_path} version mismatch.")
rec_tap_repo = receipt.get("tap_repo")
if not isinstance(rec_tap_repo, str) or rec_tap_repo.strip().lower() != canonical_tap_repo:
    sys.exit(f"❌ Homebrew completion receipt {receipt_path} tap_repo ({rec_tap_repo!r}) is not canonical {canonical_tap_repo!r}.")
if receipt.get("canonical_origin_verified") is not True or receipt.get("local_test_origin") is not False:
    sys.exit(f"❌ Homebrew completion receipt {receipt_path} was not verified against canonical remote {canonical_tap_repo}.")
rec_mf_sha = receipt.get("manifest_sha256")
if not (isinstance(rec_mf_sha, str) and re.fullmatch(r"[0-9a-f]{64}", rec_mf_sha)) or rec_mf_sha != mf_sha:
    sys.exit(f"❌ Homebrew completion receipt manifest_sha256 ({rec_mf_sha!r}) disagrees with {mf_path} ({mf_sha}).")
rec_dmg_sha = receipt.get("dmg_sha256")
if not (isinstance(rec_dmg_sha, str) and re.fullmatch(r"[0-9a-f]{64}", rec_dmg_sha)) or rec_dmg_sha != manifest_dmg_sha:
    sys.exit(f"❌ Homebrew completion receipt dmg_sha256 ({rec_dmg_sha!r}) disagrees with manifest ({manifest_dmg_sha}).")
for field, pat in (
    ("remote_master_oid", r"[0-9a-f]{40}"),
    ("rendered_tap_sha256", r"[0-9a-f]{64}"),
    ("rendered_official_sha256", r"[0-9a-f]{64}"),
):
    val = receipt.get(field)
    if not (isinstance(val, str) and re.fullmatch(pat, val)):
        sys.exit(f"❌ Homebrew completion receipt {receipt_path} has invalid {field!r}.")

def _strict_cp_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

cp_path = art_dir / f"publication-checkpoint-v{ver}.json"
if not cp_path.is_file() or cp_path.is_symlink():
    sys.exit(f"❌ Missing publication checkpoint {cp_path} for v{ver}.")
orig_cp_bytes = cp_path.read_bytes()
try:
    orig_cp = json.loads(orig_cp_bytes.decode("utf-8"), object_pairs_hook=_strict_cp_pairs)
except Exception as exc:
    sys.exit(f"❌ Malformed publication checkpoint {cp_path}: {exc}")
if not isinstance(orig_cp, dict) or orig_cp.get("version") != ver or orig_cp.get("manifest_sha256") != mf_sha:
    sys.exit(f"❌ Publication checkpoint {cp_path} does not match manifest {mf_sha[:12]} for v{ver}.")
if orig_cp.get("github") != "complete" or orig_cp.get("sparkle") != "complete":
    sys.exit(f"❌ Cannot mark Homebrew complete for v{ver} while github={orig_cp.get('github')!r} sparkle={orig_cp.get('sparkle')!r}.")

# B25-05: Independent live canonical remote readback verification before advancing the formal checkpoint!
expected_oid = receipt["remote_master_oid"]
expected_tap_sha = receipt["rendered_tap_sha256"]
expected_off_sha = receipt["rendered_official_sha256"]
try:
    subprocess.run(["git", "-C", tap_dir_str, "fetch", "origin", "master"], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    fetched_oid = subprocess.check_output(["git", "-C", tap_dir_str, "rev-parse", "--verify", "FETCH_HEAD"], text=True).strip()
    ls_out = subprocess.check_output(["git", "-C", tap_dir_str, "ls-remote", "origin", "refs/heads/master"], text=True)
    advertised_oid = ""
    for line in ls_out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1] == "refs/heads/master":
            advertised_oid = parts[0]
            break
    if fetched_oid != expected_oid or advertised_oid != expected_oid:
        sys.exit(
            f"❌ Canonical remote {canonical_tap_repo} origin/master readback mismatch "
            f"(expected={expected_oid}, fetched={fetched_oid!r}, advertised={advertised_oid!r}); "
            f"leaving formal checkpoint pending."
        )
    rem_tap_bytes = subprocess.check_output(["git", "-C", tap_dir_str, "show", f"{expected_oid}:Casks/flux-markdown.rb"])
    rem_off_bytes = subprocess.check_output(["git", "-C", tap_dir_str, "show", f"{expected_oid}:Drafts/flux-markdown-official.rb"])
except subprocess.CalledProcessError as exc:
    sys.exit(f"❌ Failed canonical remote readback against {canonical_tap_repo} in {tap_dir_str}: {exc}")

rem_tap_sha = hashlib.sha256(rem_tap_bytes).hexdigest()
rem_off_sha = hashlib.sha256(rem_off_bytes).hexdigest()
if rem_tap_sha != expected_tap_sha or rem_off_sha != expected_off_sha:
    sys.exit(
        f"❌ Canonical remote {canonical_tap_repo} cask blobs at {expected_oid[:12]} diverge from receipt "
        f"(remote tap={rem_tap_sha[:12]} off={rem_off_sha[:12]}, expected tap={expected_tap_sha[:12]} off={expected_off_sha[:12]})."
    )
def _parse_top_level_cask_meta(content: str) -> tuple[list[str], list[str]]:
    """R46 F-19: Depth- and heredoc-aware parser matching update-homebrew-cask.sh and verify-release-correction.py."""
    top_versions: list[str] = []
    top_hashes: list[str] = []
    depth = 0
    heredoc_end: str | None = None
    for raw_line in content.splitlines():
        if heredoc_end is not None:
            if raw_line.strip() == heredoc_end:
                heredoc_end = None
            continue
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        hd_match = re.search(r'<<[-~]?[\'"]?([A-Za-z_][A-Za-z0-9_]*)[\'"]?', stripped)
        if hd_match:
            heredoc_end = hd_match.group(1)
        if re.match(r'^end\b', stripped):
            if depth > 0:
                depth -= 1
            continue
        if depth == 0 and re.match(r'^cask[ \t]+"[^"]+"[ \t]+do\b', stripped):
            depth = 1
            continue
        if depth >= 1 and re.search(r'\bdo\b(?:\s*\|[^|]*\|)?\s*$', stripped):
            depth += 1
            continue
        if depth == 1:
            vm = re.match(r'^version[ \t]+"([^"]+)"[ \t]*$', stripped)
            if vm:
                top_versions.append(vm.group(1))
                continue
            sm = re.match(r'^sha256[ \t]+"([^"]+)"[ \t]*$', stripped)
            if sm:
                top_hashes.append(sm.group(1))
                continue
    return top_versions, top_hashes

for label, raw in (("tap cask", rem_tap_bytes), ("official cask", rem_off_bytes)):
    text = raw.decode("utf-8", errors="strict")
    top_vers, top_shas = _parse_top_level_cask_meta(text)
    if top_vers != [ver]:
        sys.exit(f"❌ Canonical remote {label} at {expected_oid[:12]} does not declare top-level version {ver!r} (found {top_vers!r}).")
    if manifest_dmg_sha and top_shas != [manifest_dmg_sha]:
        sys.exit(f"❌ Canonical remote {label} at {expected_oid[:12]} does not declare top-level manifest sha256 {manifest_dmg_sha!r} (found {top_shas!r}).")

# B26-19 & B33-06: Acquire the manifest writer lock with a bounded monotonic nonblocking deadline
# (honoring FLUX_RELEASE_LOCK_TIMEOUT, with a single probe for 0) and revalidate the selected
# manifest path, its exact bytes, the canonical receipt, and the publication checkpoint immediately
# BEFORE committing so a stalled writer never holds outer locks indefinitely and a superseded
# manifest or receipt replaced during remote readback can NEVER be marked complete!
import errno as _hb_errno, math as _hb_math, time as _hb_time
_raw_to = os.environ.get("FLUX_RELEASE_LOCK_TIMEOUT", "60").strip()
try:
    _to_val = float(_raw_to)
except ValueError:
    sys.exit(f"❌ Invalid FLUX_RELEASE_LOCK_TIMEOUT: {_raw_to!r}")
if not _hb_math.isfinite(_to_val) or _to_val < 0 or _to_val > 86400:
    sys.exit(f"❌ FLUX_RELEASE_LOCK_TIMEOUT must be finite in [0, 86400], got {_raw_to!r}")
mf_lock_path = art_dir / ".release-manifest.lock"
mf_lock_fd = os.open(str(mf_lock_path), os.O_CREAT | os.O_RDWR, 0o600)
_mf_locked = False
try:
    _dl = _hb_time.monotonic() + _to_val
    _first_probe = True
    while True:
        if not _first_probe and _hb_time.monotonic() >= _dl:
            sys.exit(f"❌ Timed out after {_to_val}s waiting for release manifest lock {mf_lock_path}; receipt and checkpoint left intact.")
        _first_probe = False
        try:
            fcntl.flock(mf_lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if _to_val > 0 and _hb_time.monotonic() > _dl:
                fcntl.flock(mf_lock_fd, fcntl.LOCK_UN)
                sys.exit(f"❌ Timed out after {_to_val}s waiting for release manifest lock {mf_lock_path}; receipt and checkpoint left intact.")
            _mf_locked = True
            break
        except OSError as _lock_err:
            if _lock_err.errno not in (_hb_errno.EWOULDBLOCK, _hb_errno.EAGAIN):
                raise
        _rem = _dl - _hb_time.monotonic()
        if _rem <= 0:
            sys.exit(f"❌ Timed out after {_to_val}s waiting for release manifest lock {mf_lock_path}; receipt and checkpoint left intact.")
        _hb_time.sleep(min(0.05, _rem))
    if not used_versioned_mf and (versioned_mf_path.exists() or versioned_mf_path.is_symlink()):
        sys.exit(
            f"❌ Versioned release manifest {versioned_mf_path} appeared during remote readback, "
            "superseding fallback release-manifest.json; leaving formal checkpoint pending."
        )
    if not mf_path.is_file() or mf_path.is_symlink():
        sys.exit(f"❌ Release manifest {mf_path} disappeared or became a symlink before checkpoint commit; leaving formal checkpoint pending.")
    live_mf_bytes = mf_path.read_bytes()
    if live_mf_bytes != orig_mf_bytes:
        live_mf_sha = hashlib.sha256(live_mf_bytes).hexdigest()
        sys.exit(
            f"❌ Release manifest {mf_path} changed during remote readback "
            f"(expected {mf_sha[:12]}, got {live_mf_sha[:12]}); refusing to mark superseded manifest complete."
        )
    if not receipt_path.is_file() or receipt_path.is_symlink():
        sys.exit(f"❌ Canonical Homebrew completion receipt {receipt_path} disappeared or became a symlink before checkpoint commit; leaving formal checkpoint pending.")
    live_receipt_bytes = receipt_path.read_bytes()
    if live_receipt_bytes != orig_receipt_bytes:
        sys.exit(
            f"❌ Canonical Homebrew completion receipt {receipt_path} changed during remote readback; "
            "refusing to advance formal checkpoint."
        )
    if not cp_path.is_file() or cp_path.is_symlink():
        sys.exit(f"❌ Publication checkpoint {cp_path} disappeared or became a symlink before commit; refusing finalization.")
    live_cp_bytes = cp_path.read_bytes()
    try:
        cp = json.loads(live_cp_bytes.decode("utf-8"), object_pairs_hook=_strict_cp_pairs)
    except Exception as exc:
        sys.exit(f"❌ Malformed publication checkpoint {cp_path} before commit: {exc}")
    if not isinstance(cp, dict) or cp.get("version") != ver or cp.get("manifest_sha256") != mf_sha:
        sys.exit(f"❌ Publication checkpoint {cp_path} changed to a different manifest/version before commit; refusing finalization.")
    if cp.get("github") != "complete" or cp.get("sparkle") != "complete":
        sys.exit(f"❌ Publication checkpoint {cp_path} channel state changed before commit (github={cp.get('github')!r} sparkle={cp.get('sparkle')!r}); refusing finalization.")
    if live_cp_bytes != orig_cp_bytes and cp.get("homebrew") != "complete":
        sys.exit(f"❌ Publication checkpoint {cp_path} mutated unexpectedly during remote readback; leaving pending state untouched.")

    def _fsync_dir(dir_path):
        dfd = os.open(str(dir_path), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)

    cp["homebrew"] = "complete"
    cp_payload = json.dumps(cp, indent=2, sort_keys=True) + "\n"
    fd, tmp = tempfile.mkstemp(prefix=".pub-cp-", suffix=".tmp", dir=str(art_dir))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(cp_payload)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, cp_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _fsync_dir(art_dir)

    status_line = f"github={cp['github']} sparkle={cp['sparkle']} homebrew=complete (v{ver})\n"
    for st_path in (art_dir / f"publication-status-v{ver}.txt",):
        sfd, stmp = tempfile.mkstemp(prefix=".status-", suffix=".tmp", dir=str(art_dir))
        try:
            with os.fdopen(sfd, "w", encoding="utf-8") as sfh:
                sfh.write(status_line)
                sfh.flush()
                os.fsync(sfh.fileno())
            os.replace(stmp, st_path)
        except BaseException:
            try:
                os.unlink(stmp)
            except OSError:
                pass
            raise
        _fsync_dir(art_dir)
    latest_status = art_dir / "publication-status.txt"
    # B25-19: Match exact delimited version `(vX.Y.Z)` or `(vX.Y.Z, ...)` — never prefix-match `1.2.34` onto `1.2.345`!
    if latest_status.is_file() and re.search(rf"\(v{re.escape(ver)}(?:\)|[,\s])", latest_status.read_text(encoding="utf-8", errors="replace")):
        sfd, stmp = tempfile.mkstemp(prefix=".status-", suffix=".tmp", dir=str(art_dir))
        try:
            with os.fdopen(sfd, "w", encoding="utf-8") as sfh:
                sfh.write(status_line)
                sfh.flush()
                os.fsync(sfh.fileno())
            os.replace(stmp, latest_status)
        except BaseException:
            try:
                os.unlink(stmp)
            except OSError:
                pass
            raise
        _fsync_dir(art_dir)
finally:
    try:
        if _mf_locked:
            fcntl.flock(mf_lock_fd, fcntl.LOCK_UN)
    finally:
        os.close(mf_lock_fd)
print(f"✅ Finalized publication checkpoint for v{ver}: github=complete sparkle=complete homebrew=complete (remote tap {receipt['remote_master_oid'][:12]}).")
PY_FINALIZE_HB
    exit 0
fi

# R45 F-03: Reject redirected Git env vars and cross-checkout publication BEFORE creating
# build/artifacts, acquiring locks, writing status, or reconciling appcast recovery journals!
require_unredirected_release_checkout "$SCRIPT_DIR/.." "release publication"

mkdir -p build/artifacts
STATE_FILE="build/artifacts/publication-status.txt"
VERSIONED_STATE_FILE=""
CHECKPOINT_FILE=""
MANIFEST_PATH=""
MANIFEST_SHA256=""
HAS_DURABLE_COMPLETE_CHECKPOINT=0
DURABLE_GITHUB_STATUS="pending"
DURABLE_SPARKLE_STATUS="pending"
DURABLE_HOMEBREW_STATUS="pending"
STAGE=preflight
VERIFY_DIR=""
PRIVATE_DMG_DIR=""
PRIVATE_DMG_SNAPSHOT=""
TMP_BASELINE=""
TMP_NOTES_PATCH=""
TMP_APPCAST_DIGEST=""
TMP_PUBLIC_FEED=""
TMP_PUB_ASSET_DIR=""
COMPLETED=0
LOCK_HELD=0
CHECKOUT_LOCK_HELD=0
LOCK_ACQUIRE_ATTEMPTED=0
GITHUB_CHANNEL_STATUS="pending"
SPARKLE_CHANNEL_STATUS="pending"
HOMEBREW_CHANNEL_STATUS="pending"
NEW_FULL_VERSION="unknown"
FROZEN_TAG_OID=""
TAG_EXPECTED_SPARKLE_KEY=""
TAG_EXPECTED_FEED_URL=""
FROZEN_ED_SIGNATURE=""

atomic_write_status() {
    local target="$1"
    local line="$2"
    local tmp
    # B34-15 & B35-21: Check mktemp, payload write, atomic non-directory replacement (os.replace
    # rejects directory targets with EISDIR instead of moving inside them like `mv`), and readback!
    if [ -d "$target" ] || [ -L "$target" ]; then
        return 1
    fi
    tmp=$(mktemp "$(dirname "$target")/.status.XXXXXX") || return 1
    if ! printf '%s\n' "$line" > "$tmp"; then
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    if ! /usr/bin/perl -e '
        use strict;
        use warnings;
        use Fcntl qw(O_RDONLY);
        use File::Basename qw(dirname);
        use IO::Handle;
        my ($src, $dst, $expected) = @ARGV;
        die "target is directory or symlink\n" if -d $dst || -l $dst;
        open(my $sfh, "<:raw", $src) or die "src open failed: $!\n";
        defined($sfh->sync) or die "src sync failed: $!\n";
        close($sfh) or die "src close failed: $!\n";
        rename($src, $dst) or die "rename failed: $!\n";
        my $parent = dirname($dst);
        sysopen(my $dfh, $parent, O_RDONLY) or die "parent dir open failed: $!\n";
        defined($dfh->sync) or die "parent dir sync failed: $!\n";
        close($dfh) or die "parent dir close failed: $!\n";
        die "installed status is not regular file\n" if -l $dst || !-f $dst;
        open(my $fh, "<:raw", $dst) or die "readback open failed: $!\n";
        my $got = do { local $/; <$fh> };
        close($fh) or die "readback close failed: $!\n";
        die "readback mismatch\n" unless defined($got) && $got eq "$expected\n";
    ' -- "$tmp" "$target" "$line" 2>/dev/null; then
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

load_existing_checkpoint() {
    HAS_DURABLE_COMPLETE_CHECKPOINT=0
    DURABLE_GITHUB_STATUS="pending"
    DURABLE_SPARKLE_STATUS="pending"
    DURABLE_HOMEBREW_STATUS="pending"
    local pinned_sha="${1:-}"
    local mf_sha="$pinned_sha"
    if [ -z "$mf_sha" ]; then
        local mf_path="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
        if [ ! -f "$mf_path" ]; then
            mf_path="build/artifacts/release-manifest.json"
        fi
        if [ ! -f "$mf_path" ]; then
            return 0
        fi
        mf_sha=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$mf_path" 2>/dev/null || true)
    fi
    if [ -n "$CHECKPOINT_FILE" ] && [ -f "$CHECKPOINT_FILE" ] && [ -n "$mf_sha" ]; then
        local cp_exports=""
        local cp_rc=0
        cp_exports=$(python3 - "$CHECKPOINT_FILE" "$NEW_FULL_VERSION" "$mf_sha" <<'PY_CP_LOAD'
import json, shlex, sys
from pathlib import Path
def _strict_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out
try:
    cp = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"), object_pairs_hook=_strict_pairs)
except Exception as exc:
    sys.stderr.write(f"❌ Refusing malformed publication checkpoint {sys.argv[1]}: {exc}\n")
    raise SystemExit(2)
if isinstance(cp, dict) and cp.get("version") == sys.argv[2] and cp.get("manifest_sha256") == sys.argv[3]:
    gh = str(cp.get("github") or "pending")
    sp = str(cp.get("sparkle") or "pending")
    hb = str(cp.get("homebrew") or "pending")
    print(f"DURABLE_GITHUB_STATUS={shlex.quote(gh)}")
    print(f"DURABLE_SPARKLE_STATUS={shlex.quote(sp)}")
    print(f"DURABLE_HOMEBREW_STATUS={shlex.quote(hb)}")
    if gh == "complete" and sp == "complete":
        print("HAS_DURABLE_COMPLETE_CHECKPOINT=1")
    raise SystemExit(0)
raise SystemExit(1)
PY_CP_LOAD
        ) || cp_rc=$?
        if [ "$cp_rc" -eq 0 ]; then
            eval "$cp_exports"
        elif [ "$cp_rc" -eq 2 ]; then
            return 1
        fi
    fi
}

write_durable_checkpoint() {
    if [ "$LOCK_HELD" -ne 1 ] || [ -z "$CHECKPOINT_FILE" ] || [ -z "$MANIFEST_SHA256" ] || [ -z "$MANIFEST_PATH" ]; then
        return 0
    fi
    # B22-31: Verify the pinned manifest file on disk still matches the exact verified byte digest
    # before writing any durable channel checkpoint so a concurrent rewrite can never misattribute state.
    local live_mf_sha
    live_mf_sha=$(python3 - "$MANIFEST_PATH" "$MANIFEST_SHA256" <<'PY_CP_VERIFY_MF'
import hashlib, sys
from pathlib import Path
p = Path(sys.argv[1])
expected = sys.argv[2]
if not p.is_file() or p.is_symlink():
    sys.exit(f"❌ Pinned manifest {p} is missing or symlinked before checkpoint write; refusing durable status update.")
actual = hashlib.sha256(p.read_bytes()).hexdigest()
if actual != expected:
    sys.exit(f"❌ Pinned manifest {p} changed on disk before checkpoint write (expected {expected}, got {actual}); refusing durable status update.")
print(actual)
PY_CP_VERIFY_MF
    ) || return 1
    # Monotonically merge verified channel results per manifest so a retry never downgrades
    # a previously completed channel back to pending (B11-10, B22-32).
    local merged_exports=""
    if ! merged_exports=$(python3 - "$CHECKPOINT_FILE" "$NEW_FULL_VERSION" "$live_mf_sha" "$GITHUB_CHANNEL_STATUS" "$SPARKLE_CHANNEL_STATUS" "$HOMEBREW_CHANNEL_STATUS" <<'PY_CP_SAVE'
import json, os, shlex, sys, tempfile
from pathlib import Path

out, ver, msha, gh, sp, hb = sys.argv[1:7]
target = Path(out)
def _strict_pairs(pairs):
    out_d = {}
    for k, v in pairs:
        if k in out_d:
            raise ValueError(f"duplicate JSON key {k!r}")
        out_d[k] = v
    return out_d
prev = {}
if target.exists() or target.is_symlink():
    if target.is_symlink() or not target.is_file():
        sys.exit(f"❌ Refusing to overwrite invalid/symlinked publication checkpoint {target}.")
    try:
        parsed = json.loads(target.read_text(encoding="utf-8"), object_pairs_hook=_strict_pairs)
    except Exception as exc:
        sys.exit(f"❌ Refusing to overwrite malformed publication checkpoint {target} ({exc}); inspect and repair it first.")
    if not isinstance(parsed, dict):
        sys.exit(f"❌ Refusing to overwrite non-object publication checkpoint {target}; inspect and repair it first.")
    if parsed.get("version") == ver and parsed.get("manifest_sha256") == msha:
        prev = parsed

def merge_channel(prev_val, cur_val):
    if prev_val == "complete" or cur_val == "complete":
        return "complete"
    if prev_val == "pushed" and cur_val in ("", "pending", None):
        return "pushed"
    if cur_val and cur_val != "pending":
        return cur_val
    return prev_val or cur_val or "pending"

merged_gh = merge_channel(prev.get("github"), gh)
merged_sp = merge_channel(prev.get("sparkle"), sp)
merged_hb = merge_channel(prev.get("homebrew"), hb)

payload = json.dumps({
    "version": ver,
    "manifest_sha256": msha,
    "github": merged_gh,
    "sparkle": merged_sp,
    "homebrew": merged_hb,
}, indent=2, sort_keys=True) + "\n"
target.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".pub-cp-", suffix=".tmp", dir=str(target.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(payload)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, target)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(target.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
print(f"CONFIRMED_DURABLE_GITHUB={shlex.quote(merged_gh)}")
print(f"CONFIRMED_DURABLE_SPARKLE={shlex.quote(merged_sp)}")
print(f"CONFIRMED_DURABLE_HOMEBREW={shlex.quote(merged_hb)}")
PY_CP_SAVE
    ); then
        return 1
    fi
    # B34-02: Validate all three confirmed checkpoint outputs explicitly before updating durable state
    # (Bash disables errexit inside functions called on the left of `||`).
    local CONFIRMED_DURABLE_GITHUB=""
    local CONFIRMED_DURABLE_SPARKLE=""
    local CONFIRMED_DURABLE_HOMEBREW=""
    [ -n "$merged_exports" ] || return 1
    eval "$merged_exports" || return 1
    [ -n "$CONFIRMED_DURABLE_GITHUB" ] && [ -n "$CONFIRMED_DURABLE_SPARKLE" ] && [ -n "$CONFIRMED_DURABLE_HOMEBREW" ] || return 1
    DURABLE_GITHUB_STATUS="$CONFIRMED_DURABLE_GITHUB"
    DURABLE_SPARKLE_STATUS="$CONFIRMED_DURABLE_SPARKLE"
    DURABLE_HOMEBREW_STATUS="$CONFIRMED_DURABLE_HOMEBREW"
}

record() {
    # Persist durable verified channel checkpoints FIRST, then derive BOTH status files from the
    # confirmed durable channel values so shared status never claims completion when manifest
    # recheck or checkpoint persistence failed (B7-08, B9-11, B10-08, B11-10, B33-14, B34-02).
    local line="$1"
    local is_verified_channel="${2:-0}"
    if [ "$LOCK_HELD" -ne 1 ] && [ "$CHECKOUT_LOCK_HELD" -ne 1 ]; then
        return 0
    fi
    if [ "$is_verified_channel" -eq 1 ]; then
        write_durable_checkpoint || return 1
        if [ "$DURABLE_GITHUB_STATUS" = "complete" ] && [ "$DURABLE_SPARKLE_STATUS" = "complete" ]; then
            HAS_DURABLE_COMPLETE_CHECKPOINT=1
        fi
        local confirmed_line="github=$DURABLE_GITHUB_STATUS sparkle=$DURABLE_SPARKLE_STATUS homebrew=$DURABLE_HOMEBREW_STATUS (v$NEW_FULL_VERSION)"
        if [ -n "$VERSIONED_STATE_FILE" ] && [ "$LOCK_HELD" -eq 1 ]; then
            atomic_write_status "$VERSIONED_STATE_FILE" "$confirmed_line" || return 1
        fi
        atomic_write_status "$STATE_FILE" "$confirmed_line" || return 1
    else
        atomic_write_status "$STATE_FILE" "$line" || return 1
        if [ -n "$VERSIONED_STATE_FILE" ] && [ "$LOCK_HELD" -eq 1 ] && [ "$HAS_DURABLE_COMPLETE_CHECKPOINT" -ne 1 ]; then
            atomic_write_status "$VERSIONED_STATE_FILE" "$line" || return 1
        fi
    fi
}

cleanup() {
    if [ -n "$VERIFY_DIR" ] && [ -d "$VERIFY_DIR" ]; then
        rm -rf "$VERIFY_DIR"
    fi
    if [ -n "$PRIVATE_DMG_DIR" ] && [ -d "$PRIVATE_DMG_DIR" ]; then
        rm -rf "$PRIVATE_DMG_DIR"
    fi
    if [ -n "$TMP_BASELINE" ] && [ -f "$TMP_BASELINE" ]; then
        rm -f "$TMP_BASELINE"
    fi
    if [ -n "$TMP_NOTES_PATCH" ] && [ -f "$TMP_NOTES_PATCH" ]; then
        rm -f "$TMP_NOTES_PATCH"
    fi
    if [ -n "$TMP_APPCAST_DIGEST" ] && [ -f "$TMP_APPCAST_DIGEST" ]; then
        rm -f "$TMP_APPCAST_DIGEST"
    fi
    if [ -n "$TMP_PUBLIC_FEED" ]; then
        if [ -d "$TMP_PUBLIC_FEED" ]; then
            rm -rf "$TMP_PUBLIC_FEED"
        elif [ -f "$TMP_PUBLIC_FEED" ]; then
            rm -f "$TMP_PUBLIC_FEED"
        fi
    fi
    if [ -n "$TMP_PUB_ASSET_DIR" ] && [ -d "$TMP_PUB_ASSET_DIR" ]; then
        rm -rf "$TMP_PUB_ASSET_DIR"
    fi
    release_release_operation_lock
    LOCK_HELD=0
    CHECKOUT_LOCK_HELD=0
}

on_exit() {
    local code=$?
    trap - EXIT
    set +e
    if [ "$COMPLETED" -ne 1 ] && [ "$LOCK_HELD" -eq 1 ]; then
        if [ "$STAGE" = "homebrew" ] && [ "$GITHUB_CHANNEL_STATUS" = "complete" ] && [ "$SPARKLE_CHANNEL_STATUS" = "complete" ]; then
            if [ "$code" -eq 2 ]; then
                HOMEBREW_CHANNEL_STATUS="pending-manual-commit"
                record "github=complete sparkle=complete homebrew=pending-manual-commit (v$NEW_FULL_VERSION, exit=2)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap changes are modified locally and require manual commit/push (exit 2)." >&2
            elif [ "$code" -eq 3 ]; then
                HOMEBREW_CHANNEL_STATUS="pending-manual-push"
                record "github=complete sparkle=complete homebrew=pending-manual-push (v$NEW_FULL_VERSION, exit=3)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap commit is ready locally and awaits git push (exit 3)." >&2
            elif [ "$code" -eq 4 ]; then
                HOMEBREW_CHANNEL_STATUS="remote-conflict"
                record "github=complete sparkle=complete homebrew=remote-conflict (v$NEW_FULL_VERSION, exit=4)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap remote origin/master diverges from rendered v$NEW_FULL_VERSION casks. Inspect the remote diff manually (exit 4)." >&2
            elif [ "$code" -eq 5 ]; then
                HOMEBREW_CHANNEL_STATUS="preflight-failed"
                record "incomplete: $STAGE github=$GITHUB_CHANNEL_STATUS sparkle=$SPARKLE_CHANNEL_STATUS homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=5)" 1
                echo "GitHub and Sparkle are complete; Homebrew updater failed preflight validation (e.g. version mismatch) without modifying the tap (exit 5)." >&2
            elif [ "$code" -eq 6 ]; then
                HOMEBREW_CHANNEL_STATUS="pending-manual-finalization"
                record "github=complete sparkle=complete homebrew=pending-manual-finalization (v$NEW_FULL_VERSION, exit=6)" 1
                echo "GitHub and Sparkle are complete; Homebrew tap remote already matches v$NEW_FULL_VERSION, but the bound pending manual handoff still requires guarded receipt & checkpoint finalization. Run: ./scripts/update-homebrew-cask.sh --resume-manual \"$NEW_FULL_VERSION\" (exit 6)." >&2
            else
                record "incomplete: $STAGE github=$GITHUB_CHANNEL_STATUS sparkle=$SPARKLE_CHANNEL_STATUS homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=$code)" 1
                echo "Publication incomplete at $STAGE (exit $code). Fix the error and rerun scripts/publish-release.sh; existing assets will be verified." >&2
            fi
        elif [ "$STAGE" = "finalization" ]; then
            atomic_write_status "$STATE_FILE" "finalization=failed github=$DURABLE_GITHUB_STATUS sparkle=$DURABLE_SPARKLE_STATUS homebrew=$DURABLE_HOMEBREW_STATUS (v$NEW_FULL_VERSION, exit=$code)"
            echo "Publication finalization failed while confirming/writing durable checkpoint (exit $code); shared status was NOT marked complete." >&2
        elif [ "$STAGE" = "sparkle" ] && [ "$GITHUB_CHANNEL_STATUS" = "complete" ] && [ "$SPARKLE_CHANNEL_STATUS" = "pushed" ]; then
            record "incomplete: $STAGE github=complete sparkle=pushed homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=$code)" 1
            echo "GitHub is complete and Sparkle appcast.xml was pushed to origin/master, but public Sparkle feed readback has not verified yet (exit $code). Wait for propagation or inspect $TAG_EXPECTED_FEED_URL and rerun scripts/publish-release.sh." >&2
        else
            record "incomplete: $STAGE github=$GITHUB_CHANNEL_STATUS sparkle=$SPARKLE_CHANNEL_STATUS homebrew=$HOMEBREW_CHANNEL_STATUS (v$NEW_FULL_VERSION, exit=$code)"
            echo "Publication incomplete at $STAGE (exit $code). Fix the error and rerun scripts/publish-release.sh; existing assets will be verified." >&2
        fi
    elif [ "$COMPLETED" -ne 1 ] && [ "$CHECKOUT_LOCK_HELD" -eq 1 ] && [ "$STAGE" != "repo-validation" ]; then
        # Checkout lock is held and target repo validated (no active sibling publisher): safe to invalidate stale shared status (P3-13, B9-11).
        atomic_write_status "$STATE_FILE" "incomplete: $STAGE (v$NEW_FULL_VERSION, exit=$code)"
    elif [ "$COMPLETED" -ne 1 ]; then
        # Never overwrite shared publication-status.txt without holding the checkout lock or on invalid repo args;
        # write an isolated per-attempt preflight notice instead (B9-11).
        atomic_write_status "build/artifacts/publication-preflight-failed-$$.txt" "incomplete: $STAGE (v$NEW_FULL_VERSION, exit=$code)"
    fi
    cleanup
    exit "$code"
}
trap on_exit EXIT

# Acquire repo-independent checkout lock (FD 7) FIRST before validating .version or RELEASE_TARGET_REPO
# so a failing concurrent invocation can never overwrite an active publisher's status file (B9-11).
LOCK_ACQUIRE_ATTEMPTED=1
acquire_checkout_release_lock ""
CHECKOUT_LOCK_HELD=1

if [ ! -f .version ]; then
    echo "❌ Missing .version file" >&2
    exit 1
fi
NEW_FULL_VERSION=$(tr -d '[:space:]' < .version)
if ! [[ "$NEW_FULL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Invalid version in .version: '$NEW_FULL_VERSION'" >&2
    exit 1
fi
# B02: Check explicit expected version under the checkout lock BEFORE any remote/external writes
# so historical recovery can never accidentally promote a newer version prepared in `.version`!
if [ "$EXPECTED_VERSION_SET" -eq 1 ] && [ "$NEW_FULL_VERSION" != "$EXPECTED_VERSION" ]; then
    echo "❌ Refusing publication: checkout .version is v$NEW_FULL_VERSION, expected v$EXPECTED_VERSION." >&2
    echo "   For historical Homebrew recovery of v$EXPECTED_VERSION, use update-homebrew-cask.sh --resume-manual $EXPECTED_VERSION or publish-release.sh --finalize-homebrew $EXPECTED_VERSION." >&2
    exit 1
fi

TAG="v$NEW_FULL_VERSION"
DMG_PATH="build/artifacts/v${NEW_FULL_VERSION}/FluxMarkdown.dmg"
if [ ! -f "$DMG_PATH" ]; then
    DMG_PATH="build/artifacts/FluxMarkdown.dmg"
fi
MACPORTS_TARBALL="build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz"
RELEASE_NOTES_FILE="release_notes_tmp.md"
VERSIONED_STATE_FILE="build/artifacts/publication-status-v${NEW_FULL_VERSION}.txt"
CHECKPOINT_FILE="build/artifacts/publication-checkpoint-v${NEW_FULL_VERSION}.json"

STAGE="repo-validation"
resolve_canonical_release_repo
# Formal publication pins the canonical Homebrew tap identity and rejects local-origin bypasses (B11-15).
if [ "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" = "1" ]; then
    echo "❌ Error: FLUX_ALLOW_LOCAL_TAP_ORIGIN=1 is forbidden during formal release publication." >&2
    exit 1
fi
CANONICAL_HOMEBREW_TAP_REPO="xykong/homebrew-tap"
if [ -n "${HOMEBREW_TAP_REPO:-}" ]; then
    if [ "$(printf '%s' "$HOMEBREW_TAP_REPO" | tr '[:upper:]' '[:lower:]')" != "$CANONICAL_HOMEBREW_TAP_REPO" ]; then
        echo "❌ Error: Alternate HOMEBREW_TAP_REPO '$HOMEBREW_TAP_REPO' is forbidden during formal release publication (expected $CANONICAL_HOMEBREW_TAP_REPO)." >&2
        exit 1
    fi
fi
if [ "$FEED_ONLY" -ne 1 ] && [ -n "${HOMEBREW_TAP_DIR:-}" ]; then
    verify_origin_matches_target_repo "$CANONICAL_HOMEBREW_TAP_REPO" "$HOMEBREW_TAP_DIR"
fi
STAGE="preflight"
validate_git_index_lock_timeout
verify_origin_matches_target_repo
acquire_release_operation_lock "$TARGET_REPO" "$NEW_FULL_VERSION"
LOCK_HELD=1
load_existing_checkpoint
record "in-progress: $STAGE (v$NEW_FULL_VERSION)"

# Verify branch, staged cleanliness, and unstaged cleanliness before any remote mutation.
CURRENT_BRANCH=$(git branch --show-current)
if [ "$CURRENT_BRANCH" != "master" ]; then
    echo "❌ Refusing publication from non-master branch: '${CURRENT_BRANCH:-detached}'" >&2
    exit 1
fi

STAGED_NON_APPCAST=$(git diff --cached --name-only | awk '$0 != "appcast.xml" && $0 != ""')
if [ -n "$STAGED_NON_APPCAST" ]; then
    echo "❌ Refusing publication with unrelated staged files:" >&2
    printf '%s\n' "$STAGED_NON_APPCAST" >&2
    exit 1
fi

UNSTAGED_NON_APPCAST=$(git diff --name-only | awk '$0 != "appcast.xml" && $0 != ""')
if [ -n "$UNSTAGED_NON_APPCAST" ]; then
    echo "❌ Refusing publication with unrelated unstaged modifications (e.g. CHANGELOG.md):" >&2
    printf '%s\n' "$UNSTAGED_NON_APPCAST" >&2
    exit 1
fi

# B29-08: Reconcile any interrupted appcast.xml commit-to-index transition recorded in
# `build/artifacts/.appcast-commit-intent.json` BEFORE preflight validation, repairing ONLY the
# exact intermediate state (HEAD == new_commit, tree & worktree match recorded blob/mode, live
# stage-0 still equals orig_idx) atomically under Git's `index.lock`!
python3 - "$SCRIPT_DIR" <<'PY_RECONCILE_APPCAST_INTENT'
import hashlib, json, os, stat, subprocess, sys
from pathlib import Path

script_dir = Path(sys.argv[1]).resolve()
marker = Path('build/artifacts/.appcast-commit-intent.json')
if not marker.is_file() or marker.is_symlink():
    raise SystemExit(0)
try:
    rec = json.loads(marker.read_text(encoding='utf-8'))
except (json.JSONDecodeError, ValueError, TypeError, OSError) as exc:
    sys.exit(f'❌ Unreadable Sparkle appcast commit intent {marker} ({exc}); resolve manually before publishing.')
if not isinstance(rec, dict) or rec.get('path') != 'appcast.xml':
    sys.exit(f'❌ Malformed Sparkle appcast commit intent {marker}; resolve manually before publishing.')

def git_out(*args: str) -> str:
    return subprocess.check_output(['git', *args], text=True)

cur_head = git_out('rev-parse', '--verify', 'HEAD').strip()
if cur_head == rec.get('old_head'):
    marker.unlink(missing_ok=True)
    raise SystemExit(0)
if cur_head != rec.get('new_commit'):
    raise SystemExit(0)

head_lines = [l for l in git_out('ls-tree', 'HEAD', '--', 'appcast.xml').splitlines() if l.strip()]
if len(head_lines) != 1:
    raise SystemExit(0)
hm = head_lines[0].split('\t', 1)[0].split()
if len(hm) < 3 or hm[0] != rec.get('head_mode') or hm[2] != rec.get('blob_oid'):
    raise SystemExit(0)
p = Path('appcast.xml')
if not p.is_file() or p.is_symlink():
    raise SystemExit(0)
st = os.lstat(p)
wt_mode = '100755' if (st.st_mode & 0o111) else '100644'
if wt_mode != rec.get('head_mode') or hashlib.sha256(p.read_bytes()).hexdigest() != rec.get('expected_sha256'):
    raise SystemExit(0)

_gis_ns = {}
if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
    exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_ns)
else:
    sys.path.insert(0, str(script_dir))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)
sync_git_index_entries_atomically = _gis_ns['sync_git_index_entries_atomically']
verify_live_index_reconciled = _gis_ns['verify_live_index_reconciled']
parse_git_index_lock_timeout = _gis_ns['parse_git_index_lock_timeout']
if os.environ.get('FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_READY_FILE'):
    Path(os.environ['FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_READY_FILE']).write_text('ready\n', encoding='utf-8')
if os.environ.get('FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_RELEASE_FILE'):
    import time as _t_ac
    _dl_ac = _t_ac.monotonic() + 10.0
    while _t_ac.monotonic() < _dl_ac and not Path(os.environ['FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_RELEASE_FILE']).exists():
        _t_ac.sleep(0.02)
sync_entries = {
    'appcast.xml': {
        'orig_idx_mode': rec['orig_idx_mode'],
        'orig_idx_oid': rec['orig_idx_oid'],
        'new_mode': rec['head_mode'],
        'new_oid': rec['blob_oid'],
    }
}
lock_to = parse_git_index_lock_timeout()
sync_ok, _ = sync_git_index_entries_atomically(
    '.', sync_entries, lock_timeout=lock_to, marker_hint=marker,
    expected_branch_ref='refs/heads/master', expected_head_oid=cur_head,
)
if not sync_ok:
    sys.exit(
        f'❌ Could not acquire Git index lock to reconcile interrupted appcast.xml commit; '
        f'retaining {marker} for retry.'
    )
reconciled, _ = verify_live_index_reconciled('.', sync_entries)
if not reconciled:
    sys.exit(
        f'❌ Live Git index for appcast.xml still holds stale pre-commit entry after reconciliation; '
        f'retaining {marker}.'
    )
marker.unlink(missing_ok=True)
sys.stderr.write('ℹ️  Reconciled interrupted Git index update for committed appcast.xml.\n')
PY_RECONCILE_APPCAST_INTENT

# B19-11 & B27-16: Pin and validate HEAD, stage-0 index, and working-tree type/mode/blob of
# appcast.xml BEFORE generate-appcast.sh so a staged mode-only edit (`--chmod=+x`) or worktree
# mode edit can NEVER be silently consumed or published!
PREFLIGHT_APPCAST_META=$(python3 - <<'PY_PREFLIGHT_APPCAST'
import hashlib, os, shlex, stat, subprocess, sys
from pathlib import Path

def git_out(*args: str) -> str:
    return subprocess.check_output(['git', *args], text=True)

head_lines = [l for l in git_out('ls-tree', 'HEAD', '--', 'appcast.xml').splitlines() if l.strip()]
if len(head_lines) != 1:
    sys.exit(f'❌ Refusing publication: unexpected HEAD tree entry for appcast.xml: {head_lines!r}')
head_parts = head_lines[0].split('\t', 1)[0].split()
head_mode, head_type, head_oid = head_parts[0], head_parts[1], head_parts[2]
if head_type != 'blob' or head_mode != '100644':
    sys.exit(f'❌ Refusing publication: unexpected HEAD type/mode for appcast.xml ({head_type} {head_mode}); expected blob 100644.')

stage_lines = [l for l in git_out('ls-files', '--stage', '--', 'appcast.xml').splitlines() if l.strip()]
if len(stage_lines) != 1:
    sys.exit(f'❌ Refusing publication: unmerged or unexpected git index state for appcast.xml: {stage_lines!r}')
idx_parts = stage_lines[0].split('\t', 1)[0].split()
if len(idx_parts) < 3 or idx_parts[2] != '0':
    sys.exit(f'❌ Refusing publication: non-stage-0 git index entry for appcast.xml: {stage_lines[0]!r}')
idx_mode, idx_oid = idx_parts[0], idx_parts[1]
if idx_mode != head_mode:
    sys.exit(
        f'❌ Refusing publication: staged index mode of appcast.xml ({idx_mode}) differs from HEAD mode ({head_mode}); '
        'preserving staged mode edit untouched.'
    )

p = Path('appcast.xml')
st = os.lstat(p)
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    sys.exit('❌ Refusing publication: working-tree appcast.xml is not a regular file.')
wt_mode = '100755' if (st.st_mode & 0o111) else '100644'
if wt_mode != head_mode:
    sys.exit(
        f'❌ Refusing publication: working-tree mode of appcast.xml ({wt_mode}) differs from HEAD mode ({head_mode}); '
        'preserving working-tree mode edit untouched.'
    )

idx_sha = hashlib.sha256(subprocess.check_output(['git', 'show', ':0:appcast.xml'])).hexdigest()
head_sha = hashlib.sha256(subprocess.check_output(['git', 'show', 'HEAD:appcast.xml'])).hexdigest()
work_sha = hashlib.sha256(p.read_bytes()).hexdigest()
if idx_sha != head_sha and idx_sha != work_sha:
    sys.exit(
        '❌ Refusing publication: staged index contents of appcast.xml differ from both HEAD and working tree; '
        'preserve or resolve your staged appcast.xml changes first.'
    )
print(f'PREFLIGHT_INDEX_APPCAST_SHA={shlex.quote(idx_sha)}')
print(f'PREFLIGHT_HEAD_APPCAST_SHA={shlex.quote(head_sha)}')
print(f'PREFLIGHT_WORK_APPCAST_SHA={shlex.quote(work_sha)}')
print(f'PREFLIGHT_HEAD_APPCAST_MODE={shlex.quote(head_mode)}')
print(f'PREFLIGHT_INDEX_APPCAST_MODE={shlex.quote(idx_mode)}')
print(f'PREFLIGHT_INDEX_APPCAST_OID={shlex.quote(idx_oid)}')
PY_PREFLIGHT_APPCAST
)
eval "$PREFLIGHT_APPCAST_META"

# B18-07: Validate EVERY individual commit in base..tip for --feed-only recovery using linear
# ancestry + NUL-delimited per-commit diff-tree so canceling local commits (e.g. add+revert README)
# can NEVER be pushed to origin/master alongside appcast.xml!
verify_feed_only_commit_range() {
    local base_oid="$1"
    local tip_oid="$2"
    python3 - "$base_oid" "$tip_oid" <<'PY_FEED_RANGE'
import subprocess, sys

base_oid, tip_oid = sys.argv[1:3]
if base_oid == tip_oid:
    raise SystemExit(0)
if subprocess.run(["git", "merge-base", "--is-ancestor", base_oid, tip_oid]).returncode != 0:
    sys.exit(f"❌ Refusing --feed-only recovery: {base_oid[:12]} is not an ancestor of {tip_oid[:12]}.")
commits = [
    line.strip()
    for line in subprocess.check_output(["git", "rev-list", "--reverse", f"{base_oid}..{tip_oid}"], text=True).splitlines()
    if line.strip()
]
for oid in commits:
    parents = subprocess.check_output(["git", "show", "-s", "--format=%P", oid], text=True).strip().split()
    if len(parents) != 1:
        sys.exit(f"❌ Refusing --feed-only recovery with non-linear/merge commit {oid[:12]} after origin/master ({base_oid[:12]}).")
    raw_paths = subprocess.check_output(
        ["git", "diff-tree", "--no-commit-id", "--name-only", "-r", "-z", "--root", oid]
    )
    paths = [p.decode("utf-8", "surrogateescape") for p in raw_paths.split(b"\0") if p]
    disallowed = [p for p in paths if p != "appcast.xml"]
    if disallowed:
        sys.exit(
            f"❌ Refusing --feed-only recovery: local commit {oid[:12]} after origin/master ({base_oid[:12]}) "
            f"touches non-appcast file(s): {', '.join(disallowed)}"
        )
PY_FEED_RANGE
}

# Verify appcast.xml baseline against the verified release tag (normal mode) or current origin/master
# (--feed-only recovery after an already-published GitHub release when origin/master moved later, B16-01).
# B22-31: Capture ONE verified manifest snapshot (path, raw byte digest, and parsed fields) directly
# from release-manifest.py verify --print-snapshot so later stages and checkpoints bind identically.
PREFLIGHT_HEAD_OID=$(git rev-parse --verify HEAD)
TMP_BASELINE=$(mktemp)
MANIFEST_SNAPSHOT_JSON=""
if [ "$FEED_ONLY" -eq 1 ]; then
    FEED_BASE_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
    if [ -z "$FEED_BASE_OID" ] || ! [[ "$FEED_BASE_OID" =~ ^[0-9a-f]{40}$ ]]; then
        echo "❌ Remote refs/heads/master is unavailable on origin; cannot perform --feed-only recovery." >&2
        exit 1
    fi
    if ! git cat-file -e "${FEED_BASE_OID}^{commit}" 2>/dev/null || ! git merge-base --is-ancestor "$FEED_BASE_OID" "$PREFLIGHT_HEAD_OID" 2>/dev/null; then
        echo "❌ Local HEAD is not descended from remote origin/master ($FEED_BASE_OID); fetch and fast-forward/rebase master before running --feed-only." >&2
        exit 1
    fi
    git show "${FEED_BASE_OID}:appcast.xml" > "$TMP_BASELINE"
    python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" appcast.xml "$NEW_FULL_VERSION"
    # Verify artifacts & tag bindings without rejecting unrelated post-tag source commits already on origin/master;
    # require that the release tag commit is in HEAD's ancestry and every commit in FEED_BASE_OID..HEAD only touches appcast.xml.
    TAG_COMMIT_OID=$(git rev-parse --verify "refs/tags/${TAG}^{commit}")
    if ! git merge-base --is-ancestor "$TAG_COMMIT_OID" "$PREFLIGHT_HEAD_OID" 2>/dev/null; then
        echo "❌ Refusing --feed-only recovery: tag $TAG ($TAG_COMMIT_OID) is not an ancestor of HEAD." >&2
        exit 1
    fi
    MANIFEST_SNAPSHOT_JSON=$(python3 "$SCRIPT_DIR/release-manifest.py" verify --history-commit "$TAG_COMMIT_OID" --feed-base "$FEED_BASE_OID" --print-snapshot)
    verify_feed_only_commit_range "$FEED_BASE_OID" "$PREFLIGHT_HEAD_OID"
else
    git show "refs/tags/${TAG}:appcast.xml" > "$TMP_BASELINE"
    python3 "$SCRIPT_DIR/write-appcast-item.py" --verify-baseline "$TMP_BASELINE" appcast.xml "$NEW_FULL_VERSION"
    # B18-06: Validate explicit PREFLIGHT_HEAD_OID (including outgoing macports/Portfile and full
    # post-tag history) BEFORE any GitHub draft creation, upload, or promotion!
    MANIFEST_SNAPSHOT_JSON=$(python3 "$SCRIPT_DIR/release-manifest.py" verify --target-commit "$PREFLIGHT_HEAD_OID" --print-snapshot)
fi

MANIFEST_EXPORTS=$(python3 - "$MANIFEST_SNAPSHOT_JSON" "$DMG_PATH" "$MACPORTS_TARBALL" "$RELEASE_NOTES_FILE" <<'PY'
import json, shlex, sys

snap = json.loads(sys.argv[1])
dmg, tar, notes = sys.argv[2:5]
manifest = snap['manifest']
sha = manifest['sha256']
if 'dmg_path' in manifest and manifest.get('dmg_path') is not None:
    bound_dmg = manifest.get('dmg_path')
    if not isinstance(bound_dmg, str) or not bound_dmg.strip():
        sys.exit(f'Manifest has invalid dmg_path: {bound_dmg!r}')
else:
    dmg_keys = [k for k in sha.keys() if isinstance(k, str) and k.endswith('.dmg')]
    if len(dmg_keys) != 1:
        sys.exit(f'Manifest omits dmg_path and has ambiguous/missing .dmg entries in sha256: {dmg_keys!r}')
    bound_dmg = dmg_keys[0]
dmg = bound_dmg or dmg
print(f"MANIFEST_PATH={shlex.quote(snap['manifest_path'])}")
print(f"MANIFEST_SHA256={shlex.quote(snap['manifest_sha256'])}")
print(f"DMG_PATH={shlex.quote(dmg)}")
print(f"FROZEN_COMMIT={shlex.quote(manifest['commit'])}")
print(f"FROZEN_TAG_OID={shlex.quote(str(manifest.get('tag_oid') or ''))}")
print(f"FROZEN_DMG_SHA256={shlex.quote(sha[dmg])}")
print(f"FROZEN_TARBALL_SHA256={shlex.quote(sha[tar])}")
print(f"FROZEN_NOTES_SHA256={shlex.quote(sha[notes])}")
PY
)
eval "$MANIFEST_EXPORTS"
# B24-02: Enforce canonical public DMG asset basename `FluxMarkdown.dmg` BEFORE creating any
# GitHub draft or uploading assets so the published asset URL matches Sparkle appcast & Homebrew!
if [ "$(basename "$DMG_PATH")" != "FluxMarkdown.dmg" ]; then
    echo "❌ Refusing publication: manifest binds DMG basename '$(basename "$DMG_PATH")' ($DMG_PATH), but public download URLs, Sparkle appcast, and Homebrew cask require 'FluxMarkdown.dmg'." >&2
    exit 1
fi
load_existing_checkpoint "$MANIFEST_SHA256"

verify_pinned_manifest_snapshot() {
    local target_oid="$1"
    if [ "$FEED_ONLY" -eq 1 ]; then
        python3 "$SCRIPT_DIR/release-manifest.py" verify \
            --history-commit "$EXPECTED_COMMIT" \
            --feed-base "$FEED_BASE_OID" \
            --expected-manifest-sha256 "$MANIFEST_SHA256"
    else
        python3 "$SCRIPT_DIR/release-manifest.py" verify \
            --target-commit "$target_oid" \
            --expected-manifest-sha256 "$MANIFEST_SHA256"
    fi
}

# Require exact local refs/tags/$TAG^{commit} and exact tag object OID when bound (B11-29).
EXPECTED_TAG_OID=$(git rev-parse --verify "refs/tags/$TAG")
EXPECTED_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
if [ "$EXPECTED_COMMIT" != "$FROZEN_COMMIT" ]; then
    echo "❌ Local tag refs/tags/$TAG ($EXPECTED_COMMIT) differs from frozen manifest commit ($FROZEN_COMMIT)" >&2
    exit 1
fi
if [ -n "$FROZEN_TAG_OID" ] && [ "$EXPECTED_TAG_OID" != "$FROZEN_TAG_OID" ]; then
    echo "❌ Local tag object refs/tags/$TAG ($EXPECTED_TAG_OID) differs from frozen manifest tag_oid ($FROZEN_TAG_OID)" >&2
    exit 1
fi

# B22-33: Resolve the expected Sparkle configuration ONCE from the verified release tag so
# verify-release-entitlements.sh, generate-appcast.sh, Ed25519 verification, and public feed
# readback all validate against the exact tagged configuration rather than a later master checkout.
EXPECTED_CANONICAL_FEED_URL="https://raw.githubusercontent.com/${TARGET_REPO}/master/appcast.xml"
TAG_PLIST_BYTES_TMP=$(mktemp)
if ! git show "refs/tags/${TAG}:Sources/Markdown/Info.plist" > "$TAG_PLIST_BYTES_TMP" 2>/dev/null || [ ! -s "$TAG_PLIST_BYTES_TMP" ]; then
    rm -f "$TAG_PLIST_BYTES_TMP"
    echo "❌ Missing Sources/Markdown/Info.plist in verified tag refs/tags/$TAG; cannot resolve expected Sparkle configuration." >&2
    exit 1
fi
TAG_SPARKLE_EXPORTS=$(python3 - "$TAG_PLIST_BYTES_TMP" "$EXPECTED_CANONICAL_FEED_URL" <<'PY_TAG_SPARKLE'
import base64, plistlib, shlex, sys
from pathlib import Path

plist_path = Path(sys.argv[1])
canonical_feed = sys.argv[2]
info = plistlib.loads(plist_path.read_bytes())
pub_key = info.get("SUPublicEDKey")
feed_url = info.get("SUFeedURL")
if not isinstance(pub_key, str) or not pub_key.strip() or pub_key == "SPARKLE_PUBLIC_KEY_PLACEHOLDER":
    sys.exit(f"❌ Missing or placeholder SUPublicEDKey in tagged Sources/Markdown/Info.plist: {pub_key!r}")
try:
    decoded = base64.b64decode(pub_key, validate=True)
except Exception as exc:
    sys.exit(f"❌ Invalid base64 SUPublicEDKey in tagged Sources/Markdown/Info.plist: {exc}")
if len(decoded) != 32:
    sys.exit(f"❌ Tagged SUPublicEDKey must decode to 32 bytes, got {len(decoded)}")
if not isinstance(feed_url, str) or feed_url != canonical_feed:
    sys.exit(f"❌ Tagged SUFeedURL mismatch: expected {canonical_feed!r}, got {feed_url!r}")
print(f"TAG_EXPECTED_SPARKLE_KEY={shlex.quote(pub_key)}")
print(f"TAG_EXPECTED_FEED_URL={shlex.quote(feed_url)}")
PY_TAG_SPARKLE
)
rm -f "$TAG_PLIST_BYTES_TMP"
eval "$TAG_SPARKLE_EXPORTS"

verify_remote_tag_matches_commit() {
    local remote_info remote_tag_oid remote_commit
    remote_info=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")
    remote_tag_oid=$(printf '%s\n' "$remote_info" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
    remote_commit=$(printf '%s\n' "$remote_info" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null \
        || printf '%s\n' "$remote_tag_oid")
    if [ -z "$remote_commit" ]; then
        echo "❌ Remote tag refs/tags/$TAG does not exist on origin; refusing publication." >&2
        exit 1
    fi
    if [ "$remote_commit" != "$EXPECTED_COMMIT" ]; then
        echo "❌ Remote tag refs/tags/$TAG ($remote_commit) does not match prepared commit ($EXPECTED_COMMIT)" >&2
        exit 1
    fi
    if [ -n "$FROZEN_TAG_OID" ] && [ "$remote_tag_oid" != "$FROZEN_TAG_OID" ]; then
        echo "❌ Remote tag object refs/tags/$TAG ($remote_tag_oid) differs from frozen manifest tag_oid ($FROZEN_TAG_OID)" >&2
        exit 1
    fi
}

verify_remote_master_pushable_for_sparkle() {
    local remote_master_oid
    remote_master_oid=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
    if [ -z "$remote_master_oid" ] || ! [[ "$remote_master_oid" =~ ^[0-9a-f]{40}$ ]]; then
        echo "❌ Remote refs/heads/master is unavailable or invalid on origin ('${remote_master_oid:-<empty>}'); refusing publication before mutating GitHub." >&2
        exit 1
    fi
    if ! git cat-file -e "${remote_master_oid}^{commit}" 2>/dev/null \
       || ! git merge-base --is-ancestor "$remote_master_oid" HEAD 2>/dev/null; then
        echo "❌ Remote origin/master ($remote_master_oid) has diverged from local HEAD ($(git rev-parse HEAD)); pushing the Sparkle feed commit would fail non-fast-forward." >&2
        echo "   Refusing to create or promote the GitHub release while origin/master is diverged." >&2
        echo "   If the GitHub release was already published earlier, fetch origin/master, update master cleanly, and run: scripts/publish-release.sh --feed-only" >&2
        exit 1
    fi
}

verify_remote_tag_matches_commit
verify_remote_master_pushable_for_sparkle
verify_github_repo_access

# B22-25 & B23-18: Create private immutable snapshots of ALL THREE release inputs (DMG, MacPorts
# tarball, and release_notes_tmp.md) verified ONCE against the frozen manifest digests and pass
# ONLY those frozen snapshot paths through entitlement checks, appcast, draft creation, repair,
# readback verification, and Homebrew!
PRIVATE_DMG_DIR=$(umask 077 && mktemp -d)
PRIVATE_DMG_SNAPSHOT="$PRIVATE_DMG_DIR/$(basename "$DMG_PATH")"
PRIVATE_TARBALL_SNAPSHOT="$PRIVATE_DMG_DIR/$(basename "$MACPORTS_TARBALL")"
PRIVATE_NOTES_SNAPSHOT="$PRIVATE_DMG_DIR/release_notes_tmp.md"
make_private_dmg_snapshot "$DMG_PATH" "$PRIVATE_DMG_SNAPSHOT"
make_private_dmg_snapshot "$MACPORTS_TARBALL" "$PRIVATE_TARBALL_SNAPSHOT"
make_private_dmg_snapshot "$RELEASE_NOTES_FILE" "$PRIVATE_NOTES_SNAPSHOT"
chmod 400 "$PRIVATE_DMG_SNAPSHOT" "$PRIVATE_TARBALL_SNAPSHOT" "$PRIVATE_NOTES_SNAPSHOT" 2>/dev/null || true
python3 - "$PRIVATE_DMG_SNAPSHOT" "$FROZEN_DMG_SHA256" "$PRIVATE_TARBALL_SNAPSHOT" "$FROZEN_TARBALL_SHA256" "$PRIVATE_NOTES_SNAPSHOT" "$FROZEN_NOTES_SHA256" <<'PY_VERIFY_SNAPS'
import hashlib, sys
from pathlib import Path
pairs = [
    ("DMG snapshot", Path(sys.argv[1]), sys.argv[2]),
    ("MacPorts tarball snapshot", Path(sys.argv[3]), sys.argv[4]),
    ("release notes snapshot", Path(sys.argv[5]), sys.argv[6]),
]
for label, path, expected in pairs:
    if path.is_symlink() or not path.is_file():
        sys.exit(f"❌ Private {label} missing or invalid: {path}")
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != expected:
        sys.exit(f"❌ Private {label} SHA-256 ({actual}) differs from frozen manifest digest ({expected}); refusing publication.")
PY_VERIFY_SNAPS

# B23-01: Resolve expected install-flux-markdown.sh blob digest from pinned release commit and
# verify the mounted DMG installer script against it during publication entitlement verification!
TAG_EXPECTED_INSTALLER_SHA=""
if git cat-file -e "${EXPECTED_COMMIT}:scripts/install-flux-markdown.sh" 2>/dev/null; then
    TAG_EXPECTED_INSTALLER_SHA=$(git show "${EXPECTED_COMMIT}:scripts/install-flux-markdown.sh" | shasum -a 256 | awk '{print $1}')
fi

VERIFY_ENT_ARGS=(
    --expected-version "$NEW_FULL_VERSION"
    --expected-sparkle-key "$TAG_EXPECTED_SPARKLE_KEY"
    --expected-feed-url "$TAG_EXPECTED_FEED_URL"
)
if [ -n "$TAG_EXPECTED_INSTALLER_SHA" ]; then
    VERIFY_ENT_ARGS+=(--expected-installer-sha256 "$TAG_EXPECTED_INSTALLER_SHA")
fi
./scripts/verify-release-entitlements.sh "${VERIFY_ENT_ARGS[@]}" "$PRIVATE_DMG_SNAPSHOT"
# B20-02 & B22-25: Compute exact expected artifact delivery metadata from the verified private DMG
# snapshot and bind FROZEN_APPCAST_SHA256 to the exact bytes written or matched UNDER the appcast lock!
EXPECTED_DMG_LENGTH=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$PRIVATE_DMG_SNAPSHOT")
EXPECTED_BUILD_NUM=$(printf '%s' "$NEW_FULL_VERSION" | cut -d'.' -f3)
EXPECTED_ENCLOSURE_URL="https://github.com/${TARGET_REPO}/releases/download/${TAG}/FluxMarkdown.dmg"
EXPECTED_RELEASE_LINK="https://github.com/${TARGET_REPO}/releases/tag/${TAG}"
TMP_APPCAST_DIGEST=$(mktemp)
APPCAST_NONINTERACTIVE="${FLUX_NONINTERACTIVE:-0}"
if [ "$NON_INTERACTIVE" -eq 1 ] || [ "$AUTO_YES" -eq 1 ]; then
    APPCAST_NONINTERACTIVE=1
fi
# Fail before making a release public if signing key/packaged key/tag changelog or appcast conflicts occur.
FLUX_NONINTERACTIVE="$APPCAST_NONINTERACTIVE" \
FLUX_EXPECTED_DMG_SHA256="$FROZEN_DMG_SHA256" \
EXPECTED_FEED_URL="$TAG_EXPECTED_FEED_URL" \
APPCAST_REQUIRE_PACKAGED_KEY=1 \
APPCAST_REQUIRE_TAG_CHANGELOG=1 \
APPCAST_DIGEST_OUT="$TMP_APPCAST_DIGEST" \
    ./scripts/generate-appcast.sh --from-tag --require-packaged-key "$PRIVATE_DMG_SNAPSHOT"
FROZEN_APPCAST_SHA256=$(tr -d '[:space:]' < "$TMP_APPCAST_DIGEST" 2>/dev/null || true)
if ! [[ "$FROZEN_APPCAST_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "❌ Appcast generation did not record a verified locked SHA-256 digest ('$FROZEN_APPCAST_SHA256'); refusing publication." >&2
    exit 1
fi
python3 "$SCRIPT_DIR/write-appcast-item.py" \
    --verify-baseline "$TMP_BASELINE" \
    --require-target \
    --expected-sha256 "$FROZEN_APPCAST_SHA256" \
    --expected-enclosure-url "$EXPECTED_ENCLOSURE_URL" \
    --expected-enclosure-length "$EXPECTED_DMG_LENGTH" \
    --expected-build "$EXPECTED_BUILD_NUM" \
    --expected-link "$EXPECTED_RELEASE_LINK" \
    appcast.xml "$NEW_FULL_VERSION"

extract_appcast_target_ed_signature() {
    local feed_file="$1"
    local expected_feed_sha="$2"
    python3 - "$feed_file" "$NEW_FULL_VERSION" "$expected_feed_sha" "$EXPECTED_ENCLOSURE_URL" "$EXPECTED_DMG_LENGTH" <<'PY_EDSIG'
import hashlib, sys
import xml.etree.ElementTree as ET
from pathlib import Path

feed_path, version, expected_sha, expected_url, expected_len = sys.argv[1:6]
raw = Path(feed_path).read_bytes()
actual_sha = hashlib.sha256(raw).hexdigest()
if expected_sha and actual_sha != expected_sha:
    sys.exit(f"❌ Feed {feed_path} changed during signature extraction (expected {expected_sha}, got {actual_sha})")
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
root = ET.fromstring(raw)
matches = []
for item in root.findall("./channel/item"):
    sv = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
    if sv is not None and (sv.text or "").strip() == version:
        matches.append(item)
if len(matches) != 1:
    sys.exit(f"❌ Expected exactly 1 target item for v{version} in {feed_path}, found {len(matches)}")
enc = matches[0].find("enclosure")
if enc is None:
    sys.exit(f"❌ Missing <enclosure> for v{version} in {feed_path}")
if (enc.attrib.get("url") or "").strip() != expected_url:
    sys.exit(f"❌ Enclosure URL mismatch for v{version}: {enc.attrib.get('url')!r}")
if (enc.attrib.get("length") or "").strip() != expected_len:
    sys.exit(f"❌ Enclosure length mismatch for v{version}: {enc.attrib.get('length')!r}")
ed_sig = (enc.attrib.get(f"{{{SPARKLE_NS}}}edSignature") or "").strip()
if not ed_sig:
    sys.exit(f"❌ Missing sparkle:edSignature on target enclosure for v{version}")
print(ed_sig)
PY_EDSIG
}

# B22-25: Bind target sparkle:edSignature cryptographically to PRIVATE_DMG_SNAPSHOT (and re-verify
# against the GitHub-downloaded DMG bytes before committing/pushing appcast.xml).
FROZEN_ED_SIGNATURE=$(extract_appcast_target_ed_signature appcast.xml "$FROZEN_APPCAST_SHA256")
if [ ! -f "$SCRIPT_DIR/verify-ed25519.py" ]; then
    echo "❌ Missing required Ed25519 verifier: $SCRIPT_DIR/verify-ed25519.py" >&2
    exit 1
fi
python3 "$SCRIPT_DIR/verify-ed25519.py" "$PRIVATE_DMG_SNAPSHOT" "$FROZEN_ED_SIGNATURE" "$TAG_EXPECTED_SPARKLE_KEY"

STAGE=github
ASSETS=("$PRIVATE_DMG_SNAPSHOT" "$PRIVATE_TARBALL_SNAPSHOT")
VERIFY_DIR=$(mktemp -d)
FROZEN_ASSET_SNAPSHOT=""

verify_release_metadata_by_id() {
    local release_id="$1"
    local expected_mode="$2" # draft | published | just-published
    local expected_snapshot="${3:-}"
    local rel_json
    rel_json=$(gh api "repos/$TARGET_REPO/releases/$release_id")
    python3 - "$rel_json" "$release_id" "$TAG" "$expected_mode" "$PRIVATE_NOTES_SNAPSHOT" "$FROZEN_NOTES_SHA256" "$expected_snapshot" "$SCRIPT_DIR/render-release-notes.cjs" "$NEW_FULL_VERSION" "${ASSETS[@]}" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

data = json.loads(sys.argv[1])
expected_id = int(sys.argv[2])
tag, expected_mode, notes_path, frozen_notes_sha, expected_snapshot_raw, notes_verifier, version = sys.argv[3:10]
expected_assets = [os.path.basename(p) for p in sys.argv[10:]]
expected_set = set(expected_assets)

if data.get("id") != expected_id:
    sys.exit(f"❌ Release ID mismatch: expected {expected_id}, got {data.get('id')!r}")
if data.get("tag_name") != tag:
    sys.exit(f"❌ Release ID {expected_id} tag_name mismatch: expected {tag}, got {data.get('tag_name')!r}")
raw_pre = data.get("prerelease", False)
if type(raw_pre) is not bool or raw_pre:
    sys.exit(f"❌ Release prerelease flag invalid or true: {raw_pre!r}")
raw_draft = data.get("draft")
if type(raw_draft) is not bool:
    sys.exit(f"❌ Release draft flag is not a strict boolean: {raw_draft!r}")
if expected_mode == "draft" and not raw_draft:
    sys.exit("❌ Expected draft release before promotion, but release is no longer a draft")
if expected_mode in ("published", "just-published") and raw_draft:
    sys.exit("❌ Expected published release, but release is still a draft")

notes_bytes = Path(notes_path).read_bytes()
if hashlib.sha256(notes_bytes).hexdigest() != frozen_notes_sha:
    sys.exit("❌ release_notes_tmp.md mutated after preflight")


def normalize_outer_blank_lines(text: str) -> str:
    # B15-13: Normalize only line endings and outer blank lines, preserving leading horizontal
    # indentation on content lines (e.g. 4-space indented code blocks)!
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    return "\n".join(lines)


if "body" not in data or (data["body"] is not None and not isinstance(data["body"], str)):
    sys.exit(f"❌ Release response missing valid body field: {data.get('body')!r}")
raw_remote_body = data["body"] or ""
expected_body = normalize_outer_blank_lines(notes_bytes.decode("utf-8"))
remote_body = normalize_outer_blank_lines(raw_remote_body)
if expected_mode in ("draft", "just-published"):
    if remote_body != expected_body:
        sys.exit(f"❌ {expected_mode} release body differs from frozen release notes")
else:
    # B9-16 & B15-13: On resumed already-published releases, pass raw body to structural verifier
    # so leading code-block indentation is preserved and verified faithfully.
    if not remote_body.strip():
        sys.exit("❌ Published release body is empty; manual review required before marking GitHub complete")
    if remote_body != expected_body:
        if Path(notes_verifier).is_file() and (Path(notes_verifier).parent.parent / "web-renderer/node_modules/markdown-it").is_dir():
            with tempfile.NamedTemporaryFile(prefix=".pub-body-", suffix=".md", mode="w", encoding="utf-8", delete=False) as tf:
                tf.write(raw_remote_body)
                tmp_body = tf.name
            try:
                chk = subprocess.run(["node", notes_verifier, "--verify-published-body", tmp_body, notes_path, version], capture_output=True, text=True)
                if chk.returncode != 0:
                    sys.exit(chk.stderr.strip() or chk.stdout.strip() or "❌ Published release body failed content verification")
            finally:
                Path(tmp_body).unlink(missing_ok=True)
        else:
            # Lightweight fallback when markdown-it is absent in minimal test fixtures: require
            # non-empty content lines (including leading horizontal indentation!) to match verbatim.
            remote_lines = remote_body.split("\n")
            for line in expected_body.split("\n"):
                if line.strip() and line not in remote_lines:
                    sys.exit("❌ Published release body is missing frozen release-note content; manual review required")

assets_field = data.get("assets")
if not isinstance(assets_field, list):
    sys.exit(f"❌ Release response missing valid assets list: {assets_field!r}")
raw_assets = []
for idx, entry in enumerate(assets_field):
    if not isinstance(entry, dict) or not isinstance(entry.get("name"), str) or not entry["name"].strip():
        sys.exit(f"❌ Release response contains malformed asset entry at index {idx}: {entry!r}")
    raw_assets.append(entry)
remote_names = [a["name"] for a in raw_assets]
if len(remote_names) != len(set(remote_names)):
    sys.exit(f"❌ Duplicate remote asset names detected: {remote_names!r}")
remote_set = set(remote_names)

missing = sorted(expected_set - remote_set)
if missing:
    sys.exit(f"❌ Remote release missing required asset(s): {missing!r}")

extra = sorted(remote_set - expected_set)
if expected_mode == "draft":
    if extra:
        sys.exit(f"❌ Draft release contains unexpected assets: {extra!r}")
else:
    # Already-published releases may include required celebration WebP artwork alongside strictly bound
    # DMG and MacPorts tarball assets (B7-07); reject any non-WebP unexpected asset.
    bad_extra = [name for name in extra if not name.lower().endswith(".webp")]
    if bad_extra:
        sys.exit(f"❌ Published release contains unexpected non-artwork assets: {bad_extra!r}")

# Freeze exact asset identity (id, name, state, size, digest) for every required release artifact (B7-02).
snapshot = {}
for a in raw_assets:
    name = a["name"]
    if name not in expected_set:
        continue
    asset_id = a.get("id")
    asset_state = a.get("state")
    if asset_state is not None and asset_state != "uploaded":
        sys.exit(f"❌ Remote asset {name} is not in uploaded state (state={asset_state!r})")
    snapshot[name] = {
        "id": asset_id,
        "name": name,
        "state": asset_state or "uploaded",
        "size": a.get("size"),
        "digest": a.get("digest"),
        "updated_at": a.get("updated_at"),
    }

if expected_snapshot_raw:
    expected_snapshot = json.loads(expected_snapshot_raw)
    if snapshot != expected_snapshot:
        sys.exit(
            f"❌ Remote release asset snapshot mutated after verification! "
            f"expected={expected_snapshot!r}, actual={snapshot!r}"
        )

print(json.dumps(snapshot, sort_keys=True))
PY
}

verify_release_by_id_and_downloads() {
    local release_id="$1"
    local expected_mode="$2" # draft | published
    local snap_before snap_after
    snap_before=$(verify_release_metadata_by_id "$release_id" "$expected_mode" "$FROZEN_ASSET_SNAPSHOT")
    if [ -z "$FROZEN_ASSET_SNAPSHOT" ]; then
        FROZEN_ASSET_SNAPSHOT="$snap_before"
    fi

    # Download each remote asset and verify SHA-256 against the FROZEN manifest digest (not mutable disk bytes).
    for asset in "${ASSETS[@]}"; do
        local name expected_sha actual_sha asset_id
        name=$(basename "$asset")
        if [ "$asset" = "$PRIVATE_DMG_SNAPSHOT" ]; then
            expected_sha="$FROZEN_DMG_SHA256"
        else
            expected_sha="$FROZEN_TARBALL_SHA256"
        fi
        asset_id=$(python3 - "$FROZEN_ASSET_SNAPSHOT" "$name" <<'PY'
import json, sys
snap = json.loads(sys.argv[1])
aid = snap.get(sys.argv[2], {}).get("id")
print("" if aid is None else str(aid))
PY
        )
        # Prefer downloading by immutable asset ID when present; fall back to tag+pattern when mocks omit numeric IDs.
        if [ -n "$asset_id" ] && [ "${FLUX_DOWNLOAD_BY_ASSET_ID:-1}" = "1" ]; then
            if ! gh api -H "Accept: application/octet-stream" "repos/$TARGET_REPO/releases/assets/$asset_id" > "$VERIFY_DIR/$name" 2>/dev/null || [ ! -s "$VERIFY_DIR/$name" ]; then
                gh release download "$TAG" --repo "$TARGET_REPO" --pattern "$name" --dir "$VERIFY_DIR" --clobber
            fi
        else
            gh release download "$TAG" --repo "$TARGET_REPO" --pattern "$name" --dir "$VERIFY_DIR" --clobber
        fi
        actual_sha=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$VERIFY_DIR/$name")
        if [ "$actual_sha" != "$expected_sha" ]; then
            echo "❌ Downloaded remote asset $name digest ($actual_sha) does not match frozen manifest digest ($expected_sha)" >&2
            exit 1
        fi
    done

    # Re-read the immutable release ID AFTER asset downloads complete and compare the FULL asset
    # snapshot (including asset IDs, sizes, states, digests) so a same-name replacement aborts (B7-02, P2-03).
    snap_after=$(verify_release_metadata_by_id "$release_id" "$expected_mode" "$FROZEN_ASSET_SNAPSHOT")
    if [ "$snap_after" != "$FROZEN_ASSET_SNAPSHOT" ]; then
        echo "❌ Remote release asset snapshot changed during download verification" >&2
        exit 1
    fi
}

GH_VIEW_ERR=$(mktemp)
GH_VIEW_RC=0
GH_RELEASE_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,isPrerelease,body,assets 2>"$GH_VIEW_ERR") || GH_VIEW_RC=$?
GH_ERR_TEXT=$(cat "$GH_VIEW_ERR")
rm -f "$GH_VIEW_ERR"

if [ "$GH_VIEW_RC" -ne 0 ]; then
    if is_definitive_gh_release_not_found "$GH_ERR_TEXT"; then
        if [ "$FEED_ONLY" -eq 1 ]; then
            echo "❌ --feed-only recovery requires an already-published GitHub release for $TAG (release not found); refusing to create a draft." >&2
            exit 1
        fi
        gh release create "$TAG" "${ASSETS[@]}" --repo "$TARGET_REPO" --verify-tag \
            --title "$TAG" --notes-file "$PRIVATE_NOTES_SNAPSHOT" --draft --prerelease=false
        GH_RELEASE_JSON=$(gh release view "$TAG" --repo "$TARGET_REPO" --json databaseId,tagName,isDraft,isPrerelease,body,assets)
    else
        echo "❌ Failed to query GitHub release $TAG on $TARGET_REPO: $GH_ERR_TEXT" >&2
        exit 1
    fi
fi

# Inspect existing or newly created release uniformly by immutable databaseId.
# B22-28: Require complete typed draft/published metadata (explicit body key with str|None and
# validated asset list) BEFORE authorizing any PATCH or POST repair mutation!
RELEASE_ACTIONS=$(python3 - "$GH_RELEASE_JSON" "$TAG" "$PRIVATE_NOTES_SNAPSHOT" "$FROZEN_NOTES_SHA256" "${ASSETS[@]}" <<'PY'
import hashlib, json, os, shlex, sys
from pathlib import Path

data = json.loads(sys.argv[1])
if not isinstance(data, dict):
    sys.exit(f"❌ Unexpected release metadata JSON type: {type(data).__name__}")
tag, notes_path, frozen_notes_sha = sys.argv[2:5]
expected_assets = [os.path.basename(p) for p in sys.argv[5:]]
expected_set = set(expected_assets)

release_id = data.get("databaseId")
if type(release_id) is not int or release_id <= 0:
    sys.exit(f"❌ Missing immutable databaseId for release {tag}: {release_id!r}")
if data.get("tagName") != tag:
    sys.exit(f"❌ Release tagName mismatch: expected {tag}, got {data.get('tagName')!r}")
is_draft = data.get("isDraft")
if type(is_draft) is not bool:
    sys.exit(f"❌ Missing or non-boolean isDraft in release response: {is_draft!r}")
is_prerelease = data.get("isPrerelease")
if type(is_prerelease) is not bool:
    sys.exit(f"❌ Missing or non-boolean isPrerelease in release response: {is_prerelease!r}")
if is_prerelease:
    sys.exit("❌ Existing GitHub release is marked prerelease; refusing publication")
if "body" not in data or (data["body"] is not None and not isinstance(data["body"], str)):
    sys.exit(f"❌ Incomplete release metadata: missing or invalid 'body' field ({data.get('body')!r}); refusing mutation")
if "assets" not in data or not isinstance(data["assets"], list):
    sys.exit(f"❌ Incomplete release metadata: missing or non-list 'assets' field ({data.get('assets')!r}); refusing mutation")
remote_assets = []
for idx, entry in enumerate(data["assets"]):
    if not isinstance(entry, dict) or not isinstance(entry.get("name"), str) or not entry["name"].strip():
        sys.exit(f"❌ Incomplete release metadata: malformed asset entry at index {idx} ({entry!r}); refusing mutation")
    remote_assets.append(entry["name"])
if len(remote_assets) != len(set(remote_assets)):
    sys.exit(f"❌ Duplicate remote asset names detected in release response: {remote_assets!r}")
remote_set = set(remote_assets)

if is_draft:
    extra = sorted(remote_set - expected_set)
    if extra:
        sys.exit(f"❌ Existing draft contains unexpected assets: {', '.join(extra)}")
    notes_bytes = Path(notes_path).read_bytes()
    if hashlib.sha256(notes_bytes).hexdigest() != frozen_notes_sha:
        sys.exit("❌ release_notes_tmp.md mutated after preflight")
    def _norm_outer_blanks(t: str) -> str:
        ls = t.replace("\r\n", "\n").replace("\r", "\n").split("\n")
        while ls and not ls[0].strip():
            ls.pop(0)
        while ls and not ls[-1].strip():
            ls.pop()
        return "\n".join(ls)
    expected_body = _norm_outer_blanks(notes_bytes.decode("utf-8"))
    remote_body = _norm_outer_blanks(data["body"] or "")
    need_notes = "no"
    if not remote_body.strip():
        need_notes = "yes"
    elif remote_body != expected_body:
        sys.exit("❌ Existing draft body differs from release_notes_tmp.md; resolve conflict manually")
    missing = [name for name in expected_assets if name not in remote_set]
    print(f"RELEASE_ID={release_id}")
    print("MODE=draft")
    print(f"NEED_NOTES={shlex.quote(need_notes)}")
    print(f"MISSING={shlex.quote(','.join(missing))}")
else:
    missing = [name for name in expected_assets if name not in remote_set]
    if missing:
        sys.exit(f"❌ Published release {','.join(missing)} asset(s) missing; refusing silent mutation of published release")
    print(f"RELEASE_ID={release_id}")
    print("MODE=published")
    print("NEED_NOTES=no")
    print("MISSING=")
PY
)
eval "$RELEASE_ACTIONS"

if [ "$FEED_ONLY" -eq 1 ] && [ "$MODE" != "published" ]; then
    echo "❌ --feed-only recovery requires an already-published GitHub release for $TAG (found mode=$MODE id=$RELEASE_ID); refusing draft repair or promotion." >&2
    exit 1
fi

# B11-12 & B22-28: Re-verify immutable RELEASE_ID, tag, draft flag, complete typed body/assets, and
# still-missing target field immediately before EVERY repair mutation!
recheck_draft_before_repair() {
    local expected_repair="$1" # notes | asset:<name>
    local cur_json
    cur_json=$(gh api "repos/$TARGET_REPO/releases/$RELEASE_ID")
    python3 - "$cur_json" "$RELEASE_ID" "$TAG" "$expected_repair" "${ASSETS[@]}" <<'PY_DRAFT_GUARD'
import json, os, sys

data = json.loads(sys.argv[1])
if not isinstance(data, dict):
    sys.exit(f"❌ Draft repair aborted: unexpected release JSON type {type(data).__name__}")
expected_id, expected_tag, repair = int(sys.argv[2]), sys.argv[3], sys.argv[4]
expected_set = {os.path.basename(p) for p in sys.argv[5:]}
if data.get("id") != expected_id:
    sys.exit(f"❌ Draft repair aborted: release ID mismatch (expected {expected_id}, got {data.get('id')!r})")
if data.get("tag_name") != expected_tag:
    sys.exit(f"❌ Draft repair aborted: tag_name mismatch (expected {expected_tag}, got {data.get('tag_name')!r})")
if data.get("draft") is not True:
    sys.exit(f"❌ Draft repair aborted: release id={expected_id} is no longer a draft (draft={data.get('draft')!r})")
if data.get("prerelease") is not False:
    sys.exit(f"❌ Draft repair aborted: release id={expected_id} has invalid/true prerelease flag ({data.get('prerelease')!r})")
if "body" not in data or (data["body"] is not None and not isinstance(data["body"], str)):
    sys.exit(f"❌ Draft repair aborted: incomplete release metadata (missing/invalid 'body': {data.get('body')!r})")
if "assets" not in data or not isinstance(data["assets"], list):
    sys.exit(f"❌ Draft repair aborted: incomplete release metadata (missing/invalid 'assets': {data.get('assets')!r})")
remote_names = []
for idx, entry in enumerate(data["assets"]):
    if not isinstance(entry, dict) or not isinstance(entry.get("name"), str) or not entry["name"].strip():
        sys.exit(f"❌ Draft repair aborted: malformed asset entry at index {idx} ({entry!r})")
    remote_names.append(entry["name"])
if len(remote_names) != len(set(remote_names)):
    sys.exit(f"❌ Draft repair aborted: duplicate remote asset names {remote_names!r}")
extra = sorted(set(remote_names) - expected_set)
if extra:
    sys.exit(f"❌ Draft repair aborted: draft contains unexpected assets {extra!r}")
if repair == "notes":
    if (data["body"] or "").strip():
        sys.exit(f"❌ Draft repair aborted: release id={expected_id} body is no longer empty")
elif repair.startswith("asset:"):
    asset_name = repair.split(":", 1)[1]
    if asset_name in set(remote_names):
        sys.exit(f"❌ Draft repair aborted: asset {asset_name} already exists on release id={expected_id}")
PY_DRAFT_GUARD
}

if [ "$MODE" = "draft" ] && [ "$NEED_NOTES" = "yes" ]; then
    recheck_draft_before_repair "notes"
    TMP_NOTES_PATCH=$(mktemp)
    python3 - "$PRIVATE_NOTES_SNAPSHOT" "$FROZEN_NOTES_SHA256" "$TMP_NOTES_PATCH" <<'PY_NOTES_JSON'
import hashlib, json, sys
from pathlib import Path
notes_bytes = Path(sys.argv[1]).read_bytes()
if hashlib.sha256(notes_bytes).hexdigest() != sys.argv[2]:
    sys.exit("❌ release_notes_tmp.md mutated before draft notes repair")
Path(sys.argv[3]).write_text(json.dumps({"body": notes_bytes.decode("utf-8")}), encoding="utf-8")
PY_NOTES_JSON
    gh api -X PATCH "repos/$TARGET_REPO/releases/$RELEASE_ID" --input "$TMP_NOTES_PATCH" >/dev/null
    rm -f "$TMP_NOTES_PATCH"
    TMP_NOTES_PATCH=""
fi
if [ "$MODE" = "draft" ] && [ -n "$MISSING" ]; then
    IFS=',' read -r -a MISSING_ARR <<< "$MISSING"
    for name in "${MISSING_ARR[@]}"; do
        for asset in "${ASSETS[@]}"; do
            if [ "$(basename "$asset")" = "$name" ]; then
                recheck_draft_before_repair "asset:$name"
                ENCODED_NAME=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$name")
                gh api -X POST \
                    -H "Content-Type: application/octet-stream" \
                    "https://uploads.github.com/repos/$TARGET_REPO/releases/$RELEASE_ID/assets?name=${ENCODED_NAME}" \
                    --input "$asset" >/dev/null
            fi
        done
    done
fi

# Unified pre-promotion verification for BOTH fresh and resumed releases!
verify_release_by_id_and_downloads "$RELEASE_ID" "$MODE"

if [ "$MODE" = "draft" ]; then
    if [ "$FEED_ONLY" -eq 1 ]; then
        echo "❌ --feed-only recovery requires an already-published GitHub release for $TAG (found draft id=$RELEASE_ID); refusing promotion." >&2
        exit 1
    fi
    # Recheck remote tag, pinned local HEAD, remote origin/master pushability, and immutable draft ID +
    # complete asset snapshot immediately before promotion so GitHub never publishes ahead of a moved
    # local HEAD or diverged master (B7-02, P2-03, B16-01, B18-06).
    if [ "$(git rev-parse --verify HEAD)" != "$PREFLIGHT_HEAD_OID" ]; then
        echo "❌ Local HEAD moved since preflight validation (expected $PREFLIGHT_HEAD_OID, got $(git rev-parse --verify HEAD)); refusing GitHub promotion." >&2
        exit 1
    fi
    verify_pinned_manifest_snapshot "$PREFLIGHT_HEAD_OID"
    verify_remote_tag_matches_commit
    verify_remote_master_pushable_for_sparkle
    verify_release_metadata_by_id "$RELEASE_ID" "draft" "$FROZEN_ASSET_SNAPSHOT" >/dev/null
    PATCH_RESP=$(gh api -X PATCH "repos/$TARGET_REPO/releases/$RELEASE_ID" -F draft=false)
    python3 - "$PATCH_RESP" "$RELEASE_ID" "$TAG" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
expected_id, expected_tag = int(sys.argv[2]), sys.argv[3]
if (
    data.get("id") != expected_id
    or data.get("tag_name") != expected_tag
    or data.get("draft") is not False
    or data.get("prerelease") is True
):
    sys.exit(f"❌ GitHub PATCH response did not confirm published release {expected_tag} (id={expected_id}): {data!r}")
PY
    # Read back published release state (verifying frozen body verbatim right after promotion) AND
    # verify final published asset bytes before advancing Sparkle feed (B7-02, B9-16).
    verify_release_by_id_and_downloads "$RELEASE_ID" "just-published"
fi

# R46 F-09: Independently verify anonymous public release asset download URLs
# (`https://github.com/$TARGET_REPO/releases/download/$TAG/<asset>`) into fresh private files
# under finite timeouts and retries, comparing exact byte size AND frozen manifest SHA-256
# BEFORE recording `github=complete` or advancing Sparkle `appcast.xml`!
verify_public_release_asset_downloads() {
    local asset_cfg
    asset_cfg=$(python3 - \
        "${FLUX_PUBLIC_ASSET_CONNECT_TIMEOUT:-${FLUX_SPARKLE_FEED_CONNECT_TIMEOUT:-15}}" \
        "${FLUX_PUBLIC_ASSET_MAX_TIME:-${FLUX_SPARKLE_FEED_MAX_TIME:-120}}" \
        "${FLUX_PUBLIC_ASSET_RETRIES:-${FLUX_SPARKLE_FEED_RETRIES:-3}}" \
        "${FLUX_PUBLIC_ASSET_RETRY_DELAY:-${FLUX_SPARKLE_FEED_RETRY_DELAY:-2}}" <<'PY_PUB_ASSET_CFG'
import math, shlex, sys
def parse_pos(raw, name, hi):
    try:
        val = float(raw)
    except Exception:
        sys.exit(f"❌ Invalid {name}: {raw!r}")
    if not math.isfinite(val) or val <= 0 or val > hi:
        sys.exit(f"❌ {name} must be finite in (0, {hi}], got {raw!r}")
    return str(val)
def parse_nonneg(raw, name, hi):
    try:
        val = float(raw)
    except Exception:
        sys.exit(f"❌ Invalid {name}: {raw!r}")
    if not math.isfinite(val) or val < 0 or val > hi:
        sys.exit(f"❌ {name} must be finite in [0, {hi}], got {raw!r}")
    return str(val)
ct = parse_pos(sys.argv[1], "FLUX_PUBLIC_ASSET_CONNECT_TIMEOUT", 120)
mt = parse_pos(sys.argv[2], "FLUX_PUBLIC_ASSET_MAX_TIME", 600)
try:
    retries = int(sys.argv[3])
except Exception:
    sys.exit(f"❌ Invalid FLUX_PUBLIC_ASSET_RETRIES: {sys.argv[3]!r}")
if retries < 1 or retries > 10:
    sys.exit(f"❌ FLUX_PUBLIC_ASSET_RETRIES must be an integer in [1, 10], got {retries}")
delay = parse_nonneg(sys.argv[4], "FLUX_PUBLIC_ASSET_RETRY_DELAY", 30)
print(f"PUB_ASSET_CONNECT_TIMEOUT={shlex.quote(ct)}")
print(f"PUB_ASSET_MAX_TIME={shlex.quote(mt)}")
print(f"PUB_ASSET_RETRIES={retries}")
print(f"PUB_ASSET_RETRY_DELAY={shlex.quote(delay)}")
PY_PUB_ASSET_CFG
    )
    eval "$asset_cfg"

    local pub_dir
    pub_dir=$(umask 077 && mktemp -d)
    TMP_PUB_ASSET_DIR="$pub_dir"
    local asset name expected_sha expected_size encoded_name pub_url
    for asset in "${ASSETS[@]}"; do
        name=$(basename "$asset")
        if [ "$asset" = "$PRIVATE_DMG_SNAPSHOT" ]; then
            expected_sha="$FROZEN_DMG_SHA256"
            expected_size="$EXPECTED_DMG_LENGTH"
        else
            expected_sha="$FROZEN_TARBALL_SHA256"
            expected_size=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$asset")
        fi
        encoded_name=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$name")
        pub_url="https://github.com/$TARGET_REPO/releases/download/$TAG/$encoded_name"
        local attempt=1 ok=0 last_err=""
        while [ "$attempt" -le "$PUB_ASSET_RETRIES" ]; do
            local dl_file="$pub_dir/${attempt}-${name}"
            local curl_err="$pub_dir/${attempt}-${name}.err"
            rm -f "$dl_file" "$curl_err"
            if curl -fsSL --connect-timeout "$PUB_ASSET_CONNECT_TIMEOUT" --max-time "$PUB_ASSET_MAX_TIME" -- "$pub_url" > "$dl_file" 2>"$curl_err"; then
                local check_out=""
                if check_out=$(python3 - "$dl_file" "$expected_sha" "$expected_size" <<'PY_CHECK_PUB_ASSET' 2>&1
import hashlib, sys
from pathlib import Path
p = Path(sys.argv[1])
expected_sha, expected_size = sys.argv[2], int(sys.argv[3])
raw = p.read_bytes()
if len(raw) != expected_size:
    sys.exit(f"size mismatch (got {len(raw)}, expected {expected_size})")
actual_sha = hashlib.sha256(raw).hexdigest()
if actual_sha != expected_sha:
    sys.exit(f"sha256 mismatch (got {actual_sha}, expected {expected_sha})")
print("ok")
PY_CHECK_PUB_ASSET
                ); then
                    ok=1
                    rm -f "$dl_file" "$curl_err"
                    break
                else
                    last_err="Public asset $name verification failed at $pub_url: $check_out"
                fi
            else
                last_err="Anonymous download failed for $pub_url: $(cat "$curl_err" 2>/dev/null || true)"
            fi
            rm -f "$dl_file" "$curl_err"
            if [ "$attempt" -lt "$PUB_ASSET_RETRIES" ] && [ "$PUB_ASSET_RETRY_DELAY" != "0" ] && [ "$PUB_ASSET_RETRY_DELAY" != "0.0" ]; then
                sleep "$PUB_ASSET_RETRY_DELAY"
            fi
            attempt=$((attempt + 1))
        done
        if [ "$ok" -ne 1 ]; then
            rm -rf "$pub_dir"
            TMP_PUB_ASSET_DIR=""
            GITHUB_CHANNEL_STATUS="public-assets-pending"
            record "github=public-assets-pending sparkle=pending homebrew=pending (v$NEW_FULL_VERSION)" 1 || true
            echo "❌ Public GitHub release asset availability check failed for $name after ${PUB_ASSET_RETRIES} attempt(s): $last_err" >&2
            return 1
        fi
    done
    rm -rf "$pub_dir"
    TMP_PUB_ASSET_DIR=""
    return 0
}

verify_public_release_asset_downloads
GITHUB_CHANNEL_STATUS="complete"
record "github=complete sparkle=pending homebrew=pending (v$NEW_FULL_VERSION)" 1

STAGE=sparkle
# B22-25 & B24-02: Re-verify the exact GitHub-downloaded canonical `FluxMarkdown.dmg` bytes
# (matching EXPECTED_ENCLOSURE_URL's basename) against FROZEN_DMG_SHA256, EXPECTED_DMG_LENGTH,
# and FROZEN_ED_SIGNATURE + TAG_EXPECTED_SPARKLE_KEY BEFORE committing/pushing!
ENCLOSURE_ASSET_NAME=$(basename "${EXPECTED_ENCLOSURE_URL%%\?*}")
if [ "$ENCLOSURE_ASSET_NAME" != "FluxMarkdown.dmg" ] || [ "$(basename "$PRIVATE_DMG_SNAPSHOT")" != "$ENCLOSURE_ASSET_NAME" ]; then
    echo "❌ Enclosure asset basename ($ENCLOSURE_ASSET_NAME) disagrees with published DMG snapshot ($(basename "$PRIVATE_DMG_SNAPSHOT")); refusing Sparkle publication." >&2
    exit 1
fi
DOWNLOADED_DMG_FILE="$VERIFY_DIR/$ENCLOSURE_ASSET_NAME"
if [ ! -f "$DOWNLOADED_DMG_FILE" ]; then
    echo "❌ Verified GitHub-downloaded DMG missing at $DOWNLOADED_DMG_FILE; refusing Sparkle publication." >&2
    exit 1
fi
DOWNLOADED_DMG_CHECK=$(python3 - "$DOWNLOADED_DMG_FILE" "$FROZEN_DMG_SHA256" "$EXPECTED_DMG_LENGTH" <<'PY_DL_DMG'
import hashlib, sys
from pathlib import Path
p = Path(sys.argv[1])
expected_sha, expected_len = sys.argv[2], int(sys.argv[3])
raw = p.read_bytes()
actual_sha = hashlib.sha256(raw).hexdigest()
if actual_sha != expected_sha:
    sys.exit(f"❌ Downloaded DMG digest ({actual_sha}) differs from frozen manifest digest ({expected_sha})")
if len(raw) != expected_len:
    sys.exit(f"❌ Downloaded DMG size ({len(raw)}) differs from appcast enclosure length ({expected_len})")
print("ok")
PY_DL_DMG
)
python3 "$SCRIPT_DIR/verify-ed25519.py" "$DOWNLOADED_DMG_FILE" "$FROZEN_ED_SIGNATURE" "$TAG_EXPECTED_SPARKLE_KEY"

CURRENT_APPCAST_SHA256=$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' appcast.xml)
if [ "$CURRENT_APPCAST_SHA256" != "$FROZEN_APPCAST_SHA256" ]; then
    echo "❌ appcast.xml changed after preflight validation (expected $FROZEN_APPCAST_SHA256, got $CURRENT_APPCAST_SHA256); refusing commit/push." >&2
    exit 1
fi
python3 "$SCRIPT_DIR/write-appcast-item.py" \
    --verify-baseline "$TMP_BASELINE" \
    --require-target \
    --expected-sha256 "$FROZEN_APPCAST_SHA256" \
    --expected-enclosure-url "$EXPECTED_ENCLOSURE_URL" \
    --expected-enclosure-length "$EXPECTED_DMG_LENGTH" \
    --expected-build "$EXPECTED_BUILD_NUM" \
    --expected-link "$EXPECTED_RELEASE_LINK" \
    appcast.xml "$NEW_FULL_VERSION"
# B19-11, B27-16 & B02: Commit ONLY the verified appcast.xml bytes with pinned regular mode via an
# isolated GIT_INDEX_FILE, anchored strictly to PREFLIGHT_HEAD_OID (never rereading mutable HEAD!)
# so an intervening commit on master can NEVER become the parent of a generated appcast commit!
if [ "$(git rev-parse --verify HEAD)" != "$PREFLIGHT_HEAD_OID" ]; then
    echo "❌ Refusing Sparkle appcast commit: local HEAD ($(git rev-parse --verify HEAD)) moved away from validated preflight parent ($PREFLIGHT_HEAD_OID)." >&2
    exit 1
fi
SPARKLE_PUSH_COMMIT="$PREFLIGHT_HEAD_OID"
if ! git diff --quiet -- appcast.xml || ! git diff --cached --quiet -- appcast.xml; then
    SPARKLE_PUSH_COMMIT=$(python3 - "$FROZEN_APPCAST_SHA256" "$PREFLIGHT_HEAD_APPCAST_MODE" "$PREFLIGHT_INDEX_APPCAST_SHA" "$PREFLIGHT_INDEX_APPCAST_MODE" "$PREFLIGHT_INDEX_APPCAST_OID" "chore(sparkle): update appcast.xml for $TAG" "$SCRIPT_DIR" "$PREFLIGHT_HEAD_OID" <<'PY_COMMIT_APPCAST'
import hashlib, json, os, stat, subprocess, sys, tempfile
from pathlib import Path

frozen_sha, expected_mode, preflight_idx_sha, preflight_idx_mode, preflight_idx_oid, commit_msg, script_dir_s, approved_parent = sys.argv[1:9]

def git_out(*args: str) -> str:
    return subprocess.check_output(['git', *args], text=True)

p = Path('appcast.xml')
st = os.lstat(p)
if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    sys.exit('❌ Refusing publication: appcast.xml is no longer a regular file.')
wt_mode = '100755' if (st.st_mode & 0o111) else '100644'
if wt_mode != expected_mode:
    sys.exit(f'❌ Refusing publication: working-tree mode of appcast.xml changed to {wt_mode} (expected {expected_mode}).')
work_bytes = p.read_bytes()
if hashlib.sha256(work_bytes).hexdigest() != frozen_sha:
    sys.exit('❌ Refusing publication: working-tree appcast.xml bytes diverged from frozen preflight digest.')

stage_lines = [l for l in git_out('ls-files', '--stage', '--', 'appcast.xml').splitlines() if l.strip()]
if len(stage_lines) != 1:
    sys.exit(f'❌ Refusing publication: unexpected git index state for appcast.xml: {stage_lines!r}')
idx_parts = stage_lines[0].split('\t', 1)[0].split()
if len(idx_parts) < 3 or idx_parts[2] != '0':
    sys.exit(f'❌ Refusing publication: non-stage-0 index entry for appcast.xml: {stage_lines[0]!r}')
cur_idx_mode, cur_idx_oid = idx_parts[0], idx_parts[1]
if cur_idx_mode != expected_mode:
    sys.exit(
        f'❌ Refusing publication: staged index mode of appcast.xml changed to {cur_idx_mode} (expected {expected_mode}); '
        'preserving staged mode edit untouched.'
    )
cur_idx_sha = hashlib.sha256(subprocess.check_output(['git', 'show', ':0:appcast.xml'])).hexdigest()
if cur_idx_sha != preflight_idx_sha and cur_idx_sha != frozen_sha:
    sys.exit('❌ Refusing publication: staged index contents of appcast.xml changed mid-publication; preserving staged blob.')

old_head = git_out('rev-parse', '--verify', 'HEAD').strip()
if old_head != approved_parent:
    sys.exit(
        f'❌ Refusing publication: local HEAD ({old_head[:12]}) moved away from validated preflight parent ({approved_parent[:12]}); '
        'leaving master untouched.'
    )
blob_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=work_bytes).decode('utf-8').strip()
git_dir = Path(git_out('rev-parse', '--git-dir').strip())
tfd, tmp_idx = tempfile.mkstemp(prefix='flux-appcast-idx-', dir=str(git_dir))
os.close(tfd)
ac_marker = Path('build/artifacts/.appcast-commit-intent.json')
try:
    os.unlink(tmp_idx)
    iso_env = os.environ.copy()
    iso_env['GIT_INDEX_FILE'] = tmp_idx
    subprocess.run(['git', 'read-tree', approved_parent], env=iso_env, check=True)
    subprocess.run(['git', 'update-index', '--cacheinfo', f'{expected_mode},{blob_oid},appcast.xml'], env=iso_env, check=True)
    tree_oid = subprocess.check_output(['git', 'write-tree'], env=iso_env, text=True).strip()
    new_commit = subprocess.check_output(
        ['git', 'commit-tree', tree_oid, '-p', approved_parent, '-m', commit_msg],
        env=iso_env, text=True,
    ).strip()
    if git_out('rev-parse', '--verify', 'HEAD').strip() != approved_parent:
        sys.exit(
            f'❌ Concurrent branch move away from validated preflight parent ({approved_parent[:12]}) right before commit; '
            'leaving master untouched.'
        )
    # Re-check stage-0 entry right before advancing HEAD!
    recheck_lines = [l for l in git_out('ls-files', '--stage', '--', 'appcast.xml').splitlines() if l.strip()]
    if len(recheck_lines) != 1:
        sys.exit('❌ Concurrent index change on appcast.xml right before commit; leaving HEAD untouched.')
    rc_parts = recheck_lines[0].split('\t', 1)[0].split()
    if len(rc_parts) < 3 or rc_parts[2] != '0' or rc_parts[0] != cur_idx_mode or rc_parts[1] != cur_idx_oid:
        sys.exit('❌ Concurrent staged index edit on appcast.xml right before commit; leaving HEAD and index untouched.')
    def _fsync_dir(dir_path):
        dfd = os.open(str(dir_path), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)

    # B29-08 & R54 B-02: Persist exact pre-HEAD-advance transition journal BEFORE `git update-ref`
    # and fsync its parent directory so a crash between `update-ref` and index sync can safely reconcile!
    ac_marker.parent.mkdir(parents=True, exist_ok=True)
    mfd, mtmp = tempfile.mkstemp(prefix='.ac-commit-', suffix='.tmp', dir=str(ac_marker.parent))
    try:
        with os.fdopen(mfd, 'w', encoding='utf-8') as mfh:
            mfh.write(json.dumps({
                'path': 'appcast.xml',
                'old_head': approved_parent,
                'new_commit': new_commit,
                'head_mode': expected_mode,
                'blob_oid': blob_oid,
                'orig_idx_mode': cur_idx_mode,
                'orig_idx_oid': cur_idx_oid,
                'expected_sha256': frozen_sha,
            }, sort_keys=True) + '\n')
            mfh.flush()
            os.fsync(mfh.fileno())
        os.replace(mtmp, ac_marker)
    except BaseException:
        try:
            os.unlink(mtmp)
        except OSError:
            pass
        raise
    _fsync_dir(ac_marker.parent)
    _gis_pre = {}
    if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
        exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_pre)
    else:
        sys.path.insert(0, str(Path(script_dir_s).resolve()))
        import git_index_sync as _gis_mod_pre
        _gis_pre = vars(_gis_mod_pre)
    lock_to = _gis_pre['parse_git_index_lock_timeout']()
    _gis_pre['advance_branch_ref_checked']('.', 'refs/heads/master', new_commit, approved_parent, commit_msg)
    if os.environ.get('FLUX_TEST_STOP_AFTER_APPCAST_UPDATE_REF') == '1':
        os._exit(96)
finally:
    try:
        os.unlink(tmp_idx)
    except OSError:
        pass

# B29-04 & B30-03: Synchronize the real index atomically under Git's `index.lock` with signal
# deferral and verified inode cleanup, preserving any concurrent staged edit on appcast.xml!
_gis_ns = {}
if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
    exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_ns)
else:
    sys.path.insert(0, str(Path(script_dir_s).resolve()))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)
sync_git_index_entries_atomically = _gis_ns['sync_git_index_entries_atomically']
verify_live_index_reconciled = _gis_ns['verify_live_index_reconciled']
parse_git_index_lock_timeout = _gis_ns['parse_git_index_lock_timeout']
if os.environ.get('FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_READY_FILE'):
    Path(os.environ['FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_READY_FILE']).write_text('ready\n', encoding='utf-8')
if os.environ.get('FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_RELEASE_FILE'):
    import time as _t_ac
    _dl_ac = _t_ac.monotonic() + 10.0
    while _t_ac.monotonic() < _dl_ac and not Path(os.environ['FLUX_TEST_APPCAST_BEFORE_INDEX_SYNC_RELEASE_FILE']).exists():
        _t_ac.sleep(0.02)
sync_entries = {
    'appcast.xml': {
        'orig_idx_mode': cur_idx_mode,
        'orig_idx_oid': cur_idx_oid,
        'new_mode': expected_mode,
        'new_oid': blob_oid,
    }
}
lock_to = parse_git_index_lock_timeout()
sync_ok, _ = sync_git_index_entries_atomically(
    '.', sync_entries, lock_timeout=lock_to, marker_hint=ac_marker,
    expected_branch_ref='refs/heads/master', expected_head_oid=new_commit,
)
if not sync_ok:
    sys.exit(
        f'❌ Committed appcast.xml at {new_commit[:12]}, but timed out waiting for Git index lock; '
        f'retaining {ac_marker} for retry.'
    )
reconciled, stale_paths = verify_live_index_reconciled('.', sync_entries)
if not reconciled:
    sys.exit(
        f'❌ Committed appcast.xml at {new_commit[:12]}, but live Git index remains stale for {stale_paths!r}; '
        f'retaining {ac_marker} for retry before pushing.'
    )
if ac_marker.exists() or ac_marker.is_symlink():
    ac_marker.unlink()
    _dfd_ac = os.open(str(ac_marker.parent), os.O_RDONLY)
    try:
        os.fsync(_dfd_ac)
    finally:
        os.close(_dfd_ac)
print(new_commit)
PY_COMMIT_APPCAST
)
fi
# B02: Use the exact returned commit OID (or validated PREFLIGHT_HEAD_OID when already committed)
# without rereading mutable HEAD, validate appcast.xml mode+bytes, macports/Portfile, and post-tag
# history at that immutable OID, push ONLY that OID, and verify remote origin/master readback!
PINNED_APPCAST_MODE=$(git ls-tree "${SPARKLE_PUSH_COMMIT}" -- appcast.xml | awk '{print $1}')
if [ "$PINNED_APPCAST_MODE" != "$PREFLIGHT_HEAD_APPCAST_MODE" ]; then
    echo "❌ Committed ${SPARKLE_PUSH_COMMIT}:appcast.xml mode ($PINNED_APPCAST_MODE) differs from expected ($PREFLIGHT_HEAD_APPCAST_MODE); refusing push." >&2
    exit 1
fi
PINNED_APPCAST_SHA256=$(git show "${SPARKLE_PUSH_COMMIT}:appcast.xml" | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')
if [ "$PINNED_APPCAST_SHA256" != "$FROZEN_APPCAST_SHA256" ]; then
    echo "❌ Committed ${SPARKLE_PUSH_COMMIT}:appcast.xml ($PINNED_APPCAST_SHA256) differs from frozen preflight digest ($FROZEN_APPCAST_SHA256); refusing push." >&2
    exit 1
fi
verify_pinned_manifest_snapshot "$SPARKLE_PUSH_COMMIT"
if [ "$FEED_ONLY" -eq 1 ]; then
    verify_feed_only_commit_range "$FEED_BASE_OID" "$SPARKLE_PUSH_COMMIT"
fi
# B13-20 & B33-10: Re-verify remote tag object AND peeled commit immediately before pushing Sparkle appcast,
# and pass --no-follow-tags so push.followTags=true never publishes unrelated local annotated tags!
verify_remote_tag_matches_commit
git push --no-follow-tags origin "${SPARKLE_PUSH_COMMIT}:refs/heads/master"
REMOTE_MASTER_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
if [ -z "$REMOTE_MASTER_OID" ] || [ "$REMOTE_MASTER_OID" != "$SPARKLE_PUSH_COMMIT" ]; then
    echo "❌ Remote origin/master (${REMOTE_MASTER_OID:-<empty>}) does not match pushed Sparkle commit ($SPARKLE_PUSH_COMMIT)." >&2
    exit 1
fi
# B13-20: Re-verify remote tag object AND peeled commit in post-push readback!
verify_remote_tag_matches_commit

# B22-32: Separate Git push ('pushed') from client-visible public feed verification ('complete').
# Record durable sparkle=pushed first, then read back TAG_EXPECTED_FEED_URL under bounded timeouts
# and validate the exact version, enclosure, signature, baseline diff, and frozen appcast digest!
SPARKLE_CHANNEL_STATUS="pushed"
record "github=complete sparkle=pushed homebrew=pending (v$NEW_FULL_VERSION)" 1

verify_public_sparkle_feed_readback() {
    local feed_cfg
    feed_cfg=$(python3 - "${FLUX_SPARKLE_FEED_CONNECT_TIMEOUT:-15}" "${FLUX_SPARKLE_FEED_MAX_TIME:-30}" "${FLUX_SPARKLE_FEED_RETRIES:-3}" "${FLUX_SPARKLE_FEED_RETRY_DELAY:-2}" <<'PY_FEED_CFG'
import math, shlex, sys
def parse_pos(raw, name, hi):
    try:
        val = float(raw)
    except Exception:
        sys.exit(f"❌ Invalid {name}: {raw!r}")
    if not math.isfinite(val) or val <= 0 or val > hi:
        sys.exit(f"❌ {name} must be finite in (0, {hi}], got {raw!r}")
    return str(val)
def parse_nonneg(raw, name, hi):
    try:
        val = float(raw)
    except Exception:
        sys.exit(f"❌ Invalid {name}: {raw!r}")
    if not math.isfinite(val) or val < 0 or val > hi:
        sys.exit(f"❌ {name} must be finite in [0, {hi}], got {raw!r}")
    return str(val)
ct = parse_pos(sys.argv[1], "FLUX_SPARKLE_FEED_CONNECT_TIMEOUT", 120)
mt = parse_pos(sys.argv[2], "FLUX_SPARKLE_FEED_MAX_TIME", 300)
try:
    retries = int(sys.argv[3])
except Exception:
    sys.exit(f"❌ Invalid FLUX_SPARKLE_FEED_RETRIES: {sys.argv[3]!r}")
if retries < 1 or retries > 10:
    sys.exit(f"❌ FLUX_SPARKLE_FEED_RETRIES must be an integer in [1, 10], got {retries}")
delay = parse_nonneg(sys.argv[4], "FLUX_SPARKLE_FEED_RETRY_DELAY", 30)
print(f"FEED_CONNECT_TIMEOUT={shlex.quote(ct)}")
print(f"FEED_MAX_TIME={shlex.quote(mt)}")
print(f"FEED_RETRIES={retries}")
print(f"FEED_RETRY_DELAY={shlex.quote(delay)}")
PY_FEED_CFG
    )
    eval "$feed_cfg"

    # B31-47: Download into a private temp directory so write-appcast-item.py's sibling
    # `.appcast.xml.lock` is removed cleanly with the directory on both pass and fail!
    local pub_feed_dir
    pub_feed_dir=$(mktemp -d)
    TMP_PUBLIC_FEED="$pub_feed_dir"
    local pub_feed_file="$pub_feed_dir/appcast.xml"
    local attempt=1 last_err=""
    while [ "$attempt" -le "$FEED_RETRIES" ]; do
        local curl_err
        curl_err=$(mktemp)
        if curl -fsSL --connect-timeout "$FEED_CONNECT_TIMEOUT" --max-time "$FEED_MAX_TIME" -- "$TAG_EXPECTED_FEED_URL" > "$pub_feed_file" 2>"$curl_err"; then
            rm -f "$curl_err"
            local verify_err
            verify_err=$(mktemp)
            if python3 "$SCRIPT_DIR/write-appcast-item.py" \
                --verify-baseline "$TMP_BASELINE" \
                --require-target \
                --expected-sha256 "$FROZEN_APPCAST_SHA256" \
                --expected-enclosure-url "$EXPECTED_ENCLOSURE_URL" \
                --expected-enclosure-length "$EXPECTED_DMG_LENGTH" \
                --expected-build "$EXPECTED_BUILD_NUM" \
                --expected-link "$EXPECTED_RELEASE_LINK" \
                "$pub_feed_file" "$NEW_FULL_VERSION" 2>"$verify_err"; then
                local pub_sig=""
                if pub_sig=$(extract_appcast_target_ed_signature "$pub_feed_file" "$FROZEN_APPCAST_SHA256" 2>>"$verify_err") && [ "$pub_sig" = "$FROZEN_ED_SIGNATURE" ]; then
                    rm -f "$verify_err"
                    rm -rf "$pub_feed_dir"
                    TMP_PUBLIC_FEED=""
                    return 0
                fi
                last_err="Public Sparkle feed edSignature mismatch or extraction error: $(cat "$verify_err")"
            else
                last_err="Public Sparkle feed validation failed: $(cat "$verify_err")"
            fi
            rm -f "$verify_err"
        else
            last_err="Public Sparkle feed fetch failed at $TAG_EXPECTED_FEED_URL: $(cat "$curl_err")"
            rm -f "$curl_err"
        fi
        if [ "$attempt" -lt "$FEED_RETRIES" ] && [ "$FEED_RETRY_DELAY" != "0" ] && [ "$FEED_RETRY_DELAY" != "0.0" ]; then
            sleep "$FEED_RETRY_DELAY"
        fi
        attempt=$((attempt + 1))
    done
    rm -rf "$pub_feed_dir"
    TMP_PUBLIC_FEED=""
    echo "❌ Public Sparkle feed readback failed after ${FEED_RETRIES} attempt(s): $last_err" >&2
    return 1
}

verify_public_sparkle_feed_readback
SPARKLE_CHANNEL_STATUS="complete"
# B30-22 & B33-14: Finish --feed-only recovery immediately after public Sparkle feed readback
# succeeds; persist and confirm checkpoint FIRST and set COMPLETED=1 only after all writes succeed!
if [ "$FEED_ONLY" -eq 1 ]; then
    load_existing_checkpoint "$MANIFEST_SHA256"
    HOMEBREW_CHANNEL_STATUS="$DURABLE_HOMEBREW_STATUS"
    STAGE="finalization"
    record "github=complete sparkle=complete homebrew=${HOMEBREW_CHANNEL_STATUS} (v$NEW_FULL_VERSION)" 1
    COMPLETED=1
    printf 'Sparkle feed verified (--feed-only): %s (%s); Homebrew untouched (status=%s).\n' "$TAG" "$TARGET_REPO" "$HOMEBREW_CHANNEL_STATUS"
    exit 0
fi
record "github=complete sparkle=complete homebrew=pending (v$NEW_FULL_VERSION)" 1

STAGE=homebrew
# Pin canonical tap identity and reject local-origin bypasses; pass frozen private DMG snapshot & SHA-256
# and prevent any checkout GIT_INDEX_FILE from reaching the tap repository (B7-04, B10-04, B11-15, B22-25, B32-04).
HOMEBREW_MODE_ARGS=()
if [ "$AUTO_YES" -eq 1 ]; then
    HOMEBREW_MODE_ARGS+=(--yes)
elif [ "$NON_INTERACTIVE" -eq 1 ] || [ "${FLUX_NONINTERACTIVE:-0}" = "1" ]; then
    HOMEBREW_MODE_ARGS+=(--non-interactive)
fi
env -u GIT_INDEX_FILE \
    FLUX_PUBLISHER_HOLDING_CHECKOUT_LOCK=1 \
    HOMEBREW_TAP_REPO="$CANONICAL_HOMEBREW_TAP_REPO" \
    FLUX_ALLOW_LOCAL_TAP_ORIGIN=0 \
    FLUX_DMG_PATH="$PRIVATE_DMG_SNAPSHOT" \
    FLUX_EXPECTED_DMG_SHA256="$FROZEN_DMG_SHA256" \
    ./scripts/update-homebrew-cask.sh ${HOMEBREW_MODE_ARGS[@]+"${HOMEBREW_MODE_ARGS[@]}"} "$NEW_FULL_VERSION"
# R62 RC-F10/PC-F04: Require a matching, canonical, manifest- and DMG-bound verified Homebrew
# receipt on disk BEFORE advancing the durable publication checkpoint to homebrew=complete!
python3 - "build/artifacts/homebrew-verified-v${NEW_FULL_VERSION}.json" "$NEW_FULL_VERSION" "$CANONICAL_HOMEBREW_TAP_REPO" "$MANIFEST_SHA256" "$FROZEN_DMG_SHA256" <<'PY_VERIFY_HB_RECEIPT'
import json, re, sys
from pathlib import Path

def _no_dup_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

rec_p = Path(sys.argv[1])
ver, canon_repo, expected_mf_sha, expected_dmg_sha = sys.argv[2:6]
if rec_p.is_symlink() or not rec_p.is_file():
    sys.exit(
        f"❌ Homebrew updater returned 0, but required canonical verified receipt {rec_p} is missing; "
        "refusing to mark homebrew=complete."
    )
try:
    rec = json.loads(rec_p.read_text(encoding="utf-8"), object_pairs_hook=_no_dup_pairs)
except Exception as exc:
    sys.exit(f"❌ Unreadable canonical Homebrew receipt {rec_p}: {exc}; refusing to mark homebrew=complete.")
if not isinstance(rec, dict) or rec.get("version") != ver:
    sys.exit(f"❌ Canonical Homebrew receipt {rec_p} version ({rec.get('version')!r}) does not match {ver!r}.")
if str(rec.get("tap_repo") or "").strip().lower() != canon_repo.strip().lower():
    sys.exit(f"❌ Canonical Homebrew receipt {rec_p} tap_repo ({rec.get('tap_repo')!r}) does not match {canon_repo!r}.")
if rec.get("canonical_origin_verified") is not True or rec.get("local_test_origin") is not False:
    sys.exit(f"❌ Canonical Homebrew receipt {rec_p} is not a verified canonical-origin receipt.")
if rec.get("manifest_sha256") != expected_mf_sha:
    sys.exit(
        f"❌ Canonical Homebrew receipt {rec_p} manifest_sha256 ({rec.get('manifest_sha256')!r}) "
        f"does not match frozen manifest ({expected_mf_sha!r})."
    )
if rec.get("dmg_sha256") != expected_dmg_sha:
    sys.exit(
        f"❌ Canonical Homebrew receipt {rec_p} dmg_sha256 ({rec.get('dmg_sha256')!r}) "
        f"does not match frozen DMG ({expected_dmg_sha!r})."
    )
if not (isinstance(rec.get("remote_master_oid"), str) and re.fullmatch(r"[0-9a-f]{40}", rec["remote_master_oid"])):
    sys.exit(f"❌ Canonical Homebrew receipt {rec_p} has invalid remote_master_oid.")
for key in ("rendered_tap_sha256", "rendered_official_sha256"):
    if not (isinstance(rec.get(key), str) and re.fullmatch(r"[0-9a-f]{64}", rec[key])):
        sys.exit(f"❌ Canonical Homebrew receipt {rec_p} has invalid {key}.")
PY_VERIFY_HB_RECEIPT
HOMEBREW_CHANNEL_STATUS="complete"
STAGE="finalization"
record "github=complete sparkle=complete homebrew=complete (v$NEW_FULL_VERSION)" 1
COMPLETED=1
printf 'GitHub and Sparkle published: %s (%s)\nHomebrew updater completed; consult its channel-specific result.\n' "$TAG" "$TARGET_REPO"
# Retain the notes: the manifest binds their bytes and retries need them.
