#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WARMUP="${WARMUP:-3}"
ITERATIONS="${ITERATIONS:-10}"
COLD_RUNS="${COLD_RUNS:-3}"

if ! [[ "$WARMUP" =~ ^[0-9]{1,6}$ ]]; then
    echo "ERROR: WARMUP must be a non-negative integer (got '$WARMUP')" >&2
    exit 1
fi
# B33-40: Normalize validated counts to canonical base-10 integers so zero-padded values like
# 010 or 08 behave identically across JS, Swift, and QuickLook layers!
WARMUP=$((10#$WARMUP))
if ! [[ "$ITERATIONS" =~ ^[0-9]{1,6}$ ]] || (( 10#$ITERATIONS < 1 )); then
    echo "ERROR: ITERATIONS must be a positive integer >= 1 (got '$ITERATIONS')" >&2
    exit 1
fi
ITERATIONS=$((10#$ITERATIONS))
if ! [[ "$COLD_RUNS" =~ ^[0-9]{1,6}$ ]] || (( 10#$COLD_RUNS < 1 )); then
    echo "ERROR: COLD_RUNS must be a positive integer >= 1 (got '$COLD_RUNS')" >&2
    exit 1
fi
COLD_RUNS=$((10#$COLD_RUNS))

echo "═══════════════════════════════════════════════════════════"
echo "  FluxMarkdown Full Benchmark Suite"
echo "═══════════════════════════════════════════════════════════"
echo "  Warmup: $WARMUP  Warm Iterations: $ITERATIONS  Cold Runs (JS/Swift/QL): $COLD_RUNS / $COLD_RUNS / $COLD_RUNS"
echo ""

build_renderer() {
    echo "── Building web renderer..."
    (cd "$SCRIPT_DIR/../web-renderer" && npm ci --no-audit --no-fund --silent && npm run build --silent)
    echo "   ✅ Renderer built"
}

run_js_bench() {
    echo ""
    echo "── Layer 1: JS rendering benchmark"
    local bench_dir="$SCRIPT_DIR/js-bench"
    # B19: Require successful directory change, run ONLY locked `npm ci` (never falling back to
    # unlocked `npm install` or mutating the lockfile), and surface installation errors explicitly!
    (
        cd "$bench_dir"
        npm ci --no-audit --no-fund
        node bench.mjs --warmup "$WARMUP" --iterations "$ITERATIONS" --cold-warmup "$WARMUP" --cold-iterations "$COLD_RUNS"
    )
}

run_swift_bench() {
    local warmup="${WARMUP:-3}"
    local iterations="${ITERATIONS:-10}"
    local cold_runs="${COLD_RUNS:-3}"
    echo ""
    echo "── Layer 2: Swift / WKWebView rendering benchmark (warmup=$warmup, warm=$iterations, cold=$cold_runs)"
    local arch
    arch="$(uname -m)"
    # B31-33 & B32-31: Build a nonempty command array and forward validated WARMUP/ITERATIONS/COLD_RUNS
    # via TEST_RUNNER_* so RenderBenchmarkTests uses the exact requested budgets!
    local -a cmd=(
        xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug
        -destination "platform=macOS,arch=${arch}"
    )
    if [ -n "${LOCAL_DEPLOYMENT_TARGET:-}" ]; then
        cmd+=("MACOSX_DEPLOYMENT_TARGET=${LOCAL_DEPLOYMENT_TARGET}")
    fi
    cmd+=("-only-testing:MarkdownTests/RenderBenchmarkTests")
    (cd "$SCRIPT_DIR/.." && \
        unset BENCH_WARMUP BENCH_ITERATIONS BENCH_COLD_RUNS && \
        make generate >/dev/null && \
        TEST_RUNNER_BENCH_WARMUP="$warmup" \
        TEST_RUNNER_BENCH_ITERATIONS="$iterations" \
        TEST_RUNNER_BENCH_COLD_RUNS="$cold_runs" \
        "${cmd[@]}")
}

run_ql_bench() {
    echo ""
    echo "── Layer 3: QuickLook system benchmark (warmup=$WARMUP, warm=$ITERATIONS, cold_warmup=$WARMUP, cold=$COLD_RUNS)"
    bash "$SCRIPT_DIR/ql-bench/ql-bench.sh" \
        --warmup "$WARMUP" \
        --iterations "$ITERATIONS" \
        --cold-warmup "$WARMUP" \
        --cold-iterations "$COLD_RUNS"
}

print_summary() {
    local default_results_dir="$SCRIPT_DIR/results"
    local ql_results_dir="${FLUX_QL_BENCH_RESULTS_DIR:-$default_results_dir}"
    echo ""
    echo "═══════════════════════════════════════════════════════════"
    if [ "$ql_results_dir" = "$default_results_dir" ]; then
        echo "  All benchmarks complete. Results in: $default_results_dir/"
    else
        echo "  All benchmarks complete."
        echo "  JS / Swift results dir: $default_results_dir"
        echo "  QuickLook results dir:  $ql_results_dir"
    fi
    echo "═══════════════════════════════════════════════════════════"
    echo "  Files:"
    # R61 B-F19: Resolve each layer's effective output directory explicitly (including custom
    # FLUX_QL_BENCH_RESULTS_DIR) and print full paths safely without `ls | awk` space truncation.
    local path
    for path in \
        "$default_results_dir/js-bench-latest.json" \
        "$default_results_dir/swift-bench-latest.json" \
        "$ql_results_dir/ql-bench-latest.json"
    do
        if [ -f "$path" ]; then
            printf '    %s\n' "$path"
        fi
    done
    echo ""
    echo "  To compare with a previous run:"
    echo "    python3 $SCRIPT_DIR/compare.py <before.json> <after.json>"
}

build_renderer
run_js_bench
run_swift_bench
run_ql_bench
print_summary
