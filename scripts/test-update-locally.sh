#!/bin/bash
# Isolated Local Sparkle Update Testing Script
# Never modifies git worktree, stash, index, .version, or /Applications/FluxMarkdown.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SOURCE_APP="${1:-}"
WORK_DIR=""
HTTP_PID=""
HTTP_LSTART=""
SUCCESS=0

LOCAL_PS_BIN="${FLUX_LOCAL_UPDATE_PS_BIN:-${FLUX_STOP_SERVER_PS_BIN:-/bin/ps}}"
mono_now_ms() {
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)'
}
# B15-27: Bound EVERY shell ps query with a shared CLOCK_MONOTONIC deadline + non-blocking drain!
bounded_ps_field() {
    local pid=$1 field=$2 budget_ms=${3:-400}
    [ -n "$pid" ] && [ "$budget_ms" -gt 0 ] 2>/dev/null || return 0
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
        my ($ps_bin, $pid, $field, $budget_ms) = @ARGV;
        pipe(my $r, my $w) or exit 0;
        my $cpid = fork();
        if (!defined $cpid) { close($r); close($w); exit 0; }
        if ($cpid == 0) {
            close($r);
            POSIX::setpgid(0, 0);
            $ENV{LC_ALL} = "C";
            open(STDOUT, ">&", $w) or exit 127;
            open(STDERR, ">", "/dev/null");
            exec { $ps_bin } ($ps_bin, "-p", $pid, "-o", "${field}=");
            exit 127;
        }
        close($w);
        POSIX::setpgid($cpid, $cpid);
        my $fl = fcntl($r, F_GETFL, 0);
        fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
        my $dl = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
        my ($reaped, $eof, $status, $out) = (0, 0, 0, "");
        while (!$reaped || !$eof) {
            my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
            last if $rem <= 0;
            if (!$eof) {
                my $rin = "";
                vec($rin, fileno($r), 1) = 1;
                my $sl = $rem < 0.02 ? $rem : 0.02;
                if (select($rin, undef, undef, $sl) > 0) {
                    my $buf = "";
                    my $n = sysread($r, $buf, 4096);
                    if (!defined $n) { if ($! != EAGAIN && $! != EINTR) { $eof = 1; } }
                    elsif ($n == 0) { $eof = 1; }
                    else { $out .= substr($buf, 0, 4096 - length($out)) if length($out) < 4096; }
                }
            } else {
                sleep($rem < 0.01 ? $rem : 0.01);
            }
            if (!$reaped) {
                my $wp = waitpid($cpid, WNOHANG);
                if ($wp == $cpid) { $status = $?; $reaped = 1; }
                elsif ($wp < 0) { $status = 1 << 8; $reaped = 1; }
            }
        }
        my $grp_alive = sub {
            $! = 0;
            return kill(0, -$cpid) > 0 || $! == POSIX::EPERM;
        };
        if ($reaped && $eof && $grp_alive->()) {
            my $now = clock_gettime(CLOCK_MONOTONIC);
            my $rem = $dl - $now;
            if ($rem > 0) {
                my $nat_dl = $now + ($rem < 0.05 ? $rem : 0.05);
                while ($grp_alive->() && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) {
                    sleep 0.01;
                }
            }
        }
        # R62 B-F13: Require process-group quiescence after normal exit as well as timeout;
        # terminate any surviving helper processes and discard incomplete identity results!
        if (!$reaped || !$eof || $grp_alive->() || clock_gettime(CLOCK_MONOTONIC) > $dl) {
            kill("TERM", -$cpid); kill("TERM", $cpid);
            close($r);
            my $td = clock_gettime(CLOCK_MONOTONIC) + 0.25;
            while ((!$reaped || $grp_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $td) {
                if (!$reaped) {
                    my $wp = waitpid($cpid, WNOHANG);
                    if ($wp == $cpid || $wp < 0) { $reaped = 1; }
                }
                last if $reaped && !$grp_alive->();
                sleep 0.01;
            }
            if (!$reaped || $grp_alive->()) {
                kill("KILL", -$cpid); kill("KILL", $cpid);
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.25;
                while ((!$reaped || $grp_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    if (!$reaped) {
                        my $wp = waitpid($cpid, WNOHANG);
                        if ($wp == $cpid || $wp < 0) { $reaped = 1; }
                    }
                    last if $reaped && !$grp_alive->();
                    sleep 0.01;
                }
            }
            exit 0;
        }
        close($r);
        exit 0 if $status != 0;
        if ($field eq "lstart") { $out =~ s/\s+/ /g; $out =~ s/^ //; $out =~ s/ $//; }
        else { $out =~ s/\s+//g; }
        print $out;
        exit 0;
    ' -- "$LOCAL_PS_BIN" "$pid" "$field" "$budget_ms" 2>/dev/null || true
}
pid_lstart() {
    bounded_ps_field "$1" lstart "${2:-400}"
}
pid_lstart_retry() {
    local pid=$1 total_budget_ms=${2:-800} val="" i=0 dl_ms now_ms rem_ms call_ms
    dl_ms=$(( $(mono_now_ms) + total_budget_ms ))
    while [ "$i" -lt 6 ]; do
        now_ms=$(mono_now_ms)
        rem_ms=$(( dl_ms - now_ms ))
        [ "$rem_ms" -gt 0 ] || break
        call_ms=$(( rem_ms < 250 ? rem_ms : 250 ))
        val=$(pid_lstart "$pid" "$call_ms")
        if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
        kill -0 "$pid" 2>/dev/null || return 0
        now_ms=$(mono_now_ms)
        rem_ms=$(( dl_ms - now_ms ))
        [ "$rem_ms" -gt 50 ] || break
        sleep 0.05
        i=$((i+1))
    done
}
pid_ppid() {
    bounded_ps_field "$1" ppid "${2:-400}"
}
stop_owned_http_server() {
    [ -n "$HTTP_PID" ] || return 0
    if ! kill -0 "$HTTP_PID" 2>/dev/null; then
        wait "$HTTP_PID" 2>/dev/null || true
        HTTP_PID=""
        HTTP_LSTART=""
        return 0
    fi
    local stop_dl_ms=$(( $(mono_now_ms) + ${FLUX_LOCAL_UPDATE_STOP_BUDGET_MS:-3000} ))
    local rem_ms
    rem_ms=$(( stop_dl_ms - $(mono_now_ms) ))
    [ "$rem_ms" -gt 0 ] || return 1
    local q_ms=$(( rem_ms < 400 ? rem_ms : 400 ))
    if [ -z "$HTTP_LSTART" ] || [ "$(pid_lstart "$HTTP_PID" "$q_ms")" != "$HTTP_LSTART" ]; then
        return 1
    fi
    rem_ms=$(( stop_dl_ms - $(mono_now_ms) ))
    [ "$rem_ms" -gt 0 ] || return 1
    q_ms=$(( rem_ms < 400 ? rem_ms : 400 ))
    if [ "$(pid_ppid "$HTTP_PID" "$q_ms")" != "$$" ]; then
        return 1
    fi
    kill -TERM "$HTTP_PID" >/dev/null 2>&1 || true
    while kill -0 "$HTTP_PID" 2>/dev/null; do
        rem_ms=$(( stop_dl_ms - $(mono_now_ms) ))
        [ "$rem_ms" -gt 600 ] || break
        sleep 0.1
    done
    if kill -0 "$HTTP_PID" 2>/dev/null; then
        rem_ms=$(( stop_dl_ms - $(mono_now_ms) ))
        if [ "$rem_ms" -gt 0 ]; then
            q_ms=$(( rem_ms < 250 ? rem_ms : 250 ))
            if [ "$(pid_lstart "$HTTP_PID" "$q_ms")" = "$HTTP_LSTART" ] && [ "$(pid_ppid "$HTTP_PID" "$q_ms")" = "$$" ]; then
                kill -KILL "$HTTP_PID" >/dev/null 2>&1 || true
                sleep 0.1
            fi
        fi
    fi
    if kill -0 "$HTTP_PID" 2>/dev/null; then
        return 1
    fi
    wait "$HTTP_PID" 2>/dev/null || true
    HTTP_PID=""
    HTTP_LSTART=""
    return 0
}

SIGNAL_EXIT=0
cleanup() {
    local code=$?
    trap '' HUP INT TERM
    if [ "$SIGNAL_EXIT" -ne 0 ]; then
        code="$SIGNAL_EXIT"
    fi
    if [ "$SUCCESS" -ne 1 ]; then
        if ! stop_owned_http_server; then
            echo "⚠️  Could not confirm loopback HTTP server shutdown (pid=${HTTP_PID:-unknown}); retaining diagnostics at $WORK_DIR" >&2
            exit "$code"
        fi
        if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
            rm -rf "$WORK_DIR"
        fi
    fi
    exit "$code"
}
on_signal() {
    SIGNAL_EXIT=$((128 + $1))
    exit "$SIGNAL_EXIT"
}
trap cleanup EXIT
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM

if [ -z "$SOURCE_APP" ]; then
    if [ -d "/Applications/FluxMarkdown.app" ]; then
        SOURCE_APP="/Applications/FluxMarkdown.app"
    else
        echo "❌ Usage: $0 [/path/to/built/FluxMarkdown.app]" >&2
        echo "   Provide a built FluxMarkdown.app (or build first with 'make app LOCAL_DEPLOYMENT_TARGET=12.0')." >&2
        exit 2
    fi
fi

[ -d "$SOURCE_APP" ] && [ -f "$SOURCE_APP/Contents/Info.plist" ] || {
    echo "❌ Invalid application bundle: $SOURCE_APP" >&2
    exit 2
}

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
[ "$BUNDLE_ID" = "com.xykong.Markdown" ] || {
    echo "❌ Expected FluxMarkdown bundle identifier (got: '$BUNDLE_ID')" >&2
    exit 2
}

ORIG_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist")
ORIG_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SOURCE_APP/Contents/Info.plist")
if ! [[ "$ORIG_BUILD" =~ ^[0-9]+$ ]]; then
    echo "❌ Invalid CFBundleVersion in source app: '$ORIG_BUILD'" >&2
    exit 1
fi

# B29-29: Force base-10 conversion with `10#` so zero-padded decimal builds like `08` or `010`
# never fail or miscompute as octal in Bash arithmetic!
ORIG_BUILD_DEC=$((10#$ORIG_BUILD))
OLD_BUILD=$((ORIG_BUILD_DEC > 1 ? ORIG_BUILD_DEC - 1 : 0))
OLD_VERSION="0.0.${OLD_BUILD}"

WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-sparkle-local-test.XXXXXX")
OLD_APP="$WORK_DIR/FluxMarkdown-old.app"
NEW_APP="$WORK_DIR/FluxMarkdown-new.app"
UPDATE_ZIP="$WORK_DIR/FluxMarkdown-update.zip"

echo "════════════════════════════════════════════════════════════════"
echo "  🧪 Isolated Local Sparkle Update Fixture"
echo "════════════════════════════════════════════════════════════════"
echo "   Source app (read-only): $SOURCE_APP (v$ORIG_VERSION, build $ORIG_BUILD)"
echo "   Disposable workspace:   $WORK_DIR"
echo "   Note: git worktree, stash, index, and /Applications are NEVER modified."
echo ""

# 1. Create disposable old & new app copies (signed with an ephemeral Ed25519 key pair)
/usr/bin/ditto "$SOURCE_APP" "$NEW_APP"
/usr/bin/ditto "$SOURCE_APP" "$OLD_APP"

# Generate ephemeral Ed25519 key pair for this disposable test run.
OPENSSL_BIN=""
for candidate in "${FLUX_OPENSSL_BIN:-}" /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl "$(command -v openssl 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ] && "$candidate" version 2>/dev/null | grep -vq "LibreSSL"; then
        OPENSSL_BIN="$candidate"
        break
    fi
done
if [ -z "$OPENSSL_BIN" ]; then
    echo "❌ OpenSSL 3 is required to sign the disposable local Sparkle archive (install with: brew install openssl@3)." >&2
    exit 1
fi

KEY_PRIV="$WORK_DIR/ephemeral-ed25519.pem"
KEY_PUB_DER="$WORK_DIR/ephemeral-ed25519.pub.der"
"$OPENSSL_BIN" genpkey -algorithm ed25519 -out "$KEY_PRIV" >/dev/null 2>&1
chmod 600 "$KEY_PRIV"
"$OPENSSL_BIN" pkey -in "$KEY_PRIV" -pubout -outform DER -out "$KEY_PUB_DER" >/dev/null 2>&1

EPHEMERAL_PUBKEY=$(python3 - "$KEY_PUB_DER" <<'PY'
import base64, sys
from pathlib import Path
der = Path(sys.argv[1]).read_bytes()
prefix = bytes.fromhex("302a300506032b6570032100")
if len(der) != 44 or not der.startswith(prefix):
    sys.exit(f"❌ Invalid Ed25519 public key DER in {sys.argv[1]} (len={len(der)})")
print(base64.b64encode(der[len(prefix):]).decode("ascii"))
PY
)

# Start a loopback-only (127.0.0.1) ephemeral HTTP server FIRST so BOTH the new and old app copies
# receive the exact loopback SUFeedURL and ephemeral SUPublicEDKey before signing/archiving (P2-07, B9-28).
SERVE_DIR="$WORK_DIR/www"
mkdir -p "$SERVE_DIR"
FEED_SUBDIR="${FLUX_LOCAL_UPDATE_SUBDIR:-}"
ZIP_BASENAME="FluxMarkdown-update.zip"
if [ -n "$FEED_SUBDIR" ]; then
    # B12-28: Validate FLUX_LOCAL_UPDATE_SUBDIR strictly as a safe relative subdirectory inside
    # SERVE_DIR (rejecting absolute paths, `..` parent traversal, backslashes, or symlinks escaping
    # SERVE_DIR) while preserving spaces and punctuation.
    VALIDATED_SUBDIR=$(python3 - "$SERVE_DIR" "$FEED_SUBDIR" <<'PY_SUBDIR'
import os, sys
from pathlib import Path, PurePosixPath

serve_root = Path(sys.argv[1]).resolve()
raw = sys.argv[2]
if "\0" in raw or "\\" in raw or raw.startswith("/"):
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR must be a relative POSIX subdirectory inside server root (got: {raw!r})")
parts = [p for p in raw.split("/") if p != ""]
if not parts or any(p in (".", "..") for p in parts):
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR must not contain '.' or '..' traversal components (got: {raw!r})")
rel = PurePosixPath(*parts)
candidate = (serve_root / Path(*parts)).resolve()
try:
    candidate.relative_to(serve_root)
except ValueError:
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR escapes disposable server root: {raw!r}")
if candidate == serve_root:
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR must point to a subdirectory inside server root: {raw!r}")
print(rel.as_posix())
PY_SUBDIR
    )
    FEED_SUBDIR="$VALIDATED_SUBDIR"
    mkdir -p "$SERVE_DIR/$FEED_SUBDIR"
    python3 - "$SERVE_DIR" "$SERVE_DIR/$FEED_SUBDIR" <<'PY_SUBDIR_POST'
import sys
from pathlib import Path
root = Path(sys.argv[1]).resolve()
dest = Path(sys.argv[2]).resolve()
try:
    dest.relative_to(root)
except ValueError:
    sys.exit(f"❌ Resolved FLUX_LOCAL_UPDATE_SUBDIR destination escapes server root: {dest}")
PY_SUBDIR_POST
    ZIP_REL_PATH="$FEED_SUBDIR/$ZIP_BASENAME"
else
    ZIP_REL_PATH="$ZIP_BASENAME"
fi
APPCAST_PATH="$SERVE_DIR/appcast.xml"
SERVER_INFO="$WORK_DIR/server.json"
SERVER_PID_FILE="$WORK_DIR/server.pid"
HANDOFF_FILE="$WORK_DIR/server-handoff.ready"
HANDOFF_ACK_FILE="$WORK_DIR/server-handoff.ack"

python3 -c '
import functools, http.server, json, math, os, pathlib, socketserver, subprocess, sys, threading, time
serve_dir, info_path, pid_path, parent_pid_str, handoff_path, handoff_ack_path, ps_bin = sys.argv[1:8]
parent_pid = int(parent_pid_str)
try:
    req_timeout = float(os.environ.get("FLUX_LOCAL_UPDATE_REQ_TIMEOUT", "10.0"))
    if not math.isfinite(req_timeout) or req_timeout <= 0 or req_timeout > 120:
        req_timeout = 10.0
except Exception:
    req_timeout = 10.0
try:
    shutdown_grace = float(os.environ.get("FLUX_LOCAL_UPDATE_SHUTDOWN_GRACE", "2.0"))
    if not math.isfinite(shutdown_grace) or shutdown_grace <= 0 or shutdown_grace > 30:
        shutdown_grace = 2.0
except Exception:
    shutdown_grace = 2.0

class BoundedHandler(http.server.SimpleHTTPRequestHandler):
    timeout = req_timeout
    def setup(self):
        self.request.settimeout(req_timeout)
        super().setup()

handler = functools.partial(BoundedHandler, directory=serve_dir)
class QuietServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True
    block_on_close = False

with QuietServer(("127.0.0.1", 0), handler) as httpd:
    # B15-27, B22-48 & B28-07: Start parent watcher BEFORE any blocking setup or ps query, bound
    # each request socket with a finite timeout on daemon worker threads, recheck handoff_path AFTER
    # observing parent death, and write an atomic ack file once handoff is observed so parent never
    # exits into a race where the watcher mistakes normal handoff completion for parent loss!
    serving = threading.Event()
    def _ack_handoff():
        try:
            tmp_ack = handoff_ack_path + ".tmp"
            pathlib.Path(tmp_ack).write_text("ok\n", encoding="utf-8")
            os.replace(tmp_ack, handoff_ack_path)
        except OSError:
            pass
    def watch_parent():
        while not os.path.exists(handoff_path):
            alive = (os.getppid() == parent_pid)
            if alive:
                try:
                    os.kill(parent_pid, 0)
                except OSError:
                    alive = False
            if not alive:
                # B28-07: Recheck handoff_path AFTER observing parent death in case parent created
                # handoff_path and exited in the window between the loop check and kill(parent, 0)!
                if os.path.exists(handoff_path):
                    _ack_handoff()
                    return
                if serving.is_set():
                    sd_thread = threading.Thread(target=httpd.shutdown, daemon=True)
                    sd_thread.start()
                    sd_thread.join(timeout=shutdown_grace)
                    try:
                        httpd.server_close()
                    except Exception:
                        pass
                    if sd_thread.is_alive():
                        os._exit(0)
                else:
                    os._exit(0)
                return
            time.sleep(0.05)
        _ack_handoff()
    threading.Thread(target=watch_parent, daemon=True).start()
    port = httpd.server_address[1]
    pid = os.getpid()
    def _ps_query_bounded(args, timeout_s=2.0):
        import signal as _sig
        dl = time.monotonic() + timeout_s
        proc = subprocess.Popen(
            [ps_bin, *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            start_new_session=True,
            env=dict(os.environ, LC_ALL="C"),
        )
        pgid = proc.pid
        def _ga():
            try:
                os.killpg(pgid, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return True
        out = ""
        ok = True
        try:
            rem = max(0.0, dl - time.monotonic())
            out, _ = proc.communicate(timeout=rem)
            if proc.returncode != 0 or time.monotonic() > dl:
                ok = False
        except subprocess.TimeoutExpired:
            ok = False
        if ok and _ga():
            rem_nat = max(0.0, dl - time.monotonic())
            nat_dl = time.monotonic() + min(0.05, rem_nat)
            while _ga() and time.monotonic() < nat_dl:
                time.sleep(0.01)
        if not ok or proc.poll() is None or _ga() or time.monotonic() > dl:
            ok = False
            try:
                os.killpg(pgid, _sig.SIGTERM)
            except OSError:
                pass
            td = time.monotonic() + 0.25
            while (proc.poll() is None or _ga()) and time.monotonic() < td:
                time.sleep(0.01)
            if proc.poll() is None or _ga():
                try:
                    os.killpg(pgid, _sig.SIGKILL)
                except OSError:
                    pass
                kd = time.monotonic() + 0.25
                while (proc.poll() is None or _ga()) and time.monotonic() < kd:
                    time.sleep(0.01)
            try:
                proc.communicate(timeout=0.05)
            except Exception:
                pass
            return ""
        return " ".join(out.split())
    try:
        lstart = _ps_query_bounded(["-p", str(pid), "-o", "lstart="], timeout_s=2.0)
    except OSError:
        lstart = ""
    pathlib.Path(pid_path).write_text(str(pid), encoding="utf-8")
    tmp_info = info_path + ".tmp"
    pathlib.Path(tmp_info).write_text(
        json.dumps({"host": "127.0.0.1", "port": port, "pid": pid, "lstart": lstart, "serve_dir": serve_dir}),
        encoding="utf-8",
    )
    os.replace(tmp_info, info_path)
    serving.set()
    httpd.serve_forever()
' "$SERVE_DIR" "$SERVER_INFO" "$SERVER_PID_FILE" "$$" "$HANDOFF_FILE" "$HANDOFF_ACK_FILE" "$LOCAL_PS_BIN" >/dev/null 2>&1 &
HTTP_PID=$!
# Capture child identity with ONE bounded monotonic budget BEFORE waiting for server.json (B8-25, B15-27).
HTTP_LSTART=$(pid_lstart_retry "$HTTP_PID" 800)

PORT=""
for _ in $(seq 1 50); do
    if [ -s "$SERVER_INFO" ]; then
        PORT=$(python3 -c 'import json, pathlib, sys; print(json.loads(pathlib.Path(sys.argv[1]).read_text())["port"])' "$SERVER_INFO")
        if [ -z "$HTTP_LSTART" ]; then
            HTTP_LSTART=$(python3 -c 'import json, pathlib, sys; print(json.loads(pathlib.Path(sys.argv[1]).read_text()).get("lstart", ""))' "$SERVER_INFO")
        fi
        break
    fi
    sleep 0.05
done
if [ -z "$PORT" ]; then
    echo "❌ Failed to start loopback HTTP server for local Sparkle feed." >&2
    exit 1
fi
# B18-11: Repair server.json if the child's own ps lookup failed while parent lookup (or a retry)
# recovered a verified lstart; refuse to hand off a server with an incomplete server.json record!
if [ -z "$HTTP_LSTART" ]; then
    HTTP_LSTART=$(pid_lstart_retry "$HTTP_PID" 800)
fi
if ! python3 - "$SERVER_INFO" "$HTTP_PID" "$PORT" "$HTTP_LSTART" "$SERVE_DIR" <<'PY_VERIFY_SERVER_JSON'
import json, os, pathlib, sys, tempfile

info_path = pathlib.Path(sys.argv[1])
expected_pid = int(sys.argv[2])
expected_port = int(sys.argv[3])
parent_lstart = " ".join(sys.argv[4].split())
expected_serve_dir = sys.argv[5]

data = json.loads(info_path.read_text(encoding="utf-8"))
if int(data.get("pid", -1)) != expected_pid or int(data.get("port", -1)) != expected_port:
    sys.exit("❌ Loopback server.json pid/port disagrees with spawned child.")
if str(data.get("serve_dir", "")) != expected_serve_dir:
    sys.exit("❌ Loopback server.json serve_dir disagrees with workspace.")
recorded_lstart = " ".join(str(data.get("lstart", "")).split())
if not recorded_lstart:
    if not parent_lstart:
        sys.exit("❌ Failed to capture verified process start time (lstart) for loopback HTTP server; refusing incomplete handoff.")
    data["lstart"] = parent_lstart
    fd, tmp = tempfile.mkstemp(prefix=".server-info.", suffix=".tmp", dir=str(info_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(data))
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, info_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    readback = json.loads(info_path.read_text(encoding="utf-8"))
    if readback != data or not " ".join(str(readback.get("lstart", "")).split()):
        sys.exit("❌ Loopback server.json identity repair failed readback verification.")
elif parent_lstart and recorded_lstart != parent_lstart:
    sys.exit(f"❌ Loopback server.json lstart ({recorded_lstart!r}) disagrees with parent lookup ({parent_lstart!r}).")
PY_VERIFY_SERVER_JSON
then
    exit 1
fi
LOCAL_FEED_URL="http://127.0.0.1:${PORT}/appcast.xml"

# Configure new app copy with BOTH ephemeral public key AND loopback SUFeedURL before signing & zipping
# so subsequent update checks after upgrading stay inside the isolated local fixture (B9-28).
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $EPHEMERAL_PUBKEY" "$NEW_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $EPHEMERAL_PUBKEY" "$NEW_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $LOCAL_FEED_URL" "$NEW_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $LOCAL_FEED_URL" "$NEW_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$NEW_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$NEW_APP"

# Package disposable update zip and sign it with the ephemeral Ed25519 key.
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$NEW_APP" "$UPDATE_ZIP"
# Read back archived Info.plist inside UPDATE_ZIP to verify local feed & ephemeral key survived packaging (B9-28),
# AND derive the true minimum macOS version from BOTH Info.plist and Mach-O load commands (B-13)!
ACTUAL_MIN_OS=$(python3 - "$UPDATE_ZIP" "$LOCAL_FEED_URL" "$EPHEMERAL_PUBKEY" "$NEW_APP/Contents/MacOS/FluxMarkdown" <<'PY_VERIFY_NEW'
from __future__ import annotations

import platform, plistlib, re, subprocess, sys, zipfile
from pathlib import Path
zip_path, expected_feed, expected_key, bin_path = sys.argv[1:5]
with zipfile.ZipFile(zip_path) as zf:
    plist_bytes = zf.read("FluxMarkdown-new.app/Contents/Info.plist")
info = plistlib.loads(plist_bytes)
if info.get("SUFeedURL") != expected_feed:
    sys.exit(f"❌ Archived new app SUFeedURL mismatch: {info.get('SUFeedURL')!r} != {expected_feed!r}")
if info.get("SUPublicEDKey") != expected_key:
    sys.exit("❌ Archived new app SUPublicEDKey mismatch")

def parse_ver_tuple(v: object, label: str = "macOS version") -> tuple[int, ...]:
    if not isinstance(v, str):
        sys.exit(f"❌ Invalid {label} (expected string): {v!r}")
    s = v.strip()
    if not re.fullmatch(r"\d+(?:\.\d+)*", s):
        sys.exit(f"❌ Malformed {label} string: {v!r}")
    parts = [int(p) for p in s.split(".")]
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts)

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
try:
    with open(bin_path, "rb") as bf:
        is_macho = bf.read(4) in MACHO_MAGICS
except OSError:
    is_macho = False

candidates: list[str] = []
raw_plist_min = info.get("LSMinimumSystemVersion")
if raw_plist_min is not None:
    parse_ver_tuple(raw_plist_min, "LSMinimumSystemVersion")
    candidates.append(raw_plist_min.strip())

advertised_archs: set[str] = set()
if is_macho:
    lipo = subprocess.run(["/usr/bin/lipo", "-archs", bin_path], capture_output=True, text=True, check=False)
    if lipo.returncode == 0 and lipo.stdout.strip():
        advertised_archs.update(lipo.stdout.strip().split())
    otool = subprocess.run(["/usr/bin/otool", "-l", bin_path], capture_output=True, text=True, check=False)
    macho_versions: list[str] = []
    if otool.returncode == 0:
        lines = otool.stdout.splitlines()
        for idx, line in enumerate(lines):
            if "LC_BUILD_VERSION" in line or "LC_VERSION_MIN_MACOSX" in line:
                for sub in lines[idx + 1: idx + 12]:
                    m = re.search(r'\b(?:minos|version)\s+(\d+(?:\.\d+)*)', sub)
                    if m:
                        macho_versions.append(m.group(1))
                        break
    if not macho_versions:
        sys.exit("❌ Could not determine minimum macOS version from archived Mach-O binary")
    for mv in macho_versions:
        parse_ver_tuple(mv, "Mach-O minimum OS")
    candidates.extend(macho_versions)

host_arch = platform.machine()
relevant_archs = advertised_archs if advertised_archs else {host_arch}
by_arch = info.get("LSMinimumSystemVersionByArchitecture")
if by_arch is not None:
    if not isinstance(by_arch, dict):
        sys.exit(f"❌ LSMinimumSystemVersionByArchitecture must be a dictionary (got {type(by_arch).__name__})")
    for arch_key, arch_min in by_arch.items():
        parse_ver_tuple(arch_min, f"LSMinimumSystemVersionByArchitecture[{arch_key!r}]")
        if arch_key in relevant_archs:
            candidates.append(arch_min.strip())

if not candidates:
    # Minimal non-Mach-O test fixture omitting LSMinimumSystemVersion defaults to the project target.
    candidates.append("11.0")
effective_min = max(candidates, key=lambda s: parse_ver_tuple(s))
print(effective_min)
PY_VERIFY_NEW
)
ln -sf "$UPDATE_ZIP" "$SERVE_DIR/$ZIP_REL_PATH"
UPDATE_SIZE=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$UPDATE_ZIP")
SIG_BIN="$WORK_DIR/update.sig"
"$OPENSSL_BIN" pkeyutl -sign -inkey "$KEY_PRIV" -rawin -in "$UPDATE_ZIP" -out "$SIG_BIN"
UPDATE_SIG=$(python3 -c 'import base64, pathlib, sys; print(base64.b64encode(pathlib.Path(sys.argv[1]).read_bytes()).decode("ascii"))' "$SIG_BIN")
python3 "$SCRIPT_DIR/verify-ed25519.py" "$UPDATE_ZIP" "$UPDATE_SIG" "$EPHEMERAL_PUBKEY"

PUB_DATE=$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")
APPCAST_FEED_URI=$(python3 - "$APPCAST_PATH" "$PORT" "$ZIP_REL_PATH" "$ORIG_VERSION" "$ORIG_BUILD" "$OLD_BUILD" "$PUB_DATE" "$UPDATE_SIG" "$UPDATE_SIZE" "$EPHEMERAL_PUBKEY" "$SCRIPT_DIR/verify-ed25519.py" "$WORK_DIR/fetched-update.zip" "$ACTUAL_MIN_OS" <<'PY'
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

appcast_path = Path(sys.argv[1]).resolve()
port = int(sys.argv[2])
zip_rel_path = sys.argv[3]
orig_version, orig_build, old_build, pub_date, update_sig, update_size, pubkey, verify_script, fetched_zip, actual_min_os = sys.argv[4:14]

def ver_tuple(v: str) -> tuple[int, ...]:
    import re as _re
    s = v.strip()
    if not _re.fullmatch(r"\d+(?:\.\d+)*", s):
        sys.exit(f"❌ Invalid minimumSystemVersion: {v!r}")
    parts = [int(p) for p in s.split(".")]
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts)

base_url = f"http://127.0.0.1:{port}"
encoded_rel = "/".join(urllib.parse.quote(seg, safe="") for seg in zip_rel_path.split("/") if seg)
enclosure_url = f"{base_url}/{encoded_rel}"
feed_url = f"{base_url}/appcast.xml"

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE_NS)

rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "FluxMarkdown (Isolated Local Test)"
item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Version {orig_version}"
ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = orig_build
ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = orig_version
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = actual_min_os
ET.SubElement(item, "pubDate").text = pub_date
ET.SubElement(
    item,
    "enclosure",
    {
        "url": enclosure_url,
        f"{{{SPARKLE_NS}}}edSignature": update_sig,
        "length": update_size,
        "type": "application/octet-stream",
    },
)
ET.SubElement(item, "description").text = "<h2>Isolated Local Update Fixture</h2>"

xml_bytes = ET.tostring(rss, encoding="utf-8", xml_declaration=True)
appcast_path.write_bytes(xml_bytes)

# Validate round-trip HTTP fetch, Sparkle SUAppcastItem invariants (HTTP/HTTPS scheme, version ordering,
# single enclosure, matching length, minimumSystemVersion >= archived build minimum), and Ed25519 signature (P2-07, B-13).
with urllib.request.urlopen(feed_url, timeout=5) as resp:
    fetched_xml = resp.read()
parsed = ET.fromstring(fetched_xml)
items = parsed.findall("./channel/item")
if len(items) != 1:
    sys.exit("❌ Generated local appcast.xml must contain exactly 1 item")
parsed_item = items[0]
declared_min = (parsed_item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion") or "").strip()
if not declared_min or ver_tuple(declared_min) < ver_tuple(actual_min_os):
    sys.exit(f"❌ Appcast minimumSystemVersion ({declared_min!r}) understates archived build minimum ({actual_min_os!r})")
enclosures = parsed_item.findall("enclosure")
if len(enclosures) != 1:
    sys.exit("❌ Generated local appcast.xml must contain exactly 1 enclosure")
enc = enclosures[0]
enc_url = enc.get("url") or ""
parsed_url = urllib.parse.urlsplit(enc_url)
if parsed_url.scheme not in ("http", "https") or parsed_url.hostname != "127.0.0.1" or enc_url != enclosure_url:
    sys.exit(f"❌ Enclosure URL failed Sparkle HTTP/HTTPS loopback validation: {enc_url!r}")
if int(parsed_item.findtext(f"{{{SPARKLE_NS}}}version") or "0") <= int(old_build):
    sys.exit("❌ Candidate build does not exceed old app build")
with urllib.request.urlopen(enc_url, timeout=5) as zresp:
    downloaded = zresp.read()
if len(downloaded) != int(update_size):
    sys.exit("❌ Loopback HTTP server enclosure size mismatch")
fetched_path = Path(fetched_zip)
fetched_path.write_bytes(downloaded)
subprocess.run(
    [sys.executable, verify_script, str(fetched_path), enc.get(f"{{{SPARKLE_NS}}}edSignature") or "", pubkey],
    check=True,
    stdout=subprocess.DEVNULL,
)
fetched_path.unlink(missing_ok=True)
print(feed_url)
PY
)

# If the source bundle includes Sparkle.framework, run an in-process Objective-C check against
# Sparkle's own SUAppcastItem / SUStandardVersionComparator via dlopen (no Headers required) to
# verify item construction, version ordering, and minimumSystemVersion compatibility (including a
# negative control for an incompatible minimumSystemVersion) (P2-07, B5-12).
SPARKLE_BIN="$SOURCE_APP/Contents/Frameworks/Sparkle.framework/Sparkle"
if [ -f "$SPARKLE_BIN" ] && [ -x /usr/bin/clang ]; then
    SPARKLE_PROBE_SRC="$WORK_DIR/sparkle_probe.m"
    SPARKLE_PROBE_BIN="$WORK_DIR/sparkle_probe"
    cat > "$SPARKLE_PROBE_SRC" <<'OBJC'
#import <Foundation/Foundation.h>
#import <dlfcn.h>

@protocol FluxSUAppcastItem <NSObject>
@property (nonatomic, copy, readonly) NSString *versionString;
@property (nonatomic, copy, readonly) NSString *displayVersionString;
@property (nonatomic, copy, readonly, nullable) NSString *minimumSystemVersion;
@property (nonatomic, readonly, nullable) NSURL *fileURL;
- (nullable instancetype)initWithDictionary:(NSDictionary *)dict
                              relativeToURL:(nullable NSURL *)appcastURL
                              failureReason:(NSString * _Nullable __autoreleasing * _Nullable)error;
@end

@protocol FluxSUVersionComparator <NSObject>
+ (id<FluxSUVersionComparator>)defaultComparator;
- (NSComparisonResult)compareVersion:(NSString *)versionA toVersion:(NSString *)versionB;
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 6) return 2;
        if (!dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL)) {
            fprintf(stderr, "Failed to load Sparkle.framework: %s\n", dlerror());
            return 1;
        }
        Class itemCls = NSClassFromString(@"SUAppcastItem");
        Class cmpCls = NSClassFromString(@"SUStandardVersionComparator");
        if (!itemCls || !cmpCls) {
            fprintf(stderr, "Missing SUAppcastItem or SUStandardVersionComparator in Sparkle.framework\n");
            return 1;
        }
        NSString *feedURLStr = [NSString stringWithUTF8String:argv[2]];
        NSString *oldBuild = [NSString stringWithUTF8String:argv[3]];
        NSString *expectedVersion = [NSString stringWithUTF8String:argv[4]];
        NSString *requiredBuildMinOS = [NSString stringWithUTF8String:argv[5]];
        NSData *xmlData = [NSData dataWithContentsOfURL:[NSURL URLWithString:feedURLStr]];
        if (!xmlData) { fprintf(stderr, "Failed to fetch loopback appcast\n"); return 1; }
        NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:xmlData options:0 error:nil];
        NSArray<NSXMLElement *> *items = [doc nodesForXPath:@"/rss/channel/item" error:nil];
        if (items.count != 1) { fprintf(stderr, "Expected 1 item\n"); return 1; }
        NSXMLElement *item = items[0];
        NSXMLElement *enc = [[item elementsForName:@"enclosure"] firstObject];
        NSString *encURLStr = [[enc attributeForName:@"url"] stringValue];
        NSString *verStr = [[[item elementsForName:@"sparkle:version"] firstObject] stringValue];
        NSString *shortVer = [[[item elementsForName:@"sparkle:shortVersionString"] firstObject] stringValue];
        NSString *minSysVer = [[[item elementsForName:@"sparkle:minimumSystemVersion"] firstObject] stringValue];
        NSString *edSig = [[enc attributeForName:@"sparkle:edSignature"] stringValue];
        NSString *length = [[enc attributeForName:@"length"] stringValue];
        NSMutableDictionary *dict = [@{
            @"title": [[[item elementsForName:@"title"] firstObject] stringValue] ?: @"",
            @"sparkle:version": verStr ?: @"",
            @"sparkle:shortVersionString": shortVer ?: @"",
            @"enclosure": @{
                @"url": encURLStr ?: @"",
                @"sparkle:edSignature": edSig ?: @"",
                @"length": length ?: @"",
                @"type": @"application/octet-stream",
            },
        } mutableCopy];
        if (minSysVer.length > 0) {
            dict[@"sparkle:minimumSystemVersion"] = minSysVer;
        }
        NSString *errMsg = nil;
        id<FluxSUAppcastItem> parsed = [[itemCls alloc] initWithDictionary:dict
                                                             relativeToURL:[NSURL URLWithString:feedURLStr]
                                                             failureReason:&errMsg];
        if (!parsed || !parsed.fileURL) {
            fprintf(stderr, "Sparkle SUAppcastItem rejected local feed: %s\n", [errMsg UTF8String]);
            return 1;
        }
        if (![parsed.displayVersionString isEqualToString:expectedVersion]) {
            fprintf(stderr, "Sparkle displayVersionString mismatch: %s\n", [parsed.displayVersionString UTF8String]);
            return 1;
        }
        id<FluxSUVersionComparator> cmp = [(id)cmpCls defaultComparator];
        if ([cmp compareVersion:oldBuild toVersion:parsed.versionString] != NSOrderedAscending) {
            fprintf(stderr, "Sparkle did not consider candidate newer than old build\n");
            return 1;
        }
        NSOperatingSystemVersion osVer = [[NSProcessInfo processInfo] operatingSystemVersion];
        NSString *currentOS = [NSString stringWithFormat:@"%ld.%ld.%ld",
            (long)osVer.majorVersion, (long)osVer.minorVersion, (long)osVer.patchVersion];
        if (minSysVer.length > 0) {
            if (![parsed.minimumSystemVersion isEqualToString:minSysVer]) {
                fprintf(stderr, "Sparkle minimumSystemVersion mismatch: %s\n", [parsed.minimumSystemVersion UTF8String]);
                return 1;
            }
            if ([cmp compareVersion:parsed.minimumSystemVersion toVersion:requiredBuildMinOS] == NSOrderedAscending) {
                fprintf(stderr, "Appcast minimumSystemVersion %s understates archived build minimum %s\n",
                    [parsed.minimumSystemVersion UTF8String], [requiredBuildMinOS UTF8String]);
                return 1;
            }
            if ([cmp compareVersion:parsed.minimumSystemVersion toVersion:currentOS] == NSOrderedDescending) {
                fprintf(stderr, "Candidate minimumSystemVersion %s exceeds current macOS %s\n",
                    [parsed.minimumSystemVersion UTF8String], [currentOS UTF8String]);
                return 1;
            }
        } else {
            fprintf(stderr, "Missing sparkle:minimumSystemVersion in local appcast\n");
            return 1;
        }
        // Negative control: an item requiring macOS 99.0 must be detected as incompatible with current macOS (B5-12).
        NSMutableDictionary *incompatDict = [dict mutableCopy];
        incompatDict[@"sparkle:minimumSystemVersion"] = @"99.0";
        NSString *incompatErr = nil;
        id<FluxSUAppcastItem> incompatItem = [[itemCls alloc] initWithDictionary:incompatDict
                                                                   relativeToURL:[NSURL URLWithString:feedURLStr]
                                                                   failureReason:&incompatErr];
        if (!incompatItem || ![incompatItem.minimumSystemVersion isEqualToString:@"99.0"] ||
            [cmp compareVersion:incompatItem.minimumSystemVersion toVersion:currentOS] != NSOrderedDescending) {
            fprintf(stderr, "Negative control failed: minimumSystemVersion=99.0 was not rejected as incompatible\n");
            return 1;
        }
        return 0;
    }
}
OBJC
    /usr/bin/clang -fobjc-arc -framework Foundation "$SPARKLE_PROBE_SRC" -o "$SPARKLE_PROBE_BIN"
    "$SPARKLE_PROBE_BIN" "$SPARKLE_BIN" "$APPCAST_FEED_URI" "$OLD_BUILD" "$ORIG_VERSION" "$ACTUAL_MIN_OS"
    echo "✅ Sparkle.framework SUAppcastItem constructed item & SUStandardVersionComparator verified v$ORIG_VERSION ordering + minimumSystemVersion compatibility (live Sparkle UI upgrade not executed)"
    rm -f "$SPARKLE_PROBE_SRC" "$SPARKLE_PROBE_BIN"
fi

# Configure disposable old app copy with lower version, ephemeral key, and loopback HTTP feed URL, then re-sign ad-hoc.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $OLD_VERSION" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $OLD_BUILD" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $EPHEMERAL_PUBKEY" "$OLD_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $EPHEMERAL_PUBKEY" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $APPCAST_FEED_URI" "$OLD_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $APPCAST_FEED_URI" "$OLD_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$OLD_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$OLD_APP"
python3 - "$OLD_APP/Contents/Info.plist" "$APPCAST_FEED_URI" "$EPHEMERAL_PUBKEY" <<'PY_VERIFY_OLD'
import pathlib, plistlib, sys
plist_path, expected_feed, expected_key = sys.argv[1:4]
info = plistlib.loads(pathlib.Path(plist_path).read_bytes())
if info.get("SUFeedURL") != expected_feed:
    sys.exit(f"❌ Old app SUFeedURL mismatch: {info.get('SUFeedURL')!r} != {expected_feed!r}")
if info.get("SUPublicEDKey") != expected_key:
    sys.exit("❌ Old app SUPublicEDKey mismatch")
PY_VERIFY_OLD

if [ "${FLUX_LOCAL_UPDATE_STOP_SERVER:-0}" = "1" ]; then
    stop_owned_http_server
else
    # Generate identity-checked cleanup helper BEFORE releasing server parent-liveness guard (B7-26, B8-25, B9-27, B10-31).
    # Use a single-quoted heredoc locating server.json relative to stop-server.sh at runtime so TMPDIR
    # paths containing `$VAR` or shell metacharacters are never re-expanded under `set -u`.
    cat > "$WORK_DIR/stop-server.sh" <<'STOP_EOF'
#!/bin/bash
set -euo pipefail
export LC_ALL=C
STOP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 - "$STOP_SCRIPT_DIR/server.json" <<'PY'
import errno, json, os, pathlib, signal, subprocess, sys, time

info = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding='utf-8'))
pid = int(info['pid'])
expected_lstart = ' '.join(str(info.get('lstart', '')).split())
expected_serve_dir = str(info.get('serve_dir', '')).strip()
ps_bin = os.environ.get('FLUX_STOP_SERVER_PS_BIN', '/bin/ps')

def is_pid_absent(target_pid):
    try:
        os.kill(target_pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False

def _run_ps_group_bounded(args, deadline_ts):
    rem = deadline_ts - time.monotonic()
    if rem <= 0:
        raise subprocess.TimeoutExpired([ps_bin, *args], 0)
    proc = subprocess.Popen(
        [ps_bin, *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        start_new_session=True,
    )
    pgid = proc.pid
    def _grp_alive():
        try:
            os.killpg(pgid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
    out = ''
    failed = False
    try:
        out, _ = proc.communicate(timeout=max(0.0, deadline_ts - time.monotonic()))
        if proc.returncode != 0 or time.monotonic() > deadline_ts:
            failed = True
    except subprocess.TimeoutExpired:
        failed = True
    if not failed and _grp_alive():
        rem_nat = max(0.0, deadline_ts - time.monotonic())
        nat_dl = time.monotonic() + min(0.05, rem_nat)
        while _grp_alive() and time.monotonic() < nat_dl:
            time.sleep(0.01)
    if failed or proc.poll() is None or _grp_alive() or time.monotonic() > deadline_ts:
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            pass
        td = time.monotonic() + 0.25
        while (proc.poll() is None or _grp_alive()) and time.monotonic() < td:
            time.sleep(0.01)
        if proc.poll() is None or _grp_alive():
            try:
                os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            kd = time.monotonic() + 0.25
            while (proc.poll() is None or _grp_alive()) and time.monotonic() < kd:
                time.sleep(0.01)
        try:
            proc.communicate(timeout=0.05)
        except Exception:
            pass
        raise subprocess.TimeoutExpired([ps_bin, *args], 0)
    return out

def query_identity(target_pid, deadline_ts):
    lstart_out = _run_ps_group_bounded(['-p', str(target_pid), '-o', 'lstart='], deadline_ts)
    args_out = _run_ps_group_bounded(['-p', str(target_pid), '-o', 'args='], deadline_ts)
    if time.monotonic() > deadline_ts:
        raise subprocess.TimeoutExpired([ps_bin], 0)
    return ' '.join(lstart_out.split()), args_out

if is_pid_absent(pid):
    sys.exit(0)

if not expected_lstart or not expected_serve_dir:
    sys.stderr.write(f'Refusing to stop server pid={pid}: incomplete identity record; retaining workspace.\n')
    sys.exit(1)

stop_budget = float(os.environ.get('FLUX_STOP_SERVER_TIMEOUT_SEC', '5.0'))
# B19-25: Share ONE finite monotonic deadline across initial identity query, SIGTERM, and polling!
deadline = time.monotonic() + stop_budget
try:
    cur_lstart, cur_cmd = query_identity(pid, deadline)
except (OSError, subprocess.SubprocessError):
    if is_pid_absent(pid):
        sys.exit(0)
    sys.stderr.write(f'Refusing to stop server pid={pid}: failed to query process identity within budget; retaining workspace.\n')
    sys.exit(1)

if cur_lstart != expected_lstart or 'SimpleHTTPRequestHandler' not in cur_cmd or expected_serve_dir not in cur_cmd:
    if is_pid_absent(pid):
        sys.exit(0)
    sys.stderr.write(f'Refusing to stop pid={pid}: process identity does not match recorded local update server; retaining workspace.\n')
    sys.exit(1)

try:
    os.kill(pid, signal.SIGTERM)
except ProcessLookupError:
    sys.exit(0)

while time.monotonic() < deadline:
    if is_pid_absent(pid):
        sys.exit(0)
    rem = deadline - time.monotonic()
    if rem <= 0:
        break
    try:
        poll_lstart, _ = query_identity(pid, deadline)
        if time.monotonic() <= deadline and poll_lstart and poll_lstart != expected_lstart:
            # Original process exited and PID was reused within the budget.
            sys.exit(0)
    except (OSError, subprocess.SubprocessError):
        if is_pid_absent(pid) and time.monotonic() <= deadline:
            sys.exit(0)
    sleep_s = min(0.1, max(0.0, deadline - time.monotonic()))
    if sleep_s > 0:
        time.sleep(sleep_s)

sys.stderr.write(f'Local update server pid={pid} did not exit within {stop_budget:g}s after SIGTERM; retaining workspace.\n')
sys.exit(1)
PY
STOP_EOF
    chmod 700 "$WORK_DIR/stop-server.sh"
    # B18-11: Re-verify complete server.json identity and live child match BEFORE creating handoff marker!
    FINAL_LSTART=$(pid_lstart_retry "$HTTP_PID" 800)
    if ! python3 - "$SERVER_INFO" "$HTTP_PID" "$FINAL_LSTART" "$SERVE_DIR" <<'PY_PRE_HANDOFF'
import json, pathlib, sys
info = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
expected_pid = int(sys.argv[2])
live_lstart = " ".join(sys.argv[3].split())
expected_serve_dir = sys.argv[4]
rec_lstart = " ".join(str(info.get("lstart", "")).split())
if (
    int(info.get("pid", -1)) != expected_pid
    or str(info.get("serve_dir", "")) != expected_serve_dir
    or not rec_lstart
    or not live_lstart
    or rec_lstart != live_lstart
):
    sys.exit("❌ Refusing server handoff: server.json identity incomplete or live process changed.")
PY_PRE_HANDOFF
    then
        exit 1
    fi
    : > "$HANDOFF_FILE"
    # B28-07: Wait boundedly for the server watcher to acknowledge handoff BEFORE reporting success
    # and exiting so the server can never misclassify normal parent exit as abandonment!
    HANDOFF_ACK_OK=0
    for _ in $(seq 1 40); do
        if [ -f "$HANDOFF_ACK_FILE" ]; then
            HANDOFF_ACK_OK=1
            break
        fi
        if ! kill -0 "$HTTP_PID" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    if [ "$HANDOFF_ACK_OK" -ne 1 ] || ! kill -0 "$HTTP_PID" 2>/dev/null; then
        echo "❌ Loopback HTTP server did not confirm handoff or exited before completion." >&2
        exit 1
    fi
fi

SUCCESS=1
echo "✅ Isolated local update fixture prepared (zero mutations to repo or /Applications)."
echo "⚠️  ACCOUNT ISOLATION WARNING (B7-36): The prepared bundle keeps CFBundleIdentifier=com.xykong.Markdown."
echo "   Preparing it is read-only, but LAUNCHING it shares user defaults, Sparkle caches, and launchd jobs"
echo "   with the installed app. Only launch it in a dedicated test macOS user account or snapshot VM."
echo ""
echo "   Disposable old app: $OLD_APP (v$OLD_VERSION, build $OLD_BUILD)"
echo "   Signed update zip:  $UPDATE_ZIP (v$ORIG_VERSION, build $ORIG_BUILD, $UPDATE_SIZE bytes)"
echo "   Local appcast:      $APPCAST_PATH"
echo "   Loopback feed URL:  $APPCAST_FEED_URI"
if [ -n "$HTTP_PID" ]; then
    echo "   Loopback server PID: $HTTP_PID (start: $HTTP_LSTART)"
else
    echo "   Loopback server:    stopped (FLUX_LOCAL_UPDATE_STOP_SERVER=1; feed URL is not serving)"
fi
echo ""
OLD_APP_QUOTED=$(printf '%q' "$OLD_APP")
WORK_DIR_QUOTED=$(printf '%q' "$WORK_DIR")
SERVE_DIR_QUOTED=$(printf '%q' "$SERVE_DIR")
SOURCE_APP_QUOTED=$(printf '%q' "$SOURCE_APP")
STOP_HELPER_QUOTED=$(printf '%q' "$WORK_DIR/stop-server.sh")
if [ -n "$HTTP_PID" ]; then
    echo "🧪 To run manually (inside an isolated test account / VM only):"
    echo "   open $OLD_APP_QUOTED"
    echo ""
    echo "🗑️  Cleanup when finished:"
    echo "   $STOP_HELPER_QUOTED && rm -rf $WORK_DIR_QUOTED"
else
    echo "ℹ️  Saved fixture artifacts remain in $WORK_DIR_QUOTED, but the loopback HTTP server on port $PORT was stopped."
    echo "   Do not launch the saved app while the feed is stopped; Sparkle cannot fetch $APPCAST_FEED_URI."
    echo "   To restart the same feed on port $PORT before manual testing (inside an isolated test account / VM only):"
    echo "   python3 -m http.server $PORT --bind 127.0.0.1 --directory $SERVE_DIR_QUOTED"
    echo "   Or regenerate a live fixture with the server left running:"
    echo "   ./scripts/test-update-locally.sh $SOURCE_APP_QUOTED"
    echo ""
    echo "🗑️  Cleanup when finished:"
    echo "   rm -rf $WORK_DIR_QUOTED"
fi
