#!/usr/bin/env python3
"""Regression tests for Round 19 Slice 4 build, release, installation, and verification findings (B19-01..B19-26)."""
from __future__ import annotations

import datetime
import hashlib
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


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R19 = create_suite_ql_isolation_dir('flux-r19-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(('GIT_', 'APPCAST_', 'FLUX_QL_USER_')) and k not in (
            'GH_REPO', 'FLUX_DMG_PATH', 'FLUX_EXPECTED_DMG_SHA256',
            'HOMEBREW_TAP_DIR', 'HOMEBREW_TAP_REPO', 'FLUX_ALLOW_LOCAL_TAP_ORIGIN',
            'RELEASE_TARGET_REPO', 'GITHUB_REPOSITORY',
        )
    }
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R19)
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


def wait_for_file(path: Path, timeout: float = 8.0) -> bool:
    dl = time.monotonic() + timeout
    while time.monotonic() < dl:
        if path.exists():
            return True
        time.sleep(0.02)
    return path.exists()


def wait_for_dead(pid: int, timeout: float = 5.0) -> bool:
    dl = time.monotonic() + timeout
    while time.monotonic() < dl:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.02)
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True


def make_disposable_app(app_path: Path, *, marker: str = 'v1', repair_body: str | None = None, with_nested: bool = True) -> Path:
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
                'CFBundleShortVersionString': '1.0.0',
                'CFBundleVersion': '1',
            }))
            sub_exe = sub / 'Contents/MacOS' / exe_name
            sub_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            sub_exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '1.0.0',
        'CFBundleVersion': '1',
    }))
    (contents / 'Resources/marker').write_text(marker, encoding='utf-8')
    exe = contents / 'MacOS/FluxMarkdown'
    default_body = (
        'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
        'if [ "$1" = "--repair-quicklook" ]; then echo "editor_verification=preserved"; exit 0; fi\n'
        'if [ "$1" = "--register-only" ] && [ "$#" -eq 1 ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
        '  exit 0\n'
        'fi\n'
        'exit 2\n'
    )
    if repair_body is not None:
        script_body = (
            '#!/bin/bash\n'
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "$1" = "--repair-quicklook" ]; then\n'
            + repair_body
            + '\nfi\n'
            'if [ "$1" = "--register-only" ] && [ "$#" -eq 1 ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
            '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
            '  exit 0\n'
            'fi\n'
            'exit 2\n'
        )
    else:
        script_body = '#!/bin/bash\n' + default_body
    exe.write_text(script_body, encoding='utf-8')
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_defaults_shim(path: Path, prefs_plist: Path) -> Path:
    path.write_text(
        f'''#!/usr/bin/env python3
import plistlib, shutil, sys
from pathlib import Path
prefs = Path({str(prefs_plist)!r})
args = sys.argv[1:]
if len(args) >= 2 and args[0] == 'domains':
    print('com.apple.quicklook.ui.helper')
    sys.exit(0)
if len(args) >= 3 and args[0] == 'export':
    out = args[2]
    data = prefs.read_bytes() if prefs.is_file() else plistlib.dumps({{}})
    if out == '-':
        sys.stdout.buffer.write(data)
    else:
        Path(out).write_bytes(data)
    sys.exit(0)
if len(args) >= 3 and args[0] == 'import':
    src = args[2]
    data = sys.stdin.buffer.read() if src == '-' else Path(src).read_bytes()
    prefs.write_bytes(data)
    sys.exit(0)
if len(args) >= 3 and args[0] == 'read':
    d = plistlib.loads(prefs.read_bytes()) if prefs.is_file() else {{}}
    k = args[2]
    if k not in d:
        sys.exit(1)
    print(d[k])
    sys.exit(0)
if len(args) >= 4 and args[0] == 'write':
    d = plistlib.loads(prefs.read_bytes()) if prefs.is_file() else {{}}
    if len(args) >= 5 and args[3] == '-bool':
        d[args[2]] = (args[4].lower() in ('true', 'yes', '1'))
    elif len(args) >= 5 and args[3] == '-array':
        d[args[2]] = args[4:]
    else:
        d[args[2]] = args[3]
    prefs.write_bytes(plistlib.dumps(d))
    sys.exit(0)
if len(args) >= 3 and args[0] == 'delete':
    d = plistlib.loads(prefs.read_bytes()) if prefs.is_file() else {{}}
    d.pop(args[2], None)
    prefs.write_bytes(plistlib.dumps(d))
    sys.exit(0)
sys.exit(0)
''',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


def make_strict_open_shim(path: Path, expected_app: Path) -> Path:
    path.write_text(
        '''#!/usr/bin/env python3
import os, sys
from pathlib import Path
out_file = None
token = None
args = sys.argv[1:]
i = 0
while i < len(args):
    if args[i] == '-o' and i + 1 < len(args):
        out_file = args[i + 1]
        i += 2
    elif args[i] == '--env' and i + 1 < len(args):
        if args[i + 1].startswith('FLUX_REGISTER_ONLY_ACK_TOKEN='):
            token = args[i + 1].split('=', 1)[1]
        i += 2
    else:
        i += 1
if out_file and token:
    Path(out_file).write_text(f'flux_register_only_ack={token}\\n', encoding='utf-8')
sys.exit(0)
''',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


def make_installer_env(tmp: Path, apps: Path, *, installer: str, **extra: str) -> dict[str, str]:
    prefs = tmp / 'prefs.plist'
    if not prefs.exists():
        prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
    defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
    noop = tmp / 'noop'
    noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    noop.chmod(0o755)
    pk_shim = tmp / 'pluginkit-default'
    pk_shim.write_text(
        f'#!/bin/bash\n'
        f'if [[ "$*" == *"-m"* ]]; then\n'
        f'  printf "+    com.xykong.Markdown.QuickLook(1.0.0)\\tUUID\\t2026-01-01\\t%s/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\\n" "{apps}"\n'
        f'fi\n'
        f'exit 0\n',
        encoding='utf-8',
    )
    pk_shim.chmod(0o755)
    tools = tmp / 'tools'
    tools.mkdir(exist_ok=True)
    for t in ('qlmanage', 'duti'):
        (tools / t).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (tools / t).chmod(0o755)
    make_strict_open_shim(tools / 'open', apps / 'FluxMarkdown.app')
    base = dict(
        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
        FLUX_INSTALL_APPDIR=str(apps),
        FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
        FLUX_DEFAULTS_BIN=str(defaults_shim),
        FLUX_LSREGISTER_BIN=str(noop),
        FLUX_PLUGINKIT_BIN=str(pk_shim),
    )
    base.update(extra)
    return clean_git_env(**base)


def installer_cmd(installer: str, apps: Path, new_src: Path) -> list[str]:
    if installer == 'vendor':
        return ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(new_src), '--appdir', str(apps)]
    return ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)]


class Round19ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B19-01 (P1): Interrupting shell + helper between RENAME_SWAP and rename(staged, previous.app) preserves old app

    def test_b19_01_term_shell_and_helper_between_swap_and_rename_restores_original_inode(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b19-01-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-precious', with_nested=(installer == 'dev'))
                old_stat = os.lstat(old_app)
                new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-interrupted', with_nested=(installer == 'dev'))
                env = make_installer_env(tmp, apps, installer=installer, FLUX_TEST_TERM_SHELL_AFTER_SWAP='1')
                res = subprocess.run(installer_cmd(installer, apps, new_src), cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                self.assertNotEqual(res.returncode, 0, f'{installer}: interrupted install must exit non-zero')
                self.assertTrue((apps / 'FluxMarkdown.app').is_dir(), f'{installer}: target app must still exist')
                after_stat = os.lstat(apps / 'FluxMarkdown.app')
                self.assertEqual((after_stat.st_dev, after_stat.st_ino), (old_stat.st_dev, old_stat.st_ino),
                                 f'{installer}: original app inode must be restored at public path (stderr:\n{res.stderr})')
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'old-precious')

    # MARK: - B19-02 (P1): Signal right after committed TXN replacement or during stage removal NEVER deletes committed app

    def test_b19_02_signal_after_commit_txn_or_during_stage_removal_preserves_committed_app(self):
        for installer in ('vendor', 'dev'):
            for mode in ('fresh-after-commit-txn', 'upgrade-during-stage-cleanup'):
                with self.subTest(installer=installer, mode=mode), tempfile.TemporaryDirectory(prefix=f'flux-b19-02-{installer}-{mode}-') as d:
                    tmp = Path(d)
                    apps = tmp / 'Applications'
                    apps.mkdir()
                    if mode == 'upgrade-during-stage-cleanup':
                        make_disposable_app(apps / 'FluxMarkdown.app', marker='old-v1', with_nested=(installer == 'dev'))
                    new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-committed-v2', with_nested=(installer == 'dev'))
                    extra = (
                        {'FLUX_TEST_SIGNAL_AFTER_COMMIT_TXN': '1'}
                        if mode == 'fresh-after-commit-txn'
                        else {'FLUX_TEST_SIGNAL_DURING_STAGE_CLEANUP': '1'}
                    )
                    env = make_installer_env(tmp, apps, installer=installer, **extra)
                    res = subprocess.run(installer_cmd(installer, apps, new_src), cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                    self.assertTrue((apps / 'FluxMarkdown.app').is_dir(),
                                    f'{installer}/{mode}: committed app MUST survive post-commit signal (rc={res.returncode}, stderr:\n{res.stderr})')
                    self.assertEqual(
                        (apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'),
                        'new-committed-v2',
                        f'{installer}/{mode}: committed app marker MUST survive intact',
                    )
                    leftover_stages = [
                        p for p in apps.iterdir()
                        if p.is_dir() and (p.name.startswith('.flux-install.') or p.name.startswith('.flux-dev-install.'))
                    ]
                    self.assertEqual(leftover_stages, [], f'{installer}/{mode}: stage dir should be cleaned up')

    # MARK: - B19-03 (P1): Failed release file exchange preserves concurrent edits after compensating reverse swap

    def test_b19_03_failed_release_exchanges_retain_concurrent_edits_on_reverse_swap(self):
        # 1. scripts/release.sh PY_EXCHANGE_BUMP: concurrent edit to .version after swap #1, then CHANGELOG swap fails!
        with tempfile.TemporaryDirectory(prefix='flux-b19-03-rel-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / '.version').write_text('1.2.0\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [Unreleased]\n- Item\n', encoding='utf-8')
            git_run(repo, 'add', '.version', 'CHANGELOG.md')
            git_run(repo, 'commit', '-m', 'init')
            base_commit = git_run(repo, 'rev-parse', 'HEAD')
            exp_ver_sha = hashlib.sha256((repo / '.version').read_bytes()).hexdigest()
            exp_cl_sha = hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest()
            temp_cl = tmp / 'new-changelog.md'
            temp_cl.write_text('# Changelog\n\n## [Unreleased]\n\n## [1.3.1]\n- Item\n', encoding='utf-8')
            intent_f = tmp / 'prep-intent-v1.3.1.json'
            intent_f.write_text(json.dumps({'version': '1.3.1'}), encoding='utf-8')

            rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            m = re.search(r"<<'PY_EXCHANGE_BUMP'\n(.*?)\nPY_EXCHANGE_BUMP", rel_src, re.S)
            self.assertIsNotNone(m)
            # Inject a concurrent edit to .version right after .version swaps and force CHANGELOG.md swap failure!
            patched = m.group(1).replace(
                "if not swap_pair(cl_stage, str(cl_path)):",
                "ver_path.write_text('1.3.1-CONCURRENT-USER-EDIT\\n', encoding='utf-8')\n    if True:",
                1,
            )
            r = subprocess.run(
                [sys.executable, '-', base_commit, '.version', 'CHANGELOG.md', '1.3.1', str(temp_cl), exp_ver_sha, exp_cl_sha, str(intent_f)],
                cwd=repo, input=patched, env=clean_git_env(), text=True, capture_output=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual((repo / '.version').read_text(encoding='utf-8'), '1.2.0\n')
            swap_copies = list(repo.glob('.version.swap.*'))
            self.assertEqual(len(swap_copies), 1, f'Concurrent .version edit must be retained after reverse swap:\n{r.stderr}')
            self.assertIn('1.3.1-CONCURRENT-USER-EDIT', swap_copies[0].read_text(encoding='utf-8'))
            self.assertIn(str(swap_copies[0]), r.stderr)

        # 2. scripts/create_macports_tarball.sh: concurrent edit to macports/Portfile before tarball replace failure!
        with tempfile.TemporaryDirectory(prefix='flux-b19-03-mp-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
            mp_py = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", mp_src, re.S)[-1]
            patched_mp = mp_py.replace(
                'if os.environ.get("FLUX_TEST_MACPORTS_FAIL_TARBALL_REPLACE") == "1":',
                'portfile.write_text(text + "# CONCURRENT-PORTFILE-EDIT\\n", encoding="utf-8")\n            if True:',
                1,
            )
            orig_pf = (ROOT / 'macports/Portfile').read_text(encoding='utf-8')
            (repo / 'macports/Portfile').write_text(orig_pf, encoding='utf-8')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3')
            staged_tar = tmp / 'staged.tar.gz'
            staged_tar.write_bytes(b'DETERMINISTIC-TARBALL-B19-03')
            final_tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            r = subprocess.run(
                [sys.executable, '-', str(staged_tar), str(final_tar), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                cwd=repo, input=patched_mp, env=clean_git_env(), capture_output=True, text=True, timeout=25,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual((repo / 'macports/Portfile').read_text(encoding='utf-8'), orig_pf)
            preserved = list((repo / 'macports').glob('.Portfile.*.tmp'))
            self.assertEqual(len(preserved), 1, f'Concurrent Portfile edit must be retained:\n{r.stderr}')
            self.assertIn('# CONCURRENT-PORTFILE-EDIT', preserved[0].read_text(encoding='utf-8'))

        # 3. scripts/update-homebrew-cask.sh: concurrent edit to tap cask before official cask swap fails!
        with tempfile.TemporaryDirectory(prefix='flux-b19-03-hb-') as d:
            tmp = Path(d)
            tap_p = tmp / 'flux-markdown.rb'
            off_p = tmp / 'flux-markdown-official.rb'
            orig_tap = b'cask "flux-markdown" do\n  version "1.0.0"\nend\n'
            orig_off = b'cask "flux-markdown" do\n  version "1.0.0"\nend\n'
            tap_p.write_bytes(orig_tap)
            off_p.write_bytes(orig_off)
            hb_src = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
            # Extract the exact Python swap/rollback transaction block from update-homebrew-cask.sh
            start_i = hb_src.index("tap_replaced = False")
            end_i = hb_src.index("# Verify BOTH cask files on disk")
            snippet = hb_src[start_i:end_i]
            harness = (
                "import ctypes, os, pathlib, signal, stat, sys, tempfile\n"
                "libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)\n"
                "libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]\n"
                "libc.renameatx_np.restype = ctypes.c_int\n"
                "def _swap_files(a, b): return libc.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 2) == 0\n"
                "def _fsync_dir_path(p):\n"
                "    dfd = os.open(str(p), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))\n"
                "    try: os.fsync(dfd)\n"
                "    finally: os.close(dfd)\n"
                "def stage_temp_bytes(p, b, m):\n"
                "    fd, name = tempfile.mkstemp(prefix='.cask.swap.', dir=str(p.parent))\n"
                "    os.fchmod(fd, m)\n"
                "    with os.fdopen(fd, 'wb') as f: f.write(b)\n"
                "    return name\n"
                f"tap_path = pathlib.Path({str(tap_p)!r})\n"
                f"official_path = pathlib.Path({str(off_p)!r})\n"
                f"original_tap_bytes = {orig_tap!r}\n"
                f"original_official_bytes = {orig_off!r}\n"
                "expected_tap_bytes = b'cask \"flux-markdown\" do\\n  version \"1.2.3\"\\nend\\n'\n"
                "updated_official_bytes = b'cask \"flux-markdown\" do\\n  version \"1.2.3\"\\nend\\n'\n"
                "original_tap_mode = stat.S_IMODE(tap_path.stat().st_mode)\n"
                "original_official_mode = stat.S_IMODE(official_path.stat().st_mode)\n"
                "need_tap = True\nneed_official = True\n"
                "def _defer_signal(s, f): deferred_sig.append(s)\n"
                + snippet.replace(
                    "if official_tmp is not None:\n        if not _swap_files(official_tmp, str(official_path)):",
                    "if official_tmp is not None:\n        tap_path.write_bytes(expected_tap_bytes + b'# USER-TAP-EDIT\\n')\n        if True:",
                )
            )
            r = subprocess.run([sys.executable, '-c', harness], env=clean_git_env(), capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            # R62 PC-F13: Never overwrite a live concurrent Edit B with stale orig_tap during rollback;
            # keep Edit B live at tap_p AND preserve displaced orig_tap untouched in .cask.swap.*!
            self.assertIn(b'# USER-TAP-EDIT', tap_p.read_bytes())
            preserved = list(tmp.glob('.cask.swap.*'))
            self.assertEqual(len(preserved), 1, f'Displaced original tap copy must be retained:\n{r.stderr}')
            self.assertEqual(preserved[0].read_bytes(), orig_tap)

    # MARK: - B19-04 (P1) & B19-15 (P2): Reused DMG device ownership check + unparseable mount inventory returns unknown

    def test_b19_04_and_b19_15_dmg_device_reuse_and_unparseable_inventory(self):
        # 1. B19-04: Original image detached externally, /dev/disk4 now owned by /tmp/unrelated.dmg -> ZERO detach calls!
        with tempfile.TemporaryDirectory(prefix='flux-b19-04-') as d:
            tmp = Path(d)
            our_dmg = tmp / 'our-flux.dmg'
            our_dmg.write_bytes(b'our')
            other_dmg = tmp / 'unrelated-other.dmg'
            other_dmg.write_bytes(b'other')
            missing_mp = tmp / 'gone-mount'
            detach_log = tmp / 'detach.log'
            plist_data = plistlib.dumps({
                'images': [{
                    'image-path': str(other_dmg),
                    'system-entities': [{'dev-entry': '/dev/disk4', 'mount-point': '/Volumes/Unrelated'}],
                }]
            }).decode('utf-8')
            shims = tmp / 'shims'
            shims.mkdir()
            (shims / 'hdiutil').write_text(
                f'''#!/bin/bash
if [ "$1" = "info" ]; then
  cat <<'EOF'
{plist_data}
EOF
  exit 0
fi
if [ "$1" = "detach" ]; then
  echo "$*" >> "{detach_log}"
  exit 0
fi
exit 1
''',
                encoding='utf-8',
            )
            (shims / 'hdiutil').chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh" && detach_dmg_mount_verified "{missing_mp}" "{our_dmg}" "/dev/disk4"'],
                env=clean_git_env(PATH=f'{shims}:/usr/bin:/bin'),
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertFalse(detach_log.exists(), f'Reused /dev/disk4 owned by unrelated image MUST receive ZERO detach calls; got:\n{detach_log.read_text() if detach_log.exists() else ""}')

        # 2. B19-15: Truncated/empty plist with exit 0 while backing image or captured device is known -> unknown (non-zero, keep mount dir)!
        for bad_out in ('', '<?xml version="1.0"?><plist><dict><key>images</key><array>'):
            with self.subTest(bad_out=bad_out[:12]), tempfile.TemporaryDirectory(prefix='flux-b19-15-') as d:
                tmp = Path(d)
                our_dmg = tmp / 'our-flux.dmg'
                our_dmg.write_bytes(b'our')
                mp = tmp / 'empty-mount'
                mp.mkdir()
                shims = tmp / 'shims'
                shims.mkdir()
                (shims / 'hdiutil').write_text(
                    f'#!/bin/bash\nif [ "$1" = "info" ]; then printf %s {bad_out!r}; exit 0; fi\nexit 1\n',
                    encoding='utf-8',
                )
                (shims / 'hdiutil').chmod(0o755)
                r = subprocess.run(
                    ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh" && detach_dmg_mount_verified "{mp}" "{our_dmg}" "/dev/disk9"'],
                    env=clean_git_env(PATH=f'{shims}:/usr/bin:/bin'),
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r.returncode, 0, 'Unparseable hdiutil info with known image/dev MUST NOT report clean detach')
                self.assertTrue(mp.is_dir(), 'Mount directory must be preserved while state is unknown')

    # MARK: - B19-05 (P2): Active rollback refuses replacement backup with different inode and pins original ID

    def test_b19_05_active_rollback_rejects_replacement_backup_in_swap_and_fallback(self):
        for installer in ('vendor', 'dev'):
            for disable_swap in ('0', '1'):
                with self.subTest(installer=installer, disable_swap=disable_swap), tempfile.TemporaryDirectory(prefix=f'flux-b19-05-{installer}-{disable_swap}-') as d:
                    tmp = Path(d)
                    apps = tmp / 'Applications'
                    apps.mkdir()
                    old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='original-A', with_nested=(installer == 'dev'))
                    old_st = os.lstat(old_app)
                    old_id = f'{old_st.st_dev}:{old_st.st_ino}'
                    sub_app = make_disposable_app(tmp / 'sub/FluxMarkdown.app', marker='substitute-X', with_nested=(installer == 'dev'))

                    # Registration hook swaps out `previous.app` for substitute-X, then fails registration!
                    tamper_script = tmp / 'tamper-reg'
                    tamper_script.write_text(
                        f'''#!/bin/bash
for s in "{apps}"/.flux-install.* "{apps}"/.flux-dev-install.*; do
  if [ -d "$s/previous.app" ]; then
    rm -rf "$s/previous.app"
    cp -R "{sub_app}" "$s/previous.app"
  fi
done
exit 1
''',
                        encoding='utf-8',
                    )
                    tamper_script.chmod(0o755)
                    if installer == 'vendor':
                        new_src = make_disposable_app(
                            tmp / 'src/FluxMarkdown.app',
                            marker='new-B',
                            repair_body=f'"{tamper_script}"\nexit 1\n',
                        )
                        env = make_installer_env(tmp, apps, installer=installer, FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap)
                    else:
                        new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-B', with_nested=True)
                        env = make_installer_env(
                            tmp, apps, installer=installer,
                            FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap,
                            FLUX_LSREGISTER_BIN=str(tamper_script),
                        )
                    res = subprocess.run(installer_cmd(installer, apps, new_src), cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                    self.assertNotEqual(res.returncode, 0)
                    # Substitute-X MUST NOT be installed at public target!
                    self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'new-B',
                                     f'{installer} swap={disable_swap}: substitute backup must NOT overwrite target (stderr:\n{res.stderr})')
                    txn_f = apps / '.flux-install.txn.json'
                    self.assertTrue(txn_f.is_file(), 'Unresolved rollback journal must be preserved')
                    txn = json.loads(txn_f.read_text(encoding='utf-8'))
                    self.assertEqual(txn.get('backup_id'), old_id, 'Rollback journal MUST remain pinned to original ID A')

    # MARK: - B19-06 (P2): Active rollback swap mismatch reverses swap so intervening app C stays at target

    def test_b19_06_active_rollback_swap_mismatch_keeps_intervening_app_at_target(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b19-06-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-A', with_nested=(installer == 'dev'))
                old_st = os.lstat(old_app)
                c_app = make_disposable_app(tmp / 'c/FluxMarkdown.app', marker='intervening-C', with_nested=(installer == 'dev'))
                c_st = os.lstat(c_app)
                ready_f = tmp / 'rb-ready'
                release_f = tmp / 'rb-release'

                fail_bin = tmp / 'fail-reg'
                fail_bin.write_text('#!/bin/bash\nexit 1\n', encoding='utf-8')
                fail_bin.chmod(0o755)
                if installer == 'vendor':
                    new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-B', repair_body='exit 1\n')
                    env = make_installer_env(
                        tmp, apps, installer=installer,
                        FLUX_TEST_ROLLBACK_SWAP_READY_FILE=str(ready_f),
                        FLUX_TEST_ROLLBACK_SWAP_RELEASE_FILE=str(release_f),
                    )
                else:
                    new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-B', with_nested=True)
                    env = make_installer_env(
                        tmp, apps, installer=installer,
                        FLUX_LSREGISTER_BIN=str(fail_bin),
                        FLUX_TEST_ROLLBACK_SWAP_READY_FILE=str(ready_f),
                        FLUX_TEST_ROLLBACK_SWAP_RELEASE_FILE=str(release_f),
                    )
                proc = subprocess.Popen(installer_cmd(installer, apps, new_src), cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    self.assertTrue(wait_for_file(ready_f, timeout=15.0), f'{installer}: rollback swap barrier never fired')
                    # Replace new-B with intervening-C right before active rollback RENAME_SWAP!
                    shutil.rmtree(apps / 'FluxMarkdown.app')
                    os.rename(c_app, apps / 'FluxMarkdown.app')
                    release_f.write_text('go\n', encoding='utf-8')
                    out, err = proc.communicate(timeout=20)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
                self.assertNotEqual(proc.returncode, 0)
                t_st = os.lstat(apps / 'FluxMarkdown.app')
                self.assertEqual((t_st.st_dev, t_st.st_ino), (c_st.st_dev, c_st.st_ino),
                                 f'{installer}: intervening app C MUST remain at public target (stderr:\n{err})')
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'intervening-C')
                self.assertTrue((apps / '.flux-install.txn.json').is_file(), 'Journal must stay preserved')
                # Old A must remain preserved inside stage/previous.app!
                prev_matches = list(apps.glob('.flux-*install.*/previous.app'))
                self.assertEqual(len(prev_matches), 1)
                p_st = os.lstat(prev_matches[0])
                self.assertEqual((p_st.st_dev, p_st.st_ino), (old_st.st_dev, old_st.st_ino))

    # MARK: - B19-07 (P2): Recovery crash right after bundle restore STILL runs lsregister + pluginkit on retry

    def test_b19_07_interrupted_recovery_after_bundle_restore_still_reregisters_on_retry(self):
        for installer in ('vendor', 'dev'):
            for disable_swap in ('0', '1'):
                with self.subTest(installer=installer, disable_swap=disable_swap), tempfile.TemporaryDirectory(prefix=f'flux-b19-07-{installer}-{disable_swap}-') as d:
                    tmp = Path(d)
                    apps = tmp / 'Applications'
                    apps.mkdir()
                    old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-A', with_nested=True)
                    old_st = os.lstat(old_app)
                    new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-B', with_nested=True)

                    # Manually construct a clean interrupted `phase=install` transaction where B is at target and A is in stage/previous.app!
                    stage = apps / ('.flux-install.interrupted' if installer == 'vendor' else '.flux-dev-install.interrupted')
                    stage.mkdir()
                    os.rename(old_app, stage / 'previous.app')
                    placed_b = make_disposable_app(apps / 'FluxMarkdown.app', marker='new-B', with_nested=True)
                    b_st = os.lstat(placed_b)
                    s_st = os.lstat(stage)
                    txn = {
                        'schema_version': 2,
                        'writer': installer,
                        'phase': 'install',
                        'initial_target_state': 'present',
                        'target': str(apps / 'FluxMarkdown.app'),
                        'backup': str(stage / 'previous.app'),
                        'backup_id': f'{old_st.st_dev}:{old_st.st_ino}',
                        'staged': str(stage / 'FluxMarkdown.app'),
                        'staged_id': f'{b_st.st_dev}:{b_st.st_ino}',
                        'stage_dir': str(stage),
                        'stage_dir_id': f'{s_st.st_dev}:{s_st.st_ino}',
                        'user_uid': str(os.getuid()),
                    }
                    (apps / '.flux-install.txn.json').write_text(json.dumps(txn) + '\n', encoding='utf-8')

                    ls_log = tmp / 'ls.log'
                    pk_log = tmp / 'pk.log'
                    ls_shim = tmp / 'lsregister'
                    pk_shim = tmp / 'pluginkit'
                    ls_shim.write_text(f'#!/bin/bash\necho "ls:$*" >> "{ls_log}"\nexit 0\n', encoding='utf-8')
                    pk_shim.write_text(
                        f'#!/bin/bash\n'
                        f'echo "pk:$*" >> "{pk_log}"\n'
                        f'if [[ "$*" == *"-m"* ]]; then\n'
                        f'  printf "+    com.xykong.Markdown.QuickLook(1.0.0)\\tUUID\\t2026-01-01\\t%s/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\\n" "{apps}"\n'
                        f'fi\n'
                        f'exit 0\n',
                        encoding='utf-8',
                    )
                    ls_shim.chmod(0o755)
                    pk_shim.chmod(0o755)

                    # Run 1: kill recovery IMMEDIATELY after restoring old-A on disk!
                    env1 = make_installer_env(
                        tmp, apps, installer=installer,
                        FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap,
                        FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE='1',
                        FLUX_LSREGISTER_BIN=str(ls_shim),
                        FLUX_PLUGINKIT_BIN=str(pk_shim),
                    )
                    r1 = subprocess.run(installer_cmd(installer, apps, new_src), cwd=ROOT, env=env1, capture_output=True, text=True, timeout=25)
                    self.assertNotEqual(r1.returncode, 0)
                    # Old A is now back on disk AND journal MUST already say phase=rollback, reregister_pending=True!
                    t_st = os.lstat(apps / 'FluxMarkdown.app')
                    self.assertEqual((t_st.st_dev, t_st.st_ino), (old_st.st_dev, old_st.st_ino))
                    txn_mid = json.loads((apps / '.flux-install.txn.json').read_text(encoding='utf-8'))
                    self.assertEqual(txn_mid.get('phase'), 'rollback')
                    self.assertTrue(txn_mid.get('reregister_pending'), f'{installer} swap={disable_swap}: reregister_pending must be persisted BEFORE bundle restore')

                    # Run 2: Retry recovery with a real source bundle (make repair fail after recovery if needed,
                    # or check that recovery ran lsregister + pluginkit BEFORE new install!).
                    env2 = make_installer_env(
                        tmp, apps, installer=installer,
                        FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap,
                        FLUX_LSREGISTER_BIN=str(ls_shim),
                        FLUX_PLUGINKIT_BIN=str(pk_shim),
                    )
                    r2 = subprocess.run(installer_cmd(installer, apps, new_src), cwd=ROOT, env=env2, capture_output=True, text=True, timeout=25)
                    self.assertEqual(r2.returncode, 0, f'{installer} swap={disable_swap}: retry failed:\n{r2.stderr}')
                    self.assertTrue(ls_log.is_file() and 'ls:-f' in ls_log.read_text(encoding='utf-8'),
                                    f'{installer} swap={disable_swap}: retry MUST invoke lsregister -f on restored app')
                    self.assertTrue(pk_log.is_file() and 'pk:-a' in pk_log.read_text(encoding='utf-8'),
                                    f'{installer} swap={disable_swap}: retry MUST invoke pluginkit -a on restored extension')
                    self.assertFalse((apps / '.flux-install.txn.json').exists(), 'Journal should retire cleanly after both calls succeed')

    # MARK: - B19-08 (P2): Version recovery checks displaced CHANGELOG.md swap copy before committing

    def test_b19_08_version_resume_rejects_divergent_displaced_changelog_swap(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-08-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            orig_ver = '1.2.0\n'
            orig_cl = '# Changelog\n\n## [Unreleased]\n- Item\n'
            new_ver = '1.3.1\n'
            new_cl = '# Changelog\n\n## [Unreleased]\n\n## [1.3.1]\n- Item\n'
            (repo / '.version').write_text(orig_ver, encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(orig_cl, encoding='utf-8')
            git_run(repo, 'add', '.version', 'CHANGELOG.md')
            git_run(repo, 'commit', '-m', 'init')
            base_commit = git_run(repo, 'rev-parse', 'HEAD')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            notes_b = b'## 1.3.1\n- Item\n'
            (art / 'release-notes-v1.3.1.md').write_bytes(notes_b)
            (repo / 'release_notes_tmp.md').write_bytes(notes_b)
            (art / '.bump-stage-v1.3.1-version').write_text(new_ver, encoding='utf-8')
            (art / '.bump-stage-v1.3.1-changelog').write_text(new_cl, encoding='utf-8')
            cl_swap = repo / '.CHANGELOG.swap.test'
            cl_swap.write_text(orig_cl + '- CONCURRENT-EDIT-STRANDED\n', encoding='utf-8')
            (art / 'prep-intent-v1.3.1.json').write_text(json.dumps({
                'version': '1.3.1',
                'tag': 'v1.3.1',
                'base_commit': base_commit,
                'base_version_sha256': hashlib.sha256(orig_ver.encode()).hexdigest(),
                'new_version_sha256': hashlib.sha256(new_ver.encode()).hexdigest(),
                'staged_version_path': 'build/artifacts/.bump-stage-v1.3.1-version',
                'base_changelog_sha256': hashlib.sha256(orig_cl.encode()).hexdigest(),
                'changelog_sha256': hashlib.sha256(new_cl.encode()).hexdigest(),
                'staged_changelog_path': 'build/artifacts/.bump-stage-v1.3.1-changelog',
                'changelog_swap_path': str(cl_swap),
                'version_displaced_verified': True,
                'changelog_displaced_verified': False,
                'notes_path': 'build/artifacts/release-notes-v1.3.1.md',
                'notes_sha256': hashlib.sha256(notes_b).hexdigest(),
            }), encoding='utf-8')
            (repo / '.version').write_text(new_ver, encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(new_cl, encoding='utf-8')

            rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            resume_py = re.search(r"<<'PY_RESUME_PRECOMMIT'\n(.*?)\nPY_RESUME_PRECOMMIT", rel_src, re.S).group(1)
            r_fail = subprocess.run([sys.executable, '-', '.version', 'CHANGELOG.md'], cwd=repo, input=resume_py, env=clean_git_env(), text=True, capture_output=True)
            self.assertNotEqual(r_fail.returncode, 0, 'Resume MUST reject commit when displaced CHANGELOG swap contains concurrent edit')
            self.assertIn(str(cl_swap), r_fail.stderr)
            self.assertTrue(cl_swap.is_file(), 'Divergent displaced CHANGELOG swap must be preserved untouched')
            self.assertEqual(git_run(repo, 'rev-parse', 'HEAD'), base_commit, 'No commit may occur while displaced edit is unresolved')

            # Once displaced swap matches exact base digest -> resume verifies, cleans swap, and commits!
            cl_swap.write_text(orig_cl, encoding='utf-8')
            r_ok = subprocess.run([sys.executable, '-', '.version', 'CHANGELOG.md'], cwd=repo, input=resume_py, env=clean_git_env(), text=True, capture_output=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertFalse(cl_swap.exists())
            self.assertNotEqual(git_run(repo, 'rev-parse', 'HEAD'), base_commit)

    # MARK: - B19-09 (P2): Second crash during MacPorts resume cleanup never strands resume

    def test_b19_09_macports_resume_second_crash_after_intent_or_displaced_unlink_converges(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-09-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            orig_pf = (ROOT / 'macports/Portfile').read_text(encoding='utf-8')
            (repo / 'macports/Portfile').write_text(orig_pf, encoding='utf-8')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3')
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({'version': '1.2.3', 'commit': tag_commit}), encoding='utf-8')

            # Crash exporter right after Portfile swap so export intent + displaced Portfile + staged tarball exist!
            mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
            mp_py = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", mp_src, re.S)[-1]
            staged_tar = tmp / 'staged.tar.gz'
            staged_tar.write_bytes(b'DETERMINISTIC-TARBALL-B19-09')
            final_tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            receipt = repo / 'build/artifacts/.portfile-verified-v1.2.3.sha256'
            intent_out = repo / 'build/artifacts/.portfile-export-intent-v1.2.3.json'
            r_exp = subprocess.run(
                [sys.executable, '-', str(staged_tar), str(final_tar), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                cwd=repo, input=mp_py,
                env=clean_git_env(
                    FLUX_PORTFILE_DIGEST_OUT=str(receipt),
                    FLUX_PORTFILE_INTENT_OUT=str(intent_out),
                    FLUX_TEST_MACPORTS_KILL_AFTER_PORTFILE_SWAP='1',
                ),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_exp.returncode, 137)
            rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            resume_py = re.search(r"<<'PY_RESUME_PRECOMMIT'\n(.*?)\nPY_RESUME_PRECOMMIT", rel_src, re.S).group(1)

            # First resume crashes right AFTER unlinking displaced Portfile (B26-17 retires intent LAST)!
            r_c1 = subprocess.run(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, input=resume_py,
                env=clean_git_env(FLUX_TEST_MACPORTS_RESUME_EXIT_AFTER_DISPLACED_UNLINK='1'),
                text=True, capture_output=True,
            )
            self.assertEqual(r_c1.returncode, 137)
            self.assertTrue((repo / 'build/artifacts/.portfile-export-intent-v1.2.3.json').is_file())
            self.assertEqual(
                json.loads((repo / 'build/artifacts/.portfile-export-intent-v1.2.3.json').read_text(encoding='utf-8')).get('cleanup_phase'),
                'retiring',
            )
            self.assertTrue((repo / 'build/artifacts/.portfile-verified-v1.2.3.sha256').is_file())

            # Second crash right AFTER intent unlink still converges cleanly via the durable receipt!
            r_c1b = subprocess.run(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, input=resume_py,
                env=clean_git_env(FLUX_TEST_MACPORTS_RESUME_EXIT_AFTER_INTENT_UNLINK='1'),
                text=True, capture_output=True,
            )
            self.assertEqual(r_c1b.returncode, 137)
            self.assertFalse((repo / 'build/artifacts/.portfile-export-intent-v1.2.3.json').exists())
            self.assertTrue((repo / 'build/artifacts/.portfile-verified-v1.2.3.sha256').is_file())

            # Final resume MUST converge cleanly using the durable receipt into ONE exact Portfile commit!
            r_c2 = subprocess.run(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, input=resume_py, env=clean_git_env(), text=True, capture_output=True,
            )
            self.assertEqual(r_c2.returncode, 0, r_c2.stderr)
            self.assertEqual(git_run(repo, 'status', '--porcelain', '--untracked-files=no'), '')
            log_cnt = len(git_run(repo, 'rev-list', f'{tag_commit}..HEAD').splitlines())
            self.assertEqual(log_cnt, 1, 'Resume must create exactly one Portfile commit')

    # MARK: - B19-10 (P2): release-manifest.py write derives prep-only portfile_commit so verify passes immediately

    def test_b19_10_manifest_write_with_feed_commit_verifies_immediately(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-10-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'macports/Portfile').write_text((ROOT / 'macports/Portfile').read_text(encoding='utf-8'), encoding='utf-8')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n- Test\n', encoding='utf-8')
            (repo / 'appcast.xml').write_text('<rss version="2.0"><channel><language>en</language></channel></rss>\n', encoding='utf-8')
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'tag commit')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3')

            # Generate real Portfile commit P via create_macports_tarball.sh's exact transaction block!
            mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
            mp_py = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", mp_src, re.S)[-1]
            staged_tar = tmp / 'staged.tar.gz'
            staged_tar.write_bytes(b'DETERMINISTIC-TARBALL-B19-10')
            final_tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            subprocess.run(
                [sys.executable, '-', str(staged_tar), str(final_tar), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                cwd=repo, input=mp_py, env=clean_git_env(), check=True, capture_output=True, text=True,
            )
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): update Portfile for v1.2.3')
            p_commit = git_run(repo, 'rev-parse', 'HEAD')

            # Create feed-only commit F on top of P.
            (repo / 'appcast.xml').write_text('<rss version="2.0"><channel><language>en</language><!-- feed --></channel></rss>\n', encoding='utf-8')
            git_run(repo, 'add', 'appcast.xml')
            git_run(repo, 'commit', '-m', 'chore(sparkle): update appcast.xml for v1.2.3')
            f_commit = git_run(repo, 'rev-parse', 'HEAD')

            dmg = repo / 'build/artifacts/v1.2.3/FluxMarkdown.dmg'
            dmg.parent.mkdir(parents=True, exist_ok=True)
            dmg.write_bytes(b'dummy-dmg')
            notes = repo / 'release_notes_tmp.md'
            notes.write_text('## 1.2.3\n- Test\n', encoding='utf-8')
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'commit': tag_commit,
                'notes_sha256': hashlib.sha256(notes.read_bytes()).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }), encoding='utf-8')

            # Explicit invalid `--portfile-commit F` MUST be rejected BEFORE writing any frozen manifest!
            r_bad = subprocess.run(
                [sys.executable, 'scripts/release-manifest.py', 'write', '--target-commit', f_commit, '--portfile-commit', f_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r_bad.returncode, 0, 'Explicit feed commit as --portfile-commit must be rejected')
            self.assertFalse((repo / 'build/artifacts/release-manifest-v1.2.3.json').exists())

            # `write --target-commit F` MUST derive P automatically and pass `verify --target-commit F` immediately!
            r_wr = subprocess.run(
                [sys.executable, 'scripts/release-manifest.py', 'write', '--target-commit', f_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_wr.returncode, 0, r_wr.stderr)
            mf = json.loads((repo / 'build/artifacts/release-manifest-v1.2.3.json').read_text(encoding='utf-8'))
            self.assertEqual(mf['portfile_commit'], p_commit)
            r_ver = subprocess.run(
                [sys.executable, 'scripts/release-manifest.py', 'verify', '--target-commit', f_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_ver.returncode, 0, r_ver.stderr)

    # MARK: - B19-11 (P2): publish-release.sh rejects staged-only appcast.xml edits without overwriting them

    def test_b19_11_publish_release_preserves_staged_only_appcast_changes(self):
        for feed_only in (False, True):
            with self.subTest(feed_only=feed_only), tempfile.TemporaryDirectory(prefix=f'flux-b19-11-{feed_only}-') as d:
                tmp = Path(d)
                origin = tmp / 'origin.git'
                repo = tmp / 'repo'
                git_run(tmp, 'init', '--bare', str(origin))
                git_run(tmp, 'init', '-b', 'master', str(repo))
                git_run(repo, 'config', 'user.email', 'test@example.com')
                git_run(repo, 'config', 'user.name', 'Test')
                git_run(repo, 'remote', 'add', 'origin', str(origin))
                (repo / 'scripts').mkdir()
                for s in ('publish-release.sh', 'release-repo-guard.sh', 'write-appcast-item.py', 'release-manifest.py'):
                    shutil.copy2(ROOT / 'scripts' / s, repo / 'scripts' / s)
                (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
                base_appcast = '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0"><channel><language>en</language></channel></rss>\n'
                (repo / 'appcast.xml').write_text(base_appcast, encoding='utf-8')
                git_run(repo, 'add', '.')
                git_run(repo, 'commit', '-m', 'init')
                git_run(repo, 'push', '-u', 'origin', 'master')

                # Stage a historical appcast correction, then restore working copy to baseline while keeping index!
                staged_correction = base_appcast.replace('<language>en</language>', '<language>en</language><!-- historical-fix -->')
                (repo / 'appcast.xml').write_text(staged_correction, encoding='utf-8')
                git_run(repo, 'add', 'appcast.xml')
                (repo / 'appcast.xml').write_text(base_appcast, encoding='utf-8')

                args = ['/bin/bash', 'scripts/publish-release.sh'] + (['--feed-only'] if feed_only else [])
                # Point origin URL check override to allow local origin in unit test via stubbed git remote?
                # Wait: verify_origin_matches_target_repo checks origin URL! Point origin URL to canonical github + local push url.
                git_run(repo, 'remote', 'set-url', 'origin', 'https://github.com/xykong/flux-markdown.git')
                r = subprocess.run(args, cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r.returncode, 0)
                self.assertIn('staged index contents of appcast.xml', r.stderr)
                self.assertEqual(git_run(repo, 'show', ':appcast.xml') + '\n', staged_correction,
                                 'Staged appcast.xml blob MUST survive untouched')

    # MARK: - B19-12 & R62 T-F10: Standalone appcast.xml --prune-only and insertion serialize via shared flock with proven contention & cleanup

    def test_b19_12_concurrent_appcast_prune_and_insert_serialize_without_losing_item(self):
        base_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '  <channel>\n'
            '    <title>FluxMarkdown</title>\n'
            '    <language>en</language>\n\n'
            '    <item>\n'
            '      <title>Version 1.0.3</title>\n'
            '      <sparkle:version>3</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.0.3</sparkle:shortVersionString>\n'
            '    </item>\n'
            '    <item>\n'
            '      <title>Version 1.0.2</title>\n'
            '      <sparkle:version>2</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.0.2</sparkle:shortVersionString>\n'
            '    </item>\n'
            '    <item>\n'
            '      <title>Version 1.0.1</title>\n'
            '      <sparkle:version>1</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.0.1</sparkle:shortVersionString>\n'
            '    </item>\n'
            '  </channel>\n'
            '</rss>\n'
        )
        new_item = (
            '    <item>\n'
            '      <title>Version 1.1.4</title>\n'
            '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.1.4</link>\n'
            '      <pubDate>Tue, 22 Dec 2026 00:00:00 +0000</pubDate>\n'
            '      <description><![CDATA[<p>Release 1.1.4</p>]]></description>\n'
            '      <sparkle:version>4</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.1.4</sparkle:shortVersionString>\n'
            '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
            '      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.1.4/FluxMarkdown.dmg" '
            'sparkle:edSignature="SIG114" length="1024" type="application/octet-stream" />\n'
            '    </item>\n'
        )
        from ql_test_isolation import ScopedProcessGroup
        for first_op in ('prune', 'write'):
            with self.subTest(first_op=first_op), tempfile.TemporaryDirectory(prefix=f'flux-b19-12-{first_op}-') as d:
                tmp = Path(d)
                appcast = tmp / 'appcast.xml'
                appcast.write_text(base_xml, encoding='utf-8')
                ready_f = tmp / 'ready'
                release_f = tmp / 'release'
                contend_f = tmp / 'contended'

                with ScopedProcessGroup() as procs:
                    try:
                        env1 = clean_git_env(
                            FLUX_TEST_APPCAST_BARRIER_OP=first_op,
                            FLUX_TEST_APPCAST_BARRIER_READY_FILE=str(ready_f),
                            FLUX_TEST_APPCAST_BARRIER_RELEASE_FILE=str(release_f),
                        )
                        env2 = clean_git_env(
                            FLUX_TEST_APPCAST_LOCK_CONTENTION_FILE=str(contend_f),
                        )
                        if first_op == 'prune':
                            p1 = procs.popen([sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--prune-only', '--max-items', '2', str(appcast)], env=env1, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                        else:
                            p1 = procs.popen([sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--max-items', '2', str(appcast), '1.1.4'], env=env1, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                            p1.stdin.write(new_item)
                            p1.stdin.close()
                            p1.stdin = None

                        self.assertTrue(wait_for_file(ready_f, timeout=5.0))
                        # Launch the second operation while p1 holds the exclusive flock and wait
                        # for deterministic EWOULDBLOCK contention signal before releasing p1!
                        if first_op == 'prune':
                            p2 = procs.popen([sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--max-items', '2', str(appcast), '1.1.4'], env=env2, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                            p2.stdin.write(new_item)
                            p2.stdin.close()
                            p2.stdin = None
                        else:
                            p2 = procs.popen([sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--prune-only', '--max-items', '2', str(appcast)], env=env2, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                        self.assertTrue(wait_for_file(contend_f, timeout=5.0), 'T-F10: second writer must demonstrably contend on shared appcast flock')
                        self.assertIsNone(p2.poll(), 'Second mutating appcast operation must remain blocked while first holds flock')
                        release_f.write_text('go\n', encoding='utf-8')
                        o1, e1 = p1.communicate(timeout=10)
                        o2, e2 = p2.communicate(timeout=10)
                        self.assertEqual(p1.returncode, 0, e1)
                        self.assertEqual(p2.returncode, 0, e2)
                    finally:
                        release_f.write_text('go\n', encoding='utf-8')
                final_txt = appcast.read_text(encoding='utf-8')
                retained = re.findall(r'<sparkle:shortVersionString>([^<]+)</sparkle:shortVersionString>', final_txt)
                self.assertEqual(retained, ['1.1.4', '1.0.3'], f'{first_op}: expected exact retained versions [1.1.4, 1.0.3], got {retained}')

                # Also verify stale --expected-input-sha256 fails explicitly!
                r_stale = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--prune-only', '--expected-input-sha256', '0' * 64, str(appcast)],
                    env=clean_git_env(), capture_output=True, text=True,
                )
                self.assertNotEqual(r_stale.returncode, 0)

    # MARK: - B19-13 (P2): Artwork HTML comment exception rejects visible text sandwiched between two comments

    def test_b19_13_artwork_exception_rejects_visible_text_between_html_comments(self):
        node_code = r'''
const assert = require('node:assert/strict');
const { verifyPublishedReleaseBody } = require('./scripts/render-release-notes.cjs');
const frozen = '### Fixed\n\n- Fixed rendering bug (#1)\n';
// Exact notes + single comment prefix + pure image prefix must pass.
assert.equal(verifyPublishedReleaseBody('<!-- banner -->\n\n' + frozen, frozen, '1.2.3'), true);
assert.equal(verifyPublishedReleaseBody('<!-- a -->\n<p><img src="https://example.com/a.webp" alt="v1.2.3" /></p>\n<!-- b -->\n\n' + frozen, frozen, '1.2.3'), true);
// Visible text sandwiched between two HTML comments MUST be rejected!
assert.throws(
  () => verifyPublishedReleaseBody('<!-- begin -->This version is withdrawn.<!-- end -->\n\n' + frozen, frozen, '1.2.3'),
  /diverged|structural token|does not match/i
);
console.log('B19_13_OK');
'''
        r = subprocess.run(['node', '-e', node_code], cwd=ROOT, capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f'{r.stdout}\n{r.stderr}')
        self.assertIn('B19_13_OK', r.stdout)

    # MARK: - B19-14 (P2): DMG hdiutil imageinfo/attach failures exit 1 (never colliding with tap outcome codes 2-5)

    def test_b19_14_dmg_tool_failures_map_to_exit_1_not_tap_outcome_codes(self):
        for raw_rc in (2, 3, 4, 5):
            with self.subTest(raw_rc=raw_rc), tempfile.TemporaryDirectory(prefix=f'flux-b19-14-{raw_rc}-') as d:
                tmp = Path(d)
                repo = tmp / 'repo'
                (repo / 'scripts').mkdir(parents=True)
                (repo / 'build/artifacts').mkdir(parents=True)
                shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
                shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
                dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
                dmg.write_bytes(b'fake-dmg')
                dmg_sha = hashlib.sha256(dmg.read_bytes()).hexdigest()
                (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
                tap = tmp / 'tap'
                (tap / 'Casks').mkdir(parents=True)
                (tap / 'Drafts').mkdir(parents=True)
                orig_cask = 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ('0' * 64) + '"\nend\n'
                (tap / 'Casks/flux-markdown.rb').write_text(orig_cask, encoding='utf-8')
                (tap / 'Drafts/flux-markdown-official.rb').write_text(orig_cask, encoding='utf-8')
                origin = tmp / 'tap-origin.git'
                git_run(tmp, 'init', '--bare', str(origin))
                git_run(tap, 'init', '-b', 'master')
                git_run(tap, 'config', 'user.email', 'test@example.com')
                git_run(tap, 'config', 'user.name', 'Test')
                git_run(tap, 'remote', 'add', 'origin', str(origin))
                git_run(tap, 'add', '.')
                git_run(tap, 'commit', '-m', 'init')
                git_run(tap, 'push', '-u', 'origin', 'master')

                shims = tmp / 'shims'
                shims.mkdir()
                (shims / 'hdiutil').write_text(f'#!/bin/bash\nif [ "$1" = "imageinfo" ]; then exit {raw_rc}; fi\nexit {raw_rc}\n', encoding='utf-8')
                (shims / 'hdiutil').chmod(0o755)
                r = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                    cwd=repo,
                    env=clean_git_env(
                        PATH=f'{shims}:/usr/bin:/bin',
                        HOMEBREW_TAP_DIR=str(tap),
                        FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                        FLUX_DMG_PATH=str(dmg),
                        FLUX_EXPECTED_DMG_SHA256=dmg_sha,
                        CI='true',
                    ),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r.returncode, 1, f'hdiutil rc={raw_rc} must map to exit 1 (not {r.returncode}):\n{r.stderr}')
                self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'), orig_cask)

    # MARK: - B19-16, B19-17, B19-18 (P2): Paginated dispatch reconciliation, malformed/null-conclusion safety, repeat-SIGTERM reaping

    def test_b19_16_b19_17_b19_18_remote_build_pagination_state_and_signal_reaping(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-16-18-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/build-release-remotely.sh', repo / 'scripts/build-release-remotely.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (repo / '.version').write_text('1.9.9\n', encoding='utf-8')
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            head = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', '-a', 'v1.9.9', '-m', 'v1.9.9')

            app_src = make_disposable_app(tmp / 'app/FluxMarkdown.app', marker='remote-ok')
            (app_src / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleShortVersionString': '1.9.9',
                'CFBundleVersion': '9',
            }))
            fake_zip = tmp / 'FluxMarkdown.app.zip'
            subprocess.run(['ditto', '-c', '-k', '--keepParent', str(app_src), str(fake_zip)], check=True)
            fake_zip_sha = hashlib.sha256(fake_zip.read_bytes()).hexdigest()

            mode_f = tmp / 'mode'
            dispatch_count_f = tmp / 'dispatches'
            dl_pid_f = tmp / 'dl.pid'
            dl_late_f = tmp / 'dl.late'
            shims = tmp / 'shims'
            shims.mkdir()
            now_iso = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
            (shims / 'gh').write_text(
                f'''#!/bin/bash
set -euo pipefail
MODE=$(cat "{mode_f}")
if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi
if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/releases* ]]; then echo "[]"; exit 0; fi
if [ "$1" = "api" ] && [[ "$*" == *"/artifacts"* ]]; then echo '[{{"total_count":1,"artifacts":[{{"id":1001,"name":"release-app","expired":false}}]}}]'; exit 0; fi
if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/actions/workflows/release-build.yml/runs* ]]; then
  if [[ "$2" == *"page=1"* ]]; then
    if [ "$MODE" = "cross-page-ambiguous" ]; then
      python3 -c 'import json; runs=[{{"id":100+i,"display_title":"Other","head_sha":"{head}","created_at":"{now_iso}","html_url":"https://github.com/xykong/flux-markdown/actions/runs/" + str(100+i)}} for i in range(24)]; runs.append({{"id":99025,"display_title":"Release build [tok-r19]","head_sha":"{head}","created_at":"{now_iso}","html_url":"https://github.com/xykong/flux-markdown/actions/runs/99025"}}); print(json.dumps({{"workflow_runs":runs}}))'
      exit 0
    fi
    python3 -c 'import json; runs=[{{"id":100+i,"display_title":"Other","head_sha":"{head}","created_at":"{now_iso}","html_url":"https://github.com/xykong/flux-markdown/actions/runs/" + str(100+i)}} for i in range(25)]; print(json.dumps({{"workflow_runs":runs}}))'
    exit 0
  fi
  if [[ "$2" == *"page=2"* ]]; then
    printf '{{"workflow_runs":[{{"id":99026,"display_title":"Release build [tok-r19]","head_sha":"%s","created_at":"%s","html_url":"https://github.com/xykong/flux-markdown/actions/runs/99026"}}]}}\\n' "{head}" "{now_iso}"
    exit 0
  fi
  echo '{{"workflow_runs":[]}}'
  exit 0
fi
if [ "$1" = "workflow" ] && [ "$2" = "run" ]; then
  c=$(cat "{dispatch_count_f}" 2>/dev/null || echo 0)
  echo $((c + 1)) > "{dispatch_count_f}"
  echo "https://github.com/xykong/flux-markdown/actions/runs/88888"
  exit 0
fi
if [ "$1" = "run" ] && [ "$2" = "view" ]; then
  if [ "$MODE" = "null-conclusion" ]; then
    printf '{{"databaseId":99026,"headSha":"%s","status":"completed","conclusion":null,"url":"https://github.com/xykong/flux-markdown/actions/runs/99026"}}\\n' "{head}"
    exit 0
  fi
  if [[ "$*" == *"--jq"* ]]; then echo "{head}"; exit 0; fi
  printf '{{"databaseId":99026,"headSha":"%s","status":"completed","conclusion":"success","url":"https://github.com/xykong/flux-markdown/actions/runs/99026"}}\\n' "{head}"
  exit 0
fi
if [ "$1" = "run" ] && [ "$2" = "download" ]; then
  if [ "$MODE" = "ignore-term-download" ]; then
    trap '' TERM
    echo $$ > "{dl_pid_f}"
    sleep 2.2
    echo "late-write" > "{dl_late_f}"
    exit 0
  fi
  dest=""
  while [ $# -gt 0 ]; do if [ "$1" = "-D" ]; then dest="$2"; shift 2; else shift; fi; done
  cp "{fake_zip}" "$dest/FluxMarkdown.app.zip"
  echo "{head}" > "$dest/commit.txt"
  echo "1.9.9" > "$dest/version.txt"
  echo "{fake_zip_sha}  FluxMarkdown.app.zip" > "$dest/SHA256SUMS"
  exit 0
fi
exit 0
''',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)
            state_f = repo / 'build/artifacts/remote-build-run-v1.9.9.json'
            base_env = clean_git_env(
                PATH=f'{shims}:/usr/bin:/bin',
                RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='15',
                FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE='25',
            )

            # 1. B19-17a: Malformed/corrupt state file MUST be preserved untouched with ZERO dispatches!
            mode_f.write_text('normal', encoding='utf-8')
            state_f.write_text('{corrupt-json', encoding='utf-8')
            r_bad = subprocess.run(['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head], cwd=repo, env=base_env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertEqual(state_f.read_text(encoding='utf-8'), '{corrupt-json')
            self.assertFalse(dispatch_count_f.exists(), 'Malformed state MUST NOT trigger duplicate dispatch')

            # 2. B19-17b: status=completed with conclusion=null MUST NOT retire or re-dispatch!
            mode_f.write_text('null-conclusion', encoding='utf-8')
            state_f.write_text(json.dumps({
                'version': '1.9.9', 'ref': 'v1.9.9', 'commit': head, 'repo': 'xykong/flux-markdown',
                'dispatch_state': 'dispatched', 'dispatch_token': 'tok-r19', 'dispatch_started_at': now_iso,
                'run_id': '99026', 'run_url': 'https://github.com/xykong/flux-markdown/actions/runs/99026',
            }), encoding='utf-8')
            r_null = subprocess.run(['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head], cwd=repo, env=base_env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_null.returncode, 0)
            self.assertTrue(state_f.is_file(), 'Null-conclusion completed run state MUST be preserved')
            self.assertFalse(dispatch_count_f.exists(), 'Null-conclusion completed run MUST NOT trigger duplicate dispatch')

            # 3. B19-16a: Cross-page ambiguous matches (page 1 #99025 + page 2 #99026) MUST report ambiguous and keep intent!
            mode_f.write_text('cross-page-ambiguous', encoding='utf-8')
            state_f.write_text(json.dumps({
                'version': '1.9.9', 'ref': 'v1.9.9', 'commit': head, 'repo': 'xykong/flux-markdown',
                'dispatch_state': 'dispatching', 'dispatch_token': 'tok-r19', 'dispatch_started_at': now_iso,
                'run_id': '', 'run_url': '',
            }), encoding='utf-8')
            r_amb = subprocess.run(['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head], cwd=repo, env=base_env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_amb.returncode, 0)
            self.assertIn('Multiple workflow runs', r_amb.stderr)
            self.assertFalse(dispatch_count_f.exists())

            # 4. B19-16b: Unique match at position 26 (page 2!) MUST be found and rejoined cleanly!
            mode_f.write_text('normal', encoding='utf-8')
            r_p2 = subprocess.run(['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head], cwd=repo, env=base_env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_p2.returncode, 0, r_p2.stderr)
            self.assertIn('remote-release-99026/FluxMarkdown.app', r_p2.stdout)
            self.assertFalse(dispatch_count_f.exists(), 'Page-2 match must rejoin with ZERO extra dispatches')

            # 5. B19-18: Repeat SIGTERM during TERM-ignoring downloader grace period MUST still KILL downloader!
            mode_f.write_text('ignore-term-download', encoding='utf-8')
            state_f.write_text(json.dumps({
                'version': '1.9.9', 'ref': 'v1.9.9', 'commit': head, 'repo': 'xykong/flux-markdown',
                'dispatch_state': 'dispatched', 'dispatch_token': 'tok-r19', 'dispatch_started_at': now_iso,
                'run_id': '99026', 'run_url': 'https://github.com/xykong/flux-markdown/actions/runs/99026',
            }), encoding='utf-8')
            proc = subprocess.Popen(['bash', 'scripts/build-release-remotely.sh', 'v1.9.9', head], cwd=repo, env=base_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                self.assertTrue(wait_for_file(dl_pid_f, timeout=8.0), 'Downloader stub did not start')
                dl_pid = int(dl_pid_f.read_text(encoding='utf-8').strip())
                # Send TWO SIGTERMs separated by 0.25s during the 1.5s grace period!
                proc.send_signal(signal.SIGTERM)
                time.sleep(0.25)
                proc.send_signal(signal.SIGTERM)
                _, err = proc.communicate(timeout=10)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
            self.assertEqual(proc.returncode, 143, err)
            self.assertTrue(wait_for_dead(dl_pid, timeout=3.0), 'TERM-ignoring downloader MUST be SIGKILLed despite repeat SIGTERM')
            time.sleep(0.3)
            self.assertFalse(dl_late_f.exists(), 'Killed downloader must not write late output')

    # MARK: - B19-19 (P2): Interrupting collect-update-evidence.sh kills silent diagnostic command + child

    def test_b19_19_interrupting_evidence_collector_kills_diagnostic_command_and_child(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-19-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', marker='ev')
            out_dir = tmp / 'out'
            out_dir.mkdir()
            log_pid_f = tmp / 'log.pid'
            child_pid_f = tmp / 'child.pid'
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            slow_log = tmp / 'slow-log'
            slow_log.write_text(
                f'#!/bin/bash\necho $$ > "{log_pid_f}"\n/bin/sleep 30 &\necho $! > "{child_pid_f}"\nwait\n',
                encoding='utf-8',
            )
            slow_log.chmod(0o755)
            env = clean_git_env(
                FLUX_EVIDENCE_CMD_TIMEOUT_SEC='30',
                FLUX_DATE_BIN=str(noop),
                FLUX_SW_VERS_BIN=str(noop),
                FLUX_UNAME_BIN=str(noop),
                FLUX_PLISTBUDDY_BIN=str(noop),
                FLUX_CODESIGN_BIN=str(noop),
                FLUX_LS_BIN=str(noop),
                FLUX_XATTR_BIN=str(noop),
                FLUX_PGREP_BIN=str(noop),
                FLUX_LOG_BIN=str(slow_log),
            )
            proc = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/collect-update-evidence.sh'), str(app), str(out_dir)],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
            )
            try:
                self.assertTrue(wait_for_file(child_pid_f, timeout=8.0), 'Silent log helper child did not start')
                lpid = int(log_pid_f.read_text(encoding='utf-8').strip())
                cpid = int(child_pid_f.read_text(encoding='utf-8').strip())
                os.killpg(proc.pid, signal.SIGTERM)
                proc.communicate(timeout=10)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
            self.assertNotEqual(proc.returncode, 0, 'Interrupted collector must exit non-zero')
            self.assertTrue(wait_for_dead(lpid, timeout=3.0), 'Diagnostic command must be killed on SIGTERM')
            self.assertTrue(wait_for_dead(cpid, timeout=3.0), 'Diagnostic descendant child must be killed on SIGTERM')

    # MARK: - B19-20 (P2): Issue 64 start/post-Jest input digest rejects mid-run edit to already-dirty renderer source

    def test_b19_20_issue64_renderer_input_pin_detects_midrun_edit_on_dirty_file(self):
        script_src = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        m_pin = re.search(r"<<'PY_PIN'\n(.*?)\nPY_PIN", script_src, re.S)
        m_chk = re.search(r"<<'PY_VERIFY_RENDERER_INPUTS'\n(.*?)\nPY_VERIFY_RENDERER_INPUTS", script_src, re.S)
        self.assertIsNotNone(m_pin)
        self.assertIsNotNone(m_chk)
        with tempfile.TemporaryDirectory(prefix='flux-b19-20-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'web-renderer/src').mkdir(parents=True)
            (repo / 'web-renderer/src/index.ts').write_text('export const v = "A";\n', encoding='utf-8')
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            # Dirty file BEFORE start:
            (repo / 'web-renderer/src/index.ts').write_text('export const v = "DIRTY_A";\n', encoding='utf-8')
            pin_file = tmp / 'start-pin.json'
            pin_file.write_text(json.dumps({
                'rendererInputTreeHashes': {
                    'web-renderer/src/index.ts': hashlib.sha256((repo / 'web-renderer/src/index.ts').read_bytes()).hexdigest()
                }
            }), encoding='utf-8')
            # Unchanged dirty file passes:
            r_ok = subprocess.run([sys.executable, '-', str(pin_file)], cwd=repo, input=m_chk.group(1), env=clean_git_env(), text=True, capture_output=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            # Mid-run edit to the SAME already-dirty file (git status unchanged!) MUST fail!
            (repo / 'web-renderer/src/index.ts').write_text('export const v = "DIRTY_B";\n', encoding='utf-8')
            r_fail = subprocess.run([sys.executable, '-', str(pin_file)], cwd=repo, input=m_chk.group(1), env=clean_git_env(), text=True, capture_output=True)
            self.assertNotEqual(r_fail.returncode, 0, 'Mid-run edit to already-dirty renderer source MUST fail')
            self.assertIn('mixed-renderer', r_fail.stderr)

    # MARK: - B19-21 (P2): Layout matrix rejects fractional requestedZoom 1.2 / 2.4 while accepting exact 1 / 2

    def test_b19_21_layout_matrix_rejects_fractional_zoom_and_accepts_exact_scales(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('verify_math_layout_matrix', ROOT / 'scripts/issue64/verify-math-layout-matrix.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        def make_valid_matrix():
            rows = []
            for w in (320, 600, 960):
                for z in (1, 2):
                    for t in ('light', 'dark'):
                        for c in ('app', 'quicklook', 'finder'):
                            for l in ('en', 'ar'):
                                rows.append({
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
                                })
            return rows

        exact = make_valid_matrix()
        summary = mod.validate_layout_matrix(exact)
        self.assertTrue(summary['verified'])

        # Tamper a 600pt pair to 1.2 / 2.4 with widths 500 / 250 -> MUST raise ValueError!
        tampered = make_valid_matrix()
        for row in tampered:
            if row['requestedWidth'] == 600 and row['requestedTheme'] == 'light' and row['context'] == 'app' and row['uiLanguage'] == 'en':
                if row['requestedZoom'] == 1:
                    row['requestedZoom'] = 1.2
                    row['effectiveZoom'] = 1.2
                    row['width'] = 500.0
                elif row['requestedZoom'] == 2:
                    row['requestedZoom'] = 2.4
                    row['effectiveZoom'] = 2.4
                    row['width'] = 250.0
        with self.assertRaises(ValueError):
            mod.validate_layout_matrix(tampered)

    # MARK: - B19-22 (P2): Stalled memory monitor fallback kills probe leader AND sleeping descendant child

    def test_b19_22_profile_footprint_fallback_kills_probe_group_before_and_after_identity(self):
        for write_identity in (False, True):
            with self.subTest(write_identity=write_identity), tempfile.TemporaryDirectory(prefix=f'flux-b19-22-{write_identity}-') as d:
                tmp = Path(d)
                out = tmp / 'out'
                out.mkdir()
                probe_pid_f = tmp / 'probe.pid'
                child_pid_f = tmp / 'child.pid'
                probe_bin = tmp / 'fake-probe'
                probe_bin.write_text(
                    f'#!/bin/bash\necho $$ > "{probe_pid_f}"\n/bin/sleep 60 &\necho $! > "{child_pid_f}"\nwait\n',
                    encoding='utf-8',
                )
                probe_bin.chmod(0o755)
                # Build a disposable monitor driver that launches probe in a new session, writes probe-launch.json,
                # optionally writes process-identity.json, then ignores SIGTERM (simulating a suspended/stalled monitor)!
                # B20-24: Give the fake monitor a self-imposed 25s lifetime bound AND record its PID + lstart
                # so the test's outermost `finally` independently reaps both fake monitor and probe group!
                mon_meta_f = tmp / 'fake-monitor.json'
                mon_script = tmp / 'fake-monitor.py'
                mon_script.write_text(
                    f'''#!/usr/bin/env python3
import json, os, signal, subprocess, time
from pathlib import Path
signal.signal(signal.SIGTERM, signal.SIG_IGN)
out = Path({str(out)!r})
mon_lstart = ' '.join(subprocess.check_output(['/bin/ps', '-o', 'lstart=', '-p', str(os.getpid())], text=True).split())
Path({str(mon_meta_f)!r}).write_text(json.dumps({{'pid': os.getpid(), 'lstart': mon_lstart}}))
p = subprocess.Popen([{str(probe_bin)!r}], start_new_session=True)
lstart = ' '.join(subprocess.check_output(['/bin/ps', '-o', 'lstart=', '-p', str(p.pid)], text=True).split())
(out / 'probe-launch.json').write_text(json.dumps({{
    'runId': 'r19', 'monitorPid': os.getpid(), 'probePid': p.pid, 'probePgid': p.pid, 'probeStartedAt': lstart,
}}))
if {write_identity!r}:
    (out / 'process-identity.json').write_text(json.dumps({{
        'runId': 'r19', 'monitorPid': os.getpid(), 'probePid': p.pid, 'probePgid': p.pid,
        'probeStartedAt': lstart, 'webContentPid': 1, 'identityVerified': True, 'startedAt': lstart,
    }}))
dl = time.monotonic() + 25.0
try:
    while time.monotonic() < dl:
        time.sleep(0.2)
finally:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
''',
                    encoding='utf-8',
                )
                mon_script.chmod(0o755)

                # Run profile-footprint.py's exact finally cleanup against this stalled monitor!
                pf_src = (ROOT / 'scripts/research/issue64-math/profile-footprint.py').read_text(encoding='utf-8')
                self.assertIn("out / 'probe-launch.json'", pf_src)
                self.assertIn("os.killpg(probe_pgid", pf_src)

                # Execute the real fallback cleanup logic extracted from profile-footprint.py!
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
                    f"while time.monotonic() < dl and not Path({str(child_pid_f)!r}).exists(): time.sleep(0.02)\n"
                    "try:\n"
                    "    raise RuntimeError('trigger fallback')\n"
                    "finally:\n"
                    + pf_src[pf_src.index("        # Ignore secondary signals"):pf_src.index("if terminated_signum is not None:")]
                )
                def _ps_lstart(pid_v: int) -> str:
                    rp = subprocess.run(['/bin/ps', '-o', 'lstart=', '-p', str(pid_v)], capture_output=True, text=True)
                    return ' '.join(rp.stdout.split()) if rp.returncode == 0 else ''

                try:
                    r = subprocess.run(
                        [sys.executable, '-c', driver_code],
                        env=clean_git_env(FLUX_PROFILE_MONITOR_TERM_GRACE_SEC='0.4'),
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r.returncode, 0)
                    ppid = int(probe_pid_f.read_text(encoding='utf-8').strip())
                    cpid = int(child_pid_f.read_text(encoding='utf-8').strip())
                    self.assertTrue(wait_for_dead(ppid, timeout=3.0), 'Probe leader must be killed by fallback')
                    self.assertTrue(wait_for_dead(cpid, timeout=3.0), 'Probe descendant child in session must be killed by fallback')
                finally:
                    # B20-24: Independent verified cleanup of fake monitor and probe group regardless of driver outcome!
                    if (out / 'probe-launch.json').is_file():
                        try:
                            pl = json.loads((out / 'probe-launch.json').read_text(encoding='utf-8'))
                            p_pid = int(pl['probePid'])
                            p_pgid = int(pl.get('probePgid') or p_pid)
                            p_ls = str(pl.get('probeStartedAt') or '')
                            if p_ls and _ps_lstart(p_pid) == p_ls:
                                try:
                                    os.killpg(p_pgid, signal.SIGKILL)
                                except OSError:
                                    pass
                                wait_for_dead(p_pid, timeout=2.0)
                        except Exception:
                            pass
                    if mon_meta_f.is_file():
                        try:
                            mm = json.loads(mon_meta_f.read_text(encoding='utf-8'))
                            m_pid = int(mm['pid'])
                            m_ls = str(mm.get('lstart') or '')
                            if m_ls and _ps_lstart(m_pid) == m_ls:
                                try:
                                    os.kill(m_pid, signal.SIGKILL)
                                except OSError:
                                    pass
                                wait_for_dead(m_pid, timeout=2.0)
                        except Exception:
                            pass

    # MARK: - B19-23 (P3): Vendor Quick Look recovery cleans up ql-ledger-live.plist & ql-ledger-verify.plist stage dir

    def test_b19_23_vendor_recovery_cleans_ledger_plist_exports_while_retaining_unknown_files(self):
        for add_unknown in (False, True):
            with self.subTest(add_unknown=add_unknown), tempfile.TemporaryDirectory(prefix=f'flux-b19-23-{add_unknown}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old-A')
                old_st = os.lstat(old_app)
                stage = apps / '.flux-install.prior'
                stage.mkdir()
                s_st = os.lstat(stage)
                # Populate installer-created ql-ledger-live.plist & ql-ledger-verify.plist snapshots!
                (stage / 'ql-ledger-live.plist').write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL']}))
                (stage / 'ql-ledger-verify.plist').write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL']}))
                if add_unknown:
                    (stage / 'user-notes.txt').write_text('keep me\n', encoding='utf-8')
                txn = {
                    'schema_version': 2,
                    'writer': 'vendor',
                    'phase': 'committed',
                    'initial_target_state': 'present',
                    'target': str(apps / 'FluxMarkdown.app'),
                    'backup': str(stage / 'previous.app'),
                    'backup_id': f'{old_st.st_dev}:{old_st.st_ino}',
                    'staged': str(stage / 'FluxMarkdown.app'),
                    'staged_id': f'{old_st.st_dev}:{old_st.st_ino}',
                    'stage_dir': str(stage),
                    'stage_dir_id': f'{s_st.st_dev}:{s_st.st_ino}',
                    'user_uid': str(os.getuid()),
                }
                (apps / '.flux-install.txn.json').write_text(json.dumps(txn) + '\n', encoding='utf-8')
                new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-v2')
                env = make_installer_env(tmp, apps, installer='vendor')
                r_v = subprocess.run(installer_cmd('vendor', apps, new_src), cwd=ROOT, env=env, capture_output=True, text=True, timeout=20)
                self.assertEqual(r_v.returncode, 0, r_v.stderr)
                if add_unknown:
                    self.assertTrue(stage.is_dir(), 'Unknown user file must still force retaining stage dir')
                else:
                    self.assertFalse(stage.exists(), 'Stage dir with only ql-ledger-live/verify.plist exports MUST be removed cleanly')

    # MARK: - B19-24 (P3): create_macports_tarball.sh validates BOTH versioned and shared manifests before returning 0

    def test_b19_24_macports_export_checks_all_applicable_manifests(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-24-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'macports/Portfile').write_text((ROOT / 'macports/Portfile').read_text(encoding='utf-8'), encoding='utf-8')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            git_run(repo, 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3')

            # First real export to get exact deterministic tarball bytes & sha256!
            mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
            mp_py = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", mp_src, re.S)[-1]
            tb = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            tb_bytes = b'FIXED-MACPORTS-TARBALL-B19-24'
            tb.write_bytes(tb_bytes)
            tb_sha = hashlib.sha256(tb_bytes).hexdigest()
            key = 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')

            # Versioned manifest matches, shared manifest conflicts -> MUST FAIL!
            staged_1 = tmp / 'staged1.tar.gz'
            staged_1.write_bytes(tb_bytes)
            (repo / 'build/artifacts/release-manifest-v1.2.3.json').write_text(json.dumps({'version': '1.2.3', 'sha256': {key: tb_sha}}), encoding='utf-8')
            (repo / 'build/artifacts/release-manifest.json').write_text(json.dumps({'version': '1.2.3', 'sha256': {key: 'f' * 64}}), encoding='utf-8')
            r_conf = subprocess.run(
                [sys.executable, '-', str(staged_1), str(tb), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                cwd=repo, input=mp_py, env=clean_git_env(), capture_output=True, text=True, timeout=25,
            )
            self.assertNotEqual(r_conf.returncode, 0, f'Conflicting shared manifest MUST fail even when versioned manifest matches:\n{r_conf.stdout}')

            # Agreeing pair -> MUST PASS!
            staged_2 = tmp / 'staged2.tar.gz'
            staged_2.write_bytes(tb_bytes)
            (repo / 'build/artifacts/release-manifest.json').write_text(json.dumps({'version': '1.2.3', 'sha256': {key: tb_sha}}), encoding='utf-8')
            r_ok = subprocess.run(
                [sys.executable, '-', str(staged_2), str(tb), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                cwd=repo, input=mp_py, env=clean_git_env(), capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

    # MARK: - B19-25 (P3): stop-server.sh spends ONE shared monotonic budget across identity query + TERM + polling

    def test_b19_25_stop_server_shares_single_timeout_budget(self):
        src = (ROOT / 'scripts/test-update-locally.sh').read_text(encoding='utf-8')
        m = re.search(r"cat > \"\$WORK_DIR/stop-server\.sh\" <<'STOP_EOF'\n(.*?)\nSTOP_EOF", src, re.S)
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory(prefix='flux-b19-25-') as d:
            tmp = Path(d)
            stop_sh = tmp / 'stop-server.sh'
            stop_sh.write_text(m.group(1) + '\n', encoding='utf-8')
            stop_sh.chmod(0o700)
            serve_dir = tmp / 'serve'
            serve_dir.mkdir()
            # Disposable TERM-ignoring server process whose command line includes SimpleHTTPRequestHandler + serve_dir.
            srv = subprocess.Popen(
                [sys.executable, '-c', f'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30) # SimpleHTTPRequestHandler {serve_dir}'],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                lstart = ' '.join(subprocess.check_output(['/bin/ps', '-p', str(srv.pid), '-o', 'lstart='], text=True).split())
                (tmp / 'server.json').write_text(json.dumps({
                    'pid': srv.pid, 'lstart': lstart, 'serve_dir': str(serve_dir),
                }), encoding='utf-8')
                # Slow ps shim taking 0.35s per call -> two initial calls = 0.70s! With 1.0s shared budget,
                # total elapsed MUST stay close to 1.0s (NOT 1.7s–2.0s!).
                slow_ps = tmp / 'slow-ps'
                slow_ps.write_text('#!/bin/bash\nsleep 0.35\nexec /bin/ps "$@"\n', encoding='utf-8')
                slow_ps.chmod(0o755)
                t0 = time.monotonic()
                r = subprocess.run(
                    ['/bin/bash', str(stop_sh)],
                    env=clean_git_env(FLUX_STOP_SERVER_TIMEOUT_SEC='1.0', FLUX_PS_BIN=str(slow_ps)),
                    capture_output=True, text=True, timeout=10,
                )
                elapsed = time.monotonic() - t0
                self.assertNotEqual(r.returncode, 0)
                self.assertLess(elapsed, 1.45, f'stop-server.sh spent timeout twice ({elapsed:.2f}s > 1.45s)')
            finally:
                srv.kill()
                srv.wait()

    # MARK: - B19-26 (P3): inspect-product-pdf.swift rejects far-left destination X=50 while keeping M09 X=340 passing

    def test_b19_26_pdf_inspector_rejects_far_left_destination_x_50_and_accepts_m09_center(self):
        with tempfile.TemporaryDirectory(prefix='flux-b19-26-') as td:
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
                'for dx in stride(from: 260.0, through: 530.0, by: 16.0) { ctx.fill(CGRect(x: dx, y: h - 460, width: 4, height: 18)) }\n'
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

            # B19-26 counterexample: valid top-down Y=445, but far-left X=50 (194pt left of M09) MUST FAIL!
            bad_pdf = tmp / 'm10-left-50.pdf'
            subprocess.run([str(maker_bin), str(bad_pdf), '172', '478', '191', '501', '50', '445'], check=True)
            r_bad = subprocess.run([str(inspector), str(bad_pdf)], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0, f'B19-26: off-target X=50 MUST fail:\n{r_bad.stdout}')
            self.assertIn('horizontal band', r_bad.stderr)

            # Positive controls: centered X=340 AND product export label X=515 MUST PASS!
            for ok_x in ('340', '515'):
                ok_pdf = tmp / f'm10-ok-{ok_x}.pdf'
                subprocess.run([str(maker_bin), str(ok_pdf), '172', '478', '191', '501', ok_x, '445'], check=True)
                r_ok = subprocess.run([str(inspector), str(ok_pdf)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r_ok.returncode, 0, f'B19-26: valid X={ok_x} must pass:\n{r_ok.stderr}')
                self.assertTrue(json.loads(r_ok.stdout)['internalLinks'][0]['destinationVerified'])


if __name__ == '__main__':
    unittest.main()
