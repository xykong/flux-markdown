#!/usr/bin/env python3
"""Prepare (never launch) a disposable Sparkle regression host.

Usage: prepare.py OLD_APP SDK_FRAMEWORK RUNTIME_FRAMEWORK NEW_OUTPUT_DIRECTORY
The runtime is the sole variable between 2.8.1 and 2.9.3 controls. SDK_FRAMEWORK
supplies development headers stripped from released application bundles.
"""
from __future__ import annotations

import os
import pathlib
import plistlib
import subprocess
import sys


def _file_id(p: pathlib.Path) -> tuple[int, int] | None:
    try:
        st = os.stat(p)
        return (st.st_dev, st.st_ino)
    except OSError:
        return None


def _ancestor_ids(p: pathlib.Path) -> set[tuple[int, int]]:
    ids: set[tuple[int, int]] = set()
    cur = p
    while True:
        fid = _file_id(cur)
        if fid is not None:
            ids.add(fid)
        if cur.parent == cur:
            break
        cur = cur.parent
    return ids


def _resolve_prospective(raw: str) -> tuple[pathlib.Path, pathlib.Path]:
    expanded = os.path.expanduser(raw)
    if not os.path.isabs(expanded):
        expanded = os.path.join(os.getcwd(), expanded)
    parts = [part for part in expanded.split("/") if part and part != "."]
    cur = pathlib.Path("/")
    deepest_existing = pathlib.Path("/")
    saw_missing = False
    for part in parts:
        if part == "..":
            if saw_missing:
                sys.exit(
                    f"Output directory {raw!r} traverses '..' after a missing path component; "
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
    return pathlib.Path(os.path.normpath(str(cur))), deepest_existing


def run(*args):
    subprocess.run(list(map(str, args)), check=True)


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    old, sdk, runtime = map(lambda p: pathlib.Path(p).expanduser().resolve(), sys.argv[1:4])
    output, deepest_existing = _resolve_prospective(sys.argv[4])
    info = plistlib.loads((old / 'Contents/Info.plist').read_bytes())
    if info.get('CFBundleIdentifier') != 'com.xykong.Markdown':
        sys.exit('Expected a FluxMarkdown source bundle')
    if not (sdk / 'Headers/Sparkle.h').is_file() or not (runtime / 'Sparkle').is_file():
        sys.exit('Expected SDK and runtime Sparkle.framework paths')
    # B28-06 & B-10: Reject output equal to, inside, or enclosing any source app/framework by BOTH
    # path containment AND `(st_dev, st_ino)` ancestor identity BEFORE mkdir (catching case aliases
    # like `source.app/Probe` on case-insensitive APFS!).
    out_anc_ids = _ancestor_ids(deepest_existing)
    out_self_id = _file_id(output)
    protected_roots: list[tuple[str, pathlib.Path, tuple[int, int] | None, set[tuple[int, int]]]] = [
        ('old app', old, _file_id(old), _ancestor_ids(old)),
        ('SDK framework', sdk, _file_id(sdk), _ancestor_ids(sdk)),
        ('runtime framework', runtime, _file_id(runtime), _ancestor_ids(runtime)),
    ]
    for label, src, src_id, src_anc_ids in protected_roots:
        if (
            output == src
            or src in output.parents
            or output in src.parents
            or (src_id is not None and src_id in out_anc_ids)
            or (out_self_id is not None and out_self_id in src_anc_ids)
        ):
            sys.exit(f'Output directory ({output}) overlaps {label} ({src}); choose a separate directory.')
    # Refuse overwrites, including existing app bundles and output directories.
    output.mkdir(parents=True, exist_ok=False)
    # Re-verify actual created parent inode chain against protected roots before writing any files.
    actual_parent_ids = _ancestor_ids(output.parent.resolve())
    for label, src, src_id, _ in protected_roots:
        if src_id is not None and src_id in actual_parent_ids:
            try:
                output.rmdir()
            except OSError:
                pass
            sys.exit(f'Actual output parent for ({output}) overlaps {label} ({src}); refusing bundle creation.')
    app = output / 'FluxMarkdown.app'
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    (contents / 'Frameworks').mkdir()
    for key in ['NSMainStoryboardFile', 'NSPrincipalClass']:
        info.pop(key, None)
    info['SUEnableAutomaticChecks'] = False
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
    run('ditto', runtime, contents / 'Frameworks/Sparkle.framework')
    source = pathlib.Path(__file__).resolve().parent
    run('clang', '-fobjc-arc', '-framework', 'Cocoa', '-framework', 'Sparkle',
        '-F' + str(sdk.parent), '-Wl,-rpath,@executable_path/../Frameworks',
        source / 'Host.m', '-o', contents / 'MacOS/FluxMarkdown')
    run('clang', '-dynamiclib', '-fobjc-arc', '-framework', 'Foundation',
        '-framework', 'ServiceManagement', source / 'OnDemand.m',
        '-o', output / 'OnDemand.dylib')
    run('codesign', '--force', '--deep', '--sign', '-', app)
    print('Prepared only (NOT launched). Account isolation warning (B7-36):')
    print('  This bundle keeps CFBundleIdentifier=com.xykong.Markdown and auto-accepts updates;')
    print('  launching it shares defaults, Sparkle caches, and launchd jobs with the installed app.')
    print('  Run ONLY in an isolated test macOS user account or snapshot VM. See README.md:', app)


if __name__ == '__main__':
    main()
