"""Sample physical footprint after the fixed workload clears its document.

Usage: python3 profile-footprint.py PROBE_EXECUTABLE OUTPUT_DIRECTORY BUNDLE [WORKLOAD]
The output directory must be new. Only the monitor's WKWebView-reported WebContent
process is inspected, with its start time checked before each diagnostic. Raw diagnostics omit allocation content and stack traces.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from diagnostic_summary import leak_summary
from process_identity import normalize_lstart, process_lstart, process_ppid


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
with (out / 'monitor.log').open('w') as log:
    workload = sys.argv[4] if len(sys.argv) > 4 else str(here / 'memory-footprint.js')
    try:
        settle_seconds = float(os.environ.get('FLUX_FOOTPRINT_SETTLE_SECONDS', '10'))
        if settle_seconds < 0:
            settle_seconds = 10.0
    except ValueError:
        settle_seconds = 10.0
    monitor = subprocess.Popen([sys.executable, str(here / 'monitor-memory.py'), sys.argv[1], str(out), sys.argv[3], workload], stdout=log, stderr=log)
    try:
        deadline = time.monotonic() + 120
        cleared_payload = None
        cleared_phase_seq = None
        trace_path = out / 'stderr.log'
        while time.monotonic() < deadline:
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

        time.sleep(settle_seconds)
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
    finally:
        if monitor.poll() is None:
            # Signal monitor-memory.py with SIGTERM first; its signal handler cleanly terminates,
            # waits, and reaps the child probe even when process-identity.json was never written (B5-31).
            monitor.terminate()
            try:
                monitor.wait(timeout=15)
            except subprocess.TimeoutExpired:
                identity_file = out / 'process-identity.json'
                if identity_file.exists():
                    import os
                    import signal
                    try:
                        saved = json.loads(identity_file.read_text())
                        probe_pid = int(saved['probePid'])
                        probe_start = normalize_lstart(saved.get('probeStartedAt'))
                        # Only signal probePid if its lstart and parent PID still match this monitor (B7-26).
                        if probe_start and process_lstart(probe_pid) == probe_start and process_ppid(probe_pid) == monitor.pid:
                            os.kill(probe_pid, signal.SIGKILL)
                    except (OSError, KeyError, TypeError, ValueError):
                        pass
                monitor.kill()
                monitor.wait(timeout=5)
