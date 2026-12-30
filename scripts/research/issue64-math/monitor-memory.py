from __future__ import annotations

import errno
import fcntl
import json
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from process_identity import extract_memphase_lines, normalize_lstart, process_lstart, read_trace_text_raw, split_physical_lines, web_content_pid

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
in_launch_critical_section = False
deferred_signal = None


def _handle_signal(signum, _frame):
    global terminated_by_signal, deferred_signal
    terminated_by_signal = signum
    if in_launch_critical_section:
        # Defer raising SystemExit until subprocess.Popen assigns `p` so cleanup always owns and reaps `p` (B8-16).
        deferred_signal = signum
        return
    # Raise SystemExit so Python enters the `finally:` block and cleanly terminates + reaps the child probe (B5-31).
    raise SystemExit(128 + signum)


signal.signal(signal.SIGTERM, _handle_signal)
signal.signal(signal.SIGINT, _handle_signal)
signal.signal(signal.SIGHUP, _handle_signal)


def processes(timeout: float = 5.0):
    # Fetch pid, rss, stat, lstart (5 whitespace tokens: Day Mon DD HH:MM:SS YYYY), and comm
    # in ONE atomic LC_ALL=C ps snapshot on every sample with a hard timeout respecting the exact
    # positive remaining budget without inflating short intervals (P2-13, B7-27, B9-29, B11-39).
    effective_timeout = float(timeout)
    if not math.isfinite(effective_timeout) or effective_timeout <= 0:
        raise TimeoutError('Memory monitor exceeded overall deadline before ps lookup')
    rows = subprocess.check_output(
        ['ps', '-eo', 'pid=,rss=,stat=,lstart=,comm='],
        text=True,
        timeout=effective_timeout,
        env=dict(os.environ, LC_ALL='C'),
    ).splitlines()
    table = {}
    for row in rows:
        parts = row.split(None, 8)
        if len(parts) != 9:
            continue
        try:
            pid = int(parts[0])
            rss = int(parts[1])
        except ValueError:
            continue
        started_at = normalize_lstart(' '.join(parts[3:8]))
        if not started_at:
            continue
        table[pid] = {
            'rssKiB': rss,
            'state': parts[2],
            'startedAt': started_at,
            'executable': parts[8],
        }
    return table


def write_json_atomic(path: Path, payload: dict) -> None:
    # R44 F-24 & R56 F-03: Create scratch file exclusively (O_CREAT | O_EXCL via mkstemp), fsync
    # both file bytes and parent directory after atomic replace so ownership/evidence records survive crashes.
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as fh:
            fh.write(json.dumps(payload, indent=2) + '\n')
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, path)
        dfd = os.open(str(path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


MONITOR_OWNED_EVIDENCE_NAMES = (
    'process-identity.json',
    'samples.json',
    'stdout.json',
    'stderr.log',
    'probe-launch.json',
    'process-identity.json.tmp',
    'samples.json.tmp',
    'probe-launch.json.tmp',
)

try:
    # Refuse pre-existing monitor evidence OR leftover monitor scratch files (including symlinks)
    # so prior launch records (`probe-launch.json`) or partial `.tmp` evidence can never be erased
    # or mixed across runs (P3-21, R44 F-24). Empty dirs and profile-footprint's `monitor.log` /
    # `.monitor.lock` remain allowed.
    for existing_name in MONITOR_OWNED_EVIDENCE_NAMES:
        if os.path.lexists(out / existing_name):
            raise SystemExit(f'Refusing to mix evidence in output directory containing existing {existing_name}: {out}')
    for entry in sorted(os.listdir(out)):
        if entry in ('.monitor.lock', 'monitor.log'):
            continue
        if entry.endswith('.tmp'):
            raise SystemExit(f'Refusing to mix evidence in output directory containing existing scratch file {entry}: {out}')

    samples = []
    reported_pid = None
    verified_pid = None
    verified_started_at = None
    previously_verified_pid = None
    previously_verified_started_at = None
    identity_verified = False
    identity_failure_reason = None
    pid_reused = False
    exit_code = None
    process_error = None

    with (out / 'stdout.json').open('w') as stdout, (out / 'stderr.log').open('w') as stderr:
        env = dict(os.environ, FLUX_MATH_PROBE_REPORT_PROCESS='1')
        env.pop('FLUX_MATH_PROBE_WINDOW', None)
        # Establish cleanup ownership BEFORE spawning `p` or calling process_lstart(p.pid) so
        # SIGTERM/SIGINT at any point during launch or lookup terminates and reaps the probe (B8-16).
        p = None
        probe_started_at = None
        post_exit_identified = False
        try:
            max_probe_seconds = int(os.environ.get('FLUX_MONITOR_MAX_SECONDS', '175'))
            if max_probe_seconds < 1:
                max_probe_seconds = 175
        except ValueError:
            max_probe_seconds = 175
        try:
            grace_seconds = float(os.environ.get('FLUX_MONITOR_GRACE_SECONDS', '20'))
            # B10-34: Reject NaN/Inf/negative grace values so the measurement deadline is always finite.
            if not math.isfinite(grace_seconds) or grace_seconds < 0 or grace_seconds > 3600:
                grace_seconds = 20.0
        except ValueError:
            grace_seconds = 20.0
        # Keep ONE single monotonic deadline from launch without restarting after the first lookup (B10-34).
        start = time.monotonic()
        monitor_deadline = start + max_probe_seconds + grace_seconds
        probe_pgid = None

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

        def _quiesce_probe_group(proc, pgid: int, *, worker_pgid: int | None = None, allow_grace: bool) -> bool:
            """Reap leader AND confirm entire owned watcher + worker process groups are quiescent (B16-15, B23-46)."""
            def _both_quiet() -> bool:
                if proc.poll() is None or _group_alive(pgid):
                    return False
                if worker_pgid is not None and worker_pgid > 0 and _group_alive(worker_pgid):
                    return False
                return True

            if allow_grace and not _both_quiet():
                gd = time.monotonic() + 0.25
                while time.monotonic() < gd and not _both_quiet():
                    time.sleep(0.02)
            if _both_quiet():
                return True
            try:
                os.killpg(pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            if worker_pgid is not None and worker_pgid > 0 and worker_pgid != pgid:
                try:
                    os.killpg(worker_pgid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
            td = time.monotonic() + 5.0
            while time.monotonic() < td:
                if _both_quiet():
                    return True
                time.sleep(0.05)
            if not _both_quiet():
                if worker_pgid is not None and worker_pgid > 0 and worker_pgid != pgid:
                    try:
                        os.killpg(worker_pgid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                kd = time.monotonic() + 5.0
                while time.monotonic() < kd:
                    if _both_quiet():
                        return True
                    time.sleep(0.05)
            if proc.poll() is None:
                try:
                    proc.wait(timeout=0.5)
                except subprocess.TimeoutExpired:
                    pass
            return _both_quiet()

        monitor_life_w: int | None = None
        worker_pid: int | None = None
        worker_pgid: int | None = None
        worker_started_at: str = ''
        try:
            lifetime_fd_raw = os.environ.get('FLUX_DRIVER_LIFETIME_FD', '').strip()
            lifetime_fd = int(lifetime_fd_raw) if lifetime_fd_raw.isdigit() else None
            probe_exec = str(Path(sys.argv[1]).resolve())
            # B22-65 & B23-46: Establish a direct OS lifetime pipe from monitor-memory.py (and driver if set)
            # into an out-of-group watcher trampoline. The watcher spawns the actual probe in its OWN
            # separate process group (`start_new_session=True` -> `child_pgid = child.pid`) and installs
            # a safe SIGTERM handler, so signaling `-child_pgid` NEVER terminates the watcher before
            # escalating TERM -> KILL against surviving children and grandchildren and verifying emptiness!
            monitor_life_r, monitor_life_w = os.pipe()
            meta_r, meta_w = os.pipe()
            os.set_inheritable(monitor_life_r, True)
            os.set_inheritable(meta_w, True)
            watch_fds = [monitor_life_r]
            if lifetime_fd is not None:
                try:
                    os.set_inheritable(lifetime_fd, True)
                    watch_fds.append(lifetime_fd)
                except OSError:
                    pass
            pass_fds = tuple(watch_fds + [meta_w])
            trampoline_code = (
                "import os, select, signal, subprocess, sys, threading, time\n"
                "fds = [int(x) for x in sys.argv[1].split(',') if x]\n"
                "meta_w = int(sys.argv[2])\n"
                "cmd = sys.argv[3:]\n"
                "done = threading.Event()\n"
                "stop_req = threading.Event()\n"
                "kill_lock = threading.Lock()\n"
                "wake_r, wake_w = os.pipe()\n"
                "# B25-40: Install watcher HUP/INT/TERM latch BEFORE spawning the worker in its own\n"
                "# session so an early signal can NEVER kill the watcher before it kills its worker!\n"
                "def _on_term(_signum, _frame):\n"
                "    stop_req.set()\n"
                "    try: os.write(wake_w, b'1')\n"
                "    except OSError: pass\n"
                "try: signal.signal(signal.SIGTERM, _on_term)\n"
                "except (ValueError, OSError): pass\n"
                "try: signal.signal(signal.SIGINT, _on_term)\n"
                "except (ValueError, OSError): pass\n"
                "try: signal.signal(signal.SIGHUP, _on_term)\n"
                "except (ValueError, OSError): pass\n"
                "# Check lifetime pipes and stop flag before spawning worker.\n"
                "if stop_req.is_set():\n"
                "    try: os.close(meta_w)\n"
                "    except OSError: pass\n"
                "    sys.exit(143)\n"
                "try:\n"
                "    _r0, _, _ = select.select(fds, [], [], 0)\n"
                "    for _fd0 in _r0:\n"
                "        if os.read(_fd0, 1) == b'':\n"
                "            try: os.close(meta_w)\n"
                "            except OSError: pass\n"
                "            sys.exit(143)\n"
                "except OSError:\n"
                "    try: os.close(meta_w)\n"
                "    except OSError: pass\n"
                "    sys.exit(143)\n"
                "child = subprocess.Popen(cmd, start_new_session=True)\n"
                "child_pgid = child.pid\n"
                "def _grp_alive():\n"
                "    try:\n"
                "        os.killpg(child_pgid, 0)\n"
                "        return True\n"
                "    except ProcessLookupError:\n"
                "        return False\n"
                "    except PermissionError:\n"
                "        return True\n"
                "    except OSError:\n"
                "        return False\n"
                "def _kill_worker_group():\n"
                "    with kill_lock:\n"
                "        if child.poll() is not None and not _grp_alive():\n"
                "            return True\n"
                "        try: os.killpg(child_pgid, signal.SIGTERM)\n"
                "        except OSError: pass\n"
                "        dl = time.monotonic() + 0.5\n"
                "        while time.monotonic() < dl and (child.poll() is None or _grp_alive()):\n"
                "            time.sleep(0.02)\n"
                "        if child.poll() is None or _grp_alive():\n"
                "            try: os.killpg(child_pgid, signal.SIGKILL)\n"
                "            except OSError: pass\n"
                "            kdl = time.monotonic() + 2.0\n"
                "            while time.monotonic() < kdl and (child.poll() is None or _grp_alive()):\n"
                "                time.sleep(0.02)\n"
                "        if child.poll() is None:\n"
                "            try: child.wait(timeout=0.5)\n"
                "            except Exception: pass\n"
                "        return child.poll() is not None and not _grp_alive()\n"
                "_b_ready = os.environ.get('FLUX_TEST_WATCHER_BARRIER_READY_FILE', '').strip()\n"
                "_b_rel = os.environ.get('FLUX_TEST_WATCHER_BARRIER_RELEASE_FILE', '').strip()\n"
                "if _b_ready:\n"
                "    try:\n"
                "        with open(_b_ready, 'w', encoding='utf-8') as _bf: _bf.write(f'{child.pid}\\n')\n"
                "    except OSError: pass\n"
                "if _b_rel:\n"
                "    _bdl = time.monotonic() + 5.0\n"
                "    while time.monotonic() < _bdl and not os.path.exists(_b_rel) and not stop_req.is_set():\n"
                "        time.sleep(0.02)\n"
                "if stop_req.is_set():\n"
                "    try: os.close(meta_w)\n"
                "    except OSError: pass\n"
                "    ok = _kill_worker_group()\n"
                "    sys.exit(143 if ok else 125)\n"
                "try:\n"
                "    os.write(meta_w, f'{child.pid}\\n'.encode('ascii'))\n"
                "except OSError:\n"
                "    pass\n"
                "try:\n"
                "    os.close(meta_w)\n"
                "except OSError:\n"
                "    pass\n"
                "def _watch():\n"
                "    sel_fds = fds + [wake_r]\n"
                "    while not done.is_set():\n"
                "        if stop_req.is_set():\n"
                "            _kill_worker_group(); return\n"
                "        try:\n"
                "            r, _, _ = select.select(sel_fds, [], [], 0.1)\n"
                "        except OSError:\n"
                "            stop_req.set(); _kill_worker_group(); return\n"
                "        if wake_r in r:\n"
                "            try: os.read(wake_r, 64)\n"
                "            except OSError: pass\n"
                "            if stop_req.is_set():\n"
                "                _kill_worker_group(); return\n"
                "            if done.is_set():\n"
                "                return\n"
                "        for fd in r:\n"
                "            if fd == wake_r: continue\n"
                "            try:\n"
                "                if os.read(fd, 1) == b'':\n"
                "                    stop_req.set(); _kill_worker_group(); return\n"
                "            except OSError:\n"
                "                stop_req.set(); _kill_worker_group(); return\n"
                "wt = threading.Thread(target=_watch, daemon=True)\n"
                "wt.start()\n"
                "rc = child.wait()\n"
                "forced_descendant = False\n"
                "if not stop_req.is_set() and _grp_alive():\n"
                "    gd = time.monotonic() + 0.25\n"
                "    while time.monotonic() < gd and _grp_alive(): time.sleep(0.02)\n"
                "    if _grp_alive():\n"
                "        forced_descendant = True\n"
                "        _kill_worker_group()\n"
                "elif stop_req.is_set():\n"
                "    _kill_worker_group()\n"
                "done.set()\n"
                "try: os.write(wake_w, b'1')\n"
                "except OSError: pass\n"
                "wt.join(timeout=1.0)\n"
                "for _wfd in (wake_r, wake_w):\n"
                "    try: os.close(_wfd)\n"
                "    except OSError: pass\n"
                "if _grp_alive():\n"
                "    _kill_worker_group()\n"
                "if _grp_alive() or forced_descendant:\n"
                "    sys.exit(125)\n"
                "sys.exit(128 - rc if rc < 0 else rc)\n"
            )
            probe_cmd = [
                sys.executable, '-c', trampoline_code,
                ','.join(str(fd) for fd in watch_fds),
                str(meta_w),
                sys.argv[1], 'flux-renderer://bundle/index.html', str(bundle), str(workload),
                str(root / 'Tests/fixtures/issues/64/markdown-preview-test.md'), str(max_probe_seconds),
            ]
            # B25-40: Keep signal deferral active across BOTH subprocess.Popen AND the bounded
            # worker-PID handshake so cleanup always knows worker_pgid (or lets the TERM-armed
            # watcher cleanly quiesce its worker before exiting)!
            handshake_ok = False
            in_launch_critical_section = True
            try:
                p = subprocess.Popen(
                    probe_cmd,
                    stdout=stdout, stderr=stderr, env=env,
                    start_new_session=True,
                    pass_fds=pass_fds,
                )
                probe_pgid = p.pid
                write_json_atomic(out / 'probe-launch.json', {
                    'runId': run_id,
                    'monitorPid': os.getpid(),
                    'probePid': p.pid,
                    'probePgid': probe_pgid,
                    'workerPid': None,
                    'workerPgid': None,
                    'probeExecutable': probe_exec,
                    'probeStartedAt': '',
                    'workerStartedAt': '',
                })
                for _fd in (monitor_life_r, meta_w):
                    try:
                        os.close(_fd)
                    except OSError:
                        pass
                try:
                    import select as _meta_sel
                    meta_buf = b''
                    meta_dl = min(monitor_deadline, time.monotonic() + 2.0)
                    while time.monotonic() < meta_dl and b'\n' not in meta_buf:
                        if deferred_signal is not None:
                            break
                        rem = max(0.01, meta_dl - time.monotonic())
                        try:
                            r_m, _, _ = _meta_sel.select([meta_r], [], [], min(0.05, rem))
                        except InterruptedError:
                            if deferred_signal is not None:
                                break
                            continue
                        if not r_m:
                            if p.poll() is not None:
                                break
                            continue
                        chunk = os.read(meta_r, 64)
                        if not chunk:
                            break
                        meta_buf += chunk
                    meta_txt = meta_buf.decode('ascii', errors='replace').strip().splitlines()
                    if meta_txt and meta_txt[0].strip().isdigit():
                        worker_pid = int(meta_txt[0].strip())
                        worker_pgid = worker_pid
                        handshake_ok = True
                        write_json_atomic(out / 'probe-launch.json', {
                            'runId': run_id,
                            'monitorPid': os.getpid(),
                            'probePid': p.pid,
                            'probePgid': probe_pgid,
                            'workerPid': worker_pid,
                            'workerPgid': worker_pgid,
                            'probeExecutable': probe_exec,
                            'probeStartedAt': '',
                            'workerStartedAt': '',
                        })
                except OSError:
                    pass
                finally:
                    try:
                        os.close(meta_r)
                    except OSError:
                        pass
            finally:
                in_launch_critical_section = False
                for _fd in (monitor_life_r, meta_w):
                    try:
                        os.close(_fd)
                    except OSError:
                        pass
            if deferred_signal is not None:
                raise SystemExit(128 + deferred_signal)
            if not handshake_ok and p.poll() is None:
                raise RuntimeError(
                    'Worker PID ownership handshake did not complete within deadline; terminating watcher and reporting unresolved ownership'
                )
            remaining = monitor_deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')
            probe_started_at = process_lstart(p.pid, timeout=min(5.0, remaining))
            if worker_pid is not None and p.poll() is None:
                rem_w = monitor_deadline - time.monotonic()
                if rem_w > 0:
                    worker_started_at = process_lstart(worker_pid, timeout=min(5.0, rem_w))
            write_json_atomic(out / 'probe-launch.json', {
                'runId': run_id,
                'monitorPid': os.getpid(),
                'probePid': p.pid,
                'probePgid': probe_pgid,
                'workerPid': worker_pid,
                'workerPgid': worker_pgid,
                'probeExecutable': probe_exec,
                'probeStartedAt': probe_started_at,
                'workerStartedAt': worker_started_at,
            })
            if monitor_deadline - time.monotonic() <= 0:
                raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')

            def inspect_reported(reported: int, procs: dict, *, post_exit: bool = False) -> None:
                global reported_pid, verified_pid, verified_started_at, previously_verified_pid, previously_verified_started_at, identity_verified, identity_failure_reason, pid_reused, post_exit_identified
                if reported_pid is not None and reported != reported_pid:
                    identity_verified = False
                    identity_failure_reason = f'WebContent process changed from {reported_pid} to {reported}'
                    raise RuntimeError('WebContent process changed')
                reported_pid = reported
                proc_info = procs.get(reported)
                if proc_info is None:
                    if not identity_verified:
                        identity_failure_reason = 'reported PID not observed alive in process table'
                    return
                if not proc_info['state'].startswith('Z') and 'com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent' not in proc_info['executable']:
                    if identity_verified:
                        pid_reused = True
                    identity_verified = False
                    identity_failure_reason = f"Reported PID {reported} is not a WebContent executable ({proc_info['executable']})"
                    raise RuntimeError('Reported PID is not a WebContent executable')
                if identity_verified:
                    if not proc_info['state'].startswith('Z') and proc_info['startedAt'] != verified_started_at:
                        pid_reused = True
                        identity_verified = False
                        identity_failure_reason = (
                            f"WebContent PID {reported} reused (startedAt changed from "
                            f"{verified_started_at!r} to {proc_info['startedAt']!r})"
                        )
                        raise RuntimeError(identity_failure_reason)
                elif not proc_info['state'].startswith('Z'):
                    started_at = proc_info.get('startedAt')
                    if started_at:
                        verified_pid = reported
                        verified_started_at = started_at
                        previously_verified_pid = reported
                        previously_verified_started_at = started_at
                        identity_verified = True
                        identity_failure_reason = None
                        if post_exit:
                            post_exit_identified = True
                        if not (out / 'process-identity.json').exists():
                            write_json_atomic(out / 'process-identity.json', {
                                'runId': run_id,
                                'monitorPid': os.getpid(),
                                'probePid': p.pid,
                                'probePgid': probe_pgid,
                                'probeStartedAt': probe_started_at,
                                'webContentPid': verified_pid,
                                'identityVerified': True,
                                'postExitIdentified': post_exit,
                                'source': 'owned WKWebView SPI',
                                'startedAt': started_at,
                                'selectedFromNewProcesses': False,
                            })
                    else:
                        identity_failure_reason = 'missing lstart in ps snapshot'

            while p.poll() is None:
                if lifetime_fd is not None:
                    import select as _select
                    try:
                        readable, _, _ = _select.select([lifetime_fd], [], [], 0)
                        if readable:
                            if os.read(lifetime_fd, 1) == b'':
                                raise RuntimeError('Driver lifetime pipe closed; terminating probe group')
                    except OSError:
                        raise RuntimeError('Driver lifetime pipe unavailable; terminating probe group')
                remaining = monitor_deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')
                trace_before = read_trace_text_raw(out / 'stderr.log')
                reported_before = web_content_pid(trace_before, allow_partial_trailing=True)
                phases_before = extract_memphase_lines(trace_before, allow_partial_trailing=True)
                phase_before = phases_before[-1] if phases_before else 'startup'
                sample_t_before = time.monotonic() - start
                procs = processes(timeout=min(5.0, remaining))
                sample_t_after = time.monotonic() - start
                trace_after = read_trace_text_raw(out / 'stderr.log')
                reported_after = web_content_pid(trace_after, allow_partial_trailing=True)
                phases_after = extract_memphase_lines(trace_after, allow_partial_trailing=True)
                phase_after = phases_after[-1] if phases_after else 'startup'
                if p.poll() is not None:
                    break
                # B28-56: Require matching positive native PID on BOTH sides of the snapshot bracket
                # before counting a snapshot as a confirmed live sample! When `reported_before` is
                # None and `reported_after` first supplies the PID, establish identity for following
                # brackets while marking THIS unbracketed snapshot ambiguous (excluded from liveSampleCount).
                pid_bracket_confirmed = (
                    reported_before is not None
                    and reported_after is not None
                    and reported_before == reported_after
                )
                reported = reported_after if reported_after is not None else reported_before
                if reported is not None:
                    inspect_reported(reported, procs, post_exit=False)
                if identity_verified and verified_pid is not None:
                    proc_info = procs.get(verified_pid)
                    alive = (
                        proc_info is not None
                        and not proc_info['state'].startswith('Z')
                        and proc_info['startedAt'] == verified_started_at
                        and 'com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent' in proc_info['executable']
                    )
                    # B24-38 & B28-56: Bracket EVERY RSS snapshot with phase & PID markers on BOTH sides
                    # of `processes()` so phase transitions or unbracketed first-PID discovery are
                    # explicitly flagged as ambiguous rather than credited as confirmed live samples!
                    phase_ambiguous = (not pid_bracket_confirmed) or (phase_before != phase_after) or (
                        reported_before is not None and reported_after is not None and reported_before != reported_after
                    )
                    samples.append({
                        'seconds': round(sample_t_after, 2),
                        'secondsBefore': round(sample_t_before, 2),
                        'rssKiB': proc_info['rssKiB'] if alive else 0,
                        'processExists': alive,
                        'identityBracketConfirmed': pid_bracket_confirmed,
                        'phase': 'ambiguous-transition' if phase_ambiguous else phase_after,
                        'phaseBefore': phase_before,
                        'phaseAfter': phase_after,
                        'phaseTransitionAmbiguous': phase_ambiguous,
                    })
                remaining_after = monitor_deadline - time.monotonic()
                if remaining_after <= 0:
                    raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')
                time.sleep(min(1.0, remaining_after))

            # Read final trace after process exit so fast-failing workloads still record identity/exit code (P3-22, B5-29).
            wait_remaining = monitor_deadline - time.monotonic()
            if wait_remaining <= 0:
                raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')
            exit_code = p.wait(timeout=min(5.0, wait_remaining))
            # B16-15 & B23-46: Verify BOTH watcher and worker process groups are quiescent after normal leader exit!
            if (probe_pgid is not None and _group_alive(probe_pgid)) or (worker_pgid is not None and _group_alive(worker_pgid)):
                gd = time.monotonic() + 0.25
                while time.monotonic() < gd and (
                    (probe_pgid is not None and _group_alive(probe_pgid))
                    or (worker_pgid is not None and _group_alive(worker_pgid))
                ):
                    time.sleep(0.02)
                if (probe_pgid is not None and _group_alive(probe_pgid)) or (worker_pgid is not None and _group_alive(worker_pgid)):
                    quiesced = _quiesce_probe_group(p, probe_pgid, worker_pgid=worker_pgid, allow_grace=False)
                    raise RuntimeError(
                        f'Probe leader exited (rc={exit_code}) while descendant process group pgid={probe_pgid}/{worker_pgid} remained running (groupQuiesced={quiesced})'
                    )
            final_trace = read_trace_text_raw(out / 'stderr.log')
            final_reported = web_content_pid(final_trace)
            if final_reported is not None:
                final_remaining = monitor_deadline - time.monotonic()
                if final_remaining <= 0:
                    raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')
                final_procs = processes(timeout=min(5.0, final_remaining))
                # Recheck monotonic deadline after the last lookup so an overrun never passes as ok (B11-39).
                if monitor_deadline - time.monotonic() <= 0:
                    raise TimeoutError(f'Memory monitor exceeded overall deadline ({max_probe_seconds + grace_seconds:.1f}s)')
                inspect_reported(final_reported, final_procs, post_exit=True)
                if not identity_verified and not (out / 'process-identity.json').exists():
                    write_json_atomic(out / 'process-identity.json', {
                        'runId': run_id,
                        'monitorPid': os.getpid(),
                        'probePid': p.pid,
                        'probePgid': probe_pgid,
                        'probeExecutable': probe_exec,
                        'probeStartedAt': probe_started_at,
                        'webContentPid': final_reported,
                        'identityVerified': False,
                        'postExitIdentified': False,
                        'identityFailureReason': identity_failure_reason or 'process exited before live verification',
                        'source': 'owned WKWebView SPI',
                        'startedAt': None,
                        'selectedFromNewProcesses': False,
                    })
        except BaseException as exc:
            process_error = exc
            # Revoke current verification on ANY identity/monitor exception so saved JSON never claims
            # identityVerified=true after rejecting a conflict (B7-30).
            if not isinstance(exc, SystemExit):
                identity_verified = False
                if not identity_failure_reason:
                    identity_failure_reason = str(exc)
            raise
        finally:
            # B13-34 & B18-12: Ignore any second HUP/INT/TERM during cleanup so probe escalation,
            # reaping, samples.json persistence, and outer lock release always complete atomically,
            # while retaining the first recorded `terminated_by_signal` reason!
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            signal.signal(signal.SIGHUP, signal.SIG_IGN)
            if monitor_life_w is not None:
                try:
                    os.close(monitor_life_w)
                except OSError:
                    pass
                monitor_life_w = None
            if p is not None:
                if probe_pgid is not None:
                    _quiesce_probe_group(p, probe_pgid, worker_pgid=worker_pgid, allow_grace=False)
                elif p.poll() is None:
                    p.terminate()
                    try:
                        p.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        p.kill()
                        p.wait(timeout=5)
                if exit_code is None:
                    exit_code = p.returncode

            def is_confirmed_live_sample(sample: dict) -> bool:
                return (
                    sample.get('processExists') is True
                    and sample.get('identityBracketConfirmed') is True
                    and sample.get('phaseTransitionAmbiguous') is False
                )

            live_samples = [s for s in samples if is_confirmed_live_sample(s)]
            ambiguous_live_samples = [
                s for s in samples
                if s.get('processExists') is True and s.get('phaseTransitionAmbiguous') is True
            ]
            final_verified = identity_verified and not pid_reused and (process_error is None or isinstance(process_error, SystemExit))
            # Compute final measurement verdict ONCE before writing JSON using the single
            # phase-stable, identity-bracketed live-sample predicate (B8-14, R62 B-F22).
            zero_live_sample_error = (
                (
                    f'No phase-stable live WebContent memory sample was captured during workload execution '
                    f'({len(ambiguous_live_samples)} ambiguous transition sample(s) recorded)'
                    if ambiguous_live_samples
                    else 'No live WebContent memory sample was captured during workload execution'
                )
                if (process_error is None and final_verified and len(live_samples) == 0)
                else None
            )
            monitor_ok = (
                process_error is None
                and final_verified
                and len(live_samples) > 0
                and exit_code == 0
            )
            effective_monitor_error = (
                str(process_error)
                if (process_error is not None and not isinstance(process_error, SystemExit))
                else zero_live_sample_error
            )
            if (not final_verified or zero_live_sample_error) and (out / 'process-identity.json').exists():
                try:
                    existing_id = json.loads((out / 'process-identity.json').read_text(encoding='utf-8'))
                    existing_id['identityVerified'] = final_verified
                    existing_id['postExitIdentified'] = post_exit_identified
                    existing_id['liveSampleCount'] = len(live_samples)
                    existing_id['ambiguousSampleCount'] = len(ambiguous_live_samples)
                    existing_id['monitorStatus'] = 'ok' if monitor_ok else 'error'
                    if not final_verified:
                        existing_id['identityFailureReason'] = identity_failure_reason or effective_monitor_error
                    elif zero_live_sample_error:
                        existing_id['monitorError'] = zero_live_sample_error
                    write_json_atomic(out / 'process-identity.json', existing_id)
                except (OSError, ValueError):
                    pass

            # Always persist samples.json before exiting so fast-failing/interrupted runs leave
            # complete structured evidence without hiding workload exit codes or monitor errors (B5-29, B5-30, P2-13, B7-30, B8-14).
            write_json_atomic(out / 'samples.json', {
                'runId': run_id,
                'exit': exit_code,
                'probeExit': exit_code,
                'monitorStatus': 'ok' if monitor_ok else 'error',
                'monitorError': effective_monitor_error,
                'webpid': verified_pid if final_verified else reported_pid,
                'reportedPid': reported_pid,
                'previouslyVerifiedPid': previously_verified_pid,
                'previouslyVerifiedStartedAt': previously_verified_started_at,
                'startedAt': verified_started_at if final_verified else None,
                'identityVerified': final_verified,
                'identityEstablished': final_verified,
                'postExitIdentified': post_exit_identified,
                'identityFailureReason': identity_failure_reason,
                'pidReused': pid_reused,
                'liveSampleCount': len(live_samples),
                'ambiguousSampleCount': len(ambiguous_live_samples),
                'terminatedBySignal': terminated_by_signal,
                'bundle': str(bundle),
                'workload': str(workload),
                'samples': samples,
            })

    print('exit', exit_code, 'webpid', verified_pid if identity_verified else (reported_pid if reported_pid is not None else 'unknown'))
    if exit_code is not None and exit_code != 0:
        raise SystemExit(exit_code if exit_code > 0 else 1)
    if pid_reused or not identity_verified:
        raise SystemExit(f'Owned WebContent identity was not verified ({identity_failure_reason or "no live WebContent process observed"})')
    if not any(is_confirmed_live_sample(s) for s in samples):
        raise SystemExit(zero_live_sample_error or 'No phase-stable live WebContent memory sample was captured during workload execution')
finally:
    try:
        fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
    finally:
        lock_handle.close()
