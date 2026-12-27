#!/usr/bin/env python3
"""Isolated Round 30 regression suite covering build, release, installer, workflow, diagnostic,
and Issue 64 hardening (B30-01..B30-31; B30-29 is also verified in ReleaseEntitlementsTests.swift)."""
from __future__ import annotations

import atexit
import hashlib
import importlib.util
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
import textwrap
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r30-qllock-')
atexit.register(shutil.rmtree, _ISO_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R30 = create_suite_ql_isolation_dir('flux-r30-ql-')
def clean_git_env(base=None, **overrides) -> dict[str, str]:
    src = os.environ if base is None else base
    env = {k: v for k, v in src.items() if not k.startswith('GIT_') and not k.startswith('FLUX_QL_USER_')}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R30)
    env.update(overrides)
    return env


def _load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


def _extract_heredoc(script_path: Path, tag: str, occurrence: int = 0) -> str:
    lines = script_path.read_text(encoding='utf-8').splitlines()
    found = 0
    for idx, line in enumerate(lines):
        if f"<<'{tag}'" in line or f'<<"{tag}"' in line or line.rstrip().endswith(f'<<{tag}'):
            if found == occurrence:
                body = []
                for j in range(idx + 1, len(lines)):
                    if lines[j].strip() == tag:
                        return '\n'.join(body) + '\n'
                    body.append(lines[j])
                raise AssertionError(f'Unterminated heredoc {tag} in {script_path}')
            found += 1
    raise AssertionError(f'Heredoc {tag} occurrence {occurrence} not found in {script_path}')


def _extract_perl_supervisor(script_path: Path) -> str:
    txt = script_path.read_text(encoding='utf-8')
    m = re.search(r"PERL_GROUP_SUPERVISOR='\n(.*?)\n'", txt, re.S)
    assert m, f'Could not find PERL_GROUP_SUPERVISOR in {script_path}'
    return m.group(1)


def _git(repo: Path, *args: str, env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ['git', '-C', str(repo), *args],
        env=env or clean_git_env(),
        capture_output=True,
        text=True,
        check=check,
    )


def _init_git_repo(repo: Path, files: dict[str, str | bytes]) -> str:
    repo.mkdir(parents=True, exist_ok=True)
    env = clean_git_env(
        GIT_AUTHOR_NAME='Tester',
        GIT_AUTHOR_EMAIL='tester@example.com',
        GIT_COMMITTER_NAME='Tester',
        GIT_COMMITTER_EMAIL='tester@example.com',
    )
    _git(repo, 'init', '-b', 'master', env=env)
    _git(repo, 'config', 'user.name', 'Tester', env=env)
    _git(repo, 'config', 'user.email', 'tester@example.com', env=env)
    for rel, content in files.items():
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            p.write_bytes(content)
        else:
            p.write_text(content, encoding='utf-8')
    _git(repo, 'add', '-A', env=env)
    _git(repo, 'commit', '-m', 'init', env=env)
    return _git(repo, 'rev-parse', 'HEAD', env=env).stdout.strip()


def _make_disposable_app(app_path: Path, *, version: str = '1.2.3', build: str = '973', marker: str = 'v1') -> Path:
    macos = app_path / 'Contents/MacOS'
    res = app_path / 'Contents/Resources'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    info = {
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
        'CFBundleExecutable': 'FluxMarkdown',
    }
    (app_path / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    exe = macos / 'FluxMarkdown'
    exe.write_text(f'#!/bin/bash\n# {marker}\nexit 0\n', encoding='utf-8')
    exe.chmod(0o755)
    (res / 'marker.txt').write_text(marker, encoding='utf-8')
    return app_path


class Round30ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B30-01: Version bump builds private index from pinned parent & frozen bytes, never overwrites staged edits
    def test_b30_01_release_bump_isolated_index_preserves_concurrent_staged_edit(self):
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        self.assertNotIn('git commit --only -m "chore(release): bump version', rel_src)
        self.assertNotIn("['git', 'add', '--', version_file, changelog_file]", rel_src)

        commit_bump_code = _extract_heredoc(ROOT / 'scripts/release.sh', 'PY_COMMIT_BUMP')
        guard_py = _extract_heredoc(ROOT / 'scripts/release-repo-guard.sh', 'PY_GIT_INDEX_SYNC')
        with tempfile.TemporaryDirectory(prefix='flux-b30-01-') as d:
            repo = Path(d) / 'repo'
            orig_cl = '# Changelog\n\n## [Unreleased]\n- Fix bug\n'
            new_cl = '# Changelog\n\n## [Unreleased]\n_无待发布的变更_\n\n## [1.2.3] - 2026-12-25\n- Fix bug\n'
            base_oid = _init_git_repo(repo, {'.version': '1.1.2\n', 'CHANGELOG.md': orig_cl})
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            staged_ver = art / 'staged.version'
            staged_cl = art / 'staged.changelog'
            staged_ver.write_text('1.2.3\n', encoding='utf-8')
            staged_cl.write_text(new_cl, encoding='utf-8')
            intent_p = art / 'prep-intent-v1.2.3.json'
            intent_p.write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'base_commit': base_oid,
                'new_version_sha256': hashlib.sha256(b'1.2.3\n').hexdigest(),
                'changelog_sha256': hashlib.sha256(new_cl.encode('utf-8')).hexdigest(),
            }), encoding='utf-8')
            # Write generated files on disk, then stage a DIFFERENT user edit to CHANGELOG.md in the real index!
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(new_cl, encoding='utf-8')
            iso_env = clean_git_env(
                FLUX_GIT_INDEX_SYNC_PY=guard_py,
                GIT_AUTHOR_NAME='Tester',
                GIT_AUTHOR_EMAIL='tester@example.com',
                GIT_COMMITTER_NAME='Tester',
                GIT_COMMITTER_EMAIL='tester@example.com',
            )
            user_staged_oid = subprocess.check_output(
                ['git', '-C', str(repo), 'hash-object', '-w', '--stdin'],
                input=b'# user next-change staged blob\n',
                env=iso_env,
            ).decode('utf-8').strip()
            _git(repo, 'update-index', '--cacheinfo', f'100644,{user_staged_oid},CHANGELOG.md', env=iso_env)

            res = subprocess.run(
                [sys.executable, '-c', commit_bump_code, base_oid, '.version', 'CHANGELOG.md', '1.2.3', str(staged_ver), str(staged_cl), str(intent_p)],
                cwd=repo,
                env=iso_env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, 'B30-01: Must refuse commit when concurrent staged CHANGELOG.md exists')
            self.assertEqual(_git(repo, 'rev-parse', 'HEAD', env=iso_env).stdout.strip(), base_oid)
            self.assertEqual(
                _git(repo, 'ls-files', '--stage', '--', 'CHANGELOG.md', env=iso_env).stdout.split()[1],
                user_staged_oid,
                'B30-01: Concurrent staged CHANGELOG.md blob must remain untouched',
            )

            # Now reset index to base and verify clean private-index bump succeeds cleanly!
            _git(repo, 'reset', '--mixed', base_oid, env=iso_env)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(new_cl, encoding='utf-8')
            res_ok = subprocess.run(
                [sys.executable, '-c', commit_bump_code, base_oid, '.version', 'CHANGELOG.md', '1.2.3', str(staged_ver), str(staged_cl), str(intent_p)],
                cwd=repo,
                env=iso_env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            new_oid = res_ok.stdout.strip()
            self.assertNotEqual(new_oid, base_oid)
            self.assertEqual(_git(repo, 'rev-parse', 'refs/heads/master', env=iso_env).stdout.strip(), new_oid)
            self.assertEqual(_git(repo, 'status', '--porcelain', '--untracked-files=no', env=iso_env).stdout.strip(), '')

    # MARK: - B30-02: Tap updater refuses switched local branch and binds refs/heads/master
    def test_b30_02_tap_updater_refuses_switched_branch_and_pins_master(self):
        commit_int_code = _extract_heredoc(ROOT / 'scripts/update-homebrew-cask.sh', 'PY_COMMIT_INT')
        guard_py = _extract_heredoc(ROOT / 'scripts/release-repo-guard.sh', 'PY_GIT_INDEX_SYNC')
        with tempfile.TemporaryDirectory(prefix='flux-b30-02-') as d:
            tap = Path(d) / 'tap'
            orig_cask = 'cask "flux-markdown" do\n  version "1.0.0"\nend\n'
            new_cask = 'cask "flux-markdown" do\n  version "1.2.3"\nend\n'
            base_oid = _init_git_repo(tap, {
                'Casks/flux-markdown.rb': orig_cask,
                'Drafts/flux-markdown-official.rb': orig_cask,
            })
            iso_env = clean_git_env(
                FLUX_GIT_INDEX_SYNC_PY=guard_py,
                GIT_AUTHOR_NAME='Tester',
                GIT_AUTHOR_EMAIL='tester@example.com',
                GIT_COMMITTER_NAME='Tester',
                GIT_COMMITTER_EMAIL='tester@example.com',
            )
            # Render updated casks, then switch tap worktree to another branch at the SAME base commit!
            (tap / 'Casks/flux-markdown.rb').write_text(new_cask, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(new_cask, encoding='utf-8')
            _git(tap, 'checkout', '-b', 'other-branch', env=iso_env)
            new_sha = hashlib.sha256(new_cask.encode('utf-8')).hexdigest()

            res = subprocess.run(
                [
                    sys.executable, '-c', commit_int_code,
                    str(tap), 'chore(cask): update to v1.2.3',
                    'Casks/flux-markdown.rb', new_sha,
                    'Drafts/flux-markdown-official.rb', new_sha,
                    str(ROOT / 'scripts'), base_oid,
                ],
                cwd=tap,
                env=iso_env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, 'B30-02: Must refuse commit after switching away from master')
            self.assertEqual(_git(tap, 'rev-parse', 'refs/heads/other-branch', env=iso_env).stdout.strip(), base_oid)
            self.assertEqual(_git(tap, 'rev-parse', 'refs/heads/master', env=iso_env).stdout.strip(), base_oid)

    # MARK: - B30-03 & B30-20: SIGTERM during scratch index update releases owned index.lock + finite timeout validation
    def test_b30_03_and_20_git_index_sync_sigterm_cleanup_and_timeout_validation(self):
        sync_mod = _load_py_module(ROOT / 'scripts/git_index_sync.py', 'r30_git_index_sync')
        # B30-20: Reject nan, inf, -inf, 0, negative, boolean, huge timeout values!
        for bad in ('nan', 'NaN', 'inf', '-inf', '0', '-1', '0.001', '601', '', True, float('nan'), float('inf')):
            with self.assertRaises(ValueError, msg=f'Expected rejection for {bad!r}'):
                sync_mod.parse_git_index_lock_timeout(bad)
        self.assertAlmostEqual(sync_mod.parse_git_index_lock_timeout('0.5'), 0.5)

        # Verify bash helper validate_git_index_lock_timeout rejects nan/inf cleanly BEFORE any ref update
        for bad_env in ('nan', 'inf'):
            r_val = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh" && validate_git_index_lock_timeout'],
                env=clean_git_env(FLUX_GIT_INDEX_LOCK_TIMEOUT=bad_env),
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(r_val.returncode, 0, f'B30-20: bash validator must reject {bad_env}')

        # B30-03 & B31-44: Send SIGTERM while `git update-index` is running on the scratch index ->
        # must NOT strand index.lock, AND run driver in an owned session with bounded group teardown
        # in `finally` (retaining temp dir if ownership remains unresolved)!
        tmp = Path(tempfile.mkdtemp(prefix='flux-b30-03-'))
        proc = None
        unresolved_group = False
        try:
            repo = tmp / 'repo'
            iso_env = clean_git_env()
            _init_git_repo(repo, {'appcast.xml': '<v1/>\n'})
            orig_oid = _git(repo, 'ls-files', '--stage', '--', 'appcast.xml', env=iso_env).stdout.split()[1]
            new_oid = subprocess.check_output(
                ['git', '-C', str(repo), 'hash-object', '-w', '--stdin'], input=b'<v2/>\n', env=iso_env
            ).decode('utf-8').strip()

            fake_bin = tmp / 'fakebin'
            fake_bin.mkdir()
            ready_file = tmp / 'in-update-index.ready'
            real_git = shutil.which('git')
            assert real_git
            git_wrap = fake_bin / 'git'
            git_wrap.write_text(
                f'#!/bin/bash\n'
                f'for a in "$@"; do\n'
                f'  if [ "$a" = "update-index" ]; then\n'
                f'    printf ready > "{ready_file}"\n'
                f'    sleep 0.6\n'
                f'    break\n'
                f'  fi\n'
                f'done\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            git_wrap.chmod(0o755)
            marker_file = tmp / 'sync-marker.json'
            marker_file.write_text('{"keep":true}\n', encoding='utf-8')
            driver = textwrap.dedent(f"""
                import sys
                sys.path.insert(0, {str(ROOT / 'scripts')!r})
                import git_index_sync
                git_index_sync.sync_git_index_entries_atomically(
                    {str(repo)!r},
                    {{'appcast.xml': {{'orig_idx_mode': '100644', 'orig_idx_oid': {orig_oid!r}, 'new_mode': '100644', 'new_oid': {new_oid!r}}}}},
                    lock_timeout=5.0,
                    marker_hint={str(marker_file)!r},
                )
            """)
            sub_env = clean_git_env(PATH=f'{fake_bin}:{os.environ.get("PATH", "")}')
            proc = subprocess.Popen(
                [sys.executable, '-c', driver],
                env=sub_env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            dl = time.monotonic() + 10.0
            while time.monotonic() < dl and not ready_file.exists():
                if proc.poll() is not None:
                    break
                time.sleep(0.02)
            self.assertTrue(ready_file.exists(), 'Wrapper did not enter git update-index')
            self.assertTrue((repo / '.git/index.lock').exists(), 'index.lock must be held during scratch update-index')
            proc.send_signal(signal.SIGTERM)
            _, err = proc.communicate(timeout=10)
            self.assertEqual(proc.returncode, 143, f'Expected SIGTERM exit 143, got {proc.returncode}: {err}')
            self.assertFalse((repo / '.git/index.lock').exists(), f'B30-03: SIGTERM must NOT strand .git/index.lock! stderr={err}')
            self.assertTrue(marker_file.is_file(), 'B30-03: Sync journal must remain preserved after SIGTERM')
        finally:
            if proc is not None:
                pgid = proc.pid
                def _group_alive() -> bool:
                    try:
                        os.killpg(pgid, 0)
                        return True
                    except ProcessLookupError:
                        return False
                    except PermissionError:
                        return True
                if proc.poll() is None or _group_alive():
                    try:
                        os.killpg(pgid, signal.SIGTERM)
                    except OSError:
                        pass
                    t_dl = time.monotonic() + 1.5
                    while time.monotonic() < t_dl and (proc.poll() is None or _group_alive()):
                        if proc.poll() is None:
                            try:
                                proc.wait(timeout=0.05)
                            except subprocess.TimeoutExpired:
                                pass
                        else:
                            time.sleep(0.02)
                if proc.poll() is None or _group_alive():
                    try:
                        os.killpg(pgid, signal.SIGKILL)
                    except OSError:
                        pass
                    k_dl = time.monotonic() + 2.0
                    while time.monotonic() < k_dl and (proc.poll() is None or _group_alive()):
                        if proc.poll() is None:
                            try:
                                proc.wait(timeout=0.05)
                            except subprocess.TimeoutExpired:
                                pass
                        else:
                            time.sleep(0.02)
                if proc.poll() is None or _group_alive():
                    unresolved_group = True
            if unresolved_group:
                sys.stderr.write(f'WARNING: preserving {tmp} because test process group remained unresolved\n')
            else:
                shutil.rmtree(tmp, ignore_errors=True)

    # MARK: - B30-04 & B30-19: Remote build promotion verifies displaced identity + post-hash deadline
    def test_b30_04_and_19_remote_promotion_verified_displaced_cleanup_and_deadline(self):
        src = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        # B30-04: Must NEVER blindly run `shutil.rmtree(extract_dir, ignore_errors=True)` on swap or finally!
        self.assertNotIn('shutil.rmtree(extract_dir, ignore_errors=True)', src)
        self.assertIn("displaced_cleanup_mismatch", src)
        self.assertIn("displaced_cleanup_pending", src)
        # B30-19: Deadline rechecked AFTER candidate verification BEFORE atomic swap and fallback placement!
        self.assertIn('deadline exceeded after candidate verification', src)
        self.assertIn('deadline exceeded after fallback candidate verification', src)

    # MARK: - B30-05 & B30-17: Appcast fallback no-replace restore + strict recovery JSON reconciliation
    def test_b30_05_and_17_appcast_fallback_no_replace_restore_and_strict_recovery_reconcile(self):
        mod = _load_py_module(ROOT / 'scripts/write-appcast-item.py', 'r30_write_appcast')
        with tempfile.TemporaryDirectory(prefix='flux-b30-05-') as d:
            tmp = Path(d)
            # B30-05: Fallback link EIO with concurrent save recreating appcast.xml must preserve BOTH files!
            appcast = tmp / 'appcast.xml'
            prior_bytes = b'<rss>prior</rss>\n'
            new_concurrent_bytes = b'<rss>concurrent-editor-save</rss>\n'
            appcast.write_bytes(prior_bytes)

            real_link = os.link
            calls = {'n': 0}

            def link_eio_then_concurrent_save(src, dst):
                # B31-30: Allow the same-directory hard-link preflight probe to succeed so we
                # exercise EIO + concurrent save on the actual `appcast.xml` placement call.
                if '.linkprobe.' in str(dst):
                    return real_link(src, dst)
                calls['n'] += 1
                if calls['n'] == 1:
                    # Simulate concurrent editor saving a new file right as exclusive link hits EIO!
                    Path(dst).write_bytes(new_concurrent_bytes)
                    raise OSError(5, 'Input/output error')
                return real_link(src, dst)

            with mock.patch.dict(os.environ, {'FLUX_TEST_DISABLE_RENAME_SWAP': '1'}):
                with mock.patch('os.link', side_effect=link_eio_then_concurrent_save):
                    with self.assertRaises(OSError) as ctx:
                        mod._atomic_publish_checked_appcast(appcast, '<rss>generated</rss>\n', prior_bytes)
            self.assertEqual(appcast.read_bytes(), new_concurrent_bytes, 'B30-05: Concurrent save at appcast.xml must NOT be overwritten!')
            displaced_baks = list(tmp.glob('.appcast.xml.displaced.*.bak'))
            self.assertEqual(len(displaced_baks), 1, 'B30-05: Displaced prior feed must be preserved')
            self.assertEqual(displaced_baks[0].read_bytes(), prior_bytes)
            self.assertIn(str(displaced_baks[0]), str(ctx.exception))
            self.assertIn(str(appcast), str(ctx.exception))

            # B30-17: Unrelated .note.recovery.json MUST NOT be deleted, and valid map with mismatched backup MUST be retained!
            note_receipt = tmp / 'note'
            unrelated_rec = tmp / '.note.recovery.json'
            unrelated_rec.write_text('{"keep":true}\n', encoding='utf-8')
            mod._reconcile_prior_receipt_recovery(note_receipt)
            self.assertTrue(unrelated_rec.is_file(), 'B30-17: Unrelated .recovery.json must be preserved untouched')
            self.assertEqual(unrelated_rec.read_text(encoding='utf-8'), '{"keep":true}\n')

            # Valid recovery map pointing at a backup whose bytes diverged -> retain BOTH backup AND map!
            receipt2 = tmp / 'receipt.sha256'
            disp2 = tmp / '.receipt.sha256.displaced.bak'
            disp2.write_text('c' * 64 + '\n', encoding='utf-8')
            st2 = os.lstat(disp2)
            rec2 = tmp / '.receipt.sha256.recovery.json'
            rec2.write_text(json.dumps({
                'status': 'displaced',
                'receipt_path': str(receipt2),
                'appcast_sha256': 'a' * 64,
                'prior_sha256': 'b' * 64,  # mismatches disp2 bytes!
                'prior_dev_ino': [st2.st_dev, st2.st_ino],
                'displaced_path': str(disp2),
            }), encoding='utf-8')
            mod._reconcile_prior_receipt_recovery(receipt2)
            self.assertTrue(disp2.is_file(), 'B30-17: Mismatched displaced backup must be preserved')
            self.assertTrue(rec2.is_file(), 'B30-17: Recovery map must be retained while displaced backup is unresolved')

    # MARK: - B30-06, B30-14, B30-16: MacPorts lock reservation, reverse-swap verification, checked digest
    def test_b30_06_14_16_macports_lock_reservation_reverse_swap_and_checked_digest(self):
        preflight_code = _extract_heredoc(ROOT / 'scripts/create_macports_tarball.sh', 'PY_PREFLIGHT_COLLIDE')
        with tempfile.TemporaryDirectory(prefix='flux-b30-06-') as d:
            tmp = Path(d)
            art = tmp / 'build/artifacts'
            art.mkdir(parents=True)
            lock_p = art / '.macports-export.lock'
            # B30-06: Both FLUX_PORTFILE_INTENT_OUT and FLUX_PORTFILE_DIGEST_OUT colliding with .macports-export.lock MUST fail!
            for idx_arg in (2, 3):
                args = [str(art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'), str(tmp / 'macports/Portfile'), '', '', '1.2.3', str(art)]
                args[idx_arg] = str(lock_p)
                r = subprocess.run([sys.executable, '-c', preflight_code, *args], cwd=tmp, capture_output=True, text=True, timeout=10)
                self.assertNotEqual(r.returncode, 0, f'B30-06: Must reject auxiliary path aliasing .macports-export.lock (slot {idx_arg})')

        mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
        # B30-06: Non-truncating O_CREAT|O_RDWR lock open + identity check (no `open(lock_path, "w")`)!
        self.assertNotIn('open(lock_path, "w"', mp_src)
        self.assertIn('_acquire_export_lock', mp_src)
        # B30-14: Reverse exchange verifies BOTH sides before clearing preservation flags!
        self.assertIn('concurrent_tarball_conflict', mp_src)
        self.assertIn('rev_tmp_ok and rev_live_ok', mp_src)
        # B30-16: Digest receipt uses exclusive / reversible swap instead of blind os.replace(dtmp, dp)!
        self.assertNotIn('os.replace(dtmp, dp)', mp_src)

    # MARK: - B30-07: Round 29 git-index test never touches an inherited external GIT_DIR
    def test_b30_07_round29_git_index_test_isolated_from_inherited_git_dir(self):
        with tempfile.TemporaryDirectory(prefix='flux-b30-07-') as d:
            ext_repo = Path(d) / 'external-caller'
            _init_git_repo(ext_repo, {'a.txt': 'v1\n'})
            ext_git_dir = (ext_repo / '.git').resolve()
            before_idx = (ext_git_dir / 'index').read_bytes()
            before_objs = sorted(str(p.relative_to(ext_git_dir)) for p in (ext_git_dir / 'objects').rglob('*') if p.is_file())

            env = clean_git_env(GIT_DIR=str(ext_git_dir), GIT_WORK_TREE=str(ext_repo))
            res = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/tests/round29-scripts-hardening.test.py'),
                 'Round29ScriptsHardeningTests.test_b29_04_05_06_git_index_sync_checked_write_concurrent_edit_and_timeout'],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 0, f'B30-07: isolated test failed under inherited GIT_DIR:\n{res.stdout}\n{res.stderr}')
            after_idx = (ext_git_dir / 'index').read_bytes()
            after_objs = sorted(str(p.relative_to(ext_git_dir)) for p in (ext_git_dir / 'objects').rglob('*') if p.is_file())
            self.assertEqual(after_idx, before_idx, 'B30-07: External caller GIT_DIR index was modified!')
            self.assertEqual(after_objs, before_objs, 'B30-07: External caller GIT_DIR received test objects!')

    # MARK: - B30-08 & B30-21: Installer supervisors fail closed on TERM-responsive descendants & reject sub-resolution timeouts
    def test_b30_08_and_21_installers_term_responsive_descendant_and_timeout_grammar(self):
        # Verify zero python3 in vendor installer!
        vendor_txt = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        self.assertNotIn('python3', vendor_txt.lower(), 'Vendor installer must contain ZERO python3 references!')

        for name, script_rel, has_marker_arg in (
            ('vendor', 'scripts/install-flux-markdown.sh', True),
            ('dev', 'scripts/install.sh', False),
        ):
            sup = _extract_perl_supervisor(ROOT / script_rel)
            with tempfile.TemporaryDirectory(prefix=f'flux-b30-08-{name}-') as d:
                tmp = Path(d)
                out_f, err_f = str(tmp / 'o'), str(tmp / 'e')
                unres_f, user_unres_f = str(tmp / 'u1'), str(tmp / 'u2')
                base_args = [out_f, err_f, unres_f, user_unres_f] + ([''] if has_marker_arg else [])

                # 1) B30-08: TERM-responsive lingering child -> MUST return nonzero (143), NOT 0!
                r_term = subprocess.run(
                    ['/usr/bin/perl', '-e', sup, '--', '5', *base_args, '/bin/bash', '-c', 'sleep 4 & exit 0'],
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r_term.returncode, 143, f'B30-08 ({name}): TERM-responsive lingering descendant must exit 143, got {r_term.returncode}')

                # 2) B30-08: TERM-ignoring lingering child -> escalates to KILL and exits 137!
                r_kill = subprocess.run(
                    ['/usr/bin/perl', '-e', sup, '--', '5', *base_args, '/bin/bash', '-c', '(trap "" TERM; sleep 4) & exit 0'],
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r_kill.returncode, 137, f'B30-08 ({name}): TERM-ignoring lingering descendant must exit 137, got {r_kill.returncode}')

                # 3) B30-08: Natural fast teardown within 0.5s grace -> exits 0!
                r_nat = subprocess.run(
                    ['/usr/bin/perl', '-e', sup, '--', '5', *base_args, '/bin/bash', '-c', 'sleep 0.05 & exit 0'],
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r_nat.returncode, 0, f'B30-08 ({name}): Fast natural teardown must exit 0, got {r_nat.returncode}')

                # 4) B30-21: Below-resolution timeout `1e-05` or `0.00001` MUST be rejected (exit 2), NEVER expanded to 15s!
                for bad_t in ('1e-05', '0.00001', '0', '121', 'nan'):
                    r_bad = subprocess.run(
                        ['/usr/bin/perl', '-e', sup, '--', bad_t, *base_args, '/bin/sleep', '0.15'],
                        capture_output=True, text=True, timeout=5,
                    )
                    self.assertEqual(r_bad.returncode, 2, f'B30-21 ({name}): invalid/sub-resolution timeout {bad_t!r} must exit 2, got {r_bad.returncode}')

                # Valid exponent-form within [0.01, 120] (e.g. 5e-2 = 0.05s) times out a 0.5s sleep (124)!
                r_exp = subprocess.run(
                    ['/usr/bin/perl', '-e', sup, '--', '5e-2', *base_args, '/bin/sleep', '0.5'],
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(r_exp.returncode, 124, f'B30-21 ({name}): valid 5e-2 timeout must time out sleep 0.5 with 124, got {r_exp.returncode}')

        # Also test install.sh top-level rejection of FLUX_INSTALL_CMD_TIMEOUT_SECONDS=0.00001!
        r_dev_to = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'development', '/tmp/nonexistent-b30-21.app'],
            env=clean_git_env(FLUX_INSTALL_CMD_TIMEOUT_SECONDS='0.00001'),
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(r_dev_to.returncode, 2, f'B30-21: install.sh must reject 0.00001 timeout with exit 2: {r_dev_to.stderr}')

    # MARK: - B30-09 & B30-10: Trailing-LF path rejection + quarantined rollback cleanup
    def test_b30_09_and_10_installers_trailing_lf_rejection_and_quarantined_rollback(self):
        with tempfile.TemporaryDirectory(prefix='flux-b30-09-') as d:
            tmp = Path(d)
            sibling = tmp / 'example'
            sibling.mkdir()
            sibling_app = _make_disposable_app(sibling / 'FluxMarkdown.app', marker='PRECIOUS-SIBLING')
            src_app = _make_disposable_app(tmp / 'source/FluxMarkdown.app', marker='NEW-SRC')
            lf_appdir = str(sibling) + '\n'

            # Vendor installer: --appdir ending in LF MUST be rejected before mkdir or touching sibling!
            r_v = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', lf_appdir],
                env=clean_git_env(),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_v.returncode, 2, f'B30-09 vendor must reject trailing LF appdir: {r_v.stderr}')
            self.assertFalse(Path(lf_appdir).exists(), 'B30-09 vendor must NOT create trailing-LF directory')
            self.assertEqual((sibling_app / 'Contents/Resources/marker.txt').read_text(encoding='utf-8'), 'PRECIOUS-SIBLING')

            # Dev installer: FLUX_INSTALL_APPDIR ending in LF AND explicit APP_PATH ending in LF MUST be rejected!
            r_d1 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'development', str(src_app)],
                env=clean_git_env(FLUX_INSTALL_APPDIR=lf_appdir),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_d1.returncode, 2, f'B30-09 dev must reject trailing LF FLUX_INSTALL_APPDIR: {r_d1.stderr}')
            r_d2 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'development', str(src_app) + '\n'],
                env=clean_git_env(FLUX_INSTALL_APPDIR=str(tmp / 'clean-dst')),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_d2.returncode, 2, f'B30-09 dev must reject trailing LF APP_PATH: {r_d2.stderr}')

        # B30-10: Neither installer runs bare `rm -rf` on `previous.app` in unswap/rev-prev rollback paths!
        for script_rel in ('scripts/install-flux-markdown.sh', 'scripts/install.sh'):
            txt = (ROOT / script_rel).read_text(encoding='utf-8')
            self.assertNotIn('rm -rf "$work/previous.app" 2>/dev/null', txt, f'B30-10: bare rollback rm -rf found in {script_rel}')
            self.assertNotIn('rm -rf "$STAGE_DIR/previous.app" 2>/dev/null', txt, f'B30-10: bare rollback rm -rf found in {script_rel}')
            self.assertIn('remove_verified_bundle_quarantined', txt)

    # MARK: - B30-11, B30-16, B30-18: DMG displaced conflict record, checked receipt swap, backup unlink failure
    def test_b30_11_16_18_dmg_displaced_conflict_checked_receipt_and_backup_unlink(self):
        dmg_code = _extract_heredoc(ROOT / 'scripts/create_dmg.sh', 'PY_PUB_DMG')
        with tempfile.TemporaryDirectory(prefix='flux-b30-11-') as d:
            tmp = Path(d)
            art = tmp / 'build/artifacts'
            art.mkdir(parents=True)
            dst = art / 'FluxMarkdown.dmg'
            receipt = art / 'FluxMarkdown.dmg.json'
            intent = art / '.FluxMarkdown.dmg.pub-intent.json'

            def snap_for(p: Path, payload: bytes) -> str:
                p.write_bytes(payload)
                st = os.lstat(p)
                return json.dumps({
                    'dev': st.st_dev,
                    'ino': st.st_ino,
                    'size': len(payload),
                    'sha256': hashlib.sha256(payload).hexdigest(),
                })

            # B30-18: Post-commit backup unlink failure retains intent + committed pair, exits 1;
            # retry without fault cleans up backup and retires intent!
            dst.write_bytes(b'OLD-DMG-V1')
            src = tmp / 'staged.dmg'
            exp_json = snap_for(src, b'NEW-DMG-V2')

            r1 = subprocess.run(
                [sys.executable, '-c', dmg_code, str(src), str(dst), exp_json, str(receipt)],
                cwd=tmp,
                env=clean_git_env(FLUX_TEST_FAIL_DMG_BACKUP_UNLINK='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r1.returncode, 1, f'B30-18: Backup unlink failure must exit 1: {r1.stderr}')
            self.assertEqual(dst.read_bytes(), b'NEW-DMG-V2', 'B30-18: Committed DMG must stay intact')
            self.assertTrue(receipt.is_file(), 'B30-18: Committed receipt must stay intact')
            self.assertTrue(intent.is_file(), 'B30-18: Publication intent must be retained until backup is removed')
            baks = list(art.glob('.dmg-prev.*.bak'))
            self.assertEqual(len(baks), 1, 'B30-18: Unremoved backup must remain referenced by intent')

            # Cleanup-only retry STILL failing backup unlink MUST still retain intent and exit 1!
            src2 = tmp / 'staged2.dmg'
            exp_json2 = snap_for(src2, b'NEW-DMG-V2')
            r2 = subprocess.run(
                [sys.executable, '-c', dmg_code, str(src2), str(dst), exp_json2, str(receipt)],
                cwd=tmp,
                env=clean_git_env(FLUX_TEST_FAIL_DMG_BACKUP_UNLINK='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r2.returncode, 1, 'B30-18: Cleanup-only retry must fail when backup unlink still fails')
            self.assertTrue(intent.is_file(), 'B30-18: Cleanup-only retry must retain intent when backup unlink fails')

            # Cleanup-only retry WITHOUT fault succeeds cleanly and removes backup + intent!
            src3 = tmp / 'staged3.dmg'
            exp_json3 = snap_for(src3, b'NEW-DMG-V2')
            r3 = subprocess.run(
                [sys.executable, '-c', dmg_code, str(src3), str(dst), exp_json3, str(receipt)],
                cwd=tmp,
                env=clean_git_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r3.returncode, 0, f'B30-18: Clean retry must succeed: {r3.stderr}')
            self.assertFalse(intent.exists())
            self.assertEqual(list(art.glob('.dmg-prev.*.bak')), [])

        # B30-11 & B30-16 structural invariants
        dmg_src = (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8')
        self.assertIn('"status": "displaced_conflict"', dmg_src)
        self.assertIn('_publish_checked_dmg_receipt', dmg_src)
        self.assertNotIn('os.replace(dtmp, dp)', dmg_src)
        self.assertNotIn('os.replace(rtmp, dp)', dmg_src)

    # MARK: - B30-12: Issue 64 asset-closure treats <plaintext> / <plaintext/> as terminal text through EOF on Python 3.9 & 3.14
    def test_b30_12_asset_closure_plaintext_terminal_state(self):
        ac = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'r30_asset_closure')
        for tag in ('<plaintext>', '<plaintext/>'):
            p = ac.EntryAssetParser()
            p.feed(
                f'<!doctype html>{tag}'
                '<link rel="stylesheet" href="./assets/index.css">'
                '<script type="module" src="./assets/index.js"></script>'
                '</plaintext>'
                '<script type="module" src="./assets/after.js"></script>'
            )
            self.assertEqual(p.refs, [], f'B30-12: {tag} must prevent recording any subsequent refs')
            self.assertEqual(p.module_scripts, [], f'B30-12: {tag} must prevent recording any module scripts')
            self.assertEqual(p.stylesheets, [], f'B30-12: {tag} must prevent recording any stylesheets')

    # MARK: - B30-13: Standalone Homebrew cask update rejects directory/symlink installer and checks pinned digest
    def test_b30_13_standalone_cask_rejects_directory_and_symlink_installer(self):
        hb_src = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        self.assertIn('[ -L "$verify_mount/install-flux-markdown.sh" ] || [ ! -f "$verify_mount/install-flux-markdown.sh" ] || [ ! -x "$verify_mount/install-flux-markdown.sh" ]', hb_src)
        self.assertIn('MANIFEST_BOUND_INSTALLER_SHA', hb_src)
        # Verify the bash condition directly against a searchable directory, a symlink, and a real regular executable!
        with tempfile.TemporaryDirectory(prefix='flux-b30-13-') as d:
            tmp = Path(d)
            dir_cand = tmp / 'dir_inst'
            dir_cand.mkdir()
            dir_cand.chmod(0o755)
            reg_cand = tmp / 'reg_inst'
            reg_cand.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            reg_cand.chmod(0o755)
            sym_cand = tmp / 'sym_inst'
            sym_cand.symlink_to(reg_cand)
            check_cmd = 'if [ -L "$1" ] || [ ! -f "$1" ] || [ ! -x "$1" ]; then exit 1; fi; exit 0'
            self.assertEqual(subprocess.run(['/bin/bash', '-c', check_cmd, '_', str(dir_cand)]).returncode, 1)
            self.assertEqual(subprocess.run(['/bin/bash', '-c', check_cmd, '_', str(sym_cand)]).returncode, 1)
            self.assertEqual(subprocess.run(['/bin/bash', '-c', check_cmd, '_', str(reg_cand)]).returncode, 0)

    # MARK: - B30-15: Feishu watch preserves unverifiedCommentTimestamps across regressed poll for BOTH structured & legacy records
    def test_b30_15_feishu_watch_preserves_unverified_marker_across_regressed_poll(self):
        script = textwrap.dedent(f"""
            const assert = require('assert');
            const watch = require({str(ROOT / 'scripts/feishu-upstream-watch.cjs')!r});
            const issue = {{
              title: 'Upstream Request',
              state: 'open',
              state_reason: null,
              labels: [],
              html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
            }};
            const meta = JSON.stringify([issue.title, issue.state, null, []]);
            const tOlder = '2026-12-20T10:00:00Z';
            const tAck   = '2026-12-20T12:00:00Z';
            const commentOld = {{ id: 77, updated_at: tOlder, body: 'old rev', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-77', user: {{ login: 'alice' }} }};
            const commentEditedAtT = {{ id: 77, updated_at: tAck, body: 'edited within same second T!', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-77', user: {{ login: 'alice' }} }};

            // Case A: Structured digestless pending resolved as delivered while upstream returns older revision
            {{
              let saved = {{
                version: 1,
                generation: 5,
                metadata: meta,
                comments: {{ '77': tOlder }},
                commentDigests: {{}},
                pending: {{
                  eventKind: 'comment_edited',
                  url: commentOld.html_url,
                  text: 'msg',
                  nextState: {{ commentId: '77', updatedAt: tAck }},
                }},
              }};
              saved.pending.pendingId = watch.computePendingTransitionId(saved.pending);
              const r1 = watch.prepareNextDelivery(saved, issue, [commentOld], () => {{}}, {{
                resolvePending: 'delivered',
                expectedPendingGeneration: 5,
                expectedPendingId: saved.pending.pendingId,
              }});
              assert.strictEqual(r1.status, 'inconsistent-regression');
              assert.strictEqual(saved.unverifiedCommentTimestamps['77'], tAck);
              // Poll 2: upstream returns edited text at second T -> MUST throw requesting explicit confirmation!
              assert.throws(() => watch.prepareNextDelivery(saved, issue, [commentEditedAtT], () => {{}}, {{}}), /acknowledged without a content digest/);
            }}

            // Case B: Legacy URL-only pending resolved via legacy_cursor without digest while upstream returns older revision
            {{
              let saved = {{
                version: 1,
                generation: 7,
                metadata: meta,
                comments: {{ '77': tOlder }},
                commentDigests: {{}},
                pending: {{
                  url: commentOld.html_url,
                  text: 'legacy msg',
                }},
              }};
              const pid = watch.computePendingTransitionId(saved.pending);
              const r1 = watch.prepareNextDelivery(saved, issue, [commentOld], () => {{}}, {{
                resolvePending: 'delivered',
                legacyCursor: 'comment:77:' + tAck,
                expectedPendingGeneration: 7,
                expectedPendingId: pid,
              }});
              assert.strictEqual(r1.status, 'inconsistent-regression');
              assert.strictEqual(saved.unverifiedCommentTimestamps['77'], tAck);
              assert.throws(() => watch.prepareNextDelivery(saved, issue, [commentEditedAtT], () => {{}}, {{}}), /acknowledged without a content digest/);
            }}
            console.log('B30-15 OK');
        """)
        r = subprocess.run(['node', '-e', script], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f'B30-15 failed:\n{r.stdout}\n{r.stderr}')

    # MARK: - B30-22: --feed-only exits cleanly after Sparkle feed readback without invoking Homebrew updater
    def test_b30_22_feed_only_skips_homebrew_and_preserves_status(self):
        pub_src = (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8')
        # Locate verify_public_sparkle_feed_readback call and confirm FEED_ONLY exits before STAGE=homebrew!
        idx_feed_ok = pub_src.index('verify_public_sparkle_feed_readback\nSPARKLE_CHANNEL_STATUS="complete"')
        idx_hb = pub_src.index('STAGE=homebrew')
        segment = pub_src[idx_feed_ok:idx_hb]
        self.assertIn('if [ "$FEED_ONLY" -eq 1 ]; then', segment)
        self.assertIn('HOMEBREW_CHANNEL_STATUS="$DURABLE_HOMEBREW_STATUS"', segment)
        self.assertIn('exit 0', segment)
        # Also confirm tap preflight is skipped when FEED_ONLY=1!
        self.assertIn('if [ "$FEED_ONLY" -ne 1 ] && [ -n "${HOMEBREW_TAP_DIR:-}" ]; then', pub_src)

    # MARK: - B30-23: Release notes preserve visible nested child under comment-only parent & parity checks independent tokens
    def test_b30_23_release_notes_preserves_visible_nested_child_under_comment_parent(self):
        script = textwrap.dedent(f"""
            const assert = require('assert');
            const rn = require({str(ROOT / 'scripts/render-release-notes.cjs')!r});
            const cl = [
              '# Changelog',
              '',
              '## [Unreleased]',
              '- Other change',
              '- <!-- heading -->',
              '  - Document fix by [@alex](https://github.com/alex) in [#42](https://github.com/xykong/flux-markdown/issues/42)',
              '  - **Internal**: hidden CI note',
              '',
            ].join('\\n');
            const bumped = rn.extractUnreleasedAndBump(cl, '1.2.3', '2026-12-25');
            assert(bumped.notesMarkdown.includes('Document fix'), 'Missing visible nested fix: ' + bumped.notesMarkdown);
            assert(bumped.notesMarkdown.includes('@alex'), 'Missing @alex handle');
            assert(bumped.notesMarkdown.includes('#42'), 'Missing #42 link');
            assert(!bumped.notesMarkdown.includes('hidden CI note'), 'Internal child must stay filtered');
            assert(!bumped.notesMarkdown.includes('<!-- heading -->'), 'Comment-only parent must not leak');
            const parity = rn.verifyReleaseNotesParity(bumped.notesMarkdown, bumped.updatedChangelog, '1.2.3');
            assert(parity.handles.includes('@alex'), 'Parity handles must include @alex');
            assert(parity.links.some(l => l.href.endsWith('/issues/42')), 'Parity links must include #42');
            // Negative control: dropping the fix from notesMarkdown MUST fail parity!
            assert.throws(() => rn.verifyReleaseNotesParity('- Other change', bumped.updatedChangelog, '1.2.3'));
            console.log('B30-23 OK');
        """)
        r = subprocess.run(['node', '-e', script], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f'B30-23 failed:\n{r.stdout}\n{r.stderr}')

    # MARK: - B30-24: label-merged-pr.yml filters external, mismatched-local, and ambiguous HTML <a> anchors
    def test_b30_24_label_merged_pr_filters_html_anchors(self):
        wf_text = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
        m = re.search(r'script:\s*\|\n(.*?)\n\s*$', wf_text, re.S)
        assert m, 'Could not locate github-script block in label-merged-pr.yml'
        js_body = textwrap.dedent(m.group(1))
        harness = textwrap.dedent(f"""
            const assert = require('assert');
            async function runCase(prBody) {{
              const labeled = [];
              const core = {{ setFailed: (msg) => {{ throw new Error('core.setFailed: ' + msg); }} }};
              const context = {{
                repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
                payload: {{
                  pull_request: {{
                    number: 100,
                    merged: true,
                    base: {{ ref: 'master' }},
                    body: prBody,
                  }},
                }},
              }};
              const github = {{
                rest: {{
                  repos: {{ get: async () => ({{ data: {{ default_branch: 'master' }} }}) }},
                  issues: {{
                    get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
                    addLabels: async ({{ issue_number, labels }}) => {{ labeled.push({{ issue_number, labels }}); }},
                  }},
                }},
              }};
              const fn = new Function('github', 'context', 'core', 'return (async () => {{\\n' + {json.dumps(js_body)} + '\\n}})();');
              await fn(github, context, core);
              return labeled.map(x => x.issue_number).sort((a, b) => a - b);
            }}
            (async () => {{
              assert.deepStrictEqual(await runCase('Fixes <a href="https://github.com/other/project/issues/42">#42</a>'), []);
              assert.deepStrictEqual(await runCase('Fixes <a href="https://github.com/xykong/flux-markdown/issues/9">#42</a>'), []);
              assert.deepStrictEqual(await runCase('Fixes <a href="https://github.com/xykong/flux-markdown/issues/42">#42</a>'), [42]);
              assert.deepStrictEqual(await runCase('Fixes <a name="x">#42</a>'), []);
              assert.deepStrictEqual(await runCase('Fixes <a href="https://github.com/other/project/issues/42">#42'), []);
              console.log('B30-24 OK');
            }})().catch(err => {{ console.error(err); process.exit(1); }});
        """)
        r = subprocess.run(['node', '-e', harness], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f'B30-24 failed:\n{r.stdout}\n{r.stderr}')

    # MARK: - B30-25: go/check.cjs resolves script URLs against /go/ prefix
    def test_b30_25_go_check_resolves_against_go_prefix(self):
        with tempfile.TemporaryDirectory(prefix='flux-b30-25-') as d:
            go_dir = Path(d) / 'go'
            go_dir.mkdir()
            shutil.copy2(ROOT / 'go/redirect.js', go_dir / 'redirect.js')
            checker_src = (ROOT / 'go/check.cjs').read_text(encoding='utf-8')
            driver = textwrap.dedent(f"""
                const assert = require('assert');
                const fs = require('fs');
                const path = require('path');
                const vm = require('vm');
                const mod = {{ exports: {{}} }};
                const wrapped = {json.dumps(checker_src)} + '\\nmodule.exports = {{ extractActiveLocalScripts, verifyRedirectPage }};';
                vm.runInNewContext(wrapped, {{ require, module: mod, exports: mod.exports, __dirname: {str(go_dir)!r}, __filename: {str(go_dir / 'check.cjs')!r}, console, URL, URLSearchParams }});
                const htmlPath = path.join({str(go_dir)!r}, 'index.html');
                for (const good of ['redirect.js', '/go/redirect.js']) {{
                  fs.writeFileSync(htmlPath, `<!doctype html><script src="${{good}}"></script>`);
                  mod.exports.verifyRedirectPage(htmlPath);
                }}
                for (const bad of ['../redirect.js', '/redirect.js']) {{
                  fs.writeFileSync(htmlPath, `<!doctype html><script src="${{bad}}"></script>`);
                  assert.throws(() => mod.exports.verifyRedirectPage(htmlPath), /escapes deployed \\/go\\/|does not exist/, 'Must reject ' + bad);
                }}
                console.log('B30-25 OK');
            """)
            r = subprocess.run(['node', '-e', driver], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, f'B30-25 failed:\n{r.stdout}\n{r.stderr}')

    # MARK: - B30-26: Math backend snapshot raises on os.walk directory enumeration errors in BOTH passes
    def test_b30_26_math_backend_snapshot_raises_on_walk_error(self):
        snap_code = _extract_heredoc(ROOT / 'scripts/build-issue64-math-backend.sh', 'PY_SNAP')
        verify_code = _extract_heredoc(ROOT / 'scripts/build-issue64-math-backend.sh', 'PY_VERIFY')
        self.assertIn('onerror=_raise_walk_error', snap_code)
        self.assertIn('onerror=_raise_walk_error', verify_code)
        with tempfile.TemporaryDirectory(prefix='flux-b30-26-') as d:
            repo = Path(d) / 'repo'
            _init_git_repo(repo, {
                'web-renderer/package-lock.json': '{}',
                'web-renderer/src/index.ts': 'export const a = 1;\n',
            })
            # Inject PermissionError on os.scandir for web-renderer/src in PRE_SNAPSHOT!
            runner = textwrap.dedent(f"""
                import os, sys
                from unittest import mock
                real_scandir = os.scandir
                def fail_src(p):
                    if str(p).endswith('web-renderer/src'):
                        raise PermissionError(13, 'Permission denied', str(p))
                    return real_scandir(p)
                sys.argv = ['snap', {str(repo)!r}, {str(repo / 'web-renderer')!r}]
                with mock.patch('os.scandir', side_effect=fail_src):
                    exec({snap_code!r}, {{'__name__': '__main__'}})
            """)
            r = subprocess.run([sys.executable, '-c', runner], env=clean_git_env(), capture_output=True, text=True, timeout=10)
            self.assertNotEqual(r.returncode, 0, 'B30-26: PRE_SNAPSHOT must fail closed on os.scandir error')
            self.assertIn('PermissionError', r.stderr)

    # MARK: - B30-27: Product export and WebKit harnesses preserve workdirs when child group is unresolved
    def test_b30_27_harnesses_preserve_workdir_on_unresolved_group(self):
        exp_src = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        wk_src = (ROOT / 'scripts/test-renderer-webkit.sh').read_text(encoding='utf-8')
        self.assertIn('UNRESOLVED_GROUP_MARKER="$SNAPSHOT_DIR/.unresolved-group.json"', exp_src)
        self.assertIn('if [ -f "$UNRESOLVED_GROUP_MARKER" ]; then', exp_src)
        self.assertIn('UNRESOLVED_GROUP_MARKER="$PROBE_DIR/.unresolved-group.txt"', wk_src)
        self.assertIn('if [ -f "$UNRESOLVED_GROUP_MARKER" ]; then', wk_src)

    # MARK: - B30-28: Quick Look replay rejects non-scalar streamExit/streamQuiesced and contradictory baseline health
    def test_b30_28_diagnose_quicklook_replay_rejects_nonscalar_and_contradictory_health(self):
        with tempfile.TemporaryDirectory(prefix='flux-b30-28-') as d:
            tmp = Path(d)
            self_tok = '11111111-2222-3333-4444-555555555555'
            find_tok = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
            att_tok = '99999999-8888-7777-6666-555555555555'
            exe_path = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'
            events = tmp / 'events.jsonl'
            events.write_text(json.dumps({
                'subsystem': 'com.markdownquicklook.app',
                'processImagePath': exe_path,
                'processID': 1234,
                'eventMessage': f'FluxQuickLookStage schema=2 token={find_tok} version=1.2.3 build=100 attempt={att_tok} context=quicklook stage=rendered error=none code=0',
            }) + '\n', encoding='utf-8')
            baseline = tmp / 'baseline.txt'
            baseline.write_text('- signature: valid\n- installedCopyEnabled: true\n', encoding='utf-8')
            cfg = tmp / 'cfg.json'
            cfg.write_text(json.dumps({
                'selfToken': self_tok,
                'finderToken': find_tok,
                'expectedExecutable': exe_path,
                'version': '1.2.3',
                'build': '100',
                'observed': 'blank',
                'stream': 'completed',
                'streamExit': [0],
                'streamQuiesced': [],
                'baselineState': 'ok',
                'baselineExit': '7',
                'baselinePath': str(baseline),
            }), encoding='utf-8')
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(events), str(cfg)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            report = json.loads(r.stdout)
            self.assertEqual(report['capture']['streamExit'], 'invalid')
            self.assertEqual(report['capture']['streamQuiesced'], 'invalid')
            self.assertEqual(report['visibleOutcomeCorrelation'], 'uncorrelated-incomplete-capture')
            self.assertFalse(report['visibleOutcomeMismatch'])
            self.assertEqual(report['baseline']['status'], 'inconsistent')
            self.assertEqual(report['capture']['baselineRead'], 'skipped-inconsistent')
            self.assertNotIn('signature', report['baseline'], 'B30-28: Partial baseline facts must NOT be extracted when baselineExit != 0')

    # MARK: - B30-30: check-links.sh reports exact source line in multi-line paragraphs & list items
    def test_b30_30_check_links_reports_exact_multiline_lines(self):
        with tempfile.TemporaryDirectory(prefix='flux-b30-30-') as d:
            doc = Path(d) / 'multi.md'
            doc.write_text(
                'Line one [dup](missing-dup.md)\n'
                'Line two text\n'
                'Line three [missing](missing-para.md) and [dup](missing-dup.md)\n'
                '\n'
                '- List line 1\n'
                '  List line 2\n'
                '  ![pic](missing-img.png)\n',
                encoding='utf-8',
            )
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(doc)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn(f'{doc}:1 -> missing-dup.md', r.stderr)
            self.assertIn(f'{doc}:3 -> missing-para.md', r.stderr)
            self.assertIn(f'{doc}:3 -> missing-dup.md', r.stderr)
            self.assertIn(f'{doc}:7 -> missing-img.png', r.stderr)

    # MARK: - B30-31: test-update-simple.sh rejects overflowing 64-bit build numbers while keeping zero-padded builds
    def test_b30_31_test_update_simple_rejects_overflowing_64bit_build(self):
        with tempfile.TemporaryDirectory(prefix='flux-b30-31-') as d:
            tmp = Path(d)
            app = _make_disposable_app(tmp / 'FluxMarkdown.app', version='1.2.973', build='973')
            # Overflowing 2^64 build MUST be rejected (not wrapped to 0!)
            r_over = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(app), '', '18446744073709551616'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_over.returncode, 2, f'B30-31: 2^64 build must be rejected: {r_over.stdout}\n{r_over.stderr}')
            self.assertIn('strictly lower', r_over.stderr)

            # Zero-padded strictly lower build `08` against `010` MUST still succeed!
            app_zp = _make_disposable_app(tmp / 'FluxMarkdownZP.app', version='1.2.010', build='010')
            r_zp = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(app_zp), '', '08'],
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_zp.returncode, 0, f'B30-31: zero-padded downgrade 010 -> 08 must still work:\n{r_zp.stdout}\n{r_zp.stderr}')
            # Clean up disposable work dir printed in stdout
            m_rm = re.search(r'rm -rf (\S+)', r_zp.stdout)
            if m_rm:
                shutil.rmtree(m_rm.group(1), ignore_errors=True)


if __name__ == '__main__':
    unittest.main()
