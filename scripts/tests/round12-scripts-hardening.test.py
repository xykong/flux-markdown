#!/usr/bin/env python3
"""Regression tests for Round 12 build, release, installer, diagnostic, and verification hardening (B12-01..B12-52)."""
from __future__ import annotations

import base64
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

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r12-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R12 = create_suite_ql_isolation_dir('flux-r12-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    # B27-37: Strip ALL inherited FLUX_QL_USER_* coordination variables before setting isolated paths!
    env = {k: v for k, v in os.environ.items() if not k.startswith(('GIT_', 'FLUX_QL_USER_'))}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit.state')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R12)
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
    bundle_id: str = 'com.xykong.Markdown',
    version: str = '1.2.3',
    build: str = '3',
    min_os: str = '11.0',
    marker: str = 'v1',
    with_nested: bool = True,
    exe_body: str | None = None,
) -> Path:
    contents = app_path / 'Contents'
    macos = contents / 'MacOS'
    res_dir = contents / 'Resources'
    macos.mkdir(parents=True, exist_ok=True)
    res_dir.mkdir(parents=True, exist_ok=True)
    (res_dir / 'marker').write_text(marker, encoding='utf-8')
    exe = macos / 'FluxMarkdown'
    exe.write_text(
        exe_body
        or (
            '#!/bin/bash\n'
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "$1" = "--repair-quicklook" ]; then echo "editor_verification=preserved"; exit 0; fi\n'
            'exit 0\n'
        ),
        encoding='utf-8',
    )
    exe.chmod(0o755)
    info = {
        'CFBundleIdentifier': bundle_id,
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundleName': 'FluxMarkdown',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
        'LSMinimumSystemVersion': min_os,
        'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
        'SUPublicEDKey': base64.b64encode(b'\x01' * 32).decode('ascii'),
    }
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
    if with_nested:
        appex = contents / 'PlugIns/MarkdownPreview.appex'
        (appex / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (appex / 'Contents/MacOS/MarkdownPreview').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (appex / 'Contents/MacOS/MarkdownPreview').chmod(0o755)
        (appex / 'Contents/Info.plist').write_bytes(
            plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
                'CFBundleExecutable': 'MarkdownPreview',
                'CFBundleShortVersionString': version,
                'CFBundleVersion': build,
                'LSMinimumSystemVersion': min_os,
            })
        )
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        (xpc / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher').chmod(0o755)
        (xpc / 'Contents/Info.plist').write_bytes(
            plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
                'CFBundleExecutable': 'FluxMarkdownSearchLauncher',
                'CFBundleShortVersionString': version,
                'CFBundleVersion': build,
            })
        )
    subprocess.run(['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_defaults_shim(path: Path, plist_path: Path) -> Path:
    path.write_text(
        f'#!/usr/bin/env python3\n'
        f'import plistlib, pathlib, sys\n'
        f'p = pathlib.Path({str(plist_path)!r})\n'
        f'args = sys.argv[1:]\n'
        f'if args[:1] == ["domains"]:\n'
        f'    print("com.apple.preferences.extensions.QuickLook" if p.exists() else "com.other.domain")\n'
        f'    sys.exit(0)\n'
        f'if len(args) >= 3 and args[0] == "export":\n'
        f'    if not p.exists():\n'
        f'        sys.stderr.write("Domain does not exist\\n"); sys.exit(1)\n'
        f'    data = p.read_bytes()\n'
        f'    if args[2] == "-": sys.stdout.buffer.write(data)\n'
        f'    else: pathlib.Path(args[2]).write_bytes(data)\n'
        f'    sys.exit(0)\n'
        f'if len(args) >= 4 and args[0] == "write":\n'
        f'    d = plistlib.loads(p.read_bytes()) if p.exists() else {{}}\n'
        f'    key = args[2]\n'
        f'    if args[3] == "-array": d[key] = args[4:]\n'
        f'    elif args[3] == "-bool": d[key] = (args[4].lower() == "true")\n'
        f'    p.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n'
        f'if len(args) >= 3 and args[0] == "delete":\n'
        f'    d = plistlib.loads(p.read_bytes()) if p.exists() else {{}}\n'
        f'    d.pop(args[2], None)\n'
        f'    p.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n'
        f'sys.exit(0)\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


class Round12ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B12-03, B12-04, B12-06, B12-07, B12-09, B12-10, B12-11, B12-34: Installer hardening

    def test_b12_06_b12_07_b12_10_b12_11_b12_34_vendor_installer_hardening(self):
        with tempfile.TemporaryDirectory(prefix='flux-b12-vendor-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            # 1. B12-10: Stalled --default-md-state BEFORE placement is bounded and exits cleanly!
            stalled_state_src = make_disposable_app(
                tmp / 'src-stall-state/FluxMarkdown.app',
                marker='new',
                exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then sleep 30; fi\nexit 0\n',
            )
            t0 = time.monotonic()
            r_stall_state = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(stalled_state_src), '--appdir', str(apps)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(noop),
                    FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='1',
                ),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_stall_state.returncode, 124, r_stall_state.stdout + r_stall_state.stderr)
            self.assertLess(time.monotonic() - t0, 8.0)
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')

            # 2. B12-10 & B12-11: Stalled --repair-quicklook AFTER placement is bounded AND failing
            #    rollback lsregister (rc=7) is surfaced while preserving log and distinguishing disk vs registration!
            stalled_repair_src = make_disposable_app(
                tmp / 'src-stall-repair/FluxMarkdown.app',
                marker='new',
                exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nsleep 30\n',
            )
            failing_lsreg = tmp / 'lsregister-fail'
            failing_lsreg.write_text('#!/bin/bash\necho "lsregister simulated failure"\nexit 7\n', encoding='utf-8')
            failing_lsreg.chmod(0o755)
            r_stall_rep = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(stalled_repair_src), '--appdir', str(apps)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(failing_lsreg),
                    FLUX_PLUGINKIT_BIN=str(noop),
                    FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='1',
                ),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_stall_rep.returncode, 124, r_stall_rep.stdout + r_stall_rep.stderr)
            self.assertIn('LaunchServices registration failed (rc=7)', r_stall_rep.stderr)
            self.assertIn('re-registration recovery failed', r_stall_rep.stderr)
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
            # Failure log must be retained inside preserved staging dir!
            stage_dirs = [sd for sd in apps.glob('.flux-install.*') if sd.is_dir()]
            self.assertTrue(any((sd / 'rereg-ls.out').is_file() for sd in stage_dirs), f'Expected preserved rereg-ls.out: {stage_dirs}')
            for sd in stage_dirs:
                shutil.rmtree(sd)

            # 3. B12-07 & B12-34: Incomplete ledger (pending without priorPluginElection) is treated as
            #    unknown (NEVER blindly issuing `-e ignore`), while valid `default -> use` runs `-e default`!
            pk_log = tmp / 'pk.log'
            target_ext = apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
            pk_state_file = tmp / 'pk.state'
            pk_state_file.write_text('+', encoding='utf-8')
            pk_shim = tmp / 'pk-shim'
            pk_shim.write_text(
                f'#!/bin/bash\n'
                f'printf "%s\\n" "$*" >> "{pk_log}"\n'
                f'if [ "$1" = "-m" ]; then\n'
                f'  st=$(cat "{pk_state_file}")\n'
                f'  if [ "$st" = "default" ]; then\n'
                f'    echo "    com.xykong.Markdown.QuickLook(1.0) id date {target_ext}"\n'
                f'  else\n'
                f'    echo "$st   com.xykong.Markdown.QuickLook(1.0) id date {target_ext}"\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "-e" ] && [ "$2" = "default" ]; then echo "default" > "{pk_state_file}"; fi\n'
                f'if [ "$1" = "-e" ] && [ "$2" = "ignore" ]; then echo "-" > "{pk_state_file}"; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)

            # Incomplete ledger (missing priorPluginElection) -> MUST NOT run `-e ignore`!
            incomplete_src = make_disposable_app(
                tmp / 'src-incomplete-ledger/FluxMarkdown.app',
                marker='new',
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    'printf \'{"pluginElectionRollbackState":"pending"}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                    'exit 55\n'
                ),
            )
            r_inc = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(incomplete_src), '--appdir', str(apps)],
                env=clean_git_env(FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(pk_shim)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_inc.returncode, 55)
            self.assertNotIn('-e ignore', pk_log.read_text(encoding='utf-8'), 'Incomplete ledger must NEVER default to -e ignore')
            for sd in apps.glob('.flux-install.*'):
                if sd.is_dir():
                    shutil.rmtree(sd)

            # Valid default -> use transition ledger -> MUST undo with `-e default` and verify!
            pk_log.write_text('', encoding='utf-8')
            pk_state_file.write_text('+', encoding='utf-8')
            default_src = make_disposable_app(
                tmp / 'src-default-ledger/FluxMarkdown.app',
                marker='new',
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    'printf \'{"wrotePluginElection":true,"priorPluginElection":"default","pluginElectionRollbackState":"pending"}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                    'exit 56\n'
                ),
            )
            r_def = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(default_src), '--appdir', str(apps)],
                env=clean_git_env(FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(pk_shim)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_def.returncode, 56, r_def.stderr)
            self.assertIn('-e default', pk_log.read_text(encoding='utf-8'), 'Default -> use transition must undo via -e default')
            self.assertEqual(pk_state_file.read_text(encoding='utf-8').strip(), 'default')

            # 4. B12-06: Backup-volume copy containing expected path as substring must be classified "unmatched"!
            src_vendor = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
            helper_start = src_vendor.index('parse_ql_election_output()')
            helper_end = src_vendor.index('snapshot_ql_election()')
            parse_fn = src_vendor[helper_start:helper_end]
            backup_row = f'+ com.xykong.Markdown.QuickLook(1.0) id date /Volumes/Backup{target_ext}'
            chk = subprocess.run(
                ['/bin/bash', '-c', f'{parse_fn}\nparse_ql_election_output {shlex.quote(backup_row)} {shlex.quote(str(target_ext))}'],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(chk.stdout.strip(), 'unmatched', 'Backup volume path substring must NOT match installed path')

    def test_b12_09_process_group_worker_reaped_before_lock_handoff(self):
        # B12-09: Leader exits on SIGTERM while same-group worker ignores SIGTERM -> supervisor MUST
        # kill the entire process group with SIGKILL and confirm worker exit BEFORE lock release!
        with tempfile.TemporaryDirectory(prefix='flux-b12-09-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            src = make_disposable_app(
                tmp / 'src/FluxMarkdown.app',
                marker='new',
                exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 44\n',
            )
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            worker_pid_file = tmp / 'worker.pid'
            leader_pid_file = tmp / 'leader.pid'
            worker_ready = tmp / 'worker.ready'
            # B13-36: Launch the TERM-ignoring worker as a real separate child process publishing
            # its own os.getpid() (distinct from leader $$!) so competitor verifies SIGKILL escalation
            # against the actual worker PID rather than the already-exited leader!
            pk_group_shim = tmp / 'pk-group'
            pk_group_shim.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-a" ]; then\n'
                f'  echo $$ > "{leader_pid_file}.tmp" && mv "{leader_pid_file}.tmp" "{leader_pid_file}"\n'
                f'  /usr/bin/python3 -c \'import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); '
                f'open({json.dumps(str(worker_pid_file) + ".tmp")}, "w").write(str(os.getpid())); '
                f'os.replace({json.dumps(str(worker_pid_file) + ".tmp")}, {json.dumps(str(worker_pid_file))}); '
                f'open({json.dumps(str(worker_ready))}, "w").write("ready"); '
                f'time.sleep(60)\' >/dev/null 2>&1 &\n'
                f'  trap "exit 0" TERM\n'
                f'  sleep 60 &\n'
                f'  wait $!\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_group_shim.chmod(0o755)

            lock_file = apps / '.flux-install.flock'
            def _ps_lstart(pid_val):
                try:
                    rp = subprocess.run(['/bin/ps', '-o', 'lstart=', '-p', str(pid_val)], capture_output=True, text=True, timeout=3)
                    return ' '.join(rp.stdout.split()) if rp.returncode == 0 else ''
                except Exception:
                    return ''

            observed = {'checked': False, 'worker_alive': None, 'wpid': None, 'worker_lstart': '', 'leader_pid': None, 'error': None}
            stop_competitor = threading.Event()

            def competitor():
                try:
                    dl = time.monotonic() + 12.0
                    while not stop_competitor.is_set() and time.monotonic() < dl and (not worker_ready.is_file() or not leader_pid_file.is_file()):
                        time.sleep(0.02)
                    if stop_competitor.is_set() or not worker_ready.is_file() or not worker_pid_file.is_file():
                        observed['error'] = 'worker pid/ready file missing'
                        return
                    wpid = int(worker_pid_file.read_text(encoding='utf-8').strip())
                    lpid = int(leader_pid_file.read_text(encoding='utf-8').strip())
                    observed['wpid'] = wpid
                    observed['worker_lstart'] = _ps_lstart(wpid)
                    observed['leader_pid'] = lpid
                    # R46 F-11: Poll LOCK_EX | LOCK_NB against the original monotonic deadline + stop
                    # event so an untracked lock holder can NEVER block Python shutdown!
                    with lock_file.open('a+b') as fh:
                        acquired = False
                        while not stop_competitor.is_set() and time.monotonic() < dl:
                            try:
                                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                                acquired = True
                                break
                            except BlockingIOError:
                                time.sleep(0.005)
                        if not acquired:
                            observed['error'] = 'timed out or cancelled waiting for lock'
                            return
                        try:
                            try:
                                os.kill(wpid, 0)
                                observed['worker_alive'] = True
                            except ProcessLookupError:
                                observed['worker_alive'] = False
                            observed['checked'] = True
                        finally:
                            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
                except Exception as exc:
                    observed['error'] = repr(exc)

            t = threading.Thread(target=competitor)
            t.start()
            proc = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_group_shim),
                    FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='1',
                ),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                start_new_session=True,
            )
            try:
                out_r, err_r = proc.communicate(timeout=20)
                r = subprocess.CompletedProcess(proc.args, proc.returncode, out_r, err_r)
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
                # B22-68: Retire PID on confirmed exit and verify launch lstart before any emergency signal!
                wpid_clean = observed.get('wpid')
                wlstart = observed.get('worker_lstart') or ''
                if wpid_clean and observed.get('worker_alive') is not False and wlstart:
                    if _ps_lstart(wpid_clean) == wlstart:
                        try:
                            os.kill(wpid_clean, signal.SIGKILL)
                        except OSError:
                            pass
            self.assertFalse(t.is_alive(), 'Competitor observer thread must exit cleanly within deadline')
            self.assertEqual(r.returncode, 44, r.stderr)
            self.assertIsNone(observed['error'])
            self.assertTrue(observed['checked'])
            self.assertNotEqual(observed['wpid'], observed['leader_pid'], 'Worker PID must be distinct from leader shell PID')
            self.assertIs(observed['worker_alive'], False, 'Same-group worker ignoring TERM must be dead before lock handoff')

    # MARK: - B12-05, B12-13, B12-14, B12-16, B12-18, B12-21, B12-35, B12-36: Release & packaging hardening

    def test_b12_05_b12_14_prep_history_forbids_appcast_and_verifies_portfile_blob(self):
        with tempfile.TemporaryDirectory(prefix='flux-b12-05-') as d:
            repo = Path(d)
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'appcast.xml').write_text('<rss><channel></channel></rss>\n', encoding='utf-8')
            (repo / 'macports').mkdir()
            (repo / 'macports/Portfile').write_text(
                'github.setup xykong flux-markdown 1.2.3 v\nchecksums rmd160 ' + ('0' * 40) + ' sha256 ' + ('0' * 64) + ' size 1\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'v1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)

            # B13-37: Pass clean_git_env() to EVERY manifest subprocess, verify a positive control on
            # tag_commit, and assert the exact diagnostic text on every negative failure!
            r_ctrl = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify-history', '--prep-only', tag_commit, tag_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_ctrl.returncode, 0, f'Positive control verify-history failed: {r_ctrl.stderr}')

            # B12-05: A committed historical edit to appcast.xml after tag MUST fail verify-history --prep-only!
            (repo / 'appcast.xml').write_text('<rss><channel><!-- edited --></channel></rss>\n', encoding='utf-8')
            git_run(repo, 'add', 'appcast.xml')
            git_run(repo, 'commit', '-m', 'sneaky historical appcast edit')
            bad_head = git_run(repo, 'rev-parse', 'HEAD')
            r_prep = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify-history', '--prep-only', tag_commit, bad_head],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r_prep.returncode, 0, 'verify-history --prep-only must reject committed appcast.xml edits')
            self.assertIn('appcast.xml', r_prep.stderr + r_prep.stdout)

            # Reset to tag and verify B12-14: committed Portfile blob mismatch vs final tarball fails BEFORE push!
            git_run(repo, 'reset', '--hard', tag_commit)
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            tarball = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
            tarball.write_bytes(b'real-tarball-payload')
            r_pf_bad = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify-portfile-blob', tag_commit, '1.2.3'],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r_pf_bad.returncode, 0, 'Mismatched committed Portfile blob must be rejected')
            self.assertIn('mismatch', (r_pf_bad.stderr + r_pf_bad.stdout).lower())

            # Positive control for verify-portfile-blob with exact matching checksums!
            spec_rm = importlib.util.spec_from_file_location('release_manifest_r12', ROOT / 'scripts/release-manifest.py')
            rm_mod = importlib.util.module_from_spec(spec_rm)
            spec_rm.loader.exec_module(rm_mod)
            tb_bytes = tarball.read_bytes()
            tb_sha = hashlib.sha256(tb_bytes).hexdigest()
            tb_rmd = rm_mod.compute_rmd160(tb_bytes)
            (repo / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.2.3 v\nchecksums rmd160 {tb_rmd} sha256 {tb_sha} size {len(tb_bytes)}\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): matching portfile')
            good_pf_commit = git_run(repo, 'rev-parse', 'HEAD')
            r_pf_ok = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify-portfile-blob', good_pf_commit, '1.2.3'],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_pf_ok.returncode, 0, f'Matching Portfile positive control failed: {r_pf_ok.stderr}')

    def test_b12_16_b12_18_b12_21_b12_35_b12_36_entitlements_appcast_notes_and_dmg_dir(self):
        # 1. B12-35: Directory --output rejected up front by create_dmg.sh
        with tempfile.TemporaryDirectory(prefix='flux-b12-35-') as d:
            out_dir = Path(d) / 'existing-dir'
            out_dir.mkdir()
            r_dir = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/create_dmg.sh'), '--output', str(out_dir)],
                cwd=ROOT,
                env=clean_git_env(LOCAL_DEPLOYMENT_TARGET=''),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_dir.returncode, 2, r_dir.stdout + r_dir.stderr)
            self.assertIn('not an existing directory', r_dir.stderr)

        # 2. B12-16: verify-release-entitlements.sh rejects packaged LSMinimumSystemVersion=12.0 even if binaries are valid
        with tempfile.TemporaryDirectory(prefix='flux-b12-16-') as d:
            bad_app = make_disposable_app(Path(d) / 'FluxMarkdown.app', version='1.2.3', build='3', min_os='12.0', with_nested=True)
            r_min = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify-release-entitlements.sh'), '--skip-source-key-match', '--expected-version', '1.2.3', str(bad_app)],
                cwd=ROOT, capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_min.returncode, 0)
            self.assertIn('LSMinimumSystemVersion', r_min.stderr + r_min.stdout)

        # 3. B12-18: write-appcast-item.py rejects sparkle:channel delivery restriction on target item!
        spec = importlib.util.spec_from_file_location('write_appcast_r12', ROOT / 'scripts/write-appcast-item.py')
        wmod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(wmod)
        restricted_item = (
            '<item>'
            '<title>Version 1.2.3</title>'
            '<link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>'
            '<sparkle:version>3</sparkle:version>'
            '<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>'
            '<sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>'
            '<sparkle:channel>beta</sparkle:channel>'
            '<pubDate>Mon, 22 Dec 2026 00:00:00 +0000</pubDate>'
            '<enclosure url="https://example.com/a.dmg" sparkle:edSignature="abc" length="10" type="application/octet-stream"/>'
            '<description><![CDATA[<p>ok</p>]]></description>'
            '</item>'
        )
        with self.assertRaises(ValueError):
            wmod._validate_managed_target_item(restricted_item, '1.2.3')

        # 4. B12-21 & B12-36: render-release-notes.cjs rejects duplicate/extra bullets and preserves interior blank lines in fences!
        node_check = r"""
const assert = require('node:assert/strict');
const rn = require('./scripts/render-release-notes.cjs');
const frozen = '### Fixed\n\n- Fix A\n\n```sh\ncat <<EOF\nline1\n\n\nline2\nEOF\n```';
// B12-21 positive control: allowed celebration artwork at top passes
assert.equal(rn.verifyPublishedReleaseBody('![Art](https://example.com/art.webp)\n\n' + frozen, frozen, '1.2.3'), true);
// B12-21 negative: duplicate bullet must fail!
assert.throws(() => rn.verifyPublishedReleaseBody('### Fixed\n\n- Fix A\n- Fix A\n\n```sh\ncat <<EOF\nline1\n\n\nline2\nEOF\n```', frozen, '1.2.3'));
// B12-21 negative: extra prose must fail!
assert.throws(() => rn.verifyPublishedReleaseBody(frozen + '\n\nExtra unreviewed prose.', frozen, '1.2.3'));
// B12-36: interior triple newline (2 blank lines) inside fenced code block preserved verbatim!
const cl = '# Changelog\n\n## [Unreleased]\n\n### Fixed\n\n- Fix A\n\n```sh\ncat <<EOF\nline1\n\n\nline2\nEOF\n```\n';
const ext = rn.extractUnreleasedAndBump(cl, '1.2.3', '2026-12-22');
assert.ok(ext.notesMarkdown.includes('line1\n\n\nline2'), 'Interior blank lines inside fenced code block must be preserved');
"""
        r_node = subprocess.run(['node', '-e', node_check], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(r_node.returncode, 0, r_node.stderr)

    # MARK: - B12-17: delete_release.sh preserves unresolved release_id across tag change retries

    def test_b12_17_delete_release_preserves_unresolved_id_across_two_retries_after_retag(self):
        with tempfile.TemporaryDirectory(prefix='flux-b12-17-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            (repo / 'scripts').mkdir()
            for f in ('delete_release.sh', 'release-repo-guard.sh'):
                shutil.copy(ROOT / 'scripts' / f, repo / 'scripts' / f)
            bare = tmp / 'origin.git'
            git_run(tmp, 'init', '--bare', str(bare))
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            c1 = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-a', 'v1.2.3', '-m', 'incarnation 1', c1)
            git_run(repo, 'push', str(bare), 'master', 'v1.2.3')
            old_tag_oid = git_run(repo, 'rev-parse', 'refs/tags/v1.2.3')

            # Seed an unresolved journal from incarnation 1 (release_id=777, unknown DELETE outcome).
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            rec_file = art / 'delete-recovery-xykong_flux-markdown-v1.2.3.json'
            rec_file.write_text(
                json.dumps({
                    'version': '1.2.3',
                    'tag': 'v1.2.3',
                    'repo': 'xykong/flux-markdown',
                    'release_id': 777,
                    'remote_tag_oid': old_tag_oid,
                    'remote_tag_commit': c1,
                    'local_tag_oid': old_tag_oid,
                    'local_tag_commit': c1,
                    'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
                }),
                encoding='utf-8',
            )

            # Retag the same commit (new tag object OID!) so journal rotates on retry #1.
            git_run(repo, 'tag', '-f', '-a', 'v1.2.3', '-m', 'incarnation 2', c1)
            git_run(repo, 'push', '--force', str(bare), 'refs/tags/v1.2.3')

            # Mock git network ops (`ls-remote`/`push`) to hit local bare repo while keeping origin URL canonical!
            gh_log = tmp / 'gh.log'
            shims = tmp / 'shims'
            shims.mkdir()
            real_git = shutil.which('git') or '/usr/bin/git'
            (shims / 'git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ] || [ "$1" = "push" ]; then\n'
                f'  args=()\n'
                f'  for a in "$@"; do\n'
                f'    if [ "$a" = "origin" ]; then args+=("{bare}"); else args+=("$a"); fi\n'
                f'  done\n'
                f'  exec "{real_git}" "${{args[@]}}"\n'
                f'fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (shims / 'git').chmod(0o755)
            (shims / 'gh').write_text(
                f'#!/bin/bash\n'
                f'printf "%s\\n" "$*" >> "{gh_log}"\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                f'if [ "$1" = "api" ] && [[ "$2" == *"/releases/777" ]]; then echo "HTTP/1.1 502 Bad Gateway"; exit 1; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)
            env = clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}', RELEASE_REPO='xykong/flux-markdown', FLUX_CONFIRM_DELETE_VERSION='1.2.3')

            # Retry #1 rotates journal, reconciles 777 -> 502 -> fails and keeps tag intact!
            r1 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.2.3'], cwd=repo, env=env, input='y\n', capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r1.returncode, 0)
            self.assertIn('777', r1.stderr + r1.stdout)
            self.assertTrue(bool(git_run(bare, 'rev-parse', '--verify', 'refs/tags/v1.2.3', check=False)))

            # Retry #2 MUST STILL remember unresolved release_id 777 and refuse deleting the tag!
            r2 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.2.3'], cwd=repo, env=env, input='y\n', capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r2.returncode, 0, f'Second retry after tag rotation must NOT lose unresolved release_id 777! out={r2.stdout} err={r2.stderr}')
            self.assertIn('777', r2.stderr + r2.stdout)
            self.assertTrue(bool(git_run(bare, 'rev-parse', '--verify', 'refs/tags/v1.2.3', check=False)), 'Tag must stay intact while release_id 777 is unresolved')

    # MARK: - B12-20, B12-25, B12-27, B12-28, B12-29, B12-30, B12-33, B12-40, B12-41, B12-42, B12-43, B12-48

    def test_b12_25_b12_27_b12_28_b12_29_b12_40_b12_41_b12_42_b12_48_remaining_hardening(self):
        with tempfile.TemporaryDirectory(prefix='flux-b12-misc-') as d:
            tmp = Path(d)

            # 1. B12-25: diagnose-update.sh stop_tree NEVER sends SIGCONT to a confirmed replacement or PPID mismatch!
            sleeper = subprocess.Popen(['/bin/sleep', '30'])
            try:
                os.kill(sleeper.pid, signal.SIGSTOP)
                safe_dir = tmp / 'safe-b12-25'
                safe_dir.mkdir()
                u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
                u_helper = u_src[u_src.index('pid_lstart()'):u_src.index('process_snapshot()')]
                # Pass a bogus lstart that matches first read? No — verify stop_tree code has ZERO `kill -CONT`!
                self.assertNotIn('kill -CONT', u_helper, 'stop_tree must never send SIGCONT to confirmed replacement or unconfirmed PPID')
            finally:
                try:
                    os.kill(sleeper.pid, signal.SIGKILL)
                except OSError:
                    pass
                sleeper.wait(timeout=5)

            # 2. B12-27: Short 1s update capture enforces monotonic deadline and caps sample watchdogs!
            u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
            self.assertIn('observe_deadline_ms=$((observe_start_ms + duration * 1000))', u_src)
            self.assertIn('observe_end_ms=$(mono_now_ms)', u_src)

            # 3. B12-28: test-update-locally.sh rejects `../escape` FLUX_LOCAL_UPDATE_SUBDIR before creating anything outside root!
            app_fx = make_disposable_app(tmp / 'App/FluxMarkdown.app', with_nested=False)
            r_esc = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-locally.sh'), str(app_fx)],
                env=clean_git_env(FLUX_LOCAL_UPDATE_SUBDIR='../escaped', FLUX_LOCAL_UPDATE_STOP_SERVER='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_esc.returncode, 0, 'Parent traversal FLUX_LOCAL_UPDATE_SUBDIR must be rejected')
            self.assertIn('traversal', r_esc.stderr.lower() + r_esc.stdout.lower())

            # 4. B12-29: SIGTERM sent ONLY to profile-footprint.py cleanly terminates BOTH monitor and child probe!
            probe_pid_file = tmp / 'probe-b12-29.pid'
            fake_probe = tmp / 'fake-probe.sh'
            fake_probe.write_text(
                f'#!/bin/bash\n'
                f'echo $$ > "{probe_pid_file}.tmp" && mv "{probe_pid_file}.tmp" "{probe_pid_file}"\n'
                f'echo "MEMPHASE cleared-0 {{\\"cleared\\":true,\\"math\\":0,\\"stages\\":0,\\"heading\\":\\"Cleared\\"}}" >&2\n'
                f'sleep 60\n',
                encoding='utf-8',
            )
            fake_probe.chmod(0o755)
            fp_out = tmp / 'fp-out'
            driver = subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/profile-footprint.py'), str(fake_probe), str(fp_out), str(tmp)],
                env=clean_git_env(FLUX_FOOTPRINT_SETTLE_SECONDS='30'),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not probe_pid_file.is_file():
                    time.sleep(0.05)
                self.assertTrue(probe_pid_file.is_file(), 'Fake probe should have started')
                ppid = int(probe_pid_file.read_text(encoding='utf-8').strip())
                # Wait briefly so driver reaches settle sleep, then send SIGTERM ONLY to driver PID!
                time.sleep(0.6)
                os.kill(driver.pid, signal.SIGTERM)
                driver.communicate(timeout=10)
                self.assertEqual(driver.returncode, 128 + int(signal.SIGTERM))
                # Confirm child probe also exited!
                dead_dl = time.monotonic() + 5.0
                while time.monotonic() < dead_dl:
                    try:
                        os.kill(ppid, 0)
                        time.sleep(0.05)
                    except ProcessLookupError:
                        break
                with self.assertRaises(ProcessLookupError, msg='SIGTERM to profile-footprint.py must reap child probe too'):
                    os.kill(ppid, 0)
            finally:
                if driver.poll() is None:
                    driver.kill()
                    driver.wait(timeout=5)

            # 5. B12-41: verify_truncation.sh rejects non-integer FLUX_LOG_WAIT_TICKS=1.5 immediately!
            large_md = tmp / 'large.md'
            large_md.write_bytes(b'x' * 16)
            r_vt = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(large_md)],
                env=clean_git_env(FLUX_LOG_WAIT_TICKS='1.5'),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_vt.returncode, 2)
            self.assertIn('FLUX_LOG_WAIT_TICKS', r_vt.stderr)

            # 6. B12-42 & B13-45: Execute the REAL producer provenance normalization block from
            # scripts/test-issue64-product-export.sh on a raw uppercase commit & filename with spaces,
            # then validate the produced evidence with build-review-packet.py (plus negative digest control)!
            spec_pkt = importlib.util.spec_from_file_location('build_review_packet_r12', ROOT / 'scripts/issue64/build-review-packet.py')
            pkt_mod = importlib.util.module_from_spec(spec_pkt)
            spec_pkt.loader.exec_module(pkt_mod)

            prod_src = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
            m_prod = re.search(r"candidate_commit = None[\s\S]*?candidate_provenance = f'verified-build-record:\{chosen_name\}'\n", prod_src)
            self.assertIsNotNone(m_prod, 'Producer provenance normalization block must exist in test-issue64-product-export.sh')
            prov_file = tmp / 'my build record.provenance.json'
            prov_file.write_text(json.dumps({
                'executableSha256': 'B' * 64,
                'candidateCommit': 'A' * 40,
            }), encoding='utf-8')
            prov_bytes = prov_file.read_bytes()
            frozen_prov_meta = tmp / 'frozen-provenance.json'
            frozen_prov_meta.write_text(json.dumps([{
                'source': 'env',
                'originalPath': str(prov_file.resolve()),
                'originalName': prov_file.name,
                'presentAtFreeze': True,
                'frozenCopyPath': str(prov_file),
                'sha256': hashlib.sha256(prov_bytes).hexdigest(),
            }]), encoding='utf-8')
            ns_prod = {
                'Path': Path, 'json': json, 'os': os, 're': re, 'hashlib': hashlib,
                'app': tmp / 'Dummy.app',
                'executable_sha': 'b' * 64,
                'frozen_prov_meta': frozen_prov_meta,
            }
            exec(m_prod.group(0), ns_prod)

            ev = {
                'candidateCommit': ns_prod['candidate_commit'],
                'candidateProvenance': ns_prod['candidate_provenance'],
                'executableSha256': 'b' * 64,
                'candidatePDFSha256': 'c' * 64,
                'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            }
            validated = pkt_mod.validate_export_evidence(ev, 'c' * 64)
            self.assertEqual(validated['candidateCommit'], 'a' * 40)
            self.assertEqual(validated['candidateProvenance'], 'verified-build-record:my%20build%20record.provenance.json')
            # Negative control: mismatched digest must be rejected by producer (candidateCommit=None) & packet validator!
            ns_bad = dict(ns_prod, executable_sha='d' * 64)
            os.environ['FLUX_CANDIDATE_PROVENANCE_JSON'] = str(prov_file)
            try:
                exec(m_prod.group(0), ns_bad)
            finally:
                os.environ.pop('FLUX_CANDIDATE_PROVENANCE_JSON', None)
            self.assertIsNone(ns_bad['candidate_commit'])
            with self.assertRaises(ValueError):
                pkt_mod.validate_export_evidence(ev, 'e' * 64)

            # 7. B12-48: verify-ed25519.py preflight rejects OpenSSL binary that fails with I/O/tool error on negative vector!
            spec_ed = importlib.util.spec_from_file_location('verify_ed25519_r12', ROOT / 'scripts/verify-ed25519.py')
            ed_mod = importlib.util.module_from_spec(spec_ed)
            spec_ed.loader.exec_module(ed_mod)
            fake_ssl = tmp / 'fake-openssl-toolerr'
            calls_f = tmp / 'ssl-calls'
            fake_ssl.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "version" ]; then echo "OpenSSL 3.3.0"; exit 0; fi\n'
                f'n=$(cat "{calls_f}" 2>/dev/null || echo 0)\n'
                f'n=$((n + 1)); echo "$n" > "{calls_f}"\n'
                f'if [ "$n" -eq 1 ]; then echo "Signature Verified Successfully"; exit 0; fi\n'
                f'echo "Error reading input file: I/O error" >&2\n'
                f'exit 1\n',
                encoding='utf-8',
            )
            fake_ssl.chmod(0o755)
            self.assertFalse(ed_mod._preflight_openssl(str(fake_ssl)), 'Tool/I/O error on negative control must NOT pass preflight')

            # 8. B12-33, B12-37, B12-43 structural checks
            prep_src = (ROOT / 'scripts/prepare-acceptance-app.sh').read_text(encoding='utf-8')
            self.assertLess(prep_src.index('trap cleanup EXIT'), prep_src.index('mktemp -d'), 'Cleanup trap must be registered before stage allocation')
            rel_yml = (ROOT / '.github/workflows/release-build.yml').read_text(encoding='utf-8')
            self.assertIn('npm run test:bundle', rel_yml)
            sep_swift = (ROOT / 'scripts/research/issue64-math/separate-call-probe.swift').read_text(encoding='utf-8')
            self.assertIn('TestWindowPolicy', sep_swift)


if __name__ == '__main__':
    unittest.main()
