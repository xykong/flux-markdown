#!/usr/bin/env bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
MATH_LAB=$(mktemp -d "${TMPDIR:-/tmp}/flux-issue64-design.XXXXXX")
cp "$PROJECT_ROOT/scripts/research/issue64-math/"{package.json,package-lock.json,compare.js,compare.py,contracts.mjs,svg.html,chtml.html,main.swift} "$MATH_LAB/"
cp "$PROJECT_ROOT/docs/research/issue64/math-cases.json" "$MATH_LAB/cases.json"
# B25-38: Validate & instrument RendererBundleSchemeHandler.swift BEFORE npm dependency setup,
# matching the current readBoundedResource `.success(let data):` delivery contract!
python3 - "$PROJECT_ROOT" "$MATH_LAB" <<'PY'
from pathlib import Path
import sys
handler_path = Path(sys.argv[1]) / 'Sources/Shared/RendererBundleSchemeHandler.swift'
source = handler_path.read_text(encoding='utf-8')
needle = 'case .success(let data):\n                    let response = self.buildResponse(for: url, fileURL: fileURL, data: data)'
count = source.count(needle)
if count != 1:
    raise SystemExit(
        f'Expected exactly 1 occurrence of instrumentation hook in {handler_path} (got {count})'
    )
replacement = (
    needle
    + '\n                    fputs("ASSET \\(data.count) \\(url.absoluteString)\\n", stderr)'
)
(Path(sys.argv[2]) / 'RendererBundleSchemeHandler.swift').write_text(
    source.replace(needle, replacement, 1),
    encoding='utf-8',
)
PY
(cd "$MATH_LAB" && npm ci --ignore-scripts --no-audit --no-fund)
swiftc "$PROJECT_ROOT/Tests/Support/TestWindowPolicy.swift" "$MATH_LAB/RendererBundleSchemeHandler.swift" "$MATH_LAB/main.swift" -o "$MATH_LAB/probe-traced"
FLUX_MATH_PROBE_WIDTH=960 FLUX_MATH_PROBE_ZOOM=1 FLUX_MATH_PROBE_THEME=system python3 "$MATH_LAB/compare.py"
node "$MATH_LAB/contracts.mjs"
printf 'Design research evidence: %s\n' "$MATH_LAB"
