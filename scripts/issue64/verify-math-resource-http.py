"""Verify mathematical image suppression against a functioning local image server."""
from __future__ import annotations

from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time

root = Path(__file__).resolve().parents[2]


class MathResourceObservationServer(ThreadingHTTPServer):
    """B22-53 & B23-45: Track every accepted connection BEFORE handler dispatch, enforce bounded
    per-socket deadlines, record partial/timed-out reads as incomplete observations, and verify
    both server thread exit AND handler drain before certifying zero forbidden requests."""

    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address, *, socket_timeout: float = 2.0):
        import uuid as _uuid
        self.socket_timeout = max(0.05, float(socket_timeout))
        self.requests_lock = threading.Lock()
        self.request_records: list[dict] = []
        self.in_flight = 0
        self.in_flight_idle = threading.Condition(self.requests_lock)
        self.active_sockets: set[socket.socket] = set()
        self.observation_incomplete = False
        self.incomplete_reasons: list[str] = []
        self._barrier_path = f'/__flux_drain_barrier__{_uuid.uuid4().hex}'
        self._barrier_event = threading.Event()
        self._stop_event = threading.Event()
        self._closed = False
        self._thread: threading.Thread | None = None
        super().__init__(server_address, _MathResourceHandler)

    def _accept_loop(self) -> None:
        """B28-51: Stoppable, bounded-poll accept loop so shutdown never blocks in BaseServer.shutdown()."""
        import select as _select
        while not self._stop_event.is_set():
            sock = getattr(self, 'socket', None)
            if sock is None:
                break
            try:
                fd = sock.fileno()
            except Exception:
                break
            if fd < 0:
                break
            try:
                readable, _, _ = _select.select([sock], [], [], 0.05)
            except (OSError, ValueError):
                if self._stop_event.is_set():
                    break
                continue
            if self._stop_event.is_set():
                break
            if readable:
                try:
                    self._handle_request_noblock()
                except OSError:
                    if self._stop_event.is_set():
                        break
                    raise

    def start_background(self) -> None:
        self._stop_event.clear()
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _socket_has_pending_connection(self) -> bool:
        import select as _select
        sock = getattr(self, 'socket', None)
        if sock is None:
            return False
        try:
            fd = sock.fileno()
        except Exception:
            fd = -1
        if fd < 0:
            # Support test doubles exposing a pending queue without a real OS file descriptor.
            pending_q = getattr(sock, 'pending_queue', None)
            if pending_q is not None:
                return len(pending_q) > 0
            return False
        try:
            r, _, _ = _select.select([sock], [], [], 0.0)
            return bool(r)
        except Exception:
            return False

    def _run_shutdown_barrier(self, timeout: float) -> bool:
        """B27-34: Send a bounded end-of-observation sentinel through the live accept loop so any
        connection already queued in the kernel listen backlog is accepted and counted BEFORE
        `shutdown()` / `server_close()` runs."""
        if self._thread is None or not self._thread.is_alive():
            if self._socket_has_pending_connection():
                self.mark_incomplete('Unaccepted connection(s) remained queued on listening socket before shutdown')
                return False
            return True
        host, port = self.server_address[0], self.server_address[1]
        connect_host = '127.0.0.1' if host in ('', '0.0.0.0') else host
        deadline = time.monotonic() + max(0.05, float(timeout))
        self._barrier_event.clear()
        try:
            with socket.create_connection((connect_host, port), timeout=max(0.05, deadline - time.monotonic())) as probe_sock:
                probe_sock.settimeout(max(0.05, deadline - time.monotonic()))
                req = (
                    f'GET {self._barrier_path} HTTP/1.1\r\n'
                    f'Host: {connect_host}:{port}\r\n'
                    f'Connection: close\r\n\r\n'
                ).encode('ascii')
                probe_sock.sendall(req)
                while time.monotonic() < deadline:
                    chunk = probe_sock.recv(1024)
                    if not chunk:
                        break
        except OSError as exc:
            self.mark_incomplete(f'End-of-observation HTTP drain barrier failed: {exc}')
            return False
        rem = max(0.01, deadline - time.monotonic())
        if not self._barrier_event.wait(timeout=rem):
            self.mark_incomplete('End-of-observation HTTP drain barrier timed out before accept loop processed sentinel')
            return False
        return True

    def process_request(self, request, client_address):
        # B23-45: Count the accepted connection BEFORE handing it to the worker thread so a slow
        # or stalled client that has not yet reached handle_one_request is still tracked!
        with self.requests_lock:
            self.in_flight += 1
            self.active_sockets.add(request)
        try:
            super().process_request(request, client_address)
        except BaseException:
            with self.requests_lock:
                self.active_sockets.discard(request)
                self.in_flight -= 1
                if self.in_flight == 0:
                    self.in_flight_idle.notify_all()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            with self.requests_lock:
                self.active_sockets.discard(request)
                self.in_flight -= 1
                if self.in_flight == 0:
                    self.in_flight_idle.notify_all()

    def handle_error(self, request, client_address):
        # B24-30: Any unexpected handler exception at the server boundary MUST mark the
        # HTTP observation incomplete so a failed header/body read can NEVER certify zero requests!
        _, exc, _ = sys.exc_info()
        self.mark_incomplete(f'Unhandled HTTP handler exception: {type(exc).__name__ if exc else "unknown"}: {exc}')

    def mark_incomplete(self, reason: str) -> None:
        with self.requests_lock:
            self.observation_incomplete = True
            self.incomplete_reasons.append(reason)

    def shutdown_and_drain(self, *, drain_timeout: float = 5.0) -> tuple[bool, list[str]]:
        deadline = time.monotonic() + max(0.05, float(drain_timeout))
        reasons: list[str] = []
        if not self._closed:
            self._closed = True
            # B27-34 & B28-51: Establish end-of-observation barrier BEFORE stopping accept loop,
            # then signal `_stop_event` and join boundedly by `deadline` (NEVER calling blocking
            # `BaseServer.shutdown()`, which can hang past the drain deadline!).
            rem_barrier = deadline - time.monotonic()
            if rem_barrier > 0:
                self._run_shutdown_barrier(rem_barrier)
            else:
                self.mark_incomplete('End-of-observation HTTP drain deadline expired before barrier')
            self._stop_event.set()
            if self._thread is not None and self._thread.is_alive():
                self._thread.join(timeout=max(0.0, deadline - time.monotonic()))
            if self._thread is None or not self._thread.is_alive():
                # Drain any late connection that arrived in the narrow window right as loop stopped!
                while self._socket_has_pending_connection():
                    if time.monotonic() >= deadline:
                        self.mark_incomplete('Queued HTTP connection(s) could not be drained before server close deadline')
                        break
                    try:
                        self._handle_request_noblock()
                    except Exception as exc:
                        self.mark_incomplete(f'Failed to drain queued HTTP connection before close: {exc}')
                        break
            try:
                self.server_close()
            except Exception as exc:
                self.mark_incomplete(f'Failed to close HTTP listening socket cleanly: {exc}')
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=max(0.0, deadline - time.monotonic()))
            if self._thread.is_alive():
                reasons.append('HTTP server accept loop thread did not exit before drain deadline')
        with self.in_flight_idle:
            rem_idle = max(0.0, deadline - time.monotonic())
            drained = self.in_flight_idle.wait_for(
                lambda: self.in_flight == 0,
                timeout=rem_idle,
            )
            remaining = self.in_flight
            lingering = list(self.active_sockets) if not drained else []
            if not drained:
                reasons.append(f'{remaining} accepted HTTP handler(s) did not drain within {drain_timeout:.2f}s')
            if self.observation_incomplete:
                reasons.extend(self.incomplete_reasons)
        for sock in lingering:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass
        return (len(reasons) == 0), reasons

    def snapshot_records(self) -> list[dict]:
        with self.requests_lock:
            return list(self.request_records)


class _MathResourceHandler(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(self.server.socket_timeout)
        super().setup()

    def handle_one_request(self):
        try:
            self.raw_requestline = self.rfile.readline(65537)
        except (socket.timeout, TimeoutError):
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': '<TIMEOUT>', 'path': '', 'incomplete': True})
            self.server.mark_incomplete('Timed out waiting for client HTTP request line')
            return
        except OSError as exc:
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': '<IOERROR>', 'path': '', 'incomplete': True})
            self.server.mark_incomplete(f'Socket error while reading HTTP request line: {exc}')
            return

        if len(self.raw_requestline) > 65536:
            self.requestline = ''
            self.request_version = ''
            self.command = ''
            with self.server.requests_lock:
                self.server.request_records.append({'method': '<OVERSIZE>', 'path': '', 'incomplete': True})
            self.server.mark_incomplete('Oversized HTTP request line')
            self.send_error(414)
            return
        if not self.raw_requestline:
            self.close_connection = True
            return
        if not self.raw_requestline.endswith(b'\n'):
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': '<PARTIAL>', 'path': '', 'incomplete': True})
            self.server.mark_incomplete('Connection closed with partial HTTP request line')
            return
        # B24-30: Parse and capture the raw request-line method/path BEFORE header reads so an
        # interrupted header read (e.g. ConnectionResetError) or blank line NEVER drops evidence
        # or raises an unhandled unset-attribute exception!
        decoded_reqline = self.raw_requestline.decode('iso-8859-1', errors='replace').rstrip('\r\n')
        if not decoded_reqline.strip():
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': '<BLANK>', 'path': '', 'incomplete': True})
            self.server.mark_incomplete('Empty/blank HTTP request line')
            return
        req_tokens = decoded_reqline.split()
        observed_method = req_tokens[0] if len(req_tokens) >= 1 else '<INVALID>'
        observed_path = req_tokens[1] if len(req_tokens) >= 2 else ''

        # B26-25: Wrap rfile during BaseHTTPRequestHandler.parse_request() to verify that an actual
        # empty terminator line (\r\n or \n) ended the HTTP headers rather than premature EOF!
        class _HeaderTerminatorTracker:
            def __init__(self, inner):
                self._inner = inner
                self.saw_blank_terminator = False
                self.saw_eof_before_blank = False
                self.saw_unterminated_line = False

            def readline(self, limit=-1):
                line = self._inner.readline(limit)
                if not line:
                    if not self.saw_blank_terminator:
                        self.saw_eof_before_blank = True
                elif line in (b'\r\n', b'\n'):
                    self.saw_blank_terminator = True
                elif not line.endswith(b'\n'):
                    self.saw_unterminated_line = True
                return line

            def __getattr__(self, name):
                return getattr(self._inner, name)

        orig_rfile = self.rfile
        header_tracker = _HeaderTerminatorTracker(orig_rfile)
        self.rfile = header_tracker
        try:
            parsed = self.parse_request()
        except (socket.timeout, TimeoutError):
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': observed_method, 'path': observed_path, 'incomplete': True})
            self.server.mark_incomplete(f'Timed out reading HTTP request headers for {observed_method} {observed_path}')
            return
        except OSError as exc:
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': observed_method, 'path': observed_path, 'incomplete': True})
            self.server.mark_incomplete(f'Socket error reading HTTP request headers for {observed_method} {observed_path}: {exc}')
            return
        except Exception as exc:
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': observed_method, 'path': observed_path, 'incomplete': True})
            self.server.mark_incomplete(f'Unexpected error parsing HTTP request {observed_method} {observed_path}: {exc}')
            return
        finally:
            self.rfile = orig_rfile
        if not parsed:
            cmd = str(getattr(self, 'command', None) or observed_method or '<INVALID>')
            pth = str(getattr(self, 'path', None) or observed_path or '')
            with self.server.requests_lock:
                self.server.request_records.append({'method': cmd, 'path': pth, 'incomplete': True})
            self.server.mark_incomplete(f'Invalid HTTP request ({cmd} {pth})')
            return
        if (
            getattr(self, 'request_version', '') != 'HTTP/0.9'
            and (
                not header_tracker.saw_blank_terminator
                or header_tracker.saw_eof_before_blank
                or header_tracker.saw_unterminated_line
            )
        ):
            self.close_connection = True
            cmd = str(getattr(self, 'command', None) or observed_method or '<INVALID>')
            pth = str(getattr(self, 'path', None) or observed_path or '')
            with self.server.requests_lock:
                self.server.request_records.append({'method': cmd, 'path': pth, 'incomplete': True})
            self.server.mark_incomplete(f'Premature EOF or unterminated HTTP header before blank terminator for {cmd} {pth}')
            return
        if self.command == 'GET' and self.path == self.server._barrier_path:
            # B27-34: Internal end-of-observation drain barrier sentinel — acknowledge without
            # polluting observed application request records!
            self.close_connection = True
            self.server._barrier_event.set()
            try:
                self.send_response(204)
                self.send_header('Content-Length', '0')
                self.end_headers()
                self.wfile.flush()
            except OSError:
                pass
            return
        with self.server.requests_lock:
            self.server.request_records.append({'method': str(self.command or ''), 'path': str(self.path or '')})
        mname = 'do_' + self.command
        if not hasattr(self, mname):
            self.send_error(501, f'Unsupported method ({self.command!r})')
            return
        try:
            getattr(self, mname)()
            self.wfile.flush()
        except OSError as exc:
            self.close_connection = True
            self.server.mark_incomplete(f'Socket error writing HTTP response for {self.command} {self.path}: {exc}')

    def _serve_svg(self, include_body: bool):
        body = b'<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"><rect width="1" height="1"/></svg>'
        self.send_response(200)
        self.send_header('Content-Type', 'image/svg+xml')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        if include_body:
            self.wfile.write(body)

    def do_GET(self):
        self._serve_svg(include_body=True)

    def do_HEAD(self):
        self._serve_svg(include_body=False)

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header('Allow', 'GET, HEAD, OPTIONS')
        self.send_header('Content-Length', '0')
        self.end_headers()

    def log_message(self, *args):
        pass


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


class _ProbeInterrupted(BaseException):
    def __init__(self, signum: int):
        super().__init__(f'Interrupted by signal {signum}')
        self.signum = signum


def _register_stage_child_pgid(pgid: int) -> bool:
    """B27-35 & B28-49: Publish the nested probe PGID + non-empty `lstart` to the outer stage
    supervisor via FLUX_STAGE_CHILD_PGIDS_FILE BEFORE gating child exec, returning False on any
    registration failure (never silently ignoring errors or writing blank identities)."""
    pgids_file = os.environ.get('FLUX_STAGE_CHILD_PGIDS_FILE', '').strip()
    if not pgids_file:
        return True
    tmp = None
    try:
        p = Path(pgids_file)
        if p.is_symlink():
            return False
        ps_bin = os.environ.get('FLUX_STAGE_PS_BIN', '/bin/ps')
        r = subprocess.run([ps_bin, '-o', 'lstart=', '-p', str(pgid)], capture_output=True, text=True, timeout=1.0)
        if r.returncode != 0:
            return False
        lstart = ' '.join(r.stdout.strip().split())
        if not lstart:
            return False
        tmp = p.parent / f'.{p.name}.{os.getpid()}.tmp'
        existing = p.read_text(encoding='utf-8') if p.is_file() else ''
        lines = [ln for ln in existing.splitlines() if ln.strip() and not ln.startswith(f'{pgid}|')]
        lines.append(f'{pgid}|{lstart}')
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as fh:
            fh.write('\n'.join(lines) + '\n')
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, p)
        tmp = None
        dfd = os.open(str(p.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
        return True
    except Exception:
        if tmp is not None:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
        return False


def _unregister_stage_child_pgid(pgid: int) -> None:
    pgids_file = os.environ.get('FLUX_STAGE_CHILD_PGIDS_FILE', '').strip()
    if not pgids_file:
        return
    try:
        p = Path(pgids_file)
        if not p.is_file() or p.is_symlink():
            return
        lines = [ln for ln in p.read_text(encoding='utf-8').splitlines() if ln.strip() and not ln.startswith(f'{pgid}|')]
        tmp = p.parent / f'.{p.name}.{os.getpid()}.tmp'
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as fh:
            if lines:
                fh.write('\n'.join(lines) + '\n')
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, p)
        dfd = os.open(str(p.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except Exception:
        pass


def _quiesce_probe_group(proc: subprocess.Popen, pgid: int) -> bool:
    """B24-31, B24-33, B25-41 & B27-35: Terminate and reap an entire probe process group with
    coordinated bounded TERM -> KILL waits (default 0.5s TERM grace so inner escalation finishes
    well within the outer 1.5s stage-supervisor TERM window!) while deferring secondary signals."""
    raw_grace = os.environ.get('FLUX_HTTP_PROBE_TERM_GRACE_SEC', '0.5')
    try:
        term_grace = float(raw_grace)
        if not (0.05 <= term_grace <= 5.0):
            term_grace = 0.5
    except ValueError:
        term_grace = 0.5
    shielded: dict[int, object] = {}
    for _s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        try:
            shielded[_s] = signal.getsignal(_s)
            signal.signal(_s, signal.SIG_IGN)
        except (ValueError, OSError):
            pass
    try:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        except OSError:
            pass
        td = time.monotonic() + term_grace
        while time.monotonic() < td and (proc.poll() is None or _group_alive(pgid)):
            time.sleep(0.02)
        if proc.poll() is None or _group_alive(pgid):
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError:
                pass
            kd = time.monotonic() + 2.0
            while time.monotonic() < kd and (proc.poll() is None or _group_alive(pgid)):
                time.sleep(0.02)
        if proc.poll() is None:
            try:
                proc.wait(timeout=0.2)
            except subprocess.TimeoutExpired:
                pass
        quiesced = proc.poll() is not None and not _group_alive(pgid)
        if quiesced:
            _unregister_stage_child_pgid(pgid)
        return quiesced
    finally:
        for _s, _h in shielded.items():
            try:
                signal.signal(_s, _h)
            except (ValueError, OSError):
                pass


def _run_probe_bounded(cmd: list[str], timeout_sec: float) -> tuple[int, str, str]:
    """B24-31, B24-33, B25-41: Run probe in its own session with unified cleanup on timeout,
    signal interruption, or surviving descendants after leader exit. Latches the FIRST signal and
    defers subsequent signals across the ENTIRE bounded teardown so a second signal can NEVER
    interrupt escalation or lose unresolved status 125."""
    prev_handlers: dict[int, object] = {}
    interrupted_sig: int | None = None
    in_critical_launch = False
    in_teardown = False

    def _on_sig(signum, _frame):
        nonlocal interrupted_sig
        if interrupted_sig is None:
            interrupted_sig = signum
        if not in_critical_launch and not in_teardown:
            raise _ProbeInterrupted(interrupted_sig)

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        try:
            prev_handlers[sig] = signal.getsignal(sig)
            signal.signal(sig, _on_sig)
        except (ValueError, OSError):
            pass

    proc: subprocess.Popen | None = None
    pgid: int | None = None
    gate_r: int | None = None
    gate_w: int | None = None
    try:
        deadline = time.monotonic() + max(0.05, float(timeout_sec))
        # B28-49: Gate child exec on a startup pipe so the probe NEVER executes until its PGID +
        # lstart are durably registered with the outer supervisor; if the driver crashes or
        # registration fails, closing the write end cancels the child before exec!
        gate_r, gate_w = os.pipe()
        os.set_inheritable(gate_r, True)
        gate_perl = (
            'my $fd = shift @ARGV; '
            'open(my $gfh, "<&=", $fd) or exit 126; '
            'my $b = ""; my $n = sysread($gfh, $b, 1); close($gfh); '
            'exit 126 unless defined($n) && $n == 1 && $b eq "G"; '
            'exec { $ARGV[0] } @ARGV; exit 127;'
        )
        in_critical_launch = True
        proc = subprocess.Popen(
            ['/usr/bin/perl', '-e', gate_perl, '--', str(gate_r), *cmd],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
            pass_fds=(gate_r,),
        )
        os.close(gate_r)
        gate_r = None
        pgid = proc.pid
        registered = _register_stage_child_pgid(pgid)
        if not registered:
            os.close(gate_w)
            gate_w = None
            in_critical_launch = False
            in_teardown = True
            quiesced = _quiesce_probe_group(proc, pgid)
            return 125, '', f'probe process-group registration failed before exec (groupQuiesced={quiesced})\n'
        if interrupted_sig is not None:
            os.close(gate_w)
            gate_w = None
            in_critical_launch = False
            raise _ProbeInterrupted(interrupted_sig)
        # B33-20: Check remaining budget BEFORE releasing the child exec gate so a probe never
        # starts executing after its advertised deadline has already elapsed!
        rem = deadline - time.monotonic()
        if rem <= 0:
            os.close(gate_w)
            gate_w = None
            in_critical_launch = False
            in_teardown = True
            quiesced = _quiesce_probe_group(proc, pgid)
            return (124 if quiesced else 125), '', 'probe deadline expired before releasing child launch gate\n'
        os.write(gate_w, b'G')
        os.close(gate_w)
        gate_w = None
        in_critical_launch = False
        if interrupted_sig is not None:
            raise _ProbeInterrupted(interrupted_sig)
        rem = deadline - time.monotonic()
        if rem <= 0:
            in_teardown = True
            quiesced = _quiesce_probe_group(proc, pgid)
            return (124 if quiesced else 125), '', 'probe deadline expired during launch\n'
        try:
            stdout, stderr = proc.communicate(timeout=rem)
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            in_teardown = True
            quiesced = _quiesce_probe_group(proc, pgid)
            try:
                stdout, stderr = proc.communicate(timeout=0.2) if quiesced else ('', '')
            except subprocess.TimeoutExpired:
                stdout, stderr = '', ''
            if not quiesced:
                stderr = (stderr or '') + '\nprobe timed out and process group remained unresolved\n'
                return 125, stdout or '', stderr
            return 124, stdout or '', stderr or ''
        if time.monotonic() > deadline:
            in_teardown = True
            quiesced = _quiesce_probe_group(proc, pgid) if _group_alive(pgid) else True
            return (124 if quiesced else 125), stdout or '', (stderr or '') + '\nprobe completed after deadline\n'
        if _group_alive(pgid):
            # B33-20 & B33-22: Cap natural descendant drain strictly at `deadline`, recheck expiry
            # after draining, and distinguish confirmed forced cleanup (`123`) from genuinely
            # unresolved process groups (`125`)!
            grace_dl = min(deadline, time.monotonic() + 0.15)
            while _group_alive(pgid) and time.monotonic() < grace_dl:
                rem_g = grace_dl - time.monotonic()
                if rem_g <= 0:
                    break
                time.sleep(min(0.02, rem_g))
            after_drain = time.monotonic()
            if _group_alive(pgid):
                in_teardown = True
                quiesced = _quiesce_probe_group(proc, pgid)
                if after_drain >= deadline:
                    note = (
                        'probe descendants exceeded deadline and required cleanup'
                        if quiesced
                        else 'probe descendants exceeded deadline and remained unresolved'
                    )
                    return (124 if quiesced else 125), stdout or '', (stderr or '') + f'\n{note}\n'
                note = (
                    'probe leader exited while surviving descendants required forced cleanup'
                    if quiesced
                    else 'probe leader exited while surviving descendants remained unresolved'
                )
                return (123 if quiesced else 125), stdout or '', (stderr or '') + f'\n{note}\n'
            if after_drain > deadline:
                _unregister_stage_child_pgid(pgid)
                return 124, stdout or '', (stderr or '') + '\nprobe descendants drained after deadline\n'
        # B26-29: Normalize negative Python signal return codes to `128 + signal` so the outer
        # runner and stage supervisor classify child signals as `interrupted`!
        _unregister_stage_child_pgid(pgid)
        if rc is None:
            rc = 1
        elif rc < 0:
            rc = 128 + (-rc)
        return rc, stdout or '', stderr or ''
    except _ProbeInterrupted as exc:
        in_teardown = True
        first_sig = interrupted_sig if interrupted_sig is not None else exc.signum
        if proc is not None and pgid is not None:
            quiesced = _quiesce_probe_group(proc, pgid)
            if not quiesced:
                return 125, '', f'probe interrupted by signal {first_sig} and group remained unresolved\n'
        return 128 + first_sig, '', f'probe interrupted by signal {first_sig}\n'
    except BaseException:
        in_teardown = True
        if proc is not None and pgid is not None and (proc.poll() is None or _group_alive(pgid)):
            _quiesce_probe_group(proc, pgid)
        raise
    finally:
        if gate_r is not None:
            try:
                os.close(gate_r)
            except OSError:
                pass
        if gate_w is not None:
            try:
                os.close(gate_w)
            except OSError:
                pass
        for sig, h in prev_handlers.items():
            try:
                signal.signal(sig, h)
            except (ValueError, OSError):
                pass


EXPECTED_MATH_CASE_BODIES = {
    'mglyph': '<mglyph src="issue64-forbidden-math-glyph.svg" width="10px" height="10px"/>',
    'svg-image': '<mtext><svg xmlns="http://www.w3.org/2000/svg"><image href="issue64-forbidden-math-glyph.svg" width="10" height="10"/></svg></mtext>',
    'html-image': '<mtext><img src="issue64-forbidden-math-glyph.svg" alt="glyph"/></mtext>',
}
EXPECTED_MATH_CASE_IDS = frozenset(EXPECTED_MATH_CASE_BODIES.keys())


def expected_math_case_source(case_id: str, resource_url: str) -> str:
    body = EXPECTED_MATH_CASE_BODIES[case_id].replace('issue64-forbidden-math-glyph.svg', resource_url)
    return f'<math xmlns="http://www.w3.org/1998/Math/MathML">{body}</math>'


def _reject_duplicate_json_pairs(pairs: list[tuple[str, object]]) -> dict:
    obj: dict = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f'Duplicate JSON key {k!r} in probe output')
        obj[k] = v
    return obj


def _reject_nonfinite_json_constant(token: str) -> None:
    raise ValueError(f'Non-finite JSON constant {token!r} is not allowed in probe output')


def validate_math_probe_payload(
    math_raw: str,
    *,
    resource_url: str | None = None,
) -> dict:
    """B24-32, B25-47, B26-26, B32-22 & B15: Strictly validate a MathML resource-boundary probe
    JSON payload (shared between the HTTP and local boundary probes). Rejects duplicate keys,
    non-finite constants, missing/duplicate/unknown case IDs, false invariant flags, mismatched
    preserved MathML sources, and missing `y=2` recovery."""
    try:
        math_obj = json.loads(
            math_raw,
            object_pairs_hook=_reject_duplicate_json_pairs,
            parse_constant=_reject_nonfinite_json_constant,
        )
    except Exception as exc:
        raise ValueError(f'Math resource probe output is not valid JSON: {exc}') from exc
    if not isinstance(math_obj, dict):
        raise ValueError(f'Math resource probe output is not a JSON object: {math_obj!r}')
    if math_obj.get('recovered') is not True:
        raise ValueError(f'Math resource probe did not confirm recovered=true: {math_obj!r}')
    if math_obj.get('recoveryFormulaRendered') is not True:
        raise ValueError(f'Math resource probe did not confirm recoveryFormulaRendered=true: {math_obj!r}')
    rec_text = math_obj.get('recoveryFormulaText')
    if not isinstance(rec_text, str) or ''.join(rec_text.split()) != 'y=2':
        raise ValueError(f'Math resource probe recoveryFormulaText must match y=2 (got {rec_text!r})')
    cases = math_obj.get('cases')
    if not isinstance(cases, list) or len(cases) != 3:
        raise ValueError(f'Math resource probe must return exactly 3 case records (got {cases!r})')
    required_flags = ('sourcePreserved', 'followingFormulaRendered', 'exportRejected', 'feedbackTriggerPresent')
    seen_ids: set[str] = set()
    for idx, case in enumerate(cases):
        if not isinstance(case, dict):
            raise ValueError(f'Math resource probe cases[{idx}] is not an object: {case!r}')
        cid = case.get('caseId')
        if not isinstance(cid, str) or cid not in EXPECTED_MATH_CASE_IDS:
            raise ValueError(
                f'Math resource probe cases[{idx}] has missing or unknown caseId {cid!r} '
                f'(expected one of {sorted(EXPECTED_MATH_CASE_IDS)!r})'
            )
        if cid in seen_ids:
            raise ValueError(f'Duplicate MathML resource caseId {cid!r} in probe output')
        seen_ids.add(cid)
        for flag in required_flags:
            if case.get(flag) is not True:
                raise ValueError(
                    f'Math resource probe cases[{idx}] ({cid}) failed invariant {flag}=true (got {case.get(flag)!r})'
                )
        if resource_url is not None:
            expected_src = expected_math_case_source(cid, resource_url)
            obs_src = case.get('observedSource')
            if not isinstance(obs_src, str) or obs_src.strip() != expected_src:
                raise ValueError(
                    f'Math resource probe cases[{idx}] ({cid}) observedSource mismatch: '
                    f'expected {expected_src!r}, got {obs_src!r}'
                )
    if seen_ids != EXPECTED_MATH_CASE_IDS:
        raise ValueError(
            f'Math resource probe caseId set mismatch: expected {sorted(EXPECTED_MATH_CASE_IDS)!r}, got {sorted(seen_ids)!r}'
        )
    return math_obj


def validate_probe_outputs(
    control_raw: str,
    math_raw: str,
    *,
    resource_url: str | None = None,
) -> tuple[dict, dict]:
    """B24-32, B25-47, B26-26 & B32-22: Strictly validate BOTH control-result.json and
    math-result.json payloads (rejecting duplicate JSON keys and non-finite numeric constants at
    first read!), requiring the exact 3 distinct MathML case IDs (`mglyph`, `svg-image`,
    `html-image`), all invariant flags, AND exact per-case preserved MathML source verification."""
    try:
        control_obj = json.loads(
            control_raw,
            object_pairs_hook=_reject_duplicate_json_pairs,
            parse_constant=_reject_nonfinite_json_constant,
        )
    except Exception as exc:
        raise ValueError(f'Control probe output is not valid JSON: {exc}') from exc
    if not isinstance(control_obj, dict) or control_obj.get('loaded') is not True:
        raise ValueError(f'Control probe did not confirm loaded=true: {control_obj!r}')
    math_obj = validate_math_probe_payload(math_raw, resource_url=resource_url)
    return control_obj, math_obj


def evaluate_observation(
    server: MathResourceObservationServer,
    *,
    drain_timeout: float = 5.0,
) -> tuple[bool, list[dict], list[str]]:
    """Shut down the server, verify complete drain, and classify observed requests."""
    drain_ok, reasons = server.shutdown_and_drain(drain_timeout=drain_timeout)
    snapshot = server.snapshot_records()
    if not drain_ok:
        return False, snapshot, [f'Incomplete HTTP observation: {"; ".join(reasons)}']
    control_gets = [rec for rec in snapshot if rec.get('method') == 'GET' and rec.get('path') == '/control.svg']
    forbidden = [rec for rec in snapshot if 'forbidden-math-glyph' in str(rec.get('path') or '')]
    unexpected = [rec for rec in snapshot if not (rec.get('method') == 'GET' and rec.get('path') == '/control.svg')]
    errors: list[str] = []
    if not control_gets:
        errors.append(f'Expected control image GET /control.svg, got: {snapshot!r}')
    if forbidden:
        errors.append(f'Forbidden mathematical image request observed: {forbidden!r}')
    if unexpected:
        errors.append(f'Unexpected HTTP request(s) observed during math resource probe: {unexpected!r}')
    return (len(errors) == 0), snapshot, errors


def main(argv: list[str]) -> int:
    if len(argv) != 4:
        raise SystemExit('Usage: verify-math-resource-http.py PROBE BUNDLE NEW_OUTPUT_DIRECTORY')
    probe = Path(argv[1])
    bundle = Path(argv[2])
    out = Path(argv[3])
    out.mkdir(parents=True, exist_ok=False)

    server = MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=2.0)
    server.start_background()
    try:
        origin = f'http://127.0.0.1:{server.server_port}'
        control = out / 'control.js'
        control.write_text(
            "const input=JSON.parse(source); for(let i=0;i<150&&typeof window.renderMarkdown!=='function';i++)await new Promise(r=>setTimeout(r,20)); await window.renderMarkdown('![control]('+input.url+')',{context:'app'}); await window.waitForExportReady(); if(document.querySelector('#markdown-preview img').naturalWidth!==1)throw new Error('Control image did not load'); return {loaded:true};"
        )
        for name, script, data in [
            ('control', control, {'url': origin + '/control.svg'}),
            ('math', root / 'scripts/issue64/math-resource-boundary.js', {'mathResourceURL': origin + '/issue64-forbidden-math-glyph.svg'}),
        ]:
            (out / (name + '.json')).write_text(json.dumps(data))
            rc, stdout, stderr = _run_probe_bounded(
                [str(probe), 'flux-renderer://bundle/index.html', str(bundle), str(script), str(out / (name + '.json')), '45'],
                timeout_sec=50.0,
            )
            (out / (name + '-result.json')).write_text(stdout)
            (out / (name + '.log')).write_text(stderr)
            if rc != 0:
                # B28-53 & B33-22: Preserve distinct classifications for timeout (124),
                # confirmed-drained forced cleanup (123), unresolved group (125), and signals (>128)!
                stage_status = (
                    'timed-out' if rc == 124 else
                    'forced-cleanup' if rc == 123 else
                    'unresolved-group' if rc == 125 else
                    'interrupted' if rc > 128 else
                    'failed'
                )
                deadline_source = None
                if rc == 124:
                    deadline_source = (
                        'inner-probe-watchdog'
                        if 'Probe timeout' in (stderr or '')
                        else 'http-probe-wrapper-timeout'
                    )
                (out / 'report.json').write_text(
                    json.dumps(
                        {
                            'complete': False,
                            'status': stage_status,
                            'failedStage': name,
                            'exitCode': rc,
                            'deadlineSource': deadline_source,
                            'transport': 'HTTP on 127.0.0.1 only',
                        },
                        indent=2,
                    ) + '\n'
                )
                sys.stderr.write(f'HTTP math resource probe {stage_status} for {name} (exit {rc}): {out}\n')
                return rc if rc in (123, 124, 125) or rc > 128 else 1

        ok, snapshot, errors = evaluate_observation(server, drain_timeout=5.0)
        (out / 'requests.json').write_text(json.dumps(snapshot, indent=2) + '\n')
        try:
            _, validated_math = validate_probe_outputs(
                (out / 'control-result.json').read_text(encoding='utf-8'),
                (out / 'math-result.json').read_text(encoding='utf-8'),
                resource_url=origin + '/issue64-forbidden-math-glyph.svg',
            )
        except ValueError as val_exc:
            ok = False
            errors = list(errors) + [str(val_exc)]
            validated_math = None
        if not ok:
            (out / 'report.json').write_text(
                json.dumps(
                    {
                        'complete': False,
                        'errors': errors,
                        'requestLog': snapshot,
                        'transport': 'HTTP on 127.0.0.1 only',
                    },
                    indent=2,
                ) + '\n'
            )
            raise SystemExit('; '.join(errors))

        control_gets = [rec for rec in snapshot if rec['method'] == 'GET' and rec['path'] == '/control.svg']
        print('PASS HTTP control loaded; zero mathematical image requests:', out)
        (out / 'report.json').write_text(
            json.dumps(
                {
                    'complete': True,
                    'ordinaryImageLoaded': True,
                    'ordinaryImageRequests': len(control_gets),
                    'mathematicalImageRequests': 0,
                    'totalObservedRequests': len(snapshot),
                    'requestLog': snapshot,
                    'mathCases': validated_math,
                    'transport': 'HTTP on 127.0.0.1 only',
                },
                indent=2,
            ) + '\n'
        )
        return 0
    finally:
        server.shutdown_and_drain(drain_timeout=5.0)


if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
