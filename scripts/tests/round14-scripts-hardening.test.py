#!/usr/bin/env python3
"""Regression tests for Round 14 build, release, installer, diagnostic, and Issue 64 hardening (B14-01..B14-28)."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest

import atexit
import shutil

ROOT = Path(__file__).resolve().parents[2]
_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r14-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R14 = create_suite_ql_isolation_dir('flux-r14-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    # B28-61: Strip ALL inherited FLUX_QL_USER_* vars and bind paired temp lock + state + unresolved files!
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_') and not k.startswith('FLUX_QL_USER_')}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R14)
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


def make_open_ack_shim(path: Path, *, emit_ack: bool = True, expected_app: Path | None = None) -> Path:
    # B15-41: Validate the full open invocation (-W -n -g -o <ack> --env FLUX_REGISTER_ONLY_ACK_TOKEN=...
    # <target> --args --register-only) and forward --args to the isolated fake host executable!
    if not emit_ack:
        body = '#!/bin/bash\nexit 0\n'
    else:
        exp_check = (
            f'if [ "$target_app" != "{expected_app.resolve()}" ]; then echo "wrong open target: $target_app" >&2; exit 66; fi\n'
            if expected_app is not None else ''
        )
        body = (
            '#!/bin/bash\n'
            'set -euo pipefail\n'
            'saw_W=0; saw_n=0; saw_g=0; ack_file=""; env_kv=""; target_app=""; saw_args=0\n'
            'forwarded=()\n'
            'while [ "$#" -gt 0 ]; do\n'
            '  if [ "$saw_args" -eq 1 ]; then forwarded+=("$1"); shift; continue; fi\n'
            '  case "$1" in\n'
            '    -W) saw_W=1; shift ;;\n'
            '    -n) saw_n=1; shift ;;\n'
            '    -g) saw_g=1; shift ;;\n'
            '    -o|--stdout) ack_file="$2"; shift 2 ;;\n'
            '    --env) env_kv="$2"; shift 2 ;;\n'
            '    --args) saw_args=1; shift ;;\n'
            '    -*) echo "unexpected open flag: $1" >&2; exit 64 ;;\n'
            '    *) target_app="$1"; shift ;;\n'
            '  esac\n'
            'done\n'
            'if [ "$saw_W" -ne 1 ] || [ "$saw_n" -ne 1 ] || [ "$saw_g" -ne 1 ] || [ "$saw_args" -ne 1 ] || [ -z "$ack_file" ]; then\n'
            '  echo "open missing required flags" >&2; exit 65\n'
            'fi\n'
            f'{exp_check}'
            'case "$env_kv" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${env_kv#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; *) exit 67 ;; esac\n'
            'FLUX_REGISTER_ONLY_ACK_TOKEN="$ack_token" "$target_app/Contents/MacOS/FluxMarkdown" "${forwarded[@]}" > "$ack_file"\n'
        )
    path.write_text(body, encoding='utf-8')
    path.chmod(0o755)
    return path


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
            'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
            'if [ "$1" = "--register-only" ] && [ "$#" -eq 1 ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
            '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
            '  exit 0\n'
            'fi\n'
            'exit 2\n'
        ),
        encoding='utf-8',
    )
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app_path)], check=True, capture_output=True)
    return app_path


def make_defaults_shim(path: Path, store: Path) -> Path:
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
        f'    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}\n'
        f'    key, kind = sys.argv[3], sys.argv[4]\n'
        f'    if kind == "-array": d[key] = sys.argv[5:]\n'
        f'    elif kind == "-bool": d[key] = sys.argv[5].lower() in ("true", "1", "yes")\n'
        f'    store.write_bytes(plistlib.dumps(d))\n'
        f'    sys.exit(0)\n'
        f'if cmd == "delete":\n'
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


class Round14ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B14-02 (P1): Portfile rendered strictly from tag blob; concurrent edits refused and rejected

    def test_b14_02_portfile_rendered_from_tag_blob_and_concurrent_edits_rejected(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-02-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            for name in ('create_macports_tarball.sh', 'release-manifest.py'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
                (repo / 'scripts' / name).chmod(0o755)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'macports').mkdir()
            # B15-39: Include minimal valid export tree + offline npm/xcodegen shims so clean control
            # succeeds AND dirty macports/Portfile reaches the actual dirty-Portfile guard!
            (repo / 'web-renderer').mkdir()
            (repo / 'web-renderer/package.json').write_text('{"name":"test","version":"1.0.0"}\n', encoding='utf-8')
            (repo / 'web-renderer/package-lock.json').write_text('{"lockfileVersion":3}\n', encoding='utf-8')
            (repo / 'project.yml').write_text('name: FluxMarkdown\n', encoding='utf-8')
            (repo / 'Sources/Markdown').mkdir(parents=True)
            (repo / 'Sources/Markdown/UpdateDelegate.swift').write_text('import Cocoa\n', encoding='utf-8')
            (repo / 'Sources/Markdown/MarkdownApp.swift').write_text('import SwiftUI\n', encoding='utf-8')
            orig_portfile = (
                'PortSystem          1.0\n'
                'github.setup        xykong flux-markdown 1.2.2 v\n'
                'macosx_deployment_target 12.0\n'
                'checksums           rmd160  ' + ('0' * 40) + ' \\\n'
                '                    sha256  ' + ('0' * 64) + ' \\\n'
                '                    size    100\n'
            )
            (repo / 'macports/Portfile').write_text(orig_portfile, encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'chore(release): 1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)

            fake_tools = tmp / 'fake-tools'
            fake_tools.mkdir()
            (fake_tools / 'npm').write_text('#!/bin/bash\nif [ "$1" = "run" ] && [ "$2" = "build" ]; then mkdir -p dist; echo ok > dist/index.html; fi\nexit 0\n', encoding='utf-8')
            (fake_tools / 'npm').chmod(0o755)
            (fake_tools / 'xcodegen').write_text('#!/bin/bash\nmkdir -p FluxMarkdown.xcodeproj\nexit 0\n', encoding='utf-8')
            (fake_tools / 'xcodegen').chmod(0o755)
            export_env = clean_git_env(PATH=f'{fake_tools}:{os.environ.get("PATH", "/usr/bin:/bin")}')

            # 1a. Dirty worktree edit to macports/Portfile must reach the ACTUAL dirty-Portfile guard and be preserved!
            dirty_portfile = orig_portfile.replace('12.0', '14.0')
            (repo / 'macports/Portfile').write_text(dirty_portfile, encoding='utf-8')
            res_dirty = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3', '--commit', tag_commit],
                cwd=repo, env=export_env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(res_dirty.returncode, 0, 'Dirty macports/Portfile must be refused before rendering')
            self.assertIn('Refusing to overwrite locally modified or staged macports/Portfile', res_dirty.stderr,
                          f'B15-39: Must fail specifically at dirty-Portfile guard (got: {res_dirty.stderr})')
            self.assertEqual((repo / 'macports/Portfile').read_text(encoding='utf-8'), dirty_portfile,
                             'Refusal must preserve the user working-tree Portfile edit untouched')
            self.assertFalse((repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').exists(),
                             'Dirty refusal must not publish tarball')

            # 1b. Positive clean control: restoring Portfile makes the exact same export tree SUCCEED!
            git_run(repo, 'checkout', '--', 'macports/Portfile')
            res_clean = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3', '--commit', tag_commit],
                cwd=repo, env=export_env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(res_clean.returncode, 0, f'B15-39: Clean control must succeed: {res_clean.stdout}\n{res_clean.stderr}')
            self.assertTrue((repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').is_file())
            self.assertIn('github.setup        xykong flux-markdown 1.2.3 v', (repo / 'macports/Portfile').read_text(encoding='utf-8'))
            (repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').unlink()

            # 2. verify-portfile-blob must reject a Portfile commit with matching checksums but sneaky 12.0 -> 14.0 edit!
            git_run(repo, 'checkout', '--', 'macports/Portfile')
            art = repo / 'build/artifacts'
            art.mkdir(parents=True, exist_ok=True)
            tarball = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
            tar_bytes = b'b14-02-tarball-content'
            tarball.write_bytes(tar_bytes)
            rmd160 = subprocess.check_output(['openssl', 'dgst', '-rmd160', str(tarball)], text=True).strip().split()[-1]
            sha256 = hashlib.sha256(tar_bytes).hexdigest()
            t_size = len(tar_bytes)
            sneaky_portfile = (
                'PortSystem          1.0\n'
                'github.setup        xykong flux-markdown 1.2.3 v\n'
                'macosx_deployment_target 14.0\n'
                f'checksums           rmd160  {rmd160} \\\n'
                f'                    sha256  {sha256} \\\n'
                f'                    size    {t_size}\n'
            )
            (repo / 'macports/Portfile').write_text(sneaky_portfile, encoding='utf-8')
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): sneaky unrelated edit')
            sneaky_commit = git_run(repo, 'rev-parse', 'HEAD')
            sneaky_sha = hashlib.sha256(sneaky_portfile.encode('utf-8')).hexdigest()
            res_sneaky = subprocess.run(
                [sys.executable, str(repo / 'scripts/release-manifest.py'), 'verify-portfile-blob',
                 sneaky_commit, '1.2.3', sneaky_sha, tag_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(res_sneaky.returncode, 0, 'verify-portfile-blob must reject unrelated Portfile diff (12.0 -> 14.0)')

            # 3. Exact derived Portfile from tag_commit passes verify-portfile-blob!
            git_run(repo, 'reset', '--hard', tag_commit)
            exact_portfile = sneaky_portfile.replace('14.0', '12.0')
            (repo / 'macports/Portfile').write_text(exact_portfile, encoding='utf-8')
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): exact derived portfile')
            exact_commit = git_run(repo, 'rev-parse', 'HEAD')
            exact_sha = hashlib.sha256(exact_portfile.encode('utf-8')).hexdigest()
            res_ok = subprocess.run(
                [sys.executable, str(repo / 'scripts/release-manifest.py'), 'verify-portfile-blob',
                 exact_commit, '1.2.3', exact_sha, tag_commit],
                cwd=repo, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)

    # MARK: - B14-03: Second interrupted resume keeps proof and defers push when remote already at verified Portfile head

    def test_b14_03_second_interrupted_resume_preserves_proof_and_never_rewinds_master(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-03-') as d:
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
            builder_runs = tmp / 'builder-runs.txt'
            (repo / 'scripts/build-release-remotely.sh').write_text(
                f'#!/bin/bash\n'
                f'echo "ran" >> "{builder_runs}"\n'
                f'if [ -n "${{FLUX_REMOTE_APP_RECEIPT_OUT:-}}" ]; then\n'
                f'  mkdir -p "$(dirname "$FLUX_REMOTE_APP_RECEIPT_OUT")"\n'
                f'  printf \'{{"app_path":"/tmp/dummy.app","app_tree_sha256":"%064d","commit":"%s","run_id":"1","version":"1.2.3"}}\\n\' 0 "$2" > "$FLUX_REMOTE_APP_RECEIPT_OUT"\n'
                f'fi\n'
                f'echo "/tmp/dummy.app"\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            (repo / 'scripts/build-release-remotely.sh').chmod(0o755)
            (repo / 'scripts/create_dmg.sh').write_text(
                '#!/bin/bash\n'
                'mkdir -p build/artifacts/v1.2.3\n'
                'echo "dummy-dmg" > build/artifacts/v1.2.3/FluxMarkdown.dmg\n'
                'echo "dummy-dmg" > build/artifacts/FluxMarkdown.dmg\n'
                'if [ -n "${FLUX_DMG_DIGEST_OUT:-}" ]; then\n'
                '  python3 - "$FLUX_DMG_DIGEST_OUT" "build/artifacts/v1.2.3/FluxMarkdown.dmg" <<\'PY_D\'\n'
                'import hashlib, json, os, sys\n'
                'from pathlib import Path\n'
                'out, dmg = Path(sys.argv[1]), Path(sys.argv[2])\n'
                'data = dmg.read_bytes()\n'
                'out.write_text(json.dumps({"dmg_path": os.path.realpath(dmg), "sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}), encoding="utf-8")\n'
                'PY_D\n'
                'fi\n'
                'exit 0\n',
                encoding='utf-8',
            )
            (repo / 'scripts/create_dmg.sh').chmod(0o755)
            # Simulate transient npm ci failure inside create_macports_tarball.sh!
            mp_runs = tmp / 'mp-runs.txt'
            (repo / 'scripts/create_macports_tarball.sh').write_text(
                f'#!/bin/bash\n'
                f'echo "mp-ran" >> "{mp_runs}"\n'
                f'echo "simulated npm ci failure" >&2\n'
                f'exit 1\n',
                encoding='utf-8',
            )
            (repo / 'scripts/create_macports_tarball.sh').chmod(0o755)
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
            git_run(repo, 'commit', '-m', 'chore(release): 1.2.3')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', tag_commit)

            art = repo / 'build/artifacts'
            art.mkdir(parents=True)
            tarball = art / 'FluxMarkdown-1.2.3-macports-source.tar.gz'
            tar_bytes = b'verified-portfile-tarball-b1403'
            tarball.write_bytes(tar_bytes)
            rmd160 = subprocess.check_output(['openssl', 'dgst', '-rmd160', str(tarball)], text=True).strip().split()[-1]
            sha256 = hashlib.sha256(tar_bytes).hexdigest()
            portfile_p = (
                'PortSystem 1.0\n'
                'github.setup        xykong flux-markdown 1.2.3 v\n'
                f'checksums           rmd160  {rmd160} \\\n'
                f'                    sha256  {sha256} \\\n'
                f'                    size    {len(tar_bytes)}\n'
            )
            (repo / 'macports/Portfile').write_text(portfile_p, encoding='utf-8')
            git_run(repo, 'add', 'macports/Portfile')
            git_run(repo, 'commit', '-m', 'chore(macports): update checksums')
            p_commit = git_run(repo, 'rev-parse', 'HEAD')
            # Push BOTH tag T and Portfile successor P to origin/master (simulating failure after P pushed, before manifest)!
            git_run(repo, 'push', 'origin', 'master', 'v1.2.3')
            digest_file = art / '.portfile-verified-v1.2.3.sha256'
            digest_file.write_text(hashlib.sha256(portfile_p.encode('utf-8')).hexdigest() + '\n', encoding='utf-8')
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
            (shims / 'gh').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                'if [ "$1" = "repo" ] && [ "$2" = "view" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                'echo "unexpected gh: $*" >&2; exit 99\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)

            env = clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}', RELEASE_REMOTE_BUILD='1', RELEASE_PREPARE_ONLY='1')
            # Failure 1: create_macports_tarball.sh fails -> tarball & digest MUST be preserved!
            r1 = subprocess.run(['/bin/bash', str(repo / 'scripts/release.sh'), '--resume'], cwd=repo, env=env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r1.returncode, 0)
            self.assertIn('simulated npm ci failure', r1.stderr)
            self.assertTrue(digest_file.is_file(), 'B14-03: Verified Portfile receipt MUST survive failed tarball retry')
            self.assertTrue(tarball.is_file(), 'B14-03: Last verified tarball MUST survive failed tarball retry')

            # Failure 2 / Retry 2: Even if receipt WERE removed manually, remote master already equals permitted P -> MUST NOT attempt rewind!
            digest_file.unlink()
            r2 = subprocess.run(['/bin/bash', str(repo / 'scripts/release.sh'), '--resume'], cwd=repo, env=env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r2.returncode, 0)
            self.assertNotIn('non-fast-forward', (r2.stdout + r2.stderr).lower())
            self.assertIn('simulated npm ci failure', r2.stderr,
                          f'Second resume must reach MacPorts regeneration instead of rewinding master (out={r2.stdout!r}, err={r2.stderr!r})')
            self.assertEqual(git_run(origin, 'rev-parse', 'refs/heads/master'), p_commit)

    # MARK: - B14-04: Delete recovery tracks per-ID statuses and drains confirmed-absent ID across rotation

    def test_b14_04_delete_release_two_id_tag_rotation_drains_reconciled_id(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-04-') as d:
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
            for name in ('delete_release.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
                (repo / 'scripts' / name).chmod(0o755)
            (repo / 'f.txt').write_text('v1\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'c1')
            old_oid = git_run(repo, 'rev-parse', 'HEAD')
            (repo / 'f.txt').write_text('v2\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'c2')
            new_oid = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v9.9.9', new_oid)
            git_run(repo, 'push', 'origin', 'master', 'v9.9.9')

            # Seed journal matching B14-04: ID 20 already reconciled (404), ID 10 still unresolved, old tag_oid!
            jdir = repo / 'build/artifacts'
            jdir.mkdir(parents=True)
            (jdir / 'delete-journal-v9.9.9.json').write_text(json.dumps({
                'version': '9.9.9',
                'tag': 'v9.9.9',
                'tag_oid': old_oid,
                'release_id': 20,
                'github_release_status': 'still-present',
                'reconciled_release_ids': [20],
                'unresolved_release_ids': [10],
                'release_id_statuses': {'20': 'deleted', '10': 'still-present'},
                'previous_incarnations': [],
            }, indent=2) + '\n', encoding='utf-8')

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
            # Both ID 10 and ID 20 now return 404; no live release for tag v9.9.9!
            (shims / 'gh').write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                'if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/releases/tags/* ]]; then echo "HTTP 404 Not Found" >&2; exit 1; fi\n'
                'if [ "$1" = "api" ] && [[ "$2" == repos/xykong/flux-markdown/releases/* ]]; then echo "HTTP 404 Not Found" >&2; exit 1; fi\n'
                'if [ "$1" = "release" ] && [ "$2" = "view" ]; then echo "release not found" >&2; exit 1; fi\n'
                'echo "unexpected gh: $*" >&2; exit 99\n',
                encoding='utf-8',
            )
            (shims / 'gh').chmod(0o755)

            res = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/delete_release.sh'), '9.9.9'],
                cwd=repo,
                env=clean_git_env(PATH=f'{shims}:{os.environ["PATH"]}', DELETE_RELEASE_YES='1'),
                input='y\n',
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res.returncode, 0, f'B14-04: Delete recovery must drain ID 10 without reviving reconciled ID 20!\nstdout={res.stdout}\nstderr={res.stderr}')
            self.assertEqual(git_run(origin, 'tag', '-l', 'v9.9.9'), '', 'Remote tag v9.9.9 must be deleted once both IDs are confirmed absent')

    # MARK: - B14-05: Padded/multiline/non-decimal historical appcast builds rejected consistently

    def test_b14_05_appcast_checks_trim_padded_and_multiline_builds_and_reject_non_decimal(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-05-') as d:
            tmp = Path(d)
            rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            m_start = rel_src.index('python3 - "$APPCAST_FILE" "$build" "$SCRIPT_DIR/write-appcast-item.py" <<\'PY\'\n') + len('python3 - "$APPCAST_FILE" "$build" "$SCRIPT_DIR/write-appcast-item.py" <<\'PY\'\n')
            m_end = rel_src.index('\nPY\n', m_start)
            rel_py = rel_src[m_start:m_end]

            gen_src = (ROOT / 'scripts/generate-appcast.sh').read_text(encoding='utf-8')
            g_anchor = gen_src.index('EXISTING_STATE=$(python3 - "$APPCAST_FILE"')
            g_start = gen_src.index("<<'PY'\n", g_anchor) + len("<<'PY'\n")
            g_end = gen_src.index('\nPY\n', g_start)
            gen_py = gen_src[g_start:g_end]

            def make_appcast(build_xml: str, ver: str = '1.0.39') -> Path:
                p = tmp / f'appcast-{abs(hash((build_xml, ver)))}.xml'
                p.write_text(
                    '<?xml version="1.0" encoding="utf-8"?>\n'
                    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                    '  <channel>\n'
                    f'    <item><title>v{ver}</title><sparkle:version>{build_xml}</sparkle:version><sparkle:shortVersionString>{ver}</sparkle:shortVersionString></item>\n'
                    '  </channel>\n'
                    '</rss>\n',
                    encoding='utf-8',
                )
                return p

            for label, build_xml, expect_ok in [
                ('padded-higher', ' 41 ', False),
                ('multiline-duplicate', '\n  40\n', False),
                ('non-decimal', '40beta', False),
                ('canonical-lower', '39', True),
                ('padded-lower', ' 39 ', True),
            ]:
                ac = make_appcast(build_xml)
                r_rel = subprocess.run([sys.executable, '-c', rel_py, str(ac), '40', str(ROOT / 'scripts/write-appcast-item.py')], capture_output=True, text=True, timeout=10)
                r_gen = subprocess.run(
                    [sys.executable, '-c', gen_py, str(ac), '1.2.40', '40', 'https://example.com/a.dmg',
                     'https://example.com/rel', '100', 'sig', '<p>ok</p>', '0'],
                    capture_output=True, text=True, timeout=10,
                )
                if expect_ok:
                    self.assertEqual(r_rel.returncode, 0, f'release.sh should accept {label}: {r_rel.stderr}')
                    self.assertEqual(r_gen.returncode, 0, f'generate-appcast.sh should accept {label}: {r_gen.stderr}')
                else:
                    self.assertNotEqual(r_rel.returncode, 0, f'release.sh MUST reject {label}')
                    self.assertNotEqual(r_gen.returncode, 0, f'generate-appcast.sh MUST reject {label}')

    # MARK: - B14-07 & B14-08: Release notes preserve quotes/tables/indented code & verifier checks structure + HTML artwork

    def test_b14_07_08_release_notes_preserve_blocks_and_verify_structure_and_html_artwork(self):
        probe = r'''
const assert = require('assert');
const mod = require('./scripts/render-release-notes.cjs');

// B14-07: Preserve blockquote, table, leading 4-space indented code block, and bullet!
const changelog = [
  '# Changelog',
  '',
  '## [1.2.3] - 2026-12-23',
  '    brew upgrade --cask flux-markdown',
  '',
  '> Important upgrade notice for macOS 15 users.',
  '',
  '| Channel | Support |',
  '| --- | --- |',
  '| Homebrew | Full |',
  '',
  '### Fixed',
  '- Fixed rendering issue (#99)',
].join('\n');

const { markdown: extracted } = mod.extractReleaseNotes(changelog, '1.2.3');
assert(extracted.startsWith('    brew upgrade --cask flux-markdown'), 'Leading 4-space indented code block lost indentation: ' + JSON.stringify(extracted));
assert(extracted.includes('> Important upgrade notice'), 'Blockquote disappeared from extracted notes');
assert(extracted.includes('| Channel | Support |'), 'Table disappeared from extracted notes');
assert(extracted.includes('- Fixed rendering issue (#99)'), 'Bullet disappeared from extracted notes');

const html = mod.renderReleaseNotes(changelog, '1.2.3');
assert(html.includes('<pre><code>brew upgrade --cask flux-markdown'), 'Leading indented command rendered as prose instead of code block: ' + html);
assert(html.includes('<blockquote>'), 'Rendered HTML missing blockquote');
assert(html.includes('<table>'), 'Rendered HTML missing table');

// B14-08: Allowed Markdown image and standalone raw HTML <img> prefixes pass; structural changes fail!
const frozen = '### Fixed\n- fixed\n';
mod.verifyPublishedReleaseBody(frozen, frozen);
mod.verifyPublishedReleaseBody('![celebration](https://example.com/v1.webp)\n\n' + frozen, frozen);
mod.verifyPublishedReleaseBody('<img src="https://example.com/v1.webp" alt="celebration" />\n\n' + frozen, frozen);
for (const [label, mutated] of [
  ['blockquote', '### Fixed\n> fixed\n'],
  ['heading', '### Fixed\n## fixed\n'],
  ['ordered-list', '### Fixed\n1. fixed\n'],
  ['changed-link', '### Fixed\n- [fixed](https://evil.example/x)\n'],
  ['extra-text-after-img', '<img src="https://example.com/v1.webp" alt="art" /> sneaky\n\n' + frozen],
]) {
  let rejected = false;
  try {
    const res = mod.verifyPublishedReleaseBody(mutated, frozen);
    rejected = !res || res.ok === false;
  } catch (e) {
    rejected = true;
  }
  assert.strictEqual(rejected, true, 'Structural mutation MUST be rejected: ' + label);
}
console.log('OK_B14_07_08');
'''
        res = subprocess.run(['node', '-e', probe], cwd=ROOT, capture_output=True, text=True, timeout=15)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('OK_B14_07_08', res.stdout)

    # MARK: - B14-09: create_dmg.sh --commit rejects mismatched RELEASE_APP_COMMIT / builds pinned revision

    def test_b14_09_create_dmg_commit_option_rejects_mismatched_app_provenance(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-09-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            for name in ('create_dmg.sh', 'release-repo-guard.sh'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
                (repo / 'scripts' / name).chmod(0o755)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'commit A')
            commit_a = git_run(repo, 'rev-parse', 'HEAD')

            (repo / '.version').write_text('1.2.4\n', encoding='utf-8')
            git_run(repo, 'add', '.version')
            git_run(repo, 'commit', '-m', 'commit B')
            commit_b = git_run(repo, 'rev-parse', 'HEAD')

            fake_app = make_disposable_app(tmp / 'FluxMarkdown.app', version='1.2.4', build='4', with_nested=False)
            # Supplying RELEASE_APP_PATH with --commit A but mismatched/missing RELEASE_APP_COMMIT must fail immediately!
            for env_extra in ({}, {'RELEASE_APP_COMMIT': commit_b}):
                res = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/create_dmg.sh'), '--commit', commit_a],
                    cwd=repo,
                    env=clean_git_env(RELEASE_APP_PATH=str(fake_app), **env_extra),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(res.returncode, 0, f'Must reject mismatched RELEASE_APP_COMMIT ({env_extra})')
                self.assertIn('RELEASE_APP_COMMIT', res.stderr)

    # MARK: - B14-10: Atomic RENAME_SWAP + interrupted two-step transaction reconciliation on restart

    def test_b14_10_interrupted_two_step_txn_recovers_missing_app_before_failed_retry(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b14-10-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                target = apps / 'FluxMarkdown.app'
                # Simulate SIGKILL between `mv target previous.app` and placement: target is ABSENT, backup is in hidden stage!
                hidden_stage = apps / ('.flux-install.dead01' if installer == 'vendor' else '.flux-dev-install.dead01')
                hidden_stage.mkdir()
                bak_app = make_disposable_app(hidden_stage / 'previous.app', marker='prior-good', with_nested=True)
                st = os.lstat(bak_app)
                bak_id = f'{st.st_dev}:{st.st_ino}'
                (apps / '.flux-install.txn.json').write_text(json.dumps({
                    'target': str(target),
                    'backup': str(bak_app),
                    'backup_id': bak_id,
                    'staged': str(hidden_stage / 'FluxMarkdown.app'),
                    'staged_id': '0:0',
                }) + '\n', encoding='utf-8')
                self.assertFalse(target.exists())

                # Retry with a failing install -> reconcile MUST restore prior-good to target BEFORE retry fails!
                prefs = tmp / 'prefs.plist'
                prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
                defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
                noop = tmp / 'noop'
                noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                noop.chmod(0o755)
                tools = tmp / 'tools'
                tools.mkdir()
                for name in ('qlmanage', 'duti'):
                    (tools / name).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                    (tools / name).chmod(0o755)
                # Force retry failure (open exit 42 for dev; repair exit 42 for vendor)!
                (tools / 'open').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
                (tools / 'open').chmod(0o755)
                pk_shim = tmp / 'pk'
                pk_shim.write_text(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {target}/Contents/PlugIns/MarkdownPreview.appex"; fi\n'
                    f'exit 0\n',
                    encoding='utf-8',
                )
                pk_shim.chmod(0o755)
                failing_src = make_disposable_app(
                    tmp / 'src/FluxMarkdown.app',
                    marker='new-failing',
                    with_nested=True,
                    exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 42\n',
                )
                env = clean_git_env(
                    PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                    FLUX_DEFAULTS_BIN=str(defaults_shim),
                    FLUX_LSREGISTER_BIN=str(noop),
                    FLUX_PLUGINKIT_BIN=str(pk_shim),
                    FLUX_TEST_DISABLE_RENAME_SWAP='1',
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(failing_src), '--appdir', str(apps)]
                    if installer == 'vendor'
                    else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(failing_src)]
                )
                res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=25)
                self.assertEqual(res.returncode, 42, res.stderr)
                self.assertTrue(target.is_dir(), f'{installer}: interrupted target must be recovered even when retry fails')
                self.assertEqual((target / 'Contents/Resources/marker').read_text(encoding='utf-8'), 'prior-good')
                self.assertFalse((apps / '.flux-install.txn.json').exists())

    # MARK: - B14-11: Different install directories serialize Quick Look preference writes on shared per-user lock

    def test_b14_11_cross_appdir_installs_serialize_on_shared_per_user_lock(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-11-') as d:
            tmp = Path(d)
            apps_a = tmp / 'apps-system'
            apps_b = tmp / 'apps-user'
            apps_a.mkdir()
            apps_b.mkdir()
            shared_user_lock = tmp / 'shared-ql-user.flock'
            prefs = tmp / 'shared-prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            a_entered = tmp / 'a-entered'
            a_release = tmp / 'a-release'
            b_contention = tmp / 'b-contended'

            # Installer A promotes prefs, signals entry, waits for release, then FAILS (rolling back prefs!)
            src_a = make_disposable_app(
                tmp / 'src-a/FluxMarkdown.app',
                marker='from-a',
                with_nested=False,
                exe_body=(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "--default-md-state" ]; then echo "{{}}"; exit 0; fi\n'
                    f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.other.QL\n'
                    f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                    f'if [ -n "${{FLUX_QL_CHANGE_LEDGER:-}}" ]; then\n'
                    f'  printf \'{{"displayOrderWritten":true,"userHasOrderedWritten":true,"priorDisplayOrder":["com.other.QL"],"priorUserHasOrdered":false,"wroteElection":"none"}}\\n\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                    f'fi\n'
                    f'touch "{a_entered}"\n'
                    f'i=0; while [ ! -f "{a_release}" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i+1)); done\n'
                    f'exit 42\n'
                ),
            )
            # Installer B promotes prefs and SUCCEEDS!
            src_b = make_disposable_app(
                tmp / 'src-b/FluxMarkdown.app',
                marker='from-b',
                with_nested=False,
                exe_body=(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "--default-md-state" ]; then echo "{{}}"; exit 0; fi\n'
                    f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.other.QL\n'
                    f'"{defaults_shim}" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                    f'echo "editor_verification=preserved"\n'
                    f'exit 0\n'
                ),
            )

            env_a = clean_git_env(
                FLUX_QL_USER_LOCK_FILE=str(shared_user_lock),
                FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop),
            )
            env_b = clean_git_env(
                FLUX_QL_USER_LOCK_FILE=str(shared_user_lock),
                FLUX_LOCK_CONTENTION_FILE=str(b_contention),
                FLUX_DEFAULTS_BIN=str(defaults_shim), FLUX_LSREGISTER_BIN=str(noop), FLUX_PLUGINKIT_BIN=str(noop),
            )
            proc_a = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_a), '--appdir', str(apps_a)],
                env=env_a, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            proc_b = None
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not a_entered.is_file():
                    time.sleep(0.05)
                self.assertTrue(a_entered.is_file(), 'Installer A did not enter critical section')
                proc_b = subprocess.Popen(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_b), '--appdir', str(apps_b)],
                    env=env_b, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                dl2 = time.monotonic() + 5.0
                while time.monotonic() < dl2 and not b_contention.is_file():
                    time.sleep(0.05)
                self.assertTrue(b_contention.is_file(), 'B14-11: Installer B targeting a DIFFERENT APP_DIR must contend on shared per-user lock!')
                a_release.write_text('go', encoding='utf-8')
                out_a, err_a = proc_a.communicate(timeout=15)
                out_b, err_b = proc_b.communicate(timeout=15)
                self.assertEqual(proc_a.returncode, 42, err_a)
                self.assertEqual(proc_b.returncode, 0, out_b + err_b)
            finally:
                for p in (proc_a, proc_b):
                    if p is not None and p.poll() is None:
                        p.kill()
                        p.wait(timeout=5)
            # Because A rolled back BEFORE B acquired the shared per-user lock, B's committed preferences survive intact!
            final_prefs = plistlib.loads(prefs.read_bytes())
            self.assertEqual(final_prefs['displayOrder'], ['com.xykong.Markdown.QuickLook', 'com.other.QL'])
            self.assertIs(final_prefs['userHasOrdered'], True)

    # MARK: - B14-12: rc=125 propagates immediately before checking missing domain and preserves unresolved marker

    def test_b14_12_rc125_propagates_before_missing_domain_and_preserves_marker(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f'flux-b14-12-{installer}-') as d:
                tmp = Path(d)
                apps = tmp / 'Applications'
                apps.mkdir()
                marker_path = apps / '.flux-install.unresolved-owner'
                user_lock = tmp / 'ql-user.flock'
                user_marker = Path(str(user_lock) + '.unresolved-owner')
                # Simulate defaults emitting "Domain does not exist" AND returning 125 (unresolved helper ownership)!
                domains_called = tmp / 'domains.called'
                defaults_125 = tmp / 'defaults-125'
                defaults_125.write_text(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "domains" ]; then touch "{domains_called}"; echo ""; exit 0; fi\n'
                    f'echo "Domain com.apple.preferences.extensions.QuickLook does not exist" >&2\n'
                    f'echo "987654" > "{marker_path}"\n'
                    f'exit 125\n',
                    encoding='utf-8',
                )
                defaults_125.chmod(0o755)
                pk_called = tmp / 'pk.called'
                pk_shim = tmp / 'pk'
                pk_shim.write_text(f'#!/bin/bash\ntouch "{pk_called}"\nexit 0\n', encoding='utf-8')
                pk_shim.chmod(0o755)
                src = make_disposable_app(tmp / 'src/FluxMarkdown.app', with_nested=True)
                env = clean_git_env(
                    FLUX_INSTALL_APPDIR=str(apps),
                    FLUX_QL_USER_LOCK_FILE=str(user_lock),
                    FLUX_DEFAULTS_BIN=str(defaults_125),
                    FLUX_LSREGISTER_BIN=str(pk_shim),
                    FLUX_PLUGINKIT_BIN=str(pk_shim),
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)]
                    if installer == 'vendor'
                    else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                )
                res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=20)
                self.assertEqual(res.returncode, 125, f'{installer} must propagate rc=125 immediately (rc={res.returncode}, err={res.stderr})')
                self.assertFalse(domains_called.exists(), f'{installer} must NOT call `defaults domains` after rc=125!')
                self.assertFalse(pk_called.exists(), f'{installer} must NOT launch subsequent helpers after rc=125!')
                self.assertTrue(marker_path.is_file(), 'Original unresolved-owner marker must be preserved')
                self.assertIn('987654', marker_path.read_text(encoding='utf-8'))

    # MARK: - B14-13: Table-driven malformed election journal validation in both installers

    def test_b14_13_election_journal_table_driven_validation(self):
        v_src = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        jxa_anchor = v_src.index("<<'JXA_ELEC'")
        jxa_start = v_src.index('\n', jxa_anchor) + 1
        jxa_end = v_src.index('\nJXA_ELEC\n', jxa_start)
        jxa_code = v_src[jxa_start:jxa_end]

        d_src = (ROOT / 'scripts/install.sh').read_text(encoding='utf-8')
        runner_slice = d_src[d_src.index("PERL_GROUP_SUPERVISOR='"):d_src.index('export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"')]
        runner_slice += 'export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"\n'
        restore_start = d_src.index('restore_ql_election() {')
        restore_end = d_src.index('\n}\n', restore_start) + 3
        restore_fn = d_src[restore_start:restore_end]

        with tempfile.TemporaryDirectory(prefix='flux-b14-13-') as d:
            tmp = Path(d)
            # Vendor JXA_ELEC table (real QuickLookRegistration ledger schema + true legacy + malformed types)
            vendor_cases = [
                ('valid-pending', {'pluginElectionRollbackState': 'pending', 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'wrote:disabled'),
                ('valid-pending-default', {'pluginElectionRollbackState': 'pending', 'wrotePluginElection': True, 'priorPluginElection': 'absent'}, 'wrote:default'),
                ('valid-retired', {'pluginElectionRollbackState': 'retired', 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'retired'),
                ('valid-not-needed', {'pluginElectionRollbackState': 'not-needed', 'wrotePluginElection': False}, 'retired'),
                ('true-legacy-wrote-disabled', {'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'wrote:disabled'),
                ('true-legacy-no-write', {'wrotePluginElection': False}, 'retired'),
                ('malformed-null-state', {'pluginElectionRollbackState': None, 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'corrupt'),
                ('malformed-int-state', {'pluginElectionRollbackState': 123, 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'corrupt'),
                ('malformed-obj-state', {'pluginElectionRollbackState': {}, 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'corrupt'),
                ('malformed-arr-state', {'pluginElectionRollbackState': [], 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'corrupt'),
                ('malformed-bad-state', {'pluginElectionRollbackState': 'bogus', 'wrotePluginElection': True, 'priorPluginElection': 'disabled'}, 'unknown'),
                ('malformed-not-needed-wrote', {'pluginElectionRollbackState': 'not-needed', 'wrotePluginElection': True}, 'unknown'),
                ('malformed-null-prior', {'wrotePluginElection': True, 'priorPluginElection': None}, 'corrupt'),
                ('malformed-root-arr', [], 'corrupt'),
            ]
            for name, payload, expected in vendor_cases:
                p = tmp / f'vendor-{name}.json'
                p.write_text(json.dumps(payload), encoding='utf-8')
                r = subprocess.run(
                    ['/usr/bin/osascript', '-l', 'JavaScript', '-', str(p)],
                    input=jxa_code, capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r.returncode, 0, f'vendor/{name}: {r.stderr}')
                self.assertEqual(r.stdout.strip(), expected, f'vendor/{name}: got {r.stdout.strip()!r}, want {expected!r}')

            # Dev restore_ql_election table: malformed journals MUST return 1 AND NEVER invoke pluginkit!
            pk_invoked = tmp / 'pk-invoked'
            pk_state = tmp / 'pk-state'
            pk_spy = tmp / 'pk-spy'
            pk_spy.write_text(
                f'#!/bin/bash\n'
                f'echo "$*" >> "{pk_invoked}"\n'
                f'if [ "$1" = "-e" ]; then\n'
                f'  case "$2" in ignore) echo "-" > "{pk_state}" ;; default) echo " " > "{pk_state}" ;; use) echo "+" > "{pk_state}" ;; esac\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "-m" ]; then\n'
                f'  p="+"; [ -f "{pk_state}" ] && p=$(cat "{pk_state}")\n'
                f'  echo "${{p}}    com.xykong.Markdown.QuickLook(1.2.3) Path = {tmp}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"\n'
                f'fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_spy.chmod(0o755)
            dev_cases = [
                ('valid-use-disabled', {'wroteElection': 'use', 'priorElection': 'disabled'}, 0, True, 'ignore', '-'),
                ('valid-use-default', {'wroteElection': 'use', 'priorElection': 'default'}, 0, True, 'default', ' '),
                ('malformed-empty-obj', {}, 1, False, None, None),
                ('malformed-null-prior', {'wroteElection': 'use', 'priorElection': None}, 1, False, None, None),
                ('malformed-int-prior', {'wroteElection': 'use', 'priorElection': 1}, 1, False, None, None),
                ('malformed-bad-prior', {'wroteElection': 'use', 'priorElection': 'bogus'}, 1, False, None, None),
                ('malformed-bad-wrote', {'wroteElection': 'ignore', 'priorElection': 'disabled'}, 1, False, None, None),
                ('malformed-root-arr', [], 1, False, None, None),
            ]
            for name, payload, exp_rc, expect_pk, exp_flag, exp_state in dev_cases:
                if pk_invoked.exists():
                    pk_invoked.unlink()
                pk_state.write_text('+', encoding='utf-8')
                p = tmp / f'dev-{name}.json'
                p.write_text(json.dumps(payload), encoding='utf-8')
                script = (
                    f'#!/bin/bash\nset -u\n'
                    f'PLUGINKIT_BIN="{pk_spy}"\n'
                    f'TARGET_APP="{tmp}/FluxMarkdown.app"\n'
                    f'CMD_TIMEOUT="5"\n'
                    f'LOCK_UNRESOLVED_FILE="{tmp}/unres"\n'
                    f'{runner_slice}\n'
                    f'{restore_fn}\n'
                    f'restore_ql_election "{p}"\n'
                )
                r = subprocess.run(['/bin/bash', '-c', script], capture_output=True, text=True, timeout=10)
                self.assertEqual(r.returncode, exp_rc, f'dev/{name}: rc={r.returncode}, out={r.stdout!r}, err={r.stderr!r}')
                if expect_pk:
                    # B15-42: Assert initial -m query, exact -e ignore/default write, second -m readback, and final state!
                    lines = pk_invoked.read_text(encoding='utf-8').splitlines()
                    self.assertGreaterEqual(len(lines), 3, f'dev/{name}: expected query -> -e -> readback, got {lines!r}')
                    self.assertTrue(lines[0].startswith('-m '), f'dev/{name}: first call must be -m query: {lines!r}')
                    self.assertEqual(lines[1], f'-e {exp_flag} -i com.xykong.Markdown.QuickLook', f'dev/{name}: wrong -e write: {lines!r}')
                    self.assertTrue(lines[2].startswith('-m '), f'dev/{name}: third call must be -m readback: {lines!r}')
                    self.assertEqual(pk_state.read_text(encoding='utf-8').strip('\n'), exp_state, f'dev/{name}: final state mismatch')
                else:
                    self.assertFalse(pk_invoked.exists(), f'dev/{name}: malformed journal MUST NOT invoke pluginkit!')

            # B15-42 negative control: pluginkit -e exits 0 WITHOUT changing state (`+` stays `+`) -> rollback MUST fail!
            pk_noop_write = tmp / 'pk-noop-write'
            pk_noop_write.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {tmp}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"; fi\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            pk_noop_write.chmod(0o755)
            p_noop = tmp / 'dev-noop-rb.json'
            p_noop.write_text(json.dumps({'wroteElection': 'use', 'priorElection': 'disabled'}), encoding='utf-8')
            r_noop = subprocess.run(
                ['/bin/bash', '-c', (
                    f'#!/bin/bash\nset -u\nPLUGINKIT_BIN="{pk_noop_write}"\nTARGET_APP="{tmp}/FluxMarkdown.app"\n'
                    f'CMD_TIMEOUT="5"\nLOCK_UNRESOLVED_FILE="{tmp}/unres"\n{runner_slice}\n{restore_fn}\nrestore_ql_election "{p_noop}"\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_noop.returncode, 0, 'B15-42: pluginkit -e exiting 0 without changing live state MUST fail rollback!')

    # MARK: - B14-14: Dev installer rolls back when `open` exits 0 without host completion ack

    def test_b14_14_dev_installer_rolls_back_when_open_exits_0_without_host_ack(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-14-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            make_disposable_app(apps / 'FluxMarkdown.app', marker='old-safe', with_nested=True)
            new_src = make_disposable_app(tmp / 'src/FluxMarkdown.app', marker='new-unacked', with_nested=True)
            prefs = tmp / 'prefs.plist'
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}))
            defaults_shim = make_defaults_shim(tmp / 'defaults', prefs)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            ext_path = apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
            pk_shim = tmp / 'pk'
            pk_shim.write_text(
                f'#!/bin/bash\nif [ "$1" = "-m" ]; then echo "+    com.xykong.Markdown.QuickLook(1.2.3) Path = {ext_path}"; fi\nexit 0\n',
                encoding='utf-8',
            )
            pk_shim.chmod(0o755)
            tools = tmp / 'tools'
            tools.mkdir()
            for name in ('qlmanage', 'duti'):
                (tools / name).write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                (tools / name).chmod(0o755)

            # Negative case: open exits 0 WITHOUT writing host startup completion ack!
            make_open_ack_shim(tools / 'open', emit_ack=False)
            env = clean_git_env(
                PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                FLUX_INSTALL_APPDIR=str(apps),
                FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                FLUX_DEFAULTS_BIN=str(defaults_shim),
                FLUX_LSREGISTER_BIN=str(noop),
                FLUX_PLUGINKIT_BIN=str(pk_shim),
            )
            r_noack = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=25,
            )
            self.assertNotEqual(r_noack.returncode, 0, 'open exit 0 without host ack MUST roll back')
            self.assertIn('missing per-run ack', r_noack.stderr)
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'old-safe')

            # Positive control: open validates full args + forwards --register-only to fake host -> commits!
            make_open_ack_shim(tools / 'open', emit_ack=True, expected_app=apps / 'FluxMarkdown.app')
            r_ok = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(new_src)],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'new-unacked')

    # MARK: - B14-15 & B14-16: Bounded identity lookups & retained timed-out captures across diagnostic scripts

    def test_b14_15_and_b14_16_diagnostic_ps_deadlines_and_retained_timeout_cleanup(self):
        with tempfile.TemporaryDirectory(prefix='flux-b14-15-16-') as d:
            tmp = Path(d)
            hung_ps = tmp / 'hung-ps'
            hung_ps.write_text('#!/bin/bash\nsleep 30\n', encoding='utf-8')
            hung_ps.chmod(0o755)

            # 1. B14-15 across diagnose-update.sh, diagnose-quicklook-session.sh, and verify_truncation.sh!
            u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
            u_cap = u_src[u_src.index('active_capture_pid='):u_src.index('capture_stdout_only()')]
            t0 = time.monotonic()
            r_u15 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/u15-raw"; safe="{tmp}/u15-safe"; mkdir -p "$raw" "$safe"\n'
                    f'start=$SECONDS; FLUX_PS_BIN="{hung_ps}"\n'
                    f'{u_cap}\n'
                    f'CAPTURE_BUDGET_SEC=1 capture slow /bin/sleep 20; rc=$?\n'
                    f'for urec in ${{unresolved_captures[@]+"${{unresolved_captures[@]}}"}}; do up="${{urec%%|*}}"; ur="${{urec#*|}}"; ul="${{ur%%|*}}"; '
                    f'if [ -n "$up" ] && [ -n "$ul" ] && [ "$(/bin/ps -p "$up" -o lstart= 2>/dev/null | tr -s " " | sed "s/^ *//;s/ *$//")" = "$ul" ]; then kill -9 "$up" 2>/dev/null || :; fi; done\n'
                    f'exit $rc\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_u15.returncode, 124, r_u15.stderr)
            self.assertLess(time.monotonic() - t0, 4.5, 'diagnose-update.sh capture must bound hung ps inside 1s budget')

            q_src = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
            q_cap = q_src[q_src.index('capture_pid='):q_src.index('verify_shareable_zip()')]
            t0 = time.monotonic()
            r_q15 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/q15-raw"; safe="{tmp}/q15-safe"; mkdir -p "$raw" "$safe"\n'
                    f'FLUX_PS_BIN="{hung_ps}"; finish(){{ :; }}\n'
                    f'{q_cap}\n'
                    f'capture slow 1 /bin/sleep 20; rc=$?\n'
                    f'for urec in ${{unresolved_captures[@]+"${{unresolved_captures[@]}}"}}; do up="${{urec%%|*}}"; ur="${{urec#*|}}"; ul="${{ur%%|*}}"; '
                    f'if [ -n "$up" ] && [ -n "$ul" ] && [ "$(/bin/ps -p "$up" -o lstart= 2>/dev/null | tr -s " " | sed "s/^ *//;s/ *$//")" = "$ul" ]; then kill -9 "$up" 2>/dev/null || :; fi; done\n'
                    f'exit $rc\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_q15.returncode, 124, r_q15.stderr)
            self.assertLess(time.monotonic() - t0, 4.5, 'diagnose-quicklook-session.sh capture must bound hung ps inside 1s budget')
            self.assertIn('slow exit=124 timeout=yes', (tmp / 'q15-safe/collection-health.txt').read_text(encoding='utf-8'))

            vt_src = (ROOT / 'scripts/verify_truncation.sh').read_text(encoding='utf-8')
            vt_helpers = vt_src[vt_src.index('PS_BIN='):vt_src.index('trap cleanup EXIT')]
            t0 = time.monotonic()
            r_v15 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; WORK_DIR="{tmp}/v15-work"; mkdir -p "$WORK_DIR"\n'
                    f'QL_PID=""; QL_LSTART=""; LOG_PID=""; LOG_LSTART=""; FLUX_PS_BIN="{hung_ps}"\n'
                    f'{vt_helpers}\n'
                    f'/bin/sleep 20 & p=$!\n'
                    f'v=$(pid_lstart_retry "$p" 400)\n'
                    f'kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null || true\n'
                    f'[ -z "$v" ]\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_v15.returncode, 0, r_v15.stderr)
            self.assertLess(time.monotonic() - t0, 3.0, 'verify_truncation.sh pid_lstart_retry must bound hung ps')

            # 2. B14-16: Watchdog misses due to transient ps outage, wait_bounded times out (124),
            #    ps recovers before finalize()/finish() -> surviving child is killed AND timeout=yes recorded!
            ps_flag = tmp / 'ps-outage'
            flaky_ps = tmp / 'flaky-ps'
            flaky_ps.write_text(
                f'#!/bin/bash\nif [ -f "{ps_flag}" ]; then exit 1; fi\nexec /bin/ps "$@"\n',
                encoding='utf-8',
            )
            flaky_ps.chmod(0o755)

            # 2a. diagnose-quicklook-session.sh
            q_fin = q_src[q_src.index('finish(){'):q_src.index(' [ -f "$raw/events.jsonl" ]')]
            q_child_pid = tmp / 'q16-child.pid'
            r_q16 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/q16-raw"; safe="{tmp}/q16-safe"; mkdir -p "$raw" "$safe"\n'
                    f'stream_pid=; stream_lstart=; samples_pid=; samples_lstart=; FLUX_PS_BIN="{flaky_ps}"\n'
                    f'{q_cap}\n'
                    f'{q_fin}\n}}\n'
                    f'# Enable ps outage right after child starts (so capture_lstart is known, watchdog skips signaling!)\n'
                    f'capture slow 1 /bin/bash -c \'echo $$ > "{q_child_pid}"; sleep 0.2; touch "{ps_flag}"; sleep 30\' || true\n'
                    f'rm -f "{ps_flag}"\n'
                    f'finish\n'
                )],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_q16.returncode, 0, r_q16.stderr)
            q_health = (tmp / 'q16-safe/collection-health.txt').read_text(encoding='utf-8')
            self.assertIn('slow exit=124 timeout=yes', q_health, f'B14-16: must report timeout=yes even when watchdog skipped marker:\n{q_health}')
            qpid = int(q_child_pid.read_text(encoding='utf-8').strip())
            # B15-43: Never send unconditional SIGKILL after confirming ProcessLookupError!
            with self.assertRaises(ProcessLookupError, msg='B14-16: finish() must kill retained timed-out capture after ps recovers'):
                os.kill(qpid, 0)

            # 2b. diagnose-update.sh
            u_fin = u_src[u_src.index('finalize() {'):u_src.index('  metadata final')]
            u_child_pid = tmp / 'u16-child.pid'
            r_u16 = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/u16-raw"; safe="{tmp}/u16-safe"; mkdir -p "$raw" "$safe"\n'
                    f'start=$SECONDS; stop_reason=duration; stream_pid=; stream_lstart=; stream_dead=0; baseline_pid=; baseline_lstart=; FLUX_PS_BIN="{flaky_ps}"\n'
                    f'{u_cap}\n'
                    f'{u_fin}\n}}\n'
                    f'CAPTURE_BUDGET_SEC=1 capture slow /bin/bash -c \'echo $$ > "{u_child_pid}"; sleep 0.2; touch "{ps_flag}"; sleep 30\' || true\n'
                    f'rm -f "{ps_flag}"\n'
                    f'finalize\n'
                )],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_u16.returncode, 0, r_u16.stderr)
            upid = int(u_child_pid.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError, msg='B14-16: finalize() must kill retained timed-out capture after ps recovers'):
                os.kill(upid, 0)

    # MARK: - B14-20, B14-27, B14-28: Issue 64 PDF digest binding, step deadlines, and runner checkout pinning

    def test_b14_20_27_28_issue64_export_digest_binding_deadlines_and_checkout_pinning(self):
        def make_issue64_sandbox(tmp: Path, *, exe_body: str, swift_body: str) -> tuple[Path, Path, Path]:
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts/issue64').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/test-issue64-product-export.sh', repo / 'scripts/test-issue64-product-export.sh')
            (repo / 'scripts/test-issue64-product-export.sh').chmod(0o755)
            (repo / 'scripts/issue64/asset-closure.py').write_text(
                '#!/usr/bin/env python3\n'
                'import json\n'
                'print(json.dumps({"mode": "host", "entryScript": "assets/index.js", '
                '"modules": [f"assets/mod-{i}.js" for i in range(45)], '
                '"licenses": {"katex": "MIT"}}))\n',
                encoding='utf-8',
            )
            (repo / 'scripts/issue64/inspect-product-pdf.swift').write_text('// inspector v1\n', encoding='utf-8')
            (repo / 'docs/research/issue64').mkdir(parents=True)
            (repo / 'docs/research/issue64/valid-original-syntax.md').write_text('# Valid\n', encoding='utf-8')
            dist = repo / 'web-renderer/dist'
            (dist / '.vite').mkdir(parents=True)
            (dist / 'index.html').write_text('<html></html>\n', encoding='utf-8')
            (dist / '.vite/manifest.json').write_text(json.dumps({'a': {'file': 'index.html'}}), encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init issue64 sandbox')

            app = make_disposable_app(tmp / 'FluxMarkdown.app', with_nested=False, exe_body=exe_body)
            app_dist = app / 'Contents/Resources/dist'
            shutil.copytree(dist, app_dist)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True, capture_output=True)

            swift_shim = tmp / 'swift-shim'
            swift_shim.write_text(swift_body, encoding='utf-8')
            swift_shim.chmod(0o755)
            return repo, app, swift_shim

        normal_swift = (
            '#!/usr/bin/env python3\n'
            'import hashlib, json, pathlib, sys\n'
            'pdf_sha = hashlib.sha256(pathlib.Path(sys.argv[2]).read_bytes()).hexdigest()\n'
            'print(json.dumps({"pages": 2, "internalLinks": [{"sourcePage": 2, "destinationPage": 2, "destinationVerified": True}], "pdfSha256": pdf_sha}))\n'
        )
        normal_exe = (
            '#!/bin/bash\n'
            'in_f="$2"; out_f="$3"\n'
            'if [[ "$in_f" == *invalid.md ]]; then\n'
            '  echo "Stage: prepare-export"\n'
            '  echo "Export blocked by mathematics rendering error"\n'
            '  exit 1\n'
            'fi\n'
            'echo "%PDF-1.4 valid" > "$out_f"\n'
            'exit 0\n'
        )

        # 1. B14-20: Mutating valid.pdf AFTER valid-inspect (during invalid export) MUST fail!
        with tempfile.TemporaryDirectory(prefix='flux-b14-20-') as d:
            tmp = Path(d)
            mutating_exe = (
                '#!/bin/bash\n'
                'in_f="$2"; out_f="$3"\n'
                'if [[ "$in_f" == *invalid.md ]]; then\n'
                '  echo "%PDF-1.4 TAMPERED" > "$(dirname "$out_f")/valid.pdf"\n'
                '  echo "Stage: prepare-export"\n'
                '  echo "Export blocked by mathematics rendering error"\n'
                '  exit 1\n'
                'fi\n'
                'echo "%PDF-1.4 original" > "$out_f"\n'
                'exit 0\n'
            )
            repo, app, swift_shim = make_issue64_sandbox(tmp, exe_body=mutating_exe, swift_body=normal_swift)
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/test-issue64-product-export.sh'), str(app), str(tmp / 'out')],
                cwd=repo, env=clean_git_env(FLUX_SWIFT_BIN=str(swift_shim)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'B14-20: Tampering valid.pdf after inspection must fail')
            self.assertIn('valid.pdf bytes changed after structural inspection', r.stderr)

        # 2. B14-27: Stalled candidate launch AND stalled PDF inspector each fail within monotonic deadline!
        with tempfile.TemporaryDirectory(prefix='flux-b14-27a-') as d:
            tmp = Path(d)
            stalled_exe = '#!/bin/bash\nsleep 30\n'
            repo, app, swift_shim = make_issue64_sandbox(tmp, exe_body=stalled_exe, swift_body=normal_swift)
            t0 = time.monotonic()
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/test-issue64-product-export.sh'), str(app), str(tmp / 'out')],
                cwd=repo, env=clean_git_env(FLUX_SWIFT_BIN=str(swift_shim), FLUX_ISSUE64_STEP_TIMEOUT_SECONDS='0.6'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertLess(time.monotonic() - t0, 5.0, 'B14-27: Stalled candidate must be bounded')
            self.assertIn('stage=valid-export', r.stderr)

        with tempfile.TemporaryDirectory(prefix='flux-b14-27b-') as d:
            tmp = Path(d)
            stalled_swift = '#!/bin/bash\nsleep 30\n'
            repo, app, swift_shim = make_issue64_sandbox(tmp, exe_body=normal_exe, swift_body=stalled_swift)
            t0 = time.monotonic()
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/test-issue64-product-export.sh'), str(app), str(tmp / 'out')],
                cwd=repo, env=clean_git_env(FLUX_SWIFT_BIN=str(swift_shim), FLUX_ISSUE64_INSPECTOR_TIMEOUT_SECONDS='0.6'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertLess(time.monotonic() - t0, 5.0, 'B14-27: Stalled PDF inspector must be bounded')
            self.assertIn('stage=valid-inspect', r.stderr)

        # 3. B14-28: Advancing checkout HEAD between exports MUST be rejected (no mixed-revision report)!
        with tempfile.TemporaryDirectory(prefix='flux-b14-28-') as d:
            tmp = Path(d)
            # Advance HEAD inside repo during invalid-export!
            advancing_exe = (
                f'#!/bin/bash\n'
                f'in_f="$2"; out_f="$3"\n'
                f'if [[ "$in_f" == *invalid.md ]]; then\n'
                f'  echo "later" > "{tmp}/repo/later.txt"\n'
                f'  git -C "{tmp}/repo" add later.txt\n'
                f'  git -C "{tmp}/repo" commit -m "concurrent checkout advance" >/dev/null 2>&1\n'
                f'  echo "Stage: prepare-export"\n'
                f'  echo "Export blocked by mathematics rendering error"\n'
                f'  exit 1\n'
                f'fi\n'
                f'echo "%PDF-1.4 ok" > "$out_f"\n'
                f'exit 0\n'
            )
            repo, app, swift_shim = make_issue64_sandbox(tmp, exe_body=advancing_exe, swift_body=normal_swift)
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/test-issue64-product-export.sh'), str(app), str(tmp / 'out')],
                cwd=repo, env=clean_git_env(FLUX_SWIFT_BIN=str(swift_shim)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, 'B14-28: Mixed-revision runner checkout must be rejected')
            self.assertIn('Runner checkout HEAD changed', r.stderr)

    # MARK: - B14-21: Review-packet rebuild invalidates prior approval BEFORE modifying index.html/crops

    def test_b14_21_review_packet_rebuild_invalidates_prior_approval_on_interruption(self):
        spec = importlib.util.spec_from_file_location('build_review_packet', ROOT / 'scripts/issue64/build-review-packet.py')
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        # Lightweight in-memory fitz stub so test runs deterministically even without PyMuPDF installed
        class _FakePix:
            def __init__(self, tag: bytes):
                self._tag = tag
            def tobytes(self, fmt: str) -> bytes:
                return b'\x89PNG\r\n\x1a\n' + self._tag

        class _FakePage:
            def __init__(self, tag: bytes):
                self._tag = tag
            def get_pixmap(self, matrix=None, clip=None, alpha=False):
                return _FakePix(self._tag)

        class _FakeDoc:
            def __init__(self, stream: bytes):
                self._tag = hashlib.sha256(stream).digest()[:8]
            def __getitem__(self, idx: int):
                return _FakePage(self._tag)

        fake_fitz = types.ModuleType('fitz')
        fake_fitz.Matrix = lambda a, b: (a, b)
        fake_fitz.Rect = lambda box: box
        fake_fitz.open = lambda stream, filetype='pdf': _FakeDoc(stream)

        prev_fitz = sys.modules.get('fitz')
        sys.modules['fitz'] = fake_fitz
        try:
            with tempfile.TemporaryDirectory(prefix='flux-b14-21-') as d:
                root = Path(d)
                (root / 'docs/research/issue64').mkdir(parents=True)
                shutil.copy2(ROOT / 'docs/research/issue64/math-cases.json', root / 'docs/research/issue64/math-cases.json')
                out = root / 'output/pdf/issue64-review'
                out.mkdir(parents=True)
                (root / 'output/pdf/issue64-independent-reference.pdf').write_bytes(b'%PDF-ref-v1')
                cand_v1 = b'%PDF-cand-v1'
                (out / 'candidate.pdf').write_bytes(cand_v1)
                (out / 'numbering-contracts.pdf').write_bytes(b'%PDF-num-v1')
                cand_v1_sha = hashlib.sha256(cand_v1).hexdigest()
                (out / 'app-export-evidence.json').write_text(json.dumps({
                    'candidatePDFSha256': cand_v1_sha,
                    'executableSha256': 'a' * 64,
                    'runnerCommit': 'b' * 40,
                    'structure': {'pdfSha256': cand_v1_sha, 'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
                    'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
                }), encoding='utf-8')

                # First build + approve receipt -> manifest says reviewerSignOff=True!
                idx_path = mod.build_review_packet(root)
                page_v1_sha = hashlib.sha256(idx_path.read_bytes()).hexdigest()
                m0 = json.loads((out / 'manifest.json').read_text(encoding='utf-8'))
                receipt_path = out / 'human-review.json'
                receipt_path.write_text(json.dumps({
                    'approved': True,
                    'decision': 'approved',
                    'scope': 'all',
                    'reviewer': 'qa',
                    'reviewedAt': '2026-12-23T00:00:00Z',
                    'reviewedPageSha256': page_v1_sha,
                    'reviewedBuildBindingSha256': m0['expectedBuildBindingSha256'],
                }), encoding='utf-8')
                mod.build_review_packet(root)
                m1 = json.loads((out / 'manifest.json').read_text(encoding='utf-8'))
                self.assertTrue(m1['reviewerSignOff'])
                self.assertEqual(m1['reviewStatus'], 'approved')

                # Update candidate.pdf AND make human-review.json unreadable -> fails AFTER index.html replacement!
                cand_v2 = b'%PDF-cand-v2-changed'
                (out / 'candidate.pdf').write_bytes(cand_v2)
                cand_v2_sha = hashlib.sha256(cand_v2).hexdigest()
                (out / 'app-export-evidence.json').write_text(json.dumps({
                    'candidatePDFSha256': cand_v2_sha,
                    'executableSha256': 'a' * 64,
                    'runnerCommit': 'b' * 40,
                    'structure': {'pdfSha256': cand_v2_sha, 'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
                    'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
                }), encoding='utf-8')
                receipt_path.chmod(0o000)
                try:
                    with self.assertRaises(PermissionError):
                        mod.build_review_packet(root)
                finally:
                    receipt_path.chmod(0o600)

                # B14-21: manifest.json MUST already be valid JSON with reviewerSignOff=False (never stale True or truncated)!
                m2 = json.loads((out / 'manifest.json').read_text(encoding='utf-8'))
                self.assertIs(m2['reviewerSignOff'], False)
                self.assertIn(m2['reviewStatus'], ('rebuilding', 'failed'))

                # B14-20 validation inside validate_export_evidence: structure.pdfSha256 mismatch rejected!
                with self.assertRaises(ValueError):
                    mod.validate_export_evidence({
                        'candidatePDFSha256': cand_v2_sha,
                        'executableSha256': 'a' * 64,
                        'structure': {'pdfSha256': cand_v1_sha},
                        'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
                    }, cand_v2_sha)
        finally:
            if prev_fitz is None:
                sys.modules.pop('fitz', None)
            else:
                sys.modules['fitz'] = prev_fitz

    # MARK: - B14-22 & B15-40: Execute ACTUAL production open-PR verifier in submit-to-homebrew.sh

    def test_b14_22_submit_to_homebrew_rejects_stale_open_pr_mismatch(self):
        sub_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
        # B15-40: Extract and EXECUTE the actual production open-PR lookup & verification block
        # with a stubbed `gh` CLI and local fixture refs (never a hand-rolled reimplementation)!
        block_start = sub_src.index('BRANCH="add-flux-markdown-${CASK_VERSION}"')
        block_end = sub_src.index('KEEP_WORK_ON_EXIT=1')
        prod_open_pr_block = sub_src[block_start:block_end]

        with tempfile.TemporaryDirectory(prefix='flux-b14-22-') as d:
            tmp = Path(d)
            cask_bytes = b'cask "flux-markdown" do\n  version "1.2.3"\n  sha256 "' + (b'a' * 64) + b'"\nend\n'
            frozen = tmp / 'frozen-cask.rb'
            frozen.write_bytes(cask_bytes)
            hc = tmp / 'homebrew-cask'
            hc.mkdir()
            git_run(hc, 'init', '-b', 'master')
            git_run(hc, 'config', 'user.email', 'test@example.com')
            git_run(hc, 'config', 'user.name', 'Test')
            (hc / 'Casks/f').mkdir(parents=True)
            (hc / 'Casks/f/flux-markdown.rb').write_bytes(b'cask "flux-markdown" do\n  version "1.2.2"\nend\n')
            git_run(hc, 'add', '.')
            git_run(hc, 'commit', '-m', 'base')
            base_oid = git_run(hc, 'rev-parse', 'HEAD')
            git_run(hc, 'update-ref', 'refs/remotes/upstream/master', base_oid)

            git_run(hc, 'checkout', '-b', 'pr-stale')
            (hc / 'Casks/f/flux-markdown.rb').write_bytes(cask_bytes.replace(b'a' * 64, b'b' * 64))
            git_run(hc, 'add', '.')
            git_run(hc, 'commit', '-m', 'stale cask')
            stale_oid = git_run(hc, 'rev-parse', 'HEAD')

            git_run(hc, 'checkout', '-b', 'pr-match', base_oid)
            (hc / 'Casks/f/flux-markdown.rb').write_bytes(cask_bytes)
            git_run(hc, 'add', '.')
            git_run(hc, 'commit', '-m', 'exact cask')
            match_oid = git_run(hc, 'rev-parse', 'HEAD')
            git_run(hc, 'checkout', 'master')

            def run_prod_block(gh_exit: int, gh_stdout: str) -> subprocess.CompletedProcess:
                tools = tmp / f'gh-bin-{abs(hash((gh_exit, gh_stdout))) % 100000}'
                tools.mkdir(exist_ok=True)
                gh_stub = tools / 'gh'
                payload_file = tools / 'gh-out.txt'
                payload_file.write_text(gh_stdout, encoding='utf-8')
                gh_stub.write_text(
                    f'#!/bin/bash\n'
                    f'# B16-07: Validate exact REST pulls API invocation with head=owner:branch & pagination!\n'
                    f'if [ "$1" = "api" ]; then\n'
                    f'  printf "%s\\n" "$*" >> "{tools}/gh-args.log"\n'
                    f'  [[ " $* " == *"--paginate"* ]] || {{ echo "missing --paginate" >&2; exit 2; }}\n'
                    f'  [[ " $* " == *"--slurp"* ]] || {{ echo "missing --slurp" >&2; exit 2; }}\n'
                    f'  [[ " $* " == *"repos/Homebrew/homebrew-cask/pulls?state=open&head=xykong%3Aadd-flux-markdown-1.2.3&per_page=100"* ]] || {{ echo "unexpected endpoint: $*" >&2; exit 2; }}\n'
                    f'  cat "{payload_file}"\n'
                    f'  exit {gh_exit}\n'
                    f'fi\n'
                    f'# B21-17: Support live `gh pr view <num>` readback returning matching OPEN PR object.\n'
                    f'if [ "$1" = "pr" ] && [ "$2" = "view" ]; then\n'
                    f'  python3 -c "import json, pathlib; p = json.loads(pathlib.Path({str(payload_file)!r}).read_text())[0]; p.setdefault(\'state\', \'OPEN\'); print(json.dumps(p))"\n'
                    f'  exit 0\n'
                    f'fi\n'
                    f'cat "{payload_file}"\nexit {gh_exit}\n',
                    encoding='utf-8',
                )
                gh_stub.chmod(0o755)
                work = tmp / f'work-{abs(hash((gh_exit, gh_stdout))) % 100000}'
                work.mkdir(exist_ok=True)
                harness = (
                    f'#!/bin/bash\nset -euo pipefail\n'
                    f'CASK_VERSION="1.2.3"\nGITHUB_USER="xykong"\n'
                    f'WORK_DIR="{work}"\nFROZEN_CASK="{frozen}"\n'
                    f'cd "{hc}"\n'
                    f'{prod_open_pr_block}\n'
                    f'echo "PROCEEDED_TO_NEW_SUBMISSION"\n'
                )
                return subprocess.run(
                    ['/bin/bash', '-c', harness],
                    env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                    capture_output=True, text=True, timeout=15,
                )

            # 1. Matching open PR -> exits 0 and does NOT proceed to new submission or create branch!
            r_match = run_prod_block(0, json.dumps([{
                'url': 'https://github.com/Homebrew/homebrew-cask/pull/999',
                'number': 999, 'baseRefName': 'master', 'headRefOid': match_oid,
                'headRefName': 'add-flux-markdown-1.2.3', 'headRepositoryOwner': {'login': 'xykong'},
            }]))
            self.assertEqual(r_match.returncode, 0, r_match.stdout + r_match.stderr)
            self.assertIn('already exists and matches frozen cask', r_match.stdout)
            self.assertNotIn('PROCEEDED_TO_NEW_SUBMISSION', r_match.stdout)

            # 2. Stale bytes PR -> MUST fail (non-zero) via production `cmp -s`!
            r_stale = run_prod_block(0, json.dumps([{
                'url': 'https://github.com/Homebrew/homebrew-cask/pull/998',
                'number': 998, 'baseRefName': 'master', 'headRefOid': stale_oid,
                'headRefName': 'add-flux-markdown-1.2.3', 'headRepositoryOwner': {'login': 'xykong'},
            }]))
            self.assertNotEqual(r_stale.returncode, 0)
            self.assertIn('differs from the freshly verified frozen cask', r_stale.stderr)

            # 3. Wrong base branch -> MUST fail!
            r_base = run_prod_block(0, json.dumps([{
                'url': 'https://github.com/Homebrew/homebrew-cask/pull/997',
                'number': 997, 'baseRefName': 'develop', 'headRefOid': match_oid,
                'headRefName': 'add-flux-markdown-1.2.3', 'headRepositoryOwner': {'login': 'xykong'},
            }]))
            self.assertNotEqual(r_base.returncode, 0)

            # 4. Failed `gh pr list` CLI call -> MUST fail closed (NOT proceed to new submission — B15-18)!
            r_err = run_prod_block(1, '')
            self.assertNotEqual(r_err.returncode, 0)
            self.assertNotIn('PROCEEDED_TO_NEW_SUBMISSION', r_err.stdout)

            # 5. Verified empty JSON list `[]` -> cleanly proceeds to new submission!
            r_empty = run_prod_block(0, '[]')
            self.assertEqual(r_empty.returncode, 0, r_empty.stderr)
            self.assertIn('PROCEEDED_TO_NEW_SUBMISSION', r_empty.stdout)


if __name__ == '__main__':
    unittest.main()
