#!/usr/bin/env python3
"""Prepare (never launch) a disposable Sparkle regression host.

Usage: prepare.py OLD_APP SDK_FRAMEWORK RUNTIME_FRAMEWORK NEW_OUTPUT_DIRECTORY
The runtime is the sole variable between 2.8.1 and 2.9.3 controls. SDK_FRAMEWORK
supplies development headers stripped from released application bundles.
"""
import os
import pathlib
import plistlib
import subprocess
import sys


def _resolve_prospective(raw: str) -> pathlib.Path:
    p = pathlib.Path(raw).expanduser()
    if not p.is_absolute():
        p = pathlib.Path.cwd() / p
    tail: list[str] = []
    cur = p
    while True:
        if cur.exists() or cur.is_symlink():
            base = cur.resolve()
            for part in reversed(tail):
                base = base / part
            return pathlib.Path(os.path.normpath(str(base)))
        parent = cur.parent
        if parent == cur:
            return pathlib.Path(os.path.normpath(str(p)))
        tail.append(cur.name)
        cur = parent


def run(*args):
    subprocess.run(list(map(str, args)), check=True)


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    old, sdk, runtime = map(lambda p: pathlib.Path(p).expanduser().resolve(), sys.argv[1:4])
    output = _resolve_prospective(sys.argv[4])
    info = plistlib.loads((old / 'Contents/Info.plist').read_bytes())
    if info.get('CFBundleIdentifier') != 'com.xykong.Markdown':
        sys.exit('Expected a FluxMarkdown source bundle')
    if not (sdk / 'Headers/Sparkle.h').is_file() or not (runtime / 'Sparkle').is_file():
        sys.exit('Expected SDK and runtime Sparkle.framework paths')
    # B28-06: Reject output equal to, inside, or enclosing any source app/framework BEFORE mkdir!
    for label, src in (('old app', old), ('SDK framework', sdk), ('runtime framework', runtime)):
        if output == src or src in output.parents or output in src.parents:
            sys.exit(f'Output directory ({output}) overlaps {label} ({src}); choose a separate directory.')
    # Refuse overwrites, including existing app bundles and output directories.
    output.mkdir(parents=True, exist_ok=False)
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
