"""Verify mathematical image suppression against a functioning local image server."""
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
        self.socket_timeout = max(0.05, float(socket_timeout))
        self.requests_lock = threading.Lock()
        self.request_records: list[dict] = []
        self.in_flight = 0
        self.in_flight_idle = threading.Condition(self.requests_lock)
        self.active_sockets: set[socket.socket] = set()
        self.observation_incomplete = False
        self.incomplete_reasons: list[str] = []
        self._closed = False
        self._thread: threading.Thread | None = None
        super().__init__(server_address, _MathResourceHandler)

    def start_background(self) -> None:
        self._thread = threading.Thread(target=self.serve_forever, kwargs={'poll_interval': 0.05}, daemon=True)
        self._thread.start()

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

    def mark_incomplete(self, reason: str) -> None:
        with self.requests_lock:
            self.observation_incomplete = True
            self.incomplete_reasons.append(reason)

    def shutdown_and_drain(self, *, drain_timeout: float = 5.0) -> tuple[bool, list[str]]:
        if not self._closed:
            self._closed = True
            self.shutdown()
            self.server_close()
        reasons: list[str] = []
        if self._thread is not None:
            self._thread.join(timeout=max(0.05, float(drain_timeout)))
            if self._thread.is_alive():
                reasons.append('HTTP server accept loop thread did not exit before drain deadline')
        with self.in_flight_idle:
            drained = self.in_flight_idle.wait_for(
                lambda: self.in_flight == 0,
                timeout=max(0.05, float(drain_timeout)),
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
        try:
            parsed = self.parse_request()
        except (socket.timeout, TimeoutError):
            self.close_connection = True
            with self.server.requests_lock:
                self.server.request_records.append({'method': '<TIMEOUT>', 'path': str(getattr(self, 'path', '') or ''), 'incomplete': True})
            self.server.mark_incomplete('Timed out reading HTTP request headers')
            return
        if not parsed:
            with self.server.requests_lock:
                self.server.request_records.append({'method': self.command or '<INVALID>', 'path': self.path or '', 'incomplete': True})
            self.server.mark_incomplete(f'Invalid HTTP request ({self.command or "<INVALID>"})')
            return
        with self.server.requests_lock:
            self.server.request_records.append({'method': str(self.command or ''), 'path': str(self.path or '')})
        mname = 'do_' + self.command
        if not hasattr(self, mname):
            self.send_error(501, f'Unsupported method ({self.command!r})')
            return
        getattr(self, mname)()
        self.wfile.flush()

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


def _run_probe_bounded(cmd: list[str], timeout_sec: float) -> tuple[int, str, str]:
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    pgid = proc.pid
    try:
        stdout, stderr = proc.communicate(timeout=timeout_sec)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        td = time.monotonic() + 1.5
        while time.monotonic() < td and (proc.poll() is None or _group_alive(pgid)):
            time.sleep(0.02)
        if proc.poll() is None or _group_alive(pgid):
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            kd = time.monotonic() + 2.0
            while time.monotonic() < kd and (proc.poll() is None or _group_alive(pgid)):
                time.sleep(0.02)
        try:
            stdout, stderr = proc.communicate(timeout=0.5)
        except subprocess.TimeoutExpired:
            stdout, stderr = '', 'probe timed out and could not be reaped\n'
        return 124, stdout or '', stderr or ''
    if _group_alive(pgid):
        try:
            os.killpg(pgid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        td = time.monotonic() + 1.0
        while time.monotonic() < td and _group_alive(pgid):
            time.sleep(0.02)
        if _group_alive(pgid):
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError:
                pass
    return rc, stdout, stderr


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
                raise SystemExit(f'HTTP math resource probe failed for {name} (exit {rc}): {out}')

        ok, snapshot, errors = evaluate_observation(server, drain_timeout=5.0)
        (out / 'requests.json').write_text(json.dumps(snapshot, indent=2) + '\n')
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
                    'mathCases': json.loads((out / 'math-result.json').read_text()),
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
