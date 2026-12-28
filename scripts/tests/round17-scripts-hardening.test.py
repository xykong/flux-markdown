#!/usr/bin/env python3
"""Round 17 regression tests covering B17-01..B17-27 and B17-30 across release, installer, Issue 64, and diagnostic scripts."""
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
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r17-qllock-')
atexit.register(shutil.rmtree, _ISO_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R17 = create_suite_ql_isolation_dir('flux-r17-ql-')
def clean_git_env(base=None, **overrides) -> dict[str, str]:
    src = os.environ if base is None else base
    # B28-61: Strip ALL inherited FLUX_QL_USER_* vars and bind paired temp lock + state + unresolved files!
    env = {k: v for k, v in src.items() if not k.startswith('GIT_') and not k.startswith('FLUX_QL_USER_')}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R17)
    env.update(overrides)
    return env


def git_run(cwd: Path, *args: str) -> str:
    return subprocess.check_output(['git', *args], cwd=cwd, env=clean_git_env(), text=True).strip()


def make_disposable_app(
    app_path: Path,
    *,
    version: str = '1.2.3',
    build: str = '3',
    marker: str = 'app',
    with_nested: bool = True,
    exe_body: str | None = None,
) -> Path:
    macos = app_path / 'Contents/MacOS'
    res = app_path / 'Contents/Resources'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    source_info = plistlib.loads((ROOT / 'Sources/Markdown/Info.plist').read_bytes())
    (app_path / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleName': 'FluxMarkdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
        'LSMinimumSystemVersion': '11.0',
        'SUFeedURL': source_info.get('SUFeedURL', 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml'),
        'SUPublicEDKey': source_info.get('SUPublicEDKey', 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='),
    }))
    exe = macos / 'FluxMarkdown'
    exe.write_text(
        exe_body if exe_body is not None else (
            '#!/bin/bash\n'
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "$1" = "--repair-quicklook" ]; then echo "editor_verification=preserved"; exit 0; fi\n'
            'exit 0\n'
        ),
        encoding='utf-8',
    )
    exe.chmod(0o755)
    (res / 'marker').write_text(marker, encoding='utf-8')
    if with_nested:
        appex = app_path / 'Contents/PlugIns/MarkdownPreview.appex'
        (appex / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (appex / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.QuickLook',
            'CFBundleExecutable': 'MarkdownPreview',
            'CFBundleShortVersionString': version,
            'CFBundleVersion': build,
            'LSMinimumSystemVersion': '11.0',
        }))
        (appex / 'Contents/MacOS/MarkdownPreview').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (appex / 'Contents/MacOS/MarkdownPreview').chmod(0o755)
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        (xpc / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
        (xpc / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown.SearchLauncher',
            'CFBundleExecutable': 'FluxMarkdownSearchLauncher',
            'CFBundleShortVersionString': version,
            'CFBundleVersion': build,
            'LSMinimumSystemVersion': '11.0',
        }))
        (xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
        (xpc / 'Contents/MacOS/FluxMarkdownSearchLauncher').chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--deep', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_defaults_shim(shim_path: Path, plist_file: Path, fail_flag: Path | None = None) -> Path:
    fail_snippet = ''
    if fail_flag is not None:
        fail_snippet = (
            f'if [ -f "{fail_flag}" ] && {{ [ "$1" = "write" ] || [ "$1" = "delete" ]; }}; then\n'
            f'  echo "injected defaults $1 failure" >&2; exit 1\n'
            f'fi\n'
        )
    shim_path.write_text(
        '#!/bin/bash\n'
        'set -euo pipefail\n'
        f'{fail_snippet}'
        f'PLIST="{plist_file}"\n'
        'python3 - "$PLIST" "$@" <<\'PY\'\n'
        'import plistlib, sys\n'
        'from pathlib import Path\n'
        'p = Path(sys.argv[1])\n'
        'args = sys.argv[2:]\n'
        'cmd = args[0] if args else ""\n'
        'if cmd == "domains":\n'
        '    print("com.apple.preferences.extensions.QuickLook" if p.is_file() else "")\n'
        '    raise SystemExit(0)\n'
        'if cmd == "export":\n'
        '    if not p.is_file():\n'
        '        sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n")\n'
        '        raise SystemExit(1)\n'
        '    raw = p.read_bytes()\n'
        '    if args[2] == "-":\n'
        '        sys.stdout.buffer.write(raw)\n'
        '    else:\n'
        '        Path(args[2]).write_bytes(raw)\n'
        '    raise SystemExit(0)\n'
        'data = plistlib.loads(p.read_bytes()) if p.is_file() else {}\n'
        'if cmd == "write":\n'
        '    key = args[2]\n'
        '    if args[3] == "-array":\n'
        '        data[key] = list(args[4:])\n'
        '    elif args[3] == "-bool":\n'
        '        data[key] = args[4].lower() in ("true", "1", "yes")\n'
        '    p.write_bytes(plistlib.dumps(data))\n'
        '    raise SystemExit(0)\n'
        'if cmd == "delete":\n'
        '    key = args[2]\n'
        '    data.pop(key, None)\n'
        '    p.write_bytes(plistlib.dumps(data))\n'
        '    raise SystemExit(0)\n'
        'raise SystemExit(1)\n'
        'PY\n',
        encoding='utf-8',
    )
    shim_path.chmod(0o755)
    return shim_path


def make_strict_open_shim(shim_path: Path) -> Path:
    shim_path.write_text(
        '#!/bin/bash\n'
        'out_file=""\n'
        'token=""\n'
        'while [ $# -gt 0 ]; do\n'
        '  case "$1" in\n'
        '    -o) out_file="$2"; shift 2 ;;\n'
        '    --env) if [[ "$2" == FLUX_REGISTER_ONLY_ACK_TOKEN=* ]]; then token="${2#*=}"; fi; shift 2 ;;\n'
        '    *) shift ;;\n'
        '  esac\n'
        'done\n'
        'if [ -n "$out_file" ] && [ -n "$token" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$token" > "$out_file"\n'
        'fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    shim_path.chmod(0o755)
    return shim_path


def make_minimal_portfile(version: str, rmd160: str = '0' * 40, sha256: str = '0' * 64, size: int = 123) -> str:
    return (
        'PortSystem          1.0\n'
        'PortGroup           github 1.0\n'
        f'github.setup        xykong flux-markdown {version} v\n'
        'checksums           \\\n'
        f'                    rmd160  {rmd160} \\\n'
        f'                    sha256  {sha256} \\\n'
        f'                    size    {size}\n'
    )


class Round17ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B17-01: Feed-only recovery after tag -> separate Portfile commit -> unrelated master commit

    def test_b17_01_feed_only_recovery_with_separate_portfile_commit_and_unrelated_master_commit(self):
        spec = importlib.util.spec_from_file_location('rm_mod_r17', ROOT / 'scripts/release-manifest.py')
        rm_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rm_mod)

        with tempfile.TemporaryDirectory(prefix='flux-b17-01-') as d:
            tmp = Path(d)
            origin = tmp / 'origin.git'
            subprocess.run(['git', 'init', '--bare', '-b', 'master', str(origin)], check=True, env=clean_git_env(), capture_output=True)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', str(origin))
            # Use canonical origin URL validation bypass via local bare origin? No, test publish-release.sh via release-manifest + write-appcast + full script?
            # Verify BOTH release-manifest.py verify --history-commit <tag> --feed-base <origin/master> AND publish-release.sh --feed-only!
            (repo / 'scripts').mkdir()
            for name in ('release-manifest.py', 'write-appcast-item.py', 'verify-ed25519.py', 'release-repo-guard.sh', 'publish-release.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            import base64 as _b64, http.server as _hs, threading as _th
            _rfc_msg = bytes.fromhex('72')
            _rfc_pub = _b64.b64encode(bytes.fromhex('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c')).decode('ascii')
            _rfc_sig = _b64.b64encode(bytes.fromhex('92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00')).decode('ascii')
            (repo / 'Sources/Markdown').mkdir(parents=True, exist_ok=True)
            (repo / 'Sources/Markdown/Info.plist').write_bytes(plistlib.dumps({
                'SUPublicEDKey': _rfc_pub,
                'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
            }))
            # Patch canonical origin URL check BEFORE committing so repo stays clean for publish-release.sh!
            guard_p = repo / 'scripts/release-repo-guard.sh'
            guard_p.write_text(
                guard_p.read_text(encoding='utf-8').replace(
                    'verify_origin_matches_target_repo() {',
                    'verify_origin_matches_target_repo() { return 0; }\n_orig_verify_origin_matches_target_repo() {',
                ),
                encoding='utf-8',
            )
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (repo / 'scripts/update-homebrew-cask.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/update-homebrew-cask.sh').chmod(0o755)
            (repo / 'scripts/generate-appcast.sh').write_text(
                '#!/bin/bash\nset -euo pipefail\n'
                'python3 scripts/write-appcast-item.py appcast.xml 1.2.3 <<\'XML\'\n'
                '    <item>\n'
                '      <title>Version 1.2.3</title>\n'
                '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>\n'
                '      <pubDate>Wed, 23 Dec 2026 00:00:00 +0000</pubDate>\n'
                '      <description><![CDATA[<p>Fix feed-only</p>]]></description>\n'
                '      <sparkle:version>3</sparkle:version>\n'
                '      <sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>\n'
                '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                f'      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" length="{len(_rfc_msg)}" type="application/octet-stream" sparkle:edSignature="{_rfc_sig}"/>\n'
                '    </item>\n'
                'XML\n',
                encoding='utf-8',
            )
            (repo / 'scripts/generate-appcast.sh').chmod(0o755)

            # Tag commit v1.2.3 has OLD Portfile (1.2.2) — exactly how scripts/release.sh prepares a release!
            (repo / 'macports').mkdir()
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n- Fix feed-only\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(make_minimal_portfile('1.2.2'), encoding='utf-8')
            (repo / 'appcast.xml').write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '  <channel>\n'
                '    <title>FluxMarkdown</title>\n'
                '    <language>en</language>\n\n'
                '    <item>\n'
                '      <title>Version 1.2.2</title>\n'
                '      <sparkle:version>2</sparkle:version>\n'
                '      <sparkle:shortVersionString>1.2.2</sparkle:shortVersionString>\n'
                '      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.2/FluxMarkdown.dmg" length="10" type="application/octet-stream" sparkle:edSignature="old=="/>\n'
                '    </item>\n'
                '  </channel>\n'
                '</rss>\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)
            tag_oid = git_run(repo, 'rev-parse', 'refs/tags/v1.2.3')

            # Prepare artifacts + separate Portfile commit (exact release.sh sequence!)
            art = repo / 'build/artifacts/v1.2.3'
            art.mkdir(parents=True)
            dmg = art / 'FluxMarkdown.dmg'
            dmg.write_bytes(_rfc_msg)
            tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            tar_bytes = b'TARBALL-BYTES-123'
            tar.write_bytes(tar_bytes)
            notes = repo / 'release_notes_tmp.md'
            notes_bytes = b'## 1.2.3\n- Fix feed-only\n'
            notes.write_bytes(notes_bytes)
            vnotes = repo / 'build/artifacts/release-notes-v1.2.3.md'
            vnotes.write_bytes(notes_bytes)
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'commit': tag_commit,
                'tag_oid': tag_oid,
                'notes_path': 'build/artifacts/release-notes-v1.2.3.md',
                'notes_sha256': hashlib.sha256(notes_bytes).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }), encoding='utf-8')

            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd = rm_mod.compute_rmd160(tar_bytes)
            (repo / 'macports/Portfile').write_text(
                make_minimal_portfile('1.2.3', tar_rmd, tar_sha, len(tar_bytes)),
                encoding='utf-8',
            )
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): update Portfile checksums for v1.2.3')
            portfile_commit = git_run(repo, 'rev-parse', 'HEAD')

            # Write manifest against portfile_commit (exact release.sh line 1047!)
            r_wr = subprocess.run(
                [sys.executable, 'scripts/release-manifest.py', 'write', '--target-commit', portfile_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_wr.returncode, 0, r_wr.stderr)
            manifest = json.loads((repo / 'build/artifacts/release-manifest-v1.2.3.json').read_text(encoding='utf-8'))
            self.assertEqual(manifest.get('portfile_commit'), portfile_commit)

            # Now land an unrelated commit on master and push both master & tag to origin!
            (repo / 'README.md').write_text('# Unrelated post-release commit\n', encoding='utf-8')
            git_run(repo, 'add', 'README.md')
            git_run(repo, 'commit', '-m', 'docs: unrelated commit after GitHub release')
            unrelated_head = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'push', 'origin', 'master', 'v1.2.3')

            # Verify --history-commit <tag> --feed-base <origin/master> succeeds (previously failed on old 1.2.2 Portfile!)
            r_vf = subprocess.run(
                [sys.executable, 'scripts/release-manifest.py', 'verify', '--history-commit', tag_commit, '--feed-base', unrelated_head],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_vf.returncode, 0, f'B17-01: feed-only verify must read prepared Portfile commit: {r_vf.stderr}')

            # Run full publish-release.sh --feed-only with mock gh!
            tools = tmp / 'tools'
            tools.mkdir()
            dmg_sha = hashlib.sha256(_rfc_msg).hexdigest()
            rel_api_json = json.dumps({
                'id': 555,
                'tag_name': 'v1.2.3',
                'draft': False,
                'prerelease': False,
                'body': '## 1.2.3\n- Fix feed-only\n',
                'assets': [
                    {'id': 101, 'name': 'FluxMarkdown.dmg', 'state': 'uploaded', 'size': len(_rfc_msg), 'digest': f'sha256:{dmg_sha}'},
                    {'id': 102, 'name': 'FluxMarkdown-1.2.3-macports-source.tar.gz', 'state': 'uploaded', 'size': len(tar_bytes), 'digest': f'sha256:{tar_sha}'},
                ],
            })
            (tools / 'gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ]; then\n'
                f'  if [[ "$*" == *"releases/assets/101"* ]]; then cat "{dmg}"; exit 0; fi\n'
                f'  if [[ "$*" == *"releases/assets/102"* ]]; then cat "{tar}"; exit 0; fi\n'
                f'  if [[ "$*" == *"releases/555"* ]]; then printf \'%s\\n\' \'{rel_api_json}\'; exit 0; fi\n'
                f'  if [[ "$*" == *".full_name"* ]]; then echo "xykong/flux-markdown"; else echo \'{{"full_name":"xykong/flux-markdown","permissions":{{"push":true}}}}\'; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  echo \'{{"databaseId":555,"tagName":"v1.2.3","isDraft":false,"isPrerelease":false,"body":"## 1.2.3\\n- Fix feed-only\\n","assets":[{{"name":"FluxMarkdown.dmg","digest":"sha256:{dmg_sha}"}},{{"name":"FluxMarkdown-1.2.3-macports-source.tar.gz","digest":"sha256:{tar_sha}"}}]}}\'\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            class _OriginFeedHandler(_hs.BaseHTTPRequestHandler):
                def do_GET(self):
                    if self.path.startswith('/releases/download/'):
                        asset_name = self.path.rstrip('/').split('/')[-1]
                        asset_map = {'FluxMarkdown.dmg': dmg, 'FluxMarkdown-1.2.3-macports-source.tar.gz': tar}
                        asset_p = asset_map.get(asset_name)
                        if asset_p and asset_p.is_file():
                            body = asset_p.read_bytes()
                            self.send_response(200)
                            self.send_header('Content-Length', str(len(body)))
                            self.end_headers()
                            self.wfile.write(body)
                        else:
                            self.send_response(404)
                            self.end_headers()
                        return
                    try:
                        body = subprocess.check_output(['git', 'show', 'refs/heads/master:appcast.xml'], cwd=origin, env=clean_git_env())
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
            _httpd = _hs.ThreadingHTTPServer(('127.0.0.1', 0), _OriginFeedHandler)
            _httpd.daemon_threads = True
            _th.Thread(target=_httpd.serve_forever, daemon=True).start()
            _fport = _httpd.server_address[1]
            (tools / 'curl').write_text(
                '#!/bin/bash\nargs=()\nfor a in "$@"; do\n'
                f'  if [ "$a" = "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml" ]; then args+=("http://127.0.0.1:{_fport}/appcast.xml");\n'
                f'  elif [[ "$a" == https://github.com/xykong/flux-markdown/releases/download/* ]]; then rel="${{a#https://github.com/xykong/flux-markdown}}"; args+=("http://127.0.0.1:{_fport}${{rel}}");\n'
                '  else args+=("$a"); fi\n'
                'done\nexec /usr/bin/curl "${args[@]}"\n',
                encoding='utf-8',
            )
            (tools / 'curl').chmod(0o755)
            try:
                r_pub = subprocess.run(
                    ['/bin/bash', 'scripts/publish-release.sh', '--feed-only'],
                    cwd=repo,
                    env=clean_git_env(
                        PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                        FLUX_SPARKLE_FEED_RETRIES='1',
                        FLUX_SPARKLE_FEED_RETRY_DELAY='0',
                    ),
                    capture_output=True, text=True, timeout=25,
                )
            finally:
                _httpd.shutdown()
                _httpd.server_close()
            self.assertEqual(r_pub.returncode, 0, f'B17-01: publish-release.sh --feed-only must succeed:\n{r_pub.stdout}\n{r_pub.stderr}')
            remote_head = git_run(origin, 'rev-parse', 'refs/heads/master')
            self.assertNotEqual(remote_head, unrelated_head, 'Sparkle appcast commit must have been pushed to origin/master')
            pushed_appcast = git_run(origin, 'show', f'{remote_head}:appcast.xml')
            self.assertIn('<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>', pushed_appcast)

    # MARK: - B17-02, B17-12, B17-30: Bounded hdiutil attach/imageinfo, device tracking without mountpoint, create_dmg retention

    def test_b17_02_b17_12_b17_30_bounded_hdiutil_device_tracking_and_create_dmg_preservation(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-02-') as d:
            tmp = Path(d)
            fake_dmg = tmp / 'FluxMarkdown.dmg'
            fake_dmg.write_bytes(b'FAKE-DMG-CONTENT')

            # 1. B17-02: Stalled `hdiutil attach` in verify-release-entitlements.sh times out cleanly & reaps stub!
            t1 = tmp / 'tools1'
            t1.mkdir()
            pid_file1 = tmp / 'attach1.pid'
            (t1 / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "attach" ]; then echo $$ > "{pid_file1}"; exec /bin/sleep 30; fi\n'
                f'if [ "$1" = "info" ]; then echo \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\'; exit 0; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (t1 / 'hdiutil').chmod(0o755)
            t0 = time.monotonic()
            r1 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify-release-entitlements.sh'), '--expected-version', '1.2.3', str(fake_dmg)],
                env=clean_git_env(PATH=f'{t1}:/usr/bin:/bin:/usr/sbin:/sbin', FLUX_HDIUTIL_CMD_TIMEOUT='0.5', FLUX_DMG_DETACH_BUDGET='2'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertLess(time.monotonic() - t0, 6.0)
            self.assertIn('Timed out attaching DMG', r1.stderr)
            p1 = int(pid_file1.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(p1, 0)

            # 2. B17-02: Stalled `hdiutil imageinfo` in update-homebrew-cask.sh times out cleanly & reaps stub!
            proj2 = tmp / 'proj2'
            (proj2 / 'scripts/homebrew').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', proj2 / 'scripts/update-homebrew-cask.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', proj2 / 'scripts/release-repo-guard.sh')
            shutil.copy2(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', proj2 / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (proj2 / '.version').write_text('1.2.3\n', encoding='utf-8')
            tap = tmp / 'tap'
            tap.mkdir()
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "a"\nend\n', encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "a"\nend\n', encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')
            t2 = tmp / 'tools2'
            t2.mkdir()
            pid_file2 = tmp / 'imginfo.pid'
            (t2 / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "imageinfo" ]; then echo $$ > "{pid_file2}"; exec /bin/sleep 30; fi\n'
                f'if [ "$1" = "info" ]; then echo \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\'; exit 0; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (t2 / 'hdiutil').chmod(0o755)
            t0 = time.monotonic()
            r2 = subprocess.run(
                ['/bin/bash', str(proj2 / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=proj2,
                env=clean_git_env(
                    PATH=f'{t2}:/usr/bin:/bin:/usr/sbin:/sbin',
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                    FLUX_DMG_PATH=str(fake_dmg),
                    FLUX_EXPECTED_DMG_SHA256=hashlib.sha256(b'FAKE-DMG-CONTENT').hexdigest(),
                    FLUX_HDIUTIL_CMD_TIMEOUT='0.5',
                    FLUX_DMG_DETACH_BUDGET='2',
                ),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r2.returncode, 124, r2.stderr)
            self.assertLess(time.monotonic() - t0, 6.0)
            p2 = int(pid_file2.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(p2, 0)

            # 3. B17-12: Partial attach returns a dev-entry (/dev/disk99) with NO mount-point and vanishes mount dir ->
            # verify-release-entitlements.sh cleanup MUST STILL detach /dev/disk99!
            t3 = tmp / 'tools3'
            t3.mkdir()
            detach_log = tmp / 'detach.log'
            state_file = tmp / 'dev99.attached'
            (t3 / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  shift; img="$1"; shift\n'
                f'  mp=""\n'
                f'  while [ $# -gt 0 ]; do if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi; done\n'
                f'  [ -n "$mp" ] && rmdir "$mp" 2>/dev/null || true\n'
                f'  printf "%s" "$img" > "{state_file}"\n'
                f'  cat <<EOF\n'
                f'<?xml version="1.0" encoding="UTF-8"?>\n'
                f'<plist version="1.0"><dict><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk99</string></dict></array></dict></plist>\n'
                f'EOF\n'
                f'  exit 1\n'
                f'fi\n'
                f'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "{state_file}" ]; then\n'
                f'    img=$(cat "{state_file}")\n'
                f'    cat <<EOF\n'
                f'<?xml version="1.0" encoding="UTF-8"?>\n'
                f'<plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>$img</string><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk99</string></dict></array></dict></array></dict></plist>\n'
                f'EOF\n'
                f'  else\n'
                f'    echo \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\'\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then\n'
                f'  echo "$*" >> "{detach_log}"\n'
                f'  if [[ "$*" == *"/dev/disk99"* ]]; then rm -f "{state_file}"; exit 0; fi\n'
                f'  exit 1\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (t3 / 'hdiutil').chmod(0o755)
            r3 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify-release-entitlements.sh'), '--expected-version', '1.2.3', str(fake_dmg)],
                env=clean_git_env(PATH=f'{t3}:/usr/bin:/bin:/usr/sbin:/sbin', FLUX_HDIUTIL_CMD_TIMEOUT='3', FLUX_DMG_DETACH_BUDGET='5'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r3.returncode, 0)
            self.assertTrue(detach_log.is_file(), 'B17-12: Cleanup must detach /dev/disk99 even when mountpoint vanished')
            self.assertIn('/dev/disk99', detach_log.read_text(encoding='utf-8'))
            self.assertFalse(state_file.exists(), 'B17-12: /dev/disk99 must be detached before exit')

            # 4. B17-30: create_dmg.sh attach failure prints preserved staged DMG path AND that path STILL exists after exit!
            proj4 = tmp / 'proj4'
            (proj4 / 'scripts').mkdir(parents=True)
            (proj4 / 'assets/dmg').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_dmg.sh', proj4 / 'scripts/create_dmg.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', proj4 / 'scripts/release-repo-guard.sh')
            (proj4 / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (proj4 / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (proj4 / 'scripts/install-flux-markdown.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (proj4 / 'scripts/install-flux-markdown.sh').chmod(0o755)
            (proj4 / 'assets/dmg/background@2x.png').write_bytes(b'PNG')
            (proj4 / 'assets/dmg/background.tiff').write_bytes(b'TIFF')
            (proj4 / '.version').write_text('1.2.3\n', encoding='utf-8')
            t4 = tmp / 'tools4'
            t4.mkdir()
            (t4 / 'create-dmg').write_text(
                '#!/bin/bash\n'
                'args=("$@")\n'
                'out="${args[$(( ${#args[@]} - 2 ))]}"\n'
                'printf "STAGED-DMG-FOR-INSPECTION" > "$out"\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (t4 / 'create-dmg').chmod(0o755)
            (t4 / 'hdiutil').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "attach" ]; then exit 7; fi\n'
                'if [ "$1" = "info" ]; then echo \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\'; exit 0; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (t4 / 'hdiutil').chmod(0o755)
            staged_app = make_disposable_app(tmp / 'App/FluxMarkdown.app', version='1.2.3', build='3')
            out_dmg = tmp / 'out/FluxMarkdown.dmg'
            out_dmg.parent.mkdir()
            r4 = subprocess.run(
                ['/bin/bash', str(proj4 / 'scripts/create_dmg.sh'), '--output', str(out_dmg)],
                cwd=proj4,
                env=clean_git_env(
                    PATH=f'{t4}:/usr/bin:/bin:/usr/sbin:/sbin',
                    RELEASE_HOLDING_LOCK='1',
                    RELEASE_APP_PATH=str(staged_app),
                    FLUX_HDIUTIL_CMD_TIMEOUT='3',
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r4.returncode, 7, r4.stderr)
            m = re.search(r'preserving staged image at (\S+)', r4.stderr)
            self.assertIsNotNone(m, f'B17-30: Expected preserved path in stderr:\n{r4.stderr}')
            preserved_path = Path(m.group(1))
            self.assertTrue(preserved_path.is_file(), f'B17-30: Printed recovery path must still exist after exit: {preserved_path}')
            shutil.rmtree(preserved_path.parent, ignore_errors=True)

    # MARK: - B17-03: Switching installers during rollback preserves foreign TXN byte-for-byte intact

    def test_b17_03_switching_installers_during_rollback_preserves_txn_byte_for_byte(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-03-') as d:
            tmp = Path(d)
            src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new')
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            for nm in ('qlmanage', 'duti'):
                (tools / nm).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                (tools / nm).chmod(0o755)
            make_strict_open_shim(tools / 'open')

            # Order A: dev rollback TXN pending -> vendor installer MUST refuse and leave TXN byte-for-byte identical!
            apps_a = tmp / 'apps-a'
            apps_a.mkdir()
            existing_a = make_disposable_app(apps_a / 'FluxMarkdown.app', marker='prior-a')
            st_a = os.lstat(existing_a)
            dev_txn_bytes = (json.dumps({
                'schema_version': 2,
                'writer': 'dev',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(existing_a),
                'backup': str(apps_a / '.flux-dev-install.old/previous.app'),
                'backup_id': f'{st_a.st_dev}:{st_a.st_ino}',
                'rollback_slot': '',
                'staged_id': '9:9',
                'bundle_pending': False,
                'reregister_pending': False,
                'ql_prefs_pending': True,
                'ql_election_pending': True,
                'ql_prefs_snapshot': str(tmp / 'dev-snap.json'),
                'ql_prefs_write_marker': str(tmp / 'dev-marker.json'),
                'ql_election_write_marker': str(tmp / 'dev-elec.json'),
                'user_uid': str(os.getuid()),
            }, sort_keys=True) + '\n').encode('utf-8')
            txn_a = apps_a / '.flux-install.txn.json'
            txn_a.write_bytes(dev_txn_bytes)
            r_vendor = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps_a)],
                env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin', FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_vendor.returncode, 0)
            self.assertIn('belongs to installer writer dev', r_vendor.stderr)
            self.assertEqual(txn_a.read_bytes(), dev_txn_bytes, 'B17-03: Vendor installer must preserve dev TXN byte-for-byte')

            # Order B: vendor rollback TXN pending -> dev installer MUST refuse and leave TXN byte-for-byte identical!
            apps_b = tmp / 'apps-b'
            apps_b.mkdir()
            existing_b = make_disposable_app(apps_b / 'FluxMarkdown.app', marker='prior-b')
            st_b = os.lstat(existing_b)
            vendor_txn_bytes = (json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(existing_b),
                'backup': str(apps_b / '.flux-install.old/previous.app'),
                'backup_id': f'{st_b.st_dev}:{st_b.st_ino}',
                'rollback_slot': '',
                'staged_id': '9:9',
                'bundle_pending': False,
                'reregister_pending': False,
                'ql_prefs_pending': True,
                'ql_election_pending': True,
                'ql_work_dir': str(apps_b / '.flux-install.old'),
                'ql_change_ledger': str(apps_b / '.flux-install.old/ql-changes.json'),
                'user_uid': str(os.getuid()),
            }, sort_keys=True) + '\n').encode('utf-8')
            txn_b = apps_b / '.flux-install.txn.json'
            txn_b.write_bytes(vendor_txn_bytes)
            r_dev = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                cwd=ROOT,
                env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin', FLUX_INSTALL_APPDIR=str(apps_b), FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_dev.returncode, 0)
            self.assertIn("belongs to installer writer 'vendor'", r_dev.stderr)
            self.assertEqual(txn_b.read_bytes(), vendor_txn_bytes, 'B17-03: Dev installer must preserve vendor TXN byte-for-byte')

    # MARK: - B17-04: Both installers persist forward placement+registration TXN and roll back after SIGKILL

    def test_b17_04_both_installers_recover_from_hard_stop_after_placement_before_registration(self):
        for installer in ('dev', 'vendor'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b17-04-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                target = make_disposable_app(apps / 'FluxMarkdown.app', marker='original-good')
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
                elec_state = tmp / 'elec.state'
                elec_state.write_text('disabled', encoding='utf-8')
                pk_shim = tmp / 'pk'
                pk_shim.write_text(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "-m" ]; then\n'
                    f'  st=$(cat "{elec_state}")\n'
                    f'  if [ "$st" = "enabled" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {target}/Contents/PlugIns/MarkdownPreview.appex";\n'
                    f'  else echo "-    com.xykong.Markdown.QuickLook(1.2.3) Path = {target}/Contents/PlugIns/MarkdownPreview.appex"; fi\n'
                    f'  exit 0\n'
                    f'fi\n'
                    f'if [ "$1" = "-e" ] && [ "$2" = "use" ]; then echo "enabled" > "{elec_state}"; exit 0; fi\n'
                    f'if [ "$1" = "-e" ] && [ "$2" = "ignore" ]; then echo "disabled" > "{elec_state}"; exit 0; fi\n'
                    f'exit 0\n',
                    encoding='utf-8',
                )
                pk_shim.chmod(0o755)
                noop = tmp / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)
                tools = tmp / 'tools'
                tools.mkdir()
                for nm in ('qlmanage', 'duti'):
                    (tools / nm).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                    (tools / nm).chmod(0o755)

                # First attempt: after placement + QL election/prefs mutation, SIGKILL the installer parent!
                parent_pid_marker = tmp / 'kill-triggered'
                if installer == 'dev':
                    # open kills its parent (install.sh) after placement, pluginkit -e use, and defaults write!
                    (tools / 'open').write_text(
                        f'#!/bin/bash\n'
                        f'touch "{parent_pid_marker}"\n'
                        f'p=$(ps -o ppid= -p $$ | tr -d " ")\n'
                        f'gp=$(ps -o ppid= -p "$p" | tr -d " ")\n'
                        f'kill -KILL "$gp" "$p" 2>/dev/null || true\n'
                        f'sleep 1\n',
                        encoding='utf-8',
                    )
                    (tools / 'open').chmod(0o755)
                    src1 = make_disposable_app(tmp / 'src1/FluxMarkdown.app', marker='unconfirmed-new')
                    cmd1 = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src1)]
                else:
                    src1 = make_disposable_app(
                        tmp / 'src1/FluxMarkdown.app',
                        marker='unconfirmed-new',
                        exe_body=(
                            '#!/bin/bash\n'
                            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                            f'printf \'{{"hasPreDisplayOrder":true,"preDisplayOrder":["com.other.QL"],"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook","com.other.QL"],"hasPreUserHasOrdered":true,"preUserHasOrdered":false,"wroteUserHasOrdered":true,"writtenUserHasOrdered":true,"wrotePluginElection":true,"priorPluginElection":"disabled","pluginElectionRollbackState":"pending"}}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                            f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.other.QL\n'
                            f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                            f'echo "enabled" > "{elec_state}"\n'
                            f'touch "{parent_pid_marker}"\n'
                            'p=$(ps -o ppid= -p $$ | tr -d " ")\n'
                            'gp=$(ps -o ppid= -p "$p" | tr -d " ")\n'
                            'kill -KILL "$gp" "$p" 2>/dev/null || true\n'
                            'sleep 1\n'
                        ),
                    )
                    cmd1 = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src1), '--appdir', str(apps)]

                base_env = clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_shim),
                )
                r1 = subprocess.run(cmd1, cwd=ROOT, env=base_env, capture_output=True, text=True, timeout=25)
                self.assertNotEqual(r1.returncode, 0)
                self.assertTrue(parent_pid_marker.exists(), f'{installer}: kill trigger did not run')
                # Unconfirmed new bundle is at target, QL election & prefs were mutated, AND forward TXN persists!
                self.assertEqual((target / 'Contents/Resources/marker').read_text(encoding='utf-8'), 'unconfirmed-new')
                self.assertEqual(elec_state.read_text(encoding='utf-8').strip(), 'enabled')
                self.assertTrue((apps / '.flux-install.txn.json').is_file(), f'{installer}: B17-04 forward TXN must persist until commit')

                # Second attempt fails early (bad target/failing open) -> reconcile MUST first restore
                # original-good bundle, original QL prefs, and original disabled election BEFORE new install!
                if installer == 'dev':
                    (tools / 'open').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
                    (tools / 'open').chmod(0o755)
                    src2 = make_disposable_app(tmp / 'src2/FluxMarkdown.app', marker='attempt2-fail')
                    cmd2 = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src2)]
                else:
                    src2 = make_disposable_app(
                        tmp / 'src2/FluxMarkdown.app',
                        marker='attempt2-fail',
                        exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 42\n',
                    )
                    cmd2 = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src2), '--appdir', str(apps)]

                r2 = subprocess.run(cmd2, cwd=ROOT, env=base_env, capture_output=True, text=True, timeout=25)
                self.assertEqual(r2.returncode, 42, r2.stderr)
                self.assertEqual((target / 'Contents/Resources/marker').read_text(encoding='utf-8'), 'original-good',
                                 f'{installer}: B17-04 must restore original-good, NOT snapshot unconfirmed-new!')
                self.assertEqual(plistlib.loads(prefs.read_bytes())['displayOrder'], ['com.other.QL'])
                self.assertEqual(elec_state.read_text(encoding='utf-8').strip(), 'disabled')
                self.assertFalse((apps / '.flux-install.txn.json').exists())

    # MARK: - B17-05: Interrupting vendor rollback replay with SIGTERM never deletes prior work directory

    def test_b17_05_vendor_sigterm_during_rollback_replay_preserves_prior_work_dir(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-05-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            target = make_disposable_app(apps / 'FluxMarkdown.app', marker='restored-v1')
            st_t = os.lstat(target)
            prior_work = apps / '.flux-install.prior123'
            prior_work.mkdir()
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.xykong.Markdown.QuickLook', 'com.other.QL'], 'userHasOrdered': True}))
            (prior_work / 'ql-domain-before.plist').write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            ledger = prior_work / 'ql-changes.json'
            ledger.write_text(json.dumps({
                'hasPreDisplayOrder': True,
                'preDisplayOrder': ['com.other.QL'],
                'wroteDisplayOrder': True,
                'writtenDisplayOrder': ['com.xykong.Markdown.QuickLook', 'com.other.QL'],
                'hasPreUserHasOrdered': True,
                'preUserHasOrdered': False,
                'wroteUserHasOrdered': True,
                'writtenUserHasOrdered': True,
                'wrotePluginElection': False,
                'pluginElectionRollbackState': 'not-needed',
            }), encoding='utf-8')
            txn = apps / '.flux-install.txn.json'
            txn.write_text(json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'rollback',
                'initial_target_state': 'present',
                'target': str(target),
                'backup': str(prior_work / 'previous.app'),
                'backup_id': f'{st_t.st_dev}:{st_t.st_ino}',
                'rollback_slot': '',
                'staged_id': '9:9',
                'bundle_pending': False,
                'reregister_pending': False,
                'ql_prefs_pending': True,
                'ql_election_pending': False,
                'ql_work_dir': str(prior_work),
                'ql_change_ledger': str(ledger),
                'user_uid': str(os.getuid()),
            }) + '\n', encoding='utf-8')

            # Defaults shim pauses briefly on first call so we can deliver SIGTERM during replay!
            entered = tmp / 'defaults.entered'
            slow_defaults = tmp / 'slow-defaults'
            real_defaults_shim = make_defaults_shim(tmp / 'real-defaults', prefs)
            slow_defaults.write_text(
                f'#!/bin/bash\n'
                f'if [ ! -f "{entered}" ]; then\n'
                f'  touch "{entered}"\n'
                f'  sleep 1.2\n'
                f'fi\n'
                f'exec "{real_defaults_shim}" "$@"\n',
                encoding='utf-8',
            )
            slow_defaults.chmod(0o755)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='v2-ok')

            env2 = clean_git_env(
                FLUX_DEFAULTS_BIN=str(slow_defaults),
                FLUX_LSREGISTER_BIN=str(noop),
                FLUX_PLUGINKIT_BIN=str(noop),
                FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='4',
            )
            p2 = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=env2, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            dl = time.monotonic() + 8.0
            while time.monotonic() < dl and not entered.exists():
                time.sleep(0.02)
            self.assertTrue(entered.exists(), 'Attempt 2 did not enter replay defaults call')
            p2.send_signal(signal.SIGTERM)
            _, err2 = p2.communicate(timeout=15)
            self.assertNotEqual(p2.returncode, 0)
            # B17-05: Prior attempt's evidence directory and ledger MUST STILL EXIST!
            self.assertTrue(prior_work.is_dir(), f'B17-05: SIGTERM during replay deleted prior work dir! stderr={err2}')
            self.assertTrue(ledger.is_file(), 'B17-05: Ledger inside prior work dir must survive SIGTERM')
            self.assertTrue(txn.is_file(), 'B17-05: Pending TXN must survive SIGTERM')

            # Attempt 3 with fast defaults succeeds completely!
            env3 = clean_git_env(FLUX_DEFAULTS_BIN=str(real_defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop))
            r3 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=env3, capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertFalse(txn.exists())
            self.assertEqual(plistlib.loads(prefs.read_bytes())['displayOrder'], ['com.other.QL'])

    # MARK: - B17-06: Staged frozen-validation layout passes positive AND catches negative asset-closure

    def test_b17_06_issue64_frozen_asset_closure_positive_and_negative_staged_layout(self):
        dist = ROOT / 'web-renderer/dist'
        if not (dist / 'index.html').is_file():
            self.skipTest('web-renderer/dist not built')
        script_text = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        m = re.search(r"<<'PY_PIN'\n(.*?)\nPY_PIN", script_text, re.S)
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory(prefix='flux-b17-06-') as d:
            out = Path(d)
            frozen_dir = out / 'frozen-validation'
            r_pin = subprocess.run(
                [sys.executable, '-', str(out), str(frozen_dir)],
                cwd=ROOT, input=m.group(1), text=True, capture_output=True, timeout=20,
            )
            self.assertEqual(r_pin.returncode, 0, r_pin.stderr)
            frozen_dist = out / 'frozen-dist'
            shutil.copytree(dist, frozen_dist)
            closure_script = frozen_dir / 'scripts/issue64/asset-closure.py'
            frozen_renderer = frozen_dir / 'web-renderer'

            # Positive check using actual staged frozen layout (both explicit --renderer-dir AND derived parents[2]!)
            for extra in ([], ['--renderer-dir', str(frozen_renderer)]):
                r_pos = subprocess.run(
                    [sys.executable, str(closure_script), *extra, str(frozen_dist)],
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r_pos.returncode, 0, f'B17-06 positive closure failed ({extra}): {r_pos.stderr}')
                data = json.loads(r_pos.stdout)
                self.assertGreater(len(data['modules']), 0)

            # Negative check: delete one double-struck-* glyph module -> must fail with Missing or escaping bundled resource!
            fault_dist = out / 'missing-glyph'
            shutil.copytree(frozen_dist, fault_dist)
            missing = next(n for n in data['modules'] if Path(n).name.startswith('double-struck-'))
            (fault_dist / missing).unlink()
            r_neg = subprocess.run(
                [sys.executable, str(closure_script), '--renderer-dir', str(frozen_renderer), str(fault_dist)],
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_neg.returncode, 0)
            self.assertIn('Missing or escaping bundled resource', r_neg.stderr)

    # MARK: - B17-07: Post-failure evidence collector bounds hung and oversized helpers and finishes

    def test_b17_07_collect_update_evidence_bounds_hung_and_oversized_helpers(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-07-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            hung_pid = tmp / 'hung-log.pid'
            hung_log = tmp / 'hung-log'
            hung_log.write_text(f'#!/bin/bash\necho $$ > "{hung_pid}"\nexec /bin/sleep 30\n', encoding='utf-8')
            hung_log.chmod(0o755)
            flood_pgrep = tmp / 'flood-pgrep'
            flood_pgrep.write_text('#!/bin/bash\nexec /usr/bin/yes "FLOOD-LINE-1234567890"\n', encoding='utf-8')
            flood_pgrep.chmod(0o755)
            fast_ok = tmp / 'fast-ok'
            fast_ok.write_text('#!/bin/bash\necho "ok"\n', encoding='utf-8')
            fast_ok.chmod(0o755)

            out_parent = tmp / 'evidence'
            out_parent.mkdir()
            t0 = time.monotonic()
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/collect-update-evidence.sh'), str(app), str(out_parent)],
                env=clean_git_env(
                    FLUX_EVIDENCE_CMD_TIMEOUT_SEC='0.5',
                    FLUX_EVIDENCE_MAX_OUTPUT_BYTES='2048',
                    FLUX_LOG_BIN=str(hung_log),
                    FLUX_PGREP_BIN=str(flood_pgrep),
                    FLUX_CODESIGN_BIN=str(fast_ok),
                ),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertLess(elapsed, 8.0, 'B17-07: Collector must complete promptly despite hung/flooding tools')
            self.assertIn('Evidence saved locally:', r.stdout)
            ev_dir = next(out_parent.glob('flux-update-evidence.*'))
            checks = (ev_dir / 'checks.txt').read_text(encoding='utf-8')
            self.assertIn('update-log exit=124 timedOut=true truncated=false', checks)
            self.assertIn('processes exit=141 timedOut=false truncated=true', checks)
            self.assertLessEqual((ev_dir / 'processes.txt').stat().st_size, 2048)
            hp = int(hung_pid.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(hp, 0)

    # MARK: - B17-08: verify_truncation reaps long-lived qlmanage even when initial ps returns empty

    def test_b17_08_verify_truncation_reaps_qlmanage_when_initial_ps_unavailable(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-08-') as d:
            tmp = Path(d)
            big_md = tmp / 'big.md'
            big_md.write_bytes(b'# Big\n' + b'x' * (3 * 1024 * 1024))
            ql_pid_file = tmp / 'ql-child.pid'
            ql_shim = tmp / 'qlmanage'
            ql_shim.write_text(f'#!/bin/bash\necho $$ > "{ql_pid_file}"\nexec /bin/sleep 60\n', encoding='utf-8')
            ql_shim.chmod(0o755)
            log_shim = tmp / 'log'
            log_shim.write_text(
                '#!/bin/bash\n'
                'pred=""\n'
                'while [ $# -gt 0 ]; do if [ "$1" = "--predicate" ]; then pred="$2"; shift 2; else shift; fi; done\n'
                'tok=$(printf "%s" "$pred" | sed -E \'s/.*CONTAINS "([^"]+)".*/\\1/\')\n'
                'now_ts=$(/bin/date "+%Y-%m-%d %H:%M:%S")\n'
                'echo "$now_ts.000000 +0800 MarkdownPreview[123:456] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=$tok attempt=11111111-1111-1111-1111-111111111111 truncated=true readLimit=2097152 fileSize=3145734"\n'
                'sleep 3\n'
                'exit 0\n',
                encoding='utf-8',
            )
            log_shim.chmod(0o755)
            # PS shim returns empty for ALL lstart/ppid identity queries (leaving QL_LSTART empty!),
            # while delegating `stat=` queries to real /bin/ps so wait_bounded sees normal process exit!
            start_ts = time.monotonic()
            ps_shim = tmp / 'ps'
            ps_shim.write_text(
                '#!/bin/bash\n'
                'if [[ "$*" == *"stat="* ]]; then exec /bin/ps "$@"; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            ps_shim.chmod(0o755)

            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big_md)],
                env=clean_git_env(
                    FLUX_QLMANAGE_BIN=str(ql_shim),
                    FLUX_LOG_BIN=str(log_shim),
                    FLUX_PS_BIN=str(ps_shim),
                    FLUX_TRUNCATION_PREVIEW_WAIT='1',
                    FLUX_TRUNCATION_QL_MAX_LIFE='10',
                    FLUX_TRUNCATION_LOG_MAX_LIFE='10',
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r.returncode, 0, f'{r.stdout}\n{r.stderr}')
            self.assertLess(time.monotonic() - start_ts, 12.0)
            qpid = int(ql_pid_file.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(qpid, 0)

    # MARK: - B17-09: Partial version bump exchange (.version swapped, CHANGELOG.md still original) resumes

    def test_b17_09_partial_version_bump_exchange_resumes_and_rejects_actual_edits(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-09-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')

            orig_ver = '1.2.0\n'
            orig_cl = '# Changelog\n\n## [Unreleased]\n- Fix partial bump\n'
            new_ver = '1.3.1\n'
            new_cl = '# Changelog\n\n## [Unreleased]\n\n## [1.3.1] - 2026-12-23\n- Fix partial bump\n'
            (repo / '.version').write_text(orig_ver, encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(orig_cl, encoding='utf-8')
            git_run(repo, 'add', '.version', 'CHANGELOG.md')
            git_run(repo, 'commit', '-m', 'init')
            base_commit = git_run(repo, 'rev-parse', 'HEAD')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            notes_bytes = b'## 1.3.1\n- Fix partial bump\n'
            (art / 'release-notes-v1.3.1.md').write_bytes(notes_bytes)
            (repo / 'release_notes_tmp.md').write_bytes(notes_bytes)
            (art / '.bump-stage-v1.3.1-version').write_text(new_ver, encoding='utf-8')
            (art / '.bump-stage-v1.3.1-changelog').write_text(new_cl, encoding='utf-8')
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
                'notes_path': 'build/artifacts/release-notes-v1.3.1.md',
                'notes_sha256': hashlib.sha256(notes_bytes).hexdigest(),
            }), encoding='utf-8')

            # Extract PY_RESUME_PRECOMMIT block from scripts/release.sh
            rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            m = re.search(r"<<'PY_RESUME_PRECOMMIT'\n(.*?)\nPY_RESUME_PRECOMMIT", rel_src, re.S)
            self.assertIsNotNone(m)
            resume_py = m.group(1)

            # 1. User edit in CHANGELOG.md with swapped .version -> MUST reject without overwriting edits!
            (repo / '.version').write_text(new_ver, encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text(orig_cl + '- My unsaved edit\n', encoding='utf-8')
            r_edit = subprocess.run(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, input=resume_py, env=clean_git_env(), text=True, capture_output=True,
            )
            self.assertNotEqual(r_edit.returncode, 0)
            self.assertIn('My unsaved edit', (repo / 'CHANGELOG.md').read_text(encoding='utf-8'))

            # 2. Provable mixed pair (.version = new, CHANGELOG.md = exact base original) -> MUST complete swap & commit!
            (repo / 'CHANGELOG.md').write_text(orig_cl, encoding='utf-8')
            r_ok = subprocess.run(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, input=resume_py, env=clean_git_env(), text=True, capture_output=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertIn('Completed interrupted .version/CHANGELOG.md exchange', r_ok.stderr)
            self.assertEqual((repo / 'CHANGELOG.md').read_text(encoding='utf-8'), new_cl)
            self.assertEqual(git_run(repo, 'status', '--porcelain', '--untracked-files=no'), '')

    # MARK: - B17-10: Crash after Portfile swap or after tarball replace resumes cleanly

    def test_b17_10_macports_hard_stop_after_each_swap_resumes_cleanly(self):
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        m_res = re.search(r"<<'PY_RESUME_PRECOMMIT'\n(.*?)\nPY_RESUME_PRECOMMIT", rel_src, re.S)
        self.assertIsNotNone(m_res)
        resume_py = m_res.group(1)
        mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
        pyeof_blocks = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", mp_src, re.S)
        self.assertGreaterEqual(len(pyeof_blocks), 2)
        mp_py = pyeof_blocks[-1]

        for kill_flag in ('FLUX_TEST_MACPORTS_KILL_AFTER_PORTFILE_SWAP', 'FLUX_TEST_MACPORTS_KILL_AFTER_TARBALL_REPLACE'):
            with self.subTest(kill_flag=kill_flag), tempfile.TemporaryDirectory(prefix='flux-b17-10-') as d:
                repo = Path(d) / 'repo'
                repo.mkdir()
                git_run(repo, 'init', '-b', 'master')
                git_run(repo, 'config', 'user.email', 't@e.com')
                git_run(repo, 'config', 'user.name', 'T')
                (repo / 'scripts').mkdir()
                shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
                shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
                (repo / 'macports').mkdir()
                (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
                (repo / 'macports/Portfile').write_text(make_minimal_portfile('1.2.2'), encoding='utf-8')
                git_run(repo, 'add', '.')
                git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
                tag_commit = git_run(repo, 'rev-parse', 'HEAD')
                git_run(repo, 'tag', 'v1.2.3', tag_commit)

                art = repo / 'build/artifacts'
                art.mkdir(parents=True)
                (art / 'prep-v1.2.3.json').write_text(json.dumps({
                    'version': '1.2.3', 'tag': 'v1.2.3', 'commit': tag_commit,
                }), encoding='utf-8')
                staged_tar = Path(d) / 'staged.tar.gz'
                staged_tar.write_bytes(b'REAL-MACPORTS-TARBALL-123')
                final_tar = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
                receipt = art / '.portfile-verified-v1.2.3.sha256'
                intent_out = art / '.portfile-export-intent-v1.2.3.json'

                r_kill = subprocess.run(
                    [sys.executable, '-', str(staged_tar), str(final_tar), '1.2.3', str(repo / 'macports/Portfile'), tag_commit],
                    cwd=repo,
                    input=mp_py,
                    env=clean_git_env(
                        FLUX_PORTFILE_DIGEST_OUT=str(receipt),
                        FLUX_PORTFILE_INTENT_OUT=str(intent_out),
                        **{kill_flag: '1'},
                    ),
                    text=True, capture_output=True,
                )
                self.assertEqual(r_kill.returncode, 137)
                self.assertTrue(intent_out.is_file(), f'{kill_flag}: Export intent must persist across hard stop')
                self.assertFalse(receipt.exists(), f'{kill_flag}: Receipt was not written before hard stop')

                # Resume MUST reconcile the interrupted partial state, install tarball + receipt, and commit Portfile!
                r_res = subprocess.run(
                    [sys.executable, '-', '.version', 'CHANGELOG.md'],
                    cwd=repo, input=resume_py, env=clean_git_env(), text=True, capture_output=True,
                )
                self.assertEqual(r_res.returncode, 0, f'{kill_flag} resume failed: {r_res.stderr}')
                self.assertTrue(final_tar.is_file())
                self.assertEqual(final_tar.read_bytes(), b'REAL-MACPORTS-TARBALL-123')
                self.assertTrue(receipt.is_file())
                self.assertFalse(intent_out.exists())
                self.assertEqual(git_run(repo, 'status', '--porcelain', '--untracked-files=no'), '')

    # MARK: - B17-11: Second backup unlink failure does not split Homebrew casks

    def test_b17_11_homebrew_second_backup_unlink_failure_keeps_both_casks_equal(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-11-') as d:
            tmp = Path(d)
            tap = tmp / 'tap'
            tap.mkdir()
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            old_tap = (ROOT.parent / 'homebrew-tap/Casks/flux-markdown.rb')
            old_off = (ROOT.parent / 'homebrew-tap/Drafts/flux-markdown-official.rb')
            if old_tap.is_file() and old_off.is_file():
                tap_body = re.sub(r'version\s+"[^"]+"', 'version "1.0.0"', old_tap.read_text(encoding='utf-8'), count=1)
                off_body = re.sub(r'version\s+"[^"]+"', 'version "1.0.0"', old_off.read_text(encoding='utf-8'), count=1)
            else:
                tap_body = 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n  name "FluxMarkdown"\n  desc "Markdown preview"\n  homepage "https://github.com/xykong/flux-markdown"\n  app "FluxMarkdown.app"\nend\n'
                off_body = tap_body
            (tap / 'Casks/flux-markdown.rb').write_text(tap_body, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(off_body, encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init 1.0.0')

            proj11 = tmp / 'proj11'
            (proj11 / 'scripts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', proj11 / 'scripts/update-homebrew-cask.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', proj11 / 'scripts/release-repo-guard.sh')
            shutil.copytree(ROOT / 'scripts/homebrew', proj11 / 'scripts/homebrew')
            (proj11 / '.version').write_text('1.2.3\n', encoding='utf-8')
            fake_dmg = tmp / 'FluxMarkdown.dmg'
            fake_dmg.write_bytes(b'DMG-B17-11')
            dmg_sha = hashlib.sha256(b'DMG-B17-11').hexdigest()
            mounted_src = make_disposable_app(tmp / 'mounted-src/FluxMarkdown.app', version='1.2.3', build='3', with_nested=False)
            mount_track = tmp / 'mounted.path'
            shims = tmp / 'shims'
            shims.mkdir()
            (shims / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "imageinfo" ]; then exit 0; fi\n'
                f'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "{mount_track}" ]; then\n'
                f'    mp=$(head -n 1 "{mount_track}")\n'
                f'    img=$(tail -n 1 "{mount_track}")\n'
                f'    cat <<EOF\n'
                f'<?xml version="1.0" encoding="UTF-8"?>\n'
                f'<plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>$img</string><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk88</string><key>mount-point</key><string>$mp</string></dict></array></dict></array></dict></plist>\n'
                f'EOF\n'
                f'  else\n'
                f'    echo \'<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\'\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  shift; img="$1"; shift\n'
                f'  mp=""\n'
                f'  while [ $# -gt 0 ]; do if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi; done\n'
                f'  cp -R "{mounted_src}" "$mp/FluxMarkdown.app"\n'
                f'  printf "#!/bin/bash\\nexit 0\\n" > "$mp/install-flux-markdown.sh"\n'
                f'  chmod +x "$mp/install-flux-markdown.sh"\n'
                f'  printf "%s\\n%s\\n" "$mp" "$img" > "{mount_track}"\n'
                f'  cat <<EOF\n'
                f'<?xml version="1.0" encoding="UTF-8"?>\n'
                f'<plist version="1.0"><dict><key>system-entities</key><array><dict><key>dev-entry</key><string>/dev/disk88</string><key>mount-point</key><string>$mp</string></dict></array></dict></plist>\n'
                f'EOF\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then\n'
                f'  if [ -f "{mount_track}" ]; then mp=$(head -n 1 "{mount_track}"); rm -rf "$mp"/* 2>/dev/null || true; rm -f "{mount_track}"; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'hdiutil').chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(proj11 / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=proj11,
                env=clean_git_env(
                    CI='true',
                    PATH=f'{shims}:/usr/bin:/bin:/usr/sbin:/sbin',
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN='1',
                    FLUX_DMG_PATH=str(fake_dmg),
                    FLUX_EXPECTED_DMG_SHA256=dmg_sha,
                    FLUX_TEST_FAIL_OFFICIAL_BACKUP_UNLINK='1',
                ),
                stdin=subprocess.DEVNULL,
                capture_output=True, text=True, timeout=20,
            )
            # Noninteractive CI exits 2 waiting for commit/push, NOT split rollback!
            self.assertEqual(r.returncode, 2, f'stdout={r.stdout}\nstderr={r.stderr}')
            self.assertIn('failed to remove displaced official backup', r.stderr)
            self.assertIn('version "1.2.3"', (tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'))
            self.assertIn('version "1.2.3"', (tap / 'Drafts/flux-markdown-official.rb').read_text(encoding='utf-8'))
            self.assertIn(dmg_sha, (tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'))
            self.assertIn(dmg_sha, (tap / 'Drafts/flux-markdown-official.rb').read_text(encoding='utf-8'))

    # MARK: - B17-13: delete_release.sh warns on multiline appcast entry and unreadable feed under lock

    def test_b17_13_delete_release_warns_on_multiline_appcast_and_unreadable_feed(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-13-') as d:
            tmp = Path(d)
            origin = tmp / 'origin.git'
            subprocess.run(['git', 'init', '--bare', '-b', 'master', str(origin)], check=True, env=clean_git_env(), capture_output=True)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 't@e.com')
            git_run(repo, 'config', 'user.name', 'T')
            git_run(repo, 'remote', 'add', 'origin', str(origin))
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/delete_release.sh', repo / 'scripts/delete_release.sh')
            guard = (ROOT / 'scripts/release-repo-guard.sh').read_text(encoding='utf-8').replace(
                'verify_origin_matches_target_repo() {',
                'verify_origin_matches_target_repo() { return 0; }\n_orig_verify_origin() {',
            )
            (repo / 'scripts/release-repo-guard.sh').write_text(guard, encoding='utf-8')
            # Multiline shortVersionString with surrounding whitespace/newlines!
            (repo / 'appcast.xml').write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '  <channel><item>\n'
                '    <sparkle:shortVersionString>\n'
                '      1.2.3\n'
                '    </sparkle:shortVersionString>\n'
                '  </item></channel>\n'
                '</rss>\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            git_run(repo, 'push', 'origin', 'master')

            shims = tmp / 'shims'
            shims.mkdir()
            (shims / 'gh').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "api" ]; then\n'
                '  if [[ "$*" == *".full_name"* ]]; then echo "xykong/flux-markdown"; else echo \'{"full_name":"xykong/flux-markdown","permissions":{"push":true}}\'; fi\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)
            env = clean_git_env(PATH=f'{shims}:/usr/bin:/bin:/usr/sbin:/sbin')

            # 1. Multiline feed match -> warning printed before declining confirmation!
            r1 = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.2.3'],
                cwd=repo, env=env, input='n\n', capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn('appcast.xml currently references 1.2.3', r1.stderr)

            # 2. Malformed/unreadable XML -> explicit warning printed before declining!
            (repo / 'appcast.xml').write_text('<rss><broken', encoding='utf-8')
            r2 = subprocess.run(
                ['/bin/bash', 'scripts/delete_release.sh', '1.2.3'],
                cwd=repo, env=env, input='n\n', capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn('Could not read or parse appcast.xml', r2.stderr)

    # MARK: - B17-14, B17-15, B17-16: Remote build expired artifact, transient lookup error, SIGTERM reaping

    def test_b17_14_b17_15_b17_16_remote_build_recovery_and_cancellation(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-14-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 't@e.com')
            git_run(repo, 'config', 'user.name', 'T')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/build-release-remotely.sh', repo / 'scripts/build-release-remotely.sh')
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            guard = (ROOT / 'scripts/release-repo-guard.sh').read_text(encoding='utf-8').replace(
                'verify_origin_matches_target_repo() {',
                'verify_origin_matches_target_repo() { return 0; }\n_orig_verify() {',
            )
            (repo / 'scripts/release-repo-guard.sh').write_text(guard, encoding='utf-8')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', commit)

            app_stage = tmp / 'app-stage'
            make_disposable_app(app_stage / 'FluxMarkdown.app', with_nested=False)
            art_zip = tmp / 'FluxMarkdown.app.zip'
            subprocess.run(['/usr/bin/ditto', '-c', '-k', '--keepParent', str(app_stage / 'FluxMarkdown.app'), str(art_zip)], check=True)
            art_sha = hashlib.sha256(art_zip.read_bytes()).hexdigest()

            mode_file = tmp / 'mode'
            dispatch_log = tmp / 'dispatches.log'
            watch_pid_file = tmp / 'watch.pid'
            tools = tmp / 'tools'
            tools.mkdir()
            (tools / 'gh').write_text(
                f'#!/bin/bash\n'
                f'mode=$(cat "{mode_file}" 2>/dev/null || echo "")\n'
                f'if [ "$1" = "api" ]; then\n'
                f'  if [[ "$*" == *"/artifacts"* ]]; then\n'
                f'    if [[ "$*" == *"/runs/111/"* ]]; then echo \'{{"total_count":1,"artifacts":[{{"id":1001,"name":"release-app","expired":true}}]}}\';\n'
                f'    else echo \'{{"total_count":1,"artifacts":[{{"id":1002,"name":"release-app","expired":false}}]}}\'; fi\n'
                f'    exit 0\n'
                f'  fi\n'
                f'  if [[ "$*" == *".full_name"* ]]; then echo "xykong/flux-markdown"; else echo \'{{"full_name":"xykong/flux-markdown","permissions":{{"push":true}}}}\'; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "workflow" ] && [ "$2" = "run" ]; then\n'
                f'  echo "DISPATCH" >> "{dispatch_log}"\n'
                f'  echo "https://github.com/xykong/flux-markdown/actions/runs/222"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "run" ] && [ "$2" = "view" ]; then\n'
                f'  if [[ "$*" == *"--jq"* ]]; then echo "{commit}"; exit 0; fi\n'
                f'  if [ "$mode" = "transient-err" ]; then echo "HTTP 502 Bad Gateway" >&2; exit 1; fi\n'
                f'  if [ "$mode" = "truncated-json" ]; then echo "{{bad"; exit 0; fi\n'
                f'  echo \'{{"databaseId":\'$3\', "status":"completed","conclusion":"success","headSha":"{commit}","url":"https://github.com/xykong/flux-markdown/actions/runs/\'$3\'"}}\'\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "run" ] && [ "$2" = "watch" ]; then\n'
                f'  echo $$ > "{watch_pid_file}"\n'
                f'  if [ "$mode" = "hang-watch" ]; then exec /bin/sleep 30; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "run" ] && [ "$2" = "download" ]; then\n'
                f'  while [ $# -gt 0 ]; do if [ "$1" = "-D" ]; then out="$2"; shift 2; else shift; fi; done\n'
                f'  mkdir -p "$out"\n'
                f'  cp "{art_zip}" "$out/FluxMarkdown.app.zip"\n'
                f'  printf "%s\\n" "{commit}" > "$out/commit.txt"\n'
                f'  printf "1.2.3\\n" > "$out/version.txt"\n'
                f'  printf "%s  FluxMarkdown.app.zip\\n" "{art_sha}" > "$out/SHA256SUMS"\n'
                f'  exit 0\n'
                f'fi\nexit 1\n',
                encoding='utf-8',
            )
            (tools / 'gh').chmod(0o755)
            env = clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin', RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='15')
            state_path = repo / 'build/artifacts/remote-build-run-v1.2.3.json'
            state_path.parent.mkdir(parents=True)

            # 1. B17-15: Transient gh run view failure preserves saved ID (run 222) and dispatches ZERO duplicates!
            state_path.write_text(json.dumps({
                'version': '1.2.3', 'ref': 'refs/tags/v1.2.3', 'commit': commit,
                'repo': 'xykong/flux-markdown', 'run_id': '222', 'run_url': 'https://github.com/xykong/flux-markdown/actions/runs/222',
            }), encoding='utf-8')
            for bad_mode in ('transient-err', 'truncated-json'):
                mode_file.write_text(bad_mode, encoding='utf-8')
                r_tr = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'refs/tags/v1.2.3', commit], cwd=repo, env=env, capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_tr.returncode, 0)
                self.assertTrue(state_path.is_file(), f'B17-15 ({bad_mode}): saved run state must be preserved')
                self.assertFalse(dispatch_log.exists(), f'B17-15 ({bad_mode}): must NOT dispatch duplicate build')
            # Once API recovers -> rejoins run 222 with ZERO dispatches!
            mode_file.write_text('ok', encoding='utf-8')
            r_rejoin = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'refs/tags/v1.2.3', commit], cwd=repo, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_rejoin.returncode, 0, r_rejoin.stderr)
            self.assertFalse(dispatch_log.exists(), 'B17-15: Recovered rejoin must dispatch zero new builds')

            # 2. B17-14: Saved run 111 has expired release-app artifact -> retires 111 and dispatches ONE fresh build (222)!
            state_path.write_text(json.dumps({
                'version': '1.2.3', 'ref': 'refs/tags/v1.2.3', 'commit': commit,
                'repo': 'xykong/flux-markdown', 'run_id': '111', 'run_url': 'https://github.com/xykong/flux-markdown/actions/runs/111',
            }), encoding='utf-8')
            mode_file.write_text('ok', encoding='utf-8')
            r_exp = subprocess.run(['/bin/bash', 'scripts/build-release-remotely.sh', 'refs/tags/v1.2.3', commit], cwd=repo, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_exp.returncode, 0, r_exp.stderr)
            self.assertEqual(len(dispatch_log.read_text(encoding='utf-8').splitlines()), 1, 'B17-14: Expired artifact must retire 111 and dispatch once')

            # 3. B17-16: SIGTERM while watching -> reaps local watcher child AND preserves saved run_state_path!
            state_path.unlink(missing_ok=True)
            watch_pid_file.unlink(missing_ok=True)
            mode_file.write_text('hang-watch', encoding='utf-8')
            p_watch = subprocess.Popen(
                ['/bin/bash', 'scripts/build-release-remotely.sh', 'refs/tags/v1.2.3', commit],
                cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            dl = time.monotonic() + 8.0
            while time.monotonic() < dl and not watch_pid_file.exists():
                time.sleep(0.02)
            self.assertTrue(watch_pid_file.exists(), 'Watcher did not launch')
            wpid = int(watch_pid_file.read_text(encoding='utf-8').strip())
            p_watch.send_signal(signal.SIGTERM)
            p_watch.communicate(timeout=10)
            with self.assertRaises(ProcessLookupError):
                os.kill(wpid, 0)
            self.assertTrue(state_path.is_file(), 'B17-16: Saved run_state_path must be retained on cancellation')

    # MARK: - B17-17: Failed first install (absent target) persists QL restoration TXN and replays on retry

    def test_b17_17_first_install_failed_ql_rollback_persists_txn_and_replays(self):
        for installer in ('dev', 'vendor'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b17-17-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()  # Fresh install: NO existing FluxMarkdown.app!
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.orig.QL'], 'userHasOrdered': False}))
                fail_flag = tmp / 'fail-defaults'
                defaults_shim = make_defaults_shim(tmp / 'defaults', prefs, fail_flag=fail_flag)
                noop = tmp / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)
                tools = tmp / 'tools'
                tools.mkdir()
                for nm in ('qlmanage', 'duti'):
                    (tools / nm).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                    (tools / nm).chmod(0o755)

                if installer == 'dev':
                    # After defaults writes new displayOrder, open turns on fail_flag and exits 42 so rollback delete/write fails!
                    (tools / 'open').write_text(f'#!/bin/bash\ntouch "{fail_flag}"\nexit 42\n', encoding='utf-8')
                    (tools / 'open').chmod(0o755)
                    src1 = make_disposable_app(tmp / 'src1/FluxMarkdown.app', marker='fresh-fail')
                    cmd1 = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src1)]
                else:
                    src1 = make_disposable_app(
                        tmp / 'src1/FluxMarkdown.app',
                        marker='fresh-fail',
                        exe_body=(
                            '#!/bin/bash\n'
                            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                            f'printf \'{{"hasPreDisplayOrder":true,"preDisplayOrder":["com.orig.QL"],"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook","com.orig.QL"],"hasPreUserHasOrdered":true,"preUserHasOrdered":false,"wroteUserHasOrdered":true,"writtenUserHasOrdered":true,"wrotePluginElection":false,"pluginElectionRollbackState":"not-needed"}}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                            f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.orig.QL\n'
                            f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                            f'touch "{fail_flag}"\n'
                            'exit 42\n'
                        ),
                    )
                    cmd1 = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src1), '--appdir', str(apps)]

                pk_shim = tmp / 'pk'
                pk_shim.write_text(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {apps}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"; fi\n'
                    f'exit 0\n',
                    encoding='utf-8',
                )
                pk_shim.chmod(0o755)
                env = clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_shim),
                )
                r1 = subprocess.run(cmd1, cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                self.assertEqual(r1.returncode, 42, r1.stderr)
                txn = apps / '.flux-install.txn.json'
                self.assertTrue(txn.is_file(), f'{installer}: B17-17 fresh install failed QL rollback must persist TXN')
                rec = json.loads(txn.read_text(encoding='utf-8'))
                self.assertEqual(rec.get('initial_target_state'), 'absent')
                self.assertTrue(rec.get('ql_prefs_pending'))

                # Retry after defaults recovers (with a failing attempt 2 that touches NO prefs) -> original prefs restored!
                fail_flag.unlink()
                if installer == 'dev':
                    (tools / 'open').write_text('#!/bin/bash\nexit 43\n', encoding='utf-8')
                    (tools / 'open').chmod(0o755)
                    cmd2 = ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src1)]
                else:
                    src2 = make_disposable_app(
                        tmp / 'src2/FluxMarkdown.app',
                        marker='fresh-retry-fail',
                        exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 43\n',
                    )
                    cmd2 = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src2), '--appdir', str(apps)]
                r2 = subprocess.run(cmd2, cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                self.assertEqual(r2.returncode, 43, r2.stderr)
                self.assertEqual(plistlib.loads(prefs.read_bytes())['displayOrder'], ['com.orig.QL'],
                                 f'{installer}: B17-17 retry must replay original fresh-install QL prefs BEFORE new snapshot')
                self.assertFalse(txn.exists())

    # MARK: - B17-18: pluginkit exit status 2 must NEVER cancel a pending election repair

    def test_b17_18_vendor_pluginkit_exit_2_keeps_election_repair_pending(self):
        for fail_call in (1, 2, 3):
            with self.subTest(fail_call=fail_call), tempfile.TemporaryDirectory(prefix=f'flux-b17-18-c{fail_call}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                target = make_disposable_app(apps / 'FluxMarkdown.app', marker='prior')
                st_t = os.lstat(target)
                prior_work = apps / '.flux-install.e2'
                prior_work.mkdir()
                ledger = prior_work / 'ql-changes.json'
                ledger.write_text(json.dumps({
                    'wroteDisplayOrder': False,
                    'wroteUserHasOrdered': False,
                    'wrotePluginElection': True,
                    'priorPluginElection': 'disabled',
                    'pluginElectionRollbackState': 'pending',
                }), encoding='utf-8')
                txn = apps / '.flux-install.txn.json'
                txn.write_text(json.dumps({
                    'schema_version': 2,
                    'writer': 'vendor',
                    'phase': 'rollback',
                    'initial_target_state': 'present',
                    'target': str(target),
                    'backup': str(prior_work / 'previous.app'),
                    'backup_id': f'{st_t.st_dev}:{st_t.st_ino}',
                    'rollback_slot': '',
                    'staged_id': '9:9',
                    'bundle_pending': False,
                    'reregister_pending': False,
                    'ql_prefs_pending': False,
                    'ql_election_pending': True,
                    'ql_work_dir': str(prior_work),
                    'ql_change_ledger': str(ledger),
                    'user_uid': str(os.getuid()),
                }) + '\n', encoding='utf-8')

                calls_file = tmp / 'pk.calls'
                pk_shim = tmp / 'pk'
                pk_shim.write_text(
                    f'#!/bin/bash\n'
                    f'n=$(wc -l < "{calls_file}" 2>/dev/null || echo 0)\n'
                    f'n=$((n + 1))\n'
                    f'echo "$n:$*" >> "{calls_file}"\n'
                    f'if [ "$n" -eq {fail_call} ]; then exit 2; fi\n'
                    f'if [ "$1" = "-m" ]; then\n'
                    f'  echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {target}/Contents/PlugIns/MarkdownPreview.appex"\n'
                    f'fi\n'
                    f'exit 0\n',
                    encoding='utf-8',
                )
                pk_shim.chmod(0o755)
                noop = tmp / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new')

                r = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                    env=clean_git_env(FLUX_PLUGINKIT_BIN=str(pk_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_DEFAULTS_BIN=str(noop)),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r.returncode, 0, f'call {fail_call}: exit 2 from pluginkit must fail recovery')
                self.assertTrue(txn.is_file(), f'call {fail_call}: B17-18 TXN must remain pending on pluginkit exit 2')
                rec = json.loads(txn.read_text(encoding='utf-8'))
                self.assertTrue(rec.get('ql_election_pending'), f'call {fail_call}: B17-18 ql_election_pending must stay true!')

    # MARK: - B17-19 & B17-20: diagnose-update process sampler actually runs + leading-zero Quick Look durations

    def test_b17_19_b17_20_diagnose_update_process_sampler_and_ql_leading_zero_durations(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-19-') as d:
            tmp = Path(d)
            fake_home = tmp / 'home'
            fake_home.mkdir()
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            resolved_app = app.resolve()
            script_text = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8').replace('sleep 5;', 'sleep 1;')
            for cmd, body in [('/usr/bin/log', 'exit 77'), ('/bin/launchctl', 'echo "state = waiting"'), ('/usr/bin/codesign', 'exit 0')]:
                s = tmp / ('s-' + Path(cmd).name)
                s.write_text('#!/bin/bash\n' + body + '\n', encoding='utf-8')
                s.chmod(0o700)
                script_text = script_text.replace(cmd, str(s))
            tool = tmp / 'diagnose-update.sh'
            tool.write_text(script_text, encoding='utf-8')

            # 1. B17-19 positive: known FluxMarkdown row from PS_BIN MUST land in shareable/processes.txt with exit=0!
            ps_good = tmp / 'ps-good'
            ps_good.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-axo" ]; then\n'
                f'  echo "  4321     1 00:05 {resolved_app}/Contents/MacOS/FluxMarkdown"\n'
                f'  exit 0\n'
                f'fi\n'
                f'exec /bin/ps "$@"\n',
                encoding='utf-8',
            )
            ps_good.chmod(0o755)
            out1 = tmp / 'out1'
            out1.mkdir()
            r1 = subprocess.run(
                ['/bin/bash', str(tool), '--duration', '2', '--app', str(app), '--output', str(out1)],
                env=clean_git_env(HOME=str(fake_home), FLUX_PS_BIN=str(ps_good)),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            sess1 = next(out1.glob('flux-update-session.*'))
            procs1 = (sess1 / 'shareable/processes.txt').read_text(encoding='utf-8')
            checks1 = (sess1 / 'shareable/checks.txt').read_text(encoding='utf-8')
            raw_s1 = (sess1 / 'raw/sample-1-processes.txt').read_text(encoding='utf-8') if (sess1 / 'raw/sample-1-processes.txt').is_file() else '<missing>'
            self.assertIn('pid=4321 ppid=1 elapsed=00:05 component=host', procs1, f'B17-19: missing sampled host row:\nprocs={procs1!r}\nraw_s1={raw_s1!r}\nchecks={checks1!r}')
            self.assertIn('sample-1-processes exit=0', checks1)
            self.assertIn('final-processes exit=0', checks1)

            # 2. B17-19 negative: failing FLUX_PS_BIN must record processSnapshotFailed=true (NOT exit=0)!
            ps_bad = tmp / 'ps-bad'
            ps_bad.write_text('#!/bin/bash\nif [ "$1" = "-axo" ]; then exit 9; fi\nexec /bin/ps "$@"\n', encoding='utf-8')
            ps_bad.chmod(0o755)
            out2 = tmp / 'out2'
            out2.mkdir()
            r2 = subprocess.run(
                ['/bin/bash', str(tool), '--duration', '2', '--app', str(app), '--output', str(out2)],
                env=clean_git_env(HOME=str(fake_home), FLUX_PS_BIN=str(ps_bad)),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            sess2 = next(out2.glob('flux-update-session.*'))
            procs2 = (sess2 / 'shareable/processes.txt').read_text(encoding='utf-8')
            self.assertIn('processSnapshotFailed=true exit=9', procs2)

            # 3. B17-20: Leading-zero durations 08, 09, 010 on macOS /bin/bash (3.2) normalize in base 10!
            ql_src = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
            m_dur = re.search(r'(case "\$duration".*?duration=\$\(\(10#\$duration\)\).*?exit 2;\s*\})', ql_src, re.S)
            self.assertIsNotNone(m_dur, 'B17-20: Expected base-10 duration normalization in diagnose-quicklook-session.sh')
            for raw_dur, exp_val, exp_life in (('08', 8, 128), ('09', 9, 129), ('010', 10, 130)):
                r_dur = subprocess.run(
                    ['/bin/bash', '-c', f'set -eu; duration={raw_dur}; {m_dur.group(1)}; echo "$duration:$((duration + 120))"'],
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(r_dur.returncode, 0, f'B17-20 duration={raw_dur}: {r_dur.stderr}')
                self.assertEqual(r_dur.stdout.strip(), f'{exp_val}:{exp_life}')

    # MARK: - B17-23, B17-24, B17-25, B17-26: PDF bounds, layout matrix, packet lock/invalidations

    def test_b17_23_b17_24_b17_25_b17_26_issue64_pdf_bounds_layout_matrix_and_packet_safety(self):
        with tempfile.TemporaryDirectory(prefix='flux-b17-23-') as d:
            tmp = Path(d)
            # 1. B17-23: Off-label page-2 link at top-down (130..140, 515..525) with valid M09 destination (340, 445) MUST FAIL!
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
                'let h: Double = 792\n'
                'let rect = CGRect(x: 0, y: 0, width: 612, height: h)\n'
                'let data = NSMutableData()\n'
                'var media = rect\n'
                'let consumer = CGDataConsumer(data: data as CFMutableData)!\n'
                'let ctx = CGContext(consumer: consumer, mediaBox: &media, nil)!\n'
                'ctx.beginPDFPage(nil); ctx.endPDFPage()\n'
                'ctx.beginPDFPage(nil)\n'
                'ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)\n'
                'for dx in stride(from: 260.0, through: 440.0, by: 16.0) { ctx.fill(CGRect(x: dx, y: h - 460, width: 4, height: 18)) }\n'
                'for dx in [173.0, 179.0, 185.0] { ctx.fill(CGRect(x: dx, y: h - 498, width: 2, height: 14)) }\n'
                'let annRect = CGRect(x: x0, y: h - y1Top, width: x1 - x0, height: y1Top - y0Top)\n'
                'ctx.addDestination("eq-target" as CFString, at: CGPoint(x: 340, y: h - 445))\n'
                'ctx.setDestination("eq-target" as CFString, for: annRect)\n'
                'ctx.endPDFPage()\n'
                'ctx.closePDF()\n'
                'try! (data as Data).write(to: out)\n',
                encoding='utf-8',
            )
            maker_bin = tmp / 'make-pdf'
            subprocess.run(['swiftc', str(maker), '-o', str(maker_bin)], check=True, capture_output=True)
            bad_pdf = tmp / 'off-label.pdf'
            subprocess.run([str(maker_bin), str(bad_pdf), '130', '515', '140', '525'], check=True)
            r_bad = subprocess.run([str(inspector), str(bad_pdf)], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0, f'B17-23: Off-label link at (130..140, 515..525) must be rejected:\n{r_bad.stdout}')
            good_pdf = tmp / 'on-label.pdf'
            subprocess.run([str(maker_bin), str(good_pdf), '172', '478', '191', '501'], check=True)
            r_good = subprocess.run([str(inspector), str(good_pdf)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_good.returncode, 0, f'B17-23: Valid M10 link must pass:\n{r_good.stderr}')
            self.assertTrue(json.loads(r_good.stdout)['internalLinks'][0]['destinationVerified'])

            # 2. B17-24: Layout matrix validator verifies exact 72 cases and rejects forced-1x in 2x set!
            spec_m = importlib.util.spec_from_file_location('mlm', ROOT / 'scripts/issue64/verify-math-layout-matrix.py')
            mlm = importlib.util.module_from_spec(spec_m)
            spec_m.loader.exec_module(mlm)
            valid_cases = []
            for w in (320, 600, 960):
                for z in (1, 2):
                    for t in ('light', 'dark'):
                        for c in ('app', 'quicklook', 'finder'):
                            for l in ('en', 'ar'):
                                valid_cases.append({
                                    'context': c, 'uiLanguage': l, 'theme': t,
                                    'requestedWidth': w, 'effectiveWidth': w,
                                    'requestedZoom': z, 'effectiveZoom': z,
                                    'requestedTheme': t, 'effectiveAppearance': t,
                                    'prefersDarkMedia': (t == 'dark'),
                                    'documentDirection': ('rtl' if l == 'ar' else 'ltr'),
                                    'computedDirection': ('rtl' if l == 'ar' else 'ltr'),
                                    'viewportPoints': w, 'width': w / z, 'zoom': z,
                                    'formulas': 13, 'firstFormulaWidth': 48.0,
                                    'copyControls': (0 if c == 'finder' else 13),
                                    'localScroll': True, 'referenceValid': True,
                                })
            self.assertEqual(mlm.validate_layout_matrix(valid_cases)['totalCases'], 72)
            # Forced 1x zoom on a 2x row MUST fail!
            bad_zoom = [dict(r) for r in valid_cases]
            idx_2x = next(i for i, r in enumerate(bad_zoom) if r['requestedZoom'] == 2)
            bad_zoom[idx_2x]['effectiveZoom'] = 1
            bad_zoom[idx_2x]['width'] = bad_zoom[idx_2x]['requestedWidth']
            with self.assertRaises(ValueError):
                mlm.validate_layout_matrix(bad_zoom)
            # Mismatched native appearance MUST fail!
            bad_app = [dict(r) for r in valid_cases]
            bad_app[0]['effectiveAppearance'] = 'dark'
            with self.assertRaises(ValueError):
                mlm.validate_layout_matrix(bad_app)

            # 3. B17-25: Missing PyMuPDF (`fitz`) invalidates pre-existing `reviewerSignOff: true` manifest!
            pkt_root = tmp / 'pkt-root'
            out_dir = pkt_root / 'output/pdf/issue64-review'
            out_dir.mkdir(parents=True)
            manifest_p = out_dir / 'manifest.json'
            manifest_p.write_text(json.dumps({'reviewerSignOff': True, 'reviewStatus': 'approved'}), encoding='utf-8')
            block_fitz = (
                'import sys, pathlib, importlib.util\n'
                'sys.modules["fitz"] = None\n'
                f'spec = importlib.util.spec_from_file_location("brp", {str(ROOT / "scripts/issue64/build-review-packet.py")!r})\n'
                'mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)\n'
                f'mod.build_review_packet(pathlib.Path({str(pkt_root)!r}))\n'
            )
            r_nofitz = subprocess.run([sys.executable, '-c', block_fitz], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_nofitz.returncode, 0)
            after_nofitz = json.loads(manifest_p.read_text(encoding='utf-8'))
            self.assertFalse(after_nofitz['reviewerSignOff'], 'B17-25: Old approval must be invalidated when fitz import fails')
            self.assertEqual(after_nofitz['reviewStatus'], 'failed')

            # 4. B17-26: All 5 review inputs are in manifest['files'] AND replacing ANY of them mid-build blocks approval!
            pkt2 = tmp / 'pkt2'
            (pkt2 / 'docs/research/issue64').mkdir(parents=True)
            (pkt2 / 'output/pdf/issue64-review').mkdir(parents=True)
            cases_p = pkt2 / 'docs/research/issue64/math-cases.json'
            ref_p = pkt2 / 'output/pdf/issue64-independent-reference.pdf'
            cand_p = pkt2 / 'output/pdf/issue64-review/candidate.pdf'
            num_p = pkt2 / 'output/pdf/issue64-review/numbering-contracts.pdf'
            ev_p = pkt2 / 'output/pdf/issue64-review/app-export-evidence.json'
            receipt_p = pkt2 / 'output/pdf/issue64-review/human-review.json'
            mf2 = pkt2 / 'output/pdf/issue64-review/manifest.json'

            cases_orig = json.dumps([{'id': f'M{i:02d}', 'tex': f'$x_{i}$'} for i in range(1, 14)]).encode('utf-8')
            ref_orig = b'%PDF-1.4\nREF'
            cand_orig = b'%PDF-1.4\nCAND'
            num_orig = b'%PDF-1.4\nNUM'
            ev_orig = json.dumps({
                'candidateCommit': 'a' * 40,
                'candidateProvenance': 'verified-build-record:r17-test',
                'executableSha256': 'b' * 64,
                'candidatePDFSha256': hashlib.sha256(cand_orig).hexdigest(),
                'runnerCommit': 'c' * 40,
                'exportMode': 'app-cli',
                'structure': {'pdfSha256': hashlib.sha256(cand_orig).hexdigest(), 'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
                'invalidExport': {
                    'exitCode': 1,
                    'outputCreated': False,
                    'reason': 'mathematics-blocker-prepare-export',
                    'stage': 'prepare-export',
                },
            }).encode('utf-8')
            for p, b in ((cases_p, cases_orig), (ref_p, ref_orig), (cand_p, cand_orig), (num_p, num_orig), (ev_p, ev_orig)):
                p.write_bytes(b)

            fake_fitz_dir = tmp / 'fake-fitz'
            fake_fitz_dir.mkdir()
            (fake_fitz_dir / 'fitz.py').write_text(
                'class Matrix:\n'
                '    def __init__(self, x, y): pass\n'
                'class Rect:\n'
                '    def __init__(self, b): pass\n'
                'class Pix:\n'
                '    def __init__(self, raw): self.raw = raw\n'
                '    def tobytes(self, fmt): return b"PNG:" + self.raw\n'
                'class Page:\n'
                '    def __init__(self, raw): self.raw = raw\n'
                '    def get_pixmap(self, **kw): return Pix(self.raw)\n'
                'class Doc:\n'
                '    def __init__(self, raw): self.raw = raw\n'
                '    def __getitem__(self, i): return Page(self.raw)\n'
                'def open(stream=b"", filetype="pdf"):\n'
                '    return Doc(stream)\n',
                encoding='utf-8',
            )
            driver = (
                'import pathlib, importlib.util\n'
                f'spec = importlib.util.spec_from_file_location("brp", {str(ROOT / "scripts/issue64/build-review-packet.py")!r})\n'
                'mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)\n'
                f'mod.build_review_packet(pathlib.Path({str(pkt2)!r}))\n'
            )
            py_env = dict(os.environ, PYTHONPATH=str(fake_fitz_dir))
            subprocess.run([sys.executable, '-c', driver], env=py_env, check=True, capture_output=True)
            m_init = json.loads(mf2.read_text(encoding='utf-8'))
            for rel_key in (
                'docs/research/issue64/math-cases.json',
                'output/pdf/issue64-independent-reference.pdf',
                'output/pdf/issue64-review/candidate.pdf',
                'output/pdf/issue64-review/numbering-contracts.pdf',
                'output/pdf/issue64-review/app-export-evidence.json',
            ):
                self.assertIn(rel_key, m_init['files'], f'B17-26: Missing review input {rel_key} in manifest files')
            page_sha = m_init['files']['output/pdf/issue64-review/index.html']
            receipt_p.write_text(json.dumps({
                'reviewedPageSha256': page_sha,
                'reviewedBuildBindingSha256': m_init['expectedBuildBindingSha256'],
                'approved': True, 'decision': 'approved',
                'scope': 'M01-M13', 'reviewer': 'tester', 'reviewedAt': '2026-12-23T00:00:00Z',
            }), encoding='utf-8')

            for label, target_p, orig_b, mut_b in (
                ('candidate.pdf', cand_p, cand_orig, b'%PDF-1.4\nCAND-NEW'),
                ('numbering-contracts.pdf', num_p, num_orig, b'%PDF-1.4\nNUM-NEW'),
                ('app-export-evidence.json', ev_p, ev_orig, ev_orig + b' '),
                ('issue64-independent-reference.pdf', ref_p, ref_orig, b'%PDF-1.4\nREF-NEW'),
                ('math-cases.json', cases_p, cases_orig, cases_orig + b' '),
            ):
                for p, b in ((cases_p, cases_orig), (ref_p, ref_orig), (cand_p, cand_orig), (num_p, num_orig), (ev_p, ev_orig)):
                    p.write_bytes(b)
                rdy = tmp / f'rdy-{label}'
                rel = tmp / f'rel-{label}'
                proc = subprocess.Popen(
                    [sys.executable, '-c', driver],
                    env=dict(py_env, FLUX_TEST_PACKET_READY_FILE=str(rdy), FLUX_TEST_PACKET_RELEASE_FILE=str(rel)),
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                dl = time.monotonic() + 8.0
                while time.monotonic() < dl and not rdy.exists():
                    time.sleep(0.02)
                self.assertTrue(rdy.exists(), f'Hook never reached for {label}')
                target_p.write_bytes(mut_b)
                rel.write_text('go\n', encoding='utf-8')
                _, err_p = proc.communicate(timeout=10)
                self.assertNotEqual(proc.returncode, 0, f'B17-26: Mutating {label} mid-build must block approval')
                self.assertIn('mutated on disk before final manifest approval', err_p)
                st_mf = json.loads(mf2.read_text(encoding='utf-8'))
                self.assertFalse(st_mf['reviewerSignOff'], f'B17-26: Sign-off must stay false after mutating {label}')

    # MARK: - B17-27: round11/12/13 clean_git_env unconditionally isolates caller FLUX_QL_USER_LOCK_FILE

    def test_b17_27_installer_test_suites_ignore_ambient_caller_ql_lock(self):
        prev_lock = os.environ.get('FLUX_QL_USER_LOCK_FILE')
        prev_state = os.environ.get('FLUX_QL_USER_COMMIT_STATE_FILE')
        prev_marker = os.environ.get('FLUX_QL_USER_UNRESOLVED_FILE')
        ambient_lock = '/tmp/ambient-parent-caller-ql.flock'
        ambient_state = '/tmp/ambient-parent-caller-ql.state'
        ambient_marker = '/tmp/ambient-parent-caller-ql.marker'
        os.environ['FLUX_QL_USER_LOCK_FILE'] = ambient_lock
        os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = ambient_state
        os.environ['FLUX_QL_USER_UNRESOLVED_FILE'] = ambient_marker
        try:
            for fname in (
                'round7-scripts-hardening.test.py',
                'round11-scripts-hardening.test.py',
                'round12-scripts-hardening.test.py',
                'round13-scripts-hardening.test.py',
                'round14-scripts-hardening.test.py',
                'round15-scripts-hardening.test.py',
                'round17-scripts-hardening.test.py',
            ):
                spec = importlib.util.spec_from_file_location(f'r17_check_{fname}', ROOT / 'scripts/tests' / fname)
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                default_env = mod.clean_git_env()
                self.assertNotEqual(
                    default_env['FLUX_QL_USER_LOCK_FILE'],
                    ambient_lock,
                    f'B17-27: {fname} inherited ambient caller FLUX_QL_USER_LOCK_FILE',
                )
                self.assertNotEqual(
                    default_env.get('FLUX_QL_USER_COMMIT_STATE_FILE'),
                    ambient_state,
                    f'B27-37: {fname} inherited ambient caller FLUX_QL_USER_COMMIT_STATE_FILE',
                )
                self.assertNotEqual(
                    default_env.get('FLUX_QL_USER_UNRESOLVED_FILE'),
                    ambient_marker,
                    f'B27-37: {fname} inherited ambient caller FLUX_QL_USER_UNRESOLVED_FILE',
                )
                self.assertEqual(
                    Path(default_env['FLUX_QL_USER_COMMIT_STATE_FILE']).parent,
                    Path(default_env['FLUX_QL_USER_LOCK_FILE']).parent,
                )
                explicit_env = mod.clean_git_env(
                    FLUX_QL_USER_LOCK_FILE='/tmp/explicit-case.flock',
                    FLUX_QL_USER_COMMIT_STATE_FILE='/tmp/explicit-case.state',
                )
                self.assertEqual(explicit_env['FLUX_QL_USER_LOCK_FILE'], '/tmp/explicit-case.flock')
                self.assertEqual(explicit_env['FLUX_QL_USER_COMMIT_STATE_FILE'], '/tmp/explicit-case.state')
        finally:
            for k, prev in (
                ('FLUX_QL_USER_LOCK_FILE', prev_lock),
                ('FLUX_QL_USER_COMMIT_STATE_FILE', prev_state),
                ('FLUX_QL_USER_UNRESOLVED_FILE', prev_marker),
            ):
                if prev is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = prev


if __name__ == '__main__':
    unittest.main()
