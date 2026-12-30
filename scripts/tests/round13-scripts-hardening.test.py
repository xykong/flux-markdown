#!/usr/bin/env python3
"""Regression tests for Round 13 build, release, installer, diagnostic, and verification hardening (B13-01..B13-47)."""
from __future__ import annotations

import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


import atexit

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r13-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R13 = create_suite_ql_isolation_dir('flux-r13-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    # B27-37: Strip ALL inherited FLUX_QL_USER_* coordination variables before setting isolated paths!
    env = {k: v for k, v in os.environ.items() if not k.startswith(('GIT_', 'FLUX_QL_USER_'))}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit.state')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R13)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str, check: bool = True) -> str:
    res = subprocess.run(
        ['git', *args],
        cwd=cwd,
        env=clean_git_env(),
        capture_output=True,
        text=True,
        check=check,
    )
    return res.stdout.strip()


def make_disposable_app(
    app_path: Path,
    *,
    bundle_id: str = 'com.xykong.Markdown',
    ext_id: str = 'com.xykong.Markdown.QuickLook',
    xpc_id: str = 'com.xykong.Markdown.SearchLauncher',
    version: str = '1.2.3',
    build: str = '3',
    marker: str = 'v1',
    with_nested: bool = True,
    exe_body: str | None = None,
) -> Path:
    contents = app_path / 'Contents'
    (contents / 'MacOS').mkdir(parents=True, exist_ok=True)
    (contents / 'Resources').mkdir(parents=True, exist_ok=True)
    if with_nested:
        appex = contents / 'PlugIns/MarkdownPreview.appex'
        xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
        for sub, exe_name, bid in [
            (xpc, 'FluxMarkdownSearchLauncher', xpc_id),
            (appex, 'MarkdownPreview', ext_id),
        ]:
            (sub / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
            (sub / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': bid,
                'CFBundleExecutable': exe_name,
                'CFBundlePackageType': 'XPC!',
                'CFBundleShortVersionString': version,
                'CFBundleVersion': build,
            }))
            sub_exe = sub / 'Contents/MacOS' / exe_name
            sub_exe.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            sub_exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': bundle_id,
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': version,
        'CFBundleVersion': build,
    }))
    (contents / 'Resources/marker').write_text(marker, encoding='utf-8')
    exe = contents / 'MacOS/FluxMarkdown'
    exe.write_text(
        exe_body or (
            '#!/bin/bash\n'
            'if [ "$1" = "--default-md-roles" ]; then printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'; exit 0; fi\n'
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'exit 0\n'
        ),
        encoding='utf-8',
    )
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_open_ack_shim(path: Path) -> Path:
    """B14-14: Simulate macOS `open -W -n -g -o <ack_file> --env FLUX_REGISTER_ONLY_ACK_TOKEN=<tok>`."""
    path.write_text(
        '#!/bin/bash\n'
        'ack_file=""; ack_token=""\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  case "$1" in\n'
        '    -o|--stdout) ack_file="$2"; shift 2 ;;\n'
        '    --env)\n'
        '      case "$2" in\n'
        '        FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;;\n'
        '      esac\n'
        '      shift 2 ;;\n'
        '    *) shift ;;\n'
        '  esac\n'
        'done\n'
        'if [ -n "$ack_file" ] && [ -n "$ack_token" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$ack_token" > "$ack_file"\n'
        'fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


def make_defaults_shim(
    path: Path,
    store: Path,
    *,
    write_log: Path | None = None,
    slow_write_sec: float = 0.0,
    slow_write_marker: Path | None = None,
) -> Path:
    log_snip = f'    open({str(write_log)!r}, "a").write(" ".join(sys.argv[1:]) + "\\n")\n' if write_log else ''
    marker_snip = (
        f'    import time; pathlib.Path({str(slow_write_marker)!r}).write_text(f"{{time.time():.6f}}", encoding="utf-8")\n'
        if slow_write_marker
        else ''
    )
    sleep_snip = f'    import time; time.sleep({slow_write_sec})\n' if slow_write_sec > 0 else ''
    path.write_text(
        f'#!/usr/bin/env python3\n'
        f'import pathlib, plistlib, sys\n'
        f'store = pathlib.Path({str(store)!r})\n'
        f'cmd = sys.argv[1]\n'
        f'if cmd == "domains":\n'
        f'    print("com.apple.preferences.extensions.QuickLook" if store.exists() else "")\n'
        f'    sys.exit(0)\n'
        f'if cmd == "export":\n'
        f'    if not store.exists():\n'
        f'        sys.stderr.write("Domain does not exist\\n"); sys.exit(1)\n'
        f'    data = store.read_bytes()\n'
        f'    if sys.argv[3] == "-": sys.stdout.buffer.write(data)\n'
        f'    else: pathlib.Path(sys.argv[3]).write_bytes(data)\n'
        f'    sys.exit(0)\n'
        f'if cmd == "write":\n'
        f'{log_snip}'
        f'{marker_snip}'
        f'{sleep_snip}'
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    key, kind = sys.argv[3], sys.argv[4]\n'
        f'    if kind == "-array": d[key] = sys.argv[5:]\n'
        f'    elif kind == "-bool": d[key] = sys.argv[5].lower() in ("true", "1", "yes")\n'
        f'    store.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n'
        f'if cmd == "delete":\n'
        f'{log_snip}'
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    if sys.argv[3] not in d:\n'
        f'        sys.stderr.write("Domain/key does not exist\\n"); sys.exit(1)\n'
        f'    del d[sys.argv[3]]\n'
        f'    store.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n',
        encoding='utf-8',
    )
    path.chmod(0o755)
    return path


class Round13ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B13-01 (P1) & B13-15: Resume holds back rejected Portfile commit; latest-only manifest blocks next prep

    def test_b13_01_resume_holds_back_unverified_portfile_commit(self):
        with tempfile.TemporaryDirectory(prefix='flux-b13-01-') as d:
            tmp = Path(d)
            origin = tmp / 'origin.git'
            repo = tmp / 'repo'
            git_run(tmp, 'init', '--bare', '-b', 'master', str(origin))
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', str(origin))
            (repo / 'scripts').mkdir()
            for name in ('release.sh', 'release-repo-guard.sh', 'release-manifest.py'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
                (repo / 'scripts' / name).chmod(0o755)
            # Fail build-release-remotely.sh right after initial push to verify rejected Portfile was NOT pushed,
            # while recording a marker file so preflight failures cannot pass silently (B14-17)!
            builder_marker = tmp / 'builder.ran'
            br = repo / 'scripts/build-release-remotely.sh'
            br.write_text(
                f'#!/bin/bash\n'
                f'echo "builder-invoked" > "{builder_marker}"\n'
                f'echo "simulated remote build failure" >&2\n'
                f'exit 1\n',
                encoding='utf-8',
            )
            br.chmod(0o755)
            (repo / 'appcast.xml').write_text(
                '<?xml version="1.0"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><language>en</language></channel></rss>\n',
                encoding='utf-8',
            )
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3] - 2026-12-23\n- Fix\n', encoding='utf-8')
            (repo / 'macports').mkdir()
            (repo / 'macports/Portfile').write_text(
                'PortSystem 1.0\n'
                'github.setup        xykong flux-markdown 1.2.2 v\n'
                'checksums           rmd160  ' + ('0' * 40) + ' \\\n'
                '                    sha256  ' + ('0' * 64) + ' \\\n'
                '                    size    100\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)
            git_run(repo, 'push', 'origin', 'master', 'v1.2.3')

            # Simulate a previously committed Portfile that failed verify-portfile-blob (no verified digest binding!).
            (repo / 'macports/Portfile').write_text(
                'PortSystem 1.0\n'
                'github.setup        xykong flux-markdown 1.2.3 v\n'
                'checksums           rmd160  ' + ('a' * 40) + ' \\\n'
                '                    sha256  ' + ('b' * 64) + ' \\\n'
                '                    size    999\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): unverified rejected portfile')
            rejected_head = git_run(repo, 'rev-parse', 'HEAD')

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            notes_text = '## Release Notes\n- Fix\n'
            (repo / 'release_notes_tmp.md').write_text(notes_text, encoding='utf-8')
            (art / 'release-notes-v1.2.3.md').write_text(notes_text, encoding='utf-8')
            (art / 'prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'commit': tag_commit,
                'tag_oid': tag_commit,
                'notes_path': 'build/artifacts/release-notes-v1.2.3.md',
                'notes_sha256': hashlib.sha256(notes_text.encode()).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }), encoding='utf-8')

            # Thin git wrapper returning canonical GitHub origin URL for remote get-url while executing real push/ls-remote!
            shims = tmp / 'shims'
            shims.mkdir()
            real_git = shutil.which('git')
            (shims / 'git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "remote" ] && [ "$2" = "get-url" ]; then\n'
                f'  echo "https://github.com/xykong/flux-markdown.git"\n'
                f'  exit 0\n'
                f'fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (shims / 'git').chmod(0o755)
            # B14-17: Implement the real `gh api repos/xykong/flux-markdown --jq .full_name` preflight query
            # AND fail closed on unexpected gh invocations so preflight errors can never masquerade as holdback!
            (shims / 'gh').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                'echo "unexpected gh invocation: $*" >&2\n'
                'exit 99\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)

            res = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/release.sh'), '--resume'],
                cwd=repo,
                env=clean_git_env(
                    PATH=f'{shims}:{os.environ["PATH"]}',
                    RELEASE_REMOTE_BUILD='1',
                    RELEASE_PREPARE_ONLY='1',
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(res.returncode, 0, 'Simulated build failure must abort resume')
            self.assertTrue(builder_marker.is_file(), f'Resume must reach build-release-remotely.sh (stdout={res.stdout!r}, stderr={res.stderr!r})')
            self.assertIn('simulated remote build failure', res.stderr)
            remote_master = git_run(origin, 'rev-parse', 'refs/heads/master')
            self.assertEqual(remote_master, tag_commit, 'Rejected unverified Portfile commit MUST NOT be pushed to origin/master')
            self.assertNotEqual(remote_master, rejected_head)

            # B14-17 positive control: supply a verified Portfile successor derived from tag_commit + tarball
            # and confirm resume DOES push that verified successor to origin/master!
            git_run(repo, 'reset', '--hard', tag_commit)
            tarball = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
            tar_bytes = b'verified-macports-tarball-payload'
            tarball.write_bytes(tar_bytes)
            rmd160 = subprocess.check_output(['openssl', 'dgst', '-rmd160', str(tarball)], text=True).strip().split()[-1]
            sha256 = hashlib.sha256(tar_bytes).hexdigest()
            t_size = len(tar_bytes)
            verified_portfile = (
                'PortSystem 1.0\n'
                'github.setup        xykong flux-markdown 1.2.3 v\n'
                f'checksums           rmd160  {rmd160} \\\n'
                f'                    sha256  {sha256} \\\n'
                f'                    size    {t_size}\n'
            )
            (repo / 'macports/Portfile').write_text(verified_portfile, encoding='utf-8')
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): verified portfile checksums')
            verified_head = git_run(repo, 'rev-parse', 'HEAD')
            (art / '.portfile-verified-v1.2.3.sha256').write_text(
                hashlib.sha256(verified_portfile.encode('utf-8')).hexdigest() + '\n',
                encoding='utf-8',
            )
            builder_marker.unlink()
            res_pos = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/release.sh'), '--resume'],
                cwd=repo,
                env=clean_git_env(
                    PATH=f'{shims}:{os.environ["PATH"]}',
                    RELEASE_REMOTE_BUILD='1',
                    RELEASE_PREPARE_ONLY='1',
                ),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(res_pos.returncode, 0)
            self.assertTrue(builder_marker.is_file(), f'Positive control must reach builder (stderr={res_pos.stderr!r})')
            self.assertEqual(
                git_run(origin, 'rev-parse', 'refs/heads/master'),
                verified_head,
                'Positive control: verified Portfile successor MUST be pushed to origin/master',
            )

    def test_b13_15_latest_only_unpublished_manifest_blocks_next_preparation(self):
        with tempfile.TemporaryDirectory(prefix='flux-b13-15-') as d:
            repo = Path(d)
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            (art / 'release-manifest.json').write_text(json.dumps({
                'version': '1.0.0',
                'tag': 'v1.0.0',
                'commit': 'a' * 40,
                'sha256': {'build/artifacts/FluxMarkdown.dmg': '0' * 64},
            }), encoding='utf-8')
            rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            start = rel_src.index('guard_unpublished_manifests()')
            end = rel_src.index('check_remote_tag_absent()')
            fn_src = rel_src[start:end]
            r = subprocess.run(
                ['/bin/bash', '-c', f'{fn_src}\nguard_unpublished_manifests 1.1.0'],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0, 'Latest-only unpublished manifest for v1.0.0 must block preparing v1.1.0')
            self.assertIn('v1.0.0', r.stderr)

    # MARK: - B13-02 (P1), B13-03 (P1), B13-16, B13-17: delete_release.sh hardening

    def _setup_delete_fixture(self, tmp: Path):
        origin = tmp / 'origin.git'
        repo = tmp / 'repo'
        git_run(tmp, 'init', '--bare', '-b', 'master', str(origin))
        repo.mkdir()
        git_run(repo, 'init', '-b', 'master')
        git_run(repo, 'config', 'user.email', 'test@example.com')
        git_run(repo, 'config', 'user.name', 'Test')
        git_run(repo, 'remote', 'add', 'origin', str(origin))
        (repo / 'scripts').mkdir()
        for name in ('delete_release.sh', 'release-repo-guard.sh'):
            shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / 'scripts' / name).chmod(0o755)
        (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
        git_run(repo, 'add', '.')
        git_run(repo, 'commit', '-m', 'init')
        tag_commit = git_run(repo, 'rev-parse', 'HEAD')
        git_run(repo, 'tag', 'v1.2.3', tag_commit)
        git_run(repo, 'push', 'origin', 'master', 'v1.2.3')
        shims = tmp / 'shims'
        shims.mkdir()
        real_git = shutil.which('git')
        (shims / 'git').write_text(
            f'#!/bin/bash\n'
            f'if [ "$1" = "remote" ] && [ "$2" = "get-url" ]; then echo "https://github.com/xykong/flux-markdown.git"; exit 0; fi\n'
            f'exec "{real_git}" "$@"\n',
            encoding='utf-8',
        )
        (shims / 'git').chmod(0o755)
        return origin, repo, shims, tag_commit

    def test_b13_02_b13_03_b13_16_b13_17_delete_release_hardening(self):
        # 1. B13-02: Replacement release B (202) visible & deleted, prior unresolved A (101) readback 502 -> tags stay!
        with tempfile.TemporaryDirectory(prefix='flux-b13-02-') as d:
            tmp = Path(d)
            origin, repo, shims, tag_commit = self._setup_delete_fixture(tmp)
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            (art / 'delete-recovery-xykong_flux-markdown-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'repo': 'xykong/flux-markdown',
                'release_id': 101,
                'unresolved_release_ids': [101],
                'reconciled_release_ids': [],
                'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
            }), encoding='utf-8')
            deleted_b = tmp / 'deleted_b'
            (shims / 'gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [[ "$2" == "repos/xykong/flux-markdown/releases?"* ]]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{deleted_b}" ]; then echo "release not found" >&2; exit 1; fi\n'
                f'  echo \'{{"databaseId":202,"tagName":"v1.2.3","isDraft":false,"targetCommitish":"master"}}\'\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{deleted_b}"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [[ "$2" == *"/releases/202" ]]; then\n'
                f'  if [ -f "{deleted_b}" ]; then printf "HTTP/2 404\\r\\n\\r\\n{{\\"status\\":\\"404\\"}}\\n"; exit 1; fi\n'
                f'  echo \'{{"id":202,"tag_name":"v1.2.3","draft":false,"body":"","assets":[]}}\'\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [[ "$2" == *"/releases/101" ]]; then\n'
                f'  echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1\n'
                f'fi\n'
                f'exit 1\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/delete_release.sh'), '1.2.3'],
                input='y\n', cwd=repo,
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'Unresolved prior release A (502) must block tag deletion even after deleting B')
            self.assertEqual(git_run(repo, 'rev-parse', 'refs/tags/v1.2.3'), tag_commit)
            self.assertEqual(git_run(origin, 'rev-parse', 'refs/tags/v1.2.3'), tag_commit)

        # 2. B13-03: Mixed 502 + "release not found" at final by-tag check MUST NOT authorize tag deletion!
        with tempfile.TemporaryDirectory(prefix='flux-b13-03-') as d:
            tmp = Path(d)
            origin, repo, shims, tag_commit = self._setup_delete_fixture(tmp)
            deleted = tmp / 'deleted'
            (shims / 'gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [[ "$2" == "repos/xykong/flux-markdown/releases?"* ]]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{deleted}" ]; then echo "gh: release not found (HTTP 502)" >&2; exit 1; fi\n'
                f'  echo \'{{"databaseId":205,"tagName":"v1.2.3","isDraft":false,"targetCommitish":"master"}}\'\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{deleted}"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [[ "$2" == *"/releases/205" ]]; then\n'
                f'  if [ -f "{deleted}" ]; then printf "HTTP/2 404\\r\\n\\r\\n{{\\"status\\":\\"404\\"}}\\n"; exit 1; fi\n'
                f'  echo \'{{"id":205,"tag_name":"v1.2.3","draft":false,"body":"","assets":[]}}\'\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 1\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/delete_release.sh'), '1.2.3'],
                input='y\n', cwd=repo,
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'Mixed 502/release-not-found must NOT authorize tag deletion')
            self.assertEqual(git_run(repo, 'rev-parse', 'refs/tags/v1.2.3'), tag_commit)
            self.assertEqual(git_run(origin, 'rev-parse', 'refs/tags/v1.2.3'), tag_commit)

        # 3. B13-16: Reconciling last carried ID commits steps.github_release="deleted" atomically in ONE write!
        with tempfile.TemporaryDirectory(prefix='flux-b13-16-') as d:
            tmp = Path(d)
            origin, repo, shims, tag_commit = self._setup_delete_fixture(tmp)
            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            rec_file = art / 'delete-recovery-xykong_flux-markdown-v1.2.3.json'
            rec_file.write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'repo': 'xykong/flux-markdown',
                'release_id': None,
                'unresolved_release_ids': [303],
                'reconciled_release_ids': [],
                'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
            }), encoding='utf-8')
            # Force remote tag push to fail right after reconciliation so we inspect the persisted journal!
            real_git = shutil.which('git')
            (shims / 'git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "remote" ] && [ "$2" = "get-url" ]; then echo "https://github.com/xykong/flux-markdown.git"; exit 0; fi\n'
                f'if [ "$1" = "push" ]; then echo "simulated push fail" >&2; exit 1; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (shims / 'git').chmod(0o755)
            (shims / 'gh').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [[ "$2" == "repos/xykong/flux-markdown/releases?"* ]]; then echo "[]"; exit 0; fi\n'
                'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                'if [ "$1" = "api" ] && [[ "$2" == *"/releases/303" ]]; then printf "HTTP/2 404\\r\\n\\r\\n{\\"status\\":\\"404\\"}\\n"; exit 1; fi\n'
                'exit 1\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/delete_release.sh'), '1.2.3'],
                input='y\n', cwd=repo,
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0)
            saved = json.loads(rec_file.read_text(encoding='utf-8'))
            self.assertEqual(saved['steps']['github_release'], 'deleted')
            self.assertEqual(saved['unresolved_release_ids'], [])
            self.assertIn(303, saved['reconciled_release_ids'])

        # 4. B13-17: Unidentified unknown journal is NOT masked by unrelated numeric ID 777 in either scan order!
        for first_name, second_name in (
            ('delete-recovery-xykong_flux-markdown-v1.2.3-a-noid.json', 'delete-recovery-xykong_flux-markdown-v1.2.3-z-777.json'),
            ('delete-recovery-xykong_flux-markdown-v1.2.3-z-noid.json', 'delete-recovery-xykong_flux-markdown-v1.2.3-a-777.json'),
        ):
            with tempfile.TemporaryDirectory(prefix='flux-b13-17-') as d:
                tmp = Path(d)
                origin, repo, shims, tag_commit = self._setup_delete_fixture(tmp)
                art = repo / 'build/artifacts'
                art.mkdir(parents=True)
                (art / first_name).write_text(json.dumps({
                    'version': '1.2.3', 'tag': 'v1.2.3', 'repo': 'xykong/flux-markdown',
                    'release_id': None, 'unresolved_release_ids': [], 'reconciled_release_ids': [],
                    'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
                }), encoding='utf-8')
                (art / second_name).write_text(json.dumps({
                    'version': '1.2.3', 'tag': 'v1.2.3', 'repo': 'xykong/flux-markdown',
                    'release_id': 777, 'unresolved_release_ids': [777], 'reconciled_release_ids': [],
                    'steps': {'github_release': 'unknown', 'remote_tag': 'pending', 'local_tag': 'pending'},
                }), encoding='utf-8')
                (shims / 'gh').write_text(
                    '#!/bin/bash\n'
                    'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                    'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                    'if [ "$1" = "api" ] && [[ "$2" == "repos/xykong/flux-markdown/releases?"* ]]; then echo "[]"; exit 0; fi\n'
                    'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                    'if [ "$1" = "api" ] && [[ "$2" == *"/releases/777" ]]; then printf "HTTP/2 404\\r\\n\\r\\n{\\"status\\":\\"404\\"}\\n"; exit 1; fi\n'
                    'exit 1\n',
                    encoding='utf-8',
                )
                (shims / 'gh').chmod(0o755)
                r = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/delete_release.sh'), '1.2.3'],
                    input='y\n', cwd=repo,
                    env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}'),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r.returncode, 0, f'MISSING_ID must block tag deletion ({first_name}, {second_name})')
                self.assertIn('without a positive release_id', r.stderr)
                self.assertEqual(git_run(repo, 'rev-parse', 'refs/tags/v1.2.3'), tag_commit)

    # MARK: - B13-04 (P1), B13-05, B13-08, B13-09, B13-11, B13-12: Vendor installer hardening

    def test_b13_04_05_08_09_11_12_vendor_installer_hardening(self):
        # 1. B13-04: Group-wide SIGTERM while delayed repair worker is running stops & reaps worker before rollback/exit!
        with tempfile.TemporaryDirectory(prefix='flux-b13-04-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            worker_started = tmp / 'worker.started'
            late_write = tmp / 'late.write'
            worker_pid_f = tmp / 'worker.pid'
            src = make_disposable_app(
                tmp / 'src/FluxMarkdown.app',
                marker='new',
                exe_body=(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "--default-md-state" ]; then echo "{{}}"; exit 0; fi\n'
                    f'echo $$ > "{worker_pid_f}"\n'
                    f'touch "{worker_started}"\n'
                    f'sleep 1.2\n'
                    f'echo "late" > "{late_write}"\n'
                    f'exit 0\n'
                ),
            )
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            proc = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop)),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
            )
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not worker_started.is_file():
                    time.sleep(0.02)
                self.assertTrue(worker_started.is_file(), 'Repair worker did not start')
                os.killpg(proc.pid, signal.SIGTERM)
                proc.communicate(timeout=10)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=5)
            time.sleep(1.5)
            self.assertFalse(late_write.exists(), 'Group-wide SIGTERM must stop detached worker before it can write late')
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'old')

        # 2. B13-05: Pre-placement --default-md-state timeout performs ZERO renames on old bundle and leaks NO stage dir!
        with tempfile.TemporaryDirectory(prefix='flux-b13-05-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            old_stat = os.lstat(old_app)
            src = make_disposable_app(
                tmp / 'src/FluxMarkdown.app',
                marker='new',
                exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then sleep 10; fi\nexit 0\n',
            )
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(
                    FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(noop), FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='0.4',
                ),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 124, r.stderr)
            after_stat = os.lstat(old_app)
            self.assertEqual((after_stat.st_dev, after_stat.st_ino), (old_stat.st_dev, old_stat.st_ino))
            self.assertEqual(list(apps.glob('.flux-install.*')), [apps / '.flux-install.flock'], 'No stage dir should be leaked')

        # 3. B13-08: parse_ql_election_output handles leading `-` disabled row cleanly without Perl consuming it as a switch!
        v_src = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        fn = v_src[v_src.index('parse_ql_election_output()'):v_src.index('snapshot_ql_election()')]
        ext_p = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
        disabled_row = f'-    com.xykong.Markdown.QuickLook(1.0) Path = {ext_p}'
        r_dis = subprocess.run(
            ['/bin/bash', '-c', f'{fn}\nparse_ql_election_output {shlex.quote(disabled_row)} {shlex.quote(ext_p)}'],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(r_dis.stdout.strip(), 'disabled')

        # 4. B13-09: Incomplete vendor ledger (hasPreDisplayOrder=true, preDisplayOrder=None) performs ZERO defaults mutations!
        with tempfile.TemporaryDirectory(prefix='flux-b13-09v-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.xykong.Markdown.QuickLook', 'com.user.Custom'], 'userHasOrdered': True}))
            wlog = tmp / 'defaults-writes.log'
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs, write_log=wlog)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            src = make_disposable_app(
                tmp / 'src/FluxMarkdown.app',
                marker='new',
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                    'cat > "$FLUX_QL_CHANGE_LEDGER" <<\'JSON\'\n'
                    '{"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook","com.user.Custom"],"hasPreDisplayOrder":true,"preDisplayOrder":null,"wroteUserHasOrdered":false}\n'
                    'JSON\n'
                    'exit 42\n'
                ),
            )
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r.returncode, 42)
            self.assertFalse(wlog.exists(), 'Incomplete vendor ledger must issue ZERO defaults write/delete calls')
            self.assertEqual(plistlib.loads(prefs.read_bytes())['displayOrder'], ['com.xykong.Markdown.QuickLook', 'com.user.Custom'])

        # 5. B13-11: Empty & unreadable .flux-install.unresolved-owner block competing vendor install!
        with tempfile.TemporaryDirectory(prefix='flux-b13-11v-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new')
            marker = apps / '.flux-install.unresolved-owner'
            marker.write_text('', encoding='utf-8')
            r_empty = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(FLUX_INSTALL_LOCK_TIMEOUT='1'),
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_empty.returncode, 0, 'Empty ownership marker must fail closed')
            marker.write_text('999999\n', encoding='utf-8')
            marker.chmod(0o000)
            try:
                r_unr = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                    env=clean_git_env(FLUX_INSTALL_LOCK_TIMEOUT='1'),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(r_unr.returncode, 0, 'Unreadable ownership marker must fail closed')
            finally:
                marker.chmod(0o600)

        # 6. B13-12 & B14-18: Hanging legacy no-ledger rollback write is bounded by FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS!
        with tempfile.TemporaryDirectory(prefix='flux-b13-12-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            slow_write_started = tmp / 'slow-write.started'
            mutated_marker = tmp / 'prefs-mutated.ok'
            defaults_shim = make_defaults_shim(
                tmp / 'defaults',
                prefs,
                slow_write_sec=10.0,
                slow_write_marker=slow_write_started,
            )
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            # B14-18: Pass paths via positional argv (never embedded Python repr inside single quotes!)
            # and verify BOTH preference mutation AND slow rollback invocation actually executed!
            src = make_disposable_app(
                tmp / 'src/FluxMarkdown.app',
                marker='new',
                exe_body=(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "--default-md-state" ]; then echo "{{}}"; exit 0; fi\n'
                    f'/usr/bin/python3 -c \'import pathlib, plistlib, sys; '
                    f'pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps({{"displayOrder":["com.xykong.Markdown.QuickLook","com.other.QL"],"userHasOrdered":True}})); '
                    f'pathlib.Path(sys.argv[2]).write_text("mutated", encoding="utf-8")\' '
                    f'"{prefs}" "{mutated_marker}"\n'
                    f'exit 42\n'
                ),
            )
            t0 = time.monotonic()
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=clean_git_env(
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop),
                    FLUX_QL_ALLOW_LEGACY_NO_LEDGER_ROLLBACK='1',
                    FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS='0.5',
                ),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r.returncode, 42)
            self.assertTrue(mutated_marker.is_file(), 'Repair helper must actually mutate preferences before failing')
            self.assertTrue(slow_write_started.is_file(), 'Legacy rollback must actually invoke the slow defaults write')
            slow_elapsed = time.time() - float(slow_write_started.read_text(encoding='utf-8').strip())
            self.assertLess(slow_elapsed, 4.0, f'Slow rollback defaults write must be aborted promptly after 0.5s timeout (took {slow_elapsed:.2f}s)')
            self.assertLess(elapsed, 9.0, f'Legacy rollback write must be bounded below 10s sleep, took {elapsed:.2f}s')

    # MARK: - B13-06, B13-07, B13-09, B13-10, B13-11, B13-13, B13-14: Dev installer hardening

    def test_b13_06_07_09_10_11_13_14_dev_installer_hardening(self):
        # 1. B13-06: Signed bundle with wrong host CFBundleIdentifier is rejected without touching existing destination!
        with tempfile.TemporaryDirectory(prefix='flux-b13-06-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            old_app = make_disposable_app(apps / 'FluxMarkdown.app', marker='keep-me', with_nested=True)
            wrong_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', bundle_id='com.example.OtherApp', marker='wrong', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(wrong_src)],
                env=clean_git_env(FLUX_INSTALL_APPDIR=str(apps), FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'Mismatched host CFBundleIdentifier must be rejected')
            self.assertEqual((old_app / 'Contents/Resources/marker').read_text(encoding='utf-8'), 'keep-me')

        # 2. B13-07 & B13-14: Failed upgrade after lsregister re-registers restored host & extension;
        #    AND post-commit stalled duti times out cleanly while keeping installed app!
        with tempfile.TemporaryDirectory(prefix='flux-b13-07-14-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old-app', with_nested=True)
            new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-app', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            reg_log = tmp / 'reg.log'
            ls_shim = tmp / 'lsregister'
            ls_shim.write_text(f'#!/bin/bash\necho "lsregister $*" >> "{reg_log}"\nexit 0\n', encoding='utf-8')
            ls_shim.chmod(0o755)
            ext_path = apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
            pk_shim = tmp / 'pluginkit'
            pk_shim.write_text(
                f'#!/bin/bash\n'
                f'echo "pluginkit $*" >> "{reg_log}"\n'
                f'if [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {ext_path}"; exit 0; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            (tools / 'qlmanage').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (tools / 'qlmanage').chmod(0o755)
            # Fail open with rc=42 -> triggers rollback & B13-07 re-registration of restored previous.app!
            (tools / 'open').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
            (tools / 'open').chmod(0o755)
            r_fail = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)],
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(ls_shim), FLUX_PLUGINKIT_BIN=str(pk_shim),
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_fail.returncode, 42, r_fail.stderr)
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'old-app')
            log_text = reg_log.read_text(encoding='utf-8')
            self.assertGreaterEqual(log_text.count('lsregister -f'), 2, f'Restored app must be re-registered via lsregister:\n{log_text}')
            self.assertIn(f'pluginkit -a {ext_path.resolve()}', log_text, f'Restored appex must be re-registered via pluginkit -a:\n{log_text}')

            # B13-14 & B14-14: Now let open succeed with valid per-run host ack, but stall duti -> must time out boundedly AND leave new-app installed!
            make_open_ack_shim(tools / 'open')
            (tools / 'duti').write_text('#!/bin/bash\nsleep 30\n', encoding='utf-8')
            (tools / 'duti').chmod(0o755)
            t0 = time.monotonic()
            r_duti = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), '--set-default-editor', 'Release', 'true', 'release', str(new_src)],
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(ls_shim), FLUX_PLUGINKIT_BIN=str(pk_shim),
                    FLUX_INSTALL_CMD_TIMEOUT_SECONDS='0.3',
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_duti.returncode, 0, r_duti.stderr)
            self.assertLess(time.monotonic() - t0, 12.0, 'Stalled duti must be bounded by CMD_TIMEOUT')
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'new-app')
            self.assertIn('timed out', r_duti.stderr.lower())

        # 3. B13-10, B13-13 & B14-18: Fractional timeout (0.4) bounds priority writer AND surviving same-group
        #    worker in verify_ql_election_enabled (2nd -m call!) is reaped on normal leader exit!
        with tempfile.TemporaryDirectory(prefix='flux-b13-10-13-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            slow_write_started = tmp / 'slow-prio-write.started'
            slow_defaults = make_defaults_shim(
                tmp / 'defaults',
                prefs,
                slow_write_sec=10.0,
                slow_write_marker=slow_write_started,
            )
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            stray_pid_file = tmp / 'stray.pid'
            pk_count_file = tmp / 'pk-m-count'
            ext_path = apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
            pk_stray = tmp / 'pk-stray'
            # B14-18: Count -m queries so we spawn the stray worker specifically on the 2nd `-m` query
            # (verify_ql_election_enabled, NOT initial pre-install snapshot!), passing paths via sys.argv!
            pk_stray.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-m" ]; then\n'
                f'  n=0; [ -f "{pk_count_file}" ] && n=$(cat "{pk_count_file}")\n'
                f'  n=$((n + 1)); echo "$n" > "{pk_count_file}"\n'
                f'  if [ "$n" -eq 2 ]; then\n'
                f'    /usr/bin/python3 -c \'import os, pathlib, sys, time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid()), encoding="utf-8"); time.sleep(30)\' "{stray_pid_file}" >/dev/null 2>&1 &\n'
                f'    sleep 0.1\n'
                f'  fi\n'
                f'  echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {ext_path}"\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_stray.chmod(0o755)
            pk_ok = tmp / 'pk-ok'
            pk_ok.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-m" ]; then\n'
                f'  echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {ext_path}"\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_ok.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            for tname in ('qlmanage', 'duti'):
                (tools / tname).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                (tools / tname).chmod(0o755)
            make_open_ack_shim(tools / 'open')
            # 3a. B13-13: Fractional 0.4s timeout bounds best-effort priority write and degrades cleanly.
            t0 = time.monotonic()
            r = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)],
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_DEFAULTS_BIN=str(slow_defaults), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(pk_ok),
                    FLUX_INSTALL_CMD_TIMEOUT_SECONDS='0.4',
                ),
                capture_output=True, text=True, timeout=20,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r.returncode, 0, f'Best-effort priority timeout should degrade cleanly: {r.stderr}')
            self.assertIn('could not be confirmed', r.stdout, 'Timed-out priority write must report unconfirmed priority')
            self.assertIn('Failed to verify QuickLook displayOrder priority', r.stderr)
            self.assertTrue(slow_write_started.is_file(), 'Priority write slow path must actually have started')
            slow_elapsed = time.time() - float(slow_write_started.read_text(encoding='utf-8').strip())
            self.assertLess(slow_elapsed, 4.0, f'Fractional timeout 0.4s must abort slow defaults write promptly (took {slow_elapsed:.2f}s)')
            self.assertLess(elapsed, 9.0, f'Fractional timeout 0.4s must abort BEFORE the full 10.0s sleep (took {elapsed:.2f}s)')

            # 3b. B13-10, B14-18 & B30-08: Stray descendant left by normal zero-exit pluginkit -m
            # must be reaped AND fail closed (rc=143) instead of proceeding past registration!
            apps_stray = tmp / 'ApplicationsStray'
            apps_stray.mkdir()
            ext_path_stray = apps_stray / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
            pk_stray.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-m" ]; then\n'
                f'  n=0; [ -f "{pk_count_file}" ] && n=$(cat "{pk_count_file}")\n'
                f'  n=$((n + 1)); echo "$n" > "{pk_count_file}"\n'
                f'  if [ "$n" -eq 2 ]; then\n'
                f'    /usr/bin/python3 -c \'import os, pathlib, sys, time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid()), encoding="utf-8"); time.sleep(30)\' "{stray_pid_file}" >/dev/null 2>&1 &\n'
                f'    sleep 0.1\n'
                f'  fi\n'
                f'  echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {ext_path_stray}"\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_stray.chmod(0o755)
            r_stray = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)],
                env=clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps_stray),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user-stray.flock'),
                    FLUX_DEFAULTS_BIN=str(slow_defaults), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(pk_stray),
                    # B31-21: Use a 3.0s budget (> 0.5s natural drain grace) so the stray 30s child
                    # triggers forced descendant SIGTERM (143) before overall command timeout (124).
                    FLUX_INSTALL_CMD_TIMEOUT_SECONDS='3.0',
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_stray.returncode, 143, f'B30-08: Forced SIGTERM on stray descendant must fail closed (143): {r_stray.stderr}')
            self.assertTrue(stray_pid_file.is_file(), 'B14-18: Verification pluginkit -m query must have spawned the stray worker')
            spid = int(stray_pid_file.read_text(encoding='utf-8').strip())
            # B15-43: Never send an unconditional SIGKILL to a numeric PID after confirming it disappeared!
            with self.assertRaises(ProcessLookupError, msg='B13-10: Stray worker left by normal pluginkit exit must be reaped'):
                os.kill(spid, 0)

        # 4. B13-11 & B20-22: Empty .flux-install.unresolved-owner blocks dev install (fail closed)
        # with ALL host integrations stubbed, verifying marker-specific error, unchanged empty marker
        # bytes, no placement at target, and ZERO host registration/cache/open calls!
        with tempfile.TemporaryDirectory(prefix='flux-b13-11d-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            tools = tmp / 'bin'
            tools.mkdir()
            host_log = tmp / 'host-calls.log'
            for tool in ('lsregister', 'pluginkit', 'defaults', 'qlmanage', 'open', 'duti'):
                stub = tools / tool
                stub.write_text(
                    f'#!/bin/bash\nprintf "%s %s\\n" "{tool}" "$*" >> "{host_log}"\nexit 0\n',
                    encoding='utf-8',
                )
                stub.chmod(0o755)
            src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new', with_nested=True)
            marker_p = apps / '.flux-install.unresolved-owner'
            marker_p.write_bytes(b'')
            r_emp = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                env=clean_git_env(
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_INSTALL_LOCK_TIMEOUT='1',
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                    FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                    FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                ),
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_emp.returncode, 0, 'Empty ownership marker must block dev installer')
            self.assertIn('unresolved-owner', r_emp.stderr.lower(), f'Must report marker-specific error: {r_emp.stderr}')
            self.assertTrue(marker_p.is_file(), 'Empty ownership marker must remain on disk untouched')
            self.assertEqual(marker_p.read_bytes(), b'', 'Empty ownership marker bytes must be preserved unchanged')
            self.assertFalse((apps / 'FluxMarkdown.app').exists(), 'App must NOT be placed when marker blocks install')
            self.assertEqual(
                host_log.read_text(encoding='utf-8') if host_log.exists() else '',
                '',
                'Zero host integration commands (lsregister/pluginkit/defaults/qlmanage/open/duti) may run when marker blocks install',
            )

    # MARK: - B13-18, B13-19, B13-20, B13-21, B13-22, B13-23, B13-42: DMG, Appcast, Release Notes, Homebrew

    def test_b13_18_19_21_22_23_42_artifacts_appcast_notes_and_homebrew(self):
        # 1. B13-21 & B13-42: Nested XML children rejected in baseline diff; adjacent XML comments preserved on replace & prune!
        spec_w = importlib.util.spec_from_file_location('write_appcast_r13', ROOT / 'scripts/write-appcast-item.py')
        wmod = importlib.util.module_from_spec(spec_w)
        spec_w.loader.exec_module(wmod)

        def make_item(ver: str, build: str, extra_desc: str = '') -> str:
            return (
                f'        <item>\n'
                f'            <title>Version {ver}</title>\n'
                f'            <link>https://github.com/xykong/flux-markdown/releases/tag/v{ver}</link>\n'
                f'            <pubDate>Mon, 08 Nov 2026 00:00:00 +0000</pubDate>\n'
                f'            <description><![CDATA[<p>ok</p>]]>{extra_desc}</description>\n'
                f'            <sparkle:version>{build}</sparkle:version>\n'
                f'            <sparkle:shortVersionString>{ver}</sparkle:shortVersionString>\n'
                f'            <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                f'            <enclosure url="https://example.com/FluxMarkdown.dmg" length="9" type="application/octet-stream" sparkle:edSignature="sig" />\n'
                f'        </item>'
            )

        with tempfile.TemporaryDirectory(prefix='flux-b13-21-42-') as d:
            tmp = Path(d)
            # B13-21: Nested <p>extra</p> inside <description> MUST fail validation!
            with self.assertRaises(ValueError):
                wmod._validate_managed_target_item(make_item('1.2.3', '3', '<p>extra</p>'), '1.2.3')
            # Nested child inside <sparkle:version> or text inside <enclosure> MUST fail!
            bad_ver = make_item('1.2.3', '3').replace('<sparkle:version>3</sparkle:version>', '<sparkle:version>3<x/></sparkle:version>')
            with self.assertRaises(ValueError):
                wmod._validate_managed_target_item(bad_ver, '1.2.3')
            bad_enc = make_item('1.2.3', '3').replace('sparkle:edSignature="sig" />', 'sparkle:edSignature="sig">extra</enclosure>')
            with self.assertRaises(ValueError):
                wmod._validate_managed_target_item(bad_enc, '1.2.3')

            # B13-42: Replacing & pruning items adjacent to XML comments preserves comments verbatim!
            feed_path = tmp / 'appcast.xml'
            base_path = tmp / 'baseline.xml'
            feed_xml = (
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '    <channel>\n'
                '        <language>en</language>\n\n'
                '<!-- keep-before -->' + make_item('1.2.3', '3').lstrip() + '<!-- keep-after -->\n'
                '<!-- keep-old-before -->' + make_item('1.2.2', '2').lstrip() + '<!-- keep-old-after -->\n'
                '    </channel>\n'
                '</rss>\n'
            )
            feed_path.write_text(feed_xml, encoding='utf-8')
            base_path.write_text(feed_xml, encoding='utf-8')
            from unittest import mock as _mock
            isolated_env = {
                k: v for k, v in os.environ.items()
                if not k.startswith('APPCAST_') and not k.startswith('FLUX_TEST_APPCAST_')
            }
            with _mock.patch.dict(os.environ, isolated_env, clear=True):
                wmod.write_item(feed_path, '1.2.3', make_item('1.2.3', '3'), max_items=1)
            after_text = feed_path.read_text(encoding='utf-8')
            for marker in ('<!-- keep-before -->', '<!-- keep-after -->', '<!-- keep-old-before -->', '<!-- keep-old-after -->'):
                self.assertIn(marker, after_text, f'Adjacent comment {marker} must survive replace & prune')
            wmod.verify_baseline_diff(feed_path, base_path, '1.2.3', max_items=1, require_target=True)

            # Removing an adjacent comment MUST fail verify_baseline_diff!
            feed_path.write_text(after_text.replace('<!-- keep-before -->', ''), encoding='utf-8')
            with self.assertRaises(ValueError):
                wmod.verify_baseline_diff(feed_path, base_path, '1.2.3', max_items=1, require_target=True)

        # 2. B13-22: Single collapsed space inside inline `<code>` fails verifyPublishedReleaseBody!
        r_notes = subprocess.run(
            ['node', '-e',
             'const m = require("./scripts/render-release-notes.cjs");\n'
             'm.verifyPublishedReleaseBody("- Run `printf \'a  b\'`\\n", "- Run `printf \'a  b\'`\\n", "1.2.3");\n'
             'let threw = false;\n'
             'try { m.verifyPublishedReleaseBody("- Run `printf \'a b\'`\\n", "- Run `printf \'a  b\'`\\n", "1.2.3"); } catch (e) { threw = true; }\n'
             'if (!threw) process.exit(1);\n'],
            cwd=ROOT, capture_output=True, text=True,
        )
        self.assertEqual(r_notes.returncode, 0, f'Inline code whitespace mismatch must fail: {r_notes.stderr}')

        # 3. B13-19: Pre-mount hdiutil attach failure removes empty mount dir cleanly without bogus detach error!
        with tempfile.TemporaryDirectory(prefix='flux-b13-19-') as d:
            tmp = Path(d)
            mp = tmp / 'empty-mount'
            mp.mkdir()
            shims = tmp / 'shims'
            shims.mkdir()
            (shims / 'hdiutil').write_text('#!/bin/bash\nif [ "$1" = "info" ]; then exit 0; fi\nexit 1\n', encoding='utf-8')
            (shims / 'hdiutil').chmod(0o755)
            r_det = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh" && detach_dmg_mount_verified "{mp}"'],
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}'),
                capture_output=True, text=True,
            )
            self.assertEqual(r_det.returncode, 0, r_det.stderr)
            self.assertFalse(mp.exists(), 'Empty pre-mount directory should be removed cleanly')

        # 4. B13-23: Standalone update-homebrew-cask.sh rejects missing digest AND latest-only manifest mismatch!
        with tempfile.TemporaryDirectory(prefix='flux-b13-23-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
            dmg.write_bytes(b'repacked-dmg-bytes')
            tap = tmp / 'homebrew-tap'
            tap.mkdir()
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 'test@example.com')
            git_run(tap, 'config', 'user.name', 'Test')
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text('cask "flux-markdown" do\nend\n', encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('cask "flux-markdown" do\nend\n', encoding='utf-8')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')

            # Case A: Versioned manifest has dmg_path but NO digest -> MUST fail closed!
            vmf = repo / 'build/artifacts/release-manifest-v1.2.3.json'
            vmf.write_text(json.dumps({'version': '1.2.3', 'dmg_path': 'build/artifacts/FluxMarkdown.dmg', 'sha256': {}}), encoding='utf-8')
            r_nodig = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap), FLUX_ALLOW_LOCAL_TAP_ORIGIN='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_nodig.returncode, 0, 'Missing DMG digest in versioned manifest must fail closed')
            vmf.unlink()

            # Case B: Latest-only release-manifest.json binds different SHA -> MUST fail closed!
            (repo / 'build/artifacts/release-manifest.json').write_text(json.dumps({
                'version': '1.2.3',
                'dmg_path': 'build/artifacts/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/FluxMarkdown.dmg': 'f' * 64},
            }), encoding='utf-8')
            r_lat = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '1.2.3'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap), FLUX_ALLOW_LOCAL_TAP_ORIGIN='1'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_lat.returncode, 0, 'Latest-only manifest digest mismatch must fail closed')
            self.assertIn('does not match', r_lat.stderr)

        # 5. B13-18: Swapping staged DMG during mount verification MUST refuse placement & preserve prior output!
        with tempfile.TemporaryDirectory(prefix='flux-b13-18-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'assets/dmg').mkdir(parents=True)
            for name in ('create_dmg.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
                (repo / 'scripts' / name).chmod(0o755)
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (repo / 'scripts/install-flux-markdown.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/install-flux-markdown.sh').chmod(0o755)
            (repo / 'assets/dmg/background@2x.png').write_bytes(b'png')
            (repo / 'assets/dmg/background.tiff').write_bytes(b'tiff')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            app = make_disposable_app(tmp / 'FluxMarkdown.app', version='1.2.3', with_nested=False)
            out_dir = tmp / 'out'
            out_dir.mkdir()
            dst_dmg = out_dir / 'FluxMarkdown.dmg'
            dst_dmg.write_bytes(b'original-untouched-dmg')
            shims = tmp / 'shims'
            shims.mkdir()
            (shims / 'create-dmg').write_text(
                '#!/bin/bash\n'
                'args=("$@")\n'
                'dmg="${args[${#args[@]}-2]}"\n'
                'printf "verified-dmg-v1" > "$dmg"\n',
                encoding='utf-8',
            )
            (shims / 'create-dmg').chmod(0o755)
            # hdiutil attach replaces the staged DMG in-place during verification!
            hdiutil_state = tmp / 'hdiutil-swap-attached.state'
            (shims / 'hdiutil').write_text(
                f'#!/bin/bash\n'
                f'STATE="{hdiutil_state}"\n'
                f'if [ "$1" = "attach" ]; then\n'
                f'  dmg="$2"\n'
                f'  mp=""\n'
                f'  shift 2\n'
                f'  while [ "$#" -gt 0 ]; do\n'
                f'    if [ "$1" = "-mountpoint" ]; then mp="$2"; shift 2; else shift; fi\n'
                f'  done\n'
                f'  mkdir -p "$mp/FluxMarkdown.app"\n'
                f'  printf "tampered-dmg-v2" > "${{dmg}}.swap"\n'
                f'  mv -f "${{dmg}}.swap" "$dmg"\n'
                f'  printf "%s\\t%s\\n" "$dmg" "$mp" > "$STATE"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "detach" ]; then rm -rf "$2"; rm -f "$STATE"; exit 0; fi\n'
                f'if [ "$1" = "info" ]; then\n'
                f'  if [ -f "$STATE" ]; then\n'
                f'    IFS=$\'\\t\' read -r st_dmg st_mp < "$STATE"\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array><dict><key>image-path</key><string>%s</string><key>system-entities</key><array><dict><key>mount-point</key><string>%s</string></dict></array></dict></array></dict></plist>\\n\' "$st_dmg" "$st_mp"\n'
                f'  else\n'
                f'    printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\\n\'\n'
                f'  fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (shims / 'hdiutil').chmod(0o755)
            r_swap = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_dmg.sh'), '--output', str(dst_dmg)],
                cwd=repo,
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}', RELEASE_APP_PATH=str(app)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_swap.returncode, 0, 'Swapping staged DMG during mount verification must refuse placement')
            self.assertIn('changed during mount verification', r_swap.stderr)
            self.assertEqual(dst_dmg.read_bytes(), b'original-untouched-dmg')

        # 6. B13-20: publish-release.sh re-verifies remote tag immediately before appcast push AND in post-push readback!
        pub_src = (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8')
        sparkle_idx = pub_src.index('SPARKLE_PUSH_COMMIT="$PREFLIGHT_HEAD_OID"')
        push_idx = pub_src.index('git push --no-follow-tags origin "${SPARKLE_PUSH_COMMIT}:refs/heads/master"', sparkle_idx)
        done_idx = pub_src.index('SPARKLE_CHANNEL_STATUS="complete"', push_idx)
        self.assertIn('verify_remote_tag_matches_commit', pub_src[sparkle_idx:push_idx],
                      'B13-20: publish-release.sh must re-verify remote tag immediately before pushing Sparkle appcast')
        self.assertIn('verify_remote_tag_matches_commit', pub_src[push_idx:done_idx],
                      'B13-20: publish-release.sh must re-verify remote tag in post-push readback')

    # MARK: - B13-28..B13-34, B13-43, B13-46: Diagnostics & research scripts hardening

    def test_b13_28_29_31_32_33_34_43_46_diagnostics_and_research_hardening(self):
        # 1. B13-28: stop_tree in diagnose-update.sh has ZERO SIGSTOP and stops owned child cleanly even if ps fails right after TERM!
        u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        u_helper = u_src[u_src.index('PS_BIN='):u_src.index('process_snapshot()')]
        self.assertNotIn('kill -STOP', u_helper)

        # 2. B13-32: wait_bounded in all 3 scripts honors monotonic deadline even when ps sleeps 3s per call!
        with tempfile.TemporaryDirectory(prefix='flux-b13-32-') as d:
            tmp = Path(d)
            slow_ps = tmp / 'slow-ps'
            slow_ps.write_text('#!/bin/bash\nsleep 3\n', encoding='utf-8')
            slow_ps.chmod(0o755)
            # Extract wait_bounded from diagnose-update.sh and run with 3 ticks (600ms budget) against slow_ps!
            wb_src = u_src[u_src.index('WAIT_TIMED_OUT=0'):u_src.index('# B13-28')]
            t0 = time.monotonic()
            r_wb = subprocess.run(
                ['/bin/bash', '-c', f'PS_BIN="{slow_ps}"\n{wb_src}\nsleep 20 &\np=$!\nwait_bounded "$p" 3; rc=$?; kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; exit $rc'],
                capture_output=True, text=True, timeout=10,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r_wb.returncode, 124)
            self.assertLess(elapsed, 2.0, f'wait_bounded must bound slow ps reads inside monotonic deadline (took {elapsed:.2f}s)')

        # 3. B13-31: diagnose-quicklook.sh timeout kills BOTH leader (exits on TERM) AND detached-output TERM-ignoring worker!
        with tempfile.TemporaryDirectory(prefix='flux-b13-31-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            worker_pid_f = tmp / 'ql-worker.pid'
            pk_shim = tmp / 'pk-timeout'
            pk_shim.write_text(
                f'#!/bin/bash\n'
                f'/usr/bin/python3 -c \'import os, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); '
                f'open({json.dumps(str(worker_pid_f))}, "w").write(str(os.getpid())); time.sleep(60)\' >/dev/null 2>&1 &\n'
                f'trap "exit 0" TERM\n'
                f'sleep 60 &\n'
                f'wait $!\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)
            r_ql = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook.sh'), '--app', str(app)],
                env=clean_git_env(FLUX_DIAG_MOCK_MODE='0', FLUX_DIAG_CMD_TIMEOUT='1', FLUX_DIAG_PLUGINKIT_BIN=str(pk_shim)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ql.returncode, 0, r_ql.stderr)
            self.assertTrue(worker_pid_f.is_file(), 'Worker should have started')
            wpid = int(worker_pid_f.read_text(encoding='utf-8').strip())
            # B15-43: Never send unconditional SIGKILL after confirming ProcessLookupError!
            with self.assertRaises(ProcessLookupError, msg='B13-31: Detached TERM-ignoring worker must be killed on timeout'):
                os.kill(wpid, 0)

        # 4. B13-34 & B14-19: Double SIGTERM to monitor-memory.py while probe ignores TERM still kills probe,
        #    writes samples.json, releases lock — asserted BEFORE emergency fallback teardown, with negative control!
        def _ps_lstart(pid: int) -> str:
            r_ps = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'lstart='], capture_output=True, text=True, timeout=5)
            return ' '.join(r_ps.stdout.split()) if r_ps.returncode == 0 else ''

        def _probe_alive_with_identity(pid: int, expected_lstart: str) -> bool:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return False
            except PermissionError:
                return True
            cur = _ps_lstart(pid)
            return bool(cur) and cur == expected_lstart

        with tempfile.TemporaryDirectory(prefix='flux-b13-34-') as d:
            tmp = Path(d)
            out_dir = tmp / 'mon-out'
            probe_pid_f = tmp / 'probe.pid'
            stub_probe = tmp / 'stub-probe.py'
            stub_probe.write_text(
                f'#!/usr/bin/env python3\n'
                f'import os, signal, time\n'
                f'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
                f'open({str(probe_pid_f)!r}, "w").write(str(os.getpid()))\n'
                f'time.sleep(60)\n',
                encoding='utf-8',
            )
            stub_probe.chmod(0o755)
            mon = subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(stub_probe), str(out_dir), str(tmp)],
                env=clean_git_env(FLUX_MONITOR_MAX_SECONDS='30'),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            ppid = None
            probe_lstart = ''
            emergency_killed = False
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not probe_pid_f.is_file():
                    time.sleep(0.05)
                self.assertTrue(probe_pid_f.is_file(), 'Stub probe did not start')
                ppid = int(probe_pid_f.read_text(encoding='utf-8').strip())
                probe_lstart = _ps_lstart(ppid)
                self.assertTrue(probe_lstart, 'Must observe original probe lstart before signaling')
                os.kill(mon.pid, signal.SIGTERM)
                time.sleep(0.4)
                # Send a SECOND SIGTERM while monitor is inside finally -> p.wait(timeout=10)!
                os.kill(mon.pid, signal.SIGTERM)
                mon.communicate(timeout=20)
                # B14-19: Assert disappearance IMMEDIATELY after monitor exits, BEFORE finally fallback!
                self.assertFalse(
                    _probe_alive_with_identity(ppid, probe_lstart),
                    'B14-19: Monitor itself must terminate and reap probe BEFORE test teardown runs',
                )
            finally:
                if mon.poll() is None:
                    mon.kill()
                    mon.wait(timeout=5)
                if ppid is not None and probe_lstart and _probe_alive_with_identity(ppid, probe_lstart):
                    emergency_killed = True
                    try:
                        os.kill(ppid, signal.SIGKILL)
                    except OSError:
                        pass
            self.assertFalse(emergency_killed, 'Emergency teardown must not have had to kill a surviving probe')
            self.assertTrue((out_dir / 'samples.json').is_file(), 'samples.json must be persisted despite double SIGTERM')
            samples = json.loads((out_dir / 'samples.json').read_text(encoding='utf-8'))
            self.assertEqual(samples['terminatedBySignal'], int(signal.SIGTERM))
            # Verify .monitor.lock is released!
            with (out_dir / '.monitor.lock').open('a+b') as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

            # B14-19 negative control: a fake monitor that writes samples.json while leaving child alive MUST be detected!
            fake_out = tmp / 'fake-mon-out'
            fake_out.mkdir()
            fake_pid_f = tmp / 'fake-probe.pid'
            fake_mon = tmp / 'fake-monitor.py'
            fake_mon.write_text(
                f'#!/usr/bin/env python3\n'
                f'import json, pathlib, subprocess, sys\n'
                f'p = subprocess.Popen([sys.executable, "-c", "import os, pathlib, sys, time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)", {str(fake_pid_f)!r}], start_new_session=True)\n'
                f'pathlib.Path({str(fake_out / "samples.json")!r}).write_text(json.dumps({{"terminatedBySignal": 15}}))\n',
                encoding='utf-8',
            )
            fake_mon.chmod(0o755)
            subprocess.run([sys.executable, str(fake_mon)], check=True, timeout=10)
            dl = time.monotonic() + 5.0
            while time.monotonic() < dl and not fake_pid_f.is_file():
                time.sleep(0.05)
            self.assertTrue(fake_pid_f.is_file())
            fpid = int(fake_pid_f.read_text(encoding='utf-8').strip())
            flstart = _ps_lstart(fpid)
            try:
                self.assertTrue(
                    _probe_alive_with_identity(fpid, flstart),
                    'Negative control: survivor check MUST detect a child left alive after fake monitor exited',
                )
            finally:
                if flstart and _probe_alive_with_identity(fpid, flstart):
                    try:
                        os.kill(fpid, signal.SIGKILL)
                    except OSError:
                        pass

        # 5. B13-43: diagnose-update.sh accepts leading-zero decimal durations (08, 010) in base 10!
        with tempfile.TemporaryDirectory(prefix='flux-b13-43-') as d:
            tmp = Path(d)
            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False)
            for raw_dur, expected in (('08', 'requestedSeconds=8'), ('010', 'requestedSeconds=10')):
                out_parent = tmp / f'out-{raw_dur}'
                out_parent.mkdir()
                p = subprocess.Popen(
                    ['/bin/bash', str(ROOT / 'scripts/diagnose-update.sh'), '--duration', raw_dur, '--app', str(app), '--output', str(out_parent)],
                    env=clean_git_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                try:
                    sess_file = None
                    dl = time.monotonic() + 8.0
                    while time.monotonic() < dl:
                        found = list(out_parent.glob('flux-update-session.*/shareable/session.txt'))
                        if found and found[0].stat().st_size > 0:
                            sess_file = found[0]
                            break
                        time.sleep(0.05)
                    self.assertIsNotNone(sess_file, f'diagnose-update.sh failed to start with --duration {raw_dur}')
                    os.kill(p.pid, signal.SIGTERM)
                    p.communicate(timeout=10)
                    self.assertIn(expected, sess_file.read_text(encoding='utf-8'))
                finally:
                    if p.poll() is None:
                        p.kill()
                        p.wait(timeout=5)

        # 6. B13-46: profile-footprint.py rejects nonfinite settle intervals (nan, inf) BEFORE launching monitor!
        for bad_val in ('nan', 'inf', '-inf', '-1'):
            with tempfile.TemporaryDirectory(prefix='flux-b13-46-') as d:
                tmp = Path(d)
                r_pf = subprocess.run(
                    [sys.executable, str(ROOT / 'scripts/research/issue64-math/profile-footprint.py'), '/bin/true', str(tmp / 'out'), str(tmp)],
                    env=clean_git_env(FLUX_FOOTPRINT_SETTLE_SECONDS=bad_val),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(r_pf.returncode, 0, f'FLUX_FOOTPRINT_SETTLE_SECONDS={bad_val} must be rejected')
                self.assertIn('FLUX_FOOTPRINT_SETTLE_SECONDS', r_pf.stderr)

        # 7. B13-29: Parent-only SIGTERM to diagnose-update.sh during a hung capture stops & reaps the in-flight capture child!
        with tempfile.TemporaryDirectory(prefix='flux-b13-29-') as d:
            tmp = Path(d)
            cap_pid_f = tmp / 'cap.pid'
            cap_started = tmp / 'cap.started'
            cap_src = u_src[u_src.index('active_capture_pid='):u_src.index('capture_stdout_only()')]
            fin_src = u_src[u_src.index('finalize() {'):u_src.index('  metadata final')]
            harness = tmp / 'harness-b13-29.sh'
            harness.write_text(
                f'#!/bin/bash\nset -u\n'
                f'raw="{tmp}/raw"; safe="{tmp}/shareable"; mkdir -p "$raw" "$safe"\n'
                f'start=$SECONDS; stop_reason=duration; stream_pid=; stream_lstart=; stream_dead=0; baseline_pid=; baseline_lstart=\n'
                f'{cap_src}\n'
                f'{fin_src}\n  exit 143\n}}\n'
                f'trap \'stop_reason=signal; finalize\' TERM\n'
                f'CAPTURE_BUDGET_SEC=5 capture slow-sample /bin/bash -c \'echo $$ > "{cap_pid_f}"; touch "{cap_started}"; sleep 30\'\n',
                encoding='utf-8',
            )
            harness.chmod(0o755)
            p29 = subprocess.Popen(['/bin/bash', str(harness)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                dl = time.monotonic() + 8.0
                while time.monotonic() < dl and not cap_started.is_file():
                    time.sleep(0.05)
                self.assertTrue(cap_started.is_file(), 'Capture child did not start')
                cpid = int(cap_pid_f.read_text(encoding='utf-8').strip())
                cpid_lstart = subprocess.check_output(['/bin/ps', '-p', str(cpid), '-o', 'lstart='], text=True).strip()
                t0 = time.monotonic()
                os.kill(p29.pid, signal.SIGTERM)
                p29.communicate(timeout=10)
                self.assertLess(time.monotonic() - t0, 4.0, 'Parent-only SIGTERM must interrupt hung capture promptly')
                with self.assertRaises(ProcessLookupError, msg='B13-29: Hung capture child must be reaped by finalize()'):
                    os.kill(cpid, 0)
                cpid = None
            finally:
                if p29.poll() is None:
                    p29.kill()
                    p29.wait(timeout=5)
                if locals().get('cpid') is not None:
                    # B15-43: Only signal fallback if exact lstart identity still matches!
                    cur_ls = subprocess.run(['/bin/ps', '-p', str(cpid), '-o', 'lstart='], capture_output=True, text=True)
                    if cur_ls.returncode == 0 and ' '.join(cur_ls.stdout.split()) == ' '.join(cpid_lstart.split()):
                        try:
                            os.kill(cpid, signal.SIGKILL)
                        except OSError:
                            pass

        # 8. B13-33 & B14-01 (P1): verify_truncation.sh retains QL_PID/QL_LSTART across transient ps outage and
        #    kills it in cleanup() once ps recovers, using ONLY a dedicated fixture WORK_DIR so an inherited
        #    WORK_DIR env var is NEVER touched or deleted (and stderr has zero unbound-variable warnings)!
        with tempfile.TemporaryDirectory(prefix='flux-b13-33-') as d:
            tmp = Path(d)
            vt_src = (ROOT / 'scripts/verify_truncation.sh').read_text(encoding='utf-8')
            vt_helpers = vt_src[vt_src.index('PS_BIN='):vt_src.index('trap cleanup EXIT')]
            sentinel_dir = tmp / 'sentinel-work'
            sentinel_dir.mkdir()
            sentinel_file = sentinel_dir / 'keep.txt'
            sentinel_file.write_text('keep-unrelated-work', encoding='utf-8')

            for case_name, outer_work_dir in (('unset-work-dir', None), ('exported-sentinel-work-dir', str(sentinel_dir))):
                case_tmp = tmp / case_name
                case_tmp.mkdir()
                vt_work = case_tmp / 'dedicated-work'
                vt_work.mkdir()
                ps_fail_flag = case_tmp / 'ps-fail'
                ps_fail_flag.write_text('1', encoding='utf-8')
                ps_shim = case_tmp / 'ps-flaky'
                ps_shim.write_text(
                    f'#!/bin/bash\n'
                    f'if [ -f "{ps_fail_flag}" ]; then exit 1; fi\n'
                    f'exec /bin/ps "$@"\n',
                    encoding='utf-8',
                )
                ps_shim.chmod(0o755)
                child_pid_f = case_tmp / 'ql.pid'
                vt_harness = case_tmp / 'harness-b13-33.sh'
                vt_harness.write_text(
                    f'#!/bin/bash\nset -u\n'
                    f'WORK_DIR="{vt_work}"\n'
                    f'QL_PID=""; QL_LSTART=""; LOG_PID=""; LOG_LSTART=""; TEST_FILE=""; LOG_FILE=""\n'
                    f'FLUX_PS_BIN="{ps_shim}"\n'
                    f'{vt_helpers}\n'
                    f'trap cleanup EXIT\n'
                    f'/bin/sleep 30 &\n'
                    f'QL_PID=$!\n'
                    f'echo "$QL_PID" > "{child_pid_f}"\n'
                    f'QL_LSTART=$(/bin/ps -p "$QL_PID" -o lstart= | tr -s " " | sed "s/^ *//;s/ *$//")\n'
                    f'# Simulate transient ps outage during normal stop (fails safe_stop_owned -> retains QL_PID/QL_LSTART!)\n'
                    f'if safe_stop_owned "$QL_PID" "$QL_LSTART"; then QL_PID=""; QL_LSTART=""; fi\n'
                    f'# Recover ps before exit -> trap cleanup MUST still have QL_PID/QL_LSTART and stop it!\n'
                    f'rm -f "{ps_fail_flag}"\n',
                    encoding='utf-8',
                )
                vt_harness.chmod(0o755)
                run_env = clean_git_env()
                run_env.pop('WORK_DIR', None)
                if outer_work_dir is not None:
                    run_env['WORK_DIR'] = outer_work_dir
                r33 = subprocess.run(['/bin/bash', str(vt_harness)], env=run_env, capture_output=True, text=True, timeout=15)
                self.assertEqual(r33.returncode, 0, f'{case_name}: {r33.stderr}')
                unexpected_err = [
                    ln for ln in r33.stderr.splitlines()
                    if ln.strip() and 'Terminated: 15' not in ln
                ]
                self.assertEqual(unexpected_err, [], f'{case_name}: cleanup must produce zero unexpected stderr (got {r33.stderr!r})')
                self.assertTrue(sentinel_file.is_file(), f'{case_name}: sibling sentinel directory MUST NOT be removed!')
                self.assertEqual(sentinel_file.read_text(encoding='utf-8'), 'keep-unrelated-work')
                self.assertFalse(vt_work.exists(), f'{case_name}: dedicated fixture WORK_DIR should be removed by cleanup')
                qpid = int(child_pid_f.read_text(encoding='utf-8').strip())
                # B15-43: Never send unconditional SIGKILL after confirming disappearance!
                with self.assertRaises(ProcessLookupError, msg=f'{case_name}: Retained QL_PID must be killed on trap cleanup after ps recovers'):
                    os.kill(qpid, 0)


if __name__ == '__main__':
    unittest.main()
