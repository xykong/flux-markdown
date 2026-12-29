#!/bin/bash
# Disposable bundles/preferences only; never mutates the user's recent list.
set -euo pipefail
cd "$(dirname "$0")/.."

# R46 F-34: Validate probe timeout up front and supervise EVERY probe invocation in an owned
# process group with bounded monotonic deadline + full TERM -> KILL group drain BEFORE removing
# disposable preference domains or the temporary work directory.
PROBE_TIMEOUT="${FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS:-15}"
python3 - "$PROBE_TIMEOUT" <<'PY_VAL_TO'
import math, sys
raw = sys.argv[1].strip()
try:
    v = float(raw)
except ValueError:
    sys.exit(f"FAIL invalid FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS: {raw!r}")
if not math.isfinite(v) or v <= 0.0 or v > 120.0:
    sys.exit(f"FAIL FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS must be finite in (0, 120], got {raw!r}")
PY_VAL_TO

WORK=$(umask 077 && mktemp -d)
ID="com.xykong.history-test.$(uuidgen | tr '[:upper:]' '[:lower:]')"
PROBE_UNRESOLVED=0
PROBE_OWNERSHIP_UNCONFIRMED=0
cleanup() {
  if [ "$PROBE_UNRESOLVED" -eq 0 ] && [ "$PROBE_OWNERSHIP_UNCONFIRMED" -eq 0 ]; then
    defaults delete "$ID" 2>/dev/null || true
    defaults delete "$ID.system" 2>/dev/null || true
    # R47 F-03: Remove only this run's disposable per-bundle-ID sharedfilelist artifacts so
    # repeated CI/local runs leave zero orphaned com.xykong.history-test.*.sfl* entries behind.
    local sfl_dir="$HOME/Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments"
    if [ -d "$sfl_dir" ] && [[ "$ID" == com.xykong.history-test.* ]]; then
      rm -f "$sfl_dir/$ID".sfl* "$sfl_dir/$ID.system".sfl* 2>/dev/null || true
    fi
    rm -rf "$WORK"
  else
    echo "WARN: recent-document probe left unresolved or unconfirmed process group; preserving $WORK and test domains ($ID, $ID.system)." >&2
  fi
}
trap cleanup EXIT
APP="$WORK/HistoryProbe.app"
mkdir -p "$APP/Contents/MacOS"
if [ -n "${FLUX_RECENT_DOC_PROBE_BIN:-}" ]; then
  cp "$FLUX_RECENT_DOC_PROBE_BIN" "$APP/Contents/MacOS/HistoryProbe"
  chmod 0755 "$APP/Contents/MacOS/HistoryProbe"
else
  swiftc Sources/Shared/RecentDocumentHistory.swift Tests/RecentDocumentIntegration/main.swift -o "$APP/Contents/MacOS/HistoryProbe"
fi
touch "$WORK/sample.md"
write_info() {
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>$1</string><key>CFBundleExecutable</key><string>HistoryProbe</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>$2</string></dict></plist>
PLIST
codesign --force --sign - "$APP" 2>/dev/null
}
run_probe_bounded() {
  local out_file="$1"; shift
  local -a mode_args=()
  if [ "${FLUX_RECENT_DOC_LIVE_SYSTEM:-0}" = "1" ]; then
    mode_args=(--live-system)
  else
    mode_args=(--mock-system-store "$WORK/mock-system-recents.json")
  fi
  local quiesced_marker="$WORK/.probe-quiesced"
  rm -f "$quiesced_marker"
  # R48 F-02: Mark probe process-group ownership active BEFORE launch and clear ONLY after
  # the supervisor affirmatively confirms the launched process group is completely quiesced.
  PROBE_OWNERSHIP_UNCONFIRMED=1
  local rc=0
  python3 - "$PROBE_TIMEOUT" "$out_file" "$quiesced_marker" "$APP/Contents/MacOS/HistoryProbe" "${mode_args[@]}" "$@" <<'PY_SUP_PROBE' || rc=$?
import os, signal, subprocess, sys, time

timeout_s = float(sys.argv[1])
out_path = sys.argv[2]
quiesced_marker = sys.argv[3]
cmd = sys.argv[4:]

class _SupervisorInterrupted(BaseException):
    def __init__(self, signum: int):
        super().__init__(f"interrupted by signal {signum}")
        self.signum = signum

# R59 B-F10: Latch incoming termination signals during Popen launch and PGID binding so a signal
# arriving right after child creation or during the post-exit group drain ALWAYS reaps the
# process group inside one unified cleanup scope!
pending_signals: list[int] = []
raise_on_signal = [False]

def _on_signal(signum, _frame):
    pending_signals.append(signum)
    if raise_on_signal[0]:
        raise _SupervisorInterrupted(signum)

for _sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    try:
        signal.signal(_sig, _on_signal)
    except (OSError, ValueError):
        pass

def group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False

def reap_group(proc: subprocess.Popen, pgid: int) -> bool:
    # Temporarily ignore repeat SIGINT/SIGTERM/SIGHUP while driving bounded TERM -> KILL reap
    # so a second signal cannot abort group cleanup mid-flight.
    for _sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        try:
            signal.signal(_sig, signal.SIG_IGN)
        except (OSError, ValueError):
            pass
    for sig, wait_s in ((signal.SIGTERM, 1.5), (signal.SIGKILL, 2.0)):
        try:
            os.killpg(pgid, sig)
        except OSError:
            pass
        dl = time.monotonic() + wait_s
        while time.monotonic() < dl and (proc.poll() is None or group_alive(pgid)):
            time.sleep(0.02)
        if proc.poll() is not None and not group_alive(pgid):
            return True
    return proc.poll() is not None and not group_alive(pgid)

def mark_quiesced() -> None:
    try:
        with open(quiesced_marker, "w", encoding="utf-8") as fh:
            fh.write("quiesced\n")
    except OSError:
        pass

env = dict(os.environ)
env["FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS"] = str(timeout_s)
deadline = time.monotonic() + timeout_s
if pending_signals:
    mark_quiesced()
    raise SystemExit(128 + pending_signals[0])

proc = subprocess.Popen(
    cmd,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
    env=env,
    start_new_session=True,
)
pgid = proc.pid
out = ""
err = ""
try:
    if pending_signals:
        raise _SupervisorInterrupted(pending_signals[0])
    raise_on_signal[0] = True
    rem = max(0.01, deadline - time.monotonic())
    out, err = proc.communicate(timeout=rem)
    if group_alive(pgid):
        grace_end = min(deadline, time.monotonic() + 0.15)
        while group_alive(pgid) and time.monotonic() < grace_end:
            if pending_signals:
                raise _SupervisorInterrupted(pending_signals[0])
            time.sleep(0.02)
        if group_alive(pgid):
            raise_on_signal[0] = False
            quiesced = reap_group(proc, pgid)
            if err:
                sys.stderr.write(err)
            sys.stderr.write(f"FAIL recent-document probe left lingering process group (quiesced={quiesced})\n")
            if quiesced:
                mark_quiesced()
                raise SystemExit(124 if time.monotonic() >= deadline else 126)
            raise SystemExit(125)
except subprocess.TimeoutExpired:
    raise_on_signal[0] = False
    quiesced = reap_group(proc, pgid)
    try:
        _, err = proc.communicate(timeout=0.3) if quiesced else ("", "")
    except subprocess.TimeoutExpired:
        err = ""
    if err:
        sys.stderr.write(err)
    sys.stderr.write(f"FAIL recent-document probe timed out after {timeout_s}s (quiesced={quiesced})\n")
    if quiesced:
        mark_quiesced()
        raise SystemExit(124)
    raise SystemExit(125)
except (KeyboardInterrupt, _SupervisorInterrupted) as exc:
    raise_on_signal[0] = False
    signum = exc.signum if isinstance(exc, _SupervisorInterrupted) else signal.SIGINT
    quiesced = reap_group(proc, pgid)
    sys.stderr.write(f"FAIL recent-document probe interrupted by signal {signum} (quiesced={quiesced})\n")
    if quiesced:
        mark_quiesced()
        raise SystemExit(128 + signum)
    raise SystemExit(125)
except BaseException:
    raise_on_signal[0] = False
    if proc.poll() is None or group_alive(pgid):
        quiesced = reap_group(proc, pgid)
        if quiesced:
            mark_quiesced()
    raise
finally:
    raise_on_signal[0] = False

if proc.poll() is not None and not group_alive(pgid):
    mark_quiesced()

if time.monotonic() > deadline:
    if err:
        sys.stderr.write(err)
    sys.stderr.write(f"FAIL recent-document probe exceeded deadline ({timeout_s}s) during group drain\n")
    raise SystemExit(124)

if err:
    sys.stderr.write(err)
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(out or "")
raise SystemExit(proc.returncode)
PY_SUP_PROBE
  if [ "$rc" -ne 125 ] && [ -f "$quiesced_marker" ]; then
    PROBE_OWNERSHIP_UNCONFIRMED=0
  else
    PROBE_UNRESOLVED=1
  fi
  return "$rc"
}
check() {
 local expected="$1"; shift
 local out_file="$WORK/probe.out"
 local rc=0
 rm -f "$out_file"
 run_probe_bounded "$out_file" "$@" || rc=$?
 if [ "$rc" -ne 0 ]; then
   echo "FAIL probe exited rc=$rc expected=$expected" >&2
   exit "$rc"
 fi
 local result
 result=$(tr -d '\r\n' < "$out_file")
 [[ "$result" == "recent-count=$expected" ]] || { echo "FAIL expected=$expected actual=$result"; exit 1; }
}
BACKEND_LABEL="mock"
if [ "${FLUX_RECENT_DOC_LIVE_SYSTEM:-0}" = "1" ]; then
  BACKEND_LABEL="live"
fi
write_info "$ID.system" 1
check 1 --system-only --add "$WORK/sample.md"
check 1 --system-only
write_info "$ID.system" 2
check 0 --system-only
if [ "$BACKEND_LABEL" = "live" ]; then
  echo 'PASS [backend=live] reproduced system history loss after signing identity change'
else
  echo 'PASS [backend=mock] simulated system history loss via mock store after signing identity change'
fi
write_info "$ID" 1
check 1 --system-only --add "$WORK/sample.md"
check 1 # migrate existing system history
write_info "$ID" 2
check 1
rm "$WORK/sample.md"
check 1 # disconnected/missing files must remain
check 0 --clear
write_info "$ID" 3
check 0
echo "PASS [backend=$BACKEND_LABEL] migration, changed identity, unavailable file and explicit clear"
