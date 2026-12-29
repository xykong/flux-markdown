#!/usr/bin/env bash
# Layer 3: QuickLook System-Level Thumbnail Benchmark
#
# Measures end-to-end QuickLook thumbnail generation time using `qlmanage -t`.
# Note: `qlmanage -t` exercises macOS QuickLook thumbnailing rather than full
# interactive QLPreviewingController rendering; for real WKWebView preview
# rendering latency, use Layer 2 (RenderBenchmarkTests) or
# `benchmark/quicklook-load/compare.py`.
#
# Higher variance than JS/Swift layers due to system scheduling; run on idle machine.
#
# Usage:
#   ./ql-bench.sh [--iterations N] [--warmup N] [--cold-iterations N] [--cold-warmup N] [--fixture PATTERN]
#   ./ql-bench.sh --iterations 10 --warmup 3 --cold-iterations 3 --cold-warmup 3
#   ./ql-bench.sh --fixture 03-medium-code

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURES_DIR="$(dirname "$SCRIPT_DIR")/fixtures"
RESULTS_DIR="${FLUX_QL_BENCH_RESULTS_DIR:-$(dirname "$SCRIPT_DIR")/results}"
QLMANAGE_BIN="${FLUX_QLMANAGE_BIN:-qlmanage}"
QL_SAMPLE_TIMEOUT="${FLUX_QL_BENCH_TIMEOUT_SECONDS:-30}"
QL_RESET_SLEEP="${FLUX_QL_RESET_SLEEP_SECONDS:-0.5}"
TEMP_DIR=""
THUMBNAIL_SIZE=800

WARMUP_RUNS=3
BENCH_RUNS=10
COLD_WARMUP_RUNS=3
COLD_BENCH_RUNS=""
FIXTURE_FILTER=""

parse_args() {
    local seen_iterations=0
    local seen_warmup=0
    local seen_cold_iterations=0
    local seen_cold_warmup=0
    local seen_fixture=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --iterations)
                if [[ $# -lt 2 ]] || [[ "$2" == --* ]]; then
                    echo "ERROR: Missing value for --iterations" >&2
                    exit 2
                fi
                if (( seen_iterations )); then
                    echo "ERROR: Duplicate option --iterations" >&2
                    exit 2
                fi
                seen_iterations=1
                BENCH_RUNS="$2"
                shift 2
                ;;
            --warmup)
                if [[ $# -lt 2 ]] || [[ "$2" == --* ]]; then
                    echo "ERROR: Missing value for --warmup" >&2
                    exit 2
                fi
                if (( seen_warmup )); then
                    echo "ERROR: Duplicate option --warmup" >&2
                    exit 2
                fi
                seen_warmup=1
                WARMUP_RUNS="$2"
                shift 2
                ;;
            --cold-iterations)
                if [[ $# -lt 2 ]] || [[ "$2" == --* ]]; then
                    echo "ERROR: Missing value for --cold-iterations" >&2
                    exit 2
                fi
                if (( seen_cold_iterations )); then
                    echo "ERROR: Duplicate option --cold-iterations" >&2
                    exit 2
                fi
                seen_cold_iterations=1
                COLD_BENCH_RUNS="$2"
                shift 2
                ;;
            --cold-warmup)
                if [[ $# -lt 2 ]] || [[ "$2" == --* ]]; then
                    echo "ERROR: Missing value for --cold-warmup" >&2
                    exit 2
                fi
                if (( seen_cold_warmup )); then
                    echo "ERROR: Duplicate option --cold-warmup" >&2
                    exit 2
                fi
                seen_cold_warmup=1
                COLD_WARMUP_RUNS="$2"
                shift 2
                ;;
            --fixture)
                if [[ $# -lt 2 ]] || [[ "$2" == -* ]]; then
                    echo "ERROR: Invalid or missing value for --fixture" >&2
                    exit 2
                fi
                if (( seen_fixture )); then
                    echo "ERROR: Duplicate option --fixture" >&2
                    exit 2
                fi
                seen_fixture=1
                FIXTURE_FILTER="$2"
                shift 2
                ;;
            --fixture=*)
                if (( seen_fixture )); then
                    echo "ERROR: Duplicate option --fixture" >&2
                    exit 2
                fi
                seen_fixture=1
                FIXTURE_FILTER="${1#--fixture=}"
                shift
                ;;
            *) echo "Unknown arg: $1" >&2; exit 2 ;;
        esac
    done
    if (( seen_fixture )); then
        local trimmed_fixture="$FIXTURE_FILTER"
        trimmed_fixture="${trimmed_fixture#"${trimmed_fixture%%[![:space:]]*}"}"
        trimmed_fixture="${trimmed_fixture%"${trimmed_fixture##*[![:space:]]}"}"
        if [[ -z "$trimmed_fixture" || "$trimmed_fixture" == -* ]]; then
            echo "ERROR: Invalid --fixture: expected a non-empty fixture name or substring (got '$FIXTURE_FILTER')" >&2
            exit 2
        fi
        FIXTURE_FILTER="$trimmed_fixture"
    fi
}

parse_args "$@"

if ! [[ "$WARMUP_RUNS" =~ ^[0-9]{1,6}$ ]]; then
    echo "ERROR: --warmup must be a non-negative integer (got '$WARMUP_RUNS')" >&2
    exit 1
fi
# B33-40: Normalize validated decimal counts via base-10 arithmetic so zero-padded values like
# 010 or 08 never get interpreted as octal or trigger arithmetic syntax errors in Bash loops!
WARMUP_RUNS=$((10#$WARMUP_RUNS))
if ! [[ "$BENCH_RUNS" =~ ^[0-9]{1,6}$ ]] || (( 10#$BENCH_RUNS < 1 )); then
    echo "ERROR: --iterations must be a positive integer >= 1 (got '$BENCH_RUNS')" >&2
    exit 1
fi
BENCH_RUNS=$((10#$BENCH_RUNS))
if ! [[ "$COLD_WARMUP_RUNS" =~ ^[0-9]{1,6}$ ]]; then
    echo "ERROR: --cold-warmup must be a non-negative integer (got '$COLD_WARMUP_RUNS')" >&2
    exit 1
fi
COLD_WARMUP_RUNS=$((10#$COLD_WARMUP_RUNS))
if [[ -z "$COLD_BENCH_RUNS" ]]; then
    COLD_BENCH_RUNS="$BENCH_RUNS"
else
    if ! [[ "$COLD_BENCH_RUNS" =~ ^[0-9]{1,6}$ ]] || (( 10#$COLD_BENCH_RUNS < 1 )); then
        echo "ERROR: --cold-iterations must be a positive integer >= 1 (got '$COLD_BENCH_RUNS')" >&2
        exit 1
    fi
    COLD_BENCH_RUNS=$((10#$COLD_BENCH_RUNS))
fi

# ─── Dependencies ─────────────────────────────────────────────────────────────
command -v "$QLMANAGE_BIN" &>/dev/null || { echo "ERROR: qlmanage not found ($QLMANAGE_BIN)" >&2; exit 1; }
command -v python3         &>/dev/null || { echo "ERROR: python3 not found" >&2; exit 1; }
command -v bc              &>/dev/null || { echo "ERROR: bc not found" >&2; exit 1; }

# R46 F-31: Reject non-finite or non-positive timeout (and invalid reset sleep) BEFORE creating
# directories or invoking any QuickLook cache reset!
python3 - "$QL_SAMPLE_TIMEOUT" "$QL_RESET_SLEEP" <<'PY_VAL_BENCH_CFG'
import math, sys
raw_to, raw_sl = sys.argv[1].strip(), sys.argv[2].strip()
try:
    to_val = float(raw_to)
except ValueError:
    sys.exit(f"ERROR: FLUX_QL_BENCH_TIMEOUT_SECONDS must be a finite positive number (got {raw_to!r})")
if not math.isfinite(to_val) or to_val <= 0.0 or to_val > 3600.0:
    sys.exit(f"ERROR: FLUX_QL_BENCH_TIMEOUT_SECONDS must be finite in (0, 3600] (got {raw_to!r})")
try:
    sl_val = float(raw_sl)
except ValueError:
    sys.exit(f"ERROR: FLUX_QL_RESET_SLEEP_SECONDS must be a finite non-negative number (got {raw_sl!r})")
if not math.isfinite(sl_val) or sl_val < 0.0 or sl_val > 60.0:
    sys.exit(f"ERROR: FLUX_QL_RESET_SLEEP_SECONDS must be finite in [0, 60] (got {raw_sl!r})")
PY_VAL_BENCH_CFG

# B31-35, B32-26 & B33-09: Create an exclusive private temporary directory via mktemp -d, install
# cleanup ONLY after creation succeeds, and require POSITIVE group-drain evidence for every
# launched qlmanage step before removing TEMP_DIR (preserving TEMP_DIR independently of marker
# writes whenever ownership is unresolved or interrupted before drain confirmation!).
mkdir -p "$RESULTS_DIR"
TEMP_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/ql-bench.XXXXXX")
UNRESOLVED_QL_GROUP_MARKER="$TEMP_DIR/.unresolved-ql-group"
STEP_DRAINED_RECEIPT="$TEMP_DIR/.step-drained"
QL_ACTIVE_STEP_IN_FLIGHT=0
QL_ANY_UNRESOLVED=0
cleanup_temp_dir() {
    local preserve_reason=""
    if [[ -n "${UNRESOLVED_QL_GROUP_MARKER:-}" && -f "$UNRESOLVED_QL_GROUP_MARKER" ]]; then
        preserve_reason="unresolved marker present"
    elif [[ "${QL_ANY_UNRESOLVED:-0}" -ne 0 ]]; then
        preserve_reason="a qlmanage step did not confirm process-group drain"
    elif [[ "${QL_ACTIVE_STEP_IN_FLIGHT:-0}" -ne 0 ]]; then
        if [[ ! -f "${STEP_DRAINED_RECEIPT:-}" ]] || [[ "$(cat "$STEP_DRAINED_RECEIPT" 2>/dev/null || true)" != "drained" ]]; then
            preserve_reason="interrupted before positive process-group drain confirmation"
        fi
    fi
    if [[ -n "$preserve_reason" ]]; then
        echo "⚠️  Preserving $TEMP_DIR ($preserve_reason)." >&2
        return
    fi
    if [[ -n "${TEMP_DIR:-}" && -d "$TEMP_DIR" && ! -L "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup_temp_dir EXIT

# ─── Reset QuickLook cache (B31-34, B32-26, B33-09, B33-26) ──
reset_ql_cache() {
    rm -f "$STEP_DRAINED_RECEIPT"
    QL_ACTIVE_STEP_IN_FLIGHT=1
    local rc=0
    python3 - "$QLMANAGE_BIN" "$QL_SAMPLE_TIMEOUT" "$QL_RESET_SLEEP" "$UNRESOLVED_QL_GROUP_MARKER" "$STEP_DRAINED_RECEIPT" <<'PYEOF' || rc=$?
import errno, os, signal, subprocess, sys, time

ql_bin = sys.argv[1]
timeout_s = float(sys.argv[2])
sleep_s = float(sys.argv[3])
unresolved_marker = sys.argv[4]
drained_receipt = sys.argv[5]

class _SignalStop(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(f"signal {signum}")
        self.signum = signum

_in_cleanup = False
_in_launch = False
_launch_state = "idle"
_deferred_sig = 0

def _handle_sig(signum, _frame):
    global _deferred_sig
    if not _deferred_sig:
        _deferred_sig = signum
    # B16: Latch signals during BOTH Popen launch and cleanup so a signal arriving after child
    # creation cannot unwind before `proc` is recorded and produce a false `drained` receipt!
    if not _in_cleanup and not _in_launch:
        raise _SignalStop(signum)

for _sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    try:
        signal.signal(_sig, _handle_sig)
    except OSError:
        pass

def pgid_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

def quiesce_group(proc: subprocess.Popen, natural_grace_s: float = 0.05) -> str:
    """Return 'natural' (already exited without signaling), 'forced-cleanup' (required TERM/KILL
    but confirmed drained), or 'unresolved' (still alive after KILL)."""
    global _in_cleanup
    pgid = proc.pid
    def _done() -> bool:
        return proc.poll() is not None and not pgid_alive(pgid)
    if _done():
        return "natural"
    _in_cleanup = True
    try:
        if natural_grace_s > 0 and proc.poll() is not None:
            nat_dl = time.monotonic() + natural_grace_s
            while time.monotonic() < nat_dl:
                if _done():
                    return "natural"
                time.sleep(0.01)
        if _done():
            return "natural"
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            pass
        td = time.monotonic() + 1.5
        while time.monotonic() < td:
            if _done():
                return "forced-cleanup"
            time.sleep(0.02)
        if not _done():
            try:
                os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            kd = time.monotonic() + 2.0
            while time.monotonic() < kd:
                if _done():
                    return "forced-cleanup"
                time.sleep(0.02)
        return "forced-cleanup" if _done() else "unresolved"
    finally:
        _in_cleanup = False

def write_drained() -> None:
    tmp = drained_receipt + f".tmp.{os.getpid()}"
    try:
        with open(tmp, "w", encoding="utf-8") as df:
            df.write("drained\n")
            df.flush()
            os.fsync(df.fileno())
        os.replace(tmp, drained_receipt)
        if os.environ.get("FLUX_TEST_FAIL_QL_DRAIN_DIR_FSYNC") == "1":
            raise OSError("injected drained receipt parent-directory fsync failure")
        dfd = os.open(os.path.dirname(os.path.abspath(drained_receipt)), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError as exc:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        try:
            os.unlink(drained_receipt)
        except OSError:
            pass
        try:
            with open(unresolved_marker, "w", encoding="utf-8") as mf:
                mf.write(f"reason=drained_receipt_sync_failed\nerror={exc}\n")
        except OSError:
            pass
        sys.stderr.write(f"ERROR: failed to durably sync drain receipt {drained_receipt}: {exc}\n")
        raise SystemExit(125)

def run_bounded(argv: list[str], label: str) -> None:
    global _in_launch, _launch_state
    if _deferred_sig:
        raise _SignalStop(_deferred_sig)
    proc = None
    timed_out = False
    interrupted_sig = 0
    err = b""
    outcome = "unresolved"
    # R45 F-09 & R46 F-31: Start monotonic deadline BEFORE launch, charge BOTH launch and natural
    # group drain grace against the remaining budget, and recheck deadline AFTER confirmed drain!
    deadline_mono = time.monotonic() + timeout_s
    _in_launch = True
    _launch_state = "launching"
    try:
        try:
            proc = subprocess.Popen(
                argv,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            _launch_state = "owned"
        except OSError:
            _launch_state = "idle"
            raise
        finally:
            _in_launch = False
        interrupted_sig = _deferred_sig
        try:
            if not interrupted_sig:
                rem = deadline_mono - time.monotonic()
                if rem <= 0.0:
                    timed_out = True
                else:
                    _, err = proc.communicate(timeout=rem)
                    if time.monotonic() > deadline_mono:
                        timed_out = True
        except subprocess.TimeoutExpired:
            timed_out = True
        except _SignalStop as exc:
            interrupted_sig = exc.signum
        except KeyboardInterrupt:
            interrupted_sig = signal.SIGINT
        finally:
            rem_grace = max(0.0, min(0.05, deadline_mono - time.monotonic()))
            nat_grace = 0.0 if (timed_out or interrupted_sig or _deferred_sig) else rem_grace
            outcome = quiesce_group(proc, natural_grace_s=nat_grace)
            if not timed_out and not interrupted_sig and not _deferred_sig and time.monotonic() > deadline_mono:
                timed_out = True
    except BaseException:
        _in_launch = False
        if proc is not None:
            if outcome == "unresolved":
                outcome = quiesce_group(proc, natural_grace_s=0.0)
            if outcome == "unresolved":
                try:
                    with open(unresolved_marker, "w", encoding="utf-8") as mf:
                        mf.write(f"pgid={proc.pid}\nlabel={label}\n")
                except OSError:
                    pass
                raise SystemExit(125)
            _launch_state = "idle"
        raise

    if outcome == "unresolved":
        try:
            with open(unresolved_marker, "w", encoding="utf-8") as mf:
                mf.write(f"pgid={proc.pid}\nlabel={label}\n")
        except OSError:
            pass
        raise SystemExit(125)
    _launch_state = "idle"
    sig_out = interrupted_sig or _deferred_sig
    if sig_out:
        write_drained()
        raise SystemExit(128 + sig_out)
    if timed_out:
        write_drained()
        sys.stderr.write(f"ERROR: QuickLook cache reset ({label}) timed out after {timeout_s}s\n")
        raise SystemExit(124)
    if outcome == "forced-cleanup":
        write_drained()
        sys.stderr.write(f"ERROR: QuickLook cache reset ({label}) required forced cleanup of surviving worker descendants\n")
        raise SystemExit(123)
    if proc.returncode != 0:
        write_drained()
        detail = (err or b"").decode("utf-8", "replace").strip()
        sys.stderr.write(f"ERROR: QuickLook cache reset ({label}) failed (rc={proc.returncode}): {detail}\n")
        raise SystemExit(1)

try:
    run_bounded([ql_bin, "-r"], "qlmanage -r")
    run_bounded([ql_bin, "-r", "cache"], "qlmanage -r cache")
    write_drained()
    if sleep_s > 0:
        time.sleep(sleep_s)
except _SignalStop as exc:
    # B16: Emit drained receipt ONLY when confirmed no child launch is active/unknown!
    if _launch_state == "idle":
        write_drained()
        raise SystemExit(128 + exc.signum)
    raise SystemExit(125)
except KeyboardInterrupt:
    if _launch_state == "idle":
        write_drained()
        raise SystemExit(130)
    raise SystemExit(125)
PYEOF
    if [[ -f "$UNRESOLVED_QL_GROUP_MARKER" ]] || [[ ! -f "$STEP_DRAINED_RECEIPT" ]] || [[ "$(cat "$STEP_DRAINED_RECEIPT" 2>/dev/null || true)" != "drained" ]]; then
        QL_ANY_UNRESOLVED=1
        [[ "$rc" -eq 0 ]] && rc=125
    else
        QL_ACTIVE_STEP_IN_FLIGHT=0
    fi
    return "$rc"
}

# ─── Measure qlmanage -t for one file (B31-34, B32-26, B33-09, B33-26) ──
measure_one() {
    local filepath="$1"
    local out_dir="$2"
    local ms_out_file="$3"
    rm -f "$STEP_DRAINED_RECEIPT" "$ms_out_file"
    QL_ACTIVE_STEP_IN_FLIGHT=1
    local rc=0
    python3 - "$QLMANAGE_BIN" "$THUMBNAIL_SIZE" "$out_dir" "$filepath" "$QL_SAMPLE_TIMEOUT" "$UNRESOLVED_QL_GROUP_MARKER" "$STEP_DRAINED_RECEIPT" "$ms_out_file" <<'PYEOF' || rc=$?
import os, signal, stat, subprocess, sys, tempfile, time
from pathlib import Path

ql_bin, size, out_dir, filepath, timeout_raw, unresolved_marker, drained_receipt, ms_out_file = sys.argv[1:9]
timeout_s = float(timeout_raw)
sample_dir = Path(tempfile.mkdtemp(prefix="sample-", dir=out_dir))
group_quiesced = False

class _SignalStop(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(f"signal {signum}")
        self.signum = signum

_in_cleanup = False
_in_launch = False
_launch_state = "idle"
_deferred_sig = 0

def _handle_sig(signum, _frame):
    global _deferred_sig
    if not _deferred_sig:
        _deferred_sig = signum
    # B16: Latch signals during BOTH Popen launch and cleanup so a signal arriving after child
    # creation cannot unwind before `proc` is recorded and produce a false `drained` receipt!
    if not _in_cleanup and not _in_launch:
        raise _SignalStop(signum)

for _sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    try:
        signal.signal(_sig, _handle_sig)
    except OSError:
        pass

def pgid_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

def quiesce_group(proc: subprocess.Popen, natural_grace_s: float = 0.05) -> str:
    global _in_cleanup
    pgid = proc.pid
    def _done() -> bool:
        return proc.poll() is not None and not pgid_alive(pgid)
    if _done():
        return "natural"
    _in_cleanup = True
    try:
        if natural_grace_s > 0 and proc.poll() is not None:
            nat_dl = time.monotonic() + natural_grace_s
            while time.monotonic() < nat_dl:
                if _done():
                    return "natural"
                time.sleep(0.01)
        if _done():
            return "natural"
        try:
            os.killpg(pgid, signal.SIGTERM)
        except OSError:
            pass
        td = time.monotonic() + 1.5
        while time.monotonic() < td:
            if _done():
                return "forced-cleanup"
            time.sleep(0.02)
        if not _done():
            try:
                os.killpg(pgid, signal.SIGKILL)
            except OSError:
                pass
            kd = time.monotonic() + 2.0
            while time.monotonic() < kd:
                if _done():
                    return "forced-cleanup"
                time.sleep(0.02)
        return "forced-cleanup" if _done() else "unresolved"
    finally:
        _in_cleanup = False

def write_drained() -> None:
    tmp = drained_receipt + f".tmp.{os.getpid()}"
    try:
        with open(tmp, "w", encoding="utf-8") as df:
            df.write("drained\n")
            df.flush()
            os.fsync(df.fileno())
        os.replace(tmp, drained_receipt)
        if os.environ.get("FLUX_TEST_FAIL_QL_DRAIN_DIR_FSYNC") == "1":
            raise OSError("injected drained receipt parent-directory fsync failure")
        dfd = os.open(os.path.dirname(os.path.abspath(drained_receipt)), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError as exc:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        try:
            os.unlink(drained_receipt)
        except OSError:
            pass
        try:
            with open(unresolved_marker, "w", encoding="utf-8") as mf:
                mf.write(f"reason=drained_receipt_sync_failed\nerror={exc}\n")
        except OSError:
            pass
        sys.stderr.write(f"ERROR: failed to durably sync drain receipt {drained_receipt}: {exc}\n")
        raise SystemExit(125)

proc = None
_in_launch = False
_launch_state = "idle"
try:
    if _deferred_sig:
        raise _SignalStop(_deferred_sig)
    t0 = time.monotonic_ns()
    deadline_mono = (t0 / 1_000_000_000.0) + timeout_s
    timed_out = False
    interrupted_sig = 0
    err = b""
    t1 = None
    outcome = "unresolved"
    # R45 F-09 & R46 F-31: Start monotonic deadline BEFORE launch, charge BOTH launch and natural
    # group drain grace against the remaining budget, and recheck deadline AFTER confirmed drain
    # so a late worker group never produces a valid measurement with understated elapsed time!
    _in_launch = True
    _launch_state = "launching"
    try:
        try:
            proc = subprocess.Popen(
                [ql_bin, "-t", "-s", size, "-o", str(sample_dir), filepath],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            _launch_state = "owned"
        except OSError:
            _launch_state = "idle"
            raise
        finally:
            _in_launch = False
        interrupted_sig = _deferred_sig
        try:
            if not interrupted_sig:
                rem = deadline_mono - time.monotonic()
                if rem <= 0.0:
                    timed_out = True
                else:
                    _, err = proc.communicate(timeout=rem)
                    if time.monotonic() > deadline_mono:
                        timed_out = True
        except subprocess.TimeoutExpired:
            timed_out = True
        except _SignalStop as exc:
            interrupted_sig = exc.signum
        except KeyboardInterrupt:
            interrupted_sig = signal.SIGINT
        finally:
            rem_grace = max(0.0, min(0.05, deadline_mono - time.monotonic()))
            nat_grace = 0.0 if (timed_out or interrupted_sig or _deferred_sig) else rem_grace
            outcome = quiesce_group(proc, natural_grace_s=nat_grace)
            t1 = time.monotonic_ns()
            if not timed_out and not interrupted_sig and not _deferred_sig and (t1 / 1_000_000_000.0) > deadline_mono:
                timed_out = True
    except BaseException:
        _in_launch = False
        if proc is not None:
            if outcome == "unresolved":
                outcome = quiesce_group(proc, natural_grace_s=0.0)
            if outcome != "unresolved":
                _launch_state = "idle"
                group_quiesced = True
                proc = None
                write_drained()
            else:
                try:
                    with open(unresolved_marker, "w", encoding="utf-8") as mf:
                        mf.write(f"pgid={proc.pid}\nsample_dir={sample_dir}\n")
                except OSError:
                    pass
                raise SystemExit(125)
        raise

    if outcome == "unresolved":
        try:
            with open(unresolved_marker, "w", encoding="utf-8") as mf:
                mf.write(f"pgid={proc.pid}\nsample_dir={sample_dir}\n")
        except OSError:
            pass
        sys.stderr.write(f"ERROR: qlmanage -t worker group pgid={proc.pid} did not quiesce; preserving {sample_dir}\n")
        raise SystemExit(125)

    group_quiesced = True
    write_drained()

    sig_out = interrupted_sig or _deferred_sig
    if sig_out:
        raise SystemExit(128 + sig_out)
    if timed_out:
        sys.stderr.write(f"ERROR: qlmanage -t timed out after {timeout_s}s for {filepath}\n")
        raise SystemExit(124)
    # B33-26: Never accept a sample whose worker group required forced TERM/KILL cleanup!
    if outcome == "forced-cleanup":
        sys.stderr.write(f"ERROR: qlmanage -t required forced cleanup of surviving worker descendants for {filepath}; sample discarded\n")
        raise SystemExit(123)
    elapsed_ms = ((t1 if t1 is not None else time.monotonic_ns()) - t0) / 1_000_000.0
    if proc.returncode != 0:
        detail = (err or b"").decode("utf-8", "replace").strip()
        sys.stderr.write(f"ERROR: qlmanage -t failed (rc={proc.returncode}) for {filepath}: {detail}\n")
        raise SystemExit(1)
    # B34-39 & R41 F-21: Decode candidate PNG thumbnails outside the timed interval with bounded
    # file size, bounded dimensions, bounded streaming inflate (preventing zlib bombs), chunk CRCs,
    # scanline filter validation, AND full PLTE + decoded palette-index verification for color type 3!
    def validate_png_thumbnail(png_path: Path) -> tuple[bool, str]:
        import os, stat, struct, zlib
        max_png_file_bytes = 16 * 1024 * 1024
        max_dim = 8192
        max_pixels = 16_777_216
        max_decoded_bytes = 64 * 1024 * 1024
        try:
            st_png = os.lstat(png_path)
        except OSError as exc:
            return (False, f"cannot stat PNG ({exc})")
        if not stat.S_ISREG(st_png.st_mode):
            return (False, "not a regular file")
        if st_png.st_size < 33:
            return (False, "missing or truncated PNG signature")
        if st_png.st_size > max_png_file_bytes:
            return (False, f"PNG file size {st_png.st_size} exceeds bound {max_png_file_bytes}")
        raw = png_path.read_bytes()
        if len(raw) < 33 or raw[:8] != b"\x89PNG\r\n\x1a\n":
            return (False, "missing or truncated PNG signature")
        pos = 8
        width = height = 0
        bit_depth = color_type = interlace = 0
        saw_ihdr = False
        saw_iend = False
        saw_idat = False
        saw_post_idat_chunk = False
        plte_entries = None
        idat_parts = []
        valid_depths = {0: {1, 2, 4, 8, 16}, 2: {8, 16}, 3: {1, 2, 4, 8}, 4: {8, 16}, 6: {8, 16}}
        channels_by_type = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
        while pos + 12 <= len(raw):
            length, ctype = struct.unpack(">I4s", raw[pos:pos + 8])
            pos += 8
            if pos + length + 4 > len(raw):
                return (False, f"truncated chunk {ctype!r}")
            cdata = raw[pos:pos + length]
            pos += length
            expected_crc, = struct.unpack(">I", raw[pos:pos + 4])
            pos += 4
            actual_crc = zlib.crc32(ctype + cdata) & 0xFFFFFFFF
            if actual_crc != expected_crc:
                return (False, f"CRC mismatch in chunk {ctype!r}")
            if not saw_ihdr:
                if ctype != b"IHDR" or length != 13:
                    return (False, "first chunk is not a valid 13-byte IHDR")
                width, height, bit_depth, color_type, comp, flt, interlace = struct.unpack(">IIBBBBB", cdata)
                if width <= 0 or height <= 0:
                    return (False, f"non-positive dimensions {width}x{height}")
                if width > max_dim or height > max_dim or (width * height) > max_pixels:
                    return (False, f"PNG dimensions {width}x{height} exceed bounds")
                if color_type not in valid_depths or bit_depth not in valid_depths[color_type]:
                    return (False, f"invalid PNG color_type={color_type}/bit_depth={bit_depth}")
                if comp != 0 or flt != 0 or interlace not in (0, 1):
                    return (False, f"invalid PNG header flags comp={comp}/flt={flt}/interlace={interlace}")
                saw_ihdr = True
            elif ctype == b"IHDR":
                return (False, "duplicate IHDR chunk")
            elif ctype == b"PLTE":
                if plte_entries is not None:
                    return (False, "duplicate PLTE chunk")
                if saw_idat:
                    return (False, "PLTE chunk appears after IDAT")
                if color_type in (0, 4):
                    return (False, f"PLTE chunk forbidden for grayscale color_type={color_type}")
                if length == 0 or (length % 3) != 0 or length > 768:
                    return (False, f"invalid PLTE length {length}")
                plte_entries = length // 3
                if color_type == 3 and plte_entries > (1 << bit_depth):
                    return (False, f"PLTE entry count {plte_entries} exceeds 2^{bit_depth}")
            elif ctype == b"IDAT":
                if saw_post_idat_chunk:
                    return (False, "non-consecutive IDAT chunk")
                saw_idat = True
                idat_parts.append(cdata)
            elif ctype == b"IEND":
                if length != 0:
                    return (False, "non-empty IEND chunk")
                saw_iend = True
                break
            else:
                # R42 F-13: Reject unknown critical PNG chunks (bit 5 of first byte == 0).
                if (ctype[0] & 0x20) == 0:
                    return (False, f"unknown critical PNG chunk {ctype!r}")
                if saw_idat:
                    saw_post_idat_chunk = True
        if not saw_ihdr or not saw_iend or not idat_parts:
            return (False, "incomplete PNG stream (missing IHDR, IDAT, or IEND)")
        if pos != len(raw):
            return (False, f"trailing data after IEND ({len(raw) - pos} bytes)")
        if color_type == 3 and plte_entries is None:
            return (False, "indexed PNG (color_type=3) missing required PLTE palette")

        bpp = channels_by_type[color_type] * bit_depth
        # Compute exact expected decoded byte length BEFORE decompressing!
        passes = []
        if interlace == 0:
            row_bytes = (width * bpp + 7) // 8
            passes.append((width, height, row_bytes))
            expected_len = height * (1 + row_bytes)
        else:
            adam7 = (
                (0, 0, 8, 8),
                (0, 4, 8, 8),
                (4, 0, 8, 4),
                (0, 2, 4, 4),
                (2, 0, 4, 2),
                (0, 1, 2, 2),
                (1, 0, 2, 1),
            )
            expected_len = 0
            for r0, c0, r_step, c_step in adam7:
                p_h = (height - r0 + r_step - 1) // r_step if height > r0 else 0
                p_w = (width - c0 + c_step - 1) // c_step if width > c0 else 0
                if p_h == 0 or p_w == 0:
                    continue
                p_row_bytes = (p_w * bpp + 7) // 8
                passes.append((p_w, p_h, p_row_bytes))
                expected_len += p_h * (1 + p_row_bytes)
        if expected_len > max_decoded_bytes:
            return (False, f"expected decoded PNG payload {expected_len} exceeds bound {max_decoded_bytes}")

        # Bounded streaming inflate: never allocate more than expected_len + 1 bytes!
        decomp = zlib.decompressobj()
        out_chunks = []
        total_out = 0
        try:
            for part in idat_parts:
                if decomp.eof:
                    if part:
                        return (False, "extra compressed bytes after zlib EOF in IDAT")
                    continue
                remaining = (expected_len + 1) - total_out
                if remaining <= 0:
                    return (False, f"decoded PNG payload exceeds expected {expected_len} bytes")
                chunk = decomp.decompress(part, remaining)
                total_out += len(chunk)
                if total_out > expected_len or decomp.unconsumed_tail:
                    return (False, f"decoded PNG payload exceeds expected {expected_len} bytes")
                if decomp.unused_data:
                    return (False, f"trailing compressed bytes in IDAT ({len(decomp.unused_data)} bytes)")
                out_chunks.append(chunk)
            tail = decomp.flush((expected_len + 1) - total_out)
            total_out += len(tail)
            if total_out > expected_len or not decomp.eof or decomp.unused_data or decomp.unconsumed_tail:
                return (False, f"corrupt or excess IDAT stream (len={total_out}, expected={expected_len}, eof={decomp.eof}, unused={len(decomp.unused_data)})")
            out_chunks.append(tail)
        except zlib.error as exc:
            return (False, f"corrupt IDAT stream ({exc})")
        pixels = b"".join(out_chunks)
        if len(pixels) != expected_len:
            return (False, f"decoded pixel buffer length {len(pixels)} != expected {expected_len}")

        def paeth(a: int, b: int, c: int) -> int:
            p = a + b - c
            pa = abs(p - a)
            pb = abs(p - b)
            pc = abs(p - c)
            if pa <= pb and pa <= pc:
                return a
            return b if pb <= pc else c

        offset = 0
        filter_bpp = max(1, bpp // 8)
        for pass_idx, (p_w, p_h, p_row_bytes) in enumerate(passes):
            stride = 1 + p_row_bytes
            prev_row = bytearray(p_row_bytes)
            for row_idx in range(p_h):
                fbyte = pixels[offset]
                if fbyte > 4:
                    return (False, f"invalid PNG scanline filter byte {fbyte} at pass {pass_idx + 1} row {row_idx}")
                if color_type == 3:
                    raw_row = pixels[offset + 1:offset + stride]
                    recon = bytearray(p_row_bytes)
                    for i in range(p_row_bytes):
                        x = raw_row[i]
                        a = recon[i - filter_bpp] if i >= filter_bpp else 0
                        b = prev_row[i]
                        c = prev_row[i - filter_bpp] if i >= filter_bpp else 0
                        if fbyte == 0:
                            val = x
                        elif fbyte == 1:
                            val = (x + a) & 0xFF
                        elif fbyte == 2:
                            val = (x + b) & 0xFF
                        elif fbyte == 3:
                            val = (x + ((a + b) >> 1)) & 0xFF
                        else:
                            val = (x + paeth(a, b, c)) & 0xFF
                        recon[i] = val
                    prev_row = recon
                    # Verify every decoded palette index is within [0, plte_entries - 1]!
                    if bit_depth == 8:
                        for px in range(p_w):
                            if recon[px] >= plte_entries:
                                return (False, f"palette index {recon[px]} out of range (PLTE has {plte_entries} entries)")
                    else:
                        mask = (1 << bit_depth) - 1
                        per_byte = 8 // bit_depth
                        px = 0
                        for byte_val in recon:
                            for shift_idx in range(per_byte - 1, -1, -1):
                                if px >= p_w:
                                    break
                                idx_val = (byte_val >> (shift_idx * bit_depth)) & mask
                                if idx_val >= plte_entries:
                                    return (False, f"palette index {idx_val} out of range (PLTE has {plte_entries} entries)")
                                px += 1
                offset += stride
        return (True, f"{width}x{height}")

    valid_pngs = []
    invalid_reasons = []
    for entry in sorted(sample_dir.iterdir()):
        if not entry.name.lower().endswith(".png"):
            continue
        st = os.lstat(entry)
        if stat.S_ISREG(st.st_mode) and st.st_size > 0:
            ok_png, info = validate_png_thumbnail(entry)
            if ok_png:
                valid_pngs.append(entry)
            else:
                invalid_reasons.append(f"{entry.name}: {info}")
    if not valid_pngs:
        reason_detail = "; ".join(invalid_reasons) if invalid_reasons else "no nonempty .png file"
        sys.stderr.write(f"ERROR: qlmanage -t exited 0 without producing a valid decodable PNG thumbnail for {filepath} ({reason_detail})\n")
        raise SystemExit(1)
    with open(ms_out_file, "w", encoding="utf-8") as outf:
        outf.write(f"{elapsed_ms:.3f}\n")
except _SignalStop as exc:
    # B16: Only confirm quiescence & write drained receipt if confirmed no child was launched!
    if proc is None and _launch_state == "idle":
        group_quiesced = True
        write_drained()
        raise SystemExit(128 + exc.signum)
    raise SystemExit(125)
except KeyboardInterrupt:
    if proc is None and _launch_state == "idle":
        group_quiesced = True
        write_drained()
        raise SystemExit(130)
    raise SystemExit(125)
finally:
    if group_quiesced:
        for entry in list(sample_dir.iterdir()):
            try:
                entry.unlink()
            except OSError:
                pass
        try:
            sample_dir.rmdir()
        except OSError:
            pass
PYEOF
    if [[ -f "$UNRESOLVED_QL_GROUP_MARKER" ]] || [[ ! -f "$STEP_DRAINED_RECEIPT" ]] || [[ "$(cat "$STEP_DRAINED_RECEIPT" 2>/dev/null || true)" != "drained" ]]; then
        QL_ANY_UNRESOLVED=1
        [[ "$rc" -eq 0 ]] && rc=125
    else
        QL_ACTIVE_STEP_IN_FLIGHT=0
    fi
    return "$rc"
}

# ─── Python stats (portable, streamed from file/stdin — R41 F-22 avoids argv E2BIG!) ──
compute_stats_json() {
    local mode="csv"
    local src="${1:-}"
    if [[ "$src" == "--file" ]]; then
        mode="file"
        src="${2:-}"
    elif [[ "$src" == "-" ]]; then
        mode="stdin"
        src=""
    fi
    # R42 F-28: Pass Python code via FD 3 heredoc so `compute_stats_json -` preserves piped stdin!
    python3 /dev/fd/3 "$mode" "$src" 3<<'PYEOF'
import sys, json, math

mode = sys.argv[1]
src = sys.argv[2]
samples = []
if mode == "file":
    with open(src, "r", encoding="utf-8") as fh:
        for line in fh:
            for tok in line.replace(",", "\n").splitlines():
                tok = tok.strip()
                if tok:
                    samples.append(float(tok))
elif mode == "stdin":
    for line in sys.stdin:
        for tok in line.replace(",", "\n").splitlines():
            tok = tok.strip()
            if tok:
                samples.append(float(tok))
else:
    for tok in src.split(","):
        tok = tok.strip()
        if tok:
            samples.append(float(tok))

if not samples:
    print("{}")
    sys.exit(0)

samples_sorted = sorted(samples)
n = len(samples_sorted)
mean = sum(samples_sorted) / n
variance = sum((x - mean) ** 2 for x in samples_sorted) / max(n - 1, 1)
stddev = math.sqrt(variance)

def pct(p):
    idx = max(0, min(int(math.ceil(p / 100 * n)) - 1, n - 1))
    return samples_sorted[idx]

result = {
    "n": n,
    "mean": round(mean, 3),
    "median": round(pct(50), 3),
    "p95": round(pct(95), 3),
    "p99": round(pct(99), 3),
    "min": round(samples_sorted[0], 3),
    "max": round(samples_sorted[-1], 3),
    "stddev": round(stddev, 3),
    "cv": round(stddev / mean, 4) if mean > 0 else 0,
}
print(json.dumps(result))
PYEOF
}

# ─── Benchmark one fixture ─────────────────────────────────────────────────────
log() { echo "$*" >&2; }

benchmark_fixture() {
    local filepath="$1"
    local fixture_name="$2"
    local row_out_file="$3"
    local size_kb
    size_kb=$(( $(wc -c < "$filepath") / 1024 ))

    log ""
    log "  📄 $fixture_name (${size_kb}KB)"

    local cold_count=0
    local warm_count=0
    local cold_samples_file="$TEMP_DIR/.cold-samples.txt"
    local warm_samples_file="$TEMP_DIR/.warm-samples.txt"
    : > "$cold_samples_file"
    : > "$warm_samples_file"

    local cold_out="$TEMP_DIR/cold"
    local ms_file="$TEMP_DIR/.last-sample-ms"
    mkdir -p "$cold_out"

    local cold_warmup=$COLD_WARMUP_RUNS
    log "     Cold runs ($cold_warmup warmup + $COLD_BENCH_RUNS measured)..."
    for ((i=0; i < cold_warmup + COLD_BENCH_RUNS; i++)); do
        reset_ql_cache || return $?
        local ms=""
        measure_one "$filepath" "$cold_out" "$ms_file" || return $?
        ms=$(cat "$ms_file" 2>/dev/null || true)
        if [[ -z "$ms" ]]; then
            log "ERROR: Empty cold timing for $fixture_name"
            return 1
        fi
        rm -f "$cold_out"/*.png 2>/dev/null || true

        if ((i < cold_warmup)); then
            log "     [warmup-${i}] ${ms}ms"
        else
            idx=$((i - cold_warmup))
            log "     [cold-${idx}] ${ms}ms"
            printf '%s\n' "$ms" >> "$cold_samples_file"
            cold_count=$((cold_count + 1))
            if ((idx + 1 >= COLD_BENCH_RUNS)); then break; fi
        fi
    done

    log "     Warm runs ($WARMUP_RUNS warmup + $BENCH_RUNS measured)..."
    local warm_out="$TEMP_DIR/warm"
    mkdir -p "$warm_out"

    for ((i=0; i < WARMUP_RUNS; i++)); do
        local ms=""
        measure_one "$filepath" "$warm_out" "$ms_file" || return $?
        ms=$(cat "$ms_file" 2>/dev/null || true)
        if [[ -z "$ms" ]]; then
            log "ERROR: Empty warm warmup timing for $fixture_name"
            return 1
        fi
        rm -f "$warm_out"/*.png 2>/dev/null || true
        log "     [warmup-${i}] ${ms}ms"
    done

    for ((i=0; i < BENCH_RUNS; i++)); do
        local ms=""
        measure_one "$filepath" "$warm_out" "$ms_file" || return $?
        ms=$(cat "$ms_file" 2>/dev/null || true)
        if [[ -z "$ms" ]]; then
            log "ERROR: Empty warm timing for $fixture_name"
            return 1
        fi
        rm -f "$warm_out"/*.png 2>/dev/null || true
        log "     [warm-${i}] ${ms}ms"
        printf '%s\n' "$ms" >> "$warm_samples_file"
        warm_count=$((warm_count + 1))
    done

    if (( cold_count != COLD_BENCH_RUNS || warm_count != BENCH_RUNS )); then
        log "ERROR: Sample count mismatch for $fixture_name (cold=${cold_count}/${COLD_BENCH_RUNS}, warm=${warm_count}/${BENCH_RUNS})"
        return 1
    fi

    local cold_stats warm_stats
    cold_stats=$(compute_stats_json --file "$cold_samples_file") || return $?
    warm_stats=$(compute_stats_json --file "$warm_samples_file") || return $?
    rm -f "$cold_samples_file" "$warm_samples_file" || true

    # B-16: Serialize each fixture row as structured JSON (never `|`-delimited text) using the
    # fixture-root-relative path as the unique identifier so nested directories and filenames with `|`
    # round-trip losslessly into the final report and comparator.
    python3 - "$row_out_file" "$fixture_name" "$size_kb" "$cold_stats" "$warm_stats" <<'PY_ROW_JSON'
import json, sys
from pathlib import Path
row_path, fname, size_kb, cold_raw, warm_raw = sys.argv[1:6]
row = {
    "fixture": fname,
    "size_kb": int(size_kb),
    "cold": json.loads(cold_raw),
    "warm": json.loads(warm_raw),
}
Path(row_path).write_text(json.dumps(row, ensure_ascii=False) + "\n", encoding="utf-8")
PY_ROW_JSON
}

# ─── Main ─────────────────────────────────────────────────────────────────────
echo "═══════════════════════════════════════════════════════════"
echo "  FluxMarkdown QuickLook System Benchmark (Layer 3)"
echo "═══════════════════════════════════════════════════════════"
echo "  Fixtures:    $FIXTURES_DIR"
echo "  Warmup:      $WARMUP_RUNS runs"
echo "  Bench runs:  $BENCH_RUNS runs"
echo "  Cold warmup: $COLD_WARMUP_RUNS runs"
echo "  Cold runs:   $COLD_BENCH_RUNS runs"
echo "  QL reset:    qlmanage -r (before each cold run)"
echo ""

# B18: Finish fixture discovery and sorting with checked exit status (NUL-safe, compatible with
# stock macOS tools) BEFORE any reset, measurement, or report publication!
FIXTURE_LIST_FILE="$TEMP_DIR/fixtures.nul"
if [[ -z "${FIXTURE_FILTER}" ]]; then
    find "$FIXTURES_DIR" -type f \( -name "*.md" -o -name "*.tsv" \) -print0 > "$FIXTURE_LIST_FILE"
else
    find "$FIXTURES_DIR" -type f \( -name "*.md" -o -name "*.tsv" \) -name "*${FIXTURE_FILTER}*" -print0 > "$FIXTURE_LIST_FILE"
fi
FIXTURE_SORTED_FILE="$TEMP_DIR/fixtures.sorted.nul"
FIXTURE_IDS_FILE="$TEMP_DIR/fixture-ids.sorted.nul"
python3 - "$FIXTURES_DIR" "$FIXTURE_LIST_FILE" "$FIXTURE_SORTED_FILE" "$FIXTURE_IDS_FILE" <<'PY_SORT_FIXTURES'
import os, sys
from pathlib import Path

fixtures_root = os.path.realpath(sys.argv[1])
raw = Path(sys.argv[2]).read_bytes()
if raw and not raw.endswith(b"\x00"):
    raise SystemExit("ERROR: Fixture discovery output was truncated (missing NUL terminator)")
entries = sorted(p for p in raw.split(b"\x00") if p)
seen_ids = set()
rel_ids = []
for raw_path in entries:
    path_str = os.fsdecode(raw_path)
    rel = os.path.relpath(os.path.realpath(path_str), fixtures_root).replace(os.sep, "/")
    if rel in seen_ids:
        raise SystemExit(f"ERROR: Duplicate fixture identifier discovered before run: {rel!r}")
    seen_ids.add(rel)
    rel_ids.append(os.fsencode(rel))
Path(sys.argv[3]).write_bytes(b"".join(p + b"\x00" for p in entries))
Path(sys.argv[4]).write_bytes(b"".join(r + b"\x00" for r in rel_ids))
PY_SORT_FIXTURES
FIXTURE_FILES=()
while IFS= read -r -d '' f; do
    [[ -n "$f" ]] && FIXTURE_FILES+=("$f")
done < "$FIXTURE_SORTED_FILE"
FIXTURE_IDS=()
while IFS= read -r -d '' fid; do
    [[ -n "$fid" ]] && FIXTURE_IDS+=("$fid")
done < "$FIXTURE_IDS_FILE"

if [[ ${#FIXTURE_FILES[@]} -eq 0 ]]; then
    echo "ERROR: No fixture files found in $FIXTURES_DIR"
    exit 1
fi

echo "  Fixtures: ${FIXTURE_IDS[*]}"
echo ""

declare -a fixture_row_files=()
fixture_idx=0

for i in "${!FIXTURE_FILES[@]}"; do
    filepath="${FIXTURE_FILES[$i]}"
    fixture_id="${FIXTURE_IDS[$i]}"
    fixture_idx=$((fixture_idx + 1))
    row_file="$TEMP_DIR/row-${fixture_idx}.json"
    # B32-25: Call benchmark_fixture OUTSIDE command substitution so `set -e` and explicit return
    # codes from reset_ql_cache / measure_one propagate immediately!
    benchmark_fixture "$filepath" "$fixture_id" "$row_file"
    fixture_row_files+=("$row_file")
done

echo ""
echo "═══════════════════════════════════════════════════════════"
echo "  Results Summary (qlmanage wall-clock ms)"
echo "═══════════════════════════════════════════════════════════"
printf "  %-24s %6s %10s %10s %10s %10s\n" "Fixture" "Size" "Cold p50" "Cold p95" "Warm p50" "Warm p95"
echo "  $(printf '─%.0s' {1..76})"

python3 - "${fixture_row_files[@]}" <<'PY_PRINT_SUMMARY'
import json, sys
from pathlib import Path
for rf in sys.argv[1:]:
    row = json.loads(Path(rf).read_text(encoding="utf-8"))
    fname = row["fixture"]
    size_kb = row["size_kb"]
    cold = row["cold"]
    warm = row["warm"]
    print(
        f"  {fname:<24} {str(size_kb) + 'KB':>6} "
        f"{str(cold.get('median', 0)) + 'ms':>10} {str(cold.get('p95', 0)) + 'ms':>10} "
        f"{str(warm.get('median', 0)) + 'ms':>10} {str(warm.get('p95', 0)) + 'ms':>10}"
    )
PY_PRINT_SUMMARY

# ─── Save JSON results atomically ONLY after all fixtures succeed (B31-34, B21, B-16) ──
TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
LATEST_FILE="$RESULTS_DIR/ql-bench-latest.json"

OUT_FILE=$(QL_BENCH_WARMUP_RUNS="$WARMUP_RUNS" QL_BENCH_COLD_WARMUP_RUNS="$COLD_WARMUP_RUNS" QL_BENCH_COLD_BENCH_RUNS="$COLD_BENCH_RUNS" python3 - "$RESULTS_DIR" "$TIMESTAMP" "$LATEST_FILE" "$BENCH_RUNS" "${fixture_row_files[@]}" <<'PYEOF'
import datetime, errno, fcntl, hashlib, json, os, secrets, stat, sys, tempfile
from pathlib import Path

results_dir = Path(sys.argv[1])
ts = sys.argv[2]
latest_file = Path(sys.argv[3])
expected_warm_runs = int(sys.argv[4])
warmup_runs = int(os.environ.get("QL_BENCH_WARMUP_RUNS", "3"))
cold_warmup_runs = int(os.environ.get("QL_BENCH_COLD_WARMUP_RUNS", "3"))
expected_cold_runs = int(os.environ.get("QL_BENCH_COLD_BENCH_RUNS", str(expected_warm_runs)))
row_files = sys.argv[5:]
results = []
seen_fixtures = set()
for rf in row_files:
    row = json.loads(Path(rf).read_text(encoding="utf-8"))
    fname = row.get("fixture")
    size_kb = row.get("size_kb")
    cold = row.get("cold")
    warm = row.get("warm")
    if not isinstance(fname, str) or not fname:
        raise SystemExit(f"ERROR: invalid fixture identifier in row {rf}: {row!r}")
    if fname in seen_fixtures:
        raise SystemExit(f"ERROR: duplicate fixture identifier before publishing report: {fname!r}")
    seen_fixtures.add(fname)
    if not isinstance(cold, dict) or not isinstance(warm, dict) or not cold or not warm:
        raise SystemExit(f"ERROR: missing stats for fixture {fname}")
    if cold.get('n') != expected_cold_runs or warm.get('n') != expected_warm_runs:
        raise SystemExit(
            f"ERROR: incomplete sample counts for {fname} "
            f"(cold.n={cold.get('n')}/{expected_cold_runs}, warm.n={warm.get('n')}/{expected_warm_runs})"
        )
    results.append({
        'fixture': fname,
        'size_kb': int(size_kb),
        'cold': cold,
        'warm': warm,
    })
if not results:
    raise SystemExit("ERROR: no successful benchmark results to record")

report = {
    'meta': {
        'layer': 'quicklook',
        'timestamp': datetime.datetime.now(datetime.timezone.utc).isoformat().replace('+00:00', 'Z'),
        'tool': 'qlmanage -t',
        'thumbnail_size': 800,
        'warmup_runs': warmup_runs,
        'bench_runs': expected_warm_runs,
        'cold_warmup_runs': cold_warmup_runs,
        'cold_bench_runs': expected_cold_runs,
    },
    'results': results,
}
payload = (json.dumps(report, indent=2) + "\n").encode("utf-8")

def fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)

def write_temp_synced(parent: Path, prefix: str, data: bytes) -> str:
    fd, tmp = tempfile.mkstemp(prefix=prefix, suffix=".tmp", dir=str(parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return tmp

def publish_exclusive_archive(parent: Path, stem: str, data: bytes) -> Path:
    # B21 & R54 B-05: Write completed synced temp file, publish exclusively via collision-resistant
    # suffix + hard-link (`os.link` fails atomically with EEXIST without overwriting any same-second
    # archive), then fsync parent directory before touching latest!
    tmp = write_temp_synced(parent, f".{stem}.", data)
    out_path = None
    try:
        for _ in range(16):
            candidate = parent / f"{stem}-{os.getpid()}-{secrets.token_hex(4)}.json"
            try:
                os.link(tmp, candidate)
                out_path = candidate
                break
            except FileExistsError:
                continue
        if out_path is None:
            raise RuntimeError(f"Could not allocate unique archive filename in {parent}")
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass
    fsync_dir(parent)
    return out_path

def write_atomic(target: Path, data: bytes) -> None:
    # R59 B-F21 & R60 B-F08: Serialize snapshot, replacement, directory sync, and rollback under a
    # canonical UID-scoped lock directory INDEPENDENT of per-job TMPDIR (under canonical /tmp so
    # tracked benchmark/results/ stays clean while runs with different TMPDIRs share the same lock!).
    canonical_key = os.path.realpath(str(target.parent)) + "\0" + target.name
    lock_hash = hashlib.sha256(canonical_key.encode("utf-8")).hexdigest()[:16]
    lock_base = os.path.realpath("/tmp") if os.path.isdir("/tmp") else tempfile.gettempdir()
    lock_dir = Path(lock_base) / f"flux-markdown-bench-locks-{os.getuid()}"
    lock_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    ld_st = os.lstat(lock_dir)
    if stat.S_ISLNK(ld_st.st_mode) or not stat.S_ISDIR(ld_st.st_mode) or ld_st.st_uid != os.getuid():
        raise OSError(errno.EPERM, f"Unsafe benchmark lock directory {lock_dir}")
    lock_path = lock_dir / f"flux-bench-lock-{lock_hash}.lock"
    lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR | getattr(os, "O_CLOEXEC", 0), 0o600)
    try:
        while True:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                break
            except InterruptedError:
                continue
            except OSError as lock_err:
                if lock_err.errno == errno.EINTR:
                    continue
                raise
        try:
            # R59 B-F20: Treat ONLY confirmed ENOENT as absent; abort BEFORE replacing target if
            # inspecting or reading the incumbent fails or it is not a regular file!
            had_prior = False
            prior_bytes = None
            try:
                st_prior = os.lstat(target)
            except FileNotFoundError:
                st_prior = None
            if st_prior is not None:
                if stat.S_ISLNK(st_prior.st_mode) or not stat.S_ISREG(st_prior.st_mode):
                    raise OSError(errno.EINVAL, f"Existing latest report {target} is not a regular file")
                had_prior = True
                prior_bytes = target.read_bytes()

            tmp = write_temp_synced(target.parent, f".{target.name}.", data)
            try:
                placed_st = os.lstat(tmp)
                placed_id = (placed_st.st_dev, placed_st.st_ino)
            except BaseException:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
            try:
                os.replace(tmp, target)
            except BaseException:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
            try:
                fsync_dir(target.parent)
            except BaseException as primary_exc:
                # R56 F-02, R59 B-F21/B-F22 & R60 B-F08: Fail CLOSED on ANY unreadable live stat
                # error (not just ENOENT), and quarantine + verify the displaced inode before
                # placing prior bytes exclusively via os.link or unlinking our displaced file!
                intervening = False
                live_unreadable = None
                try:
                    live_st = os.lstat(target)
                    if (live_st.st_dev, live_st.st_ino) != placed_id:
                        intervening = True
                except FileNotFoundError:
                    intervening = True
                except OSError as live_err:
                    intervening = True
                    live_unreadable = live_err
                if intervening:
                    detail = (
                        f"live report identity at {target} could not be verified ({live_unreadable})"
                        if live_unreadable is not None
                        else f"intervening writer replaced {target}"
                    )
                    raise RuntimeError(
                        f"Latest report directory sync failed ({primary_exc}); {detail} "
                        "so rollback was skipped to preserve newer publication"
                    ) from primary_exc

                rollback_exc = None
                race_preserved = False
                preserved_competing = None
                try:
                    rb_tmp = None
                    if had_prior and prior_bytes is not None:
                        rb_tmp = write_temp_synced(target.parent, f".{target.name}.rb.", prior_bytes)
                    q_path = target.parent / f".{target.name}.q.{os.getpid()}.{secrets.token_hex(4)}.tmp"
                    try:
                        os.rename(target, q_path)
                    except FileNotFoundError:
                        if rb_tmp:
                            try:
                                os.unlink(rb_tmp)
                            except OSError:
                                pass
                        race_preserved = True
                    if not race_preserved:
                        q_matches = False
                        try:
                            q_st = os.lstat(q_path)
                            q_matches = ((q_st.st_dev, q_st.st_ino) == placed_id)
                        except OSError:
                            q_matches = False
                        if not q_matches:
                            if rb_tmp:
                                try:
                                    os.unlink(rb_tmp)
                                except OSError:
                                    pass
                            try:
                                os.link(q_path, target)
                                try:
                                    os.unlink(q_path)
                                except OSError:
                                    pass
                                try:
                                    fsync_dir(target.parent)
                                except OSError:
                                    pass
                            except OSError:
                                preserved_competing = q_path
                            race_preserved = True
                        elif had_prior and rb_tmp:
                            try:
                                os.link(rb_tmp, target)
                            except FileExistsError:
                                try:
                                    os.unlink(rb_tmp)
                                except OSError:
                                    pass
                                try:
                                    os.unlink(q_path)
                                except OSError:
                                    pass
                                race_preserved = True
                            else:
                                try:
                                    os.unlink(rb_tmp)
                                except OSError:
                                    pass
                                try:
                                    os.unlink(q_path)
                                except OSError:
                                    pass
                                fsync_dir(target.parent)
                        else:
                            try:
                                os.unlink(q_path)
                            except OSError:
                                pass
                            fsync_dir(target.parent)
                except BaseException as rb_err:
                    rollback_exc = rb_err
                if race_preserved:
                    raise RuntimeError(
                        f"Latest report directory sync failed ({primary_exc}); competing writer raced before rollback "
                        + (f"and was preserved at {preserved_competing}" if preserved_competing else f"and was preserved untouched at {target}")
                    ) from primary_exc
                if rollback_exc is not None:
                    unresolved_path = target.parent / f".{target.name}.rollback-unresolved.{os.getpid()}.{secrets.token_hex(4)}.json"
                    artifact_bytes = (json.dumps({
                        "status": "rollback-durability-unresolved",
                        "latest_path": str(target),
                        "had_prior": had_prior,
                        "primary_error": str(primary_exc),
                        "rollback_error": str(rollback_exc),
                    }, indent=2, sort_keys=True) + "\n").encode("utf-8")
                    artifact_written = False
                    artifact_write_err = None
                    artifact_dir_sync_err = None
                    try:
                        afd = os.open(str(unresolved_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
                        try:
                            with os.fdopen(afd, "wb") as afh:
                                afd = -1
                                afh.write(artifact_bytes)
                                afh.flush()
                                os.fsync(afh.fileno())
                        except BaseException:
                            if afd >= 0:
                                try:
                                    os.close(afd)
                                except OSError:
                                    pass
                            try:
                                os.unlink(unresolved_path)
                            except OSError:
                                pass
                            raise
                        artifact_written = True
                        try:
                            fsync_dir(target.parent)
                        except OSError as ds_err:
                            artifact_dir_sync_err = ds_err
                    except OSError as create_err:
                        artifact_write_err = create_err
                    if artifact_written and artifact_dir_sync_err is None:
                        detail = f"retained unresolved rollback artifact {unresolved_path}"
                    elif artifact_written and artifact_dir_sync_err is not None:
                        detail = (
                            f"wrote unresolved rollback artifact at {unresolved_path} "
                            f"(directory sync unconfirmed: {artifact_dir_sync_err})"
                        )
                    else:
                        detail = f"unresolved rollback artifact unavailable ({artifact_write_err})"
                    raise RuntimeError(
                        f"Latest report directory sync failed and rollback durability sync failed ({rollback_exc}); {detail}"
                    ) from primary_exc
                raise
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            except OSError:
                pass
    finally:
        os.close(lock_fd)

archive_path = publish_exclusive_archive(results_dir, f"ql-bench-{ts}", payload)
write_atomic(latest_file, payload)
print(str(archive_path))
PYEOF
)

echo ""
echo "  ✅ Results saved to:"
echo "     $OUT_FILE"
echo "     $LATEST_FILE (latest)"
