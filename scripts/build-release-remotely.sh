#!/bin/bash
# Build this exact commit using the pinned macOS 11-capable CI toolchain.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

ref=${1:?Usage: build-release-remotely.sh REF [EXPECTED_COMMIT]}
pinned_commit="${2:-}"
resolve_canonical_release_repo
verify_origin_matches_target_repo
verify_github_repo_access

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

run_state_file="$PWD/build/artifacts/remote-build-run-v${expected_version}.json"
mkdir -p "$(dirname "$run_state_file")"

# B16-05: Enforce a shared monotonic deadline across dispatch/rejoin, watch, metadata read, and download,
# persisting the run ID + pinned commit BEFORE waiting so a timeout reaps ONLY local waiting commands,
# releases release locks cleanly, and allows --resume to rejoin the same run without redispatching!
exec python3 - "$TARGET_REPO" "$ref" "$expected_commit" "$expected_version" "$run_state_file" "$deadline_seconds" "$SCRIPT_DIR/verify-release-entitlements.sh" "$PWD" <<'PY_REMOTE_BUILD'
from __future__ import annotations
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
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


def _terminate_and_reap_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.communicate(timeout=1.5)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        proc.communicate(timeout=2.0)
    except subprocess.TimeoutExpired:
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except OSError:
                    pass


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
        and re.fullmatch(r'[0-9]+', str(saved.get('run_id') or ''))
    ):
        cand_id = str(saved['run_id'])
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
    rc, out, err = run_bounded(['gh', 'workflow', 'run', 'release-build.yml', '--repo', target_repo, '--ref', ref])
    if rc == 124:
        sys.stderr.write(f'❌ Timed out dispatching remote release build after {timeout_total:.1f}s.\n')
        raise SystemExit(124)
    if rc != 0:
        if err:
            sys.stderr.write(err)
        sys.stderr.write(f'❌ Failed to dispatch remote release build workflow (rc={rc}).\n')
        raise SystemExit(rc or 1)
    run_url = out.strip().splitlines()[-1].strip() if out.strip() else ''
    if run_url:
        sys.stderr.write(run_url + '\n')
    run_id = run_url.rsplit('/', 1)[-1] if run_url else ''
    if not re.fullmatch(r'[0-9]+', run_id):
        sys.stderr.write('Missing workflow run ID\n')
        raise SystemExit(1)
    # Persist run ID + pinned commit BEFORE waiting so local timeout or interruption can rejoin cleanly (B16-05).
    atomic_write_json(run_state_path, {
        'version': expected_version,
        'ref': ref,
        'commit': expected_commit,
        'repo': target_repo,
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

subprocess.run(['ditto', '-x', '-k', str(output_dir / 'FluxMarkdown.app.zip'), str(output_dir)], check=True)
app_path = output_dir / 'FluxMarkdown.app'
plist_ver = subprocess.check_output(
    ['/usr/libexec/PlistBuddy', '-c', 'Print :CFBundleShortVersionString', str(app_path / 'Contents/Info.plist')],
    text=True,
).strip()
if plist_ver != expected_version:
    raise SystemExit(1)

subprocess.run([verify_script, '--expected-version', expected_version, str(app_path)], stdout=sys.stderr, check=True)
print(str(app_path))
PY_REMOTE_BUILD
