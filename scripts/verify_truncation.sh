#!/bin/bash
# Verify Quick Look truncation logging against a real large Markdown fixture (B5-27).
set -euo pipefail

TARGET_FILE="${1:-large_test.md}"
if [ ! -f "$TARGET_FILE" ]; then
    echo "❌ Input Markdown file not found: $TARGET_FILE" >&2
    echo "Usage: $0 [path/to/large.md]" >&2
    exit 2
fi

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

if ! grep -Eqi 'truncat|preview limit|large file|window' "$LOG_FILE"; then
    echo "❌ Truncation unconfirmed: no truncation evidence found in captured MarkdownPreview logs." >&2
    exit 1
fi

echo "✅ Confirmed truncation evidence in MarkdownPreview logs."
