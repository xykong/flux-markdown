#!/usr/bin/env python3
"""Isolated regression tests for Round 24 Codex build/scripts/tests audit (B24-01..B24-45)."""

from __future__ import annotations

import hashlib
import importlib.util
import io
import json
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R24 = create_suite_ql_isolation_dir('flux-r24-ql-')
def _clean_git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_')}
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = os.devnull
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R24)
    if extra:
        env.update(extra)
    return env


def _init_repo(repo: Path, env: dict[str, str]) -> None:
    subprocess.run(['git', 'init', '-q', '-b', 'master'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'config', 'user.email', 'test@example.com'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'add', '.'], cwd=repo, env=env, check=True)
    subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=repo, env=env, check=True)


def _make_signed_fake_app(app: Path, marker: str = 'v1') -> None:
    (app / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
    (app / 'Contents/Resources').mkdir(parents=True, exist_ok=True)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.xykong.Markdown',
        'CFBundleExecutable': 'FluxMarkdown',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': '10',
        'CFBundleShortVersionString': '1.0.10',
    }))
    (app / 'Contents/Resources/marker').write_text(marker, encoding='utf-8')
    exe = app / 'Contents/MacOS/FluxMarkdown'
    exe.write_text(textwrap.dedent("""\
        #!/bin/bash
        case "${1:-}" in
            --default-md-state)
                printf '%s' '{"net.daringfireball.markdown":"com.example.Editor"}'
                exit 0 ;;
            --repair-quicklook)
                printf 'editor_verification=ok\\n'
                exit 0 ;;
            --register-only)
                printf 'flux_register_only_ack=%s\\n' "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}"
                exit 0 ;;
            *) exit 0 ;;
        esac
    """), encoding='utf-8')
    exe.chmod(0o755)
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True, capture_output=True)


class Round24ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B24-01 & B24-04 & B24-05 & B24-06: Installer Quick Look ordering, epoch & env isolation
    def test_b24_01_post_rename_readback_failure_preserves_pending_commit_and_ordering(self):
        # Verify ZERO literal python3 references in vendor installer!
        vendor_text = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        self.assertNotIn('python3', vendor_text.lower())

        with tempfile.TemporaryDirectory(prefix='flux-b24-01-') as d:
            tmp = Path(d)
            fake_home = tmp / 'home'
            fake_home.mkdir()
            src_app = tmp / 'src/FluxMarkdown.app'
            _make_signed_fake_app(src_app, 'new-b')
            dest_b = tmp / 'destB'
            dest_b.mkdir()
            lock_file = tmp / 'ql.lock'
            state_file = tmp / 'ql-state.json'
            state_file.write_text(json.dumps({
                'schema_version': 2,
                'epoch': 'epoch-live',
                'commit_seq': 5,
                'last_target': str(tmp / 'destA/FluxMarkdown.app'),
                'last_writer': 'vendor',
                'last_tx_id': 'tx-a',
                'pending_commit': None,
            }) + '\n', encoding='utf-8')

            stub_bin = tmp / 'bin'
            stub_bin.mkdir()
            defaults_shim = stub_bin / 'defaults'
            defaults_shim.write_text(textwrap.dedent("""\
                #!/bin/sh
                if [ "${1:-}" = "export" ]; then
                    if [ "${3:-}" != "" ] && [ "${3:-}" != "-" ]; then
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
            noop_shim = stub_bin / 'noop'
            noop_shim.write_text('#!/bin/sh\nexit 0\n', encoding='utf-8')
            noop_shim.chmod(0o755)

            env = {
                'HOME': str(fake_home),
                'PATH': f'{stub_bin}:/usr/bin:/bin:/usr/sbin:/sbin',
                'TMPDIR': str(tmp),
                'FLUX_QL_USER_LOCK_FILE': str(lock_file),
                'FLUX_QL_USER_COMMIT_STATE_FILE': str(state_file),
                'FLUX_DEFAULTS_BIN': str(defaults_shim),
                'FLUX_PLUGINKIT_BIN': str(noop_shim),
                'FLUX_LSREGISTER_BIN': str(noop_shim),
                'FLUX_TEST_FAIL_COMMIT_TXN_READBACK': '1',
            }
            res_b = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src_app), '--appdir', str(dest_b)],
                env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(res_b.returncode, 0)
            # Destination B journal was replaced with phase=committed, AND pending_commit MUST survive!
            st_after_fail = json.loads(state_file.read_text(encoding='utf-8'))
            self.assertIsInstance(st_after_fail.get('pending_commit'), dict, f'{st_after_fail}\nSTDOUT:\n{res_b.stdout}\nSTDERR:\n{res_b.stderr}')
            self.assertEqual(st_after_fail['commit_seq'], 5)

            # Now run ql_rollback_superseded_by_later_commit for A (base_seq=5, epoch='epoch-live'):
            # It MUST reconcile B's pending_commit first, advancing seq 5 -> 6 and returning 0 (superseded)!
            probe_cmd = (
                f'ql_user_commit_state_file="{state_file}"; target="{tmp}/destA/FluxMarkdown.app"; '
                f'eval "$(sed -n "/^read_ql_user_commit_state()/,/^remove_verified_bundle_quarantined()/p" '
                f'"{ROOT}/scripts/install-flux-markdown.sh" | sed "\\$d")"; '
                f'ql_rollback_superseded_by_later_commit 5 epoch-live'
            )
            res_sup = subprocess.run(['/bin/bash', '-c', probe_cmd], env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(res_sup.returncode, 0, res_sup.stdout + res_sup.stderr)
            st_reconciled = json.loads(state_file.read_text(encoding='utf-8'))
            self.assertEqual(st_reconciled['commit_seq'], 6)
            self.assertIsNone(st_reconciled.get('pending_commit'))

    def test_b24_04_prior_epoch_replay_never_advances_new_epoch_or_clobbers_metadata(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-04-') as d:
            tmp = Path(d)
            state_file = tmp / 'ql-state.json'
            # Live state is epoch F at commit_seq=0, writer=dev, target=/Apps/F
            state_file.write_text(json.dumps({
                'schema_version': 2,
                'epoch': 'epoch-F',
                'commit_seq': 0,
                'last_target': '/Apps/F',
                'last_writer': 'dev',
                'last_tx_id': 'tx-f0',
                'pending_commit': None,
            }) + '\n', encoding='utf-8')

            # Replay old epoch-E committed journal (base=4) via advance_ql_user_commit_seq in BOTH installers!
            for script_name, var_name in (
                ('scripts/install-flux-markdown.sh', 'ql_user_commit_state_file'),
                ('scripts/install.sh', 'QL_USER_COMMIT_STATE_FILE'),
            ):
                cmd = (
                    f'{var_name}="{state_file}"; '
                    f'eval "$(sed -n "/^advance_ql_user_commit_seq()/,/^ql_rollback_superseded_by_later_commit()/p" '
                    f'"{ROOT}/{script_name}" | sed "\\$d")"; '
                    f'advance_ql_user_commit_seq "/Apps/OldE" 4 "tx-e4" "epoch-E"'
                )
                r = subprocess.run(['/bin/bash', '-c', cmd], capture_output=True, text=True, timeout=15)
                self.assertEqual(r.returncode, 0, f'{script_name}: {r.stdout}{r.stderr}')
                st = json.loads(state_file.read_text(encoding='utf-8'))
                self.assertEqual(st['epoch'], 'epoch-F')
                self.assertEqual(st['commit_seq'], 0, f'{script_name} wrongly advanced epoch-F on epoch-E replay!')
                self.assertEqual(st['last_target'], '/Apps/F')
                self.assertEqual(st['last_writer'], 'dev')
                self.assertEqual(st['last_tx_id'], 'tx-f0')

            # Also verify idempotent/superseded replay in SAME epoch preserves newer writer metadata!
            state_file.write_text(json.dumps({
                'schema_version': 2,
                'epoch': 'epoch-E',
                'commit_seq': 7,
                'last_target': '/Apps/Newer',
                'last_writer': 'dev',
                'last_tx_id': 'tx-newer',
                'pending_commit': None,
            }) + '\n', encoding='utf-8')
            cmd_idem = (
                f'ql_user_commit_state_file="{state_file}"; '
                f'eval "$(sed -n "/^advance_ql_user_commit_seq()/,/^ql_rollback_superseded_by_later_commit()/p" '
                f'"{ROOT}/scripts/install-flux-markdown.sh" | sed "\\$d")"; '
                f'advance_ql_user_commit_seq "/Apps/Older" 4 "tx-older" "epoch-E"'
            )
            r_idem = subprocess.run(['/bin/bash', '-c', cmd_idem], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_idem.returncode, 0, r_idem.stdout + r_idem.stderr)
            st_idem = json.loads(state_file.read_text(encoding='utf-8'))
            self.assertEqual(st_idem['commit_seq'], 7)
            self.assertEqual(st_idem['last_target'], '/Apps/Newer')
            self.assertEqual(st_idem['last_writer'], 'dev')
            self.assertEqual(st_idem['last_tx_id'], 'tx-newer')

    # MARK: - B24-02 & B24-13: Canonical DMG basename & byte-identical latest manifest alias
    def test_b24_02_and_b24_13_manifest_canonical_dmg_name_and_byte_alias(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-02-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'build/artifacts').mkdir(parents=True)
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/release-manifest.py', repo / 'scripts/release-manifest.py')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            (repo / 'CHANGELOG.md').write_text('# Changelog\n\n## [1.2.3]\n- Fix\n', encoding='utf-8')
            tarball_bytes = b'tarball-b24'
            tarball_sha = hashlib.sha256(tarball_bytes).hexdigest()
            tarball_rmd = subprocess.check_output(['openssl', 'dgst', '-rmd160'], input=tarball_bytes).decode().strip().split()[-1]
            (repo / 'macports/Portfile').write_text(
                f'github.setup        xykong flux-markdown 1.2.3 v\n'
                f'checksums           rmd160  {tarball_rmd} \\\n'
                f'                    sha256  {tarball_sha} \\\n'
                f'                    size    {len(tarball_bytes)}\n',
                encoding='utf-8',
            )
            env = _clean_git_env()
            _init_repo(repo, env)
            subprocess.run(['git', 'tag', 'v1.2.3'], cwd=repo, env=env, check=True)
            head_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()
            tag_oid = subprocess.check_output(['git', 'rev-parse', 'v1.2.3'], cwd=repo, env=env, text=True).strip()

            (repo / 'build/artifacts/FluxMarkdown-1.2.3-macports-source.tar.gz').write_bytes(tarball_bytes)
            notes = repo / 'release_notes_tmp.md'
            notes.write_text('# Notes\n', encoding='utf-8')
            (repo / 'build/artifacts/prep-v1.2.3.json').write_text(json.dumps({
                'version': '1.2.3', 'tag': 'v1.2.3', 'commit': head_oid, 'tag_oid': tag_oid,
                'changelog_sha256': _sha256(repo / 'CHANGELOG.md'), 'notes_sha256': _sha256(notes),
            }), encoding='utf-8')

            # B24-02: Custom DMG basename `Candidate.dmg` MUST be rejected at write!
            bad_dmg = repo / 'build/artifacts/Candidate.dmg'
            bad_dmg.write_bytes(b'candidate-dmg')
            r_bad = subprocess.run(
                [sys.executable, str(repo / 'scripts/release-manifest.py'), 'write', '--expected-dmg-path', str(bad_dmg)],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn('FluxMarkdown.dmg', r_bad.stderr)

            # Canonical FluxMarkdown.dmg succeeds!
            good_dmg = repo / 'build/artifacts/FluxMarkdown.dmg'
            good_dmg.write_bytes(b'canonical-dmg')
            r_ok = subprocess.run(
                [sys.executable, str(repo / 'scripts/release-manifest.py'), 'write', '--expected-dmg-path', str(good_dmg)],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

            # B24-13: Compact versioned manifest + pretty latest copy MUST fail verify until repaired,
            # and --repair-latest-alias copies exact frozen versioned bytes without touching versioned!
            v_mf = repo / 'build/artifacts/release-manifest-v1.2.3.json'
            l_mf = repo / 'build/artifacts/release-manifest.json'
            compact_bytes = (json.dumps(json.loads(v_mf.read_text(encoding='utf-8')), separators=(',', ':')) + '\n').encode('utf-8')
            v_mf.write_bytes(compact_bytes)
            r_div = subprocess.run(
                [sys.executable, str(repo / 'scripts/release-manifest.py'), 'verify'],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(r_div.returncode, 0)
            self.assertIn('--repair-latest-alias', r_div.stderr)

            r_rep = subprocess.run(
                [sys.executable, str(repo / 'scripts/release-manifest.py'), 'verify', '--repair-latest-alias'],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertEqual(r_rep.returncode, 0, r_rep.stdout + r_rep.stderr)
            self.assertEqual(v_mf.read_bytes(), compact_bytes)
            self.assertEqual(l_mf.read_bytes(), compact_bytes)

    # MARK: - B24-03: Outer Git checkout sentinel stays completely untouched by round23 fixtures
    def test_b24_03_outer_git_env_never_pollutes_developer_repo(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-03-') as d:
            tmp = Path(d)
            outer = tmp / 'outer'
            outer.mkdir()
            clean = _clean_git_env()
            (outer / 'keep.txt').write_text('outer-v1\n', encoding='utf-8')
            _init_repo(outer, clean)
            (outer / 'staged-sentinel.txt').write_text('staged-work\n', encoding='utf-8')
            subprocess.run(['git', 'add', 'staged-sentinel.txt'], cwd=outer, env=clean, check=True)
            before_head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=outer, env=clean, text=True).strip()
            before_index = (outer / '.git/index').read_bytes()
            before_config = (outer / '.git/config').read_bytes()

            # Export hostile outer GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE while running round23 fixture test!
            polluted = dict(os.environ)
            polluted['GIT_DIR'] = str(outer / '.git')
            polluted['GIT_WORK_TREE'] = str(outer)
            polluted['GIT_INDEX_FILE'] = str(outer / '.git/index')
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/tests/round23-scripts-hardening.test.py'),
                 'Round23ScriptsHardeningTests.test_b23_01_manifest_pinned_dmg_and_entitlements_installer_check'],
                cwd=ROOT,
                env=polluted,
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            after_head = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=outer, env=clean, text=True).strip()
            self.assertEqual(after_head, before_head)
            self.assertEqual((outer / '.git/index').read_bytes(), before_index)
            self.assertEqual((outer / '.git/config').read_bytes(), before_config)

    # MARK: - B24-07 & B24-08: Remote build child exit 126 retains intent & offline promotion recovery
    def test_b24_07_and_b24_08_remote_build_126_and_offline_promotion_recovery(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-07-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/build-release-remotely.sh', repo / 'scripts/build-release-remotely.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / '.version').write_text('1.2.3\n', encoding='utf-8')
            env = _clean_git_env()
            _init_repo(repo, env)
            subprocess.run(['git', 'tag', 'v1.2.3'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git'], cwd=repo, env=env, check=True)
            head_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo, env=env, text=True).strip()

            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            (fake_bin / 'gh').write_text(textwrap.dedent("""\
                #!/bin/sh
                if [ "$1" = "api" ] && [ "$2" = "repos/xykong/flux-markdown" ]; then
                    printf 'xykong/flux-markdown\\n'; exit 0
                fi
                if [ "$1" = "api" ]; then
                    printf '[]\\n'; exit 0
                fi
                if [ "$1" = "workflow" ] && [ "$2" = "run" ]; then
                    exit 126
                fi
                exit 1
            """), encoding='utf-8')
            (fake_bin / 'gh').chmod(0o755)

            run_env = _clean_git_env({
                'PATH': f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin',
                'RELEASE_REMOTE_BUILD_TIMEOUT_SECONDS': '30',
            })
            # B24-07: Launched gh returning 126 MUST preserve dispatch intent/token!
            r126 = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'refs/tags/v1.2.3', head_oid],
                cwd=repo, env=run_env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r126.returncode, 126, r126.stdout + r126.stderr)
            state_p = repo / 'build/artifacts/remote-build-run-v1.2.3.json'
            self.assertTrue(state_p.is_file(), 'Launched 126 exit MUST retain dispatch intent state!')
            state_obj = json.loads(state_p.read_text(encoding='utf-8'))
            self.assertTrue(state_obj.get('dispatch_token', '').startswith('flux-1.2.3-'))

            # B24-08: Interrupted two-rename promotion recovers OFFLINE before any failing network call!
            state_p.unlink()
            stale_dir = repo / 'build/.remote-release-999-stale-abc'
            prev_dir = stale_dir / 'prev'
            prev_dir.mkdir(parents=True)
            (prev_dir / 'FluxMarkdown.app').mkdir()
            (prev_dir / 'FluxMarkdown.app/marker').write_text('good-prev', encoding='utf-8')
            out_dir = repo / 'build/remote-release-999'
            st_stale = os.lstat(stale_dir)
            st_prev = os.lstat(prev_dir)
            promo_file = repo / 'build/.remote-release-999.promotion.json'
            promo_file.write_text(json.dumps({
                'run_id': '999',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev_dir),
                'stale_dir_dev_ino': f'{st_stale.st_dev}:{st_stale.st_ino}',
                'prev_dev_ino': f'{st_prev.st_dev}:{st_prev.st_ino}',
            }), encoding='utf-8')
            # Make gh fail immediately so NO network work succeeds; offline recovery MUST still restore out_dir!
            (fake_bin / 'gh').write_text('#!/bin/sh\nexit 1\n', encoding='utf-8')
            r_rec = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/build-release-remotely.sh'), 'refs/tags/v1.2.3', head_oid],
                cwd=repo, env=run_env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_rec.returncode, 0)
            self.assertEqual((out_dir / 'FluxMarkdown.app/marker').read_text(encoding='utf-8'), 'good-prev')
            self.assertFalse(promo_file.exists())

    # MARK: - B24-10, B24-11, B24-12: Case-only collisions, DMG receipt rollback & unresolved 125
    def test_b24_10_and_b24_11_case_only_collision_and_dmg_receipt_rollback(self):
        # B24-10 MacPorts case-only collision (`Receipt.json` vs `receipt.json` both initially absent!)
        with tempfile.TemporaryDirectory(prefix='flux-b24-10-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            (repo / 'macports').mkdir(parents=True)
            (repo / 'scripts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/create_macports_tarball.sh', repo / 'scripts/create_macports_tarball.sh')
            (repo / 'macports/Portfile').write_text('version 1.0.0\n', encoding='utf-8')
            env = _clean_git_env({
                'FLUX_PORTFILE_INTENT_OUT': str(tmp / 'receipt.json'),
                'FLUX_PORTFILE_DIGEST_OUT': str(tmp / 'Receipt.json'),
            })
            _init_repo(repo, env)
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/create_macports_tarball.sh'), '1.2.3'],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn('collides', r.stderr)

        # B24-12: Unresolved hdiutil (125) keeps persistent flag so subsequent detach_dmg_mount_verified
        # STILL returns 125 even when hdiutil info reports an empty inventory!
        with tempfile.TemporaryDirectory(prefix='flux-b24-12-') as d:
            tmp = Path(d)
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            (fake_bin / 'hdiutil').write_text(textwrap.dedent("""\
                #!/bin/sh
                if [ "${1:-}" = "info" ]; then
                    printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>\\n'
                    exit 0
                fi
                exit 125
            """), encoding='utf-8')
            (fake_bin / 'hdiutil').chmod(0o755)
            fake_dmg = tmp / 'FluxMarkdown.dmg'
            fake_dmg.write_bytes(b'dmg')
            mnt = tmp / 'mnt'
            mnt.mkdir()
            env = {'PATH': f'{fake_bin}:/usr/bin:/bin', 'HOME': str(tmp), 'TMPDIR': str(tmp)}
            r_125 = subprocess.run(
                ['/bin/bash', '-c', f'source "{ROOT}/scripts/release-repo-guard.sh"; attach_dmg_mount_bounded "{fake_dmg}" "{mnt}" 5 || rc=$?; detach_dmg_mount_verified "{mnt}" "{fake_dmg}" ""; echo "DETACH_RC=$?"'],
                env=env, capture_output=True, text=True, timeout=15,
            )
            self.assertIn('DETACH_RC=125', r_125.stdout, r_125.stdout + r_125.stderr)
            self.assertTrue(fake_dmg.is_file())

    # MARK: - B24-14, B24-15, B24-16, B24-17: Appcast preflight uniqueness, Expat CDATA, prune digest, delete pending
    def test_b24_14_15_16_17_appcast_and_delete_release(self):
        # B24-14: Historical build alias `049` vs `49` rejected by validate_feed_uniqueness!
        writer_mod = _load_py_module(ROOT / 'scripts/write-appcast-item.py', 'write_appcast_b24')
        dup_xml = textwrap.dedent("""\
            <?xml version="1.0" encoding="utf-8"?>
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
              <channel>
                <title>FluxMarkdown</title><language>en</language>
                <item><title>V1</title><sparkle:version>049</sparkle:version><sparkle:shortVersionString>1.0.49</sparkle:shortVersionString></item>
                <item><title>V2</title><sparkle:version>49</sparkle:version><sparkle:shortVersionString>1.1.49</sparkle:shortVersionString></item>
              </channel>
            </rss>
        """)
        with self.assertRaises(ValueError):
            writer_mod.validate_feed_uniqueness(ET.fromstring(dup_xml))

        # B24-15: CDATA containing `example </item>` and `abc\n\n</channel>` preserved byte-for-byte!
        cdata_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '  <channel>\n'
            '    <title>FluxMarkdown</title>\n'
            '    <language>en</language>\n\n'
            '    <item>\n'
            '      <title>V2</title>\n'
            '      <sparkle:version>20</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.2.20</sparkle:shortVersionString>\n'
            '      <description><![CDATA[example </item> and abc\n\n</channel> end]]></description>\n'
            '    </item>\n'
            '    <item>\n'
            '      <title>V1</title>\n'
            '      <sparkle:version>10</sparkle:version>\n'
            '      <sparkle:shortVersionString>1.1.10</sparkle:shortVersionString>\n'
            '      <description><![CDATA[old]]></description>\n'
            '    </item>\n'
            '  </channel>\n'
            '</rss>\n'
        )
        # No-op prune (max_items=2) returns exact input bytes!
        self.assertEqual(writer_mod.prune_items(cdata_xml, 2), cdata_xml)
        # Prune to 1 removes V1 and preserves CDATA `example </item>` AND `abc\n\n</channel>` verbatim!
        pruned = writer_mod.prune_items(cdata_xml, 1)
        self.assertIn('<![CDATA[example </item> and abc\n\n</channel> end]]>', pruned)
        self.assertNotIn('1.1.10', pruned)

        # B24-16: --prune-only updates --output-sha256-file to the NEW post-prune SHA-256!
        with tempfile.TemporaryDirectory(prefix='flux-b24-16-') as d:
            tmp = Path(d)
            ac = tmp / 'appcast.xml'
            ac.write_text(cdata_xml, encoding='utf-8')
            sha_out = tmp / 'appcast.sha256'
            sha_out.write_text(('a' * 64) + '\n', encoding='utf-8')
            r = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--prune-only', '--max-items', '1',
                 '--output-sha256-file', str(sha_out), str(ac)],
                env={
                    k: v for k, v in os.environ.items()
                    if not k.startswith('APPCAST_') and not k.startswith('FLUX_TEST_APPCAST_')
                },
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(sha_out.read_text(encoding='utf-8').strip(), _sha256(ac))

        # B24-17: delete_release.sh carries forward `pending` for BOTH remote_tag and local_tag!
        del_txt = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')
        self.assertIn('prev_rt_st in ("deleted", "unknown", "pending", "still-present", "moved")', del_txt)
        self.assertIn('prev_lt_st in ("deleted", "unknown", "pending", "still-present", "moved")', del_txt)

    # MARK: - B24-18 & B24-19: Homebrew continuation from foreign cwd + after version bump + checkpoint finalize
    def test_b24_18_and_b24_19_homebrew_resume_from_foreign_dir_after_bump_finalizes_checkpoint(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-18-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'tap'
            bare = tmp / 'tap-origin.git'
            foreign = tmp / 'foreign-cwd'
            foreign.mkdir()
            (repo / 'scripts').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy2(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy2(ROOT / 'scripts/publish-release.sh', repo / 'scripts/publish-release.sh')
            shutil.copy2(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            (repo / 'scripts/publish-release.sh').chmod(0o755)
            # Checkout already bumped to 2.0.0 while v1.0.1 manual tap handoff is pending!
            (repo / '.version').write_text('2.0.0\n', encoding='utf-8')

            # B25-05: Formal finalization requires canonical https://github.com/xykong/homebrew-tap.git
            # (with NO FLUX_ALLOW_LOCAL_TAP_ORIGIN=1). Route only network transport (fetch/push/ls-remote)
            # to the local bare repo via a test git shim while keeping `remote get-url` canonical!
            fake_bin = tmp / 'bin'
            fake_bin.mkdir()
            (fake_bin / 'git').write_text(textwrap.dedent(f"""\
                #!/bin/sh
                REAL_GIT=/usr/bin/git
                for a in "$@"; do
                    case "$a" in
                        fetch|push|ls-remote)
                            exec "$REAL_GIT" -c "url.{bare}.insteadOf=https://github.com/xykong/homebrew-tap.git" "$@"
                            ;;
                    esac
                done
                exec "$REAL_GIT" "$@"
            """), encoding='utf-8')
            (fake_bin / 'git').chmod(0o755)
            env = _clean_git_env({'PATH': f'{fake_bin}:/usr/bin:/bin:/usr/sbin:/sbin'})
            subprocess.run(['git', 'init', '--bare', '-q', str(bare)], env=env, check=True)
            (tap / 'Casks').mkdir(parents=True)
            (tap / 'Drafts').mkdir(parents=True)
            (tap / 'Casks/flux-markdown.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0"*64\nend\n', encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0"*64\nend\n', encoding='utf-8')
            _init_repo(tap, env)
            subprocess.run(['git', 'remote', 'add', 'origin', 'https://github.com/xykong/homebrew-tap.git'], cwd=tap, env=env, check=True)
            subprocess.run(['git', 'push', '-q', '-u', 'origin', 'master'], cwd=tap, env=env, check=True)
            base_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=tap, env=env, text=True).strip()

            dmg_sha = '1' * 64
            tap_body = f'cask "flux-markdown" do\n  version "1.0.1"\n  sha256 "{dmg_sha}"\nend\n'
            off_body = f'cask "flux-markdown" do\n  version "1.0.1"\n  sha256 "{dmg_sha}"\nend\n'
            (tap / 'Casks/flux-markdown.rb').write_text(tap_body, encoding='utf-8')
            (tap / 'Drafts/flux-markdown-official.rb').write_text(off_body, encoding='utf-8')
            tap_sha = hashlib.sha256(tap_body.encode()).hexdigest()
            off_sha = hashlib.sha256(off_body.encode()).hexdigest()

            mf_path = repo / 'build/artifacts/release-manifest-v1.0.1.json'
            mf_bytes = (json.dumps({
                'version': '1.0.1',
                'dmg_path': 'build/artifacts/v1.0.1/FluxMarkdown.dmg',
                'sha256': {'build/artifacts/v1.0.1/FluxMarkdown.dmg': dmg_sha},
            }, indent=2, sort_keys=True) + '\n').encode('utf-8')
            mf_path.write_bytes(mf_bytes)
            mf_sha = hashlib.sha256(mf_bytes).hexdigest()

            cp_path = repo / 'build/artifacts/publication-checkpoint-v1.0.1.json'
            cp_path.write_text(json.dumps({
                'version': '1.0.1', 'manifest_sha256': mf_sha,
                'github': 'complete', 'sparkle': 'complete', 'homebrew': 'pending-manual-commit',
            }, indent=2) + '\n', encoding='utf-8')

            (tap / '.flux-cask-pending-v1.0.1.json').write_text(json.dumps({
                'schema_version': 2,
                'version': '1.0.1',
                'expected_base_oid': base_oid,
                'rendered_tap_sha256': tap_sha,
                'rendered_official_sha256': off_sha,
                'dmg_sha256': dmg_sha,
                'tap_repo': 'xykong/homebrew-tap',
                'manifest_sha256': mf_sha,
                'local_test_origin': False,
                'commit_msg': 'Update flux-markdown to 1.0.1',
                'tap_has_origin': True,
                'changed_files': ['Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb'],
            }), encoding='utf-8')

            # Invoke from FOREIGN working directory after repo bumped to 2.0.0!
            r = subprocess.run(
                ['/bin/bash', str(repo / 'scripts/update-homebrew-cask.sh'), '--resume-manual', '1.0.1'],
                cwd=foreign,
                env={**env, 'HOMEBREW_TAP_DIR': str(tap)},
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            cp_after = json.loads(cp_path.read_text(encoding='utf-8'))
            self.assertEqual(cp_after['homebrew'], 'complete', cp_after)
            self.assertFalse((tap / '.flux-cask-pending-v1.0.1.json').exists())

    # MARK: - B24-21: Nested launchctl fields never attributed to top-level Sparkle job
    def test_b24_21_nested_launchctl_fields_ignored(self):
        script_txt = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
        # Extract the exact AWK block from diagnose-update.sh and run it against a nested job stub!
        start = script_txt.index('/usr/bin/awk -v sample="$sample" -v domain="$domain"')
        end = script_txt.index('\' "$raw/sample-$sample-$domain-$job.txt"', start) + 1
        awk_snippet = script_txt[start:end].split("'\n", 1)[1][:-1]
        with tempfile.TemporaryDirectory(prefix='flux-b24-21-') as d:
            tmp = Path(d)
            job_txt = tmp / 'job.txt'
            pids_txt = tmp / 'pids.txt'
            job_txt.write_text(textwrap.dedent("""\
                gui/501/com.xykong.Markdown-sparkle-updater = {
                    active count = 0
                    state = waiting
                    endpoints = {
                        "com.example.nested" = {
                            state = active
                            pid = 456
                        }
                    }
                    last exit code = 0
                }
            """), encoding='utf-8')
            r = subprocess.run(
                ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater',
                 awk_snippet, str(job_txt)],
                env={**os.environ, 'FLUX_AWK_PIDS': str(pids_txt)},
                capture_output=True, text=True, check=True,
            )
            self.assertIn('state=waiting', r.stdout)
            self.assertNotIn('state=active', r.stdout)
            self.assertNotIn('pid=456', r.stdout)
            self.assertFalse(pids_txt.exists())

    # MARK: - B24-22, B24-23, B24-24, B24-25: Feishu watch, PR labeler, redirect HTML parser
    def test_b24_22_23_24_25_node_and_workflow_checks(self):
        # B24-22 & B24-23 via real Node module!
        js_check = textwrap.dedent(f"""\
            const assert = require('assert');
            const w = require({json.dumps(str(ROOT / 'scripts/feishu-upstream-watch.cjs'))});
            (async () => {{
              // B24-22: Stale pending edit (Jan 1) vs stored cursor (Jan 2) -> ZERO external calls in retry, deliverPending, delivered!
              const makeStaleState = () => ({{
                generation: 5,
                metadata: JSON.stringify({{ state: 'open', state_reason: null, labels: [] }}),
                comments: {{ '10': '2026-01-02T00:00:00Z' }},
                commentDigests: {{ '10': 'a'.repeat(64) }},
                pending: {{
                  eventKind: 'comment_edited',
                  url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-10',
                  text: 'stale edit',
                  nextState: {{ commentId: '10', updatedAt: '2026-01-01T00:00:00Z', contentSha256: 'b'.repeat(64) }},
                }},
              }});
              let sends = 0;
              const s1 = makeStaleState();
              await assert.rejects(() => w.deliverPending(s1, async () => {{ sends++; }}, () => {{}}));
              assert.strictEqual(sends, 0);
              assert.strictEqual(s1.comments['10'], '2026-01-02T00:00:00Z');

              const s2 = makeStaleState();
              assert.throws(() => w.prepareNextDelivery(s2, {{ state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412', title: 'T' }}, [], () => {{}}, {{ resolvePending: 'retry' }}));
              assert.strictEqual(s2.comments['10'], '2026-01-02T00:00:00Z');

              const s3 = makeStaleState();
              assert.throws(() => w.prepareNextDelivery(s3, {{ state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412', title: 'T' }}, [], () => {{}}, {{ resolvePending: 'delivered' }}));
              assert.strictEqual(s3.comments['10'], '2026-01-02T00:00:00Z');

              // B24-23: Regressed timestamp still renews expiring generation artifact AND clearance bumps generation!
              const nowMs = Date.parse('2026-04-01T00:00:00Z');
              const auth = {{
                known: true,
                maxGeneration: 7,
                latestCreatedAt: '2026-01-10T00:00:00Z',
                latestExpiresAt: '2026-04-11T00:00:00Z', // 10 days left -> due!
              }};
              const issue = {{ state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412', title: 'T' }};
              const s4 = {{}};
              w.prepareNextDelivery(s4, issue, [{{ id: 10, body: 'v2', updated_at: '2026-01-02T00:00:00Z', user: {{ login: 'u' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-10' }}], () => {{}}, {{ allowBaselineInit: true }});
              s4.generation = 7;
              const resReg = w.prepareNextDelivery(s4, issue, [{{ id: 10, body: 'v1', updated_at: '2026-01-01T00:00:00Z', user: {{ login: 'u' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-10' }}], () => {{}}, {{ authoritativeGeneration: auth, nowMs }});
              assert.strictEqual(resReg.status, 'inconsistent-regression');
              assert.strictEqual(resReg.persisted, true);
              assert.strictEqual(resReg.renewed, true);
              assert.strictEqual(resReg.generation, 8);
              assert.strictEqual(s4.comments['10'], '2026-01-02T00:00:00Z');
              assert.ok(s4.inconsistentObservations && s4.inconsistentObservations['10']);

              // Next run: upstream recovers to Jan 2 -> inconsistency cleared and generation bumped!
              const resClear = w.prepareNextDelivery(s4, issue, [{{ id: 10, body: 'v2', updated_at: '2026-01-02T00:00:00Z', user: {{ login: 'u' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-10' }}], () => {{}}, {{ authoritativeGeneration: {{ known: true, maxGeneration: 8, latestCreatedAt: '2026-04-01T00:00:00Z', latestExpiresAt: '2026-06-30T00:00:00Z' }}, nowMs }});
              assert.strictEqual(resClear.status, 'inconsistency-cleared');
              assert.strictEqual(resClear.persisted, true);
              assert.strictEqual(resClear.generation, 9);
              assert.strictEqual(s4.inconsistentObservations, undefined);
            }})().catch(e => {{ console.error(e); process.exit(1); }});
        """)
        r_js = subprocess.run(['node', '-e', js_check], capture_output=True, text=True, timeout=15)
        self.assertEqual(r_js.returncode, 0, r_js.stdout + r_js.stderr)

        # B24-24: Merged PR parser rejects chained hedges AND parenthetical qualifiers, keeps contrast clauses!
        yml = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
        anchor = "const prBody = (pr.body || '').replace(/\\r\\n?/g, '\\n');"
        s_idx = yml.index(anchor) + len(anchor)
        e_idx = yml.index('const issueNumbers = [...issueSet];', s_idx) + len('const issueNumbers = [...issueSet];')
        parser_body = yml[s_idx:e_idx]
        pr_check = textwrap.dedent(f"""\
            const assert = require('assert');
            function parseIssues(prBody) {{
              const pr = {{ number: 1, body: prBody }};
            {parser_body}
              return issueNumbers;
            }}
            assert.deepStrictEqual(parseIssues('This PR does not appear likely to fix #41.'), []);
            assert.deepStrictEqual(parseIssues('This PR does not, however, fix #41.'), []);
            assert.deepStrictEqual(parseIssues('Does not fix #41, but fixes #42.'), [42]);
        """)
        r_pr = subprocess.run(['node', '-e', pr_check], capture_output=True, text=True, timeout=15)
        self.assertEqual(r_pr.returncode, 0, r_pr.stdout + r_pr.stderr)

        # B24-25: go/check.cjs ignores <script> examples inside <textarea>, <title>, <style>!
        with tempfile.TemporaryDirectory(prefix='flux-b24-25-') as d:
            tmp = Path(d)
            shutil.copy2(ROOT / 'go/redirect.js', tmp / 'redirect.js')
            bad_html = tmp / 'bad.html'
            bad_html.write_text(
                '<!doctype html><title><script src="redirect.js"></script></title>'
                '<textarea><script src="redirect.js"></script></textarea>',
                encoding='utf-8',
            )
            good_html = tmp / 'good.html'
            good_html.write_text(
                '<!doctype html><textarea><script src="redirect.js"></script></textarea>'
                '<script src="redirect.js" defer></script>',
                encoding='utf-8',
            )
            go_js = (
                f'const c = require({json.dumps(str(ROOT / "go/check.cjs"))});'
                f'const assert = require("assert");'
                f'assert.throws(() => c.verifyRedirectPage({json.dumps(str(bad_html))}));'
                f'assert.strictEqual(c.verifyRedirectPage({json.dumps(str(good_html))}).length, 1);'
            )
            r_go = subprocess.run(['node', '-e', go_js], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_go.returncode, 0, r_go.stdout + r_go.stderr)

    # MARK: - B24-26, B24-27, B24-28, B24-29: Asset closure checks
    def test_b24_26_to_29_asset_closure_hardening(self):
        ac_mod = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'asset_closure_b24')
        # B24-29: Media query evaluator accepts `not print` and `screen and (min-width: 0px)`, rejects `print` & `not all`!
        self.assertEqual(ac_mod._evaluate_screen_media_query('not print'), (True, None))
        self.assertEqual(ac_mod._evaluate_screen_media_query('screen and (min-width: 0px)'), (True, None))
        self.assertEqual(ac_mod._evaluate_screen_media_query('print'), (False, None))
        self.assertEqual(ac_mod._evaluate_screen_media_query('not all'), (False, None))
        self.assertIsNotNone(ac_mod._evaluate_screen_media_query('screen and (unknown-feature: 1)')[1])

        # B24-28: CSS dependency extractor finds @import & url() and ignores data:/comments!
        imps, urls = ac_mod._extract_css_local_dependencies(
            '/* @import "ignored.css"; */\n@import "theme.css";\nbody{background:url(diagram.svg),url("data:image/svg+xml,...")}\n'
        )
        self.assertEqual(imps, ['theme.css'])
        self.assertEqual(urls, ['diagram.svg'])

        # B24-27: Resources with stale flat copy + named root is rejected!
        with tempfile.TemporaryDirectory(prefix='flux-b24-27-') as d:
            res_dir = Path(d) / 'Contents/Resources'
            (res_dir / '.vite').mkdir(parents=True)
            (res_dir / 'index.html').write_text('<html></html>', encoding='utf-8')
            (res_dir / '.vite/manifest.json').write_text('{}', encoding='utf-8')
            (res_dir / 'WebRenderer').mkdir()
            with self.assertRaises(ValueError):
                ac_mod.resolve_renderer_root(res_dir)
            with self.assertRaises(ValueError):
                ac_mod.resolve_renderer_root(res_dir / 'WebRenderer')

    # MARK: - B24-30, B24-31, B24-32: HTTP probe incomplete header, forced cleanup, output validation
    def test_b24_30_to_32_http_probe_hardening(self):
        http_mod = _load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'http_probe_b24')

        # B24-30: Interrupted header read (ConnectionResetError) & blank request line mark server incomplete!
        server = http_mod.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=0.5)
        try:
            class _ResetReader:
                def __init__(self, lines):
                    self._lines = list(lines)
                def readline(self, _limit=-1):
                    item = self._lines.pop(0)
                    if isinstance(item, BaseException):
                        raise item
                    return item

            handler = object.__new__(http_mod._MathResourceHandler)
            handler.server = server
            handler.close_connection = False
            handler.rfile = _ResetReader([b'GET /issue64-forbidden-math-glyph.svg HTTP/1.1\r\n', ConnectionResetError('reset')])
            handler.wfile = io.BytesIO()
            handler.handle_one_request()
            self.assertTrue(server.observation_incomplete)
            self.assertTrue(any(r.get('path') == '/issue64-forbidden-math-glyph.svg' for r in server.request_records))

            # Blank request line must NOT raise unset self.path AttributeError!
            server2 = http_mod.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=0.5)
            try:
                h2 = object.__new__(http_mod._MathResourceHandler)
                h2.server = server2
                h2.close_connection = False
                h2.rfile = _ResetReader([b'\r\n'])
                h2.wfile = io.BytesIO()
                h2.handle_one_request()
                self.assertTrue(server2.observation_incomplete)
            finally:
                server2.server_close()
        finally:
            server.server_close()

        # B24-31 & B33-22: Zero-exit leader with lingering worker triggers confirmed forced cleanup -> returns 123 (distinct from unresolved 125, NEVER 0)!
        rc, _, _ = http_mod._run_probe_bounded(
            ['/bin/bash', '-c', '(sleep 10) >/dev/null 2>&1 & exit 0'],
            timeout_sec=5.0,
        )
        self.assertEqual(rc, 123)

        # B24-32 & B25-47: Empty `{}` / missing case / recovered=False rejected; complete 3-distinct-case result passes!
        with self.assertRaises(ValueError):
            http_mod.validate_probe_outputs('{}', '{}')
        valid_cases = [
            {'caseId': cid, 'sourcePreserved': True, 'followingFormulaRendered': True, 'exportRejected': True, 'feedbackTriggerPresent': True}
            for cid in ('mglyph', 'svg-image', 'html-image')
        ]
        with self.assertRaises(ValueError):
            http_mod.validate_probe_outputs('{"loaded":true}', json.dumps({'cases': valid_cases[:2], 'recovered': True}))
        with self.assertRaises(ValueError):
            http_mod.validate_probe_outputs('{"loaded":true}', json.dumps({'cases': valid_cases, 'recovered': False}))
        ctrl, math_obj = http_mod.validate_probe_outputs(
            '{"loaded":true}',
            json.dumps({'cases': valid_cases, 'recovered': True, 'recoveryFormulaRendered': True, 'recoveryFormulaText': 'y=2'}),
        )
        self.assertTrue(ctrl['loaded'])
        self.assertEqual(len(math_obj['cases']), 3)

    # MARK: - B24-33 & B24-34: Stage supervisor SIGINT cleanup & swiftc compilation budget
    def test_b24_33_and_34_stage_supervisor_interrupt_and_swiftc_timeout(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-33-') as d:
            tmp = Path(d)
            pid_file = tmp / 'grandchild.pid'
            # Launch supervised sleeping child, interrupt supervisor with SIGINT, verify grandchild reaped!
            sup = subprocess.Popen(
                [
                    '/bin/bash', '-c',
                    f'source "{ROOT}/scripts/issue64/stage-supervisor.sh"; '
                    f'run_supervised_stage_rc "int-test" 30 - - "{tmp}" -- '
                    f'/bin/bash -c \'sleep 30 & echo $! > "{pid_file}"; wait\'',
                ],
                start_new_session=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            dl = time.monotonic() + 5.0
            while not pid_file.is_file() and time.monotonic() < dl:
                time.sleep(0.05)
            self.assertTrue(pid_file.is_file())
            gpid = int(pid_file.read_text().strip())
            os.killpg(sup.pid, signal.SIGINT)
            sup.wait(timeout=8.0)
            time.sleep(0.1)
            alive = True
            try:
                os.kill(gpid, 0)
            except ProcessLookupError:
                alive = False
            self.assertFalse(alive, f'Grandchild PID {gpid} survived supervisor SIGINT!')

            # B24-34: Sleeping swiftc stub times out boundedly in test-renderer-webkit.sh with rc=124!
            fake_swiftc = tmp / 'fake-swiftc'
            fake_swiftc.write_text('#!/bin/sh\nsleep 30\n', encoding='utf-8')
            fake_swiftc.chmod(0o755)
            r_sc = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-renderer-webkit.sh')],
                env={
                    'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
                    'HOME': str(tmp),
                    'TMPDIR': str(tmp),
                    'FLUX_SWIFTC_BIN': str(fake_swiftc),
                    'FLUX_WEBKIT_COMPILE_TIMEOUT_SECONDS': '0.3',
                },
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_sc.returncode, 124, r_sc.stdout + r_sc.stderr)

    # MARK: - B24-36, B24-37, B24-39, B24-40: PDF structure, CHTML fonts, TeX oracle, layout overlap
    def test_b24_36_37_39_40_evidence_validators(self):
        # B24-36: Contradictory 3-page / page-1->3 / empty-link PDF structures rejected!
        brp = _load_py_module(ROOT / 'scripts/issue64/build-review-packet.py', 'brp_b24')
        sha = 'a' * 64
        good_struct = {
            'pages': 2, 'pdfSha256': sha,
            'internalLinks': [{'sourcePage': 2, 'destinationPage': 2, 'destinationVerified': True}],
        }
        brp.validate_pdf_structure_contract(good_struct, sha, 'good')
        for bad in (
            {'pages': 3, 'pdfSha256': sha, 'internalLinks': [{'sourcePage': 1, 'destinationPage': 3, 'destinationVerified': True}]},
            {'pages': 1, 'pdfSha256': sha, 'internalLinks': []},
            {'pages': 2, 'pdfSha256': sha, 'internalLinks': [{'sourcePage': 1, 'destinationPage': 2, 'destinationVerified': True}]},
        ):
            with self.assertRaises(ValueError):
                brp.validate_pdf_structure_contract(bad, sha, 'bad')

        # B24-37: CHTML rejects empty fontStatus & unused-only loaded faces, accepts used+loaded!
        cmp_mod = _load_py_module(ROOT / 'scripts/research/issue64-math/compare.py', 'cmp_b24')
        with self.assertRaises(SystemExit):
            cmp_mod._verify_font_status([], 'chtml', 'empty', used_font_families=['MJXZERO'])
        with self.assertRaises(SystemExit):
            cmp_mod._verify_font_status([{'family': 'MJXZERO', 'status': 'loaded', 'used': False}], 'chtml', 'unused', used_font_families=['MJXZERO'])
        cmp_mod._verify_font_status([{'family': 'MJXZERO', 'status': 'loaded', 'used': True}], 'chtml', 'ok', used_font_families=['MJXZERO'])
        cmp_mod._verify_font_status([], 'svg', 'svg-empty-allowed', used_font_families=[])

        # B24-39: TeX oracle requires {num}{page} groups and rejects stray text!
        ora_mod = _load_py_module(ROOT / 'scripts/research/issue64-math/verify-oracle.py', 'ora_b24')
        self.assertEqual(ora_mod.parse_aux_newlabels(r'\newlabel{eq}{{1}{2}}', 'ref'), {'eq': '1'})
        self.assertEqual(ora_mod.parse_aux_newlabels(r'\newlabel{eq}{{1}{2}{title}{equation.1}{}}', 'ref'), {'eq': '1'})
        for bad_aux in (r'\newlabel{eq}{{1}}', r'\newlabel{eq}{{1}missing-page}', r'\newlabel{eq}{{1}{2}stray}'):
            with self.assertRaises(SystemExit):
                ora_mod.parse_aux_newlabels(bad_aux, 'bad')

        # B24-40: Overlapping --output / --bundle-output / input file rejected BEFORE any write!
        lm_mod = _load_py_module(ROOT / 'scripts/issue64/verify-math-layout-matrix.py', 'lm_b24')
        with tempfile.TemporaryDirectory(prefix='flux-b24-40-') as d:
            tmp = Path(d)
            inp = tmp / 'layout-01.json'
            inp.write_text('[]', encoding='utf-8')
            with self.assertRaises(ValueError):
                lm_mod.validate_distinct_io_paths([inp], tmp / 'out.json', tmp / 'out.json')
            with self.assertRaises(ValueError):
                lm_mod.validate_distinct_io_paths([inp], inp, tmp / 'bundle.json')
            lm_mod.validate_distinct_io_paths([inp], tmp / 'summary.json', tmp / 'bundle.json')

    # MARK: - B24-41, B24-45 & R62 T-F01: Appcast digest & barrier env isolation across rounds
    def test_b24_41_and_45_appcast_env_isolation_and_bounded_runner(self):
        with tempfile.TemporaryDirectory(prefix='flux-b24-41-') as d:
            tmp = Path(d)
            outer_digest = tmp / 'outer.sha256'
            absent_digest = tmp / 'absent.sha256'
            barrier_ready = tmp / 'barrier-ready.sentinel'
            orig_bytes = (('b' * 64) + '\n').encode('utf-8')
            orig_barrier = b'keep-barrier-sentinel\n'
            outer_digest.write_bytes(orig_bytes)
            barrier_ready.write_bytes(orig_barrier)
            targets = [
                ('scripts/tests/round23-scripts-hardening.test.py', 'Round23ScriptsHardeningTests.test_b23_19_to_b23_26_sparkle_appcast_delete_and_homebrew'),
                ('scripts/tests/round10-scripts-hardening.test.py', 'Round10ScriptsHardeningTests.test_b10_28_appcast_pruning_ignores_commented_item_examples'),
                ('scripts/tests/round13-scripts-hardening.test.py', 'Round13ScriptsHardeningTests.test_b13_18_19_21_22_23_42_artifacts_appcast_notes_and_homebrew'),
                ('scripts/tests/round26-scripts-hardening.test.py', 'Round26ScriptsHardeningTests.test_b26_14_and_15_appcast_namespaces_and_receipt_fallback'),
                ('scripts/tests/round27-scripts-hardening.test.py', 'Round27ScriptsHardeningTests.test_b27_18_and_41_write_appcast_single_channel_and_anchored_slots'),
            ]
            for rel_script, test_id in targets:
                for digest_path, existed in ((outer_digest, True), (absent_digest, False)):
                    env = {
                        **os.environ,
                        'APPCAST_DIGEST_OUT': str(digest_path),
                        'FLUX_TEST_APPCAST_BARRIER_OP': 'prune',
                        'FLUX_TEST_APPCAST_BARRIER_READY_FILE': str(barrier_ready),
                    }
                    env.pop('APPCAST_RECEIPT_SNAPSHOT_JSON', None)
                    r = subprocess.run(
                        [sys.executable, '-B', str(ROOT / rel_script), test_id],
                        cwd=ROOT,
                        env=env,
                        capture_output=True, text=True, timeout=45,
                    )
                    self.assertEqual(r.returncode, 0, f'{test_id} failed: {r.stdout}\n{r.stderr}')
                    if existed:
                        self.assertEqual(outer_digest.read_bytes(), orig_bytes, f'{test_id} mutated outer APPCAST_DIGEST_OUT!')
                    else:
                        self.assertFalse(absent_digest.exists(), f'{test_id} created absent APPCAST_DIGEST_OUT!')
                    self.assertEqual(barrier_ready.read_bytes(), orig_barrier, f'{test_id} mutated outer FLUX_TEST_APPCAST_BARRIER_READY_FILE!')


if __name__ == '__main__':
    unittest.main()
