#!/usr/bin/env python3
"""Comprehensive isolated regression tests for Codex Astra Max 6.3 Round 26 Slice 4
(Build, Scripts, Workflows, Diagnostics & Tests) findings B26-01..B26-37.

Never mutates /Applications, live user defaults, ~/Library, or remote services.
"""
from __future__ import annotations

import atexit
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_DIR = tempfile.mkdtemp(prefix='flux-r26-iso-ql-')
atexit.register(shutil.rmtree, _ISO_QL_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R26 = create_suite_ql_isolation_dir('flux-r26-ql-')
def _clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    stripped = {
        'GH_REPO',
        'FLUX_QL_USER_LOCK_FILE',
        'FLUX_QL_USER_COMMIT_STATE_FILE',
        'FLUX_QL_USER_LOCK_TIMEOUT_SEC',
        'FLUX_INSTALLER_TXN_DIR',
        'FLUX_INSTALL_TXN_DIR',
    }
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_') and k not in stripped}
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISO_QL_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISO_QL_DIR) / 'ql-user-commit.state')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R26)
    if extra:
        env.update(extra)
    return env


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sha256_file(path: Path) -> str:
    return _sha256_bytes(path.read_bytes())


def _extract_heredoc(script_path: Path, marker: str) -> str:
    txt = script_path.read_text(encoding='utf-8')
    m = re.search(rf"<<'{re.escape(marker)}'\n(.*?)\n{re.escape(marker)}(?:\n|\Z)", txt, re.S)
    assert m is not None, f'Could not extract heredoc {marker!r} from {script_path}'
    return m.group(1)


def _load_py_module(path: Path, mod_name: str):
    spec = importlib.util.spec_from_file_location(mod_name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


def _dmg_snap(p: Path) -> str:
    st = os.lstat(p)
    return json.dumps({'dev': st.st_dev, 'ino': st.st_ino, 'size': st.st_size, 'sha256': _sha256_file(p)})


def _make_fake_app(dest: Path, *, version: str = '1.9.100', build: str = '100', exe_body: str = '#!/bin/sh\nexit 0\n', sign: bool = False) -> Path:
    (dest / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (dest / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (dest / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': build,
        'CFBundleShortVersionString': version,
    }))
    (dest / 'Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
        'CFBundleExecutable': 'MarkdownPreview',
        'CFBundlePackageType': 'XPC!',
        'CFBundleVersion': build,
        'CFBundleShortVersionString': version,
    }))
    exe = dest / 'Contents/MacOS/FluxMarkdown'
    exe.write_text(exe_body, encoding='utf-8')
    exe.chmod(0o755)
    ext_exe = dest / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'
    ext_exe.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8')
    ext_exe.chmod(0o755)
    if sign:
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(dest / 'Contents/PlugIns/MarkdownPreview.appex')], check=True, capture_output=True)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(dest)], check=True, capture_output=True)
    return dest


class Round26ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B26-01: Empty/repeated/conflicting --finalize-homebrew never selects full publication
    def test_b26_01_publish_release_mode_dispatch_rejects_empty_repeated_and_conflicting_flags(self):
        pub_sh = ROOT / 'scripts/publish-release.sh'
        for bad_args in (
            ['--finalize-homebrew', ''],
            ['--finalize-homebrew', 'not-a-ver'],
            ['--finalize-homebrew', '1.2.3', '--finalize-homebrew', '1.2.4'],
            ['--feed-only', '--finalize-homebrew', '1.2.3'],
            ['--finalize-homebrew', '1.2.3', '--feed-only'],
        ):
            with tempfile.TemporaryDirectory(prefix='flux-b26-01-') as d:
                tmp = Path(d)
                # Empty dir has no artifacts; full publication would fail later or try to mkdir build/artifacts
                res = subprocess.run(
                    ['/bin/bash', str(pub_sh), *bad_args],
                    cwd=tmp,
                    env=_clean_env(),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(res.returncode, 0, f'Expected failure for {bad_args}')
                self.assertFalse((tmp / 'build').exists(), f'Bad args {bad_args} must not touch filesystem/locks!')

    # MARK: - B26-02, B26-09, B26-10, B26-11: DMG rollback safety, intent ordering, commit point & receipt collision
    def test_b26_02_09_10_11_dmg_publication_hardening(self):
        pub_code = _extract_heredoc(ROOT / 'scripts/create_dmg.sh', 'PY_PUB_DMG')

        # B26-02: Concurrent replacement at dst between placement and first lstat must survive rollback intact!
        with tempfile.TemporaryDirectory(prefix='flux-b26-02-') as d:
            tmp = Path(d)
            dst = tmp / 'FluxMarkdown.dmg'
            staged = tmp / 'staged.dmg'
            receipt = tmp / 'receipt.json'
            ready = tmp / 'ready'
            release = tmp / 'release'
            dst.write_bytes(b'PREV-DMG-OLD')
            staged.write_bytes(b'CAND-DMG-NEW')

            def _swap_in_foreign():
                dl = time.monotonic() + 5.0
                while time.monotonic() < dl and not ready.exists():
                    time.sleep(0.01)
                foreign_tmp = tmp / 'foreign.tmp'
                foreign_tmp.write_bytes(b'OTHER-WRITER-DMG')
                os.replace(foreign_tmp, dst)
                release.write_text('go\n', encoding='utf-8')

            t = threading.Thread(target=_swap_in_foreign, daemon=True)
            t.start()
            r = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                cwd=tmp, input=pub_code,
                env=_clean_env({'FLUX_TEST_DMG_READY_FILE': str(ready), 'FLUX_TEST_DMG_RELEASE_FILE': str(release)}),
                capture_output=True, text=True, timeout=15,
            )
            t.join(timeout=5)
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(dst.read_bytes(), b'OTHER-WRITER-DMG', 'Concurrent writer replacement must NOT be deleted or moved to src!')
            self.assertFalse(staged.exists(), 'Foreign bytes must NEVER be moved into staged src!')
            backups = list(tmp.glob('.dmg-prev.*.bak'))
            self.assertEqual(len(backups), 1, 'Previous DMG backup must remain preserved!')
            self.assertEqual(backups[0].read_bytes(), b'PREV-DMG-OLD')

        # B26-09: Failing intent rename leaves pre-existing DMG untouched at dst; restart after backup move recovers!
        with tempfile.TemporaryDirectory(prefix='flux-b26-09-') as d:
            tmp = Path(d)
            dst = tmp / 'FluxMarkdown.dmg'
            staged = tmp / 'staged.dmg'
            receipt = tmp / 'receipt.json'
            dst.write_bytes(b'ORIG-IMAGE-B26-09')
            staged.write_bytes(b'NEW-IMAGE-B26-09')
            r_int = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                cwd=tmp, input=pub_code,
                env=_clean_env({'FLUX_TEST_FAIL_DMG_INTENT_RENAME': '1'}),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_int.returncode, 0)
            self.assertTrue(dst.is_file() and dst.read_bytes() == b'ORIG-IMAGE-B26-09', 'Failed intent rename must NOT displace original DMG!')
            self.assertEqual(list(tmp.glob('.dmg-prev.*.bak')), [])

            # Stop right after moving original to backup -> next run recovers without guessing backup name!
            r_stop_bak = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                cwd=tmp, input=pub_code,
                env=_clean_env({'FLUX_TEST_STOP_AFTER_DMG_BACKUP': '1'}),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_stop_bak.returncode, 98)
            self.assertFalse(dst.exists())
            self.assertTrue((tmp / '.FluxMarkdown.dmg.pub-intent.json').is_file())
            r_rec = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                cwd=tmp, input=pub_code,
                env=_clean_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_rec.returncode, 0, r_rec.stderr)
            self.assertEqual(dst.read_bytes(), b'NEW-IMAGE-B26-09')
            self.assertEqual(json.loads(receipt.read_text(encoding='utf-8'))['sha256'], _sha256_bytes(b'NEW-IMAGE-B26-09'))
            self.assertFalse((tmp / '.FluxMarkdown.dmg.pub-intent.json').exists())

        # B26-10: Failing intent unlink AFTER receipt placement keeps committed DMG+receipt pair intact; retry performs cleanup only!
        for has_old in (True, False):
            with tempfile.TemporaryDirectory(prefix='flux-b26-10-') as d:
                tmp = Path(d)
                dst = tmp / 'FluxMarkdown.dmg'
                staged = tmp / 'staged.dmg'
                receipt = tmp / 'receipt.json'
                if has_old:
                    dst.write_bytes(b'OLD-DMG-10')
                staged.write_bytes(b'COMMITTED-DMG-10')
                r1 = subprocess.run(
                    [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                    cwd=tmp, input=pub_code,
                    env=_clean_env({'FLUX_TEST_FAIL_DMG_INTENT_UNLINK': '1'}),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r1.returncode, 0)
                self.assertTrue(dst.is_file() and dst.read_bytes() == b'COMMITTED-DMG-10', 'Intent unlink error must NOT roll back committed DMG!')
                self.assertEqual(json.loads(receipt.read_text(encoding='utf-8'))['sha256'], _sha256_bytes(b'COMMITTED-DMG-10'))
                self.assertTrue((tmp / '.FluxMarkdown.dmg.pub-intent.json').is_file())
                live_ino = os.lstat(dst).st_ino

                # Retry with fresh same-content candidate -> performs cleanup ONLY without replacing live_ino!
                staged_retry = tmp / 'staged-retry.dmg'
                staged_retry.write_bytes(b'COMMITTED-DMG-10')
                r2 = subprocess.run(
                    [sys.executable, '-', str(staged_retry), str(dst), _dmg_snap(staged_retry), str(receipt)],
                    cwd=tmp, input=pub_code,
                    env=_clean_env(),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r2.returncode, 0, r2.stderr)
                self.assertEqual(os.lstat(dst).st_ino, live_ino, 'Retry after committed intent unlink must perform cleanup only!')
                self.assertFalse((tmp / '.FluxMarkdown.dmg.pub-intent.json').exists())

        # B26-11: FLUX_DMG_DIGEST_OUT rejects prep-intent-v*.json, own .pub-intent.json, and non-receipt files!
        with tempfile.TemporaryDirectory(prefix='flux-b26-11-') as d:
            tmp = Path(d)
            (tmp / 'build/artifacts').mkdir(parents=True)
            prep_intent = tmp / 'build/artifacts/prep-intent-v1.2.3.json'
            prep_intent.write_text('{"version":"1.2.3","step":"prep"}\n', encoding='utf-8')
            dst = tmp / 'build/artifacts/FluxMarkdown.dmg'
            staged = tmp / 'staged.dmg'
            staged.write_bytes(b'DMG-B26-11')
            pub_intent_alias = tmp / 'build/artifacts/.FluxMarkdown.dmg.pub-intent.json'
            non_receipt = tmp / 'build/artifacts/notes.json'
            non_receipt.write_text('{"hello":"world"}\n', encoding='utf-8')

            for bad_receipt in (prep_intent, pub_intent_alias, non_receipt):
                r_bad = subprocess.run(
                    [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(bad_receipt)],
                    cwd=tmp, input=pub_code,
                    env=_clean_env(),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_bad.returncode, 0, f'Must reject digest target {bad_receipt}')
                self.assertFalse(dst.exists())
            self.assertEqual(prep_intent.read_text(encoding='utf-8'), '{"version":"1.2.3","step":"prep"}\n')
            self.assertEqual(non_receipt.read_text(encoding='utf-8'), '{"hello":"world"}\n')
            self.assertFalse(pub_intent_alias.exists())

            # Dedicated receipt path succeeds cleanly
            good_receipt = tmp / 'build/artifacts/.dmg-verified-v1.2.3.json'
            r_good = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(good_receipt)],
                cwd=tmp, input=pub_code,
                env=_clean_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_good.returncode, 0, r_good.stderr)
            self.assertEqual(json.loads(good_receipt.read_text(encoding='utf-8'))['sha256'], _sha256_bytes(b'DMG-B26-11'))

    # MARK: - B26-03 & B26-04: MacPorts unowned intent preservation & post-swap EIO preservation
    def test_b26_03_and_04_macports_intent_ownership_and_post_swap_eio(self):
        mp_txt = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
        rel_txt = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        # Structural checks + real behavioral test for B26-03 via ready/release barrier!
        self.assertIn('intent_installed_by_this_run = True', mp_txt)
        self.assertIn('installed_intent_dev_ino', mp_txt)
        self.assertIn('if tar_replaced and locals().get("tar_inspect_failed") is True:', mp_txt)
        self.assertIn('preserve_ttmp = True', rel_txt)

        # B26-03 live barrier test: place unrelated sentinel at previously absent intent path after preflight ->
        # validation rejects it AND cleanup MUST leave sentinel byte-identical!
        with tempfile.TemporaryDirectory(prefix='flux-b26-03-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            env = _clean_env({'GIT_AUTHOR_NAME': 'T', 'GIT_AUTHOR_EMAIL': 't@t', 'GIT_COMMITTER_NAME': 'T', 'GIT_COMMITTER_EMAIL': 't@t'})
            subprocess.run(['git', 'init', '-b', 'master'], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)
            (repo / 'scripts').mkdir()
            (repo / 'macports').mkdir()
            (repo / 'web-renderer/dist').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'project.yml').write_text('name: FluxMarkdown\n', encoding='utf-8')
            (repo / 'web-renderer/dist/index.html').write_text('<html></html>\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(textwrap.dedent("""\
                # -*- coding: utf-8 -*-
                PortSystem 1.0
                github.setup xykong flux-markdown 1.0.0 v
                checksums rmd160 0000000000000000000000000000000000000000 \\
                          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\
                          size   10
            """), encoding='utf-8')
            subprocess.run(['git', 'add', '-A'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)
            tag_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()
            subprocess.run(['git', 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3'], cwd=repo, env=env, check=True)

            mp_py = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", mp_txt, re.S)[-1]
            staged_tar = tmp / 'staged.tar.gz'
            staged_tar.write_bytes(b'DETERMINISTIC-TARBALL-B26-03')
            final_tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            intent_path = tmp / 'external-intent.json'
            ready_f = tmp / 'ready'
            rel_f = tmp / 'release'

            def _plant_sentinel():
                dl = time.monotonic() + 8.0
                while time.monotonic() < dl and not ready_f.exists():
                    time.sleep(0.01)
                if ready_f.exists():
                    intent_path.write_text('UNRELATED-SENTINEL-MUST-SURVIVE\n', encoding='utf-8')
                    rel_f.write_text('go\n', encoding='utf-8')

            th = threading.Thread(target=_plant_sentinel, daemon=True)
            th.start()
            res = subprocess.run(
                [sys.executable, '-', str(staged_tar), str(final_tar), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                cwd=repo,
                input=mp_py,
                env={
                    **env,
                    'FLUX_PORTFILE_INTENT_OUT': str(intent_path),
                    'FLUX_TEST_MACPORTS_READY_FILE': str(ready_f),
                    'FLUX_TEST_MACPORTS_RELEASE_FILE': str(rel_f),
                },
                capture_output=True, text=True, timeout=30,
            )
            th.join(timeout=5)
            self.assertTrue(ready_f.exists(), f'Exporter never reached staging barrier: {res.stdout + res.stderr}')
            self.assertNotEqual(res.returncode, 0)
            self.assertTrue(intent_path.is_file(), 'Rejected sentinel at FLUX_PORTFILE_INTENT_OUT must NOT be deleted!')
            self.assertEqual(intent_path.read_text(encoding='utf-8'), 'UNRELATED-SENTINEL-MUST-SURVIVE\n')

        # B26-04: In-memory EIO after swap in create_macports_tarball.sh preserves BOTH displaced bytes and new tarball!
        swap_idx = mp_txt.index('if not _rename_swap(tmp_tar, str(final_tarball)):')
        after_swap = mp_txt[swap_idx:swap_idx + 1500]
        self.assertLess(
            after_swap.index('tar_replaced = True'),
            after_swap.index('os.lstat(tmp_tar)'),
            'tar_replaced must be set BEFORE fallible lstat/read_bytes on tmp_tar!',
        )
        self.assertLess(
            after_swap.index('preserve_tmp_tar = True'),
            after_swap.index('Path(tmp_tar).read_bytes()'),
            'preserve_tmp_tar must be set BEFORE fallible read_bytes on tmp_tar!',
        )
        rswap_idx = rel_txt.index('if not _mp_swap(ttmp, str(tarball_path)):')
        after_rswap = rel_txt[rswap_idx:rswap_idx + 1200]
        self.assertLess(
            after_rswap.index('preserve_ttmp = True'),
            after_rswap.index('os.lstat(ttmp)'),
            'preserve_ttmp must be set BEFORE fallible lstat/read_bytes in release.sh resume!',
        )

    # MARK: - B26-05: Second interruption after rollback swap removes verified displaced staged app and preserves foreign app
    def test_b26_05_installer_post_swap_rollback_recovery(self):
        for script_rel in ('scripts/install-flux-markdown.sh', 'scripts/install.sh'):
            for foreign_mode in (False, True):
                with tempfile.TemporaryDirectory(prefix='flux-b26-05-') as d:
                    tmp = Path(os.path.realpath(d))
                    apps = tmp / 'Applications'
                    apps.mkdir()
                    txn_dir = tmp / 'txn'
                    txn_dir.mkdir()
                    stage_prefix = '.flux-install.b26test' if script_rel.endswith('install-flux-markdown.sh') else '.flux-dev-install.b26test'
                    stage_dir = apps / stage_prefix
                    stage_dir.mkdir(mode=0o700)
                    target = _make_fake_app(apps / 'FluxMarkdown.app', version='1.8.0', build='80', sign=True)
                    prev_slot = _make_fake_app(stage_dir / 'previous.app', version='1.9.0', build='90', sign=True)
                    if foreign_mode:
                        (prev_slot / 'Contents/Resources').mkdir(parents=True, exist_ok=True)
                        (prev_slot / 'Contents/Resources/foreign.txt').write_text('FOREIGN-KEEP\n', encoding='utf-8')
                    st_tgt = os.lstat(target)
                    st_prev = os.lstat(prev_slot)
                    st_stage = os.lstat(stage_dir)
                    bak_id = f'{st_tgt.st_dev}:{st_tgt.st_ino}'
                    prev_id = f'{st_prev.st_dev}:{st_prev.st_ino}'
                    staged_id = f'{st_prev.st_dev}:{st_prev.st_ino + 999999}' if foreign_mode else prev_id
                    stage_dir_id = f'{st_stage.st_dev}:{st_stage.st_ino}'

                    noop = tmp / 'noop'
                    noop.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8')
                    noop.chmod(0o755)
                    defaults_shim = tmp / 'defaults-shim'
                    defaults_shim.write_text(
                        '#!/bin/sh\n'
                        'if [ "$1" = "export" ]; then\n'
                        '  echo "Domain com.apple.preferences.extensions.QuickLook does not exist" >&2\n'
                        '  exit 1\n'
                        'fi\n'
                        'exit 0\n',
                        encoding='utf-8',
                    )
                    defaults_shim.chmod(0o755)
                    new_src = _make_fake_app(
                        tmp / 'src/FluxMarkdown.app',
                        version='1.9.1', build='91',
                        exe_body=(
                            '#!/bin/sh\n'
                            'if [ "$1" = "--default-md-state" ]; then echo \'{}\'; exit 0; fi\n'
                            'if [ "$1" = "--repair-quicklook" ]; then exit 0; fi\n'
                            'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then '
                            'printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"; exit 0; fi\n'
                            'exit 0\n'
                        ),
                        sign=True,
                    )
                    if script_rel.endswith('install-flux-markdown.sh'):
                        txn_file = apps / '.flux-install.txn.json'
                        txn_file.write_text(json.dumps({
                            'schema_version': 2,
                            'writer': 'vendor',
                            'phase': 'rollback',
                            'target': str(target),
                            'bundle_pending': False,
                            'reregister_pending': False,
                            'ql_prefs_pending': False,
                            'ql_election_pending': False,
                            'backup': str(prev_slot),
                            'backup_id': bak_id,
                            'rollback_slot': str(stage_dir / 'rollback-recovered.app'),
                            'staged_id': staged_id,
                            'ql_work_dir': '',
                            'ql_change_ledger': '',
                            'user_uid': str(os.getuid()),
                            'initial_target_state': 'present',
                            'stage_dir': str(stage_dir),
                            'stage_dir_id': stage_dir_id,
                            'staged': str(stage_dir / 'FluxMarkdown.app'),
                            'repair_in_progress': False,
                        }), encoding='utf-8')
                        cmd = ['/bin/bash', str(ROOT / script_rel), '--source', str(new_src), '--appdir', str(apps)]
                        extra_env = {
                            'FLUX_DEFAULTS_BIN': str(defaults_shim),
                            'FLUX_LSREGISTER_BIN': str(noop),
                            'FLUX_PLUGINKIT_BIN': str(noop),
                            'FLUX_QL_USER_LOCK_FILE': str(tmp / 'ql.flock'),
                            'FLUX_QL_USER_COMMIT_STATE_FILE': str(tmp / 'ql.state'),
                        }
                    else:
                        # Direct Python recovery snippet check for scripts/install.sh
                        txn_file = apps / '.flux-install.txn.json'
                        txn_file.write_text(json.dumps({
                            'schema_version': 2,
                            'phase': 'rollback',
                            'target': str(target),
                            'bundle_pending': False,
                            'reregister_pending': False,
                            'ql_prefs_pending': False,
                            'ql_election_pending': False,
                            'backup': str(prev_slot),
                            'backup_id': bak_id,
                            'rollback_slot': str(stage_dir / 'rollback-recovered.app'),
                            'staged_id': staged_id,
                            'ql_prefs_snapshot': '',
                            'ql_prefs_marker': '',
                            'ql_election_marker': '',
                            'owner_uid': str(os.getuid()),
                            'user_uid': str(os.getuid()),
                            'initial_target_state': 'present',
                            'stage_dir': str(stage_dir),
                            'stage_dir_id': stage_dir_id,
                            'staged': str(stage_dir / 'FluxMarkdown.app'),
                        }), encoding='utf-8')
                        rec_py = _extract_heredoc(ROOT / script_rel, 'PY_TXN_REC')
                        r_rec = subprocess.run(
                            [sys.executable, '-', str(txn_file), str(target), str(tmp / 'ql.state')],
                            input=rec_py,
                            env=_clean_env(),
                            capture_output=True, text=True, timeout=15,
                        )
                        self.assertEqual(r_rec.returncode, 0, r_rec.stderr)
                        if not foreign_mode:
                            self.assertFalse(prev_slot.exists(), 'Verified displaced staged app at previous.app must be removed on resume!')
                            self.assertFalse(stage_dir.exists(), 'Empty verified stage_dir must be cleaned!')
                            self.assertFalse(txn_file.exists(), 'Rollback journal must be retired once cleaned!')
                        else:
                            self.assertTrue(prev_slot.exists(), 'Foreign replacement at previous.app MUST be preserved untouched!')
                        continue

                    r = subprocess.run(cmd, env=_clean_env(extra_env), capture_output=True, text=True, timeout=30)
                    self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                    if not foreign_mode:
                        self.assertFalse(prev_slot.exists(), 'Vendor installer must remove verified post-swap displaced staged app!')
                        self.assertFalse(stage_dir.exists(), 'Vendor installer must clean verified stage_dir!')
                        self.assertFalse(txn_file.exists(), 'Vendor installer must retire journal after verified cleanup!')
                    else:
                        self.assertTrue(prev_slot.exists(), 'Vendor installer must preserve genuinely foreign previous.app!')

    # MARK: - B26-06, B26-07, B26-08: Remote build deadline under lock, sealed ZIP copy, verified recovery
    def test_b26_06_07_08_remote_build_hardening(self):
        script_txt = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        start_idx = script_txt.index('def _dir_identity_or_none(')
        end_idx = script_txt.index('\ndef _run_remote_build(', start_idx)
        helpers_src = script_txt[start_idx:end_idx]

        # B26-06: Fake clock + flock failing once with 1ms left, advancing 5ms, granting next flock -> MUST exit 124!
        clock = [0.001]
        attempts = [0]

        class _FakeFcntl:
            LOCK_EX = 2
            LOCK_NB = 4
            LOCK_UN = 8

            def flock(self, fd, op):
                if op & self.LOCK_UN:
                    return
                attempts[0] += 1
                if attempts[0] == 1:
                    raise BlockingIOError('held')

        class _FakeTime:
            def sleep(self, dt):
                clock[0] -= 0.005  # advance 5ms past deadline!

        ns_lock = {
            'json': json, 'os': os, 'Path': Path, 'shutil': shutil, 'sys': sys,
            'hashlib': hashlib, 'fcntl': _FakeFcntl(), 'time': _FakeTime(),
            'contextlib': __import__('contextlib'),
            'remaining_budget': lambda: clock[0],
            'timeout_total': 10.0,
        }
        exec(helpers_src, ns_lock)
        with tempfile.TemporaryDirectory(prefix='flux-b26-06-') as d:
            entered = False
            with self.assertRaises(SystemExit) as cm:
                with ns_lock['acquire_promotion_lock'](Path(d)):
                    entered = True
            self.assertEqual(cm.exception.code, 124)
            self.assertFalse(entered, 'Expired lock acquisition must NOT enter promotion critical section!')

        # B26-07: Sealed ZIP extraction structure check (extracts from sealed_zip, verifies before & after ditto)
        self.assertIn("sealed_zip = sealed_dir / 'verified-release-app.zip'", script_txt)
        self.assertIn("run_bounded(['ditto', '-x', '-k', str(sealed_zip), str(extract_dir)])", script_txt)
        self.assertIn('Sealed ZIP snapshot mutated during extraction', script_txt)

        # B26-08: Substituted `prev` inode (both missing-output & candidate-live) AND unexpected sibling -> preserved + fail closed!
        ns_rec = {
            'json': json, 'os': os, 'Path': Path, 'shutil': shutil, 'sys': sys,
            'hashlib': hashlib, 'fcntl': __import__('fcntl'), 'time': time,
            'contextlib': __import__('contextlib'),
            'remaining_budget': lambda: 30.0,
            'timeout_total': 30.0,
        }
        exec(helpers_src, ns_rec)
        recover = ns_rec['_recover_interrupted_promotions']
        dir_id = ns_rec['_dir_identity_or_none']

        # Case 1: Output absent, `prev` replaced with different directory inode -> MUST refuse to promote & preserve both!
        with tempfile.TemporaryDirectory(prefix='flux-b26-08-miss-') as d:
            broot = Path(d)
            stale = broot / '.remote-release-99-stale-abc'
            prev = stale / 'prev'
            prev.mkdir(parents=True)
            (prev / 'marker.txt').write_text('SUBSTITUTED', encoding='utf-8')
            sidecar = broot / '.remote-release-99.promotion.json'
            sidecar.write_text(json.dumps({
                'version': '1.2.3', 'run_id': '99', 'phase': 'placing_candidate',
                'output_dir': str(broot / 'remote-release-99'),
                'displaced_prev': str(prev),
                'stale_dir_dev_ino': dir_id(stale),
                'prev_dev_ino': '999:9999999',
                'candidate_dev_ino': '888:8888888',
            }), encoding='utf-8')
            with self.assertRaises(SystemExit) as cm:
                recover(broot, owner_version='1.2.3')
            self.assertEqual(cm.exception.code, 1)
            self.assertFalse((broot / 'remote-release-99').exists())
            self.assertTrue((prev / 'marker.txt').is_file())
            self.assertTrue(sidecar.is_file())

        # Case 2: Candidate live, `prev` replaced with different inode -> MUST NOT delete substituted `prev`!
        with tempfile.TemporaryDirectory(prefix='flux-b26-08-live-') as d:
            broot = Path(d)
            out_dir = broot / 'remote-release-99'
            _make_fake_app(out_dir / 'FluxMarkdown.app', version='1.2.3')
            stale = broot / '.remote-release-99-stale-abc'
            prev = stale / 'prev'
            prev.mkdir(parents=True)
            (prev / 'marker.txt').write_text('SUBSTITUTED-LIVE', encoding='utf-8')
            sidecar = broot / '.remote-release-99.promotion.json'
            sidecar.write_text(json.dumps({
                'version': '1.2.3', 'run_id': '99', 'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'stale_dir_dev_ino': dir_id(stale),
                'prev_dev_ino': '999:9999999',
                'candidate_dev_ino': dir_id(out_dir),
                'candidate_plist_sha256': _sha256_file(out_dir / 'FluxMarkdown.app/Contents/Info.plist'),
            }), encoding='utf-8')
            with self.assertRaises(SystemExit):
                recover(broot, owner_version='1.2.3')
            self.assertTrue((prev / 'marker.txt').is_file())
            self.assertTrue(sidecar.is_file())

        # Case 3: Unexpected sibling inside stale_parent -> MUST preserve sibling & sidecar!
        with tempfile.TemporaryDirectory(prefix='flux-b26-08-sib-') as d:
            broot = Path(d)
            out_dir = broot / 'remote-release-99'
            _make_fake_app(out_dir / 'FluxMarkdown.app', version='1.2.3')
            stale = broot / '.remote-release-99-stale-abc'
            prev = stale / 'prev'
            prev.mkdir(parents=True)
            sib = stale / 'unexpected-keep.txt'
            sib.write_text('KEEP-ME', encoding='utf-8')
            sidecar = broot / '.remote-release-99.promotion.json'
            sidecar.write_text(json.dumps({
                'version': '1.2.3', 'run_id': '99', 'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'stale_dir_dev_ino': dir_id(stale),
                'prev_dev_ino': dir_id(prev),
                'candidate_dev_ino': dir_id(out_dir),
                'candidate_plist_sha256': _sha256_file(out_dir / 'FluxMarkdown.app/Contents/Info.plist'),
            }), encoding='utf-8')
            with self.assertRaises(SystemExit):
                recover(broot, owner_version='1.2.3')
            self.assertTrue(sib.is_file() and sib.read_text(encoding='utf-8') == 'KEEP-ME')
            self.assertTrue(sidecar.is_file())

    # MARK: - B26-12: Explicit --portfile-commit P without --target-commit checks Portfile against HEAD!
    def test_b26_12_release_manifest_explicit_portfile_commit_compares_head(self):
        rm_mod = _load_py_module(ROOT / 'scripts/release-manifest.py', 'rm_b26_12')
        with tempfile.TemporaryDirectory(prefix='flux-b26-12-') as d:
            repo = Path(d)
            env = _clean_env({'GIT_AUTHOR_NAME': 'T', 'GIT_AUTHOR_EMAIL': 't@t', 'GIT_COMMITTER_NAME': 'T', 'GIT_COMMITTER_EMAIL': 't@t'})
            subprocess.run(['git', 'init', '-b', 'master'], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)
            (repo / 'macports').mkdir()
            (repo / 'build/artifacts/v1.2.3').mkdir(parents=True)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n## v1.2.3\n', encoding='utf-8')
            tar_bytes = b'FAKE-TAR-BYTES-B26-12'
            tar_sha = _sha256_bytes(tar_bytes)
            tar_rmd = rm_mod.compute_rmd160(tar_bytes)
            tar_sz = len(tar_bytes)
            (repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').write_bytes(tar_bytes)
            dmg_bytes = b'FAKE-DMG-B26-12'
            (repo / 'build/artifacts/v1.2.3/FluxMarkdown.dmg').write_bytes(dmg_bytes)
            notes_bytes = b'# v1.2.3\n'
            (repo / 'release_notes_tmp.md').write_bytes(notes_bytes)
            (repo / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.0.0 v\nchecksums rmd160 {tar_rmd} sha256 {tar_sha} size {tar_sz}\n',
                encoding='utf-8',
            )
            subprocess.run(['git', 'add', '.version', 'CHANGELOG.md', 'macports/Portfile'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'tag commit'], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)
            tag_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()
            subprocess.run(['git', 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3'], cwd=repo, env=env, check=True)

            # Commit P: valid derived Portfile for 1.2.3
            (repo / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.2.3 v\nchecksums rmd160 {tar_rmd} sha256 {tar_sha} size {tar_sz}\n',
                encoding='utf-8',
            )
            subprocess.run(['git', 'add', 'macports/Portfile'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'portfile P'], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)
            p_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()

            # Commit Q: later Portfile-only commit altering Portfile bytes
            (repo / 'macports/Portfile').write_text(
                f'# altered\ngithub.setup xykong flux-markdown 1.2.3 v\nchecksums rmd160 {tar_rmd} sha256 {tar_sha} size {tar_sz}\n',
                encoding='utf-8',
            )
            subprocess.run(['git', 'add', 'macports/Portfile'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'portfile Q'], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)

            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3', 'tag': 'v1.2.3', 'commit': tag_oid,
                'notes_sha256': _sha256_bytes(notes_bytes),
                'changelog_sha256': _sha256_file(repo / 'CHANGELOG.md'),
            }), encoding='utf-8')

            # Writing with explicit --portfile-commit P (no --target-commit) while HEAD=Q MUST fail BEFORE writing!
            r_fail = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write', '--portfile-commit', p_oid],
                cwd=repo, env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_fail.returncode, 0)
            self.assertFalse((repo / 'build/artifacts/release-manifest-v1.2.3.json').exists())

            # With HEAD back at P (equal bytes), write then immediate verify succeeds!
            subprocess.run(['git', 'reset', '--hard', p_oid], cwd=repo, env=env, check=True, stdout=subprocess.DEVNULL)
            r_ok = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write', '--portfile-commit', p_oid],
                cwd=repo, env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            r_ver = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify'],
                cwd=repo, env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ver.returncode, 0, r_ver.stderr)

    # MARK: - B26-13: Archive-only release reconciliation persists unresolved IDs into new journal
    def test_b26_13_delete_release_preserves_archive_only_unresolved_ids(self):
        scan_code = _extract_heredoc(ROOT / 'scripts/delete_release.sh', 'PY_PRIOR_UNRES')
        upd_code = _extract_heredoc(ROOT / 'scripts/delete_release.sh', 'PY_DEL_REC')
        with tempfile.TemporaryDirectory(prefix='flux-b26-13-') as d:
            tmp = Path(d)
            rec_p = tmp / 'delete-recovery-xykong-flux-markdown-v1.2.3.json'
            leg_p = tmp / 'delete-recovery-v1.2.3.json'
            arch_p = tmp / 'delete-recovery-xykong-flux-markdown-v1.2.3-1700000000.json'
            arch_p.write_text(json.dumps({
                'repo': 'xykong/flux-markdown', 'version': '1.2.3', 'tag': 'v1.2.3',
                'release_id': 17, 'unresolved_release_ids': [17, 29],
                'reconciled_release_ids': [],
                'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
            }), encoding='utf-8')
            r_scan1 = subprocess.run(
                [sys.executable, '-', str(rec_p), str(leg_p), 'xykong/flux-markdown', '1.2.3', 'xykong-flux-markdown', ''],
                input=scan_code, capture_output=True, text=True, check=True,
            )
            self.assertIn('ID:17', r_scan1.stdout)
            self.assertIn('ID:29', r_scan1.stdout)
            self.assertNotIn('MISSING_ID', r_scan1.stdout)

            # Write initial-plan journal with FLUX_ALL_UNRESOLVED_RELEASE_IDS=17,29 (simulating stop before readback!)
            r_upd = subprocess.run(
                [sys.executable, '-', str(rec_p), str(leg_p), 'xykong-flux-markdown', '1.2.3', 'v1.2.3', 'xykong/flux-markdown',
                 '', '', '', '', '', '', '', 'unknown', 'pending', 'pending', 'att1', 'initial-plan'],
                input=upd_code,
                env=_clean_env({'FLUX_ALL_UNRESOLVED_RELEASE_IDS': '17,29', 'FLUX_ALL_RECONCILED_RELEASE_IDS': ''}),
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(r_upd.returncode, 0)
            written = json.loads(rec_p.read_text(encoding='utf-8'))
            self.assertEqual(written['unresolved_release_ids'], [17, 29])

            # Next scan MUST NOT emit MISSING_ID and MUST still expose 17 and 29!
            r_scan2 = subprocess.run(
                [sys.executable, '-', str(rec_p), str(leg_p), 'xykong/flux-markdown', '1.2.3', 'xykong-flux-markdown', ''],
                input=scan_code, capture_output=True, text=True, check=True,
            )
            self.assertIn('ID:17', r_scan2.stdout)
            self.assertIn('ID:29', r_scan2.stdout)
            self.assertNotIn('MISSING_ID', r_scan2.stdout)

    # MARK: - B26-14 & B26-15: Appcast inherited XML namespaces & receipt fallback durability
    def test_b26_14_and_15_appcast_namespaces_and_receipt_fallback(self):
        wa = _load_py_module(ROOT / 'scripts/write-appcast-item.py', 'wa_b26_14_15')

        # B26-14: Historical item with inherited xmlns:dc and alternate Sparkle prefix `sp` in CRLF feed!
        with tempfile.TemporaryDirectory(prefix='flux-b26-14-') as d:
            tmp = Path(d)
            feed = tmp / 'appcast.xml'
            base = tmp / 'baseline.xml'
            hist_item = (
                '        <item>\r\n'
                '            <title>Version 1.0.10</title>\r\n'
                '            <dc:creator>Alice</dc:creator>\r\n'
                '            <sp:version>10</sp:version>\r\n'
                '            <sp:shortVersionString>1.0.10</sp:shortVersionString>\r\n'
                '            <link>https://github.com/xykong/flux-markdown/releases/tag/v1.0.10</link>\r\n'
                '            <pubDate>Mon, 01 Jan 2026 00:00:00 +0000</pubDate>\r\n'
                '            <description><![CDATA[<p>Old</p>]]></description>\r\n'
                '            <sp:minimumSystemVersion>11.0</sp:minimumSystemVersion>\r\n'
                '            <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.0.10/FluxMarkdown.dmg" length="100" type="application/octet-stream" sp:edSignature="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="/>\r\n'
                '        </item>'
            )
            xml_in = (
                '<?xml version="1.0" encoding="utf-8"?>\r\n'
                '<rss version="2.0" xmlns:sp="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">\r\n'
                '    <channel>\r\n'
                '        <title>FluxMarkdown</title>\r\n'
                '        <language>en</language>\r\n\r\n'
                + hist_item + '\r\n'
                '    </channel>\r\n'
                '</rss>\r\n'
            )
            feed.write_bytes(xml_in.encode('utf-8'))
            base.write_bytes(xml_in.encode('utf-8'))
            new_item = (
                '        <item>\n'
                '            <title>Version 1.1.11</title>\n'
                '            <sp:version>11</sp:version>\n'
                '            <sp:shortVersionString>1.1.11</sp:shortVersionString>\n'
                '            <link>https://github.com/xykong/flux-markdown/releases/tag/v1.1.11</link>\n'
                '            <pubDate>Tue, 02 Jan 2026 00:00:00 +0000</pubDate>\n'
                '            <description><![CDATA[<p>New</p>]]></description>\n'
                '            <sp:minimumSystemVersion>11.0</sp:minimumSystemVersion>\n'
                '            <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.1.11/FluxMarkdown.dmg" length="200" type="application/octet-stream" sp:edSignature="BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=="/>\n'
                '        </item>'
            )
            from unittest import mock as _mock
            isolated_env = {
                k: v for k, v in os.environ.items()
                if not k.startswith('APPCAST_') and not k.startswith('FLUX_TEST_APPCAST_')
            }
            with _mock.patch.dict(os.environ, isolated_env, clear=True):
                wa.write_item(feed, '1.1.11', new_item, max_items=15)
                out_txt = feed.read_bytes().decode('utf-8')
                self.assertIn(hist_item, out_txt, 'Historical item with dc:creator & sp: prefix must survive byte-for-byte!')
                wa.verify_baseline_diff(feed, base, '1.1.11', max_items=15, require_target=True)
                wa.prune_file(feed, max_items=1)
            self.assertNotIn('1.0.10', feed.read_text(encoding='utf-8'))

        # B26-15: Fallback receipt placement records durable recovery mapping on EIO (displaced read) AND EPERM (candidate link), and retry reconciles!
        for inject_mode in ('eio_read', 'eperm_link'):
            with tempfile.TemporaryDirectory(prefix=f'flux-b26-15-{inject_mode}-') as d:
                tmp = Path(d)
                appcast = tmp / 'appcast.xml'
                appcast.write_text('<rss/>', encoding='utf-8')
                receipt = tmp / 'appcast.sha256'
                old_sha = 'a' * 64
                new_sha = 'b' * 64
                receipt.write_text(old_sha + '\n', encoding='utf-8')
                snap = wa._snapshot_digest_output(appcast, receipt)
                orig_link = wa.os.link
                orig_read_bytes = Path.read_bytes
                link_calls = [0]

                def _patched_link(src_p, dst_p):
                    link_calls[0] += 1
                    if inject_mode == 'eperm_link' and link_calls[0] >= 2:
                        raise PermissionError(1, 'EPERM injected')
                    return orig_link(src_p, dst_p)

                def _patched_read_bytes(self_p):
                    if inject_mode == 'eio_read' and '.displaced.' in self_p.name:
                        raise OSError(5, 'EIO injected')
                    return orig_read_bytes(self_p)

                old_disable = os.environ.get('FLUX_TEST_DISABLE_RENAME_SWAP')
                os.environ['FLUX_TEST_DISABLE_RENAME_SWAP'] = '1'
                wa.os.link = _patched_link
                Path.read_bytes = _patched_read_bytes
                try:
                    with self.assertRaises(ValueError):
                        wa._atomic_publish_checked_digest(receipt, new_sha, snap)
                finally:
                    wa.os.link = orig_link
                    Path.read_bytes = orig_read_bytes
                    if old_disable is None:
                        os.environ.pop('FLUX_TEST_DISABLE_RENAME_SWAP', None)
                    else:
                        os.environ['FLUX_TEST_DISABLE_RENAME_SWAP'] = old_disable

                rec_map = wa._receipt_recovery_path(receipt)
                self.assertTrue(rec_map.is_file(), f'{inject_mode}: durable recovery mapping must exist!')
                info = json.loads(rec_map.read_text(encoding='utf-8'))
                self.assertEqual(info['appcast_sha256'], new_sha)
                self.assertEqual(info['prior_sha256'], old_sha)
                preserved = Path(info['displaced_path'])
                self.assertTrue(preserved.is_file(), f'{inject_mode}: prior receipt must be recoverable at recorded path {preserved}!')
                self.assertEqual(preserved.read_text(encoding='utf-8').strip(), old_sha)

                # Retry reconciles cleanly and cleans up recovery mapping + displaced backup!
                snap2 = wa._snapshot_digest_output(appcast, receipt)
                wa._atomic_publish_checked_digest(receipt, new_sha, snap2)
                self.assertEqual(receipt.read_text(encoding='utf-8').strip(), new_sha)
                self.assertFalse(rec_map.exists())

    # MARK: - B26-16 & B26-17: MacPorts resume exchange displaced-original cleanup & journaled quarantine resume
    def test_b26_16_and_17_macports_resume_cleanup_hardening(self):
        rel_txt = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        # Structural + full disposable repo behavioral tests for B26-16 & B26-17!
        self.assertIn("exp_intent['cleanup_phase'] = 'quarantining'", rel_txt)
        self.assertIn("exp_intent['cleanup_quarantine_paths'] = planned_q_paths", rel_txt)
        self.assertIn("exp_intent['cleanup_phase'] = 'retiring'", rel_txt)

        rm_mod = _load_py_module(ROOT / 'scripts/release-manifest.py', 'rm_b26_16_17')
        # Extract the exact MacPorts resume reconciliation block from scripts/release.sh (`if dirty_paths == {'macports/Portfile'}:`)
        resume_start = rel_txt.index("if dirty_paths == {'macports/Portfile'}:")
        resume_end = rel_txt.index("\n        else:\n", resume_start)
        resume_block = rel_txt[resume_start:resume_end]

        def _setup_resume_repo(base: Path, *, exchange_original_at_staged: bool, wrong_inode: bool = False):
            env = _clean_env({'GIT_AUTHOR_NAME': 'T', 'GIT_AUTHOR_EMAIL': 't@t', 'GIT_COMMITTER_NAME': 'T', 'GIT_COMMITTER_EMAIL': 't@t'})
            subprocess.run(['git', 'init', '-b', 'master'], cwd=base, env=env, check=True, stdout=subprocess.DEVNULL)
            (base / 'scripts').mkdir()
            (base / 'macports').mkdir()
            (base / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/release-manifest.py', base / 'scripts/release-manifest.py')
            (base / '.version').write_text('1.2.3\n', encoding='utf-8')
            orig_pf = (
                'PortSystem 1.0\n'
                'github.setup xykong flux-markdown 1.0.0 v\n'
                'checksums rmd160 0000000000000000000000000000000000000000 \\\n'
                '          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n'
                '          size   10\n'
            ).encode('utf-8')
            (base / 'macports/Portfile').write_bytes(orig_pf)
            subprocess.run(['git', 'add', '-A'], cwd=base, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'v1.2.3'], cwd=base, env=env, check=True, stdout=subprocess.DEVNULL)
            tag_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=base, env=env, text=True).strip()
            subprocess.run(['git', 'tag', '-a', 'v1.2.3', '-m', 'v1.2.3'], cwd=base, env=env, check=True)

            old_tar_bytes = b'OLD-TARBALL-BYTES-B26-16'
            new_tar_bytes = b'NEW-TARBALL-BYTES-B26-16'
            new_sha = _sha256_bytes(new_tar_bytes)
            new_rmd = rm_mod.compute_rmd160(new_tar_bytes)
            new_sz = len(new_tar_bytes)
            old_cwd = os.getcwd()
            os.chdir(base)
            try:
                derived_pf = rm_mod.derive_expected_portfile_bytes(tag_commit, '1.2.3', new_rmd, new_sha, new_sz)
            finally:
                os.chdir(old_cwd)
            (base / 'macports/Portfile').write_bytes(derived_pf)
            displaced_pf = base / 'macports/.Portfile.displaced.tmp'
            displaced_pf.write_bytes(orig_pf)
            dpf_st = os.lstat(displaced_pf)
            final_tar = base / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            final_tar.write_bytes(new_tar_bytes)
            staged_tar = base / 'build/artifacts/.FluxMarkdown-1.2.3-macports-source.tar.gz.tmp'
            staged_tar.write_bytes(old_tar_bytes if exchange_original_at_staged else new_tar_bytes)
            st_st = os.lstat(staged_tar)
            orig_tar_dev_ino = f'{st_st.st_dev}:{st_st.st_ino + 777777}' if wrong_inode else f'{st_st.st_dev}:{st_st.st_ino}'
            (base / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({'version': '1.2.3', 'commit': tag_commit}), encoding='utf-8')
            intent_p = base / 'build/artifacts/.portfile-export-intent-v1.2.3.json'
            intent_p.write_text(json.dumps({
                'version': '1.2.3',
                'original_portfile_sha256': _sha256_bytes(orig_pf),
                'original_portfile_dev_ino': f'{dpf_st.st_dev}:{dpf_st.st_ino}',
                'rendered_portfile_sha256': _sha256_bytes(derived_pf),
                'displaced_portfile_path': str(displaced_pf),
                'final_tarball_path': str(final_tar),
                'staged_tarball_path': str(staged_tar),
                'staged_tarball_sha256': new_sha,
                'staged_tarball_rmd160': new_rmd,
                'staged_tarball_size': new_sz,
                'original_tarball_dev_ino': orig_tar_dev_ino,
                'original_tarball_sha256': _sha256_bytes(old_tar_bytes),
                'had_existing_tar': True,
            }), encoding='utf-8')
            return env, tag_commit, final_tar, staged_tar, displaced_pf, intent_p, new_tar_bytes

        driver = textwrap.dedent("""\
            import hashlib, json, os, re, subprocess, sys
            from pathlib import Path
            cur_ver = '1.2.3'
            dirty_paths = {'macports/Portfile'}
            head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
            def check_index_matches_worktree(_p, _b): pass
        """) + resume_block + "\n        print('RECONCILED_OK')\n"

        # B26-16 positive: displaced original tarball at staged_tarball_path with exact (dev:ino, sha256) succeeds!
        with tempfile.TemporaryDirectory(prefix='flux-b26-16-ok-') as d:
            repo = Path(d)
            env, _, final_tar, staged_tar, displaced_pf, intent_p, new_tar_bytes = _setup_resume_repo(repo, exchange_original_at_staged=True)
            r = subprocess.run([sys.executable, '-'], cwd=repo, input=driver, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('RECONCILED_OK', r.stdout)
            self.assertEqual(final_tar.read_bytes(), new_tar_bytes)
            self.assertFalse(staged_tar.exists())
            self.assertFalse(displaced_pf.exists())
            self.assertFalse(intent_p.exists())

        # B26-16 negative control: wrong inode at staged_tarball_path MUST fail closed & preserve staged_tar!
        with tempfile.TemporaryDirectory(prefix='flux-b26-16-bad-') as d:
            repo = Path(d)
            env, _, _, staged_tar, _, intent_p, _ = _setup_resume_repo(repo, exchange_original_at_staged=True, wrong_inode=True)
            r = subprocess.run([sys.executable, '-'], cwd=repo, input=driver, env=env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r.returncode, 0)
            self.assertTrue(staged_tar.is_file())
            self.assertTrue(intent_p.is_file())

        # B26-17: Interrupt right after moving displaced Portfile to quarantine, then resume cleanly!
        with tempfile.TemporaryDirectory(prefix='flux-b26-17-') as d:
            repo = Path(d)
            env, _, final_tar, staged_tar, displaced_pf, intent_p, new_tar_bytes = _setup_resume_repo(repo, exchange_original_at_staged=False)
            r1 = subprocess.run(
                [sys.executable, '-'], cwd=repo, input=driver,
                env={**env, 'FLUX_TEST_MACPORTS_RESUME_EXIT_AFTER_FIRST_QUARANTINE_MOVE': '1'},
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r1.returncode, 137)
            self.assertFalse(displaced_pf.exists(), 'Displaced Portfile was moved into quarantine before crash')
            self.assertTrue(intent_p.is_file(), 'Intent must survive crash with journaled quarantine path!')
            r2 = subprocess.run([sys.executable, '-'], cwd=repo, input=driver, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn('RECONCILED_OK', r2.stdout)
            self.assertEqual(final_tar.read_bytes(), new_tar_bytes)
            self.assertFalse(intent_p.exists())

    # MARK: - B26-18: Homebrew resume rejects executable-bit change on BOTH first and second attempts (zero commits/pushes)
    def test_b26_18_homebrew_resume_rejects_executable_bit_change_on_repeated_attempts(self):
        with tempfile.TemporaryDirectory(prefix='flux-b26-18-') as d:
            tmp = Path(d)
            env = _clean_env({'GIT_AUTHOR_NAME': 'T', 'GIT_AUTHOR_EMAIL': 't@t', 'GIT_COMMITTER_NAME': 'T', 'GIT_COMMITTER_EMAIL': 't@t'})
            repo = tmp / 'flux-markdown'
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            shutil.copy2(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            dmg_stage = tmp / 'dmg-stage'
            dmg_stage.mkdir()
            _make_fake_app(dmg_stage / 'FluxMarkdown.app', version='1.2.3', build='3', sign=True)
            shutil.copy2(ROOT / 'scripts/install-flux-markdown.sh', dmg_stage / 'install-flux-markdown.sh')
            (dmg_stage / 'install-flux-markdown.sh').chmod(0o755)
            dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-quiet', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_stage), '-ov', '-format', 'UDZO', str(dmg)],
                check=True, capture_output=True,
            )
            dmg_sha = _sha256_file(dmg)

            remote = tmp / 'remote.git'
            subprocess.run(['git', 'init', '--bare', str(remote)], env=env, check=True, stdout=subprocess.DEVNULL)
            tap = tmp / 'homebrew-tap'
            tap.mkdir()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=tap, env=env, check=True, stdout=subprocess.DEVNULL)
            subprocess.run(['git', 'config', 'core.filemode', 'true'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'remote', 'add', 'origin', str(remote)], cwd=tap, env=env, check=True)
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text(
                'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\nend\n',
                encoding='utf-8',
            )
            (tap / 'Drafts/flux-markdown-official.rb').write_text(
                'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  name "FluxMarkdown"\n  livecheck do\n    url :stable\n  end\n  app "FluxMarkdown.app"\nend\n',
                encoding='utf-8',
            )
            subprocess.run(['git', 'add', '-A'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=tap, env=env, check=True, stdout=subprocess.DEVNULL)
            subprocess.run(['git', 'push', 'origin', 'master'], cwd=tap, env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            base_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=tap, env=env, text=True).strip()

            # Step 1: Non-interactive update writes handoff (exit 2)
            hb_env = {
                **env,
                'CI': '1',
                'HOMEBREW_TAP_DIR': str(tap),
                'FLUX_ALLOW_LOCAL_TAP_ORIGIN': '1',
                'FLUX_DMG_PATH': str(dmg),
                'FLUX_EXPECTED_DMG_SHA256': dmg_sha,
            }
            r_handoff = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=repo, env=hb_env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_handoff.returncode, 2, r_handoff.stdout + r_handoff.stderr)

            # Mutate ONLY executable bit on Casks/flux-markdown.rb to 0755!
            os.chmod(tap / 'Casks/flux-markdown.rb', 0o755)
            # Run --resume-manual TWICE -> BOTH must fail with ZERO commits and ZERO pushes!
            for attempt in (1, 2):
                r_res = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '--resume-manual', '1.2.3'],
                    cwd=repo, env=hb_env, capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_res.returncode, 0, f'Attempt {attempt} must reject 100755 worktree mode!')
                cur_head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=tap, env=env, text=True).strip()
                rem_head = subprocess.check_output(['git', 'rev-parse', 'refs/heads/master'], cwd=remote, env=env, text=True).strip()
                self.assertEqual(cur_head, base_oid, f'Attempt {attempt} must NOT create a local commit with 100755!')
                self.assertEqual(rem_head, base_oid, f'Attempt {attempt} must NOT push!')

    # MARK: - B26-19: Homebrew finalization rejects manifest or receipt replaced during remote readback
    def test_b26_19_finalize_homebrew_rejects_superseded_manifest_or_receipt(self):
        fin_py = _extract_heredoc(ROOT / 'scripts/publish-release.sh', 'PY_FINALIZE_HB')
        for replace_target in ('manifest', 'receipt'):
            with tempfile.TemporaryDirectory(prefix=f'flux-b26-19-{replace_target}-') as d:
                tmp = Path(d)
                env = _clean_env({'GIT_AUTHOR_NAME': 'T', 'GIT_AUTHOR_EMAIL': 't@t', 'GIT_COMMITTER_NAME': 'T', 'GIT_COMMITTER_EMAIL': 't@t'})
                art = tmp / 'artifacts'
                art.mkdir()
                remote = tmp / 'remote.git'
                subprocess.run(['git', 'init', '--bare', str(remote)], env=env, check=True, stdout=subprocess.DEVNULL)
                tap = tmp / 'tap'
                tap.mkdir()
                subprocess.run(['git', 'init', '-b', 'master'], cwd=tap, env=env, check=True, stdout=subprocess.DEVNULL)
                subprocess.run(['git', 'remote', 'add', 'origin', str(remote)], cwd=tap, env=env, check=True)
                dmg_sha = 'c' * 64
                (tap / 'Casks').mkdir()
                (tap / 'Drafts').mkdir()
                tap_body = f'cask "flux-markdown" do\n  version "1.2.3"\n  sha256 "{dmg_sha}"\nend\n'.encode('utf-8')
                off_body = f'cask "flux-markdown" do\n  version "1.2.3"\n  sha256 "{dmg_sha}"\nend\n'.encode('utf-8')
                (tap / 'Casks/flux-markdown.rb').write_bytes(tap_body)
                (tap / 'Drafts/flux-markdown-official.rb').write_bytes(off_body)
                subprocess.run(['git', 'add', '-A'], cwd=tap, env=env, check=True)
                subprocess.run(['git', 'commit', '-m', 'v1.2.3'], cwd=tap, env=env, check=True, stdout=subprocess.DEVNULL)
                subprocess.run(['git', 'push', 'origin', 'master'], cwd=tap, env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                rem_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=tap, env=env, text=True).strip()

                mf_p = art / 'release-manifest-v1.2.3.json'
                mf_p.write_text(json.dumps({'version': '1.2.3', 'dmg_path': 'build/artifacts/FluxMarkdown.dmg', 'sha256': {'build/artifacts/FluxMarkdown.dmg': dmg_sha}}), encoding='utf-8')
                mf_sha = _sha256_file(mf_p)
                rec_p = art / 'homebrew-verified-v1.2.3.json'
                rec_p.write_text(json.dumps({
                    'version': '1.2.3', 'tap_repo': 'xykong/homebrew-tap',
                    'canonical_origin_verified': True, 'local_test_origin': False,
                    'manifest_sha256': mf_sha, 'dmg_sha256': dmg_sha,
                    'remote_master_oid': rem_oid,
                    'rendered_tap_sha256': _sha256_bytes(tap_body),
                    'rendered_official_sha256': _sha256_bytes(off_body),
                }), encoding='utf-8')
                cp_p = art / 'publication-checkpoint-v1.2.3.json'
                cp_orig = json.dumps({'version': '1.2.3', 'manifest_sha256': mf_sha, 'github': 'complete', 'sparkle': 'complete', 'homebrew': 'pending'})
                cp_p.write_text(cp_orig, encoding='utf-8')
                st_p = art / 'publication-status-v1.2.3.txt'
                st_p.write_text('github=complete sparkle=complete homebrew=pending (v1.2.3)\n', encoding='utf-8')

                # Shim `git` so `git fetch` mutates manifest or receipt mid-flight!
                fake_bin = tmp / 'bin'
                fake_bin.mkdir()
                real_git = shutil.which('git')
                target_to_mutate = mf_p if replace_target == 'manifest' else rec_p
                git_shim = fake_bin / 'git'
                git_shim.write_text(textwrap.dedent(f"""\
                    #!/bin/sh
                    for arg in "$@"; do
                      if [ "$arg" = "fetch" ]; then
                        printf '{{"version":"1.2.3","superseded":true}}\\n' > "{target_to_mutate}"
                      fi
                    done
                    exec "{real_git}" "$@"
                """), encoding='utf-8')
                git_shim.chmod(0o755)

                r = subprocess.run(
                    [sys.executable, '-', str(art), '1.2.3', str(tap), 'xykong/homebrew-tap'],
                    input=fin_py,
                    env={**env, 'PATH': f"{fake_bin}:{env.get('PATH', '/usr/bin:/bin')}"},
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r.returncode, 0, f'Replacing {replace_target} during fetch must fail finalization!')
                self.assertEqual(json.loads(cp_p.read_text(encoding='utf-8'))['homebrew'], 'pending')
                self.assertIn('homebrew=pending', st_p.read_text(encoding='utf-8'))

    # MARK: - B26-20: Replaying manual delivered decision for A never skips unseen notification B
    def test_b26_20_feishu_upstream_watch_replay_decision_cannot_skip_new_notification(self):
        js = textwrap.dedent("""\
            const assert = require('node:assert/strict');
            const w = require('./scripts/feishu-upstream-watch.cjs');
            const issue = { number: 5412, title: 'T', state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' };
            const cA = { id: 10, body: 'Msg A', updated_at: '2026-12-22T01:00:00Z', user: { login: 'u' }, html_url: issue.html_url + '#issuecomment-10' };
            const cB = { id: 10, body: 'Msg B', updated_at: '2026-12-22T02:00:00Z', user: { login: 'u' }, html_url: issue.html_url + '#issuecomment-10' };

            const state = {};
            w.prepareNextDelivery(state, issue, [], () => {}, { allowBaselineInit: true });
            const prepA = w.prepareNextDelivery(state, issue, [cA], () => {}, { allowBaselineInit: false });
            assert.equal(prepA.hasPending, true);
            const genA = String(prepA.generation);
            const idA = prepA.pendingId;
            assert.ok(idA && idA.length >= 16);

            // Acknowledge A while B is available -> prepares B as new pending checkpoint (gen 3, idB != idA)
            const prepB = w.prepareNextDelivery(state, issue, [cB], () => {}, {
              allowBaselineInit: false,
              resolvePending: 'delivered',
              expectedPendingGeneration: genA,
              expectedPendingId: idA,
            });
            assert.equal(prepB.hasPending, true);
            assert.notEqual(prepB.pendingId, idA);
            const snapBeforeReplay = JSON.stringify(state);

            // Simulate interruption before webhook accepts B, then replay A's exact dispatch inputs -> MUST fail & keep B pending!
            assert.throws(
              () => w.prepareNextDelivery(state, issue, [cB], () => {}, {
                allowBaselineInit: false,
                resolvePending: 'delivered',
                expectedPendingGeneration: genA,
                expectedPendingId: idA,
              }),
              /Pending target mismatch/i
            );
            assert.equal(JSON.stringify(state), snapBeforeReplay);
            assert.ok(state.pending && state.pending.pendingId === prepB.pendingId);
            assert.equal(state.comments['10'], cA.updated_at, 'B timestamp/digest must NOT be committed!');
            console.log('OK');
        """)
        r = subprocess.run(['node', '-e', js], cwd=ROOT, capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.strip(), 'OK')

    # MARK: - B26-21: Latched signal beats stop-file in all three supervisors; verify_truncation preserves distinct codes
    def test_b26_21_supervisors_evaluate_latched_signal_before_stop_file(self):
        for rel in ('scripts/diagnose-quicklook-session.sh', 'scripts/diagnose-update.sh', 'scripts/verify_truncation.sh'):
            txt = (ROOT / rel).read_text(encoding='utf-8')
            sig_idx = txt.index('if ($stop_sig)')
            stop_idx = txt.index('if (-e $stop_file)', sig_idx - 200 if sig_idx > 200 else 0)
            self.assertLess(sig_idx, stop_idx, f'{rel}: latched $stop_sig must be evaluated BEFORE -e $stop_file!')
        vt_txt = (ROOT / 'scripts/verify_truncation.sh').read_text(encoding='utf-8')
        self.assertNotIn('$stop_req', vt_txt, 'verify_truncation.sh must latch exact signal number, not boolean $stop_req')
        self.assertIn('$SIG{HUP}  = sub { $stop_sig ||= 1; };', vt_txt)

        # Live behavioral test: send SIGHUP to supervisor, create stop_file right after, assert exit 129 (NOT 0)!
        ql_txt = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
        fn_start = ql_txt.index('start_supervised_bg(){')
        fn_end = ql_txt.index('\n}\n', fn_start) + 3
        fn_src = ql_txt[fn_start:fn_end]
        with tempfile.TemporaryDirectory(prefix='flux-b26-21-') as d:
            tmp = Path(d)
            stop_f = tmp / 'stream.stop'
            out_f = tmp / 'out.log'
            err_f = tmp / 'err.log'
            script = tmp / 'run.sh'
            script.write_text(
                f"#!/bin/bash\n{fn_src}\n"
                f"start_supervised_bg {stop_f} 30 {out_f} {err_f} /bin/sleep 30\n"
                f"spid=$!\n"
                f"sleep 0.25\n"
                f"kill -HUP \"$spid\"\n"
                f": > {stop_f}\n"
                f"rc=0; wait \"$spid\" || rc=$?\n"
                f"echo RC=$rc\n",
                encoding='utf-8',
            )
            r = subprocess.run(['/bin/bash', str(script)], capture_output=True, text=True, timeout=15)
            self.assertIn('RC=129', r.stdout, f'SIGHUP + stop_file must return 129, got: {r.stdout + r.stderr}')

    # MARK: - B26-22: Diagnostic ZIP verification rejects truncated summary copy / failed AWK summarizer
    def test_b26_22_diagnostic_summaries_staged_and_validated(self):
        ql_txt = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
        upd_txt = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        self.assertIn('report_tmp="$raw/report.json.staged.$$"', ql_txt)
        self.assertIn('summary-stage-failed=yes', ql_txt)
        self.assertIn('events_tmp="$raw/events.txt.staged.$$"', upd_txt)
        self.assertIn('eventsSummaryUnavailable=true', upd_txt)

        # Live test on diagnose-update.sh summarize staging: stub AWK to print prefix & fail -> events.txt gets
        # deliberate unavailable record, NEVER the partial prefix!
        with tempfile.TemporaryDirectory(prefix='flux-b26-22-') as d:
            tmp = Path(d)
            bad_awk = tmp / 'bad-awk'
            bad_awk.write_text('#!/bin/sh\necho "format=1"\necho "PARTIAL-TRUNCATED-PREFIX"\nexit 2\n', encoding='utf-8')
            bad_awk.chmod(0o755)
            # Extract summarize + staging block test via bash
            fn_sum_end = upd_txt.index('\nif [ "${1:-}" = --summarize ]; then')
            sum_def = upd_txt[:fn_sum_end]
            stage_start = upd_txt.index('  local events_tmp="$raw/events.txt.staged.$$"')
            stage_end = upd_txt.index('  printf \'artifactHash=', stage_start)
            stage_body = upd_txt[stage_start:stage_end]
            raw = tmp / 'raw'; raw.mkdir()
            safe = tmp / 'safe'; safe.mkdir()
            (raw / 'events.log').write_text('2026-12-22 10:00:00.000 launchd[1]: ok\n', encoding='utf-8')
            runner = tmp / 'run_sum.sh'
            runner.write_text(
                f"#!/bin/bash\n{sum_def}\n"
                f"raw={raw}\nsafe={safe}\nallowed=''\napp=/Applications/FluxMarkdown.app\npackaging_failed=0\n"
                f"run_stage() {{\n{stage_body}\n}}\nrun_stage\n",
                encoding='utf-8',
            )
            r = subprocess.run(['/bin/bash', str(runner)], env=_clean_env({'FLUX_AWK_BIN': str(bad_awk)}), capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            events_txt = (safe / 'events.txt').read_text(encoding='utf-8')
            self.assertNotIn('PARTIAL-TRUNCATED-PREFIX', events_txt)
            self.assertIn('outcome=summary-unavailable', events_txt)
            self.assertIn('eventsSummaryUnavailable=true', (safe / 'session.txt').read_text(encoding='utf-8'))

    # MARK: - B26-23 & B26-24: Renderer asset-closure media queries & CSS escape decoding
    def test_b26_23_and_24_asset_closure_media_queries_and_css_escapes(self):
        ac = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'ac_b26_23_24')

        # B26-23: Reject unitless nonzero width & spaced unit; accept minified queries & unitless 0!
        ok1, err1 = ac._evaluate_screen_media_query('(min-width:600)')
        self.assertFalse(ok1)
        self.assertIsNotNone(err1)
        ok2, err2 = ac._evaluate_screen_media_query('screen and (min-width: 600 px)')
        self.assertFalse(ok2)
        self.assertIsNotNone(err2)
        self.assertEqual(ac._evaluate_screen_media_query('(hover:hover)'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query('(prefers-color-scheme:dark)'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query('(min-width:0)'), (True, None))

        # B26-24: CSS escapes in @import, url(), and unquoted hex-escaped font paths!
        imps1, urls1 = ac._extract_css_local_dependencies(r'@\69mport "missing.css";')
        self.assertEqual(imps1, ['missing.css'])
        self.assertEqual(urls1, [])

        imps2, urls2 = ac._extract_css_local_dependencies(r'src:u\72l(missing.woff2);')
        self.assertEqual(imps2, [])
        self.assertEqual(urls2, ['missing.woff2'])

        imps3, urls3 = ac._extract_css_local_dependencies(r'src:url(\66 ont.woff2);')
        self.assertEqual(imps3, [])
        self.assertEqual(urls3, ['font.woff2'])

        # Strings and comments remain excluded!
        imps4, urls4 = ac._extract_css_local_dependencies('/* @\\69mport "x.css"; */ .a { content: "u\\72l(ghost.svg)"; }')
        self.assertEqual((imps4, urls4), ([], []))

    # MARK: - B26-25, B26-26, B26-29: HTTP EOF header check, exact MathML source preservation, exit code normalization
    def test_b26_25_26_29_math_resource_http_and_exit_codes(self):
        vmh = _load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'vmh_b26')

        # B26-25: Test complete GET, EOF right after req line, EOF after header, interrupted last header!
        def _run_http_bytes(payloads: list[bytes]):
            srv = vmh.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=1.0)
            srv.start_background()
            try:
                for raw in payloads:
                    with socket.create_connection(('127.0.0.1', srv.server_port), timeout=2.0) as s:
                        s.sendall(raw)
                        s.shutdown(socket.SHUT_WR)
                        s.settimeout(0.5)
                        try:
                            s.recv(4096)
                        except OSError:
                            pass
                time.sleep(0.05)
                return vmh.evaluate_observation(srv, drain_timeout=2.0)
            finally:
                srv.shutdown_and_drain(drain_timeout=2.0)

        ok_good, _, errs_good = _run_http_bytes([b'GET /control.svg HTTP/1.1\r\nHost: local\r\n\r\n'])
        self.assertTrue(ok_good, f'Complete GET must pass: {errs_good}')

        for bad_name, bad_raw in (
            ('eof-after-reqline', b'GET /control.svg HTTP/1.1\r\n'),
            ('eof-after-header', b'GET /control.svg HTTP/1.1\r\nHost: local\r\n'),
            ('interrupted-header', b'GET /control.svg HTTP/1.1\r\nHost: loc'),
        ):
            ok_b, _, _ = _run_http_bytes([bad_raw])
            self.assertFalse(ok_b, f'{bad_name} must be rejected as incomplete!')
            # Mix of complete + partial must ALSO fail!
            ok_mix, _, _ = _run_http_bytes([b'GET /control.svg HTTP/1.1\r\nHost: local\r\n\r\n', bad_raw])
            self.assertFalse(ok_mix, f'Mix of complete + {bad_name} must fail!')

        # B26-26: MathML boundary gate rejects filename-only or wrong-case markup; passes exact per-case MathML!
        js_harness = textwrap.dedent("""\
            const fs = require('node:fs');
            const code = fs.readFileSync('./scripts/issue64/math-resource-boundary.js', 'utf8');
            const mode = process.argv[1];
            const resUrl = process.argv[2];
            async function runCase() {
              let lastMd = '';
              global.window = {
                setFeedbackGeneration: () => {},
                renderMarkdown: async (md) => { lastMd = md; },
                waitForExportReady: async () => { if (lastMd.includes('<math')) throw new Error('blocked'); },
              };
              const makeRoot = () => {
                const isRecovery = !lastMd.includes('<math');
                if (isRecovery) {
                  return {
                    querySelectorAll: (sel) => sel === 'mjx-container' ? [{
                      textContent: 'y=2',
                      querySelector: (s) => s === 'mjx-assistive-mml math' ? { getAttribute: () => 'y=2', textContent: 'y=2' } : null,
                    }] : [],
                    querySelector: () => null,
                    textContent: 'y=2',
                  };
                }
                const firstLine = lastMd.split('\\n\\n')[0];
                let errText = firstLine;
                if (mode === 'filename-only') errText = resUrl;
                else if (mode === 'wrong-case') errText = '<math xmlns="http://www.w3.org/1998/Math/MathML"><mglyph src="' + resUrl + '" width="10px" height="10px"/></math>';
                const unsupportedEl = {
                  getAttribute: (a) => a === 'data-math-failure' ? 'unsupported-resource' : null,
                  textContent: errText,
                };
                return {
                  textContent: errText + ' x=1 After',
                  querySelectorAll: (sel) => (sel === '.math-error' || sel === 'mjx-container') ? [{ textContent: 'x=1' }] : [],
                  querySelector: (sel) => {
                    if (sel === 'mglyph,svg image,img') return null;
                    if (sel === '.math-resource-unsupported') return unsupportedEl;
                    if (sel === '.error-feedback-controls [data-feedback-action="inspect"]') return { getAttribute: (a) => a === 'aria-haspopup' ? 'dialog' : null };
                    if (sel === 'h1, h2, h3') return { textContent: 'After' };
                    return null;
                  },
                };
              };
              global.document = {
                getElementById: () => makeRoot(),
                querySelector: (sel) => (!lastMd.includes('<math') ? null : {}),
              };
              const fn = new Function('source', 'return (async () => {\\n' + code + '\\n})();');
              return await fn(JSON.stringify({ mathResourceURL: resUrl }));
            }
            runCase().then(r => { console.log(JSON.stringify(r)); }).catch(e => { console.error(e.message); process.exit(1); });
        """)
        for url in ('issue64-forbidden-math-glyph.svg', 'http://127.0.0.1:9999/issue64-forbidden-math-glyph.svg'):
            r_ok = subprocess.run(['node', '-e', js_harness, 'exact', url], cwd=ROOT, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            vmh.validate_probe_outputs('{"loaded":true}', r_ok.stdout, resource_url=url)

            for bad_mode in ('filename-only', 'wrong-case'):
                r_bad = subprocess.run(['node', '-e', js_harness, bad_mode, url], cwd=ROOT, capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_bad.returncode, 0, f'{bad_mode} with {url} must fail!')

        # B26-29: Negative Python child signal return codes normalize to 128 + signal!
        for sig, expected_rc in ((signal.SIGTERM, 143), (signal.SIGKILL, 137)):
            rc, _, _ = vmh._run_probe_bounded(
                [sys.executable, '-c', f'import os, signal; os.kill(os.getpid(), {int(sig)})'],
                timeout_sec=5.0,
            )
            self.assertEqual(rc, expected_rc)
        pe_txt = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        self.assertIn('if final_rc < 0:\n        raise SystemExit(128 + (-final_rc))', pe_txt)
        self.assertIn('if [ "$ISSUE64_INVALID_EXIT" -eq 123 ] || [ "$ISSUE64_INVALID_EXIT" -eq 124 ] || [ "$ISSUE64_INVALID_EXIT" -eq 125 ] || [ "$ISSUE64_INVALID_EXIT" -gt 128 ]; then', pe_txt)

    # MARK: - B26-27: Hidden/empty CHTML nodes and disjoint family sets are rejected
    def test_b26_27_chtml_font_evidence_rejects_hidden_empty_and_disjoint_sets(self):
        cmp_py = _load_py_module(ROOT / 'scripts/research/issue64-math/compare.py', 'cmp_b26_27')
        # Disjoint sets: MJX-A loaded+used, MJX-B loaded+unused, usedFontFamilies=['MJX-B'] -> MUST FAIL!
        with self.assertRaises(SystemExit):
            cmp_py._verify_font_status(
                [
                    {'family': 'MJX-A', 'status': 'loaded', 'used': True},
                    {'family': 'MJX-B', 'status': 'loaded', 'used': False},
                ],
                'chtml', 'disjoint', used_font_families=['MJX-B'],
            )
        # Positive matching set passes
        cmp_py._verify_font_status(
            [{'family': 'MJX-A', 'status': 'loaded', 'used': True}],
            'chtml', 'matching', used_font_families=['MJX-A'],
        )

        # JS collector test: empty hidden MJX-A node + visible serif text MUST reject; visible glyph MJX-A passes!
        cmp_js = (ROOT / 'scripts/research/issue64-math/compare.js').read_text(encoding='utf-8')
        fn_block = cmp_js[cmp_js.index('function normalizeFontFamily'):cmp_js.index('\nasync function render(')]
        js_test = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const engine = 'chtml';
            let mockFaces = [{{ family: 'MJX-A', status: 'loaded' }}, {{ family: 'serif', status: 'loaded' }}];
            global.document = {{ fonts: mockFaces }};
            global.getComputedStyle = (el, pseudo) => pseudo ? (el._pseudo?.[pseudo] || {{ content: 'none' }}) : el._style;
            {fn_block}

            // 1. Empty hidden MJX-A descendant + visible serif text -> MUST THROW!
            const hiddenEmpty = {{
              _style: {{ display: 'none', visibility: 'visible', opacity: '1', fontFamily: 'MJX-A' }},
              childNodes: [],
              getBoundingClientRect: () => ({{ width: 0, height: 0 }}),
              closest: () => null,
            }};
            const visibleSerif = {{
              _style: {{ display: 'inline', visibility: 'visible', opacity: '1', fontFamily: 'serif, MJX-A' }},
              childNodes: [{{ nodeType: 3, nodeValue: 'x' }}],
              getBoundingClientRect: () => ({{ width: 10, height: 10 }}),
              closest: () => null,
            }};
            assert.throws(
              () => inspectFonts({{ querySelectorAll: () => [hiddenEmpty, visibleSerif] }}),
              /zero expected math font families/i
            );

            // 2. Visible rendered glyph with MJX-A primary face -> PASSES!
            const visibleMath = {{
              _style: {{ display: 'inline-block', visibility: 'visible', opacity: '1', fontFamily: 'MJX-A, serif' }},
              _pseudo: {{ '::before': {{ content: '"\\\\221A"', fontFamily: 'MJX-A' }} }},
              childNodes: [],
              getBoundingClientRect: () => ({{ width: 12, height: 14 }}),
              closest: () => null,
            }};
            const okRes = inspectFonts({{ querySelectorAll: () => [visibleMath] }});
            assert.deepEqual(okRes.usedFontFamilies, ['mjx-a']);
            console.log('OK');
        """)
        r = subprocess.run(['node', '-e', js_test], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.strip(), 'OK')

    # MARK: - B26-28: Physical LF framing blocks all extra str.splitlines() separators
    def test_b26_28_memory_monitor_physical_lf_framing(self):
        pi = _load_py_module(ROOT / 'scripts/research/issue64-math/process_identity.py', 'pi_b26_28')
        for sep in ('\x0b', '\x0c', '\x1c', '\x1d', '\x1e', '\x85', '\u2028', '\u2029'):
            diag = pi.format_js_diagnostic(f'msg{sep}PROBE_WEB_CONTENT_PID 34')
            self.assertIsNone(pi.web_content_pid(diag))
            self.assertEqual(pi.web_content_pid(diag + 'PROBE_WEB_CONTENT_PID 56\n'), 56)

    # MARK: - B26-30: Round 8 installer fixture clears inherited FLUX_QL_USER_COMMIT_STATE_FILE
    def test_b26_30_round8_installer_test_isolates_inherited_commit_state_file(self):
        r8 = _load_py_module(ROOT / 'scripts/tests/round8-scripts-hardening.test.py', 'r8_b26_30')
        with tempfile.TemporaryDirectory(prefix='flux-b26-30-') as d:
            sentinel = Path(d) / 'external-commit.state'
            sentinel.write_text('seq=99\nepoch=12345\n', encoding='utf-8')
            old = os.environ.get('FLUX_QL_USER_COMMIT_STATE_FILE')
            os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(sentinel)
            try:
                env = r8.clean_git_env()
            finally:
                if old is None:
                    os.environ.pop('FLUX_QL_USER_COMMIT_STATE_FILE', None)
                else:
                    os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = old
            self.assertNotEqual(env['FLUX_QL_USER_COMMIT_STATE_FILE'], str(sentinel))
            self.assertEqual(Path(env['FLUX_QL_USER_COMMIT_STATE_FILE']).parent, Path(env['FLUX_QL_USER_LOCK_FILE']).parent)

    # MARK: - B26-32, B26-33, B26-34: Workflow classifier duplicate keys, PR labeler HTML entities, redirect check.cjs
    def test_b26_32_33_34_workflows_and_redirect_hardening(self):
        # B26-32: Duplicate JSON keys in classify-issues.yml produce zero addLabels calls in both orders!
        ci_yml = (ROOT / '.github/workflows/classify-issues.yml').read_text(encoding='utf-8')
        m_ci = re.search(r'script:\s*\|\n((?:            .*\n|\n)+)', ci_yml)
        assert m_ci is not None
        ci_js = textwrap.dedent(m_ci.group(1))
        js_b32 = textwrap.dedent("""\
            const assert = require('node:assert/strict');
            const scriptBody = process.argv[1];
            async function runClassify(rawText) {
              const added = [];
              global.fetch = async () => ({
                ok: true,
                json: async () => ({
                  status: 'completed',
                  output: [{ type: 'message', role: 'assistant', status: 'completed', content: [{ type: 'output_text', text: rawText }] }],
                }),
              });
              process.env.AZURE_OPENAI_ENDPOINT = 'https://example.invalid';
              process.env.AZURE_OPENAI_API_KEY = 'k';
              process.env.ISSUE_TITLE = 'T';
              process.env.ISSUE_BODY = 'B';
              const github = {
                paginate: async () => [{ name: 'bug' }, { name: 'question' }, { name: 'renderer' }],
                rest: {
                  issues: {
                    listLabelsForRepo: () => {},
                    get: async () => ({ data: { title: 'T', body: 'B', labels: [] } }),
                    addLabels: async (arg) => { added.push(...arg.labels); },
                  },
                },
              };
              const context = { repo: { owner: 'xykong', repo: 'flux-markdown' }, payload: { issue: { number: 1 } } };
              const fn = new Function('github', 'context', 'return (async () => {\\n' + scriptBody + '\\n})();');
              await fn(github, context);
              return added;
            }
            (async () => {
              assert.deepEqual(await runClassify('{"type":"bug","type":"question","components":[],"platforms":[]}'), []);
              assert.deepEqual(await runClassify('{"type":"question","type":"bug","components":[],"platforms":[]}'), []);
              assert.deepEqual(await runClassify('{"type":"bug","components":["renderer"],"platforms":[]}'), ['bug', 'renderer']);
              console.log('OK');
            })().catch(e => { console.error(e); process.exit(1); });
        """)
        r32 = subprocess.run(['node', '-e', js_b32, ci_js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r32.returncode, 0, r32.stdout + r32.stderr)
        self.assertEqual(r32.stdout.strip().splitlines()[-1], 'OK')

        # B26-33: Encoded HTML entities (`&rsquo;`, `&nbsp;`, numeric apostrophe) don't break negation clauses!
        lmp_yml = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
        m_lmp = re.search(r'script:\s*\|\n((?:            .*\n|\n)+)', lmp_yml)
        assert m_lmp is not None
        lmp_js = textwrap.dedent(m_lmp.group(1))
        js_b33 = textwrap.dedent("""\
            const assert = require('node:assert/strict');
            const scriptBody = process.argv[1];
            async function runLabel(body) {
              const labeled = [];
              const github = {
                rest: {
                  issues: {
                    get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
                    addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
                  },
                },
              };
              const context = {
                repo: { owner: 'xykong', repo: 'flux-markdown' },
                payload: { pull_request: { number: 700, merged: true, base: { ref: 'master' }, body } },
              };
              const core = { setFailed: (m) => { throw new Error(m); } };
              const fn = new Function('github', 'context', 'core', 'return (async () => {\\n' + scriptBody + '\\n})();');
              await fn(github, context, core);
              return labeled.sort((a, b) => a - b);
            }
            (async () => {
              assert.deepEqual(await runLabel('Doesn&rsquo;t fix #42. Fixes #43.'), [43]);
              assert.deepEqual(await runLabel('Does not&nbsp;fix #42. Fixes #43.'), [43]);
              assert.deepEqual(await runLabel('Doesn&#39;t fix #42. Fixes #43.'), [43]);
              assert.deepEqual(await runLabel('`Doesn&rsquo;t fix #41.` Fixes #43.'), [43]);
              console.log('OK');
            })().catch(e => { console.error(e); process.exit(1); });
        """)
        r33 = subprocess.run(['node', '-e', js_b33, lmp_js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r33.returncode, 0, r33.stdout + r33.stderr)
        self.assertEqual(r33.stdout.strip().splitlines()[-1], 'OK')

        # B26-34: go/check.cjs rejects `language="vbscript"` and `<plaintext>` before VM evaluation!
        with tempfile.TemporaryDirectory(prefix='flux-b26-34-') as d:
            tmp = Path(d)
            shutil.copy2(ROOT / 'go/redirect.js', tmp / 'redirect.js')
            vb_html = tmp / 'vb.html'
            vb_html.write_text('<!doctype html><script language="vbscript" src="redirect.js"></script>', encoding='utf-8')
            pt_html = tmp / 'pt.html'
            pt_html.write_text('<!doctype html><plaintext><script src="redirect.js"></script>', encoding='utf-8')
            ok_html = tmp / 'ok.html'
            ok_html.write_text((ROOT / 'go/index.html').read_text(encoding='utf-8'), encoding='utf-8')
            js_b34 = textwrap.dedent("""\
                const assert = require('node:assert/strict');
                const chk = require('./go/check.cjs');
                assert.throws(() => chk.verifyRedirectPage(process.argv[1]), /language="vbscript"/i);
                assert.throws(() => chk.verifyRedirectPage(process.argv[2]), /No active executable/i);
                chk.verifyRedirectPage(process.argv[3]);
                console.log('OK');
            """)
            r34 = subprocess.run(['node', '-e', js_b34, str(vb_html), str(pt_html), str(ok_html)], cwd=ROOT, capture_output=True, text=True, timeout=15)
            self.assertEqual(r34.returncode, 0, r34.stdout + r34.stderr)
            self.assertEqual(r34.stdout.strip(), 'OK')

    # MARK: - B26-35 & B26-36: Launchctl order-symmetric ambiguity & ps elapsed time range validation
    def test_b26_35_and_36_diagnose_update_launchctl_and_etime_validation(self):
        upd_txt = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')

        # B26-35: Mixed braced root + flat status fields flagged ambiguous in BOTH orders with zero PID!
        l_start = upd_txt.index('/usr/bin/awk -v sample="$sample" -v domain="$domain"')
        l_end = upd_txt.index('\' "$raw/sample-$sample-$domain-$job.txt"', l_start) + 1
        lctl_awk = upd_txt[l_start:l_end].split("'\n", 1)[1][:-1]
        braced = 'gui/501/com.xykong.Markdown-sparkle-updater = {\n  state = waiting\n  pid = 27\n}\n'
        flat = 'state = running\npid = 33\n'
        for order_name, content in (('braced-then-flat', braced + flat), ('flat-then-braced', flat + braced)):
            with tempfile.TemporaryDirectory(prefix='flux-b26-35-') as d:
                tmp = Path(d)
                jf = tmp / 'job.txt'
                pf = tmp / 'pids.txt'
                jf.write_text(content, encoding='utf-8')
                r = subprocess.run(
                    ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater', lctl_awk, str(jf)],
                    env={**os.environ, 'FLUX_AWK_PIDS': str(pf)},
                    capture_output=True, text=True, check=True,
                )
                self.assertIn('launchctlAmbiguous=true', r.stdout, f'{order_name} must report launchctlAmbiguous=true!')
                self.assertFalse(pf.exists(), f'{order_name} must withhold PID attribution!')

        # B26-36: Validate ps elapsed time ranges (`89:99`, `1-25:10:00`, `1-10:00` rejected; boundary valid times accepted!)
        p_start = upd_txt.index('FLUX_AWK_APP="$app" FLUX_AWK_CACHE=')
        p_end = upd_txt.index('\' "$raw/sample-$sample-processes.txt"', p_start) + 1
        proc_awk = upd_txt[p_start:p_end].split("'\n", 1)[1][:-1]
        with tempfile.TemporaryDirectory(prefix='flux-b26-36-') as d:
            tmp = Path(d)
            inp = tmp / 'ps.txt'
            pids = tmp / 'pids.txt'
            host = '/Applications/FluxMarkdown.app/Contents/MacOS/FluxMarkdown'
            inp.write_text(
                f'  11 1 59:59 {host}\n'
                f'  12 1 89:99 {host}\n'
                f'  13 1 23:59:59 {host}\n'
                f'  14 1 1-23:59:59 {host}\n'
                f'  15 1 1-25:10:00 {host}\n'
                f'  16 1 1-10:00 {host}\n',
                encoding='utf-8',
            )
            r = subprocess.run(
                ['/usr/bin/awk', '-v', 'sample=1', proc_awk, str(inp)],
                env={**os.environ, 'FLUX_AWK_APP': '/Applications/FluxMarkdown.app', 'FLUX_AWK_CACHE': '/no/', 'FLUX_AWK_PIDS': str(pids)},
                capture_output=True, text=True, check=True,
            )
            self.assertIn('pid=11 ', r.stdout)
            self.assertIn('pid=13 ', r.stdout)
            self.assertIn('pid=14 ', r.stdout)
            self.assertNotIn('pid=12 ', r.stdout)
            self.assertNotIn('pid=15 ', r.stdout)
            self.assertNotIn('pid=16 ', r.stdout)
            self.assertIn('processRowMalformed=true', r.stdout)
            self.assertEqual(pids.read_text(encoding='utf-8').splitlines(), ['11', '13', '14'])

    # MARK: - B26-31 & B26-37: Swift bounded teardown and feedback unzip timeout coverage exist
    def test_b26_31_and_37_swift_test_harnesses_hardened(self):
        r3_swift = (ROOT / 'Tests/MarkdownTests/Round3SharedAndQuickLookTests.swift').read_text(encoding='utf-8')
        self.assertIn('testB26_31_BoundedChildTeardownReturnsExplicitFailureAndSpawnFailureJoinsWriterA', r3_swift)
        self.assertIn('terminateAndReapBounded', r3_swift)
        ffu_swift = (ROOT / 'Tests/FeedbackFollowUp/main.swift').read_text(encoding='utf-8')
        self.assertIn('waitForBoundedProcess', ffu_swift)
        self.assertIn('late successful reap after deadline must report 124 and timedOut=true', ffu_swift)


if __name__ == '__main__':
    unittest.main()
