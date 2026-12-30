#!/usr/bin/env python3
"""Comprehensive regression suite for Round 7 Codex audit build, release, installer, CI, and diagnostic fixes (B7-01..B7-34)."""
from __future__ import annotations

import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[2]
RFC8032_V2_MSG = bytes.fromhex('72')
RFC8032_V2_PUB_B64 = base64.b64encode(bytes.fromhex('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c')).decode('ascii')
RFC8032_V2_SIG_B64 = base64.b64encode(bytes.fromhex('92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00')).decode('ascii')


import atexit
import shutil

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r7-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R7 = create_suite_ql_isolation_dir('flux-r7-ql-')
def clean_git_env(base=None, **overrides):
    src = os.environ if base is None else base
    # B28-61: Strip ALL inherited FLUX_QL_USER_* vars and bind paired temp lock + state + unresolved files!
    env = {k: v for k, v in src.items() if not k.startswith('GIT_') and not k.startswith('FLUX_QL_USER_')}
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R7)
    env.update(overrides)
    return env


def git_run(cwd, *args, check=True):
    return subprocess.run(['git', *args], cwd=cwd, env=clean_git_env(), check=check, capture_output=True, text=True)


class Round7ScriptsHardeningTests(unittest.TestCase):
    def _make_release_repo(self, root: Path, version='1.0.1'):
        (root / 'scripts').mkdir(parents=True, exist_ok=True)
        (root / 'build/artifacts').mkdir(parents=True, exist_ok=True)
        (root / 'macports').mkdir(parents=True, exist_ok=True)
        for name in (
            'release-manifest.py',
            'publish-release.sh',
            'release-repo-guard.sh',
            'write-appcast-item.py',
            'verify-ed25519.py',
            'delete_release.sh',
            'release.sh',
        ):
            shutil.copy(ROOT / 'scripts' / name, root / 'scripts' / name)
            (root / 'scripts' / name).chmod(0o755)
        git_run(root, 'init', '-b', 'master')
        git_run(root, 'config', 'user.email', 'test@example.com')
        git_run(root, 'config', 'user.name', 'Test Maintainer')
        git_run(root, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
        (root / 'build/artifacts/FluxMarkdown.dmg').write_bytes(RFC8032_V2_MSG)
        tar_bytes = b'tar-v1'
        (root / f'build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz').write_bytes(tar_bytes)
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()
        tar_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode().strip().split()[-1]
        (root / 'macports/Portfile').write_text(
            f'github.setup xykong flux-markdown {version} v\n'
            f'checksums rmd160 {tar_rmd} \\\n'
            f'          sha256 {tar_sha} \\\n'
            f'          size {len(tar_bytes)}\n',
            encoding='utf-8',
        )
        (root / 'Sources/Markdown').mkdir(parents=True, exist_ok=True)
        (root / 'Sources/Markdown/Info.plist').write_bytes(plistlib.dumps({
            'SUPublicEDKey': RFC8032_V2_PUB_B64,
            'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
        }))
        (root / '.version').write_text(version + '\n', encoding='utf-8')
        (root / 'CHANGELOG.md').write_text(f'## [Unreleased]\n_无待发布的变更_\n\n## [{version}] - 2026-12-22\n- Fix\n', encoding='utf-8')
        (root / 'appcast.xml').write_text(
            '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n'
            '<language>zh-CN</language>\n'
            '<item><title>v1.0.0</title><sparkle:version>0</sparkle:version>'
            '<sparkle:shortVersionString>1.0.0</sparkle:shortVersionString></item>\n'
            '</channel></rss>\n',
            encoding='utf-8',
        )
        git_run(root, 'add', '.version', 'CHANGELOG.md', 'appcast.xml', 'macports/Portfile', 'Sources/Markdown/Info.plist')
        git_run(root, 'commit', '-m', f'chore(release): bump version to {version}')
        git_run(root, 'tag', f'v{version}')
        tag_commit = git_run(root, 'rev-parse', f'refs/tags/v{version}^{{commit}}').stdout.strip()

        notes = 'Release notes\n'
        (root / 'release_notes_tmp.md').write_text(notes, encoding='utf-8')
        (root / f'build/artifacts/release-notes-v{version}.md').write_text(notes, encoding='utf-8')
        prep = {
            'version': version,
            'tag': f'v{version}',
            'commit': tag_commit,
            'notes_path': f'build/artifacts/release-notes-v{version}.md',
            'notes_sha256': hashlib.sha256(notes.encode('utf-8')).hexdigest(),
            'changelog_sha256': hashlib.sha256((root / 'CHANGELOG.md').read_bytes()).hexdigest(),
        }
        (root / f'build/artifacts/prep-v{version}.json').write_text(json.dumps(prep, indent=2) + '\n', encoding='utf-8')
        return tag_commit

    def test_b7_01_b7_05_release_manifest_requires_prep_and_refuses_non_identical_overwrite(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-man-') as d:
            root = Path(d)
            self._make_release_repo(root)
            prep_path = root / 'build/artifacts/prep-v1.0.1.json'
            orig_prep = prep_path.read_text(encoding='utf-8')

            # 1. Missing prep-v1.0.1.json MUST fail on `write` (B7-05)
            prep_path.unlink()
            r_missing = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=root, env=clean_git_env(), capture_output=True, text=True)
            self.assertNotEqual(r_missing.returncode, 0, 'write without prep evidence must fail')

            # 2. Tampered changelog_sha256 in prep MUST fail (B7-05)
            bad_prep = json.loads(orig_prep)
            bad_prep['changelog_sha256'] = '0' * 64
            prep_path.write_text(json.dumps(bad_prep), encoding='utf-8')
            r_bad_prep = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=root, env=clean_git_env(), capture_output=True, text=True)
            self.assertNotEqual(r_bad_prep.returncode, 0, 'write with mismatched prep changelog digest must fail')

            # 3. Valid prep -> write succeeds, idempotent repeat succeeds, mutating DMG refuses overwrite (B7-01)!
            prep_path.write_text(orig_prep, encoding='utf-8')
            r_ok = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=root, env=clean_git_env(), capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            r_repeat = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=root, env=clean_git_env(), capture_output=True, text=True)
            self.assertEqual(r_repeat.returncode, 0, r_repeat.stderr)

            (root / 'build/artifacts/FluxMarkdown.dmg').write_bytes(b'dmg-v2-different')
            r_overwrite = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=root, env=clean_git_env(), capture_output=True, text=True)
            self.assertNotEqual(r_overwrite.returncode, 0, 'Non-identical overwrite of existing versioned manifest must fail')

    def test_b7_02_b7_07_b7_08_publish_release_asset_id_swap_webp_tolerance_and_exit2_status(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-pub-') as d:
            root = Path(d)
            tag_commit = self._make_release_repo(root)
            subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=root, env=clean_git_env(), check=True)
            (root / 'bin').mkdir()
            real_git = shutil.which('git')
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ]; then\n'
                f'  if [[ " $* " == *" refs/heads/master"* ]]; then\n'
                f'    if [ -f mock_remote_master_oid ]; then printf "%s\\trefs/heads/master\\n" "$(cat mock_remote_master_oid)"; else printf "%s\\trefs/heads/master\\n" "{tag_commit}"; fi\n'
                f'    exit 0\n'
                f'  fi\n'
                f'  printf "%s\\trefs/tags/v1.0.1\\n" "{tag_commit}"; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "push" ]; then\n'
                f'  for a in "$@"; do if [[ "$a" == *:refs/heads/master ]]; then printf "%s" "${{a%%:refs/heads/master}}" > mock_remote_master_oid; fi; done\n'
                f'  exit 0\n'
                f'fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)
            (root / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (root / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (root / 'scripts/generate-appcast.sh').write_text(
                f'#!/bin/bash\nset -e\nVER=1.0.1\n'
                f'ITEM="<item><title>Version $VER</title><link>https://github.com/xykong/flux-markdown/releases/tag/v$VER</link>'
                f'<pubDate>Mon, 22 Dec 2026 00:00:00 +0000</pubDate><description><![CDATA[<p>notes</p>]]></description>'
                f'<sparkle:version>1</sparkle:version><sparkle:shortVersionString>$VER</sparkle:shortVersionString>'
                f'<sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>'
                f'<enclosure url=\\"https://github.com/xykong/flux-markdown/releases/download/v$VER/FluxMarkdown.dmg\\" length=\\"{len(RFC8032_V2_MSG)}\\" type=\\"application/octet-stream\\" sparkle:edSignature=\\"{RFC8032_V2_SIG_B64}\\"/></item>"\n'
                f'printf "%s" "$ITEM" | "{sys.executable}" scripts/write-appcast-item.py appcast.xml "$VER"\n',
                encoding='utf-8',
            )
            (root / 'scripts/generate-appcast.sh').chmod(0o755)

            # Homebrew exits 2 (pending manual commit) -> verify B7-08 status preservation!
            (root / 'scripts/update-homebrew-cask.sh').write_text('#!/bin/bash\nexit 2\n', encoding='utf-8')
            (root / 'scripts/update-homebrew-cask.sh').chmod(0o755)

            state_path = root / 'mock_state.json'
            gh_log = root / 'gh.log'
            (root / 'bin/gh').write_text(
                f'#!{sys.executable}\n'
                f'import json, os, pathlib, sys\n'
                f'root = pathlib.Path({str(root)!r})\n'
                f'st_p = root / "mock_state.json"\n'
                f'with (root / "gh.log").open("a") as f: f.write(" ".join(sys.argv[1:]) + "\\n")\n'
                f'args = sys.argv[1:]\n'
                f'j = " ".join(args)\n'
                f'if j == "api repos/xykong/flux-markdown --jq .full_name": print("xykong/flux-markdown"); sys.exit(0)\n'
                f'if j == "api repos/xykong/flux-markdown/releases?per_page=1": print("[]"); sys.exit(0)\n'
                f'st = json.loads(st_p.read_text())\n'
                f'if args[:2] == ["release", "view"]:\n'
                f'  print(json.dumps({{"databaseId": st["id"], "tagName": st["tag_name"], "isDraft": st["draft"], "isPrerelease": False, "targetCommitish": "master", "body": st["body"], "assets": st["assets"]}}))\n'
                f'  sys.exit(0)\n'
                f'if args[0] == "api" and any("releases/assets/" in a for a in args):\n'
                f'  ep = next(a for a in args if "releases/assets/" in a)\n'
                f'  aid = int(ep.rsplit("/", 1)[-1])\n'
                f'  if os.environ.get("SWAP_ASSET_ID_AFTER_DOWNLOAD") == "1" and aid == 10:\n'
                f'    for a in st["assets"]:\n'
                f'      if a["id"] == 10: a["id"] = 1000\n'
                f'    st_p.write_text(json.dumps(st))\n'
                f'  name = next(a["name"] for a in st["assets"] if a["id"] == aid or (aid == 10 and a["id"] == 1000))\n'
                f'  sys.stdout.buffer.write((root / "build/artifacts" / name).read_bytes())\n'
                f'  sys.exit(0)\n'
                f'if args[:3] == ["api", "-X", "PATCH"]:\n'
                f'  st["draft"] = False; st_p.write_text(json.dumps(st)); print(json.dumps(st)); sys.exit(0)\n'
                f'if args[0] == "api" and args[1].startswith("repos/xykong/flux-markdown/releases/"):\n'
                f'  print(json.dumps(st)); sys.exit(0)\n'
                f'sys.stderr.write("unexpected: " + j + "\\n"); sys.exit(99)\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)

            base_assets = [
                {'id': 10, 'name': 'FluxMarkdown.dmg', 'state': 'uploaded', 'size': len(RFC8032_V2_MSG), 'updated_at': '2026-12-22T00:00:00Z'},
                {'id': 11, 'name': 'FluxMarkdown-1.0.1-macports-source.tar.gz', 'state': 'uploaded', 'size': 6, 'updated_at': '2026-12-22T00:00:00Z'},
            ]
            # Loopback feed server for B22-32 public Sparkle feed readback
            class _FeedHandler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    if self.path.startswith('/releases/download/'):
                        asset_name = self.path.rstrip('/').split('/')[-1]
                        asset_p = root / 'build/artifacts' / asset_name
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
                    oid_f = root / 'mock_remote_master_oid'
                    ref = oid_f.read_text(encoding='utf-8').strip() if oid_f.is_file() else tag_commit
                    try:
                        body = subprocess.check_output(['git', 'show', f'{ref}:appcast.xml'], cwd=root, env=clean_git_env())
                        self.send_response(200)
                        self.send_header('Content-Type', 'application/xml')
                        self.send_header('Content-Length', str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                    except Exception:
                        self.send_response(404)
                        self.end_headers()
                def log_message(self, *args):
                    pass
            httpd = http.server.ThreadingHTTPServer(('127.0.0.1', 0), _FeedHandler)
            httpd.daemon_threads = True
            threading.Thread(target=httpd.serve_forever, daemon=True).start()
            fport = httpd.server_address[1]
            (root / 'bin/curl').write_text(
                '#!/bin/bash\nargs=()\nfor a in "$@"; do\n'
                f'  if [ "$a" = "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml" ]; then args+=("http://127.0.0.1:{fport}/appcast.xml");\n'
                f'  elif [[ "$a" == https://github.com/xykong/flux-markdown/releases/download/* ]]; then rel="${{a#https://github.com/xykong/flux-markdown}}"; args+=("http://127.0.0.1:{fport}${{rel}}");\n'
                '  else args+=("$a"); fi\n'
                'done\nexec /usr/bin/curl "${args[@]}"\n',
                encoding='utf-8',
            )
            (root / 'bin/curl').chmod(0o755)
            try:
                # 1. B7-02: Same-name asset ID swap (10 -> 1000) after download MUST abort BEFORE PATCH draft=false!
                state_path.write_text(json.dumps({'id': 777, 'tag_name': 'v1.0.1', 'draft': True, 'prerelease': False, 'target_commitish': 'master', 'body': 'Release notes\n', 'assets': base_assets}))
                env = clean_git_env(
                    PATH=f'{root / "bin"}:{os.environ["PATH"]}',
                    FLUX_SPARKLE_FEED_RETRIES='1',
                    FLUX_SPARKLE_FEED_RETRY_DELAY='0',
                )
                r_swap = subprocess.run(['/bin/bash', 'scripts/publish-release.sh'], cwd=root, env=dict(env, SWAP_ASSET_ID_AFTER_DOWNLOAD='1'), capture_output=True, text=True)
                self.assertNotEqual(r_swap.returncode, 0, 'Asset ID swap before promotion must abort publish-release.sh')
                self.assertNotIn('-X PATCH', gh_log.read_text(encoding='utf-8'))

                # 2. B7-07 + B7-08: Published release with extra celebration .webp artwork succeeds through Sparkle,
                # and when Homebrew exits 2, status preserves github=complete sparkle=complete homebrew=pending-manual-commit!
                gh_log.write_text('', encoding='utf-8')
                pub_assets = base_assets + [{'id': 12, 'name': 'flux-markdown-v1.0.1-celebration.webp', 'state': 'uploaded', 'size': 1234, 'updated_at': '2026-12-22T00:01:00Z'}]
                state_path.write_text(json.dumps({'id': 777, 'tag_name': 'v1.0.1', 'draft': False, 'prerelease': False, 'target_commitish': 'master', 'body': 'Release notes\n', 'assets': pub_assets}))
                r_webp = subprocess.run(['/bin/bash', 'scripts/publish-release.sh'], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(r_webp.returncode, 2, r_webp.stdout + r_webp.stderr)
                status_txt = (root / 'build/artifacts/publication-status-v1.0.1.txt').read_text(encoding='utf-8')
                self.assertIn('github=complete', status_txt)
                self.assertIn('sparkle=complete', status_txt)
                self.assertIn('homebrew=pending-manual-commit', status_txt)
            finally:
                httpd.shutdown()
                httpd.server_close()

    def test_b7_04_homebrew_cask_rejects_dmg_digest_mismatch(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-hb-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'tap'
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            shutil.copy(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'build/artifacts/FluxMarkdown.dmg').write_bytes(b'dmg-bytes-B')
            tap.mkdir()
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text('orig-tap\n', encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('orig-off\n', encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')

            fake_bin = tmp / 'fake-bin'
            fake_bin.mkdir()
            hdiutil_called = tmp / 'hdiutil.called'
            hdiutil_stub = fake_bin / 'hdiutil'
            hdiutil_stub.write_text(
                f'#!/bin/bash\nprintf "%s\\n" "$*" >> {str(hdiutil_called)!r}\nexit 99\n',
                encoding='utf-8',
            )
            hdiutil_stub.chmod(0o755)
            dmg_path = repo / 'build/artifacts/FluxMarkdown.dmg'
            wrong_sha = 'a' * 64
            base_env = clean_git_env(
                HOMEBREW_TAP_DIR=str(tap),
                FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                FLUX_DMG_PATH=str(dmg_path),
                PATH=f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin',
            )
            r = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'],
                cwd=repo,
                env={**base_env, 'FLUX_EXPECTED_DMG_SHA256': wrong_sha},
                capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0, 'Mismatched FLUX_EXPECTED_DMG_SHA256 must abort before updating casks')
            self.assertRegex((r.stdout + r.stderr).lower(), r'sha.?256|mismatch|digest', f'T-F08: expected digest mismatch diagnostic: {r.stdout}\n{r.stderr}')
            self.assertFalse(hdiutil_called.exists(), 'T-F08: digest mismatch must abort BEFORE invoking hdiutil attach!')
            self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'), 'orig-tap\n')
            self.assertEqual((tap / 'Drafts/flux-markdown-official.rb').read_text(encoding='utf-8'), 'orig-off\n')

            # Positive control: matching digest passes pre-mount verification and reaches hdiutil attach!
            real_sha = hashlib.sha256(dmg_path.read_bytes()).hexdigest()
            subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'],
                cwd=repo,
                env={**base_env, 'FLUX_EXPECTED_DMG_SHA256': real_sha},
                capture_output=True, text=True,
            )
            self.assertTrue(hdiutil_called.exists(), 'T-F08 control: matching digest must advance past digest check into hdiutil attach')

    def test_b7_09_delete_release_writes_recovery_log_on_partial_failure(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-del-') as d:
            root = Path(d)
            tag_commit = self._make_release_repo(root)
            (root / 'bin').mkdir()
            real_git = shutil.which('git')
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ]; then printf "%s\\trefs/tags/v1.0.1\\n" "{tag_commit}"; exit 0; fi\n'
                f'if [ "$1" = "push" ]; then echo "simulated remote tag delete failure" >&2; exit 1; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)
            del_flag = root / 'gh-deleted'
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then echo "release not found" >&2; exit 1; fi\n'
                f'  echo \'{{"databaseId":888,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master","body":"Saved body","assets":[{{"name":"FluxMarkdown.dmg"}}]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/888" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then printf "HTTP/2.0 404\\r\\n\\r\\n{{\\"message\\":\\"Not Found\\",\\"status\\":\\"404\\"}}\\n"; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi\n'
                f'  echo \'{{"id":888,"tag_name":"v1.0.1","draft":false,"body":"Saved body","assets":[{{"id":1,"name":"FluxMarkdown.dmg","size":123}}]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{del_flag}"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            env = clean_git_env(PATH=f'{root / "bin"}:{os.environ["PATH"]}')
            res = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            rec_path = root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json'
            self.assertTrue(rec_path.is_file(), 'Partial delete must persist repo-keyed delete-recovery-xykong_flux-markdown-v1.0.1.json')
            rec = json.loads(rec_path.read_text(encoding='utf-8'))
            self.assertEqual(rec['release_id'], 888)
            self.assertEqual(rec['steps']['github_release'], 'deleted')
            self.assertIn(rec['steps']['remote_tag'], ('failed', 'still-present'))
            self.assertEqual(rec['steps']['local_tag'], 'pending')
            self.assertEqual(rec['release_body'], 'Saved body')

    def test_b7_10_appcast_rejects_duplicate_fields_wrong_title_and_wrong_enclosure_type(self):
        NS = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
        valid_item = (
            '<item>'
            '<title>Version 1.2.3</title>'
            '<link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>'
            '<pubDate>Mon, 22 Dec 2026 00:00:00 +0000</pubDate>'
            '<description><![CDATA[<p>notes</p>]]></description>'
            '<sparkle:version>3</sparkle:version>'
            '<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>'
            '<sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>'
            '<enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" '
            'sparkle:edSignature="sig" length="100" type="application/octet-stream"/>'
            '</item>'
        )
        base_xml = f'<rss xmlns:sparkle="{NS}"><channel><language>zh-CN</language></channel></rss>\n'
        with tempfile.TemporaryDirectory(prefix='flux-r7-appcast-') as d:
            tmp = Path(d)
            base_path = tmp / 'base.xml'
            base_path.write_text(base_xml, encoding='utf-8')
            cur_path = tmp / 'cur.xml'

            # Valid baseline passes
            cur_path.write_text(f'<rss xmlns:sparkle="{NS}"><channel><language>zh-CN</language>{valid_item}</channel></rss>\n', encoding='utf-8')
            ok = subprocess.run([sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--verify-baseline', str(base_path), str(cur_path), '1.2.3'], capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)

            # Negative cases: duplicate minimumSystemVersion, wrong title, wrong enclosure type
            negatives = [
                valid_item.replace('</sparkle:minimumSystemVersion>', '</sparkle:minimumSystemVersion><sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion>'),
                valid_item.replace('<title>Version 1.2.3</title>', '<title>Wrong Title</title>'),
                valid_item.replace('type="application/octet-stream"', 'type="text/html"'),
            ]
            for idx, bad_item in enumerate(negatives):
                cur_path.write_text(f'<rss xmlns:sparkle="{NS}"><channel><language>zh-CN</language>{bad_item}</channel></rss>\n', encoding='utf-8')
                res = subprocess.run([sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--verify-baseline', str(base_path), str(cur_path), '1.2.3'], capture_output=True, text=True)
                self.assertNotEqual(res.returncode, 0, f'Negative appcast case {idx} must be rejected')

    def test_b7_11_release_sh_changelog_rejects_code_only_and_comment_only_unreleased(self):
        extractor_script = str(ROOT / 'scripts/render-release-notes.cjs')
        with tempfile.TemporaryDirectory(prefix='flux-r7-cl-') as d:
            tmp = Path(d)
            out_cl = tmp / 'out.md'
            for name, content in (
                ('fence-only.md', '## [Unreleased]\n```md\n- only example\n```\n\n## [1.0.0] - 2026-01-01\n- old\n'),
                ('comment-only.md', '## [Unreleased]\n<!--\n- commented out change\n-->\n\n## [1.0.0] - 2026-01-01\n- old\n'),
            ):
                p = tmp / name
                p.write_text(content, encoding='utf-8')
                r = subprocess.run(['node', extractor_script, '--extract-unreleased', str(p), '1.0.2', '2026-12-22', str(out_cl)], cwd=ROOT, capture_output=True, text=True)
                self.assertNotEqual(r.returncode, 0, f'{name} must fail user-facing entry gate')

            # Fenced fake heading + real user bullet -> succeeds and preserves real bullet!
            mixed = tmp / 'mixed.md'
            mixed.write_text('## [Unreleased]\n```md\n## [9.9.9]\n- fake\n```\n- **Feature**: real user change\n', encoding='utf-8')
            r_mix = subprocess.run(['node', extractor_script, '--extract-unreleased', str(mixed), '1.0.2', '2026-12-22', str(out_cl)], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_mix.returncode, 0, r_mix.stderr)
            self.assertIn('real user change', r_mix.stdout)

    def test_b7_14_b7_15_vendor_installer_jxa_ledger_delete_check_and_exact_promoted_order(self):
        # Execute real vendor installer scenarios for B7-14 (user reordered to [Flux, B, A, C] with no ledger -> preserved!)
        # and B7-15 (ledger delete failure -> warning printed + snapshot preserved instead of silently succeeding!).
        with tempfile.TemporaryDirectory(prefix='flux-r7-inst-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            prefs = tmp / 'ql.plist'
            fail_del_flag = tmp / 'fail-delete'
            del_log = tmp / 'defaults-delete.log'
            defaults_shim = tmp / 'defaults'
            defaults_shim.write_text(f'''#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(prefs)!r})
fail_del = pathlib.Path({str(fail_del_flag)!r})
del_log = pathlib.Path({str(del_log)!r})
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "domains":
    print("com.apple.preferences.extensions.QuickLook" if store.exists() else "")
elif cmd == "export":
    if not store.exists():
        sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n"); sys.exit(1)
    out = sys.argv[3]; data = store.read_bytes()
    if out == "-": sys.stdout.buffer.write(data)
    else: pathlib.Path(out).write_bytes(data)
elif cmd == "write":
    key, kind = sys.argv[3], sys.argv[4]
    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    d[key] = sys.argv[5:] if kind == "-array" else (sys.argv[5].lower() in ("true","1","yes"))
    store.write_bytes(plistlib.dumps(d))
elif cmd == "delete":
    with del_log.open("a", encoding="utf-8") as lh:
        lh.write(" ".join(sys.argv[1:]) + "\\n")
    if fail_del.exists():
        sys.stderr.write("simulated delete permission failure\\n"); sys.exit(1)
    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    d.pop(sys.argv[3], None)
    store.write_bytes(plistlib.dumps(d))
''', encoding='utf-8')
            defaults_shim.chmod(0o755)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            def make_src(name, repair_body):
                src = tmp / name / 'FluxMarkdown.app'
                (src / 'Contents/MacOS').mkdir(parents=True)
                (src / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': 'com.xykong.Markdown',
                    'CFBundleExecutable': 'FluxMarkdown',
                    'CFBundlePackageType': 'APPL',
                    'CFBundleVersion': '1',
                    'CFBundleShortVersionString': '1.0.1',
                }))
                exe = src / 'Contents/MacOS/FluxMarkdown'
                exe.write_text(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo \'{"net.daringfireball.markdown":"com.example.Ed"}\'; exit 0; fi\n'
                    'if [ "$1" = "--reconcile-editor-state" ]; then exit 0; fi\n'
                    'if [ "$1" = "--repair-quicklook" ]; then\n' + repair_body + '\nexit 42\nfi\nexit 2\n',
                    encoding='utf-8',
                )
                exe.chmod(0o755)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(src)], check=True, capture_output=True)
                return src

            # B15-37: Always route installer subprocesses through isolated per-case FLUX_QL_USER_LOCK_FILE!
            case_user_lock = tmp / 'ql-user.flock'
            base_env = clean_git_env(
                FLUX_QL_USER_LOCK_FILE=str(case_user_lock),
                FLUX_DEFAULTS_BIN=str(defaults_shim),
                FLUX_LSREGISTER_BIN=str(noop),
                FLUX_PLUGINKIT_BIN=str(noop),
            )

            # B7-14: Original [A, B]; user externally reorders to [Flux, B, A, C] with NO ledger written -> MUST preserve [Flux, B, A, C]!
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.a.QL', 'com.b.QL'], 'userHasOrdered': False}))
            src_b714 = make_src(
                'src-b714',
                '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.b.QL com.a.QL com.c.QL\n'
                '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true',
            )
            r14 = subprocess.run(['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_b714), '--appdir', str(apps)], env=base_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r14.returncode, 42)
            self.assertEqual(
                plistlib.loads(prefs.read_bytes())['displayOrder'],
                ['com.xykong.Markdown.QuickLook', 'com.b.QL', 'com.a.QL', 'com.c.QL'],
                'No-ledger rollback must NEVER overwrite user-reordered [Flux, B, A, C]',
            )

            # B7-15 & B15-38: Keys initially absent, repair writes complete typed ledger + both keys,
            # then delete fails -> verify actual `defaults delete` ran (NO validation error!), rollback fails,
            # and preserved `.flux-install.*` DIRECTORY contains original ql-domain-before.plist!
            prefs.write_bytes(plistlib.dumps({'unrelated': 'keep'}))
            fail_del_flag.write_text('1')
            src_b715 = make_src(
                'src-b715',
                'printf \'{"hasPreDisplayOrder":false,"preDisplayOrder":null,"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook"],"hasPreUserHasOrdered":false,"preUserHasOrdered":null,"wroteUserHasOrdered":true,"writtenUserHasOrdered":true}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook\n'
                '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true',
            )
            r15 = subprocess.run(['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_b715), '--appdir', str(apps)], env=base_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r15.returncode, 42)
            self.assertIn('Quick Look preference recovery failed', r15.stderr)
            self.assertNotIn('Incomplete Quick Look change ledger', r15.stderr, 'B15-38: Complete typed ledger must reach actual delete path, not fail validation')
            self.assertTrue(del_log.is_file(), 'B15-38: Rollback must actually invoke defaults delete')
            del_calls = del_log.read_text(encoding='utf-8')
            self.assertIn('delete com.apple.preferences.extensions.QuickLook displayOrder', del_calls)
            self.assertIn('delete com.apple.preferences.extensions.QuickLook userHasOrdered', del_calls)
            self.assertIn('displayOrder delete failed', r15.stderr)
            preserved_dirs = [p for p in apps.glob('.flux-install.*') if p.is_dir()]
            self.assertTrue(preserved_dirs, 'B15-38: Must preserve actual .flux-install.* work DIRECTORY (not just .flux-install.flock)')
            snap_plists = [d / 'ql-domain-before.plist' for d in preserved_dirs if (d / 'ql-domain-before.plist').is_file()]
            self.assertTrue(snap_plists, 'B15-38: Preserved work dir must contain original ql-domain-before.plist')
            self.assertEqual(plistlib.loads(snap_plists[0].read_bytes()), {'unrelated': 'keep'})

            # B17-17: Fresh-install preference rollback failure also persists rollback TXN for retry!
            self.assertTrue((apps / '.flux-install.txn.json').is_file(), 'B17-17: Fresh-install failed preference rollback must persist TXN')

            # Separate negative control (B15-38): malformed ledger missing writtenUserHasOrdered is rejected BEFORE delete!
            del_log.unlink()
            (apps / '.flux-install.txn.json').unlink(missing_ok=True)
            for pd in preserved_dirs:
                shutil.rmtree(pd)
            prefs.write_bytes(plistlib.dumps({'unrelated': 'keep'}))
            src_b715_bad = make_src(
                'src-b715-bad',
                'printf \'{"hasPreDisplayOrder":false,"preDisplayOrder":null,"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook"],"hasPreUserHasOrdered":false,"preUserHasOrdered":null,"wroteUserHasOrdered":true}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook\n'
                '"$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true',
            )
            r15_bad = subprocess.run(['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_b715_bad), '--appdir', str(apps)], env=base_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r15_bad.returncode, 42)
            self.assertIn('Incomplete Quick Look change ledger', r15_bad.stderr)
            self.assertFalse(del_log.exists(), 'Malformed ledger must be rejected before any defaults delete call')

    def test_b7_20_entitlements_plistlib_expansion_handles_ampersand_in_home(self):
        # Extract and execute the ACTUAL production PY_ENT expansion blocks from BOTH
        # install.sh and prepare-acceptance-app.sh with HOME='/Users/R&D' and a spaced temp dir (B7-20, B8-31)!
        src_ent = ROOT / 'Sources/MarkdownPreview/MarkdownPreview.entitlements'
        with tempfile.TemporaryDirectory(prefix='flux r7 ent ') as d:
            for idx, script_name in enumerate(('scripts/install.sh', 'scripts/prepare-acceptance-app.sh')):
                text = (ROOT / script_name).read_text(encoding='utf-8')
                self.assertIn('plistlib', text, f'{script_name} must use plistlib for $HOME entitlement expansion')
                self.assertNotIn('sed "s|\\$HOME|', text, f'{script_name} must not use sed for $HOME entitlement expansion')
                m = re.search(r"<<'PY_ENT'\n(.*?)\nPY_ENT", text, re.S)
                self.assertIsNotNone(m, f'Could not locate PY_ENT expansion block in {script_name}')
                out_ent = Path(d) / f'resolved {idx}.entitlements'
                subprocess.run(
                    [sys.executable, '-', str(src_ent), str(out_ent), '/Users/R&D'],
                    input=m.group(1),
                    text=True,
                    check=True,
                )
                parsed = plistlib.loads(out_ent.read_bytes())
                paths = parsed['com.apple.security.temporary-exception.files.absolute-path.read-only']
                self.assertTrue(any('/Users/R&D/' in p for p in paths), f'{script_name}: Expected literal /Users/R&D/ path, got {paths}')
                self.assertFalse(any('$HOME' in p for p in paths), f'{script_name}: Unexpanded $HOME remained: {paths}')

    def test_b7_24_check_links_checks_images_and_ignores_protocol_relative_urls(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-links-') as d:
            tmp = Path(d)
            (tmp / 'ok.png').write_bytes(b'png')
            f_missing = tmp / 'missing-img.md'
            f_missing.write_text('![broken](missing.png)\n', encoding='utf-8')
            r_miss = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(f_missing)], capture_output=True, text=True)
            self.assertEqual(r_miss.returncode, 1, 'Broken inline image must fail check-links.sh')
            self.assertIn('missing.png', r_miss.stderr)

            f_ok = tmp / 'valid-and-cdn.md'
            f_ok.write_text('![ok](ok.png)\n\n[cdn](//cdn.example.invalid/pkg.md)\n', encoding='utf-8')
            r_ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(f_ok)], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

    def test_b7_25_verify_truncation_rejects_wrong_token_wrong_limit_and_accepts_tsv(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-trunc-') as d:
            tmp = Path(d)
            fake_ql = tmp / 'ql'
            fake_ql.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            fake_ql.chmod(0o755)

            big_md = tmp / 'big.md'
            big_size = 2 * 1024 * 1024 + 16
            big_md.write_bytes(b'x' * big_size)

            # 1. Wrong token (event from another same-sized file) MUST fail!
            log_wrong_tok = tmp / 'log-wrong-tok'
            log_wrong_tok.write_text(
                f'#!/bin/bash\nTS=$(date "+%Y-%m-%d %H:%M:%S.000")\nsleep 2.5\n'
                f'echo "$TS Df MarkdownPreview[1234:567] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=99999999-9999-4999-8999-999999999999 attempt=11111111-1111-4111-8111-111111111111 truncated=true readLimit=2097152 fileSize={big_size}"\n',
                encoding='utf-8',
            )
            log_wrong_tok.chmod(0o755)
            r1 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big_md)],
                env=dict(os.environ, FLUX_LOG_BIN=str(log_wrong_tok), FLUX_QLMANAGE_BIN=str(fake_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r1.returncode, 0, 'Mismatched probe token must fail verify_truncation.sh')

            # 2. Wrong readLimit (1024 instead of 2097152) MUST fail!
            log_wrong_lim = tmp / 'log-wrong-lim'
            log_wrong_lim.write_text(
                f'#!/bin/bash\nTOKEN=$(printf "%s" "$*" | sed -nE \'s/.*CONTAINS "([0-9A-Fa-f-]+)".*/\\1/p\')\nTS=$(date "+%Y-%m-%d %H:%M:%S.000")\nsleep 2.5\n'
                f'echo "$TS Df MarkdownPreview[1234:567] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=$TOKEN attempt=11111111-1111-4111-8111-111111111111 truncated=true readLimit=1024 fileSize={big_size}"\n',
                encoding='utf-8',
            )
            log_wrong_lim.chmod(0o755)
            r2 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big_md)],
                env=dict(os.environ, FLUX_LOG_BIN=str(log_wrong_lim), FLUX_QLMANAGE_BIN=str(fake_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r2.returncode, 0, 'Arbitrary smaller readLimit must fail verify_truncation.sh')

            # 3. TSV file with real 512000 limit + matching token MUST pass!
            big_tsv = tmp / 'big.tsv'
            tsv_size = 512000 + 32
            big_tsv.write_bytes(b'a\tb\n' * (tsv_size // 4))
            tsv_actual_size = big_tsv.stat().st_size
            log_tsv_ok = tmp / 'log-tsv-ok'
            log_tsv_ok.write_text(
                f'#!/bin/bash\nTOKEN=$(printf "%s" "$*" | sed -nE \'s/.*CONTAINS "([0-9A-Fa-f-]+)".*/\\1/p\')\nTS=$(date "+%Y-%m-%d %H:%M:%S.000")\nsleep 2.5\n'
                f'echo "$TS Df MarkdownPreview[1234:567] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=$TOKEN attempt=11111111-1111-4111-8111-111111111111 truncated=true readLimit=512000 fileSize={tsv_actual_size}"\n',
                encoding='utf-8',
            )
            log_tsv_ok.chmod(0o755)
            r3 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big_tsv)],
                env=dict(os.environ, FLUX_LOG_BIN=str(log_tsv_ok), FLUX_QLMANAGE_BIN=str(fake_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)

    def test_b7_28_diagnose_quicklook_session_counts_unknown_stage_and_bad_attempt_uuid(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-qls-') as d:
            tmp = Path(d)
            t_self = '11111111-1111-4111-8111-111111111111'
            t_find = '22222222-2222-4222-8222-222222222222'
            good_att = '33333333-3333-4333-8333-333333333333'
            bad_att = '------------------------------------'
            exe = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'
            cfg = tmp / 'cfg.json'
            cfg.write_text(json.dumps({
                'selfToken': t_self, 'finderToken': t_find,
                'expectedExecutable': exe, 'version': '1.0.0', 'build': '1',
                'observed': 'blank', 'stream': 'completed', 'selfTest': 'rendered',
            }), encoding='utf-8')

            for label, bad_msg in (
                ('unknown-stage', f'FluxQuickLookStage schema=2 token={t_find} version=1.0.0 build=1 attempt={good_att} context=quicklook stage=bogusStage error=none code=0'),
                ('bad-attempt-uuid', f'FluxQuickLookStage schema=2 token={t_find} version=1.0.0 build=1 attempt={bad_att} context=quicklook stage=rendererFailed error=other code=1'),
            ):
                logs = tmp / f'{label}.json'
                logs.write_text(json.dumps([
                    {
                        'subsystem': 'com.markdownquicklook.app',
                        'processImagePath': exe,
                        'processID': 100,
                        'eventMessage': f'FluxQuickLookStage schema=2 token={t_find} version=1.0.0 build=1 attempt={good_att} context=quicklook stage=rendered error=none code=0',
                    },
                    {
                        'subsystem': 'com.markdownquicklook.app',
                        'processImagePath': exe,
                        'processID': 100,
                        'eventMessage': bad_msg,
                    },
                ]), encoding='utf-8')
                res = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(logs), str(cfg)],
                    capture_output=True, text=True, check=True,
                )
                summary = json.loads(res.stdout)
                self.assertEqual(summary['capture']['invalidRecords'], 1, f'{label} must increment invalidRecords')
                self.assertEqual(summary['visibleOutcomeCorrelation'], 'uncorrelated-incomplete-capture', f'{label} must downgrade correlation')
                self.assertFalse(summary['visibleOutcomeMismatch'])

    def test_b7_30_monitor_memory_revokes_identity_verified_on_all_conflicts(self):
        with tempfile.TemporaryDirectory(prefix='flux-r7-mon-') as d:
            tmp = Path(d)
            # Case 1: Second sample reports same PID with non-WebContent executable -> identityVerified MUST become False!
            out1 = tmp / 'out1'
            bin1 = tmp / 'bin1'
            bin1.mkdir()
            (bin1 / 'ps').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-p" ]; then echo "Tue Dec  1 10:00:00 2026"; exit 0; fi\n'
                f'if [ -f "{out1}/process-identity.json" ]; then\n'
                f'  echo "777777 500 S Tue Dec  1 10:00:00 2026 /usr/bin/unrelated_daemon"\n'
                f'else\n'
                f'  echo "777777 500 S Tue Dec  1 10:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n'
                f'fi\n',
                encoding='utf-8',
            )
            (bin1 / 'ps').chmod(0o755)
            probe1 = tmp / 'probe1'
            probe1.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 777777" >&2\nsleep 2.5\nexit 0\n', encoding='utf-8')
            probe1.chmod(0o755)
            r1 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe1), str(out1)],
                env=dict(os.environ, PATH=f'{bin1}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r1.returncode, 0)
            s1 = json.loads((out1 / 'samples.json').read_text(encoding='utf-8'))
            self.assertFalse(s1['identityVerified'])
            self.assertEqual(s1['monitorStatus'], 'error')
            self.assertTrue(s1['monitorError'])
            id1 = json.loads((out1 / 'process-identity.json').read_text(encoding='utf-8'))
            self.assertFalse(id1['identityVerified'])
            self.assertIn('probeStartedAt', id1)

            # Case 2: Probe emits a second distinct PID right before exiting 0 -> identityVerified MUST be False!
            out2 = tmp / 'out2'
            bin2 = tmp / 'bin2'
            bin2.mkdir()
            (bin2 / 'ps').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-p" ]; then echo "Tue Dec  1 10:00:00 2026"; exit 0; fi\n'
                'echo "777777 500 S Tue Dec  1 10:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n',
                encoding='utf-8',
            )
            (bin2 / 'ps').chmod(0o755)
            probe2 = tmp / 'probe2'
            probe2.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 777777" >&2\nsleep 1.5\necho "PROBE_WEB_CONTENT_PID 888888" >&2\nexit 0\n', encoding='utf-8')
            probe2.chmod(0o755)
            r2 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe2), str(out2)],
                env=dict(os.environ, PATH=f'{bin2}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r2.returncode, 0)
            s2 = json.loads((out2 / 'samples.json').read_text(encoding='utf-8'))
            self.assertFalse(s2['identityVerified'])
            self.assertEqual(s2['monitorStatus'], 'error')

    def test_b7_34_git_test_suites_ignore_outer_git_index_and_git_dir(self):
        # Negative sentinel: set GIT_INDEX_FILE & GIT_DIR pointing to an outer sentinel repo while running
        # clean_git_env-protected release-publication test; assert sentinel repo index & HEAD stay untouched!
        with tempfile.TemporaryDirectory(prefix='flux-r7-sentinel-') as d:
            sentinel = Path(d) / 'outer-sentinel'
            sentinel.mkdir()
            git_run(sentinel, 'init', '-b', 'master')
            git_run(sentinel, 'config', 'user.email', 's@e.com')
            git_run(sentinel, 'config', 'user.name', 'S')
            (sentinel / 'sentinel.txt').write_text('untouched\n', encoding='utf-8')
            git_run(sentinel, 'add', 'sentinel.txt')
            git_run(sentinel, 'commit', '-m', 'sentinel')
            index_before = (sentinel / '.git/index').read_bytes()
            head_before = git_run(sentinel, 'rev-parse', 'HEAD').stdout.strip()

            poisoned_env = dict(
                os.environ,
                GIT_DIR=str(sentinel / '.git'),
                GIT_WORK_TREE=str(sentinel),
                GIT_INDEX_FILE=str(sentinel / '.git/index'),
            )
            res = subprocess.run(
                [sys.executable, 'scripts/tests/release-publication.test.py', 'PublicationTests.test_fresh_release_verifies_downloads_and_promotes_by_immutable_id'],
                cwd=ROOT,
                env=poisoned_env,
                capture_output=True, text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual((sentinel / '.git/index').read_bytes(), index_before, 'Outer GIT_INDEX_FILE was mutated!')
            self.assertEqual(git_run(sentinel, 'rev-parse', 'HEAD').stdout.strip(), head_before, 'Outer GIT_DIR HEAD was mutated!')


if __name__ == '__main__':
    unittest.main()
