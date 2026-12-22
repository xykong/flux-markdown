"""Sample physical footprint after the fixed workload clears its document.

Usage: python3 profile-footprint.py PROBE_EXECUTABLE OUTPUT_DIRECTORY BUNDLE [WORKLOAD]
The output directory must be new. Only the monitor's WKWebView-reported WebContent
process is inspected, with its start time checked before each diagnostic. Raw diagnostics omit allocation content and stack traces.
"""
import json
from pathlib import Path
import subprocess
import sys
import time
from diagnostic_summary import leak_summary
from process_identity import normalize_lstart, process_lstart, process_ppid

here = Path(__file__).resolve().parent
out = Path(sys.argv[2]).resolve()
out.mkdir(parents=True, exist_ok=False)
with (out / 'monitor.log').open('w') as log:
    workload = sys.argv[4] if len(sys.argv) > 4 else str(here / 'memory-footprint.js')
    monitor = subprocess.Popen([sys.executable, str(here / 'monitor-memory.py'), sys.argv[1], str(out), sys.argv[3], workload], stdout=log, stderr=log)
    try:
        deadline = time.monotonic() + 120
        cleared_payload = None
        while time.monotonic() < deadline:
            trace = out / 'stderr.log'
            if trace.exists():
                for line in trace.read_text(encoding='utf-8', errors='replace').splitlines():
                    if 'MEMPHASE cleared-0 ' in line:
                        _, raw_json = line.split('MEMPHASE cleared-0 ', 1)
                        try:
                            parsed = json.loads(raw_json.strip())
                        except ValueError:
                            parsed = None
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
                        break
                if cleared_payload is not None:
                    break
            if monitor.poll() is not None:
                raise RuntimeError('Workload ended before the clear phase')
            time.sleep(0.25)
        else:
            raise TimeoutError('Clear phase not observed')
        time.sleep(10)
        identity = json.loads((out / 'process-identity.json').read_text())
        if identity.get('identityVerified') is False:
            raise RuntimeError(f"WebContent identity not verified: {identity.get('identityFailureReason') or 'unknown'}")
        pid = identity['webContentPid']
        expected_start = normalize_lstart(identity.get('startedAt'))
        results = {}
        for tool, args in [('vmmap', ['-summary']), ('leaks', ['--noContent', '--nostacks'])]:
            if monitor.poll() is not None:
                raise RuntimeError('Workload ended before diagnostics completed')
            current_start = process_lstart(pid)
            if not expected_start or not current_start or current_start != expected_start:
                raise RuntimeError('WebContent process identity expired or PID was reused')
            with (out / (tool + '.txt')).open('w') as capture:
                run = subprocess.run(['/usr/bin/' + tool, *args, str(pid)], stdout=capture, stderr=subprocess.STDOUT, timeout=30)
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
