#!/usr/bin/env python3
"""Behavioral regression tests for Round 57 post-placement parent-directory fsync durability (71cd1dbc)."""

from __future__ import annotations

import ast
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def run_cmd(cmd, *, cwd=ROOT, env=None, timeout=60):
    merged = os.environ.copy()
    merged["PYTHONDONTWRITEBYTECODE"] = "1"
    if env:
        merged.update(env)
    return subprocess.run(cmd, cwd=str(cwd), env=merged, capture_output=True, text=True, timeout=timeout)


def load_write_appcast_module():
    spec = importlib.util.spec_from_file_location("write_appcast_r57", ROOT / "scripts" / "write-appcast-item.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Round57ScriptsHardeningTests(unittest.TestCase):
    # F-01a (P1): write-appcast-item.py fsyncs parent directory strictly AFTER final placement across all branches
    def test_f01_appcast_and_digest_publishers_fsync_parent_dir_after_final_placement(self):
        mod = load_write_appcast_module()

        with tempfile.TemporaryDirectory(prefix="r57-f01-appcast-") as td:
            root = Path(td)
            appcast = root / "appcast.xml"
            prior_xml = b"<rss><channel><title>old</title></channel></rss>\n"
            new_xml = "<rss><channel><title>new</title></channel></rss>\n"
            appcast.write_bytes(prior_xml)

            events = []
            orig_fsync_dir = mod._fsync_dir
            orig_link = mod.os.link

            def spy_fsync_dir(dir_path):
                live_now = appcast.read_bytes() if appcast.exists() else None
                events.append(("fsync_dir", str(dir_path), live_now))
                return orig_fsync_dir(dir_path)

            def spy_link(src, dst):
                events.append(("link", Path(dst).name))
                return orig_link(src, dst)

            from unittest import mock as _mock
            mod._fsync_dir = spy_fsync_dir
            mod.os.link = spy_link
            try:
                # 1. Darwin RENAME_SWAP appcast publication: MUST fsync parent dir AFTER new bytes are live!
                events.clear()
                env_no_disable = {k: v for k, v in os.environ.items() if k != "FLUX_TEST_DISABLE_RENAME_SWAP"}
                with _mock.patch.dict(os.environ, env_no_disable, clear=True):
                    mod._atomic_publish_checked_appcast(appcast, new_xml, prior_xml)
                dir_syncs = [e for e in events if e[0] == "fsync_dir"]
                self.assertEqual(len(dir_syncs), 1, f"Expected 1 post-swap dir fsync, got {events}")
                self.assertEqual(dir_syncs[-1][2], new_xml.encode("utf-8"), "Dir fsync must occur AFTER new appcast is live")

                # 2. Non-Darwin fallback appcast publication: MUST fsync after recovery rename AND strictly AFTER final os.link!
                events.clear()
                prior2 = appcast.read_bytes()
                new_xml_2 = "<rss><channel><title>fallback</title></channel></rss>\n"
                with _mock.patch.dict(os.environ, {"FLUX_TEST_DISABLE_RENAME_SWAP": "1"}, clear=False):
                    mod._atomic_publish_checked_appcast(appcast, new_xml_2, prior2)
                dir_syncs = [e for e in events if e[0] == "fsync_dir"]
                self.assertEqual(len(dir_syncs), 2, f"Expected 2 dir fsyncs (displace + final link), got {events}")
                self.assertIsNone(dir_syncs[0][2], "First dir fsync follows displacement rename")
                self.assertEqual(dir_syncs[1][2], new_xml_2.encode("utf-8"), "Second dir fsync MUST follow final os.link with new bytes live!")
            finally:
                mod._fsync_dir = orig_fsync_dir
                mod.os.link = orig_link

            # 3. Digest receipt publication across ALL THREE branches: new (absent), Darwin RENAME_SWAP, and fallback!
            receipt = root / "appcast.sha256"
            sha1 = hashlib.sha256(b"one").hexdigest()
            sha2 = hashlib.sha256(b"two").hexdigest()
            sha3 = hashlib.sha256(b"three").hexdigest()
            receipt_events = []

            def spy_receipt_fsync_dir(dir_path):
                live_now = receipt.read_bytes() if receipt.exists() else None
                receipt_events.append(("fsync_dir", str(dir_path), live_now))
                return orig_fsync_dir(dir_path)

            mod._fsync_dir = spy_receipt_fsync_dir
            try:
                # 3a. Absent receipt -> os.link followed by post-placement dir fsync!
                receipt_events.clear()
                env_no_disable = {k: v for k, v in os.environ.items() if k != "FLUX_TEST_DISABLE_RENAME_SWAP"}
                with _mock.patch.dict(os.environ, env_no_disable, clear=True):
                    mod._atomic_publish_checked_digest(receipt, sha1, {"existed": False, "dev_ino": None, "bytes": b""})
                self.assertEqual(len(receipt_events), 1)
                self.assertEqual(receipt_events[-1][2], (sha1 + "\n").encode("utf-8"))

                # 3b. Existing receipt (Darwin RENAME_SWAP) -> post-swap dir fsync with sha2 live!
                receipt_events.clear()
                st1 = os.lstat(receipt)
                with _mock.patch.dict(os.environ, env_no_disable, clear=True):
                    mod._atomic_publish_checked_digest(
                        receipt,
                        sha2,
                        {"existed": True, "dev_ino": (st1.st_dev, st1.st_ino), "bytes": (sha1 + "\n").encode("utf-8")},
                    )
                self.assertEqual(len(receipt_events), 1)
                self.assertEqual(receipt_events[-1][2], (sha2 + "\n").encode("utf-8"))

                # 3c. Existing receipt (fallback) -> post-link dir fsync with sha3 live!
                receipt_events.clear()
                st2 = os.lstat(receipt)
                with _mock.patch.dict(os.environ, {"FLUX_TEST_DISABLE_RENAME_SWAP": "1"}, clear=False):
                    mod._atomic_publish_checked_digest(
                        receipt,
                        sha3,
                        {"existed": True, "dev_ino": (st2.st_dev, st2.st_ino), "bytes": (sha2 + "\n").encode("utf-8")},
                    )
                self.assertGreaterEqual(len(receipt_events), 3)
                self.assertEqual(receipt_events[-1][2], (sha3 + "\n").encode("utf-8"), "Final dir fsync must happen AFTER fallback receipt os.link")

                # 3d. Fallback post-link dir fsync failure retains recovery mapping and raises!
                st3 = os.lstat(receipt)
                sha4 = hashlib.sha256(b"four").hexdigest()
                call_num = [0]

                def fail_final_fsync(dir_path):
                    call_num[0] += 1
                    if call_num[0] == 3:
                        raise OSError("injected post-link receipt dir fsync failure")
                    return orig_fsync_dir(dir_path)

                mod._fsync_dir = fail_final_fsync
                with _mock.patch.dict(os.environ, {"FLUX_TEST_DISABLE_RENAME_SWAP": "1"}, clear=False):
                    with self.assertRaises(OSError):
                        mod._atomic_publish_checked_digest(
                            receipt,
                            sha4,
                            {"existed": True, "dev_ino": (st3.st_dev, st3.st_ino), "bytes": (sha3 + "\n").encode("utf-8")},
                        )
                self.assertTrue(mod._receipt_recovery_path(receipt).is_file(), "Recovery mapping must remain intact when final dir fsync fails")
            finally:
                mod._fsync_dir = orig_fsync_dir

    # F-01b (P1): create_dmg.sh _publish_checked_dmg_receipt and final _rename_excl DMG placement fsync parent dir
    def test_f01_create_dmg_receipt_and_final_placement_fsync_parent_dir(self):
        dmg_src = (ROOT / "scripts" / "create_dmg.sh").read_text(encoding="utf-8")
        r_syntax = run_cmd(["bash", "-n", str(ROOT / "scripts" / "create_dmg.sh")])
        self.assertEqual(r_syntax.returncode, 0, msg=r_syntax.stderr)

        # Extract _rename_swap, _rename_excl, _fsync_dir, and _publish_checked_dmg_receipt and exercise BOTH branches!
        m_rename = re.search(r"(_libc = ctypes\.CDLL.*?def _rename_excl\(.*?\n)(?=\ndef _file_sha256)", dmg_src, re.S)
        m_pub = re.search(r"(def _fsync_dir\(.*?\ndef _publish_checked_dmg_receipt\(.*?\n)(?=def _write_pub_intent_atomic)", dmg_src, re.S)
        self.assertIsNotNone(m_rename, "Could not locate _rename_excl/_rename_swap in create_dmg.sh")
        self.assertIsNotNone(m_pub, "Could not locate _fsync_dir/_publish_checked_dmg_receipt in create_dmg.sh")

        with tempfile.TemporaryDirectory(prefix="r57-f01-dmg-") as td:
            root = Path(td)
            ns = {"ctypes": __import__("ctypes"), "os": os, "Path": Path}
            exec(m_rename.group(1) + "\n" + m_pub.group(1), ns)

            synced_live_bytes = []
            orig_fsync_dir = ns["_fsync_dir"]
            target_dp = root / "dmg.verified.json"

            def spy_fsync(dir_path):
                synced_live_bytes.append(target_dp.read_bytes() if target_dp.exists() else None)
                return orig_fsync_dir(dir_path)

            ns["_fsync_dir"] = spy_fsync

            # 1. Absent receipt (_rename_excl) -> MUST call _fsync_dir AFTER receipt is live!
            tmp1 = root / ".rcpt1.tmp"
            p1 = b'{"sha256":"aaa"}\n'
            tmp1.write_bytes(p1)
            ns["_publish_checked_dmg_receipt"](str(tmp1), target_dp, None, p1)
            self.assertEqual(synced_live_bytes, [p1])

            # 2. Pre-existing receipt (_rename_swap) -> MUST call _fsync_dir AFTER new receipt is live!
            synced_live_bytes.clear()
            st1 = os.lstat(target_dp)
            tmp2 = root / ".rcpt2.tmp"
            p2 = b'{"sha256":"bbb"}\n'
            tmp2.write_bytes(p2)
            ns["_publish_checked_dmg_receipt"](str(tmp2), target_dp, (st1.st_dev, st1.st_ino, p1), p2)
            self.assertEqual(synced_live_bytes, [p2])

        # 3. Verify final DMG _rename_excl(src, dst) branch (now unified for both receipt-bound and
        #    standalone runs under R60 B-F01) AND BOTH rollback _rename_excl(prev_backup, dst) branches call _fsync_dir!
        self.assertRegex(
            dmg_src,
            r"(?s)if not _rename_excl\(src, dst\):.*?dmg_replaced = True\s+_fsync_dir\(dst_p\.parent\)",
            msg="create_dmg.sh _rename_excl(src, dst) placement branch must call _fsync_dir(dst_p.parent)",
        )
        rollback_matches = re.findall(
            r"(?s)if not _rename_excl\(prev_backup, dst\):[^\n]*\n\s+raise OSError\([^\n]+\)\n\s+_fsync_dir\(dst_p\.parent\)",
            dmg_src,
        )
        self.assertGreaterEqual(
            len(rollback_matches),
            2,
            msg="create_dmg.sh rollback _rename_excl(prev_backup, dst) branches must call _fsync_dir(dst_p.parent)",
        )
        self.assertNotIn("assert prev_backup is not None", dmg_src)
        self.assertNotIn("assert isinstance(old_prev, str)", dmg_src)

    # F-01c (P1): create_macports_tarball.sh, release.sh, build-release-remotely.sh, update-homebrew-cask.sh,
    # generate_large_md.sh, and install.sh post-placement directory fsyncs
    def test_f01_macports_and_release_publishers_fsync_parent_dir_after_swaps_and_links(self):
        for rel in (
            "scripts/create_macports_tarball.sh",
            "scripts/release.sh",
            "scripts/build-release-remotely.sh",
            "scripts/update-homebrew-cask.sh",
            "scripts/generate_large_md.sh",
            "scripts/install.sh",
        ):
            r = run_cmd(["bash", "-n", str(ROOT / rel)])
            self.assertEqual(r.returncode, 0, msg=f"bash -n failed for {rel}: {r.stderr}")

        mp_src = (ROOT / "scripts" / "create_macports_tarball.sh").read_text(encoding="utf-8")
        # Portfile swap -> _fsync_dir(portfile.parent)
        self.assertIn("_fsync_dir(portfile.parent)", mp_src)
        # Tarball absent (_rename_excl), existing (_rename_swap), rollback & pending rollback -> _fsync_dir(final_tarball.parent)
        self.assertGreaterEqual(mp_src.count("_fsync_dir(final_tarball.parent)"), 7)
        # Digest absent (_rename_excl) & existing (_rename_swap) & rollbacks -> _fsync_dir(dp.parent)
        self.assertGreaterEqual(mp_src.count("_fsync_dir(dp.parent)"), 4)

        rel_src = (ROOT / "scripts" / "release.sh").read_text(encoding="utf-8")
        self.assertIn("_fsync_dir_ps(ver_p.parent)", rel_src)
        self.assertIn("_fsync_dir_ps(cl_p.parent)", rel_src)
        self.assertIn("_fsync_dir(ver_path.parent)", rel_src)
        self.assertIn("_fsync_dir(cl_path.parent)", rel_src)
        self.assertIn("_fsync_dir_rb(tar_path.parent)", rel_src)
        self.assertIn("_fsync_cl_dir(cl_path.parent)", rel_src)
        self.assertIn("_mp_fsync_dir(tarball_path.parent)", rel_src)

        rem_src = (ROOT / "scripts" / "build-release-remotely.sh").read_text(encoding="utf-8")
        self.assertGreaterEqual(rem_src.count("_fsync_dir(output_dir.parent)"), 6)
        self.assertNotIn("assert q_disp_dir is not None", rem_src)

        hb_src = (ROOT / "scripts" / "update-homebrew-cask.sh").read_text(encoding="utf-8")
        self.assertIn("_fsync_dir_path(official_path.parent)", hb_src)
        self.assertIn("_fsync_dir_path(tap_path.parent)", hb_src)
        self.assertIn("os.fsync(_dfd_pend)", hb_src)

        gen_src = (ROOT / "scripts" / "generate_large_md.sh").read_text(encoding="utf-8")
        self.assertIn("os.fsync(fh.fileno())", gen_src)
        self.assertIn("os.fsync(_dfd_gen)", gen_src)

        inst_src = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
        self.assertIn("os.path.dirname(target)", inst_src)
        self.assertIn("os.fsync(_tfd)", inst_src)

        # Verify write-appcast-item.py parses cleanly under Python 3.9+ AST
        ast.parse((ROOT / "scripts" / "write-appcast-item.py").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
