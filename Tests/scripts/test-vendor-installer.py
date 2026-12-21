#!/usr/bin/env python3
"""Transaction, concurrency, and scoped preference rollback tests using isolated shims (never touches user prefs)."""
from concurrent.futures import ThreadPoolExecutor
import os
import pathlib
import plistlib
import subprocess
import tempfile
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
        self.prefs_file = self.base / 'ql-prefs.plist'
        self.prefs_file.write_bytes(plistlib.dumps({
            'unrelatedSetting': 'preserve-me',
            'displayOrder': ['com.other.QuickLook'],
            'userHasOrdered': True,
        }))
        self.shims = self.base / 'shims'
        self.shims.mkdir()

        self.defaults_shim = self.shims / 'defaults'
        self.defaults_shim.write_text(f'''#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(self.prefs_file)!r})
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "export":
    out = sys.argv[3]
    if not store.exists():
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

    def app(self, parent, marker, failure=False, mutate_prefs=False, delay=0.0):
        app = parent / 'FluxMarkdown.app'
        contents = app / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        (contents / 'Resources').mkdir()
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
        sleep_cmd = f'sleep {delay}\n' if delay > 0 else ''
        binary.write_text(
            '#!/bin/bash\n'
            'case "$1" in\n'
            '--default-md-state) printf \'%s\' \'{"net.daringfireball.markdown":"com.example.Editor"}\';;\n'
            '--repair-quicklook)\n'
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

    def invoke(self, source, receipt_name='receipt'):
        env = dict(
            os.environ,
            FLUX_TEST_RECEIPT=str(self.base / receipt_name),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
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
        self.assertNotEqual(self.invoke(source).returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertEqual(prefs['userHasOrdered'], True)
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_fresh_domain_rollback_deletes_newly_added_keys_and_preserves_other_keys(self):
        self.prefs_file.write_bytes(plistlib.dumps({'unrelatedSetting': 'fresh-keep'}))
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse((self.apps / 'FluxMarkdown.app').exists())
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertNotIn('displayOrder', prefs)
        self.assertNotIn('userHasOrdered', prefs)
        self.assertEqual(prefs['unrelatedSetting'], 'fresh-keep')

    def test_concurrent_installers_serialize_without_deleting_successful_install(self):
        self.app(self.apps, 'initial')
        failing_src = self.app(self.base / 'src-fail', 'bad', failure=True, delay=0.4)
        good_src = self.app(self.base / 'src-good', 'good', failure=False, delay=0.2)
        with ThreadPoolExecutor(max_workers=2) as pool:
            f1 = pool.submit(self.invoke, failing_src, 'r1')
            f2 = pool.submit(self.invoke, good_src, 'r2')
            r1, r2 = f1.result(), f2.result()
        self.assertNotEqual(r1.returncode, 0)
        self.assertEqual(r2.returncode, 0, r2.stderr)
        # Target app MUST remain valid (never deleted or nested!) and reflect the successful install or cleanly restored previous.
        target = self.apps / 'FluxMarkdown.app'
        self.assertTrue(target.is_dir())
        self.assertFalse((target / 'FluxMarkdown.app').exists(), 'App bundle must never be nested inside another bundle')
        self.assertIn((target / 'Contents/Resources/marker').read_text(), ('good', 'initial'))

    def test_failed_fresh_install_leaves_no_application(self):
        source = self.app(self.base / 'source', 'new', True)
        res = self.invoke(source)
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse((self.apps / 'FluxMarkdown.app').exists())
        self.assertIn('incomplete installation removed', res.stderr)
        self.assertNotIn('previous application restored', res.stderr)

    def test_invalid_source_cannot_replace_existing_application(self):
        self.app(self.apps, 'old')
        self.assertNotEqual(self.invoke(self.base / 'missing.app').returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')


if __name__ == '__main__':
    unittest.main()
