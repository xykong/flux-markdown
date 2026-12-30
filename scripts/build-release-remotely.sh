#!/bin/bash
# Build this exact commit using the pinned macOS 11-capable CI toolchain.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

# B33-16 & R53 F-02: Support locked per-identity removal of a confirmed-absent unresolved dispatch
# token bound to the verified physical checkout root (never `$PWD`), rejecting redirected Git
# environments, cross-checkout invocations, and non-default Git index overrides before touching state.
if [ "${1:-}" = "--clear-pending-intent" ]; then
    require_unredirected_release_checkout_or_subdir "$SCRIPT_DIR/.." "remote release build cleanup"
    VERIFIED_CHECKOUT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
    shift
    if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
        echo "Usage: build-release-remotely.sh --clear-pending-intent VERSION COMMIT DISPATCH_TOKEN [REPO]" >&2
        exit 2
    fi
    clr_version="$1"
    clr_commit="$2"
    clr_token="$3"
    clr_repo="${4:-}"
    if ! [[ "$clr_version" =~ ^[A-Za-z0-9._-]+$ ]] || [[ "$clr_version" == *".."* ]]; then
        echo "❌ Invalid version argument '$clr_version' for --clear-pending-intent." >&2
        exit 2
    fi
    if [ -z "$clr_repo" ]; then
        resolve_canonical_release_repo
        clr_repo="$TARGET_REPO"
    fi
    clr_state_file="$VERIFIED_CHECKOUT_ROOT/build/artifacts/remote-build-run-v${clr_version}.json"
    exec python3 - "$clr_state_file" "$clr_repo" "$clr_version" "$clr_commit" "$clr_token" <<'PY_CLEAR_PENDING'
import errno, fcntl, json, os, sys, tempfile, time
from pathlib import Path

state_path = Path(sys.argv[1])
repo, version, commit, token = sys.argv[2:6]
key = f'{repo.lower()}|{version}|{commit}'
if not state_path.exists() and not state_path.is_symlink():
    sys.stderr.write(f'ℹ️  No remote build state file at {state_path}; nothing to clear.\n')
    raise SystemExit(0)

lock_path = state_path.with_suffix(state_path.suffix + '.lock')
lock_path.parent.mkdir(parents=True, exist_ok=True)
fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
try:
    deadline = time.monotonic() + 30.0
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except OSError as exc:
            if exc.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
                raise
            rem = deadline - time.monotonic()
            if rem <= 0:
                sys.stderr.write(f'❌ Timed out waiting for remote state lock {lock_path}.\n')
                raise SystemExit(124)
            time.sleep(min(0.05, rem))

    if state_path.is_symlink() or not state_path.is_file():
        sys.stderr.write(f'❌ State path {state_path} is not a regular file.\n')
        raise SystemExit(1)
    saved = json.loads(state_path.read_text(encoding='utf-8'))
    if not isinstance(saved, dict):
        sys.stderr.write(f'❌ State file {state_path} is not a JSON object.\n')
        raise SystemExit(1)
    if not all(isinstance(saved.get(k), str) and saved.get(k) for k in ('version', 'commit', 'repo')):
        sys.stderr.write(f'❌ State file {state_path} is missing required version/commit/repo fields; preserving untouched.\n')
        raise SystemExit(1)
    def _extract(obj):
        rec = {
            k: obj[k]
            for k in ('version', 'ref', 'commit', 'repo', 'dispatch_state', 'dispatch_token', 'dispatch_started_at', 'run_id', 'run_url')
            if k in obj
        }
        if isinstance(rec.get('repo'), str):
            rec['repo'] = rec['repo'].strip().lower()
        return rec
    def _id_key(r, v, c):
        return f'{r.strip().lower()}|{v}|{c}'
    records = {}
    raw_map = saved.get('by_identity')
    if raw_map is not None:
        if not isinstance(raw_map, dict) or not raw_map:
            sys.stderr.write(f'❌ State file {state_path} has invalid by_identity map; preserving untouched.\n')
            raise SystemExit(1)
        for mk, entry in raw_map.items():
            if not isinstance(mk, str) or not isinstance(entry, dict):
                sys.stderr.write(f'❌ Malformed by_identity entry {mk!r}; preserving untouched.\n')
                raise SystemExit(1)
            if not all(isinstance(entry.get(k), str) and entry.get(k) for k in ('version', 'commit', 'repo')):
                sys.stderr.write(f'❌ by_identity entry {mk!r} missing required version/commit/repo fields; preserving untouched.\n')
                raise SystemExit(1)
            raw_mk = f"{entry['repo']}|{entry['version']}|{entry['commit']}"
            exp_mk = _id_key(entry['repo'], entry['version'], entry['commit'])
            if mk != raw_mk and mk != exp_mk:
                sys.stderr.write(f'❌ by_identity key {mk!r} disagrees with entry identity {exp_mk!r}; preserving untouched.\n')
                raise SystemExit(1)
            if exp_mk in records:
                sys.stderr.write(f'❌ Duplicate normalized identity collision for {exp_mk!r} in {state_path}; preserving untouched.\n')
                raise SystemExit(1)
            records[exp_mk] = _extract(entry)
    top_key = _id_key(saved['repo'], saved['version'], saved['commit'])
    top_flat = _extract(saved)
    if raw_map is not None:
        if top_key not in records:
            sys.stderr.write(f'❌ Top-level state projection {top_key!r} is absent from by_identity; preserving untouched.\n')
            raise SystemExit(1)
        if records[top_key] != top_flat:
            sys.stderr.write(f'❌ Top-level state projection for {top_key!r} disagrees with by_identity entry; preserving untouched.\n')
            raise SystemExit(1)
    else:
        records[top_key] = top_flat

    matched_keys = [
        mk for mk, entry in records.items()
        if entry['repo'].lower() == repo.strip().lower() and entry['version'] == version and entry['commit'] == commit
    ]
    if len(matched_keys) > 1:
        sys.stderr.write(f'❌ Ambiguous duplicate identity entries for ({repo}, v{version}, {commit[:12]}) in {state_path}; preserving untouched.\n')
        raise SystemExit(1)
    if not matched_keys:
        sys.stderr.write(f'❌ No entry for identity ({repo}, v{version}, {commit[:12]}) in {state_path}.\n')
        raise SystemExit(1)
    matched_key = matched_keys[0]
    target = records[matched_key]
    if target.get('dispatch_state') != 'dispatching' or target.get('dispatch_token') != token or target.get('run_id'):
        sys.stderr.write(
            f'❌ Entry for {commit[:12]} is not an unresolved pending dispatch matching token {token!r} '
            f'(state={target.get("dispatch_state")!r}, run_id={target.get("run_id")!r}); refusing to remove.\n'
        )
        raise SystemExit(1)

    def _fsync_dir_clear(dir_path):
        dfd = os.open(str(dir_path), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)

    records.pop(matched_key)
    if not records:
        if state_path.exists() or state_path.is_symlink():
            state_path.unlink()
            _fsync_dir_clear(state_path.parent)
    else:
        chosen_key = sorted(records.keys())[0]
        payload = dict(records[chosen_key])
        payload['by_identity'] = {k: dict(records[k]) for k in sorted(records.keys())}
        tfd, tname = tempfile.mkstemp(prefix=f'.{state_path.name}.', suffix='.tmp', dir=str(state_path.parent))
        try:
            with os.fdopen(tfd, 'w', encoding='utf-8') as tfh:
                tfh.write(json.dumps(payload, indent=2, sort_keys=True) + '\n')
                tfh.flush()
                os.fsync(tfh.fileno())
            os.replace(tname, state_path)
        except BaseException:
            try:
                os.unlink(tname)
            except OSError:
                pass
            raise
        _fsync_dir_clear(state_path.parent)
    sys.stderr.write(
        f'✅ Cleared unresolved dispatch token {token} for {commit[:12]}; '
        f'preserved {len(records)} remaining identity record(s) in {state_path}.\n'
    )
finally:
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)
PY_CLEAR_PENDING
fi

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "${1:-}" ] || { [ "$#" -eq 2 ] && [ -z "${2:-}" ]; }; then
    echo "Usage: build-release-remotely.sh REF [EXPECTED_COMMIT]" >&2
    exit 2
fi
ref="$1"
pinned_commit="${2:-}"
# B18-08: Parse and validate the shared deadline BEFORE any GitHub access preflight so a stalled
# repository lookup can never bypass RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS and hold release locks!
deadline_seconds="${RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS:-1800}"
if ! python3 - "$deadline_seconds" <<'PY_CHK_TIMEOUT'
import math, sys
try:
    val = float(sys.argv[1])
except Exception:
    raise SystemExit(1)
if not math.isfinite(val) or val <= 0 or val > 14400:
    raise SystemExit(1)
PY_CHK_TIMEOUT
then
    echo "❌ Invalid RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='$deadline_seconds' (expected finite number in (0, 14400])." >&2
    exit 1
fi

# R51 F-02: Reject redirected Git environments and bind all ref reads, state files, and
# output paths to the verified physical checkout root BEFORE repository resolution or dispatch.
require_unredirected_release_checkout "$SCRIPT_DIR/.." "remote release build"
VERIFIED_CHECKOUT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

resolve_canonical_release_repo
verify_origin_matches_target_repo

expected_commit=$(git rev-parse --verify "$ref^{commit}")
if [ -n "$pinned_commit" ]; then
    pinned_resolved=$(git rev-parse --verify "${pinned_commit}^{commit}")
    if [ "$expected_commit" != "$pinned_resolved" ]; then
        echo "❌ Ref $ref ($expected_commit) does not match pinned release commit ($pinned_resolved)." >&2
        exit 1
    fi
    expected_commit="$pinned_resolved"
fi
expected_version=$(git show "${expected_commit}:.version" | tr -d '[:space:]')

run_state_file="$VERIFIED_CHECKOUT_ROOT/build/artifacts/remote-build-run-v${expected_version}.json"
mkdir -p "$(dirname "$run_state_file")"

# B16-05, B18-08, B18-17: Enforce ONE shared monotonic deadline from GitHub repo access preflight
# through dispatch/reconciliation, watch, metadata read, download, extraction, plist inspection,
# and release verification; persist a dispatch intent with a unique token BEFORE dispatching so a
# lost response reconciles cleanly without duplicate builds!
exec python3 - "$TARGET_REPO" "$ref" "$expected_commit" "$expected_version" "$run_state_file" "$deadline_seconds" "$SCRIPT_DIR/verify-release-entitlements.sh" "$VERIFIED_CHECKOUT_ROOT" <<'PY_REMOTE_BUILD'
from __future__ import annotations
import contextlib
import datetime
import errno
import fcntl
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

target_repo, ref, expected_commit, expected_version, run_state_raw, timeout_raw, verify_script, cwd_raw = sys.argv[1:9]
run_state_path = Path(run_state_raw)
cwd = Path(cwd_raw)
timeout_total = float(timeout_raw)
deadline = time.monotonic() + timeout_total


def remaining_budget() -> float:
    return deadline - time.monotonic()


@contextlib.contextmanager
def acquire_remote_state_lock(state_path: Path):
    """B20-10: Dedicated per-state-file exclusive OS flock (distinct from release.sh's repo/version
    locks) held from before lookup through artifact verification so concurrent direct CLI
    invocations never overwrite each other's run ID or extract into the same directory concurrently."""
    state_path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = state_path.with_suffix(state_path.suffix + '.lock')
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    acquired = False
    try:
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except BlockingIOError:
                if remaining_budget() <= 0:
                    sys.stderr.write(
                        f'❌ Timed out waiting for remote build state lock {lock_path} after {timeout_total:.1f}s.\n'
                    )
                    raise SystemExit(124)
                time.sleep(min(0.05, max(0.005, remaining_budget())))
        yield
    finally:
        if acquired:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
        os.close(fd)


def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def _durable_unlink(path: Path) -> None:
    if path.exists() or path.is_symlink():
        path.unlink()
        _fsync_dir(path.parent)


def atomic_write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix='.remote-run-', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as fh:
            fh.write(json.dumps(payload, indent=2, sort_keys=True) + '\n')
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


class _InterruptedSignal(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(f'interrupted by signal {signum}')
        self.signum = signum


_defer_signals = False
_deferred_sig: int | None = None


def _handle_signal(signum: int, _frame) -> None:
    global _deferred_sig
    if _defer_signals:
        if _deferred_sig is None:
            _deferred_sig = signum
        return
    raise _InterruptedSignal(signum)


for _sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(_sig, _handle_signal)


def _group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError as exc:
        return exc.errno != errno.ESRCH


def _terminate_and_reap_group(proc: subprocess.Popen, *, restore_handlers: bool = True) -> bool:
    # B19-18: Suppress secondary signals while reaping our owned process group so a second SIGTERM
    # during the 1.5s TERM grace period can NEVER escape before SIGKILL and leave a downloader alive!
    prev = {}
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        prev[sig] = signal.signal(sig, signal.SIG_IGN)
    try:
        pgid = proc.pid
        try:
            os.killpg(pgid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        td = time.monotonic() + 1.5
        while time.monotonic() < td:
            if proc.poll() is not None and not _group_alive(pgid):
                break
            time.sleep(0.02)
        if proc.poll() is None or _group_alive(pgid):
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            kd = time.monotonic() + 2.5
            while time.monotonic() < kd:
                if proc.poll() is not None and not _group_alive(pgid):
                    break
                time.sleep(0.02)
        if proc.poll() is None:
            try:
                proc.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                pass
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except OSError:
                    pass
        return proc.poll() is not None and not _group_alive(pgid)
    finally:
        if restore_handlers:
            for sig, h in prev.items():
                signal.signal(sig, h)


class _PreLaunchDeadlineExpired(Exception):
    """B24-07: Distinct pre-launch deadline sentinel that can never collide with child exit code 126."""


class _PreLaunchSpawnError(Exception):
    """B27-12: Distinct pre-exec local spawn error (Popen failed before child existed)."""


def run_bounded(
    argv: list[str],
    *,
    capture_stdout: bool = True,
    stream_to_stderr: bool = False,
    raise_on_prelaunch: bool = False,
) -> tuple[int, str, str]:
    global _defer_signals, _deferred_sig
    rem = remaining_budget()
    if rem <= 0:
        if raise_on_prelaunch:
            raise _PreLaunchDeadlineExpired('shared remote release build deadline exceeded before launch')
        return 124, '', 'shared remote release build deadline exceeded before launch'
    stdout_target = subprocess.PIPE if capture_stdout else (sys.stderr if stream_to_stderr else subprocess.DEVNULL)
    stderr_target = subprocess.PIPE if capture_stdout else sys.stderr
    # B19-18, B22-18, B23-13, B27-12: Reset _deferred_sig BEFORE enabling deferral, isolate local
    # Popen spawn errors (proc is still None -> child never launched!), recompute remaining
    # monotonic wait budget immediately AFTER Popen, and recheck deadline after child cleanup!
    proc: subprocess.Popen | None = None
    _deferred_sig = None
    _defer_signals = True
    try:
        try:
            proc = subprocess.Popen(
                argv,
                stdout=stdout_target,
                stderr=stderr_target,
                text=True,
                start_new_session=True,
            )
        except OSError as spawn_exc:
            _defer_signals = False
            if raise_on_prelaunch:
                raise _PreLaunchSpawnError(f'local spawn failed before launching {argv[0]!r}: {spawn_exc}') from spawn_exc
            raise
        _defer_signals = False
        if _deferred_sig is not None:
            sig_hit = _deferred_sig
            _deferred_sig = None
            raise _InterruptedSignal(sig_hit)
        post_rem = remaining_budget()
        if post_rem <= 0:
            reaped = _terminate_and_reap_group(proc)
            if not reaped:
                _record_unresolved_pgid(proc.pid)
                sys.stderr.write(f'❌ Timed-out subprocess group pgid={proc.pid} could not be confirmed quiescent.\n')
                return 125, '', 'subprocess group failed to terminate cleanly'
            return 124, '', 'shared remote release build deadline exceeded during launch'
        out, err = proc.communicate(timeout=post_rem)
        # B21-19 & B35-07: Always check process-group liveness AFTER leader exit, drain surviving
        # descendants with bounded TERM/KILL waits, return 125 on unresolved teardown, and return
        # 123 (never the leader's 0!) whenever forced termination had to signal surviving workers!
        if _group_alive(proc.pid):
            nat_dl = time.monotonic() + min(0.15, max(0.0, remaining_budget()))
            while _group_alive(proc.pid) and time.monotonic() < nat_dl:
                time.sleep(0.02)
            if _group_alive(proc.pid):
                reaped = _terminate_and_reap_group(proc)
                if not reaped:
                    _record_unresolved_pgid(proc.pid)
                    sys.stderr.write(
                        f'❌ Subprocess group pgid={proc.pid} left surviving descendants after leader exit '
                        'and could not be confirmed quiescent.\n'
                    )
                    return 125, (out or ''), (err or '') + '\nsubprocess group left surviving descendants'
                sys.stderr.write(
                    f'❌ Subprocess group pgid={proc.pid} left surviving descendants after leader exit '
                    '(rc=%s) and required forced termination.\n' % (proc.returncode,)
                )
                return 123, (out or ''), (err or '') + '\nsubprocess group required forced termination'
        # B23-13: Reject completion observed past the absolute monotonic deadline!
        if remaining_budget() <= 0:
            return 124, (out or ''), (err or '') + '\nshared remote release build deadline exceeded'
        return proc.returncode, (out or ''), (err or '')
    except subprocess.TimeoutExpired:
        assert proc is not None
        reaped = _terminate_and_reap_group(proc)
        if not reaped:
            _record_unresolved_pgid(proc.pid)
            sys.stderr.write(f'❌ Timed-out subprocess group pgid={proc.pid} could not be confirmed quiescent.\n')
            return 125, '', 'subprocess group failed to terminate cleanly'
        return 124, '', ''
    except (_InterruptedSignal, KeyboardInterrupt) as exc:
        # B17-16, B19-18, B22-18 & B31-20: Terminate and reap our owned local process group with repeat signals
        # ignored during cleanup, tracking unresolved PGIDs independently so working directories are preserved!
        sig_num = exc.signum if isinstance(exc, _InterruptedSignal) else signal.SIGINT
        if proc is not None:
            reaped = _terminate_and_reap_group(proc, restore_handlers=False)
            if reaped:
                sys.stderr.write(
                    f'❌ Remote release build waiter interrupted (signal={sig_num}); '
                    f'reaped local subprocess group and preserved resumable run state at {run_state_path}.\n'
                )
            else:
                _record_unresolved_pgid(proc.pid)
                sys.stderr.write(
                    f'❌ Remote release build waiter interrupted (signal={sig_num}); '
                    f'WARNING: subprocess group pgid={proc.pid} did not confirm quiescence; preserved state at {run_state_path}.\n'
                )
        raise SystemExit(128 + sig_num)
    except BaseException:
        if proc is not None and (proc.poll() is None or _group_alive(proc.pid)):
            if not _terminate_and_reap_group(proc):
                _record_unresolved_pgid(proc.pid)
        raise
    finally:
        _defer_signals = False


_unresolved_pgids: list[int] = []


def _record_unresolved_pgid(pgid: int) -> None:
    if pgid not in _unresolved_pgids:
        _unresolved_pgids.append(pgid)


def _is_definitive_not_found(err_text: str) -> bool:
    """B20-12: Require explicit, unambiguous HTTP 404 status evidence with NO conflicting non-404
    HTTP status (so e.g. `HTTP 502 upstream not found for /actions/runs/40417` or a statusless
    `could not find run` message NEVER retires a live remote build!)."""
    statuses: set[int] = set()
    for pat in (
        r'\bhttp(?:/\d(?:\.\d)?)?\s+([1-5][0-9]{2})\b',
        r'\bstatus(?:\s+code)?\s*[:=]\s*([1-5][0-9]{2})\b',
        r'"status"\s*:\s*"?([1-5][0-9]{2})"?\b',
    ):
        for m in re.finditer(pat, err_text, flags=re.IGNORECASE):
            statuses.add(int(m.group(1)))
    return statuses == {404}


def inspect_existing_run(run_id: str) -> tuple[str, dict | None, str]:
    """Return ('rejoin', info, ''), ('terminal-retire', None, reason), or ('transient-error', None, reason) (B17-14, B17-15)."""
    rc, out, err = run_bounded(['gh', 'run', 'view', run_id, '--repo', target_repo, '--json', 'databaseId,status,conclusion,headSha,url'])
    if rc == 124:
        return 'timeout', None, f'Timed out inspecting resumable remote build run {run_id} after {timeout_total:.1f}s'
    if rc != 0:
        if _is_definitive_not_found(err + '\n' + out):
            return 'terminal-retire', None, f'Saved run {run_id} no longer exists on GitHub'
        return 'transient-error', None, f'Transient gh run view error for run {run_id} (rc={rc}): {(err or out).strip()}'
    try:
        info = json.loads(out)
    except Exception as exc:
        return 'transient-error', None, f'Incomplete or invalid JSON from gh run view for run {run_id}: {exc}'
    if not isinstance(info, dict):
        return 'transient-error', None, f'Unexpected non-object JSON from gh run view for run {run_id}'
    # B22-17 & B32-06: Require exact databaseId match, valid 40-hex headSha string, known string
    # status/conclusion enums, consistent total_count on every artifact page, and distinct artifact
    # IDs matching total_count before concluding an existing run should be retired!
    db_id = info.get('databaseId')
    if type(db_id) is not int or str(db_id) != str(run_id):
        return 'transient-error', None, f'Mismatched or missing databaseId ({db_id!r}) from gh run view for run {run_id}'
    raw_head_sha = info.get('headSha')
    raw_status = info.get('status')
    raw_conclusion = info.get('conclusion')
    if not isinstance(raw_head_sha, str) or not isinstance(raw_status, str):
        return 'transient-error', None, f'Non-string run metadata (headSha={raw_head_sha!r}, status={raw_status!r}) from gh run view for run {run_id}'
    head_sha = raw_head_sha.strip().lower()
    status = raw_status.strip().lower()
    if raw_conclusion is not None and not isinstance(raw_conclusion, str):
        return 'transient-error', None, f'Non-string conclusion ({raw_conclusion!r}) from gh run view for run {run_id}'
    conclusion = (raw_conclusion or '').strip().lower()
    if not re.fullmatch(r'[0-9a-f]{40}', head_sha) or not status:
        return 'transient-error', None, f'Incomplete or malformed run metadata (headSha={raw_head_sha!r}, status={raw_status!r}) from gh run view for run {run_id}'
    if head_sha != expected_commit.lower():
        return 'terminal-retire', None, f'Saved run {run_id} headSha ({head_sha[:12]}) differs from expected ({expected_commit[:12]})'
    if status in ('queued', 'in_progress', 'waiting', 'pending', 'requested'):
        return 'rejoin', info, ''
    if status == 'completed':
        # B19-17 & B22-17: Never retire on empty OR unrecognized conclusion values!
        if not conclusion:
            return 'transient-error', None, f'Saved run {run_id} reports status=completed with empty conclusion; waiting for definitive outcome'
        known_terminal_non_success = {
            'failure', 'cancelled', 'timed_out', 'action_required',
            'skipped', 'stale', 'startup_failure', 'neutral',
        }
        if conclusion != 'success':
            if conclusion in known_terminal_non_success:
                return 'terminal-retire', None, f'Saved run {run_id} completed with conclusion={conclusion}'
            return 'transient-error', None, f'Unrecognized completed conclusion {conclusion!r} for run {run_id}; preserving resumable state'
        # B17-14, B22-17 & B32-06: Verify complete, non-empty, typed artifact inventory with
        # explicit consistent total_count on EVERY page AND distinct artifact IDs == total_count!
        art_rc, art_out, art_err = run_bounded(['gh', 'api', '--paginate', '--slurp', f'repos/{target_repo}/actions/runs/{run_id}/artifacts'])
        if art_rc == 124:
            return 'timeout', None, f'Timed out checking release-app artifact availability for run {run_id}'
        if art_rc != 0:
            if _is_definitive_not_found(art_err + '\n' + art_out):
                return 'terminal-retire', None, f'Artifacts endpoint returned 404 for run {run_id}'
            return 'transient-error', None, f'Transient artifact lookup error for run {run_id} (rc={art_rc}): {(art_err or art_out).strip()}'
        try:
            art_parsed = json.loads(art_out)
        except Exception as exc:
            return 'transient-error', None, f'Invalid artifact inventory JSON for run {run_id}: {exc}'
        pages = art_parsed if isinstance(art_parsed, list) else ([art_parsed] if isinstance(art_parsed, dict) else None)
        if not pages or not all(isinstance(p, dict) and isinstance(p.get('artifacts'), list) for p in pages):
            return 'transient-error', None, f'Empty or malformed artifact inventory schema for run {run_id}'
        distinct_artifacts: dict[int, dict] = {}
        reported_totals: set[int] = set()
        for page in pages:
            if 'total_count' not in page:
                return 'transient-error', None, f'Artifact page missing total_count for run {run_id}'
            tc = page['total_count']
            if type(tc) is not int or tc < 0:
                return 'transient-error', None, f'Invalid artifact total_count ({tc!r}) for run {run_id}'
            reported_totals.add(tc)
            for item in page['artifacts']:
                if (
                    not isinstance(item, dict)
                    or type(item.get('id')) is not int
                    or item['id'] <= 0
                    or not isinstance(item.get('name'), str)
                    or type(item.get('expired')) is not bool
                ):
                    return 'transient-error', None, f'Malformed artifact item in inventory for run {run_id}: {item!r}'
                aid = item['id']
                prev_item = distinct_artifacts.get(aid)
                if prev_item is not None and (prev_item['name'] != item['name'] or prev_item['expired'] != item['expired']):
                    return 'transient-error', None, f'Contradictory duplicate artifact id={aid} across pages for run {run_id}'
                distinct_artifacts[aid] = item
        if len(reported_totals) != 1:
            return 'transient-error', None, f'Missing or inconsistent artifact total_count across pages ({sorted(reported_totals)}) for run {run_id}'
        expected_total = next(iter(reported_totals))
        if len(distinct_artifacts) != expected_total:
            return 'transient-error', None, (
                f'Incomplete artifact inventory for run {run_id}: expected total_count={expected_total}, '
                f'got {len(distinct_artifacts)} distinct artifact(s)'
            )
        has_live_artifact = any(a['name'] == 'release-app' and a['expired'] is False for a in distinct_artifacts.values())
        if has_live_artifact:
            return 'rejoin', info, ''
        return 'terminal-retire', None, f'Saved run {run_id} no longer has an unexpired release-app artifact'
    return 'transient-error', None, f'Unrecognized run status {status!r} for run {run_id}'


# B24-08: Defer GitHub repository access preflight until INSIDE `_run_remote_build()` under the run
# lock and AFTER offline promotion sidecar recovery completes!
def _preflight_github_repo_access() -> None:
    rc, actual_repo_out, err = run_bounded(['gh', 'api', f'repos/{target_repo}', '--jq', '.full_name'])
    if rc == 124:
        sys.stderr.write(f'❌ Timed out verifying GitHub repository access for {target_repo} after {timeout_total:.1f}s.\n')
        raise SystemExit(124)
    if rc != 0:
        sys.stderr.write(f'❌ Error: Cannot access GitHub repository {target_repo} (refusing to infer missing releases from auth/repo errors):\n')
        if err:
            sys.stderr.write(err)
        raise SystemExit(1)
    actual_repo = actual_repo_out.strip()
    if actual_repo.lower() != target_repo.lower():
        sys.stderr.write(f"❌ Error: GitHub API resolved repository '{actual_repo}', expected '{target_repo}'.\n")
        raise SystemExit(1)
    rc, _, err = run_bounded(['gh', 'api', f'repos/{target_repo}/releases?per_page=1'])
    if rc == 124:
        sys.stderr.write(f'❌ Timed out reading GitHub releases inventory for {target_repo} after {timeout_total:.1f}s.\n')
        raise SystemExit(124)
    if rc != 0:
        sys.stderr.write(f'❌ Error: Cannot read GitHub releases inventory for {target_repo}:\n')
        if err:
            sys.stderr.write(err)
        raise SystemExit(1)


def _parse_iso_utc(raw: str | None) -> datetime.datetime | None:
    s = str(raw or '').strip()
    if not s:
        return None
    if s.endswith('Z'):
        s = s[:-1] + '+00:00'
    try:
        dt = datetime.datetime.fromisoformat(s)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return dt.astimezone(datetime.timezone.utc)
    except ValueError:
        return None


def reconcile_pending_dispatch(dispatch_token: str, dispatch_started_at: str = '') -> tuple[str, str, str, str]:
    """Reconcile an unknown dispatch outcome by unique dispatch_token across paginated workflow
    runs back to dispatch_started_at minus a clock-skew margin under the shared deadline (B18-17, B19-16).
    Returns (status, run_id, run_url, detail) where status is one of:
      'found', 'pending', 'ambiguous', 'timeout', 'transient-error'.
    """
    per_page = int(os.environ.get('FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE', '100'))
    if per_page < 1 or per_page > 100:
        per_page = 100
    started_dt = _parse_iso_utc(dispatch_started_at)
    # 10-minute clock-skew margin before dispatch_started_at so minor clock drift never truncates early.
    cutoff_dt = (started_dt - datetime.timedelta(minutes=10)) if started_dt is not None else None
    marker = f'[{dispatch_token}]'
    matches: list[tuple[str, str]] = []
    seen_ids: set[str] = set()
    seen_all_run_ids: set[str] = set()
    expected_total_count: int | None = None
    reached_verified_end = False
    reached_cutoff = False
    pages_fetched = 0
    page = 1
    max_pages = 50

    while page <= max_pages:
        if remaining_budget() <= 0:
            return 'timeout', '', '', f'Timed out reconciling pending workflow dispatch token {dispatch_token}'
        endpoint = (
            f'repos/{target_repo}/actions/workflows/release-build.yml/runs'
            f'?event=workflow_dispatch&per_page={per_page}&page={page}'
        )
        rc, out, err = run_bounded(['gh', 'api', endpoint])
        if rc == 124:
            return 'timeout', '', '', f'Timed out reconciling pending workflow dispatch token {dispatch_token}'
        if rc != 0:
            return 'transient-error', '', '', f'Could not query workflow runs page {page} to reconcile {dispatch_token} (rc={rc}): {(err or out).strip()}'
        try:
            payload = json.loads(out)
        except Exception as exc:
            return 'transient-error', '', '', f'Malformed JSON from workflow runs page {page} while reconciling {dispatch_token}: {exc}'
        if isinstance(payload, dict) and isinstance(payload.get('workflow_runs'), list):
            runs = payload['workflow_runs']
            tc_raw = payload.get('total_count')
            if isinstance(tc_raw, int) and not isinstance(tc_raw, bool) and tc_raw >= 0:
                expected_total_count = tc_raw if expected_total_count is None else max(expected_total_count, tc_raw)
        elif isinstance(payload, list):
            runs = payload
        else:
            return 'transient-error', '', '', f'Unexpected workflow runs schema on page {page} while reconciling {dispatch_token}'
        pages_fetched += 1

        oldest_created_on_page: datetime.datetime | None = None
        for r in runs:
            # R43 F-10: Require every counted workflow-run entry to be an object with a valid
            # numeric run ID so anonymous or malformed rows never masquerade as a complete listing
            # or hide a duplicate matching dispatch token.
            if not isinstance(r, dict):
                return (
                    'transient-error',
                    '',
                    '',
                    f'Malformed workflow run entry on page {page} while reconciling {dispatch_token}',
                )
            raw_id = r.get('id') if r.get('id') is not None else r.get('databaseId')
            if isinstance(raw_id, bool):
                rid = ''
            elif isinstance(raw_id, int):
                rid = str(raw_id) if raw_id > 0 else ''
            elif isinstance(raw_id, str):
                rid = raw_id.strip()
            else:
                rid = ''
            if not re.fullmatch(r'[0-9]+', rid):
                return (
                    'transient-error',
                    '',
                    '',
                    f'Workflow run missing valid numeric id on page {page} while reconciling {dispatch_token}',
                )
            seen_all_run_ids.add(rid)
            created_dt = _parse_iso_utc(r.get('created_at') or r.get('createdAt'))
            if created_dt is not None and (oldest_created_on_page is None or created_dt < oldest_created_on_page):
                oldest_created_on_page = created_dt
            sha = str(r.get('head_sha') or r.get('headSha') or '').strip()
            # R45 F-11: Read ONLY the per-run `display_title`/`displayTitle` field (where the
            # workflow embeds `run-name` with `[dispatch_token]`). NEVER fall back to the static
            # workflow `name`, which would mask a missing run title and falsely exclude a sibling run!
            title_val = r.get('display_title')
            if title_val is None:
                title_val = r.get('displayTitle')
            title = str(title_val or '')
            # R44 F-14 & R45 F-11: Treat missing identity fields (`head_sha` or `display_title`) on
            # potentially matching rows as inconclusive transient API replies instead of skipping!
            if not sha:
                if (marker in title) or (not title.strip()):
                    return (
                        'transient-error',
                        '',
                        '',
                        f'Workflow run {rid} missing head_sha on page {page} while reconciling {dispatch_token}',
                    )
                continue
            if sha != expected_commit:
                continue
            if not title.strip():
                return (
                    'transient-error',
                    '',
                    '',
                    f'Workflow run {rid} matching commit {expected_commit[:12]} missing display_title on page {page} while reconciling {dispatch_token}',
                )
            if marker in title:
                if rid not in seen_ids:
                    seen_ids.add(rid)
                    matches.append((rid, str(r.get('html_url') or r.get('url') or '').strip()))

        # R43 F-10, R44 F-14 & R46 F-16: Check observed unique run IDs against declared
        # `total_count` on EVERY page (full OR short) BEFORE accepting any time cutoff so a
        # contradictory page (`seen > total_count`, e.g. 2 rows returned with `total_count=0`)
        # can NEVER be treated as conclusive proof of uniqueness!
        observed_total = len(seen_all_run_ids)
        if expected_total_count is not None and observed_total > expected_total_count:
            return (
                'transient-error',
                '',
                '',
                f'Contradictory workflow runs page {page} while reconciling {dispatch_token} '
                f'(seen={observed_total}, total_count={expected_total_count})',
            )
        if len(runs) < per_page:
            if expected_total_count is not None and observed_total != expected_total_count:
                return (
                    'transient-error',
                    '',
                    '',
                    f'Contradictory short workflow runs page {page} while reconciling {dispatch_token} '
                    f'(seen={observed_total}, total_count={expected_total_count})',
                )
            reached_verified_end = True
            break
        if cutoff_dt is not None and oldest_created_on_page is not None and oldest_created_on_page < cutoff_dt:
            reached_cutoff = True
            break
        page += 1

    if len(matches) > 1:
        ids = ', '.join(m[0] for m in matches)
        return 'ambiguous', '', '', f'Multiple workflow runs ({ids}) matched dispatch token {dispatch_token}'
    # R42 F-17: Never accept an incomplete or page-cap-truncated run listing as unique or absent!
    if not (reached_verified_end or reached_cutoff):
        observed_total = len(seen_all_run_ids)
        return (
            'transient-error',
            '',
            '',
            f'Incomplete workflow run listing while reconciling {dispatch_token} '
            f'(pages={pages_fetched}, seen={observed_total}, total_count={expected_total_count})',
        )
    if len(matches) == 1:
        return 'found', matches[0][0], matches[0][1], ''
    return 'pending', '', '', f'No workflow run matching dispatch token {dispatch_token} is visible yet on {target_repo}'


def _normalize_repo_name(repo_name: str) -> str:
    return repo_name.strip().lower()


def _identity_key(repo_name: str, ver: str, commit_sha: str) -> str:
    # B35-08: Always normalize GitHub owner/repo casing in partition keys so mixed-case
    # flat or partitioned checkpoints match the canonical lowercase lookup and never dispatch duplicates!
    return f'{_normalize_repo_name(repo_name)}|{ver}|{commit_sha}'


def _extract_flat_record(obj: dict) -> dict:
    rec = {
        k: obj[k]
        for k in ('version', 'ref', 'commit', 'repo', 'dispatch_state', 'dispatch_token', 'dispatch_started_at', 'run_id', 'run_url')
        if k in obj
    }
    if isinstance(rec.get('repo'), str):
        rec['repo'] = _normalize_repo_name(rec['repo'])
    return rec


def _load_partitioned_state(path: Path) -> dict[str, dict]:
    """B19-17, B20-11, B21-09, B35-08: Load run state partitioned by normalized (repo, version, commit)
    while preserving full backward compatibility with flat single-identity and mixed-case checkpoints,
    detecting normalized collisions, and failing closed on malformed or invalid state files."""
    if not path.exists() and not path.is_symlink():
        return {}
    try:
        if path.is_symlink() or not path.is_file():
            raise ValueError('run state path is not a regular file')
        saved = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(saved, dict):
            raise ValueError('run state root is not a JSON object')
        if not all(isinstance(saved.get(k), str) and saved.get(k) for k in ('version', 'commit', 'repo')):
            raise ValueError('run state missing required version/commit/repo fields')
        records: dict[str, dict] = {}
        raw_map = saved.get('by_identity')
        if raw_map is not None:
            if not isinstance(raw_map, dict) or not raw_map:
                raise ValueError('run state by_identity must be a non-empty JSON object')
            for map_key, entry in raw_map.items():
                if not isinstance(map_key, str) or not isinstance(entry, dict):
                    raise ValueError(f'invalid by_identity entry for {map_key!r}')
                if not all(isinstance(entry.get(k), str) and entry.get(k) for k in ('version', 'commit', 'repo')):
                    raise ValueError(f'by_identity entry {map_key!r} missing required version/commit/repo fields')
                raw_expected_key = f"{entry['repo']}|{entry['version']}|{entry['commit']}"
                norm_key = _identity_key(entry['repo'], entry['version'], entry['commit'])
                if map_key != raw_expected_key and map_key != norm_key:
                    raise ValueError(f'by_identity key {map_key!r} disagrees with entry identity {norm_key!r}')
                if norm_key in records:
                    raise ValueError(f'duplicate normalized identity collision for {norm_key!r} in by_identity')
                records[norm_key] = _extract_flat_record(entry)
        top_key = _identity_key(saved['repo'], saved['version'], saved['commit'])
        top_flat = _extract_flat_record(saved)
        if raw_map is not None:
            if top_key not in records:
                raise ValueError(f'top-level projection {top_key!r} missing from by_identity')
            if records[top_key] != top_flat:
                raise ValueError(f'top-level projection {top_key!r} disagrees with by_identity entry')
        else:
            records[top_key] = top_flat
        return records
    except Exception as exc:
        sys.stderr.write(
            f'❌ Existing resumable remote build state {path} is unreadable or malformed ({exc}); '
            'preserving it untouched without dispatching a duplicate build. Inspect or remove it manually.\n'
        )
        raise SystemExit(1)


def _persist_partitioned_state(path: Path, records: dict[str, dict], active_key: str | None = None) -> None:
    if not records:
        _durable_unlink(path)
        return
    chosen_key = active_key if (active_key and active_key in records) else sorted(records.keys())[0]
    payload = dict(records[chosen_key])
    payload['by_identity'] = {k: dict(records[k]) for k in sorted(records.keys())}
    atomic_write_json(path, payload)


def _dir_identity_or_none(path: Path) -> str | None:
    try:
        st = os.lstat(path)
        if not os.path.isdir(path) or os.path.islink(path):
            return None
        return f'{st.st_dev}:{st.st_ino}'
    except OSError:
        return None


def _durable_unlink(path: Path) -> None:
    if path.exists() or path.is_symlink():
        path.unlink()
        dfd = os.open(str(path.parent), os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)


def _bundle_plist_sha_or_none(dir_path: Path) -> str | None:
    plist = dir_path / 'FluxMarkdown.app' / 'Contents' / 'Info.plist'
    try:
        if plist.is_symlink() or not plist.is_file():
            return None
        return hashlib.sha256(plist.read_bytes()).hexdigest()
    except OSError:
        return None


def _bundle_tree_inventory_sha_or_none(dir_path: Path) -> str | None:
    """B28-09, B28-10 & B29-11: Hash the complete relative-path, entry-type, mode, symlink-target,
    and file-content inventory under `dir_path` (followlinks=False) with a raising `onerror` handler
    so directory enumeration failures NEVER silently produce a truncated or empty-tree digest."""
    def _raise_walk_error(exc: OSError) -> None:
        raise exc
    try:
        st = os.lstat(dir_path)
        if not os.path.isdir(dir_path) or os.path.islink(dir_path):
            return None
        h = hashlib.sha256()
        for cur_dir, dirnames, filenames in os.walk(dir_path, topdown=True, followlinks=False, onerror=_raise_walk_error):
            dirnames.sort()
            filenames.sort()
            cur_p = Path(cur_dir)
            for name in dirnames + filenames:
                fp = cur_p / name
                rel = fp.relative_to(dir_path).as_posix()
                fst = os.lstat(fp)
                h.update(rel.encode('utf-8', 'surrogateescape') + b'\0')
                if os.path.islink(fp):
                    h.update(b'L' + os.readlink(fp).encode('utf-8', 'surrogateescape') + b'\0')
                elif os.path.isdir(fp):
                    h.update(f'D:{fst.st_mode & 0o7777:o}'.encode('ascii') + b'\0')
                elif os.path.isfile(fp):
                    fh = hashlib.sha256()
                    with open(fp, 'rb') as fobj:
                        while True:
                            chunk = fobj.read(65536)
                            if not chunk:
                                break
                            fh.update(chunk)
                    h.update(f'F:{fst.st_mode & 0o7777:o}:{fst.st_size}:'.encode('ascii') + fh.digest() + b'\0')
                else:
                    return None
        return h.hexdigest()
    except OSError:
        return None


def _app_bundle_tree_digest_or_none(app_path: Path) -> str | None:
    """B32-05: Compute a filesystem/mount-portable deterministic tree inventory digest of the
    verified `.app` bundle (paths, types, symlink targets, executable bit, sizes, file SHA-256)
    so create_dmg.sh can verify BOTH the private staged copy AND the mounted DMG app against it."""
    def _raise_walk_error(exc: OSError) -> None:
        raise exc
    try:
        if app_path.is_symlink() or not app_path.is_dir():
            return None
        h = hashlib.sha256()
        for cur_dir, dirnames, filenames in os.walk(app_path, topdown=True, followlinks=False, onerror=_raise_walk_error):
            dirnames.sort()
            filenames.sort()
            cur_p = Path(cur_dir)
            for name in dirnames + filenames:
                fp = cur_p / name
                rel = fp.relative_to(app_path).as_posix()
                fst = os.lstat(fp)
                h.update(rel.encode('utf-8', 'surrogateescape') + b'\0')
                if os.path.islink(fp):
                    h.update(b'L' + os.readlink(fp).encode('utf-8', 'surrogateescape') + b'\0')
                elif os.path.isdir(fp):
                    h.update(b'D\0')
                elif os.path.isfile(fp):
                    ex = 'x' if (fst.st_mode & 0o111) else '-'
                    fh = hashlib.sha256()
                    with open(fp, 'rb') as fobj:
                        while True:
                            chunk = fobj.read(65536)
                            if not chunk:
                                break
                            fh.update(chunk)
                    h.update(f'F:{ex}:{fst.st_size}:'.encode('ascii') + fh.digest() + b'\0')
                else:
                    return None
        return h.hexdigest()
    except OSError:
        return None


class _PromotionTimeoutExpired(Exception):
    pass


@contextlib.contextmanager
def acquire_promotion_lock(build_root: Path):
    """B25-10 & B26-06: Dedicated build-root promotion lock serializing cross-version promotion
    sidecar creation, two-rename publication, and startup recovery, enforcing the monotonic
    deadline BEFORE each flock attempt AND immediately AFTER acquisition before any mutation."""
    build_root.mkdir(parents=True, exist_ok=True)
    lock_path = build_root / '.remote-release-promotion.lock'
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    acquired = False
    try:
        while True:
            if remaining_budget() <= 0:
                sys.stderr.write(
                    f'❌ Timed out waiting for remote promotion lock {lock_path} after {timeout_total:.1f}s.\n'
                )
                raise SystemExit(124)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except BlockingIOError:
                rem = remaining_budget()
                if rem <= 0:
                    sys.stderr.write(
                        f'❌ Timed out waiting for remote promotion lock {lock_path} after {timeout_total:.1f}s.\n'
                    )
                    raise SystemExit(124)
                time.sleep(min(0.05, rem))
        if remaining_budget() <= 0:
            sys.stderr.write(
                f'❌ Shared remote release build deadline expired while acquiring promotion lock {lock_path}; preserving previous extraction.\n'
            )
            raise SystemExit(124)
        yield
    finally:
        if acquired:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
        os.close(fd)


def _recover_interrupted_promotions(
    build_root: Path,
    target_run_id: str | None = None,
    owner_version: str | None = None,
) -> None:
    """B24-08, B25-03, B25-10, B26-08: Recover interrupted two-rename promotion sidecars offline
    under the build-root promotion lock BEFORE any network work or new promotion! Partition recovery
    by `owner_version`, bind recovery strictly to exact run paths, real directory dev:ino IDs, and
    expected stale-parent inventory on BOTH missing-output and candidate-live paths, use exclusive
    restore (`RENAME_EXCL`), and preserve BOTH objects and the sidecar on any ambiguity."""
    if not build_root.is_dir():
        return
    import ctypes as _ct_rec
    _libc_rec = _ct_rec.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
    _libc_rec.renameatx_np.argtypes = [_ct_rec.c_int, _ct_rec.c_char_p, _ct_rec.c_int, _ct_rec.c_char_p, _ct_rec.c_uint]
    _libc_rec.renameatx_np.restype = _ct_rec.c_int
    def _rec_rename_excl(src_p: Path, dst_p: Path) -> bool:
        return _libc_rec.renameatx_np(-2, os.fsencode(str(src_p)), -2, os.fsencode(str(dst_p)), 0x00000004) == 0

    build_root_real = build_root.resolve()
    with acquire_promotion_lock(build_root):
        pattern = f'.remote-release-{target_run_id}.promotion.json' if target_run_id else '.remote-release-*.promotion.json'
        for promo_state_path in sorted(build_root.glob(pattern)):
            if promo_state_path.is_symlink() or not promo_state_path.is_file():
                sys.stderr.write(f'❌ Invalid remote promotion recovery sidecar {promo_state_path}; refusing to proceed.\n')
                raise SystemExit(1)
            try:
                pstate = json.loads(promo_state_path.read_text(encoding='utf-8'))
                if not isinstance(pstate, dict):
                    raise ValueError('promotion sidecar root is not a JSON object')
                rec_version = str(pstate.get('version') or '').strip()
                if owner_version and rec_version and rec_version != owner_version:
                    # B25-10: Leave another version's promotion sidecar untouched!
                    continue
                out_raw = str(pstate.get('output_dir') or '').strip()
                prev_raw = str(pstate.get('displaced_prev') or '').strip()
                rec_run_id = str(pstate.get('run_id') or '').strip()
                cand_raw = str(pstate.get('candidate_dir') or '').strip()
                cand_dev_ino = str(pstate.get('candidate_dev_ino') or '').strip()
                cand_plist_sha = str(pstate.get('candidate_plist_sha256') or '').strip()
                cand_tree_sha = str(pstate.get('candidate_tree_sha256') or '').strip()
                prev_dev_ino = str(pstate.get('prev_dev_ino') or '').strip()
                stale_dir_dev_ino = str(pstate.get('stale_dir_dev_ino') or '').strip()
                if not out_raw or not prev_raw:
                    raise ValueError('promotion sidecar missing output_dir or displaced_prev')
                output_dir = Path(out_raw)
                prev_loc = Path(prev_raw)
                stale_parent = prev_loc.parent

                # B26-08 & B29-03: Bind output_dir and displaced_prev strictly to build_root and rec_run_id!
                if output_dir.parent.resolve() != build_root_real:
                    raise ValueError(f'output_dir {output_dir} escapes build root {build_root_real}')
                if rec_run_id and output_dir.name != f'remote-release-{rec_run_id}':
                    raise ValueError(f'output_dir {output_dir.name!r} does not match run_id {rec_run_id!r}')
                if pstate.get('phase') == 'post_swap_unverified':
                    raise RuntimeError(
                        f'unresolved post-swap verification failure for {output_dir}; '
                        f'previous extraction preserved untouched at {prev_loc} (sidecar: {promo_state_path})'
                    )
                if pstate.get('phase') == 'displaced_cleanup_mismatch':
                    raise RuntimeError(
                        f'unresolved displaced directory identity mismatch for {output_dir}; '
                        f'preserved occupant untouched at {prev_loc} (sidecar: {promo_state_path})'
                    )
                if pstate.get('phase') == 'exchanging_prev':
                    # B35-19: Reconcile pre-swap or post-swap interruption of an atomic directory
                    # exchange by inspecting BOTH `output_dir` and `extract_dir` against the two
                    # recorded `(prev_dev_ino, cand_dev_ino)` identities!
                    if prev_loc.parent.resolve() != build_root_real or not prev_loc.name.startswith(f'.remote-release-{rec_run_id}-extract-'):
                        raise ValueError(f'exchange extract_dir {prev_loc} has unexpected path layout')
                    q_dir_raw = str(pstate.get('quarantine_dir') or '').strip()
                    q_dir_path = Path(q_dir_raw) if q_dir_raw else None
                    if q_dir_path is not None:
                        if q_dir_path.parent.resolve() != build_root_real or not q_dir_path.name.startswith(f'.remote-release-{rec_run_id}-displaced-'):
                            raise ValueError(f'exchange quarantine_dir {q_dir_path} has unexpected path layout')
                    live_out_id = _dir_identity_or_none(output_dir)
                    live_ext_id = _dir_identity_or_none(prev_loc)
                    import shutil as _shutil_ex
                    if prev_dev_ino and live_out_id == prev_dev_ino:
                        # Interrupted BEFORE swap: output_dir still holds prev; reclaim verified candidate extract_dir!
                        if prev_loc.exists() or prev_loc.is_symlink():
                            cur_c_plist = _bundle_plist_sha_or_none(prev_loc)
                            cur_c_tree = _bundle_tree_inventory_sha_or_none(prev_loc) if cand_tree_sha else None
                            if (
                                not cand_dev_ino
                                or live_ext_id != cand_dev_ino
                                or (cand_plist_sha and cur_c_plist != cand_plist_sha)
                                or (cand_tree_sha and cur_c_tree != cand_tree_sha)
                            ):
                                raise RuntimeError(
                                    f'pre-swap candidate {prev_loc} identity/content mismatch during exchange recovery; '
                                    f'preserving untouched and retaining {promo_state_path}'
                                )
                            _shutil_ex.rmtree(prev_loc)
                        if q_dir_path is not None and (q_dir_path.exists() or q_dir_path.is_symlink()):
                            if stale_dir_dev_ino and _dir_identity_or_none(q_dir_path) != stale_dir_dev_ino:
                                raise RuntimeError(f'exchange quarantine_dir {q_dir_path} identity mismatch')
                            if os.listdir(q_dir_path):
                                raise RuntimeError(f'exchange quarantine_dir {q_dir_path} is unexpectedly non-empty')
                            os.rmdir(q_dir_path)
                        _durable_unlink(promo_state_path)
                        sys.stderr.write(f'ℹ️  Reclaimed pre-swap remote extraction candidate {prev_loc}.\n')
                        continue
                    elif cand_dev_ino and live_out_id == cand_dev_ino:
                        # Interrupted AFTER swap: output_dir holds candidate, and displaced prev
                        # may still be at `prev_loc` OR already moved to `q_dir_path / 'prev'`
                        # (before `displaced_cleanup_pending` could be recorded) (R61 B-F03).
                        cur_o_plist = _bundle_plist_sha_or_none(output_dir)
                        cur_o_tree = _bundle_tree_inventory_sha_or_none(output_dir) if cand_tree_sha else None
                        if (cand_plist_sha and cur_o_plist != cand_plist_sha) or (cand_tree_sha and cur_o_tree != cand_tree_sha):
                            raise RuntimeError(
                                f'post-swap promoted output {output_dir} content mismatch during exchange recovery; '
                                f'preserving displaced previous tree at {prev_loc} and sidecar {promo_state_path}'
                            )
                        prev_loc_present = prev_loc.exists() or prev_loc.is_symlink()
                        if prev_loc_present:
                            if not prev_dev_ino or live_ext_id != prev_dev_ino:
                                raise RuntimeError(
                                    f'post-swap displaced previous dir {prev_loc} identity mismatch '
                                    f'(live={live_ext_id!r}, expected={prev_dev_ino!r}); preserving untouched'
                                )
                            _shutil_ex.rmtree(prev_loc)
                        if q_dir_path is not None and (q_dir_path.exists() or q_dir_path.is_symlink()):
                            if stale_dir_dev_ino and _dir_identity_or_none(q_dir_path) != stale_dir_dev_ino:
                                raise RuntimeError(f'exchange quarantine_dir {q_dir_path} identity mismatch')
                            q_entries = set(os.listdir(q_dir_path))
                            unexpected_q_siblings = sorted(q_entries - {'prev'})
                            if unexpected_q_siblings:
                                raise RuntimeError(
                                    f'exchange quarantine_dir {q_dir_path} contains unexpected sibling entries {unexpected_q_siblings!r}'
                                )
                            if 'prev' in q_entries:
                                if prev_loc_present:
                                    raise RuntimeError(
                                        f'exchange quarantine_dir {q_dir_path} has prev while {prev_loc} also existed; preserving untouched'
                                    )
                                q_prev = q_dir_path / 'prev'
                                q_prev_id = _dir_identity_or_none(q_prev)
                                if not prev_dev_ino or q_prev_id != prev_dev_ino:
                                    raise RuntimeError(
                                        f'exchange quarantine prev {q_prev} identity mismatch '
                                        f'(live={q_prev_id!r}, expected={prev_dev_ino!r}); preserving untouched'
                                    )
                                _shutil_ex.rmtree(q_prev)
                            if os.listdir(q_dir_path):
                                raise RuntimeError(f'exchange quarantine_dir {q_dir_path} is unexpectedly non-empty')
                            os.rmdir(q_dir_path)
                        _durable_unlink(promo_state_path)
                        sys.stderr.write(f'ℹ️  Completed post-swap displaced cleanup for remote extraction {output_dir}.\n')
                        continue
                    else:
                        raise RuntimeError(
                            f'ambiguous exchange recovery layout for {output_dir} '
                            f'(out_id={live_out_id!r}, ext_id={live_ext_id!r}, prev={prev_dev_ino!r}, cand={cand_dev_ino!r}); '
                            f'retaining sidecar {promo_state_path}'
                        )
                if pstate.get('phase') == 'displaced_cleanup_pending':
                    # B31-07: Phase-specific, identity-checked recovery for BOTH quarantined
                    # (`.remote-release-<run>-displaced-.../prev`) and bare extraction
                    # (`.remote-release-<run>-extract-...`) displaced layouts!
                    disp_layout = str(pstate.get('displaced_layout') or '').strip()
                    if not disp_layout:
                        if prev_loc.name == 'prev' and stale_parent.name.startswith(f'.remote-release-{rec_run_id}-displaced-'):
                            disp_layout = 'quarantine'
                        elif prev_loc.parent.resolve() == build_root_real and prev_loc.name.startswith(f'.remote-release-{rec_run_id}-extract-'):
                            disp_layout = 'bare_extract'
                        else:
                            raise ValueError(f'displaced_prev {prev_loc} has unrecognized layout for displaced_cleanup_pending')
                    if disp_layout == 'quarantine':
                        if prev_loc.name != 'prev' or stale_parent.parent.resolve() != build_root_real or not stale_parent.name.startswith(f'.remote-release-{rec_run_id}-displaced-'):
                            raise ValueError(f'quarantined displaced_prev {prev_loc} has unexpected path layout')
                        if stale_parent.exists() or stale_parent.is_symlink():
                            cur_disp_parent_id = _dir_identity_or_none(stale_parent)
                            if cur_disp_parent_id is None:
                                raise RuntimeError(f'displaced quarantine parent {stale_parent} is not a real directory')
                            if stale_dir_dev_ino and cur_disp_parent_id != stale_dir_dev_ino:
                                raise RuntimeError(f'displaced quarantine parent {stale_parent} identity mismatch')
                            unexpected_disp_siblings = sorted(set(os.listdir(stale_parent)) - {'prev'})
                            if unexpected_disp_siblings:
                                raise RuntimeError(f'unexpected sibling entries {unexpected_disp_siblings!r} inside {stale_parent}')
                    elif disp_layout == 'bare_extract':
                        if prev_loc.parent.resolve() != build_root_real or not prev_loc.name.startswith(f'.remote-release-{rec_run_id}-extract-'):
                            raise ValueError(f'bare displaced_prev {prev_loc} has unexpected path layout')
                    else:
                        raise ValueError(f'unsupported displaced_layout {disp_layout!r}')
                    # Verify promoted output_dir still holds our exact verified candidate before cleaning up displaced prev!
                    live_out_id = _dir_identity_or_none(output_dir)
                    live_out_plist = _bundle_plist_sha_or_none(output_dir)
                    live_out_tree = _bundle_tree_inventory_sha_or_none(output_dir) if cand_tree_sha else None
                    if (
                        not cand_dev_ino
                        or live_out_id != cand_dev_ino
                        or (cand_plist_sha and live_out_plist != cand_plist_sha)
                        or (cand_tree_sha and live_out_tree != cand_tree_sha)
                    ):
                        raise RuntimeError(
                            f'promoted output {output_dir} no longer matches recorded candidate identity/inventory; '
                            f'preserving displaced output at {prev_loc} and sidecar {promo_state_path}'
                        )
                    if prev_loc.exists() or prev_loc.is_symlink():
                        cur_prev_id = _dir_identity_or_none(prev_loc)
                        if cur_prev_id is None or not prev_dev_ino or cur_prev_id != prev_dev_ino:
                            raise RuntimeError(
                                f'displaced previous directory {prev_loc} identity mismatch '
                                f'(live={cur_prev_id!r}, expected={prev_dev_ino!r}); refusing to delete substituted directory'
                            )
                        import shutil as _shutil_disp
                        _shutil_disp.rmtree(prev_loc)
                    if disp_layout == 'quarantine' and stale_parent.is_dir() and not stale_parent.is_symlink():
                        rem_disp = os.listdir(stale_parent)
                        if rem_disp:
                            raise RuntimeError(f'displaced quarantine parent {stale_parent} not empty ({rem_disp!r}); retaining sidecar')
                        os.rmdir(stale_parent)
                    _durable_unlink(promo_state_path)
                    sys.stderr.write(f'ℹ️  Completed pending displaced cleanup for remote extraction {output_dir}.\n')
                    continue
                if prev_loc.name != 'prev' or stale_parent.parent.resolve() != build_root_real:
                    raise ValueError(f'displaced_prev {prev_loc} has unexpected path layout')
                if rec_run_id and not stale_parent.name.startswith(f'.remote-release-{rec_run_id}-stale-'):
                    raise ValueError(f'stale parent {stale_parent.name!r} does not match run_id {rec_run_id!r}')
                if stale_parent.exists() or stale_parent.is_symlink():
                    cur_stale_parent_id = _dir_identity_or_none(stale_parent)
                    if cur_stale_parent_id is None:
                        raise RuntimeError(f'stale parent {stale_parent} is not a real directory')
                    if stale_dir_dev_ino and cur_stale_parent_id != stale_dir_dev_ino:
                        raise RuntimeError(
                            f'stale parent {stale_parent} identity mismatch '
                            f'(live={cur_stale_parent_id!r}, expected={stale_dir_dev_ino!r})'
                        )
                    stale_entries = set(os.listdir(stale_parent))
                    unexpected_siblings = sorted(stale_entries - {'prev'})
                    if unexpected_siblings:
                        raise RuntimeError(
                            f'unexpected sibling entries {unexpected_siblings!r} inside {stale_parent}; '
                            'refusing to delete or trust modified recovery directory'
                        )

                restored_or_prev_live = False
                if not output_dir.exists() and not output_dir.is_symlink():
                    if not prev_loc.exists() or prev_loc.is_symlink():
                        raise FileNotFoundError(f'displaced previous directory missing or symlinked at {prev_loc}')
                    cur_prev_id = _dir_identity_or_none(prev_loc)
                    if cur_prev_id is None:
                        raise RuntimeError(f'displaced previous object {prev_loc} is not a real directory')
                    if not prev_dev_ino or cur_prev_id != prev_dev_ino:
                        raise RuntimeError(
                            f'displaced previous directory {prev_loc} identity mismatch '
                            f'(live={cur_prev_id!r}, expected={prev_dev_ino!r}); refusing to promote substituted directory'
                        )
                    if os.environ.get('FLUX_TEST_FAIL_PROMOTION_RESTORE') == '1':
                        raise OSError('injected promotion restore failure')
                    if not _rec_rename_excl(prev_loc, output_dir):
                        raise OSError(f'exclusive restore from {prev_loc} to {output_dir} failed (destination may be occupied)')
                    _rec_dfd = os.open(str(output_dir.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
                    try:
                        os.fsync(_rec_dfd)
                    finally:
                        os.close(_rec_dfd)
                    if _dir_identity_or_none(output_dir) != prev_dev_ino:
                        raise RuntimeError(f'restored output {output_dir} identity mismatch after restore')
                    restored_or_prev_live = True
                    sys.stderr.write(f'ℹ️  Recovered interrupted remote extraction {output_dir} from {prev_loc}.\n')
                else:
                    # B25-03, B26-08 & B28-10: Destination is occupied! Verify occupant identity AND
                    # FULL bundle tree inventory (or rerun bundle verification when legacy sidecar
                    # lacks candidate_tree_sha256!) AND displaced `prev` directory identity BEFORE
                    # retiring `prev_loc`!
                    live_id = _dir_identity_or_none(output_dir)
                    live_plist_sha = _bundle_plist_sha_or_none(output_dir)
                    prev_already_live = (
                        not prev_loc.exists()
                        and not prev_loc.is_symlink()
                        and bool(prev_dev_ino)
                        and live_id == prev_dev_ino
                    )
                    candidate_verified = False
                    if (
                        not prev_already_live
                        and bool(cand_dev_ino)
                        and live_id == cand_dev_ino
                        and (not cand_plist_sha or live_plist_sha == cand_plist_sha)
                    ):
                        if cand_tree_sha:
                            live_tree_sha = _bundle_tree_inventory_sha_or_none(output_dir)
                            candidate_verified = (live_tree_sha == cand_tree_sha)
                        else:
                            # Legacy sidecar without candidate_tree_sha256: rerun original bundle
                            # verification against installed candidate before retiring `prev`!
                            staged_app_cand = output_dir / 'FluxMarkdown.app'
                            v_script = globals().get('verify_script')
                            rb_fn = globals().get('run_bounded')
                            if v_script and callable(rb_fn) and staged_app_cand.is_dir() and not staged_app_cand.is_symlink():
                                v_args = [v_script]
                                if rec_version:
                                    v_args.extend(['--expected-version', rec_version])
                                v_args.append(str(staged_app_cand))
                                v_rc, _, _ = rb_fn(v_args, capture_stdout=False, stream_to_stderr=True)
                                candidate_verified = (v_rc == 0)
                    if not candidate_verified and not prev_already_live:
                        raise RuntimeError(
                            f'ambiguous or unverified occupied destination {output_dir} (live_id={live_id!r}, '
                            f'expected candidate_dev_ino={cand_dev_ino!r}); refusing to discard displaced bundle at {prev_loc}'
                        )
                    if prev_already_live:
                        restored_or_prev_live = True
                    if prev_loc.exists() or prev_loc.is_symlink():
                        cur_prev_id = _dir_identity_or_none(prev_loc)
                        if cur_prev_id is None or not prev_dev_ino or cur_prev_id != prev_dev_ino:
                            raise RuntimeError(
                                f'displaced previous directory {prev_loc} identity mismatch '
                                f'(live={cur_prev_id!r}, expected={prev_dev_ino!r}); refusing to delete substituted directory'
                            )
                        import shutil as _shutil
                        _shutil.rmtree(prev_loc)
                if stale_parent.is_dir() and not stale_parent.is_symlink():
                    remaining_entries = os.listdir(stale_parent)
                    if remaining_entries:
                        raise RuntimeError(
                            f'stale parent {stale_parent} is not empty after verified cleanup ({remaining_entries!r}); retaining sidecar'
                        )
                    os.rmdir(stale_parent)
                # B28-11: When `prev` was restored (or already live), resolve and verify any recorded
                # orphaned `candidate_dir` before dropping the sidecar; reclaim ONLY the exact verified
                # candidate directory and preserve any unexpected/replaced occupant with an explicit warning!
                if restored_or_prev_live and cand_raw:
                    cand_path = Path(cand_raw)
                    if cand_path.exists() or cand_path.is_symlink():
                        if cand_path.parent.resolve() != build_root_real or not cand_path.name.startswith('.remote-release-'):
                            raise RuntimeError(
                                f'recorded candidate_dir {cand_path} lies outside {build_root_real} or has unexpected prefix; '
                                'preserving occupant and sidecar untouched'
                            )
                        cur_cand_id = _dir_identity_or_none(cand_path)
                        cur_cand_plist = _bundle_plist_sha_or_none(cand_path)
                        cur_cand_tree = _bundle_tree_inventory_sha_or_none(cand_path) if cand_tree_sha else None
                        if (
                            cur_cand_id is None
                            or not cand_dev_ino
                            or cur_cand_id != cand_dev_ino
                            or (cand_plist_sha and cur_cand_plist != cand_plist_sha)
                            or (cand_tree_sha and cur_cand_tree != cand_tree_sha)
                        ):
                            raise RuntimeError(
                                f'recorded orphaned candidate_dir {cand_path} does not match expected identity/contents '
                                f'(live_id={cur_cand_id!r}, expected={cand_dev_ino!r}); preserving occupant untouched and retaining sidecar'
                            )
                        import shutil as _shutil_cand
                        _shutil_cand.rmtree(cand_path)
                        sys.stderr.write(f'ℹ️  Reclaimed verified orphaned remote candidate extraction {cand_path}.\n')
                _durable_unlink(promo_state_path)
            except Exception as exc:
                sys.stderr.write(
                    f'❌ Failed to recover interrupted remote promotion sidecar {promo_state_path} ({exc}); '
                    'preserving displaced output and sidecar untouched without overwriting.\n'
                )
                raise SystemExit(1)


def _run_remote_build() -> None:
    import shutil
    build_root = cwd / 'build'
    # B24-08 & B25-10: Recover only this version's (or unversioned legacy) interrupted local
    # promotion offline under the build-root promotion lock BEFORE network calls!
    _recover_interrupted_promotions(build_root, owner_version=expected_version)
    _preflight_github_repo_access()
    run_id = ''
    run_url = ''
    rejoined_info = None
    cur_key = _identity_key(target_repo, expected_version, expected_commit)
    records = _load_partitioned_state(run_state_path)
    saved = records.get(cur_key)
    if saved is not None:
        raw_run_id = saved.get('run_id')
        raw_token = saved.get('dispatch_token')
        raw_state = saved.get('dispatch_state')
        if raw_run_id is not None and not isinstance(raw_run_id, (str, int)) or isinstance(raw_run_id, bool):
            sys.stderr.write(
                f'❌ Existing resumable remote build state {run_state_path} has invalid run_id type ({raw_run_id!r}); '
                'preserving it untouched without dispatching a duplicate build.\n'
            )
            raise SystemExit(1)
        if raw_token is not None and not isinstance(raw_token, str):
            sys.stderr.write(
                f'❌ Existing resumable remote build state {run_state_path} has invalid dispatch_token ({raw_token!r}); '
                'preserving it untouched without dispatching a duplicate build.\n'
            )
            raise SystemExit(1)
        if raw_state is not None and (not isinstance(raw_state, str) or raw_state.strip() not in ('', 'dispatching', 'dispatched')):
            sys.stderr.write(
                f'❌ Existing resumable remote build state {run_state_path} has unsupported dispatch_state ({raw_state!r}); '
                'preserving it untouched without dispatching a duplicate build.\n'
            )
            raise SystemExit(1)
        cand_id = str(raw_run_id if raw_run_id is not None else '').strip()
        pending_token = str(raw_token or '').strip()
        dispatch_state = str(raw_state or '').strip()
        pending_started_at = str(saved.get('dispatch_started_at') or '').strip()
        if cand_id and not re.fullmatch(r'[0-9]+', cand_id):
            sys.stderr.write(
                f'❌ Existing resumable remote build state {run_state_path} has non-numeric run_id ({cand_id!r}); '
                'preserving it untouched without dispatching a duplicate build.\n'
            )
            raise SystemExit(1)
        if not cand_id and not pending_token:
            sys.stderr.write(
                f'❌ Existing resumable remote build state {run_state_path} is structurally incomplete '
                f'(dispatch_state={dispatch_state or "<unset>"} with empty run_id and missing dispatch_token); '
                'preserving it untouched without dispatching a duplicate build.\n'
            )
            raise SystemExit(1)
        if not cand_id and pending_token:
            # B18-17 & B19-16: Reconcile previously persisted dispatch intent before ever dispatching a duplicate!
            rec_status, rec_id, rec_url, rec_detail = reconcile_pending_dispatch(pending_token, pending_started_at)
            if rec_status == 'found':
                cand_id = rec_id
                saved = dict(saved)
                saved['run_id'] = rec_id
                saved['run_url'] = rec_url
                saved['dispatch_state'] = 'dispatched'
                records[cur_key] = saved
                _persist_partitioned_state(run_state_path, records, cur_key)
                sys.stderr.write(f'ℹ️  Reconciled pending dispatch token {pending_token} -> run {rec_id} ({rec_url}).\n')
            elif rec_status == 'timeout':
                sys.stderr.write(f'❌ {rec_detail}; preserving dispatch intent at {run_state_path} without duplicate dispatch.\n')
                raise SystemExit(124)
            elif rec_status == 'pending':
                sys.stderr.write(
                    f'❌ Dispatch identification pending for token {pending_token} ({rec_detail}); '
                    f'preserving {run_state_path} without dispatching a duplicate build. '
                    'Retry once GitHub indexes the run, or if you verified no run was created clear ONLY this '
                    f'identity with: ./scripts/build-release-remotely.sh --clear-pending-intent '
                    f'{expected_version} {expected_commit} {pending_token} {target_repo}\n'
                )
                raise SystemExit(1)
            else:
                sys.stderr.write(
                    f'❌ Could not reconcile pending dispatch token {pending_token} ({rec_detail}); '
                    f'preserving {run_state_path} without dispatching a duplicate build.\n'
                )
                raise SystemExit(1)
        if re.fullmatch(r'[0-9]+', cand_id):
            disposition, info, detail = inspect_existing_run(cand_id)
            if disposition == 'rejoin' and info is not None:
                rejoined_info = info
                run_id = cand_id
                run_url = str(rejoined_info.get('url') or saved.get('run_url') or '')
                sys.stderr.write(f'ℹ️  Rejoining existing remote release build run {run_id} for {expected_commit[:12]} ({run_url})\n')
            elif disposition == 'terminal-retire':
                sys.stderr.write(f'ℹ️  Retiring unusable remote build run {cand_id}: {detail}; dispatching a fresh build for {expected_commit[:12]}.\n')
                records.pop(cur_key, None)
                _persist_partitioned_state(run_state_path, records)
            elif disposition == 'timeout':
                sys.stderr.write(f'❌ {detail}; state preserved at {run_state_path} for resume.\n')
                raise SystemExit(124)
            else:
                # B17-15: Preserve saved run ID and exit retryably on transient lookup errors without duplicate dispatch!
                sys.stderr.write(
                    f'❌ Could not verify saved remote build run {cand_id} ({detail}); '
                    f'preserving {run_state_path} without dispatching a duplicate build. Retry once GitHub API recovers.\n'
                )
                raise SystemExit(1)

    if not run_id:
        # B18-17 & B21-09: Persist a durable dispatch intent keyed by (repo, version, commit)
        # BEFORE calling GitHub so neither lost responses nor other commits sharing `.version` can
        # erase an unresolved dispatch token!
        dispatch_token = f'flux-{expected_version}-{uuid.uuid4().hex[:12]}'
        dispatch_started_at = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        records[cur_key] = {
            'version': expected_version,
            'ref': ref,
            'commit': expected_commit,
            'repo': target_repo,
            'dispatch_state': 'dispatching',
            'dispatch_token': dispatch_token,
            'dispatch_started_at': dispatch_started_at,
            'run_id': '',
            'run_url': '',
        }
        _persist_partitioned_state(run_state_path, records, cur_key)
        try:
            rc, out, err = run_bounded(
                [
                    'gh', 'workflow', 'run', 'release-build.yml',
                    '--repo', target_repo, '--ref', ref,
                    '-f', f'dispatch_token={dispatch_token}',
                ],
                raise_on_prelaunch=True,
            )
        except _PreLaunchDeadlineExpired:
            # B23-12 & B24-07: Deadline expired strictly BEFORE Popen started `gh` — zero remote
            # dispatch happened! Clear ONLY this identity's unlaunched dispatch intent.
            records.pop(cur_key, None)
            _persist_partitioned_state(run_state_path, records)
            sys.stderr.write(
                f'❌ Remote release build deadline expired before dispatching workflow for {expected_commit[:12]}; '
                'cleared unlaunched dispatch intent for this commit only.\n'
            )
            raise SystemExit(124)
        except _PreLaunchSpawnError as spawn_exc:
            # B27-12: Local Popen failed before exec (proc was never created) — zero remote
            # dispatch happened! Retire ONLY this identity's unlaunched dispatch intent so retries
            # can dispatch cleanly while preserving all other commit partitions.
            records.pop(cur_key, None)
            _persist_partitioned_state(run_state_path, records)
            sys.stderr.write(
                f'❌ Failed to spawn local gh process before dispatching workflow for {expected_commit[:12]} '
                f'({spawn_exc}); cleared unlaunched dispatch intent for this commit only.\n'
            )
            raise SystemExit(1)
        if rc == 124:
            sys.stderr.write(
                f'❌ Timed out dispatching remote release build after {timeout_total:.1f}s '
                f'(dispatch_token={dispatch_token}); preserved intent at {run_state_path} for reconciliation on resume.\n'
            )
            raise SystemExit(124)
        if rc != 0:
            if err:
                sys.stderr.write(err)
            sys.stderr.write(
                f'❌ Failed to dispatch remote release build workflow (rc={rc}, dispatch_token={dispatch_token}); '
                f'preserved intent at {run_state_path} so resume can reconcile before any retry.\n'
            )
            raise SystemExit(rc or 1)
        run_url = out.strip().splitlines()[-1].strip() if out.strip() else ''
        if run_url:
            sys.stderr.write(run_url + '\n')
        run_id = run_url.rsplit('/', 1)[-1] if run_url else ''
        if not re.fullmatch(r'[0-9]+', run_id):
            # Attempt immediate token reconciliation within remaining budget when gh omits run URL!
            rec_status, rec_id, rec_url, rec_detail = reconcile_pending_dispatch(dispatch_token, dispatch_started_at)
            if rec_status == 'found':
                run_id, run_url = rec_id, rec_url
            else:
                sys.stderr.write(
                    f'Missing workflow run ID (dispatch_token={dispatch_token}; {rec_detail}); '
                    f'preserved intent at {run_state_path} for reconciliation on resume.\n'
                )
                raise SystemExit(124 if rec_status == 'timeout' else 1)
        # Persist run ID + pinned commit BEFORE waiting so local timeout or interruption can rejoin cleanly (B16-05).
        records[cur_key] = {
            'version': expected_version,
            'ref': ref,
            'commit': expected_commit,
            'repo': target_repo,
            'dispatch_state': 'dispatched',
            'dispatch_token': dispatch_token,
            'dispatch_started_at': dispatch_started_at,
            'run_id': run_id,
            'run_url': run_url,
        }
        _persist_partitioned_state(run_state_path, records, cur_key)

    already_succeeded = (
        rejoined_info is not None
        and str(rejoined_info.get('status') or '').strip().lower() == 'completed'
        and str(rejoined_info.get('conclusion') or '').strip().lower() == 'success'
    )

    if not already_succeeded:
        rc, _, _ = run_bounded(['gh', 'run', 'watch', run_id, '--repo', target_repo, '--exit-status'], capture_stdout=False, stream_to_stderr=True)
        if rc == 124:
            sys.stderr.write(
                f'❌ Remote release build watch timed out after {timeout_total:.1f}s (run_id={run_id}); '
                f'reaped local waiter and recorded resumable run at {run_state_path}.\n'
            )
            raise SystemExit(124)
        if rc != 0:
            sys.stderr.write(f'❌ Remote release build run {run_id} failed (rc={rc}).\n')
            raise SystemExit(rc)

    rc, out, err = run_bounded(['gh', 'run', 'view', run_id, '--repo', target_repo, '--json', 'headSha', '--jq', '.headSha'])
    if rc == 124:
        sys.stderr.write(f'❌ Timed out reading remote build metadata for run {run_id}; recorded resumable run at {run_state_path}.\n')
        raise SystemExit(124)
    if rc != 0:
        if err:
            sys.stderr.write(err)
        raise SystemExit(rc or 1)
    actual_commit = out.strip()
    if actual_commit != expected_commit:
        sys.stderr.write('Workflow commit mismatch\n')
        raise SystemExit(1)

    # B33-01: Preflight custom FLUX_REMOTE_APP_RECEIPT_OUT BEFORE downloading or promoting so a
    # misdirected path inside any `.app` bundle, build tree, or reserved release evidence file is
    # rejected up front, and any pre-existing file must be a recognized prior remote app receipt
    # whose identity is rechecked before replacement!
    custom_receipt_raw = os.environ.get('FLUX_REMOTE_APP_RECEIPT_OUT', '').strip()
    validated_custom_receipt: Path | None = None
    custom_receipt_initial_id: str | None = None

    def _is_reserved_receipt_target(candidate: Path, reserved_dirs: list[Path]) -> str | None:
        resolved_parent = Path(os.path.realpath(str(candidate.parent)))
        resolved_leaf = resolved_parent / candidate.name
        if candidate.is_symlink():
            return 'destination is a symlink'
        if candidate.is_dir():
            return 'destination is a directory'
        # Reject anything inside ANY `.app` bundle (whether currently existing or target path)!
        for part in [resolved_leaf, *resolved_leaf.parents]:
            if part.name.endswith('.app'):
                return f'destination lies inside an application bundle ({part})'
        # Reject paths inside active remote release build/download/extract/promotion directories!
        for rdir in reserved_dirs:
            r_res = Path(os.path.realpath(str(rdir)))
            if resolved_leaf == r_res or r_res in resolved_leaf.parents:
                return f'destination lies inside build directory {r_res}'
        name = resolved_leaf.name
        reserved_exact = {
            'release-manifest.json', 'publication-status.txt', 'Info.plist',
            'appcast.xml', 'Portfile', 'CHANGELOG.md', '.version',
        }
        reserved_patterns = (
            r'release-manifest-v.*\.json',
            r'publication-checkpoint-v.*\.json',
            r'publication-status-v.*\.txt',
            r'prep-v.*\.json',
            r'prep-intent-v.*\.json',
            r'remote-build-run-v.*\.json',
            r'homebrew-.*-v.*\.json',
            r'\.remote-release-.*',
        )
        if name in reserved_exact or any(re.fullmatch(pat, name) for pat in reserved_patterns):
            return f'destination name {name!r} is a reserved release evidence file'
        if not name.endswith('.json'):
            return f'destination name {name!r} must be a dedicated .json receipt file'
        return None

    def _is_recognized_remote_receipt(path: Path) -> bool:
        try:
            if path.is_symlink() or not path.is_file():
                return False
            obj = json.loads(path.read_text(encoding='utf-8'))
            return (
                isinstance(obj, dict)
                and obj.get('source') == 'remote'
                and all(isinstance(obj.get(k), str) and obj.get(k) for k in ('run_id', 'repo', 'commit', 'version', 'app_path', 'app_tree_sha256'))
            )
        except Exception:
            return False

    def _file_identity_or_none(path: Path) -> str | None:
        try:
            st = os.lstat(path)
            if os.path.islink(path) or not os.path.isfile(path):
                return None
            return f'{st.st_dev}:{st.st_ino}'
        except OSError:
            return None

    build_root = cwd / 'build'
    build_root.mkdir(parents=True, exist_ok=True)
    planned_output_dir = build_root / f'remote-release-{run_id}'
    if custom_receipt_raw:
        raw_p = Path(custom_receipt_raw).expanduser()
        cand_p = raw_p if raw_p.is_absolute() else (cwd / raw_p)
        resolved_p = Path(os.path.realpath(str(cand_p.parent))) / cand_p.name
        reason = _is_reserved_receipt_target(cand_p, [planned_output_dir])
        if reason is not None:
            sys.stderr.write(f'❌ Invalid FLUX_REMOTE_APP_RECEIPT_OUT={custom_receipt_raw!r}: {reason}.\n')
            raise SystemExit(2)
        if os.path.lexists(resolved_p):
            if not _is_recognized_remote_receipt(resolved_p):
                sys.stderr.write(
                    f'❌ Refusing FLUX_REMOTE_APP_RECEIPT_OUT={custom_receipt_raw!r}: existing file is not a recognized remote app receipt.\n'
                )
                raise SystemExit(2)
            custom_receipt_initial_id = _file_identity_or_none(resolved_p)
        validated_custom_receipt = resolved_p

    # B21-08: Always download into a fresh per-attempt directory AND extract into a second empty
    # directory so stale metadata or a stale extracted FluxMarkdown.app from an earlier attempt
    # can NEVER satisfy validation on retry!
    dl_dir = Path(tempfile.mkdtemp(prefix=f'.remote-release-{run_id}-dl-', dir=str(build_root)))
    sealed_dir = Path(tempfile.mkdtemp(prefix=f'.remote-release-{run_id}-sealed-', dir=str(build_root)))
    os.chmod(sealed_dir, 0o700)
    extract_dir = Path(tempfile.mkdtemp(prefix=f'.remote-release-{run_id}-extract-', dir=str(build_root)))
    initial_extract_dev_ino = _dir_identity_or_none(extract_dir) or ''
    published_extract = False
    preserve_extract_dir = False
    swapped_with_prev = False
    import ctypes as _ctypes_clean

    def _rename_excl_dirs_outer(src_dir: Path, dst_dir: Path) -> bool:
        libc = _ctypes_clean.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
        libc.renameatx_np.argtypes = [_ctypes_clean.c_int, _ctypes_clean.c_char_p, _ctypes_clean.c_int, _ctypes_clean.c_char_p, _ctypes_clean.c_uint]
        libc.renameatx_np.restype = _ctypes_clean.c_int
        return libc.renameatx_np(-2, os.fsencode(str(src_dir)), -2, os.fsencode(str(dst_dir)), 0x00000004) == 0
    try:
        rc, out, err = run_bounded(['gh', 'run', 'download', run_id, '--repo', target_repo, '-n', 'release-app', '-D', str(dl_dir)])
        if rc == 124:
            sys.stderr.write(f'❌ Timed out downloading remote release artifact for run {run_id}; recorded resumable run at {run_state_path}.\n')
            raise SystemExit(124)
        if rc != 0:
            if err:
                sys.stderr.write(err)
            raise SystemExit(rc or 1)

        def _require_fresh_file(name: str) -> Path:
            p = dl_dir / name
            if p.is_symlink() or not p.is_file():
                sys.stderr.write(f'❌ Downloaded remote artifact for run {run_id} is missing required file: {name}\n')
                raise SystemExit(1)
            return p

        commit_txt = _require_fresh_file('commit.txt').read_text(encoding='utf-8').strip()
        if commit_txt != expected_commit:
            sys.stderr.write(f'❌ Downloaded artifact commit.txt ({commit_txt[:12]}) does not match expected {expected_commit[:12]}\n')
            raise SystemExit(1)
        version_txt = _require_fresh_file('version.txt').read_text(encoding='utf-8').strip()
        if version_txt != expected_version:
            sys.stderr.write(f'❌ Downloaded artifact version.txt ({version_txt!r}) does not match expected {expected_version!r}\n')
            raise SystemExit(1)
        # B27-39: Parse complete shasum records (`<64-hex>  <path>` or `<64-hex> *<path>`),
        # reject malformed/nameless lines or conflicting duplicate records, and require a single
        # unambiguous checksum entry for the producer's FluxMarkdown.app.zip artifact!
        sums_raw = _require_fresh_file('SHA256SUMS').read_text(encoding='utf-8')
        sums_lines = [ln for ln in sums_raw.splitlines() if ln.strip()]
        if not sums_lines:
            sys.stderr.write(f'❌ Downloaded artifact SHA256SUMS is empty for run {run_id}\n')
            raise SystemExit(1)
        by_norm_name: dict[str, str] = {}
        matched_zip_digests: list[tuple[str, str]] = []
        for raw_ln in sums_lines:
            m = re.fullmatch(r'([0-9a-fA-F]{64}) [ *](.+)', raw_ln.rstrip('\r'))
            if not m:
                sys.stderr.write(f'❌ Downloaded artifact SHA256SUMS contains malformed record {raw_ln!r} for run {run_id}\n')
                raise SystemExit(1)
            rec_hex = m.group(1).lower()
            rec_name = m.group(2).strip()
            if not rec_name:
                sys.stderr.write(f'❌ Downloaded artifact SHA256SUMS record is missing filename for run {run_id}\n')
                raise SystemExit(1)
            norm_name = rec_name[2:] if rec_name.startswith('./') else rec_name
            if norm_name in by_norm_name:
                sys.stderr.write(
                    f'❌ Downloaded artifact SHA256SUMS contains duplicate record for {norm_name!r} in run {run_id}\n'
                )
                raise SystemExit(1)
            by_norm_name[norm_name] = rec_hex
            if norm_name in ('build/artifacts/FluxMarkdown.app.zip', 'FluxMarkdown.app.zip'):
                matched_zip_digests.append((norm_name, rec_hex))
        if len(matched_zip_digests) != 1:
            sys.stderr.write(
                f'❌ Downloaded artifact SHA256SUMS must contain exactly one entry for FluxMarkdown.app.zip '
                f'(found {matched_zip_digests!r}) for run {run_id}\n'
            )
            raise SystemExit(1)
        checksum = matched_zip_digests[0][1]
        zip_path = _require_fresh_file('FluxMarkdown.app.zip')
        zip_bytes = zip_path.read_bytes()
        actual_zip_sha = hashlib.sha256(zip_bytes).hexdigest()
        if actual_zip_sha != checksum:
            sys.stderr.write(f'❌ Downloaded FluxMarkdown.app.zip sha256 ({actual_zip_sha}) disagrees with SHA256SUMS ({checksum})\n')
            raise SystemExit(1)

        # B26-07: Extract strictly from a private 0700/0400 sealed copy of the EXACT hashed ZIP
        # bytes (never re-reading mutable `zip_path`), verifying sealed inode + digest before and
        # after extraction so substituting `FluxMarkdown.app.zip` cannot swap extracted bytes!
        sealed_zip = sealed_dir / 'verified-release-app.zip'
        sfd = os.open(str(sealed_zip), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(sfd, 'wb') as sfh:
            sfh.write(zip_bytes)
            sfh.flush()
            os.fsync(sfh.fileno())
        os.chmod(sealed_zip, 0o400)
        sealed_st_before = os.lstat(sealed_zip)

        # B18-08 & B21-08: Extract into the separate empty extract_dir and require the expected
        # top-level FluxMarkdown.app directory + Info.plist from THIS extraction only!
        rc, _, err = run_bounded(['ditto', '-x', '-k', str(sealed_zip), str(extract_dir)])
        if rc == 124:
            sys.stderr.write(f'❌ Timed out extracting remote release bundle for run {run_id}; recorded resumable run at {run_state_path}.\n')
            raise SystemExit(124)
        if rc != 0:
            if err:
                sys.stderr.write(err)
            raise SystemExit(rc or 1)
        sealed_st_after = os.lstat(sealed_zip)
        if (
            sealed_zip.is_symlink()
            or (sealed_st_after.st_dev, sealed_st_after.st_ino) != (sealed_st_before.st_dev, sealed_st_before.st_ino)
            or hashlib.sha256(sealed_zip.read_bytes()).hexdigest() != checksum
        ):
            sys.stderr.write(f'❌ Sealed ZIP snapshot mutated during extraction for run {run_id}; refusing promotion.\n')
            raise SystemExit(1)

        staged_app_path = extract_dir / 'FluxMarkdown.app'
        if staged_app_path.is_symlink() or not staged_app_path.is_dir():
            sys.stderr.write(f'❌ Extracted FluxMarkdown.app.zip for run {run_id} did not produce expected top-level FluxMarkdown.app directory\n')
            raise SystemExit(1)
        staged_plist = staged_app_path / 'Contents/Info.plist'
        if staged_plist.is_symlink() or not staged_plist.is_file():
            sys.stderr.write(f'❌ Extracted FluxMarkdown.app for run {run_id} is missing Contents/Info.plist\n')
            raise SystemExit(1)
        # B31-08: Capture complete candidate identity and tree inventory IMMEDIATELY after
        # extraction (BEFORE verify_script and BEFORE _recover_interrupted_promotions), requiring
        # exact agreement across verification, recovery, promotion, and failure cleanup!
        extracted_dev_ino = _dir_identity_or_none(extract_dir) or ''
        extracted_plist_sha = _bundle_plist_sha_or_none(extract_dir) or ''
        extracted_tree_sha = _bundle_tree_inventory_sha_or_none(extract_dir) or ''
        extracted_app_tree_sha = _app_bundle_tree_digest_or_none(staged_app_path) or ''
        if (
            not initial_extract_dev_ino
            or extracted_dev_ino != initial_extract_dev_ino
            or not extracted_plist_sha
            or not extracted_tree_sha
            or not extracted_app_tree_sha
        ):
            sys.stderr.write(
                f'❌ Extracted directory {extract_dir} changed identity or could not be inventoried '
                f'immediately after extraction (initial={initial_extract_dev_ino!r}, live={extracted_dev_ino!r}); aborting.\n'
            )
            raise SystemExit(1)

        rc, plist_out, err = run_bounded([
            '/usr/libexec/PlistBuddy', '-c', 'Print :CFBundleShortVersionString',
            str(staged_plist),
        ])
        if rc == 124:
            sys.stderr.write(f'❌ Timed out reading Info.plist version from remote release bundle for run {run_id}.\n')
            raise SystemExit(124)
        if rc != 0:
            if err:
                sys.stderr.write(err)
            raise SystemExit(rc or 1)
        plist_ver = plist_out.strip()
        if plist_ver != expected_version:
            sys.stderr.write(f'❌ Extracted FluxMarkdown.app Info.plist version ({plist_ver!r}) disagrees with expected {expected_version!r}\n')
            raise SystemExit(1)

        rc, _, _ = run_bounded([verify_script, '--expected-version', expected_version, str(staged_app_path)], capture_stdout=False, stream_to_stderr=True)
        if rc == 124:
            sys.stderr.write(f'❌ Timed out verifying remote release entitlements/signatures for run {run_id}; recorded resumable run at {run_state_path}.\n')
            raise SystemExit(124)
        if rc != 0:
            sys.stderr.write(f'❌ Verifying remote release entitlements/signatures failed (exit {rc}) for run {run_id}; recorded resumable run at {run_state_path}.\n')
            raise SystemExit(rc)
        # B23-13: Final monotonic deadline check immediately BEFORE promoting the extracted app!
        if remaining_budget() <= 0:
            sys.stderr.write(f'❌ Shared remote release build deadline exceeded after final verification for run {run_id}; preserving previous extraction.\n')
            raise SystemExit(124)

        # B23-14 & B24-08: Re-check any promotion sidecar for this run (failing closed if unresolved!)
        # and re-check the monotonic deadline BEFORE promoting the extracted app!
        import ctypes as _ctypes
        output_dir = build_root / f'remote-release-{run_id}'
        promo_state_path = build_root / f'.remote-release-{run_id}.promotion.json'
        _recover_interrupted_promotions(build_root, target_run_id=run_id)
        if remaining_budget() <= 0:
            sys.stderr.write(f'❌ Shared remote release build deadline exceeded before promoting extraction for run {run_id}; preserving previous extraction.\n')
            raise SystemExit(124)

        def _atomic_swap_dirs(src_dir: Path, dst_dir: Path) -> bool:
            if os.environ.get('FLUX_TEST_DISABLE_RENAME_SWAP') == '1':
                return False
            try:
                libc = _ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
                libc.renameatx_np.argtypes = [_ctypes.c_int, _ctypes.c_char_p, _ctypes.c_int, _ctypes.c_char_p, _ctypes.c_uint]
                libc.renameatx_np.restype = _ctypes.c_int
                return libc.renameatx_np(-2, os.fsencode(str(src_dir)), -2, os.fsencode(str(dst_dir)), 0x00000002) == 0
            except Exception:
                return False

        def _rename_excl_dirs(src_dir: Path, dst_dir: Path) -> bool:
            libc = _ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
            libc.renameatx_np.argtypes = [_ctypes.c_int, _ctypes.c_char_p, _ctypes.c_int, _ctypes.c_char_p, _ctypes.c_uint]
            libc.renameatx_np.restype = _ctypes.c_int
            return libc.renameatx_np(-2, os.fsencode(str(src_dir)), -2, os.fsencode(str(dst_dir)), 0x00000004) == 0

        # B28-09, B28-10 & B31-08: Verify that `extract_dir` STILL matches the exact pre-verification
        # `initial_extract_dev_ino`, `extracted_plist_sha`, and `extracted_tree_sha` captured right
        # after extraction so a directory substituted after verification or during sidecar recovery
        # can NEVER be adopted as the verified baseline!
        verified_cand_dev_ino = _dir_identity_or_none(extract_dir) or ''
        verified_cand_plist_sha = _bundle_plist_sha_or_none(extract_dir) or ''
        verified_cand_tree_sha = _bundle_tree_inventory_sha_or_none(extract_dir) or ''
        if (
            verified_cand_dev_ino != initial_extract_dev_ino
            or verified_cand_plist_sha != extracted_plist_sha
            or verified_cand_tree_sha != extracted_tree_sha
        ):
            sys.stderr.write(
                f'❌ Extracted candidate {extract_dir} changed across verification/recovery '
                f'(id={verified_cand_dev_ino!r} expected={initial_extract_dev_ino!r}); refusing promotion.\n'
            )
            raise SystemExit(1)

        global _defer_signals, _deferred_sig
        stale_dir: Path | None = None
        stale_dir_id = ''
        prev_dev_ino = ''
        restored_prev = False
        swapped_with_prev = False
        preserve_extract_dir = False
        _deferred_sig = None
        _defer_signals = True

        def _cleanup_verified_stale_under_lock(*, remove_prev: bool) -> None:
            """B27-13: Validate stale_dir identity, sibling inventory, and displaced prev identity
            under the promotion lock before deleting anything; retire promo_state_path LAST."""
            if stale_dir is None:
                return
            prev_loc = stale_dir / 'prev'
            cur_stale_id = _dir_identity_or_none(stale_dir)
            if cur_stale_id is None or (stale_dir_id and cur_stale_id != stale_dir_id):
                raise RuntimeError(
                    f'stale recovery directory {stale_dir} identity mismatch '
                    f'(live={cur_stale_id!r}, expected={stale_dir_id!r}); preserving directory and sidecar'
                )
            allowed_entries = {'prev'} if remove_prev else set()
            unexpected_siblings = sorted(set(os.listdir(stale_dir)) - allowed_entries)
            if unexpected_siblings:
                raise RuntimeError(
                    f'unexpected sibling entries {unexpected_siblings!r} inside {stale_dir}; '
                    'preserving recovery directory and sidecar untouched'
                )
            if remove_prev and (prev_loc.exists() or prev_loc.is_symlink()):
                cur_prev_id = _dir_identity_or_none(prev_loc)
                if cur_prev_id is None or not prev_dev_ino or cur_prev_id != prev_dev_ino:
                    raise RuntimeError(
                        f'displaced previous directory {prev_loc} identity mismatch '
                        f'(live={cur_prev_id!r}, expected={prev_dev_ino!r}); preserving directory and sidecar'
                    )
                if os.environ.get('FLUX_TEST_FAIL_STALE_CLEANUP') == '1':
                    raise OSError('injected remote fallback stale cleanup failure')
                shutil.rmtree(prev_loc)
            remaining = os.listdir(stale_dir)
            if remaining:
                raise RuntimeError(
                    f'stale recovery directory {stale_dir} not empty after verified cleanup ({remaining!r}); retaining sidecar'
                )
            os.rmdir(stale_dir)
            _durable_unlink(promo_state_path)

        try:
            with acquire_promotion_lock(build_root):
                # B26-06: Recheck monotonic deadline under the promotion lock immediately before the first mutation!
                if remaining_budget() <= 0:
                    sys.stderr.write(f'❌ Shared remote release build deadline exceeded under promotion lock for run {run_id}; preserving previous extraction.\n')
                    raise SystemExit(124)
                try:
                    if output_dir.exists() or output_dir.is_symlink():
                        if _dir_identity_or_none(extract_dir) != verified_cand_dev_ino or _bundle_tree_inventory_sha_or_none(extract_dir) != verified_cand_tree_sha:
                            raise RuntimeError(f'verified candidate extraction {extract_dir} changed before promotion; preserving previous output')
                        # B30-19: Recheck absolute monotonic deadline AFTER candidate inventory hashing
                        # and immediately BEFORE atomic exchange!
                        if remaining_budget() <= 0:
                            raise _PromotionTimeoutExpired(
                                f'Shared remote release build deadline exceeded after candidate verification for run {run_id}'
                            )
                        prev_dev_ino = _dir_identity_or_none(output_dir) or ''
                        # B35-19: Prepare quarantine directory AND persist durable exchange intent
                        # BEFORE invoking `_atomic_swap_dirs` so a low-disk mkdtemp failure or hard
                        # stop right after the swap can NEVER orphan the displaced previous extraction!
                        q_disp_dir: Path | None = None
                        q_disp_id = ''
                        q_disp_prev: Path | None = None
                        pre_swap_ready = False
                        if os.environ.get('FLUX_TEST_DISABLE_EXCHANGE') != '1':
                            if os.environ.get('FLUX_TEST_FAIL_POST_SWAP_MKDTEMP') == '1':
                                raise OSError('injected pre-swap displaced quarantine mkdtemp failure')
                            q_disp_dir = Path(tempfile.mkdtemp(prefix=f'.remote-release-{run_id}-displaced-', dir=str(build_root)))
                            q_disp_id = _dir_identity_or_none(q_disp_dir) or ''
                            q_disp_prev = q_disp_dir / 'prev'
                            atomic_write_json(promo_state_path, {
                                'version': expected_version,
                                'run_id': run_id,
                                'phase': 'exchanging_prev',
                                'displaced_layout': 'exchange_pair',
                                'output_dir': str(output_dir),
                                'candidate_dir': str(extract_dir),
                                'displaced_prev': str(extract_dir),
                                'quarantine_dir': str(q_disp_dir),
                                'stale_dir_dev_ino': q_disp_id,
                                'prev_dev_ino': prev_dev_ino,
                                'candidate_dev_ino': verified_cand_dev_ino,
                                'candidate_plist_sha256': verified_cand_plist_sha,
                                'candidate_tree_sha256': verified_cand_tree_sha,
                            })
                            pre_swap_ready = True
                        if pre_swap_ready and _atomic_swap_dirs(extract_dir, output_dir):
                            # B29-03: Mark exchange immediately BEFORE reading either tree so any
                            # post-swap I/O error or mismatch reverses safely or preserves the
                            # displaced previous extraction untouched (excluded from finally cleanup)!
                            swapped_with_prev = True
                            _fsync_dir(output_dir.parent)
                            if os.environ.get('FLUX_TEST_FAIL_POST_SWAP_CHECK') == '1':
                                raise OSError('injected post-swap verification I/O error')
                            if _dir_identity_or_none(output_dir) != verified_cand_dev_ino or _bundle_tree_inventory_sha_or_none(output_dir) != verified_cand_tree_sha:
                                raise RuntimeError(f'promoted output {output_dir} failed post-swap verification')
                            published_extract = True
                            swapped_with_prev = False
                            # B30-04 & B35-19: Move verified displaced previous output into the
                            # pre-created quarantine dir and verify its exact `(dev:ino)` matches
                            # `prev_dev_ino` before deleting and retiring `promo_state_path`!
                            if q_disp_dir is None or q_disp_prev is None:
                                raise RuntimeError('Missing pre-created quarantine directory after atomic exchange')
                            if not _rename_excl_dirs(extract_dir, q_disp_prev):
                                try:
                                    os.rmdir(q_disp_dir)
                                except OSError:
                                    pass
                                atomic_write_json(promo_state_path, {
                                    'version': expected_version,
                                    'run_id': run_id,
                                    'phase': 'displaced_cleanup_pending',
                                    'displaced_layout': 'bare_extract',
                                    'output_dir': str(output_dir),
                                    'displaced_prev': str(extract_dir),
                                    'prev_dev_ino': prev_dev_ino,
                                    'candidate_dev_ino': verified_cand_dev_ino,
                                    'candidate_plist_sha256': verified_cand_plist_sha,
                                    'candidate_tree_sha256': verified_cand_tree_sha,
                                })
                                raise RuntimeError(
                                    f'Promoted {output_dir}, but could not quarantine displaced directory {extract_dir} '
                                    f'for verified cleanup; retained recovery sidecar {promo_state_path}'
                                )
                            cur_disp_id = _dir_identity_or_none(q_disp_prev)
                            if not prev_dev_ino or cur_disp_id != prev_dev_ino:
                                restored_foreign_loc = str(q_disp_prev)
                                if _rename_excl_dirs(q_disp_prev, extract_dir):
                                    restored_foreign_loc = str(extract_dir)
                                    try:
                                        os.rmdir(q_disp_dir)
                                    except OSError:
                                        pass
                                atomic_write_json(promo_state_path, {
                                    'version': expected_version,
                                    'run_id': run_id,
                                    'phase': 'displaced_cleanup_mismatch',
                                    'output_dir': str(output_dir),
                                    'displaced_prev': restored_foreign_loc,
                                    'expected_prev_dev_ino': prev_dev_ino,
                                    'observed_dev_ino': cur_disp_id,
                                    'candidate_dev_ino': verified_cand_dev_ino,
                                })
                                raise RuntimeError(
                                    f'Promoted {output_dir}, but displaced directory identity mismatch '
                                    f'(observed={cur_disp_id!r}, expected={prev_dev_ino!r}); preserved untouched at '
                                    f'{restored_foreign_loc} with recovery sidecar {promo_state_path}'
                                )
                            # R61 B-F03: Sync BOTH parent directories and durably transition the
                            # sidecar to `displaced_cleanup_pending` BEFORE starting recursive
                            # removal so a hard stop during `rmtree` resumes cleanly without
                            # tripping over a non-empty exchange quarantine directory!
                            _fsync_dir(q_disp_dir)
                            _fsync_dir(extract_dir.parent)
                            if os.environ.get('FLUX_TEST_STOP_AFTER_QUARANTINE_MOVE') == '1':
                                os._exit(96)
                            atomic_write_json(promo_state_path, {
                                'version': expected_version,
                                'run_id': run_id,
                                'phase': 'displaced_cleanup_pending',
                                'displaced_layout': 'quarantine',
                                'output_dir': str(output_dir),
                                'displaced_prev': str(q_disp_prev),
                                'stale_dir_dev_ino': q_disp_id,
                                'prev_dev_ino': prev_dev_ino,
                                'candidate_dev_ino': verified_cand_dev_ino,
                                'candidate_plist_sha256': verified_cand_plist_sha,
                                'candidate_tree_sha256': verified_cand_tree_sha,
                            })
                            try:
                                if os.environ.get('FLUX_TEST_FAIL_DISPLACED_CLEANUP') == '1':
                                    raise OSError('injected displaced directory cleanup failure')
                                shutil.rmtree(q_disp_prev)
                                os.rmdir(q_disp_dir)
                                _durable_unlink(promo_state_path)
                            except OSError as disp_rm_err:
                                raise RuntimeError(
                                    f'Promoted {output_dir}, but failed to remove verified displaced output '
                                    f'{q_disp_prev} ({disp_rm_err}); retained paths and sidecar {promo_state_path}'
                                ) from disp_rm_err
                        else:
                            if q_disp_dir is not None:
                                try:
                                    os.rmdir(q_disp_dir)
                                except OSError:
                                    pass
                            _durable_unlink(promo_state_path)
                            stale_dir = Path(tempfile.mkdtemp(prefix=f'.remote-release-{run_id}-stale-', dir=str(build_root)))
                            stale_target = stale_dir / 'prev'
                            stale_dir_id = _dir_identity_or_none(stale_dir) or ''
                            cand_dev_ino = verified_cand_dev_ino
                            cand_plist_sha = verified_cand_plist_sha
                            cand_tree_sha = verified_cand_tree_sha
                            prev_dev_ino = _dir_identity_or_none(output_dir) or ''
                            atomic_write_json(promo_state_path, {
                                'version': expected_version,
                                'run_id': run_id,
                                'phase': 'displacing_prev',
                                'output_dir': str(output_dir),
                                'displaced_prev': str(stale_target),
                                'stale_dir_dev_ino': stale_dir_id,
                                'prev_dev_ino': prev_dev_ino,
                                'candidate_dir': str(extract_dir),
                                'candidate_dev_ino': cand_dev_ino,
                                'candidate_plist_sha256': cand_plist_sha,
                                'candidate_tree_sha256': cand_tree_sha,
                            })
                            os.replace(output_dir, stale_target)
                            _fsync_dir(output_dir.parent)
                            atomic_write_json(promo_state_path, {
                                'version': expected_version,
                                'run_id': run_id,
                                'phase': 'placing_candidate',
                                'output_dir': str(output_dir),
                                'displaced_prev': str(stale_target),
                                'stale_dir_dev_ino': stale_dir_id,
                                'prev_dev_ino': prev_dev_ino,
                                'candidate_dir': str(extract_dir),
                                'candidate_dev_ino': cand_dev_ino,
                                'candidate_plist_sha256': cand_plist_sha,
                                'candidate_tree_sha256': cand_tree_sha,
                            })
                            # Optional deterministic test barrier right before placing candidate (B27-13).
                            if os.environ.get('FLUX_TEST_REMOTE_PROMOTE_BEFORE_PLACE_READY_FILE'):
                                Path(os.environ['FLUX_TEST_REMOTE_PROMOTE_BEFORE_PLACE_READY_FILE']).write_text(
                                    str(stale_dir) + '\n', encoding='utf-8'
                                )
                            if os.environ.get('FLUX_TEST_REMOTE_PROMOTE_BEFORE_PLACE_RELEASE_FILE'):
                                _dl_bp = time.monotonic() + 10.0
                                while time.monotonic() < _dl_bp and not Path(os.environ['FLUX_TEST_REMOTE_PROMOTE_BEFORE_PLACE_RELEASE_FILE']).exists():
                                    time.sleep(0.02)
                            if os.environ.get('FLUX_TEST_REMOTE_PROMOTE_SIGNAL_AFTER_FIRST_RENAME') == '1':
                                os.kill(os.getpid(), signal.SIGTERM)
                            # B28-12: Re-check absolute monotonic deadline immediately BEFORE placing
                            # candidate! If exhausted, restore `prev` and return 124 (never report success!).
                            if remaining_budget() <= 0:
                                raise _PromotionTimeoutExpired(
                                    f'Shared remote release build deadline exceeded after displacement for run {run_id}'
                                )
                            # B28-09 & B30-19: Re-verify exact candidate identity AND full bundle
                            # inventory, then recheck monotonic deadline IMMEDIATELY BEFORE exclusive
                            # placement so an expired budget routes through verified restoration!
                            if (
                                _dir_identity_or_none(extract_dir) != cand_dev_ino
                                or _bundle_plist_sha_or_none(extract_dir) != cand_plist_sha
                                or _bundle_tree_inventory_sha_or_none(extract_dir) != cand_tree_sha
                            ):
                                raise RuntimeError(
                                    f'candidate extraction {extract_dir} changed or was substituted before placement; '
                                    f'restoring/preserving previous extraction at {stale_target}'
                                )
                            if remaining_budget() <= 0:
                                raise _PromotionTimeoutExpired(
                                    f'Shared remote release build deadline exceeded after fallback candidate verification for run {run_id}'
                                )
                            if not _rename_excl_dirs(extract_dir, output_dir):
                                raise OSError(f'exclusive placement of candidate into {output_dir} failed (destination occupied)')
                            _fsync_dir(output_dir.parent)
                            if (
                                _dir_identity_or_none(output_dir) != cand_dev_ino
                                or _bundle_plist_sha_or_none(output_dir) != cand_plist_sha
                                or _bundle_tree_inventory_sha_or_none(output_dir) != cand_tree_sha
                            ):
                                raise RuntimeError(
                                    f'promoted destination {output_dir} failed post-placement identity/inventory verification; '
                                    f'preserving previous extraction at {stale_target}'
                                )
                            published_extract = True
                            # B27-13: Run verified identity + inventory cleanup under the promotion
                            # lock and retire promo_state_path LAST (never ignore errors or blindly rmtree!).
                            _cleanup_verified_stale_under_lock(remove_prev=True)
                    else:
                        if (
                            _dir_identity_or_none(extract_dir) != verified_cand_dev_ino
                            or _bundle_tree_inventory_sha_or_none(extract_dir) != verified_cand_tree_sha
                        ):
                            raise RuntimeError(f'verified candidate extraction {extract_dir} changed before placement')
                        if remaining_budget() <= 0:
                            raise _PromotionTimeoutExpired(
                                f'Shared remote release build deadline exceeded before placement for run {run_id}'
                            )
                        if not _rename_excl_dirs(extract_dir, output_dir):
                            raise OSError(f'exclusive placement of candidate into {output_dir} failed (destination occupied)')
                        _fsync_dir(output_dir.parent)
                        if (
                            _dir_identity_or_none(output_dir) != verified_cand_dev_ino
                            or _bundle_tree_inventory_sha_or_none(output_dir) != verified_cand_tree_sha
                        ):
                            raise RuntimeError(f'promoted destination {output_dir} failed post-placement verification')
                        published_extract = True
                    # B28-12: Final monotonic deadline check AFTER mandatory cleanup before reporting success!
                    if remaining_budget() <= 0:
                        sys.stderr.write(
                            f'❌ Shared remote release build deadline exceeded after promotion cleanup for run {run_id}; '
                            'returning timeout without reporting success.\n'
                        )
                        raise SystemExit(124)
                except BaseException as prom_exc:
                    if not published_extract and swapped_with_prev:
                        # B29-03: Reverse the atomic exchange ONLY after verifying both identities;
                        # if reversing fails or either identity diverged, preserve the displaced
                        # previous tree at `extract_dir` (excluded from finally rmtree) and record
                        # a recovery sidecar!
                        cur_out_id = _dir_identity_or_none(output_dir)
                        cur_ext_id = _dir_identity_or_none(extract_dir)
                        if (
                            prev_dev_ino
                            and cur_ext_id == prev_dev_ino
                            and cur_out_id == verified_cand_dev_ino
                            and os.environ.get('FLUX_TEST_FAIL_REVERSE_SWAP') != '1'
                            and _atomic_swap_dirs(extract_dir, output_dir)
                            and _dir_identity_or_none(output_dir) == prev_dev_ino
                            and _dir_identity_or_none(extract_dir) == verified_cand_dev_ino
                        ):
                            _fsync_dir(output_dir.parent)
                            swapped_with_prev = False
                            sys.stderr.write(
                                f'⚠️  Post-swap verification failed for {output_dir}; reversed atomic exchange and restored previous extraction.\n'
                            )
                        else:
                            preserve_extract_dir = True
                            try:
                                atomic_write_json(promo_state_path, {
                                    'version': expected_version,
                                    'run_id': run_id,
                                    'phase': 'post_swap_unverified',
                                    'output_dir': str(output_dir),
                                    'displaced_prev': str(extract_dir),
                                    'prev_dev_ino': prev_dev_ino,
                                    'candidate_dir': str(output_dir),
                                    'candidate_dev_ino': verified_cand_dev_ino,
                                    'candidate_plist_sha256': verified_cand_plist_sha,
                                    'candidate_tree_sha256': verified_cand_tree_sha,
                                })
                            except Exception as rec_exc:
                                sys.stderr.write(f'⚠️  Could not persist post-swap recovery sidecar {promo_state_path}: {rec_exc}\n')
                            sys.stderr.write(
                                f'⚠️  Post-swap verification failed for {output_dir} and reverse exchange could not be verified; '
                                f'preserving displaced previous extraction untouched at {extract_dir} (sidecar: {promo_state_path}).\n'
                            )
                    if not published_extract and stale_dir is not None and (stale_dir / 'prev').exists():
                        if not output_dir.exists() and not output_dir.is_symlink():
                            try:
                                if _dir_identity_or_none(stale_dir / 'prev') != prev_dev_ino:
                                    raise RuntimeError('displaced previous directory identity mismatch before restore')
                                if not _rename_excl_dirs(stale_dir / 'prev', output_dir):
                                    raise OSError(f'exclusive restore from {stale_dir / "prev"} to {output_dir} failed')
                                _fsync_dir(output_dir.parent)
                                restored_prev = (_dir_identity_or_none(output_dir) == prev_dev_ino) and not (stale_dir / 'prev').exists()
                                if restored_prev:
                                    _cleanup_verified_stale_under_lock(remove_prev=False)
                            except Exception as restore_exc:
                                sys.stderr.write(
                                    f'⚠️  Failed to restore/clean previous remote extraction to {output_dir} ({restore_exc}); '
                                    f'preserving previous bundle and recovery record at {stale_dir}.\n'
                                )
                        else:
                            sys.stderr.write(
                                f'⚠️  Destination {output_dir} is now occupied after failed promotion; '
                                f'preserving previous bundle untouched at {stale_dir / "prev"}.\n'
                            )
                    if isinstance(prom_exc, _PromotionTimeoutExpired):
                        sys.stderr.write(f'❌ {prom_exc}; preserving/restoring previous extraction.\n')
                        raise SystemExit(124)
                    raise
        finally:
            _defer_signals = False
        if _deferred_sig is not None:
            sig_hit = _deferred_sig
            _deferred_sig = None
            raise _InterruptedSignal(sig_hit)
        # B32-05 & B33-17: Verify the promoted app tree matches the exact verified pre-promotion
        # bundle digest, enforce the shared deadline after the full traversal AND after durable
        # receipt publication, and recheck custom receipt target safety/identity before writing (B33-01)!
        promoted_app = output_dir / 'FluxMarkdown.app'
        promoted_app_tree_sha = _app_bundle_tree_digest_or_none(promoted_app) or ''
        if promoted_app_tree_sha != extracted_app_tree_sha:
            sys.stderr.write(
                f'❌ Promoted app bundle at {promoted_app} tree digest ({promoted_app_tree_sha[:12]}) '
                f'disagrees with verified extraction ({extracted_app_tree_sha[:12]}); refusing to emit receipt.\n'
            )
            raise SystemExit(1)
        if remaining_budget() <= 0:
            sys.stderr.write(
                f'❌ Shared remote release build deadline exceeded during final app verification for run {run_id}; '
                'preserving promoted bundle and returning timeout.\n'
            )
            raise SystemExit(124)
        receipt_obj = {
            'source': 'remote',
            'run_id': str(run_id),
            'repo': target_repo,
            'ref': ref,
            'commit': expected_commit,
            'version': expected_version,
            'app_path': str(promoted_app.resolve()),
            'app_tree_sha256': extracted_app_tree_sha,
        }
        receipt_targets: list[tuple[Path, bool]] = [(output_dir / '.remote-app-receipt.json', False)]
        if validated_custom_receipt is not None:
            reason = _is_reserved_receipt_target(validated_custom_receipt, [output_dir, dl_dir, sealed_dir, extract_dir])
            if reason is not None:
                sys.stderr.write(f'❌ Refusing to write FLUX_REMOTE_APP_RECEIPT_OUT={validated_custom_receipt}: {reason}.\n')
                raise SystemExit(2)
            if os.path.lexists(validated_custom_receipt):
                cur_id = _file_identity_or_none(validated_custom_receipt)
                if custom_receipt_initial_id is None or cur_id != custom_receipt_initial_id or not _is_recognized_remote_receipt(validated_custom_receipt):
                    sys.stderr.write(
                        f'❌ Refusing to overwrite FLUX_REMOTE_APP_RECEIPT_OUT={validated_custom_receipt}: '
                        'destination appeared or changed during remote build.\n'
                    )
                    raise SystemExit(2)
            receipt_targets.append((validated_custom_receipt, True))
        for rt, is_custom in receipt_targets:
            rt.parent.mkdir(parents=True, exist_ok=True)
            rfd, rtmp = tempfile.mkstemp(prefix=f'.{rt.name}.', suffix='.tmp', dir=str(rt.parent))
            try:
                with os.fdopen(rfd, 'w', encoding='utf-8') as rfh:
                    rfh.write(json.dumps(receipt_obj, indent=2, sort_keys=True) + '\n')
                    rfh.flush()
                    os.fsync(rfh.fileno())
                if is_custom and custom_receipt_initial_id is None:
                    try:
                        os.link(rtmp, rt)
                    except FileExistsError:
                        sys.stderr.write(
                            f'❌ Refusing to overwrite FLUX_REMOTE_APP_RECEIPT_OUT={rt}: destination appeared concurrently.\n'
                        )
                        raise SystemExit(2)
                    finally:
                        try:
                            os.unlink(rtmp)
                        except OSError:
                            pass
                    _fsync_dir(rt.parent)
                else:
                    os.replace(rtmp, rt)
                    _fsync_dir(rt.parent)
            except BaseException:
                try:
                    os.unlink(rtmp)
                except OSError:
                    pass
                raise
        if remaining_budget() <= 0:
            sys.stderr.write(
                f'❌ Shared remote release build deadline exceeded during receipt publication for run {run_id}; '
                'preserving verified state and returning timeout.\n'
            )
            raise SystemExit(124)
        print(str(promoted_app))
    finally:
        if _unresolved_pgids:
            # B31-20: Subprocess group(s) did not confirm quiescence! Preserve working directories
            # untouched and report surviving PGIDs so no live child races cleanup.
            sys.stderr.write(
                f'⚠️  Preserving remote build working directories (dl={dl_dir}, sealed={sealed_dir}, '
                f'extract={extract_dir}) because subprocess group(s) {_unresolved_pgids!r} did not confirm quiescence.\n'
            )
        else:
            shutil.rmtree(dl_dir, ignore_errors=True)
            shutil.rmtree(sealed_dir, ignore_errors=True)
            if not published_extract and not preserve_extract_dir and not swapped_with_prev:
                # B30-04 & B31-08: Restrict failure cleanup strictly to our ORIGINAL `initial_extract_dev_ino`
                # via private quarantine so an unrelated substituted tree at `extract_dir` is NEVER deleted!
                try:
                    cand_expected = initial_extract_dev_ino
                    if cand_expected and (extract_dir.exists() or extract_dir.is_symlink()):
                        cur_ext_id = _dir_identity_or_none(extract_dir)
                        if cur_ext_id == cand_expected:
                            q_fin = Path(tempfile.mkdtemp(prefix=f'.remote-release-{run_id}-cand-clean-', dir=str(build_root)))
                            q_cand = q_fin / 'cand'
                            if _rename_excl_dirs_outer(extract_dir, q_cand):
                                if _dir_identity_or_none(q_cand) == cand_expected:
                                    shutil.rmtree(q_cand, ignore_errors=True)
                                    try:
                                        os.rmdir(q_fin)
                                    except OSError:
                                        pass
                                else:
                                    if _rename_excl_dirs_outer(q_cand, extract_dir):
                                        try:
                                            os.rmdir(q_fin)
                                        except OSError:
                                            pass
                            else:
                                try:
                                    os.rmdir(q_fin)
                                except OSError:
                                    pass
                except OSError:
                    pass


try:
    with acquire_remote_state_lock(run_state_path):
        _run_remote_build()
except (_InterruptedSignal, KeyboardInterrupt) as _exc:
    _sig_num = _exc.signum if isinstance(_exc, _InterruptedSignal) else signal.SIGINT
    sys.stderr.write(f'❌ Remote release build interrupted (signal={_sig_num}); state preserved at {run_state_path}.\n')
    raise SystemExit(128 + _sig_num)
PY_REMOTE_BUILD
