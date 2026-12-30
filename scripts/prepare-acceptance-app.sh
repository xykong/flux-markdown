#!/bin/bash
# Produce a locally signed acceptance bundle without changing release/build numbers.
set -euo pipefail
[ "$#" -eq 2 ] || [ "$#" -eq 3 ] || { echo 'Usage: prepare-acceptance-app.sh BUILT_APP OUTPUT_APP [Debug|Release]' >&2; exit 2; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source_app="$1"
output_app="$2"
configuration="${3:-Debug}"
launcher_entitlements="$PROJECT_ROOT/Sources/SearchLauncher/SearchLauncher.entitlements"
case "$configuration" in
    Debug)
        app_entitlements="$PROJECT_ROOT/Sources/Markdown/Markdown.entitlements"
        preview_entitlements="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreview.entitlements"
        ;;
    Release)
        app_entitlements="$PROJECT_ROOT/Sources/Markdown/MarkdownRelease.entitlements"
        preview_entitlements="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements"
        ;;
    *) echo 'Configuration must be Debug or Release' >&2; exit 2 ;;
esac
for ent_file in "$app_entitlements" "$preview_entitlements" "$launcher_entitlements"; do
    if [ ! -f "$ent_file" ] || [ -L "$ent_file" ]; then
        echo "Missing required entitlement plist in project checkout: $ent_file" >&2
        exit 1
    fi
done
[ ! -e "$output_app" ] && [ ! -L "$output_app" ] || { echo 'Output already exists' >&2; exit 2; }
# B28-06, B12 & B08: Resolve prospective output against existing ancestors BEFORE any mkdir, reject
# any `..` traversal following a missing component, match existing ancestors to protected roots by
# `(st_dev, st_ino)` (catching case-insensitive APFS aliases like `source.app` vs `Source.app`),
# and re-verify the actual parent inode chain AFTER mkdir before staging!
CANONICAL_OUTPUT_PAIR=$(python3 - "$source_app" "$output_app" <<'PY_CHK_OVERLAP'
from __future__ import annotations
import os, sys
from pathlib import Path

def reject_newlines(val: str, label: str) -> None:
    if "\n" in val or "\r" in val:
        sys.exit(f"Invalid {label}: path must not contain newline or carriage return characters")

def file_id(p: Path) -> tuple[int, int] | None:
    try:
        st = os.stat(p)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None

def ancestor_ids(p: Path) -> set[tuple[int, int]]:
    ids: set[tuple[int, int]] = set()
    cur = p
    while True:
        fid = file_id(cur)
        if fid is not None:
            ids.add(fid)
        if cur.parent == cur:
            break
        cur = cur.parent
    return ids

def resolve_prospective(raw: str) -> tuple[Path, Path]:
    reject_newlines(raw, "output path")
    expanded = os.path.expanduser(raw)
    if not os.path.isabs(expanded):
        expanded = os.path.join(os.getcwd(), expanded)
    parts = [part for part in expanded.split("/") if part and part != "."]
    cur = Path("/")
    deepest_existing = Path("/")
    saw_missing = False
    for part in parts:
        if part == "..":
            if saw_missing:
                sys.exit(
                    f"Output path {raw!r} traverses '..' after a missing path component; "
                    "pass a clean target path without parent traversal through nonexistent directories."
                )
            cur = cur.parent
            deepest_existing = cur
            continue
        nxt = cur / part
        if not saw_missing and (nxt.exists() or nxt.is_symlink()):
            cur = nxt.resolve()
            deepest_existing = cur
        else:
            saw_missing = True
            cur = nxt
    resolved = Path(os.path.normpath(str(cur)))
    reject_newlines(str(resolved), "resolved output path")
    return resolved, deepest_existing

src_raw, out_raw = sys.argv[1:3]
reject_newlines(src_raw, "source path")
src_path = Path(src_raw).expanduser()
if not src_path.is_absolute():
    src_path = Path.cwd() / src_path
if not src_path.is_dir():
    sys.exit(f"Source app bundle does not exist: {src_raw}")
src_real = src_path.resolve()
src_id = file_id(src_real)
if src_id is None:
    sys.exit(f"Could not stat source app bundle: {src_raw}")
out_real, deepest_existing = resolve_prospective(out_raw)
out_anc_ids = ancestor_ids(deepest_existing)
src_anc_ids = ancestor_ids(src_real)
out_self_id = file_id(out_real)
if (
    out_real == src_real
    or src_real in out_real.parents
    or out_real in src_real.parents
    or src_id in out_anc_ids
    or (out_self_id is not None and out_self_id in src_anc_ids)
):
    sys.exit(f"Output path {out_raw!r} ({out_real}) overlaps source bundle {src_raw!r} ({src_real}); refusing to write inside source.")
if out_real.exists() or out_real.is_symlink():
    sys.exit("Output already exists")
if not out_real.name or out_real.name in (".", ".."):
    sys.exit(f"Invalid output bundle name: {out_raw!r}")
print(str(out_real.parent))
print(out_real.name)
PY_CHK_OVERLAP
)
output_parent=$(printf '%s\n' "$CANONICAL_OUTPUT_PAIR" | sed -n '1p')
output_name=$(printf '%s\n' "$CANONICAL_OUTPUT_PAIR" | sed -n '2p')
output_app="${output_parent%/}/${output_name}"
mkdir -p "$output_parent"
# B08: Re-verify actual created parent's device/inode ancestor chain before creating staging dir!
python3 - "$source_app" "$output_parent" <<'PY_RECHK_PARENT'
import os, sys
from pathlib import Path

src_st = os.stat(Path(sys.argv[1]).expanduser().resolve())
src_id = (src_st.st_dev, src_st.st_ino)
cur = Path(sys.argv[2]).resolve()
while True:
    st = os.stat(cur)
    if (st.st_dev, st.st_ino) == src_id:
        sys.exit(f"Actual output parent {sys.argv[2]!r} aliases or sits inside source bundle {sys.argv[1]!r}; refusing staging.")
    if cur.parent == cur:
        break
    cur = cur.parent
PY_RECHK_PARENT
stage_dir=""
entitlements=""
keep_stage_on_exit=0
cleanup() {
    [ -n "$entitlements" ] && rm -f "$entitlements" || true
    if [ "$keep_stage_on_exit" -eq 0 ] && [ -n "$stage_dir" ]; then
        rm -rf "$stage_dir" || true
    fi
}
trap cleanup EXIT
stage_dir=$(umask 077 && mktemp -d "$output_parent/.flux-acceptance-stage.XXXXXX")
staged_app="$stage_dir/$output_name"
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
/usr/bin/codesign --force --sign - --entitlements "$launcher_entitlements" "$launcher"
/usr/bin/codesign --force --sign - --entitlements "$entitlements" "$staged_app/Contents/PlugIns/MarkdownPreview.appex"
/usr/bin/codesign --force --sign - --entitlements "$app_entitlements" "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"

python3 - "$staged_app" <<'PY_FSYNC_STAGE'
import os, sys
from pathlib import Path

root = Path(sys.argv[1])
o_dir = getattr(os, "O_DIRECTORY", 0)
o_nofol = getattr(os, "O_NOFOLLOW", 0)
for dirpath, _dirnames, filenames in os.walk(root, topdown=False, followlinks=False):
    for name in filenames:
        fpath = os.path.join(dirpath, name)
        if os.path.islink(fpath):
            continue
        fd = os.open(fpath, os.O_RDONLY | o_nofol)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    dfd = os.open(dirpath, os.O_RDONLY | o_dir | o_nofol)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
PY_FSYNC_STAGE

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

if ! python3 - "$output_parent" <<'PY_FSYNC_PARENT'
import os, sys
from pathlib import Path

parent_dir = Path(sys.argv[1]).resolve()
if os.environ.get("FLUX_TEST_FAIL_ACCEPTANCE_PARENT_FSYNC") == "1":
    raise OSError("injected acceptance parent-directory fsync failure")
dfd = os.open(str(parent_dir), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
try:
    os.fsync(dfd)
finally:
    os.close(dfd)
PY_FSYNC_PARENT
then
    keep_stage_on_exit=1
    echo 'Failed to fsync destination parent directory after acceptance bundle placement' >&2
    exit 1
fi
printf '%s\n' "$display"
