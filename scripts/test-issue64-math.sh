#!/bin/bash
set -euo pipefail
PROJECT_ROOT=$(cd "$(dirname "$0")/.." && pwd)
ISSUE64_EVIDENCE_ROOT="$PROJECT_ROOT/build/issue64-validation"
mkdir -p "$ISSUE64_EVIDENCE_ROOT"
ISSUE64_RUN=$(mktemp -d "$ISSUE64_EVIDENCE_ROOT/run.XXXXXX")
trap 'printf "Issue 64 validation failed; inspect logs in %s\n" "$ISSUE64_RUN" >&2' ERR
printf 'Issue 64 evidence directory: %s\n' "$ISSUE64_RUN"
cd "$PROJECT_ROOT"
python3 - "$ISSUE64_RUN" <<'PY'
from pathlib import Path
import json, hashlib, base64, sys
root=Path.cwd(); out=Path(sys.argv[1]); fixture=root/'Tests/fixtures/issues/64'
manifest=json.loads((root/'docs/research/issue64/manifest.json').read_text())
for entry in manifest['files']:
    data=(fixture/entry['path']).read_bytes()
    if len(data)!=entry['bytes'] or hashlib.sha256(data).hexdigest()!=entry['sha256']:
        raise SystemExit(f"Fixture checksum/size mismatch: {entry['path']}")
original=(fixture/'markdown-preview-test.md').read_text()
cases=json.loads((root/'docs/research/issue64/math-cases.json').read_text())
section=original[original.index('## 10 ·'):original.index('<a id="diagrams">')]
valid='\n'.join(line for line in section.splitlines() if 'unknownMarkdownPreviewCommand' not in line)
valid=next(c['tex'] for c in cases if c['id']=='M13')+'\n\n'+valid
svg=base64.b64encode((fixture/'markdown-preview-test-assets/sample.svg').read_bytes()).decode()
payload={'original':original,'valid':valid,'invalid':r'$\unknownMarkdownPreviewCommand{x}$','imageData':{'markdown-preview-test-assets/sample.svg':'data:image/svg+xml;base64,'+svg}}
(out/'input.json').write_text(json.dumps(payload))
PY
npm run --prefix web-renderer build > "$ISSUE64_RUN/build.log" 2>&1
npm test --prefix web-renderer -- --runInBand --silent > "$ISSUE64_RUN/jest.log" 2>&1
swiftc Tests/Support/TestWindowPolicy.swift Sources/Shared/RendererBundleSchemeHandler.swift scripts/research/issue64-math/main.swift -o "$ISSUE64_RUN/probe"
FLUX_MATH_PROBE_TRACE_RESOURCES=1 FLUX_MATH_PROBE_MISSING_APIS=1 "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/issue64/math-first-load-compat.js" "$ISSUE64_RUN/input.json" 45 > "$ISSUE64_RUN/first-load-compat.json" 2> "$ISSUE64_RUN/first-load-compat.log"
python3 - "$ISSUE64_RUN" <<'PYCOMPAT'
from pathlib import Path
import sys
lines=(Path(sys.argv[1])/'first-load-compat.log').read_text().splitlines()
removed=next(i for i,line in enumerate(lines) if 'COMPAT_APIS_REMOVED_AT_DOCUMENT_START' in line)
ready=next(i for i,line in enumerate(lines) if 'COMPAT_BOOTSTRAP_READY_BEFORE_FIRST_MATH' in line)
engine=[i for i,line in enumerate(lines) if line.startswith('RESOURCE_REQUEST math-engine-')]
glyph=[i for i,line in enumerate(lines) if line.startswith('RESOURCE_REQUEST double-struck-')]
if not (engine and glyph and removed<ready<min(engine) and ready<min(glyph)):
    raise SystemExit('Compatibility/import ordering not proven')
PYCOMPAT
"$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/issue64/math-resource-boundary.js" "$ISSUE64_RUN/input.json" 45 > "$ISSUE64_RUN/math-resource-boundary.json" 2> "$ISSUE64_RUN/math-resource-boundary.log"
if [ ! -r "$ISSUE64_RUN/math-resource-boundary.log" ]; then
    printf 'Missing math-resource-boundary.log\n' >&2
    exit 1
fi
if grep -Fq 'FORBIDDEN_MATH_RESOURCE_REQUEST' "$ISSUE64_RUN/math-resource-boundary.log"; then
    printf 'Unsupported mathematical image initiated a resource request\n' >&2
    exit 1
fi
python3 scripts/issue64/verify-math-resource-http.py "$ISSUE64_RUN/probe" "$PROJECT_ROOT/web-renderer/dist" "$ISSUE64_RUN/http-resource-boundary" > "$ISSUE64_RUN/http-resource-boundary-run.log" 2>&1
for ISSUE64_WIDTH in 320 600 960; do
    for ISSUE64_ZOOM in 1 2; do
        for ISSUE64_THEME in light dark; do
            FLUX_MATH_PROBE_WIDTH="$ISSUE64_WIDTH" FLUX_MATH_PROBE_ZOOM="$ISSUE64_ZOOM" FLUX_MATH_PROBE_THEME="$ISSUE64_THEME" "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/issue64/math-layout.js" "$ISSUE64_RUN/input.json" 45 > "$ISSUE64_RUN/layout-$ISSUE64_WIDTH-$ISSUE64_ZOOM-$ISSUE64_THEME.json" 2> "$ISSUE64_RUN/layout-$ISSUE64_WIDTH-$ISSUE64_ZOOM-$ISSUE64_THEME.log"
        done
    done
done
python3 scripts/issue64/asset-closure.py > "$ISSUE64_RUN/asset-closure.json"
"$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/issue64/asset-closure.js" "$ISSUE64_RUN/asset-closure.json" 60 > "$ISSUE64_RUN/asset-runtime.json" 2> "$ISSUE64_RUN/asset-runtime.log"
python3 - "$ISSUE64_RUN" <<'PY'
from pathlib import Path
import json, shutil, subprocess, sys
out=Path(sys.argv[1]);fault=out/'missing-glyph-bundle'
shutil.copytree('web-renderer/dist',fault)
modules=json.loads((out/'asset-closure.json').read_text())['modules']
missing=next(name for name in modules if Path(name).name.startswith('double-struck-'))
(fault/missing).unlink()
result=subprocess.run([sys.executable,'scripts/issue64/asset-closure.py',str(fault)],capture_output=True,text=True)
if not (result.returncode and 'Missing or escaping bundled resource' in result.stderr):
    raise SystemExit('Missing glyph escaped static verification')
(out/'asset-fault-static.log').write_text(result.stderr)
PY
if "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$ISSUE64_RUN/missing-glyph-bundle" "$PROJECT_ROOT/scripts/issue64/asset-closure.js" "$ISSUE64_RUN/asset-closure.json" 30 > "$ISSUE64_RUN/asset-fault-runtime.json" 2> "$ISSUE64_RUN/asset-fault-runtime.log"; then
    printf 'Missing glyph escaped native module verification\n' >&2
    exit 1
fi
if [ ! -r "$ISSUE64_RUN/asset-fault-runtime.log" ] || ! grep -Eqi 'Importing a module script failed|Failed to fetch dynamically imported module|error loading dynamically imported module' "$ISSUE64_RUN/asset-fault-runtime.log"; then
    printf 'Native glyph fault failed for an unexpected reason\n' >&2
    exit 1
fi
FLUX_MATH_PROBE_FEEDBACK_RECORDING=1 "$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$ISSUE64_RUN/missing-glyph-bundle" "$PROJECT_ROOT/scripts/issue64/resource-failure.js" "$ISSUE64_RUN/asset-closure.json" 30 > "$ISSUE64_RUN/resource-failure.json" 2> "$ISSUE64_RUN/resource-failure.log"
"$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/issue64/math-reference-geometry.js" "$ISSUE64_RUN/input.json" 45 > "$ISSUE64_RUN/reference-geometry.json" 2> "$ISSUE64_RUN/reference-geometry.log"
"$ISSUE64_RUN/probe" 'flux-renderer://bundle/index.html' "$PROJECT_ROOT/web-renderer/dist" "$PROJECT_ROOT/scripts/issue64/production-corpus.js" "$ISSUE64_RUN/input.json" 90 > "$ISSUE64_RUN/production.json" 2> "$ISSUE64_RUN/production.log"
python3 - "$ISSUE64_RUN" <<'PY'
from pathlib import Path
import json,sys
out=Path(sys.argv[1]);result=json.loads((out/'production.json').read_text());html=result.pop('html');(out/'export.html').write_text(html)
if '<head>' not in html:
    raise SystemExit('Exported HTML missing <head>')
csp='<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; style-src \'unsafe-inline\'; img-src data:; font-src \'none\'">'
(out/'offline.html').write_text(html.replace('<head>','<head>'+csp,1))
(out/'production-summary.json').write_text(json.dumps(result,indent=2)+'\n')
PY
"$ISSUE64_RUN/probe" 'flux-renderer://bundle/offline.html' "$ISSUE64_RUN" "$PROJECT_ROOT/scripts/issue64/offline-export.js" "$ISSUE64_RUN/input.json" 30 > "$ISSUE64_RUN/offline.json" 2> "$ISSUE64_RUN/offline.log"
python3 - "$ISSUE64_RUN" <<'PY'
from pathlib import Path
import json,sys,subprocess,hashlib
out=Path(sys.argv[1])
if 'CSP ' in (out/'offline.log').read_text():
    raise SystemExit('Offline export requested blocked resources')
report={'sourceCommit':subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),'platform':subprocess.check_output(['sw_vers','-productVersion'],text=True).strip(),'architecture':subprocess.check_output(['uname','-m'],text=True).strip(),'bundleIndexSha256':hashlib.sha256(Path('web-renderer/dist/index.html').read_bytes()).hexdigest(),'production':json.loads((out/'production-summary.json').read_text()),'offline':json.loads((out/'offline.json').read_text()),'notCovered':['actual selected App/QuickLook/Finder UI','VoiceOver speech','PDF visual inspection','memory acceptance','independent reviewer sign-off']}
report['assetClosure']={'static':json.loads((out/'asset-closure.json').read_text()),'native':json.loads((out/'asset-runtime.json').read_text()),'missingGlyphDetected':{'static':True,'native':True}}
report['resourceFailure']=json.loads((out/'resource-failure.json').read_text())
report['mathResourceBoundary']=json.loads((out/'math-resource-boundary.json').read_text())
report['mathResourceBoundary']['sentinelResourceRequests']=(out/'math-resource-boundary.log').read_text().count('FORBIDDEN_MATH_RESOURCE_REQUEST')
report['mathResourceHTTP']=json.loads((out/'http-resource-boundary/report.json').read_text())
report['mathLayout']=[case for path in sorted(out.glob('layout-*.json')) for case in json.loads(path.read_text())['cases']]
report['unverifiedOutOfScope']=[
    'macOS 11 runtime: waived per maintainer decision (2026-11-09)',
    'Intel (x86_64) hardware runtime: pending separate validation on an Intel device (required per AGENTS.md)',
]
report['referenceGeometry']=json.loads((out/'reference-geometry.json').read_text())
report['firstLoadCompatibility']=json.loads((out/'first-load-compat.json').read_text())
report['nativeInteractiveSuite']='pending'
report['worktreeDirty']=bool(subprocess.check_output(['git','status','--porcelain'],text=True).strip())
report['validationSourceHashes']={name:hashlib.sha256(Path(name).read_bytes()).hexdigest() for name in ['scripts/test-issue64-math.sh','scripts/issue64/asset-closure.py','scripts/issue64/asset-closure.js','scripts/issue64/resource-failure.js','scripts/research/issue64-math/main.swift','web-renderer/vite.config.ts']}
(out/'report.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
print('PASS noninteractive renderer and standalone-HTML checks; native interaction remains pending')
print('Evidence:',out)
print('Not covered by this runner:',', '.join(report['notCovered']))
PY
if env -u FLUX_WEBKIT_CASE_FILTER scripts/test-renderer-webkit.sh > "$ISSUE64_RUN/native-suite.log" 2>&1; then
    ISSUE64_NATIVE_STATUS=passed
else
    ISSUE64_NATIVE_STATUS=failed
fi
python3 - "$ISSUE64_RUN" "$ISSUE64_NATIVE_STATUS" <<'PYNATIVE'
from pathlib import Path
import json,sys
out=Path(sys.argv[1]);p=out/'report.json';report=json.loads(p.read_text());status=sys.argv[2]
if status=='failed' and any(reason in (out/'native-suite.log').read_text() for reason in [
    'Environment: native test window did not become active',
    'Environment: foreground test interaction is disabled by window policy',
    'Environment: required test display is unavailable or too small',
    'Environment: test window could not acquire focus',
    'Foreground WebKit document did not receive focus',
    'window did not become key/active',
]):status='blocked-environment'
report['nativeInteractiveSuite']=status
p.write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
print('Native interactive suite:',status)
PYNATIVE
test "$ISSUE64_NATIVE_STATUS" = passed
printf 'PASS complete current-machine renderer suite: %s\n' "$ISSUE64_RUN"
