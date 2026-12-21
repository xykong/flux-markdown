#!/usr/bin/env python3
"""Transaction, OS-flock concurrency, and 3-state preference rollback tests using isolated shims (never touches user prefs)."""
from concurrent.futures import ThreadPoolExecutor
import os
import pathlib
import plistlib
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='flux-installer-tests-')
        self.base = pathlib.Path(self.temp.name)
        self.apps = self.base / 'Applications'
        self.apps.mkdir()
        (self.apps / 'untouched.txt').write_text('keep')

        # Isolated defaults store so tests NEVER touch the logged-in user's macOS preferences!
        # Start with userHasOrdered=False so repair genuinely mutates BOTH displayOrder and userHasOrdered.
        self.prefs_file = self.base / 'ql-prefs.plist'
        self.prefs_file.write_bytes(plistlib.dumps({
            'unrelatedSetting': 'preserve-me',
            'displayOrder': ['com.other.QuickLook'],
            'userHasOrdered': False,
        }))
        self.fail_first_export_flag = self.base / 'fail-first-export'
        self.shims = self.base / 'shims'
        self.shims.mkdir()

        self.defaults_shim = self.shims / 'defaults'
        self.defaults_shim.write_text(f'''#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(self.prefs_file)!r})
fail_first = pathlib.Path({str(self.fail_first_export_flag)!r})
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "domains":
    if store.exists():
        print("com.apple.preferences.extensions.QuickLook, com.example.other")
    else:
        print("com.example.other")
    sys.exit(0)
if cmd == "export":
    out = sys.argv[3]
    if fail_first.exists():
        fail_first.unlink()
        sys.stderr.write("Transient cfprefsd export I/O error\\n")
        sys.exit(1)
    if not store.exists():
        sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n")
        sys.exit(1)
    data = store.read_bytes()
    if out == "-":
        sys.stdout.buffer.write(data)
    else:
        pathlib.Path(out).write_bytes(data)
elif cmd == "write":
    key = sys.argv[3]
    kind = sys.argv[4]
    data = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    if kind == "-array":
        data[key] = sys.argv[5:]
    elif kind == "-bool":
        data[key] = sys.argv[5].lower() in ("true", "1", "yes")
    store.write_bytes(plistlib.dumps(data))
elif cmd == "delete":
    key = sys.argv[3]
    data = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    if key not in data:
        sys.stderr.write("Domain/key does not exist\\n")
        sys.exit(1)
    del data[key]
    store.write_bytes(plistlib.dumps(data))
''')
        self.defaults_shim.chmod(0o755)

        self.noop_shim = self.shims / 'noop'
        self.noop_shim.write_text('#!/bin/bash\nexit 0\n')
        self.noop_shim.chmod(0o755)

    def tearDown(self):
        self.temp.cleanup()

    def app(self, parent, marker, failure=False, mutate_prefs=False, delay=0.0,
            enter_signal=None, wait_release=None, with_nested_bundle=False):
        app = parent / 'FluxMarkdown.app'
        contents = app / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        (contents / 'Resources').mkdir()
        if with_nested_bundle:
            appex = contents / 'PlugIns/MarkdownPreview.appex'
            xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
            for sub, exe_name, bid, pkg in [
                (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher', 'XPC!'),
                (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook', 'XPC!'),
            ]:
                (sub / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
                (sub / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': bid,
                    'CFBundleExecutable': exe_name,
                    'CFBundlePackageType': pkg,
                    'CFBundleVersion': '1',
                    'CFBundleShortVersionString': '1.0.1',
                }))
                sub_exe = sub / 'Contents/MacOS' / exe_name
                sub_exe.write_text('#!/bin/sh\nexit 0\n')
                sub_exe.chmod(0o755)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
        info = {
            'CFBundleIdentifier': 'com.xykong.Markdown',
            'CFBundleExecutable': 'FluxMarkdown',
            'CFBundlePackageType': 'APPL',
            'CFBundleVersion': '1',
            'CFBundleShortVersionString': '1.0.1',
        }
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        (contents / 'Resources' / 'marker').write_text(marker)
        binary = contents / 'MacOS' / 'FluxMarkdown'
        mutate_cmd = (
            '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.other.QuickLook\n'
            '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
            if mutate_prefs else ''
        )
        signal_cmd = f'touch "{enter_signal}"\n' if enter_signal else ''
        wait_cmd = f'while [ ! -f "{wait_release}" ]; do sleep 0.05; done\n' if wait_release else ''
        sleep_cmd = f'sleep {delay}\n' if delay > 0 else ''
        binary.write_text(
            '#!/bin/bash\n'
            'case "$1" in\n'
            '--default-md-state) printf \'%s\' \'{"net.daringfireball.markdown":"com.example.Editor"}\';;\n'
            '--repair-quicklook)\n'
            f'{signal_cmd}'
            f'{wait_cmd}'
            f'{sleep_cmd}'
            f'{mutate_cmd}'
            'printf \'%s\\n\' "$*" > "$FLUX_TEST_RECEIPT"\n'
            f'exit {"42" if failure else "0"};;\n'
            '*) exit 2;;\n'
            'esac\n'
        )
        binary.chmod(0o755)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True, capture_output=True)
        return app

    def invoke(self, source, receipt_name='receipt', extra_env=None):
        env = dict(
            os.environ,
            FLUX_TEST_RECEIPT=str(self.base / receipt_name),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(source), '--appdir', str(self.apps)],
            env=env, capture_output=True, text=True
        )

    def test_success_and_reinstall_preserve_editor_and_other_files(self):
        source = self.app(self.base / 'source', 'new')
        for _ in range(2):
            self.assertEqual(self.invoke(source).returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'new')
        self.assertIn('com.example.Editor', (self.base / 'receipt').read_text())
        self.assertEqual((self.apps / 'untouched.txt').read_text(), 'keep')

    def test_registration_failure_restores_existing_app_and_scoped_ql_keys_without_clobbering_unrelated_prefs(self):
        self.app(self.apps, 'old')
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        # Must fail specifically at repair exit 42 with a written repair receipt proving repair ran & mutated prefs!
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        receipt = (self.base / 'receipt').read_text()
        self.assertIn('--repair-quicklook', receipt)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False, 'userHasOrdered must be restored back from True to initial False')
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_fresh_domain_rollback_deletes_newly_added_keys_and_preserves_other_keys(self):
        self.prefs_file.write_bytes(plistlib.dumps({'unrelatedSetting': 'fresh-keep'}))
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        self.assertTrue((self.base / 'receipt').exists())
        self.assertFalse((self.apps / 'FluxMarkdown.app').exists())
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertNotIn('displayOrder', prefs)
        self.assertNotIn('userHasOrdered', prefs)
        self.assertEqual(prefs['unrelatedSetting'], 'fresh-keep')

    def test_absent_domain_succeeds_and_rolls_back_cleanly(self):
        self.prefs_file.unlink()
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertNotIn('displayOrder', prefs)
        self.assertNotIn('userHasOrdered', prefs)

    def test_failed_first_preferences_snapshot_aborts_before_mutating_app_or_deleting_user_prefs(self):
        self.app(self.apps, 'old')
        self.fail_first_export_flag.write_text('fail-once')
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertNotEqual(res.returncode, 0)
        self.assertNotEqual(res.returncode, 42, 'Installer must abort BEFORE invoking repair when snapshot fails')
        self.assertFalse((self.base / 'receipt').exists(), 'Repair must not run after failed preference snapshot')
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False)
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_dev_installer_aborts_on_failed_first_preferences_snapshot_preserving_nonempty_prefs(self):
        self.app(self.apps, 'old')
        src = self.app(self.base / 'dev-src', 'new', with_nested_bundle=True)
        self.fail_first_export_flag.write_text('fail-once')
        env = dict(
            os.environ,
            FLUX_INSTALL_APPDIR=str(self.apps),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
        res = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
            cwd=ROOT, env=env, capture_output=True, text=True
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False)
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_concurrent_installers_both_orderings_always_leave_good_installation_and_expected_prefs(self):
        for order in ('fail-then-good', 'good-then-fail'):
            with self.subTest(order=order):
                # Reset clean state for each ordering
                target = self.apps / 'FluxMarkdown.app'
                if target.exists():
                    subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                self.app(self.apps, 'initial')
                self.prefs_file.write_bytes(plistlib.dumps({
                    'unrelatedSetting': 'preserve-me',
                    'displayOrder': ['com.other.QuickLook'],
                    'userHasOrdered': False,
                }))

                entered = self.base / f'entered-{order}'
                release = self.base / f'release-{order}'
                if order == 'fail-then-good':
                    first_src = self.app(self.base / f's1-{order}', 'bad', failure=True, mutate_prefs=True,
                                         enter_signal=entered, wait_release=release)
                    second_src = self.app(self.base / f's2-{order}', 'good', failure=False, mutate_prefs=True)
                else:
                    first_src = self.app(self.base / f's1-{order}', 'good', failure=False, mutate_prefs=True,
                                         enter_signal=entered, wait_release=release)
                    second_src = self.app(self.base / f's2-{order}', 'bad', failure=True, mutate_prefs=True)

                with ThreadPoolExecutor(max_workers=2) as pool:
                    f1 = pool.submit(self.invoke, first_src, f'r1-{order}')
                    deadline = time.time() + 10
                    while not entered.exists() and time.time() < deadline:
                        time.sleep(0.02)
                    self.assertTrue(entered.exists(), 'First installer did not enter locked repair section')
                    # Launch second installer while first holds the OS flock; then release first.
                    f2 = pool.submit(self.invoke, second_src, f'r2-{order}')
                    time.sleep(0.15)
                    release.write_text('go')
                    r1, r2 = f1.result(), f2.result()

                if order == 'fail-then-good':
                    self.assertEqual(r1.returncode, 42, r1.stderr)
                    self.assertEqual(r2.returncode, 0, r2.stderr)
                else:
                    self.assertEqual(r1.returncode, 0, r1.stderr)
                    self.assertEqual(r2.returncode, 42, r2.stderr)

                # In BOTH orderings, the ONLY successful install ('good') MUST win (never reverted to 'initial'!).
                self.assertTrue(target.is_dir())
                self.assertFalse((target / 'FluxMarkdown.app').exists())
                self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'good')
                prefs = plistlib.loads(self.prefs_file.read_bytes())
                self.assertEqual(prefs['displayOrder'], ['com.xykong.Markdown.QuickLook', 'com.other.QuickLook'])
                self.assertIs(prefs['userHasOrdered'], True)
                self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_killed_installer_and_legacy_empty_lock_dir_do_not_block_next_install(self):
        # 1. Pre-existing legacy empty .flux-install.lock dir from older installer must not wedge new installs.
        (self.apps / '.flux-install.lock').mkdir()
        # 2. SIGKILL an active installer while holding the OS flock; kernel must release it immediately.
        entered = self.base / 'kill-entered'
        never_release = self.base / 'never-release'
        hanging_src = self.app(self.base / 'src-hang', 'hang', enter_signal=entered, wait_release=never_release)
        env = dict(
            os.environ,
            FLUX_TEST_RECEIPT=str(self.base / 'receipt-kill'),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
        proc = subprocess.Popen(
            ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(hanging_src), '--appdir', str(self.apps)],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True
        )
        try:
            deadline = time.time() + 10
            while not entered.exists() and time.time() < deadline:
                time.sleep(0.02)
            self.assertTrue(entered.exists())
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait(timeout=5)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()

        good_src = self.app(self.base / 'src-after-kill', 'recovered')
        res = self.invoke(good_src, extra_env={'FLUX_INSTALL_LOCK_TIMEOUT': '3'})
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'recovered')

    def test_failed_fresh_install_leaves_no_application(self):
        source = self.app(self.base / 'source', 'new', True)
        res = self.invoke(source)
        self.assertEqual(res.returncode, 42)
        self.assertFalse((self.apps / 'FluxMarkdown.app').exists())
        self.assertIn('incomplete installation removed', res.stderr)
        self.assertNotIn('previous application restored', res.stderr)

    def test_invalid_source_cannot_replace_existing_application(self):
        self.app(self.apps, 'old')
        self.assertNotEqual(self.invoke(self.base / 'missing.app').returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')


if __name__ == '__main__':
    unittest.main()
