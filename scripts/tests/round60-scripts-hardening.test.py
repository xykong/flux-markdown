#!/usr/bin/env python3
"""Regression tests for Round 60 build, distribution, script, benchmark, and doc fixes."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata
import unittest

ROOT = Path(__file__).resolve().parents[2]
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir

_QL_ISO_DIR_R60 = create_suite_ql_isolation_dir("flux-r60-ql-")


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
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R60)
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


def _make_disposable_app(dst: Path, *, bundle_id: str = "com.xykong.Markdown", marker: str = "v1") -> Path:
    (dst / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
    (dst / "Contents/Resources").mkdir(parents=True, exist_ok=True)
    exe = dst / "Contents/MacOS/FluxMarkdown"
    exe.write_text(
        "#!/bin/sh\n"
        "case \"$1\" in\n"
        "  --register-only) [ -n \"${FLUX_REGISTER_ONLY_ACK_TOKEN:-}\" ] && echo \"flux_register_only_ack=$FLUX_REGISTER_ONLY_ACK_TOKEN\" ;;\n"
        "  --default-md-roles) echo '{\"schemaVersion\":1,\"format\":\"role-handlers\",\"roles\":{}}' ;;\n"
        "  --default-md-state) echo '{}' ;;\n"
        "esac\n"
        "exit 0\n",
        encoding="utf-8",
    )
    exe.chmod(0o755)
    (dst / "Contents/Resources/marker").write_text(marker, encoding="utf-8")
    (dst / "Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        f'<key>CFBundleIdentifier</key><string>{bundle_id}</string>\n'
        '<key>CFBundleExecutable</key><string>FluxMarkdown</string>\n'
        '<key>CFBundleVersion</key><string>999</string>\n'
        '<key>CFBundleShortVersionString</key><string>1.66</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    appex = dst / "Contents/PlugIns/MarkdownPreview.appex"
    (appex / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
    qexe = appex / "Contents/MacOS/MarkdownPreview"
    qexe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    qexe.chmod(0o755)
    (appex / "Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>\n'
        '<key>CFBundleExecutable</key><string>MarkdownPreview</string>\n'
        '<key>CFBundlePackageType</key><string>XPC!</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    xpc = appex / "Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
    (xpc / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
    xexe = xpc / "Contents/MacOS/FluxMarkdownSearchLauncher"
    xexe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    xexe.chmod(0o755)
    (xpc / "Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>\n'
        '<key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string>\n'
        '<key>CFBundlePackageType</key><string>XPC!</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    return dst


class Round60ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-F01 (P1): Standalone DMG preserves previous output on sync failure
    # ------------------------------------------------------------------
    def test_bf01_standalone_dmg_preserves_previous_output_on_post_replace_sync_error(self):
        pub_code = _extract_heredoc(ROOT / "scripts/create_dmg.sh", "PY_PUB_DMG")
        for label, rel_dst in (("default", "build/artifacts/FluxMarkdown.dmg"), ("custom-output", "custom/MyCustom.dmg")):
            with self.subTest(case=label):
                with tempfile.TemporaryDirectory(prefix="flux-r60-bf01-") as td:
                    tmp = Path(td)
                    dst = tmp / rel_dst
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    orig_bytes = f"ORIGINAL-DMG-{label}-BYTES".encode("utf-8")
                    new_bytes = f"NEW-STAGED-DMG-{label}-BYTES".encode("utf-8")
                    dst.write_bytes(orig_bytes)

                    stage_dir = dst.parent / ".FluxMarkdown.dmg.stage.abc"
                    stage_dir.mkdir()
                    staged = stage_dir / "FluxMarkdown.dmg"
                    staged.write_bytes(new_bytes)

                    site = tmp / "site"
                    site.mkdir()
                    # Fail ONLY the second dir fsync on dst.parent (the post-replace sync after backup sync!).
                    (site / "sitecustomize.py").write_text(
                        "import errno, os, stat\n"
                        "_real_fsync = os.fsync\n"
                        "target_dir = os.path.realpath(os.environ['BF01_DST_DIR'])\n"
                        "_count = 0\n"
                        "def _wrapped_fsync(fd):\n"
                        "    global _count\n"
                        "    if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                        "        st_t = os.stat(target_dir)\n"
                        "        st_f = os.fstat(fd)\n"
                        "        if (st_f.st_dev, st_f.st_ino) == (st_t.st_dev, st_t.st_ino):\n"
                        "            _count += 1\n"
                        "            if _count == 2:\n"
                        "                raise OSError(errno.EIO, 'injected post-replace dir sync failure')\n"
                        "    return _real_fsync(fd)\n"
                        "os.fsync = _wrapped_fsync\n",
                        encoding="utf-8",
                    )
                    pub_script = tmp / "pub_dmg.py"
                    pub_script.write_text(pub_code + "\n", encoding="utf-8")

                    r = subprocess.run(
                        [sys.executable, "-B", str(pub_script), str(staged), str(dst), _snap_for(staged), ""],
                        env=_clean_env(PYTHONPATH=str(site), BF01_DST_DIR=str(dst.parent)),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r.returncode, 0, "Post-replace sync failure must fail standalone publication")
                    # Simulate create_dmg.sh shell EXIT trap removing the staged file.
                    if staged.exists():
                        staged.unlink()
                    self.assertTrue(dst.is_file(), f"B-F01 ({label}): original DMG must remain at destination")
                    self.assertEqual(dst.read_bytes(), orig_bytes, f"B-F01 ({label}): original DMG bytes must be restored")
                    self.assertEqual(list(dst.parent.glob(".dmg-prev.*.bak")), [])

    # ------------------------------------------------------------------
    # B-F02 (P1): DMG retry syncs receipt parent dir before retiring recovery evidence
    # ------------------------------------------------------------------
    def test_bf02_dmg_retry_syncs_separate_receipt_dir_across_consecutive_failures(self):
        pub_code = _extract_heredoc(ROOT / "scripts/create_dmg.sh", "PY_PUB_DMG")
        for had_existing_receipt in (False, True):
            with self.subTest(had_existing_receipt=had_existing_receipt):
                with tempfile.TemporaryDirectory(prefix="flux-r60-bf02-") as td:
                    tmp = Path(td)
                    dst = tmp / "build/artifacts/v1.2.3/FluxMarkdown-1.2.3.dmg"
                    dst.parent.mkdir(parents=True)
                    receipt = tmp / "build/artifacts/.dmg-receipt.json"
                    dst.write_bytes(b"OLD-RELEASE-DMG")
                    if had_existing_receipt:
                        old_b = b"OLD-RELEASE-DMG"
                        receipt.write_text(
                            json.dumps({
                                "dmg_path": str(dst),
                                "sha256": hashlib.sha256(old_b).hexdigest(),
                                "size": len(old_b),
                            }, sort_keys=True) + "\n",
                            encoding="utf-8",
                        )

                    site = tmp / "site"
                    site.mkdir()
                    (site / "sitecustomize.py").write_text(
                        "import errno, os, stat\n"
                        "_real_fsync = os.fsync\n"
                        "rcpt_dir = os.path.realpath(os.environ['BF02_RCPT_DIR'])\n"
                        "def _wrapped_fsync(fd):\n"
                        "    if os.environ.get('BF02_FAIL_RCPT_DIR') == '1' and stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                        "        st_r = os.stat(rcpt_dir)\n"
                        "        st_f = os.fstat(fd)\n"
                        "        if (st_f.st_dev, st_f.st_ino) == (st_r.st_dev, st_r.st_ino):\n"
                        "            raise OSError(errno.EIO, 'injected receipt dir EIO')\n"
                        "    return _real_fsync(fd)\n"
                        "os.fsync = _wrapped_fsync\n",
                        encoding="utf-8",
                    )
                    pub_script = tmp / "pub_dmg.py"
                    pub_script.write_text(pub_code + "\n", encoding="utf-8")

                    for attempt in (1, 2):
                        staged = tmp / f"staged-{attempt}.dmg"
                        staged.write_bytes(b"NEW-RELEASE-DMG-BYTES")
                        r = subprocess.run(
                            [sys.executable, "-B", str(pub_script), str(staged), str(dst), _snap_for(staged), str(receipt)],
                            env=_clean_env(
                                PYTHONPATH=str(site),
                                BF02_RCPT_DIR=str(receipt.parent),
                                BF02_FAIL_RCPT_DIR="1",
                            ),
                            capture_output=True, text=True, timeout=20,
                        )
                        self.assertNotEqual(r.returncode, 0, f"B-F02 attempt {attempt} must fail while receipt dir fsync returns EIO")
                        self.assertEqual(len(list(dst.parent.glob(".dmg-prev.*.bak"))), 1, f"Attempt {attempt}: backup must stay intact")
                        self.assertEqual(len(list(dst.parent.glob(".FluxMarkdown-1.2.3.dmg.pub-intent.json"))), 1, f"Attempt {attempt}: intent must stay intact")

                    # Healthy third attempt reconciles cleanly and retires backup + intent!
                    staged3 = tmp / "staged-3.dmg"
                    staged3.write_bytes(b"NEW-RELEASE-DMG-BYTES")
                    r3 = subprocess.run(
                        [sys.executable, "-B", str(pub_script), str(staged3), str(dst), _snap_for(staged3), str(receipt)],
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF02_RCPT_DIR=str(receipt.parent),
                            BF02_FAIL_RCPT_DIR="0",
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
                    self.assertEqual(list(dst.parent.glob(".dmg-prev.*.bak")), [])
                    self.assertEqual(list(dst.parent.glob(".FluxMarkdown-1.2.3.dmg.pub-intent.json")), [])

    # ------------------------------------------------------------------
    # B-F03 (P1): Appcast receipt fallback preserves pre-existing recovery files
    # ------------------------------------------------------------------
    def test_bf03_appcast_receipt_fallback_preserves_sentinel_and_unresolved_mapping(self):
        mod = _load_module("write_appcast_item_r60", ROOT / "scripts/write-appcast-item.py")
        with tempfile.TemporaryDirectory(prefix="flux-r60-bf03-") as td:
            tmp = Path(td)
            appcast = tmp / "appcast.xml"
            appcast.write_text("<rss/>\n", encoding="utf-8")

            # Case 1: Unrelated sentinel {"keep":true} + blank receipt + swap disabled -> refuse & preserve BOTH!
            rec1 = tmp / "receipt1.sha256"
            rec1.write_text("", encoding="utf-8")
            sentinel = tmp / ".receipt1.sha256.recovery.json"
            sentinel.write_text('{"keep":true}\n', encoding="utf-8")
            snap1 = mod._snapshot_digest_output(appcast, rec1)
            prev_disable = os.environ.get("FLUX_TEST_DISABLE_RENAME_SWAP")
            os.environ["FLUX_TEST_DISABLE_RENAME_SWAP"] = "1"
            try:
                with self.assertRaises(ValueError):
                    mod._atomic_publish_checked_digest(rec1, "a" * 64, snap1)
                self.assertEqual(sentinel.read_text(encoding="utf-8"), '{"keep":true}\n', "B-F03: Unrelated sentinel must survive untouched")
                self.assertEqual(rec1.read_text(encoding="utf-8"), "", "B-F03: Blank receipt must not be displaced before rejecting sentinel")

                # Case 2: Recognized mapping whose separate displaced backup diverged -> refuse & preserve BOTH!
                rec2 = tmp / "receipt2.sha256"
                rec2.write_text("1" * 64 + "\n", encoding="utf-8")
                disp2 = tmp / ".receipt2.sha256.displaced.old.bak"
                disp2.write_text("diverged-user-bytes\n", encoding="utf-8")
                st_d2 = os.lstat(disp2)
                map2 = tmp / ".receipt2.sha256.recovery.json"
                map2_text = json.dumps({
                    "status": "displaced",
                    "receipt_path": str(rec2),
                    "appcast_sha256": "b" * 64,
                    "prior_sha256": "2" * 64,
                    "prior_dev_ino": [st_d2.st_dev, st_d2.st_ino],
                    "displaced_path": str(disp2),
                }, indent=2, sort_keys=True) + "\n"
                map2.write_text(map2_text, encoding="utf-8")
                snap2 = mod._snapshot_digest_output(appcast, rec2)
                with self.assertRaises(ValueError):
                    mod._atomic_publish_checked_digest(rec2, "c" * 64, snap2)
                self.assertEqual(map2.read_text(encoding="utf-8"), map2_text, "B-F03: Unresolved recovery mapping must survive untouched")
                self.assertEqual(disp2.read_text(encoding="utf-8"), "diverged-user-bytes\n", "B-F03: Diverged displaced backup must survive untouched")
                self.assertEqual(rec2.read_text(encoding="utf-8"), "1" * 64 + "\n")

                # Case 3: Clean fallback with no conflicting recovery file succeeds and cleans up its own record!
                rec3 = tmp / "receipt3.sha256"
                rec3.write_text("3" * 64 + "\n", encoding="utf-8")
                snap3 = mod._snapshot_digest_output(appcast, rec3)
                mod._atomic_publish_checked_digest(rec3, "d" * 64, snap3)
                self.assertEqual(rec3.read_text(encoding="utf-8"), "d" * 64 + "\n")
                self.assertFalse((tmp / ".receipt3.sha256.recovery.json").exists())
            finally:
                if prev_disable is None:
                    os.environ.pop("FLUX_TEST_DISABLE_RENAME_SWAP", None)
                else:
                    os.environ["FLUX_TEST_DISABLE_RENAME_SWAP"] = prev_disable

    # ------------------------------------------------------------------
    # B-F04 (P1): MacPorts retains export journal & inputs when reverse Portfile sync fails
    # ------------------------------------------------------------------
    def test_bf04_macports_retains_journal_on_double_portfile_sync_failure_and_recovers(self):
        script = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        pattern = r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" <<\'PYEOF\'\n(.*?)\nPYEOF'
        block = re.findall(pattern, script, re.DOTALL)[0]

        def run_case(simulate_crash_kept_rendered: bool):
            with tempfile.TemporaryDirectory(prefix="flux-r60-bf04-") as td:
                tmp = Path(td)
                repo = tmp / "repo"
                repo.mkdir()
                env = _clean_env()
                subprocess.run(["git", "init", "-q"], cwd=repo, env=env, check=True)
                subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, env=env, check=True)
                subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=repo, env=env, check=True)
                mp = repo / "macports"
                mp.mkdir()
                pf = mp / "Portfile"
                orig_pf = (
                    "github.setup        xykong flux-markdown 1.0.0 v\n"
                    "checksums           rmd160  0000000000000000000000000000000000000000 \\\n"
                    "                    sha256  " + ("0" * 64) + " \\\n"
                    "                    size    100\n"
                )
                pf.write_text(orig_pf, encoding="utf-8")
                subprocess.run(["git", "add", "macports/Portfile"], cwd=repo, env=env, check=True)
                subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, env=env, check=True)
                head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=env, text=True).strip()

                art = repo / "build/artifacts"
                art.mkdir(parents=True)
                final_tar = art / "FluxMarkdown-1.0.1-macports-source.tar.gz"
                final_tar.write_bytes(b"PRIOR-TARBALL-BYTES")
                staged_tar = tmp / "staged.tar.gz"
                staged_tar.write_bytes(b"NEW-TARBALL-BYTES")
                intent_path = art / ".portfile-export-intent-v1.0.1.json"

                site = tmp / "site"
                site.mkdir()
                (site / "sitecustomize.py").write_text(
                    "import errno, os, stat\n"
                    "_real_fsync = os.fsync\n"
                    "pf_dir = os.path.realpath(os.environ['BF04_PF_DIR'])\n"
                    "def _w_fsync(fd):\n"
                    "    if os.environ.get('BF04_FAIL_PF_DIR') == '1' and stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                    "        st_p = os.stat(pf_dir)\n"
                    "        st_f = os.fstat(fd)\n"
                    "        if (st_f.st_dev, st_f.st_ino) == (st_p.st_dev, st_p.st_ino):\n"
                    "            raise OSError(errno.EIO, 'injected macports dir fsync EIO')\n"
                    "    return _real_fsync(fd)\n"
                    "os.fsync = _w_fsync\n",
                    encoding="utf-8",
                )
                runner = tmp / "mp_run.py"
                runner.write_text(block + "\n", encoding="utf-8")

                r_fail = subprocess.run(
                    [sys.executable, "-B", str(runner), str(staged_tar), str(final_tar), "1.0.1", str(pf), head],
                    cwd=repo,
                    env=_clean_env(
                        PYTHONPATH=str(site),
                        BF04_PF_DIR=str(mp),
                        BF04_FAIL_PF_DIR="1",
                        FLUX_PORTFILE_INTENT_OUT=str(intent_path),
                    ),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_fail.returncode, 0)
                self.assertIn("parent directory sync failed", r_fail.stderr)
                self.assertNotIn("Could not inspect displaced", r_fail.stderr)
                self.assertTrue(intent_path.is_file(), "B-F04: Export intent journal MUST survive failed reverse dir sync")
                intent = json.loads(intent_path.read_text(encoding="utf-8"))
                self.assertTrue(Path(intent["displaced_portfile_path"]).is_file(), "B-F04: Displaced temp must survive")
                self.assertTrue(Path(intent["staged_tarball_path"]).is_file(), "B-F04: Staged tarball must survive")
                self.assertTrue(Path(intent["tarball_backup_path"]).is_file(), "B-F04: Tarball backup must survive")
                self.assertEqual(final_tar.read_bytes(), b"PRIOR-TARBALL-BYTES")

                if not simulate_crash_kept_rendered:
                    # Outcome 1: Reverse swap persisted (original Portfile visible) -> healthy retry reconciles cleanly!
                    self.assertEqual(pf.read_text(encoding="utf-8"), orig_pf)
                    r_rec = subprocess.run(
                        [sys.executable, "-B", str(runner), str(staged_tar), str(final_tar), "1.0.1", str(pf), head],
                        cwd=repo,
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF04_PF_DIR=str(mp),
                            BF04_FAIL_PF_DIR="0",
                            FLUX_PORTFILE_INTENT_OUT=str(intent_path),
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertEqual(r_rec.returncode, 0, r_rec.stdout + r_rec.stderr)
                    self.assertFalse(intent_path.exists())
                    self.assertEqual(final_tar.read_bytes(), b"NEW-TARBALL-BYTES")
                    self.assertIn("github.setup        xykong flux-markdown 1.0.1 v", pf.read_text(encoding="utf-8"))
                else:
                    # Outcome 2: Crash reverted unsynced reverse swap (rendered Portfile visible, original in displaced temp)
                    # -> every input needed by release.sh --resume Case 2 matches recorded digests!
                    disp_p = Path(intent["displaced_portfile_path"])
                    rendered_bytes = disp_p.read_bytes()
                    pf.write_bytes(rendered_bytes)
                    disp_p.write_text(orig_pf, encoding="utf-8")
                    self.assertEqual(hashlib.sha256(pf.read_bytes()).hexdigest(), intent["rendered_portfile_sha256"])
                    self.assertEqual(hashlib.sha256(disp_p.read_bytes()).hexdigest(), intent["original_portfile_sha256"])
                    self.assertEqual(hashlib.sha256(Path(intent["staged_tarball_path"]).read_bytes()).hexdigest(), intent["staged_tarball_sha256"])

        for rendered_visible in (False, True):
            with self.subTest(rendered_visible=rendered_visible):
                run_case(rendered_visible)

    # ------------------------------------------------------------------
    # B-F05 (P1): Homebrew cleanup preserves open-fd edits to displaced tap or official cask
    # ------------------------------------------------------------------
    def test_bf05_homebrew_cleanup_preserves_open_fd_edit_to_displaced_casks(self):
        hb_code = _extract_heredoc(ROOT / "scripts/update-homebrew-cask.sh", "PY_CASK")
        tmpl_text = (ROOT / "scripts/homebrew/flux-markdown-installer.rb.in").read_text(encoding="utf-8")
        old_ver = "1.65.900"
        new_ver = "1.66.974"
        old_sha = "1" * 64
        new_sha = "2" * 64
        old_tap = tmpl_text.replace("@VERSION@", old_ver).replace("@SHA256@", old_sha)
        old_off = old_tap

        for edit_role in ("tap", "official"):
            with self.subTest(edit_role=edit_role):
                with tempfile.TemporaryDirectory(prefix="flux-r60-bf05-") as td:
                    tmp = Path(td)
                    tap_dir = tmp / "tap"
                    (tap_dir / "Casks").mkdir(parents=True)
                    (tap_dir / "Drafts").mkdir(parents=True)
                    env = _clean_env()
                    subprocess.run(["git", "init", "-q"], cwd=tap_dir, env=env, check=True)
                    subprocess.run(["git", "config", "user.name", "Test"], cwd=tap_dir, env=env, check=True)
                    subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=tap_dir, env=env, check=True)
                    tap_file = tap_dir / "Casks/flux-markdown.rb"
                    off_file = tap_dir / "Drafts/flux-markdown-official.rb"
                    tap_file.write_text(old_tap, encoding="utf-8")
                    off_file.write_text(old_off, encoding="utf-8")
                    subprocess.run(["git", "add", "."], cwd=tap_dir, env=env, check=True)
                    subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=tap_dir, env=env, check=True)
                    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=tap_dir, env=env, text=True).strip()

                    tmpl_snap = tmp / "tmpl.rb"
                    tmpl_snap.write_text(tmpl_text, encoding="utf-8")
                    off_snap = tmp / "off.snap"
                    off_snap.write_text(old_off, encoding="utf-8")
                    digests_out = tmp / "digests.env"

                    site = tmp / "site"
                    site.mkdir()
                    target_path = tap_file if edit_role == "tap" else off_file
                    edit_payload = f"# EDIT via open fd ({edit_role})\n"
                    (site / "sitecustomize.py").write_text(
                        "import os, stat\n"
                        "_real_fsync = os.fsync\n"
                        "_held_fd = os.open(os.environ['BF05_TARGET_FILE'], os.O_RDWR)\n"
                        "_edited = False\n"
                        "def _w_fsync(fd):\n"
                        "    global _edited, _held_fd\n"
                        "    if not _edited and stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                        "        _edited = True\n"
                        "        os.ftruncate(_held_fd, 0)\n"
                        "        os.lseek(_held_fd, 0, os.SEEK_SET)\n"
                        "        os.write(_held_fd, os.environ['BF05_EDIT_PAYLOAD'].encode('utf-8'))\n"
                        "        os.close(_held_fd)\n"
                        "        _held_fd = -1\n"
                        "    return _real_fsync(fd)\n"
                        "os.fsync = _w_fsync\n",
                        encoding="utf-8",
                    )
                    hb_runner = tmp / "hb_run.py"
                    hb_runner.write_text(hb_code + "\n", encoding="utf-8")
                    r = subprocess.run(
                        [
                            sys.executable, "-B", str(hb_runner),
                            new_ver, new_sha, str(tap_file), str(off_file), str(digests_out),
                            "0", head, "", str(tap_dir), head,
                            hashlib.sha256(old_tap.encode()).hexdigest(),
                            hashlib.sha256(old_off.encode()).hexdigest(),
                            str(off_snap), "0", "0", "Casks/flux-markdown.rb", "", str(tmpl_snap),
                        ],
                        env=_clean_env(
                            PYTHONPATH=str(site),
                            BF05_TARGET_FILE=str(target_path),
                            BF05_EDIT_PAYLOAD=edit_payload,
                        ),
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r.returncode, 0, f"B-F05 ({edit_role}): Must fail on displaced open-fd edit conflict")
                    self.assertIn("Conflict detected on displaced Homebrew cask backup", r.stderr)
                    parent_dir = target_path.parent
                    preserved = [p for p in parent_dir.iterdir() if p.name.startswith(f".{target_path.name}.") and p.name.endswith(".tmp")]
                    self.assertEqual(len(preserved), 1, f"B-F05 ({edit_role}): Edited displaced copy must survive; stderr={r.stderr}")
                    self.assertEqual(preserved[0].read_text(encoding="utf-8"), edit_payload)
                    self.assertIn(str(preserved[0]), r.stderr)

    # ------------------------------------------------------------------
    # B-F06 (P1): verify-release-correction rejects aliases and protects frozen baseline
    # ------------------------------------------------------------------
    def test_bf06_verify_release_correction_rejects_aliases_and_preserves_frozen_baseline(self):
        script = ROOT / "scripts/verify-release-correction.py"
        with tempfile.TemporaryDirectory(prefix="flux-r60-bf06-") as td:
            tmp = Path(td)
            rel_dir = tmp / "rel"
            rel_dir.mkdir()
            orig_bytes = b"abcdefghijkl"
            sub_bytes = b"XXXXXXXXXXXX"
            rel_before = {
                "id": 42,
                "tag_name": "v1.2.3",
                "target_commitish": "master",
                "name": "v1.2.3",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-01-01T00:00:00Z",
                "body": "old notes",
                "assets": [{"id": 7, "name": "FluxMarkdown.dmg", "size": len(orig_bytes), "digest": None}],
            }
            (rel_dir / "release-before.json").write_text(json.dumps(rel_before), encoding="utf-8")
            (rel_dir / "release-current.json").write_text(json.dumps(rel_before), encoding="utf-8")
            rel_after = dict(rel_before, body="new notes")
            (rel_dir / "release-after.json").write_text(json.dumps(rel_after), encoding="utf-8")
            (rel_dir / "notes-after.md").write_text("new notes", encoding="utf-8")

            asset = tmp / "asset.dmg"
            asset.write_bytes(orig_bytes)

            # 1. Prepare freezes original baseline into verified-baseline-assets.json
            r_prep = subprocess.run(
                [sys.executable, "-B", str(script), "prepare-release-patch", "--dir", str(rel_dir),
                 "--allow-unavailable-digest", "--verified-asset-file", f"FluxMarkdown.dmg={asset}"],
                env=_clean_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_prep.returncode, 0, r_prep.stdout + r_prep.stderr)
            frozen_file = rel_dir / "verified-baseline-assets.json"
            frozen_before = frozen_file.read_bytes()

            # 2. Equal-length substitution of the asset file
            asset.write_bytes(sub_bytes)
            hardlink = tmp / "asset-hardlink.dmg"
            os.link(asset, hardlink)
            conflicting_copy = tmp / "asset-copy.dmg"
            conflicting_copy.write_bytes(sub_bytes)

            for desc, base_arg in (
                ("identical-path", str(asset)),
                ("dot-alias", f"{tmp}/./asset.dmg"),
                ("hard-link", str(hardlink)),
                ("conflicting-copy", str(conflicting_copy)),
            ):
                with self.subTest(readback_case=desc):
                    r_rb = subprocess.run(
                        [sys.executable, "-B", str(script), "verify-release-readback", "--dir", str(rel_dir),
                         "--allow-unavailable-digest",
                         "--verified-asset-file", f"FluxMarkdown.dmg={asset}",
                         "--verified-baseline-asset-file", f"FluxMarkdown.dmg={base_arg}"],
                        env=_clean_env(), capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r_rb.returncode, 0, f"B-F06 ({desc}): Readback must fail on equal-length substitution")

                with self.subTest(reprepare_case=desc):
                    r_rp = subprocess.run(
                        [sys.executable, "-B", str(script), "prepare-release-patch", "--dir", str(rel_dir),
                         "--allow-unavailable-digest",
                         "--verified-asset-file", f"FluxMarkdown.dmg={asset}",
                         "--verified-baseline-asset-file", f"FluxMarkdown.dmg={base_arg}"],
                        env=_clean_env(), capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r_rp.returncode, 0, f"B-F06 ({desc}): Repeated prepare must fail and never overwrite frozen baseline")
                    self.assertEqual(frozen_file.read_bytes(), frozen_before, "Frozen baseline must remain byte-for-byte intact")

            # 3. Positive control: fresh copy matching original bytes + independent baseline passes!
            fresh_good = tmp / "fresh-good.dmg"
            fresh_good.write_bytes(orig_bytes)
            base_good = tmp / "base-good.dmg"
            base_good.write_bytes(orig_bytes)
            r_ok = subprocess.run(
                [sys.executable, "-B", str(script), "verify-release-readback", "--dir", str(rel_dir),
                 "--allow-unavailable-digest",
                 "--verified-asset-file", f"FluxMarkdown.dmg={fresh_good}",
                 "--verified-baseline-asset-file", f"FluxMarkdown.dmg={base_good}"],
                env=_clean_env(), capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

    # ------------------------------------------------------------------
    # B-F07 (P2): Non-ASCII installation paths match placement receipt directly without fallback
    # ------------------------------------------------------------------
    def test_bf07_non_ascii_appdir_placement_receipt_direct_match_and_legacy_support(self):
        installer = ROOT / "scripts/install-flux-markdown.sh"
        # Enforce hard invariants: ZERO python3 (even in comments) and ZERO POSIX::fsync!
        installer_src = installer.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"python3", installer_src, re.IGNORECASE))
        self.assertNotIn("POSIX::fsync", installer_src)

        cases = [
            ("ascii", "AppsASCII"),
            ("nfc", unicodedata.normalize("NFC", "Apps Café")),
            ("nfd", unicodedata.normalize("NFD", "Apps Café")),
            ("cjk", "文件名 含有 空格"),
        ]
        for label, dirname in cases:
            with self.subTest(case=label):
                with tempfile.TemporaryDirectory(prefix="flux-r60-bf07-") as td:
                    tmp = Path(td)
                    apps = tmp / dirname
                    apps.mkdir()
                    src = _make_disposable_app(tmp / "src/FluxMarkdown.app", marker=label)
                    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(src)], check=True, capture_output=True)
                    tools = tmp / "tools"
                    tools.mkdir()
                    for tname in ("lsregister", "pluginkit", "qlmanage"):
                        tp = tools / tname
                        tp.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                        tp.chmod(0o755)
                    def_shim = tools / "defaults"
                    def_shim.write_text(
                        "#!/bin/sh\n"
                        "if [ \"$1\" = \"export\" ]; then\n"
                        "  cat <<'PLIST' > \"$3\"\n"
                        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                        "<plist version=\"1.0\"><dict/></plist>\n"
                        "PLIST\n"
                        "fi\n"
                        "exit 0\n",
                        encoding="utf-8",
                    )
                    def_shim.chmod(0o755)

                    env = _clean_env(
                        FLUX_LSREGISTER_BIN=str(tools / "lsregister"),
                        FLUX_PLUGINKIT_BIN=str(tools / "pluginkit"),
                        FLUX_QLMANAGE_BIN=str(tools / "qlmanage"),
                        FLUX_DEFAULTS_BIN=str(tools / "defaults"),
                    )
                    r_ins = subprocess.run(
                        ["/bin/bash", str(installer), "--source", str(src), "--appdir", str(apps)],
                        env=env, capture_output=True, text=True, timeout=30,
                    )
                    self.assertEqual(r_ins.returncode, 0, r_ins.stdout + r_ins.stderr)
                    receipt = apps / ".flux-placement-receipt.json"
                    self.assertTrue(receipt.is_file())
                    data = json.loads(receipt.read_text(encoding="utf-8"))
                    self.assertEqual(data["schema_version"], 2)
                    # Verify JSON target is single-encoded UTF-8 matching actual directory path!
                    self.assertEqual(os.path.realpath(os.path.dirname(data["target"])), os.path.realpath(str(apps)))
                    self.assertEqual(os.path.basename(data["target"]), "FluxMarkdown.app")
                    self.assertNotIn("Ã", data["target"], "B-F07: Receipt JSON must NOT double-encode UTF-8")

                    # Strip _CodeSignature from the installed bundle (leaving FluxMarkdown.app's
                    # directory inode untouched) so `/usr/bin/codesign --verify --deep --strict`
                    # fails; successful uninstall proves direct placement-receipt matching without fallback!
                    sig_dir = apps / "FluxMarkdown.app/Contents/_CodeSignature"
                    if sig_dir.exists():
                        shutil.rmtree(sig_dir)
                    r_un = subprocess.run(
                        ["/bin/bash", str(installer), "--uninstall", "--appdir", str(apps)],
                        env=env, capture_output=True, text=True, timeout=20,
                    )
                    self.assertEqual(r_un.returncode, 0, f"B-F07 ({label}): direct placement uninstall failed: {r_un.stderr}")
                    self.assertFalse((apps / "FluxMarkdown.app").exists())
                    self.assertFalse(receipt.exists())

        # Legacy schema_version=1 double-encoded receipt compatibility check (unsigned bundle + exact inode!)
        with tempfile.TemporaryDirectory(prefix="flux-r60-bf07-legacy-") as td:
            tmp = Path(td)
            apps = tmp / "Apps Café Legacy"
            apps.mkdir()
            installed = _make_disposable_app(apps / "FluxMarkdown.app", marker="legacy")
            st = os.lstat(installed)
            obj_id = f"{st.st_dev}:{st.st_ino}"
            # Simulate pre-fix Perl Latin-1-as-UTF-8 double-encoded target in schema_version=1 receipt
            legacy_target_str = str(installed).encode("utf-8").decode("latin-1")
            (apps / ".flux-placement-receipt.json").write_text(
                json.dumps({
                    "schema_version": 1,
                    "bundle_identifier": "com.xykong.Markdown",
                    "target": legacy_target_str,
                    "installed_object_id": obj_id,
                    "bundle_version": "999",
                    "short_version": "1.66",
                    "user_uid": str(os.getuid()),
                }) + "\n",
                encoding="utf-8",
            )
            r_leg = subprocess.run(
                ["/bin/bash", str(installer), "--uninstall", "--appdir", str(apps)],
                env=_clean_env(), capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_leg.returncode, 0, f"B-F07 legacy schema-1 receipt must still match exact inode: {r_leg.stderr}")
            self.assertFalse(installed.exists())

    # ------------------------------------------------------------------
    # B-F08 & B-F09 (P2): Benchmark common lock across TMPDIRs, fail-closed rollback, and JS lock hardening
    # ------------------------------------------------------------------
    def test_bf08_bf09_benchmark_lock_and_fail_closed_rollback(self):
        js_code = f"""
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {{ saveBenchmarkReportAtomic, fsyncDirectorySync }} from {json.dumps((ROOT / "benchmark/js-bench/bench.mjs").as_uri())};

const root = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r60-js-'));
const resultsDir = path.join(root, 'results');
fs.mkdirSync(resultsDir);
try {{
  // 1. B-F08: Pause A after ownership check while B replaces latest -> B survives for BOTH initial states!
  for (const hadPrior of [true, false]) {{
    const latest = path.join(resultsDir, 'js-bench-latest.json');
    if (hadPrior) {{
      saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:00:00Z' }}, results: [{{ fixture: 'prior.md' }}] }});
    }} else if (fs.existsSync(latest)) {{
      fs.unlinkSync(latest);
    }}
    const bPayload = JSON.stringify({{ meta: {{ timestamp: '2026-12-30T00:02:00Z' }}, results: [{{ fixture: 'writer-B.md' }}] }});
    let syncs = 0;
    let errCaught = null;
    try {{
      saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:01:00Z' }}, results: [{{ fixture: 'writer-A.md' }}] }}, {{
        fsyncDirSync: (d) => {{
          syncs += 1;
          if (syncs === 2) throw Object.assign(new Error('EIO sync A'), {{ code: 'EIO' }});
          fsyncDirectorySync(d);
        }},
        afterRollbackOwnershipCheck: (lp) => {{
          const tmpB = path.join(resultsDir, '.b-race.tmp');
          fs.writeFileSync(tmpB, bPayload);
          fs.renameSync(tmpB, lp);
        }},
      }});
    }} catch (e) {{ errCaught = e; }}
    assert.ok(errCaught && errCaught.interveningWriterPreserved, `B-F08 race (hadPrior=${{hadPrior}}) must preserve B`);
    assert.strictEqual(fs.readFileSync(latest, 'utf8'), bPayload, `B-F08 race (hadPrior=${{hadPrior}}) Writer B bytes must survive`);
  }}

  // 2. B-F08: Live lstat EIO during rollback fails closed for BOTH initial states!
  for (const hadPrior of [true, false]) {{
    const latest = path.join(resultsDir, 'js-bench-latest.json');
    if (hadPrior) {{
      saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:03:00Z' }}, results: [{{ fixture: 'prior2.md' }}] }});
    }} else if (fs.existsSync(latest)) {{
      fs.unlinkSync(latest);
    }}
    let syncs = 0;
    let inCatch = false;
    let errCaught = null;
    try {{
      saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:04:00Z' }}, results: [{{ fixture: 'live-eio.md' }}] }}, {{
        fsyncDirSync: (d) => {{
          syncs += 1;
          if (syncs === 2) {{
            inCatch = true;
            throw Object.assign(new Error('EIO sync'), {{ code: 'EIO' }});
          }}
          fsyncDirectorySync(d);
        }},
        lstatSync: (p) => {{
          if (inCatch && String(p) === latest) {{
            throw Object.assign(new Error('EIO lstat live'), {{ code: 'EIO' }});
          }}
          return fs.lstatSync(p);
        }},
      }});
    }} catch (e) {{ errCaught = e; }}
    assert.ok(errCaught && errCaught.interveningWriterPreserved && errCaught.liveIdentityUnreadable);
    assert.ok(fs.existsSync(latest), `B-F08 lstat EIO (hadPrior=${{hadPrior}}) must NOT unlink or clobber latest`);
  }}

  // 3. B-F09: Interruption before PID write leaves NO lockfile; short writes succeed; aged empty lock recovers;
  //           dead-PID EACCES unlink respects monotonic deadline; active owner is never disturbed!
  const lockDir = path.join(root, 'locks');
  fs.mkdirSync(lockDir);
  // 3a. Failure before PID write -> zero lockfile published at latestLockPath!
  assert.throws(() => saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:05:00Z' }}, results: [] }}, {{
    lockDir,
    lockWriteSync: () => {{ throw Object.assign(new Error('interrupted before PID write'), {{ code: 'EIO' }}); }},
  }}), /interrupted before PID write/);
  assert.deepStrictEqual(fs.readdirSync(lockDir), [], 'B-F09: Interrupted lock staging must leave no lock or temp files');

  // 3b. Short write (1 byte per writeSync) writes complete PID and succeeds!
  let shortCalls = 0;
  saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:06:00Z' }}, results: [] }}, {{
    lockDir,
    lockWriteSync: (fd, buf, offset, len) => {{
      shortCalls += 1;
      return fs.writeSync(fd, buf, offset, Math.min(1, len));
    }},
  }});
  assert.ok(shortCalls > 1, 'B-F09: Short-write loop must handle multi-call partial writes');

  // 3c. Aged 0-byte empty lockfile is reclaimed cleanly!
  // Determine lock filename by triggering a quick inspect via lockLinkSync.
  let observedLockPath = null;
  saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:07:00Z' }}, results: [] }}, {{
    lockDir,
    lockLinkSync: (src, dst) => {{ observedLockPath = dst; return fs.linkSync(src, dst); }},
  }});
  assert.ok(observedLockPath);
  fs.writeFileSync(observedLockPath, '');
  const past = new Date(Date.now() - 5000);
  fs.utimesSync(observedLockPath, past, past);
  saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:08:00Z' }}, results: [] }}, {{
    lockDir,
    emptyLockGraceMs: 250,
  }});
  assert.ok(!fs.existsSync(observedLockPath), 'B-F09: Reclaimed empty lock must be cleaned up on exit');

  // 3d. Dead PID with persistent EACCES on unlink must stop at monotonic deadline instead of spinning!
  fs.writeFileSync(observedLockPath, '999999\\n');
  let vNow = 1000;
  let linkAttempts = 0;
  assert.throws(() => saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:09:00Z' }}, results: [] }}, {{
    lockDir,
    lockTimeoutMs: 50,
    monotonicNow: () => vNow,
    sleepMs: (ms) => {{ vNow += ms; }},
    killProcess: () => {{ throw Object.assign(new Error('ESRCH'), {{ code: 'ESRCH' }}); }},
    lockLinkSync: (src, dst) => {{
      linkAttempts += 1;
      return fs.linkSync(src, dst);
    }},
    lockUnlinkSync: (p) => {{
      if (p === observedLockPath) throw Object.assign(new Error('EACCES'), {{ code: 'EACCES' }});
      return fs.unlinkSync(p);
    }},
  }}), /Timed out waiting for latest benchmark report lock/);
  assert.ok(linkAttempts <= 10, `B-F09: Persistent unlink EACCES must respect monotonic deadline, got ${{linkAttempts}} attempts`);

  // 3e. Active owner lock MUST NOT be unlinked!
  fs.writeFileSync(observedLockPath, `${{process.pid}}\\n`);
  let unlinkedActive = false;
  let vNow2 = 0;
  assert.throws(() => saveBenchmarkReportAtomic(resultsDir, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:10:00Z' }}, results: [] }}, {{
    lockDir,
    lockTimeoutMs: 30,
    monotonicNow: () => vNow2,
    sleepMs: (ms) => {{ vNow2 += ms; }},
    lockUnlinkSync: (p) => {{
      if (p === observedLockPath) unlinkedActive = true;
      return fs.unlinkSync(p);
    }},
  }}), /Timed out waiting for latest benchmark report lock/);
  assert.strictEqual(unlinkedActive, false, 'B-F09: Active owner lock must NEVER be unlinked');
  fs.unlinkSync(observedLockPath);
}} finally {{
  fs.rmSync(root, {{ recursive: true, force: true }});
}}
"""
        r_js = subprocess.run(["node", "--input-type=module", "-e", js_code], env=_clean_env(), capture_output=True, text=True, timeout=25)
        self.assertEqual(r_js.returncode, 0, r_js.stdout + r_js.stderr)

        # Verify common lock path is IDENTICAL across two completely different TMPDIRs (JS + QL)!
        with tempfile.TemporaryDirectory(prefix="flux-r60-tmpdir-") as td:
            root = Path(td)
            res_dir = root / "results"
            res_dir.mkdir()
            t1, t2 = root / "tmp1", root / "tmp2"
            t1.mkdir(); t2.mkdir()
            probe_js = f"""
import fs from 'node:fs';
import {{ saveBenchmarkReportAtomic }} from {json.dumps((ROOT / "benchmark/js-bench/bench.mjs").as_uri())};
saveBenchmarkReportAtomic({json.dumps(str(res_dir))}, 'js-bench', {{ meta: {{ timestamp: '2026-12-30T00:11:00Z' }}, results: [] }}, {{
  lockLinkSync: (s, d) => {{ console.log(d); return fs.linkSync(s, d); }}
}});
"""
            p1 = subprocess.run(["node", "--input-type=module", "-e", probe_js], env=_clean_env(TMPDIR=str(t1)), capture_output=True, text=True, check=True)
            p2 = subprocess.run(["node", "--input-type=module", "-e", probe_js], env=_clean_env(TMPDIR=str(t2)), capture_output=True, text=True, check=True)
            self.assertEqual(p1.stdout.strip(), p2.stdout.strip(), "B-F08 JS: Different TMPDIRs must resolve to identical lockfile")
            self.assertNotIn(str(t1), p1.stdout.strip())
            self.assertNotIn(str(t2), p2.stdout.strip())

            # QL writer: live-stat EIO fails closed & common lock across TMPDIRs!
            ql_src = (ROOT / "benchmark/ql-bench/ql-bench.sh").read_text(encoding="utf-8")
            marker = 'python3 - "$RESULTS_DIR" "$TIMESTAMP" "$LATEST_FILE" "$BENCH_RUNS" "${fixture_row_files[@]}" <<\'PYEOF\'\n'
            s_idx = ql_src.index(marker) + len(marker)
            e_idx = ql_src.index("\nPYEOF\n", s_idx)
            writer_py = ql_src[s_idx:e_idx]
            w_script = root / "ql_w.py"
            w_script.write_text(writer_py + "\n", encoding="utf-8")
            row = root / "row.json"
            row.write_text(json.dumps({"fixture": "01.md", "size_kb": 1, "cold": {"n": 1, "median": 10.0, "p95": 10.0}, "warm": {"n": 1, "median": 5.0, "p95": 5.0}}), encoding="utf-8")
            latest = res_dir / "ql-bench-latest.json"

            site = root / "site"
            site.mkdir()
            (site / "sitecustomize.py").write_text(
                "import errno, os, stat\n"
                "_real_fsync = os.fsync\n"
                "_real_lstat = os.lstat\n"
                "_real_open = os.open\n"
                "_real_rename = os.rename\n"
                "_dir_syncs = 0\n"
                "_in_rollback = False\n"
                "class _WrapOpen:\n"
                "    def __call__(self, path, flags, *args, **kwargs):\n"
                "        if 'flux-bench-lock-' in str(path) and os.environ.get('QL_LOG_LOCK'):\n"
                "            with open(os.environ['QL_LOG_LOCK'], 'w', encoding='utf-8') as f: f.write(str(path))\n"
                "        return _real_open(path, flags, *args, **kwargs)\n"
                "class _WrapFsync:\n"
                "    def __call__(self, fd):\n"
                "        global _dir_syncs, _in_rollback\n"
                "        if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                "            _dir_syncs += 1\n"
                "            if os.environ.get('QL_FAIL_EIO') == '1' and _dir_syncs == 2:\n"
                "                _in_rollback = True\n"
                "                raise OSError(errno.EIO, 'injected sync EIO')\n"
                "            if os.environ.get('QL_RACE_AFTER_CHECK') == '1' and _dir_syncs == 2:\n"
                "                _in_rollback = True\n"
                "                raise OSError(errno.EIO, 'injected sync EIO for race')\n"
                "        return _real_fsync(fd)\n"
                "class _WrapLstat:\n"
                "    def __call__(self, path, *args, **kwargs):\n"
                "        if _in_rollback and os.environ.get('QL_FAIL_EIO') == '1' and str(path) == os.environ.get('QL_LATEST'):\n"
                "            raise OSError(errno.EIO, 'injected lstat EIO')\n"
                "        return _real_lstat(path, *args, **kwargs)\n"
                "class _WrapRename:\n"
                "    def __call__(self, src, dst, *args, **kwargs):\n"
                "        if _in_rollback and os.environ.get('QL_RACE_AFTER_CHECK') == '1' and str(src) == os.environ.get('QL_LATEST') and '.q.' in str(dst):\n"
                "            # Writer B replaces latest right before A quarantines latest -> A must preserve B!\n"
                "            btmp = str(src) + '.writerB.tmp'\n"
                "            with open(btmp, 'wb') as f: f.write(b'{\"writer\":\"QL-B\"}\\n')\n"
                "            os.replace(btmp, str(src))\n"
                "        return _real_rename(src, dst, *args, **kwargs)\n"
                "os.open = _WrapOpen()\n"
                "os.fsync = _WrapFsync()\n"
                "os.lstat = _WrapLstat()\n"
                "os.rename = _WrapRename()\n",
                encoding="utf-8",
            )
            log1, log2 = root / "lock1.txt", root / "lock2.txt"
            subprocess.run([sys.executable, "-B", str(w_script), str(res_dir), "2026-12-30_00-01-00", str(latest), "1", str(row)],
                           env=_clean_env(PYTHONPATH=str(site), TMPDIR=str(t1), QL_LOG_LOCK=str(log1)), check=True, capture_output=True)
            subprocess.run([sys.executable, "-B", str(w_script), str(res_dir), "2026-12-30_00-02-00", str(latest), "1", str(row)],
                           env=_clean_env(PYTHONPATH=str(site), TMPDIR=str(t2), QL_LOG_LOCK=str(log2)), check=True, capture_output=True)
            self.assertEqual(log1.read_text(), log2.read_text(), "B-F08 QL: Different TMPDIRs must share identical lockfile")

            for drop_first in (False, True):
                if drop_first and latest.exists():
                    latest.unlink()
                r_eio = subprocess.run(
                    [sys.executable, "-B", str(w_script), str(res_dir), "2026-12-30_00-03-00", str(latest), "1", str(row)],
                    env=_clean_env(PYTHONPATH=str(site), QL_FAIL_EIO="1", QL_LATEST=str(latest)),
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r_eio.returncode, 0)
                self.assertTrue(latest.is_file(), f"B-F08 QL (drop_first={drop_first}): lstat EIO must fail closed and preserve live latest")

            for drop_first in (False, True):
                if drop_first and latest.exists():
                    latest.unlink()
                r_race = subprocess.run(
                    [sys.executable, "-B", str(w_script), str(res_dir), "2026-12-30_00-04-00", str(latest), "1", str(row)],
                    env=_clean_env(PYTHONPATH=str(site), QL_RACE_AFTER_CHECK="1", QL_LATEST=str(latest)),
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r_race.returncode, 0)
                self.assertEqual(latest.read_text(encoding="utf-8"), '{"writer":"QL-B"}\n',
                                 f"B-F08 QL race (drop_first={drop_first}): Writer B arriving after ownership check must survive")

    # ------------------------------------------------------------------
    # B-F13 (P3): test-recent-document-history.sh labels mock vs live backend accurately
    # ------------------------------------------------------------------
    def test_bf13_recent_document_history_distinguishes_mock_vs_live_messages(self):
        script = ROOT / "scripts/test-recent-document-history.sh"
        with tempfile.TemporaryDirectory(prefix="flux-r60-bf13-") as td:
            tmp = Path(td)
            # Lightweight stub probe binary matching expected recent-count protocol without touching live services!
            stub = tmp / "stub-probe"
            stub.write_text(
                "#!/bin/sh\n"
                "case \"$*\" in\n"
                "  *--clear*) echo 'recent-count=0' ;;\n"
                "  *--system-only*--add*) echo 'recent-count=1' ;;\n"
                "  *--system-only*)\n"
                "    # Simulate version-2 loss by reading CFBundleVersion from Info.plist next to executable\n"
                "    ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \"$(dirname \"$0\")/../Info.plist\" 2>/dev/null || echo 1)\n"
                "    if [ \"$ver\" = \"2\" ]; then echo 'recent-count=0'; else echo 'recent-count=1'; fi ;;\n"
                "  *)\n"
                "    ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' \"$(dirname \"$0\")/../Info.plist\" 2>/dev/null || echo 1)\n"
                "    if [ \"$ver\" = \"3\" ]; then echo 'recent-count=0'; else echo 'recent-count=1'; fi ;;\n"
                "esac\n",
                encoding="utf-8",
            )
            stub.chmod(0o755)
            r_mock = subprocess.run(
                ["/bin/bash", str(script)],
                env=_clean_env(FLUX_RECENT_DOC_PROBE_BIN=str(stub)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_mock.returncode, 0, r_mock.stdout + r_mock.stderr)
            self.assertIn("PASS [backend=mock] simulated system history loss via mock store", r_mock.stdout)
            self.assertNotIn("reproduced system history loss", r_mock.stdout)

            r_live = subprocess.run(
                ["/bin/bash", str(script)],
                env=_clean_env(FLUX_RECENT_DOC_PROBE_BIN=str(stub), FLUX_RECENT_DOC_LIVE_SYSTEM="1"),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_live.returncode, 0, r_live.stdout + r_live.stderr)
            self.assertIn("PASS [backend=live] reproduced system history loss", r_live.stdout)
            self.assertNotIn("simulated system history loss", r_live.stdout)

    # ------------------------------------------------------------------
    # B-F15 (P3): Upstream watch doc covers mandatory first manual baseline init
    # ------------------------------------------------------------------
    def test_bf15_upstream_watch_doc_and_first_run_baseline_contract(self):
        doc = (ROOT / "docs/automation/FEISHU_GITHUB_NOTIFICATIONS.md").read_text(encoding="utf-8")
        self.assertIn("workflow_dispatch", doc)
        self.assertIn("initialize_baseline=true", doc)
        self.assertIn("resolve_pending=none", doc)

        js_probe = f"""
import assert from 'node:assert/strict';
import {{ createRequire }} from 'node:module';
const require = createRequire(import.meta.url);
const {{ prepareNextDelivery }} = require({json.dumps(str(ROOT / "scripts/feishu-upstream-watch.cjs"))});
const issue = {{ number: 5412, title: 'App', state: 'open', labels: [], html_url: 'https://github.com/x/y/issues/5412', body: '' }};
let savesSched = 0;
assert.throws(
  () => prepareNextDelivery({{}}, issue, [], () => {{ savesSched += 1; }}, {{ allowBaselineInit: false, minGeneration: 0 }}),
  /state|baseline|missing/i
);
assert.strictEqual(savesSched, 0);
let savesManual = 0;
const stateManual = {{}};
prepareNextDelivery(stateManual, issue, [], () => {{ savesManual += 1; }}, {{ allowBaselineInit: true, minGeneration: 0 }});
assert.strictEqual(savesManual, 1);
assert.strictEqual(stateManual.generation, 1);
"""
        r = subprocess.run(["node", "--input-type=module", "-e", js_probe], env=_clean_env(), capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # ------------------------------------------------------------------
    # B-F16 (P3): parse-reuse.cjs preserves paired sample order & uses nearest-rank p50
    # ------------------------------------------------------------------
    def test_bf16_parse_reuse_preserves_sample_order_and_uses_nearest_rank_p50(self):
        js_probe = f"""
import assert from 'node:assert/strict';
import {{ createRequire }} from 'node:module';
const require = createRequire(import.meta.url);
const {{ nearestRankP50, summarizeParseReuseSamples }} = require({json.dumps(str(ROOT / "benchmark/parse-reuse.cjs"))});
const desc = Array.from({{ length: 30 }}, (_, i) => 30 - i);
const asc = Array.from({{ length: 30 }}, (_, i) => i + 1);
const samples = {{ doubleParse: [...desc], singleParse: [...asc] }};
const medians = summarizeParseReuseSamples(samples);
assert.deepStrictEqual(samples.doubleParse, desc, 'B-F16: Raw doubleParse sample order must NOT be mutated');
assert.deepStrictEqual(samples.singleParse, asc, 'B-F16: Raw singleParse sample order must NOT be mutated');
assert.strictEqual(medians.doubleParse, 15, 'B-F16: Nearest-rank p50 of 1..30 must be 15 (matching bench.mjs)');
assert.strictEqual(medians.singleParse, 15);
assert.strictEqual(nearestRankP50([10, 20]), 10);
"""
        r = subprocess.run(["node", "--input-type=module", "-e", js_probe], env=_clean_env(), capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
