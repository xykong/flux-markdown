#!/usr/bin/env python3
"""Round 21 standalone regression tests covering Slice 4 findings B21-01..B21-30."""
from __future__ import annotations

import fcntl
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R21 = create_suite_ql_isolation_dir('flux-r21-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith('GIT_')
        and not k.startswith('FLUX_')
        and k != 'APPCAST_DIGEST_OUT'
    }
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R21)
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


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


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


def make_disposable_app(path: Path, marker: str = 'v1', with_ext: bool = True, exe_body: str | None = None) -> Path:
    (path / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (path / 'Contents/Resources').mkdir(parents=True, exist_ok=True)
    exe = path / 'Contents/MacOS/FluxMarkdown'
    exe.write_text(
        exe_body or '#!/bin/bash\nif [ "${1:-}" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 0\n',
        encoding='utf-8',
    )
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


def make_installer_stubs(tools: Path, call_log: Path, defaults_store: Path, *,
                         lsregister_body: str | None = None,
                         pluginkit_body: str | None = None,
                         open_body: str | None = None,
                         defaults_extra_pre: str = '') -> None:
    tools.mkdir(parents=True, exist_ok=True)
    (tools / 'defaults').write_text(
        f'#!{sys.executable}\n'
        f'import os, plistlib, sys\n'
        f'from pathlib import Path\n'
        f'log_p = Path({str(call_log)!r})\n'
        f'store = Path({str(defaults_store)!r})\n'
        f'args = sys.argv[1:]\n'
        f'with log_p.open("a") as f: f.write("defaults " + " ".join(args) + "\\n")\n'
        f'{defaults_extra_pre}\n'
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
    default_open = (
        '#!/bin/bash\n'
        f'printf "open %s\\n" "$*" >> "{call_log}"\n'
        'ack_file="" ; tok=""\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  case "$1" in\n'
        '    -o) ack_file="$2"; shift 2 ;;\n'
        '    --env) case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) tok="${2#*=}" ;; esac; shift 2 ;;\n'
        '    *) shift ;;\n'
        '  esac\n'
        'done\n'
        'if [ -n "$ack_file" ] && [ -n "$tok" ]; then printf "flux_register_only_ack=%s\\n" "$tok" > "$ack_file"; fi\n'
        'exit 0\n'
    )
    for name, body in (
        ('lsregister', lsregister_body or f'#!/bin/bash\nprintf "lsregister %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
        ('pluginkit', pluginkit_body or f'#!/bin/bash\nprintf "pluginkit %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
        ('qlmanage', f'#!/bin/bash\nprintf "qlmanage %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
        ('open', open_body or default_open),
        ('duti', f'#!/bin/bash\nprintf "duti %s\\n" "$*" >> "{call_log}"\nexit 0\n'),
    ):
        p = tools / name
        p.write_text(body, encoding='utf-8')
        p.chmod(0o755)


def make_full_appcast_item(version: str, build: str, sig: str = 'AAAA') -> str:
    return (
        '    <item>\n'
        f'      <title>Version {version}</title>\n'
        f'      <link>https://github.com/xykong/flux-markdown/releases/tag/v{version}</link>\n'
        '      <pubDate>Tue, 22 Dec 2026 00:00:00 +0000</pubDate>\n'
        f'      <description><![CDATA[<p>Release {version}</p>]]></description>\n'
        f'      <sparkle:version>{build}</sparkle:version>\n'
        f'      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>\n'
        '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
        f'      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v{version}/FluxMarkdown-{version}.dmg" '
        f'sparkle:edSignature="{sig}" length="1024" type="application/octet-stream" />\n'
        '    </item>'
    )


def make_layout_matrix_rows() -> list[dict]:
    return [
        {
            'requestedWidth': w,
            'effectiveWidth': w,
            'requestedZoom': z,
            'effectiveZoom': z,
            'width': w / z,
            'viewportPoints': w,
            'zoom': z,
            'firstFormulaWidth': 120.0,
            'requestedTheme': t,
            'effectiveAppearance': t,
            'prefersDarkMedia': (t == 'dark'),
            'theme': t,
            'context': c,
            'uiLanguage': l,
            'documentDirection': ('rtl' if l == 'ar' else 'ltr'),
            'computedDirection': ('rtl' if l == 'ar' else 'ltr'),
            'formulas': 13,
            'copyControls': (0 if c == 'finder' else 13),
            'localScroll': True,
            'referenceValid': True,
        }
        for w in (320, 600, 960)
        for z in (1, 2)
        for t in ('light', 'dark')
        for c in ('app', 'quicklook', 'finder')
        for l in ('en', 'ar')
    ]


class Round21ScriptsHardeningTests(unittest.TestCase):

    # MARK: - B21-01 (P1): DMG installer preserves another run's committed journal on newer schema or lock timeout

    def test_b21_01_dmg_installer_preserves_other_runs_journal_without_lock_and_zero_python3(self):
        installer_text = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        self.assertNotIn('python3', installer_text.lower(), 'DMG installer must contain zero python3 references')

        for mode in ('newer_schema', 'contended_lock'):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory(prefix=f'flux-b21-01-{mode}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                tools = tmp / 'bin'
                call_log = tmp / 'calls.log'
                defaults_store = tmp / 'ql-prefs.plist'
                make_installer_stubs(tools, call_log, defaults_store)
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new')
                prev_stage = apps / '.flux-install.prev'
                prev_stage.mkdir()
                stage_sentinel = prev_stage / 'editor-state-before.json'
                stage_sentinel.write_text('{"keep":"me"}\n', encoding='utf-8')
                stage_st = os.lstat(prev_stage)
                stage_id = f'{stage_st.st_dev}:{stage_st.st_ino}'
                # R46 F-32: Construct a valid recoverable schema-2 journal (with backup, backup_id,
                # stage_dir_id, user_uid, and real committed target) and contend the REAL
                # `.flux-install.flock` lock file so `contended_lock` actually exercises lock
                # contention, then verify releasing the lock lets the identical fixture recover!
                target_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='committed-prev')
                tgt_st = os.lstat(target_app)
                tgt_id = f'{tgt_st.st_dev}:{tgt_st.st_ino}'
                backup_app = make_disposable_app(prev_stage / 'previous.app', marker='prior-backup')
                bak_st = os.lstat(backup_app)
                bak_id = f'{bak_st.st_dev}:{bak_st.st_ino}'

                txn = apps / '.flux-install.txn.json'
                schema_ver = 99 if mode == 'newer_schema' else 2
                raw_txn = json.dumps({
                    'schema_version': schema_ver,
                    'writer': 'vendor',
                    'phase': 'committed',
                    'target': str(target_app),
                    'backup': str(backup_app),
                    'backup_id': bak_id,
                    'staged': str(prev_stage / 'FluxMarkdown.app'),
                    'staged_id': tgt_id,
                    'stage_dir': str(prev_stage),
                    'stage_dir_id': stage_id,
                    'user_uid': os.getuid(),
                }, indent=2) + '\n'
                txn.write_text(raw_txn, encoding='utf-8')

                lock_fh = None
                env = clean_git_env(
                    HOME=str(tmp / 'home'),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_INSTALL_LOCK_TIMEOUT='0.3',
                    FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                    FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                    FLUX_QLMANAGE_BIN=str(tools / 'qlmanage'),
                    FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                )
                try:
                    if mode == 'contended_lock':
                        lock_path = apps / '.flux-install.flock'
                        lock_fh = open(lock_path, 'a+b')
                        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    res = subprocess.run(
                        ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'),
                         '--source', str(src), '--appdir', str(apps)],
                        env=env, capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(res.returncode, 0, f'B21-01 ({mode}): must fail nonzero')
                    if mode == 'contended_lock':
                        self.assertRegex(
                            res.stderr.lower(),
                            r'another fluxmarkdown installation|timed out|lock',
                            f'R46 F-32: contended_lock must fail specifically on lock contention, got: {res.stderr}',
                        )
                    self.assertTrue(txn.is_file(), f'B21-01 ({mode}): existing committed journal MUST survive')
                    self.assertEqual(txn.read_text(encoding='utf-8'), raw_txn, f'B21-01 ({mode}): journal bytes must be identical')
                    self.assertEqual(stage_sentinel.read_text(encoding='utf-8'), '{"keep":"me"}\n',
                                     f'B21-01 ({mode}): previous stage directory must remain untouched')
                finally:
                    if lock_fh is not None:
                        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
                        lock_fh.close()
                # Positive control for contended_lock: once the real `.flux-install.flock` is
                # released, the identical fixture enters recovery and completes cleanly!
                if mode == 'contended_lock':
                    res_ok = subprocess.run(
                        ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'),
                         '--source', str(src), '--appdir', str(apps)],
                        env=env, capture_output=True, text=True, timeout=25,
                    )
                    self.assertEqual(
                        res_ok.returncode, 0,
                        f'R46 F-32 positive control: identical fixture must recover once lock is released:\n{res_ok.stdout}\n{res_ok.stderr}',
                    )
                    self.assertFalse(prev_stage.exists(), 'Recovered committed stage directory should be cleaned after lock release')
                    self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'new')

    # MARK: - B21-02 (P1) & B21-06 (P2): Terminal live rollback record before cleanup + verified pre-swap checkpoint

    def _make_vendor_repair_exe(self, fail_flag: Path, defaults_bin: Path, move_target: tuple[Path, Path] | None = None) -> str:
        move_line = f'  mv "{move_target[0]}" "{move_target[1]}"\n' if move_target else ''
        return (
            '#!/bin/bash\n'
            'if [ "${1:-}" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "${1:-}" = "--repair-quicklook" ]; then\n'
            '  if [ -n "${FLUX_QL_CHANGE_LEDGER:-}" ]; then\n'
            '    cat > "$FLUX_QL_CHANGE_LEDGER" <<\'JSON\'\n'
            '{"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook","com.other.QL"],"hasPreDisplayOrder":true,"preDisplayOrder":["com.other.QL"],"wroteUserHasOrdered":true,"writtenUserHasOrdered":true,"hasPreUserHasOrdered":true,"preUserHasOrdered":false,"wrotePluginElection":false}\n'
            'JSON\n'
            '  fi\n'
            f'  "{defaults_bin}" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.other.QL\n'
            f'  "{defaults_bin}" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
            f'  if [ -f "{fail_flag}" ]; then\n'
            f'    rm -f "{fail_flag}"\n'
            f'{move_line}'
            '    exit 1\n'
            '  fi\n'
            '  echo "editor_verification=preserved"\n'
            '  exit 0\n'
            'fi\n'
            'exit 0\n'
        )

    def _make_dev_open_stub(self, call_log: Path, fail_flag: Path, move_target: tuple[Path, Path] | None = None) -> str:
        move_line = f'  mv "{move_target[0]}" "{move_target[1]}"\n' if move_target else ''
        return (
            '#!/bin/bash\n'
            f'printf "open %s\\n" "$*" >> "{call_log}"\n'
            f'if [ -f "{fail_flag}" ]; then\n'
            f'  rm -f "{fail_flag}"\n'
            f'{move_line}'
            '  exit 1\n'
            'fi\n'
            'ack_file="" ; tok=""\n'
            'while [ "$#" -gt 0 ]; do\n'
            '  case "$1" in\n'
            '    -o) ack_file="$2"; shift 2 ;;\n'
            '    --env) case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) tok="${2#*=}" ;; esac; shift 2 ;;\n'
            '    *) shift ;;\n'
            '  esac\n'
            'done\n'
            'if [ -n "$ack_file" ] && [ -n "$tok" ]; then printf "flux_register_only_ack=%s\\n" "$tok" > "$ack_file"; fi\n'
            'exit 0\n'
        )

    def _make_pluginkit_stub(self, call_log: Path, apps: Path) -> str:
        ext_real = os.path.realpath(str(apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'))
        return (
            '#!/bin/bash\n'
            f'printf "pluginkit %s\\n" "$*" >> "{call_log}"\n'
            'if [ "${1:-}" = "-m" ]; then\n'
            f'  printf "+\\tcom.xykong.Markdown.QuickLook(1.0.0)\\t11111111-1111-1111-1111-111111111111\\t2026-12-23 00:00:00 +0000\\t%s\\n" "{ext_real}"\n'
            'fi\n'
            'exit 0\n'
        )

    def test_b21_02_and_b21_06_live_rollback_terminal_record_and_pre_swap_checkpoint(self):
        for kind in ('dev', 'vendor'):
            # 1. B21-02: Failed final journal unlink leaves a terminal rollback record (all pending=false),
            # so a second run retires it cleanly with ZERO preference writes even after stage removal!
            with self.subTest(case='B21-02', kind=kind), tempfile.TemporaryDirectory(prefix=f'flux-b21-02-{kind}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                tools = tmp / 'bin'
                call_log = tmp / 'calls.log'
                defaults_store = tmp / 'ql-prefs.plist'
                defaults_store.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))

                fail_flag = tmp / 'fail-reg'
                fail_flag.write_text('1', encoding='utf-8')
                make_installer_stubs(
                    tools, call_log, defaults_store,
                    pluginkit_body=self._make_pluginkit_stub(call_log, apps),
                    open_body=self._make_dev_open_stub(call_log, fail_flag),
                )
                make_disposable_app(apps / 'FluxMarkdown.app', marker='old-v1')
                src_exe = self._make_vendor_repair_exe(fail_flag, tools / 'defaults') if kind == 'vendor' else None
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-v2', exe_body=src_exe)

                base_env = clean_git_env(
                    HOME=str(tmp / 'home'),
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                    FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                    FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    if kind == 'dev'
                    else ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                )
                r1 = subprocess.run(cmd, env=dict(base_env, FLUX_TEST_FAIL_TXN_UNLINK='1'), capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r1.returncode, 0, f'B21-02 ({kind}): run 1 must fail on stubbed registration')
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'old-v1')
                txn = apps / '.flux-install.txn.json'
                self.assertTrue(txn.is_file(), f'B21-02 ({kind}): injected unlink failure must leave surviving journal:\n{r1.stderr}')
                rec = json.loads(txn.read_text(encoding='utf-8'))
                self.assertEqual(rec.get('phase'), 'rollback')
                self.assertFalse(rec.get('bundle_pending'))
                self.assertFalse(rec.get('reregister_pending'))
                self.assertFalse(rec.get('ql_prefs_pending'))
                self.assertFalse(rec.get('ql_election_pending'))

                # Second run must cleanly retire the terminal record and install new-v2 WITHOUT failing on missing work dir!
                call_log.write_text('', encoding='utf-8')
                r2 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=30)
                self.assertEqual(r2.returncode, 0, f'B21-02 ({kind}): second run must retire terminal record cleanly:\n{r2.stderr}')
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'new-v2')
                self.assertFalse(txn.exists())
                self.assertNotIn('defaults import', call_log.read_text(encoding='utf-8'))

            # 2. B21-06: Failed pre-swap rollback checkpoint withholds reverse swap and preserves install record + both bundles!
            with self.subTest(case='B21-06', kind=kind), tempfile.TemporaryDirectory(prefix=f'flux-b21-06-{kind}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                tools = tmp / 'bin'
                call_log = tmp / 'calls.log'
                defaults_store = tmp / 'ql-prefs.plist'
                defaults_store.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))

                fail_flag = tmp / 'fail-reg'
                fail_flag.write_text('1', encoding='utf-8')
                make_installer_stubs(
                    tools, call_log, defaults_store,
                    pluginkit_body=self._make_pluginkit_stub(call_log, apps),
                    open_body=self._make_dev_open_stub(call_log, fail_flag),
                )
                make_disposable_app(apps / 'FluxMarkdown.app', marker='old-v1')
                src_exe = self._make_vendor_repair_exe(fail_flag, tools / 'defaults') if kind == 'vendor' else None
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-v2', exe_body=src_exe)

                base_env = clean_git_env(
                    HOME=str(tmp / 'home'),
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                    FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                    FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    if kind == 'dev'
                    else ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                )
                r1 = subprocess.run(cmd, env=dict(base_env, FLUX_TEST_FAIL_ROLLBACK_TXN='1'), capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r1.returncode, 0)
                # Reverse swap MUST have been withheld: new-v2 remains at target AND previous.app + install journal survive!
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'new-v2',
                                 f'B21-06 ({kind}): reverse swap MUST be withheld when pre-swap checkpoint fails:\n{r1.stderr}')
                txn = apps / '.flux-install.txn.json'
                self.assertTrue(txn.is_file())
                rec = json.loads(txn.read_text(encoding='utf-8'))
                self.assertEqual(rec.get('phase'), 'install', f'B21-06 ({kind}): original install record must survive')
                self.assertTrue(Path(rec['backup']).is_dir(), f'B21-06 ({kind}): previous.app backup must survive')

                # Next run reconciles cleanly (restores old-v1 & re-registers it once before completing fresh install of new-v2).
                call_log.write_text('', encoding='utf-8')
                r2 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=30)
                self.assertEqual(r2.returncode, 0, f'B21-06 ({kind}): recovery run must succeed:\n{r2.stderr}')
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'new-v2')
                lsr_calls = [ln for ln in call_log.read_text(encoding='utf-8').splitlines() if ln.startswith('lsregister ')]
                self.assertGreaterEqual(len(lsr_calls), 1, f'B21-06 ({kind}): expected recovery re-registration: {lsr_calls}')

    # MARK: - B21-07 (P2): Missing app destination during rollback preserves pending Quick Look compensation

    def test_b21_07_missing_target_during_rollback_preserves_pending_ql_work(self):
        for kind in ('dev', 'vendor'):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory(prefix=f'flux-b21-07-{kind}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                tools = tmp / 'bin'
                call_log = tmp / 'calls.log'
                defaults_store = tmp / 'ql-prefs.plist'
                orig_prefs = {'displayOrder': ['com.other.QL'], 'userHasOrdered': False}
                defaults_store.write_bytes(plistlib.dumps(orig_prefs))

                moved_away = tmp / 'moved-away-new.app'
                fail_reg_flag = tmp / 'fail-reg'
                fail_reg_flag.write_text('1', encoding='utf-8')
                fail_restore_flag = tmp / 'fail-restore'
                fail_restore_flag.write_text('1', encoding='utf-8')

                # Fail preference-restore writes AFTER fail_reg_flag was consumed so rollback MUST persist ql_prefs_pending=true!
                defaults_fail_once = (
                    f'if not Path({str(fail_reg_flag)!r}).exists() and Path({str(fail_restore_flag)!r}).exists() and args and args[0] in ("write", "delete", "import"):\n'
                    f'    Path({str(fail_restore_flag)!r}).unlink()\n'
                    f'    sys.exit(1)\n'
                )
                make_installer_stubs(
                    tools, call_log, defaults_store,
                    pluginkit_body=self._make_pluginkit_stub(call_log, apps),
                    open_body=self._make_dev_open_stub(call_log, fail_reg_flag, (apps / 'FluxMarkdown.app', moved_away)),
                    defaults_extra_pre=defaults_fail_once,
                )
                make_disposable_app(apps / 'FluxMarkdown.app', marker='old-v1')
                src_exe = self._make_vendor_repair_exe(fail_reg_flag, tools / 'defaults', (apps / 'FluxMarkdown.app', moved_away)) if kind == 'vendor' else None
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-v2', exe_body=src_exe)

                base_env = clean_git_env(
                    HOME=str(tmp / 'home'),
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                    FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                    FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    if kind == 'dev'
                    else ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                )
                r1 = subprocess.run(cmd, env=base_env, capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r1.returncode, 0)
                # Exclusive restore restored old-v1, AND surviving rollback journal MUST still have ql_prefs_pending=True!
                self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'old-v1')
                txn = apps / '.flux-install.txn.json'
                self.assertTrue(txn.is_file(), f'B21-07 ({kind}): surviving rollback journal must exist after failed pref restore:\n{r1.stderr}')
                rec = json.loads(txn.read_text(encoding='utf-8'))
                self.assertEqual(rec.get('phase'), 'rollback')
                self.assertTrue(rec.get('ql_prefs_pending'), f'B21-07 ({kind}): ql_prefs_pending must stay True: {rec}')

    # MARK: - B21-03 (P1), B21-13 (P2), B21-14 (P2): Appcast concurrent edit, digest alias refusal & managed item validation

    def test_b21_03_b21_13_b21_14_appcast_writer_and_generator_hardening(self):
        writer = ROOT / 'scripts/write-appcast-item.py'
        base_feed = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '  <channel>\n'
            '    <title>FluxMarkdown</title>\n'
            '    <language>zh-CN</language>\n'
            '    <description>Original description</description>\n'
            f'{make_full_appcast_item("1.2.3", "100", "ORIGSIG")}\n'
            '  </channel>\n'
            '</rss>\n'
        )

        # 1. B21-03: External edit saved during BOTH write barrier AND prune barrier is detected & preserved!
        for mode in ('write', 'prune'):
            with self.subTest(case='B21-03', mode=mode), tempfile.TemporaryDirectory(prefix=f'flux-b21-03-{mode}-') as d:
                tmp = Path(d)
                appcast = tmp / 'appcast.xml'
                appcast.write_text(base_feed, encoding='utf-8')
                orig_sha = hashlib.sha256(appcast.read_bytes()).hexdigest()
                ready_f = tmp / 'ready'
                go_f = tmp / 'go'
                env = clean_git_env(
                    FLUX_TEST_APPCAST_BARRIER_OP=mode,
                    FLUX_TEST_APPCAST_BARRIER_READY_FILE=str(ready_f),
                    FLUX_TEST_APPCAST_BARRIER_RELEASE_FILE=str(go_f),
                )
                if mode == 'write':
                    cmd = [sys.executable, str(writer), '--expected-input-sha256', orig_sha, str(appcast), '1.3.0']
                    proc = subprocess.Popen(cmd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    proc.stdin.write(make_full_appcast_item('1.3.0', '110', 'NEWSIG') + '\n')
                    proc.stdin.close()
                    proc.stdin = None
                else:
                    cmd = [sys.executable, str(writer), '--prune-only', '--max-items', '1', '--expected-input-sha256', orig_sha, str(appcast)]
                    proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    dl = time.monotonic() + 10.0
                    while not ready_f.exists() and time.monotonic() < dl:
                        time.sleep(0.02)
                    self.assertTrue(ready_f.exists(), f'B21-03 ({mode}): barrier ready file did not appear')
                    # External editor saves a changed channel description while writer is paused!
                    edited_feed = base_feed.replace('Original description', 'External editor change')
                    appcast.write_text(edited_feed, encoding='utf-8')
                    go_f.write_text('go\n', encoding='utf-8')
                    out, err = proc.communicate(timeout=15)
                    self.assertNotEqual(proc.returncode, 0, f'B21-03 ({mode}): must conflict on concurrent edit: {out}\n{err}')
                    self.assertIn('External editor change', appcast.read_text(encoding='utf-8'),
                                  f'B21-03 ({mode}): external editor change must be preserved!')
                finally:
                    if proc.poll() is None:
                        proc.kill(); proc.wait()

        # 2. B21-13: Digest output aliasing appcast.xml (including ./appcast.xml) is rejected in BOTH writer AND generate-appcast.sh!
        with tempfile.TemporaryDirectory(prefix='flux-b21-13-') as d:
            tmp = Path(d)
            appcast = tmp / 'appcast.xml'
            appcast.write_text(base_feed, encoding='utf-8')
            new_item_xml = make_full_appcast_item('1.3.0', '110', 'NEWSIG') + '\n'
            for arg_style in ('flag', 'env'):
                alias_path = str(tmp / '.' / 'appcast.xml')
                env = clean_git_env(APPCAST_DIGEST_OUT=alias_path) if arg_style == 'env' else clean_git_env()
                cmd = [sys.executable, str(writer)]
                if arg_style == 'flag':
                    cmd.extend(['--output-sha256-file', alias_path])
                cmd.extend([str(appcast), '1.3.0'])
                r = subprocess.run(cmd, input=new_item_xml, env=env, capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r.returncode, 0, f'B21-13 writer ({arg_style}): must reject aliasing appcast.xml')
                self.assertEqual(appcast.read_text(encoding='utf-8'), base_feed, 'Original appcast.xml must remain untouched')

            # Exercise generate-appcast.sh early alias guard too!
            fake_proj = tmp / 'proj'
            (fake_proj / 'scripts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/generate-appcast.sh', fake_proj / 'scripts/generate-appcast.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', fake_proj / 'scripts/release-repo-guard.sh')
            proj_appcast = fake_proj / 'appcast.xml'
            proj_appcast.write_text(base_feed, encoding='utf-8')
            dmg = fake_proj / 'FluxMarkdown-1.2.3.dmg'
            dmg.write_bytes(b'dummy-dmg')
            r_gen = subprocess.run(
                ['/bin/bash', str(fake_proj / 'scripts/generate-appcast.sh'),
                 '--output-sha256-file', './appcast.xml', str(dmg)],
                cwd=fake_proj, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_gen.returncode, 0, 'B21-13 generate-appcast.sh: must reject ./appcast.xml alias')
            self.assertEqual(proj_appcast.read_text(encoding='utf-8'), base_feed)

        # 3. B21-14: Writer rejects non-installable replacement item (missing build or enclosure) while preserving legacy history!
        with tempfile.TemporaryDirectory(prefix='flux-b21-14-') as d:
            tmp = Path(d)
            legacy_feed = (
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '  <channel>\n'
                '    <title>FluxMarkdown</title>\n'
                '    <language>zh-CN</language>\n'
                '    <item><title>Legacy 0.1.0</title><sparkle:shortVersionString>0.1.0</sparkle:shortVersionString></item>\n'
                f'{make_full_appcast_item("1.2.3", "100", "ORIGSIG")}\n'
                '  </channel>\n'
                '</rss>\n'
            )
            appcast = tmp / 'appcast.xml'
            appcast.write_text(legacy_feed, encoding='utf-8')
            for label, bad_xml in (
                ('missing_build_and_enclosure', '<item><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString></item>\n'),
                ('missing_enclosure', '<item><title>Version 1.2.3</title><sparkle:version>100</sparkle:version><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString></item>\n'),
            ):
                r_bad = subprocess.run([sys.executable, str(writer), str(appcast), '1.2.3'],
                                       input=bad_xml, env=clean_git_env(), capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_bad.returncode, 0, f'B21-14 ({label}): non-installable item must be rejected')
                self.assertEqual(appcast.read_text(encoding='utf-8'), legacy_feed)
            # Positive control: valid replacement item succeeds even with legacy historical item present!
            good_xml = make_full_appcast_item('1.2.3', '100', 'GOODSIG') + '\n'
            r_ok = subprocess.run([sys.executable, str(writer), str(appcast), '1.2.3'],
                                  input=good_xml, env=clean_git_env(), capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            final_xml = appcast.read_text(encoding='utf-8')
            self.assertIn('GOODSIG', final_xml)
            self.assertIn('Legacy 0.1.0', final_xml)

    # MARK: - B21-04 (P1) & B21-05 (P1): Outer release sentinel files remain untouched by MacPorts and appcast tests

    def test_b21_04_and_b21_05_tests_do_not_mutate_outer_sentinel_files(self):
        with tempfile.TemporaryDirectory(prefix='flux-b21-04-05-') as d:
            tmp = Path(d)
            intent_sentinel = tmp / 'outer-intent.json'
            digest_sentinel = tmp / 'outer-digest.sha256'
            appcast_digest_sentinel = tmp / 'outer-appcast-digest.sha256'
            intent_sentinel.write_text('{"sentinel":"intent-untouched"}\n', encoding='utf-8')
            digest_sentinel.write_text('sentinel-portfile-digest\n', encoding='utf-8')
            appcast_digest_sentinel.write_text('sentinel-appcast-digest\n', encoding='utf-8')

            env = dict(os.environ)
            env['PYTHONDONTWRITEBYTECODE'] = '1'
            env['FLUX_PORTFILE_INTENT_OUT'] = str(intent_sentinel)
            env['FLUX_PORTFILE_DIGEST_OUT'] = str(digest_sentinel)
            env['APPCAST_DIGEST_OUT'] = str(appcast_digest_sentinel)

            r_mp = subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/tests/macports-export.test.py')],
                                  env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r_mp.returncode, 0, r_mp.stderr)
            self.assertTrue(intent_sentinel.is_file(), 'B21-04: outer FLUX_PORTFILE_INTENT_OUT must not be deleted')
            self.assertEqual(intent_sentinel.read_text(encoding='utf-8'), '{"sentinel":"intent-untouched"}\n')
            self.assertEqual(digest_sentinel.read_text(encoding='utf-8'), 'sentinel-portfile-digest\n')

            runner_snippet = (
                'import importlib.util, sys, unittest\n'
                'p, cls_name, meth_name = sys.argv[1:4]\n'
                'spec = importlib.util.spec_from_file_location("sub_suite", p)\n'
                'mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)\n'
                'suite = unittest.TestSuite([getattr(mod, cls_name)(meth_name)])\n'
                'res = unittest.TextTestRunner(verbosity=0).run(suite)\n'
                'raise SystemExit(0 if res.wasSuccessful() else 1)\n'
            )
            for suite_name, cls_name, meth_name in (
                ('round9-scripts-hardening.test.py', 'Round9ScriptsHardeningTests', 'test_b9_15_b9_73_appcast_preserves_crlf_and_preformatted_code_whitespace'),
                ('round11-scripts-hardening.test.py', 'Round11ScriptsHardeningTests', 'test_b11_14_write_appcast_item_ignores_commented_language'),
                ('round16-scripts-hardening.test.py', 'Round16ScriptsHardeningTests', 'test_b16_08_appcast_replacement_normalizes_padded_short_version'),
            ):
                r_ap = subprocess.run(
                    [sys.executable, '-B', '-c', runner_snippet, str(ROOT / 'scripts/tests' / suite_name), cls_name, meth_name],
                    env=env, capture_output=True, text=True, timeout=30,
                )
                self.assertEqual(r_ap.returncode, 0, f'B21-05 ({suite_name}.{meth_name}): {r_ap.stderr}')
                self.assertEqual(appcast_digest_sentinel.read_text(encoding='utf-8'), 'sentinel-appcast-digest\n',
                                 f'B21-05 ({suite_name}): outer APPCAST_DIGEST_OUT must remain untouched')

    # MARK: - B21-08 (P2), B21-09 (P2), B21-19 (part): Remote release fresh staging, A/B/A partitioning & descendant reaping

    def test_b21_08_b21_09_b21_19_remote_build_isolation_partitioning_and_reaping(self):
        with tempfile.TemporaryDirectory(prefix='flux-b21-remote-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir()
            for name in ('build-release-remotely.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (repo / '.version').write_text('2.5.10\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'commit A')
            commit_a = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'branch', 'branch-a', commit_a)

            # Commit B shares the exact same .version (`2.5.10`)!
            (repo / 'note.txt').write_text('commit B\n', encoding='utf-8')
            git_run(repo, 'add', 'note.txt')
            git_run(repo, 'commit', '-m', 'commit B')
            commit_b = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'branch', 'branch-b', commit_b)

            # Build good app zip + wrong-root app zip
            good_src = tmp / 'good-src'
            make_disposable_app(good_src / 'FluxMarkdown.app', marker='fresh')
            (good_src / 'FluxMarkdown.app/Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleShortVersionString': '2.5.10',
                'CFBundleVersion': '10',
            }))
            good_zip = tmp / 'good.zip'
            subprocess.run(['ditto', '-c', '-k', '--keepParent', str(good_src / 'FluxMarkdown.app'), str(good_zip)], check=True)
            good_sha = hashlib.sha256(good_zip.read_bytes()).hexdigest()

            bad_root_src = tmp / 'bad-root-src'
            make_disposable_app(bad_root_src / 'OtherDir/FluxMarkdown.app', marker='wrong-root')
            bad_root_zip = tmp / 'bad-root.zip'
            subprocess.run(['ditto', '-c', '-k', '--keepParent', str(bad_root_src / 'OtherDir'), str(bad_root_zip)], check=True)
            bad_root_sha = hashlib.sha256(bad_root_zip.read_bytes()).hexdigest()

            tools = tmp / 'bin'
            tools.mkdir()
            mode_f = tmp / 'mode'
            dispatch_log = tmp / 'dispatches.log'
            worker_pid_f = tmp / 'worker.pid'
            tokens_f = tmp / 'tokens.json'
            tokens_f.write_text('{}', encoding='utf-8')

            (tools / 'gh').write_text(
                f'#!{sys.executable}\n'
                f'import json, os, pathlib, shutil, subprocess, sys, time\n'
                f'args = sys.argv[1:]\n'
                f'mode = pathlib.Path({str(mode_f)!r}).read_text().strip()\n'
                f'dlog = pathlib.Path({str(dispatch_log)!r})\n'
                f'toks_p = pathlib.Path({str(tokens_f)!r})\n'
                f'if args[:2] == ["api", "repos/xykong/flux-markdown"]:\n'
                f'    print("xykong/flux-markdown"); sys.exit(0)\n'
                f'if args[:2] == ["api", "repos/xykong/flux-markdown/releases?per_page=1"]:\n'
                f'    print("[]"); sys.exit(0)\n'
                f'if args[:3] == ["workflow", "run", "release-build.yml"]:\n'
                f'    ref = args[args.index("--ref") + 1]\n'
                f'    tok = [a.split("=",1)[1] for a in args if a.startswith("dispatch_token=")][0]\n'
                f'    with dlog.open("a") as f: f.write(f"{{ref}} {{tok}}\\n")\n'
                f'    toks = json.loads(toks_p.read_text())\n'
                f'    toks[ref] = tok\n'
                f'    toks_p.write_text(json.dumps(toks))\n'
                f'    if ref == "branch-a" and mode == "lose-a":\n'
                f'        sys.stderr.write("network dropped after accept\\n"); sys.exit(1)\n'
                f'    rid = "50002" if ref == "branch-b" else "50001"\n'
                f'    print(f"https://github.com/xykong/flux-markdown/actions/runs/{{rid}}")\n'
                f'    sys.exit(0)\n'
                f'if args[:1] == ["api"] and "/actions/workflows/release-build.yml/runs" in args[1]:\n'
                f'    toks = json.loads(toks_p.read_text())\n'
                f'    tok_a = toks.get("branch-a", "")\n'
                f'    print(json.dumps({{"workflow_runs": [{{"id": 50001, "head_sha": {commit_a!r}, "display_title": f"Release [{{tok_a}}]", "html_url": "https://github.com/xykong/flux-markdown/actions/runs/50001", "created_at": "2026-12-23T00:00:00Z"}}]}}))\n'
                f'    sys.exit(0)\n'
                f'if args[:2] == ["run", "watch"]:\n'
                f'    if mode == "spawn-orphan":\n'
                f'        p = subprocess.Popen(["/bin/sleep", "30"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n'
                f'        pathlib.Path({str(worker_pid_f)!r}).write_text(str(p.pid))\n'
                f'        sys.exit(0)\n'
                f'    sys.exit(0)\n'
                f'if args[:2] == ["run", "view"]:\n'
                f'    rid = args[2]\n'
                f'    sha = {commit_b!r} if rid == "50002" else {commit_a!r}\n'
                f'    if "--jq" in args: print(sha); sys.exit(0)\n'
                f'    print(json.dumps({{"databaseId": int(rid), "status": "completed", "conclusion": "success", "headSha": sha, "url": f"https://github.com/xykong/flux-markdown/actions/runs/{{rid}}"}}))\n'
                f'    sys.exit(0)\n'
                f'if args[:1] == ["api"] and any("/artifacts" in a for a in args):\n'
                f'    print(json.dumps([{{"total_count": 1, "artifacts": [{{"id": 1001, "name": "release-app", "expired": False}}]}}]))\n'
                f'    sys.exit(0)\n'
                f'if args[:2] == ["run", "download"]:\n'
                f'    rid = args[2]\n'
                f'    sha = {commit_b!r} if rid == "50002" else {commit_a!r}\n'
                f'    dest = pathlib.Path(args[args.index("-D") + 1])\n'
                f'    dest.mkdir(parents=True, exist_ok=True)\n'
                f'    (dest / "commit.txt").write_text(sha + "\\n")\n'
                f'    if mode != "omit-version":\n'
                f'        (dest / "version.txt").write_text("2.5.10\\n")\n'
                f'    if mode == "wrong-zip-root":\n'
                f'        (dest / "SHA256SUMS").write_text({bad_root_sha!r} + "  FluxMarkdown.app.zip\\n")\n'
                f'        shutil.copy2({str(bad_root_zip)!r}, dest / "FluxMarkdown.app.zip")\n'
                f'    else:\n'
                f'        (dest / "SHA256SUMS").write_text({good_sha!r} + "  FluxMarkdown.app.zip\\n")\n'
                f'        shutil.copy2({str(good_zip)!r}, dest / "FluxMarkdown.app.zip")\n'
                f'    sys.exit(0)\n'
                f'sys.exit(0)\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            env = clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='15')

            # 1. B21-09: A (lost response) -> B (same .version!) -> resume A: A's token retained & A dispatched ONLY ONCE!
            mode_f.write_text('lose-a', encoding='utf-8')
            r_a1 = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'branch-a', commit_a],
                                  cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_a1.returncode, 0)

            mode_f.write_text('normal', encoding='utf-8')
            r_b = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'branch-b', commit_b],
                                 cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_b.returncode, 0, r_b.stderr)

            # Resume A with `spawn-orphan` active so we ALSO verify B21-19 (orphan same-group worker reaped before return)!
            mode_f.write_text('spawn-orphan', encoding='utf-8')
            r_a2 = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'branch-a', commit_a],
                                  cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_a2.returncode, 0, r_a2.stderr)
            a_dispatches = [ln for ln in dispatch_log.read_text(encoding='utf-8').splitlines() if ln.startswith('branch-a ')]
            self.assertEqual(len(a_dispatches), 1, f'B21-09: commit A must be dispatched ONLY ONCE across A/B/A sequence: {a_dispatches}')

            # B21-19: Streamed `gh run watch` spawned a same-group long-lived worker then exited; verify worker is GONE!
            if worker_pid_f.exists():
                wpid = int(worker_pid_f.read_text().strip())
                self.assertTrue(wait_for_dead(wpid, timeout=1.0), f'B21-19: same-group worker {wpid} survived after run_bounded returned')

            # 2. B21-08: Pre-seed a good build/remote-release-50001 dir, then retry with missing version.txt and wrong ZIP root!
            for bad_mode in ('omit-version', 'wrong-zip-root'):
                stale_dir = repo / 'build/remote-release-50001'
                stale_dir.mkdir(parents=True, exist_ok=True)
                (stale_dir / 'version.txt').write_text('2.5.10\n', encoding='utf-8')
                (stale_dir / 'commit.txt').write_text(commit_a + '\n', encoding='utf-8')
                (stale_dir / 'SHA256SUMS').write_text(good_sha + '  FluxMarkdown.app.zip\n', encoding='utf-8')
                make_disposable_app(stale_dir / 'FluxMarkdown.app', marker='stale')
                mode_f.write_text(bad_mode, encoding='utf-8')
                r_bad = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'branch-a', commit_a],
                                       cwd=repo, env=env, capture_output=True, text=True, timeout=20)
                self.assertNotEqual(r_bad.returncode, 0, f'B21-08 ({bad_mode}): must fail despite pre-seeded good dir')
                self.assertNotIn('FluxMarkdown.app', r_bad.stdout, f'B21-08 ({bad_mode}): must not print an app path')

    # MARK: - B21-10 (P2): release-manifest.py explicit --portfile-commit enforces ancestry & post-tag history

    def test_b21_10_release_manifest_explicit_portfile_commit_requires_ancestry(self):
        with tempfile.TemporaryDirectory(prefix='flux-b21-10-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'macports').mkdir()
            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n\n- Test release\n', encoding='utf-8')
            dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
            tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            notes = repo / 'release_notes_tmp.md'
            dmg.write_bytes(b'dmg-bytes')
            tar.write_bytes(b'tar-bytes')
            notes.write_text('notes\n', encoding='utf-8')
            tar_sha = hashlib.sha256(b'tar-bytes').hexdigest()
            rmd = subprocess.run(['openssl', 'dgst', '-rmd160'], input=b'tar-bytes', capture_output=True, check=True).stdout.decode().split()[-1]
            # Tag commit T has OLD Portfile checksums
            (repo / 'macports/Portfile').write_text(
                'github.setup xykong flux-markdown 1.2.2 v\nchecksums rmd160 0000000000000000000000000000000000000000 sha256 0000000000000000000000000000000000000000000000000000000000000000 size 1\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.version', 'CHANGELOG.md', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'tag commit T')
            commit_t = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', commit_t)
            tag_oid = git_run(repo, 'rev-parse', 'refs/tags/v1.2.3')
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'commit': commit_t,
                'tag_oid': tag_oid,
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
                'notes_sha256': hashlib.sha256(notes.read_bytes()).hexdigest(),
            }), encoding='utf-8')

            # Commit P updates macports/Portfile ONLY
            (repo / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.2.3 v\nchecksums rmd160 {rmd} sha256 {tar_sha} size {len(b"tar-bytes")}\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): update Portfile for v1.2.3')
            commit_p = git_run(repo, 'rev-parse', 'HEAD')

            rm_py = str(ROOT / 'scripts/release-manifest.py')
            # Write manifest at P (release-manifest.py derives version/artifacts from .version & build/artifacts)
            r_w = subprocess.run([sys.executable, rm_py, 'write', '--target-commit', commit_p, '--portfile-commit', commit_p],
                                 cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15)
            self.assertEqual(r_w.returncode, 0, r_w.stderr)

            # Verify with --target-commit T --portfile-commit P MUST FAIL (P is not ancestor of T)!
            r_bad = subprocess.run([sys.executable, rm_py, 'verify', '--target-commit', commit_t, '--portfile-commit', commit_p],
                                   cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0, 'B21-10: target T without Portfile commit P must fail verification')

            # Verify with --target-commit P --portfile-commit P MUST PASS!
            r_ok = subprocess.run([sys.executable, rm_py, 'verify', '--target-commit', commit_p, '--portfile-commit', commit_p],
                                  cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

    # MARK: - B21-11 (P2) & B21-12 (P2): MacPorts rollback retains staged tarball & detects post-stage truncation

    def test_b21_11_and_b21_12_macports_rollback_tarball_preservation_and_integrity_check(self):
        script_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
        m = re.search(r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" <<\'PYEOF\'\n(.*?)\nPYEOF', script_src, re.S)
        self.assertIsNotNone(m)
        finalizer_code = m.group(1)

        def setup_repo(tmp: Path):
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'macports').mkdir()
            (repo / 'build/artifacts').mkdir(parents=True)
            pf = repo / 'macports/Portfile'
            orig_pf = 'github.setup xykong flux-markdown 1.0.0 v\nchecksums rmd160 1111111111111111111111111111111111111111 sha256 2222222222222222222222222222222222222222222222222222222222222222 size 12\n'
            pf.write_text(orig_pf, encoding='utf-8')
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'init')
            head = git_run(repo, 'rev-parse', 'HEAD')
            staged = tmp / 'staged.tar.gz'
            staged.write_bytes(b'valid-macports-tarball-payload-0123456789' * 20)
            final_tar = repo / 'build/artifacts/FluxMarkdown-2.0.0-macports-source.tar.gz'
            return repo, pf, orig_pf, head, staged, final_tar

        # 1. B21-11: Tarball replace failure + Portfile rollback failure retains staged_tarball_path intact for --resume!
        with tempfile.TemporaryDirectory(prefix='flux-b21-11-') as d:
            tmp = Path(d)
            repo, pf, _orig_pf, head, staged, final_tar = setup_repo(tmp)
            intent_f = tmp / 'intent.json'
            digest_f = tmp / 'digest.sha256'
            env = clean_git_env(
                FLUX_PORTFILE_INTENT_OUT=str(intent_f),
                FLUX_PORTFILE_DIGEST_OUT=str(digest_f),
                FLUX_TEST_MACPORTS_FAIL_TARBALL_REPLACE='1',
                FLUX_TEST_MACPORTS_FAIL_PORTFILE_ROLLBACK='1',
            )
            r = subprocess.run(
                [sys.executable, '-c', finalizer_code, str(staged), str(final_tar), '2.0.0', str(pf), head],
                cwd=repo, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertTrue(intent_f.is_file(), 'B21-11: export intent must survive failed rollback')
            intent = json.loads(intent_f.read_text(encoding='utf-8'))
            staged_copy = Path(intent['staged_tarball_path'])
            self.assertTrue(staged_copy.is_file(), f'B21-11: staged tarball {staged_copy} must survive failed rollback for --resume!')
            self.assertEqual(hashlib.sha256(staged_copy.read_bytes()).hexdigest(), intent['staged_tarball_sha256'])
            self.assertTrue(Path(intent['displaced_portfile_path']).is_file())

        # 2. B21-12: Truncating staged *.tmp during staging barrier fails nonzero with original Portfile & absent tarball!
        with tempfile.TemporaryDirectory(prefix='flux-b21-12-') as d:
            tmp = Path(d)
            repo, pf, orig_pf, head, staged, final_tar = setup_repo(tmp)
            ready_f = tmp / 'ready'
            release_f = tmp / 'release'
            env = clean_git_env(
                FLUX_PORTFILE_INTENT_OUT=str(tmp / 'intent.json'),
                FLUX_PORTFILE_DIGEST_OUT=str(tmp / 'digest.sha256'),
                FLUX_TEST_MACPORTS_READY_FILE=str(ready_f),
                FLUX_TEST_MACPORTS_RELEASE_FILE=str(release_f),
            )
            proc = subprocess.Popen(
                [sys.executable, '-c', finalizer_code, str(staged), str(final_tar), '2.0.0', str(pf), head],
                cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                dl = time.monotonic() + 10.0
                while not ready_f.exists() and time.monotonic() < dl:
                    time.sleep(0.02)
                self.assertTrue(ready_f.exists())
                tmp_tars = list((repo / 'build/artifacts').glob('.FluxMarkdown-2.0.0-macports-source.tar.gz.*.tmp'))
                self.assertEqual(len(tmp_tars), 1)
                tmp_tars[0].write_bytes(b'truncated')
                release_f.write_text('go\n', encoding='utf-8')
                out, err = proc.communicate(timeout=15)
                self.assertNotEqual(proc.returncode, 0, f'B21-12: truncated staged tarball must fail:\n{out}\n{err}')
                self.assertFalse(final_tar.exists(), 'B21-12: truncated tarball must never be published')
                self.assertEqual(pf.read_text(encoding='utf-8'), orig_pf, 'B21-12: Portfile must remain unchanged')
            finally:
                if proc.poll() is None:
                    proc.kill(); proc.wait()

    # MARK: - B21-15 (P2) & B21-16 (P2): Deletion readback HTTP status conflicts & atomic archival copy

    def test_b21_15_and_b21_16_delete_release_conflicting_http_and_atomic_archive(self):
        del_src = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')

        # 1. B21-15: Conflicting HTTP/2 404 + HTTP/2 503 across stdout/stderr in BOTH orders yields unknown; plain 404 yields 404!
        m_rb = re.search(r"python3 - \"\$rb_out\" \"\$rb_err\" <<'PY_RB_STATUS'\n(.*?)\nPY_RB_STATUS", del_src, re.S)
        self.assertIsNotNone(m_rb)
        rb_code = m_rb.group(1)
        for label, out_s, err_s, expected in (
            ('404_stdout_503_stderr', 'HTTP/2 404\r\n\r\n{"status":"404"}', 'HTTP/2 503 Service Unavailable\n', 'unknown'),
            ('503_stdout_404_stderr', 'HTTP/2 503\r\n\r\n', 'HTTP/2 404 Not Found\n', 'unknown'),
            ('clean_404_control', 'HTTP/2 404\r\n\r\n{"status":"404"}', 'gh: Not Found (HTTP 404)\n', '404'),
            ('redirect_then_404', 'HTTP/1.1 301 Moved\r\n\r\nHTTP/1.1 404 Not Found\r\n\r\n', '', '404'),
        ):
            r = subprocess.run([sys.executable, '-c', rb_code, out_s, err_s], capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(r.stdout.strip(), expected, f'B21-15 ({label})')

        # 2. B21-16: Interrupted archival copy leaves NO partial delete-recovery-*.json archive; retry succeeds cleanly!
        m_rec = re.search(r"python3 - \"\$DELETE_RECOVERY_FILE\".*?<<'PY_DEL_REC'\n(.*?)\nPY_DEL_REC", del_src, re.S)
        self.assertIsNotNone(m_rec)
        rec_code = m_rec.group(1)
        with tempfile.TemporaryDirectory(prefix='flux-b21-16-') as d:
            tmp = Path(d)
            rec_f = tmp / 'delete-recovery-xykong_flux-markdown-v1.2.3.json'
            leg_f = tmp / 'legacy.json'
            orig_payload = json.dumps({
                'repo': 'xykong/flux-markdown',
                'version': '1.2.3',
                'release_id': 111,
                'steps': {'github_release': 'unknown'},
                'initial_snapshot': {'release_id': 111},
            }, indent=2) + '\n'
            rec_f.write_text(orig_payload, encoding='utf-8')
            argv = [
                str(rec_f), str(leg_f), 'xykong_flux-markdown', '1.2.3', 'v1.2.3', 'xykong/flux-markdown',
                '222', 'false', '{"body":"body","assets":[]}',
                'aaaa', 'bbbb', 'cccc', 'dddd', 'pending', 'pending', 'pending', 'att1', 'test-note',
            ]
            r_fail = subprocess.run(
                [sys.executable, '-c', rec_code, *argv],
                env=clean_git_env(FLUX_TEST_FAIL_DELETE_ARCHIVE_COPY='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_fail.returncode, 0, 'B21-16: injected archive failure must abort')
            archives = list(tmp.glob('delete-recovery-xykong_flux-markdown-v1.2.3-*.json'))
            self.assertEqual(archives, [], f'B21-16: partial archive must NOT exist inside scan glob: {archives}')
            self.assertEqual(rec_f.read_text(encoding='utf-8'), orig_payload, 'B21-16: primary journal must remain intact')

            # Retry succeeds and produces exactly one valid archive!
            r_ok = subprocess.run([sys.executable, '-c', rec_code, *argv], env=clean_git_env(), capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            archives = list(tmp.glob('delete-recovery-xykong_flux-markdown-v1.2.3-*.json'))
            self.assertEqual(len(archives), 1)
            self.assertEqual(json.loads(archives[0].read_text(encoding='utf-8'))['release_id'], 111)

    # MARK: - B21-17 (P2): Homebrew submission live PR readback catches moved head on create and reuse

    def test_b21_17_homebrew_live_pr_readback_rejects_unverified_head(self):
        sub_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
        m_fn = re.search(r'(verify_live_homebrew_pr_readback\(\) \{.*?\n\})', sub_src, re.S)
        self.assertIsNotNone(m_fn)
        fn_code = m_fn.group(1)

        with tempfile.TemporaryDirectory(prefix='flux-b21-17-') as d:
            tmp = Path(d)
            tools = tmp / 'bin'
            tools.mkdir()
            pr_json_f = tmp / 'pr.json'
            (tools / 'gh').write_text(
                f'#!/bin/bash\ncat "{pr_json_f}"\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            oid_a = 'a' * 40
            oid_b = 'b' * 40
            harness = (
                'set -euo pipefail\n'
                'GITHUB_USER="xykong"\n'
                'BRANCH="add-flux-markdown"\n'
                f'{fn_code}\n'
                'verify_live_homebrew_pr_readback "$1" "$2" "$3"\n'
            )
            env = clean_git_env(PATH=f'{tools}:/usr/bin:/bin')

            # Moved head OID (B instead of verified A) -> MUST fail and report existing PR URL as unresolved!
            pr_json_f.write_text(json.dumps({
                'number': 98765,
                'url': 'https://github.com/Homebrew/homebrew-cask/pull/98765',
                'state': 'OPEN',
                'baseRefName': 'master',
                'headRefName': 'add-flux-markdown',
                'headRefOid': oid_b,
                'headRepositoryOwner': {'login': 'xykong'},
            }), encoding='utf-8')
            r_bad = subprocess.run(['/bin/bash', '-c', harness, '_', '98765', oid_a, 'https://github.com/Homebrew/homebrew-cask/pull/98765'],
                                   env=env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0, 'B21-17: mismatched live PR headRefOid must fail')
            self.assertIn('https://github.com/Homebrew/homebrew-cask/pull/98765', r_bad.stderr)

            # Matching live readback -> MUST succeed!
            pr_json_f.write_text(json.dumps({
                'number': 98765,
                'url': 'https://github.com/Homebrew/homebrew-cask/pull/98765',
                'state': 'OPEN',
                'baseRefName': 'master',
                'headRefName': 'add-flux-markdown',
                'headRefOid': oid_a,
                'headRepositoryOwner': {'login': 'xykong'},
            }), encoding='utf-8')
            r_ok = subprocess.run(['/bin/bash', '-c', harness, '_', '98765', oid_a, 'https://github.com/Homebrew/homebrew-cask/pull/98765'],
                                  env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

        # Verify both reuse and creation branches invoke verify_live_homebrew_pr_readback!
        self.assertGreaterEqual(sub_src.count('verify_live_homebrew_pr_readback '), 2)

    # MARK: - B21-19 (P2), B21-20 (P2), B21-21 (P2), B21-22 (P2): Supervisors, late unverified captures, SIGABRT, failed baseline

    def test_b21_19_b21_20_b21_21_b21_22_diagnostics_and_truncation_supervisors(self):
        # 1. B21-19: Background supervisors in BOTH diagnose-quicklook-session.sh & diagnose-update.sh reap descendants on early leader exit!
        for script_rel, fn_name, call_args in (
            ('scripts/diagnose-quicklook-session.sh', 'start_supervised_bg', 'start_supervised_bg "$1" 20 "$2" "$3" /bin/bash -c "$4"'),
            ('scripts/diagnose-update.sh', 'start_supervised_stream', 'start_supervised_stream "$1" 20 "$2" /bin/bash -c "$4"'),
        ):
            src = (ROOT / script_rel).read_text(encoding='utf-8')
            m_fn = re.search(rf'({fn_name}\(\)\s*\{{.*?\n\}})', src, re.S)
            self.assertIsNotNone(m_fn, f'Missing {fn_name} in {script_rel}')
            with self.subTest(case='B21-19', fn=fn_name), tempfile.TemporaryDirectory(prefix=f'flux-b21-19-{fn_name}-') as d:
                tmp = Path(d)
                wpid_f = tmp / 'worker.pid'
                leader_cmd = f'/bin/sleep 30 >/dev/null 2>&1 & echo $! > "{wpid_f}"; exit 0'
                runner = f'{m_fn.group(1)}\n{call_args}\nsup_pid=$!\nwait "$sup_pid"\n'
                r = subprocess.run(
                    ['/bin/bash', '-c', runner, '_', str(tmp / 'stop'), str(tmp / 'out.txt'), str(tmp / 'err.txt'), leader_cmd],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r.returncode, 0, r.stderr)
                wpid = int(wpid_f.read_text(encoding='utf-8').strip())
                self.assertTrue(wait_for_dead(wpid, timeout=1.0), f'B21-19 ({fn_name}): worker {wpid} survived after supervisor returned')

        # 2. B21-20: Missing process identity + delayed startup -> late completion marks status=124 in BOTH diagnose scripts!
        for script_rel, cap_fn, setup_extra in (
            ('scripts/diagnose-quicklook-session.sh', 'capture testcap 1', 'raw="$1"; safe="$2"; finished=0; unresolved_captures=(); PS_BIN="/usr/bin/false"; PGREP_BIN="/usr/bin/false"'),
            ('scripts/diagnose-update.sh', 'CAPTURE_BUDGET_SEC=1 capture testcap', 'raw="$1"; safe="$2"; start=$SECONDS; IN_BASELINE=0; unresolved_captures=(); PS_BIN="/usr/bin/false"; PGREP_BIN="/usr/bin/false"'),
            ('scripts/diagnose-update.sh', 'CAPTURE_BUDGET_SEC=1 capture_stdout_only testcap', 'raw="$1"; safe="$2"; start=$SECONDS; IN_BASELINE=0; unresolved_captures=(); PS_BIN="/usr/bin/false"; PGREP_BIN="/usr/bin/false"'),
        ):
            with self.subTest(case='B21-20', script=script_rel, fn=cap_fn), tempfile.TemporaryDirectory(prefix='flux-b21-20-') as d:
                tmp = Path(d)
                raw = tmp / 'raw'; safe = tmp / 'safe'
                raw.mkdir(); safe.mkdir()
                src = (ROOT / script_rel).read_text(encoding='utf-8')
                # Extract functions covering mono_now_ms, wait_bounded_ms, pid_lstart, and capture!
                start_idx = src.index('mono_now_ms()')
                end_marker = 'start_supervised_bg(){' if 'quicklook-session' in script_rel else 'metadata() {'
                end_idx = src.index(end_marker)
                if 'diagnose-update' in script_rel:
                    start_idx = src.index('bounded_ps_field() {')
                funcs = src[start_idx:end_idx]
                if 'quicklook-session' in script_rel:
                    # Override pid_lstart_retry to simulate unavailable identity
                    id_stub = 'read_pid_lstart_retry(){ PID_LSTART=""; }\n'
                else:
                    id_stub = 'pid_lstart_retry(){ printf ""; }\n'
                # Child sleeps 1.15s against 1.0s budget; MUST exit 124 with timeout marker!
                harness = f'set -u\n{setup_extra}\n{funcs}\n{id_stub}\n{cap_fn} /bin/sleep 1.15\n'
                r = subprocess.run(['/bin/bash', '-c', harness, '_', str(raw), str(safe)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r.returncode, 124, f'B21-20 ({cap_fn}): late capture without identity must exit 124 (got {r.returncode}): {r.stderr}')
                self.assertTrue((raw / 'testcap.timeout').is_file(), f'B21-20 ({cap_fn}): timeout marker must be created')

        # 3. B21-21: verify_truncation.sh propagates unexpected termination signals (e.g. SIGUSR1 -> 128+30=158,
        # avoiding core-dump signals like SIGABRT that trigger macOS CrashReporter) on stop-file shutdown
        # and passes clean SIGTERM stop!
        with tempfile.TemporaryDirectory(prefix='flux-b21-21-') as d:
            tmp = Path(d)
            big = tmp / 'big.md'
            big.write_bytes(b'x' * (2 * 1024 * 1024 + 64))
            big_size = big.stat().st_size
            ok_log = tmp / 'log-ok'
            ok_log.write_text(
                '#!/bin/bash\n'
                'TOKEN=$(printf "%s" "$*" | sed -nE \'s/.*CONTAINS "([0-9A-Fa-f-]+)".*/\\1/p\')\n'
                'TS=$(date "+%Y-%m-%d %H:%M:%S")\n'
                'sleep 2\n'
                f'echo "$TS 0x1 MarkdownPreview[123:456] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=$TOKEN attempt=11111111-1111-1111-1111-111111111111 truncated=true readLimit=2097152 fileSize={big_size}"\n'
                'sleep 10\n'
                'exit 0\n',
                encoding='utf-8',
            )
            ok_log.chmod(0o755)

            unexpected_sig_ql = tmp / 'ql-unexpected-sig'
            unexpected_sig_ql.write_text(
                f'#!{sys.executable}\n'
                'import os, signal, time\n'
                'signal.signal(signal.SIGTERM, lambda *_: os.kill(os.getpid(), signal.SIGUSR1))\n'
                'time.sleep(10)\n',
                encoding='utf-8',
            )
            unexpected_sig_ql.chmod(0o755)
            r_unexp = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big)],
                env=clean_git_env(FLUX_LOG_BIN=str(ok_log), FLUX_QLMANAGE_BIN=str(unexpected_sig_ql)),
                capture_output=True, text=True, timeout=25,
            )
            self.assertNotEqual(r_unexp.returncode, 0, 'B21-21: Unexpected termination signal during shutdown must NOT pass')
            self.assertIn(f'rc={128 + int(signal.SIGUSR1)}', r_unexp.stderr)

            clean_ql = tmp / 'ql-clean'
            clean_ql.write_text('#!/bin/bash\nexec /bin/sleep 10\n', encoding='utf-8')
            clean_ql.chmod(0o755)
            r_clean = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big)],
                env=clean_git_env(FLUX_LOG_BIN=str(ok_log), FLUX_QLMANAGE_BIN=str(clean_ql)),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_clean.returncode, 0, f'B21-21: clean SIGTERM stop control must pass:\n{r_clean.stderr}')

        # 4. B21-22: Failed/timed-out Quick Look baseline NEVER reports installedCopyEnabled/schema from partial output!
        for case_name, exe_body, expected_status in (
            ('failed_42', '#!/bin/bash\necho "- installedCopyEnabled: true"\necho "- diagnosticSessionSchema: 2"\nexit 42\n', 'failed'),
            ('ok_control', '#!/bin/bash\necho "- installedCopyEnabled: true"\necho "- diagnosticSessionSchema: 2"\nexit 0\n', 'ok'),
        ):
            with self.subTest(case='B21-22', mode=case_name), tempfile.TemporaryDirectory(prefix=f'flux-b21-22-{case_name}-') as d:
                tmp = Path(d)
                app = make_disposable_app(tmp / 'FluxMarkdown.app', exe_body=exe_body)
                r_ql = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'),
                     '--no-ui', '--duration', '1', '--app', str(app), '--output', str(tmp)],
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r_ql.returncode, 0, r_ql.stderr)
                sess = next(tmp.glob('flux-quicklook-session.*'))
                report = json.loads((sess / 'shareable/report.json').read_text(encoding='utf-8'))
                self.assertEqual(report['baseline']['status'], expected_status)
                if expected_status != 'ok':
                    self.assertNotIn('installedCopyEnabled', report['baseline'])
                    self.assertNotIn('diagnosticSessionSchema', report['baseline'])
                    self.assertEqual(report['baseline'].get('exitCode'), 42)
                else:
                    self.assertEqual(report['baseline'].get('installedCopyEnabled'), 'true')
                    self.assertEqual(report['baseline'].get('diagnosticSessionSchema'), '2')

    # MARK: - B21-23..B21-30: Issue 64 corpus pin, atomic layout bundle, ref target, PDF contrast, template, 40 glyphs, NaN, oracle

    def test_b21_23_to_b21_30_issue64_validation_and_oracle_hardening(self):
        # 1. B21-23: test-issue64-math.sh builds input.json exclusively from retained verified bytes & pins manifest/fixtures!
        math_sh = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        self.assertIn("verified_bytes['markdown-preview-test.md']", math_sh)
        self.assertIn("verified_bytes['markdown-preview-test-assets/sample.svg']", math_sh)
        self.assertIn("'docs/research/issue64/manifest.json'", math_sh)
        self.assertIn("'inputPayloadSha256'", math_sh)

        # 2. B21-24 & B21-29: verify-math-layout-matrix.py atomic bundle & strict finite numeric checks (NaN/+Inf/-Inf)!
        mlm = load_module('mlm_b21', ROOT / 'scripts/issue64/verify-math-layout-matrix.py')
        rows = make_layout_matrix_rows()
        with tempfile.TemporaryDirectory(prefix='flux-b21-24-29-') as d:
            tmp = Path(d)
            cases_f = tmp / 'cases.json'
            cases_f.write_text(json.dumps({'cases': rows}), encoding='utf-8')
            summary_f = tmp / 'summary.json'
            bundle_f = tmp / 'bundle.json'
            r_ok = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/issue64/verify-math-layout-matrix.py'),
                 '--output', str(summary_f), '--bundle-output', str(bundle_f), str(cases_f)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            bundle = json.loads(bundle_f.read_text(encoding='utf-8'))
            self.assertEqual(len(bundle['cases']), 72)
            self.assertEqual(bundle['summary'], json.loads(summary_f.read_text(encoding='utf-8')))

            # B21-29: NaN / +Inf / -Inf in EVERY measured numeric field MUST fail both API and CLI!
            for field in ('effectiveZoom', 'effectiveWidth', 'width', 'viewportPoints', 'firstFormulaWidth'):
                for bad_val, raw_tok in ((float('nan'), 'NaN'), (float('inf'), 'Infinity'), (float('-inf'), '-Infinity')):
                    bad_rows = [dict(r) for r in rows]
                    bad_rows[0][field] = bad_val
                    with self.assertRaises(ValueError, msg=f'B21-29 API: {field}={raw_tok} must raise'):
                        mlm.validate_layout_matrix(bad_rows)
                    bad_f = tmp / f'bad-{field}-{raw_tok}.json'
                    bad_f.write_text(json.dumps({'cases': bad_rows}, allow_nan=True), encoding='utf-8')
                    r_bad = subprocess.run(
                        [sys.executable, str(ROOT / 'scripts/issue64/verify-math-layout-matrix.py'), str(bad_f)],
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r_bad.returncode, 0, f'B21-29 CLI: {field}={raw_tok} must fail')

        # 3. B21-25: All 4 Issue 64 JS probes locate the Pythagorean equation independently and reject root/neighbor targets!
        for rel in (
            'scripts/issue64/production-corpus.js',
            'scripts/issue64/math-first-load-compat.js',
            'scripts/issue64/math-layout.js',
            'scripts/issue64/offline-export.js',
        ):
            js = (ROOT / rel).read_text(encoding='utf-8')
            self.assertIn('a^2+b^2=c^2', js, f'B21-25: {rel} must locate Pythagorean equation independently')
            self.assertIn('refTargets.length===1', js, f'B21-25: {rel} must verify unique destination ID')
            self.assertIn('pythagoreanHost.contains(refTarget)', js, f'B21-25: {rel} must bind destination to Pythagorean container')

        # 4. B21-26: inspect-product-pdf.swift rejects light-gray (230,230,230) and dark (30,30,30) blank M09 pages,
        # and accepts drawn equations on BOTH light-gray and dark backgrounds!
        with tempfile.TemporaryDirectory(prefix='flux-b21-26-') as d:
            tmp = Path(d)
            inspector = tmp / 'inspect-product-pdf'
            subprocess.run(['swiftc', str(ROOT / 'scripts/issue64/inspect-product-pdf.swift'), '-o', str(inspector)], check=True, capture_output=True)
            maker = tmp / 'make-tinted.swift'
            maker.write_text(r'''
import AppKit
import Foundation
import PDFKit

func makeTinted(path: String, bg: (CGFloat, CGFloat, CGFloat), fg: (CGFloat, CGFloat, CGFloat), drawM09: Bool) {
    let rect = CGRect(x: 0, y: 0, width: 612, height: 792)
    let data = NSMutableData()
    var media = rect
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    let ctx = CGContext(consumer: consumer, mediaBox: &media, nil)!
    ctx.beginPDFPage(nil); ctx.endPDFPage()
    ctx.beginPDFPage(nil)
    ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1)
    ctx.fill(rect)
    // Always draw real M10 `(1)` source with contrasting color
    ctx.setFillColor(red: fg.0, green: fg.1, blue: fg.2, alpha: 1)
    for dx in [173.0, 179.0, 185.0] { ctx.fill(CGRect(x: dx, y: 294, width: 2, height: 14)) }
    if drawM09 {
        for dx in stride(from: 260.0, through: 440.0, by: 16.0) { ctx.fill(CGRect(x: dx, y: 336, width: 4, height: 14)) }
    }
    ctx.addDestination("eq-target" as CFString, at: CGPoint(x: 392, y: 344))
    ctx.setDestination("eq-target" as CFString, for: CGRect(x: 170, y: 289, width: 24, height: 24))
    ctx.endPDFPage()
    ctx.closePDF()
    try! (data as Data).write(to: URL(fileURLWithPath: path))
}

let out = CommandLine.arguments[1]
let lightGray: (CGFloat, CGFloat, CGFloat) = (230.0/255.0, 230.0/255.0, 230.0/255.0)
let darkBg: (CGFloat, CGFloat, CGFloat) = (30.0/255.0, 30.0/255.0, 30.0/255.0)
makeTinted(path: out + "/gray-blank.pdf", bg: lightGray, fg: (0, 0, 0), drawM09: false)
makeTinted(path: out + "/dark-blank.pdf", bg: darkBg, fg: (1, 1, 1), drawM09: false)
makeTinted(path: out + "/gray-drawn.pdf", bg: lightGray, fg: (0, 0, 0), drawM09: true)
makeTinted(path: out + "/dark-drawn.pdf", bg: darkBg, fg: (1, 1, 1), drawM09: true)
''', encoding='utf-8')
            maker_bin = tmp / 'make-tinted'
            subprocess.run(['swiftc', str(maker), '-o', str(maker_bin)], check=True, capture_output=True)
            subprocess.run([str(maker_bin), str(tmp)], check=True)
            for bad in ('gray-blank.pdf', 'dark-blank.pdf'):
                r = subprocess.run([str(inspector), str(tmp / bad)], capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r.returncode, 0, f'B21-26: uniform {bad} MUST be rejected')
            for good in ('gray-drawn.pdf', 'dark-drawn.pdf'):
                r = subprocess.run([str(inspector), str(tmp / good)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r.returncode, 0, f'B21-26: contrasting {good} must pass: {r.stderr}')

        # 5. B21-27 & B21-28: asset-closure.py rejects inert <template> entry script AND shrunk glyph inventory!
        dist = ROOT / 'web-renderer/dist'
        if dist.is_dir():
            ac = load_module('ac_b21', ROOT / 'scripts/issue64/asset-closure.py')
            with tempfile.TemporaryDirectory(prefix='flux-b21-27-28-') as d:
                tmp = Path(d)
                # B21-27: Wrap entry <script type="module"> inside <template> -> MUST fail!
                tpl_bundle = tmp / 'tpl-bundle'
                shutil.copytree(dist, tpl_bundle)
                idx_p = tpl_bundle / 'index.html'
                idx_html = idx_p.read_text(encoding='utf-8')
                wrapped = re.sub(r'(<script\b[^>]*type="module"[^>]*></script>)', r'<template>\1</template>', idx_html, count=1)
                self.assertNotEqual(wrapped, idx_html)
                idx_p.write_text(wrapped, encoding='utf-8')
                with self.assertRaises(ValueError, msg='B21-27: <template>-wrapped entry module must fail closure'):
                    ac.verify_bundle(tpl_bundle, ROOT / 'web-renderer', extension_mode=False)
                # Live entry control passes!
                res_ok = ac.verify_bundle(dist, ROOT / 'web-renderer', extension_mode=False)
                self.assertEqual(len(res_ok['glyphModuleNames']), 40)

                # B21-28: Drop ONE non-double-struck glyph module (`arabic.js`) from --renderer-dir -> MUST fail!
                shrunk_renderer = tmp / 'shrunk-renderer'
                dyn_dst = shrunk_renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
                shutil.copytree(ROOT / 'web-renderer/node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic', dyn_dst)
                shutil.copytree(ROOT / 'web-renderer/public/licenses', shrunk_renderer / 'public/licenses')
                (dyn_dst / 'arabic.js').unlink()
                with self.assertRaises(ValueError, msg='B21-28: omitting arabic.js from renderer inventory must fail'):
                    ac.verify_bundle(dist, shrunk_renderer, extension_mode=False)

        # 6. B21-30: verify-oracle.py rejects empty log and `! Emergency stop.`, accepts clean log with Output written!
        with tempfile.TemporaryDirectory(prefix='flux-b21-30-') as d:
            tmp = Path(d)
            manifest = json.loads((ROOT / 'docs/research/issue64/oracle/manifest.json').read_text(encoding='utf-8'))
            for name, labels in (('reference', manifest['labelsExpected']), ('identities', manifest['identityLabelsExpected'])):
                aux_lines = [f'\\newlabel{{{k}}}{{{{{v}}}{{1}}}}' for k, v in labels.items()]
                (tmp / f'{name}.aux').write_text('\n'.join(aux_lines) + '\n', encoding='utf-8')
            clean_ref_log = 'This is XeTeX\nOutput written on reference.pdf (2 pages).\nTranscript written on reference.log.\n'
            clean_id_log = 'This is XeTeX\nOutput written on identities.pdf (2 pages).\nTranscript written on identities.log.\n'
            for label, ref_log, expect_ok in (
                ('empty_log', '', False),
                ('emergency_stop', '! Emergency stop.\nNo pages of output.\n', False),
                ('missing_completion_marker', 'This is XeTeX\n(some partial lines without output)\n', False),
                ('clean_complete', clean_ref_log, True),
            ):
                (tmp / 'reference.log').write_text(ref_log, encoding='utf-8')
                (tmp / 'identities.log').write_text(clean_id_log, encoding='utf-8')
                r_or = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/research/issue64-math/verify-oracle.py'), str(tmp)],
                    capture_output=True, text=True, timeout=10,
                )
                if expect_ok:
                    self.assertEqual(r_or.returncode, 0, f'B21-30 ({label}): {r_or.stderr}')
                else:
                    self.assertNotEqual(r_or.returncode, 0, f'B21-30 ({label}): must fail')


if __name__ == '__main__':
    unittest.main()
