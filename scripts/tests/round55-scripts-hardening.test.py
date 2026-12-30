#!/usr/bin/env python3
"""Regression tests for Round 55 build, scripts durability, QuickLook strip closure, and test cleanup."""

import ast
import errno
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402

_QL_ISO_DIR = ql_test_isolation.create_suite_ql_isolation_dir("r55-iso-")


def _clean_env(extra=None):
    env = dict(os.environ)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env = ql_test_isolation.apply_ql_test_isolation(env, _QL_ISO_DIR, overrides=extra)
    return env


def run_cmd(args, *, cwd=None, env=None, timeout=60):
    return subprocess.run(
        args,
        cwd=str(cwd or ROOT),
        env=_clean_env(env),
        text=True,
        capture_output=True,
        timeout=timeout,
    )


def _load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Could not load module spec for {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Round55ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P2): verify-release-correction.py fsyncs parent dir and fails closed
    # ------------------------------------------------------------------
    def test_r55_f01_verify_release_correction_fsyncs_parent_dir_and_has_no_asserts(self):
        vrc_path = ROOT / "scripts" / "verify-release-correction.py"
        tree = ast.parse(vrc_path.read_text(encoding="utf-8"), filename=str(vrc_path))
        assert_nodes = [n for n in ast.walk(tree) if isinstance(n, ast.Assert)]
        self.assertEqual(assert_nodes, [], "verify-release-correction.py must not contain assert statements")

        vrc_mod = _load_module(vrc_path, "r55_vrc")
        real_fsync = os.fsync
        with tempfile.TemporaryDirectory(prefix="r55-f01-") as td:
            root = Path(td)
            synced = []

            def spy(fd):
                synced.append("dir" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")
                return real_fsync(fd)

            os.fsync = spy
            try:
                vrc_mod._atomic_write_text(root / "payload.json", '{"ok":true}\n')
            finally:
                os.fsync = real_fsync
            self.assertEqual(synced, ["file", "dir"])

            def fail_dir(fd):
                if stat.S_ISDIR(os.fstat(fd).st_mode):
                    raise OSError(errno.EIO, "simulated dir fsync failure")
                return real_fsync(fd)

            os.fsync = fail_dir
            try:
                with self.assertRaises(OSError):
                    vrc_mod._atomic_write_text(root / "fail.json", '{"fail":true}\n')
            finally:
                os.fsync = real_fsync

    # ------------------------------------------------------------------
    # F-02 (P2): QuickLook strip rejects symlinked/surviving host-only assets & enforces closure
    # ------------------------------------------------------------------
    def test_r55_f02_quicklook_strip_rejects_symlinks_and_survivors(self):
        proj_txt = (ROOT / "project.yml").read_text(encoding="utf-8")
        marker = "      - name: Strip Host-Only Typst WASM & Fonts from QuickLook Extension\n"
        start = proj_txt.index(marker)
        script_key = "        script: |\n"
        s_start = proj_txt.index(script_key, start) + len(script_key)
        lines = []
        for raw_line in proj_txt[s_start:].splitlines():
            if raw_line.startswith("          "):
                lines.append(raw_line[10:])
            elif raw_line == "":
                lines.append("")
            else:
                break
        strip_script = "\n".join(lines) + "\n"
        self.assertNotIn("/usr/bin/python3", strip_script)
        self.assertIn(".vite/manifest.json", strip_script)

        # 1. Symlinked host-only asset inside assets/ must fail the strip script!
        with tempfile.TemporaryDirectory(prefix="r55-f02-sym-") as td:
            root = Path(td)
            appex = root / "MarkdownPreview.appex"
            assets = appex / "Contents" / "Resources" / "WebRenderer" / "assets"
            assets.mkdir(parents=True)
            target_file = root / "real.js"
            target_file.write_text("console.log(1);\n", encoding="utf-8")
            (assets / "typst-native-sneaky.js").symlink_to(target_file)

            r = run_cmd(
                ["bash", "-c", strip_script],
                env={
                    "TARGET_BUILD_DIR": str(root),
                    "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MarkdownPreview.appex/Contents/Resources",
                    "WRAPPER_NAME": "MarkdownPreview.appex",
                    "SRCROOT": str(ROOT),
                },
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("Symlinked host-only", r.stderr)

        # 2. Directory named like a host-only font (survives `-type f -delete`) must fail postcondition!
        with tempfile.TemporaryDirectory(prefix="r55-f02-dir-") as td:
            root = Path(td)
            appex = root / "MarkdownPreview.appex"
            assets = appex / "Contents" / "Resources" / "WebRenderer" / "assets"
            (assets / "NewCM10-Regular.otf").mkdir(parents=True)

            r = run_cmd(
                ["bash", "-c", strip_script],
                env={
                    "TARGET_BUILD_DIR": str(root),
                    "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MarkdownPreview.appex/Contents/Resources",
                    "WRAPPER_NAME": "MarkdownPreview.appex",
                    "SRCROOT": str(ROOT),
                },
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("survived QuickLook strip", r.stderr)

        makefile_txt = (ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn("scripts/issue64/asset-closure.py --extension-bundle", makefile_txt)

    # ------------------------------------------------------------------
    # F-03 & F-04 (P2): git_index_sync & advance_branch_ref_checked fsync parent dirs and fail closed
    # ------------------------------------------------------------------
    def test_r55_f03_and_f04_git_index_and_branch_ref_sync_parent_dirs_and_fail_closed(self):
        gis = _load_module(ROOT / "scripts" / "git_index_sync.py", "r55_git_index_sync")
        real_fsync = os.fsync

        # 1. _record_displaced_index_cleanup fsyncs parent dir and fails closed (does not return None!)
        with tempfile.TemporaryDirectory(prefix="r55-f03-rec-") as td:
            root = Path(td)
            lock_p = root / "index.lock"
            synced = []

            def spy(fd):
                synced.append("dir" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")
                return real_fsync(fd)

            os.fsync = spy
            try:
                rec = gis._record_displaced_index_cleanup(lock_p, (1, 2), "test", None)
                self.assertTrue(rec.is_file())
            finally:
                os.fsync = real_fsync
            self.assertEqual(synced, ["file", "dir"])

            def fail_dir(fd):
                if stat.S_ISDIR(os.fstat(fd).st_mode):
                    raise OSError(errno.EIO, "dir fsync fail")
                return real_fsync(fd)

            os.fsync = fail_dir
            try:
                with self.assertRaises(OSError):
                    gis._record_displaced_index_cleanup(lock_p, (1, 2), "test-fail", None)
            finally:
                os.fsync = real_fsync

        # 2. _publish_owned_lock_over_index fails closed when index parent dir fsync fails
        with tempfile.TemporaryDirectory(prefix="r55-f03-pub-") as td:
            root = Path(td)
            idx_p = root / "index"
            idx_p.write_bytes(b"OLD-INDEX")
            lock_p = root / "index.lock"
            lock_fd = os.open(str(lock_p), os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
            st = os.fstat(lock_fd)
            lock_id = (st.st_dev, st.st_ino)
            os.fsync = fail_dir
            try:
                ok = gis._publish_owned_lock_over_index(lock_fd, lock_id, lock_p, idx_p, b"NEW-INDEX")
                self.assertFalse(ok, "F-03: Parent-dir fsync failure must return False")
            finally:
                os.fsync = real_fsync
                os.close(lock_fd)

        # 3. advance_branch_ref_checked fails closed when refs/heads parent dir fsync fails
        with tempfile.TemporaryDirectory(prefix="r55-f04-ref-") as td:
            repo = Path(td) / "repo"
            repo.mkdir()
            env_git = _clean_env({
                "GIT_AUTHOR_NAME": "Test",
                "GIT_AUTHOR_EMAIL": "t@example.com",
                "GIT_COMMITTER_NAME": "Test",
                "GIT_COMMITTER_EMAIL": "t@example.com",
            })
            subprocess.run(["git", "init", "-b", "master"], cwd=str(repo), env=env_git, check=True, capture_output=True)
            (repo / "a.txt").write_text("v1\n", encoding="utf-8")
            subprocess.run(["git", "add", "a.txt"], cwd=str(repo), env=env_git, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "c1"], cwd=str(repo), env=env_git, check=True, capture_output=True)
            old_oid = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=str(repo), env=env_git, text=True).strip()
            tree_oid = subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], cwd=str(repo), env=env_git, text=True).strip()
            new_oid = subprocess.check_output(
                ["git", "commit-tree", tree_oid, "-p", old_oid, "-m", "c2"],
                cwd=str(repo),
                env=env_git,
                text=True,
            ).strip()

            os.fsync = fail_dir
            try:
                with self.assertRaises(RuntimeError):
                    gis.advance_branch_ref_checked(str(repo), "refs/heads/master", new_oid, old_oid, "c2")
            finally:
                os.fsync = real_fsync

    # ------------------------------------------------------------------
    # F-05 (P1): Installer transaction & commit-state writers fsync parent dirs
    # ------------------------------------------------------------------
    def test_r55_f05_installers_fsync_parent_dirs_and_vendor_has_zero_python3(self):
        dev_src = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
        vendor_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")

        # Hard project invariant: vendor installer has ZERO literal python3 (case-insensitive) and ZERO POSIX::fsync!
        self.assertIsNone(re.search(r"python3", vendor_src, re.IGNORECASE))
        self.assertNotIn("POSIX::fsync", vendor_src)

        # Extract write_install_txn_verified + write_committed_txn_verified from install.sh and test dir fsync!
        s_idx = dev_src.index("write_install_txn_verified()")
        e_idx = dev_src.index("\nwrite_rollback_txn_verified()")
        dev_txn_fns = dev_src[s_idx:e_idx]

        with tempfile.TemporaryDirectory(prefix="r55-f05-dev-") as td:
            root = Path(td)
            txn = root / "install.txn.json"
            site_dir = root / "site"
            site_dir.mkdir()
            sync_log = root / "sync.log"
            (site_dir / "sitecustomize.py").write_text(
                "import errno, os, stat\n"
                "_real = os.fsync\n"
                "def _wrap(fd):\n"
                "    kind = 'dir' if stat.S_ISDIR(os.fstat(fd).st_mode) else 'file'\n"
                "    with open(os.environ['R55_SYNC_LOG'], 'a', encoding='utf-8') as f:\n"
                "        f.write(kind + '\\n')\n"
                "    if kind == 'dir' and os.environ.get('R55_FAIL_DIR') == '1':\n"
                "        raise OSError(errno.EIO, 'dir fsync fail')\n"
                "    return _real(fd)\n"
                "os.fsync = _wrap\n",
                encoding="utf-8",
            )
            driver = root / "dev-driver.sh"
            driver.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                f"TXN_FILE={json.dumps(str(txn))}\n"
                f"TARGET_APP={json.dumps(str(root / 'FluxMarkdown.app'))}\n"
                + dev_txn_fns
                + '\nif [ "$1" = "install" ]; then\n'
                + '  write_install_txn_verified absent "" "" "/tmp/stg" "1:1" "" "" "501" "/tmp/sd" "1:2" false false 0 "ep" "tx1"\n'
                + 'else\n'
                + '  write_committed_txn_verified absent "" "" "/tmp/stg" "1:1" "501" "/tmp/sd" "1:2" 0 "ep" "tx1"\n'
                + 'fi\n',
                encoding="utf-8",
            )
            # Normal install txn write syncs file + dir
            r_ok = run_cmd(["bash", str(driver), "install"], env={"PYTHONPATH": str(site_dir), "R55_SYNC_LOG": str(sync_log)})
            self.assertEqual(r_ok.returncode, 0, msg=r_ok.stdout + "\n" + r_ok.stderr)
            self.assertEqual(sync_log.read_text(encoding="utf-8").splitlines(), ["file", "dir"])

            # Dir sync failure fails write_install_txn_verified (pre-swap fail closed!)
            r_fail_inst = run_cmd(
                ["bash", str(driver), "install"],
                env={"PYTHONPATH": str(site_dir), "R55_SYNC_LOG": str(sync_log), "R55_FAIL_DIR": "1"},
            )
            self.assertNotEqual(r_fail_inst.returncode, 0)

            # Dir sync failure after replace in write_committed_txn_verified returns exit 3!
            r_fail_commit = run_cmd(
                ["bash", str(driver), "committed"],
                env={"PYTHONPATH": str(site_dir), "R55_SYNC_LOG": str(sync_log), "R55_FAIL_DIR": "1"},
            )
            self.assertEqual(r_fail_commit.returncode, 3, msg=r_fail_commit.stdout + "\n" + r_fail_commit.stderr)

        # Vendor installer: extract write_install_txn_verified + write_committed_txn_verified and verify execution + dir sync!
        vs_idx = vendor_src.index("write_install_txn_verified()")
        ve_idx = vendor_src.index("\nwrite_rollback_txn_verified()")
        vendor_txn_fns = vendor_src[vs_idx:ve_idx]
        self.assertGreaterEqual(vendor_txn_fns.count("defined($dfh->sync())"), 2)
        with tempfile.TemporaryDirectory(prefix="r55-f05-vendor-") as td:
            root = Path(td)
            vtxn = root / "vendor.txn.json"
            vdrv = root / "vendor-driver.sh"
            vdrv.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                f"txn_file={json.dumps(str(vtxn))}\n"
                f"target={json.dumps(str(root / 'FluxMarkdown.app'))}\n"
                + vendor_txn_fns
                + '\nwrite_install_txn_verified absent "" "" "/tmp/stg" "1:1" "" "" "501" "/tmp/sd" "1:2" false false 0 "ep" "tx1"\n'
                + 'write_committed_txn_verified absent "" "" "/tmp/stg" "1:1" "501" "/tmp/sd" "1:2" 0 "ep" "tx1"\n',
                encoding="utf-8",
            )
            r_v = run_cmd(["bash", str(vdrv)])
            self.assertEqual(r_v.returncode, 0, msg=r_v.stdout + "\n" + r_v.stderr)
            self.assertEqual(json.loads(vtxn.read_text(encoding="utf-8"))["phase"], "committed")

    # ------------------------------------------------------------------
    # F-06 (P2): update-homebrew-cask.sh fsyncs parent dirs on all atomic writers
    # ------------------------------------------------------------------
    def test_r55_f06_update_homebrew_cask_fsyncs_parent_dirs(self):
        hb_src = (ROOT / "scripts" / "update-homebrew-cask.sh").read_text(encoding="utf-8")
        # Every os.replace in update-homebrew-cask.sh must be paired with parent-dir fsync!
        self.assertGreaterEqual(hb_src.count("os.fsync("), 7)
        self.assertIn("_fsync_dir_path(p_dir)", hb_src)

        # Extract _fsync_dir + _atomic_write_json and verify file + dir fsync & fail-closed
        start = hb_src.index("def _fsync_dir(dir_path: Path) -> None:")
        end = hb_src.index("\ndef verify_all_targets():", start)
        code = "import json, os, tempfile\nfrom pathlib import Path\n" + hb_src[start:end]
        ns = {}
        exec(compile(code, "update-homebrew-cask.sh", "exec"), ns)

        real_fsync = os.fsync
        with tempfile.TemporaryDirectory(prefix="r55-f06-") as td:
            root = Path(td)
            synced = []

            def spy(fd):
                synced.append("dir" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")
                return real_fsync(fd)

            os.fsync = spy
            try:
                ns["_atomic_write_json"](root / "ckpt.json", {"ok": True})
            finally:
                os.fsync = real_fsync
            self.assertEqual(synced, ["file", "dir"])

            def fail_dir(fd):
                if stat.S_ISDIR(os.fstat(fd).st_mode):
                    raise OSError(errno.EIO, "dir fsync fail")
                return real_fsync(fd)

            os.fsync = fail_dir
            try:
                with self.assertRaises(OSError):
                    ns["_atomic_write_json"](root / "fail.json", {"fail": True})
            finally:
                os.fsync = real_fsync

    # ------------------------------------------------------------------
    # F-07 (P2): AuditEpic5Tests closes and unregisters its synthetic windows without retain cycles
    # ------------------------------------------------------------------
    def test_r55_f07_audit_epic5_closes_and_unregisters_windows_cleanly(self):
        src = (ROOT / "Tests" / "MarkdownTests" / "AuditEpic5Tests.swift").read_text(encoding="utf-8")
        fn_start = src.index("func testDocumentViewModeSelectionTracksPerWindowModeIndependently()")
        fn_end = src.index("func testSharedPreferenceStoreClearsCacheWhenFileDeleted()", fn_start)
        body = src[fn_start:fn_end]
        self.assertIn("winA.isReleasedWhenClosed = false", body)
        self.assertIn("winB.isReleasedWhenClosed = false", body)
        self.assertIn("selection.unregister(winA)", body)
        self.assertIn("selection.unregister(winB)", body)
        self.assertIn("winA.close()", body)
        self.assertIn("winB.close()", body)
        self.assertIn("[weak selection, weak winA]", body)
        self.assertIn("[weak selection, weak winB]", body)


if __name__ == "__main__":
    unittest.main()
