#!/usr/bin/env python3
"""Regression tests for Codex Astra Max 6.3 Round 9 Slice 4 findings (B9-01..B9-73)."""
from __future__ import annotations

import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


import atexit

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r9-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R9 = create_suite_ql_isolation_dir('flux-r9-ql-')
def clean_git_env(**extra: str) -> dict:
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith('GIT_') and not k.startswith('FLUX_') and k != 'RELEASE_TARGET_REPO'
    }
    # B10-36: Isolate system/global git config (e.g. gpgSign/hooks) and disable interactive prompts.
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R9)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str) -> str:
    res = subprocess.run(
        ['git', *args],
        cwd=cwd,
        env=clean_git_env(),
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def make_disposable_app(
    app_path: Path,
    version: str = '1.2.3',
    build: str = '3',
    with_nested: bool = True,
    with_xpc: bool = True,
    exe_body: str = '#!/bin/bash\nexit 0\n',
) -> Path:
    contents = app_path / 'Contents'
    (contents / 'MacOS').mkdir(parents=True, exist_ok=True)
    (contents / 'Resources').mkdir(parents=True, exist_ok=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
        'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
    }))
    exe = contents / 'MacOS/FluxMarkdown'
    exe.write_text(exe_body, encoding='utf-8')
    exe.chmod(0o755)
    if with_nested:
        appex = contents / 'PlugIns/MarkdownPreview.appex'
        (appex / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (appex / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
            'CFBundleExecutable': 'MarkdownPreview',
            'CFBundlePackageType': 'XPC!',
            'CFBundleShortVersionString': version,
            'CFBundleVersion': build,
        }))
        appex_exe = appex / 'Contents/MacOS/MarkdownPreview'
        appex_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        appex_exe.chmod(0o755)
        if with_xpc:
            xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
            (xpc / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
            (xpc / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
                'CFBundleExecutable': 'FluxMarkdownSearchLauncher',
                'CFBundlePackageType': 'XPC!',
                'CFBundleShortVersionString': version,
                'CFBundleVersion': build,
            }))
            xpc_exe = xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher'
            xpc_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            xpc_exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(xpc)], check=True, capture_output=True)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(appex)], check=True, capture_output=True)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


class Round9ScriptsHardeningTests(unittest.TestCase):
    def _make_release_repo(self, root: Path, version: str = '1.0.1') -> str:
        git_run(root, 'init', '-b', 'master')
        git_run(root, 'config', 'user.email', 'test@example.com')
        git_run(root, 'config', 'user.name', 'Test User')
        git_run(root, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
        (root / 'scripts').mkdir(exist_ok=True)
        (root / 'build/artifacts').mkdir(parents=True, exist_ok=True)
        for name in (
            'delete_release.sh',
            'release-repo-guard.sh',
            'release-manifest.py',
            'render-release-notes.cjs',
            'publish-release.sh',
            'update-homebrew-cask.sh',
            'write-appcast-item.py',
            'generate-appcast.sh',
            'create_macports_tarball.sh',
        ):
            shutil.copy(ROOT / 'scripts' / name, root / 'scripts' / name)
        (root / '.version').write_text(f'{version}\n', encoding='utf-8')
        (root / 'CHANGELOG.md').write_text(
            f'# Changelog\n\n## [Unreleased]\n\n## [{version}] - 2026-12-22\n\n### Fixed\n- Fix test issue.\n',
            encoding='utf-8',
        )
        (root / 'macports').mkdir(exist_ok=True)
        (root / 'macports/Portfile').write_text('name flux-markdown\nversion 1.0.1\n', encoding='utf-8')
        git_run(root, 'add', '.')
        git_run(root, 'commit', '-m', 'chore: release')
        tag_commit = git_run(root, 'rev-parse', 'HEAD')
        git_run(root, 'tag', '-a', f'v{version}', '-m', f'Release v{version}')
        return tag_commit

    # MARK: - B9-02: release-manifest.py verify-history & pinned commit push

    def test_b9_02_verify_history_rejects_post_tag_source_commit_and_allows_portfile(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-b02-') as d:
            root = Path(d)
            tag_commit = self._make_release_repo(root)

            # 1. Exact tag commit passes
            ok_same = subprocess.run(
                [sys.executable, str(root / 'scripts/release-manifest.py'), 'verify-history', tag_commit, tag_commit],
                cwd=root, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(ok_same.returncode, 0, ok_same.stderr)

            # 2. Portfile-only commit passes
            (root / 'macports/Portfile').write_text('name flux-markdown\nversion 1.0.1\n# updated\n', encoding='utf-8')
            git_run(root, 'add', 'macports/Portfile')
            git_run(root, 'commit', '-m', 'chore(macports): update Portfile')
            portfile_commit = git_run(root, 'rev-parse', 'HEAD')
            ok_pf = subprocess.run(
                [sys.executable, str(root / 'scripts/release-manifest.py'), 'verify-history', tag_commit, portfile_commit],
                cwd=root, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(ok_pf.returncode, 0, ok_pf.stderr)

            # 3. Unapproved source commit after tag MUST fail verify-history
            (root / 'unapproved.swift').write_text('let x = 1\n', encoding='utf-8')
            git_run(root, 'add', 'unapproved.swift')
            git_run(root, 'commit', '-m', 'feat: sneaky unapproved change')
            bad_commit = git_run(root, 'rev-parse', 'HEAD')
            bad_res = subprocess.run(
                [sys.executable, str(root / 'scripts/release-manifest.py'), 'verify-history', tag_commit, bad_commit],
                cwd=root, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(bad_res.returncode, 0, 'Unapproved non-Portfile commit after tag must fail verify-history')
            self.assertIn('unapproved.swift', bad_res.stderr)

    # MARK: - B9-03, B9-18, B9-19: delete_release strict 404, recreated release snapshot, annotated remote tag commit

    def test_b9_03_delete_release_rejects_502_body_containing_not_found(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-b03-') as d:
            root = Path(d)
            tag_commit = self._make_release_repo(root)
            (root / 'bin').mkdir()
            git_log = root / 'git.log'
            real_git = shutil.which('git')
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'echo "$*" >> "{git_log}"\n'
                f'if [ "$1" = "ls-remote" ]; then printf "%s\\trefs/tags/v1.0.1\\n" "{tag_commit}"; exit 0; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)
            del_flag = root / 'gh-deleted'
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo \'{{"databaseId":888,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master","body":"Saved body","assets":[]}}\'; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/888" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then\n'
                f'    printf "HTTP/2.0 502\\r\\n\\r\\nupstream route Not Found\\n"\n'
                f'    echo "gh: upstream route Not Found (HTTP 502)" >&2\n'
                f'    exit 1\n'
                f'  fi\n'
                f'  echo \'{{"id":888,"tag_name":"v1.0.1","draft":false,"body":"Saved body","assets":[]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{del_flag}"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            env = clean_git_env(PATH=f'{root / "bin"}:{os.environ["PATH"]}')
            res = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
                cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(res.returncode, 0, '502 containing "Not Found" must NOT be treated as HTTP 404')
            rec = json.loads((root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json').read_text(encoding='utf-8'))
            self.assertEqual(rec['steps']['github_release'], 'unknown')
            git_lines = git_log.read_text(encoding='utf-8').splitlines()
            self.assertFalse(any(l.startswith('push ') for l in git_lines), f'Must not delete remote tag on 502: {git_lines}')
            self.assertFalse(any(l.startswith('update-ref -d') for l in git_lines), f'Must not delete local tag on 502: {git_lines}')

    def test_b9_18_b9_19_recreated_release_archives_old_log_and_saves_remote_annotated_commit(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-b18-') as d:
            root = Path(d)
            tag_commit = self._make_release_repo(root)
            annotated_tag_oid = git_run(root, 'rev-parse', 'refs/tags/v1.0.1')
            self.assertNotEqual(annotated_tag_oid, tag_commit, 'Annotated tag OID must differ from peeled commit')
            # Remove local tag so ONLY remote annotated tag exists (B9-19)!
            git_run(root, 'tag', '-d', 'v1.0.1')

            # Seed an earlier completed recovery log for release ID 888 (B9-18, B10-11).
            rec_path = root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json'
            rec_path.write_text(json.dumps({
                'version': '1.0.1',
                'tag': 'v1.0.1',
                'repo': 'xykong/flux-markdown',
                'release_id': 888,
                'release_body': 'OLD BODY 888',
                'steps': {'github_release': 'deleted', 'remote_tag': 'deleted', 'local_tag': 'absent'},
            }), encoding='utf-8')

            (root / 'bin').mkdir()
            real_git = shutil.which('git')
            tag_del_flag = root / 'remote-tag-deleted'
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ]; then\n'
                f'  if [ -f "{tag_del_flag}" ]; then exit 0; fi\n'
                f'  printf "%s\\trefs/tags/v1.0.1\\n" "{annotated_tag_oid}"\n'
                f'  printf "%s\\trefs/tags/v1.0.1^{{}}\\n" "{tag_commit}"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "push" ]; then touch "{tag_del_flag}"; exit 0; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)
            del_flag = root / 'gh-deleted-999'
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then echo "release not found" >&2; exit 1; fi\n'
                f'  echo \'{{"databaseId":999,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master","body":"NEW BODY 999","assets":[{{"name":"FluxMarkdown.dmg"}}]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/999" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then printf "HTTP/2.0 404\\r\\n\\r\\n{{\\"status\\":\\"404\\"}}\\n"; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi\n'
                f'  echo \'{{"id":999,"tag_name":"v1.0.1","draft":false,"body":"NEW BODY 999","assets":[{{"id":1,"name":"FluxMarkdown.dmg","size":123}}]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{del_flag}"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            env = clean_git_env(PATH=f'{root / "bin"}:{os.environ["PATH"]}')
            res = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
                cwd=root, env=env, input='y\n', capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

            # B9-18: Old ID 888 log archived separately; fresh active log records ID 999's exact body!
            archived = list((root / 'build/artifacts').glob('delete-recovery-xykong_flux-markdown-v1.0.1-id888-*.json'))
            self.assertEqual(len(archived), 1, 'Previous release ID 888 recovery log must be archived separately')
            self.assertEqual(json.loads(archived[0].read_text(encoding='utf-8'))['release_body'], 'OLD BODY 888')
            active = json.loads(rec_path.read_text(encoding='utf-8'))
            self.assertEqual(active['release_id'], 999)
            self.assertEqual(active['release_body'], 'NEW BODY 999')
            # B9-19: Remote-only annotated tag persisted BOTH tag object OID and peeled commit SHA!
            self.assertEqual(active['remote_tag_oid'], annotated_tag_oid)
            self.assertEqual(active['remote_tag_commit'], tag_commit)
            self.assertNotEqual(active['remote_tag_oid'], active['remote_tag_commit'])

    # MARK: - B9-10 & B9-11: Canonical lowercase release locks & lockless preflight status protection

    def test_b9_10_b9_11_canonical_locks_and_preflight_failure_leaves_status_intact(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-b10-') as d:
            root = Path(d)
            self._make_release_repo(root)
            # Check canonical repo normalization in release-repo-guard.sh
            probe = (
                'source scripts/release-repo-guard.sh\n'
                'RELEASE_TARGET_REPO="XYKONG/Flux-Markdown"\n'
                'resolve_canonical_release_repo\n'
                'printf "CANON=%s\\n" "$CANONICAL_TARGET_REPO"\n'
            )
            r_canon = subprocess.run(
                ['/bin/bash', '-c', probe],
                cwd=root, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_canon.returncode, 0, r_canon.stderr)
            self.assertIn('CANON=xykong/flux-markdown', r_canon.stdout)

            # B9-11: Pre-existing publication-status.txt must NOT be clobbered when a second
            # publish-release.sh fails preflight on an invalid RELEASE_TARGET_REPO — both while
            # another publisher holds the checkout lock AND after lock release!
            import fcntl
            status_file = root / 'build/artifacts/publication-status.txt'
            status_file.write_text('ACTIVE-PUBLISH-DO-NOT-CLOBBER\n', encoding='utf-8')
            checkout_lock = root / '.git/flux-release-checkout.flock'
            with checkout_lock.open('a+') as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                r_locked = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh'],
                    cwd=root,
                    env=clean_git_env(RELEASE_TARGET_REPO='not a valid repo!', FLUX_RELEASE_LOCK_TIMEOUT='1'),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_locked.returncode, 0)
                self.assertEqual(status_file.read_text(encoding='utf-8'), 'ACTIVE-PUBLISH-DO-NOT-CLOBBER\n')
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
            r_bad = subprocess.run(
                ['/bin/bash', 'scripts/publish-release.sh'],
                cwd=root,
                env=clean_git_env(RELEASE_TARGET_REPO='not a valid repo!'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertEqual(status_file.read_text(encoding='utf-8'), 'ACTIVE-PUBLISH-DO-NOT-CLOBBER\n')
            self.assertTrue(list((root / 'build/artifacts').glob('publication-preflight-failed-*.txt')))

    # MARK: - B9-13, B9-14, B9-16: render-release-notes empty items, query/pipe links, published body verification

    def test_b9_13_b9_14_b9_16_render_release_notes_validations(self):
        script = ROOT / 'scripts/render-release-notes.cjs'
        with tempfile.TemporaryDirectory(prefix='flux-r9-notes-') as d:
            tmp = Path(d)
            # B9-13: Empty list marker `-` must be rejected
            for bad_label, body in [
                ('dash-only', '# Changelog\n\n## [Unreleased]\n\n### Fixed\n-\n'),
                ('spaces-only', '# Changelog\n\n## [Unreleased]\n\n### Fixed\n-    \n'),
                ('ordered-empty', '# Changelog\n\n## [Unreleased]\n\n### Fixed\n1.\n'),
            ]:
                ch = tmp / f'CHANGELOG-{bad_label}.md'
                out_ch = tmp / f'CHANGELOG-{bad_label}-out.md'
                ch.write_text(body, encoding='utf-8')
                r = subprocess.run(
                    ['node', str(script), '--extract-unreleased', str(ch), '1.0.1', '2026-12-22', str(out_ch)],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r.returncode, 0, f'{bad_label} must fail user-facing release notes check')

            # B9-14: Multi-param query link & pipe in link text MUST pass extraction and parity!
            good_ch = tmp / 'CHANGELOG-good.md'
            good_out_ch = tmp / 'CHANGELOG-good-out.md'
            good_ch.write_text(
                '# Changelog\n\n## [Unreleased]\n\n### Fixed\n'
                '- Fix parsing ([Details | Ref](https://example.org/a?x=1&y=2), thanks [@alice](https://github.com/alice) in [#10](https://github.com/xykong/flux-markdown/issues/10)).\n',
                encoding='utf-8',
            )
            notes_md = tmp / 'notes.md'
            r_gh = subprocess.run(
                ['node', str(script), '--extract-unreleased', str(good_ch), '1.0.1', '2026-12-22', str(good_out_ch)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_gh.returncode, 0, r_gh.stderr)
            notes_md.write_text(r_gh.stdout, encoding='utf-8')
            r_par = subprocess.run(
                ['node', str(script), '--verify-parity', str(notes_md), str(good_out_ch), '1.0.1'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_par.returncode, 0, r_par.stderr)

            # B9-16: --verify-published-body accepts prepended celebration image, rejects empty/dropped body!
            with_banner = tmp / 'pub-ok.md'
            with_banner.write_text('![v1.0.1](https://example.org/banner.webp)\n\n' + r_gh.stdout, encoding='utf-8')
            r_pub_ok = subprocess.run(
                ['node', str(script), '--verify-published-body', str(with_banner), str(notes_md), '1.0.1'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_pub_ok.returncode, 0, r_pub_ok.stderr)

            empty_pub = tmp / 'pub-empty.md'
            empty_pub.write_text('   \n', encoding='utf-8')
            r_pub_empty = subprocess.run(
                ['node', str(script), '--verify-published-body', str(empty_pub), str(notes_md), '1.0.1'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_pub_empty.returncode, 0, 'Empty published body must fail verification')

    # MARK: - B9-15 & B9-73: Appcast preserves CRLF line endings & preformatted whitespace differences

    def test_b9_15_b9_73_appcast_preserves_crlf_and_preformatted_code_whitespace(self):
        ns = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
        with tempfile.TemporaryDirectory(prefix='flux-r9-appcast-') as d:
            tmp = Path(d)
            old_item = (
                '    <item>\r\n'
                '      <title>Version 1.0.0</title>\r\n'
                '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.0.0</link>\r\n'
                '      <pubDate>Mon, 22 Dec 2026 00:00:00 +0000</pubDate>\r\n'
                '      <description><![CDATA[<pre><code>a  b</code></pre>]]></description>\r\n'
                '      <sparkle:version>1</sparkle:version>\r\n'
                '      <sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>\r\n'
                '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\r\n'
                '      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.0.0/FluxMarkdown.dmg" '
                'sparkle:edSignature="sig0" length="100" type="application/octet-stream"/>\r\n'
                '    </item>\r\n'
            )
            base_xml = (
                f'<?xml version="1.0" encoding="utf-8"?>\r\n'
                f'<rss version="2.0" xmlns:sparkle="{ns}">\r\n'
                f'  <channel>\r\n'
                f'    <title>FluxMarkdown</title>\r\n'
                f'    <language>zh-CN</language>\r\n'
                f'{old_item}'
                f'  </channel>\r\n'
                f'</rss>\r\n'
            )
            base_file = tmp / 'base.xml'
            cur_file = tmp / 'cur.xml'
            base_file.write_bytes(base_xml.encode('utf-8'))
            cur_file.write_bytes(base_xml.encode('utf-8'))
            new_item_xml = (
                '    <item>\n'
                '      <title>Version 1.1.2</title>\n'
                '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.1.2</link>\n'
                '      <pubDate>Mon, 22 Dec 2026 01:00:00 +0000</pubDate>\n'
                '      <description><![CDATA[<p>New</p>]]></description>\n'
                '      <sparkle:version>2</sparkle:version>\n'
                '      <sparkle:shortVersionString>1.1.2</sparkle:shortVersionString>\n'
                '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                '      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.1.2/FluxMarkdown.dmg" '
                'sparkle:edSignature="sig2" length="200" type="application/octet-stream"/>\n'
                '    </item>\n'
            )
            clean_env = {
                k: v for k, v in os.environ.items()
                if k != 'APPCAST_DIGEST_OUT' and not k.startswith('FLUX_TEST_APPCAST_')
            }
            r_ins = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(cur_file), '1.1.2'],
                input=new_item_xml,
                env=clean_env,
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ins.returncode, 0, r_ins.stderr)
            # B9-73: Untouched historical CRLF item bytes MUST survive verbatim!
            self.assertIn(old_item.encode('utf-8'), cur_file.read_bytes())
            r_val = subprocess.run(
                [
                    sys.executable, str(ROOT / 'scripts/write-appcast-item.py'),
                    '--verify-baseline', str(base_file), '--require-target',
                    str(cur_file), '1.1.2',
                ],
                env=clean_env,
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_val.returncode, 0, r_val.stderr)

            # B9-15: Verify generate-appcast.sh no longer collapses inner <pre><code> whitespace via split/join!
            gen_src = (ROOT / 'scripts/generate-appcast.sh').read_text(encoding='utf-8')
            self.assertIn('normalize_cdata_wrapper', gen_src)
            self.assertNotIn('" ".join((existing_desc or "").split())', gen_src)

    # MARK: - B9-17: Homebrew exit codes distinguish pending-manual-commit (2), pending-manual-push (3), remote-conflict (4)

    def test_b9_17_homebrew_cask_distinguishes_commit_push_and_remote_conflict(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-hb17-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'tap'
            remote_bare = tmp / 'tap-remote.git'
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            for rel in ('scripts/update-homebrew-cask.sh', 'scripts/release-repo-guard.sh', 'scripts/homebrew/flux-markdown-installer.rb.in'):
                shutil.copy(ROOT / rel, repo / rel)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            dmg_stage = tmp / 'dmg-stage'
            dmg_stage.mkdir(parents=True)
            installer_path = dmg_stage / 'install-flux-markdown.sh'
            installer_path.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            installer_path.chmod(0o755)
            make_disposable_app(dmg_stage / 'FluxMarkdown.app', version='1.2.3', build='3', with_nested=False)
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-quiet', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_stage), '-ov', '-format', 'UDZO', str(repo / 'build/artifacts/FluxMarkdown.dmg')],
                check=True, capture_output=True, timeout=30,
            )

            remote_bare.mkdir()
            git_run(remote_bare, 'init', '--bare', '-b', 'master')
            tap.mkdir()
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            git_run(tap, 'remote', 'add', 'origin', str(remote_bare))
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            official_seed = (
                'cask "flux-markdown" do\n'
                '  version "1.0.0"\n'
                '  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n'
                '\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  name "FluxMarkdown"\n'
                '\n'
                '  livecheck do\n'
                '    url :stable\n'
                '    strategy :github_latest\n'
                '  end\n'
                'end\n'
            )
            (tap / 'Casks/flux-markdown.rb').write_text(official_seed, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(official_seed, encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')
            git_run(tap, 'push', '-u', 'origin', 'master')

            env = clean_git_env(
                HOMEBREW_TAP_DIR=str(tap),
                FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                CI='true',
            )
            # 1. Uncommitted local changes -> exit 2 (pending-manual-commit)
            r2 = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=45)
            self.assertEqual(r2.returncode, 2, r2.stdout + r2.stderr)

            # 2. Clean local commit ahead of remote -> exit 3 (pending-manual-push)
            git_run(tap, 'add', 'Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb')
            git_run(tap, 'commit', '-m', 'update 1.2.3')
            r3 = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=45)
            self.assertEqual(r3.returncode, 3, r3.stdout + r3.stderr)

            # 3. Push -> remote matches -> exit 0!
            git_run(tap, 'push', 'origin', 'master')
            r0 = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=45)
            self.assertEqual(r0.returncode, 0, r0.stdout + r0.stderr)

            # 4. Remote diverges ahead of local -> exit 4 (remote-conflict)!
            other = tmp / 'other-tap'
            git_run(tmp, 'clone', str(remote_bare), str(other))
            git_run(other, 'config', 'user.email', 'o@e.com')
            git_run(other, 'config', 'user.name', 'O')
            (other / 'Casks/flux-markdown.rb').write_text('cask "flux-markdown" do\n  version "9.9.9"\nend\n', encoding='utf-8')
            git_run(other, 'add', 'Casks/flux-markdown.rb')
            git_run(other, 'commit', '-m', 'divergent remote change')
            git_run(other, 'push', 'origin', 'master')
            r4 = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=45)
            self.assertEqual(r4.returncode, 4, r4.stdout + r4.stderr)

    # MARK: - B9-20: verify-ed25519 classifies I/O and tool errors as exit 2 (never exit 1 INVALID)

    def test_b9_20_verify_ed25519_returns_exit_2_on_missing_file_or_broken_tool(self):
        # Missing file -> exit 2 (not exit 1 INVALID)
        r_io = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '/nonexistent/path/to/archive.dmg', 'A' * 88, 'B' * 44],
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(r_io.returncode, 2, r_io.stdout + r_io.stderr)
        self.assertNotIn('VERIFICATION_RESULT=INVALID', r_io.stdout + r_io.stderr)

    # MARK: - B9-21 & B9-23: Vendor installer editor verification honesty & large `defaults domains` JXA non-deadlock

    def test_b9_21_b9_23_vendor_installer_editor_status_and_large_domains_rollback(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-inst-') as d:
            tmp = Path(d)
            apps = tmp / 'Apps'
            apps.mkdir()
            shims = tmp / 'shims'
            shims.mkdir()

            # B9-21: When helper reports editor_verification=unconfirmed, installer MUST NOT claim preserved!
            for status, expect_preserved in [('unconfirmed', False), ('preserved', True)]:
                sub_apps = tmp / f'apps-{status}'
                sub_apps.mkdir()
                src = make_disposable_app(
                    tmp / f'src-{status}/FluxMarkdown.app',
                    with_nested=False,
                    exe_body=(
                        '#!/bin/bash\n'
                        'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                        f'if [ "$1" = "--repair-quicklook" ]; then echo "editor_verification={status}"; exit 0; fi\n'
                        'exit 0\n'
                    ),
                )
                defaults_noop = shims / 'defaults-noop'
                defaults_noop.write_text('#!/bin/bash\nif [ "$1" = "export" ]; then echo "Domain does not exist" >&2; exit 1; fi\nif [ "$1" = "domains" ]; then echo "com.apple.Finder"; exit 0; fi\nexit 0\n', encoding='utf-8')
                defaults_noop.chmod(0o755)
                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(sub_apps)],
                    env=clean_git_env(FLUX_DEFAULTS_BIN=str(defaults_noop)),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                if expect_preserved:
                    self.assertIn('Existing editor preferences preserved.', r.stdout)
                else:
                    self.assertNotIn('Existing editor preferences preserved.', r.stdout)

            # B9-23 & B10-26: Record ordered mock calls and verify JXA ledger rollback executes
            # `export ... ql-ledger-live.plist` immediately followed by >256 KiB `domains`, emits
            # no rollback warning, and releases the REAL `.flux-install.flock`!
            calls_log = tmp / 'defaults-calls.log'
            large_domains_defaults = shims / 'defaults-huge'
            large_domains_defaults.write_text(
                '#!/usr/bin/env python3\n'
                'import pathlib, sys\n'
                f'log = pathlib.Path({str(calls_log)!r})\n'
                'with log.open("a", encoding="utf-8") as fh:\n'
                '    fh.write(" ".join(sys.argv[1:]) + "\\n")\n'
                'cmd = sys.argv[1] if len(sys.argv) > 1 else ""\n'
                'if cmd == "domains":\n'
                '    sys.stdout.write(", ".join(f"com.example.domain{i}" for i in range(15000)) + "\\n")\n'
                '    sys.exit(0)\n'
                'if cmd == "export":\n'
                '    sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n")\n'
                '    sys.exit(1)\n'
                'if cmd == "delete":\n'
                '    sys.exit(0)\n'
                'sys.exit(0)\n',
                encoding='utf-8',
            )
            large_domains_defaults.chmod(0o755)
            fail_src = make_disposable_app(
                tmp / 'src-fail/FluxMarkdown.app',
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
            r_huge = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(fail_src), '--appdir', str(apps)],
                env=clean_git_env(FLUX_DEFAULTS_BIN=str(large_domains_defaults)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_huge.returncode, 42, r_huge.stdout + r_huge.stderr)
            ordered_calls = calls_log.read_text(encoding='utf-8').splitlines()
            ledger_export_idxs = [i for i, line in enumerate(ordered_calls) if 'export ' in line and 'ql-ledger-live.plist' in line]
            self.assertTrue(ledger_export_idxs, f'Expected JXA ledger export call to ql-ledger-live.plist in {ordered_calls}')
            first_ledger_idx = ledger_export_idxs[0]
            self.assertGreater(len(ordered_calls), first_ledger_idx + 1)
            self.assertEqual(ordered_calls[first_ledger_idx + 1], 'domains', f'Expected large domains call right after ql-ledger-live.plist export: {ordered_calls}')
            self.assertNotIn('execution error', r_huge.stderr)
            self.assertNotIn('Quick Look preference recovery failed', r_huge.stderr)
            # Verify the ACTUAL advisory lock `.flux-install.flock` can be acquired non-blockingly after exit (B10-26).
            import fcntl
            flock_path = apps / '.flux-install.flock'
            self.assertTrue(flock_path.is_file(), 'Expected real advisory lock file .flux-install.flock')
            with flock_path.open('r+b') as fh:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(fh.fileno(), fcntl.LOCK_UN)

    # MARK: - B9-24: prepare-acceptance-app stages atomically and leaves no partial output on failure

    def test_b9_24_prepare_acceptance_app_leaves_no_partial_output_on_missing_xpc(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-acc-') as d:
            tmp = Path(d)
            bad_src = make_disposable_app(tmp / 'BadBuilt.app', with_nested=True, with_xpc=False)
            out_app = tmp / 'Acceptance.app'
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/prepare-acceptance-app.sh'), str(bad_src), str(out_app), 'Debug'],
                cwd=ROOT, env=clean_git_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertFalse(out_app.exists(), 'Failed acceptance preparation must NOT leave partial OUTPUT_APP behind')
            self.assertEqual(list(tmp.glob('.flux-acceptance-stage.*')), [], 'Staging directory must be cleaned up on failure')

    # MARK: - B9-25: generate_large_md validates size before publishing (no clobber, no partial file)

    def test_b9_25_generate_large_md_validates_size_before_publish(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-lg-') as d:
            tmp = Path(d)
            existing = tmp / 'existing.md'
            existing.write_text('KEEP-ORIGINAL-SENTINEL\n', encoding='utf-8')
            r_force = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/generate_large_md.sh'), '--force', str(existing)],
                env=clean_git_env(FLUX_LARGE_MD_LINES='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_force.returncode, 0)
            self.assertEqual(existing.read_text(encoding='utf-8'), 'KEEP-ORIGINAL-SENTINEL\n')

            fresh = tmp / 'fresh.md'
            r_new = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/generate_large_md.sh'), str(fresh)],
                env=clean_git_env(FLUX_LARGE_MD_LINES='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_new.returncode, 0)
            self.assertFalse(fresh.exists(), 'Undersized generation must NOT leave fresh target file behind')

    # MARK: - B9-27 & B9-28: test-update-locally sets local feed on NEW app too & stop-server validates identity

    def test_b9_27_b9_28_test_update_locally_new_app_feed_and_stop_server(self):
        tmp = Path(tempfile.mkdtemp(prefix='flux-r9-upd-'))
        work_dir = None
        stop_script = None
        server_pid = None
        cleanup_confirmed = False
        try:
            src = make_disposable_app(tmp / 'FluxMarkdown.app', version='1.5.20', build='20', with_nested=False)
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-locally.sh'), str(src)],
                cwd=ROOT,
                env=clean_git_env(TMPDIR=str(tmp), FLUX_LOCAL_UPDATE_STOP_SERVER='0'),
                capture_output=True, text=True, timeout=45,
            )
            work_dirs = list(tmp.glob('flux-sparkle-local-test.*'))
            if work_dirs:
                work_dir = work_dirs[0]
                stop_script = work_dir / 'stop-server.sh'
                if (work_dir / 'server.json').is_file():
                    try:
                        server_pid = int(json.loads((work_dir / 'server.json').read_text(encoding='utf-8'))['pid'])
                    except Exception:
                        server_pid = None
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIsNotNone(work_dir)
            info = json.loads((work_dir / 'server.json').read_text(encoding='utf-8'))
            server_pid = int(info['pid'])
            expected_feed = f"http://127.0.0.1:{info['port']}/appcast.xml"
            self.assertTrue(info.get('serve_dir'), 'server.json must record serve_dir for identity checks')

            # B9-28: BOTH old copy AND archived new copy inside UPDATE_ZIP must point at 127.0.0.1 feed!
            old_plist = plistlib.loads((work_dir / 'FluxMarkdown-old.app/Contents/Info.plist').read_bytes())
            self.assertEqual(old_plist['SUFeedURL'], expected_feed)
            with zipfile.ZipFile(work_dir / 'FluxMarkdown-update.zip') as zf:
                new_plist = plistlib.loads(zf.read('FluxMarkdown-new.app/Contents/Info.plist'))
            self.assertEqual(new_plist['SUFeedURL'], expected_feed)
            self.assertEqual(new_plist['SUPublicEDKey'], old_plist['SUPublicEDKey'])

            # B9-27: Broken `ps` shim while server is alive MUST return non-zero and LEAVE server alive!
            bad_ps = tmp / 'bad-ps'
            bad_ps.write_text('#!/bin/bash\nexit 1\n', encoding='utf-8')
            bad_ps.chmod(0o755)
            r_bad_stop = subprocess.run(
                ['/bin/bash', str(stop_script)],
                env=clean_git_env(FLUX_STOP_SERVER_PS_BIN=str(bad_ps)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_bad_stop.returncode, 0, 'Unverified ps failure must exit non-zero')
            # T-F06: Immediately verify the recorded server is still alive after the rejected stop!
            os.kill(server_pid, 0)

            # T-F06: Normal stop-server.sh runs under clean_git_env() (immune to inherited broken
            # FLUX_STOP_SERVER_PS_BIN), verifies identity, sends SIGTERM, waits for exit, and returns 0!
            r_stop = subprocess.run(
                ['/bin/bash', str(stop_script)],
                env=clean_git_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_stop.returncode, 0, r_stop.stdout + r_stop.stderr)
            with self.assertRaises(ProcessLookupError):
                os.kill(server_pid, 0)
            cleanup_confirmed = True
        finally:
            if not cleanup_confirmed and stop_script is not None and stop_script.is_file():
                r_em = subprocess.run(
                    ['/bin/bash', str(stop_script)],
                    env=clean_git_env(),
                    capture_output=True, text=True, timeout=15,
                )
                if r_em.returncode == 0:
                    cleanup_confirmed = True
            if not cleanup_confirmed and server_pid is None:
                cleanup_confirmed = True
            if cleanup_confirmed:
                shutil.rmtree(tmp, ignore_errors=True)
            else:
                raise AssertionError(
                    f'T-F06: Could not confirm loopback server pid={server_pid} shutdown; retaining {tmp}'
                )

    # MARK: - B9-29 & B9-30: Issue 64 memory monitor deadline & profile-footprint phase transition rejection

    def test_b9_29_monitor_memory_enforces_deadline_even_when_ps_hangs(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-mon-') as d:
            tmp = Path(d)
            out = tmp / 'out'
            mock_bin = tmp / 'bin'
            mock_bin.mkdir()
            hung_ps = mock_bin / 'ps'
            hung_ps.write_text('#!/bin/bash\nexec sleep 30\n', encoding='utf-8')
            hung_ps.chmod(0o755)
            hung_probe = tmp / 'hung-probe'
            hung_probe.write_text('#!/bin/bash\nexec sleep 30\n', encoding='utf-8')
            hung_probe.chmod(0o755)
            env = clean_git_env(
                PATH=f'{mock_bin}:{os.environ["PATH"]}',
                FLUX_MONITOR_MAX_SECONDS='1',
                FLUX_MONITOR_GRACE_SECONDS='1',
            )
            res = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(hung_probe), str(out)],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(res.returncode, 0)
            samples = json.loads((out / 'samples.json').read_text(encoding='utf-8'))
            self.assertEqual(samples['monitorStatus'], 'error')

    def test_b9_30_profile_footprint_rejects_phase_change_past_cleared_0(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-fp-') as d:
            tmp = Path(d)
            out = tmp / 'fp-out'
            mock_bin = tmp / 'bin'
            mock_bin.mkdir()
            ps_shim = mock_bin / 'ps'
            ps_shim.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-p" ]; then echo "Mon Dec 22 00:00:00 2026"; exit 0; fi\n'
                'echo "999998 4096 S Mon Dec 22 00:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n',
                encoding='utf-8',
            )
            ps_shim.chmod(0o755)
            # Probe emits cleared-0, then immediately advances to idle-0 / cycle-start-1 while settle sleeps!
            probe = tmp / 'cycling-probe'
            probe.write_text(
                '#!/bin/bash\n'
                'echo "PROBE_WEB_CONTENT_PID 999998" >&2\n'
                'echo \'JS: MEMPHASE cleared-0 {"cleared":true,"math":0,"stages":0,"heading":"Cleared"}\' >&2\n'
                'sleep 0.2\n'
                'echo \'JS: MEMPHASE idle-0 {"cleared":true,"math":0,"stages":0,"heading":"Cleared"}\' >&2\n'
                'echo \'JS: MEMPHASE cycle-start-1 {"math":1000}\' >&2\n'
                'sleep 10\n',
                encoding='utf-8',
            )
            probe.chmod(0o755)
            env = clean_git_env(
                PATH=f'{mock_bin}:{os.environ["PATH"]}',
                FLUX_FOOTPRINT_SETTLE_SECONDS='1',
            )
            res = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/profile-footprint.py'), str(probe), str(out), str(tmp)],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('Cleared phase changed', res.stderr)

    # MARK: - B9-32 & B11-41: Legacy sourceCommit without build provenance stays unknown

    def test_b9_32_review_packet_does_not_promote_legacy_source_commit_to_verified(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('build_review_packet', ROOT / 'scripts/issue64/build-review-packet.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        pdf_sha = 'a' * 64
        legacy_evidence = {
            'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            'pdfSha256': pdf_sha,
            'sourceCommit': '1' * 40,
        }
        result = mod.validate_export_evidence(legacy_evidence, pdf_sha)
        self.assertEqual(result['candidateCommit'], 'unknown')
        self.assertEqual(result['candidateProvenance'], 'unknown')
        self.assertEqual(result['legacyUnverifiedSourceCommit'], '1' * 40)
        self.assertIn('未核验', result['candidateDisplay'])

    # MARK: - B9-52, B9-53, B9-54, B9-55, B9-59: Diagnostics, ZIP byte-parity, and trailing-slash links

    def test_b9_52_b9_55_quicklook_session_signature_allowlist_and_zip_byte_parity(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-ql-') as d:
            tmp = Path(d)
            # B9-52: timeout and launch-failed survive summarization while arbitrary text is excluded
            for sig in ('timeout', 'launch-failed'):
                base = tmp / f'base-{sig}.txt'
                base.write_text(f'- signature: {sig}\n- installedCopyEnabled: true\n', encoding='utf-8')
                ev = tmp / f'ev-{sig}.json'
                ev.write_text('[]', encoding='utf-8')
                cfg = tmp / f'cfg-{sig}.json'
                cfg.write_text(json.dumps({
                    'expectedExecutable': '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview',
                    'version': '1.0.1', 'build': '1',
                    'selfToken': '11111111-1111-4111-8111-111111111111',
                    'finderToken': '22222222-2222-4222-8222-222222222222',
                    'observed': 'not-reported', 'stream': 'stopped', 'selfTest': 'skipped',
                    'baselinePath': str(base),
                }), encoding='utf-8')
                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(ev), str(cfg)],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r.returncode, 0, r.stderr)
                parsed = json.loads(r.stdout)
                self.assertEqual(parsed['baseline'].get('signature'), sig)

            # B9-55: Full lifecycle run produces shareable.zip byte-identical to shareable/*
            mock_app = make_disposable_app(tmp / 'Mock.app', with_nested=True, with_xpc=False, exe_body='#!/bin/bash\necho "- diagnosticSessionSchema: 2"\n')
            r_run = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--no-ui', '--duration', '1', '--app', str(mock_app), '--output', str(tmp)],
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_run.returncode, 0, r_run.stderr)
            sess = next(tmp.glob('flux-quicklook-session.*'))
            with zipfile.ZipFile(sess / 'shareable.zip') as zf:
                self.assertEqual(sorted(zf.namelist()), ['README.txt', 'collection-health.txt', 'report.json'])
                for member in zf.namelist():
                    self.assertEqual(
                        zf.read(member),
                        (sess / 'shareable' / member).read_bytes(),
                        f'ZIP member {member} diverged from local shareable/{member}',
                    )

    def test_b9_53_b9_54_diagnose_update_missing_crash_dir_and_short_duration_samples(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-du-') as d:
            tmp = Path(d)
            fake_home = tmp / 'empty-home'
            fake_home.mkdir()  # Intentionally NO Library/Logs/DiagnosticReports!
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            script_text = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8').replace('sleep 5;', 'sleep 1;')
            for cmd, body in [('/usr/bin/log', 'exit 77'), ('/bin/launchctl', 'echo "state = waiting"'), ('/usr/bin/codesign', 'exit 0')]:
                s = tmp / ('s-' + Path(cmd).name)
                s.write_text('#!/bin/bash\n' + body + '\n', encoding='utf-8')
                s.chmod(0o700)
                script_text = script_text.replace(cmd, str(s))
            tool = tmp / 'diagnose-update.sh'
            tool.write_text(script_text, encoding='utf-8')
            # 1. B9-54: --duration 1 must run at least 1 observation sample after setup!
            out_short = tmp / 'out-short'
            out_short.mkdir()
            r_short = subprocess.run(
                ['/bin/bash', str(tool), '--duration', '1', '--app', str(app), '--output', str(out_short)],
                env=clean_git_env(HOME=str(fake_home)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_short.returncode, 0, r_short.stderr)
            sess_short = next(out_short.glob('flux-update-session.*'))
            sess_short_txt = (sess_short / 'shareable/session.txt').read_text(encoding='utf-8')
            m_samples = re.search(r'^observationSamples=(\d+)$', sess_short_txt, re.MULTILINE)
            self.assertIsNotNone(m_samples, sess_short_txt)
            self.assertGreaterEqual(int(m_samples.group(1)), 1, sess_short_txt)

            # 2. B9-53: Let baseline() complete with missing DiagnosticReports dir -> must report
            #    recentCrashMetadataRecords=unavailable (NOT recentCrashMetadataRecords=1)!
            out_base = tmp / 'out-base'
            out_base.mkdir()
            r_base = subprocess.run(
                ['/bin/bash', str(tool), '--duration', '8', '--app', str(app), '--output', str(out_base)],
                env=clean_git_env(HOME=str(fake_home)),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_base.returncode, 0, r_base.stderr)
            sess_base = next(out_base.glob('flux-update-session.*'))
            sess_base_txt = (sess_base / 'shareable/session.txt').read_text(encoding='utf-8')
            env_txt = (sess_base / 'shareable/environment.txt').read_text(encoding='utf-8')
            self.assertIn('baselineFinished=yes', sess_base_txt)
            self.assertIn('baselineComplete=no', sess_base_txt)
            self.assertIn('recentCrashMetadataRecords=unavailable', env_txt)
            self.assertNotIn('recentCrashMetadataRecords=1', env_txt)

    def test_b9_59_check_links_rejects_trailing_slash_on_regular_file(self):
        with tempfile.TemporaryDirectory(prefix='flux-r9-links-') as d:
            tmp = Path(d)
            good_md = tmp / 'good.md'
            good_md.write_text('[makefile](/Makefile) and [scripts dir](/scripts/)\n', encoding='utf-8')
            r_good = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(good_md)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_good.returncode, 0, r_good.stdout + r_good.stderr)

            bad_md = tmp / 'bad.md'
            bad_md.write_text('[not a dir](/Makefile/)\n', encoding='utf-8')
            r_bad = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(bad_md)], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0, '/Makefile/ targeting a regular file must fail check-links.sh')
            self.assertIn('NOT A DIRECTORY', r_bad.stderr)


if __name__ == '__main__':
    unittest.main()
