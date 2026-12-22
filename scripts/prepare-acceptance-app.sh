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
[ ! -e "$output_app" ] || { echo 'Output already exists' >&2; exit 2; }
/usr/bin/ditto "$source_app" "$output_app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$output_app/Contents/Info.plist")
display="$version-dev-$(date '+%Y%m%d-%H%M%S')"
for info in "$output_app/Contents/Info.plist" "$output_app/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist"; do
    /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $display" "$info" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $display" "$info"
done
entitlements=$(mktemp)
trap 'rm -f "$entitlements"' EXIT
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
launcher="$output_app/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
[ -d "$launcher" ] || { echo 'Missing FluxMarkdownSearchLauncher.xpc in acceptance bundle' >&2; exit 1; }
[ -d "$output_app/Contents/PlugIns/MarkdownPreview.appex" ] || { echo 'Missing MarkdownPreview.appex in acceptance bundle' >&2; exit 1; }
/usr/bin/codesign --force --sign - --entitlements Sources/SearchLauncher/SearchLauncher.entitlements "$launcher"
/usr/bin/codesign --force --sign - --entitlements "$entitlements" "$output_app/Contents/PlugIns/MarkdownPreview.appex"
/usr/bin/codesign --force --sign - --entitlements "$app_entitlements" "$output_app"
/usr/bin/codesign --verify --deep --strict "$output_app"
printf '%s\n' "$display"
