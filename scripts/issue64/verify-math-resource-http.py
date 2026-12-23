"""Verify mathematical image suppression against a functioning local image server."""
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading, subprocess, json, sys

root = Path(__file__).resolve().parents[2]
if len(sys.argv) != 4:
    raise SystemExit('Usage: verify-math-resource-http.py PROBE BUNDLE NEW_OUTPUT_DIRECTORY')
probe = Path(sys.argv[1])
bundle = Path(sys.argv[2])
out = Path(sys.argv[3])
out.mkdir(parents=True, exist_ok=False)

# B22-53: Record EVERY HTTP method & target at request dispatch under a lock, track in-flight
# handlers, shut down the server cleanly BEFORE snapshotting requests, and fail on ANY method
# (GET, HEAD, OPTIONS, POST, etc.) hitting the forbidden mathematical sentinel!
requests_lock = threading.Lock()
request_records = []
in_flight = 0
in_flight_idle = threading.Condition(requests_lock)


class Handler(BaseHTTPRequestHandler):
    def handle_one_request(self):
        global in_flight
        with requests_lock:
            in_flight += 1
        try:
            self.raw_requestline = self.rfile.readline(65537)
            if len(self.raw_requestline) > 65536:
                self.requestline = ''
                self.request_version = ''
                self.command = ''
                with requests_lock:
                    request_records.append({'method': '<OVERSIZE>', 'path': ''})
                self.send_error(414)
                return
            if not self.raw_requestline:
                self.close_connection = True
                return
            if not self.parse_request():
                with requests_lock:
                    request_records.append({'method': self.command or '<INVALID>', 'path': self.path or ''})
                return
            with requests_lock:
                request_records.append({'method': str(self.command or ''), 'path': str(self.path or '')})
            mname = 'do_' + self.command
            if not hasattr(self, mname):
                self.send_error(501, f'Unsupported method ({self.command!r})')
                return
            getattr(self, mname)()
            self.wfile.flush()
        finally:
            with requests_lock:
                in_flight -= 1
                if in_flight == 0:
                    in_flight_idle.notify_all()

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


server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
server.daemon_threads = True
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
server_closed = False


def shutdown_server_and_drain():
    global server_closed
    if server_closed:
        return
    server_closed = True
    server.shutdown()
    server.server_close()
    thread.join(timeout=5)
    with in_flight_idle:
        in_flight_idle.wait_for(lambda: in_flight == 0, timeout=5)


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
        result = subprocess.run(
            [str(probe), 'flux-renderer://bundle/index.html', str(bundle), str(script), str(out / (name + '.json')), '45'],
            capture_output=True, text=True, timeout=50,
        )
        (out / (name + '-result.json')).write_text(result.stdout)
        (out / (name + '.log')).write_text(result.stderr)
        if result.returncode != 0:
            raise SystemExit(f'HTTP math resource probe failed for {name} (exit {result.returncode}): {out}')

    # Shut down server and wait for all in-flight request handlers BEFORE snapshotting requests!
    shutdown_server_and_drain()
    with requests_lock:
        snapshot = list(request_records)
    paths = [rec['path'] for rec in snapshot]
    control_gets = [rec for rec in snapshot if rec['method'] == 'GET' and rec['path'] == '/control.svg']
    forbidden = [rec for rec in snapshot if 'forbidden-math-glyph' in rec['path']]
    unexpected = [rec for rec in snapshot if not (rec['method'] == 'GET' and rec['path'] == '/control.svg')]
    if not control_gets:
        raise SystemExit(f'Expected control image GET /control.svg, got: {snapshot!r}')
    if forbidden:
        raise SystemExit(f'Forbidden mathematical image request observed: {forbidden!r}')
    if unexpected:
        raise SystemExit(f'Unexpected HTTP request(s) observed during math resource probe: {unexpected!r}')
    print('PASS HTTP control loaded; zero mathematical image requests:', out)
    (out / 'requests.json').write_text(json.dumps(snapshot, indent=2) + '\n')
    (out / 'report.json').write_text(
        json.dumps(
            {
                'ordinaryImageLoaded': True,
                'ordinaryImageRequests': len(control_gets),
                'mathematicalImageRequests': len(forbidden),
                'totalObservedRequests': len(snapshot),
                'requestLog': snapshot,
                'mathCases': json.loads((out / 'math-result.json').read_text()),
                'transport': 'HTTP on 127.0.0.1 only',
            },
            indent=2,
        ) + '\n'
    )
finally:
    shutdown_server_and_drain()
