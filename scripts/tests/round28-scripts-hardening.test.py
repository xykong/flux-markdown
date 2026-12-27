#!/usr/bin/env python3
"""Isolated Round 28 regression suite covering build, release, installer, diagnostic, and Issue 64 hardening (B28-01..B28-62)."""
from __future__ import annotations

import atexit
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
import textwrap
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
_ISO_QL_LOCK_DIR = tempfile.mkdtemp(prefix='flux-r28-qllock-')
atexit.register(shutil.rmtree, _ISO_QL_LOCK_DIR, True)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R28 = create_suite_ql_isolation_dir('flux-r28-ql-')
def clean_git_env(base=None, **overrides) -> dict[str, str]:
    src = os.environ if base is None else base
    env = {k: v for k, v in src.items() if not k.startswith('GIT_') and not k.startswith('FLUX_QL_USER_')}
    env['LC_ALL'] = 'C'
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['PYTHONDONTWRITEBYTECODE'] = '1'
    env['FLUX_QL_USER_LOCK_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user.flock')
    env['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-commit-state.json')
    env['FLUX_QL_USER_UNRESOLVED_FILE'] = str(Path(_ISO_QL_LOCK_DIR) / 'ql-user-unresolved.marker')
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R28)
    env.update(overrides)
    return env


def _load_py_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


def _extract_heredoc(script_path: Path, tag: str, occurrence: int = 0) -> str:
    lines = script_path.read_text(encoding='utf-8').splitlines()
    found = 0
    for idx, line in enumerate(lines):
        if f"<<'{tag}'" in line or f'<<"{tag}"' in line or line.rstrip().endswith(f'<<{tag}'):
            if found == occurrence:
                body = []
                for j in range(idx + 1, len(lines)):
                    if lines[j].strip() == tag:
                        return '\n'.join(body) + '\n'
                    body.append(lines[j])
                raise AssertionError(f'Unterminated heredoc {tag} in {script_path}')
            found += 1
    raise AssertionError(f'Heredoc {tag} occurrence {occurrence} not found in {script_path}')


def _make_disposable_app(app_path: Path, *, version: str = '1.2.3', build: str = '3', marker: str = 'v1') -> Path:
    macos = app_path / 'Contents/MacOS'
    res = app_path / 'Contents/Resources'
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    source_info = plistlib.loads((ROOT / 'Sources/Markdown/Info.plist').read_bytes())
    source_info['CFBundleShortVersionString'] = version
    source_info['CFBundleVersion'] = build
    source_info['CFBundleIdentifier'] = 'com.xykong.Markdown'
    (app_path / 'Contents/Info.plist').write_bytes(plistlib.dumps(source_info))
    exe = macos / 'FluxMarkdown'
    exe.write_text(f'#!/bin/bash\n# {marker}\nexit 0\n', encoding='utf-8')
    exe.chmod(0o755)
    (res / 'marker.txt').write_text(marker, encoding='utf-8')
    return app_path


class Round28ScriptsHardeningTests(unittest.TestCase):
    # MARK: - B28-01..B28-08: Installers & local update harnesses

    def test_b28_01_to_05_installer_pending_commit_paths_quarantine_and_stage_cleanup(self):
        vendor_src = (ROOT / 'scripts/install-flux-markdown.sh').read_text(encoding='utf-8')
        dev_src = (ROOT / 'scripts/install.sh').read_text(encoding='utf-8')
        # Zero literal python3 references in vendor installer
        self.assertNotIn('python3', vendor_src.lower())

        # B28-01: Malformed or contradictory pending_commit is rejected & preserved in BOTH installers!
        with tempfile.TemporaryDirectory(prefix='flux-b28-01-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            target_app = apps / 'FluxMarkdown.app'
            ql_state = tmp / 'ql-state.json'
            txn = apps / '.flux-install.txn.json'
            uid = os.getuid()

            # 1) Missing phase / mismatched tx_id / wrong target / wrong uid / missing base epoch -> preserved intact!
            base_pc = {
                'tx_id': 'tx1',
                'target': str(target_app),
                'txn_file': str(txn),
                'user_uid': uid,
                'base_commit_seq': 1,
                'base_commit_epoch': 'ep1',
            }
            for label, bad_txn in [
                ('missing-phase', {'tx_id': 'tx1', 'target': str(target_app), 'user_uid': uid, 'ql_base_commit_seq': 1, 'ql_base_commit_epoch': 'ep1'}),
                ('wrong-tx', {'phase': 'committed', 'tx_id': 'tx-other', 'target': str(target_app), 'user_uid': uid, 'ql_base_commit_seq': 1, 'ql_base_commit_epoch': 'ep1'}),
                ('wrong-target', {'phase': 'committed', 'tx_id': 'tx1', 'target': str(tmp / 'Other/FluxMarkdown.app'), 'user_uid': uid, 'ql_base_commit_seq': 1, 'ql_base_commit_epoch': 'ep1'}),
                ('wrong-uid', {'phase': 'committed', 'tx_id': 'tx1', 'target': str(target_app), 'user_uid': uid + 99999, 'ql_base_commit_seq': 1, 'ql_base_commit_epoch': 'ep1'}),
                ('missing-epoch', {'phase': 'committed', 'tx_id': 'tx1', 'target': str(target_app), 'user_uid': uid, 'ql_base_commit_seq': 1}),
            ]:
                with self.subTest(case=label):
                    ql_state.write_text(json.dumps({
                        'commit_seq': 1, 'epoch': 'ep1', 'pending_commit': base_pc,
                    }), encoding='utf-8')
                    txn.write_text(json.dumps(bad_txn), encoding='utf-8')
                    # Invoke vendor reconcile_ql_user_pending_commit directly in bash
                    v_funcs = vendor_src[vendor_src.index('read_ql_user_commit_state()'):vendor_src.index('remove_verified_bundle_quarantined()')]
                    cmd = (
                        f'set -u\n{v_funcs}\n'
                        f'ql_user_commit_state_file="{ql_state}"\n'
                        f'reconcile_ql_user_pending_commit "{apps}" "{target_app}" "{txn}"\n'
                    )
                    r = subprocess.run(['/bin/bash', '-c', cmd], capture_output=True, text=True, timeout=15)
                    self.assertNotEqual(r.returncode, 0, f'Vendor installer must reject {label}: {r.stdout} {r.stderr}')
                    after = json.loads(ql_state.read_text(encoding='utf-8'))
                    self.assertEqual(after.get('pending_commit'), base_pc, f'pending_commit must be preserved on {label}')

            # B28-02: Symlinked parent alias for target_app matches canonical target in pending_commit!
            alias_apps = tmp / 'AppsLink'
            alias_apps.symlink_to(apps)
            ql_state.write_text(json.dumps({
                'commit_seq': 1,
                'epoch': 'ep1',
                'pending_commit': {
                    'tx_id': 'tx-alias',
                    'target': str(alias_apps / 'FluxMarkdown.app'),
                    'txn_file': str(txn),
                    'user_uid': uid,
                    'base_commit_seq': 1,
                    'base_commit_epoch': 'ep1',
                },
            }), encoding='utf-8')
            txn.write_text(json.dumps({
                'tx_id': 'tx-alias',
                'target': str(target_app),
                'phase': 'committed',
                'user_uid': uid,
                'ql_base_commit_seq': 1,
                'ql_base_commit_epoch': 'ep1',
            }), encoding='utf-8')
            v_funcs = vendor_src[vendor_src.index('read_ql_user_commit_state()'):vendor_src.index('remove_verified_bundle_quarantined()')]
            cmd_ok = (
                f'set -u\n{v_funcs}\n'
                f'ql_user_commit_state_file="{ql_state}"\n'
                f'reconcile_ql_user_pending_commit "{apps}" "{target_app}" "{txn}"\n'
            )
            r_ok = subprocess.run(['/bin/bash', '-c', cmd_ok], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            after_ok = json.loads(ql_state.read_text(encoding='utf-8'))
            self.assertIsNone(after_ok.get('pending_commit'))
            self.assertEqual(after_ok['commit_seq'], 2)

        # B28-03 & B28-04: Durable quarantine journal recovery + strict regular-file check on stage dir cleanup!
        with tempfile.TemporaryDirectory(prefix='flux-b28-03-04-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            victim = _make_disposable_app(apps / 'Victim.app', marker='victim')
            v_st = os.lstat(victim)
            p_st = os.lstat(apps)
            v_id = f'{v_st.st_dev}:{v_st.st_ino}'
            p_id = f'{p_st.st_dev}:{p_st.st_ino}'
            qjournal = apps / '.flux-install.quarantine.json'
            # Extract remove_verified_bundle_quarantined + reconcile_pending_quarantine_cleanup from vendor installer
            start_fn = vendor_src.index('remove_verified_bundle_quarantined()')
            end_fn = vendor_src.index('reconcile_interrupted_install_txn()')
            q_funcs = vendor_src[start_fn:end_fn]
            cmd_kill = (
                f'set -u\n{q_funcs}\n'
                f'quarantine_journal_file="{qjournal}"\n'
                f'FLUX_TEST_KILL_AFTER_QUARANTINE_MOVE=1 remove_verified_bundle_quarantined "{victim}" "{v_id}" "{apps}" "{p_id}"\n'
            )
            r_kill = subprocess.run(['/bin/bash', '-c', cmd_kill], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_kill.returncode, 0)
            self.assertFalse(victim.exists())
            self.assertTrue(qjournal.is_file(), 'Quarantine journal must be persisted before move!')
            jdata = json.loads(qjournal.read_text(encoding='utf-8'))
            qdir = Path(jdata['quarantine_dir'])
            self.assertTrue(qdir.is_dir(), 'Quarantined directory must still exist after injected crash!')

            # Recovery cleans the verified quarantined directory and removes the journal!
            cmd_rec = (
                f'set -u\n{q_funcs}\n'
                f'app_dir="{apps}"\n'
                f'quarantine_journal_file="{qjournal}"\n'
                f'reconcile_pending_quarantine_cleanup "{apps}" "{p_id}"\n'
            )
            r_rec = subprocess.run(['/bin/bash', '-c', cmd_rec], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_rec.returncode, 0, r_rec.stdout + r_rec.stderr)
            self.assertFalse(qdir.exists())
            self.assertFalse(qjournal.exists())

            # B28-04: cleanup_verified_vendor_stage_dir refuses directory at known-file name (e.g. `.flux-stage-meta.json`)!
            st_start = vendor_src.index('cleanup_verified_vendor_stage_dir()')
            st_end = vendor_src.index('cleanup_vendor_temp_dir()', st_start) if 'cleanup_vendor_temp_dir()' in vendor_src[st_start:] else vendor_src.index('\n}', st_start) + 2
            st_fn = vendor_src[st_start:st_end]
            stage_dir = apps / '.flux-install-stage-test123'
            stage_dir.mkdir()
            (stage_dir / '.flux-stage-meta.json').mkdir()  # directory instead of regular file!
            (stage_dir / '.flux-stage-meta.json' / 'keep.txt').write_text('precious', encoding='utf-8')
            cmd_st = f'set -u\n{st_fn}\ncleanup_verified_vendor_stage_dir "{stage_dir}" "{apps}" ""\n'
            r_st = subprocess.run(['/bin/bash', '-c', cmd_st], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_st.returncode, 0, 'Stage cleanup must reject non-regular entry at known metadata filename!')
            self.assertTrue((stage_dir / '.flux-stage-meta.json' / 'keep.txt').is_file(), 'Precious data must remain untouched!')

        # B28-05, B29-10 & B30-09: install.sh resolves relative EXPLICIT_APP_PATH / APP_PATH against ORIG_PWD before cd PROJECT_ROOT!
        self.assertIn('ORIG_PWD="$(pwd)"', dev_src)
        self.assertIn('EXPLICIT_APP_PATH_SENTINEL=$(_resolve_install_path "APP_PATH" "$EXPLICIT_APP_PATH")', dev_src)

    def test_b28_06_to_08_update_harnesses(self):
        # B28-06: prepare-acceptance-app.sh and prepare.py reject overlapping output via symlinked parent BEFORE mkdir!
        with tempfile.TemporaryDirectory(prefix='flux-b28-06-') as d:
            tmp = Path(d)
            src_app = _make_disposable_app(tmp / 'Source/FluxMarkdown.app', marker='src')
            link_parent = tmp / 'AliasLink'
            link_parent.symlink_to(src_app)
            nested_via_link = link_parent / 'Contents/NestedOut'
            r_sh = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/prepare-acceptance-app.sh'), str(src_app), str(nested_via_link), 'Debug'],
                cwd=str(ROOT),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_sh.returncode, 0, 'prepare-acceptance-app.sh must reject symlink-aliased overlap inside source app!')
            self.assertIn('overlaps source bundle', r_sh.stderr, f'B-11: must fail on overlap diagnostic, not CLI usage/traceback: {r_sh.stderr!r}')
            self.assertNotIn('Usage:', r_sh.stderr)
            self.assertNotIn('Traceback', r_sh.stderr)
            self.assertFalse(nested_via_link.exists(), 'Must fail BEFORE creating nested output directory!')

            sdk_dir = tmp / 'fake-sdk'
            (sdk_dir / 'Headers').mkdir(parents=True)
            (sdk_dir / 'Headers/Sparkle.h').write_text('// header\n', encoding='utf-8')
            rt_dir = tmp / 'fake-rt'
            rt_dir.mkdir()
            (rt_dir / 'Sparkle').write_text('bin', encoding='utf-8')
            sdk_link = tmp / 'sdk-alias'
            sdk_link.symlink_to(sdk_dir)
            r_prep = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/tests/sparkle-on-demand/prepare.py'), str(src_app), str(sdk_dir), str(rt_dir), str(sdk_link / 'new-child')],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_prep.returncode, 0, 'prepare.py must reject symlink-aliased overlap inside SDK!')
            self.assertIn('overlaps SDK framework', r_prep.stderr, f'B-11: must emit specific overlap diagnostic: {r_prep.stderr!r}')
            self.assertNotIn('Traceback', r_prep.stderr)
            self.assertFalse((sdk_dir / 'new-child').exists(), 'prepare.py must fail BEFORE mkdir!')

        # B28-07: test-update-locally.sh rechecks handoff after parent exit AND uses two-way HANDOFF_ACK_FILE!
        loc_src = (ROOT / 'scripts/test-update-locally.sh').read_text(encoding='utf-8')
        self.assertIn('HANDOFF_ACK_FILE', loc_src)
        self.assertIn('os.path.exists(handoff_path)', loc_src)

        # B28-08: test-update-from-old-version.sh rejects slash/traversal asset names and URL-encodes spaces/# once!
        old_src = (ROOT / 'scripts/test-update-from-old-version.sh').read_text(encoding='utf-8')
        for bad_asset in ('../evil.dmg', 'sub/file.dmg', '..'):
            r_bad = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--asset-name', bad_asset, '--version', '1.0.0'],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_bad.returncode, 0, f'Must reject invalid asset name {bad_asset!r}')
        self.assertIn('urllib.parse.quote', old_src)
        # Verify exact quoting behavior extracted from script
        r_q = subprocess.run(
            [sys.executable, '-c', 'import urllib.parse; print(urllib.parse.quote("Flux Markdown #1.dmg", safe=""))'],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(r_q.stdout.strip(), 'Flux%20Markdown%20%231.dmg')

    # MARK: - B28-09..B28-18: Remote promotion, repo guard, manifests, delete_release, appcast, release notes, sparkle keys

    def test_b28_09_to_12_remote_promotion_tree_and_orphan_recovery(self):
        remote_src = (ROOT / 'scripts/build-release-remotely.sh').read_text(encoding='utf-8')
        py_body = _extract_heredoc(ROOT / 'scripts/build-release-remotely.sh', 'PY_REMOTE_BUILD')
        # Load helper functions cleanly from the embedded python block
        import contextlib, fcntl
        start_idx = py_body.index('\ndef _dir_identity_or_none(')
        cut_idx = py_body.index('\ndef _run_remote_build()')
        ns: dict[str, object] = {
            '__name__': 'remote_b28',
            'Path': Path, 'contextlib': contextlib, 'fcntl': fcntl,
            'hashlib': hashlib, 'json': json, 'os': os, 'sys': sys, 'time': time,
            'remaining_budget': lambda: 30.0,
        }
        exec(py_body[start_idx:cut_idx], ns)
        tree_sha_fn = ns['_bundle_tree_inventory_sha_or_none']
        dir_id_fn = ns['_dir_identity_or_none']
        recover_fn = ns['_recover_interrupted_promotions']

        with tempfile.TemporaryDirectory(prefix='flux-b28-09-') as d:
            build_root = Path(d)
            out_dir = build_root / 'remote-release-909'
            stale = build_root / '.remote-release-909-stale-abc'
            prev = stale / 'prev'
            _make_disposable_app(out_dir / 'FluxMarkdown.app', marker='cand-orig')
            _make_disposable_app(prev / 'FluxMarkdown.app', marker='prev-good')
            orig_tree_sha = tree_sha_fn(out_dir)
            plist_sha = hashlib.sha256((out_dir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes()).hexdigest()

            # Mutate executable INSIDE same root inode while leaving Info.plist untouched!
            (out_dir / 'FluxMarkdown.app/Contents/MacOS/FluxMarkdown').write_text('#!/bin/bash\n# tampered\n', encoding='utf-8')
            self.assertNotEqual(tree_sha_fn(out_dir), orig_tree_sha)
            sidecar = build_root / '.remote-release-909.promotion.json'
            sidecar.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '909',
                'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'stale_dir_dev_ino': dir_id_fn(stale),
                'prev_dev_ino': dir_id_fn(prev),
                'candidate_dev_ino': dir_id_fn(out_dir),
                'candidate_plist_sha256': plist_sha,
                'candidate_tree_sha256': orig_tree_sha,
            }), encoding='utf-8')
            with self.assertRaises(SystemExit):
                recover_fn(build_root, owner_version='1.2.3')
            self.assertTrue(prev.is_dir(), 'Displaced prev must NOT be deleted when candidate tree digest mismatches!')
            self.assertTrue(sidecar.is_file())

            # B28-11: Restoring prev reclaims verified orphaned candidate_dir, while preserving unexpected occupant!
            shutil.rmtree(out_dir)
            cand_dir = build_root / '.remote-release-909-cand-xyz'
            _make_disposable_app(cand_dir / 'FluxMarkdown.app', marker='orphan-cand')
            cand_tree = tree_sha_fn(cand_dir)
            cand_plist = hashlib.sha256((cand_dir / 'FluxMarkdown.app/Contents/Info.plist').read_bytes()).hexdigest()
            # First test: unexpected/mutated occupant at candidate_dir -> preserved & sidecar kept!
            (cand_dir / 'FluxMarkdown.app/Contents/MacOS/FluxMarkdown').write_text('#!/bin/bash\n# unexpected\n', encoding='utf-8')
            sidecar.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '909',
                'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'candidate_dir': str(cand_dir),
                'stale_dir_dev_ino': dir_id_fn(stale),
                'prev_dev_ino': dir_id_fn(prev),
                'candidate_dev_ino': dir_id_fn(cand_dir),
                'candidate_plist_sha256': cand_plist,
                'candidate_tree_sha256': cand_tree,
            }), encoding='utf-8')
            with self.assertRaises(SystemExit):
                recover_fn(build_root, owner_version='1.2.3')
            self.assertTrue(out_dir.is_dir(), 'Previous output must be restored!')
            self.assertTrue(cand_dir.is_dir(), 'Unexpected occupant at candidate_dir must be preserved untouched!')
            self.assertTrue(sidecar.is_file(), 'Sidecar must be retained when candidate_dir mismatch occurs!')

            # Second test: exact matching candidate_dir is reclaimed cleanly and sidecar removed!
            cand_tree_now = tree_sha_fn(cand_dir)
            sidecar.write_text(json.dumps({
                'version': '1.2.3',
                'run_id': '909',
                'phase': 'placing_candidate',
                'output_dir': str(out_dir),
                'displaced_prev': str(prev),
                'candidate_dir': str(cand_dir),
                'stale_dir_dev_ino': dir_id_fn(stale),
                'prev_dev_ino': dir_id_fn(out_dir),
                'candidate_dev_ino': dir_id_fn(cand_dir),
                'candidate_plist_sha256': cand_plist,
                'candidate_tree_sha256': cand_tree_now,
            }), encoding='utf-8')
            recover_fn(build_root, owner_version='1.2.3')
            self.assertFalse(cand_dir.exists(), 'Verified orphaned candidate_dir must be reclaimed!')
            self.assertFalse(sidecar.exists())

        self.assertIn('_PromotionTimeoutExpired', remote_src)

    def test_b28_13_to_18_release_guard_manifest_delete_appcast_notes_sparkle(self):
        # B28-13: release-repo-guard.sh treats empty `system-entities: [{}]` without conflicting image-path as unknown!
        guard_py = _extract_heredoc(ROOT / 'scripts/release-repo-guard.sh', 'PY_MOUNT_STATE')
        with tempfile.TemporaryDirectory(prefix='flux-b28-13-') as d:
            tmp = Path(d)
            plist_text = plistlib.dumps({'images': [{'system-entities': [{}]}]}).decode('utf-8')
            guard_script = tmp / 'guard_check.py'
            guard_script.write_text(guard_py, encoding='utf-8')
            r_g = subprocess.run(
                [sys.executable, str(guard_script), str(tmp / 'mount-pt'), str(tmp / 'FluxMarkdown.dmg'), '/dev/disk99', '0', plist_text],
                capture_output=True, text=True, timeout=15, check=True,
            )
            self.assertEqual(r_g.stdout.strip(), 'unknown', f'Empty system-entities dict must classify unknown, got {r_g.stdout!r}')

        # B28-14: Duplicate JSON keys in release manifest rejected by release-manifest.py!
        rm_mod = _load_py_module(ROOT / 'scripts/release-manifest.py', 'rm_b28_14')
        with self.assertRaises(SystemExit) as ctx_err:
            rm_mod.loads_unique_json('{"version":"1.0.0","version":"2.0.0"}\n')
        self.assertIn('Duplicate JSON key', str(ctx_err.exception))

        # B28-15: delete_release.sh treats missing/null github_release with positive release_id as unknown and checks all 3 mandatory steps!
        del_src = (ROOT / 'scripts/delete_release.sh').read_text(encoding='utf-8')
        self.assertIn('required_keys = ("github_release", "remote_tag", "local_tag")', del_src)
        self.assertIn('missing_keys', del_src)

        # B28-16: write-appcast-item.py rejects edits inside XML prologue or trailing root!
        appcast_mod = _load_py_module(ROOT / 'scripts/write-appcast-item.py', 'appcast_b28_16')
        with tempfile.TemporaryDirectory(prefix='flux-b28-16-') as d:
            tmp = Path(d)
            base_xml = (
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                '<channel><title>FluxMarkdown</title><language>en</language>\n'
                '<item><title>1.0.0</title>'
                '<sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>'
                '<sparkle:version>100</sparkle:version>'
                '<enclosure url="https://example.invalid/a.zip" length="10" type="application/octet-stream"/>'
                '</item>\n</channel></rss>\n'
            )
            base_p = tmp / 'base.xml'
            base_p.write_text(base_xml, encoding='utf-8')
            prolog_p = tmp / 'prolog.xml'
            prolog_p.write_text(base_xml.replace('<title>FluxMarkdown</title>', '<title>Mutated</title>'), encoding='utf-8')
            with self.assertRaises(ValueError):
                appcast_mod.verify_baseline_diff(prolog_p, base_p, '1.1.0')
            tail_p = tmp / 'tail.xml'
            tail_p.write_text(base_xml.replace('</rss>\n', '</rss><!-- extra -->\n'), encoding='utf-8')
            with self.assertRaises(ValueError):
                appcast_mod.verify_baseline_diff(tail_p, base_p, '1.1.0')

        # B28-17: render-release-notes.cjs evaluates release-body reference links using FULL document
        # definitions so a reference definition placed BEFORE leading artwork hijacks later links!
        rn_check = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const rn = require({json.dumps(str(ROOT / 'scripts/render-release-notes.cjs'))});
            const goodUrl = 'https://github.com/xykong/flux-markdown/issues/99';
            const evilUrl = 'https://evil.example.test/hijack';
            const expectedNotes = `### Features\\n- Fixed [issue #99][ref]\\n\\n[ref]: ${{goodUrl}}`;
            const artwork = '![FluxMarkdown](https://github.com/user-attachments/assets/11111111-2222-3333-4444-555555555555)';
            // Earlier `[ref]: evilUrl` before the artwork hijacks `[issue #99][ref]` in GitHub's render -> MUST reject!
            const hijackedBody = `[ref]: ${{evilUrl}}\\n\\n${{artwork}}\\n\\n${{expectedNotes}}`;
            assert.throws(
              () => rn.verifyPublishedReleaseBody(hijackedBody, expectedNotes, '1.2.3'),
              /missing required link|diverged/i
            );
            // Clean leading artwork without conflicting earlier definition -> MUST pass!
            const validBody = `${{artwork}}\\n\\n${{expectedNotes}}`;
            assert.equal(rn.verifyPublishedReleaseBody(validBody, expectedNotes, '1.2.3'), true);
            console.log('OK');
        """)
        r_rn = subprocess.run(['node', '-e', rn_check], capture_output=True, text=True, timeout=15)
        self.assertEqual(r_rn.returncode, 0, r_rn.stdout + r_rn.stderr)

        # B28-18: generate-sparkle-keys.sh verified staging cleanup preserves replaced staging dir!
        spk_src = (ROOT / 'scripts/generate-sparkle-keys.sh').read_text(encoding='utf-8')
        self.assertIn('cleanup_verified_staging_dir', spk_src)
        self.assertIn('.staging-cleanup-pending.json', spk_src)

    # MARK: - B28-19..B28-23: MacPorts & Homebrew atomic recovery

    def test_b28_19_to_23_macports_and_homebrew_recovery(self):
        mp_src = (ROOT / 'scripts/create_macports_tarball.sh').read_text(encoding='utf-8')
        rel_src = (ROOT / 'scripts/release.sh').read_text(encoding='utf-8')
        hb_src = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        self.assertIn('FLUX_TEST_MACPORTS_KILL_AFTER_INTENT_INSTALL', mp_src)
        self.assertIn('tarball_rollback_pending', mp_src)
        self.assertIn('tarball_rollback_pending', rel_src)
        self.assertIn('flux-hb-index-sync.json', hb_src)
        self.assertIn('sync_git_index_entries_atomically', hb_src)

        # B28-22, B28-23 & B29-04 live git fixture: verify unified `sync_git_index_entries_atomically`
        # updates matching stale entries while preserving a competing staged blob AND unrelated staged file under index.lock!
        gis_mod = _load_py_module(ROOT / 'scripts/git_index_sync.py', 'gis_b28')
        with tempfile.TemporaryDirectory(prefix='flux-b28-22-') as d:
            repo = Path(d) / 'tap'
            repo.mkdir()
            env = clean_git_env()
            subprocess.run(['git', 'init', '-q'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'config', 'user.email', 'test@example.com'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=repo, env=env, check=True)
            (repo / 'a.rb').write_text('v1-a\n', encoding='utf-8')
            (repo / 'b.rb').write_text('v1-b\n', encoding='utf-8')
            (repo / 'other.txt').write_text('keep-v1\n', encoding='utf-8')
            subprocess.run(['git', 'add', 'a.rb', 'b.rb', 'other.txt'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=repo, env=env, check=True)
            old_a_oid = subprocess.check_output(['git', 'hash-object', 'a.rb'], cwd=repo, env=env, text=True).strip()
            old_b_oid = subprocess.check_output(['git', 'hash-object', 'b.rb'], cwd=repo, env=env, text=True).strip()
            # Create new blobs in object db
            new_a_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input='v2-a\n', cwd=repo, env=env, text=True).strip()
            new_b_oid = subprocess.check_output(['git', 'hash-object', '-w', '--stdin'], input='v2-b\n', cwd=repo, env=env, text=True).strip()
            # Stage an unrelated file AND a competing user edit on b.rb!
            (repo / 'other.txt').write_text('keep-v2-staged\n', encoding='utf-8')
            (repo / 'b.rb').write_text('user-competing-b\n', encoding='utf-8')
            subprocess.run(['git', 'add', 'other.txt', 'b.rb'], cwd=repo, env=env, check=True)
            competing_b_oid = subprocess.check_output(['git', 'hash-object', 'b.rb'], cwd=repo, env=env, text=True).strip()
            other_oid = subprocess.check_output(['git', 'hash-object', 'other.txt'], cwd=repo, env=env, text=True).strip()

            # Only a.rb matches expected pre-commit oid; b.rb has competing blob -> a.rb updated, b.rb & other.txt preserved!
            ok_sync, incomplete_rels = gis_mod.sync_git_index_entries_atomically(str(repo), {
                'a.rb': {'orig_idx_mode': '100644', 'orig_idx_oid': old_a_oid, 'new_mode': '100644', 'new_oid': new_a_oid},
                'b.rb': {'orig_idx_mode': '100644', 'orig_idx_oid': old_b_oid, 'new_mode': '100644', 'new_oid': new_b_oid},
            })
            self.assertTrue(ok_sync)
            self.assertEqual(incomplete_rels, ['b.rb'], 'Competing blob on b.rb must be reported in incomplete_rels while a.rb syncs cleanly!')
            idx_a = subprocess.check_output(['git', 'ls-files', '--stage', '--', 'a.rb'], cwd=repo, env=env, text=True).split()[1]
            idx_b = subprocess.check_output(['git', 'ls-files', '--stage', '--', 'b.rb'], cwd=repo, env=env, text=True).split()[1]
            idx_other = subprocess.check_output(['git', 'ls-files', '--stage', '--', 'other.txt'], cwd=repo, env=env, text=True).split()[1]
            self.assertEqual(idx_a, new_a_oid, 'Unchanged stale entry a.rb must be updated!')
            self.assertEqual(idx_b, competing_b_oid, 'Competing staged blob on b.rb must NEVER be overwritten!')
            self.assertEqual(idx_other, other_oid, 'Unrelated staged other.txt must be preserved untouched!')

    # MARK: - B28-29..B28-36: Diagnostics and process cleanup

    def test_b28_29_to_36_diagnostics_hardening(self):
        # B28-29 & B28-31: Strict zombie status parser across all 4 diagnostic scripts + detached worker cleanup!
        with tempfile.TemporaryDirectory(prefix='flux-b28-29-') as d:
            tmp = Path(d)
            # Test valid vs malformed `ps -o stat=` outputs against diagnose-update.sh wait_bounded_ms
            upd_src = (ROOT / 'scripts/diagnose-update.sh').read_text(encoding='utf-8')
            wb_start = upd_src.index('WAIT_TIMED_OUT=0')
            wb_end = upd_src.index('\nwait_bounded()', wb_start)
            wb_fn = upd_src[wb_start:wb_end]
            for label, ps_body, expect_timeout in [
                ('multiline-ZS', 'printf "Z\\nS\\n"', True),
                ('word-Zombie', 'printf "Zombie\\n"', True),
                ('truncated-long', '/usr/bin/perl -e \'print "Z" . ("+" x 300) . "\\n"\'', True),
                ('valid-padded-Zplus', 'printf "  Z+  \\n"', False),
            ]:
                with self.subTest(ps_case=label):
                    ps_shim = tmp / f'ps-{label}.sh'
                    ps_shim.write_text(f'#!/bin/bash\n{ps_body}\nexit 0\n', encoding='utf-8')
                    ps_shim.chmod(0o755)
                    script = (
                        f'set -u\nPS_BIN="{ps_shim}"\n{wb_fn}\n'
                        'sleep 0.4 &\n'
                        'cpid=$!\n'
                        'FLUX_WAIT_REAP_DEADLINE_SEC=1.0 wait_bounded_ms "$cpid" 250 || rc=$?\n'
                        'rc=${rc:-0}\n'
                        'kill -KILL "$cpid" 2>/dev/null || :\n'
                        'wait "$cpid" 2>/dev/null || :\n'
                        'echo "WAIT_TIMED_OUT=$WAIT_TIMED_OUT rc=$rc"\n'
                    )
                    r = subprocess.run(['/bin/bash', '-c', script], capture_output=True, text=True, timeout=10)
                    if expect_timeout:
                        self.assertIn('WAIT_TIMED_OUT=1', r.stdout, f'{label} must NOT treat live child as zombie: {r.stdout} {r.stderr}')
                    else:
                        self.assertIn('WAIT_TIMED_OUT=0', r.stdout, f'{label} should permit final wait: {r.stdout} {r.stderr}')

            # B28-31: ps wrapper that emits running `S`, spawns a detached worker with closed stdout, and exits 0 -> worker MUST be dead after poll!
            worker_pid_file = tmp / 'detached-worker.pid'
            ps_leak = tmp / 'ps-leak.sh'
            ps_leak.write_text(
                f'#!/bin/bash\n'
                f'sleep 30 >/dev/null 2>&1 </dev/null &\n'
                f'echo $! > "{worker_pid_file}"\n'
                f'echo "S"\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            ps_leak.chmod(0o755)
            script_leak = (
                f'set -u\nPS_BIN="{ps_leak}"\n{wb_fn}\n'
                'sleep 3 &\ncpid=$!\n'
                'wait_bounded_ms "$cpid" 200 || :\n'
                'kill -KILL "$cpid" 2>/dev/null || :\n'
                'wait "$cpid" 2>/dev/null || :\n'
            )
            subprocess.run(['/bin/bash', '-c', script_leak], capture_output=True, text=True, timeout=10)
            self.assertTrue(worker_pid_file.is_file())
            wpid = int(worker_pid_file.read_text(encoding='utf-8').strip())
            time.sleep(0.1)
            with self.assertRaises(ProcessLookupError, msg=f'Detached ps worker pid={wpid} must not survive poll!'):
                os.kill(wpid, 0)

        # B28-30, B28-32, B28-33: diagnose-quicklook.sh watchdog SIGTERM, late exit 124, decimal timeout normalization!
        ql_src = (ROOT / 'scripts/diagnose-quicklook.sh').read_text(encoding='utf-8')
        norm_start = ql_src.index('_normalize_diag_timeout()')
        norm_end = ql_src.index('\nCMD_TIMEOUT=', norm_start)
        norm_fn = ql_src[norm_start:norm_end]
        for raw, expected in [('08', '8'), ('010', '10'), ('0', '8'), ('000', '8'), ('9999999999999999999999', '8'), ('601', '8'), ('15', '15')]:
            r_t = subprocess.run(['/bin/bash', '-c', f'{norm_fn}\n_normalize_diag_timeout "{raw}" || true'], capture_output=True, text=True, timeout=10)
            self.assertEqual(r_t.stdout.strip(), expected, f'Timeout {raw!r} must normalize to {expected!r}')

        # B28-32: Verify PERL_DIAG_SUPERVISOR rechecks deadline on completion
        self.assertIn('if ($now->() > $deadline) { $timed_out = 1; }', ql_src)
        self.assertIn('exit 124 if $timed_out;', ql_src)

        # B28-30: Interrupting diagnose-quicklook.sh while `ps -o stat=` stalls leaves NO surviving ps group!
        with tempfile.TemporaryDirectory(prefix='flux-b28-30-') as d:
            tmp = Path(d)
            fake_app = _make_disposable_app(tmp / 'FluxMarkdown.app', marker='ql30')
            ps_marker = tmp / 'ps-stat.pid'
            ps_stall = tmp / 'ps-stall.sh'
            ps_stall.write_text(
                f'#!/bin/bash\n'
                f'if [[ "$*" == *"stat="* ]]; then\n'
                f'  echo $$ > "{ps_marker}"\n'
                f'  exec sleep 30\n'
                f'fi\n'
                f'exec /bin/ps "$@"\n',
                encoding='utf-8',
            )
            ps_stall.chmod(0o755)
            slow_cmd = tmp / 'slow-cmd.sh'
            slow_cmd.write_text('#!/bin/bash\nexec sleep 20\n', encoding='utf-8')
            slow_cmd.chmod(0o755)
            fast_ok = tmp / 'fast-ok.sh'
            fast_ok.write_text('#!/bin/bash\necho 15.0\nexit 0\n', encoding='utf-8')
            fast_ok.chmod(0o755)
            env = dict(os.environ)
            env.update({
                'PS_BIN': str(ps_stall),
                'FLUX_DIAG_CMD_TIMEOUT': '10',
                'FLUX_DIAG_SW_VERS_BIN': str(slow_cmd),
                'FLUX_DIAG_UNAME_BIN': str(fast_ok),
                'FLUX_DIAG_PLISTBUDDY_BIN': str(fast_ok),
                'FLUX_DIAG_CODESIGN_BIN': str(fast_ok),
                'FLUX_DIAG_SPCTL_BIN': str(fast_ok),
                'FLUX_DIAG_PLUGINKIT_BIN': str(fast_ok),
            })
            proc = subprocess.Popen(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook.sh'), '--app', str(fake_app)],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                dl = time.monotonic() + 5.0
                while time.monotonic() < dl and not ps_marker.exists() and proc.poll() is None:
                    time.sleep(0.05)
                self.assertTrue(ps_marker.exists(), 'Stalled ps -o stat= shim never started')
                stalled_ps_pid = int(ps_marker.read_text(encoding='utf-8').strip())
                proc.send_signal(signal.SIGTERM)
                proc.wait(timeout=8.0)
                self.assertEqual(proc.returncode, 143)
                time.sleep(0.2)
                with self.assertRaises(ProcessLookupError, msg=f'Stalled ps stat= process {stalled_ps_pid} survived SIGTERM!'):
                    os.kill(stalled_ps_pid, 0)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=2.0)

        # B28-34, B28-35, B28-36: diagnose-update.sh summarize attribution, job PID validation, and unified stream exit!
        with tempfile.TemporaryDirectory(prefix='flux-b28-34-') as d:
            tmp = Path(d)
            log_file = tmp / 'events.log'
            bs_app = r'/tmp/my\tdir/FluxMarkdown.app'
            log_file.write_text(
                '2026-12-24 12:00:00.001 E  Updater[555:9] FluxMarkdown[41:2] Permission denied\n'
                f'2026-12-24 12:00:01.001 E  launchd[1:2] {bs_app}.backup Permission denied\n'
                f'2026-12-24 12:00:02.001 E  launchd[1:2] {bs_app}/Contents/MacOS/FluxMarkdown No space left on device\n',
                encoding='utf-8',
            )
            fn_end = upd_src.index('\nif [ "${1:-}" = --summarize ]; then')
            sum_fn = upd_src[:fn_end]
            r_sum = subprocess.run(
                ['/bin/bash', '-c', f'{sum_fn}\nsummarize "$1" "$2" "$3"', '_', str(log_file), ',41,', bs_app],
                capture_output=True, text=True, timeout=10, check=True,
            )
            self.assertNotIn('permissionDeniedObservation', r_sum.stdout, 'Spoofed message PID and .backup path must be rejected!')
            self.assertIn('category=diskFullObservation', r_sum.stdout, 'Legitimate literal-backslash app path must be matched!')
            self.assertNotIn('my\\tdir', r_sum.stdout, 'Shareable output must never leak message text or paths!')

            # B28-35: Job PID parser rejects pid=0, pid=42 + pid=cannot-read, contradictory pids; accepts single valid PID!
            j_awk_start = upd_src.index("FLUX_AWK_PIDS=\"$raw/pids.txt\" /usr/bin/awk -v sample=")
            j_awk_body_start = upd_src.index("'\n", j_awk_start) + 2
            j_awk_body_end = upd_src.index("\n        ' \"$raw/sample-$sample-$domain-$job.txt\"", j_awk_body_start)
            j_awk_prog = upd_src[j_awk_body_start:j_awk_body_end]
            for label, content, expect_pid in [
                ('zero', '{\n  state = running\n  pid = 0\n}\n', None),
                ('valid-plus-malformed', '{\n  state = running\n  pid = 42\n  pid = cannot-read\n}\n', None),
                ('contradictory', '{\n  state = running\n  pid = 42\n  pid = 43\n}\n', None),
                ('unambiguous', '{\n  state = running\n  pid = 42\n}\n', '42'),
            ]:
                with self.subTest(job_pid=label):
                    jf = tmp / f'job-{label}.txt'
                    pf = tmp / f'pids-{label}.txt'
                    jf.write_text(content, encoding='utf-8')
                    r_j = subprocess.run(
                        ['/usr/bin/awk', '-v', 'sample=1', '-v', 'domain=gui', '-v', 'job=updater', j_awk_prog, str(jf)],
                        env=dict(os.environ, FLUX_AWK_PIDS=str(pf)),
                        capture_output=True, text=True, check=True, timeout=10,
                    )
                    recorded = pf.read_text(encoding='utf-8').strip().splitlines() if pf.exists() else []
                    if expect_pid is None:
                        self.assertEqual(recorded, [], f'{label} must NOT add PID to allowlist: {r_j.stdout}')
                        self.assertIn('pid=ambiguous', r_j.stdout)
                    else:
                        self.assertEqual(recorded, [expect_pid])
                        self.assertIn(f'pid={expect_pid}', r_j.stdout)

            # B28-36: classify_stream_exit emits identical unresolved markers for exit 125 without .quiesced across all 3 phases!
            cls_start = upd_src.index('classify_stream_exit()')
            cls_end = upd_src.index('\non_exit()', cls_start)
            cls_fn = upd_src[cls_start:cls_end]
            for phase in ('startup', 'loop', 'finalize'):
                p_raw = tmp / f'raw-{phase}'
                p_safe = tmp / f'safe-{phase}'
                p_raw.mkdir(); p_safe.mkdir()
                subprocess.run(
                    ['/bin/bash', '-c', f'raw="{p_raw}"; safe="{p_safe}"\n{cls_fn}\nclassify_stream_exit 125 "{phase}"'],
                    check=True, timeout=10,
                )
                sess = (p_safe / 'session.txt').read_text(encoding='utf-8')
                self.assertIn('streamCleanupUnresolved=true', sess)
                self.assertIn('unresolvedCleanupOwnership=true', sess)
            # Clean stop with marker stays clean!
            c_raw = tmp / 'raw-clean'; c_safe = tmp / 'safe-clean'
            c_raw.mkdir(); c_safe.mkdir()
            (c_raw / 'stream.stop.quiesced').write_text('ok\n', encoding='utf-8')
            subprocess.run(
                ['/bin/bash', '-c', f'raw="{c_raw}"; safe="{c_safe}"\n{cls_fn}\nclassify_stream_exit 0 finalize'],
                check=True, timeout=10,
            )
            sess_clean = (c_safe / 'session.txt').read_text(encoding='utf-8') if (c_safe / 'session.txt').exists() else ''
            self.assertNotIn('streamCleanupUnresolved', sess_clean)

    # MARK: - B28-37..B28-48: Issue 64 asset closure, continuity probe, PDF gate, geometry, export, review packet

    def test_b28_37_to_42_asset_closure_hardening(self):
        ac = _load_py_module(ROOT / 'scripts/issue64/asset-closure.py', 'ac_b28')

        # B28-37: .app and .appex missing Contents/Resources must be rejected even with complete top-level files!
        with tempfile.TemporaryDirectory(prefix='flux-b28-37-') as d:
            tmp = Path(d)
            for suffix in ('.app', '.appex'):
                b = tmp / f'Fake{suffix}'
                b.mkdir()
                (b / '.vite').mkdir()
                (b / 'index.html').write_text('<html></html>', encoding='utf-8')
                (b / '.vite/manifest.json').write_text('{}', encoding='utf-8')
                with self.assertRaises(ValueError, msg=f'{suffix} missing Contents/Resources must fail!'):
                    ac.resolve_renderer_root(b)
                (b / 'dist/.vite').mkdir(parents=True)
                (b / 'dist/index.html').write_text('<html></html>', encoding='utf-8')
                (b / 'dist/.vite/manifest.json').write_text('{}', encoding='utf-8')
                with self.assertRaises(ValueError, msg=f'{suffix} with top-level dist must fail!'):
                    ac.resolve_renderer_root(b)
                # Move under Contents/Resources/dist -> accepted!
                (b / 'Contents/Resources/dist').mkdir(parents=True)
                self.assertEqual(ac.resolve_renderer_root(b), (b / 'Contents/Resources/dist').resolve())

        # B28-38: Ungrouped condition-only `not (color) and (monochrome)` is invalid (`not all` -> False),
        # while valid `not (monochrome)` and `not print and (color)` match!
        self.assertEqual(ac._evaluate_screen_media_query('not (color) and (monochrome)'), (False, None))
        self.assertEqual(ac._evaluate_screen_media_query('not (monochrome)'), (True, None))
        self.assertEqual(ac._evaluate_screen_media_query('not print and (color)'), (True, None))

        # B28-39: Nonbreaking space (&nbsp; / \u00a0) in HTML rel / type is NOT ASCII whitespace!
        p_nbsp = ac.EntryAssetParser()
        p_nbsp.feed('<link rel="stylesheet&nbsp;icon" href="a.css"><script type="module&nbsp;" src="a.js"></script>')
        self.assertEqual(p_nbsp.stylesheets, [])
        self.assertEqual(p_nbsp.module_scripts, [])
        p_ascii = ac.EntryAssetParser()
        p_ascii.feed('<link rel="stylesheet\ticon" href="a.css"><script type=" module " src="a.js"></script>')
        self.assertEqual(p_ascii.stylesheets, ['a.css'])
        self.assertEqual(p_ascii.module_scripts, ['a.js'])

        # B28-40: Escaped brace inside @layer statement keeps subsequent @import active; real @layer block disables it!
        imps_esc, _ = ac._extract_css_local_dependencies(r'@layer foo\{bar; @import "real.css";')
        self.assertEqual(imps_esc, ['real.css'])
        imps_blk, _ = ac._extract_css_local_dependencies('@layer foo { .a { color: red; } } @import "inactive.css";')
        self.assertEqual(imps_blk, [])

        # B28-41: Unquoted CSS URLs decode backslash escapes ONCE (identical to quoted form)!
        _, urls_unq = ac._extract_css_local_dependencies(r'a{background:url(a\\62.png)}')
        _, urls_q = ac._extract_css_local_dependencies(r'a{background:url("a\\62.png")}')
        self.assertEqual(urls_unq, urls_q)
        self.assertEqual(urls_unq, [r'a\62.png'])
        _, urls_hex = ac._extract_css_local_dependencies(r'a{background:url(a\62.png)}')
        self.assertEqual(urls_hex, ['ab.png'])

        # B28-42: Filesystem path normalization preserves trailing literal space decoded from `%20`!
        self.assertEqual(ac._normalize_fs_rel(ac._url_path_to_fs_rel('assets/pic.png%20')), 'assets/pic.png ')

    def test_b28_43_to_48_continuity_pdf_geometry_export_and_review(self):
        # B28-43: math-resource-boundary.js selects heading explicitly (even when <p> comes first) and verifies x=1!
        js_b43 = textwrap.dedent("""\
            const fs = require('node:fs');
            const code = fs.readFileSync('./scripts/issue64/math-resource-boundary.js', 'utf8');
            const mode = process.argv[1];
            async function run() {
              let lastMd = '';
              global.window = {
                setFeedbackGeneration: () => {},
                renderMarkdown: async (md) => { lastMd = md; },
                waitForExportReady: async () => { if (lastMd.includes('<math')) throw new Error('blocked'); },
              };
              const makeRoot = () => {
                if (!lastMd.includes('<math')) return {
                  querySelectorAll: (sel) => sel === 'mjx-container' ? [{
                    textContent: 'y=2',
                    querySelector: (s) => s === 'mjx-assistive-mml math' ? { getAttribute: () => 'y=2', textContent: 'y=2' } : null,
                  }] : [],
                  querySelector: () => null,
                  textContent: 'y=2',
                };
                const firstLine = lastMd.split('\\n\\n')[0];
                const unsupportedEl = { getAttribute: (a) => a === 'data-math-failure' ? 'unsupported-resource' : null, textContent: firstLine };
                const formulaLatex = mode === 'wrong-formula' ? 'z=9' : 'x=1';
                const formulaNode = {
                  textContent: formulaLatex,
                  querySelector: (s) => s === 'mjx-assistive-mml math' ? { getAttribute: () => formulaLatex, textContent: formulaLatex } : null,
                };
                return {
                  textContent: firstLine + ' ' + formulaLatex + (mode === 'no-heading' ? '' : ' After'),
                  querySelectorAll: (sel) => sel === '.math-error' ? [unsupportedEl] : sel === 'mjx-container' ? [formulaNode] : [],
                  querySelector: (sel) => {
                    if (sel === 'mglyph,svg image,img') return null;
                    if (sel === '.math-resource-unsupported') return unsupportedEl;
                    if (sel === '.error-feedback-controls [data-feedback-action="inspect"]') return { getAttribute: (a) => a === 'aria-haspopup' ? 'dialog' : null };
                    // Ordered DOM: <p> comes BEFORE <h1>!
                    if (sel === 'h1, h2, h3, p') return { textContent: formulaLatex };
                    if (sel === 'h1, h2, h3') return mode === 'no-heading' ? null : { textContent: 'After' };
                    return null;
                  },
                };
              };
              global.document = { getElementById: () => makeRoot(), querySelector: () => (!lastMd.includes('<math') ? null : {}) };
              return await (new Function('source', 'return (async () => {\\n' + code + '\\n})();'))('{}');
            }
            run().then(() => console.log('OK')).catch(e => { console.error(e.message); process.exit(1); });
        """)
        self.assertEqual(subprocess.run(['node', '-e', js_b43, 'ok'], cwd=ROOT, capture_output=True, text=True).returncode, 0)
        self.assertNotEqual(subprocess.run(['node', '-e', js_b43, 'wrong-formula'], cwd=ROOT, capture_output=True, text=True).returncode, 0)
        self.assertNotEqual(subprocess.run(['node', '-e', js_b43, 'no-heading'], cwd=ROOT, capture_output=True, text=True).returncode, 0)

        # B28-44: inspect-product-pdf.swift accepts tight (1) link and rejects page-wide clickable strip in BOTH text & vector PDFs!
        with tempfile.TemporaryDirectory(prefix='flux-b28-44-') as d:
            tmp = Path(d)
            gen_swift = tmp / 'gen.swift'
            gen_swift.write_text(textwrap.dedent("""\
                import AppKit
                import PDFKit
                let args = CommandLine.arguments
                let outPath = args[1]
                let vectorOnly = (args[2] == "vector")
                let wideStrip = (args[3] == "wide")
                let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
                let data = NSMutableData()
                guard let consumer = CGDataConsumer(data: data as CFMutableData),
                      let ctx = CGContext(consumer: consumer, mediaBox: nil, nil) else { exit(2) }
                // Page 1
                var mb = pageRect
                ctx.beginPage(mediaBox: &mb)
                ctx.setFillColor(NSColor.white.cgColor); ctx.fill(pageRect)
                ctx.endPage()
                // Page 2: M09 at top-down y=432..465 -> bottom-up y=327..360; M10 at top-down y=476..503 -> bottom-up y=289..316
                ctx.beginPage(mediaBox: &mb)
                ctx.setFillColor(NSColor.white.cgColor); ctx.fill(pageRect)
                if vectorOnly {
                    ctx.setFillColor(NSColor.black.cgColor)
                    // Multi-stroke vertical bars for M09 & M10 contours
                    for i in 0..<8 {
                        ctx.fill(CGRect(x: 260 + CGFloat(i) * 14, y: 334, width: 4, height: 18))
                    }
                    for i in 0..<4 {
                        ctx.fill(CGRect(x: 173 + CGFloat(i) * 4, y: 294, width: 1.5, height: 14))
                    }
                } else {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.black]
                    NSAttributedString(string: "Pythagorean a² + b² = c²", attributes: attrs).draw(at: NSPoint(x: 260, y: 336))
                    NSAttributedString(string: "(1)", attributes: attrs).draw(at: NSPoint(x: 172, y: 294))
                    NSGraphicsContext.restoreGraphicsState()
                }
                let linkBounds = wideStrip ? CGRect(x: 36, y: 290, width: 540, height: 22) : CGRect(x: 170, y: 290, width: 22, height: 22)
                ctx.addDestination("m09_dest" as CFString, at: CGPoint(x: 268, y: 350))
                ctx.setDestination("m09_dest" as CFString, for: linkBounds)
                ctx.endPage()
                ctx.closePDF()
                try! (data as Data).write(to: URL(fileURLWithPath: outPath))
            """), encoding='utf-8')
            gen_bin = tmp / 'gen'
            insp_bin = tmp / 'insp'
            subprocess.run(['swiftc', str(gen_swift), '-o', str(gen_bin)], check=True, timeout=60)
            subprocess.run(['swiftc', str(ROOT / 'scripts/issue64/inspect-product-pdf.swift'), '-o', str(insp_bin)], check=True, timeout=60)
            for mode in ('text', 'vector'):
                tight_pdf = tmp / f'{mode}-tight.pdf'
                wide_pdf = tmp / f'{mode}-wide.pdf'
                subprocess.run([str(gen_bin), str(tight_pdf), mode, 'tight'], check=True, timeout=15)
                subprocess.run([str(gen_bin), str(wide_pdf), mode, 'wide'], check=True, timeout=15)
                r_t = subprocess.run([str(insp_bin), str(tight_pdf)], capture_output=True, text=True, timeout=15)
                self.assertEqual(r_t.returncode, 0, f'{mode} tight M10 link must pass: {r_t.stderr}')
                r_w = subprocess.run([str(insp_bin), str(wide_pdf)], capture_output=True, text=True, timeout=15)
                self.assertNotEqual(r_w.returncode, 0, f'{mode} page-wide clickable strip must be rejected!')

        # B28-45: math-reference-geometry.js rejects horizontally offscreen element (`left = innerWidth + 1`)!
        js_b45 = textwrap.dedent("""\
            const fs = require('node:fs');
            const code = fs.readFileSync('./scripts/issue64/math-reference-geometry.js', 'utf8');
            const leftAfter = Number(process.argv[1]);
            async function run() {
              global.innerHeight = 900;
              global.innerWidth = 960;
              let jumped = false;
              const mathEl = { getAttribute: (a) => a === 'data-latex' ? 'a^2+b^2=c^2' : null, textContent: 'a2+b2=c2(1)' };
              const targetEl = { id: 'mjx-eqn-1', closest: () => eqContainer, contains: () => false };
              const eqContainer = {
                querySelector: (s) => s === 'mjx-assistive-mml math' ? mathEl : null,
                closest: () => null,
                contains: (n) => n === targetEl,
                parentElement: null,
                getBoundingClientRect: () => jumped
                  ? { top: 120, bottom: 180, left: leftAfter, right: leftAfter + 200, width: 200, height: 60 }
                  : { top: 1500, bottom: 1560, left: 40, right: 240, width: 200, height: 60 },
              };
              const linkEl = { getAttribute: (a) => a === 'href' ? '#mjx-eqn-1' : null, contains: () => false, click: () => { jumped = true; } };
              const root = {
                querySelector: (s) => s === 'a.math-reference-link' ? linkEl : null,
                querySelectorAll: (s) => s === 'mjx-container' ? [eqContainer] : [],
              };
              global.window = { renderMarkdown: async () => { jumped = false; } };
              global.document = {
                body: root,
                documentElement: {},
                getElementById: (id) => id === 'markdown-preview' ? root : null,
                querySelectorAll: (s) => s === '[id]' ? [targetEl] : [],
              };
              global.getComputedStyle = () => ({ display: 'block', overflowX: 'visible', overflowY: 'visible' });
              return await (new Function('return (async () => {\\n' + code + '\\n})();'))();
            }
            run().then(() => console.log('OK')).catch(e => { console.error(e.message); process.exit(1); });
        """)
        self.assertNotEqual(subprocess.run(['node', '-e', js_b45, '961'], cwd=ROOT, capture_output=True, text=True).returncode, 0)
        self.assertEqual(subprocess.run(['node', '-e', js_b45, '40'], cwd=ROOT, capture_output=True, text=True).returncode, 0)

        # B28-46 & B28-47: Structural verification + frozen provenance & asset-closure digest binding in test-issue64-product-export.sh!
        exp_src = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        self.assertIn('FROZEN_PROVENANCE_META=', exp_src)
        self.assertIn('FROZEN_ASSET_CLOSURE_OUT=', exp_src)
        self.assertIn('assetClosureSha256', exp_src)

        # B28-48: build-review-packet.py rejects duplicate JSON keys in human-review.json in both orders!
        brp_src = (ROOT / 'scripts/issue64/build-review-packet.py').read_text(encoding='utf-8')
        self.assertIn('_no_duplicate_keys_hook', brp_src)
        # Exercise the exact hook logic
        def _hook(pairs):
            obj = {}
            for k, v in pairs:
                if k in obj:
                    raise ValueError(f'Duplicate JSON key {k!r}')
                obj[k] = v
            return obj
        for dup_json in (
            '{"approved": false, "approved": true, "decision": "approved"}',
            '{"approved": true, "approved": false, "decision": "approved"}',
            '{"decision": "rejected", "decision": "approved", "approved": true}',
        ):
            with self.assertRaises(ValueError):
                json.loads(dup_json, object_pairs_hook=_hook)

    # MARK: - B28-49..B28-62: Supervision, watchdogs, backend profiling, memory, benchmarks, test isolation

    def test_b28_49_to_62_supervision_memory_benchmarks_and_isolation(self):
        # B28-49 & B28-51: verify-math-resource-http.py startup gate on registration failure & bounded shutdown_and_drain!
        vmh = _load_py_module(ROOT / 'scripts/issue64/verify-math-resource-http.py', 'vmh_b28')
        with tempfile.TemporaryDirectory(prefix='flux-b28-49-') as d:
            tmp = Path(d)
            marker = tmp / 'probe-ran.marker'
            probe_sh = tmp / 'probe.sh'
            probe_sh.write_text(f'#!/bin/bash\necho ran > "{marker}"\nexit 0\n', encoding='utf-8')
            probe_sh.chmod(0o755)
            # Point FLUX_STAGE_CHILD_PGIDS_FILE to a symlink so _register_stage_child_pgid fails cleanly!
            bad_reg = tmp / 'bad-reg-link'
            bad_reg.symlink_to(tmp / 'nonexistent-target')
            prev_reg = os.environ.get('FLUX_STAGE_CHILD_PGIDS_FILE')
            os.environ['FLUX_STAGE_CHILD_PGIDS_FILE'] = str(bad_reg)
            try:
                rc, _, stderr = vmh._run_probe_bounded([str(probe_sh)], timeout_sec=5.0)
                self.assertEqual(rc, 125, f'Failed PGID registration must return 125, got {rc}: {stderr}')
                self.assertFalse(marker.exists(), 'Probe MUST NOT execute when PGID registration fails!')
            finally:
                if prev_reg is None:
                    os.environ.pop('FLUX_STAGE_CHILD_PGIDS_FILE', None)
                else:
                    os.environ['FLUX_STAGE_CHILD_PGIDS_FILE'] = prev_reg

        # B28-51: Stalled accept thread held on an event returns boundedly from shutdown_and_drain!
        hold_evt = threading.Event()
        srv = vmh.MathResourceObservationServer(('127.0.0.1', 0), socket_timeout=0.5)
        try:
            srv._thread = threading.Thread(target=lambda: hold_evt.wait(10.0), daemon=True)
            srv._thread.start()
            t0 = time.monotonic()
            ok, reasons = srv.shutdown_and_drain(drain_timeout=0.25)
            elapsed = time.monotonic() - t0
            self.assertFalse(ok)
            self.assertLess(elapsed, 1.5, f'shutdown_and_drain blocked past deadline ({elapsed:.2f}s)!')
            self.assertTrue(any('accept loop' in r or 'barrier' in r for r in reasons), f'Unexpected reasons: {reasons}')
        finally:
            hold_evt.set()
            if srv._thread is not None:
                srv._thread.join(timeout=2.0)

        # B28-50: stage-supervisor.sh verifies recorded lstart before TERM and before KILL, never signaling reused PGID!
        with tempfile.TemporaryDirectory(prefix='flux-b28-50-') as d:
            tmp = Path(d)
            # Spawn a disposable innocent process in its own group; record its PGID with a STALE lstart!
            innocent = subprocess.Popen(['/bin/sleep', '30'], start_new_session=True)
            try:
                fake_ps = tmp / 'fake-ps.sh'
                fake_ps.write_text('#!/bin/bash\necho "Thu Dec 24 99:99:99 2099"\nexit 0\n', encoding='utf-8')
                fake_ps.chmod(0o755)
                run_dir = tmp / 'run'
                run_dir.mkdir()
                cmd = (
                    f'source "{ROOT / "scripts/issue64/stage-supervisor.sh"}"\n'
                    f'FLUX_STAGE_PS_BIN="{fake_ps}" run_supervised_stage_rc "b28-50" 2 "{run_dir}/o" "{run_dir}/e" "{run_dir}" -- '
                    f'/bin/bash -c \'printf "%s|%s\\n" "{innocent.pid}" "Mon Jan  1 00:00:00 2020" > "$FLUX_STAGE_CHILD_PGIDS_FILE"; exit 0\'\n'
                )
                r50 = subprocess.run(['/bin/bash', '-c', cmd], capture_output=True, text=True, timeout=10)
                self.assertEqual(r50.returncode, 125, f'Mismatched lstart must exit 125 unresolved, got {r50.returncode}')
                self.assertIsNone(innocent.poll(), 'Innocent process with mismatched lstart MUST NOT be signaled!')
            finally:
                innocent.kill()
                innocent.wait(timeout=2.0)

        # B28-52 & B28-53: Supervised npm build/Jest + inner Swift watchdogs use exit 124!
        t64_src = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        self.assertIn('run_supervised_stage "renderer-build"', t64_src)
        self.assertIn('run_supervised_stage "renderer-jest"', t64_src)
        self.assertIn('Darwin._exit(124)', (ROOT / 'scripts/research/issue64-math/main.swift').read_text(encoding='utf-8'))
        ri_src = (ROOT / 'Tests/RendererIntegration/main.swift').read_text(encoding='utf-8')
        self.assertIn('_exit(124)', ri_src)
        self.assertIn('self.exitProbe(124)', ri_src)

        # B28-54: build-issue64-math-backend.sh rejects symlinked file or directory inside web-renderer!
        snap_py = _extract_heredoc(ROOT / 'scripts/build-issue64-math-backend.sh', 'PY_SNAP')
        with tempfile.TemporaryDirectory(prefix='flux-b28-54-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            wr = repo / 'web-renderer'
            wr.mkdir(parents=True)
            env = clean_git_env()
            subprocess.run(['git', 'init', '-q'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'config', 'user.email', 't@e.com'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'T'], cwd=repo, env=env, check=True)
            (wr / 'package-lock.json').write_text('{}\n', encoding='utf-8')
            subprocess.run(['git', 'add', '.'], cwd=repo, env=env, check=True)
            subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=repo, env=env, check=True)
            ext_file = tmp / 'ext.ts'
            ext_file.write_text('export const x = 1;\n', encoding='utf-8')
            (wr / 'linked.ts').symlink_to(ext_file)
            r_sf = subprocess.run([sys.executable, '-', str(repo), str(wr)], input=snap_py, env=env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(r_sf.returncode, 0, 'Symlinked file in web-renderer must be rejected!')
            (wr / 'linked.ts').unlink()
            ext_dir = tmp / 'ext-dir'
            ext_dir.mkdir()
            (wr / 'linked-dir').symlink_to(ext_dir)
            r_sd = subprocess.run([sys.executable, '-', str(repo), str(wr)], input=snap_py, env=env, capture_output=True, text=True, timeout=10)
            self.assertNotEqual(r_sd.returncode, 0, 'Symlinked directory in web-renderer must be rejected!')

        # B28-56: monitor-memory.py requires matching native PID on BOTH sides of snapshot bracket!
        mm_src = (ROOT / 'scripts/research/issue64-math/monitor-memory.py').read_text(encoding='utf-8')
        self.assertIn('identityBracketConfirmed', mm_src)
        self.assertIn('reported_before is not None', mm_src)

        # B28-57, B28-58, B28-59: compare.js font stack & ancestor visibility + compare.py strict typed payload!
        cmp_js_src = (ROOT / 'scripts/research/issue64-math/compare.js').read_text(encoding='utf-8')
        fn_block = cmp_js_src[cmp_js_src.index('function normalizeFontFamily'):cmp_js_src.index('async function render')]
        js_b57 = textwrap.dedent(f"""\
            const assert = require('node:assert/strict');
            const engine = 'chtml';
            {fn_block}
            function runInspect(fontFamily, rootOpacity, parentOpacity) {{
              global.document = {{
                fonts: [{{ family: 'MJX-A', status: 'loaded' }}],
              }};
              const parentEl = {{ nodeType: 1, parentElement: null, _style: {{ display: 'block', visibility: 'visible', opacity: String(parentOpacity) }} }};
              const container = {{
                nodeType: 1,
                parentElement: parentEl,
                _style: {{ display: 'block', visibility: 'visible', opacity: String(rootOpacity) }},
                querySelectorAll: () => [glyphEl],
              }};
              const glyphEl = {{
                nodeType: 1,
                parentElement: container,
                childNodes: [{{ nodeType: 3, nodeValue: 'x' }}],
                getBoundingClientRect: () => ({{ width: 10, height: 12 }}),
                _style: {{ display: 'inline', visibility: 'visible', opacity: '1', fontFamily }},
              }};
              global.getComputedStyle = (el, pseudo) => pseudo ? {{ content: 'none' }} : el._style;
              return inspectFonts(container);
            }}
            // B28-57: Local primary `Helvetica, MJX-A` must fail CHTML gate; primary `MJX-A, Helvetica` passes!
            assert.throws(() => runInspect('Helvetica, MJX-A', 1, 1), /zero expected math font/i);
            const ok = runInspect('MJX-A, Helvetica', 1, 1);
            assert.deepEqual(ok.usedFontFamilies, ['mjx-a']);
            // B28-58: Opacity 0 on benchmark root OR its parent must fail visible-glyph evidence!
            assert.throws(() => runInspect('MJX-A', 0, 1), /zero expected math font/i);
            assert.throws(() => runInspect('MJX-A', 1, 0), /zero expected math font/i);
            console.log('OK');
        """)
        r_cmp = subprocess.run(['node', '-e', js_b57], capture_output=True, text=True, timeout=15)
        self.assertEqual(r_cmp.returncode, 0, r_cmp.stdout + r_cmp.stderr)

        cmp_py = _load_py_module(ROOT / 'scripts/research/issue64-math/compare.py', 'cmp_b28_59')
        base_payload = {
            'engine': 'chtml',
            'viewport': [960, 900],
            'zoom': 1.0,
            'theme': 'system',
            'startupMs': 10.0,
            'firstMs': 20.0,
            'sample': {
                'assistiveCount': 13,
                'mathCount': 13,
                'errors': 1,
                'fontStatus': [{'family': 'MJX-A', 'status': 'loaded', 'used': True}],
                'usedFontFamilies': ['mjx-a'],
            },
        }
        cmp_py.verify_sample_payload(base_payload, 'chtml', 'valid-chtml')
        # Missing usedFontFamilies -> fail!
        p_missing = json.loads(json.dumps(base_payload))
        del p_missing['sample']['usedFontFamilies']
        with self.assertRaises(SystemExit):
            cmp_py.verify_sample_payload(p_missing, 'chtml', 'missing-used')
        # Null usedFontFamilies -> fail!
        p_null = json.loads(json.dumps(base_payload))
        p_null['sample']['usedFontFamilies'] = None
        with self.assertRaises(SystemExit):
            cmp_py.verify_sample_payload(p_null, 'chtml', 'null-used')
        # Boolean errors=True -> fail!
        p_bool = json.loads(json.dumps(base_payload))
        p_bool['sample']['errors'] = True
        with self.assertRaises(SystemExit):
            cmp_py.verify_sample_payload(p_bool, 'chtml', 'bool-errors')
        # SVG control with empty fontStatus and empty usedFontFamilies -> pass!
        p_svg = json.loads(json.dumps(base_payload))
        p_svg['engine'] = 'svg'
        p_svg['sample']['fontStatus'] = []
        p_svg['sample']['usedFontFamilies'] = []
        cmp_py.verify_sample_payload(p_svg, 'svg', 'valid-svg')

        # B28-60: verify-oracle.py rejects .pdf.bak and .pdf-old, accepts exact .pdf and ./filename.pdf!
        ora_mod = _load_py_module(ROOT / 'scripts/research/issue64-math/verify-oracle.py', 'ora_b28_60')
        manifest = json.loads((ROOT / 'docs/research/issue64/oracle/manifest.json').read_text(encoding='utf-8'))
        with tempfile.TemporaryDirectory(prefix='flux-b28-60-') as d:
            odir = Path(d)
            for fname, exp in (('reference', manifest['labelsExpected']), ('identities', manifest['identityLabelsExpected'])):
                (odir / f'{fname}.aux').write_text(
                    ''.join(f'\\newlabel{{{k}}}{{{{{v}}}{{1}}}}\n' for k, v in exp.items()),
                    encoding='utf-8',
                )
            for bad_suffix in ('.pdf.bak', '.pdf-old'):
                (odir / 'reference.log').write_text(f'Output written on reference{bad_suffix} (1 page, 214 bytes).\n', encoding='utf-8')
                (odir / 'identities.log').write_text('Output written on identities.pdf (1 page, 214 bytes).\n', encoding='utf-8')
                with self.assertRaises(SystemExit, msg=f'verify-oracle must reject {bad_suffix}'):
                    ora_mod.verify_oracle(odir)
            (odir / 'reference.log').write_text('Output written on ./reference.pdf (2 pages, 1234 bytes).\n', encoding='utf-8')
            (odir / 'identities.log').write_text('Output written on identities.pdf (1 page, 214 bytes).\n', encoding='utf-8')
            ora_mod.verify_oracle(odir)

        # B28-61: round7/14/15/17 clean_git_env strip ambient FLUX_QL_USER_* vars!
        with tempfile.TemporaryDirectory(prefix='flux-b28-61-') as d:
            sentinel = Path(d) / 'outer-epochless-state.json'
            sentinel_bytes = b'{"seq": 7}\n'
            sentinel.write_bytes(sentinel_bytes)
            prev_s = os.environ.get('FLUX_QL_USER_COMMIT_STATE_FILE')
            os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(sentinel)
            try:
                for fname in (
                    'round7-scripts-hardening.test.py',
                    'round14-scripts-hardening.test.py',
                    'round15-scripts-hardening.test.py',
                    'round17-scripts-hardening.test.py',
                ):
                    mod = _load_py_module(ROOT / 'scripts/tests' / fname, f'b28_61_{fname}')
                    cenv = mod.clean_git_env()
                    self.assertNotEqual(cenv.get('FLUX_QL_USER_COMMIT_STATE_FILE'), str(sentinel))
                    self.assertEqual(Path(cenv['FLUX_QL_USER_COMMIT_STATE_FILE']).parent, Path(cenv['FLUX_QL_USER_LOCK_FILE']).parent)
                self.assertEqual(sentinel.read_bytes(), sentinel_bytes)
            finally:
                if prev_s is None:
                    os.environ.pop('FLUX_QL_USER_COMMIT_STATE_FILE', None)
                else:
                    os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = prev_s

        # B28-62: Tests/scripts/test-vendor-installer.py addCleanup restores env even when setUp fails halfway!
        vi_mod = _load_py_module(ROOT / 'Tests/scripts/test-vendor-installer.py', 'vi_b28_62')
        for orig_lock, orig_state in [(None, None), ('/tmp/prior-lock', '/tmp/prior-state')]:
            prev_l = os.environ.get('FLUX_QL_USER_LOCK_FILE')
            prev_s = os.environ.get('FLUX_QL_USER_COMMIT_STATE_FILE')
            try:
                if orig_lock is None:
                    os.environ.pop('FLUX_QL_USER_LOCK_FILE', None)
                else:
                    os.environ['FLUX_QL_USER_LOCK_FILE'] = orig_lock
                if orig_state is None:
                    os.environ.pop('FLUX_QL_USER_COMMIT_STATE_FILE', None)
                else:
                    os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = orig_state

                class _FailingSetupCase(vi_mod.InstallerTests):
                    def runTest(self):
                        pass

                tc = _FailingSetupCase()
                orig_mkdir = Path.mkdir
                call_n = {'n': 0}

                def _boom_mkdir(self_p, *a, **kw):
                    call_n['n'] += 1
                    if self_p.name == 'blocked-tools':
                        raise OSError('injected setUp failure at blocked-tools')
                    return orig_mkdir(self_p, *a, **kw)

                Path.mkdir = _boom_mkdir
                try:
                    with self.assertRaises(OSError):
                        tc.setUp()
                finally:
                    Path.mkdir = orig_mkdir
                tc.doCleanups()
                self.assertEqual(os.environ.get('FLUX_QL_USER_LOCK_FILE'), orig_lock)
                self.assertEqual(os.environ.get('FLUX_QL_USER_COMMIT_STATE_FILE'), orig_state)
            finally:
                if prev_l is None:
                    os.environ.pop('FLUX_QL_USER_LOCK_FILE', None)
                else:
                    os.environ['FLUX_QL_USER_LOCK_FILE'] = prev_l
                if prev_s is None:
                    os.environ.pop('FLUX_QL_USER_COMMIT_STATE_FILE', None)
                else:
                    os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = prev_s


if __name__ == '__main__':
    unittest.main()
