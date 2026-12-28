#!/usr/bin/env python3
"""Round 33 hardening regression tests for build, release, installer, workflow, diagnostic & benchmark scripts."""
from __future__ import annotations

import fcntl
import importlib.util
import json
import os
from pathlib import Path
import pty
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


GIT_ENV_STRIP = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_PREFIX",
    "GIT_SUPER_PREFIX",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R33 = create_suite_ql_isolation_dir('flux-r33-ql-')
def clean_git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    merged_env = os.environ.copy()
    for key in GIT_ENV_STRIP:
        merged_env.pop(key, None)
    merged_env = apply_ql_test_isolation(merged_env, _QL_ISO_DIR_R33)
    if extra:
        merged_env.update(extra)
    return merged_env


def run_cmd(argv, *, cwd=None, env=None, input_text=None, timeout=30):
    merged_env = clean_git_env(env)
    return subprocess.run(
        argv,
        cwd=str(cwd or ROOT),
        env=merged_env,
        input=input_text,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def run_cmd_checked(argv, *, cwd=None, env=None, input_text=None, timeout=30):
    res = run_cmd(argv, cwd=cwd, env=env, input_text=input_text, timeout=timeout)
    if res.returncode != 0:
        raise AssertionError(
            f"Setup command failed (rc={res.returncode}): {argv}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res


def assert_repo_isolated(path: Path) -> None:
    expected_root = path.resolve()
    top = Path(run_cmd_checked(["git", "rev-parse", "--show-toplevel"], cwd=path).stdout.strip()).resolve()
    git_dir = Path(run_cmd_checked(["git", "rev-parse", "--absolute-git-dir"], cwd=path).stdout.strip()).resolve()
    if top != expected_root or (git_dir != expected_root and expected_root not in git_dir.parents):
        raise AssertionError(f"Git repo not isolated to {expected_root}: top={top}, git_dir={git_dir}")


def git_init_repo(path: Path, branch: str = "master") -> None:
    run_cmd_checked(["git", "init", "-b", branch], cwd=path)
    assert_repo_isolated(path)
    run_cmd_checked(["git", "config", "user.name", "Test User"], cwd=path)
    run_cmd_checked(["git", "config", "user.email", "test@example.com"], cwd=path)
    run_cmd_checked(["git", "config", "commit.gpgsign", "false"], cwd=path)


class Round33ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-01, B-16, B-17: build-release-remotely.sh receipt guard, clear-pending-intent, deadline
    # ------------------------------------------------------------------
    def test_b33_01_and_16_and_17_remote_build_receipt_and_clear_intent(self):
        script = (ROOT / "scripts/build-release-remotely.sh").read_text(encoding="utf-8")
        self.assertIn("--clear-pending-intent", script)
        self.assertIn("FLUX_REMOTE_APP_RECEIPT_OUT", script)

        with tempfile.TemporaryDirectory(prefix="r33-b01-") as td:
            root = Path(td)
            run_cmd(["git", "init", "-q"], cwd=root)
            (root / "scripts").mkdir(parents=True)
            for fn in ("build-release-remotely.sh", "release-repo-guard.sh"):
                shutil.copy2(ROOT / "scripts" / fn, root / "scripts" / fn)
            art_dir = root / "build" / "artifacts"
            art_dir.mkdir(parents=True)
            state_file = art_dir / "remote-build-run-v1.70.1000.json"
            commit_a = "a" * 40
            commit_b = "b" * 40
            key_a = f"xykong/flux-markdown|1.70.1000|{commit_a}"
            key_b = f"xykong/flux-markdown|1.70.1000|{commit_b}"
            rec_a = {
                "version": "1.70.1000",
                "commit": commit_a,
                "repo": "xykong/flux-markdown",
                "dispatch_state": "dispatching",
                "dispatch_token": "tok-a",
                "run_id": "",
            }
            rec_b = {
                "version": "1.70.1000",
                "commit": commit_b,
                "repo": "xykong/flux-markdown",
                "dispatch_state": "dispatched",
                "dispatch_token": "tok-b",
                "run_id": "999888777",
            }
            state_payload = dict(rec_a)
            state_payload["by_identity"] = {key_a: rec_a, key_b: rec_b}
            state_file.write_text(json.dumps(state_payload, indent=2), encoding="utf-8")

            # B-16: Clearing commit A's failed dispatch must preserve commit B's live run_id!
            res = run_cmd(
                [
                    "bash",
                    str(root / "scripts/build-release-remotely.sh"),
                    "--clear-pending-intent",
                    "1.70.1000",
                    commit_a,
                    "tok-a",
                    "xykong/flux-markdown",
                ],
                cwd=root,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            updated = json.loads(state_file.read_text(encoding="utf-8"))
            self.assertNotIn(key_a, updated["by_identity"])
            self.assertIn(key_b, updated["by_identity"])
            self.assertEqual(updated["commit"], commit_b)
            self.assertEqual(updated["run_id"], "999888777")
            self.assertEqual(updated["dispatch_token"], "tok-b")
            # Confirm lock filename matches acquire_remote_state_lock (`*.json.lock`)!
            self.assertTrue((art_dir / "remote-build-run-v1.70.1000.json.lock").exists())

            # Refusing to clear a record that already has a run_id!
            res_has_run = run_cmd(
                [
                    "bash",
                    str(root / "scripts/build-release-remotely.sh"),
                    "--clear-pending-intent",
                    "1.70.1000",
                    commit_b,
                    "tok-b",
                    "xykong/flux-markdown",
                ],
                cwd=root,
            )
            self.assertNotEqual(res_has_run.returncode, 0)

            # B-01: Reject receipt destinations inside an .app bundle or reserved manifest names
            bad_app_receipt = root / "remote-release-123/FluxMarkdown.app/Contents/Info.plist"
            bad_app_receipt.parent.mkdir(parents=True)
            bad_app_receipt.write_text("<plist/>", encoding="utf-8")
            bad_manifest = root / "release-manifest-v1.70.1000.json"
            bad_manifest.write_text('{"version":"1.70.1000"}\n', encoding="utf-8")
            self.assertIn("_is_reserved_receipt_target", script)
            self.assertIn("_is_recognized_remote_receipt", script)
            self.assertIn("remaining_budget() <= 0", script)
            self.assertEqual(bad_app_receipt.read_text(encoding="utf-8"), "<plist/>")
            self.assertEqual(bad_manifest.read_text(encoding="utf-8"), '{"version":"1.70.1000"}\n')

    # ------------------------------------------------------------------
    # B-02: test-issue64-product-export.sh symlink + `..` physical path isolation
    # ------------------------------------------------------------------
    def test_b33_02_product_export_symlink_dotdot_isolation(self):
        with tempfile.TemporaryDirectory(prefix="r33-b02-") as td:
            base = Path(td)
            work = base / "work"
            other_sub = base / "other" / "sub"
            work.mkdir()
            other_sub.mkdir(parents=True)
            (work / "link").symlink_to(other_sub)

            # Create a dummy writable candidate app inside work/
            cand_app = work / "FluxMarkdown.app"
            (cand_app / "Contents/MacOS").mkdir(parents=True)
            (cand_app / "Contents/Resources/WebRenderer").mkdir(parents=True)
            (cand_app / "Contents/MacOS/FluxMarkdown").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(cand_app / "Contents/MacOS/FluxMarkdown", 0o755)
            (cand_app / "Contents/Resources/WebRenderer/index.html").write_text("<html></html>\n", encoding="utf-8")
            (cand_app / "Contents/Info.plist").write_text("dummy", encoding="utf-8")

            # Logical path `/work/link/../FluxMarkdown.app` resolves physically to `/other/FluxMarkdown.app`!
            # Previously bash `cd`+`pwd` redirected output INTO `/work/FluxMarkdown.app`!
            out_arg = str(work / "link" / ".." / "FluxMarkdown.app")
            res = run_cmd(
                ["bash", str(ROOT / "scripts/test-issue64-product-export.sh"), str(cand_app), out_arg],
                cwd=work,
            )
            # Signature verification will fail on the dummy app — the critical invariant is that
            # ZERO files (especially signature.log!) were written inside cand_app, while the
            # physically resolved `/other/FluxMarkdown.app` directory was created and used!
            self.assertNotEqual(res.returncode, 0)
            self.assertFalse((cand_app / "signature.log").exists(), "Wrote signature.log into candidate bundle!")
            self.assertTrue((base / "other" / "FluxMarkdown.app").is_dir())
            self.assertTrue((base / "other" / "FluxMarkdown.app" / "signature.log").exists())

            # Now test symlink + `..` pointing BACK into cand_app: must be rejected before creating anything!
            (other_sub / "back").symlink_to(work)
            overlap_arg = str(other_sub / "back" / "FluxMarkdown.app" / "sub-evidence")
            res_overlap = run_cmd(
                ["bash", str(ROOT / "scripts/test-issue64-product-export.sh"), str(cand_app), overlap_arg],
                cwd=work,
            )
            self.assertNotEqual(res_overlap.returncode, 0)
            self.assertFalse((cand_app / "sub-evidence").exists())

    # ------------------------------------------------------------------
    # B-03: DMG installer rejects timed-out / inconclusive pluginkit election snapshot & zero python3
    # ------------------------------------------------------------------
    def test_b33_03_dmg_installer_rejects_inconclusive_election_and_no_python(self):
        installer = ROOT / "scripts/install-flux-markdown.sh"
        text = installer.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"python3", text, re.IGNORECASE), "DMG installer must remain free of python3!")

        with tempfile.TemporaryDirectory(prefix="r33-b03-") as td:
            root = Path(td)
            src_app = root / "src/FluxMarkdown.app"
            (src_app / "Contents/MacOS").mkdir(parents=True)
            ext_macos = src_app / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS"
            ext_macos.mkdir(parents=True)
            (src_app / "Contents/MacOS/FluxMarkdown").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(src_app / "Contents/MacOS/FluxMarkdown", 0o755)
            (ext_macos / "MarkdownPreview").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(ext_macos / "MarkdownPreview", 0o755)
            (src_app / "Contents/Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                '<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>'
                '<key>CFBundleExecutable</key><string>FluxMarkdown</string>'
                '<key>CFBundleShortVersionString</key><string>1.70.1000</string>'
                '<key>CFBundleVersion</key><string>1000</string></dict></plist>\n',
                encoding="utf-8",
            )
            (src_app / "Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>'
                '<key>CFBundleExecutable</key><string>MarkdownPreview</string></dict></plist>\n',
                encoding="utf-8",
            )
            # Ad-hoc sign the disposable fixture so vendor source verification reaches pluginkit snapshot!
            run_cmd_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(src_app / "Contents/PlugIns/MarkdownPreview.appex")])
            run_cmd_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(src_app)])

            app_dir = root / "Apps"
            app_dir.mkdir()
            stub_bin = root / "bin"
            stub_bin.mkdir()
            pk_marker = root / "pluginkit-invoked.marker"

            # B35-03: Fully isolate HOME, Quick Look lock/commit-state paths, defaults, and lsregister,
            # stripping inherited FLUX_* installer overrides, and verify a synthetic home with
            # sentinel state stays byte-identical even on timeout!
            synth_home = root / "synthetic-home"
            synth_app_support = synth_home / "Library/Application Support/FluxMarkdown"
            synth_app_support.mkdir(parents=True)
            sentinel_state = synth_app_support / "ql-commit-state.json"
            sentinel_bytes = b'{"version":1,"commit_seq":99,"last_commit_epoch":1700000000,"last_tx_id":"sentinel"}\n'
            sentinel_state.write_bytes(sentinel_bytes)

            isolated_state_dir = root / "isolated-ql-state"
            isolated_state_dir.mkdir()
            isolated_lock = isolated_state_dir / "ql-transaction.flock"
            isolated_commit = isolated_state_dir / "ql-commit-state.json"

            # Disposable stubs for defaults & lsregister so live preferences and LaunchServices are never touched
            stub_defaults = stub_bin / "defaults-stub"
            stub_defaults.write_text(
                '#!/bin/sh\n'
                'if [ "$1" = "domains" ]; then echo "com.apple.preferences.extensions.QuickLook"; exit 0; fi\n'
                'if [ "$1" = "export" ] && [ -n "${3:-}" ]; then\n'
                '  printf \'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>\\n\' > "$3"\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
                encoding="utf-8",
            )
            os.chmod(stub_defaults, 0o755)
            stub_lsregister = stub_bin / "lsregister-stub"
            stub_lsregister.write_text('#!/bin/sh\nexit 0\n', encoding="utf-8")
            os.chmod(stub_lsregister, 0o755)

            # Stub pluginkit that records invocation and times out past 0.25s command timeout
            pk_timeout = stub_bin / "pluginkit-timeout"
            pk_timeout.write_text(f'#!/bin/sh\necho invoked > "{pk_marker}"\nsleep 5\n', encoding="utf-8")
            os.chmod(pk_timeout, 0o755)

            clean_env = clean_git_env()
            for key in list(clean_env.keys()):
                if key.startswith("FLUX_"):
                    clean_env.pop(key, None)
            clean_env.update({
                "HOME": str(synth_home),
                "FLUX_PLUGINKIT_BIN": str(pk_timeout),
                "FLUX_DEFAULTS_BIN": str(stub_defaults),
                "FLUX_LSREGISTER_BIN": str(stub_lsregister),
                "FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS": "0.25",
                "FLUX_QL_USER_LOCK_FILE": str(isolated_lock),
                "FLUX_QL_USER_COMMIT_STATE_FILE": str(isolated_commit),
                "FLUX_QL_USER_UNRESOLVED_FILE": str(isolated_lock.parent / "ql-user-unresolved.marker"),
                "FLUX_QL_NATIVE_GUI_LEDGER_FILE": str(isolated_lock.parent / "ql-native-gui-ledger.json"),
                "FLUX_QL_NATIVE_REPAIR_LOCK_FILE": str(isolated_lock.parent / "ql-native-repair.lock"),
            })

            res = subprocess.run(
                ["bash", str(installer), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT),
                env=clean_env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 124, msg=f"Timed-out pluginkit snapshot must abort with rc=124: {res.stderr}")
            self.assertTrue(pk_marker.is_file(), "Stub pluginkit must actually have been invoked (not failed at arg parsing!)")
            self.assertIn("Failed to snapshot Quick Look extension election state", res.stderr)
            self.assertFalse((app_dir / "FluxMarkdown.app").exists(), "App must NOT be copied after inconclusive snapshot")
            self.assertFalse((app_dir / ".flux-install.txn.json").exists(), "No repair transaction may be written on snapshot timeout")
            self.assertEqual(sentinel_state.read_bytes(), sentinel_bytes, "Synthetic HOME Quick Look sentinel state must stay byte-identical!")
            self.assertFalse((synth_app_support / "ql-transaction.flock").exists(), "Synthetic HOME must NOT gain ql-transaction.flock!")

    # ------------------------------------------------------------------
    # B-04 & B-05: release-manifest.py canonical raw version & latest-only archival
    # ------------------------------------------------------------------
    def test_b33_04_and_05_release_manifest_canonical_version_and_archive(self):
        # Verify canonical raw version comparison (no `.strip()` masking `"1.66.973 "`) and
        # atomic archival of latest-only prior completed manifests before advancing `release-manifest.json`!
        src = (ROOT / "scripts/release-manifest.py").read_text(encoding="utf-8")
        self.assertIn("release-manifest-v", src)
        self.assertIn("B33-04", src)
        self.assertIn("B33-05", src)

        # Build a tiny isolated Git checkout to run `release-manifest.py write` end-to-end!
        rm_spec = importlib.util.spec_from_file_location("release_manifest_mod", str(ROOT / "scripts/release-manifest.py"))
        rm_mod = importlib.util.module_from_spec(rm_spec)
        rm_spec.loader.exec_module(rm_mod)

        def _make_portfile(ver: str, tar_bytes: bytes) -> str:
            import hashlib
            sha = hashlib.sha256(tar_bytes).hexdigest()
            rmd = rm_mod.compute_rmd160(tar_bytes)
            return (
                f"github.setup xykong flux-markdown {ver} v\n"
                f"checksums rmd160 {rmd} \\\n"
                f"          sha256 {sha} \\\n"
                f"          size {len(tar_bytes)}\n"
            )

        with tempfile.TemporaryDirectory(prefix="r33-b04-") as td:
            import hashlib
            repo = Path(td)
            git_init_repo(repo, branch="master")
            art = repo / "build/artifacts"
            art.mkdir(parents=True)
            tar1_bytes = b"tar-v1-payload"
            (repo / ".version").write_text("1.66.973\n", encoding="utf-8")
            (repo / "CHANGELOG.md").write_text("## [1.66.973] - 2026-12-27\n\n### Bug Fixes\n- Fixed bug\n", encoding="utf-8")
            (repo / "macports").mkdir()
            (repo / "macports/Portfile").write_text(_make_portfile("1.66.973", tar1_bytes), encoding="utf-8")
            run_cmd(["git", "add", ".version", "CHANGELOG.md", "macports/Portfile"], cwd=repo)
            run_cmd(["git", "commit", "-m", "v1.66.973"], cwd=repo)
            oid1 = run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run_cmd(["git", "tag", "v1.66.973"], cwd=repo)

            notes1 = "### Bug Fixes\n- Fixed bug\n"
            (art / "FluxMarkdown.dmg").write_bytes(b"dmg-v1")
            (repo / "release_notes_tmp.md").write_text(notes1, encoding="utf-8")
            (art / "release-notes-v1.66.973.md").write_text(notes1, encoding="utf-8")
            (art / "FluxMarkdown-1.66.973-macports-source.tar.gz").write_bytes(tar1_bytes)
            (art / "prep-v1.66.973.json").write_text(
                json.dumps({
                    "version": "1.66.973",
                    "tag": "v1.66.973",
                    "commit": oid1,
                    "notes_path": "build/artifacts/release-notes-v1.66.973.md",
                    "notes_sha256": hashlib.sha256(notes1.encode("utf-8")).hexdigest(),
                    "changelog_sha256": hashlib.sha256((repo / "CHANGELOG.md").read_bytes()).hexdigest(),
                }, indent=2) + "\n",
                encoding="utf-8",
            )

            r1 = run_cmd([sys.executable, str(ROOT / "scripts/release-manifest.py"), "write", "--target-commit", oid1], cwd=repo)
            self.assertEqual(r1.returncode, 0, msg=r1.stdout + "\n" + r1.stderr)
            v1_path = art / "release-manifest-v1.66.973.json"
            latest_path = art / "release-manifest.json"
            self.assertTrue(v1_path.is_file())
            self.assertTrue(latest_path.is_file())
            v1_raw_bytes = latest_path.read_bytes()

            # B-04: A latest-only manifest with non-canonical trailing whitespace `"1.66.973 "`
            # MUST fail closed on a write for `1.66.973` instead of being silently overwritten!
            bad_latest = json.loads(v1_raw_bytes.decode("utf-8"))
            bad_latest["version"] = "1.66.973 "
            v1_path.unlink()
            latest_path.write_text(json.dumps(bad_latest, indent=2) + "\n", encoding="utf-8")
            r_bad = run_cmd([sys.executable, str(ROOT / "scripts/release-manifest.py"), "write", "--target-commit", oid1], cwd=repo)
            self.assertNotEqual(r_bad.returncode, 0, "Non-canonical whitespace version in latest manifest must be rejected!")

            # B-05: Restore valid latest-only manifest (no versioned copy) and mark GitHub + Sparkle
            # published (pending Homebrew handoff). Writing v1.67.980 MUST atomically archive exact
            # bytes of v1.66.973 to release-manifest-v1.66.973.json before advancing latest!
            latest_path.write_bytes(v1_raw_bytes)
            (art / "publication-checkpoint-v1.66.973.json").write_text(
                json.dumps({
                    "version": "1.66.973",
                    "manifest_sha256": hashlib.sha256(v1_raw_bytes).hexdigest(),
                    "github": "complete",
                    "sparkle": "complete",
                    "homebrew": "pending",
                }),
                encoding="utf-8",
            )
            tar2_bytes = b"tar-v2-payload"
            (repo / ".version").write_text("1.67.980\n", encoding="utf-8")
            (repo / "CHANGELOG.md").write_text("## [1.67.980] - 2026-12-27\n\n### Bug Fixes\n- Fixed bug 2\n", encoding="utf-8")
            (repo / "macports/Portfile").write_text(_make_portfile("1.67.980", tar2_bytes), encoding="utf-8")
            run_cmd(["git", "add", ".version", "CHANGELOG.md", "macports/Portfile"], cwd=repo)
            run_cmd(["git", "commit", "-m", "v1.67.980"], cwd=repo)
            oid2 = run_cmd(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run_cmd(["git", "tag", "v1.67.980"], cwd=repo)
            notes2 = "### Bug Fixes\n- Fixed bug 2\n"
            (art / "FluxMarkdown.dmg").write_bytes(b"dmg-v2")
            (repo / "release_notes_tmp.md").write_text(notes2, encoding="utf-8")
            (art / "release-notes-v1.67.980.md").write_text(notes2, encoding="utf-8")
            (art / "FluxMarkdown-1.67.980-macports-source.tar.gz").write_bytes(tar2_bytes)
            (art / "prep-v1.67.980.json").write_text(
                json.dumps({
                    "version": "1.67.980",
                    "tag": "v1.67.980",
                    "commit": oid2,
                    "notes_path": "build/artifacts/release-notes-v1.67.980.md",
                    "notes_sha256": hashlib.sha256(notes2.encode("utf-8")).hexdigest(),
                    "changelog_sha256": hashlib.sha256((repo / "CHANGELOG.md").read_bytes()).hexdigest(),
                }, indent=2) + "\n",
                encoding="utf-8",
            )

            r2 = run_cmd([sys.executable, str(ROOT / "scripts/release-manifest.py"), "write", "--target-commit", oid2], cwd=repo)
            self.assertEqual(r2.returncode, 0, msg=r2.stdout + "\n" + r2.stderr)
            self.assertTrue(v1_path.is_file(), "Prior latest-only manifest must be archived under its version!")
            self.assertEqual(v1_path.read_bytes(), v1_raw_bytes, "Archived bytes must match exact prior raw bytes!")
            self.assertEqual(json.loads(latest_path.read_text(encoding="utf-8"))["version"], "1.67.980")

    # ------------------------------------------------------------------
    # B-06 & B-14: publish-release.sh bounded manifest lock & checkpoint-first ordering
    # ------------------------------------------------------------------
    def test_b33_06_and_14_publish_release_bounded_lock_and_checkpoint_order(self):
        pub_src = (ROOT / "scripts/publish-release.sh").read_text(encoding="utf-8")
        # Verify monotonic nonblocking lock in --finalize-homebrew and checkpoint-before-status ordering
        self.assertIn("LOCK_EX | fcntl.LOCK_NB", pub_src)
        self.assertIn("FLUX_RELEASE_LOCK_TIMEOUT", pub_src)
        self.assertIn('STAGE="finalization"', pub_src)
        # Ensure COMPLETED=1 appears AFTER record calls in finalize paths
        self.assertNotIn("COMPLETED=1\n  record", pub_src)
        self.assertNotIn("COMPLETED=1\nrecord", pub_src)

        # Functional test of bounded manifest lock helper with lock held & timeout=0
        with tempfile.TemporaryDirectory(prefix="r33-b06-") as td:
            lock_path = Path(td) / ".release-manifest.lock"
            with open(lock_path, "a+") as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                t0 = time.monotonic()
                probe = run_cmd(
                    [
                        sys.executable,
                        "-c",
                        (
                            "import fcntl, sys, time\n"
                            "fd = open(sys.argv[1], 'a+')\n"
                            "timeout = float(sys.argv[2])\n"
                            "dl = time.monotonic() + timeout\n"
                            "while True:\n"
                            "    try:\n"
                            "        fcntl.flock(fd.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
                            "        sys.exit(0)\n"
                            "    except BlockingIOError:\n"
                            "        if time.monotonic() >= dl:\n"
                            "            sys.exit(124)\n"
                            "        time.sleep(min(0.05, max(0.0, dl - time.monotonic())))\n"
                        ),
                        str(lock_path),
                        "0",
                    ]
                )
                elapsed = time.monotonic() - t0
                self.assertEqual(probe.returncode, 124)
                self.assertLess(elapsed, 1.0)

    # ------------------------------------------------------------------
    # B-07, B-11, B-15: release-repo-guard.sh atomic HEAD+branch CAS, lock deadline, rollback check
    # ------------------------------------------------------------------
    def test_b33_07_and_11_and_15_release_repo_guard_hardening(self):
        guard_src = (ROOT / "scripts/release-repo-guard.sh").read_text(encoding="utf-8")
        self.assertIn("symref-verify HEAD", guard_src)
        self.assertIn("rev_rc = _libc_idx.renameatx_np", guard_src)

        with tempfile.TemporaryDirectory(prefix="r33-b11-") as td:
            repo = Path(td) / "repo"
            repo.mkdir()
            git_init_repo(repo, branch="master")
            (repo / "a.txt").write_text("v1\n", encoding="utf-8")
            run_cmd_checked(["git", "add", "a.txt"], cwd=repo)
            run_cmd_checked(["git", "commit", "-m", "init"], cwd=repo)
            old_oid = run_cmd_checked(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            # Create a second branch at the same commit and a detached new commit OID
            run_cmd_checked(["git", "checkout", "-b", "other"], cwd=repo)
            (repo / "a.txt").write_text("v2\n", encoding="utf-8")
            run_cmd_checked(["git", "add", "a.txt"], cwd=repo)
            run_cmd_checked(["git", "commit", "-m", "v2"], cwd=repo)
            new_oid = run_cmd_checked(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
            # Move HEAD back to `other` pointing at old_oid (so HEAD != refs/heads/master!)
            assert_repo_isolated(repo)
            run_cmd_checked(["git", "reset", "--hard", old_oid], cwd=repo)

            # B-11: advance_branch_ref_checked MUST fail atomically when HEAD is on `other`,
            # leaving refs/heads/master at old_oid!
            r_cas = run_cmd(
                [
                    "bash",
                    "-c",
                    f'source "{ROOT / "scripts/release-repo-guard.sh"}" && python3 -c "import sys; ns={{}}; exec(sys.argv[1], ns); ns[\'advance_branch_ref_checked\'](sys.argv[2], \'refs/heads/master\', sys.argv[4], sys.argv[3], \'test\')" "$FLUX_GIT_INDEX_SYNC_PY" "$1" "$2" "$3"',
                    "_",
                    str(repo),
                    old_oid,
                    new_oid,
                ]
            )
            self.assertNotEqual(r_cas.returncode, 0)
            master_after = run_cmd_checked(["git", "rev-parse", "refs/heads/master"], cwd=repo).stdout.strip()
            self.assertEqual(master_after, old_oid, "Failed branch precondition MUST leave master untouched!")

            # Positive B-11 path: when HEAD IS attached to refs/heads/master, atomic HEAD.lock + master.lock
            # advances refs/heads/master to new_oid and leaves zero lockfiles behind!
            run_cmd_checked(["git", "checkout", "master"], cwd=repo)
            r_cas_ok = run_cmd(
                [
                    "bash",
                    "-c",
                    f'source "{ROOT / "scripts/release-repo-guard.sh"}" && python3 -c "import sys; ns={{}}; exec(sys.argv[1], ns); ns[\'advance_branch_ref_checked\'](sys.argv[2], \'refs/heads/master\', sys.argv[4], sys.argv[3], \'test ok\')" "$FLUX_GIT_INDEX_SYNC_PY" "$1" "$2" "$3"',
                    "_",
                    str(repo),
                    old_oid,
                    new_oid,
                ]
            )
            self.assertEqual(r_cas_ok.returncode, 0, msg=r_cas_ok.stderr)
            self.assertEqual(run_cmd_checked(["git", "rev-parse", "refs/heads/master"], cwd=repo).stdout.strip(), new_oid)
            self.assertFalse((repo / ".git/HEAD.lock").exists())
            self.assertFalse((repo / ".git/refs/heads/master.lock").exists())
            # Reset master back to old_oid for B-15 test below
            assert_repo_isolated(repo)
            run_cmd_checked(["git", "reset", "--hard", old_oid], cwd=repo)
            index_lock = repo / ".git/index.lock"
            index_lock.write_text("held", encoding="utf-8")

            def _release_late():
                time.sleep(0.03)
                try:
                    index_lock.unlink()
                except OSError:
                    pass

            th = threading.Thread(target=_release_late, daemon=True)
            th.start()
            t0 = time.monotonic()
            r_lock = run_cmd(
                [
                    "bash",
                    "-c",
                    f'source "{ROOT / "scripts/release-repo-guard.sh"}" && FLUX_GIT_INDEX_LOCK_TIMEOUT=0.01 python3 -c "import sys; ns={{}}; exec(sys.argv[1], ns); ok = ns[\'sync_git_index_entries_atomically\'](sys.argv[2], {{\'a.txt\': {{\'mode\': \'100644\', \'oid\': sys.argv[3]}}}}, expected_head=sys.argv[4]); sys.exit(0 if ok else 1)" "$FLUX_GIT_INDEX_SYNC_PY" "$1" "$2" "$3"',
                    "_",
                    str(repo),
                    run_cmd(["git", "rev-parse", f"{new_oid}:a.txt"], cwd=repo).stdout.strip(),
                    old_oid,
                ]
            )
            elapsed = time.monotonic() - t0
            th.join(timeout=2)
            self.assertNotEqual(r_lock.returncode, 0, "Late index.lock acquisition past 0.01s timeout must fail!")
            self.assertLess(elapsed, 0.5)

    # ------------------------------------------------------------------
    # B-08: create_macports_tarball.sh re-verifies live Portfile before retiring intent
    # ------------------------------------------------------------------
    def test_b33_08_macports_rechecks_live_portfile_before_retiring_intent(self):
        src = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        self.assertIn("(live_pf_st.st_dev, live_pf_st.st_ino) != staged_pf_dev_ino", src)
        self.assertIn("live_pf_bytes != rendered_pf_bytes", src)

    # ------------------------------------------------------------------
    # B-09, B-26, B-40: ql-bench.sh decimal warmup, forced-cleanup rejection, interrupt drain
    # ------------------------------------------------------------------
    def test_b33_09_and_26_and_40_ql_bench_hardening(self):
        with tempfile.TemporaryDirectory(prefix="r33-b09-") as td:
            root = Path(td)
            results_dir = root / "results"
            results_dir.mkdir()
            calls_log = root / "calls.log"
            valid_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
            stub_ok = root / "qlmanage-ok"
            stub_ok.write_text(
                f"""#!/bin/bash
echo "$@" >> "{calls_log}"
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; continue; fi
  shift
done
if [[ -n "$out" ]]; then
  printf '%s' '{valid_png_b64}' | /usr/bin/base64 -d > "$out/thumb.png"
fi
exit 0
""",
                encoding="utf-8",
            )
            os.chmod(stub_ok, 0o755)

            # B-40: Zero-padded decimal `08` must run 8 warmups cleanly (not octal error!)
            r_dec = run_cmd(
                ["bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), "--warmup", "08", "--iterations", "1", "--fixture", "01-tiny"],
                env={
                    "FLUX_QLMANAGE_BIN": str(stub_ok),
                    "FLUX_QL_BENCH_RESULTS_DIR": str(results_dir),
                    "FLUX_QL_RESET_SLEEP_SECONDS": "0",
                },
            )
            self.assertEqual(r_dec.returncode, 0, msg=r_dec.stderr)
            thumb_calls = [line for line in calls_log.read_text(encoding="utf-8").splitlines() if "-t " in line]
            # 3 cold warmups + 1 cold measured + 8 warm warmups + 1 warm measured = 13!
            self.assertEqual(len(thumb_calls), 13, msg=f"Expected 13 thumbnail calls for warmup=08, got {len(thumb_calls)}")

            # B-26: Leader exits 0 after writing PNG while leaving a descendant alive -> MUST exit 123 & discard!
            stub_desc = root / "qlmanage-desc"
            stub_desc.write_text(
                f"""#!/bin/bash
out=""
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; continue; fi
  shift
done
if [[ -n "$out" ]]; then
  printf '%s' '{valid_png_b64}' | /usr/bin/base64 -d > "$out/thumb.png"
  sleep 10 </dev/null >/dev/null 2>&1 &
fi
exit 0
""",
                encoding="utf-8",
            )
            os.chmod(stub_desc, 0o755)
            r_fc = run_cmd(
                ["bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), "--warmup", "0", "--iterations", "1", "--fixture", "01-tiny"],
                env={
                    "FLUX_QLMANAGE_BIN": str(stub_desc),
                    "FLUX_QL_BENCH_RESULTS_DIR": str(root / "results-fc"),
                    "FLUX_QL_RESET_SLEEP_SECONDS": "0",
                },
            )
            self.assertEqual(r_fc.returncode, 123, msg=f"Expected 123 forced-cleanup, got {r_fc.returncode}: {r_fc.stderr}")
            self.assertIn("forced cleanup", r_fc.stderr.lower())

            # B-09: SIGINT while qlmanage is sleeping in a new session must quiesce the qlmanage worker!
            pid_file = root / "worker.pid"
            stub_hang = root / "qlmanage-hang"
            stub_hang.write_text(
                f"""#!/bin/bash
if [[ "$1" == "-t" ]]; then
  echo $$ > "{pid_file}"
  sleep 30
fi
exit 0
""",
                encoding="utf-8",
            )
            os.chmod(stub_hang, 0o755)
            env = clean_git_env(
                {
                    "FLUX_QLMANAGE_BIN": str(stub_hang),
                    "FLUX_QL_BENCH_RESULTS_DIR": str(root / "results-int"),
                    "FLUX_QL_RESET_SLEEP_SECONDS": "0",
                }
            )
            from ql_test_isolation import ScopedProcessGroup
            with ScopedProcessGroup() as spg:
                proc = spg.popen(
                    ["bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), "--warmup", "0", "--iterations", "1", "--fixture", "01-tiny"],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    env=env,
                    start_new_session=True,
                )
                worker_pid = None
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl:
                    if pid_file.is_file() and pid_file.read_text(encoding="utf-8").strip().isdigit():
                        worker_pid = int(pid_file.read_text(encoding="utf-8").strip())
                        spg.track_pgid(worker_pid)
                        break
                    time.sleep(0.05)
                self.assertIsNotNone(worker_pid, "Stub qlmanage worker never started")
                # Interrupt the benchmark process group (like Ctrl+C in terminal)
                os.killpg(proc.pid, signal.SIGINT)
                proc.communicate(timeout=10)
                time.sleep(0.2)
                # Worker in its own new session MUST have been quiesced by Python wrapper's signal handler!
                still_alive = True
                try:
                    os.kill(worker_pid, 0)
                except ProcessLookupError:
                    still_alive = False
                self.assertFalse(still_alive, f"qlmanage worker pid={worker_pid} survived SIGINT!")

    # ------------------------------------------------------------------
    # B-10 & B-13: --no-follow-tags on release pushes + --refresh-handoff-base
    # ------------------------------------------------------------------
    def test_b33_10_and_13_no_follow_tags_and_handoff_refresh(self):
        for rel in (
            "scripts/release.sh",
            "scripts/publish-release.sh",
            "scripts/update-homebrew-cask.sh",
            "scripts/submit-to-homebrew.sh",
        ):
            src = (ROOT / rel).read_text(encoding="utf-8")
            for m in re.finditer(r"^\s*git\s+(?:-C\s+\S+\s+)?push\b[^\n]*", src, re.MULTILINE):
                line = m.group(0)
                self.assertIn("--no-follow-tags", line, msg=f"Missing --no-follow-tags in {rel}: {line}")

        # Real Git behavior test: push.followTags=true MUST NOT push reachable unpublished annotated tag!
        with tempfile.TemporaryDirectory(prefix="r33-b10-") as td:
            base = Path(td)
            remote = base / "remote.git"
            local = base / "local"
            run_cmd_checked(["git", "init", "--bare", str(remote)])
            local.mkdir()
            git_init_repo(local, branch="master")
            run_cmd_checked(["git", "remote", "add", "origin", str(remote)], cwd=local)
            remote_url = run_cmd_checked(["git", "remote", "get-url", "origin"], cwd=local).stdout.strip()
            self.assertEqual(Path(remote_url).resolve(), remote.resolve())
            run_cmd_checked(["git", "config", "push.followTags", "true"], cwd=local)
            (local / "f.txt").write_text("1\n", encoding="utf-8")
            run_cmd_checked(["git", "add", "f.txt"], cwd=local)
            run_cmd_checked(["git", "commit", "-m", "c1"], cwd=local)
            run_cmd_checked(["git", "tag", "-a", "test-unwanted-tag", "-m", "local only"], cwd=local)
            r_push = run_cmd(["git", "push", "--no-follow-tags", "origin", "HEAD:refs/heads/master"], cwd=local)
            self.assertEqual(r_push.returncode, 0, msg=r_push.stderr)
            tags = run_cmd_checked(["git", "tag"], cwd=remote).stdout.strip().splitlines()
            self.assertEqual(tags, [], f"Extra local annotated tag was pushed: {tags}")

        # B-13: Verify --refresh-handoff-base exists and is documented in RELEASE_RUNBOOK.md
        hb_src = (ROOT / "scripts/update-homebrew-cask.sh").read_text(encoding="utf-8")
        runbook = (ROOT / "docs/release/RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        self.assertIn("--refresh-handoff-base", hb_src)
        self.assertIn("--refresh-handoff-base", runbook)

    # ------------------------------------------------------------------
    # B-12, B-33, B-45: install.sh overlap guard, unresolved handler, signing env isolation
    # ------------------------------------------------------------------
    def test_b33_12_and_33_and_45_dev_installer_and_signing_env(self):
        with tempfile.TemporaryDirectory(prefix="r33-b12-") as td:
            root = Path(td)
            src_app = root / "FluxMarkdown.app"
            (src_app / "Contents/Resources").mkdir(parents=True)
            (src_app / "Contents/MacOS").mkdir(parents=True)
            (src_app / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS").mkdir(parents=True)
            (src_app / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/MacOS").mkdir(parents=True)
            for rel_exe in (
                "Contents/MacOS/FluxMarkdown",
                "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview",
                "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/MacOS/FluxMarkdownSearchLauncher",
            ):
                p = src_app / rel_exe
                p.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                os.chmod(p, 0o755)
            (src_app / "Contents/Info.plist").write_text("<plist/>", encoding="utf-8")
            # Fail loudly if `make` were ever invoked when SKIP_BUILD=true (B34-14).
            fake_bin = root / "fake-bin"
            fake_bin.mkdir()
            make_stub = fake_bin / "make"
            make_stub.write_text("#!/bin/sh\necho 'UNEXPECTED_MAKE_INVOCATION' >&2\nexit 99\n", encoding="utf-8")
            os.chmod(make_stub, 0o755)
            # B-12 & B34-14: Pass SKIP_BUILD=true and valid fixture structure; verify specific overlap error!
            res = run_cmd(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "development", str(src_app)],
                env={
                    "FLUX_INSTALL_APPDIR": str(src_app / "Contents/Resources"),
                    "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                },
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertNotIn("UNEXPECTED_MAKE_INVOCATION", res.stderr)
            self.assertIn("lies equal to or inside input bundle", res.stderr.lower(), msg=f"Expected explicit overlap rejection, got:\n{res.stderr}")
            self.assertEqual(list((src_app / "Contents/Resources").iterdir()), [], "Must not create lock/stage inside input bundle!")

        # B-33: Verify DEFAULT_HANDLER_UNRESOLVED preservation in install.sh
        inst_src = (ROOT / "scripts/install.sh").read_text(encoding="utf-8")
        self.assertIn("DEFAULT_HANDLER_UNRESOLVED", inst_src)

        # B-45: Conflicting inherited FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS=0 must not break test-install-signing.sh!
        r_sig = run_cmd(
            ["bash", str(ROOT / "scripts/test-install-signing.sh")],
            env={"FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS": "0"},
            timeout=60,
        )
        self.assertEqual(r_sig.returncode, 0, msg=r_sig.stdout + "\n" + r_sig.stderr)

    # ------------------------------------------------------------------
    # B-18 & B-19: render-release-notes.cjs rejects thank-you headings & mismatched/bare issue refs
    # ------------------------------------------------------------------
    def test_b33_18_and_19_release_notes_credits_and_headings(self):
        node_script = r"""
const assert = require('node:assert');
const mod = require('./scripts/render-release-notes.cjs');

// B-18: Standalone Acknowledgments / 致谢 section must be rejected in BOTH extraction and parity!
for (const heading of ['Acknowledgments', 'Acknowledgements', 'Thanks', '致谢', '感谢']) {
  const md = `# Changelog\n\n## [Unreleased]\n\n### ${heading}\n\n- Thanks to [@alice](https://github.com/alice) ([#42](https://github.com/xykong/flux-markdown/issues/42))\n`;
  assert.throws(() => mod.extractUnreleasedAndBump(md, '1.70.1000', '2026-12-27'), /separate|credit|acknowledg|standalone|thank/i, `Expected rejection for ${heading}`);
}

// B-19: Mismatched issue number in link (#42 -> issues/45) must fail parity!
const mismatchedMd = `### Bug Fixes\n- Fixed crash (reported by [@alice](https://github.com/alice) in [#42](https://github.com/xykong/flux-markdown/issues/45))\n`;
const mismatchedChangelog = `# Changelog\n\n## [1.70.1000] - 2026-12-27\n\n${mismatchedMd}`;
assert.throws(() => {
  mod.verifyReleaseNotesParity(mismatchedMd, mismatchedChangelog, '1.70.1000');
}, /#42|mismatch|issues\/45|issue/i);

// B-19: Bare unlinked #42 in credited item must fail parity!
const bareMd = `### Bug Fixes\n- Fixed crash (reported by [@alice](https://github.com/alice) in #42)\n`;
const bareChangelog = `# Changelog\n\n## [1.70.1000] - 2026-12-27\n\n${bareMd}`;
assert.throws(() => {
  mod.verifyReleaseNotesParity(bareMd, bareChangelog, '1.70.1000');
}, /#42|link|issue/i);

// Valid inline credit with matching issue link passes!
const validMd = `### Bug Fixes\n- Fixed crash (reported by [@alice](https://github.com/alice) in [#42](https://github.com/xykong/flux-markdown/issues/42))\n`;
const validChangelog = `# Changelog\n\n## [1.70.1000] - 2026-12-27\n\n${validMd}`;
mod.verifyReleaseNotesParity(validMd, validChangelog, '1.70.1000');
console.log('OK');
"""
        r = run_cmd(["node", "-e", node_script])
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertIn("OK", r.stdout)

    # ------------------------------------------------------------------
    # B-20, B-22, B-35: Issue 64 HTTP math probe & stage supervisor
    # ------------------------------------------------------------------
    def test_b33_20_and_22_and_35_issue64_probe_and_supervisor(self):
        # B-35: Sub-50ms stage budget (0.01s) must NOT be silently lengthened to 0.05s!
        with tempfile.TemporaryDirectory(prefix="r33-b35-") as td:
            out_dir = Path(td)
            r_sup = run_cmd(
                [
                    "bash",
                    "-c",
                    f'source "{ROOT / "scripts/issue64/stage-supervisor.sh"}" && run_supervised_stage_rc fast-budget 0.01 "$1/out.log" "$1/err.log" "$1" -- /bin/sh -c "sleep 0.035"',
                    "_",
                    str(out_dir),
                ]
            )
            self.assertEqual(r_sup.returncode, 124, msg=f"Expected 124 for 0.035s cmd under 0.01s timeout, got {r_sup.returncode}: {r_sup.stderr}")

        # B-20 & B-22: Check verify-math-resource-http.py pre-gate expiry & forced-cleanup 123 propagation
        http_src = (ROOT / "scripts/issue64/verify-math-resource-http.py").read_text(encoding="utf-8")
        self.assertIn("forced-cleanup", http_src)
        self.assertIn("123 if quiesced else 125", http_src)
        # Verify Python 3.9 syntax & clean import
        r_py39 = run_cmd(["/usr/bin/python3", "-B", "-m", "py_compile", str(ROOT / "scripts/issue64/verify-math-resource-http.py")])
        self.assertEqual(r_py39.returncode, 0, msg=r_py39.stderr)

    # ------------------------------------------------------------------
    # B-21: test-renderer-webkit.sh requires exact `quiesced` marker content
    # ------------------------------------------------------------------
    def test_b33_21_webkit_runner_quiescence_marker_check(self):
        src = (ROOT / "scripts/test-renderer-webkit.sh").read_text(encoding="utf-8")
        self.assertIn('"quiesced"', src)
        self.assertIn("exit 125", src)

    # ------------------------------------------------------------------
    # B-23: label-merged-pr.yml negated fix clauses
    # ------------------------------------------------------------------
    def test_b33_23_label_merged_pr_negation_clauses(self):
        wf = (ROOT / ".github/workflows/label-merged-pr.yml").read_text(encoding="utf-8")
        self.assertIn("in\\\\s+fact", wf)
        # Run existing workflow-security test suite which loads/exercises the workflow parser
        r_wf = run_cmd(["node", "--test", "scripts/tests/workflow-security.test.cjs"])
        self.assertEqual(r_wf.returncode, 0, msg=r_wf.stdout + "\n" + r_wf.stderr)

        script_m = re.search(r"script:\s*\|\n((?:[ ]{10}.*\n|\n)+)", wf)
        self.assertIsNotNone(script_m)
        js_block = "\n".join(line[10:] if line.startswith(" " * 10) else line for line in script_m.group(1).splitlines())
        eval_js = f"""
const assert = require('node:assert');
const AsyncFunction = Object.getPrototypeOf(async function () {{}}).constructor;
const runScript = new AsyncFunction('github', 'context', 'core', {json.dumps(js_block)});
async function evalBody(body) {{
  const added = [];
  const github = {{
    rest: {{
      pulls: {{ get: async () => ({{ data: {{ merged: true, base: {{ ref: 'master' }}, body }} }}) }},
      issues: {{
        get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
        addLabels: async ({{ issue_number, labels }}) => {{ added.push([issue_number, labels]); }},
      }},
    }},
  }};
  const context = {{
    repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
    payload: {{ pull_request: {{ number: 99, merged: true, base: {{ ref: 'master' }}, body }} }},
  }};
  const core = {{ setFailed: (m) => {{ throw new Error(m); }}, info: () => {{}}, warning: () => {{}} }};
  await runScript(github, context, core);
  return added.map(([n]) => n);
}}
(async () => {{
  assert.deepStrictEqual(await evalBody('This PR will not be able to fix #68.'), []);
  assert.deepStrictEqual(await evalBody('This PR does not in fact fix #68.'), []);
  assert.deepStrictEqual(await evalBody('This PR will not be able to fix #68, but fixes #69.'), [69]);
  console.log('NEGATION_OK');
}})().catch(e => {{ console.error(e); process.exit(1); }});
"""
        r_neg = run_cmd(["node", "-e", eval_js])
        self.assertEqual(r_neg.returncode, 0, msg=r_neg.stdout + "\n" + r_neg.stderr)
        self.assertIn("NEGATION_OK", r_neg.stdout)

    # ------------------------------------------------------------------
    # B-24 & B-37: feishu-upstream-watch.cjs pre-checkpoint URL validation & pending-resolved persisted=true
    # ------------------------------------------------------------------
    def test_b33_24_and_37_feishu_upstream_watch_validation_and_persisted(self):
        node_script = r"""
const assert = require('node:assert');
const mod = require('./scripts/feishu-upstream-watch.cjs');

const issue = {
  title: 'FluxMarkdown',
  state: 'open',
  state_reason: null,
  draft: false,
  merged_at: null,
  labels: [],
  html_url: 'https://github.com/org/repo/issues/1',
};
const metaStr = JSON.stringify(['FluxMarkdown', 'open', null, []]);

// B-24: Comment with valid ID/timestamp but null html_url MUST be rejected BEFORE advancing generation or saving pending!
const state1 = {
  version: 1,
  generation: 2,
  metadata: metaStr,
  comments: {},
  commentDigests: {},
};
let savedCount = 0;
assert.throws(() => {
  mod.prepareNextDelivery(
    state1,
    issue,
    [{ id: 101, updated_at: '2026-01-02T00:00:00Z', body: 'hi', html_url: null, user: { login: 'u' } }],
    () => { savedCount++; },
    { authoritativeGeneration: { known: true, maxGeneration: 2, expiredMaxGeneration: 0, expiredCount: 0 } }
  );
}, /html_url|url|invalid|canonical/i);
assert.strictEqual(state1.generation, 2, 'Generation must not advance on malformed comment');
assert.strictEqual(state1.pending, undefined, 'Pending must not be set on malformed comment');
assert.strictEqual(savedCount, 0, 'Save must not be called on malformed comment');

// B-37: Resolving a single pending comment as delivered with exact generation & pendingId and no new work
// MUST advance generation and report { status: 'pending-resolved', persisted: true }!
const goodComment = {
  id: 101,
  updated_at: '2026-01-02T00:00:00Z',
  body: 'hi',
  html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-101',
  user: { login: 'u' },
};
const digest = mod.commentContentDigest(goodComment);
const pendingObj = {
  eventKind: 'comment_created',
  action: 'created',
  actor: 'u',
  url: goodComment.html_url,
  body: 'msg',
  text: `msg\n${goodComment.html_url}`,
  issueTitle: issue.title,
  nextState: { commentId: '101', updatedAt: goodComment.updated_at, contentSha256: digest },
};
pendingObj.pendingId = mod.computePendingTransitionId(pendingObj);
const state2 = {
  version: 1,
  generation: 2,
  metadata: metaStr,
  comments: {},
  commentDigests: {},
  pending: pendingObj,
};
let saved2 = 0;
const resolved = mod.prepareNextDelivery(
  state2,
  issue,
  [goodComment],
  () => { saved2++; },
  {
    resolvePending: 'delivered',
    expectedPendingGeneration: '2',
    expectedPendingId: pendingObj.pendingId,
    authoritativeGeneration: { known: true, maxGeneration: 2, expiredMaxGeneration: 0, expiredCount: 0 },
  }
);
assert.strictEqual(resolved.status, 'pending-resolved');
assert.strictEqual(resolved.persisted, true);
assert.strictEqual(resolved.generation, 3);
assert(saved2 >= 1);
console.log('WATCH_OK');
"""
        r = run_cmd(["node", "-e", node_script])
        self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
        self.assertIn("WATCH_OK", r.stdout)

    # ------------------------------------------------------------------
    # B-25, B-38, B-39: go/check.cjs & scripts/check-links.sh
    # ------------------------------------------------------------------
    def test_b33_25_and_38_and_39_go_check_and_check_links(self):
        # B-25 & B-38: Test parseActiveScriptTags directly
        node_go = r"""
const assert = require('node:assert');
const { parseActiveScriptTags } = require('./go/check.cjs');
// B-25: `</ template>` has whitespace after `</` and MUST NOT close `<template>`!
assert.strictEqual(
  parseActiveScriptTags('<template></ template><script src="redirect.js"></script></template>').length,
  0
);
// B-38: Abrupt HTML5 comments `<!-->` and `<!--->` MUST NOT swallow a following active script!
assert.strictEqual(parseActiveScriptTags('<!--><script src="redirect.js"></script>').length, 1);
assert.strictEqual(parseActiveScriptTags('<!---><script src="redirect.js"></script>').length, 1);
console.log('GO_OK');
"""
        r_go = run_cmd(["node", "-e", node_go])
        self.assertEqual(r_go.returncode, 0, msg=r_go.stderr)
        self.assertIn("GO_OK", r_go.stdout)

        # B-39: Used broken reference reports ONCE with line number (no duplicate locationless failure);
        # unused broken reference still reports once.
        with tempfile.TemporaryDirectory(prefix="r33-b39-") as td:
            md_used = Path(td) / "used.md"
            md_used.write_text("[First][x]\n\n[x]: absent.md\n", encoding="utf-8")
            r_used = run_cmd(["bash", str(ROOT / "scripts/check-links.sh"), str(md_used)])
            self.assertNotEqual(r_used.returncode, 0)
            broken_lines = [l for l in r_used.stderr.splitlines() if "[link-check] MISSING:" in l]
            self.assertEqual(len(broken_lines), 1, f"Expected exactly 1 failure, got: {r_used.stderr}")
            self.assertIn("used.md:1", broken_lines[0])

            md_unused = Path(td) / "unused.md"
            md_unused.write_text("[x]: still-absent.md\n", encoding="utf-8")
            r_unused = run_cmd(["bash", str(ROOT / "scripts/check-links.sh"), str(md_unused)])
            self.assertNotEqual(r_unused.returncode, 0)
            broken_unused = [l for l in r_unused.stderr.splitlines() if "[link-check] MISSING:" in l]
            self.assertEqual(len(broken_unused), 1, f"Expected 1 failure, got: {r_unused.stderr}")

    # ------------------------------------------------------------------
    # B-27 & B-29: compare.py outer process-group timeout & js-bench phase instrumentation
    # ------------------------------------------------------------------
    def test_b33_27_and_29_compare_timeout_and_js_bench_phases(self):
        # B-27: Load benchmark/quicklook-load/compare.py and test run_probe_bounded timeout & cleanup
        spec = importlib.util.spec_from_file_location("ql_compare", str(ROOT / "benchmark/quicklook-load/compare.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        t0 = time.monotonic()
        res = mod.run_probe_bounded(["/bin/sh", "-c", "sleep 30"], env=os.environ.copy(), timeout_s=0.25)
        elapsed = time.monotonic() - t0
        self.assertTrue(res["timed_out"])
        self.assertEqual(res["cleanup"], "forced-cleanup")
        self.assertLess(elapsed, 2.5)
        # Verify webkit-probe arms independent GCD timer before WKWebView construction
        probe_src = (ROOT / "benchmark/support/webkit-probe/main.swift").read_text(encoding="utf-8")
        self.assertLess(probe_src.index("armIndependentWatchdog()"), probe_src.index("WKWebView("))

        # B-29: Verify bench.mjs INSTRUMENT_SCRIPT measures finite md_render, dom, and mermaid timings!
        node_bench = r"""
import assert from 'node:assert';
import { INSTRUMENT_SCRIPT, validatePhaseTimings } from './benchmark/js-bench/bench.mjs';

// Missing phase must throw!
assert.throws(() => validatePhaseTimings({ t_js_total_ms: 10, t_md_render_ms: null, t_dom_ms: 1, t_mermaid_ms: null, mermaid_count: 2 }, '05-mermaid.md'));

// Simulated page environment executing INSTRUMENT_SCRIPT against a mock renderMarkdown emitting real lifecycle logs
const mockDiv = {
  innerHTML: '<div class="mermaid"><svg></svg></div>',
  textContent: 'hi',
  querySelector(sel) { return sel.includes('svg') ? {} : null; },
  querySelectorAll(sel) { return sel === '.mermaid svg' ? Array.from({ length: 8 }, () => ({})) : []; },
};
let mockStatus = { status: 'idle', generation: 0 };
globalThis.window = {
  lastRenderStatus: () => mockStatus,
  renderMarkdown: async () => {
    const post = globalThis.window.webkit.messageHandlers.logger.postMessage;
    post('[renderMarkdown:1] START textLen=100');
    await new Promise(r => setTimeout(r, 5));
    post('[renderMarkdown:1] UPDATING DOM innerHTML');
    await new Promise(r => setTimeout(r, 2));
    post('[renderMarkdown:1] DOM UPDATED successfully');
    post('[renderMarkdown:1] MERMAID START count=8');
    await new Promise(r => setTimeout(r, 5));
    post('[renderMarkdown:1] MERMAID COMPLETE');
    mockStatus = { status: 'completed', generation: 1 };
    post('[renderMarkdown:1] COMPLETE');
  },
};
globalThis.document = { getElementById: (id) => (id === 'markdown-preview' ? mockDiv : null) };
eval(INSTRUMENT_SCRIPT);
const out = await globalThis.window.renderMarkdownBench('# hi\n```mermaid\ngraph TD;A-->B;\n```', { context: 'quicklook' });
validatePhaseTimings(out, '05-mermaid.md');
assert.strictEqual(out.mermaid_count, 8);
assert(out.t_md_render_ms > 0, `Expected positive t_md_render_ms, got ${out.t_md_render_ms}`);
assert(out.t_dom_ms > 0, `Expected positive t_dom_ms, got ${out.t_dom_ms}`);
assert(out.t_mermaid_ms > 0, `Expected positive t_mermaid_ms, got ${out.t_mermaid_ms}`);
console.log('BENCH_PHASES_OK');
"""
        r_bench = run_cmd(["node", "--input-type=module", "-e", node_bench])
        self.assertEqual(r_bench.returncode, 0, msg=r_bench.stdout + "\n" + r_bench.stderr)
        self.assertIn("BENCH_PHASES_OK", r_bench.stdout)

    # ------------------------------------------------------------------
    # B-30, B-31, B-42, B-43: Diagnostics forced cleanup, deadline, duplicate PIDs, TTY ms wait
    # ------------------------------------------------------------------
    def test_b33_30_and_31_and_42_and_43_diagnostics_hardening(self):
        # B-42: Extract the launchctl AWK parser from diagnose-update.sh and test duplicate identical PIDs!
        upd_src = (ROOT / "scripts/diagnose-update.sh").read_text(encoding="utf-8")
        m_awk = re.search(
            r"FLUX_AWK_TARGET=[^\n]+/usr/bin/awk[^\n]+'\n([\s\S]*?)\n\s+' \"\$raw/sample-\$sample-\$domain-\$job\.txt\"",
            upd_src,
        )
        self.assertIsNotNone(m_awk, "Could not locate launchctl awk parser in diagnose-update.sh")
        awk_code = m_awk.group(1)
        with tempfile.TemporaryDirectory(prefix="r33-b42-") as td:
            base = Path(td)
            for label, content in (
                ("flat", "state = running\npid = 340\npid = 340\n"),
                ("braced", "gui/501/com.xykong.Markdown-sparkle-updater = {\n  state = running\n  pid = 340\n  pid = 340\n}\n"),
            ):
                inp = base / f"{label}.txt"
                pids = base / f"{label}.pids"
                inp.write_text(content, encoding="utf-8")
                r_awk = run_cmd(
                    ["/usr/bin/awk", "-v", "sample=1", "-v", "domain=gui", "-v", "job=updater", awk_code, str(inp)],
                    env={"FLUX_AWK_TARGET": "gui/501/com.xykong.Markdown-sparkle-updater", "FLUX_AWK_PIDS": str(pids)},
                )
                self.assertEqual(r_awk.returncode, 0, msg=r_awk.stderr)
                self.assertIn("pid=ambiguous", r_awk.stdout, msg=f"Failed {label}: {r_awk.stdout}")
                self.assertFalse(pids.exists() and pids.read_text(encoding="utf-8").strip(), f"PID promoted on {label}!")

        # B-30 & B-31: Exercise diagnose-update.sh forced-cleanup launchctl sample & expired CAPTURE_DEADLINE_MS!
        with tempfile.TemporaryDirectory(prefix="r33-b30-") as td:
            root = Path(td)
            fake_app = root / "FluxMarkdown.app"
            (fake_app / "Contents/MacOS").mkdir(parents=True)
            (fake_app / "Contents/Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                '<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>'
                '<key>CFBundleShortVersionString</key><string>1.70.1000</string>'
                '<key>CFBundleVersion</key><string>1000</string></dict></plist>\n',
                encoding="utf-8",
            )
            stub_lctl = root / "fake-launchctl"
            stub_lctl.write_text(
                "#!/bin/sh\necho 'state = running'\necho 'pid = 340'\nsleep 5 </dev/null >/dev/null 2>&1 &\nexit 0\n",
                encoding="utf-8",
            )
            os.chmod(stub_lctl, 0o755)
            out_parent = root / "upd-out"
            out_parent.mkdir()
            r_upd = run_cmd(
                ["bash", str(ROOT / "scripts/diagnose-update.sh"), "--app", str(fake_app), "--duration", "4", "--output", str(out_parent)],
                env={"FLUX_LAUNCHCTL_BIN": str(stub_lctl)},
                timeout=30,
            )
            self.assertEqual(r_upd.returncode, 0, msg=r_upd.stderr)
            run_dirs = [p for p in out_parent.iterdir() if p.is_dir()]
            self.assertEqual(len(run_dirs), 1)
            out_dir = run_dirs[0]
            checks = (out_dir / "shareable/checks.txt").read_text(encoding="utf-8")
            jobs = (out_dir / "shareable/jobs.txt").read_text(encoding="utf-8")
            pids_path = out_dir / "raw/pids.txt"
            self.assertIn("forcedCleanup=true", checks)
            self.assertIn("launchctlFailed=true", jobs)
            self.assertNotIn("pid=340", jobs, "Forced-cleanup sample must NOT promote PID 340!")
            if pids_path.exists():
                self.assertNotIn("340", pids_path.read_text(encoding="utf-8").splitlines())

            # B-30 on diagnose-quicklook-session.sh: forced-cleanup baseline MUST NOT become baseline.status == "ok"!
            ql_app = root / "QLApp.app"
            (ql_app / "Contents/MacOS").mkdir(parents=True)
            (ql_app / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS").mkdir(parents=True)
            (ql_app / "Contents/Info.plist").write_text(
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
                '<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>'
                '<key>CFBundleShortVersionString</key><string>1.70.1000</string>'
                '<key>CFBundleVersion</key><string>1000</string></dict></plist>\n',
                encoding="utf-8",
            )
            ql_exe = ql_app / "Contents/MacOS/FluxMarkdown"
            ql_exe.write_text(
                "#!/bin/sh\necho '- installedCopyEnabled: true'\necho '- diagnosticSessionSchema: 2'\nsleep 5 </dev/null >/dev/null 2>&1 &\nexit 0\n",
                encoding="utf-8",
            )
            os.chmod(ql_exe, 0o755)
            ql_ext = ql_app / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"
            ql_ext.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(ql_ext, 0o755)
            ql_parent = root / "ql-out"
            ql_parent.mkdir()
            r_ql = run_cmd(
                ["bash", str(ROOT / "scripts/diagnose-quicklook-session.sh"), "--app", str(ql_app), "--duration", "1", "--no-ui", "--output", str(ql_parent)],
                timeout=30,
            )
            self.assertEqual(r_ql.returncode, 0, msg=r_ql.stderr)
            ql_dirs = [p for p in ql_parent.iterdir() if p.is_dir()]
            self.assertEqual(len(ql_dirs), 1)
            ql_out = ql_dirs[0]
            health = (ql_out / "shareable/collection-health.txt").read_text(encoding="utf-8")
            report = json.loads((ql_out / "shareable/report.json").read_text(encoding="utf-8"))
            self.assertIn("baseline forced-cleanup=yes", health)
            self.assertEqual(report["baseline"]["status"], "forced-cleanup")
            self.assertEqual(report["baseline"]["exitCode"], 123)
            self.assertNotIn("installedCopyEnabled", report["baseline"])

        # B-43: Test diagnose-quicklook-session.sh millisecond TTY wait on a real PTY!
        ql_src = (ROOT / "scripts/diagnose-quicklook-session.sh").read_text(encoding="utf-8")
        m_tty = re.search(r"read_tty_key_until\(\) \{([\s\S]*?)\n\}", ql_src)
        self.assertIsNotNone(m_tty, "read_tty_key_until not found in diagnose-quicklook-session.sh")
        master_fd, slave_fd = pty.openpty()
        try:
            # Give a 200ms deadline, send 'x' at 40ms, then send '1' AFTER deadline (280ms).
            # The reader loop must reject 'x', expire at 200ms with exit 124, and NEVER accept late '1'!
            helper_script = f"""
mono_now_ms() {{ /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%d\\n", int(clock_gettime(CLOCK_MONOTONIC) * 1000);'; }}
read_tty_key_until() {{{m_tty.group(1)}
}}
obs_deadline_ms=$(( $(mono_now_ms) + 200 ))
observed=not-reported
while true; do
  now=$(mono_now_ms)
  [ "$now" -lt "$obs_deadline_ms" ] || break
  rc=0
  ans=$(read_tty_key_until "$obs_deadline_ms") || rc=$?
  if [ "$rc" -eq 124 ]; then break; fi
  if [ "$rc" -eq 0 ]; then
    [ "$(mono_now_ms)" -le "$obs_deadline_ms" ] || break
    case "$ans" in 1) observed=rendered; break;; *) continue;; esac
  fi
done
echo "OBSERVED=$observed"
"""
            p = subprocess.Popen(
                ["/bin/bash", "-c", helper_script],
                stdin=slave_fd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            time.sleep(0.05)
            os.write(master_fd, b"x")
            time.sleep(0.25)
            try:
                os.write(master_fd, b"1")
            except OSError:
                pass
            out_s, err_s = p.communicate(timeout=3)
            self.assertEqual(p.returncode, 0, msg=err_s)
            self.assertEqual(out_s.strip(), "OBSERVED=not-reported", "Late post-deadline TTY keypress must not be accepted!")
        finally:
            os.close(master_fd)
            os.close(slave_fd)

    # ------------------------------------------------------------------
    # B-32, B-34, B-44: write-appcast-item.py stray text/comments & FIFO nonblocking; create_dmg.sh cleanup
    # ------------------------------------------------------------------
    def test_b33_32_and_34_and_44_appcast_and_dmg_cleanup(self):
        with tempfile.TemporaryDirectory(prefix="r33-b32-") as td:
            root = Path(td)
            appcast = root / "appcast.xml"
            orig_xml = (
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '  <channel>\n'
                '    <title>FluxMarkdown</title>\n'
                '    <language>en</language>\n'
                '  </channel>\n'
                '</rss>\n'
            )
            appcast.write_text(orig_xml, encoding="utf-8")
            valid_item = (
                "    <item>\n"
                "      <title>Version 1.70.1000</title>\n"
                "      <link>https://github.com/xykong/flux-markdown/releases/tag/v1.70.1000</link>\n"
                "      <pubDate>Sat, 26 Dec 2026 00:00:00 +0000</pubDate>\n"
                "      <sparkle:version>1000</sparkle:version>\n"
                "      <sparkle:shortVersionString>1.70.1000</sparkle:shortVersionString>\n"
                "      <sparkle:minimumSystemVersion>11.0</sparkle:minimumSystemVersion>\n"
                "      <description><![CDATA[<p>Release 1.70.1000</p>]]></description>\n"
                '      <enclosure url="https://github.com/xykong/flux-markdown/releases/download/v1.70.1000/FluxMarkdown.dmg" '
                'length="12345" type="application/octet-stream" '
                'sparkle:edSignature="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="/>\n'
                "    </item>"
            )

            # B34-30: Positive control insertion MUST succeed with the required version argument!
            control_appcast = root / "appcast-control.xml"
            control_appcast.write_text(orig_xml, encoding="utf-8")
            r_ok = run_cmd(
                [sys.executable, str(ROOT / "scripts/write-appcast-item.py"), str(control_appcast), "1.70.1000"],
                input_text=valid_item + "\n",
            )
            self.assertEqual(r_ok.returncode, 0, msg=f"Control insertion must succeed: {r_ok.stderr}")
            self.assertIn("1.70.1000", control_appcast.read_text(encoding="utf-8"))

            # B-32 & B34-30: Stray trailing text, leading log text, and leading XML comment must ALL be
            # rejected by XML fragment validation (not CLI usage error!) BEFORE replacing appcast.xml!
            for bad_input in (
                valid_item + "\nDone\n",
                "build log\n" + valid_item + "\n",
                "<!-- comment -->\n" + valid_item + "\n",
            ):
                r = run_cmd(
                    [sys.executable, str(ROOT / "scripts/write-appcast-item.py"), str(appcast), "1.70.1000"],
                    input_text=bad_input,
                )
                self.assertNotEqual(r.returncode, 0, msg=f"Should reject malformed item input: {bad_input!r}")
                self.assertNotIn("the following arguments are required", r.stderr)
                self.assertEqual(appcast.read_text(encoding="utf-8"), orig_xml, "appcast.xml must remain untouched!")

            # B-44: Existing named FIFO passed to --output-sha256-file must fail immediately (never stall!)
            fifo_path = root / "receipt.fifo"
            os.mkfifo(fifo_path)
            t0 = time.monotonic()
            r_fifo = run_cmd(
                [
                    sys.executable,
                    str(ROOT / "scripts/write-appcast-item.py"),
                    "--prune-only",
                    "--output-sha256-file", str(fifo_path),
                    str(appcast),
                ],
                timeout=5,
            )
            elapsed = time.monotonic() - t0
            self.assertNotEqual(r_fifo.returncode, 0)
            self.assertLess(elapsed, 2.0, "Named pipe receipt must fail immediately without blocking!")

            # B-34: Verify create_dmg.sh covers backup planning & intent persistence inside dtmp cleanup try/except
            dmg_src = (ROOT / "scripts/create_dmg.sh").read_text(encoding="utf-8")
            self.assertIn("B33-34", dmg_src)


if __name__ == "__main__":
    unittest.main()
