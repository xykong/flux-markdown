#!/usr/bin/env python3
"""Round 18 regression tests covering B18-01..B18-25 across installers, release, Issue 64, and diagnostic scripts."""
from __future__ import annotations

import atexit
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r18-qllock-')
atexit.register(shutil.rmtree, _ISO_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R18 = create_suite_ql_isolation_dir('flux-r18-ql-')
def clean_git_env(base=None, **overrides) -> dict[str, str]:
    src = os.environ if base is None else base
    env = {
        k: v for k, v in src.items()
        if not k.startswith(('GIT_', 'APPCAST_', 'FLUX_QL_'))
    }
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user.flock')
    # B25-49 & B-09: Isolate ALL four Quick Look lock/ledger paths so ambient FLUX_QL_NATIVE_*
    # or FLUX_QL_USER_* overrides are never read or unlinked by Round 18 installer fixtures!
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_NATIVE_REPAIR_LOCK_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-native-repair.lock')
    env['FLUX_QL_NATIVE_GUI_LEDGER_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-native-gui-ledger.json')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R18)
    env.update(overrides)
    return env


def git_run(cwd: Path, *args: str) -> str:
    return subprocess.check_output(['git', *args], cwd=cwd, env=clean_git_env(), text=True).strip()


def dev_ino(path: Path) -> str:
    st = os.lstat(path)
    return f'{st.st_dev}:{st.st_ino}'


def make_disposable_app(
    app_path: Path,
    *,
    version: str = '1.2.3',
    build: str = '3',
    marker: str = 'app',
    with_nested: bool = True,
    exe_body: str | None = None,
) -> Path:
    macos = app_path / 'Contents/MacOS'
    res = app_path / 'Contents/Resources'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    source_info = plistlib.loads((ROOT / 'Sources/Markdown/Info.plist').read_bytes())
    (app_path / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleName': 'FluxMarkdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
        'LSMinimumSystemVersion': '11.0',
        'SUFeedURL': source_info.get('SUFeedURL', 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml'),
        'SUPublicEDKey': source_info.get('SUPublicEDKey', 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='),
    }))
    exe = macos / 'FluxMarkdown'
    exe.write_text(
        exe_body if exe_body is not None else (
            '#!/bin/bash\n'
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "$1" = "--repair-quicklook" ]; then echo "editor_verification=preserved"; exit 0; fi\n'
            'if [ "$1" = "--register-only" ]; then echo "flux_register_only_ack=${FLUX_REGISTER_ONLY_ACK_TOKEN:-}"; exit 0; fi\n'
            'exit 0\n'
        ),
        encoding='utf-8',
    )
    exe.chmod(0o755)
    (res / 'marker').write_text(marker, encoding='utf-8')
    if with_nested:
        appex = app_path / 'Contents/PlugIns/MarkdownPreview.appex'
        (appex / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (appex / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
            'CFBundleExecutable': 'MarkdownPreview',
            'CFBundleShortVersionString': version,
            'CFBundleVersion': build,
            'LSMinimumSystemVersion': '11.0',
        }))
        (appex / 'Contents/MacOS/MarkdownPreview').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (appex / 'Contents/MacOS/MarkdownPreview').chmod(0o755)
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        (xpc / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (xpc / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
            'CFBundleExecutable': 'FluxMarkdownSearchLauncher',
            'CFBundleShortVersionString': version,
            'CFBundleVersion': build,
            'LSMinimumSystemVersion': '11.0',
        }))
        (xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher').chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_installer_shims(shim_dir: Path) -> dict[str, str]:
    shim_dir.mkdir(parents=True, exist_ok=True)
    plist_file = shim_dir / 'ql-prefs.plist'
    plist_file.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': True}))

    defaults = shim_dir / 'defaults'
    defaults.write_text(
        '#!/bin/bash\n'
        'set -euo pipefail\n'
        f'PLIST="{plist_file}"\n'
        'python3 - "$PLIST" "$@" <<\'PY\'\n'
        'import plistlib, sys\n'
        'from pathlib import Path\n'
        'p = Path(sys.argv[1]); args = sys.argv[2:]; cmd = args[0] if args else ""\n'
        'if cmd == "domains":\n'
        '    print("com.apple.preferences.extensions.QuickLook" if p.is_file() else "")\n'
        '    raise SystemExit(0)\n'
        'if cmd == "export":\n'
        '    if not p.is_file(): raise SystemExit(1)\n'
        '    raw = p.read_bytes()\n'
        '    if args[2] == "-": sys.stdout.buffer.write(raw)\n'
        '    else: Path(args[2]).write_bytes(raw)\n'
        '    raise SystemExit(0)\n'
        'data = plistlib.loads(p.read_bytes()) if p.is_file() else {}\n'
        'if cmd == "write":\n'
        '    key = args[2]\n'
        '    if args[3] == "-array": data[key] = args[4:]\n'
        '    elif args[3] == "-bool": data[key] = args[4].lower() in ("true", "1", "yes")\n'
        '    p.write_bytes(plistlib.dumps(data))\n'
        'elif cmd == "delete":\n'
        '    data.pop(args[2], None)\n'
        '    p.write_bytes(plistlib.dumps(data))\n'
        'PY\n',
        encoding='utf-8',
    )
    defaults.chmod(0o755)

    pluginkit = shim_dir / 'pluginkit'
    pluginkit.write_text(
        '#!/bin/bash\n'
        'if [ "$1" = "-m" ]; then\n'
        '  if [ -n "${FLUX_INSTALL_APPDIR:-}" ]; then\n'
        '    printf "+    com.xykong.Markdown.QuickLook(1.0) Path = %s/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\\n" "$FLUX_INSTALL_APPDIR"\n'
        '  else\n'
        '    echo "+    com.xykong.Markdown.QuickLook(1.0)"\n'
        '  fi\n'
        'fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    pluginkit.chmod(0o755)

    lsregister = shim_dir / 'lsregister'
    lsregister.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    lsregister.chmod(0o755)

    qlmanage = shim_dir / 'qlmanage'
    qlmanage.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    qlmanage.chmod(0o755)

    open_shim = shim_dir / 'open'
    open_shim.write_text(
        '#!/bin/bash\n'
        'ack_file=""\n'
        'ack_tok=""\n'
        'while [ $# -gt 0 ]; do\n'
        '  case "$1" in\n'
        '    -o) ack_file="$2"; shift 2 ;;\n'
        '    --env) ack_tok="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}"; shift 2 ;;\n'
        '    *) shift ;;\n'
        '  esac\n'
        'done\n'
        'if [ -n "$ack_file" ]; then printf "flux_register_only_ack=%s\\n" "$ack_tok" > "$ack_file"; fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    open_shim.chmod(0o755)

    duti = shim_dir / 'duti'
    duti.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    duti.chmod(0o755)

    return {
        'FLUX_DEFAULTS_BIN': str(defaults),
        'FLUX_PLUGINKIT_BIN': str(pluginkit),
        'FLUX_LSREGISTER_BIN': str(lsregister),
        'FLUX_QLMANAGE_BIN': str(qlmanage),
        'PATH': f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}',
    }


def wait_for_file(path: Path, timeout: float = 8.0) -> bool:
    dl = time.monotonic() + timeout
    while time.monotonic() < dl:
        if path.exists():
            return True
        time.sleep(0.02)
    return False


class Round18ScriptsHardeningTests(unittest.TestCase):
    def test_b18_01_interrupted_upgrade_never_deletes_third_party_bundle(self):
        for installer in ('dev', 'vendor'):
            for disable_swap in ('0', '1'):
                with self.subTest(installer=installer, disable_swap=disable_swap):
                    with tempfile.TemporaryDirectory(prefix='flux-b18-01-') as td:
                        tmp = Path(td)
                        app_dir = tmp / 'Apps'
                        app_dir.mkdir()
                        shims = make_installer_shims(tmp / 'shims')
                        src_new = make_disposable_app(tmp / 'src-new/FluxMarkdown.app', version='2.0.0', build='20', marker='NEW')
                        old_stage_prefix = '.flux-dev-install.old' if installer == 'dev' else '.flux-install.old'
                        old_stage = app_dir / old_stage_prefix
                        old_stage.mkdir()
                        bak_b = make_disposable_app(old_stage / 'previous.app', version='1.0.0', build='10', marker='BACKUP_B')
                        staged_s = make_disposable_app(app_dir / 'FluxMarkdown.app', version='1.5.0', build='15', marker='STAGED_S')
                        third_c = make_disposable_app(tmp / 'third-party/FluxMarkdown.app', version='9.9.9', build='99', marker='THIRD_PARTY_C_UNIQUE')

                        bak_id = dev_ino(bak_b)
                        staged_id = dev_ino(staged_s)
                        third_id = dev_ino(third_c)
                        self.assertEqual(len({bak_id, staged_id, third_id}), 3)

                        txn_file = app_dir / '.flux-install.txn.json'
                        if installer == 'dev':
                            txn_payload = {
                                'schema_version': 2,
                                'writer': 'dev',
                                'phase': 'install',
                                'initial_target_state': 'present',
                                'target': str(app_dir / 'FluxMarkdown.app'),
                                'backup': str(bak_b),
                                'backup_id': bak_id,
                                'staged': str(old_stage / 'FluxMarkdown.app'),
                                'staged_id': staged_id,
                                'stage_dir': str(old_stage),
                                'stage_dir_id': dev_ino(old_stage),
                                'ql_prefs_snapshot': '',
                                'ql_prefs_write_marker': '',
                                'ql_election_write_marker': '',
                                'user_uid': str(os.getuid()),
                            }
                            cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_new)]
                        else:
                            txn_payload = {
                                'schema_version': 2,
                                'writer': 'vendor',
                                'phase': 'install',
                                'initial_target_state': 'present',
                                'target': str(app_dir / 'FluxMarkdown.app'),
                                'backup': str(bak_b),
                                'backup_id': bak_id,
                                'staged': str(old_stage / 'FluxMarkdown.app'),
                                'staged_id': staged_id,
                                'stage_dir': str(old_stage),
                                'stage_dir_id': dev_ino(old_stage),
                                'ql_work_dir': str(old_stage),
                                'ql_change_ledger': str(old_stage / 'ql-changes.json'),
                                'user_uid': str(os.getuid()),
                            }
                            cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_new), '--appdir', str(app_dir)]
                        txn_file.write_text(json.dumps(txn_payload) + '\n', encoding='utf-8')

                        ready_f = tmp / 'recovery.ready'
                        release_f = tmp / 'recovery.release'
                        env = clean_git_env(
                            **shims,
                            FLUX_INSTALL_APPDIR=str(app_dir),
                            FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap,
                            FLUX_TEST_RECOVERY_READY_FILE=str(ready_f),
                            FLUX_TEST_RECOVERY_RELEASE_FILE=str(release_f),
                        )
                        proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                        try:
                            self.assertTrue(wait_for_file(ready_f), f'recovery did not reach barrier for {installer}/{disable_swap}')
                            # Simulate another installer outside the lock replacing S at target with C!
                            shutil.move(str(staged_s), str(tmp / 'displaced-s.app'))
                            shutil.move(str(third_c), str(app_dir / 'FluxMarkdown.app'))
                            release_f.write_text('go\n', encoding='utf-8')
                            out, err = proc.communicate(timeout=20)
                        finally:
                            if proc.poll() is None:
                                proc.kill()
                                proc.wait(timeout=5)

                        self.assertNotEqual(proc.returncode, 0, f'{installer}/{disable_swap} must fail when third-party C replaces S:\n{out}\n{err}')
                        self.assertTrue(txn_file.is_file(), f'Journal must be retained on identity mismatch ({installer}/{disable_swap})')
                        # CRITICAL P0 INVARIANT: Third-party bundle C and its unique marker MUST survive intact!
                        found_c = [
                            p for p in app_dir.rglob('marker')
                            if p.is_file() and p.read_text(encoding='utf-8') == 'THIRD_PARTY_C_UNIQUE'
                        ]
                        self.assertEqual(len(found_c), 1, f'Third-party bundle C was deleted or lost! ({installer}/{disable_swap})\nstderr={err}')
                        found_b = [
                            p for p in app_dir.rglob('marker')
                            if p.is_file() and p.read_text(encoding='utf-8') == 'BACKUP_B'
                        ]
                        self.assertEqual(len(found_b), 1, f'Backup bundle B was lost! ({installer}/{disable_swap})')

    def test_b18_02_committed_journal_survives_unlink_failure_and_failed_commit_retains_materials(self):
        for installer in ('dev', 'vendor'):
            with self.subTest(installer=installer):
                with tempfile.TemporaryDirectory(prefix='flux-b18-02-') as td:
                    tmp = Path(td)
                    app_dir = tmp / 'Apps'
                    app_dir.mkdir()
                    shims = make_installer_shims(tmp / 'shims')
                    src_app = make_disposable_app(tmp / 'src/FluxMarkdown.app', version='2.1.0', build='21', marker='COMMITTED_V2')

                    if installer == 'dev':
                        base_cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_app)]
                    else:
                        base_cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(app_dir)]

                    # 1. Inject journal unlink failure AFTER successful registration on a fresh install.
                    r1 = subprocess.run(
                        base_cmd,
                        env=clean_git_env(**shims, FLUX_INSTALL_APPDIR=str(app_dir), FLUX_TEST_FAIL_TXN_UNLINK='1'),
                        capture_output=True, text=True, timeout=30,
                    )
                    self.assertEqual(r1.returncode, 0, f'{installer} commit should succeed despite unlink failure:\n{r1.stdout}\n{r1.stderr}')
                    txn_file = app_dir / '.flux-install.txn.json'
                    self.assertTrue(txn_file.is_file(), 'Injected failed unlink should leave committed journal on disk')
                    txn_data = json.loads(txn_file.read_text(encoding='utf-8'))
                    self.assertEqual(txn_data.get('phase'), 'committed')
                    self.assertEqual((app_dir / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'COMMITTED_V2')

                    # 2. Next run fails during staging AFTER reconcile_interrupted_install_txn runs (e.g.
                    # snapshot_ql_keys fails via failing defaults shim): reconciliation MUST retire the
                    # committed journal cleanly and the committed app MUST survive intact!
                    fail_defaults = tmp / 'fail-defaults'
                    fail_defaults.write_text('#!/bin/bash\nexit 1\n', encoding='utf-8')
                    fail_defaults.chmod(0o755)
                    r2 = subprocess.run(
                        base_cmd,
                        env=clean_git_env(**{**shims, 'FLUX_DEFAULTS_BIN': str(fail_defaults)}, FLUX_INSTALL_APPDIR=str(app_dir)),
                        capture_output=True, text=True, timeout=30,
                    )
                    self.assertNotEqual(r2.returncode, 0, 'Failing defaults snapshot must abort during staging')
                    self.assertFalse(txn_file.exists(), 'Reconciling phase=committed must retire stale journal')
                    self.assertTrue((app_dir / 'FluxMarkdown.app').is_dir(), f'{installer} MUST NOT remove committed app on failed next run!')
                    self.assertEqual((app_dir / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'COMMITTED_V2')

                    # 3. Inject failure persisting phase=committed on an upgrade: recovery materials MUST be retained!
                    src_v3 = make_disposable_app(tmp / 'src3/FluxMarkdown.app', version='3.0.0', build='30', marker='UPGRADE_V3')
                    if installer == 'dev':
                        up_cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_v3)]
                    else:
                        up_cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_v3), '--appdir', str(app_dir)]
                    r3 = subprocess.run(
                        up_cmd,
                        env=clean_git_env(**shims, FLUX_INSTALL_APPDIR=str(app_dir), FLUX_TEST_FAIL_COMMIT_TXN='1'),
                        capture_output=True, text=True, timeout=30,
                    )
                    self.assertNotEqual(r3.returncode, 0, 'Failed commit persistence must fail non-zero')
                    self.assertTrue(txn_file.is_file(), 'Journal must be retained when commit persistence fails')
                    leftover_backups = list(app_dir.glob('.flux-*install.*/previous.app'))
                    self.assertEqual(len(leftover_backups), 1, 'Previous backup must be retained when commit persistence fails')

    def test_b18_04_issue64_layout_matrix_redirect_directory_and_report_assembly(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-04-') as td:
            run_dir = Path(td)
            cases_dir = run_dir / 'layout-cases'
            cases_dir.mkdir()
            case_files: list[str] = []
            for w in (320, 600, 960):
                for z in (1, 2):
                    for t in ('light', 'dark'):
                        rows = []
                        for c in ('app', 'quicklook', 'finder'):
                            for l in ('en', 'ar'):
                                rows.append({
                                    'context': c, 'uiLanguage': l, 'theme': t,
                                    'requestedWidth': w, 'effectiveWidth': w,
                                    'requestedZoom': z, 'effectiveZoom': z,
                                    'requestedTheme': t, 'effectiveAppearance': t,
                                    'prefersDarkMedia': (t == 'dark'),
                                    'documentDirection': ('rtl' if l == 'ar' else 'ltr'),
                                    'computedDirection': ('rtl' if l == 'ar' else 'ltr'),
                                    'viewportPoints': w, 'width': w / z, 'zoom': z,
                                    'formulas': 13, 'firstFormulaWidth': 48.0,
                                    'copyControls': (0 if c == 'finder' else 13),
                                    'localScroll': True, 'referenceValid': True,
                                })
                        payload = json.dumps({'cases': rows}) + '\n'
                        fp = cases_dir / f'layout-{w}-{z}-{t}.json'
                        fp.write_text(payload, encoding='utf-8')
                        case_files.append(str(fp))
                        # Also place flat copies to verify flat directory mode with empty redirected summary!
                        (run_dir / fp.name).write_text(payload, encoding='utf-8')

            # 1. Simulate shell redirect `> layout-matrix-verification.json` creating a 0-byte file in flat dir!
            summary_path = run_dir / 'layout-matrix-verification.json'
            summary_path.write_text('', encoding='utf-8')
            r_flat = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/issue64/verify-math-layout-matrix.py'), str(run_dir)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_flat.returncode, 0, f'Flat dir with empty summary failed:\n{r_flat.stderr}')
            self.assertEqual(json.loads(r_flat.stdout)['totalCases'], 72)

            # 2. Explicit 12-file invocation with `--output` + rerun with stale summary present!
            summary_path.write_text('{"stale": true}\n', encoding='utf-8')
            r_out = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/issue64/verify-math-layout-matrix.py'), '--output', str(summary_path), *case_files],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_out.returncode, 0, f'--output failed:\n{r_out.stderr}')
            summary_obj = json.loads(summary_path.read_text(encoding='utf-8'))
            self.assertTrue(summary_obj['verified'])
            self.assertEqual(summary_obj['totalCases'], 72)

            # 3. Verify report assembly ignores layout-matrix-verification.json and loads all 72 cases.
            expected_paths = [
                cases_dir / f'layout-{w}-{z}-{t}.json'
                for w in (320, 600, 960) for z in (1, 2) for t in ('light', 'dark')
            ]
            assembled = [case for p in expected_paths for case in json.loads(p.read_text())['cases']]
            self.assertEqual(len(assembled), 72)

    def test_b18_05_pdf_inspector_rejects_m08_destination_and_accepts_m09(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-05-') as td:
            tmp = Path(td)
            inspector = tmp / 'inspect-product-pdf'
            subprocess.run(['swiftc', str(ROOT / 'scripts/issue64/inspect-product-pdf.swift'), '-o', str(inspector)], check=True, capture_output=True)
            maker = tmp / 'make-pdf.swift'
            maker.write_text(
                'import AppKit\nimport Foundation\nimport PDFKit\n'
                'let out = URL(fileURLWithPath: CommandLine.arguments[1])\n'
                'let x0 = Double(CommandLine.arguments[2])!\n'
                'let y0Top = Double(CommandLine.arguments[3])!\n'
                'let x1 = Double(CommandLine.arguments[4])!\n'
                'let y1Top = Double(CommandLine.arguments[5])!\n'
                'let destX = Double(CommandLine.arguments[6])!\n'
                'let destYTop = Double(CommandLine.arguments[7])!\n'
                'let h: Double = 792\n'
                'let rect = CGRect(x: 0, y: 0, width: 612, height: h)\n'
                'let data = NSMutableData()\n'
                'var media = rect\n'
                'let consumer = CGDataConsumer(data: data as CFMutableData)!\n'
                'let ctx = CGContext(consumer: consumer, mediaBox: &media, nil)!\n'
                'ctx.beginPDFPage(nil); ctx.endPDFPage()\n'
                'ctx.beginPDFPage(nil)\n'
                'ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)\n'
                'for dx in stride(from: 260.0, through: 440.0, by: 16.0) { ctx.fill(CGRect(x: dx, y: h - 460, width: 4, height: 18)) }\n'
                'for dx in [173.0, 179.0, 185.0] { ctx.fill(CGRect(x: dx, y: h - 498, width: 2, height: 14)) }\n'
                'let annRect = CGRect(x: x0, y: h - y1Top, width: x1 - x0, height: y1Top - y0Top)\n'
                'ctx.addDestination("eq-target" as CFString, at: CGPoint(x: destX, y: h - destYTop))\n'
                'ctx.setDestination("eq-target" as CFString, for: annRect)\n'
                'ctx.endPDFPage()\n'
                'ctx.closePDF()\n'
                'try! (data as Data).write(to: out)\n',
                encoding='utf-8',
            )
            maker_bin = tmp / 'make-pdf'
            subprocess.run(['swiftc', str(maker), '-o', str(maker_bin)], check=True, capture_output=True)

            # Counterexample from B18-05: valid M10 annotation pointing to M08 top-down (340, 365) (PDFKit y=427) MUST FAIL!
            m08_pdf = tmp / 'm10-to-m08.pdf'
            subprocess.run([str(maker_bin), str(m08_pdf), '172', '478', '191', '501', '340', '365'], check=True)
            r_m08 = subprocess.run([str(inspector), str(m08_pdf)], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_m08.returncode, 0, f'B18-05: M10->M08 (340, 365) MUST be rejected:\n{r_m08.stdout}')

            # Positive control: valid M10 annotation pointing to M09 top-down (340, 445) MUST PASS!
            m09_pdf = tmp / 'm10-to-m09.pdf'
            subprocess.run([str(maker_bin), str(m09_pdf), '172', '478', '191', '501', '340', '445'], check=True)
            r_m09 = subprocess.run([str(inspector), str(m09_pdf)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_m09.returncode, 0, f'B18-05: Valid M10->M09 must pass:\n{r_m09.stderr}')
            self.assertTrue(json.loads(r_m09.stdout)['internalLinks'][0]['destinationVerified'])

    def _setup_publish_repo(self, tmp: Path, *, extra_portfile_commit: bool = False, feed_only_canceling: bool = False):
        origin = tmp / 'origin.git'
        repo = tmp / 'repo'
        git_run(tmp, 'init', '--bare', str(origin))
        git_run(tmp, 'init', str(repo))
        git_run(repo, 'checkout', '-B', 'master')
        git_run(repo, 'config', 'user.email', 'test@example.com')
        git_run(repo, 'config', 'user.name', 'Test')
        git_run(repo, 'remote', 'add', 'origin', str(origin))

        # Copy required scripts and minimal fixtures.
        (repo / 'scripts').mkdir()
        for name in ('publish-release.sh', 'release-manifest.py', 'release-repo-guard.sh', 'write-appcast-item.py', 'generate-appcast.sh', 'verify-release-entitlements.sh'):
            shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
        (repo / 'macports').mkdir()
        version = '1.2.3'
        (repo / '.version').write_text(f'{version}\n', encoding='utf-8')
        (repo / 'CHANGELOG.md').write_text(f'# Changelog\n\n## [v{version}] - 2026-12-23\n\n- Test fix\n', encoding='utf-8')
        (repo / 'appcast.xml').write_text(
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '<channel><title>FluxMarkdown</title></channel></rss>\n',
            encoding='utf-8',
        )
        base_pf = (
            'PortSystem 1.0\n'
            'github.setup xykong flux-markdown 1.2.2 v\n'
            'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
            '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
            '          size 1\n'
        )
        (repo / 'macports/Portfile').write_text(base_pf, encoding='utf-8')
        git_run(repo, 'add', '.')
        git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
        tag_commit = git_run(repo, 'rev-parse', 'HEAD')
        git_run(repo, 'tag', '-a', f'v{version}', '-m', f'v{version}')

        art_dir = repo / 'build/artifacts' / f'v{version}'
        art_dir.mkdir(parents=True)
        dmg_p = art_dir / 'FluxMarkdown.dmg'
        dmg_p.write_bytes(b'DMG-BYTES-V123')
        tar_p = repo / f'build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz'
        tar_bytes = b'TARBALL-BYTES-V123'
        tar_p.write_bytes(tar_bytes)
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()
        tar_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode().strip().split()[-1]
        tar_size = len(tar_bytes)
        notes_p = repo / 'release_notes_tmp.md'
        notes_p.write_text('Release notes for v1.2.3\n', encoding='utf-8')

        prep_p = repo / f'build/artifacts/prep-v{version}.json'
        prep_p.write_text(json.dumps({
            'version': version,
            'tag': f'v{version}',
            'tag_oid': git_run(repo, 'rev-parse', f'refs/tags/v{version}'),
            'commit': tag_commit,
            'notes_sha256': hashlib.sha256(notes_p.read_bytes()).hexdigest(),
            'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
        }) + '\n', encoding='utf-8')

        # Update Portfile cleanly matching tag derivation.
        spec_rm = importlib.util.spec_from_file_location('rm_b18', repo / 'scripts/release-manifest.py')
        rm_mod = importlib.util.module_from_spec(spec_rm)
        spec_rm.loader.exec_module(rm_mod)
        old_cwd = os.getcwd()
        try:
            os.chdir(repo)
            derived = rm_mod.derive_expected_portfile_bytes(tag_commit, version, tar_rmd, tar_sha, tar_size)
        finally:
            os.chdir(old_cwd)
        (repo / 'macports/Portfile').write_bytes(derived)
        git_run(repo, 'add', 'macports/Portfile')
        git_run(repo, 'commit', '-m', f'chore(macports): update Portfile checksums for v{version}')
        pf_commit = git_run(repo, 'rev-parse', 'HEAD')

        subprocess.run(
            [sys.executable, 'scripts/release-manifest.py', 'write', '--target-commit', pf_commit],
            cwd=repo, env=clean_git_env(), check=True,
        )
        git_run(repo, 'push', 'origin', 'master', f'refs/tags/v{version}')

        if extra_portfile_commit:
            (repo / 'macports/Portfile').write_bytes(derived + b'\n# post-prep extra portfile edit\n')
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): extra post-prep edit')

        if feed_only_canceling:
            # Already-remote unrelated commit on origin/master (allowed baseline), then local add + revert!
            (repo / 'REMOTE_NOTE.txt').write_text('remote\n', encoding='utf-8')
            git_run(repo, 'add', 'REMOTE_NOTE.txt')
            git_run(repo, 'commit', '-m', 'docs: remote change after release')
            git_run(repo, 'push', 'origin', 'master')
            (repo / 'README_LOCAL.md').write_text('temp draft\n', encoding='utf-8')
            git_run(repo, 'add', 'README_LOCAL.md')
            git_run(repo, 'commit', '-m', 'docs: temp local draft')
            (repo / 'README_LOCAL.md').unlink()
            git_run(repo, 'add', '-A', 'README_LOCAL.md')
            git_run(repo, 'commit', '-m', 'revert: remove temp local draft')

        # Keep origin pointing directly at local bare repo while presenting the canonical GitHub
        # URL ONLY to `git remote get-url` inside release-repo-guard.sh!
        gh_log = tmp / 'gh.log'
        shim_dir = tmp / 'bin'
        shim_dir.mkdir()
        git_shim = shim_dir / 'git'
        git_shim.write_text(
            '#!/bin/bash\n'
            'if [ "${1:-}" = "remote" ] && [ "${2:-}" = "get-url" ]; then\n'
            '  echo "https://github.com/xykong/flux-markdown.git"\n'
            '  exit 0\n'
            'fi\n'
            'exec /usr/bin/git "$@"\n',
            encoding='utf-8',
        )
        git_shim.chmod(0o755)
        gh_shim = shim_dir / 'gh'
        gh_shim.write_text(
            '#!/bin/bash\n'
            f'printf "%s\\n" "$*" >> "{gh_log}"\n'
            'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
            'if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/releases* ]]; then echo "[]"; exit 0; fi\n'
            'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
            'echo "{}"\n'
            'exit 0\n',
            encoding='utf-8',
        )
        gh_shim.chmod(0o755)
        return repo, origin, gh_log, shim_dir

    def test_b18_06_normal_publication_rejects_post_prep_portfile_before_github_mutations(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-06-') as td:
            tmp = Path(td)
            repo, _, gh_log, shim_dir = self._setup_publish_repo(tmp, extra_portfile_commit=True)
            env = clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}')
            r = subprocess.run(['bash', 'scripts/publish-release.sh'], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r.returncode, 0, f'Post-prep Portfile edit MUST fail preflight:\n{r.stdout}\n{r.stderr}')
            logged = gh_log.read_text(encoding='utf-8') if gh_log.is_file() else ''
            self.assertNotIn('release create', logged, f'GitHub draft must NEVER be created:\n{logged}')
            self.assertNotIn('PATCH', logged, f'GitHub release must NEVER be promoted:\n{logged}')
            self.assertNotIn('uploads.github.com', logged, f'Assets must NEVER be uploaded:\n{logged}')

    def test_b18_07_feed_only_rejects_canceling_local_commits(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-07-') as td:
            tmp = Path(td)
            repo, origin, gh_log, shim_dir = self._setup_publish_repo(tmp, feed_only_canceling=True)
            remote_before = git_run(origin, 'rev-parse', 'refs/heads/master')
            env = clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}')
            r = subprocess.run(['bash', 'scripts/publish-release.sh', '--feed-only'], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r.returncode, 0, f'Canceling local commits MUST be rejected in --feed-only:\n{r.stdout}\n{r.stderr}')
            self.assertIn('README_LOCAL.md', r.stderr)
            remote_after = git_run(origin, 'rev-parse', 'refs/heads/master')
            self.assertEqual(remote_before, remote_after, 'origin/master must NOT be mutated')

    def test_b18_08_and_b18_17_remote_build_deadlines_and_dispatch_reconciliation(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-08-') as td:
            tmp = Path(td)
            repo = tmp / 'repo'
            git_run(tmp, 'init', str(repo))
            git_run(repo, 'checkout', '-B', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir()
            for name in ('build-release-remotely.sh', 'release-repo-guard.sh', 'verify-release-entitlements.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / '.version').write_text('1.9.9\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            head = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.9.9')

            shim_dir = tmp / 'bin'
            shim_dir.mkdir()
            stall_pid_file = tmp / 'stall.pid'

            # 1. B18-08a: Stalled `gh api repos/...` access preflight MUST time out (exit 124) and reap!
            gh = shim_dir / 'gh'
            gh.write_text(
                '#!/bin/bash\n'
                f'echo $$ > "{stall_pid_file}"\n'
                'sleep 30\n',
                encoding='utf-8',
            )
            gh.chmod(0o755)
            t0 = time.monotonic()
            r_pre = subprocess.run(
                ['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head],
                cwd=repo,
                env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='0.6'),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r_pre.returncode, 124, f'Stalled repo preflight must time out with 124:\n{r_pre.stderr}')
            self.assertLess(elapsed, 6.0)
            if stall_pid_file.is_file():
                pid = int(stall_pid_file.read_text().strip())
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)

            # 2. B18-17: Dispatch accepted by GitHub then local response times out -> resume reconciles token
            # and rejoins run 99001 WITHOUT dispatching a duplicate build!
            dispatch_count_f = tmp / 'dispatch-count.txt'
            token_seen_f = tmp / 'dispatch-token.txt'
            mode_f = tmp / 'gh-mode.txt'
            mode_f.write_text('timeout-dispatch', encoding='utf-8')

            # Prepare a valid downloadable zip artifact for run 99001.
            art_src = tmp / 'art-src'
            fake_app = make_disposable_app(art_src / 'FluxMarkdown.app', version='1.9.9', build='9')
            fake_zip = tmp / 'FluxMarkdown.app.zip'
            subprocess.run(['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(fake_app), str(fake_zip)], check=True)
            fake_zip_sha = hashlib.sha256(fake_zip.read_bytes()).hexdigest()

            gh.write_text(
                '#!/bin/bash\n'
                'set -euo pipefail\n'
                f'MODE=$(cat "{mode_f}")\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/releases* ]]; then echo "[]"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [[ "$*" == *"/artifacts"* ]]; then echo \'[{"total_count":1,"artifacts":[{"id":1001,"name":"release-app","expired":false}]}]\'; exit 0; fi\n'
                'if [ "$1" = "workflow" ] && [ "$2" = "run" ]; then\n'
                f'  c=$(cat "{dispatch_count_f}" 2>/dev/null || echo 0)\n'
                f'  echo $((c + 1)) > "{dispatch_count_f}"\n'
                '  for a in "$@"; do\n'
                f'    if [[ "$a" == dispatch_token=* ]]; then echo "${{a#dispatch_token=}}" > "{token_seen_f}"; fi\n'
                '  done\n'
                '  if [ "$MODE" = "timeout-dispatch" ]; then sleep 30; fi\n'
                '  echo "https://github.com/xykong/flux-markdown/actions/runs/99001"\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/actions/workflows/release-build.yml/runs* ]]; then\n'
                '  if [ "$MODE" = "pending-empty" ]; then echo \'{"workflow_runs":[]}\'; exit 0; fi\n'
                f'  tok=$(cat "{token_seen_f}")\n'
                f'  printf \'{{"workflow_runs":[{{"id":99001,"display_title":"Release build [%s]","head_sha":"%s","status":"completed","conclusion":"success","html_url":"https://github.com/xykong/flux-markdown/actions/runs/99001","created_at":"2026-12-23T00:00:00Z"}}]}}\\n\' "$tok" "{head}"\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "run" ] && [ "$2" = "list" ]; then\n'
                '  if [ "$MODE" = "pending-empty" ]; then echo "[]"; exit 0; fi\n'
                f'  tok=$(cat "{token_seen_f}")\n'
                f'  printf \'[{{"databaseId":99001,"displayTitle":"Release build [%s]","headSha":"%s","status":"completed","conclusion":"success","url":"https://github.com/xykong/flux-markdown/actions/runs/99001"}}]\\n\' "$tok" "{head}"\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "run" ] && [ "$2" = "view" ]; then\n'
                '  if [[ "$*" == *"--jq"* ]]; then\n'
                f'    echo "{head}"\n'
                '  else\n'
                f'    printf \'{{"databaseId":99001,"headSha":"%s","status":"completed","conclusion":"success","url":"https://github.com/xykong/flux-markdown/actions/runs/99001"}}\\n\' "{head}"\n'
                '  fi\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "run" ] && [ "$2" = "download" ]; then\n'
                '  dest=""\n'
                '  while [ $# -gt 0 ]; do if [ "$1" = "-D" ]; then dest="$2"; shift 2; else shift; fi; done\n'
                f'  cp "{fake_zip}" "$dest/FluxMarkdown.app.zip"\n'
                f'  echo "{head}" > "$dest/commit.txt"\n'
                '  echo "1.9.9" > "$dest/version.txt"\n'
                f'  echo "{fake_zip_sha}  FluxMarkdown.app.zip" > "$dest/SHA256SUMS"\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            gh.chmod(0o755)
            # Replace verify-release-entitlements.sh in temp repo with a controlled verifier.
            ver_script = repo / 'scripts/verify-release-entitlements.sh'
            ver_script.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            ver_script.chmod(0o755)

            r_d1 = subprocess.run(
                ['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head],
                cwd=repo,
                env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='0.8'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_d1.returncode, 124, f'Lost dispatch response should exit 124:\n{r_d1.stderr}')
            self.assertEqual(dispatch_count_f.read_text().strip(), '1')
            state_file = repo / 'build/artifacts/remote-build-run-v1.9.9.json'
            self.assertTrue(state_file.is_file())
            saved = json.loads(state_file.read_text(encoding='utf-8'))
            self.assertEqual(saved['dispatch_token'], token_seen_f.read_text().strip())
            self.assertEqual(saved['run_id'], '')

            # While GitHub hasn't indexed the run yet, resume MUST NOT dispatch a duplicate!
            mode_f.write_text('pending-empty', encoding='utf-8')
            r_d_pend = subprocess.run(
                ['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head],
                cwd=repo,
                env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='5'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_d_pend.returncode, 0)
            self.assertEqual(dispatch_count_f.read_text().strip(), '1', 'Pending dispatch MUST NOT trigger duplicate workflow run')

            # Once GitHub exposes the run with `[dispatch_token]`, resume rejoins run 99001 with ZERO extra dispatch!
            mode_f.write_text('reconcile-ok', encoding='utf-8')
            r_d2 = subprocess.run(
                ['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head],
                cwd=repo,
                env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='10'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_d2.returncode, 0, f'Resume reconciliation should succeed:\n{r_d2.stdout}\n{r_d2.stderr}')
            self.assertEqual(dispatch_count_f.read_text().strip(), '1', 'Rejoined run MUST NOT trigger duplicate dispatch')
            self.assertIn('remote-release-99001/FluxMarkdown.app', r_d2.stdout)

            # 3. B18-08b: Stalled post-download verifier MUST time out (exit 124) and reap its PGID!
            ver_pid_f = tmp / 'ver.pid'
            ver_script.write_text(f'#!/bin/bash\necho $$ > "{ver_pid_f}"\nsleep 30\n', encoding='utf-8')
            ver_script.chmod(0o755)
            r_ver = subprocess.run(
                ['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head],
                cwd=repo,
                env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='1.5'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ver.returncode, 124, f'Stalled post-download verifier must time out with 124:\n{r_ver.stderr}')
            if ver_pid_f.is_file():
                vpid = int(ver_pid_f.read_text().strip())
                with self.assertRaises(ProcessLookupError):
                    os.kill(vpid, 0)

    def test_b18_09_interrupted_dmg_attach_quiesces_owned_group(self):
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with self.subTest(sig=sig.name):
                with tempfile.TemporaryDirectory(prefix='flux-b18-09-') as td:
                    tmp = Path(td)
                    shim_dir = tmp / 'bin'
                    shim_dir.mkdir()
                    pid_f = tmp / 'hdiutil.pid'
                    late_f = tmp / 'late-complete.marker'
                    fake_hd = shim_dir / 'hdiutil'
                    fake_hd.write_text(
                        '#!/bin/bash\n'
                        f'echo $$ > "{pid_f}"\n'
                        'sleep 20\n'
                        f'echo late > "{late_f}"\n',
                        encoding='utf-8',
                    )
                    fake_hd.chmod(0o755)
                    env = clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}')
                    proc = subprocess.Popen(
                        [
                            'bash', '-c',
                            f'source "{ROOT / "scripts/release-repo-guard.sh"}" && attach_dmg_mount_bounded "{tmp / "x.dmg"}" "{tmp / "mnt"}" 30',
                        ],
                        env=env,
                        start_new_session=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                    )
                    try:
                        self.assertTrue(wait_for_file(pid_f), 'fake hdiutil did not start')
                        child_pid = int(pid_f.read_text().strip())
                        os.killpg(proc.pid, sig)
                        proc.communicate(timeout=10)
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait(timeout=5)
                    time.sleep(0.1)
                    with self.assertRaises(ProcessLookupError, msg=f'fake hdiutil survived {sig.name}'):
                        os.kill(child_pid, 0)
                    self.assertFalse(late_f.exists(), 'Interrupted fake hdiutil wrote late marker')

    def test_b18_10_old_version_fixture_bounds_curl_and_attach_and_reconciles_missing_mountdir(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-10-') as td:
            tmp = Path(td)
            shim_dir = tmp / 'bin'
            shim_dir.mkdir()
            curl_args_f = tmp / 'curl.args'
            fake_curl = shim_dir / 'curl'
            fake_curl.write_text(
                '#!/bin/bash\n'
                f'printf "%s\\n" "$@" > "{curl_args_f}"\n'
                'exit 28\n',
                encoding='utf-8',
            )
            fake_curl.chmod(0o755)
            env_base = clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}')
            r_curl = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--version', '1.21.224'],
                env={**env_base, 'FLUX_OLD_VERSION_CONNECT_TIMEOUT': '7', 'FLUX_OLD_VERSION_MAX_TIME': '19'},
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_curl.returncode, 0)
            args_list = curl_args_f.read_text(encoding='utf-8').splitlines()
            self.assertIn('--connect-timeout', args_list)
            self.assertIn('7', args_list)
            self.assertIn('--max-time', args_list)
            self.assertIn('19', args_list)

            # Hung hdiutil attach MUST time out cleanly with 124!
            local_dmg = tmp / 'sample.dmg'
            local_dmg.write_bytes(b'DUMMY-DMG')
            fake_hd = shim_dir / 'hdiutil'
            fake_hd.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "attach" ]; then sleep 20; fi\n'
                'if [ "$1" = "info" ]; then printf \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\\n\'; exit 0; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            fake_hd.chmod(0o755)
            t0 = time.monotonic()
            r_hang = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--version', '1.21.224', '--local-dmg', str(local_dmg)],
                env={**env_base, 'FLUX_OLD_VERSION_ATTACH_TIMEOUT': '0.5'},
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_hang.returncode, 124, f'Hung attach must exit 124:\n{r_hang.stderr}')
            self.assertLess(time.monotonic() - t0, 6.0)

            # Failed device-only attach where $MOUNT_DIR is removed: cleanup MUST still detach `/dev/disk99`!
            detach_log = tmp / 'detach.log'
            detached_flag = tmp / 'disk99.detached'
            fake_hd.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "attach" ]; then\n'
                '  shift; img="$1"; shift\n'
                '  mp=""\n'
                '  for ((i=1; i<=$#; i++)); do\n'
                '    if [ "${!i}" = "-mountpoint" ]; then j=$((i+1)); mp="${!j}"; fi\n'
                '  done\n'
                '  [ -n "$mp" ] && rmdir "$mp" 2>/dev/null || true\n'
                f'  printf "%s" "$img" > "{detached_flag}.img"\n'
                '  printf \'<?xml version="1.0"?><plist version="1.0"><dict><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk99</string></dict></array></dict></plist>\\n\'\n'
                '  exit 1\n'
                'fi\n'
                'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "{detached_flag}" ]; then\n'
                '    printf \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\\n\'\n'
                '  else\n'
                f'    img=$(cat "{detached_flag}.img" 2>/dev/null || true)\n'
                '    printf \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>%s</string><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk99</string></dict></array></dict></array></dict></plist>\\n\' "$img"\n'
                '  fi\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "detach" ]; then\n'
                f'  printf "%s\\n" "$*" >> "{detach_log}"\n'
                f'  touch "{detached_flag}"\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            fake_hd.chmod(0o755)
            r_dev = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--version', '1.21.224', '--local-dmg', str(local_dmg)],
                env={**env_base, 'FLUX_OLD_VERSION_ATTACH_TIMEOUT': '5'},
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_dev.returncode, 0)
            self.assertTrue(detach_log.is_file(), 'cleanup() skipped detach when MOUNT_DIR was absent!')
            self.assertIn('/dev/disk99', detach_log.read_text(encoding='utf-8'))

    def test_b18_11_local_sparkle_fixture_repairs_or_rejects_empty_server_lstart(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-11-') as td:
            tmp = Path(td)
            src_app = make_disposable_app(tmp / 'src/FluxMarkdown.app', version='1.45.800', build='800')
            counter_f = tmp / 'ps.count'
            ps_once = tmp / 'ps-fail-first'
            ps_once.write_text(
                '#!/bin/bash\n'
                f'c=$(cat "{counter_f}" 2>/dev/null || echo 0)\n'
                f'echo $((c + 1)) > "{counter_f}"\n'
                'if [ "$c" -eq 0 ]; then exit 1; fi\n'
                'exec /bin/ps "$@"\n',
                encoding='utf-8',
            )
            ps_once.chmod(0o755)

            # 1. Child's initial `ps` fails, parent succeeds -> server.json is repaired and stop-server.sh stops server!
            r_ok = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-update-locally.sh'), str(src_app)],
                env=clean_git_env(FLUX_LOCAL_UPDATE_PS_BIN=str(ps_once), TMPDIR=str(tmp)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_ok.returncode, 0, f'Expected repairable handoff to succeed:\n{r_ok.stdout}\n{r_ok.stderr}')
            m_stop = re.search(r'(/[^\s]+/stop-server\.sh)', r_ok.stdout)
            self.assertIsNotNone(m_stop, f'Missing stop-server.sh path in stdout:\n{r_ok.stdout}')
            stop_helper = Path(m_stop.group(1))
            work_dir = stop_helper.parent
            try:
                info = json.loads((work_dir / 'server.json').read_text(encoding='utf-8'))
                self.assertTrue(str(info.get('lstart', '')).strip(), 'server.json lstart must be repaired before handoff')
                pid = int(info['pid'])
                r_stop = subprocess.run(['bash', str(stop_helper)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r_stop.returncode, 0, f'stop-server.sh failed:\n{r_stop.stderr}')
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)
            finally:
                shutil.rmtree(work_dir, ignore_errors=True)

            # 2. When `ps` always fails -> handoff MUST fail and leave NO listening server!
            ps_fail = tmp / 'ps-always-fail'
            ps_fail.write_text('#!/bin/bash\nexit 1\n', encoding='utf-8')
            ps_fail.chmod(0o755)
            r_fail = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-update-locally.sh'), str(src_app)],
                env=clean_git_env(FLUX_LOCAL_UPDATE_PS_BIN=str(ps_fail), TMPDIR=str(tmp)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_fail.returncode, 0, 'Unverifiable lstart must refuse handoff')

    def test_b18_12_sighup_cleanly_terminates_separate_session_memory_probe(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-12-') as td:
            tmp = Path(td)
            probe_pid_f = tmp / 'probe.pid'
            fake_probe = tmp / 'fake-probe'
            fake_probe.write_text(
                '#!/bin/bash\n'
                f'echo $$ > "{probe_pid_f}"\n'
                'echo "WEBCONTENT_PID=$$" >&2\n'
                'sleep 60\n',
                encoding='utf-8',
            )
            fake_probe.chmod(0o755)
            out_dir = tmp / 'footprint-out'
            bundle_dir = tmp / 'bundle'
            bundle_dir.mkdir()
            workload = tmp / 'workload.js'
            workload.write_text('null\n', encoding='utf-8')

            driver = subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/profile-footprint.py'), str(fake_probe), str(out_dir), str(bundle_dir), str(workload)],
                start_new_session=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                self.assertTrue(wait_for_file(probe_pid_f), 'fake probe did not launch')
                probe_pid = int(probe_pid_f.read_text().strip())
                os.killpg(driver.pid, signal.SIGHUP)
                driver.communicate(timeout=15)
            finally:
                if driver.poll() is None:
                    driver.kill()
                    driver.wait(timeout=5)
            self.assertEqual(driver.returncode, 128 + signal.SIGHUP)
            time.sleep(0.15)
            with self.assertRaises(ProcessLookupError, msg='Separate-session probe survived SIGHUP'):
                os.kill(probe_pid, 0)

    def test_b18_13_and_b18_14_resume_preserves_displaced_changelog_and_portfile(self):
        # 1. B18-13: Verify CHANGELOG recovery code explicitly guards cl_tmp_safe_to_unlink and checks
        # reverse renameatx_np + readback before ever unlinking displaced edits!
        release_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        self.assertIn('cl_tmp_safe_to_unlink = False', release_src)
        self.assertIn('if cl_tmp_safe_to_unlink:', release_src)
        self.assertIn('restored_live == displaced_cl_bytes and restored_tmp == new_cl_bytes', release_src)

        # 2. B18-14: Interrupted MacPorts export intent with altered displaced Portfile MUST abort
        # --resume while preserving the displaced file byte-for-byte, the intent, and the tarball!
        with tempfile.TemporaryDirectory(prefix='flux-b18-14-') as td:
            tmp = Path(td)
            origin = tmp / 'origin.git'
            repo = tmp / 'repo'
            git_run(tmp, 'init', '--bare', str(origin))
            git_run(tmp, 'init', str(repo))
            git_run(repo, 'checkout', '-B', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            git_run(repo, 'config', f'url.{origin.as_uri()}.insteadOf', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir()
            for name in ('release.sh', 'release-manifest.py', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / 'macports').mkdir()
            version = '1.3.4'
            (repo / '.version').write_text(f'{version}\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(f'# Changelog\n\n## [v{version}]\n\n- Fix\n', encoding='utf-8')
            orig_pf = (
                'PortSystem 1.0\n'
                'github.setup xykong flux-markdown 1.3.3 v\n'
                'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
                '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
                '          size 1\n'
            ).encode('utf-8')
            (repo / 'macports/Portfile').write_bytes(orig_pf)
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', f'chore(release): bump version to {version}')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-a', f'v{version}', '-m', f'v{version}')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            staged_tar = art / '.FluxMarkdown-staged.tar.gz'
            tar_bytes = b'NEW-TARBALL-134'
            staged_tar.write_bytes(tar_bytes)
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode().strip().split()[-1]

            spec_rm = importlib.util.spec_from_file_location('rm_b18_14', repo / 'scripts/release-manifest.py')
            rm_mod = importlib.util.module_from_spec(spec_rm)
            spec_rm.loader.exec_module(rm_mod)
            old_cwd = os.getcwd()
            try:
                os.chdir(repo)
                rendered_pf = rm_mod.derive_expected_portfile_bytes(tag_commit, version, tar_rmd, tar_sha, len(tar_bytes))
            finally:
                os.chdir(old_cwd)
            (repo / 'macports/Portfile').write_bytes(rendered_pf)

            # Displaced Portfile holds concurrent user edit that does NOT match original_portfile_sha256!
            displaced_pf = repo / 'macports/.Portfile.displaced'
            user_edit_bytes = orig_pf + b'\n# USER_CONCURRENT_PORTFILE_EDIT\n'
            displaced_pf.write_bytes(user_edit_bytes)

            (art / f'prep-v{version}.json').write_text(json.dumps({
                'version': version, 'commit': tag_commit,
                'notes_sha256': '0' * 64, 'changelog_sha256': '0' * 64,
            }) + '\n', encoding='utf-8')
            intent_p = art / f'.portfile-export-intent-v{version}.json'
            intent_p.write_text(json.dumps({
                'version': version,
                'original_portfile_sha256': hashlib.sha256(orig_pf).hexdigest(),
                'rendered_portfile_sha256': hashlib.sha256(rendered_pf).hexdigest(),
                'displaced_portfile_path': str(displaced_pf),
                'staged_tarball_path': str(staged_tar),
                'staged_tarball_sha256': tar_sha,
            }) + '\n', encoding='utf-8')

            r = subprocess.run(['bash', 'scripts/release.sh', '--resume'], cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r.returncode, 0, f'Divergent displaced Portfile MUST abort --resume:\n{r.stdout}\n{r.stderr}')
            self.assertTrue(displaced_pf.is_file(), 'Displaced Portfile with user edits MUST NOT be deleted!')
            self.assertEqual(displaced_pf.read_bytes(), user_edit_bytes)
            self.assertTrue(intent_p.is_file(), 'Export intent MUST be preserved for reconciliation')
            self.assertFalse((art / f'FluxMarkdown-{version}-macports-source.tar.gz').exists(), 'Final tarball must not be replaced')

    def test_b18_15_standalone_macports_export_coordinates_checkout_lock_and_frozen_manifest(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-15-') as td:
            tmp = Path(td)
            repo = tmp / 'repo'
            git_run(tmp, 'init', str(repo))
            git_run(repo, 'checkout', '-B', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            for name in ('create_macports_tarball.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / 'macports').mkdir()
            (repo / 'Sources/Markdown').mkdir(parents=True)
            (repo / 'Sources/Markdown/UpdateDelegate.swift').write_text('import Cocoa\n', encoding='utf-8')
            (repo / 'Sources/Markdown/MarkdownApp.swift').write_text('import SwiftUI\n', encoding='utf-8')
            (repo / 'web-renderer').mkdir()
            (repo / 'web-renderer/package.json').write_text('{"name":"wr"}\n', encoding='utf-8')
            (repo / 'project.yml').write_text(
                'name: FluxMarkdown\npackages:\n  Sparkle:\n    url: x\ntargets:\n  Markdown:\n    dependencies:\n      - package: Sparkle\n  MarkdownTests:\n    type: bundle.unit-test\n',
                encoding='utf-8',
            )
            version = '1.4.5'
            (repo / '.version').write_text(f'{version}\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(
                'PortSystem 1.0\n'
                'github.setup xykong flux-markdown 1.4.4 v\n'
                'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
                '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
                '          size 1\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', f'v{version}')

            shim_dir = tmp / 'bin'
            shim_dir.mkdir()
            for tool, body in (
                ('npm', '#!/bin/bash\nmkdir -p dist && echo hi > dist/index.html\nexit 0\n'),
                ('xcodegen', '#!/bin/bash\nmkdir -p FluxMarkdown.xcodeproj\nexit 0\n'),
            ):
                p = shim_dir / tool
                p.write_text(body, encoding='utf-8')
                p.chmod(0o755)

            # Hold checkout release lock externally (simulating scripts/release.sh in progress)!
            lock_f = repo / '.git/flux-release-checkout.flock'
            import fcntl
            with open(lock_f, 'a+') as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                r_locked = subprocess.run(
                    ['bash', 'scripts/create_macports_tarball.sh', version, '--commit', tag_commit],
                    cwd=repo,
                    env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}', FLUX_RELEASE_LOCK_TIMEOUT='0.3'),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_locked.returncode, 0, 'Standalone MacPorts export MUST serialize on checkout release lock')

            # Now test post-barrier manifest freeze: freeze archive A while export pauses at barrier -> must refuse overwrite!
            art = repo / 'build/artifacts'
            art.mkdir(parents=True, exist_ok=True)
            frozen_tar = art / f'FluxMarkdown-{version}-macports-source.tar.gz'
            frozen_bytes = b'FROZEN-ARCHIVE-A'
            frozen_tar.write_bytes(frozen_bytes)
            ready_f = tmp / 'mp.ready'
            release_f = tmp / 'mp.release'
            proc = subprocess.Popen(
                ['bash', 'scripts/create_macports_tarball.sh', version, '--commit', tag_commit],
                cwd=repo,
                env=clean_git_env(
                    PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                    FLUX_TEST_MACPORTS_READY_FILE=str(ready_f),
                    FLUX_TEST_MACPORTS_RELEASE_FILE=str(release_f),
                ),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                self.assertTrue(wait_for_file(ready_f), 'MacPorts export did not hit barrier')
                (art / f'release-manifest-v{version}.json').write_text(json.dumps({
                    'version': version,
                    'sha256': {f'build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz': hashlib.sha256(frozen_bytes).hexdigest()},
                }) + '\n', encoding='utf-8')
                release_f.write_text('go\n', encoding='utf-8')
                out, err = proc.communicate(timeout=20)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
            self.assertNotEqual(proc.returncode, 0, f'Post-barrier frozen manifest MUST block overwrite:\n{out}\n{err}')
            self.assertEqual(frozen_tar.read_bytes(), frozen_bytes, 'Frozen archive A must remain byte-for-byte intact!')

    def test_b18_16_recovery_cleans_abandoned_stage_dir_and_retains_ambiguous_leftovers(self):
        for installer in ('dev', 'vendor'):
            with self.subTest(installer=installer):
                with tempfile.TemporaryDirectory(prefix='flux-b18-16-') as td:
                    tmp = Path(td)
                    app_dir = tmp / 'Apps'
                    app_dir.mkdir()
                    shims = make_installer_shims(tmp / 'shims')
                    src_app = make_disposable_app(tmp / 'src/FluxMarkdown.app', version='2.2.0', build='22', marker='V22')

                    if installer == 'dev':
                        cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_app)]
                        glob_pat = '.flux-dev-install.*'
                    else:
                        cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(app_dir)]
                        glob_pat = '.flux-install.*'

                    # 1. Hard SIGKILL right after journal creation (before placement) -> rerun cleans abandoned stage dir!
                    r_kill = subprocess.run(
                        cmd,
                        env=clean_git_env(**shims, FLUX_INSTALL_APPDIR=str(app_dir), FLUX_TEST_KILL_AFTER_INSTALL_TXN='1'),
                        capture_output=True, text=True, timeout=25,
                    )
                    self.assertNotEqual(r_kill.returncode, 0)
                    abandoned = [p for p in app_dir.glob(glob_pat) if p.is_dir()]
                    self.assertEqual(len(abandoned), 1, f'Expected 1 abandoned stage dir after SIGKILL, got {abandoned}')
                    abandoned_dir = abandoned[0]

                    r_ok = subprocess.run(cmd, env=clean_git_env(**shims, FLUX_INSTALL_APPDIR=str(app_dir)), capture_output=True, text=True, timeout=25)
                    self.assertEqual(r_ok.returncode, 0, f'Rerun after pre-placement SIGKILL failed:\n{r_ok.stdout}\n{r_ok.stderr}')
                    self.assertFalse(abandoned_dir.exists(), f'Verified abandoned stage dir {abandoned_dir} MUST be cleaned!')

                    # 2. Hard SIGKILL again, add an unknown file inside abandoned stage dir -> MUST be retained & reported!
                    r_kill2 = subprocess.run(
                        cmd,
                        env=clean_git_env(**shims, FLUX_INSTALL_APPDIR=str(app_dir), FLUX_TEST_KILL_AFTER_INSTALL_TXN='1'),
                        capture_output=True, text=True, timeout=25,
                    )
                    self.assertNotEqual(r_kill2.returncode, 0)
                    abandoned2 = [p for p in app_dir.glob(glob_pat) if p.is_dir()]
                    self.assertEqual(len(abandoned2), 1)
                    ambig_file = abandoned2[0] / 'unexpected-user-file.txt'
                    ambig_file.write_text('keep me\n', encoding='utf-8')

                    r_ok2 = subprocess.run(cmd, env=clean_git_env(**shims, FLUX_INSTALL_APPDIR=str(app_dir)), capture_output=True, text=True, timeout=25)
                    self.assertEqual(r_ok2.returncode, 0, f'Rerun with ambiguous stage dir failed:\n{r_ok2.stdout}\n{r_ok2.stderr}')
                    self.assertTrue(ambig_file.is_file(), 'Ambiguous leftover inside prior stage dir MUST be retained untouched!')
                    self.assertIn('unexpected-user-file.txt', r_ok2.stderr)

    def test_b18_18_review_packet_scope_rejects_exclusions_and_prose(self):
        spec = importlib.util.spec_from_file_location('brp_b18', ROOT / 'scripts/issue64/build-review-packet.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        all_13 = [f'M{i:02d}' for i in range(1, 14)]
        self.assertTrue(mod.scope_covers_required_cases('all'))
        self.assertTrue(mod.scope_covers_required_cases('M01-M13'))
        self.assertTrue(mod.scope_covers_required_cases('M01–M13'))
        self.assertTrue(mod.scope_covers_required_cases(', '.join(all_13)))
        self.assertTrue(mod.scope_covers_required_cases(all_13))

        # Exact B18-18 exclusion example MUST be rejected!
        self.assertFalse(mod.scope_covers_required_cases('M01 M02 M03 M04 M05 M06 M07 M08 M09 M10 M11 M12 except M13'))
        self.assertFalse(mod.scope_covers_required_cases('M01 M02 M03 M04 M05 M06 M07 M08 M09 M10 M11 M12'))
        self.assertFalse(mod.scope_covers_required_cases(all_13 + ['except M13']))
        self.assertFalse(mod.scope_covers_required_cases(all_13[:12]))
        self.assertFalse(mod.scope_covers_required_cases('all except M13'))

    def test_b18_19_product_export_resolves_caller_relative_app_before_mkdir_or_cd(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-19-') as td:
            tmp = Path(td)
            caller_dir = tmp / 'caller'
            caller_dir.mkdir()
            out_dir = tmp / 'should-not-be-created'
            # 1. Missing relative app in caller_dir MUST fail BEFORE creating out_dir even if PROJECT_ROOT has one!
            r_miss = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-issue64-product-export.sh'), 'build/release/FluxMarkdown.app', str(out_dir)],
                cwd=caller_dir,
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_miss.returncode, 0)
            self.assertFalse(out_dir.exists(), 'Output directory must not be created when caller-relative app is absent')

            # 2. Relative app present in caller_dir resolves strictly to caller_dir's bundle, NOT ROOT's!
            caller_app = make_disposable_app(caller_dir / 'build/release/FluxMarkdown.app', version='1.0.0', build='1', marker='CALLER_ONLY')
            # Add a bad Info/dist so it fails after resolving & copying caller_app, OR inspect the resolution directly.
            (caller_app / 'Contents/Resources/dist').mkdir(parents=True, exist_ok=True)
            (caller_app / 'Contents/Resources/dist/index.html').write_text('CALLER_DIST_SENTINEL', encoding='utf-8')
            out_dir2 = tmp / 'export-out'
            r_caller = subprocess.run(
                ['bash', str(ROOT / 'scripts/test-issue64-product-export.sh'), 'build/release/FluxMarkdown.app', str(out_dir2)],
                cwd=caller_dir,
                capture_output=True, text=True, timeout=15,
            )
            # Fails at `cmp web-renderer/dist/index.html` specifically because it copied CALLER_DIST_SENTINEL!
            self.assertNotEqual(r_caller.returncode, 0)
            self.assertTrue((out_dir2 / 'signature.log').is_file(), 'Caller-relative app passed codesign before dist check')

    def test_b18_22_collect_update_evidence_flags_output_close_and_metadata_failures(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-22-') as td:
            tmp = Path(td)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', version='1.2.3', build='3')
            shim_dir = tmp / 'bin'
            shim_dir.mkdir()
            ok_shim = shim_dir / 'ok-tool'
            ok_shim.write_text('#!/bin/bash\necho ok\nexit 0\n', encoding='utf-8')
            ok_shim.chmod(0o755)
            common_env = clean_git_env(
                FLUX_DATE_BIN=str(ok_shim),
                FLUX_SW_VERS_BIN=str(ok_shim),
                FLUX_UNAME_BIN=str(ok_shim),
                FLUX_PLISTBUDDY_BIN=str(ok_shim),
                FLUX_CODESIGN_BIN=str(ok_shim),
                FLUX_LS_BIN=str(ok_shim),
                FLUX_XATTR_BIN=str(ok_shim),
                FLUX_PGREP_BIN=str(ok_shim),
                FLUX_LOG_BIN=str(ok_shim),
            )

            # 1. Clean run succeeds with zero collectorError.
            out_ok = tmp / 'out-ok'
            out_ok.mkdir()
            r_ok = subprocess.run(['bash', str(ROOT / 'scripts/collect-update-evidence.sh'), str(app), str(out_ok)], env=common_env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            checks_ok_files = list(out_ok.glob('flux-update-evidence.*/checks.txt'))
            self.assertEqual(len(checks_ok_files), 1)
            self.assertNotIn('collectorError=true', checks_ok_files[0].read_text(encoding='utf-8'))

            # 2. Output close failure on `time` -> MUST fail non-zero and mark collectorError=true!
            out_close = tmp / 'out-close'
            out_close.mkdir()
            r_close = subprocess.run(
                ['bash', str(ROOT / 'scripts/collect-update-evidence.sh'), str(app), str(out_close)],
                env={**common_env, 'FLUX_TEST_INJECT_EVIDENCE_CLOSE_FAIL_LABEL': 'time'},
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_close.returncode, 0, 'Output close failure MUST fail non-zero')
            checks_close_files = list(out_close.glob('flux-update-evidence.*/checks.txt'))
            self.assertEqual(len(checks_close_files), 1)
            checks_close = checks_close_files[0].read_text(encoding='utf-8')
            self.assertRegex(checks_close, r'time exit=[1-9]\d* timedOut=false truncated=false collectorError=true')

            # 3. Metadata write failure on `system` -> MUST fail non-zero and mark collectorError=true!
            out_meta = tmp / 'out-meta'
            out_meta.mkdir()
            r_meta = subprocess.run(
                ['bash', str(ROOT / 'scripts/collect-update-evidence.sh'), str(app), str(out_meta)],
                env={**common_env, 'FLUX_TEST_INJECT_EVIDENCE_META_FAIL_LABEL': 'system'},
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_meta.returncode, 0, 'Missing metadata MUST fail non-zero')
            checks_meta_files = list(out_meta.glob('flux-update-evidence.*/checks.txt'))
            self.assertEqual(len(checks_meta_files), 1)
            checks_meta = checks_meta_files[0].read_text(encoding='utf-8')
            self.assertRegex(checks_meta, r'system exit=[1-9]\d* timedOut=false truncated=false collectorError=true')

    def test_b18_23_math_backend_current_profile_detects_mid_build_branch_switch(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-23-') as td:
            tmp = Path(td)
            repo = tmp / 'repo'
            git_run(tmp, 'init', str(repo))
            git_run(repo, 'checkout', '-B', 'branch-a')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/build-issue64-math-backend.sh', repo / 'scripts/build-issue64-math-backend.sh')
            (repo / 'web-renderer/src').mkdir(parents=True)
            (repo / 'web-renderer/package-lock.json').write_text('{"lockfileVersion":3,"rev":"A"}\n', encoding='utf-8')
            (repo / 'web-renderer/src/index.ts').write_text('export const rev = "A";\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'commit A')
            commit_a = git_run(repo, 'rev-parse', 'HEAD')

            git_run(repo, 'checkout', '-b', 'branch-b')
            (repo / 'web-renderer/package-lock.json').write_text('{"lockfileVersion":3,"rev":"B"}\n', encoding='utf-8')
            git_run(repo, 'add', 'web-renderer/package-lock.json')
            git_run(repo, 'commit', '-m', 'commit B')
            git_run(repo, 'checkout', 'branch-a')

            shim_dir = tmp / 'bin'
            shim_dir.mkdir()
            fake_npm = shim_dir / 'npm'
            fake_npm.write_text(
                '#!/bin/bash\n'
                'out=""\n'
                'while [ $# -gt 0 ]; do if [ "$1" = "--outDir" ]; then out="$2"; shift 2; else shift; fi; done\n'
                'mkdir -p "$out"\n'
                'echo "<html>ok</html>" > "$out/index.html"\n'
                'exit 0\n',
                encoding='utf-8',
            )
            fake_npm.chmod(0o755)
            fake_node = shim_dir / 'node'
            fake_node.write_text('#!/bin/bash\necho v24.0.0\n', encoding='utf-8')
            fake_node.chmod(0o755)

            # 1. Clean uninterrupted build records commit A + lock A accurately.
            out_ok = tmp / 'profile-ok'
            r_ok = subprocess.run(
                ['bash', 'scripts/build-issue64-math-backend.sh', 'current', str(out_ok)],
                cwd=repo,
                env=clean_git_env(PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            prof = json.loads((out_ok / 'profile.json').read_text(encoding='utf-8'))
            self.assertEqual(prof['sourceCommit'], commit_a)
            self.assertEqual(prof['packageLockSha256'], hashlib.sha256(b'{"lockfileVersion":3,"rev":"A"}\n').hexdigest())

            # 2. Switch cleanly to branch-b mid-build -> MUST fail and refuse to emit mixed profile.json!
            out_drift = tmp / 'profile-drift'
            ready_f = tmp / 'mb.ready'
            release_f = tmp / 'mb.release'
            proc = subprocess.Popen(
                ['bash', 'scripts/build-issue64-math-backend.sh', 'current', str(out_drift)],
                cwd=repo,
                env=clean_git_env(
                    PATH=f'{shim_dir}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                    FLUX_TEST_MATH_BACKEND_READY_FILE=str(ready_f),
                    FLUX_TEST_MATH_BACKEND_RELEASE_FILE=str(release_f),
                ),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                self.assertTrue(wait_for_file(ready_f), 'math backend build did not pause at barrier')
                git_run(repo, 'checkout', 'branch-b')
                release_f.write_text('go\n', encoding='utf-8')
                out, err = proc.communicate(timeout=15)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
            self.assertNotEqual(proc.returncode, 0, f'Branch switch mid-build MUST fail:\n{out}\n{err}')
            self.assertFalse((out_drift / 'profile.json').exists(), 'Inconsistent profile.json must NOT be written')

    def test_b18_25_homebrew_staging_failure_preserves_original_error_without_nameerror(self):
        with tempfile.TemporaryDirectory(prefix='flux-b18-25-') as td:
            tmp = Path(td)
            tap_origin = tmp / 'tap-origin.git'
            tap_repo = tmp / 'homebrew-tap'
            git_run(tmp, 'init', '--bare', str(tap_origin))
            git_run(tmp, 'init', str(tap_repo))
            git_run(tap_repo, 'checkout', '-B', 'master')
            git_run(tap_repo, 'config', 'user.email', 'test@example.com')
            git_run(tap_repo, 'config', 'user.name', 'Test')
            git_run(tap_repo, 'remote', 'add', 'origin', str(tap_origin))
            (tap_repo / 'Casks').mkdir()
            (tap_repo / 'Drafts').mkdir()
            tap_cask = tap_repo / 'Casks/flux-markdown.rb'
            off_cask = tap_repo / 'Drafts/flux-markdown-official.rb'
            real_tap = ROOT.parent / 'homebrew-tap/Casks/flux-markdown.rb'
            real_off = ROOT.parent / 'homebrew-tap/Drafts/flux-markdown-official.rb'
            if real_tap.is_file() and real_off.is_file():
                orig_tap = re.sub(r'version\s+"[^"]+"', 'version "1.0.0"', real_tap.read_text(encoding='utf-8'), count=1)
                orig_off = re.sub(r'version\s+"[^"]+"', 'version "1.0.0"', real_off.read_text(encoding='utf-8'), count=1)
            else:
                orig_tap = (
                    'cask "flux-markdown" do\n'
                    '  version "1.0.0"\n'
                    '  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n'
                    '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                    '  name "FluxMarkdown"\n'
                    '  desc "Markdown preview"\n'
                    '  homepage "https://github.com/xykong/flux-markdown"\n'
                    '  livecheck do\n'
                    '    url "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml"\n'
                    '    strategy :sparkle\n'
                    '  end\n'
                    '  app "FluxMarkdown.app"\n'
                    'end\n'
                )
                orig_off = orig_tap
            tap_cask.write_text(orig_tap, encoding='utf-8')
            off_cask.write_text(orig_off, encoding='utf-8')
            git_run(tap_repo, 'add', '.')
            git_run(tap_repo, 'commit', '-m', 'init')
            git_run(tap_repo, 'push', 'origin', 'master')

            proj = tmp / 'proj'
            (proj / 'scripts').mkdir(parents=True)
            for name in ('update-homebrew-cask.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, proj / 'scripts' / name)
            shutil.copytree(ROOT / 'scripts/homebrew', proj / 'scripts/homebrew')
            (proj / '.version').write_text('1.99.999\n', encoding='utf-8')
            dmg = tmp / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'DMG-BYTES-B18-25')
            dmg_sha = hashlib.sha256(dmg.read_bytes()).hexdigest()
            mounted_src = make_disposable_app(tmp / 'mounted-src/FluxMarkdown.app', version='1.99.999', build='999', with_nested=False)
            mount_track = tmp / 'mounted.path'
            shims = tmp / 'shims'
            shims.mkdir()
            (shims / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "imageinfo" ]; then exit 0; fi\n'
                f'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "{mount_track}" ]; then\n'
                f'    mp=$(head -n 1 "{mount_track}")\n'
                f'    img=$(tail -n 1 "{mount_track}")\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>%s</string><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk88</string><key>mount-point</key><string>%s</string></dict></array></dict></array></dict></plist>\\n\' "$img" "$mp"\n'
                f'  else\n'
                f'    echo \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\'\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  shift; img="$1"; shift\n'
                f'  mp=""\n'
                f'  while [ $# -gt 0 ]; do if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi; done\n'
                f'  cp -R "{mounted_src}" "$mp/FluxMarkdown.app"\n'
                f'  printf "#!/bin/bash\\nexit 0\\n" > "$mp/install-flux-markdown.sh"\n'
                f'  chmod +x "$mp/install-flux-markdown.sh"\n'
                f'  printf "%s\\n%s\\n" "$mp" "$img" > "{mount_track}"\n'
                f'  printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk88</string><key>mount-point</key><string>%s</string></dict></array></dict></plist>\\n\' "$mp"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then\n'
                f'  if [ -f "{mount_track}" ]; then mp=$(head -n 1 "{mount_track}"); rm -rf "$mp"/* 2>/dev/null || true; rm -f "{mount_track}"; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'hdiutil').chmod(0o755)
            # Make Drafts/ read-only so staging official_tmp fails BEFORE `committed` would have been assigned!
            (tap_repo / 'Drafts').chmod(0o555)
            try:
                r = subprocess.run(
                    ['bash', str(proj / 'scripts/update-homebrew-cask.sh'), '1.99.999'],
                    cwd=proj,
                    env=clean_git_env(
                        PATH=f'{shims}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                        HOMEBREW_TAP_DIR=str(tap_repo),
                        FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                        FLUX_DMG_PATH=str(dmg),
                        FLUX_EXPECTED_DMG_SHA256=dmg_sha,
                        FLUX_HOMEBREW_NONINTERACTIVE='1',
                    ),
                    capture_output=True, text=True, timeout=20,
                )
            finally:
                (tap_repo / 'Drafts').chmod(0o755)
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn('NameError', r.stderr, f'Secondary NameError obscured staging error:\n{r.stderr}')
            self.assertIn('PermissionError', r.stderr, f'Expected original PermissionError:\n{r.stderr}')
            self.assertEqual(tap_cask.read_text(encoding='utf-8'), orig_tap)
            self.assertEqual(off_cask.read_text(encoding='utf-8'), orig_off)


if __name__ == '__main__':
    unittest.main(verbosity=2)
