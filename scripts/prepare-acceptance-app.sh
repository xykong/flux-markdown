#!/bin/bash
# Produce a locally signed acceptance bundle without changing release/build numbers.
set -euo pipefail
[ "$#" -eq 2 ] || [ "$#" -eq 3 ] || { echo 'Usage: prepare-acceptance-app.sh BUILT_APP OUTPUT_APP [Debug|Release]' >&2; exit 2; }
source_app="$1"
output_app="$2"
configuration="${3:-Debug}"
case "$configuration" in
    Debug) app_entitlements=Sources/Markdown/Markdown.entitlements; preview_entitlements=Sources/MarkdownPreview/MarkdownPreview.entitlements ;;
    Release) app_entitlements=Sources/Markdown/MarkdownRelease.entitlements; preview_entitlements=Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements ;;
    *) echo 'Configuration must be Debug or Release' >&2; exit 2 ;;
esac
[ ! -e "$output_app" ] && [ ! -L "$output_app" ] || { echo 'Output already exists' >&2; exit 2; }
# B28-06: Resolve prospective output against existing ancestors BEFORE any mkdir and reject
# equality or containment inside the source bundle (including through symlinked parent aliases)!
python3 - "$source_app" "$output_app" <<'PY_CHK_OVERLAP'
import os, sys
from pathlib import Path

def resolve_prospective(raw: str) -> Path:
    p = Path(raw).expanduser()
    if not p.is_absolute():
        p = Path.cwd() / p
    # Walk up until longest existing ancestor, resolve symlinks there, then re-append remaining parts.
    tail: list[str] = []
    cur = p
    while True:
        if cur.exists() or cur.is_symlink():
            base = cur.resolve()
            for part in reversed(tail):
                base = base / part
            return Path(os.path.normpath(str(base)))
        parent = cur.parent
        if parent == cur:
            return Path(os.path.normpath(str(p)))
        tail.append(cur.name)
        cur = parent

src_raw, out_raw = sys.argv[1:3]
src_path = Path(src_raw).expanduser()
if not src_path.is_absolute():
    src_path = Path.cwd() / src_path
if not src_path.is_dir():
    sys.exit(f"Source app bundle does not exist: {src_raw}")
src_real = src_path.resolve()
out_real = resolve_prospective(out_raw)
if out_real == src_real or src_real in out_real.parents or out_real in src_real.parents:
    sys.exit(f"Output path {out_raw!r} ({out_real}) overlaps source bundle {src_raw!r} ({src_real}); refusing to write inside source.")
PY_CHK_OVERLAP
output_parent=$(dirname "$output_app")
mkdir -p "$output_parent"
stage_dir=""
entitlements=""
cleanup() {
    [ -n "$entitlements" ] && rm -f "$entitlements" || true
    [ -n "$stage_dir" ] && rm -rf "$stage_dir" || true
}
trap cleanup EXIT
stage_dir=$(umask 077 && mktemp -d "$output_parent/.flux-acceptance-stage.XXXXXX")
staged_app="$stage_dir/$(basename "$output_app")"
entitlements=$(umask 077 && mktemp "$stage_dir/preview-entitlements.XXXXXX")

# Stage copy, plist edits, nested bundle checks, signing, and strict deep verification
# inside a private staging directory before atomically placing at output_app (B9-24).
/usr/bin/ditto "$source_app" "$staged_app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$staged_app/Contents/Info.plist")
display="$version-dev-$(date '+%Y%m%d-%H%M%S')"
for info in "$staged_app/Contents/Info.plist" "$staged_app/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist"; do
    /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $display" "$info" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $display" "$info"
done
# Expand $HOME safely via plistlib (never sed) so paths containing `&` or non-ASCII chars never corrupt XML (B7-20).
python3 - "$preview_entitlements" "$entitlements" "$HOME" <<'PY_ENT'
import plistlib, sys
from pathlib import Path

src, dst, home = sys.argv[1:4]
with Path(src).open("rb") as f:
    data = plistlib.load(f)

def expand(val):
    if isinstance(val, str):
        return val.replace("$HOME", home)
    if isinstance(val, list):
        return [expand(x) for x in val]
    if isinstance(val, dict):
        return {k: expand(v) for k, v in val.items()}
    return val

expanded = expand(data)
with Path(dst).open("wb") as f:
    plistlib.dump(expanded, f, fmt=plistlib.FMT_XML, sort_keys=True)
with Path(dst).open("rb") as f:
    reloaded = plistlib.load(f)
if reloaded != expanded:
    sys.exit("Rendered Quick Look entitlements failed readback validation")
PY_ENT
launcher="$staged_app/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
[ -d "$launcher" ] || { echo 'Missing FluxMarkdownSearchLauncher.xpc in acceptance bundle' >&2; exit 1; }
[ -d "$staged_app/Contents/PlugIns/MarkdownPreview.appex" ] || { echo 'Missing MarkdownPreview.appex in acceptance bundle' >&2; exit 1; }
/usr/bin/codesign --force --sign - --entitlements Sources/SearchLauncher/SearchLauncher.entitlements "$launcher"
/usr/bin/codesign --force --sign - --entitlements "$entitlements" "$staged_app/Contents/PlugIns/MarkdownPreview.appex"
/usr/bin/codesign --force --sign - --entitlements "$app_entitlements" "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"

if ! /usr/bin/osascript -l JavaScript - "$staged_app" "$output_app" <<'JXA_PLACE'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) {
        throw Error('renameatx_np RENAME_EXCL failed for ' + argv[1] + ' (rc=' + rc + ')');
    }
}
JXA_PLACE
then
    echo 'Output already exists or exclusive placement failed' >&2
    exit 2
fi
printf '%s\n' "$display"
