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
            '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.other.QuickLook || exit 71\n'
            '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true || exit 72\n'
            'MID_ORDER=$("$FLUX_DEFAULTS_BIN" export com.apple.preferences.extensions.QuickLook - | /usr/bin/python3 -c "import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); print(d.get(\'displayOrder\'), d.get(\'userHasOrdered\'))") || exit 73\n'
            if mutate_prefs else 'MID_ORDER="none"\n'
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
            'printf \'%s\\nMID=%s\\n\' "$*" "$MID_ORDER" > "$FLUX_TEST_RECEIPT"\n'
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
        # Must fail specifically at repair exit 42 with a written repair receipt proving repair ran & mutated BOTH keys (P3-02)!
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        receipt = (self.base / 'receipt').read_text()
        self.assertIn('--repair-quicklook', receipt)
        self.assertIn("MID=['com.xykong.Markdown.QuickLook', 'com.other.QuickLook'] True", receipt)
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
        # Block and record any system integration tool calls (qlmanage, open, duti, swift) (P3-03).
        blocked_dir = self.base / 'blocked-tools'
        blocked_dir.mkdir()
        blocked_log = self.base / 'blocked-calls.log'
        for tool in ('qlmanage', 'open', 'duti', 'swift'):
            stub = blocked_dir / tool
            stub.write_text(f'#!/bin/bash\nprintf "%s\\n" "{tool}" >> "{blocked_log}"\nexit 99\n')
            stub.chmod(0o755)
        env = dict(
            os.environ,
            PATH=f'{blocked_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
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
        self.assertFalse(self.fail_first_export_flag.exists(), 'One-shot snapshot failure flag must have been consumed')
        self.assertIn('Failed to snapshot Quick Look preferences', res.stderr)
        self.assertFalse(blocked_log.exists(), 'No system integration commands may run after snapshot failure')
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

                contention = self.base / f'contended-{order}'
                with ThreadPoolExecutor(max_workers=2) as pool:
                    f1 = pool.submit(self.invoke, first_src, f'r1-{order}')
                    deadline = time.time() + 10
                    while not entered.exists() and time.time() < deadline:
                        time.sleep(0.02)
                    self.assertTrue(entered.exists(), 'First installer did not enter locked repair section')
                    # Launch second installer and wait deterministically for it to observe lock contention (P3-06).
                    f2 = pool.submit(self.invoke, second_src, f'r2-{order}', {'FLUX_LOCK_CONTENTION_FILE': str(contention)})
                    c_deadline = time.time() + 10
                    try:
                        while not contention.exists() and time.time() < c_deadline:
                            time.sleep(0.02)
                        self.assertTrue(contention.exists(), 'Second installer did not observe lock contention before release')
                    finally:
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

    # MARK: - P1-01: SIGTERM at swap / placement / preference boundaries restores old app instead of deleting backup

    def test_sigterm_at_all_three_boundaries_restores_previous_app_for_both_installers(self):
        for installer in ('vendor', 'dev'):
            for boundary in ('after-move-old', 'after-place-new', 'during-prefs'):
                with self.subTest(installer=installer, boundary=boundary):
                    target = self.apps / 'FluxMarkdown.app'
                    if target.exists():
                        subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                    self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                    self.prefs_file.write_bytes(plistlib.dumps({
                        'unrelatedSetting': 'preserve-me',
                        'displayOrder': ['com.other.QuickLook'],
                        'userHasOrdered': False,
                    }))

                    sig_dir = self.base / f'sig-{installer}-{boundary}'
                    sig_dir.mkdir(exist_ok=True)
                    # Wrap `mv` to send SIGTERM to its parent shell right after the target boundary move!
                    if boundary in ('after-move-old', 'after-place-new'):
                        mv_shim = sig_dir / 'mv'
                        match_pattern = 'previous.app' if boundary == 'after-move-old' else '/FluxMarkdown.app'
                        fired_flag = sig_dir / 'fired'
                        mv_shim.write_text(
                            f'#!/bin/bash\n'
                            f'/bin/mv "$@"\n'
                            f'rc=$?\n'
                            f'if [ "$rc" -eq 0 ] && [ ! -f "{fired_flag}" ] && printf "%s" "$2" | grep -Fq "{match_pattern}"; then\n'
                            f'  touch "{fired_flag}"\n'
                            f'  kill -TERM "$PPID"\n'
                            f'fi\n'
                            f'exit "$rc"\n'
                        )
                        mv_shim.chmod(0o755)

                    # Stubs for dev installer system tools so no live host integration runs.
                    for tool in ('qlmanage', 'open', 'duti'):
                        t = sig_dir / tool
                        t.write_text('#!/bin/bash\nexit 0\n')
                        t.chmod(0o755)

                    # For during-prefs boundary, send SIGTERM to parent/grandparent right after writing displayOrder.
                    defaults_used = self.defaults_shim
                    if boundary == 'during-prefs':
                        term_defaults = sig_dir / 'defaults'
                        fired_flag = sig_dir / 'fired-prefs'
                        pid_file = sig_dir / 'installer.pid'
                        term_defaults.write_text(
                            f'#!/usr/bin/env python3\n'
                            f'import os, pathlib, signal, subprocess, sys\n'
                            f'res = subprocess.run([{str(self.defaults_shim)!r}] + sys.argv[1:])\n'
                            f'fired = pathlib.Path({str(fired_flag)!r})\n'
                            f'if res.returncode == 0 and len(sys.argv) > 3 and sys.argv[1] == "write" and sys.argv[3] == "displayOrder" and not fired.exists():\n'
                            f'    fired.write_text("1")\n'
                            f'    os.kill(int(pathlib.Path({str(pid_file)!r}).read_text().strip()), signal.SIGTERM)\n'
                            f'sys.exit(res.returncode)\n'
                        )
                        term_defaults.chmod(0o755)
                        defaults_used = term_defaults

                    src = self.app(
                        self.base / f'src-{installer}-{boundary}',
                        'new',
                        mutate_prefs=True,
                        with_nested_bundle=(installer == 'dev'),
                    )
                    env = dict(
                        os.environ,
                        PATH=f'{sig_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
                        FLUX_TEST_RECEIPT=str(sig_dir / 'receipt'),
                        FLUX_INSTALL_APPDIR=str(self.apps),
                        FLUX_DEFAULTS_BIN=str(defaults_used),
                        FLUX_LSREGISTER_BIN=str(self.noop_shim),
                        FLUX_PLUGINKIT_BIN=str(self.noop_shim),
                    )
                    cmd = (
                        ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(self.apps)]
                        if installer == 'vendor'
                        else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    )
                    proc = subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    if boundary == 'during-prefs':
                        (sig_dir / 'installer.pid').write_text(str(proc.pid))
                    out, err = proc.communicate(timeout=15)
                    self.assertNotEqual(proc.returncode, 0, f'{installer}/{boundary} unexpectedly returned 0: {out}{err}')
                    self.assertTrue(target.is_dir(), f'{installer}/{boundary} deleted target without restoring old app! stderr={err}')
                    self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'old', f'{installer}/{boundary} did not restore old app')
                    prefs = plistlib.loads(self.prefs_file.read_bytes())
                    self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
                    self.assertIs(prefs['userHasOrdered'], False)

    # MARK: - P2-01: Dev installer partial Quick Look write failure rolls back immediately

    def test_dev_installer_rolls_back_partial_ql_preference_write(self):
        self.app(self.apps, 'old', with_nested_bundle=True)
        src = self.app(self.base / 'dev-partial-src', 'new', with_nested_bundle=True)
        tool_dir = self.base / 'dev-partial-tools'
        tool_dir.mkdir()
        for tool in ('qlmanage', 'open', 'duti'):
            s = tool_dir / tool
            s.write_text('#!/bin/bash\nexit 0\n')
            s.chmod(0o755)
        # Fail ONLY the write of userHasOrdered=true with exit 17 after displayOrder succeeds!
        fail_flag = tool_dir / 'fail-user-ordered'
        fail_flag.write_text('1')
        partial_defaults = tool_dir / 'defaults'
        partial_defaults.write_text(
            f'#!/usr/bin/env python3\n'
            f'import pathlib, subprocess, sys\n'
            f'ff = pathlib.Path({str(fail_flag)!r})\n'
            f'if len(sys.argv) > 5 and sys.argv[1] == "write" and sys.argv[3] == "userHasOrdered" and sys.argv[5] == "true" and ff.exists():\n'
            f'    ff.unlink()\n'
            f'    sys.stderr.write("Simulated partial userHasOrdered write error\\n")\n'
            f'    sys.exit(17)\n'
            f'res = subprocess.run([{str(self.defaults_shim)!r}] + sys.argv[1:])\n'
            f'sys.exit(res.returncode)\n'
        )
        partial_defaults.chmod(0o755)
        env = dict(
            os.environ,
            PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
            FLUX_INSTALL_APPDIR=str(self.apps),
            FLUX_DEFAULTS_BIN=str(partial_defaults),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
        res = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
            cwd=ROOT, env=env, capture_output=True, text=True
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('could not be confirmed', res.stdout)
        # displayOrder MUST be restored back to ['com.other.QuickLook'] (not left half-written)!
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False)

    # MARK: - P2-02: Lossy Quick Look preference types rejected before modifying app or preferences

    def test_both_installers_reject_non_lossless_ql_preference_types_before_swapping(self):
        bad_payloads = [
            ('string-order', {'displayOrder': 'legacy', 'userHasOrdered': False}),
            ('mixed-array', {'displayOrder': ['other', 17], 'userHasOrdered': False}),
            ('int-bool', {'displayOrder': ['other'], 'userHasOrdered': 1}),
        ]
        for label, payload in bad_payloads:
            for installer in ('vendor', 'dev'):
                with self.subTest(label=label, installer=installer):
                    target = self.apps / 'FluxMarkdown.app'
                    if target.exists():
                        subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                    self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                    self.prefs_file.write_bytes(plistlib.dumps(payload))
                    src = self.app(self.base / f'lossy-{label}-{installer}', 'new', failure=True, mutate_prefs=True, with_nested_bundle=(installer == 'dev'))
                    if installer == 'vendor':
                        res = self.invoke(src, f'receipt-{label}')
                    else:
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
                    self.assertNotEqual(res.returncode, 0, f'{installer}/{label} must reject non-lossless snapshot')
                    self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'old')
                    self.assertEqual(plistlib.loads(self.prefs_file.read_bytes()), payload, f'{installer}/{label} clobbered original prefs')

    # MARK: - P3-01: Lock timeout prints visible error message on stderr (not silenced by exec 9>&- 2>/dev/null)

    def test_lock_timeout_prints_visible_error_to_stderr(self):
        import fcntl
        lock_path = self.apps / '.flux-install.flock'
        with open(lock_path, 'a+') as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                src = self.app(self.base / 'lock-timeout-src', 'new')
                res = self.invoke(src, extra_env={'FLUX_INSTALL_LOCK_TIMEOUT': '0'})
                self.assertNotEqual(res.returncode, 0)
                self.assertIn('Timed out waiting for concurrent FluxMarkdown installer lock', res.stderr)
            finally:
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)


if __name__ == '__main__':
    unittest.main()
