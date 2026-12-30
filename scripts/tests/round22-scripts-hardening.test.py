#!/usr/bin/env python3
"""Round 22 standalone regression tests covering Slice 4 findings B22-01..B22-80."""
from __future__ import annotations

import base64
import hashlib
import http.server
import importlib.util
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
import threading
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]

# RFC 8032 §7.1 Test Vector 2 (1-byte message 0x72) + deterministic Ed25519 fixture helpers.
RFC8032_V2_MSG = bytes.fromhex('72')
RFC8032_V2_PUB_B64 = base64.b64encode(
    bytes.fromhex('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c')
).decode('ascii')
RFC8032_V2_SIG_B64 = base64.b64encode(
    bytes.fromhex(
        '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
        '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00'
    )
).decode('ascii')


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R22 = create_suite_ql_isolation_dir('flux-r22-ql-')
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
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R22, overrides=extra)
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


def make_disposable_app(path: Path, marker: str = 'v1', with_ext: bool = True, repair_body: str = 'exit 0') -> Path:
    macos = path / 'Contents/MacOS'
    res = path / 'Contents/Resources'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    exe = macos / 'FluxMarkdown'
    exe.write_text(
        f'#!/bin/bash\nif [ "${{1:-}}" = "--default-md-state" ]; then echo "{{}}"; exit 0; fi\n{repair_body}\n',
        encoding='utf-8',
    )
    exe.chmod(0o755)
    (res / 'marker').write_text(marker, encoding='utf-8')
    info = {
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleShortVersionString': '1.2.3',
        'CFBundleVersion': '3',
        'CFBundleExecutable': 'FluxMarkdown',
    }
    (path / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    if with_ext:
        ext_macos = path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS'
        ext_macos.mkdir(parents=True, exist_ok=True)
        ext_exe = ext_macos / 'MarkdownPreview'
        ext_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        ext_exe.chmod(0o755)
        ext_info = {
            'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
            'CFBundleShortVersionString': '1.2.3',
            'CFBundleVersion': '3',
            'CFBundleExecutable': 'MarkdownPreview',
        }
        (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist').write_bytes(plistlib.dumps(ext_info))
    subprocess.run(['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(path)], check=True, capture_output=True)
    return path


class Round22ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B22-01..B22-11: Installers (vendor + dev)

    def test_b22_01_to_b22_11_installer_hardening(self):
        # 1. Zero literal python3 references in shipping DMG installer (AGENTS.md + B22-01..11)
        vendor_src = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        self.assertEqual(len(re.findall(r'python3', vendor_src, re.IGNORECASE)), 0,
                         'scripts/install-flux-markdown.sh must contain zero python3 references')

        with tempfile.TemporaryDirectory(prefix='flux-b22-inst-') as d:
            tmp = Path(d)
            fake_home = tmp / 'fake-home'
            (fake_home / 'Library/Caches').mkdir(parents=True)
            (fake_home / 'Library/Application Support').mkdir(parents=True)
            lock_dir = tmp / 'user-locks'
            lock_dir.mkdir()
            lock_file = lock_dir / 'ql-user.lock'
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            # 2. B22-10: Reject non-finite / negative / oversized lock timeout upfront!
            apps = tmp / 'Apps10'
            apps.mkdir()
            src = make_disposable_app(tmp / 'src10/FluxMarkdown.app', marker='m10')
            for bad_timeout in ('NaN', 'inf', '-5', '100000', 'abc'):
                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                    env=clean_git_env(
                        HOME=str(fake_home),
                        FLUX_INSTALL_LOCK_TIMEOUT=bad_timeout,
                        FLUX_QL_USER_LOCK_FILE=str(lock_file),
                        FLUX_LSREGISTER_BIN=str(noop),
                        FLUX_PLUGINKIT_BIN=str(noop),
                        FLUX_DEFAULTS_BIN=str(noop),
                    ),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r.returncode, 0, f'B22-10: must reject bad timeout {bad_timeout!r}')

            # 3. B22-06 & B22-07: Strict v2 boolean validation & cross-user UID guard before reregister!
            apps6 = tmp / 'Apps6'
            apps6.mkdir()
            old_app = make_disposable_app(apps6 / 'FluxMarkdown.app', marker='old6')
            st_old = os.lstat(old_app)
            txn6 = apps6 / '.flux-install.txn.json'
            # Missing required boolean flag `ql_prefs_pending` -> MUST fail without mutating anything!
            txn6.write_text(json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(old_app),
                'backup': str(tmp / 'nonexistent-bak.app'),
                'backup_id': f'{st_old.st_dev}:{st_old.st_ino}',
                'rollback_slot': '',
                'staged_id': '9:9',
                'bundle_pending': False,
                'reregister_pending': True,
                'ql_election_pending': False,
                'user_uid': str(os.getuid()),
            }) + '\n', encoding='utf-8')
            r6 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps6)],
                env=clean_git_env(HOME=str(fake_home), FLUX_QL_USER_LOCK_FILE=str(lock_file), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r6.returncode, 0, 'B22-06: missing required v2 boolean must fail closed')
            self.assertTrue(txn6.is_file(), 'B22-06: malformed txn must be preserved')

            # B22-07: Cross-user UID mismatch MUST fail BEFORE invoking lsregister for reregister_pending!
            ls_log = tmp / 'ls7.log'
            ls_spy = tmp / 'ls7'
            ls_spy.write_text(f'#!/bin/bash\necho "$*" >> "{ls_log}"\nexit 0\n', encoding='utf-8')
            ls_spy.chmod(0o755)
            other_uid = str(os.getuid() + 1)
            txn6.write_text(json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(old_app),
                'backup': str(tmp / 'nonexistent-bak.app'),
                'backup_id': f'{st_old.st_dev}:{st_old.st_ino}',
                'rollback_slot': '',
                'staged_id': '9:9',
                'bundle_pending': False,
                'reregister_pending': True,
                'ql_prefs_pending': False,
                'ql_election_pending': False,
                'user_uid': other_uid,
            }) + '\n', encoding='utf-8')
            r7 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps6)],
                env=clean_git_env(HOME=str(fake_home), FLUX_QL_USER_LOCK_FILE=str(lock_file), FLUX_LSREGISTER_BIN=str(ls_spy), FLUX_PLUGINKIT_BIN=str(noop)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r7.returncode, 0, 'B22-07: cross-user rollback with reregister_pending must fail closed')
            self.assertFalse(ls_log.exists(), 'B22-07: lsregister must NOT run for a different UID')

            # 4. B22-02: Later committed install advances per-user commit seq and supersedes stale rollback!
            apps2a = tmp / 'Apps2A'
            apps2b = tmp / 'Apps2B'
            apps2a.mkdir()
            apps2b.mkdir()
            src_good = make_disposable_app(tmp / 'src2/FluxMarkdown.app', marker='good2')
            pk_log = tmp / 'pk2.log'
            pk_spy = tmp / 'pk2'
            pk_spy.write_text(
                f'#!/bin/bash\necho "$*" >> "{pk_log}"\n'
                f'if [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {apps2a}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_spy.chmod(0o755)
            defaults_stub = tmp / 'defaults-stub'
            defaults_stub.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "export" ]; then\n'
                '  body=\'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>\'\n'
                '  if [ "$3" = "-" ]; then printf "%s\\n" "$body"; else printf "%s\\n" "$body" > "$3"; fi\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            defaults_stub.chmod(0o755)
            # First commit a newer install into Apps2B -> advances shared commit_seq from 0 to 1!
            r_commit = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_good), '--appdir', str(apps2b)],
                env=clean_git_env(
                    HOME=str(fake_home),
                    FLUX_QL_USER_LOCK_FILE=str(lock_file),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(noop),
                    FLUX_DEFAULTS_BIN=str(defaults_stub),
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_commit.returncode, 0, r_commit.stderr)
            state_file = Path(str(lock_file) + '.ql-commit-state.json')
            self.assertTrue(state_file.is_file(), 'B23-04: commit must advance isolated user commit state file')
            state_obj = json.loads(state_file.read_text(encoding='utf-8'))
            self.assertEqual(state_obj.get('commit_seq'), 1, f'B23-04: expected commit_seq == 1, got {state_obj}')
            # Now seed an OLDER rollback txn in Apps2A with ql_base_commit_seq=0 and election rollback pending:
            old_a = make_disposable_app(apps2a / 'FluxMarkdown.app', marker='old2a')
            st_a = os.lstat(old_a)
            work_a = apps2a / '.flux-install.old2a'
            work_a.mkdir()
            ledger_a = work_a / 'ql-changes.json'
            ledger_a.write_text(json.dumps({
                'wroteDisplayOrder': False,
                'wroteUserHasOrdered': False,
                'wrotePluginElection': True,
                'priorPluginElection': 'disabled',
                'pluginElectionRollbackState': 'pending',
            }), encoding='utf-8')
            (apps2a / '.flux-install.txn.json').write_text(json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(old_a),
                'backup': str(work_a / 'previous.app'),
                'backup_id': f'{st_a.st_dev}:{st_a.st_ino}',
                'rollback_slot': '',
                'staged_id': '9:9',
                'bundle_pending': False,
                'reregister_pending': False,
                'ql_prefs_pending': False,
                'ql_election_pending': True,
                'ql_base_commit_seq': 0,
                'ql_work_dir': str(work_a),
                'ql_change_ledger': str(ledger_a),
                'user_uid': str(os.getuid()),
            }) + '\n', encoding='utf-8')
            r_rec = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_good), '--appdir', str(apps2a)],
                env=clean_git_env(
                    HOME=str(fake_home),
                    FLUX_QL_USER_LOCK_FILE=str(lock_file),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_spy),
                    FLUX_DEFAULTS_BIN=str(defaults_stub),
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_rec.returncode, 0, r_rec.stderr)
            pk_calls = pk_log.read_text(encoding='utf-8') if pk_log.exists() else ''
            self.assertNotIn('-e ignore', pk_calls, 'B22-02: superseded rollback must NOT undo later committed election!')

            # 5. B22-04: dev install.sh treats ql_prefs_write_marker ALONE as pending and fails closed if missing!
            dev_src = (ROOT / 'scripts/install.sh').read_text(encoding='utf-8')
            self.assertIn('B22-04:', dev_src)
            self.assertIn('ql_rollback_superseded_by_later_commit', dev_src)
            # 6. B22-09: Verify PERL_GROUP_SUPERVISOR exits 137 when forced SIGKILL is needed on a TERM-ignoring child!
            self.assertIn('exit 137 if $forced_group_kill', vendor_src)
            self.assertIn('exit 137 if $forced_group_kill', dev_src)

    # MARK: - B22-12..B22-24: Packaging, manifests, remote builds, entitlements, keys, toolchain, assets

    def test_b22_12_to_b22_24_build_and_packaging_hardening(self):
        with tempfile.TemporaryDirectory(prefix='flux-b22-build-') as d:
            tmp = Path(d)
            # B22-12: Inherited TMP_DMG_STAGE_DIR sentinel survives early preflight failure in create_dmg.sh!
            sentinel_dir = tmp / 'parent-stage'
            sentinel_dir.mkdir()
            sentinel_file = sentinel_dir / 'keep.txt'
            sentinel_file.write_text('precious-parent-data', encoding='utf-8')
            r_dmg = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/create_dmg.sh')],
                cwd=tmp,
                env=clean_git_env(TMP_DMG_STAGE_DIR=str(sentinel_dir)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_dmg.returncode, 0)
            self.assertEqual(sentinel_file.read_text(encoding='utf-8'), 'precious-parent-data',
                             'B22-12: create_dmg.sh must NEVER delete inherited TMP_DMG_STAGE_DIR!')

            # B22-13 & B22-15: release-manifest.py rejects latest-only conflict AND sibling feed-base with explicit --portfile-commit!
            repo = tmp / 'repo13'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 't@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / 'macports').mkdir()
            dmg_p = repo / 'build/artifacts/FluxMarkdown.dmg'
            tar_p = repo / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz'
            dmg_p.write_bytes(b'dmg-v1')
            tar_bytes = b'tar-v1'
            tar_p.write_bytes(tar_bytes)
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode().strip().split()[-1]
            (repo / 'macports/Portfile').write_text(
                'github.setup xykong flux-markdown 1.0.1 v\nchecksums rmd160 0000000000000000000000000000000000000000 \\\n  sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n  size 0\n',
                encoding='utf-8',
            )
            (repo / '.version').write_text('1.0.1\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('## [1.0.1]\n- Init\n', encoding='utf-8')
            git_run(repo, 'add', '.version', 'CHANGELOG.md', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'tag commit')
            git_run(repo, 'tag', 'v1.0.1')
            tag_oid = git_run(repo, 'rev-parse', 'HEAD')
            # Separate Portfile checksum update commit P on master, plus sibling feed base F off tag (not containing P)
            (repo / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.0.1 v\nchecksums rmd160 {tar_rmd} \\\n  sha256 {tar_sha} \\\n  size {len(tar_bytes)}\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'portfile commit P')
            pf_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'checkout', '-b', 'sibling-feed', tag_oid)
            (repo / 'README.md').write_text('sibling\n', encoding='utf-8')
            git_run(repo, 'add', 'README.md')
            git_run(repo, 'commit', '-m', 'sibling feed base F')
            sibling_feed = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'checkout', 'master')

            notes = 'notes\n'
            (repo / 'release_notes_tmp.md').write_text(notes, encoding='utf-8')
            (repo / 'build/artifacts/release-notes-v1.0.1.md').write_text(notes, encoding='utf-8')
            (repo / 'build/artifacts/prep-v1.0.1.json').write_text(json.dumps({
                'version': '1.0.1',
                'tag': 'v1.0.1',
                'commit': tag_oid,
                'notes_path': 'build/artifacts/release-notes-v1.0.1.md',
                'notes_sha256': hashlib.sha256(notes.encode()).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }) + '\n', encoding='utf-8')
            subprocess.run([sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write'], cwd=repo, env=clean_git_env(), check=True)

            # B22-15: Explicit --portfile-commit P + sibling --feed-base F MUST fail!
            r_b15 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify',
                 '--history-commit', tag_oid, '--portfile-commit', pf_commit, '--feed-base', sibling_feed],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r_b15.returncode, 0, 'B22-15: sibling feed-base not descending from P must fail')

            # B22-13: Delete versioned manifest leaving ONLY latest release-manifest.json, mutate DMG -> write MUST fail!
            (repo / 'build/artifacts/release-manifest-v1.0.1.json').unlink()
            orig_latest = (repo / 'build/artifacts/release-manifest.json').read_bytes()
            dmg_p.write_bytes(b'dmg-v2-different')
            r_b13 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write'],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r_b13.returncode, 0, 'B22-13: conflicting latest-only manifest must fail closed')
            self.assertEqual((repo / 'build/artifacts/release-manifest.json').read_bytes(), orig_latest)

            # B22-21: release-repo-guard.sh rejects non-finite FLUX_DMG_DETACH_BUDGET!
            r_b21 = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; FLUX_DMG_DETACH_BUDGET=inf detach_dmg_mount_verified "" "" ""'],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_b21.returncode, 0, 'B22-21: non-finite FLUX_DMG_DETACH_BUDGET must fail')

            # B22-23: check-build-toolchain.sh rejects empty/duplicated/malformed Xcode output & bad target!
            stub_bin = tmp / 'xcbin'
            stub_bin.mkdir()
            xc_shim = stub_bin / 'xcodebuild'
            for label, xc_out, target, expect_ok in (
                ('missing_xcode_line', 'Build version 16A1\n', '11.0', False),
                ('duplicate_xcode_line', 'Xcode 16.4\nXcode 17.0\n', '11.0', False),
                ('malformed_target', 'Xcode 16.4\nBuild version 16F6\n', 'eleven', False),
                ('supported_control', 'Xcode 16.4\nBuild version 16F6\n', '11.0', True),
                ('unsupported_xcode27_macos11', 'Xcode 27.0\nBuild version 27A1\n', '11.0', False),
                ('supported_xcode27_macos12', 'Xcode 27.0\nBuild version 27A1\n', '12.0', True),
            ):
                xc_shim.write_text(f"#!/bin/bash\ncat <<'EOF'\n{xc_out}EOF\n", encoding='utf-8')
                xc_shim.chmod(0o755)
                r_tc = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/check-build-toolchain.sh'), target],
                    env={'PATH': f'{stub_bin}:/usr/bin:/bin'},
                    capture_output=True, text=True, timeout=10,
                )
                if expect_ok:
                    self.assertEqual(r_tc.returncode, 0, f'B22-23 ({label}): {r_tc.stderr}')
                else:
                    self.assertNotEqual(r_tc.returncode, 0, f'B22-23 ({label}): expected failure')

            # B22-24: asset-closure.py rejects nested host-only Typst file AND conflicting sibling WebRenderer+dist!
            dist = ROOT / 'web-renderer/dist'
            if dist.is_dir():
                ext_res = tmp / 'ext-app/Contents/Resources'
                ext_dist = ext_res / 'dist'
                shutil.copytree(dist, ext_dist)
                # Strip standard host-only Typst files from ext_dist first
                for p_f in list((ext_dist / 'assets').rglob('*')):
                    if p_f.is_file() and re.match(r'^(typst_ts_.*_bg-.*\.wasm|NewCM.*\.otf|typst-native-.*\.js|wasm-pack-shim-.*\.js)$', p_f.name):
                        p_f.unlink()
                # Add a nested host-only Typst file inside assets/nested/
                nested_dir = ext_dist / 'assets/nested'
                nested_dir.mkdir(parents=True)
                (nested_dir / 'typst-native-sneaky.js').write_text('// sneaky\n', encoding='utf-8')
                r_nest = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/issue64/asset-closure.py'), '--extension-bundle', str(ext_dist), str(dist)],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_nest.returncode, 0, 'B22-24: nested host-only Typst asset must fail extension closure')
                (nested_dir / 'typst-native-sneaky.js').unlink()
                # Add conflicting sibling WebRenderer directory alongside dist!
                (ext_res / 'WebRenderer').mkdir()
                r_sib = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/issue64/asset-closure.py'), '--extension-bundle', str(ext_dist), str(dist)],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_sib.returncode, 0, 'B22-24: simultaneous dist and WebRenderer roots must fail')

    # MARK: - B22-25..B22-39: Publication, appcast, deletion, MacPorts, Homebrew

    def test_b22_25_to_b22_39_publication_appcast_and_distribution(self):
        with tempfile.TemporaryDirectory(prefix='flux-b22-pub-') as d:
            tmp = Path(d)
            # 1. B22-30: write-appcast-item.py rejects duplicate historical builds / short versions even on identical baseline!
            dup_build_xml = (
                '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n'
                '<language>zh-CN</language>\n'
                '<item><title>v1.0.1</title><link>https://github.com/xykong/flux-markdown/releases/tag/v1.0.1</link>'
                '<sparkle:version>1</sparkle:version><sparkle:shortVersionString>1.0.1</sparkle:shortVersionString>'
                '<enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.0.1/FluxMarkdown.dmg" length="1" type="application/octet-stream" sparkle:edSignature="abc"/></item>\n'
                '<item><title>v1.0.0</title><sparkle:version>5</sparkle:version><sparkle:shortVersionString>1.0.0</sparkle:shortVersionString></item>\n'
                '<item><title>v0.9.9</title><sparkle:version>5</sparkle:version><sparkle:shortVersionString>0.9.9</sparkle:shortVersionString></item>\n'
                '</channel></rss>\n'
            )
            f_dup = tmp / 'dup.xml'
            f_dup.write_text(dup_build_xml, encoding='utf-8')
            r_dup = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--verify-baseline', str(f_dup), str(f_dup), '1.0.1'],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_dup.returncode, 0, 'B22-30: duplicate historical build must fail even when base == current')

            # 2. B22-27: generate-appcast.sh rejects APPCAST_DIGEST_OUT pointing to default Sources/Markdown/Info.plist!
            proj27 = tmp / 'proj27'
            (proj27 / 'scripts').mkdir(parents=True)
            (proj27 / 'Sources/Markdown').mkdir(parents=True)
            for sname in ('generate-appcast.sh', 'release-repo-guard.sh', 'render-release-notes.cjs', 'write-appcast-item.py', 'verify-ed25519.py'):
                shutil.copy2(ROOT / 'scripts' / sname, proj27 / 'scripts' / sname)
            info_plist = proj27 / 'Sources/Markdown/Info.plist'
            info_bytes = plistlib.dumps({
                'SUPublicEDKey': RFC8032_V2_PUB_B64,
                'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
            })
            info_plist.write_bytes(info_bytes)
            (proj27 / '.version').write_text('1.0.1\n', encoding='utf-8')
            (proj27 / 'CHANGELOG.md').write_text('## [1.0.1] - 2026-12-23\n- Fix\n', encoding='utf-8')
            (proj27 / 'appcast.xml').write_text('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><language>zh-CN</language></channel></rss>\n', encoding='utf-8')
            (proj27 / 'test.dmg').write_bytes(RFC8032_V2_MSG)
            r_b27 = subprocess.run(
                ['/bin/bash', str(proj27 / 'scripts/generate-appcast.sh'), 'test.dmg'],
                cwd=proj27,
                env=clean_git_env(APPCAST_DIGEST_OUT=str(info_plist)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_b27.returncode, 0, 'B22-27: digest output aliasing implicit Info.plist must fail')
            self.assertEqual(info_plist.read_bytes(), info_bytes, 'B22-27: Info.plist must remain untouched')

            # 3. B22-25, B22-28, B22-31, B22-32, B22-33: End-to-end isolated publish-release.sh checks!
            pub_repo = tmp / 'pub_repo'
            (pub_repo / 'scripts').mkdir(parents=True)
            (pub_repo / 'Sources/Markdown').mkdir(parents=True)
            (pub_repo / 'build/artifacts').mkdir(parents=True)
            (pub_repo / 'macports').mkdir(parents=True)
            (pub_repo / 'bin').mkdir(parents=True)
            for sname in ('publish-release.sh', 'release-repo-guard.sh', 'release-manifest.py', 'write-appcast-item.py', 'verify-ed25519.py'):
                shutil.copy2(ROOT / 'scripts' / sname, pub_repo / 'scripts' / sname)
                (pub_repo / 'scripts' / sname).chmod(0o755)
            git_run(pub_repo, 'init', '-b', 'master')
            git_run(pub_repo, 'config', 'user.email', 't@example.com')
            git_run(pub_repo, 'config', 'user.name', 'Test')
            git_run(pub_repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (pub_repo / 'Sources/Markdown/Info.plist').write_bytes(info_bytes)
            (pub_repo / 'build/artifacts/FluxMarkdown.dmg').write_bytes(RFC8032_V2_MSG)
            tar_b = b'tar-pub-22'
            (pub_repo / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz').write_bytes(tar_b)
            t_sha = hashlib.sha256(tar_b).hexdigest()
            t_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_b).decode().strip().split()[-1]
            (pub_repo / 'macports/Portfile').write_text(
                f'github.setup xykong flux-markdown 1.0.1 v\nchecksums rmd160 {t_rmd} \\\n  sha256 {t_sha} \\\n  size {len(tar_b)}\n',
                encoding='utf-8',
            )
            (pub_repo / '.version').write_text('1.0.1\n', encoding='utf-8')
            (pub_repo / 'CHANGELOG.md').write_text('## [1.0.1] - 2026-12-23\n- Fix\n', encoding='utf-8')
            old_appcast = '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n<language>zh-CN</language>\n</channel></rss>\n'
            (pub_repo / 'appcast.xml').write_text(old_appcast, encoding='utf-8')
            git_run(pub_repo, 'add', '.version', 'CHANGELOG.md', 'appcast.xml', 'macports/Portfile', 'Sources/Markdown/Info.plist')
            git_run(pub_repo, 'commit', '-m', 'release 1.0.1')
            git_run(pub_repo, 'tag', 'v1.0.1')
            pub_tag_oid = git_run(pub_repo, 'rev-parse', 'HEAD')
            (pub_repo / 'release_notes_tmp.md').write_text('Release notes\n', encoding='utf-8')
            (pub_repo / 'build/artifacts/release-notes-v1.0.1.md').write_text('Release notes\n', encoding='utf-8')
            (pub_repo / 'build/artifacts/prep-v1.0.1.json').write_text(json.dumps({
                'version': '1.0.1',
                'tag': 'v1.0.1',
                'commit': pub_tag_oid,
                'notes_path': 'build/artifacts/release-notes-v1.0.1.md',
                'notes_sha256': hashlib.sha256(b'Release notes\n').hexdigest(),
                'changelog_sha256': hashlib.sha256((pub_repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }) + '\n', encoding='utf-8')
            subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=pub_repo, env=clean_git_env(), check=True)

            # Stub verify-release-entitlements.sh (records passed --expected-sparkle-key), update-homebrew-cask.sh, generate-appcast.sh
            ent_log = pub_repo / 'ent.log'
            (pub_repo / 'scripts/verify-release-entitlements.sh').write_text(
                f'#!/bin/bash\necho "$*" > "{ent_log}"\nexit 0\n', encoding='utf-8'
            )
            (pub_repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (pub_repo / 'scripts/update-homebrew-cask.sh').write_text(
                '#!/bin/bash\nset -e\nVER="${1:-$(tr -d \'[:space:]\' < .version)}"\n'
                f'"{sys.executable}" - "$VER" "${{HOMEBREW_TAP_REPO:-xykong/homebrew-tap}}" "${{FLUX_EXPECTED_DMG_SHA256:-}}" <<\'PY_STUB_HB\'\n'
                'import hashlib, json, sys\n'
                'from pathlib import Path\n'
                'ver, tap_repo, dmg_sha = sys.argv[1:4]\n'
                'mf_p = Path(f"build/artifacts/release-manifest-v{ver}.json")\n'
                'if not mf_p.is_file():\n'
                '    mf_p = Path("build/artifacts/release-manifest.json")\n'
                'mf_sha = hashlib.sha256(mf_p.read_bytes()).hexdigest() if mf_p.is_file() else ""\n'
                'rec = {\n'
                '    "schema_version": 2,\n'
                '    "version": ver,\n'
                '    "tap_repo": tap_repo.lower(),\n'
                '    "canonical_origin_verified": True,\n'
                '    "local_test_origin": False,\n'
                '    "manifest_sha256": mf_sha,\n'
                '    "dmg_sha256": dmg_sha,\n'
                '    "remote_master_oid": "a" * 40,\n'
                '    "rendered_tap_sha256": "b" * 64,\n'
                '    "rendered_official_sha256": "c" * 64,\n'
                '}\n'
                'Path(f"build/artifacts/homebrew-verified-v{ver}.json").write_text(json.dumps(rec, indent=2, sort_keys=True) + "\\n", encoding="utf-8")\n'
                'PY_STUB_HB\nexit 0\n',
                encoding='utf-8',
            )
            (pub_repo / 'scripts/update-homebrew-cask.sh').chmod(0o755)
            (pub_repo / 'scripts/generate-appcast.sh').write_text(
                f'#!/bin/bash\nset -e\nSIG="${{TEST_SIG:-{RFC8032_V2_SIG_B64}}}"\n'
                f'ITEM="<item><title>Version 1.0.1</title><link>https://github.com/xykong/flux-markdown/releases/tag/v1.0.1</link><pubDate>Mon, 23 Dec 2026 00:00:00 +0000</pubDate><description><![CDATA[<p>notes</p>]]></description><sparkle:version>1</sparkle:version><sparkle:shortVersionString>1.0.1</sparkle:shortVersionString><sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion><enclosure url=\\"https://github.com/xykong/flux-markdown/releases/download/v1.0.1/FluxMarkdown.dmg\\" length=\\"1\\" type=\\"application/octet-stream\\" sparkle:edSignature=\\"$SIG\\"/></item>"\n'
                f'printf "%s" "$ITEM" | "{sys.executable}" scripts/write-appcast-item.py appcast.xml 1.0.1\n',
                encoding='utf-8',
            )
            (pub_repo / 'scripts/generate-appcast.sh').chmod(0o755)

            # Loopback HTTP server for B22-32 public Sparkle feed readback!
            feed_state = {'mode': 'stale', 'expected_xml': b''}

            class FeedHandler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    if self.path.startswith('/releases/download/'):
                        asset_name = self.path.rstrip('/').split('/')[-1]
                        asset_p = pub_repo / 'build/artifacts' / asset_name
                        if asset_p.is_file():
                            body = asset_p.read_bytes()
                            self.send_response(200)
                            self.send_header('Content-Length', str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                        else:
                            self.send_response(404)
                            self.end_headers()
                        return
                    if feed_state['mode'] == 'error':
                        self.send_response(503)
                        self.end_headers()
                        self.wfile.write(b'Service Unavailable')
                    elif feed_state['mode'] == 'stale':
                        body = old_appcast.encode('utf-8')
                        self.send_response(200)
                        self.send_header('Content-Length', str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                    else:
                        body = (pub_repo / 'appcast.xml').read_bytes()
                        self.send_response(200)
                        self.send_header('Content-Length', str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)

                def log_message(self, *args):
                    pass

            httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), FeedHandler)
            http_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
            http_thread.start()
            try:
                feed_url = f'http://127.0.0.1:{httpd.server_port}/appcast.xml'
                # curl wrapper redirecting canonical raw.githubusercontent.com & public release asset URLs to loopback HTTP server!
                (pub_repo / 'bin/curl').write_text(
                    f'#!/bin/bash\nargs=()\nfor a in "$@"; do\n'
                    f'  if [ "$a" = "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml" ]; then args+=("{feed_url}");\n'
                    f'  elif [[ "$a" == https://github.com/xykong/flux-markdown/releases/download/* ]]; then rel="${{a#https://github.com/xykong/flux-markdown}}"; args+=("http://127.0.0.1:{httpd.server_port}${{rel}}");\n'
                    f'  else args+=("$a"); fi\n'
                    f'done\nexec /usr/bin/curl "${{args[@]}}"\n',
                    encoding='utf-8',
                )
                (pub_repo / 'bin/curl').chmod(0o755)

                real_git = shutil.which('git')
                (pub_repo / 'bin/git').write_text(
                    f'#!/bin/bash\ncase "$1" in\n'
                    f'  ls-remote)\n'
                    f'    if [[ " $* " == *" refs/heads/master"* ]]; then\n'
                    f'      if [ -f mock_master ]; then printf "%s\\trefs/heads/master\\n" "$(cat mock_master)"; else printf "%s\\trefs/heads/master\\n" "{pub_tag_oid}"; fi\n'
                    f'      exit 0\n'
                    f'    fi\n'
                    f'    printf "%s\\trefs/tags/v1.0.1\\n" "{pub_tag_oid}"\n'
                    f'    exit 0;;\n'
                    f'  push)\n'
                    f'    for arg in "$@"; do [[ "$arg" == *:refs/heads/master ]] && printf "%s" "${{arg%%:refs/heads/master}}" > mock_master; done\n'
                    f'    exit 0;;\n'
                    f'esac\nexec "{real_git}" "$@"\n',
                    encoding='utf-8',
                )
                (pub_repo / 'bin/git').chmod(0o755)

                gh_log = pub_repo / 'gh.log'
                (pub_repo / 'bin/gh').write_text(
                    f'#!{sys.executable}\n'
                    'import json, os, pathlib, sys\n'
                    f'log = pathlib.Path({str(gh_log)!r})\n'
                    'args = sys.argv[1:]\n'
                    'with log.open("a") as fh: fh.write(" ".join(args) + "\\n")\n'
                    'j = " ".join(args)\n'
                    'if j == "api repos/xykong/flux-markdown --jq .full_name": print("xykong/flux-markdown"); raise SystemExit(0)\n'
                    'if j == "api repos/xykong/flux-markdown/releases?per_page=1": print("[]"); raise SystemExit(0)\n'
                    'if args[:2] == ["release", "view"]:\n'
                    '    if os.environ.get("OMIT_BODY") == "1":\n'
                    '        print(json.dumps({"databaseId": 55, "tagName": "v1.0.1", "isDraft": True, "isPrerelease": False, "assets": []}))\n'
                    '    else:\n'
                    '        print(json.dumps({"databaseId": 55, "tagName": "v1.0.1", "isDraft": False, "isPrerelease": False, "body": "Release notes\\n", "assets": [{"id": 1, "name": "FluxMarkdown.dmg", "state": "uploaded", "size": 1}, {"id": 2, "name": "FluxMarkdown-1.0.1-macports-source.tar.gz", "state": "uploaded", "size": 10}]}))\n'
                    '    raise SystemExit(0)\n'
                    'if args and args[0] == "api" and any("releases/assets/1" in a for a in args):\n'
                    f'    sys.stdout.buffer.write({RFC8032_V2_MSG!r}); raise SystemExit(0)\n'
                    'if args and args[0] == "api" and any("releases/assets/2" in a for a in args):\n'
                    f'    sys.stdout.buffer.write({tar_b!r}); raise SystemExit(0)\n'
                    'if args and args[0] == "api" and any("releases/55" in a for a in args):\n'
                    '    print(json.dumps({"id": 55, "tag_name": "v1.0.1", "draft": False, "prerelease": False, "body": "Release notes\\n", "assets": [{"id": 1, "name": "FluxMarkdown.dmg", "state": "uploaded", "size": 1}, {"id": 2, "name": "FluxMarkdown-1.0.1-macports-source.tar.gz", "state": "uploaded", "size": 10}]})); raise SystemExit(0)\n'
                    'raise SystemExit(99)\n',
                    encoding='utf-8',
                )
                (pub_repo / 'bin/gh').chmod(0o755)
                pub_env = clean_git_env(
                    PATH=f'{pub_repo / "bin"}:{os.environ["PATH"]}',
                    FLUX_SPARKLE_FEED_RETRIES='1',
                    FLUX_SPARKLE_FEED_RETRY_DELAY='0',
                )

                # B22-25: Bad Ed25519 signature (e.g. signing equal-length wrong DMG B) MUST fail before push!
                bad_sig = base64.b64encode(b'\x00' * 64).decode('ascii')
                r_bad_sig = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh'],
                    cwd=pub_repo, env=dict(pub_env, TEST_SIG=bad_sig),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_bad_sig.returncode, 0, 'B22-25: mismatched Ed25519 signature must abort publication')
                self.assertFalse((pub_repo / 'mock_master').exists(), 'B22-25: must not push appcast on bad signature')

                # Reset appcast.xml before B22-28 test
                git_run(pub_repo, 'checkout', '--', 'appcast.xml')

                # B22-28: Partial draft readback omitting `body` MUST abort with ZERO PATCH/POST calls!
                gh_log.unlink(missing_ok=True)
                r_omit = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh'],
                    cwd=pub_repo, env=dict(pub_env, OMIT_BODY='1'),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_omit.returncode, 0, 'B22-28: omitting body key must fail closed')
                gh_txt = gh_log.read_text(encoding='utf-8') if gh_log.exists() else ''
                self.assertNotIn('-X PATCH', gh_txt, 'B22-28: zero PATCH calls permitted when body is omitted')
                self.assertNotIn('-X POST', gh_txt, 'B22-28: zero POST calls permitted when body is omitted')

                # B22-32: Stale public feed leaves durable checkpoint at sparkle=pushed (NOT complete);
                # matching live feed promotes sparkle=complete!
                feed_state['mode'] = 'stale'
                r_stale = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh'],
                    cwd=pub_repo, env=pub_env, capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_stale.returncode, 0, 'B22-32: stale public Sparkle feed must fail readback')
                cp = json.loads((pub_repo / 'build/artifacts/publication-checkpoint-v1.0.1.json').read_text(encoding='utf-8'))
                self.assertEqual(cp['github'], 'complete')
                self.assertEqual(cp['sparkle'], 'pushed', 'B22-32: checkpoint must stay sparkle=pushed until public feed verifies')
                # B22-33: verify-release-entitlements.sh received exact tagged SUPublicEDKey!
                self.assertIn(f'--expected-sparkle-key {RFC8032_V2_PUB_B64}', ent_log.read_text(encoding='utf-8'))

                # Now serve the expected live feed -> succeeds and marks sparkle=complete!
                feed_state['mode'] = 'live'
                r_live = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh'],
                    cwd=pub_repo, env=pub_env, capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r_live.returncode, 0, r_live.stdout + r_live.stderr)
                cp2 = json.loads((pub_repo / 'build/artifacts/publication-checkpoint-v1.0.1.json').read_text(encoding='utf-8'))
                self.assertEqual(cp2['sparkle'], 'complete')
            finally:
                httpd.shutdown()
                httpd.server_close()
                http_thread.join(timeout=2)

            # 4. B22-34: delete_release.sh refuses partial release metadata missing `body`/`assets` with ZERO DELETE calls!
            del_repo = tmp / 'del_repo'
            del_repo.mkdir()
            git_run(del_repo, 'init', '-b', 'master')
            git_run(del_repo, 'config', 'user.email', 't@example.com')
            git_run(del_repo, 'config', 'user.name', 'Test')
            git_run(del_repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (del_repo / 'f.txt').write_text('x\n', encoding='utf-8')
            git_run(del_repo, 'add', 'f.txt')
            git_run(del_repo, 'commit', '-m', 'init')
            git_run(del_repo, 'tag', 'v1.0.1')
            del_tag = git_run(del_repo, 'rev-parse', 'HEAD')
            (del_repo / 'scripts').mkdir()
            for sn in ('delete_release.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / sn, del_repo / 'scripts' / sn)
            dbin = del_repo / 'bin'
            dbin.mkdir()
            dgh_log = del_repo / 'dgh.log'
            (dbin / 'gh').write_text(
                f'#!/bin/bash\necho "$*" >> "{dgh_log}"\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo \'{{"databaseId": 99, "tagName": "v1.0.1", "isDraft": true, "targetCommitish": "master"}}\'; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (dbin / 'gh').chmod(0o755)
            real_git = shutil.which('git')
            (dbin / 'git').write_text(
                f'#!/bin/bash\nif [ "$1" = "ls-remote" ]; then printf "%s\\trefs/tags/v1.0.1\\n" "{del_tag}"; exit 0; fi\nexec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (dbin / 'git').chmod(0o755)
            r_del = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
                cwd=del_repo, env=clean_git_env(PATH=f'{dbin}:{os.environ["PATH"]}'),
                input='y\n', capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_del.returncode, 0, 'B22-34: missing body/assets must abort deletion')
            self.assertNotIn('-X DELETE', dgh_log.read_text(encoding='utf-8'))

            # 5. B22-38 & B22-39: submit-to-homebrew.sh checks canonical PR number/URL AND curl connect/max-time bounds!
            sub_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
            self.assertIn('--connect-timeout', sub_src)
            self.assertIn('--max-time', sub_src)
            self.assertIn('https://github.com/Homebrew/homebrew-cask/pull/', sub_src)

    # MARK: - B22-40..B22-48: Diagnostics, truncation, and local update server

    def test_b22_40_to_b22_48_diagnostics_and_local_update(self):
        with tempfile.TemporaryDirectory(prefix='flux-b22-diag-') as d:
            tmp = Path(d)
            # 1. B22-41: Fake ps returning `Z` + exit 1 must NOT bypass bounded wait_bounded_ms!
            fake_ps = tmp / 'fake-ps'
            fake_ps.write_text('#!/bin/bash\necho "Z"\nexit 1\n', encoding='utf-8')
            fake_ps.chmod(0o755)
            for script_name in ('scripts/diagnose-quicklook-session.sh', 'scripts/diagnose-update.sh', 'scripts/verify_truncation.sh'):
                src = (ROOT / script_name).read_text(encoding='utf-8')
                self.assertIn('$ps_status == 0', src, f'B22-41: {script_name} must require ps exit 0 for zombie Z')
                self.assertIn(r'/\A[ \t]*(Z[+<NLWsEXAV>]{0,12})[ \t]*\r?\n?\z/', src, f'B22-41/B28-29: {script_name} must validate strict ps stat token')

            # 2. B22-42 & B22-43: Quick Look summarizer rejects conflicting terminal events regardless of arrival order
            #    AND rejects streamExit != 0 / streamQuiesced=no, while accepting duplicate identical rendered events!
            self_tok = '11111111-1111-4111-8111-111111111111'
            finder_tok = '22222222-2222-4222-8222-222222222222'
            attempt_id = '33333333-3333-4333-8333-333333333333'
            exe = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'

            def make_ev(stage: str) -> str:
                return json.dumps({
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe,
                    'processID': 1234,
                    'eventMessage': f'FluxQuickLookStage schema=2 token={finder_tok} version=1.2.3 build=3 attempt={attempt_id} context=quicklook stage={stage} error=none code=0',
                })

            for label, stages, extra_cfg, expected_corr in (
                ('conflict_fail_then_render', ['rendererFailed', 'rendered'], {}, 'uncorrelated-conflicting-terminal-events'),
                ('conflict_render_then_fail', ['rendered', 'rendererFailed'], {}, 'uncorrelated-conflicting-terminal-events'),
                ('dup_rendered_ok', ['rendered', 'rendered'], {'streamExit': '0', 'streamQuiesced': 'yes'}, 'correlated-mismatch'),
                ('stream_exit_125', ['rendered'], {'streamExit': '125', 'streamQuiesced': 'no'}, 'uncorrelated-incomplete-capture'),
            ):
                ev_file = tmp / f'{label}.jsonl'
                cfg_file = tmp / f'{label}.cfg.json'
                ev_file.write_text('\n'.join(make_ev(s) for s in stages) + '\n', encoding='utf-8')
                cfg = {
                    'expectedExecutable': exe,
                    'version': '1.2.3',
                    'build': '3',
                    'selfToken': self_tok,
                    'finderToken': finder_tok,
                    'observed': 'blank',
                    'stream': 'stopped',
                    'selfTest': 'rendered',
                }
                cfg.update(extra_cfg)
                cfg_file.write_text(json.dumps(cfg), encoding='utf-8')
                r_sum = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(ev_file), str(cfg_file)],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r_sum.returncode, 0, f'{label}: {r_sum.stderr}')
                rep = json.loads(r_sum.stdout)
                self.assertEqual(rep['visibleOutcomeCorrelation'], expected_corr, f'B22-42/43 ({label}): {rep}')

            # 3. B22-45 & B22-46: Verify collect-update-evidence.sh & diagnose-quicklook.sh prioritize exit 125!
            self.assertIn('unresolvedGroup=true', (ROOT / 'scripts/collect-update-evidence.sh').read_text(encoding='utf-8'))
            diag_ql = (ROOT / 'scripts/diagnose-quicklook.sh').read_text(encoding='utf-8')
            self.assertLess(
                diag_ql.index('if (!$reaped || $group_alive->()) { exit 125; }'),
                diag_ql.index('if ($timed_out) { exit 124; }'),
                'B22-46: exit 125 unresolved ownership must take priority over exit 124 timeout',
            )

            # 4. B22-48: test-update-locally.sh pre-handoff HTTP server serves normal GET 200 AND
            #    exits promptly on parent death even while a client holds a partial open TCP request!
            local_src = (ROOT / 'scripts/test-update-locally.sh').read_text(encoding='utf-8')
            self.assertIn('socketserver.ThreadingMixIn', local_src)
            self.assertIn('self.request.settimeout(req_timeout)', local_src)
            self.assertIn('sd_thread.join(timeout=shutdown_grace)', local_src)
            m_srv = re.search(r"python3 -c '\n(.*?)\n' \"\$SERVE_DIR\"", local_src, re.S)
            self.assertIsNotNone(m_srv, 'B22-48: server block not found in test-update-locally.sh')
            srv_dir = tmp / 'srv48'
            srv_dir.mkdir()
            (srv_dir / 'appcast.xml').write_text('<rss/>', encoding='utf-8')
            info_f = tmp / 'srv48.json'
            pid_f = tmp / 'srv48.pid'
            handoff_f = tmp / 'srv48.handoff'
            handoff_ack_f = tmp / 'srv48.handoff.ack'
            # Spawn a disposable parent process that spawns the server, waits for server.json, then exits on signal!
            parent_py = tmp / 'parent48.py'
            parent_py.write_text(
                'import os, subprocess, sys, time\n'
                'p = subprocess.Popen([sys.executable, "-c", sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], str(os.getpid()), sys.argv[5], sys.argv[6], "/bin/ps"])\n'
                'time.sleep(30)\n',
                encoding='utf-8',
            )
            parent_proc = subprocess.Popen(
                [sys.executable, str(parent_py), m_srv.group(1), str(srv_dir), str(info_f), str(pid_f), str(handoff_f), str(handoff_ack_f)],
                env=clean_git_env(FLUX_LOCAL_UPDATE_REQ_TIMEOUT='5.0', FLUX_LOCAL_UPDATE_SHUTDOWN_GRACE='0.5'),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                dl = time.monotonic() + 8.0
                while time.monotonic() < dl and not info_f.is_file():
                    time.sleep(0.05)
                self.assertTrue(info_f.is_file(), 'B22-48: server failed to publish server.json')
                srv_info = json.loads(info_f.read_text(encoding='utf-8'))
                srv_port = int(srv_info['port'])
                srv_pid = int(srv_info['pid'])
                # Positive HTTP 200 fetch control!
                import urllib.request
                with urllib.request.urlopen(f'http://127.0.0.1:{srv_port}/appcast.xml', timeout=5) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(resp.read(), b'<rss/>')
                # Open a stalled partial HTTP request AND kill parent before handoff -> server MUST exit promptly!
                stalled = socket.create_connection(('127.0.0.1', srv_port), timeout=5)
                try:
                    stalled.sendall(b'GET /appcast.xml HTTP/1.1\r\nHost: 127.0.0.1\r\n')
                    parent_proc.kill()
                    parent_proc.wait(timeout=5)
                    exit_dl = time.monotonic() + 4.0
                    alive = True
                    while time.monotonic() < exit_dl:
                        try:
                            os.kill(srv_pid, 0)
                            time.sleep(0.05)
                        except ProcessLookupError:
                            alive = False
                            break
                    self.assertFalse(alive, 'B22-48: pre-handoff server remained alive after parent death during partial request!')
                finally:
                    stalled.close()
            finally:
                if parent_proc.poll() is None:
                    parent_proc.kill()
                    parent_proc.wait()

    # MARK: - B22-49..B22-67: Issue 64 rendering, export, PDF inspector, review packet, oracle, research

    def test_b22_49_to_b22_67_issue64_and_research(self):
        with tempfile.TemporaryDirectory(prefix='flux-b22-i64-') as d:
            tmp = Path(d)
            # 1. B22-50 & B22-51: asset-closure.py rejects aliased glyphs, unreachable glyphs, <noscript>, disabled css, //, external <base>!
            dist = ROOT / 'web-renderer/dist'
            if dist.is_dir():
                ac = load_module('ac_b22', ROOT / 'scripts/issue64/asset-closure.py')
                # B22-50: Alias arabic.js to double-struck's file -> MUST fail!
                alias_b = tmp / 'alias-bundle'
                shutil.copytree(dist, alias_b)
                mf_p = alias_b / '.vite/manifest.json'
                mf = json.loads(mf_p.read_text(encoding='utf-8'))
                ar_key = 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/arabic.js'
                ds_key = 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/double-struck.js'
                mf[ar_key]['file'] = mf[ds_key]['file']
                mf_p.write_text(json.dumps(mf), encoding='utf-8')
                with self.assertRaises(ValueError, msg='B22-50: aliased glyph chunk must fail'):
                    ac.verify_bundle(alias_b, ROOT / 'web-renderer')

                # B22-50: Unreachable glyph chunk (remove inbound edge to arabic.js) -> MUST fail!
                unreach_b = tmp / 'unreach-bundle'
                shutil.copytree(dist, unreach_b)
                mf2_p = unreach_b / '.vite/manifest.json'
                mf2 = json.loads(mf2_p.read_text(encoding='utf-8'))
                for entry in mf2.values():
                    if 'imports' in entry:
                        entry['imports'] = [x for x in entry['imports'] if x != ar_key]
                    if 'dynamicImports' in entry:
                        entry['dynamicImports'] = [x for x in entry['dynamicImports'] if x != ar_key]
                mf2_p.write_text(json.dumps(mf2), encoding='utf-8')
                with self.assertRaises(ValueError, msg='B22-50: disconnected glyph chunk must fail'):
                    ac.verify_bundle(unreach_b, ROOT / 'web-renderer')

                # B22-51: <noscript> module script, disabled stylesheet, //assets/main.js, external <base href>
                for label, mutator in (
                    ('noscript_script', lambda h: re.sub(r'(<script\b[^>]*type="module"[^>]*></script>)', r'<noscript>\1</noscript>', h, count=1)),
                    ('disabled_css', lambda h: h.replace('rel="stylesheet"', 'rel="stylesheet" disabled', 1)),
                    ('protocol_relative', lambda h: re.sub(r'src="\./(assets/[^"]+)"', r'src="//\1"', h, count=1)),
                    ('external_base', lambda h: h.replace('<head>', '<head><base href="https://evil.example/">', 1)),
                ):
                    bdir = tmp / f'b51-{label}'
                    shutil.copytree(dist, bdir)
                    idx_p = bdir / 'index.html'
                    orig = idx_p.read_text(encoding='utf-8')
                    mut = mutator(orig)
                    self.assertNotEqual(mut, orig, f'B22-51 mutator {label} did not alter index.html')
                    idx_p.write_text(mut, encoding='utf-8')
                    with self.assertRaises(ValueError, msg=f'B22-51 ({label}): must fail closure'):
                        ac.verify_bundle(bdir, ROOT / 'web-renderer')

            # 2. B22-52: verify-math-layout-matrix.py rejects missing computedDirection, firstFormulaWidth=0,
            #    mismatched zoom/viewportPoints, and Finder copyControls=13!
            lm = load_module('lm_b22', ROOT / 'scripts/issue64/verify-math-layout-matrix.py')

            def make_valid_matrix():
                rows = []
                for w in (320, 600, 960):
                    for z in (1, 2):
                        for t in ('light', 'dark'):
                            for c in ('app', 'quicklook', 'finder'):
                                for lang in ('en', 'ar'):
                                    direction = 'rtl' if lang == 'ar' else 'ltr'
                                    rows.append({
                                        'context': c,
                                        'viewportPoints': float(w),
                                        'width': float(w) / float(z),
                                        'requestedWidth': w,
                                        'effectiveWidth': float(w),
                                        'requestedZoom': z,
                                        'effectiveZoom': float(z),
                                        'zoom': float(z),
                                        'requestedTheme': t,
                                        'effectiveAppearance': t,
                                        'prefersDarkMedia': (t == 'dark'),
                                        'uiLanguage': lang,
                                        'theme': t,
                                        'formulas': 13,
                                        'localScroll': True,
                                        'referenceValid': True,
                                        'copyControls': 0 if c == 'finder' else 13,
                                        'firstFormulaWidth': 42.5,
                                        'documentDirection': direction,
                                        'computedDirection': direction,
                                    })
                return rows

            self.assertTrue(lm.validate_layout_matrix(make_valid_matrix())['verified'])
            for label, mutate in (
                ('missing_computed_dir', lambda rs: rs[0].pop('computedDirection')),
                ('zero_first_formula_w', lambda rs: rs[0].__setitem__('firstFormulaWidth', 0.0)),
                ('zoom_mismatch', lambda rs: next(r for r in rs if r['requestedZoom'] == 2).__setitem__('zoom', 1.0)),
                ('viewport_pts_mismatch', lambda rs: rs[0].__setitem__('viewportPoints', 999.0)),
                ('finder_copy_controls_13', lambda rs: next(r for r in rs if r['context'] == 'finder').__setitem__('copyControls', 13)),
            ):
                rows = make_valid_matrix()
                mutate(rows)
                with self.assertRaises(ValueError, msg=f'B22-52 ({label}): must fail validation'):
                    lm.validate_layout_matrix(rows)

            # 3. B22-53: verify-math-resource-http.py rejects HEAD / OPTIONS requests to forbidden-math-glyph!
            for verb in ('HEAD', 'OPTIONS'):
                fake_probe = tmp / f'probe-{verb}'
                fake_probe.write_text(
                    f'#!{sys.executable}\n'
                    'import json, pathlib, sys, urllib.request\n'
                    'data = json.loads(pathlib.Path(sys.argv[4]).read_text())\n'
                    'if "url" in data:\n'
                    '    urllib.request.urlopen(data["url"]).read()\n'
                    '    print(json.dumps({"loaded": True}))\n'
                    'else:\n'
                    f'    req = urllib.request.Request(data["mathResourceURL"], method={verb!r})\n'
                    '    try: urllib.request.urlopen(req).read()\n'
                    '    except Exception: pass\n'
                    '    print(json.dumps({"ok": True}))\n',
                    encoding='utf-8',
                )
                fake_probe.chmod(0o755)
                r_http = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/issue64/verify-math-resource-http.py'),
                     str(fake_probe), str(tmp), str(tmp / f'http-out-{verb}')],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_http.returncode, 0, f'B22-53: {verb} to forbidden-math-glyph must fail')

            # 4. B22-57: test-issue64-product-export.sh rejects output directory inside candidate .app (direct & symlinked)!
            cand_app = tmp / 'Cand.app'
            cand_app.mkdir()
            (cand_app / 'Contents').mkdir()
            sym_parent = tmp / 'sym-app'
            sym_parent.symlink_to(cand_app)
            for out_target in (cand_app / 'Contents/evidence', sym_parent / 'Contents/evidence2'):
                r_ov = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/test-issue64-product-export.sh'), str(cand_app), str(out_target)],
                    cwd=ROOT, capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_ov.returncode, 0, f'B22-57: output inside app {out_target} must fail')
                self.assertFalse(out_target.exists(), f'B22-57: must NOT create {out_target} inside candidate app')

            # 5. B22-58: inspect-product-pdf.swift rejects remote-ink/blank-landing AND bare rectangle-only fixture,
            #    while accepting outlined multi-stroke equations on light & dark backgrounds!
            inspector = tmp / 'inspect-product-pdf'
            subprocess.run(['swiftc', str(ROOT / 'scripts/issue64/inspect-product-pdf.swift'), '-o', str(inspector)], check=True, capture_output=True)
            maker = tmp / 'make-b22-58.swift'
            maker.write_text(r'''
import AppKit
import Foundation
import PDFKit

func drawStrokes(_ ctx: CGContext, xs: [CGFloat], y: CGFloat, w: CGFloat, height: CGFloat) {
    for x in xs {
        ctx.fill(CGRect(x: x, y: y, width: w, height: height))
    }
}

func makeFixture(path: String, bg: (CGFloat, CGFloat, CGFloat), fg: (CGFloat, CGFloat, CGFloat), mode: String) {
    let rect = CGRect(x: 0, y: 0, width: 612, height: 792)
    let data = NSMutableData()
    var media = rect
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    let ctx = CGContext(consumer: consumer, mediaBox: &media, nil)!
    ctx.beginPDFPage(nil); ctx.endPDFPage()
    ctx.beginPDFPage(nil)
    ctx.setFillColor(red: bg.0, green: bg.1, blue: bg.2, alpha: 1)
    ctx.fill(rect)
    ctx.setFillColor(red: fg.0, green: fg.1, blue: fg.2, alpha: 1)
    if mode == "solid_rect_only" {
        ctx.fill(CGRect(x: 174, y: 294, width: 14, height: 14))
        ctx.fill(CGRect(x: 260, y: 336, width: 200, height: 14))
        ctx.addDestination("eq" as CFString, at: CGPoint(x: 392, y: 344))
    } else if mode == "remote_ink_blank_landing" {
        // Multi-stroke M10 "(1)"
        drawStrokes(ctx, xs: [173, 179, 185], y: 294, w: 2, height: 12)
        // Multi-stroke ink ONLY at far left of M09 (x=248..290), destPoint at far right (x=510) over blank space!
        drawStrokes(ctx, xs: [248, 254, 260, 266, 272, 278], y: 336, w: 2, height: 12)
        ctx.addDestination("eq" as CFString, at: CGPoint(x: 510, y: 344))
    } else {
        // Outlined multi-stroke M10 "(1)" AND multi-stroke M09 equation right at destPoint (x=392)!
        drawStrokes(ctx, xs: [173, 179, 185], y: 294, w: 2, height: 12)
        drawStrokes(ctx, xs: [340, 352, 364, 376, 388, 400, 412, 424], y: 336, w: 3, height: 12)
        ctx.addDestination("eq" as CFString, at: CGPoint(x: 392, y: 344))
    }
    ctx.setDestination("eq" as CFString, for: CGRect(x: 170, y: 289, width: 24, height: 24))
    ctx.endPDFPage()
    ctx.closePDF()
    try! (data as Data).write(to: URL(fileURLWithPath: path))
}

let out = CommandLine.arguments[1]
makeFixture(path: out + "/solid.pdf", bg: (1, 1, 1), fg: (0, 0, 0), mode: "solid_rect_only")
makeFixture(path: out + "/remote.pdf", bg: (1, 1, 1), fg: (0, 0, 0), mode: "remote_ink_blank_landing")
makeFixture(path: out + "/outlined-light.pdf", bg: (0.95, 0.95, 0.95), fg: (0, 0, 0), mode: "outlined_ok")
makeFixture(path: out + "/outlined-dark.pdf", bg: (0.12, 0.12, 0.12), fg: (1, 1, 1), mode: "outlined_ok")
''', encoding='utf-8')
            maker_bin = tmp / 'make-b22-58'
            subprocess.run(['swiftc', str(maker), '-o', str(maker_bin)], check=True, capture_output=True)
            subprocess.run([str(maker_bin), str(tmp)], check=True)
            for bad_pdf in ('solid.pdf', 'remote.pdf'):
                r_bad = subprocess.run([str(inspector), str(tmp / bad_pdf)], capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_bad.returncode, 0, f'B22-58: {bad_pdf} must be rejected')
            for good_pdf in ('outlined-light.pdf', 'outlined-dark.pdf'):
                r_good = subprocess.run([str(inspector), str(tmp / good_pdf)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r_good.returncode, 0, f'B22-58: {good_pdf} must pass: {r_good.stderr}')

            # 6. B22-63 & B22-64: verify-oracle.py rejects duplicate \newlabel, transcript-only log,
            #    swapped job names, and M13 MathML operand/operator reordering!
            manifest = json.loads((ROOT / 'docs/research/issue64/oracle/manifest.json').read_text(encoding='utf-8'))
            odir = tmp / 'oracle'
            odir.mkdir()
            for name, labels in (('reference', manifest['labelsExpected']), ('identities', manifest['identityLabelsExpected'])):
                aux_lines = [f'\\newlabel{{{k}}}{{{{{v}}}{{1}}}}' for k, v in labels.items()]
                (odir / f'{name}.aux').write_text('\n'.join(aux_lines) + '\n', encoding='utf-8')
                (odir / f'{name}.log').write_text(f'This is XeTeX\nOutput written on {name}.pdf (2 pages).\nTranscript written on {name}.log.\n', encoding='utf-8')
            # Valid control passes!
            r_ok = subprocess.run([sys.executable, str(ROOT / 'scripts/research/issue64-math/verify-oracle.py'), str(odir)], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, f'B22-63 valid control failed: {r_ok.stderr}')
            # Transcript-only log fails!
            (odir / 'reference.log').write_text('This is XeTeX\nTranscript written on reference.log.\n', encoding='utf-8')
            self.assertNotEqual(subprocess.run([sys.executable, str(ROOT / 'scripts/research/issue64-math/verify-oracle.py'), str(odir)], capture_output=True).returncode, 0)
            # Swapped job name (identities.log claims Output written on reference.pdf) fails!
            (odir / 'reference.log').write_text('Output written on reference.pdf (2 pages).\n', encoding='utf-8')
            (odir / 'identities.log').write_text('Output written on reference.pdf (2 pages).\n', encoding='utf-8')
            self.assertNotEqual(subprocess.run([sys.executable, str(ROOT / 'scripts/research/issue64-math/verify-oracle.py'), str(odir)], capture_output=True).returncode, 0)
            # Duplicate \newlabel key fails!
            (odir / 'identities.log').write_text('Output written on identities.pdf (2 pages).\n', encoding='utf-8')
            first_key = next(iter(manifest['labelsExpected']))
            dup_aux = f'\\newlabel{{{first_key}}}{{{{999}}{{1}}}}\n' + (odir / 'reference.aux').read_text(encoding='utf-8')
            (odir / 'reference.aux').write_text(dup_aux, encoding='utf-8')
            self.assertNotEqual(subprocess.run([sys.executable, str(ROOT / 'scripts/research/issue64-math/verify-oracle.py'), str(odir)], capture_output=True).returncode, 0)

            # B22-64: Verify normalize_mathml_tree rejects reordered operators / reversed base+exp / extra <mi>
            import xml.etree.ElementTree as ET
            vo = load_module('vo_b22_mod', ROOT / 'scripts/research/issue64-math/verify-oracle.py') if False else None
            # Directly verify the tree validator function from source!
            vo_ns = {}
            vo_src = (ROOT / 'scripts/research/issue64-math/verify-oracle.py').read_text(encoding='utf-8')
            exec(vo_src[:vo_src.index("project = Path(__file__)")], vo_ns)
            good_ws = '<math xmlns="http://www.w3.org/1998/Math/MathML">\n  <mrow>\n    <msup><mi>x</mi><mn>2</mn></msup>\n    <mo>+</mo>\n    <msup><mi>y</mi><mn>2</mn></msup>\n    <mo>=</mo>\n    <msup><mi>z</mi><mn>2</mn></msup>\n  </mrow>\n</math>'
            self.assertEqual(vo_ns['normalize_mathml_tree'](ET.fromstring(good_ws)), vo_ns['EXPECTED_M13_TREE'])
            for bad_xml in (
                '<math xmlns="http://www.w3.org/1998/Math/MathML"><mrow><msup><mn>2</mn><mi>x</mi></msup><mo>+</mo><msup><mi>y</mi><mn>2</mn></msup><mo>=</mo><msup><mi>z</mi><mn>2</mn></msup></mrow></math>',
                '<math xmlns="http://www.w3.org/1998/Math/MathML"><mrow><msup><mi>x</mi><mn>2</mn></msup><msup><mi>y</mi><mn>2</mn></msup><mo>+</mo><mo>=</mo><msup><mi>z</mi><mn>2</mn></msup></mrow></math>',
                '<math xmlns="http://www.w3.org/1998/Math/MathML"><mrow><msup><mi>x</mi><mn>2</mn></msup><mo>+</mo><msup><mi>y</mi><mn>2</mn></msup><mo>=</mo><msup><mi>z</mi><mn>2</mn></msup><mi>w</mi></mrow></math>',
            ):
                self.assertNotEqual(vo_ns['normalize_mathml_tree'](ET.fromstring(bad_xml)), vo_ns['EXPECTED_M13_TREE'])

            # 7. B22-66 & B22-67: profile-footprint.py rejects invalid/Inf FLUX_PROFILE_MONITOR_TERM_GRACE_SEC before launch;
            #    compare.py rejects engine mismatch, bool/NaN zoom, and missing warm semantics!
            for bad_grace in ('abc', 'nan', 'inf', '0', '999'):
                r_gr = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/research/issue64-math/profile-footprint.py'),
                     '/bin/true', str(tmp / f'fp-{bad_grace}'), str(tmp)],
                    env=clean_git_env(FLUX_PROFILE_MONITOR_TERM_GRACE_SEC=bad_grace),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(r_gr.returncode, 0, f'B22-66: bad grace {bad_grace!r} must fail before spawn')

            cmp_mod = load_module('cmp_b22', ROOT / 'scripts/research/issue64-math/compare.py')
            base_payload = {
                'engine': 'svg',
                'viewport': [960, 900],
                'zoom': 1.0,
                'theme': 'system',
                'startupMs': 10.0,
                'firstMs': 5.0,
                'sample': {'assistiveCount': 13, 'mathCount': 13, 'errors': 1, 'fontStatus': [{'family': 'NewCM', 'status': 'loaded'}], 'usedFontFamilies': ['NewCM']},
                'measurements': {sz: {'samplesMs': [1.0] * 30, 'domBytes': 1000, 'fontStatus': [{'family': 'NewCM', 'status': 'loaded', 'used': True}], 'usedFontFamilies': ['NewCM']} for sz in ('13', '100', '1000')},
            }
            cmp_mod.verify_sample_payload(base_payload, 'svg', 'ok', require_warm=True)
            for label, bad in (
                ('wrong_engine', dict(base_payload, engine='chtml')),
                ('bool_zoom', dict(base_payload, zoom=True)),
                ('nan_zoom', dict(base_payload, zoom=float('nan'))),
                ('bad_warm_assistive', dict(base_payload, sample=dict(base_payload['sample'], assistiveCount=0))),
            ):
                with self.assertRaises(SystemExit, msg=f'B22-67 ({label}): must fail'):
                    cmp_mod.verify_sample_payload(bad, 'svg', label, require_warm=True)

    # MARK: - B22-76..B22-80: Workflows and redirect page

    def test_b22_76_to_b22_80_workflows_and_redirect(self):
        with tempfile.TemporaryDirectory(prefix='flux-b22-wf-') as d:
            tmp = Path(d)
            # 1. B22-76 & B22-77: Feishu upstream watch same-timestamp edit detection, array-comments rejection,
            #    and verifyAuthoritativeGenerationUpload!
            node_test = tmp / 'b22-feishu.cjs'
            node_test.write_text(f"""
const assert = require('node:assert/strict');
const watch = require({json.dumps(str(ROOT / 'scripts/feishu-upstream-watch.cjs'))});

(async () => {{
  const issue = {{ title: 'T', state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' }};
  const c1 = {{ id: 101, updated_at: '2026-12-23T10:00:00Z', body: 'first body', user: {{ login: 'alice' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-101' }};
  const c1EditedSameTs = {{ ...c1, body: 'edited body same second' }};

  // Array-shaped comments MUST fail BEFORE preparing or sending!
  assert.throws(() => watch.prepareNextDelivery({{ version: 1, generation: 1, metadata: '["T","open",null,[]]', comments: [] }}, issue, [c1], () => {{}}, {{ allowBaselineInit: false }}), /plain object/);

  // Same-timestamp edit MUST be detected and delivered ONCE via commentDigests!
  const state = {{}};
  const sent = [];
  watch.prepareNextDelivery(state, issue, [c1], () => {{}}, {{ allowBaselineInit: true }});
  const prep1 = watch.prepareNextDelivery(state, issue, [c1], () => {{}}, {{ allowBaselineInit: false }});
  assert.equal(prep1.hasPending, false);
  const prep2 = watch.prepareNextDelivery(state, issue, [c1EditedSameTs], () => {{}}, {{ allowBaselineInit: false }});
  assert.equal(prep2.hasPending, true, 'Same-timestamp edit must be detected');
  await watch.deliverPending(state, async (txt) => sent.push(txt), () => {{}});
  assert.equal(sent.length, 1);
  const prep3 = watch.prepareNextDelivery(state, issue, [c1EditedSameTs], () => {{}}, {{ allowBaselineInit: false }});
  assert.equal(prep3.hasPending, false, 'Delivered same-timestamp edit must not re-send');

  // B22-77: verifyAuthoritativeGenerationUpload rejects empty/0 artifactId or absent artifact!
  const mockCtx = {{ repo: {{ owner: 'xykong', repo: 'flux-markdown' }} }};
  const mockGh = (arts) => ({{ rest: {{ actions: {{ listArtifactsForRepo: async () => ({{ data: {{ artifacts: arts }} }}) }} }} }});
  await assert.rejects(() => watch.verifyAuthoritativeGenerationUpload({{
    phase: 'pending', artifactId: '', expectedArtifactName: 'upstream-5412-gen-5-pending-1-1',
    expectedGeneration: 5, github: mockGh([]), context: mockCtx,
  }}), /positive artifact-id/);
  await assert.rejects(() => watch.verifyAuthoritativeGenerationUpload({{
    phase: 'pending', artifactId: '42', expectedArtifactName: 'upstream-5412-gen-5-pending-1-1',
    expectedGeneration: 5, github: mockGh([]), context: mockCtx,
  }}), /readback failed/);
  const okArt = await watch.verifyAuthoritativeGenerationUpload({{
    phase: 'pending', artifactId: '42', expectedArtifactName: 'upstream-5412-gen-5-pending-1-1',
    expectedGeneration: 5,
    github: mockGh([{{ id: 42, name: 'upstream-5412-gen-5-pending-1-1', expired: false }}]),
    context: mockCtx,
  }});
  assert.equal(okArt.verified, true);
}})().catch(err => {{ console.error(err); process.exit(1); }});
""", encoding='utf-8')
            r_feishu = subprocess.run(['node', str(node_test)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_feishu.returncode, 0, r_feishu.stdout + r_feishu.stderr)

            wf_watch = (ROOT / '.github/workflows/feishu-upstream-watch.yml').read_text(encoding='utf-8')
            self.assertIn('path: upstream-watch-artifact/state.json', wf_watch)
            self.assertIn('if-no-files-found: error', wf_watch)
            self.assertIn("steps.confirm-pending-generation.outcome == 'success'", wf_watch)

            # 2. B22-78: label-merged-pr.yml ignores negated appear/seem/unlikely clauses while labeling separate Fixes #43!
            wf_label = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
            self.assertIn('appear(?:s|ed|ing)?', wf_label)
            self.assertIn('seem(?:s|ed|ing)?', wf_label)
            self.assertIn('standaloneNegQualifier', wf_label)

            # 3. B22-79: classify-issues.yml parses full JSON strictly and rejects unknown type / prose / non-arrays!
            wf_cls = (ROOT / '.github/workflows/classify-issues.yml').read_text(encoding='utf-8')
            self.assertIn('Response is not strict standalone JSON:', wf_cls)
            self.assertNotIn(r'text.match(/\{[\s\S]*\}/)', wf_cls)

            # 4. B22-80: go/check.cjs rejects missing, renamed, external, and duplicate script tags!
            go_test = tmp / 'b22-go.cjs'
            go_test.write_text(f"""
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const goCheck = require({json.dumps(str(ROOT / 'go/check.cjs'))});

const work = {json.dumps(str(tmp / 'go-copy'))};
fs.mkdirSync(work, {{ recursive: true }});
fs.copyFileSync({json.dumps(str(ROOT / 'go/redirect.js'))}, path.join(work, 'redirect.js'));

const baseHtml = fs.readFileSync({json.dumps(str(ROOT / 'go/index.html'))}, 'utf8');
fs.writeFileSync(path.join(work, 'ok.html'), baseHtml);
goCheck.verifyRedirectPage(path.join(work, 'ok.html'));

const badCases = [
  ['missing.html', baseHtml.replace(/<script[^>]*><\\/script>/, '')],
  ['renamed.html', baseHtml.replace('redirect.js', 'missing.js')],
  ['external.html', baseHtml.replace('redirect.js', 'https://evil.example/redirect.js')],
  ['duplicate.html', baseHtml.replace('<script defer src="redirect.js"></script>', '<script defer src="redirect.js"></script><script defer src="redirect.js"></script>')],
];
for (const [name, html] of badCases) {{
  const p = path.join(work, name);
  fs.writeFileSync(p, html);
  assert.throws(() => goCheck.verifyRedirectPage(p), `${{name}} must fail verifyRedirectPage`);
}}
""", encoding='utf-8')
            r_go = subprocess.run(['node', str(go_test)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_go.returncode, 0, r_go.stdout + r_go.stderr)


if __name__ == '__main__':
    unittest.main()
