#!/usr/bin/env python3
"""Round 31 build, release, installer, workflow, benchmark, diagnostic, and test hardening regressions (B-01..B-49)."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R31 = create_suite_ql_isolation_dir('flux-r31-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith('GIT_') and not k.startswith('FLUX_') and k not in {
            'HOMEBREW_TAP_DIR', 'HOMEBREW_TAP_REPO', 'RELEASE_TARGET_REPO', 'GH_REPO', 'GITHUB_REPOSITORY',
        }
    }
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R31)
    env.update(extra)
    return env


def _git(repo: Path, *args: str, env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(
        ['git', '-C', str(repo), *args],
        env=env or clean_git_env(),
        capture_output=True,
        text=True,
        check=check,
        timeout=20,
    )


def _init_git_repo(repo: Path, files: dict[str, str] | None = None) -> dict[str, str]:
    env = clean_git_env()
    repo.mkdir(parents=True, exist_ok=True)
    _git(repo, 'init', '-b', 'master', env=env)
    _git(repo, 'config', 'user.email', 'test@example.com', env=env)
    _git(repo, 'config', 'user.name', 'Test User', env=env)
    for rel, content in (files or {'README.md': 'init\n'}).items():
        p = repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding='utf-8')
    _git(repo, 'add', '.', env=env)
    _git(repo, 'commit', '-m', 'init', env=env)
    return env


def _load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _extract_embedded_python(script_path: Path, start_marker: str, end_marker: str) -> str:
    txt = script_path.read_text(encoding='utf-8')
    s = txt.index(start_marker)
    s_body = txt.index('\n', s) + 1
    e = txt.index(end_marker, s_body)
    return txt[s_body:e]


def _extract_perl_var(script_path: Path, var_name: str) -> str:
    txt = script_path.read_text(encoding='utf-8')
    prefix = f"{var_name}='"
    start = txt.index(prefix) + len(prefix)
    end = txt.index("\n'\n", start)
    return txt[start:end]


class Round31ScriptsHardeningTests(unittest.TestCase):

    # MARK: - B-01, B-05, B-45: Shared Git index lock identity, GIT_INDEX_FILE, and lock wait deadlines
    def test_b31_01_and_05_and_45_git_index_lock_identity_custom_index_and_lock_deadlines(self):
        # Load the shared git_index_sync Python helper from release-repo-guard.sh
        guard_src = (ROOT / 'scripts/release-repo-guard.sh').read_text(encoding='utf-8')
        s = guard_src.index("FLUX_GIT_INDEX_SYNC_PY <<'PY_GIT_INDEX_SYNC'")
        s_body = guard_src.index('\n', s) + 1
        e = guard_src.index('\nPY_GIT_INDEX_SYNC\n', s_body)
        py_code = guard_src[s_body:e]

        with tempfile.TemporaryDirectory(prefix='flux-b31-01-') as d:
            tmp = Path(d)
            mod_path = tmp / 'git_index_sync.py'
            mod_path.write_text(py_code, encoding='utf-8')
            sync_mod = _load_py_module(mod_path, 'r31_git_index_sync')

            # 1. B-01: Foreign lock substitution during on_before_write must refuse replacement,
            # preserve live .git/index AND foreign index.lock untouched!
            repo = tmp / 'repo'
            env = _init_git_repo(repo, {'appcast.xml': '<v1/>\n'})
            orig_index_bytes = (repo / '.git/index').read_bytes()
            orig_oid = _git(repo, 'ls-files', '--stage', '--', 'appcast.xml', env=env).stdout.split()[1]
            new_oid = subprocess.check_output(
                ['git', '-C', str(repo), 'hash-object', '-w', '--stdin'], input=b'<v2/>\n', env=env
            ).decode('utf-8').strip()

            foreign_bytes = b''
            lock_p = repo / '.git/index.lock'
            substituted = {'done': False}

            def replace_with_foreign_lock(_lock_p):
                substituted['done'] = True
                os.unlink(lock_p)
                lock_p.write_bytes(foreign_bytes)

            old_env = dict(os.environ)
            try:
                os.environ.clear()
                os.environ.update(env)
                ok, errs = sync_mod.sync_git_index_entries_atomically(
                    str(repo),
                    {'appcast.xml': {
                        'orig_idx_mode': '100644',
                        'orig_idx_oid': orig_oid,
                        'new_mode': '100644',
                        'new_oid': new_oid,
                    }},
                    lock_timeout=5.0,
                    on_before_write=replace_with_foreign_lock,
                )
            finally:
                os.environ.clear()
                os.environ.update(old_env)

            self.assertTrue(substituted['done'])
            self.assertFalse(ok, f'B-01: must refuse replacing live index with foreign lock! errs={errs}')
            self.assertEqual((repo / '.git/index').read_bytes(), orig_index_bytes, 'B-01: live index was clobbered!')
            self.assertTrue(lock_p.exists(), 'B-01: foreign index.lock must be preserved untouched!')
            self.assertEqual(lock_p.read_bytes(), foreign_bytes)
            lock_p.unlink()

            # 2. B-05: resolve_git_index_path honors custom GIT_INDEX_FILE, and release.sh rejects custom GIT_INDEX_FILE!
            alt_index = tmp / 'alt.index'
            shutil.copyfile(repo / '.git/index', alt_index)
            old_env = dict(os.environ)
            try:
                os.environ.clear()
                os.environ.update(env, GIT_INDEX_FILE=str(alt_index))
                resolved_idx = sync_mod.resolve_git_index_path(str(repo))
            finally:
                os.environ.clear()
                os.environ.update(old_env)
            self.assertEqual(Path(resolved_idx).resolve(), alt_index.resolve())

            rel_repo = tmp / 'rel-repo'
            rel_env = _init_git_repo(rel_repo, {'.version': '1.0.1\n', 'CHANGELOG.md': '# Changelog\n\n## [Unreleased]\n- Fix\n'})
            _git(rel_repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git', env=rel_env)
            (rel_repo / 'scripts').mkdir()
            for fn in ('release.sh', 'release-repo-guard.sh', 'release-manifest.py', 'render-release-notes.cjs'):
                shutil.copyfile(ROOT / 'scripts' / fn, rel_repo / 'scripts' / fn)
                (rel_repo / 'scripts' / fn).chmod(0o755)
            rel_alt = tmp / 'rel-alt.index'
            shutil.copyfile(rel_repo / '.git/index', rel_alt)
            r_alt = subprocess.run(
                ['/bin/bash', str(rel_repo / 'scripts/release.sh'), 'minor'],
                cwd=rel_repo,
                env=clean_git_env(GIT_INDEX_FILE=str(rel_alt)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_alt.returncode, 0)
            self.assertIn('GIT_INDEX_FILE', r_alt.stderr)

            # 3. B-45: Lock wait loops reject 400-digit overflow (`Inf`) and fail past 10ms deadline when lock frees at 35ms!
            lock_target = tmp / 'test.flock'
            for label, script_cmd in (
                ('release-repo-guard', f'source "{ROOT}/scripts/release-repo-guard.sh" && acquire_release_lock_fd 9 "{lock_target}" "$TIMEOUT"'),
            ):
                r_inf = subprocess.run(
                    ['/bin/bash', '-c', script_cmd],
                    env=clean_git_env(TIMEOUT='9' * 400),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(r_inf.returncode, 0, f'B-45 ({label}): must reject 400-digit overflow timeout')

                # Contended lock released at 35ms with 10ms timeout MUST fail (never acquire at 50ms!)
                import fcntl, threading
                lf = open(lock_target, 'a+')
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                def _release_later(fh=lf):
                    time.sleep(0.035)
                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
                    fh.close()
                t = threading.Thread(target=_release_later)
                t.start()
                try:
                    r_short = subprocess.run(
                        ['/bin/bash', '-c', script_cmd],
                        env=clean_git_env(TIMEOUT='0.01'),
                        capture_output=True, text=True, timeout=10,
                    )
                finally:
                    t.join(timeout=5)
                self.assertNotEqual(r_short.returncode, 0, f'B-45 ({label}): 10ms lock wait must NOT succeed at 35ms+!')

            # Also verify update-homebrew-cask.sh lock wait rejects 400-digit overflow and respects 10ms deadline!
            cask_src = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
            self.assertIn('-MPOSIX=isfinite', cask_src)
            self.assertIn('!isfinite($t)', cask_src)
            c_start = cask_src.index("-MPOSIX=isfinite -e '") + len("-MPOSIX=isfinite -e '")
            c_end = cask_src.index("\n' \"$TAP_LOCK_TIMEOUT\"", c_start)
            cask_perl = cask_src[c_start:c_end]
            cask_lock = tmp / 'tap.flock'
            r_c_inf = subprocess.run(
                ['/bin/bash', '-c', f'exec 7<>"{cask_lock}" && /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MScalar::Util=looks_like_number -MPOSIX=isfinite -e "$1" -- "$2"', '_', cask_perl, '9' * 400],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_c_inf.returncode, 0, 'B-45 (cask): must reject 400-digit overflow timeout')

    # MARK: - B-02: delete_release.sh rejects symbolic local tags and leaves target branch untouched
    def test_b31_02_delete_release_rejects_symbolic_tag_and_preserves_branch(self):
        with tempfile.TemporaryDirectory(prefix='flux-b31-02-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            env = _init_git_repo(repo, {'README.md': 'v1\n'})
            _git(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git', env=env)
            master_oid = _git(repo, 'rev-parse', 'refs/heads/master', env=env).stdout.strip()
            # Create symbolic tag refs/tags/v1.2.3 -> refs/heads/master
            _git(repo, 'symbolic-ref', 'refs/tags/v1.2.3', 'refs/heads/master', env=env)

            (repo / 'scripts').mkdir()
            for fn in ('delete_release.sh', 'release-repo-guard.sh', 'release-manifest.py'):
                shutil.copyfile(ROOT / 'scripts' / fn, repo / 'scripts' / fn)
                (repo / 'scripts' / fn).chmod(0o755)
            fake_bin = tmp / 'fakebin'
            fake_bin.mkdir()
            gh_stub = fake_bin / 'gh'
            gh_stub.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "api" ]; then printf "xykong/flux-markdown\\n"; exit 0; fi\n'
                'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                'exit 1\n',
                encoding='utf-8',
            )
            gh_stub.chmod(0o755)

            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/delete_release.sh'), '1.2.3'],
                cwd=repo,
                input='DELETE v1.2.3\n',
                env=clean_git_env(PATH=f'{fake_bin}:{os.environ.get("PATH", "")}'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0, f'B-02: symbolic tag must be rejected! stdout={r.stdout} stderr={r.stderr}')
            self.assertIn('symbolic', (r.stdout + r.stderr).lower())
            # Master branch MUST still exist at the exact same OID!
            self.assertEqual(_git(repo, 'rev-parse', 'refs/heads/master', env=env).stdout.strip(), master_oid)
            # Symbolic tag MUST still be untouched!
            self.assertEqual(
                _git(repo, 'symbolic-ref', 'refs/tags/v1.2.3', env=env).stdout.strip(),
                'refs/heads/master',
            )
            # Also confirm delete_release.sh uses `--no-deref` on update-ref -d!
            del_src = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')
            self.assertIn('git update-ref --no-deref -d', del_src)

    # MARK: - B-03: DMG receipt rollback preserves competing file on reverse-swap or read error
    def test_b31_03_dmg_receipt_preserves_competing_file_on_swap_or_read_error(self):
        dmg_src = (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8')
        s = dmg_src.index("<<'PY_PUB_DMG'")
        block_start = dmg_src.index('\n', s) + 1
        block_end = dmg_src.index('\ndst_p = Path(dst)', block_start)
        helper_src = dmg_src[block_start:block_end]

        with tempfile.TemporaryDirectory(prefix='flux-b31-03-') as d:
            tmp = Path(d)
            src_dmg = tmp / 'src.dmg'
            src_dmg.write_bytes(b'dummy-dmg')
            st_dmg = os.lstat(src_dmg)
            snap_json = json.dumps({
                'dev': st_dmg.st_dev,
                'ino': st_dmg.st_ino,
                'size': st_dmg.st_size,
                'sha256': hashlib.sha256(b'dummy-dmg').hexdigest(),
            })
            ns: dict = {}
            old_argv = list(sys.argv)
            try:
                sys.argv = ['pub', str(src_dmg), str(tmp / 'dst.dmg'), snap_json, '']
                exec(helper_src, ns)
            finally:
                sys.argv = old_argv
            publish_fn = ns['_publish_checked_dmg_receipt']

            # Case 1: Reverse swap fails after displacing competing receipt -> competing file MUST survive!
            dest = tmp / 'receipt.json'
            dest.write_bytes(b'{"version":"competing"}\n')
            rtmp = tmp / '.receipt.tmp'
            rtmp.write_bytes(b'{"version":"ours"}\n')
            real_swap = ns['_rename_swap']
            calls = {'n': 0}
            def swap_fail_second(a, b):
                calls['n'] += 1
                if calls['n'] == 1:
                    return real_swap(a, b)
                return False
            ns['_rename_swap'] = swap_fail_second
            try:
                with self.assertRaises(OSError) as ctx:
                    publish_fn(str(rtmp), dest, (0, 0, b'{"version":"orig"}\n'), b'{"version":"ours"}\n')
                self.assertIn('preserved', str(ctx.exception).lower())
                self.assertTrue(rtmp.is_file(), 'B-03: displaced competing receipt in rtmp must NOT be deleted!')
                self.assertEqual(rtmp.read_bytes(), b'{"version":"competing"}\n')
            finally:
                ns['_rename_swap'] = real_swap

            # Case 2: Read error during displaced inspection after forward swap -> reverse swap restores or preserves!
            dest2 = tmp / 'receipt2.json'
            dest2.write_bytes(b'{"version":"competing2"}\n')
            rtmp2 = tmp / '.receipt2.tmp'
            rtmp2.write_bytes(b'{"version":"ours2"}\n')
            orig_read_bytes = Path.read_bytes
            def fail_rtmp2_read(self_p):
                if self_p == rtmp2:
                    raise OSError('simulated displaced read EIO')
                return orig_read_bytes(self_p)
            with mock.patch.object(Path, 'read_bytes', fail_rtmp2_read):
                with self.assertRaises(OSError):
                    publish_fn(str(rtmp2), dest2, (0, 0, b'{"version":"orig2"}\n'), b'{"version":"ours2"}\n')
            competing_found = (
                (dest2.is_file() and dest2.read_bytes() == b'{"version":"competing2"}\n')
                or (rtmp2.is_file() and rtmp2.read_bytes() == b'{"version":"competing2"}\n')
            )
            self.assertTrue(competing_found, 'B-03: competing receipt lost on read error after swap!')

    # MARK: - B-04 & B-12: MacPorts rollback rejects divergent replacement archive and preserves displaced digest
    def test_b31_04_and_12_macports_rollback_divergent_archive_and_digest_error(self):
        with tempfile.TemporaryDirectory(prefix='flux-b31-04-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            env = _init_git_repo(repo, {
                '.version': '1.0.1\n',
                'macports/Portfile': 'version 1.0.0\n',
                'README.md': 'hi\n',
            })
            (repo / 'scripts').mkdir()
            shutil.copyfile(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            (repo / 'scripts/create_macports_tarball.sh').chmod(0o755)
            out_dir = repo / 'build/artifacts'
            out_dir.mkdir(parents=True)
            tar_path = out_dir / 'flux-markdown-v1.0.1.tar.gz'
            # Replacement regular file with DIFFERENT bytes/inode than failed export
            tar_path.write_bytes(b'replacement-unrelated-archive-bytes')
            intent_path = out_dir / '.macports-export-intent.json'
            intent_path.write_text(json.dumps({
                'phase': 'tarball_rollback_pending',
                'had_existing_tar': False,
                'tar_path': str(tar_path),
                'portfile_path': str(repo / 'macports/Portfile'),
                'placed_tar_dev_ino': '999:99999999',
                'staged_tar_sha256': 'a' * 64,
            }), encoding='utf-8')

            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.0.1'],
                cwd=repo, env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, f'B-04: standalone retry must fail closed on divergent replacement archive! stdout={r.stdout} stderr={r.stderr}')
            self.assertTrue(tar_path.is_file(), 'B-04: replacement archive must NOT be deleted or overwritten')
            self.assertEqual(tar_path.read_bytes(), b'replacement-unrelated-archive-bytes')
            self.assertTrue(intent_path.is_file(), 'B-04: intent file must remain preserved on mismatch')

            # B-12: Verify create_macports_tarball.sh sets preserve_dtmp = True immediately after _rename_swap(dtmp, str(dp))
            mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
            swap_idx = mp_src.index('_rename_swap(dtmp, str(dp))')
            snippet = mp_src[swap_idx:swap_idx + 450]
            self.assertIn('preserve_dtmp = True', snippet)

    # MARK: - B-06 & B-49: Release pre-swap intent recovery on clean tree & base-10 version check
    def test_b31_06_and_49_release_preswap_intent_and_octal_version_rejection(self):
        with tempfile.TemporaryDirectory(prefix='flux-b31-06-') as d:
            tmp = Path(d)
            # B-49: Leading-zero version components (`1.010.973`, `1.08.973`) must be rejected on minor AND major!
            for bad_ver in ('1.010.973', '1.08.973'):
                for bump in ('minor', 'major'):
                    repo = tmp / f'octal-{bad_ver}-{bump}'
                    env = _init_git_repo(repo, {
                        '.version': f'{bad_ver}\n',
                        'CHANGELOG.md': '# Changelog\n\n## [Unreleased]\n- Fix\n',
                    })
                    _git(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git', env=env)
                    (repo / 'scripts').mkdir()
                    for fn in ('release.sh', 'release-repo-guard.sh', 'release-manifest.py', 'render-release-notes.cjs'):
                        shutil.copyfile(ROOT / 'scripts' / fn, repo / 'scripts' / fn)
                        (repo / 'scripts' / fn).chmod(0o755)
                    r = subprocess.run(
                        ['/bin/bash', str(repo / 'scripts/release.sh'), bump],
                        cwd=repo, env=env, capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r.returncode, 0, f'B-49: {bad_ver} ({bump}) must be rejected')
                    self.assertIn('Invalid version format in .version', r.stderr)

            # B-06: Clean-tree pre-swap prep-intent-v*.json must be discovered and cleanly retired
            # when HEAD advanced past base_commit (retiring ONLY verified unused staging files)!
            repo6 = tmp / 'preswap-repo'
            env6 = _init_git_repo(repo6, {
                '.version': '1.0.1\n',
                'CHANGELOG.md': '# Changelog\n\n## [Unreleased]\n- Fix\n',
            })
            old_base = _git(repo6, 'rev-parse', 'HEAD', env=env6).stdout.strip()
            # Advance HEAD by 1 commit so base_commit != HEAD
            (repo6 / 'extra.txt').write_text('moved\n', encoding='utf-8')
            _git(repo6, 'add', 'extra.txt', env=env6)
            _git(repo6, 'commit', '-m', 'advance', env=env6)

            artifacts_dir = repo6 / 'build/artifacts'
            artifacts_dir.mkdir(parents=True)
            v_swap = repo6 / '.version.swap.test'
            c_swap = repo6 / 'CHANGELOG.md.swap.test'
            stage_v = artifacts_dir / 'staged-version-v1.1.2.txt'
            stage_c = artifacts_dir / 'staged-changelog-v1.1.2.md'
            stage_n = artifacts_dir / 'release-notes-v1.1.2.md'
            v_swap_bytes = b'1.1.2\n'
            c_swap_bytes = b'# Changelog\n\n## [1.1.2]\n- Fix\n'
            n_bytes = b'- Fix\n'
            v_swap.write_bytes(v_swap_bytes)
            c_swap.write_bytes(c_swap_bytes)
            stage_v.write_bytes(v_swap_bytes)
            stage_c.write_bytes(c_swap_bytes)
            stage_n.write_bytes(n_bytes)
            intent_p = artifacts_dir / 'prep-intent-v1.1.2.json'
            intent_p.write_text(json.dumps({
                'version': '1.1.2',
                'tag': 'v1.1.2',
                'base_commit': old_base,
                'base_version_sha256': hashlib.sha256((repo6 / '.version').read_bytes()).hexdigest(),
                'base_changelog_sha256': hashlib.sha256((repo6 / 'CHANGELOG.md').read_bytes()).hexdigest(),
                'new_version_sha256': hashlib.sha256(v_swap_bytes).hexdigest(),
                'changelog_sha256': hashlib.sha256(c_swap_bytes).hexdigest(),
                'notes_sha256': hashlib.sha256(n_bytes).hexdigest(),
                'staged_version_path': str(stage_v),
                'staged_changelog_path': str(stage_c),
                'notes_path': str(stage_n),
                'version_swap_path': str(v_swap),
                'changelog_swap_path': str(c_swap),
            }), encoding='utf-8')

            # Extract PY_RESUME_PRECOMMIT from release.sh and run it directly against repo6!
            py_resume = _extract_embedded_python(
                ROOT / 'scripts/release.sh',
                'python3 - "$VERSION_FILE" "$CHANGELOG_FILE" <<\'PY_RESUME_PRECOMMIT\'',
                '\nPY_RESUME_PRECOMMIT\n',
            )
            r_res = subprocess.run(
                [sys.executable, '-c', py_resume, '.version', 'CHANGELOG.md'],
                cwd=repo6, env=env6, capture_output=True, text=True, timeout=15,
            )
            # When HEAD moved past base_commit, retires verified unused staging files & intent and exits with notice!
            self.assertIn('retired verified unused staging files', (r_res.stdout + r_res.stderr).lower())
            self.assertFalse(v_swap.exists(), 'B-06: verified unused version swap file must be retired')
            self.assertFalse(c_swap.exists(), 'B-06: verified unused changelog swap file must be retired')
            self.assertFalse(intent_p.exists(), 'B-06: stale pre-swap intent must be retired')

            # Also verify clean-tree pre-swap discovery (PY_FIND_PRESWAP) selects v1.1.2 even on clean tree!
            py_find = _extract_embedded_python(
                ROOT / 'scripts/release.sh',
                'PRESWAP_INTENT_VERSION=$(python3 - "$EARLY_RESUME_VERSION" <<\'PY_FIND_PRESWAP\'',
                '\nPY_FIND_PRESWAP\n',
            )
            repo6b = tmp / 'preswap-resume'
            env6b = _init_git_repo(repo6b, {
                '.version': '1.0.1\n',
                'CHANGELOG.md': '# Changelog\n\n## [Unreleased]\n- Fix\n',
            })
            base_b = _git(repo6b, 'rev-parse', 'HEAD', env=env6b).stdout.strip()
            art_b = repo6b / 'build/artifacts'
            art_b.mkdir(parents=True)
            vs_b = repo6b / '.version.swap.test2'
            cs_b = repo6b / 'CHANGELOG.md.swap.test2'
            sv_b = art_b / 'staged-version-v1.1.2.txt'
            sc_b = art_b / 'staged-changelog-v1.1.2.md'
            sn_b = art_b / 'release-notes-v1.1.2.md'
            for p_item, b_item in ((vs_b, v_swap_bytes), (cs_b, c_swap_bytes), (sv_b, v_swap_bytes), (sc_b, c_swap_bytes), (sn_b, n_bytes)):
                p_item.write_bytes(b_item)
            int_b = art_b / 'prep-intent-v1.1.2.json'
            int_b.write_text(json.dumps({
                'version': '1.1.2',
                'tag': 'v1.1.2',
                'base_commit': base_b,
                'base_version_sha256': hashlib.sha256((repo6b / '.version').read_bytes()).hexdigest(),
                'base_changelog_sha256': hashlib.sha256((repo6b / 'CHANGELOG.md').read_bytes()).hexdigest(),
                'new_version_sha256': hashlib.sha256(v_swap_bytes).hexdigest(),
                'changelog_sha256': hashlib.sha256(c_swap_bytes).hexdigest(),
                'notes_sha256': hashlib.sha256(n_bytes).hexdigest(),
                'staged_version_path': str(sv_b),
                'staged_changelog_path': str(sc_b),
                'notes_path': str(sn_b),
                'version_swap_path': str(vs_b),
                'changelog_swap_path': str(cs_b),
            }), encoding='utf-8')
            r_find = subprocess.run(
                [sys.executable, '-c', py_find, '1.0.1'],
                cwd=repo6b, env=env6b, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_find.returncode, 0, r_find.stderr)
            self.assertEqual(r_find.stdout.strip(), '1.1.2', 'B-06: clean-tree pre-swap discovery must select target v1.1.2!')
            # Also copy release-repo-guard.sh into repo6b so Case 1 commit recovery can load git_index_sync!
            (repo6b / 'scripts').mkdir()
            shutil.copyfile(ROOT / 'scripts/release-repo-guard.sh', repo6b / 'scripts/release-repo-guard.sh')
            # And PY_RESUME_PRECOMMIT with HEAD == base_commit resumes the swap and completes the bump commit!
            r_res_b = subprocess.run(
                [sys.executable, '-c', py_resume, '.version', 'CHANGELOG.md'],
                cwd=repo6b, env=env6b, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_res_b.returncode, 0, r_res_b.stdout + r_res_b.stderr)
            self.assertEqual((repo6b / '.version').read_bytes(), v_swap_bytes)
            self.assertEqual((repo6b / 'CHANGELOG.md').read_bytes(), c_swap_bytes)

    # MARK: - B-07, B-08, B-20: Remote build second-invocation recovery (both layouts), post-verify substitution & unresolved PGID
    def test_b31_07_and_08_and_20_remote_build_recovery_substitution_and_unresolved_pgid(self):
        remote_src = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        py_start = remote_src.index("<<'PY_REMOTE_BUILD'")
        py_body_start = remote_src.index('\n', py_start) + 1
        py_main_marker = remote_src.index('\ndef _run_remote_build()', py_body_start)
        helper_src = remote_src[py_body_start:py_main_marker]

        # Test BOTH displaced_cleanup_pending layouts + mismatch in real recovery execution!
        with tempfile.TemporaryDirectory(prefix='flux-b31-07-') as d:
            tmp = Path(d)
            out_dir = tmp / 'build'
            out_dir.mkdir()
            ns: dict = {}
            old_argv = list(sys.argv)
            try:
                sys.argv = [
                    'remote', 'xykong/flux-markdown', 'master', 'a' * 40, '1.2.3',
                    str(tmp / 'state.json'), '60', str(tmp / 'verify.sh'), str(tmp),
                ]
                exec(helper_src, ns)
            finally:
                sys.argv = old_argv

            recover_fn = ns['_recover_interrupted_promotions']
            tree_hash_fn = ns['_bundle_tree_inventory_sha_or_none']
            dev_ino_fn = ns['_dir_identity_or_none']

            def make_app_tree(root_dir: Path, ver: str, marker: str):
                app = root_dir / 'FluxMarkdown.app/Contents'
                app.mkdir(parents=True, exist_ok=True)
                plist_bytes = plistlib.dumps({
                    'CFBundleShortVersionString': ver,
                    'CFBundleVersion': '10',
                    'CFBundleIdentifier': 'com.xykong.Markdown',
                    'Marker': marker,
                })
                (app / 'Info.plist').write_bytes(plist_bytes)
                return hashlib.sha256(plist_bytes).hexdigest(), tree_hash_fn(root_dir), dev_ino_fn(root_dir)

            # 1. B-07 Layout A: displaced_layout == "quarantine" (.remote-release-123456-displaced-.../prev)
            cur_a = out_dir / 'remote-release-123456'
            cand_plist_sha, cand_tree_sha, cand_id = make_app_tree(cur_a, '1.2.3', 'new-a')
            disp_parent = out_dir / '.remote-release-123456-displaced-abc'
            disp_prev = disp_parent / 'prev'
            old_plist_sha, old_tree_sha, old_id = make_app_tree(disp_prev, '1.2.3', 'old-a')
            disp_parent_id = dev_ino_fn(disp_parent)
            sidecar_a = out_dir / '.remote-release-123456.promotion.json'
            sidecar_a.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '123456',
                'phase': 'displaced_cleanup_pending',
                'displaced_layout': 'quarantine',
                'output_dir': str(cur_a),
                'candidate_dev_ino': cand_id,
                'candidate_plist_sha256': cand_plist_sha,
                'candidate_tree_sha256': cand_tree_sha,
                'displaced_prev': str(disp_prev),
                'prev_dev_ino': old_id,
                'stale_dir_dev_ino': disp_parent_id,
            }), encoding='utf-8')
            recover_fn(out_dir, target_run_id='123456', owner_version='1.2.3')
            self.assertFalse(sidecar_a.exists(), 'B-07 quarantine layout: sidecar must be retired after verified cleanup')
            self.assertFalse(disp_parent.exists(), 'B-07 quarantine layout: displaced quarantine must be removed')
            self.assertTrue(cur_a.is_dir(), 'B-07 quarantine layout: promoted candidate must remain intact')

            # 2. B-07 Layout B: displaced_layout == "bare_extract" (.remote-release-123456-extract-...)
            disp_bare = out_dir / '.remote-release-123456-extract-xyz'
            _, _, old_b_id = make_app_tree(disp_bare, '1.2.3', 'old-b')
            sidecar_a.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '123456',
                'phase': 'displaced_cleanup_pending',
                'displaced_layout': 'bare_extract',
                'output_dir': str(cur_a),
                'candidate_dev_ino': cand_id,
                'candidate_plist_sha256': cand_plist_sha,
                'candidate_tree_sha256': cand_tree_sha,
                'displaced_prev': str(disp_bare),
                'prev_dev_ino': old_b_id,
            }), encoding='utf-8')
            recover_fn(out_dir, target_run_id='123456', owner_version='1.2.3')
            self.assertFalse(sidecar_a.exists(), 'B-07 bare_extract layout: sidecar must be retired after verified cleanup')
            self.assertFalse(disp_bare.exists(), 'B-07 bare_extract layout: displaced bare extract must be removed')

            # 3. B-07 Negative control: altered displaced identity MUST fail closed & preserve sidecar + occupant!
            disp_bad = out_dir / '.remote-release-123456-displaced-bad'
            disp_bad_prev = disp_bad / 'prev'
            make_app_tree(disp_bad_prev, '1.2.3', 'tampered')
            sidecar_a.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '123456',
                'phase': 'displaced_cleanup_pending',
                'displaced_layout': 'quarantine',
                'output_dir': str(cur_a),
                'candidate_dev_ino': cand_id,
                'candidate_plist_sha256': cand_plist_sha,
                'candidate_tree_sha256': cand_tree_sha,
                'displaced_prev': str(disp_bad_prev),
                'prev_dev_ino': '999:99999999',
                'stale_dir_dev_ino': dev_ino_fn(disp_bad),
            }), encoding='utf-8')
            with self.assertRaises(SystemExit):
                recover_fn(out_dir, target_run_id='123456', owner_version='1.2.3')
            self.assertTrue(sidecar_a.exists(), 'B-07 mismatch must preserve sidecar')
            self.assertTrue(disp_bad_prev.is_dir(), 'B-07 mismatch must preserve unexpected displaced tree')

        # 4. B-08 & B-20: Structural checks verifying pre-verification inventory capture & _unresolved_pgids retention
        self.assertIn('initial_extract_dev_ino = _dir_identity_or_none(extract_dir)', remote_src)
        self.assertIn('verified_cand_dev_ino != initial_extract_dev_ino', remote_src)
        self.assertIn('_unresolved_pgids', remote_src)
        self.assertIn('preserving', remote_src.lower())

    # MARK: - B-09, B-21, B-22: Installers exclusive backup, supervisor deadline drain, committed journal retirement
    def test_b31_09_and_21_and_22_installers_and_supervisors(self):
        # 1. B-21: Test ALL 4 shell/Perl process supervisors with a zero-exit leader + late natural child!
        vendor_perl = _extract_perl_var(ROOT / 'scripts/install-flux-markdown.sh', 'PERL_GROUP_SUPERVISOR')
        dev_perl = _extract_perl_var(ROOT / 'scripts/install.sh', 'PERL_GROUP_SUPERVISOR')
        with tempfile.TemporaryDirectory(prefix='flux-b31-21-') as d:
            tmp = Path(d)
            out_f = tmp / 'out.txt'
            err_f = tmp / 'err.txt'
            # Budget 0.15s, leader exits immediately, background child sleeps 0.35s (inside old 0.50s grace!) -> MUST exit 124!
            for label, perl_code, extra_slots in (
                ('vendor', vendor_perl, ['', '', '']),
                ('dev', dev_perl, ['', '']),
            ):
                r = subprocess.run(
                    ['/usr/bin/perl', '-e', perl_code, '--', '0.15', str(out_f), str(err_f), *extra_slots, '/bin/sh', '-c', '/bin/sleep 0.35 & exit 0'],
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r.returncode, 124, f'B-21 ({label}): late natural descendant drain must return 124, got {r.returncode}')

            # WebKit supervisor: 0.12s budget, child sleeps 0.22s (inside old 0.25s grace) -> MUST exit 124!
            wk_src = (ROOT / 'scripts/test-renderer-webkit.sh').read_text(encoding='utf-8')
            wk_perl_start = wk_src.index("/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -MFcntl=:flock -e '")
            wk_perl_body = wk_src.index("'\n", wk_perl_start) + 2
            wk_perl_end = wk_src.index("\n    ' -- \"$budget_sec\"", wk_perl_body)
            wk_perl = wk_src[wk_perl_body:wk_perl_end]
            r_wk = subprocess.run(
                ['/usr/bin/perl', '-MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep', '-MPOSIX=:sys_wait_h', '-MFcntl=:flock', '-e', wk_perl, '--', '0.12', '/bin/sh', '-c', '/bin/sleep 0.22 & exit 0'],
                env={**os.environ, 'FLUX_WEBKIT_UNRESOLVED_MARKER': str(tmp / 'wk.marker'), 'FLUX_WEBKIT_PROBE_DIR': str(tmp)},
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_wk.returncode, 124, f'B-21 (webkit): late natural drain must return 124, got {r_wk.returncode}')

            # Issue 64 stage supervisor: 0.08s budget, leader exits at ~0.06s leaving <0.05s budget while
            # background child finishes at ~0.10s (inside old +0.05s grace, PAST 0.08s deadline) -> MUST exit 124!
            r_i64 = subprocess.run(
                [
                    '/bin/bash', '-c',
                    f'source "{ROOT}/scripts/issue64/stage-supervisor.sh" && '
                    f'run_supervised_stage_rc "late-drain" 0.08 "{tmp}/s.out" "{tmp}/s.err" "{tmp}" -- /bin/sh -c "/bin/sleep 0.06; /bin/sleep 0.04 & exit 0"',
                ],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_i64.returncode, 124, f'B-21 (issue64): late natural drain must return 124, got {r_i64.returncode}')

        # 2. B-09 & B-22: Real vendor + dev installer tests using InstallerTests fixture!
        vi_mod = _load_py_module(ROOT / 'Tests/scripts/test-vendor-installer.py', 'r31_vendor_installer_fixture')
        fixture = vi_mod.InstallerTests('runTest')
        fixture.setUp()
        try:
            # B-09: Occupied `previous.app` slot on fallback path (both vendor & dev) must leave live app intact & un-nested!
            for installer in ('vendor', 'dev'):
                target = fixture.apps / 'FluxMarkdown.app'
                if target.exists():
                    shutil.rmtree(target)
                txn_p = fixture.apps / '.flux-install.txn.json'
                if txn_p.exists():
                    txn_p.unlink()
                fixture.app(fixture.apps, 'old-b09', with_nested_bundle=(installer == 'dev'))
                orig_stat = os.lstat(target)
                src = fixture.app(fixture.base / f'src-b09-{installer}', 'new-b09', with_nested_bundle=(installer == 'dev'))
                if installer == 'vendor':
                    res = fixture.invoke(src, f'receipt-b09-{installer}', extra_env={
                        'FLUX_TEST_DISABLE_RENAME_SWAP': '1',
                        'FLUX_TEST_OCCUPY_PREVIOUS_SLOT': '1',
                    })
                else:
                    env_dev = fixture.child_env(
                        PATH=fixture.safe_dev_path,
                        FLUX_INSTALL_APPDIR=str(fixture.apps),
                        FLUX_DEFAULTS_BIN=str(fixture.defaults_shim),
                        FLUX_LSREGISTER_BIN=str(fixture.noop_shim),
                        FLUX_PLUGINKIT_BIN=str(fixture.pluginkit_shim),
                        FLUX_TEST_DISABLE_RENAME_SWAP='1',
                        FLUX_TEST_OCCUPY_PREVIOUS_SLOT='1',
                    )
                    res = subprocess.run(
                        ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                        cwd=ROOT, env=env_dev, capture_output=True, text=True, timeout=30,
                    )
                self.assertNotEqual(res.returncode, 0, f'B-09 ({installer}): occupied backup slot must fail')
                self.assertTrue(target.is_dir(), f'B-09 ({installer}): live target must stay in place')
                self.assertFalse((target / 'FluxMarkdown.app').exists(), f'B-09 ({installer}): target must NEVER be nested!')
                self.assertEqual(os.lstat(target).st_ino, orig_stat.st_ino, f'B-09 ({installer}): live target inode changed!')
                self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'old-b09')

            # B-22: SIGTERM during post-commit stage cleanup must retire the committed journal so the OTHER installer succeeds!
            for first_installer in ('vendor', 'dev'):
                target = fixture.apps / 'FluxMarkdown.app'
                if target.exists():
                    shutil.rmtree(target)
                txn_p = fixture.apps / '.flux-install.txn.json'
                if txn_p.exists():
                    txn_p.unlink()
                for stale in list(fixture.apps.glob('.flux-*install.*')):
                    if stale.is_dir() and not stale.is_symlink():
                        shutil.rmtree(stale)
                fixture.app(fixture.apps, 'old-b22', with_nested_bundle=True)
                src1 = fixture.app(fixture.base / f'src-b22-1-{first_installer}', 'committed-v1', with_nested_bundle=True)
                src2 = fixture.app(fixture.base / f'src-b22-2-{first_installer}', 'next-v2', with_nested_bundle=True)

                tool_dir = fixture.base / f'tools-b22-{first_installer}'
                tool_dir.mkdir(exist_ok=True)
                for tool in ('qlmanage', 'duti'):
                    t = tool_dir / tool
                    t.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                    t.chmod(0o755)
                fixture.write_open_ack_shim(tool_dir / 'open')

                if first_installer == 'vendor':
                    r1 = fixture.invoke(src1, f'r-b22-1-{first_installer}', extra_env={
                        'FLUX_TEST_SIGNAL_DURING_STAGE_CLEANUP': '1',
                    })
                else:
                    env1 = fixture.child_env(
                        PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
                        FLUX_INSTALL_APPDIR=str(fixture.apps),
                        FLUX_DEFAULTS_BIN=str(fixture.defaults_shim),
                        FLUX_LSREGISTER_BIN=str(fixture.noop_shim),
                        FLUX_PLUGINKIT_BIN=str(fixture.pluginkit_shim),
                        FLUX_TEST_SIGNAL_DURING_STAGE_CLEANUP='1',
                    )
                    r1 = subprocess.run(
                        ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src1)],
                        cwd=ROOT, env=env1, capture_output=True, text=True, timeout=30,
                    )
                self.assertEqual(r1.returncode, 143, f'B-22 ({first_installer}): expected SIGTERM 143, got {r1.returncode}: {r1.stderr}')
                self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'committed-v1')
                self.assertFalse(txn_p.exists(), f'B-22 ({first_installer}): committed journal MUST be retired after verified EXIT stage cleanup!')

                # Now run the OTHER installer and verify it succeeds cleanly without foreign-writer rejection!
                if first_installer == 'vendor':
                    env2 = fixture.child_env(
                        PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
                        FLUX_INSTALL_APPDIR=str(fixture.apps),
                        FLUX_DEFAULTS_BIN=str(fixture.defaults_shim),
                        FLUX_LSREGISTER_BIN=str(fixture.noop_shim),
                        FLUX_PLUGINKIT_BIN=str(fixture.pluginkit_shim),
                    )
                    r2 = subprocess.run(
                        ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src2)],
                        cwd=ROOT, env=env2, capture_output=True, text=True, timeout=30,
                    )
                else:
                    r2 = fixture.invoke(src2, f'r-b22-2-{first_installer}')
                self.assertEqual(r2.returncode, 0, f'B-22 follow-up other installer after {first_installer} failed: {r2.stdout}{r2.stderr}')
                self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'next-v2')
        finally:
            fixture.tearDown()
            fixture.doCleanups()

    # MARK: - B-10 & B-23: Release notes preserve code-only items & comment-surrounded lines, filter nested internal items
    def test_b31_10_and_23_release_notes_code_only_comments_and_nested_internal(self):
        script = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const rn = require({str(ROOT / 'scripts/render-release-notes.cjs')!r});

            // 1. B-10: Code-only list item + comment-surrounded standalone line preserved AND parity-checked!
            const cl1 = [
              '# Changelog',
              '',
              '## [1.2.3] - 2026-12-25',
              '',
              '<!-- a --> RESTART FIRST <!-- b -->',
              '',
              '- Fix startup crash',
              '- ```sh',
              '  brew upgrade --cask flux-markdown',
              '  ```',
            ].join('\\n');
            const ext1 = rn.extractReleaseNotes(cl1, '1.2.3');
            assert.ok(ext1.markdown.includes('RESTART FIRST'), 'comment-surrounded text must be preserved: ' + ext1.markdown);
            assert.ok(ext1.markdown.includes('brew upgrade --cask flux-markdown'), 'code-only list item must be preserved: ' + ext1.markdown);
            rn.verifyReleaseNotesParity(ext1.markdown, cl1, '1.2.3');
            // Dropping either the code-only item or the comment-surrounded text MUST fail parity!
            assert.throws(() => rn.verifyReleaseNotesParity('- Fix startup crash', cl1, '1.2.3'));

            // 2. B-23: Nested internal child item (with and without a link!) is filtered from BOTH extraction and parity!
            const cl2 = [
              '# Changelog',
              '',
              '## [1.2.4] - 2026-12-25',
              '',
              '- Fix Quick Look reload',
              '  - **Internal**: CI only ([build](https://example.com/ci))',
              '  - Visible follow-up detail',
            ].join('\\n');
            const ext2 = rn.extractReleaseNotes(cl2, '1.2.4');
            assert.ok(ext2.markdown.includes('Fix Quick Look reload'), ext2.markdown);
            assert.ok(ext2.markdown.includes('Visible follow-up detail'), ext2.markdown);
            assert.ok(!ext2.markdown.includes('CI only'), 'nested internal item must be stripped: ' + ext2.markdown);
            assert.ok(!ext2.markdown.includes('https://example.com/ci'), 'nested internal link must be stripped: ' + ext2.markdown);
            const parity2 = rn.verifyReleaseNotesParity(ext2.markdown, cl2, '1.2.4');
            assert.ok(!parity2.sparkleHtml.includes('CI only'));
            console.log('B31_10_23_OK');
        """)
        r = subprocess.run(['node', '-e', script], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('B31_10_23_OK', r.stdout)

    # MARK: - B-11, B-25, B-39: Asset closure unclosed script, stylesheet type, py3.9/3.14 raw-text parity & walk errors
    def test_b31_11_and_25_and_39_asset_closure_script_eof_css_type_rawtext_py39_and_walk_error(self):
        ac = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'r31_asset_closure')

        # 1. B-11: Unclosed <script type="module"> at EOF is NOT recorded and close() raises ValueError!
        p_unclosed = ac.EntryAssetParser()
        p_unclosed.feed('<link rel="stylesheet" href="./assets/app.css"><script type="module" src="./assets/entry.js">')
        self.assertEqual(p_unclosed.module_scripts, [], 'B-11: unclosed <script> must not satisfy module_scripts')
        with self.assertRaises(ValueError):
            p_unclosed.close()

        # 2. B-11: Inactive stylesheet type="text/plain" is NOT recorded; absent type & type="text/css" ARE recorded!
        p_css = ac.EntryAssetParser()
        p_css.feed(
            '<link rel="stylesheet" type="text/plain" href="./assets/ignored.css">'
            '<link rel="stylesheet" type="TEXT/CSS" href="./assets/active1.css">'
            '<link rel="stylesheet" href="./assets/active2.css">'
            '<script type="module" src="./assets/entry.js"></script>'
        )
        p_css.close()
        self.assertEqual(p_css.stylesheets, ['./assets/active1.css', './assets/active2.css'])
        self.assertEqual(p_css.module_scripts, ['./assets/entry.js'])

        # 3. B-25: Consistent HTML5 raw-text/RCDATA end-tag boundary scanning on BOTH Python 3.9 and 3.14!
        p_slash = ac.EntryAssetParser()
        p_slash.feed('<textarea>ok</textarea/><script type="module" src="./assets/ok.js"></script>')
        p_slash.close()
        self.assertEqual(p_slash.module_scripts, ['./assets/ok.js'], 'B-25: </textarea/> must close textarea identically on py3.9 and py3.14')

        p_nbsp = ac.EntryAssetParser()
        p_nbsp.feed('<textarea>ok</textarea\u00a0><script type="module" src="./assets/ok.js"></script>')
        p_nbsp.close()
        self.assertEqual(p_nbsp.module_scripts, [], 'B-25: </textarea\\u00a0> must NOT close textarea on py3.9 or py3.14')

        # 4. B-39: Enumeration / PermissionError on extension assets/ fails closed (never silently skips)!
        with tempfile.TemporaryDirectory(prefix='flux-b31-39-') as d:
            tmp = Path(d)
            bundle = tmp / 'dist'
            renderer = tmp / 'renderer'
            (bundle / 'assets').mkdir(parents=True)
            (bundle / '.vite').mkdir(parents=True)
            (bundle / 'licenses').mkdir(parents=True)
            (renderer / 'public/licenses').mkdir(parents=True)
            (renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic').mkdir(parents=True)

            # Minimal valid manifest + entry + licenses + glyph modules
            for lic in ac.MANDATORY_LICENSES:
                (renderer / 'public/licenses' / lic).write_text('lic', encoding='utf-8')
                (bundle / 'licenses' / lic).write_text('lic', encoding='utf-8')
            for g in ac.MANDATORY_MATHJAX_GLYPH_MODULES:
                (renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic' / g).write_text('export {};', encoding='utf-8')
                (bundle / 'assets' / f'{g[:-3]}-abc.js').write_text('export {};', encoding='utf-8')
            (bundle / 'assets/compat.js').write_text('export {};', encoding='utf-8')
            (bundle / 'assets/index.js').write_text('export {};', encoding='utf-8')
            (bundle / 'assets/index.css').write_text('body{}', encoding='utf-8')
            (bundle / 'index.html').write_text(
                '<!doctype html><link rel="stylesheet" href="./assets/index.css">'
                '<script type="module" src="./assets/index.js"></script>',
                encoding='utf-8',
            )
            manifest = {
                'index.html': {
                    'file': 'assets/index.js',
                    'css': ['assets/index.css'],
                    'imports': ['_renderer-compat.js'],
                    'dynamicImports': ['typst-host.js'],
                },
                '_renderer-compat.js': {'file': 'assets/renderer-compat-1.js'},
                'typst-host.js': {'file': 'assets/typst-native-1.js'},
            }
            (bundle / 'assets/renderer-compat-1.js').write_text('export {};', encoding='utf-8')
            for g in sorted(ac.MANDATORY_MATHJAX_GLYPH_MODULES):
                k = f'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/{g}'
                manifest[k] = {'file': f'assets/{g[:-3]}-abc.js'}
                manifest['index.html']['dynamicImports'].append(k)
            (bundle / '.vite/manifest.json').write_text(json.dumps(manifest), encoding='utf-8')

            # Sanity: clean extension bundle passes
            ok_res = ac.verify_bundle(bundle, renderer, extension_mode=True)
            self.assertEqual(ok_res['mode'], 'extension')

            # Simulate PermissionError during os.walk inside assets/ -> MUST raise PermissionError!
            real_walk = os.walk
            def failing_walk(top, *args, **kwargs):
                onerror = kwargs.get('onerror')
                if onerror is not None:
                    onerror(PermissionError(13, 'Permission denied', str(top)))
                return real_walk(top, *args, **kwargs)
            with mock.patch.object(ac.os, 'walk', side_effect=failing_walk):
                with self.assertRaises(PermissionError):
                    ac.verify_bundle(bundle, renderer, extension_mode=True)

            # Also verify B-11 directly via verify_bundle (unclosed script & text/plain CSS)!
            (bundle / 'index.html').write_text(
                '<!doctype html><link rel="stylesheet" href="./assets/index.css">'
                '<script type="module" src="./assets/index.js">',
                encoding='utf-8',
            )
            with self.assertRaises(ValueError):
                ac.verify_bundle(bundle, renderer, extension_mode=True)

            (bundle / 'index.html').write_text(
                '<!doctype html><link rel="stylesheet" type="text/plain" href="./assets/index.css">'
                '<script type="module" src="./assets/index.js"></script>',
                encoding='utf-8',
            )
            with self.assertRaises(ValueError):
                ac.verify_bundle(bundle, renderer, extension_mode=True)

    # MARK: - B-13, B-17, B-29, B-38: Homebrew runbook, handoff preservation, remote file modes, existing-PR history
    def test_b31_13_and_17_and_29_and_38_homebrew_runbook_handoff_modes_and_pr_history(self):
        # 1. B-13: Runbook prescribes `--resume-manual` and checkpoint/handoff verification
        runbook = (ROOT / 'docs/release/RELEASE_RUNBOOK.md').read_text(encoding='utf-8')
        self.assertIn('--resume-manual', runbook)
        self.assertIn('homebrew-verified-v', runbook)
        self.assertIn('publication-checkpoint-v', runbook)

        # 2. B-17 & B-29: Pre-existing different manual handoff blocks normal cask update untouched;
        # remote file-mode drift (100644 -> 100755) fails completion verification!
        with tempfile.TemporaryDirectory(prefix='flux-b31-17-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'tap'
            origin = tmp / 'origin.git'
            env = _init_git_repo(repo, {'.version': '1.2.3\n'})
            (repo / 'scripts/homebrew').mkdir(parents=True)
            for fn in ('update-homebrew-cask.sh', 'release-repo-guard.sh', 'release-manifest.py', 'install-flux-markdown.sh', 'homebrew/flux-markdown-installer.rb.in'):
                shutil.copyfile(ROOT / 'scripts' / fn, repo / 'scripts' / fn)
                (repo / 'scripts' / fn).chmod(0o755)
            # Build minimal real DMG
            dmg_stage = tmp / 'dmg-stage'
            (dmg_stage / 'FluxMarkdown.app/Contents').mkdir(parents=True)
            (dmg_stage / 'FluxMarkdown.app/Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleShortVersionString': '1.2.3',
                'CFBundleVersion': '3',
            }))
            inst_bytes = b'#!/bin/bash\nexit 0\n'
            (dmg_stage / 'install-flux-markdown.sh').write_bytes(inst_bytes)
            (dmg_stage / 'install-flux-markdown.sh').chmod(0o755)
            dmg_path = repo / 'build/artifacts/FluxMarkdown.dmg'
            dmg_path.parent.mkdir(parents=True)
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-quiet', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_stage), '-ov', '-format', 'UDZO', str(dmg_path)],
                check=True, capture_output=True, timeout=60,
            )
            dmg_sha = hashlib.sha256(dmg_path.read_bytes()).hexdigest()
            inst_sha = hashlib.sha256(inst_bytes).hexdigest()

            origin.mkdir()
            _git(origin, 'init', '--bare', '-b', 'master', env=env)
            seed = (
                'cask "flux-markdown" do\n'
                '  version "1.0.0"\n'
                '  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  name "FluxMarkdown"\n'
                '  livecheck do\n    url :stable\n    strategy :github_latest\n  end\n'
                'end\n'
            )
            _init_git_repo(tap, {'Casks/flux-markdown.rb': seed, 'Drafts/flux-markdown-official.rb': seed})
            _git(tap, 'remote', 'add', 'origin', str(origin), env=env)
            _git(tap, 'push', '-u', 'origin', 'master', env=env)

            # Plant an existing manual handoff for v1.2.3 bound to a DIFFERENT manifest/sha!
            existing_handoff = {
                'version': '1.2.3',
                'dmg_sha256': 'f' * 64,
                'manifest_sha256': 'e' * 64,
                'base_oid': _git(tap, 'rev-parse', 'HEAD', env=env).stdout.strip(),
            }
            handoff_path = tap / '.flux-cask-pending-v1.2.3.json'
            handoff_bytes = (json.dumps(existing_handoff) + '\n').encode('utf-8')
            handoff_path.write_bytes(handoff_bytes)

            r_b17 = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=repo,
                env=clean_git_env(
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                    FLUX_DMG_PATH=str(dmg_path),
                    FLUX_EXPECTED_DMG_SHA256=dmg_sha,
                    FLUX_EXPECTED_INSTALLER_SHA256=inst_sha,
                    CI='true',
                ),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_b17.returncode, 1, f'B-17: conflicting handoff must fail with rc=1! stdout={r_b17.stdout} stderr={r_b17.stderr}')
            self.assertEqual(handoff_path.read_bytes(), handoff_bytes, 'B-17: conflicting handoff must remain byte-for-byte untouched!')
            self.assertIn('version "1.0.0"', (tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'), 'B-17: cask must remain untouched')
            handoff_path.unlink()

            # B-29: Commit updated 100644 casks locally and push, then let another remote commit change
            # Drafts/flux-markdown-official.rb mode from 100644 to 100755 with IDENTICAL blob SHA ->
            # updater completion path MUST detect the remote tree mode mismatch (`100755` != `100644`)!
            r_gen = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=repo,
                env=clean_git_env(
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                    FLUX_DMG_PATH=str(dmg_path),
                    FLUX_EXPECTED_DMG_SHA256=dmg_sha,
                    FLUX_EXPECTED_INSTALLER_SHA256=inst_sha,
                    CI='true',
                ),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_gen.returncode, 2, r_gen.stdout + r_gen.stderr)
            handoff_path.unlink()
            _git(tap, 'add', 'Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb', env=env)
            _git(tap, 'commit', '-m', 'update v1.2.3 with 100644', env=env)
            _git(tap, 'push', 'origin', 'master', env=env)
            # Push a second commit from an independent clone changing ONLY the mode to 100755!
            other_clone = tmp / 'other-tap-clone'
            _git(tmp, 'clone', str(origin), str(other_clone), env=env)
            _git(other_clone, 'config', 'user.email', 'other@example.com', env=env)
            _git(other_clone, 'config', 'user.name', 'Other', env=env)
            (other_clone / 'Drafts/flux-markdown-official.rb').chmod(0o755)
            _git(other_clone, 'add', 'Drafts/flux-markdown-official.rb', env=env)
            _git(other_clone, 'commit', '-m', 'chmod 755 official cask', env=env)
            _git(other_clone, 'push', 'origin', 'master', env=env)

            r_mode = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=repo,
                env=clean_git_env(
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                    FLUX_DMG_PATH=str(dmg_path),
                    FLUX_EXPECTED_DMG_SHA256=dmg_sha,
                    FLUX_EXPECTED_INSTALLER_SHA256=inst_sha,
                    CI='true',
                ),
                capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_mode.returncode, 0, f'B-29: remote 100755 cask mode must fail completion! stdout={r_mode.stdout} stderr={r_mode.stderr}')
            self.assertIn('100644', r_mode.stdout + r_mode.stderr)

        # 3. B-38 & B32-16: submit-to-homebrew.sh uses unified validator for single commit, sole parent, zero merges, and 100644 mode!
        sub_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
        self.assertIn('PR_MERGE_BASE', sub_src)
        self.assertIn('validate_homebrew_cask_commit', sub_src)
        self.assertIn('commit_count=$(git rev-list --count', sub_src)
        self.assertIn('cask_mode=$(git ls-tree', sub_src)

    # MARK: - B-14: verify-release-entitlements.sh rejects signed thin embedded Sparkle.framework in universal host
    def test_b31_14_verify_release_entitlements_rejects_thin_sparkle_framework(self):
        with tempfile.TemporaryDirectory(prefix='flux-b31-14-') as d:
            tmp = Path(d)
            c_src = tmp / 'stub.c'
            c_src.write_text('int main(void) { return 0; }\n', encoding='utf-8')
            arm_bin = tmp / 'arm64_bin'
            x86_bin = tmp / 'x86_bin'
            uni_bin = tmp / 'uni_bin'
            subprocess.run(['/usr/bin/clang', '-arch', 'arm64', '-mmacosx-version-min=11.0', str(c_src), '-o', str(arm_bin)], check=True)
            subprocess.run(['/usr/bin/clang', '-arch', 'x86_64', '-mmacosx-version-min=11.0', str(c_src), '-o', str(x86_bin)], check=True)
            subprocess.run(['/usr/bin/lipo', '-create', str(arm_bin), str(x86_bin), '-output', str(uni_bin)], check=True)

            valid_pubkey = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq='
            canonical_feed = 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml'

            def make_app(name: str, *, thin_sparkle: bool) -> Path:
                app = tmp / name / 'FluxMarkdown.app'
                appex = app / 'Contents/PlugIns/MarkdownPreview.appex'
                xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
                for bundle, exe, bid, extra in [
                    (app, 'FluxMarkdown', 'com.xykong.Markdown', {'SUPublicEDKey': valid_pubkey, 'SUFeedURL': canonical_feed, 'LSMinimumSystemVersion': '11.0'}),
                    (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook', {'LSMinimumSystemVersion': '11.0'}),
                    (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher', {}),
                ]:
                    (bundle / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
                    (bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                        'CFBundleIdentifier': bid,
                        'CFBundleExecutable': exe,
                        'CFBundleShortVersionString': '1.99.999',
                        'CFBundleVersion': '999',
                        **extra,
                    }))
                    shutil.copyfile(uni_bin, bundle / 'Contents/MacOS' / exe)
                    (bundle / 'Contents/MacOS' / exe).chmod(0o755)

                fw = app / 'Contents/Frameworks/Sparkle.framework'
                ver = fw / 'Versions/B'
                (ver / 'Resources').mkdir(parents=True, exist_ok=True)
                (ver / 'Resources/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': 'org.sparkle-project.Sparkle',
                    'CFBundleExecutable': 'Sparkle',
                    'CFBundlePackageType': 'FMWK',
                    'CFBundleShortVersionString': '2.9.3',
                    'CFBundleVersion': '2060',
                }))
                sp_bin = arm_bin if thin_sparkle else uni_bin
                for rel in ('Sparkle', 'Autoupdate'):
                    shutil.copyfile(sp_bin, ver / rel)
                    (ver / rel).chmod(0o755)
                for h_rel, h_exe, h_bid in [
                    ('Updater.app', 'Updater', 'org.sparkle-project.Sparkle.Updater'),
                    ('XPCServices/Downloader.xpc', 'Downloader', 'org.sparkle-project.Sparkle.Downloader'),
                    ('XPCServices/Installer.xpc', 'Installer', 'org.sparkle-project.Sparkle.Installer'),
                ]:
                    hb = ver / h_rel
                    (hb / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
                    (hb / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                        'CFBundleIdentifier': h_bid,
                        'CFBundleExecutable': h_exe,
                        'CFBundleShortVersionString': '2.9.3',
                        'CFBundleVersion': '2060',
                    }))
                    shutil.copyfile(sp_bin, hb / 'Contents/MacOS' / h_exe)
                    (hb / 'Contents/MacOS' / h_exe).chmod(0o755)
                    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(hb)], check=True, capture_output=True)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(ver / 'Autoupdate')], check=True, capture_output=True)
                os.symlink('B', fw / 'Versions/Current')
                os.symlink('Versions/Current/Sparkle', fw / 'Sparkle')
                os.symlink('Versions/Current/Resources', fw / 'Resources')
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(fw)], check=True, capture_output=True)

                for bundle, ent_src in [
                    (xpc, ROOT / 'Sources/SearchLauncher/SearchLauncher.entitlements'),
                    (appex, ROOT / 'Sources/MarkdownPreview/MarkdownPreviewRelease.entitlements'),
                    (app, ROOT / 'Sources/Markdown/MarkdownRelease.entitlements'),
                ]:
                    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', str(ent_src), str(bundle)], check=True, capture_output=True)
                return app

            good = make_app('good', thin_sparkle=False)
            bad = make_app('thin', thin_sparkle=True)
            r_good = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify-release-entitlements.sh'), '--expected-version', '1.99.999', '--expected-sparkle-key', valid_pubkey, str(good)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_good.returncode, 0, r_good.stdout + r_good.stderr)
            r_bad = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify-release-entitlements.sh'), '--expected-version', '1.99.999', '--expected-sparkle-key', valid_pubkey, str(bad)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_bad.returncode, 0, f'B-14: thin Sparkle.framework in universal host MUST fail! stdout={r_bad.stdout}')
            self.assertIn('Sparkle', r_bad.stdout + r_bad.stderr)

    # MARK: - B-16 & B-40: Issue 64 duplicate JSON key rejection & symlinked renderer source rejection
    def test_b31_16_and_40_issue64_duplicate_json_keys_and_symlink_renderer_inputs(self):
        # 1. B-16: build-review-packet.py rejects duplicate keys in app-export-evidence.json
        brp = _load_py_module(ROOT / 'scripts/issue64/build-review-packet.py', 'r31_build_review_packet')
        pdf_sha = 'a' * 64
        dup_evidence = (
            '{'
            f'"candidatePDFSha256": "{pdf_sha}",'
            f'"executableSha256": "{"b" * 64}",'
            '"invalidExport": {"exitCode": 0, "exitCode": 1, "outputCreated": true, "outputCreated": false, "reason": "mathematics-blocker-prepare-export", "stage": "prepare-export"}'
            '}'
        )
        with self.assertRaises(ValueError) as ctx:
            brp.validate_export_evidence(dup_evidence, pdf_sha)
        self.assertIn('Duplicate JSON key', str(ctx.exception))

        # Also verify test-issue64-product-export.sh uses _loads_json_no_duplicates on provenance & structures!
        exp_src = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        self.assertIn('def _loads_json_no_duplicates(', exp_src)
        self.assertIn("if 'Duplicate JSON key' in str(exc):\n            provenance_conflict = True", exp_src)

        # 2. B-40: test-issue64-math.sh refuses symlinked files and directories in web-renderer source tree!
        math_src = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        s = math_src.index('def _snapshot_renderer_inputs(')
        e = math_src.index('\nrenderer_input_hashes = _snapshot_renderer_inputs(', s)
        ns = {'Path': Path, 'hashlib': hashlib, 'os': os, 'stat': stat}
        exec(math_src[s:e], ns)
        snap_fn = ns['_snapshot_renderer_inputs']
        with tempfile.TemporaryDirectory(prefix='flux-b31-40-') as d:
            tmp = Path(d)
            ext_target = tmp / 'outside.ts'
            ext_target.write_text('export const x = 1;\n', encoding='utf-8')
            wr = tmp / 'web-renderer'
            (wr / 'src').mkdir(parents=True)
            os.symlink(ext_target, wr / 'src/linked.ts')
            with self.assertRaises(SystemExit) as ctx2:
                snap_fn(wr)
            self.assertIn('symlink', str(ctx2.exception).lower())

    # MARK: - B-18, B-19, B-30, B-47: Standalone manifest latest-only guard, stale index fail-closed, appcast hardlink preflight, public feed lock cleanup
    def test_b31_18_and_19_and_30_and_47_manifest_stale_index_appcast_and_feed_lock(self):
        # 1. B-18 & R62 T-F03: Real tagged repo release-manifest.py write refuses replacing unpublished
        # latest-only version A (without completion checkpoint), then archives A and advances to B once
        # A has a matching publication checkpoint!
        with tempfile.TemporaryDirectory(prefix='flux-b31-18-') as d:
            repo = Path(d) / 'repo'
            repo.mkdir()
            def _git_local(*args):
                subprocess.run(['git', *args], cwd=repo, env=clean_git_env(), check=True, capture_output=True, text=True)
            def _portfile(ver: str, tar_bytes: bytes) -> str:
                rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode().strip().split()[-1]
                sha = hashlib.sha256(tar_bytes).hexdigest()
                return (
                    f'github.setup xykong flux-markdown {ver} v\n'
                    f'checksums rmd160 {rmd} \\\n'
                    f'          sha256 {sha} \\\n'
                    f'          size {len(tar_bytes)}\n'
                )
            _git_local('init', '-b', 'master')
            _git_local('config', 'user.email', 'test@example.com')
            _git_local('config', 'user.name', 'Test')
            (repo / 'macports').mkdir(parents=True)
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            tar_a = b'tar-a-payload'
            (repo / '.version').write_text('1.66.973\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('## [1.66.973] - 2026-12-26\n\n### Bug Fixes\n- Fix A\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(_portfile('1.66.973', tar_a), encoding='utf-8')
            _git_local('add', '.version', 'CHANGELOG.md', 'macports/Portfile')
            _git_local('commit', '-m', 'v1.66.973')
            oid_a = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=clean_git_env(), text=True).strip()
            _git_local('tag', 'v1.66.973')
            notes_a = '### Bug Fixes\n- Fix A\n'
            (art / 'FluxMarkdown.dmg').write_bytes(b'dmg-a')
            (repo / 'release_notes_tmp.md').write_text(notes_a, encoding='utf-8')
            (art / 'release-notes-v1.66.973.md').write_text(notes_a, encoding='utf-8')
            (art / 'FluxMarkdown-1.66.973-macports-source.tar.gz').write_bytes(tar_a)
            (art / 'prep-v1.66.973.json').write_text(json.dumps({
                'version': '1.66.973', 'tag': 'v1.66.973', 'commit': oid_a,
                'notes_path': 'build/artifacts/release-notes-v1.66.973.md',
                'notes_sha256': hashlib.sha256(notes_a.encode('utf-8')).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }, indent=2) + '\n', encoding='utf-8')
            r_a = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write', '--target-commit', oid_a],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_a.returncode, 0, f'T-F03 setup A failed: {r_a.stdout}\n{r_a.stderr}')
            latest = art / 'release-manifest.json'
            v_a_path = art / 'release-manifest-v1.66.973.json'
            latest_a_bytes = latest.read_bytes()
            # Keep ONLY latest-only version A (no versioned copy, no publication checkpoint!)
            v_a_path.unlink()

            # Prepare version B cleanly on a new commit + tag
            tar_b = b'tar-b-payload'
            (repo / '.version').write_text('1.67.980\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('## [1.67.980] - 2026-12-27\n\n### Bug Fixes\n- Fix B\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(_portfile('1.67.980', tar_b), encoding='utf-8')
            _git_local('add', '.version', 'CHANGELOG.md', 'macports/Portfile')
            _git_local('commit', '-m', 'v1.67.980')
            oid_b = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=clean_git_env(), text=True).strip()
            _git_local('tag', 'v1.67.980')
            notes_b = '### Bug Fixes\n- Fix B\n'
            (art / 'FluxMarkdown.dmg').write_bytes(b'dmg-b')
            (repo / 'release_notes_tmp.md').write_text(notes_b, encoding='utf-8')
            (art / 'release-notes-v1.67.980.md').write_text(notes_b, encoding='utf-8')
            (art / 'FluxMarkdown-1.67.980-macports-source.tar.gz').write_bytes(tar_b)
            (art / 'prep-v1.67.980.json').write_text(json.dumps({
                'version': '1.67.980', 'tag': 'v1.67.980', 'commit': oid_b,
                'notes_path': 'build/artifacts/release-notes-v1.67.980.md',
                'notes_sha256': hashlib.sha256(notes_b.encode('utf-8')).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }, indent=2) + '\n', encoding='utf-8')

            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write', '--target-commit', oid_b],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, f'B-18: must refuse overwriting unpublished latest-only manifest! stdout={r.stdout}')
            self.assertIn('1.66.973', r.stdout + r.stderr, f'T-F03: refusal diagnostic must name unpublished version A: {r.stdout}\n{r.stderr}')
            self.assertEqual(latest.read_bytes(), latest_a_bytes, 'B-18: version A latest-only manifest bytes must stay untouched!')
            self.assertFalse((art / 'release-manifest-v1.67.980.json').exists())

            # Positive control: supplying matching publication checkpoint allows archiving A and advancing to B!
            (art / 'publication-checkpoint-v1.66.973.json').write_text(json.dumps({
                'version': '1.66.973',
                'manifest_sha256': hashlib.sha256(latest_a_bytes).hexdigest(),
                'github': 'complete',
                'sparkle': 'complete',
                'homebrew': 'pending',
            }), encoding='utf-8')
            r_ok = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'write', '--target-commit', oid_b],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ok.returncode, 0, f'T-F03 control failed: {r_ok.stdout}\n{r_ok.stderr}')
            self.assertEqual(v_a_path.read_bytes(), latest_a_bytes)
            self.assertEqual(json.loads(latest.read_text(encoding='utf-8'))['version'], '1.67.980')

        # 2. B-30: write-appcast-item.py preflights os.link BEFORE moving live appcast.xml when RENAME_SWAP unavailable!
        appcast_mod = _load_py_module(ROOT / 'scripts/write-appcast-item.py', 'r31_write_appcast')
        with tempfile.TemporaryDirectory(prefix='flux-b31-30-') as d:
            tmp = Path(d)
            live = tmp / 'appcast.xml'
            orig = b'<rss>live-original</rss>\n'
            live.write_bytes(orig)
            with mock.patch.dict(os.environ, {'FLUX_TEST_DISABLE_RENAME_SWAP': '1'}), \
                 mock.patch.object(appcast_mod.os, 'link', side_effect=OSError(1, 'EPERM')):
                with self.assertRaises(OSError) as ctx:
                    appcast_mod._atomic_publish_checked_appcast(live, '<rss>new</rss>\n', orig)
            self.assertIn('hard-link', str(ctx.exception).lower())
            self.assertTrue(live.is_file(), 'B-30: live appcast.xml must NOT be moved/removed when hard links unsupported!')
            self.assertEqual(live.read_bytes(), orig)

        # 3. B-19 & B-47: Structural checks verifying fail-closed on stale index & private dir for public feed lock
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        pub_src = (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8')
        self.assertIn('but live Git index remains stale', rel_src)
        self.assertIn('live Git index remains stale', pub_src)
        self.assertIn('pub_feed_dir=$(mktemp -d)', pub_src)
        self.assertIn('rm -rf "$pub_feed_dir"', pub_src)

    # MARK: - B-33, B-34, B-35: Benchmark Bash 3.2 safety, ql-bench failure rejection & exclusive temp dir
    def test_b31_33_and_34_and_35_benchmark_bash_ql_failures_and_exclusive_tempdir(self):
        # 1. B-33: benchmark/run-all.sh builds nonempty cmd array (zero empty array expansion under /bin/bash -u)
        run_all_src = (ROOT / 'benchmark/run-all.sh').read_text(encoding='utf-8')
        self.assertNotIn('"${extra_args[@]}"', run_all_src)
        r_b33 = subprocess.run(
            ['/bin/bash', '-euo', 'pipefail', '-c', textwrap.dedent(f"""
                unset LOCAL_DEPLOYMENT_TARGET
                # Extract and invoke run_swift_bench with stubbed make/xcodebuild
                make() {{ return 0; }}
                xcodebuild() {{ printf 'OK:%s\\n' "$*"; }}
                SCRIPT_DIR="{ROOT}/benchmark"
                eval "$(sed -n '/^run_swift_bench()/,/^}}/p' "{ROOT}/benchmark/run-all.sh")"
                run_swift_bench
            """)],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(r_b33.returncode, 0, r_b33.stdout + r_b33.stderr)
        self.assertIn('OK:test -project FluxMarkdown.xcodeproj', r_b33.stdout)

        # 2. B-34 & B-35: ql-bench.sh rejects failing qlmanage, empty thumbnail, and failing cache reset,
        # leaves ql-bench-latest.json untouched on failure, and uses private mktemp -d (never /tmp/ql-bench-$$)!
        ql_src = (ROOT / 'benchmark/ql-bench/ql-bench.sh').read_text(encoding='utf-8')
        self.assertNotIn('/tmp/ql-bench-$$', ql_src)
        with tempfile.TemporaryDirectory(prefix='flux-b31-34-') as d:
            tmp = Path(d)
            res_dir = tmp / 'results'
            res_dir.mkdir()
            latest = res_dir / 'ql-bench-latest.json'
            sentinel = '{"preserved": true}\n'
            latest.write_text(sentinel, encoding='utf-8')

            for mode, stub_body in (
                ('nonzero-thumb', '#!/bin/bash\nif [ "$1" = "-r" ]; then exit 0; fi\nexit 1\n'),
                ('no-png-thumb', '#!/bin/bash\nexit 0\n'),
                ('reset-fail', '#!/bin/bash\nif [ "$1" = "-r" ]; then exit 2; fi\nexit 0\n'),
            ):
                stub = tmp / f'qlmanage-{mode}'
                stub.write_text(stub_body, encoding='utf-8')
                stub.chmod(0o755)
                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'benchmark/ql-bench/ql-bench.sh'), '--iterations', '1', '--warmup', '0', '--fixture', '01-tiny'],
                    env={
                        **os.environ,
                        'FLUX_QLMANAGE_BIN': str(stub),
                        'FLUX_QL_BENCH_RESULTS_DIR': str(res_dir),
                        'FLUX_QL_BENCH_TIMEOUT_SECONDS': '5',
                        'FLUX_QL_RESET_SLEEP_SECONDS': '0',
                    },
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r.returncode, 0, f'B-34 ({mode}): failed render/reset must exit nonzero! stdout={r.stdout}')
                self.assertEqual(latest.read_text(encoding='utf-8'), sentinel, f'B-34 ({mode}): must NOT overwrite ql-bench-latest.json!')

    # MARK: - B-36, B-37, B-41, B-46, B-48: Diagnostics, WebKit unresolved preserve, check-links offsets, TESTING.md
    def test_b31_36_and_37_and_41_and_46_and_48_diagnostics_webkit_links_and_docs(self):
        # 1. B-36: diagnose-update.sh launchctl AWK rejects different job, different UID, and environment root!
        du_text = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        ls = du_text.index('FLUX_AWK_PIDS="$raw/pids.txt" /usr/bin/awk -v sample="$sample" -v domain="$domain" -v job="$job" \'')
        awk_start = du_text.index("'\n", ls) + 2
        awk_end = du_text.index("\n        ' \"$raw/sample-$sample-$domain-$job.txt\"", awk_start)
        lctl_awk = du_text[awk_start:awk_end]

        with tempfile.TemporaryDirectory(prefix='flux-b31-36-') as d:
            tmp = Path(d)
            for label, body in (
                ('other-job', 'gui/501/com.other.Work = {\n  state = running\n  pid = 392\n}\n'),
                ('other-uid', 'gui/502/com.xykong.Markdown-sparkle-updater = {\n  state = running\n  pid = 393\n}\n'),
                ('env-root', 'environment = {\n  state = running\n  pid = 394\n}\n'),
            ):
                pf = tmp / f'pids-{label}.txt'
                r = subprocess.run(
                    ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater', lctl_awk],
                    input=body,
                    env={**os.environ, 'FLUX_AWK_PIDS': str(pf), 'FLUX_AWK_TARGET': 'gui/501/com.xykong.Markdown-sparkle-updater'},
                    capture_output=True, text=True, check=True,
                )
                self.assertIn('launchctlAmbiguous=true', r.stdout, f'B-36 ({label}): must flag ambiguous! got={r.stdout!r}')
                self.assertFalse(pf.exists(), f'B-36 ({label}): must NOT emit PID!')

        # 2. B-37: diagnose-quicklook-session.sh counts non-string/missing eventMessage from app subsystem as invalidRecords!
        with tempfile.TemporaryDirectory(prefix='flux-b31-37-') as d:
            tmp = Path(d)
            self_tok = '11111111-2222-3333-4444-555555555555'
            find_tok = 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'
            att_tok = '99999999-8888-7777-6666-555555555555'
            exe_path = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'
            events = tmp / 'events.jsonl'
            events.write_text('\n'.join([
                json.dumps({
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe_path,
                    'processID': 1234,
                    'eventMessage': f'FluxQuickLookStage schema=2 token={find_tok} version=1.2.3 build=100 attempt={att_tok} context=quicklook stage=rendered error=none code=0',
                }),
                json.dumps({
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe_path,
                    'processID': 1234,
                    'eventMessage': [f'FluxQuickLookStage schema=2 token={find_tok} version=1.2.3 build=100 attempt={att_tok} context=quicklook stage=rendererFailed error=WKErrorDomain code=1'],
                }),
            ]) + '\n', encoding='utf-8')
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
                'streamExit': 0,
                'streamQuiesced': True,
                'baselineState': 'ok',
                'baselineExit': 0,
                'baselinePath': str(baseline),
            }), encoding='utf-8')
            r_ql = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(events), str(cfg)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ql.returncode, 0, r_ql.stdout + r_ql.stderr)
            summary = json.loads(r_ql.stdout)
            self.assertGreaterEqual(summary['capture']['invalidRecords'], 1, f'B-37: array eventMessage must count as invalidRecord: {summary}')
            self.assertEqual(summary['visibleOutcomeCorrelation'], 'uncorrelated-incomplete-capture')
            self.assertFalse(summary['visibleOutcomeMismatch'])
            self.assertEqual(summary['finder']['status'], 'rendered', 'Valid stage evidence must still be retained')

        # 3. B-41: test-renderer-webkit.sh carries unresolved status independently of marker file creation!
        wk_src = (ROOT / 'scripts/test-renderer-webkit.sh').read_text(encoding='utf-8')
        self.assertIn('UNRESOLVED_GROUP_DETECTED=0', wk_src)
        self.assertIn('UNRESOLVED_GROUP_DETECTED=1', wk_src)
        self.assertIn('if [ "${UNRESOLVED_GROUP_DETECTED:-0}" -eq 1 ]; then', wk_src)

        # 4. B-46: check-links.sh reports exact source line after multiline image alt text AND multiline code span!
        with tempfile.TemporaryDirectory(prefix='flux-b31-46-') as d:
            tmp = Path(d)
            (tmp / 'ok.png').write_bytes(b'png')
            md_img = tmp / 'multiline-img.md'
            md_img.write_text('![alt line 1\nalt line 2](ok.png) [broken](missing-a.md)\n', encoding='utf-8')
            r_img = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(md_img)], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_img.returncode, 0)
            self.assertIn(f'{md_img}:2 -> missing-a.md', r_img.stderr, f'B-46 image alt line shifted: {r_img.stderr}')

            md_code = tmp / 'multiline-code.md'
            md_code.write_text('`code line 1\ncode line 2` [broken](missing-b.md)\n', encoding='utf-8')
            r_code = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(md_code)], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_code.returncode, 0)
            self.assertIn(f'{md_code}:2 -> missing-b.md', r_code.stderr, f'B-46 inline code line shifted: {r_code.stderr}')

        # 5. B-48: docs/testing/TESTING.md points to tracked resources with zero absent paths!
        testing_doc = (ROOT / 'docs/testing/TESTING.md').read_text(encoding='utf-8')
        for absent in ('Tests/test-link-navigation.md', 'Tests/watch-console.sh', 'Tests/check-logs.sh'):
            self.assertNotIn(absent, testing_doc, f'B-48: absent path {absent} still listed in TESTING.md')
        self.assertIn('../../Tests/fixtures/reading-workflow/origin.md', testing_doc)
        self.assertIn('../../Tests/TEST_LINK_ALERT.md', testing_doc)


if __name__ == '__main__':
    unittest.main()
