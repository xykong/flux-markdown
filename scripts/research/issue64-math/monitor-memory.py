from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import uuid
from process_identity import web_content_pid

root = Path(__file__).resolve().parents[3]
out = Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)
bundle = Path(sys.argv[3]) if len(sys.argv) > 3 else root / 'web-renderer/dist'
workload = Path(sys.argv[4]) if len(sys.argv) > 4 else root / 'scripts/research/issue64-math/memory-cycle.js'

# Acquire a non-blocking exclusive lock BEFORE checking pre-existing evidence files so two
# concurrent invocations targeting the same output directory can never race past preflight
# and interleave stdout.json, process-identity.json, and samples.json (B5-28).
lock_path = out / '.monitor.lock'
lock_handle = open(lock_path, 'a+', encoding='utf-8')
try:
    fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError as exc:
    lock_handle.close()
    raise SystemExit(f'Refusing concurrent monitor-memory run on same output directory ({out}): {exc}')

run_id = str(uuid.uuid4())
terminated_by_signal = None


def _handle_signal(signum, _frame):
    global terminated_by_signal
    terminated_by_signal = signum
    # Raise SystemExit so Python enters the `finally:` block and cleanly terminates + reaps the child probe (B5-31).
    raise SystemExit(128 + signum)


signal.signal(signal.SIGTERM, _handle_signal)
signal.signal(signal.SIGINT, _handle_signal)


def processes():
    rows = subprocess.check_output(['ps', '-eo', 'pid=,rss=,stat=,comm='], text=True).splitlines()
    return {int(parts[0]): {'rssKiB': int(parts[1]), 'state': parts[2], 'executable': parts[3]}
            for row in rows if len(parts := row.split(None, 3)) == 4}


def query_started_at(pid: int) -> tuple[str | None, str | None]:
    try:
        out_str = subprocess.check_output(['ps', '-p', str(pid), '-o', 'lstart='], text=True, stderr=subprocess.PIPE).strip()
        if out_str:
            return out_str, None
        return None, 'empty lstart output (process likely exited before inspection)'
    except (subprocess.CalledProcessError, OSError) as exc:
        return None, f'ps lstart lookup failed: {exc}'


def write_json_atomic(path: Path, payload: dict) -> None:
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(payload, indent=2) + '\n', encoding='utf-8')
    os.replace(tmp, path)


try:
    # Refuse pre-existing evidence files so process-identity.json and samples.json from two runs
    # can never be mixed (P3-21). An empty directory or profile-footprint's own logs are allowed.
    for existing_name in ('process-identity.json', 'samples.json', 'stdout.json', 'stderr.log'):
        if (out / existing_name).exists():
            raise SystemExit(f'Refusing to mix evidence in output directory containing existing {existing_name}: {out}')

    samples = []
    reported_pid = None
    verified_pid = None
    identity_verified = False
    identity_failure_reason = None
    exit_code = None
    process_error = None

    with (out / 'stdout.json').open('w') as stdout, (out / 'stderr.log').open('w') as stderr:
        env = dict(os.environ, FLUX_MATH_PROBE_REPORT_PROCESS='1')
        env.pop('FLUX_MATH_PROBE_WINDOW', None)
        p = subprocess.Popen([sys.argv[1], 'flux-renderer://bundle/index.html', str(bundle), str(workload),
                              str(root / 'Tests/fixtures/issues/64/markdown-preview-test.md'), '175'],
                             stdout=stdout, stderr=stderr, env=env)
        start = time.monotonic()
        try:
            def inspect_reported(reported: int, procs: dict) -> None:
                global reported_pid, verified_pid, identity_verified, identity_failure_reason
                if reported_pid is not None and reported != reported_pid:
                    raise RuntimeError('WebContent process changed')
                reported_pid = reported
                proc_info = procs.get(reported)
                if proc_info is None:
                    if not identity_verified:
                        identity_failure_reason = 'reported PID not observed alive in process table'
                    return
                if not proc_info['state'].startswith('Z') and 'com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent' not in proc_info['executable']:
                    raise RuntimeError('Reported PID is not a WebContent executable')
                if not identity_verified and not proc_info['state'].startswith('Z'):
                    started_at, reason = query_started_at(reported)
                    if started_at:
                        verified_pid = reported
                        identity_verified = True
                        identity_failure_reason = None
                        if not (out / 'process-identity.json').exists():
                            write_json_atomic(out / 'process-identity.json', {
                                'runId': run_id,
                                'probePid': p.pid,
                                'webContentPid': verified_pid,
                                'source': 'owned WKWebView SPI',
                                'startedAt': started_at,
                                'selectedFromNewProcesses': False,
                            })
                    else:
                        identity_failure_reason = reason

            while p.poll() is None:
                trace = (out / 'stderr.log').read_text(encoding='utf-8', errors='replace')
                reported = web_content_pid(trace)
                procs = processes()
                if p.poll() is not None:
                    break
                if reported is not None:
                    inspect_reported(reported, procs)
                phases = [line for line in trace.splitlines() if 'MEMPHASE' in line]
                if identity_verified and verified_pid is not None:
                    alive = verified_pid in procs and not procs[verified_pid]['state'].startswith('Z')
                    samples.append({'seconds': round(time.monotonic() - start, 2),
                                    'rssKiB': procs[verified_pid]['rssKiB'] if alive else 0,
                                    'processExists': alive, 'phase': phases[-1] if phases else 'startup'})
                time.sleep(1)

            # Read final trace after process exit so fast-failing workloads still record identity/exit code (P3-22, B5-29).
            exit_code = p.wait()
            final_trace = (out / 'stderr.log').read_text(encoding='utf-8', errors='replace')
            final_reported = web_content_pid(final_trace)
            if final_reported is not None:
                inspect_reported(final_reported, processes())
                if not identity_verified and not (out / 'process-identity.json').exists():
                    write_json_atomic(out / 'process-identity.json', {
                        'runId': run_id,
                        'probePid': p.pid,
                        'webContentPid': final_reported,
                        'identityVerified': False,
                        'identityFailureReason': identity_failure_reason or 'process exited before live verification',
                        'source': 'owned WKWebView SPI',
                        'startedAt': None,
                        'selectedFromNewProcesses': False,
                    })
        except BaseException as exc:
            process_error = exc
            raise
        finally:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait(timeout=5)
            if exit_code is None:
                exit_code = p.returncode

            live_samples = [s for s in samples if s.get('processExists')]
            # Always persist samples.json before exiting so fast-failing/interrupted runs leave
            # complete structured evidence without hiding workload exit codes (B5-29, B5-30).
            write_json_atomic(out / 'samples.json', {
                'runId': run_id,
                'exit': exit_code,
                'webpid': verified_pid if identity_verified else reported_pid,
                'reportedPid': reported_pid,
                'identityVerified': identity_verified,
                'identityEstablished': identity_verified,
                'identityFailureReason': identity_failure_reason,
                'liveSampleCount': len(live_samples),
                'terminatedBySignal': terminated_by_signal,
                'bundle': str(bundle),
                'workload': str(workload),
                'samples': samples,
            })

    print('exit', exit_code, 'webpid', verified_pid if identity_verified else (reported_pid if reported_pid is not None else 'unknown'))
    if exit_code is not None and exit_code != 0:
        raise SystemExit(exit_code if exit_code > 0 else 1)
    if not identity_verified:
        raise SystemExit(f'Owned WebContent identity was not verified ({identity_failure_reason or "no live WebContent process observed"})')
    if not any(s.get('processExists') for s in samples):
        raise SystemExit('No live WebContent memory sample was captured during workload execution')
finally:
    try:
        fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
    finally:
        lock_handle.close()
