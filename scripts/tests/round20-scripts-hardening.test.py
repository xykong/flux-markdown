#!/usr/bin/env python3
"""Round 20 standalone regression tests covering Slice 4 findings B20-01..B20-24."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R20 = create_suite_ql_isolation_dir('flux-r20-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith('GIT_') and not k.startswith('FLUX_')
    }
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R20)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str, env: dict[str, str] | None = None) -> str:
    res = subprocess.run(
        ['git', *args],
        cwd=cwd,
        env=env or clean_git_env(),
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def wait_for_dead(pid: int, timeout: float = 4.0) -> bool:
    dl = time.monotonic() + timeout
    while time.monotonic() < dl:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.05)
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False


def make_disposable_app(path: Path, marker: str = 'v1', with_ext: bool = True) -> Path:
    (path / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (path / 'Contents/Resources').mkdir(parents=True, exist_ok=True)
    exe = path / 'Contents/MacOS/FluxMarkdown'
    exe.write_text('#!/bin/bash\nif [ "${1:-}" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 0\n', encoding='utf-8')
    exe.chmod(0o755)
    (path / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleName': 'FluxMarkdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundleShortVersionString': '1.0.0',
        'CFBundleVersion': '1',
    }))
    (path / 'Contents/Resources/marker.txt').write_text(marker, encoding='utf-8')
    if with_ext:
        ext = path / 'Contents/PlugIns/MarkdownPreview.appex'
        (ext / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        e_exe = ext / 'Contents/MacOS/MarkdownPreview'
        e_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        e_exe.chmod(0o755)
        (ext / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
            'CFBundleName': 'MarkdownPreview',
            'CFBundleExecutable': 'MarkdownPreview',
            'CFBundleShortVersionString': '1.0.0',
            'CFBundleVersion': '1',
        }))
        xpc = ext / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        (xpc / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        x_exe = xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher'
        x_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        x_exe.chmod(0o755)
        (xpc / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
            'CFBundleName': 'FluxMarkdownSearchLauncher',
            'CFBundleExecutable': 'FluxMarkdownSearchLauncher',
            'CFBundlePackageType': 'XPC!',
            'CFBundleShortVersionString': '1.0.0',
            'CFBundleVersion': '1',
        }))
    subprocess.run(['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(path)], check=True, capture_output=True)
    return path


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def make_installer_tool_stubs(tools: Path, call_log: Path, defaults_store: Path) -> None:
    tools.mkdir(parents=True, exist_ok=True)
    (tools / 'defaults').write_text(
        f'#!{sys.executable}\n'
        f'import plistlib, sys\n'
        f'from pathlib import Path\n'
        f'log_p = Path({str(call_log)!r})\n'
        f'store = Path({str(defaults_store)!r})\n'
        f'args = sys.argv[1:]\n'
        f'with log_p.open("a") as f: f.write("defaults " + " ".join(args) + "\\n")\n'
        f'if args and args[0] == "domains":\n'
        f'    print("com.apple.preferences.extensions.QuickLook" if store.exists() else "")\n'
        f'    sys.exit(0)\n'
        f'if args and args[0] == "export":\n'
        f'    raw = store.read_bytes() if store.exists() else plistlib.dumps({{}})\n'
        f'    if args[2] == "-": sys.stdout.buffer.write(raw)\n'
        f'    else: Path(args[2]).write_bytes(raw)\n'
        f'    sys.exit(0)\n'
        f'if args and args[0] == "import":\n'
        f'    store.write_bytes(Path(args[2]).read_bytes())\n'
        f'    sys.exit(0)\n'
        f'if args and args[0] == "delete":\n'
        f'    if len(args) == 2:\n'
        f'        store.unlink(missing_ok=True)\n'
        f'    else:\n'
        f'        d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'        d.pop(args[2], None)\n'
        f'        store.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n'
        f'if args and args[0] == "write":\n'
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    key = args[2]\n'
        f'    if len(args) >= 5 and args[3] == "-bool": d[key] = (args[4].lower() in ("true", "1", "yes"))\n'
        f'    elif len(args) >= 5 and args[3] == "-array": d[key] = args[4:]\n'
        f'    elif len(args) >= 4: d[key] = args[3]\n'
        f'    store.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n'
        f'if args and args[0] == "read":\n'
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    if len(args) >= 3 and args[2] in d:\n'
        f'        v = d[args[2]]\n'
        f'        print("1" if v is True else ("0" if v is False else v))\n'
        f'        sys.exit(0)\n'
        f'    sys.exit(1)\n'
        f'sys.exit(0)\n',
        encoding='utf-8',
    )
    (tools / 'defaults').chmod(0o755)
    for name, body in (
        ('lsregister', f'#!/bin/bash\nprintf "lsregister %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
        ('pluginkit', f'#!/bin/bash\nprintf "pluginkit %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
        ('qlmanage', f'#!/bin/bash\nprintf "qlmanage %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
        ('open', f'#!/bin/bash\nprintf "open %s\\n" "$*" >> "{call_log}"\nexit 99\n'),
        ('duti', f'#!/bin/bash\nprintf "duti %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
    ):
        p = tools / name
        p.write_text(body, encoding='utf-8')
        p.chmod(0o755)


class Round20ScriptsHardeningTests(unittest.TestCase):

    # MARK: - B20-01 (P1): Both installers retire pending recovery durably BEFORE deleting replay inputs

    def test_b20_01_both_installers_persist_terminal_rollback_before_stage_delete_and_recover_unlink(self):
        for kind in ('dev', 'vendor'):
            for mode in ('persist_fail', 'kill_after_stage_delete', 'unlink_fail'):
                with self.subTest(kind=kind, mode=mode), tempfile.TemporaryDirectory(prefix=f'flux-b20-01-{kind}-{mode}-') as d:
                    tmp = Path(d)
                    apps = tmp / 'Applications'
                    apps.mkdir()
                    tools = tmp / 'bin'
                    call_log = tmp / 'calls.log'
                    defaults_store = tmp / 'ql-prefs.plist'
                    defaults_store.write_bytes(plistlib.dumps({'displayOrder': ['com.xykong.Markdown.QuickLook', 'com.other.QL'], 'userHasOrdered': True}))
                    make_installer_tool_stubs(tools, call_log, defaults_store)
                    src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new')

                    txn = apps / '.flux-install.txn.json'
                    if kind == 'dev':
                        stage = apps / '.flux-dev-install.prior'
                        stage.mkdir()
                        s_st = os.lstat(stage)
                        snap = stage / 'ql-prefs-snapshot.json'
                        snap.write_text(json.dumps({
                            'state': 'ok',
                            'hasDisplayOrder': True,
                            'displayOrder': ['com.other.QL'],
                            'hasUserHasOrdered': True,
                            'userHasOrdered': False,
                        }), encoding='utf-8')
                        marker = stage / 'ql-prefs-written'
                        marker.write_text(json.dumps({
                            'wroteDisplayOrder': True,
                            'writtenDisplayOrder': ['com.xykong.Markdown.QuickLook', 'com.other.QL'],
                            'hasPreDisplayOrder': True,
                            'preDisplayOrder': ['com.other.QL'],
                            'wroteUserHasOrdered': True,
                            'writtenUserHasOrdered': True,
                            'hasPreUserHasOrdered': True,
                            'preUserHasOrdered': False,
                        }), encoding='utf-8')
                        txn.write_text(json.dumps({
                            'schema_version': 2,
                            'writer': 'dev',
                            'phase': 'rollback',
                            'initial_target_state': 'absent',
                            'target': str(apps / 'FluxMarkdown.app'),
                            'backup': '',
                            'backup_id': '',
                            'rollback_slot': '',
                            'staged': str(stage / 'FluxMarkdown.app'),
                            'staged_id': '1:999',
                            'stage_dir': str(stage),
                            'stage_dir_id': f'{s_st.st_dev}:{s_st.st_ino}',
                            'bundle_pending': False,
                            'reregister_pending': False,
                            'ql_prefs_pending': True,
                            'ql_election_pending': False,
                            'ql_prefs_snapshot': str(snap),
                            'ql_prefs_write_marker': str(marker),
                            'ql_election_write_marker': '',
                            'user_uid': str(os.getuid()),
                        }), encoding='utf-8')
                        base_cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                        base_env = clean_git_env(
                            FLUX_INSTALL_APPDIR=str(apps),
                            FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                            FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                            FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                            FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                            FLUX_TEST_FAIL_STAGING_COPY='1',
                            PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                        )
                    else:
                        stage = apps / '.flux-install.prior'
                        stage.mkdir()
                        s_st = os.lstat(stage)
                        before_plist = stage / 'ql-domain-before.plist'
                        before_plist.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                        ledger = stage / 'ql-changes.json'
                        ledger.write_text(json.dumps({
                            'wroteDisplayOrder': True,
                            'writtenDisplayOrder': ['com.xykong.Markdown.QuickLook', 'com.other.QL'],
                            'hasPreDisplayOrder': True,
                            'preDisplayOrder': ['com.other.QL'],
                            'wroteUserHasOrdered': True,
                            'writtenUserHasOrdered': True,
                            'hasPreUserHasOrdered': True,
                            'preUserHasOrdered': False,
                            'wrotePluginElection': False,
                        }), encoding='utf-8')
                        txn.write_text(json.dumps({
                            'schema_version': 2,
                            'writer': 'vendor',
                            'phase': 'rollback',
                            'initial_target_state': 'absent',
                            'target': str(apps / 'FluxMarkdown.app'),
                            'backup': '',
                            'backup_id': '',
                            'rollback_slot': '',
                            'staged': str(stage / 'FluxMarkdown.app'),
                            'staged_id': '1:999',
                            'stage_dir': str(stage),
                            'stage_dir_id': f'{s_st.st_dev}:{s_st.st_ino}',
                            'bundle_pending': False,
                            'reregister_pending': False,
                            'ql_prefs_pending': True,
                            'ql_election_pending': False,
                            'ql_work_dir': str(stage),
                            'ql_change_ledger': str(ledger),
                            'user_uid': str(os.getuid()),
                        }), encoding='utf-8')
                        base_cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                        base_env = clean_git_env(
                            FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                            FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                            FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                            FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                            PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                        )

                    run1_env = dict(base_env)
                    if mode == 'persist_fail':
                        run1_env['FLUX_TEST_FAIL_ROLLBACK_TXN'] = '1'
                    elif mode == 'kill_after_stage_delete':
                        run1_env['FLUX_TEST_KILL_AFTER_POST_STAGE_CLEANUP'] = '1'
                    else:
                        run1_env['FLUX_TEST_FAIL_TXN_UNLINK'] = '1'

                    r1 = subprocess.run(base_cmd, env=run1_env, capture_output=True, text=True, timeout=20)
                    self.assertNotEqual(r1.returncode, 0)

                    if mode == 'persist_fail':
                        self.assertTrue(stage.is_dir(), f'{kind}: Stage dir MUST be retained when terminal TXN write fails')
                        self.assertTrue(txn.is_file(), f'{kind}: Journal MUST remain when terminal TXN write fails')
                        continue

                    # Terminal rollback record MUST be persisted with all pending flags cleared!
                    self.assertTrue(txn.is_file(), f'{kind}/{mode}: Journal expected to survive for restart retirement')
                    saved_txn = json.loads(txn.read_text(encoding='utf-8'))
                    self.assertEqual(saved_txn['phase'], 'rollback')
                    self.assertFalse(saved_txn['bundle_pending'])
                    self.assertFalse(saved_txn['reregister_pending'])
                    self.assertFalse(saved_txn['ql_prefs_pending'])
                    self.assertFalse(saved_txn['ql_election_pending'])
                    self.assertFalse(stage.exists(), f'{kind}/{mode}: Stage was cleaned after persisting terminal record')

                    # Restart twice cleanly (using non-existent source so only reconciliation runs before failing copy/source check!)
                    writes_before_restart = [
                        ln for ln in (call_log.read_text(encoding='utf-8').splitlines() if call_log.exists() else [])
                        if ln.startswith(('defaults write', 'defaults delete', 'defaults import'))
                    ]
                    self.assertGreater(len(writes_before_restart), 0, f'{kind}/{mode}: First run should have replayed preference restore')
                    call_log.write_text('', encoding='utf-8')

                    # Pass a fresh run that enters reconcile_interrupted_install_txn, retires the terminal journal,
                    # and stops cleanly before placement (via FLUX_TEST_FAIL_ROLLBACK_TXN=0 and non-existent target obstruction or open=99).
                    # Verify reconciliation retires txn WITHOUT missing-input errors and WITHOUT replaying defaults writes!
                    # Use a read-only dummy source (or invalid source) AFTER reconcile? No: install-flux-markdown validates source BEFORE acquire_lock;
                    # so pass valid `src` and fail after reconcile via FLUX_TEST_KILL_AFTER_INSTALL_TXN? Wait: even simpler, make a tiny target blocker or check calls!
                    # Actually, let's check what happens right after reconcile retires txn: defaults writes ONLY happen during repair (after placement),
                    # and our `src` is valid while `FLUX_TEST_KILL_AFTER_INSTALL_TXN=1` stops BEFORE placement (zero defaults writes in new run!).
                    run2_env = dict(base_env)
                    run2_env['FLUX_TEST_KILL_AFTER_INSTALL_TXN'] = '1'
                    if kind == 'dev':
                        # Stop right after reconcile by making target a non-Flux directory? Wait: verify_replaceable_target runs right after reconcile!
                        # Making an empty non-app file at target stops immediately AFTER reconcile_interrupted_install_txn succeeds!
                        pass
                    # Better: run reconcile -> succeeds & unlinks terminal txn -> hits missing/unreplaceable check?
                    # No, target must be absent for reconcile! Use a fake `codesign` failing in PATH so it stops right after reconcile!
                    (tools / 'codesign').write_text('#!/bin/bash\nexit 1\n', encoding='utf-8')
                    (tools / 'codesign').chmod(0o755)
                    # Note: vendor installer calls /usr/bin/codesign directly; instead stop via defaults domains failure or valid full run!
                    # Actually, let's let reconcile succeed AND fail immediately in snapshot_ql_keys (no writes!) by checking `call_log`!
                    # Wait: in our test, `defaults` stub only logs; if we run with `src` and `open` exits 99, it would place & roll back.
                    # Instead, pass `FLUX_TEST_KILL_AFTER_INSTALL_TXN=1`? That writes a new install txn.
                    # Cleanest: make a stub `ditto` fail? Vendor calls `/usr/bin/ditto`.
                    # Even cleaner: verify directly that `reconcile_interrupted_install_txn` succeeds, removes `txn`, and emits zero missing-ledger/missing-journal errors!
                    # How do we stop right after `reconcile_interrupted_install_txn`? Make `defaults` fail on `domains` (read-only snapshot step right after reconcile!)
                    (tools / 'defaults').write_text(
                        f'#!{sys.executable}\n'
                        f'import sys\n'
                        f'from pathlib import Path\n'
                        f'with Path({str(call_log)!r}).open("a") as f: f.write("defaults " + " ".join(sys.argv[1:]) + "\\n")\n'
                        f'sys.exit(42)\n',
                        encoding='utf-8',
                    )
                    (tools / 'defaults').chmod(0o755)
                    r2 = subprocess.run(base_cmd, env=base_env, capture_output=True, text=True, timeout=20)
                    self.assertNotIn('journal missing', r2.stderr.lower(), f'{kind}/{mode}: {r2.stderr}')
                    self.assertNotIn('ledger missing', r2.stderr.lower(), f'{kind}/{mode}: {r2.stderr}')
                    self.assertFalse(txn.exists(), f'{kind}/{mode}: Restart MUST retire terminal rollback journal; stderr={r2.stderr}')
                    restart_writes = [
                        ln for ln in call_log.read_text(encoding='utf-8').splitlines()
                        if ln.startswith(('defaults write', 'defaults delete', 'defaults import'))
                    ]
                    self.assertEqual(restart_writes, [], f'{kind}/{mode}: Restart MUST perform zero repeated user-state writes: {restart_writes}')

                    # Second restart sees clean absence of journal too!
                    r3 = subprocess.run(base_cmd, env=base_env, capture_output=True, text=True, timeout=20)
                    self.assertFalse(txn.exists())
                    self.assertNotIn('journal missing', r3.stderr.lower())
                    self.assertNotIn('ledger missing', r3.stderr.lower())

    # MARK: - B20-02 (P1): Sparkle rejects missing enclosure or post-generation feed tampering

    def test_b20_02_sparkle_rejects_missing_enclosure_and_post_generation_tampering(self):
        wmod = load_module('write_appcast_b20', ROOT / 'scripts/write-appcast-item.py')
        NS = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
        valid_item = (
            '<item>'
            '<title>Version 1.2.3</title>'
            '<link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>'
            '<pubDate>Wed, 23 Dec 2026 00:00:00 +0000</pubDate>'
            '<description><![CDATA[<p>notes</p>]]></description>'
            '<sparkle:version>3</sparkle:version>'
            '<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>'
            '<sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>'
            '<enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" '
            'length="13" type="application/octet-stream" sparkle:edSignature="sig=="/>'
            '</item>'
        )
        no_enclosure = valid_item.split('<enclosure')[0] + '</item>'
        with self.assertRaises(ValueError, msg='Missing <enclosure> MUST be rejected'):
            wmod._validate_managed_target_item(no_enclosure, '1.2.3')
        with self.assertRaises(ValueError, msg='Wrong enclosure length MUST be rejected'):
            wmod._validate_managed_target_item(valid_item, '1.2.3', expected_enclosure_length=999)
        with self.assertRaises(ValueError, msg='Empty edSignature MUST be rejected'):
            wmod._validate_managed_target_item(valid_item.replace('sig==', ''), '1.2.3')

        # E2E publish-release.sh check: tamper appcast.xml right after generation returns (strip enclosure or change length)
        for tamper_mode in ('strip_enclosure', 'tamper_length'):
            with self.subTest(tamper_mode=tamper_mode), tempfile.TemporaryDirectory(prefix=f'flux-b20-02-{tamper_mode}-') as d:
                tmp = Path(d)
                repo = tmp / 'repo'
                origin = tmp / 'origin.git'
                tools = tmp / 'bin'
                tools.mkdir()
                git_run(tmp, 'init', '--bare', str(origin))
                git_run(tmp, 'init', '-b', 'master', str(repo))
                git_run(repo, 'config', 'user.email', 'test@example.com')
                git_run(repo, 'config', 'user.name', 'Test')
                git_run(repo, 'remote', 'add', 'origin', str(origin))
                (repo / 'scripts').mkdir()
                for s in ('publish-release.sh', 'release-manifest.py', 'release-repo-guard.sh', 'write-appcast-item.py'):
                    shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
                guard_p = repo / 'scripts/release-repo-guard.sh'
                guard_p.write_text(
                    guard_p.read_text(encoding='utf-8').replace(
                        'verify_origin_matches_target_repo() {',
                        'verify_origin_matches_target_repo() { return 0; }\n_orig_v() {',
                    ),
                    encoding='utf-8',
                )
                (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
                (repo / 'scripts/update-homebrew-cask.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                (repo / 'scripts/update-homebrew-cask.sh').chmod(0o755)
                tamper_py = (
                    "p.write_text(re.sub(r'<enclosure[^>]*/?>', '', p.read_text()))"
                    if tamper_mode == 'strip_enclosure'
                    else "p.write_text(p.read_text().replace('length=\"13\"', 'length=\"999\"'))"
                )
                (repo / 'scripts/generate-appcast.sh').write_text(
                    f'#!/bin/bash\nset -euo pipefail\n'
                    f'printf "%s" \'{valid_item}\' | "{sys.executable}" scripts/write-appcast-item.py appcast.xml 1.2.3\n'
                    f'"{sys.executable}" -c \'import pathlib, re; p = pathlib.Path("appcast.xml"); {tamper_py}\'\n',
                    encoding='utf-8',
                )
                (repo / 'scripts/generate-appcast.sh').chmod(0o755)

                (repo / 'macports').mkdir()
                (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
                (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n- Fix\n', encoding='utf-8')
                (repo / 'appcast.xml').write_text(
                    f'<?xml version="1.0" encoding="utf-8"?>\n<rss version="2.0" xmlns:sparkle="{NS}"><channel><language>en</language></channel></rss>\n',
                    encoding='utf-8',
                )
                rm_mod = load_module('rm_b20_02', ROOT / 'scripts/release-manifest.py')
                tar_bytes = b'TARBALL-B20-02'
                tar_sha = hashlib.sha256(tar_bytes).hexdigest()
                tar_rmd = rm_mod.compute_rmd160(tar_bytes)
                (repo / 'macports/Portfile').write_text(
                    f'PortSystem 1.0\ngithub.setup xykong flux-markdown 1.2.3 v\n'
                    f'checksums rmd160 {tar_rmd} \\\n          sha256 {tar_sha} \\\n          size {len(tar_bytes)}\n',
                    encoding='utf-8',
                )
                git_run(repo, 'add', '.')
                git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
                tag_commit = git_run(repo, 'rev-parse', 'HEAD')
                git_run(repo, 'tag', 'v1.2.3', tag_commit)
                git_run(repo, 'push', '-u', 'origin', 'master')
                git_run(repo, 'push', 'origin', 'refs/tags/v1.2.3')

                art = repo / 'build/artifacts/v1.2.3'
                art.mkdir(parents=True)
                (art / 'FluxMarkdown.dmg').write_bytes(b'DMG-BYTES-123')
                (repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').write_bytes(tar_bytes)
                notes_b = b'## 1.2.3\n- Fix\n'
                (repo / 'release_notes_tmp.md').write_bytes(notes_b)
                (repo / 'build/artifacts/release-notes-v1.2.3.md').write_bytes(notes_b)
                (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                    'version': '1.2.3', 'tag': 'v1.2.3', 'commit': tag_commit,
                    'tag_oid': git_run(repo, 'rev-parse', 'refs/tags/v1.2.3'),
                    'notes_path': 'build/artifacts/release-notes-v1.2.3.md',
                    'notes_sha256': hashlib.sha256(notes_b).hexdigest(),
                    'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
                }), encoding='utf-8')
                subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=repo, env=clean_git_env(), check=True)

                gh_log = tmp / 'gh.log'
                (tools / 'gh').write_text(
                    f'#!/bin/bash\nprintf "%s\\n" "$*" >> "{gh_log}"\n'
                    'if [[ "$*" == *"--jq .full_name"* ]]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                    'echo "[]" ; exit 0\n',
                    encoding='utf-8',
                )
                (tools / 'gh').chmod(0o755)
                res = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh'],
                    cwd=repo,
                    env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                    capture_output=True, text=True, timeout=25,
                )
                self.assertNotEqual(res.returncode, 0, f'{tamper_mode} MUST abort publication')
                gh_calls = gh_log.read_text(encoding='utf-8') if gh_log.exists() else ''
                self.assertNotIn('release create', gh_calls)
                self.assertNotIn('PATCH', gh_calls)
                self.assertEqual(git_run(origin, 'rev-parse', 'refs/heads/master'), tag_commit, 'Origin master must not advance')

    # MARK: - B20-03 (P1): delete_release.sh invoked from nested subdir finds root journal & appcast

    def test_b20_03_delete_release_from_subdirectory_and_linked_worktree(self):
        with tempfile.TemporaryDirectory(prefix='flux-b20-03-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            origin = tmp / 'origin.git'
            tools = tmp / 'bin'
            tools.mkdir()
            git_run(tmp, 'init', '--bare', str(origin))
            git_run(tmp, 'init', '-b', 'master', str(repo))
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', str(origin))
            (repo / 'scripts').mkdir()
            for s in ('delete_release.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
            guard_p = repo / 'scripts/release-repo-guard.sh'
            guard_p.write_text(
                guard_p.read_text(encoding='utf-8').replace(
                    'verify_origin_matches_target_repo() {',
                    'verify_origin_matches_target_repo() { return 0; }\n_orig_v() {',
                ),
                encoding='utf-8',
            )
            (repo / 'appcast.xml').write_text(
                '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                '<channel><item><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString></item></channel></rss>\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            git_run(repo, 'tag', 'v1.2.3')
            git_run(repo, 'push', '-u', 'origin', 'master')
            git_run(repo, 'push', 'origin', 'refs/tags/v1.2.3')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            (art / 'delete-recovery-xykong_flux-markdown-v1.2.3.json').write_text(json.dumps({
                'repo': 'xykong/flux-markdown',
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'release_id': 777,
                'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
            }), encoding='utf-8')

            gh_log = tmp / 'gh.log'
            (tools / 'gh').write_text(
                f'#!/bin/bash\nprintf "%s\\n" "$*" >> "{gh_log}"\n'
                'if [[ "$*" == *"--jq .full_name"* ]]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [[ "$*" == *"releases?per_page=1"* ]]; then echo "[]"; exit 0; fi\n'
                'if [[ "$*" == "release view"* ]]; then echo "release not found (HTTP 404)" >&2; exit 1; fi\n'
                'if [[ "$*" == *"releases/777"* ]]; then echo "HTTP 502 Bad Gateway" >&2; exit 1; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)

            # Run from nested `scripts/` directory!
            res = subprocess.run(
                ['/bin/bash', './delete_release.sh', '1.2.3'],
                cwd=repo / 'scripts',
                env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                input='y\n',
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(res.returncode, 0, 'Inconclusive readback of root journal ID 777 MUST abort')
            self.assertIn('appcast.xml', res.stderr, 'Must warn about root appcast.xml reference when run from subdir')
            self.assertIn('releases/777', gh_log.read_text(encoding='utf-8'), 'Must read back unresolved ID 777 from root journal')
            self.assertTrue(git_run(repo, 'tag', '-l', 'v1.2.3') == 'v1.2.3', 'Local tag must survive blocked deletion')
            self.assertTrue(bool(git_run(origin, 'tag', '-l', 'v1.2.3')), 'Remote tag must survive blocked deletion')

            # Linked worktree MUST fail closed before any mutation!
            wt = tmp / 'linked-wt'
            git_run(repo, 'worktree', 'add', '-b', 'wt-branch', str(wt))
            r_wt = subprocess.run(
                ['/bin/bash', str(wt / 'scripts/delete_release.sh'), '1.2.3'],
                cwd=wt,
                env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                input='y\n',
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_wt.returncode, 0)
            self.assertIn('linked worktree', r_wt.stderr.lower())

    # MARK: - B20-04 (P2): Rollback journals preserve actual backup path after mid-swap interruption

    def test_b20_04_mid_swap_rollback_journals_preserve_backup_path_in_both_installers(self):
        for kind in ('vendor', 'dev'):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory(prefix=f'flux-b20-04-{kind}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                tools = tmp / 'bin'
                call_log = tmp / 'calls.log'
                defaults_store = tmp / 'ql-prefs.plist'
                defaults_store.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL']}))
                make_installer_tool_stubs(tools, call_log, defaults_store)

                old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-A')
                old_ino = os.lstat(old_app).st_ino
                new_app = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-B')

                if kind == 'vendor':
                    # Step 1: Trapped interruption between forward RENAME_SWAP and rename(staged, previous.app),
                    # AND inject a failed cleanup reversal!
                    cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(new_app), '--appdir', str(apps)]
                    env1 = clean_git_env(
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                        FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                        FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                        FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                        FLUX_TEST_TERM_SHELL_AFTER_SWAP='1',
                        FLUX_TEST_FAIL_CLEANUP_MIDSWAP_REV='1',
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    )
                    r1 = subprocess.run(cmd, env=env1, capture_output=True, text=True, timeout=25)
                    self.assertNotEqual(r1.returncode, 0)
                    txn = apps / '.flux-install.txn.json'
                    self.assertTrue(txn.is_file())
                    rec1 = json.loads(txn.read_text(encoding='utf-8'))
                    self.assertTrue(rec1.get('staged'), 'Rollback journal MUST preserve staged path')
                    self.assertTrue(Path(rec1['backup']).is_dir(), f"Resolved backup must exist on disk: {rec1}")
                    self.assertEqual(os.lstat(rec1['backup']).st_ino, old_ino)

                    # Step 2: Start recovery and kill right after FLUX_TEST_RECOVERY_READY_FILE (before reverse swap)!
                    ready_f = tmp / 'rec-ready'
                    rel_f = tmp / 'rec-release'
                    env2 = clean_git_env(
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                        FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                        FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                        FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                        FLUX_TEST_RECOVERY_READY_FILE=str(ready_f),
                        FLUX_TEST_RECOVERY_RELEASE_FILE=str(rel_f),
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    )
                    p2 = subprocess.Popen(cmd, env=env2, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    try:
                        dl = time.monotonic() + 10.0
                        while time.monotonic() < dl and not ready_f.exists():
                            time.sleep(0.02)
                        self.assertTrue(ready_f.exists(), 'Recovery should have reached pre-exchange ready barrier')
                        p2.kill()
                        p2.wait(timeout=5)
                    finally:
                        if p2.poll() is None:
                            p2.kill()
                            p2.wait(timeout=5)
                        for pipe in (p2.stdout, p2.stderr):
                            if pipe is not None:
                                pipe.close()
                    rec2 = json.loads(txn.read_text(encoding='utf-8'))
                    self.assertTrue(Path(rec2['backup']).is_dir(), f'Backup path must survive pre-exchange rollback txn rewrite: {rec2}')
                    self.assertTrue(rec2.get('staged'), f'staged path must survive pre-exchange rollback txn rewrite: {rec2}')

                    # Step 3: Restart recovery (stop right after reconcile by failing defaults domains on new install) -> old_ino restored!
                    (tools / 'defaults').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
                    (tools / 'defaults').chmod(0o755)
                    env3 = clean_git_env(
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                        FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                        FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                        FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    )
                    subprocess.run(cmd, env=env3, capture_output=True, text=True, timeout=25)
                    self.assertEqual(os.lstat(apps / 'FluxMarkdown.app').st_ino, old_ino, 'Original app A inode must be restored')
                    self.assertFalse(txn.exists(), 'Journal must be retired after recovery')
                else:
                    # Dev installer: simulate trapped mid-swap interruption where cleanup reversal fails, then verify recovery restores old_ino!
                    cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_app)]
                    env1 = clean_git_env(
                        FLUX_INSTALL_APPDIR=str(apps),
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                        FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                        FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                        FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                        FLUX_TEST_TERM_SHELL_AFTER_SWAP='1',
                        FLUX_TEST_FAIL_CLEANUP_MIDSWAP_REV='1',
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    )
                    r1 = subprocess.run(cmd, env=env1, capture_output=True, text=True, timeout=25)
                    self.assertNotEqual(r1.returncode, 0)
                    txn = apps / '.flux-install.txn.json'
                    self.assertTrue(txn.is_file())
                    rec1 = json.loads(txn.read_text(encoding='utf-8'))
                    self.assertTrue(rec1.get('staged'), 'Dev rollback journal MUST preserve staged path')
                    self.assertTrue(Path(rec1['backup']).is_dir(), f'Dev rollback journal MUST record live backup path: {rec1}')
                    self.assertEqual(os.lstat(rec1['backup']).st_ino, old_ino)

                    (tools / 'defaults').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
                    (tools / 'defaults').chmod(0o755)
                    env2 = clean_git_env(
                        FLUX_INSTALL_APPDIR=str(apps),
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                        FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                        FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                        FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    )
                    subprocess.run(cmd, env=env2, capture_output=True, text=True, timeout=25)
                    self.assertEqual(os.lstat(apps / 'FluxMarkdown.app').st_ino, old_ino, 'Dev recovery must restore original inode A')
                    self.assertFalse(txn.exists())

    # MARK: - B20-05 (P2): Vendor installer retains malformed ledger and never announces recovery

    def test_b20_05_vendor_installer_retains_malformed_ledger_and_incomplete_election(self):
        for case, payload in (
            ('truncated_json', b'{"wroteDisplayOrder": true, '),
            ('incomplete_election', json.dumps({'wrotePluginElection': True}).encode('utf-8')),
        ):
            with self.subTest(case=case), tempfile.TemporaryDirectory(prefix=f'flux-b20-05-{case}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                tools = tmp / 'bin'
                call_log = tmp / 'calls.log'
                defaults_store = tmp / 'ql-prefs.plist'
                defaults_store.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL']}))
                make_installer_tool_stubs(tools, call_log, defaults_store)
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new')

                stage = apps / '.flux-install.badledger'
                stage.mkdir()
                s_st = os.lstat(stage)
                ledger = stage / 'ql-changes.json'
                ledger.write_bytes(payload)
                txn = apps / '.flux-install.txn.json'
                txn.write_text(json.dumps({
                    'schema_version': 2,
                    'writer': 'vendor',
                    'phase': 'rollback',
                    'initial_target_state': 'absent',
                    'target': str(apps / 'FluxMarkdown.app'),
                    'backup': '',
                    'backup_id': '',
                    'rollback_slot': '',
                    'staged': str(stage / 'FluxMarkdown.app'),
                    'staged_id': '1:999',
                    'stage_dir': str(stage),
                    'stage_dir_id': f'{s_st.st_dev}:{s_st.st_ino}',
                    'bundle_pending': False,
                    'reregister_pending': False,
                    'ql_prefs_pending': (case == 'truncated_json'),
                    'ql_election_pending': (case == 'incomplete_election'),
                    'ql_work_dir': str(stage),
                    'ql_change_ledger': str(ledger),
                    'user_uid': str(os.getuid()),
                }), encoding='utf-8')

                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                    env=clean_git_env(
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                        FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                        FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                        FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    ),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r.returncode, 0, f'{case}: Must fail closed on unusable ledger')
                self.assertNotIn('Completed interrupted rollback', r.stderr)
                self.assertNotIn('Completed interrupted rollback', r.stdout)
                self.assertTrue(ledger.is_file(), f'{case}: Malformed ledger MUST be retained')
                self.assertEqual(ledger.read_bytes(), payload, f'{case}: Malformed ledger bytes MUST be untouched')
                self.assertTrue(txn.is_file(), f'{case}: Journal MUST be retained')
                writes = [
                    ln for ln in (call_log.read_text(encoding='utf-8').splitlines() if call_log.exists() else [])
                    if ln.startswith(('defaults write', 'defaults delete', 'defaults import', 'pluginkit -e'))
                ]
                self.assertEqual(writes, [], f'{case}: Must perform zero blind preference/election writes: {writes}')

    # MARK: - B20-06 (P2): Second --resume succeeds after interrupted changelog recovery + commit failure

    def test_b20_06_release_second_resume_after_changelog_recovery_and_commit_failure(self):
        for retain_orig_swap in (False, True):
            with self.subTest(retain_orig_swap=retain_orig_swap), tempfile.TemporaryDirectory(prefix=f'flux-b20-06-{retain_orig_swap}-') as d:
                tmp = Path(d)
                repo = tmp / 'repo'
                origin = tmp / 'origin.git'
                tools = tmp / 'bin'
                tools.mkdir()
                git_run(tmp, 'init', '--bare', str(origin))
                git_run(tmp, 'init', '-b', 'master', str(repo))
                git_run(repo, 'config', 'user.email', 'test@example.com')
                git_run(repo, 'config', 'user.name', 'Test')
                git_run(repo, 'remote', 'add', 'origin', str(origin))
                (repo / 'scripts').mkdir()
                for s in ('release.sh', 'release-repo-guard.sh', 'release-manifest.py', 'render-release-notes.cjs'):
                    shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
                os.symlink(ROOT / 'web-renderer', repo / 'web-renderer')
                guard_p = repo / 'scripts/release-repo-guard.sh'
                guard_p.write_text(
                    guard_p.read_text(encoding='utf-8').replace(
                        'verify_origin_matches_target_repo() {',
                        'verify_origin_matches_target_repo() { return 0; }\n_orig_v() {',
                    ),
                    encoding='utf-8',
                )
                (repo / '.version').write_text('1.0.0\n', encoding='utf-8')
                (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [Unreleased]\n- Fix bug\n\n## [1.0.0] - 2026-12-01\n- Init\n', encoding='utf-8')
                git_run(repo, 'add', '.')
                git_run(repo, 'commit', '-m', 'init')
                base_head = git_run(repo, 'rev-parse', 'HEAD')
                git_run(repo, 'push', '-u', 'origin', 'master')

                node_dir = str(Path(shutil.which('node')).parent)
                path_env = f'{tools}:{node_dir}:/usr/bin:/bin:/usr/sbin:/sbin'

                (tools / 'gh').write_text(
                    '#!/bin/bash\n'
                    'if [[ "$*" == *"--jq .full_name"* ]]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                    'if [[ "$*" == *"releases?per_page=1"* ]]; then echo "[]"; exit 0; fi\n'
                    'if [[ "$*" == "release view"* ]]; then echo "release not found (HTTP 404)" >&2; exit 1; fi\n'
                    'exit 0\n',
                    encoding='utf-8',
                )
                (tools / 'gh').chmod(0o755)

                # Step 1: Interrupt right after .version swap!
                r1 = subprocess.run(
                    ['/bin/bash', 'scripts/release.sh', 'patch'],
                    cwd=repo,
                    env=clean_git_env(
                        FLUX_TEST_KILL_AFTER_VERSION_SWAP='1',
                        RELEASE_PREPARE_ONLY='1',
                        PATH=path_env,
                    ),
                    capture_output=True, text=True, timeout=25,
                )
                self.assertNotEqual(r1.returncode, 0)
                new_ver = (repo / '.version').read_text(encoding='utf-8').strip()
                intent_p = repo / f'build/artifacts/prep-intent-v{new_ver}.json'
                self.assertTrue(intent_p.is_file(), f'Expected intent {intent_p}; stderr={r1.stderr}')
                intent = json.loads(intent_p.read_text(encoding='utf-8'))
                if retain_orig_swap:
                    # Simulate real SIGKILL where original unexchanged .CHANGELOG.swap.* survived containing new bytes!
                    staged_cl_bytes = Path(repo / intent['staged_changelog_path']).read_bytes()
                    Path(intent['changelog_swap_path']).write_bytes(staged_cl_bytes)

                # Step 2: First --resume completes CHANGELOG.md swap, then stubbed git fails commit creation ONCE!
                real_git = shutil.which('git')
                fail_once_flag = tmp / 'fail-commit-once'
                fail_once_flag.write_text('1', encoding='utf-8')
                (tools / 'git').write_text(
                    f'#!/bin/bash\n'
                    f'if ([ "$1" = "commit" ] || [ "$1" = "commit-tree" ]) && [ -f "{fail_once_flag}" ]; then rm -f "{fail_once_flag}"; echo "injected commit failure" >&2; exit 1; fi\n'
                    f'exec "{real_git}" "$@"\n',
                    encoding='utf-8',
                )
                (tools / 'git').chmod(0o755)
                r2 = subprocess.run(
                    ['/bin/bash', 'scripts/release.sh', '--resume'],
                    cwd=repo,
                    env=clean_git_env(RELEASE_PREPARE_ONLY='1', PATH=path_env),
                    capture_output=True, text=True, timeout=25,
                )
                self.assertNotEqual(r2.returncode, 0)
                self.assertEqual(git_run(repo, 'rev-parse', 'HEAD'), base_head)
                updated_intent = json.loads(intent_p.read_text(encoding='utf-8'))
                self.assertTrue(updated_intent.get('changelog_displaced_verified'), 'Must persist changelog_displaced_verified=True')

                # Step 3: Second --resume succeeds cleanly and makes EXACTLY ONE bump commit (stops later when build tools/dmg missing, after commit+tag)!
                r3 = subprocess.run(
                    ['/bin/bash', 'scripts/release.sh', '--resume'],
                    cwd=repo,
                    env=clean_git_env(RELEASE_PREPARE_ONLY='1', PATH=path_env),
                    capture_output=True, text=True, timeout=25,
                )
                self.assertNotIn('swap file', r3.stderr.lower(), f'Second resume must not reject verified changelog: {r3.stderr}')
                commits_added = int(git_run(repo, 'rev-list', '--count', f'{base_head}..HEAD'))
                self.assertEqual(commits_added, 1, f'Must create exactly one bump commit; stderr={r3.stderr}')
                self.assertIn(f'bump version to {new_ver}', git_run(repo, 'log', '-1', '--pretty=%s'))

    # MARK: - B20-07 (P2): --resume acquires version lock BEFORE Portfile commit while delete holds it

    def test_b20_07_release_resume_waits_on_version_lock_held_by_delete_before_portfile_commit(self):
        with tempfile.TemporaryDirectory(prefix='flux-b20-07-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            origin = tmp / 'origin.git'
            tools = tmp / 'bin'
            tools.mkdir()
            git_run(tmp, 'init', '--bare', str(origin))
            git_run(tmp, 'init', '-b', 'master', str(repo))
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', str(origin))
            (repo / 'scripts').mkdir()
            for s in ('release.sh', 'delete_release.sh', 'release-repo-guard.sh', 'release-manifest.py'):
                shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
            guard_p = repo / 'scripts/release-repo-guard.sh'
            guard_p.write_text(
                guard_p.read_text(encoding='utf-8').replace(
                    'verify_origin_matches_target_repo() {',
                    'verify_origin_matches_target_repo() { return 0; }\n_orig_v() {',
                ),
                encoding='utf-8',
            )
            (repo / 'macports').mkdir()
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n- Fix\n', encoding='utf-8')
            orig_pf = (
                'PortSystem 1.0\ngithub.setup xykong flux-markdown 1.2.2 v\n'
                'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
                '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
                '          size 1\n'
            )
            (repo / 'macports/Portfile').write_text(orig_pf, encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)
            git_run(repo, 'push', '-u', 'origin', 'master')
            git_run(repo, 'push', 'origin', 'refs/tags/v1.2.3')

            rm_mod = load_module('rm_b20_07', ROOT / 'scripts/release-manifest.py')
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            tar_bytes = b'TARBALL-B20-07'
            staged_tar = art / '.staged-tarball.tar.gz'
            staged_tar.write_bytes(tar_bytes)
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd = rm_mod.compute_rmd160(tar_bytes)
            prev_cwd = os.getcwd()
            os.chdir(repo)
            try:
                rendered_pf = rm_mod.derive_expected_portfile_bytes(tag_commit, '1.2.3', tar_rmd, tar_sha, len(tar_bytes))
            finally:
                os.chdir(prev_cwd)
            displaced_pf = repo / 'macports/.Portfile.displaced'
            displaced_pf.write_text(orig_pf, encoding='utf-8')
            (repo / 'macports/Portfile').write_bytes(rendered_pf)
            (art / 'prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3', 'tag': 'v1.2.3', 'commit': tag_commit,
                'notes_path': 'build/artifacts/release-notes-v1.2.3.md',
                'notes_sha256': hashlib.sha256(b'notes').hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }), encoding='utf-8')
            intent_p = art / '.portfile-export-intent-v1.2.3.json'
            intent_p.write_text(json.dumps({
                'version': '1.2.3',
                'rendered_portfile_sha256': hashlib.sha256(rendered_pf).hexdigest(),
                'original_portfile_sha256': hashlib.sha256(orig_pf.encode('utf-8')).hexdigest(),
                'displaced_portfile_path': str(displaced_pf),
                'staged_tarball_path': str(staged_tar),
                'staged_tarball_sha256': tar_sha,
            }), encoding='utf-8')

            (tools / 'gh').write_text(
                '#!/bin/bash\n'
                'if [[ "$*" == *"--jq .full_name"* ]]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [[ "$*" == *"releases?per_page=1"* ]]; then echo "[]"; exit 0; fi\n'
                'if [[ "$*" == "release view"* ]]; then echo "release not found (HTTP 404)" >&2; exit 1; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            env = clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin')

            # Start delete_release.sh paused at its confirmation prompt (holding version lock FD 8!)
            del_proc = subprocess.Popen(
                ['/bin/bash', 'scripts/delete_release.sh', '1.2.3'],
                cwd=repo, env=env,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                # Wait for delete_release.sh to reach the confirmation prompt (lock is already held!)
                dl = time.monotonic() + 8.0
                lock_file = repo / '.git/flux-release-xykong_flux-markdown-1.2.3.flock'
                while time.monotonic() < dl and not lock_file.exists():
                    time.sleep(0.05)
                time.sleep(0.3)

                r_res = subprocess.run(
                    ['/bin/bash', 'scripts/release.sh', '--resume'],
                    cwd=repo,
                    env=clean_git_env(FLUX_RELEASE_LOCK_TIMEOUT='1', PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_res.returncode, 0, 'Resume MUST fail waiting on version lock held by deletion')
                self.assertEqual(git_run(repo, 'rev-parse', 'HEAD'), tag_commit, 'HEAD must NOT advance while delete holds lock')
                self.assertTrue(intent_p.is_file(), 'Export intent must NOT be retired while delete holds lock')
                self.assertFalse((art / '.portfile-verified-v1.2.3.sha256').exists(), 'Receipt must NOT be created while delete holds lock')
                self.assertFalse((art / 'FluxMarkdown-1.2.3-macports-source.tar.gz').exists(), 'Tarball must NOT be replaced while delete holds lock')
            finally:
                try:
                    del_proc.communicate(input='n\n', timeout=5)
                except Exception:
                    del_proc.kill()
                    del_proc.wait(timeout=5)

    # MARK: - B20-08 (P2): MacPorts retains displaced Portfile when export intent unlink fails

    def test_b20_08_macports_retains_displaced_portfile_on_intent_unlink_failure(self):
        with tempfile.TemporaryDirectory(prefix='flux-b20-08-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            origin = tmp / 'origin.git'
            git_run(tmp, 'init', '--bare', str(origin))
            git_run(tmp, 'init', '-b', 'master', str(repo))
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', str(origin))
            (repo / 'scripts').mkdir()
            for s in ('create_macports_tarball.sh', 'release.sh', 'release-repo-guard.sh', 'release-manifest.py'):
                shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
            guard_p = repo / 'scripts/release-repo-guard.sh'
            guard_p.write_text(
                guard_p.read_text(encoding='utf-8').replace(
                    'verify_origin_matches_target_repo() {',
                    'verify_origin_matches_target_repo() { return 0; }\n_orig_v() {',
                ),
                encoding='utf-8',
            )
            (repo / 'macports').mkdir()
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n- Fix\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(
                'PortSystem 1.0\ngithub.setup xykong flux-markdown 1.2.2 v\n'
                'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
                '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
                '          size 1\n',
                encoding='utf-8',
            )
            (repo / 'web-renderer').mkdir()
            (repo / 'web-renderer/package.json').write_text('{"name":"test"}\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)
            git_run(repo, 'push', '-u', 'origin', 'master')
            git_run(repo, 'push', 'origin', 'refs/tags/v1.2.3')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            receipt = art / '.portfile-verified-v1.2.3.sha256'
            staged_tar = art / '.staged-1.2.3.tar.gz'
            staged_tar.write_bytes(b'MACPORTS-TARBALL-B20-08')
            final_tar = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
            import re as _re
            mp_script = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
            m_fin = _re.search(
                r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" "\$PORTFILE_DIGEST_OUT" <<\'PYEOF\'\n(.*?)\nPYEOF',
                mp_script,
                _re.S,
            )
            if not m_fin:
                m_fin = _re.search(
                    r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT"[^<]*<<\'PYEOF\'\n(.*?)\nPYEOF',
                    mp_script,
                    _re.S,
                )
            self.assertIsNotNone(m_fin, 'Could not extract finalization Python block from create_macports_tarball.sh')
            r1 = subprocess.run(
                [sys.executable, '-', str(staged_tar), str(final_tar), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                input=m_fin.group(1),
                cwd=repo,
                env=clean_git_env(
                    FLUX_TEST_FAIL_MACPORTS_INTENT_UNLINK='1',
                    FLUX_PORTFILE_DIGEST_OUT=str(receipt),
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r1.returncode, 0, f'Intent unlink failure MUST return nonzero; stderr={r1.stderr}')
            intent_p = art / '.portfile-export-intent-v1.2.3.json'
            self.assertTrue(intent_p.is_file(), f'Export intent survives; stderr={r1.stderr}')
            intent = json.loads(intent_p.read_text(encoding='utf-8'))
            displaced_p = Path(intent['displaced_portfile_path'])
            self.assertTrue(displaced_p.is_file(), 'Displaced original Portfile MUST be retained while intent survives!')
            self.assertTrue(receipt.is_file(), 'Receipt preserved')

            # Prepare prep metadata and run release.sh --resume -> reconciles & commits Portfile with ZERO manual edits!
            (art / 'prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3', 'tag': 'v1.2.3', 'commit': tag_commit,
                'notes_path': 'build/artifacts/release-notes-v1.2.3.md',
                'notes_sha256': hashlib.sha256(b'notes\n').hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }), encoding='utf-8')
            (repo / 'release_notes_tmp.md').write_text('notes\n', encoding='utf-8')
            (art / 'release-notes-v1.2.3.md').write_text('notes\n', encoding='utf-8')
            tools = tmp / 'bin'
            tools.mkdir()
            (tools / 'gh').write_text(
                '#!/bin/bash\nif [[ "$*" == *"--jq .full_name"* ]]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [[ "$*" == *"releases?per_page=1"* ]]; then echo "[]"; exit 0; fi\n'
                'if [[ "$*" == "release view"* ]]; then echo "release not found (HTTP 404)" >&2; exit 1; fi\nexit 0\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            r2 = subprocess.run(
                ['/bin/bash', 'scripts/release.sh', '--resume'],
                cwd=repo,
                env=clean_git_env(RELEASE_PREPARE_ONLY='1', PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                capture_output=True, text=True, timeout=25,
            )
            self.assertNotIn('missing or unreadable', r2.stderr.lower(), r2.stderr)
            self.assertIn('update Portfile checksums for v1.2.3', git_run(repo, 'log', '-1', '--pretty=%s'))
            self.assertFalse(intent_p.exists(), 'Intent retired cleanly on resume')
            self.assertFalse(displaced_p.exists(), 'Displaced original cleaned after intent retirement')

    # MARK: - B20-09 (P2): Incomplete hdiutil system-entities returns unknown and retains DMG snapshot

    def test_b20_09_dmg_cleanup_rejects_incomplete_system_entities_inventory(self):
        for case, image_entry in (
            ('empty_list', {'image-path': '__IMG__', 'system-entities': []}),
            ('missing_key', {'image-path': '__IMG__'}),
            ('malformed_entities', {'image-path': '__IMG__', 'system-entities': ['not-a-dict']}),
            ('no_dev_or_mp', {'image-path': '__IMG__', 'system-entities': [{'content-hint': 'Apple_HFS'}]}),
        ):
            for mp_exists in (False, True):
                with self.subTest(case=case, mp_exists=mp_exists), tempfile.TemporaryDirectory(prefix=f'flux-b20-09-{case}-') as d:
                    tmp = Path(d)
                    snap = tmp / 'snap.dmg'
                    snap.write_bytes(b'DMG')
                    mp = tmp / 'mnt'
                    if mp_exists:
                        mp.mkdir()
                    tools = tmp / 'bin'
                    tools.mkdir()
                    entry = dict(image_entry)
                    entry['image-path'] = str(snap)
                    plist_xml = plistlib.dumps({'images': [entry]}).decode('utf-8')
                    (tools / 'hdiutil').write_text(
                        f'#!/bin/bash\n'
                        f'if [ "$1" = "info" ]; then cat <<\'PLIST\'\n{plist_xml}\nPLIST\nexit 0; fi\n'
                        f'exit 0\n',
                        encoding='utf-8',
                    )
                    (tools / 'hdiutil').chmod(0o755)
                    res = subprocess.run(
                        ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; _query_dmg_mount_state "{mp}" "{snap}" "/dev/disk99"'],
                        env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                        capture_output=True, text=True, timeout=10,
                    )
                    self.assertEqual(res.returncode, 0, res.stderr)
                    self.assertEqual(res.stdout.strip(), 'unknown', f'{case} (mp_exists={mp_exists}) MUST be unknown, got {res.stdout!r}')

                    # Also verify detach_dmg_mount_verified returns nonzero (incomplete cleanup) with short deadline!
                    res_det = subprocess.run(
                        ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; detach_dmg_mount_verified "{mp}" "{snap}" "/dev/disk99"'],
                        env=clean_git_env(FLUX_DMG_DETACH_BUDGET='1', FLUX_HDIUTIL_CMD_TIMEOUT='1', PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(res_det.returncode, 0, f'{case}: incomplete entity inventory must NOT report confirmed detach')

    # MARK: - B20-10, B20-11, B20-12 (P2): Remote build per-state locking, incomplete checkpoint, transient 502

    def test_b20_10_b20_11_b20_12_remote_build_lock_incomplete_state_and_transient_error(self):
        with tempfile.TemporaryDirectory(prefix='flux-b20-10-12-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tools = tmp / 'bin'
            tools.mkdir()
            git_run(tmp, 'init', '-b', 'master', str(repo))
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir()
            for s in ('build-release-remotely.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            head = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', head)

            # Build a real valid zip artifact so full download+extract succeeds in B20-10!
            app_src = make_disposable_app(tmp / 'artifact-src/FluxMarkdown.app', marker='remote')
            (app_src / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleName': 'FluxMarkdown',
                'CFBundleExecutable': 'FluxMarkdown',
                'CFBundleShortVersionString': '1.2.3',
                'CFBundleVersion': '3',
            }))
            art_zip = tmp / 'FluxMarkdown.app.zip'
            subprocess.run(['/usr/bin/ditto', '-c', '-k', '--keepParent', str(app_src), str(art_zip)], check=True)
            art_zip_sha = hashlib.sha256(art_zip.read_bytes()).hexdigest()

            dispatch_log = tmp / 'dispatches.log'
            extract_overlap = tmp / 'extract-overlap.log'
            mode_file = tmp / 'gh-mode.txt'
            mode_file.write_text('normal', encoding='utf-8')

            (tools / 'gh').write_text(
                f'#!{sys.executable}\n'
                f'import json, os, pathlib, shutil, sys, time\n'
                f'args = sys.argv[1:]\n'
                f'mode = pathlib.Path({str(mode_file)!r}).read_text().strip()\n'
                f'if args[:2] == ["workflow", "run"]:\n'
                f'    with pathlib.Path({str(dispatch_log)!r}).open("a") as f: f.write(" ".join(args) + "\\n")\n'
                f'    time.sleep(0.4)\n'
                f'    print("https://github.com/xykong/flux-markdown/actions/runs/40417")\n'
                f'    sys.exit(0)\n'
                f'if args[:2] == ["run", "watch"]:\n'
                f'    sys.exit(0)\n'
                f'if args[:2] == ["run", "view"]:\n'
                f'    if "--jq" in args:\n'
                f'        print({head!r})\n'
                f'        sys.exit(0)\n'
                f'    if mode == "err_502":\n'
                f'        sys.stderr.write("HTTP 502 upstream not found for /actions/runs/40417\\n")\n'
                f'        sys.exit(1)\n'
                f'    if mode == "err_plain":\n'
                f'        sys.stderr.write("could not find run 40417\\n")\n'
                f'        sys.exit(1)\n'
                f'    if mode == "err_404":\n'
                f'        sys.stderr.write("gh: Not Found (HTTP 404)\\n")\n'
                f'        sys.exit(1)\n'
                f'    print(json.dumps({{"databaseId": 40417, "status": "completed", "conclusion": "success", "headSha": {head!r}, "url": "https://github.com/xykong/flux-markdown/actions/runs/40417"}}))\n'
                f'    sys.exit(0)\n'
                f'if args[:1] == ["api"] and "--jq" in args and ".full_name" in args:\n'
                f'    print("xykong/flux-markdown")\n'
                f'    sys.exit(0)\n'
                f'if args[:1] == ["api"] and "releases?per_page=1" in " ".join(args):\n'
                f'    print("[]")\n'
                f'    sys.exit(0)\n'
                f'if args[:1] == ["api"] and "/artifacts" in " ".join(args):\n'
                f'    print(json.dumps([{{"total_count": 1, "artifacts": [{{"id": 1001, "name": "release-app", "expired": False}}]}}]))\n'
                f'    sys.exit(0)\n'
                f'if args[:2] == ["run", "download"]:\n'
                f'    dest = pathlib.Path(args[args.index("-D") + 1])\n'
                f'    dest.mkdir(parents=True, exist_ok=True)\n'
                f'    (dest / "commit.txt").write_text({head!r} + "\\n")\n'
                f'    (dest / "version.txt").write_text("1.2.3\\n")\n'
                f'    (dest / "SHA256SUMS").write_text({art_zip_sha!r} + "  FluxMarkdown.app.zip\\n")\n'
                f'    shutil.copy2({str(art_zip)!r}, dest / "FluxMarkdown.app.zip")\n'
                f'    sys.exit(0)\n'
                f'sys.exit(0)\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            env = clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='30')
            state_path = repo / 'build/artifacts/remote-build-run-v1.2.3.json'

            # 1. B20-10: Two synchronized direct invocations -> EXACTLY ONE workflow dispatch & ONE durable run ID!
            p1 = subprocess.Popen(['/bin/bash', 'scripts/build-release-remotely.sh', 'v1.2.3', head], cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            p2 = subprocess.Popen(['/bin/bash', 'scripts/build-release-remotely.sh', 'v1.2.3', head], cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            out1, err1 = p1.communicate(timeout=25)
            out2, err2 = p2.communicate(timeout=25)
            self.assertEqual(p1.returncode, 0, err1)
            self.assertEqual(p2.returncode, 0, err2)
            dispatches = dispatch_log.read_text(encoding='utf-8').splitlines() if dispatch_log.exists() else []
            self.assertEqual(len(dispatches), 1, f'B20-10: Concurrent direct invocations MUST dispatch only once: {dispatches}')
            self.assertEqual(json.loads(state_path.read_text(encoding='utf-8'))['run_id'], '40417')

            # 2. B20-11: Structurally incomplete checkpoints (missing token, invalid run_id, empty identity) -> fail & 0 dispatches!
            dispatch_log.write_text('', encoding='utf-8')
            for label, bad_state in (
                ('dispatching_missing_token', {'version': '1.2.3', 'commit': head, 'repo': 'xykong/flux-markdown', 'dispatch_state': 'dispatching', 'run_id': ''}),
                ('non_numeric_run_id', {'version': '1.2.3', 'commit': head, 'repo': 'xykong/flux-markdown', 'dispatch_state': 'dispatched', 'run_id': 'not-a-num'}),
                ('empty_identity', {'version': '1.2.3', 'commit': head, 'repo': 'xykong/flux-markdown', 'run_id': '', 'dispatch_token': ''}),
            ):
                raw = json.dumps(bad_state, indent=2) + '\n'
                state_path.write_text(raw, encoding='utf-8')
                r_bad = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'v1.2.3', head], cwd=repo, env=env, capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_bad.returncode, 0, f'B20-11 ({label}): must fail closed')
                self.assertEqual(state_path.read_text(encoding='utf-8'), raw, f'B20-11 ({label}): state bytes must remain untouched')
                self.assertEqual(dispatch_log.read_text(encoding='utf-8'), '', f'B20-11 ({label}): zero dispatches allowed')

            # Legacy checkpoint (no dispatch_state, numeric run_id) MUST still rejoin!
            state_path.write_text(json.dumps({'version': '1.2.3', 'commit': head, 'repo': 'xykong/flux-markdown', 'run_id': '40417'}), encoding='utf-8')
            r_leg = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'v1.2.3', head], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_leg.returncode, 0, f'Legacy checkpoint must still rejoin: {r_leg.stderr}')
            self.assertEqual(dispatch_log.read_text(encoding='utf-8'), '')

            # 3. B20-12: Transient 502 containing run ID 40417 & statusless "could not find run" preserve checkpoint; HTTP 404 retires it!
            saved_ok = json.dumps({'version': '1.2.3', 'commit': head, 'repo': 'xykong/flux-markdown', 'dispatch_state': 'dispatched', 'run_id': '40417'})
            for err_mode in ('err_502', 'err_plain'):
                mode_file.write_text(err_mode, encoding='utf-8')
                state_path.write_text(saved_ok, encoding='utf-8')
                dispatch_log.write_text('', encoding='utf-8')
                r_err = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'v1.2.3', head], cwd=repo, env=env, capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_err.returncode, 0, f'B20-12 ({err_mode}): transient error must stop')
                self.assertEqual(state_path.read_text(encoding='utf-8'), saved_ok, f'B20-12 ({err_mode}): checkpoint must be preserved')
                self.assertEqual(dispatch_log.read_text(encoding='utf-8'), '', f'B20-12 ({err_mode}): zero duplicate dispatches')

            mode_file.write_text('err_404', encoding='utf-8')
            state_path.write_text(saved_ok, encoding='utf-8')
            dispatch_log.write_text('', encoding='utf-8')
            # After HTTP 404 retires run 40417, fresh dispatch runs (switch mode back? Watch runs view --jq .headSha which returns head!).
            r_404 = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'v1.2.3', head], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_404.returncode, 0, f'B20-12 (err_404): confirmed HTTP 404 should retire and re-dispatch: {r_404.stderr}')
            self.assertEqual(len(dispatch_log.read_text(encoding='utf-8').splitlines()), 1)

    # MARK: - B20-13 (P2): submit-to-homebrew checks ls-remote error and uses atomic absent-ref push

    def test_b20_13_submit_to_homebrew_checks_ls_remote_and_rejects_race_branch(self):
        for case in ('ls_remote_fail', 'branch_appeared_after_lookup'):
            with self.subTest(case=case), tempfile.TemporaryDirectory(prefix=f'flux-b20-13-{case}-') as d:
                tmp = Path(d)
                upstream_bare = tmp / 'upstream.git'
                fork_bare = tmp / 'fork.git'
                seed = tmp / 'seed'
                tools = tmp / 'bin'
                tools.mkdir()
                git_run(tmp, 'init', '--bare', str(upstream_bare))
                git_run(tmp, 'init', '-b', 'master', str(seed))
                git_run(seed, 'config', 'user.email', 'test@example.com')
                git_run(seed, 'config', 'user.name', 'Test')
                (seed / 'README.md').write_text('homebrew-cask\n', encoding='utf-8')
                git_run(seed, 'add', '.')
                git_run(seed, 'commit', '-m', 'init')
                base_oid = git_run(seed, 'rev-parse', 'HEAD')
                git_run(seed, 'remote', 'add', 'origin', str(upstream_bare))
                git_run(seed, 'push', '-u', 'origin', 'master')
                shutil.copytree(upstream_bare, fork_bare)

                if case == 'ls_remote_fail':
                    # Fork already has branch pointing at upstream base (zero commits -> must be rejected!).
                    git_run(fork_bare, 'update-ref', 'refs/heads/add-flux-markdown', base_oid)

                # Extract & exercise the exact branch-lookup + conditional-push section of submit-to-homebrew.sh
                # against our disposable bare fork_bare!
                sub_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
                self.assertIn('LS_REMOTE_BRANCH_RC=0', sub_src)
                self.assertIn('--force-with-lease="refs/heads/${BRANCH}:"', sub_src)

                work = tmp / 'work'
                git_run(tmp, 'clone', str(fork_bare), str(work))
                git_run(work, 'config', 'user.email', 'test@example.com')
                git_run(work, 'config', 'user.name', 'Test')
                git_run(work, 'remote', 'add', 'upstream', str(upstream_bare))
                git_run(work, 'fetch', 'upstream', 'master')

                real_git = shutil.which('git')
                gh_log = tmp / 'gh.log'
                (tools / 'gh').write_text(f'#!/bin/bash\nprintf "%s\\n" "$*" >> "{gh_log}"\nexit 0\n', encoding='utf-8')
                (tools / 'gh').chmod(0o755)
                if case == 'ls_remote_fail':
                    (tools / 'git').write_text(
                        f'#!/bin/bash\n'
                        f'if [ "$1" = "ls-remote" ]; then echo "fatal: unable to access" >&2; exit 128; fi\n'
                        f'exec "{real_git}" "$@"\n',
                        encoding='utf-8',
                    )
                    (tools / 'git').chmod(0o755)
                    (tools / 'brew').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                else:
                    # Branch appears on fork_bare right during `brew style` (after ls-remote returned empty!)
                    (tools / 'brew').write_text(
                        f'#!/bin/bash\n'
                        f'if [ "$1" = "style" ]; then "{real_git}" --git-dir="{fork_bare}" update-ref refs/heads/add-flux-markdown "{base_oid}"; fi\n'
                        f'exit 0\n',
                        encoding='utf-8',
                    )
                (tools / 'brew').chmod(0o755)

                frozen_cask = tmp / 'frozen.rb'
                frozen_cask.write_text('cask "flux-markdown" do\n  version "1.0.0"\nend\n', encoding='utf-8')
                start_idx = sub_src.index('KEEP_WORK_ON_EXIT=1')
                end_idx = sub_src.index('INSTALL_CHECK_MARK=')
                snippet = sub_src[start_idx:end_idx]
                harness = tmp / 'run-snippet.sh'
                harness.write_text(
                    '#!/bin/bash\nset -euo pipefail\n'
                    f'BRANCH=add-flux-markdown\nWORK_DIR="{tmp}"\nFROZEN_CASK="{frozen_cask}"\n'
                    f'UPSTREAM_MASTER_OID="{base_oid}"\nGITHUB_USER=tester\n'
                    + snippet + '\ngh pr create --repo Homebrew/homebrew-cask\n',
                    encoding='utf-8',
                )
                r = subprocess.run(
                    ['/bin/bash', str(harness)],
                    cwd=work,
                    env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r.returncode, 0, f'B20-13 ({case}) MUST abort without modifying fork or opening PR')
                self.assertEqual(git_run(fork_bare, 'rev-parse', 'refs/heads/add-flux-markdown'), base_oid, 'Existing fork branch tip MUST remain unchanged')
                self.assertEqual(gh_log.read_text(encoding='utf-8') if gh_log.exists() else '', '', 'Zero PR requests allowed')

    # MARK: - B20-15 & B20-16 (P2): Diagnostic packagers reap descendants & verify update ZIP members

    def test_b20_15_b20_16_diagnostic_packagers_reap_descendants_and_validate_update_zip(self):
        # 1. B20-15: Verify run_packaging_step_bounded in BOTH diagnostic scripts reaps normal & TERM-resistant
        # descendants on BOTH 0 and nonzero leader exits while preserving leader exit status!
        for script_name, extra_arg in (
            ('diagnose-quicklook-session.sh', '"" '),
            ('diagnose-update.sh', ''),
        ):
            src = (ROOT / 'scripts' / script_name).read_text(encoding='utf-8')
            self.assertIn('kill(0, -$cpid)', src)
            for leader_rc in (0, 7):
                for ignore_term in (False, True):
                    with self.subTest(script=script_name, rc=leader_rc, ignore_term=ignore_term), tempfile.TemporaryDirectory(prefix='flux-b20-15-') as d:
                        tmp = Path(d)
                        worker_pid_f = tmp / 'worker.pid'
                        wrapper = tmp / 'archive-wrapper.sh'
                        trap_line = 'trap "" TERM; ' if ignore_term else ''
                        wrapper.write_text(
                            f'#!/bin/bash\n'
                            f'/bin/bash -c \'{trap_line}echo $$ > "{worker_pid_f}"; exec /bin/sleep 60\' </dev/null >/dev/null 2>&1 &\n'
                            f'for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "{worker_pid_f}" ] && break; /bin/sleep 0.05; done\n'
                            f'exit {leader_rc}\n',
                            encoding='utf-8',
                        )
                        wrapper.chmod(0o755)
                        # Extract mono_now_ms + run_packaging_step_bounded directly from the real script!
                        fn_start = src.index('run_packaging_step_bounded')
                        fn_end = src.index('\ndrain_unresolved_captures', fn_start)
                        snippet = (
                            'mono_now_ms(){ /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e \'print int(clock_gettime(CLOCK_MONOTONIC)*1000)\'; }\n'
                            + src[fn_start:fn_end]
                            + f'\ndl=$(( $(mono_now_ms) + 8000 ))\n'
                            + f'run_packaging_step_bounded "$dl" {extra_arg}"{wrapper}"\n'
                        )
                        r = subprocess.run(['/bin/bash', '-c', snippet], capture_output=True, text=True, timeout=15)
                        # B20-15 & B35-23: Confirmed forced teardown of lingering same-group descendants
                        # returns distinct nonzero 123 (never leader's 0 or silent pass)!
                        self.assertEqual(r.returncode, 123, f'Must return 123 after forced descendant cleanup (leader_rc={leader_rc}): stderr={r.stderr}')
                        self.assertTrue(worker_pid_f.is_file(), 'Descendant worker must have started')
                        wpid = int(worker_pid_f.read_text(encoding='utf-8').strip())
                        self.assertTrue(wait_for_dead(wpid, timeout=3.0), f'Descendant worker pid={wpid} MUST be reaped on return!')

        # 2. B20-16: Update diagnostics rejects README-only, stale-session, and duplicate-member ZIPs while accepting valid ZIP!
        with tempfile.TemporaryDirectory(prefix='flux-b20-16-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app')
            for mode in ('readme_only', 'stale_session', 'duplicate_member', 'valid'):
                out_dir = tmp / f'out-{mode}'
                out_dir.mkdir()
                fake_ditto = tmp / f'ditto-{mode}.py'
                fake_ditto.write_text(
                    f'#!{sys.executable}\n'
                    f'import pathlib, sys, zipfile\n'
                    f'safe_dir = pathlib.Path(sys.argv[-2])\n'
                    f'zip_out = pathlib.Path(sys.argv[-1])\n'
                    f'mode = {mode!r}\n'
                    f'with zipfile.ZipFile(zip_out, "w", compression=zipfile.ZIP_DEFLATED) as zf:\n'
                    f'    if mode == "readme_only":\n'
                    f'        zf.write(safe_dir / "README.txt", "shareable/README.txt")\n'
                    f'    elif mode == "stale_session":\n'
                    f'        for p in sorted(safe_dir.rglob("*")):\n'
                    f'            if p.is_file():\n'
                    f'                rel = "shareable/" + p.relative_to(safe_dir).as_posix()\n'
                    f'                if p.name == "session.txt": zf.writestr(rel, "STALE-SESSION\\n")\n'
                    f'                else: zf.write(p, rel)\n'
                    f'    elif mode == "duplicate_member":\n'
                    f'        for p in sorted(safe_dir.rglob("*")):\n'
                    f'            if p.is_file(): zf.write(p, "shareable/" + p.relative_to(safe_dir).as_posix())\n'
                    f'        zf.write(safe_dir / "README.txt", "shareable/README.txt")\n'
                    f'    else:\n'
                    f'        for p in sorted(safe_dir.rglob("*")):\n'
                    f'            if p.is_file(): zf.write(p, "shareable/" + p.relative_to(safe_dir).as_posix())\n',
                    encoding='utf-8',
                )
                fake_ditto.chmod(0o755)
                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/diagnose-update.sh'), '--duration', '1', '--app', str(app), '--output', str(out_dir)],
                    env=clean_git_env(
                        FLUX_DITTO_BIN=str(fake_ditto),
                        FLUX_DIAG_SKIP_INTERACTIVE='1',
                    ),
                    input='\n',
                    capture_output=True, text=True, timeout=30,
                )
                sess = next(out_dir.glob('flux-update-session.*'))
                if mode == 'valid':
                    self.assertEqual(r.returncode, 0, f'Valid ZIP must pass: {r.stderr}')
                    self.assertTrue((sess / 'shareable.zip').is_file())
                    self.assertIn('Finished. Attach only:', r.stdout)
                else:
                    self.assertNotEqual(r.returncode, 0, f'B20-16 ({mode}) MUST fail closed: stdout={r.stdout}')
                    self.assertFalse((sess / 'shareable.zip').exists(), f'B20-16 ({mode}): bad ZIP must not be published')
                    self.assertNotIn('Finished. Attach only:', r.stdout)
                    self.assertTrue((sess / 'shareable/session.txt').is_file(), f'B20-16 ({mode}): safe source retained')

    # MARK: - B20-17 (P2): collect-update-evidence defers SIGTERM across PID-assignment race

    def test_b20_17_collect_update_evidence_defers_signal_before_pid_assignment(self):
        with tempfile.TemporaryDirectory(prefix='flux-b20-17-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app')
            out_parent = tmp / 'out'
            out_parent.mkdir()
            ready_f = tmp / 'before-pid.ready'
            probe_pid_f = tmp / 'probe.pid'
            probe_stub = tmp / 'slow-date'
            probe_stub.write_text(
                f'#!/bin/bash\necho $$ > "{probe_pid_f}"\nexec /bin/sleep 30\n',
                encoding='utf-8',
            )
            probe_stub.chmod(0o755)
            p = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/collect-update-evidence.sh'), str(app), str(out_parent)],
                env=clean_git_env(
                    FLUX_DATE_BIN=str(probe_stub),
                    FLUX_TEST_COLLECT_BEFORE_PID_READY_FILE=str(ready_f),
                    FLUX_TEST_COLLECT_BEFORE_PID_LABEL='time',
                ),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                start_new_session=True,
            )
            try:
                dl = time.monotonic() + 8.0
                while time.monotonic() < dl and not (ready_f.exists() and probe_pid_f.exists()):
                    time.sleep(0.02)
                self.assertTrue(ready_f.exists(), 'Collector should have reached pre-PID barrier')
                self.assertTrue(probe_pid_f.exists(), 'Probe should have started inside supervisor')
                ppid = int(probe_pid_f.read_text(encoding='utf-8').strip())
                # Send SIGTERM ONLY to the Bash collector PID (NOT the whole process group!)
                os.kill(p.pid, signal.SIGTERM)
                out, err = p.communicate(timeout=10)
                self.assertEqual(p.returncode, 143, f'Collector must exit 143 on SIGTERM: err={err}')
                self.assertTrue(wait_for_dead(ppid, timeout=3.0), f'B20-17: Probe pid={ppid} MUST be reaped before collector exits!')
            finally:
                if p.poll() is None:
                    try:
                        os.killpg(p.pid, signal.SIGKILL)
                    except OSError:
                        pass
                    p.wait(timeout=5)

    # MARK: - B20-18 (P2): Losing memory monitor abruptly OR suspending before lstart still reaps probe group

    def test_b20_18_profile_footprint_reaps_probe_on_abrupt_monitor_death_and_pre_lstart_stall(self):
        pf_src = (ROOT / 'scripts/research/issue64-math/profile-footprint.py').read_text(encoding='utf-8')
        mon_src = (ROOT / 'scripts/research/issue64-math/monitor-memory.py').read_text(encoding='utf-8')
        self.assertIn('probeExecutable', mon_src)
        self.assertIn('FLUX_DRIVER_LIFETIME_FD', pf_src)

        for mode in ('abrupt_monitor_death', 'suspended_before_lstart'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory(prefix=f'flux-b20-18-{mode}-') as d:
                tmp = Path(d)
                out = tmp / 'out'
                out.mkdir()
                probe_pid_f = tmp / 'probe.pid'
                child_pid_f = tmp / 'child.pid'
                probe_bin = tmp / 'fake-probe-b20'
                probe_bin.write_text(
                    f'#!/bin/bash\necho $$ > "{probe_pid_f}"\n/bin/sleep 60 &\necho $! > "{child_pid_f}"\nwait\n',
                    encoding='utf-8',
                )
                probe_bin.chmod(0o755)
                mon_script = tmp / 'fake-monitor.py'
                if mode == 'abrupt_monitor_death':
                    mon_body = f'''#!/usr/bin/env python3
import json, os, subprocess, time
from pathlib import Path
out = Path({str(out)!r})
p = subprocess.Popen([{str(probe_bin)!r}], start_new_session=True)
lstart = ' '.join(subprocess.check_output(['/bin/ps', '-o', 'lstart=', '-p', str(p.pid)], text=True).split())
(out / 'probe-launch.json').write_text(json.dumps({{
    'runId': 'b20', 'monitorPid': os.getpid(), 'probePid': p.pid, 'probePgid': p.pid,
    'probeExecutable': {str(probe_bin)!r}, 'probeStartedAt': lstart,
}}))
dl = time.monotonic() + 5.0
while time.monotonic() < dl and not Path({str(child_pid_f)!r}).exists():
    time.sleep(0.02)
os._exit(9)
'''
                else:
                    # Monitor writes immediate probe-launch.json WITHOUT probeStartedAt, then ignores TERM!
                    mon_body = f'''#!/usr/bin/env python3
import json, os, signal, subprocess, time
from pathlib import Path
signal.signal(signal.SIGTERM, signal.SIG_IGN)
out = Path({str(out)!r})
p = subprocess.Popen([{str(probe_bin)!r}], start_new_session=True)
(out / 'probe-launch.json').write_text(json.dumps({{
    'runId': 'b20', 'monitorPid': os.getpid(), 'probePid': p.pid, 'probePgid': p.pid,
    'probeExecutable': {str(probe_bin)!r}, 'probeStartedAt': '',
}}))
dl = time.monotonic() + 20.0
try:
    while time.monotonic() < dl:
        time.sleep(0.2)
finally:
    try: os.killpg(p.pid, signal.SIGKILL)
    except OSError: pass
'''
                mon_script.write_text(mon_body, encoding='utf-8')
                mon_script.chmod(0o755)

                driver_code = (
                    "import json, os, signal, subprocess, sys, time\n"
                    "from pathlib import Path\n"
                    "def normalize_lstart(s): return ' '.join(str(s or '').split())\n"
                    "def process_lstart(pid):\n"
                    "    r = subprocess.run(['/bin/ps', '-o', 'lstart=', '-p', str(pid)], capture_output=True, text=True)\n"
                    "    return normalize_lstart(r.stdout) if r.returncode == 0 else ''\n"
                    "def process_ppid(pid):\n"
                    "    r = subprocess.run(['/bin/ps', '-o', 'ppid=', '-p', str(pid)], capture_output=True, text=True)\n"
                    "    return int(r.stdout.strip()) if r.returncode == 0 and r.stdout.strip().isdigit() else None\n"
                    f"out = Path({str(out)!r})\n"
                    f"monitor = subprocess.Popen([sys.executable, {str(mon_script)!r}])\n"
                    f"dl = time.monotonic() + 8.0\n"
                    f"while time.monotonic() < dl and not (Path({str(child_pid_f)!r}).exists() and (out / 'probe-launch.json').exists()): time.sleep(0.02)\n"
                    + ("monitor.wait(timeout=5)\n" if mode == 'abrupt_monitor_death' else "")
                    + "try:\n"
                    "    raise RuntimeError('trigger B20-18 cleanup')\n"
                    "finally:\n"
                    + pf_src[pf_src.index("        # Ignore secondary signals"):pf_src.index("if terminated_signum is not None:")]
                )
                confirmed_dead = set()
                try:
                    r = subprocess.run(
                        [sys.executable, '-c', driver_code],
                        env=clean_git_env(FLUX_PROFILE_MONITOR_TERM_GRACE_SEC='0.3'),
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r.returncode, 0)
                    ppid = int(probe_pid_f.read_text(encoding='utf-8').strip())
                    cpid = int(child_pid_f.read_text(encoding='utf-8').strip())
                    probe_dead = wait_for_dead(ppid, timeout=3.0)
                    if probe_dead:
                        confirmed_dead.add(ppid)
                    child_dead = wait_for_dead(cpid, timeout=3.0)
                    if child_dead:
                        confirmed_dead.add(cpid)
                    self.assertTrue(probe_dead, f'B20-18 ({mode}): probe leader must be dead')
                    self.assertTrue(child_dead, f'B20-18 ({mode}): probe worker must be dead')
                finally:
                    # B22-68: Never blindly SIGKILL numeric PIDs after confirmed exit; verify launch
                    # identity (lstart/pgid) from probe-launch.json before any emergency signal!
                    recorded_lstart = ''
                    recorded_pgid = None
                    launch_rec = out / 'probe-launch.json'
                    if launch_rec.is_file():
                        try:
                            lj = json.loads(launch_rec.read_text(encoding='utf-8'))
                            recorded_lstart = ' '.join(str(lj.get('probeStartedAt') or '').split())
                            recorded_pgid = int(lj.get('probePgid') or 0) or None
                        except Exception:
                            pass
                    for pf in (probe_pid_f, child_pid_f):
                        if not pf.is_file():
                            continue
                        try:
                            pid_v = int(pf.read_text(encoding='utf-8').strip())
                        except (OSError, ValueError):
                            continue
                        if pid_v in confirmed_dead:
                            continue
                        try:
                            cur_pg = subprocess.run(['/bin/ps', '-o', 'pgid=', '-p', str(pid_v)], capture_output=True, text=True, timeout=3)
                            cur_ls = subprocess.run(['/bin/ps', '-o', 'lstart=', '-p', str(pid_v)], capture_output=True, text=True, timeout=3)
                            cur_pg_int = int(cur_pg.stdout.strip()) if cur_pg.returncode == 0 and cur_pg.stdout.strip().isdigit() else None
                            cur_ls_str = ' '.join(cur_ls.stdout.split()) if cur_ls.returncode == 0 else ''
                            if (recorded_pgid and cur_pg_int == recorded_pgid) and (not recorded_lstart or cur_ls_str == recorded_lstart):
                                os.kill(pid_v, signal.SIGKILL)
                        except OSError:
                            pass

    # MARK: - B20-19, B20-20, B20-21 (P2): Issue 64 visible PDF check, RTL direction, lazy chunk closure

    def test_b20_19_b20_20_b20_21_issue64_pdf_layout_and_asset_closure(self):
        # 1. B20-19: inspect-product-pdf.swift rejects blank pair, blank source only, blank target only; accepts vector & text!
        with tempfile.TemporaryDirectory(prefix='flux-b20-19-') as d:
            tmp = Path(d)
            inspector = tmp / 'inspect-product-pdf'
            subprocess.run(['swiftc', str(ROOT / 'scripts/issue64/inspect-product-pdf.swift'), '-o', str(inspector)], check=True, capture_output=True)
            maker = tmp / 'make-cases.swift'
            maker.write_text(r'''
import AppKit
import Foundation
import PDFKit

func makeCase(path: String, drawM10: String, drawM09: String) {
    let h: Double = 792
    let rect = CGRect(x: 0, y: 0, width: 612, height: h)
    let data = NSMutableData()
    var media = rect
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    let ctx = CGContext(consumer: consumer, mediaBox: &media, nil)!
    ctx.beginPDFPage(nil); ctx.endPDFPage()
    ctx.beginPDFPage(nil)
    if drawM10 == "vector" {
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        for dx in [173.0, 179.0, 185.0] { ctx.fill(CGRect(x: dx, y: 294, width: 2, height: 14)) }
    } else if drawM10 == "text" {
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = nsCtx
        NSString(string: "(1)").draw(at: NSPoint(x: 175, y: 295), withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
        NSGraphicsContext.restoreGraphicsState()
    }
    if drawM09 == "vector" {
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        for dx in stride(from: 248.0, through: 460.0, by: 16.0) { ctx.fill(CGRect(x: dx, y: 335, width: 4, height: 18)) }
    } else if drawM09 == "text" {
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = nsCtx
        NSString(string: "Pythagorean a² + b² = c²").draw(at: NSPoint(x: 250, y: 340), withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
        NSGraphicsContext.restoreGraphicsState()
    }
    ctx.addDestination("eq-target" as CFString, at: CGPoint(x: 260, y: 355))
    ctx.setDestination("eq-target" as CFString, for: CGRect(x: 170, y: 289, width: 24, height: 24))
    ctx.endPDFPage()
    ctx.closePDF()
    try! (data as Data).write(to: URL(fileURLWithPath: path))
}

let out = CommandLine.arguments[1]
makeCase(path: out + "/blank-pair.pdf", drawM10: "none", drawM09: "none")
makeCase(path: out + "/blank-source.pdf", drawM10: "none", drawM09: "vector")
makeCase(path: out + "/blank-target.pdf", drawM10: "vector", drawM09: "none")
makeCase(path: out + "/vector-ok.pdf", drawM10: "vector", drawM09: "vector")
makeCase(path: out + "/text-ok.pdf", drawM10: "text", drawM09: "text")
''', encoding='utf-8')
            maker_bin = tmp / 'make-cases'
            subprocess.run(['swiftc', str(maker), '-o', str(maker_bin)], check=True, capture_output=True)
            subprocess.run([str(maker_bin), str(tmp)], check=True)

            for bad in ('blank-pair.pdf', 'blank-source.pdf', 'blank-target.pdf'):
                r = subprocess.run([str(inspector), str(tmp / bad)], capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r.returncode, 0, f'B20-19: {bad} MUST be rejected; stdout={r.stdout}')
            for good in ('vector-ok.pdf', 'text-ok.pdf'):
                r = subprocess.run([str(inspector), str(tmp / good)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r.returncode, 0, f'B20-19: {good} must pass: {r.stderr}')
                self.assertTrue(json.loads(r.stdout)['internalLinks'][0]['destinationVerified'])

        # 2. B20-20: verify-math-layout-matrix.py enforces computed documentDirection and math-layout.js checks getComputedStyle(root).direction
        ml_js = (ROOT / 'scripts/issue64/math-layout.js').read_text(encoding='utf-8')
        self.assertIn('getComputedStyle(root).direction', ml_js)
        mlm = load_module('mlm_b20', ROOT / 'scripts/issue64/verify-math-layout-matrix.py')
        rows = [
            {
                'requestedWidth': w, 'effectiveWidth': w,
                'requestedZoom': z, 'effectiveZoom': z,
                'viewportPoints': w, 'width': w / z, 'zoom': z,
                'requestedTheme': t,
                'effectiveAppearance': t, 'prefersDarkMedia': (t == 'dark'),
                'theme': t, 'context': c, 'uiLanguage': l,
                'documentDirection': ('rtl' if l == 'ar' else 'ltr'),
                'computedDirection': ('rtl' if l == 'ar' else 'ltr'),
                'formulas': 13, 'firstFormulaWidth': 48.0,
                'copyControls': (0 if c == 'finder' else 13),
                'localScroll': True, 'referenceValid': True,
            }
            for w in (320, 600, 960) for z in (1, 2) for t in ('light', 'dark')
            for c in ('app', 'quicklook', 'finder') for l in ('en', 'ar')
        ]
        self.assertTrue(mlm.validate_layout_matrix(rows)['verified'])
        # Arabic row with LTR direction MUST fail!
        bad_ar = [dict(r) for r in rows]
        ar_idx = next(i for i, r in enumerate(bad_ar) if r['uiLanguage'] == 'ar')
        bad_ar[ar_idx]['documentDirection'] = 'ltr'
        with self.assertRaises(ValueError):
            mlm.validate_layout_matrix(bad_ar)
        # Missing documentDirection MUST fail!
        missing_dir = [dict(r) for r in rows]
        del missing_dir[0]['documentDirection']
        with self.assertRaises(ValueError):
            mlm.validate_layout_matrix(missing_dir)

        # 3. B20-21: asset-closure.py --extension-bundle rejects retained lazy chunk statically importing stripped Typst chunk!
        ac = load_module('ac_b20', ROOT / 'scripts/issue64/asset-closure.py')
        with tempfile.TemporaryDirectory(prefix='flux-b20-21-') as d:
            tmp = Path(d)
            dist = ROOT / 'web-renderer/dist'
            if dist.is_dir():
                for mode in ('static_import_from_lazy', 'dynamic_import_from_lazy'):
                    ext_bundle = tmp / f'ext-{mode}'
                    shutil.copytree(dist, ext_bundle)
                    # Strip any existing host-only Typst assets to match extension stripping.
                    assets_dir = ext_bundle / 'assets'
                    for p in list(assets_dir.iterdir()):
                        if ac.is_host_only_typst_asset(f'assets/{p.name}'):
                            p.unlink()
                    # Add a retained lazy diagram chunk + a stripped Typst chunk in manifest.
                    (assets_dir / 'diagram-lazy.js').write_text('export const ok = 1;\n', encoding='utf-8')
                    mpath = ext_bundle / '.vite/manifest.json'
                    manifest = json.loads(mpath.read_text(encoding='utf-8'))
                    manifest['src/typst-extra.ts'] = {'file': 'assets/typst-native-b20.js'}
                    if mode == 'static_import_from_lazy':
                        manifest['src/diagram-lazy.ts'] = {
                            'file': 'assets/diagram-lazy.js',
                            'imports': ['src/typst-extra.ts'],
                        }
                    else:
                        manifest['src/diagram-lazy.ts'] = {
                            'file': 'assets/diagram-lazy.js',
                            'dynamicImports': ['src/typst-extra.ts'],
                        }
                    manifest['index.html'].setdefault('dynamicImports', []).append('src/diagram-lazy.ts')
                    mpath.write_text(json.dumps(manifest), encoding='utf-8')

                    if mode == 'static_import_from_lazy':
                        with self.assertRaises(ValueError, msg='Retained lazy chunk statically importing stripped Typst MUST fail'):
                            ac.verify_bundle(ext_bundle, ROOT / 'web-renderer', extension_mode=True)
                    else:
                        ac.verify_bundle(ext_bundle, ROOT / 'web-renderer', extension_mode=True)

    # MARK: - B20-23 & B20-24 (P2): Round 16 git fixture isolation & Round 19 stalled-monitor independent cleanup

    def test_b20_23_b20_24_round16_git_isolation_and_round19_monitor_cleanup(self):
        # B20-23: Verify round16's clean_git_env + git_run ignores developer's ~/.gitconfig (gpgSign + hooksPath)!
        r16 = load_module('r16_b20', ROOT / 'scripts/tests/round16-scripts-hardening.test.py')
        with tempfile.TemporaryDirectory(prefix='flux-b20-23-') as d:
            tmp = Path(d)
            fake_home = tmp / 'home'
            fake_home.mkdir()
            hooks = tmp / 'hooks'
            hooks.mkdir()
            hook_ran = tmp / 'hook-ran.flag'
            pre_commit = hooks / 'pre-commit'
            pre_commit.write_text(f'#!/bin/bash\ntouch "{hook_ran}"\nexit 1\n', encoding='utf-8')
            pre_commit.chmod(0o755)
            (fake_home / '.gitconfig').write_text(
                f'[commit]\n\tgpgSign = true\n[gpg]\n\tprogram = /nonexistent/gpg\n[core]\n\thooksPath = {hooks}\n',
                encoding='utf-8',
            )
            repo = tmp / 'repo'
            env = r16.clean_git_env(HOME=str(fake_home))
            self.assertEqual(env.get('GIT_CONFIG_GLOBAL'), '/dev/null')
            self.assertEqual(env.get('GIT_CONFIG_NOSYSTEM'), '1')
            self.assertEqual(env.get('GIT_TERMINAL_PROMPT'), '0')
            r16.git_run(tmp, 'init', '-b', 'master', str(repo), env=env)
            r16.git_run(repo, 'config', 'user.email', 'test@example.com', env=env)
            r16.git_run(repo, 'config', 'user.name', 'Test', env=env)
            (repo / 'f.txt').write_text('ok\n', encoding='utf-8')
            r16.git_run(repo, 'add', '.', env=env)
            r16.git_run(repo, 'commit', '-m', 'isolated commit', env=env)
            self.assertFalse(hook_ran.exists(), 'Global core.hooksPath hook MUST NOT execute in Round 16 fixtures')

        # B20-24: Verify round19 stalled-monitor test has lifetime bound & independent outermost finally cleanup!
        r19_src = (ROOT / 'scripts/tests/round19-scripts-hardening.test.py').read_text(encoding='utf-8')
        self.assertIn('fake-monitor.json', r19_src)
        self.assertIn('dl = time.monotonic() + 25.0', r19_src)
        self.assertIn('Independent verified cleanup of fake monitor and probe group', r19_src)


if __name__ == '__main__':
    unittest.main()
