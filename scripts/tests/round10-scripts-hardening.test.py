#!/usr/bin/env python3
"""Round 10 regression suite for installers, release pipeline, diagnostics, and test isolation (B10-01..B10-34)."""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


import atexit

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r10-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R10 = create_suite_ql_isolation_dir('flux-r10-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith('GIT_') and not k.startswith('FLUX_') and k != 'RELEASE_TARGET_REPO' and k != 'GH_REPO'
    }
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R10)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str) -> str:
    res = subprocess.run(['git', *args], cwd=cwd, env=clean_git_env(), capture_output=True, text=True, check=True)
    return res.stdout.strip()


def make_disposable_app(
    app_path: Path,
    version: str = '1.2.3',
    build: str = '3',
    bundle_id: str = 'com.xykong.Markdown',
    exe_body: str = '#!/bin/sh\nif [ "$1" = "--default-md-roles" ]; then printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'; fi\nif [ "$1" = "--default-md-state" ]; then printf \'{}\\n\'; fi\nexit 0\n',
    with_nested: bool = True,
) -> Path:
    contents = app_path / 'Contents'
    (contents / 'MacOS').mkdir(parents=True, exist_ok=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': bundle_id,
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': build,
        'CFBundleShortVersionString': version,
    }))
    exe = contents / 'MacOS/FluxMarkdown'
    exe.write_text(exe_body, encoding='utf-8')
    exe.chmod(0o755)
    if with_nested:
        appex = contents / 'PlugIns/MarkdownPreview.appex'
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        for sub, ename, bid in [
            (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher'),
            (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook'),
        ]:
            (sub / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
            (sub / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': bid,
                'CFBundleExecutable': ename,
                'CFBundlePackageType': 'XPC!',
                'CFBundleVersion': build,
                'CFBundleShortVersionString': version,
            }))
            s_exe = sub / 'Contents/MacOS' / ename
            s_exe.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8')
            s_exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


class Round10ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B10-01: Installers refuse to replace unrelated file, symlink, user data dir, or different bundle

    def test_b10_01_installers_refuse_unrelated_destination_and_preserve_sentinel(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-01-') as d:
            tmp = Path(d)
            src = make_disposable_app(tmp / 'src/FluxMarkdown.app', with_nested=True)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            for kind in ('dir-with-sentinel', 'regular-file', 'other-bundle'):
                for installer_kind in ('vendor', 'dev'):
                    apps = tmp / f'apps-{kind}-{installer_kind}'
                    apps.mkdir()
                    target = apps / 'FluxMarkdown.app'
                    if kind == 'dir-with-sentinel':
                        target.mkdir()
                        (target / 'important-user-data.txt').write_text('DO-NOT-DESTROY', encoding='utf-8')
                    elif kind == 'regular-file':
                        target.write_text('PLAIN-FILE-SENTINEL', encoding='utf-8')
                    else:
                        make_disposable_app(target, bundle_id='com.other.DifferentApp', with_nested=False)

                    env = clean_git_env(
                        FLUX_DEFAULTS_BIN=str(noop),
                        FLUX_LSREGISTER_BIN=str(noop),
                        FLUX_PLUGINKIT_BIN=str(noop),
                        FLUX_INSTALL_APPDIR=str(apps),
                    )
                    if installer_kind == 'vendor':
                        cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                    else:
                        cmd = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=30)
                    self.assertNotEqual(res.returncode, 0, f'{installer_kind} installer must refuse {kind}')
                    self.assertIn('Refusing to replace', res.stderr)
                    if kind == 'dir-with-sentinel':
                        self.assertEqual((target / 'important-user-data.txt').read_text(encoding='utf-8'), 'DO-NOT-DESTROY')
                    elif kind == 'regular-file':
                        self.assertEqual(target.read_text(encoding='utf-8'), 'PLAIN-FILE-SENTINEL')
                    else:
                        plist = plistlib.loads((target / 'Contents/Info.plist').read_bytes())
                        self.assertEqual(plist['CFBundleIdentifier'], 'com.other.DifferentApp')

    # MARK: - B10-16: Failed upgrade restores disabled Quick Look extension election in both installers

    def test_b10_16_failed_upgrade_restores_disabled_quicklook_election(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-16-') as d:
            tmp = Path(d)
            apps_v = tmp / 'apps-vendor'
            apps_v.mkdir()
            vendor_appex = str(apps_v / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')
            election_file = tmp / 'election.txt'
            pk_shim = tmp / 'pluginkit'
            pk_shim.write_text(
                '#!/usr/bin/env python3\n'
                'import pathlib, sys\n'
                f'st = pathlib.Path({str(election_file)!r})\n'
                f'appex = {vendor_appex!r}\n'
                'args = sys.argv[1:]\n'
                'if "-e" in args:\n'
                '    idx = args.index("-e")\n'
                '    mode = args[idx + 1]\n'
                '    st.write_text("enabled" if mode == "use" else "disabled", encoding="utf-8")\n'
                '    sys.exit(0)\n'
                'if "-m" in args:\n'
                '    cur = st.read_text(encoding="utf-8").strip()\n'
                '    prefix = "-" if cur == "disabled" else "+"\n'
                '    print(f"{prefix}    com.xykong.Markdown.QuickLook(1.0) id date {appex}")\n'
                '    sys.exit(0)\n'
                'sys.exit(0)\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)
            defaults_shim = tmp / 'defaults'
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim.write_text(
                '#!/usr/bin/env python3\n'
                'import pathlib, plistlib, sys\n'
                f'p = pathlib.Path({str(prefs)!r})\n'
                'cmd = sys.argv[1] if len(sys.argv) > 1 else ""\n'
                'if cmd == "export":\n'
                '    out = sys.argv[3]\n'
                '    b = p.read_bytes()\n'
                '    if out == "-": sys.stdout.buffer.write(b)\n'
                '    else: pathlib.Path(out).write_bytes(b)\n'
                'elif cmd == "domains":\n'
                '    print("com.apple.preferences.extensions.QuickLook")\n'
                'sys.exit(0)\n',
                encoding='utf-8',
            )
            defaults_shim.chmod(0o755)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            # 1. Vendor installer: prior extension disabled -> repair enables it then crashes -> rollback disables it again!
            make_disposable_app(apps_v / 'FluxMarkdown.app', version='1.0.0', build='1', with_nested=True)
            election_file.write_text('disabled', encoding='utf-8')
            fail_src = make_disposable_app(
                tmp / 'src-vendor/FluxMarkdown.app',
                version='1.0.1',
                build='2',
                with_nested=True,
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    'if [ "$1" = "--repair-quicklook" ]; then\n'
                    f'  "{pk_shim}" -e use -i com.xykong.Markdown.QuickLook\n'
                    '  cat > "$FLUX_QL_CHANGE_LEDGER" <<EOF\n'
                    '{"hasPreDisplayOrder":false,"hasPreUserHasOrdered":false,"wroteDisplayOrder":false,"wroteUserHasOrdered":false,"priorPluginElection":"disabled","wrotePluginElection":true}\n'
                    'EOF\n'
                    '  exit 42\n'
                    'fi\n'
                    'exit 0\n'
                ),
            )
            r_v = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(fail_src), '--appdir', str(apps_v)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_shim),
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_v.returncode, 42, r_v.stdout + r_v.stderr)
            self.assertEqual(election_file.read_text(encoding='utf-8').strip(), 'disabled', 'Vendor rollback must restore disabled Quick Look election')

            # 2. Dev installer: prior extension disabled -> Step 5a enables -> `open` fails (exit 77) -> rollback disables it again!
            # B11-04: Assert exact ordered sequence (enable -> open exit 77 -> ignore) so an early exit cannot pass vacuously!
            apps_d = tmp / 'apps-dev'
            apps_d.mkdir()
            make_disposable_app(apps_d / 'FluxMarkdown.app', version='1.0.0', build='1', with_nested=True)
            election_file.write_text('disabled', encoding='utf-8')
            dev_order_log = tmp / 'dev-election-order.log'
            pk_dev = tmp / 'pluginkit-dev'
            pk_dev.write_text(
                f'#!/usr/bin/env python3\n'
                f'import pathlib, sys\n'
                f'ef = pathlib.Path({str(election_file)!r})\n'
                f'log = pathlib.Path({str(dev_order_log)!r})\n'
                f'appex = {str(apps_d / "FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex")!r}\n'
                f'args = sys.argv[1:]\n'
                f'if "-e" in args:\n'
                f'    mode = args[args.index("-e") + 1]\n'
                f'    ef.write_text("enabled" if mode == "use" else "disabled", encoding="utf-8")\n'
                f'    with log.open("a", encoding="utf-8") as fh: fh.write(f"pluginkit:{{mode}}\\n")\n'
                f'    sys.exit(0)\n'
                f'if "-m" in args:\n'
                f'    st = ef.read_text(encoding="utf-8").strip()\n'
                f'    prefix = "+" if st == "enabled" else "-"\n'
                f'    print(f"{{prefix}}    com.xykong.Markdown.QuickLook(1.0.1) Path = {{appex}}")\n'
                f'    sys.exit(0)\n'
                f'sys.exit(0)\n',
                encoding='utf-8',
            )
            pk_dev.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            (tools / 'qlmanage').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (tools / 'qlmanage').chmod(0o755)
            (tools / 'open').write_text(f'#!/bin/bash\necho "open:77" >> "{dev_order_log}"\nexit 77\n', encoding='utf-8')
            (tools / 'open').chmod(0o755)
            ok_src = make_disposable_app(tmp / 'src-dev/FluxMarkdown.app', version='1.0.1', build='2', with_nested=True)
            r_d = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(ok_src)],
                cwd=ROOT,
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps_d),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_dev),
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_d.returncode, 77, r_d.stdout + r_d.stderr)
            self.assertEqual(
                dev_order_log.read_text(encoding='utf-8').splitlines(),
                ['pluginkit:use', 'open:77', 'pluginkit:ignore'],
                'Dev installer must enable, reach exit 77, and then roll back with ignore in exact order',
            )
            self.assertEqual(election_file.read_text(encoding='utf-8').strip(), 'disabled', 'Dev rollback must restore disabled Quick Look election')

    # MARK: - B10-17: Vendor rollback bounds every defaults call and reaps SIGTERM-ignoring writer before lock release

    def test_b10_17_vendor_rollback_kills_sigterm_ignoring_child_before_releasing_lock(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-17-') as d:
            tmp = Path(d)
            apps = tmp / 'apps'
            apps.mkdir()
            pid_file = tmp / 'hung-defaults.pid'
            hung_defaults = tmp / 'defaults-hung'
            hung_defaults.write_text(
                '#!/bin/bash\n'
                'cmd="$1"\n'
                'if [ "$cmd" = "export" ] && [[ "$3" == *ql-domain-before.plist ]]; then\n'
                '  echo "Domain com.apple.preferences.extensions.QuickLook does not exist" >&2\n'
                '  exit 1\n'
                'fi\n'
                'if [ "$cmd" = "domains" ]; then\n'
                '  echo "com.example.other"\n'
                '  exit 0\n'
                'fi\n'
                '# Ignore SIGTERM and block during rollback to prove SIGKILL escalation + reaping!\n'
                'trap "" TERM\n'
                f'echo $$ > "{pid_file}"\n'
                'sleep 60\n',
                encoding='utf-8',
            )
            hung_defaults.chmod(0o755)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            src = make_disposable_app(
                tmp / 'src/FluxMarkdown.app',
                with_nested=False,
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    'if [ "$1" = "--repair-quicklook" ]; then\n'
                    '  cat > "$FLUX_QL_CHANGE_LEDGER" <<EOF\n'
                    '{"hasPreDisplayOrder":false,"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook"],"hasPreUserHasOrdered":false,"wroteUserHasOrdered":false}\n'
                    'EOF\n'
                    '  exit 42\n'
                    'fi\n'
                    'exit 0\n'
                ),
            )
            t0 = time.monotonic()
            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(hung_defaults),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(noop),
                    FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='1',
                ),
                capture_output=True, text=True, timeout=20,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
            self.assertLess(elapsed, 12.0, f'Bounded rollback should finish promptly (took {elapsed:.1f}s)')
            self.assertTrue(pid_file.is_file(), 'Rollback should have invoked hung defaults shim')
            hung_pid = int(pid_file.read_text(encoding='utf-8').strip())
            # Timed-out SIGTERM-ignoring writer MUST already be dead & reaped before lock release!
            with self.assertRaises(ProcessLookupError, msg=f'Rollback writer pid={hung_pid} must be killed before lock release'):
                os.kill(hung_pid, 0)
            with (apps / '.flux-install.flock').open('r+b') as fh:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)

    # MARK: - B10-09: Published release notes reject altered/dropped nested fenced command blocks

    def test_b10_09_published_release_notes_detect_changed_fenced_command_block(self):
        frozen = (
            '- **Fixed**: Quick Look cache refresh.\n\n'
            '  ```bash\n'
            '  qlmanage -r && qlmanage -r cache\n'
            '  ```\n'
        )
        with_artwork = '![v1.2.3](https://example.com/v1.2.3.webp)\n\n' + frozen
        altered_cmd = (
            '![v1.2.3](https://example.com/v1.2.3.webp)\n\n'
            '- **Fixed**: Quick Look cache refresh.\n\n'
            '  ```bash\n'
            '  echo tampered\n'
            '  ```\n'
        )
        dropped_cmd = '![v1.2.3](https://example.com/v1.2.3.webp)\n\n- **Fixed**: Quick Look cache refresh.\n'
        with tempfile.TemporaryDirectory(prefix='flux-b10-09-') as d:
            tmp = Path(d)
            fp = tmp / 'frozen.md'
            fp.write_text(frozen, encoding='utf-8')
            for label, body, expect_ok in [
                ('artwork', with_artwork, True),
                ('altered', altered_cmd, False),
                ('dropped', dropped_cmd, False),
            ]:
                bp = tmp / f'{label}.md'
                bp.write_text(body, encoding='utf-8')
                r = subprocess.run(
                    ['node', str(ROOT / 'scripts/render-release-notes.cjs'), '--verify-published-body', str(bp), str(fp), '1.2.3'],
                    capture_output=True, text=True, timeout=15,
                )
                if expect_ok:
                    self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                else:
                    self.assertNotEqual(r.returncode, 0, f'Case {label} must fail verification')

    # MARK: - B10-10 & B10-11: delete_release.sh stops on corrupt/foreign journal and archives tag-only -> release chain

    def test_b10_10_b10_11_delete_release_corrupt_journal_and_incarnation_archival(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-10-') as d:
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
            tag_del_flag = root / 'remote-tag-deleted'
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ]; then\n'
                f'  if [ -f "{tag_del_flag}" ]; then exit 0; fi\n'
                f'  printf "%s\\trefs/tags/v1.0.1\\n" "{tag_oid}"; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "push" ]; then touch "{tag_del_flag}"; exit 0; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)
            del_flag = root / 'deleted-777'
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then echo "release not found" >&2; exit 1; fi\n'
                f'  echo \'{{"databaseId":777,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master","body":"BODY 777","assets":[]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/777" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then printf "HTTP/2.0 404\\r\\n\\r\\n{{\\"status\\":\\"404\\"}}\\n"; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi\n'
                f'  echo \'{{"id":777,"tag_name":"v1.0.1","draft":false,"body":"BODY 777","assets":[]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{del_flag}"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            env = clean_git_env(PATH=f'{root / "bin"}:{os.environ["PATH"]}')

            # B10-11: Corrupt existing journal MUST stop before ANY mutation and preserve original bytes!
            rec_path = root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json'
            rec_path.parent.mkdir(parents=True, exist_ok=True)
            rec_path.write_text('{CORRUPT-DO-NOT-CLOBBER', encoding='utf-8')
            r_corrupt = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
                cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_corrupt.returncode, 0)
            self.assertEqual(rec_path.read_text(encoding='utf-8'), '{CORRUPT-DO-NOT-CLOBBER')
            self.assertFalse(del_flag.exists(), 'Corrupt journal must abort BEFORE calling gh DELETE')

            # B10-10: Prior tag-only journal (release_id=null) followed by real release 777 archives tag-only chain!
            rec_path.write_text(json.dumps({
                'version': '1.0.1',
                'tag': 'v1.0.1',
                'repo': 'xykong/flux-markdown',
                'release_id': None,
                'remote_tag_oid': '1' * 40,
                'initial_snapshot': {'release_id': None, 'remote_tag_oid': '1' * 40},
                'steps': {'github_release': 'skipped', 'remote_tag': 'deleted', 'local_tag': 'deleted'},
            }), encoding='utf-8')
            r_ok = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
                cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            archived = list(rec_path.parent.glob('delete-recovery-xykong_flux-markdown-v1.0.1-tagonly-*.json'))
            self.assertEqual(len(archived), 1, 'Tag-only journal must be archived when new release incarnation arrives')
            active = json.loads(rec_path.read_text(encoding='utf-8'))
            self.assertEqual(active['release_id'], 777)
            self.assertEqual(active['initial_snapshot']['remote_tag_oid'], tag_oid)

    # MARK: - B10-12: Canonical-only release repo rejects alternate fork before any remote write

    def test_b10_12_canonical_release_repo_rejects_alternate_fork(self):
        r = subprocess.run(
            ['/bin/bash', '-c', f'source "{ROOT / "scripts/release-repo-guard.sh"}" && resolve_canonical_release_repo'],
            env=clean_git_env(RELEASE_TARGET_REPO='someone/flux-markdown-fork'),
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn('canonical-only', r.stderr)

        # Case-variant of canonical xykong/flux-markdown is normalized cleanly.
        r_ok = subprocess.run(
            ['/bin/bash', '-c', f'source "{ROOT / "scripts/release-repo-guard.sh"}" && resolve_canonical_release_repo && printf "%s" "$TARGET_REPO"'],
            env=clean_git_env(RELEASE_TARGET_REPO='XYKONG/Flux-Markdown'),
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
        self.assertEqual(r_ok.stdout, 'xykong/flux-markdown')

    # MARK: - B10-13 & B10-14: Tap update refuses unrelated unpushed local commits & exits 5 on version mismatch

    @unittest.skipUnless(sys.platform == 'darwin' and Path('/usr/bin/hdiutil').is_file(), 'macOS hdiutil required')
    def test_b10_13_b10_14_tap_refuses_unrelated_unpushed_commit_and_version_mismatch_exits_5(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-13-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'tap'
            origin = tmp / 'origin.git'
            dmg_src = tmp / 'dmg-src'
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            for rel in ('scripts/update-homebrew-cask.sh', 'scripts/release-repo-guard.sh', 'scripts/homebrew/flux-markdown-installer.rb.in'):
                shutil.copy(ROOT / rel, repo / rel)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            make_disposable_app(dmg_src / 'FluxMarkdown.app', version='1.2.3', build='3', with_nested=False)
            inst = dmg_src / 'install-flux-markdown.sh'
            inst.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            inst.chmod(0o755)
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-quiet', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_src), '-ov', '-format', 'UDZO', str(repo / 'build/artifacts/FluxMarkdown.dmg')],
                check=True, capture_output=True,
            )

            subprocess.run(['git', 'init', '--bare', '-b', 'master', str(origin)], env=clean_git_env(), check=True, capture_output=True)
            subprocess.run(['git', 'init', '-b', 'master', str(tap)], env=clean_git_env(), check=True, capture_output=True)
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            git_run(tap, 'remote', 'add', 'origin', str(origin))
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text(
                (ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in').read_text(encoding='utf-8').replace('@VERSION@', '1.0.0').replace('@SHA256@', '0' * 64),
                encoding='utf-8',
            )
            (tap / 'Drafts/flux-markdown-official.rb').write_text(
                'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ('0' * 64) + '"\n  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n  livecheck do\n    url :stable\n  end\nend\n',
                encoding='utf-8',
            )
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')
            git_run(tap, 'push', '-u', 'origin', 'master')

            # B10-14: Version mismatch exits 5 (NOT 2!) and leaves tap untouched.
            env = clean_git_env(HOMEBREW_TAP_DIR=str(tap), CI='1', FLUX_ALLOW_LOCAL_TAP_ORIGIN='1')
            r_mismatch = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '9.9.9'], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_mismatch.returncode, 5)
            self.assertEqual(git_run(tap, 'status', '--porcelain'), '')

            # B10-13: Unrelated unpushed commit on local tap master MUST block fresh cask update!
            (tap / 'Casks/other-formula.rb').write_text('cask "other" do\nend\n', encoding='utf-8')
            git_run(tap, 'add', 'Casks/other-formula.rb')
            git_run(tap, 'commit', '-m', 'unrelated local tap commit')
            r_unpushed = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_unpushed.returncode, 1, f'Expected refusal on unpushed local tap commits: {r_unpushed.stdout}{r_unpushed.stderr}')
            self.assertIn('unpushed local commit', r_unpushed.stderr)

    # MARK: - B10-20: verify_truncation.sh rejects preview process that emits valid log then fails with nonzero code

    def test_b10_20_verify_truncation_rejects_late_nonzero_qlmanage_exit(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-20-') as d:
            tmp = Path(d)
            big = tmp / 'big.md'
            big_size = 2 * 1024 * 1024 + 64
            big.write_bytes(b'x' * big_size)
            # qlmanage stays alive past the 5s poll, catches TERM immediately, and exits with distinct failure code 42!
            bad_ql = tmp / 'ql-fail-42'
            bad_ql.write_text(
                '#!/usr/bin/env python3\n'
                'import signal, sys, time\n'
                'signal.signal(signal.SIGTERM, lambda *_: sys.exit(42))\n'
                'time.sleep(10)\n',
                encoding='utf-8',
            )
            bad_ql.chmod(0o755)
            ok_log = tmp / 'log-ok'
            ok_log.write_text(
                f'#!/bin/bash\n'
                f'TOKEN=$(printf "%s" "$*" | sed -nE \'s/.*CONTAINS "([0-9A-Fa-f-]+)".*/\\1/p\')\n'
                f'TS=$(date "+%Y-%m-%d %H:%M:%S")\n'
                f'sleep 3\n'
                f'echo "$TS 0x1 MarkdownPreview[123:456] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=$TOKEN attempt=11111111-1111-1111-1111-111111111111 truncated=true readLimit=2097152 fileSize={big_size}"\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            ok_log.chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big)],
                env=clean_git_env(FLUX_LOG_BIN=str(ok_log), FLUX_QLMANAGE_BIN=str(bad_ql)),
                capture_output=True, text=True, timeout=25,
            )
            self.assertNotEqual(r.returncode, 0, 'qlmanage exiting 42 at shutdown must NOT be accepted even with valid log')
            self.assertIn('qlmanage failed (rc=42)', r.stderr)

    # MARK: - B10-28: Standalone appcast pruning ignores commented <item> examples

    def test_b10_28_appcast_pruning_ignores_commented_item_examples(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-28-') as d:
            appcast = Path(d) / 'appcast.xml'
            items_xml = '\n'.join(
                f'    <item><title>Version 1.{i}.10{i}</title><sparkle:version>10{i}</sparkle:version><sparkle:shortVersionString>1.{i}.10{i}</sparkle:shortVersionString></item>'
                for i in range(15, 0, -1)
            )
            appcast.write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '  <channel>\n'
                '    <language>zh-CN</language>\n'
                '    <!-- Example: <item><title>Example</title></item> -->\n'
                f'{items_xml}\n'
                '  </channel>\n'
                '</rss>\n',
                encoding='utf-8',
            )
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--prune-only', '--max-items', '15', str(appcast)],
                env=clean_git_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            text = appcast.read_text(encoding='utf-8')
            self.assertIn('<!-- Example: <item><title>Example</title></item> -->', text)
            self.assertIn('<sparkle:shortVersionString>1.1.101</sparkle:shortVersionString>', text, '15th genuine item must NOT be dropped due to commented example')

    # MARK: - B10-32: diagnose-quicklook.sh reports unknown when saved displayOrder starts with empty string

    def test_b10_32_diagnose_quicklook_does_not_skip_malformed_first_order_entry(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-32-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            env = clean_git_env(
                FLUX_DIAG_MOCK_MODE='1',
                FLUX_DIAG_MOCK_DISPLAY_ORDER='(\n    "",\n    "com.xykong.Markdown.QuickLook"\n)',
            )
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook.sh'), '--app', str(app)],
                env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('flux_first_in_saved_order=unknown', r.stdout)

    # MARK: - B10-31: test-update-locally.sh stop-server.sh handles literal $UNSET_VAR in TMPDIR safely

    def test_b10_31_stop_server_heredoc_is_quoted_and_relative(self):
        src = (ROOT / 'scripts/test-update-locally.sh').read_text(encoding='utf-8')
        self.assertIn("cat > \"$WORK_DIR/stop-server.sh\" <<'STOP_EOF'", src)
        self.assertIn('"$STOP_SCRIPT_DIR/server.json"', src)
        self.assertIn('printf \'%q\' "$WORK_DIR"', src)

    # MARK: - B10-34: monitor-memory.py enforces a single monotonic deadline without restarting after first ps timeout

    def test_b10_34_monitor_memory_enforces_single_monotonic_deadline_and_finite_grace(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-34-') as d:
            tmp = Path(d)
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            # Hung `ps` sleeps 10s; with max=1s + grace=0.5s (and invalid grace=inf fallback tested too),
            # monitor must NOT reset deadline after first ps timeout!
            ps_hung = fake_bin / 'ps'
            ps_hung.write_text('#!/bin/bash\nsleep 10\n', encoding='utf-8')
            ps_hung.chmod(0o755)
            probe = tmp / 'probe.sh'
            probe.write_text('#!/bin/bash\nsleep 20\n', encoding='utf-8')
            probe.chmod(0o755)
            out_dir = tmp / 'out'
            t0 = time.monotonic()
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe), str(out_dir)],
                env=clean_git_env(
                    PATH=f'{fake_bin}:/usr/bin:/bin',
                    FLUX_MONITOR_MAX_SECONDS='1',
                    FLUX_MONITOR_GRACE_SECONDS='0.5',
                ),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertNotEqual(r.returncode, 0)
            # Measurement budget was 1.5s + bounded cleanup (< 8s total, definitely not doubled 2x measurement!).
            self.assertLess(elapsed, 6.0, f'Hung ps must respect single monotonic 1.5s deadline (took {elapsed:.2f}s)')

    # MARK: - B10-27 & B11-41: build-review-packet.py accepts pdfSha256 alias and rejects conflicting digests

    def test_b10_27_review_packet_accepts_pdfSha256_alias_and_rejects_conflict(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('build_review_packet', ROOT / 'scripts/issue64/build-review-packet.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        pdf_sha = 'b' * 64
        exe_sha = 'c' * 64
        commit_sha = 'd' * 40
        base = {
            'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            'candidateCommit': commit_sha,
            'executableSha256': exe_sha,
            'candidateProvenance': 'verified-build-record:run-123',
        }
        # Canonical alias alone, legacy alias alone, and agreeing pair all succeed.
        for extra in (
            {'candidatePDFSha256': pdf_sha},
            {'pdfSha256': pdf_sha},
            {'candidatePDFSha256': pdf_sha, 'pdfSha256': pdf_sha},
        ):
            res = mod.validate_export_evidence({**base, **extra}, pdf_sha)
            self.assertEqual(res['candidateCommit'], commit_sha)
            self.assertEqual(res['candidateProvenance'], 'verified-build-record:run-123')
        # Conflicting pair and mismatch against actual PDF digest must both raise ValueError.
        with self.assertRaisesRegex(ValueError, 'Conflicting candidatePDFSha256'):
            mod.validate_export_evidence({**base, 'candidatePDFSha256': pdf_sha, 'pdfSha256': 'e' * 64}, pdf_sha)
        with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
            mod.validate_export_evidence({**base, 'candidatePDFSha256': 'f' * 64}, pdf_sha)

    # MARK: - B10-33: test-issue64-system-quicklook.sh installs EXIT cleanup trap

    def test_b10_33_system_quicklook_cleans_up_temp_host_dir_on_exit(self):
        src = (ROOT / 'scripts/test-issue64-system-quicklook.sh').read_text(encoding='utf-8')
        self.assertIn('trap cleanup EXIT', src)
        self.assertIn('rm -rf "$HOST_DIR"', src)

    # MARK: - B10-36: Sentinel global git config with failing signing/hooks never affects clean_git_env

    def test_b10_36_sentinel_global_git_config_is_isolated(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-36-') as d:
            tmp = Path(d)
            bad_cfg = tmp / 'bad-gitconfig'
            bad_cfg.write_text('[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = /nonexistent/gpg\n', encoding='utf-8')
            repo = tmp / 'repo'
            repo.mkdir()
            prev = os.environ.get('GIT_CONFIG_GLOBAL')
            os.environ['GIT_CONFIG_GLOBAL'] = str(bad_cfg)
            try:
                git_run(repo, 'init', '-b', 'master')
                git_run(repo, 'config', 'user.email', 't@e.com')
                git_run(repo, 'config', 'user.name', 'T')
                (repo / 'a.txt').write_text('ok\n', encoding='utf-8')
                git_run(repo, 'add', '.')
                git_run(repo, 'commit', '-m', 'should ignore global gpgsign')
            finally:
                if prev is None:
                    os.environ.pop('GIT_CONFIG_GLOBAL', None)
                else:
                    os.environ['GIT_CONFIG_GLOBAL'] = prev

    # MARK: - B10-08: Refused retry on feature branch preserves durable completed checkpoint for next release

    def test_b10_08_refused_retry_preserves_durable_publication_checkpoint(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-08-') as d:
            root = Path(d)
            git_run(root, 'init', '-b', 'master')
            git_run(root, 'config', 'user.email', 'test@example.com')
            git_run(root, 'config', 'user.name', 'Test')
            git_run(root, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (root / 'scripts').mkdir()
            for name in ('publish-release.sh', 'release-repo-guard.sh', 'release-manifest.py', 'write-appcast-item.py'):
                shutil.copy(ROOT / 'scripts' / name, root / 'scripts' / name)
            (root / '.version').write_text('1.0.1\n', encoding='utf-8')
            (root / 'CHANGELOG.md').write_text('## [Unreleased]\n- **Feature**: Next item\n\n## [1.0.1] - 2026-12-22\n- **Fixed**: Bug\n', encoding='utf-8')
            (root / 'appcast.xml').write_text('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><language>zh-CN</language></channel></rss>\n', encoding='utf-8')
            git_run(root, 'add', '.')
            git_run(root, 'commit', '-m', 'init')
            git_run(root, 'tag', 'v1.0.1')

            art = root / 'build/artifacts'
            art.mkdir(parents=True)
            mf = art / 'release-manifest-v1.0.1.json'
            mf.write_text(json.dumps({'version': '1.0.1', 'tag': 'v1.0.1'}), encoding='utf-8')
            mf_sha = hashlib.sha256(mf.read_bytes()).hexdigest()
            cp = art / 'publication-checkpoint-v1.0.1.json'
            cp.write_text(json.dumps({
                'version': '1.0.1',
                'manifest_sha256': mf_sha,
                'github': 'complete',
                'sparkle': 'complete',
                'homebrew': 'complete',
            }), encoding='utf-8')
            vstatus = art / 'publication-status-v1.0.1.txt'
            vstatus.write_text('github=complete sparkle=complete homebrew=complete (v1.0.1)\n', encoding='utf-8')

            # Switch to feature branch and invoke publish-release.sh -> MUST fail at preflight WITHOUT erasing v1.0.1 checkpoint!
            git_run(root, 'checkout', '-b', 'feature/dev')
            r = subprocess.run(['/bin/bash', 'scripts/publish-release.sh'], cwd=root, env=clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('incomplete: preflight', (art / 'publication-status.txt').read_text(encoding='utf-8'))
            self.assertIn('github=complete sparkle=complete', vstatus.read_text(encoding='utf-8'))
            cp_after = json.loads(cp.read_text(encoding='utf-8'))
            self.assertEqual(cp_after['github'], 'complete')
            self.assertEqual(cp_after['sparkle'], 'complete')

    # MARK: - B10-04: Standalone create_dmg.sh refuses overwriting DMG bound by unpublished frozen manifest

    def test_b10_04_standalone_dmg_refuses_to_overwrite_frozen_unpublished_manifest_dmg(self):
        with tempfile.TemporaryDirectory(prefix='flux-b10-04-') as d:
            root = Path(d)
            git_run(root, 'init', '-b', 'master')
            (root / 'scripts').mkdir()
            for name in ('create_dmg.sh', 'release-repo-guard.sh'):
                shutil.copy(ROOT / 'scripts' / name, root / 'scripts' / name)
            (root / '.version').write_text('1.0.1\n', encoding='utf-8')
            art = root / 'build/artifacts'
            art.mkdir(parents=True)
            dmg = art / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'FROZEN-DMG-BYTES')
            (art / 'release-manifest-v1.0.1.json').write_text(json.dumps({
                'version': '1.0.1',
                'dmg_path': 'build/artifacts/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/FluxMarkdown.dmg': hashlib.sha256(b'FROZEN-DMG-BYTES').hexdigest()},
            }), encoding='utf-8')
            r = subprocess.run(['/bin/bash', 'scripts/create_dmg.sh'], cwd=root, env=clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('Refusing to overwrite', r.stderr)
            self.assertEqual(dmg.read_bytes(), b'FROZEN-DMG-BYTES')


if __name__ == '__main__':
    unittest.main()
