import json
import os
from pathlib import Path
import subprocess
import sys
import time
from process_identity import web_content_pid

root = Path(__file__).resolve().parents[3]
out = Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)
bundle = Path(sys.argv[3]) if len(sys.argv) > 3 else root / 'web-renderer/dist'
workload = Path(sys.argv[4]) if len(sys.argv) > 4 else root / 'scripts/research/issue64-math/memory-cycle.js'

# Refuse pre-existing evidence files so process-identity.json and samples.json from two runs
# can never be mixed (P3-21). An empty directory or profile-footprint's own logs are allowed.
for existing_name in ('process-identity.json', 'samples.json', 'stdout.json', 'stderr.log'):
    if (out / existing_name).exists():
        raise SystemExit(f'Refusing to mix evidence in output directory containing existing {existing_name}: {out}')


def processes():
    rows = subprocess.check_output(['ps', '-eo', 'pid=,rss=,stat=,comm='], text=True).splitlines()
    return {int(parts[0]): {'rssKiB': int(parts[1]), 'state': parts[2], 'executable': parts[3]}
            for row in rows if len(parts := row.split(None, 3)) == 4}


def write_identity_atomic(path: Path, payload: dict) -> None:
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(payload, indent=2) + '\n', encoding='utf-8')
    os.replace(tmp, path)


samples = []
with (out / 'stdout.json').open('w') as stdout, (out / 'stderr.log').open('w') as stderr:
    env = dict(os.environ, FLUX_MATH_PROBE_REPORT_PROCESS='1')
    env.pop('FLUX_MATH_PROBE_WINDOW', None)
    p = subprocess.Popen([sys.argv[1], 'flux-renderer://bundle/index.html', str(bundle), str(workload),
                          str(root / 'Tests/fixtures/issues/64/markdown-preview-test.md'), '175'],
                         stdout=stdout, stderr=stderr, env=env)
    start = time.monotonic(); webpid = None
    try:
        while p.poll() is None:
            trace = (out / 'stderr.log').read_text(encoding='utf-8', errors='replace')
            reported = web_content_pid(trace)
            procs = processes()
            if p.poll() is not None:
                break
            if reported is not None:
                if webpid is not None and reported != webpid:
                    raise RuntimeError('WebContent process changed')
                if reported in procs and not procs[reported]['state'].startswith('Z') and 'com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent' not in procs[reported]['executable']:
                    raise RuntimeError('Reported PID is not a WebContent executable')
                webpid = reported
                if not (out / 'process-identity.json').exists():
                    write_identity_atomic(out / 'process-identity.json', {
                        'probePid': p.pid, 'webContentPid': webpid, 'source': 'owned WKWebView SPI',
                        'startedAt': subprocess.check_output(['ps', '-p', str(webpid), '-o', 'lstart='], text=True).strip(),
                        'selectedFromNewProcesses': False})
            phases = [line for line in trace.splitlines() if 'MEMPHASE' in line]
            if webpid is not None:
                samples.append({'seconds': round(time.monotonic() - start, 2),
                                'rssKiB': procs[webpid]['rssKiB'] if webpid in procs else 0,
                                'processExists': webpid in procs, 'phase': phases[-1] if phases else 'startup'})
            time.sleep(1)

        # Read final trace after process exit so fast-failing workloads still record identity/exit code (P3-22).
        exit_code = p.wait()
        final_trace = (out / 'stderr.log').read_text(encoding='utf-8', errors='replace')
        final_reported = web_content_pid(final_trace)
        if final_reported is not None:
            if webpid is not None and final_reported != webpid:
                raise RuntimeError('WebContent process changed')
            if webpid is None:
                procs = processes()
                if final_reported in procs and not procs[final_reported]['state'].startswith('Z') and 'com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent' not in procs[final_reported]['executable']:
                    raise RuntimeError('Reported PID is not a WebContent executable')
                webpid = final_reported
                if not (out / 'process-identity.json').exists():
                    started_at = ''
                    if final_reported in procs:
                        started_at = subprocess.check_output(['ps', '-p', str(webpid), '-o', 'lstart='], text=True).strip()
                    write_identity_atomic(out / 'process-identity.json', {
                        'probePid': p.pid, 'webContentPid': webpid, 'source': 'owned WKWebView SPI',
                        'startedAt': started_at or None,
                        'selectedFromNewProcesses': False})

        print('exit', exit_code, 'webpid', webpid if webpid is not None else 'unknown')
        (out / 'samples.json').write_text(json.dumps({
            'exit': exit_code,
            'webpid': webpid,
            'identityEstablished': webpid is not None,
            'bundle': str(bundle),
            'workload': str(workload),
            'samples': samples,
        }, indent=2))
        if exit_code != 0:
            raise SystemExit(exit_code if exit_code > 0 else 1)
        if webpid is None:
            raise RuntimeError('Owned WebContent identity was not established')
    finally:
        if p.poll() is None:
            p.terminate()
            p.wait(timeout=10)
