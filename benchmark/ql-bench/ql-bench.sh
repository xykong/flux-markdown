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
#   ./ql-bench.sh [--iterations N] [--warmup N] [--fixture PATTERN]
#   ./ql-bench.sh --iterations 10 --warmup 3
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
FIXTURE_FILTER=""

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --iterations) BENCH_RUNS="$2"; shift 2 ;;
            --warmup)     WARMUP_RUNS="$2"; shift 2 ;;
            --fixture)    FIXTURE_FILTER="$2"; shift 2 ;;
            *) echo "Unknown arg: $1"; exit 1 ;;
        esac
    done
}

parse_args "$@"

# ─── Dependencies ─────────────────────────────────────────────────────────────
command -v "$QLMANAGE_BIN" &>/dev/null || { echo "ERROR: qlmanage not found ($QLMANAGE_BIN)" >&2; exit 1; }
command -v python3         &>/dev/null || { echo "ERROR: python3 not found" >&2; exit 1; }
command -v bc              &>/dev/null || { echo "ERROR: bc not found" >&2; exit 1; }

# B31-35: Create an exclusive private temporary directory via mktemp -d and install the cleanup
# trap ONLY after creation succeeds so PID recycling can never touch or delete an unowned directory!
mkdir -p "$RESULTS_DIR"
TEMP_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/ql-bench.XXXXXX")
cleanup_temp_dir() {
    if [[ -n "${TEMP_DIR:-}" && -d "$TEMP_DIR" && ! -L "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup_temp_dir EXIT

# ─── Reset QuickLook cache (B31-34: require both resets to succeed boundedly) ──
reset_ql_cache() {
    python3 - "$QLMANAGE_BIN" "$QL_SAMPLE_TIMEOUT" "$QL_RESET_SLEEP" <<'PYEOF'
import os, signal, subprocess, sys, time

ql_bin = sys.argv[1]
timeout_s = float(sys.argv[2])
sleep_s = float(sys.argv[3])

def run_bounded(argv: list[str], label: str) -> None:
    proc = subprocess.Popen(
        argv,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        _, err = proc.communicate(timeout=timeout_s)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            pass
        try:
            proc.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            proc.wait(timeout=2.0)
        raise SystemExit(f"ERROR: QuickLook cache reset ({label}) timed out after {timeout_s}s")
    if proc.returncode != 0:
        detail = (err or b"").decode("utf-8", "replace").strip()
        raise SystemExit(f"ERROR: QuickLook cache reset ({label}) failed (rc={proc.returncode}): {detail}")

run_bounded([ql_bin, "-r"], "qlmanage -r")
run_bounded([ql_bin, "-r", "cache"], "qlmanage -r cache")
if sleep_s > 0:
    time.sleep(sleep_s)
PYEOF
}

# ─── Measure qlmanage -t for one file, requiring rc=0 and a fresh nonempty PNG (B31-34) ──
measure_one() {
    local filepath="$1"
    local out_dir="$2"
    python3 - "$QLMANAGE_BIN" "$THUMBNAIL_SIZE" "$out_dir" "$filepath" "$QL_SAMPLE_TIMEOUT" <<'PYEOF'
import os, signal, stat, subprocess, sys, tempfile, time
from pathlib import Path

ql_bin, size, out_dir, filepath, timeout_raw = sys.argv[1:6]
timeout_s = float(timeout_raw)
sample_dir = Path(tempfile.mkdtemp(prefix="sample-", dir=out_dir))
try:
    t0 = time.monotonic_ns()
    proc = subprocess.Popen(
        [ql_bin, "-t", "-s", size, "-o", str(sample_dir), filepath],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        _, err = proc.communicate(timeout=timeout_s)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            pass
        try:
            proc.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            proc.wait(timeout=2.0)
        raise SystemExit(f"ERROR: qlmanage -t timed out after {timeout_s}s for {filepath}")
    elapsed_ms = (time.monotonic_ns() - t0) / 1_000_000.0
    if proc.returncode != 0:
        detail = (err or b"").decode("utf-8", "replace").strip()
        raise SystemExit(f"ERROR: qlmanage -t failed (rc={proc.returncode}) for {filepath}: {detail}")
    pngs = []
    for entry in sorted(sample_dir.iterdir()):
        if not entry.name.lower().endswith(".png"):
            continue
        st = os.lstat(entry)
        if stat.S_ISREG(st.st_mode) and st.st_size > 0:
            pngs.append(entry)
    if not pngs:
        raise SystemExit(f"ERROR: qlmanage -t exited 0 without producing a nonempty PNG thumbnail for {filepath}")
    print(f"{elapsed_ms:.3f}")
finally:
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
}

# ─── Python stats (portable, no jq needed) ────────────────────────────────────
compute_stats_json() {
    local samples_csv="$1"
    python3 - "$samples_csv" <<'PYEOF'
import sys, json, math

csv = sys.argv[1]
samples = [float(x) for x in csv.split(',') if x.strip()]
if not samples:
    print('{}')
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
    'n': n,
    'mean': round(mean, 3),
    'median': round(pct(50), 3),
    'p95': round(pct(95), 3),
    'p99': round(pct(99), 3),
    'min': round(samples_sorted[0], 3),
    'max': round(samples_sorted[-1], 3),
    'stddev': round(stddev, 3),
    'cv': round(stddev / mean, 4) if mean > 0 else 0,
}
print(json.dumps(result))
PYEOF
}

# ─── Benchmark one fixture ─────────────────────────────────────────────────────
log() { echo "$*" >&2; }

benchmark_fixture() {
    local filepath="$1"
    local fixture_name
    fixture_name=$(basename "$filepath")
    local size_kb
    size_kb=$(( $(wc -c < "$filepath") / 1024 ))

    log ""
    log "  📄 $fixture_name (${size_kb}KB)"

    local cold_samples=()
    local warm_samples=()

    local cold_out="$TEMP_DIR/cold"
    mkdir -p "$cold_out"

    local cold_warmup=3
    log "     Cold runs ($cold_warmup warmup + $BENCH_RUNS measured)..."
    for ((i=0; i < cold_warmup + BENCH_RUNS; i++)); do
        reset_ql_cache
        local ms
        ms=$(measure_one "$filepath" "$cold_out")
        rm -f "$cold_out"/*.png 2>/dev/null || true

        if ((i < cold_warmup)); then
            log "     [warmup-${i}] ${ms}ms"
        else
            idx=$((i - cold_warmup))
            log "     [cold-${idx}] ${ms}ms"
            cold_samples+=("$ms")
            if ((idx + 1 >= BENCH_RUNS)); then break; fi
        fi
    done

    log "     Warm runs ($WARMUP_RUNS warmup + $BENCH_RUNS measured)..."
    local warm_out="$TEMP_DIR/warm"
    mkdir -p "$warm_out"

    for ((i=0; i < WARMUP_RUNS; i++)); do
        local ms
        ms=$(measure_one "$filepath" "$warm_out")
        rm -f "$warm_out"/*.png 2>/dev/null || true
        log "     [warmup-${i}] ${ms}ms"
    done

    for ((i=0; i < BENCH_RUNS; i++)); do
        local ms
        ms=$(measure_one "$filepath" "$warm_out")
        rm -f "$warm_out"/*.png 2>/dev/null || true
        log "     [warm-${i}] ${ms}ms"
        warm_samples+=("$ms")
    done

    local cold_csv
    cold_csv=$(IFS=','; echo "${cold_samples[*]}")
    local warm_csv
    warm_csv=$(IFS=','; echo "${warm_samples[*]}")

    local cold_stats warm_stats
    cold_stats=$(compute_stats_json "$cold_csv")
    warm_stats=$(compute_stats_json "$warm_csv")

    echo "$fixture_name|$size_kb|$cold_stats|$warm_stats"
}

# ─── Main ─────────────────────────────────────────────────────────────────────
echo "═══════════════════════════════════════════════════════════"
echo "  FluxMarkdown QuickLook System Benchmark (Layer 3)"
echo "═══════════════════════════════════════════════════════════"
echo "  Fixtures:   $FIXTURES_DIR"
echo "  Warmup:     $WARMUP_RUNS runs"
echo "  Bench runs: $BENCH_RUNS runs"
echo "  QL reset:   qlmanage -r (before each cold run)"
echo ""

FIXTURE_FILES=()
if [[ -z "${FIXTURE_FILTER}" ]]; then
    while IFS= read -r f; do
        [[ -n "$f" ]] && FIXTURE_FILES+=("$f")
    done < <(find "$FIXTURES_DIR" \( -name "*.md" -o -name "*.tsv" \) | sort)
else
    while IFS= read -r f; do
        [[ -n "$f" ]] && FIXTURE_FILES+=("$f")
    done < <(find "$FIXTURES_DIR" -name "*${FIXTURE_FILTER}*" | sort)
fi

if [[ ${#FIXTURE_FILES[@]} -eq 0 ]]; then
    echo "ERROR: No fixture files found in $FIXTURES_DIR"
    exit 1
fi

echo "  Fixtures: $(basename -a "${FIXTURE_FILES[@]}" | tr '\n' ' ')"
echo ""

declare -a fixture_results=()

for filepath in "${FIXTURE_FILES[@]}"; do
    row=$(benchmark_fixture "$filepath")
    fixture_results+=("$row")
done

echo ""
echo "═══════════════════════════════════════════════════════════"
echo "  Results Summary (qlmanage wall-clock ms)"
echo "═══════════════════════════════════════════════════════════"
printf "  %-24s %6s %10s %10s %10s %10s\n" "Fixture" "Size" "Cold p50" "Cold p95" "Warm p50" "Warm p95"
echo "  $(printf '─%.0s' {1..76})"

for row in "${fixture_results[@]}"; do
    IFS='|' read -r fname size_kb cold_stats warm_stats <<< "$row"
    cold_p50=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d.get('median',0))" "$cold_stats")
    cold_p95=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d.get('p95',0))" "$cold_stats")
    warm_p50=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d.get('median',0))" "$warm_stats")
    warm_p95=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d.get('p95',0))" "$warm_stats")
    printf "  %-24s %5sKB %9sms %9sms %9sms %9sms\n" \
        "$fname" "$size_kb" "$cold_p50" "$cold_p95" "$warm_p50" "$warm_p95"
done

# ─── Save JSON results atomically ONLY after all fixtures succeed (B31-34) ────
TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
OUT_FILE="$RESULTS_DIR/ql-bench-${TIMESTAMP}.json"
LATEST_FILE="$RESULTS_DIR/ql-bench-latest.json"

python3 - "$OUT_FILE" "$LATEST_FILE" "${fixture_results[@]}" <<'PYEOF'
import datetime, json, os, sys, tempfile
from pathlib import Path

out_file = Path(sys.argv[1])
latest_file = Path(sys.argv[2])
rows = sys.argv[3:]
results = []
for row in rows:
    parts = row.split('|', 3)
    if len(parts) != 4:
        raise SystemExit(f"ERROR: malformed benchmark row: {row!r}")
    fname, size_kb, cold_json, warm_json = parts
    cold = json.loads(cold_json)
    warm = json.loads(warm_json)
    if not cold or not warm:
        raise SystemExit(f"ERROR: missing stats for fixture {fname}")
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
    },
    'results': results,
}
payload = (json.dumps(report, indent=2) + "\n").encode("utf-8")

def write_atomic(target: Path, data: bytes) -> None:
    fd, tmp = tempfile.mkstemp(prefix=f".{target.name}.", suffix=".tmp", dir=str(target.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

write_atomic(out_file, payload)
write_atomic(latest_file, payload)
PYEOF

echo ""
echo "  ✅ Results saved to:"
echo "     $OUT_FILE"
echo "     $LATEST_FILE (latest)"
