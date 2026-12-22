#!/bin/bash
# Verify Quick Look truncation logging against a token-correlated temporary probe copy (B5-27, B7-25, B7-26).
set -euo pipefail
export LC_ALL=C

TARGET_FILE="${1:-large_test.md}"
if [ ! -f "$TARGET_FILE" ]; then
    echo "❌ Input Markdown/TSV file not found: $TARGET_FILE" >&2
    echo "Usage: $0 [path/to/large.md|path/to/large.tsv]" >&2
    exit 2
fi

INPUT_EXT="$(printf '%s' "${TARGET_FILE##*.}" | /usr/bin/tr '[:upper:]' '[:lower:]')"
if [ "$INPUT_EXT" = "tsv" ]; then
    PROBE_EXT="tsv"
    EXPECTED_READ_LIMIT=512000
else
    PROBE_EXT="md"
    EXPECTED_READ_LIMIT=2097152
fi

PROBE_TOKEN=$(/usr/bin/uuidgen | /usr/bin/tr '[:lower:]' '[:upper:]')
RUN_START_EPOCH=$(/bin/date +%s)

LOG_BIN="${FLUX_LOG_BIN:-/usr/bin/log}"
QLMANAGE_BIN="${FLUX_QLMANAGE_BIN:-qlmanage}"
# B12-41: Validate FLUX_LOG_WAIT_TICKS up front as a bounded positive integer before starting helpers!
LOG_WAIT_TICKS="${FLUX_LOG_WAIT_TICKS:-75}"
if ! [[ "$LOG_WAIT_TICKS" =~ ^[1-9][0-9]*$ ]] || [ "$LOG_WAIT_TICKS" -gt 3600 ]; then
    echo "❌ Invalid FLUX_LOG_WAIT_TICKS ('$LOG_WAIT_TICKS'): must be a positive integer between 1 and 3600." >&2
    exit 2
fi
WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-truncation-verify.XXXXXX")
PROBE_FILE="$WORK_DIR/flux-quicklook-probe-${PROBE_TOKEN}.${PROBE_EXT}"
LOG_FILE="$WORK_DIR/stream.log"
LOG_ERR="$WORK_DIR/stream.stderr"
QL_ERR="$WORK_DIR/ql.stderr"
LOG_PID=""
LOG_LSTART=""
QL_PID=""
QL_LSTART=""

pid_lstart() {
    /bin/ps -p "$1" -o lstart= 2>/dev/null | /usr/bin/tr -s ' ' | /usr/bin/sed 's/^ *//;s/ *$//' || true
}
pid_lstart_retry() {
    local pid=$1 val i=0
    while [ "$i" -lt 4 ]; do
        val=$(pid_lstart "$pid")
        if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.05
        i=$((i+1))
    done
}
pid_ppid() {
    /bin/ps -p "$1" -o ppid= 2>/dev/null | /usr/bin/tr -d ' ' || true
}
mono_now_ms() {
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)'
}
WAIT_TIMED_OUT=0
WAIT_EXIT_CODE=0
wait_bounded() {
    local pid=$1 max_ticks=$2 stat=""
    WAIT_TIMED_OUT=0
    WAIT_EXIT_CODE=0
    [ -n "$pid" ] || return 0
    if ! [[ "$max_ticks" =~ ^[0-9]+$ ]]; then
        max_ticks=25
    fi
    # B12-41: Enforce an absolute CLOCK_MONOTONIC deadline (200ms per tick) self-contained inside wait_bounded.
    local start_ms deadline_ms now_ms
    start_ms=$(/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)')
    deadline_ms=$((start_ms + max_ticks * 200))
    while kill -0 "$pid" 2>/dev/null; do
        # Only break early when ps explicitly confirms zombie state; treat empty/unavailable
        # ps output as unknown and keep enforcing the bounded deadline (B8-13).
        stat=$(/bin/ps -p "$pid" -o stat= 2>/dev/null | /usr/bin/tr -d ' ')
        if [ -n "$stat" ] && [ "${stat#Z}" != "$stat" ]; then
            break
        fi
        now_ms=$(/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)')
        if [ "$now_ms" -ge "$deadline_ms" ]; then
            WAIT_TIMED_OUT=1
            WAIT_EXIT_CODE=124
            return 124
        fi
        sleep 0.2
    done
    local rc=0
    wait "$pid" 2>/dev/null || rc=$?
    WAIT_EXIT_CODE=$rc
    return 0
}
SAFE_STOP_SIGNAL=""
safe_stop_owned() {
    local pid=$1 expected_lstart=${2:-} cur_lstart cur_ppid
    SAFE_STOP_SIGNAL=""
    [ -n "$pid" ] && [ -n "$expected_lstart" ] || return 1
    cur_lstart=$(pid_lstart "$pid")
    cur_ppid=$(pid_ppid "$pid")
    if [ "$cur_lstart" = "$expected_lstart" ] && [ "$cur_ppid" = "$$" ]; then
        if kill -TERM "$pid" 2>/dev/null; then
            SAFE_STOP_SIGNAL="TERM"
            sleep 0.1
            if [ "$(pid_lstart "$pid")" = "$expected_lstart" ] && [ "$(pid_ppid "$pid")" = "$$" ]; then
                if kill -KILL "$pid" 2>/dev/null; then
                    SAFE_STOP_SIGNAL="KILL"
                fi
            fi
            return 0
        fi
    fi
    return 1
}

cleanup() {
    set +e
    if [ -n "$QL_PID" ]; then
        if safe_stop_owned "$QL_PID" "$QL_LSTART"; then
            wait_bounded "$QL_PID" 15 || true
        else
            wait_bounded "$QL_PID" 5 || true
        fi
    fi
    if [ -n "$LOG_PID" ]; then
        if safe_stop_owned "$LOG_PID" "$LOG_LSTART"; then
            wait_bounded "$LOG_PID" 15 || true
        else
            wait_bounded "$LOG_PID" 5 || true
        fi
    fi
    [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ] && rm -rf "$WORK_DIR"
}
trap cleanup EXIT

cp "$TARGET_FILE" "$PROBE_FILE"
# Measure the copied PROBE_FILE AFTER copying so truncation verification always matches the exact
# bytes fed to Quick Look even if TARGET_FILE grew concurrently before the copy (B9-51).
PROBE_FILE_SIZE=$(/usr/bin/stat -f '%z' "$PROBE_FILE")
if [ "$PROBE_FILE_SIZE" -le "$EXPECTED_READ_LIMIT" ]; then
    echo "❌ Copied probe file ($PROBE_FILE_SIZE bytes) does not exceed expected readLimit ($EXPECTED_READ_LIMIT bytes); cannot test truncation." >&2
    exit 1
fi

echo "Starting log stream for token $PROBE_TOKEN..."
"$LOG_BIN" stream --predicate "subsystem == \"com.markdownquicklook.app\" AND category == \"MarkdownPreview\" AND eventMessage CONTAINS \"$PROBE_TOKEN\"" --style compact --timeout 10 > "$LOG_FILE" 2> "$LOG_ERR" &
LOG_PID=$!
LOG_LSTART=$(pid_lstart_retry "$LOG_PID")

echo "Waiting for log stream to attach..."
sleep 2
if ! kill -0 "$LOG_PID" 2>/dev/null; then
    wait_bounded "$LOG_PID" 5 || true
    LOG_RC="$WAIT_EXIT_CODE"
    LOG_PID=""
    LOG_LSTART=""
    echo "❌ Log stream exited prematurely (rc=$LOG_RC): $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit 1
fi

echo "Triggering QuickLook for probe copy $PROBE_FILE (expected readLimit=$EXPECTED_READ_LIMIT)..."
"$QLMANAGE_BIN" -p "$PROBE_FILE" > /dev/null 2> "$QL_ERR" &
QL_PID=$!
QL_LSTART=$(pid_lstart_retry "$QL_PID")

echo "Waiting for preview generation..."
sleep 5

QL_RC=0
QL_STOP_SIGNAL=""
if kill -0 "$QL_PID" 2>/dev/null; then
    if safe_stop_owned "$QL_PID" "$QL_LSTART"; then
        QL_STOP_SIGNAL="$SAFE_STOP_SIGNAL"
    fi
    wait_bounded "$QL_PID" 25 || true
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
        echo "❌ qlmanage did not terminate within cleanup deadline; aborting without blocking." >&2
        QL_PID=""
        QL_LSTART=""
        exit 1
    fi
    # Always propagate reaped status; allow ONLY expected signal exit statuses caused by our own stop signal (B10-20).
    QL_RC="$WAIT_EXIT_CODE"
    if [ "$QL_RC" -eq 143 ] && { [ "$QL_STOP_SIGNAL" = "TERM" ] || [ "$QL_STOP_SIGNAL" = "KILL" ]; }; then
        QL_RC=0
    elif [ "$QL_RC" -eq 137 ] && [ "$QL_STOP_SIGNAL" = "KILL" ]; then
        QL_RC=0
    fi
else
    wait_bounded "$QL_PID" 15 || true
    QL_RC="$WAIT_EXIT_CODE"
fi
QL_PID=""
QL_LSTART=""
if [ "$QL_RC" -ne 0 ]; then
    echo "❌ qlmanage failed (rc=$QL_RC): $(cat "$QL_ERR" 2>/dev/null || true)" >&2
    exit 1
fi

echo "Waiting for log stream to finish..."
wait_bounded "$LOG_PID" "$LOG_WAIT_TICKS" || true
if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
    safe_stop_owned "$LOG_PID" "$LOG_LSTART" || true
    wait_bounded "$LOG_PID" 15 || true
    LOG_PID=""
    LOG_LSTART=""
    echo "❌ Log stream did not exit within bounded deadline: $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit 1
fi
LOG_RC="$WAIT_EXIT_CODE"
LOG_PID=""
LOG_LSTART=""
if [ "$LOG_RC" -ne 0 ]; then
    echo "❌ Log capture failed (rc=$LOG_RC): $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit 1
fi

echo "--- LOG OUTPUT ---"
cat "$LOG_FILE"

# Require a structured truncation confirmation event from THIS run matching:
# - required timestamp within [RUN_START_EPOCH - 2, now + 60]
# - subsystem/category [com.markdownquicklook.app:MarkdownPreview]
# - exact per-run probe token, valid UUID attempt, exact real readLimit for the file type, and fileSize > readLimit (B7-25).
if ! python3 - "$LOG_FILE" "$PROBE_FILE_SIZE" "$EXPECTED_READ_LIMIT" "$PROBE_TOKEN" "$RUN_START_EPOCH" <<'PY'
from __future__ import annotations

from datetime import datetime
from pathlib import Path
import re
import sys
import time

log_text = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
expected_size = int(sys.argv[2])
expected_limit = int(sys.argv[3])
expected_token = sys.argv[4]
start_epoch = int(sys.argv[5])
now_epoch = int(time.time())

uuid_pat = r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
line_re = re.compile(
    r"^(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})(?:\.\d+)?\s+\S+\s+MarkdownPreview\[\d+:\d+\]\s+"
    r"\[com\.markdownquicklook\.app:MarkdownPreview\]\s+"
    r"FluxQuickLookTruncation\s+token=(" + uuid_pat + r")\s+attempt=(" + uuid_pat + r")\s+"
    r"truncated=(true|false)\s+readLimit=(\d+)\s+fileSize=(\d+)\s*$"
)

saw_valid = False
for raw_line in log_text.splitlines():
    m = line_re.match(raw_line.strip())
    if not m:
        continue
    ts_str, token_str, _attempt_str, truncated_flag, limit_str, size_str = m.groups()
    if token_str.upper() != expected_token.upper():
        continue
    if truncated_flag != "true":
        continue
    read_limit = int(limit_str)
    file_size = int(size_str)
    if read_limit != expected_limit or file_size != expected_size or file_size <= read_limit:
        continue
    try:
        evt_epoch = int(datetime.strptime(ts_str, "%Y-%m-%d %H:%M:%S").timestamp())
    except ValueError:
        continue
    if evt_epoch < start_epoch - 2 or evt_epoch > now_epoch + 60:
        continue
    saw_valid = True
    break

if not saw_valid:
    sys.stderr.write(
        f"❌ Truncation unconfirmed: no timestamped MarkdownPreview FluxQuickLookTruncation event "
        f"matching token={expected_token}, readLimit={expected_limit}, fileSize={expected_size} (> readLimit) "
        f"found in captured logs.\n"
    )
    raise SystemExit(1)
PY
then
    exit 1
fi

echo "✅ Confirmed token-correlated truncation evidence in MarkdownPreview logs."
