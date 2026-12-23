#!/bin/bash
# Build this exact commit using the pinned macOS 11-capable CI toolchain.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

ref=${1:?Usage: build-release-remotely.sh REF [EXPECTED_COMMIT]}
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

run_state_file="$PWD/build/artifacts/remote-build-run-v${expected_version}.json"
mkdir -p "$(dirname "$run_state_file")"

# B16-05, B18-08, B18-17: Enforce ONE shared monotonic deadline from GitHub repo access preflight
# through dispatch/reconciliation, watch, metadata read, download, extraction, plist inspection,
# and release verification; persist a dispatch intent with a unique token BEFORE dispatching so a
# lost response reconciles cleanly without duplicate builds!
exec python3 - "$TARGET_REPO" "$ref" "$expected_commit" "$expected_version" "$run_state_file" "$deadline_seconds" "$SCRIPT_DIR/verify-release-entitlements.sh" "$PWD" <<'PY_REMOTE_BUILD'
from __future__ import annotations
import datetime
import errno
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


class _InterruptedSignal(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(f'interrupted by signal {signum}')
        self.signum = signum


def _handle_signal(signum: int, _frame) -> None:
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


def _terminate_and_reap_group(proc: subprocess.Popen) -> bool:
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


def run_bounded(argv: list[str], *, capture_stdout: bool = True, stream_to_stderr: bool = False) -> tuple[int, str, str]:
    rem = remaining_budget()
    if rem <= 0:
        return 124, '', 'shared remote release build deadline exceeded'
    stdout_target = subprocess.PIPE if capture_stdout else (sys.stderr if stream_to_stderr else subprocess.DEVNULL)
    stderr_target = subprocess.PIPE if capture_stdout else sys.stderr
    proc = subprocess.Popen(
        argv,
        stdout=stdout_target,
        stderr=stderr_target,
        text=True,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=rem)
        return proc.returncode, (out or ''), (err or '')
    except subprocess.TimeoutExpired:
        _terminate_and_reap_group(proc)
        return 124, '', ''
    except (_InterruptedSignal, KeyboardInterrupt) as exc:
        # B17-16: Terminate and reap only our owned local process group while preserving run_state_path!
        _terminate_and_reap_group(proc)
        sig_num = exc.signum if isinstance(exc, _InterruptedSignal) else signal.SIGINT
        sys.stderr.write(
            f'❌ Remote release build waiter interrupted (signal={sig_num}); '
            f'reaped local subprocess group and preserved resumable run state at {run_state_path}.\n'
        )
        raise SystemExit(128 + sig_num)


def _is_definitive_not_found(err_text: str) -> bool:
    low = err_text.lower()
    return ('http 404' in low) or ('not found' in low and '404' in low) or ('could not find' in low and 'run' in low)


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
    head_sha = str(info.get('headSha') or '').strip()
    status = str(info.get('status') or '').strip().lower()
    conclusion = str(info.get('conclusion') or '').strip().lower()
    if not head_sha or not status:
        return 'transient-error', None, f'Incomplete run metadata from gh run view for run {run_id}'
    if head_sha != expected_commit:
        return 'terminal-retire', None, f'Saved run {run_id} headSha ({head_sha[:12]}) differs from expected ({expected_commit[:12]})'
    if status in ('queued', 'in_progress', 'waiting', 'pending', 'requested'):
        return 'rejoin', info, ''
    if status == 'completed':
        if conclusion != 'success':
            return 'terminal-retire', None, f'Saved run {run_id} completed with conclusion={conclusion or "unknown"}'
        # B17-14: Verify exact available non-expired `release-app` artifact BEFORE reusing a completed run!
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
        if pages is None or not all(isinstance(p, dict) and isinstance(p.get('artifacts'), list) for p in pages):
            return 'transient-error', None, f'Malformed artifact inventory schema for run {run_id}'
        artifacts = [a for p in pages for a in p['artifacts'] if isinstance(a, dict)]
        has_live_artifact = any(a.get('name') == 'release-app' and a.get('expired') is False for a in artifacts)
        if has_live_artifact:
            return 'rejoin', info, ''
        return 'terminal-retire', None, f'Saved run {run_id} no longer has an unexpired release-app artifact'
    return 'transient-error', None, f'Unrecognized run status {status!r} for run {run_id}'


# B18-08: Run GitHub repository access preflight UNDER the shared monotonic deadline!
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


def reconcile_pending_dispatch(dispatch_token: str) -> tuple[str, str, str, str]:
    """Reconcile an unknown dispatch outcome by unique dispatch_token (B18-17).
    Returns (status, run_id, run_url, detail) where status is one of:
      'found', 'pending', 'ambiguous', 'timeout', 'transient-error'.
    """
    rc, out, err = run_bounded([
        'gh', 'run', 'list',
        '--workflow', 'release-build.yml',
        '--repo', target_repo,
        '--event', 'workflow_dispatch',
        '--limit', '25',
        '--json', 'databaseId,displayTitle,headSha,status,conclusion,url',
    ])
    if rc == 124:
        return 'timeout', '', '', f'Timed out reconciling pending workflow dispatch token {dispatch_token}'
    if rc != 0:
        return 'transient-error', '', '', f'Could not query workflow runs to reconcile {dispatch_token} (rc={rc}): {(err or out).strip()}'
    try:
        runs = json.loads(out)
    except Exception as exc:
        return 'transient-error', '', '', f'Malformed JSON from gh run list while reconciling {dispatch_token}: {exc}'
    if not isinstance(runs, list):
        return 'transient-error', '', '', f'Unexpected gh run list schema while reconciling {dispatch_token}'
    marker = f'[{dispatch_token}]'
    matches = []
    for r in runs:
        if not isinstance(r, dict):
            continue
        if str(r.get('headSha') or '').strip() != expected_commit:
            continue
        title = str(r.get('displayTitle') or '')
        if marker in title:
            rid = str(r.get('databaseId') or '').strip()
            if re.fullmatch(r'[0-9]+', rid):
                matches.append((rid, str(r.get('url') or '').strip()))
    if len(matches) == 1:
        return 'found', matches[0][0], matches[0][1], ''
    if len(matches) > 1:
        ids = ', '.join(m[0] for m in matches)
        return 'ambiguous', '', '', f'Multiple workflow runs ({ids}) matched dispatch token {dispatch_token}'
    return 'pending', '', '', f'No workflow run matching dispatch token {dispatch_token} is visible yet on {target_repo}'


run_id = ''
run_url = ''
rejoined_info = None
if run_state_path.is_file():
    try:
        saved = json.loads(run_state_path.read_text(encoding='utf-8'))
    except Exception:
        saved = None
    if (
        isinstance(saved, dict)
        and saved.get('version') == expected_version
        and saved.get('commit') == expected_commit
        and saved.get('repo') == target_repo
    ):
        cand_id = str(saved.get('run_id') or '').strip()
        pending_token = str(saved.get('dispatch_token') or '').strip()
        if not re.fullmatch(r'[0-9]+', cand_id) and pending_token:
            # B18-17: Reconcile previously persisted dispatch intent before ever dispatching a duplicate!
            rec_status, rec_id, rec_url, rec_detail = reconcile_pending_dispatch(pending_token)
            if rec_status == 'found':
                cand_id = rec_id
                saved = dict(saved)
                saved['run_id'] = rec_id
                saved['run_url'] = rec_url
                saved['dispatch_state'] = 'dispatched'
                atomic_write_json(run_state_path, saved)
                sys.stderr.write(f'ℹ️  Reconciled pending dispatch token {pending_token} -> run {rec_id} ({rec_url}).\n')
            elif rec_status == 'timeout':
                sys.stderr.write(f'❌ {rec_detail}; preserving dispatch intent at {run_state_path} without duplicate dispatch.\n')
                raise SystemExit(124)
            elif rec_status == 'pending':
                sys.stderr.write(
                    f'❌ Dispatch identification pending for token {pending_token} ({rec_detail}); '
                    f'preserving {run_state_path} without dispatching a duplicate build. '
                    'Retry once GitHub indexes the run, or remove the intent file if you verified no run was created.\n'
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
                run_state_path.unlink(missing_ok=True)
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
    # B18-17: Persist a durable dispatch intent with a unique operation token BEFORE calling GitHub
    # so a lost/timed-out dispatch response can reconcile and rejoin on resume without duplicating builds!
    dispatch_token = f'flux-{expected_version}-{uuid.uuid4().hex[:12]}'
    dispatch_started_at = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    atomic_write_json(run_state_path, {
        'version': expected_version,
        'ref': ref,
        'commit': expected_commit,
        'repo': target_repo,
        'dispatch_state': 'dispatching',
        'dispatch_token': dispatch_token,
        'dispatch_started_at': dispatch_started_at,
        'run_id': '',
        'run_url': '',
    })
    rc, out, err = run_bounded([
        'gh', 'workflow', 'run', 'release-build.yml',
        '--repo', target_repo, '--ref', ref,
        '-f', f'dispatch_token={dispatch_token}',
    ])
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
        rec_status, rec_id, rec_url, rec_detail = reconcile_pending_dispatch(dispatch_token)
        if rec_status == 'found':
            run_id, run_url = rec_id, rec_url
        else:
            sys.stderr.write(
                f'Missing workflow run ID (dispatch_token={dispatch_token}; {rec_detail}); '
                f'preserved intent at {run_state_path} for reconciliation on resume.\n'
            )
            raise SystemExit(124 if rec_status == 'timeout' else 1)
    # Persist run ID + pinned commit BEFORE waiting so local timeout or interruption can rejoin cleanly (B16-05).
    atomic_write_json(run_state_path, {
        'version': expected_version,
        'ref': ref,
        'commit': expected_commit,
        'repo': target_repo,
        'dispatch_state': 'dispatched',
        'dispatch_token': dispatch_token,
        'dispatch_started_at': dispatch_started_at,
        'run_id': run_id,
        'run_url': run_url,
    })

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

output_dir = cwd / f'build/remote-release-{run_id}'
output_dir.mkdir(parents=True, exist_ok=True)
rc, out, err = run_bounded(['gh', 'run', 'download', run_id, '--repo', target_repo, '-n', 'release-app', '-D', str(output_dir)])
if rc == 124:
    sys.stderr.write(f'❌ Timed out downloading remote release artifact for run {run_id}; recorded resumable run at {run_state_path}.\n')
    raise SystemExit(124)
if rc != 0:
    if err:
        sys.stderr.write(err)
    raise SystemExit(rc or 1)

if (output_dir / 'commit.txt').read_text(encoding='utf-8').strip() != expected_commit:
    raise SystemExit(1)
if (output_dir / 'version.txt').read_text(encoding='utf-8').strip() != expected_version:
    raise SystemExit(1)
checksum = (output_dir / 'SHA256SUMS').read_text(encoding='utf-8').split()[0]
actual_zip_sha = hashlib.sha256((output_dir / 'FluxMarkdown.app.zip').read_bytes()).hexdigest()
if actual_zip_sha != checksum:
    raise SystemExit(1)

# B18-08: Supervise post-download extraction, plist inspection, and entitlement verification under
# the SAME shared monotonic deadline and owned-PGID reaping so no phase can hold release locks forever!
rc, _, err = run_bounded(['ditto', '-x', '-k', str(output_dir / 'FluxMarkdown.app.zip'), str(output_dir)])
if rc == 124:
    sys.stderr.write(f'❌ Timed out extracting remote release bundle for run {run_id}; recorded resumable run at {run_state_path}.\n')
    raise SystemExit(124)
if rc != 0:
    if err:
        sys.stderr.write(err)
    raise SystemExit(rc or 1)

app_path = output_dir / 'FluxMarkdown.app'
rc, plist_out, err = run_bounded([
    '/usr/libexec/PlistBuddy', '-c', 'Print :CFBundleShortVersionString',
    str(app_path / 'Contents/Info.plist'),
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
    raise SystemExit(1)

rc, _, _ = run_bounded([verify_script, '--expected-version', expected_version, str(app_path)], capture_stdout=False, stream_to_stderr=True)
if rc == 124:
    sys.stderr.write(f'❌ Timed out verifying remote release entitlements/signatures for run {run_id}; recorded resumable run at {run_state_path}.\n')
    raise SystemExit(124)
if rc != 0:
    raise SystemExit(rc or 1)
print(str(app_path))
PY_REMOTE_BUILD
