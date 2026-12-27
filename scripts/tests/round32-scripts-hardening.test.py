#!/usr/bin/env python3
"""Isolated regression tests for Round 32 Wave R32-4 (B-01..B-31)."""
from __future__ import annotations

import errno
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R32 = create_suite_ql_isolation_dir('flux-r32-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith('GIT_') and not k.startswith('FLUX_TEST_')
    }
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R32)
    env.update(extra)
    return env


def git_run(repo: Path, *args: str, env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ['git', '-C', str(repo), *args],
        env=env or clean_git_env(),
        text=True,
        capture_output=True,
        check=check,
    )


def load_git_index_sync_ns() -> dict:
    guard_txt = (ROOT / 'scripts/release-repo-guard.sh').read_text(encoding='utf-8')
    m = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC(?:\n|$)", guard_txt, re.S)
    assert m, 'missing PY_GIT_INDEX_SYNC block'
    ns: dict = {}
    exec(m.group(1), ns)
    return ns


def load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def extract_preswap_resume_py() -> str:
    txt = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
    m = re.search(r"<<'PY_RESUME_PRECOMMIT'[^\n]*\n(.*?)\nPY_RESUME_PRECOMMIT(?:\n|$)", txt, re.S)
    assert m, 'missing PY_RESUME_PRECOMMIT in release.sh'
    return m.group(1)


def make_release_fixture(tmp: Path) -> tuple[Path, str, str, str, str, str]:
    """Create a disposable git repo with a clean-tree pre-swap prep-intent-v1.1.2.json."""
    repo = tmp / 'repo'
    repo.mkdir()
    git_run(repo, 'init', '-b', 'master')
    git_run(repo, 'config', 'user.name', 'Test Maintainer')
    git_run(repo, 'config', 'user.email', 'test@example.com')

    base_ver = '1.0.1\n'
    base_cl = '# Changelog\n\n## [Unreleased]\n\n- Fix a bug\n'
    new_ver = '1.1.2\n'
    new_cl = '# Changelog\n\n## [Unreleased]\n_无待发布的变更_\n\n## [1.1.2] - 2026-12-26\n\n- Fix a bug\n'
    notes = '- Fix a bug\n'

    (repo / '.version').write_text(base_ver, encoding='utf-8')
    (repo / 'CHANGELOG.md').write_text(base_cl, encoding='utf-8')
    (repo / 'scripts').mkdir(parents=True)
    shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
    git_run(repo, 'add', '.version', 'CHANGELOG.md', 'scripts/release-repo-guard.sh')
    git_run(repo, 'commit', '-m', 'init')
    head = git_run(repo, 'rev-parse', 'HEAD').stdout.strip()

    art = repo / 'build/artifacts'
    art.mkdir(parents=True)
    st_ver = art / '.bump-stage-v1.1.2-version'
    st_cl = art / '.bump-stage-v1.1.2-changelog'
    notes_p = art / 'release-notes-v1.1.2.md'
    st_ver.write_text(new_ver, encoding='utf-8')
    st_cl.write_text(new_cl, encoding='utf-8')
    notes_p.write_text(notes, encoding='utf-8')
    (repo / 'release_notes_tmp.md').write_text(notes, encoding='utf-8')

    ver_swap = repo / '.version.swap.orig'
    cl_swap = repo / '.CHANGELOG.swap.orig'
    ver_swap.write_text(new_ver, encoding='utf-8')
    cl_swap.write_text(new_cl, encoding='utf-8')

    intent = {
        'version': '1.1.2',
        'tag': 'v1.1.2',
        'base_commit': head,
        'base_version_sha256': hashlib.sha256(base_ver.encode()).hexdigest(),
        'new_version_sha256': hashlib.sha256(new_ver.encode()).hexdigest(),
        'staged_version_path': str(st_ver.relative_to(repo)),
        'base_changelog_sha256': hashlib.sha256(base_cl.encode()).hexdigest(),
        'changelog_sha256': hashlib.sha256(new_cl.encode()).hexdigest(),
        'staged_changelog_path': str(st_cl.relative_to(repo)),
        'notes_path': str(notes_p.relative_to(repo)),
        'notes_sha256': hashlib.sha256(notes.encode()).hexdigest(),
        'version_swap_path': str(ver_swap.relative_to(repo)),
        'changelog_swap_path': str(cl_swap.relative_to(repo)),
        'version_displaced_verified': False,
        'changelog_displaced_verified': False,
    }
    (art / 'prep-intent-v1.1.2.json').write_text(json.dumps(intent, indent=2, sort_keys=True) + '\n', encoding='utf-8')
    return repo, head, base_ver, base_cl, new_ver, new_cl


def make_signed_test_bundle(bundle_path: Path, *, marker: str = 'v1') -> None:
    macos = bundle_path / 'Contents/MacOS'
    res = bundle_path / 'Contents/Resources/web-renderer'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    exe = macos / 'FluxMarkdown'
    exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    exe.chmod(0o755)
    (res / 'index.html').write_text(f'<!doctype html><html><body>{marker}</body></html>\n', encoding='utf-8')
    plist = textwrap.dedent(
        """\
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>
          <key>CFBundleExecutable</key><string>FluxMarkdown</string>
          <key>CFBundleShortVersionString</key><string>1.2.3</string>
          <key>CFBundleVersion</key><string>3</string>
        </dict></plist>
        """
    )
    (bundle_path / 'Contents/Info.plist').write_text(plist, encoding='utf-8')
    subprocess.run(
        ['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(bundle_path)],
        check=True,
        capture_output=True,
        text=True,
    )


class Round32ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B-01 (P0), B-02 (P1), B-03 (P1): Clean-tree pre-swap resume protocol, second interruption, live notes check

    def test_b32_01_02_03_preswap_resume_preserves_concurrent_edit_survives_second_interrupt_and_guards_notes(self) -> None:
        resume_py = extract_preswap_resume_py()

        # 1. B-01: Concurrent edit to CHANGELOG.md right after .version swap MUST NOT be discarded!
        with tempfile.TemporaryDirectory() as td:
            repo, _, _, _, _, _ = make_release_fixture(Path(td))
            concurrent_edit = '# Changelog\n\n## [Unreleased]\n\n- CONCURRENT USER EDIT\n'
            env = clean_git_env(FLUX_TEST_RESUME_EDIT_CHANGELOG_BEFORE_SWAP=concurrent_edit)
            res = subprocess.run(
                [sys.executable, '-c', resume_py, '.version', 'CHANGELOG.md'],
                cwd=repo,
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(res.returncode, 0, 'B-01: Must reject concurrent CHANGELOG.md edit during clean-tree resume')
            self.assertEqual(
                (repo / 'CHANGELOG.md').read_text(encoding='utf-8'),
                concurrent_edit,
                'B-01: Concurrent user edit in CHANGELOG.md MUST be preserved intact after safe reverse swap!',
            )

        # 2. B-02: Second interruption at EVERY step of clean-tree resume MUST succeed on retry!
        for hook_env in (
            'FLUX_TEST_RESUME_KILL_AFTER_VERSION_SWAP',
            'FLUX_TEST_RESUME_KILL_AFTER_VERSION_VERIFIED',
            'FLUX_TEST_RESUME_KILL_AFTER_VERSION_UNLINK',
            'FLUX_TEST_RESUME_KILL_AFTER_CHANGELOG_SWAP',
            'FLUX_TEST_RESUME_KILL_AFTER_CHANGELOG_VERIFIED',
            'FLUX_TEST_RESUME_KILL_AFTER_CHANGELOG_UNLINK',
        ):
            with tempfile.TemporaryDirectory() as td:
                repo, head, _, _, new_ver, new_cl = make_release_fixture(Path(td))
                first = subprocess.run(
                    [sys.executable, '-c', resume_py, '.version', 'CHANGELOG.md'],
                    cwd=repo,
                    env=clean_git_env(**{hook_env: '1'}),
                    text=True,
                    capture_output=True,
                )
                self.assertEqual(first.returncode, 137, f'B-02: Expected injected kill at {hook_env}')
                retry = subprocess.run(
                    [sys.executable, '-c', resume_py, '.version', 'CHANGELOG.md'],
                    cwd=repo,
                    env=clean_git_env(),
                    text=True,
                    capture_output=True,
                )
                self.assertEqual(
                    retry.returncode,
                    0,
                    f'B-02: Retry after {hook_env} must finish cleanly; stderr={retry.stderr}',
                )
                self.assertEqual((repo / '.version').read_text(encoding='utf-8'), new_ver)
                self.assertEqual((repo / 'CHANGELOG.md').read_text(encoding='utf-8'), new_cl)
                new_head = git_run(repo, 'rev-parse', 'HEAD').stdout.strip()
                self.assertNotEqual(new_head, head, f'B-02: Retry after {hook_env} must commit the version bump')

        # 3. B-03: Edited release_notes_tmp.md MUST be preserved and rejected; missing notes recreated cleanly!
        with tempfile.TemporaryDirectory() as td:
            repo, _, base_ver, base_cl, _, _ = make_release_fixture(Path(td))
            edited_notes = '- User hand-edited release note\n'
            (repo / 'release_notes_tmp.md').write_text(edited_notes, encoding='utf-8')
            res = subprocess.run(
                [sys.executable, '-c', resume_py, '.version', 'CHANGELOG.md'],
                cwd=repo,
                env=clean_git_env(),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(res.returncode, 0, 'B-03: Must reject edited release_notes_tmp.md before swapping sources')
            self.assertEqual((repo / 'release_notes_tmp.md').read_text(encoding='utf-8'), edited_notes)
            self.assertEqual((repo / '.version').read_text(encoding='utf-8'), base_ver)
            self.assertEqual((repo / 'CHANGELOG.md').read_text(encoding='utf-8'), base_cl)

        with tempfile.TemporaryDirectory() as td:
            repo, _, _, _, new_ver, new_cl = make_release_fixture(Path(td))
            (repo / 'release_notes_tmp.md').unlink()
            res = subprocess.run(
                [sys.executable, '-c', resume_py, '.version', 'CHANGELOG.md'],
                cwd=repo,
                env=clean_git_env(),
                text=True,
                capture_output=True,
            )
            self.assertEqual(res.returncode, 0, f'B-03: Missing release_notes_tmp.md should be recreated; stderr={res.stderr}')
            self.assertEqual((repo / '.version').read_text(encoding='utf-8'), new_ver)
            self.assertEqual((repo / 'CHANGELOG.md').read_text(encoding='utf-8'), new_cl)
            self.assertTrue((repo / 'release_notes_tmp.md').is_file())

    # MARK: - B-04 (P1) & B-13 (P2): Reject non-default GIT_INDEX_FILE in publish/homebrew & preserve journal on displaced index.lock unlink error

    def test_b32_04_and_13_reject_nondefault_git_index_and_fail_closed_on_displaced_lock_unlink(self) -> None:
        ns = load_git_index_sync_ns()
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            (repo / 'a.txt').write_text('v1\n', encoding='utf-8')
            git_run(repo, 'add', 'a.txt')
            git_run(repo, 'commit', '-m', 'init')

            # Copy default index to an alternate path -> B-04 MUST reject in BOTH publish-release.sh AND update-homebrew-cask.sh AND sync_git_index_entries_atomically!
            alt_idx = Path(td) / 'alt-index'
            shutil.copy2(repo / '.git/index', alt_idx)

            with self.assertRaises(ValueError):
                ns['validate_default_git_index'](repo, env=clean_git_env(GIT_INDEX_FILE=str(alt_idx)))

            pub_res = subprocess.run(
                ['bash', str(ROOT / 'scripts/publish-release.sh'), '--feed-only'],
                cwd=repo,
                env=clean_git_env(GIT_INDEX_FILE=str(alt_idx)),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(pub_res.returncode, 0)
            self.assertIn('GIT_INDEX_FILE', pub_res.stderr)

            hb_res = subprocess.run(
                ['bash', str(ROOT / 'scripts/update-homebrew-cask.sh'), '--resume-manual', '1.0.0'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(repo), GIT_INDEX_FILE=str(alt_idx)),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(hb_res.returncode, 0)
            self.assertIn('GIT_INDEX_FILE', hb_res.stderr)

            # B-13: Injected unlink failure of displaced old index at index.lock MUST return False and write cleanup record!
            orig_oid = git_run(repo, 'rev-parse', 'HEAD:a.txt').stdout.strip()
            p_hash = subprocess.run(
                ['git', '-C', str(repo), 'hash-object', '-w', '--stdin'],
                input='v2\n',
                env=clean_git_env(),
                text=True,
                capture_output=True,
                check=True,
            )
            new_oid = p_hash.stdout.strip()
            entries = {
                'a.txt': {
                    'orig_idx_mode': '100644',
                    'orig_idx_oid': orig_oid,
                    'new_mode': '100644',
                    'new_oid': new_oid,
                }
            }
            old_flag = os.environ.get('FLUX_TEST_FAIL_DISPLACED_INDEX_LOCK_UNLINK')
            os.environ['FLUX_TEST_FAIL_DISPLACED_INDEX_LOCK_UNLINK'] = '1'
            try:
                ok, _ = ns['sync_git_index_entries_atomically'](
                    repo, entries, env=clean_git_env(), marker_hint='sync-journal.json'
                )
            finally:
                if old_flag is None:
                    os.environ.pop('FLUX_TEST_FAIL_DISPLACED_INDEX_LOCK_UNLINK', None)
                else:
                    os.environ['FLUX_TEST_FAIL_DISPLACED_INDEX_LOCK_UNLINK'] = old_flag
            self.assertFalse(ok, 'B-13: Displaced index.lock unlink failure MUST fail synchronization instead of returning True')
            cleanup_rec = repo / '.git/.index.lock.displaced-cleanup.json'
            self.assertTrue(cleanup_rec.is_file(), 'B-13: Cleanup record must be persisted with displaced lock identity')
            rec_data = json.loads(cleanup_rec.read_text(encoding='utf-8'))
            self.assertIn('displaced_ino', rec_data)
            self.assertTrue((repo / '.git/index.lock').is_file())

    # MARK: - B-05 (P1): Remote/local app receipt catches substitution of same-version build

    def test_b32_05_app_tree_receipt_rejects_same_version_substituted_build(self) -> None:
        create_dmg_txt = (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8')
        m_verify = re.search(r"<<'PY_VERIFY_APP_TREE'[^\n]*\n(.*?)\nPY_VERIFY_APP_TREE(?:\n|$)", create_dmg_txt, re.S)
        assert m_verify, 'missing PY_VERIFY_APP_TREE in create_dmg.sh'
        remote_txt = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        m_digest = re.search(r"def _app_bundle_tree_digest_or_none\(.*?^class ", remote_txt, re.S | re.M)
        assert m_digest, 'missing _app_bundle_tree_digest_or_none in build-release-remotely.sh'
        ns: dict = {'hashlib': hashlib, 'os': os, 'Path': Path}
        exec(m_digest.group(0).rsplit('\nclass ', 1)[0], ns)
        digest_fn = ns['_app_bundle_tree_digest_or_none']

        with tempfile.TemporaryDirectory() as td:
            app_a = Path(td) / 'a/FluxMarkdown.app'
            app_b = Path(td) / 'b/FluxMarkdown.app'
            make_signed_test_bundle(app_a, marker='build-A-renderer')
            make_signed_test_bundle(app_b, marker='build-B-substituted-renderer')

            sha_a = digest_fn(app_a)
            self.assertRegex(sha_a or '', r'^[0-9a-f]{64}$')

            # Exact build A passes
            ok_res = subprocess.run(
                [sys.executable, '-c', m_verify.group(1), str(app_a), sha_a, 'staged copy'],
                text=True,
                capture_output=True,
            )
            self.assertEqual(ok_res.returncode, 0, ok_res.stderr)

            # Same-version valid signed build B with different renderer MUST FAIL!
            bad_res = subprocess.run(
                [sys.executable, '-c', m_verify.group(1), str(app_b), sha_a, 'staged copy'],
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(bad_res.returncode, 0, 'B-05: Substituted same-version build MUST fail tree digest check')
            self.assertIn('disagrees with verified app receipt', bad_res.stderr)

    # MARK: - B-06 (P1): inspect_existing_run preserves run on malformed headSha or duplicate/missing-total artifact pages

    def test_b32_06_inspect_existing_run_rejects_malformed_sha_and_incomplete_artifact_pages(self) -> None:
        remote_txt = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        m = re.search(r"def inspect_existing_run\(.*?^# B24-08:", remote_txt, re.S | re.M)
        assert m, 'missing inspect_existing_run in build-release-remotely.sh'
        expected_commit = 'a' * 40
        stub_responses: list[tuple[int, str, str]] = []

        def run_bounded_stub(_argv):
            return stub_responses.pop(0)

        ns: dict = {
            'json': json,
            're': re,
            'target_repo': 'xykong/flux-markdown',
            'expected_commit': expected_commit,
            'timeout_total': 60.0,
            'run_bounded': run_bounded_stub,
            '_is_definitive_not_found': lambda s: '404' in s,
        }
        exec(m.group(0).rsplit('\n# B24-08:', 1)[0], ns)
        inspect_fn = ns['inspect_existing_run']

        # 1. Truncated headSha 'abc' while in_progress MUST return transient-error (NOT terminal-retire!)
        stub_responses[:] = [(0, json.dumps({'databaseId': 42, 'status': 'in_progress', 'conclusion': None, 'headSha': 'abc'}), '')]
        disp, _, _ = inspect_fn('42')
        self.assertEqual(disp, 'transient-error')

        # 2. List-wrapped headSha while queued MUST return transient-error (NOT terminal-retire!)
        stub_responses[:] = [(0, json.dumps({'databaseId': 42, 'status': 'queued', 'conclusion': None, 'headSha': [expected_commit]}), '')]
        disp, _, _ = inspect_fn('42')
        self.assertEqual(disp, 'transient-error')

        # 3. Duplicate artifact ID 7 across two pages with total_count=2 MUST return transient-error (NOT terminal-retire!)
        stub_responses[:] = [
            (0, json.dumps({'databaseId': 42, 'status': 'completed', 'conclusion': 'success', 'headSha': expected_commit}), ''),
            (0, json.dumps([
                {'total_count': 2, 'artifacts': [{'id': 7, 'name': 'other', 'expired': False}]},
                {'total_count': 2, 'artifacts': [{'id': 7, 'name': 'other', 'expired': False}]},
            ]), ''),
        ]
        disp, _, _ = inspect_fn('42')
        self.assertEqual(disp, 'transient-error')

        # 4. Empty artifacts page with NO total_count MUST return transient-error (NOT terminal-retire!)
        stub_responses[:] = [
            (0, json.dumps({'databaseId': 42, 'status': 'completed', 'conclusion': 'success', 'headSha': expected_commit}), ''),
            (0, json.dumps([{'artifacts': []}]), ''),
        ]
        disp, _, _ = inspect_fn('42')
        self.assertEqual(disp, 'transient-error')

        # 5. Legitimate complete pagination with distinct IDs matching total_count=2 and no release-app retires cleanly!
        stub_responses[:] = [
            (0, json.dumps({'databaseId': 42, 'status': 'completed', 'conclusion': 'success', 'headSha': expected_commit}), ''),
            (0, json.dumps([
                {'total_count': 2, 'artifacts': [{'id': 7, 'name': 'other-1', 'expired': False}]},
                {'total_count': 2, 'artifacts': [{'id': 8, 'name': 'other-2', 'expired': False}]},
            ]), ''),
        ]
        disp, _, _ = inspect_fn('42')
        self.assertEqual(disp, 'terminal-retire')

    # MARK: - B-07 (P1): Vendor installer rejects overlapping source & destination BEFORE mkdir/lock

    def test_b32_07_vendor_installer_rejects_overlapping_source_and_appdir_without_modifying_source(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_app = root / 'FluxMarkdown.app'
            make_signed_test_bundle(src_app, marker='orig')
            before_files = sorted(p.relative_to(src_app).as_posix() for p in src_app.rglob('*'))

            # Case 1: --appdir inside source bundle (nonexistent subpath)
            inside_dir = src_app / 'Contents/Resources/subappdir'
            r1 = subprocess.run(
                ['bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(inside_dir)],
                env=clean_git_env(),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertFalse(inside_dir.exists(), 'B-07: Must reject BEFORE mkdir inside source bundle')

            # Case 2: symlink alias pointing inside source bundle
            alias_dir = root / 'alias-inside'
            alias_dir.symlink_to(src_app / 'Contents/Resources')
            r2 = subprocess.run(
                ['bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(alias_dir)],
                env=clean_git_env(),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r2.returncode, 0)

            # Case 3: --appdir equal to source parent (target == source itself!)
            r3 = subprocess.run(
                ['bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(root)],
                env=clean_git_env(),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r3.returncode, 0)

            after_files = sorted(p.relative_to(src_app).as_posix() for p in src_app.rglob('*'))
            self.assertEqual(after_files, before_files, 'B-07: Source bundle must remain completely untouched')
            self.assertFalse((root / '.flux-install.flock').exists(), 'B-07: Must reject BEFORE creating lock file')

    # MARK: - B-08 (P1) & B-09 (P1): Installer numeric UID owner enforcement & typed QL snapshot metadata

    def test_b32_08_and_09_vendor_installer_enforces_numeric_uid_and_typed_snapshot_meta(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_app = root / 'src/FluxMarkdown.app'
            app_dir = root / 'dst'
            app_dir.mkdir(parents=True)
            make_signed_test_bundle(src_app)
            # Place installed target with extension dir so reregister_pending would execute if UID check bypassed
            dst_app = app_dir / 'FluxMarkdown.app'
            shutil.copytree(src_app, dst_app)
            (dst_app / 'Contents/PlugIns/MarkdownPreview.appex').mkdir(parents=True)
            dst_st = os.lstat(dst_app)
            dst_id = f'{dst_st.st_dev}:{dst_st.st_ino}'

            # Fake lsregister that creates a marker if ever invoked!
            called_marker = root / 'lsregister-called'
            fake_ls = root / 'fake-lsregister'
            fake_ls.write_text(f'#!/bin/bash\ntouch "{called_marker}"\nexit 0\n', encoding='utf-8')
            fake_ls.chmod(0o755)
            fake_pk = root / 'fake-pluginkit'
            fake_pk.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            fake_pk.chmod(0o755)

            # B-08: Numeric UID belonging to a different user (including 0!) MUST block recovery!
            other_uid = 0 if os.getuid() != 0 else 65534
            txn_file = app_dir / '.flux-install.txn.json'
            txn_payload = {
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(dst_app),
                'backup': '',
                'backup_id': dst_id,
                'bundle_pending': False,
                'reregister_pending': True,
                'ql_prefs_pending': False,
                'ql_election_pending': False,
                'repair_in_progress': False,
                'user_uid': other_uid,
            }
            txn_file.write_text(json.dumps(txn_payload, indent=2) + '\n', encoding='utf-8')
            user_lock = root / 'ql-user.flock'
            res_uid = subprocess.run(
                ['bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(app_dir)],
                env=clean_git_env(
                    FLUX_QL_USER_LOCK_FILE=str(user_lock),
                    FLUX_LSREGISTER_BIN=str(fake_ls),
                    FLUX_PLUGINKIT_BIN=str(fake_pk),
                ),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(res_uid.returncode, 0, 'B-08: Numeric foreign user_uid must refuse recovery')
            self.assertFalse(called_marker.exists(), 'B-08: Foreign user recovery must NEVER invoke lsregister')
            self.assertTrue(txn_file.is_file(), 'B-08: Foreign user journal must be retained untouched')

            # B-09: Missing ql-domain-before.plist WITHOUT typed state="absent" meta MUST NOT clear repair_in_progress!
            ql_work = app_dir / '.flux-install.prev'
            ql_work.mkdir()
            (ql_work / 'ql-election-before.json').write_text(json.dumps({'priorElection': 'absent'}) + '\n', encoding='utf-8')
            fake_defaults = root / 'fake-defaults'
            fake_defaults.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "export" ]; then echo "Domain com.apple.QuickLookDaemon does not exist" >&2; exit 1; fi\n'
                'if [ "$1" = "domains" ]; then echo "com.apple.finder"; exit 0; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            fake_defaults.chmod(0o755)
            txn_b09 = dict(txn_payload)
            txn_b09['user_uid'] = str(os.getuid())
            txn_b09['reregister_pending'] = False
            txn_b09['repair_in_progress'] = True
            txn_b09['ql_work_dir'] = str(ql_work)
            txn_b09['ql_change_ledger'] = str(ql_work / 'ql-changes.json')
            txn_file.write_text(json.dumps(txn_b09, indent=2) + '\n', encoding='utf-8')
            res_b09 = subprocess.run(
                ['bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(app_dir)],
                env=clean_git_env(
                    FLUX_QL_USER_LOCK_FILE=str(user_lock),
                    FLUX_DEFAULTS_BIN=str(fake_defaults),
                    FLUX_LSREGISTER_BIN=str(fake_ls),
                    FLUX_PLUGINKIT_BIN=str(fake_pk),
                ),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(res_b09.returncode, 0, 'B-09: Missing ql-domain-before.plist without typed absent meta must NOT clear repair_in_progress')
            self.assertTrue(txn_file.is_file())
            self.assertTrue(json.loads(txn_file.read_text(encoding='utf-8')).get('repair_in_progress'))

    # MARK: - B-10 (P1): <noscript> is rawtext inside <template> in both asset-closure.py and go/check.cjs

    def test_b32_10_noscript_rawtext_inside_template_py39_and_go(self) -> None:
        ac = load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'asset_closure_r32')
        tricky = (
            '<!doctype html><html><head>'
            '<template><noscript></template></noscript>'
            '<link rel="stylesheet" href="./assets/main.css">'
            '<script type="module" src="./assets/main.js"></script>'
            '</template>'
            '</head><body></body></html>'
        )
        parser = ac.EntryAssetParser()
        parser.feed(tricky)
        parser.close()
        self.assertEqual(parser.module_scripts, [], 'B-10: Script inside <template> after <noscript></template></noscript> must be inert')
        self.assertEqual(parser.stylesheets, [], 'B-10: Stylesheet inside <template> after <noscript></template></noscript> must be inert')
        self.assertEqual(parser.refs, [], 'B-10: No active refs may be extracted from inside <template>')

        # Test go/check.cjs verifyRedirectPage rejects the exact same fixture!
        node_code = textwrap.dedent(
            """
            const fs = require('fs');
            const os = require('os');
            const path = require('path');
            const assert = require('assert');
            const { verifyRedirectPage } = require(process.argv[1]);
            const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'go-b32-10-'));
            try {
              fs.writeFileSync(path.join(tmp, 'redirect.js'), 'window.location.replace("https://github.com/xykong/flux-markdown");\\n');
              const html = path.join(tmp, 'index.html');
              fs.writeFileSync(html, '<!doctype html><template><noscript></template></noscript><script defer src="redirect.js"></script></template>');
              assert.throws(() => verifyRedirectPage(html), /script/i);
            } finally {
              fs.rmSync(tmp, { recursive: true, force: true });
            }
            """
        )
        res = subprocess.run(['node', '-e', node_code, str(ROOT / 'go/check.cjs')], text=True, capture_output=True)
        self.assertEqual(res.returncode, 0, f'B-10 go/check.cjs failed: {res.stderr}')

    # MARK: - B-11 (P1): Release parity rejects raw HTML anchor credits and bare unlinked handles

    def test_b32_11_release_notes_parity_rejects_raw_html_credit_and_requires_clickable_profile(self) -> None:
        node_code = textwrap.dedent(
            """
            const assert = require('assert');
            const mod = require(process.argv[1]);

            const rawHtmlChangelog = [
              '# Changelog',
              '',
              '## [Unreleased]',
              '',
              '- **Fix bug**: Thanks <a href="https://github.com/alice">@alice</a> for [#12](https://github.com/xykong/flux-markdown/issues/12).',
              '',
            ].join('\\n');
            const b1 = mod.extractUnreleasedAndBump(rawHtmlChangelog, '1.2.3', '2026-12-26');
            assert.throws(
              () => mod.verifyReleaseNotesParity(b1.notesMarkdown, b1.updatedChangelog, '1.2.3'),
              /raw HTML anchor|Markdown link syntax/i,
              'Raw <a href=...> credit must be rejected'
            );

            const bareHandleChangelog = [
              '# Changelog',
              '',
              '## [Unreleased]',
              '',
              '- **Fix bug**: Thanks @alice for [#12](https://github.com/xykong/flux-markdown/issues/12).',
              '',
            ].join('\\n');
            const b2 = mod.extractUnreleasedAndBump(bareHandleChangelog, '1.2.3', '2026-12-26');
            assert.throws(
              () => mod.verifyReleaseNotesParity(b2.notesMarkdown, b2.updatedChangelog, '1.2.3'),
              /clickable Markdown GitHub profile link/i,
              'Bare unlinked @alice must be rejected'
            );

            const validChangelog = [
              '# Changelog',
              '',
              '## [Unreleased]',
              '',
              '- **Fix bug**: Thanks [@alice](https://github.com/alice) for [#12](https://github.com/xykong/flux-markdown/issues/12).',
              '',
            ].join('\\n');
            const b3 = mod.extractUnreleasedAndBump(validChangelog, '1.2.3', '2026-12-26');
            const ok = mod.verifyReleaseNotesParity(b3.notesMarkdown, b3.updatedChangelog, '1.2.3');
            const html = mod.renderReleaseNotes(b3.updatedChangelog, '1.2.3');
            assert(ok === true || (ok && ok.sparkleHtml));
            assert(html.includes('<a href="https://github.com/alice">@alice</a>'));
            assert(html.includes('<a href="https://github.com/xykong/flux-markdown/issues/12">#12</a>'));
            """
        )
        res = subprocess.run(['node', '-e', node_code, str(ROOT / 'scripts/render-release-notes.cjs')], text=True, capture_output=True)
        self.assertEqual(res.returncode, 0, f'B-11 failed: {res.stderr}')

    # MARK: - B-12 (P2): Fresh bump refuses overwriting unfinished same-version prep-intent

    def test_b32_12_fresh_bump_refuses_unfinished_same_version_prep_intent(self) -> None:
        release_txt = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        m = re.search(r"guard_unpublished_manifests\(\) \{.*?\n\}", release_txt, re.S)
        assert m, 'missing guard_unpublished_manifests'
        with tempfile.TemporaryDirectory() as td:
            art = Path(td) / 'build/artifacts'
            art.mkdir(parents=True)
            (art / 'prep-intent-v1.2.3.json').write_text(json.dumps({'version': '1.2.3'}) + '\n', encoding='utf-8')
            # Fresh invocation (allow_same_version_prep=false) MUST fail!
            res_fresh = subprocess.run(
                ['bash', '-c', f'{m.group(0)}\nguard_unpublished_manifests 1.2.3 false\n'],
                cwd=td,
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(res_fresh.returncode, 0, 'B-12: Fresh bump must refuse existing same-version prep-intent')
            self.assertIn('--resume', res_fresh.stderr)
            # Explicit --resume (allow_same_version_prep=true) MUST pass!
            res_resume = subprocess.run(
                ['bash', '-c', f'{m.group(0)}\nguard_unpublished_manifests 1.2.3 true\n'],
                cwd=td,
                text=True,
                capture_output=True,
            )
            self.assertEqual(res_resume.returncode, 0, res_resume.stderr)

    # MARK: - B-14 (P2) & B-15 (P2): Malformed latest-only manifest rejected & secondary locks time out boundedly

    def test_b32_14_and_15_malformed_latest_manifest_and_bounded_secondary_locks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            # B-15: Held .appcast.xml.lock times out boundedly in write-appcast-item.py!
            appcast = Path(td) / 'appcast.xml'
            appcast.write_text('<?xml version="1.0"?><rss><channel></channel></rss>\n', encoding='utf-8')
            lock_p = Path(td) / '.appcast.xml.lock'
            fd = os.open(str(lock_p), os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX)
                t0 = time.monotonic()
                res = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(appcast), '--prune-only'],
                    env=clean_git_env(FLUX_RELEASE_LOCK_TIMEOUT='0.2'),
                    text=True,
                    capture_output=True,
                )
                elapsed = time.monotonic() - t0
                self.assertNotEqual(res.returncode, 0)
                self.assertLess(elapsed, 3.0, 'B-15: write-appcast-item.py lock must time out boundedly')
                self.assertIn('Timed out', res.stderr)
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
                os.close(fd)

        # B-14: Verify _check_other_unpublished_latest_record rejects blank/missing version in latest-only manifest!
        rm_txt = (ROOT / 'scripts/release-manifest.py').read_text(encoding='utf-8')
        self.assertIn('has missing or non-canonical version', rm_txt)
        self.assertNotIn('if not other_ver or other_ver == version:', rm_txt)

    # MARK: - B-16 (P2): Fresh Homebrew submission normalizes 0644 and uses unified 100644 validator

    def test_b32_16_submit_to_homebrew_normalizes_mode_and_validates_100644(self) -> None:
        txt = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
        self.assertIn('chmod 0644 "Casks/f/flux-markdown.rb"', txt)
        self.assertEqual(txt.count('validate_homebrew_cask_commit '), 3, 'All 3 paths (open PR, reused branch, fresh) must call unified validator')
        self.assertIn('"$cask_mode" != "100644"', txt)

    # MARK: - B-17 (P2) & B-18 (P2): Shared lock deadline across both locks & pre-gate cancellation/expiry

    def test_b32_17_and_18_installers_enforce_shared_lock_deadline_and_pre_gate_recheck(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_app = root / 'src/FluxMarkdown.app'
            app_dir = root / 'dst'
            app_dir.mkdir(parents=True)
            make_signed_test_bundle(src_app)
            user_lock = root / 'ql-user.flock'

            # B-17: Inject delay between lock 1 (FD 8) and lock 2 (FD 9) exceeding FLUX_INSTALL_LOCK_TIMEOUT!
            r_vendor = subprocess.run(
                ['bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(app_dir)],
                env=clean_git_env(
                    FLUX_QL_USER_LOCK_FILE=str(user_lock),
                    FLUX_INSTALL_LOCK_TIMEOUT='0.15',
                    FLUX_TEST_DELAY_BETWEEN_LOCKS_MS='300',
                ),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r_vendor.returncode, 0, 'B-17: Vendor installer must reject destination lock after shared deadline expires')
            self.assertIn('Timed out waiting for concurrent FluxMarkdown installer lock', r_vendor.stderr)

            # B-18: Verify helper execution gate does NOT open after budget expiry OR cancellation signal!
            side_effect = root / 'helper-ran'
            fake_app_exe = src_app / 'Contents/MacOS/FluxMarkdown'
            fake_app_exe.write_text(f'#!/bin/bash\ntouch "{side_effect}"\nexit 0\n', encoding='utf-8')
            fake_app_exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(src_app)], check=True, capture_output=True)

            # Extract the Perl supervisor from install-flux-markdown.sh and run it directly with pre-gate expiry & signal!
            inst_txt = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
            m_sup = re.search(r"PERL_GROUP_SUPERVISOR='\n(.*?)\n'\n", inst_txt, re.S)
            assert m_sup, 'missing PERL_GROUP_SUPERVISOR in install-flux-markdown.sh'
            sup_src = m_sup.group(1)

            owner1 = root / 'owner1'
            owner2 = root / 'owner2'
            out_f = root / 'cmd.out'
            # 1) Pre-gate timeout expiry -> exit 124, child NEVER runs, owners retired!
            r_exp = subprocess.run(
                ['/usr/bin/perl', '-e', sup_src, '--',
                 '0.1', str(out_f), str(out_f), str(owner1), str(owner2), '', '/bin/bash', '-c', f'touch "{side_effect}"'],
                env=clean_git_env(FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS='200'),
                text=True,
                capture_output=True,
            )
            self.assertEqual(r_exp.returncode, 124, f'B-18: Expected 124 on pre-gate expiry, got {r_exp.returncode}; err={r_exp.stderr}')
            self.assertFalse(side_effect.exists(), 'B-18: Child MUST NOT execute after pre-gate deadline expiry')
            self.assertFalse(owner1.exists() or owner2.exists(), 'B-18: Verified owner files must be retired cleanly')

            # 2) Pre-gate SIGTERM -> exit 143, child NEVER runs, owners retired!
            r_sig = subprocess.run(
                ['/usr/bin/perl', '-e', sup_src, '--',
                 '5.0', str(out_f), str(out_f), str(owner1), str(owner2), '', '/bin/bash', '-c', f'touch "{side_effect}"'],
                env=clean_git_env(FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL='15'),
                text=True,
                capture_output=True,
            )
            self.assertEqual(r_sig.returncode, 143, f'B-18: Expected 143 on pre-gate SIGTERM, got {r_sig.returncode}; err={r_sig.stderr}')
            self.assertFalse(side_effect.exists(), 'B-18: Child MUST NOT execute after pre-gate SIGTERM')
            self.assertFalse(owner1.exists() or owner2.exists())

    # MARK: - B-19 (P2): label-merged-pr.yml masks arbitrary parenthetical qualifiers before sentence splitting

    def test_b32_19_label_merged_pr_handles_arbitrary_parenthetical_qualifiers_and_version_dots(self) -> None:
        wf_txt = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
        m = re.search(r"script:\s*\|\n(.*)", wf_txt, re.S)
        assert m, 'missing script block in label-merged-pr.yml'
        script_body = textwrap.dedent(m.group(1))
        # Wrap the workflow script in a Node harness with stubbed github/context/core!
        harness = textwrap.dedent(
            """
            const assert = require('assert');
            const scriptSrc = process.argv[1];
            async function runCase(body) {
              const labeled = [];
              const github = {
                rest: {
                  issues: {
                    get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
                    addLabels: async ({ issue_number, labels }) => { labeled.push([issue_number, labels]); },
                  },
                },
              };
              const context = {
                repo: { owner: 'xykong', repo: 'flux-markdown' },
                payload: {
                  repository: { default_branch: 'master' },
                  pull_request: { number: 99, merged: true, base: { ref: 'master' }, body },
                },
              };
              const core = { setFailed: (msg) => { throw new Error(msg); } };
              const fn = new Function('github', 'context', 'core', `return (async () => {\\n${scriptSrc}\\n})();`);
              await fn(github, context, core);
              return labeled.map(([n]) => n);
            }
            (async () => {
              assert.deepStrictEqual(
                await runCase('This does not (on Intel) fix #37, but fixes #38.'),
                [38],
                'Must exclude #37 with arbitrary parenthetical qualifier and still label #38'
              );
              assert.deepStrictEqual(
                await runCase('This does not (on macOS 11.0) fix #37.'),
                [],
                'Dot inside (on macOS 11.0) must not split negation from fix #37'
              );
              assert.deepStrictEqual(
                await runCase('This does not (yet) fix #37.'),
                [],
                'Existing (yet) control must still exclude #37'
              );
            })().catch(e => { console.error(e); process.exit(1); });
            """
        )
        res = subprocess.run(['node', '-e', harness, script_body], text=True, capture_output=True)
        self.assertEqual(res.returncode, 0, f'B-19 failed: {res.stderr}')

    # MARK: - B-20 (P2): Malformed 36-char QL session token increments invalidRecords

    def test_b32_20_diagnose_quicklook_session_counts_malformed_36char_token_as_invalid(self) -> None:
        script_txt = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
        self.assertIn('if(!uuid.test(m[1])){\n            out.capture.invalidRecords++;', script_txt)
        # Execute actual --summarize mode via diagnose-quicklook-session.sh!
        with tempfile.TemporaryDirectory() as td:
            log_file = Path(td) / 'log.json'
            cfg_file = Path(td) / 'cfg.json'
            self_tok = '11111111-1111-1111-1111-111111111111'
            finder_tok = '22222222-2222-2222-2222-222222222222'
            attempt_id = '33333333-3333-3333-3333-333333333333'
            exe = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'
            records = [
                {
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe,
                    'processID': 100,
                    'eventMessage': f'FluxQuickLookStage schema=2 token={finder_tok} version=1.0.0 build=1 attempt={attempt_id} context=quicklook stage=rendered error=none code=0',
                },
                {
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe,
                    'processID': 100,
                    'eventMessage': f'FluxQuickLookStage schema=2 token={"A" * 36} version=1.0.0 build=1 attempt={attempt_id} context=quicklook stage=rendererFailed error=WKErrorDomain code=1',
                },
            ]
            log_file.write_text(json.dumps(records), encoding='utf-8')
            cfg_file.write_text(json.dumps({
                'selfToken': self_tok,
                'finderToken': finder_tok,
                'expectedExecutable': exe,
                'version': '1.0.0',
                'build': '1',
                'observed': 'blank',
                'stream': 'completed',
                'streamExit': 0,
                'streamQuiesced': True,
                'selfTest': 'rendered',
            }), encoding='utf-8')
            r = subprocess.run(
                ['bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(log_file), str(cfg_file)],
                text=True,
                capture_output=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            summary = json.loads(r.stdout)
            self.assertGreaterEqual(summary['capture']['invalidRecords'], 1, 'B-20: 36-char AAAA token must increment invalidRecords')
            self.assertFalse(summary['visibleOutcomeMismatch'])
            self.assertEqual(summary['visibleOutcomeCorrelation'], 'uncorrelated-incomplete-capture')

    # MARK: - B-21 (P2): collect-update-evidence.sh flags forced subprocess-group cleanup as incomplete

    def test_b32_21_collect_update_evidence_flags_forced_cleanup_after_leader_exit_zero(self) -> None:
        script_txt = (ROOT / 'scripts/collect-update-evidence.sh').read_text(encoding='utf-8')
        m = re.search(r"capture\(\) \{.*?\n\}\n", script_txt, re.S)
        assert m, 'missing capture() in collect-update-evidence.sh'
        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td) / 'out'
            out_dir.mkdir()
            # Helper leader spawns a same-group child closing stdout/stderr, then leader exits 0!
            driver = textwrap.dedent(
                f"""
                set -euo pipefail
                output_dir="{out_dir}"
                cmd_timeout_sec=5
                max_output_bytes=65536
                COLLECTOR_HAD_ERROR=0
                ACTIVE_CAPTURE_PID=""
                ACTIVE_CAPTURE_LAUNCHING=0
                DEFERRED_SIGNAL=""
                on_collector_signal() {{ exit 143; }}
                {m.group(0)}
                capture lingering-probe /bin/bash -c '(/bin/sleep 30 >/dev/null 2>&1 </dev/null &); echo ok; exit 0'
                echo "COLLECTOR_HAD_ERROR=$COLLECTOR_HAD_ERROR"
                """
            )
            r = subprocess.run(['bash', '-c', driver], env=clean_git_env(), text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            checks = (out_dir / 'checks.txt').read_text(encoding='utf-8')
            self.assertIn('forcedCleanup=true', checks, f'B-21: checks.txt must record forcedCleanup=true; got: {checks!r}')
            self.assertIn('incomplete=true', checks)
            self.assertIn('COLLECTOR_HAD_ERROR=1', r.stdout)

    # MARK: - B-22 (P2): Issue 64 math probes reject duplicate JSON keys at first read

    def test_b32_22_issue64_math_probes_reject_duplicate_json_keys(self) -> None:
        http_mod = load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'verify_math_http_r32')
        res_url = 'http://127.0.0.1:9999/forbidden.svg'
        good_cases = [
            {
                'caseId': cid,
                'sourcePreserved': True,
                'followingFormulaRendered': True,
                'exportRejected': True,
                'feedbackTriggerPresent': True,
                'observedSource': http_mod.expected_math_case_source(cid, res_url),
            }
            for cid in sorted(http_mod.EXPECTED_MATH_CASE_IDS)
        ]
        # Duplicate top-level key in control JSON (false then true) MUST fail!
        with self.assertRaises(ValueError):
            http_mod.validate_probe_outputs(
                '{"loaded": false, "loaded": true}',
                json.dumps({'recovered': True, 'recoveryFormulaRendered': True, 'recoveryFormulaText': 'y=2', 'cases': good_cases}),
                resource_url=res_url,
            )
        # Duplicate per-case key exportRejected (false then true) MUST fail!
        dup_math = (
            '{"recovered": true, "recoveryFormulaRendered": true, "recoveryFormulaText": "y=2", "cases": ['
            + ','.join(
                json.dumps(c).replace('"exportRejected": true', '"exportRejected": false, "exportRejected": true', 1)
                if i == 0 else json.dumps(c)
                for i, c in enumerate(good_cases)
            )
            + ']}'
        )
        with self.assertRaises(ValueError):
            http_mod.validate_probe_outputs('{"loaded": true}', dup_math, resource_url=res_url)

        # Layout matrix reader MUST reject duplicate localScroll key in input JSON!
        with tempfile.TemporaryDirectory() as td:
            bad_case = Path(td) / 'layout-1-1-light.json'
            bad_case.write_text('{"cases": [{"localScroll": false, "localScroll": true}]}', encoding='utf-8')
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/issue64/verify-math-layout-matrix.py'), str(bad_case)],
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('Duplicate JSON key', r.stderr)

    # MARK: - B-23 (P2) & B-28 (P3): WebKit supervisor registers child PGID, preserves PROBE_DIR on inner SIGKILL, and keeps distinct exit 123 forced-cleanup

    def test_b32_23_and_28_webkit_supervisor_registers_pgid_preserves_probe_dir_and_distinguishes_forced_cleanup(self) -> None:
        webkit_txt = (ROOT / 'scripts/test-renderer-webkit.sh').read_text(encoding='utf-8')
        self.assertIn('FLUX_STAGE_CHILD_PGIDS_FILE', webkit_txt)
        self.assertIn('FLUX_WEBKIT_SUPERVISOR_DONE_MARKER', webkit_txt)

        # Test B-28: Surviving descendant drained via TERM produces exit 123 -> stage-supervisor records "forced-cleanup" (NOT "unresolved-group")!
        with tempfile.TemporaryDirectory() as td:
            run_dir = Path(td) / 'run'
            run_dir.mkdir()
            driver = textwrap.dedent(
                f"""
                set -euo pipefail
                source "{ROOT / 'scripts/issue64/stage-supervisor.sh'}"
                rc=0
                run_supervised_stage_rc "forced-stage" 5 "{run_dir}/out.log" "{run_dir}/err.log" "{run_dir}" -- \
                    /bin/bash -c '(/bin/sleep 30 &); exit 0' || rc=$?
                echo "STAGE_RC=$rc"
                """
            )
            r = subprocess.run(['bash', '-c', driver], env=clean_git_env(), text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('STAGE_RC=123', r.stdout, f'B-28: Expected 123 for drained forced cleanup; out={r.stdout!r} err={r.stderr!r}')
            rec = json.loads((run_dir / 'incomplete-stage.json').read_text(encoding='utf-8'))
            self.assertEqual(rec['stage'], 'forced-stage')
            self.assertEqual(rec['status'], 'forced-cleanup')
            self.assertEqual(rec['exitCode'], 123)

        # Verify test-issue64-math.sh maps 123 -> forced-cleanup
        math_txt = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        self.assertIn('ISSUE64_NATIVE_STATUS=forced-cleanup', math_txt)

    # MARK: - B-25 (P2) & B-26 (P2): ql-bench.sh propagates reset failures, requires exact counts, and kills surviving child when leader exits

    def test_b32_25_and_26_ql_bench_propagates_reset_failure_and_kills_surviving_child_after_leader_exit(self) -> None:
        # B-25: Stub qlmanage where `-r` fails (rc=2) while `-t` produces valid PNGs!
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            res_dir = root / 'results'
            fake_ql = root / 'fake-qlmanage'
            fake_ql.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-r" ]; then echo "reset failed" >&2; exit 2; fi\n'
                'out=""\n'
                'while [ $# -gt 0 ]; do\n'
                '  if [ "$1" = "-o" ]; then out="$2"; shift 2; continue; fi\n'
                '  shift\n'
                'done\n'
                'printf "PNGDATA" > "$out/sample.png"\n'
                'exit 0\n',
                encoding='utf-8',
            )
            fake_ql.chmod(0o755)
            r = subprocess.run(
                ['bash', str(ROOT / 'benchmark/ql-bench/ql-bench.sh'), '--warmup', '0', '--iterations', '1', '--fixture', '01-tiny'],
                env=clean_git_env(FLUX_QLMANAGE_BIN=str(fake_ql), FLUX_QL_BENCH_RESULTS_DIR=str(res_dir), FLUX_QL_RESET_SLEEP_SECONDS='0'),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r.returncode, 0, 'B-25: Reset failure MUST abort ql-bench even when thumbnails succeed')
            self.assertIn('reset failed', r.stderr)
            self.assertFalse((res_dir / 'ql-bench-latest.json').exists(), 'B-25: Must not write latest report after reset failure')

        # B-26: Leader exits 0 immediately while same-group child ignores TERM and holds stderr open -> MUST be SIGKILLed!
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            res_dir = root / 'results'
            child_pid_file = root / 'child.pid'
            fake_ql = root / 'fake-qlmanage-child'
            fake_ql.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-r" ]; then exit 0; fi\n'
                f'/bin/bash -c \'trap "" TERM; echo $$ > "{child_pid_file}"; exec /bin/sleep 60\' &\n'
                f'for _ in $(seq 1 50); do [ -s "{child_pid_file}" ] && break; /bin/sleep 0.01; done\n'
                'exit 0\n',
                encoding='utf-8',
            )
            fake_ql.chmod(0o755)
            r = subprocess.run(
                ['bash', str(ROOT / 'benchmark/ql-bench/ql-bench.sh'), '--warmup', '0', '--iterations', '1', '--fixture', '01-tiny'],
                env=clean_git_env(
                    FLUX_QLMANAGE_BIN=str(fake_ql),
                    FLUX_QL_BENCH_RESULTS_DIR=str(res_dir),
                    FLUX_QL_BENCH_TIMEOUT_SECONDS='0.3',
                    FLUX_QL_RESET_SLEEP_SECONDS='0',
                ),
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertTrue(child_pid_file.is_file(), f'B-26: child.pid missing; out={r.stdout!r} err={r.stderr!r}')
            cpid = int(child_pid_file.read_text(encoding='utf-8').strip())
            alive = True
            try:
                os.kill(cpid, 0)
            except ProcessLookupError:
                alive = False
            self.assertFalse(alive, f'B-26: Surviving TERM-ignoring child pid={cpid} must be SIGKILLed after leader exits')

    # MARK: - B-27 (P2): JS benchmark decouples cold runs from warmup and handles singleton variance cleanly

    def test_b32_27_js_bench_decouples_cold_runs_and_handles_singleton_stats(self) -> None:
        bench_txt = (ROOT / 'benchmark/js-bench/bench.mjs').read_text(encoding='utf-8')
        m = re.search(r"function stats\(samples\) \{.*?\n\}", bench_txt, re.S)
        assert m, 'missing stats() in bench.mjs'
        node_code = textwrap.dedent(
            f"""
            const assert = require('assert');
            {m.group(0)}
            assert.throws(() => stats([]), /empty/i, 'Empty samples must throw instead of returning 0 ms');
            const s1 = stats([12.5]);
            assert.strictEqual(s1.n, 1);
            assert.strictEqual(s1.stddev, 0);
            assert.strictEqual(s1.cv, 0);
            assert.strictEqual(JSON.parse(JSON.stringify(s1)).stddev, 0);
            assert.strictEqual(JSON.parse(JSON.stringify(s1)).cv, 0);
            """
        )
        r = subprocess.run(['node', '-e', node_code], text=True, capture_output=True)
        self.assertEqual(r.returncode, 0, f'B-27 failed: {r.stderr}')
        self.assertIn('const COLD_BENCH_RUNS = parseStrictIntArg', bench_txt)
        self.assertIn('const coldTotal = COLD_WARMUP_RUNS + COLD_BENCH_RUNS;', bench_txt)

    # MARK: - B-29 (P3): check-links.sh does not descend into image alt text while still checking links wrapping images

    def test_b32_29_check_links_ignores_image_alt_markdown_and_preserves_wrapping_links(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            md = Path(td) / 'doc.md'
            md.write_text(
                '![A [caption](missing.md)](/Tests/fixtures/images/logo.png)\n'
                '\n'
                '[![Logo](/Tests/fixtures/images/logo.png)](/Makefile)\n',
                encoding='utf-8',
            )
            r_ok = subprocess.run(['bash', str(ROOT / 'scripts/check-links.sh'), str(md)], text=True, capture_output=True)
            self.assertEqual(r_ok.returncode, 0, f'B-29: Image alt link-like text must NOT fail link check; err={r_ok.stderr}')

            # Verify a broken link wrapping a valid image STILL fails with accurate line number!
            md_bad = Path(td) / 'doc_bad.md'
            md_bad.write_text(
                '![Multiline\nalt [ignored](missing1.md)](/Tests/fixtures/images/logo.png)\n'
                '\n'
                '[![Logo](/Tests/fixtures/images/logo.png)](missing-wrapper.md)\n',
                encoding='utf-8',
            )
            r_bad = subprocess.run(['bash', str(ROOT / 'scripts/check-links.sh'), str(md_bad)], text=True, capture_output=True)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn('missing-wrapper.md', r_bad.stderr)
            self.assertNotIn('missing1.md', r_bad.stderr)

    # MARK: - B-30 (P3): feishu-upstream-watch.cjs clears inconsistentObservations on baseline reset

    def test_b32_30_feishu_upstream_watch_clears_inconsistent_observations_on_baseline_reset(self) -> None:
        node_code = textwrap.dedent(
            """
            const assert = require('assert');
            const mod = require(process.argv[1]);
            const issue = {
              title: 'Apply for FluxMarkdown',
              state: 'open',
              state_reason: null,
              labels: [],
              html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
            };
            const state = {};
            let saved = null;
            const save = () => { saved = JSON.parse(JSON.stringify(state)); };
            // 1. Seed baseline with comment 23 at t2.
            const initRes = mod.prepareNextDelivery(
              state,
              issue,
              [{ id: 23, updated_at: '2026-12-20T00:00:00Z', body: 'newer', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-23', user: { login: 'alice' } }],
              save,
              { allowBaselineInit: true }
            );
            assert.strictEqual(initRes.status, 'baseline-initialized');
            // 2. Supply older timestamp t1 -> records inconsistentObservations['23']!
            const reg = mod.prepareNextDelivery(
              state,
              issue,
              [{ id: 23, updated_at: '2026-12-19T00:00:00Z', body: 'older', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-23', user: { login: 'alice' } }],
              save,
              { allowBaselineInit: false }
            );
            assert(state.inconsistentObservations && state.inconsistentObservations['23'], 'Expected inconsistentObservations[23] after regression');

            // 3. Explicit baseline reset with NO comments -> MUST clear inconsistentObservations completely!
            const resetRes = mod.prepareNextDelivery(
              state,
              issue,
              [],
              save,
              { allowBaselineInit: true }
            );
            assert.strictEqual(resetRes.status, 'baseline-initialized');
            assert.deepStrictEqual(state.comments, {});
            assert.strictEqual(state.inconsistentObservations, undefined, 'B-30: inconsistentObservations must be cleared on baseline reset');
            assert.strictEqual(saved.inconsistentObservations, undefined);

            // 4. Subsequent empty snapshot stays up-to-date with no obsolete inconsistentObservations.
            const nextRes = mod.prepareNextDelivery(state, issue, [], save, { allowBaselineInit: false });
            assert.strictEqual(nextRes.status, 'up-to-date');
            assert.strictEqual(state.inconsistentObservations, undefined);
            """
        )
        r = subprocess.run(['node', '-e', node_code, str(ROOT / 'scripts/feishu-upstream-watch.cjs')], text=True, capture_output=True)
        self.assertEqual(r.returncode, 0, f'B-30 failed: {r.stderr}')


if __name__ == '__main__':
    unittest.main()
