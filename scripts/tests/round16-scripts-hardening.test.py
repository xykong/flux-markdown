#!/usr/bin/env python3
"""Round 16 standalone regression tests covering Slice 4 findings B16-01..B16-23."""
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
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R16 = create_suite_ql_isolation_dir('flux-r16-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith('GIT_') and not k.startswith('FLUX_')
    }
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    # B20-23: Isolate Git fixtures from the developer's global/system config (e.g. commit.gpgSign, core.hooksPath)!
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R16)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str, env: dict[str, str] | None = None) -> str:
    res = subprocess.run(
        ['git', *args],
        cwd=cwd,
        env=env or clean_git_env(),
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def make_fake_flux_bundle(path: Path, version: str = '1.0.0', marker: str = 'v1') -> None:
    (path / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (path / 'Contents/Resources').mkdir(parents=True, exist_ok=True)
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents').mkdir(parents=True, exist_ok=True)
    (path / 'Contents/Info.plist').write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        '</dict></plist>\n',
        encoding='utf-8',
    )
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist').write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>\n'
        '</dict></plist>\n',
        encoding='utf-8',
    )
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/Info.plist').write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>\n'
        '</dict></plist>\n',
        encoding='utf-8',
    )
    host_bin = path / 'Contents/MacOS/FluxMarkdown'
    host_bin.write_text(
        '#!/bin/bash\n'
        'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
        'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"; exit 0\n'
        'fi\n'
        'exit 0\n',
        encoding='utf-8',
    )
    host_bin.chmod(0o755)
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview').chmod(0o755)
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/MacOS').mkdir(parents=True, exist_ok=True)
    xpc_bin = path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/MacOS/FluxMarkdownSearchLauncher'
    xpc_bin.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
    xpc_bin.chmod(0o755)
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist').write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>\n'
        '  <key>CFBundleExecutable</key><string>MarkdownPreview</string>\n'
        '</dict></plist>\n',
        encoding='utf-8',
    )
    (path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/Info.plist').write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string>\n'
        '</dict></plist>\n',
        encoding='utf-8',
    )
    (path / 'Contents/Resources/marker').write_text(marker, encoding='utf-8')
    for sub in (
        path / 'Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc',
        path / 'Contents/PlugIns/MarkdownPreview.appex',
        path,
    ):
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)


class Round16ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B16-01: Publication refuses pre-existing remote master divergence BEFORE mutating GitHub

    def test_b16_01_publish_refuses_divergent_remote_master_before_github_mutation(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-01-') as d:
            tmp = Path(d)
            bare = tmp / 'origin.git'
            repo = tmp / 'repo'
            other = tmp / 'other'
            bare.mkdir()
            git_run(bare, 'init', '--bare', '-b', 'master')
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')

            (repo / 'scripts').mkdir()
            for name in ('publish-release.sh', 'release-repo-guard.sh', 'release-manifest.py', 'write-appcast-item.py', 'verify-ed25519.py', 'render-release-notes.cjs'):
                shutil.copy2(ROOT / 'scripts' / name, repo / 'scripts' / name)
            (repo / 'Sources/Markdown').mkdir(parents=True, exist_ok=True)
            (repo / 'Sources/Markdown/Info.plist').write_bytes(plistlib.dumps({
                'SUPublicEDKey': 'PUAXw+hDiVqStwqnTRt+vJyYLM8uxJaMwM1V8Sr0Zgw=',
                'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
            }))
            (repo / '.version').write_text('1.0.1\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.0.1] - 2026-12-23\n\n- Fix B16-01\n', encoding='utf-8')
            (repo / 'appcast.xml').write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '<channel>\n<title>FluxMarkdown</title>\n<language>en</language>\n</channel>\n</rss>\n',
                encoding='utf-8',
            )
            (repo / 'macports').mkdir()
            tar_bytes = b'TAR_BYTES'
            tar_sha256 = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd160 = subprocess.run(
                ['/usr/bin/openssl', 'dgst', '-rmd160'],
                input=tar_bytes, capture_output=True, check=True,
            ).stdout.decode('utf-8').strip().split()[-1]
            (repo / 'macports/Portfile').write_text(
                'github.setup xykong flux-markdown 1.0.1 v\n'
                f'checksums rmd160 {tar_rmd160} sha256 {tar_sha256} size {len(tar_bytes)}\n',
                encoding='utf-8',
            )
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'chore(release): bump version to 1.0.1')
            tag_commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.0.1', tag_commit)
            git_run(repo, 'push', str(bare), 'master', 'refs/tags/v1.0.1')

            # Prepare frozen release artifacts + manifest
            art = repo / 'build/artifacts/v1.0.1'
            art.mkdir(parents=True)
            dmg = art / 'FluxMarkdown.dmg'
            dmg.write_bytes(b'DMG_BYTES')
            tar = repo / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz'
            tar.write_bytes(tar_bytes)
            notes_text = '- Fix B16-01\n'
            (repo / 'release_notes_tmp.md').write_text(notes_text, encoding='utf-8')
            (repo / 'build/artifacts/release-notes-v1.0.1.md').write_text(notes_text, encoding='utf-8')
            (repo / 'build/artifacts/prep-v1.0.1.json').write_text(json.dumps({
                'version': '1.0.1',
                'tag': 'v1.0.1',
                'commit': tag_commit,
                'tag_oid': tag_commit,
                'notes_path': 'build/artifacts/release-notes-v1.0.1.md',
                'notes_sha256': hashlib.sha256(notes_text.encode('utf-8')).hexdigest(),
                'changelog_sha256': hashlib.sha256((repo / 'CHANGELOG.md').read_bytes()).hexdigest(),
            }) + '\n', encoding='utf-8')
            subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=repo, env=clean_git_env(), check=True)

            # Another maintainer pushes an intervening source commit to origin/master!
            git_run(tmp, 'clone', str(bare), str(other))
            git_run(other, 'config', 'user.email', 'other@example.com')
            git_run(other, 'config', 'user.name', 'Other')
            (other / 'README.md').write_text('Intervening source commit\n', encoding='utf-8')
            git_run(other, 'add', 'README.md')
            git_run(other, 'commit', '-m', 'docs: intervening commit on origin/master')
            git_run(other, 'push', 'origin', 'master')

            # Stub gh + git (redirecting origin network ops to local bare repo while preserving canonical origin URL!)
            gh_log = tmp / 'gh.log'
            tools = tmp / 'bin'
            tools.mkdir()
            real_git = shutil.which('git')
            git_stub = tools / 'git'
            git_stub.write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ] || [ "$1" = "push" ] || [ "$1" = "fetch" ]; then\n'
                f'  args=()\n'
                f'  for a in "$@"; do\n'
                f'    if [ "$a" = "origin" ]; then args+=("{bare}"); else args+=("$a"); fi\n'
                f'  done\n'
                f'  exec "{real_git}" "${{args[@]}}"\n'
                f'fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            git_stub.chmod(0o755)
            gh_stub = tools / 'gh'
            gh_stub.write_text(
                f'#!/bin/bash\nprintf "%s\\n" "$*" >> "{gh_log}"\n'
                'if [[ "$*" == *"repos/xykong/flux-markdown"* ]] && [[ "$*" != *"/releases"* ]]; then\n'
                '  if [[ "$*" == *"--jq"* ]] && [[ "$*" == *".full_name"* ]]; then echo "xykong/flux-markdown"; else echo \'{"full_name":"xykong/flux-markdown","permissions":{"push":true}}\'; fi\n'
                '  exit 0\n'
                'fi\n'
                'echo "[]" ; exit 0\n',
                encoding='utf-8',
            )
            gh_stub.chmod(0o755)
            for s in ('verify-release-entitlements.sh', 'generate-appcast.sh', 'update-homebrew-cask.sh'):
                p = repo / 'scripts' / s
                p.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                p.chmod(0o755)

            env = clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin')
            res = subprocess.run(['/bin/bash', 'scripts/publish-release.sh'], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
            self.assertNotEqual(res.returncode, 0, 'B16-01: Must fail closed on diverged origin/master')
            self.assertIn('diverged from local HEAD', res.stderr)
            self.assertIn('--feed-only', res.stderr)
            logged = gh_log.read_text(encoding='utf-8') if gh_log.exists() else ''
            self.assertNotIn('/releases', logged, f'B16-01: Zero GitHub release creation/promotion calls may happen on pre-existing divergence: {logged}')

    # MARK: - B16-02: Both installers stop fallback rollback and keep both bundles intact if rollback TXN write fails

    def test_b16_02_both_installers_preserve_bundles_when_rollback_txn_fails(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-02-') as d:
            tmp = Path(d)
            tools = tmp / 'bin'
            tools.mkdir()
            # Stub lsregister/qlmanage/defaults/pluginkit/open/duti so install reaches placement and fails registration!
            for tool, body in [
                ('qlmanage', 'exit 0'),
                ('duti', 'exit 0'),
                ('open', 'exit 42'),
                ('pluginkit', 'if [[ "$*" == *"-m"* ]]; then printf "+\\tcom.xykong.Markdown.QuickLook(1.0)\\t0000\\t2026-01-01\\t%s/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\\n" "$FLUX_INSTALL_APPDIR"; fi; exit 0'),
                ('defaults', 'if [ "$1" = "export" ]; then out="$3"; body="<?xml version=\\"1.0\\"?><plist version=\\"1.0\\"><dict/></plist>"; if [ "$out" = "-" ]; then printf "%s" "$body"; else printf "%s" "$body" > "$out"; fi; exit 0; fi; if [ "$1" = "domains" ]; then echo "com.apple.preferences.extensions.QuickLook"; exit 0; fi; exit 0'),
                ('lsregister', 'exit 0'),
            ]:
                p = tools / tool
                p.write_text(f'#!/bin/bash\n{body}\n', encoding='utf-8')
                p.chmod(0o755)

            # 1. scripts/install.sh
            apps1 = tmp / 'apps-dev'
            apps1.mkdir()
            make_fake_flux_bundle(apps1 / 'FluxMarkdown.app', '1.0.0', 'OLD_DEV')
            src1 = tmp / 'built-dev/FluxMarkdown.app'
            make_fake_flux_bundle(src1, '2.0.0', 'NEW_DEV')
            env1 = clean_git_env(
                HOME=str(tmp / 'home1'),
                PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                FLUX_INSTALL_APPDIR=str(apps1),
                FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user-1.flock'),
                FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                FLUX_TEST_DISABLE_RENAME_SWAP='1',
                FLUX_TEST_FAIL_ROLLBACK_TXN='1',
            )
            (tmp / 'home1').mkdir()
            r1 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src1)],
                cwd=ROOT, env=env1, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertTrue((apps1 / 'FluxMarkdown.app').is_dir(), f'B16-02 (install.sh): TARGET_APP must stay populated when rollback TXN write fails: {r1.stderr}')
            prev_backups1 = list(apps1.glob('.flux-dev-install.*/previous.app'))
            self.assertEqual(len(prev_backups1), 1, f'B16-02 (install.sh): previous.app backup must survive: {r1.stderr}')
            self.assertEqual((prev_backups1[0] / 'Contents/Resources/marker').read_text(encoding='utf-8'), 'OLD_DEV')
            self.assertIn('previous.app', r1.stderr)

            # 2. scripts/install-flux-markdown.sh
            apps2 = tmp / 'apps-vendor'
            apps2.mkdir()
            make_fake_flux_bundle(apps2 / 'FluxMarkdown.app', '1.0.0', 'OLD_VENDOR')
            src2 = tmp / 'built-vendor/FluxMarkdown.app'
            make_fake_flux_bundle(src2, '2.0.0', 'NEW_VENDOR')
            # Make new vendor app's --repair-quicklook fail so rollback triggers!
            (src2 / 'Contents/MacOS/FluxMarkdown').write_text(
                '#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 42\n',
                encoding='utf-8',
            )
            (src2 / 'Contents/MacOS/FluxMarkdown').chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(src2)], check=True, capture_output=True)
            env2 = clean_git_env(
                HOME=str(tmp / 'home2'),
                PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                FLUX_INSTALL_APPDIR=str(apps2),
                FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user-2.flock'),
                FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                FLUX_TEST_DISABLE_RENAME_SWAP='1',
                FLUX_TEST_FAIL_ROLLBACK_TXN='1',
            )
            (tmp / 'home2').mkdir()
            r2 = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src2), '--appdir', str(apps2)],
                cwd=ROOT, env=env2, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertTrue((apps2 / 'FluxMarkdown.app').is_dir(), f'B16-02 (vendor): target must stay populated when rollback TXN write fails: {r2.stderr}')
            prev_backups2 = list(apps2.glob('.flux-install.*/previous.app'))
            self.assertEqual(len(prev_backups2), 1, f'B16-02 (vendor): previous.app backup must survive: {r2.stderr}')
            self.assertEqual((prev_backups2[0] / 'Contents/Resources/marker').read_text(encoding='utf-8'), 'OLD_VENDOR')
            self.assertIn('previous.app', r2.stderr)

    # MARK: - B16-03: Interrupted fallback rollback restores original Quick Look prefs on restart

    def test_b16_03_interrupted_rollback_reconciles_original_ql_prefs_on_restart(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-03-') as d:
            tmp = Path(d)
            home = tmp / 'home'
            home.mkdir()
            apps = tmp / 'apps'
            apps.mkdir()
            make_fake_flux_bundle(apps / 'FluxMarkdown.app', '1.0.0', 'OLD_APP')
            src = tmp / 'src/FluxMarkdown.app'
            make_fake_flux_bundle(src, '2.0.0', 'NEW_APP')

            # Persistent stateful fake defaults plist simulating user's original Quick Look prefs!
            ql_state = tmp / 'ql-prefs.json'
            ql_state.write_text(json.dumps({'displayOrder': ['com.other.QL'], 'userHasOrdered': False}), encoding='utf-8')
            tools = tmp / 'bin'
            tools.mkdir()
            (tools / 'defaults').write_text(
                f'#!/usr/bin/env python3\n'
                f'import json, plistlib, sys\n'
                f'from pathlib import Path\n'
                f'p = Path({str(ql_state)!r})\n'
                f'data = json.loads(p.read_text())\n'
                f'cmd = sys.argv[1]\n'
                f'if cmd == "export":\n'
                f'    blob = plistlib.dumps(data)\n'
                f'    if sys.argv[3] == "-": sys.stdout.buffer.write(blob)\n'
                f'    else: Path(sys.argv[3]).write_bytes(blob)\n'
                f'    raise SystemExit(0)\n'
                f'if cmd == "domains":\n'
                f'    print("com.apple.preferences.extensions.QuickLook"); raise SystemExit(0)\n'
                f'if cmd == "write":\n'
                f'    key = sys.argv[3]\n'
                f'    if key == "displayOrder": data["displayOrder"] = sys.argv[5:]\n'
                f'    elif key == "userHasOrdered":\n'
                f'        data["userHasOrdered"] = (sys.argv[5].lower() == "true")\n'
                f'        Path({str(tmp / "wrote-priority")!r}).write_text("1")\n'
                f'    p.write_text(json.dumps(data)); raise SystemExit(0)\n'
                f'if cmd == "delete":\n'
                f'    data.pop(sys.argv[3], None); p.write_text(json.dumps(data)); raise SystemExit(0)\n',
                encoding='utf-8',
            )
            (tools / 'defaults').chmod(0o755)
            (tools / 'pluginkit').write_text(
                f'#!/bin/bash\n'
                f'if [[ "$*" == *"-m"* ]]; then\n'
                f'  printf "+\\tcom.xykong.Markdown.QuickLook(1.0)\\t0000\\t2026-01-01\\t{apps}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\\n"\n'
                f'  exit 0\n'
                f'fi\nexit 0\n',
                encoding='utf-8',
            )
            (tools / 'pluginkit').chmod(0o755)
            for t in ('lsregister', 'qlmanage', 'duti'):
                p = tools / t
                p.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
                p.chmod(0o755)
            # Fail open (step 6, AFTER step 5b writes dirty Quick Look prefs!) to trigger rollback + simulated SIGKILL!
            (tools / 'open').write_text('#!/bin/bash\nexit 42\n', encoding='utf-8')
            (tools / 'open').chmod(0o755)

            env1 = clean_git_env(
                HOME=str(home),
                PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                FLUX_INSTALL_APPDIR=str(apps),
                FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                FLUX_LSREGISTER_BIN=str(tools / 'lsregister'),
                FLUX_PLUGINKIT_BIN=str(tools / 'pluginkit'),
                FLUX_DEFAULTS_BIN=str(tools / 'defaults'),
                FLUX_TEST_DISABLE_RENAME_SWAP='1',
                FLUX_TEST_EXIT_AFTER_ROLLBACK_ISOLATE='1',
            )
            r_kill = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                cwd=ROOT, env=env1, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_kill.returncode, 0)
            # After SIGKILL during fallback rollback isolate, TARGET_APP is absent, TXN exists with ql_prefs_pending=true,
            # and Quick Look prefs STILL have dirty FluxMarkdown-first + userHasOrdered=true!
            self.assertFalse((apps / 'FluxMarkdown.app').exists(), f'stderr={r_kill.stderr}')
            txn = json.loads((apps / '.flux-install.txn.json').read_text(encoding='utf-8'))
            self.assertEqual(txn['phase'], 'rollback')
            self.assertTrue(txn['ql_prefs_pending'])
            dirty_prefs = json.loads(ql_state.read_text(encoding='utf-8'))
            self.assertEqual(dirty_prefs['displayOrder'][0], 'com.xykong.Markdown.QuickLook')
            self.assertTrue(dirty_prefs['userHasOrdered'])

            # Now run a second install attempt whose staging fails AFTER reconcile_interrupted_install_txn
            # (e.g., invalid signature on bad_src -> fails codesign --verify during staging)!
            bad_src = tmp / 'bad-src/FluxMarkdown.app'
            make_fake_flux_bundle(bad_src, '3.0.0', 'BAD_SRC')
            # Corrupt signature on bad_src so staging fails codesign AFTER reconcile runs!
            (bad_src / 'Contents/MacOS/FluxMarkdown').write_text('#!/bin/bash\n# tampered\nexit 0\n', encoding='utf-8')

            env2 = dict(env1)
            env2.pop('FLUX_TEST_EXIT_AFTER_ROLLBACK_ISOLATE', None)
            r_rec = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(bad_src)],
                cwd=ROOT, env=env2, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_rec.returncode, 0)
            # Bundle MUST be restored to OLD_APP AND original Quick Look prefs MUST be restored!
            self.assertEqual((apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(encoding='utf-8'), 'OLD_APP')
            restored_prefs = json.loads(ql_state.read_text(encoding='utf-8'))
            self.assertEqual(restored_prefs['displayOrder'], ['com.other.QL'], f'B16-03: displayOrder must be restored: {restored_prefs}')
            self.assertFalse(restored_prefs['userHasOrdered'], f'B16-03: userHasOrdered must be restored: {restored_prefs}')
            self.assertFalse((apps / '.flux-install.txn.json').exists(), 'B16-03: TXN retired once all rollback steps resolve')

    # MARK: - B16-04: release.sh --resume reconciles verified pre-commit bump & Portfile, rejecting human edits

    def test_b16_04_release_resume_reconciles_precommit_bump_and_rejects_human_edit(self):
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        py_start = rel_src.index("<<'PY_RESUME_PRECOMMIT'") + len("<<'PY_RESUME_PRECOMMIT'\n")
        py_end = rel_src.index('\nPY_RESUME_PRECOMMIT', py_start)
        reconcile_py = rel_src[py_start:py_end]

        with tempfile.TemporaryDirectory(prefix='flux-b16-04-') as d:
            repo = Path(d)
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / '.version').write_text('1.0.0\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [Unreleased]\n- Item\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'init')
            base = git_run(repo, 'rev-parse', 'HEAD')

            # Simulate interrupted pre-commit version bump to 1.1.1!
            new_cl = '# Changelog\n\n## [1.1.1] - 2026-12-23\n- Item\n'
            notes = '- Item\n'
            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / 'build/artifacts/release-notes-v1.1.1.md').write_text(notes, encoding='utf-8')
            (repo / 'release_notes_tmp.md').write_text(notes, encoding='utf-8')
            (repo / 'build/artifacts/prep-intent-v1.1.1.json').write_text(json.dumps({
                'version': '1.1.1',
                'tag': 'v1.1.1',
                'base_commit': base,
                'notes_path': 'build/artifacts/release-notes-v1.1.1.md',
                'notes_sha256': hashlib.sha256(notes.encode('utf-8')).hexdigest(),
                'changelog_sha256': hashlib.sha256(new_cl.encode('utf-8')).hexdigest(),
            }), encoding='utf-8')
            (repo / '.version').write_text('1.1.1\n', encoding='utf-8')

            # 1. Human edit to CHANGELOG.md (digest mismatch) MUST be rejected without committing!
            (repo / 'CHANGELOG.md').write_text(new_cl + '\nHUMAN EDIT\n', encoding='utf-8')
            r_human = subprocess.run([sys.executable, '-c', reconcile_py, '.version', 'CHANGELOG.md'], cwd=repo, env=clean_git_env(), capture_output=True, text=True)
            self.assertNotEqual(r_human.returncode, 0)
            self.assertIn('differs from recorded pre-bump intent', r_human.stderr)
            self.assertEqual(git_run(repo, 'rev-parse', 'HEAD'), base)

            # 2. Exact verified pre-commit bump bytes -> reconciles cleanly into path-limited commit!
            (repo / 'CHANGELOG.md').write_text(new_cl, encoding='utf-8')
            r_ok = subprocess.run([sys.executable, '-c', reconcile_py, '.version', 'CHANGELOG.md'], cwd=repo, env=clean_git_env(), capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertNotEqual(git_run(repo, 'rev-parse', 'HEAD'), base)
            self.assertEqual(git_run(repo, 'status', '--porcelain', '--untracked-files=no'), '')

    # MARK: - B16-05: Remote release build enforces monotonic local deadline & rejoins without redispatch

    def test_b16_05_remote_build_times_out_and_rejoins_without_redispatch(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-05-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            repo.mkdir()
            git_run(repo, 'init', '-b', 'master')
            git_run(repo, 'config', 'user.email', 'test@example.com')
            git_run(repo, 'config', 'user.name', 'Test')
            git_run(repo, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
            (repo / 'scripts').mkdir()
            shutil.copy2(ROOT / 'scripts/build-release-remotely.sh', repo / 'scripts/build-release-remotely.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'scripts/verify-release-entitlements.sh').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (repo / 'scripts/verify-release-entitlements.sh').chmod(0o755)
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            git_run(repo, 'add', '.')
            git_run(repo, 'commit', '-m', 'release 1.2.3')
            commit = git_run(repo, 'rev-parse', 'HEAD')
            git_run(repo, 'tag', 'v1.2.3', commit)

            # Build a fake FluxMarkdown.app.zip artifact for download step!
            stage_app = tmp / 'stage-app/FluxMarkdown.app'
            make_fake_flux_bundle(stage_app, '1.2.3', 'REMOTE_APP')
            art_zip = tmp / 'FluxMarkdown.app.zip'
            subprocess.run(['ditto', '-c', '-k', '--keepParent', str(stage_app), str(art_zip)], check=True)
            art_sha = hashlib.sha256(art_zip.read_bytes()).hexdigest()

            dispatch_log = tmp / 'dispatch.log'
            watch_pid_file = tmp / 'watch.pid'
            mode_file = tmp / 'mode'
            mode_file.write_text('hang', encoding='utf-8')

            tools = tmp / 'bin'
            tools.mkdir()
            (tools / 'gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ]; then\n'
                f'  if [[ "$*" == *"/artifacts"* ]]; then echo \'{{"total_count":1,"artifacts":[{{"id":1001,"name":"release-app","expired":false}}]}}\'; exit 0; fi\n'
                f'  if [[ "$*" == *"--jq"* ]] && [[ "$*" == *".full_name"* ]]; then echo "xykong/flux-markdown"; else echo \'{{"full_name":"xykong/flux-markdown","permissions":{{"push":true}}}}\'; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "workflow" ] && [ "$2" = "run" ]; then\n'
                f'  echo "DISPATCH" >> "{dispatch_log}"\n'
                f'  echo "https://github.com/xykong/flux-markdown/actions/runs/987654"\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "run" ] && [ "$2" = "watch" ]; then\n'
                f'  echo $$ > "{watch_pid_file}"\n'
                f'  if [ "$(cat "{mode_file}")" = "hang" ]; then exec /bin/sleep 30; fi\n'
                f'  exit 0\n'
                f'fi\n'
                f'if [ "$1" = "run" ] && [ "$2" = "view" ]; then\n'
                f'  if [[ "$*" == *"--jq"* ]]; then echo "{commit}"; exit 0; fi\n'
                f'  if [ "$(cat "{mode_file}")" = "done" ]; then\n'
                f'    echo \'{{"databaseId":987654,"status":"completed","conclusion":"success","headSha":"{commit}","url":"https://github.com/xykong/flux-markdown/actions/runs/987654"}}\'\n'
                f'  else\n'
                f'    echo \'{{"databaseId":987654,"status":"queued","conclusion":"","headSha":"{commit}","url":"https://github.com/xykong/flux-markdown/actions/runs/987654"}}\'\n'
                f'  fi\n'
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

            env = clean_git_env(
                PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin',
                RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='1.0',
            )
            t0 = time.monotonic()
            r1 = subprocess.run(
                ['/bin/bash', 'scripts/build-release-remotely.sh', 'refs/tags/v1.2.3', commit],
                cwd=repo, env=env, capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r1.returncode, 124, r1.stderr)
            self.assertLess(elapsed, 6.0, 'B16-05: Remote build watch must honor local deadline')
            self.assertTrue((repo / 'build/artifacts/remote-build-run-v1.2.3.json').is_file())
            # Waiter process must be reaped!
            wpid = int(watch_pid_file.read_text(encoding='utf-8').strip())
            with self.assertRaises(ProcessLookupError):
                os.kill(wpid, 0)

            # Re-run after remote build completes -> MUST rejoin run 987654 with ZERO redispatch!
            mode_file.write_text('done', encoding='utf-8')
            env2 = dict(env, RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS='15')
            r2 = subprocess.run(
                ['/bin/bash', 'scripts/build-release-remotely.sh', 'refs/tags/v1.2.3', commit],
                cwd=repo, env=env2, capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn('FluxMarkdown.app', r2.stdout)
            dispatches = dispatch_log.read_text(encoding='utf-8').splitlines()
            self.assertEqual(len(dispatches), 1, f'B16-05: Resume must rejoin saved run without redispatching: {dispatches}')

    # MARK: - B16-06: Hanging hdiutil info and hanging hdiutil detach are bounded and reaped

    def test_b16_06_dmg_detach_bounds_hanging_info_and_hanging_detach(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-06-') as d:
            tmp = Path(d)
            mp = tmp / 'mnt'
            mp.mkdir()
            img = tmp / 'staged.dmg'
            img.write_bytes(b'DMG')

            # 1. Hanging `hdiutil info` -> returns non-zero promptly with state=unknown and reaps stub!
            tools1 = tmp / 'bin-info'
            tools1.mkdir()
            info_pid = tmp / 'info.pid'
            (tools1 / 'hdiutil').write_text(f'#!/bin/bash\necho $$ > "{info_pid}"\nexec /bin/sleep 30\n', encoding='utf-8')
            (tools1 / 'hdiutil').chmod(0o755)
            t0 = time.monotonic()
            r1 = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; detach_dmg_mount_verified "{mp}" "{img}"'],
                env=clean_git_env(PATH=f'{tools1}:/usr/bin:/bin:/usr/sbin:/sbin', FLUX_HDIUTIL_CMD_TIMEOUT='0.4', FLUX_DMG_DETACH_BUDGET='1.2'),
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertLess(time.monotonic() - t0, 4.0)
            self.assertIn('state=unknown', r1.stderr)
            self.assertTrue(img.is_file(), 'Backing image must be preserved on unknown state')
            with self.assertRaises(ProcessLookupError):
                os.kill(int(info_pid.read_text().strip()), 0)

            # 2. Hanging `hdiutil detach` -> returns non-zero within budget and reaps stub!
            tools2 = tmp / 'bin-detach'
            tools2.mkdir()
            det_pid = tmp / 'det.pid'
            plist_out = (
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<plist version="1.0"><dict><key>images</key><array><dict>'
                f'<key>image-path</key><string>{img}</string>'
                '<key>system-entities</key><array><dict>'
                f'<key>dev-entry</key><string>/dev/disk99</string><key>mount-point</key><string>{mp}</string>'
                '</dict></array></dict></array></dict></plist>'
            )
            (tools2 / 'hdiutil').write_text(
                f'#!/bin/bash\nif [ "$1" = "info" ]; then printf \'%s\\n\' \'{plist_out}\'; exit 0; fi\n'
                f'echo $$ > "{det_pid}"\nexec /bin/sleep 30\n',
                encoding='utf-8',
            )
            (tools2 / 'hdiutil').chmod(0o755)
            t1 = time.monotonic()
            r2 = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; detach_dmg_mount_verified "{mp}" "{img}"'],
                env=clean_git_env(PATH=f'{tools2}:/usr/bin:/bin:/usr/sbin:/sbin', FLUX_HDIUTIL_CMD_TIMEOUT='0.3', FLUX_DMG_DETACH_BUDGET='1.2'),
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertLess(time.monotonic() - t1, 5.0)
            self.assertIn('timed out', r2.stderr)
            self.assertTrue(img.is_file())
            with self.assertRaises(ProcessLookupError):
                os.kill(int(det_pid.read_text().strip()), 0)

    # MARK: - B16-07: Official Homebrew submission uses REST pulls endpoint with head=owner:branch & pagination

    def test_b16_07_homebrew_submission_rest_pulls_rejects_foreign_owner_and_handles_advanced_upstream(self):
        submit_src = (ROOT / 'scripts/submit-to-homebrew.sh').read_text(encoding='utf-8')
        self.assertNotIn('gh pr list', submit_src, 'B16-07: submit-to-homebrew.sh must not use unsupported gh pr list --head owner:branch')
        block = submit_src[submit_src.index('BRANCH="add-flux-markdown-'):submit_src.index('KEEP_WORK_ON_EXIT=1')]

        with tempfile.TemporaryDirectory(prefix='flux-b16-07-') as d:
            tmp = Path(d)
            hc = tmp / 'hc'
            hc.mkdir()
            git_run(hc, 'init', '-b', 'master')
            git_run(hc, 'config', 'user.email', 'test@example.com')
            git_run(hc, 'config', 'user.name', 'Test')
            (hc / 'Casks/f').mkdir(parents=True)
            (hc / 'Casks/f/flux-markdown.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\nend\n', encoding='utf-8')
            git_run(hc, 'add', '.')
            git_run(hc, 'commit', '-m', 'base')
            base_oid = git_run(hc, 'rev-parse', 'HEAD')

            cask_bytes = b'cask "flux-markdown" do\n  version "1.2.3"\nend\n'
            frozen = tmp / 'frozen.rb'
            frozen.write_bytes(cask_bytes)
            git_run(hc, 'checkout', '-b', 'add-flux-markdown-1.2.3', base_oid)
            (hc / 'Casks/f/flux-markdown.rb').write_bytes(cask_bytes)
            git_run(hc, 'add', '.')
            git_run(hc, 'commit', '-m', 'flux-markdown 1.2.3')
            pr_oid = git_run(hc, 'rev-parse', 'HEAD')

            # Advance upstream/master past base_oid so fork branch base is older than upstream!
            git_run(hc, 'checkout', 'master')
            (hc / 'OTHER.txt').write_text('upstream moved\n', encoding='utf-8')
            git_run(hc, 'add', 'OTHER.txt')
            git_run(hc, 'commit', '-m', 'upstream advance')
            upstream_oid = git_run(hc, 'rev-parse', 'HEAD')
            git_run(hc, 'update-ref', 'refs/remotes/upstream/master', upstream_oid)

            def run_check(payload_obj: object) -> subprocess.CompletedProcess:
                tools = tmp / f'bin-{abs(hash(json.dumps(payload_obj, sort_keys=True))) % 100000}'
                tools.mkdir(exist_ok=True)
                out_f = tools / 'resp.json'
                out_f.write_text(json.dumps(payload_obj), encoding='utf-8')
                (tools / 'gh').write_text(
                    f'#!/bin/bash\n'
                    f'if [ "$1" = "pr" ] && [ "$2" = "view" ]; then\n'
                    f'  python3 - "{out_f}" <<\'PY_VIEW\'\n'
                    f'import json, pathlib, sys\n'
                    f'pages = json.loads(pathlib.Path(sys.argv[1]).read_text())\n'
                    f'prs = [p for page in pages for p in (page if isinstance(page, list) else [page]) if isinstance(p, dict)]\n'
                    f'pr = prs[0]\n'
                    f'print(json.dumps({{\n'
                    f'  "number": pr["number"],\n'
                    f'  "url": pr.get("html_url") or pr.get("url"),\n'
                    f'  "state": "OPEN",\n'
                    f'  "baseRefName": (pr.get("base") or {{}}).get("ref") or pr.get("baseRefName"),\n'
                    f'  "headRefName": (pr.get("head") or {{}}).get("ref") or pr.get("headRefName"),\n'
                    f'  "headRefOid": (pr.get("head") or {{}}).get("sha") or pr.get("headRefOid"),\n'
                    f'  "headRepositoryOwner": {{"login": ((pr.get("head") or {{}}).get("user") or {{}}).get("login") or ""}},\n'
                    f'}}))\n'
                    f'PY_VIEW\n'
                    f'  exit 0\n'
                    f'fi\n'
                    f'[ "$1" = "api" ] || {{ echo "expected gh api" >&2; exit 2; }}\n'
                    f'[[ " $* " == *"--paginate"* ]] && [[ " $* " == *"--slurp"* ]] || {{ echo "missing paginate/slurp" >&2; exit 2; }}\n'
                    f'[[ " $* " == *"repos/Homebrew/homebrew-cask/pulls?state=open&head=xykong%3Aadd-flux-markdown-1.2.3&per_page=100"* ]] || {{ echo "bad query: $*" >&2; exit 2; }}\n'
                    f'cat "{out_f}"\n',
                    encoding='utf-8',
                )
                (tools / 'gh').chmod(0o755)
                work = tmp / f'work-{abs(hash(json.dumps(payload_obj, sort_keys=True))) % 100000}'
                work.mkdir(exist_ok=True)
                harness = (
                    f'#!/bin/bash\nset -euo pipefail\n'
                    f'CASK_VERSION="1.2.3"\nGITHUB_USER="xykong"\nWORK_DIR="{work}"\nFROZEN_CASK="{frozen}"\n'
                    f'cd "{hc}"\n{block}\necho "NEW_PR"\n'
                )
                return subprocess.run(
                    ['/bin/bash', '-c', harness],
                    env=clean_git_env(PATH=f'{tools}:/usr/bin:/bin:/usr/sbin:/sbin'),
                    capture_output=True, text=True, timeout=15,
                )

            # 1. Paginated matching PR with advanced upstream/master -> exits 0 recognizing existing PR!
            r_ok = run_check([[], [{
                'html_url': 'https://github.com/Homebrew/homebrew-cask/pull/4242',
                'number': 4242,
                'base': {'ref': 'master'},
                'head': {'ref': 'add-flux-markdown-1.2.3', 'sha': pr_oid, 'user': {'login': 'xykong'}},
            }]])
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertIn('already exists and matches frozen cask', r_ok.stdout)
            self.assertNotIn('NEW_PR', r_ok.stdout)

            # 2. Same-named branch owned by a different user -> MUST fail closed!
            r_other = run_check([[{
                'html_url': 'https://github.com/Homebrew/homebrew-cask/pull/4243',
                'number': 4243,
                'base': {'ref': 'master'},
                'head': {'ref': 'add-flux-markdown-1.2.3', 'sha': pr_oid, 'user': {'login': 'otheruser'}},
            }]])
            self.assertNotEqual(r_other.returncode, 0)
            self.assertIn('owner mismatch', r_other.stderr)

    # MARK: - B16-08: Appcast replacement normalizes whitespace-padded shortVersionString cleanly

    def test_b16_08_appcast_replacement_normalizes_padded_short_version(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-08-') as d:
            tmp = Path(d)
            appcast = tmp / 'appcast.xml'
            appcast.write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '    <channel>\n'
                '        <title>FluxMarkdown</title>\n'
                '        <language>en</language>\n'
                '        <item>\n'
                '            <title>Version 1.2.3</title>\n'
                '            <link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>\n'
                '            <sparkle:version>3</sparkle:version>\n'
                '            <sparkle:shortVersionString>\n'
                '                1.2.3\n'
                '            </sparkle:shortVersionString>\n'
                '            <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                '            <pubDate>Mon, 08 Nov 2026 00:00:00 +0000</pubDate>\n'
                '            <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" sparkle:edSignature="old" length="9" type="application/octet-stream" />\n'
                '            <description><![CDATA[<p>old</p>]]></description>\n'
                '        </item>\n'
                '    </channel>\n'
                '</rss>\n',
                encoding='utf-8',
            )
            new_item = (
                '        <item>\n'
                '            <title>Version 1.2.3</title>\n'
                '            <link>https://github.com/xykong/flux-markdown/releases/tag/v1.2.3</link>\n'
                '            <sparkle:version>3</sparkle:version>\n'
                '            <sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>\n'
                '            <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                '            <pubDate>Mon, 08 Nov 2026 00:00:00 +0000</pubDate>\n'
                '            <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.2.3/FluxMarkdown.dmg" sparkle:edSignature="new" length="9" type="application/octet-stream" />\n'
                '            <description><![CDATA[<p>fixed</p>]]></description>\n'
                '        </item>\n'
            )
            clean_env = {
                k: v for k, v in os.environ.items()
                if k != 'APPCAST_DIGEST_OUT' and not k.startswith('FLUX_TEST_APPCAST_')
            }
            r1 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(appcast), '1.2.3'],
                input=new_item, env=clean_env, text=True, capture_output=True, timeout=10,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            out1 = appcast.read_text(encoding='utf-8')
            self.assertEqual(out1.count('<item>'), 1, f'B16-08: Must replace padded item rather than keeping duplicates:\n{out1}')
            self.assertIn('<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>', out1)
            # Second run is strictly idempotent!
            r2 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(appcast), '1.2.3'],
                input=new_item, env=clean_env, text=True, capture_output=True, timeout=10,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(appcast.read_text(encoding='utf-8').count('<item>'), 1)

    # MARK: - B16-09: Published release body verification preserves original frozen leading screenshot

    def test_b16_09_published_release_notes_detects_missing_or_replaced_frozen_screenshot(self):
        script = (
            f'const m = require({str(ROOT / "scripts/render-release-notes.cjs")!r});\n'
            'const frozen = "![Feature](https://example.com/feature.png)\\n\\n### Added\\n- Fast search\\n";\n'
            'const withHeader = "![Celebration](https://example.com/v1.webp)\\n\\n" + frozen;\n'
            'const omitted = "### Added\\n- Fast search\\n";\n'
            'const replaced = "![Celebration](https://example.com/v1.webp)\\n\\n### Added\\n- Fast search\\n";\n'
            'm.verifyPublishedReleaseBody(withHeader, frozen, "1.2.3");\n'
            'let err1 = false; try { m.verifyPublishedReleaseBody(omitted, frozen, "1.2.3"); } catch { err1 = true; }\n'
            'let err2 = false; try { m.verifyPublishedReleaseBody(replaced, frozen, "1.2.3"); } catch { err2 = true; }\n'
            'if (!err1 || !err2) { console.error({err1, err2}); process.exit(1); }\n'
            'console.log("OK_B16_09");\n'
        )
        r = subprocess.run(['node', '-e', script], capture_output=True, text=True, timeout=10)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('OK_B16_09', r.stdout)

    # MARK: - B16-10, B16-11, B16-22: Feishu upstream watch idle-refresh, isolated test_connection, and headings

    def test_b16_10_11_22_feishu_upstream_watch_behaviors(self):
        script = f"""
const assert = require('assert');
const watch = require({str(ROOT / 'scripts/feishu-upstream-watch.cjs')!r});

(async () => {{
  const baseIssue = {{
    title: 'Parameter Foundry #5412',
    state: 'open',
    state_reason: null,
    labels: [{{ name: 'triage' }}],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  }};
  const t0 = Date.parse('2026-01-01T00:00:00Z');
  const day = 24 * 60 * 60 * 1000;

  // 1. B16-10: Quiet period past 45d triggers idle-refresh renewing generation without notifying; later comment delivers once!
  const state = {{ version: 1, generation: 5, metadata: JSON.stringify([baseIssue.title, 'open', null, ['triage']]), comments: {{}} }};
  let savedCount = 0;
  const authGen = {{
    known: true, maxGeneration: 5, expiredMaxGeneration: 0, activeCount: 1, expiredCount: 0,
    latestArtifact: 'upstream-5412-gen-5-committed-1-1',
    latestCreatedAt: new Date(t0).toISOString(),
    latestExpiresAt: new Date(t0 + 90 * day).toISOString(),
  }};
  const rQuiet = watch.prepareNextDelivery(state, baseIssue, [], () => {{ savedCount += 1; }}, {{
    allowBaselineInit: false,
    authoritativeGeneration: authGen,
    nowMs: t0 + 50 * day,
  }});
  assert.strictEqual(rQuiet.status, 'idle-refresh');
  assert.strictEqual(rQuiet.hasPending, false);
  assert.strictEqual(rQuiet.generation, 6);
  assert.strictEqual(savedCount, 1);

  // Renewed artifact at day 50 stays valid through day 100 -> new unseen comment delivers once!
  const authRenewed = {{
    ...authGen, maxGeneration: 6,
    latestCreatedAt: new Date(t0 + 50 * day).toISOString(),
    latestExpiresAt: new Date(t0 + 140 * day).toISOString(),
  }};
  const rComment = watch.prepareNextDelivery(state, baseIssue, [{{
    id: 9001, updated_at: '2026-04-11T00:00:00Z', user: {{ login: 'alice' }},
    body: 'New comment after quiet period', html_url: baseIssue.html_url + '#issuecomment-9001',
  }}], () => {{}}, {{ allowBaselineInit: false, authoritativeGeneration: authRenewed, nowMs: t0 + 100 * day }});
  assert.strictEqual(rComment.status, 'pending-prepared');
  assert.strictEqual(rComment.hasPending, true);

  // 2. B16-11: test_connection=true sends ONLY 1 test even with unseen comment + unresolved pending, leaving state untouched!
  const sentMessages = [];
  const untouchedState = {{
    version: 1, generation: 9,
    metadata: state.metadata,
    comments: {{}},
    pending: {{ eventKind: 'comment_created', url: 'https://example.com/c1', text: 'stale', nextState: {{ commentId: '1', updatedAt: '2026-01-01T00:00:00Z' }} }},
  }};
  let writesDuringTest = 0;
  const outputs = {{}};
  const resTest = await watch.runPrepare({{
    github: {{
      rest: {{ issues: {{ get: async () => ({{ data: baseIssue }}), listComments: async () => [] }}, actions: {{ listArtifactsForRepo: async () => ({{ data: {{ artifacts: [] }} }}) }} }},
      paginate: async () => [{{ id: 9002, updated_at: '2026-04-12T00:00:00Z', user: {{ login: 'bob' }}, body: 'Unseen', html_url: baseIssue.html_url + '#c2' }}],
    }},
    context: {{ repo: {{ owner: 'xykong', repo: 'flux-markdown' }}, payload: {{ inputs: {{ test_connection: 'true' }} }} }},
    core: {{ setOutput: (k, v) => {{ outputs[k] = v; }}, info: () => {{}} }},
    stateStore: {{ read: () => untouchedState, write: () => {{ writesDuringTest += 1; }} }},
    sendImpl: async (payload) => {{ sentMessages.push(payload); }},
  }});
  assert.strictEqual(resTest.status, 'connection-test-only');
  assert.strictEqual(resTest.hasPending, false);
  assert.strictEqual(outputs.has_pending, 'false');
  assert.strictEqual(outputs.state_status, 'connection-test-only');
  assert.strictEqual(sentMessages.length, 1);
  assert.strictEqual(writesDuringTest, 0);
  assert.strictEqual(untouchedState.generation, 9);

  // Combining test_connection with initialize_baseline must throw BEFORE sending!
  let threwConflict = false;
  try {{
    await watch.runPrepare({{
      github: {{ rest: {{ issues: {{ get: async () => ({{ data: baseIssue }}) }} }} }},
      context: {{ repo: {{ owner: 'xykong', repo: 'flux-markdown' }}, payload: {{ inputs: {{ test_connection: 'true', initialize_baseline: 'true' }} }} }},
      core: {{ setOutput: () => {{}}, info: () => {{}} }},
      sendImpl: async () => {{ throw new Error('Must not send on conflicting options'); }},
    }});
  }} catch {{ threwConflict = true; }}
  assert.strictEqual(threwConflict, true);

  // 3. B16-22: Closed-to-closed label edit => 'edited'; closed-to-open => 'reopened'!
  const closedState = {{
    version: 1, generation: 1,
    metadata: JSON.stringify([baseIssue.title, 'closed', 'completed', ['triage']]),
    comments: {{}},
  }};
  const closedLabelEdit = {{ ...baseIssue, state: 'closed', state_reason: 'completed', labels: [{{ name: 'done' }}] }};
  watch.prepareNextDelivery(closedState, closedLabelEdit, [], () => {{}});
  assert.strictEqual(closedState.pending.action, 'edited');
  const msgEdit = watch.buildUpstreamMessage(closedState.pending.text, closedState.pending, baseIssue.title);
  assert.ok(JSON.stringify(msgEdit).includes('已修改') && !JSON.stringify(msgEdit).includes('已关闭'));

  const reopenState = {{
    version: 1, generation: 2,
    metadata: JSON.stringify([baseIssue.title, 'closed', 'completed', ['done']]),
    comments: {{}},
  }};
  const reopenedIssue = {{ ...baseIssue, state: 'open', state_reason: 'reopened', labels: [{{ name: 'done' }}] }};
  watch.prepareNextDelivery(reopenState, reopenedIssue, [], () => {{}});
  assert.strictEqual(reopenState.pending.action, 'reopened');
  const msgReopen = watch.buildUpstreamMessage(reopenState.pending.text, reopenState.pending, baseIssue.title);
  assert.ok(JSON.stringify(msgReopen).includes('重新打开'));

  console.log('OK_FEISHU_B16');
}})().catch((e) => {{ console.error(e); process.exit(1); }});
"""
        r = subprocess.run(['node', '-e', script], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn('OK_FEISHU_B16', r.stdout)

    # MARK: - B16-12 & B16-13: Capture supervisor reaps child when first ps fails; failed launchctl excluded

    def test_b16_12_and_b16_13_diagnostic_supervisor_and_failed_launchctl(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-12-13-') as d:
            tmp = Path(d)
            fail_ps = tmp / 'fail-ps'
            fail_ps.write_text('#!/bin/bash\nexit 1\n', encoding='utf-8')
            fail_ps.chmod(0o755)

            # 1a. B16-12 in diagnose-update.sh: ps fails from millisecond 0 -> child MUST still be reaped at deadline!
            u_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
            u_cap = u_src[u_src.index('active_capture_pid='):u_src.index('capture_stdout_only()')]
            u_pid_file = tmp / 'u12.pid'
            t0 = time.monotonic()
            r_u = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/u-raw"; safe="{tmp}/u-safe"; mkdir -p "$raw" "$safe"; start=$SECONDS\n'
                    f'export FLUX_PS_BIN="{fail_ps}"\n'
                    f'{u_cap}\n'
                    f'CAPTURE_BUDGET_SEC=0.5 capture slow /bin/bash -c \'echo $$ > "{u_pid_file}"; exec /bin/sleep 30\'; rc=$?\n'
                    f'exit $rc\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_u.returncode, 124, r_u.stderr)
            self.assertLess(time.monotonic() - t0, 4.0)
            self.assertTrue(u_pid_file.is_file())
            with self.assertRaises(ProcessLookupError, msg='B16-12: diagnose-update.sh supervisor must reap child even when initial ps failed'):
                os.kill(int(u_pid_file.read_text().strip()), 0)

            # 1b. B16-12 in diagnose-quicklook-session.sh: ps fails from millisecond 0 -> child MUST still be reaped!
            q_src = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')
            q_cap = q_src[q_src.index('capture_pid='):q_src.index('verify_shareable_zip()')]
            q_pid_file = tmp / 'q12.pid'
            t1 = time.monotonic()
            r_q = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/q-raw"; safe="{tmp}/q-safe"; mkdir -p "$raw" "$safe"\n'
                    f'export FLUX_PS_BIN="{fail_ps}"; finish(){{ :; }}\n'
                    f'{q_cap}\n'
                    f'capture slow 1 /bin/bash -c \'echo $$ > "{q_pid_file}"; exec /bin/sleep 30\'; rc=$?\n'
                    f'exit $rc\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_q.returncode, 124, r_q.stderr)
            self.assertLess(time.monotonic() - t1, 5.0)
            self.assertTrue(q_pid_file.is_file())
            with self.assertRaises(ProcessLookupError, msg='B16-12: diagnose-quicklook-session.sh supervisor must reap child even when initial ps failed'):
                os.kill(int(q_pid_file.read_text().strip()), 0)

            # 2. B16-13: Failing launchctl print emitting valid prefix MUST NOT supply job state or PID!
            u_helpers = u_src[u_src.index('PS_BIN='):u_src.index('metadata() {')]
            job_loop = u_src[u_src.index('  for domain in gui user;'):u_src.index('  printf \'sample=%s elapsed=%s')]
            bad_lctl = tmp / 'bad-launchctl'
            bad_lctl.write_text('#!/bin/bash\nprintf "state = running\\npid = 987654\\nlast exit code = 0\\n"\nexit 1\n', encoding='utf-8')
            bad_lctl.chmod(0o755)
            r_lctl = subprocess.run(
                ['/bin/bash', '-c', (
                    f'set -u; raw="{tmp}/l-raw"; safe="{tmp}/l-safe"; mkdir -p "$raw" "$safe"; start=$SECONDS\n'
                    f'sample=1; uid=501; budget_exhausted=0; remaining_budget_sec(){{ echo 2; return 0; }}\n'
                    f'export FLUX_LAUNCHCTL_BIN="{bad_lctl}"\n'
                    f'{u_helpers}\n'
                    f'{job_loop}\n'
                )],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_lctl.returncode, 0, r_lctl.stderr)
            jobs_txt = (tmp / 'l-safe/jobs.txt').read_text(encoding='utf-8')
            self.assertIn('launchctlFailed=true exit=1', jobs_txt)
            self.assertNotIn('987654', jobs_txt)
            self.assertNotIn('state=running', jobs_txt)
            pids_txt = (tmp / 'l-raw/pids.txt').read_text(encoding='utf-8') if (tmp / 'l-raw/pids.txt').exists() else ''
            self.assertNotIn('987654', pids_txt)

    # MARK: - B16-15: Issue 64 memory monitor reaps BOTH probe wrapper AND background child helper

    def test_b16_15_memory_monitor_reaps_probe_wrapper_and_child_helper(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-15-') as d:
            tmp = Path(d)
            wrap_pid = tmp / 'wrap.pid'
            child_pid = tmp / 'child.pid'
            probe = tmp / 'probe-wrapper.sh'
            probe.write_text(
                f'#!/bin/bash\n'
                f'echo $$ > "{wrap_pid}"\n'
                f'/bin/sleep 60 &\n'
                f'echo $! > "{child_pid}"\n'
                f'wait\n',
                encoding='utf-8',
            )
            probe.chmod(0o755)
            out_dir = tmp / 'mem-out'
            bundle = tmp / 'dist'
            bundle.mkdir()
            workload = tmp / 'workload.js'
            workload.write_text('', encoding='utf-8')

            proc = subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'),
                 str(probe), str(out_dir), str(bundle), str(workload)],
                env=clean_git_env(FLUX_MONITOR_MAX_SECONDS='30', FLUX_MONITOR_GRACE_SECONDS='5'),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            dl = time.monotonic() + 8.0
            while time.monotonic() < dl and not (wrap_pid.exists() and child_pid.exists()):
                time.sleep(0.05)
            self.assertTrue(wrap_pid.exists() and child_pid.exists(), 'Wrapper and child PIDs must start')
            w_p = int(wrap_pid.read_text().strip())
            c_p = int(child_pid.read_text().strip())

            proc.send_signal(signal.SIGTERM)
            proc.communicate(timeout=15)
            for label, pid in (('wrapper', w_p), ('child helper', c_p)):
                with self.assertRaises(ProcessLookupError, msg=f'B16-15: {label} PID {pid} must be reaped by monitor-memory.py'):
                    os.kill(pid, 0)

    # MARK: - B16-16: Early failure rebuilding Issue 64 review packet invalidates previous approval

    def test_b16_16_review_packet_early_failure_invalidates_prior_approval(self):
        spec = importlib.util.spec_from_file_location('pkt16', ROOT / 'scripts/issue64/build-review-packet.py')
        pkt = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pkt)

        with tempfile.TemporaryDirectory(prefix='flux-b16-16-') as d:
            root = Path(d)
            (root / 'docs/research/issue64').mkdir(parents=True)
            (root / 'output/pdf/issue64-review').mkdir(parents=True)
            cases = [{'id': f'M{i:02d}', 'tex': f'$x_{i}$'} for i in range(1, 14)]
            (root / 'docs/research/issue64/math-cases.json').write_text(json.dumps(cases), encoding='utf-8')
            (root / 'output/pdf/issue64-independent-reference.pdf').write_bytes(b'%PDF-1.4\nREF')
            (root / 'output/pdf/issue64-review/numbering-contracts.pdf').write_bytes(b'%PDF-1.4\nNUM')
            cand_a = b'%PDF-1.4\nCAND_A'
            cand_a_sha = hashlib.sha256(cand_a).hexdigest()
            (root / 'output/pdf/issue64-review/candidate.pdf').write_bytes(cand_a)
            ev_a = {
                'candidatePDFSha256': cand_a_sha,
                'structure': {'pdfSha256': cand_a_sha, 'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
                'executableSha256': 'a' * 64,
                'candidateCommit': 'b' * 40,
                'candidateProvenance': 'verified-build-record:build.json',
                'runnerCommit': 'c' * 40,
                'signatureVerified': True,
                'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
                'recoveryExport': {'pdfSha256': 'd' * 64, 'structure': {'pdfSha256': 'd' * 64, 'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]}},
                'assetClosure': {'ok': True},
            }
            (root / 'output/pdf/issue64-review/app-export-evidence.json').write_text(json.dumps(ev_a), encoding='utf-8')
            fake_fitz = root / 'fake_fitz'
            fake_fitz.mkdir()
            (fake_fitz / 'fitz.py').write_text(
                'class Matrix:\n def __init__(self, a, b): pass\n'
                'class Rect:\n def __init__(self, box): pass\n'
                'class _Pix:\n def __init__(self, p): self._p = p\n def tobytes(self, f): return b"PNG:" + self._p\n'
                'class _Page:\n def __init__(self, p): self._p = p\n def get_pixmap(self, matrix=None, clip=None, alpha=False): return _Pix(self._p)\n'
                'class _Doc:\n def __init__(self, p): self._p = p\n def __getitem__(self, i): return _Page(self._p)\n'
                'def open(stream=b"", filetype="pdf"): return _Doc(stream)\n',
                encoding='utf-8',
            )
            env = clean_git_env(PYTHONPATH=str(fake_fitz))
            driver = (
                f'import importlib.util, pathlib; '
                f's = importlib.util.spec_from_file_location("p", {str(ROOT / "scripts/issue64/build-review-packet.py")!r}); '
                f'm = importlib.util.module_from_spec(s); s.loader.exec_module(m); '
                f'm.build_review_packet(pathlib.Path({str(root)!r}))'
            )
            subprocess.run([sys.executable, '-c', driver], env=env, check=True)
            page_sha = hashlib.sha256((root / 'output/pdf/issue64-review/index.html').read_bytes()).hexdigest()
            m0 = json.loads((root / 'output/pdf/issue64-review/manifest.json').read_text())
            (root / 'output/pdf/issue64-review/human-review.json').write_text(json.dumps({
                'reviewedPageSha256': page_sha,
                'reviewedBuildBindingSha256': m0['expectedBuildBindingSha256'],
                'approved': True, 'decision': 'approved',
                'scope': 'M01-M13', 'reviewer': 'tester', 'reviewedAt': '2026-12-23T00:00:00Z',
            }), encoding='utf-8')
            subprocess.run([sys.executable, '-c', driver], env=env, check=True)
            m_ok = json.loads((root / 'output/pdf/issue64-review/manifest.json').read_text())
            self.assertTrue(m_ok['reviewerSignOff'])
            self.assertEqual(m_ok['reviewStatus'], 'approved')

            # Replace candidate.pdf with B without updating evidence -> build aborts AND invalidates prior approval!
            (root / 'output/pdf/issue64-review/candidate.pdf').write_bytes(b'%PDF-1.4\nCAND_B_MISMATCH')
            r_fail = subprocess.run([sys.executable, '-c', driver], env=env, capture_output=True, text=True)
            self.assertNotEqual(r_fail.returncode, 0)
            m_after = json.loads((root / 'output/pdf/issue64-review/manifest.json').read_text())
            self.assertFalse(m_after['reviewerSignOff'], 'B16-16: Early abort must invalidate prior reviewerSignOff')
            self.assertEqual(m_after['reviewStatus'], 'failed')

    # MARK: - B16-18: inspect-product-pdf.swift verifies M10 annotation covers (1) and destination lands at M09 (rejecting M11 & margins)

    def test_b16_18_inspect_product_pdf_rejects_m11_and_margin_destinations(self):
        with tempfile.TemporaryDirectory(prefix='flux-b16-18-') as d:
            tmp = Path(d)
            inspector_bin = tmp / 'inspect-product-pdf'
            subprocess.run(['swiftc', str(ROOT / 'scripts/issue64/inspect-product-pdf.swift'), '-o', str(inspector_bin)], check=True, timeout=60)

            # Generate synthetic 2-page PDFs with PDFKit (valid M09 target vs M11 target vs margin target)!
            gen_swift = tmp / 'gen.swift'
            gen_swift.write_text(r'''
import AppKit
import PDFKit

func makePDF(path: String, annRect: CGRect, destPoint: CGPoint) {
    let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
    let data = NSMutableData()
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    var box = pageRect
    let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
    // Page 1
    ctx.beginPDFPage(nil)
    ctx.endPDFPage()
    // Page 2 with text anchors for M09 and M10 (in PDFKit bottom-up coords: y_pdf = 792 - y_top)
    ctx.beginPDFPage(nil)
    let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12)]
    // M09 at top-down y=432..465 -> PDFKit y=327..360
    NSString(string: "Pythagorean a² + b² = c²").draw(at: NSPoint(x: 250, y: 340), withAttributes: attrs)
    // M10 at top-down y=476..503 -> PDFKit y=289..316
    NSString(string: "(1)").draw(at: NSPoint(x: 175, y: 295), withAttributes: attrs)
    // M11 at top-down y=558..605 -> PDFKit y=187..234
    NSString(string: "M11 other equation").draw(at: NSPoint(x: 250, y: 205), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    // CoreGraphics PDF named destination + link rect (same mechanism WebKit uses for internal GoTo links)
    ctx.addDestination("eq-target" as CFString, at: destPoint)
    ctx.setDestination("eq-target" as CFString, for: annRect)
    ctx.endPDFPage()
    ctx.closePDF()

    try! (data as Data).write(to: URL(fileURLWithPath: path))
}

let outDir = CommandLine.arguments[1]
let validAnn = CGRect(x: 170, y: 289, width: 24, height: 24)
makePDF(path: outDir + "/valid.pdf", annRect: validAnn, destPoint: CGPoint(x: 260, y: 355))
makePDF(path: outDir + "/wrong-m11.pdf", annRect: validAnn, destPoint: CGPoint(x: 260, y: 210))
makePDF(path: outDir + "/wrong-margin.pdf", annRect: validAnn, destPoint: CGPoint(x: 10, y: 355))
makePDF(path: outDir + "/wrong-ann.pdf", annRect: CGRect(x: 450, y: 700, width: 20, height: 20), destPoint: CGPoint(x: 260, y: 355))
''', encoding='utf-8')
            gen_bin = tmp / 'gen'
            subprocess.run(['swiftc', str(gen_swift), '-o', str(gen_bin)], check=True, timeout=60)
            subprocess.run([str(gen_bin), str(tmp)], check=True, timeout=15)

            r_ok = subprocess.run([str(inspector_bin), str(tmp / 'valid.pdf')], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            parsed = json.loads(r_ok.stdout)
            self.assertTrue(parsed['internalLinks'][0]['destinationVerified'])

            for bad in ('wrong-m11.pdf', 'wrong-margin.pdf', 'wrong-ann.pdf'):
                r_bad = subprocess.run([str(inspector_bin), str(tmp / bad)], capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_bad.returncode, 0, f'B16-18: {bad} must be rejected; stdout={r_bad.stdout}')

    # MARK: - B16-19, B16-20, B16-23: Frozen Issue 64 probes, isolated WebKit rule store, and output-dir guard

    def test_b16_19_20_23_issue64_input_freeze_webkit_isolation_and_output_dir_guard(self):
        # B16-19: All JS probes + Tests/RendererIntegration/main.swift are declared, frozen, and hashed in test-issue64-math.sh!
        math_src = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        for required in (
            'scripts/issue64/math-layout.js',
            'scripts/issue64/math-first-load-compat.js',
            'scripts/issue64/math-resource-boundary.js',
            'scripts/issue64/verify-math-resource-http.py',
            'scripts/issue64/math-reference-geometry.js',
            'scripts/issue64/production-corpus.js',
            'scripts/issue64/offline-export.js',
            'Tests/RendererIntegration/main.swift',
            'FROZEN_VALIDATION_DIR',
            'FLUX_WEBKIT_SOURCE_ROOT',
        ):
            self.assertIn(required, math_src, f'B16-19: test-issue64-math.sh must freeze and hash {required}')
        self.assertNotIn('$PROJECT_ROOT/scripts/issue64/', math_src, 'B16-19: probes must execute from frozen copies, not live worktree')

        # B16-20: RendererIntegration uses nonPersistent websiteDataStore and isolated WKContentRuleListStore(url:)
        ri_src = (ROOT / 'Tests/RendererIntegration/main.swift').read_text(encoding='utf-8')
        self.assertNotIn('WKContentRuleListStore.default()', ri_src, 'B16-20: Must not use persistent default WKContentRuleListStore')
        self.assertIn('WKContentRuleListStore(url:', ri_src)
        self.assertIn('config.websiteDataStore = .nonPersistent()', ri_src)

        # B16-23: test-issue64-product-export.sh rejects unignored in-tree output dir upfront WITHOUT creating it!
        unignored = ROOT / 'issue64-b16-23-unignored-probe-dir'
        self.assertFalse(unignored.exists())
        try:
            r_in_tree = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-issue64-product-export.sh'), '/nonexistent/FluxMarkdown.app', str(unignored)],
                cwd=ROOT, env=clean_git_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_in_tree.returncode, 2, r_in_tree.stderr)
            self.assertIn('not gitignored', r_in_tree.stderr)
            self.assertFalse(unignored.exists(), 'B16-23: Must reject unignored in-tree directory BEFORE creating it')
        finally:
            if unignored.exists():
                shutil.rmtree(unignored)


if __name__ == '__main__':
    unittest.main()
