#!/usr/bin/env python3
"""Comprehensive regression tests for Round 15 build, release, installer, diagnostic, and Issue 64 hardening (B15-01..B15-50)."""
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
import threading
import time
import types
import unittest
import xml.etree.ElementTree as ET

import atexit
import shutil

ROOT = Path(__file__).resolve().parents[2]
_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r15-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R15 = create_suite_ql_isolation_dir('flux-r15-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    # B28-61: Strip ALL inherited FLUX_QL_USER_* vars and bind paired temp lock + state + unresolved files!
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_') and k != 'GH_REPO' and not k.startswith('FLUX_QL_USER_')}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R15)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str, check: bool = True) -> str:
    res = subprocess.run(
        ['git', *args],
        cwd=cwd,
        env=clean_git_env(),
        capture_output=True,
        text=True,
        check=check,
    )
    return res.stdout.strip()


def make_disposable_app(
    app_path: Path,
    *,
    marker: str = 'v1',
    version: str = '1.2.3',
    build: str = '3',
    with_nested: bool = True,
    exe_body: str | None = None,
) -> Path:
    contents = app_path / 'Contents'
    (contents / 'MacOS').mkdir(parents=True, exist_ok=True)
    (contents / 'Resources').mkdir(parents=True, exist_ok=True)
    if with_nested:
        appex = contents / 'PlugIns/MarkdownPreview.appex'
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        for sub, exe_name, bid in (
            (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher'),
            (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook'),
        ):
            (sub / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
            (sub / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': bid,
                'CFBundleExecutable': exe_name,
                'CFBundlePackageType': 'XPC!',
                'CFBundleShortVersionString': version,
                'CFBundleVersion': build,
            }))
            sub_exe = sub / 'Contents/MacOS' / exe_name
            sub_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            sub_exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
    }))
    (contents / 'Resources/marker').write_text(marker, encoding='utf-8')
    exe = contents / 'MacOS/FluxMarkdown'
    exe.write_text(
        exe_body or (
            '#!/bin/bash\n'
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "$1" = "--repair-quicklook" ]; then exit 0; fi\n'
            'if [ "$1" = "--register-only" ] && [ "$#" -eq 1 ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
            '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
            '  exit 0\n'
            'fi\n'
            'exit 2\n'
        ),
        encoding='utf-8',
    )
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_defaults_shim(path: Path, store: Path, log_path: Path | None = None) -> Path:
    log_code = f'open({str(log_path)!r}, "a", encoding="utf-8").write(" ".join(sys.argv[1:]) + "\\n")\n' if log_path else ''
    path.write_text(
        f'#!/usr/bin/env python3\n'
        f'import pathlib, plistlib, sys\n'
        f'store = pathlib.Path({str(store)!r})\n'
        f'{log_code}'
        f'cmd = sys.argv[1]\n'
        f'if cmd == "domains":\n'
        f'    print("com.apple.preferences.extensions.QuickLook" if store.exists() else "")\n'
        f'elif cmd == "export":\n'
        f'    if not store.exists():\n'
        f'        sys.stderr.write("Domain does not exist\\n"); sys.exit(1)\n'
        f'    data = store.read_bytes()\n'
        f'    if sys.argv[3] == "-": sys.stdout.buffer.write(data)\n'
        f'    else: pathlib.Path(sys.argv[3]).write_bytes(data)\n'
        f'elif cmd == "write":\n'
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    key, kind = sys.argv[3], sys.argv[4]\n'
        f'    d[key] = sys.argv[5:] if kind == "-array" else (sys.argv[5].lower() in ("true", "1", "yes"))\n'
        f'    store.write_bytes(plistlib.dumps(d))\n'
        f'elif cmd == "delete":\n'
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    d.pop(sys.argv[3], None)\n'
        f'    store.write_bytes(plistlib.dumps(d))\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


def make_strict_open_shim(path: Path, expected_app: Path) -> Path:
    canonical_expected_app = expected_app.parent.resolve() / expected_app.name
    path.write_text(
        '#!/bin/bash\n'
        'set -euo pipefail\n'
        'saw_W=0; saw_n=0; saw_g=0; ack_file=""; env_kv=""; target_app=""; saw_args=0; forwarded=()\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  if [ "$saw_args" -eq 1 ]; then forwarded+=("$1"); shift; continue; fi\n'
        '  case "$1" in\n'
        '    -W) saw_W=1; shift ;; -n) saw_n=1; shift ;; -g) saw_g=1; shift ;;\n'
        '    -o|--stdout) ack_file="$2"; shift 2 ;; --env) env_kv="$2"; shift 2 ;;\n'
        '    --args) saw_args=1; shift ;; -*) exit 64 ;; *) target_app="$1"; shift ;;\n'
        '  esac\n'
        'done\n'
        f'[ "$saw_W" -eq 1 ] && [ "$saw_n" -eq 1 ] && [ "$saw_g" -eq 1 ] && [ "$saw_args" -eq 1 ] && [ -n "$ack_file" ] && [ "$target_app" = "{canonical_expected_app}" ]\n'
        'case "$env_kv" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) tok="${env_kv#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; *) exit 67 ;; esac\n'
        'FLUX_REGISTER_ONLY_ACK_TOKEN="$tok" "$target_app/Contents/MacOS/FluxMarkdown" "${forwarded[@]}" > "$ack_file"\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


class Round15ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B15-01: Interrupting swap helper after RENAME_SWAP reverses cleanly and preserves old app

    def test_b15_01_swap_exit_between_swap_and_rename_reverses_and_preserves_old_app(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b15-01-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-working', with_nested=(installer == 'dev'))
                old_stat = os.lstat(old_app)
                new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-interrupted', with_nested=(installer == 'dev'))
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
                noop = tmp / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)
                tools = tmp / 'tools'
                tools.mkdir()
                for t in ('qlmanage', 'duti'):
                    (tools / t).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                    (tools / t).chmod(0o755)
                make_strict_open_shim(tools / 'open', apps / 'FluxMarkdown.app')

                env = clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(noop),
                    FLUX_TEST_SWAP_EXIT_AFTER_SWAP='1',
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(new_src), '--appdir', str(apps)]
                    if installer == 'vendor'
                    else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)]
                )
                res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                self.assertNotEqual(res.returncode, 0, f'{installer}: interrupted swap must fail')
                self.assertIn('reversed swap', res.stderr)
                self.assertTrue((apps / 'FluxMarkdown.app').is_dir())
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'old-working')
                after_stat = os.lstat(apps / 'FluxMarkdown.app')
                self.assertEqual((after_stat.st_dev, after_stat.st_ino), (old_stat.st_dev, old_stat.st_ino),
                                 f'{installer}: original inode must be restored untouched at public path')

    # MARK: - B15-02 & B15-11: Crash during rollback persists rollback-phase TXN; foreign obstruction never unlinks TXN

    def test_b15_02_and_b15_11_rollback_crash_recovery_and_foreign_obstruction_retention(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b15-02-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-safe', with_nested=(installer == 'dev'))
                old_stat = os.lstat(old_app)
                fail_exe = (
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    'if [ "$1" = "--repair-quicklook" ]; then exit 42; fi\n'
                    'exit 2\n'
                )
                new_src = make_disposable_app(tmp / 'src-fail/FluxMarkdown.app', marker='new-fail', with_nested=(installer == 'dev'), exe_body=fail_exe)
                good_src = make_disposable_app(tmp / 'src-good/FluxMarkdown.app', marker='new-good', with_nested=(installer == 'dev'))
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
                noop = tmp / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)
                ext_path = apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
                pk_shim = tmp / 'pk'
                pk_shim.write_text(f'#!/bin/bash\nif [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {ext_path}"; fi\nexit 0\n', encoding='utf-8')
                pk_shim.chmod(0o755)
                tools = tmp / 'tools'
                tools.mkdir()
                for t in ('qlmanage', 'duti'):
                    (tools / t).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                    (tools / t).chmod(0o755)
                # Dev installer fails at open (exit 42) so fallback rollback runs and crashes right after isolation!
                (tools / 'open').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
                (tools / 'open').chmod(0o755)

                base_env = clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_shim),
                    FLUX_TEST_DISABLE_RENAME_SWAP='1',
                )
                cmd_fail = (
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(new_src), '--appdir', str(apps)]
                    if installer == 'vendor'
                    else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)]
                )
                r_crash = subprocess.run(
                    cmd_fail, cwd=ROOT,
                    env=dict(base_env, FLUX_TEST_EXIT_AFTER_ROLLBACK_ISOLATE='1'),
                    capture_output=True, text=True, timeout=25,
                )
                self.assertNotEqual(r_crash.returncode, 0)
                txn_file = apps / '.flux-install.txn.json'
                self.assertTrue(txn_file.is_file(), f'{installer}: rollback-phase TXN must persist across crash after isolation')
                rec = json.loads(txn_file.read_text(encoding='utf-8'))
                self.assertEqual(rec.get('phase'), 'rollback')
                self.assertFalse((apps / 'FluxMarkdown.app').exists(), 'Public app is momentarily absent after simulated crash')

                # B15-11: Place a foreign dangling symlink at FluxMarkdown.app -> retry MUST fail closed AND KEEP txn_file!
                os.symlink(str(tmp / 'dangling-foreign-target'), str(apps / 'FluxMarkdown.app'))
                make_strict_open_shim(tools / 'open', apps / 'FluxMarkdown.app')
                cmd_good = (
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(good_src), '--appdir', str(apps)]
                    if installer == 'vendor'
                    else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(good_src)]
                )
                r_foreign = subprocess.run(cmd_good, cwd=ROOT, env=base_env, capture_output=True, text=True, timeout=25)
                self.assertNotEqual(r_foreign.returncode, 0, f'{installer}: foreign obstruction must fail closed')
                self.assertTrue(txn_file.is_file(), f'{installer}: B15-11 txn_file MUST be retained when obstructed by foreign symlink')
                self.assertTrue(Path(rec['backup']).is_dir(), f'{installer}: hidden backup MUST remain intact')

                # Remove foreign obstruction and invoke reconcile via another failing run -> old-safe MUST recover!
                (apps / 'FluxMarkdown.app').unlink()
                # Force a subsequent failure BEFORE replacement by passing a missing source path after reconcile? No:
                # run with a valid install -> reconcile recovers old_app FIRST, then installs good_src!
                # Even better, run reconcile with a bad/missing bundle? Wait: reconcile runs BEFORE staging!
                # Use a valid run with good_src and verify recovery log appeared AND install succeeded cleanly!
                r_recover = subprocess.run(cmd_good, cwd=ROOT, env=base_env, capture_output=True, text=True, timeout=25)
                self.assertEqual(r_recover.returncode, 0, f'{installer}: recovery after removing obstruction failed: {r_recover.stderr}')
                self.assertIn('Recovered previous FluxMarkdown bundle', r_recover.stderr)
                self.assertFalse(txn_file.exists(), 'TXN should retire once recovered cleanly')
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'new-good')
                _ = old_stat

    # MARK: - B15-03: Supervisor publishes BOTH destination AND shared per-user ownership markers in all call sites

    def test_b15_03_supervisor_publishes_both_destination_and_shared_user_markers(self):
        with tempfile.TemporaryDirectory(prefix='flux-b15-03-') as d:
            tmp = Path(d)
            d_src = (ROOT / 'scripts/install.sh').read_text(encoding='utf-8')
            runner_slice = d_src[d_src.index("PERL_GROUP_SUPERVISOR='"):d_src.index('export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"')]
            runner_slice += 'export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"\n'

            dest_marker = tmp / 'dirA/.flux-install.unresolved-owner'
            dest_marker.parent.mkdir()
            user_marker = tmp / 'shared/ql-user.flock.unresolved-owner'
            user_marker.parent.mkdir()
            seen_both_file = tmp / 'seen-both.txt'

            # Verify Python `run_supervised_bytes` publishes BOTH markers BEFORE opening execution gate!
            py_check = (
                f'#!/bin/bash\nset -euo pipefail\n{runner_slice}\n'
                f'export FLUX_QL_USER_UNRESOLVED_FILE="{user_marker}"\n'
                f'python3 - <<\'PY\'\n'
                f'import os\n'
                f'exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())\n'
                f'cmd = ["/bin/bash", "-c", "test -f \\"{dest_marker}\\" && test -f \\"{user_marker}\\" && echo BOTH_PRESENT > \\"{seen_both_file}\\""]\n'
                f'rc, _, _ = run_supervised_bytes(cmd, 5.0, "{dest_marker}", "{user_marker}")\n'
                f'assert rc == 0, f"expected rc 0, got {{rc}}"\n'
                f'PY\n'
            )
            r = subprocess.run(['/bin/bash', '-c', py_check], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(seen_both_file.read_text(encoding='utf-8').strip(), 'BOTH_PRESENT',
                             'B15-03: Both destination and shared user markers MUST exist BEFORE child exec gate opens')
            self.assertFalse(dest_marker.exists(), 'Destination marker must retire on confirmed quiescence')
            self.assertFalse(user_marker.exists(), 'Shared user marker must retire on confirmed quiescence')

            # Cross-directory retry blocked when shared user marker points to an active process group (even with different destination dirB)!
            sleeper = subprocess.Popen(['/bin/sleep', '30'], start_new_session=True)
            try:
                user_marker.write_text(f'{sleeper.pid}\n', encoding='utf-8')
                apps_b = tmp / 'dirB'
                apps_b.mkdir()
                src_b = make_disposable_app(tmp / 'srcB/FluxMarkdown.app', marker='b', with_nested=False)
                r_blocked = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_b), '--appdir', str(apps_b)],
                    env=clean_git_env(
                        FLUX_QL_USER_LOCK_FILE=str(tmp / 'shared/ql-user.flock'),
                        FLUX_INSTALL_LOCK_TIMEOUT='0.2',
                    ),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_blocked.returncode, 0, 'Second directory must refuse while shared user marker is active')
                self.assertIn('ownership marker', r_blocked.stderr.lower())
            finally:
                try:
                    os.killpg(sleeper.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                sleeper.wait(timeout=5)

    # MARK: - B15-04: Contradictory preference journal (hasPre*=false with non-null pre*) rejected before any delete

    def test_b15_04_contradictory_preference_journal_rejected_before_mutation(self):
        contradictory_cases = [
            (
                'order-contradiction',
                {
                    'wroteDisplayOrder': True, 'writtenDisplayOrder': ['com.xykong.Markdown.QuickLook', 'com.other'],
                    'hasPreDisplayOrder': False, 'preDisplayOrder': ['com.other'],
                    'wroteUserHasOrdered': False, 'hasPreUserHasOrdered': False, 'preUserHasOrdered': None,
                },
            ),
            (
                'flag-contradiction',
                {
                    'wroteDisplayOrder': False, 'hasPreDisplayOrder': False, 'preDisplayOrder': None,
                    'wroteUserHasOrdered': True, 'writtenUserHasOrdered': True,
                    'hasPreUserHasOrdered': False, 'preUserHasOrdered': False,
                },
            ),
        ]
        for case_name, ledger in contradictory_cases:
            for installer in ('vendor', 'dev'):
                with self.subTest(installer=installer, case=case_name), tempfile.TemporaryDirectory(prefix=f'flux-b15-04-{installer}-') as d:
                    tmp = Path(d)
                    prefs = tmp / 'prefs.plist'
                    prefs.write_bytes(plistlib.dumps({
                        'displayOrder': ['com.xykong.Markdown.QuickLook', 'com.other'],
                        'userHasOrdered': True,
                    }))
                    cmd_log = tmp / 'defaults.log'
                    defaults_shim = make_defaults_shim(tmp / 'defaults', prefs, log_path=cmd_log)
                    ledger_file = tmp / 'ledger.json'
                    ledger_file.write_text(json.dumps(ledger), encoding='utf-8')
                    if installer == 'dev':
                        src = (ROOT / 'scripts/install.sh').read_text(encoding='utf-8')
                        runner_slice = src[src.index("PERL_GROUP_SUPERVISOR='"):src.index('export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"')]
                        runner_slice += 'export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"\n'
                        fn = src[src.index('restore_ql_keys() {'):src.index('on_signal() {')]
                        snap = tmp / 'snap.json'
                        snap.write_text(json.dumps({'state': 'ok', 'hasDisplayOrder': True, 'displayOrder': ['com.other'], 'hasUserHasOrdered': True, 'userHasOrdered': False}), encoding='utf-8')
                        r = subprocess.run(
                            ['/bin/bash', '-c', f'set -u; DEFAULTS_BIN="{defaults_shim}"; CMD_TIMEOUT=5; LOCK_UNRESOLVED_FILE="{tmp}/u"; QL_USER_UNRESOLVED_FILE="{tmp}/uu"; UNRESOLVED_CHILD_OWNERSHIP=false; KEEP_STAGE_ON_EXIT=false\n{runner_slice}\n{fn}\nrestore_ql_keys "{snap}" "{ledger_file}"'],
                            capture_output=True, text=True, timeout=15,
                        )
                    else:
                        src = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
                        sup = src[src.index("PERL_GROUP_SUPERVISOR='"):src.index('run_bounded_cmd_streams() {')]
                        fn = src[src.index('restore_ql_keys_if_changed() {'):src.index('on_signal() {')]
                        work = tmp / 'work'
                        work.mkdir()
                        shutil.copy2(ledger_file, work / 'ql-changes.json')
                        r = subprocess.run(
                            ['/bin/bash', '-c', f'set -u; work="{work}"; defaults_bin="{defaults_shim}"; ql_domain="com.apple.preferences.extensions.QuickLook"; ql_snapshot_state="ok"; lock_unresolved_file="{tmp}/u"; ql_user_unresolved_file="{tmp}/uu"; unresolved_child_ownership=false; keep_work_on_exit=false\n{sup}\n{fn}\nrestore_ql_keys_if_changed'],
                            capture_output=True, text=True, timeout=15,
                        )
                    self.assertNotEqual(r.returncode, 0, f'{installer}/{case_name}: contradictory journal MUST be rejected')
                    self.assertIn('Contradictory', r.stderr)
                    log_text = cmd_log.read_text(encoding='utf-8') if cmd_log.exists() else ''
                    self.assertNotIn('delete ', log_text, f'{installer}/{case_name}: MUST NOT invoke defaults delete on contradictory journal')
                    self.assertNotIn('write ', log_text, f'{installer}/{case_name}: MUST NOT invoke defaults write on contradictory journal')

    # MARK: - B15-05: Release bump renders from pinned BASE_COMMIT blob & preserves concurrent edits

    def test_b15_05_release_bump_exchange_preserves_concurrent_edit(self):
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        self.assertIn('git show "${BASE_COMMIT}:CHANGELOG.md"', rel_src)
        s = rel_src.index("<<'PY_EXCHANGE_BUMP'\n") + len("<<'PY_EXCHANGE_BUMP'\n")
        e = rel_src.index('\nPY_EXCHANGE_BUMP', s)
        py_exchange = rel_src[s:e]

        with tempfile.TemporaryDirectory(prefix='flux-b15-05-') as d:
            repo = Path(d) / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / '.version').write_text('1.2.1\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('## [Unreleased]\n\n- Old item\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'base')
            base_oid = git_run(repo, 'rev-parse', 'HEAD')
            exp_ver_sha = hashlib.sha256((repo / '.version').read_bytes()).hexdigest()
            exp_cl_sha = hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest()
            temp_cl = repo / 'temp-cl.md'
            temp_cl.write_text('## [Unreleased]\n\n## [1.3.2] - 2026-12-23\n\n- Old item\n', encoding='utf-8')

            # Save a concurrent edit to CHANGELOG.md AFTER preflight!
            user_edit = '## [Unreleased]\n\n- Old item\n- Uncommitted user note\n'
            (repo / 'CHANGELOG.md').write_text(user_edit, encoding='utf-8')
            r = subprocess.run(
                [sys.executable, '-c', py_exchange, base_oid, str(repo / '.version'), str(repo / 'CHANGELOG.md'), '1.3.2', str(temp_cl), exp_ver_sha, exp_cl_sha],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0, 'Concurrent CHANGELOG edit must abort bump exchange')
            self.assertEqual((repo / 'CHANGELOG.md').read_text(encoding='utf-8'), user_edit, 'User CHANGELOG edit must survive untouched')
            self.assertEqual((repo / '.version').read_text(encoding='utf-8'), '1.2.1\n', '.version must stay untouched')

    # MARK: - B15-06 & B15-17: MacPorts concurrent Portfile edit during copy AND incomplete versioned manifest

    def test_b15_06_and_b15_17_macports_concurrent_edit_and_incomplete_manifest(self):
        with tempfile.TemporaryDirectory(prefix='flux-b15-06-17-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            for name in ('create_macports_tarball.sh', 'release-manifest.py'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
                (repo / 'scripts' / name).chmod(0o755)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'web-renderer').mkdir()
            (repo / 'web-renderer/package.json').write_text('{"name":"t","version":"1.0.0"}\n', encoding='utf-8')
            (repo / 'web-renderer/package-lock.json').write_text('{"lockfileVersion":3}\n', encoding='utf-8')
            (repo / 'project.yml').write_text('name: FluxMarkdown\n', encoding='utf-8')
            (repo / 'Sources/Markdown').mkdir(parents=True)
            (repo / 'Sources/Markdown/UpdateDelegate.swift').write_text('import Cocoa\n', encoding='utf-8')
            (repo / 'Sources/Markdown/MarkdownApp.swift').write_text('import SwiftUI\n', encoding='utf-8')
            (repo / 'macports').mkdir()
            orig_pf = (
                'PortSystem          1.0\n'
                'github.setup        xykong flux-markdown 1.2.2 v\n'
                'macosx_deployment_target 12.0\n'
                'checksums           rmd160  ' + ('0' * 40) + ' \\\n'
                '                    sha256  ' + ('0' * 64) + ' \\\n'
                '                    size    100\n'
            )
            (repo / 'macports/Portfile').write_text(orig_pf, encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'release prep')
            tag_oid = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_oid)

            tools = tmp / 'tools'
            tools.mkdir()
            (tools / 'npm').write_text('#!/bin/bash\nif [ "$1" = "run" ] && [ "$2" = "build" ]; then mkdir -p dist; echo ok > dist/index.html; fi\nexit 0\n', encoding='utf-8')
            (tools / 'npm').chmod(0o755)
            (tools / 'xcodegen').write_text('#!/bin/bash\nmkdir -p FluxMarkdown.xcodeproj\nexit 0\n', encoding='utf-8')
            (tools / 'xcodegen').chmod(0o755)

            # 1. B15-06: Pause right after large tarball staging, save concurrent edit to Portfile -> MUST abort & preserve edit!
            ready_f = tmp / 'mp.ready'
            release_f = tmp / 'mp.release'
            env_pause = clean_git_env(
                PATH=f'{tools}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                FLUX_TEST_MACPORTS_READY_FILE=str(ready_f),
                FLUX_TEST_MACPORTS_RELEASE_FILE=str(release_f),
            )
            proc = subprocess.Popen(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3', '--commit', tag_oid],
                cwd=repo, env=env_pause, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not ready_f.exists() and proc.poll() is None:
                    time.sleep(0.02)
                if not ready_f.exists():
                    out_fail, err_fail = proc.communicate(timeout=5)
                    self.fail(f'MacPorts exporter never reached post-copy pause hook (rc={proc.returncode}):\n{out_fail}\n{err_fail}')
                edited_pf = orig_pf.replace('12.0', '15.0')
                (repo / 'macports/Portfile').write_text(edited_pf, encoding='utf-8')
                release_f.write_text('go\n', encoding='utf-8')
                out, err = proc.communicate(timeout=15)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
            self.assertNotEqual(proc.returncode, 0, f'Concurrent Portfile edit during copy must fail: {out}\n{err}')
            self.assertEqual((repo / 'macports/Portfile').read_text(encoding='utf-8'), edited_pf,
                             'B15-06: Concurrent Portfile edit MUST NOT be overwritten!')
            self.assertFalse((repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').exists())

            # 2. B15-17: Versioned manifest missing tarball key (or conflicting version) MUST refuse overwriting existing tarball!
            git_run(repo, 'checkout', '--', 'macports/Portfile')
            art = repo / 'build/artifacts'
            art.mkdir(parents=True, exist_ok=True)
            existing_tar = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
            existing_tar.write_bytes(b'ORIGINAL_FROZEN_TARBALL')
            mf_path = art / 'release-manifest-v1.2.3.json'
            for bad_label, bad_mf in (
                ('missing-tarball-key', {'version': '1.2.3', 'sha256': {'build/artifacts/v1.2.3/FluxMarkdown.dmg': 'a' * 64}}),
                ('conflicting-version', {'version': '9.9.9', 'sha256': {}}),
            ):
                mf_path.write_text(json.dumps(bad_mf), encoding='utf-8')
                r_mf = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3', '--commit', tag_oid],
                    cwd=repo, env=clean_git_env(PATH=f'{tools}:{os.environ.get("PATH", "/usr/bin:/bin")}'),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_mf.returncode, 0, f'B15-17 ({bad_label}): must fail closed')
                self.assertEqual(existing_tar.read_bytes(), b'ORIGINAL_FROZEN_TARBALL',
                                 f'B15-17 ({bad_label}): existing tarball must remain untouched')

    # MARK: - B15-07: Homebrew update refuses concurrent edit to tap cask or official draft saved during fetch

    def test_b15_07_homebrew_update_refuses_concurrent_edit_during_fetch(self):
        hb_src = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        s = hb_src.index("<<'PY_CASK'\n") + len("<<'PY_CASK'\n")
        e = hb_src.index('\nPY_CASK', s)
        py_cask = hb_src[s:e]

        with tempfile.TemporaryDirectory(prefix='flux-b15-07-') as d:
            tmp = Path(d)
            tap = tmp / 'homebrew-tap'
            (tap / 'Casks').mkdir(parents=True)
            (tap / 'Drafts').mkdir(parents=True)
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 'test@example.com')
            git_run(tap, 'config', 'user.name', 'Test')
            orig_tap = (ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in').read_text(encoding='utf-8').replace('@VERSION@', '1.2.2').replace('@SHA256@', '1' * 64)
            orig_off = (
                'cask "flux-markdown" do\n'
                '  version "1.2.2"\n'
                '  sha256 "' + ('1' * 64) + '"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  name "FluxMarkdown"\n'
                '  desc "Markdown previews"\n'
                '  homepage "https://github.com/xykong/flux-markdown"\n'
                '  app "FluxMarkdown.app"\n'
                'end\n'
            )
            (tap / 'Casks/flux-markdown.rb').write_text(orig_tap, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(orig_off, encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'base')
            head = git_run(tap, 'rev-parse', 'HEAD')
            pre_tap_sha = hashlib.sha256((tap / 'Casks/flux-markdown.rb').read_bytes()).hexdigest()
            pre_off_sha = hashlib.sha256((tap / 'Drafts/flux-markdown-official.rb').read_bytes()).hexdigest()
            off_snap = tmp / 'off-snap.rb'
            shutil.copy2(tap / 'Drafts/flux-markdown-official.rb', off_snap)
            digests = tmp / 'digests.env'

            # Simulate an unrelated concurrent edit to official draft saved during `git fetch`!
            edited_off = orig_off.replace('Markdown previews', 'Edited during fetch')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(edited_off, encoding='utf-8')
            r = subprocess.run(
                [
                    sys.executable, '-c', py_cask,
                    '1.2.3', '2' * 64,
                    str(tap / 'Casks/flux-markdown.rb'), str(tap / 'Drafts/flux-markdown-official.rb'),
                    str(digests), '1', head, head, str(tap), head,
                    pre_tap_sha, pre_off_sha, str(off_snap), '0', '0', 'Casks/flux-markdown.rb',
                ],
                cwd=ROOT, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0, 'Concurrent official-draft edit during fetch must fail')
            self.assertEqual((tap / 'Drafts/flux-markdown-official.rb').read_text(encoding='utf-8'), edited_off,
                             'B15-07: Official draft edit must be preserved untouched')
            self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'), orig_tap,
                             'B15-07: Tap cask must remain untouched on abort')

    # MARK: - B15-12: Historical appcast rejects duplicate/sibling and nested <sparkle:version> elements

    def test_b15_12_historical_appcast_rejects_sibling_and_nested_sparkle_versions(self):
        spec = importlib.util.spec_from_file_location('write_appcast_item', ROOT / 'scripts/write-appcast-item.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        rel_py_start = rel_src.index("import importlib.util, re, sys, xml.etree.ElementTree as ET\npath, new_build, writer_script")
        rel_py = rel_src[rel_py_start:rel_src.index('\nPY\n', rel_py_start)]

        gen_src = (ROOT / 'scripts/generate-appcast.sh').read_text(encoding='utf-8')
        gen_py_start = gen_src.index("NS = {'s': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}")
        gen_py_prefix = "import re, sys, xml.etree.ElementTree as ET\npath, version, build, allow_backfill = sys.argv[1:5]\n"
        gen_py = gen_py_prefix + gen_src[gen_py_start:gen_src.index('\nrequired_single_tags =', gen_py_start)]

        bad_items = [
            ('dup-equal-proposed', '<sparkle:version>39</sparkle:version><sparkle:version>40</sparkle:version>'),
            ('dup-higher', '<sparkle:version>39</sparkle:version><sparkle:version>41</sparkle:version>'),
            ('dup-invalid', '<sparkle:version>39</sparkle:version><sparkle:version>bad</sparkle:version>'),
            ('nested-child', '<sparkle:version>39<span>extra</span></sparkle:version>'),
        ]
        with tempfile.TemporaryDirectory(prefix='flux-b15-12-') as d:
            tmp = Path(d)
            for name, ver_xml in bad_items:
                xml_str = (
                    '<?xml version="1.0" encoding="utf-8"?>'
                    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                    '<channel><item>'
                    '<sparkle:shortVersionString>1.0.39</sparkle:shortVersionString>'
                    f'{ver_xml}'
                    '<enclosure url="https://example.com/a.dmg" length="10" type="application/octet-stream"/>'
                    '</item></channel></rss>'
                )
                p = tmp / f'{name}.xml'
                p.write_text(xml_str, encoding='utf-8')
                # 1. Shared validator in write-appcast-item.py
                item_el = ET.fromstring(xml_str).find('./channel/item')
                with self.assertRaises(ValueError, msg=f'write-appcast-item.py must reject {name}'):
                    mod.validate_historical_item_build(item_el, 1)
                # 2. release.sh check
                r_rel = subprocess.run([sys.executable, '-c', rel_py, str(p), '40', str(ROOT / 'scripts/write-appcast-item.py')], capture_output=True, text=True)
                self.assertNotEqual(r_rel.returncode, 0, f'release.sh must reject {name}')
                # 3. generate-appcast.sh check
                r_gen = subprocess.run([sys.executable, '-c', gen_py, str(p), '1.0.40', '40', '0'], capture_output=True, text=True)
                self.assertNotEqual(r_gen.returncode, 0, f'generate-appcast.sh must reject {name}')

    # MARK: - B15-13 & B15-14: Publish indentation parity & JSON-encoded fence boundary

    def test_b15_13_and_b15_14_notes_indentation_and_fence_colon_boundary(self):
        # B15-14: Colon moving across info/content boundary MUST fail verifyPublishedReleaseBody!
        node_script = (
            "const { verifyPublishedReleaseBody } = require('./scripts/render-release-notes.cjs');\n"
            "const a = '### Changes\\n\\n```js\\nfoo:bar\\n```\\n';\n"
            "const b = '### Changes\\n\\n```js:foo\\nbar\\n```\\n';\n"
            "let failed = false;\n"
            "try { verifyPublishedReleaseBody(b, a, '1.2.3'); } catch (e) { failed = true; }\n"
            "if (!failed) process.exit(1);\n"
            "// B15-13: Indented code block turned into prose by stripping 4 spaces MUST fail!\n"
            "const ind = '    brew upgrade --cask flux-markdown\\n\\n- Fixed item\\n';\n"
            "const unind = 'brew upgrade --cask flux-markdown\\n\\n- Fixed item\\n';\n"
            "let failedInd = false;\n"
            "try { verifyPublishedReleaseBody(unind, ind, '1.2.3'); } catch (e) { failedInd = true; }\n"
            "if (!failedInd) process.exit(2);\n"
        )
        r = subprocess.run(['node', '-e', node_script], cwd=ROOT, capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f'render-release-notes.cjs failed B15-13/B15-14: {r.stderr}')

        # B15-13: publish-release.sh Python verifier MUST reject stripped leading 4 spaces in draft & published modes!
        pub_src = (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8')
        self.assertIn('def normalize_outer_blank_lines', pub_src)
        self.assertNotIn('expected_body = notes_bytes.decode("utf-8").strip()', pub_src)
        self.assertNotIn('remote_body = (data.get("body") or "").strip()', pub_src)

    # MARK: - B15-15 & B15-16: Versioned DMG immutable across all channel states & unmounted device detach

    def test_b15_15_and_b15_16_versioned_dmg_immutable_and_unmounted_device_detach(self):
        # 1. B15-15: Extract PY_FROZEN_DMG from create_dmg.sh and test two-channel checkpoint (GitHub+Sparkle done, Homebrew pending)
        dmg_src = (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8')
        s = dmg_src.index("<<'PY_FROZEN_DMG'\n") + len("<<'PY_FROZEN_DMG'\n")
        e = dmg_src.index('\nPY_FROZEN_DMG', s)
        py_guard = dmg_src[s:e]
        with tempfile.TemporaryDirectory(prefix='flux-b15-15-') as d:
            repo = Path(d)
            art = repo / 'build/artifacts'
            vdir = art / 'v1.2.3'
            vdir.mkdir(parents=True)
            dmg = vdir / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'frozen-dmg')
            mf = art / 'release-manifest-v1.2.3.json'
            mf_bytes = json.dumps({
                'version': '1.2.3',
                'dmg_path': 'build/artifacts/v1.2.3/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/v1.2.3/FluxMarkdown.dmg': hashlib.sha256(b'frozen-dmg').hexdigest()},
            }).encode('utf-8')
            mf.write_bytes(mf_bytes)
            (art / 'publication-checkpoint-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3', 'manifest_sha256': hashlib.sha256(mf_bytes).hexdigest(),
                'github': 'complete', 'sparkle': 'complete',
            }), encoding='utf-8')
            r_ver = subprocess.run([sys.executable, '-c', py_guard, str(dmg), '1.2.3'], cwd=repo, capture_output=True, text=True)
            self.assertNotEqual(r_ver.returncode, 0, 'B15-15: Versioned manifest-bound DMG must stay immutable even with GitHub+Sparkle complete!')
            # Unbound standalone convenience path is permitted
            r_std = subprocess.run([sys.executable, '-c', py_guard, str(art / 'standalone/FluxMarkdown.dmg'), '1.2.3'], cwd=repo, capture_output=True, text=True)
            self.assertEqual(r_std.returncode, 0, r_std.stderr)

        # 2. B15-16: Unmounted-but-still-attached backing image device (dev-entry ONLY, no mount-point) detected & detached!
        with tempfile.TemporaryDirectory(prefix='flux-b15-16-') as d:
            tmp = Path(d)
            img = tmp / 'staged.dmg'
            img.write_bytes(b'dmg')
            mp = tmp / 'empty-mount'
            mp.mkdir()
            state_f = tmp / 'attached'
            state_f.write_text('1', encoding='utf-8')
            detached_log = tmp / 'detached.log'
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            plist_attached = plistlib.dumps({
                'images': [{'image-path': os.path.realpath(img), 'system-entities': [{'dev-entry': '/dev/disk99'}]}],
            }).decode('utf-8')
            plist_empty = plistlib.dumps({'images': []}).decode('utf-8')
            (fake_bin / 'hdiutil').write_text(
                f'#!/usr/bin/env python3\n'
                f'import pathlib, sys\n'
                f'st = pathlib.Path({str(state_f)!r}); log = pathlib.Path({str(detached_log)!r})\n'
                f'if sys.argv[1] == "info":\n'
                f'    print({plist_attached!r} if st.exists() else {plist_empty!r})\n'
                f'elif sys.argv[1] == "detach":\n'
                f'    log.open("a").write(" ".join(sys.argv[1:]) + "\\n")\n'
                f'    if "/dev/disk99" in sys.argv: st.unlink(missing_ok=True); sys.exit(0)\n'
                f'    sys.exit(1)\n',
                encoding='utf-8',
            )
            (fake_bin / 'hdiutil').chmod(0o755)
            # Case A: empty mount dir + live unmounted device -> detected as attached, detaches /dev/disk99, removes empty dir!
            r_det = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; detach_dmg_mount_verified "{mp}" "{img}"'],
                env=clean_git_env(PATH=f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_det.returncode, 0, r_det.stderr)
            self.assertIn('/dev/disk99', detached_log.read_text(encoding='utf-8'))
            self.assertFalse(mp.exists())
            # Case B: absent mount dir + live unmounted device -> STILL detected and detached!
            state_f.write_text('1', encoding='utf-8')
            detached_log.unlink()
            r_absent = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; detach_dmg_mount_verified "{tmp}/nonexistent-mp" "{img}"'],
                env=clean_git_env(PATH=f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_absent.returncode, 0, r_absent.stderr)
            self.assertIn('/dev/disk99', detached_log.read_text(encoding='utf-8'))

    # MARK: - B15-19: Damaged archived deletion journal fails closed naming the exact file

    def test_b15_19_damaged_archived_delete_journal_fails_closed(self):
        del_src = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')
        s = del_src.index("<<'PY_PRIOR_UNRES'\n") + len("<<'PY_PRIOR_UNRES'\n")
        e = del_src.index('\nPY_PRIOR_UNRES', s)
        py_scan = del_src[s:e]
        with tempfile.TemporaryDirectory(prefix='flux-b15-19-') as d:
            art = Path(d)
            active = art / 'delete-recovery-xykong-flux-markdown-v1.2.3.json'
            active.write_text(json.dumps({'repo': 'xykong/flux-markdown', 'version': '1.2.3', 'steps': {'github_release': 'skipped'}}), encoding='utf-8')
            legacy = art / 'delete-recovery-v1.2.3.json'
            damaged = art / 'delete-recovery-xykong-flux-markdown-v1.2.3-id999-20261223.json'
            damaged.write_text('{truncated-json', encoding='utf-8')
            r = subprocess.run(
                [sys.executable, '-c', py_scan, str(active), str(legacy), 'xykong/flux-markdown', '1.2.3', 'xykong-flux-markdown', ''],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r.returncode, 0, 'B15-19: Damaged archived deletion journal must fail closed')
            self.assertIn(damaged.name, r.stderr)

    # MARK: - B15-08 & B15-20..B15-27: Diagnostics hardening (reused PID sweep, pipefail, nonblocking pipe, poll=143, late deadline, packaging timeout, stop-server budget)

    def test_b15_08_and_b15_20_to_27_diagnostics_and_local_update_bounds(self):
        u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        u_helpers = u_src[u_src.index('PS_BIN='):u_src.index('metadata() {')]

        with tempfile.TemporaryDirectory(prefix='flux-b15-diag-') as d:
            tmp = Path(d)
            # 1. B15-08 & B16-14: Reused parent PID between TERM and sweep MUST NOT signal new parent's children!
            # Pass FLUX_PS_BIN / FLUX_PGREP_BIN BEFORE importing u_helpers and verify stubs + root TERM + transition ran!
            sig_log = tmp / 'signals.log'
            ps_calls = tmp / 'ps.calls'
            pgrep_calls = tmp / 'pgrep.calls'
            ps_step = tmp / 'ps-step'
            ps_step.write_text('0', encoding='utf-8')
            fake_ps = tmp / 'fake-ps'
            fake_ps.write_text(
                f'#!/usr/bin/env python3\n'
                f'import pathlib, sys\n'
                f'with open({str(ps_calls)!r}, "a", encoding="utf-8") as fh: fh.write(" ".join(sys.argv[1:]) + "\\n")\n'
                f'pid = sys.argv[2]; fmt = sys.argv[4]\n'
                f'step = int(pathlib.Path({str(ps_step)!r}).read_text())\n'
                f'if pid == "424242":\n'
                f'    if fmt == "lstart=": print("Mon Jan 1 00:00:01 2026" if step < 2 else "Tue Jan 2 09:00:00 2026")\n'
                f'    elif fmt == "ppid=": print("1111" if step < 2 else "9999")\n'
                f'elif pid == "555555":\n'
                f'    if fmt == "lstart=": print("Tue Jan 2 09:00:01 2026")\n'
                f'    elif fmt == "ppid=": print("424242")\n',
                encoding='utf-8',
            )
            fake_ps.chmod(0o755)
            fake_pgrep = tmp / 'fake-pgrep'
            fake_pgrep.write_text(
                f'#!/usr/bin/env python3\n'
                f'import pathlib, sys\n'
                f'with open({str(pgrep_calls)!r}, "a", encoding="utf-8") as fh: fh.write(" ".join(sys.argv[1:]) + "\\n")\n'
                f'step = int(pathlib.Path({str(ps_step)!r}).read_text())\n'
                f'if step >= 2 and sys.argv[2] == "424242": print("555555")\n',
                encoding='utf-8',
            )
            fake_pgrep.chmod(0o755)
            r08 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/r08"; safe="{tmp}/s08"; mkdir -p "$raw" "$safe"\n'
                    f'export FLUX_PS_BIN="{fake_ps}" FLUX_PGREP_BIN="{fake_pgrep}"; start=$SECONDS\n'
                    f'{u_helpers}\n'
                    f'kill() {{ if [ "$1" = "-0" ]; then return 0; fi; echo "$*" >> "{sig_log}"; if [ "$1" = "-TERM" ]; then echo 2 > "{ps_step}"; fi; return 0; }}\n'
                    f'stop_tree 424242 "Mon Jan 1 00:00:01 2026" 1111 1500\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r08.returncode, 0, r08.stderr)
            sigs = sig_log.read_text(encoding='utf-8') if sig_log.exists() else ''
            self.assertTrue(ps_calls.is_file() and '424242' in ps_calls.read_text(encoding='utf-8'), 'B16-14: fake_ps must be invoked')
            self.assertIn('-TERM 424242', sigs, f'B16-14: Original root 424242 must receive TERM before checking reuse exclusion: {sigs!r}')
            self.assertEqual(ps_step.read_text(encoding='utf-8').strip(), '2', 'B16-14: Simulated parent reuse transition must occur')
            self.assertNotIn('555555', sigs, f'B15-08: Reused parent child 555555 must NEVER be signaled: {sigs!r}')

            # 2. B15-24: process_snapshot propagates failing ps exit code instead of masking via awk!
            fail_ps = tmp / 'fail-ps'
            fail_ps.write_text('#!/bin/bash\necho "123 1 00:01 /Applications/FluxMarkdown.app/Contents/MacOS/FluxMarkdown"\nexit 17\n', encoding='utf-8')
            fail_ps.chmod(0o755)
            r24 = subprocess.run(
                ['/bin/bash', '-c', f'set -u; app="/Applications/FluxMarkdown.app"; FLUX_PS_BIN="{fail_ps}"\n{u_helpers}\nprocess_snapshot'],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r24.returncode, 17, f'B15-24: process_snapshot must propagate failing ps status 17 (got {r24.returncode})')

            # 3. B15-25: Inherited stdout holder inside ps wrapper MUST NOT stall bounded_ps_field past deadline!
            inh_ps = tmp / 'inh-ps'
            inh_ps.write_text('#!/bin/bash\n(/bin/sleep 20) &\necho "Mon Jan 1 00:00:01 2026"\nexit 0\n', encoding='utf-8')
            inh_ps.chmod(0o755)
            t0 = time.monotonic()
            r25 = subprocess.run(
                ['/bin/bash', '-c', f'set -u; FLUX_PS_BIN="{inh_ps}"\n{u_helpers}\nbounded_ps_field 1 lstart 300'],
                capture_output=True, text=True, timeout=5,
            )
            self.assertEqual(r25.returncode, 0, r25.stderr)
            self.assertLess(time.monotonic() - t0, 2.0, 'B15-25: Inherited stdout holder must not stall bounded_ps_field')

            # 4. B15-22: Terminated wait poller (rc=143) while child still runs MUST NOT fall through to unbounded wait!
            r22_t0 = time.monotonic()
            r22 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/r22"; safe="{tmp}/s22"; mkdir -p "$raw" "$safe"\n'
                    f'{u_helpers}\n'
                    f'/bin/sleep 20 & child=$!\n'
                    f'(sleep 0.15; pkill -TERM -P $$ perl 2>/dev/null || true) &\n'
                    f'wait_bounded_ms "$child" 5000; rc=$?\n'
                    f'kill -9 "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true\n'
                    f'echo "RC=$rc TO=$WAIT_TIMED_OUT"\n'
                )],
                capture_output=True, text=True, timeout=5,
            )
            self.assertLess(time.monotonic() - r22_t0, 2.5, 'B15-22: Killed poller must return promptly without blocking wait')
            self.assertIn('TO=1', r22.stdout)

            # 5. B15-23 & B16-14: Capture finishing past original monotonic deadline during grace window MUST report exit=124!
            # Select FLUX_PS_BIN so initial lookup succeeds, watchdog probe fails, and child finishes naturally past deadline writing completion marker!
            ps23_count = tmp / 'ps23.count'
            ps23_count.write_text('0', encoding='utf-8')
            late_done_marker = tmp / 'late23.done'
            flaky_ps = tmp / 'flaky-ps-23'
            flaky_ps.write_text(
                f'#!/usr/bin/env python3\n'
                f'import pathlib, subprocess, sys\n'
                f'p = pathlib.Path({str(ps23_count)!r})\n'
                f'n = int(p.read_text()) + 1\n'
                f'p.write_text(str(n))\n'
                f'if n <= 2:\n'
                f'    raise SystemExit(subprocess.call(["/bin/ps"] + sys.argv[1:]))\n'
                f'raise SystemExit(1)\n',
                encoding='utf-8',
            )
            flaky_ps.chmod(0o755)
            r23 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/r23"; safe="{tmp}/s23"; mkdir -p "$raw" "$safe"; start=$SECONDS\n'
                    f'export FLUX_PS_BIN="{flaky_ps}"\n'
                    f'{u_helpers}\n'
                    f'# Initial ps succeeds, watchdog ps fails, and child ignores TERM briefly to finish cleanly right after 0.3s deadline!\n'
                    f'CAPTURE_BUDGET_SEC=0.3 capture late /bin/bash -c \'trap "" TERM; sleep 0.45; echo DONE > "{late_done_marker}"; exit 0\'; rc=$?\n'
                    f'echo "CAP_RC=$rc"\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertTrue(late_done_marker.is_file() and 'DONE' in late_done_marker.read_text(encoding='utf-8'),
                            f'B16-14: Late child must complete naturally to exercise late-completion deadline branch: {r23.stdout} {r23.stderr}')
            self.assertGreaterEqual(int(ps23_count.read_text(encoding='utf-8').strip()), 3, 'B16-14: flaky_ps must be exercised for initial + watchdog probes')
            self.assertIn('CAP_RC=124', r23.stdout, f'B15-23: Late completion past deadline must report 124: {r23.stdout} {r23.stderr}')

            # 6. B15-21: Supervised background stream stops cleanly via stop file EVEN when initial lstart is empty!
            r21 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/r21"; safe="{tmp}/s21"; mkdir -p "$raw" "$safe"\n'
                    f'{u_helpers}\n'
                    f'start_supervised_stream "$raw/stream.stop" 30 "$raw/events.log" /bin/sleep 30\n'
                    f'sp=$!\n'
                    f'sleep 0.15\n'
                    f': > "$raw/stream.stop"\n'
                    f'wait_bounded_ms "$sp" 2500; echo "SUP_TO=$WAIT_TIMED_OUT"\n'
                )],
                capture_output=True, text=True, timeout=8,
            )
            self.assertIn('SUP_TO=0', r21.stdout, f'B15-21: Supervised stream must exit via stop channel: {r21.stdout} {r21.stderr}')

            # 7. B15-26: Hanging unzip verifier in diagnose-update.sh times out under FLUX_PACKAGING_TIMEOUT_MS!
            hang_unzip = tmp / 'hang-unzip'
            hang_unzip.write_text('#!/bin/bash\nsleep 30\n', encoding='utf-8')
            hang_unzip.chmod(0o755)
            t26 = time.monotonic()
            r26 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/r26"; safe="{tmp}/s26"; mkdir -p "$raw" "$safe"\n'
                    f'echo ok > "$safe/README.txt"\n'
                    f'{u_helpers}\n'
                    f'dl=$(( $(mono_now_ms) + 400 ))\n'
                    f'run_packaging_step_bounded "$dl" "{hang_unzip}" -tq "{tmp}/x.zip"; echo "PKG_RC=$?"\n'
                )],
                capture_output=True, text=True, timeout=6,
            )
            self.assertLess(time.monotonic() - t26, 3.0)
            self.assertIn('PKG_RC=124', r26.stdout, f'B15-26: Hanging verifier must time out cleanly: {r26.stdout}')

            # 8. B15-27: test-update-locally.sh stop-server.sh enforces ONE shared monotonic budget across slow ps queries!
            loc_src = (ROOT / 'scripts/test-update-locally.sh').read_text(encoding='utf-8')
            stop_marker = "python3 - \"$STOP_SCRIPT_DIR/server.json\" <<'PY'\n"
            stop_start = loc_src.index(stop_marker) + len(stop_marker)
            stop_py = loc_src[stop_start:loc_src.index('\nPY\nSTOP_EOF', stop_start)]
            slow_ps = tmp / 'slow-ps-27'
            slow_ps.write_text('#!/bin/bash\nsleep 5\n', encoding='utf-8')
            slow_ps.chmod(0o755)
            info_f = tmp / 'server.json'
            sleeper = subprocess.Popen(['/bin/sleep', '30'])
            try:
                info_f.write_text(json.dumps({'pid': sleeper.pid, 'lstart': 'Mon Jan 1 00:00:01 2026', 'serve_dir': str(tmp)}), encoding='utf-8')
                t27 = time.monotonic()
                r27 = subprocess.run(
                    [sys.executable, '-c', stop_py, str(info_f)],
                    env=clean_git_env(FLUX_STOP_SERVER_PS_BIN=str(slow_ps), FLUX_STOP_SERVER_TIMEOUT_SEC='0.4'),
                    capture_output=True, text=True, timeout=5,
                )
                self.assertNotEqual(r27.returncode, 0)
                self.assertLess(time.monotonic() - t27, 2.0, 'B15-27: stop-server.sh must enforce tight monotonic budget on slow ps')
            finally:
                sleeper.kill()
                sleeper.wait(timeout=5)

    # MARK: - B15-28..B15-34: Issue 64 group quiescence, dirty checkout, fault path match, and review packet hardening

    def test_b15_28_to_34_issue64_harness_and_review_packet_hardening(self):
        # 1. B15-28: run_supervised_step detects & kills a lingering descendant left behind after leader exits 0!
        exp_src = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        s = exp_src.index("<<'PY_SUP'\n") + len("<<'PY_SUP'\n")
        e = exp_src.index('\nPY_SUP', s)
        py_sup = exp_src[s:e]
        with tempfile.TemporaryDirectory(prefix='flux-b15-28-') as d:
            tmp = Path(d)
            out_f = tmp / 'out.log'
            err_f = tmp / 'err.log'
            bg_pid_f = tmp / 'bg.pid'
            r28 = subprocess.run(
                [
                    sys.executable, '-c', py_sup,
                    'test-leak', '5', str(out_f), str(err_f),
                    '/bin/bash', '-c', f'(/bin/sleep 30) & echo $! > "{bg_pid_f}"; exit 0',
                ],
                capture_output=True, text=True, timeout=10,
            )
            # B15-28 & B35-24: Leader exiting with live descendant whose group IS confirmed quiesced
            # returns 123 (distinct from unresolved 125 so the snapshot is cleaned up!).
            self.assertEqual(r28.returncode, 123, f'B15-28/B35-24: Leader exiting with live descendant must fail 123 when quiesced (got {r28.returncode})')
            self.assertIn('issue64-descendant-leak', r28.stderr)
            bg_pid = int(bg_pid_f.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError, msg='B15-28: Lingering descendant must be terminated and quiescent'):
                os.kill(bg_pid, 0)

        # 2. B15-29: Stable dirty checkout status raw-bytes digest matches itself (no newline stripping bug!)
        self.assertIn("git', 'status', '--porcelain', '-z'", exp_src)

        # 3. B15-31: Verify asset-closure.js emits structured ISSUE64_IMPORT_FAILURE JSON and math harness rejects timeout exit 2!
        ac_js = (ROOT / 'scripts/issue64/asset-closure.js').read_text(encoding='utf-8')
        self.assertIn('ISSUE64_IMPORT_FAILURE ', ac_js)
        m_src = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        vs = m_src.index("<<'PY_VERIFY_FAULT'\n") + len("<<'PY_VERIFY_FAULT'\n")
        ve = m_src.index('\nPY_VERIFY_FAULT', vs)
        py_fault = m_src[vs:ve]
        with tempfile.TemporaryDirectory(prefix='flux-b15-31-') as d:
            out = Path(d)
            (out / 'missing-glyph-path.txt').write_text('assets/double-struck-abc.js', encoding='utf-8')
            # Timeout rc=2 with matching text MUST be rejected!
            (out / 'asset-fault-runtime.log').write_text(
                'ISSUE64_IMPORT_FAILURE {"stage":"module-import","module":"assets/double-struck-abc.js","message":"Importing a module script failed"}\n',
                encoding='utf-8',
            )
            r_to = subprocess.run([sys.executable, '-c', py_fault, str(out), '2'], capture_output=True, text=True)
            self.assertNotEqual(r_to.returncode, 0, 'B15-31: Timeout exit code 2 must be rejected')
            # Wrong module path with rc=1 MUST be rejected!
            (out / 'asset-fault-runtime.log').write_text(
                'ISSUE64_IMPORT_FAILURE {"stage":"module-import","module":"assets/other-module.js","message":"Importing a module script failed"}\n',
                encoding='utf-8',
            )
            r_wrong = subprocess.run([sys.executable, '-c', py_fault, str(out), '1'], capture_output=True, text=True)
            self.assertNotEqual(r_wrong.returncode, 0, 'B15-31: Unrelated failing module must be rejected')
            # Exact matching module with rc=1 passes!
            (out / 'asset-fault-runtime.log').write_text(
                'ISSUE64_IMPORT_FAILURE {"stage":"module-import","module":"assets/double-struck-abc.js","message":"Importing a module script failed"}\n',
                encoding='utf-8',
            )
            r_ok = subprocess.run([sys.executable, '-c', py_fault, str(out), '1'], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

        # 4. B15-32, B15-33, B15-34: build-review-packet.py strict evidence, fixed M01..M13 contract, and flock concurrency!
        spec = importlib.util.spec_from_file_location('build_review_packet', ROOT / 'scripts/issue64/build-review-packet.py')
        pkt = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pkt)

        cand_sha = 'a' * 64
        valid_struct = lambda s: {
            'pdfSha256': s, 'pages': 2,
            'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}],
        }
        valid_ev = {
            'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            'candidatePDFSha256': cand_sha,
            'structure': valid_struct(cand_sha),
            'runnerCommit': 'b' * 40,
            'runnerStartCommit': 'b' * 40,
            'runnerEndCommit': 'b' * 40,
            'executableSha256': 'd' * 64,
            'candidateCommit': 'e' * 40,
            'candidateProvenance': 'verified-build-record:build.json',
            'recoveryExport': {'pdfSha256': 'f' * 64, 'structure': valid_struct('f' * 64)},
        }
        res_valid = pkt.validate_export_evidence(valid_ev, cand_sha)
        self.assertEqual(res_valid['runnerCommit'], 'b' * 40)

        # B15-32: Contradictory runnerCommit vs runnerStartCommit/EndCommit rejected!
        bad_runner = dict(valid_ev, runnerCommit='c' * 40)
        with self.assertRaises(ValueError):
            pkt.validate_export_evidence(bad_runner, cand_sha)

        # B15-32: Contradictory recoveryExport.pdfSha256 vs recoveryExport.structure.pdfSha256 rejected!
        bad_rec = dict(valid_ev, recoveryExport={'pdfSha256': '1' * 64, 'structure': {'pdfSha256': '2' * 64}})
        with self.assertRaises(ValueError):
            pkt.validate_export_evidence(bad_rec, cand_sha)

        # B15-34: Duplicate M11 replacing M12 rejected; fixed scope rejects missing M12!
        full_cases = [{'id': f'M{i:02d}', 'tex': f'$x_{i}$'} for i in range(1, 14)]
        self.assertEqual(len(pkt.validate_cases_contract(list(reversed(full_cases)))), 13)
        dup_cases = [c for c in full_cases if c['id'] != 'M12'] + [{'id': 'M11', 'tex': '$dup$'}]
        with self.assertRaises(ValueError):
            pkt.validate_cases_contract(dup_cases)
        self.assertFalse(pkt.scope_covers_required_cases([f'M{i:02d}' for i in range(1, 14) if i != 12]))
        self.assertTrue(pkt.scope_covers_required_cases('M01-M13'))

        # B15-33: Interleaved two-writer concurrency test using flock + fake fitz module -> Writer B's visible page
        # is NEVER paired with Writer A's stale `reviewerSignOff=true`!
        with tempfile.TemporaryDirectory(prefix='flux-b15-33-') as d:
            root = Path(d)
            (root / 'docs/research/issue64').mkdir(parents=True)
            (root / 'output/pdf/issue64-review').mkdir(parents=True)
            (root / 'docs/research/issue64/math-cases.json').write_text(json.dumps(full_cases), encoding='utf-8')
            (root / 'output/pdf/issue64-independent-reference.pdf').write_bytes(b'%PDF-1.4\nREF')
            (root / 'output/pdf/issue64-review/numbering-contracts.pdf').write_bytes(b'%PDF-1.4\nNUM')
            cand_a = b'%PDF-1.4\nCAND_A'
            cand_a_sha = hashlib.sha256(cand_a).hexdigest()
            (root / 'output/pdf/issue64-review/candidate.pdf').write_bytes(cand_a)
            ev_a = dict(valid_ev, candidatePDFSha256=cand_a_sha, structure=valid_struct(cand_a_sha))
            (root / 'output/pdf/issue64-review/app-export-evidence.json').write_text(json.dumps(ev_a), encoding='utf-8')

            # Build once cleanly to get exact page A hash, then install matching human-review.json receipt for page A!
            fake_fitz_dir = root / 'fake_site'
            fake_fitz_dir.mkdir()
            (fake_fitz_dir / 'fitz.py').write_text(
                'class Matrix:\n'
                '    def __init__(self, a, b): pass\n'
                'class Rect:\n'
                '    def __init__(self, box): self.box = box\n'
                'class _Pix:\n'
                '    def __init__(self, payload): self._p = payload\n'
                '    def tobytes(self, fmt): return b"PNG:" + self._p\n'
                'class _Page:\n'
                '    def __init__(self, payload): self._p = payload\n'
                '    def get_pixmap(self, matrix=None, clip=None, alpha=False): return _Pix(self._p)\n'
                'class _Doc:\n'
                '    def __init__(self, payload): self._p = payload\n'
                '    def __getitem__(self, idx): return _Page(self._p)\n'
                'def open(stream=b"", filetype="pdf"): return _Doc(stream)\n',
                encoding='utf-8',
            )
            py_env = clean_git_env(PYTHONPATH=str(fake_fitz_dir))
            driver = (
                f'import importlib.util, pathlib; '
                f'spec = importlib.util.spec_from_file_location("p", {str(ROOT / "scripts/issue64/build-review-packet.py")!r}); '
                f'm = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); '
                f'm.build_review_packet(pathlib.Path({str(root)!r}))'
            )
            r_init = subprocess.run([sys.executable, '-c', driver], env=py_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_init.returncode, 0, r_init.stderr)
            page_a_sha = hashlib.sha256((root / 'output/pdf/issue64-review/index.html').read_bytes()).hexdigest()
            m0 = json.loads((root / 'output/pdf/issue64-review/manifest.json').read_text(encoding='utf-8'))
            (root / 'output/pdf/issue64-review/human-review.json').write_text(json.dumps({
                'reviewedPageSha256': page_a_sha,
                'reviewedBuildBindingSha256': m0['expectedBuildBindingSha256'],
                'approved': True, 'decision': 'approved',
                'scope': 'M01-M13', 'reviewer': 'tester', 'reviewedAt': '2026-12-23T00:00:00Z',
            }), encoding='utf-8')

            # Positive A-only approval assertion first (B16-17)!
            r_approve_a = subprocess.run([sys.executable, '-c', driver], env=py_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_approve_a.returncode, 0, r_approve_a.stderr)
            manifest_a = json.loads((root / 'output/pdf/issue64-review/manifest.json').read_text(encoding='utf-8'))
            self.assertTrue(manifest_a['reviewerSignOff'], 'Positive control: A-only build with matching receipt A must approve')
            self.assertEqual(manifest_a['reviewStatus'], 'approved')
            self.assertEqual(manifest_a['files']['output/pdf/issue64-review/candidate.pdf'], cand_a_sha)

            # Distinct valid candidate B and matching evidence B (B16-17)!
            cand_b = b'%PDF-1.4\nCAND_B_DISTINCT_PAYLOAD'
            cand_b_sha = hashlib.sha256(cand_b).hexdigest()
            self.assertNotEqual(cand_a_sha, cand_b_sha)
            ev_b = dict(valid_ev, candidatePDFSha256=cand_b_sha, structure=valid_struct(cand_b_sha))

            # Launch Writer A paused right before its final manifest write (holding flock, already holding cand_a in memory!).
            ready_a = root / 'a.ready'
            release_a = root / 'a.release'
            p_a = subprocess.Popen(
                [sys.executable, '-c', driver],
                env=dict(py_env, FLUX_TEST_PACKET_READY_FILE=str(ready_a), FLUX_TEST_PACKET_RELEASE_FILE=str(release_a)),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            dl = time.monotonic() + 8.0
            while time.monotonic() < dl and not ready_a.exists():
                time.sleep(0.02)
            self.assertTrue(ready_a.exists(), 'Writer A never reached pre-manifest hook')

            # Replace candidate.pdf and app-export-evidence.json on disk with distinct B while A still holds the lock,
            # then launch Writer B (which records b.attempt before acquiring flock and MUST block until A releases)!
            (root / 'output/pdf/issue64-review/candidate.pdf').write_bytes(cand_b)
            (root / 'output/pdf/issue64-review/app-export-evidence.json').write_text(json.dumps(ev_b), encoding='utf-8')
            b_attempt = root / 'b.attempt'
            driver_b = (
                f'import pathlib; pathlib.Path({str(b_attempt)!r}).write_text("waiting\\n"); '
                + driver
            )
            p_b = subprocess.Popen([sys.executable, '-c', driver_b], env=py_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            dl_b = time.monotonic() + 5.0
            while time.monotonic() < dl_b and not b_attempt.exists():
                time.sleep(0.02)
            self.assertTrue(b_attempt.exists(), 'Writer B never reached flock acquisition')
            time.sleep(0.15)
            self.assertIsNone(p_b.poll(), 'B15-33: Writer B must serialize behind Writer A flock')

            # Release A -> B17-26: A detects candidate.pdf was replaced on disk before final approval and
            # refuses stale approval (non-zero exit), unlocks -> B acquires flock, renders B, marks receipt A stale!
            release_a.write_text('go\n', encoding='utf-8')
            out_a, err_a = p_a.communicate(timeout=10)
            self.assertNotEqual(p_a.returncode, 0, 'B17-26: Writer A must refuse approving after candidate.pdf changed on disk')
            self.assertIn('mutated on disk before final manifest approval', err_a)
            out_b, err_b = p_b.communicate(timeout=10)
            self.assertEqual(p_b.returncode, 0, err_b)
            final_manifest = json.loads((root / 'output/pdf/issue64-review/manifest.json').read_text(encoding='utf-8'))
            final_index_sha = hashlib.sha256((root / 'output/pdf/issue64-review/index.html').read_bytes()).hexdigest()
            self.assertEqual(final_manifest['files']['output/pdf/issue64-review/candidate.pdf'], cand_b_sha,
                             'B16-17: Final manifest must bind candidate B bytes')
            self.assertEqual(final_manifest['files']['output/pdf/issue64-review/index.html'], final_index_sha)
            self.assertNotEqual(final_index_sha, page_a_sha, 'B16-17: Writer B must generate distinct index.html for candidate B')
            self.assertEqual(final_manifest['reviewStatus'], 'stale', 'B16-17: Receipt from A must be marked stale on candidate B')
            self.assertFalse(final_manifest['reviewerSignOff'], 'B16-17: Candidate B must remain unsigned')
            # Verify candidate B crop bytes are actually on disk and match manifest!
            m01_crop = root / 'output/pdf/issue64-review/items/M01-app.png'
            self.assertEqual(m01_crop.read_bytes(), b'PNG:' + cand_b)
            self.assertEqual(
                final_manifest['files']['output/pdf/issue64-review/items/M01-app.png'],
                hashlib.sha256(m01_crop.read_bytes()).hexdigest(),
            )


if __name__ == '__main__':
    unittest.main()
