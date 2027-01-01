#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

# B24-19: Anchor .version, build/artifacts, and default tap resolution to the producing checkout
# (`REPO_ROOT`) rather than the caller's arbitrary working directory!
VERSION_FILE="$REPO_ROOT/.version"
ARTIFACTS_DIR="$REPO_ROOT/build/artifacts"
TEMPLATE_FILE="$REPO_ROOT/scripts/homebrew/flux-markdown-installer.rb.in"
DMG_PATH="${FLUX_DMG_PATH:-}"
TAP_DIR="${HOMEBREW_TAP_DIR:-$REPO_ROOT/../homebrew-tap}"
# R42 F-26: Resolve any caller-relative HOMEBREW_TAP_DIR against the caller's cwd BEFORE
# changing directories or formatting checkout-anchored continuation commands.
if [ "${TAP_DIR#/}" = "$TAP_DIR" ]; then
    TAP_DIR=$(python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$TAP_DIR")
fi
EXPECTED_TAP_REPO="${HOMEBREW_TAP_REPO:-xykong/homebrew-tap}"
EXPECTED_TAP_REPO_LOWER=$(printf '%s' "$EXPECTED_TAP_REPO" | tr '[:upper:]' '[:lower:]')
CANONICAL_TAP_REPO="xykong/homebrew-tap"
CASK_REL="Casks/flux-markdown.rb"
OFFICIAL_REL="Drafts/flux-markdown-official.rb"
CASK_FILE="$TAP_DIR/$CASK_REL"
OFFICIAL_CASK_FILE="$TAP_DIR/$OFFICIAL_REL"
ALLOW_DIRTY=0
AUTO_YES=0
NON_INTERACTIVE=0
RESUME_MANUAL=0
REFRESH_HANDOFF_BASE=0
VERSION_ARG_PROVIDED=0
REQUESTED_VERSION=""
SCRIPT_ABS_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"

format_resume_manual_command() {
    local quoted_repo quoted_dir quoted_script quoted_ver
    quoted_repo=$(printf '%q' "$REPO_ROOT")
    quoted_dir=$(printf '%q' "$TAP_DIR")
    quoted_script=$(printf '%q' "$SCRIPT_ABS_PATH")
    quoted_ver=$(printf '%q' "$VERSION")
    printf '(cd %s && HOMEBREW_TAP_DIR=%s %s --resume-manual %s)' "$quoted_repo" "$quoted_dir" "$quoted_script" "$quoted_ver"
}

# B32-04 & R44 F-07: Reject ALL inherited Git repository-redirection environment variables BEFORE
# any source or tap git operations, validate GIT_INDEX_FILE, and verify physical roots independently
# with clean unredirected Git environments so --resume-manual can never commit into another clone!
for _git_redirect_var in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE; do
    if [ "${!_git_redirect_var+x}" = "x" ] && [ -n "${!_git_redirect_var}" ]; then
        echo "❌ Error: Redirected Git environment variable ${_git_redirect_var} is not supported during Homebrew cask updates; unset ${_git_redirect_var} and retry." >&2
        exit 1
    fi
done
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE

if [ -n "${GIT_INDEX_FILE:-}" ]; then
    if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
        require_default_git_index_for_repo "$REPO_ROOT" "Homebrew cask update (source checkout)"
    fi
    if [ -d "$TAP_DIR" ] && git -C "$TAP_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        require_default_git_index_for_repo "$TAP_DIR" "Homebrew cask update (tap repository)"
    else
        echo "❌ Error: Custom GIT_INDEX_FILE=${GIT_INDEX_FILE} is not supported during Homebrew cask updates; unset GIT_INDEX_FILE and retry." >&2
        exit 1
    fi
fi

# Verify physical repository root binding for both source checkout (when inside git) and tap checkout.
verify_unredirected_repo_root() {
    local target_dir="$1"
    local label="$2"
    [ -d "$target_dir" ] || return 0
    local phys_dir git_top phys_top
    phys_dir=$(cd "$target_dir" && pwd -P) || return 1
    git_top=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_INDEX_FILE -u GIT_GRAFT_FILE git -C "$phys_dir" rev-parse --show-toplevel 2>/dev/null || true)
    [ -n "$git_top" ] || return 0
    phys_top=$(cd "$git_top" && pwd -P) || return 1
    if [ "$phys_top" != "$phys_dir" ]; then
        echo "❌ Error: ${label} physical root (${phys_dir}) disagrees with git toplevel (${phys_top}); refusing redirected checkout." >&2
        exit 1
    fi
}
verify_unredirected_repo_root "$REPO_ROOT" "Homebrew cask update (source checkout)"
if [ -d "$TAP_DIR" ]; then
    verify_unredirected_repo_root "$TAP_DIR" "Homebrew cask update (tap repository)"
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
        --allow-dirty)
            ALLOW_DIRTY=1
            shift
            ;;
        -y|--yes)
            AUTO_YES=1
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=1
            shift
            ;;
        --resume-manual)
            RESUME_MANUAL=1
            shift
            ;;
        --refresh-handoff-base)
            REFRESH_HANDOFF_BASE=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--allow-dirty] [--yes | --non-interactive] [--resume-manual | --refresh-handoff-base] [VERSION]"
            exit 0
            ;;
        -*)
            echo "❌ Error: Unknown option: $1" >&2
            exit 5
            ;;
        *)
            if [ "$VERSION_ARG_PROVIDED" -eq 1 ]; then
                echo "❌ Error: Unexpected duplicate positional argument: '$1' (version already provided as '$REQUESTED_VERSION')" >&2
                exit 5
            fi
            VERSION_ARG_PROVIDED=1
            REQUESTED_VERSION="$1"
            shift
            ;;
    esac
done

if [ "$AUTO_YES" -eq 1 ] && [ "$NON_INTERACTIVE" -eq 1 ]; then
    echo "❌ Error: --yes cannot be combined with --non-interactive." >&2
    exit 5
fi
if { [ "$AUTO_YES" -eq 1 ] || [ "$NON_INTERACTIVE" -eq 1 ]; } && { [ "$RESUME_MANUAL" -eq 1 ] || [ "$REFRESH_HANDOFF_BASE" -eq 1 ]; }; then
    echo "❌ Error: --yes / --non-interactive cannot be combined with --resume-manual or --refresh-handoff-base." >&2
    exit 5
fi
PROMPT_TIMEOUT_SECONDS="${FLUX_PROMPT_TIMEOUT_SECONDS:-120}"
if ! [[ "$PROMPT_TIMEOUT_SECONDS" =~ ^[0-9]+$ ]] || [ "$PROMPT_TIMEOUT_SECONDS" -gt 3600 ]; then
    echo "❌ Error: Invalid FLUX_PROMPT_TIMEOUT_SECONDS='$PROMPT_TIMEOUT_SECONDS' (expected integer 0..3600)." >&2
    exit 5
fi

if [ "$REFRESH_HANDOFF_BASE" -eq 1 ] && [ "$RESUME_MANUAL" -eq 1 ]; then
    echo "❌ Error: --refresh-handoff-base and --resume-manual are mutually exclusive." >&2
    exit 5
fi

if { [ "$RESUME_MANUAL" -eq 1 ] || [ "$REFRESH_HANDOFF_BASE" -eq 1 ]; } && [ "$VERSION_ARG_PROVIDED" -eq 1 ]; then
    # B24-19 & B34-20: Allow --resume-manual <VERSION> and --refresh-handoff-base <VERSION>
    # to operate on an earlier version's preserved handoff from any working directory AND even
    # after $REPO_ROOT/.version has advanced to a newer release!
    if [ -z "$REQUESTED_VERSION" ] || ! [[ "$REQUESTED_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "❌ Error: Invalid requested version format: '$REQUESTED_VERSION'" >&2
        exit 5
    fi
    VERSION="$REQUESTED_VERSION"
else
    if [ ! -f "$VERSION_FILE" ]; then
        echo "❌ Error: Version file not found: $VERSION_FILE" >&2
        exit 1
    fi

    VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
    if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "❌ Error: Invalid version format in $VERSION_FILE: '$VERSION'" >&2
        exit 1
    fi

    if [ "$VERSION_ARG_PROVIDED" -eq 1 ]; then
        if [ -z "$REQUESTED_VERSION" ] || ! [[ "$REQUESTED_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "❌ Error: Invalid requested version format: '$REQUESTED_VERSION'" >&2
            exit 5
        fi
        if [ "$REQUESTED_VERSION" != "$VERSION" ]; then
            echo "❌ Error: Requested version ($REQUESTED_VERSION) does not match $VERSION_FILE ($VERSION)." >&2
            exit 5
        fi
    fi
fi

# B13-23 & B24-19: Resolve manifest candidates anchored to $ARTIFACTS_DIR (not caller cwd),
# also capturing MANIFEST_RECORD_SHA256 for B24-18 publisher checkpoint finalization!
MANIFEST_DMG_META=$(python3 - "$VERSION" "${DMG_PATH:-}" "${FLUX_EXPECTED_DMG_SHA256:-}" "$ARTIFACTS_DIR" "$REPO_ROOT" "${FLUX_EXPECTED_INSTALLER_SHA256:-}" <<'PY_HB_MF'
import hashlib, json, os, re, shlex, subprocess, sys
from pathlib import Path

version, explicit_dmg, explicit_sha, art_dir_raw, repo_root_raw, explicit_inst_sha = sys.argv[1:7]
art_dir = Path(art_dir_raw)
repo_root = Path(repo_root_raw)
versioned_mf = art_dir / f"release-manifest-v{version}.json"
latest_mf = art_dir / "release-manifest.json"

def _reject_dup_json_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

def load_matching_manifest(path: Path, *, required_version_match: bool):
    if not (path.exists() or path.is_symlink()):
        return None, ""
    if path.is_symlink() or not path.is_file():
        sys.exit(f"❌ Error: Invalid release manifest entry {path}; refusing Homebrew cask update.")
    try:
        raw = path.read_bytes()
        data = json.loads(raw.decode("utf-8"), object_pairs_hook=_reject_dup_json_pairs)
        if not isinstance(data, dict):
            raise ValueError("manifest root is not a JSON object")
    except Exception as exc:
        sys.exit(f"❌ Error: Unreadable release manifest {path} ({exc}); refusing Homebrew cask update.")
    mver = str(data.get("version") or "").strip()
    if mver != version:
        if required_version_match:
            sys.exit(f"❌ Error: Versioned manifest {path} version ({mver!r}) does not match {version}.")
        return None, ""
    return data, hashlib.sha256(raw).hexdigest()

v_data, v_sha = load_matching_manifest(versioned_mf, required_version_match=True)
l_data, l_sha = load_matching_manifest(latest_mf, required_version_match=False)

if v_data is not None and l_data is not None and v_data != l_data:
    sys.exit(
        f"❌ Error: Shared {latest_mf} disagrees with {versioned_mf} for v{version}; refusing ambiguous Homebrew cask update."
    )

chosen = v_data if v_data is not None else l_data
chosen_mf_sha = v_sha if v_data is not None else l_sha
resolved_dmg = explicit_dmg
resolved_sha = explicit_sha

if chosen is not None:
    sha_map = chosen.get("sha256")
    if not isinstance(sha_map, dict):
        sys.exit(f"❌ Error: Matching release manifest for v{version} lacks a valid sha256 map; refusing cask update.")
    dmg_entries = [(k, v) for k, v in sha_map.items() if isinstance(k, str) and k.endswith(".dmg")]
    bound_dmg = chosen.get("dmg_path")
    if bound_dmg is not None and not isinstance(bound_dmg, str):
        sys.exit(f"❌ Error: Matching release manifest for v{version} has invalid dmg_path; refusing cask update.")
    if bound_dmg:
        bound_sha = sha_map.get(bound_dmg)
        if not (isinstance(bound_sha, str) and re.fullmatch(r"[0-9a-f]{64}", bound_sha)):
            sys.exit(
                f"❌ Error: Matching release manifest for v{version} binds dmg_path={bound_dmg!r} without a valid 64-hex SHA-256; refusing cask update."
            )
    else:
        if len(dmg_entries) != 1:
            sys.exit(
                f"❌ Error: Matching release manifest for v{version} has ambiguous/missing DMG digest entries ({len(dmg_entries)}); refusing cask update."
            )
        bound_dmg, bound_sha = dmg_entries[0]
        if not (isinstance(bound_sha, str) and re.fullmatch(r"[0-9a-f]{64}", bound_sha)):
            sys.exit(
                f"❌ Error: Matching release manifest for v{version} has invalid DMG SHA-256 ({bound_sha!r}); refusing cask update."
            )
    if not resolved_dmg:
        resolved_dmg = bound_dmg if os.path.isabs(bound_dmg) else str(repo_root / bound_dmg)
    if resolved_sha and resolved_sha != bound_sha:
        sys.exit(
            f"❌ Error: FLUX_EXPECTED_DMG_SHA256 ({resolved_sha}) disagrees with matching release manifest digest ({bound_sha}); refusing cask update."
        )
    if not resolved_sha:
        resolved_sha = bound_sha

if not resolved_dmg:
    if (art_dir / f"v{version}/FluxMarkdown.dmg").is_file():
        resolved_dmg = str(art_dir / f"v{version}/FluxMarkdown.dmg")
    else:
        resolved_dmg = str(art_dir / "FluxMarkdown.dmg")
elif not os.path.isabs(resolved_dmg) and not Path(resolved_dmg).exists() and (repo_root / resolved_dmg).exists():
    resolved_dmg = str(repo_root / resolved_dmg)

resolved_installer_sha = ""
if explicit_inst_sha:
    if not re.fullmatch(r"[0-9a-f]{64}", explicit_inst_sha):
        sys.exit(f"❌ Error: Invalid FLUX_EXPECTED_INSTALLER_SHA256 ({explicit_inst_sha!r}).")
    resolved_installer_sha = explicit_inst_sha
if chosen is not None:
    manifest_inst_sha = ""
    raw_inst = chosen.get("installer_sha256")
    if isinstance(raw_inst, str) and re.fullmatch(r"[0-9a-f]{64}", raw_inst):
        manifest_inst_sha = raw_inst
    else:
        raw_commit = chosen.get("commit")
        if isinstance(raw_commit, str) and re.fullmatch(r"[0-9a-f]{40,64}", raw_commit):
            inst_proc = subprocess.run(
                ["git", "-C", str(repo_root), "show", f"{raw_commit}:scripts/install-flux-markdown.sh"],
                capture_output=True,
            )
            if inst_proc.returncode == 0 and inst_proc.stdout:
                manifest_inst_sha = hashlib.sha256(inst_proc.stdout).hexdigest()
    if manifest_inst_sha:
        if resolved_installer_sha and resolved_installer_sha != manifest_inst_sha:
            sys.exit(
                f"❌ Error: FLUX_EXPECTED_INSTALLER_SHA256 ({resolved_installer_sha}) disagrees with "
                f"pinned release installer digest ({manifest_inst_sha}); refusing cask update."
            )
        resolved_installer_sha = manifest_inst_sha

print(f"DMG_PATH={shlex.quote(resolved_dmg)}")
print(f"MANIFEST_BOUND_DMG_SHA={shlex.quote(resolved_sha)}")
print(f"MANIFEST_RECORD_SHA256={shlex.quote(chosen_mf_sha)}")
print(f"MANIFEST_BOUND_INSTALLER_SHA={shlex.quote(resolved_installer_sha)}")
PY_HB_MF
)
eval "$MANIFEST_DMG_META"
validate_git_index_lock_timeout

if [ "$RESUME_MANUAL" -ne 1 ] && [ "$REFRESH_HANDOFF_BASE" -ne 1 ]; then
if [ ! -f "$DMG_PATH" ]; then
    echo "❌ Error: DMG not found at $DMG_PATH" >&2
    echo "Please build the DMG first with: make dmg" >&2
    exit 1
fi
fi

# 1. Preflight tap repository and acquire an exclusive cross-process flock BEFORE checking
# dirty state, rendering, replacing, or committing so concurrent updaters can never leave
# mismatched versions across the two cask files (P2-08).
if [ ! -d "$TAP_DIR/.git" ] && ! git -C "$TAP_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    echo "❌ Error: homebrew-tap git repository not found at $TAP_DIR" >&2
    exit 1
fi
# Canonicalize TAP_DIR to an absolute path BEFORE deriving lock/cask paths or `cd "$TAP_DIR"`
# so relative HOMEBREW_TAP_DIR values (e.g. build/test-tap) never resolve twice (B8-06).
TAP_DIR=$(cd "$TAP_DIR" && pwd)
CASK_FILE="$TAP_DIR/$CASK_REL"
OFFICIAL_CASK_FILE="$TAP_DIR/$OFFICIAL_REL"

TAP_LOCK_FILE="$TAP_DIR/.flux-cask-update.flock"
TAP_LOCK_ACQUIRED=false
TAP_LOCK_TIMEOUT="${FLUX_HOMEBREW_LOCK_TIMEOUT:-60}"
# B22-12: Clear ALL cleanup-tracked variables BEFORE installing EXIT traps and track (dev:ino)
# ownership so inherited shell variables can NEVER authorize deletion of a parent's files!
verify_mount=""
verify_mount_dev=""
ATTACH_ATTEMPTED=0
DMG_SNAPSHOT=""
DMG_SNAPSHOT_DIR=""
DMG_SNAPSHOT_DIR_ID=""
DIGESTS_FILE=""
DIGESTS_FILE_ID=""
PREFLIGHT_OFFICIAL_SNAP=""
PREFLIGHT_OFFICIAL_SNAP_ID=""
TEMPLATE_SNAP=""
TEMPLATE_SNAP_ID=""

release_tap_lock() {
    if [ "$TAP_LOCK_ACQUIRED" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 7) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 7>&-; } 2>/dev/null || true
        TAP_LOCK_ACQUIRED=false
    fi
}

_remove_owned_file_verified() {
    local fpath="$1" expected_id="$2"
    [ -n "$fpath" ] && [ -n "$expected_id" ] || return 0
    if [ -f "$fpath" ] && [ ! -L "$fpath" ]; then
        local cid="" cuid=""
        cid=$(/usr/bin/stat -f '%d:%i' "$fpath" 2>/dev/null || true)
        cuid=$(/usr/bin/stat -f '%u' "$fpath" 2>/dev/null || true)
        if [ "$cid" = "$expected_id" ] && [ "$cuid" = "$(id -u)" ]; then
            rm -f "$fpath" 2>/dev/null || true
        fi
    fi
}

unmount_dmg() {
    local detach_ok=true
    local detach_rc=0
    if [ "${ATTACH_ATTEMPTED:-0}" -eq 1 ] || [ -n "${verify_mount:-}" ] || [ -n "${verify_mount_dev:-}" ]; then
        if detach_dmg_mount_verified "${verify_mount:-}" "${DMG_SNAPSHOT:-}" "${verify_mount_dev:-}"; then
            verify_mount=""
            verify_mount_dev=""
            DMG_SNAPSHOT=""
            ATTACH_ATTEMPTED=0
        else
            detach_rc=$?
            detach_ok=false
        fi
    else
        DMG_SNAPSHOT=""
    fi
    # Remove snapshot ONLY after detach is confirmed AND directory identity/ownership match (B10-29, B13-19, B15-16, B22-12).
    if [ "$detach_ok" = true ] && [ -n "${DMG_SNAPSHOT_DIR:-}" ] && [ -n "${DMG_SNAPSHOT_DIR_ID:-}" ] && [ -d "$DMG_SNAPSHOT_DIR" ] && [ ! -L "$DMG_SNAPSHOT_DIR" ]; then
        local cur_sd_id="" cur_sd_uid=""
        cur_sd_id=$(/usr/bin/stat -f '%d:%i' "$DMG_SNAPSHOT_DIR" 2>/dev/null || true)
        cur_sd_uid=$(/usr/bin/stat -f '%u' "$DMG_SNAPSHOT_DIR" 2>/dev/null || true)
        if [ "$cur_sd_id" = "$DMG_SNAPSHOT_DIR_ID" ] && [ "$cur_sd_uid" = "$(id -u)" ]; then
            rm -rf "$DMG_SNAPSHOT_DIR" 2>/dev/null || true
        fi
        DMG_SNAPSHOT_DIR=""
        DMG_SNAPSHOT_DIR_ID=""
    fi
    if [ "$detach_ok" != true ]; then
        if [ "$detach_rc" -eq 125 ] || [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
            return 125
        fi
        return 1
    fi
    return 0
}

cleanup_all() {
    local code=$?
    _remove_owned_file_verified "${DIGESTS_FILE:-}" "${DIGESTS_FILE_ID:-}"
    DIGESTS_FILE=""
    DIGESTS_FILE_ID=""
    _remove_owned_file_verified "${PREFLIGHT_OFFICIAL_SNAP:-}" "${PREFLIGHT_OFFICIAL_SNAP_ID:-}"
    PREFLIGHT_OFFICIAL_SNAP=""
    PREFLIGHT_OFFICIAL_SNAP_ID=""
    _remove_owned_file_verified "${TEMPLATE_SNAP:-}" "${TEMPLATE_SNAP_ID:-}"
    TEMPLATE_SNAP=""
    TEMPLATE_SNAP_ID=""
    local umount_rc=0
    unmount_dmg || umount_rc=$?
    release_tap_lock
    if [ "$umount_rc" -ne 0 ]; then
        if [ "$umount_rc" -eq 125 ] || [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
            if [ "$code" -eq 0 ] || [ "$code" -eq 1 ]; then
                exit 125
            fi
        elif [ "$code" -eq 0 ]; then
            exit 1
        fi
    fi
}
# Keep FD 7 tap lock held through rendering, atomic replacement, commit, push, and remote readback (B7-03).
trap cleanup_all EXIT

if [ -L "$TAP_LOCK_FILE" ] || [ -d "$TAP_LOCK_FILE" ]; then
    echo "❌ Refusing unsafe Homebrew tap lock path: $TAP_LOCK_FILE" >&2
    exit 1
fi
exec 7<>"$TAP_LOCK_FILE"
if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MScalar::Util=looks_like_number -MPOSIX=isfinite -e '
    my $timeout = shift @ARGV;
    die "invalid lock timeout: $timeout\n"
        if !defined($timeout) || !looks_like_number($timeout) || $timeout !~ /\A[0-9]+(?:\.[0-9]+)?\z/;
    my $t = 0.0 + $timeout;
    die "lock timeout out of range: $timeout\n"
        if !isfinite($t) || $t < 0 || $t > 86400;
    open(my $fh, "+<&=", 7) or die "fdopen 7 failed: $!\n";
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $t;
    # B31-45: Zero denotes a single immediate nonblocking attempt; otherwise clamp sleep to remaining
    # budget, check expiry before retrying, and release any lock acquired past deadline.
    if (flock($fh, LOCK_EX | LOCK_NB)) {
        if ($t > 0 && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
            flock($fh, LOCK_UN);
            exit 11;
        }
        exit 0;
    }
    exit 11 if $t == 0;
    while (1) {
        my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
        exit 11 if $rem <= 0;
        sleep($rem < 0.05 ? $rem : 0.05);
        exit 11 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        if (flock($fh, LOCK_EX | LOCK_NB)) {
            if (clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                flock($fh, LOCK_UN);
                exit 11;
            }
            exit 0;
        }
    }
' "$TAP_LOCK_TIMEOUT"; then
    { exec 7>&-; } 2>/dev/null || true
    echo "❌ Timed out waiting for concurrent Homebrew tap update lock: $TAP_LOCK_FILE" >&2
    exit 1
fi
TAP_LOCK_ACQUIRED=true

TAP_BRANCH=$(git -C "$TAP_DIR" branch --show-current)
if [ "$TAP_BRANCH" != "master" ]; then
    echo "❌ Error: homebrew-tap must be on branch 'master' (current: '${TAP_BRANCH:-detached}')." >&2
    exit 1
fi

# Verify tap origin fetch URL AND unique effective push URL match the expected tap repository
# before modifying files, printing push instructions, or claiming published-tap parity (B5-14).
if [ "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" != "1" ]; then
    verify_origin_matches_target_repo "$EXPECTED_TAP_REPO" "$TAP_DIR"
fi

for rel in "$CASK_REL" "$OFFICIAL_REL"; do
    if [ ! -f "$TAP_DIR/$rel" ]; then
        echo "❌ Error: Required Homebrew cask file missing: $TAP_DIR/$rel" >&2
        exit 1
    fi
    if ! git -C "$TAP_DIR" ls-files --error-unmatch "$rel" >/dev/null 2>&1; then
        echo "❌ Error: Required Homebrew cask file is not tracked in git: $rel" >&2
        exit 1
    fi
done

PENDING_MANUAL_FILE="$TAP_DIR/.flux-cask-pending-v${VERSION}.json"

# B29-05 & B29-06: Shared tap Git index-sync reconciliation helper backed by scripts/git_index_sync.py
# (checked full-buffer write loop + atomic index.lock + live index verification before marker removal).
reconcile_tap_index_sync_journal() {
    python3 - "$TAP_DIR" "$SCRIPT_DIR" <<'PY_RECONCILE_HB_SYNC'
import json, os, subprocess, sys
from pathlib import Path

tap_dir = Path(sys.argv[1])
script_dir = Path(sys.argv[2]).resolve()
_gis_ns = {}
if os.environ.get("FLUX_GIT_INDEX_SYNC_PY"):
    exec(os.environ["FLUX_GIT_INDEX_SYNC_PY"], _gis_ns)
else:
    sys.path.insert(0, str(script_dir))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)
resolve_git_dir = _gis_ns["resolve_git_dir"]
parse_git_index_lock_timeout = _gis_ns["parse_git_index_lock_timeout"]
verify_head_branch_target = _gis_ns["verify_head_branch_target"]
sync_git_index_entries_atomically = _gis_ns["sync_git_index_entries_atomically"]
verify_live_index_reconciled = _gis_ns["verify_live_index_reconciled"]

def git_out(*args: str) -> str:
    return subprocess.check_output(["git", "-C", str(tap_dir), *args], text=True)

git_dir = resolve_git_dir(tap_dir)
sync_marker = git_dir / "flux-hb-index-sync.json"
if not sync_marker.is_file() or sync_marker.is_symlink():
    raise SystemExit(0)
try:
    rec = json.loads(sync_marker.read_text(encoding="utf-8"))
except (json.JSONDecodeError, ValueError, TypeError, OSError) as exc:
    sys.exit(f"❌ Unreadable Homebrew Git index sync journal {sync_marker}: {exc}")
if not isinstance(rec, dict):
    sys.exit(f"❌ Malformed Homebrew Git index sync journal {sync_marker}.")

expected_branch_ref = str(rec.get("branch_ref") or "refs/heads/master")
br_ok, br_reason = verify_head_branch_target(tap_dir, expected_branch_ref)
if not br_ok:
    sys.exit(
        f"❌ Refusing Homebrew Git index reconciliation after branch change ({br_reason}); "
        f"retaining {sync_marker}."
    )
cur_head_oid = git_out("rev-parse", "--verify", expected_branch_ref).strip()
if rec.get("old_head") == cur_head_oid:
    sync_marker.unlink(missing_ok=True)
    raise SystemExit(0)
if rec.get("new_commit") == cur_head_oid and isinstance(rec.get("entries"), dict):
    entries = rec["entries"]
    head_ok = True
    for rel_k, spec_v in entries.items():
        t_lines = [l for l in git_out("ls-tree", expected_branch_ref, "--", rel_k).splitlines() if l.strip()]
        if len(t_lines) != 1:
            head_ok = False
            break
        hm = t_lines[0].split("\t", 1)[0].split()
        if len(hm) < 3 or hm[0] != spec_v.get("new_mode") or hm[2] != spec_v.get("new_oid"):
            head_ok = False
            break
    if not head_ok:
        sys.exit(
            f"❌ Homebrew Git index sync journal {sync_marker} disagrees with {expected_branch_ref} {cur_head_oid[:12]}; "
            "resolve manually before continuing."
        )
    lock_to = parse_git_index_lock_timeout()
    sync_ok, _ = sync_git_index_entries_atomically(
        tap_dir,
        entries,
        lock_timeout=lock_to,
        marker_hint=sync_marker,
        expected_branch_ref=expected_branch_ref,
        expected_head_oid=cur_head_oid,
    )
    if not sync_ok:
        sys.exit(
            f"❌ Timed out waiting for Git index lock while reconciling {sync_marker}; "
            "preserving pending handoff and sync journal for retry."
        )
    reconciled, stale = verify_live_index_reconciled(tap_dir, entries)
    if not reconciled:
        sys.exit(
            f"❌ Live Homebrew tap Git index still holds stale pre-commit entry for {stale!r}; "
            f"retaining {sync_marker}."
        )
    sync_marker.unlink(missing_ok=True)
    sys.stderr.write("ℹ️  Reconciled interrupted Homebrew tap Git index update.\n")
PY_RECONCILE_HB_SYNC
}

# B29-09 & R61 B-F06: Conditionally retire $PENDING_MANUAL_FILE ONLY when its live (dev:ino, sha256)
# still matches the exact handoff snapshot processed under the tap lock, and NEVER report success
# when an I/O or rename error leaves the exact owned handoff file behind!
remove_pending_manual_if_unchanged() {
    local expected_dev_ino="${PENDING_MANUAL_DEV_INO:-}"
    local expected_sha="${PENDING_MANUAL_SHA256:-}"
    [ -n "$expected_dev_ino" ] && [ -n "$expected_sha" ] || return 0
    python3 - "$PENDING_MANUAL_FILE" "$expected_dev_ino" "$expected_sha" <<'PY_RM_PENDING_COND'
import ctypes, errno, hashlib, os, sys, tempfile
from pathlib import Path

p = Path(sys.argv[1])
exp_id, exp_sha = sys.argv[2], sys.argv[3]
if not os.path.lexists(p) or p.is_symlink() or not p.is_file():
    raise SystemExit(0)

_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
_libc.renameatx_np.restype = ctypes.c_int

def _excl_errno(src: str, dst: str) -> int:
    ctypes.set_errno(0)
    rc = _libc.renameatx_np(-2, os.fsencode(src), -2, os.fsencode(dst), 0x00000004)
    if rc == 0:
        return 0
    return ctypes.get_errno() or errno.EIO

def _fsync_dir_local(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)

qdir = Path(tempfile.mkdtemp(prefix=".flux-pending-rm.", dir=str(p.parent)))
qfile = qdir / p.name
try:
    mv_err = _excl_errno(str(p), str(qfile))
    if mv_err != 0:
        if mv_err == errno.ENOENT and not os.path.lexists(p):
            raise SystemExit(0)
        if not os.path.lexists(p):
            raise SystemExit(0)
        if p.is_symlink() or not p.is_file():
            raise SystemExit(0)
        try:
            st_live = os.lstat(p)
            live_id = f"{st_live.st_dev}:{st_live.st_ino}"
            live_sha = hashlib.sha256(p.read_bytes()).hexdigest()
        except OSError as inspect_err:
            sys.stderr.write(
                f"❌ Remote Homebrew tap is verified, but retiring processed handoff {p} failed "
                f"({os.strerror(mv_err)}) and its live state could not be verified ({inspect_err}); "
                f"handoff cleanup is still pending — retry --resume.\n"
            )
            raise SystemExit(1)
        if live_id != exp_id or live_sha != exp_sha:
            raise SystemExit(0)
        sys.stderr.write(
            f"❌ Remote Homebrew tap is verified, but retiring processed handoff {p} failed "
            f"({os.strerror(mv_err)}); the processed handoff remains on disk — retry --resume "
            f"to finish cleanup without committing or pushing again.\n"
        )
        raise SystemExit(1)
    st = os.lstat(qfile)
    got_id = f"{st.st_dev}:{st.st_ino}"
    got_sha = hashlib.sha256(qfile.read_bytes()).hexdigest()
    if got_id == exp_id and got_sha == exp_sha:
        try:
            qfile.unlink(missing_ok=True)
            _fsync_dir_local(p.parent)
        except OSError as rm_err:
            sys.stderr.write(
                f"❌ Remote Homebrew tap is verified, but final removal of quarantined handoff {qfile} "
                f"failed ({rm_err}); cleanup pending.\n"
            )
            raise SystemExit(1)
    else:
        if _excl_errno(str(qfile), str(p)) != 0:
            sys.stderr.write(
                f"⚠️  Pending handoff {p} changed concurrently; preserved replacement at {qfile}.\n"
            )
            qdir = None
finally:
    if qdir is not None:
        try:
            qdir.rmdir()
        except OSError:
            pass
PY_RM_PENDING_COND
}

# R62 RC-F10/PC-F04: Shared verified Homebrew receipt writer used by BOTH --resume-manual AND
# normal/interactive verified-remote completion paths so independent verifiers and publisher
# completion checks always have a manifest- and DMG-bound canonical receipt on disk.
LAST_WRITTEN_HB_RECEIPT=""
write_homebrew_verified_receipt() {
    local remote_oid="$1"
    local verified_dmg_sha="$2"
    local bound_mf_sha="$3"
    local canon_verified="${4:-0}"
    local local_test="${5:-0}"
    mkdir -p "$ARTIFACTS_DIR"
    local receipt_file="$ARTIFACTS_DIR/homebrew-verified-v${VERSION}.json"
    if [ "$canon_verified" -ne 1 ]; then
        receipt_file="$ARTIFACTS_DIR/homebrew-verified-test-v${VERSION}.json"
    fi
    LAST_WRITTEN_HB_RECEIPT="$receipt_file"
    python3 - "$receipt_file" "$VERSION" "$bound_mf_sha" "$verified_dmg_sha" "$remote_oid" "$RENDERED_TAP_SHA256" "$RENDERED_OFFICIAL_SHA256" "$EXPECTED_TAP_REPO_LOWER" "$canon_verified" "$local_test" <<'PY_WRITE_HB_REC'
import json, os, sys, tempfile
from pathlib import Path
out_p, ver, mf_sha, dmg_sha, rem_oid, tap_sha, off_sha, tap_repo, canon_raw, local_raw = sys.argv[1:11]
payload = {
    "schema_version": 2,
    "version": ver,
    "tap_repo": tap_repo,
    "canonical_origin_verified": (canon_raw == "1"),
    "local_test_origin": (local_raw == "1"),
    "manifest_sha256": mf_sha,
    "dmg_sha256": dmg_sha,
    "remote_master_oid": rem_oid,
    "rendered_tap_sha256": tap_sha,
    "rendered_official_sha256": off_sha,
}
p = Path(out_p)
fd, tmp = tempfile.mkstemp(prefix=".hb-verified-", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
PY_WRITE_HB_REC
}

# B33-13: Guarded handoff base refresh (`--refresh-handoff-base`): after an unrelated upstream
# commit fast-forwards origin/master, require strict fast-forward ancestry AND prove neither remote
# cask blob nor Git tree mode changed between the recorded base and origin/master, then atomically
# rebind `expected_base_oid` in `$PENDING_MANUAL_FILE` while holding the tap lock!
if [ "$REFRESH_HANDOFF_BASE" -eq 1 ]; then
    if [ "$RESUME_MANUAL" -eq 1 ]; then
        echo "❌ Error: --refresh-handoff-base and --resume-manual are mutually exclusive." >&2
        exit 5
    fi
    if [ -L "$PENDING_MANUAL_FILE" ] || [ ! -f "$PENDING_MANUAL_FILE" ]; then
        echo "❌ Error: No pending manual Homebrew cask handoff record found at $PENDING_MANUAL_FILE." >&2
        exit 1
    fi
    REFRESH_EXPORTS=$(python3 - "$PENDING_MANUAL_FILE" "$VERSION" "$EXPECTED_TAP_REPO_LOWER" "$MANIFEST_RECORD_SHA256" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" <<'PY_READ_REFRESH'
import hashlib, json, os, re, shlex, sys
from pathlib import Path
p = Path(sys.argv[1])
expected_ver, expected_tap_repo_lower, current_mf_sha, allow_local_raw = sys.argv[2:6]
p_st = os.lstat(p)
p_raw = p.read_bytes()
data = json.loads(p_raw.decode("utf-8"))
if not isinstance(data, dict) or data.get("schema_version") not in (1, 2):
    sys.exit(f"❌ Malformed pending manual handoff record {p}")
if data.get("version") != expected_ver:
    sys.exit(f"❌ Pending manual handoff record version ({data.get('version')!r}) does not match {expected_ver}")
if not data.get("tap_has_origin"):
    sys.exit(f"❌ Pending manual handoff {p} has tap_has_origin=false; nothing to refresh from origin.")
handoff_tap_repo = data.get("tap_repo")
if handoff_tap_repo is not None:
    if not isinstance(handoff_tap_repo, str) or not handoff_tap_repo.strip():
        sys.exit(f"❌ Invalid tap_repo in {p}: {handoff_tap_repo!r}")
    if handoff_tap_repo.strip().lower() != expected_tap_repo_lower:
        sys.exit(f"❌ Pending manual handoff tap_repo ({handoff_tap_repo!r}) does not match target tap ({expected_tap_repo_lower!r}).")
handoff_mf_sha = data.get("manifest_sha256")
if handoff_mf_sha:
    if not current_mf_sha or handoff_mf_sha != current_mf_sha:
        sys.exit(f"❌ Pending manual handoff manifest_sha256 ({handoff_mf_sha[:12]}) does not match current manifest ({current_mf_sha[:12] if current_mf_sha else '<missing>'}).")
if data.get("local_test_origin") is False and allow_local_raw == "1":
    sys.exit(f"❌ Pending manual handoff {p} requires a verified remote origin; refusing FLUX_ALLOW_LOCAL_TAP_ORIGIN=1.")
base_oid = data.get("expected_base_oid")
if not (isinstance(base_oid, str) and re.fullmatch(r"[0-9a-f]{40}", base_oid)):
    sys.exit(f"❌ Invalid expected_base_oid in {p}")
print(f"EXPECTED_BASE_OID={shlex.quote(base_oid)}")
print(f"PENDING_MANUAL_DEV_INO={shlex.quote(f'{p_st.st_dev}:{p_st.st_ino}')}")
print(f"PENDING_MANUAL_SHA256={shlex.quote(hashlib.sha256(p_raw).hexdigest())}")
PY_READ_REFRESH
    )
    eval "$REFRESH_EXPORTS"
    if ! git -C "$TAP_DIR" rev-parse --verify "${EXPECTED_BASE_OID}^{commit}" >/dev/null 2>&1; then
        echo "❌ Recorded base commit ${EXPECTED_BASE_OID} is not present in local homebrew-tap history." >&2
        exit 4
    fi
    git -C "$TAP_DIR" fetch origin master
    REMOTE_MASTER_NOW=$(git -C "$TAP_DIR" rev-parse --verify FETCH_HEAD)
    if [ "$REMOTE_MASTER_NOW" = "$EXPECTED_BASE_OID" ]; then
        echo "ℹ️  Pending manual handoff base ${EXPECTED_BASE_OID:0:12} already matches origin/master."
        exit 0
    fi
    if ! git -C "$TAP_DIR" merge-base --is-ancestor "$EXPECTED_BASE_OID" "$REMOTE_MASTER_NOW"; then
        echo "❌ Remote origin/master (${REMOTE_MASTER_NOW}) is NOT a fast-forward descendant of recorded base (${EXPECTED_BASE_OID}); refusing handoff refresh." >&2
        exit 4
    fi
    # R42 F-11: Require BOTH git ls-tree lookups to succeed (no `|| true` masking errors) and return
    # exactly one verified blob entry with matching mode, OID, and path before advancing expected_base_oid.
    python3 - "$TAP_DIR" "$EXPECTED_BASE_OID" "$REMOTE_MASTER_NOW" "$CASK_REL" "$OFFICIAL_REL" <<'PY_VERIFY_TREE_UNCHANGED' || exit 4
import re, subprocess, sys
tap_dir, base_oid, remote_oid, cask_rel, official_rel = sys.argv[1:6]
entry_re = re.compile(r"^(100644|100755) blob ([0-9a-f]{40})\t(.+)$")
def read_blob_entry(commit_oid, rel_path):
    r = subprocess.run(
        ["git", "-C", tap_dir, "ls-tree", "-z", commit_oid, "--", rel_path],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        sys.stderr.write(
            f"❌ Failed to read Git tree entry for {rel_path} at {commit_oid[:12]} "
            f"(exit {r.returncode}): {r.stderr.strip()}\n"
        )
        sys.exit(4)
    records = [rec for rec in r.stdout.split("\0") if rec]
    if len(records) != 1:
        sys.stderr.write(
            f"❌ Expected exactly 1 blob entry for {rel_path} at {commit_oid[:12]}, "
            f"found {len(records)}; refusing handoff refresh.\n"
        )
        sys.exit(4)
    m = entry_re.match(records[0])
    if not m or m.group(3) != rel_path:
        sys.stderr.write(
            f"❌ Unexpected tree entry for {rel_path} at {commit_oid[:12]}: {records[0]!r}; "
            "refusing handoff refresh.\n"
        )
        sys.exit(4)
    return (m.group(1), m.group(2), m.group(3))

for rel_cask in (cask_rel, official_rel):
    old_e = read_blob_entry(base_oid, rel_cask)
    new_e = read_blob_entry(remote_oid, rel_cask)
    if old_e != new_e:
        sys.stderr.write(
            f"❌ Remote origin/master ({remote_oid}) modified {rel_cask} relative to recorded base "
            f"({base_oid}): {old_e[0]}:{old_e[1][:12]} -> {new_e[0]}:{new_e[1][:12]}; refusing handoff refresh.\n"
        )
        sys.exit(4)
PY_VERIFY_TREE_UNCHANGED
    python3 - "$PENDING_MANUAL_FILE" "$PENDING_MANUAL_DEV_INO" "$PENDING_MANUAL_SHA256" "$EXPECTED_BASE_OID" "$REMOTE_MASTER_NOW" <<'PY_REBIND_HANDOFF'
import hashlib, json, os, sys, tempfile
from pathlib import Path
p = Path(sys.argv[1])
exp_id, exp_sha, old_base, new_base = sys.argv[2:6]
if p.is_symlink() or not p.is_file():
    sys.exit(f"❌ Pending manual handoff {p} disappeared before atomic rebind.")
cur_st = os.lstat(p)
cur_raw = p.read_bytes()
if f"{cur_st.st_dev}:{cur_st.st_ino}" != exp_id or hashlib.sha256(cur_raw).hexdigest() != exp_sha:
    sys.exit(f"❌ Pending manual handoff {p} changed concurrently; refusing base rebind.")
obj = json.loads(cur_raw.decode("utf-8"))
if obj.get("expected_base_oid") != old_base:
    sys.exit(f"❌ Pending manual handoff base changed concurrently.")
obj["expected_base_oid"] = new_base
payload = (json.dumps(obj, indent=2, sort_keys=True) + "\n").encode("utf-8")
fd, tmp = tempfile.mkstemp(prefix=f".{p.name}.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "wb") as fh:
        fh.write(payload)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
PY_REBIND_HANDOFF
    echo "✅ Refreshed pending manual handoff base for v$VERSION: ${EXPECTED_BASE_OID:0:12} -> ${REMOTE_MASTER_NOW:0:12} (fast-forward verified; both cask blobs and modes unchanged)."
    echo "   After fast-forwarding local master to origin/master while preserving both cask files, run:"
    printf '   %s\n' "$(format_resume_manual_command)"
    exit 0
fi

# B22-37: Guarded manual continuation path (`--resume-manual`) that rechecks the exact working tree,
# expected base commit, committed blobs, outgoing commits, and remote origin/master readback!
if [ "$RESUME_MANUAL" -eq 1 ]; then
    if [ -L "$PENDING_MANUAL_FILE" ] || [ ! -f "$PENDING_MANUAL_FILE" ]; then
        echo "❌ Error: No pending manual Homebrew cask handoff record found at $PENDING_MANUAL_FILE." >&2
        exit 1
    fi
    PENDING_EXPORTS=$(python3 - "$PENDING_MANUAL_FILE" "$VERSION" "$CASK_REL" "$OFFICIAL_REL" "$EXPECTED_TAP_REPO_LOWER" "$MANIFEST_RECORD_SHA256" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" <<'PY_READ_PENDING'
import hashlib, json, os, re, shlex, sys
from pathlib import Path
p, expected_ver, cask_rel, off_rel, expected_tap_repo_lower, current_mf_sha, allow_local_raw = sys.argv[1:8]
p = Path(p)
try:
    p_st = os.lstat(p)
    p_raw_bytes = p.read_bytes()
    p_dev_ino = f"{p_st.st_dev}:{p_st.st_ino}"
    p_sha256 = hashlib.sha256(p_raw_bytes).hexdigest()
    data = json.loads(p_raw_bytes.decode("utf-8"))
except Exception as exc:
    sys.exit(f"❌ Corrupt pending manual handoff record {p}: {exc}")
if not isinstance(data, dict) or data.get("schema_version") not in (1, 2):
    sys.exit(f"❌ Malformed pending manual handoff record {p}")
if data.get("version") != expected_ver:
    sys.exit(f"❌ Pending manual handoff record version ({data.get('version')!r}) does not match {expected_ver}")
base_oid = data.get("expected_base_oid")
tap_sha = data.get("rendered_tap_sha256")
off_sha = data.get("rendered_official_sha256")
commit_msg = data.get("commit_msg")
has_origin = data.get("tap_has_origin")
changed = data.get("changed_files")
dmg_sha = data.get("dmg_sha256")
handoff_tap_repo = data.get("tap_repo")
handoff_mf_sha = data.get("manifest_sha256")
handoff_local_test = data.get("local_test_origin")
handoff_tap_mode = data.get("expected_tap_mode")
handoff_off_mode = data.get("expected_official_mode")
if handoff_tap_mode is not None and handoff_tap_mode not in ("100644", "100755"):
    sys.exit(f"❌ Invalid expected_tap_mode in {p}: {handoff_tap_mode!r}")
if handoff_off_mode is not None and handoff_off_mode not in ("100644", "100755"):
    sys.exit(f"❌ Invalid expected_official_mode in {p}: {handoff_off_mode!r}")
if dmg_sha is not None and not (isinstance(dmg_sha, str) and re.fullmatch(r"[0-9a-f]{64}", dmg_sha)):
    sys.exit(f"❌ Invalid dmg_sha256 in {p}")
if handoff_tap_repo is not None:
    if not isinstance(handoff_tap_repo, str) or not handoff_tap_repo.strip():
        sys.exit(f"❌ Invalid tap_repo in {p}")
    if handoff_tap_repo.strip().lower() != expected_tap_repo_lower:
        sys.exit(
            f"❌ Pending manual handoff tap_repo ({handoff_tap_repo!r}) does not match target tap "
            f"({expected_tap_repo_lower!r}); refusing cross-repository resume."
        )
if handoff_mf_sha is not None and handoff_mf_sha != "":
    if not (isinstance(handoff_mf_sha, str) and re.fullmatch(r"[0-9a-f]{64}", handoff_mf_sha)):
        sys.exit(f"❌ Invalid manifest_sha256 in {p}")
    # B27-20: A previously manifest-bound handoff MUST still have its matching live manifest
    # on disk; missing or advanced manifests MUST abort resume rather than disabling verification!
    if not current_mf_sha:
        sys.exit(
            f"❌ Pending manual handoff {p} is bound to manifest {handoff_mf_sha[:12]} for v{expected_ver}, "
            f"but no matching v{expected_ver} release manifest exists on disk; refusing unverified resume."
        )
    if handoff_mf_sha != current_mf_sha:
        sys.exit(
            f"❌ Pending manual handoff manifest_sha256 ({handoff_mf_sha[:12]}) disagrees with current "
            f"manifest ({current_mf_sha[:12]}); refusing stale handoff resume."
        )
if handoff_local_test is not None:
    if type(handoff_local_test) is not bool:
        sys.exit(f"❌ Invalid local_test_origin in {p}")
    if not handoff_local_test and allow_local_raw == "1":
        sys.exit(
            f"❌ Pending manual handoff {p} requires a verified remote origin; "
            f"refusing FLUX_ALLOW_LOCAL_TAP_ORIGIN=1."
        )
if not (isinstance(base_oid, str) and re.fullmatch(r"[0-9a-f]{40}", base_oid)):
    sys.exit(f"❌ Invalid expected_base_oid in {p}")
if not (isinstance(tap_sha, str) and re.fullmatch(r"[0-9a-f]{64}", tap_sha)):
    sys.exit(f"❌ Invalid rendered_tap_sha256 in {p}")
if not (isinstance(off_sha, str) and re.fullmatch(r"[0-9a-f]{64}", off_sha)):
    sys.exit(f"❌ Invalid rendered_official_sha256 in {p}")
if not isinstance(commit_msg, str) or not commit_msg.strip():
    sys.exit(f"❌ Invalid commit_msg in {p}")
if type(has_origin) is not bool:
    sys.exit(f"❌ Invalid tap_has_origin in {p}")
if not isinstance(changed, list) or not changed or not all(isinstance(x, str) and x in (cask_rel, off_rel) for x in changed):
    sys.exit(f"❌ Invalid changed_files in {p}")
print(f"EXPECTED_BASE_OID={shlex.quote(base_oid)}")
print(f"RENDERED_TAP_SHA256={shlex.quote(tap_sha)}")
print(f"RENDERED_OFFICIAL_SHA256={shlex.quote(off_sha)}")
print(f"HANDOFF_DMG_SHA256={shlex.quote(dmg_sha or '')}")
print(f"HANDOFF_MANIFEST_SHA256={shlex.quote(handoff_mf_sha or '')}")
print(f"HANDOFF_TAP_MODE={shlex.quote(handoff_tap_mode or '')}")
print(f"HANDOFF_OFF_MODE={shlex.quote(handoff_off_mode or '')}")
print(f"COMMIT_MSG={shlex.quote(commit_msg)}")
print(f"RECORDED_TAP_HAS_ORIGIN={'1' if has_origin else '0'}")
print(f"PENDING_MANUAL_DEV_INO={shlex.quote(p_dev_ino)}")
print(f"PENDING_MANUAL_SHA256={shlex.quote(p_sha256)}")
print("CHANGED_FILES=(" + " ".join(shlex.quote(x) for x in changed) + ")")
PY_READ_PENDING
    )
    eval "$PENDING_EXPORTS"
    cd "$TAP_DIR"
    CUR_TAP_SHA=$(shasum -a 256 "$TAP_DIR/$CASK_REL" | awk '{print $1}')
    CUR_OFF_SHA=$(shasum -a 256 "$TAP_DIR/$OFFICIAL_REL" | awk '{print $1}')
    if [ "$CUR_TAP_SHA" != "$RENDERED_TAP_SHA256" ] || [ "$CUR_OFF_SHA" != "$RENDERED_OFFICIAL_SHA256" ]; then
        echo "❌ Cask files changed after manual handoff (expected tap=$RENDERED_TAP_SHA256 official=$RENDERED_OFFICIAL_SHA256, got tap=$CUR_TAP_SHA official=$CUR_OFF_SHA); refusing guarded commit/push." >&2
        exit 1
    fi
    # B23-22 & B27-20: Reconcile BOTH rendered cask checksums (and handoff dmg_sha256) against any
    # current same-version manifest (or FLUX_EXPECTED_DMG_SHA256) BEFORE committing or pushing;
    # manifest-bound handoffs REQUIRE a verified manifest DMG digest!
    if [ -n "$HANDOFF_MANIFEST_SHA256" ] && [ -z "${MANIFEST_BOUND_DMG_SHA:-}" ]; then
        echo "❌ Manifest-bound manual handoff for v$VERSION lacks a verified manifest DMG SHA-256; refusing resume." >&2
        exit 1
    fi
    RESUME_EXPECTED_DMG_SHA="${MANIFEST_BOUND_DMG_SHA:-${FLUX_EXPECTED_DMG_SHA256:-}}"
    if [ -n "$RESUME_EXPECTED_DMG_SHA" ]; then
        if [ -n "$HANDOFF_DMG_SHA256" ] && [ "$HANDOFF_DMG_SHA256" != "$RESUME_EXPECTED_DMG_SHA" ]; then
            echo "❌ Manual handoff DMG SHA-256 ($HANDOFF_DMG_SHA256) disagrees with current v$VERSION manifest digest ($RESUME_EXPECTED_DMG_SHA); refusing to publish superseded checksum." >&2
            exit 1
        fi
        python3 - "$TAP_DIR/$CASK_REL" "$TAP_DIR/$OFFICIAL_REL" "$RESUME_EXPECTED_DMG_SHA" <<'PY_RECONCILE_CASK_SHA'
from __future__ import annotations
import pathlib, re, sys

def parse_top_level_sha256(content: str) -> list[str]:
    """R46 F-19: Depth- and heredoc-aware parser matching rendering & correction verification."""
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
            sm = re.match(r'^sha256[ \t]+"([^"]+)"[ \t]*$', stripped)
            if sm:
                top_hashes.append(sm.group(1))
    return top_hashes

tap_p, off_p, expected_sha = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
for label, path in (("tap cask", tap_p), ("official cask", off_p)):
    hashes = parse_top_level_sha256(path.read_text(encoding="utf-8"))
    if hashes != [expected_sha]:
        sys.exit(
            f"❌ Rendered {label} ({path}) sha256 {hashes!r} disagrees with current manifest digest "
            f"{expected_sha!r}; refusing to publish superseded checksum."
        )
PY_RECONCILE_CASK_SHA
    fi
    # B23-26 & B25-05: Recompute live origin remote presence and canonical identity on --resume-manual!
    TAP_HAS_ORIGIN=0
    CANONICAL_TAP_VERIFIED=0
    if git remote get-url origin >/dev/null 2>&1; then
        TAP_HAS_ORIGIN=1
        if [ "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" != "1" ]; then
            verify_origin_matches_target_repo "$EXPECTED_TAP_REPO" "$TAP_DIR"
            if [ "$EXPECTED_TAP_REPO_LOWER" = "$CANONICAL_TAP_REPO" ]; then
                verify_origin_matches_target_repo "$CANONICAL_TAP_REPO" "$TAP_DIR"
                CANONICAL_TAP_VERIFIED=1
            fi
        fi
    fi
    # B24-18 & B25-05: Bind receipts to exact tap repository and manifest identity.
    # Only canonical xykong/homebrew-tap readback (without local-origin bypass) may write the
    # formal receipt and finalize the formal publication checkpoint! Non-canonical or local-origin
    # test resumes write a separate test receipt and leave the formal checkpoint pending.
    record_verified_homebrew_and_finalize_publisher() {
        local remote_oid="$1"
        local verified_dmg_sha="${RESUME_EXPECTED_DMG_SHA:-$HANDOFF_DMG_SHA256}"
        local bound_mf_sha="${MANIFEST_RECORD_SHA256:-$HANDOFF_MANIFEST_SHA256}"
        write_homebrew_verified_receipt "$remote_oid" "$verified_dmg_sha" "$bound_mf_sha" "$CANONICAL_TAP_VERIFIED" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}"
        local receipt_file="$LAST_WRITTEN_HB_RECEIPT"
        if [ "$CANONICAL_TAP_VERIFIED" -ne 1 ]; then
            echo "ℹ️  Non-canonical or local-origin tap ($EXPECTED_TAP_REPO_LOWER, local=${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}) verified; wrote test receipt $receipt_file and left formal publication checkpoint unchanged." >&2
            return 0
        fi
        # B29-09: Release the tap lock BEFORE invoking publish-release.sh --finalize-homebrew
        # (which acquires the producing checkout lock) so publisher + manual recovery NEVER form
        # an AB-BA lock cycle! The verified receipt is already durably written under the tap lock,
        # and $PENDING_MANUAL_FILE removal remains conditional on its exact captured identity.
        release_tap_lock
        if [ -n "${FLUX_TEST_HB_BEFORE_FINALIZE_READY_FILE:-}" ]; then
            printf 'released\n' > "$FLUX_TEST_HB_BEFORE_FINALIZE_READY_FILE"
        fi
        if [ -n "${FLUX_TEST_HB_BEFORE_FINALIZE_RELEASE_FILE:-}" ]; then
            python3 - "$FLUX_TEST_HB_BEFORE_FINALIZE_RELEASE_FILE" <<'PY_WAIT_FIN_REL'
import sys, time
from pathlib import Path
p = Path(sys.argv[1])
dl = time.monotonic() + 10.0
while time.monotonic() < dl and not p.exists():
    time.sleep(0.02)
PY_WAIT_FIN_REL
        fi
        local cp_file="$ARTIFACTS_DIR/publication-checkpoint-v${VERSION}.json"
        local fin_script="$SCRIPT_DIR/publish-release.sh"
        local require_formal_finalize=0
        if [ -n "$bound_mf_sha" ] || [ -e "$cp_file" ] || [ -L "$cp_file" ]; then
            require_formal_finalize=1
        fi
        if [ "$require_formal_finalize" -eq 1 ]; then
            local retry_cmd
            if [ -e "$PENDING_MANUAL_FILE" ] || [ -L "$PENDING_MANUAL_FILE" ]; then
                retry_cmd="HOMEBREW_TAP_DIR=$(printf '%q' "$TAP_DIR") $(printf '%q' "$SCRIPT_DIR/update-homebrew-cask.sh") --resume-manual $(printf '%q' "$VERSION")"
            else
                retry_cmd="HOMEBREW_TAP_DIR=$(printf '%q' "$TAP_DIR") $(printf '%q' "$fin_script") --finalize-homebrew $(printf '%q' "$VERSION")"
            fi
            if [ -L "$cp_file" ] || [ ! -f "$cp_file" ] || [ ! -r "$cp_file" ]; then
                echo "❌ Homebrew remote verification succeeded (receipt saved at $receipt_file), but required publication checkpoint $cp_file is missing or unreadable; retaining pending handoff $PENDING_MANUAL_FILE." >&2
                printf '   Recovery: %s\n' "$retry_cmd" >&2
                return 1
            fi
            if [ ! -x "$fin_script" ]; then
                echo "❌ Homebrew remote verification succeeded (receipt saved at $receipt_file), but publisher finalizer $fin_script is not executable; retaining pending handoff $PENDING_MANUAL_FILE." >&2
                printf '   Recovery: chmod +x %s && %s\n' "$(printf '%q' "$fin_script")" "$retry_cmd" >&2
                return 1
            fi
            if ! HOMEBREW_TAP_DIR="$TAP_DIR" "$SCRIPT_DIR/publish-release.sh" --finalize-homebrew "$VERSION"; then
                echo "⚠️  Homebrew remote verification succeeded, but finalizing publication checkpoint failed; retaining pending handoff $PENDING_MANUAL_FILE. Run:" >&2
                printf '   %s\n' "$retry_cmd" >&2
                return 1
            fi
            if ! python3 - "$cp_file" "$VERSION" "$bound_mf_sha" <<'PY_VERIFY_CP_DONE'
import json, sys
from pathlib import Path
def _strict_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out
cp, ver, mf_sha = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
if cp.is_symlink() or not cp.is_file():
    raise SystemExit(1)
data = json.loads(cp.read_text(encoding="utf-8"), object_pairs_hook=_strict_pairs)
if not isinstance(data, dict) or data.get("version") != ver or data.get("homebrew") != "complete":
    raise SystemExit(1)
if mf_sha and data.get("manifest_sha256") != mf_sha:
    raise SystemExit(1)
PY_VERIFY_CP_DONE
            then
                echo "❌ Publisher finalizer returned zero, but $cp_file readback does not confirm homebrew=complete for v$VERSION; retaining pending handoff $PENDING_MANUAL_FILE." >&2
                printf '   Recovery: HOMEBREW_TAP_DIR=%s %s --finalize-homebrew %s\n' "$(printf '%q' "$TAP_DIR")" "$(printf '%q' "$fin_script")" "$(printf '%q' "$VERSION")" >&2
                return 1
            fi
        fi
        return 0
    }

    # B26-18: Resolve expected tree modes strictly from EXPECTED_BASE_OID (or handoff pinned modes,
    # never mutable HEAD!) so a failed first resume commit with 100755 can NEVER become the baseline
    # for a second resume!
    PINNED_BASE_MODES=$(python3 - "$TAP_DIR" "$EXPECTED_BASE_OID" "$CASK_REL" "$OFFICIAL_REL" "${HANDOFF_TAP_MODE:-}" "${HANDOFF_OFF_MODE:-}" <<'PY_BASE_MODES'
import shlex, subprocess, sys
tap_dir, base_oid, c_rel, o_rel, h_tap, h_off = sys.argv[1:7]
res = {}
for key, rel, h_val in (("TAP", c_rel, h_tap), ("OFF", o_rel, h_off)):
    tree_lines = [l for l in subprocess.check_output(["git", "-C", tap_dir, "ls-tree", base_oid, "--", rel], text=True).splitlines() if l.strip()]
    if len(tree_lines) != 1:
        sys.exit(f"❌ Refusing guarded resume: unexpected base ({base_oid[:12]}) tree entry for {rel}: {tree_lines!r}")
    base_mode = tree_lines[0].split("\t", 1)[0].split()[0]
    if h_val and h_val != base_mode:
        sys.exit(f"❌ Refusing guarded resume: handoff expected mode ({h_val}) disagrees with base ({base_oid[:12]}) mode ({base_mode}) for {rel}.")
    res[key] = base_mode
print(f"EXPECTED_TAP_TREE_MODE={shlex.quote(res['TAP'])}")
print(f"EXPECTED_OFF_TREE_MODE={shlex.quote(res['OFF'])}")
PY_BASE_MODES
    )
    eval "$PINNED_BASE_MODES"

    # B29-05: Reconcile any pending local Git index-sync journal BEFORE checking the
    # remote-already-matches shortcut so a timed-out prior index update is ALWAYS repaired and
    # verified before reporting a finished handoff or deleting $PENDING_MANUAL_FILE!
    reconcile_tap_index_sync_journal

    CUR_HEAD_OID=$(git rev-parse --verify HEAD)
    if [ "$TAP_HAS_ORIGIN" -eq 1 ]; then
        git fetch origin master
        REMOTE_MASTER_PRE=$(git rev-parse --verify FETCH_HEAD)
        if [ "$REMOTE_MASTER_PRE" != "$EXPECTED_BASE_OID" ]; then
            REM_PRE_TAP=$(git show "${REMOTE_MASTER_PRE}:$CASK_REL" 2>/dev/null | shasum -a 256 | awk '{print $1}' || true)
            REM_PRE_OFF=$(git show "${REMOTE_MASTER_PRE}:$OFFICIAL_REL" 2>/dev/null | shasum -a 256 | awk '{print $1}' || true)
            REM_PRE_TAP_MODE=$(git ls-tree "${REMOTE_MASTER_PRE}" -- "$CASK_REL" 2>/dev/null | awk '{print $1}' || true)
            REM_PRE_OFF_MODE=$(git ls-tree "${REMOTE_MASTER_PRE}" -- "$OFFICIAL_REL" 2>/dev/null | awk '{print $1}' || true)
            if [ "$REM_PRE_TAP" != "$RENDERED_TAP_SHA256" ] || [ "$REM_PRE_OFF" != "$RENDERED_OFFICIAL_SHA256" ] \
                || [ "$REM_PRE_TAP_MODE" != "$EXPECTED_TAP_TREE_MODE" ] || [ "$REM_PRE_OFF_MODE" != "$EXPECTED_OFF_TREE_MODE" ]; then
                echo "❌ Remote origin/master moved (${REMOTE_MASTER_PRE} != expected base ${EXPECTED_BASE_OID}) without matching v$VERSION digests/modes; refusing guarded resume." >&2
                exit 4
            fi
            # B23-25: Remote origin/master ALREADY contains exact matching blobs for both casks!
            # Re-verify remote advertised OID and reconcile cleanly WITHOUT creating a redundant
            # local commit or non-fast-forward push!
            ADVERTISED_PRE_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
            if [ -z "$ADVERTISED_PRE_OID" ] || [ "$ADVERTISED_PRE_OID" != "$REMOTE_MASTER_PRE" ]; then
                echo "❌ Remote origin/master advertised OID (${ADVERTISED_PRE_OID:-<empty>}) moved away from verified matching commit (${REMOTE_MASTER_PRE})." >&2
                exit 4
            fi
            record_verified_homebrew_and_finalize_publisher "$REMOTE_MASTER_PRE"
            remove_pending_manual_if_unchanged
            echo "✅ Remote origin/master (${REMOTE_MASTER_PRE}) already matches both rendered v$VERSION cask digests; reconciled without redundant commit or push."
            exit 0
        fi
    fi
    # Reject any unrelated tracked working-tree modifications outside the two cask files!
    EXTRA_DIRTY=$(python3 - "$TAP_DIR" "$CASK_REL" "$OFFICIAL_REL" <<'PY_EXTRA_DIRTY'
import subprocess, sys
tap_dir, c_rel, o_rel = sys.argv[1:4]
allowed = {c_rel, o_rel}
for line in subprocess.check_output(["git", "-C", tap_dir, "status", "--porcelain", "--untracked-files=no"], text=True).splitlines():
    if not line.strip():
        continue
    path = line[3:].strip()
    if path not in allowed:
        print(line)
PY_EXTRA_DIRTY
    )
    if [ -n "$EXTRA_DIRTY" ]; then
        echo "❌ Unrelated tracked changes exist in homebrew-tap; refusing guarded resume:" >&2
        printf '%s\n' "$EXTRA_DIRTY" >&2
        exit 1
    fi
    # B23-23, B25-18, B26-18, B27-19, B28-22 & B28-23: AFTER git fetch, first reconcile any
    # interrupted commit-index sync journal atomically under Git's real `index.lock` (repairing
    # ONLY exact recorded stale base blobs while preserving independent user edits!). Then
    # re-verify working-tree bytes + modes + HEAD + stage-0 entries for BOTH casks, journal old/new
    # commits + exact pre-commit stage-0 entries BEFORE moving HEAD, commit via isolated index,
    # advance HEAD via update-ref CAS, and synchronize the real index atomically under ONE exclusive
    # `index.lock` (never overwriting concurrent index edits!).
    COMMITTED_TAP_OID=$(python3 - "$TAP_DIR" "$EXPECTED_BASE_OID" "$CUR_HEAD_OID" "$COMMIT_MSG" "$CASK_REL" "$RENDERED_TAP_SHA256" "$EXPECTED_TAP_TREE_MODE" "$OFFICIAL_REL" "$RENDERED_OFFICIAL_SHA256" "$EXPECTED_OFF_TREE_MODE" "$SCRIPT_DIR" <<'PY_CHECK_AND_COMMIT_TAP'
import hashlib, json, os, stat, subprocess, sys, tempfile, time
from pathlib import Path

tap_dir, exp_base_oid, cur_head_oid, commit_msg, c_rel, c_sha, c_mode, o_rel, o_sha, o_mode, script_dir_s = sys.argv[1:12]
targets = [(c_rel, c_sha, c_mode), (o_rel, o_sha, o_mode)]
_gis_ns = {}
if os.environ.get("FLUX_GIT_INDEX_SYNC_PY"):
    exec(os.environ["FLUX_GIT_INDEX_SYNC_PY"], _gis_ns)
else:
    sys.path.insert(0, str(Path(script_dir_s).resolve()))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)
resolve_git_dir = _gis_ns["resolve_git_dir"]
parse_git_index_lock_timeout = _gis_ns["parse_git_index_lock_timeout"]
verify_head_branch_target = _gis_ns["verify_head_branch_target"]
advance_branch_ref_checked = _gis_ns["advance_branch_ref_checked"]
sync_git_index_entries_atomically = _gis_ns["sync_git_index_entries_atomically"]
verify_live_index_reconciled = _gis_ns["verify_live_index_reconciled"]
lock_to = parse_git_index_lock_timeout()
expected_branch_ref = "refs/heads/master"

def git_out(*args: str, env=None) -> str:
    return subprocess.check_output(["git", "-C", tap_dir, *args], text=True, env=env)

br_ok, br_reason = verify_head_branch_target(tap_dir, expected_branch_ref)
if not br_ok:
    sys.exit(f"❌ Refusing guarded resume after branch change ({br_reason}).")

git_dir = resolve_git_dir(tap_dir)
sync_marker = git_dir / "flux-hb-index-sync.json"

def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)

def _atomic_write_json(path: Path, payload: dict) -> None:
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _fsync_dir(path.parent)

def verify_all_targets():
    captured = {}
    for rel, rendered_sha, expected_mode in targets:
        full_p = Path(tap_dir) / rel
        wt_st = os.lstat(full_p)
        if stat.S_ISLNK(wt_st.st_mode) or not stat.S_ISREG(wt_st.st_mode):
            sys.exit(f"❌ Refusing guarded resume: working-tree path {rel} is not a regular file.")
        wt_mode = "100755" if (wt_st.st_mode & 0o111) else "100644"
        if wt_mode != expected_mode:
            sys.exit(
                f"❌ Refusing guarded resume: working-tree file mode for {rel} ({wt_mode}) differs from "
                f"pinned base mode ({expected_mode}); refusing commit/push."
            )
        wt_bytes = full_p.read_bytes()
        wt_sha = hashlib.sha256(wt_bytes).hexdigest()
        if wt_sha != rendered_sha:
            sys.exit(
                f"❌ Refusing guarded resume: working-tree bytes for {rel} changed during fetch "
                f"({wt_sha[:12]} != rendered {rendered_sha[:12]}); leaving HEAD and index untouched."
            )
        tree_lines = [l for l in git_out("ls-tree", "HEAD", "--", rel).splitlines() if l.strip()]
        if len(tree_lines) != 1:
            sys.exit(f"❌ Refusing guarded resume: unexpected HEAD tree entry for {rel}: {tree_lines!r}")
        head_mode = tree_lines[0].split("\t", 1)[0].split()[0]
        if head_mode != expected_mode:
            sys.exit(
                f"❌ Refusing guarded resume: local HEAD tree mode for {rel} ({head_mode}) differs from "
                f"pinned base mode ({expected_mode}); refusing push."
            )
        stage_lines = [l for l in git_out("ls-files", "--stage", "--", rel).splitlines() if l.strip()]
        if len(stage_lines) != 1:
            sys.exit(f"❌ Refusing guarded resume: unmerged or unexpected git index state for {rel}: {stage_lines!r}")
        idx_meta = stage_lines[0].split("\t", 1)[0].split()
        if len(idx_meta) < 3 or idx_meta[2] != "0":
            sys.exit(f"❌ Refusing guarded resume: non-stage-0 git index entry for {rel}: {stage_lines[0]!r}")
        idx_mode, idx_oid = idx_meta[0], idx_meta[1]
        if idx_mode != expected_mode:
            sys.exit(
                f"❌ Refusing guarded resume: staged index mode for {rel} ({idx_mode}) differs from "
                f"pinned base mode ({expected_mode}); preserving index-only mode edit untouched."
            )
        head_bytes = subprocess.check_output(["git", "-C", tap_dir, "show", f"HEAD:{rel}"])
        idx_bytes = subprocess.check_output(["git", "-C", tap_dir, "show", f":0:{rel}"])
        head_sha = hashlib.sha256(head_bytes).hexdigest()
        idx_sha = hashlib.sha256(idx_bytes).hexdigest()
        if idx_sha != head_sha and idx_sha != rendered_sha:
            sys.exit(
                f"❌ Refusing guarded resume: staged index blob for {rel} ({idx_sha[:12]}) differs from "
                f"both HEAD ({head_sha[:12]}) and rendered bytes ({rendered_sha[:12]}); preserving staged edit untouched."
            )
        needs_commit = (wt_sha != head_sha) or (idx_sha != head_sha)
        captured[rel] = (wt_bytes, expected_mode, idx_mode, idx_oid, needs_commit)
    return captured

cap = verify_all_targets()
to_commit = [rel for rel, info in cap.items() if info[4]]
if not to_commit:
    print(cur_head_oid)
    raise SystemExit(0)

if cur_head_oid != exp_base_oid:
    sys.exit(f"❌ Local homebrew-tap HEAD ({cur_head_oid}) moved past expected manual-handoff base ({exp_base_oid}); refusing to mix intervening commits.")

tfd, tmp_idx = tempfile.mkstemp(prefix="flux-hb-idx-", dir=str(git_dir))
os.close(tfd)
blob_oids = {}
sync_entries = {}
try:
    os.unlink(tmp_idx)
    iso_env = os.environ.copy()
    iso_env["GIT_INDEX_FILE"] = tmp_idx
    subprocess.run(["git", "-C", tap_dir, "read-tree", cur_head_oid], env=iso_env, check=True)
    for rel in to_commit:
        wt_bytes, expected_mode, orig_m, orig_o, _ = cap[rel]
        b_oid = subprocess.check_output(["git", "-C", tap_dir, "hash-object", "-w", "--stdin"], input=wt_bytes).decode("utf-8").strip()
        blob_oids[rel] = (expected_mode, b_oid)
        sync_entries[rel] = {
            "orig_idx_mode": orig_m,
            "orig_idx_oid": orig_o,
            "new_mode": expected_mode,
            "new_oid": b_oid,
        }
        subprocess.run(["git", "-C", tap_dir, "update-index", "--cacheinfo", f"{expected_mode},{b_oid},{rel}"], env=iso_env, check=True)
    tree_oid = subprocess.check_output(["git", "-C", tap_dir, "write-tree"], env=iso_env, text=True).strip()
    new_commit = subprocess.check_output(
        ["git", "-C", tap_dir, "commit-tree", tree_oid, "-p", cur_head_oid, "-m", commit_msg],
        env=iso_env, text=True,
    ).strip()
    # Re-verify branch binding, worktree bytes + stage-0 entries immediately before advancing refs/heads/master!
    br_ok2, br_reason2 = verify_head_branch_target(tap_dir, expected_branch_ref, expected_oid=cur_head_oid)
    if not br_ok2:
        sys.exit(f"❌ Refusing guarded resume commit after branch/HEAD change ({br_reason2}); leaving refs and index untouched.")
    recheck = verify_all_targets()
    for rel in to_commit:
        if recheck[rel][2:4] != cap[rel][2:4]:
            sys.exit(f"❌ Concurrent staged index edit detected on {rel} right before commit; leaving HEAD and index untouched.")
    # B28-22 & B30-02: Persist exact branch ref, old/new commit + pre-commit stage-0 entries BEFORE moving refs/heads/master!
    _atomic_write_json(sync_marker, {
        "branch_ref": expected_branch_ref,
        "old_head": cur_head_oid,
        "new_commit": new_commit,
        "entries": sync_entries,
    })
    advance_branch_ref_checked(tap_dir, expected_branch_ref, new_commit, cur_head_oid, commit_msg)
    if os.environ.get("FLUX_TEST_HB_STOP_AFTER_UPDATE_REF") == "1":
        os._exit(96)
finally:
    try:
        os.unlink(tmp_idx)
    except OSError:
        pass

# Optional deterministic test barrier right before taking real index.lock (B28-23).
if os.environ.get("FLUX_TEST_HB_BEFORE_INDEX_SYNC_READY_FILE"):
    Path(os.environ["FLUX_TEST_HB_BEFORE_INDEX_SYNC_READY_FILE"]).write_text("ready\n", encoding="utf-8")
if os.environ.get("FLUX_TEST_HB_BEFORE_INDEX_SYNC_RELEASE_FILE"):
    _dl_is = time.monotonic() + 10.0
    while time.monotonic() < _dl_is and not Path(os.environ["FLUX_TEST_HB_BEFORE_INDEX_SYNC_RELEASE_FILE"]).exists():
        time.sleep(0.02)

sync_ok, _ = sync_git_index_entries_atomically(
    tap_dir,
    sync_entries,
    lock_timeout=lock_to,
    allow_test_partial=True,
    marker_hint=sync_marker,
    expected_branch_ref=expected_branch_ref,
    expected_head_oid=new_commit,
)
if not sync_ok:
    sys.exit(
        f"❌ Committed Homebrew tap update at {new_commit[:12]}, but timed out waiting for Git index lock; "
        f"retaining {sync_marker} and pending handoff before push."
    )
reconciled, stale = verify_live_index_reconciled(tap_dir, sync_entries)
if not reconciled:
    sys.exit(
        f"❌ Live Homebrew tap Git index still holds stale pre-commit entry for {stale!r} after sync; "
        f"retaining {sync_marker} and pending handoff before push."
    )
sync_marker.unlink(missing_ok=True)
print(new_commit)
PY_CHECK_AND_COMMIT_TAP
    )
    COMMITTED_TAP_SHA=$(git show "${COMMITTED_TAP_OID}:$CASK_REL" | shasum -a 256 | awk '{print $1}')
    COMMITTED_OFF_SHA=$(git show "${COMMITTED_TAP_OID}:$OFFICIAL_REL" | shasum -a 256 | awk '{print $1}')
    COMMITTED_TAP_MODE=$(git ls-tree "${COMMITTED_TAP_OID}" -- "$CASK_REL" | awk '{print $1}')
    COMMITTED_OFF_MODE=$(git ls-tree "${COMMITTED_TAP_OID}" -- "$OFFICIAL_REL" | awk '{print $1}')
    if [ "$COMMITTED_TAP_SHA" != "$RENDERED_TAP_SHA256" ] || [ "$COMMITTED_OFF_SHA" != "$RENDERED_OFFICIAL_SHA256" ] \
        || [ "$COMMITTED_TAP_MODE" != "$EXPECTED_TAP_TREE_MODE" ] || [ "$COMMITTED_OFF_MODE" != "$EXPECTED_OFF_TREE_MODE" ]; then
        echo "❌ Committed tap blobs/modes at ${COMMITTED_TAP_OID} differ from rendered digests/modes (modes: tap=$COMMITTED_TAP_MODE expected=$EXPECTED_TAP_TREE_MODE, off=$COMMITTED_OFF_MODE expected=$EXPECTED_OFF_TREE_MODE); refusing push." >&2
        exit 1
    fi
    if [ "$TAP_HAS_ORIGIN" -eq 1 ]; then
        if ! git merge-base --is-ancestor "$EXPECTED_BASE_OID" "$COMMITTED_TAP_OID" 2>/dev/null; then
            echo "❌ Local tap HEAD ($COMMITTED_TAP_OID) does not descend from expected base ($EXPECTED_BASE_OID); refusing push." >&2
            exit 4
        fi
        python3 - "$EXPECTED_BASE_OID" "$COMMITTED_TAP_OID" "$CASK_REL" "$OFFICIAL_REL" <<'PY_RESUME_OUTGOING'
import subprocess, sys
base_oid, tip_oid, cask_rel, official_rel = sys.argv[1:5]
allowed = {cask_rel.encode('utf-8'), official_rel.encode('utf-8')}
merges = [c for c in subprocess.check_output(['git', 'rev-list', '--merges', f'{base_oid}..{tip_oid}'], text=True).splitlines() if c]
if merges:
    sys.exit(f"❌ Refusing tap push: unpushed merge commit(s) found ({', '.join(merges[:3])}).")
commits = [c for c in subprocess.check_output(['git', 'rev-list', f'{base_oid}..{tip_oid}'], text=True).splitlines() if c]
for c in commits:
    raw = subprocess.check_output(['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', '-z', c])
    changed = {p for p in raw.split(b'\0') if p}
    extra = sorted(changed - allowed)
    if extra:
        rendered = ', '.join(repr(p.decode('utf-8', 'surrogateescape')) for p in extra)
        sys.exit(f"❌ Refusing tap push: commit {c[:12]} touches unrelated path(s) ({rendered}).")
PY_RESUME_OUTGOING
        # B30-02: Refuse push if HEAD switched away from refs/heads/master or refs/heads/master moved!
        PUSH_SYMREF=$(git symbolic-ref -q HEAD || true)
        PUSH_MASTER_OID=$(git rev-parse --verify refs/heads/master 2>/dev/null || true)
        if [ "$PUSH_SYMREF" != "refs/heads/master" ] || [ "$PUSH_MASTER_OID" != "$COMMITTED_TAP_OID" ]; then
            echo "❌ Refusing tap push: HEAD ($PUSH_SYMREF) or refs/heads/master ($PUSH_MASTER_OID) diverged from committed OID ($COMMITTED_TAP_OID)." >&2
            exit 1
        fi
        git push --no-follow-tags origin "${COMMITTED_TAP_OID}:refs/heads/master"
        git fetch origin master
        REMOTE_MASTER_NOW=$(git rev-parse --verify FETCH_HEAD)
        REMOTE_TAP_SHA=$(git show "${REMOTE_MASTER_NOW}:$CASK_REL" | shasum -a 256 | awk '{print $1}')
        REMOTE_OFF_SHA=$(git show "${REMOTE_MASTER_NOW}:$OFFICIAL_REL" | shasum -a 256 | awk '{print $1}')
        REMOTE_TAP_MODE=$(git ls-tree "${REMOTE_MASTER_NOW}" -- "$CASK_REL" | awk '{print $1}')
        REMOTE_OFF_MODE=$(git ls-tree "${REMOTE_MASTER_NOW}" -- "$OFFICIAL_REL" | awk '{print $1}')
        if [ "$REMOTE_TAP_SHA" != "$RENDERED_TAP_SHA256" ] || [ "$REMOTE_OFF_SHA" != "$RENDERED_OFFICIAL_SHA256" ] \
            || [ "$REMOTE_TAP_MODE" != "$EXPECTED_TAP_TREE_MODE" ] || [ "$REMOTE_OFF_MODE" != "$EXPECTED_OFF_TREE_MODE" ]; then
            echo "❌ Remote published tap cask blobs/modes on origin/master (${REMOTE_MASTER_NOW}) diverge from rendered v$VERSION digests/modes." >&2
            exit 4
        fi
        ADVERTISED_MASTER_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
        if [ -z "$ADVERTISED_MASTER_OID" ] || [ "$ADVERTISED_MASTER_OID" != "$REMOTE_MASTER_NOW" ]; then
            echo "❌ Remote origin/master advertised OID (${ADVERTISED_MASTER_OID:-<empty>}) moved away from verified commit (${REMOTE_MASTER_NOW})." >&2
            exit 4
        fi
        record_verified_homebrew_and_finalize_publisher "$REMOTE_MASTER_NOW"
        remove_pending_manual_if_unchanged
        echo "✅ Guarded manual Homebrew tap commit/push completed and verified on origin/master."
        exit 0
    else
        # B23-26: No remote origin exists! NEVER announce push verification on origin/master and
        # preserve local-only pending handoff until pushed or matched on a configured remote!
        echo "⚠️  Committed locally at ${COMMITTED_TAP_OID}, but no 'origin' remote is configured; preserving pending handoff $PENDING_MANUAL_FILE until pushed to origin/master." >&2
        exit 3
    fi
fi

# B29-05: Also reconcile any pending tap index-sync journal before a fresh update run.
reconcile_tap_index_sync_journal

# B31-17: Under the tap lock BEFORE touching either cask, check for an existing
# `.flux-cask-pending-v<VERSION>.json` handoff record! Validate its schema, version, tap repo,
# manifest binding, and DMG digest so a normal update can NEVER clobber or discard another
# checkout's or another manifest's manual handoff record!
PENDING_MANUAL_DEV_INO=""
PENDING_MANUAL_SHA256=""
EXISTING_PENDING_MATCH=0
if [ -L "$PENDING_MANUAL_FILE" ] || [ -e "$PENDING_MANUAL_FILE" ]; then
    EXISTING_PENDING_EXPORTS=$(python3 - "$PENDING_MANUAL_FILE" "$VERSION" "$EXPECTED_TAP_REPO_LOWER" "$MANIFEST_RECORD_SHA256" "${MANIFEST_BOUND_DMG_SHA:-${FLUX_EXPECTED_DMG_SHA256:-}}" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" <<'PY_PRECHECK_PENDING'
import hashlib, json, os, re, shlex, sys
from pathlib import Path

p = Path(sys.argv[1])
expected_ver, expected_tap_repo_lower, cur_mf_sha, exp_dmg_sha, allow_local_raw = sys.argv[2:7]
if p.is_symlink() or not p.is_file():
    sys.exit(f"❌ Existing pending handoff {p} is not a regular file; resolve manually.")
raw = p.read_bytes()
st = os.lstat(p)
p_id = f"{st.st_dev}:{st.st_ino}"
p_sha = hashlib.sha256(raw).hexdigest()
try:
    data = json.loads(raw.decode("utf-8"))
except Exception as exc:
    sys.exit(f"❌ Existing pending manual handoff {p} is unreadable ({exc}); refusing to overwrite.")
if not isinstance(data, dict) or data.get("schema_version") not in (1, 2):
    sys.exit(f"❌ Existing pending manual handoff {p} has unsupported schema; refusing to overwrite.")
if data.get("version") != expected_ver:
    sys.exit(f"❌ Existing pending manual handoff {p} belongs to v{data.get('version')!r}, not v{expected_ver}; refusing to overwrite.")
h_repo = str(data.get("tap_repo") or "").strip().lower()
if h_repo and h_repo != expected_tap_repo_lower:
    sys.exit(f"❌ Existing pending manual handoff {p} targets {h_repo!r}, not {expected_tap_repo_lower!r}; refusing to overwrite.")
h_mf = str(data.get("manifest_sha256") or "")
if h_mf != cur_mf_sha:
    sys.exit(
        f"❌ Existing pending manual handoff {p} is bound to manifest {h_mf[:12] or '<none>'} "
        f"(current checkout: {cur_mf_sha[:12] or '<none>'}); finish it with --resume-manual or remove it explicitly."
    )
h_dmg = str(data.get("dmg_sha256") or "")
if exp_dmg_sha and h_dmg and h_dmg != exp_dmg_sha:
    sys.exit(
        f"❌ Existing pending manual handoff {p} is bound to DMG {h_dmg[:12]} "
        f"(current: {exp_dmg_sha[:12]}); refusing to overwrite another build's handoff."
    )
if data.get("local_test_origin") is True and allow_local_raw != "1":
    sys.exit(f"❌ Existing pending manual handoff {p} was created with local_test_origin=1; refusing to overwrite.")
print(f"PENDING_MANUAL_DEV_INO={shlex.quote(p_id)}")
print(f"PENDING_MANUAL_SHA256={shlex.quote(p_sha)}")
print("EXISTING_PENDING_MATCH=1")
PY_PRECHECK_PENDING
    )
    eval "$EXISTING_PENDING_EXPORTS"
fi

echo "🍺 Updating Homebrew Cask for v$VERSION..."
echo ""

# Snapshot the DMG into a private read-only copy so hashing and mounting inspect the exact same
# immutable bytes, and bind against FLUX_EXPECTED_DMG_SHA256 (or versioned release manifest) (B7-04).
DMG_SNAPSHOT_DIR=$(mktemp -d)
DMG_SNAPSHOT_DIR_ID=$(/usr/bin/stat -f '%d:%i' "$DMG_SNAPSHOT_DIR" 2>/dev/null || true)
DMG_SNAPSHOT="$DMG_SNAPSHOT_DIR/FluxMarkdown.dmg"
cp "$DMG_PATH" "$DMG_SNAPSHOT"
chmod 0444 "$DMG_SNAPSHOT"

SHA256=$(shasum -a 256 "$DMG_SNAPSHOT" | awk '{print $1}')
if ! [[ "$SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "❌ Error: Failed to calculate valid 64-hex SHA256 for $DMG_SNAPSHOT (got: '$SHA256')" >&2
    exit 1
fi
EXPECTED_DMG_SHA="${MANIFEST_BOUND_DMG_SHA:-${FLUX_EXPECTED_DMG_SHA256:-}}"
if [ -n "$EXPECTED_DMG_SHA" ] && [ "$SHA256" != "$EXPECTED_DMG_SHA" ]; then
    echo "❌ Error: DMG snapshot SHA-256 ($SHA256) does not match frozen release SHA-256 ($EXPECTED_DMG_SHA); refusing cask update." >&2
    exit 1
fi
echo "✅ Calculated SHA256: $SHA256"
echo ""

# B25-17: Anchor installer template resolution to $REPO_ROOT and take ONE immutable snapshot
# consumed by both interrupted-update recognition and final cask rendering!
if [ -L "$TEMPLATE_FILE" ] || [ ! -f "$TEMPLATE_FILE" ]; then
    echo "❌ Error: Required Homebrew cask template missing or symlinked: $TEMPLATE_FILE" >&2
    exit 1
fi
TEMPLATE_SNAP=$(mktemp)
TEMPLATE_SNAP_ID=$(/usr/bin/stat -f '%d:%i' "$TEMPLATE_SNAP" 2>/dev/null || true)
cp "$TEMPLATE_FILE" "$TEMPLATE_SNAP"

TAP_PREFLIGHT_HEAD=$(git -C "$TAP_DIR" rev-parse --verify HEAD)
PREFLIGHT_HALF_UPDATE=0
PREFLIGHT_ALLOWED_WT=""
if [ "$ALLOW_DIRTY" -ne 1 ]; then
    TAP_STATUS=$(git -C "$TAP_DIR" status --porcelain --untracked-files=no)
    if [ -n "$TAP_STATUS" ]; then
        # P2-10 & B23-24: Resume a provable half-completed OR exact two-file completed update for
        # THIS exact version + SHA256 (derived strictly from HEAD + rendered template, zero staged
        # or unrelated edits!) so an interruption right after the second swap recovers cleanly!
        PREFLIGHT_WT_TMP=$(mktemp)
        PREFLIGHT_RESUME_OK=0
        if python3 - "$TAP_DIR" "$CASK_REL" "$OFFICIAL_REL" "$VERSION" "$SHA256" "$TEMPLATE_SNAP" >"$PREFLIGHT_WT_TMP" <<'PY_RESUME'
import pathlib, re, subprocess, sys
tap_dir, cask_rel, official_rel, version, sha256, template_snap = sys.argv[1:7]
status_lines = [
    l for l in subprocess.check_output(
        ["git", "-C", tap_dir, "status", "--porcelain", "--untracked-files=no"], text=True
    ).splitlines() if l.strip()
]
allowed_single = [f" M {cask_rel}"]
allowed_both = sorted([f" M {cask_rel}", f" M {official_rel}"])
allowed_off_only = [f" M {official_rel}"]
sorted_status = sorted(status_lines)
if sorted_status not in (allowed_single, allowed_both, allowed_off_only):
    raise SystemExit(1)

expected_tap = pathlib.Path(template_snap).read_text(encoding="utf-8")
expected_tap = expected_tap.replace("@VERSION@", version).replace("@SHA256@", sha256)
actual_tap = (pathlib.Path(tap_dir) / cask_rel).read_text(encoding="utf-8")
if actual_tap != expected_tap:
    raise SystemExit(1)

if f" M {official_rel}" in sorted_status:
    # Verify official draft on disk matches exact top-level version/sha256 replacement applied to HEAD:official_rel!
    head_off = subprocess.check_output(["git", "-C", tap_dir, "show", f"HEAD:{official_rel}"]).decode("utf-8")
    out_lines = []
    v_subs = 0
    s_subs = 0
    depth = 0
    heredoc_end = None
    for raw_line in head_off.splitlines(keepends=True):
        if heredoc_end is not None:
            out_lines.append(raw_line)
            if raw_line.strip() == heredoc_end:
                heredoc_end = None
            continue
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            out_lines.append(raw_line)
            continue
        hd_m = re.search(r'<<[-~]?[\'"]?([A-Za-z_][A-Za-z0-9_]*)[\'"]?', stripped)
        if hd_m:
            heredoc_end = hd_m.group(1)
        if re.match(r'^end\b', stripped):
            if depth > 0:
                depth -= 1
            out_lines.append(raw_line)
            continue
        if depth == 0 and re.match(r'^cask[ \t]+"[^"]+"[ \t]+do\b', stripped):
            depth = 1
            out_lines.append(raw_line)
            continue
        if depth >= 1 and re.search(r'\bdo\b(?:\s*\|[^|]*\|)?\s*$', stripped):
            depth += 1
            out_lines.append(raw_line)
            continue
        if depth == 1:
            vm = re.match(r'^([ \t]*version[ \t]+)"([^"]+)"([ \t]*\r?\n?)$', raw_line)
            if vm:
                out_lines.append(f'{vm.group(1)}"{version}"{vm.group(3)}')
                v_subs += 1
                continue
            sm = re.match(r'^([ \t]*sha256[ \t]+)"([^"]+)"([ \t]*\r?\n?)$', raw_line)
            if sm:
                out_lines.append(f'{sm.group(1)}"{sha256}"{sm.group(3)}')
                s_subs += 1
                continue
        out_lines.append(raw_line)
    if v_subs != 1 or s_subs != 1:
        raise SystemExit(1)
    expected_off = "".join(out_lines)
    actual_off = (pathlib.Path(tap_dir) / official_rel).read_text(encoding="utf-8")
    if actual_off != expected_off:
        raise SystemExit(1)
else:
    diff_off = subprocess.run(["git", "-C", tap_dir, "diff", "--quiet", "HEAD", "--", official_rel])
    if diff_off.returncode != 0:
        raise SystemExit(1)
print("\n".join(sorted_status))
PY_RESUME
        then
            PREFLIGHT_RESUME_OK=1
            PREFLIGHT_ALLOWED_WT=$(cat "$PREFLIGHT_WT_TMP")
        fi
        rm -f "$PREFLIGHT_WT_TMP" || true
        if [ "$PREFLIGHT_RESUME_OK" -ne 1 ]; then
            echo "❌ Error: homebrew-tap has pre-existing local tracked changes; clean or commit them before updating:" >&2
            printf '%s\n' "$TAP_STATUS" >&2
            exit 1
        fi
        PREFLIGHT_HALF_UPDATE=1
        echo "ℹ️  Detected provable interrupted cask update for v$VERSION; resuming cleanly."
    fi
fi

# B15-07: Capture exact preflight baseline bytes and digests BEFORE DMG mount/verify and network fetch
# so concurrent edits saved during mount or fetch are NEVER overwritten or silently included in the release!
PREFLIGHT_TAP_SHA=$(shasum -a 256 "$CASK_FILE" | awk '{print $1}')
PREFLIGHT_OFFICIAL_SHA=$(shasum -a 256 "$OFFICIAL_CASK_FILE" | awk '{print $1}')
PREFLIGHT_OFFICIAL_SNAP=$(mktemp)
PREFLIGHT_OFFICIAL_SNAP_ID=$(/usr/bin/stat -f '%d:%i' "$PREFLIGHT_OFFICIAL_SNAP" 2>/dev/null || true)
cp "$OFFICIAL_CASK_FILE" "$PREFLIGHT_OFFICIAL_SNAP"

IMAGEINFO_RC=0
_run_bounded_hdiutil "${FLUX_HDIUTIL_CMD_TIMEOUT:-60}" hdiutil imageinfo "$DMG_SNAPSHOT" >/dev/null || IMAGEINFO_RC=$?
if [ "$IMAGEINFO_RC" -ne 0 ]; then
    if [ "$IMAGEINFO_RC" -eq 124 ]; then
        echo "❌ Timed out inspecting DMG via hdiutil imageinfo; refusing cask update" >&2
        exit 124
    else
        echo "❌ Invalid DMG (hdiutil imageinfo rc=$IMAGEINFO_RC); refusing cask update" >&2
        # B19-14: Never forward raw tool exit codes 2-5 that collide with tap-outcome codes!
        exit 1
    fi
fi

verify_mount=$(mktemp -d)
ATTACH_RC=0
ATTACH_ATTEMPTED=1
attach_dmg_mount_bounded "$DMG_SNAPSHOT" "$verify_mount" "${FLUX_HDIUTIL_CMD_TIMEOUT:-60}" || ATTACH_RC=$?
verify_mount_dev="$ATTACHED_DMG_DEV"
if [ "$ATTACH_RC" -ne 0 ]; then
    if [ "$ATTACH_RC" -eq 124 ]; then
        echo "❌ Timed out attaching DMG for cask verification; refusing cask update" >&2
        exit 124
    elif [ "$ATTACH_RC" -eq 125 ] || [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        echo "❌ Unresolved hdiutil process group while attaching DMG for cask verification; refusing cask update" >&2
        exit 125
    else
        echo "❌ Failed to attach DMG for cask verification (rc=$ATTACH_RC); refusing cask update" >&2
        # B19-14: Map attach failures to exit 1 so publish-release.sh never misclassifies them as tap outcomes 2-5!
        exit 1
    fi
fi
# B30-13: Require a regular non-symlink executable vendor installer (never accept a directory or symlink!),
# and verify its SHA-256 against the pinned release commit digest whenever available!
if [ -L "$verify_mount/install-flux-markdown.sh" ] || [ ! -f "$verify_mount/install-flux-markdown.sh" ] || [ ! -x "$verify_mount/install-flux-markdown.sh" ]; then
    echo "❌ DMG vendor installer must be a regular non-symlink executable file; refusing cask update" >&2
    exit 1
fi
if [ -n "${MANIFEST_BOUND_INSTALLER_SHA:-}" ]; then
    MOUNTED_INSTALLER_SHA=$(shasum -a 256 "$verify_mount/install-flux-markdown.sh" | awk '{print $1}')
    if [ "$MOUNTED_INSTALLER_SHA" != "$MANIFEST_BOUND_INSTALLER_SHA" ]; then
        echo "❌ Mounted DMG install-flux-markdown.sh SHA-256 ($MOUNTED_INSTALLER_SHA) does not match pinned digest ($MANIFEST_BOUND_INSTALLER_SHA); refusing cask update" >&2
        exit 1
    fi
fi
MOUNTED_APP="$verify_mount/FluxMarkdown.app"
if [ ! -d "$MOUNTED_APP" ]; then
    echo "❌ DMG lacks FluxMarkdown.app; refusing cask update" >&2
    exit 1
fi
MOUNTED_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
MOUNTED_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNTED_APP/Contents/Info.plist" 2>/dev/null || true)
if [ "$MOUNTED_ID" != "com.xykong.Markdown" ] || [ "$MOUNTED_VER" != "$VERSION" ]; then
    echo "❌ Mounted DMG app mismatch (id='$MOUNTED_ID', version='$MOUNTED_VER', expected com.xykong.Markdown / $VERSION)" >&2
    exit 1
fi
# Unmount the snapshot only — keep FD 7 tap lock AND EXIT trap active through commit & remote verification (B7-03, B10-29).
UMOUNT_RC=0
unmount_dmg || UMOUNT_RC=$?
if [ "$UMOUNT_RC" -ne 0 ]; then
    echo "❌ Failed to detach temporary DMG mount; refusing to proceed with active mount." >&2
    if [ "$UMOUNT_RC" -eq 125 ] || [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        exit 125
    fi
    exit 1
fi

# B10-13: Fetch remote master base BEFORE modifying files so unrelated unpushed commits in the tap
# are detected before editing or pushing.
TAP_HAS_ORIGIN=0
TAP_REMOTE_BASE_OID=""
TAP_PRE_UPDATE_HEAD=$(git -C "$TAP_DIR" rev-parse --verify HEAD)
if git -C "$TAP_DIR" remote get-url origin >/dev/null 2>&1; then
    TAP_HAS_ORIGIN=1
    git -C "$TAP_DIR" fetch origin master
    TAP_REMOTE_BASE_OID=$(git -C "$TAP_DIR" rev-parse --verify FETCH_HEAD)
fi

# 2. Render AND strictly validate BOTH cask files from preflight baseline BEFORE atomic exchange (B15-07).
echo "🔧 Rendering, validating, and converging BOTH tap cask and official cask draft..."
DIGESTS_FILE=$(mktemp)
DIGESTS_FILE_ID=$(/usr/bin/stat -f '%d:%i' "$DIGESTS_FILE" 2>/dev/null || true)
python3 - "$VERSION" "$SHA256" "$CASK_FILE" "$OFFICIAL_CASK_FILE" "$DIGESTS_FILE" "$TAP_HAS_ORIGIN" "$TAP_PRE_UPDATE_HEAD" "$TAP_REMOTE_BASE_OID" "$TAP_DIR" "$TAP_PREFLIGHT_HEAD" "$PREFLIGHT_TAP_SHA" "$PREFLIGHT_OFFICIAL_SHA" "$PREFLIGHT_OFFICIAL_SNAP" "$ALLOW_DIRTY" "$PREFLIGHT_HALF_UPDATE" "$CASK_REL" "$PREFLIGHT_ALLOWED_WT" "$TEMPLATE_SNAP" <<'PY_CASK'
from __future__ import annotations

import ctypes, hashlib, os, pathlib, re, signal, stat, subprocess, sys, tempfile

(
    version, checksum, tap_path_str, official_path_str, digests_out_path,
    tap_has_origin_raw, tap_pre_head, tap_remote_base, tap_dir_str,
    tap_preflight_head, preflight_tap_sha, preflight_official_sha,
    preflight_official_snap_str, allow_dirty_raw, preflight_half_raw, cask_rel, preflight_allowed_wt_raw,
    template_snap_str,
) = sys.argv[1:19]
tap_has_origin = (tap_has_origin_raw == "1")
allow_dirty = (allow_dirty_raw == "1")
preflight_half = (preflight_half_raw == "1")
expected_download_url = 'https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg'
expected_tap_livecheck_url = 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml'


def parse_cask_metadata(content: str) -> dict[str, list[str]]:
    """Parse top-level cask directives separately from nested livecheck blocks, ignoring heredocs/comments."""
    top_versions: list[str] = []
    top_hashes: list[str] = []
    top_urls: list[str] = []
    livecheck_urls: list[str] = []

    depth = 0
    in_livecheck = False
    livecheck_depth = 0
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
            if in_livecheck and depth == livecheck_depth:
                in_livecheck = False
                livecheck_depth = 0
            if depth > 0:
                depth -= 1
            continue

        if depth == 0 and re.match(r'^cask[ \t]+"[^"]+"[ \t]+do\b', stripped):
            depth = 1
            continue

        if depth == 1 and re.match(r'^livecheck[ \t]+do\b', stripped):
            depth = 2
            in_livecheck = True
            livecheck_depth = 2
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
            um = re.match(r'^url[ \t]+"([^"]+)"', stripped)
            if um:
                top_urls.append(um.group(1))
                continue
        elif in_livecheck and depth == livecheck_depth:
            um = re.match(r'^url[ \t]+"([^"]+)"', stripped)
            if um:
                livecheck_urls.append(um.group(1))
                continue
            sym = re.match(r'^url[ \t]+(:[a-z_][a-z0-9_]*)\b', stripped)
            if sym:
                livecheck_urls.append(sym.group(1))
                continue

    return {
        "versions": top_versions,
        "sha256": top_hashes,
        "download_urls": top_urls,
        "livecheck_urls": livecheck_urls,
    }


def validate_rendered_cask(label: str, content: str, *, role: str) -> None:
    meta = parse_cask_metadata(content)
    if meta["versions"] != [version]:
        sys.exit(f"❌ {label} must contain exactly one top-level version {version!r}, found {meta['versions']!r}")
    if meta["sha256"] != [checksum]:
        sys.exit(f"❌ {label} must contain exactly one top-level sha256 {checksum!r}, found {meta['sha256']!r}")
    if meta["download_urls"] != [expected_download_url]:
        sys.exit(
            f"❌ {label} must contain expected top-level release url {expected_download_url!r}, "
            f"found {meta['download_urls']!r}"
        )
    if role == "tap":
        if meta["livecheck_urls"] != [expected_tap_livecheck_url]:
            sys.exit(
                f"❌ {label} must contain expected livecheck url {expected_tap_livecheck_url!r}, "
                f"found {meta['livecheck_urls']!r}"
            )
    elif role == "official":
        allowed_official_livechecks = ([":stable"], [expected_tap_livecheck_url])
        if meta["livecheck_urls"] not in allowed_official_livechecks:
            sys.exit(
                f"❌ {label} has unexpected livecheck url(s) {meta['livecheck_urls']!r}; "
                f"expected :stable or {expected_tap_livecheck_url!r}"
            )
    else:
        sys.exit(f"❌ Unknown cask role: {role!r}")


def replace_top_level_metadata(content: str, new_version: str, new_checksum: str) -> tuple[str, int, int]:
    out_lines: list[str] = []
    v_subs = 0
    s_subs = 0
    depth = 0
    heredoc_end: str | None = None

    for raw_line in content.splitlines(keepends=True):
        if heredoc_end is not None:
            out_lines.append(raw_line)
            if raw_line.strip() == heredoc_end:
                heredoc_end = None
            continue

        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            out_lines.append(raw_line)
            continue

        hd_match = re.search(r'<<[-~]?[\'"]?([A-Za-z_][A-Za-z0-9_]*)[\'"]?', stripped)
        if hd_match:
            heredoc_end = hd_match.group(1)

        if re.match(r'^end\b', stripped):
            if depth > 0:
                depth -= 1
            out_lines.append(raw_line)
            continue

        if depth == 0 and re.match(r'^cask[ \t]+"[^"]+"[ \t]+do\b', stripped):
            depth = 1
            out_lines.append(raw_line)
            continue

        if depth >= 1 and re.search(r'\bdo\b(?:\s*\|[^|]*\|)?\s*$', stripped):
            depth += 1
            out_lines.append(raw_line)
            continue

        if depth == 1:
            updated, vc = re.subn(r'^([ \t]*version[ \t]+)"[^"]*"([ \t]*\r?\n?)$', rf'\1"{new_version}"\2', raw_line)
            if vc:
                v_subs += vc
                out_lines.append(updated)
                continue
            updated, sc = re.subn(r'^([ \t]*sha256[ \t]+)"[^"]*"([ \t]*\r?\n?)$', rf'\1"{new_checksum}"\2', raw_line)
            if sc:
                s_subs += sc
                out_lines.append(updated)
                continue

        out_lines.append(raw_line)

    return "".join(out_lines), v_subs, s_subs


def stage_temp_bytes(path: pathlib.Path, payload: bytes, mode: int) -> str:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        return tmp_name
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _fsync_dir_path(dir_path: pathlib.Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def atomic_write_bytes(path: pathlib.Path, payload: bytes, mode: int) -> None:
    tmp_name = stage_temp_bytes(path, payload, mode)
    try:
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    _fsync_dir_path(path.parent)

template = pathlib.Path(template_snap_str).read_text(encoding="utf-8")
expected_tap = template.replace("@VERSION@", version).replace("@SHA256@", checksum)

tap_path = pathlib.Path(tap_path_str)
official_path = pathlib.Path(official_path_str)
preflight_official_bytes = pathlib.Path(preflight_official_snap_str).read_bytes()

# B15-07: Revalidate HEAD, index cleanliness, and BOTH cask files against preflight baseline AFTER fetch!
if tap_pre_head != tap_preflight_head:
    sys.exit(
        f"❌ homebrew-tap HEAD moved during preflight/fetch ({tap_preflight_head} -> {tap_pre_head}); "
        f"refusing to overwrite or mix concurrent changes."
    )
if not allow_dirty:
    idx_changes = subprocess.check_output(["git", "-C", tap_dir_str, "diff", "--cached", "--name-only"], text=True).strip()
    if idx_changes:
        sys.exit(f"❌ homebrew-tap git index changed during preflight/fetch ({idx_changes!r}); aborting.")
    wt_status = sorted([
        l for l in subprocess.check_output(
            ["git", "-C", tap_dir_str, "status", "--porcelain", "--untracked-files=no"], text=True
        ).splitlines() if l.strip()
    ])
    allowed_wt = sorted([l for l in preflight_allowed_wt_raw.splitlines() if l.strip()]) if preflight_half else []
    if wt_status != allowed_wt:
        sys.exit(
            f"❌ Detected concurrent tracked change in homebrew-tap during preflight/fetch ({wt_status!r}); "
            f"preserving working edits untouched and aborting."
        )

original_tap_stat = os.lstat(tap_path)
original_official_stat = os.lstat(official_path)
original_tap_id = (original_tap_stat.st_dev, original_tap_stat.st_ino)
original_official_id = (original_official_stat.st_dev, original_official_stat.st_ino)
original_tap_bytes = tap_path.read_bytes()
original_official_bytes = official_path.read_bytes()
if hashlib.sha256(original_tap_bytes).hexdigest() != preflight_tap_sha:
    sys.exit(
        f"❌ Detected concurrent edit to {tap_path} during preflight/fetch; preserving your edit untouched and aborting."
    )
if hashlib.sha256(original_official_bytes).hexdigest() != preflight_official_sha or original_official_bytes != preflight_official_bytes:
    sys.exit(
        f"❌ Detected concurrent edit to {official_path} during preflight/fetch; preserving your edit untouched and aborting."
    )
original_tap_mode = stat.S_IMODE(original_tap_stat.st_mode)
original_official_mode = stat.S_IMODE(original_official_stat.st_mode)
original_tap = original_tap_bytes.decode("utf-8")
original_official = preflight_official_bytes.decode("utf-8")

updated_official, v_subs, s_subs = replace_top_level_metadata(original_official, version, checksum)
if v_subs != 1 or s_subs != 1:
    sys.exit(
        f"❌ Official cask draft has malformed metadata fields (version replacements={v_subs}, sha256 replacements={s_subs}); refusing partial update"
    )

# Validate BOTH in memory before writing either file.
validate_rendered_cask(str(tap_path), expected_tap, role="tap")
validate_rendered_cask(str(official_path), updated_official, role="official")

expected_tap_bytes = expected_tap.encode("utf-8")
updated_official_bytes = updated_official.encode("utf-8")
need_tap = (original_tap_bytes != expected_tap_bytes)
need_official = (updated_official_bytes != original_official_bytes)

# B11-16: Check unpushed local commits BEFORE mutating either cask file whenever a write is needed,
# leaving the read-only resume path intact when both files already match the target bytes.
if (need_tap or need_official) and tap_has_origin and tap_pre_head != tap_remote_base:
    sys.exit(
        f"❌ Error: homebrew-tap has unpushed local commit(s) ({tap_pre_head} != origin/master {tap_remote_base}); "
        f"refusing to modify casks or mix unrelated local work into cask update."
    )

# B15-07: Stage & fsync BOTH temp files and exchange via atomic RENAME_SWAP retaining the displaced
# originals so a concurrent save during exchange is NEVER lost; verify displaced bytes match
# preflight digests BEFORE unlinking backups, rolling back cleanly on ANY mismatch or signal!
_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
_libc.renameatx_np.restype = ctypes.c_int


def _swap_files(a: str, b: str) -> bool:
    return _libc.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 0x00000002) == 0


tap_tmp = None
official_tmp = None
tap_replaced = False
official_replaced = False
committed = False
deferred_sig: list[int] = []
prev_handlers: dict[int, object] = {}


def _defer_signal(signum: int, _frame: object) -> None:
    if not deferred_sig:
        deferred_sig.append(signum)


try:
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        prev_handlers[sig] = signal.getsignal(sig)
        signal.signal(sig, _defer_signal)

    if "original_tap_id" not in locals():
        _tap_pre_st = os.lstat(tap_path)
        original_tap_id = (_tap_pre_st.st_dev, _tap_pre_st.st_ino)
    if "original_official_id" not in locals():
        _off_pre_st = os.lstat(official_path)
        original_official_id = (_off_pre_st.st_dev, _off_pre_st.st_ino)
    tap_tmp = stage_temp_bytes(tap_path, expected_tap_bytes, original_tap_mode) if need_tap else None
    official_tmp = stage_temp_bytes(official_path, updated_official_bytes, original_official_mode) if need_official else None
    staged_tap_id = (lambda s: (s.st_dev, s.st_ino))(os.lstat(tap_tmp)) if tap_tmp is not None else None
    staged_official_id = (lambda s: (s.st_dev, s.st_ino))(os.lstat(official_tmp)) if official_tmp is not None else None

    if deferred_sig:
        raise SystemExit(128 + deferred_sig[0])

    if tap_tmp is not None:
        if not _swap_files(tap_tmp, str(tap_path)):
            raise OSError(f"Atomic RENAME_SWAP failed for {tap_path}")
        tap_replaced = True
        disp_tap_st = os.lstat(tap_tmp)
        if (disp_tap_st.st_dev, disp_tap_st.st_ino) != original_tap_id or pathlib.Path(tap_tmp).read_bytes() != original_tap_bytes:
            raise ValueError(f"Concurrent edit detected on {tap_path} during atomic exchange")
    if deferred_sig and official_tmp is not None:
        raise SystemExit(128 + deferred_sig[0])
    if official_tmp is not None:
        if not _swap_files(official_tmp, str(official_path)):
            raise OSError(f"Atomic RENAME_SWAP failed for {official_path}")
        official_replaced = True
        disp_off_st = os.lstat(official_tmp)
        if (disp_off_st.st_dev, disp_off_st.st_ino) != original_official_id or pathlib.Path(official_tmp).read_bytes() != original_official_bytes:
            raise ValueError(f"Concurrent edit detected on {official_path} during atomic exchange")
    # R55 B-06: Sync containing directories after cask replacements before declaring committed!
    synced_parents = set()
    for p_dir in (
        tap_path.parent if tap_tmp is not None else None,
        official_path.parent if official_tmp is not None else None,
    ):
        if p_dir is not None and str(p_dir) not in synced_parents:
            _fsync_dir_path(p_dir)
            synced_parents.add(str(p_dir))
    # B17-11 & R60 B-F05: Both replacements succeeded and parent dirs are synced; declare committed
    # so cleanup cannot half-rollback one cask, AND re-verify each displaced original's identity,
    # mode, and exact bytes immediately before unlinking so edits saved through a pre-swap open fd
    # are NEVER silently deleted — preserve any changed/unreadable copy and fail on conflict!
    committed = True
    if os.environ.get("FLUX_TEST_HOMEBREW_SIGNAL_AFTER_SECOND_SWAP") == "1":
        os.kill(os.getpid(), signal.SIGTERM)
    displaced_conflicts: list[str] = []
    for label, leftover_name, exp_id, exp_mode, exp_bytes in (
        ("tap", "tap_tmp", original_tap_id, original_tap_mode, original_tap_bytes),
        ("official", "official_tmp", original_official_id, original_official_mode, original_official_bytes),
    ):
        leftover_path = tap_tmp if leftover_name == "tap_tmp" else official_tmp
        if leftover_path is None:
            continue
        conflict_reason = None
        try:
            if os.path.islink(leftover_path) or not os.path.isfile(leftover_path):
                conflict_reason = "displaced backup is missing or non-regular"
            else:
                final_st = os.lstat(leftover_path)
                final_bytes = pathlib.Path(leftover_path).read_bytes()
                if (final_st.st_dev, final_st.st_ino) != exp_id:
                    conflict_reason = f"identity changed ({(final_st.st_dev, final_st.st_ino)} != {exp_id})"
                elif stat.S_IMODE(final_st.st_mode) != exp_mode:
                    conflict_reason = f"mode changed ({oct(stat.S_IMODE(final_st.st_mode))} != {oct(exp_mode)})"
                elif final_bytes != exp_bytes:
                    conflict_reason = "bytes changed after exchange (open-descriptor edit detected)"
        except OSError as inspect_err:
            conflict_reason = f"could not verify displaced backup ({inspect_err})"
        if conflict_reason is not None:
            # Preserve the modified/unverified displaced file untouched (clear var so `finally` never unlinks it!).
            displaced_conflicts.append(f"{label} ({leftover_path}): {conflict_reason}")
            if leftover_name == "tap_tmp":
                tap_tmp = None
            else:
                official_tmp = None
            continue
        try:
            if label == "official" and os.environ.get("FLUX_TEST_FAIL_OFFICIAL_BACKUP_UNLINK") == "1":
                raise OSError("injected official backup unlink failure")
            os.unlink(leftover_path)
            if leftover_name == "tap_tmp":
                tap_tmp = None
            else:
                official_tmp = None
        except OSError as rm_err:
            sys.stderr.write(
                f"⚠️  Both Homebrew casks updated cleanly, but failed to remove displaced {label} backup "
                f"{leftover_path}: {rm_err}\n"
            )
            if leftover_name == "tap_tmp":
                tap_tmp = None
            else:
                official_tmp = None
    if displaced_conflicts:
        sys.stderr.write(
            "❌ Conflict detected on displaced Homebrew cask backup(s) before cleanup; "
            "preserved modified copy/copies untouched:\n  - "
            + "\n  - ".join(displaced_conflicts)
            + "\n"
        )
        raise SystemExit(1)
except BaseException:
    if not committed:
        # B19-03 (P1) & R62 PC-F13: Before ANY compensating reverse swap, confirm the live target
        # still matches our exact staged (dev, ino) and rendered bytes so a concurrent replacement
        # saved between swaps is NEVER overwritten! After a reverse swap, also verify displaced temp
        # bytes match the exact generated cask bytes we wrote BEFORE allowing `finally` to unlink;
        # retain and report any concurrent user edits!
        if official_replaced and official_tmp is not None:
            live_off_matches = False
            try:
                if not os.path.islink(official_path) and os.path.isfile(official_path):
                    live_off_st = os.lstat(official_path)
                    if (
                        (live_off_st.st_dev, live_off_st.st_ino) == staged_official_id
                        and official_path.read_bytes() == updated_official_bytes
                    ):
                        live_off_matches = True
            except OSError:
                live_off_matches = False
            if not live_off_matches:
                sys.stderr.write(
                    f"⚠️  Live {official_path} changed concurrently after exchange; leaving live file untouched "
                    f"and preserving displaced original at {official_tmp}\n"
                )
                official_tmp = None
            elif _swap_files(official_tmp, str(official_path)):
                official_replaced = False
                try:
                    _fsync_dir_path(official_path.parent)
                except OSError:
                    pass
                try:
                    if pathlib.Path(official_tmp).read_bytes() != updated_official_bytes:
                        sys.stderr.write(f"⚠️  Concurrent edit displaced from {official_path} during rollback; preserved untouched at {official_tmp}\n")
                        official_tmp = None
                except OSError as read_err:
                    sys.stderr.write(f"⚠️  Could not verify displaced {official_path} rollback temp ({read_err}); preserved untouched at {official_tmp}\n")
                    official_tmp = None
            else:
                sys.stderr.write(f"⚠️  Failed to restore displaced {official_path}; preserved at {official_tmp}\n")
                official_tmp = None
        if tap_replaced and tap_tmp is not None:
            live_tap_matches = False
            try:
                if not os.path.islink(tap_path) and os.path.isfile(tap_path):
                    live_tap_st = os.lstat(tap_path)
                    if (
                        (live_tap_st.st_dev, live_tap_st.st_ino) == staged_tap_id
                        and tap_path.read_bytes() == expected_tap_bytes
                    ):
                        live_tap_matches = True
            except OSError:
                live_tap_matches = False
            if not live_tap_matches:
                sys.stderr.write(
                    f"⚠️  Live {tap_path} changed concurrently after exchange; leaving live file untouched "
                    f"and preserving displaced original at {tap_tmp}\n"
                )
                tap_tmp = None
            elif _swap_files(tap_tmp, str(tap_path)):
                tap_replaced = False
                try:
                    _fsync_dir_path(tap_path.parent)
                except OSError:
                    pass
                try:
                    if pathlib.Path(tap_tmp).read_bytes() != expected_tap_bytes:
                        sys.stderr.write(f"⚠️  Concurrent edit displaced from {tap_path} during rollback; preserved untouched at {tap_tmp}\n")
                        tap_tmp = None
                except OSError as read_err:
                    sys.stderr.write(f"⚠️  Could not verify displaced {tap_path} rollback temp ({read_err}); preserved untouched at {tap_tmp}\n")
                    tap_tmp = None
            else:
                sys.stderr.write(f"⚠️  Failed to restore displaced {tap_path}; preserved at {tap_tmp}\n")
                tap_tmp = None
    raise
finally:
    for leftover in (tap_tmp, official_tmp):
        if leftover is not None:
            try:
                os.unlink(leftover)
            except OSError:
                pass
    for sig, handler in prev_handlers.items():
        signal.signal(sig, handler)

if deferred_sig:
    raise SystemExit(128 + deferred_sig[0])

# Verify BOTH cask files on disk match the exact rendered bytes & record exact SHA-256 digests (B7-03, P2-08).
actual_tap_bytes = tap_path.read_bytes()
actual_official_bytes = official_path.read_bytes()
if actual_tap_bytes != expected_tap_bytes:
    sys.exit(f"❌ Post-swap digest mismatch on {tap_path}")
if actual_official_bytes != updated_official_bytes:
    sys.exit(f"❌ Post-swap digest mismatch on {official_path}")
validate_rendered_cask(str(tap_path), actual_tap_bytes.decode("utf-8"), role="tap")
validate_rendered_cask(str(official_path), actual_official_bytes.decode("utf-8"), role="official")
pathlib.Path(digests_out_path).write_text(
    f"RENDERED_TAP_SHA256={hashlib.sha256(expected_tap_bytes).hexdigest()}\n"
    f"RENDERED_OFFICIAL_SHA256={hashlib.sha256(updated_official_bytes).hexdigest()}\n",
    encoding="utf-8",
)

if need_tap:
    print(f"✅ Tap cask updated: {tap_path}")
else:
    print(f"✅ Tap cask already matches template: {tap_path}")

if need_official:
    print(f"✅ Official cask updated: {official_path}")
else:
    print(f"✅ Official cask already up to date: {official_path}")
PY_CASK

# Load exact rendered SHA-256 digests so commit and remote verification bind to OUR rendered bytes (B7-03).
# shellcheck disable=SC1090
source "$DIGESTS_FILE"
rm -f "$DIGESTS_FILE"
DIGESTS_FILE=""

verify_worktree_matches_rendered() {
    local cur_tap cur_off
    cur_tap=$(shasum -a 256 "$TAP_DIR/$CASK_REL" | awk '{print $1}')
    cur_off=$(shasum -a 256 "$TAP_DIR/$OFFICIAL_REL" | awk '{print $1}')
    if [ "$cur_tap" != "$RENDERED_TAP_SHA256" ] || [ "$cur_off" != "$RENDERED_OFFICIAL_SHA256" ]; then
        echo "❌ Cask files changed on disk after rendering (expected tap=$RENDERED_TAP_SHA256 official=$RENDERED_OFFICIAL_SHA256, got tap=$cur_tap official=$cur_off); refusing commit/push." >&2
        exit 1
    fi
}

echo ""

cd "$TAP_DIR"
verify_worktree_matches_rendered

verify_outgoing_tap_commits_allowed() {
    local base_oid="$1"
    local tip_oid="$2"
    local allow_only_clean_base="${3:-0}"
    if [ "$tip_oid" = "$base_oid" ]; then
        return 0
    fi
    if [ "$allow_only_clean_base" -eq 1 ]; then
        echo "❌ Error: homebrew-tap local master ($tip_oid) has unpushed commit(s) ahead of origin/master ($base_oid); push or clean unrelated tap commits before rendering a fresh release update." >&2
        return 1
    fi
    if ! git merge-base --is-ancestor "$base_oid" "$tip_oid" 2>/dev/null; then
        echo "❌ Error: homebrew-tap local master ($tip_oid) diverges from origin/master ($base_oid)." >&2
        return 4
    fi
    python3 - "$base_oid" "$tip_oid" "$CASK_REL" "$OFFICIAL_REL" <<'PY_TAP_OUTGOING'
import subprocess, sys
base_oid, tip_oid, cask_rel, official_rel = sys.argv[1:5]
allowed = {cask_rel.encode('utf-8'), official_rel.encode('utf-8')}
merges = [c for c in subprocess.check_output(['git', 'rev-list', '--merges', f'{base_oid}..{tip_oid}'], text=True).splitlines() if c]
if merges:
    sys.exit(f"❌ Refusing tap push: unpushed merge commit(s) found between origin/master and HEAD ({', '.join(merges[:3])}).")
commits = [c for c in subprocess.check_output(['git', 'rev-list', f'{base_oid}..{tip_oid}'], text=True).splitlines() if c]
for c in commits:
    raw = subprocess.check_output(['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', '-z', c])
    changed = {p for p in raw.split(b'\0') if p}
    extra = sorted(changed - allowed)
    if extra:
        rendered = ', '.join(repr(p.decode('utf-8', 'surrogateescape')) for p in extra)
        sys.exit(f"❌ Refusing tap push: unpushed local commit {c[:12]} touches unrelated path(s) ({rendered}).")
PY_TAP_OUTGOING
}

TARGET_FILES=("$CASK_REL" "$OFFICIAL_REL")
CHANGED_FILES=()
for f in "${TARGET_FILES[@]}"; do
    if ! git diff --quiet -- "$f" || ! git diff --cached --quiet -- "$f"; then
        CHANGED_FILES+=("$f")
    fi
done

print_manual_commands() {
    printf '   # Guarded commit/push continuation (anchored to producing checkout; verifies base commit, digests, remote readback, and finalizes publication checkpoint):\n'
    printf '   %s\n' "$(format_resume_manual_command)"
}

if [ "${#CHANGED_FILES[@]}" -gt 0 ]; then
    # Fresh cask update MUST start from the exact remote origin/master base so unrelated unpushed
    # local commits are never pushed along with the cask bump (B10-13).
    if [ "$TAP_HAS_ORIGIN" -eq 1 ] && [ "$TAP_PRE_UPDATE_HEAD" != "$TAP_REMOTE_BASE_OID" ]; then
        echo "❌ Error: homebrew-tap has unpushed local commit(s) ($TAP_PRE_UPDATE_HEAD != origin/master $TAP_REMOTE_BASE_OID); refusing to mix unrelated local work into cask update." >&2
        exit 1
    fi

    COMMIT_MSG="chore(cask): update flux-markdown to v$VERSION"
    COMMIT_CMD=(git commit --only -m "$COMMIT_MSG" -- "${CHANGED_FILES[@]}")

    persist_pending_manual_handoff() {
        local base_oid="$TAP_PRE_UPDATE_HEAD"
        if [ "$TAP_HAS_ORIGIN" -eq 1 ] && [ -n "${TAP_REMOTE_BASE_OID:-}" ]; then
            base_oid="$TAP_REMOTE_BASE_OID"
        fi
        # R43 F-11: Use strict single-blob `git ls-tree -z` lookup (never `|| true` fallback
        # inventing 100644 over 100755 on a transient Git error) before persisting handoff metadata.
        local base_tap_mode base_off_mode
        base_tap_mode=$(python3 - "$TAP_DIR" "$base_oid" "$CASK_REL" <<'PY_STRICT_MODE'
import re, subprocess, sys
tap_dir, commit_oid, rel_path = sys.argv[1:4]
entry_re = re.compile(r"^(100644|100755) blob ([0-9a-f]{40})\t(.+)$")
r = subprocess.run(["git", "-C", tap_dir, "ls-tree", "-z", commit_oid, "--", rel_path], capture_output=True, text=True)
if r.returncode != 0:
    sys.stderr.write(f"❌ Failed to read Git tree entry for {rel_path} at {commit_oid[:12]} (exit {r.returncode}): {r.stderr.strip()}\n")
    sys.exit(4)
records = [rec for rec in r.stdout.split("\0") if rec]
if len(records) != 1:
    sys.stderr.write(f"❌ Expected exactly 1 blob entry for {rel_path} at {commit_oid[:12]}, found {len(records)}; refusing to persist handoff.\n")
    sys.exit(4)
m = entry_re.match(records[0])
if not m or m.group(3) != rel_path:
    sys.stderr.write(f"❌ Unexpected tree entry for {rel_path} at {commit_oid[:12]}: {records[0]!r}; refusing to persist handoff.\n")
    sys.exit(4)
print(m.group(1))
PY_STRICT_MODE
        ) || return $?
        base_off_mode=$(python3 - "$TAP_DIR" "$base_oid" "$OFFICIAL_REL" <<'PY_STRICT_MODE'
import re, subprocess, sys
tap_dir, commit_oid, rel_path = sys.argv[1:4]
entry_re = re.compile(r"^(100644|100755) blob ([0-9a-f]{40})\t(.+)$")
r = subprocess.run(["git", "-C", tap_dir, "ls-tree", "-z", commit_oid, "--", rel_path], capture_output=True, text=True)
if r.returncode != 0:
    sys.stderr.write(f"❌ Failed to read Git tree entry for {rel_path} at {commit_oid[:12]} (exit {r.returncode}): {r.stderr.strip()}\n")
    sys.exit(4)
records = [rec for rec in r.stdout.split("\0") if rec]
if len(records) != 1:
    sys.stderr.write(f"❌ Expected exactly 1 blob entry for {rel_path} at {commit_oid[:12]}, found {len(records)}; refusing to persist handoff.\n")
    sys.exit(4)
m = entry_re.match(records[0])
if not m or m.group(3) != rel_path:
    sys.stderr.write(f"❌ Unexpected tree entry for {rel_path} at {commit_oid[:12]}: {records[0]!r}; refusing to persist handoff.\n")
    sys.exit(4)
print(m.group(1))
PY_STRICT_MODE
        ) || return $?
        python3 - "$PENDING_MANUAL_FILE" "$VERSION" "$base_oid" "$TAP_HAS_ORIGIN" "$RENDERED_TAP_SHA256" "$RENDERED_OFFICIAL_SHA256" "$SHA256" "$COMMIT_MSG" "$EXPECTED_TAP_REPO_LOWER" "$MANIFEST_RECORD_SHA256" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" "$base_tap_mode" "$base_off_mode" "$EXISTING_PENDING_MATCH" "$PENDING_MANUAL_DEV_INO" "$PENDING_MANUAL_SHA256" "${CHANGED_FILES[@]}" <<'PY_SAVE_PENDING'
import ctypes, hashlib, json, os, sys, tempfile
from pathlib import Path
out_p = Path(sys.argv[1])
existing_match = (sys.argv[14] == "1")
exp_existing_id, exp_existing_sha = sys.argv[15], sys.argv[16]
payload = {
    "schema_version": 2,
    "version": sys.argv[2],
    "expected_branch_ref": "refs/heads/master",
    "expected_base_oid": sys.argv[3],
    "tap_has_origin": (sys.argv[4] == "1"),
    "rendered_tap_sha256": sys.argv[5],
    "rendered_official_sha256": sys.argv[6],
    "dmg_sha256": sys.argv[7],
    "commit_msg": sys.argv[8],
    "tap_repo": sys.argv[9],
    "manifest_sha256": sys.argv[10],
    "local_test_origin": (sys.argv[11] == "1"),
    "expected_tap_mode": sys.argv[12],
    "expected_official_mode": sys.argv[13],
    "changed_files": list(sys.argv[17:]),
}
payload_bytes = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
# B31-17: If a validated matching handoff already exists, verify it still matches our exact rendered
# payload without replacing another run's record; when creating a new record, create EXCLUSIVELY!
if os.path.lexists(out_p):
    if not existing_match or out_p.is_symlink() or not out_p.is_file():
        sys.exit(f"❌ Refusing to overwrite existing pending manual handoff {out_p}.")
    cur_st = os.lstat(out_p)
    cur_bytes = out_p.read_bytes()
    if f"{cur_st.st_dev}:{cur_st.st_ino}" != exp_existing_id or hashlib.sha256(cur_bytes).hexdigest() != exp_existing_sha:
        sys.exit(f"❌ Existing pending manual handoff {out_p} changed concurrently; refusing to overwrite.")
    cur_obj = json.loads(cur_bytes.decode("utf-8"))
    if (
        cur_obj.get("rendered_tap_sha256") != payload["rendered_tap_sha256"]
        or cur_obj.get("rendered_official_sha256") != payload["rendered_official_sha256"]
        or cur_obj.get("dmg_sha256") != payload["dmg_sha256"]
        or cur_obj.get("expected_base_oid") != payload["expected_base_oid"]
    ):
        sys.exit(f"❌ Existing pending manual handoff {out_p} disagrees with current rendered casks/base; refusing to overwrite.")
    raise SystemExit(0)

_libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
_libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
_libc.renameatx_np.restype = ctypes.c_int
fd, tmp = tempfile.mkstemp(prefix=".flux-cask-pending-", suffix=".tmp", dir=str(out_p.parent))
try:
    with os.fdopen(fd, "wb") as fh:
        fh.write(payload_bytes)
        fh.flush()
        os.fsync(fh.fileno())
    if _libc.renameatx_np(-2, os.fsencode(tmp), -2, os.fsencode(str(out_p)), 0x00000004) != 0:
        raise FileExistsError(f"Concurrent pending manual handoff appeared at {out_p}")
    _dfd_pend = os.open(str(out_p.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(_dfd_pend)
    finally:
        os.close(_dfd_pend)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY_SAVE_PENDING
    }

    echo "📝 Changes detected in: ${CHANGED_FILES[*]}"
    git --no-pager diff -- "${CHANGED_FILES[@]}"
    git --no-pager diff --cached -- "${CHANGED_FILES[@]}"
    echo ""

    SHOULD_COMMIT_AND_PUSH=0
    if [ "$AUTO_YES" -eq 1 ]; then
        echo "✅ Auto-confirmed (--yes): committing and pushing verified cask changes..."
        SHOULD_COMMIT_AND_PUSH=1
    elif [ "$NON_INTERACTIVE" -eq 1 ] || [ "${FLUX_NONINTERACTIVE:-0}" = "1" ] || [ -n "${CI:-}" ] || [ ! -t 0 ]; then
        persist_pending_manual_handoff
        echo "⚠️  Non-interactive mode: skipping commit/push. Complete guarded commit and push with:"
        print_manual_commands
        exit 2
    else
        REPLY="n"
        READ_OK=1
        if [ "$PROMPT_TIMEOUT_SECONDS" -gt 0 ]; then
            if ! read -t "$PROMPT_TIMEOUT_SECONDS" -p "👉 Commit and push changes? (y/n) " -n 1 -r; then
                READ_OK=0
                REPLY="n"
            fi
        else
            if ! read -p "👉 Commit and push changes? (y/n) " -n 1 -r; then
                READ_OK=0
                REPLY="n"
            fi
        fi
        echo ""
        if [ "$READ_OK" -eq 0 ]; then
            persist_pending_manual_handoff
            echo "⏱️  Confirmation prompt timed out or reached EOF (timeout=${PROMPT_TIMEOUT_SECONDS}s). Saved pending manual handoff; complete guarded commit and push with:"
            print_manual_commands
            exit 2
        fi
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            SHOULD_COMMIT_AND_PUSH=1
        fi
    fi

    if [ "$SHOULD_COMMIT_AND_PUSH" -eq 1 ]; then
            verify_worktree_matches_rendered
            # B23-23, B25-18, B26-18 & B29-04: Commit verified rendered cask bytes via an isolated
            # Git index and synchronize the real index atomically under Git's `index.lock` (matching
            # --resume-manual) so a concurrent staged edit between preflight and commit is NEVER overwritten!
            INT_COMMIT_EXPORTS=$(python3 - "$TAP_DIR" "$COMMIT_MSG" "$CASK_REL" "$RENDERED_TAP_SHA256" "$OFFICIAL_REL" "$RENDERED_OFFICIAL_SHA256" "$SCRIPT_DIR" "$TAP_PRE_UPDATE_HEAD" <<'PY_COMMIT_INT'
import hashlib, json, os, shlex, stat, subprocess, sys, tempfile, time
from pathlib import Path

tap_dir, commit_msg, c_rel, c_sha, o_rel, o_sha, script_dir_s, expected_base_oid = sys.argv[1:9]
_gis_ns = {}
if os.environ.get("FLUX_GIT_INDEX_SYNC_PY"):
    exec(os.environ["FLUX_GIT_INDEX_SYNC_PY"], _gis_ns)
else:
    sys.path.insert(0, str(Path(script_dir_s).resolve()))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)
resolve_git_dir = _gis_ns["resolve_git_dir"]
parse_git_index_lock_timeout = _gis_ns["parse_git_index_lock_timeout"]
verify_head_branch_target = _gis_ns["verify_head_branch_target"]
advance_branch_ref_checked = _gis_ns["advance_branch_ref_checked"]
sync_git_index_entries_atomically = _gis_ns["sync_git_index_entries_atomically"]
verify_live_index_reconciled = _gis_ns["verify_live_index_reconciled"]
lock_to = parse_git_index_lock_timeout()
expected_branch_ref = "refs/heads/master"

def git_out(*args: str, env=None) -> str:
    return subprocess.check_output(["git", "-C", tap_dir, *args], text=True, env=env)

br_ok, br_reason = verify_head_branch_target(tap_dir, expected_branch_ref, expected_oid=expected_base_oid)
if not br_ok:
    sys.exit(f"❌ Refusing interactive Homebrew tap commit after branch/HEAD change ({br_reason}); leaving refs and index untouched.")

git_dir = resolve_git_dir(tap_dir)
sync_marker = git_dir / "flux-hb-index-sync.json"

def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)

def _atomic_write_json(path: Path, payload: dict) -> None:
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, indent=2, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _fsync_dir(path.parent)

targets = (("TAP", c_rel, c_sha), ("OFF", o_rel, o_sha))
def verify_targets():
    captured = {}
    modes = {}
    for key, rel, rendered_sha in targets:
        tree_lines = [l for l in git_out("ls-tree", "HEAD", "--", rel).splitlines() if l.strip()]
        if len(tree_lines) != 1:
            sys.exit(f"❌ Refusing commit: unexpected HEAD tree entry for {rel}: {tree_lines!r}")
        head_mode = tree_lines[0].split("\t", 1)[0].split()[0]
        full_p = Path(tap_dir) / rel
        wt_st = os.lstat(full_p)
        if stat.S_ISLNK(wt_st.st_mode) or not stat.S_ISREG(wt_st.st_mode):
            sys.exit(f"❌ Refusing commit: working-tree path {rel} is not a regular file.")
        wt_mode = "100755" if (wt_st.st_mode & 0o111) else "100644"
        if wt_mode != head_mode:
            sys.exit(
                f"❌ Refusing commit: working-tree file mode for {rel} ({wt_mode}) differs from "
                f"HEAD mode ({head_mode}); refusing commit/push."
            )
        wt_bytes = full_p.read_bytes()
        wt_sha = hashlib.sha256(wt_bytes).hexdigest()
        if wt_sha != rendered_sha:
            sys.exit(
                f"❌ Refusing commit: working-tree bytes for {rel} changed ({wt_sha[:12]} != {rendered_sha[:12]})."
            )
        stage_lines = [l for l in git_out("ls-files", "--stage", "--", rel).splitlines() if l.strip()]
        if len(stage_lines) != 1:
            sys.exit(f"❌ Refusing commit: unmerged or unexpected git index state for {rel}: {stage_lines!r}")
        idx_meta = stage_lines[0].split("\t", 1)[0].split()
        if len(idx_meta) < 3 or idx_meta[2] != "0":
            sys.exit(f"❌ Refusing commit: non-stage-0 git index entry for {rel}: {stage_lines[0]!r}")
        idx_mode, idx_oid = idx_meta[0], idx_meta[1]
        if idx_mode != head_mode:
            sys.exit(
                f"❌ Refusing commit: staged index mode for {rel} ({idx_mode}) differs from "
                f"HEAD mode ({head_mode}); preserving index-only mode edit untouched."
            )
        head_bytes = subprocess.check_output(["git", "-C", tap_dir, "show", f"HEAD:{rel}"])
        idx_bytes = subprocess.check_output(["git", "-C", tap_dir, "show", f":0:{rel}"])
        head_sha = hashlib.sha256(head_bytes).hexdigest()
        idx_sha = hashlib.sha256(idx_bytes).hexdigest()
        if idx_sha != head_sha and idx_sha != rendered_sha:
            sys.exit(
                f"❌ Refusing commit: staged index blob for {rel} ({idx_sha[:12]}) differs from "
                f"both HEAD ({head_sha[:12]}) and rendered bytes ({rendered_sha[:12]}); preserving staged edit untouched."
            )
        needs_commit = (wt_sha != head_sha) or (idx_sha != head_sha)
        captured[rel] = (wt_bytes, head_mode, idx_mode, idx_oid, needs_commit)
        modes[key] = head_mode
    return captured, modes

cur_head = git_out("rev-parse", "--verify", "HEAD").strip()
cap, modes = verify_targets()
to_commit = [rel for rel, info in cap.items() if info[4]]
new_commit = cur_head
if to_commit:
    tfd, tmp_idx = tempfile.mkstemp(prefix="flux-hb-int-idx-", dir=str(git_dir))
    os.close(tfd)
    sync_entries = {}
    try:
        os.unlink(tmp_idx)
        iso_env = os.environ.copy()
        iso_env["GIT_INDEX_FILE"] = tmp_idx
        subprocess.run(["git", "-C", tap_dir, "read-tree", cur_head], env=iso_env, check=True)
        for rel in to_commit:
            wt_bytes, head_mode, orig_m, orig_o, _ = cap[rel]
            b_oid = subprocess.check_output(["git", "-C", tap_dir, "hash-object", "-w", "--stdin"], input=wt_bytes).decode("utf-8").strip()
            sync_entries[rel] = {
                "orig_idx_mode": orig_m,
                "orig_idx_oid": orig_o,
                "new_mode": head_mode,
                "new_oid": b_oid,
            }
            subprocess.run(["git", "-C", tap_dir, "update-index", "--cacheinfo", f"{head_mode},{b_oid},{rel}"], env=iso_env, check=True)
        tree_oid = subprocess.check_output(["git", "-C", tap_dir, "write-tree"], env=iso_env, text=True).strip()
        new_commit = subprocess.check_output(
            ["git", "-C", tap_dir, "commit-tree", tree_oid, "-p", cur_head, "-m", commit_msg],
            env=iso_env, text=True,
        ).strip()
        br_ok2, br_reason2 = verify_head_branch_target(tap_dir, expected_branch_ref, expected_oid=cur_head)
        if not br_ok2:
            sys.exit(f"❌ Refusing interactive Homebrew tap commit after branch/HEAD change ({br_reason2}); leaving refs and index untouched.")
        recheck, _ = verify_targets()
        for rel in to_commit:
            if recheck[rel][2:4] != cap[rel][2:4]:
                sys.exit(f"❌ Concurrent staged index edit detected on {rel} right before commit; leaving HEAD and index untouched.")
        _atomic_write_json(sync_marker, {
            "branch_ref": expected_branch_ref,
            "old_head": cur_head,
            "new_commit": new_commit,
            "entries": sync_entries,
        })
        advance_branch_ref_checked(tap_dir, expected_branch_ref, new_commit, cur_head, commit_msg)
    finally:
        try:
            os.unlink(tmp_idx)
        except OSError:
            pass
    if os.environ.get("FLUX_TEST_HB_BEFORE_INDEX_SYNC_READY_FILE"):
        Path(os.environ["FLUX_TEST_HB_BEFORE_INDEX_SYNC_READY_FILE"]).write_text("ready\n", encoding="utf-8")
    if os.environ.get("FLUX_TEST_HB_BEFORE_INDEX_SYNC_RELEASE_FILE"):
        _dl_is = time.monotonic() + 10.0
        while time.monotonic() < _dl_is and not Path(os.environ["FLUX_TEST_HB_BEFORE_INDEX_SYNC_RELEASE_FILE"]).exists():
            time.sleep(0.02)
    sync_ok, _ = sync_git_index_entries_atomically(
        tap_dir,
        sync_entries,
        lock_timeout=lock_to,
        marker_hint=sync_marker,
        expected_branch_ref=expected_branch_ref,
        expected_head_oid=new_commit,
    )
    if not sync_ok:
        sys.exit(
            f"❌ Committed Homebrew tap update at {new_commit[:12]}, but timed out waiting for Git index lock; "
            f"retaining {sync_marker}."
        )
    reconciled, stale = verify_live_index_reconciled(tap_dir, sync_entries)
    if not reconciled:
        sys.exit(
            f"❌ Live Homebrew tap Git index still holds stale pre-commit entry for {stale!r}; "
            f"retaining {sync_marker}."
        )
    sync_marker.unlink(missing_ok=True)
print(f"EXPECTED_TAP_TREE_MODE={shlex.quote(modes['TAP'])}")
print(f"EXPECTED_OFF_TREE_MODE={shlex.quote(modes['OFF'])}")
print(f"COMMITTED_TAP_OID={shlex.quote(new_commit)}")
PY_COMMIT_INT
            )
            eval "$INT_COMMIT_EXPORTS"
            # B11-17 & B25-18: Verify exact committed Git blobs AND modes against rendered digests BEFORE pushing!
            COMMITTED_TAP_SHA=$(git show "${COMMITTED_TAP_OID}:$CASK_REL" | shasum -a 256 | awk '{print $1}')
            COMMITTED_OFF_SHA=$(git show "${COMMITTED_TAP_OID}:$OFFICIAL_REL" | shasum -a 256 | awk '{print $1}')
            COMMITTED_TAP_MODE=$(git ls-tree "${COMMITTED_TAP_OID}" -- "$CASK_REL" | awk '{print $1}')
            COMMITTED_OFF_MODE=$(git ls-tree "${COMMITTED_TAP_OID}" -- "$OFFICIAL_REL" | awk '{print $1}')
            if [ "$COMMITTED_TAP_SHA" != "$RENDERED_TAP_SHA256" ] || [ "$COMMITTED_OFF_SHA" != "$RENDERED_OFFICIAL_SHA256" ] \
                || [ "$COMMITTED_TAP_MODE" != "$EXPECTED_TAP_TREE_MODE" ] || [ "$COMMITTED_OFF_MODE" != "$EXPECTED_OFF_TREE_MODE" ]; then
                echo "❌ Committed tap blobs/modes at ${COMMITTED_TAP_OID} differ from rendered digests/modes (modes: tap=$COMMITTED_TAP_MODE expected=$EXPECTED_TAP_TREE_MODE, off=$COMMITTED_OFF_MODE expected=$EXPECTED_OFF_TREE_MODE); refusing push." >&2
                exit 1
            fi
            if [ "$TAP_HAS_ORIGIN" -eq 1 ]; then
                verify_outgoing_tap_commits_allowed "$TAP_REMOTE_BASE_OID" "$COMMITTED_TAP_OID" 0
            fi
            if [ "$TAP_HAS_ORIGIN" -ne 1 ]; then
                echo "⚠️  Committed locally at ${COMMITTED_TAP_OID}, but no 'origin' remote is configured; cannot push or verify origin/master." >&2
                exit 3
            fi
            # B30-02: Refuse push if HEAD switched away from refs/heads/master or refs/heads/master moved!
            INT_PUSH_SYMREF=$(git symbolic-ref -q HEAD || true)
            INT_PUSH_MASTER_OID=$(git rev-parse --verify refs/heads/master 2>/dev/null || true)
            if [ "$INT_PUSH_SYMREF" != "refs/heads/master" ] || [ "$INT_PUSH_MASTER_OID" != "$COMMITTED_TAP_OID" ]; then
                echo "❌ Refusing interactive tap push: HEAD ($INT_PUSH_SYMREF) or refs/heads/master ($INT_PUSH_MASTER_OID) diverged from committed OID ($COMMITTED_TAP_OID)." >&2
                exit 1
            fi
            git push --no-follow-tags origin "${COMMITTED_TAP_OID}:refs/heads/master"
            # B31-17: Do NOT remove $PENDING_MANUAL_FILE before remote readback succeeds!
            # Verified retirement runs below only after remote blobs, modes, and advertised OID pass.
            echo "✅ Changes committed and pushed to homebrew-tap"
        else
            persist_pending_manual_handoff
            echo "⚠️  Changes not committed. Complete guarded commit and push with:"
            print_manual_commands
            exit 2
        fi
fi

# B31-29 & R43 F-11: Pin exact expected Git tree modes strictly from the verified local pre-update
# baseline (`TAP_PRE_UPDATE_HEAD`) via validated single-blob `git ls-tree -z` lookup (never `|| true`
# inventing 100644) and compare BOTH remote blob digests AND `ls-tree` modes in ALL completion paths!
MODE_BASE_OID="${TAP_PRE_UPDATE_HEAD:-$(git rev-parse --verify HEAD)}"
if [ -z "${EXPECTED_TAP_TREE_MODE:-}" ]; then
    EXPECTED_TAP_TREE_MODE=$(python3 - "$TAP_DIR" "$MODE_BASE_OID" "$CASK_REL" <<'PY_STRICT_MODE'
import re, subprocess, sys
tap_dir, commit_oid, rel_path = sys.argv[1:4]
entry_re = re.compile(r"^(100644|100755) blob ([0-9a-f]{40})\t(.+)$")
r = subprocess.run(["git", "-C", tap_dir, "ls-tree", "-z", commit_oid, "--", rel_path], capture_output=True, text=True)
if r.returncode != 0:
    sys.stderr.write(f"❌ Failed to read Git tree entry for {rel_path} at {commit_oid[:12]} (exit {r.returncode}): {r.stderr.strip()}\n")
    sys.exit(4)
records = [rec for rec in r.stdout.split("\0") if rec]
if len(records) != 1:
    sys.stderr.write(f"❌ Expected exactly 1 blob entry for {rel_path} at {commit_oid[:12]}, found {len(records)}.\n")
    sys.exit(4)
m = entry_re.match(records[0])
if not m or m.group(3) != rel_path:
    sys.stderr.write(f"❌ Unexpected tree entry for {rel_path} at {commit_oid[:12]}: {records[0]!r}.\n")
    sys.exit(4)
print(m.group(1))
PY_STRICT_MODE
    ) || exit $?
fi
if [ -z "${EXPECTED_OFF_TREE_MODE:-}" ]; then
    EXPECTED_OFF_TREE_MODE=$(python3 - "$TAP_DIR" "$MODE_BASE_OID" "$OFFICIAL_REL" <<'PY_STRICT_MODE'
import re, subprocess, sys
tap_dir, commit_oid, rel_path = sys.argv[1:4]
entry_re = re.compile(r"^(100644|100755) blob ([0-9a-f]{40})\t(.+)$")
r = subprocess.run(["git", "-C", tap_dir, "ls-tree", "-z", commit_oid, "--", rel_path], capture_output=True, text=True)
if r.returncode != 0:
    sys.stderr.write(f"❌ Failed to read Git tree entry for {rel_path} at {commit_oid[:12]} (exit {r.returncode}): {r.stderr.strip()}\n")
    sys.exit(4)
records = [rec for rec in r.stdout.split("\0") if rec]
if len(records) != 1:
    sys.stderr.write(f"❌ Expected exactly 1 blob entry for {rel_path} at {commit_oid[:12]}, found {len(records)}.\n")
    sys.exit(4)
m = entry_re.match(records[0])
if not m or m.group(3) != rel_path:
    sys.stderr.write(f"❌ Unexpected tree entry for {rel_path} at {commit_oid[:12]}: {records[0]!r}.\n")
    sys.exit(4)
print(m.group(1))
PY_STRICT_MODE
    ) || exit $?
fi

if [ "$TAP_HAS_ORIGIN" -ne 1 ]; then
    echo "⚠️  Both cask files match local homebrew-tap for v$VERSION, but no 'origin' remote is configured; cannot verify published tap remote." >&2
    exit 3
fi

# Verify BOTH remote origin/master blobs AND modes from the SAME captured REMOTE_MASTER_NOW OID (never
# mutable FETCH_HEAD) and reconfirm origin's advertised master OID before reporting success (B7-03, B12-19, B31-29).
git fetch origin master
REMOTE_MASTER_NOW=$(git rev-parse --verify FETCH_HEAD)
REMOTE_TAP_SHA=$(git show "${REMOTE_MASTER_NOW}:$CASK_REL" | shasum -a 256 | awk '{print $1}')
REMOTE_OFF_SHA=$(git show "${REMOTE_MASTER_NOW}:$OFFICIAL_REL" | shasum -a 256 | awk '{print $1}')
REMOTE_TAP_MODE=$(git ls-tree "${REMOTE_MASTER_NOW}" -- "$CASK_REL" | awk '{print $1}')
REMOTE_OFF_MODE=$(git ls-tree "${REMOTE_MASTER_NOW}" -- "$OFFICIAL_REL" | awk '{print $1}')
if [ "$REMOTE_TAP_SHA" != "$RENDERED_TAP_SHA256" ] || [ "$REMOTE_OFF_SHA" != "$RENDERED_OFFICIAL_SHA256" ] \
    || [ "$REMOTE_TAP_MODE" != "$EXPECTED_TAP_TREE_MODE" ] || [ "$REMOTE_OFF_MODE" != "$EXPECTED_OFF_TREE_MODE" ]; then
    LOCAL_HEAD_OID=$(git rev-parse --verify HEAD)
    LOCAL_HEAD_TAP_SHA=$(git show "${LOCAL_HEAD_OID}:$CASK_REL" 2>/dev/null | shasum -a 256 | awk '{print $1}' || true)
    LOCAL_HEAD_OFF_SHA=$(git show "${LOCAL_HEAD_OID}:$OFFICIAL_REL" 2>/dev/null | shasum -a 256 | awk '{print $1}' || true)
    LOCAL_HEAD_TAP_MODE=$(git ls-tree "${LOCAL_HEAD_OID}" -- "$CASK_REL" 2>/dev/null | awk '{print $1}' || true)
    LOCAL_HEAD_OFF_MODE=$(git ls-tree "${LOCAL_HEAD_OID}" -- "$OFFICIAL_REL" 2>/dev/null | awk '{print $1}' || true)
    if [ "$LOCAL_HEAD_TAP_SHA" = "$RENDERED_TAP_SHA256" ] && [ "$LOCAL_HEAD_OFF_SHA" = "$RENDERED_OFFICIAL_SHA256" ] \
        && [ "$LOCAL_HEAD_TAP_MODE" = "$EXPECTED_TAP_TREE_MODE" ] && [ "$LOCAL_HEAD_OFF_MODE" = "$EXPECTED_OFF_TREE_MODE" ]; then
        if git merge-base --is-ancestor "$REMOTE_MASTER_NOW" "$LOCAL_HEAD_OID" 2>/dev/null; then
            verify_outgoing_tap_commits_allowed "$REMOTE_MASTER_NOW" "$LOCAL_HEAD_OID" 0 || exit $?
            QUOTED_TAP_DIR=$(printf '%q' "$(pwd)")
            echo "⚠️  Local homebrew-tap commit ${LOCAL_HEAD_OID} matches v$VERSION but has not been pushed to origin/master yet. Run: cd ${QUOTED_TAP_DIR} && git push --no-follow-tags origin ${LOCAL_HEAD_OID}:refs/heads/master" >&2
            exit 3
        fi
    fi
    echo "❌ Remote published tap cask blobs/modes on origin/master (${REMOTE_MASTER_NOW}) diverge from rendered v$VERSION digests/modes (remote tap=$REMOTE_TAP_SHA/$REMOTE_TAP_MODE official=$REMOTE_OFF_SHA/$REMOTE_OFF_MODE, expected tap=$RENDERED_TAP_SHA256/$EXPECTED_TAP_TREE_MODE official=$RENDERED_OFFICIAL_SHA256/$EXPECTED_OFF_TREE_MODE). Inspect 'git diff ${REMOTE_MASTER_NOW} -- $CASK_REL $OFFICIAL_REL' before pushing." >&2
    exit 4
fi
ADVERTISED_MASTER_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
if [ -z "$ADVERTISED_MASTER_OID" ] || [ "$ADVERTISED_MASTER_OID" != "$REMOTE_MASTER_NOW" ]; then
    echo "❌ Remote origin/master advertised OID (${ADVERTISED_MASTER_OID:-<empty>}) moved away from verified commit (${REMOTE_MASTER_NOW}); refusing completion." >&2
    exit 4
fi
NORMAL_CANONICAL_TAP_VERIFIED=0
if [ "${TAP_HAS_ORIGIN:-0}" -eq 1 ] && [ "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}" != "1" ] && [ "$EXPECTED_TAP_REPO_LOWER" = "$CANONICAL_TAP_REPO" ]; then
    verify_origin_matches_target_repo "$CANONICAL_TAP_REPO" "$TAP_DIR"
    NORMAL_CANONICAL_TAP_VERIFIED=1
fi
if [ "$EXISTING_PENDING_MATCH" -eq 1 ]; then
    # B35-06: Compute canonical-origin status in the normal path too, and NEVER discard a formal or
    # manifest-bound pending manual handoff from the ordinary updater unless BOTH a matching verified
    # receipt AND (when canonical) a completed publication checkpoint have already been read back on
    # disk! Otherwise preserve the handoff and instruct guarded --resume-manual.
    if [ "$NORMAL_CANONICAL_TAP_VERIFIED" -eq 1 ] || [ -n "${MANIFEST_RECORD_SHA256:-}" ]; then
        CAN_RETIRE_PENDING=0
        if python3 - "$ARTIFACTS_DIR" "$VERSION" "$MANIFEST_RECORD_SHA256" "$REMOTE_MASTER_NOW" "$RENDERED_TAP_SHA256" "$RENDERED_OFFICIAL_SHA256" "$EXPECTED_TAP_REPO_LOWER" "$NORMAL_CANONICAL_TAP_VERIFIED" <<'PY_CHK_PENDING_RETIRE'
import json, sys
from pathlib import Path

def _no_dup_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

art_dir, ver, mf_sha, rem_oid, tap_sha, off_sha, tap_repo, canon_raw = sys.argv[1:9]
art = Path(art_dir)
canon = (canon_raw == "1")
rec_p = art / (f"homebrew-verified-v{ver}.json" if canon else f"homebrew-verified-test-v{ver}.json")
if rec_p.is_symlink() or not rec_p.is_file():
    raise SystemExit(1)
try:
    rec = json.loads(rec_p.read_text(encoding="utf-8"), object_pairs_hook=_no_dup_pairs)
except Exception:
    raise SystemExit(1)
if not isinstance(rec, dict) or rec.get("version") != ver:
    raise SystemExit(1)
if rec.get("remote_master_oid") != rem_oid or rec.get("rendered_tap_sha256") != tap_sha or rec.get("rendered_official_sha256") != off_sha:
    raise SystemExit(1)
if str(rec.get("tap_repo") or "").strip().lower() != tap_repo:
    raise SystemExit(1)
if mf_sha and rec.get("manifest_sha256") != mf_sha:
    raise SystemExit(1)
if canon:
    cp_p = art / f"publication-checkpoint-v{ver}.json"
    if mf_sha or cp_p.exists() or cp_p.is_symlink():
        if cp_p.is_symlink() or not cp_p.is_file():
            raise SystemExit(1)
        try:
            cp = json.loads(cp_p.read_text(encoding="utf-8"), object_pairs_hook=_no_dup_pairs)
        except Exception:
            raise SystemExit(1)
        if not isinstance(cp, dict) or cp.get("version") != ver or cp.get("homebrew") != "complete":
            raise SystemExit(1)
        if mf_sha and cp.get("manifest_sha256") != mf_sha:
            raise SystemExit(1)
raise SystemExit(0)
PY_CHK_PENDING_RETIRE
        then
            CAN_RETIRE_PENDING=1
        fi
        if [ "$CAN_RETIRE_PENDING" -eq 1 ]; then
            remove_pending_manual_if_unchanged
        else
            echo "⚠️  Remote tap already matches v$VERSION, but bound pending manual handoff $PENDING_MANUAL_FILE still requires verified receipt & checkpoint finalization." >&2
            echo "   Preserving $PENDING_MANUAL_FILE untouched. Complete guarded finalization with:" >&2
            print_manual_commands >&2
            exit 6
        fi
    else
        write_homebrew_verified_receipt "$REMOTE_MASTER_NOW" "$SHA256" "$MANIFEST_RECORD_SHA256" "$NORMAL_CANONICAL_TAP_VERIFIED" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}"
        remove_pending_manual_if_unchanged
    fi
else
    # R62 RC-F10/PC-F04: Always emit the verified Homebrew receipt on normal/interactive remote
    # readback completion so independent verifiers and publish-release.sh have bound evidence.
    write_homebrew_verified_receipt "$REMOTE_MASTER_NOW" "$SHA256" "$MANIFEST_RECORD_SHA256" "$NORMAL_CANONICAL_TAP_VERIFIED" "${FLUX_ALLOW_LOCAL_TAP_ORIGIN:-0}"
fi
echo "✅ Both cask files match the published tap."

echo ""
echo "Cask changes completed. Verify the tap remote before announcing availability. Update command:"
echo "   brew update && brew upgrade --cask flux-markdown"
echo ""
echo "📋 To submit to official homebrew-cask:"
echo "   ./scripts/submit-to-homebrew.sh"
