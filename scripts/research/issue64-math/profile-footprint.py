"""Sample physical footprint after the fixed workload clears its document.

Usage: python3 profile-footprint.py PROBE_EXECUTABLE OUTPUT_DIRECTORY BUNDLE [WORKLOAD]
The output directory must be new. Only the monitor's WKWebView-reported WebContent
process is inspected, with its start time checked before each diagnostic. Raw diagnostics omit allocation content and stack traces.
"""
from __future__ import annotations

import json
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
from diagnostic_summary import leak_summary
from process_identity import normalize_lstart, process_lstart, process_ppid


class _DriverTerminationSignal(BaseException):
    def __init__(self, signum: int):
        super().__init__(f'Received signal {signum}')
        self.signum = signum


_TERMINATION_SIGNAL: int | None = None
_LAUNCHING_MONITOR = False


def _handle_driver_signal(signum, _frame):
    global _TERMINATION_SIGNAL
    if _TERMINATION_SIGNAL is None:
        _TERMINATION_SIGNAL = signum
    if not _LAUNCHING_MONITOR:
        raise _DriverTerminationSignal(signum)


signal.signal(signal.SIGTERM, _handle_driver_signal)
signal.signal(signal.SIGINT, _handle_driver_signal)
signal.signal(signal.SIGHUP, _handle_driver_signal)


def read_memphases(trace_path: Path):
    phases = []
    if not trace_path.exists():
        return phases
    for line in trace_path.read_text(encoding='utf-8', errors='replace').splitlines():
        if 'MEMPHASE ' not in line:
            continue
        _, rest = line.split('MEMPHASE ', 1)
        parts = rest.strip().split(' ', 1)
        if not parts:
            continue
        phase_name = parts[0]
        payload = None
        if len(parts) > 1:
            try:
                payload = json.loads(parts[1].strip())
            except ValueError:
                payload = None
        phases.append((phase_name, payload, parts[1] if len(parts) > 1 else ''))
    return phases


here = Path(__file__).resolve().parent
out = Path(sys.argv[2]).resolve()
out.mkdir(parents=True, exist_ok=False)
monitor = None
lifetime_w: int | None = None
terminated_signum: int | None = None
with (out / 'monitor.log').open('w') as log:
    workload = sys.argv[4] if len(sys.argv) > 4 else str(here / 'memory-footprint.js')
    raw_settle = os.environ.get('FLUX_FOOTPRINT_SETTLE_SECONDS', '10')
    try:
        settle_seconds = float(raw_settle)
    except ValueError:
        settle_seconds = float('nan')
    # B13-46: Validate finite settle interval in [0, 3600] BEFORE starting the monitor so NaN/Inf
    # can never silently skip footprint stabilization or hang forever!
    if not math.isfinite(settle_seconds) or settle_seconds < 0.0 or settle_seconds > 3600.0:
        raise SystemExit(
            f'Invalid FLUX_FOOTPRINT_SETTLE_SECONDS={raw_settle!r}: expected finite number in [0, 3600]'
        )
    # B22-66: Parse and bound FLUX_PROFILE_MONITOR_TERM_GRACE_SEC BEFORE spawning monitor so invalid
    # strings, NaN, Inf, or huge values can never break or hang cleanup inside `finally`!
    raw_grace = os.environ.get('FLUX_PROFILE_MONITOR_TERM_GRACE_SEC', '15')
    try:
        monitor_term_grace = float(raw_grace)
    except ValueError:
        monitor_term_grace = float('nan')
    if not math.isfinite(monitor_term_grace) or monitor_term_grace <= 0.0 or monitor_term_grace > 300.0:
        raise SystemExit(
            f'Invalid FLUX_PROFILE_MONITOR_TERM_GRACE_SEC={raw_grace!r}: expected finite number in (0, 300]'
        )
    try:
        if _TERMINATION_SIGNAL is not None:
            raise _DriverTerminationSignal(_TERMINATION_SIGNAL)
        lifetime_r, lifetime_w = os.pipe()
        os.set_inheritable(lifetime_r, True)
        monitor_env = dict(os.environ)
        monitor_env['FLUX_DRIVER_LIFETIME_FD'] = str(lifetime_r)
        _LAUNCHING_MONITOR = True
        try:
            monitor = subprocess.Popen(
                [sys.executable, str(here / 'monitor-memory.py'), sys.argv[1], str(out), sys.argv[3], workload],
                stdout=log,
                stderr=log,
                env=monitor_env,
                pass_fds=(lifetime_r,),
            )
        finally:
            _LAUNCHING_MONITOR = False
            try:
                os.close(lifetime_r)
            except OSError:
                pass
        if _TERMINATION_SIGNAL is not None:
            raise _DriverTerminationSignal(_TERMINATION_SIGNAL)
        deadline = time.monotonic() + 120
        cleared_payload = None
        cleared_phase_seq = None
        trace_path = out / 'stderr.log'
        while time.monotonic() < deadline:
            if _TERMINATION_SIGNAL is not None:
                raise _DriverTerminationSignal(_TERMINATION_SIGNAL)
            phases = read_memphases(trace_path)
            for idx, (phase_name, parsed, raw_json) in enumerate(phases):
                if phase_name == 'cleared-0':
                    if not isinstance(parsed, dict):
                        raise RuntimeError(f'Malformed MEMPHASE cleared-0 payload: {raw_json!r}')
                    if (
                        parsed.get('cleared') is not True
                        or parsed.get('math') != 0
                        or parsed.get('stages') != 0
                        or parsed.get('heading') != 'Cleared'
                    ):
                        raise RuntimeError(f'Document was not cleared at cleared-0: {parsed}')
                    cleared_payload = parsed
                    cleared_phase_seq = idx
                    break
            if cleared_payload is not None:
                break
            if monitor.poll() is not None:
                raise RuntimeError('Workload ended before the clear phase')
            time.sleep(0.25)
        else:
            raise TimeoutError('Clear phase not observed')

        def assert_still_in_cleared_phase(stage_label: str) -> None:
            # Verify no later MEMPHASE transition (e.g. idle-0 -> next cycle render) occurred
            # before or during vmmap/leaks capture; discard measurement if phase changed (B9-30).
            current_phases = read_memphases(trace_path)
            if (
                cleared_phase_seq is None
                or len(current_phases) != cleared_phase_seq + 1
                or current_phases[cleared_phase_seq][0] != 'cleared-0'
            ):
                latest = [name for name, _, _ in current_phases[cleared_phase_seq:]] if cleared_phase_seq is not None else []
                raise RuntimeError(
                    f'Cleared phase changed during {stage_label} (observed phases from cleared-0: {latest}); '
                    f'discarding measurement (use a single-cycle cleared-hold workload such as memory-footprint.js)'
                )

        settle_deadline = time.monotonic() + settle_seconds
        while time.monotonic() < settle_deadline:
            if _TERMINATION_SIGNAL is not None:
                raise _DriverTerminationSignal(_TERMINATION_SIGNAL)
            if monitor.poll() is not None:
                raise RuntimeError('Workload ended during settle interval')
            time.sleep(min(0.2, max(0.0, settle_deadline - time.monotonic())))
        assert_still_in_cleared_phase('post-settle')
        identity = json.loads((out / 'process-identity.json').read_text())
        if identity.get('identityVerified') is False:
            raise RuntimeError(f"WebContent identity not verified: {identity.get('identityFailureReason') or 'unknown'}")
        pid = identity['webContentPid']
        expected_start = normalize_lstart(identity.get('startedAt'))
        results = {'clearedPhaseSeq': cleared_phase_seq, 'clearedPhaseName': 'cleared-0'}
        for tool, args in [('vmmap', ['-summary']), ('leaks', ['--noContent', '--nostacks'])]:
            if monitor.poll() is not None:
                raise RuntimeError('Workload ended before diagnostics completed')
            assert_still_in_cleared_phase(f'pre-{tool}')
            current_start = process_lstart(pid)
            if not expected_start or not current_start or current_start != expected_start:
                raise RuntimeError('WebContent process identity expired or PID was reused')
            with (out / (tool + '.txt')).open('w') as capture:
                run = subprocess.run(['/usr/bin/' + tool, *args, str(pid)], stdout=capture, stderr=subprocess.STDOUT, timeout=30)
            assert_still_in_cleared_phase(f'post-{tool}')
            results[tool] = run.returncode
            captured = (out / (tool + '.txt')).read_text()
            if tool == 'vmmap' and (run.returncode != 0 or 'Physical footprint:' not in captured):
                raise RuntimeError('Physical-footprint capture failed')
            if tool == 'leaks':
                summary = leak_summary(captured)
                if summary is None or summary['pid'] != pid:
                    (out / 'diagnostic-status.json').write_text(json.dumps(results, indent=2) + '\n')
                    raise RuntimeError('Leak diagnostic did not identify the selected process')
                results['leakSummary'] = summary
                # leaks returns 0 (no leaks) or 1 (leaks reported); any other code (e.g. 2) or
                # exit-code/summary contradiction is a tool failure and must fail non-zero (P3-02).
                if run.returncode not in (0, 1):
                    (out / 'diagnostic-status.json').write_text(json.dumps(results, indent=2) + '\n')
                    raise RuntimeError(f'Leak diagnostic exited with tool error code {run.returncode}')
                reported_leaks = summary.get('count', 0)
                if (run.returncode == 0 and reported_leaks > 0) or (run.returncode == 1 and reported_leaks == 0):
                    (out / 'diagnostic-status.json').write_text(json.dumps(results, indent=2) + '\n')
                    raise RuntimeError(
                        f'Leak diagnostic exit code ({run.returncode}) contradicted summary count ({reported_leaks})'
                    )
        # leaks returns 1 for reported leaks; preserve that result, never label it a pass.
        (out / 'diagnostic-status.json').write_text(json.dumps(results, indent=2) + '\n')
        monitor.wait(timeout=120)
        samples = json.loads((out / 'samples.json').read_text())
        if monitor.returncode != 0 or samples['exit'] != 0 or samples['webpid'] != pid:
            raise RuntimeError('Workload failed or selected process changed')
        print(out)
    except _DriverTerminationSignal as sig_exc:
        terminated_signum = sig_exc.signum
    finally:
        # Ignore secondary signals during single bounded descendant cleanup (B12-29, B18-12, B20-18).
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        if 'lifetime_w' in globals() and lifetime_w is not None:
            try:
                os.close(lifetime_w)
            except OSError:
                pass
            lifetime_w = None

        def _group_alive(pgid: int) -> bool:
            try:
                os.killpg(pgid, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return True
            except OSError:
                return False

        def _process_pgid(pid_val: int):
            try:
                r_pg = subprocess.run(['/bin/ps', '-o', 'pgid=', '-p', str(pid_val)], capture_output=True, text=True, timeout=5)
                s_pg = r_pg.stdout.strip()
                return int(s_pg) if r_pg.returncode == 0 and s_pg.isdigit() else None
            except Exception:
                return None

        def _process_command(pid_val: int) -> str:
            try:
                r_cmd = subprocess.run(['/bin/ps', '-o', 'command=', '-p', str(pid_val)], capture_output=True, text=True, timeout=5)
                return r_cmd.stdout.strip() if r_cmd.returncode == 0 else ''
            except Exception:
                return ''

        def _quiesce_pgid(probe_pgid: int) -> None:
            if probe_pgid <= 0 or probe_pgid == os.getpgid(0):
                return
            try:
                os.killpg(probe_pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            grace_dl = time.monotonic() + 1.0
            while time.monotonic() < grace_dl and _group_alive(probe_pgid):
                time.sleep(0.05)
            if _group_alive(probe_pgid):
                try:
                    os.killpg(probe_pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                kill_dl = time.monotonic() + 2.0
                while time.monotonic() < kill_dl and _group_alive(probe_pgid):
                    time.sleep(0.05)

        def _cleanup_verified_probe_group(mon_pid: int, monitor_exited: bool) -> None:
            # B19-22, B20-18 & B23-46: Consult probe-launch.json and process-identity.json; verify
            # identity for BOTH watcher (`probePid`/`probePgid`) AND separate worker group
            # (`workerPid`/`workerPgid`) across live/suspended AND abruptly exited monitor states!
            for rec_file in (out / 'probe-launch.json', out / 'process-identity.json'):
                if not rec_file.exists():
                    continue
                try:
                    saved = json.loads(rec_file.read_text())
                    probe_pid = int(saved['probePid'])
                    probe_pgid = int(saved.get('probePgid') or probe_pid)
                    probe_start = normalize_lstart(saved.get('probeStartedAt'))
                    probe_exec = str(saved.get('probeExecutable') or '').strip()
                    raw_worker_pid = saved.get('workerPid')
                    worker_pid = int(raw_worker_pid) if raw_worker_pid is not None else None
                    worker_pgid = int(saved.get('workerPgid') or worker_pid) if worker_pid is not None else None
                    worker_start = normalize_lstart(saved.get('workerStartedAt'))
                    rec_monitor_pid = saved.get('monitorPid')
                    monitor_matches = (rec_monitor_pid is None) or (int(rec_monitor_pid) == mon_pid)
                    if not (monitor_matches and probe_pgid > 0 and probe_pgid != os.getpgid(0)):
                        continue
                    cur_ppid = process_ppid(probe_pid)
                    cur_pgid = _process_pgid(probe_pid)
                    cur_lstart = process_lstart(probe_pid)
                    watcher_ok = False
                    if probe_start:
                        if cur_lstart == probe_start and (
                            cur_ppid == mon_pid
                            or (monitor_exited and cur_ppid == 1 and cur_pgid == probe_pgid)
                        ):
                            watcher_ok = True
                    elif not monitor_exited and cur_ppid == mon_pid and cur_pgid == probe_pgid:
                        if not probe_exec:
                            watcher_ok = True
                        else:
                            cmd = _process_command(probe_pid)
                            watcher_ok = (probe_exec in cmd) or (Path(probe_exec).name in cmd)

                    worker_ok = False
                    if worker_pid is not None and worker_pgid is not None and worker_pgid > 0 and worker_pgid != os.getpgid(0):
                        w_ppid = process_ppid(worker_pid)
                        w_pgid = _process_pgid(worker_pid)
                        w_lstart = process_lstart(worker_pid)
                        if worker_start:
                            if w_lstart == worker_start and w_pgid == worker_pgid and (
                                w_ppid == probe_pid or w_ppid == 1
                            ):
                                worker_ok = True
                        elif watcher_ok and w_ppid == probe_pid and w_pgid == worker_pgid:
                            if not probe_exec:
                                worker_ok = True
                            else:
                                w_cmd = _process_command(worker_pid)
                                worker_ok = (probe_exec in w_cmd) or (Path(probe_exec).name in w_cmd)

                    cleaned_any = False
                    if worker_ok and worker_pgid is not None:
                        _quiesce_pgid(worker_pgid)
                        cleaned_any = True
                    if watcher_ok:
                        _quiesce_pgid(probe_pgid)
                        cleaned_any = True
                    if cleaned_any:
                        break
                except (OSError, KeyError, TypeError, ValueError):
                    pass

        if monitor is not None:
            if monitor.poll() is None:
                # Signal monitor-memory.py with SIGTERM first; its signal handler cleanly terminates,
                # waits, and reaps the child probe even when process-identity.json was never written (B5-31).
                monitor.terminate()
                import math as _math
                _raw_grace = globals().get('monitor_term_grace')
                if _raw_grace is None:
                    try:
                        _raw_grace = float(os.environ.get('FLUX_PROFILE_MONITOR_TERM_GRACE_SEC', '15.0'))
                    except ValueError:
                        _raw_grace = 15.0
                wait_grace = _raw_grace if (_math.isfinite(_raw_grace) and 0.0 < _raw_grace <= 300.0) else 15.0
                try:
                    monitor.wait(timeout=wait_grace)
                except subprocess.TimeoutExpired:
                    _cleanup_verified_probe_group(monitor.pid, monitor_exited=False)
                    monitor.kill()
                    try:
                        monitor.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        pass
                else:
                    # Monitor exited after TERM; still verify no orphaned probe remains if it died abnormally!
                    if monitor.returncode != 0:
                        _cleanup_verified_probe_group(monitor.pid, monitor_exited=True)
            else:
                # B20-18: Monitor already exited abruptly (e.g. SIGKILL/crash) before teardown —
                # clean up its verified reparented probe process group instead of skipping fallback!
                _cleanup_verified_probe_group(monitor.pid, monitor_exited=True)
if terminated_signum is not None:
    raise SystemExit(128 + terminated_signum)
