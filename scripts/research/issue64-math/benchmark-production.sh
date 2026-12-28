#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# R46 F-05: Strip ALL inherited FLUX_MATH_PROBE_* environment variables (including
# FLUX_MATH_PROBE_SNAPSHOT and FLUX_MATH_PROBE_CLOSE_WAIT) so an unrelated experiment's
# environment can never alter timings or overwrite an external file!
CAPTURE_SNAPSHOT=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --snapshot)
      CAPTURE_SNAPSHOT=true
      shift
      ;;
    *)
      echo "Usage: $0 [--snapshot]" >&2
      exit 2
      ;;
  esac
done
while IFS='=' read -r _k _; do
  case "$_k" in
    FLUX_MATH_PROBE_*) unset "$_k" ;;
  esac
done < <(env)
MATH_BENCH=$(mktemp -d "${TMPDIR:-/tmp}/flux-issue64-production-bench.XXXXXX")
swiftc "$PROJECT_ROOT/Tests/Support/TestWindowPolicy.swift" "$PROJECT_ROOT/Sources/Shared/RendererBundleSchemeHandler.swift" "$PROJECT_ROOT/scripts/research/issue64-math/main.swift" -o "$MATH_BENCH/probe"
PROBE_CMD=("$MATH_BENCH/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/research/issue64-math/benchmark-production.js" "$PROJECT_ROOT/Tests/fixtures/issues/64/markdown-preview-test.md" 175)
if [ "$CAPTURE_SNAPSHOT" = true ]; then
  # Allocate a fresh non-existing destination strictly inside this run's private directory.
  FLUX_MATH_PROBE_SNAPSHOT="$MATH_BENCH/snapshot-$$.png" "${PROBE_CMD[@]}" > "$MATH_BENCH/results.json" 2> "$MATH_BENCH/run.log"
else
  "${PROBE_CMD[@]}" > "$MATH_BENCH/results.json" 2> "$MATH_BENCH/run.log"
fi
python3 - "$MATH_BENCH/results.json" <<'PY'
import json, math, sys
results = json.load(open(sys.argv[1]))
for count in ['100', '1000']:
    samples = sorted(results[count]['samples'])
    if len(samples) != 30:
        raise SystemExit(f'Expected 30 samples for count={count}, got {len(samples)}')
    print(count, 'items p50/p95 ms:', samples[14], samples[math.ceil(.95 * len(samples)) - 1], 'DOM bytes:', results[count]['domBytes'])
PY
printf 'Production benchmark evidence: %s\n' "$MATH_BENCH"
