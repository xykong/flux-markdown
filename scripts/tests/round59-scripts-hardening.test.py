#!/usr/bin/env python3
"""Regression tests for Round 59 build, distribution, script, harness, benchmark, and doc fixes."""
from __future__ import annotations

import gc
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib

ROOT = Path(__file__).resolve().parents[2]
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir

_QL_ISO_DIR_R59 = create_suite_ql_isolation_dir("flux-r59-ql-")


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
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R59)
    env.update(extra)
    return env


def _make_valid_nonuniform_png(width: int = 80, height: int = 40) -> bytes:
    """Create a valid RGB PNG with two distinct colors so validateDiagramPNG accepts it."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type 0
        for x in range(width):
            if (x + y) % 2 == 0:
                raw.extend((20, 90, 200))
            else:
                raw.extend((240, 240, 245))

    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw)))
        + chunk(b"IEND", b"")
    )


class Round59ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-F01 (P0): MacPorts offline asset-closure works with frozen glyph inventory & no node_modules
    # ------------------------------------------------------------------
    def test_bf01_offline_macports_asset_closure_with_frozen_glyph_inventory(self):
        renderer_src = ROOT / "web-renderer"
        dist_src = renderer_src / "dist"
        node_dyn = renderer_src / "node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic"
        if not dist_src.is_dir() or not node_dyn.is_dir():
            self.skipTest("web-renderer/dist and node_modules required for offline asset-closure check")

        asset_closure = ROOT / "scripts/issue64/asset-closure.py"
        with tempfile.TemporaryDirectory(prefix="flux-r59-bf01-") as td:
            tmp = Path(td)
            offline_renderer = tmp / "web-renderer"
            offline_renderer.mkdir()
            shutil.copytree(dist_src, offline_renderer / "dist")
            shutil.copytree(renderer_src / "public", offline_renderer / "public")
            frozen_inv = offline_renderer / ".mathjax-dynamic-glyphs.json"

            # 1. Freeze inventory from real live node_modules.
            r_freeze = subprocess.run(
                [
                    sys.executable, "-B", str(asset_closure),
                    "--renderer-dir", str(renderer_src),
                    "--write-glyph-inventory", str(frozen_inv),
                    str(dist_src),
                ],
                env=_clean_env(), capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_freeze.returncode, 0, r_freeze.stdout + r_freeze.stderr)
            self.assertTrue(frozen_inv.is_file())

            # 2. Construct an extension bundle (stripping host-only Typst assets like project.yml does)
            #    and verify BOTH host dist AND --extension-bundle WITHOUT any node_modules!
            ext_root = tmp / "MarkdownPreview.appex/Contents/Resources/WebRenderer"
            shutil.copytree(dist_src, ext_root)
            ac_mod = _load_module("asset_closure_r59", asset_closure)
            for p in list(ext_root.rglob("*")):
                if p.is_file():
                    rel = p.relative_to(ext_root).as_posix()
                    if ac_mod.is_host_only_typst_asset(rel):
                        p.unlink()

            self.assertFalse((offline_renderer / "node_modules").exists())
            r_offline = subprocess.run(
                [
                    sys.executable, "-B", str(asset_closure),
                    "--renderer-dir", str(offline_renderer),
                    "--extension-bundle", str(tmp / "MarkdownPreview.appex"),
                    str(offline_renderer / "dist"),
                ],
                env=_clean_env(), capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_offline.returncode, 0, r_offline.stdout + r_offline.stderr)
            parsed = json.loads(r_offline.stdout)
            self.assertEqual(parsed["mode"], "host")
            self.assertEqual(parsed["extension"]["mode"], "extension")

            # 3. Refuses --write-glyph-inventory when live node_modules is absent!
            r_no_live = subprocess.run(
                [
                    sys.executable, "-B", str(asset_closure),
                    "--renderer-dir", str(offline_renderer),
                    "--write-glyph-inventory", str(tmp / "should-not-write.json"),
                    str(offline_renderer / "dist"),
                ],
                env=_clean_env(), capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_no_live.returncode, 0)

            # 4. Removing frozen inventory without node_modules still fails with original error!
            frozen_inv.unlink()
            r_missing = subprocess.run(
                [
                    sys.executable, "-B", str(asset_closure),
                    "--renderer-dir", str(offline_renderer),
                    str(offline_renderer / "dist"),
                ],
                env=_clean_env(), capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_missing.returncode, 0)
            self.assertIn("Missing upstream dynamic glyph directory", r_missing.stderr)

    # ------------------------------------------------------------------
    # B-F02 (P1) & B-F09 (P2): Uninstall staging failure & post-move mismatch preserve replacement
    # ------------------------------------------------------------------
    def test_bf02_bf09_uninstall_preserves_replacement_and_rejects_failed_mktemp(self):
        installer_path = ROOT / "scripts/install-flux-markdown.sh"
        src = installer_path.read_text(encoding="utf-8")
        # Hard invariants on install-flux-markdown.sh
        self.assertIsNone(re.search(r"python3", src, re.IGNORECASE), "install-flux-markdown.sh must contain ZERO python3 references")
        self.assertNotIn("POSIX::fsync", src, "install-flux-markdown.sh must contain ZERO POSIX::fsync references")
        self.assertEqual(subprocess.run(["/bin/bash", "-n", str(installer_path)], capture_output=True).returncode, 0)

        # B-F09: Probe perform_verified_uninstall with a failing mktemp -> MUST NOT pass /FluxMarkdown.app!
        with tempfile.TemporaryDirectory(prefix="flux-r59-bf09-") as td:
            tmp = Path(td)
            apps = tmp / "Applications"
            apps.mkdir()
            app = apps / "FluxMarkdown.app"
            (app / "Contents/MacOS").mkdir(parents=True)
            (app / "Contents/MacOS/FluxMarkdown").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (app / "Contents/MacOS/FluxMarkdown").chmod(0o755)
            (app / "Contents/Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                '<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>'
                '<key>CFBundleVersion</key><string>1</string>'
                '<key>CFBundleShortVersionString</key><string>1.0.0</string>'
                '</dict></plist>\n',
                encoding="utf-8",
            )
            fake_bin = tmp / "fakebin"
            fake_bin.mkdir()
            (fake_bin / "mktemp").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            (fake_bin / "mktemp").chmod(0o755)

            # Extract perform_verified_uninstall and run with stubbed lock/validation helpers and failing mktemp.
            fn_start = src.index("perform_verified_uninstall() {")
            fn_end = src.index('\nif [ "$uninstall_mode" = true ]; then', fn_start)
            fn_src = src[fn_start:fn_end]
            probe = tmp / "probe_bf09.sh"
            perl_log = tmp / "perl-calls.log"
            probe.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                f'app_dir={json.dumps(str(apps))}\n'
                f'target={json.dumps(str(app))}\n'
                f'placement_receipt_file={json.dumps(str(apps / ".flux-placement-receipt.json"))}\n'
                'acquire_lock() { return 0; }\n'
                'release_lock() { return 0; }\n'
                'reconcile_ql_user_pending_commit() { return 0; }\n'
                'reconcile_pending_quarantine_cleanup() { return 0; }\n'
                'reconcile_interrupted_install_txn() { return 0; }\n'
                'validate_flux_bundle_at_path() { return 0; }\n'
                'mktemp() { return 1; }\n'
                + fn_src.replace("/usr/bin/codesign", "/usr/bin/true").replace(
                    "/usr/bin/perl -e '", f'printf "%s\\n" "$@" >> {json.dumps(str(perl_log))}; /usr/bin/perl -e \''
                )
                + "\nrc=0\nperform_verified_uninstall || rc=$?\nexit $rc\n",
                encoding="utf-8",
            )
            r_bf09 = subprocess.run(["/bin/bash", str(probe)], env=_clean_env(), capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bf09.returncode, 0)
            self.assertIn("could not allocate uninstall staging directory", r_bf09.stderr)
            self.assertFalse(perl_log.exists(), "B-F09: Move helper MUST NOT be called when mktemp fails")
            self.assertTrue(app.is_dir(), "Target bundle must remain untouched")

            # B-F02: Simulate post-move identity mismatch (rc=4) moving replacement B with sentinel into qdir!
            b_sentinel = app / "Contents/Resources/sentinel-B.txt"
            b_sentinel.parent.mkdir(parents=True, exist_ok=True)
            b_sentinel.write_text("KEEP-REPLACEMENT-B", encoding="utf-8")
            probe2 = tmp / "probe_bf02.sh"
            patched_fn = fn_src.replace("/usr/bin/codesign", "/usr/bin/true").replace(
                'exit 4 unless @qst && !-l $dst_q && -d _ && "$qst[0]:$qst[1]" eq $expected_id;',
                'exit 4;',  # Force post-move mismatch AFTER rename moved B into $qdir/FluxMarkdown.app!
            )
            probe2.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                f'app_dir={json.dumps(str(apps))}\n'
                f'target={json.dumps(str(app))}\n'
                f'placement_receipt_file={json.dumps(str(apps / ".flux-placement-receipt.json"))}\n'
                'acquire_lock() { return 0; }\n'
                'release_lock() { return 0; }\n'
                'reconcile_ql_user_pending_commit() { return 0; }\n'
                'reconcile_pending_quarantine_cleanup() { return 0; }\n'
                'reconcile_interrupted_install_txn() { return 0; }\n'
                'validate_flux_bundle_at_path() { return 0; }\n'
                + patched_fn
                + "\nrc=0\nperform_verified_uninstall || rc=$?\nexit $rc\n",
                encoding="utf-8",
            )
            r_bf02 = subprocess.run(["/bin/bash", str(probe2)], env=_clean_env(), capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bf02.returncode, 0)
            self.assertTrue(b_sentinel.is_file(), f"B-F02: Replacement B sentinel MUST survive rc=4 restore! stderr={r_bf02.stderr}")
            self.assertEqual(b_sentinel.read_text(encoding="utf-8"), "KEEP-REPLACEMENT-B")
            self.assertIn("restored moved item untouched", r_bf02.stderr)

    # ------------------------------------------------------------------
    # B-F03 (P1): Kill at FLUX_TEST_KILL_AFTER_INSTALL_TXN -> uninstall -> reinstall succeeds
    # ------------------------------------------------------------------
    def test_bf03_kill_after_install_txn_then_uninstall_then_reinstall_succeeds(self):
        tvi_mod = _load_module("tvi_bf03", ROOT / "Tests/scripts/test-vendor-installer.py")
        inst = tvi_mod.InstallerTests("test_success_and_reinstall_preserve_editor_and_other_files")
        self.addCleanup(inst.doCleanups)
        inst.setUp()

        src_a = inst.app(inst.base / "src-a", "A")
        r_a = inst.invoke(src_a, receipt_name="rcpt-a")
        self.assertEqual(r_a.returncode, 0, r_a.stdout + r_a.stderr)

        # Upgrade over A interrupted right after persisting the install transaction journal!
        src_b = inst.app(inst.base / "src-b", "B")
        r_kill = inst.invoke(src_b, receipt_name="rcpt-b", extra_env={"FLUX_TEST_KILL_AFTER_INSTALL_TXN": "1"})
        self.assertNotEqual(r_kill.returncode, 0)
        self.assertTrue((inst.apps / ".flux-install.txn.json").exists(), "Kill point must leave pending install txn")

        # Uninstall MUST reconcile the pending txn cleanly before removing A!
        uninst_env = inst.child_env(
            FLUX_DEFAULTS_BIN=str(inst.defaults_shim),
            FLUX_LSREGISTER_BIN=str(inst.noop_shim),
            FLUX_PLUGINKIT_BIN=str(inst.noop_shim),
        )
        r_uninst = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--uninstall", "--appdir", str(inst.apps)],
            env=uninst_env, capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(r_uninst.returncode, 0, r_uninst.stdout + r_uninst.stderr)
        self.assertFalse((inst.apps / "FluxMarkdown.app").exists())
        self.assertFalse((inst.apps / ".flux-install.txn.json").exists())

        # Reinstalling B afterward MUST succeed cleanly (no stranded journal)!
        r_reinstall = inst.invoke(src_b, receipt_name="rcpt-b2")
        self.assertEqual(r_reinstall.returncode, 0, r_reinstall.stdout + r_reinstall.stderr)
        self.assertEqual((inst.apps / "FluxMarkdown.app/Contents/Resources/marker").read_text(encoding="utf-8"), "B")

    # ------------------------------------------------------------------
    # B-F04 (P1): write-appcast-item.py fallback first post-rename _fsync_dir error restores live appcast
    # ------------------------------------------------------------------
    def test_bf04_write_appcast_fallback_first_dir_sync_error_restores_live_appcast(self):
        mod = _load_module("write_appcast_r59", ROOT / "scripts/write-appcast-item.py")
        with tempfile.TemporaryDirectory(prefix="flux-r59-bf04-") as td:
            tmp = Path(td)
            appcast = tmp / "appcast.xml"
            prior_bytes = b"<rss><channel><title>prior</title></channel></rss>\n"
            appcast.write_bytes(prior_bytes)

            orig_fsync = mod._fsync_dir
            prev_disable = os.environ.get("FLUX_TEST_DISABLE_RENAME_SWAP")
            calls = [0]

            def fail_first_sync(d: Path) -> None:
                calls[0] += 1
                if calls[0] == 1:
                    raise OSError(5, "injected first post-rename dir sync failure")
                orig_fsync(d)

            os.environ["FLUX_TEST_DISABLE_RENAME_SWAP"] = "1"
            mod._fsync_dir = fail_first_sync
            try:
                with self.assertRaises(OSError):
                    mod._atomic_publish_checked_appcast(
                        appcast, "<rss><channel><title>new</title></channel></rss>\n", prior_bytes
                    )
            finally:
                mod._fsync_dir = orig_fsync
                if prev_disable is None:
                    os.environ.pop("FLUX_TEST_DISABLE_RENAME_SWAP", None)
                else:
                    os.environ["FLUX_TEST_DISABLE_RENAME_SWAP"] = prev_disable

            self.assertTrue(appcast.is_file(), "B-F04: Live appcast.xml MUST be restored after post-rename _fsync_dir failure")
            self.assertEqual(appcast.read_bytes(), prior_bytes)

    # ------------------------------------------------------------------
    # B-F05 (P1): create_dmg.sh preserves backup DMG and intent on receipt parent-dir sync failure
    # ------------------------------------------------------------------
    def test_bf05_create_dmg_keeps_backup_and_intent_when_receipt_dir_sync_fails(self):
        import hashlib
        dmg_src = (ROOT / "scripts/create_dmg.sh").read_text(encoding="utf-8")
        m = re.search(
            r'python3 - "\$TMP_DMG" "\$DMG_OUTPUT" "\$STAGED_DMG_SNAPSHOT" "\$DMG_DIGEST_OUT" <<\'PY_PUB_DMG\'\n(.*?)\nPY_PUB_DMG\n',
            dmg_src, re.DOTALL,
        )
        self.assertIsNotNone(m)
        pub_code = m.group(1)

        def snap_for(p: Path) -> str:
            st = os.lstat(p)
            return json.dumps({
                "dev": st.st_dev,
                "ino": st.st_ino,
                "size": st.st_size,
                "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
            })

        for had_existing_receipt in (False, True):
            with self.subTest(had_existing_receipt=had_existing_receipt):
                with tempfile.TemporaryDirectory(prefix="flux-r59-bf05-") as td:
                    tmp = Path(td)
                    staged = tmp / "staged.dmg"
                    dst = tmp / "out/FluxMarkdown-1.0.2.dmg"
                    dst.parent.mkdir()
                    receipt = tmp / "receipt/dmg.json"
                    receipt.parent.mkdir()
                    staged.write_bytes(b"NEW-DMG-BYTES-12345")
                    dst.write_bytes(b"OLD-DMG-BYTES-99999")
                    if had_existing_receipt:
                        old_bytes = b"OLD-DMG-BYTES-99999"
                        receipt.write_text(
                            json.dumps({
                                "dmg_path": str(dst),
                                "sha256": hashlib.sha256(old_bytes).hexdigest(),
                                "size": len(old_bytes),
                            }, sort_keys=True) + "\n",
                            encoding="utf-8",
                        )

                    site = tmp / "site"
                    site.mkdir()
                    (site / "sitecustomize.py").write_text(
                        "import errno, os, stat\n"
                        "_real_fsync = os.fsync\n"
                        "target_dir = os.path.realpath(os.environ['BF05_RECEIPT_DIR'])\n"
                        "def _wrapped_fsync(fd):\n"
                        "    if os.environ.get('BF05_FAIL_RECEIPT_DIR') == '1' and stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                        "        st_t = os.stat(target_dir)\n"
                        "        st_f = os.fstat(fd)\n"
                        "        if (st_f.st_dev, st_f.st_ino) == (st_t.st_dev, st_t.st_ino):\n"
                        "            raise OSError(errno.EIO, 'injected receipt dir sync failure')\n"
                        "    return _real_fsync(fd)\n"
                        "os.fsync = _wrapped_fsync\n",
                        encoding="utf-8",
                    )
                    pub_script = tmp / "pub_dmg.py"
                    pub_script.write_text(pub_code + "\n", encoding="utf-8")

                    r_fail = subprocess.run(
                        [sys.executable, "-B", str(pub_script), str(staged), str(dst), snap_for(staged), str(receipt)],
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF05_RECEIPT_DIR=str(receipt.parent),
                            BF05_FAIL_RECEIPT_DIR="1",
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r_fail.returncode, 0)
                    # Backup DMG and publication intent MUST both remain intact!
                    backups = list(dst.parent.glob(".dmg-prev.*.bak"))
                    intents = list(dst.parent.glob(".FluxMarkdown-1.0.2.dmg.pub-intent.json"))
                    self.assertEqual(len(backups), 1, f"B-F05: Prior DMG backup must remain intact; stderr={r_fail.stderr}")
                    self.assertEqual(len(intents), 1, f"B-F05: Publication intent must remain intact; stderr={r_fail.stderr}")

                    # Retrying with healthy fsync reconciles cleanly, removes backup & intent!
                    staged2 = tmp / "staged2.dmg"
                    staged2.write_bytes(b"NEW-DMG-BYTES-12345")
                    r_retry = subprocess.run(
                        [sys.executable, "-B", str(pub_script), str(staged2), str(dst), snap_for(staged2), str(receipt)],
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF05_RECEIPT_DIR=str(receipt.parent),
                            BF05_FAIL_RECEIPT_DIR="0",
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertEqual(r_retry.returncode, 0, r_retry.stdout + r_retry.stderr)
                    self.assertEqual(list(dst.parent.glob(".dmg-prev.*.bak")), [])
                    self.assertEqual(list(dst.parent.glob(".FluxMarkdown-1.0.2.dmg.pub-intent.json")), [])

    # ------------------------------------------------------------------
    # B-F06 & B-F07 (P2): MacPorts tarball sync failure & digest sync failure roll back cleanly
    # ------------------------------------------------------------------
    def test_bf06_bf07_macports_fresh_tarball_and_digest_sync_failures_roll_back_cleanly(self):
        script = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        pattern = r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" <<\'PYEOF\'\n(.*?)\nPYEOF'
        block = re.findall(pattern, script, re.DOTALL)[0]

        def setup_repo(tmp: Path):
            repo = tmp / "repo"
            repo.mkdir()
            env = _clean_env()
            subprocess.run(["git", "init", "-b", "master"], cwd=repo, env=env, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, env=env, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, env=env, check=True)
            (repo / "macports").mkdir()
            pf = repo / "macports/Portfile"
            orig_pf = (
                "github.setup xykong flux-markdown 1.0.1 v\n"
                "checksums rmd160 0000000000000000000000000000000000000000 \\\n"
                " sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n"
                " size 123\n"
            )
            pf.write_text(orig_pf, encoding="utf-8")
            subprocess.run(["git", "add", "macports/Portfile"], cwd=repo, env=env, check=True)
            subprocess.run(["git", "commit", "-m", "init"], cwd=repo, env=env, check=True, capture_output=True)
            commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=env, text=True).strip()
            return repo, pf, orig_pf, commit

        # B-F06: Fail _fsync_dir(final_tarball.parent) right after fresh RENAME_EXCL -> tarball rolled back!
        with tempfile.TemporaryDirectory(prefix="flux-r59-bf06-") as td:
            tmp = Path(td)
            repo, pf, orig_pf, commit = setup_repo(tmp)
            out_dir = tmp / "out"
            out_dir.mkdir()
            staged = tmp / "staged.tar.gz"
            staged.write_bytes(b"fresh-macports-archive")
            final_tar = out_dir / "FluxMarkdown-1.0.2-macports-source.tar.gz"
            intent_p = tmp / "intent.json"
            digest_p = tmp / "digest/pf.sha256"
            digest_p.parent.mkdir()

            site = tmp / "site"
            site.mkdir()
            (site / "sitecustomize.py").write_text(
                "import errno, os, pathlib, stat\n"
                "_real_fsync = os.fsync\n"
                "_tar_dir = os.path.realpath(os.environ['BF06_TAR_DIR'])\n"
                "_count = 0\n"
                "def _wrapped(fd):\n"
                "    global _count\n"
                "    if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                "        st_t, st_f = os.stat(_tar_dir), os.fstat(fd)\n"
                "        if (st_f.st_dev, st_f.st_ino) == (st_t.st_dev, st_t.st_ino):\n"
                "            _count += 1\n"
                "            if _count == 1:\n"
                "                raise OSError(errno.EIO, 'injected fresh tarball dir sync failure')\n"
                "    return _real_fsync(fd)\n"
                "os.fsync = _wrapped\n",
                encoding="utf-8",
            )
            fin_py = tmp / "fin.py"
            fin_py.write_text(block + "\n", encoding="utf-8")
            r6 = subprocess.run(
                [sys.executable, "-B", str(fin_py), str(staged), str(final_tar), "1.0.2", str(pf), commit],
                env=_clean_env(
                    PYTHONPATH=str(site),
                    BF06_TAR_DIR=str(out_dir),
                    FLUX_PORTFILE_INTENT_OUT=str(intent_p),
                    FLUX_PORTFILE_DIGEST_OUT=str(digest_p),
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r6.returncode, 0)
            self.assertFalse(final_tar.exists(), f"B-F06: Fresh tarball MUST be unlinked on rollback! stderr={r6.stderr}")
            self.assertEqual(pf.read_text(encoding="utf-8"), orig_pf)
            self.assertFalse(digest_p.exists())

        # B-F07: Fail _fsync_dir(dp.parent) right after digest rename (fresh AND existing!) -> digest rolled back!
        for existing_digest in (False, True):
            with self.subTest(existing_digest=existing_digest):
                with tempfile.TemporaryDirectory(prefix="flux-r59-bf07-") as td:
                    tmp = Path(td)
                    repo, pf, orig_pf, commit = setup_repo(tmp)
                    out_dir = tmp / "out"
                    out_dir.mkdir()
                    staged = tmp / "staged.tar.gz"
                    staged.write_bytes(b"fresh-macports-archive-b7")
                    final_tar = out_dir / "FluxMarkdown-1.0.2-macports-source.tar.gz"
                    intent_p = tmp / "intent.json"
                    digest_dir = tmp / "digest"
                    digest_dir.mkdir()
                    digest_p = digest_dir / "pf.sha256"
                    prior_digest = "a" * 64 + "\n"
                    if existing_digest:
                        digest_p.write_text(prior_digest, encoding="utf-8")

                    site = tmp / "site"
                    site.mkdir()
                    (site / "sitecustomize.py").write_text(
                        "import errno, os, stat\n"
                        "_real_fsync = os.fsync\n"
                        "_dig_dir = os.path.realpath(os.environ['BF07_DIGEST_DIR'])\n"
                        "_count = 0\n"
                        "def _wrapped(fd):\n"
                        "    global _count\n"
                        "    if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                        "        st_d, st_f = os.stat(_dig_dir), os.fstat(fd)\n"
                        "        if (st_f.st_dev, st_f.st_ino) == (st_d.st_dev, st_d.st_ino):\n"
                        "            _count += 1\n"
                        "            if _count == 1:\n"
                        "                raise OSError(errno.EIO, 'injected digest dir sync failure')\n"
                        "    return _real_fsync(fd)\n"
                        "os.fsync = _wrapped\n",
                        encoding="utf-8",
                    )
                    fin_py = tmp / "fin.py"
                    fin_py.write_text(block + "\n", encoding="utf-8")
                    r7 = subprocess.run(
                        [sys.executable, "-B", str(fin_py), str(staged), str(final_tar), "1.0.2", str(pf), commit],
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF07_DIGEST_DIR=str(digest_dir),
                            FLUX_PORTFILE_INTENT_OUT=str(intent_p),
                            FLUX_PORTFILE_DIGEST_OUT=str(digest_p),
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r7.returncode, 0)
                    self.assertEqual(pf.read_text(encoding="utf-8"), orig_pf)
                    self.assertFalse(final_tar.exists())
                    if existing_digest:
                        self.assertEqual(digest_p.read_text(encoding="utf-8"), prior_digest, "B-F07: Prior digest MUST be restored")
                    else:
                        self.assertFalse(digest_p.exists(), "B-F07: Newly created digest MUST be removed on rollback")

    # ------------------------------------------------------------------
    # B-F08 (P2): Makefile `app` fails when -showBuildSettings fails instead of skipping verifier
    # ------------------------------------------------------------------
    def test_bf08_make_app_fails_when_show_build_settings_fails(self):
        mk = (ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn("-target Markdown", mk)
        self.assertIn("failed to read Markdown build settings", mk)
        self.assertIn("BUILT_PRODUCTS_DIR missing from Markdown build settings", mk)

        with tempfile.TemporaryDirectory(prefix="flux-r59-bf08-") as td:
            tmp = Path(td)
            fake_bin = tmp / "bin"
            fake_bin.mkdir()
            (fake_bin / "xcodebuild").write_text(
                "#!/bin/sh\n"
                'for a in "$@"; do\n'
                '  if [ "$a" = "-showBuildSettings" ]; then exit 65; fi\n'
                "done\n"
                "exit 0\n",
                encoding="utf-8",
            )
            (fake_bin / "xcodebuild").chmod(0o755)
            # Extract and run the exact verification shell block from Makefile `app:` target.
            m = re.search(r"if \[ -f scripts/issue64/asset-closure\.py \]; then \\(.*?)^\t@echo", mk, re.DOTALL | re.MULTILINE)
            self.assertIsNotNone(m)
            block = m.group(0).rsplit("\n\t@echo", 1)[0]
            block = (
                block.replace("$(or $(CONFIGURATION),Release)", "Release")
                .replace("$(HOST_ARCH)", "arm64")
                .replace("$(if $(LOCAL_DEPLOYMENT_TARGET),MACOSX_DEPLOYMENT_TARGET=$(LOCAL_DEPLOYMENT_TARGET))", "")
                .replace("$$", "$")
            )
            probe = tmp / "run_mk.sh"
            probe.write_text(
                "#!/bin/sh\nset -e\nerr_log=$(mktemp)\n" + block + "\n",
                encoding="utf-8",
            )
            r = subprocess.run(
                ["/bin/sh", str(probe)],
                cwd=ROOT,
                env=_clean_env(PATH=f"{fake_bin}:/usr/bin:/bin"),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r.returncode, 0, "B-F08: Failed -showBuildSettings MUST fail `make app`")
            self.assertIn("failed to read Markdown build settings", r.stderr)

    # ------------------------------------------------------------------
    # B-F10 (P2): test-recent-document-history.sh reaps child group on SIGTERM during launch & drain
    # ------------------------------------------------------------------
    def test_bf10_recent_document_supervisor_reaps_during_post_exit_drain_signal(self):
        sh_src = (ROOT / "scripts/test-recent-document-history.sh").read_text(encoding="utf-8")
        m = re.search(r"<<'PY_SUP_PROBE' \|\| rc=\$\?\n(.*?)\nPY_SUP_PROBE\n", sh_src, re.DOTALL)
        self.assertIsNotNone(m)
        sup_code = m.group(1)
        self.assertIn("pending_signals", sup_code)

        # Exercise a child that spawns a sleeper in the same session and exits 0 immediately
        # (entering the 150ms post-exit drain window), then SIGTERM the supervisor!
        with tempfile.TemporaryDirectory(prefix="flux-r59-bf10-") as td:
            tmp = Path(td)
            sup_py = tmp / "sup.py"
            sup_py.write_text(sup_code + "\n", encoding="utf-8")
            child_pid_f = tmp / "child.pid"
            fake_probe = tmp / "fake_probe.py"
            fake_probe.write_text(
                "import pathlib, subprocess, sys\n"
                "c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
                f"pathlib.Path({str(child_pid_f)!r}).write_text(str(c.pid))\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )
            out_f = tmp / "out.txt"
            q_marker = tmp / "quiesced"
            sup_proc = subprocess.Popen(
                [sys.executable, "-B", str(sup_py), "5.0", str(out_f), str(q_marker), sys.executable, "-B", str(fake_probe)],
                env=_clean_env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            desc_pid = None
            try:
                dl = time.monotonic() + 5.0
                while not child_pid_f.exists() and time.monotonic() < dl:
                    time.sleep(0.005)
                self.assertTrue(child_pid_f.exists())
                desc_pid = int(child_pid_f.read_text(encoding="utf-8").strip())
                # Wait briefly so fake_probe exits 0 and supervisor enters 150ms drain window, then SIGTERM!
                time.sleep(0.04)
                sup_proc.send_signal(signal.SIGTERM)
                _, err = sup_proc.communicate(timeout=10.0)
                self.assertIn(sup_proc.returncode, (128 + signal.SIGTERM, 126), f"Unexpected rc={sup_proc.returncode}: {err}")
                with self.assertRaises(ProcessLookupError, msg="B-F10: Descendant MUST be reaped on drain SIGTERM"):
                    os.kill(desc_pid, 0)
            finally:
                if sup_proc.poll() is None:
                    sup_proc.kill()
                    sup_proc.wait(timeout=3)
                if desc_pid:
                    try:
                        os.kill(desc_pid, signal.SIGKILL)
                    except OSError:
                        pass

    # ------------------------------------------------------------------
    # B-F12 (P2): RendererIntegration --verify-diagram-artifacts rejects blank fill=none stroke=none SVG text
    # ------------------------------------------------------------------
    def test_bf12_diagram_verifier_rejects_unpainted_text_and_accepts_painted_tspan(self):
        if not shutil.which("swiftc"):
            self.skipTest("swiftc required")
        with tempfile.TemporaryDirectory(prefix="flux-r59-bf12-") as td:
            tmp = Path(td)
            bin_path = tmp / "RendererIntegration"
            r_build = subprocess.run(
                [
                    "swiftc",
                    str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                    str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                    str(ROOT / "Sources/Shared/RendererBridgePolicy.swift"),
                    str(ROOT / "Sources/Shared/RendererExportPreparation.swift"),
                    str(ROOT / "Sources/Shared/BlockCopyBridge.swift"),
                    str(ROOT / "Sources/Shared/DiagramRasterizer.swift"),
                    str(ROOT / "Sources/Shared/LocalSchemeHandler.swift"),
                    str(ROOT / "Sources/Shared/HTMLEntitiesTable.swift"),
                    str(ROOT / "Sources/Shared/MarkdownImageDataCollector.swift"),
                    str(ROOT / "Sources/Shared/BoundedFileReader.swift"),
                    str(ROOT / "Tests/RendererIntegration/main.swift"),
                    "-o", str(bin_path),
                ],
                env=_clean_env(), capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(r_build.returncode, 0, r_build.stdout + r_build.stderr)

            png = _make_valid_nonuniform_png()
            p1 = tmp / "copy.png"
            p2 = tmp / "export.png"
            p1.write_bytes(png)
            p2.write_bytes(png)

            # Negative: <text fill="none" stroke="none"> paints NOTHING and must fail!
            svg_blank = tmp / "blank.svg"
            svg_blank.write_text(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 60">'
                '<text x="5" y="20" fill="none" stroke="none">Standalone diagram Native PNG and SVG</text>'
                '</svg>\n',
                encoding="utf-8",
            )
            r_neg = subprocess.run(
                [str(bin_path), "--verify-diagram-artifacts", str(p1), str(p2), str(svg_blank), "40", "20", "Standalone diagram", "Native PNG and SVG"],
                env=_clean_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_neg.returncode, 0, "B-F12: Unpainted <text fill=none stroke=none> MUST be rejected")

            # Positive control: child <tspan fill="#111"> overrides parent fill="none" stroke="none" -> passes!
            svg_tspan = tmp / "painted-tspan.svg"
            svg_tspan.write_text(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 60">'
                '<text x="5" y="20" fill="none" stroke="none">'
                '<tspan fill="#111111">Standalone diagram Native PNG and SVG</tspan>'
                '</text></svg>\n',
                encoding="utf-8",
            )
            r_pos = subprocess.run(
                [str(bin_path), "--verify-diagram-artifacts", str(p1), str(p2), str(svg_tspan), "40", "20", "Standalone diagram", "Native PNG and SVG"],
                env=_clean_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_pos.returncode, 0, r_pos.stdout + r_pos.stderr)

    # ------------------------------------------------------------------
    # B-F16 & B-F17 (P2): Vendor installer harness retains evidence across GC & reaps detached helper groups
    # ------------------------------------------------------------------
    def test_bf16_bf17_vendor_harness_retains_evidence_across_gc_and_reaps_detached_helper_group(self):
        tvi_mod = _load_module("tvi_bf16_17", ROOT / "Tests/scripts/test-vendor-installer.py")

        # B-F16: Retained directory survives inst.doCleanups() AND garbage collection!
        inst1 = tvi_mod.InstallerTests("test_success_and_reinstall_preserve_editor_and_other_files")
        inst1.setUp()
        retained_path = inst1.base
        sentinel = retained_path / "evidence.txt"
        sentinel.write_text("keep-on-unresolved", encoding="utf-8")
        inst1._retain_temp_dir = True
        inst1.doCleanups()
        del inst1
        gc.collect()
        try:
            self.assertTrue(sentinel.is_file(), "B-F16: Retained fixture directory MUST survive GC after _retain_temp_dir=True")
        finally:
            shutil.rmtree(retained_path, ignore_errors=True)

        # B-F17: Detached separate-PGID helper (reparented grandchild like PERL_GROUP_SUPERVISOR)
        # recorded in .unresolved-owner is reaped by _terminate_process_group!
        inst2 = tvi_mod.InstallerTests("test_success_and_reinstall_preserve_editor_and_other_files")
        self.addCleanup(inst2.doCleanups)
        inst2.setUp()
        owner_file = inst2.apps / ".flux-install.unresolved-owner"
        launcher = subprocess.run(
            [
                sys.executable, "-B", "-c",
                "import pathlib, subprocess, sys; "
                "p = subprocess.Popen([sys.executable, '-B', '-c', "
                "'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'], "
                "stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True); "
                f"pathlib.Path({str(owner_file)!r}).write_text(str(p.pid) + '\\n')",
            ],
            env=_clean_env(), check=True, capture_output=True, text=True, timeout=10,
        )
        helper_pgid = int(owner_file.read_text(encoding="utf-8").strip())
        outer_proc = subprocess.Popen(
            [sys.executable, "-B", "-c", "import time; time.sleep(30)"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        )
        try:
            os.killpg(helper_pgid, 0)
            inst2._terminate_process_group(outer_proc, term_grace=0.15, kill_grace=2.0)
            with self.assertRaises(ProcessLookupError, msg="B-F17: Detached helper group must be terminated"):
                os.killpg(helper_pgid, 0)
        finally:
            try:
                os.killpg(helper_pgid, signal.SIGKILL)
            except OSError:
                pass
            try:
                os.killpg(outer_proc.pid, signal.SIGKILL)
            except OSError:
                pass
            try:
                outer_proc.wait(timeout=2.0)
            except Exception:
                pass

    # ------------------------------------------------------------------
    # B-F20, B-F21, B-F22 (P2): JS & QL benchmark writers (unreadable incumbent, intervening writer, artifact failure)
    # ------------------------------------------------------------------
    def test_bf20_bf21_bf22_js_and_ql_benchmark_writers_hardening(self):
        # 1. JS writer (benchmark/js-bench/bench.mjs)
        bench_url = (ROOT / "benchmark/js-bench/bench.mjs").as_uri()
        js_code = f"""
import assert from 'assert';
import fs from 'fs';
import os from 'os';
import path from 'path';
import {{ saveBenchmarkReportAtomic, fsyncDirectorySync }} from {json.dumps(bench_url)};

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r59-js-'));
try {{
  const report1 = {{ meta: {{ timestamp: '2026-12-29T12:00:00Z' }}, results: [{{ fixture: 'a.md' }}] }};
  const r1 = saveBenchmarkReportAtomic(dir, 'js-bench', report1);
  const prior = fs.readFileSync(r1.latestPath, 'utf8');

  // B-F20: Read failure on existing latest MUST abort BEFORE replacing latest!
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', {{ meta: {{ timestamp: '2026-12-29T12:01:00Z' }}, results: [{{ fixture: 'b.md' }}] }}, {{
    readFileSync: () => {{ throw Object.assign(new Error('EACCES read latest'), {{ code: 'EACCES' }}); }},
  }}), /EACCES read latest/);
  assert.strictEqual(fs.readFileSync(r1.latestPath, 'utf8'), prior, 'B-F20: Prior latest must remain intact when unreadable');

  // B-F21 (existing prior): Intervening writer B replaces latest before A handles sync error -> A preserves B!
  const bBytes1 = JSON.stringify({{ meta: {{ timestamp: '2026-12-29T12:02:00Z' }}, results: [{{ fixture: 'writer-B1.md' }}] }});
  let c1 = 0;
  let e1 = null;
  try {{
    saveBenchmarkReportAtomic(dir, 'js-bench', {{ meta: {{ timestamp: '2026-12-29T12:01:30Z' }}, results: [{{ fixture: 'writer-A1.md' }}] }}, {{
      fsyncDirSync: (d) => {{
        c1 += 1;
        if (c1 === 2) {{
          const tmpB = path.join(dir, '.b1.tmp');
          fs.writeFileSync(tmpB, bBytes1);
          fs.renameSync(tmpB, r1.latestPath);
          throw Object.assign(new Error('EIO A1'), {{ code: 'EIO' }});
        }}
        fsyncDirectorySync(d);
      }},
    }});
  }} catch (e) {{ e1 = e; }}
  assert.ok(e1 && e1.interveningWriterPreserved, 'B-F21: Must flag intervening writer preserved');
  assert.strictEqual(fs.readFileSync(r1.latestPath, 'utf8'), bBytes1, 'B-F21: Writer B1 must not be overwritten');

  // B-F21 (initially absent): Intervening writer B2 creates latest before A handles sync error -> A must NOT unlink B2!
  fs.unlinkSync(r1.latestPath);
  const bBytes2 = JSON.stringify({{ meta: {{ timestamp: '2026-12-29T12:03:00Z' }}, results: [{{ fixture: 'writer-B2.md' }}] }});
  let c2 = 0;
  let e2 = null;
  try {{
    saveBenchmarkReportAtomic(dir, 'js-bench', {{ meta: {{ timestamp: '2026-12-29T12:02:30Z' }}, results: [{{ fixture: 'writer-A2.md' }}] }}, {{
      fsyncDirSync: (d) => {{
        c2 += 1;
        if (c2 === 2) {{
          const tmpB = path.join(dir, '.b2.tmp');
          fs.writeFileSync(tmpB, bBytes2);
          fs.renameSync(tmpB, r1.latestPath);
          throw Object.assign(new Error('EIO A2'), {{ code: 'EIO' }});
        }}
        fsyncDirectorySync(d);
      }},
    }});
  }} catch (e) {{ e2 = e; }}
  assert.ok(e2 && e2.interveningWriterPreserved);
  assert.strictEqual(fs.readFileSync(r1.latestPath, 'utf8'), bBytes2, 'B-F21: Writer B2 must not be unlinked');

  // B-F22: Artifact open failure MUST NOT report a retained artifact path!
  let c3 = 0;
  let e3 = null;
  try {{
    saveBenchmarkReportAtomic(dir, 'js-bench', {{ meta: {{ timestamp: '2026-12-29T12:04:00Z' }}, results: [{{ fixture: 'c.md' }}] }}, {{
      openSync: (p, flags, mode) => {{
        if (String(p).includes('rollback-unresolved')) {{
          throw Object.assign(new Error('ENOSPC artifact open'), {{ code: 'ENOSPC' }});
        }}
        return fs.openSync(p, flags, mode);
      }},
      fsyncDirSync: (d) => {{
        c3 += 1;
        if (c3 >= 2) throw Object.assign(new Error('EIO persistent'), {{ code: 'EIO' }});
        fsyncDirectorySync(d);
      }},
    }});
  }} catch (e) {{ e3 = e; }}
  assert.ok(e3);
  assert.strictEqual(e3.unresolvedRollbackArtifact, null, 'B-F22: Artifact path must be null when open fails');
  assert.strictEqual(e3.unresolvedRollbackArtifactDurabilityConfirmed, false);
  assert.match(e3.message, /unavailable/i);
  assert.doesNotMatch(e3.message, /retained unresolved rollback artifact/i);
}} finally {{
  fs.rmSync(dir, {{ recursive: true, force: true }});
}}
"""
        r_js = subprocess.run(["node", "--input-type=module", "-e", js_code], env=_clean_env(), capture_output=True, text=True, timeout=20)
        self.assertEqual(r_js.returncode, 0, r_js.stdout + r_js.stderr)

        # 2. QL writer (benchmark/ql-bench/ql-bench.sh PYEOF)
        ql_src = (ROOT / "benchmark/ql-bench/ql-bench.sh").read_text(encoding="utf-8")
        marker = 'python3 - "$RESULTS_DIR" "$TIMESTAMP" "$LATEST_FILE" "$BENCH_RUNS" "${fixture_row_files[@]}" <<\'PYEOF\'\n'
        start_idx = ql_src.index(marker) + len(marker)
        end_idx = ql_src.index("\nPYEOF\n", start_idx)
        writer_py = ql_src[start_idx:end_idx]

        with tempfile.TemporaryDirectory(prefix="flux-r59-ql-") as td:
            root = Path(td)
            res_dir = root / "results"
            res_dir.mkdir()
            latest = res_dir / "ql-bench-latest.json"
            row = root / "row.json"
            row.write_text(json.dumps({"fixture": "01.md", "size_kb": 1, "cold": {"n": 1, "median": 10.0, "p95": 10.0}, "warm": {"n": 1, "median": 5.0, "p95": 5.0}}), encoding="utf-8")
            w_script = root / "ql_w.py"
            w_script.write_text(writer_py + "\n", encoding="utf-8")

            # Seed baseline
            r0 = subprocess.run([sys.executable, "-B", str(w_script), str(res_dir), "2026-12-29_12-00-00", str(latest), "1", str(row)], env=_clean_env(), capture_output=True, text=True)
            self.assertEqual(r0.returncode, 0, r0.stderr)
            seed_text = latest.read_text(encoding="utf-8")

            # B-F20: Unreadable incumbent aborts BEFORE replacing latest!
            if os.geteuid() != 0:
                latest.chmod(0o000)
                try:
                    r_u = subprocess.run([sys.executable, "-B", str(w_script), str(res_dir), "2026-12-29_12-01-00", str(latest), "1", str(row)], env=_clean_env(), capture_output=True, text=True)
                    self.assertNotEqual(r_u.returncode, 0)
                finally:
                    latest.chmod(0o644)
                self.assertEqual(latest.read_text(encoding="utf-8"), seed_text, "B-F20 QL: Unreadable incumbent must not be replaced")

            # B-F21 & B-F22 via sitecustomize
            site = root / "site"
            site.mkdir()
            (site / "sitecustomize.py").write_text(
                "import errno, os, pathlib, stat\n"
                "_real_fsync = os.fsync\n"
                "_real_open = os.open\n"
                "_dir_calls = 0\n"
                "def _w_open(path, flags, *args, **kwargs):\n"
                "    if os.environ.get('QL_FAIL_ARTIFACT_OPEN') == '1' and 'rollback-unresolved' in str(path):\n"
                "        raise OSError(errno.ENOSPC, 'injected artifact open ENOSPC')\n"
                "    return _real_open(path, flags, *args, **kwargs)\n"
                "def _w_fsync(fd):\n"
                "    global _dir_calls\n"
                "    if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                "        _dir_calls += 1\n"
                "        mode = os.environ.get('QL_MODE', '')\n"
                "        if mode == 'intervene' and _dir_calls == 2:\n"
                "            tgt = os.environ['QL_LATEST']\n"
                "            tmpb = tgt + '.b.tmp'\n"
                "            with open(tmpb, 'wb') as f: f.write(b'{\"writer\":\"B\"}\\n')\n"
                "            os.replace(tmpb, tgt)\n"
                "            raise OSError(errno.EIO, 'injected sync EIO after B')\n"
                "        if mode == 'double_fail' and _dir_calls >= 2:\n"
                "            raise OSError(errno.EIO, 'injected persistent dir EIO')\n"
                "    return _real_fsync(fd)\n"
                "os.open = _w_open\n"
                "os.fsync = _w_fsync\n",
                encoding="utf-8",
            )
            # B-F21 existing & absent
            for drop_first in (False, True):
                if drop_first and latest.exists():
                    latest.unlink()
                r_int = subprocess.run(
                    [sys.executable, "-B", str(w_script), str(res_dir), "2026-12-29_12-02-00", str(latest), "1", str(row)],
                    env=_clean_env(PYTHONPATH=str(site), QL_MODE="intervene", QL_LATEST=str(latest)),
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r_int.returncode, 0)
                self.assertEqual(latest.read_text(encoding="utf-8"), '{"writer":"B"}\n', f"B-F21 QL (drop_first={drop_first}) must preserve writer B")

            # B-F22 artifact open failure
            r_art = subprocess.run(
                [sys.executable, "-B", str(w_script), str(res_dir), "2026-12-29_12-03-00", str(latest), "1", str(row)],
                env=_clean_env(PYTHONPATH=str(site), QL_MODE="double_fail", QL_FAIL_ARTIFACT_OPEN="1", QL_LATEST=str(latest)),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r_art.returncode, 0)
            self.assertIn("unavailable", r_art.stderr.lower())
            self.assertNotIn("retained unresolved rollback artifact", r_art.stderr.lower())
            self.assertEqual(list(res_dir.glob("*.rollback-unresolved.*")), [])

    # ------------------------------------------------------------------
    # B-F24 & B-F25 (P3): benchmark/compare.py rejects invalid TZ minutes & handles 10**400 integer medians
    # ------------------------------------------------------------------
    def test_bf24_bf25_benchmark_compare_tz_minutes_and_huge_int_overflow(self):
        cmp_mod = _load_module("bench_compare_r59", ROOT / "benchmark/compare.py")
        # B-F24: Invalid timezone minutes/hours rejected; valid cross-midnight preserved.
        for bad_ts in ("2026-01-01T00:15:00+00:99", "2026-01-01T00:15:00-01:60", "2026-01-01T00:15:00+24:00"):
            with self.assertRaises(ValueError, msg=f"B-F24: Must reject malformed offset {bad_ts!r}"):
                cmp_mod.parse_iso8601_utc_timestamp(bad_ts, "test")
        self.assertEqual(cmp_mod.parse_iso8601_utc_timestamp("2026-01-01T01:00:00+02:00", "test"), "2025-12-31")

        # B-F25: Oversized integer timing marks only that row incomplete instead of raising OverflowError!
        huge = 10**400
        self.assertIsNone(cmp_mod._positive_finite_float(huge))
        self.assertIsNone(cmp_mod.extract_warm_median({"warm": {"median": huge}}))
        self.assertIsNone(cmp_mod.extract_warm_median({"warm": {"t2_roundtrip": {"median": huge}}}))

        with tempfile.TemporaryDirectory(prefix="flux-r59-cmp-") as td:
            tmp = Path(td)
            b_file = tmp / "before.json"
            a_file = tmp / "after.json"
            b_file.write_text(
                '{"meta":{"layer":"swift","timestamp":"2026-12-29T10:00:00Z"},"results":['
                '{"fixture":"01-huge.md","warm":{"t2_roundtrip":{"median":' + str(huge) + '}}},'
                '{"fixture":"02-ok.md","warm":{"t2_roundtrip":{"median":10.0}}}'
                ']}\n',
                encoding="utf-8",
            )
            a_file.write_text(
                '{"meta":{"layer":"swift","timestamp":"2026-12-29T11:00:00Z"},"results":['
                '{"fixture":"01-huge.md","warm":{"t2_roundtrip":{"median":12.0}}},'
                '{"fixture":"02-ok.md","warm":{"t2_roundtrip":{"median":10.0}}}'
                ']}\n',
                encoding="utf-8",
            )
            r_cmp = subprocess.run(
                [sys.executable, "-B", str(ROOT / "benchmark/compare.py"), str(b_file), str(a_file)],
                env=_clean_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_cmp.returncode, 0, r_cmp.stdout + r_cmp.stderr)
            self.assertIn("01-huge.md", r_cmp.stdout)
            self.assertIn("INCOMP", r_cmp.stdout)
            self.assertIn("02-ok.md", r_cmp.stdout)

    # ------------------------------------------------------------------
    # B-F26 (P3): User guide reflects released v1.45.774 availability
    # ------------------------------------------------------------------
    def test_bf26_lightweight_markdown_extensions_doc_reflects_release_version(self):
        doc = (ROOT / "docs/user/LIGHTWEIGHT_MARKDOWN_EXTENSIONS.md").read_text(encoding="utf-8")
        self.assertIn("Available since v1.45.774", doc)
        self.assertNotIn("v1.44.761", doc)
        self.assertNotIn("currently in development builds", doc)


if __name__ == "__main__":
    unittest.main()
