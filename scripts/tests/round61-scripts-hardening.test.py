#!/usr/bin/env python3
"""Regression tests for Round 61 build, distribution, script, benchmark, and doc fixes (B-F01..B-F22)."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[2]
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir

_QL_ISO_DIR_R61 = create_suite_ql_isolation_dir("flux-r61-ql-")


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _clean_env(**extra: str) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(("GIT_", "FLUX_TEST_", "FLUX_QL_", "FLUX_PORTFILE_", "FLUX_DMG_", "FLUX_INSTALL_"))
    }
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R61)
    env.update(extra)
    return env


def _extract_heredoc(path: Path, tag: str) -> str:
    text = path.read_text(encoding="utf-8")
    m = re.search(rf"<<'{re.escape(tag)}'\n(.*?)\n{re.escape(tag)}(?:\n|$)", text, re.DOTALL)
    assert m is not None, f"Could not extract heredoc {tag!r} from {path}"
    return m.group(1)


def _snap_for(p: Path) -> str:
    st = os.lstat(p)
    return json.dumps({
        "dev": st.st_dev,
        "ino": st.st_ino,
        "size": st.st_size,
        "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
    })


def _git(repo: Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", *args],
        cwd=str(repo),
        env=_clean_env(),
        text=True,
    ).strip()


def _make_signed_flux_app(app_dir: Path, bundle_id: str = "com.xykong.Markdown") -> Path:
    macos = app_dir / "Contents/MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    exe = macos / "FluxMarkdown"
    exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    exe.chmod(0o755)
    plist = {
        "CFBundleIdentifier": bundle_id,
        "CFBundleExecutable": "FluxMarkdown",
        "CFBundleShortVersionString": "1.66.973",
        "CFBundleVersion": "973",
    }
    with open(app_dir / "Contents/Info.plist", "wb") as fh:
        plistlib.dump(plist, fh)
    subprocess.run(
        ["/usr/bin/codesign", "--force", "--deep", "--sign", "-", str(app_dir)],
        check=True,
        capture_output=True,
    )
    return app_dir


class Round61ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-F01 (P0): release.sh PY_EXCHANGE_BUMP preserves open-fd edits to .version & CHANGELOG.md
    # ------------------------------------------------------------------
    def test_bf01_release_exchange_and_resume_preserve_open_fd_edits(self):
        py_exchange = _extract_heredoc(ROOT / "scripts/release.sh", "PY_EXCHANGE_BUMP")
        for target_role in ("version", "changelog"):
            with self.subTest(target_role=target_role):
                with tempfile.TemporaryDirectory(prefix=f"flux-r61-bf01-{target_role}-") as td:
                    tmp = Path(td)
                    repo = tmp / "repo"
                    repo.mkdir()
                    _git(repo, "init", "-b", "master")
                    _git(repo, "config", "user.email", "test@example.com")
                    _git(repo, "config", "user.name", "Test")
                    ver_p = repo / ".version"
                    cl_p = repo / "CHANGELOG.md"
                    ver_p.write_text("1.3.3\n", encoding="utf-8")
                    cl_p.write_text("## [Unreleased]\n\n- Old\n", encoding="utf-8")
                    _git(repo, "add", ".version", "CHANGELOG.md")
                    _git(repo, "commit", "-m", "base")
                    base_commit = _git(repo, "rev-parse", "HEAD")
                    exp_ver_sha = hashlib.sha256(ver_p.read_bytes()).hexdigest()
                    exp_cl_sha = hashlib.sha256(cl_p.read_bytes()).hexdigest()

                    temp_cl = tmp / "new-cl.md"
                    temp_cl.write_text("## [Unreleased]\n\n## [1.3.4] - 2026-12-30\n\n- Old\n", encoding="utf-8")
                    intent_f = tmp / "prep-intent-v1.3.4.json"
                    intent_f.write_text(json.dumps({
                        "version": "1.3.4",
                        "base_commit": base_commit,
                        "base_version_sha256": exp_ver_sha,
                        "base_changelog_sha256": exp_cl_sha,
                    }), encoding="utf-8")

                    target_p = ver_p if target_role == "version" else cl_p
                    edit_bytes = b"1.3.3-human-edit\n" if target_role == "version" else b"## [Unreleased]\n\n- late human edit\n"

                    # Hold an open rw descriptor on the original inode across the swap, then flush
                    # the late edit right during the changelog_displaced_verified intent update!
                    site = tmp / "site"
                    site.mkdir()
                    (site / "sitecustomize.py").write_text(
                        "import os\n"
                        "_real_replace = os.replace\n"
                        "_held_fd = os.open(os.environ['BF01_TARGET'], os.O_RDWR)\n"
                        "_writes = 0\n"
                        "class _ReplaceHook:\n"
                        "    def __call__(self, src, dst, *a, **kw):\n"
                        "        global _writes, _held_fd\n"
                        "        res = _real_replace(src, dst, *a, **kw)\n"
                        "        if str(dst) == os.environ['BF01_INTENT']:\n"
                        "            _writes += 1\n"
                        "            if _writes == 3 and _held_fd >= 0:\n"
                        "                os.ftruncate(_held_fd, 0)\n"
                        "                os.lseek(_held_fd, 0, os.SEEK_SET)\n"
                        "                os.write(_held_fd, os.environ['BF01_PAYLOAD'].encode('utf-8'))\n"
                        "                os.close(_held_fd)\n"
                        "                _held_fd = -1\n"
                        "        return res\n"
                        "os.replace = _ReplaceHook()\n",
                        encoding="utf-8",
                    )

                    r = subprocess.run(
                        [
                            sys.executable, "-B", "-c", py_exchange,
                            base_commit, str(ver_p), str(cl_p), "1.3.4",
                            str(temp_cl), exp_ver_sha, exp_cl_sha, str(intent_f),
                        ],
                        cwd=str(repo),
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF01_TARGET=str(target_p),
                            BF01_INTENT=str(intent_f),
                            BF01_PAYLOAD=edit_bytes.decode("utf-8"),
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r.returncode, 0, f"B-F01 ({target_role}): must fail on late open-fd edit")
                    self.assertIn("Conflict detected on displaced release file backup", r.stderr)
                    glob_pat = ".version.swap.*" if target_role == "version" else ".CHANGELOG.swap.*"
                    kept = list(repo.glob(glob_pat))
                    self.assertEqual(len(kept), 1, f"B-F01 ({target_role}): modified swap file must survive; stderr={r.stderr}")
                    self.assertEqual(kept[0].read_bytes(), edit_bytes)
                    self.assertIn(str(kept[0]), r.stderr)
                    updated_intent = json.loads(intent_f.read_text(encoding="utf-8"))
                    key = "version_displaced_verified" if target_role == "version" else "changelog_displaced_verified"
                    self.assertFalse(updated_intent.get(key), "Conflicting swap file must NOT stay marked verified")

    # ------------------------------------------------------------------
    # B-F02 (P0): write-appcast-item.py preserves late open-fd edit during final dir fsync (both branches)
    # ------------------------------------------------------------------
    def test_bf02_write_appcast_preserves_late_open_fd_edit_on_both_branches(self):
        script = ROOT / "scripts/write-appcast-item.py"
        base_xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
            '  <channel>\n'
            '    <title>FluxMarkdown</title>\n'
            '    <language>en</language>\n'
            '  </channel>\n'
            '</rss>\n'
        )
        new_item = (
            '<item>'
            '<title>Version 1.66.973</title>'
            '<link>https://github.com/xykong/flux-markdown/releases/tag/v1.66.973</link>'
            '<sparkle:version>973</sparkle:version>'
            '<sparkle:shortVersionString>1.66.973</sparkle:shortVersionString>'
            '<sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>'
            '<pubDate>Wed, 30 Dec 2026 00:00:00 +0000</pubDate>'
            '<description><![CDATA[<p>Release 1.66.973</p>]]></description>'
            '<enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.66.973/FluxMarkdown-1.66.973.dmg" '
            'length="12345" type="application/octet-stream" sparkle:edSignature="AAAA" />'
            '</item>'
        )
        for disable_swap in ("0", "1"):
            with self.subTest(disable_swap=disable_swap):
                with tempfile.TemporaryDirectory(prefix=f"flux-r61-bf02-sw{disable_swap}-") as td:
                    tmp = Path(td)
                    appcast = tmp / "appcast.xml"
                    appcast.write_text(base_xml, encoding="utf-8")
                    receipt = tmp / "appcast.sha256"
                    late_edit = "<!-- LAST HUMAN FEED EDIT -->\n" + base_xml

                    site = tmp / "site"
                    site.mkdir()
                    # Trigger the open-fd write on the LAST dir fsync (1st on swap, 2nd on fallback)
                    target_dir_sync = "1" if disable_swap == "0" else "2"
                    (site / "sitecustomize.py").write_text(
                        "import os, stat\n"
                        "_real_fsync = os.fsync\n"
                        "_held_fd = os.open(os.environ['BF02_APPCAST'], os.O_RDWR)\n"
                        "_dir_syncs = 0\n"
                        "_target = int(os.environ['BF02_TARGET_SYNC'])\n"
                        "class _FsyncHook:\n"
                        "    def __call__(self, fd):\n"
                        "        global _dir_syncs, _held_fd\n"
                        "        res = _real_fsync(fd)\n"
                        "        if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                        "            _dir_syncs += 1\n"
                        "            if _dir_syncs == _target and _held_fd >= 0:\n"
                        "                os.ftruncate(_held_fd, 0)\n"
                        "                os.lseek(_held_fd, 0, os.SEEK_SET)\n"
                        "                os.write(_held_fd, os.environ['BF02_EDIT'].encode('utf-8'))\n"
                        "                os.close(_held_fd)\n"
                        "                _held_fd = -1\n"
                        "        return res\n"
                        "os.fsync = _FsyncHook()\n",
                        encoding="utf-8",
                    )

                    r = subprocess.run(
                        [
                            sys.executable, "-B", str(script),
                            str(appcast),
                            "1.66.973",
                            "--output-sha256-file", str(receipt),
                        ],
                        input=new_item,
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap,
                            BF02_APPCAST=str(appcast),
                            BF02_TARGET_SYNC=target_dir_sync,
                            BF02_EDIT=late_edit,
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r.returncode, 0, f"B-F02 (disable_swap={disable_swap}): must fail on late open-fd edit")
                    self.assertFalse(receipt.exists(), "B-F02: Must NOT write success receipt after displaced edit conflict")
                    displaced = list(tmp.glob(".appcast.xml.displaced.*.bak"))
                    self.assertEqual(len(displaced), 1, f"B-F02: Displaced backup must survive; stderr={r.stderr}")
                    self.assertEqual(displaced[0].read_text(encoding="utf-8"), late_edit)
                    self.assertIn(str(displaced[0]), r.stderr)

    # ------------------------------------------------------------------
    # B-F03 (P1): build-release-remotely.sh recovers exchanging_prev with prev inside quarantine_dir
    # ------------------------------------------------------------------
    def test_bf03_remote_build_exchange_recovery_accepts_quarantined_prev_and_rejects_foreign(self):
        src = (ROOT / "scripts/build-release-remotely.sh").read_text(encoding="utf-8")
        s = src.index("def _dir_identity_or_none(")
        e = src.index("\ndef _run_remote_build(", s)
        helper_code = src[s:e]

        ns = {
            "os": os, "sys": sys, "json": json, "hashlib": hashlib,
            "stat": stat, "Path": Path,
        }
        # Also pull `_durable_unlink` and `_bundle_plist_sha_or_none` / `_bundle_tree_inventory_sha_or_none`
        pre_s = src.index("def _fsync_dir(")
        pre_code = src[pre_s:e]
        ns.update({
            "contextlib": __import__("contextlib"),
            "ctypes": __import__("ctypes"),
            "datetime": __import__("datetime"),
            "errno": __import__("errno"),
            "fcntl": __import__("fcntl"),
            "shutil": shutil,
            "signal": __import__("signal"),
            "subprocess": subprocess,
            "tempfile": tempfile,
            "time": __import__("time"),
            "timeout_total": 60.0,
            "remaining_budget": lambda: 60.0,
            "uuid": __import__("uuid"),
            "re": re,
        })
        exec(compile(pre_code, "build-release-remotely.sh", "exec"), ns)
        recover = ns["_recover_interrupted_promotions"]
        dir_id = ns["_dir_identity_or_none"]
        tree_sha = ns["_bundle_tree_inventory_sha_or_none"]
        plist_sha = ns["_bundle_plist_sha_or_none"]

        # 1. Valid hard stop right after moving displaced prev -> quarantine_dir/prev (still phase=exchanging_prev)
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf03-ok-") as td:
            build_root = Path(td)
            out_dir = build_root / "remote-release-999"
            _make_signed_flux_app(out_dir / "FluxMarkdown.app")
            q_dir = build_root / ".remote-release-999-displaced-abc"
            q_prev = q_dir / "prev"
            _make_signed_flux_app(q_prev / "FluxMarkdown.app")
            sidecar = build_root / ".remote-release-999.promotion.json"
            sidecar.write_text(json.dumps({
                "version": "1.66.973",
                "run_id": "999",
                "phase": "exchanging_prev",
                "displaced_layout": "exchange_pair",
                "output_dir": str(out_dir),
                "candidate_dir": str(build_root / ".remote-release-999-extract-xyz"),
                "displaced_prev": str(build_root / ".remote-release-999-extract-xyz"),
                "quarantine_dir": str(q_dir),
                "stale_dir_dev_ino": dir_id(q_dir),
                "prev_dev_ino": dir_id(q_prev),
                "candidate_dev_ino": dir_id(out_dir),
                "candidate_plist_sha256": plist_sha(out_dir),
                "candidate_tree_sha256": tree_sha(out_dir),
            }), encoding="utf-8")

            recover(build_root, owner_version="1.66.973")
            self.assertFalse(q_dir.exists(), "B-F03: Verified quarantined prev must be cleaned up on retry")
            self.assertFalse(sidecar.exists(), "B-F03: Sidecar must retire once recovery succeeds")
            self.assertTrue((out_dir / "FluxMarkdown.app").is_dir())

        # 2. Unexpected sibling inside quarantine_dir must be preserved!
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf03-bad-") as td:
            build_root = Path(td)
            out_dir = build_root / "remote-release-999"
            _make_signed_flux_app(out_dir / "FluxMarkdown.app")
            q_dir = build_root / ".remote-release-999-displaced-abc"
            q_prev = q_dir / "prev"
            q_prev.mkdir(parents=True)
            (q_dir / "foreign-sibling.txt").write_text("keep-me", encoding="utf-8")
            sidecar = build_root / ".remote-release-999.promotion.json"
            sidecar.write_text(json.dumps({
                "version": "1.66.973",
                "run_id": "999",
                "phase": "exchanging_prev",
                "displaced_layout": "exchange_pair",
                "output_dir": str(out_dir),
                "candidate_dir": str(build_root / ".remote-release-999-extract-xyz"),
                "displaced_prev": str(build_root / ".remote-release-999-extract-xyz"),
                "quarantine_dir": str(q_dir),
                "stale_dir_dev_ino": dir_id(q_dir),
                "prev_dev_ino": dir_id(q_prev),
                "candidate_dev_ino": dir_id(out_dir),
                "candidate_plist_sha256": plist_sha(out_dir),
                "candidate_tree_sha256": tree_sha(out_dir),
            }), encoding="utf-8")

            with self.assertRaises(SystemExit) as cm:
                recover(build_root, owner_version="1.66.973")
            self.assertEqual(cm.exception.code, 1)
            self.assertTrue((q_dir / "foreign-sibling.txt").is_file(), "Foreign sibling must be preserved")
            self.assertTrue(sidecar.is_file())

        # 3. Mismatched prev_dev_ino inside quarantine_dir/prev must be rejected & preserved!
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf03-ino-") as td:
            build_root = Path(td)
            out_dir = build_root / "remote-release-999"
            _make_signed_flux_app(out_dir / "FluxMarkdown.app")
            q_dir = build_root / ".remote-release-999-displaced-abc"
            q_prev = q_dir / "prev"
            q_prev.mkdir(parents=True)
            (q_prev / "keep.txt").write_text("do-not-delete", encoding="utf-8")
            sidecar = build_root / ".remote-release-999.promotion.json"
            sidecar.write_text(json.dumps({
                "version": "1.66.973",
                "run_id": "999",
                "phase": "exchanging_prev",
                "displaced_layout": "exchange_pair",
                "output_dir": str(out_dir),
                "candidate_dir": str(build_root / ".remote-release-999-extract-xyz"),
                "displaced_prev": str(build_root / ".remote-release-999-extract-xyz"),
                "quarantine_dir": str(q_dir),
                "stale_dir_dev_ino": dir_id(q_dir),
                "prev_dev_ino": "0:0",
                "candidate_dev_ino": dir_id(out_dir),
                "candidate_plist_sha256": plist_sha(out_dir),
                "candidate_tree_sha256": tree_sha(out_dir),
            }), encoding="utf-8")

            with self.assertRaises(SystemExit) as cm:
                recover(build_root, owner_version="1.66.973")
            self.assertEqual(cm.exception.code, 1)
            self.assertTrue((q_prev / "keep.txt").is_file(), "Mismatched prev must be preserved")
            self.assertTrue(sidecar.is_file())

    # ------------------------------------------------------------------
    # B-F04 (P1): Standalone create_dmg.sh replacement persists durable intent and recovers exit 98
    # ------------------------------------------------------------------
    def test_bf04_standalone_dmg_replacement_recovers_after_backup_stop(self):
        py_pub = _extract_heredoc(ROOT / "scripts/create_dmg.sh", "PY_PUB_DMG")
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf04-") as td:
            tmp = Path(td)
            dst = tmp / "FluxMarkdown.dmg"
            prior_bytes = b"PRIOR-DMG-CONTENT-B-F04"
            dst.write_bytes(prior_bytes)

            stage1_dir = tmp / ".FluxMarkdown.dmg.stage.1"
            stage1_dir.mkdir()
            stage1 = stage1_dir / "new1.dmg"
            stage1.write_bytes(b"CANDIDATE-1")

            # Run 1 (standalone, digest_out=""): stop right after moving prior DMG to backup (exit 98)
            r1 = subprocess.run(
                [sys.executable, "-B", "-c", py_pub, str(stage1), str(dst), _snap_for(stage1), ""],
                cwd=str(tmp),
                env=_clean_env(FLUX_TEST_STOP_AFTER_DMG_BACKUP="1"),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r1.returncode, 98, f"Expected stop-after-backup exit 98; stderr={r1.stderr}")
            self.assertFalse(dst.exists())
            intent_p = tmp / ".FluxMarkdown.dmg.pub-intent.json"
            self.assertTrue(intent_p.is_file(), "B-F04: Standalone replacement MUST persist publication intent")

            # Run 2: retry standalone replacement where next placement fails (injected intent rename fail)
            # -> prior DMG MUST be restored first so it remains available at dst!
            stage2_dir = tmp / ".FluxMarkdown.dmg.stage.2"
            stage2_dir.mkdir()
            stage2 = stage2_dir / "new2.dmg"
            stage2.write_bytes(b"CANDIDATE-2")
            r2 = subprocess.run(
                [sys.executable, "-B", "-c", py_pub, str(stage2), str(dst), _snap_for(stage2), ""],
                cwd=str(tmp),
                env=_clean_env(FLUX_TEST_FAIL_DMG_INTENT_RENAME="1"),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertTrue(dst.is_file(), "B-F04: Retry must restore prior DMG before attempting next placement")
            self.assertEqual(dst.read_bytes(), prior_bytes)
            self.assertFalse(list(tmp.glob(".dmg-prev.*.bak")), "Backup should be restored cleanly with no orphan")

            # Control: foreign occupant placed at dst while standalone intent is pending must NOT be overwritten!
            r3 = subprocess.run(
                [sys.executable, "-B", "-c", py_pub, str(stage2), str(dst), _snap_for(stage2), ""],
                cwd=str(tmp),
                env=_clean_env(FLUX_TEST_STOP_AFTER_DMG_BACKUP="1"),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r3.returncode, 98)
            foreign_bytes = b"FOREIGN-DMG-DO-NOT-OVERWRITE"
            dst.write_bytes(foreign_bytes)
            stage3 = tmp / "new3.dmg"
            stage3.write_bytes(b"CANDIDATE-3")
            r4 = subprocess.run(
                [sys.executable, "-B", "-c", py_pub, str(stage3), str(dst), _snap_for(stage3), ""],
                cwd=str(tmp),
                env=_clean_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r4.returncode, 0, "B-F04: Foreign destination during recovery must fail closed")
            self.assertEqual(dst.read_bytes(), foreign_bytes)

    # ------------------------------------------------------------------
    # B-F05 (P1): verify-release-correction.py uses create-only first baseline freeze
    # ------------------------------------------------------------------
    def test_bf05_concurrent_first_baseline_freeze_preserves_winner_and_allows_matching_retry(self):
        mod = _load_module("vrc_r61", ROOT / "scripts/verify-release-correction.py")
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf05-") as td:
            root = Path(td)
            rel_json = {
                "id": 42,
                "tag_name": "v1.66.973",
                "target_commitish": "master",
                "name": "v1.66.973",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-12-30T00:00:00Z",
                "body": "old notes",
                "assets": [{"id": 7, "name": "FluxMarkdown.dmg", "size": 4, "digest": None}],
            }
            (root / "release-before.json").write_text(json.dumps(rel_json), encoding="utf-8")
            (root / "release-current.json").write_text(json.dumps(rel_json), encoding="utf-8")
            (root / "notes-after.md").write_text("updated notes\n", encoding="utf-8")
            file_a = root / "a.dmg"
            file_b = root / "b.dmg"
            file_a.write_bytes(b"AAAA")
            file_b.write_bytes(b"BBBB")

            # Interleave A pausing right before _create_only_write_text while B freezes BBBB first!
            orig_create = mod._create_only_write_text
            entered_a = threading.Event()
            release_a = threading.Event()
            results: dict[str, int] = {}

            def run_a():
                args = type("A", (), {
                    "dir": str(root),
                    "allow_unavailable_digest": True,
                    "verified_asset_file": [f"FluxMarkdown.dmg={file_a}"],
                    "verified_baseline_asset_file": [],
                })()
                try:
                    results["A"] = mod.cmd_prepare_release_patch(args)
                except SystemExit as exc:
                    results["A"] = int(exc.code) if isinstance(exc.code, int) else 1

            def wrapped_create(dest, text):
                if threading.current_thread().name == "worker-A":
                    entered_a.set()
                    release_a.wait(timeout=5.0)
                return orig_create(dest, text)

            mod._create_only_write_text = wrapped_create
            try:
                t_a = threading.Thread(target=run_a, name="worker-A")
                t_a.start()
                self.assertTrue(entered_a.wait(timeout=5.0))
                # B runs and freezes BBBB first!
                args_b = type("B", (), {
                    "dir": str(root),
                    "allow_unavailable_digest": True,
                    "verified_asset_file": [f"FluxMarkdown.dmg={file_b}"],
                    "verified_baseline_asset_file": [],
                })()
                self.assertEqual(mod.cmd_prepare_release_patch(args_b), 0)
                release_a.set()
                t_a.join(timeout=5.0)
            finally:
                mod._create_only_write_text = orig_create

            self.assertNotEqual(results.get("A"), 0, "B-F05: Loser A with different digest MUST fail instead of overwriting B")
            frozen = json.loads((root / "verified-baseline-assets.json").read_text(encoding="utf-8"))
            self.assertEqual(
                frozen["assets"]["FluxMarkdown.dmg"]["sha256"],
                hashlib.sha256(b"BBBB").hexdigest(),
                "B-F05: Winning frozen baseline B must remain intact",
            )
            # Matching retry with B succeeds cleanly!
            self.assertEqual(mod.cmd_prepare_release_patch(args_b), 0)

    # ------------------------------------------------------------------
    # B-F06 (P1): update-homebrew-cask.sh remove_pending_manual_if_unchanged fails on EIO
    # ------------------------------------------------------------------
    def test_bf06_homebrew_pending_cleanup_fails_nonzero_on_eio_and_succeeds_on_retry(self):
        py_rm = _extract_heredoc(ROOT / "scripts/update-homebrew-cask.sh", "PY_RM_PENDING_COND")
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf06-") as td:
            tmp = Path(td)
            pending = tmp / ".flux-cask-pending-v1.66.973.json"
            content = b'{"version":"1.66.973"}\n'
            pending.write_bytes(content)
            st = os.lstat(pending)
            exp_id = f"{st.st_dev}:{st.st_ino}"
            exp_sha = hashlib.sha256(content).hexdigest()

            # Inject EIO from libc.renameatx_np
            site = tmp / "site"
            site.mkdir()
            (site / "sitecustomize.py").write_text(
                "import ctypes, errno\n"
                "_real_cdll = ctypes.CDLL\n"
                "class _RenameFn:\n"
                "    def __call__(self, *a):\n"
                "        ctypes.set_errno(errno.EIO)\n"
                "        return -1\n"
                "class _FakeLib:\n"
                "    def __init__(self, real):\n"
                "        self._real = real\n"
                "        self.renameatx_np = _RenameFn()\n"
                "class _CDLLHook:\n"
                "    def __call__(self, name, *a, **kw):\n"
                "        return _FakeLib(_real_cdll(name, *a, **kw))\n"
                "ctypes.CDLL = _CDLLHook()\n",
                encoding="utf-8",
            )
            r_fail = subprocess.run(
                [sys.executable, "-B", "-c", py_rm, str(pending), exp_id, exp_sha],
                env=_clean_env(PYTHONPATH=str(site)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_fail.returncode, 0, "B-F06: EIO leaving owned handoff in place MUST exit nonzero")
            self.assertTrue(pending.is_file(), "Owned handoff must remain preserved on EIO")
            self.assertIn("retry --resume", r_fail.stderr)

            # Retry without fault -> cleanly retires pending handoff!
            r_ok = subprocess.run(
                [sys.executable, "-B", "-c", py_rm, str(pending), exp_id, exp_sha],
                env=_clean_env(),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ok.returncode, 0, f"Retry must succeed: {r_ok.stderr}")
            self.assertFalse(pending.exists())

    # ------------------------------------------------------------------
    # B-F07 (P2): Makefile & docs/testing/TESTING.md preserve ` = ` inside build product paths
    # ------------------------------------------------------------------
    def test_bf07_makefile_and_testing_doc_preserve_equals_in_products_path(self):
        mk = (ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn('sub(/^[[:space:]]*BUILT_PRODUCTS_DIR = /, "")', mk)
        sample = "    BUILT_PRODUCTS_DIR = /Volumes/Dev = Build/Products/Release\n"
        out = subprocess.check_output(
            ["awk", '/^[[:space:]]*BUILT_PRODUCTS_DIR = /{sub(/^[[:space:]]*BUILT_PRODUCTS_DIR = /, ""); print; exit}'],
            input=sample, text=True,
        ).strip()
        self.assertEqual(out, "/Volumes/Dev = Build/Products/Release")

        doc = (ROOT / "docs/testing/TESTING.md").read_text(encoding="utf-8")
        self.assertIn('sub(/^[[:space:]]*TARGET_BUILD_DIR = /, "")', doc)
        self.assertNotIn("awk -F ' = '", doc)

    # ------------------------------------------------------------------
    # B-F08 & B-F09 (P2): asset-closure.py handles UTF-8 BOM CSS @import and active <video poster>
    # ------------------------------------------------------------------
    def test_bf08_bf09_asset_closure_css_bom_import_and_video_poster(self):
        mod = _load_module("asset_closure_r61", ROOT / "scripts/issue64/asset-closure.py")
        # B-F08: BOM before @import must NOT suppress top-level @import!
        imports, urls = mod._extract_css_local_dependencies('\ufeff@import "missing.css";\n.a { color: red; }\n')
        self.assertEqual(imports, ["missing.css"])
        self.assertEqual(urls, [])

        # B-F09: Active <video poster> collected; <template><video poster> ignored; data: skipped!
        p = mod.EntryAssetParser()
        p.feed(
            '<html><head></head><body>'
            '<video poster="assets/poster.png"></video>'
            '<video poster="data:image/png;base64,AA=="></video>'
            '<template><video poster="assets/inert-poster.png"></video></template>'
            '</body></html>'
        )
        p.close()
        self.assertIn("assets/poster.png", p.image_refs)
        self.assertNotIn("assets/inert-poster.png", p.image_refs)

    # ------------------------------------------------------------------
    # B-F10, B-F11, B-F12 (P2): install-flux-markdown.sh symlink appdir, Unicode audit, uninstall journal
    # ------------------------------------------------------------------
    def test_bf10_bf11_bf12_vendor_installer_appdir_unicode_audit_and_uninstall_recovery(self):
        vendor_script = ROOT / "scripts/install-flux-markdown.sh"
        src_text = vendor_script.read_text(encoding="utf-8")
        # Hard static invariants: ZERO python3 (case-insensitive) and ZERO POSIX::fsync
        self.assertIsNone(re.search(r"python3", src_text, re.IGNORECASE))
        self.assertNotIn("POSIX::fsync", src_text)

        # B-F10: Symlinked --appdir rejected consistently BEFORE install just like uninstall!
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf10-") as td:
            tmp = Path(td)
            src_app = _make_signed_flux_app(tmp / "src/FluxMarkdown.app")
            real_apps = tmp / "real-apps"
            real_apps.mkdir()
            sym_apps = tmp / "alias-apps"
            sym_apps.symlink_to(real_apps)
            r_inst = subprocess.run(
                ["/bin/bash", str(vendor_script), "--source", str(src_app), "--appdir", str(sym_apps)],
                env=_clean_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_inst.returncode, 0, "B-F10: Install through symlinked --appdir must be refused")
            self.assertFalse((real_apps / "FluxMarkdown.app").exists())

        # B-F11: record_retained_stage_audit_vendor decodes UTF-8 paths accurately (no mojibake!)
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf11-") as td:
            tmp = Path(td)
            uni_dir = tmp / "临时目录"
            uni_dir.mkdir()
            stage_dir = uni_dir / ".flux-install.abc"
            stage_dir.mkdir()
            txn_path = uni_dir / ".flux-install-txn.json"
            target_app = uni_dir / "FluxMarkdown.app"
            # Extract and run `record_retained_stage_audit_vendor` directly via bash
            m = re.search(r"(record_retained_stage_audit_vendor\(\)\s*\{.*?\n\})", src_text, re.S)
            self.assertIsNotNone(m)
            fn_src = m.group(1)
            r_aud = subprocess.run(
                [
                    "/bin/bash", "-c",
                    f"{fn_src}\nrecord_retained_stage_audit_vendor \"$1\" \"$2\" \"1:2\" \"$3\" \"committed\" \"2\" \"501\" \"tx1\" \"\" \"\"",
                    "_", str(txn_path), str(stage_dir), str(target_app),
                ],
                env=_clean_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_aud.returncode, 0, f"B-F11: audit writer failed: {r_aud.stderr}")
            aud_files = list(uni_dir.glob(".flux-retained-stage-*.json"))
            self.assertEqual(len(aud_files), 1)
            aud_obj = json.loads(aud_files[0].read_text(encoding="utf-8"))
            self.assertEqual(aud_obj["retained_stage_dir"], str(stage_dir), "B-F11: UTF-8 retained_stage_dir must round-trip cleanly")
            self.assertEqual(aud_obj["target_app"], str(target_app), "B-F11: UTF-8 target_app must round-trip cleanly")

        # B-F12: Interrupted uninstall (after rename & partway through removal) reconciles on retry,
        # and refuses/preserves a substituted occupant!
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf12-") as td:
            tmp = Path(td)
            apps = tmp / "Apps"
            apps.mkdir()
            installed = _make_signed_flux_app(apps / "FluxMarkdown.app")
            env_u = _clean_env(HOME=str(tmp))

            # Stop right after moving bundle to .flux-uninstall.XXXXXX/FluxMarkdown.app!
            r_kill = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps)],
                env={**env_u, "FLUX_TEST_KILL_AFTER_UNINSTALL_MOVE": "1"},
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_kill.returncode, 0)
            self.assertFalse(installed.exists())
            uninst_dirs = list(apps.glob(".flux-uninstall.*"))
            self.assertEqual(len(uninst_dirs), 1, "Interrupted uninstall should leave quarantined bundle")

            # Retry uninstall: MUST reconcile and clean up hidden .flux-uninstall.* before absent-target exit 0!
            r_retry = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps)],
                env=env_u, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_retry.returncode, 0, f"B-F12 retry failed: {r_retry.stderr}")
            self.assertEqual(list(apps.glob(".flux-uninstall.*")), [], "B-F12: Retry must clean up hidden uninstall bundle")

            # Partial removal failure -> retry cleans remaining partial tree!
            installed2 = _make_signed_flux_app(apps / "FluxMarkdown.app")
            r_part = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps)],
                env={**env_u, "FLUX_TEST_PARTIAL_UNINSTALL_REMOVE": "1"},
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_part.returncode, 0)
            self.assertEqual(len(list(apps.glob(".flux-uninstall.*"))), 1)
            r_part_retry = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps)],
                env=env_u, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_part_retry.returncode, 0, f"B-F12 partial retry failed: {r_part_retry.stderr}")
            self.assertEqual(list(apps.glob(".flux-uninstall.*")), [])

            # Substituted occupant inside .flux-uninstall.* -> retry MUST fail and preserve untouched!
            _make_signed_flux_app(apps / "FluxMarkdown.app")
            r_sub = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps)],
                env={**env_u, "FLUX_TEST_KILL_AFTER_UNINSTALL_MOVE": "1"},
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_sub.returncode, 0)
            q_dirs = list(apps.glob(".flux-uninstall.*"))
            self.assertEqual(len(q_dirs), 1)
            shutil.rmtree(q_dirs[0] / "FluxMarkdown.app")
            (q_dirs[0] / "FluxMarkdown.app").mkdir()
            (q_dirs[0] / "FluxMarkdown.app/keep.txt").write_text("substituted", encoding="utf-8")
            r_sub_retry = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps)],
                env=env_u, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_sub_retry.returncode, 0, "B-F12: Changed occupant inside uninstall dir must fail closed")
            self.assertTrue((q_dirs[0] / "FluxMarkdown.app/keep.txt").is_file())

    # ------------------------------------------------------------------
    # B-F13 (P2): collect-update-evidence.sh signal trap preserves exit 125 & unresolvedGroup=true
    # ------------------------------------------------------------------
    def test_bf13_collect_update_evidence_signal_trap_preserves_exit_125(self):
        src = (ROOT / "scripts/collect-update-evidence.sh").read_text(encoding="utf-8")
        m = re.search(r"(on_collector_signal\(\)\s*\{.*?\n\})", src, re.S)
        self.assertIsNotNone(m)
        fn_src = m.group(1)
        for sup_rc, exp_rc, expect_ug in ((143, 143, False), (125, 125, True)):
            with self.subTest(sup_rc=sup_rc):
                with tempfile.TemporaryDirectory(prefix="flux-r61-bf13-") as td:
                    out_dir = Path(td)
                    (out_dir / "checks.txt").write_text("", encoding="utf-8")
                    driver = (
                        f'output_dir="{out_dir}"\n'
                        f'COLLECTOR_HAD_ERROR=0\n'
                        f'ACTIVE_CAPTURE_LABEL="probe_x"\n'
                        f'ACTIVE_CAPTURE_LAUNCHING=0\n'
                        f'ACTIVE_CAPTURE_PID="999999"\n'
                        f'kill() {{ return 0; }}\n'
                        f'wait() {{ return {sup_rc}; }}\n'
                        f'{fn_src}\n'
                        f'on_collector_signal 15\n'
                    )
                    r = subprocess.run(["/bin/bash", "-c", driver], capture_output=True, text=True, timeout=10)
                    self.assertEqual(r.returncode, exp_rc)
                    checks = (out_dir / "checks.txt").read_text(encoding="utf-8")
                    if expect_ug:
                        self.assertIn("probe_x exit=125", checks)
                        self.assertIn("unresolvedGroup=true", checks)
                    else:
                        self.assertNotIn("unresolvedGroup=true", checks)

    # ------------------------------------------------------------------
    # B-F15 & B-F16 (P2): JS benchmark serialized stale-lock reclaim & preserved rbTmp on restore EIO
    # ------------------------------------------------------------------
    def test_bf15_bf16_js_bench_lock_reclaim_guard_and_rollback_preserves_prior_copy(self):
        bench_mjs = ROOT / "benchmark/js-bench/bench.mjs"
        # B-F15: Reclaim guard serializes stale-lock unlink + acquisition so second entrant cannot unlink live lock!
        js_b15 = r"""
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const { saveBenchmarkReportAtomic } = await import(pathToFileURL(process.argv[2]).href);
const dir = mkdtempSync(join(tmpdir(), 'flux-r61-bf15-'));
try {
  // Simulate virtual lock filesystem shared by A and B starting with dead PID lock inode 1.
  let nextIno = 10;
  const files = new Map();
  let lockPath = null;
  let guardPath = null;
  let bAcquiredLive = false;
  let aUnlinkedLive = false;
  const hooks = {
    lockDir: dir,
    lockTimeoutMs: 40,
    emptyLockGraceMs: 10,
    sleepMs: () => {},
    monotonicNow: (() => { let t = 0; return () => (t += 15); })(),
    killProcess: (pid) => {
      if (pid === 999999) { const e = new Error('ESRCH'); e.code = 'ESRCH'; throw e; }
      return true;
    },
    lockOpenSync: (p, flags) => {
      if (flags === 'wx' && files.has(p)) { const e = new Error('EEXIST'); e.code = 'EEXIST'; throw e; }
      const entry = { ino: nextIno++, dev: 1, buf: Buffer.alloc(0), mtimeMs: Date.now() };
      files.set(p, entry);
      if (p.endsWith('.guard')) guardPath = p;
      return entry;
    },
    lockWriteSync: (fd, buf, off, len) => {
      fd.buf = Buffer.concat([fd.buf, buf.subarray(off, off + len)]);
      return len;
    },
    lockFsyncSync: () => {},
    lockCloseSync: () => {},
    lockLstatSync: (p) => {
      if (!files.has(p)) { const e = new Error('ENOENT'); e.code = 'ENOENT'; throw e; }
      const entry = files.get(p);
      // When B checks the stale lock while A ALREADY holds the reclaim guard, B MUST NOT be able to open guard!
      return { dev: entry.dev, ino: entry.ino, mtimeMs: entry.mtimeMs };
    },
    lockReadFileSync: (p) => files.get(p).buf.toString('utf8'),
    lockLinkSync: (src, dst) => {
      lockPath = dst;
      if (!files.has(dst)) {
        // Seed dead PID 999999 on first sight of lockPath
        files.set(dst, { ino: 1, dev: 1, buf: Buffer.from('999999\n'), mtimeMs: 0 });
      }
      if (files.has(dst)) {
        // If dst already exists, EEXIST!
        const e = new Error('EEXIST'); e.code = 'EEXIST'; throw e;
      }
      files.set(dst, files.get(src));
    },
    lockUnlinkSync: (p) => {
      const cur = files.get(p);
      if (p === lockPath && cur && cur.ino !== 1 && cur.buf.toString('utf8').trim() === String(process.pid + 1)) {
        aUnlinkedLive = true;
      }
      files.delete(p);
    },
  };
  // Pre-seed dead lock AND an actively held reclaim guard owned by a live sibling (process.pid):
  // the second entrant MUST wait/time out without EVER unlinking the live lock!
  const activeLockHooks = {
    ...hooks,
    lockLinkSync: (src, dst) => {
      lockPath = dst;
      if (!files.has(dst)) {
        files.set(dst, { ino: 1, dev: 1, buf: Buffer.from('999999\n'), mtimeMs: 0 });
      }
      if (files.has(dst)) { const e = new Error('EEXIST'); e.code = 'EEXIST'; throw e; }
      files.set(dst, files.get(src));
    },
    lockOpenSync: (p, flags) => {
      if (p.endsWith('.guard') && !files.has(p)) {
        // Simulate competitor B already holding the reclaim guard right now!
        files.set(p, { ino: 2, dev: 1, buf: Buffer.from(`${process.pid}\n`), mtimeMs: Date.now() });
      }
      if (flags === 'wx' && files.has(p)) { const e = new Error('EEXIST'); e.code = 'EEXIST'; throw e; }
      const entry = { ino: nextIno++, dev: 1, buf: Buffer.alloc(0), mtimeMs: Date.now() };
      files.set(p, entry);
      return entry;
    },
  };
  assert.throws(
    () => saveBenchmarkReportAtomic(dir, 'js-bench', { ok: true }, activeLockHooks),
    /Timed out waiting for latest benchmark report lock/
  );
  assert.equal(aUnlinkedLive, false);
  // Dead lock inode 1 was NOT unlinked by the entrant that couldn't hold the reclaim guard!
  assert.equal(files.get(lockPath).ino, 1);

  // Now test B-F16: sync failure + non-EEXIST rollback link EIO MUST preserve rbTmp and record it!
  const latestPath = join(dir, 'js-bench-latest.json');
  const priorText = JSON.stringify({ prior: 'keep-me-js-bf16' }) + '\n';
  writeFileSync(latestPath, priorText, 'utf8');
  let syncCalls = 0;
  let caught = null;
  try {
    saveBenchmarkReportAtomic(dir, 'js-bench', { next: 'attempt' }, {
      lockDir: dir,
      fsyncDirSync: () => {
        syncCalls += 1;
        if (syncCalls === 2) { const e = new Error('dir sync EIO'); e.code = 'EIO'; throw e; }
      },
      linkSync: (src, dst) => {
        if (dst === latestPath) { const e = new Error('restore link EIO'); e.code = 'EIO'; throw e; }
        return (await import('node:fs')).linkSync(src, dst);
      },
    });
  } catch (err) {
    caught = err;
  }
  assert.ok(caught, 'Expected rollback failure');
  assert.ok(caught.preservedPriorBackupPath, 'B-F16: preservedPriorBackupPath must be reported');
  assert.ok(caught.unresolvedRollbackArtifact, 'B-F16: unresolvedRollbackArtifact must be written');
  const fs = await import('node:fs');
  assert.equal(fs.readFileSync(caught.preservedPriorBackupPath, 'utf8'), priorText);
  const art = JSON.parse(fs.readFileSync(caught.unresolvedRollbackArtifact, 'utf8'));
  assert.equal(art.preservedPriorBackupPath, caught.preservedPriorBackupPath);
  assert.equal(art.preservedPriorBackupIdentity.size, Buffer.byteLength(priorText));
} finally {
  rmSync(dir, { recursive: true, force: true });
}
"""
        # Avoid `await import` inside sync linkSync callback: import linkSync, readFileSync at top!
        js_b15 = js_b15.replace(
            "import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';",
            "import { linkSync as realLinkSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';",
        ).replace(
            "return (await import('node:fs')).linkSync(src, dst);",
            "return realLinkSync(src, dst);",
        ).replace(
            "const fs = await import('node:fs');\n  assert.equal(fs.readFileSync(caught.preservedPriorBackupPath, 'utf8'), priorText);\n  const art = JSON.parse(fs.readFileSync(caught.unresolvedRollbackArtifact, 'utf8'));",
            "assert.equal(readFileSync(caught.preservedPriorBackupPath, 'utf8'), priorText);\n  const art = JSON.parse(readFileSync(caught.unresolvedRollbackArtifact, 'utf8'));",
        )
        r_js = subprocess.run(
            ["node", "--input-type=module", "-e", js_b15, "test-runner", str(bench_mjs)],
            env=_clean_env(), capture_output=True, text=True, timeout=20,
        )
        self.assertEqual(r_js.returncode, 0, f"B-F15/B-F16 JS check failed:\n{r_js.stdout}\n{r_js.stderr}")

    # ------------------------------------------------------------------
    # B-F18 (P2): verify-release-entitlements.sh rejects integer CFBundleVersion in ANY of 3 bundles
    # ------------------------------------------------------------------
    def test_bf18_verify_release_entitlements_rejects_non_string_bundle_version(self):
        src = (ROOT / "scripts/verify-release-entitlements.sh").read_text(encoding="utf-8")
        # Extract the nested plist validation Python block
        m = re.search(r"<<'PY'\n(.*?)\nPY", src, re.S)
        self.assertIsNotNone(m)
        py_block = m.group(1)

        def make_bundle_tree(base: Path, bad_target: str | None) -> tuple[Path, Path, Path]:
            app = base / "FluxMarkdown.app"
            appex = app / "Contents/PlugIns/MarkdownPreview.appex"
            xpc = appex / "Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
            specs = [
                ("app", app, "com.xykong.Markdown", "FluxMarkdown"),
                ("appex", appex, "com.xykong.Markdown.QuickLook", "MarkdownPreview"),
                ("xpc", xpc, "com.xykong.Markdown.SearchLauncher", "FluxMarkdownSearchLauncher"),
            ]
            for tag, bpath, bid, exe_name in specs:
                (bpath / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
                (bpath / "Contents/MacOS" / exe_name).write_bytes(b"#!/bin/sh\n")
                pl = {
                    "CFBundleIdentifier": bid,
                    "CFBundleExecutable": exe_name,
                    "CFBundleShortVersionString": "1.66.973",
                    "CFBundleVersion": 973 if bad_target == tag else "973",
                }
                if tag == "app":
                    pl["SUFeedURL"] = "https://example.com/appcast.xml"
                    pl["SUPublicEDKey"] = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
                with open(bpath / "Contents/Info.plist", "wb") as fh:
                    plistlib.dump(pl, fh)
            return app, appex, xpc

        for bad_target in ("app", "appex", "xpc", None):
            with self.subTest(bad_target=bad_target):
                with tempfile.TemporaryDirectory(prefix="flux-r61-bf18-") as td:
                    base = Path(td)
                    app, appex, xpc = make_bundle_tree(base, bad_target)
                    src_plist = base / "src-Info.plist"
                    with open(src_plist, "wb") as fh:
                        plistlib.dump({}, fh)
                    r = subprocess.run(
                        [
                            sys.executable, "-B", "-c", py_block,
                            str(app), str(appex), str(xpc), "1.66.973",
                            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
                            "https://example.com/appcast.xml", str(src_plist), "1",
                        ],
                        env=_clean_env(), capture_output=True, text=True, timeout=15,
                    )
                    if bad_target is not None:
                        self.assertNotEqual(r.returncode, 0, f"B-F18: Integer CFBundleVersion in {bad_target} MUST be rejected")
                        self.assertIn("expected string", r.stderr)
                    else:
                        # Control passes all version/Sparkle checks cleanly (only fails if later check fails, which shouldn't here)
                        self.assertNotIn("invalid CFBundleVersion", r.stderr)

    # ------------------------------------------------------------------
    # B-F19 (P3): benchmark/run-all.sh resolves custom FLUX_QL_BENCH_RESULTS_DIR with spaces safely
    # ------------------------------------------------------------------
    def test_bf19_run_all_summary_uses_custom_ql_dir_with_spaces(self):
        src = (ROOT / "benchmark/run-all.sh").read_text(encoding="utf-8")
        m = re.search(r"(print_summary\(\)\s*\{.*?\n\})", src, re.S)
        self.assertIsNotNone(m)
        fn_src = m.group(1)
        with tempfile.TemporaryDirectory(prefix="flux-r61-bf19-") as td:
            tmp = Path(td)
            fake_bench = tmp / "bench"
            (fake_bench / "results").mkdir(parents=True)
            (fake_bench / "results/js-bench-latest.json").write_text("{}", encoding="utf-8")
            (fake_bench / "results/ql-bench-latest.json").write_text('{"stale":true}', encoding="utf-8")
            custom_ql = tmp / "custom ql results"
            custom_ql.mkdir()
            (custom_ql / "ql-bench-latest.json").write_text('{"fresh":true}', encoding="utf-8")

            driver = (
                f'SCRIPT_DIR="{fake_bench}"\n'
                f'FLUX_QL_BENCH_RESULTS_DIR="{custom_ql}"\n'
                f'{fn_src}\n'
                f'print_summary\n'
            )
            r = subprocess.run(["/bin/bash", "-c", driver], capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn(str(custom_ql / "ql-bench-latest.json"), r.stdout)
            self.assertNotIn(str(fake_bench / "results/ql-bench-latest.json"), r.stdout)

    # ------------------------------------------------------------------
    # B-F20, B-F21, B-F22 (P3): Docs accurately match manifest DMG, preview zoom logs, & Make stamp
    # ------------------------------------------------------------------
    def test_bf20_bf21_bf22_docs_accuracy_invariants(self):
        # B-F20 & T-F05: Manual Homebrew guide hashes versioned manifest DMG verified against
        # canonical public FluxMarkdown.dmg release asset URL (not FluxMarkdown-${VERSION}.dmg).
        hb_doc = (ROOT / "docs/release/HOMEBREW_SUBMISSION.md").read_text(encoding="utf-8")
        self.assertIn("release-manifest-v${VERSION}.json", hb_doc)
        self.assertIn("/releases/download/v${VERSION}/FluxMarkdown.dmg", hb_doc)
        self.assertNotIn("FluxMarkdown-${VERSION}.dmg", hb_doc)
        self.assertNotIn("SHA256=$(shasum -a 256 build/artifacts/FluxMarkdown.dmg", hb_doc)

        # B-F21 & T-F34: ZOOM.md AND TESTING.md expected messages exist literally in PreviewViewController.swift!
        zoom_doc = (ROOT / "docs/features/ZOOM.md").read_text(encoding="utf-8")
        testing_doc = (ROOT / "docs/testing/TESTING.md").read_text(encoding="utf-8")
        pvc_src = (ROOT / "Sources/MarkdownPreview/PreviewViewController.swift").read_text(encoding="utf-8")
        self.assertNotIn("performKeyEquivalent called", zoom_doc)
        self.assertNotIn("`handleKeyDownEvent`", zoom_doc)
        self.assertNotIn("`handleKeyDownEvent`", testing_doc)
        for msg in ("Zoom In triggered", "Zoom Out triggered", "Reset Zoom triggered", "performKeyEquivalent handled the event"):
            self.assertIn(msg, zoom_doc)
            self.assertIn(msg, testing_doc)
            self.assertIn(msg, pvc_src)

        # B-F22: BUILD_COMPATIBILITY.md and DEVELOPMENT.md document .dependencies-installed stamp!
        bc_doc = (ROOT / "docs/dev/BUILD_COMPATIBILITY.md").read_text(encoding="utf-8")
        dev_doc = (ROOT / "docs/dev/DEVELOPMENT.md").read_text(encoding="utf-8")
        self.assertIn("web-renderer/node_modules/.dependencies-installed", bc_doc)
        self.assertIn("web-renderer/node_modules/.dependencies-installed", dev_doc)


if __name__ == "__main__":
    unittest.main()
