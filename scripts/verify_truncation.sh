#!/bin/bash
# Verify Quick Look truncation logging against a real large Markdown fixture (B5-27).
set -euo pipefail

TARGET_FILE="${1:-large_test.md}"
if [ ! -f "$TARGET_FILE" ]; then
    echo "❌ Input Markdown file not found: $TARGET_FILE" >&2
    echo "Usage: $0 [path/to/large.md]" >&2
    exit 2
fi

TARGET_FILE_SIZE=$(/usr/bin/stat -f '%z' "$TARGET_FILE")
RUN_START_EPOCH=$(date +%s)

LOG_BIN="${FLUX_LOG_BIN:-/usr/bin/log}"
QLMANAGE_BIN="${FLUX_QLMANAGE_BIN:-qlmanage}"
LOG_FILE=$(mktemp "${TMPDIR:-/tmp}/flux-truncation-verify.XXXXXX.log")
LOG_ERR=$(mktemp "${TMPDIR:-/tmp}/flux-truncation-verify.XXXXXX.stderr")
QL_ERR=$(mktemp "${TMPDIR:-/tmp}/flux-truncation-verify.XXXXXX.ql.stderr")
LOG_PID=""
QL_PID=""

cleanup() {
    set +e
    if [ -n "$QL_PID" ] && kill -0 "$QL_PID" 2>/dev/null; then
        kill "$QL_PID" 2>/dev/null || true
        wait "$QL_PID" 2>/dev/null || true
    fi
    if [ -n "$LOG_PID" ] && kill -0 "$LOG_PID" 2>/dev/null; then
        kill "$LOG_PID" 2>/dev/null || true
        wait "$LOG_PID" 2>/dev/null || true
    fi
    rm -f "$LOG_FILE" "$LOG_ERR" "$QL_ERR"
}
trap cleanup EXIT

echo "Starting log stream..."
"$LOG_BIN" stream --predicate 'subsystem == "com.markdownquicklook.app" AND category == "MarkdownPreview"' --style compact --timeout 10 > "$LOG_FILE" 2> "$LOG_ERR" &
LOG_PID=$!

echo "Waiting for log stream to attach..."
sleep 2
if ! kill -0 "$LOG_PID" 2>/dev/null; then
    LOG_RC=0
    wait "$LOG_PID" || LOG_RC=$?
    LOG_PID=""
    echo "❌ Log stream exited prematurely (rc=$LOG_RC): $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit 1
fi

echo "Triggering QuickLook for $TARGET_FILE..."
"$QLMANAGE_BIN" -p "$TARGET_FILE" > /dev/null 2> "$QL_ERR" &
QL_PID=$!

echo "Waiting for preview generation..."
sleep 5

QL_RC=0
if kill -0 "$QL_PID" 2>/dev/null; then
    kill "$QL_PID" 2>/dev/null || true
    wait "$QL_PID" 2>/dev/null || true
else
    wait "$QL_PID" || QL_RC=$?
fi
QL_PID=""
if [ "$QL_RC" -ne 0 ]; then
    echo "❌ qlmanage failed (rc=$QL_RC): $(cat "$QL_ERR" 2>/dev/null || true)" >&2
    exit 1
fi

echo "Waiting for log stream to finish..."
LOG_RC=0
wait "$LOG_PID" || LOG_RC=$?
LOG_PID=""
if [ "$LOG_RC" -ne 0 ]; then
    echo "❌ Log capture failed (rc=$LOG_RC): $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit 1
fi

echo "--- LOG OUTPUT ---"
cat "$LOG_FILE"

# Require a structured truncation confirmation event from this session matching the actual file size
# and proving fileSize > readLimit with truncated=true (never matching unrelated window/UI logs, P2-12).
if ! python3 - "$LOG_FILE" "$TARGET_FILE_SIZE" "$RUN_START_EPOCH" <<'PY'
from __future__ import annotations

from datetime import datetime
from pathlib import Path
import re
import sys

log_text = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
expected_size = int(sys.argv[2])
start_epoch = int(sys.argv[3])

event_re = re.compile(r"FluxQuickLookTruncation\s+truncated=(true|false)\s+readLimit=(\d+)\s+fileSize=(\d+)")
ts_re = re.compile(r"^(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})")

saw_valid = False
for line in log_text.splitlines():
    m = event_re.search(line)
    if not m:
        continue
    truncated_flag, limit_str, size_str = m.group(1), m.group(2), m.group(3)
    if truncated_flag != "true":
        continue
    read_limit = int(limit_str)
    file_size = int(size_str)
    if read_limit <= 0 or file_size != expected_size or file_size <= read_limit:
        continue
    ts_m = ts_re.match(line.strip())
    if ts_m:
        try:
            evt_epoch = int(datetime.strptime(ts_m.group(1), "%Y-%m-%d %H:%M:%S").timestamp())
            if evt_epoch < start_epoch - 2:
                continue
        except ValueError:
            continue
    saw_valid = True
    break

if not saw_valid:
    sys.stderr.write(
        f"❌ Truncation unconfirmed: no structured FluxQuickLookTruncation truncated=true event "
        f"matching fileSize={expected_size} (> readLimit) found in captured MarkdownPreview logs.\n"
    )
    raise SystemExit(1)
PY
then
    exit 1
fi

echo "✅ Confirmed truncation evidence in MarkdownPreview logs."
