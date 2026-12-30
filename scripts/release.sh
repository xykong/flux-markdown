#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

VERSION_FILE=".version"
CHANGELOG_FILE="CHANGELOG.md"
APPCAST_FILE="appcast.xml"
DMG_PATH="build/artifacts/FluxMarkdown.dmg"
ISOLATED_BUILD_DIR=""

cleanup() {
    if [ -n "$ISOLATED_BUILD_DIR" ] && [ -d "$ISOLATED_BUILD_DIR" ]; then
        rm -rf "$ISOLATED_BUILD_DIR"
    fi
    release_release_operation_lock
}
trap cleanup EXIT

if ! command -v gh &> /dev/null; then
    echo "❌ Error: 'gh' (GitHub CLI) is not installed." >&2
    exit 1
fi

if [ -n "${LOCAL_DEPLOYMENT_TARGET:-}" ]; then
    echo "❌ Error: LOCAL_DEPLOYMENT_TARGET must not be set during release preparation." >&2
    echo "   Use RELEASE_REMOTE_BUILD=1 (recommended) or Xcode 16.4 targeting macOS 11.0." >&2
    exit 1
fi

# B31-05 & R43 F-01: Reject redirected Git environment variables (`GIT_DIR`, `GIT_WORK_TREE`,
# `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`, `GIT_ALTERNATE_OBJECT_DIRECTORIES`), verify physical
# script root == cwd == `git rev-parse --show-toplevel`, and validate/clear `GIT_INDEX_FILE`
# upfront before any lock, preflight, or ref/file mutation.
require_unredirected_release_checkout "$SCRIPT_DIR/.." "release preparation"

if [ "$#" -gt 1 ]; then
    echo "❌ Error: Too many arguments. Usage: $0 [major|minor|patch|--resume]" >&2
    exit 2
fi

RESUME=false
if [ "${1:-}" = "--resume" ]; then
    RESUME=true
    BUMP_TYPE="patch"
else
    BUMP_TYPE="${1:-minor}"
fi

if [[ "$BUMP_TYPE" != "major" && "$BUMP_TYPE" != "minor" && "$BUMP_TYPE" != "patch" ]]; then
    echo "❌ Error: Invalid bump type '$BUMP_TYPE'. Use major, minor, or patch." >&2
    exit 2
fi

resolve_canonical_release_repo
verify_origin_matches_target_repo
validate_git_index_lock_timeout
# Acquire checkout-wide lock BEFORE inspecting branch, git status, .version, or commit count
# so concurrent major/minor/patch/publish runs cannot interleave working tree changes (B8-03).
acquire_checkout_release_lock "$TARGET_REPO"
RELEASE_VERSION_LOCK_HELD=""

if [ "$(git branch --show-current)" != "master" ]; then
    echo "Release requires master" >&2
    exit 1
fi

# B20-07 & B31-06: On --resume, discover any unfinished clean-tree pre-swap `prep-intent-v*.json`
# BEFORE locking so a crash between intent creation and the first `.version` swap selects and locks
# the intended target version rather than the old `.version`!
if $RESUME; then
    if [ ! -f "$VERSION_FILE" ]; then
        echo "❌ Missing $VERSION_FILE file during --resume." >&2
        exit 1
    fi
    EARLY_RESUME_VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
    if ! [[ "$EARLY_RESUME_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
        echo "❌ Invalid version in $VERSION_FILE ('$EARLY_RESUME_VERSION') during --resume." >&2
        exit 1
    fi
    EARLY_TRACKED_STATUS=""
    if ! EARLY_TRACKED_STATUS=$(git status --porcelain --untracked-files=no); then
        echo "❌ Error: git status failed during --resume preflight." >&2
        exit 1
    fi
    if [ -z "$EARLY_TRACKED_STATUS" ] && compgen -G "build/artifacts/prep-intent-v*.json" >/dev/null 2>&1; then
        PRESWAP_INTENT_VERSION=$(python3 - "$EARLY_RESUME_VERSION" <<'PY_FIND_PRESWAP'
import json, re, sys
from pathlib import Path
cur_ver = sys.argv[1]
art_dir = Path("build/artifacts")
candidates = []
for pf in sorted(art_dir.glob("prep-intent-v*.json")):
    m = re.fullmatch(r"prep-intent-v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))\.json", pf.name)
    if not m or pf.is_symlink() or not pf.is_file():
        continue
    ver = m.group(1)
    cp = art_dir / f"publication-checkpoint-v{ver}.json"
    if cp.is_file():
        try:
            cp_d = json.loads(cp.read_text(encoding="utf-8"))
            if isinstance(cp_d, dict) and cp_d.get("version") == ver and cp_d.get("github") == "complete" and cp_d.get("sparkle") == "complete":
                continue
        except Exception:
            pass
    candidates.append(ver)
if len(candidates) == 1 and candidates[0] != cur_ver:
    print(candidates[0])
PY_FIND_PRESWAP
        )
        if [ -n "$PRESWAP_INTENT_VERSION" ]; then
            EARLY_RESUME_VERSION="$PRESWAP_INTENT_VERSION"
        fi
    fi
    acquire_release_operation_lock "$TARGET_REPO" "$EARLY_RESUME_VERSION"
    RELEASE_VERSION_LOCK_HELD="$EARLY_RESUME_VERSION"
fi

# B16-04, B28-19, B28-21 & B31-06: On --resume, recognize verified interrupted pre-commit version-bump
# (.version/CHANGELOG.md), clean-tree pre-swap prep-intent-v*.json, pre-commit MacPorts Portfile states,
# OR clean-tree pre-swap / rollback-pending MacPorts export intents BEFORE applying the generic clean-tree check!
HAS_PENDING_EXPORT_INTENT=false
if [ -f "build/artifacts/.bump-commit-intent.json" ] || [ -f "build/artifacts/.portfile-commit-intent.json" ] || compgen -G "build/artifacts/.portfile-export-intent-v*.json" >/dev/null 2>&1 || compgen -G "build/artifacts/prep-intent-v*.json" >/dev/null 2>&1; then
    HAS_PENDING_EXPORT_INTENT=true
fi
RESUME_TRACKED_STATUS=""
if $RESUME; then
    if ! RESUME_TRACKED_STATUS=$(git status --porcelain --untracked-files=no); then
        echo "❌ Error: git status failed during --resume dirty-tree check." >&2
        exit 1
    fi
fi
if $RESUME && { [ -n "$RESUME_TRACKED_STATUS" ] || [ "$HAS_PENDING_EXPORT_INTENT" = true ]; }; then
    python3 - "$VERSION_FILE" "$CHANGELOG_FILE" <<'PY_RESUME_PRECOMMIT'
from __future__ import annotations
import hashlib, json, os, re, stat, subprocess, sys
from pathlib import Path

version_file, changelog_file = sys.argv[1:3]

def git_out(*args: str) -> str:
    return subprocess.check_output(['git', *args], text=True)

def git_bytes(*args: str) -> bytes:
    return subprocess.check_output(['git', *args])

raw_status = git_bytes('status', '--porcelain=v1', '-z', '--untracked-files=no')
entries = [e for e in raw_status.split(b'\0') if e]
dirty_paths: set[str] = set()
for entry in entries:
    if len(entry) < 4:
        sys.exit('❌ Unexpected git status format during --resume pre-commit check.')
    xy = entry[:2].decode('ascii', 'replace')
    if 'U' in xy or xy in ('AA', 'DD'):
        sys.exit(f'❌ Unmerged path detected during --resume ({xy!r}); resolve manually.')
    path_str = entry[3:].decode('utf-8', 'surrogateescape')
    dirty_paths.add(path_str)

if not Path(version_file).is_file():
    sys.exit('❌ Missing .version file during --resume pre-commit check.')
cur_ver = Path(version_file).read_text(encoding='utf-8').strip()
if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', cur_ver):
    sys.exit(f'❌ Invalid version in .version ({cur_ver!r}) during --resume.')

head = git_out('rev-parse', '--verify', 'HEAD').strip()

# B28-19 & B28-21: Reconcile a valid pre-swap or rollback-pending MacPorts export intent even when
# the tracked git worktree is completely clean so neither an interrupted pre-swap crash nor a failed
# archive rollback strands `--resume`!
def _reconcile_clean_tree_macports_intent() -> None:
    export_intent_path = Path(f'build/artifacts/.portfile-export-intent-v{cur_ver}.json')
    if not export_intent_path.exists() and not export_intent_path.is_symlink():
        return
    if export_intent_path.is_symlink() or not export_intent_path.is_file():
        sys.exit(f'❌ Invalid MacPorts export intent path {export_intent_path}; resolve manually.')
    try:
        exp_intent = json.loads(export_intent_path.read_text(encoding='utf-8'))
    except Exception as exc:
        sys.exit(f'❌ Unreadable MacPorts export intent {export_intent_path}: {exc}')
    if not isinstance(exp_intent, dict) or exp_intent.get('version') != cur_ver:
        sys.exit(f'❌ MacPorts export intent {export_intent_path} does not match v{cur_ver}; resolve manually.')
    pf_path = Path('macports/Portfile')
    if not pf_path.is_file() or pf_path.is_symlink():
        sys.exit('❌ Missing macports/Portfile while reconciling MacPorts export intent.')
    pf_st = os.lstat(pf_path)
    pf_id = f'{pf_st.st_dev}:{pf_st.st_ino}'
    pf_sha = hashlib.sha256(pf_path.read_bytes()).hexdigest()
    orig_pf_sha = str(exp_intent.get('original_portfile_sha256') or '')
    orig_pf_id = str(exp_intent.get('original_portfile_dev_ino') or '')
    rendered_pf_sha = str(exp_intent.get('rendered_portfile_sha256') or '')
    if not re.fullmatch(r'[0-9a-f]{64}', orig_pf_sha) or pf_sha != orig_pf_sha:
        sys.exit(
            f'❌ Live macports/Portfile ({pf_sha[:12]}) disagrees with clean-tree MacPorts export intent '
            f'original digest ({orig_pf_sha[:12]}); preserving intent and files untouched.'
        )
    tar_path = Path(str(exp_intent.get('final_tarball_path') or f'build/artifacts/FluxMarkdown-{cur_ver}-macports-source.tar.gz'))
    had_existing = (exp_intent.get('had_existing_tar') is True)
    orig_tar_sha = str(exp_intent.get('original_tarball_sha256') or '')
    orig_tar_id = str(exp_intent.get('original_tarball_dev_ino') or '')
    staged_tar_raw = str(exp_intent.get('staged_tarball_path') or '')
    staged_tar_sha = str(exp_intent.get('staged_tarball_sha256') or '')
    bak_tar_raw = str(exp_intent.get('tarball_backup_path') or '')
    bak_tar_sha = str(exp_intent.get('tarball_backup_sha256') or orig_tar_sha)
    displaced_pf_raw = str(exp_intent.get('displaced_portfile_path') or '')
    rollback_phase = str(exp_intent.get('rollback_phase') or '')

    def _fsync_dir_rb(dir_path: Path) -> None:
        dfd_rb = os.open(str(dir_path), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(dfd_rb)
        finally:
            os.close(dfd_rb)

    if rollback_phase == 'tarball_rollback_pending':
        import ctypes as _ct_rb
        _libc_rb = _ct_rb.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
        _libc_rb.renameatx_np.argtypes = [_ct_rb.c_int, _ct_rb.c_char_p, _ct_rb.c_int, _ct_rb.c_char_p, _ct_rb.c_uint]
        _libc_rb.renameatx_np.restype = _ct_rb.c_int
        # R62 RC-F08: Ensure macports/Portfile parent directory sync reaches disk before retiring rollback evidence.
        try:
            _fsync_dir_rb(pf_path.parent)
        except OSError as sync_err:
            sys.exit(
                f'❌ Failed to sync {pf_path.parent} during pending MacPorts rollback ({sync_err}); '
                f'preserving staging files and {export_intent_path} untouched.'
            )
        placed_id = str(exp_intent.get('placed_tarball_dev_ino') or '')
        if had_existing:
            live_tar_sha = hashlib.sha256(tar_path.read_bytes()).hexdigest() if (tar_path.is_file() and not tar_path.is_symlink()) else ''
            if live_tar_sha != orig_tar_sha:
                bak_p = Path(bak_tar_raw) if bak_tar_raw else None
                if bak_p is None or not bak_p.is_file() or bak_p.is_symlink() or hashlib.sha256(bak_p.read_bytes()).hexdigest() != orig_tar_sha:
                    sys.exit(f'❌ Missing or mismatched backup archive {bak_tar_raw!r} for pending tarball rollback; preserving {export_intent_path}.')
                if not os.path.lexists(tar_path):
                    if _libc_rb.renameatx_np(-2, os.fsencode(str(bak_p)), -2, os.fsencode(str(tar_path)), 0x00000004) != 0:
                        sys.exit(f'❌ Failed to restore backup archive to {tar_path}; preserving {export_intent_path}.')
                    _fsync_dir_rb(tar_path.parent)
                else:
                    lst = os.lstat(tar_path)
                    if os.path.islink(tar_path) or not tar_path.is_file() or (placed_id and f'{lst.st_dev}:{lst.st_ino}' != placed_id) or (staged_tar_sha and live_tar_sha != staged_tar_sha):
                        sys.exit(f'❌ Live tarball {tar_path} changed during pending tarball rollback; preserving occupant and {export_intent_path}.')
                    if _libc_rb.renameatx_np(-2, os.fsencode(str(bak_p)), -2, os.fsencode(str(tar_path)), 0x00000002) != 0:
                        sys.exit(f'❌ Atomic swap restore failed for {tar_path}; preserving {bak_p} and {export_intent_path}.')
                    _fsync_dir_rb(tar_path.parent)
                    if hashlib.sha256(bak_p.read_bytes()).hexdigest() == staged_tar_sha:
                        bak_p.unlink(missing_ok=True)
            elif bak_tar_raw and Path(bak_tar_raw).is_file() and not Path(bak_tar_raw).is_symlink():
                if hashlib.sha256(Path(bak_tar_raw).read_bytes()).hexdigest() == orig_tar_sha:
                    Path(bak_tar_raw).unlink(missing_ok=True)
        else:
            # B31-04: Match create_macports_tarball.sh strictly: permit ONLY absence or the exact
            # recorded placed candidate `(dev:ino, sha256)`; fail closed on any other type/content!
            if os.path.lexists(tar_path):
                if os.path.islink(tar_path) or not tar_path.is_file():
                    sys.exit(f'❌ Live tarball {tar_path} is a symlink or non-regular file during pending rollback; preserving occupant and {export_intent_path}.')
                lst = os.lstat(tar_path)
                live_sha = hashlib.sha256(tar_path.read_bytes()).hexdigest()
                if placed_id and re.fullmatch(r'[0-9a-f]{64}', staged_tar_sha) and f'{lst.st_dev}:{lst.st_ino}' == placed_id and live_sha == staged_tar_sha:
                    tar_path.unlink()
                    _fsync_dir_rb(tar_path.parent)
                else:
                    sys.exit(f'❌ Live tarball {tar_path} diverged from pending rollback intent; preserving occupant and {export_intent_path}.')
        if staged_tar_raw and Path(staged_tar_raw).is_file() and not Path(staged_tar_raw).is_symlink():
            if hashlib.sha256(Path(staged_tar_raw).read_bytes()).hexdigest() == staged_tar_sha:
                Path(staged_tar_raw).unlink(missing_ok=True)
        export_intent_path.unlink(missing_ok=True)
        _fsync_dir_rb(export_intent_path.parent)
        sys.stderr.write(f'ℹ️  Reconciled pending MacPorts archive rollback for v{cur_ver}.\n')
        return

    if rollback_phase not in ('', 'portfile_rollback_sync_pending'):
        sys.exit(
            f'❌ Unsupported rollback_phase {rollback_phase!r} in {export_intent_path}; '
            'preserving staging files and intent untouched.'
        )

    # Pre-swap / Portfile rollback crash reconciliation (B28-19 & R62 RC-F08): live Portfile is still
    # exact original inode/sha AND live tarball is still in its exact pre-swap state -> confirm
    # Portfile parent directory sync reaches disk BEFORE retiring any verified unused staging files!
    if orig_pf_id and pf_id != orig_pf_id:
        sys.exit(
            f'❌ Live macports/Portfile identity ({pf_id}) disagrees with pre-swap intent ({orig_pf_id}); '
            'preserving intent and staging files untouched.'
        )
    if had_existing:
        if os.path.islink(tar_path) or not tar_path.is_file():
            sys.exit(f'❌ Pre-swap MacPorts intent expects existing archive {tar_path}; preserving intent untouched.')
        tst = os.lstat(tar_path)
        tsha = hashlib.sha256(tar_path.read_bytes()).hexdigest()
        if tsha != orig_tar_sha or (orig_tar_id and f'{tst.st_dev}:{tst.st_ino}' != orig_tar_id):
            sys.exit(f'❌ Archive {tar_path} changed relative to pre-swap intent; preserving intent untouched.')
    else:
        if os.path.lexists(tar_path):
            sys.exit(f'❌ Unexpected archive appeared at {tar_path} relative to pre-swap intent; preserving occupant and intent.')

    # R62 RC-F08: Sync macports/Portfile parent (and archive parent if rollback sync was pending)
    # BEFORE unlinking any staged/backup files or retiring export_intent_path!
    try:
        _fsync_dir_rb(pf_path.parent)
        if rollback_phase == 'portfile_rollback_sync_pending' and tar_path.parent.is_dir():
            _fsync_dir_rb(tar_path.parent)
    except OSError as sync_err:
        sys.exit(
            f'❌ Failed to sync {pf_path.parent} before cleaning MacPorts rollback/pre-swap evidence ({sync_err}); '
            f'preserving staging files and {export_intent_path} untouched.'
        )

    for label, raw_p, exp_sha in (
        ('staged Portfile', displaced_pf_raw, rendered_pf_sha),
        ('staged tarball', staged_tar_raw, staged_tar_sha),
        ('tarball backup', bak_tar_raw, bak_tar_sha),
    ):
        if not raw_p:
            continue
        p_obj = Path(raw_p)
        if not os.path.lexists(p_obj):
            continue
        if os.path.islink(p_obj) or not p_obj.is_file():
            sys.exit(f'❌ Pre-swap {label} {p_obj} is not a regular file; preserving intent untouched.')
        if not re.fullmatch(r'[0-9a-f]{64}', exp_sha) or hashlib.sha256(p_obj.read_bytes()).hexdigest() != exp_sha:
            sys.exit(f'❌ Pre-swap {label} {p_obj} diverged from recorded digest; preserving file and intent untouched.')
        p_obj.unlink()
    export_intent_path.unlink(missing_ok=True)
    _fsync_dir_rb(export_intent_path.parent)
    sys.stderr.write(f'ℹ️  Cleaned verified pre-swap MacPorts export intent for v{cur_ver}.\n')

def _reconcile_clean_tree_preswap_intent() -> bool:
    """B31-06: Clean-tree pre-swap `prep-intent-v<target>.json` recovery (interrupted after
    persisting durable intent and staging/swap files, BEFORE `.version` was swapped).
    Returns True if a matching same-base intent was swapped and handed off into Case 1."""
    global cur_ver, dirty_paths
    _preswap_intents = []
    for _pf in sorted(Path('build/artifacts').glob('prep-intent-v*.json')):
        _m = re.fullmatch(r'prep-intent-v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))\.json', _pf.name)
        if not _m or _pf.is_symlink() or not _pf.is_file():
            continue
        _ver = _m.group(1)
        if _ver == cur_ver:
            continue
        _cp = Path(f'build/artifacts/publication-checkpoint-v{_ver}.json')
        if _cp.is_file():
            try:
                _cpd = json.loads(_cp.read_text(encoding='utf-8'))
                if isinstance(_cpd, dict) and _cpd.get('version') == _ver and _cpd.get('github') == 'complete' and _cpd.get('sparkle') == 'complete':
                    continue
            except Exception:
                pass
        _preswap_intents.append((_ver, _pf))
    if len(_preswap_intents) > 1:
        sys.exit(f'❌ Multiple unfinished pre-swap prep-intent records exist ({[str(p) for _, p in _preswap_intents]}); resolve manually.')
    if len(_preswap_intents) != 1:
        return False
    _ps_ver, _ps_path = _preswap_intents[0]
    try:
        _ps = json.loads(_ps_path.read_text(encoding='utf-8'))
    except Exception as exc:
        sys.exit(f'❌ Unreadable pre-swap prep-intent {_ps_path}: {exc}')
    if not isinstance(_ps, dict) or _ps.get('version') != _ps_ver or _ps.get('tag') != f'v{_ps_ver}':
        sys.exit(f'❌ Malformed pre-swap prep-intent {_ps_path}; preserving files untouched.')
    _ps_base = str(_ps.get('base_commit') or '')
    _ps_base_ver_sha = str(_ps.get('base_version_sha256') or '')
    _ps_new_ver_sha = str(_ps.get('new_version_sha256') or '')
    _ps_base_cl_sha = str(_ps.get('base_changelog_sha256') or '')
    _ps_new_cl_sha = str(_ps.get('changelog_sha256') or '')
    _ps_notes_sha = str(_ps.get('notes_sha256') or '')
    _ps_stage_ver = Path(str(_ps.get('staged_version_path') or ''))
    _ps_stage_cl = Path(str(_ps.get('staged_changelog_path') or ''))
    _ps_notes = Path(str(_ps.get('notes_path') or ''))
    _ps_ver_swap_raw = str(_ps.get('version_swap_path') or '')
    _ps_cl_swap_raw = str(_ps.get('changelog_swap_path') or '')

    def _verify_optional_unused_file(raw_p: str, expected_sha: str, label: str) -> Path | None:
        if not raw_p:
            return None
        p = Path(raw_p)
        if not os.path.lexists(p):
            return None
        if p.is_symlink() or not p.is_file():
            sys.exit(f'❌ Invalid {label} {p} during pre-swap intent recovery; preserving {_ps_path}.')
        got_sha = hashlib.sha256(p.read_bytes()).hexdigest()
        if not re.fullmatch(r'[0-9a-f]{64}', expected_sha) or got_sha != expected_sha:
            sys.exit(
                f'❌ {label} {p} digest ({got_sha[:12]}) disagrees with pre-swap intent '
                f'({expected_sha[:12]}); preserving files and {_ps_path} untouched.'
            )
        return p

    _verified_ver_swap = _verify_optional_unused_file(_ps_ver_swap_raw, _ps_new_ver_sha, 'pre-swap .version staging file')
    _verified_cl_swap = _verify_optional_unused_file(_ps_cl_swap_raw, _ps_new_cl_sha, 'pre-swap CHANGELOG.md staging file')

    if head != _ps_base:
        _verified_stage_ver = _verify_optional_unused_file(str(_ps_stage_ver), _ps_new_ver_sha, 'staged version file')
        _verified_stage_cl = _verify_optional_unused_file(str(_ps_stage_cl), _ps_new_cl_sha, 'staged changelog file')
        _verified_notes = _verify_optional_unused_file(str(_ps_notes), _ps_notes_sha, 'staged release notes')
        for _unused in (_verified_ver_swap, _verified_cl_swap, _verified_stage_ver, _verified_stage_cl, _verified_notes):
            if _unused is not None:
                _unused.unlink(missing_ok=True)
        if Path('release_notes_tmp.md').is_file() and not Path('release_notes_tmp.md').is_symlink():
            if hashlib.sha256(Path('release_notes_tmp.md').read_bytes()).hexdigest() == _ps_notes_sha:
                Path('release_notes_tmp.md').unlink(missing_ok=True)
        _ps_path.unlink(missing_ok=True)
        sys.exit(
            f'ℹ️  HEAD moved ({head[:12]} != recorded base {_ps_base[:12]}) before v{_ps_ver} modified '
            f'.version or CHANGELOG.md; retired verified unused staging files and {_ps_path}. '
            'Run a fresh release preparation for the new HEAD.'
        )

    live_ver_sha = hashlib.sha256(Path(version_file).read_bytes()).hexdigest()
    live_cl_sha = hashlib.sha256(Path(changelog_file).read_bytes()).hexdigest()
    if live_ver_sha != _ps_base_ver_sha or live_cl_sha != _ps_base_cl_sha:
        sys.exit(
            f'❌ Live .version or CHANGELOG.md disagrees with pre-swap intent {_ps_path}; '
            'preserving working tree and intent untouched.'
        )
    if not _ps_stage_ver.is_file() or hashlib.sha256(_ps_stage_ver.read_bytes()).hexdigest() != _ps_new_ver_sha:
        sys.exit(f'❌ Missing or modified staged version file {_ps_stage_ver} for pre-swap resume.')
    if not _ps_stage_cl.is_file() or hashlib.sha256(_ps_stage_cl.read_bytes()).hexdigest() != _ps_new_cl_sha:
        sys.exit(f'❌ Missing or modified staged changelog file {_ps_stage_cl} for pre-swap resume.')
    if not _ps_notes.is_file() or _ps_notes.is_symlink():
        sys.exit(f'❌ Missing or invalid staged release notes {_ps_notes} for pre-swap resume.')
    _ps_notes_bytes = _ps_notes.read_bytes()
    if hashlib.sha256(_ps_notes_bytes).hexdigest() != _ps_notes_sha:
        sys.exit(f'❌ Missing or modified staged release notes {_ps_notes} for pre-swap resume.')

    # B32-03 & R62 RC-F03: Inspect live release_notes_tmp.md BEFORE either source exchange.
    # Recreate ONLY with atomic create-only RENAME_EXCL so a newly saved maintainer copy appearing
    # concurrently can NEVER be overwritten — validate any existing or newly appeared file and stop
    # on differing bytes!
    import ctypes as _ct_ps, errno as _errno_ps, stat as _st_ps, tempfile as _tf_ps
    _libc_ps = _ct_ps.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    _libc_ps.renameatx_np.argtypes = [_ct_ps.c_int, _ct_ps.c_char_p, _ct_ps.c_int, _ct_ps.c_char_p, _ct_ps.c_uint]
    _libc_ps.renameatx_np.restype = _ct_ps.c_int
    _RENAME_SWAP_PS = 0x00000002
    _RENAME_EXCL_PS = 0x00000004

    def _fsync_dir_ps(dir_p: Path) -> None:
        _dfd = os.open(str(dir_p), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(_dfd)
        finally:
            os.close(_dfd)

    def _validate_existing_live_notes(live_p: Path) -> None:
        if live_p.is_symlink() or not live_p.is_file():
            sys.exit(
                f'❌ Live {live_p} is not a regular file during pre-swap resume; '
                f'preserving files and {_ps_path} untouched.'
            )
        live_sha = hashlib.sha256(live_p.read_bytes()).hexdigest()
        if live_sha != _ps_notes_sha:
            sys.exit(
                f'❌ Live {live_p} ({live_sha[:12]}) was modified since pre-swap intent '
                f'{_ps_path} ({_ps_notes_sha[:12]}); preserving edited notes and working tree untouched.'
            )

    live_notes_p = Path('release_notes_tmp.md')
    if os.path.lexists(live_notes_p):
        _validate_existing_live_notes(live_notes_p)
    else:
        _nfd, _ntmp = _tf_ps.mkstemp(prefix='.release_notes_tmp.', dir='.')
        try:
            with os.fdopen(_nfd, 'wb') as _nfh:
                _nfh.write(_ps_notes_bytes)
                _nfh.flush()
                os.fsync(_nfh.fileno())
            _ct_ps.set_errno(0)
            _excl_rc = _libc_ps.renameatx_np(-2, os.fsencode(_ntmp), -2, os.fsencode(str(live_notes_p)), _RENAME_EXCL_PS)
            if _excl_rc == 0:
                _ntmp = None
                _fsync_dir_ps(live_notes_p.parent)
                _validate_existing_live_notes(live_notes_p)
            else:
                _excl_err = _ct_ps.get_errno() or _errno_ps.EIO
                try:
                    os.unlink(_ntmp)
                except OSError:
                    pass
                _ntmp = None
                if _excl_err == _errno_ps.EEXIST or os.path.lexists(live_notes_p):
                    _validate_existing_live_notes(live_notes_p)
                else:
                    sys.exit(
                        f'❌ Failed to install missing {live_notes_p} atomically ({os.strerror(_excl_err)}); '
                        f'preserving working tree and {_ps_path} untouched.'
                    )
        except BaseException:
            if _ntmp is not None:
                try:
                    os.unlink(_ntmp)
                except OSError:
                    pass
            raise

    # B32-01, B32-02 & R62 RC-F01: Reuse the exact Darwin RENAME_SWAP exchange protocol on resume,
    # recording original (dev:ino, mode) and swap paths BEFORE either exchange, verifying each
    # displaced original's identity, hash, AND POSIX mode, reversing safely on any concurrent edit
    # without losing bytes, and KEEPING displaced copies on disk through Case 1's commit checks so
    # late open-descriptor edits are detected and preserved before removal!
    ver_p = Path(version_file)
    cl_p = Path(changelog_file)
    ver_orig_st = os.lstat(ver_p)
    cl_orig_st = os.lstat(cl_p)
    ver_orig_id = f'{ver_orig_st.st_dev}:{ver_orig_st.st_ino}'
    cl_orig_id = f'{cl_orig_st.st_dev}:{cl_orig_st.st_ino}'
    ver_mode = _st_ps.S_IMODE(ver_orig_st.st_mode)
    cl_mode = _st_ps.S_IMODE(cl_orig_st.st_mode)
    new_ver_bytes = _ps_stage_ver.read_bytes()
    new_cl_bytes = _ps_stage_cl.read_bytes()

    def _persist_ps_intent(data: dict) -> None:
        _ifd, _itmp = _tf_ps.mkstemp(prefix=f'.{_ps_path.name}.', suffix='.tmp', dir=str(_ps_path.parent))
        try:
            with os.fdopen(_ifd, 'w', encoding='utf-8') as _ifh:
                _ifh.write(json.dumps(data, indent=2, sort_keys=True) + '\n')
                _ifh.flush()
                os.fsync(_ifh.fileno())
            os.replace(_itmp, _ps_path)
            _dfd = os.open(str(_ps_path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
            try:
                os.fsync(_dfd)
            finally:
                os.close(_dfd)
        except BaseException:
            try:
                os.unlink(_itmp)
            except OSError:
                pass
            raise

    def _prepare_swap_file(existing_verified: Path | None, target_p: Path, payload: bytes, mode: int, prefix: str) -> str:
        if existing_verified is not None and existing_verified.parent.resolve() == target_p.parent.resolve():
            try:
                os.chmod(existing_verified, mode)
                return str(existing_verified)
            except OSError:
                pass
        _sfd, _stmp = _tf_ps.mkstemp(prefix=prefix, dir=str(target_p.parent))
        try:
            os.fchmod(_sfd, mode)
            with os.fdopen(_sfd, 'wb') as _sfh:
                _sfh.write(payload)
                _sfh.flush()
                os.fsync(_sfh.fileno())
            return _stmp
        except BaseException:
            try:
                os.unlink(_stmp)
            except OSError:
                pass
            raise

    ver_swap_s = _prepare_swap_file(_verified_ver_swap, ver_p, new_ver_bytes, ver_mode, '.version.swap.')
    cl_swap_s = _prepare_swap_file(_verified_cl_swap, cl_p, new_cl_bytes, cl_mode, '.CHANGELOG.swap.')

    _ps_upd = dict(_ps)
    _ps_upd['version_swap_path'] = ver_swap_s
    _ps_upd['changelog_swap_path'] = cl_swap_s
    _ps_upd['version_orig_dev_ino'] = ver_orig_id
    _ps_upd['changelog_orig_dev_ino'] = cl_orig_id
    _ps_upd['version_orig_mode'] = ver_mode
    _ps_upd['changelog_orig_mode'] = cl_mode
    _ps_upd['version_displaced_verified'] = False
    _ps_upd['changelog_displaced_verified'] = False
    _persist_ps_intent(_ps_upd)
    if _verified_ver_swap is not None and str(_verified_ver_swap) != ver_swap_s:
        _verified_ver_swap.unlink(missing_ok=True)
    if _verified_cl_swap is not None and str(_verified_cl_swap) != cl_swap_s:
        _verified_cl_swap.unlink(missing_ok=True)

    def _swap_ps(a: str, b: str) -> bool:
        return _libc_ps.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), _RENAME_SWAP_PS) == 0

    def _safe_reverse_swap(swap_s: str, dst_p: Path, expected_new_bytes: bytes, label: str) -> bool:
        """Swap back and unlink `swap_s` ONLY if displaced bytes match our generated bytes."""
        if not _swap_ps(swap_s, str(dst_p)):
            sys.stderr.write(f'⚠️  Could not restore displaced {label}; preserved untouched at {swap_s}\n')
            return False
        try:
            if Path(swap_s).read_bytes() != expected_new_bytes:
                sys.stderr.write(f'⚠️  Concurrent edit displaced during {label} rollback; preserved untouched at {swap_s}\n')
                return False
            _fsync_dir_ps(dst_p.parent)
        except OSError as _rerr:
            sys.stderr.write(f'⚠️  Could not verify displaced {label} rollback temp ({_rerr}); preserved untouched at {swap_s}\n')
            return False
        Path(swap_s).unlink(missing_ok=True)
        return True

    ver_swapped = False
    cl_swapped = False
    try:
        if not _swap_ps(ver_swap_s, str(ver_p)):
            raise OSError('RENAME_SWAP failed for .version during pre-swap resume')
        ver_swapped = True
        if os.environ.get('FLUX_TEST_RESUME_KILL_AFTER_VERSION_SWAP') == '1':
            os._exit(137)
        disp_ver_st = os.lstat(ver_swap_s)
        disp_ver_id = f'{disp_ver_st.st_dev}:{disp_ver_st.st_ino}'
        disp_ver_sha = hashlib.sha256(Path(ver_swap_s).read_bytes()).hexdigest()
        if disp_ver_sha != _ps_base_ver_sha or disp_ver_id != ver_orig_id or _st_ps.S_IMODE(disp_ver_st.st_mode) != ver_mode:
            raise ValueError('concurrent edit or mode change detected on .version during pre-swap resume')
        _fsync_dir_ps(ver_p.parent)
        _ps_upd['version_displaced_verified'] = True
        _persist_ps_intent(_ps_upd)
        if os.environ.get('FLUX_TEST_RESUME_KILL_AFTER_VERSION_VERIFIED') == '1':
            os._exit(137)

        if os.environ.get('FLUX_TEST_RESUME_EDIT_CHANGELOG_BEFORE_SWAP'):
            Path(changelog_file).write_text(
                os.environ['FLUX_TEST_RESUME_EDIT_CHANGELOG_BEFORE_SWAP'],
                encoding='utf-8',
            )
        if not _swap_ps(cl_swap_s, str(cl_p)):
            raise OSError('RENAME_SWAP failed for CHANGELOG.md during pre-swap resume')
        cl_swapped = True
        if os.environ.get('FLUX_TEST_RESUME_KILL_AFTER_CHANGELOG_SWAP') == '1':
            os._exit(137)
        disp_cl_st = os.lstat(cl_swap_s)
        disp_cl_id = f'{disp_cl_st.st_dev}:{disp_cl_st.st_ino}'
        disp_cl_sha = hashlib.sha256(Path(cl_swap_s).read_bytes()).hexdigest()
        if disp_cl_sha != _ps_base_cl_sha or disp_cl_id != cl_orig_id or _st_ps.S_IMODE(disp_cl_st.st_mode) != cl_mode:
            raise ValueError('concurrent edit or mode change detected on CHANGELOG.md during pre-swap resume')
        _fsync_dir_ps(cl_p.parent)
        _ps_upd['changelog_displaced_verified'] = True
        _persist_ps_intent(_ps_upd)
        if os.environ.get('FLUX_TEST_RESUME_KILL_AFTER_CHANGELOG_VERIFIED') == '1':
            os._exit(137)
    except BaseException as _ps_exc:
        if cl_swapped:
            _safe_reverse_swap(cl_swap_s, cl_p, new_cl_bytes, 'CHANGELOG.md')
        else:
            if os.path.lexists(cl_swap_s):
                try:
                    if Path(cl_swap_s).read_bytes() == new_cl_bytes:
                        Path(cl_swap_s).unlink(missing_ok=True)
                except OSError:
                    pass
        if ver_swapped and not _ps_upd.get('version_displaced_verified'):
            _safe_reverse_swap(ver_swap_s, ver_p, new_ver_bytes, '.version')
        elif not ver_swapped and os.path.lexists(ver_swap_s):
            try:
                if Path(ver_swap_s).read_bytes() == new_ver_bytes:
                    Path(ver_swap_s).unlink(missing_ok=True)
            except OSError:
                pass
        sys.exit(f'❌ Pre-swap resume aborted safely: {_ps_exc}')

    cur_ver = _ps_ver
    dirty_paths = {version_file, changelog_file}
    sys.stderr.write(f'ℹ️  Resumed clean-tree pre-swap intent {_ps_path} for v{cur_ver}.\n')
    return True

if not dirty_paths:
    _reconcile_clean_tree_macports_intent()
    if not _reconcile_clean_tree_preswap_intent():
        raise SystemExit(0)

def _load_git_index_sync_ns() -> dict:
    ns: dict = {}
    if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
        exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], ns)
    elif Path('scripts/release-repo-guard.sh').is_file() and not Path('scripts/git_index_sync.py').is_file():
        g_txt = Path('scripts/release-repo-guard.sh').read_text(encoding='utf-8')
        gm = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC(?:\n|$)", g_txt, re.S)
        if not gm:
            raise RuntimeError('scripts/release-repo-guard.sh missing PY_GIT_INDEX_SYNC')
        exec(gm.group(1), ns)
    else:
        sys.path.insert(0, str(Path('scripts').resolve()))
        import git_index_sync as gis_mod
        ns = vars(gis_mod)
    return ns


def _reconcile_interrupted_bump_commit_index() -> bool:
    """B30-01: Reconcile an interrupted private-index version-bump commit whose branch ref already
    advanced to `new_commit` before `sync_git_index_entries_atomically` completed, preserving any
    concurrent staged edits untouched."""
    marker = Path('build/artifacts/.bump-commit-intent.json')
    if marker.is_symlink() or not marker.is_file():
        return False
    try:
        rec = json.loads(marker.read_text(encoding='utf-8'))
    except Exception:
        return False
    if not isinstance(rec, dict) or not isinstance(rec.get('entries'), dict):
        return False
    gis = _load_git_index_sync_ns()
    lock_to = gis['parse_git_index_lock_timeout']()
    branch_ref = str(rec.get('branch_ref') or 'refs/heads/master')
    cur_head = git_out('rev-parse', '--verify', 'HEAD').strip()
    if cur_head == rec.get('old_head'):
        try:
            marker.unlink(missing_ok=True)
        except OSError:
            pass
        return False
    if cur_head != rec.get('new_commit'):
        return False
    entries = rec['entries']
    for rel_k, spec_v in entries.items():
        if not isinstance(spec_v, dict):
            return False
        t_lines = [l for l in git_out('ls-tree', 'HEAD', '--', rel_k).splitlines() if l.strip()]
        if spec_v.get('new_mode') == '' and spec_v.get('new_oid') == '':
            if t_lines:
                return False
        else:
            if len(t_lines) != 1:
                return False
            hm = t_lines[0].split('\t', 1)[0].split()
            if len(hm) < 3 or hm[0] != spec_v.get('new_mode') or hm[2] != spec_v.get('new_oid'):
                return False
    sync_ok, preserved = gis['sync_git_index_entries_atomically'](
        '.',
        entries,
        lock_timeout=lock_to,
        marker_hint=marker,
        expected_branch_ref=branch_ref,
        expected_head_oid=cur_head,
    )
    if not sync_ok:
        sys.exit(
            f'❌ Could not reconcile interrupted version-bump Git index update for {cur_head[:12]}; '
            f'retaining {marker} for retry.'
        )
    reconciled, stale = gis['verify_live_index_reconciled']('.', entries)
    if not reconciled:
        sys.exit(
            f'❌ Live Git index still contains stale version-bump entry {stale!r}; retaining {marker}.'
        )
    marker.unlink(missing_ok=True)
    return not preserved


def _reconcile_interrupted_portfile_commit_index(path_s: str, expected_bytes: bytes | None = None) -> bool:
    """B27-22: If a previous Portfile commit succeeded in advancing HEAD via `update-ref` and was
    interrupted BEFORE updating the real git index, reconcile ONLY that exact recorded state under
    the git index lock and retire the marker! Genuine differing staged edits are left untouched."""
    marker = Path('build/artifacts/.portfile-commit-intent.json')
    if marker.is_symlink() or not marker.is_file():
        return False
    try:
        rec = json.loads(marker.read_text(encoding='utf-8'))
    except Exception:
        return False
    if not isinstance(rec, dict) or rec.get('path') != path_s:
        return False
    cur_head = git_out('rev-parse', '--verify', 'HEAD').strip()
    if cur_head != rec.get('new_commit'):
        # HEAD did not advance to new_commit (e.g. interrupted before update-ref): retire stale marker if at old_head.
        if cur_head == rec.get('old_head'):
            try:
                marker.unlink(missing_ok=True)
            except OSError:
                pass
        return False
    tree_lines = [l for l in git_out('ls-tree', 'HEAD', '--', path_s).splitlines() if l.strip()]
    stage_lines = [l for l in git_out('ls-files', '--stage', '--', path_s).splitlines() if l.strip()]
    if len(tree_lines) != 1 or len(stage_lines) != 1:
        return False
    head_meta = tree_lines[0].split('\t', 1)[0].split()
    idx_meta = stage_lines[0].split('\t', 1)[0].split()
    if len(head_meta) < 3 or len(idx_meta) < 3 or idx_meta[2] != '0':
        return False
    head_mode, head_oid = head_meta[0], head_meta[2]
    idx_mode, idx_oid = idx_meta[0], idx_meta[1]
    if head_mode != rec.get('head_mode') or head_oid != rec.get('blob_oid'):
        return False
    wt_bytes = Path(path_s).read_bytes() if Path(path_s).is_file() and not Path(path_s).is_symlink() else None
    if wt_bytes is None or hashlib.sha256(wt_bytes).hexdigest() != rec.get('expected_sha256'):
        return False
    if expected_bytes is not None and wt_bytes != expected_bytes:
        return False
    if idx_mode == head_mode and idx_oid == head_oid:
        marker.unlink(missing_ok=True)
        return True
    if idx_mode == rec.get('orig_idx_mode') and idx_oid == rec.get('orig_idx_oid'):
        # B29-04: Compare and update the live index under Git's exclusive `index.lock` so a
        # concurrent staged edit arriving between inspection and write is preserved untouched!
        _gis_ns = {}
        if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
            exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_ns)
        elif Path('scripts/release-repo-guard.sh').is_file() and not Path('scripts/git_index_sync.py').is_file():
            _g_txt = Path('scripts/release-repo-guard.sh').read_text(encoding='utf-8')
            _gm = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC(?:\n|$)", _g_txt, re.S)
            if not _gm:
                raise RuntimeError('scripts/release-repo-guard.sh missing PY_GIT_INDEX_SYNC')
            exec(_gm.group(1), _gis_ns)
        else:
            sys.path.insert(0, str(Path('scripts').resolve()))
            import git_index_sync as _gis_mod
            _gis_ns = vars(_gis_mod)
        sync_git_index_entries_atomically = _gis_ns['sync_git_index_entries_atomically']
        verify_live_index_reconciled = _gis_ns['verify_live_index_reconciled']
        if os.environ.get('FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_READY_FILE'):
            Path(os.environ['FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_READY_FILE']).write_text('ready\n', encoding='utf-8')
        if os.environ.get('FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_RELEASE_FILE'):
            import time as _t_pf
            _dl_pf = _t_pf.monotonic() + 10.0
            while _t_pf.monotonic() < _dl_pf and not Path(os.environ['FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_RELEASE_FILE']).exists():
                _t_pf.sleep(0.02)
        sync_entries = {
            path_s: {
                'orig_idx_mode': rec['orig_idx_mode'],
                'orig_idx_oid': rec['orig_idx_oid'],
                'new_mode': head_mode,
                'new_oid': head_oid,
            }
        }
        lock_to = _gis_ns['parse_git_index_lock_timeout']()
        sync_ok, preserved = sync_git_index_entries_atomically(
            '.', sync_entries, lock_timeout=lock_to, marker_hint=marker,
            expected_branch_ref='refs/heads/master', expected_head_oid=cur_head,
        )
        if not sync_ok:
            sys.exit(
                f'❌ Could not acquire Git index lock to reconcile committed {path_s}; '
                f'retaining {marker} for retry.'
            )
        reconciled, _ = verify_live_index_reconciled('.', sync_entries)
        if not reconciled:
            sys.exit(
                f'❌ Live Git index for {path_s} still contains stale pre-commit entry after sync; '
                f'retaining {marker}.'
            )
        marker.unlink(missing_ok=True)
        return not preserved
    return False


# B30-01 & B27-22: Reconcile any interrupted private-index bump or Portfile index update (after
# HEAD already advanced via `update-ref`) BEFORE checking dirty_paths or entering pre-commit cases!
if _reconcile_interrupted_bump_commit_index() or _reconcile_interrupted_portfile_commit_index('macports/Portfile'):
    raw_after = git_bytes('status', '--porcelain=v1', '-z', '--untracked-files=no')
    dirty_paths = {
        e[3:].decode('utf-8', 'surrogateescape')
        for e in raw_after.split(b'\0')
        if len(e) >= 4
    }
    if not dirty_paths:
        sys.stderr.write('ℹ️  Reconciled interrupted git index update.\n')
        raise SystemExit(0)


def check_index_matches_worktree(path_s: str, expected_bytes: bytes, approved_parent: str | None = None) -> tuple[str, str, str]:
    """B25-16 & B27-22: Reconcile any exact interrupted Portfile index update first, then verify
    full stage-0 entry (mode + stage uniqueness + blob) against pinned parent/HEAD and expected bytes."""
    _reconcile_interrupted_portfile_commit_index(path_s, expected_bytes)
    tree_ref = approved_parent or 'HEAD'
    tree_lines = [l for l in git_out('ls-tree', tree_ref, '--', path_s).splitlines() if l.strip()]
    if len(tree_lines) != 1:
        sys.exit(f'❌ Unexpected {tree_ref} tree entry for {path_s}: {tree_lines!r}')
    head_meta = tree_lines[0].split('\t', 1)[0].split()
    head_mode, head_oid = head_meta[0], head_meta[2]
    stage_lines = [l for l in git_out('ls-files', '--stage', '--', path_s).splitlines() if l.strip()]
    if len(stage_lines) != 1:
        sys.exit(f'❌ Unmerged or unexpected git index state for {path_s}: {stage_lines!r}')
    idx_meta = stage_lines[0].split('\t', 1)[0].split()
    if len(idx_meta) < 3 or idx_meta[2] != '0':
        sys.exit(f'❌ Non-stage-0 git index entry for {path_s}: {stage_lines[0]!r}')
    idx_mode, idx_oid = idx_meta[0], idx_meta[1]
    if idx_mode != head_mode:
        sys.exit(
            f'❌ Staged index mode of {path_s} ({idx_mode}) differs from HEAD mode ({head_mode}); '
            'preserving your index-only mode edit and refusing automatic --resume commit.'
        )
    if idx_oid != head_oid:
        staged_bytes = git_bytes('show', f':0:{path_s}')
        if staged_bytes != expected_bytes:
            sys.exit(
                f'❌ Staged index contents of {path_s} differ from verified release bytes; '
                'preserving your changes and refusing automatic --resume commit.'
            )
    return head_mode, idx_mode, idx_oid


def commit_verified_file_isolated(path_s: str, expected_bytes: bytes, commit_msg: str, approved_parent: str | None = None) -> str:
    """B25-16 & R62 RC-F06: Verify pinned approved parent and stage-0 mode+blob at commit time,
    commit verified bytes via an isolated GIT_INDEX_FILE, atomically advance HEAD via update-ref
    CAS strictly from the approved parent, and reconcile the real index ONLY if unchanged!"""
    import tempfile as _tf
    cur_head = git_out('rev-parse', '--verify', 'HEAD').strip()
    if approved_parent is not None and cur_head != approved_parent:
        sys.exit(
            f'❌ Refusing --resume commit for {path_s}: local HEAD ({cur_head[:12]}) moved away '
            f'from validated parent ({approved_parent[:12]}); leaving master untouched.'
        )
    old_head = approved_parent or cur_head
    head_mode, orig_idx_mode, orig_idx_oid = check_index_matches_worktree(path_s, expected_bytes, approved_parent=old_head)
    other_staged = [
        p for p in git_out('diff', '--cached', '--name-only').splitlines()
        if p.strip() and p.strip() != path_s
    ]
    if other_staged:
        sys.exit(f'❌ Unrelated staged files detected before committing {path_s}: {other_staged!r}')
    if Path(path_s).read_bytes() != expected_bytes:
        sys.exit(f'❌ Working {path_s} changed before commit; preserving edits untouched.')
    blob_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=expected_bytes).decode('utf-8').strip()
    git_dir = Path(git_out('rev-parse', '--git-dir').strip())
    tfd, tmp_idx = _tf.mkstemp(prefix='flux-isolated-idx-', dir=str(git_dir))
    os.close(tfd)
    try:
        os.unlink(tmp_idx)
        iso_env = os.environ.copy()
        iso_env['GIT_INDEX_FILE'] = tmp_idx
        subprocess.run(['git', 'read-tree', old_head], env=iso_env, check=True)
        subprocess.run(['git', 'update-index', '--cacheinfo', f'{head_mode},{blob_oid},{path_s}'], env=iso_env, check=True)
        tree_oid = subprocess.check_output(['git', 'write-tree'], env=iso_env, text=True).strip()
        new_commit = subprocess.check_output(
            ['git', 'commit-tree', tree_oid, '-p', old_head, '-m', commit_msg],
            env=iso_env, text=True,
        ).strip()
        # Re-check pinned parent and real index stage-0 entry immediately before advancing HEAD!
        if git_out('rev-parse', '--verify', 'HEAD').strip() != old_head:
            sys.exit(
                f'❌ Concurrent branch move away from validated parent ({old_head[:12]}) right before committing {path_s}; '
                'leaving master untouched.'
            )
        _, pre_ref_mode, pre_ref_oid = check_index_matches_worktree(path_s, expected_bytes, approved_parent=old_head)
        if (pre_ref_mode, pre_ref_oid) != (orig_idx_mode, orig_idx_oid):
            sys.exit(f'❌ Concurrent staged index edit detected on {path_s} right before commit; leaving HEAD and index untouched.')
        # B27-22: Record exact commit/index transition BEFORE moving HEAD so an interruption between
        # `update-ref` and `update-index` can safely reconcile the real index on resume!
        pf_marker = Path('build/artifacts/.portfile-commit-intent.json')
        pf_marker.parent.mkdir(parents=True, exist_ok=True)
        mfd, mtmp = _tf.mkstemp(prefix='.pf-commit-', suffix='.tmp', dir=str(pf_marker.parent))
        try:
            with os.fdopen(mfd, 'w', encoding='utf-8') as mfh:
                mfh.write(json.dumps({
                    'path': path_s,
                    'old_head': old_head,
                    'new_commit': new_commit,
                    'head_mode': head_mode,
                    'blob_oid': blob_oid,
                    'orig_idx_mode': orig_idx_mode,
                    'orig_idx_oid': orig_idx_oid,
                    'expected_sha256': hashlib.sha256(expected_bytes).hexdigest(),
                }, sort_keys=True) + '\n')
                mfh.flush()
                os.fsync(mfh.fileno())
            os.replace(mtmp, pf_marker)
            _mdfd = os.open(str(pf_marker.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
            try:
                os.fsync(_mdfd)
            finally:
                os.close(_mdfd)
        except BaseException:
            try:
                os.unlink(mtmp)
            except OSError:
                pass
            raise
        gis_pre = _load_git_index_sync_ns()
        lock_to = gis_pre['parse_git_index_lock_timeout']()
        gis_pre['advance_branch_ref_checked']('.', 'refs/heads/master', new_commit, old_head, commit_msg)
        if os.environ.get('FLUX_TEST_STOP_AFTER_PORTFILE_UPDATE_REF') == '1':
            os._exit(96)
    finally:
        try:
            os.unlink(tmp_idx)
        except OSError:
            pass
    # B29-04: Reconcile real index under Git's exclusive `index.lock`, updating ONLY if its
    # live stage-0 entry still equals our captured pre-commit entry so concurrent staged edits
    # are NEVER overwritten!
    _gis_ns = _load_git_index_sync_ns()
    sync_git_index_entries_atomically = _gis_ns['sync_git_index_entries_atomically']
    verify_live_index_reconciled = _gis_ns['verify_live_index_reconciled']
    if os.environ.get('FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_READY_FILE'):
        Path(os.environ['FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_READY_FILE']).write_text('ready\n', encoding='utf-8')
    if os.environ.get('FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_RELEASE_FILE'):
        import time as _t_pf
        _dl_pf = _t_pf.monotonic() + 10.0
        while _t_pf.monotonic() < _dl_pf and not Path(os.environ['FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_RELEASE_FILE']).exists():
            _t_pf.sleep(0.02)
    pf_marker_p = Path('build/artifacts/.portfile-commit-intent.json')
    sync_entries = {
        path_s: {
            'orig_idx_mode': orig_idx_mode,
            'orig_idx_oid': orig_idx_oid,
            'new_mode': head_mode,
            'new_oid': blob_oid,
        }
    }
    lock_to = _gis_ns['parse_git_index_lock_timeout']()
    sync_ok, _ = sync_git_index_entries_atomically(
        '.', sync_entries, lock_timeout=lock_to, marker_hint=pf_marker_p,
        expected_branch_ref='refs/heads/master', expected_head_oid=new_commit,
    )
    if not sync_ok:
        sys.exit(
            f'❌ Committed {path_s} at {new_commit[:12]}, but timed out waiting for Git index lock; '
            f'retaining {pf_marker_p} for resume.'
        )
    reconciled, stale_paths = verify_live_index_reconciled('.', sync_entries)
    if not reconciled:
        sys.exit(
            f'❌ Committed {path_s} at {new_commit[:12]}, but live Git index remains stale for {stale_paths!r}; '
            f'retaining {pf_marker_p} for resume before pushing.'
        )
    try:
        pf_marker_p.unlink(missing_ok=True)
    except OSError:
        pass
    return new_commit

# Case 1: Verified pre-commit version bump (.version + CHANGELOG.md matching prep-intent,
# including a provable mixed pair after a hard stop between .version and CHANGELOG.md swaps — B17-09).
allowed_bump_paths = {version_file, changelog_file, '.build_number', 'scripts/increment_version.sh'}
intent_path = Path(f'build/artifacts/prep-intent-v{cur_ver}.json')
if dirty_paths <= allowed_bump_paths and intent_path.is_file():
    try:
        intent = json.loads(intent_path.read_text(encoding='utf-8'))
    except Exception as exc:
        sys.exit(f'❌ Unreadable pre-bump intent {intent_path}: {exc}')
    if intent.get('version') != cur_ver or intent.get('tag') != f'v{cur_ver}':
        sys.exit(f'❌ Pre-bump intent {intent_path} does not match .version ({cur_ver}); resolve manually.')
    if head != intent.get('base_commit'):
        sys.exit(
            f'❌ HEAD ({head[:12]}) does not match recorded pre-bump base commit '
            f'({str(intent.get("base_commit") or "")[:12]}); resolve manually.'
        )
    notes_p = Path(str(intent.get('notes_path') or ''))
    if not notes_p.is_file() or hashlib.sha256(notes_p.read_bytes()).hexdigest() != intent.get('notes_sha256'):
        sys.exit(f'❌ Versioned release notes {notes_p} missing or modified since intent capture.')
    if not Path('release_notes_tmp.md').is_file() or hashlib.sha256(Path('release_notes_tmp.md').read_bytes()).hexdigest() != intent.get('notes_sha256'):
        sys.exit('❌ release_notes_tmp.md missing or modified since intent capture.')
    ver_bytes = Path(version_file).read_bytes()
    ver_sha = hashlib.sha256(ver_bytes).hexdigest()
    cl_bytes = Path(changelog_file).read_bytes()
    cl_sha = hashlib.sha256(cl_bytes).hexdigest()
    expected_new_ver_sha = intent.get('new_version_sha256') or hashlib.sha256((cur_ver + '\n').encode('utf-8')).hexdigest()
    expected_new_cl_sha = intent.get('changelog_sha256')
    expected_base_cl_sha = intent.get('base_changelog_sha256')

    if ver_bytes.decode('utf-8', 'replace').strip() != cur_ver or ver_sha != expected_new_ver_sha:
        sys.exit('❌ .version does not match intended version digest during --resume.')

    def persist_intent_update(updated_intent: dict) -> None:
        import tempfile as _tf
        pfd, ptmp = _tf.mkstemp(prefix=f'.{intent_path.name}.', suffix='.tmp', dir=str(intent_path.parent))
        try:
            with os.fdopen(pfd, 'w', encoding='utf-8') as pf:
                pf.write(json.dumps(updated_intent, indent=2, sort_keys=True) + '\n')
                pf.flush()
                os.fsync(pf.fileno())
            os.replace(ptmp, intent_path)
            _pdfd = os.open(str(intent_path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
            try:
                os.fsync(_pdfd)
            finally:
                os.close(_pdfd)
        except BaseException:
            try:
                os.unlink(ptmp)
            except OSError:
                pass
            raise

    # B19-08, R61 B-F01 & R62 RC-F01: Verify displaced original .version swap copy whenever not yet
    # durably verified OR still present on disk, and KEEP it on disk through commit checks so any
    # late open-descriptor edit is caught immediately before final removal!
    ver_swap_raw = str(intent.get('version_swap_path') or '')
    expected_base_ver_sha = str(intent.get('base_version_sha256') or '')
    expected_ver_orig_id = str(intent.get('version_orig_dev_ino') or '')
    expected_ver_orig_mode = intent.get('version_orig_mode')
    if ver_swap_raw and (intent.get('version_displaced_verified') is not True or os.path.lexists(ver_swap_raw)):
        ver_swap_p = Path(ver_swap_raw)
        if not ver_swap_p.is_file() or ver_swap_p.is_symlink():
            sys.exit(
                f'❌ Displaced original .version swap file {ver_swap_p} is missing or unreadable before verification; '
                f'preserving {intent_path} untouched for manual reconciliation.'
            )
        try:
            ver_swap_st = os.lstat(ver_swap_p)
            disp_ver_id = f'{ver_swap_st.st_dev}:{ver_swap_st.st_ino}'
            disp_ver_mode = stat.S_IMODE(ver_swap_st.st_mode)
            disp_ver_sha = hashlib.sha256(ver_swap_p.read_bytes()).hexdigest()
        except OSError as exc:
            sys.exit(
                f'❌ Could not read displaced .version swap file {ver_swap_p} ({exc}); '
                f'preserving {ver_swap_p} and {intent_path} untouched.'
            )
        if (
            not expected_base_ver_sha
            or disp_ver_sha != expected_base_ver_sha
            or (expected_ver_orig_id and disp_ver_id != expected_ver_orig_id)
            or (isinstance(expected_ver_orig_mode, int) and disp_ver_mode != expected_ver_orig_mode)
        ):
            sys.exit(
                f'❌ Concurrent edit detected in displaced .version swap file {ver_swap_p} '
                f'(sha256={disp_ver_sha[:12]} expected {expected_base_ver_sha[:12]}); '
                f'preserving edits at {ver_swap_p} and refusing --resume commit.'
            )
        intent = dict(intent)
        intent['version_displaced_verified'] = True
        persist_intent_update(intent)

    frozen_ver_bytes = ver_bytes
    frozen_cl_bytes = None
    if cl_sha == expected_new_cl_sha:
        # B19-08, R61 B-F01 & R62 RC-F01: When the new CHANGELOG.md is already live, require proof
        # that the displaced original CHANGELOG.md swap file still matches identity, mode, and base
        # digest whenever not yet verified OR still present on disk, and KEEP it through commit!
        cl_swap_raw = str(intent.get('changelog_swap_path') or '')
        expected_cl_orig_id = str(intent.get('changelog_orig_dev_ino') or '')
        expected_cl_orig_mode = intent.get('changelog_orig_mode')
        if cl_swap_raw and (intent.get('changelog_displaced_verified') is not True or os.path.lexists(cl_swap_raw)):
            cl_swap_p = Path(cl_swap_raw)
            if not cl_swap_p.is_file() or cl_swap_p.is_symlink():
                sys.exit(
                    f'❌ Displaced original CHANGELOG.md swap file {cl_swap_p} is missing or unreadable before verification; '
                    f'preserving {intent_path} untouched for manual reconciliation.'
                )
            try:
                cl_swap_st = os.lstat(cl_swap_p)
                disp_cl_id = f'{cl_swap_st.st_dev}:{cl_swap_st.st_ino}'
                disp_cl_mode = stat.S_IMODE(cl_swap_st.st_mode)
                disp_cl_sha = hashlib.sha256(cl_swap_p.read_bytes()).hexdigest()
            except OSError as exc:
                sys.exit(
                    f'❌ Could not read displaced CHANGELOG.md swap file {cl_swap_p} ({exc}); '
                    f'preserving {cl_swap_p} and {intent_path} untouched.'
                )
            if (
                not expected_base_cl_sha
                or disp_cl_sha != expected_base_cl_sha
                or (expected_cl_orig_id and disp_cl_id != expected_cl_orig_id)
                or (isinstance(expected_cl_orig_mode, int) and disp_cl_mode != expected_cl_orig_mode)
            ):
                sys.exit(
                    f'❌ Concurrent edit detected in displaced CHANGELOG.md swap file {cl_swap_p} '
                    f'(sha256={disp_cl_sha[:12]} expected {str(expected_base_cl_sha)[:12]}); '
                    f'preserving edits at {cl_swap_p} and refusing --resume commit. '
                    f'Inspect {cl_swap_p} to merge or discard your edit before retrying.'
                )
            intent = dict(intent)
            intent['changelog_displaced_verified'] = True
            persist_intent_update(intent)
        frozen_cl_bytes = cl_bytes
    elif cl_sha != expected_new_cl_sha:
        # B17-09: Reconcile provable mixed pair ONLY when CHANGELOG.md still matches the exact
        # base commit digest, has no conflicting staged edit, and the staged new changelog matches
        # the intent digest! Reject any actual edit to CHANGELOG.md.
        staged_cl_raw = str(intent.get('staged_changelog_path') or '')
        staged_cl_p = Path(staged_cl_raw) if staged_cl_raw else None
        base_cl_blob_sha = hashlib.sha256(git_bytes('show', f'{head}:{changelog_file}')).hexdigest()
        if (
            expected_base_cl_sha
            and cl_sha == expected_base_cl_sha
            and cl_sha == base_cl_blob_sha
            and staged_cl_p is not None
            and staged_cl_p.is_file()
            and not staged_cl_p.is_symlink()
        ):
            new_cl_bytes = staged_cl_p.read_bytes()
            if hashlib.sha256(new_cl_bytes).hexdigest() != expected_new_cl_sha:
                sys.exit('❌ Staged CHANGELOG.md snapshot diverges from pre-bump intent; preserving edits and aborting --resume.')
            check_index_matches_worktree(version_file, frozen_ver_bytes, approved_parent=head)
            check_index_matches_worktree(changelog_file, cl_bytes, approved_parent=head)
            import ctypes, tempfile
            cl_path = Path(changelog_file)
            cl_orig_st = os.lstat(cl_path)
            cl_orig_id = f'{cl_orig_st.st_dev}:{cl_orig_st.st_ino}'
            cl_mode = stat.S_IMODE(cl_orig_st.st_mode)
            cfd, cl_tmp = tempfile.mkstemp(prefix='.CHANGELOG.resume.', dir=str(cl_path.parent))
            # B18-13, B20-06 & R62 RC-F01: Record recovery swap path AND original (dev:ino, mode)
            # in prep-intent BEFORE swapping, persist changelog_displaced_verified=True after swap,
            # and KEEP cl_tmp on disk through commit checks so late open-fd edits cannot be lost!
            prev_cl_swap_raw = str(intent.get('changelog_swap_path') or '')
            cl_tmp_safe_to_unlink = True
            try:
                os.fchmod(cfd, cl_mode)
                with os.fdopen(cfd, 'wb') as cf:
                    cf.write(new_cl_bytes)
                    cf.flush()
                    os.fsync(cf.fileno())
                intent = dict(intent)
                intent['changelog_swap_path'] = cl_tmp
                intent['changelog_orig_dev_ino'] = cl_orig_id
                intent['changelog_orig_mode'] = cl_mode
                intent['changelog_displaced_verified'] = False
                persist_intent_update(intent)
                libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
                libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
                libc.renameatx_np.restype = ctypes.c_int
                if libc.renameatx_np(-2, os.fsencode(cl_tmp), -2, os.fsencode(str(cl_path)), 0x00000002) != 0:
                    raise OSError('RENAME_SWAP failed while completing interrupted CHANGELOG.md swap')
                cl_tmp_safe_to_unlink = False
                def _fsync_cl_dir(dir_path: Path) -> None:
                    dfd_cl = os.open(str(dir_path), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
                    try:
                        os.fsync(dfd_cl)
                    finally:
                        os.close(dfd_cl)
                try:
                    disp_cl_st_rec = os.lstat(cl_tmp)
                    disp_cl_id_rec = f'{disp_cl_st_rec.st_dev}:{disp_cl_st_rec.st_ino}'
                    disp_cl_mode_rec = stat.S_IMODE(disp_cl_st_rec.st_mode)
                    displaced_cl_bytes = Path(cl_tmp).read_bytes()
                except OSError as read_err:
                    sys.exit(
                        f'❌ Could not verify displaced CHANGELOG.md bytes after swap ({read_err}); '
                        f'preserving displaced file untouched at {cl_tmp}.'
                    )
                if (
                    hashlib.sha256(displaced_cl_bytes).hexdigest() != expected_base_cl_sha
                    or disp_cl_id_rec != cl_orig_id
                    or disp_cl_mode_rec != cl_mode
                ):
                    rev_rc = libc.renameatx_np(-2, os.fsencode(cl_tmp), -2, os.fsencode(str(cl_path)), 0x00000002)
                    if rev_rc == 0:
                        _fsync_cl_dir(cl_path.parent)
                        try:
                            restored_live = cl_path.read_bytes()
                            restored_tmp = Path(cl_tmp).read_bytes()
                        except OSError:
                            restored_live = None
                            restored_tmp = None
                        if restored_live == displaced_cl_bytes and restored_tmp == new_cl_bytes:
                            cl_tmp_safe_to_unlink = True
                            sys.exit('❌ Concurrent edit detected on CHANGELOG.md while completing interrupted version bump; restored and preserved edits.')
                    sys.exit(
                        f'❌ Concurrent edit detected on CHANGELOG.md and reverse swap could not be confirmed; '
                        f'preserving displaced edits untouched at {cl_tmp}.'
                    )
                _fsync_cl_dir(cl_path.parent)
                intent = dict(intent)
                intent['changelog_displaced_verified'] = True
                persist_intent_update(intent)
                # Keep cl_tmp on disk through commit checks (verified & removed immediately after commit!).
                # Clean up any leftover unexchanged swap file from the earlier interrupted run ONLY
                # if its bytes match the exact generated new changelog (never deleting user edits!).
                if prev_cl_swap_raw and prev_cl_swap_raw != cl_tmp:
                    prev_p = Path(prev_cl_swap_raw)
                    if prev_p.is_file() and not prev_p.is_symlink():
                        try:
                            if hashlib.sha256(prev_p.read_bytes()).hexdigest() == expected_new_cl_sha:
                                prev_p.unlink(missing_ok=True)
                        except OSError:
                            pass
            finally:
                if cl_tmp_safe_to_unlink:
                    try:
                        os.unlink(cl_tmp)
                    except OSError:
                        pass
            frozen_cl_bytes = new_cl_bytes
            sys.stderr.write(f'ℹ️  Completed interrupted .version/CHANGELOG.md exchange for v{cur_ver}.\n')
        else:
            sys.exit('❌ Working CHANGELOG.md differs from recorded pre-bump intent digest; preserving edits and aborting --resume.')

    # R62 RC-F05: Verify the immutable staged bytes against prep-intent AND verify BOTH live
    # working-tree files match those exact immutable bytes (and modes) BEFORE committing!
    if frozen_cl_bytes is None or hashlib.sha256(frozen_cl_bytes).hexdigest() != expected_new_cl_sha:
        sys.exit('❌ Resumed CHANGELOG.md bytes diverge from pre-bump intent digest; aborting --resume.')
    if hashlib.sha256(frozen_ver_bytes).hexdigest() != expected_new_ver_sha:
        sys.exit('❌ Resumed .version bytes diverge from pre-bump intent digest; aborting --resume.')

    def _verify_resume_displaced_copies(unlink_if_clean: bool = False) -> None:
        """R62 RC-F01: Keep displaced .version & CHANGELOG.md originals through commit checks,
        re-verifying each copy's exact (dev:ino, mode, sha256) immediately before removal so late
        open-descriptor saves remain recoverable and block completion!"""
        global intent
        conflicts: list[str] = []
        conflict_paths: list[str] = []
        ver_conf = False
        cl_conf = False
        specs = (
            ('.version', 'version_swap_path', 'version_orig_dev_ino', 'version_orig_mode', 'base_version_sha256', 'version_displaced_verified', 'FLUX_TEST_RESUME_KILL_AFTER_VERSION_UNLINK'),
            ('CHANGELOG.md', 'changelog_swap_path', 'changelog_orig_dev_ino', 'changelog_orig_mode', 'base_changelog_sha256', 'changelog_displaced_verified', 'FLUX_TEST_RESUME_KILL_AFTER_CHANGELOG_UNLINK'),
        )
        for label, p_key, id_key, mode_key, sha_key, ver_flag_key, kill_env in specs:
            raw_p = str(intent.get(p_key) or '')
            if not raw_p:
                continue
            sp = Path(raw_p)
            if not os.path.lexists(sp):
                if intent.get(ver_flag_key) is not True:
                    conflicts.append(f'{label} ({sp}): unverified displaced copy is missing')
                    conflict_paths.append(str(sp))
                    if label == '.version':
                        ver_conf = True
                    else:
                        cl_conf = True
                continue
            exp_sha = str(intent.get(sha_key) or '')
            exp_id = str(intent.get(id_key) or '')
            exp_mode = intent.get(mode_key)
            reason = None
            try:
                if sp.is_symlink() or not sp.is_file():
                    reason = 'displaced copy is non-regular or symlinked'
                else:
                    st_d = os.lstat(sp)
                    got_id = f'{st_d.st_dev}:{st_d.st_ino}'
                    got_mode = stat.S_IMODE(st_d.st_mode)
                    got_sha = hashlib.sha256(sp.read_bytes()).hexdigest()
                    if exp_id and got_id != exp_id:
                        reason = f'identity changed ({got_id} != {exp_id})'
                    elif isinstance(exp_mode, int) and got_mode != exp_mode:
                        reason = f'mode changed ({oct(got_mode)} != {oct(exp_mode)})'
                    elif not exp_sha or got_sha != exp_sha:
                        reason = f'bytes changed (sha256={got_sha[:12]} expected {exp_sha[:12]}; open-descriptor edit detected)'
            except OSError as exc:
                reason = f'could not inspect displaced copy ({exc})'
            if reason is not None:
                conflicts.append(f'{label} ({sp}): {reason}')
                conflict_paths.append(str(sp))
                if label == '.version':
                    ver_conf = True
                else:
                    cl_conf = True
                continue
            if unlink_if_clean:
                try:
                    sp.unlink(missing_ok=True)
                except OSError as rm_exc:
                    sys.stderr.write(f'⚠️  Committed resumed version bump, but could not remove verified displaced backup {sp}: {rm_exc}\n')
                if os.environ.get(kill_env) == '1':
                    os._exit(137)
        if conflicts:
            intent = dict(intent)
            if ver_conf:
                intent['version_displaced_verified'] = False
            if cl_conf:
                intent['changelog_displaced_verified'] = False
            intent['displaced_conflict_paths'] = conflict_paths
            try:
                persist_intent_update(intent)
            except BaseException:
                pass
            sys.exit(
                '❌ Conflict detected on displaced release file backup(s) during --resume; '
                'preserving modified copy/copies untouched:\n  - '
                + '\n  - '.join(conflicts)
            )

    def _verify_live_bump_worktree(v_mode: str, c_mode: str) -> None:
        for rel, exp_bytes, exp_mode in ((version_file, frozen_ver_bytes, v_mode), (changelog_file, frozen_cl_bytes, c_mode)):
            p = Path(rel)
            try:
                wst = os.lstat(p)
            except OSError as exc:
                sys.exit(f'❌ Could not inspect live {rel} during --resume ({exc}); preserving edits untouched.')
            if stat.S_ISLNK(wst.st_mode) or not stat.S_ISREG(wst.st_mode):
                sys.exit(f'❌ Live {rel} is no longer a regular file during --resume; leaving HEAD and index untouched.')
            wt_mode = '100755' if (wst.st_mode & 0o111) else '100644'
            if wt_mode != exp_mode:
                sys.exit(f'❌ Live {rel} mode ({wt_mode}) differs from HEAD mode ({exp_mode}) during --resume; leaving HEAD and index untouched.')
            if p.read_bytes() != exp_bytes:
                sys.exit(
                    f'❌ Live {rel} changed on disk after recovery swap; preserving your edit untouched and '
                    'leaving HEAD and index at base commit.'
                )

    # B30-01: Build the resumed version-bump commit tree in a private index from the pinned parent
    # and frozen verified bump bytes, advance refs/heads/master atomically, journal original live
    # index entries, and reconcile ONLY unchanged live entries under Git's `index.lock`!
    import tempfile as _tf_rb
    gis_rb = _load_git_index_sync_ns()
    lock_to_rb = gis_rb['parse_git_index_lock_timeout']()
    v_head_mode, v_orig_m, v_orig_o = check_index_matches_worktree(version_file, frozen_ver_bytes, approved_parent=head)
    c_head_mode, c_orig_m, c_orig_o = check_index_matches_worktree(changelog_file, frozen_cl_bytes, approved_parent=head)
    _verify_live_bump_worktree(v_head_mode, c_head_mode)
    _verify_resume_displaced_copies(unlink_if_clean=False)
    opt_removals: list[tuple[str, str, str]] = []
    for opt_rm in ('.build_number', 'scripts/increment_version.sh'):
        if opt_rm in dirty_paths and Path(opt_rm).exists():
            sys.exit(f'❌ Unexpected modification to {opt_rm} during pre-bump --resume; resolve manually.')
        tr_lines = [l for l in git_out('ls-tree', head, '--', opt_rm).splitlines() if l.strip()]
        if tr_lines:
            st_lines = [l for l in git_out('ls-files', '--stage', '--', opt_rm).splitlines() if l.strip()]
            if len(st_lines) == 1:
                sm = st_lines[0].split('\t', 1)[0].split()
                tm = tr_lines[0].split('\t', 1)[0].split()
                if len(sm) < 3 or sm[2] != '0' or sm[0] != tm[0] or sm[1] != tm[2]:
                    sys.exit(f'❌ Staged edit detected on legacy file {opt_rm} during --resume; resolve manually.')
                opt_removals.append((opt_rm, sm[0], sm[1]))
            elif len(st_lines) == 0:
                opt_removals.append((opt_rm, '', ''))
            else:
                sys.exit(f'❌ Unexpected index state for {opt_rm} during --resume; resolve manually.')
    ver_blob = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=frozen_ver_bytes).decode('utf-8').strip()
    cl_blob = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=frozen_cl_bytes).decode('utf-8').strip()
    git_dir_rb = gis_rb['resolve_git_dir']('.')
    tfd_rb, tmp_idx_rb = _tf_rb.mkstemp(prefix='flux-bump-resume-idx-', dir=str(git_dir_rb))
    os.close(tfd_rb)
    bump_marker_rb = Path('build/artifacts/.bump-commit-intent.json')
    commit_msg_rb = f'chore(release): bump version to {cur_ver}'
    sync_entries_rb = {
        version_file: {'orig_idx_mode': v_orig_m, 'orig_idx_oid': v_orig_o, 'new_mode': v_head_mode, 'new_oid': ver_blob},
        changelog_file: {'orig_idx_mode': c_orig_m, 'orig_idx_oid': c_orig_o, 'new_mode': c_head_mode, 'new_oid': cl_blob},
    }
    for opt_rm, om, oo in opt_removals:
        sync_entries_rb[opt_rm] = {'orig_idx_mode': om, 'orig_idx_oid': oo, 'new_mode': '', 'new_oid': ''}
    try:
        os.unlink(tmp_idx_rb)
        iso_env_rb = os.environ.copy()
        iso_env_rb['GIT_INDEX_FILE'] = tmp_idx_rb
        subprocess.run(['git', 'read-tree', head], env=iso_env_rb, check=True)
        subprocess.run(['git', 'update-index', '--cacheinfo', f'{v_head_mode},{ver_blob},{version_file}'], env=iso_env_rb, check=True)
        subprocess.run(['git', 'update-index', '--cacheinfo', f'{c_head_mode},{cl_blob},{changelog_file}'], env=iso_env_rb, check=True)
        for opt_rm, _, _ in opt_removals:
            subprocess.run(['git', 'update-index', '--force-remove', '--', opt_rm], env=iso_env_rb, check=True)
        tree_oid_rb = subprocess.check_output(['git', 'write-tree'], env=iso_env_rb, text=True).strip()
        new_commit_rb = subprocess.check_output(
            ['git', 'commit-tree', tree_oid_rb, '-p', head, '-m', commit_msg_rb],
            env=iso_env_rb, text=True,
        ).strip()
        # Re-verify live files, displaced copies, and live index entries immediately before advancing branch ref!
        _verify_live_bump_worktree(v_head_mode, c_head_mode)
        _verify_resume_displaced_copies(unlink_if_clean=False)
        _, rv_m, rv_o = check_index_matches_worktree(version_file, frozen_ver_bytes, approved_parent=head)
        _, rc_m, rc_o = check_index_matches_worktree(changelog_file, frozen_cl_bytes, approved_parent=head)
        if (rv_m, rv_o) != (v_orig_m, v_orig_o) or (rc_m, rc_o) != (c_orig_m, c_orig_o):
            sys.exit('❌ Concurrent staged index edit detected on .version or CHANGELOG.md right before --resume commit; leaving HEAD and index untouched.')
        bump_marker_rb.parent.mkdir(parents=True, exist_ok=True)
        bmfd, bmtmp = _tf_rb.mkstemp(prefix='.bump-commit-', suffix='.tmp', dir=str(bump_marker_rb.parent))
        try:
            with os.fdopen(bmfd, 'w', encoding='utf-8') as bfh:
                bfh.write(json.dumps({
                    'version': cur_ver,
                    'branch_ref': 'refs/heads/master',
                    'old_head': head,
                    'new_commit': new_commit_rb,
                    'entries': sync_entries_rb,
                }, indent=2, sort_keys=True) + '\n')
                bfh.flush()
                os.fsync(bfh.fileno())
            os.replace(bmtmp, bump_marker_rb)
            _bmdfd = os.open(str(bump_marker_rb.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
            try:
                os.fsync(_bmdfd)
            finally:
                os.close(_bmdfd)
        except BaseException:
            try:
                os.unlink(bmtmp)
            except OSError:
                pass
            raise
        gis_rb['advance_branch_ref_checked']('.', 'refs/heads/master', new_commit_rb, head, commit_msg_rb)
    finally:
        try:
            os.unlink(tmp_idx_rb)
        except OSError:
            pass
    sync_ok_rb, _ = gis_rb['sync_git_index_entries_atomically'](
        '.',
        sync_entries_rb,
        lock_timeout=lock_to_rb,
        marker_hint=bump_marker_rb,
        expected_branch_ref='refs/heads/master',
        expected_head_oid=new_commit_rb,
    )
    if not sync_ok_rb:
        sys.exit(
            f'❌ Committed resumed version bump at {new_commit_rb[:12]}, but timed out waiting for Git index lock; '
            f'retaining {bump_marker_rb} for retry.'
        )
    reconciled_rb, stale_rb = gis_rb['verify_live_index_reconciled']('.', sync_entries_rb)
    if not reconciled_rb:
        sys.exit(
            f'❌ Live Git index still holds stale pre-commit entry {stale_rb!r}; retaining {bump_marker_rb}.'
        )
    bump_marker_rb.unlink(missing_ok=True)
    for opt_rm, _, _ in opt_removals:
        Path(opt_rm).unlink(missing_ok=True)
    _verify_resume_displaced_copies(unlink_if_clean=True)
    for k in ('staged_version_path', 'staged_changelog_path'):
        sp = str(intent.get(k) or '')
        if sp:
            Path(sp).unlink(missing_ok=True)
    sys.stderr.write(f'ℹ️  Reconciled verified pre-commit version bump for v{cur_ver}.\n')
    raise SystemExit(0)

# Case 2: Verified pre-commit MacPorts Portfile update matching tag derivation, tarball, and receipt
# OR an interrupted MacPorts export intent left by a hard stop after Portfile swap / tarball replace (B17-10).
if dirty_paths == {'macports/Portfile'}:
    tag = f'v{cur_ver}'
    tag_proc = subprocess.run(['git', 'rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}'], capture_output=True, text=True)
    receipt_path = Path(f'build/artifacts/.portfile-verified-v{cur_ver}.sha256')
    export_intent_path = Path(f'build/artifacts/.portfile-export-intent-v{cur_ver}.json')
    tarball_path = Path(f'build/artifacts/FluxMarkdown-{cur_ver}-macports-source.tar.gz')
    prep_path = Path(f'build/artifacts/prep-v{cur_ver}.json')
    if tag_proc.returncode == 0 and prep_path.is_file() and ((receipt_path.is_file() and tarball_path.is_file()) or export_intent_path.is_file()):
        tag_commit = tag_proc.stdout.strip()
        prep = json.loads(prep_path.read_text(encoding='utf-8'))
        if prep.get('commit') != tag_commit or prep.get('version') != cur_ver:
            sys.exit('❌ Prep metadata mismatch during Portfile --resume; resolve manually.')
        # Validate post-tag history up to HEAD before committing Portfile.
        subprocess.run(['python3', 'scripts/release-manifest.py', 'verify-history', '--prep-only', tag_commit, head], check=True)
        pf_bytes = Path('macports/Portfile').read_bytes()
        actual_sha = hashlib.sha256(pf_bytes).hexdigest()
        check_index_matches_worktree('macports/Portfile', pf_bytes)

        import importlib.util, tempfile
        spec = importlib.util.spec_from_file_location('release_manifest_mod', Path('scripts/release-manifest.py'))
        rm_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rm_mod)

        def write_receipt_atomic(path: Path, sha_hex: str) -> None:
            path.parent.mkdir(parents=True, exist_ok=True)
            rfd, rtmp = tempfile.mkstemp(prefix='.pf-sha.', suffix='.tmp', dir=str(path.parent))
            try:
                with os.fdopen(rfd, 'w', encoding='utf-8') as rh:
                    rh.write(sha_hex + '\n')
                    rh.flush()
                    os.fsync(rh.fileno())
                os.replace(rtmp, path)
                _rdfd = os.open(str(path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
                try:
                    os.fsync(_rdfd)
                finally:
                    os.close(_rdfd)
            except BaseException:
                try:
                    os.unlink(rtmp)
                except OSError:
                    pass
                raise

        expected_sha = ''
        if export_intent_path.is_file():
            try:
                exp_intent = json.loads(export_intent_path.read_text(encoding='utf-8'))
            except Exception as exc:
                sys.exit(f'❌ Unreadable MacPorts export intent {export_intent_path}: {exc}')
            if not isinstance(exp_intent, dict) or exp_intent.get('version') != cur_ver:
                sys.exit(f'❌ MacPorts export intent {export_intent_path} does not match v{cur_ver}; resolve manually.')
            rendered_sha = str(exp_intent.get('rendered_portfile_sha256') or '')
            if not re.fullmatch(r'[0-9a-f]{64}', rendered_sha) or actual_sha != rendered_sha:
                sys.exit('❌ Working macports/Portfile differs from recorded MacPorts export intent; preserving edits and aborting --resume.')
            # B18-14 & B26-17: Verify the displaced Portfile exists, is readable, and matches the recorded
            # original_portfile_sha256 (and dev:ino if recorded) across EITHER its original displaced
            # path OR its journaled quarantine path (if an earlier resume crashed during cleanup!)
            # BEFORE installing any tarball or deleting displaced files/intent!
            orig_pf_sha = str(exp_intent.get('original_portfile_sha256') or '')
            displaced_pf_raw = str(exp_intent.get('displaced_portfile_path') or '')
            cleanup_phase_rec = str(exp_intent.get('cleanup_phase') or '')
            cleanup_qmap_rec = exp_intent.get('cleanup_quarantine_paths') if isinstance(exp_intent.get('cleanup_quarantine_paths'), dict) else {}
            retired_keys: set[str] = {
                k for k in (exp_intent.get('cleanup_retired_keys') or []) if isinstance(k, str)
            }
            if not re.fullmatch(r'[0-9a-f]{64}', orig_pf_sha) or not displaced_pf_raw:
                sys.exit(
                    f'❌ MacPorts export intent {export_intent_path} is missing original Portfile verification metadata; '
                    'preserving displaced files and intent for manual reconciliation.'
                )
            displaced_pf_candidates = [Path(displaced_pf_raw)]
            q_displaced_raw = cleanup_qmap_rec.get('displaced_portfile_path')
            if isinstance(q_displaced_raw, str) and q_displaced_raw.strip():
                displaced_pf_candidates.append(Path(q_displaced_raw))
            displaced_pf_p = next((p for p in displaced_pf_candidates if p.is_file() and not p.is_symlink()), None)
            # If a prior resume ALREADY entered cleanup_phase=='retiring' (or durably retired
            # displaced_portfile_path) AND receipt + tarball are durable and verified, the displaced
            # proof may already have been unlinked!
            receipt_already_matches = (
                receipt_path.is_file()
                and not receipt_path.is_symlink()
                and receipt_path.read_text(encoding='utf-8', errors='replace').strip() == actual_sha
            )
            if displaced_pf_p is None:
                if not ((cleanup_phase_rec == 'retiring' or 'displaced_portfile_path' in retired_keys) and receipt_already_matches):
                    sys.exit(
                        f'❌ Displaced Portfile {displaced_pf_candidates[0]} recorded by {export_intent_path} is missing or unreadable; '
                        'preserving intent and tarball untouched for manual reconciliation.'
                    )
                retired_keys.add('displaced_portfile_path')
            else:
                try:
                    displaced_st = os.lstat(displaced_pf_p)
                    displaced_bytes = displaced_pf_p.read_bytes()
                except OSError as exc:
                    sys.exit(
                        f'❌ Could not read displaced Portfile {displaced_pf_p} ({exc}); '
                        f'preserving {displaced_pf_p} and {export_intent_path} untouched.'
                    )
                recorded_orig_id = str(exp_intent.get('original_portfile_dev_ino') or '')
                actual_displaced_id = f'{displaced_st.st_dev}:{displaced_st.st_ino}'
                actual_displaced_sha = hashlib.sha256(displaced_bytes).hexdigest()
                if actual_displaced_sha != orig_pf_sha or (recorded_orig_id and actual_displaced_id != recorded_orig_id):
                    sys.exit(
                        f'❌ Displaced Portfile {displaced_pf_p} diverged from recorded original '
                        f'(sha256={actual_displaced_sha[:12]} expected {orig_pf_sha[:12]}, '
                        f'id={actual_displaced_id} expected {recorded_orig_id or "unrecorded"}); '
                        f'preserving displaced edits at {displaced_pf_p} and intent at {export_intent_path} untouched.'
                    )
            staged_tar_sha = str(exp_intent.get('staged_tarball_sha256') or '')
            staged_tar_raw = str(exp_intent.get('staged_tarball_path') or '')
            staged_tar_p = Path(staged_tar_raw) if staged_tar_raw else None
            # B23-16: Read the candidate tarball bytes ONCE, validate immutable bytes against
            # staged_tar_sha and derived Portfile, install validated immutable bytes into a temp
            # file beside tarball_path and atomically replace, then re-verify final tarball_path
            # SHA-256 against staged_tar_sha BEFORE writing receipt, retiring intent/evidence, or committing!
            tar_bytes = None
            need_install_tar = False
            if tarball_path.is_file() and not tarball_path.is_symlink():
                cand_final = tarball_path.read_bytes()
                if hashlib.sha256(cand_final).hexdigest() == staged_tar_sha:
                    tar_bytes = cand_final
            if tar_bytes is None and staged_tar_p is not None and staged_tar_p.is_file() and not staged_tar_p.is_symlink():
                cand_staged = staged_tar_p.read_bytes()
                if hashlib.sha256(cand_staged).hexdigest() == staged_tar_sha:
                    tar_bytes = cand_staged
                    need_install_tar = True
            if tar_bytes is None:
                sys.exit('❌ Neither final nor staged MacPorts tarball matches interrupted export intent; resolve manually.')
            exp_sha256 = hashlib.sha256(tar_bytes).hexdigest()
            exp_size = len(tar_bytes)
            exp_rmd160 = rm_mod.compute_rmd160(tar_bytes)
            derived_bytes = rm_mod.derive_expected_portfile_bytes(tag_commit, cur_ver, exp_rmd160, exp_sha256, exp_size)
            if derived_bytes != pf_bytes:
                sys.exit('❌ Working macports/Portfile does not match independently derived Portfile bytes from tag + tarball; preserving edits and aborting --resume.')
            # Optional deterministic test hook between derivation and installation (B23-16).
            if os.environ.get('FLUX_TEST_MACPORTS_RESUME_READY_FILE'):
                Path(os.environ['FLUX_TEST_MACPORTS_RESUME_READY_FILE']).write_text('ready\n', encoding='utf-8')
            if os.environ.get('FLUX_TEST_MACPORTS_RESUME_RELEASE_FILE'):
                import time as _t_res
                _dl_res = _t_res.monotonic() + 10.0
                while _t_res.monotonic() < _dl_res and not Path(os.environ['FLUX_TEST_MACPORTS_RESUME_RELEASE_FILE']).exists():
                    _t_res.sleep(0.02)

            # R62 RC-F06: Require HEAD to still match the originally verified parent BEFORE installing
            # the tarball, writing the receipt, or retiring any cleanup evidence!
            def _require_pinned_portfile_head(stage_label: str) -> None:
                cur_h = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], text=True).strip()
                cur_sym = subprocess.run(['git', 'symbolic-ref', '-q', 'HEAD'], capture_output=True, text=True).stdout.strip()
                if cur_h != head or cur_sym != 'refs/heads/master':
                    sys.exit(
                        f'❌ Local HEAD ({cur_h[:12]}, symref={cur_sym!r}) moved away from validated parent '
                        f'({head[:12]}) before {stage_label}; preserving release evidence and leaving master untouched.'
                    )

            _require_pinned_portfile_head('MacPorts tarball installation')
            if need_install_tar:
                # B25-14: Verify staged file on disk STILL matches staged_tar_sha, then install
                # using exclusive RENAME_EXCL (when originally absent) or atomic RENAME_SWAP with
                # displaced-occupant verification (when pre-existing) so a concurrent tarball
                # created or modified during the barrier is NEVER overwritten!
                if not staged_tar_p.is_file() or staged_tar_p.is_symlink() or hashlib.sha256(staged_tar_p.read_bytes()).hexdigest() != staged_tar_sha:
                    sys.exit('❌ Staged MacPorts tarball changed between derivation and installation; preserving intent and recovery copies untouched.')
                import ctypes as _ct_mp
                _libc_mp = _ct_mp.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
                _libc_mp.renameatx_np.argtypes = [_ct_mp.c_int, _ct_mp.c_char_p, _ct_mp.c_int, _ct_mp.c_char_p, _ct_mp.c_uint]
                _libc_mp.renameatx_np.restype = _ct_mp.c_int
                def _mp_swap(a: str, b: str) -> bool:
                    return _libc_mp.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 0x00000002) == 0
                def _mp_excl(a: str, b: str) -> bool:
                    return _libc_mp.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 0x00000004) == 0
                def _mp_fsync_dir(dir_path: Path) -> None:
                    dfd_mp = os.open(str(dir_path), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
                    try:
                        os.fsync(dfd_mp)
                    finally:
                        os.close(dfd_mp)

                had_existing_rec = exp_intent.get('had_existing_tar')
                orig_tar_sha_rec = str(exp_intent.get('original_tarball_sha256') or '')
                orig_tar_id_rec = str(exp_intent.get('original_tarball_dev_ino') or '')
                tarball_path.parent.mkdir(parents=True, exist_ok=True)
                tfd, ttmp = tempfile.mkstemp(prefix='.mp-resume-tar.', suffix='.tmp', dir=str(tarball_path.parent))
                preserve_ttmp = False
                try:
                    with os.fdopen(tfd, 'wb') as tfh:
                        tfh.write(tar_bytes)
                        tfh.flush()
                        os.fsync(tfh.fileno())
                    if had_existing_rec is False or not os.path.lexists(tarball_path):
                        if not _mp_excl(ttmp, str(tarball_path)):
                            sys.exit(
                                f'❌ Unexpected tarball occupant exists at {tarball_path} during --resume '
                                '(expected absent destination); preserving occupant and export intent untouched.'
                            )
                        ttmp = None
                        _mp_fsync_dir(tarball_path.parent)
                    else:
                        if os.path.islink(tarball_path) or os.path.isdir(tarball_path):
                            sys.exit(f'❌ Refusing --resume tarball replace over symlink/directory {tarball_path}.')
                        if not re.fullmatch(r'[0-9a-f]{64}', orig_tar_sha_rec):
                            sys.exit(
                                f'❌ Existing destination {tarball_path} cannot be verified because export intent lacks '
                                'original_tarball_sha256; preserving destination and intent untouched.'
                            )
                        if not _mp_swap(ttmp, str(tarball_path)):
                            sys.exit(f'❌ Atomic RENAME_SWAP failed for {tarball_path} during --resume.')
                        # B26-04: Immediately preserve displaced `ttmp` BEFORE any fallible lstat/read!
                        preserve_ttmp = True
                        placed_resume_id = None
                        try:
                            pl_st = os.lstat(tarball_path)
                            placed_resume_id = f'{pl_st.st_dev}:{pl_st.st_ino}'
                        except OSError:
                            placed_resume_id = None
                        disp_st = os.lstat(ttmp)
                        disp_id = f'{disp_st.st_dev}:{disp_st.st_ino}'
                        disp_sha = hashlib.sha256(Path(ttmp).read_bytes()).hexdigest()
                        if disp_sha != orig_tar_sha_rec or (orig_tar_id_rec and disp_id != orig_tar_id_rec):
                            live_ok = False
                            try:
                                l_st = os.lstat(tarball_path)
                                live_ok = (
                                    placed_resume_id is not None
                                    and f'{l_st.st_dev}:{l_st.st_ino}' == placed_resume_id
                                    and hashlib.sha256(tarball_path.read_bytes()).hexdigest() == staged_tar_sha
                                )
                            except OSError:
                                live_ok = False
                            if not live_ok or not _mp_swap(ttmp, str(tarball_path)):
                                ttmp_keep = ttmp
                                ttmp = None
                                sys.exit(
                                    f'❌ Concurrent tarball detected at {tarball_path} during --resume and safe reverse-swap failed; '
                                    f'preserved concurrent tarball untouched at {ttmp_keep} and kept intent.'
                                )
                            _mp_fsync_dir(tarball_path.parent)
                            preserve_ttmp = False
                            sys.exit(
                                f'❌ Concurrent tarball replacement detected at {tarball_path} during --resume '
                                f'(sha={disp_sha[:12]} expected {orig_tar_sha_rec[:12]}); restored concurrent file and kept intent.'
                            )
                        _mp_fsync_dir(tarball_path.parent)
                        preserve_ttmp = False
                        try:
                            os.unlink(ttmp)
                        except OSError:
                            pass
                        ttmp = None
                except BaseException:
                    if ttmp is not None and not preserve_ttmp:
                        try:
                            os.unlink(ttmp)
                        except OSError:
                            pass
                    raise
            if not tarball_path.is_file() or tarball_path.is_symlink() or hashlib.sha256(tarball_path.read_bytes()).hexdigest() != staged_tar_sha:
                sys.exit('❌ Final installed MacPorts tarball failed post-install SHA-256 verification; preserving intent and recovery copies untouched.')
            _require_pinned_portfile_head('MacPorts cleanup and commit')
            write_receipt_atomic(receipt_path, actual_sha)
            # B25-15, B26-16, B26-17: Persist cleanup_phase + planned quarantine paths in
            # export_intent_path BEFORE moving any file into quarantine! Recognize EITHER the new
            # staged SHA-256 OR (after an interrupted RENAME_SWAP exchange) the exact original
            # (dev:ino, sha256) at staged_tarball_path! Reconcile both original and journaled
            # quarantine paths on restart!
            import ctypes as _ct_q
            _libc_q = _ct_q.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
            _libc_q.renameatx_np.argtypes = [_ct_q.c_int, _ct_q.c_char_p, _ct_q.c_int, _ct_q.c_char_p, _ct_q.c_uint]
            _libc_q.renameatx_np.restype = _ct_q.c_int
            def _q_excl(src: str, dst: str) -> bool:
                return _libc_q.renameatx_np(-2, os.fsencode(src), -2, os.fsencode(dst), 0x00000004) == 0

            def _persist_export_intent(updated_dict: dict) -> None:
                ifd_u, itmp_u = tempfile.mkstemp(prefix='.pf-intent-upd.', suffix='.tmp', dir=str(export_intent_path.parent))
                try:
                    with os.fdopen(ifd_u, 'w', encoding='utf-8') as ih_u:
                        ih_u.write(json.dumps(updated_dict, indent=2, sort_keys=True) + '\n')
                        ih_u.flush()
                        os.fsync(ih_u.fileno())
                    os.replace(itmp_u, export_intent_path)
                    _idfd = os.open(str(export_intent_path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
                    try:
                        os.fsync(_idfd)
                    finally:
                        os.close(_idfd)
                except BaseException:
                    try:
                        os.unlink(itmp_u)
                    except OSError:
                        pass
                    raise

            orig_tar_sha_for_clean = str(exp_intent.get('original_tarball_sha256') or '')
            orig_tar_id_for_clean = str(exp_intent.get('original_tarball_dev_ino') or '')
            had_existing_for_clean = (exp_intent.get('had_existing_tar') is True)
            cleanup_specs = [
                ('displaced_portfile_path', [(str(exp_intent.get('original_portfile_sha256') or ''), str(exp_intent.get('original_portfile_dev_ino') or ''))]),
                ('tarball_backup_path', [(str(exp_intent.get('tarball_backup_sha256') or orig_tar_sha_for_clean), '')]),
                ('staged_tarball_path', (
                    [(staged_tar_sha, ''), (orig_tar_sha_for_clean, orig_tar_id_for_clean)]
                    if had_existing_for_clean and re.fullmatch(r'[0-9a-f]{64}', orig_tar_sha_for_clean)
                    else [(staged_tar_sha, '')]
                )),
            ]

            planned_q_paths: dict[str, str] = dict(cleanup_qmap_rec)
            active_cleanup_items: list[tuple[str, Path, Path, Path, list[tuple[str, str]]]] = []
            ambiguous_entries: list[dict[str, str]] = []
            for cleanup_key, acceptable_identities in cleanup_specs:
                cp_raw = str(exp_intent.get(cleanup_key) or '')
                if not cp_raw:
                    continue
                cp_path = Path(cp_raw)
                existing_q_raw = planned_q_paths.get(cleanup_key)
                existing_q_file = Path(existing_q_raw) if isinstance(existing_q_raw, str) and existing_q_raw.strip() else None
                if existing_q_file is not None and os.path.lexists(existing_q_file):
                    active_cleanup_items.append((cleanup_key, cp_path, existing_q_file.parent, existing_q_file, acceptable_identities))
                    continue
                if not os.path.lexists(cp_path):
                    continue
                try:
                    if cp_path.resolve() == tarball_path.resolve():
                        continue
                except OSError:
                    pass
                if os.path.islink(cp_path) or os.path.isdir(cp_path):
                    ambiguous_entries.append({'key': cleanup_key, 'path': str(cp_path), 'reason': 'symlink-or-directory'})
                    continue
                if existing_q_file is not None and existing_q_file.parent.is_dir():
                    q_dir = existing_q_file.parent
                    q_file = existing_q_file
                else:
                    q_dir = Path(tempfile.mkdtemp(prefix='.mp-quarantine.', dir=str(cp_path.parent)))
                    q_file = q_dir / cp_path.name
                planned_q_paths[cleanup_key] = str(q_file)
                active_cleanup_items.append((cleanup_key, cp_path, q_dir, q_file, acceptable_identities))

            if active_cleanup_items and not ambiguous_entries:
                # R62 RC-F07: Keep cleanup_phase monotonic — NEVER downgrade 'retiring' back to
                # 'quarantining' when resuming remaining archive cleanup after displaced_portfile_path
                # was already retired!
                if exp_intent.get('cleanup_phase') != 'retiring':
                    exp_intent['cleanup_phase'] = 'quarantining'
                exp_intent['cleanup_quarantine_paths'] = planned_q_paths
                exp_intent['cleanup_retired_keys'] = sorted(retired_keys)
                _persist_export_intent(exp_intent)

            quarantined_verified: list[tuple[str, Path, Path, Path, list[tuple[str, str]]]] = []
            for cleanup_key, cp_path, q_dir, q_file, acceptable_identities in active_cleanup_items:
                if not os.path.lexists(q_file):
                    if not os.path.lexists(cp_path):
                        try:
                            q_dir.rmdir()
                        except OSError:
                            pass
                        continue
                    if not _q_excl(str(cp_path), str(q_file)):
                        try:
                            q_dir.rmdir()
                        except OSError:
                            pass
                        if os.path.lexists(cp_path):
                            ambiguous_entries.append({'key': cleanup_key, 'path': str(cp_path), 'reason': 'quarantine-move-failed'})
                        continue
                    if cleanup_key == 'displaced_portfile_path' and os.environ.get('FLUX_TEST_MACPORTS_RESUME_EXIT_AFTER_FIRST_QUARANTINE_MOVE') == '1':
                        os._exit(137)
                if os.path.islink(q_file) or os.path.isdir(q_file):
                    ambiguous_entries.append({'key': cleanup_key, 'path': str(q_file), 'reason': 'symlink-or-directory'})
                    continue
                try:
                    q_st = os.lstat(q_file)
                    q_id = f'{q_st.st_dev}:{q_st.st_ino}'
                    q_sha = hashlib.sha256(q_file.read_bytes()).hexdigest()
                except OSError as q_err:
                    _q_excl(str(q_file), str(cp_path))
                    try:
                        q_dir.rmdir()
                    except OSError:
                        pass
                    ambiguous_entries.append({'key': cleanup_key, 'path': str(cp_path), 'reason': f'unreadable:{q_err}'})
                    continue
                matched_any = False
                for exp_c_sha, exp_c_id in acceptable_identities:
                    id_ok = (not exp_c_id) or (q_id == exp_c_id)
                    sha_ok = bool(re.fullmatch(r'[0-9a-f]{64}', exp_c_sha)) and (q_sha == exp_c_sha)
                    if sha_ok and id_ok:
                        matched_any = True
                        break
                if not matched_any:
                    restored_to = str(cp_path)
                    if _q_excl(str(q_file), str(cp_path)):
                        try:
                            q_dir.rmdir()
                        except OSError:
                            pass
                    else:
                        restored_to = str(q_file)
                    ambiguous_entries.append({
                        'key': cleanup_key,
                        'path': str(cp_path),
                        'preserved_at': restored_to,
                        'observed_sha256': q_sha,
                        'expected_sha256': acceptable_identities[0][0],
                    })
                else:
                    quarantined_verified.append((cleanup_key, cp_path, q_dir, q_file, acceptable_identities))

            def _record_ambiguous_cleanup_and_exit(mismatches: list[dict[str, str]]) -> None:
                exp_intent['cleanup_phase'] = 'ambiguous'
                exp_intent['cleanup_quarantine_paths'] = planned_q_paths
                exp_intent['cleanup_retired_keys'] = sorted(retired_keys)
                _persist_export_intent(exp_intent)
                amb_path = Path(f'build/artifacts/.portfile-cleanup-ambiguous-v{cur_ver}.json')
                amb_path.parent.mkdir(parents=True, exist_ok=True)
                afd, atmp = tempfile.mkstemp(prefix='.mp-amb-clean.', suffix='.tmp', dir=str(amb_path.parent))
                try:
                    with os.fdopen(afd, 'w', encoding='utf-8') as afh:
                        afh.write(json.dumps({
                            'version': cur_ver,
                            'intent_path': str(export_intent_path),
                            'mismatches': mismatches,
                        }, indent=2, sort_keys=True) + '\n')
                        afh.flush()
                        os.fsync(afh.fileno())
                    os.replace(atmp, amb_path)
                    _adfd = os.open(str(amb_path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
                    try:
                        os.fsync(_adfd)
                    finally:
                        os.close(_adfd)
                except BaseException:
                    try:
                        os.unlink(atmp)
                    except OSError:
                        pass
                    raise
                sys.exit(
                    f'❌ Ambiguous MacPorts recovery cleanup: replaced/unrecognized file(s) preserved untouched '
                    f'(details: {amb_path}, mismatches={mismatches!r}); retaining export intent {export_intent_path}.'
                )

            if ambiguous_entries:
                # Restore any verified quarantined files back before failing closed so intent stays resumable!
                for _ck, orig_p, q_dir, q_file, _acc in quarantined_verified:
                    if _q_excl(str(q_file), str(orig_p)):
                        try:
                            q_dir.rmdir()
                        except OSError:
                            pass
                _record_ambiguous_cleanup_and_exit(ambiguous_entries)

            # B26-17, R62 RC-F02 & R62 RC-F07: Record cleanup_phase='retiring' BEFORE unlinking
            # verified quarantined files, REVALIDATE each file's exact (dev:ino, sha256) immediately
            # before unlink so an edit saved during the retiring write is preserved untouched with its
            # journal mapping, record per-file retirement progress monotonically, and retire
            # export_intent_path LAST once recovery no longer depends on any volatile path!
            _require_pinned_portfile_head('MacPorts cleanup retirement')
            exp_intent['cleanup_phase'] = 'retiring'
            exp_intent['cleanup_quarantine_paths'] = planned_q_paths
            exp_intent['cleanup_retired_keys'] = sorted(retired_keys)
            _persist_export_intent(exp_intent)
            late_mismatches: list[dict[str, str]] = []
            for cleanup_key, orig_p, q_dir, q_file, acceptable_identities in quarantined_verified:
                if not os.path.lexists(q_file):
                    if cleanup_key in retired_keys:
                        continue
                    late_mismatches.append({
                        'key': cleanup_key,
                        'path': str(orig_p),
                        'preserved_at': str(q_file),
                        'reason': 'quarantined-file-disappeared-before-unlink',
                    })
                    continue
                if os.path.islink(q_file) or os.path.isdir(q_file):
                    late_mismatches.append({
                        'key': cleanup_key,
                        'path': str(orig_p),
                        'preserved_at': str(q_file),
                        'reason': 'symlink-or-directory-before-unlink',
                    })
                    continue
                try:
                    rq_st = os.lstat(q_file)
                    rq_id = f'{rq_st.st_dev}:{rq_st.st_ino}'
                    rq_sha = hashlib.sha256(q_file.read_bytes()).hexdigest()
                except OSError as rq_err:
                    late_mismatches.append({
                        'key': cleanup_key,
                        'path': str(orig_p),
                        'preserved_at': str(q_file),
                        'reason': f'unreadable-before-unlink:{rq_err}',
                    })
                    continue
                rq_matched = False
                for exp_c_sha, exp_c_id in acceptable_identities:
                    id_ok = (not exp_c_id) or (rq_id == exp_c_id)
                    sha_ok = bool(re.fullmatch(r'[0-9a-f]{64}', exp_c_sha)) and (rq_sha == exp_c_sha)
                    if sha_ok and id_ok:
                        rq_matched = True
                        break
                if not rq_matched:
                    late_mismatches.append({
                        'key': cleanup_key,
                        'path': str(orig_p),
                        'preserved_at': str(q_file),
                        'observed_sha256': rq_sha,
                        'expected_sha256': acceptable_identities[0][0],
                        'reason': 'modified-after-retiring-persist',
                    })
                    continue
                q_file.unlink(missing_ok=True)
                try:
                    q_dir.rmdir()
                except OSError:
                    pass
                retired_keys.add(cleanup_key)
                exp_intent['cleanup_retired_keys'] = sorted(retired_keys)
                _persist_export_intent(exp_intent)
                if cleanup_key == 'displaced_portfile_path' and os.environ.get('FLUX_TEST_MACPORTS_RESUME_EXIT_AFTER_DISPLACED_UNLINK') == '1':
                    os._exit(137)
            if late_mismatches:
                _record_ambiguous_cleanup_and_exit(late_mismatches)
            if os.environ.get('FLUX_TEST_MACPORTS_RESUME_FAIL_INTENT_UNLINK') == '1':
                raise OSError('injected MacPorts resume intent unlink failure')
            export_intent_path.unlink(missing_ok=True)
            if os.environ.get('FLUX_TEST_MACPORTS_RESUME_EXIT_AFTER_INTENT_UNLINK') == '1':
                os._exit(137)
            expected_sha = actual_sha
            sys.stderr.write(f'ℹ️  Reconciled interrupted MacPorts export state for {tag}.\n')
        else:
            expected_sha = receipt_path.read_text(encoding='utf-8').strip()
            if not re.fullmatch(r'[0-9a-f]{64}', expected_sha) or actual_sha != expected_sha:
                sys.exit('❌ Working macports/Portfile differs from verified exporter receipt; preserving edits and aborting --resume.')
            tar_bytes = tarball_path.read_bytes()
            exp_sha256 = hashlib.sha256(tar_bytes).hexdigest()
            exp_size = len(tar_bytes)
            exp_rmd160 = rm_mod.compute_rmd160(tar_bytes)
            derived_bytes = rm_mod.derive_expected_portfile_bytes(tag_commit, cur_ver, exp_rmd160, exp_sha256, exp_size)
            if derived_bytes != pf_bytes:
                sys.exit('❌ Working macports/Portfile does not match independently derived Portfile bytes from tag + tarball; preserving edits and aborting --resume.')

        # B25-16 & R62 RC-F06: Verify pinned parent + full stage-0 entry immediately at commit time
        # and commit verified bytes through an isolated index, reconciling the real index only if unchanged!
        new_head = commit_verified_file_isolated(
            'macports/Portfile',
            pf_bytes,
            f'chore(macports): update Portfile checksums for {tag}',
            approved_parent=head,
        )
        subprocess.run(['python3', 'scripts/release-manifest.py', 'verify-history', '--prep-only', tag_commit, new_head], check=True)
        subprocess.run(['python3', 'scripts/release-manifest.py', 'verify-portfile-blob', new_head, cur_ver, expected_sha, tag_commit], check=True)
        sys.stderr.write(f'ℹ️  Reconciled verified pre-commit macports/Portfile update for {tag}.\n')
        raise SystemExit(0)

sys.exit('Commit tracked changes before release preparation')
PY_RESUME_PRECOMMIT
fi

# B35-20: Capture git preflight inspections in status-checked assignments so a failed or killed
# git subprocess with empty stdout can NEVER pass the dirty-tree or shallow-repository gate!
PREFLIGHT_TRACKED_STATUS=""
if ! PREFLIGHT_TRACKED_STATUS=$(git status --porcelain --untracked-files=no); then
    echo "❌ Error: git status failed during release preflight." >&2
    exit 1
fi
if [ -n "$PREFLIGHT_TRACKED_STATUS" ]; then
    echo "Commit tracked changes before release preparation" >&2
    exit 1
fi
IS_SHALLOW_REPO=""
if ! IS_SHALLOW_REPO=$(git rev-parse --is-shallow-repository); then
    echo "❌ Error: git rev-parse --is-shallow-repository failed during release preflight." >&2
    exit 1
fi
if [ "$IS_SHALLOW_REPO" != "false" ]; then
    echo "❌ Error: Shallow or unverified clone detected (is-shallow-repository='$IS_SHALLOW_REPO'). Fetch full git history before preparing a release so Sparkle build numbers remain monotonic." >&2
    exit 1
fi

if [ ! -f "$VERSION_FILE" ]; then
    echo "1.0.0" > "$VERSION_FILE"
fi

CURRENT_FULL_VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
# B31-49: Reject leading zeros upfront (e.g. 1.010.973 / 1.08.973) AND use base-10 arithmetic so
# Bash never interprets decimal components as octal!
if ! [[ "$CURRENT_FULL_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "❌ Error: Invalid version format in $VERSION_FILE: '$CURRENT_FULL_VERSION' (expected canonical X.Y.Z without leading zeros)" >&2
    exit 1
fi
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
prev_build="${BASH_REMATCH[3]}"

# Pin the exact release base commit ONCE before counting commits or extracting notes so any
# concurrent local source commit landing before `git commit` is caught and rejected (B10-03).
BASE_COMMIT=$(git rev-parse --verify HEAD)

# R62 RC-F21: Skip version-bump arithmetic & banner when resuming so `--resume` reports only the
# locked version being resumed rather than announcing a phantom patch bump!
if $RESUME; then
    NEW_FULL_VERSION="$CURRENT_FULL_VERSION"
    echo "🔁 Resuming Release Preparation: v$NEW_FULL_VERSION"
else
    COMMIT_COUNT=$(git rev-list --count "$BASE_COMMIT")
    if ! [[ "$COMMIT_COUNT" =~ ^[0-9]+$ ]]; then
        echo "❌ Error: Invalid git commit count: '$COMMIT_COUNT'" >&2
        exit 1
    fi

    if [[ "$BUMP_TYPE" == "major" ]]; then
        major=$((10#$major + 1))
        minor=0
        build=$((10#$COMMIT_COUNT))
        echo "🚀 Bumping Major Version: $CURRENT_FULL_VERSION -> $major.$minor.$build (aligned with commit #$COMMIT_COUNT)"
    elif [[ "$BUMP_TYPE" == "minor" ]]; then
        minor=$((10#$minor + 1))
        build=$((10#$COMMIT_COUNT))
        echo "🚀 Bumping Minor Version: $CURRENT_FULL_VERSION -> $major.$minor.$build (aligned with commit #$COMMIT_COUNT)"
    elif [[ "$BUMP_TYPE" == "patch" ]]; then
        build=$((10#$COMMIT_COUNT))
        echo "🚀 Patch Version: $CURRENT_FULL_VERSION -> $major.$minor.$build (aligned with commit #$COMMIT_COUNT)"
    fi

    NEW_FULL_VERSION="$major.$minor.$build"
fi

check_remote_release_not_published() {
    local tag="$1"
    local gh_out gh_err err_file rc=0
    verify_github_repo_access
    err_file=$(mktemp)
    gh_out=$(gh release view "$tag" --repo "$TARGET_REPO" --json databaseId,isDraft,assets 2>"$err_file") || rc=$?
    gh_err=$(cat "$err_file")
    rm -f "$err_file"
    if [ "$rc" -eq 0 ]; then
        python3 - "$tag" "$gh_out" <<'PY'
import json, sys
tag, raw = sys.argv[1], sys.argv[2]
data = json.loads(raw)
if not data.get("isDraft", False):
    sys.exit(f"❌ Refusing to re-prepare already published release {tag}. Use scripts/publish-release.sh or metadata correction only.")
if data.get("assets"):
    sys.exit(f"❌ Refusing to re-prepare {tag}: draft release already has uploaded assets. Use scripts/publish-release.sh to verify/resume.")
PY
    elif is_definitive_gh_release_not_found "$gh_err"; then
        return 0
    else
        echo "❌ Error: Failed to verify GitHub release state for $tag on $TARGET_REPO: $gh_err" >&2
        exit 1
    fi
}

# Unified guard for both fresh and resumed preparation (B9-08, B10-08, B11-11, B12-13, B13-15):
# Treats build/artifacts/release-manifest.json as an independent candidate alongside versioned
# manifests, deduplicates identical bytes, and refuses overwriting ANY unpublished release evidence
# without a verified completion checkpoint for those exact manifest bytes.
guard_unpublished_manifests() {
    local new_ver="$1"
    local allow_same_version_prep="${2:-false}"
    python3 - "$new_ver" "$allow_same_version_prep" <<'PY_UNPUB_GUARD'
import hashlib, json, os, re, sys
from pathlib import Path

new_ver = sys.argv[1]
allow_same_version_prep = (sys.argv[2].strip().lower() == "true")
art_dir = Path("build/artifacts")
if not art_dir.is_dir():
    raise SystemExit(0)

same_mf = art_dir / f"release-manifest-v{new_ver}.json"
if same_mf.exists() or same_mf.is_symlink():
    sys.exit(
        f"❌ Refusing preparation for v{new_ver}: versioned manifest {same_mf} already exists. "
        f"Preserve or explicitly archive prior release evidence before preparing v{new_ver}."
    )

candidates = []
for mf in sorted(art_dir.glob("release-manifest-v*.json")):
    if re.fullmatch(r"release-manifest-v(\d+\.\d+\.\d+)\.json", mf.name):
        candidates.append(mf)
latest_mf = art_dir / "release-manifest.json"
if latest_mf.exists() or latest_mf.is_symlink():
    candidates.append(latest_mf)

seen_identities = set()
for mf in candidates:
    if mf.is_symlink() or not mf.is_file():
        sys.exit(f"❌ Refusing preparation for v{new_ver}: invalid release manifest entry {mf}.")
    try:
        raw_bytes = mf.read_bytes()
        data = json.loads(raw_bytes.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("manifest root is not a JSON object")
    except Exception as exc:
        sys.exit(f"❌ Refusing preparation for v{new_ver}: {mf} is unreadable ({exc}).")

    m = re.fullmatch(r"release-manifest-v(\d+\.\d+\.\d+)\.json", mf.name)
    raw_field_ver = data.get("version")
    other_ver = m.group(1) if m else (raw_field_ver if isinstance(raw_field_ver, str) else "")
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", other_ver):
        sys.exit(f"❌ Refusing preparation for v{new_ver}: {mf} has missing or non-canonical version ({raw_field_ver!r}).")
    if m and raw_field_ver is not None and raw_field_ver != other_ver:
        sys.exit(
            f"❌ Refusing preparation for v{new_ver}: {mf} version field ({raw_field_ver!r}) "
            f"disagrees with filename version ({other_ver!r})."
        )
    if other_ver == new_ver:
        sys.exit(
            f"❌ Refusing preparation for v{new_ver}: {mf} already binds v{new_ver}. "
            f"Preserve or explicitly archive prior release evidence before preparing v{new_ver}."
        )

    mf_sha = hashlib.sha256(raw_bytes).hexdigest()
    ident = (other_ver, mf_sha)
    if ident in seen_identities:
        continue
    seen_identities.add(ident)

    def _strict_json_pairs(pairs):
        out = {}
        for k, v in pairs:
            if k in out:
                raise ValueError(f"duplicate JSON key {k!r}")
            out[k] = v
        return out

    cp_file = art_dir / f"publication-checkpoint-v{other_ver}.json"
    if cp_file.is_file():
        try:
            cp = json.loads(cp_file.read_text(encoding="utf-8"), object_pairs_hook=_strict_json_pairs)
        except Exception as exc:
            sys.exit(
                f"❌ Refusing to prepare v{new_ver}: publication checkpoint {cp_file} for v{other_ver} is unreadable or malformed ({exc}). "
                f"Inspect or repair v{other_ver} publication state first."
            )
        if (
            isinstance(cp, dict)
            and cp.get("version") == other_ver
            and cp.get("manifest_sha256") == mf_sha
            and cp.get("github") == "complete"
            and cp.get("sparkle") == "complete"
        ):
            continue
        sys.exit(
            f"❌ Refusing to prepare v{new_ver}: publication checkpoint {cp_file} does not verify completion "
            f"of current manifest {mf} (expected manifest_sha256={mf_sha}, got {cp.get('manifest_sha256') if isinstance(cp, dict) else None!r}). "
            f"Publish v{other_ver} with scripts/publish-release.sh or archive/remove the conflicting manifest explicitly."
        )
    if os.environ.get("FLUX_ALLOW_LEGACY_UNBOUND_STATUS") == "1":
        status_file = art_dir / f"publication-status-v{other_ver}.txt"
        status_text = status_file.read_text(encoding="utf-8", errors="replace") if status_file.is_file() else ""
        if "github=complete" in status_text and "sparkle=complete" in status_text:
            continue
    sys.exit(
        f"❌ Refusing to prepare v{new_ver}: unpublished release manifest {mf} exists for v{other_ver}. "
        f"Publish v{other_ver} with scripts/publish-release.sh or explicitly archive/remove its manifest first."
    )

# B22-14 & B32-12 & B-05: Guard unfinished preparation records (prep-v*.json and prep-intent-v*.json)
# that have not yet produced a valid duplicate-free published release checkpoint.
def _strict_prep_cp_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

for pattern in ("prep-v*.json", "prep-intent-v*.json"):
    for pf in sorted(art_dir.glob(pattern)):
        m = re.fullmatch(r"prep(?:-intent)?-v(\d+\.\d+\.\d+)\.json", pf.name)
        if not m:
            continue
        other_ver = m.group(1)
        if other_ver == new_ver and allow_same_version_prep:
            continue
        if pf.is_symlink() or not pf.is_file():
            sys.exit(f"❌ Refusing preparation for v{new_ver}: invalid preparation record {pf}.")
        cp_file = art_dir / f"publication-checkpoint-v{other_ver}.json"
        if cp_file.is_file():
            try:
                cp = json.loads(cp_file.read_text(encoding="utf-8"), object_pairs_hook=_strict_prep_cp_pairs)
            except Exception as exc:
                sys.exit(
                    f"❌ Refusing to prepare v{new_ver}: publication checkpoint {cp_file} for v{other_ver} is unreadable or malformed ({exc}). "
                    f"Inspect or repair v{other_ver} publication state first."
                )
            if (
                isinstance(cp, dict)
                and cp.get("version") == other_ver
                and cp.get("github") == "complete"
                and cp.get("sparkle") == "complete"
            ):
                continue
        if other_ver == new_ver:
            sys.exit(
                f"❌ Refusing fresh preparation for v{new_ver}: unfinished preparation record {pf} "
                f"already exists for v{new_ver}. Resume it with 'scripts/release.sh --resume' or "
                f"inspect and archive {pf} explicitly before starting over."
            )
        if os.environ.get("FLUX_ALLOW_LEGACY_UNBOUND_STATUS") == "1":
            status_file = art_dir / f"publication-status-v{other_ver}.txt"
            status_text = status_file.read_text(encoding="utf-8", errors="replace") if status_file.is_file() else ""
            if "github=complete" in status_text and "sparkle=complete" in status_text:
                continue
        sys.exit(
            f"❌ Refusing to prepare v{new_ver}: unfinished release preparation record {pf} exists for v{other_ver} "
            f"(no completed publication checkpoint). Finish v{other_ver} with --resume or explicitly archive/remove "
            f"its preparation records first."
        )
PY_UNPUB_GUARD
}

check_remote_tag_absent() {
    local tag="$1"
    local remote_out
    remote_out=$(git ls-remote --tags origin "refs/tags/$tag" "refs/tags/$tag^{}")
    if [ -n "$remote_out" ]; then
        echo "❌ Error: Remote tag refs/tags/$tag already exists on origin. Use --resume only for a prepared local tag, or investigate the conflict before releasing." >&2
        exit 1
    fi
}

if $RESUME; then
    NEW_FULL_VERSION="$CURRENT_FULL_VERSION"
    TAG="v$NEW_FULL_VERSION"
    # Serialize prepare/resume/publish/delete for the same repo + version via shared OS flock (B7-01, B20-07).
    if [ "${RELEASE_VERSION_LOCK_HELD:-}" != "$NEW_FULL_VERSION" ]; then
        acquire_release_operation_lock "$TARGET_REPO" "$NEW_FULL_VERSION"
        RELEASE_VERSION_LOCK_HELD="$NEW_FULL_VERSION"
    fi

    # Prevent overwriting frozen evidence for EITHER this exact version OR an earlier unpublished version
    # (including latest-only release-manifest.json) BEFORE moving notes, DMG, or tarball inputs (B13-15).
    guard_unpublished_manifests "$NEW_FULL_VERSION" true

    VERSIONED_MANIFEST="build/artifacts/release-manifest-v${NEW_FULL_VERSION}.json"
    PREP_FILE="build/artifacts/prep-v${NEW_FULL_VERSION}.json"
    INTENT_FILE="build/artifacts/prep-intent-v${NEW_FULL_VERSION}.json"

    if [ -f "$VERSIONED_MANIFEST" ]; then
        echo "❌ Existing $VERSIONED_MANIFEST found for $TAG. Do not overwrite local release evidence; use scripts/publish-release.sh or archive the prior attempt explicitly." >&2
        exit 1
    fi

    # Recover cleanly from an interruption between commit, tag creation, and prep-file persistence
    # when an unambiguous pre-bump intent record exists for this exact unpublished version (B7-06).
    if [ ! -f "$PREP_FILE" ] || ! git rev-parse --verify "refs/tags/$TAG^{commit}" >/dev/null 2>&1; then
        if [ -f "$INTENT_FILE" ]; then
            check_remote_release_not_published "$TAG"
            python3 - "$INTENT_FILE" "$PREP_FILE" "$NEW_FULL_VERSION" "$TAG" <<'PY_RECOVER_INTENT'
import hashlib, json, os, stat, subprocess, sys, tempfile
from pathlib import Path

intent_path, prep_path, version, tag = sys.argv[1:5]
intent = json.loads(Path(intent_path).read_text(encoding='utf-8'))
if intent.get('version') != version or intent.get('tag') != tag:
    sys.exit(f"❌ Preparation intent {intent_path} does not match target v{version}; refusing automatic recovery.")

# R62 RC-F04: Run the exact retained displaced-backup verification BEFORE creating the tag or
# retiring the intent record so a conflict detected after the bump commit can NEVER be bypassed
# by a clean-tree `--resume` retry!
displaced_conflicts: list[str] = []
clean_retained_backups: list[Path] = []
recorded_conflicts = [p for p in (intent.get('displaced_conflict_paths') or []) if isinstance(p, str) and p]
for label, p_key, id_key, mode_key, sha_key, ver_flag_key in (
    ('.version', 'version_swap_path', 'version_orig_dev_ino', 'version_orig_mode', 'base_version_sha256', 'version_displaced_verified'),
    ('CHANGELOG.md', 'changelog_swap_path', 'changelog_orig_dev_ino', 'changelog_orig_mode', 'base_changelog_sha256', 'changelog_displaced_verified'),
):
    raw_p = str(intent.get(p_key) or '')
    if not raw_p:
        continue
    sp = Path(raw_p)
    if not os.path.lexists(sp):
        if intent.get(ver_flag_key) is False or raw_p in recorded_conflicts:
            displaced_conflicts.append(
                f"{label} ({sp}): prior backup conflict recorded in {intent_path}; resolve explicitly before resuming"
            )
        continue
    exp_sha = str(intent.get(sha_key) or '')
    exp_id = str(intent.get(id_key) or '')
    exp_mode = intent.get(mode_key)
    reason = None
    try:
        if sp.is_symlink() or not sp.is_file():
            reason = 'displaced copy is non-regular or symlinked'
        else:
            st = os.lstat(sp)
            got_id = f'{st.st_dev}:{st.st_ino}'
            got_mode = stat.S_IMODE(st.st_mode)
            got_sha = hashlib.sha256(sp.read_bytes()).hexdigest()
            if exp_id and got_id != exp_id:
                reason = f'identity changed ({got_id} != {exp_id})'
            elif isinstance(exp_mode, int) and got_mode != exp_mode:
                reason = f'mode changed ({oct(got_mode)} != {oct(exp_mode)})'
            elif not exp_sha or got_sha != exp_sha:
                reason = f'bytes changed (sha256={got_sha[:12]} expected {exp_sha[:12]}; open-descriptor edit detected)'
    except OSError as exc:
        reason = f'could not inspect displaced copy ({exc})'
    if reason is not None:
        displaced_conflicts.append(f'{label} ({sp}): {reason}')
    else:
        clean_retained_backups.append(sp)
if displaced_conflicts:
    sys.exit(
        f"❌ Unresolved conflict on displaced release file backup(s); preserving backup(s) and {intent_path} "
        "untouched without tagging or pushing:\n  - "
        + "\n  - ".join(displaced_conflicts)
    )
for sp in clean_retained_backups:
    try:
        sp.unlink(missing_ok=True)
    except OSError as rm_exc:
        sys.stderr.write(f"⚠️  Could not remove verified displaced backup {sp}: {rm_exc}\n")

head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
parent_line = subprocess.check_output(['git', 'rev-list', '--parents', '-n', '1', head], text=True).strip().split()
if len(parent_line) != 2 or parent_line[1] != intent.get('base_commit'):
    sys.exit(f"❌ HEAD parents ({parent_line[1:]}) do not match recorded pre-bump base commit ({intent.get('base_commit')}); resolve manually.")

allowed_release_paths = {b'.version', b'CHANGELOG.md', b'.build_number', b'scripts/increment_version.sh'}
raw_changed = subprocess.check_output(['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', '-z', parent_line[1], head])
changed_paths = {p for p in raw_changed.split(b'\0') if p}
unexpected_paths = sorted(changed_paths - allowed_release_paths)
if unexpected_paths or not {b'.version', b'CHANGELOG.md'}.issubset(changed_paths):
    sys.exit(f"❌ Release commit {head[:12]} changed unexpected paths ({unexpected_paths!r}); resolve manually.")

head_version = subprocess.check_output(['git', 'show', 'HEAD:.version'], text=True).strip()
if head_version != version:
    sys.exit(f"❌ HEAD:.version ({head_version}) does not match intended version ({version}).")

head_changelog_sha = hashlib.sha256(subprocess.check_output(['git', 'show', 'HEAD:CHANGELOG.md'])).hexdigest()
if head_changelog_sha != intent.get('changelog_sha256'):
    sys.exit("❌ HEAD:CHANGELOG.md digest differs from recorded pre-bump intent; refusing automatic recovery.")

notes_path = Path(intent['notes_path'])
if not notes_path.is_file() or hashlib.sha256(notes_path.read_bytes()).hexdigest() != intent.get('notes_sha256'):
    sys.exit(f"❌ Versioned notes {notes_path} missing or modified since intent capture.")
if not Path('release_notes_tmp.md').is_file() or hashlib.sha256(Path('release_notes_tmp.md').read_bytes()).hexdigest() != intent.get('notes_sha256'):
    sys.exit("❌ release_notes_tmp.md missing or modified since intent capture.")

tag_check = subprocess.run(['git', 'rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}'], capture_output=True, text=True)
if tag_check.returncode == 0:
    if tag_check.stdout.strip() != head:
        sys.exit(f"❌ Existing local tag {tag} ({tag_check.stdout.strip()}) differs from HEAD ({head}).")
else:
    subprocess.run(['git', 'tag', tag, head], check=True)
tag_oid = subprocess.check_output(['git', 'rev-parse', '--verify', f'refs/tags/{tag}'], text=True).strip()

payload = json.dumps({
    'version': version,
    'tag': tag,
    'commit': head,
    'tag_oid': tag_oid,
    'notes_path': intent['notes_path'],
    'notes_sha256': intent['notes_sha256'],
    'changelog_sha256': head_changelog_sha,
}, indent=2, sort_keys=True) + '\n'
target = Path(prep_path)
fd, tmp = tempfile.mkstemp(prefix='.prep-', suffix='.tmp', dir=str(target.parent))
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        f.write(payload)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, target)
    _dfd = os.open(str(target.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
Path(intent_path).unlink(missing_ok=True)
PY_RECOVER_INTENT
        fi
    fi

    TAG_OBJECT_OID=$(git rev-parse --verify "refs/tags/$TAG")
    TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
    [ "$(git show "refs/tags/$TAG:.version" | tr -d '[:space:]')" = "$NEW_FULL_VERSION" ] || {
        echo "❌ Tag $TAG .version does not match $NEW_FULL_VERSION" >&2
        exit 1
    }
    # Pin approved commit OID and validate complete post-tag history against that exact OID BEFORE any push (B9-02, B12-05).
    # Preparation pushes allow ONLY verified Portfile updates and forbid any appcast.xml edits relative to the tag.
    APPROVED_PUSH_COMMIT=$(git rev-parse --verify HEAD)
    python3 scripts/release-manifest.py verify-history --prep-only "$TAG_COMMIT" "$APPROVED_PUSH_COMMIT"

    [ -f "$PREP_FILE" ] || {
        echo "❌ Missing per-version preparation metadata $PREP_FILE; recover frozen preparation evidence before resuming." >&2
        exit 1
    }
    [ -f release_notes_tmp.md ] || {
        echo "❌ Missing prepared release notes; recover them before resuming" >&2
        exit 1
    }
    python3 - "$PREP_FILE" "$NEW_FULL_VERSION" "$TAG_COMMIT" "release_notes_tmp.md" <<'PY'
import hashlib, json, re, sys
from pathlib import Path

prep_path, version, tag_commit, notes_path = sys.argv[1:5]
prep = json.loads(Path(prep_path).read_text(encoding='utf-8'))
if prep.get('version') != version or prep.get('commit') != tag_commit:
    sys.exit(f"❌ Preparation metadata in {prep_path} does not match v{version} ({tag_commit})")
expected_notes_sha = str(prep.get('notes_sha256') or '')
if not re.fullmatch(r'[0-9a-f]{64}', expected_notes_sha):
    sys.exit(f"❌ Preparation metadata in {prep_path} lacks a valid notes_sha256")
versioned_notes_raw = str(prep.get('notes_path') or '').strip()
if not versioned_notes_raw:
    sys.exit(f"❌ Preparation metadata in {prep_path} lacks notes_path; refusing resume")
# R62 RC-F09: Validate BOTH shared release_notes_tmp.md AND the frozen versioned notes file
# against prep.notes_sha256 BEFORE any resumed push or build starts!
for label, target_p in (('release_notes_tmp.md', Path(notes_path)), (f'versioned notes ({versioned_notes_raw})', Path(versioned_notes_raw))):
    if target_p.is_symlink() or not target_p.is_file():
        sys.exit(f"❌ Missing or non-regular {label} at {target_p}; refusing resume before push")
    raw_bytes = target_p.read_bytes()
    if not raw_bytes.strip():
        sys.exit(f"❌ {label} is empty; refusing resume before push")
    actual_sha = hashlib.sha256(raw_bytes).hexdigest()
    if actual_sha != expected_notes_sha:
        sys.exit(
            f"❌ {label} digest ({actual_sha}) differs from frozen preparation digest ({expected_notes_sha}); "
            "preserving files untouched and refusing resume before push"
        )
PY

    # If remote tag exists, ensure it points to the exact same commit before pushing.
    REMOTE_TAG_INFO=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")
    REMOTE_TAG_COMMIT=$(printf '%s\n' "$REMOTE_TAG_INFO" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null || printf '%s\n' "$REMOTE_TAG_INFO" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}')
    if [ -n "$REMOTE_TAG_COMMIT" ] && [ "$REMOTE_TAG_COMMIT" != "$TAG_COMMIT" ]; then
        echo "❌ Remote tag $TAG ($REMOTE_TAG_COMMIT) differs from local tag ($TAG_COMMIT)" >&2
        exit 1
    fi
    check_remote_release_not_published "$TAG"
else
    TAG="v$NEW_FULL_VERSION"
    # Serialize prepare/resume/publish/delete for the same repo + version via shared OS flock (B7-01).
    acquire_release_operation_lock "$TARGET_REPO" "$NEW_FULL_VERSION"

    # Prevent overwriting frozen evidence for EITHER this exact version OR an earlier unpublished version
    # (including latest-only release-manifest.json) BEFORE moving notes, DMG, or tarball inputs (B13-15).
    guard_unpublished_manifests "$NEW_FULL_VERSION" false
    # Ensure monotonic Sparkle build number against previous .version and existing appcast.xml.
    if [ "$build" -le "$prev_build" ]; then
        echo "❌ Error: Computed build ($build) is not greater than previous build ($prev_build)." >&2
        exit 1
    fi
    if [ -f "$APPCAST_FILE" ]; then
        # B24-14: Run the EXACT shared feed-wide uniqueness validator BEFORE any version mutation,
        # commit, or tag push so duplicate historical builds (e.g. "049" vs "49") or duplicate
        # trimmed shortVersionStrings are rejected deterministically up front!
        python3 - "$APPCAST_FILE" "$build" "$SCRIPT_DIR/write-appcast-item.py" <<'PY'
import importlib.util, re, sys, xml.etree.ElementTree as ET
path, new_build, writer_script = sys.argv[1], int(sys.argv[2]), sys.argv[3]
spec = importlib.util.spec_from_file_location("write_appcast_item", writer_script)
assert spec and spec.loader
writer_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(writer_mod)
root = ET.parse(path).getroot()
writer_mod.validate_feed_uniqueness(root, context="Release preflight appcast validation")
NS = {'s': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
SPARKLE_VER_ATTR = f"{{{NS['s']}}}version"
max_build = 0
for idx, item in enumerate(root.findall('./channel/item'), start=1):
    enclosures = item.findall('enclosure')
    if len(enclosures) > 1:
        sys.exit(f"❌ Error: Historical appcast item #{idx} contains multiple <enclosure> elements ({len(enclosures)}); refusing release.")
    ver_elems = item.findall('s:version', namespaces=NS)
    if len(ver_elems) > 1:
        sys.exit(f"❌ Error: Historical appcast item #{idx} contains duplicate <sparkle:version> elements ({len(ver_elems)}); refusing release.")
    attr_vals = [e.attrib[SPARKLE_VER_ATTR] for e in enclosures if SPARKLE_VER_ATTR in e.attrib]
    raw_candidates = []
    for ve in ver_elems:
        if list(ve):
            sys.exit(f"❌ Error: Historical appcast item #{idx} <sparkle:version> contains nested XML children; refusing release.")
        if ve.attrib:
            sys.exit(f"❌ Error: Historical appcast item #{idx} <sparkle:version> contains unexpected attributes; refusing release.")
        raw_candidates.append(ve.text or '')
    raw_candidates.extend(attr_vals)
    if not raw_candidates:
        continue
    parsed = set()
    for raw_val in raw_candidates:
        trimmed = raw_val.strip()
        if not re.fullmatch(r'[0-9]+', trimmed):
            sys.exit(f"❌ Error: Historical appcast item #{idx} has invalid <sparkle:version> ({raw_val!r}); refusing release.")
        parsed.add(int(trimmed))
    if len(parsed) != 1:
        sys.exit(f"❌ Error: Historical appcast item #{idx} has conflicting sparkle:version values ({raw_candidates!r}); refusing release.")
    item_build = next(iter(parsed))
    if item_build == new_build:
        sys.exit(f"❌ Error: New Sparkle build ({new_build}) duplicates historical appcast build ({item_build}).")
    max_build = max(max_build, item_build)
if new_build <= max_build:
    sys.exit(f"❌ Error: New Sparkle build ({new_build}) must exceed highest published appcast build ({max_build}).")
PY
    fi
    if git rev-parse --verify "refs/tags/$TAG" >/dev/null 2>&1; then
        echo "Tag already exists. Use scripts/release.sh --resume to rebuild the prepared version." >&2
        exit 1
    fi
    check_remote_tag_absent "$TAG"
    check_remote_release_not_published "$TAG"
    echo "🎯 Target Version: $NEW_FULL_VERSION"

    # Fail closed if the pinned markdown-it / Sparkle notes renderer dependency is missing BEFORE parsing CHANGELOG (B7-11).
    if [ ! -f "scripts/render-release-notes.cjs" ] || [ ! -d "web-renderer/node_modules/markdown-it" ]; then
        echo "❌ Error: Required Sparkle release-notes preflight dependency missing (scripts/render-release-notes.cjs or web-renderer/node_modules/markdown-it); run 'cd web-renderer && npm ci' before releasing." >&2
        exit 1
    fi

    echo "📝 Extracting user-facing release notes and validating pinned CHANGELOG.md blob..."
    mkdir -p build/artifacts
    TMP_NOTES=$(mktemp "build/artifacts/.release-notes-v${NEW_FULL_VERSION}.XXXXXX")
    DATE_STR=$(date "+%Y-%m-%d")
    TEMP_CHANGELOG=$(mktemp "build/artifacts/.changelog-v${NEW_FULL_VERSION}.XXXXXX")
    PINNED_CHANGELOG_BLOB=$(mktemp "build/artifacts/.pinned-changelog-v${NEW_FULL_VERSION}.XXXXXX")
    git show "${BASE_COMMIT}:CHANGELOG.md" > "$PINNED_CHANGELOG_BLOB"
    BASE_VERSION_BLOB_SHA=$(git show "${BASE_COMMIT}:.version" | shasum -a 256 | awk '{print $1}')
    BASE_CHANGELOG_BLOB_SHA=$(shasum -a 256 "$PINNED_CHANGELOG_BLOB" | awk '{print $1}')

    # B15-05: Render strictly from the pinned BASE_COMMIT:CHANGELOG.md blob so edits saved after
    # preflight can neither silently enter the release nor be overwritten!
    if ! node scripts/render-release-notes.cjs --extract-unreleased "$PINNED_CHANGELOG_BLOB" "$NEW_FULL_VERSION" "$DATE_STR" "$TEMP_CHANGELOG" > "$TMP_NOTES"; then
        rm -f "$TMP_NOTES" "$TEMP_CHANGELOG" "$PINNED_CHANGELOG_BLOB"
        exit 1
    fi
    rm -f "$PINNED_CHANGELOG_BLOB"

    if ! node scripts/render-release-notes.cjs --verify-parity "$TMP_NOTES" "$TEMP_CHANGELOG" "$NEW_FULL_VERSION"; then
        echo "❌ Error: GitHub release notes and Sparkle appcast notes failed parity preflight; aborting before touching .version or git." >&2
        rm -f "$TMP_NOTES" "$TEMP_CHANGELOG"
        exit 1
    fi

    VERSIONED_NOTES="build/artifacts/release-notes-v${NEW_FULL_VERSION}.md"
    mv "$TMP_NOTES" "$VERSIONED_NOTES"
    TMP_COPY=$(mktemp ".release_notes_tmp.XXXXXX")
    cp "$VERSIONED_NOTES" "$TMP_COPY"
    mv "$TMP_COPY" release_notes_tmp.md

    echo "✅ Release notes extracted:"
    cat release_notes_tmp.md
    echo "----------------------------------------"

    # Persist pre-bump intent record AND durable staged bump files BEFORE the first exchange so a hard
    # stop between .version and CHANGELOG.md swaps can be resumed cleanly without losing edits (B7-06, B10-03, B17-09).
    # Reuse the BASE_COMMIT pinned before commit counting and CHANGELOG extraction!
    INTENT_FILE="build/artifacts/prep-intent-v${NEW_FULL_VERSION}.json"
    STAGED_VER_RECOVERY="build/artifacts/.bump-stage-v${NEW_FULL_VERSION}-version"
    STAGED_CL_RECOVERY="build/artifacts/.bump-stage-v${NEW_FULL_VERSION}-changelog"
    python3 - "$INTENT_FILE" "$NEW_FULL_VERSION" "$TAG" "$BASE_COMMIT" "$TEMP_CHANGELOG" "$VERSIONED_NOTES" "$BASE_VERSION_BLOB_SHA" "$BASE_CHANGELOG_BLOB_SHA" "$STAGED_VER_RECOVERY" "$STAGED_CL_RECOVERY" <<'PY_INTENT'
import hashlib, json, os, sys, tempfile
from pathlib import Path

(
    intent_path, version, tag, base_commit, staged_cl, notes_path,
    base_ver_sha, base_cl_sha, staged_ver_out, staged_cl_out,
) = sys.argv[1:11]

def write_durable(target: Path, data: bytes) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f'.{target.name}.', suffix='.tmp', dir=str(target.parent))
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, target)
        dfd = os.open(str(target.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

new_ver_bytes = (version + '\n').encode('utf-8')
new_cl_bytes = Path(staged_cl).read_bytes()
write_durable(Path(staged_ver_out), new_ver_bytes)
write_durable(Path(staged_cl_out), new_cl_bytes)

payload = json.dumps({
    'version': version,
    'tag': tag,
    'base_commit': base_commit,
    'base_version_sha256': base_ver_sha,
    'new_version_sha256': hashlib.sha256(new_ver_bytes).hexdigest(),
    'staged_version_path': staged_ver_out,
    'base_changelog_sha256': base_cl_sha,
    'changelog_sha256': hashlib.sha256(new_cl_bytes).hexdigest(),
    'staged_changelog_path': staged_cl_out,
    'notes_path': notes_path,
    'notes_sha256': hashlib.sha256(Path(notes_path).read_bytes()).hexdigest(),
}, indent=2, sort_keys=True) + '\n'
write_durable(Path(intent_path), payload.encode('utf-8'))
PY_INTENT

    # B15-05, B19-03, B19-08 & R61 B-F01: Re-verify HEAD, index, and both original working files
    # match BASE_COMMIT, record exact swap paths & original identities in prep-intent BEFORE
    # swapping, verify displaced copies on reverse swap BEFORE unlinking, re-verify displaced
    # copies AFTER intervening Git checks and durable intent updates, and retain them through
    # PY_COMMIT_BUMP so open-descriptor edits saved during preparation are NEVER silently unlinked!
    FLUX_RELEASE_RETAIN_DISPLACED_UNTIL_COMMIT=1 python3 - "$BASE_COMMIT" "$VERSION_FILE" "$CHANGELOG_FILE" "$NEW_FULL_VERSION" "$TEMP_CHANGELOG" "$BASE_VERSION_BLOB_SHA" "$BASE_CHANGELOG_BLOB_SHA" "$INTENT_FILE" <<'PY_EXCHANGE_BUMP'
import ctypes, hashlib, json, os, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

base_commit, ver_path_s, cl_path_s, new_ver, temp_cl_s, exp_ver_sha, exp_cl_sha, intent_file_s = sys.argv[1:9]
ver_path = Path(ver_path_s)
cl_path = Path(cl_path_s)
temp_cl = Path(temp_cl_s)
intent_file = Path(intent_file_s)

def update_intent_durable(**updates) -> None:
    if not intent_file.is_file():
        return
    data = json.loads(intent_file.read_text(encoding='utf-8'))
    data.update(updates)
    ifd, itmp = tempfile.mkstemp(prefix=f'.{intent_file.name}.', suffix='.tmp', dir=str(intent_file.parent))
    try:
        with os.fdopen(ifd, 'w', encoding='utf-8') as ih:
            ih.write(json.dumps(data, indent=2, sort_keys=True) + '\n')
            ih.flush()
            os.fsync(ih.fileno())
        os.replace(itmp, intent_file)
        dfd = os.open(str(intent_file.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(itmp)
        except OSError:
            pass
        raise

cur_head = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], text=True).strip()
if cur_head != base_commit:
    sys.exit(f"❌ HEAD moved during release preflight ({cur_head} != {base_commit}); aborting before touching working files.")
idx_diff = subprocess.check_output(['git', 'diff', '--cached', '--name-only'], text=True).strip()
if idx_diff:
    sys.exit(f"❌ Staged git index changed during release preflight ({idx_diff!r}); aborting before touching working files.")
cur_ver_sha = hashlib.sha256(ver_path.read_bytes()).hexdigest()
cur_cl_sha = hashlib.sha256(cl_path.read_bytes()).hexdigest()
if cur_ver_sha != exp_ver_sha or cur_cl_sha != exp_cl_sha:
    sys.exit("❌ Detected concurrent edit to .version or CHANGELOG.md after preflight; preserving working edits untouched and aborting.")

ver_orig_st = os.lstat(ver_path)
cl_orig_st = os.lstat(cl_path)
ver_orig_id = (ver_orig_st.st_dev, ver_orig_st.st_ino)
cl_orig_id = (cl_orig_st.st_dev, cl_orig_st.st_ino)
ver_mode = stat.S_IMODE(ver_orig_st.st_mode)
cl_mode = stat.S_IMODE(cl_orig_st.st_mode)
new_ver_bytes = (new_ver + '\n').encode('utf-8')
new_cl_bytes = temp_cl.read_bytes()

vfd, ver_stage = tempfile.mkstemp(prefix='.version.swap.', dir=str(ver_path.parent))
os.fchmod(vfd, ver_mode)
with os.fdopen(vfd, 'wb') as vf:
    vf.write(new_ver_bytes)
    vf.flush()
    os.fsync(vf.fileno())

cfd, cl_stage = tempfile.mkstemp(prefix='.CHANGELOG.swap.', dir=str(cl_path.parent))
os.fchmod(cfd, cl_mode)
with os.fdopen(cfd, 'wb') as cf:
    cf.write(new_cl_bytes)
    cf.flush()
    os.fsync(cf.fileno())

# B19-08 & R61 B-F01: Record exact swap file paths AND original (dev:ino, mode) BEFORE swapping
# either file so any open-descriptor edit or interrupted exchange is caught and preserved!
update_intent_durable(
    version_swap_path=ver_stage,
    changelog_swap_path=cl_stage,
    version_orig_dev_ino=f'{ver_orig_id[0]}:{ver_orig_id[1]}',
    changelog_orig_dev_ino=f'{cl_orig_id[0]}:{cl_orig_id[1]}',
    version_orig_mode=ver_mode,
    changelog_orig_mode=cl_mode,
    version_displaced_verified=False,
    changelog_displaced_verified=False,
)

libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
RENAME_SWAP = 0x00000002


def _fsync_dir(dir_p: Path) -> None:
    dfd = os.open(str(dir_p), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def swap_pair(a: str, b: str) -> bool:
    return libc.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), RENAME_SWAP) == 0


ver_swapped = False
cl_swapped = False
try:
    if not swap_pair(ver_stage, str(ver_path)):
        raise OSError('RENAME_SWAP failed for .version')
    ver_swapped = True
    if hashlib.sha256(Path(ver_stage).read_bytes()).hexdigest() != exp_ver_sha:
        raise ValueError('concurrent edit detected on .version during atomic swap')
    _fsync_dir(ver_path.parent)
    update_intent_durable(version_displaced_verified=True)
    if os.environ.get('FLUX_TEST_KILL_AFTER_VERSION_SWAP') == '1':
        for leftover in (ver_stage, cl_stage):
            try:
                os.unlink(leftover)
            except OSError:
                pass
        os._exit(137)

    if not swap_pair(cl_stage, str(cl_path)):
        raise OSError('RENAME_SWAP failed for CHANGELOG.md')
    cl_swapped = True
    if os.environ.get('FLUX_TEST_KILL_AFTER_CHANGELOG_SWAP') == '1':
        os._exit(137)
    if hashlib.sha256(Path(cl_stage).read_bytes()).hexdigest() != exp_cl_sha:
        raise ValueError('concurrent edit detected on CHANGELOG.md during atomic swap')

    post_head = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], text=True).strip()
    post_idx = subprocess.check_output(['git', 'diff', '--cached', '--name-only'], text=True).strip()
    if post_head != base_commit or post_idx:
        raise ValueError('git HEAD or index mutated during atomic bump exchange')
    _fsync_dir(cl_path.parent)
    update_intent_durable(changelog_displaced_verified=True)
except BaseException as exc:
    # B19-03 (P1): After ANY compensating reverse swap, verify the displaced bytes in the temp file
    # match the exact generated bytes we wrote BEFORE unlinking; retain & report divergent edits!
    if cl_swapped:
        if not swap_pair(cl_stage, str(cl_path)):
            sys.stderr.write(f"⚠️  Could not restore displaced CHANGELOG.md; preserved at {cl_stage}\n")
            cl_stage = None
        else:
            try:
                if Path(cl_stage).read_bytes() != new_cl_bytes:
                    sys.stderr.write(f"⚠️  Concurrent edit displaced during CHANGELOG.md rollback; preserved untouched at {cl_stage}\n")
                    cl_stage = None
                else:
                    _fsync_dir(cl_path.parent)
            except OSError as read_err:
                sys.stderr.write(f"⚠️  Could not verify displaced CHANGELOG.md rollback temp ({read_err}); preserved at {cl_stage}\n")
                cl_stage = None
    if ver_swapped:
        if not swap_pair(ver_stage, str(ver_path)):
            sys.stderr.write(f"⚠️  Could not restore displaced .version; preserved at {ver_stage}\n")
            ver_stage = None
        else:
            try:
                if Path(ver_stage).read_bytes() != new_ver_bytes:
                    sys.stderr.write(f"⚠️  Concurrent edit displaced during .version rollback; preserved untouched at {ver_stage}\n")
                    ver_stage = None
                else:
                    _fsync_dir(ver_path.parent)
            except OSError as read_err:
                sys.stderr.write(f"⚠️  Could not verify displaced .version rollback temp ({read_err}); preserved at {ver_stage}\n")
                ver_stage = None
    for leftover in (ver_stage, cl_stage):
        if leftover and os.path.exists(leftover):
            try: os.unlink(leftover)
            except OSError: pass
    sys.exit(f"❌ Release version bump aborted without discarding concurrent edits: {exc}")

# R61 B-F01: Revalidate BOTH displaced original inodes (identity, mode, and exact SHA-256) AFTER
# all intervening Git checks, directory syncs, and durable intent updates! Never unlink a displaced
# file whose bytes or metadata changed (e.g., an open-descriptor edit saved and closed after swap).
displaced_conflicts: list[str] = []
ver_conflict = False
cl_conflict = False
for label, disp_path_s, exp_id, exp_mode, exp_sha in (
    ('.version', ver_stage, ver_orig_id, ver_mode, exp_ver_sha),
    ('CHANGELOG.md', cl_stage, cl_orig_id, cl_mode, exp_cl_sha),
):
    reason = None
    try:
        if not disp_path_s or os.path.islink(disp_path_s) or not os.path.isfile(disp_path_s):
            reason = 'displaced copy is missing or non-regular'
        else:
            fst = os.lstat(disp_path_s)
            fsha = hashlib.sha256(Path(disp_path_s).read_bytes()).hexdigest()
            if (fst.st_dev, fst.st_ino) != exp_id:
                reason = f'identity changed ({(fst.st_dev, fst.st_ino)} != {exp_id})'
            elif stat.S_IMODE(fst.st_mode) != exp_mode:
                reason = f'mode changed ({oct(stat.S_IMODE(fst.st_mode))} != {oct(exp_mode)})'
            elif fsha != exp_sha:
                reason = f'bytes changed after swap (sha256={fsha[:12]} expected {exp_sha[:12]}; open-descriptor edit detected)'
    except OSError as inspect_err:
        reason = f'could not inspect displaced copy ({inspect_err})'
    if reason is not None:
        displaced_conflicts.append(f'{label} ({disp_path_s}): {reason}')
        if label == '.version':
            ver_conflict = True
        else:
            cl_conflict = True

if displaced_conflicts:
    try:
        update_intent_durable(
            version_displaced_verified=not ver_conflict,
            changelog_displaced_verified=not cl_conflict,
            displaced_conflict_paths=[p for p, c in ((ver_stage, ver_conflict), (cl_stage, cl_conflict)) if c and p],
        )
    except BaseException:
        pass
    sys.stderr.write(
        '❌ Conflict detected on displaced release file backup(s) after exchange; '
        'preserved modified copy/copies untouched:\n  - '
        + '\n  - '.join(displaced_conflicts)
        + '\n'
    )
    raise SystemExit(1)

if os.environ.get('FLUX_RELEASE_RETAIN_DISPLACED_UNTIL_COMMIT') != '1':
    for displaced in (ver_stage, cl_stage):
        try:
            os.unlink(displaced)
        except OSError:
            pass
try:
    os.unlink(str(temp_cl))
except OSError:
    pass
PY_EXCHANGE_BUMP

    echo "💾 Committing version bump (isolated index from pinned parent & frozen bytes)..."
    COMMITTED_HEAD=$(python3 - "$BASE_COMMIT" "$VERSION_FILE" "$CHANGELOG_FILE" "$NEW_FULL_VERSION" "$STAGED_VER_RECOVERY" "$STAGED_CL_RECOVERY" "$INTENT_FILE" <<'PY_COMMIT_BUMP'
import hashlib, json, os, re, stat, subprocess, sys, tempfile, time
from pathlib import Path

base_commit, ver_file, cl_file, new_ver, staged_ver_p, staged_cl_p, intent_path_s = sys.argv[1:8]

_gis_ns = {}
if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
    exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_ns)
elif Path('scripts/release-repo-guard.sh').is_file() and not Path('scripts/git_index_sync.py').is_file():
    _g_txt = Path('scripts/release-repo-guard.sh').read_text(encoding='utf-8')
    _gm = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC(?:\n|$)", _g_txt, re.S)
    if not _gm:
        raise RuntimeError('scripts/release-repo-guard.sh missing PY_GIT_INDEX_SYNC')
    exec(_gm.group(1), _gis_ns)
else:
    sys.path.insert(0, str(Path('scripts').resolve()))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)

lock_to = _gis_ns['parse_git_index_lock_timeout']()
resolve_git_dir = _gis_ns['resolve_git_dir']
advance_branch_ref_checked = _gis_ns['advance_branch_ref_checked']
sync_git_index_entries_atomically = _gis_ns['sync_git_index_entries_atomically']
verify_live_index_reconciled = _gis_ns['verify_live_index_reconciled']

def git_out(*args: str, env=None) -> str:
    return subprocess.check_output(['git', *args], text=True, env=env)

intent = json.loads(Path(intent_path_s).read_text(encoding='utf-8'))
frozen_ver_bytes = Path(staged_ver_p).read_bytes()
frozen_cl_bytes = Path(staged_cl_p).read_bytes()
if hashlib.sha256(frozen_ver_bytes).hexdigest() != intent.get('new_version_sha256'):
    sys.exit('❌ Staged .version snapshot diverged from pre-bump intent digest; aborting.')
if hashlib.sha256(frozen_cl_bytes).hexdigest() != intent.get('changelog_sha256'):
    sys.exit('❌ Staged CHANGELOG.md snapshot diverged from pre-bump intent digest; aborting.')

def verify_bump_targets():
    cur_head = git_out('rev-parse', '--verify', 'HEAD').strip()
    if cur_head != base_commit:
        sys.exit(f'❌ HEAD moved before version bump commit ({cur_head[:12]} != {base_commit[:12]}); aborting.')
    captured = {}
    for rel, expected_bytes in ((ver_file, frozen_ver_bytes), (cl_file, frozen_cl_bytes)):
        tr_lines = [l for l in git_out('ls-tree', base_commit, '--', rel).splitlines() if l.strip()]
        if len(tr_lines) != 1:
            sys.exit(f'❌ Unexpected base tree entry for {rel}: {tr_lines!r}')
        tm = tr_lines[0].split('\t', 1)[0].split()
        head_mode, head_oid = tm[0], tm[2]
        st_lines = [l for l in git_out('ls-files', '--stage', '--', rel).splitlines() if l.strip()]
        if len(st_lines) != 1:
            sys.exit(f'❌ Unmerged or unexpected git index state for {rel}: {st_lines!r}')
        sm = st_lines[0].split('\t', 1)[0].split()
        if len(sm) < 3 or sm[2] != '0':
            sys.exit(f'❌ Non-stage-0 git index entry for {rel}: {st_lines[0]!r}')
        idx_mode, idx_oid = sm[0], sm[1]
        if idx_mode != head_mode or idx_oid != head_oid:
            sys.exit(
                f'❌ Concurrent staged index edit detected on {rel} before release bump commit '
                f'(index={idx_mode}:{idx_oid[:12]}, base={head_mode}:{head_oid[:12]}); preserving staged edit untouched.'
            )
        p = Path(rel)
        wst = os.lstat(p)
        if stat.S_ISLNK(wst.st_mode) or not stat.S_ISREG(wst.st_mode):
            sys.exit(f'❌ Working-tree {rel} is not a regular file; aborting.')
        wt_mode = '100755' if (wst.st_mode & 0o111) else '100644'
        if wt_mode != head_mode:
            sys.exit(f'❌ Working-tree mode for {rel} ({wt_mode}) differs from HEAD mode ({head_mode}); aborting.')
        if p.read_bytes() != expected_bytes:
            sys.exit(f'❌ Working-tree {rel} changed on disk before commit; preserving edits untouched.')
        captured[rel] = (head_mode, idx_mode, idx_oid)
    opt_removals = {}
    for opt_rm in ('.build_number', 'scripts/increment_version.sh'):
        tr_lines = [l for l in git_out('ls-tree', base_commit, '--', opt_rm).splitlines() if l.strip()]
        if not tr_lines:
            continue
        tm = tr_lines[0].split('\t', 1)[0].split()
        st_lines = [l for l in git_out('ls-files', '--stage', '--', opt_rm).splitlines() if l.strip()]
        if len(st_lines) != 1:
            sys.exit(f'❌ Unexpected git index state for legacy file {opt_rm}; aborting.')
        sm = st_lines[0].split('\t', 1)[0].split()
        if len(sm) < 3 or sm[2] != '0' or sm[0] != tm[0] or sm[1] != tm[2]:
            sys.exit(f'❌ Concurrent staged edit detected on legacy file {opt_rm}; aborting.')
        opt_removals[opt_rm] = (sm[0], sm[1])
    return captured, opt_removals

def verify_displaced_swap_files(unlink_if_clean: bool = False) -> None:
    """R61 B-F01 & R62 RC-F04: Revalidate retained displaced .version / CHANGELOG.md swap copies
    against recorded original identity, mode, and base SHA-256 before commit and before unlinking;
    persist any detected conflict into prep-intent so a clean-tree `--resume` retry cannot skip it."""
    conflicts: list[str] = []
    conflict_paths: list[str] = []
    ver_conf = False
    cl_conf = False
    clean_paths: list[Path] = []
    for label, p_key, id_key, mode_key, sha_key in (
        ('.version', 'version_swap_path', 'version_orig_dev_ino', 'version_orig_mode', 'base_version_sha256'),
        ('CHANGELOG.md', 'changelog_swap_path', 'changelog_orig_dev_ino', 'changelog_orig_mode', 'base_changelog_sha256'),
    ):
        raw_p = str(intent.get(p_key) or '')
        if not raw_p or not os.path.lexists(raw_p):
            continue
        sp = Path(raw_p)
        exp_sha = str(intent.get(sha_key) or '')
        exp_id = str(intent.get(id_key) or '')
        exp_mode = intent.get(mode_key)
        reason = None
        try:
            if sp.is_symlink() or not sp.is_file():
                reason = 'displaced copy is non-regular or symlinked'
            else:
                st = os.lstat(sp)
                got_id = f'{st.st_dev}:{st.st_ino}'
                got_mode = stat.S_IMODE(st.st_mode)
                got_sha = hashlib.sha256(sp.read_bytes()).hexdigest()
                if exp_id and got_id != exp_id:
                    reason = f'identity changed ({got_id} != {exp_id})'
                elif isinstance(exp_mode, int) and got_mode != exp_mode:
                    reason = f'mode changed ({oct(got_mode)} != {oct(exp_mode)})'
                elif not exp_sha or got_sha != exp_sha:
                    reason = f'bytes changed (sha256={got_sha[:12]} expected {exp_sha[:12]}; open-descriptor edit detected)'
        except OSError as exc:
            reason = f'could not inspect displaced copy ({exc})'
        if reason is not None:
            conflicts.append(f'{label} ({sp}): {reason}')
            conflict_paths.append(str(sp))
            if label == '.version':
                ver_conf = True
            else:
                cl_conf = True
        else:
            clean_paths.append(sp)
    if conflicts:
        intent_p = Path(intent_path_s)
        updated_i = dict(intent)
        if ver_conf:
            updated_i['version_displaced_verified'] = False
        if cl_conf:
            updated_i['changelog_displaced_verified'] = False
        updated_i['displaced_conflict_paths'] = conflict_paths
        try:
            ifd_c, itmp_c = tempfile.mkstemp(prefix=f'.{intent_p.name}.', suffix='.tmp', dir=str(intent_p.parent))
            with os.fdopen(ifd_c, 'w', encoding='utf-8') as ifh_c:
                ifh_c.write(json.dumps(updated_i, indent=2, sort_keys=True) + '\n')
                ifh_c.flush()
                os.fsync(ifh_c.fileno())
            os.replace(itmp_c, intent_p)
            idfd_c = os.open(str(intent_p.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
            try:
                os.fsync(idfd_c)
            finally:
                os.close(idfd_c)
        except BaseException:
            pass
        sys.exit(
            '❌ Conflict detected on retained displaced release file backup(s); '
            'preserving modified copy/copies untouched:\n  - '
            + '\n  - '.join(conflicts)
        )
    if unlink_if_clean:
        for sp in clean_paths:
            try:
                sp.unlink(missing_ok=True)
            except OSError as rm_exc:
                sys.stderr.write(f'⚠️  Committed version bump, but could not remove verified displaced backup {sp}: {rm_exc}\n')

verify_displaced_swap_files(unlink_if_clean=False)
cap, opt_rm_map = verify_bump_targets()
ver_blob = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=frozen_ver_bytes).decode('utf-8').strip()
cl_blob = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=frozen_cl_bytes).decode('utf-8').strip()
git_dir = resolve_git_dir('.')
tfd, tmp_idx = tempfile.mkstemp(prefix='flux-bump-idx-', dir=str(git_dir))
os.close(tfd)
commit_msg = f'chore(release): bump version to {new_ver}'
bump_marker = Path('build/artifacts/.bump-commit-intent.json')
sync_entries = {
    ver_file: {'orig_idx_mode': cap[ver_file][1], 'orig_idx_oid': cap[ver_file][2], 'new_mode': cap[ver_file][0], 'new_oid': ver_blob},
    cl_file: {'orig_idx_mode': cap[cl_file][1], 'orig_idx_oid': cap[cl_file][2], 'new_mode': cap[cl_file][0], 'new_oid': cl_blob},
}
for opt_rm, (om, oo) in opt_rm_map.items():
    sync_entries[opt_rm] = {'orig_idx_mode': om, 'orig_idx_oid': oo, 'new_mode': '', 'new_oid': ''}

try:
    os.unlink(tmp_idx)
    iso_env = os.environ.copy()
    iso_env['GIT_INDEX_FILE'] = tmp_idx
    subprocess.run(['git', 'read-tree', base_commit], env=iso_env, check=True)
    subprocess.run(['git', 'update-index', '--cacheinfo', f"{cap[ver_file][0]},{ver_blob},{ver_file}"], env=iso_env, check=True)
    subprocess.run(['git', 'update-index', '--cacheinfo', f"{cap[cl_file][0]},{cl_blob},{cl_file}"], env=iso_env, check=True)
    for opt_rm in sorted(opt_rm_map.keys()):
        subprocess.run(['git', 'update-index', '--force-remove', '--', opt_rm], env=iso_env, check=True)
    tree_oid = subprocess.check_output(['git', 'write-tree'], env=iso_env, text=True).strip()
    allowed = {ver_file.encode(), cl_file.encode(), b'.build_number', b'scripts/increment_version.sh'}
    raw_diff = subprocess.check_output(['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', '-z', base_commit, tree_oid])
    diff_paths = {p for p in raw_diff.split(b'\0') if p}
    if not {ver_file.encode(), cl_file.encode()}.issubset(diff_paths) or (diff_paths - allowed):
        sys.exit(f'❌ Candidate version-bump tree touches unexpected paths ({diff_paths!r}); aborting.')
    new_commit = subprocess.check_output(
        ['git', 'commit-tree', tree_oid, '-p', base_commit, '-m', commit_msg],
        env=iso_env, text=True,
    ).strip()
    if os.environ.get('FLUX_TEST_BUMP_BEFORE_UPDATE_REF_READY_FILE'):
        Path(os.environ['FLUX_TEST_BUMP_BEFORE_UPDATE_REF_READY_FILE']).write_text('ready\n', encoding='utf-8')
    if os.environ.get('FLUX_TEST_BUMP_BEFORE_UPDATE_REF_RELEASE_FILE'):
        dl = time.monotonic() + 10.0
        while time.monotonic() < dl and not Path(os.environ['FLUX_TEST_BUMP_BEFORE_UPDATE_REF_RELEASE_FILE']).exists():
            time.sleep(0.02)
    recheck_cap, recheck_opt = verify_bump_targets()
    verify_displaced_swap_files(unlink_if_clean=False)
    if recheck_cap != cap or recheck_opt != opt_rm_map:
        sys.exit('❌ Concurrent staged index edit detected right before release bump commit; leaving HEAD and index untouched.')
    bump_marker.parent.mkdir(parents=True, exist_ok=True)
    mfd, mtmp = tempfile.mkstemp(prefix='.bump-commit-', suffix='.tmp', dir=str(bump_marker.parent))
    try:
        with os.fdopen(mfd, 'w', encoding='utf-8') as mfh:
            mfh.write(json.dumps({
                'version': new_ver,
                'branch_ref': 'refs/heads/master',
                'old_head': base_commit,
                'new_commit': new_commit,
                'entries': sync_entries,
            }, indent=2, sort_keys=True) + '\n')
            mfh.flush()
            os.fsync(mfh.fileno())
        os.replace(mtmp, bump_marker)
        _bmdfd = os.open(str(bump_marker.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(_bmdfd)
        finally:
            os.close(_bmdfd)
    except BaseException:
        try:
            os.unlink(mtmp)
        except OSError:
            pass
        raise
    advance_branch_ref_checked('.', 'refs/heads/master', new_commit, base_commit, commit_msg)
finally:
    try:
        os.unlink(tmp_idx)
    except OSError:
        pass

if os.environ.get('FLUX_TEST_BUMP_BEFORE_INDEX_SYNC_READY_FILE'):
    Path(os.environ['FLUX_TEST_BUMP_BEFORE_INDEX_SYNC_READY_FILE']).write_text('ready\n', encoding='utf-8')
if os.environ.get('FLUX_TEST_BUMP_BEFORE_INDEX_SYNC_RELEASE_FILE'):
    dl = time.monotonic() + 10.0
    while time.monotonic() < dl and not Path(os.environ['FLUX_TEST_BUMP_BEFORE_INDEX_SYNC_RELEASE_FILE']).exists():
        time.sleep(0.02)

sync_ok, _ = sync_git_index_entries_atomically(
    '.',
    sync_entries,
    lock_timeout=lock_to,
    marker_hint=bump_marker,
    expected_branch_ref='refs/heads/master',
    expected_head_oid=new_commit,
)
if not sync_ok:
    sys.exit(
        f'❌ Committed version bump at {new_commit[:12]}, but timed out waiting for Git index lock; '
        f'retaining {bump_marker} for resume.'
    )
reconciled, stale = verify_live_index_reconciled('.', sync_entries)
if not reconciled:
    sys.exit(f'❌ Live Git index still holds stale pre-commit entry {stale!r}; retaining {bump_marker}.')
bump_marker.unlink(missing_ok=True)
for opt_rm in sorted(opt_rm_map.keys()):
    Path(opt_rm).unlink(missing_ok=True)
verify_displaced_swap_files(unlink_if_clean=True)
print(new_commit)
PY_COMMIT_BUMP
    )
    rm -f "$STAGED_VER_RECOVERY" "$STAGED_CL_RECOVERY" || true

    # Verify committed HEAD has EXACTLY BASE_COMMIT as its sole parent, touches ONLY allowed
    # release paths, matches pre-bump intent, AND passes GitHub/Sparkle notes parity BEFORE
    # creating the tag or retiring the intent record (B9-12, B10-03).
    python3 - "$INTENT_FILE" "$COMMITTED_HEAD" "$NEW_FULL_VERSION" "$VERSIONED_NOTES" <<'PY_VERIFY_COMMITTED_CL'
import hashlib, json, subprocess, sys, tempfile
from pathlib import Path

intent_path, head_oid, version, notes_path = sys.argv[1:5]
intent = json.loads(Path(intent_path).read_text(encoding='utf-8'))
parent_tokens = subprocess.check_output(['git', 'rev-list', '--parents', '-n', '1', head_oid], text=True).strip().split()
if len(parent_tokens) != 2 or parent_tokens[1] != intent.get('base_commit'):
    sys.exit(
        f"❌ Committed release {head_oid[:12]} parents ({parent_tokens[1:]}) do not match pinned base commit "
        f"({intent.get('base_commit')}); aborting before tag."
    )
allowed_paths = {b'.version', b'CHANGELOG.md', b'.build_number', b'scripts/increment_version.sh'}
raw_changed = subprocess.check_output(['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', '-z', parent_tokens[1], head_oid])
changed_paths = {p for p in raw_changed.split(b'\0') if p}
unexpected_paths = sorted(changed_paths - allowed_paths)
if unexpected_paths or not {b'.version', b'CHANGELOG.md'}.issubset(changed_paths):
    sys.exit(f"❌ Committed release {head_oid[:12]} changed unexpected paths ({unexpected_paths!r}); aborting before tag.")

head_ver = subprocess.check_output(['git', 'show', f'{head_oid}:.version'], text=True).strip()
if head_ver != version:
    sys.exit(f"❌ Committed .version ({head_ver}) differs from intended version ({version}); aborting before tag.")
cl_bytes = subprocess.check_output(['git', 'show', f'{head_oid}:CHANGELOG.md'])
cl_sha = hashlib.sha256(cl_bytes).hexdigest()
if cl_sha != intent.get('changelog_sha256'):
    sys.exit(
        f"❌ Committed CHANGELOG.md digest ({cl_sha}) differs from extracted intent ({intent.get('changelog_sha256')}); "
        f"preserving {intent_path} and aborting before tagging."
    )
with tempfile.NamedTemporaryFile(prefix='.committed-cl-', suffix='.md', delete=False) as tf:
    tf.write(cl_bytes)
    tmp_cl = tf.name
try:
    res = subprocess.run(['node', 'scripts/render-release-notes.cjs', '--verify-parity', notes_path, tmp_cl, version], capture_output=True, text=True)
    if res.returncode != 0:
        sys.exit(f"❌ Committed CHANGELOG.md failed release-notes parity check: {res.stderr.strip() or res.stdout.strip()}")
finally:
    Path(tmp_cl).unlink(missing_ok=True)
PY_VERIFY_COMMITTED_CL

    git tag "$TAG" "$COMMITTED_HEAD"
    TAG_OBJECT_OID=$(git rev-parse --verify "refs/tags/$TAG")
    TAG_COMMIT=$(git rev-parse --verify "refs/tags/$TAG^{commit}")
    # B12-12: Keep verified COMMITTED_HEAD as APPROVED_PUSH_COMMIT and require the new peeled tag,
    # HEAD, prep metadata, changelog, and notes to match COMMITTED_HEAD and INTENT_FILE BEFORE retiring intent!
    APPROVED_PUSH_COMMIT="$COMMITTED_HEAD"
    if [ "$TAG_COMMIT" != "$COMMITTED_HEAD" ]; then
        echo "❌ Newly created tag $TAG peeled to $TAG_COMMIT instead of verified commit $COMMITTED_HEAD; preserving intent and aborting." >&2
        exit 1
    fi

    # Persist immutable per-version preparation metadata atomically at tag creation and retire intent file.
    python3 - "build/artifacts/prep-v${NEW_FULL_VERSION}.json" "$NEW_FULL_VERSION" "$TAG" "$COMMITTED_HEAD" "$TAG_OBJECT_OID" "$VERSIONED_NOTES" "$INTENT_FILE" <<'PY'
import hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path

prep_path, version, tag, commit, tag_oid, notes_path, intent_path = sys.argv[1:8]
intent = json.loads(Path(intent_path).read_text(encoding='utf-8'))
head_now = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], text=True).strip()
tag_now_commit = subprocess.check_output(['git', 'rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}'], text=True).strip()
tag_now_oid = subprocess.check_output(['git', 'rev-parse', '--verify', f'refs/tags/{tag}'], text=True).strip()
if head_now != commit or tag_now_commit != commit or tag_now_oid != tag_oid:
    sys.exit(
        f"❌ Ref moved after tagging (expected commit={commit}, tag_oid={tag_oid}; "
        f"got HEAD={head_now}, tag_commit={tag_now_commit}, tag_oid={tag_now_oid}); preserving {intent_path}"
    )
notes_sha = hashlib.sha256(Path(notes_path).read_bytes()).hexdigest()
changelog_sha = hashlib.sha256(subprocess.check_output(['git', 'show', f'{commit}:CHANGELOG.md'])).hexdigest()
if notes_sha != intent.get('notes_sha256') or changelog_sha != intent.get('changelog_sha256'):
    sys.exit(
        f"❌ Final notes/CHANGELOG digest diverged from pre-bump intent in {intent_path}; aborting before retiring intent"
    )
payload = json.dumps({
    'version': version,
    'tag': tag,
    'commit': commit,
    'tag_oid': tag_oid,
    'notes_path': notes_path,
    'notes_sha256': notes_sha,
    'changelog_sha256': changelog_sha,
}, indent=2, sort_keys=True) + '\n'
target = Path(prep_path)
target.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix='.prep-', suffix='.tmp', dir=str(target.parent))
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        f.write(payload)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, target)
    _dfd = os.open(str(target.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
Path(intent_path).unlink(missing_ok=True)
PY
fi

# Re-verify tagged version, pinned push OIDs (branch + tag object), post-tag history, and CHANGELOG digest immediately before pushing (B8-03, B9-02, B10-06, B12-05).
python3 - "build/artifacts/prep-v${NEW_FULL_VERSION}.json" "$NEW_FULL_VERSION" "$TAG" "$TAG_COMMIT" "$TAG_OBJECT_OID" "$APPROVED_PUSH_COMMIT" "$RESUME" <<'PY_PREPUSH'
import hashlib, json, subprocess, sys
from pathlib import Path

prep_path, version, tag, expected_tag_commit, expected_tag_oid, approved_commit, is_resume = sys.argv[1:8]
prep = json.loads(Path(prep_path).read_text(encoding='utf-8'))
head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
tag_oid = subprocess.check_output(['git', 'rev-parse', '--verify', f'refs/tags/{tag}'], text=True).strip()
tag_commit = subprocess.check_output(['git', 'rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}'], text=True).strip()
if tag_oid != expected_tag_oid or tag_commit != expected_tag_commit or prep.get('commit') != tag_commit:
    sys.exit(f"❌ Pre-push tag mismatch for {tag} (expected oid={expected_tag_oid} commit={expected_tag_commit}, got oid={tag_oid} commit={tag_commit})")
if prep.get('tag_oid') and prep.get('tag_oid') != tag_oid:
    sys.exit(f"❌ Pre-push tag object OID ({tag_oid}) differs from frozen prep tag_oid ({prep.get('tag_oid')})")
if head != approved_commit:
    sys.exit(f"❌ Local HEAD ({head}) moved away from approved commit ({approved_commit}) before push; aborting.")
if is_resume != 'true' and approved_commit != tag_commit:
    sys.exit(f"❌ Fresh release approved commit ({approved_commit}) must equal tag commit ({tag_commit}); aborting.")
if subprocess.check_output(['git', 'show', f'{tag_commit}:.version'], text=True).strip() != version:
    sys.exit(f"❌ Pre-push .version in {tag} does not match {version}")
cl_sha = hashlib.sha256(subprocess.check_output(['git', 'show', f'{tag_commit}:CHANGELOG.md'])).hexdigest()
if cl_sha != prep.get('changelog_sha256'):
    sys.exit(f"❌ Pre-push CHANGELOG.md digest mismatch for {tag}")
# R62 RC-F09: Require BOTH frozen versioned notes AND shared release_notes_tmp.md to exist and
# match prep.notes_sha256 immediately before pushing!
expected_notes_sha = str(prep.get('notes_sha256') or '')
versioned_notes_raw = str(prep.get('notes_path') or '').strip()
if not expected_notes_sha or not versioned_notes_raw:
    sys.exit(f"❌ Pre-push prep metadata {prep_path} is missing notes_path or notes_sha256")
for label, np in (('release_notes_tmp.md', Path('release_notes_tmp.md')), (f'versioned notes ({versioned_notes_raw})', Path(versioned_notes_raw))):
    if np.is_symlink() or not np.is_file():
        sys.exit(f"❌ Pre-push {label} missing or non-regular at {np}; aborting before push")
    n_bytes = np.read_bytes()
    if not n_bytes.strip() or hashlib.sha256(n_bytes).hexdigest() != expected_notes_sha:
        sys.exit(f"❌ Pre-push {label} digest differs from frozen preparation digest ({expected_notes_sha}); aborting before push")
PY_PREPUSH
python3 scripts/release-manifest.py verify-history --prep-only "$TAG_COMMIT" "$APPROVED_PUSH_COMMIT"

# B13-01 & B14-03: On --resume when HEAD has a post-tag Portfile commit, validate that outgoing Portfile
# blob against the retained verified digest AND staged tarball BEFORE pushing it to origin/master.
# If the binding is missing or mismatched, hold back the branch push to TAG_COMMIT—and if remote master
# ALREADY sits at our permitted post-tag head APPROVED_PUSH_COMMIT, defer any branch update (never attempt
# a non-fast-forward rewind!) until local MacPorts regeneration and verification complete.
INITIAL_MASTER_PUSH_COMMIT="$APPROVED_PUSH_COMMIT"
PORTFILE_DIGEST_FILE="build/artifacts/.portfile-verified-v${NEW_FULL_VERSION}.sha256"
if [ "$APPROVED_PUSH_COMMIT" != "$TAG_COMMIT" ]; then
    RETAINED_PORTFILE_SHA=""
    if [ -f "$PORTFILE_DIGEST_FILE" ]; then
        RETAINED_PORTFILE_SHA=$(tr -d '[:space:]' < "$PORTFILE_DIGEST_FILE")
    fi
    if [[ "$RETAINED_PORTFILE_SHA" =~ ^[0-9a-f]{64}$ ]] \
        && [ -f "build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz" ] \
        && python3 scripts/release-manifest.py verify-portfile-blob "$APPROVED_PUSH_COMMIT" "$NEW_FULL_VERSION" "$RETAINED_PORTFILE_SHA" "$TAG_COMMIT" >/dev/null 2>&1; then
        INITIAL_MASTER_PUSH_COMMIT="$APPROVED_PUSH_COMMIT"
    else
        echo "ℹ️  Holding back unverified post-tag Portfile commit ${APPROVED_PUSH_COMMIT:0:12} until MacPorts regeneration verifies it."
        INITIAL_MASTER_PUSH_COMMIT="$TAG_COMMIT"
    fi
fi

# Atomically push the EXACT pinned verified commit OID and EXACT tag object OID (never mutable names) to origin (B9-02, B10-06, B13-01, B14-03).
REMOTE_MASTER_BEFORE_PUSH=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
EXPECTED_REMOTE_MASTER_AFTER_INITIAL="$INITIAL_MASTER_PUSH_COMMIT"
if [ "$INITIAL_MASTER_PUSH_COMMIT" = "$TAG_COMMIT" ] && [ -n "$REMOTE_MASTER_BEFORE_PUSH" ] && [ "$REMOTE_MASTER_BEFORE_PUSH" = "$TAG_COMMIT" ]; then
    git push --no-follow-tags origin "${TAG_OBJECT_OID}:refs/tags/$TAG"
elif [ "$INITIAL_MASTER_PUSH_COMMIT" = "$TAG_COMMIT" ] && [ "$APPROVED_PUSH_COMMIT" != "$TAG_COMMIT" ] && [ -n "$REMOTE_MASTER_BEFORE_PUSH" ] && [ "$REMOTE_MASTER_BEFORE_PUSH" = "$APPROVED_PUSH_COMMIT" ]; then
    echo "ℹ️  Remote origin/master already matches permitted post-tag head ${APPROVED_PUSH_COMMIT:0:12}; deferring branch update until MacPorts regeneration completes."
    git push --no-follow-tags origin "${TAG_OBJECT_OID}:refs/tags/$TAG"
    EXPECTED_REMOTE_MASTER_AFTER_INITIAL="$APPROVED_PUSH_COMMIT"
else
    git push --no-follow-tags --atomic origin "${INITIAL_MASTER_PUSH_COMMIT}:refs/heads/master" "${TAG_OBJECT_OID}:refs/tags/$TAG"
fi
REMOTE_MASTER_OID=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
if [ -z "$REMOTE_MASTER_OID" ] || [ "$REMOTE_MASTER_OID" != "$EXPECTED_REMOTE_MASTER_AFTER_INITIAL" ]; then
    echo "❌ Remote origin/master (${REMOTE_MASTER_OID:-<empty>}) does not match expected commit ($EXPECTED_REMOTE_MASTER_AFTER_INITIAL)." >&2
    exit 1
fi
REMOTE_TAG_INFO=$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")
REMOTE_TAG_OID=$(printf '%s\n' "$REMOTE_TAG_INFO" | awk -v ref="refs/tags/$TAG" '$2 == ref {print $1}' | head -n 1)
REMOTE_TAG_COMMIT=$(printf '%s\n' "$REMOTE_TAG_INFO" | awk -v ref="refs/tags/$TAG^{}" '$2 == ref {print $1; found=1} END {if (!found) exit 1}' 2>/dev/null || printf '%s\n' "$REMOTE_TAG_OID")
if [ -z "$REMOTE_TAG_OID" ] || [ "$REMOTE_TAG_OID" != "$TAG_OBJECT_OID" ] || [ -z "$REMOTE_TAG_COMMIT" ] || [ "$REMOTE_TAG_COMMIT" != "$TAG_COMMIT" ]; then
    echo "❌ Remote tag refs/tags/$TAG (oid=${REMOTE_TAG_OID:-<empty>}, commit=${REMOTE_TAG_COMMIT:-<empty>}) does not match pushed tag (oid=$TAG_OBJECT_OID, commit=$TAG_COMMIT)." >&2
    exit 1
fi

echo "🔨 Building project and DMG from exact commit ${TAG_COMMIT:0:12} ($TAG)..."
APP_RECEIPT_PATH="build/artifacts/.release-app-receipt-v${NEW_FULL_VERSION}.json"
rm -f "$APP_RECEIPT_PATH"
if [ "${RELEASE_REMOTE_BUILD:-0}" = 1 ]; then
    RELEASE_APP_PATH=$(FLUX_REMOTE_APP_RECEIPT_OUT="$APP_RECEIPT_PATH" ./scripts/build-release-remotely.sh "refs/tags/$TAG" "$TAG_COMMIT")
    export RELEASE_APP_PATH
    python3 - "$APP_RECEIPT_PATH" "$RELEASE_APP_PATH" "$TAG_COMMIT" "$NEW_FULL_VERSION" <<'PY_CHECK_REMOTE_RECEIPT'
import json, os, re, sys
from pathlib import Path
rp, app_p, exp_commit, exp_ver = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
if rp.is_symlink() or not rp.is_file():
    sys.exit(f"❌ Missing verified remote app receipt {rp}; refusing DMG packaging.")
rec = json.loads(rp.read_text(encoding="utf-8"))
if not isinstance(rec, dict):
    sys.exit(f"❌ Malformed remote app receipt {rp}.")
if rec.get("commit") != exp_commit or rec.get("version") != exp_ver:
    sys.exit(f"❌ Remote app receipt {rp} commit/version mismatch (got commit={rec.get('commit')!r}, version={rec.get('version')!r}).")
if not re.fullmatch(r"[0-9]+", str(rec.get("run_id") or "")):
    sys.exit(f"❌ Remote app receipt {rp} missing valid run_id ({rec.get('run_id')!r}).")
if not re.fullmatch(r"[0-9a-f]{64}", str(rec.get("app_tree_sha256") or "")):
    sys.exit(f"❌ Remote app receipt {rp} missing valid app_tree_sha256.")
if os.path.realpath(str(rec.get("app_path") or "")) != os.path.realpath(app_p):
    sys.exit(f"❌ Remote app receipt {rp} path ({rec.get('app_path')!r}) disagrees with returned app ({app_p!r}).")
PY_CHECK_REMOTE_RECEIPT
else
    # Never inherit an unverified ambient RELEASE_APP_PATH or build from a working tree containing untracked files.
    unset RELEASE_APP_PATH
    ISOLATED_BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/flux-release-build-v${NEW_FULL_VERSION}.XXXXXX")
    echo "📂 Extracting clean isolated checkout of ${TAG_COMMIT:0:12} into $ISOLATED_BUILD_DIR..."
    git archive "$TAG_COMMIT" | tar -x -C "$ISOLATED_BUILD_DIR"
    (
        cd "$ISOLATED_BUILD_DIR"
        make generate
        xcodebuild build \
            -project FluxMarkdown.xcodeproj \
            -scheme Markdown \
            -configuration Release \
            -destination 'generic/platform=macOS' \
            ARCHS='arm64 x86_64' \
            ONLY_ACTIVE_ARCH=NO \
            CONFIGURATION_BUILD_DIR="$ISOLATED_BUILD_DIR/build/release" \
            CODE_SIGN_IDENTITY=- \
            -quiet
    )
    RELEASE_APP_PATH="$ISOLATED_BUILD_DIR/build/release/FluxMarkdown.app"
    ./scripts/verify-release-entitlements.sh --expected-version "$NEW_FULL_VERSION" "$RELEASE_APP_PATH"
    # B24-09: Verify BOTH host and Quick Look extension renderer asset closures on the locally built
    # bundles BEFORE packaging a DMG (matching .github/workflows/release-build.yml)!
    LOCAL_RENDERER_REF="$ISOLATED_BUILD_DIR/web-renderer"
    if [ ! -d "$LOCAL_RENDERER_REF/node_modules/@mathjax/mathjax-newcm-font" ]; then
        LOCAL_RENDERER_REF="$PWD/web-renderer"
    fi
    python3 "$ISOLATED_BUILD_DIR/scripts/issue64/asset-closure.py" \
        "$RELEASE_APP_PATH" \
        --extension-bundle "$RELEASE_APP_PATH/Contents/PlugIns/MarkdownPreview.appex" \
        --renderer-dir "$LOCAL_RENDERER_REF" \
        --reference-dist "$ISOLATED_BUILD_DIR/web-renderer/dist"
    python3 - "$RELEASE_APP_PATH" "$APP_RECEIPT_PATH" "$TAG_COMMIT" "$NEW_FULL_VERSION" <<'PY_WRITE_LOCAL_RECEIPT'
import hashlib, json, os, sys, tempfile
from pathlib import Path
app_p, out_p, commit, ver = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]
def _app_tree_digest(root: Path) -> str:
    if root.is_symlink() or not root.is_dir():
        raise SystemExit(f"❌ Invalid app bundle directory: {root}")
    h = hashlib.sha256()
    def _onerr(exc: OSError) -> None:
        raise exc
    for cur_dir, dirnames, filenames in os.walk(root, topdown=True, followlinks=False, onerror=_onerr):
        dirnames.sort(); filenames.sort()
        cur_p = Path(cur_dir)
        for name in dirnames + filenames:
            fp = cur_p / name
            rel = fp.relative_to(root).as_posix()
            st = os.lstat(fp)
            h.update(rel.encode("utf-8", "surrogateescape") + b"\0")
            if os.path.islink(fp):
                h.update(b"L" + os.readlink(fp).encode("utf-8", "surrogateescape") + b"\0")
            elif os.path.isdir(fp):
                h.update(b"D\0")
            elif os.path.isfile(fp):
                ex = "x" if (st.st_mode & 0o111) else "-"
                fh = hashlib.sha256()
                with open(fp, "rb") as fobj:
                    for chunk in iter(lambda: fobj.read(65536), b""):
                        fh.update(chunk)
                h.update(f"F:{ex}:{st.st_size}:".encode("ascii") + fh.digest() + b"\0")
            else:
                raise SystemExit(f"❌ Unsupported special file in app bundle: {fp}")
    return h.hexdigest()
out_p.parent.mkdir(parents=True, exist_ok=True)
rec = {
    "source": "local",
    "commit": commit,
    "version": ver,
    "app_path": str(app_p.resolve()),
    "app_tree_sha256": _app_tree_digest(app_p),
}
fd, tmp = tempfile.mkstemp(prefix=f".{out_p.name}.", suffix=".tmp", dir=str(out_p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(rec, indent=2, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, out_p)
    _dfd = os.open(str(out_p.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)
except BaseException:
    try: os.unlink(tmp)
    except OSError: pass
    raise
PY_WRITE_LOCAL_RECEIPT
    export RELEASE_APP_PATH
fi

# Package directly into a private version-specific DMG path from pinned release commit inputs so
# standalone `make dmg` or uncommitted working-tree installer edits can never taint the release DMG (B10-04, B10-07, B23-01).
VERSIONED_ARTIFACT_DIR="build/artifacts/v${NEW_FULL_VERSION}"
mkdir -p "$VERSIONED_ARTIFACT_DIR"
VERSIONED_DMG_PATH="${VERSIONED_ARTIFACT_DIR}/FluxMarkdown.dmg"
DMG_DIGEST_FILE="build/artifacts/.dmg-verified-v${NEW_FULL_VERSION}.json"
# B29-01 & B32-05: Preserve any committed $DMG_DIGEST_FILE through create_dmg.sh intent reconciliation
# and pass verified RELEASE_APP_RECEIPT so create_dmg.sh verifies the exact app tree digest on BOTH
# the private staged copy AND the mounted DMG before accepting the DMG digest!
RELEASE_HOLDING_LOCK=1 RELEASE_PACKAGE_COMMIT="$TAG_COMMIT" RELEASE_APP_COMMIT="$TAG_COMMIT" RELEASE_APP_RECEIPT="$APP_RECEIPT_PATH" RELEASE_DMG_OUTPUT="$VERSIONED_DMG_PATH" FLUX_DMG_DIGEST_OUT="$DMG_DIGEST_FILE" ./scripts/create_dmg.sh

if [ ! -f "$VERSIONED_DMG_PATH" ]; then
    echo "❌ Error: Versioned DMG not found at $VERSIONED_DMG_PATH" >&2
    exit 1
fi
# B23-01: Read the exact verified packaging digest from FLUX_DMG_DIGEST_OUT (fail closed if missing/mismatched)
# and pass it into release-manifest.py write so an intervening swap before manifest creation is rejected!
VERIFIED_DMG_SHA256=$(python3 - "$DMG_DIGEST_FILE" "$VERSIONED_DMG_PATH" <<'PY_READ_DMG_SHA'
import hashlib, json, os, re, sys
from pathlib import Path
dp, expected_path = Path(sys.argv[1]), sys.argv[2]
if not dp.is_file() or dp.is_symlink():
    sys.exit(f"❌ Missing verified DMG digest file {dp}; refusing manifest creation.")
rec = json.loads(dp.read_text(encoding="utf-8"))
if not isinstance(rec, dict):
    sys.exit(f"❌ Malformed verified DMG digest file {dp}")
sha = str(rec.get("sha256") or "").strip().lower()
rec_path = str(rec.get("dmg_path") or "").strip()
if not re.fullmatch(r"[0-9a-f]{64}", sha):
    sys.exit(f"❌ Invalid SHA-256 in {dp}: {sha!r}")
if os.path.realpath(rec_path) != os.path.realpath(expected_path):
    sys.exit(f"❌ Verified DMG digest path {rec_path!r} does not match expected {expected_path!r}")
actual_sha = hashlib.sha256(Path(expected_path).read_bytes()).hexdigest()
if actual_sha != sha:
    sys.exit(f"❌ Versioned DMG {expected_path} changed immediately after packaging ({actual_sha} != {sha})")
print(sha)
PY_READ_DMG_SHA
)
# Refresh convenience copy atomically while the manifest binds strictly to $VERSIONED_DMG_PATH (B10-04).
TMP_SHARED_DMG=$(mktemp "build/artifacts/.FluxMarkdown.dmg.XXXXXX")
cp -f "$VERSIONED_DMG_PATH" "$TMP_SHARED_DMG"
mv -f "$TMP_SHARED_DMG" "$DMG_PATH"
# R41 F-02: Stage release_notes.md beside the destination, refuse unexpected destination types
# (symlinks/directories), verify frozen SHA-256 digest, and atomically replace directory entry
# so hard links or symlinks at destination can never corrupt external files!
python3 - "release_notes_tmp.md" "$VERSIONED_ARTIFACT_DIR/release_notes.md" <<'PY_STAGE_RELEASE_NOTES'
import hashlib, os, stat, sys, tempfile
from pathlib import Path

src_path = Path(sys.argv[1])
dst_path = Path(sys.argv[2])

try:
    src_st = os.lstat(src_path)
except OSError as exc:
    sys.exit(f"❌ Missing release notes source {src_path}: {exc}")
if stat.S_ISLNK(src_st.st_mode) or not stat.S_ISREG(src_st.st_mode):
    sys.exit(f"❌ Refusing non-regular release notes source {src_path}")

if os.path.lexists(dst_path):
    dst_st = os.lstat(dst_path)
    if stat.S_ISLNK(dst_st.st_mode) or not stat.S_ISREG(dst_st.st_mode):
        sys.exit(f"❌ Refusing unexpected destination type at {dst_path} (symlink or non-regular file)")

raw = src_path.read_bytes()
expected_sha = hashlib.sha256(raw).hexdigest()
fd, tmp_name = tempfile.mkstemp(prefix=".release_notes.md.", suffix=".tmp", dir=str(dst_path.parent))
tmp_path = Path(tmp_name)
try:
    try:
        view = memoryview(raw)
        total = 0
        while total < len(raw):
            n = os.write(fd, view[total:])
            if n <= 0:
                raise OSError("short write staging release_notes.md")
            total += n
        os.fsync(fd)
    finally:
        os.close(fd)
    staged_sha = hashlib.sha256(tmp_path.read_bytes()).hexdigest()
    if staged_sha != expected_sha:
        raise OSError(f"staged release_notes.md digest mismatch ({staged_sha} != {expected_sha})")
    os.replace(tmp_path, dst_path)
    _dfd = os.open(str(dst_path.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)
except Exception as exc:
    try:
        tmp_path.unlink()
    except OSError:
        pass
    sys.exit(f"❌ Failed to stage release notes to {dst_path}: {exc}")
PY_STAGE_RELEASE_NOTES

echo "📦 Building MacPorts source tarball..."
MACPORTS_TARBALL="build/artifacts/FluxMarkdown-${NEW_FULL_VERSION}-macports-source.tar.gz"
PORTFILE_PUSH_COMMIT="$APPROVED_PUSH_COMMIT"
# B02: Require local HEAD to still equal the approved pre-build parent BEFORE generating or
# committing macports/Portfile so an intervening commit on master never becomes a release parent!
CURRENT_MASTER_HEAD=$(git rev-parse --verify HEAD)
if [ "$CURRENT_MASTER_HEAD" != "$APPROVED_PUSH_COMMIT" ]; then
    echo "❌ Error: Local HEAD ($CURRENT_MASTER_HEAD) moved away from approved release parent ($APPROVED_PUSH_COMMIT) before MacPorts Portfile update; leaving master untouched." >&2
    exit 1
fi
PORTFILE_DIGEST_FILE="build/artifacts/.portfile-verified-v${NEW_FULL_VERSION}.sha256"
# B14-02: Refuse to overwrite or commit concurrent working-tree / staged edits to macports/Portfile.
if [ -n "$(git status --porcelain=v1 -- macports/Portfile)" ]; then
    echo "❌ Error: macports/Portfile has local unstaged or staged edits; preserving your changes and aborting release preparation." >&2
    exit 1
fi
# B14-03: Preserve the last verified tarball and digest receipt until a replacement pair and
# manifest are durable; write the new digest atomically only after export succeeds!
PORTFILE_INTENT_FILE="build/artifacts/.portfile-export-intent-v${NEW_FULL_VERSION}.json"
if RELEASE_HOLDING_LOCK=1 FLUX_PORTFILE_DIGEST_OUT="$PORTFILE_DIGEST_FILE" FLUX_PORTFILE_INTENT_OUT="$PORTFILE_INTENT_FILE" ./scripts/create_macports_tarball.sh "$NEW_FULL_VERSION" --commit "$TAG_COMMIT"; then
    echo "✅ MacPorts tarball created: $MACPORTS_TARBALL"
    EXPECTED_PORTFILE_SHA=""
    if [ -f "$PORTFILE_DIGEST_FILE" ]; then
        EXPECTED_PORTFILE_SHA=$(tr -d '[:space:]' < "$PORTFILE_DIGEST_FILE")
    fi
    if [ -f "macports/Portfile" ]; then
        STAGED_OTHER=$(git diff --cached --name-only | awk '$0 != "macports/Portfile" && $0 != ""')
        if [ -n "$STAGED_OTHER" ]; then
            echo "❌ Error: Unrelated staged files detected before committing macports/Portfile:" >&2
            printf '%s\n' "$STAGED_OTHER" >&2
            exit 1
        fi
        if ! git diff --quiet -- macports/Portfile || ! git diff --cached --quiet -- macports/Portfile; then
            # B25-16 & B02: Verify HEAD still equals the approved parent OID, verify full stage-0
            # entry (mode + blob) against that exact parent immediately at commit time, construct
            # the tree and commit from approved_parent, and compare-and-swap master against approved_parent!
            PORTFILE_PUSH_COMMIT=$(python3 - "$TAG" "$EXPECTED_PORTFILE_SHA" "$APPROVED_PUSH_COMMIT" <<'PY_COMMIT_PF'
import hashlib, json, os, re, subprocess, sys, tempfile
from pathlib import Path

tag, expected_sha, approved_parent = sys.argv[1:4]
path_s = 'macports/Portfile'
pf_bytes = Path(path_s).read_bytes()
actual_sha = hashlib.sha256(pf_bytes).hexdigest()
if expected_sha and (not re.fullmatch(r'[0-9a-f]{64}', expected_sha) or actual_sha != expected_sha):
    sys.exit(f'❌ Working {path_s} ({actual_sha[:12]}) differs from verified digest ({expected_sha[:12]}); refusing commit.')

def git_out(*args: str) -> str:
    return subprocess.check_output(['git', *args], text=True)

def verify_stage0(parent_oid: str) -> tuple[str, str, str]:
    tree_lines = [l for l in git_out('ls-tree', parent_oid, '--', path_s).splitlines() if l.strip()]
    if len(tree_lines) != 1:
        sys.exit(f'❌ Unexpected parent tree entry for {path_s} at {parent_oid[:12]}: {tree_lines!r}')
    head_meta = tree_lines[0].split('\t', 1)[0].split()
    head_mode, head_oid = head_meta[0], head_meta[2]
    stage_lines = [l for l in git_out('ls-files', '--stage', '--', path_s).splitlines() if l.strip()]
    if len(stage_lines) != 1:
        sys.exit(f'❌ Unmerged or unexpected git index state for {path_s}: {stage_lines!r}')
    idx_meta = stage_lines[0].split('\t', 1)[0].split()
    if len(idx_meta) < 3 or idx_meta[2] != '0':
        sys.exit(f'❌ Non-stage-0 git index entry for {path_s}: {stage_lines[0]!r}')
    idx_mode, idx_oid = idx_meta[0], idx_meta[1]
    if idx_mode != head_mode:
        sys.exit(f'❌ Staged index mode of {path_s} ({idx_mode}) differs from approved parent mode ({head_mode}); preserving staged edit.')
    if idx_oid != head_oid:
        staged_bytes = subprocess.check_output(['git', 'show', f':0:{path_s}'])
        if staged_bytes != pf_bytes:
            sys.exit(f'❌ Staged index contents of {path_s} differ from verified release bytes; preserving staged edit.')
    return head_mode, idx_mode, idx_oid

old_head = git_out('rev-parse', '--verify', 'HEAD').strip()
if old_head != approved_parent:
    sys.exit(
        f'❌ Local HEAD ({old_head[:12]}) moved away from approved release parent ({approved_parent[:12]}); '
        'refusing to create Portfile commit on unapproved history.'
    )
head_mode, orig_idx_mode, orig_idx_oid = verify_stage0(approved_parent)
blob_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input=pf_bytes).decode('utf-8').strip()
git_dir = Path(git_out('rev-parse', '--git-dir').strip())
tfd, tmp_idx = tempfile.mkstemp(prefix='flux-isolated-idx-', dir=str(git_dir))
os.close(tfd)
msg = f'chore(macports): update Portfile checksums for {tag}'
try:
    os.unlink(tmp_idx)
    iso_env = os.environ.copy()
    iso_env['GIT_INDEX_FILE'] = tmp_idx
    subprocess.run(['git', 'read-tree', approved_parent], env=iso_env, check=True)
    subprocess.run(['git', 'update-index', '--cacheinfo', f'{head_mode},{blob_oid},{path_s}'], env=iso_env, check=True)
    tree_oid = subprocess.check_output(['git', 'write-tree'], env=iso_env, text=True).strip()
    new_commit = subprocess.check_output(['git', 'commit-tree', tree_oid, '-p', approved_parent, '-m', msg], env=iso_env, text=True).strip()
    if git_out('rev-parse', '--verify', 'HEAD').strip() != approved_parent:
        sys.exit(
            f'❌ Local HEAD moved away from approved release parent ({approved_parent[:12]}) right before commit; '
            'leaving master untouched.'
        )
    _, pre_m, pre_o = verify_stage0(approved_parent)
    if (pre_m, pre_o) != (orig_idx_mode, orig_idx_oid):
        sys.exit(f'❌ Concurrent staged index edit on {path_s} right before commit; leaving HEAD and index untouched.')
    pf_marker = Path('build/artifacts/.portfile-commit-intent.json')
    pf_marker.parent.mkdir(parents=True, exist_ok=True)
    mfd, mtmp = tempfile.mkstemp(prefix='.pf-commit-', suffix='.tmp', dir=str(pf_marker.parent))
    try:
        with os.fdopen(mfd, 'w', encoding='utf-8') as mfh:
            mfh.write(json.dumps({
                'path': path_s,
                'old_head': approved_parent,
                'new_commit': new_commit,
                'head_mode': head_mode,
                'blob_oid': blob_oid,
                'orig_idx_mode': orig_idx_mode,
                'orig_idx_oid': orig_idx_oid,
                'expected_sha256': hashlib.sha256(pf_bytes).hexdigest(),
            }, sort_keys=True) + '\n')
            mfh.flush()
            os.fsync(mfh.fileno())
        os.replace(mtmp, pf_marker)
        _mdfd = os.open(str(pf_marker.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(_mdfd)
        finally:
            os.close(_mdfd)
    except BaseException:
        try:
            os.unlink(mtmp)
        except OSError:
            pass
        raise
    _gis_pre = {}
    if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
        exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_pre)
    elif Path('scripts/release-repo-guard.sh').is_file() and not Path('scripts/git_index_sync.py').is_file():
        _g_txt_pre = Path('scripts/release-repo-guard.sh').read_text(encoding='utf-8')
        _gm_pre = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC(?:\n|$)", _g_txt_pre, re.S)
        if not _gm_pre:
            raise RuntimeError('scripts/release-repo-guard.sh missing PY_GIT_INDEX_SYNC')
        exec(_gm_pre.group(1), _gis_pre)
    else:
        sys.path.insert(0, str(Path('scripts').resolve()))
        import git_index_sync as _gis_mod_pre
        _gis_pre = vars(_gis_mod_pre)
    lock_to_pre = _gis_pre['parse_git_index_lock_timeout']()
    _gis_pre['advance_branch_ref_checked']('.', 'refs/heads/master', new_commit, approved_parent, msg)
    if os.environ.get('FLUX_TEST_STOP_AFTER_PORTFILE_UPDATE_REF') == '1':
        os._exit(96)
finally:
    try:
        os.unlink(tmp_idx)
    except OSError:
        pass
_gis_ns = {}
if os.environ.get('FLUX_GIT_INDEX_SYNC_PY'):
    exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], _gis_ns)
elif Path('scripts/release-repo-guard.sh').is_file() and not Path('scripts/git_index_sync.py').is_file():
    _g_txt = Path('scripts/release-repo-guard.sh').read_text(encoding='utf-8')
    _gm = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC(?:\n|$)", _g_txt, re.S)
    if not _gm:
        raise RuntimeError('scripts/release-repo-guard.sh missing PY_GIT_INDEX_SYNC')
    exec(_gm.group(1), _gis_ns)
else:
    sys.path.insert(0, str(Path('scripts').resolve()))
    import git_index_sync as _gis_mod
    _gis_ns = vars(_gis_mod)
sync_git_index_entries_atomically = _gis_ns['sync_git_index_entries_atomically']
verify_live_index_reconciled = _gis_ns['verify_live_index_reconciled']
if os.environ.get('FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_READY_FILE'):
    Path(os.environ['FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_READY_FILE']).write_text('ready\n', encoding='utf-8')
if os.environ.get('FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_RELEASE_FILE'):
    import time as _t_pf
    _dl_pf = _t_pf.monotonic() + 10.0
    while _t_pf.monotonic() < _dl_pf and not Path(os.environ['FLUX_TEST_PORTFILE_BEFORE_INDEX_SYNC_RELEASE_FILE']).exists():
        _t_pf.sleep(0.02)
pf_marker_p = Path('build/artifacts/.portfile-commit-intent.json')
sync_entries = {
    path_s: {
        'orig_idx_mode': orig_idx_mode,
        'orig_idx_oid': orig_idx_oid,
        'new_mode': head_mode,
        'new_oid': blob_oid,
    }
}
lock_to = _gis_ns['parse_git_index_lock_timeout']()
sync_ok, _ = sync_git_index_entries_atomically(
    '.', sync_entries, lock_timeout=lock_to, marker_hint=pf_marker_p,
    expected_branch_ref='refs/heads/master', expected_head_oid=new_commit,
)
if not sync_ok:
    sys.exit(
        f'❌ Committed {path_s} at {new_commit[:12]}, but timed out waiting for Git index lock; '
        f'retaining {pf_marker_p} for resume.'
    )
reconciled, stale_paths = verify_live_index_reconciled('.', sync_entries)
if not reconciled:
    sys.exit(
        f'❌ Committed {path_s} at {new_commit[:12]}, but live Git index remains stale for {stale_paths!r}; '
        f'retaining {pf_marker_p} for resume before pushing.'
    )
try:
    pf_marker_p.unlink(missing_ok=True)
except OSError:
    pass
print(new_commit)
PY_COMMIT_PF
            )
            # B12-05, B12-14, B14-02: Verify prep-only post-tag history AND validate the exact committed
            # Portfile Git blob against independent tag derivation, frozen exporter digest, and final tarball!
            python3 scripts/release-manifest.py verify-history --prep-only "$TAG_COMMIT" "$PORTFILE_PUSH_COMMIT"
            python3 scripts/release-manifest.py verify-portfile-blob "$PORTFILE_PUSH_COMMIT" "$NEW_FULL_VERSION" "$EXPECTED_PORTFILE_SHA" "$TAG_COMMIT"
            git push --no-follow-tags origin "${PORTFILE_PUSH_COMMIT}:refs/heads/master"
            REMOTE_AFTER_PF=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
            if [ -z "$REMOTE_AFTER_PF" ] || [ "$REMOTE_AFTER_PF" != "$PORTFILE_PUSH_COMMIT" ]; then
                echo "❌ Remote origin/master (${REMOTE_AFTER_PF:-<empty>}) does not match pushed Portfile commit ($PORTFILE_PUSH_COMMIT)." >&2
                exit 1
            fi
            echo "✅ macports/Portfile committed"
        else
            python3 scripts/release-manifest.py verify-portfile-blob "$PORTFILE_PUSH_COMMIT" "$NEW_FULL_VERSION" "$EXPECTED_PORTFILE_SHA" "$TAG_COMMIT"
            if [ "$PORTFILE_PUSH_COMMIT" != "$REMOTE_MASTER_OID" ]; then
                git push --no-follow-tags origin "${PORTFILE_PUSH_COMMIT}:refs/heads/master"
                REMOTE_AFTER_PF=$(git ls-remote origin refs/heads/master | awk '$2 == "refs/heads/master" {print $1}' | head -n 1)
                if [ -z "$REMOTE_AFTER_PF" ] || [ "$REMOTE_AFTER_PF" != "$PORTFILE_PUSH_COMMIT" ]; then
                    echo "❌ Remote origin/master (${REMOTE_AFTER_PF:-<empty>}) does not match pushed Portfile commit ($PORTFILE_PUSH_COMMIT)." >&2
                    exit 1
                fi
            fi
        fi
    fi
    # Retain $PORTFILE_DIGEST_FILE until manifest is durable (removed cleanly below after manifest write).
else
    # Keep any previously verified $PORTFILE_DIGEST_FILE intact so --resume still recognizes an
    # already-pushed verified Portfile commit without trying to rewind origin/master (B14-03).
    echo "❌ MacPorts tarball creation failed; release preparation stopped" >&2
    exit 1
fi

python3 scripts/release-manifest.py write \
    --target-commit "$PORTFILE_PUSH_COMMIT" \
    --expected-dmg-path "$VERSIONED_DMG_PATH" \
    --expected-dmg-sha256 "$VERIFIED_DMG_SHA256"
rm -f "$PORTFILE_DIGEST_FILE" "$DMG_DIGEST_FILE" || true
# Default to prepare-only so final artifacts are always verified before public release.
if [ "${RELEASE_PREPARE_ONLY:-1}" != 0 ]; then
    echo "Release artifacts prepared for v$NEW_FULL_VERSION. Validate installation, then run ./scripts/publish-release.sh --expected-version $NEW_FULL_VERSION."
    exit 0
fi
# Clean up temporary build checkout and release all release locks BEFORE handing off to
# publish-release.sh so combined preparation + publication never self-deadlocks (B8-04).
trap - EXIT
cleanup
exec ./scripts/publish-release.sh --expected-version "$NEW_FULL_VERSION"
