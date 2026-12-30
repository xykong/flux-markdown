#!/usr/bin/env python3
"""Comprehensive regression tests for Codex Astra Max 6.3 Round 8 Slice 4 findings
(B8-02..B8-18, B8-20, B8-22..B8-29, B8-31).

Never mutates /Applications, live user defaults, or remote services.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[2]


import atexit

_ISOLATED_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r8-qllock-')
atexit.register(shutil.rmtree, _ISOLATED_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R8 = create_suite_ql_isolation_dir('flux-r8-ql-')
def clean_git_env(**extra: str) -> dict[str, str]:
    # B10-36 & B26-30: Strip inherited Git AND installer Quick Look coordination path overrides
    # so tests NEVER inherit an external FLUX_QL_USER_COMMIT_STATE_FILE or lock path!
    stripped_keys = {
        'GH_REPO',
        'FLUX_QL_USER_LOCK_FILE',
        'FLUX_QL_USER_COMMIT_STATE_FILE',
        'FLUX_QL_USER_LOCK_TIMEOUT_SEC',
        'FLUX_INSTALLER_TXN_DIR',
        'FLUX_INSTALL_TXN_DIR',
    }
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_') and k not in stripped_keys}
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['LC_ALL'] = 'C'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISOLATED_QL_LOCK_DIR) / 'ql-user-commit.state')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R8)
    env.update(extra)
    return env


def git_run(cwd: Path, *args: str) -> str:
    res = subprocess.run(['git', *args], cwd=cwd, env=clean_git_env(), capture_output=True, text=True, check=True)
    return res.stdout.strip()


def make_disposable_app(dest: Path, *, version: str = '1.5.100', build: str = '100', exe_body: str = '#!/bin/sh\nexit 0\n') -> Path:
    (dest / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (dest / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': build,
        'CFBundleShortVersionString': version,
    }))
    exe = dest / 'Contents/MacOS/FluxMarkdown'
    exe.write_text(exe_body, encoding='utf-8')
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(dest)], check=True, capture_output=True)
    return dest


class Round8ScriptsHardeningTests(unittest.TestCase):
    def _make_release_repo(self, root: Path, version: str = '1.0.1') -> str:
        git_run(root, 'init', '-b', 'master')
        git_run(root, 'config', 'user.email', 'test@example.com')
        git_run(root, 'config', 'user.name', 'Test')
        git_run(root, 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git')
        (root / 'scripts').mkdir()
        for name in ('delete_release.sh', 'release-repo-guard.sh', 'release.sh', 'publish-release.sh', 'release-manifest.py', 'render-release-notes.cjs'):
            shutil.copy(ROOT / 'scripts' / name, root / 'scripts' / name)
        (root / 'web-renderer').symlink_to(ROOT / 'web-renderer', target_is_directory=True)
        (root / '.version').write_text(f'{version}\n', encoding='utf-8')
        (root / 'CHANGELOG.md').write_text(
            f'## [Unreleased]\n- **Feature**: Next release item\n\n## [{version}] - 2026-12-22\n- **Fixed**: Prior fix\n',
            encoding='utf-8',
        )
        (root / 'appcast.xml').write_text(
            '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><language>zh-CN</language></channel></rss>\n',
            encoding='utf-8',
        )
        git_run(root, 'add', '.')
        git_run(root, 'commit', '-m', 'init')
        git_run(root, 'tag', f'v{version}')
        return git_run(root, 'rev-parse', f'refs/tags/v{version}^{{commit}}')

    # MARK: - B8-02 & B8-05: delete_release.sh preserves recovery evidence across retries & rejects inconclusive readback

    def test_b8_02_b8_05_delete_release_preserves_recovery_and_rejects_inconclusive_readback(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-del-') as d:
            root = Path(d)
            tag_commit = self._make_release_repo(root)
            (root / 'bin').mkdir()
            real_git = shutil.which('git')
            push_log = root / 'git-push.log'
            (root / 'bin/git').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "ls-remote" ]; then printf "%s\\trefs/tags/v1.0.1\\n" "{tag_commit}"; exit 0; fi\n'
                f'if [ "$1" = "push" ]; then echo "push $*" >> "{push_log}"; echo "simulated remote tag delete failure" >&2; exit 1; fi\n'
                f'exec "{real_git}" "$@"\n',
                encoding='utf-8',
            )
            (root / 'bin/git').chmod(0o755)

            del_flag = root / 'gh-deleted'
            readback_mode_file = root / 'readback-mode'
            (root / 'bin/gh').write_text(
                f'#!/bin/bash\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then echo "xykong/flux-markdown"; exit 0; fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases?per_page=1" ]; then echo "[]"; exit 0; fi\n'
                f'if [ "$1" = "release" ] && [ "$2" = "view" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then echo "release not found" >&2; exit 1; fi\n'
                f'  echo \'{{"databaseId":888,"tagName":"v1.0.1","isDraft":false,"targetCommitish":"master"}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown/releases/888" ]; then\n'
                f'  if [ -f "{del_flag}" ]; then\n'
                f'    mode=$(cat "{readback_mode_file}" 2>/dev/null || echo "404")\n'
                f'    if [ "$mode" = "500" ]; then echo "HTTP 502 Bad Gateway: temporary outage" >&2; exit 1; fi\n'
                f'    echo "gh: Not Found (HTTP 404)" >&2; exit 1\n'
                f'  fi\n'
                f'  echo \'{{"id":888,"tag_name":"v1.0.1","draft":false,"body":"Saved body","assets":[{{"id":1,"name":"FluxMarkdown.dmg","size":123}}]}}\'; exit 0\n'
                f'fi\n'
                f'if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then touch "{del_flag}"; exit 0; fi\n'
                f'exit 99\n',
                encoding='utf-8',
            )
            (root / 'bin/gh').chmod(0o755)
            env = clean_git_env(PATH=f'{root / "bin"}:{os.environ["PATH"]}')

            # 1. B8-05: Post-DELETE readback returning 502 must mark github_release="unknown" and NOT touch remote tag!
            readback_mode_file.write_text('500', encoding='utf-8')
            r_500 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True)
            self.assertNotEqual(r_500.returncode, 0)
            self.assertFalse(push_log.exists(), 'Inconclusive 502 readback must stop BEFORE deleting remote tag')
            rec_500 = json.loads((root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json').read_text(encoding='utf-8'))
            self.assertEqual(rec_500['steps']['github_release'], 'unknown')
            self.assertEqual(rec_500['release_id'], 888)
            self.assertEqual(rec_500['release_body'], 'Saved body')

            # Reset and run attempt 1 with definite 404 readback -> remote tag fails.
            del_flag.unlink()
            (root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json').unlink()
            readback_mode_file.write_text('404', encoding='utf-8')
            r1 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True)
            self.assertNotEqual(r1.returncode, 0)
            rec1 = json.loads((root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json').read_text(encoding='utf-8'))
            self.assertEqual(rec1['release_id'], 888)
            self.assertEqual(rec1['release_body'], 'Saved body')
            self.assertEqual(rec1['steps']['github_release'], 'deleted')
            self.assertEqual(rec1['steps']['remote_tag'], 'still-present')

            # 2. B8-02: Retry after release is already gone and remote tag fails AGAIN -> original release_id,
            #    release_body, release_assets, and github_release='deleted' MUST be preserved!
            r2 = subprocess.run(['/bin/bash', 'scripts/delete_release.sh', '1.0.1'], cwd=root, env=env, input='y\n', capture_output=True, text=True)
            self.assertNotEqual(r2.returncode, 0)
            rec2 = json.loads((root / 'build/artifacts/delete-recovery-xykong_flux-markdown-v1.0.1.json').read_text(encoding='utf-8'))
            self.assertEqual(rec2['release_id'], 888, 'Retry must preserve original release_id')
            self.assertEqual(rec2['release_body'], 'Saved body', 'Retry must preserve original release_body')
            self.assertEqual(len(rec2['release_assets']), 1, 'Retry must preserve original release_assets')
            self.assertEqual(rec2['steps']['github_release'], 'deleted')
            self.assertGreaterEqual(len(rec2['transitions']), 4)

    # MARK: - B8-03 & B8-04: Checkout lock serializes different version bumps & combined prepare+publish releases lock before exec

    def test_b8_03_b8_04_checkout_lock_and_combined_handoff(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-lock-') as d:
            root = Path(d)
            self._make_release_repo(root)

            # B8-03: While process A holds checkout lock for a minor bump, concurrent major bump MUST wait/timeout!
            holder_ready = root / 'holder.ready'
            holder_release = root / 'holder.release'
            holder = subprocess.Popen(
                [
                    '/bin/bash', '-c',
                    f'source scripts/release-repo-guard.sh && resolve_canonical_release_repo && '
                    f'acquire_checkout_release_lock "$TARGET_REPO" && touch "{holder_ready}" && '
                    f'while [ ! -f "{holder_release}" ]; do sleep 0.05; done && release_release_operation_lock',
                ],
                cwd=root, env=clean_git_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                for _ in range(80):
                    if holder_ready.exists():
                        break
                    time.sleep(0.05)
                self.assertTrue(holder_ready.exists(), 'Holder failed to acquire checkout lock')

                env = clean_git_env(FLUX_RELEASE_LOCK_TIMEOUT='1')
                r_major = subprocess.run(['/bin/bash', 'scripts/release.sh', 'major'], cwd=root, env=env, capture_output=True, text=True)
                self.assertNotEqual(r_major.returncode, 0, 'Concurrent major release must be blocked by checkout lock')
                self.assertIn('Timed out waiting for concurrent release lock', r_major.stderr)
            finally:
                holder_release.write_text('go', encoding='utf-8')
                holder.communicate(timeout=10)

            # B8-04: Combined prepare -> publish handoff releases lock before exec (simulated with short timeout).
            release_text = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
            self.assertIn('trap - EXIT\ncleanup\nexec ./scripts/publish-release.sh', release_text)
            handoff = subprocess.run(
                [
                    '/bin/bash', '-c',
                    'source scripts/release-repo-guard.sh && resolve_canonical_release_repo && '
                    'acquire_checkout_release_lock "$TARGET_REPO" && acquire_release_operation_lock "$TARGET_REPO" "1.0.1" && '
                    'release_release_operation_lock && '
                    'FLUX_RELEASE_LOCK_TIMEOUT=1 /bin/bash -c \'source scripts/release-repo-guard.sh && resolve_canonical_release_repo && acquire_checkout_release_lock "$TARGET_REPO" && acquire_release_operation_lock "$TARGET_REPO" "1.0.1" && release_release_operation_lock\'',
                ],
                cwd=root, env=clean_git_env(), capture_output=True, text=True,
            )
            self.assertEqual(handoff.returncode, 0, handoff.stdout + handoff.stderr)

    # MARK: - B8-06: update-homebrew-cask.sh resolves relative HOMEBREW_TAP_DIR once

    def test_b8_06_relative_nested_homebrew_tap_dir_works(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-hb-') as d:
            repo = Path(d) / 'repo'
            tap = repo / 'build/test-tap'
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            shutil.copy(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            dmg_stage = Path(d) / 'dmg-stage'
            dmg_stage.mkdir(parents=True, exist_ok=True)
            installer_dst = dmg_stage / 'install-flux-markdown.sh'
            shutil.copy(ROOT / 'scripts/install-flux-markdown.sh', installer_dst)
            installer_dst.chmod(0o755)
            make_disposable_app(dmg_stage / 'FluxMarkdown.app', version='1.2.3', build='3')
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-quiet', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_stage), '-ov', '-format', 'UDZO', str(repo / 'build/artifacts/FluxMarkdown.dmg')],
                check=True,
                capture_output=True,
            )

            tap.mkdir(parents=True)
            git_run(tap, 'init', '-b', 'master')
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text(
                'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\nend\n',
                encoding='utf-8',
            )
            (tap / 'Drafts/flux-markdown-official.rb').write_text(
                'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  name "FluxMarkdown"\n  livecheck do\n    url :stable\n  end\n  app "FluxMarkdown.app"\nend\n',
                encoding='utf-8',
            )
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')

            # Non-interactive run with nested relative HOMEBREW_TAP_DIR="build/test-tap" must reach manual commit exit 2
            # (NOT exit 1 trying to hash build/test-tap/build/test-tap/Casks/flux-markdown.rb!).
            res = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR='build/test-tap', FLUX_ALLOW_LOCAL_TAP_ORIGIN='1', CI='1'),
                capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 2, res.stdout + res.stderr)
            self.assertIn('Non-interactive mode: skipping commit/push', res.stdout)
            self.assertIn('version "1.2.3"', (tap / 'Casks/flux-markdown.rb').read_text(encoding='utf-8'))

    # MARK: - B8-07, B8-08, B8-22: Unified release-notes AST parser (fenced ## [, reference links, alternate list markers)

    def test_b8_07_b8_08_b8_22_shared_release_notes_parser_parity_refs_and_list_markers(self):
        script = str(ROOT / 'scripts/render-release-notes.cjs')
        with tempfile.TemporaryDirectory(prefix='flux-r8-notes-') as d:
            tmp = Path(d)
            cl = tmp / 'CHANGELOG.md'
            cl.write_text(
                '## [Unreleased]\n'
                '- **Fixed**: Fixed crash thanks to [@person-example][p] ([#1](https://github.com/xykong/flux-markdown/issues/1))\n'
                '* **CI**: Internal build script tweak\n'
                '+ **Test**: Internal test tweak\n'
                '1. **Internal**: Internal numbered cleanup\n'
                '```md\n'
                '## [example]\n'
                '```\n'
                '* **Added**: Real feature after fence with [Outside][out]\n'
                '\n'
                '## [1.0.0] - 2026-01-01\n'
                '- Old entry\n'
                '\n'
                '[p]: https://github.com/person-example\n'
                '[out]: https://example.org/docs "Docs"\n'
                '[unused]: https://unused.invalid/\n',
                encoding='utf-8',
            )
            staged = tmp / 'staged.md'
            notes_file = tmp / 'notes.md'

            r_ext = subprocess.run(['node', script, '--extract-unreleased', str(cl), '1.1.0', '2026-12-22', str(staged)], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_ext.returncode, 0, r_ext.stderr)
            notes_md = r_ext.stdout
            notes_file.write_text(notes_md, encoding='utf-8')

            # B8-07 & B8-22: Fixed + Added retained; * CI, + Test, 1. Internal excluded; fenced ## [example] does NOT truncate Added!
            self.assertIn('Fixed crash', notes_md)
            self.assertIn('Real feature after fence', notes_md)
            self.assertNotIn('Internal build script tweak', notes_md)
            self.assertNotIn('Internal test tweak', notes_md)
            self.assertNotIn('Internal numbered cleanup', notes_md)

            # B8-08: Both in-file reference definitions are appended (and unused definition is NOT).
            self.assertIn('https://github.com/person-example', notes_md)
            self.assertIn('https://example.org/docs', notes_md)
            self.assertNotIn('unused.invalid', notes_md)

            # Sparkle HTML renders identical user-facing items + resolved links without CI or truncation!
            r_html = subprocess.run(['node', script, str(staged), '1.1.0'], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_html.returncode, 0, r_html.stderr)
            html_out = r_html.stdout
            self.assertIn('Fixed crash', html_out)
            self.assertIn('Real feature after fence', html_out)
            self.assertIn('<a href="https://github.com/person-example">@person-example</a>', html_out)
            self.assertIn('<a href="https://example.org/docs" title="Docs">Outside</a>', html_out)
            self.assertNotIn('Internal build script tweak', html_out)

            # Parity verifier succeeds on matching pair!
            r_par = subprocess.run(['node', script, '--verify-parity', str(notes_file), str(staged), '1.1.0'], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_par.returncode, 0, r_par.stderr)

            # B8-22: Internal-only section using `*` / `+` / `1.` MUST fail user-facing gate!
            cl_int = tmp / 'internal-only.md'
            cl_int.write_text('## [Unreleased]\n* **CI**: Build change\n+ **Test**: Unit tweak\n1. **Chore**: Housekeeping\n', encoding='utf-8')
            r_int = subprocess.run(['node', script, '--extract-unreleased', str(cl_int), '1.1.0', '2026-12-22', str(staged)], cwd=ROOT, capture_output=True, text=True)
            self.assertNotEqual(r_int.returncode, 0, 'Internal-only */+/1. list items must fail user-facing gate')

    # MARK: - B8-09, B8-10, B8-11: Installer per-key re-read on rollback, no-ledger safety, read-only source xattr

    def test_b8_09_b8_10_b8_11_installer_rollback_reread_no_ledger_and_readonly_source(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-inst-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            prefs = tmp / 'ql.plist'
            mutate_flag_on_order_restore = tmp / 'mutate-flag-on-order-write'
            defaults_shim = tmp / 'defaults'
            defaults_shim.write_text(f'''#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(prefs)!r})
mutate_flag = pathlib.Path({str(mutate_flag_on_order_restore)!r})
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "domains":
    print("com.apple.preferences.extensions.QuickLook" if store.exists() else ""); sys.exit(0)
if cmd == "export":
    if not store.exists():
        sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n"); sys.exit(1)
    out = sys.argv[3]; data = store.read_bytes()
    if out == "-": sys.stdout.buffer.write(data)
    else: pathlib.Path(out).write_bytes(data)
elif cmd == "write":
    key, kind = sys.argv[3], sys.argv[4]
    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    d[key] = sys.argv[5:] if kind == "-array" else (sys.argv[5].lower() in ("true","1","yes"))
    # B8-09 race simulation: external writer sets userHasOrdered=False WHILE displayOrder is being restored!
    if key == "displayOrder" and mutate_flag.exists() and d[key] == ["com.a.QL", "com.b.QL"]:
        d["userHasOrdered"] = False
    store.write_bytes(plistlib.dumps(d))
elif cmd == "delete":
    d = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    d.pop(sys.argv[3], None)
    store.write_bytes(plistlib.dumps(d))
''', encoding='utf-8')
            defaults_shim.chmod(0o755)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)
            # B15-37 & B26-30: Always construct installer subprocess env through fixture helper isolating
            # BOTH the per-user lock AND commit-state file inside the per-test temporary directory!
            base_env = clean_git_env(
                FLUX_QL_USER_LOCK_FILE=str(tmp / 'ql-user.flock'),
                FLUX_QL_USER_COMMIT_STATE_FILE=str(tmp / 'ql-user-commit.state'),
                FLUX_DEFAULTS_BIN=str(defaults_shim),
                FLUX_LSREGISTER_BIN=str(noop),
                FLUX_PLUGINKIT_BIN=str(noop),
            )

            # 1. B8-09: userHasOrdered initially absent; repair writes ledger + both keys then fails;
            #    while displayOrder is restored, external writer sets userHasOrdered=False -> rollback MUST keep False (NOT delete it!).
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.a.QL', 'com.b.QL']}))
            mutate_flag_on_order_restore.write_text('1', encoding='utf-8')
            src_race = make_disposable_app(
                tmp / 'src-race/FluxMarkdown.app',
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo \'{}\'; exit 0; fi\n'
                    'if [ "$1" = "--repair-quicklook" ]; then\n'
                    '  printf \'{"hasPreDisplayOrder":true,"preDisplayOrder":["com.a.QL","com.b.QL"],"wroteDisplayOrder":true,"writtenDisplayOrder":["com.xykong.Markdown.QuickLook","com.a.QL","com.b.QL"],"hasPreUserHasOrdered":false,"preUserHasOrdered":null,"wroteUserHasOrdered":true,"writtenUserHasOrdered":true}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                    '  "$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.a.QL com.b.QL\n'
                    '  "$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                    '  exit 42\n'
                    'fi\nexit 2\n'
                ),
            )
            r_race = subprocess.run(['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_race), '--appdir', str(apps)], env=base_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r_race.returncode, 42)
            final_prefs = plistlib.loads(prefs.read_bytes())
            self.assertEqual(final_prefs.get('displayOrder'), ['com.a.QL', 'com.b.QL'])
            self.assertIs(final_prefs.get('userHasOrdered'), False, 'B8-09: externally written userHasOrdered=False during displayOrder restore must be preserved!')
            mutate_flag_on_order_restore.unlink()

            # 2. B8-10: Repair crashes BEFORE writing ledger while another process performs an exact promotion
            #    [Flux, A, B] + userHasOrdered=True -> missing ledger must NOT roll back the user's promotion!
            prefs.write_bytes(plistlib.dumps({'displayOrder': ['com.a.QL', 'com.b.QL'], 'userHasOrdered': False}))
            src_no_ledger = make_disposable_app(
                tmp / 'src-no-ledger/FluxMarkdown.app',
                exe_body=(
                    '#!/bin/bash\n'
                    'if [ "$1" = "--default-md-state" ]; then echo \'{}\'; exit 0; fi\n'
                    'if [ "$1" = "--repair-quicklook" ]; then\n'
                    '  "$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.xykong.Markdown.QuickLook com.a.QL com.b.QL\n'
                    '  "$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                    '  exit 42\n'
                    'fi\nexit 2\n'
                ),
            )
            r_nl = subprocess.run(['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_no_ledger), '--appdir', str(apps)], env=base_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r_nl.returncode, 42)
            nl_prefs = plistlib.loads(prefs.read_bytes())
            self.assertEqual(nl_prefs['displayOrder'], ['com.xykong.Markdown.QuickLook', 'com.a.QL', 'com.b.QL'])
            self.assertIs(nl_prefs['userHasOrdered'], True)

            # 3. B8-11: Source app carrying custom xattr + com.apple.quarantine stays 100% metadata-identical
            #    BOTH on lock-contention timeout AND on successful install!
            src_ro = make_disposable_app(
                tmp / 'src-ro/FluxMarkdown.app',
                exe_body='#!/bin/bash\nif [ "$1" = "--default-md-state" ]; then echo \'{}\'; exit 0; fi\nif [ "$1" = "--repair-quicklook" ]; then exit 0; fi\nexit 2\n',
            )
            subprocess.run(['/usr/bin/xattr', '-w', 'user.flux.keep', 'orig-meta', str(src_ro)], check=True)
            subprocess.run(['/usr/bin/xattr', '-w', 'com.apple.quarantine', '0081;00000000;Safari;', str(src_ro)], check=True)
            before_xattrs = subprocess.check_output(['/usr/bin/xattr', '-l', str(src_ro)], text=True)

            # Contend the installer lock -> timeout must leave source xattrs completely untouched!
            lock_f = apps / '.flux-install.flock'
            import fcntl
            with lock_f.open('a+') as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                r_to = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_ro), '--appdir', str(apps)],
                    env=dict(base_env, FLUX_INSTALL_LOCK_TIMEOUT='1'),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_to.returncode, 0)
            self.assertEqual(subprocess.check_output(['/usr/bin/xattr', '-l', str(src_ro)], text=True), before_xattrs)

            # Successful install -> source xattrs STILL untouched, while installed copy has quarantine removed and user.flux.keep preserved!
            r_ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_ro), '--appdir', str(apps)], env=base_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertEqual(subprocess.check_output(['/usr/bin/xattr', '-l', str(src_ro)], text=True), before_xattrs)
            installed_xattrs = subprocess.check_output(['/usr/bin/xattr', '-l', str(apps / 'FluxMarkdown.app')], text=True)
            self.assertNotIn('com.apple.quarantine', installed_xattrs)
            self.assertIn('user.flux.keep: orig-meta', installed_xattrs)

    # MARK: - B8-12 & B8-13: Diagnostic wait_bounded separates timeout vs exit status & handles empty ps output

    def test_b8_12_b8_13_wait_bounded_exit_status_and_empty_ps(self):
        for script_rel in ('scripts/diagnose-quicklook-session.sh', 'scripts/diagnose-update.sh', 'scripts/verify_truncation.sh'):
            text = (ROOT / script_rel).read_text(encoding='utf-8')
            m = re.search(r'(WAIT_TIMED_OUT=0\nWAIT_EXIT_CODE=0\n(?:[^\n]*\n)*?wait_bounded\(\)\s*\{.*?\n\})', text, re.S)
            self.assertIsNotNone(m, f'Could not extract wait_bounded from {script_rel}')
            fn_src = m.group(1)

            # 1. B8-12: Child exiting 143 (SIGTERM) or 153 (SIGXFSZ) -> WAIT_TIMED_OUT=0 and exact WAIT_EXIT_CODE!
            for code in (0, 1, 143, 153):
                r = subprocess.run(
                    ['/bin/bash', '-c', f'finished=1\n{fn_src}\n(exit {code}) & pid=$!; wait_bounded "$pid" 5; echo "TO=$WAIT_TIMED_OUT RC=$WAIT_EXIT_CODE"'],
                    capture_output=True, text=True, check=True,
                )
                self.assertEqual(r.stdout.strip(), f'TO=0 RC={code}', f'{script_rel} misclassified exit {code}: {r.stdout}')

            # 2. B8-13: Empty /bin/ps status lookup on a live child MUST NOT drop into blocking wait; it must time out at max_ticks!
            t0 = time.monotonic()
            r_to = subprocess.run(
                ['/bin/bash', '-c', f'finished=1\nPS_BIN=/usr/bin/true\n{fn_src}\nsleep 30 & pid=$!; wait_bounded "$pid" 2 || true; rc=$?; kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; echo "TO=$WAIT_TIMED_OUT RC=$WAIT_EXIT_CODE"'],
                capture_output=True, text=True, timeout=10,
            )
            elapsed = time.monotonic() - t0
            self.assertLess(elapsed, 5.0, f'{script_rel} wait_bounded blocked when ps returned empty')
            self.assertEqual(r_to.stdout.strip(), 'TO=1 RC=124')

    # MARK: - B8-14 & B8-16: monitor-memory.py zero live samples -> error, and SIGTERM during process_lstart reaps child

    def test_b8_14_b8_16_monitor_memory_zero_samples_and_early_sigterm(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-mon-') as d:
            tmp = Path(d)
            # 1. B8-14: Fast-exiting probe emitting a WebContent PID (mocked ps shows WebContent) with 0 live samples
            #    MUST write monitorStatus='error' AND liveSampleCount=0 in samples.json AND exit non-zero!
            out1 = tmp / 'out-zero-samples'
            fast_probe = tmp / 'fast-probe.sh'
            fast_probe.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 55555" >&2\nexit 0\n', encoding='utf-8')
            fast_probe.chmod(0o755)
            fake_bin = tmp / 'fake-bin'
            fake_bin.mkdir()
            (fake_bin / 'ps').write_text(
                '#!/bin/bash\n'
                'if [[ "$*" == *"-eo"* ]]; then\n'
                '  echo "55555 12345 S Mon Dec 22 10:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n'
                '  exit 0\n'
                'fi\n'
                'echo "Mon Dec 22 10:00:00 2026"\n',
                encoding='utf-8',
            )
            (fake_bin / 'ps').chmod(0o755)
            r_zero = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(fast_probe), str(out1)],
                env=clean_git_env(PATH=f'{fake_bin}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_zero.returncode, 0)
            s_json = json.loads((out1 / 'samples.json').read_text(encoding='utf-8'))
            self.assertEqual(s_json['liveSampleCount'], 0)
            self.assertEqual(s_json['monitorStatus'], 'error', 'Zero live samples must NEVER record monitorStatus=ok')
            self.assertTrue(s_json['postExitIdentified'])

            # 2. B8-16: SIGTERM arriving WHILE process_lstart(p.pid) is blocked MUST still terminate and reap the child probe!
            out2 = tmp / 'out-early-term'
            probe_pid_file = tmp / 'child.pid'
            ps_entered_file = tmp / 'ps.entered'
            slow_probe = tmp / 'slow-probe.sh'
            slow_probe.write_text(f'#!/bin/bash\necho $$ > "{probe_pid_file}"\nexec sleep 60\n', encoding='utf-8')
            slow_probe.chmod(0o755)
            block_bin = tmp / 'block-bin'
            block_bin.mkdir()
            (block_bin / 'ps').write_text(
                f'#!/bin/bash\n'
                f'if [[ "$*" == *"-p"* && "$*" == *"lstart="* ]]; then touch "{ps_entered_file}"; sleep 10; fi\n'
                f'exec /bin/ps "$@"\n',
                encoding='utf-8',
            )
            (block_bin / 'ps').chmod(0o755)
            mon = subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(slow_probe), str(out2)],
                env=clean_git_env(PATH=f'{block_bin}:{os.environ["PATH"]}'),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                for _ in range(100):
                    if ps_entered_file.exists() and probe_pid_file.exists():
                        break
                    time.sleep(0.05)
                self.assertTrue(ps_entered_file.exists(), 'Monitor did not enter process_lstart lookup')
                child_pid = int(probe_pid_file.read_text(encoding='utf-8').strip())
                mon.send_signal(signal.SIGTERM)
                mon.wait(timeout=15)
                # Confirm child probe was terminated and reaped!
                alive = True
                for _ in range(30):
                    try:
                        os.kill(child_pid, 0)
                        time.sleep(0.05)
                    except ProcessLookupError:
                        alive = False
                        break
                self.assertFalse(alive, f'Child probe {child_pid} leaked after SIGTERM during process_lstart')
            finally:
                if mon.poll() is None:
                    mon.kill()
                mon.communicate(timeout=5)

    # MARK: - B8-15: Footprint workloads reject uncleared DOM

    def test_b8_15_footprint_workloads_reject_uncleared_document(self):
        harness = r'''
const fs = require('node:fs');
const body = fs.readFileSync(process.argv[1], 'utf8');
const AsyncFn = Object.getPrototypeOf(async function(){}).constructor;
let mathCount = 0;
let heading = 'Baseline';
global.console = { warn: () => {} };
global.MessageChannel = class {
  constructor() { this.port1 = { close(){} }; this.port2 = { postMessage: () => setImmediate(() => this.port1.onmessage && this.port1.onmessage()), close(){} }; }
};
global.setTimeout = (fn) => { fn(); return 0; };
global.document = {
  getElementById: () => ({
    querySelector: (sel) => sel === 'h1' ? { textContent: heading } : null,
    querySelectorAll: () => ({ length: mathCount }),
  }),
  querySelectorAll: () => ({ length: 0 }),
};
global.window = {
  renderMarkdown: async (md) => {
    if (md.includes('\\frac')) { mathCount = 1000; heading = ''; }
    // Deliberately IGNORE '# Cleared' to verify assertCleared throws!
  },
  waitForExportReady: async () => {},
};
(async () => {
  try {
    await (new AsyncFn(body))();
    process.exit(0);
  } catch (e) {
    process.stderr.write(String(e.message || e) + '\n');
    process.exit(42);
  }
})();
'''
        for name in (
            'memory-footprint.js',
            'memory-footprint-single.js',
            'memory-footprint-task-boundary.js',
            'memory-cycle.js',
            'memory-common-corpus.js',
        ):
            p = ROOT / 'scripts/research/issue64-math' / name
            res = subprocess.run(['node', '-e', harness, str(p)], capture_output=True, text=True, timeout=10)
            self.assertEqual(res.returncode, 42, f'{name} must fail when # Cleared leaves 1000 math nodes: {res.stdout} {res.stderr}')
            self.assertIn('Document not cleared', res.stderr)

    # MARK: - B8-17: test-issue64-product-export.sh separates runnerCommit from candidateCommit

    def test_b8_17_product_export_separates_runner_and_candidate_provenance(self):
        script_text = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        self.assertIn("'runnerCommit': start_runner_commit", script_text)
        self.assertIn("'candidateCommit': candidate_commit", script_text)
        self.assertIn("'candidateProvenance': candidate_provenance", script_text)
        # Execute the exact embedded provenance resolution block against two apps with distinct executable hashes!
        m = re.search(
            r"python3 - \"\$ISSUE64_EXPORT\" \"\$FROZEN_APP\" \"\$ISSUE64_INVALID_EXIT\" \"\$ISSUE64_INVALID_REASON\" \\\n"
            r"    \"\$INITIAL_EXE_SHA\" \"\$INITIAL_INDEX_SHA\" \"\$FROZEN_FIXTURE\" \"\$INITIAL_FIXTURE_SHA\" \\\n"
            r"    \"\$START_RUNNER_COMMIT\" \"\$START_RUNNER_STATUS_SHA\" \"\$START_RUNNER_DIRTY\" \"\$FROZEN_INSPECTOR\" \"\$INITIAL_INSPECTOR_SHA\" \\\n"
            r"    \"\$FROZEN_RENDERER_ROOT\" \"\$FROZEN_PROVENANCE_META\" \"\$FROZEN_ASSET_CLOSURE_OUT\" \"\$FROZEN_ASSET_CLOSURE_SHA\" \\\n"
            r"    \"\$VALID_PDF_IDENTITY\" \"\$RECOVERY_PDF_IDENTITY\" <<'PY'\n(.*?)\nPY",
            script_text,
            re.S,
        )
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory(prefix='flux-r8-prov-') as d:
            tmp = Path(d)
            fake_repo = tmp / 'repo'
            fake_repo.mkdir()
            git_env = clean_git_env()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=fake_repo, env=git_env, check=True, capture_output=True)
            subprocess.run(['git', 'config', 'user.email', 'test@example.com'], cwd=fake_repo, env=git_env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=fake_repo, env=git_env, check=True)
            (fake_repo / 'README.md').write_text('hi\n', encoding='utf-8')
            subprocess.run(['git', 'add', '.'], cwd=fake_repo, env=git_env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=fake_repo, env=git_env, check=True, capture_output=True)
            runner_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=fake_repo, env=git_env, text=True).strip()
            runner_status_raw = subprocess.check_output(['git', 'status', '--porcelain', '-z'], cwd=fake_repo, env=git_env)
            runner_status_sha = hashlib.sha256(runner_status_raw).hexdigest()
            runner_dirty = '1' if runner_status_raw else '0'
            fixture_p = tmp / 'valid-original-syntax.md'
            fixture_bytes = b'# Fixture\n$x^2$\n'
            fixture_p.write_bytes(fixture_bytes)
            fixture_sha = hashlib.sha256(fixture_bytes).hexdigest()
            inspector_p = tmp / 'inspect.swift'
            inspector_bytes = b'// inspector\n'
            inspector_p.write_bytes(inspector_bytes)
            inspector_sha = hashlib.sha256(inspector_bytes).hexdigest()
            pdf_bytes = b'%PDF-1.4\n'
            pdf_sha = hashlib.sha256(pdf_bytes).hexdigest()
            for label, content, with_prov in (('appA', b'binary-A', False), ('appB', b'binary-B', True)):
                app = tmp / f'{label}/FluxMarkdown.app'
                (app / 'Contents/MacOS').mkdir(parents=True)
                (app / 'Contents/Resources/dist').mkdir(parents=True)
                (app / 'Contents/MacOS/FluxMarkdown').write_bytes(content)
                index_bytes = b'<html>same</html>'
                (app / 'Contents/Resources/dist/index.html').write_bytes(index_bytes)
                exe_sha = hashlib.sha256(content).hexdigest()
                index_sha = hashlib.sha256(index_bytes).hexdigest()
                out = tmp / f'out-{label}'
                out.mkdir()
                for f in ('valid.pdf', 'recovery.pdf'):
                    (out / f).write_bytes(pdf_bytes)
                vst = os.lstat(out / 'valid.pdf')
                rst = os.lstat(out / 'recovery.pdf')
                valid_pdf_id = f'{vst.st_dev}:{vst.st_ino}'
                recovery_pdf_id = f'{rst.st_dev}:{rst.st_ino}'
                for f in ('structure.json', 'recovery-structure.json'):
                    (out / f).write_text(json.dumps({
                        'pdfSha256': pdf_sha,
                        'pages': 2,
                        'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}],
                    }), encoding='utf-8')
                ac_payload = json.dumps({
                    'mode': 'host',
                    'entryScript': 'assets/index.js',
                    'modules': [f'assets/m{i}.js' for i in range(45)],
                    'licenses': {'katex': 'MIT'},
                }).encode('utf-8')
                (out / 'asset-closure.json').write_bytes(ac_payload)
                frozen_ac_path = tmp / f'frozen-ac-{label}.json'
                frozen_ac_path.write_bytes(ac_payload)
                frozen_ac_sha = hashlib.sha256(ac_payload).hexdigest()
                frozen_prov_meta = tmp / f'frozen-prov-{label}.json'
                if with_prov:
                    prov_path = Path(str(app) + '.provenance.json')
                    prov_bytes = json.dumps({
                        'commit': '1' * 40,
                        'executableSha256': exe_sha,
                    }).encode('utf-8')
                    prov_path.write_bytes(prov_bytes)
                    frozen_prov_meta.write_text(json.dumps([{
                        'source': 'adjacent',
                        'originalPath': str(prov_path.resolve()),
                        'originalName': prov_path.name,
                        'presentAtFreeze': True,
                        'frozenCopyPath': str(prov_path),
                        'sha256': hashlib.sha256(prov_bytes).hexdigest(),
                    }]), encoding='utf-8')
                else:
                    frozen_prov_meta.write_text('[]', encoding='utf-8')
                subprocess.run(
                    [
                        sys.executable, '-', str(out), str(app), '1', 'mathematics-blocker-prepare-export',
                        exe_sha, index_sha, str(fixture_p), fixture_sha,
                        runner_commit, runner_status_sha, runner_dirty, str(inspector_p), inspector_sha,
                        str(app / 'Contents/Resources/dist'), str(frozen_prov_meta), str(frozen_ac_path), frozen_ac_sha,
                        valid_pdf_id, recovery_pdf_id,
                    ],
                    input=m.group(1), cwd=fake_repo, env=git_env, text=True, check=True,
                )
                rep = json.loads((out / 'report.json').read_text(encoding='utf-8'))
                if not with_prov:
                    self.assertIsNone(rep['candidateCommit'])
                    self.assertEqual(rep['candidateProvenance'], 'unknown')
                    self.assertEqual(rep['runnerCommit'], runner_commit)
                else:
                    self.assertEqual(rep['candidateCommit'], '1' * 40)
                    self.assertIn('verified-build-record', rep['candidateProvenance'])
                    # Negative control (B9-31): mutated executable hash must fail non-zero.
                    bad = subprocess.run(
                        [
                            sys.executable, '-', str(out), str(app), '1', 'mathematics-blocker-prepare-export',
                            '0' * 64, index_sha, str(fixture_p), fixture_sha,
                            runner_commit, runner_status_sha, runner_dirty, str(inspector_p), inspector_sha,
                            str(app / 'Contents/Resources/dist'), str(frozen_prov_meta), str(frozen_ac_path), frozen_ac_sha,
                            valid_pdf_id, recovery_pdf_id,
                        ],
                        input=m.group(1), cwd=fake_repo, env=git_env, capture_output=True, text=True,
                    )
                    self.assertNotEqual(bad.returncode, 0)
                    self.assertIn('Frozen candidate executable changed', bad.stderr)

    # MARK: - B8-20: generate_large_md.sh refuses overwrite without --force and exceeds 2 MiB

    def test_b8_20_generate_large_md_refuses_overwrite_without_force_and_verifies_size(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-gen-') as d:
            target = Path(d) / 'custom.md'
            target.write_text('keep-original', encoding='utf-8')
            r_no_force = subprocess.run(['/bin/bash', str(ROOT / 'scripts/generate_large_md.sh'), str(target)], capture_output=True, text=True)
            self.assertNotEqual(r_no_force.returncode, 0, 'Must refuse overwrite without --force')
            self.assertEqual(target.read_text(encoding='utf-8'), 'keep-original')

            r_force = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/generate_large_md.sh'), '--force', str(target)],
                env=dict(os.environ, FLUX_LARGE_MD_LINES='30000'),
                capture_output=True, text=True,
            )
            self.assertEqual(r_force.returncode, 0, r_force.stdout + r_force.stderr)
            self.assertGreater(target.stat().st_size, 2 * 1024 * 1024)
            self.assertIn(str(target.resolve()), r_force.stdout)

    # MARK: - B8-23: check-links.sh resolves repo-root `/...` links relative to checkout root

    def test_b8_23_check_links_resolves_repo_root_links(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-rootlink-') as d:
            nested = Path(d) / 'sub/dir/doc.md'
            nested.parent.mkdir(parents=True)
            nested.write_text('[makefile](/Makefile)\n', encoding='utf-8')
            r_ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(nested)], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

            missing = Path(d) / 'sub/dir/missing.md'
            missing.write_text('[nope](/DEFINITELY_MISSING_REPO_ROOT_FILE.md)\n', encoding='utf-8')
            r_bad = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(missing)], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_bad.returncode, 1)
            self.assertIn('DEFINITELY_MISSING_REPO_ROOT_FILE.md', r_bad.stderr)

    # MARK: - B8-25: test-update-locally.sh stops its loopback HTTP server cleanly on early SIGTERM

    def test_b8_25_test_update_locally_cleans_up_http_server_on_early_interruption(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-updloc-') as d:
            tmp = Path(d)
            src = make_disposable_app(tmp / 'FluxMarkdown.app', version='1.6.90', build='90')
            work_root = tmp / 'work-tmp'
            work_root.mkdir()
            proc = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/test-update-locally.sh'), str(src)],
                cwd=ROOT,
                env=clean_git_env(TMPDIR=str(work_root)),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            server_pid = None
            server_lstart = ''
            try:
                # Poll for server.json created right when loopback HTTP server enters serve_forever(),
                # then send SIGTERM immediately BEFORE handoff!
                deadline = time.monotonic() + 20.0
                while time.monotonic() < deadline and proc.poll() is None:
                    infos = list(work_root.glob('flux-sparkle-local-test.*/server.json'))
                    if infos and infos[0].stat().st_size > 0:
                        try:
                            info = json.loads(infos[0].read_text(encoding='utf-8'))
                            server_pid = int(info['pid'])
                            server_lstart = ' '.join(str(info.get('lstart', '')).split())
                            break
                        except (OSError, ValueError, KeyError):
                            pass
                    time.sleep(0.02)
                self.assertIsNotNone(server_pid, 'test-update-locally.sh did not create server.json before exit')
                proc.send_signal(signal.SIGTERM)
                proc.communicate(timeout=15)

                # Confirm the loopback HTTP server exited cleanly (zero leaked server process)!
                alive = True
                for _ in range(40):
                    try:
                        os.kill(server_pid, 0)
                        time.sleep(0.05)
                    except ProcessLookupError:
                        alive = False
                        # Clear PID immediately once absence is confirmed so finally never signals a reused PID (B9-26).
                        server_pid = None
                        break
                self.assertFalse(alive, f'Loopback HTTP server pid={server_pid} leaked after early SIGTERM')
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.communicate(timeout=5)
                if server_pid is not None and server_lstart:
                    # Only signal fallback PID if lstart, SimpleHTTPRequestHandler, and work_root ALL still match (B9-26).
                    try:
                        cur_lstart = ' '.join(
                            subprocess.check_output(
                                ['/bin/ps', '-p', str(server_pid), '-o', 'lstart='],
                                text=True, stderr=subprocess.DEVNULL, timeout=5,
                                env=dict(os.environ, LC_ALL='C'),
                            ).split()
                        )
                        cur_args = subprocess.check_output(
                            ['/bin/ps', '-p', str(server_pid), '-o', 'args='],
                            text=True, stderr=subprocess.DEVNULL, timeout=5,
                            env=dict(os.environ, LC_ALL='C'),
                        )
                        if cur_lstart == server_lstart and 'SimpleHTTPRequestHandler' in cur_args and str(work_root) in cur_args:
                            os.kill(server_pid, signal.SIGKILL)
                    except (OSError, subprocess.SubprocessError):
                        pass

    # MARK: - B8-26: test-update-simple.sh rejects equal/higher builds and mismatched version suffix

    def test_b8_26_test_update_simple_enforces_strict_downgrade_and_readback(self):
        with tempfile.TemporaryDirectory(prefix='flux-r8-simple-') as d:
            tmp = Path(d)
            # Isolate TMPDIR inside a space-containing directory with a sibling sentinel so any
            # space-splitting cleanup bug can never affect unrelated directories (B9-01).
            space_tmp = tmp / 'run files'
            space_tmp.mkdir()
            sibling_dir = tmp / 'run'
            sibling_dir.mkdir()
            sibling_sentinel = sibling_dir / 'do-not-delete.txt'
            sibling_sentinel.write_text('keep-me\n', encoding='utf-8')
            iso_env = clean_git_env(TMPDIR=str(space_tmp))
            src = make_disposable_app(tmp / 'FluxMarkdown.app', version='1.6.90', build='90')
            # Equal build (90 == 90) -> MUST fail!
            r_eq = subprocess.run(['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(src), '1.6.90', '90'], env=iso_env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r_eq.returncode, 0)
            # Higher build (95 > 90) -> MUST fail!
            r_hi = subprocess.run(['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(src), '1.6.95', '95'], env=iso_env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r_hi.returncode, 0)
            # Mismatched third component -> MUST fail!
            r_mis = subprocess.run(['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(src), '1.6.88', '89'], env=iso_env, capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r_mis.returncode, 0)
            # Valid strict downgrade (default -> 0.0.89 / 89) -> MUST succeed and verify copy inside isolated space TMPDIR!
            r_ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/test-update-simple.sh'), str(src)], env=iso_env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            m_copy = re.search(r'Copy path:\s+(.+)$', r_ok.stdout, re.MULTILINE)
            self.assertIsNotNone(m_copy)
            copy_app = Path(m_copy.group(1).strip())
            self.assertEqual(copy_app.parent.parent.resolve(), space_tmp.resolve())
            self.assertTrue(copy_app.parent.name.startswith('flux-simple-update-test.'))
            copied_info = plistlib.loads((copy_app / 'Contents/Info.plist').read_bytes())
            self.assertEqual(copied_info['CFBundleVersion'], '89')
            self.assertEqual(copied_info['CFBundleShortVersionString'], '0.0.89')
            self.assertTrue(sibling_sentinel.is_file(), 'Sibling sentinel must remain untouched')

    # MARK: - B8-27: math-reference-geometry.js rejects never-settling target and accepts target settling before deadline

    def test_b8_27_math_reference_geometry_requires_stability_and_positive_bounds(self):
        script_path = ROOT / 'scripts/issue64/math-reference-geometry.js'
        harness = r'''
const fs = require('node:fs');
const body = fs.readFileSync(process.argv[1], 'utf8');
const mode = process.argv[2];
const AsyncFn = Object.getPrototypeOf(async function(){}).constructor;
let now = 0;
let step = 0;
global.performance = { now: () => now };
global.innerHeight = 800;
global.innerWidth = 1280;
global.setTimeout = (fn, ms) => { now += (ms || 0); fn(); return 0; };
global.getComputedStyle = () => ({ display: 'none' });
let clicked = false;
const mathNode = {
  getAttribute: (name) => name === 'data-latex' ? 'a^2+b^2=c^2' : null,
  textContent: 'a2+b2=c2(1)',
};
const target = {
  id: 'eq-1',
  contains: () => false,
};
const formula = {
  querySelector: (sel) => sel === 'mjx-assistive-mml math' ? mathNode : null,
  querySelectorAll: (sel) => sel === 'mjx-container' ? [formula] : [],
  closest: (sel) => sel === '.flux-math-source' ? formula : (sel === 'mjx-container' ? formula : null),
  contains: (el) => el === target || el === formula,
  getBoundingClientRect: () => {
    if (!clicked) return { top: 1500, bottom: 1540, left: 40, right: 240, width: 200, height: 40 };
    step++;
    if (mode === 'never-settles') return { top: 100 + step, bottom: 140 + step, left: 40, right: 240, width: 200, height: 40 };
    if (mode === 'zero-width') return { top: 120, bottom: 160, left: 40, right: 40, width: 0, height: 40 };
    // settles just before deadline
    const top = step < 20 ? 100 + step * 5 : 220;
    return { top, bottom: top + 40, left: 40, right: 240, width: 200, height: 40 };
  },
};
target.closest = (sel) => sel === 'mjx-container' ? formula : null;
const link = {
  hash: '#eq-1',
  getAttribute: (name) => name === 'href' ? '#eq-1' : null,
  contains: () => false,
  click: () => { clicked = true; step = 0; },
};
const rootEl = {
  querySelector: (sel) => sel === 'a.math-reference-link' ? link : null,
  querySelectorAll: (sel) => sel === 'mjx-container' ? [formula] : [],
};
global.document = {
  body: rootEl,
  querySelector: (sel) => rootEl.querySelector(sel),
  querySelectorAll: (sel) => sel === '[id]' ? [target] : rootEl.querySelectorAll(sel),
  getElementById: (id) => id === 'markdown-preview' ? rootEl : (id === 'reading-controls' ? null : (id === 'eq-1' ? target : null)),
};
global.window = { renderMarkdown: async () => { clicked = false; step = 0; } };
(async () => {
  try {
    const out = await (new AsyncFn(body))();
    process.stdout.write(JSON.stringify(out));
  } catch (e) {
    process.stderr.write(String(e.message || e));
    process.exit(42);
  }
})();
'''
        r_move = subprocess.run(['node', '-e', harness, str(script_path), 'never-settles'], capture_output=True, text=True)
        self.assertEqual(r_move.returncode, 42, 'Never-settling formula must fail geometry probe')
        self.assertIn('unstable-geometry-timeout', r_move.stderr)

        r_zero = subprocess.run(['node', '-e', harness, str(script_path), 'zero-width'], capture_output=True, text=True)
        self.assertEqual(r_zero.returncode, 42, 'Zero-width formula must fail geometry probe')
        self.assertIn('non-positive-or-non-finite-geometry', r_zero.stderr)

        r_ok = subprocess.run(['node', '-e', harness, str(script_path), 'settles'], capture_output=True, text=True)
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
        data = json.loads(r_ok.stdout)
        self.assertEqual(len(data['cases']), 3)

    # MARK: - B8-28: Verified 1x1 transparent PNG control has valid chunk CRCs and alpha=0

    def test_b8_28_transparent_png_control_has_valid_crcs_and_zero_alpha(self):
        png = (ROOT / 'Tests/fixtures/images/transparent-1x1-control.png').read_bytes()
        self.assertTrue(png.startswith(b'\x89PNG\r\n\x1a\n'))
        pos = 8
        idat_chunks = []
        width = height = bit_depth = color_type = None
        while pos < len(png):
            length, tag = struct.unpack('>I4s', png[pos:pos + 8])
            data = png[pos + 8:pos + 8 + length]
            stored_crc, = struct.unpack('>I', png[pos + 8 + length:pos + 12 + length])
            computed_crc = zlib.crc32(tag + data) & 0xFFFFFFFF
            self.assertEqual(stored_crc, computed_crc, f'CRC mismatch in chunk {tag!r}')
            if tag == b'IHDR':
                width, height, bit_depth, color_type, _, _, _ = struct.unpack('>IIBBBBB', data)
            elif tag == b'IDAT':
                idat_chunks.append(data)
            pos += 12 + length
        self.assertEqual((width, height, bit_depth, color_type), (1, 1, 8, 6))
        scanline = zlib.decompress(b''.join(idat_chunks))
        self.assertEqual(scanline, b'\x00\x00\x00\x00\x00', 'Expected 1x1 fully transparent RGBA pixel (alpha=0)')

    # MARK: - B8-31: test-install-signing.sh passes with HOME containing '&' (/Users/R&D) and spaces in TMPDIR

    def test_b8_31_install_signing_handles_ampersand_home_and_spaced_tmpdir(self):
        with tempfile.TemporaryDirectory(prefix='flux signing space ') as d:
            env = dict(os.environ, HOME='/Users/R&D', TMPDIR=d)
            res = subprocess.run(['/bin/bash', str(ROOT / 'scripts/test-install-signing.sh')], cwd=ROOT, env=env, capture_output=True, text=True, timeout=45)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)


if __name__ == '__main__':
    unittest.main()
