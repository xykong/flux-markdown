#!/usr/bin/env python3
"""Round 25 regression tests covering B25-01..B25-51 across release scripts, installers,
Sparkle feed, workflows, diagnostics, packaging/asset-closure, Issue 64 harnesses, and test isolation."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R25 = create_suite_ql_isolation_dir('flux-r25-ql-')
def _clean_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith(('GIT_', 'APPCAST_', 'FLUX_QL_USER_', 'FLUX_PORTFILE_', 'FLUX_DMG_', 'FLUX_TEST_'))
        and k not in (
            'GH_REPO', 'HOMEBREW_TAP_DIR', 'HOMEBREW_TAP_REPO', 'FLUX_ALLOW_LOCAL_TAP_ORIGIN',
            'RELEASE_TARGET_REPO', 'GITHUB_REPOSITORY', 'DMG_FILE', 'MOUNT_DIR', 'MOUNT_DEV',
        )
    }
    env.update({
        'LC_ALL': 'C',
        'GIT_CONFIG_GLOBAL': '/dev/null',
        'GIT_CONFIG_NOSYSTEM': '1',
        'GIT_TERMINAL_PROMPT': '0',
        'GIT_AUTHOR_NAME': 'Flux Test',
        'GIT_AUTHOR_EMAIL': 'test@example.com',
        'GIT_COMMITTER_NAME': 'Flux Test',
        'GIT_COMMITTER_EMAIL': 'test@example.com',
        'PYTHONDONTWRITEBYTECODE': '1',
    })
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R25)
    if extra:
        env.update(extra)
    return env


def _init_repo(repo: Path, env: dict[str, str]) -> None:
    subprocess.run(['git', 'init', '-q', '-b', 'master'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'add', '-A'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=repo, env=env, check=True)


def _extract_heredoc(script_path: Path, tag: str) -> str:
    txt = script_path.read_text(encoding='utf-8')
    m = re.search(rf"<<'{re.escape(tag)}'\n(.*?)\n{re.escape(tag)}\b", txt, re.S)
    if not m:
        raise AssertionError(f'Missing heredoc {tag} in {script_path}')
    return m.group(1)


class Round25ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B25-01, B25-02, B25-08: DMG rollback preservation, frozen receipt exclusion, first-time rollback
    def test_b25_01_02_08_dmg_publication_integrity(self):
        pub_code = _extract_heredoc(ROOT / 'scripts/create_dmg.sh', 'PY_PUB_DMG')

        # B25-01: Failed receipt rename + failed rollback restore MUST retain previous image A!
        def _dmg_snap(p: Path) -> str:
            st = os.lstat(p)
            return json.dumps({
                'dev': st.st_dev,
                'ino': st.st_ino,
                'size': st.st_size,
                'sha256': _sha256(p),
            })

        with tempfile.TemporaryDirectory(prefix='flux-b25-01-') as d:
            tmp = Path(d)
            dst = tmp / 'FluxMarkdown.dmg'
            staged = tmp / 'staged.dmg'
            receipt = tmp / 'receipt.json'
            dst.write_bytes(b'IMAGE-A-OLD')
            staged.write_bytes(b'IMAGE-B-NEW')
            r = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                cwd=tmp,
                input=pub_code,
                env=_clean_env({
                    'FLUX_TEST_FAIL_DMG_RECEIPT_RENAME': '1',
                    'FLUX_TEST_FAIL_DMG_ROLLBACK_RESTORE': '1',
                }),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            m = re.search(r'preserving backup at\s+(\S+?)\.(?:\s|$)', r.stderr)
            self.assertIsNotNone(m, f'Expected preserved backup path in stderr:\n{r.stderr}')
            preserved_backup = Path(m.group(1))
            self.assertTrue(preserved_backup.is_file(), f'Backup missing at {preserved_backup}')
            self.assertEqual(preserved_backup.read_bytes(), b'IMAGE-A-OLD')

        # B25-02: Receipt targeting a frozen manifest artifact is rejected before building!
        with tempfile.TemporaryDirectory(prefix='flux-b25-02-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts/v1.0.0').mkdir(parents=True)
            (repo / 'build/artifacts/standalone').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_dmg.sh', repo / 'scripts/create_dmg.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            old_dmg = repo / 'build/artifacts/v1.0.0/FluxMarkdown.dmg'
            old_dmg.write_bytes(b'FROZEN-DMG-100')
            old_sha = _sha256(old_dmg)
            (repo / 'build/artifacts/release-manifest-v1.0.0.json').write_text(json.dumps({
                'version': '1.0.0',
                'dmg_path': 'build/artifacts/v1.0.0/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/v1.0.0/FluxMarkdown.dmg': old_sha},
            }), encoding='utf-8')
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_dmg.sh')],
                cwd=repo,
                env=_clean_env({
                    'RELEASE_DMG_OUTPUT': str(repo / 'build/artifacts/standalone/FluxMarkdown.dmg'),
                    'FLUX_DMG_DIGEST_OUT': str(old_dmg),
                }),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertEqual(old_dmg.read_bytes(), b'FROZEN-DMG-100', 'Frozen DMG must remain byte-identical!')

        # B25-08: First-time DMG publication with absent destination removes newly placed DMG on receipt failure
        # and persists intent when stopped immediately after DMG placement!
        with tempfile.TemporaryDirectory(prefix='flux-b25-08-') as d:
            tmp = Path(d)
            dst = tmp / 'FluxMarkdown.dmg'
            staged = tmp / 'staged.dmg'
            receipt = tmp / 'receipt.json'
            staged.write_bytes(b'FIRST-DMG-BYTES')
            r_fail = subprocess.run(
                [sys.executable, '-', str(staged), str(dst), _dmg_snap(staged), str(receipt)],
                cwd=tmp,
                input=pub_code,
                env=_clean_env({'FLUX_TEST_FAIL_DMG_RECEIPT_RENAME': '1'}),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r_fail.returncode, 0)
            self.assertFalse(dst.exists(), 'First-time receipt failure must roll back newly placed DMG!')

            staged2 = tmp / 'staged2.dmg'
            staged2.write_bytes(b'FIRST-DMG-STOP')
            r_stop = subprocess.run(
                [sys.executable, '-', str(staged2), str(dst), _dmg_snap(staged2), str(receipt)],
                cwd=tmp,
                input=pub_code,
                env=_clean_env({'FLUX_TEST_STOP_AFTER_DMG_PLACE': '1'}),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r_stop.returncode, 0)
            intent_path = tmp / '.FluxMarkdown.dmg.pub-intent.json'
            self.assertTrue(intent_path.is_file(), 'Stop right after DMG placement must leave persistent pub-intent!')

    # MARK: - B25-03 & B25-10: Remote build recovery occupancy check & version/build-root lock
    def test_b25_03_and_10_remote_promotion_recovery_and_isolation(self):
        script_txt = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        start_idx = script_txt.index('def _dir_identity_or_none(')
        end_idx = script_txt.index('\ndef _run_remote_build(', start_idx)
        helpers_src = script_txt[start_idx:end_idx]
        ns = {
            'json': json, 'os': os, 'Path': Path, 'shutil': shutil, 'sys': sys,
            'hashlib': hashlib, 'fcntl': __import__('fcntl'), 'time': time,
            'contextlib': __import__('contextlib'),
            'remaining_budget': lambda: 30.0,
            'timeout_total': 30.0,
        }
        exec(helpers_src, ns)
        recover = ns['_recover_interrupted_promotions']
        dir_id = ns['_dir_identity_or_none']

        with tempfile.TemporaryDirectory(prefix='flux-b25-03-') as d:
            tmp = Path(d)
            build_root = tmp / 'build'
            build_root.mkdir()
            # Ambiguous occupied destination: prev has GOOD-PREV, output_dir has UNRELATED occupant!
            stale = build_root / '.remote-release-901-stale-xyz'
            prev = stale / 'prev'
            (prev / 'FluxMarkdown.app/Contents').mkdir(parents=True)
            (prev / 'FluxMarkdown.app/Contents/Info.plist').write_bytes(b'PREV-PLIST')
            out_dir = build_root / 'remote-release-901'
            (out_dir / 'FluxMarkdown.app/Contents').mkdir(parents=True)
            (out_dir / 'FluxMarkdown.app/Contents/Info.plist').write_bytes(b'UNRELATED-OCCUPANT')
            sidecar = build_root / '.remote-release-901.promotion.json'
            sidecar.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '901',
                'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'candidate_dev_ino': '999999:999999',
                'candidate_plist_sha256': hashlib.sha256(b'CANDIDATE-PLIST').hexdigest(),
            }), encoding='utf-8')

            # B25-10: Version B (2.0.0) MUST NOT touch version A (1.2.3) sidecar!
            recover(build_root, owner_version='2.0.0')
            self.assertTrue(sidecar.is_file())
            self.assertEqual((prev / 'FluxMarkdown.app/Contents/Info.plist').read_bytes(), b'PREV-PLIST')

            # B25-03: Same version (1.2.3) with ambiguous occupied destination MUST refuse and preserve BOTH + sidecar!
            with self.assertRaises(SystemExit):
                recover(build_root, owner_version='1.2.3')
            self.assertTrue(sidecar.is_file(), 'Sidecar must be preserved on ambiguous occupancy!')
            self.assertEqual((prev / 'FluxMarkdown.app/Contents/Info.plist').read_bytes(), b'PREV-PLIST')
            self.assertEqual((out_dir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes(), b'UNRELATED-OCCUPANT')

            # Successful second-rename case: output_dir matches recorded candidate dev:ino, plist SHA, AND full tree SHA -> retires stale prev cleanly!
            (out_dir / 'FluxMarkdown.app/Contents/Info.plist').write_bytes(b'CANDIDATE-PLIST')
            tree_sha = ns['_bundle_tree_inventory_sha_or_none'](out_dir)
            sidecar.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '901',
                'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'stale_dir_dev_ino': dir_id(stale),
                'prev_dev_ino': dir_id(prev),
                'candidate_dev_ino': dir_id(out_dir),
                'candidate_plist_sha256': hashlib.sha256(b'CANDIDATE-PLIST').hexdigest(),
                'candidate_tree_sha256': tree_sha,
            }), encoding='utf-8')
            recover(build_root, owner_version='1.2.3')
            self.assertFalse(sidecar.exists())
            self.assertFalse(stale.exists())
            self.assertEqual((out_dir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes(), b'CANDIDATE-PLIST')

    # MARK: - B25-04 & R62 T-F02: Sparkle activation recovery preserves independently restored keys
    def test_b25_04_sparkle_recovery_preserves_unknown_restored_pair(self):
        for had_existing in (False, True):
            with self.subTest(had_existing=had_existing), tempfile.TemporaryDirectory(prefix='flux-b25-04-') as d:
                tmp = Path(d)
                proj = tmp / 'proj'
                (proj / 'scripts').mkdir(parents=True)
                key_dir = proj / '.sparkle-keys'
                key_dir.mkdir(parents=True)
                script_copy = proj / 'scripts/generate-sparkle-keys.sh'
                shutil.copy2(ROOT / 'scripts/generate-sparkle-keys.sh', script_copy)
                script_copy.chmod(0o755)
                priv = key_dir / 'sparkle_private_key.pem'
                pub = key_dir / 'sparkle_public_key.txt'
                # Independently restored third key pair!
                priv.write_bytes(b'RESTORED-PRIV-THIRD-GEN\n')
                pub.write_bytes(b'RESTORED-PUB-THIRD-GEN\n')
                intent = key_dir / '.activation-intent.json'
                intent_obj = {
                    'generation': 'gen-20261222-test',
                    'had_existing': had_existing,
                    'new_priv_sha256': hashlib.sha256(b'NEW-PRIV').hexdigest(),
                    'new_pub_sha256': hashlib.sha256(b'NEW-PUB').hexdigest(),
                }
                bak_dir = None
                if had_existing:
                    bak_dir = key_dir / 'backup-20261222-000000'
                    bak_dir.mkdir()
                    (bak_dir / 'sparkle_private_key.pem').write_bytes(b'OLD-PRIV\n')
                    (bak_dir / 'sparkle_public_key.txt').write_bytes(b'OLD-PUB\n')
                    intent_obj.update({
                        'old_priv_sha256': hashlib.sha256(b'OLD-PRIV\n').hexdigest(),
                        'old_pub_sha256': hashlib.sha256(b'OLD-PUB\n').hexdigest(),
                        'backup_dir': str(bak_dir),
                    })
                intent_bytes = (json.dumps(intent_obj) + '\n').encode('utf-8')
                intent.write_bytes(intent_bytes)
                argv = ['/bin/bash', str(script_copy)] + (['--rotate'] if had_existing else [])
                r = subprocess.run(argv, cwd=proj, env=_clean_env(), capture_output=True, text=True, timeout=20)
                self.assertEqual(r.returncode, 1, f'T-F02: expected recovery refusal exit 1 (not usage exit 2), got {r.returncode}: {r.stdout}\n{r.stderr}')
                self.assertIn('independently restored or unknown generation', (r.stdout + r.stderr).lower(), f'T-F02: missing unknown-generation diagnostic: {r.stdout}\n{r.stderr}')
                self.assertEqual(priv.read_bytes(), b'RESTORED-PRIV-THIRD-GEN\n', 'Restored private key must NEVER be deleted or overwritten!')
                self.assertEqual(pub.read_bytes(), b'RESTORED-PUB-THIRD-GEN\n', 'Restored public key must NEVER be deleted or overwritten!')
                self.assertEqual(intent.read_bytes(), intent_bytes, 'Activation intent must be preserved on unknown live generation!')
                if bak_dir is not None:
                    self.assertEqual((bak_dir / 'sparkle_private_key.pem').read_bytes(), b'OLD-PRIV\n')
                    self.assertEqual((bak_dir / 'sparkle_public_key.txt').read_bytes(), b'OLD-PUB\n')

        # Recognized interrupted-activation control: live priv is NEW while live pub is still OLD ->
        # recovery MUST roll back cleanly to OLD pair from backup_dir and clear .activation-intent.json!
        with tempfile.TemporaryDirectory(prefix='flux-b25-04-ctrl-') as d:
            proj = Path(d) / 'proj'
            (proj / 'scripts').mkdir(parents=True)
            key_dir = proj / '.sparkle-keys'
            key_dir.mkdir(parents=True)
            script_copy = proj / 'scripts/generate-sparkle-keys.sh'
            shutil.copy2(ROOT / 'scripts/generate-sparkle-keys.sh', script_copy)
            script_copy.chmod(0o755)
            priv = key_dir / 'sparkle_private_key.pem'
            pub = key_dir / 'sparkle_public_key.txt'
            bak_dir = key_dir / 'backup-20261222-ctrl'
            bak_dir.mkdir()
            (bak_dir / 'sparkle_private_key.pem').write_bytes(b'OLD-PRIV-CTRL\n')
            (bak_dir / 'sparkle_public_key.txt').write_bytes(b'OLD-PUB-CTRL\n')
            priv.write_bytes(b'NEW-PRIV-CTRL\n')
            pub.write_bytes(b'OLD-PUB-CTRL\n')
            intent = key_dir / '.activation-intent.json'
            intent.write_text(json.dumps({
                'generation': 'gen-ctrl',
                'had_existing': True,
                'new_priv_sha256': hashlib.sha256(b'NEW-PRIV-CTRL\n').hexdigest(),
                'new_pub_sha256': hashlib.sha256(b'NEW-PUB-CTRL\n').hexdigest(),
                'old_priv_sha256': hashlib.sha256(b'OLD-PRIV-CTRL\n').hexdigest(),
                'old_pub_sha256': hashlib.sha256(b'OLD-PUB-CTRL\n').hexdigest(),
                'backup_dir': str(bak_dir),
            }), encoding='utf-8')
            # Run without --rotate so after recovery restores OLD pair, script exits cleanly noticing existing keys!
            r_ctrl = subprocess.run(['/bin/bash', str(script_copy)], cwd=proj, env=_clean_env(), capture_output=True, text=True, timeout=20)
            self.assertEqual(priv.read_bytes(), b'OLD-PRIV-CTRL\n', f'T-F02 control: expected rollback to OLD priv; out={r_ctrl.stdout}\nerr={r_ctrl.stderr}')
            self.assertEqual(pub.read_bytes(), b'OLD-PUB-CTRL\n')
            self.assertFalse(intent.exists(), 'T-F02 control: completed rollback must clear activation intent')

    # MARK: - B25-05, B25-17, B25-18, B25-19: Homebrew canonical finalization, template anchor, mode check, exact version status
    def test_b25_05_17_18_19_homebrew_and_publish_hardening(self):
        # B25-05 & B25-19: Mirror resume leaves formal checkpoint pending; canonical readback finalizes
        # ONLY the exact matching version status (not 1.2.345 when finalizing 1.2.34)!
        with tempfile.TemporaryDirectory(prefix='flux-b25-05-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'tap'
            canon_bare = tmp / 'canonical-tap.git'
            mirror_bare = tmp / 'mirror-tap.git'
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy2(ROOT / 'scripts/publish-release.sh', repo / 'scripts/publish-release.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'scripts/publish-release.sh').chmod(0o755)
            (repo / '.version').write_text('1.2.34\n', encoding='utf-8')

            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            (fake_bin / 'git').write_text(textwrap.dedent(f"""\
                #!/bin/sh
                REAL_GIT=/usr/bin/git
                for a in "$@"; do
                    case "$a" in
                        fetch|push|ls-remote)
                            exec "$REAL_GIT" \
                                -c "url.{canon_bare}.insteadOf=https://github.com/xykong/homebrew-tap.git" \
                                -c "url.{mirror_bare}.insteadOf=https://github.com/mirror/homebrew-tap.git" \
                                "$@"
                            ;;
                    esac
                done
                exec "$REAL_GIT" "$@"
            """), encoding='utf-8')
            (fake_bin / 'git').chmod(0o755)
            env = _clean_env({'PATH': f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin'})

            subprocess.run(['git', 'init', '--bare', '-q', str(canon_bare)], env=env, check=True)
            subprocess.run(['git', 'init', '--bare', '-q', str(mirror_bare)], env=env, check=True)
            (tap / 'Casks').mkdir(parents=True)
            (tap / 'Drafts').mkdir(parents=True)
            (tap / 'Casks/flux-markdown.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0"*64\nend\n', encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0"*64\nend\n', encoding='utf-8')
            _init_repo(tap, env)
            subprocess.run(['git', 'remote', 'add', 'origin', 'https://github.com/mirror/homebrew-tap.git'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'push', '-q', 'origin', 'master'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'remote', 'set-url', 'origin', 'https://github.com/xykong/homebrew-tap.git'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'push', '-q', 'origin', 'master'], cwd=tap, env=env, check=True)
            base_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=tap, env=env, text=True).strip()

            dmg_sha = '2' * 64
            tap_body = f'cask "flux-markdown" do\n  version "1.2.34"\n  sha256 "{dmg_sha}"\nend\n'
            off_body = f'cask "flux-markdown" do\n  version "1.2.34"\n  sha256 "{dmg_sha}"\nend\n'
            (tap / 'Casks/flux-markdown.rb').write_text(tap_body, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(off_body, encoding='utf-8')
            tap_sha = hashlib.sha256(tap_body.encode()).hexdigest()
            off_sha = hashlib.sha256(off_body.encode()).hexdigest()

            mf_bytes = (json.dumps({
                'version': '1.2.34',
                'dmg_path': 'build/artifacts/v1.2.34/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/v1.2.34/FluxMarkdown.dmg': dmg_sha},
            }, indent=2, sort_keys=True) + '\n').encode('utf-8')
            (repo / 'build/artifacts/release-manifest-v1.2.34.json').write_bytes(mf_bytes)
            mf_sha = hashlib.sha256(mf_bytes).hexdigest()

            cp_path = repo / 'build/artifacts/publication-checkpoint-v1.2.34.json'
            cp_path.write_text(json.dumps({
                'version': '1.2.34', 'manifest_sha256': mf_sha,
                'github': 'complete', 'sparkle': 'complete', 'homebrew': 'pending-manual-commit',
            }, indent=2) + '\n', encoding='utf-8')
            # B25-19: Seed shared publication-status.txt with 1.2.345 (prefix collision with 1.2.34!)
            latest_status = repo / 'build/artifacts/publication-status.txt'
            latest_status.write_text('github=complete sparkle=complete homebrew=pending-manual-commit (v1.2.345, exit=2)\n', encoding='utf-8')

            # 1. Resume against mirror/homebrew-tap: succeeds on mirror, writes test receipt, leaves formal checkpoint PENDING!
            subprocess.run(['git', 'remote', 'set-url', 'origin', 'https://github.com/mirror/homebrew-tap.git'], cwd=tap, env=env, check=True)
            (tap / '.flux-cask-pending-v1.2.34.json').write_text(json.dumps({
                'schema_version': 2, 'version': '1.2.34', 'expected_base_oid': base_oid,
                'rendered_tap_sha256': tap_sha, 'rendered_official_sha256': off_sha,
                'dmg_sha256': dmg_sha, 'tap_repo': 'mirror/homebrew-tap',
                'manifest_sha256': mf_sha, 'local_test_origin': False,
                'commit_msg': 'chore(cask): update to 1.2.34', 'tap_has_origin': True,
                'changed_files': ['Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb'],
            }), encoding='utf-8')
            r_mir = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '--resume-manual', '1.2.34'],
                cwd=repo, env={**env, 'HOMEBREW_TAP_DIR': str(tap), 'HOMEBREW_TAP_REPO': 'mirror/homebrew-tap'},
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_mir.returncode, 0, r_mir.stdout + r_mir.stderr)
            self.assertEqual(json.loads(cp_path.read_text())['homebrew'], 'pending-manual-commit', 'Mirror resume MUST leave formal checkpoint pending!')
            self.assertFalse((repo / 'build/artifacts/homebrew-verified-v1.2.34.json').exists())
            self.assertTrue((repo / 'build/artifacts/homebrew-verified-test-v1.2.34.json').is_file())

            # 2. B25-18: Index-only mode change on tap cask MUST be refused before restaging!
            subprocess.run(['git', 'reset', '--hard', '-q', base_oid], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'remote', 'set-url', 'origin', 'https://github.com/xykong/homebrew-tap.git'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'config', 'core.filemode', 'true'], cwd=tap, env=env, check=True)
            (tap / 'Casks/flux-markdown.rb').write_text(tap_body, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(off_body, encoding='utf-8')
            subprocess.run(['git', 'update-index', '--chmod=+x', 'Casks/flux-markdown.rb'], cwd=tap, env=env, check=True)
            (tap / '.flux-cask-pending-v1.2.34.json').write_text(json.dumps({
                'schema_version': 2, 'version': '1.2.34', 'expected_base_oid': base_oid,
                'rendered_tap_sha256': tap_sha, 'rendered_official_sha256': off_sha,
                'dmg_sha256': dmg_sha, 'tap_repo': 'xykong/homebrew-tap',
                'manifest_sha256': mf_sha, 'local_test_origin': False,
                'commit_msg': 'chore(cask): update to 1.2.34', 'tap_has_origin': True,
                'changed_files': ['Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb'],
            }), encoding='utf-8')
            r_mode = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '--resume-manual', '1.2.34'],
                cwd=repo, env={**env, 'HOMEBREW_TAP_DIR': str(tap)},
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_mode.returncode, 0, 'Index-only mode change must be refused!')
            stage_out = subprocess.check_output(['git', 'ls-files', '--stage', 'Casks/flux-markdown.rb'], cwd=tap, env=env, text=True)
            self.assertTrue(stage_out.startswith('100755 '), f'Index-only mode edit must be preserved untouched: {stage_out}')

            # 3. Restore index mode -> canonical resume succeeds, finalizes checkpoint, AND leaves v1.2.345 shared status untouched!
            subprocess.run(['git', 'update-index', '--chmod=-x', 'Casks/flux-markdown.rb'], cwd=tap, env=env, check=True)
            r_can = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '--resume-manual', '1.2.34'],
                cwd=repo, env={**env, 'HOMEBREW_TAP_DIR': str(tap)},
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_can.returncode, 0, r_can.stdout + r_can.stderr)
            self.assertEqual(json.loads(cp_path.read_text())['homebrew'], 'complete')
            self.assertIn('(v1.2.345, exit=2)', latest_status.read_text(), 'v1.2.345 shared status must NOT be overwritten by v1.2.34!')
            self.assertIn('homebrew=complete (v1.2.34)', (repo / 'build/artifacts/publication-status-v1.2.34.txt').read_text())

        # B25-17: Running checkout A's updater from checkout B MUST use A's template, NOT B's!
        hb_txt = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        self.assertIn('TEMPLATE_FILE="$REPO_ROOT/scripts/homebrew/flux-markdown-installer.rb.in"', hb_txt)
        self.assertNotIn('pathlib.Path("scripts/homebrew/flux-markdown-installer.rb.in")', hb_txt)

    # MARK: - B25-06 & B25-07: Quick Look epoch/seq recovery & Perl/Python Unicode shared journal
    def test_b25_06_and_07_installer_coordination_and_unicode(self):
        # Verify zero literal python3 in vendor installer!
        vendor_txt = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        self.assertNotIn('python3', vendor_txt.lower(), 'Vendor installer must never contain python3!')

        # Extract Quick Look coordination functions from BOTH installers and test B25-06 & B25-07 directly!
        with tempfile.TemporaryDirectory(prefix='flux-b25-06-') as d:
            tmp = Path(d)
            for label, script_rel, var_name in (
                ('vendor', 'scripts/install-flux-markdown.sh', 'ql_user_commit_state_file'),
                ('dev', 'scripts/install.sh', 'QL_USER_COMMIT_STATE_FILE'),
            ):
                state_f = tmp / f'{label}-state.json'
                # B25-06: State deleted after A had (epoch=E, base=1) and B committed at (E, base=1).
                # Replay B's advance_ql_user_commit_seq when state is absent -> MUST NOT recreate E/1!
                cmd = (
                    f'{var_name}="{state_f}"; target="{tmp}/destB/FluxMarkdown.app"; TARGET_APP="$target"; '
                    f'eval "$(sed -n "/^read_ql_user_commit_state()/,/^remove_verified_bundle_quarantined()/p" '
                    f'"{ROOT / script_rel}" | sed "\\$d")"; '
                    f'advance_ql_user_commit_seq "$target" 1 "txB" "epoch-old-12345678"; '
                    f'ql_rollback_superseded_by_later_commit 1 "epoch-old-12345678"; echo "RB_RC=$?"'
                )
                r = subprocess.run(['/bin/bash', '-c', cmd], env=_clean_env(), capture_output=True, text=True)
                st = json.loads(state_f.read_text(encoding='utf-8'))
                self.assertGreaterEqual(st['commit_seq'], 2, f'{label}: commit_seq must be >= base+1 (got {st})')
                self.assertNotEqual(st['epoch'], 'epoch-old-12345678', f'{label}: must NOT resurrect uncertain deleted epoch!')
                # A's rollback check returns 0 (superseded) or 2 (refused) — NEVER 1 (eligible to restore)!
                self.assertNotIn('RB_RC=1', r.stdout, f'{label}: stale rollback A must NOT be admitted!\n{r.stdout}\n{r.stderr}')

            # B25-07: Round-trip Python-written Unicode state (`Café` & `应用`) through vendor Perl pending writer & reconciler!
            uni_dir = tmp / 'Café' / '应用'
            uni_dir.mkdir(parents=True)
            uni_state = uni_dir / 'ql-commit-state.json'
            uni_txn = uni_dir / '.flux-install.txn.json'
            uni_target = str(uni_dir / 'FluxMarkdown.app')
            # Seed with Python json.dumps (default ensure_ascii=True, producing \u00e9 & \u5e94\u7528!)
            uni_state.write_text(json.dumps({
                'schema_version': 2,
                'epoch': 'epoch-uni-12345678',
                'commit_seq': 1,
                'last_target': str(tmp / 'Café/Prev.app'),
                'last_writer': 'dev',
                'last_tx_id': 'tx0',
                'pending_commit': None,
            }, sort_keys=True) + '\n', encoding='utf-8')
            uni_txn.write_text(json.dumps({
                'schema_version': 2,
                'writer': 'vendor',
                'phase': 'committed',
                'target': uni_target,
                'tx_id': 'txUni1',
                'ql_base_commit_seq': 1,
                'ql_base_commit_epoch': 'epoch-uni-12345678',
            }, sort_keys=True) + '\n', encoding='utf-8')
            uni_cmd = (
                f'ql_user_commit_state_file="{uni_state}"; '
                f'eval "$(sed -n "/^read_ql_user_commit_state()/,/^remove_verified_bundle_quarantined()/p" '
                f'"{ROOT / "scripts/install-flux-markdown.sh"}" | sed "\\$d")"; '
                f'record_ql_user_pending_commit "txUni1" "{uni_target}" "{uni_txn}" 1 "epoch-uni-12345678" "$(id -u)" && '
                f'reconcile_ql_user_pending_commit'
            )
            r_uni = subprocess.run(['/bin/bash', '-c', uni_cmd], env=_clean_env(), capture_output=True, text=True)
            self.assertEqual(r_uni.returncode, 0, r_uni.stdout + r_uni.stderr)
            # Both Python UTF-8 reader and vendor Perl reader must agree on decoded Unicode target & commit_seq=2!
            parsed_uni = json.loads(uni_state.read_text(encoding='utf-8'))
            self.assertEqual(parsed_uni['commit_seq'], 2)
            self.assertEqual(parsed_uni['last_target'], uni_target)
            self.assertIsNone(parsed_uni['pending_commit'])

    # MARK: - B25-09, B25-11, B25-12: submit-to-homebrew trap, release-manifest repair, delete_release archive IDs
    def test_b25_09_11_12_submit_manifest_and_delete_hardening(self):
        # B25-09: Inherited DMG_FILE + malformed draft must produce ZERO hdiutil detach invocations!
        with tempfile.TemporaryDirectory(prefix='flux-b25-09-') as d:
            tmp = Path(d)
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            hdi_log = tmp / 'hdiutil.log'
            (fake_bin / 'hdiutil').write_text(textwrap.dedent(f"""\
                #!/bin/sh
                echo "$@" >> "{hdi_log}"
                exit 0
            """), encoding='utf-8')
            (fake_bin / 'hdiutil').chmod(0o755)
            repo = tmp / 'repo'
            tap = tmp / 'homebrew-tap'
            (repo / 'scripts').mkdir(parents=True)
            (tap / 'Drafts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/submit-to-homebrew.sh', repo / 'scripts/submit-to-homebrew.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('malformed draft without version\n', encoding='utf-8')
            inherited_dmg = tmp / 'already-mounted.dmg'
            inherited_dmg.write_bytes(b'DMG')
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/submit-to-homebrew.sh')],
                cwd=repo,
                env=_clean_env({
                    'PATH': f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin',
                    'DMG_FILE': str(inherited_dmg),
                    'HOMEBREW_TAP_DIR': str(tap),
                }),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertFalse(hdi_log.exists(), f'Must NOT call hdiutil detach on inherited DMG_FILE! Log: {hdi_log.read_text() if hdi_log.exists() else ""}')

        # B25-11: Latest-manifest repair must NOT overwrite a newer version's alias written while waiting for lock!
        rm_mod = _load_py_module(ROOT / 'scripts/release-manifest.py', 'rm_b25_11')
        import fcntl
        with tempfile.TemporaryDirectory(prefix='flux-b25-11-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'build/artifacts/v1.0.1').mkdir(parents=True)
            env = _clean_env()
            (repo / '.version').write_text('1.0.1\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.0.1]\n- Test release\n', encoding='utf-8')
            tar_bytes = b'TARBALL-101'
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd = rm_mod.compute_rmd160(tar_bytes)
            (repo / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz').write_bytes(tar_bytes)
            (repo / 'build/artifacts/v1.0.1/FluxMarkdown.dmg').write_bytes(b'DMG-101')
            (repo / 'release_notes_tmp.md').write_text('notes 1.0.1\n', encoding='utf-8')
            (repo / 'macports/Portfile').write_text(textwrap.dedent(f"""\
                github.setup        xykong flux-markdown 1.0.1 v
                version             1.0.1
                checksums           rmd160  {tar_rmd} \\
                                    sha256  {tar_sha} \\
                                    size    {len(tar_bytes)}
            """), encoding='utf-8')
            _init_repo(repo, env)
            tag_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()
            subprocess.run(['git', 'tag', 'v1.0.1'], cwd=repo, env=env, check=True)
            old_cwd = os.getcwd()
            try:
                os.chdir(repo)
                manifest_v1 = rm_mod.build_manifest('1.0.1', require_prep=False, target_commit=tag_commit, portfile_commit=tag_commit)
            finally:
                os.chdir(old_cwd)
            v1_path = repo / 'build/artifacts/release-manifest-v1.0.1.json'
            latest_path = repo / 'build/artifacts/release-manifest.json'
            v1_bytes = (json.dumps(manifest_v1, indent=2, sort_keys=True) + '\n').encode('utf-8')
            v1_path.write_bytes(v1_bytes)
            # Formatting-only difference on latest_path triggers repair path:
            latest_path.write_bytes((json.dumps(manifest_v1, sort_keys=True) + '\n').encode('utf-8'))
            # Hold .release-manifest.lock while repair waits, advance latest_path atomically to v1.0.2, then release!
            lock_fd = os.open(str(repo / 'build/artifacts/.release-manifest.lock'), os.O_CREAT | os.O_RDWR, 0o600)
            ready_f = tmp / 'repair.ready'
            v2_bytes = (json.dumps({'version': '1.0.2', 'tag': 'v1.0.2', 'commit': 'b' * 40, 'sha256': {}}, indent=2, sort_keys=True) + '\n').encode('utf-8')
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                with subprocess.Popen(
                    [sys.executable, str(ROOT / 'scripts/release-manifest.py'), 'verify', '--repair-latest-alias'],
                    cwd=repo, env={**env, 'FLUX_TEST_MANIFEST_REPAIR_READY_FILE': str(ready_f)},
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                ) as repair_proc:
                    dl = time.monotonic() + 10.0
                    while not ready_f.is_file() and time.monotonic() < dl:
                        time.sleep(0.02)
                    self.assertTrue(ready_f.is_file(), 'repair process did not reach pre-lock barrier')
                    v2_tmp = repo / 'build/artifacts/.v2.tmp'
                    v2_tmp.write_bytes(v2_bytes)
                    os.replace(v2_tmp, latest_path)
                    fcntl.flock(lock_fd, fcntl.LOCK_UN)
                    out_rep, err_rep = repair_proc.communicate(timeout=15)
                    self.assertEqual(repair_proc.returncode, 0, out_rep + err_rep)
                    self.assertIn('advanced to v1.0.2', err_rep)
            finally:
                os.close(lock_fd)
            self.assertEqual(latest_path.read_bytes(), v2_bytes, 'Repair must NOT overwrite newer v1.0.2 alias!')

        # B25-12: Malformed archived release IDs (string "71", bool True) MUST fail closed instead of disappearing!
        del_scan = _extract_heredoc(ROOT / 'scripts/delete_release.sh', 'PY_PRIOR_UNRES')
        with tempfile.TemporaryDirectory(prefix='flux-b25-12-') as d:
            tmp = Path(d)
            rec_p = tmp / 'delete-recovery-xykong_flux-markdown-v1.2.3.json'
            leg_p = tmp / 'legacy.json'
            arch = tmp / 'delete-recovery-xykong_flux-markdown-v1.2.3-arch1.json'
            for bad_ids in (['71'], [True], [0], 'not-a-list'):
                arch.write_text(json.dumps({
                    'repo': 'xykong/flux-markdown', 'version': '1.2.3', 'tag': 'v1.2.3',
                    'release_id': 72,
                    'reconciled_release_ids': [72],
                    'unresolved_release_ids': bad_ids,
                    'steps': {'github_release': 'unknown'},
                }), encoding='utf-8')
                r_bad = subprocess.run(
                    [sys.executable, '-', str(rec_p), str(leg_p), 'xykong/flux-markdown', '1.2.3', 'xykong_flux-markdown', '72'],
                    input=del_scan, capture_output=True, text=True,
                )
                self.assertNotEqual(r_bad.returncode, 0, f'Malformed unresolved_release_ids={bad_ids!r} must fail closed!')
            # Valid integer variant succeeds and emits ID:71!
            arch.write_text(json.dumps({
                'repo': 'xykong/flux-markdown', 'version': '1.2.3', 'tag': 'v1.2.3',
                'release_id': 72,
                'reconciled_release_ids': [72],
                'unresolved_release_ids': [71],
                'steps': {'github_release': 'unknown'},
            }), encoding='utf-8')
            r_ok = subprocess.run(
                [sys.executable, '-', str(rec_p), str(leg_p), 'xykong/flux-markdown', '1.2.3', 'xykong_flux-markdown', '72'],
                input=del_scan, capture_output=True, text=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertIn('ID:71', r_ok.stdout)

    # MARK: - B25-13, B25-14, B25-15, B25-16: MacPorts auxiliary reservation, exclusive tarball, quarantine cleanup, isolated commit
    def test_b25_13_to_16_macports_and_release_resume_hardening(self):
        # B25-13: FLUX_PORTFILE_INTENT_OUT or FLUX_PORTFILE_DIGEST_OUT aliasing prep-v1.2.3.json rejected before staging!
        with tempfile.TemporaryDirectory(prefix='flux-b25-13-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            (repo / 'macports/Portfile').write_text('version 1.0.0\n', encoding='utf-8')
            env = _clean_env()
            _init_repo(repo, env)
            head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()
            prep_p = repo / 'build/artifacts/prep-v1.2.3.json'
            prep_bytes = (json.dumps({'version': '1.2.3', 'commit': head}) + '\n').encode('utf-8')
            prep_p.write_bytes(prep_bytes)
            for override_key in ('FLUX_PORTFILE_INTENT_OUT', 'FLUX_PORTFILE_DIGEST_OUT'):
                r = subprocess.run(
                    ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3'],
                    cwd=repo, env={**env, override_key: str(prep_p)}, capture_output=True, text=True,
                )
                self.assertNotEqual(r.returncode, 0, f'{override_key} aliasing prep record must fail!')
                self.assertEqual(prep_p.read_bytes(), prep_bytes, 'Prep record must remain byte-identical!')

        # B25-14, B25-15, B25-16: Exercise release.sh PY_RESUME_PRECOMMIT directly in a disposable Git repo!
        resume_py = _extract_heredoc(ROOT / 'scripts/release.sh', 'PY_RESUME_PRECOMMIT')
        rm_mod = _load_py_module(ROOT / 'scripts/release-manifest.py', 'rm_b25_15')

        def setup_resume_repo(base: Path, *, had_existing_tar: bool, create_final_tar: bool):
            repo = base / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            orig_pf = textwrap.dedent("""\
                github.setup        xykong flux-markdown 1.0.0 v
                name                FluxMarkdown
                version             1.0.0
                checksums           rmd160  0000000000000000000000000000000000000000 \\
                                    sha256  0000000000000000000000000000000000000000000000000000000000000000 \\
                                    size    100
            """)
            (repo / 'macports/Portfile').write_text(orig_pf, encoding='utf-8')
            env = _clean_env()
            _init_repo(repo, env)
            tag_commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()
            subprocess.run(['git', 'tag', 'v1.2.3'], cwd=repo, env=env, check=True)
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({'version': '1.2.3', 'commit': tag_commit}), encoding='utf-8')

            tar_bytes = b'VALID-TARBALL-BYTES-123'
            tar_sha = hashlib.sha256(tar_bytes).hexdigest()
            tar_rmd = rm_mod.compute_rmd160(tar_bytes)
            old_cwd = os.getcwd()
            try:
                os.chdir(repo)
                rendered_pf = rm_mod.derive_expected_portfile_bytes(tag_commit, '1.2.3', tar_rmd, tar_sha, len(tar_bytes))
            finally:
                os.chdir(old_cwd)
            (repo / 'macports/Portfile').write_bytes(rendered_pf)
            displaced = repo / 'macports/.Portfile.displaced'
            displaced.write_text(orig_pf, encoding='utf-8')
            disp_st = os.lstat(displaced)
            staged_tar = repo / 'build/artifacts/.staged.tar.gz'
            staged_tar.write_bytes(tar_bytes)
            final_tar = repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz'
            if create_final_tar:
                final_tar.write_bytes(tar_bytes)
            intent_p = repo / 'build/artifacts/.portfile-export-intent-v1.2.3.json'
            intent_p.write_text(json.dumps({
                'version': '1.2.3',
                'original_portfile_sha256': hashlib.sha256(orig_pf.encode()).hexdigest(),
                'original_portfile_dev_ino': f'{disp_st.st_dev}:{disp_st.st_ino}',
                'rendered_portfile_sha256': hashlib.sha256(rendered_pf).hexdigest(),
                'displaced_portfile_path': str(displaced),
                'final_tarball_path': str(final_tar),
                'staged_tarball_path': str(staged_tar),
                'staged_tarball_sha256': tar_sha,
                'had_existing_tar': had_existing_tar,
            }), encoding='utf-8')
            return repo, env, tag_commit, displaced, staged_tar, final_tar, intent_p

        # B25-14: Concurrent tarball created at absent destination during resume barrier MUST be preserved!
        with tempfile.TemporaryDirectory(prefix='flux-b25-14-') as d:
            tmp = Path(d)
            repo, env, _, _, _, final_tar, intent_p = setup_resume_repo(tmp, had_existing_tar=False, create_final_tar=False)
            ready_f, rel_f = tmp / 'ready', tmp / 'rel'
            with subprocess.Popen(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env={**env, 'FLUX_TEST_MACPORTS_RESUME_READY_FILE': str(ready_f), 'FLUX_TEST_MACPORTS_RESUME_RELEASE_FILE': str(rel_f)},
            ) as proc:
                proc.stdin.write(resume_py); proc.stdin.close(); proc.stdin = None
                dl = time.monotonic() + 8.0
                while not ready_f.exists() and time.monotonic() < dl:
                    time.sleep(0.02)
                final_tar.write_bytes(b'SENTINEL-CONCURRENT-TARBALL')
                rel_f.write_text('go', encoding='utf-8')
                out, err = proc.communicate(timeout=15)
                self.assertNotEqual(proc.returncode, 0, out + err)
            self.assertEqual(final_tar.read_bytes(), b'SENTINEL-CONCURRENT-TARBALL')
            self.assertTrue(intent_p.is_file())

        # B25-15: Replaced displaced Portfile & recreated staged tarball during barrier MUST be preserved!
        with tempfile.TemporaryDirectory(prefix='flux-b25-15-') as d:
            tmp = Path(d)
            repo, env, _, displaced, staged_tar, _, intent_p = setup_resume_repo(tmp, had_existing_tar=False, create_final_tar=True)
            ready_f, rel_f = tmp / 'ready', tmp / 'rel'
            with subprocess.Popen(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env={**env, 'FLUX_TEST_MACPORTS_RESUME_READY_FILE': str(ready_f), 'FLUX_TEST_MACPORTS_RESUME_RELEASE_FILE': str(rel_f)},
            ) as proc:
                proc.stdin.write(resume_py); proc.stdin.close(); proc.stdin = None
                dl = time.monotonic() + 8.0
                while not ready_f.exists() and time.monotonic() < dl:
                    time.sleep(0.02)
                displaced.write_bytes(b'EDITED-DISPLACED-SENTINEL')
                staged_tar.write_bytes(b'RECREATED-STAGED-SENTINEL')
                rel_f.write_text('go', encoding='utf-8')
                out, err = proc.communicate(timeout=15)
                self.assertNotEqual(proc.returncode, 0, out + err)
            self.assertEqual(displaced.read_bytes(), b'EDITED-DISPLACED-SENTINEL')
            self.assertEqual(staged_tar.read_bytes(), b'RECREATED-STAGED-SENTINEL')
            self.assertTrue(intent_p.is_file())

        # B25-16: Concurrent stage-0 Portfile edit at resume barrier MUST be refused with HEAD & staged blob intact!
        with tempfile.TemporaryDirectory(prefix='flux-b25-16-') as d:
            tmp = Path(d)
            repo, env, tag_commit, _, _, _, _ = setup_resume_repo(tmp, had_existing_tar=False, create_final_tar=True)
            ready_f, rel_f = tmp / 'ready', tmp / 'rel'
            with subprocess.Popen(
                [sys.executable, '-', '.version', 'CHANGELOG.md'],
                cwd=repo, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env={**env, 'FLUX_TEST_MACPORTS_RESUME_READY_FILE': str(ready_f), 'FLUX_TEST_MACPORTS_RESUME_RELEASE_FILE': str(rel_f)},
            ) as proc:
                proc.stdin.write(resume_py); proc.stdin.close(); proc.stdin = None
                dl = time.monotonic() + 8.0
                while not ready_f.exists() and time.monotonic() < dl:
                    time.sleep(0.02)
                staged_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], cwd=repo, env=env, input=b'OPERATOR-STAGED-EDIT').decode().strip()
                subprocess.run(['git', 'update-index', '--cacheinfo', f'100644,{staged_oid},macports/Portfile'], cwd=repo, env=env, check=True)
                rel_f.write_text('go', encoding='utf-8')
                out, err = proc.communicate(timeout=15)
                self.assertNotEqual(proc.returncode, 0, out + err)
            self.assertEqual(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip(), tag_commit)
            self.assertEqual(subprocess.check_output(['git', 'show', ':0:macports/Portfile'], cwd=repo, env=env), b'OPERATOR-STAGED-EDIT')

    # MARK: - B25-20..B25-24: Sparkle appcast baseline, prune uniqueness, fallback swap, receipt conflict, empty <language/>
    def test_b25_20_to_24_appcast_hardening(self):
        ac_mod = _load_py_module(ROOT / 'scripts/write-appcast-item.py', 'ac_b25')

        # B25-20: Blank line edit inside channel CDATA description fails baseline verification; CRLF insertion passes!
        base_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '  <channel>\n'
            '    <title>FluxMarkdown</title>\n'
            '    <description><![CDATA[A\n\nB]]></description>\n'
            '    <language>en</language>\n\n'
            '    <item>\n'
            '      <title>Version 1.0.10</title>\n'
            '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.0.10</link>\n'
            '      <pubDate>Tue, 22 Dec 2026 10:00:00 +0000</pubDate>\n'
            '      <description><![CDATA[old]]></description>\n'
            '      <sparkle:version>10</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.0.10</sparkle:shortVersionString>\n'
            '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
            '      <enclosure url="https://example.com/a.dmg" length="123" type="application/octet-stream" sparkle:edSignature="sig=="/>\n'
            '    </item>\n'
            '  </channel>\n'
            '</rss>\n'
        )
        edited_cdata_xml = base_xml.replace('<![CDATA[A\n\nB]]>', '<![CDATA[A\nB]]>')
        with tempfile.TemporaryDirectory(prefix='flux-b25-20-') as d:
            tmp = Path(d)
            bp = tmp / 'base.xml'; bp.write_text(base_xml, encoding='utf-8')
            cp = tmp / 'curr.xml'; cp.write_text(edited_cdata_xml, encoding='utf-8')
            with self.assertRaises(ValueError):
                ac_mod.verify_baseline_diff(cp, bp, '1.0.20')

        # B25-21: Prune-only rejects retained duplicate builds (`049` & `49`) without changing files, succeeds when pruned to 1!
        dup_feed = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '  <channel>\n'
            '    <title>FluxMarkdown</title>\n'
            '    <language>en</language>\n'
            '    <item><title>Version 1.0.49</title><sparkle:version>049</sparkle:version><sparkle:shortVersionString>1.0.49</sparkle:shortVersionString></item>\n'
            '    <item><title>Version 1.1.49</title><sparkle:version>49</sparkle:version><sparkle:shortVersionString>1.1.49</sparkle:shortVersionString></item>\n'
            '    <item><title>Version 1.0.48</title><sparkle:version>48</sparkle:version><sparkle:shortVersionString>1.0.48</sparkle:shortVersionString></item>\n'
            '  </channel>\n'
            '</rss>\n'
        )
        with tempfile.TemporaryDirectory(prefix='flux-b25-21-') as d:
            tmp = Path(d)
            ac = tmp / 'appcast.xml'; ac.write_text(dup_feed, encoding='utf-8')
            sha_f = tmp / 'appcast.sha256'; sha_f.write_text(('f' * 64) + '\n', encoding='utf-8')
            with self.assertRaises(ValueError):
                ac_mod.prune_file(ac, max_items=2, output_sha256_file=sha_f)
            self.assertEqual(ac.read_text(encoding='utf-8'), dup_feed)
            self.assertEqual(sha_f.read_text(encoding='utf-8').strip(), 'f' * 64)
            # Pruning to 1 drops the conflicting build 49 and succeeds!
            ac_mod.prune_file(ac, max_items=1, output_sha256_file=sha_f)
            self.assertEqual(sha_f.read_text(encoding='utf-8').strip(), _sha256(ac))

        # B25-22: Fallback placement (RENAME_SWAP disabled) preserves in-place concurrent edit!
        with tempfile.TemporaryDirectory(prefix='flux-b25-22-') as d:
            tmp = Path(d)
            ac = tmp / 'appcast.xml'
            ac.write_bytes(b'INITIAL')
            orig_rename = os.rename
            def race_rename(src, dst):
                if Path(src) == ac:
                    # Simulate concurrent in-place edit right before fallback moves live occupant!
                    with open(ac, 'r+b') as fh:
                        fh.seek(0); fh.write(b'EDITOR!'); fh.truncate()
                return orig_rename(src, dst)
            old_env = os.environ.get('FLUX_TEST_DISABLE_RENAME_SWAP')
            os.environ['FLUX_TEST_DISABLE_RENAME_SWAP'] = '1'
            os.rename = race_rename
            try:
                with self.assertRaises(ValueError):
                    ac_mod._atomic_publish_checked_appcast(ac, 'GENERATED', b'INITIAL')
            finally:
                os.rename = orig_rename
                if old_env is None: os.environ.pop('FLUX_TEST_DISABLE_RENAME_SWAP', None)
                else: os.environ['FLUX_TEST_DISABLE_RENAME_SWAP'] = old_env
            self.assertEqual(ac.read_bytes(), b'EDITOR!', 'Fallback placement must restore concurrent in-place edit!')

        # B25-23: Replacing receipt with unrelated file at barrier MUST be preserved in BOTH write and prune!
        for mode in ('prune', 'write'):
            with tempfile.TemporaryDirectory(prefix=f'flux-b25-23-{mode}-') as d:
                tmp = Path(d)
                ac = tmp / 'appcast.xml'; ac.write_text(base_xml, encoding='utf-8')
                sha_f = tmp / 'appcast.sha256'; sha_f.write_text(('0' * 64) + '\n', encoding='utf-8')
                ready_f, rel_f = tmp / 'ready', tmp / 'rel'
                cmd = [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--output-sha256-file', str(sha_f)]
                stdin_data = None
                if mode == 'prune':
                    cmd += ['--prune-only', '--max-items', '1', str(ac)]
                else:
                    cmd += [str(ac), '1.0.20']
                    stdin_data = (
                        '    <item>\n'
                        '      <title>Version 1.0.20</title>\n'
                        '      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.0.20</link>\n'
                        '      <pubDate>Tue, 22 Dec 2026 11:00:00 +0000</pubDate>\n'
                        '      <description><![CDATA[new]]></description>\n'
                        '      <sparkle:version>20</sparkle:version>\n'
                        '      <sparkle:shortVersionString>1.0.20</sparkle:shortVersionString>\n'
                        '      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n'
                        '      <enclosure url="https://example.com/b.dmg" length="456" type="application/octet-stream" sparkle:edSignature="sig2=="/>\n'
                        '    </item>\n'
                    )
                with subprocess.Popen(
                    cmd, stdin=subprocess.PIPE if stdin_data else None,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                    env=_clean_env({
                        'FLUX_TEST_APPCAST_BARRIER_OP': mode,
                        'FLUX_TEST_APPCAST_BARRIER_READY_FILE': str(ready_f),
                        'FLUX_TEST_APPCAST_BARRIER_RELEASE_FILE': str(rel_f),
                    }),
                ) as proc:
                    if stdin_data:
                        proc.stdin.write(stdin_data); proc.stdin.close(); proc.stdin = None
                    dl = time.monotonic() + 8.0
                    while not ready_f.exists() and time.monotonic() < dl:
                        time.sleep(0.02)
                    sha_f.write_bytes(b'UNRELATED-COMPETING-FILE')
                    rel_f.write_text('go', encoding='utf-8')
                    out, err = proc.communicate(timeout=15)
                    self.assertNotEqual(proc.returncode, 0, out + err)
                self.assertEqual(sha_f.read_bytes(), b'UNRELATED-COMPETING-FILE', f'{mode}: competing receipt must be preserved!')

        # B25-24: Empty `<language/>` before `<item>` or `</channel>` gives exact insertion offset BEFORE next tag!
        raw1 = b'<rss><channel><language/><item/></channel></rss>'
        items1, langs1, close1, _ = ac_mod._locate_xml_structure_spans(raw1)
        self.assertEqual(raw1[langs1[0][0]:langs1[0][1]], b'<language/>')
        self.assertEqual(raw1[items1[0][0]:items1[0][1]], b'<item/>')
        self.assertEqual(langs1[0][1], items1[0][0])
        raw2 = b'<rss><channel><language/></channel></rss>'
        _, langs2, close2, _ = ac_mod._locate_xml_structure_spans(raw2)
        self.assertEqual(langs2[0][1], close2)
        raw3 = b'<rss><channel><language attr="a>b"/><item><child/></item><item></item></channel></rss>'
        items3, langs3, close3, _ = ac_mod._locate_xml_structure_spans(raw3)
        self.assertEqual(raw3[langs3[0][0]:langs3[0][1]], b'<language attr="a>b"/>')
        self.assertEqual(raw3[items3[0][0]:items3[0][1]], b'<item><child/></item>')
        self.assertEqual(raw3[items3[1][0]:items3[1][1]], b'<item></item>')
        self.assertEqual(items3[1][1], close3)

    # MARK: - B25-25..B25-28: Upstream watch, merged-PR negation, go/check.cjs non-void slash
    def test_b25_25_to_28_workflows_and_redirect(self):
        # B25-25 & B25-26 via Node against scripts/feishu-upstream-watch.cjs
        js_check = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const w = require({json.dumps(str(ROOT / 'scripts/feishu-upstream-watch.cjs'))});
            const issue = {{ title: 'Req', state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' }};
            const c12 = {{ id: 12, updated_at: '2026-12-22T02:00:00Z', user: {{ login: 'u' }}, body: 'v2', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-12' }};
            const c12v3 = {{ ...c12, body: 'v3' }};
            const meta = JSON.stringify([issue.title, issue.state, issue.state_reason, []]);

            (async () => {{
              // B25-25: Missing `comments` on established cursor -> zero saves/sends!
              let saves = 0, sends = 0;
              const missingComments = {{ version: 1, generation: 8, metadata: meta, commentDigests: {{ '12': 'a'.repeat(64) }} }};
              assert.throws(() => w.prepareNextDelivery(missingComments, issue, [c12], () => {{ saves++; }}, {{ allowBaselineInit: false }}), /comments/i);
              assert.equal(saves, 0);

              // B25-25: Unsupported version 42 with pending + retry -> zero saves/sends on BOTH prepare & deliver!
              const v42 = {{
                version: 42, generation: 8, metadata: meta, comments: {{}},
                pending: {{ url: c12.html_url, text: 'hi', eventKind: 'comment_created', nextState: {{ commentId: '12', updatedAt: c12.updated_at }} }},
              }};
              assert.throws(() => w.prepareNextDelivery(v42, issue, [c12], () => {{ saves++; }}, {{ allowBaselineInit: false, resolvePending: 'retry' }}), /Unsupported cursor version/i);
              await assert.rejects(() => w.deliverPending(v42, async () => {{ sends++; }}, () => {{ saves++; }}), /Unsupported cursor version/i);
              assert.equal(saves, 0);
              assert.equal(sends, 0);

              // B25-26 & B28-24: Digestless pending transition to T2 clears stale D1; same-timestamp
              // resolution requires explicit content digest confirmation so same-second edits are never
              // absorbed, while subsequent real edit at T2 fires ONE comment_edited!
              const d1 = '1'.repeat(64);
              const d2 = w.commentContentDigest(c12);
              const stDelivered = {{
                version: 1, generation: 2, metadata: meta,
                comments: {{ '12': '2026-12-22T01:00:00Z' }},
                commentDigests: {{ '12': d1 }},
                pending: {{ url: c12.html_url, text: 'legacy', eventKind: 'comment_edited', nextState: {{ commentId: '12', updatedAt: c12.updated_at }} }},
              }};
              assert.throws(() => w.prepareNextDelivery(stDelivered, issue, [c12], () => {{}}, {{
                allowBaselineInit: false,
                resolvePending: 'delivered',
                expectedPendingGeneration: String(stDelivered.generation),
                expectedPendingId: w.computePendingTransitionId(stDelivered.pending),
              }}), /same-second edit/i);
              const res1 = w.prepareNextDelivery(stDelivered, issue, [c12], () => {{}}, {{
                allowBaselineInit: false,
                resolvePending: 'delivered',
                expectedPendingGeneration: String(stDelivered.generation),
                expectedPendingId: w.computePendingTransitionId(stDelivered.pending),
                legacyCursor: `comment:12:${{c12.updated_at}}:${{d2}}`,
              }});
              assert.equal(res1.hasPending, false, 'Confirmed delivered T2 with matching digest must NOT requeue comment_edited!');
              const res2 = w.prepareNextDelivery(stDelivered, issue, [c12], () => {{}}, {{ allowBaselineInit: false }});
              assert.equal(res2.hasPending, false);
              const res3 = w.prepareNextDelivery(stDelivered, issue, [c12v3], () => {{}}, {{ allowBaselineInit: false }});
              assert.equal(res3.status, 'pending-prepared');
              assert.equal(stDelivered.pending.eventKind, 'comment_edited');

              // Same for deliverPending retry path: digestless delivery clears stale D1 and marks T2
              // unverified so same-timestamp upstream is NOT silently absorbed, while a newer timestamp T3 queues cleanly!
              const stDeliver = {{
                version: 1, generation: 2, metadata: meta,
                comments: {{ '12': '2026-12-22T01:00:00Z' }},
                commentDigests: {{ '12': d1 }},
                pending: {{ url: c12.html_url, text: 'legacy', eventKind: 'comment_edited', nextState: {{ commentId: '12', updatedAt: c12.updated_at }} }},
              }};
              await w.deliverPending(stDeliver, async () => {{}}, () => {{}});
              assert.equal(stDeliver.commentDigests['12'], undefined);
              assert.equal(stDeliver.unverifiedCommentTimestamps['12'], c12.updated_at);
              assert.throws(() => w.prepareNextDelivery(stDeliver, issue, [c12], () => {{}}, {{ allowBaselineInit: false }}), /without a content digest/i);
              const c12Later = {{ ...c12v3, updated_at: '2026-12-22T03:00:00Z' }};
              const res5 = w.prepareNextDelivery(stDeliver, issue, [c12Later], () => {{}}, {{ allowBaselineInit: false }});
              assert.equal(res5.status, 'pending-prepared');
            }})().catch(err => {{ console.error(err); process.exit(1); }});
        """)
        r_js = subprocess.run(['node', '-e', js_check], capture_output=True, text=True)
        self.assertEqual(r_js.returncode, 0, r_js.stdout + r_js.stderr)

        # B25-27: label-merged-pr.yml negation scope for coordinated adverbs & shared `and`-verbs + positive contrast!
        wf_txt = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
        m_start = wf_txt.index('const adv = ')
        m_end = wf_txt.index('const issueNumbers = [...issueSet];', m_start)
        snippet = wf_txt[m_start:m_end]
        pr_check = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            function extract(body) {{
              const proseParagraphs = [body];
              {snippet}
              return [...issueSet];
            }}
            assert.deepEqual(extract('Does not directly or indirectly fix #10.'), []);
            assert.deepEqual(extract('Does not yet fix #10 and resolve #11.'), []);
            assert.deepEqual(extract('Does not fix #10, resolve #11, and close #12.'), []);
            assert.deepEqual(extract('Does not directly or indirectly fix #10, but fixes #42.'), [42]);
            assert.deepEqual(extract('Does not fix #99, closes #46'), [46]);
        """)
        r_pr = subprocess.run(['node', '-e', pr_check], capture_output=True, text=True)
        self.assertEqual(r_pr.returncode, 0, r_pr.stdout + r_pr.stderr)

        # B25-28: go/check.cjs rejects `<textarea/><script ...></script></textarea>` and `<template/><script ...></script></template>`!
        with tempfile.TemporaryDirectory(prefix='flux-b25-28-') as d:
            tmp = Path(d)
            shutil.copy2(ROOT / 'go/redirect.js', tmp / 'redirect.js')
            for tag_name in ('textarea', 'template'):
                bad_html = tmp / f'bad-{tag_name}.html'
                bad_html.write_text(f'<{tag_name}/><script src="redirect.js"></script></{tag_name}>', encoding='utf-8')
                good_html = tmp / f'good-{tag_name}.html'
                good_html.write_text(f'<{tag_name}/><script src="redirect.js"></script></{tag_name}><script src="redirect.js"></script>', encoding='utf-8')
                chk = textwrap.dedent(f"""\
                    const assert = require('node:assert/strict');
                    const goCheck = require({json.dumps(str(ROOT / 'go/check.cjs'))});
                    assert.throws(() => goCheck.extractActiveLocalScripts({json.dumps(str(bad_html))}), /No active executable/);
                    const ok = goCheck.verifyRedirectPage({json.dumps(str(good_html))});
                    assert.equal(ok.length, 1);
                """)
                r_go = subprocess.run(['node', '-e', chk], capture_output=True, text=True)
                self.assertEqual(r_go.returncode, 0, r_go.stdout + r_go.stderr)

    # MARK: - B25-29..B25-33: Diagnostics process/launchctl parsing, baseline 125, ZIP deadline, exact signal codes
    def test_b25_29_to_33_diagnostics_hardening(self):
        upd_txt = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        ql_txt = (ROOT / 'scripts/diagnose-quicklook-session.sh').read_text(encoding='utf-8')

        # B25-29: Malformed elapsed field (path!) & near-match `UpdaterXapp` MUST NOT enter processes.txt!
        p_start = upd_txt.index('FLUX_AWK_APP="$app" FLUX_AWK_CACHE=')
        p_end = upd_txt.index('\' "$raw/sample-$sample-processes.txt"', p_start) + 1
        proc_awk = upd_txt[p_start:p_end].split("'\n", 1)[1][:-1]
        with tempfile.TemporaryDirectory(prefix='flux-b25-29-') as d:
            tmp = Path(d)
            inp = tmp / 'ps.txt'
            pids = tmp / 'pids.txt'
            cache = '/Users/u/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle/Launcher/'
            inp.write_text(
                '  10   1 00:12 /Applications/FluxMarkdown.app/Contents/MacOS/FluxMarkdown\n'
                '  23   4 /Users/Name/report.md /Applications/FluxMarkdown.app/Contents/MacOS/FluxMarkdown\n'
                f'  24   1 01:02:03 {cache}x/UpdaterXapp/Contents/MacOS/Updater\n'
                f'  25   1 1-02:03:04 {cache}x/Updater.app/Contents/MacOS/Updater\n',
                encoding='utf-8',
            )
            r_ps = subprocess.run(
                ['/usr/bin/awk', '-v', 'sample=1', proc_awk, str(inp)],
                env={**os.environ, 'FLUX_AWK_APP': '/Applications/FluxMarkdown.app', 'FLUX_AWK_CACHE': cache, 'FLUX_AWK_PIDS': str(pids)},
                capture_output=True, text=True, check=True,
            )
            self.assertNotIn('/Users/Name/report.md', r_ps.stdout)
            self.assertNotIn('pid=24 ', r_ps.stdout)
            self.assertIn('pid=10 ', r_ps.stdout)
            self.assertIn('pid=25 ', r_ps.stdout)
            self.assertIn('processRowMalformed=true', r_ps.stdout)

        # B25-30: Literal braces inside launchctl environment scalars (`CURLY => }`, `CURLY => {`)!
        l_start = upd_txt.index('/usr/bin/awk -v sample="$sample" -v domain="$domain"')
        l_end = upd_txt.index('\' "$raw/sample-$sample-$domain-$job.txt"', l_start) + 1
        lctl_awk = upd_txt[l_start:l_end].split("'\n", 1)[1][:-1]
        with tempfile.TemporaryDirectory(prefix='flux-b25-30-') as d:
            tmp = Path(d)
            job_f = tmp / 'job.txt'
            pids_f = tmp / 'pids.txt'
            job_f.write_text(textwrap.dedent("""\
                gui/501/com.xykong.Markdown-sparkle-updater = {
                    state = running
                    pid = 123
                    environment = {
                        CURLY => }
                        state = exited
                        pid = 999
                        CURLY => {
                        EXTRA_OPEN => {
                    }
                    last exit code = 0
                }
            """), encoding='utf-8')
            r_lc = subprocess.run(
                ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater',
                 lctl_awk, str(job_f)],
                env={**os.environ, 'FLUX_AWK_PIDS': str(pids_f)},
                capture_output=True, text=True, check=True,
            )
            self.assertIn('state=running', r_lc.stdout)
            self.assertIn('pid=123', r_lc.stdout)
            self.assertNotIn('exited', r_lc.stdout)
            self.assertNotIn('999', r_lc.stdout)
            self.assertNotIn('Ambiguous', r_lc.stdout)
            self.assertEqual(pids_f.read_text().strip(), '123')

        # B25-31: Quick Look baseline status preserves `unresolved` when baseline_exit=125 even if timeout marker exists!
        self.assertIn('if [ "$baseline_exit" -eq 125 ]; then\n  baseline_state=unresolved', ql_txt)

        # B25-32: Packaging step enforces passed absolute monotonic deadline AND exits 124 if already expired!
        for script_path, fn_name in (
            (ROOT / 'scripts/diagnose-update.sh', 'run_packaging_step_bounded_out'),
            (ROOT / 'scripts/diagnose-quicklook-session.sh', 'run_packaging_step_bounded'),
        ):
            src = script_path.read_text(encoding='utf-8')
            self.assertIn('my ($deadline_ms, $out_file, @cmd) = @ARGV;', src)
            self.assertIn('exit 125 if !$reaped || kill(0, -$cpid);', src)
            self.assertIn('exit 124 if $timed_out || clock_gettime(CLOCK_MONOTONIC) > $dl;', src)

        # B25-33: Direct HUP (129), INT (130), TERM (143) signal latching in diagnostic supervisors!
        self.assertIn('exit(128 + ($stop_sig || 15)) if $stop_trigger eq "signal";', upd_txt)
        self.assertIn('exit(128 + ($stop_sig || 15)) if $stop_trigger eq "signal";', ql_txt)
        with tempfile.TemporaryDirectory(prefix='flux-b25-33-') as d:
            tmp = Path(d)
            # Extract start_supervised_bg from diagnose-quicklook-session.sh and drive HUP, INT, TERM!
            m_bg = re.search(r'(start_supervised_bg\(\)\{.*?\n\})', ql_txt, re.S)
            self.assertIsNotNone(m_bg)
            for sig, expected_rc in ((signal.SIGHUP, 129), (signal.SIGINT, 130), (signal.SIGTERM, 143)):
                stop_f = tmp / f'bg-{expected_rc}.stop'
                out_f = tmp / f'bg-{expected_rc}.out'
                err_f = tmp / f'bg-{expected_rc}.err'
                with subprocess.Popen(
                    ['/bin/bash', '-c', f'{m_bg.group(1)}\nstart_supervised_bg "{stop_f}" 30 "{out_f}" "{err_f}" /bin/sleep 30\necho $!\nwait $!\nexit $?'],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                ) as driver:
                    sup_pid = int(driver.stdout.readline().strip())
                    time.sleep(0.15)
                    os.kill(sup_pid, sig)
                    driver.communicate(timeout=8)
                    self.assertEqual(driver.returncode, expected_rc, f'Signal {sig.name} should return {expected_rc}, got {driver.returncode}')

    # MARK: - B25-34..B25-37: Asset closure symlink containment, duplicate attrs/template/, CSS tokenizer, media clauses
    def test_b25_34_to_37_asset_closure_hardening(self):
        ac = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'asset_closure_b25')

        # B25-34: Symlinked Resources/dist pointing outside Resources is rejected!
        with tempfile.TemporaryDirectory(prefix='flux-b25-34-') as d:
            tmp = Path(d)
            ext_dist = tmp / 'external-dist'
            (ext_dist / 'assets').mkdir(parents=True)
            (ext_dist / 'index.html').write_text('<!doctype html>', encoding='utf-8')
            res = tmp / 'App.app/Contents/Resources'
            res.mkdir(parents=True)
            (res / 'dist').symlink_to(ext_dist)
            with self.assertRaises(ValueError):
                ac.resolve_renderer_root(res)
            with self.assertRaises(ValueError):
                ac.resolve_renderer_root(tmp / 'App.app')
            # Replace symlink with ordinary directory -> resolves cleanly!
            (res / 'dist').unlink()
            (res / 'dist').mkdir()
            self.assertEqual(ac.resolve_renderer_root(res), (res / 'dist').resolve())
        proj_yml = (ROOT / 'project.yml').read_text(encoding='utf-8')
        self.assertIn('if [ -L "$root_path" ]; then', proj_yml)

        # B25-35: Duplicate type/src attrs rejected AND `<template/>` keeps contents inert until `</template>`!
        for bad_html in (
            '<script type="text/plain" type="module" src="assets/entry.js"></script>',
            '<script type="module" src="assets/wrong.js" src="assets/entry.js"></script>',
        ):
            p = ac.EntryAssetParser()
            with self.assertRaises(ValueError):
                p.feed(bad_html)
        p_tpl = ac.EntryAssetParser()
        p_tpl.feed('<template/><script type="module" src="assets/entry.js"></script></template>')
        self.assertEqual(p_tpl.module_scripts, [], '<template/> must stay inert until </template>!')
        p_ok = ac.EntryAssetParser()
        p_ok.feed('<script type="module" src="assets/entry.js"></script>')
        self.assertEqual(p_ok.module_scripts, ['assets/entry.js'])

        # B25-36: Compact `@import"absent.css";` parsed; `content:"url(ghost.svg)"` ignored!
        imps, urls = ac._extract_css_local_dependencies('@import"absent.css"; p::before{content:"url(ghost.svg)";background:url(real.png)}')
        self.assertEqual(imps, ['absent.css'])
        self.assertEqual(urls, ['real.png'])

        # B25-37: Mutually exclusive width and color-scheme media clauses return False; valid/negated intervals work!
        self.assertEqual(ac._evaluate_screen_media_query('screen and (min-width: 1200px) and (max-width: 400px)'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('screen and (prefers-color-scheme: light) and (prefers-color-scheme: dark)'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('screen and (min-width: 400px) and (max-width: 1200px)'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query('print, screen and (min-width: 400px) and (max-width: 1200px)'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query('not (min-width: 100px) and (max-width: 2000px)'), (False, None))
        # B28-38: Ungrouped condition-only `not (a) and (b)` is invalid per CSS MQ4 (`not all` -> False),
        # while typed `not screen and (min-width: 1200px) and (max-width: 400px)` is valid and matches screen!
        self.assertEqual(ac._evaluate_screen_media_query('not (min-width: 1200px) and (max-width: 400px)'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('not screen and (min-width: 1200px) and (max-width: 400px)'), (True, None))

    # MARK: - B25-38..B25-48: Issue 64 instrumentation, fonts, memory monitor, HTTP probe, supervisor, review packet, JS diagnostics
    def test_b25_38_to_48_issue64_harnesses(self):
        # B25-38: Instrumentation snippet in compare.sh succeeds against real RendererBundleSchemeHandler.swift!
        cmp_sh = (ROOT / 'scripts/research/issue64-math/compare.sh').read_text(encoding='utf-8')
        inst_py = _extract_heredoc(ROOT / 'scripts/research/issue64-math/compare.sh', 'PY')
        self.assertLess(cmp_sh.index("<<'PY'"), cmp_sh.index('npm ci'), 'Instrumentation check must run BEFORE npm ci!')
        with tempfile.TemporaryDirectory(prefix='flux-b25-38-') as d:
            tmp = Path(d)
            r_inst = subprocess.run([sys.executable, '-', str(ROOT), str(tmp)], input=inst_py, capture_output=True, text=True)
            self.assertEqual(r_inst.returncode, 0, r_inst.stderr)
            traced = (tmp / 'RendererBundleSchemeHandler.swift').read_text(encoding='utf-8')
            self.assertEqual(traced.count('fputs("ASSET \\(data.count) \\(url.absoluteString)\\n", stderr)'), 1)

        # B25-39: CHTML font verification rejects fallback-only evidence in BOTH compare.py and compare.js!
        cmp_py = _load_py_module(ROOT / 'scripts/research/issue64-math/compare.py', 'cmp_b25_39')
        with self.assertRaises(SystemExit):
            cmp_py._verify_font_status(
                [{'family': 'Fallback', 'status': 'loaded', 'used': True}],
                'chtml', 'fallback-only', used_font_families=['Fallback'],
            )
        with self.assertRaises(SystemExit):
            cmp_py._verify_font_status(
                [{'family': 'Fallback', 'status': 'loaded', 'used': True}],
                'chtml', 'stack-fallback-only', used_font_families=['MJXZERO', 'Fallback'],
            )
        cmp_py._verify_font_status(
            [{'family': 'MJXZERO', 'status': 'loaded', 'used': True}],
            'chtml', 'valid-math-face', used_font_families=['MJXZERO', 'Fallback'],
        )
        cmp_js = (ROOT / 'scripts/research/issue64-math/compare.js').read_text(encoding='utf-8')
        self.assertIn('isExpectedMathFontFamily', cmp_js)

        # B25-40: Interrupting monitor-memory.py while watcher is paused between worker spawn & PID write cleans up BOTH groups!
        with tempfile.TemporaryDirectory(prefix='flux-b25-40-') as d:
            tmp = Path(d)
            out_dir = tmp / 'out'
            fake_probe = tmp / 'fake-probe.sh'
            fake_probe.write_text('#!/bin/sh\nsleep 30\n', encoding='utf-8')
            fake_probe.chmod(0o755)
            b_ready = tmp / 'watcher.ready'
            b_rel = tmp / 'watcher.rel'
            with subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(fake_probe), str(out_dir)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env=_clean_env({
                    'FLUX_TEST_WATCHER_BARRIER_READY_FILE': str(b_ready),
                    'FLUX_TEST_WATCHER_BARRIER_RELEASE_FILE': str(b_rel),
                    'FLUX_MONITOR_MAX_SECONDS': '20',
                }),
            ) as mon:
                dl = time.monotonic() + 8.0
                while not b_ready.is_file() and time.monotonic() < dl:
                    time.sleep(0.02)
                self.assertTrue(b_ready.is_file(), 'Watcher did not hit post-spawn pre-metadata barrier!')
                worker_pid = int(b_ready.read_text().strip())
                mon.send_signal(signal.SIGTERM)
                mon.communicate(timeout=10)
            time.sleep(0.15)
            worker_alive = True
            try:
                os.killpg(worker_pid, 0)
            except ProcessLookupError:
                worker_alive = False
            self.assertFalse(worker_alive, f'Worker PGID {worker_pid} leaked when monitor interrupted before PID handshake!')

        # B25-41 & B25-47: Second signal during HTTP probe teardown & exact 3 distinct MathML case IDs!
        http_mod = _load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'http_b25')
        with self.assertRaises(ValueError):
            dup_c = {'caseId': 'mglyph', 'sourcePreserved': True, 'followingFormulaRendered': True, 'exportRejected': True, 'feedbackTriggerPresent': True}
            http_mod.validate_probe_outputs('{"loaded":true}', json.dumps({'cases': [dup_c, dup_c, dup_c], 'recovered': True}))
        with self.assertRaises(ValueError):
            unk = [
                {'caseId': cid, 'sourcePreserved': True, 'followingFormulaRendered': True, 'exportRejected': True, 'feedbackTriggerPresent': True}
                for cid in ('mglyph', 'svg-image', 'unknown-case')
            ]
            http_mod.validate_probe_outputs('{"loaded":true}', json.dumps({'cases': unk, 'recovered': True}))
        perm = [
            {'caseId': cid, 'sourcePreserved': True, 'followingFormulaRendered': True, 'exportRejected': True, 'feedbackTriggerPresent': True}
            for cid in ('html-image', 'mglyph', 'svg-image')
        ]
        _, vm = http_mod.validate_probe_outputs(
            '{"loaded":true}',
            json.dumps({'cases': perm, 'recovered': True, 'recoveryFormulaRendered': True, 'recoveryFormulaText': 'y=2'}),
        )
        self.assertEqual({c['caseId'] for c in vm['cases']}, {'mglyph', 'svg-image', 'html-image'})
        # B25-41: Second signal (HUP) delivered during TERM grace must NOT abort KILL escalation or lose 143!
        with tempfile.TemporaryDirectory(prefix='flux-b25-41-') as d:
            tmp = Path(d)
            # Launch _run_probe_bounded in a subprocess with a TERM-ignoring child, send TERM then HUP!
            child_pid_f = tmp / 'child.pid'
            driver_code = textwrap.dedent(f"""\
                import importlib.util, sys
                spec = importlib.util.spec_from_file_location('hm', {json.dumps(str(ROOT / 'scripts/issue64/verify-math-resource-http.py'))})
                hm = importlib.util.module_from_spec(spec); spec.loader.exec_module(hm)
                rc, _, _ = hm._run_probe_bounded(['/bin/bash', '-c', 'trap "" TERM; echo $$ > {child_pid_f}; sleep 30'], 30.0)
                sys.exit(rc)
            """)
            with subprocess.Popen([sys.executable, '-c', driver_code], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as drv:
                dl = time.monotonic() + 5.0
                while not child_pid_f.is_file() and time.monotonic() < dl:
                    time.sleep(0.02)
                self.assertTrue(child_pid_f.is_file())
                cpid = int(child_pid_f.read_text().strip())
                drv.send_signal(signal.SIGTERM)
                time.sleep(0.2)
                drv.send_signal(signal.SIGHUP)  # Second signal during 1.5s TERM grace!
                drv.communicate(timeout=10)
                self.assertEqual(drv.returncode, 143, 'Must complete escalation and return FIRST signal status 143!')
            alive = True
            try:
                os.killpg(cpid, 0)
            except ProcessLookupError:
                alive = False
            self.assertFalse(alive, 'TERM-resistant child must be KILL-reaped despite second signal during grace!')

        # B25-42, B25-43, B25-44, B25-45 (Perl): Stage supervisor non-finite timeout, shared log, interrupted state, waitpid ECHILD!
        with tempfile.TemporaryDirectory(prefix='flux-b25-42-') as d:
            tmp = Path(d)
            # B25-42: Non-finite/invalid timeouts rejected BEFORE spawn!
            spawn_marker = tmp / 'spawned'
            for bad_t in ('NaN', 'Inf', '1e999', '0', '-5'):
                r_t = subprocess.run(
                    ['/bin/bash', '-c', f'source "{ROOT}/scripts/issue64/stage-supervisor.sh"; run_supervised_stage "bad-t" "{bad_t}" - - "{tmp}" -- /usr/bin/touch "{spawn_marker}"'],
                    env=_clean_env(), capture_output=True, text=True,
                )
                self.assertEqual(r_t.returncode, 2, f'Timeout {bad_t!r} should fail with rc=2 before spawn!')
            self.assertFalse(spawn_marker.exists(), 'Invalid timeout must NEVER spawn child!')

            # B25-43: Shared stdout/stderr log path MUST NOT clobber stderr with stdout!
            shared_log = tmp / 'native-suite.log'
            r_log = subprocess.run(
                ['/bin/bash', '-c',
                 f'source "{ROOT}/scripts/issue64/stage-supervisor.sh"; '
                 f'run_supervised_stage_rc "shared" 10 "{shared_log}" "{shared_log}" "{tmp}" -- '
                 f'{sys.executable} -c "import sys; sys.stderr.write(\'Environment: test window could not acquire focus\\n\'); sys.stderr.flush(); sys.stdout.write(\'PROGRESS-LINE\\n\'); sys.stdout.flush()"'],
                env=_clean_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_log.returncode, 0, r_log.stderr)
            log_txt = shared_log.read_text(encoding='utf-8')
            self.assertIn('Environment: test window could not acquire focus', log_txt)
            self.assertIn('PROGRESS-LINE', log_txt)

            # B25-44: run_supervised_stage preserves `interrupted` in incomplete-stage.json for exit 143!
            inc_dir = tmp / 'inc'
            inc_dir.mkdir()
            r_sig = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/issue64/stage-supervisor.sh"; run_supervised_stage "sig-stage" 10 - - "{inc_dir}" -- /bin/sh -c \'kill -TERM $$\''],
                env=_clean_env(), capture_output=True, text=True,
            )
            self.assertEqual(r_sig.returncode, 143)
            inc = json.loads((inc_dir / 'incomplete-stage.json').read_text(encoding='utf-8'))
            self.assertEqual(inc['status'], 'interrupted')
            self.assertEqual(inc['exitCode'], 143)

        # B25-46: build-review-packet.py rejects missing/null pdfSha256 in candidate AND recovery structure!
        brp = _load_py_module(ROOT / 'scripts/issue64/build-review-packet.py', 'brp_b25_46')
        cand_sha = 'a' * 64
        rec_sha = 'b' * 64
        base_ev = {
            'invalidExport': {'exitCode': 1, 'outputCreated': False, 'reason': 'mathematics-blocker-prepare-export', 'stage': 'prepare-export'},
            'candidatePDFSha256': cand_sha,
            'candidateCommit': 'c' * 40,
            'executableSha256': 'd' * 64,
            'candidateProvenance': 'verified-build-record:rec1',
        }
        for bad_struct in (
            {'pages': 2, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
            {'pages': 2, 'pdfSha256': None, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
            {'pages': 2, 'pdfSha256': 'e' * 64, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
        ):
            with self.assertRaises(ValueError):
                brp.validate_export_evidence({**base_ev, 'structure': bad_struct}, cand_sha)
            with self.assertRaises(ValueError):
                brp.validate_export_evidence({
                    **base_ev,
                    'structure': {'pages': 2, 'pdfSha256': cand_sha, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
                    'recoveryExport': {'pdfSha256': rec_sha, 'structure': bad_struct},
                }, cand_sha)
        ok_res = brp.validate_export_evidence({
            **base_ev,
            'structure': {'pages': 2, 'pdfSha256': cand_sha, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]},
            'recoveryExport': {'pdfSha256': rec_sha, 'structure': {'pages': 2, 'pdfSha256': rec_sha, 'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}]}},
        }, cand_sha)
        self.assertTrue(ok_res['structureComplete'])
        self.assertTrue(ok_res['recoveryStructureComplete'])

        # B25-48: Multiline JS diagnostic cannot spoof column-0 PROBE_WEB_CONTENT_PID!
        sys.path.insert(0, str(ROOT / 'scripts/research/issue64-math'))
        try:
            pi = _load_py_module(ROOT / 'scripts/research/issue64-math/process_identity.py', 'pi_b25_48')
            line = pi.format_js_diagnostic('msg\nPROBE_WEB_CONTENT_PID 6789')
            self.assertIsNone(pi.web_content_pid(line))
            self.assertEqual(pi.web_content_pid(line + 'PROBE_WEB_CONTENT_PID 1234\n'), 1234)
        finally:
            sys.path.pop(0)

    # MARK: - B25-49 & B25-50: Test isolation of ambient FLUX_QL_USER_COMMIT_STATE_FILE and APPCAST_DIGEST_OUT
    def test_b25_49_and_50_test_environment_isolation(self):
        # B25-49: Exporting an outer FLUX_QL_USER_COMMIT_STATE_FILE must remain byte-identical during test-install-signing.sh!
        with tempfile.TemporaryDirectory(prefix='flux-b25-49-') as d:
            tmp = Path(d)
            outer_state = tmp / 'outer-ql-state.json'
            orig_bytes = (json.dumps({'schema_version': 2, 'epoch': 'outer-epoch-1234', 'commit_seq': 7, 'pending_commit': None}) + '\n').encode('utf-8')
            outer_state.write_bytes(orig_bytes)
            r_sign = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-install-signing.sh')],
                cwd=ROOT,
                env=_clean_env({'FLUX_QL_USER_COMMIT_STATE_FILE': str(outer_state)}),
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r_sign.returncode, 0, r_sign.stdout + r_sign.stderr)
            self.assertEqual(outer_state.read_bytes(), orig_bytes, 'test-install-signing.sh must NEVER mutate ambient FLUX_QL_USER_COMMIT_STATE_FILE!')

        # B25-50: Exporting an outer APPCAST_DIGEST_OUT must remain byte-identical during round19 concurrent appcast test!
        with tempfile.TemporaryDirectory(prefix='flux-b25-50-') as d:
            tmp = Path(d)
            outer_digest = tmp / 'outer-appcast.sha256'
            orig_digest = (('c' * 64) + '\n').encode('utf-8')
            outer_digest.write_bytes(orig_digest)
            r_r19 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/tests/round19-scripts-hardening.test.py'),
                 'Round19ScriptsHardeningTests.test_b19_12_concurrent_appcast_prune_and_insert_serialize_without_losing_item'],
                cwd=ROOT,
                env=_clean_env({'APPCAST_DIGEST_OUT': str(outer_digest)}),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_r19.returncode, 0, r_r19.stdout + r_r19.stderr)
            self.assertEqual(outer_digest.read_bytes(), orig_digest, 'Round 19 concurrent appcast test must NEVER overwrite ambient APPCAST_DIGEST_OUT!')


if __name__ == '__main__':
    unittest.main()
