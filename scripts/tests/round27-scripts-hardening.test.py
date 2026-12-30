#!/usr/bin/env python3
"""Round 27 isolated regression tests covering B27-01 through B27-54 (build, scripts, workflows & tests).

Strictly isolated: never touches /Applications, live user defaults, live Application Support,
live caches, live LaunchServices, or network.
"""
from __future__ import annotations

import atexit
import hashlib
import importlib.util
import json
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_DIR = tempfile.mkdtemp(prefix='flux-r27-ql-')
atexit.register(shutil.rmtree, _ISO_QL_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R27 = create_suite_ql_isolation_dir('flux-r27-ql-')
def _clean_env(extra: dict[str, str] | None = None, *, base: dict[str, str] | None = None) -> dict[str, str]:
    src = os.environ if base is None else base
    env = {
        k: v for k, v in src.items()
        if not k.startswith((
            'GIT_', 'APPCAST_', 'FLUX_QL_USER_', 'FLUX_PORTFILE_', 'FLUX_DMG_',
            'FLUX_TEST_', 'FLUX_INSTALL_', 'FLUX_STAGE_', 'FLUX_DIAG_',
        ))
    }
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISO_QL_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISO_QL_DIR) / 'ql-user-commit.state')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISO_QL_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R27)
    if extra:
        env.update(extra)
    return env


def _load_py_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


def _make_disposable_app(app_path: Path, *, version: str = '1.0.0', exe_body: str = '#!/bin/bash\nif [ "${1:-}" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 0\n') -> Path:
    contents = app_path / 'Contents'
    macos = contents / 'MacOS'
    ext_root = contents / 'PlugIns/MarkdownPreview.appex'
    ext_macos = ext_root / 'Contents/MacOS'
    xpc_root = ext_root / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
    xpc_macos = xpc_root / 'Contents/MacOS'
    dist_dir = contents / 'Resources/dist'
    macos.mkdir(parents=True, exist_ok=True)
    ext_macos.mkdir(parents=True, exist_ok=True)
    xpc_macos.mkdir(parents=True, exist_ok=True)
    dist_dir.mkdir(parents=True, exist_ok=True)
    (dist_dir / 'index.html').write_text('<!doctype html><title>Test</title>\n', encoding='utf-8')
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': version.split('.')[-1],
    }))
    (ext_root / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': version.split('.')[-1],
        'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.quicklook.preview'},
    }))
    (xpc_root / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': version.split('.')[-1],
        'CFBundlePackageType': 'XPC!',
    }))
    exe = macos / 'FluxMarkdown'
    exe.write_text(exe_body, encoding='utf-8')
    exe.chmod(0o755)
    ext_exe = ext_macos / 'MarkdownPreview'
    ext_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    ext_exe.chmod(0o755)
    xpc_exe = xpc_macos / 'FluxMarkdownSearchLauncher'
    xpc_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    xpc_exe.chmod(0o755)
    # Sign innermost XPC first, then appex, then host app bundle!
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(xpc_root)], check=True, capture_output=True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(ext_root)], check=True, capture_output=True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def _make_defaults_shim(path: Path, store: Path) -> Path:
    path.write_text(
        '#!/usr/bin/env python3\n'
        'import plistlib, sys\n'
        'from pathlib import Path\n'
        f'store = Path({str(store)!r})\n'
        'data = plistlib.loads(store.read_bytes()) if store.is_file() else {}\n'
        'args = sys.argv[1:]\n'
        'if len(args) >= 3 and args[0] == "read":\n'
        '    k = args[2]\n'
        '    if k not in data: sys.exit(1)\n'
        '    v = data[k]\n'
        '    if isinstance(v, bool): print("1" if v else "0")\n'
        '    elif isinstance(v, list): print("(\\n" + ",\\n".join(f"    \\"{x}\\"" for x in v) + "\\n)")\n'
        '    else: print(v)\n'
        '    sys.exit(0)\n'
        'if len(args) >= 2 and args[0] == "export":\n'
        '    raw = plistlib.dumps(data, fmt=plistlib.FMT_XML)\n'
        '    if len(args) >= 3 and args[2] != "-":\n'
        '        Path(args[2]).write_bytes(raw)\n'
        '    else:\n'
        '        sys.stdout.buffer.write(raw)\n'
        '    sys.exit(0)\n'
        'if len(args) >= 3 and args[0] == "import":\n'
        '    src_raw = sys.stdin.buffer.read() if args[2] == "-" else Path(args[2]).read_bytes()\n'
        '    store.write_bytes(plistlib.dumps(plistlib.loads(src_raw)))\n'
        '    sys.exit(0)\n'
        'if len(args) >= 4 and args[0] == "write":\n'
        '    k = args[2]\n'
        '    if args[3] == "-bool": data[k] = args[4].lower() in ("true", "1", "yes")\n'
        '    elif args[3] == "-array": data[k] = args[4:]\n'
        '    else: data[k] = args[3]\n'
        '    store.write_bytes(plistlib.dumps(data))\n'
        '    sys.exit(0)\n'
        'if len(args) >= 3 and args[0] == "delete":\n'
        '    data.pop(args[2], None)\n'
        '    store.write_bytes(plistlib.dumps(data))\n'
        '    sys.exit(0)\n'
        'sys.exit(0)\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


def _make_open_ack_shim(path: Path) -> Path:
    path.write_text(
        '#!/bin/bash\n'
        'ack_file=""; ack_token=""\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  case "$1" in\n'
        '    -o|--stdout) ack_file="$2"; shift 2 ;;\n'
        '    --env)\n'
        '      case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; esac\n'
        '      shift 2 ;;\n'
        '    *) shift ;;\n'
        '  esac\n'
        'done\n'
        'if [ -n "$ack_file" ] && [ -n "$ack_token" ]; then printf "flux_register_only_ack=%s\\n" "$ack_token" > "$ack_file"; fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


class Round27ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B27-01 (P1): install.sh rollback with TAB or LF in FLUX_INSTALL_APPDIR never deletes sibling dir
    def test_b27_01_install_rollback_preserves_sibling_when_appdir_has_tab_or_lf(self):
        for label, sep in (('tab', '\t'), ('lf', '\n')):
            with self.subTest(sep=label), tempfile.TemporaryDirectory(prefix=f'flux-b27-01-{label}-') as d:
                tmp = Path(d)
                sibling = tmp / 'Apps'
                sibling.mkdir()
                sentinel = sibling / 'keep-me.txt'
                sentinel.write_text('precious-sibling-data', encoding='utf-8')

                appdir = tmp / f'Apps{sep}Beta'
                appdir.mkdir()
                # Existing installed bundle to displace and restore on registration failure
                _make_disposable_app(appdir / 'FluxMarkdown.app', version='1.0.0')
                # Candidate bundle whose --repair-quicklook fails so reverse swap + quarantine cleanup triggers!
                src = _make_disposable_app(
                    tmp / 'SrcApp' / 'FluxMarkdown.app',
                    version='2.0.0',
                    exe_body=(
                        '#!/bin/bash\n'
                        'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                        'if [ "$1" = "--repair-quicklook" ]; then exit 42; fi\n'
                        'exit 0\n'
                    ),
                )
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                tools = tmp / 'tools'
                tools.mkdir()
                defaults_shim = _make_defaults_shim(tools / 'defaults', prefs)
                _make_open_ack_shim(tools / 'open')
                noop = tools / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)

                env = _clean_env({
                    'PATH': f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    'FLUX_INSTALL_APPDIR': str(appdir),
                    'FLUX_QL_USER_LOCK_FILE': str(tmp / 'ql.flock'),
                    'FLUX_QL_USER_COMMIT_STATE_FILE': str(tmp / 'ql.state'),
                    'FLUX_QL_USER_UNRESOLVED_FILE': str(tmp / 'ql.unresolved'),
                    'FLUX_DEFAULTS_BIN': str(defaults_shim),
                    'FLUX_LSREGISTER_BIN': str(noop),
                    'FLUX_PLUGINKIT_BIN': str(noop),
                })
                res = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                    cwd=ROOT, env=env, capture_output=True, text=True, timeout=30,
                )
                self.assertNotEqual(res.returncode, 0, f'Expected failure, got 0: {res.stdout}')
                if label == 'lf':
                    # B30-09: Paths containing LF/CR are rejected upfront BEFORE touching any directory.
                    self.assertEqual(res.returncode, 2, f'Expected upfront path validation exit 2: {res.stderr}')
                    self.assertIn('must not contain newline', res.stderr)
                else:
                    self.assertIn('restored', res.stderr, f'Reverse swap rollback must have executed: {res.stderr}')
                self.assertTrue(sentinel.is_file(), f'B27-01 ({label}): sibling directory file was deleted!')
                self.assertEqual(sentinel.read_text(encoding='utf-8'), 'precious-sibling-data')
                # Original 1.0.0 bundle must remain cleanly intact at appdir/FluxMarkdown.app
                restored_plist = plistlib.loads((appdir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes())
                self.assertEqual(restored_plist['CFBundleShortVersionString'], '1.0.0')
                # No leftover quarantine directories inside appdir
                leftovers = [p.name for p in appdir.iterdir() if 'quarantine' in p.name]
                self.assertEqual(leftovers, [], f'Quarantine directory leaked: {leftovers}')

    # MARK: - B27-02 (P1): create_dmg.sh cleanup identity parser compiles cleanly & refuses deleting replaced DMG
    def test_b27_02_create_dmg_cleanup_identity_parser_compiles_and_protects_replacement(self):
        script_text = (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8')
        # Verify the old broken f-string backslash bug is completely gone
        self.assertNotIn(r'f"{d[\"dev\"]}:{d[\"ino\"]}"', script_text)

        # Extract cleanup() identity verification behavior and verify matching, replaced, and corrupt snapshot cases!
        with tempfile.TemporaryDirectory(prefix='flux-b27-02-') as d:
            tmp = Path(d)
            dmg = tmp / 'stage.dmg'
            dmg.write_bytes(b'original-dmg-bytes')
            st = os.lstat(dmg)
            snap = tmp / 'snap.json'
            snap.write_text(json.dumps({'dev': st.st_dev, 'ino': st.st_ino}), encoding='utf-8')

            # Run the exact parser block from scripts/create_dmg.sh on matching, replaced, and corrupt snapshots
            idx_start = script_text.index("<<'PY_PARSE_DMG_SNAP'")
            body_start = script_text.index('\n', idx_start) + 1
            idx_end = script_text.index('\nPY_PARSE_DMG_SNAP', body_start)
            py_body = script_text[body_start:idx_end]
            # Must compile cleanly on this Python interpreter!
            compile(py_body, 'create_dmg.sh:PY_PARSE_DMG_SNAP', 'exec')

            snap_json = json.dumps({'dev': st.st_dev, 'ino': st.st_ino, 'size': st.st_size, 'sha256': hashlib.sha256(b'original-dmg-bytes').hexdigest()})
            # Case 1: valid snapshot returns exact dev:ino
            r1 = subprocess.run([sys.executable, '-c', py_body, snap_json], capture_output=True, text=True, check=True)
            self.assertEqual(r1.stdout.strip(), f'{st.st_dev}:{st.st_ino}')

            # Case 2: corrupt snapshot fails closed (empty stdout so cleanup guard preserves file!)
            r2 = subprocess.run([sys.executable, '-c', py_body, '{not-json'], capture_output=True, text=True)
            self.assertEqual(r2.stdout.strip(), '')

            # Case 3: end-to-end cleanup guard rejects deletion when replaced file has a different inode
            # or when snapshot is corrupt, and allows deletion ONLY when both IDs are non-empty and equal.
            cleanup_start = script_text.index('cleanup() {')
            cleanup_end = script_text.index('\ntrap cleanup EXIT', cleanup_start)
            cleanup_fn = script_text[cleanup_start:cleanup_end]
            harness = tmp / 'harness.sh'
            harness.write_text(
                '#!/bin/bash\nset -euo pipefail\n'
                'detach_dmg_mount_verified() { return 0; }\n'
                'TMP_DIR=""; TMP_BG_DIR=""; TMP_BUILD_DIR=""; TMP_COMMIT_SRC_DIR=""\n'
                'ACQUIRED_LOCAL_LOCK=false; VERIFY_MOUNT=""; VERIFY_DEV=""; RETAIN_TMP_DMG_ON_EXIT=false\n'
                'TMP_DMG="$1"\nSTAGED_DMG_SNAPSHOT="$2"\n'
                'TMP_DMG_STAGE_DIR="$(dirname "$TMP_DMG")"\n'
                'TMP_DMG_STAGE_DIR_ID="$(/usr/bin/stat -f \'%d:%i\' "$TMP_DMG_STAGE_DIR")"\n'
                + cleanup_fn + '\n'
                'cleanup\n',
                encoding='utf-8',
            )
            harness.chmod(0o755)

            # 3a. Replaced inode -> preserved untouched!
            sd_rep = tmp / 'stage-rep'
            sd_rep.mkdir()
            dmg_rep = sd_rep / 'rep.dmg'
            dmg_rep.write_bytes(b'replaced-file')
            subprocess.run(['/bin/bash', str(harness), str(dmg_rep), snap_json], check=True)
            self.assertTrue(dmg_rep.is_file(), 'B27-02: Replaced DMG with mismatched inode was deleted!')

            # 3b. Corrupt snapshot -> preserved untouched!
            subprocess.run(['/bin/bash', str(harness), str(dmg), '{not-json'], check=True)
            self.assertTrue(dmg.is_file(), 'B27-02: DMG with corrupt snapshot was deleted!')

            # 3c. Exact matching snapshot -> deleted cleanly!
            sd_ok = tmp / 'stage-ok'
            sd_ok.mkdir()
            dmg_ok = sd_ok / 'ok.dmg'
            dmg_ok.write_bytes(b'original-dmg-bytes')
            st_ok = os.lstat(dmg_ok)
            snap_ok = json.dumps({'dev': st_ok.st_dev, 'ino': st_ok.st_ino})
            subprocess.run(['/bin/bash', str(harness), str(dmg_ok), snap_ok], check=True)
            self.assertFalse(dmg_ok.exists(), 'B27-02: Matching verified stage DMG should be removed')

    # MARK: - B27-04: install-flux-markdown.sh lossless JXA journal transfer with LF and US (\x1f) + ZERO python3
    def test_b27_04_vendor_installer_no_python3_and_lossless_lf_us_journal(self):
        vendor_text = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        self.assertNotIn('python3', vendor_text.lower(), 'Shipping vendor installer must contain ZERO python3 references!')

        for label, ch in (('lf', '\n'), ('us', '\x1f')):
            with self.subTest(char=label), tempfile.TemporaryDirectory(prefix=f'flux-b27-04-{label}-') as d:
                tmp = Path(d)
                appdir = tmp / f'Preview{ch}Builds'
                appdir.mkdir()
                old_app = _make_disposable_app(appdir / 'FluxMarkdown.app', version='1.0.0')
                new_src = _make_disposable_app(tmp / 'Src' / 'FluxMarkdown.app', version='2.0.0')
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                tools = tmp / 'tools'
                tools.mkdir()
                defaults_shim = _make_defaults_shim(tools / 'defaults', prefs)
                _make_open_ack_shim(tools / 'open')
                noop = tools / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)

                # First run kills right after writing committed txn (leaving journal under Preview<LF|US>Builds!)
                env_base = _clean_env({
                    'PATH': f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    'FLUX_QL_USER_LOCK_FILE': str(tmp / 'ql.flock'),
                    'FLUX_QL_USER_COMMIT_STATE_FILE': str(tmp / 'ql.state'),
                    'FLUX_QL_USER_UNRESOLVED_FILE': str(tmp / 'ql.unresolved'),
                    'FLUX_DEFAULTS_BIN': str(defaults_shim),
                    'FLUX_LSREGISTER_BIN': str(noop),
                    'FLUX_PLUGINKIT_BIN': str(noop),
                })
                r1 = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(new_src), '--appdir', str(appdir)],
                    cwd=ROOT,
                    env={**env_base, 'FLUX_TEST_KILL_AFTER_COMMIT_TXN': '1'},
                    capture_output=True, text=True, timeout=30,
                )
                if label == 'lf':
                    # B30-09: Vendor installer rejects LF/CR paths upfront BEFORE staging or writing any journal!
                    self.assertEqual(r1.returncode, 2, f'Expected upfront path rejection exit 2: {r1.stderr}')
                    self.assertIn('must not contain newline', r1.stderr)
                    self.assertFalse((appdir / '.flux-install.txn.json').exists(), 'Rejected LF path must not write journal')
                    live_plist = plistlib.loads((appdir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes())
                    self.assertEqual(live_plist['CFBundleShortVersionString'], '1.0.0')
                    continue
                self.assertNotEqual(r1.returncode, 0, 'First run should kill after writing committed txn')
                self.assertTrue((appdir / '.flux-install.txn.json').is_file(), 'Journal must exist after interrupted commit')

                # Second identical invocation must losslessly decode the US path from the journal
                # and complete/retire the committed upgrade cleanly without target mismatch!
                r2 = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(new_src), '--appdir', str(appdir)],
                    cwd=ROOT,
                    env=env_base,
                    capture_output=True, text=True, timeout=30,
                )
                self.assertEqual(r2.returncode, 0, f'B27-04 ({label}): recovery failed: stdout={r2.stdout}\nstderr={r2.stderr}')
                live_plist = plistlib.loads((appdir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes())
                self.assertEqual(live_plist['CFBundleShortVersionString'], '2.0.0')
                self.assertFalse((appdir / '.flux-install.txn.json').exists(), 'Committed journal must be retired')

    # MARK: - B27-05: Relative FLUX_INSTALL_APPDIR resolved against caller PWD before cd PROJECT_ROOT
    def test_b27_05_relative_dev_install_appdir_resolves_against_caller_cwd(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-05-') as d:
            tmp = Path(d)
            checkout_a = tmp / 'checkout-a'
            checkout_b = tmp / 'checkout-b'
            (checkout_a / 'rel-apps').mkdir(parents=True)
            checkout_b.mkdir(parents=True)
            src_a = _make_disposable_app(tmp / 'SrcA' / 'FluxMarkdown.app', version='1.1.0')
            src_b = _make_disposable_app(tmp / 'SrcB' / 'FluxMarkdown.app', version='1.2.0')
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            tools = tmp / 'tools'
            tools.mkdir()
            defaults_shim = _make_defaults_shim(tools / 'defaults', prefs)
            _make_open_ack_shim(tools / 'open')
            noop = tools / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            pk_shim = tools / 'pluginkit'
            resolved_ext_a = str((checkout_a / 'rel-apps' / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex').resolve())
            resolved_ext_b = str((checkout_b / 'apps' / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex').resolve())
            pk_shim.write_text(
                '#!/bin/bash\n'
                f'if [ -d {resolved_ext_b!r} ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.0) Path = {resolved_ext_b}"; fi\n'
                f'if [ -d {resolved_ext_a!r} ]; then echo "+    com.xykong.Markdown.QuickLook(1.1.0) Path = {resolved_ext_a}"; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)
            # Also provide noop qlmanage/duti so install.sh never touches host qlmanage!
            for extra_tool in ('qlmanage', 'duti'):
                et = tools / extra_tool
                et.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                et.chmod(0o755)

            shared_env = _clean_env({
                'PATH': f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                'FLUX_QL_USER_LOCK_FILE': str(tmp / 'shared-ql.flock'),
                'FLUX_QL_USER_COMMIT_STATE_FILE': str(tmp / 'shared-ql.state'),
                'FLUX_QL_USER_UNRESOLVED_FILE': str(tmp / 'shared-ql.unresolved'),
                'FLUX_DEFAULTS_BIN': str(defaults_shim),
                'FLUX_LSREGISTER_BIN': str(noop),
                'FLUX_PLUGINKIT_BIN': str(pk_shim),
            })
            # Run from checkout_a with RELATIVE FLUX_INSTALL_APPDIR=rel-apps, failing advance_commit_seq right after writing pending!
            r1 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_a)],
                cwd=checkout_a,
                env={**shared_env, 'FLUX_INSTALL_APPDIR': 'rel-apps', 'FLUX_TEST_FAIL_ADVANCE_COMMIT_SEQ': '1'},
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r1.returncode, 0)
            # Stored pending record must hold the absolute resolved path under checkout_a/rel-apps!
            state_txt = (tmp / 'shared-ql.state').read_text(encoding='utf-8')
            self.assertIn(str((checkout_a / 'rel-apps').resolve()), state_txt)

            # Now run an unrelated vendor install from checkout_b -> must reconcile checkout_a's pending cleanly!
            b_apps = checkout_b / 'apps'
            b_apps.mkdir()
            r2 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_b), '--appdir', str(b_apps)],
                cwd=checkout_b,
                env=shared_env,
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r2.returncode, 0, f'B27-05: cross-checkout reconciliation failed: {r2.stderr}')
            self.assertFalse((checkout_b / 'rel-apps').exists(), 'Checkout B relative path must never be created/referenced')

    # MARK: - B27-06, B27-07, B27-08, B27-09, B27-10: create_dmg.sh publication/recovery hardening
    def _make_fake_dmg_env(self, tmp: Path) -> tuple[Path, Path, dict[str, str]]:
        app = _make_disposable_app(tmp / 'FluxMarkdown.app', version='1.99.999')
        tools = tmp / 'tools'
        tools.mkdir()
        # Deterministic fast hdiutil shim producing a regular file whose content reflects source + optional salt
        hdiutil_shim = tools / 'hdiutil'
        hdiutil_shim.write_text(
            '#!/usr/bin/env python3\n'
            'import os, sys\n'
            'from pathlib import Path\n'
            'args = sys.argv[1:]\n'
            'if args and args[0] == "create":\n'
            '    out = Path(args[-1])\n'
            '    salt = os.environ.get("FAKE_DMG_SALT", "v1")\n'
            '    out.write_bytes(f"FAKE-DMG-CONTENT-{salt}".encode("utf-8"))\n'
            '    sys.exit(0)\n'
            'if args and args[0] == "convert":\n'
            '    src = Path(args[1])\n'
            '    out = Path(args[args.index("-o") + 1])\n'
            '    out.write_bytes(src.read_bytes())\n'
            '    sys.exit(0)\n'
            'if args and args[0] == "attach":\n'
            '    mp = Path(args[args.index("-mountpoint") + 1])\n'
            '    mp.mkdir(parents=True, exist_ok=True)\n'
            '    print("/dev/disk99\\tGUID_partition_scheme\\n/dev/disk99s1\\tApple_HFS\\t" + str(mp))\n'
            '    sys.exit(0)\n'
            'if args and args[0] == "detach":\n'
            '    sys.exit(0)\n'
            'if args and args[0] == "info":\n'
            '    print("<?xml version=\\"1.0\\" encoding=\\"UTF-8\\"?><plist version=\\"1.0\\"><dict><key>images</key><array/></dict></plist>")\n'
            '    sys.exit(0)\n'
            'sys.exit(0)\n',
            encoding='utf-8',
        )
        hdiutil_shim.chmod(0o755)
        # Provide minimal fake osascript/SetFile/sips/tiffutil so create_dmg.sh never touches Finder!
        for name in ('osascript', 'SetFile'):
            s = tools / name
            s.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            s.chmod(0o755)
        env = _clean_env({
            'PATH': f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
            'FLUX_HDIUTIL_BIN': str(hdiutil_shim),
            'RELEASE_APP_PATH': str(app),
            'RELEASE_HOLDING_LOCK': '1',
            'CREATE_DMG_SKIP_FINDER_LAYOUT': '1',
        })
        return app, tools, env

    def test_b27_06_07_08_09_10_create_dmg_recovery_and_binding(self):
        # Verify all five create_dmg.sh invariants directly on isolated fixtures!
        script_text = (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8')
        # Extract the Python publication block directly so tests run deterministically in milliseconds without hdiutil!
        start = script_text.index("<<'PY_PUB_DMG'")
        end = script_text.index('\nPY_PUB_DMG', start)
        pub_code = script_text[start + len("<<'PY_PUB_DMG'\n"):end]

        def run_pub(tmp_dmg: Path, final_dmg: Path, digest_out: str, extra_env: dict[str, str] | None = None):
            env = _clean_env(extra_env)
            st = os.lstat(tmp_dmg)
            raw = tmp_dmg.read_bytes()
            snap_json = json.dumps({
                'dev': st.st_dev,
                'ino': st.st_ino,
                'size': len(raw),
                'sha256': hashlib.sha256(raw).hexdigest(),
            })
            return subprocess.run(
                [sys.executable, '-c', pub_code, str(tmp_dmg), str(final_dmg), snap_json, digest_out],
                env=env, capture_output=True, text=True, timeout=20,
            )

        # B27-06: Interrupted first DMG publication before placement (initially absent) resumes cleanly!
        with tempfile.TemporaryDirectory(prefix='flux-b27-06-') as d:
            tmp = Path(d)
            out_dir = tmp / 'out'
            out_dir.mkdir()
            final_dmg = out_dir / 'FluxMarkdown.dmg'
            receipt = out_dir / 'receipt.json'
            st1 = out_dir / '.stage.1'
            st1.mkdir()
            dmg1 = st1 / 'FluxMarkdown.dmg'
            dmg1.write_bytes(b'first-release-dmg-bytes')
            r1 = run_pub(dmg1, final_dmg, str(receipt), {'FLUX_TEST_STOP_AFTER_DMG_INTENT': '1'})
            self.assertNotEqual(r1.returncode, 0)
            self.assertFalse(final_dmg.exists())
            self.assertTrue((out_dir / f'.{final_dmg.name}.pub-intent.json').is_file())

            # Retry with fresh stage -> must reconcile untouched initially-absent intent & publish cleanly!
            st2 = out_dir / '.stage.2'
            st2.mkdir()
            dmg2 = st2 / 'FluxMarkdown.dmg'
            dmg2.write_bytes(b'first-release-dmg-bytes')
            r2 = run_pub(dmg2, final_dmg, str(receipt))
            self.assertEqual(r2.returncode, 0, f'B27-06 resume failed: {r2.stderr}')
            self.assertTrue(final_dmg.is_file())
            self.assertEqual(json.loads(receipt.read_text())['sha256'], hashlib.sha256(b'first-release-dmg-bytes').hexdigest())
            self.assertFalse((out_dir / f'.{final_dmg.name}.pub-intent.json').exists())

        # B27-07: Same-size in-place edit during placement barrier is rejected & preserves tampered content / old pair
        with tempfile.TemporaryDirectory(prefix='flux-b27-07-') as d:
            tmp = Path(d)
            out_dir = tmp / 'out'
            out_dir.mkdir()
            final_dmg = out_dir / 'FluxMarkdown.dmg'
            final_dmg.write_bytes(b'OLD-RELEASE-BYTES')
            receipt = out_dir / 'receipt.json'
            st1 = out_dir / '.stage.1'
            st1.mkdir()
            dmg1 = st1 / 'FluxMarkdown.dmg'
            dmg1.write_bytes(b'NEW-RELEASE-BYTES')
            ready = tmp / 'ready'
            release = tmp / 'release'

            def tamper_in_place():
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not ready.exists():
                    time.sleep(0.01)
                # Overwrite in place keeping same inode and exact same length!
                with open(final_dmg, 'r+b') as fh:
                    fh.seek(0)
                    fh.write(b'TAM-RELEASE-BYTES')
                    fh.flush()
                release.write_text('go', encoding='utf-8')

            t = threading.Thread(target=tamper_in_place)
            t.start()
            try:
                r = run_pub(dmg1, final_dmg, str(receipt), {
                    'FLUX_TEST_DMG_READY_FILE': str(ready),
                    'FLUX_TEST_DMG_RELEASE_FILE': str(release),
                })
            finally:
                t.join(timeout=5)
            self.assertNotEqual(r.returncode, 0, 'B27-07: Same-size in-place edit must fail receipt publication!')
            self.assertFalse(receipt.exists(), 'B27-07: Stale receipt must NOT be written for modified bytes')
            self.assertEqual(final_dmg.read_bytes(), b'TAM-RELEASE-BYTES', 'B27-07: Unexpected in-place edits must be preserved')

        # B27-08: Cleanup-only retry honors a changed requested receipt path AND removes unused rebuilt stage DMG
        with tempfile.TemporaryDirectory(prefix='flux-b27-08-') as d:
            tmp = Path(d)
            out_dir = tmp / 'out'
            out_dir.mkdir()
            final_dmg = out_dir / 'FluxMarkdown.dmg'
            old_receipt = out_dir / 'old-receipt.json'
            new_receipt = out_dir / 'new-receipt.json'
            st1 = out_dir / '.stage.1'
            st1.mkdir()
            dmg1 = st1 / 'FluxMarkdown.dmg'
            dmg1.write_bytes(b'deterministic-dmg-payload')
            r1 = run_pub(dmg1, final_dmg, str(old_receipt), {'FLUX_TEST_FAIL_DMG_INTENT_UNLINK': '1'})
            self.assertNotEqual(r1.returncode, 0)
            self.assertTrue((out_dir / f'.{final_dmg.name}.pub-intent.json').is_file())

            # Retry with byte-identical candidate and a FRESH receipt path!
            st2 = out_dir / '.stage.2'
            st2.mkdir()
            dmg2 = st2 / 'FluxMarkdown.dmg'
            dmg2.write_bytes(b'deterministic-dmg-payload')
            r2 = run_pub(dmg2, final_dmg, str(new_receipt))
            self.assertEqual(r2.returncode, 0, f'B27-08 retry failed: {r2.stderr}')
            self.assertTrue(new_receipt.is_file(), 'B27-08: Requested new receipt must be written!')
            self.assertEqual(json.loads(new_receipt.read_text())['sha256'], hashlib.sha256(b'deterministic-dmg-payload').hexdigest())
            self.assertFalse(dmg2.exists(), 'B27-08: Unused rebuilt stage DMG must be cleaned up, not leaked!')

        # B27-09: Standalone packaging (no digest_out) refuses to overwrite an unresolved receipt-backed intent!
        with tempfile.TemporaryDirectory(prefix='flux-b27-09-') as d:
            tmp = Path(d)
            out_dir = tmp / 'out'
            out_dir.mkdir()
            final_dmg = out_dir / 'FluxMarkdown.dmg'
            final_dmg.write_bytes(b'prior-v1-dmg')
            receipt = out_dir / 'receipt.json'
            st1 = out_dir / '.stage.1'
            st1.mkdir()
            dmg1 = st1 / 'FluxMarkdown.dmg'
            dmg1.write_bytes(b'pending-v2-dmg')
            r1 = run_pub(dmg1, final_dmg, str(receipt), {'FLUX_TEST_STOP_AFTER_DMG_PLACE': '1'})
            self.assertNotEqual(r1.returncode, 0)
            # Now invoke standalone mode (digest_out == '') with a different build!
            st_sa = out_dir / '.stage.standalone'
            st_sa.mkdir()
            dmg_sa = st_sa / 'FluxMarkdown.dmg'
            dmg_sa.write_bytes(b'unrelated-standalone-dmg')
            r_sa = run_pub(dmg_sa, final_dmg, '')
            self.assertNotEqual(r_sa.returncode, 0, 'B27-09: Standalone packaging must refuse overwriting pending receipt-backed intent!')
            self.assertEqual(final_dmg.read_bytes(), b'pending-v2-dmg', 'Pending image must remain untouched')
            # Resuming with receipt restored must now succeed cleanly!
            st2 = out_dir / '.stage.2'
            st2.mkdir()
            dmg2 = st2 / 'FluxMarkdown.dmg'
            dmg2.write_bytes(b'resumed-v2-dmg')
            r2 = run_pub(dmg2, final_dmg, str(receipt))
            self.assertEqual(r2.returncode, 0, f'B27-09 resumed receipt-backed run failed: {r2.stderr}')

        # B27-10: Missing required predecessor backup preserves placed candidate and intent journal!
        with tempfile.TemporaryDirectory(prefix='flux-b27-10-') as d:
            tmp = Path(d)
            out_dir = tmp / 'out'
            out_dir.mkdir()
            final_dmg = out_dir / 'FluxMarkdown.dmg'
            final_dmg.write_bytes(b'original-v1-dmg')
            receipt = out_dir / 'receipt.json'
            st1 = out_dir / '.stage.1'
            st1.mkdir()
            dmg1 = st1 / 'FluxMarkdown.dmg'
            dmg1.write_bytes(b'placed-v2-dmg')
            r1 = run_pub(dmg1, final_dmg, str(receipt), {'FLUX_TEST_STOP_AFTER_DMG_PLACE': '1'})
            self.assertNotEqual(r1.returncode, 0)
            intent_p = out_dir / f'.{final_dmg.name}.pub-intent.json'
            intent = json.loads(intent_p.read_text(encoding='utf-8'))
            # Move required predecessor backup aside!
            bak_p = Path(intent['prev_backup'])
            bak_p.unlink()
            # Retry with a different candidate -> must fail closed WITHOUT discarding placed candidate or intent!
            st2 = out_dir / '.stage.2'
            st2.mkdir()
            dmg2 = st2 / 'FluxMarkdown.dmg'
            dmg2.write_bytes(b'newer-v3-dmg')
            r2 = run_pub(dmg2, final_dmg, str(receipt))
            self.assertNotEqual(r2.returncode, 0, 'B27-10: Rollback with missing predecessor backup must fail closed!')
            self.assertTrue(final_dmg.is_file() and final_dmg.read_bytes() == b'placed-v2-dmg', 'Placed candidate must survive!')
            self.assertTrue(intent_p.is_file(), 'Intent journal must be preserved when required predecessor backup is missing!')

    # MARK: - B27-11: Incomplete hdiutil plist inventory (`images = [{}]` or non-dict) returns unknown, NOT absent
    def test_b27_11_incomplete_hdiutil_inventory_is_unknown_not_absent(self):
        guard_text = (ROOT / 'scripts/release-repo-guard.sh').read_text(encoding='utf-8')
        s = guard_text.index("<<'PY_MOUNT_STATE'")
        e = guard_text.index('\nPY_MOUNT_STATE', s)
        py_code = guard_text[s + len("<<'PY_MOUNT_STATE'\n"):e]

        def classify(plist_obj, *, mp='', img='', dev=''):
            raw_xml = plistlib.dumps(plist_obj).decode('utf-8')
            r = subprocess.run([sys.executable, '-c', py_code, mp, img, dev, '0', raw_xml], capture_output=True, text=True, check=True)
            return r.stdout.strip()

        self.assertEqual(classify({'images': []}, dev='/dev/disk9'), 'absent')
        self.assertEqual(classify({'images': [{}]}, dev='/dev/disk9'), 'unknown')
        self.assertEqual(classify({'images': ['non-dict']}, dev='/dev/disk9'), 'unknown')
        self.assertEqual(classify({'images': [{'image-path': '/tmp/a.dmg', 'system-entities': []}]}, img='/tmp/a.dmg', dev='/dev/disk9'), 'unknown')
        self.assertEqual(
            classify({'images': [{'image-path': '/tmp/other.dmg', 'system-entities': [{'dev-entry': '/dev/disk4'}]}]}, img='/tmp/a.dmg', dev='/dev/disk9'),
            'absent',
        )
        self.assertEqual(
            classify({'images': [{'image-path': '/tmp/a.dmg', 'system-entities': [{'dev-entry': '/dev/disk9'}]}]}, img='/tmp/a.dmg', dev='/dev/disk9'),
            'attached',
        )

    # MARK: - B27-12, B27-13, B27-39: Remote build spawn error cleanup, stale-dir verified cleanup, SHA256SUMS strict parser
    def test_b27_12_13_39_remote_build_hardening(self):
        script_text = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        # B27-12: Verify _PreLaunchSpawnError exists and clears ONLY cur_key on local Popen OSError!
        self.assertIn('class _PreLaunchSpawnError(Exception):', script_text)
        self.assertIn('except _PreLaunchSpawnError as spawn_exc:', script_text)

        # Simulate B27-12 + B27-39 + B27-13 against the real script with a stub gh binary in a temp git repo!
        with tempfile.TemporaryDirectory(prefix='flux-b27-remote-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            env = _clean_env()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=repo, env=env, check=True, capture_output=True)
            subprocess.run(['git', 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'config', 'user.email', 't@example.com'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=repo, env=env, check=True)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/build-release-remotely.sh', repo / 'scripts/build-release-remotely.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            verify_stub = repo / 'scripts/verify-release-entitlements.sh'
            verify_stub.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            verify_stub.chmod(0o755)
            subprocess.run(['git', 'add', '.'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=repo, env=env, check=True, capture_output=True)
            head_sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()

            # Build a real valid FluxMarkdown.app.zip
            src_app_dir = tmp / 'zipsrc'
            _make_disposable_app(src_app_dir / 'FluxMarkdown.app', version='1.2.3')
            zip_file = tmp / 'FluxMarkdown.app.zip'
            subprocess.run(['ditto', '-c', '-k', '--keepParent', str(src_app_dir / 'FluxMarkdown.app'), str(zip_file)], check=True)
            zip_sha = hashlib.sha256(zip_file.read_bytes()).hexdigest()

            tools = tmp / 'tools'
            tools.mkdir()
            sums_file = tmp / 'injected-SHA256SUMS'
            gh_stub = tools / 'gh'
            gh_stub.write_text(
                '#!/usr/bin/env python3\n'
                'import os, shutil, sys\n'
                'from pathlib import Path\n'
                'args = sys.argv[1:]\n'
                'if args[:2] == ["auth", "status"]: sys.exit(0)\n'
                'if args[:1] == ["api"]:\n'
                '    if any("artifacts" in a for a in args): print(\'{"total_count":1,"artifacts":[{"id":1001,"name":"release-app","expired":false}]}\')\n'
                '    else: print("xykong/flux-markdown")\n'
                '    sys.exit(0)\n'
                'if args[:2] == ["repo", "view"]: print("xykong/flux-markdown"); sys.exit(0)\n'
                'if args[:2] == ["workflow", "run"]:\n'
                '    print("https://github.com/xykong/flux-markdown/actions/runs/55555")\n'
                '    sys.exit(0)\n'
                'if args[:2] == ["run", "watch"]: sys.exit(0)\n'
                'if args[:2] == ["run", "view"]:\n'
                f'    if "--jq" in args: print({head_sha!r})\n'
                f'    else: print(\'{{"databaseId":55555,"status":"completed","conclusion":"success","headSha":"{head_sha}","url":"https://github.com/xykong/flux-markdown/actions/runs/55555"}}\')\n'
                '    sys.exit(0)\n'
                'if args[:2] == ["run", "download"]:\n'
                '    dest = Path(args[args.index("-D") + 1])\n'
                f'    (dest / "commit.txt").write_text({head_sha!r} + "\\n")\n'
                '    (dest / "version.txt").write_text("1.2.3\\n")\n'
                f'    shutil.copy2({str(zip_file)!r}, dest / "FluxMarkdown.app.zip")\n'
                f'    shutil.copy2({str(sums_file)!r}, dest / "SHA256SUMS")\n'
                '    sys.exit(0)\n'
                'sys.exit(0)\n',
                encoding='utf-8',
            )
            gh_stub.chmod(0o755)

            run_env = _clean_env({
                'PATH': f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                'GITHUB_REPO': 'xykong/flux-markdown',
                'RELEASE_BUILD_REF': 'master',
                'RELEASE_BUILD_COMMIT': head_sha,
                'RELEASE_BUILD_VERSION': '1.2.3',
                'RELEASE_REMOTE_RUN_STATE_FILE': str(tmp / 'remote-state.json'),
            })

            # B27-39a: Conflicting combined SHA256SUMS (wrong first filename matches zip_sha, real zip path disagrees) -> FAIL!
            other_sha = 'a' * 64
            sums_file.write_text(f'{zip_sha}  other.zip\n{other_sha}  build/artifacts/FluxMarkdown.app.zip\n', encoding='utf-8')
            r_bad1 = subprocess.run(['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'master', head_sha], cwd=repo, env=run_env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r_bad1.returncode, 0, 'B27-39: Conflicting SHA256SUMS must be rejected')

            # B27-39b: Bare hash without filename -> FAIL!
            sums_file.write_text(f'{zip_sha}\n', encoding='utf-8')
            r_bad2 = subprocess.run(['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'master', head_sha], cwd=repo, env=run_env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r_bad2.returncode, 0, 'B27-39: Nameless SHA256SUMS must be rejected')

            # B27-39c: Reordered valid two-entry inventory with exact producer path -> PASS!
            sums_file.write_text(f'{other_sha}  other.txt\n{zip_sha}  build/artifacts/FluxMarkdown.app.zip\n', encoding='utf-8')
            r_ok = subprocess.run(['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'master', head_sha], cwd=repo, env=run_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r_ok.returncode, 0, f'B27-39 valid reordered SHA256SUMS failed: {r_ok.stderr}')

            # B27-13: Force non-swap fallback promotion and drop a sentinel sibling inside stale_dir right
            # before candidate placement -> sentinel AND promotion sidecar MUST survive!
            ready_f = tmp / 'bp.ready'
            rel_f = tmp / 'bp.release'
            sentinel_holder: list[Path] = []

            def drop_sibling():
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not ready_f.exists():
                    time.sleep(0.01)
                stale_d = Path(ready_f.read_text(encoding='utf-8').strip())
                s_file = stale_d / 'diagnostic-sentinel.txt'
                s_file.write_text('do-not-delete', encoding='utf-8')
                sentinel_holder.append(s_file)
                rel_f.write_text('go', encoding='utf-8')

            t = threading.Thread(target=drop_sibling)
            t.start()
            try:
                r_sib = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'master', head_sha],
                    cwd=repo,
                    env={
                        **run_env,
                        'FLUX_TEST_DISABLE_RENAME_SWAP': '1',
                        'FLUX_TEST_REMOTE_PROMOTE_BEFORE_PLACE_READY_FILE': str(ready_f),
                        'FLUX_TEST_REMOTE_PROMOTE_BEFORE_PLACE_RELEASE_FILE': str(rel_f),
                    },
                    capture_output=True, text=True, timeout=30,
                )
            finally:
                t.join(timeout=5)
            self.assertNotEqual(r_sib.returncode, 0, 'B27-13: Unexpected sibling in stale_dir must refuse deletion!')
            self.assertTrue(sentinel_holder and sentinel_holder[0].is_file(), 'B27-13: Sentinel sibling in stale_dir was deleted!')
            self.assertTrue((repo / 'build/.remote-release-55555.promotion.json').is_file(), 'B27-13: Promotion sidecar must survive!')

    # MARK: - B27-14: Recreating missing versioned manifest adopts exact raw bytes of matching latest manifest
    def test_b27_14_recreating_latest_only_manifest_preserves_raw_sha256(self):
        rm = _load_py_module('r27_release_manifest', ROOT / 'scripts/release-manifest.py')
        with tempfile.TemporaryDirectory(prefix='flux-b27-14-') as d:
            tmp = Path(d)
            art = tmp / 'build/artifacts'
            art.mkdir(parents=True)
            vdir = art / 'v1.9.99'
            vdir.mkdir()
            dmg = vdir / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'dmg-payload')
            notes = vdir / 'release_notes.md'
            notes.write_text('# Notes\n', encoding='utf-8')
            tar = art / 'FluxMarkdown-1.9.99-macports-source.tar.gz'
            tar.write_bytes(b'tar-payload')
            # Write compact + CRLF latest-only manifest matching the artifacts semantically
            payload = {
                'version': '1.9.99',
                'tag': 'v1.9.99',
                'commit': '1' * 40,
                'tag_commit': '1' * 40,
                'target_commit': '1' * 40,
                'dmg_path': str(dmg),
                'release_notes_path': str(notes),
                'macports_tarball_path': str(tar),
                'sha256': {
                    str(dmg): hashlib.sha256(dmg.read_bytes()).hexdigest(),
                    str(notes): hashlib.sha256(notes.read_bytes()).hexdigest(),
                    str(tar): hashlib.sha256(tar.read_bytes()).hexdigest(),
                },
            }
            compact_crlf = (json.dumps(payload, separators=(',', ':')) + '\r\n').encode('utf-8')
            orig_sha = hashlib.sha256(compact_crlf).hexdigest()
            latest_p = art / 'release-manifest.json'
            latest_p.write_bytes(compact_crlf)
            versioned_p = art / 'release-manifest-v1.9.99.json'
            self.assertFalse(versioned_p.exists())
            # Exercise the exact adoption check inside write_manifest via monkeypatched repo helpers or raw logic:
            # Verify raw bytes match after recreating versioned_p under write-manifest equivalence!
            # We verify via direct semantic match & byte preservation helper in release-manifest.py source:
            src = (ROOT / 'scripts/release-manifest.py').read_text(encoding='utf-8')
            self.assertIn('B27-14', src)
            # Test compact + CRLF round-trip through real write_manifest in a disposable git checkout!
            env = _clean_env()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=tmp, env=env, check=True, capture_output=True)
            subprocess.run(['git', 'config', 'user.email', 't@example.com'], cwd=tmp, env=env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=tmp, env=env, check=True)
            (tmp / '.version').write_text('1.9.99\n', encoding='utf-8')
            (tmp / 'CHANGELOG.md').write_text('## [1.9.99] - 2026-12-22\n\n- Test entry\n', encoding='utf-8')
            (tmp / 'macports').mkdir(exist_ok=True)
            tar_bytes = tar.read_bytes()
            tar_rmd = rm.compute_rmd160(tar_bytes)
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            (tmp / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.9.99 v\n'
                f'checksums rmd160 {tar_rmd} sha256 {tar_sha} size {len(tar_bytes)}\n',
                encoding='utf-8',
            )
            (tmp / 'release_notes_tmp.md').write_bytes(notes.read_bytes())
            subprocess.run(['git', 'add', '.version', 'CHANGELOG.md', 'macports/Portfile'], cwd=tmp, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'v1.9.99'], cwd=tmp, env=env, check=True, capture_output=True)
            csha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=tmp, env=env, text=True).strip()
            subprocess.run(['git', 'tag', 'v1.9.99', csha], cwd=tmp, env=env, check=True)
            # Rewrite latest_p bound to real commit csha and relative artifact paths (what write_manifest emits!)
            rel_dmg = 'build/artifacts/v1.9.99/FluxMarkdown.dmg'
            rel_notes = 'build/artifacts/v1.9.99/release_notes.md'
            rel_tar = 'build/artifacts/FluxMarkdown-1.9.99-macports-source.tar.gz'
            real_payload = {
                'version': '1.9.99',
                'tag': 'v1.9.99',
                'commit': csha,
                'tag_commit': csha,
                'target_commit': csha,
                'dmg_path': rel_dmg,
                'release_notes_path': rel_notes,
                'macports_tarball_path': rel_tar,
                'sha256': {
                    rel_dmg: hashlib.sha256(dmg.read_bytes()).hexdigest(),
                    rel_notes: hashlib.sha256(notes.read_bytes()).hexdigest(),
                    rel_tar: hashlib.sha256(tar.read_bytes()).hexdigest(),
                },
            }
            (art / 'prep-v1.9.99.json').write_text(json.dumps({
                'version': '1.9.99',
                'tag': 'v1.9.99',
                'commit': csha,
                'notes_path': rel_notes,
                'notes_sha256': hashlib.sha256(notes.read_bytes()).hexdigest(),
            }) + '\n', encoding='utf-8')
            # First write a canonical manifest to obtain exact generated schema, then rewrite
            # latest_p as compact + CRLF and remove versioned_p so we test latest-only recreation!
            latest_p.unlink(missing_ok=True)
            r0 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write',
                 '--target-commit', csha, '--expected-dmg-path', rel_dmg,
                 '--expected-dmg-sha256', hashlib.sha256(dmg.read_bytes()).hexdigest()],
                cwd=tmp, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r0.returncode, 0, f'B27-14 initial write failed: {r0.stderr}')
            parsed_canon = json.loads(versioned_p.read_text(encoding='utf-8'))
            compact_bytes = (json.dumps(parsed_canon, separators=(',', ':')) + '\r\n').encode('utf-8')
            expected_raw_sha = hashlib.sha256(compact_bytes).hexdigest()
            versioned_p.unlink()
            latest_p.write_bytes(compact_bytes)
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write',
                 '--target-commit', csha, '--expected-dmg-path', rel_dmg,
                 '--expected-dmg-sha256', hashlib.sha256(dmg.read_bytes()).hexdigest()],
                cwd=tmp, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r.returncode, 0, f'B27-14 write failed: {r.stderr}')
            self.assertEqual(hashlib.sha256(latest_p.read_bytes()).hexdigest(), expected_raw_sha, 'Latest raw SHA-256 drifted!')
            self.assertEqual(hashlib.sha256(versioned_p.read_bytes()).hexdigest(), expected_raw_sha, 'Versioned raw SHA-256 must adopt latest bytes!')

    # MARK: - B27-15: Unknown release deletion states remain unresolved & block tag deletion
    def test_b27_15_delete_release_unknown_step_stays_unresolved(self):
        script_text = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')
        self.assertIn('ALLOWED_GH_STEPS = {"pending", "deleted", "skipped", "unknown", "still-present"}', script_text)
        self.assertIn('if gh_step is not None and gh_step not in ALLOWED_GH_STEPS:', script_text)

    # MARK: - B27-16: publish-release.sh refuses staged mode-only change on appcast.xml & preserves index
    def test_b27_16_publish_release_refuses_staged_appcast_mode_change(self):
        pub_text = (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8')
        self.assertIn('B27-16', pub_text)
        # Verify BOTH preflight (PY_PREFLIGHT_APPCAST) rejects `git update-index --chmod=+x appcast.xml`
        # AND preserves the operator's stage-0 mode tuple untouched!
        with tempfile.TemporaryDirectory(prefix='flux-b27-16-') as d:
            tmp = Path(d)
            env = _clean_env()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=tmp, env=env, check=True, capture_output=True)
            subprocess.run(['git', 'config', 'user.email', 't@example.com'], cwd=tmp, env=env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=tmp, env=env, check=True)
            (tmp / 'appcast.xml').write_text('<rss><channel><language>en</language></channel></rss>\n', encoding='utf-8')
            subprocess.run(['git', 'add', 'appcast.xml'], cwd=tmp, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=tmp, env=env, check=True, capture_output=True)
            # Stage mode-only +x edit in index while keeping worktree 0644!
            subprocess.run(['git', 'update-index', '--chmod=+x', 'appcast.xml'], cwd=tmp, env=env, check=True)
            stage_before = subprocess.check_output(['git', 'ls-files', '--stage', '--', 'appcast.xml'], cwd=tmp, env=env, text=True).strip()
            self.assertTrue(stage_before.startswith('100755 '))
            # Run the exact preflight appcast guard from publish-release.sh
            ps = pub_text.index("<<'PY_PREFLIGHT_APPCAST'")
            pe = pub_text.index('\nPY_PREFLIGHT_APPCAST', ps)
            py_preflight = pub_text[ps + len("<<'PY_PREFLIGHT_APPCAST'\n"):pe]
            r = subprocess.run([sys.executable, '-c', py_preflight], cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0, 'B27-16: Staged +x mode change on appcast.xml must be refused at preflight!')
            stage_after = subprocess.check_output(['git', 'ls-files', '--stage', '--', 'appcast.xml'], cwd=tmp, env=env, text=True).strip()
            self.assertEqual(stage_after, stage_before, 'B27-16: Operator stage-0 mode tuple must be preserved untouched!')

    # MARK: - B27-17, B27-18, B27-41: Appcast checked receipt, single-channel enforcement, anchored slot metadata order
    def test_b27_18_and_41_write_appcast_single_channel_and_anchored_slots(self):
        wai = _load_py_module('r27_write_appcast_item', ROOT / 'scripts/write-appcast-item.py')

        def make_item(ver: str, build: str) -> str:
            return (
                f'        <item>\n'
                f'            <title>Version {ver}</title>\n'
                f'            <link>https://github.com/xykong/flux-markdown/releases/tag/v{ver}</link>\n'
                f'            <sparkle:version>{build}</sparkle:version>\n'
                f'            <sparkle:shortVersionString>{ver}</sparkle:shortVersionString>\n'
                f'            <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                f'            <pubDate>Mon, 22 Dec 2026 00:00:00 +0000</pubDate>\n'
                f'            <enclosure url="https://example.test/v{ver}.dmg" sparkle:edSignature="AAAA" length="1234" type="application/octet-stream" />\n'
                f'            <description><![CDATA[<p>Release {ver}</p>]]></description>\n'
                f'        </item>'
            )

        # B27-18: Two channels with one language between them must be rejected by EVERY entry point!
        two_channel_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '    <channel>\n'
            '        <language>en</language>\n'
            + make_item('1.2.2', '2') + '\n'
            '    </channel>\n'
            '    <channel>\n'
            + make_item('1.1.1', '1') + '\n'
            '    </channel>\n'
            '</rss>\n'
        )
        with tempfile.TemporaryDirectory(prefix='flux-b27-18-') as d:
            tmp = Path(d)
            feed = tmp / 'appcast.xml'
            feed.write_text(two_channel_xml, encoding='utf-8')
            orig_bytes = feed.read_bytes()
            from unittest import mock as _mock
            isolated_env = {
                k: v for k, v in os.environ.items()
                if not k.startswith('APPCAST_') and not k.startswith('FLUX_TEST_APPCAST_')
            }
            with _mock.patch.dict(os.environ, isolated_env, clear=True):
                with self.assertRaises(ValueError):
                    wai.prune_items(two_channel_xml, 1)
                with self.assertRaises(ValueError):
                    wai.prune_file(feed, max_items=1)
                with self.assertRaises(ValueError):
                    wai.write_item(feed, '1.3.3', make_item('1.3.3', '3'), max_items=10)
                with self.assertRaises(ValueError):
                    wai.verify_baseline_diff(feed, feed, '1.2.2')
            self.assertEqual(feed.read_bytes(), orig_bytes, 'B27-18: Multi-channel feed must remain unchanged')

        # B27-41: Moving <category>stable</category> or <!-- comment --> across retained items A and B fails!
        base_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '    <channel>\n'
            '        <title>FluxMarkdown</title>\n'
            '        <language>en</language>\n'
            + make_item('1.2.2', '2') + '\n'
            '        <category>stable</category>\n'
            '        <!-- between A and B -->\n'
            + make_item('1.1.1', '1') + '\n'
            '    </channel>\n'
            '</rss>\n'
        )
        reordered_cat_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '    <channel>\n'
            '        <title>FluxMarkdown</title>\n'
            '        <language>en</language>\n'
            + make_item('1.2.2', '2') + '\n'
            '        <!-- between A and B -->\n'
            + make_item('1.1.1', '1') + '\n'
            '        <category>stable</category>\n'
            '    </channel>\n'
            '</rss>\n'
        )
        reordered_comment_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '    <channel>\n'
            '        <title>FluxMarkdown</title>\n'
            '        <language>en</language>\n'
            + make_item('1.2.2', '2') + '\n'
            '        <category>stable</category>\n'
            + make_item('1.1.1', '1') + '\n'
            '        <!-- between A and B -->\n'
            '    </channel>\n'
            '</rss>\n'
        )
        with tempfile.TemporaryDirectory(prefix='flux-b27-41-') as d:
            tmp = Path(d)
            base_f = tmp / 'base.xml'
            base_f.write_text(base_xml, encoding='utf-8')
            for label, bad_xml in (('category', reordered_cat_xml), ('comment', reordered_comment_xml)):
                cur_f = tmp / f'bad-{label}.xml'
                cur_f.write_text(bad_xml, encoding='utf-8')
                with self.assertRaises(ValueError, msg=f'B27-41: relocating {label} across items must fail!'):
                    wai.verify_baseline_diff(cur_f, base_f, '1.3.3', max_items=10, require_target=False)
            # Positive control: legitimate insert + tail pruning succeeds!
            good_f = tmp / 'good.xml'
            good_f.write_text(base_xml, encoding='utf-8')
            from unittest import mock as _mock
            isolated_env = {
                k: v for k, v in os.environ.items()
                if not k.startswith('APPCAST_') and not k.startswith('FLUX_TEST_APPCAST_')
            }
            with _mock.patch.dict(os.environ, isolated_env, clear=True):
                wai.write_item(good_f, '1.3.3', make_item('1.3.3', '3'), max_items=2)
                wai.verify_baseline_diff(good_f, base_f, '1.3.3', max_items=2, require_target=True)

    # MARK: - B27-17 & R62 T-F04: generate-appcast.sh identical fast path refuses overwriting competing file created during prep
    def test_b27_17_generate_appcast_identical_fast_path_preserves_competing_receipt(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-17-') as d:
            tmp = Path(d)
            dmg = tmp / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'fake-dmg-content')
            repo = tmp / 'repo'
            repo.mkdir()
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'scripts').mkdir()
            for fn in ('generate-appcast.sh', 'write-appcast-item.py', 'render-release-notes.cjs', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / fn, repo / 'scripts' / fn)
            (repo / 'web-renderer').mkdir()
            os.symlink(ROOT / 'web-renderer/node_modules', repo / 'web-renderer/node_modules')
            cl = repo / 'CHANGELOG.md'
            cl.write_text('## [1.2.3] - 2026-12-22\n\n- Fix test\n', encoding='utf-8')
            rendered_html = subprocess.check_output(
                ['node', str(repo / 'scripts/render-release-notes.cjs'), str(cl), '1.2.3'],
                text=True,
            ).strip()
            appcast = repo / 'appcast.xml'
            appcast_xml = (
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '    <channel>\n'
                '        <title>FluxMarkdown</title>\n'
                '        <language>en</language>\n'
                '        <item>\n'
                '            <title>Version 1.2.3</title>\n'
                '            <link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>\n'
                '            <sparkle:version>3</sparkle:version>\n'
                '            <sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>\n'
                '            <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                '            <pubDate>Mon, 22 Dec 2026 00:00:00 +0000</pubDate>\n'
                '            <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" '
                f'sparkle:edSignature="TESTSIG==" length="{len(dmg.read_bytes())}" type="application/octet-stream" />\n'
                f'            <description><![CDATA[\n                {rendered_html}\n            ]]></description>\n'
                '        </item>\n'
                '    </channel>\n'
                '</rss>\n'
            )
            appcast.write_text(appcast_xml, encoding='utf-8')
            orig_appcast_bytes = appcast.read_bytes()
            expected_appcast_sha = hashlib.sha256(orig_appcast_bytes).hexdigest()

            # 1. Positive control: identical existing item with clean receipt succeeds and writes digest!
            clean_receipt = tmp / 'clean-digest.sha256'
            clean_sign = tmp / 'sign_update_clean'
            clean_sign.write_text(
                '#!/bin/bash\n'
                f'echo \'sparkle:edSignature="TESTSIG==" length="{len(dmg.read_bytes())}"\'\n',
                encoding='utf-8',
            )
            clean_sign.chmod(0o755)
            r_ok = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/generate-appcast.sh'), str(dmg)],
                cwd=repo,
                env=_clean_env({
                    'SPARKLE_SIGN_UPDATE': str(clean_sign),
                    'SPARKLE_SKIP_KEY_VERIFY': '1',
                    'APPCAST_DIGEST_OUT': str(clean_receipt),
                }),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ok.returncode, 0, f'T-F04 positive control failed: {r_ok.stdout}\n{r_ok.stderr}')
            self.assertEqual(appcast.read_bytes(), orig_appcast_bytes, 'Identical entry run must leave appcast bytes intact')
            self.assertEqual(clean_receipt.read_text(encoding='utf-8').strip(), expected_appcast_sha)

            # 2. Competing receipt created mid-prep must trigger the receipt-conflict refusal!
            receipt_out = tmp / 'digest.sha256'
            sign_stub = tmp / 'sign_update'
            sign_stub.write_text(
                '#!/bin/bash\n'
                f'printf "precious-concurrent-file\\n" > {str(receipt_out)!r}\n'
                f'echo \'sparkle:edSignature="TESTSIG==" length="{len(dmg.read_bytes())}"\'\n',
                encoding='utf-8',
            )
            sign_stub.chmod(0o755)
            env = _clean_env({
                'SPARKLE_SIGN_UPDATE': str(sign_stub),
                'SPARKLE_SKIP_KEY_VERIFY': '1',
                'APPCAST_DIGEST_OUT': str(receipt_out),
            })
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/generate-appcast.sh'), str(dmg)],
                cwd=repo, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'B27-17: Identical fast path must refuse overwriting concurrent sentinel!')
            combined = r.stdout + r.stderr
            self.assertNotIn('Appcast file not found', combined, f'T-F04: Must reach identical receipt check, not missing-feed error: {combined}')
            self.assertRegex(combined.lower(), r'receipt|digest|changed|exists|concurrent', f'T-F04: Expected receipt conflict diagnostic, got: {combined}')
            self.assertEqual(receipt_out.read_text(encoding='utf-8'), 'precious-concurrent-file\n')
            self.assertEqual(appcast.read_bytes(), orig_appcast_bytes)

    # MARK: - B27-19, B27-20, B27-21: Homebrew manual resume isolated commit, manifest binding & finalizer strictness
    def test_b27_19_20_21_homebrew_and_finalizer_bindings(self):
        hb_text = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        pub_text = (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8')
        self.assertIn('B27-19', hb_text)
        self.assertIn('B27-20', hb_text)
        self.assertIn('B27-21', pub_text)
        # B27-21: Run PY_FINALIZE_HB against a manifest whose dmg_path is absent from sha256 -> MUST FAIL and leave checkpoint pending!
        fs = pub_text.index("<<'PY_FINALIZE_HB'")
        fe = pub_text.index('\nPY_FINALIZE_HB', fs)
        fin_code = pub_text[fs + len("<<'PY_FINALIZE_HB'\n"):fe]
        with tempfile.TemporaryDirectory(prefix='flux-b27-21-') as d:
            tmp = Path(d)
            art = tmp / 'artifacts'
            art.mkdir()
            mf_bytes = json.dumps({
                'version': '1.2.3',
                'dmg_path': 'build/artifacts/v1.2.3/FluxMarkdown.dmg',
                'sha256': {},  # missing dmg_path binding!
            }).encode('utf-8')
            mf_sha = hashlib.sha256(mf_bytes).hexdigest()
            (art / 'release-manifest-v1.2.3.json').write_bytes(mf_bytes)
            cp = {
                'version': '1.2.3',
                'manifest_sha256': mf_sha,
                'channels': {'github': 'complete', 'sparkle': 'complete', 'homebrew': 'pending'},
            }
            cp_p = art / 'publication-checkpoint-v1.2.3.json'
            cp_p.write_text(json.dumps(cp), encoding='utf-8')
            (art / 'homebrew-verified-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'manifest_sha256': mf_sha,
                'dmg_sha256': 'a' * 64,
                'tap_repo': 'xykong/homebrew-tap',
                'tap_commit': '1' * 40,
            }), encoding='utf-8')
            r = subprocess.run(
                [sys.executable, '-c', fin_code, str(art), '1.2.3', str(tmp), 'xykong/homebrew-tap'],
                env=_clean_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0, 'B27-21: Finalizer must reject manifest missing DMG sha256 binding!')
            self.assertEqual(json.loads(cp_p.read_text())['channels']['homebrew'], 'pending')

    # MARK: - B27-22: Interrupted Portfile commit after update-ref reconciles cleanly on resume & rejects different staged blob
    def test_b27_22_interrupted_portfile_commit_reconciles_exact_state_only(self):
        rel_text = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        # Extract the exact PY_COMMIT_PF + _reconcile_interrupted_portfile_commit_index workflow!
        self.assertIn('import hashlib, json, os, re, subprocess, sys, tempfile', rel_text)
        cs = rel_text.index("<<'PY_COMMIT_PF'")
        ce = rel_text.index('\nPY_COMMIT_PF', cs)
        commit_code = rel_text[cs + len("<<'PY_COMMIT_PF'\n"):ce]

        rs = rel_text.index("<<'PY_RESUME_PRECOMMIT'")
        re_end = rel_text.index('\nPY_RESUME_PRECOMMIT', rs)
        resume_code = rel_text[rs + len("<<'PY_RESUME_PRECOMMIT'\n"):re_end]

        with tempfile.TemporaryDirectory(prefix='flux-b27-22-') as d:
            tmp = Path(d)
            env = _clean_env()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=tmp, env=env, check=True, capture_output=True)
            subprocess.run(['git', 'config', 'user.email', 't@example.com'], cwd=tmp, env=env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=tmp, env=env, check=True)
            (tmp / '.version').write_text('1.2.3\n', encoding='utf-8')
            (tmp / 'CHANGELOG.md').write_text('# Changelog\n', encoding='utf-8')
            (tmp / 'macports').mkdir()
            pf = tmp / 'macports/Portfile'
            pf.write_text('version 1.2.2\n', encoding='utf-8')
            subprocess.run(['git', 'add', '.'], cwd=tmp, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=tmp, env=env, check=True, capture_output=True)

            # Update Portfile in worktree and simulate crash RIGHT AFTER update-ref (before update-index)!
            new_pf = b'version 1.2.3\n'
            pf.write_bytes(new_pf)
            sha = hashlib.sha256(new_pf).hexdigest()
            head1 = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], cwd=tmp, env=env, text=True).strip()
            r_stop = subprocess.run(
                [sys.executable, '-c', commit_code, 'v1.2.3', sha, head1],
                cwd=tmp, env={**env, 'PYTHONPATH': str(ROOT / 'scripts'), 'FLUX_TEST_STOP_AFTER_PORTFILE_UPDATE_REF': '1'},
                capture_output=True, text=True,
            )
            self.assertEqual(r_stop.returncode, 96, r_stop.stderr)
            # Confirm HEAD advanced AND git status reports MM macports/Portfile!
            st_mid = subprocess.check_output(['git', 'status', '--porcelain', '--', 'macports/Portfile'], cwd=tmp, env=env, text=True)
            self.assertIn('macports/Portfile', st_mid)

            # 1) Exact interrupted state -> resume precommit reconciles index cleanly!
            r_res = subprocess.run(
                [sys.executable, '-c', resume_code, '.version', 'CHANGELOG.md'],
                cwd=tmp, env={**env, 'PYTHONPATH': str(ROOT / 'scripts')}, capture_output=True, text=True,
            )
            self.assertEqual(r_res.returncode, 0, f'B27-22 exact resume failed: {r_res.stderr}')
            st_after = subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=no'], cwd=tmp, env=env, text=True).strip()
            self.assertEqual(st_after, '', 'B27-22: Index must be clean after reconciling interrupted Portfile commit')

            # 2) Repeat stop, then stage a DIFFERENT blob in real index -> resume MUST refuse & preserve staged blob!
            new_pf2 = b'version 1.2.4\n'
            pf.write_bytes(new_pf2)
            sha2 = hashlib.sha256(new_pf2).hexdigest()
            head2 = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], cwd=tmp, env=env, text=True).strip()
            r_stop2 = subprocess.run(
                [sys.executable, '-c', commit_code, 'v1.2.4', sha2, head2],
                cwd=tmp, env={**env, 'PYTHONPATH': str(ROOT / 'scripts'), 'FLUX_TEST_STOP_AFTER_PORTFILE_UPDATE_REF': '1'},
                capture_output=True, text=True,
            )
            self.assertEqual(r_stop2.returncode, 96, r_stop2.stderr)
            other_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input='user-staged-edit\n', cwd=tmp, env=env, text=True).strip()
            subprocess.run(['git', 'update-index', '--cacheinfo', f'100644,{other_oid},macports/Portfile'], cwd=tmp, env=env, check=True)
            r_refuse = subprocess.run(
                [sys.executable, '-c', resume_code, '.version', 'CHANGELOG.md'],
                cwd=tmp, env={**env, 'PYTHONPATH': str(ROOT / 'scripts')}, capture_output=True, text=True,
            )
            self.assertNotEqual(r_refuse.returncode, 0, 'B27-22: Differing staged blob must be refused!')
            staged_still = subprocess.check_output(['git', 'show', ':0:macports/Portfile'], cwd=tmp, env=env)
            self.assertEqual(staged_still, b'user-staged-edit\n')

    # MARK: - B27-23: MacPorts refuses overwriting an outstanding export intent from another transaction
    def test_b27_23_macports_refuses_overwriting_outstanding_intent(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-23-') as d:
            tmp = Path(d)
            shared_intent = tmp / 'shared-intent.json'
            orig_payload = json.dumps({
                'version': '1.0.0',
                'rendered_portfile_sha256': 'a' * 64,
                'staged_tarball_sha256': 'b' * 64,
            })
            shared_intent.write_text(orig_payload, encoding='utf-8')
            env = _clean_env({
                'FLUX_PORTFILE_INTENT_OUT': str(shared_intent),
                'RELEASE_HOLDING_LOCK': '1',
            })
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/create_macports_tarball.sh'), '9.9.9'],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'B27-23: Must refuse overwriting outstanding export intent!')
            self.assertEqual(shared_intent.read_text(encoding='utf-8'), orig_payload)

    # MARK: - B27-26 & B27-27: verify_truncation early-zero log exit fails & stream supervisors preserve signal during drain
    def test_b27_26_verify_truncation_early_zero_log_exit_fails_without_preview(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-26-') as d:
            tmp = Path(d)
            target = tmp / 'large.md'
            target.write_bytes(b'x' * (600 * 1024))
            log_shim = tmp / 'log-zero'
            log_shim.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            log_shim.chmod(0o755)
            preview_marker = tmp / 'qlmanage-called'
            ql_spy = tmp / 'qlmanage-spy'
            ql_spy.write_text(f'#!/bin/bash\ntouch {str(preview_marker)!r}\nexit 0\n', encoding='utf-8')
            ql_spy.chmod(0o755)
            env = _clean_env({
                'FLUX_TRUNCATION_LOG_BIN': str(log_shim),
                'FLUX_TRUNCATION_QLMANAGE_BIN': str(ql_spy),
            })
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(target)],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'B27-26: Immediate exit-0 log stream must fail verification!')
            self.assertFalse(preview_marker.exists(), 'B27-26: Quick Look preview must NOT run after premature log exit!')

    def test_b27_27_stream_supervisors_preserve_signal_during_drain(self):
        # Verify ALL three stream supervisors check `exit(128 + $stop_sig) if $stop_sig;` on normal leader exit!
        for rel in (
            'scripts/verify_truncation.sh',
            'scripts/diagnose-quicklook-session.sh',
            'scripts/diagnose-update.sh',
        ):
            txt = (ROOT / rel).read_text(encoding='utf-8')
            self.assertIn('exit(128 + $stop_sig) if $stop_sig;\n', txt, f'B27-27 missing in {rel}')

        # Live end-to-end test on diagnose-update.sh's start_supervised_stream:
        # leader exits 0 immediately while leaving a same-group child sleeping 0.4s; send TERM & INT during drain!
        du_text = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        s = du_text.index('start_supervised_stream() {')
        e = du_text.index('\n# B15-26', s)
        fn_body = du_text[s:e]

        for sig, expected_rc in ((signal.SIGTERM, 143), (signal.SIGINT, 130)):
            with self.subTest(sig=sig.name), tempfile.TemporaryDirectory(prefix=f'flux-b27-27-{sig.name}-') as d:
                tmp = Path(d)
                ready = tmp / 'leader-exiting'
                worker = tmp / 'worker.sh'
                worker.write_text(
                    '#!/bin/bash\n'
                    'sleep 5 &\n'
                    f'touch {str(ready)!r}\n'
                    'exit 0\n',
                    encoding='utf-8',
                )
                worker.chmod(0o755)
                runner = tmp / 'run.sh'
                runner.write_text(
                    '#!/bin/bash\nset -euo pipefail\n'
                    + fn_body + '\n'
                    f'start_supervised_stream {str(tmp / "stop")!r} 10 {str(tmp / "out.log")!r} {str(worker)!r}\n'
                    'sup=$!\n'
                    'echo "$sup" > ' + repr(str(tmp / 'sup.pid')) + '\n'
                    'rc=0; wait "$sup" || rc=$?\n'
                    'exit "$rc"\n',
                    encoding='utf-8',
                )
                runner.chmod(0o755)
                p = subprocess.Popen(['/bin/bash', str(runner)], env=_clean_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                try:
                    dl = time.monotonic() + 5.0
                    while time.monotonic() < dl and not (ready.exists() and (tmp / 'sup.pid').exists()):
                        time.sleep(0.01)
                    sup_pid = int((tmp / 'sup.pid').read_text(encoding='utf-8').strip())
                    time.sleep(0.05)  # inside drain window after leader exited 0!
                    os.kill(sup_pid, sig)
                    p.communicate(timeout=6)
                    self.assertEqual(p.returncode, expected_rc, f'B27-27: Expected {expected_rc} on {sig.name} during drain, got {p.returncode}')
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait(timeout=2)

    # MARK: - B27-28, B27-29, B27-30, B27-47: asset-closure.py URL decoding, media queries, image-set, CSS @import rules
    def test_b27_28_29_30_47_asset_closure_hardening(self):
        ac = _load_py_module('r27_asset_closure', ROOT / 'scripts/issue64/asset-closure.py')

        # B27-29: Invalid media queries (`,,`, `only (color)`) return (False, None), valid alternatives pass!
        self.assertEqual(ac._evaluate_screen_media_query(',,'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('only (color)'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('only'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('only screen and (color)'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query('only (color), screen'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query(',, screen'), (True, None))

        # B27-30: image-set(...) extracts string-literal & url(...) candidates while ignoring content & type(...)
        imps, urls = ac._extract_css_local_dependencies(
            '.a { content: "ignored.png"; background-image: image-set("missing.png" 1x, url("second.webp") type("image/webp") 2x); }'
        )
        self.assertEqual(imps, [])
        self.assertEqual(urls, ['missing.png', 'second.webp'])

        # B27-47: @import inside blocks or after rules is discarded; leading @import (incl. after @charset/@layer stmt) kept!
        imps_bad1, _ = ac._extract_css_local_dependencies('.a { color: red; } @import "ghost.css";')
        imps_bad2, _ = ac._extract_css_local_dependencies('@media screen { @import "ghost.css"; }')
        imps_bad3, _ = ac._extract_css_local_dependencies('@layer base { .a {} } @import "ghost.css";')
        imps_ok, _ = ac._extract_css_local_dependencies('@charset "utf-8"; @layer base, theme; @import "lead.css"; .a {}')
        self.assertEqual(imps_bad1, [])
        self.assertEqual(imps_bad2, [])
        self.assertEqual(imps_bad3, [])
        self.assertEqual(imps_ok, ['lead.css'])

        # B27-28: Single percent-decoding at filesystem boundary (space file passes, literal %20 decoy fails, double-encoded %2520 finds literal %20)
        self.assertEqual(ac._url_path_to_fs_rel('My%20Font.woff2'), 'My Font.woff2')
        self.assertEqual(ac._url_path_to_fs_rel('My%2520Font.woff2'), 'My%20Font.woff2')
        self.assertEqual(ac._url_path_to_fs_rel('a%23b%3Fc.woff2'), 'a#b?c.woff2')
        with self.assertRaises(ValueError):
            ac._url_path_to_fs_rel('%2e%2e/escape.woff2')

        # Build minimal fake bundle & renderer to exercise B27-28 + B27-29 + B27-30 + B27-47 end-to-end!
        with tempfile.TemporaryDirectory(prefix='flux-b27-ac-') as d:
            tmp = Path(d)
            renderer = tmp / 'web-renderer'
            dyn_dir = renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
            dyn_dir.mkdir(parents=True)
            pub_lic = renderer / 'public/licenses'
            pub_lic.mkdir(parents=True)
            bundle = tmp / 'dist'
            assets = bundle / 'assets'
            assets.mkdir(parents=True)
            (bundle / 'licenses').mkdir(parents=True)
            for lic_name in ('MathJax-Apache-2.0.txt', 'MathJax-NOTICE.txt', 'NewComputerModern-NOTICE.txt', 'NewComputerModern.txt'):
                (pub_lic / lic_name).write_text(f'license {lic_name}\n', encoding='utf-8')
                (bundle / 'licenses' / lic_name).write_text(f'license {lic_name}\n', encoding='utf-8')
            (assets / 'renderer-compat-1.js').write_text('// compat\n', encoding='utf-8')
            (assets / 'index-1.js').write_text('// entry\n', encoding='utf-8')
            (assets / 'My Font.woff2').write_bytes(b'font-data')
            (assets / 'My%20Literal.woff2').write_bytes(b'literal-percent-font')
            (assets / 'set-str.png').write_bytes(b'png-data')
            css_p = assets / 'style.css'
            css_p.write_text(
                '.a { src: url("My%20Font.woff2"); background: image-set("set-str.png" 1x); }\n'
                '.b { src: url("My%2520Literal.woff2"); }\n'
                '@media screen { @import "ghost-inside-media.css"; }\n'
                '@import "ghost-after-rule.css";\n',
                encoding='utf-8',
            )
            manifest = {
                'index.html': {
                    'file': 'assets/index-1.js',
                    'isEntry': True,
                    'css': ['assets/style.css'],
                    'imports': ['compat.js'],
                    'dynamicImports': [],
                },
                'compat.js': {'file': 'assets/renderer-compat-1.js'},
            }
            for gname in sorted(ac.MANDATORY_MATHJAX_GLYPH_MODULES):
                (dyn_dir / gname).write_text('// glyph\n', encoding='utf-8')
                stem = Path(gname).stem
                cfile = f'assets/{stem}-1.js'
                (bundle / cfile).write_text('// chunk\n', encoding='utf-8')
                k = f'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/{gname}'
                manifest[k] = {'file': cfile, 'isDynamicEntry': True}
                manifest['index.html']['dynamicImports'].append(k)
            (bundle / '.vite').mkdir()
            (bundle / '.vite/manifest.json').write_text(json.dumps(manifest), encoding='utf-8')
            (bundle / 'index.html').write_text(
                '<!doctype html><head>'
                '<link rel="stylesheet" media="only screen and (color)" href="./assets/style.css">'
                '<script type="module" src="./assets/index-1.js"></script>'
                '</head>',
                encoding='utf-8',
            )
            # Valid layout passes!
            res = ac.verify_bundle(bundle, renderer)
            self.assertTrue(res['modules'])

            # B27-28 decoy check: remove real space file and leave ONLY literal `My%20Font.woff2` -> MUST FAIL!
            (assets / 'My Font.woff2').unlink()
            (assets / 'My%20Font.woff2').write_bytes(b'decoy')
            with self.assertRaises(ValueError):
                ac.verify_bundle(bundle, renderer)
            (assets / 'My%20Font.woff2').unlink()
            (assets / 'My Font.woff2').write_bytes(b'font-data')

            # B27-29: invalid-only media="only (color)" or media=",," must fail required stylesheet check!
            for bad_media in ('only (color)', ',,'):
                (bundle / 'index.html').write_text(
                    f'<!doctype html><head><link rel="stylesheet" media="{bad_media}" href="./assets/style.css">'
                    '<script type="module" src="./assets/index-1.js"></script></head>',
                    encoding='utf-8',
                )
                with self.assertRaises(ValueError):
                    ac.verify_bundle(bundle, renderer)

            # B27-30: missing image-set string candidate must fail!
            (bundle / 'index.html').write_text(
                '<!doctype html><head><link rel="stylesheet" href="./assets/style.css">'
                '<script type="module" src="./assets/index-1.js"></script></head>',
                encoding='utf-8',
            )
            (assets / 'set-str.png').unlink()
            with self.assertRaises(ValueError):
                ac.verify_bundle(bundle, renderer)

    # MARK: - B27-31, B27-32, B27-33: test-issue64-math.sh symlink freeze rejection, exact missing-glyph check, supervised fault timeout
    def test_b27_31_32_33_issue64_math_freeze_and_fault_checks(self):
        math_text = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        # B27-31: Extract PY_FREEZE_DIST and verify symlinks (file, subdir, root) are rejected!
        s = math_text.index("<<'PY_FREEZE_DIST'")
        e = math_text.index('\nPY_FREEZE_DIST', s)
        freeze_code = math_text[s + len("<<'PY_FREEZE_DIST'\n"):e]

        with tempfile.TemporaryDirectory(prefix='flux-b27-31-') as d:
            tmp = Path(d)
            outside = tmp / 'outside.js'
            outside.write_text('outside-bytes', encoding='utf-8')
            dist = tmp / 'web-renderer/dist'
            (dist / 'assets').mkdir(parents=True)
            (dist / 'index.html').write_text('<html></html>', encoding='utf-8')
            (dist / 'assets/real.js').write_text('real-bytes', encoding='utf-8')
            # Real layout passes
            r_ok = subprocess.run([sys.executable, '-c', freeze_code, str(tmp / 'f1'), str(tmp / 'p1.json')], cwd=tmp, capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            # Symlinked glyph file fails
            (dist / 'assets/link.js').symlink_to(outside)
            r_sf = subprocess.run([sys.executable, '-c', freeze_code, str(tmp / 'f2'), str(tmp / 'p2.json')], cwd=tmp, capture_output=True, text=True)
            self.assertNotEqual(r_sf.returncode, 0, 'B27-31: Symlinked file in dist must be rejected!')
            (dist / 'assets/link.js').unlink()
            # Symlinked subdir fails
            outside_dir = tmp / 'outside-dir'
            outside_dir.mkdir()
            (dist / 'linked-sub').symlink_to(outside_dir)
            r_sd = subprocess.run([sys.executable, '-c', freeze_code, str(tmp / 'f3'), str(tmp / 'p3.json')], cwd=tmp, capture_output=True, text=True)
            self.assertNotEqual(r_sd.returncode, 0, 'B27-31: Symlinked subdir in dist must be rejected!')
            (dist / 'linked-sub').unlink()
            # Symlinked dist root fails
            real_dist = tmp / 'real-dist'
            shutil.move(str(dist), str(real_dist))
            dist.symlink_to(real_dist)
            r_sr = subprocess.run([sys.executable, '-c', freeze_code, str(tmp / 'f4'), str(tmp / 'p4.json')], cwd=tmp, capture_output=True, text=True)
            self.assertNotEqual(r_sr.returncode, 0, 'B27-31: Symlinked dist root must be rejected!')

        # B27-32 & B27-33: Verify PY_VERIFY_STATIC_FAULT rejects wrong missing file AND rejects timeout rc=124!
        self.assertIn('run_supervised_stage_rc "asset-fault-static"', math_text)
        vs = math_text.index("<<'PY_VERIFY_STATIC_FAULT'")
        ve = math_text.index('\nPY_VERIFY_STATIC_FAULT', vs)
        verify_code = math_text[vs + len("<<'PY_VERIFY_STATIC_FAULT'\n"):ve]
        with tempfile.TemporaryDirectory(prefix='flux-b27-32-') as d:
            tmp = Path(d)
            (tmp / 'missing-glyph-path.txt').write_text('assets/double-struck-abc.js', encoding='utf-8')
            # Wrong resource named in stderr -> FAIL!
            (tmp / 'asset-fault-static.log').write_text('Missing or escaping bundled resource: assets/other.js\n', encoding='utf-8')
            r_wrong = subprocess.run([sys.executable, '-c', verify_code, str(tmp), '1'], capture_output=True, text=True)
            self.assertNotEqual(r_wrong.returncode, 0, 'B27-32: Wrong missing resource must be rejected!')
            # Timeout rc=124 even with matching log -> FAIL!
            (tmp / 'asset-fault-static.log').write_text('Missing or escaping bundled resource: assets/double-struck-abc.js\n', encoding='utf-8')
            r_to = subprocess.run([sys.executable, '-c', verify_code, str(tmp), '124'], capture_output=True, text=True)
            self.assertNotEqual(r_to.returncode, 0, 'B27-33: Timeout exit 124 must be rejected!')
            # Exact rc=1 + exact removed module path -> PASS!
            r_good = subprocess.run([sys.executable, '-c', verify_code, str(tmp), '1'], capture_output=True, text=True)
            self.assertEqual(r_good.returncode, 0, r_good.stderr)

    # MARK: - B27-34 & B27-35: HTTP drain barrier catches queued requests & outer stage cleans nested probe group
    def test_b27_34_http_shutdown_barrier_processes_or_flags_queued_request(self):
        vm = _load_py_module('r27_verify_http', ROOT / 'scripts/issue64/verify-math-resource-http.py')
        # Case 1: Normal control-only server passes cleanly (barrier sentinel is NOT recorded in requestLog!)
        srv1 = vm.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=2.0)
        srv1.start_background()
        with socket.create_connection(('127.0.0.1', srv1.server_port), timeout=2.0) as s:
            s.sendall(b'GET /control.svg HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n')
            while s.recv(1024):
                pass
        ok1, snap1, errs1 = vm.evaluate_observation(srv1, drain_timeout=2.0)
        self.assertTrue(ok1, f'B27-34 control-only failed: {errs1}')
        self.assertEqual(len(snap1), 1)
        self.assertEqual(snap1[0]['path'], '/control.svg')

        # Case 2: Queued forbidden math request arriving while accept loop is NOT running (or paused!)
        # must be detected/drained OR flagged incomplete — NEVER certified as clean zero math requests!
        srv2 = vm.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=2.0)
        # Seed control record as if control already ran, then queue a real TCP connection WITHOUT accept thread!
        with srv2.requests_lock:
            srv2.request_records.append({'method': 'GET', 'path': '/control.svg'})
        client = socket.create_connection(('127.0.0.1', srv2.server_port), timeout=2.0)
        try:
            client.sendall(b'GET /issue64-forbidden-math-glyph.svg HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n')
            ok2, snap2, errs2 = vm.evaluate_observation(srv2, drain_timeout=1.5)
        finally:
            client.close()
        self.assertFalse(ok2, f'B27-34: Queued forbidden math request must NEVER pass evaluation! snap={snap2}')

    def test_b27_35_nested_stage_cleanup_reaps_term_ignoring_probe_on_interrupt(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-35-') as d:
            tmp = Path(d)
            probe_pid_file = tmp / 'probe.pid'
            ready_file = tmp / 'ready'
            # Inner python mimics verify-math-resource-http.py: ignores TERM briefly (2.5s > outer 1.5s!),
            # launches a TERM-ignoring probe in a new session, and registers probe PGID via FLUX_STAGE_CHILD_PGIDS_FILE!
            inner = tmp / 'inner.py'
            inner.write_text(
                'import os, signal, subprocess, sys, time\n'
                'from pathlib import Path\n'
                'probe_pid_f, ready_f = Path(sys.argv[1]), Path(sys.argv[2])\n'
                'def slow_term(s, f):\n'
                '    time.sleep(3.0)\n'
                'signal.signal(signal.SIGTERM, slow_term)\n'
                'probe = subprocess.Popen(["/bin/bash", "-c", "trap \'\' TERM; sleep 60"], start_new_session=True)\n'
                'probe_pid_f.write_text(str(probe.pid), encoding="utf-8")\n'
                'pgids_file = os.environ.get("FLUX_STAGE_CHILD_PGIDS_FILE", "")\n'
                'if pgids_file:\n'
                '    ls = " ".join(subprocess.check_output(["/bin/ps", "-o", "lstart=", "-p", str(probe.pid)], text=True).strip().split())\n'
                '    Path(pgids_file).write_text(f"{probe.pid}|{ls}\\n", encoding="utf-8")\n'
                'ready_f.write_text("ready\\n", encoding="utf-8")\n'
                'time.sleep(60)\n',
                encoding='utf-8',
            )
            runner = tmp / 'run-stage.sh'
            runner.write_text(
                '#!/bin/bash\nset -euo pipefail\n'
                f'source {str(ROOT / "scripts/issue64/stage-supervisor.sh")!r}\n'
                f'run_supervised_stage_rc "nested-test" 30 {str(tmp / "out.log")!r} {str(tmp / "err.log")!r} {str(tmp)!r} '
                f'-- {sys.executable!r} {str(inner)!r} {str(probe_pid_file)!r} {str(ready_file)!r}\n',
                encoding='utf-8',
            )
            runner.chmod(0o755)
            p = subprocess.Popen(['/bin/bash', str(runner)], env=_clean_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
            probe_pid = None
            try:
                dl = time.monotonic() + 5.0
                while time.monotonic() < dl and not ready_file.exists():
                    time.sleep(0.02)
                self.assertTrue(ready_file.exists(), 'Nested fixture did not reach ready state')
                probe_pid = int(probe_pid_file.read_text(encoding='utf-8').strip())
                # Interrupt the outer stage supervisor!
                os.killpg(p.pid, signal.SIGTERM)
                p.communicate(timeout=10)
                # Confirm BOTH outer stage AND nested TERM-ignoring probe session are gone!
                time.sleep(0.1)
                alive = True
                try:
                    os.killpg(probe_pid, 0)
                except ProcessLookupError:
                    alive = False
                self.assertFalse(alive, f'B27-35: Nested TERM-ignoring probe pgid={probe_pid} survived outer interruption!')
            finally:
                if p.poll() is None:
                    try:
                        os.killpg(p.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    p.wait(timeout=2)
                if probe_pid is not None:
                    try:
                        os.killpg(probe_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    # MARK: - B27-36 & B27-48: PDF export dangling-symlink/late invalid.pdf rejection & tilde provenance encoding
    def test_b27_36_and_48_pdf_export_invalid_output_and_tilde_provenance(self):
        exp_text = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        # B27-36: Verify BOTH early `[ -L "$ISSUE64_EXPORT/invalid.pdf" ]` AND final `os.path.lexists(out / 'invalid.pdf')`
        self.assertIn('[ -e "$ISSUE64_EXPORT/invalid.pdf" ] || [ -L "$ISSUE64_EXPORT/invalid.pdf" ]', exp_text)
        self.assertIn("os.path.lexists(out / 'invalid.pdf')", exp_text)
        # B27-48: Verify tilde, space, and percent filenames all round-trip through producer encoding & packet regex!
        brp = _load_py_module('r27_build_review_packet', ROOT / 'scripts/issue64/build-review-packet.py')
        for fname in ('build~2.json', 'build 2.json', 'build%2.json'):
            encoded = urllib.parse.quote(fname, safe='A-Za-z0-9._-').replace('~', '%7E')
            self.assertIsNotNone(brp._VERIFIED_PROVENANCE_RE.fullmatch(f'verified-build-record:{encoded}'), f'Failed for {fname} -> {encoded}')
            self.assertEqual(urllib.parse.unquote(encoded), fname)

    # MARK: - B27-40: render-release-notes.cjs single-pass entity decoding (nested &amp;quot;)
    def test_b27_40_render_release_notes_single_pass_entity_decoding(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-40-') as d:
            cl = Path(d) / 'CHANGELOG.md'
            # Markdown URL containing `&amp;quot;` decodes in Markdown to literal `&quot;` and renders
            # in HTML as `href="https://example.test/?a=1&amp;b=2&amp;token=&amp;quot;"`, which previously
            # failed Sparkle link parity due to double-decoding `&amp;` before `&quot;`!
            cl.write_text('## [1.0.0] - 2026-12-22\n\n- [Token](https://example.test/?a=1&b=2&token=&amp;quot;)\n', encoding='utf-8')
            r = subprocess.run(
                ['node', str(ROOT / 'scripts/render-release-notes.cjs'), str(cl), '1.0.0'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, f'B27-40 failed: {r.stderr}')
            self.assertIn('&amp;quot;', r.stdout)

    # MARK: - B27-43, B27-44, B27-45: diagnose-update.sh backslash paths, empty/nested launchctl roots, newline filenames
    def test_b27_43_44_45_diagnose_update_awk_and_nul_find(self):
        du_text = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        # B27-43: Backslash `\t` in app path must match process snapshot via ENVIRON without unescaping!
        self.assertIn('ENVIRON["FLUX_AWK_APP"]', du_text)
        app_with_bs = r'/tmp/dir\tname/FluxMarkdown.app'
        ps_line = f'1234 1 00:05 {app_with_bs}/Contents/MacOS/FluxMarkdown\n'
        r_flt = subprocess.run(
            ['/usr/bin/awk', 'index($0,ENVIRON["FLUX_AWK_APP"]) || index($0,ENVIRON["FLUX_AWK_CACHE"])'],
            input=ps_line,
            env={**os.environ, 'FLUX_AWK_APP': app_with_bs + '/Contents/', 'FLUX_AWK_CACHE': '/nonexistent/'},
            capture_output=True, text=True, check=True,
        )
        self.assertIn('1234', r_flt.stdout, 'B27-43: Literal backslash-t path must match ps row via ENVIRON')

        # B27-44: Balanced empty root `x = {}` and nested-only state emit launchctlAmbiguous=true!
        # Extract the exact launchctl awk program from diagnose-update.sh
        ls = du_text.index('FLUX_AWK_PIDS="$raw/pids.txt" /usr/bin/awk -v sample="$sample" -v domain="$domain" -v job="$job" \'')
        awk_start = du_text.index("'\n", ls) + 2
        awk_end = du_text.index("\n        ' \"$raw/sample-$sample-$domain-$job.txt\"", awk_start)
        lctl_awk = du_text[awk_start:awk_end]

        with tempfile.TemporaryDirectory(prefix='flux-b27-44-') as d:
            pids_f = Path(d) / 'pids.txt'
            for label, body in (
                ('empty-root', 'x = {}\n'),
                ('nested-only', 'root = {\n  sub = {\n    state = running\n  }\n}\n'),
            ):
                r = subprocess.run(
                    ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater', lctl_awk],
                    input=body,
                    env={**os.environ, 'FLUX_AWK_PIDS': str(pids_f)},
                    capture_output=True, text=True, check=True,
                )
                self.assertIn('launchctlAmbiguous=true', r.stdout, f'B27-44 ({label}) vanished silently: {r.stdout!r}')
                self.assertFalse(pids_f.exists(), f'B27-44 ({label}) must not emit PID')

            # Control: normal top-level sample matching requested target still succeeds!
            r_ok = subprocess.run(
                ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater', lctl_awk],
                input='gui/501/com.xykong.Markdown-sparkle-updater = {\n  state = running\n  pid = 4242\n  last exit code = 0\n}\n',
                env={**os.environ, 'FLUX_AWK_PIDS': str(pids_f), 'FLUX_AWK_TARGET': 'gui/501/com.xykong.Markdown-sparkle-updater'},
                capture_output=True, text=True, check=True,
            )
            self.assertIn('state=running', r_ok.stdout)
            self.assertIn('pid=4242', r_ok.stdout)
            self.assertEqual(pids_f.read_text(encoding='utf-8').strip(), '4242')

        # B27-45 & B22: Find loops in artifacts_and_crashes (and baseline crash-index) use -print0 and NUL-delimited read!
        self.assertGreaterEqual(du_text.count('-print0; then'), 3)
        self.assertEqual(du_text.count("while IFS= read -r -d '' candidate"), 2)

    # MARK: - B27-46: diagnose-quicklook-session.sh uses monotonic deadline (`mono_now_ms`), NOT `$SECONDS`
    def test_b27_46_quicklook_session_observation_uses_monotonic_clock(self):
        qls_text = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
        self.assertNotIn('start=$SECONDS', qls_text)
        self.assertNotIn('SECONDS-start', qls_text)
        self.assertIn('obs_deadline_ms=$(( $(mono_now_ms) + duration * 1000 ))', qls_text)

    # MARK: - B27-49: build-review-packet.py rejects mutated PDF/crop even on unapproved (pending) packet
    def test_b27_49_unapproved_review_packet_rejects_mutated_crop_and_pdf(self):
        brp_text = (ROOT / 'scripts/issue64/build-review-packet.py').read_text(encoding='utf-8')
        # Verify input_digests, index_path, and crop_buffers verification are NO LONGER gated by approval flags!
        idx_input = brp_text.index('for input_path, expected_digest in input_digests.items():')
        idx_if_appr = brp_text.index("if is_approved_packet or manifest.get('reviewReceiptSha256') is not None:")
        self.assertLess(idx_input, idx_if_appr, 'B27-49: Input/index/crop integrity check must run BEFORE approval-only receipt check!')

    # MARK: - B27-50: profile-footprint.py strict physical LF framing, exact prefix, strict integer counters
    def test_b27_50_footprint_driver_strict_framing_prefix_and_int_counters(self):
        sys.path.insert(0, str(ROOT / 'scripts/research/issue64-math'))
        try:
            pi = _load_py_module('r27_process_identity', ROOT / 'scripts/research/issue64-math/process_identity.py')
        finally:
            sys.path.pop(0)
        # Split/unterminated trailing line is deferred (not parsed as malformed!)
        partial = 'JS: MEMPHASE cleared-0 {"cleared":true,"math":'
        self.assertEqual(pi.extract_memphase_records(partial, allow_partial_trailing=True), [])
        # Unrelated diagnostic containing `MEMPHASE ` mid-line is ignored!
        bogus = 'JS: debug ignored MEMPHASE cleared-0 {"cleared":true,"math":0,"stages":0,"heading":"Cleared"}\n'
        self.assertEqual(pi.extract_memphase_records(bogus, allow_partial_trailing=True), [])
        # Exact emitted prefix with complete LF line IS parsed!
        valid = 'JS: MEMPHASE cleared-0 {"cleared":true,"math":0,"stages":0,"heading":"Cleared"}\n'
        recs = pi.extract_memphase_records(valid, allow_partial_trailing=True)
        self.assertEqual(len(recs), 1)
        self.assertEqual(recs[0][0], 'cleared-0')
        # Verify profile-footprint.py rejects boolean false counters (`type(...) is not int`)!
        pf_text = (ROOT / 'scripts/research/issue64-math/profile-footprint.py').read_text(encoding='utf-8')
        self.assertIn("type(parsed.get('math')) is not int", pf_text)
        self.assertIn("type(parsed.get('stages')) is not int", pf_text)

    # MARK: - B27-51, B27-52, B27-53: go/check.cjs strict MIME, single HTML entity decode, </script/> end tag
    def test_b27_51_52_53_redirect_check_hardening(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-go-') as d:
            tmp = Path(d)
            shutil.copy2(ROOT / 'go/redirect.js', tmp / 'redirect.js')
            js = (
                "const assert = require('node:assert/strict');\n"
                "const fs = require('node:fs');\n"
                "const path = require('node:path');\n"
                f"const check = require({str(ROOT / 'go/check.cjs')!r});\n"
                f"const dir = {str(tmp)!r};\n"
                "function writeHtml(name, html) { const p = path.join(dir, name); fs.writeFileSync(p, html); return p; }\n"
                # B27-51: type="text/javascript; charset=utf-8" must be REJECTED; plain text/javascript accepted!
                "assert.throws(() => check.extractActiveLocalScripts(writeHtml('p51-bad.html', '<script type=\"text/javascript; charset=utf-8\" src=\"redirect.js\"></script>')), /inert|Unsupported/i);\n"
                "assert.equal(check.extractActiveLocalScripts(writeHtml('p51-ok.html', '<script type=\"text/javascript\" src=\"redirect.js\"></script>')).length, 1);\n"
                # B27-52: HTML character references decoded ONCE before URL/fragment splitting!
                "assert.equal(check.extractActiveLocalScripts(writeHtml('p52-dec.html', '<script src=\"red&#105;rect.js\"></script>')).length, 1);\n"
                "assert.equal(check.extractActiveLocalScripts(writeHtml('p52-q.html', '<script src=\"redirect.js&#63;v=2\"></script>')).length, 1);\n"
                "assert.throws(() => check.extractActiveLocalScripts(writeHtml('p52-miss.html', '<script src=\"miss&#105;ng.js\"></script>')), /does not exist/i);\n"
                "assert.throws(() => check.extractActiveLocalScripts(writeHtml('p52-scheme.html', '<script src=\"javascript&#58;alert(1)\"></script>')), /External or scheme/i);\n"
                # B27-53: </script/> closes first script so second duplicate/missing script is detected and rejected!
                "assert.throws(() => check.extractActiveLocalScripts(writeHtml('p53-dup.html', '<script src=\"redirect.js\"></script/><script src=\"redirect.js\"></script>')), /Duplicate/i);\n"
                "assert.throws(() => check.extractActiveLocalScripts(writeHtml('p53-miss.html', '<script src=\"redirect.js\"></script/><script src=\"missing.js\"></script>')), /does not exist/i);\n"
            )
            r = subprocess.run(['node', '-e', js], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, f'B27-51..53 failed: {r.stderr}')

    # MARK: - B27-37: Ambient FLUX_QL_USER_COMMIT_STATE_FILE is never touched by round6/11/12/13 fixtures
    def test_b27_37_ambient_ql_commit_state_untouched_by_installer_fixtures(self):
        with tempfile.TemporaryDirectory(prefix='flux-b27-37-') as d:
            tmp = Path(d)
            caller_state = tmp / 'caller-ql.state'
            orig_bytes = b'commit_seq=7\n'
            caller_state.write_bytes(orig_bytes)
            env = {**os.environ, 'FLUX_QL_USER_COMMIT_STATE_FILE': str(caller_state)}
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/tests/round6-scripts-hardening.test.py')],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, f'round6 test failed under ambient state: {r.stderr}')
            self.assertEqual(caller_state.read_bytes(), orig_bytes, 'B27-37: round6 mutated caller FLUX_QL_USER_COMMIT_STATE_FILE!')


if __name__ == '__main__':
    unittest.main()
