#!/usr/bin/env python3
"""Isolated Round 29 regression suite covering build, release, installer, diagnostic, and Issue 64 hardening (B29-01..B29-30)."""
from __future__ import annotations

import atexit
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r29-qllock-')
atexit.register(shutil.rmtree, _ISO_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R29 = create_suite_ql_isolation_dir('flux-r29-ql-')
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
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R29)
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


def _make_disposable_app(app_path: Path, *, version: str = '1.2.3', build: str = '3', marker: str = 'v1') -> Path:
    macos = app_path / 'Contents/MacOS'
    res = app_path / 'Contents/Resources'
    ext_macos = app_path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS'
    xpc_dir = app_path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    ext_macos.mkdir(parents=True, exist_ok=True)
    xpc_dir.mkdir(parents=True, exist_ok=True)
    source_info = plistlib.loads((ROOT / 'Sources/Markdown/Info.plist').read_bytes())
    source_info['CFBundleShortVersionString'] = version
    source_info['CFBundleVersion'] = build
    source_info['CFBundleIdentifier'] = 'com.xykong.Markdown'
    (app_path / 'Contents/Info.plist').write_bytes(plistlib.dumps(source_info))
    (app_path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
    }))
    (xpc_dir / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
    }))
    exe = macos / 'FluxMarkdown'
    exe.write_text(
        f'#!/bin/bash\n# {marker}\n'
        'if [ "$1" = "--default-md-roles" ]; then printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'; fi\n'
        'if [ "$1" = "--default-md-state" ]; then printf \'{}\\n\'; fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    exe.chmod(0o755)
    (res / 'marker.txt').write_text(marker, encoding='utf-8')
    return app_path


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


class Round29ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B29-01: DMG resume keeps committed receipt through reconciliation
    def test_b29_01_dmg_resume_keeps_committed_receipt_and_reuses_pair(self):
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        # release.sh must NOT delete $DMG_DIGEST_FILE before invoking create_dmg.sh!
        m_call = re.search(
            r'DMG_DIGEST_FILE="build/artifacts/\.dmg-verified-v\$\{NEW_FULL_VERSION\}\.json"(.*?)create_dmg\.sh',
            rel_src,
            re.S,
        )
        self.assertIsNotNone(m_call)
        self.assertNotIn('rm -f "$DMG_DIGEST_FILE"', m_call.group(1), 'release.sh must keep $DMG_DIGEST_FILE before create_dmg.sh')
        # And it MUST still retire $DMG_DIGEST_FILE after release-manifest.py write!
        self.assertRegex(rel_src, r'release-manifest\.py write[\s\S]*?rm -f "\$PORTFILE_DIGEST_FILE" "\$DMG_DIGEST_FILE"')

        # Exercise the exact failure + resume sequence through create_dmg.sh's PY_PUB_DMG engine:
        # 1) Previous versioned DMG exists (no manifest yet)
        # 2) Run 1 sets FLUX_TEST_FAIL_DMG_INTENT_UNLINK=1 -> commits DMG + receipt, retires backup, leaves journal
        # 3) Run 2 clears flag and preserves receipt (matching release.sh --resume) -> verifies & reuses pair cleanly!
        pub_code = _extract_heredoc(ROOT / 'scripts/create_dmg.sh', 'PY_PUB_DMG')
        with tempfile.TemporaryDirectory(prefix='flux-b29-01-') as d:
            tmp = Path(d)
            art = tmp / 'build/artifacts/v1.99.999'
            art.mkdir(parents=True)
            dst_dmg = art / 'FluxMarkdown.dmg'
            dst_dmg.write_bytes(b'PREVIOUS-VERSIONED-DMG')
            receipt = tmp / 'build/artifacts/.dmg-verified-v1.99.999.json'
            intent = art / '.FluxMarkdown.dmg.pub-intent.json'

            def make_staged(name: str, payload: bytes) -> tuple[Path, str]:
                p = tmp / name
                p.write_bytes(payload)
                st = os.lstat(p)
                snap = json.dumps({
                    'dev': st.st_dev, 'ino': st.st_ino,
                    'size': st.st_size, 'sha256': hashlib.sha256(payload).hexdigest(),
                })
                return p, snap

            payload_v2 = b'NEW-COMMITTED-DMG-BYTES-V2'
            s1, snap1 = make_staged('stage1.dmg', payload_v2)
            r1 = subprocess.run(
                [sys.executable, '-c', pub_code, str(s1), str(dst_dmg), snap1, str(receipt)],
                cwd=tmp,
                env=clean_git_env(FLUX_TEST_FAIL_DMG_INTENT_UNLINK='1'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r1.returncode, 0, 'Intent unlink failure must exit non-zero')
            self.assertEqual(dst_dmg.read_bytes(), payload_v2)
            self.assertTrue(receipt.is_file(), 'Committed receipt must exist')
            self.assertTrue(intent.is_file(), 'Unretired intent must remain')
            old_prev = json.loads(intent.read_text(encoding='utf-8')).get('prev_backup')
            self.assertTrue(old_prev and not Path(old_prev).exists(), 'Previous backup was retired on commit')

            # Resume WITHOUT deleting receipt (as release.sh now preserves it!)
            s2, snap2 = make_staged('stage2.dmg', payload_v2)
            r2 = subprocess.run(
                [sys.executable, '-c', pub_code, str(s2), str(dst_dmg), snap2, str(receipt)],
                cwd=tmp,
                env=clean_git_env(),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r2.returncode, 0, f'Resume with preserved receipt must succeed: {r2.stderr}')
            self.assertEqual(dst_dmg.read_bytes(), payload_v2)
            self.assertFalse(intent.exists(), 'Intent must be retired on resume')
            self.assertFalse(s2.exists(), 'Unused candidate stage DMG must be removed')
            rec_obj = json.loads(receipt.read_text(encoding='utf-8'))
            self.assertEqual(rec_obj['sha256'], hashlib.sha256(payload_v2).hexdigest())

    # MARK: - B29-02: Standalone create_macports_tarball.sh reconciles its own tarball_rollback_pending
    def test_b29_02_standalone_macports_exporter_recovers_tarball_rollback_pending(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-02-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            ver = '1.99.999'
            portfile_tpl = textwrap.dedent("""\
                PortSystem 1.0
                github.setup xykong flux-markdown 1.0.1 v
                checksums rmd160 0000000000000000000000000000000000000000 \\
                          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\
                          size 1
            """)
            commit_oid = _init_git_repo(repo, {
                '.version': ver + '\n',
                'project.yml': 'name: FluxMarkdown\npackages:\n  Sparkle:\n    url: x\n',
                'macports/Portfile': portfile_tpl,
                'Sources/Markdown/UpdateDelegate.swift': 'import Cocoa\n',
                'Sources/Markdown/MarkdownApp.swift': 'import Sparkle\nstruct App {}\n',
                'web-renderer/package.json': '{"name":"wr"}\n',
            })
            # Copy real exporter + repo guard into temp repo
            (repo / 'scripts').mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'scripts/create_macports_tarball.sh').chmod(0o755)
            _git(repo, 'add', 'scripts')
            _git(repo, 'commit', '-m', 'add scripts')
            commit_oid = _git(repo, 'rev-parse', 'HEAD').stdout.strip()

            # Fast shims for npm + xcodegen
            tools = tmp / 'tools'
            tools.mkdir()
            for tool_name, body in (
                ('npm', '#!/bin/bash\nmkdir -p dist && echo ok > dist/index.html\nexit 0\n'),
                ('xcodegen', '#!/bin/bash\nmkdir -p FluxMarkdown.xcodeproj\nexit 0\n'),
            ):
                p = tools / tool_name
                p.write_text(body, encoding='utf-8')
                p.chmod(0o755)

            art_dir = repo / 'build/artifacts'
            art_dir.mkdir(parents=True)
            tarball = art_dir / f'FluxMarkdown-{ver}-macports-source.tar.gz'
            tarball.write_bytes(b'PREVIOUS-TARBALL-CONTENT-V0')
            digest_out = art_dir / f'.portfile-verified-v{ver}.sha256'
            intent_out = art_dir / f'.portfile-export-intent-v{ver}.json'

            base_env = clean_git_env(
                PATH=f'{tools}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                FLUX_PORTFILE_DIGEST_OUT=str(digest_out),
                FLUX_PORTFILE_INTENT_OUT=str(intent_out),
            )
            # Run 1: fail digest rename AND fail tarball rollback -> Portfile rolls back, intent records tarball_rollback_pending!
            r1 = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), ver, '--commit', commit_oid],
                cwd=repo,
                env={**base_env, 'FLUX_TEST_FAIL_MACPORTS_DIGEST_RENAME': '1', 'FLUX_TEST_MACPORTS_FAIL_TARBALL_ROLLBACK': '1'},
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertTrue(intent_out.is_file(), 'tarball_rollback_pending intent must persist')
            rec = json.loads(intent_out.read_text(encoding='utf-8'))
            self.assertEqual(rec.get('rollback_phase'), 'tarball_rollback_pending')
            self.assertEqual((repo / 'macports/Portfile').read_text(encoding='utf-8'), portfile_tpl)

            # Run 2: clear both failure flags and retry through the SAME shell entry point!
            r2 = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), ver, '--commit', commit_oid],
                cwd=repo,
                env=base_env,
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r2.returncode, 0, f'B29-02: retry after tarball_rollback_pending must succeed: {r2.stdout}\n{r2.stderr}')
            self.assertIn('Completed pending MacPorts archive rollback', r2.stderr)
            self.assertFalse(intent_out.exists(), 'Intent must be retired after successful replacement')
            self.assertTrue(digest_out.is_file(), 'Digest receipt must be written after successful retry')
            self.assertNotEqual(tarball.read_bytes(), b'PREVIOUS-TARBALL-CONTENT-V0')

    # MARK: - B29-03 & B29-11: build-release-remotely.sh post-swap failure & os.walk onerror
    def test_b29_03_and_11_remote_build_post_swap_recovery_and_walk_onerror(self):
        script_src = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        self.assertIn('onerror=_raise_walk_error', script_src)
        self.assertIn('swapped_with_prev = True', script_src)
        self.assertIn('not preserve_extract_dir and not swapped_with_prev', script_src)

        # Verify _bundle_tree_inventory_sha_or_none fails closed (returns None) when os.scandir raises OSError
        py_body = _extract_heredoc(ROOT / 'scripts/build-release-remotely.sh', 'PY_REMOTE_BUILD')
        m_fn = re.search(r'(def _bundle_tree_inventory_sha_or_none\(.*?\n(?=\n\nclass ))', py_body, re.S)
        self.assertIsNotNone(m_fn)
        ns = {'Path': Path, 'os': os, 'hashlib': hashlib}
        exec('from __future__ import annotations\n' + m_fn.group(1), ns)
        inv_fn = ns['_bundle_tree_inventory_sha_or_none']

        with tempfile.TemporaryDirectory(prefix='flux-b29-11-') as d:
            tmp = Path(d)
            tree = tmp / 'bundle'
            (tree / 'sub').mkdir(parents=True)
            (tree / 'sub/a.txt').write_text('hello', encoding='utf-8')
            self.assertIsNotNone(inv_fn(tree))

            # Root enumeration failure -> must return None (NOT digest of empty tree!)
            with mock.patch('os.scandir', side_effect=PermissionError('root denied')):
                self.assertIsNone(inv_fn(tree), 'B29-11: root scandir error must fail closed with None')

            # Nested enumeration failure -> must return None!
            real_scandir = os.scandir
            def fail_nested(path='.'):
                if Path(path).name == 'sub':
                    raise PermissionError('nested denied')
                return real_scandir(path)
            with mock.patch('os.scandir', side_effect=fail_nested):
                self.assertIsNone(inv_fn(tree), 'B29-11: nested scandir error must fail closed with None')

        # Exercise real build-release-remotely.sh post-swap failure (both reversible AND non-reversible fallback)!
        with tempfile.TemporaryDirectory(prefix='flux-b29-03-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            ver = '1.99.999'
            commit_oid = _init_git_repo(repo, {
                '.version': ver + '\n',
                'README.md': 'ok\n',
            })
            _git(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / 'scripts/build-release-remotely.sh', repo / 'scripts/build-release-remotely.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            verify_stub = repo / 'scripts/verify-release-entitlements.sh'
            verify_stub.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            verify_stub.chmod(0o755)
            ac_stub = repo / 'scripts/issue64/asset-closure.py'
            ac_stub.parent.mkdir(parents=True, exist_ok=True)
            ac_stub.write_text('print("{}")\n', encoding='utf-8')

            # Build zip artifact containing candidate app
            cand_src = tmp / 'cand-src'
            _make_disposable_app(cand_src / 'FluxMarkdown.app', version=ver, build='999', marker='CANDIDATE-NEW')
            zip_artifact = tmp / 'artifact.zip'
            subprocess.run(['/usr/bin/ditto', '-c', '-k', '--keepParent', str(cand_src / 'FluxMarkdown.app'), str(zip_artifact)], check=True)

            # Pre-seed last good extraction at build/remote-release-7777
            run_id = '7777'
            out_dir = repo / 'build' / f'remote-release-{run_id}'
            _make_disposable_app(out_dir / 'FluxMarkdown.app', version=ver, build='999', marker='LAST-GOOD-PREV')
            prev_marker = out_dir / 'FluxMarkdown.app/Contents/Resources/marker.txt'

            # Seed resumable run state (`build/artifacts/remote-build-run-v<ver>.json`)
            state_path = repo / 'build/artifacts' / f'remote-build-run-v{ver}.json'
            state_path.parent.mkdir(parents=True, exist_ok=True)
            state_path.write_text(json.dumps({
                'version': ver, 'repo': 'xykong/flux-markdown', 'commit': commit_oid,
                'run_id': run_id, 'workflow': 'release-build.yml', 'ref': 'master',
            }), encoding='utf-8')

            zip_sha = hashlib.sha256(zip_artifact.read_bytes()).hexdigest()
            tools = tmp / 'tools'
            tools.mkdir()
            gh_shim = tools / 'gh'
            gh_shim.write_text(textwrap.dedent(f"""\
                #!/usr/bin/env python3
                import json, shutil, sys
                from pathlib import Path
                args = sys.argv[1:]
                if args[:2] == ['run', 'view']:
                    if '--jq' in args:
                        jq = args[args.index('--jq') + 1]
                        if 'headSha' in jq:
                            print({commit_oid!r})
                            sys.exit(0)
                        if 'conclusion' in jq:
                            print('success')
                            sys.exit(0)
                    print(json.dumps({{
                        'databaseId': {run_id},
                        'status': 'completed',
                        'conclusion': 'success',
                        'headSha': {commit_oid!r},
                        'url': 'https://github.com/xykong/flux-markdown/actions/runs/{run_id}',
                        'workflowName': 'Release Build',
                    }}))
                    sys.exit(0)
                if args[:2] == ['run', 'download']:
                    flag = '-D' if '-D' in args else '--dir'
                    out_d = Path(args[args.index(flag) + 1])
                    out_d.mkdir(parents=True, exist_ok=True)
                    shutil.copy2({str(zip_artifact)!r}, out_d / 'FluxMarkdown.app.zip')
                    (out_d / 'commit.txt').write_text({commit_oid!r} + '\\n', encoding='utf-8')
                    (out_d / 'version.txt').write_text({ver!r} + '\\n', encoding='utf-8')
                    (out_d / 'SHA256SUMS').write_text('{zip_sha}  FluxMarkdown.app.zip\\n', encoding='utf-8')
                    sys.exit(0)
                if args[:1] == ['api'] and 'artifacts' in ' '.join(args):
                    print(json.dumps({{'total_count': 1, 'artifacts': [{{'id': 1001, 'name': 'release-app', 'expired': False}}]}}))
                    sys.exit(0)
                if args[:1] == ['api'] and '--jq' in args and '.full_name' in args:
                    print('xykong/flux-markdown')
                    sys.exit(0)
                if args[:1] == ['api']:
                    print(json.dumps({{
                        'id': {run_id}, 'status': 'completed', 'conclusion': 'success',
                        'head_sha': {commit_oid!r}, 'event': 'workflow_dispatch',
                    }}))
                    sys.exit(0)
                sys.exit(0)
            """), encoding='utf-8')
            gh_shim.chmod(0o755)

            base_env = clean_git_env(
                PATH=f'{tools}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                RELEASE_TARGET_REPO='xykong/flux-markdown',
                RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='30',
            )
            # Case A: Post-swap check fails -> reverse-swap restores LAST-GOOD-PREV at output_dir!
            r_rev = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'master', commit_oid],
                cwd=repo,
                env={**base_env, 'FLUX_TEST_FAIL_POST_SWAP_CHECK': '1'},
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_rev.returncode, 0)
            self.assertTrue(prev_marker.is_file(), f'B29-03: LAST-GOOD-PREV must be restored at output_dir: {r_rev.stderr}')
            self.assertEqual(prev_marker.read_text(encoding='utf-8'), 'LAST-GOOD-PREV')

            # Case B: Post-swap check fails AND reverse-swap fails -> displaced LAST-GOOD-PREV is
            # preserved intact (NOT deleted by finally!) and recovery sidecar is recorded!
            r_keep = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'master', commit_oid],
                cwd=repo,
                env={**base_env, 'FLUX_TEST_FAIL_POST_SWAP_CHECK': '1', 'FLUX_TEST_FAIL_REVERSE_SWAP': '1'},
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_keep.returncode, 0)
            promo_sidecar = repo / 'build' / f'.remote-release-{run_id}.promotion.json'
            self.assertTrue(promo_sidecar.is_file(), f'B29-03: post_swap_unverified recovery sidecar must be persisted: {r_keep.stderr}')
            ps = json.loads(promo_sidecar.read_text(encoding='utf-8'))
            self.assertEqual(ps.get('phase'), 'post_swap_unverified')
            preserved_prev = Path(ps['displaced_prev'])
            self.assertTrue(preserved_prev.is_dir(), 'B29-03: displaced previous extraction must NOT be deleted by finally')
            self.assertEqual(
                (preserved_prev / 'FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'),
                'LAST-GOOD-PREV',
            )

    # MARK: - B29-04, B29-05, B29-06 & B30-07: Shared Git index lock sync + checked full write + Homebrew lock timeout
    def test_b29_04_05_06_git_index_sync_checked_write_concurrent_edit_and_timeout(self):
        sync_mod = _load_py_module(ROOT / 'scripts/git_index_sync.py', 'git_index_sync_mod')

        # 1) B29-06 & B30-07: Partial os.write loops until complete; partial write + OSError leaves real .git/index untouched!
        # Scope a sanitized environment around every raw Git and in-process sync helper invocation so an
        # inherited external GIT_DIR / GIT_INDEX_FILE can NEVER redirect writes outside the fixture!
        with tempfile.TemporaryDirectory(prefix='flux-b29-06-') as d:
            repo = Path(d) / 'repo'
            _init_git_repo(repo, {'a.txt': 'v1\n', 'other.txt': 'keep\n'})
            iso_env = clean_git_env()
            with mock.patch.dict(os.environ, iso_env, clear=True):
                resolved_git_dir = sync_mod.resolve_git_dir(repo, env=iso_env).resolve()
                self.assertEqual(resolved_git_dir, (repo / '.git').resolve())
                self.assertTrue(str((resolved_git_dir / 'index').resolve()).startswith(str(repo.resolve())))
                orig_index_bytes = (repo / '.git/index').read_bytes()
                orig_oid = _git(repo, 'ls-files', '--stage', '--', 'a.txt', env=iso_env).stdout.split()[1]
                new_oid = subprocess.check_output(
                    ['git', '-C', str(repo), 'hash-object', '-w', '--stdin'], input=b'v2\n', env=iso_env
                ).decode('utf-8').strip()
                entries = {
                    'a.txt': {'orig_idx_mode': '100644', 'orig_idx_oid': orig_oid, 'new_mode': '100644', 'new_oid': new_oid}
                }

                # Short write followed by EIO -> must raise OSError, remove index.lock, leave real index intact!
                real_write = os.write
                calls = {'n': 0}
                def partial_then_fail(fd, buf):
                    calls['n'] += 1
                    if calls['n'] == 1:
                        return real_write(fd, bytes(buf[:2]))
                    raise OSError(28, 'No space left on device')

                with mock.patch('os.write', side_effect=partial_then_fail):
                    with self.assertRaises(OSError):
                        sync_mod.sync_git_index_entries_atomically(repo, entries, lock_timeout=1.0, env=iso_env)
                self.assertFalse((repo / '.git/index.lock').exists(), 'index.lock must be cleaned on failed write')
                self.assertEqual((repo / '.git/index').read_bytes(), orig_index_bytes, 'Real index must stay completely untouched')

                # Chunked partial writes that finish cleanly -> must succeed completely!
                def chunked_write(fd, buf):
                    return real_write(fd, bytes(buf[:5]))
                with mock.patch('os.write', side_effect=chunked_write):
                    ok, preserved = sync_mod.sync_git_index_entries_atomically(repo, entries, lock_timeout=1.0, env=iso_env)
                self.assertTrue(ok)
                self.assertEqual(preserved, [])
                self.assertEqual(_git(repo, 'ls-files', '--stage', '--', 'a.txt', env=iso_env).stdout.split()[1], new_oid)

        # 2) B29-04 & B30-07: Concurrent staged edit on same path is preserved untouched under index.lock!
        with tempfile.TemporaryDirectory(prefix='flux-b29-04-') as d:
            repo = Path(d) / 'repo'
            _init_git_repo(repo, {'macports/Portfile': 'v1\n'})
            iso_env = clean_git_env()
            with mock.patch.dict(os.environ, iso_env, clear=True):
                resolved_git_dir = sync_mod.resolve_git_dir(repo, env=iso_env).resolve()
                self.assertEqual(resolved_git_dir, (repo / '.git').resolve())
                orig_oid = _git(repo, 'ls-files', '--stage', '--', 'macports/Portfile', env=iso_env).stdout.split()[1]
                rel_oid = subprocess.check_output(
                    ['git', '-C', str(repo), 'hash-object', '-w', '--stdin'], input=b'release-v2\n', env=iso_env
                ).decode('utf-8').strip()
                # Concurrent Git client stages distinct edit BEFORE sync acquires index.lock
                (repo / 'macports/Portfile').write_text('user-concurrent-edit\n', encoding='utf-8')
                _git(repo, 'add', 'macports/Portfile', env=iso_env)
                user_oid = _git(repo, 'ls-files', '--stage', '--', 'macports/Portfile', env=iso_env).stdout.split()[1]

                ok, preserved = sync_mod.sync_git_index_entries_atomically(
                    repo,
                    {'macports/Portfile': {'orig_idx_mode': '100644', 'orig_idx_oid': orig_oid, 'new_mode': '100644', 'new_oid': rel_oid}},
                    lock_timeout=1.0,
                    env=iso_env,
                )
                self.assertTrue(ok)
                self.assertEqual(preserved, ['macports/Portfile'])
                self.assertEqual(
                    _git(repo, 'ls-files', '--stage', '--', 'macports/Portfile', env=iso_env).stdout.split()[1],
                    user_oid,
                    'B29-04: concurrent staged edit must NOT be overwritten',
                )

        # 3) B29-05: Held index.lock causes --resume-manual to exit non-zero BEFORE push or deleting pending handoff,
        # AND even if remote already matches on retry, local index sync journal is reconciled BEFORE remote shortcut!
        with tempfile.TemporaryDirectory(prefix='flux-b29-05-') as d:
            tmp = Path(d)
            remote = tmp / 'remote.git'
            _git(tmp, 'init', '--bare', str(remote))
            tap = tmp / 'tap'
            base_oid = _init_git_repo(tap, {
                'Casks/flux-markdown.rb': 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ('0' * 64) + '"\nend\n',
                'Drafts/flux-markdown-official.rb': 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ('0' * 64) + '"\nend\n',
            })
            _git(tap, 'remote', 'add', 'origin', str(remote))
            _git(tap, 'push', '-u', 'origin', 'master')

            ver = '1.99.999'
            dmg_sha = 'a' * 64
            new_tap = f'cask "flux-markdown" do\n  version "{ver}"\n  sha256 "{dmg_sha}"\nend\n'
            new_off = f'cask "flux-markdown" do\n  version "{ver}"\n  sha256 "{dmg_sha}"\nend\n'
            (tap / 'Casks/flux-markdown.rb').write_text(new_tap, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(new_off, encoding='utf-8')
            pending = tap / f'.flux-cask-pending-v{ver}.json'
            pending.write_text(json.dumps({
                'schema_version': 2,
                'version': ver,
                'expected_base_oid': base_oid,
                'tap_has_origin': True,
                'rendered_tap_sha256': hashlib.sha256(new_tap.encode()).hexdigest(),
                'rendered_official_sha256': hashlib.sha256(new_off.encode()).hexdigest(),
                'dmg_sha256': dmg_sha,
                'commit_msg': f'chore(cask): update flux-markdown to v{ver}',
                'tap_repo': 'xykong/homebrew-tap',
                'manifest_sha256': '',
                'local_test_origin': True,
                'expected_tap_mode': '100644',
                'expected_official_mode': '100644',
                'changed_files': ['Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb'],
            }), encoding='utf-8')

            ready_f = tmp / 'sync.ready'
            release_f = tmp / 'sync.release'
            lock_f = tap / '.git/index.lock'
            def hold_index_lock():
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not ready_f.exists():
                    time.sleep(0.02)
                if ready_f.exists():
                    lock_f.write_text('locked', encoding='utf-8')
                    release_f.write_text('go', encoding='utf-8')
            t = threading.Thread(target=hold_index_lock, daemon=True)
            t.start()

            r_timeout = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/update-homebrew-cask.sh'), '--resume-manual', ver],
                cwd=ROOT,
                env=clean_git_env(
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                    FLUX_GIT_INDEX_LOCK_TIMEOUT='0.3',
                    FLUX_TEST_HB_BEFORE_INDEX_SYNC_READY_FILE=str(ready_f),
                    FLUX_TEST_HB_BEFORE_INDEX_SYNC_RELEASE_FILE=str(release_f),
                ),
                capture_output=True, text=True, timeout=20,
            )
            t.join(timeout=5)
            self.assertNotEqual(r_timeout.returncode, 0, f'B29-05: lock timeout MUST exit non-zero: {r_timeout.stdout}\n{r_timeout.stderr}')
            self.assertTrue(pending.is_file(), 'B29-05: pending handoff must be retained on index lock timeout')
            self.assertTrue((tap / '.git/flux-hb-index-sync.json').is_file(), 'Sync journal must remain')
            # Remote must NOT have been pushed yet!
            self.assertEqual(_git(tap, 'ls-remote', 'origin', 'refs/heads/master').stdout.split()[0], base_oid)

            # Now simulate remote ALREADY having matching commit while local index is still stale!
            lock_f.unlink(missing_ok=True)
            committed_oid = _git(tap, 'rev-parse', 'HEAD').stdout.strip()
            self.assertNotEqual(committed_oid, base_oid)
            _git(tap, 'push', 'origin', f'{committed_oid}:refs/heads/master')
            # Confirm local index is still stale BEFORE retry
            self.assertNotEqual(_git(tap, 'diff', '--cached', '--name-only').stdout.strip(), '')

            # Retry --resume-manual: MUST reconcile flux-hb-index-sync.json BEFORE taking remote-match shortcut!
            r_retry = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/update-homebrew-cask.sh'), '--resume-manual', ver],
                cwd=ROOT,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap), FLUX_ALLOW_LOCAL_TAP_ORIGIN='1'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_retry.returncode, 0, f'B29-05: retry after lock clears must succeed: {r_retry.stdout}\n{r_retry.stderr}')
            self.assertEqual(_git(tap, 'diff', '--cached', '--name-only').stdout.strip(), '', 'B29-05: local index must be clean!')
            self.assertFalse((tap / '.git/flux-hb-index-sync.json').exists())
            self.assertFalse(pending.exists())

    # MARK: - B29-07: Product PDF export provenance block parses & runs on Apple /usr/bin/python3 (3.9.6)
    def test_b29_07_product_export_python39_compat(self):
        script_path = ROOT / 'scripts/test-issue64-product-export.sh'
        freeze_code = _extract_heredoc(script_path, 'PY_FREEZE_PROV')
        sys_py = '/usr/bin/python3'
        self.assertTrue(Path(sys_py).exists(), 'Expected macOS system /usr/bin/python3')

        with tempfile.TemporaryDirectory(prefix='flux-b29-07-') as d:
            tmp = Path(d)
            app = tmp / 'FluxMarkdown.app'
            app.mkdir()
            out_dir = tmp / 'prov'
            out_dir.mkdir()
            meta = tmp / 'meta.json'
            r = subprocess.run(
                [sys_py, '-c', freeze_code, str(app), '', str(out_dir), str(meta)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, f'B29-07: PY_FREEZE_PROV failed under {sys_py}: {r.stderr}')
            entries = json.loads(meta.read_text(encoding='utf-8'))
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0]['presentAtFreeze'], False)

            # Also verify EVERY Python heredoc in test-issue64-product-export.sh compiles cleanly under /usr/bin/python3!
            for tag in ('PY_GIT_ST', 'PY_FREEZE_PROV', 'PY_RES_ROOT', 'PY_FREEZE_INV', 'PY_CHK_INV', 'PY_CHK_AC'):
                src = _extract_heredoc(script_path, tag)
                rc = subprocess.run([sys_py, '-c', f'compile({src!r}, {tag!r}, "exec")'], capture_output=True, text=True)
                self.assertEqual(rc.returncode, 0, f'{tag} failed compile under {sys_py}: {rc.stderr}')

    # MARK: - B29-08: Sparkle publication reconciles crash between git update-ref and index update
    def test_b29_08_sparkle_appcast_commit_intent_reconciliation(self):
        reconcile_code = _extract_heredoc(ROOT / 'scripts/publish-release.sh', 'PY_RECONCILE_APPCAST_INTENT')
        commit_code = _extract_heredoc(ROOT / 'scripts/publish-release.sh', 'PY_COMMIT_APPCAST')

        with tempfile.TemporaryDirectory(prefix='flux-b29-08-') as d:
            repo = Path(d) / 'repo'
            old_xml = '<rss><channel><item><title>1.0.0</title></item></channel></rss>\n'
            new_xml = '<rss><channel><item><title>1.99.999</title></item></channel></rss>\n'
            old_head = _init_git_repo(repo, {'appcast.xml': old_xml})
            (repo / 'appcast.xml').write_text(new_xml, encoding='utf-8')
            old_idx_oid = _git(repo, 'ls-files', '--stage', '--', 'appcast.xml').stdout.split()[1]
            old_idx_sha = hashlib.sha256(old_xml.encode()).hexdigest()
            new_sha = hashlib.sha256(new_xml.encode()).hexdigest()

            # Simulate crash right after git update-ref (HEAD updated, index still at parent!)
            r_crash = subprocess.run(
                [sys.executable, '-c', commit_code, new_sha, '100644', old_idx_sha, '100644', old_idx_oid,
                 'chore(sparkle): update appcast.xml for v1.99.999', str(ROOT / 'scripts'), old_head],
                cwd=repo,
                env=clean_git_env(FLUX_TEST_STOP_AFTER_APPCAST_UPDATE_REF='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_crash.returncode, 96)
            new_head = _git(repo, 'rev-parse', 'HEAD').stdout.strip()
            self.assertNotEqual(new_head, old_head)
            self.assertEqual(_git(repo, 'ls-files', '--stage', '--', 'appcast.xml').stdout.split()[1], old_idx_oid)
            self.assertTrue((repo / 'build/artifacts/.appcast-commit-intent.json').is_file())

            # Run startup reconciliation -> must cleanly advance index to match HEAD and retire intent!
            r_rec = subprocess.run(
                [sys.executable, '-c', reconcile_code, str(ROOT / 'scripts')],
                cwd=repo,
                env=clean_git_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_rec.returncode, 0, f'B29-08: appcast reconciliation failed: {r_rec.stderr}')
            self.assertEqual(_git(repo, 'status', '--porcelain', '--', 'appcast.xml').stdout.strip(), '')
            self.assertFalse((repo / 'build/artifacts/.appcast-commit-intent.json').exists())

    # MARK: - B29-09: update-homebrew-cask.sh releases tap lock BEFORE invoking publish-release.sh --finalize-homebrew
    def test_b29_09_homebrew_resume_releases_tap_lock_before_finalizer_and_conditional_handoff_rm(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-09-') as d:
            tmp = Path(d)
            # Verify source structure: release_tap_lock runs BEFORE invoking publish-release.sh --finalize-homebrew
            hb_src = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
            m_fin = re.search(r'record_verified_homebrew_and_finalize_publisher\(\)\s*\{(.*?)\n    \}', hb_src, re.S)
            self.assertIsNotNone(m_fin)
            body = m_fin.group(1)
            self.assertLess(body.index('release_tap_lock'), body.index('"$SCRIPT_DIR/publish-release.sh" --finalize-homebrew'))

            # Verify conditional removal helper preserves a concurrently replaced handoff file!
            rm_code = _extract_heredoc(ROOT / 'scripts/update-homebrew-cask.sh', 'PY_RM_PENDING_COND')
            pending = tmp / '.flux-cask-pending-v1.99.999.json'
            pending.write_text('{"id":"handoff-1"}\n', encoding='utf-8')
            st1 = os.lstat(pending)
            id1 = f'{st1.st_dev}:{st1.st_ino}'
            sha1 = hashlib.sha256(pending.read_bytes()).hexdigest()

            # Replace pending with newer handoff-2 before removal runs -> MUST preserve handoff-2!
            pending.write_text('{"id":"handoff-2"}\n', encoding='utf-8')
            r_keep = subprocess.run([sys.executable, '-c', rm_code, str(pending), id1, sha1], capture_output=True, text=True)
            self.assertEqual(r_keep.returncode, 0)
            self.assertEqual(pending.read_text(encoding='utf-8'), '{"id":"handoff-2"}\n')

            # Now call with matching identity of handoff-2 -> MUST remove cleanly!
            st2 = os.lstat(pending)
            r_del = subprocess.run(
                [sys.executable, '-c', rm_code, str(pending), f'{st2.st_dev}:{st2.st_ino}', hashlib.sha256(pending.read_bytes()).hexdigest()],
                capture_output=True, text=True,
            )
            self.assertEqual(r_del.returncode, 0)
            self.assertFalse(pending.exists())

    # MARK: - B29-10: install.sh resolves symlinks BEFORE collapsing `..`
    def test_b29_10_install_sh_resolves_symlinks_before_dotdot(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-10-') as d:
            tmp = Path(d)
            work = tmp / 'work'
            other = tmp / 'other'
            (work / 'Applications').mkdir(parents=True)
            (other / 'subdir').mkdir(parents=True)
            (other / 'Applications').mkdir(parents=True)
            (other / 'Src').mkdir(parents=True)
            (work / 'link').symlink_to(other / 'subdir')

            # Distinct sentinel bundles in BOTH work/Applications and other/Applications!
            _make_disposable_app(work / 'Applications/FluxMarkdown.app', version='1.0.0', build='100', marker='WORK-SENTINEL')
            _make_disposable_app(other / 'Applications/FluxMarkdown.app', version='1.0.0', build='100', marker='OTHER-OLD')
            src_app = _make_disposable_app(other / 'Src/FluxMarkdown.app', version='1.99.999', build='999', marker='NEW-INSTALLED')
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--deep', str(src_app)], check=True, capture_output=True)

            tools = tmp / 'tools'
            tools.mkdir()
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = tools / 'defaults'
            defaults_shim.write_text(textwrap.dedent(f"""\
                #!/usr/bin/env python3
                import plistlib, sys
                from pathlib import Path
                store = Path({str(prefs)!r})
                data = plistlib.loads(store.read_bytes()) if store.is_file() else {{}}
                args = sys.argv[1:]
                if len(args) >= 3 and args[0] == 'read':
                    k = args[2]
                    if k not in data:
                        sys.exit(1)
                    v = data[k]
                    if isinstance(v, bool):
                        print('1' if v else '0')
                    elif isinstance(v, list):
                        print('(\\n' + ',\\n'.join(f'    "{{x}}"' for x in v) + '\\n)')
                    else:
                        print(v)
                    sys.exit(0)
                if len(args) >= 2 and args[0] == 'export':
                    raw = plistlib.dumps(data, fmt=plistlib.FMT_XML)
                    if len(args) >= 3 and args[2] != '-':
                        Path(args[2]).write_bytes(raw)
                    else:
                        sys.stdout.buffer.write(raw)
                    sys.exit(0)
                if len(args) >= 3 and args[0] == 'import':
                    src_raw = sys.stdin.buffer.read() if args[2] == '-' else Path(args[2]).read_bytes()
                    store.write_bytes(plistlib.dumps(plistlib.loads(src_raw)))
                    sys.exit(0)
                if len(args) >= 4 and args[0] == 'write':
                    k = args[2]
                    if args[3] == '-bool':
                        data[k] = args[4].lower() in ('true', '1', 'yes')
                    elif args[3] == '-array':
                        data[k] = args[4:]
                    else:
                        data[k] = args[3]
                    store.write_bytes(plistlib.dumps(data))
                    sys.exit(0)
                if len(args) >= 3 and args[0] == 'delete':
                    data.pop(args[2], None)
                    store.write_bytes(plistlib.dumps(data))
                    sys.exit(0)
                sys.exit(0)
            """), encoding='utf-8')
            defaults_shim.chmod(0o755)
            for name in ('noop', 'qlmanage', 'duti'):
                f = tools / name
                f.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                f.chmod(0o755)
            open_shim = tools / 'open'
            open_shim.write_text(
                '#!/bin/bash\n'
                'ack_file=""; ack_token=""\n'
                'while [ "$#" -gt 0 ]; do\n'
                '  case "$1" in\n'
                '    -o|--stdout) ack_file="$2"; shift 2 ;;\n'
                '    --env)\n'
                '      case "$2" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; esac\n'
                '      shift 2 ;;\n'
                '    *) shift ;;\n'
                '  esac\n'
                'done\n'
                'if [ -n "$ack_file" ] && [ -n "$ack_token" ]; then printf "flux_register_only_ack=%s\\n" "$ack_token" > "$ack_file"; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            open_shim.chmod(0o755)
            target_ext = str((other / 'Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex').resolve())
            pk_shim = tools / 'pluginkit'
            pk_shim.write_text(
                f'#!/bin/bash\necho "+    com.xykong.Markdown.QuickLook(1.99.999) Path = {target_ext}"\nexit 0\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)

            env = clean_git_env(
                PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                FLUX_INSTALL_APPDIR='link/../Applications',
                FLUX_DEFAULTS_BIN=str(defaults_shim),
                FLUX_LSREGISTER_BIN=str(tools / 'noop'),
                FLUX_PLUGINKIT_BIN=str(pk_shim),
            )
            # Run from /work with BOTH relative symlinked FLUX_INSTALL_APPDIR and relative symlinked source path!
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', 'link/../Src/FluxMarkdown.app'],
                cwd=work,
                env=env,
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r.returncode, 0, f'B29-10 install.sh failed: {r.stdout}\n{r.stderr}')
            # other/Applications MUST be updated to NEW-INSTALLED while work/Applications keeps WORK-SENTINEL!
            self.assertEqual(
                (other / 'Applications/FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'),
                'NEW-INSTALLED',
            )
            self.assertEqual(
                (work / 'Applications/FluxMarkdown.app/Contents/Resources/marker.txt').read_text(encoding='utf-8'),
                'WORK-SENTINEL',
                'B29-10: unintended work/Applications copy must remain untouched!',
            )

    # MARK: - B29-11: product-export & math inventory os.walk raise on enumeration errors
    def test_b29_11_product_export_and_math_inventory_walks_raise_on_scandir_error(self):
        for script_rel, tag in (
            ('scripts/test-issue64-product-export.sh', 'PY_FREEZE_INV'),
            ('scripts/test-issue64-product-export.sh', 'PY_CHK_INV'),
            ('scripts/test-issue64-math.sh', 'PY_FREEZE_DIST'),
        ):
            code = _extract_heredoc(ROOT / script_rel, tag)
            self.assertIn('onerror=_raise_walk_error', code, f'{script_rel}:{tag} must pass onerror to os.walk')

        # Execute tree_inventory from PY_FREEZE_INV under mocked scandir failure
        code = _extract_heredoc(ROOT / 'scripts/test-issue64-product-export.sh', 'PY_FREEZE_INV')
        m_fn = re.search(r'(def tree_inventory\(.*?\n    return inv)', code, re.S)
        self.assertIsNotNone(m_fn)
        ns = {'Path': Path, 'os': os, 'hashlib': hashlib}
        exec('from __future__ import annotations\n' + m_fn.group(1), ns)
        tree_inv = ns['tree_inventory']
        with tempfile.TemporaryDirectory(prefix='flux-b29-11-pe-') as d:
            root = Path(d) / 'app'
            (root / 'nested').mkdir(parents=True)
            (root / 'nested/f.txt').write_text('x', encoding='utf-8')
            with mock.patch('os.scandir', side_effect=PermissionError('denied')):
                with self.assertRaises(PermissionError):
                    tree_inv(root)

    # MARK: - B29-12 & B29-27: Escaped reference labels & nested heading stacks in render-release-notes.cjs
    def test_b29_12_and_27_release_notes_escaped_refs_and_nested_headings(self):
        node_script = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const mod = require({str(ROOT / 'scripts/render-release-notes.cjs')!r});

            // B29-12: Escaped reference label [user\\]id] defined after next heading must survive extraction AND parity!
            const changelogEsc = [
              '# Changelog',
              '',
              '## [Unreleased]',
              '',
              '- Fix by [@a][user\\\\]id]',
              '',
              '## [1.0.0] - 2026-01-01',
              '',
              '- Older item',
              '',
              '[user\\\\]id]: https://github.com/a',
              '',
            ].join('\\n');
            const bumped = mod.extractUnreleasedAndBump(changelogEsc, '1.1.0', '2026-12-25');
            const parity = mod.verifyReleaseNotesParity(bumped.notesMarkdown, bumped.updatedChangelog, '1.1.0');
            assert.deepEqual(parity.links, [{{ text: '@a', href: 'https://github.com/a' }}]);
            assert.ok(parity.sparkleHtml.includes('href="https://github.com/a"'));

            // Negative control: verifyReleaseNotesParity MUST fail if notesMarkdown lost the link even if empty!
            assert.throws(
              () => mod.verifyReleaseNotesParity('- Fix by [@a][user\\\\]id]', bumped.updatedChangelog, '1.1.0'),
              /diverged|lost/i
            );

            // B29-27: Nested headings keep ancestor category and discard empty sibling/descendant headings!
            const changelogNested = [
              '# Changelog',
              '',
              '## [1.2.0] - 2026-12-25',
              '',
              '### Internal',
              '',
              '- Architecture: hidden internal note',
              '',
              '### Fixed',
              '',
              '#### Internal Only',
              '',
              '- Test: hidden test note',
              '',
              '#### UI',
              '',
              '- Visible UI fix',
              '',
              '### Empty Trailing',
              '',
            ].join('\\n');
            const extracted = mod.extractReleaseNotes(changelogNested, '1.2.0');
            assert.equal(extracted.markdown, '### Fixed\\n\\n#### UI\\n\\n- Visible UI fix');
        """)
        r = subprocess.run(['node', '-e', node_script], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f'B29-12/B29-27 failed: {r.stdout}\n{r.stderr}')

    # MARK: - B29-15 & R62 T-F09: check-links.sh rejects regular files accessed as directories via /. and /%2e in BOTH explicit-file and tracked modes
    def test_b29_15_check_links_rejects_dot_directory_on_regular_file(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-15-') as d:
            repo = Path(d) / 'repo'
            _init_git_repo(repo, {
                'Makefile': 'all:\n\t@true\n',
                'scripts/helper.sh': '#!/bin/bash\n',
                'good.md': '[dir](scripts/.) [rootdir](/scripts/%2e)\n',
            })
            shutil.copy2(ROOT / 'scripts/check-links.sh', repo / 'scripts/check-links.sh')
            (repo / 'web-renderer').mkdir(parents=True, exist_ok=True)
            (repo / 'web-renderer/node_modules').symlink_to(ROOT / 'web-renderer/node_modules')

            bad_cases = {
                'bad1.md': '[doc](/Makefile/.)\n',
                'bad2.md': '[doc](/Makefile/%2e)\n',
                'bad3.md': '[doc](Makefile/.)\n',
            }
            for fname, body in bad_cases.items():
                (repo / fname).write_text(body, encoding='utf-8')

            # 1. Explicit-file mode matrix
            r_good = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/check-links.sh'), 'good.md'],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_good.returncode, 0, f'explicit good.md must pass: {r_good.stderr}')
            for bad in bad_cases:
                r_bad = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/check-links.sh'), bad],
                    cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_bad.returncode, 0, f'B29-15 explicit: {bad} must fail')
                self.assertIn('NOT A DIRECTORY', r_bad.stderr)
                self.assertIn(bad, r_bad.stderr)

            # 2. Tracked mode (NO positional file args!): untracked bad*.md files are ignored so
            # repo passes initially; adding each bad file into git index makes tracked mode reject it!
            r_tracked_ok = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/check-links.sh')],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_tracked_ok.returncode, 0, f'T-F09 tracked mode with only untracked bad files must pass: {r_tracked_ok.stderr}')
            for bad in bad_cases:
                subprocess.run(['git', 'add', bad], cwd=repo, env=clean_git_env(), check=True, capture_output=True, text=True)
                try:
                    r_tracked_bad = subprocess.run(
                        ['/bin/bash', str(repo / 'scripts/check-links.sh')],
                        cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r_tracked_bad.returncode, 0, f'T-F09 tracked mode: {bad} must fail')
                    self.assertIn('NOT A DIRECTORY', r_tracked_bad.stderr)
                    self.assertIn(bad, r_tracked_bad.stderr)
                finally:
                    subprocess.run(['git', 'rm', '--cached', '-q', bad], cwd=repo, env=clean_git_env(), check=True, capture_output=True, text=True)

    # MARK: - B29-16 & B29-17: asset-closure.py rejects &nbsp; URLs and rawtext <textarea>/<title> tags on Py 3.9 & 3.14
    def test_b29_16_and_17_asset_closure_nbsp_and_rawtext_py39(self):
        ac_path = ROOT / 'scripts/issue64/asset-closure.py'
        with tempfile.TemporaryDirectory(prefix='flux-b29-16-17-') as d:
            tmp = Path(d)
            bundle = tmp / 'dist'
            (bundle / '.vite').mkdir(parents=True)
            (bundle / 'assets').mkdir(parents=True)
            (bundle / 'assets/compat.js').write_text('export const ok=1;\n', encoding='utf-8')
            (bundle / 'assets/app.js').write_text('import "./compat.js";\n', encoding='utf-8')
            (bundle / 'assets/app.css').write_text('body{}\n', encoding='utf-8')
            (bundle / '.vite/manifest.json').write_text(json.dumps({
                'index.html': {
                    'file': 'assets/app.js',
                    'css': ['assets/app.css'],
                    'imports': ['_renderer-compat.js'],
                },
                '_renderer-compat.js': {
                    'file': 'assets/compat.js',
                },
            }), encoding='utf-8')

            bad_htmls = [
                ('entity-nbsp-script', '<script type="module" src="&nbsp;assets/app.js"></script><link rel="stylesheet" href="assets/app.css">'),
                ('literal-nbsp-script', '<script type="module" src="\u00a0assets/app.js"></script><link rel="stylesheet" href="assets/app.css">'),
                ('entity-nbsp-css', '<script type="module" src="assets/app.js"></script><link rel="stylesheet" href="&nbsp;assets/app.css">'),
                ('textarea-script', '<textarea><script type="module" src="assets/app.js"></script></textarea><link rel="stylesheet" href="assets/app.css">'),
                ('textarea-selfclose-script', '<textarea/><script type="module" src="assets/app.js"></script></textarea><link rel="stylesheet" href="assets/app.css">'),
                ('title-css', '<title><link rel="stylesheet" href="assets/app.css"></title><script type="module" src="assets/app.js"></script>'),
            ]
            interpreters = ['/usr/bin/python3']
            if Path(sys.executable).resolve() != Path('/usr/bin/python3').resolve():
                interpreters.append(sys.executable)
            for interp in interpreters:
                for label, html_body in bad_htmls:
                    (bundle / 'index.html').write_text(f'<!doctype html><html><head>{html_body}</head><body></body></html>\n', encoding='utf-8')
                    r = subprocess.run(
                        [interp, '-c', textwrap.dedent(f"""\
                            import importlib.util, sys
                            from pathlib import Path
                            spec = importlib.util.spec_from_file_location('ac', {str(ac_path)!r})
                            mod = importlib.util.module_from_spec(spec)
                            spec.loader.exec_module(mod)
                            try:
                                mod.verify_bundle(Path({str(bundle)!r}), Path({str(ROOT / 'web-renderer')!r}))
                            except ValueError as exc:
                                print('REJECTED:', exc)
                                sys.exit(0)
                            sys.exit(9)
                        """)],
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertEqual(r.returncode, 0, f'{interp} {label} MUST be rejected: {r.stdout} {r.stderr}')

    # MARK: - B29-18: diagnose-quicklook-session.sh --summarize sanitizes streamExit & baselineState
    def test_b29_18_diagnose_quicklook_session_sanitizes_malformed_status_strings(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-18-') as d:
            tmp = Path(d)
            events = tmp / 'events.jsonl'
            events.write_text('[]\n', encoding='utf-8')
            cfg = tmp / 'config.json'
            cfg.write_text(json.dumps({
                'expectedExecutable': '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview',
                'version': '1.0.0',
                'build': '1',
                'selfToken': 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA',
                'finderToken': 'BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB',
                'observed': 'rendered',
                'stream': 'completed',
                'selfTest': 'rendered',
                'baselineState': '/Users/test/Notes.md',
                'streamExit': '/Users/test/MyDoc.md',
                'streamQuiesced': 'yes',
            }), encoding='utf-8')
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(events), str(cfg)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn('/Users/test/', r.stdout, 'B29-18: summary must never echo raw private paths')
            out = json.loads(r.stdout)
            self.assertEqual(out['capture']['streamExit'], 'invalid')
            self.assertEqual(out['baseline']['status'], 'unknown')
            self.assertEqual(out['capture']['baselineRead'], 'skipped-unknown')

    # MARK: - B29-20, B29-21, B29-22: Issue 64 JS probes & verify-math-resource-http.py
    def test_b29_20_21_22_issue64_probes_and_http_validator(self):
        # B29-20: Disjoint nested horizontal clipping ancestors (0..100 and 200..300 over 0..300) MUST fail!
        geom_js = (ROOT / 'scripts/issue64/math-reference-geometry.js').read_text(encoding='utf-8')
        node_b29_20 = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
            const runProbe = new AsyncFunction('window', 'document', 'getComputedStyle', 'innerHeight', 'innerWidth', 'performance', {json.dumps(geom_js)});
            async function runWithClips(clipRects) {{
              let clicked = false;
              const outer = {{
                parentElement: null,
                _overflowX: 'hidden',
                getBoundingClientRect: () => clipRects[1],
              }};
              const inner = {{
                parentElement: outer,
                _overflowX: 'hidden',
                getBoundingClientRect: () => clipRects[0],
              }};
              const mathNode = {{ getAttribute: () => 'a^2+b^2=c^2', textContent: 'a2+b2=c2(1)' }};
              const target = {{ id: 'mjx-eqn:target', closest: () => eqContainer, contains: () => false }};
              const eqContainer = {{
                parentElement: inner,
                querySelector: (s) => s.includes('math') ? mathNode : null,
                closest: () => null,
                contains: (el) => el === target,
                getBoundingClientRect: () => ({{
                  top: clicked ? 100 : 1200, bottom: clicked ? 140 : 1240,
                  left: 0, right: 300, width: 300, height: 40,
                }}),
              }};
              const link = {{
                getAttribute: (k) => k === 'href' ? '#mjx-eqn:target' : null,
                contains: () => false,
                click: () => {{ clicked = true; }},
              }};
              const root = {{
                querySelector: (s) => s === 'a.math-reference-link' ? link : null,
                querySelectorAll: (s) => s === 'mjx-container' ? [eqContainer] : [],
              }};
              const doc = {{
                documentElement: {{}},
                body: root,
                getElementById: (id) => id === 'markdown-preview' ? root : null,
                querySelectorAll: (s) => s === '[id]' ? [target] : [],
              }};
              const win = {{ renderMarkdown: async () => {{ clicked = false; }} }};
              const gcs = (el) => ({{ display: 'block', overflowX: el._overflowX || 'visible', overflowY: 'visible', overflow: 'visible' }});
              return runProbe(win, doc, gcs, 900, 960, performance);
            }}
            (async () => {{
              await assert.rejects(
                () => runWithClips([
                  {{ left: 0, right: 100, top: 0, bottom: 900 }},
                  {{ left: 200, right: 300, top: 0, bottom: 900 }},
                ]),
                /clipped-horizontally-by-ancestor/
              );
              const ok = await runWithClips([
                {{ left: 0, right: 250, top: 0, bottom: 900 }},
                {{ left: 100, right: 300, top: 0, bottom: 900 }},
              ]);
              assert.equal(ok.cases.length, 3);
            }})();
        """)
        r20 = subprocess.run(['node', '-e', node_b29_20], capture_output=True, text=True, timeout=15)
        self.assertEqual(r20.returncode, 0, f'B29-20 failed: {r20.stdout}\n{r20.stderr}')

        # B29-21: Empty second document `$y=2$` MUST fail both math-resource-boundary.js AND verify-math-resource-http.py!
        mrb_js = (ROOT / 'scripts/issue64/math-resource-boundary.js').read_text(encoding='utf-8')
        node_b29_21 = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
            const runProbe = new AsyncFunction('source', 'window', 'document', {json.dumps(mrb_js)});
            async function runBoundary(renderRecoveryFormula) {{
              let state = null;
              const win = {{
                setFeedbackGeneration: () => {{}},
                renderMarkdown: async (md) => {{ state = md; }},
                waitForExportReady: async () => {{
                  if (state && state.includes('<math')) throw new Error('blocked');
                }},
              }};
              const makeFormula = (tex) => ({{
                querySelector: (s) => s.includes('math') ? {{ getAttribute: () => tex, textContent: tex }} : null,
                getAttribute: () => tex,
                textContent: tex,
                compareDocumentPosition: () => 4,
              }});
              const root = {{
                querySelectorAll: (sel) => {{
                  if (state === '$y=2$') {{
                    if (sel === 'mjx-container') return renderRecoveryFormula ? [makeFormula('y=2')] : [];
                    return [];
                  }}
                  if (sel === '.math-error') return [{{ compareDocumentPosition: () => 4 }}];
                  if (sel === 'mjx-container') return [makeFormula('x=1')];
                  return [];
                }},
                querySelector: (sel) => {{
                  if (state === '$y=2$') return null;
                  if (sel === 'h1, h2, h3') return {{ textContent: 'After', compareDocumentPosition: () => 4 }};
                  if (sel === '.math-resource-unsupported') return {{
                    getAttribute: (k) => k === 'data-math-failure' ? 'unsupported-resource' : null,
                    textContent: state.split('\\n\\n')[0],
                  }};
                  if (sel.includes('data-feedback-action')) return {{ getAttribute: () => 'dialog' }};
                  return null;
                }},
              }};
              const doc = {{
                body: root,
                getElementById: () => root,
                querySelector: (sel) => sel === '.math-error' ? (state === '$y=2$' ? null : {{}}) : null,
              }};
              return runProbe(JSON.stringify({{ mathResourceURL: 'http://127.0.0.1:9/g.svg' }}), win, doc);
            }}
            (async () => {{
              await assert.rejects(() => runBoundary(false), /Recovery document did not render/);
              const ok = await runBoundary(true);
              assert.equal(ok.recovered, true);
              assert.equal(ok.recoveryFormulaRendered, true);
              assert.equal(ok.recoveryFormulaText, 'y=2');
            }})();
        """)
        r21 = subprocess.run(['node', '-e', node_b29_21], capture_output=True, text=True, timeout=15)
        self.assertEqual(r21.returncode, 0, f'B29-21 JS probe failed: {r21.stdout}\n{r21.stderr}')

        vmod = _load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'vmrh_mod')
        ctrl_json = json.dumps({'loaded': True})
        res_url = 'http://127.0.0.1:9/g.svg'
        good_cases = [
            {
                'caseId': cid,
                'sourcePreserved': True,
                'observedSource': vmod.expected_math_case_source(cid, res_url),
                'followingFormulaRendered': True,
                'exportRejected': True,
                'feedbackTriggerPresent': True,
            }
            for cid in ('mglyph', 'svg-image', 'html-image')
        ]
        with self.assertRaises(ValueError):
            vmod.validate_probe_outputs(ctrl_json, json.dumps({'cases': good_cases, 'recovered': True}), resource_url=res_url)
        _, ok_obj = vmod.validate_probe_outputs(
            ctrl_json,
            json.dumps({'cases': good_cases, 'recovered': True, 'recoveryFormulaRendered': True, 'recoveryFormulaText': 'y=2'}),
            resource_url=res_url,
        )
        self.assertTrue(ok_obj['recoveryFormulaRendered'])

        # B29-22: 12 formulas where formula 2 has 0 assistive MathML and formula 3 has 2 assistive MathML trees MUST fail BOTH probes!
        prod_js = (ROOT / 'scripts/issue64/production-corpus.js').read_text(encoding='utf-8')
        off_js = (ROOT / 'scripts/issue64/offline-export.js').read_text(encoding='utf-8')
        node_b29_22 = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
            const runOffline = new AsyncFunction('document', {json.dumps(off_js)});
            function makeOfflineDoc(brokenSplit) {{
              const target = {{ id: 'eq1', closest: () => containers[0] }};
              const containers = Array.from({{ length: 12 }}, (_, idx) => {{
                const count = brokenSplit ? (idx === 1 ? 0 : idx === 2 ? 2 : 1) : 1;
                const math = {{
                  getAttribute: (k) => k === 'display' ? (idx === 0 ? 'block' : null) : (idx === 0 ? 'a^2+b^2=c^2' : 'x'),
                  textContent: idx === 0 ? 'a2+b2=c2(1)' : 'x',
                }};
                const maths = Array.from({{ length: count }}, () => math);
                return {{
                  getAttribute: (k) => k === 'display' ? (idx === 0 ? 'true' : null) : null,
                  querySelector: (s) => s === 'svg' ? {{ getBoundingClientRect: () => ({{ width: 10, height: 10 }}) }} : (s.includes('math') ? (maths[0] || null) : null),
                  querySelectorAll: (s) => s.includes('math') ? maths : [],
                  closest: () => null,
                  contains: (el) => idx === 0 && el === target,
                }};
              }});
              const link = {{ getAttribute: () => '#eq1', contains: () => false, closest: () => null }};
              const root = {{
                getBoundingClientRect: () => ({{}}),
                querySelectorAll: (s) => {{
                  if (s === 'mjx-container') return containers;
                  if (s === 'mjx-assistive-mml math') return containers.flatMap(c => c.querySelectorAll(s));
                  if (s === 'a[href^="#"]') return [link];
                  return [];
                }},
              }};
              return {{
                fonts: {{ ready: Promise.resolve() }},
                scripts: [],
                querySelector: (s) => s === '.markdown-body' ? root : null,
                querySelectorAll: (s) => s === '[id]' ? [target] : [],
              }};
            }}
            (async () => {{
              await assert.rejects(() => runOffline(makeOfflineDoc(true)), /Offline mathematics\\/semantics missing/);
              const res = await runOffline(makeOfflineDoc(false));
              assert.equal(res.formulas, 12);
            }})();
        """)
        r22 = subprocess.run(['node', '-e', node_b29_22], capture_output=True, text=True, timeout=15)
        self.assertEqual(r22.returncode, 0, f'B29-22 offline-export check failed: {r22.stdout}\n{r22.stderr}')
        self.assertIn("node.querySelectorAll('mjx-assistive-mml math').length===1", prod_js)

    # MARK: - B29-23: separate-call-probe.swift emits PROBE_WEB_CONTENT_PID & compiles cleanly
    def test_b29_23_separate_call_probe_emits_web_content_pid_and_compiles(self):
        probe_src = (ROOT / 'scripts/research/issue64-math/separate-call-probe.swift').read_text(encoding='utf-8')
        self.assertIn('FLUX_MATH_PROBE_REPORT_PROCESS', probe_src)
        self.assertIn('PROBE_WEB_CONTENT_PID \\(pid.int32Value)', probe_src)
        self.assertIn('replacingOccurrences(of: "\\n", with: "\\\\n")', probe_src)

        # Verify emitted format matches process_identity.py parser and compiles cleanly with swiftc!
        pid_mod = _load_py_module(ROOT / 'scripts/research/issue64-math/process_identity.py', 'pid_mod_r29')
        self.assertEqual(pid_mod.web_content_pid('PROBE_WEB_CONTENT_PID 43210\n'), 43210)
        self.assertIsNone(pid_mod.web_content_pid('JS: PROBE_WEB_CONTENT_PID 43210\\n\n'))

        with tempfile.TemporaryDirectory(prefix='flux-b29-23-') as d:
            bin_out = Path(d) / 'separate-call-probe'
            r = subprocess.run(
                [
                    'swiftc',
                    '-parse-as-library',
                    str(ROOT / 'Sources/Shared/RendererBundleSchemeHandler.swift'),
                    str(ROOT / 'Tests/Support/TestWindowPolicy.swift'),
                    str(ROOT / 'scripts/research/issue64-math/separate-call-probe.swift'),
                    '-o', str(bin_out),
                ],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, f'B29-23: separate-call-probe.swift failed to compile: {r.stderr}')

    # MARK: - B29-26: diagnose-quicklook.sh matches exact extension boundaries and +/- with/without spaces
    def test_b29_26_diagnose_quicklook_pluginkit_boundary_parsing(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-26-') as d:
            app = _make_disposable_app(Path(d) / 'FluxMarkdown.app', version='1.0.0', build='1')
            mock_pk = '\n'.join([
                '+com.xykong.Markdown.QuickLook(1.0) /Apps/A/MarkdownPreview.appex',
                '+ com.xykong.Markdown.QuickLook /Apps/B/MarkdownPreview.appex',
                '-com.xykong.Markdown.QuickLook(1.0) /Apps/C/MarkdownPreview.appex',
                '+ org.other.com.xykong.Markdown.QuickLook(1.0) /Apps/Other.appex',
                '+ com.xykong.Markdown.QuickLookExtra(1.0) /Apps/Extra.appex',
            ])
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook.sh'), '--app', str(app)],
                env=clean_git_env(
                    FLUX_DIAG_MOCK_MODE='1',
                    FLUX_DIAG_MOCK_PLUGINKIT_OUT=mock_pk,
                    FLUX_DIAG_MOCK_PLUGINKIT_RC='0',
                    FLUX_DIAG_MOCK_DISPLAY_ORDER='()',
                ),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            kv = dict(line.split('=', 1) for line in r.stdout.splitlines() if '=' in line)
            self.assertEqual(kv.get('extension_registrations'), '3')
            self.assertEqual(kv.get('extension_enabled_registrations'), '2')
            self.assertEqual(kv.get('extension_disabled_registrations'), '1')

    # MARK: - B29-28: test-update-from-old-version.sh validates timeouts BEFORE mktemp (zero temp leaks)
    def test_b29_28_old_version_smoke_invalid_timeout_leaks_no_work_dir(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-28-tmp-') as isolated_tmp:
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '1.15.200'],
                env=clean_git_env(TMPDIR=isolated_tmp, FLUX_OLD_VERSION_CONNECT_TIMEOUT='abc'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0)
            leaked = list(Path(isolated_tmp).glob('flux-old-version-test.*'))
            self.assertEqual(leaked, [], f'B29-28: invalid timeout must not leak work dirs: {leaked!r}')

    # MARK: - B29-29: Zero-padded decimal build numbers (08, 010) work in both update fixture scripts
    def test_b29_29_zero_padded_decimal_builds_in_update_fixture_scripts(self):
        with tempfile.TemporaryDirectory(prefix='flux-b29-29-') as d:
            tmp = Path(d)
            for build_str, expected_prev in (('08', '7'), ('010', '9')):
                src_app = _make_disposable_app(tmp / f'Src-{build_str}/FluxMarkdown.app', version=f'1.0.{build_str}', build=build_str)
                iso_tmp = tmp / f'tmp-{build_str}'
                iso_tmp.mkdir()
                r_simple = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(src_app)],
                    env=clean_git_env(TMPDIR=str(iso_tmp)),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r_simple.returncode, 0, f'B29-29 test-update-simple.sh failed for {build_str}: {r_simple.stdout}\n{r_simple.stderr}')
                created_apps = list(iso_tmp.glob('flux-simple-update-test.*/FluxMarkdown-check-only.app'))
                self.assertEqual(len(created_apps), 1)
                copied_plist = plistlib.loads((created_apps[0] / 'Contents/Info.plist').read_bytes())
                self.assertEqual(copied_plist['CFBundleVersion'], expected_prev)
                self.assertEqual(copied_plist['CFBundleShortVersionString'], f'0.0.{expected_prev}')

            # Verify test-update-locally.sh decimal conversion directly on 08 and 010!
            loc_src = (ROOT / 'scripts/test-update-locally.sh').read_text(encoding='utf-8')
            self.assertIn('ORIG_BUILD_DEC=$((10#$ORIG_BUILD))', loc_src)
            r_arith = subprocess.run(
                ['/bin/bash', '-c', 'for ORIG_BUILD in 08 010; do ORIG_BUILD_DEC=$((10#$ORIG_BUILD)); OLD_BUILD=$((ORIG_BUILD_DEC > 1 ? ORIG_BUILD_DEC - 1 : 0)); echo "$ORIG_BUILD:$OLD_BUILD"; done'],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(r_arith.stdout.splitlines(), ['08:7', '010:9'])

    # MARK: - B29-30: macports/Portfile advertises MathJax math (not legacy KaTeX math)
    def test_b29_30_portfile_advertises_mathjax_not_katex(self):
        pf = (ROOT / 'macports/Portfile').read_text(encoding='utf-8')
        self.assertIn('MathJax math', pf)
        self.assertNotIn('KaTeX', pf)


if __name__ == '__main__':
    unittest.main()
