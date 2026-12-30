#!/usr/bin/env python3
"""Round 11 regression tests covering B11-01 through B11-41 in build, installer, release, diagnostic and research scripts."""
from __future__ import annotations

import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


import atexit

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r11-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R11 = create_suite_ql_isolation_dir('flux-r11-ql-')
def clean_git_env(base=None, **overrides):
    src = os.environ if base is None else base
    # B27-37: Strip ALL inherited FLUX_QL_USER_* coordination variables before setting isolated
    # per-suite lock/state/marker paths so tests can NEVER touch the caller's commit journal!
    env = {k: v for k, v in src.items() if not k.startswith(('GIT_', 'FLUX_QL_USER_'))}
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit.state')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R11)
    env.update(overrides)
    return env


def git_run(cwd: Path, *args: str) -> str:
    return subprocess.check_output(['git', *args], cwd=cwd, env=clean_git_env(), text=True).strip()


def make_disposable_app(
    app_path: Path,
    *,
    version: str = '1.0.1',
    build: str = '1',
    with_nested: bool = True,
    exe_body: str = '#!/bin/bash\nif [ "$1" = "--default-md-roles" ]; then printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'; fi\nif [ "$1" = "--default-md-state" ]; then printf \'{}\\n\'; fi\nexit 0\n',
    marker: str = 'new',
) -> Path:
    contents = app_path / 'Contents'
    (contents / 'MacOS').mkdir(parents=True, exist_ok=True)
    (contents / 'Resources').mkdir(parents=True, exist_ok=True)
    (contents / 'Resources/marker').write_text(marker, encoding='utf-8')
    if with_nested:
        appex = contents / 'PlugIns/MarkdownPreview.appex'
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        for sub, exe_name, bid in [
            (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher'),
            (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook'),
        ]:
            (sub / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
            (sub / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': bid,
                'CFBundleExecutable': exe_name,
                'CFBundlePackageType': 'XPC!',
                'CFBundleVersion': build,
                'CFBundleShortVersionString': version,
            }))
            se = sub / 'Contents/MacOS' / exe_name
            se.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8')
            se.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': build,
        'CFBundleShortVersionString': version,
    }))
    exe = contents / 'MacOS/FluxMarkdown'
    exe.write_text(exe_body, encoding='utf-8')
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_defaults_shim(path: Path, store_path: Path) -> Path:
    path.write_text(
        f'#!/usr/bin/env python3\n'
        f'import pathlib, plistlib, sys\n'
        f'store = pathlib.Path({str(store_path)!r})\n'
        f'cmd = sys.argv[1] if len(sys.argv) > 1 else ""\n'
        f'if cmd == "domains":\n'
        f'    print("com.apple.preferences.extensions.QuickLook" if store.exists() else "com.example.other")\n'
        f'    sys.exit(0)\n'
        f'if cmd == "export":\n'
        f'    if not store.exists():\n'
        f'        sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n")\n'
        f'        sys.exit(1)\n'
        f'    data = store.read_bytes()\n'
        f'    if sys.argv[3] == "-": sys.stdout.buffer.write(data)\n'
        f'    else: pathlib.Path(sys.argv[3]).write_bytes(data)\n'
        f'elif cmd == "write":\n'
        f'    data = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    key, kind = sys.argv[3], sys.argv[4]\n'
        f'    data[key] = sys.argv[5:] if kind == "-array" else (sys.argv[5].lower() == "true")\n'
        f'    store.write_bytes(plistlib.dumps(data))\n'
        f'elif cmd == "delete":\n'
        f'    data = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    data.pop(sys.argv[3], None)\n'
        f'    store.write_bytes(plistlib.dumps(data))\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


def make_pluginkit_shim(path: Path, state_file: Path, appex_path: Path) -> Path:
    path.write_text(
        f'#!/usr/bin/env python3\n'
        f'import pathlib, sys\n'
        f'sf = pathlib.Path({str(state_file)!r})\n'
        f'appex = {str(appex_path)!r}\n'
        f'args = sys.argv[1:]\n'
        f'if "-e" in args:\n'
        f'    mode = args[args.index("-e") + 1]\n'
        f'    sf.write_text("enabled" if mode == "use" else "disabled", encoding="utf-8")\n'
        f'    sys.exit(0)\n'
        f'if "-m" in args:\n'
        f'    st = sf.read_text(encoding="utf-8").strip() if sf.exists() else "disabled"\n'
        f'    prefix = "+" if st == "enabled" else "-"\n'
        f'    print(f"{{prefix}}    com.xykong.Markdown.QuickLook(1.0.1) Path = {{appex}}")\n'
        f'    sys.exit(0)\n'
        f'sys.exit(0)\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


class Round11ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B11-01: Unrelated directory arriving during staging is never moved or discarded

    def test_b11_01_both_installers_preserve_unrelated_dir_created_during_staging(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer):
                with tempfile.TemporaryDirectory(prefix=f'flux-b11-01-{installer}-') as d:
                    tmp = Path(d)
                    apps = tmp / 'apps'
                    apps.mkdir()
                    target = apps / 'FluxMarkdown.app'
                    src = make_disposable_app(tmp / 'src/FluxMarkdown.app', with_nested=(installer == 'dev'))

                    prefs = tmp / 'prefs.plist'
                    prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                    # Inject an unrelated directory at target DURING snapshot_ql_keys (after initial absence check!).
                    race_flag = tmp / 'injected-unrelated-dir'
                    defaults_base = make_defaults_shim(tmp / 'defaults-base', prefs)
                    race_defaults = tmp / 'defaults-race'
                    race_defaults.write_text(
                        f'#!/usr/bin/env python3\n'
                        f'import pathlib, subprocess, sys\n'
                        f'flag = pathlib.Path({str(race_flag)!r})\n'
                        f'target = pathlib.Path({str(target)!r})\n'
                        f'if not flag.exists() and len(sys.argv) > 1 and sys.argv[1] == "export":\n'
                        f'    flag.write_text("1", encoding="utf-8")\n'
                        f'    target.mkdir(parents=True, exist_ok=True)\n'
                        f'    (target / "sentinel.txt").write_text("precious-user-folder", encoding="utf-8")\n'
                        f'sys.exit(subprocess.run([{str(defaults_base)!r}] + sys.argv[1:]).returncode)\n',
                        encoding='utf-8',
                    )
                    race_defaults.chmod(0o755)

                    pk_state = tmp / 'pk.state'
                    pk_state.write_text('enabled', encoding='utf-8')
                    pk_shim = make_pluginkit_shim(tmp / 'pk', pk_state, target / 'Contents/PlugIns/MarkdownPreview.appex')
                    tools = tmp / 'tools'
                    tools.mkdir()
                    for name in ('qlmanage', 'duti', 'noop'):
                        t = tools / name
                        t.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                        t.chmod(0o755)
                    (tools / 'open').write_text(
                        '#!/bin/bash\n'
                        'ack_file=""; ack_token=""\n'
                        'while [ "$#" -gt 0 ]; do\n'
                        '  case "$1" in -o|--stdout) ack_file="$2"; shift 2 ;; --env) case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; esac; shift 2 ;; *) shift ;; esac\n'
                        'done\n'
                        'if [ -n "$ack_file" ] && [ -n "$ack_token" ]; then printf "flux_register_only_ack=%s\\n" "$ack_token" > "$ack_file"; fi\n'
                        'exit 0\n',
                        encoding='utf-8',
                    )
                    (tools / 'open').chmod(0o755)

                    env = clean_git_env(
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                        FLUX_INSTALL_APPDIR=str(apps),
                        FLUX_DEFAULTS_BIN=str(race_defaults),
                        FLUX_LSREGISTER_BIN=str(tools / 'noop'),
                        FLUX_PLUGINKIT_BIN=str(pk_shim),
                    )
                    cmd = (
                        ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                        if installer == 'vendor'
                        else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    )
                    res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=30)
                    self.assertNotEqual(res.returncode, 0, f'{installer} must abort on unexpected arrival at absent destination')
                    self.assertTrue(race_flag.exists(), 'Race injector must have fired')
                    self.assertTrue((target / 'sentinel.txt').is_file(), f'{installer} discarded unrelated directory created during staging!')
                    self.assertEqual((target / 'sentinel.txt').read_text(encoding='utf-8'), 'precious-user-folder')

    # MARK: - B11-03: Failed repair never undoes a user's independent Quick Look election

    def test_b11_03_failed_repair_preserves_independent_user_quicklook_enable(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-03-') as d:
            tmp = Path(d)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            # 1. Vendor installer: initially disabled -> user enables independently -> helper fails BEFORE writing election ledger!
            apps_v = tmp / 'apps-vendor'
            apps_v.mkdir()
            make_disposable_app(apps_v / 'FluxMarkdown.app', with_nested=False)
            state_v = tmp / 'vendor-election.state'
            state_v.write_text('disabled', encoding='utf-8')
            pk_v = make_pluginkit_shim(tmp / 'pk-v', state_v, apps_v / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')
            src_v = make_disposable_app(
                tmp / 'src-v/FluxMarkdown.app',
                with_nested=False,
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    f'if [ "$1" = "--repair-quicklook" ]; then echo enabled > "{state_v}"; exit 43; fi\n'
                    'exit 0\n'
                ),
            )
            r_v = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_v), '--appdir', str(apps_v)],
                env=clean_git_env(FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(pk_v)),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_v.returncode, 43, r_v.stdout + r_v.stderr)
            self.assertEqual(state_v.read_text(encoding='utf-8').strip(), 'enabled', 'Vendor rollback must NOT undo independent user enable when no ledger exists')

            # 2. Dev installer: initially disabled -> user enables during staging (before Step 5a) -> Step 6 fails -> user enable preserved!
            apps_d = tmp / 'apps-dev'
            apps_d.mkdir()
            make_disposable_app(apps_d / 'FluxMarkdown.app', with_nested=True)
            state_d = tmp / 'dev-election.state'
            state_d.write_text('disabled', encoding='utf-8')
            pk_d = make_pluginkit_shim(tmp / 'pk-d', state_d, apps_d / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')
            tools = tmp / 'tools'
            tools.mkdir()
            # Flip election to 'enabled' during qlmanage -r (simulating user enabling in System Settings before Step 5a).
            (tools / 'qlmanage').write_text(f'#!/bin/bash\necho enabled > "{state_d}"\nexit 0\n', encoding='utf-8')
            (tools / 'qlmanage').chmod(0o755)
            (tools / 'open').write_text('#!/bin/bash\nexit 77\n', encoding='utf-8')
            (tools / 'open').chmod(0o755)
            src_d = make_disposable_app(tmp / 'src-d/FluxMarkdown.app', with_nested=True)
            r_d = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_d)],
                cwd=ROOT,
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps_d),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_d),
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_d.returncode, 77, r_d.stdout + r_d.stderr)
            self.assertEqual(state_d.read_text(encoding='utf-8').strip(), 'enabled', 'Dev rollback must NOT undo independent user enable before Step 5a')

    # MARK: - B11-04: Dev installer rejects zero-exit no-op pluginkit without enabled readback

    def test_b11_04_dev_installer_rejects_zero_exit_noop_pluginkit(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-04-') as d:
            tmp = Path(d)
            apps = tmp / 'apps'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop_pk = tmp / 'pk-noop'
            # Exits 0 on -e use, but -m STILL reports disabled (`-`)!
            appex = apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
            noop_pk.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-m" ]; then echo "-    com.xykong.Markdown.QuickLook(1.0.1) Path = {appex}"; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            noop_pk.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            for name in ('qlmanage', 'duti', 'noop'):
                t = tools / name
                t.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                t.chmod(0o755)
            (tools / 'open').write_text(
                '#!/bin/bash\n'
                'ack_file=""; ack_token=""\n'
                'while [ "$#" -gt 0 ]; do\n'
                '  case "$1" in -o|--stdout) ack_file="$2"; shift 2 ;; --env) case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; esac; shift 2 ;; *) shift ;; esac\n'
                'done\n'
                'if [ -n "$ack_file" ] && [ -n "$ack_token" ]; then printf "flux_register_only_ack=%s\\n" "$ack_token" > "$ack_file"; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (tools / 'open').chmod(0o755)
            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                cwd=ROOT,
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(tools / 'noop'),
                    FLUX_PLUGINKIT_BIN=str(noop_pk),
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(res.returncode, 0, 'Zero-exit no-op pluginkit must fail readback verification')
            self.assertIn('did not report enabled (+)', res.stderr)
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'old')

    # MARK: - B11-05 & B11-06: Bounded dev/vendor registration & rollback and lock-ordering proof

    def test_b11_05_b11_06_bounded_hung_commands_and_child_dead_at_first_lock_acquisition(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-05-') as d:
            tmp = Path(d)
            # 1. Stalled pluginkit -a during vendor bundle restore rollback is bounded AND child is dead
            #    the VERY FIRST moment a competing process acquires .flux-install.flock!
            apps_v = tmp / 'apps-v'
            apps_v.mkdir()
            make_disposable_app(apps_v / 'FluxMarkdown.app', marker='old', with_nested=True)
            src_v = make_disposable_app(
                tmp / 'src-v/FluxMarkdown.app',
                marker='new',
                with_nested=True,
                exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 44\n',
            )
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            hung_pid_file = tmp / 'hung-pk-a.pid'
            hung_pk = tmp / 'pk-hung-a'
            hung_pk.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-a" ]; then\n'
                '  trap "" TERM\n'
                f'  echo $$ > "{hung_pid_file}.tmp" && mv "{hung_pid_file}.tmp" "{hung_pid_file}"\n'
                '  sleep 60\n'
                'fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            hung_pk.chmod(0o755)

            lock_file = apps_v / '.flux-install.flock'
            observed_alive_at_unlock = {'checked': False, 'alive': None, 'error': None}
            stop_competitor = threading.Event()

            def competitor():
                try:
                    deadline = time.monotonic() + 15.0
                    while not stop_competitor.is_set() and time.monotonic() < deadline and not hung_pid_file.is_file():
                        time.sleep(0.02)
                    if stop_competitor.is_set() or not hung_pid_file.is_file():
                        observed_alive_at_unlock['error'] = 'hung_pid_file never appeared'
                        return
                    pid_val = int(hung_pid_file.read_text(encoding='utf-8').strip())
                    # R46 F-11: Poll LOCK_EX | LOCK_NB against the original monotonic deadline + stop
                    # event so a stalled lock holder can NEVER block Python test shutdown indefinitely!
                    with lock_file.open('a+b') as fh:
                        acquired = False
                        while not stop_competitor.is_set() and time.monotonic() < deadline:
                            try:
                                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                                acquired = True
                                break
                            except BlockingIOError:
                                time.sleep(0.005)
                        if not acquired:
                            observed_alive_at_unlock['error'] = 'timed out or cancelled waiting for lock'
                            return
                        try:
                            try:
                                os.kill(pid_val, 0)
                                observed_alive_at_unlock['alive'] = True
                            except ProcessLookupError:
                                observed_alive_at_unlock['alive'] = False
                            observed_alive_at_unlock['checked'] = True
                        finally:
                            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
                except Exception as exc:
                    observed_alive_at_unlock['error'] = repr(exc)

            t = threading.Thread(target=competitor)
            t.start()
            t0 = time.monotonic()
            proc = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_v), '--appdir', str(apps_v)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(hung_pk),
                    FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='1',
                ),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                start_new_session=True,
            )
            try:
                out_v, err_v = proc.communicate(timeout=20)
                r_v = subprocess.CompletedProcess(proc.args, proc.returncode, out_v, err_v)
                # Let observer observe the newly released lock before cancelling on stall!
                t.join(timeout=2.0)
            finally:
                stop_competitor.set()
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(proc.pid, sig)
                    except OSError:
                        pass
                    if proc.poll() is not None:
                        break
                    time.sleep(0.05)
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
                t.join(timeout=5)
            elapsed = time.monotonic() - t0
            self.assertFalse(t.is_alive(), 'Competitor observer thread must exit cleanly within deadline')
            self.assertEqual(r_v.returncode, 44, r_v.stdout + r_v.stderr)
            self.assertLess(elapsed, 12.0, f'Hung vendor pluginkit -a must be bounded (took {elapsed:.2f}s)')
            self.assertTrue(observed_alive_at_unlock['checked'], f'Competitor must observe first lock acquisition: {observed_alive_at_unlock} stderr={r_v.stderr}')
            self.assertIs(observed_alive_at_unlock['alive'], False, 'Timed-out child must ALREADY be dead when lock releases')

            # 2. Stalled defaults export in dev installer Step 5b is bounded (does not hang forever).
            apps_d = tmp / 'apps-d'
            apps_d.mkdir()
            make_disposable_app(apps_d / 'FluxMarkdown.app', marker='old', with_nested=True)
            src_d = make_disposable_app(tmp / 'src-d/FluxMarkdown.app', marker='new', with_nested=True)
            state_d = tmp / 'dev.state'
            state_d.write_text('enabled', encoding='utf-8')
            pk_d = make_pluginkit_shim(tmp / 'pk-d', state_d, apps_d / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')
            export_count = tmp / 'dev-exp-count'
            hung_defaults = tmp / 'defaults-hung-second'
            hung_defaults.write_text(
                f'#!/usr/bin/env python3\n'
                f'import pathlib, subprocess, sys, time\n'
                f'cnt = pathlib.Path({str(export_count)!r})\n'
                f'if len(sys.argv) > 1 and sys.argv[1] == "export":\n'
                f'    n = int(cnt.read_text()) + 1 if cnt.exists() else 1\n'
                f'    cnt.write_text(str(n))\n'
                f'    if n >= 2:\n'
                f'        time.sleep(60)\n'
                f'sys.exit(subprocess.run([{str(defaults_shim)!r}] + sys.argv[1:]).returncode)\n',
                encoding='utf-8',
            )
            hung_defaults.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            for name in ('qlmanage', 'duti'):
                tool = tools / name
                tool.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                tool.chmod(0o755)
            (tools / 'open').write_text(
                '#!/bin/bash\n'
                'ack_file=""; ack_token=""\n'
                'while [ "$#" -gt 0 ]; do\n'
                '  case "$1" in -o|--stdout) ack_file="$2"; shift 2 ;; --env) case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; esac; shift 2 ;; *) shift ;; esac\n'
                'done\n'
                'if [ -n "$ack_file" ] && [ -n "$ack_token" ]; then printf "flux_register_only_ack=%s\\n" "$ack_token" > "$ack_file"; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (tools / 'open').chmod(0o755)
            t1 = time.monotonic()
            r_d = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src_d)],
                cwd=ROOT,
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps_d),
                    FLUX_DEFAULTS_BIN=str(hung_defaults),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_d),
                    FLUX_INSTALL_CMD_TIMEOUT_SECONDS='1',
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertLess(time.monotonic() - t1, 12.0, 'Hung dev defaults readback must be bounded')
            self.assertEqual(r_d.returncode, 0, r_d.stdout + r_d.stderr)
            self.assertIn('could not be confirmed', r_d.stdout)

    # MARK: - B11-07: MacPorts exporter archives pinned commit OID even if local tag moved

    def test_b11_07_macports_archives_pinned_commit_despite_moved_tag(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-07-') as d:
            repo = Path(d)
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            shutil.copy(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            (repo / 'scripts/create_macports_tarball.sh').chmod(0o755)
            (repo / '.version').write_text('1.0.1\n', encoding='utf-8')
            (repo / 'project.yml').write_text('name: FluxMarkdown\n', encoding='utf-8')
            (repo / 'web-renderer').mkdir()
            (repo / 'web-renderer/package.json').write_text('{}\n', encoding='utf-8')
            (repo / 'Sources/Markdown').mkdir(parents=True)
            (repo / 'Sources/Markdown/UpdateDelegate.swift').write_text('import Cocoa\n', encoding='utf-8')
            (repo / 'Sources/Markdown/MarkdownApp.swift').write_text('import SwiftUI\n', encoding='utf-8')
            (repo / 'macports').mkdir()
            (repo / 'macports/Portfile').write_text(
                'github.setup xykong flux-markdown 1.0.0 v\n'
                'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
                '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
                '          size 1\n',
                encoding='utf-8',
            )
            (repo / 'marker.txt').write_text('APPROVED-COMMIT\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'approved commit')
            approved_oid = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.0.1', approved_oid)

            # Simulate moving local tag v1.0.1 to a different commit AFTER app packaging!
            (repo / 'marker.txt').write_text('MOVED-TAG-COMMIT\n', encoding='utf-8')
            git_run(repo, 'add', 'marker.txt')
            git_run(repo, 'commit', '-m', 'moved tag commit')
            moved_oid = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-f', 'v1.0.1', moved_oid)

            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / 'build/artifacts/prep-v1.0.1.json').write_text(json.dumps({
                'version': '1.0.1',
                'tag': 'v1.0.1',
                'commit': approved_oid,
            }), encoding='utf-8')

            shims = repo / 'shims'
            shims.mkdir()
            (shims / 'npm').write_text('#!/bin/bash\nmkdir -p dist\nexit 0\n', encoding='utf-8')
            (shims / 'npm').chmod(0o755)
            (shims / 'xcodegen').write_text('#!/bin/bash\nmkdir -p FluxMarkdown.xcodeproj\nexit 0\n', encoding='utf-8')
            (shims / 'xcodegen').chmod(0o755)
            env = clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}')

            # Passing moved_oid MUST be rejected against prep-v1.0.1.json!
            r_bad = subprocess.run(['/bin/bash', 'scripts/create_macports_tarball.sh', '1.0.1', '--commit', moved_oid], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn('does not match frozen prep record', r_bad.stderr)

            # Passing approved_oid archives APPROVED-COMMIT (NOT MOVED-TAG-COMMIT)!
            r_ok = subprocess.run(['/bin/bash', 'scripts/create_macports_tarball.sh', '1.0.1', '--commit', approved_oid], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            import tarfile
            with tarfile.open(repo / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz', 'r:gz') as tf:
                content = tf.extractfile('FluxMarkdown-1.0.1/marker.txt').read().decode('utf-8')
            self.assertEqual(content.strip(), 'APPROVED-COMMIT')

    # MARK: - B11-08 & B11-11: Absolute/symlink DMG path protection, corrupt manifest refusal, and strict manifest-bound checkpoint

    def test_b11_08_b11_11_frozen_dmg_canonical_paths_and_strict_checkpoint_binding(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-08-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir()
            for name in ('create_dmg.sh', 'release-repo-guard.sh', 'release.sh'):
                shutil.copy(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / '.version').write_text('1.0.1\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            dmg = art / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'FROZEN-BYTES')
            mf = art / 'release-manifest-v1.0.1.json'
            mf.write_text(json.dumps({
                'version': '1.0.1',
                'dmg_path': 'build/artifacts/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/FluxMarkdown.dmg': hashlib.sha256(b'FROZEN-BYTES').hexdigest()},
            }), encoding='utf-8')

            # 1. Absolute path spelling AND symlinked parent alias MUST both be refused (B11-08)!
            alias_link = tmp / 'repo-alias'
            alias_link.symlink_to(repo)
            for out_arg in (str(dmg.resolve()), str(alias_link / 'build/artifacts/FluxMarkdown.dmg')):
                r = subprocess.run(['/bin/bash', 'scripts/create_dmg.sh', '--output', out_arg], cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20)
                self.assertNotEqual(r.returncode, 0, f'Must refuse frozen DMG path {out_arg}')
                self.assertIn('Refusing to overwrite', r.stderr)
                self.assertEqual(dmg.read_bytes(), b'FROZEN-BYTES')

            # 2. Conflicting checkpoint digest + obsolete unbound status text MUST still refuse BOTH create_dmg.sh and release.sh (B11-11)!
            (art / 'publication-checkpoint-v1.0.1.json').write_text(json.dumps({
                'version': '1.0.1',
                'manifest_sha256': '0' * 64,
                'github': 'complete',
                'sparkle': 'complete',
            }), encoding='utf-8')
            (art / 'publication-status-v1.0.1.txt').write_text('github=complete sparkle=complete homebrew=complete (v1.0.1)\n', encoding='utf-8')
            r_cp_dmg = subprocess.run(['/bin/bash', 'scripts/create_dmg.sh', '--output', str(dmg.resolve())], cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_cp_dmg.returncode, 0, 'Conflicting checkpoint digest must not unlock frozen DMG')

            gh_stub = tmp / 'gh'
            gh_stub.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            gh_stub.chmod(0o755)
            r_cp_rel = subprocess.run(
                ['/bin/bash', 'scripts/release.sh', 'minor'],
                cwd=repo,
                env=clean_git_env(PATH=f'{tmp}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_cp_rel.returncode, 0)
            self.assertIn('does not verify completion of current manifest', r_cp_rel.stderr)

            # 3. Unreadable manifest MUST refuse standalone create_dmg.sh (B11-08)!
            mf.write_text('{CORRUPT-MANIFEST', encoding='utf-8')
            r_corrupt = subprocess.run(['/bin/bash', 'scripts/create_dmg.sh', '--output', str(art / 'other.dmg')], cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_corrupt.returncode, 0)
            self.assertIn('Unreadable release manifest', r_corrupt.stderr)

    # MARK: - B11-09: Persistent busy DMG detach failure propagates nonzero and retains backing image/work dir

    def test_b11_09_busy_dmg_detach_fails_old_version_fixture_and_keeps_work_dir(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-09-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FixtureSource/FluxMarkdown.app', version='1.44.761', build='761', with_nested=False)
            fake_dmg = tmp / 'old.dmg'
            fake_dmg.write_bytes(b'fake-dmg')
            shims = tmp / 'shims'
            shims.mkdir()
            # Mock hdiutil: attach populates mountpoint with valid FluxMarkdown.app, detach ALWAYS fails (busy)!
            (shims / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  shift\n'
                f'  while [ "$#" -gt 0 ]; do\n'
                f'    if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi\n'
                f'  done\n'
                f'  /usr/bin/ditto "{app}" "$mp/FluxMarkdown.app"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then exit 1; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'hdiutil').chmod(0o755)
            # Speed up bounded detach retries in test via sleep shim
            (shims / 'sleep').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (shims / 'sleep').chmod(0o755)

            work_parent = tmp / "tmp with space and 'quote'"
            work_parent.mkdir()
            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--version', '1.44.761', '--local-dmg', str(fake_dmg)],
                env=clean_git_env(PATH=f'{shims}:/usr/bin:/bin:/usr/sbin:/sbin', TMPDIR=str(work_parent)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(res.returncode, 0, 'Persistent busy detach must fail test-update-from-old-version.sh')
            self.assertIn('Failed to detach DMG mount', res.stderr)
            created_dirs = list(work_parent.glob('flux-old-version-test.*'))
            self.assertEqual(len(created_dirs), 1, 'Work dir containing busy mount must NOT be rm -rf deleted')
            self.assertTrue((created_dirs[0] / 'mount/FluxMarkdown.app').is_dir())
            # Also verify verify-release-entitlements.sh explicitly detaches (passing mount, snapshot, and device) before printing success!
            vre_src = (ROOT / 'scripts/verify-release-entitlements.sh').read_text(encoding='utf-8')
            self.assertIn('detach_dmg_mount_verified "${cleanup_mount:-}" "${cleanup_dmg_snapshot:-}" "${cleanup_dev:-}"', vre_src)
            self.assertLess(vre_src.index('refusing to report clean verification'), vre_src.index('Release artifact verified across all bundles'))

    # MARK: - B11-10, B11-12, B11-15: Monotonic checkpoints, immutable-ID draft repair guard, and canonical tap pinning

    def test_b11_10_b11_12_b11_15_publish_release_hardening(self):
        # Load PublicationTests helper setup by creating a compact isolated publish fixture.
        spec = importlib.util.spec_from_file_location('release_pub_tests', ROOT / 'scripts/tests/release-publication.test.py')
        pub_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pub_mod)

        # 1. B11-10: Retry with already-complete GitHub + Sparkle checkpoint failing at push MUST NOT downgrade Sparkle!
        t1 = pub_mod.PublicationTests()
        t1.setUp()
        try:
            t1.seed_mock_release(release_id=777, draft=False, assets=['FluxMarkdown.dmg', 'FluxMarkdown-1.0.1-macports-source.tar.gz'])
            art = t1.root / 'build/artifacts'
            mf_sha = hashlib.sha256((art / 'release-manifest-v1.0.1.json').read_bytes()).hexdigest()
            cp = art / 'publication-checkpoint-v1.0.1.json'
            cp.write_text(json.dumps({
                'version': '1.0.1',
                'manifest_sha256': mf_sha,
                'github': 'complete',
                'sparkle': 'complete',
                'homebrew': 'pending',
            }), encoding='utf-8')
            vstatus = art / 'publication-status-v1.0.1.txt'
            vstatus.write_text('github=complete sparkle=complete homebrew=pending (v1.0.1)\n', encoding='utf-8')
            res_fail = t1.run_publish({'FAIL_PUSH': '1'})
            self.assertNotEqual(res_fail.returncode, 0)
            cp_after = json.loads(cp.read_text(encoding='utf-8'))
            self.assertEqual(cp_after['github'], 'complete')
            self.assertEqual(cp_after['sparkle'], 'complete', 'Failed retry must NOT downgrade sparkle=complete back to pending')
            self.assertIn('sparkle=complete', vstatus.read_text(encoding='utf-8'))
        finally:
            t1.tmp.cleanup()

        # 2. B11-12: Draft promoted concurrently between initial view and repair MUST abort with zero PATCH/POST!
        t2 = pub_mod.PublicationTests()
        t2.setUp()
        try:
            t2.seed_mock_release(release_id=777, draft=True, assets=['FluxMarkdown.dmg'])
            # Clear body too so BOTH notes repair and asset upload are needed.
            st_path = t2.root / 'mock_release_state.json'
            st = json.loads(st_path.read_text(encoding='utf-8'))
            st['body'] = ''
            st_path.write_text(json.dumps(st), encoding='utf-8')
            # Wrap bin/gh so right after `release view`, the release flips to draft=False before repair runs!
            orig_gh = t2.root / 'bin/gh'
            race_bin = t2.root / 'race-gh-bin'
            race_bin.mkdir()
            (race_bin / 'gh').write_text(
                f'#!/bin/bash\n'
                f'"{orig_gh}" "$@"\n'
                f'rc=$?\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ] && [ "$rc" -eq 0 ]; then\n'
                f'  python3 -c "import json,pathlib; p=pathlib.Path({str(st_path)!r}); d=json.loads(p.read_text()); d[\'draft\']=False; p.write_text(json.dumps(d))"\n'
                f'fi\n'
                f'exit "$rc"\n',
                encoding='utf-8',
            )
            (race_bin / 'gh').chmod(0o755)
            r_race = t2.run_publish({'PATH': f'{race_bin}:{t2.env["PATH"]}'})
            self.assertNotEqual(r_race.returncode, 0)
            self.assertIn('no longer a draft', r_race.stderr)
            gh_log = (t2.root / 'gh.log').read_text(encoding='utf-8')
            self.assertNotIn('-X PATCH', gh_log)
            self.assertNotIn('-X POST', gh_log)
        finally:
            t2.tmp.cleanup()

        # 3. B11-15: Formal publisher rejects FLUX_ALLOW_LOCAL_TAP_ORIGIN=1, alternate HOMEBREW_TAP_REPO, and foreign tap origin!
        t3 = pub_mod.PublicationTests()
        t3.setUp()
        try:
            r_local = t3.run_publish({'FLUX_ALLOW_LOCAL_TAP_ORIGIN': '1'})
            self.assertNotEqual(r_local.returncode, 0)
            self.assertIn('FLUX_ALLOW_LOCAL_TAP_ORIGIN=1 is forbidden', r_local.stderr)

            r_alt = t3.run_publish({'HOMEBREW_TAP_REPO': 'other/homebrew-tap'})
            self.assertNotEqual(r_alt.returncode, 0)
            self.assertIn('Alternate HOMEBREW_TAP_REPO', r_alt.stderr)

            bad_tap = t3.root / 'foreign-tap'
            bad_tap.mkdir()
            git_run(bad_tap, 'init', '-b', 'master')
            git_run(bad_tap, 'remote', 'add', 'origin', 'https://github.com/other/homebrew-tap.git')
            r_tap = t3.run_publish({'HOMEBREW_TAP_DIR': str(bad_tap)})
            self.assertNotEqual(r_tap.returncode, 0)
            self.assertIn('does not match target repository', r_tap.stderr)
        finally:
            t3.tmp.cleanup()

    # MARK: - B11-13: Standalone fenced command blocks in CHANGELOG survive extraction and Sparkle parity

    def test_b11_13_render_release_notes_preserves_standalone_fenced_command_blocks(self):
        changelog = (
            '# Changelog\n\n'
            '## [Unreleased]\n\n'
            '- **Fixed**: Refreshed Quick Look plugin registration.\n\n'
            '```bash\n'
            'brew update && brew upgrade --cask flux-markdown\n'
            '```\n\n'
            '## [1.0.0] - 2026-01-01\n\n'
            '- Initial release.\n'
        )
        with tempfile.TemporaryDirectory(prefix='flux-b11-13-') as d:
            tmp = Path(d)
            cl = tmp / 'CHANGELOG.md'
            out_cl = tmp / 'CHANGELOG.bumped.md'
            notes = tmp / 'notes.md'
            cl.write_text(changelog, encoding='utf-8')
            r_ext = subprocess.run(
                ['node', str(ROOT / 'scripts/render-release-notes.cjs'), '--extract-unreleased', str(cl), '1.1.0', '2026-12-22', str(out_cl)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ext.returncode, 0, r_ext.stderr)
            notes.write_text(r_ext.stdout, encoding='utf-8')
            self.assertIn('```bash\nbrew update && brew upgrade --cask flux-markdown\n```', r_ext.stdout)

            r_par = subprocess.run(
                ['node', str(ROOT / 'scripts/render-release-notes.cjs'), '--verify-parity', str(notes), str(out_cl), '1.1.0'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_par.returncode, 0, r_par.stdout + r_par.stderr)

            r_html = subprocess.run(
                ['node', str(ROOT / 'scripts/render-release-notes.cjs'), str(out_cl), '1.1.0'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_html.returncode, 0, r_html.stderr)
            self.assertIn('brew update &amp;&amp; brew upgrade --cask flux-markdown', r_html.stdout)

    # MARK: - B11-14: Commented <language> never absorbs inserted or replaced Sparkle item

    def test_b11_14_write_appcast_item_ignores_commented_language(self):
        import xml.etree.ElementTree as ET
        ns = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
        item_xml = (
            '    <item>\n'
            '      <title>Version 1.2.3</title>\n'
            '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>\n'
            '      <pubDate>Mon, 22 Dec 2026 01:00:00 +0000</pubDate>\n'
            '      <description><![CDATA[<p>Release 1.2.3</p>]]></description>\n'
            '      <sparkle:version>3</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>\n'
            '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
            '      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" '
            'sparkle:edSignature="sig3" length="200" type="application/octet-stream"/>\n'
            '    </item>\n'
        )
        clean_env = {
            k: v for k, v in os.environ.items()
            if k != 'APPCAST_DIGEST_OUT' and not k.startswith('FLUX_TEST_APPCAST_')
        }
        with tempfile.TemporaryDirectory(prefix='flux-b11-14-') as d:
            appcast = Path(d) / 'appcast.xml'
            appcast.write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                f'<rss version="2.0" xmlns:sparkle="{ns}">\n'
                '  <channel>\n'
                '    <!-- Example: <language>en-US</language> -->\n'
                '    <language>zh-CN</language>\n'
                '  </channel>\n'
                '</rss>\n',
                encoding='utf-8',
            )
            # First insert AND replacement must both leave exactly 1 active ./channel/item outside the comment!
            for _attempt in range(2):
                r = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(appcast), '1.2.3'],
                    input=item_xml, env=clean_env, text=True, capture_output=True, timeout=15,
                )
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                root = ET.fromstring(appcast.read_text(encoding='utf-8'))
                items = root.findall('./channel/item')
                self.assertEqual(len(items), 1, f'Expected 1 active item outside comment: {appcast.read_text()}')
                self.assertEqual(items[0].findtext(f'{{{ns}}}shortVersionString'), '1.2.3')
                self.assertIn('<!-- Example: <language>en-US</language> -->', appcast.read_text(encoding='utf-8'))

    # MARK: - B11-16, B11-17, B11-31, B11-32: Homebrew tap pre-write unpushed guard, pre-push blob check, temp cleanup & path quoting

    def test_b11_16_b11_17_b11_31_b11_32_homebrew_tap_hardening(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-16-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            (repo / 'scripts/homebrew').mkdir(parents=True)
            for name in ('update-homebrew-cask.sh', 'release-repo-guard.sh'):
                shutil.copy(ROOT / 'scripts' / name, repo / 'scripts' / name)
            shutil.copy(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'build/artifacts').mkdir(parents=True)
            dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
            dmg.write_bytes(b'dummy-dmg')

            app_fixture = make_disposable_app(tmp / 'dmg-app/FluxMarkdown.app', version='1.2.3', build='3', with_nested=False)
            shims = tmp / 'shims'
            shims.mkdir()
            hdiutil_state = tmp / 'hdiutil-attached.state'
            (shims / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'STATE="{hdiutil_state}"\n'
                f'if [ "$1" = "imageinfo" ]; then exit 0; fi\n'
                f'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "$STATE" ]; then\n'
                f'    IFS=$\'\\t\' read -r st_dmg st_mp < "$STATE"\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>%s</string><key>system-entities</key><array><dict><key>mount-point</key><string>%s</string></dict></array></dict></array></dict></plist>\\n\' "$st_dmg" "$st_mp"\n'
                f'  else\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\\n\'\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  dmg="$2"; mp=""\n'
                f'  while [ "$#" -gt 0 ]; do\n'
                f'    if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi\n'
                f'  done\n'
                f'  /usr/bin/ditto "{app_fixture}" "$mp/FluxMarkdown.app"\n'
                f'  printf "#!/bin/bash\\nexit 0\\n" > "$mp/install-flux-markdown.sh"\n'
                f'  chmod +x "$mp/install-flux-markdown.sh"\n'
                f'  printf "%s\\t%s\\n" "$dmg" "$mp" > "$STATE"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then rm -rf "$2"/* 2>/dev/null || true; rm -f "$STATE"; exit 0; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'hdiutil').chmod(0o755)

            origin_bare = tmp / 'origin.git'
            git_run(tmp, 'init', '--bare', str(origin_bare))
            # Path containing BOTH space and apostrophe for B11-32!
            tap = tmp / "my tap's dir"
            tap.mkdir()
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 'test@example.com')
            git_run(tap, 'config', 'user.name', 'Test')
            git_run(tap, 'remote', 'add', 'origin', str(origin_bare))
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            orig_tap = 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ('0' * 64) + '"\n  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n  livecheck do\n    url "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml"\n  end\nend\n'
            orig_off = 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ('0' * 64) + '"\n  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n  livecheck do\n    url :stable\n  end\nend\n'
            (tap / 'Casks/flux-markdown.rb').write_text(orig_tap, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(orig_off, encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')
            git_run(tap, 'push', '-u', 'origin', 'master')
            base_oid = git_run(tap, 'rev-parse', 'HEAD')

            private_tmp = tmp / 'private-tmp'
            private_tmp.mkdir()
            base_env = clean_git_env(
                PATH=f'{shims}:{os.environ["PATH"]}',
                TMPDIR=str(private_tmp),
                HOMEBREW_TAP_DIR=str(tap),
                FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
            )

            # 1. B11-31: Malformed official draft fails AND leaves ZERO temp digest files in private TMPDIR!
            (tap / 'Drafts/flux-markdown-official.rb').write_text('cask "flux-markdown" do\nend\n', encoding='utf-8')
            git_run(tap, 'add', 'Drafts/flux-markdown-official.rb')
            git_run(tap, 'commit', '-m', 'bad draft')
            git_run(tap, 'push', 'origin', 'master')
            before_tmp = set(private_tmp.iterdir())
            r_bad = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=dict(base_env, CI='1'), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertEqual(set(private_tmp.iterdir()), before_tmp, f'Temp digest file leaked: {set(private_tmp.iterdir()) - before_tmp}')

            # Restore valid draft & sync origin
            git_run(tap, 'reset', '--hard', base_oid)
            git_run(tap, 'push', '--force', 'origin', 'master')

            # 2. B11-16: Unpushed local commit refuses BEFORE mutating either cask file!
            (tap / 'Casks/unrelated.rb').write_text('# unrelated\n', encoding='utf-8')
            git_run(tap, 'add', 'Casks/unrelated.rb')
            git_run(tap, 'commit', '-m', 'unpushed local')
            r_unp = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=dict(base_env, CI='1'), capture_output=True, text=True, timeout=20)
            self.assertEqual(r_unp.returncode, 1)
            self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'), orig_tap, 'Tap cask must stay unmodified on unpushed refusal')
            self.assertEqual((tap / 'Drafts/flux-markdown-official.rb').read_text(encoding='utf-8'), orig_off, 'Official draft must stay unmodified on unpushed refusal')
            self.assertEqual(git_run(tap, 'status', '--porcelain', '--untracked-files=no'), '')

            # Reset back to origin/master for B11-32 and B11-17
            git_run(tap, 'reset', '--hard', base_oid)

            # 3. B11-32 & B22-37: Non-interactive exit 2 prints properly %q-quoted guarded continuation command for space+apostrophe dir!
            r_ci = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=dict(base_env, CI='1'), capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ci.returncode, 2, r_ci.stdout + r_ci.stderr)
            resume_lines = [ln.strip() for ln in r_ci.stdout.splitlines() if '--resume-manual' in ln]
            self.assertEqual(len(resume_lines), 1, f'Expected manual --resume-manual line in: {r_ci.stdout}')
            self.assertIn('HOMEBREW_TAP_DIR=', resume_lines[0])
            # Parse printed shell snippet with `bash -n` to prove valid syntax!
            manual_idx = r_ci.stdout.index(resume_lines[0])
            chk_syntax = subprocess.run(['/bin/bash', '-n'], input=r_ci.stdout[manual_idx:], text=True, capture_output=True)
            self.assertEqual(chk_syntax.returncode, 0, f'Printed manual commands have shell syntax error: {chk_syntax.stderr}')

            # Reset worktree and test B11-17 & B12-01: pre-commit hook mutating cask MUST abort BEFORE push!
            # Remove CI ONLY in the interactive PTY driver env so GitHub Actions (CI=true) exercises the real prompt!
            git_run(tap, 'checkout', '--', '.')
            hook_ran = tmp / 'hook-ran.marker'
            hook = tap / '.git/hooks/pre-commit'
            hook.write_text(
                f'#!/bin/bash\n'
                f'touch "{hook_ran}"\n'
                f'echo "# hook formatted" >> Casks/flux-markdown.rb\n'
                f'git add Casks/flux-markdown.rb\n',
                encoding='utf-8',
            )
            hook.chmod(0o755)
            pty_driver = (
                'import os, pty, select, subprocess, sys\n'
                'master, slave = pty.openpty()\n'
                'p = subprocess.Popen(["/bin/bash", "scripts/update-homebrew-cask.sh", "1.2.3"], '
                'stdin=slave, stdout=slave, stderr=slave, close_fds=True)\n'
                'os.close(slave)\n'
                'buf = b""\n'
                'sent = False\n'
                'while True:\n'
                '    r, _, _ = select.select([master], [], [], 0.2)\n'
                '    if r:\n'
                '        try:\n'
                '            chunk = os.read(master, 4096)\n'
                '        except OSError:\n'
                '            break\n'
                '        if not chunk:\n'
                '            break\n'
                '        buf += chunk\n'
                '        if not sent and b"Commit and push changes?" in buf:\n'
                '            os.write(master, b"y\\n")\n'
                '            sent = True\n'
                '    elif p.poll() is not None:\n'
                '        break\n'
                'os.close(master)\n'
                'sys.stdout.buffer.write(buf)\n'
                'sys.exit(p.wait())\n'
            )
            interactive_env = {k: v for k, v in base_env.items() if k != 'CI'}
            r_hook = subprocess.run([sys.executable, '-c', pty_driver], cwd=repo, env=interactive_env, capture_output=True, text=True, timeout=30)
            self.assertIn('Commit and push changes?', r_hook.stdout + r_hook.stderr, 'Interactive TTY prompt must have been reached even under CI=true')
            # B11-17 & B29-04: Interactive commit now uses an isolated scratch index + `git commit-tree`
            # + `index.lock` sync (never unlocked porcelain `git add`/`git commit`), so a mutating
            # pre-commit hook can NEVER alter the committed cask bytes pushed to origin!
            self.assertEqual(r_hook.returncode, 0, f'Isolated-index interactive commit should succeed cleanly without running mutating hook: {r_hook.stdout}\n{r_hook.stderr}')
            self.assertFalse(hook_ran.is_file(), 'Isolated plumbing commit must bypass mutating pre-commit hook')
            pushed_cask = git_run(origin_bare, 'show', 'refs/heads/master:Casks/flux-markdown.rb')
            self.assertNotIn('# hook formatted', pushed_cask, 'Mutating pre-commit hook bytes must never reach origin')
            self.assertIn('version "1.2.3"', pushed_cask)

            # Also check B11-32 for test-update-simple.sh with space + apostrophe TMPDIR!
            r_simple = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(app_fixture), '0.0.1', '1'],
                env=clean_git_env(TMPDIR=str(tap)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_simple.returncode, 0, r_simple.stdout + r_simple.stderr)
            cmd_lines = [ln.strip() for ln in r_simple.stdout.splitlines() if ln.strip().startswith(('open ', 'rm -rf '))]
            self.assertEqual(len(cmd_lines), 2, r_simple.stdout)
            for cln in cmd_lines:
                syn = subprocess.run(['/bin/bash', '-n'], input=cln + '\n', text=True, capture_output=True)
                self.assertEqual(syn.returncode, 0, f'Invalid shell quoting in {cln}: {syn.stderr}')
                # Clean up generated disposable work dir
                if cln.startswith('rm -rf '):
                    parsed_tokens = shlex.split(cln)
                    shutil.rmtree(parsed_tokens[2], ignore_errors=True)

    # MARK: - B11-17 & B11-18: submit-to-homebrew.sh runs online audit on reused branch and checks committed blob

    def test_b11_17_b11_18_submit_to_homebrew_reused_branch_audit_and_committed_blob(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-18-') as d:
            tmp = Path(d)
            repo = tmp / 'flux-markdown'
            tap = tmp / 'homebrew-tap'
            (repo / 'scripts').mkdir(parents=True)
            (tap / 'Drafts').mkdir(parents=True)
            for name in ('submit-to-homebrew.sh', 'release-repo-guard.sh'):
                shutil.copy(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            dmg_bytes = b'signed-dmg-bytes'
            dmg_sha = hashlib.sha256(dmg_bytes).hexdigest()
            cask_text = (
                'cask "flux-markdown" do\n'
                '  version "1.2.3"\n'
                f'  sha256 "{dmg_sha}"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  livecheck do\n'
                '    url :stable\n'
                '  end\n'
                'end\n'
            )
            (tap / 'Drafts/flux-markdown-official.rb').write_text(cask_text, encoding='utf-8')

            # Build real local upstream and fork repos with an existing matching branch `add-flux-markdown-1.2.3`!
            upstream_bare = tmp / 'upstream.git'
            fork_bare = tmp / 'fork.git'
            seed = tmp / 'seed'
            git_run(tmp, 'init', '--bare', str(upstream_bare))
            git_run(tmp, 'init', '--bare', str(fork_bare))
            git_run(tmp, 'init', '-b', 'master', str(seed))
            git_run(seed, 'config', 'user.email', 'test@example.com')
            git_run(seed, 'config', 'user.name', 'Test')
            (seed / 'README.md').write_text('upstream\n', encoding='utf-8')
            git_run(seed, 'add', '.')
            git_run(seed, 'commit', '-m', 'upstream init')
            git_run(seed, 'remote', 'add', 'upstream', str(upstream_bare))
            git_run(seed, 'remote', 'add', 'fork', str(fork_bare))
            git_run(seed, 'push', 'upstream', 'master')
            git_run(seed, 'push', 'fork', 'master')
            git_run(seed, 'checkout', '-b', 'add-flux-markdown-1.2.3')
            (seed / 'Casks/f').mkdir(parents=True)
            (seed / 'Casks/f/flux-markdown.rb').write_text(cask_text, encoding='utf-8')
            git_run(seed, 'add', 'Casks/f/flux-markdown.rb')
            git_run(seed, 'commit', '-m', 'Add flux-markdown')
            git_run(seed, 'push', 'fork', 'add-flux-markdown-1.2.3')

            app_fixture = make_disposable_app(tmp / 'app/FluxMarkdown.app', version='1.2.3', build='3', with_nested=False)
            shims = tmp / 'shims'
            shims.mkdir()
            pr_log = tmp / 'pr-create.log'
            audit_log = tmp / 'audit.log'
            (shims / 'curl').write_text(
                f'#!/bin/bash\n'
                f'while [ "$#" -gt 0 ]; do\n'
                f'  if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi\n'
                f'done\n'
                f'printf "%s" "signed-dmg-bytes" > "$out"\n',
                encoding='utf-8',
            )
            hdiutil_state = tmp / 'hdiutil-submit-attached.state'
            (shims / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'STATE="{hdiutil_state}"\n'
                f'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "$STATE" ]; then\n'
                f'    IFS=$\'\\t\' read -r st_dmg st_mp < "$STATE"\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>%s</string><key>system-entities</key><array><dict><key>mount-point</key><string>%s</string></dict></array></dict></array></dict></plist>\\n\' "$st_dmg" "$st_mp"\n'
                f'  else\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\\n\'\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  dmg="$2"; mp=""\n'
                f'  while [ "$#" -gt 0 ]; do\n'
                f'    if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi\n'
                f'  done\n'
                f'  /usr/bin/ditto "{app_fixture}" "$mp/FluxMarkdown.app"\n'
                f'  printf "%s\\t%s\\n" "$dmg" "$mp" > "$STATE"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then rm -rf "$2"/* 2>/dev/null || true; rm -f "$STATE"; exit 0; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'codesign').write_text('#!/bin/bash\necho "Authority=Developer ID Application: Test"\nexit 0\n', encoding='utf-8')
            (shims / 'spctl').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (shims / 'xcrun').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            # Failing `brew audit` MUST stop PR creation even when reusing an existing fork branch!
            (shims / 'brew').write_text(
                f'#!/bin/bash\n'
                f'echo "$*" >> "{audit_log}"\n'
                f'if [ "$1" = "audit" ]; then echo "audit failed" >&2; exit 1; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "user" ]; then echo "testuser"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [[ "$*" == *"repos/Homebrew/homebrew-cask/pulls"* ]]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then exit 0; fi\n'
                f'if [ "$1" = "repo" ] && [ "$2" = "clone" ]; then git clone "{fork_bare}" "$4"; exit 0; fi\n'
                f'if [ "$1" = "pr" ] && [ "$2" = "list" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "pr" ] && [ "$2" = "create" ]; then echo "$*" >> "{pr_log}"; echo "https://pr"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            real_git = shutil.which('git')
            # Redirect upstream URL fetch to local bare upstream repo while keeping URL validation exact!
            (shims / 'git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "fetch" ] && [ "$2" = "upstream" ]; then exec "{real_git}" fetch "{upstream_bare}" master:refs/remotes/upstream/master; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            for s in shims.iterdir():
                s.chmod(0o755)

            res = subprocess.run(
                ['/bin/bash', 'scripts/submit-to-homebrew.sh'],
                cwd=repo,
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(res.returncode, 0, 'Failing brew audit on reused fork branch MUST prevent PR creation')
            self.assertIn('audit --cask --new --online Casks/f/flux-markdown.rb', audit_log.read_text(encoding='utf-8'))
            self.assertFalse(pr_log.exists(), 'PR must NOT be created when audit fails on reused branch')
            # Verify B11-17 & B32-16 unified pre-push committed blob check is present in submit-to-homebrew.sh
            submit_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
            self.assertIn('git show "${head_oid}:Casks/f/flux-markdown.rb"', submit_src)
            self.assertIn('validate_homebrew_cask_commit "$UPSTREAM_MASTER_OID" "$COMMIT_OID"', submit_src)

    # MARK: - B11-19 & B11-20: delete_release.sh protects recreated release reusing tag & reconciles unresolved journals

    def test_b11_19_b11_20_delete_release_recreated_release_and_unresolved_retry(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-19-') as d:
            root = Path(d)
            git_run(root, 'init', '-b', 'master')
            git_run(root, 'config', 'user.email', 'test@example.com')
            git_run(root, 'config', 'user.name', 'Test')
            git_run(root, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (root / 'scripts').mkdir()
            for name in ('delete_release.sh', 'release-repo-guard.sh'):
                shutil.copy(ROOT / 'scripts' / name, root / 'scripts' / name)
            (root / 'README.md').write_text('hi\n', encoding='utf-8')
            git_run(root, 'add', '.')
            git_run(root, 'commit', '-m', 'init')
            git_run(root, 'tag', 'v1.0.1')
            tag_oid = git_run(root, 'rev-parse', 'refs/tags/v1.0.1')

            (root / 'bin').mkdir()
            real_git = shutil.which('git')
            push_log = root / 'push.log'
            tag_del = root / 'remote-tag-deleted'
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ]; then\n'
                f'  if [ -f "{tag_del}" ]; then exit 0; fi\n'
                f'  printf "%s\\trefs/tags/v1.0.1\\n" "{tag_oid}"; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "push" ]; then echo "$*" >> "{push_log}"; if [ "${{KEEP_REMOTE_TAG:-0}}" != "1" ]; then touch "{tag_del}"; fi; exit 0; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)

            # 1. B11-19: Old release 777 deletes (404), then NEW release 999 appears on tag v1.0.1 before tag delete!
            del_777 = root / 'del-777'
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{del_777}" ]; then echo \'{{"databaseId":999,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master"}}\'; exit 0; fi\n'
                f'  echo \'{{"databaseId":777,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master","body":"OLD","assets":[]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/777" ]; then\n'
                f'  if [ -f "{del_777}" ]; then printf "HTTP/2.0 404\\r\\n\\r\\n{{\\"status\\":\\"404\\"}}\\n"; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi\n'
                f'  echo \'{{"id":777,"tag_name":"v1.0.1","draft":false,"body":"OLD","assets":[]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{del_777}"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            env = clean_git_env(PATH=f'{root / "bin"}:{os.environ["PATH"]}')
            r_recreated = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_recreated.returncode, 0, 'Recreated release 999 on v1.0.1 MUST stop tag deletion')
            self.assertFalse(push_log.exists(), 'Must NOT push-delete remote tag used by recreated release 999')
            self.assertEqual(git_run(root, 'rev-parse', '--verify', 'refs/tags/v1.0.1'), tag_oid)

            # 2. B11-20: DELETE transport error -> journal records unknown -> retry reconciles immutable ID (502 stays unknown; 404 completes)!
            rec_path = root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json'
            rec_path.unlink()
            mode_file = root / 'gh-mode'
            mode_file.write_text('delete-fail', encoding='utf-8')
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'mode=$(cat "{mode_file}")\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ "$mode" = "delete-fail" ]; then echo \'{{"databaseId":888,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master","body":"SAVED","assets":[]}}\'; exit 0; fi\n'
                f'  echo "release not found" >&2; exit 1\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/888" ]; then\n'
                f'  if [ "$mode" = "delete-fail" ]; then echo \'{{"id":888,"tag_name":"v1.0.1","draft":false,"body":"SAVED","assets":[]}}\'; exit 0; fi\n'
                f'  if [ "$mode" = "reconcile-502" ]; then printf "HTTP/2.0 502\\r\\n\\r\\nBad Gateway\\n"; echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; fi\n'
                f'  printf "HTTP/2.0 404\\r\\n\\r\\n{{\\"status\\":\\"404\\"}}\\n"; echo "gh: Not Found (HTTP 404)" >&2; exit 1\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then echo "connection reset" >&2; exit 1; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            r_err = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_err.returncode, 0)
            rec1 = json.loads(rec_path.read_text(encoding='utf-8'))
            self.assertEqual(rec1['steps']['github_release'], 'unknown', 'DELETE transport failure must record unknown')

            # Retry WITHOUT deleting journal while GET /releases/888 returns 502 -> stays unknown, zero tag delete!
            mode_file.write_text('reconcile-502', encoding='utf-8')
            r_502 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_502.returncode, 0)
            rec2 = json.loads(rec_path.read_text(encoding='utf-8'))
            self.assertEqual(rec2['steps']['github_release'], 'unknown', 'Retry must NOT turn unknown into skipped when reconcile is inconclusive')
            self.assertFalse(push_log.exists())

            # Retry when GET /releases/888 returns definite 404 -> advances to deleted and cleans tags!
            mode_file.write_text('reconcile-404', encoding='utf-8')
            r_404 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=20)
            self.assertEqual(r_404.returncode, 0, r_404.stdout + r_404.stderr)
            rec3 = json.loads(rec_path.read_text(encoding='utf-8'))
            self.assertEqual(rec3['steps']['github_release'], 'deleted')
            self.assertEqual(rec3['steps']['remote_tag'], 'deleted')
            self.assertEqual(rec3['steps']['local_tag'], 'deleted')

    # MARK: - B11-23, B11-24, B11-25: Diagnostics subshell timeout, PPID mismatch guard, and nonce fixture

    def test_b11_23_b11_24_b11_25_diagnostics_hardening(self):
        with tempfile.TemporaryDirectory(prefix='flux-b11-23-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            # 1. B11-23 & B12-31: Hanging pluginkit inside `registrations=$(run_bounded_output ...)`
            #    injected through FLUX_DIAG_PLUGINKIT_BIN; verify shim started, timed out, and exited!
            shim_started = tmp / 'pk-shim-started'
            shim_pid_file = tmp / 'pk-shim.pid'
            hung_pk = tmp / 'hung-pluginkit'
            hung_pk.write_text(
                f'#!/bin/bash\n'
                f'echo $$ > "{shim_pid_file}.tmp" && mv "{shim_pid_file}.tmp" "{shim_pid_file}"\n'
                f'touch "{shim_started}"\n'
                f'sleep 30\n',
                encoding='utf-8',
            )
            hung_pk.chmod(0o755)
            t0 = time.monotonic()
            r_diag = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook.sh'), '--app', str(app)],
                env=clean_git_env(FLUX_DIAG_CMD_TIMEOUT='1', FLUX_DIAG_PLUGINKIT_BIN=str(hung_pk)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_diag.returncode, 0, r_diag.stdout + r_diag.stderr)
            self.assertLess(time.monotonic() - t0, 8.0, 'Captured hanging pluginkit query must not hang past timeout')
            self.assertTrue(shim_started.is_file(), 'Hanging pluginkit shim must actually have been invoked')
            self.assertIn('extension_registrations=unavailable', r_diag.stdout, 'Timed-out pluginkit query must report unavailable')
            shim_pid = int(shim_pid_file.read_text(encoding='utf-8').strip())
            # Confirm timed-out pluginkit child actually exited (not orphaned).
            dead_dl = time.monotonic() + 3.0
            while time.monotonic() < dead_dl:
                try:
                    os.kill(shim_pid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    break
            with self.assertRaises(ProcessLookupError, msg='Hanging pluginkit child must have exited after timeout'):
                os.kill(shim_pid, 0)

            # 2. B11-24 & B12-46: Changed parent PID with canonicalized whitespace & LC_ALL=C start time
            #    must NOT kill target and MUST record unresolved ownership / PPID mismatch!
            sleeper = subprocess.Popen(['/bin/sleep', '30'])
            try:
                lstart = ' '.join(
                    subprocess.check_output(['/bin/ps', '-p', str(sleeper.pid), '-o', 'lstart='], env=dict(os.environ, LC_ALL='C'), text=True).split()
                )
                safe_u = tmp / 'safe-u'
                safe_u.mkdir()
                u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
                u_helper = u_src[u_src.index('PS_BIN='):u_src.index('process_snapshot()')]
                subprocess.run(
                    ['/bin/bash', '-c', f'safe={shlex.quote(str(safe_u))}\n{u_helper}\nstop_tree {sleeper.pid} {shlex.quote(lstart)} 1'],
                    env=clean_git_env(LC_ALL='C'),
                    check=True, capture_output=True, text=True, timeout=10,
                )
                self.assertIsNone(sleeper.poll(), 'diagnose-update.sh stop_tree must NOT signal a process whose PPID mismatches')
                self.assertIn('unresolvedCleanupOwnership=true', (safe_u / 'session.txt').read_text(encoding='utf-8'))

                safe_q = tmp / 'safe-q'
                safe_q.mkdir()
                q_src = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
                q_funcs_start = q_src.index('PS_BIN=')
                q_funcs_end = q_src.index('capture(){')
                q_helper = q_src[q_funcs_start:q_funcs_end]
                subprocess.run(
                    ['/bin/bash', '-c', f'finished=0\nsafe={shlex.quote(str(safe_q))}\n{q_helper}\nstop_tree {sleeper.pid} {shlex.quote(lstart)} 1'],
                    env=clean_git_env(LC_ALL='C'),
                    check=True, capture_output=True, text=True, timeout=10,
                )
                self.assertIsNone(sleeper.poll(), 'diagnose-quicklook-session.sh stop_tree must NOT signal a process whose PPID mismatches')
                self.assertIn('cleanup-identity-mismatch=yes', (safe_q / 'collection-health.txt').read_text(encoding='utf-8'))
            finally:
                sleeper.kill()
                sleeper.wait(timeout=5)

            # 3. B11-25: Finder diagnostic fixture includes UUID nonce in filename & HTML comment (verified end-to-end)!
            q_src = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
            self.assertIn('flux-quicklook-probe-$finder_token--$finder_nonce.md', q_src)
            self.assertIn('<!-- flux-probe-nonce:%s -->', q_src)
            app_full = make_disposable_app(tmp / 'AppFull/FluxMarkdown.app', with_nested=True)
            sess_parent = tmp / 'sess-out'
            sess_parent.mkdir()
            r_sess = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--no-ui', '--duration', '1', '--app', str(app_full), '--output', str(sess_parent)],
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_sess.returncode, 0, r_sess.stdout + r_sess.stderr)
            probes = list(sess_parent.glob('flux-quicklook-session.*/flux-quicklook-probe-*--*.md'))
            self.assertEqual(len(probes), 1, f'Expected nonce-bearing Finder probe file: {list(sess_parent.rglob("*"))}')
            m_probe = re.fullmatch(r'flux-quicklook-probe-([A-F0-9-]{36})--([A-F0-9-]{36})\.md', probes[0].name)
            self.assertIsNotNone(m_probe, f'Unexpected probe filename: {probes[0].name}')
            self.assertIn(f'<!-- flux-probe-nonce:{m_probe.group(2)} -->', probes[0].read_text(encoding='utf-8'))

    # MARK: - B11-30: Monotonic lock deadline & invalid timeout rejection

    def test_b11_30_lock_waiters_use_monotonic_clock_and_reject_invalid_timeouts(self):
        for rel in (
            'scripts/install-flux-markdown.sh',
            'scripts/install.sh',
            'scripts/release-repo-guard.sh',
            'scripts/update-homebrew-cask.sh',
        ):
            text = (ROOT / rel).read_text(encoding='utf-8')
            self.assertIn('CLOCK_MONOTONIC', text, f'{rel} must use CLOCK_MONOTONIC for lock deadlines')
            self.assertNotIn('Time::HiRes=time,sleep', text, f'{rel} must not use civil time() for lock deadlines')

        with tempfile.TemporaryDirectory(prefix='flux-b11-30-') as d:
            repo = Path(d)
            git_run(repo, 'init', '-b', 'master')
            for bad in ('-5', 'NaN', 'inf', 'abc'):
                r = subprocess.run(
                    ['/bin/bash', '-c', f'source "{ROOT / "scripts/release-repo-guard.sh"}" && acquire_checkout_release_lock ""'],
                    cwd=repo,
                    env=clean_git_env(FLUX_RELEASE_LOCK_TIMEOUT=bad),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(r.returncode, 0, f'Invalid lock timeout {bad!r} must be rejected')

    # MARK: - B11-33: CI registration guard accounts for actually executed suites (commenting out fails)

    def test_b11_33_ci_registration_guard_tracks_executed_suites(self):
        ci_text = (ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        self.assertIn('executed_suites=()', ci_text)
        self.assertIn('scripts/tests/round11-scripts-hardening.test.py', ci_text)
        # Extract the exact registered list from ci.yml (ignoring commented lines) and verify 1:1 match!
        active_lines = [ln.strip() for ln in ci_text.splitlines() if ln.strip() and not ln.strip().startswith('#')]
        registered = set()
        for ln in active_lines:
            for m in re.findall(r'scripts/tests/[A-Za-z0-9._-]+\.test\.py', ln):
                registered.add(m)
        discovered = {p.relative_to(ROOT).as_posix() for p in (ROOT / 'scripts/tests').glob('*.test.py')}
        self.assertEqual(registered, discovered, f'CI registered suites mismatch: missing={discovered - registered}, extra={registered - discovered}')

        # B12-47: Extract and execute the ACTUAL guard block embedded in .github/workflows/ci.yml
        # against both the complete list (pass) and an omitted list (fail naming the missing file)!
        m_guard = re.search(r"\"\$py_bin\" - \"\$\{executed_suite_records\[@\]\}\" <<'PY_SUITE_GUARD'\n(.*?)\n\s*PY_SUITE_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_guard, 'Could not locate actual Python registration guard in .github/workflows/ci.yml')
        import textwrap
        actual_guard = textwrap.dedent(m_guard.group(1))
        py_real = os.path.realpath(sys.executable)
        guard_env = clean_git_env(EXPECTED_PY_REAL=py_real, EXPECTED_PY_VER='3.14')
        full_recs = [f'python3.14|full|{s}|{py_real}' for s in sorted(discovered)]
        ok_chk = subprocess.run([sys.executable, '-c', actual_guard, *full_recs], cwd=ROOT, env=guard_env, capture_output=True, text=True)
        self.assertEqual(ok_chk.returncode, 0, f'Actual CI guard rejected complete list: {ok_chk.stderr}')
        missing_suite = sorted(discovered)[-1]
        omitted = full_recs[:-1]
        bad_chk = subprocess.run([sys.executable, '-c', actual_guard, *omitted], cwd=ROOT, env=guard_env, capture_output=True, text=True)
        self.assertNotEqual(bad_chk.returncode, 0, 'Actual CI guard must reject omitted suite')
        self.assertIn(missing_suite, bad_chk.stderr, f'Actual CI guard failure must name missing suite {missing_suite}: {bad_chk.stderr}')

    # MARK: - B11-39 & B12-32: monitor-memory.py post-exit lookup deadline overrun + positive control

    def test_b11_39_monitor_memory_respects_short_remaining_timeout_and_post_exit_overrun(self):
        src = (ROOT / 'scripts/research/issue64-math/monitor-memory.py').read_text(encoding='utf-8')
        self.assertNotIn('max(0.5, float(timeout))', src, 'processes() must not inflate sub-500ms remaining intervals to 500ms')
        # B12-32: Emit real `PROBE_WEB_CONTENT_PID <pid>`, synchronize live sample + probe exit,
        # observe entry into post-exit lookup, require deadline-specific error, and run fast positive control!
        with tempfile.TemporaryDirectory(prefix='flux-b11-39-') as d:
            tmp = Path(d)
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            real_ps = '/bin/ps'

            def run_case(label: str, post_exit_delay: float):
                out_dir = tmp / f'out-{label}'
                release_probe = tmp / f'release-probe-{label}'
                post_exit_entered = tmp / f'post-exit-entered-{label}'
                eo_count = tmp / f'eo-count-{label}'
                (fake_bin / 'ps').write_text(
                    f'#!/usr/bin/env python3\n'
                    f'import os, pathlib, subprocess, sys, time\n'
                    f'if "-eo" in sys.argv:\n'
                    f'    cnt_p = pathlib.Path({str(eo_count)!r})\n'
                    f'    n = int(cnt_p.read_text()) + 1 if cnt_p.exists() else 1\n'
                    f'    cnt_p.write_text(str(n))\n'
                    f'    rel = pathlib.Path({str(release_probe)!r})\n'
                    f'    if n == 1:\n'
                    f'        rel.write_text("go")\n'
                    f'    elif rel.exists():\n'
                    f'        pathlib.Path({str(post_exit_entered)!r}).write_text("1")\n'
                    f'        if {post_exit_delay!r} > 0:\n'
                    f'            time.sleep({post_exit_delay!r})\n'
                    f'    print(f"{{os.getpid()}} 1024 S Mon Dec 22 10:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent")\n'
                    f'    print("999999 4096 S Mon Dec 22 10:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent")\n'
                    f'    sys.exit(0)\n'
                    f'sys.exit(subprocess.run([{real_ps!r}] + sys.argv[1:]).returncode)\n',
                    encoding='utf-8',
                )
                (fake_bin / 'ps').chmod(0o755)
                probe = tmp / f'probe-{label}.sh'
                probe.write_text(
                    f'#!/bin/bash\n'
                    f'echo "PROBE_WEB_CONTENT_PID 999999" >&2\n'
                    f'echo "MEMPHASE live-0" >&2\n'
                    f'i=0\n'
                    f'while [ ! -f "{release_probe}" ] && [ "$i" -lt 100 ]; do sleep 0.02; i=$((i+1)); done\n'
                    f'sleep 0.15\n'
                    f'exit 0\n',
                    encoding='utf-8',
                )
                probe.chmod(0o755)
                res = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe), str(out_dir)],
                    env=clean_git_env(
                        PATH=f'{fake_bin}:/usr/bin:/bin',
                        FLUX_MONITOR_MAX_SECONDS='2',
                        FLUX_MONITOR_GRACE_SECONDS='0.3',
                    ),
                    capture_output=True, text=True, timeout=15,
                )
                samples = json.loads((out_dir / 'samples.json').read_text(encoding='utf-8'))
                return res, samples, post_exit_entered.is_file()

            # 1. Negative case: post-exit ps overruns monitor deadline -> must hit post-exit lookup AND fail with deadline/timeout error!
            r_over, samples_over, entered_over = run_case('overrun', post_exit_delay=2.8)
            self.assertTrue(entered_over, 'Monitor must have entered the post-exit ps lookup')
            self.assertNotEqual(r_over.returncode, 0, 'Post-exit ps overrun past deadline must fail monitor-memory.py')
            self.assertEqual(samples_over['monitorStatus'], 'error')
            err_blob = str(samples_over.get('monitorError') or '') + r_over.stderr
            self.assertTrue(
                ('exceeded overall deadline' in err_blob) or ('timed out' in err_blob.lower()),
                f'Expected deadline/timeout error on post-exit overrun, got: {err_blob!r}',
            )

            # 2. Fast positive control with the exact same probe -> must succeed with monitorStatus=ok!
            r_ok, samples_ok, entered_ok = run_case('positive', post_exit_delay=0.0)
            self.assertTrue(entered_ok, 'Positive control must also exercise post-exit ps lookup')
            self.assertEqual(r_ok.returncode, 0, f'Fast positive control failed: {r_ok.stdout}{r_ok.stderr}')
            self.assertEqual(samples_ok['monitorStatus'], 'ok')
            self.assertGreaterEqual(samples_ok.get('liveSampleCount', 0), 1)

    # MARK: - B11-40 & B11-41: build-review-packet.py rejects malformed imported identifiers

    def test_b11_40_b11_41_review_packet_rejects_malformed_imported_identifiers(self):
        spec = importlib.util.spec_from_file_location('build_review_packet_r11', ROOT / 'scripts/issue64/build-review-packet.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        pdf_sha = 'a' * 64
        valid_base = {
            'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            'candidatePDFSha256': pdf_sha,
            'candidateCommit': '1' * 40,
            'executableSha256': '2' * 64,
            'candidateProvenance': 'verified-build-record:build-01',
        }
        ok = mod.validate_export_evidence(valid_base, pdf_sha)
        self.assertEqual(ok['candidateCommit'], '1' * 40)
        self.assertEqual(ok['candidateProvenance'], 'verified-build-record:build-01')

        # Truncated commit, truncated executableSha256, and empty record ID must ALL be rejected!
        for field, bad_val in [
            ('candidateCommit', 'abc'),
            ('executableSha256', 'deadbeef'),
            ('candidateProvenance', 'verified-build-record:'),
            ('candidateProvenance', 'verified-build-record:bad id with space'),
        ]:
            with self.subTest(field=field, bad_val=bad_val):
                bad = dict(valid_base)
                bad[field] = bad_val
                with self.assertRaises(ValueError):
                    mod.validate_export_evidence(bad, pdf_sha)


if __name__ == '__main__':
    unittest.main()
