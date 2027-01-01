"""Publication, manifest, tag, repo-guard, and deletion tests using real scripts in isolated git fixtures."""
import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[2]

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


def clean_git_env(base=None, **overrides):
    """Strip ALL GIT_* override vars (GIT_DIR, GIT_INDEX_FILE, GIT_WORK_TREE, etc.)
    so isolated temp-repo tests never leak into or mutate an outer git repo (B7-34)."""
    src = os.environ if base is None else base
    env = {k: v for k, v in src.items() if not k.startswith('GIT_')}
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env.update(overrides)
    return env


def git(cwd, *args):
    return subprocess.check_output(['git', *args], cwd=cwd, env=clean_git_env(), text=True).strip()


def git_run(cwd, *args, check=True, capture_output=True):
    return subprocess.run(['git', *args], cwd=cwd, env=clean_git_env(), check=check, capture_output=capture_output, text=True)


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'scripts').mkdir()
        (self.root / 'bin').mkdir()
        (self.root / 'build/artifacts').mkdir(parents=True)
        for name in [
            'publish-release.sh',
            'release-repo-guard.sh',
            'release-manifest.py',
            'write-appcast-item.py',
            'verify-ed25519.py',
            'release.sh',
            'delete_release.sh',
        ]:
            shutil.copy(ROOT / 'scripts' / name, self.root / 'scripts' / name)
            (self.root / 'scripts' / name).chmod(0o755)

        # Create a real local git repository on master with exact tag v1.0.1 and real release-manifest.py!
        git_run(self.root, 'init', '-b', 'master')
        resolved_git_dir = Path(git(self.root, 'rev-parse', '--absolute-git-dir')).resolve()
        self.assertTrue(
            str(resolved_git_dir).startswith(str(self.root.resolve())),
            f'Temp repo git-dir escaped temp root: {resolved_git_dir}',
        )
        git_run(self.root, 'config', 'user.email', 'test@example.com')
        git_run(self.root, 'config', 'user.name', 'Test Maintainer')
        git_run(self.root, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')

        (self.root / 'build/artifacts/FluxMarkdown.dmg').write_bytes(RFC8032_V2_MSG)
        tar_bytes = b'tar-bytes'
        (self.root / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz').write_bytes(tar_bytes)
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()
        tar_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode('utf-8').strip().split()[-1]
        (self.root / 'macports').mkdir(exist_ok=True)
        (self.root / 'macports/Portfile').write_text(
            f'github.setup xykong flux-markdown 1.0.1 v\n'
            f'checksums rmd160 {tar_rmd} \\\n'
            f'          sha256 {tar_sha} \\\n'
            f'          size {len(tar_bytes)}\n',
            encoding='utf-8',
        )
        (self.root / 'Sources/Markdown').mkdir(parents=True, exist_ok=True)
        (self.root / 'Sources/Markdown/Info.plist').write_bytes(plistlib.dumps({
            'SUPublicEDKey': RFC8032_V2_PUB_B64,
            'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
        }))
        (self.root / '.version').write_text('1.0.1\n')
        (self.root / 'CHANGELOG.md').write_text('## [Unreleased]\n_无待发布的变更_\n\n## [1.0.1] - 2026-11-08\n- Fix\n')
        (self.root / 'appcast.xml').write_text(
            '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n'
            '<language>zh-CN</language>\n'
            '<item><title>v1.0.0</title><sparkle:version>0</sparkle:version>'
            '<sparkle:shortVersionString>1.0.0</sparkle:shortVersionString></item>\n'
            '</channel></rss>\n'
        )
        git_run(self.root, 'add', '.version', 'CHANGELOG.md', 'appcast.xml', 'macports/Portfile', 'Sources/Markdown/Info.plist')
        git_run(self.root, 'commit', '-m', 'chore(release): bump version to 1.0.1')
        git_run(self.root, 'tag', 'v1.0.1')
        self.tag_commit = git(self.root, 'rev-parse', 'refs/tags/v1.0.1^{commit}')

        notes_text = 'notes\n'
        (self.root / 'release_notes_tmp.md').write_text(notes_text)
        (self.root / 'build/artifacts/release-notes-v1.0.1.md').write_text(notes_text)
        changelog_bytes = (self.root / 'CHANGELOG.md').read_bytes()
        (self.root / 'build/artifacts/prep-v1.0.1.json').write_text(json.dumps({
            'version': '1.0.1',
            'tag': 'v1.0.1',
            'commit': self.tag_commit,
            'notes_path': 'build/artifacts/release-notes-v1.0.1.md',
            'notes_sha256': hashlib.sha256(notes_text.encode('utf-8')).hexdigest(),
            'changelog_sha256': hashlib.sha256(changelog_bytes).hexdigest(),
        }, indent=2) + '\n', encoding='utf-8')
        # Generate real versioned & shared release manifests with REAL release-manifest.py!
        subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=self.root, env=clean_git_env(), check=True)

        self.write_script('scripts/verify-release-entitlements.sh', 'exit 0')
        self.write_script('scripts/update-homebrew-cask.sh', f'''
VER="${{1:-$(tr -d '[:space:]' < .version)}}"
"{sys.executable}" - "$VER" "${{HOMEBREW_TAP_REPO:-xykong/homebrew-tap}}" "${{FLUX_EXPECTED_DMG_SHA256:-}}" <<'PY_STUB_HB'
import hashlib, json, sys
from pathlib import Path
ver, tap_repo, dmg_sha = sys.argv[1:4]
mf_p = Path(f"build/artifacts/release-manifest-v{{ver}}.json")
if not mf_p.is_file():
    mf_p = Path("build/artifacts/release-manifest.json")
mf_sha = hashlib.sha256(mf_p.read_bytes()).hexdigest() if mf_p.is_file() else ""
rec = {{
    "schema_version": 2,
    "version": ver,
    "tap_repo": tap_repo.lower(),
    "canonical_origin_verified": True,
    "local_test_origin": False,
    "manifest_sha256": mf_sha,
    "dmg_sha256": dmg_sha,
    "remote_master_oid": "a" * 40,
    "rendered_tap_sha256": "b" * 64,
    "rendered_official_sha256": "c" * 64,
}}
Path(f"build/artifacts/homebrew-verified-v{{ver}}.json").write_text(json.dumps(rec, indent=2, sort_keys=True) + "\\n", encoding="utf-8")
PY_STUB_HB
exit 0
''')
        # Use REAL write-appcast-item.py in the generate-appcast mock so commits, retry dedup & baseline checks run for real (P3-14, B7-10).
        self.write_script('scripts/generate-appcast.sh', f'''
VER=$(tr -d '[:space:]' < .version)
ITEM="<item><title>Version $VER</title><link>https://github.com/xykong/flux-markdown/releases/tag/v$VER</link><pubDate>Mon, 08 Nov 2026 00:00:00 +0000</pubDate><description><![CDATA[<p>notes</p>]]></description><sparkle:version>1</sparkle:version><sparkle:shortVersionString>$VER</sparkle:shortVersionString><sparkle:minimumSystemVersion>12.0</sparkle:minimumSystemVersion><enclosure url=\\"https://github.com/xykong/flux-markdown/releases/download/v$VER/FluxMarkdown.dmg\\" length=\\"{len(RFC8032_V2_MSG)}\\" type=\\"application/octet-stream\\" sparkle:edSignature=\\"{RFC8032_V2_SIG_B64}\\"/></item>"
printf '%s' "$ITEM" | "{sys.executable}" scripts/write-appcast-item.py appcast.xml "$VER"
''')

        # Thin git wrapper that delegates real local git commands to /usr/bin/git and stubs ONLY network ls-remote & push.
        real_git = shutil.which('git')
        self.write_script('bin/git', f'''
case "$1" in
  ls-remote)
    if [[ " $* " == *" refs/heads/master"* ]]; then
      if [ -f mock_remote_master_oid ]; then
        printf '%s\\trefs/heads/master\\n' "$(cat mock_remote_master_oid)"
      else
        printf '%s\\trefs/heads/master\\n' "{self.tag_commit}"
      fi
      exit 0
    fi
    if [ "${{MISSING_REMOTE_TAG:-0}}" = 1 ] || [ -f mock_remote_tag_deleted ]; then
      exit 0
    fi
    if [ "${{ANNOTATED_REMOTE_TAG:-0}}" = 1 ]; then
      printf '%s\\trefs/tags/v1.0.1\\n' "${{ANNOTATED_REMOTE_TAG_OID:-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}}"
      printf '%s\\trefs/tags/v1.0.1^{{}}\\n' "${{REMOTE_TAG_SHA:-{self.tag_commit}}}"
      exit 0
    fi
    printf '%s\\trefs/tags/v1.0.1\\n' "${{REMOTE_TAG_SHA:-{self.tag_commit}}}"
    exit 0;;
  push)
    echo "$*" >> git-push.log
    if [ "${{FAIL_PUSH:-0}}" = 1 ]; then exit 1; fi
    for arg in "$@"; do
      if [[ "$arg" == *:refs/heads/master ]]; then
        printf '%s' "${{arg%%:refs/heads/master}}" > mock_remote_master_oid
      elif [[ "$arg" == :refs/tags/* ]]; then
        touch mock_remote_tag_deleted
      fi
    done
    exit 0;;
esac
exec "{real_git}" "$@"
''')

        # Single authoritative mock GitHub release state + independent uploaded asset store.
        # Downloads NEVER read from build/artifacts/ directly; view and API projections both read mock_release_state.json.
        mock_gh_py = self.root / 'bin/mock_gh.py'
        mock_gh_py.write_text('''#!/usr/bin/env python3
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import sys

root = Path.cwd()
state_file = root / 'mock_release_state.json'
assets_dir = root / 'mock_remote_assets'
log_file = root / 'gh.log'

args = sys.argv[1:]
with log_file.open('a', encoding='utf-8') as f:
    f.write(' '.join(args) + '\\n')

def load_state():
    if not state_file.is_file():
        return None
    return json.loads(state_file.read_text(encoding='utf-8'))

def save_state(state):
    state_file.write_text(json.dumps(state), encoding='utf-8')

def _asset_entry(state, name, idx):
    meta = state.get('asset_meta', {}).get(name, {})
    p = assets_dir / name
    size = meta.get('size', p.stat().st_size if p.is_file() else 0)
    asset_id = meta.get('id', 100 + idx)
    return {
        'id': asset_id,
        'name': name,
        'state': meta.get('state', 'uploaded'),
        'size': size,
        'updated_at': meta.get('updated_at', '2026-11-08T00:00:00Z'),
    }

def to_view_json(state):
    return {
        'databaseId': state['id'],
        'tagName': state['tag_name'],
        'isDraft': state['draft'],
        'isPrerelease': state['prerelease'],
        'targetCommitish': state.get('target_commitish', 'master'),
        'body': state['body'],
        'assets': [_asset_entry(state, name, i) for i, name in enumerate(sorted(state['assets']))],
    }

def to_api_json(state):
    return {
        'id': state['id'],
        'tag_name': state['tag_name'],
        'draft': state['draft'],
        'prerelease': state['prerelease'],
        'target_commitish': state.get('target_commitish', 'master'),
        'body': state['body'],
        'assets': [_asset_entry(state, name, i) for i, name in enumerate(sorted(state['assets']))],
    }

def collect_positional_files(argv, skip_opts_with_value):
    files = []
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok in skip_opts_with_value:
            i += 2
            continue
        if tok.startswith('-'):
            i += 1
            continue
        files.append(Path(tok))
        i += 1
    return files

joined = ' '.join(args)

if joined == 'api repos/xykong/flux-markdown --jq .full_name':
    if os.environ.get('REPO_404') == '1':
        sys.stderr.write('gh: Not Found (HTTP 404)\\n')
        raise SystemExit(1)
    print('xykong/flux-markdown')
    raise SystemExit(0)

if joined == 'api repos/xykong/flux-markdown/releases?per_page=1':
    print('[]')
    raise SystemExit(0)

if args[:2] == ['api', '-X'] and len(args) >= 4 and args[2] == 'PATCH' and args[3].startswith('repos/xykong/flux-markdown/releases/'):
    st = load_state()
    if st is None:
        sys.stderr.write('gh: Not Found (HTTP 404)\\n')
        raise SystemExit(1)
    req_id = int(args[3].rsplit('/', 1)[-1])
    if st.get('id') != req_id:
        sys.stderr.write(f'gh: Not Found release {req_id} (HTTP 404)\\n')
        raise SystemExit(1)
    if '-F' in args and 'draft=false' in args:
        st['draft'] = False
    if '--input' in args:
        in_path = Path(args[args.index('--input') + 1])
        patch_data = json.loads(in_path.read_text(encoding='utf-8'))
        if 'body' in patch_data:
            st['body'] = patch_data['body']
        if 'draft' in patch_data:
            st['draft'] = bool(patch_data['draft'])
    save_state(st)
    print(json.dumps(to_api_json(st)))
    raise SystemExit(0)

if args[:2] == ['api', '-X'] and len(args) >= 4 and args[2] == 'POST' and any('uploads.github.com/repos/xykong/flux-markdown/releases/' in tok for tok in args):
    import urllib.parse
    st = load_state()
    if st is None:
        sys.stderr.write('gh: Not Found (HTTP 404)\\n')
        raise SystemExit(1)
    endpoint = next(tok for tok in args if 'uploads.github.com/repos/xykong/flux-markdown/releases/' in tok)
    parsed_url = urllib.parse.urlparse(endpoint)
    parts = parsed_url.path.strip('/').split('/')
    req_id = int(parts[4])
    if st.get('id') != req_id:
        sys.stderr.write(f'gh: Not Found release {req_id} (HTTP 404)\\n')
        raise SystemExit(1)
    qs = urllib.parse.parse_qs(parsed_url.query)
    asset_name = (qs.get('name') or [''])[0]
    src = Path(args[args.index('--input') + 1])
    if not asset_name or not src.is_file():
        sys.stderr.write(f'missing upload asset or file: {asset_name} / {src}\\n')
        raise SystemExit(1)
    assets_dir.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, assets_dir / asset_name)
    if asset_name not in st['assets']:
        st['assets'].append(asset_name)
    save_state(st)
    print(json.dumps({'name': asset_name, 'state': 'uploaded'}))
    raise SystemExit(0)

if args[:2] == ['api', '-X'] and len(args) >= 4 and args[2] == 'DELETE' and args[3].startswith('repos/xykong/flux-markdown/releases/'):
    if state_file.exists():
        state_file.unlink()
    if assets_dir.exists():
        shutil.rmtree(assets_dir)
    raise SystemExit(0)

if args and args[0] == 'api' and any(tok.startswith('repos/xykong/flux-markdown/releases/assets/') for tok in args):
    st = load_state()
    if st is None:
        sys.stderr.write('gh: Not Found (HTTP 404)\\n')
        raise SystemExit(1)
    endpoint = next(tok for tok in args if tok.startswith('repos/xykong/flux-markdown/releases/assets/'))
    req_id = int(endpoint.rsplit('/', 1)[-1])
    matched_name = None
    for idx, name in enumerate(sorted(st['assets'])):
        if _asset_entry(st, name, idx)['id'] == req_id:
            matched_name = name
            break
    if not matched_name or not (assets_dir / matched_name).is_file():
        sys.stderr.write(f'gh: Not Found asset {req_id}\\n')
        raise SystemExit(1)
    if os.environ.get('CORRUPT_REMOTE_ASSET') == '1' and matched_name == 'FluxMarkdown.dmg':
        sys.stdout.buffer.write(b'corrupted')
    else:
        sys.stdout.buffer.write((assets_dir / matched_name).read_bytes())
    raise SystemExit(0)

if len(args) >= 2 and args[0] == 'api' and args[1].startswith('repos/xykong/flux-markdown/releases/'):
    st = load_state()
    if st is None:
        sys.stderr.write('gh: Not Found (HTTP 404)\\n')
        raise SystemExit(1)
    print(json.dumps(to_api_json(st)))
    raise SystemExit(0)

if args[:2] == ['release', 'view']:
    st = load_state()
    if st is None:
        sys.stderr.write('release not found\\n')
        raise SystemExit(1)
    print(json.dumps(to_view_json(st)))
    raise SystemExit(0)

if args[:2] == ['release', 'create']:
    rest = args[2:]
    tag = rest[0]
    body = ''
    is_draft = '--draft' in rest
    for idx, tok in enumerate(rest):
        if tok == '--notes-file' and idx + 1 < len(rest):
            body = Path(rest[idx + 1]).read_text(encoding='utf-8')
    uploaded = collect_positional_files(rest[1:], {'--repo', '--title', '--notes-file', '--notes', '--target'})
    assets_dir.mkdir(parents=True, exist_ok=True)
    names = []
    for src in uploaded:
        if not src.is_file():
            sys.stderr.write(f'missing upload file: {src}\\n')
            raise SystemExit(1)
        shutil.copyfile(src, assets_dir / src.name)
        names.append(src.name)
    save_state({
        'id': 777,
        'tag_name': tag,
        'draft': is_draft,
        'prerelease': False,
        'target_commitish': 'master',
        'body': body,
        'assets': names,
    })
    raise SystemExit(0)

if args[:2] == ['release', 'upload']:
    st = load_state()
    if st is None:
        sys.stderr.write('release not found\\n')
        raise SystemExit(1)
    rest = args[2:]
    uploaded = collect_positional_files(rest[1:], {'--repo'})
    assets_dir.mkdir(parents=True, exist_ok=True)
    for src in uploaded:
        if not src.is_file():
            sys.stderr.write(f'missing upload file: {src}\\n')
            raise SystemExit(1)
        shutil.copyfile(src, assets_dir / src.name)
        if src.name not in st['assets']:
            st['assets'].append(src.name)
    save_state(st)
    raise SystemExit(0)

if args[:2] == ['release', 'download']:
    dest = None
    pattern = None
    i = 2
    while i < len(args):
        if args[i] == '--dir' and i + 1 < len(args):
            dest = Path(args[i + 1])
            i += 2
            continue
        if args[i] == '--pattern' and i + 1 < len(args):
            pattern = args[i + 1]
            i += 2
            continue
        i += 1
    remote_file = assets_dir / (pattern or '')
    if not remote_file.is_file():
        sys.stderr.write(f'remote asset not uploaded: {pattern}\\n')
        raise SystemExit(1)
    if os.environ.get('CORRUPT_REMOTE_ASSET') == '1' and pattern == 'FluxMarkdown.dmg':
        (dest / pattern).write_bytes(b'corrupted')
    else:
        shutil.copyfile(remote_file, dest / pattern)
    raise SystemExit(0)

if args[:2] == ['release', 'edit']:
    st = load_state()
    if st is not None:
        for idx, tok in enumerate(args):
            if tok == '--notes-file' and idx + 1 < len(args):
                st['body'] = Path(args[idx + 1]).read_text(encoding='utf-8')
        save_state(st)
    raise SystemExit(0)

sys.stderr.write(f'Unexpected gh command: {joined}\\n')
raise SystemExit(99)
''', encoding='utf-8')
        mock_gh_py.chmod(0o755)
        self.write_script('bin/gh', f'exec "{sys.executable}" "{mock_gh_py}" "$@"')
        # Loopback HTTP server serving pushed master:appcast.xml for B22-32 public Sparkle feed readback.
        root_ref = self.root
        tag_ref = self.tag_commit
        class _FeedHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path.startswith('/releases/download/'):
                    parts = [p for p in self.path.split('/') if p]
                    asset_name = parts[-1] if parts else ''
                    # R46 F-09: Serve mock public release assets from mock_remote_assets/ unless
                    # a test explicitly injects a failure status via mock_public_asset_status.json.
                    override_f = root_ref / 'mock_public_asset_status.json'
                    if override_f.is_file():
                        ov = json.loads(override_f.read_text(encoding='utf-8'))
                        if asset_name in ov:
                            self.send_response(int(ov[asset_name]))
                            self.end_headers()
                            return
                    asset_path = root_ref / 'mock_remote_assets' / asset_name
                    if asset_path.is_file():
                        body = asset_path.read_bytes()
                        self.send_response(200)
                        self.send_header('Content-Type', 'application/octet-stream')
                        self.send_header('Content-Length', str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                        return
                    self.send_response(404)
                    self.end_headers()
                    return
                oid_file = root_ref / 'mock_remote_master_oid'
                ref = oid_file.read_text(encoding='utf-8').strip() if oid_file.is_file() else tag_ref
                try:
                    body = subprocess.check_output(['git', 'show', f'{ref}:appcast.xml'], cwd=root_ref, env=clean_git_env())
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
        self._feed_server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), _FeedHandler)
        self._feed_server.daemon_threads = True
        self._feed_thread = threading.Thread(target=self._feed_server.serve_forever, daemon=True)
        self._feed_thread.start()
        self.addCleanup(self._feed_server.server_close)
        self.addCleanup(self._feed_server.shutdown)
        feed_port = self._feed_server.server_address[1]
        self.write_script('bin/curl', f'''
args=()
for a in "$@"; do
  if [ "$a" = "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml" ]; then
    args+=("http://127.0.0.1:{feed_port}/appcast.xml")
  elif [[ "$a" == https://github.com/xykong/flux-markdown/releases/download/* ]]; then
    rel="${{a#https://github.com/xykong/flux-markdown}}"
    args+=("http://127.0.0.1:{feed_port}${{rel}}")
  else
    args+=("$a")
  fi
done
exec /usr/bin/curl "${{args[@]}}"
''')
        self.env = clean_git_env(
            PATH=str(self.root / 'bin') + ':' + os.environ['PATH'],
            FLUX_SPARKLE_FEED_RETRIES='1',
            FLUX_SPARKLE_FEED_RETRY_DELAY='0',
        )

    def seed_mock_release(self, *, release_id=777, draft=True, assets=None):
        assets = list(assets or [])
        assets_dir = self.root / 'mock_remote_assets'
        assets_dir.mkdir(parents=True, exist_ok=True)
        for name in assets:
            shutil.copyfile(self.root / 'build/artifacts' / name, assets_dir / name)
        (self.root / 'mock_release_state.json').write_text(json.dumps({
            'id': release_id,
            'tag_name': 'v1.0.1',
            'draft': draft,
            'prerelease': False,
            'target_commitish': 'master',
            'body': 'notes\n',
            'assets': assets,
        }), encoding='utf-8')

    def write_script(self, path, text):
        target = self.root / path
        target.write_text('#!/bin/bash\nset -e\n' + text + '\n')
        target.chmod(0o755)

    def run_publish(self, extra_env=None, extra_args=None, timeout=60.0):
        # B24-45: Run child publication script in a test-owned process group under an outer monotonic
        # deadline with bounded pipe draining and complete TERM -> KILL group reaping!
        import signal, time
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        cmd = ['bash', 'scripts/publish-release.sh', *(extra_args or [])]

        def _group_alive(pgid: int) -> bool:
            try:
                os.killpg(pgid, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return True
            except OSError:
                return False

        def _reap_group(proc: subprocess.Popen, pgid: int) -> bool:
            for sig, wait_s in ((signal.SIGTERM, 1.5), (signal.SIGKILL, 2.0)):
                try:
                    os.killpg(pgid, sig)
                except OSError:
                    pass
                dl = time.monotonic() + wait_s
                while time.monotonic() < dl and (proc.poll() is None or _group_alive(pgid)):
                    time.sleep(0.02)
                if proc.poll() is not None and not _group_alive(pgid):
                    return True
            return proc.poll() is not None and not _group_alive(pgid)

        deadline = time.monotonic() + max(0.05, float(timeout))
        proc = subprocess.Popen(
            cmd, cwd=self.root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, start_new_session=True,
        )
        pgid = proc.pid
        try:
            rem = max(0.01, deadline - time.monotonic())
            out, err = proc.communicate(timeout=rem)
            if time.monotonic() > deadline:
                quiesced = _reap_group(proc, pgid) if _group_alive(pgid) else True
                return subprocess.CompletedProcess(cmd, 124 if quiesced else 125, out or '', (err or '') + '\n[test-runner-timeout]\n')
            if _group_alive(pgid):
                # R46 F-36: Cap post-exit natural grace by the remaining monotonic budget and
                # recheck deadline AFTER drain so a late child never masks a deadline miss!
                gd = min(deadline, time.monotonic() + 0.15)
                while _group_alive(pgid) and time.monotonic() < gd:
                    time.sleep(0.02)
                if _group_alive(pgid):
                    quiesced = _reap_group(proc, pgid)
                    timed_out_code = 124 if (quiesced and time.monotonic() >= deadline) else 125
                    return subprocess.CompletedProcess(cmd, timed_out_code, out or '', (err or '') + '\n[test-runner-lingering-group]\n')
            if time.monotonic() > deadline:
                return subprocess.CompletedProcess(cmd, 124, out or '', (err or '') + '\n[test-runner-timeout]\n')
            return subprocess.CompletedProcess(cmd, proc.returncode, out or '', err or '')
        except subprocess.TimeoutExpired:
            quiesced = _reap_group(proc, pgid)
            try:
                out, err = proc.communicate(timeout=0.3) if quiesced else ('', '')
            except subprocess.TimeoutExpired:
                out, err = '', ''
            return subprocess.CompletedProcess(
                cmd,
                124 if quiesced else 125,
                out or '',
                (err or '') + f'\n[test-runner-timeout after {timeout}s; quiesced={quiesced}]\n',
            )

    def test_fresh_release_verifies_downloads_and_promotes_by_immutable_id(self):
        # Ambient GH_REPO pointing elsewhere must be ignored!
        result = self.run_publish({'GH_REPO': 'attacker/other-fork'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertIn('--repo xykong/flux-markdown', gh_log)
        self.assertNotIn('attacker/other-fork', gh_log)
        self.assertTrue(
            ('release download v1.0.1' in gh_log) or ('releases/assets/' in gh_log),
            f'Expected asset download call in gh.log: {gh_log}',
        )
        self.assertIn('api -X PATCH repos/xykong/flux-markdown/releases/777 -F draft=false', gh_log)
        self.assertIn('github=complete sparkle=complete homebrew=complete', (self.root / 'build/artifacts/publication-status-v1.0.1.txt').read_text())

    def test_fresh_release_rejects_corrupted_remote_asset_before_promotion(self):
        result = self.run_publish({'CORRUPT_REMOTE_ASSET': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not match frozen manifest digest', result.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertNotIn('draft=false', gh_log)

    def test_missing_remote_tag_refuses_promotion_even_for_existing_draft(self):
        self.seed_mock_release(
            release_id=777,
            draft=True,
            assets=['FluxMarkdown.dmg', 'FluxMarkdown-1.0.1-macports-source.tar.gz'],
        )
        result = self.run_publish({'MISSING_REMOTE_TAG': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Remote tag refs/tags/v1.0.1 does not exist', result.stderr)

    def test_partial_draft_uploads_missing_asset_and_resumes_cleanly_from_independent_remote_store(self):
        # Seed a draft that only uploaded FluxMarkdown.dmg (missing MacPorts tarball!).
        self.seed_mock_release(release_id=777, draft=True, assets=['FluxMarkdown.dmg'])
        result = self.run_publish()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertIn('uploads.github.com/repos/xykong/flux-markdown/releases/777/assets?name=FluxMarkdown-1.0.1-macports-source.tar.gz', gh_log)
        self.assertNotIn('release upload v1.0.1', gh_log)
        self.assertTrue((self.root / 'mock_remote_assets/FluxMarkdown-1.0.1-macports-source.tar.gz').is_file())
        state = json.loads((self.root / 'mock_release_state.json').read_text())
        self.assertFalse(state['draft'], 'Draft must be promoted to published after missing asset upload verifies')

    def test_post_promotion_push_failure_and_retry_sees_consistent_published_state(self):
        # First run creates draft, uploads both assets, verifies downloads, promotes to published, commits appcast.xml, then fails at git push!
        failed = self.run_publish({'FAIL_PUSH': '1'})
        self.assertNotEqual(failed.returncode, 0)
        # Single authoritative state MUST already be non-draft (published), consistent across view & API.
        state = json.loads((self.root / 'mock_release_state.json').read_text())
        self.assertFalse(state['draft'])
        # Appcast commit must exist locally on master with 1.0.1 item.
        commits_after_first = git(self.root, 'rev-list', '--count', f'{self.tag_commit}..HEAD')
        self.assertEqual(commits_after_first, '1')

        # Retry with FAIL_PUSH=0 sees consistent published release, deduplicates appcast.xml, and finishes cleanly!
        retried = self.run_publish({'FAIL_PUSH': '0'})
        self.assertEqual(retried.returncode, 0, retried.stdout + retried.stderr)
        self.assertIn('github=complete sparkle=complete homebrew=complete', (self.root / 'build/artifacts/publication-status-v1.0.1.txt').read_text())
        self.assertEqual(git(self.root, 'rev-list', '--count', f'{self.tag_commit}..HEAD'), '1')
        appcast_text = (self.root / 'appcast.xml').read_text()
        self.assertEqual(appcast_text.count('<sparkle:shortVersionString>1.0.1</sparkle:shortVersionString>'), 1)

    def test_annotated_remote_tag_resolves_peeled_commit_sha(self):
        # B11-29: Replace lightweight tag with a real annotated tag, bind its tag_oid into prep/manifest,
        # verify a mismatched remote tag object OID pointing at the same commit is REJECTED, and verify
        # the exact matching annotated tag object OID succeeds!
        git_run(self.root, 'tag', '-f', '-a', 'v1.0.1', '-m', 'Annotated release v1.0.1', self.tag_commit)
        annotated_oid = git(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1')
        self.assertNotEqual(annotated_oid, self.tag_commit)
        prep_path = self.root / 'build/artifacts/prep-v1.0.1.json'
        prep = json.loads(prep_path.read_text(encoding='utf-8'))
        prep['tag_oid'] = annotated_oid
        prep_path.write_text(json.dumps(prep, indent=2) + '\n', encoding='utf-8')
        (self.root / 'build/artifacts/release-manifest-v1.0.1.json').unlink()
        (self.root / 'build/artifacts/release-manifest.json').unlink()
        subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=self.root, env=clean_git_env(), check=True)

        mismatched = self.run_publish({'ANNOTATED_REMOTE_TAG': '1', 'ANNOTATED_REMOTE_TAG_OID': 'b' * 40})
        self.assertNotEqual(mismatched.returncode, 0)
        self.assertIn('differs from frozen manifest tag_oid', mismatched.stderr)

        result = self.run_publish({'ANNOTATED_REMOTE_TAG': '1', 'ANNOTATED_REMOTE_TAG_OID': annotated_oid})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_preflight_refusal_overwrites_stale_prior_success_status(self):
        status_file = self.root / 'build/artifacts/publication-status.txt'
        status_file.write_text('github and sparkle complete; homebrew updater completed\n')
        git_run(self.root, 'checkout', '-b', 'feature/not-master')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('incomplete: preflight', status_file.read_text())
        self.assertIn('incomplete: preflight', (self.root / 'build/artifacts/publication-status-v1.0.1.txt').read_text())

    def test_unstaged_changelog_edit_is_rejected_at_preflight(self):
        (self.root / 'CHANGELOG.md').write_text((self.root / 'CHANGELOG.md').read_text() + '- Uncommitted edit\n')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unrelated unstaged modifications', result.stderr)

    def test_repo_level_404_never_masquerades_as_missing_release(self):
        result = self.run_publish({'REPO_404': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Cannot access GitHub repository', result.stderr)
        self.assertFalse((self.root / 'mock_release_state.json').exists())

    def test_mismatched_origin_remote_is_rejected(self):
        git_run(self.root, 'remote', 'set-url', 'origin', 'https://github.com/other/fork.git')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not match target repository', result.stderr)

    def test_release_manifest_catches_change_plus_revert_whitespace_path_and_unauthorized_merge(self):
        # 1. Change + revert pair after tag disappears from net diff, must STILL be caught per commit!
        (self.root / 'README.md').write_text('sneaky\n')
        git_run(self.root, 'add', 'README.md')
        git_run(self.root, 'commit', '-m', 'add readme')
        git_run(self.root, 'rm', 'README.md')
        git_run(self.root, 'commit', '-m', 'revert readme')
        res = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('README.md', res.stderr)

        # Reset back to tag, then test leading-space filename ' appcast.xml'
        git_run(self.root, 'reset', '--hard', self.tag_commit)
        (self.root / ' appcast.xml').write_text('not real appcast\n')
        git_run(self.root, 'add', ' appcast.xml')
        git_run(self.root, 'commit', '-m', 'space filename')
        res2 = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn(' appcast.xml', res2.stderr)

        # Reset back to tag, then test a TRUE 2-parent merge commit touching ONLY allowed appcast.xml (P3-14).
        git_run(self.root, 'reset', '--hard', self.tag_commit)
        git_run(self.root, 'checkout', '-b', 'side-merge')
        (self.root / 'appcast.xml').write_text((self.root / 'appcast.xml').read_text() + '\n')
        git_run(self.root, 'add', 'appcast.xml')
        git_run(self.root, 'commit', '-m', 'side appcast touch')
        git_run(self.root, 'checkout', 'master')
        git_run(self.root, 'merge', '--no-ff', 'side-merge', '-m', 'merge side')
        res3 = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertNotEqual(res3.returncode, 0)
        self.assertIn('merge commit', res3.stderr)

    def test_committed_historical_appcast_edit_after_tag_is_rejected(self):
        # P2-06: Commit an unrelated historical item edit to appcast.xml AFTER tag v1.0.1 -> must be rejected against tag baseline!
        appcast = self.root / 'appcast.xml'
        appcast.write_text(appcast.read_text().replace('<title>v1.0.0</title>', '<title>TAMPERED</title>'))
        git_run(self.root, 'add', 'appcast.xml')
        git_run(self.root, 'commit', '-m', 'tamper historical appcast item')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Unexpected edits to unrelated historical items', result.stderr)

    def test_multiple_origin_push_urls_are_rejected(self):
        # P2-05: Second remote.origin.pushurl must be rejected even when first matches target repo.
        git_run(self.root, 'config', '--add', 'remote.origin.pushurl', 'https://github.com/xykong/flux-markdown.git')
        git_run(self.root, 'config', '--add', 'remote.origin.pushurl', 'https://github.com/other/mirror.git')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('origin push URL', result.stderr)

    def test_invalid_or_missing_version_file_invalidates_stale_publication_status(self):
        # P3-13: Shared publication-status.txt must not retain stale success when .version is invalid or missing.
        status_file = self.root / 'build/artifacts/publication-status.txt'
        status_file.write_text('github and sparkle complete; homebrew updater completed\n')
        (self.root / '.version').write_text('bad\n')
        res = self.run_publish()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('incomplete: preflight', status_file.read_text())

        status_file.write_text('github and sparkle complete; homebrew updater completed\n')
        (self.root / '.version').unlink()
        res2 = self.run_publish()
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn('incomplete: preflight', status_file.read_text())

    def test_make_rejects_minus_and_invalid_release_goals_before_running_script(self):
        res = subprocess.run(['make', '-n', 'release', 'minus'], cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('Invalid release goal', res.stderr)

    def test_delete_release_uses_immutable_id_and_conditional_ref_deletion(self):
        # P2-04: Explicitly execute delete, cancel, and parse-failure branches under stock /bin/bash!
        self.seed_mock_release(release_id=888, draft=False, assets=['FluxMarkdown.dmg'])

        # 1. Cancel branch (input 'n') leaves release and tag untouched!
        cancel_res = subprocess.run(
            ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=self.env, input='n\n', text=True, capture_output=True
        )
        self.assertEqual(cancel_res.returncode, 0, cancel_res.stdout + cancel_res.stderr)
        self.assertIn('Aborted.', cancel_res.stdout)
        self.assertEqual(git(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1'), self.tag_commit)

        # 2. Parse-failure branch (corrupted gh release view payload) passes repo check, invokes
        # `gh release view`, and fails non-zero cleanly without issuing DELETE/push/update-ref (P3-04)!
        bad_bin = self.root / 'bad-gh-bin'
        bad_bin.mkdir()
        bad_log = self.root / 'bad-gh.log'
        (bad_bin / 'gh').write_text(
            f'#!/bin/sh\n'
            f'echo "$*" >> "{bad_log}"\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
            f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "{{not-json"; exit 0; fi\n'
            f'exit 1\n',
            encoding='utf-8',
        )
        (bad_bin / 'gh').chmod(0o755)
        bad_env = dict(self.env, PATH=f"{bad_bin}:{self.env['PATH']}")
        parse_res = subprocess.run(
            ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=bad_env, input='y\n', text=True, capture_output=True
        )
        self.assertNotEqual(parse_res.returncode, 0, 'Malformed GitHub release JSON must abort delete_release.sh')
        bad_log_text = bad_log.read_text(encoding='utf-8')
        self.assertIn('release view v1.0.1', bad_log_text, 'bad_bin must reach gh release view (not stop at repo check)')
        self.assertNotIn('-X DELETE', bad_log_text)
        self.assertEqual(git(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1'), self.tag_commit)

        # 3. Confirmed delete branch deletes immutable release ID 888 and remote/local tag!
        res = subprocess.run(
            ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=self.env, input='y\n', text=True, capture_output=True
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertIn('api -X DELETE repos/xykong/flux-markdown/releases/888', gh_log)
        push_log = (self.root / 'git-push.log').read_text()
        self.assertIn(f'--force-with-lease=refs/tags/v1.0.1:{self.tag_commit}', push_log)
        # Local tag should be gone
        check = git_run(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1', check=False)
        self.assertNotEqual(check.returncode, 0)

    def test_release_manifest_verifies_macports_portfile_version_rmd160_size_and_sha256(self):
        # P2-11 & B5-16: Manifest verification requires macports/Portfile to exist and match version, rmd160, sha256, size.
        tar_path = self.root / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz'
        tar_bytes = tar_path.read_bytes()
        tar_sha = hashlib.sha256(tar_bytes).hexdigest()
        tar_rmd = subprocess.check_output(['/usr/bin/openssl', 'dgst', '-rmd160'], input=tar_bytes).decode('utf-8').strip().split()[-1]
        pf = self.root / 'macports/Portfile'
        orig_pf = pf.read_text(encoding='utf-8')
        ok = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

        # Mismatched rmd160 MUST be rejected (B5-16)!
        pf.write_text(orig_pf.replace(tar_rmd, 'a' * 40), encoding='utf-8')
        bad_rmd = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertNotEqual(bad_rmd.returncode, 0)
        self.assertIn('rmd160 mismatch', bad_rmd.stderr)

        # Mismatched sha256 MUST be rejected!
        pf.write_text(orig_pf.replace(tar_sha, 'f' * 64), encoding='utf-8')
        bad = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn('sha256 mismatch', bad.stderr)

        # Missing macports/Portfile MUST be rejected (B5-16)!
        pf.unlink()
        missing = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, env=clean_git_env(), capture_output=True, text=True)
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn('Missing required macports/Portfile', missing.stderr)

    def test_delete_release_aborts_if_draft_becomes_published_before_confirmation(self):
        # B5-09 (P1): If a draft release transitions to published while awaiting confirmation,
        # delete_release.sh MUST abort with ZERO DELETE API calls and leave tags intact!
        flip_bin = self.root / 'flip-gh-bin'
        flip_bin.mkdir()
        flip_log = self.root / 'flip-gh.log'
        (flip_bin / 'gh').write_text(
            f'#!/bin/bash\n'
            f'echo "$*" >> "{flip_log}"\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
            f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
            f'  echo \'{{"databaseId":10,"tagName":"v1.0.1","isDraft":true,"targetCommitish":"master"}}\'\n'
            f'  exit 0\n'
            f'fi\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/10" ]; then\n'
            f'  echo \'{{"id":10,"tag_name":"v1.0.1","draft":false}}\'\n'
            f'  exit 0\n'
            f'fi\n'
            f'exit 99\n',
            encoding='utf-8',
        )
        (flip_bin / 'gh').chmod(0o755)
        flip_env = dict(self.env, PATH=f"{flip_bin}:{self.env['PATH']}")
        res = subprocess.run(
            ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=flip_env, input='y\n', text=True, capture_output=True
        )
        self.assertNotEqual(res.returncode, 0, 'Publishing a draft while awaiting confirmation must abort deletion')
        self.assertIn('draft=False', res.stderr)
        log_text = flip_log.read_text(encoding='utf-8')
        self.assertNotIn('-X DELETE', log_text, 'Zero DELETE calls may be sent when draft status changed')
        self.assertEqual(git(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1'), self.tag_commit)

    def test_p1_01_delete_release_catches_late_publish_after_ls_remote_and_newly_appeared_release(self):
        # P1-01 Case A: Draft transitions to published DURING remote tag ls-remote re-check ->
        # final tag+ID GitHub re-check runs AFTER ls-remote and MUST abort with zero DELETE/push/update-ref!
        state_flag = self.root / 'published-during-ls-remote'
        mock_bin = self.root / 'p101a-bin'
        mock_bin.mkdir()
        gh_log = self.root / 'p101a-gh.log'
        git_log = self.root / 'p101a-git.log'
        # Delegate to the isolated fixture `bin/git` (never parent PATH `git` hitting real GitHub, B9-36).
        orig_git = self.root / 'bin/git'
        (mock_bin / 'git').write_text(
            f'#!/bin/bash\n'
            f'echo "$*" >> "{git_log}"\n'
            f'if [ "$1" = "ls-remote" ]; then\n'
            f'  if [ -f "{state_flag}.seen1" ]; then touch "{state_flag}"; else touch "{state_flag}.seen1"; fi\n'
            f'fi\n'
            f'exec "{orig_git}" "$@"\n',
            encoding='utf-8',
        )
        (mock_bin / 'git').chmod(0o755)
        (mock_bin / 'gh').write_text(
            f'#!/bin/bash\n'
            f'echo "$*" >> "{gh_log}"\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
            f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
            f'  if [ -f "{state_flag}" ]; then\n'
            f'    echo \'{{"databaseId":11,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master"}}\'\n'
            f'  else\n'
            f'    echo \'{{"databaseId":11,"tagName":"v1.0.1","isDraft":true,"targetCommitish":"master"}}\'\n'
            f'  fi\n'
            f'  exit 0\n'
            f'fi\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/11" ]; then\n'
            f'  if [ -f "{state_flag}" ]; then echo \'{{"id":11,"tag_name":"v1.0.1","draft":false}}\'; else echo \'{{"id":11,"tag_name":"v1.0.1","draft":true}}\'; fi\n'
            f'  exit 0\n'
            f'fi\n'
            f'exit 99\n',
            encoding='utf-8',
        )
        (mock_bin / 'gh').chmod(0o755)
        env_a = dict(self.env, PATH=f"{mock_bin}:{self.env['PATH']}")
        res_a = subprocess.run(
            ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=env_a, input='y\n', text=True, capture_output=True, timeout=30
        )
        self.assertNotEqual(res_a.returncode, 0, 'Late draft->published flip during ls-remote must abort deletion')
        self.assertTrue(state_flag.exists(), 'Second ls-remote marker must have fired to simulate late draft->published flip')
        self.assertIn('draft=False', res_a.stderr, 'Abort must come from draft state flip, not an earlier query failure')
        self.assertNotIn('-X DELETE', gh_log.read_text(encoding='utf-8'))
        git_lines = git_log.read_text(encoding='utf-8').splitlines()
        self.assertFalse(any(line.startswith('push ') for line in git_lines), f'Unexpected git push: {git_lines}')
        self.assertFalse(any(line.startswith('update-ref -d') for line in git_lines), f'Unexpected update-ref -d: {git_lines}')
        self.assertEqual(git(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1'), self.tag_commit)

        # P1-01 Case B: Release initially missing, then appears before deletion -> MUST abort with zero tag deletes!
        appear_flag = self.root / 'release-appeared'
        mock_b = self.root / 'p101b-bin'
        mock_b.mkdir()
        gh_b_log = self.root / 'p101b-gh.log'
        (mock_b / 'gh').write_text(
            f'#!/bin/bash\n'
            f'echo "$*" >> "{gh_b_log}"\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
            f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
            f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
            f'  if [ -f "{appear_flag}" ]; then\n'
            f'    echo \'{{"databaseId":12,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master"}}\'\n'
            f'    exit 0\n'
            f'  else\n'
            f'    touch "{appear_flag}"\n'
            f'    echo "release not found" >&2\n'
            f'    exit 1\n'
            f'  fi\n'
            f'fi\n'
            f'exit 99\n',
            encoding='utf-8',
        )
        (mock_b / 'gh').chmod(0o755)
        env_b = dict(self.env, PATH=f"{mock_b}:{self.env['PATH']}")
        res_b = subprocess.run(
            ['/bin/bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=env_b, input='y\n', text=True, capture_output=True
        )
        self.assertNotEqual(res_b.returncode, 0, 'Release appearing after initial check must abort deletion')
        self.assertIn('appeared after initial check', res_b.stderr)
        self.assertEqual(git(self.root, 'rev-parse', '--verify', 'refs/tags/v1.0.1'), self.tag_commit)

    def test_p2_03_p2_04_publish_rejects_post_download_draft_mutation_and_appcast_tampering(self):
        # P2-03: Draft mutated right before PATCH (during final ls-remote after downloads) must abort BEFORE PATCH!
        self.seed_mock_release(release_id=777, draft=True, assets=['FluxMarkdown.dmg', 'FluxMarkdown-1.0.1-macports-source.tar.gz'])
        mutated_flag = self.root / 'mutated-after-download'
        orig_git = self.root / 'bin/git'
        p203_bin = self.root / 'p203-bin'
        p203_bin.mkdir()
        (p203_bin / 'git').write_text(
            f'#!/bin/bash\n'
            f'if [ "$1" = "ls-remote" ] && [ "$2" = "--tags" ]; then\n'
            f'  if [ -f "{mutated_flag}.seen1" ]; then\n'
            f'    python3 -c "import json,pathlib; p=pathlib.Path({str(self.root / "mock_release_state.json")!r}); d=json.loads(p.read_text()); d[\'tag_name\']=\'v9.9.9\'; d[\'body\']=\'tampered\'; p.write_text(json.dumps(d))"\n'
            f'  else\n'
            f'    touch "{mutated_flag}.seen1"\n'
            f'  fi\n'
            f'fi\n'
            f'exec "{orig_git}" "$@"\n',
            encoding='utf-8',
        )
        (p203_bin / 'git').chmod(0o755)
        # R46 F-33: Route both p203 and p204 PATH-override runs through `self.run_publish(...)`
        # so the suite's monotonic deadline and process-group watchdog protect every test!
        res_p203 = self.run_publish(extra_env={'PATH': f"{p203_bin}:{self.env['PATH']}"})
        self.assertNotEqual(res_p203.returncode, 0, 'Post-download draft rename/mutation must abort before PATCH')
        self.assertIn('tag_name mismatch', res_p203.stderr)
        self.assertNotIn('-X PATCH', (self.root / 'gh.log').read_text(encoding='utf-8'))

        # P2-04: Mutating target appcast.xml entry between preflight and commit MUST abort before push!
        self.seed_mock_release(release_id=778, draft=False, assets=['FluxMarkdown.dmg', 'FluxMarkdown-1.0.1-macports-source.tar.gz'])
        (self.root / 'gh.log').write_text('', encoding='utf-8')
        p204_bin = self.root / 'p204-bin'
        p204_bin.mkdir()
        orig_gh = self.root / 'bin/gh'
        (p204_bin / 'gh').write_text(
            f'#!/bin/bash\n'
            f'if ( [ "$1" = "release" ] && [ "$2" = "download" ] ) || ( [ "$1" = "api" ] && [[ "$*" == *"releases/assets/"* ]] ); then\n'
            f'  python3 -c "import pathlib; p=pathlib.Path({str(self.root / "appcast.xml")!r}); p.write_text(p.read_text().replace(\'<sparkle:version>1</sparkle:version>\', \'<sparkle:version>0</sparkle:version>\', 1))"\n'
            f'fi\n'
            f'exec "{orig_gh}" "$@"\n',
            encoding='utf-8',
        )
        (p204_bin / 'gh').chmod(0o755)
        res_p204 = self.run_publish(extra_env={'PATH': f"{p204_bin}:{self.env['PATH']}"})
        self.assertNotEqual(res_p204.returncode, 0, 'Mutated target appcast.xml item must abort before commit/push')
        self.assertIn('appcast.xml changed after preflight validation', res_p204.stderr)

    def test_publish_release_forwards_yes_and_non_interactive_and_rejects_conflicts(self):
        # Incompatible option combos fail fast at argument parsing before touching release state.
        for bad_args in (
            ['--yes', '--non-interactive'],
            ['--yes', '--feed-only'],
            ['--yes', '--finalize-homebrew', '1.0.1'],
            ['--non-interactive', '--finalize-homebrew', '1.0.1'],
        ):
            res = subprocess.run(
                ['/bin/bash', 'scripts/publish-release.sh', *bad_args],
                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=15
            )
            self.assertNotEqual(res.returncode, 0, f'Expected incompatible args {bad_args} to fail')
            self.assertIn('Incompatible options', res.stderr)

        # Verify --yes forwards --yes to update-homebrew-cask.sh and FLUX_NONINTERACTIVE=1 to generate-appcast.sh.
        hb_args_log = self.root / 'hb_forwarded_args.log'
        orig_hb = (self.root / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        # Wrap existing stub so it logs all arguments before executing with the last positional version arg.
        self.write_script(
            'scripts/update-homebrew-cask.sh',
            f'printf "%s\\n" "$*" > "{hb_args_log}"\n'
            'for _last in "$@"; do :; done\n'
            'set -- "$_last"\n' + orig_hb.split('\n', 2)[-1],
        )
        res_yes = self.run_publish(extra_args=['--expected-version', '1.0.1', '--yes'])
        self.assertEqual(res_yes.returncode, 0, res_yes.stdout + res_yes.stderr)
        self.assertEqual(hb_args_log.read_text(encoding='utf-8').strip(), '--yes 1.0.1')

    def test_update_homebrew_cask_pty_non_interactive_timeout_and_auto_yes(self):
        import pty, select, time

        # Set up an isolated checkout + bare tap remote to exercise REAL update-homebrew-cask.sh!
        iso = Path(tempfile.mkdtemp(prefix='flux-hb-prompt-test-'))
        self.addCleanup(lambda: shutil.rmtree(iso, ignore_errors=True))
        src_repo = iso / 'src'
        tap_bare = iso / 'tap-origin.git'
        tap_repo = iso / 'homebrew-tap'
        src_repo.mkdir()
        (src_repo / 'scripts').mkdir()
        (src_repo / 'scripts/homebrew').mkdir(parents=True)
        (src_repo / 'build/artifacts').mkdir(parents=True)
        for rel in (
            'scripts/update-homebrew-cask.sh',
            'scripts/release-repo-guard.sh',
            'scripts/git_index_sync.py',
            'scripts/install-flux-markdown.sh',
            'scripts/homebrew/flux-markdown-installer.rb.in',
        ):
            shutil.copy(ROOT / rel, src_repo / rel)
        (src_repo / 'scripts/update-homebrew-cask.sh').chmod(0o755)
        (src_repo / 'scripts/install-flux-markdown.sh').chmod(0o755)
        (src_repo / '.version').write_text('1.2.3\n', encoding='utf-8')
        dmg_stage = iso / 'dmg_stage'
        dmg_stage.mkdir()
        shutil.copy(src_repo / 'scripts/install-flux-markdown.sh', dmg_stage / 'install-flux-markdown.sh')
        (dmg_stage / 'install-flux-markdown.sh').chmod(0o755)
        app_contents = dmg_stage / 'FluxMarkdown.app/Contents'
        app_contents.mkdir(parents=True)
        (app_contents / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.xykong.Markdown',
            'CFBundleShortVersionString': '1.2.3',
        }))
        dmg = src_repo / 'build/artifacts/FluxMarkdown.dmg'
        subprocess.run(
            ['hdiutil', 'create', '-volname', 'FluxMarkdownTest', '-srcfolder', str(dmg_stage), '-ov', '-format', 'UDZO', str(dmg)],
            check=True, capture_output=True, text=True, timeout=30
        )
        dmg_sha = hashlib.sha256(dmg.read_bytes()).hexdigest()

        git(iso, 'init', '--bare', str(tap_bare))
        git(iso, 'clone', str(tap_bare), str(tap_repo))
        git(tap_repo, 'checkout', '-B', 'master')
        git(tap_repo, 'config', 'user.name', 'Test Maintainer')
        git(tap_repo, 'config', 'user.email', 'test@example.com')
        (tap_repo / 'Casks').mkdir()
        (tap_repo / 'Drafts').mkdir()
        seed_cask = (
            'cask "flux-markdown" do\n'
            '  version "1.0.0"\n'
            '  sha256 "' + ('0' * 64) + '"\n'
            '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
            '  name "FluxMarkdown"\n'
            '  homepage "https://github.com/xykong/flux-markdown"\n'
            '  livecheck do\n'
            '    url :stable\n'
            '    strategy :github_latest\n'
            '  end\n'
            '  depends_on :macos\n'
            '  app "FluxMarkdown.app"\n'
            'end\n'
        )
        (tap_repo / 'Casks/flux-markdown.rb').write_text(seed_cask, encoding='utf-8')
        (tap_repo / 'Drafts/flux-markdown-official.rb').write_text(seed_cask, encoding='utf-8')
        git(tap_repo, 'add', 'Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb')
        git(tap_repo, 'commit', '-m', 'seed casks')
        git(tap_repo, 'push', '-u', 'origin', 'master')

        base_env = clean_git_env({
            'HOMEBREW_TAP_DIR': str(tap_repo),
            'HOMEBREW_TAP_REPO': 'xykong/homebrew-tap',
            'FLUX_ALLOW_LOCAL_TAP_ORIGIN': '1',
            'FLUX_DMG_PATH': str(dmg),
            'FLUX_EXPECTED_DMG_SHA256': dmg_sha,
        })
        base_env.pop('CI', None)

        def run_in_pty(args, extra_env=None, timeout=20.0):
            env = dict(base_env)
            if extra_env:
                env.update(extra_env)
            master_fd, slave_fd = pty.openpty()
            try:
                proc = subprocess.Popen(
                    ['/bin/bash', str(src_repo / 'scripts/update-homebrew-cask.sh'), *args],
                    cwd=src_repo,
                    env=env,
                    stdin=slave_fd,
                    stdout=slave_fd,
                    stderr=slave_fd,
                    close_fds=True,
                )
            finally:
                os.close(slave_fd)
            chunks = []
            deadline = time.monotonic() + timeout
            try:
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        proc.kill()
                        proc.wait(timeout=5)
                        self.fail(f'update-homebrew-cask.sh hung in PTY for args={args}; output={b"".join(chunks).decode("utf-8", "replace")}')
                    rlist, _, _ = select.select([master_fd], [], [], min(0.2, remaining))
                    if rlist:
                        try:
                            data = os.read(master_fd, 4096)
                            if data:
                                chunks.append(data)
                            else:
                                break
                        except OSError:
                            break
                    elif proc.poll() is not None:
                        break
                rc = proc.wait(timeout=5)
            finally:
                os.close(master_fd)
            return rc, b''.join(chunks).decode('utf-8', 'replace')

        # 1) --non-interactive inside a real PTY must exit 2 immediately with pending handoff (no prompt hang).
        rc_ni, out_ni = run_in_pty(['--non-interactive', '1.2.3'])
        self.assertEqual(rc_ni, 2, out_ni)
        self.assertIn('Non-interactive mode', out_ni)
        pending_file = tap_repo / '.flux-cask-pending-v1.2.3.json'
        self.assertTrue(pending_file.is_file(), 'Expected pending handoff file from --non-interactive')
        pending_file.unlink()
        git(tap_repo, 'checkout', '--', 'Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb')

        # 2) Interactive PTY with NO input and FLUX_PROMPT_TIMEOUT_SECONDS=1 must time out cleanly and exit 2.
        t0 = time.monotonic()
        rc_to, out_to = run_in_pty(['1.2.3'], extra_env={'FLUX_PROMPT_TIMEOUT_SECONDS': '1'}, timeout=15.0)
        elapsed = time.monotonic() - t0
        self.assertEqual(rc_to, 2, out_to)
        self.assertLess(elapsed, 12.0, f'Expected prompt timeout near 1s, took {elapsed:.1f}s')
        self.assertIn('timed out or reached EOF', out_to)
        self.assertTrue(pending_file.is_file(), 'Expected pending handoff file after prompt timeout')
        pending_file.unlink()
        git(tap_repo, 'checkout', '--', 'Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb')

        # 3) --yes commits, pushes, verifies remote blobs, writes receipt, and exits 0 without waiting on stdin.
        rc_yes, out_yes = run_in_pty(['--yes', '1.2.3'])
        self.assertEqual(rc_yes, 0, out_yes)
        self.assertIn('Auto-confirmed (--yes)', out_yes)
        self.assertIn('Both cask files match the published tap', out_yes)
        self.assertFalse(pending_file.exists())
        self.assertIn(dmg_sha, git(tap_repo, 'show', 'origin/master:Casks/flux-markdown.rb'))
        self.assertIn(dmg_sha, git(tap_repo, 'show', 'origin/master:Drafts/flux-markdown-official.rb'))


if __name__ == '__main__':
    unittest.main()
