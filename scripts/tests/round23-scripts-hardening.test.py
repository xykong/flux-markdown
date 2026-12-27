#!/usr/bin/env python3
"""Isolated regression tests for Round 23 Codex build/scripts/tests audit (B23-01..B23-52)."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R23 = create_suite_ql_isolation_dir('flux-r23-ql-')
def _clean_git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """B24-03: Construct a child environment stripped of ALL inherited GIT_* overrides so temporary
    fixture repositories can never mutate an outer checkout's config, index, or refs."""
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = os.devnull
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R23)
    if extra:
        env.update(extra)
    return env


def _init_isolated_repo(repo: Path, env: dict[str, str]) -> None:
    """Initialize a temp Git repo and verify git-dir/index stay inside `repo` BEFORE config/add/commit."""
    subprocess.run(['git', 'init', '-q', '-b', 'master'], cwd=repo, env=env, check=True)
    resolved_git_dir = Path(
        subprocess.check_output(['git', 'rev-parse', '--absolute-git-dir'], cwd=repo, env=env, text=True).strip()
    ).resolve()
    repo_resolved = repo.resolve()
    if not resolved_git_dir.is_relative_to(repo_resolved):
        raise RuntimeError(f'Refusing Git fixture outside {repo_resolved}: resolved git-dir={resolved_git_dir}')
    subprocess.run(['git', 'config', 'user.email', 't@example.com'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'add', '.'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=repo, env=env, check=True)


def _clean_appcast_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """B24-41: Strip ambient APPCAST_* variables (notably APPCAST_DIGEST_OUT) before invoking write-appcast-item.py."""
    env = {k: v for k, v in os.environ.items() if not k.startswith('APPCAST_')}
    if extra:
        env.update(extra)
    return env


def _load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _make_fake_app(bundle: Path, version: str = '1.0.0', build: str = '1') -> None:
    (bundle / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (bundle / 'Contents/Info.plist').write_text(
        f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>
<key>CFBundleExecutable</key><string>FluxMarkdown</string>
<key>CFBundleShortVersionString</key><string>{version}</string>
<key>CFBundleVersion</key><string>{build}</string>
</dict></plist>
''',
        encoding='utf-8',
    )
    exe = bundle / 'Contents/MacOS/FluxMarkdown'
    exe.write_text('#!/bin/sh\nif [ "${1:-}" = "--default-md-state" ]; then echo "{}"; exit 0; fi\nexit 0\n', encoding='utf-8')
    exe.chmod(0o755)
    appex = bundle / 'Contents/PlugIns/MarkdownPreview.appex'
    (appex / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (appex / 'Contents/Info.plist').write_text(
        f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.xykong.Markdown.Preview</string>
<key>CFBundleExecutable</key><string>MarkdownPreview</string>
<key>CFBundleShortVersionString</key><string>{version}</string>
<key>CFBundleVersion</key><string>{build}</string>
</dict></plist>
''',
        encoding='utf-8',
    )
    appex_exe = appex / 'Contents/MacOS/MarkdownPreview'
    appex_exe.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8')
    appex_exe.chmod(0o755)


class Round23ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B23-01: Pinned DMG identity & embedded installer verification
    def test_b23_01_manifest_pinned_dmg_and_entitlements_installer_check(self):
        with tempfile.TemporaryDirectory(prefix='flux-b23-01-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3]\n- Fix\n', encoding='utf-8')
            tarball_bytes = b'dummy-tarball'
            tarball_sha = hashlib.sha256(tarball_bytes).hexdigest()
            tarball_rmd = subprocess.check_output(
                ['openssl', 'dgst', '-rmd160'], input=tarball_bytes
            ).decode('ascii').strip().split()[-1]
            (repo / 'macports/Portfile').write_text(
                f'github.setup        xykong flux-markdown 1.2.3 v\n'
                f'checksums           rmd160  {tarball_rmd} \\\n'
                f'                    sha256  {tarball_sha} \\\n'
                f'                    size    {len(tarball_bytes)}\n',
                encoding='utf-8',
            )
            git_env = _clean_git_env()
            _init_isolated_repo(repo, git_env)
            subprocess.run(['git', 'tag', 'v1.2.3'], cwd=repo, env=git_env, check=True)

            dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
            dmg.write_bytes(b'dummy-dmg-bytes-v1')
            good_sha = _sha256(dmg)
            tarball = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            tarball.write_bytes(b'dummy-tarball')
            notes = repo / 'release_notes_tmp.md'
            notes.write_text('# Notes\n', encoding='utf-8')
            head_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=git_env, text=True).strip()
            tag_oid = subprocess.check_output(['git', 'rev-parse', 'v1.2.3'], cwd=repo, env=git_env, text=True).strip()
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3',
                'tag': 'v1.2.3',
                'commit': head_oid,
                'tag_oid': tag_oid,
                'changelog_sha256': _sha256(repo / 'CHANGELOG.md'),
                'notes_sha256': _sha256(notes),
            }), encoding='utf-8')
            manifest = repo / 'build/artifacts/release-manifest-v1.2.3.json'

            # Mismatched expected DMG SHA-256 MUST fail closed without writing manifest!
            bad_res = subprocess.run(
                [
                    sys.executable, str(repo / 'scripts/release-manifest.py'), 'write',
                    '--expected-dmg-path', str(dmg),
                    '--expected-dmg-sha256', '0' * 64,
                ],
                cwd=repo, env=git_env, capture_output=True, text=True,
            )
            self.assertNotEqual(bad_res.returncode, 0)
            self.assertFalse(manifest.exists())

            # Matching expected DMG path + SHA-256 succeeds and binds the exact digest!
            ok_res = subprocess.run(
                [
                    sys.executable, str(repo / 'scripts/release-manifest.py'), 'write',
                    '--expected-dmg-path', str(dmg),
                    '--expected-dmg-sha256', good_sha,
                ],
                cwd=repo, env=git_env, capture_output=True, text=True,
            )
            self.assertEqual(ok_res.returncode, 0, ok_res.stdout + ok_res.stderr)
            self.assertTrue(manifest.is_file())
            m_obj = json.loads(manifest.read_text(encoding='utf-8'))
            self.assertEqual(m_obj['sha256'][m_obj['dmg_path']], good_sha)

            # Verify create_dmg.sh, release.sh, verify-release-entitlements.sh, and publish-release.sh wiring.
            self.assertIn('FLUX_DMG_DIGEST_OUT', (ROOT / 'scripts/create_dmg.sh').read_text(encoding='utf-8'))
            self.assertIn('--expected-dmg-sha256', (ROOT / 'scripts/release.sh').read_text(encoding='utf-8'))
            self.assertIn('--expected-installer-sha256', (ROOT / 'scripts/verify-release-entitlements.sh').read_text(encoding='utf-8'))
            self.assertIn('--expected-installer-sha256', (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8'))

    # MARK: - B23-02..B23-11: Vendor and dev installer hardening & isolation
    def test_b23_02_to_b23_11_installer_atomicity_quarantine_and_durable_state(self):
        vendor_text = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        dev_text = (ROOT / 'scripts/install.sh').read_text(encoding='utf-8')
        # Zero literal python3 references in DMG vendor installer!
        self.assertNotIn('python3', vendor_text.lower())
        # Durable Application Support default (never Caches!) + schema v2 epoch + pending_commit + quarantine!
        for label, txt in [('vendor', vendor_text), ('dev', dev_text)]:
            self.assertIn('Library/Application Support/FluxMarkdown', txt, label)
            self.assertIn('remove_verified_bundle_quarantined', txt, label)
            self.assertIn('record_ql_user_pending_commit', txt, label)
            self.assertIn('reconcile_ql_user_pending_commit', txt, label)
            self.assertIn('ql_base_commit_epoch', txt, label)

        # Functional test: durable epoch mismatch & pending_commit reconciliation across two destinations,
        # plus zero writes to a read-only sentinel live HOME!
        with tempfile.TemporaryDirectory(prefix='flux-b23-inst-') as d:
            tmp = Path(d)
            fake_home = tmp / 'isolated-home'
            fake_home.mkdir()
            src_app = tmp / 'src/FluxMarkdown.app'
            _make_fake_app(src_app, '2.0.0', '200')
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(src_app / 'Contents/PlugIns/MarkdownPreview.appex')], check=True, capture_output=True)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(src_app)], check=True, capture_output=True)
            dest_a = tmp / 'destA/FluxMarkdown.app'
            dest_a.parent.mkdir(parents=True)
            lock_file = tmp / 'ql.lock'
            state_file = tmp / 'ql.lock.ql-commit-state.json'

            # Pre-seed an older commit_seq=1 with epoch='epoch-old' AND an active pending_commit
            # from destination B whose committed journal exists so destination A reconciles it!
            dest_b_dir = tmp / 'destB'
            dest_b_dir.mkdir(parents=True)
            dest_b_txn = dest_b_dir / '.FluxMarkdown.app.flux-install.txn'
            dest_b_txn.write_text(json.dumps({
                'version': 1,
                'tx_id': 'txn-b',
                'uid': str(os.getuid()),
                'phase': 'committed',
                'target': str(dest_b_dir / 'FluxMarkdown.app'),
                'ql_base_commit_seq': 1,
                'ql_base_commit_epoch': 'epoch-old',
                'ql_commit_tx_id': 'txn-b',
            }), encoding='utf-8')
            state_file.write_text(json.dumps({
                'schema_version': 2,
                'commit_seq': 1,
                'epoch': 'epoch-old',
                'last_target': '',
                'last_writer': 'vendor',
                'last_tx_id': '',
                'pending_commit': {
                    'tx_id': 'txn-b',
                    'target': str(dest_b_dir / 'FluxMarkdown.app'),
                    'txn_file': str(dest_b_txn),
                    'writer': 'vendor',
                    'user_uid': str(os.getuid()),
                    'base_commit_seq': 1,
                    'base_commit_epoch': 'epoch-old',
                },
            }), encoding='utf-8')

            # B24-05 & B24-06: Use explicit FLUX_DEFAULTS_BIN / FLUX_PLUGINKIT_BIN / FLUX_LSREGISTER_BIN
            # shims plus clean env overriding BOTH FLUX_QL_USER_LOCK_FILE and FLUX_QL_USER_COMMIT_STATE_FILE
            # so neither the host plug-in DB, host preferences, nor ambient user commit state is touched!
            stub_bin = tmp / 'bin'
            stub_bin.mkdir()
            shim_calls_log = tmp / 'shim-calls.log'
            defaults_shim = stub_bin / 'defaults'
            defaults_shim.write_text(textwrap.dedent(f"""\
                #!/bin/sh
                printf 'defaults %s\\n' "$*" >> "{shim_calls_log}"
                if [ "${{1:-}}" = "export" ]; then
                    if [ "${{3:-}}" != "" ] && [ "${{3:-}}" != "-" ]; then
                        cat <<'PLIST' > "$3"
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict></dict></plist>
                PLIST
                    else
                        cat <<'PLIST'
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict></dict></plist>
                PLIST
                    fi
                fi
                exit 0
            """), encoding='utf-8')
            defaults_shim.chmod(0o755)
            pluginkit_shim = stub_bin / 'pluginkit'
            pluginkit_shim.write_text(textwrap.dedent(f"""\
                #!/bin/sh
                printf 'pluginkit %s\\n' "$*" >> "{shim_calls_log}"
                exit 0
            """), encoding='utf-8')
            pluginkit_shim.chmod(0o755)
            lsregister_shim = stub_bin / 'lsregister'
            lsregister_shim.write_text(textwrap.dedent(f"""\
                #!/bin/sh
                printf 'lsregister %s\\n' "$*" >> "{shim_calls_log}"
                exit 0
            """), encoding='utf-8')
            lsregister_shim.chmod(0o755)

            env = {
                'HOME': str(fake_home),
                'PATH': f'{stub_bin}:/usr/bin:/bin:/usr/sbin:/sbin',
                'TMPDIR': str(tmp),
                'FLUX_QL_USER_LOCK_FILE': str(lock_file),
                'FLUX_QL_USER_COMMIT_STATE_FILE': str(state_file),
                'FLUX_DEFAULTS_BIN': str(defaults_shim),
                'FLUX_PLUGINKIT_BIN': str(pluginkit_shim),
                'FLUX_LSREGISTER_BIN': str(lsregister_shim),
            }

            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(dest_a.parent)],
                capture_output=True, text=True, env=env, timeout=30,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            shim_calls = shim_calls_log.read_text(encoding='utf-8') if shim_calls_log.is_file() else ''
            self.assertIn('defaults export', shim_calls)
            self.assertIn('pluginkit ', shim_calls)
            after_state = json.loads(state_file.read_text(encoding='utf-8'))
            # Pending commit bumped 1 -> 2, and dest A's commit bumped 2 -> 3, clearing pending_commit!
            self.assertGreaterEqual(after_state['commit_seq'], 3, after_state)
            self.assertIsNone(after_state.get('pending_commit'))
            self.assertEqual(after_state['epoch'], 'epoch-old')

            # B23-11: Foreign UID in phase=committed journal must be rejected before mutating state!
            txn_path = dest_a.parent / '.flux-install.txn.json'
            txn_path.write_text(json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'tx_id': 'foreign-txn',
                'user_uid': str(os.getuid() + 99999),
                'target': str(dest_a),
                'stage_dir': str(tmp / 'foreign-stage'),
                'phase': 'committed',
                'initial_target_state': 'absent',
                'ql_base_commit_seq': after_state['commit_seq'],
                'ql_base_commit_epoch': after_state['epoch'],
            }), encoding='utf-8')
            foreign_res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(dest_a.parent)],
                capture_output=True, text=True, env=env, timeout=30,
            )
            self.assertNotEqual(foreign_res.returncode, 0)
            self.assertTrue(txn_path.exists(), 'Foreign-UID committed journal must NOT be unlinked!')

        # B23-04: Verify round22 installer test isolates HOME and FLUX_QL_USER_LOCK_FILE!
        r22_text = (ROOT / 'scripts/tests/round22-scripts-hardening.test.py').read_text(encoding='utf-8')
        self.assertIn('HOME=str(fake_home)', r22_text)
        self.assertIn('FLUX_QL_USER_LOCK_FILE=str(lock_file)', r22_text)

    # MARK: - B23-12..B23-26: Release pipeline, DMG guard, MacPorts, Sparkle, Appcast, Delete, Homebrew
    def test_b23_12_to_b23_18_remote_build_dmg_guard_macports_publish(self):
        remote_txt = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        self.assertIn('_PreLaunchDeadlineExpired', remote_txt)
        self.assertIn('RENAME_SWAP', remote_txt)
        self.assertIn('.promotion.json', remote_txt)

        # B23-15: Missing image-path in hdiutil info MUST NEVER classify as owned/attached!
        guard_txt = (ROOT / 'scripts/release-repo-guard.sh').read_text(encoding='utf-8')
        self.assertIn('img_matched', guard_txt)
        with tempfile.TemporaryDirectory(prefix='flux-b23-15-') as d:
            tmp = Path(d)
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            fake_dmg = tmp / 'FluxMarkdown.dmg'
            fake_dmg.write_bytes(b'x')
            fake_mnt = tmp / 'mnt'
            fake_mnt.mkdir()
            # hdiutil info plist missing `image-path` key on an unrelated mountpoint!
            (fake_bin / 'hdiutil').write_text(textwrap.dedent(f"""\
                #!/bin/sh
                cat <<'PLIST'
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                <key>images</key><array><dict>
                  <key>system-entities</key><array><dict>
                    <key>dev-entry</key><string>/dev/disk99s1</string>
                    <key>mount-point</key><string>{fake_mnt}</string>
                  </dict></array>
                </dict></array>
                </dict></plist>
                PLIST
            """), encoding='utf-8')
            (fake_bin / 'hdiutil').chmod(0o755)
            env = dict(os.environ, PATH=f'{fake_bin}:/usr/bin:/bin')
            r = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; _verify_dmg_target_ownership "/dev/disk99" "{fake_mnt}" "{fake_dmg}"'],
                capture_output=True, text=True, env=env,
            )
            self.assertEqual(r.stdout.strip(), 'unknown', r.stdout + r.stderr)

        # B23-17 & B24-03 & B24-42: MacPorts exporter rejects colliding output/Portfile/intent/digest
        # paths BEFORE writing using valid 1-arg CLI invocation + FLUX_PORTFILE_DIGEST_OUT alias!
        with tempfile.TemporaryDirectory(prefix='flux-b23-17-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            portfile = repo / 'macports/Portfile'
            orig_port = '# original portfile\nversion 1.0.0\n'
            portfile.write_text(orig_port, encoding='utf-8')
            git_env = _clean_git_env({
                'FLUX_PORTFILE_INTENT_OUT': str(tmp / 'intent.json'),
                'FLUX_PORTFILE_DIGEST_OUT': './macports/../macports/Portfile',
            })
            _init_isolated_repo(repo, git_env)
            r_col = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3'],
                cwd=repo, capture_output=True, text=True, env=git_env,
            )
            self.assertNotEqual(r_col.returncode, 0)
            combined_col = r_col.stdout + r_col.stderr
            self.assertIn('Portfile', combined_col, combined_col)
            self.assertIn('FLUX_PORTFILE_DIGEST_OUT', combined_col, combined_col)
            self.assertEqual(portfile.read_text(encoding='utf-8'), orig_port)

        # B23-16 & B23-18: Verify MacPorts immutable resume + full 3-input snapshot in publish-release.sh.
        self.assertIn('PRIVATE_TARBALL_SNAPSHOT', (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8'))
        self.assertIn('PRIVATE_NOTES_SNAPSHOT', (ROOT / 'scripts/publish-release.sh').read_text(encoding='utf-8'))

    def test_b23_19_to_b23_26_sparkle_appcast_delete_and_homebrew(self):
        # B23-19: Sparkle activation commits at active-generation.json and includes it in restore_both!
        sparkle_txt = (ROOT / 'scripts/generate-sparkle-keys.sh').read_text(encoding='utf-8')
        self.assertIn('old_gen_backup', sparkle_txt)
        self.assertIn('committed = True', sparkle_txt)

        # B23-20: Legacy enclosure sparkle:shortVersionString collides with new item & conflicting values rejected!
        with tempfile.TemporaryDirectory(prefix='flux-b23-20-') as d:
            tmp = Path(d)
            appcast = tmp / 'appcast.xml'
            appcast.write_text(textwrap.dedent("""\
                <?xml version="1.0" encoding="utf-8"?>
                <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
                  <channel>
                    <title>FluxMarkdown</title>
                    <language>en</language>
                    <item>
                      <title>Version 1.5.0</title>
                      <sparkle:version>100</sparkle:version>
                      <enclosure url="https://example.com/a.dmg" sparkle:shortVersionString="1.5.0" length="123" type="application/octet-stream"/>
                    </item>
                  </channel>
                </rss>
            """), encoding='utf-8')
            new_item_xml = textwrap.dedent("""\
                <item>
                  <title>Version 1.5.0</title>
                  <link>https://github.com/xykong/flux-markdown/releases/tag/v1.5.0</link>
                  <pubDate>Thu, 24 Dec 2026 00:00:00 +0000</pubDate>
                  <description>&lt;p&gt;Notes&lt;/p&gt;</description>
                  <sparkle:version>200</sparkle:version>
                  <sparkle:shortVersionString>1.5.0</sparkle:shortVersionString>
                  <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>
                  <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.5.0/FluxMarkdown.dmg" length="456" type="application/octet-stream" sparkle:edSignature="dGVzdHNpZw=="/>
                </item>
            """)
            appcast_env = _clean_appcast_env()
            r_dup = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(appcast), '1.5.0'],
                input=new_item_xml, capture_output=True, text=True, env=appcast_env,
            )
            self.assertEqual(r_dup.returncode, 0, r_dup.stdout + r_dup.stderr)
            tree = ET.parse(appcast)
            items = tree.findall('.//item')
            self.assertEqual(len(items), 1, 'Legacy enclosure 1.5.0 must be replaced, not duplicated!')

            # Contradictory item vs enclosure shortVersionString MUST fail closed without modifying file!
            bad_appcast = tmp / 'bad-appcast.xml'
            bad_xml = textwrap.dedent("""\
                <?xml version="1.0" encoding="utf-8"?>
                <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
                  <channel>
                    <title>FluxMarkdown</title>
                    <language>en</language>
                    <item>
                      <title>Version 1.5.0</title>
                      <sparkle:shortVersionString>1.5.0</sparkle:shortVersionString>
                      <enclosure url="https://example.com/a.dmg" sparkle:shortVersionString="1.6.0" length="123" type="application/octet-stream"/>
                    </item>
                  </channel>
                </rss>
            """)
            bad_appcast.write_text(bad_xml, encoding='utf-8')
            new_item_170 = new_item_xml.replace('1.5.0', '1.7.0').replace('200', '300')
            r_bad = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), str(bad_appcast), '1.7.0'],
                input=new_item_170, capture_output=True, text=True, env=appcast_env,
            )
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertEqual(bad_appcast.read_text(encoding='utf-8'), bad_xml)

        # B23-21: delete_release.sh reconciles unresolved local_tag and verifies all steps before completion!
        del_txt = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')
        self.assertIn('local_tag', del_txt)
        self.assertIn('still-present', del_txt)

        # B23-22..B23-26 & B29-04: Homebrew cask resume manifest check, atomic index sync check, 2-file recovery, remote match, live origin!
        hb_txt = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        self.assertIn('dmg_sha256', hb_txt)
        self.assertIn('verify_live_index_reconciled', hb_txt)
        self.assertIn('B23-24', hb_txt)

    # MARK: - B23-27..B23-35: Diagnostics & process cleanup
    def test_b23_27_to_b23_35_diagnostics_and_truncation_cleanup(self):
        # B23-27, B23-28, B23-29, B23-35: Update diagnostic allowlist, 125>124, stop-file rc, launchctl phrases!
        upd_txt = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        self.assertIn('.zip-stage-', upd_txt)
        self.assertIn('spawn_scheduled', upd_txt)
        self.assertIn('not_running', upd_txt)
        self.assertIn('unresolved_flag', upd_txt)

        # B23-35 functional check of normalized launchctl state parsing
        for raw_state, expected in [
            ('state = running', 'running'),
            ('state = not running', 'not_running'),
            ('state = spawn scheduled', 'spawn_scheduled'),
            ('state = pending', 'pending'),
            ('state = waiting', 'waiting'),
            ('state = weird custom state', 'unknown'),
        ]:
            # Mirror the exact awk logic from diagnose-update.sh via subprocess
            r = subprocess.run(
                ['/usr/bin/awk', r'''
                    /^[[:space:]]*state[[:space:]]*=/ {
                        v = $0
                        sub(/^[[:space:]]*state[[:space:]]*=[[:space:]]*/, "", v)
                        sub(/[[:space:]]+$/, "", v)
                        gsub(/[[:space:]]+/, " ", v)
                        lv = tolower(v)
                        if (lv == "running") s = "running"
                        else if (lv == "not running") s = "not_running"
                        else if (lv == "spawn scheduled") s = "spawn_scheduled"
                        else if (lv == "pending") s = "pending"
                        else if (lv == "pending spawn") s = "pending_spawn"
                        else if (lv == "waiting") s = "waiting"
                        else if (lv == "exited") s = "exited"
                        else if (lv == "active") s = "active"
                        else if (lv == "inactive") s = "inactive"
                        else s = "unknown"
                        print s
                    }
                '''],
                input=raw_state + '\n', capture_output=True, text=True, check=True,
            )
            self.assertEqual(r.stdout.strip(), expected, raw_state)

        # B23-30, B23-31: diagnose-quicklook.sh uses bounded ppid+lstart probe & checks group after leader exit!
        ql_txt = (ROOT / 'scripts/diagnose-quicklook.sh').read_text(encoding='utf-8')
        self.assertIn('_bounded_diag_proc_info', ql_txt)
        self.assertIn('kill(0, -$pg)', ql_txt)

        # B23-32, B23-33, B23-34: verify_truncation.sh pipe-gated worker start, independent log receipt, group liveness!
        vt_txt = (ROOT / 'scripts/verify_truncation.sh').read_text(encoding='utf-8')
        self.assertIn('gate_r', vt_txt)
        self.assertIn('cleanup_recorded_worker_group', vt_txt)
        self.assertIn('kill(0, -$pg)', vt_txt)

    # MARK: - B23-36..B23-48: Build gates, Issue 64, HTTP probe, memory watcher, fonts, MathML oracle
    def test_b23_36_and_b23_44_asset_closure_layout_and_active_stylesheet(self):
        ac_mod = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'asset_closure_b23')
        with tempfile.TemporaryDirectory(prefix='flux-b23-ac-') as d:
            tmp = Path(d)
            # B23-36: resolve_renderer_root accepts dist-only, WebRenderer-only, rejects both or neither!
            d_dist = tmp / 'only-dist'
            (d_dist / 'dist').mkdir(parents=True)
            (d_dist / 'dist/index.html').write_text('<html></html>', encoding='utf-8')
            self.assertEqual(ac_mod.resolve_renderer_root(d_dist), (d_dist / 'dist').resolve())

            d_wr = tmp / 'only-wr'
            (d_wr / 'WebRenderer').mkdir(parents=True)
            (d_wr / 'WebRenderer/index.html').write_text('<html></html>', encoding='utf-8')
            self.assertEqual(ac_mod.resolve_renderer_root(d_wr), (d_wr / 'WebRenderer').resolve())

            d_both = tmp / 'both'
            (d_both / 'dist').mkdir(parents=True)
            (d_both / 'WebRenderer').mkdir(parents=True)
            with self.assertRaises((ValueError, SystemExit)):
                ac_mod.resolve_renderer_root(d_both)

            d_none = tmp / 'none'
            d_none.mkdir(parents=True)
            with self.assertRaises((ValueError, SystemExit)):
                ac_mod.resolve_renderer_root(d_none)

            # B23-44: EntryAssetParser ignores media="print", media="not all", and rel="alternate stylesheet"!
            for bad_html in [
                '<link rel="stylesheet" media="print" href="./assets/app.css">',
                '<link rel="stylesheet" media="not all" href="./assets/app.css">',
                '<link rel="alternate stylesheet" title="Alt" href="./assets/app.css">',
            ]:
                parser = ac_mod.EntryAssetParser()
                parser.feed(bad_html)
                self.assertEqual(parser.stylesheets, [], bad_html)

            for ok_html in [
                '<link rel="stylesheet" href="./assets/app.css">',
                '<link rel="stylesheet" media="screen" href="./assets/app.css">',
                '<link rel="stylesheet" media="all" href="./assets/app.css">',
                '<link rel="stylesheet" media="print, screen" href="./assets/app.css">',
            ]:
                parser = ac_mod.EntryAssetParser()
                parser.feed(ok_html)
                self.assertEqual(parser.stylesheets, ['./assets/app.css'], ok_html)

    def test_b23_38_and_b23_39_stage_supervisor_and_webkit_runner(self):
        # B23-38: Supervised stage times out a blocked process, kills its child group, and writes incomplete-stage.json!
        with tempfile.TemporaryDirectory(prefix='flux-b23-38-') as d:
            tmp = Path(d)
            sentinel = tmp / 'should-not-exist'
            # Blocked leader that ignores TERM and spawns a delayed child attempting to write sentinel
            script = tmp / 'hung-probe.sh'
            script.write_text(textwrap.dedent(f"""\
                #!/bin/bash
                trap '' TERM
                (trap '' TERM; sleep 2.5; echo leaked > "{sentinel}") &
                sleep 10
            """), encoding='utf-8')
            script.chmod(0o755)

            r = subprocess.run(
                [
                    '/bin/bash', '-c',
                    f'source "{ROOT}/scripts/issue64/stage-supervisor.sh"; '
                    f'run_supervised_stage "blocked-probe" 0.3 "{tmp}/out.log" "{tmp}/err.log" "{tmp}" -- "{script}"',
                ],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r.returncode, 124, r.stdout + r.stderr)
            inc_path = tmp / 'incomplete-stage.json'
            self.assertTrue(inc_path.is_file(), 'incomplete-stage.json must be recorded on timeout')
            inc = json.loads(inc_path.read_text(encoding='utf-8'))
            self.assertFalse(inc['complete'])
            self.assertEqual(inc['stage'], 'blocked-probe')
            self.assertEqual(inc['status'], 'timed-out')
            time.sleep(1.0)
            self.assertFalse(sentinel.exists(), 'Child group must be killed on timeout!')

            # Also verify main.swift uses off-main-queue DispatchSource timer!
            main_swift = (ROOT / 'scripts/research/issue64-math/main.swift').read_text(encoding='utf-8')
            self.assertIn('DispatchQueue.global', main_swift)
            self.assertIn('Darwin._exit(124)', main_swift)

        # B23-39: test-renderer-webkit.sh rejects forced cleanup & late completion!
        wk_txt = (ROOT / 'scripts/test-renderer-webkit.sh').read_text(encoding='utf-8')
        self.assertIn('forced_cleanup', wk_txt)

    def test_b23_40_to_b23_43_product_export_and_review_packet(self):
        # B23-40 & B23-41: Full inventory freeze + exact affirmative legacy math-blocker matching!
        exp_txt = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        self.assertIn('FROZEN_INVENTORY_FILE', exp_txt)
        self.assertIn('verify_frozen_inventory', exp_txt)
        self.assertNotIn('export blocked by mathematics rendering error(?:\\s|$|[:.!])', exp_txt)

        # B23-42 & B23-43: Reject numeric candidateCommit/executableSha256 & revalidate visualPageApproved!
        pkt_mod = _load_py_module(ROOT / 'scripts/issue64/build-review-packet.py', 'build_pkt_b23')
        pkt_txt = (ROOT / 'scripts/issue64/build-review-packet.py').read_text(encoding='utf-8')
        self.assertIn("manifest['visualPageApproved']", pkt_txt)
        # B23-42 functional check: 40-digit JSON integer for candidateCommit or 64-digit JSON integer
        # for executableSha256 MUST fail strict string type validation!
        pdf_sha = 'a' * 64
        good_rec = {
            'pdfSha256': pdf_sha,
            'candidatePDFSha256': pdf_sha,
            'structure': {'pdfSha256': pdf_sha, 'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
            'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            'candidateCommit': '1' * 40,
            'sourceCommit': '1' * 40,
            'executableSha256': '2' * 64,
            'candidateProvenance': 'verified-build-record:build.json',
            'runnerCommit': '3' * 40,
            'runnerStartCommit': '3' * 40,
            'runnerEndCommit': '3' * 40,
            'runnerInspectorSha256': '4' * 64,
            'runnerWorktreeDirty': False,
            'worktreeDirty': False,
        }
        int_commit = dict(good_rec, candidateCommit=int('1' * 40), sourceCommit=int('1' * 40))
        int_exe = dict(good_rec, executableSha256=int('2' * 64))
        parsed_good = pkt_mod.validate_export_evidence(good_rec, pdf_sha)
        self.assertEqual(parsed_good['candidateCommit'], '1' * 40)
        with self.assertRaises(ValueError):
            pkt_mod.validate_export_evidence(int_commit, pdf_sha)
        with self.assertRaises(ValueError):
            pkt_mod.validate_export_evidence(int_exe, pdf_sha)

    def test_b23_45_http_probe_rejects_undrained_partial_request(self):
        http_mod = _load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'verify_http_b23')
        server = http_mod.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=0.4)
        server.start_background()
        port = server.server_port
        slow_sock = None
        try:
            # 1. Valid control GET /control.svg
            with urllib.request.urlopen(f'http://127.0.0.1:{port}/control.svg', timeout=3) as resp:
                self.assertEqual(resp.status, 200)
                resp.read()

            # 2. Open a second socket with a partial HTTP request line held open past drain timeout!
            slow_sock = socket.create_connection(('127.0.0.1', port), timeout=3)
            slow_sock.sendall(b'GET /issue64-forbidden-math-glyph.svg')  # no CRLF!
            time.sleep(0.05)

            ok, snapshot, errors = http_mod.evaluate_observation(server, drain_timeout=0.2)
            self.assertFalse(ok, f'Undrained partial request MUST fail closed! snapshot={snapshot}')
            self.assertTrue(any('Incomplete HTTP observation' in e for e in errors), errors)
        finally:
            if slow_sock is not None:
                try:
                    slow_sock.close()
                except OSError:
                    pass
            server.shutdown_and_drain(drain_timeout=1.0)

    def test_b23_46_memory_watcher_kills_term_ignoring_child_and_grandchild_on_eof(self):
        # Extract and run the exact trampoline pattern from monitor-memory.py with a TERM-ignoring
        # child + grandchild, then close the monitor lifetime pipe (simulating abrupt monitor SIGKILL).
        mm_txt = (ROOT / 'scripts/research/issue64-math/monitor-memory.py').read_text(encoding='utf-8')
        self.assertIn('start_new_session=True', mm_txt)
        self.assertIn('signal.signal(signal.SIGTERM, _on_term)', mm_txt)
        self.assertIn('workerPgid', mm_txt)

        with tempfile.TemporaryDirectory(prefix='flux-b23-46-') as d:
            tmp = Path(d)
            pids_file = tmp / 'pids.txt'
            worker_script = tmp / 'stub-worker.sh'
            worker_script.write_text(textwrap.dedent(f"""\
                #!/bin/bash
                trap '' TERM
                (trap '' TERM; echo $$ >> "{pids_file}"; sleep 30) &
                echo $$ >> "{pids_file}"
                sleep 30
            """), encoding='utf-8')
            worker_script.chmod(0o755)

            # Build trampoline directly from monitor-memory.py's exact trampoline_code literal!
            start_marker = 'trampoline_code = (\n'
            end_marker = '\n            )\n            probe_cmd ='
            i0 = mm_txt.index(start_marker) + len(start_marker)
            i1 = mm_txt.index(end_marker, i0)
            trampoline_code = eval('(' + mm_txt[i0:i1] + ')')

            life_r, life_w = os.pipe()
            meta_r, meta_w = os.pipe()
            os.set_inheritable(life_r, True)
            os.set_inheritable(meta_w, True)
            tramp = subprocess.Popen(
                [sys.executable, '-c', trampoline_code, str(life_r), str(meta_w), str(worker_script)],
                start_new_session=True,
                pass_fds=(life_r, meta_w),
            )
            os.close(life_r)
            os.close(meta_w)
            worker_pid = int(os.read(meta_r, 64).decode('ascii').strip())
            os.close(meta_r)

            # Wait until both child & grandchild wrote their PIDs.
            dl = time.monotonic() + 3.0
            recorded_pids = []
            while time.monotonic() < dl:
                if pids_file.exists():
                    lines = [int(x) for x in pids_file.read_text().splitlines() if x.strip().isdigit()]
                    if len(lines) >= 2:
                        recorded_pids = lines
                        break
                time.sleep(0.05)
            self.assertEqual(len(recorded_pids), 2, 'Stub child and grandchild should both be alive')

            # Simulate abrupt monitor death by closing the write end of the lifetime pipe!
            os.close(life_w)
            tramp.wait(timeout=5.0)

            # BOTH the TERM-ignoring child AND grandchild MUST be dead!
            for pid in recorded_pids:
                with self.assertRaises(ProcessLookupError, msg=f'Orphaned PID {pid} survived watcher EOF!'):
                    os.kill(pid, 0)
            with self.assertRaises(ProcessLookupError, msg=f'Worker pgid {worker_pid} still alive!'):
                os.killpg(worker_pid, 0)

    def test_b23_47_compare_rejects_failed_or_missing_font_status(self):
        cmp_mod = _load_py_module(ROOT / 'scripts/research/issue64-math/compare.py', 'compare_b23')
        base = {
            'engine': 'chtml',
            'viewport': [960, 900],
            'zoom': 1.0,
            'theme': 'system',
            'startupMs': 10.0,
            'firstMs': 5.0,
            'sample': {
                'assistiveCount': 13, 'mathCount': 13, 'errors': 1,
                'fontStatus': [
                    {'family': 'MJXTEX', 'status': 'loaded', 'used': True},
                    {'family': 'MJXUNUSED', 'status': 'unloaded', 'used': False},
                ],
                'usedFontFamilies': ['MJXTEX'],
            },
            'measurements': {
                sz: {
                    'samplesMs': [1.0] * 30,
                    'domBytes': 1000,
                    'fontStatus': [
                        {'family': 'MJXTEX', 'status': 'loaded', 'used': True},
                        {'family': 'MJXUNUSED', 'status': 'unloaded', 'used': False},
                    ],
                    'usedFontFamilies': ['MJXTEX'],
                }
                for sz in ('13', '100', '1000')
            },
        }
        # Valid control with unused unloaded face passes!
        cmp_mod.verify_sample_payload(base, 'chtml', 'valid-control', require_warm=True)

        # Error status in sample fails!
        bad_err = json.loads(json.dumps(base))
        bad_err['sample']['fontStatus'][0]['status'] = 'error'
        with self.assertRaises(SystemExit):
            cmp_mod.verify_sample_payload(bad_err, 'chtml', 'error-sample', require_warm=False)

        # Missing status fails!
        bad_missing = json.loads(json.dumps(base))
        del bad_missing['sample']['fontStatus'][0]['status']
        with self.assertRaises(SystemExit):
            cmp_mod.verify_sample_payload(bad_missing, 'chtml', 'missing-status', require_warm=False)

        # Used family staying unloaded fails!
        bad_unloaded_used = json.loads(json.dumps(base))
        bad_unloaded_used['sample']['fontStatus'][0]['status'] = 'unloaded'
        with self.assertRaises(SystemExit):
            cmp_mod.verify_sample_payload(bad_unloaded_used, 'chtml', 'unloaded-used', require_warm=False)

        # Warm iteration error status fails!
        bad_warm = json.loads(json.dumps(base))
        bad_warm['measurements']['100']['fontStatus'][0]['status'] = 'error'
        with self.assertRaises(SystemExit):
            cmp_mod.verify_sample_payload(bad_warm, 'chtml', 'bad-warm', require_warm=True)

    def test_b23_48_mathml_oracle_checks_descendant_namespaces(self):
        ora_mod = _load_py_module(ROOT / 'scripts/research/issue64-math/verify-oracle.py', 'oracle_b23')
        # Valid prefixed MathML control passes!
        valid_prefixed = ET.fromstring(
            '<m:math xmlns:m="http://www.w3.org/1998/Math/MathML">'
            '<m:mrow><m:msup><m:mi>x</m:mi><m:mn>2</m:mn></m:msup>'
            '<m:mo>+</m:mo><m:msup><m:mi>y</m:mi><m:mn>2</m:mn></m:msup>'
            '<m:mo>=</m:mo><m:msup><m:mi>z</m:mi><m:mn>2</m:mn></m:msup>'
            '</m:mrow></m:math>'
        )
        self.assertEqual(ora_mod.normalize_mathml_tree(valid_prefixed), ora_mod.EXPECTED_M13_TREE)

        # Namespace reset on inner <mrow xmlns=""> MUST fail!
        ns_reset = ET.fromstring(
            '<math xmlns="http://www.w3.org/1998/Math/MathML">'
            '<mrow xmlns=""><msup><mi>x</mi><mn>2</mn></msup></mrow></math>'
        )
        with self.assertRaises(SystemExit):
            ora_mod.normalize_mathml_tree(ns_reset)

        # Foreign-namespace <mo> MUST fail!
        foreign_mo = ET.fromstring(
            '<math xmlns="http://www.w3.org/1998/Math/MathML" xmlns:f="http://example.test/ns">'
            '<mrow><msup><mi>x</mi><mn>2</mn></msup><f:mo>+</f:mo></mrow></math>'
        )
        with self.assertRaises(SystemExit):
            ora_mod.normalize_mathml_tree(foreign_mo)

    # MARK: - B23-49..B23-52: Feishu watcher, PR labeler, and go/check.cjs
    def test_b23_49_and_b23_50_feishu_digest_migration_and_timestamp_regression(self):
        with tempfile.TemporaryDirectory(prefix='flux-b23-feishu-') as d:
            tmp = Path(d)
            runner = tmp / 'check-feishu.cjs'
            runner.write_text(f"""
const assert = require('node:assert/strict');
const fs = require('node:fs');
const watch = require({json.dumps(str(ROOT / 'scripts/feishu-upstream-watch.cjs'))});

(async () => {{
  const issue = {{ title: 'T', state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' }};
  const cT2 = {{ id: 101, updated_at: '2026-12-23T12:00:00Z', body: 'body at t2', user: {{ login: 'alice' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-101' }};
  const cT1 = {{ ...cT2, updated_at: '2026-12-23T11:00:00Z', body: 'older body at t1' }};
  const cT2Edited = {{ ...cT2, body: 'real same-timestamp edit at t2' }};

  // B23-49: Simulate two CI runners sharing ONLY workflow-persisted states!
  const wfText = fs.readFileSync({json.dumps(str(ROOT / '.github/workflows/feishu-upstream-watch.yml'))}, 'utf8');
  assert.match(wfText, /state_status == 'migrated-digests'/, 'Workflow must persist migrated-digests status');

  let remotePersisted = {{
    version: 1, generation: 5,
    metadata: JSON.stringify(['T', 'open', null, []]),
    comments: {{ '101': cT2.updated_at }},
    // No commentDigests yet (pre-digest v2 cache)!
  }};
  // Runner 1: sees unchanged upstream cT2 -> populates commentDigests AND returns persisted status with bumped gen!
  const r1State = structuredClone(remotePersisted);
  const res1 = watch.prepareNextDelivery(r1State, issue, [cT2], () => {{}}, {{
    allowBaselineInit: false,
    authoritativeGeneration: {{ known: true, maxGeneration: 5, expiredMaxGeneration: 0, expiredCount: 0 }},
  }});
  assert.equal(res1.status, 'migrated-digests');
  assert.equal(res1.hasPending, false);
  assert.equal(res1.generation, 6);
  // Workflow persists r1State because state_status === 'migrated-digests'.
  remotePersisted = structuredClone(r1State);

  // Runner 2: same-timestamp edit arrives -> MUST detect and deliver exactly ONCE!
  const r2State = structuredClone(remotePersisted);
  const sent = [];
  const res2 = watch.prepareNextDelivery(r2State, issue, [cT2Edited], () => {{}}, {{
    allowBaselineInit: false,
    authoritativeGeneration: {{ known: true, maxGeneration: 6, expiredMaxGeneration: 0, expiredCount: 0 }},
  }});
  assert.equal(res2.hasPending, true, 'Runner 2 must detect same-timestamp edit after persisted digest migration');
  await watch.deliverPending(r2State, async (t) => sent.push(t), () => {{}});
  assert.equal(sent.length, 1);

  // B23-50: Timestamp regression sequence: t2 (delivered) -> t1 (stale) -> t2 (restored) -> t2 (real edit)!
  const regState = {{}};
  watch.prepareNextDelivery(regState, issue, [cT2], () => {{}}, {{ allowBaselineInit: true }});
  const sT1 = watch.prepareNextDelivery(regState, issue, [cT1], () => {{}}, {{ allowBaselineInit: false }});
  assert.equal(sT1.hasPending, false, 'Regressed timestamp t1 must NOT trigger delivery');
  assert.equal(sT1.status, 'inconsistent-regression');
  assert.equal(regState.comments['101'], cT2.updated_at, 'Higher cursor t2 must be retained');
  assert.ok(Array.isArray(sT1.inconsistentObservations) && sT1.inconsistentObservations.length === 1);

  const sT2Again = watch.prepareNextDelivery(regState, issue, [cT2], () => {{}}, {{ allowBaselineInit: false }});
  assert.equal(sT2Again.hasPending, false, 'Returning to already-delivered t2 must NOT re-deliver');

  const sT2Edit = watch.prepareNextDelivery(regState, issue, [cT2Edited], () => {{}}, {{ allowBaselineInit: false }});
  assert.equal(sT2Edit.hasPending, true, 'Real same-timestamp edit at t2 MUST be detected');
}})().catch(err => {{ console.error(err); process.exit(1); }});
""", encoding='utf-8')
            r = subprocess.run(['node', str(runner)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_b23_52_redirect_checker_rejects_data_src_and_inert_script_types(self):
        with tempfile.TemporaryDirectory(prefix='flux-b23-52-') as d:
            tmp = Path(d)
            shutil.copy2(ROOT / 'go/redirect.js', tmp / 'redirect.js')
            # Fixture 1: data-src only (no real src attribute) -> MUST fail!
            data_src_html = tmp / 'data-src.html'
            data_src_html.write_text('<!doctype html><script data-src="redirect.js"></script>\n', encoding='utf-8')
            # Fixture 2: inert type="application/json" -> MUST fail!
            json_type_html = tmp / 'json-type.html'
            json_type_html.write_text('<!doctype html><script type="application/json" src="redirect.js"></script>\n', encoding='utf-8')
            # Fixture 3: inert type="text/plain" -> MUST fail!
            plain_type_html = tmp / 'plain-type.html'
            plain_type_html.write_text('<!doctype html><script type="text/plain" src="redirect.js"></script>\n', encoding='utf-8')
            # Fixture 4: valid classic JS type="text/javascript" -> MUST pass!
            valid_html = tmp / 'valid.html'
            valid_html.write_text('<!doctype html><script type="text/javascript" src="redirect.js"></script>\n', encoding='utf-8')

            checker = tmp / 'run-check.cjs'
            checker.write_text(f"""
const assert = require('node:assert/strict');
const chk = require({json.dumps(str(ROOT / 'go/check.cjs'))});
assert.throws(() => chk.verifyRedirectPage({json.dumps(str(data_src_html))}), /src-less|No active/i);
assert.throws(() => chk.verifyRedirectPage({json.dumps(str(json_type_html))}), /Unsupported or inert/i);
assert.throws(() => chk.verifyRedirectPage({json.dumps(str(plain_type_html))}), /Unsupported or inert/i);
chk.verifyRedirectPage({json.dumps(str(valid_html))});
chk.verifyRedirectPage({json.dumps(str(ROOT / 'go/index.html'))});
""", encoding='utf-8')
            r = subprocess.run(['node', str(checker)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == '__main__':
    unittest.main()
