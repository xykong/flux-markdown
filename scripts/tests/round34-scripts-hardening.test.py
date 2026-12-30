#!/usr/bin/env python3
"""Round 34 regression tests for build, release, installer, diagnostic, workflow, and benchmark hardening (B-01..B-43)."""
from __future__ import annotations
import base64
import errno
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
VALID_1X1_PNG_BYTES = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)
GIT_ENV_STRIP = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_SUPER_PREFIX",
    "GIT_PREFIX",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_SHALLOW_FILE",
)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R34 = create_suite_ql_isolation_dir('flux-r34-ql-')
def clean_git_env(extra=None):
    merged = {
        k: v
        for k, v in os.environ.items()
        if k not in GIT_ENV_STRIP and k not in ("FLUX_DIAG_CMD_TIMEOUT", "FLUX_DIAG_CMD_TIMEOUT_SECONDS", "FLUX_GIT_INDEX_LOCK_TIMEOUT")
    }
    merged["PYTHONDONTWRITEBYTECODE"] = "1"
    merged = apply_ql_test_isolation(merged, _QL_ISO_DIR_R34)
    if extra:
        merged.update(extra)
    return merged


def run_cmd(argv, cwd=ROOT, env=None, input_text=None, timeout=30, keep_git_env=False):
    merged = os.environ.copy() if keep_git_env else clean_git_env()
    if env:
        merged.update(env)
    return subprocess.run(
        argv,
        cwd=str(cwd),
        env=merged,
        input=input_text,
        text=True,
        capture_output=True,
        timeout=timeout,
    )


def run_git_checked(args, cwd, env=None):
    r = run_cmd(["git", *args], cwd=cwd, env=env)
    if r.returncode != 0:
        raise AssertionError(f"git {args} failed in {cwd} (rc={r.returncode}):\n{r.stderr}\n{r.stdout}")
    return r


def make_signed_flux_app(app_path: Path, short_ver: str = "1.70.1000", build_ver: str = "1000"):
    macos = app_path / "Contents/MacOS"
    ext_macos = app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS"
    xpc_macos = app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/MacOS"
    for d in (macos, ext_macos, xpc_macos, app_path / "Contents/Resources"):
        d.mkdir(parents=True, exist_ok=True)
    host_exe = macos / "FluxMarkdown"
    host_exe.write_text("#!/bin/sh\nif [ \"$1\" = \"--default-md-state\" ]; then echo 'none'; exit 0; fi\nexit 0\n", encoding="utf-8")
    os.chmod(host_exe, 0o755)
    ext_exe = ext_macos / "MarkdownPreview"
    ext_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    os.chmod(ext_exe, 0o755)
    xpc_exe = xpc_macos / "FluxMarkdownSearchLauncher"
    xpc_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    os.chmod(xpc_exe, 0o755)
    (app_path / "Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdown</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{short_ver}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build_ver}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    (app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>\n'
        '  <key>CFBundleExecutable</key><string>MarkdownPreview</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{short_ver}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build_ver}</string>\n'
        '  <key>NSExtension</key><dict><key>NSExtensionPointIdentifier</key><string>com.apple.quicklook.preview</string></dict>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    (app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    for target in (
        app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc",
        app_path / "Contents/PlugIns/MarkdownPreview.appex",
        app_path,
    ):
        r = run_cmd(["/usr/bin/codesign", "--force", "--sign", "-", str(target)])
        if r.returncode != 0:
            raise AssertionError(f"codesign failed for {target}: {r.stderr}")


def init_git_repo(repo: Path):
    run_git_checked(["init", "-b", "master"], cwd=repo)
    run_git_checked(["config", "user.email", "test@example.com"], cwd=repo)
    run_git_checked(["config", "user.name", "Test"], cwd=repo)
    run_git_checked(["config", "commit.gpgsign", "false"], cwd=repo)


class Round34ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-01 (P0): Round 33 Git tests stay isolated even when caller exports GIT_DIR/GIT_WORK_TREE
    # ------------------------------------------------------------------
    def test_b34_01_round33_git_env_isolation_preserves_caller_worktree(self):
        with tempfile.TemporaryDirectory(prefix="r34-b01-") as td:
            sentinel_repo = Path(td) / "caller-repo"
            sentinel_repo.mkdir()
            init_git_repo(sentinel_repo)
            sentinel = sentinel_repo / "sentinel.txt"
            sentinel.write_text("committed\n", encoding="utf-8")
            run_git_checked(["add", "sentinel.txt"], cwd=sentinel_repo)
            run_git_checked(["commit", "-m", "init"], cwd=sentinel_repo)
            head_before = run_git_checked(["rev-parse", "HEAD"], cwd=sentinel_repo).stdout.strip()
            # Unstaged tracked edit that a non-isolated `git reset --hard` would wipe out!
            sentinel.write_text("UNSTAGED_SENTINEL_EDIT\n", encoding="utf-8")

            r = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(ROOT / "scripts/tests/round33-scripts-hardening.test.py"),
                    "Round33ScriptsHardeningTests.test_b33_07_and_11_and_15_release_repo_guard_hardening",
                    "Round33ScriptsHardeningTests.test_b33_10_and_13_no_follow_tags_and_handoff_refresh",
                ],
                env={
                    "GIT_DIR": str(sentinel_repo / ".git"),
                    "GIT_WORK_TREE": str(sentinel_repo),
                },
                timeout=60,
            )
            self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "UNSTAGED_SENTINEL_EDIT\n")
            head_after = run_git_checked(["rev-parse", "HEAD"], cwd=sentinel_repo).stdout.strip()
            self.assertEqual(head_after, head_before)

    # ------------------------------------------------------------------
    # B-02 (P1) & B-15 (P2): publish-release.sh checkpoint write failure & status write failure
    # ------------------------------------------------------------------
    def test_b34_02_and_15_publish_release_checkpoint_and_status_failure(self):
        pub_src = (ROOT / "scripts/publish-release.sh").read_text(encoding="utf-8")
        # Extract atomic_write_status + write_durable_checkpoint + record functions directly from source
        start_idx = pub_src.index("atomic_write_status()")
        end_idx = pub_src.index("\ncleanup() {")
        helpers_src = pub_src[start_idx:end_idx]

        with tempfile.TemporaryDirectory(prefix="r34-b02-") as td:
            root = Path(td)
            state_file = root / "publication-status.txt"
            ver_state_file = root / "publication-status-v1.70.1000.txt"
            cp_file = root / "publication-checkpoint-v1.70.1000.json"
            manifest_file = root / "release-manifest-v1.70.1000.json"
            manifest_bytes = (
                json.dumps({"version": "1.70.1000", "commit": "a" * 40, "artifacts": {}}, sort_keys=True) + "\n"
            ).encode("utf-8")
            manifest_file.write_bytes(manifest_bytes)
            manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
            state_file.write_text("PRIOR_SHARED_STATUS\n", encoding="utf-8")
            ver_state_file.write_text("PRIOR_VERSIONED_STATUS\n", encoding="utf-8")
            orig_cp_bytes = (
                json.dumps({
                    "version": "1.70.1000",
                    "manifest_sha256": manifest_sha,
                    "github": "pending",
                    "sparkle": "pending",
                    "homebrew": "pending",
                }, indent=2, sort_keys=True) + "\n"
            ).encode("utf-8")
            cp_file.write_bytes(orig_cp_bytes)
            # B34-02 & B35-16: Supply real publisher variables (`LOCK_HELD`, `CHECKOUT_LOCK_HELD`,
            # `NEW_FULL_VERSION`, real `MANIFEST_PATH` + `MANIFEST_SHA256`), call `record "$line" 1`,
            # let real Python pass manifest verification, and fail ONLY on the checkpoint-save call
            # with a unique invocation marker!
            fake_bin = root / "fake-bin"
            fake_bin.mkdir()
            cp_save_marker = root / "checkpoint-save-invoked.marker"
            fake_py = fake_bin / "python3"
            fake_py.write_text(
                "#!/bin/sh\n"
                f'if [ "$#" -ge 2 ] && [ "$1" = "-" ] && [ "$2" = {json.dumps(str(cp_file))} ]; then\n'
                f'  printf "CP_SAVE_CALLED\\n" > {json.dumps(str(cp_save_marker))}\n'
                '  echo "INJECTED_CHECKPOINT_SAVE_IO_ERROR" >&2\n'
                '  exit 1\n'
                'fi\n'
                f'exec {json.dumps(sys.executable)} "$@"\n',
                encoding="utf-8",
            )
            os.chmod(fake_py, 0o755)
            driver_b02 = root / "driver-b02.sh"
            driver_b02.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                "LOCK_HELD=1\nCHECKOUT_LOCK_HELD=1\nHAS_DURABLE_COMPLETE_CHECKPOINT=0\n"
                f"NEW_FULL_VERSION=1.70.1000\nMANIFEST_PATH={json.dumps(str(manifest_file))}\n"
                f"MANIFEST_SHA256={json.dumps(manifest_sha)}\n"
                f"CHECKPOINT_FILE={json.dumps(str(cp_file))}\n"
                f"STATE_FILE={json.dumps(str(state_file))}\n"
                f"VERSIONED_STATE_FILE={json.dumps(str(ver_state_file))}\n"
                "GITHUB_CHANNEL_STATUS=complete\nSPARKLE_CHANNEL_STATUS=complete\nHOMEBREW_CHANNEL_STATUS=complete\n"
                "DURABLE_GITHUB_STATUS=pending\nDURABLE_SPARKLE_STATUS=pending\nDURABLE_HOMEBREW_STATUS=pending\n"
                + helpers_src
                + '\nrecord "github=complete sparkle=complete homebrew=complete (v1.70.1000)" 1\necho UNEXPECTED_COMPLETED\n',
                encoding="utf-8",
            )
            r_b02 = run_cmd(
                ["bash", str(driver_b02)],
                env={"PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"},
            )
            self.assertNotEqual(r_b02.returncode, 0, msg="Checkpoint write failure must abort record()!")
            self.assertTrue(
                cp_save_marker.is_file(),
                msg=f"Driver must reach actual checkpoint save call before failing! stderr={r_b02.stderr!r}",
            )
            self.assertIn("INJECTED_CHECKPOINT_SAVE_IO_ERROR", r_b02.stderr)
            self.assertNotIn("UNEXPECTED_COMPLETED", r_b02.stdout)
            self.assertEqual(cp_file.read_bytes(), orig_cp_bytes, "Prior durable checkpoint bytes must be preserved on write failure")
            self.assertEqual(state_file.read_text(encoding="utf-8"), "PRIOR_SHARED_STATUS\n")
            self.assertEqual(ver_state_file.read_text(encoding="utf-8"), "PRIOR_VERSIONED_STATUS\n")

            # B-15: Inject payload write failure after mktemp creates the temp file -> prior status must survive intact!
            fake_bin2 = root / "fake-bin2"
            fake_bin2.mkdir()
            ro_tmp = root / ".status.ro.tmp"
            ro_tmp.write_text("", encoding="utf-8")
            os.chmod(ro_tmp, 0o444)
            fake_mktemp = fake_bin2 / "mktemp"
            fake_mktemp.write_text(f"#!/bin/sh\necho {json.dumps(str(ro_tmp))}\n", encoding="utf-8")
            os.chmod(fake_mktemp, 0o755)
            driver_b15 = root / "driver-b15.sh"
            driver_b15.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + helpers_src
                + f"\nif atomic_write_status {json.dumps(str(state_file))} 'SHOULD_NOT_REPLACE'; then echo UNEXPECTED_OK; exit 0; else exit 42; fi\n",
                encoding="utf-8",
            )
            try:
                r_b15 = run_cmd(
                    ["bash", str(driver_b15)],
                    env={"PATH": f"{fake_bin2}:{os.environ.get('PATH', '')}"},
                )
            finally:
                if ro_tmp.exists():
                    os.chmod(ro_tmp, 0o600)
            self.assertEqual(r_b15.returncode, 42, msg=r_b15.stdout + "\n" + r_b15.stderr)
            self.assertNotIn("UNEXPECTED_OK", r_b15.stdout)
            self.assertEqual(state_file.read_text(encoding="utf-8"), "PRIOR_SHARED_STATUS\n")
            self.assertFalse(ro_tmp.exists(), "Failed atomic_write_status must clean up its owned temp file")

    # ------------------------------------------------------------------
    # B-03 (P1) & B-04 (P1): release-repo-guard.sh SIGTERM cleanup & reftable refusal
    # ------------------------------------------------------------------
    def test_b34_03_and_04_release_repo_guard_signal_and_backend(self):
        with tempfile.TemporaryDirectory(prefix="r34-b03-") as td:
            repo = Path(td) / "repo"
            repo.mkdir()
            init_git_repo(repo)
            (repo / "f.txt").write_text("v1\n", encoding="utf-8")
            run_git_checked(["add", "f.txt"], cwd=repo)
            run_git_checked(["commit", "-m", "c1"], cwd=repo)
            old_oid = run_git_checked(["rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run_git_checked(["checkout", "-b", "other"], cwd=repo)
            (repo / "f.txt").write_text("v2\n", encoding="utf-8")
            run_git_checked(["commit", "-am", "c2"], cwd=repo)
            new_oid = run_git_checked(["rev-parse", "HEAD"], cwd=repo).stdout.strip()
            run_git_checked(["checkout", "master"], cwd=repo)

            # B-03: Hold external refs/heads/master.lock so helper acquires HEAD.lock and waits;
            # send SIGTERM to the Python helper and verify HEAD.lock is removed while master.lock stays!
            master_lock = repo / ".git/refs/heads/master.lock"
            head_lock = repo / ".git/HEAD.lock"
            master_lock.write_text("external-owner\n", encoding="utf-8")
            try:
                guard_py_driver = (
                    "import os, sys\n"
                    "exec(os.environ['FLUX_GIT_INDEX_SYNC_PY'], globals())\n"
                    f"advance_branch_ref_checked({json.dumps(str(repo))}, 'refs/heads/master', {json.dumps(new_oid)}, {json.dumps(old_oid)}, 'test')\n"
                )
                cmd = (
                    f"source {shlex.quote(str(ROOT / 'scripts/release-repo-guard.sh'))} && "
                    f"export FLUX_GIT_INDEX_LOCK_TIMEOUT=10 && "
                    f"exec {shlex.quote(sys.executable)} -B -c {shlex.quote(guard_py_driver)}"
                )
                proc = subprocess.Popen(
                    ["bash", "-c", cmd],
                    cwd=str(ROOT),
                    env=clean_git_env(),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                try:
                    dl = time.monotonic() + 5.0
                    while time.monotonic() < dl and not head_lock.exists() and proc.poll() is None:
                        time.sleep(0.02)
                    if not head_lock.exists():
                        o_dbg, e_dbg = proc.communicate(timeout=2)
                        self.fail(f"Helper did not acquire HEAD.lock (rc={proc.returncode}): stdout={o_dbg!r} stderr={e_dbg!r}")
                    os.kill(proc.pid, signal.SIGTERM)
                    out, err = proc.communicate(timeout=5)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait(timeout=2)
                self.assertEqual(proc.returncode, 143, msg=f"Expected 143 (128+SIGTERM), got {proc.returncode}: {err}")
                self.assertFalse(head_lock.exists(), "Owned HEAD.lock must be cleaned up on SIGTERM!")
                self.assertTrue(master_lock.exists(), "Externally owned master.lock must remain untouched!")
                self.assertEqual(master_lock.read_text(encoding="utf-8"), "external-owner\n")
            finally:
                master_lock.unlink(missing_ok=True)
                head_lock.unlink(missing_ok=True)

            # B-04: Non-'files' ref backend (reftable) MUST refuse BEFORE mutating refs/heads/master!
            fake_bin = Path(td) / "fake-git-bin"
            fake_bin.mkdir()
            real_git = shutil.which("git")
            fake_git = fake_bin / "git"
            fake_git.write_text(
                f"#!/bin/sh\n"
                f"for a in \"$@\"; do\n"
                f"  if [ \"$a\" = \"--show-ref-format\" ]; then echo reftable; exit 0; fi\n"
                f"done\n"
                f"exec {json.dumps(real_git)} \"$@\"\n",
                encoding="utf-8",
            )
            os.chmod(fake_git, 0o755)
            r_b04 = run_cmd(
                [
                    "bash", "-c",
                    f"source {shlex.quote(str(ROOT / 'scripts/release-repo-guard.sh'))} && "
                    f"exec {shlex.quote(sys.executable)} -B -c {shlex.quote(guard_py_driver)}",
                ],
                env={"PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"},
            )
            self.assertNotEqual(r_b04.returncode, 0)
            self.assertIn("reftable", r_b04.stderr.lower())
            self.assertEqual(run_git_checked(["rev-parse", "refs/heads/master"], cwd=repo).stdout.strip(), old_oid)
            self.assertEqual(run_git_checked(["symbolic-ref", "HEAD"], cwd=repo).stdout.strip(), "refs/heads/master")

    # ------------------------------------------------------------------
    # B-05 (P1) & B-06 (P1): install-flux-markdown.sh source preservation & recovery classifier
    # ------------------------------------------------------------------
    def test_b34_05_and_06_vendor_installer_source_and_recovery_classifier(self):
        vendor_src = (ROOT / "scripts/install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertNotIn("python3", vendor_src.lower(), "Vendor installer must never depend on python3!")

        with tempfile.TemporaryDirectory(prefix="r34-b05-") as td:
            root = Path(td)
            src_dir = root / "D"
            src_app = src_dir / "FluxMarkdown.app"
            make_signed_flux_app(src_app)
            marker = src_app / "Contents/Resources/source-sentinel.txt"
            marker.write_text("KEEP_SOURCE\n", encoding="utf-8")
            # Re-sign after adding sentinel so codesign --verify passes!
            r_sign = run_cmd(["/usr/bin/codesign", "--force", "--sign", "-", str(src_app)])
            self.assertEqual(r_sign.returncode, 0, msg=r_sign.stderr)
            src_stat_before = os.stat(src_app)

            # B-05: --appdir /D/new/.. where `new` does not exist MUST fail BEFORE mkdir and preserve source!
            appdir_tricky = str(src_dir / "new" / "..")
            r_b05 = run_cmd(
                ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", appdir_tricky],
            )
            self.assertNotEqual(r_b05.returncode, 0, msg="Must reject '..' traversal after nonexistent component!")
            self.assertFalse((src_dir / "new").exists(), "Must NOT create intermediate nonexistent directory before rejecting!")
            src_stat_after = os.stat(src_app)
            self.assertEqual((src_stat_after.st_dev, src_stat_after.st_ino), (src_stat_before.st_dev, src_stat_before.st_ino))
            self.assertEqual(marker.read_text(encoding="utf-8"), "KEEP_SOURCE\n")

            # B-06: Destination-aware classifier treats another installed copy with valid absolute path
            # as `absent` when destination app is absent, in BOTH snapshot AND recovery paths!
            fn_start = vendor_src.index("parse_ql_election_output()")
            fn_end = vendor_src.index("snapshot_ql_election()")
            helper_block = vendor_src[fn_start:fn_end]
            absent_target = root / "AppDir" / "FluxMarkdown.app"
            other_pk_out = "+    com.xykong.Markdown.QuickLook(1.70.1000) /Applications/Other/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\n"
            no_path_pk_out = "+    com.xykong.Markdown.QuickLook(1.70.1000)\n"
            driver_b06 = root / "driver-b06.sh"
            driver_b06.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + helper_block
                + f"\na=$(classify_ql_election_for_target {json.dumps(other_pk_out)} {json.dumps(str(absent_target))})\n"
                + f"b=$(classify_ql_election_for_target {json.dumps(no_path_pk_out)} {json.dumps(str(absent_target))})\n"
                + 'printf "OTHER=%s\\nNOPATH=%s\\n" "$a" "$b"\n',
                encoding="utf-8",
            )
            r_b06 = run_cmd(["bash", str(driver_b06)])
            self.assertEqual(r_b06.returncode, 0, msg=r_b06.stderr)
            self.assertIn("OTHER=absent", r_b06.stdout)
            self.assertIn("NOPATH=unmatched", r_b06.stdout)
            # Confirm recovery path uses classify_ql_election_for_target (not raw parse_ql_election_output)!
            self.assertIn('rip_live_elec=$(classify_ql_election_for_target "$rip_pk_out" "$target")', vendor_src)

    # ------------------------------------------------------------------
    # B-07 (P1), B-20 (P2), B-21 (P2), B-22 (P2): update-homebrew-cask.sh refresh, finalize, push cmd
    # ------------------------------------------------------------------
    def test_b34_07_and_20_and_21_and_22_homebrew_refresh_finalize_and_push_cmd(self):
        with tempfile.TemporaryDirectory(prefix="r34-b07-") as td:
            root = Path(td)
            # 1. Separate FluxMarkdown-like checkout with .version ADVANCED to 1.71.1001 and NO local DMG!
            proj = root / "flux-checkout"
            proj.mkdir()
            init_git_repo(proj)
            (proj / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/update-homebrew-cask.sh", proj / "scripts/update-homebrew-cask.sh")
            shutil.copy2(ROOT / "scripts/release-repo-guard.sh", proj / "scripts/release-repo-guard.sh")
            (proj / ".version").write_text("1.71.1001\n", encoding="utf-8")
            art_dir = proj / "build/artifacts"
            art_dir.mkdir(parents=True)
            dmg_sha = "1" * 64
            inst_sha = "2" * 64
            mf_path = art_dir / "release-manifest-v1.70.1000.json"
            mf_payload = json.dumps({
                "version": "1.70.1000",
                "commit": "a" * 40,
                "sha256": {
                    "build/artifacts/FluxMarkdown-1.70.1000.dmg": dmg_sha,
                    "scripts/install-flux-markdown.sh": inst_sha,
                },
            }, indent=2) + "\n"
            mf_path.write_text(mf_payload, encoding="utf-8")
            mf_sha = hashlib.sha256(mf_path.read_bytes()).hexdigest()
            run_git_checked(["add", ".version"], cwd=proj)
            run_git_checked(["commit", "-m", "advance version"], cwd=proj)

            # 2. Bare origin tap + local tap clone with unrelated history
            tap_remote = root / "tap-origin.git"
            run_git_checked(["init", "--bare", str(tap_remote)], cwd=root)
            tap_dir = root / "homebrew-tap"
            tap_dir.mkdir()
            init_git_repo(tap_dir)
            (tap_dir / "Casks").mkdir()
            (tap_dir / "Drafts").mkdir()
            (tap_dir / "Casks/flux-markdown.rb").write_text('cask "flux-markdown" do\n  version "1.69.999"\nend\n', encoding="utf-8")
            (tap_dir / "Drafts/flux-markdown-official.rb").write_text('cask "flux-markdown" do\n  version "1.69.999"\nend\n', encoding="utf-8")
            (tap_dir / "README.md").write_text("v1\n", encoding="utf-8")
            run_git_checked(["add", "."], cwd=tap_dir)
            run_git_checked(["commit", "-m", "initial casks"], cwd=tap_dir)
            base_oid = run_git_checked(["rev-parse", "HEAD"], cwd=tap_dir).stdout.strip()
            run_git_checked(["remote", "add", "origin", str(tap_remote)], cwd=tap_dir)
            run_git_checked(["push", "-u", "origin", "master"], cwd=tap_dir)

            # Advance remote tap master with an unrelated README-only commit via a second clone
            tap_pusher = root / "tap-pusher"
            run_git_checked(["clone", str(tap_remote), str(tap_pusher)], cwd=root)
            run_git_checked(["config", "user.email", "test@example.com"], cwd=tap_pusher)
            run_git_checked(["config", "user.name", "Test"], cwd=tap_pusher)
            run_git_checked(["config", "commit.gpgsign", "false"], cwd=tap_pusher)
            (tap_pusher / "README.md").write_text("v2 unrelated readme\n", encoding="utf-8")
            run_git_checked(["commit", "-am", "docs: readme"], cwd=tap_pusher)
            readme_oid = run_git_checked(["rev-parse", "HEAD"], cwd=tap_pusher).stdout.strip()
            run_git_checked(["push", "origin", "master"], cwd=tap_pusher)

            # Seed pending manual handoff for OLDER version 1.70.1000 bound to base_oid
            pending_file = tap_dir / ".flux-cask-pending-v1.70.1000.json"
            pending_file.write_text(
                json.dumps({
                    "schema_version": 2,
                    "version": "1.70.1000",
                    "tap_has_origin": True,
                    "tap_repo": "xykong/homebrew-tap",
                    "manifest_sha256": mf_sha,
                    "dmg_sha256": dmg_sha,
                    "expected_base_oid": base_oid,
                    "local_test_origin": True,
                }, indent=2) + "\n",
                encoding="utf-8",
            )

            # Run documented refresh command FROM proj checkout (unrelated history, newer .version, no local DMG!)
            r_ref = run_cmd(
                ["bash", str(proj / "scripts/update-homebrew-cask.sh"), "--refresh-handoff-base", "1.70.1000"],
                cwd=proj,
                env={
                    "HOMEBREW_TAP_DIR": str(tap_dir),
                    "FLUX_ALLOW_LOCAL_TAP_ORIGIN": "1",
                },
            )
            self.assertEqual(r_ref.returncode, 0, msg=r_ref.stdout + "\n" + r_ref.stderr)
            self.assertFalse((proj / ".git/FETCH_HEAD").exists(), "Must NOT fetch inside FluxMarkdown checkout!")
            self.assertTrue((tap_dir / ".git/FETCH_HEAD").exists(), "Must fetch inside homebrew-tap checkout!")
            updated_pending = json.loads(pending_file.read_text(encoding="utf-8"))
            self.assertEqual(updated_pending["expected_base_oid"], readme_oid)

            # B-21: Verify formal manifest-bound finalizer fails closed when publish-release.sh lacks +x or checkpoint missing
            hb_src = (ROOT / "scripts/update-homebrew-cask.sh").read_text(encoding="utf-8")
            wr_s = hb_src.index("write_homebrew_verified_receipt()")
            wr_e = hb_src.index("PY_WRITE_HB_REC\n}", wr_s) + len("PY_WRITE_HB_REC\n}")
            wr_block = hb_src[wr_s:wr_e]
            fn_s = hb_src.index("record_verified_homebrew_and_finalize_publisher()")
            fn_e = hb_src.index("    # B26-18: Resolve expected tree modes", fn_s)
            fin_block = hb_src[fn_s:fn_e]
            fake_pub = proj / "scripts/publish-release.sh"
            fake_pub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(fake_pub, 0o644)  # NOT executable!
            cp_v = art_dir / "publication-checkpoint-v1.70.1000.json"
            cp_v.write_text(json.dumps({"version": "1.70.1000", "manifest_sha256": mf_sha, "homebrew": "pending"}), encoding="utf-8")
            driver_b21 = root / "driver-b21.sh"
            driver_b21.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                "release_tap_lock() { :; }\n"
                f"SCRIPT_DIR={json.dumps(str(proj / 'scripts'))}\n"
                f"ARTIFACTS_DIR={json.dumps(str(art_dir))}\n"
                f"TAP_DIR={json.dumps(str(tap_dir))}\n"
                f"PENDING_MANUAL_FILE={json.dumps(str(pending_file))}\n"
                "VERSION=1.70.1000\nCANONICAL_TAP_VERIFIED=1\n"
                f"MANIFEST_RECORD_SHA256={json.dumps(mf_sha)}\n"
                f"HANDOFF_DMG_SHA256={json.dumps(dmg_sha)}\n"
                f"RENDERED_TAP_SHA256={'3'*64}\nRENDERED_OFFICIAL_SHA256={'4'*64}\n"
                "EXPECTED_TAP_REPO_LOWER=xykong/homebrew-tap\n"
                + wr_block
                + "\n"
                + fin_block
                + f"\nrecord_verified_homebrew_and_finalize_publisher {json.dumps(readme_oid)}\n",
                encoding="utf-8",
            )
            r_b21 = run_cmd(["bash", str(driver_b21)])
            self.assertNotEqual(r_b21.returncode, 0, msg="Non-executable publish-release.sh must fail finalization!")
            self.assertIn("not executable", r_b21.stderr.lower())
            self.assertTrue((art_dir / "homebrew-verified-v1.70.1000.json").is_file(), "Receipt must survive failed finalization")

            # B-22: Printed recovery push command includes --no-follow-tags and does NOT push local annotated tags!
            m_cmd = re.search(r"git push --no-follow-tags origin \$\{LOCAL_HEAD_OID\}:refs/heads/master", hb_src)
            self.assertIsNotNone(m_cmd, "Printed recovery push command must include --no-follow-tags!")
            run_git_checked(["config", "push.followTags", "true"], cwd=tap_pusher)
            (tap_pusher / "Casks/flux-markdown.rb").write_text('cask "flux-markdown" do\n  version "1.70.1000"\nend\n', encoding="utf-8")
            run_git_checked(["commit", "-am", "update cask"], cwd=tap_pusher)
            new_cask_oid = run_git_checked(["rev-parse", "HEAD"], cwd=tap_pusher).stdout.strip()
            run_git_checked(["tag", "-a", "local-unpublished-tag", "-m", "private tag"], cwd=tap_pusher)
            run_git_checked(["push", "--no-follow-tags", "origin", f"{new_cask_oid}:refs/heads/master"], cwd=tap_pusher)
            remote_refs = run_git_checked(["ls-remote", str(tap_remote)], cwd=root).stdout
            self.assertIn(new_cask_oid, remote_refs)
            self.assertNotIn("local-unpublished-tag", remote_refs)

    # ------------------------------------------------------------------
    # B-08 (P1) & B-17 (P2): create_macports_tarball.sh unclassifiable manifest & mode-only Portfile edit
    # ------------------------------------------------------------------
    def test_b34_08_and_17_macports_manifest_and_mode_edit(self):
        mp_src = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        pattern = r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" <<\'PYEOF\'\n(.*?)\nPYEOF'
        fin_block = re.findall(pattern, mp_src, re.DOTALL)[0]
        with tempfile.TemporaryDirectory(prefix="r34-b08-") as td:
            root = Path(td)
            repo = root / "repo"
            repo.mkdir()
            init_git_repo(repo)
            (repo / "macports").mkdir()
            pf = repo / "macports/Portfile"
            orig_pf = (
                "github.setup xykong flux-markdown 1.66.972 v\n"
                "checksums rmd160 0000000000000000000000000000000000000000 \\\n"
                "          sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n"
                "          size 10\n"
            )
            pf.write_text(orig_pf, encoding="utf-8")
            (repo / ".version").write_text("1.66.973\n", encoding="utf-8")
            run_git_checked(["add", "."], cwd=repo)
            run_git_checked(["commit", "-m", "init"], cwd=repo)
            commit_oid = run_git_checked(["rev-parse", "HEAD"], cwd=repo).stdout.strip()

            art = repo / "build/artifacts"
            art.mkdir(parents=True)
            staged_tar = root / "staged.tar.gz"
            staged_tar.write_bytes(b"REBUILT_DIFFERENT_TARBALL_BYTES")
            existing_tar = art / "FluxMarkdown-1.66.973-macports-source.tar.gz"
            existing_tar.write_bytes(b"ORIGINAL_FROZEN_TARBALL_BYTES")
            orig_sha = hashlib.sha256(existing_tar.read_bytes()).hexdigest()
            # Trailing space in latest-only release-manifest.json version!
            (art / "release-manifest.json").write_text(
                json.dumps({
                    "version": "1.66.973 ",
                    "sha256": {
                        "build/artifacts/FluxMarkdown-1.66.973-macports-source.tar.gz": orig_sha,
                    },
                }),
                encoding="utf-8",
            )

            r_b08 = run_cmd(
                [sys.executable, "-B", "-", str(staged_tar), str(existing_tar), "1.66.973", str(pf), commit_oid],
                cwd=repo,
                input_text=fin_block,
                env={
                    "FLUX_PORTFILE_INTENT_OUT": str(root / "pf-intent.json"),
                    "FLUX_PORTFILE_DIGEST_OUT": str(root / "pf-digest.sha256"),
                },
            )
            self.assertNotEqual(r_b08.returncode, 0, msg="Must refuse overwriting tarball bound by unclassifiable manifest!")
            self.assertIn("unclassifiable version", r_b08.stderr.lower(), msg=r_b08.stderr)
            self.assertEqual(existing_tar.read_bytes(), b"ORIGINAL_FROZEN_TARBALL_BYTES")
            self.assertEqual(pf.read_text(encoding="utf-8"), orig_pf)
            staged_copies = list(art.glob(".FluxMarkdown-1.66.973-rebuilt-mismatch-*.tar.gz"))
            self.assertEqual(len(staged_copies), 1, "Rebuilt copy should be staged separately")

        # B-17: Verify mode-only concurrent Portfile change triggers displaced-file mismatch check!
        self.assertIn("(displaced_pf_stat.st_mode & 0o7777) != (pre_write_stat.st_mode & 0o7777)", mp_src)

    # ------------------------------------------------------------------
    # B-09 (P1), B-10 (P1), B-25 (P2), B-26 (P2): Diagnostics safety, physical traversal, forced cleanup
    # ------------------------------------------------------------------
    def test_b34_09_and_10_and_25_and_26_diagnostics_safety_and_forced_cleanup(self):
        with tempfile.TemporaryDirectory(prefix="r34-b09-") as td:
            root = Path(td)
            app_a = root / "A/FluxMarkdown.app"
            app_b = root / "B/FluxMarkdown.app"
            make_signed_flux_app(app_a, short_ver="1.1.1", build_ver="111")
            make_signed_flux_app(app_b, short_ver="2.2.2", build_ver="222")
            (root / "B/sub").mkdir(parents=True)
            os.symlink(str(root / "B/sub"), str(root / "A/link"))

            res_a = app_a / "Contents/Resources"
            before_files = sorted(p.name for p in res_a.iterdir())

            # B-09: Reject BOTH explicit and implicit (cwd) output inside inspected app for all 3 collectors!
            for argv, workdir in (
                (["bash", str(ROOT / "scripts/collect-update-evidence.sh"), str(app_a), str(res_a)], root),
                (["bash", str(ROOT / "scripts/collect-update-evidence.sh"), str(app_a)], res_a),
                (["bash", str(ROOT / "scripts/diagnose-update.sh"), "--duration", "1", "--app", str(app_a), "--output", str(res_a)], root),
                (["bash", str(ROOT / "scripts/diagnose-update.sh"), "--duration", "1", "--app", str(app_a)], res_a),
                (["bash", str(ROOT / "scripts/diagnose-quicklook-session.sh"), "--no-ui", "--duration", "1", "--app", str(app_a), "--output", str(res_a)], root),
                (["bash", str(ROOT / "scripts/diagnose-quicklook-session.sh"), "--no-ui", "--duration", "1", "--app", str(app_a)], res_a),
            ):
                r = run_cmd(argv, cwd=workdir)
                self.assertEqual(r.returncode, 2, msg=f"Expected exit 2 for {argv} (cwd={workdir}), got {r.returncode}: {r.stderr}")
                self.assertEqual(sorted(p.name for p in res_a.iterdir()), before_files, f"Must not write into app for {argv}")

            # B-25: Symlink traversal `A/link/../FluxMarkdown.app` physically resolves to B (2.2.2), NOT A (1.1.1)!
            out_dir = root / "diag-out"
            out_dir.mkdir()
            tricky_app = str(root / "A/link/../FluxMarkdown.app")
            stub_bin = root / "stubs"
            stub_bin.mkdir()
            for name, body in (
                ("codesign", "#!/bin/sh\nexit 0\n"),
                ("log", "#!/bin/sh\nexit 0\n"),
                ("xattr", "#!/bin/sh\nexit 0\n"),
                ("pgrep", "#!/bin/sh\nexit 1\n"),
            ):
                p = stub_bin / name
                p.write_text(body, encoding="utf-8")
                os.chmod(p, 0o755)
            r_ev = run_cmd(
                ["bash", str(ROOT / "scripts/collect-update-evidence.sh"), tricky_app, str(out_dir)],
                env={
                    "FLUX_CODESIGN_BIN": str(stub_bin / "codesign"),
                    "FLUX_LOG_BIN": str(stub_bin / "log"),
                    "FLUX_XATTR_BIN": str(stub_bin / "xattr"),
                    "FLUX_PGREP_BIN": str(stub_bin / "pgrep"),
                },
            )
            self.assertEqual(r_ev.returncode, 0, msg=r_ev.stdout + "\n" + r_ev.stderr)
            ev_dirs = list(out_dir.glob("flux-update-evidence.*"))
            self.assertEqual(len(ev_dirs), 1)
            ver_txt = (ev_dirs[0] / "app-CFBundleShortVersionString.txt").read_text(encoding="utf-8")
            self.assertIn("2.2.2", ver_txt, f"Expected physical target B (2.2.2), got:\n{ver_txt}")
            self.assertNotIn("1.1.1", ver_txt)

            # B-10: Verify both diagnose-update.sh and diagnose-quicklook-session.sh track packaging PGIDs
            # and withhold shareable.zip while preserving temp working paths on exit 125!
            du_src = (ROOT / "scripts/diagnose-update.sh").read_text(encoding="utf-8")
            dq_src = (ROOT / "scripts/diagnose-quicklook-session.sh").read_text(encoding="utf-8")
            self.assertIn("FLUX_PKG_UNRESOLVED_PGID_FILE", du_src)
            self.assertIn("packagingPreservedStage=", du_src)
            self.assertIn("FLUX_PKG_UNRESOLVED_PGID_FILE", dq_src)
            self.assertIn("archive-preserved-temp-zip=", dq_src)

            # B-26: diagnose-quicklook.sh must NOT report `passed` when codesign leader exits 0 leaving lingering worker!
            lingering_codesign = root / "codesign-linger.sh"
            lingering_codesign.write_text(
                "#!/bin/sh\n/bin/sleep 10 &\nexit 0\n",
                encoding="utf-8",
            )
            os.chmod(lingering_codesign, 0o755)
            ok_stub = root / "ok-stub.sh"
            ok_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(ok_stub, 0o755)
            r_ql = run_cmd(
                ["bash", str(ROOT / "scripts/diagnose-quicklook.sh"), "--app", str(app_b)],
                env={
                    "FLUX_DIAG_CMD_TIMEOUT": "2",
                    "FLUX_DIAG_CODESIGN_BIN": str(lingering_codesign),
                    "FLUX_DIAG_SPCTL_BIN": str(ok_stub),
                    "FLUX_DIAG_PLUGINKIT_BIN": str(ok_stub),
                },
                timeout=15,
            )
            self.assertIn("app_signature_verification=inconclusive-forced-cleanup", r_ql.stdout, msg=r_ql.stdout + "\n" + r_ql.stderr)
            self.assertNotIn("app_signature_verification=passed", r_ql.stdout)

    # ------------------------------------------------------------------
    # B-11 (P1), B-12 (P1), B-27 (P2): WebKit & Issue 64 supervisors
    # ------------------------------------------------------------------
    def test_b34_11_and_12_and_27_webkit_and_issue64_supervisors(self):
        with tempfile.TemporaryDirectory(prefix="r34-b11-") as td:
            root = Path(td)

            # B-11: Hold exclusive flock on FLUX_STAGE_CHILD_PGIDS_FILE past budget; child gate MUST NOT open!
            wk_src = (ROOT / "scripts/test-renderer-webkit.sh").read_text(encoding="utf-8")
            fn_s = wk_src.index("run_bounded_group()")
            fn_e = wk_src.index("\nCOMPILE_TIMEOUT=", fn_s)
            wk_fn = wk_src[fn_s:fn_e]
            reg_file = root / "child-pgids.txt"
            reg_file.write_text("", encoding="utf-8")
            sentinel_ran = root / "sentinel-ran.txt"
            sentinel_cmd = root / "sentinel-cmd.sh"
            sentinel_cmd.write_text(f"#!/bin/sh\necho RAN > {json.dumps(str(sentinel_ran))}\nexit 0\n", encoding="utf-8")
            os.chmod(sentinel_cmd, 0o755)

            probe_dir = root / "probe"
            probe_dir.mkdir()
            driver_b11 = root / "driver-b11.sh"
            driver_b11.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                f"PROBE_DIR={json.dumps(str(probe_dir))}\n"
                f"UNRESOLVED_GROUP_MARKER={json.dumps(str(probe_dir / '.unresolved'))}\n"
                "UNRESOLVED_GROUP_DETECTED=0\nRUN_BOUNDED_SEQ=0\n"
                + wk_fn
                + f"\nrun_bounded_group 0.3 {json.dumps(str(sentinel_cmd))}\n",
                encoding="utf-8",
            )
            lock_fd = os.open(str(reg_file), os.O_RDWR)
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
                t0 = time.monotonic()
                r_b11 = run_cmd(
                    ["bash", str(driver_b11)],
                    env={"FLUX_STAGE_CHILD_PGIDS_FILE": str(reg_file)},
                    timeout=10,
                )
                elapsed = time.monotonic() - t0
            finally:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                os.close(lock_fd)
            self.assertEqual(r_b11.returncode, 124, msg=f"Expected timeout 124 while registry locked, got {r_b11.returncode}: {r_b11.stderr}")
            self.assertLess(elapsed, 4.0, "Supervisor must not block unboundedly on locked registry")
            self.assertFalse(sentinel_ran.exists(), "Child executable must NOT run after deadline expired during registration!")

            # B-12 & B-27: Extract run_supervised_step + cleanup from test-issue64-product-export.sh
            exp_src = (ROOT / "scripts/test-issue64-product-export.sh").read_text(encoding="utf-8")
            cl_s = exp_src.index("UNRESOLVED_GROUP_DETECTED=0")
            cl_e = exp_src.index("trap cleanup EXIT", cl_s)
            cleanup_block = exp_src[cl_s:cl_e]
            sup_s = exp_src.index("run_supervised_step()")
            sup_e = exp_src.index("\n# B14-28 & B15-29:", sup_s)
            sup_block = exp_src[sup_s:sup_e]

            # B-12: If UNRESOLVED_GROUP_MARKER cannot be created (unwritable dir) and supervisor returns 125,
            # cleanup() MUST STILL preserve SNAPSHOT_DIR!
            snap_b12 = root / "snap-b12"
            snap_b12.mkdir()
            (snap_b12 / "keep.txt").write_text("alive\n", encoding="utf-8")
            ro_marker_dir = root / "ro-marker-dir"
            ro_marker_dir.mkdir()
            os.chmod(ro_marker_dir, 0o555)
            try:
                driver_b12 = root / "driver-b12.sh"
                driver_b12.write_text(
                    "#!/bin/bash\nset -euo pipefail\n"
                    f"SNAPSHOT_DIR={json.dumps(str(snap_b12))}\n"
                    f"ISSUE64_EXPORT={json.dumps(str(root / 'export'))}\n"
                    f"UNRESOLVED_GROUP_MARKER={json.dumps(str(ro_marker_dir / '.unresolved.json'))}\n"
                    + cleanup_block
                    + "\ntrap cleanup EXIT\n"
                    + "UNRESOLVED_GROUP_DETECTED=1\nexit 125\n",
                    encoding="utf-8",
                )
                r_b12 = run_cmd(["bash", str(driver_b12)])
            finally:
                os.chmod(ro_marker_dir, 0o755)
            self.assertEqual(r_b12.returncode, 125)
            self.assertTrue((snap_b12 / "keep.txt").is_file(), "Snapshot must be preserved even when marker creation fails!")
            self.assertIn(str(snap_b12), r_b12.stderr)

            # B-27: SIGTERM arriving during the 250ms descendant drain window MUST exit 143, NOT 0!
            snap_b27 = root / "snap-b27"
            snap_b27.mkdir()
            drain_ready = root / "drain-ready.txt"
            drain_cmd = root / "drain-cmd.sh"
            drain_cmd.write_text(
                f"#!/bin/sh\n(echo ready > {json.dumps(str(drain_ready))}; /bin/sleep 0.22) &\nexit 0\n",
                encoding="utf-8",
            )
            os.chmod(drain_cmd, 0o755)
            driver_b27 = root / "driver-b27.sh"
            driver_b27.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                f"SNAPSHOT_DIR={json.dumps(str(snap_b27))}\n"
                f"ISSUE64_EXPORT={json.dumps(str(root / 'export27'))}\n"
                f"UNRESOLVED_GROUP_MARKER={json.dumps(str(snap_b27 / '.unresolved.json'))}\n"
                "UNRESOLVED_GROUP_DETECTED=0\nSTEP_IN_FLIGHT=0\n"
                + sup_block
                + f"\nrun_supervised_step drain-test 5 {json.dumps(str(root / 'o.log'))} {json.dumps(str(root / 'e.log'))} {json.dumps(str(drain_cmd))}\n",
                encoding="utf-8",
            )
            p_b27 = subprocess.Popen(
                ["bash", str(driver_b27)],
                cwd=str(ROOT),
                env=clean_git_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                dl = time.monotonic() + 3.0
                while time.monotonic() < dl and not drain_ready.exists():
                    time.sleep(0.01)
                self.assertTrue(drain_ready.exists())
                # Give leader a moment to exit while descendant is inside 250ms drain, then SIGTERM python supervisor!
                time.sleep(0.04)
                py_pids = [int(x) for x in run_cmd(["/usr/bin/pgrep", "-P", str(p_b27.pid)]).stdout.split() if x.isdigit()]
                self.assertTrue(py_pids, "Expected python3 supervisor child")
                for pid in py_pids:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                out27, err27 = p_b27.communicate(timeout=5)
            finally:
                if p_b27.poll() is None:
                    p_b27.kill()
                    p_b27.wait(timeout=2)
            self.assertEqual(p_b27.returncode, 143, msg=f"Expected 143 on SIGTERM during drain, got {p_b27.returncode}: {err27}")

    # ------------------------------------------------------------------
    # B-13 (P1): benchmark/quicklook-load/compare.py SIGTERM cleans up probe group & temp files
    # ------------------------------------------------------------------
    def test_b34_13_quicklook_load_compare_sigterm_quiesces_probe(self):
        with tempfile.TemporaryDirectory(prefix="r34-b13-") as td:
            root = Path(td)
            pid_file = root / "probe.pid"
            probe_script = root / "fake-probe.sh"
            probe_script.write_text(
                f"#!/bin/sh\necho $$ > {json.dumps(str(pid_file))}\nexec /bin/sleep 30\n",
                encoding="utf-8",
            )
            os.chmod(probe_script, 0o755)
            runner = root / "run-compare.py"
            runner.write_text(
                f"import sys; sys.path.insert(0, {json.dumps(str(ROOT / 'benchmark/quicklook-load'))})\n"
                "import compare, os\n"
                f"res = compare.run_probe_bounded([{json.dumps(str(probe_script))}], os.environ.copy(), 30.0)\n"
                "if res['interrupted_sig']:\n"
                "    sys.exit(128 + res['interrupted_sig'])\n"
                "sys.exit(0)\n",
                encoding="utf-8",
            )
            proc = subprocess.Popen(
                [sys.executable, "-B", str(runner)],
                cwd=str(ROOT),
                env=clean_git_env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            probe_pid = None
            try:
                dl = time.monotonic() + 5.0
                while time.monotonic() < dl and not (pid_file.exists() and pid_file.read_text().strip()):
                    time.sleep(0.02)
                self.assertTrue(pid_file.exists())
                probe_pid = int(pid_file.read_text().strip())
                os.kill(proc.pid, signal.SIGTERM)
                out, err = proc.communicate(timeout=5)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=2)
                if probe_pid is not None:
                    try:
                        os.killpg(probe_pid, signal.SIGKILL)
                    except OSError:
                        pass
            self.assertEqual(proc.returncode, 143, msg=f"Expected 143, got {proc.returncode}: {err}")
            # Confirm probe process group is completely dead (ESRCH)!
            with self.assertRaises(ProcessLookupError):
                os.killpg(probe_pid, 0)

    # ------------------------------------------------------------------
    # B-16, B-18, B-19, B-23, B-24, B-43: Packaging, remote dispatch, submission, dev rollback, Sparkle lock
    # ------------------------------------------------------------------
    def test_b34_16_and_18_and_19_and_23_and_24_and_43_misc_hardening(self):
        with tempfile.TemporaryDirectory(prefix="r34-misc-") as td:
            root = Path(td)

            # B-16: Standalone --commit with external RELEASE_APP_PATH and matching RELEASE_APP_COMMIT
            # MUST fail without a validated app receipt!
            head_oid = run_git_checked(["rev-parse", "HEAD"], cwd=ROOT).stdout.strip()
            ext_app = root / "Ext/FluxMarkdown.app"
            make_signed_flux_app(ext_app)
            r_b16 = run_cmd(
                ["bash", str(ROOT / "scripts/create_dmg.sh"), "--commit", head_oid, "--output", str(root / "out.dmg")],
                env={
                    "RELEASE_APP_PATH": str(ext_app),
                    "RELEASE_APP_COMMIT": head_oid,
                    "RELEASE_APP_RECEIPT": "",
                },
            )
            self.assertNotEqual(r_b16.returncode, 0)
            self.assertIn("verified app receipt", r_b16.stderr.lower())
            self.assertFalse((root / "out.dmg").exists())

            # B-18: --clear-pending-intent refuses damaged by_identity map where key A contains commit B's record!
            proj18 = root / "proj18"
            (proj18 / "build/artifacts").mkdir(parents=True)
            run_cmd(["git", "init", "-q"], cwd=proj18)
            (proj18 / "scripts").mkdir(parents=True)
            for fn in ("build-release-remotely.sh", "release-repo-guard.sh"):
                shutil.copy2(ROOT / "scripts" / fn, proj18 / "scripts" / fn)
            st_file = proj18 / "build/artifacts/remote-build-run-v1.70.1000.json"
            commit_a = "a" * 40
            commit_b = "b" * 40
            damaged_payload = json.dumps({
                "version": "1.70.1000",
                "commit": commit_a,
                "repo": "xykong/flux-markdown",
                "dispatch_state": "dispatching",
                "dispatch_token": "tok-b",
                "by_identity": {
                    f"xykong/flux-markdown|1.70.1000|{commit_a}": {
                        "version": "1.70.1000",
                        "commit": commit_b,
                        "repo": "xykong/flux-markdown",
                        "dispatch_state": "dispatching",
                        "dispatch_token": "tok-b",
                    }
                },
            }, indent=2) + "\n"
            st_file.write_text(damaged_payload, encoding="utf-8")
            r_b18 = run_cmd(
                [
                    "bash", str(proj18 / "scripts/build-release-remotely.sh"),
                    "--clear-pending-intent", "1.70.1000", commit_a, "tok-b", "xykong/flux-markdown",
                ],
                cwd=proj18,
            )
            self.assertNotEqual(r_b18.returncode, 0)
            self.assertIn("disagrees with entry identity", r_b18.stderr.lower())
            self.assertEqual(st_file.read_text(encoding="utf-8"), damaged_payload, "Damaged state file must remain untouched!")

            # B-19: _is_reserved_receipt_target reserves prep-intent-v*.json as well as prep-v*.json!
            rem_src = (ROOT / "scripts/build-release-remotely.sh").read_text(encoding="utf-8")
            self.assertIn(r"r'prep-intent-v.*\.json'", rem_src)
            fn_s = rem_src.index("def _is_reserved_receipt_target(")
            fn_e = rem_src.index("def _is_recognized_remote_receipt(", fn_s)
            ns = {"Path": Path, "os": os, "re": re}
            exec(textwrap.dedent(rem_src[fn_s:fn_e]), ns)
            reason = ns["_is_reserved_receipt_target"](root / "build/artifacts/prep-intent-v1.70.1000.json", [])
            self.assertIsNotNone(reason)
            self.assertIn("reserved release evidence file", reason)

            # B-23: submit-to-homebrew.sh cleanup must NOT print `rm -rf` when hdiutil group is unresolved!
            sub_src = (ROOT / "scripts/submit-to-homebrew.sh").read_text(encoding="utf-8")
            c_s = sub_src.index("cleanup() {")
            c_e = sub_src.index("trap cleanup EXIT", c_s)
            wdir = root / "sub-work"
            wdir.mkdir()
            driver_b23 = root / "driver-b23.sh"
            driver_b23.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                f"WORK_DIR={json.dumps(str(wdir))}\n"
                f"DMG_FILE={json.dumps(str(wdir / 'FluxMarkdown.dmg'))}\n"
                f"MOUNT_DIR={json.dumps(str(root / 'mnt'))}\n"
                "MOUNT_DEV=''\nATTACH_ATTEMPTED=1\nKEEP_WORK_ON_EXIT=0\nFLUX_HDIUTIL_UNRESOLVED_GROUP=1\n"
                + sub_src[c_s:c_e]
                + "\ncleanup\n",
                encoding="utf-8",
            )
            r_b23 = run_cmd(["bash", str(driver_b23)])
            self.assertNotIn("rm -rf", r_b23.stderr)
            self.assertIn(str(wdir), r_b23.stderr)
            self.assertIn("FluxMarkdown.dmg", r_b23.stderr)
            self.assertIn(str(root / "mnt"), r_b23.stderr)
            self.assertTrue(wdir.exists())

            # B-24: install.sh restore_ql_election persists `retired: true` inside marker so retry after failed
            # outer txn write preserves a user's subsequent manual re-enable!
            inst_src = (ROOT / "scripts/install.sh").read_text(encoding="utf-8")
            perl_sup_s = inst_src.index("PERL_GROUP_SUPERVISOR='")
            py_runner_e = inst_src.index('export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"', perl_sup_s) + len('export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"') + 1
            res_s = inst_src.index("restore_ql_election() {")
            res_e = inst_src.index("\ncheck_unresolved_owner_marker()", res_s)

            pk_state = root / "pk-state.txt"
            pk_calls = root / "pk-calls.log"
            target_app = root / "Target/FluxMarkdown.app"
            ext_p = target_app / "Contents/PlugIns/MarkdownPreview.appex"
            ext_p.mkdir(parents=True)
            pk_state.write_text(f"+    com.xykong.Markdown.QuickLook(1.70.1000) {ext_p}\n", encoding="utf-8")
            fake_pk = root / "fake-pluginkit.sh"
            fake_pk.write_text(
                "#!/bin/sh\n"
                f"echo \"$*\" >> {json.dumps(str(pk_calls))}\n"
                "if [ \"$1\" = \"-m\" ]; then\n"
                f"  cat {json.dumps(str(pk_state))}\n"
                "  exit 0\n"
                "fi\n"
                "if [ \"$1\" = \"-e\" ] && [ \"$2\" = \"ignore\" ]; then\n"
                f"  printf '%s\\n' '-    com.xykong.Markdown.QuickLook(1.70.1000) {ext_p}' > {json.dumps(str(pk_state))}\n"
                "  exit 0\n"
                "fi\n"
                "exit 0\n",
                encoding="utf-8",
            )
            os.chmod(fake_pk, 0o755)
            marker_json = root / "ql-elec-marker.json"
            marker_json.write_text(json.dumps({"priorElection": "disabled", "wroteElection": "use"}), encoding="utf-8")
            driver_b24 = root / "driver-b24.sh"
            driver_b24.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + inst_src[perl_sup_s:py_runner_e]
                + f"PLUGINKIT_BIN={json.dumps(str(fake_pk))}\n"
                + f"TARGET_APP={json.dumps(str(target_app))}\n"
                + "CMD_TIMEOUT=5\n"
                + f"LOCK_UNRESOLVED_FILE={json.dumps(str(root / 'unres'))}\n"
                + "UNRESOLVED_CHILD_OWNERSHIP=false\nKEEP_STAGE_ON_EXIT=false\n"
                + inst_src[res_s:res_e]
                + f"\nrestore_ql_election {json.dumps(str(marker_json))}\n",
                encoding="utf-8",
            )
            r_b24_1 = run_cmd(["bash", str(driver_b24)])
            self.assertEqual(r_b24_1.returncode, 0, msg=r_b24_1.stderr)
            self.assertTrue(json.loads(marker_json.read_text(encoding="utf-8")).get("retired") is True)
            calls_after_1 = pk_calls.read_text(encoding="utf-8")
            self.assertIn("-e ignore", calls_after_1)

            # User now manually re-enables the extension in System Settings, then retry runs!
            pk_state.write_text(f"+    com.xykong.Markdown.QuickLook(1.70.1000) {ext_p}\n", encoding="utf-8")
            pk_calls.write_text("", encoding="utf-8")
            r_b24_2 = run_cmd(["bash", str(driver_b24)])
            self.assertEqual(r_b24_2.returncode, 0, msg=r_b24_2.stderr)
            self.assertEqual(pk_calls.read_text(encoding="utf-8"), "", "Retired marker must NOT replay -e ignore!")
            self.assertTrue(pk_state.read_text(encoding="utf-8").startswith("+"))

            # B-43: generate-sparkle-keys.sh times out boundedly (exit 124) when lock is held!
            proj43 = root / "proj43"
            (proj43 / "scripts").mkdir(parents=True)
            shutil.copy2(ROOT / "scripts/generate-sparkle-keys.sh", proj43 / "scripts/generate-sparkle-keys.sh")
            keys_dir = proj43 / ".sparkle-keys"
            keys_dir.mkdir()
            lock_f = keys_dir / ".sparkle-keys.flock"
            lock_f.write_text("", encoding="utf-8")
            fake_ssl = root / "fake-openssl.sh"
            fake_ssl.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = \"version\" ]; then echo 'OpenSSL 3.0.0'; exit 0; fi\n"
                "if [ \"$1\" = \"genpkey\" ]; then\n"
                "  while [ $# -gt 0 ]; do\n"
                "    if [ \"$1\" = \"-out\" ]; then echo 'FAKEKEY' > \"$2\"; exit 0; fi\n"
                "    shift\n"
                "  done\n"
                "fi\n"
                "exit 0\n",
                encoding="utf-8",
            )
            os.chmod(fake_ssl, 0o755)
            lfd = os.open(str(lock_f), os.O_RDWR)
            try:
                fcntl.flock(lfd, fcntl.LOCK_EX)
                t0 = time.monotonic()
                r_b43 = run_cmd(
                    ["bash", str(proj43 / "scripts/generate-sparkle-keys.sh")],
                    cwd=proj43,
                    env={
                        "FLUX_OPENSSL_BIN": str(fake_ssl),
                        "FLUX_SPARKLE_LOCK_TIMEOUT": "0.25",
                    },
                    timeout=10,
                )
                elapsed = time.monotonic() - t0
            finally:
                fcntl.flock(lfd, fcntl.LOCK_UN)
                os.close(lfd)
            self.assertEqual(r_b43.returncode, 124, msg=r_b43.stdout + "\n" + r_b43.stderr)
            self.assertLess(elapsed, 4.0)
            self.assertIn("timed out", r_b43.stderr.lower())

    # ------------------------------------------------------------------
    # B-31 (P2), B-32 (P2), B-42 (P3): render-release-notes.cjs & RELEASE_PROCESS.md
    # ------------------------------------------------------------------
    def test_b34_31_and_32_and_42_release_notes_and_docs(self):
        node_code = r"""
const assert = require('node:assert');
const rn = require('./scripts/render-release-notes.cjs');

// B-31: Second paragraph in credited bullet with mismatched issue link [#42](.../issues/43) MUST FAIL!
const splitMismatch = [
  '# Changelog',
  '',
  '## [1.70.1000] - 2026-12-26',
  '',
  '### Fixed',
  '- Preview fixed. Thanks [@Alice](https://github.com/Alice).',
  '',
  '  See [#42](https://github.com/xykong/flux-markdown/issues/43).',
].join('\n');
const extSplit = rn.extractReleaseNotes(splitMismatch, '1.70.1000');
assert.throws(
  () => rn.verifyReleaseNotesParity(extSplit.markdown, splitMismatch, '1.70.1000'),
  /disagrees with destination|mismatched number/i
);

// B-31: Second paragraph with bare unlinked #42 inside credited bullet MUST FAIL!
const splitBare = [
  '# Changelog',
  '',
  '## [1.70.1000] - 2026-12-26',
  '',
  '### Fixed',
  '- Preview fixed. Thanks [@Alice](https://github.com/Alice).',
  '',
  '  See #42.',
].join('\n');
const extBare = rn.extractReleaseNotes(splitBare, '1.70.1000');
assert.throws(
  () => rn.verifyReleaseNotesParity(extBare.markdown, splitBare, '1.70.1000'),
  /not linked to a valid GitHub issue\/PR URL/i
);

// B-31 positive control: Two-paragraph bullet with matching #42 link MUST PASS!
const splitGood = [
  '# Changelog',
  '',
  '## [1.70.1000] - 2026-12-26',
  '',
  '### Fixed',
  '- Preview fixed. Thanks [@Alice](https://github.com/Alice).',
  '',
  '  See [#42](https://github.com/xykong/flux-markdown/issues/42).',
].join('\n');
const extGood = rn.extractReleaseNotes(splitGood, '1.70.1000');
rn.verifyReleaseNotesParity(extGood.markdown, splitGood, '1.70.1000');

// B-32: Decorated Chinese & collective English credit headings MUST FAIL!
for (const heading of ['### 致谢 🙏', '### Thanks to our contributors', '### Special Acknowledgments ✨']) {
  const doc = [
    '# Changelog',
    '',
    '## [1.70.1000] - 2026-12-26',
    '',
    '### Fixed',
    '- Preview rendering improved.',
    '',
    heading,
    '- Thanks [@Alice](https://github.com/Alice) for reporting [#42](https://github.com/xykong/flux-markdown/issues/42).',
  ].join('\n');
  assert.throws(
    () => rn.extractReleaseNotes(doc, '1.70.1000'),
    /Forbidden standalone attribution heading/i,
    `Expected heading rejection for: ${heading}`
  );
}

// B-32: Standalone credit-only bullet (even under ### Fixed) MUST FAIL!
for (const bullet of [
  '- Thanks [@Alice](https://github.com/Alice) for reporting [#42](https://github.com/xykong/flux-markdown/issues/42).',
  '- 感谢 [@Alice](https://github.com/Alice) 反馈 [#42](https://github.com/xykong/flux-markdown/issues/42)',
]) {
  const doc = [
    '# Changelog',
    '',
    '## [1.70.1000] - 2026-12-26',
    '',
    '### Fixed',
    '- Preview rendering improved.',
    bullet,
  ].join('\n');
  const ext = rn.extractReleaseNotes(doc, '1.70.1000');
  assert.throws(
    () => rn.verifyReleaseNotesParity(ext.markdown, doc, '1.70.1000'),
    /Standalone credit-only item/i,
    `Expected credit-only bullet rejection for: ${bullet}`
  );
}
console.log('RN_OK');
"""
        r = run_cmd(["node", "-e", node_code])
        self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
        self.assertIn("RN_OK", r.stdout)

        # B-42: RELEASE_PROCESS.md & generate-appcast.sh accurately document shared internal filtering
        proc_doc = (ROOT / "docs/release/RELEASE_PROCESS.md").read_text(encoding="utf-8")
        appcast_sh = (ROOT / "scripts/generate-appcast.sh").read_text(encoding="utf-8")
        self.assertIn("extractUserFacingFromSection", proc_doc)
        self.assertNotIn("Sparkle 使用完整目标版本", proc_doc)
        self.assertIn("user-facing", appcast_sh.lower())

    # ------------------------------------------------------------------
    # B-33 (P2): label-merged-pr.yml inverted `nor` clauses
    # ------------------------------------------------------------------
    def test_b34_33_label_merged_pr_inverted_nor_clause(self):
        wf_text = (ROOT / ".github/workflows/label-merged-pr.yml").read_text(encoding="utf-8")
        m = re.search(r"script:\s*\|\n((?:            .*\n|\n)+)", wf_text)
        self.assertIsNotNone(m)
        script_body = "\n".join(line[12:] if line.startswith("            ") else line for line in m.group(1).splitlines())

        node_harness = f"""
const assert = require('node:assert');
const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
const runScript = new AsyncFunction('github', 'context', 'core', {json.dumps(script_body)});

async function runCase(body) {{
  const labeled = [];
  const github = {{
    rest: {{
      issues: {{
        get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
        addLabels: async ({{ issue_number, labels }}) => {{ labeled.push([issue_number, labels]); }},
      }},
      pulls: {{
        listCommits: async () => ({{ data: [] }}),
      }},
    }},
  }};
  const context = {{
    repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
    payload: {{
      pull_request: {{
        number: 100,
        merged: true,
        base: {{ ref: 'master' }},
        title: 'Test PR',
        body,
      }},
      repository: {{ default_branch: 'master' }},
    }},
  }};
  const core = {{ setFailed: msg => {{ throw new Error(msg); }} }};
  await runScript(github, context, core);
  return labeled.map(x => x[0]).sort((a, b) => a - b);
}}

(async () => {{
  assert.deepStrictEqual(await runCase('Does not fix #12, nor does it fix #13.'), []);
  assert.deepStrictEqual(await runCase('Does not fix #12, nor does it fix #13. Fixes #14.'), [14]);
  assert.deepStrictEqual(await runCase('Does not fix #12, nor will this PR resolve #13 or close #14, but fixes #15.'), [15]);
  assert.deepStrictEqual(await runCase('Does not fix #12, nor does it fix #13 and resolve #14. Fixes #16.'), [16]);
  console.log('NOR_OK');
}})().catch(err => {{ console.error(err); process.exit(1); }});
"""
        r = run_cmd(["node", "-e", node_harness])
        self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
        self.assertIn("NOR_OK", r.stdout)

    # ------------------------------------------------------------------
    # B-34 (P2), B-35 (P2), B-36 (P2): feishu-upstream-watch.cjs & notification guide
    # ------------------------------------------------------------------
    def test_b34_34_and_35_and_36_upstream_watch_and_docs(self):
        node_code = r"""
const assert = require('node:assert');
const w = require('./scripts/feishu-upstream-watch.cjs');

// B-34: String labels normalize cleanly into reloadable cursor; malformed labels fail without mutating state!
const stringLabelIssue = {
  title: 'Hosting request',
  state: 'open',
  state_reason: null,
  labels: ['ready', { name: 'hosting-request' }],
  html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
};
const state1 = {};
const res1 = w.prepareNextDelivery(state1, stringLabelIssue, [], () => {}, { allowBaselineInit: true });
assert.strictEqual(res1.status, 'baseline-initialized');
assert.deepStrictEqual(JSON.parse(state1.metadata)[3], ['hosting-request', 'ready']);
// Reloading saved state with next run MUST succeed!
const res1b = w.prepareNextDelivery(state1, stringLabelIssue, [], () => {}, { allowBaselineInit: false });
assert.strictEqual(res1b.status, 'up-to-date');

const badLabelIssue = { ...stringLabelIssue, labels: [{ missingName: true }] };
const stateBeforeBad = structuredClone(state1);
let badSaves = 0;
assert.throws(
  () => w.prepareNextDelivery(stateBeforeBad, badLabelIssue, [], () => { badSaves++; }, { allowBaselineInit: true }),
  /Malformed upstream issue label/i
);
assert.deepStrictEqual(stateBeforeBad, state1, 'Failed baseline init must preserve previous state untouched');
assert.strictEqual(badSaves, 0);

// B-35: Unrelated repo/issue URL MUST be rejected in BOTH snapshot prep AND restored pending!
const unrelatedComment = {
  id: 4,
  updated_at: '2026-12-26T00:00:00Z',
  body: 'hello',
  user: { login: 'u' },
  html_url: 'https://github.com/another/repo/issues/2#issuecomment-4',
};
assert.throws(
  () => w.prepareNextDelivery(structuredClone(state1), stringLabelIssue, [unrelatedComment], () => {}, { allowBaselineInit: false }),
  /mismatched upstream comment/i
);

const badPendingState = structuredClone(state1);
badPendingState.pending = {
  eventKind: 'comment_created',
  action: 'created',
  actor: 'u',
  url: 'https://github.com/another/repo/issues/2#issuecomment-4',
  body: 'hello',
  text: 'hello\nhttps://github.com/another/repo/issues/2#issuecomment-4',
  issueTitle: stringLabelIssue.title,
  nextState: { commentId: '4', updatedAt: '2026-12-26T00:00:00Z' },
};
badPendingState.pending.pendingId = w.computePendingTransitionId(badPendingState.pending);
assert.throws(
  () => w.prepareNextDelivery(structuredClone(badPendingState), stringLabelIssue, [], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'retry',
    expectedPendingGeneration: String(badPendingState.generation),
    expectedPendingId: badPendingState.pending.pendingId,
  }),
  /valid cursor transition/i
);
console.log('UPSTREAM_OK');
"""
        r = run_cmd(["node", "-e", node_code])
        self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
        self.assertIn("UPSTREAM_OK", r.stdout)

        # B-36: FEISHU_GITHUB_NOTIFICATIONS.md accurately describes manual verification, initialize_baseline=true, and resolve_pending!
        guide = (ROOT / "docs/automation/FEISHU_GITHUB_NOTIFICATIONS.md").read_text(encoding="utf-8")
        self.assertIn("initialize_baseline=true", guide)
        self.assertIn("resolve_pending", guide)
        self.assertIn("pending_generation", guide)
        self.assertIn("pending_id", guide)
        self.assertNotIn("通过下载/修订游标并上传新 cache 进行处理", guide)

    # ------------------------------------------------------------------
    # B-37 (P2) & B-38 (P2): check-links.sh stack depth & HTML5 `--!>` comment termination
    # ------------------------------------------------------------------
    def test_b34_37_and_38_check_links_and_html5_comment_bang(self):
        with tempfile.TemporaryDirectory(prefix="r34-b37-") as td:
            root = Path(td)
            # B-37: 12,000 sibling links in ONE flat paragraph + a broken link on line 4!
            doc = root / "flat-links.md"
            links_line = " ".join("[m](missing)" for _ in range(12000))
            doc.write_text(f"# Heading\n\n{links_line}\n\n[tail](missing-tail)\n", encoding="utf-8")
            r_links = run_cmd(["bash", str(ROOT / "scripts/check-links.sh"), str(doc)], timeout=30)
            self.assertNotEqual(r_links.returncode, 0)
            self.assertNotIn("Maximum call stack size exceeded", r_links.stderr)
            self.assertIn(":3 -> missing", r_links.stderr)
            self.assertIn(":5 -> missing-tail", r_links.stderr)

            # B-38: `<!-- a --!><template><!-- b --><script ...></script></template>` keeps script inert
            # in BOTH go/check.cjs AND scripts/issue64/asset-closure.py!
            node_b38 = r"""
const assert = require('node:assert');
const { parseActiveScriptTags } = require('./go/check.cjs');
const inert = '<!-- a --!><template><!-- b --><script src="redirect.js"></script></template>';
assert.strictEqual(parseActiveScriptTags(inert, 'test.html').length, 0, 'Script inside template after --!> comment must remain inert');
const active = '<!-- a --!><script src="redirect.js"></script>';
assert.strictEqual(parseActiveScriptTags(active, 'test.html').length, 1, 'Active script after --!> comment must be detected');
console.log('GO_B38_OK');
"""
            r_go = run_cmd(["node", "-e", node_b38])
            self.assertEqual(r_go.returncode, 0, msg=r_go.stdout + "\n" + r_go.stderr)
            self.assertIn("GO_B38_OK", r_go.stdout)

            # Test asset-closure.py directly under BOTH current Python AND Apple /usr/bin/python3!
            ac_probe = (
                "import importlib.util, sys\n"
                f"spec = importlib.util.spec_from_file_location('ac', {json.dumps(str(ROOT / 'scripts/issue64/asset-closure.py'))})\n"
                "mod = importlib.util.module_from_spec(spec)\n"
                "spec.loader.exec_module(mod)\n"
                "p1 = mod.EntryAssetParser()\n"
                "p1.feed('<!-- a --!><template><!-- b --><script type=\"module\" src=\"entry.js\"></script></template>')\n"
                "p1.close()\n"
                "assert p1.module_scripts == [], f'Expected inert module, got {p1.module_scripts}'\n"
                "assert p1.refs == [], f'Expected no refs, got {p1.refs}'\n"
                "p2 = mod.EntryAssetParser()\n"
                "p2.feed('<!-- a --!><script type=\"module\" src=\"active.js\"></script>')\n"
                "p2.close()\n"
                "assert p2.module_scripts == ['active.js'], f'Expected active.js, got {p2.module_scripts}'\n"
                "print('AC_B38_OK')\n"
            )
            r_ac = run_cmd([sys.executable, "-B", "-c", ac_probe])
            self.assertEqual(r_ac.returncode, 0, msg=r_ac.stdout + "\n" + r_ac.stderr)
            self.assertIn("AC_B38_OK", r_ac.stdout)

    # ------------------------------------------------------------------
    # B-39 (P2), B-40 (P2), B-41 (P3): ql-bench.sh PNG validation & filter; benchmark/compare.py missing medians
    # ------------------------------------------------------------------
    def test_b34_39_and_40_and_41_benchmarks(self):
        with tempfile.TemporaryDirectory(prefix="r34-b39-") as td:
            root = Path(td)
            bench_dir = root / "benchmark"
            ql_dir = bench_dir / "ql-bench"
            fixtures_dir = bench_dir / "fixtures"
            results_dir = bench_dir / "results"
            ql_dir.mkdir(parents=True)
            fixtures_dir.mkdir(parents=True)
            results_dir.mkdir(parents=True)
            ql_script = ql_dir / "ql-bench.sh"
            shutil.copy2(ROOT / "benchmark/ql-bench/ql-bench.sh", ql_script)
            (fixtures_dir / "tiny.md").write_text("# tiny\n", encoding="utf-8")

            # B-39: Truncated fake PNG MUST fail; real 1x1 PNG MUST succeed!
            fake_bin = root / "fake-ql-bad"
            fake_bin.mkdir()
            bad_ql = fake_bin / "qlmanage"
            bad_ql.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = \"-r\" ]; then exit 0; fi\n"
                "out=''\n"
                "while [ $# -gt 0 ]; do\n"
                "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; shift 2; continue; fi\n"
                "  shift\n"
                "done\n"
                "printf '\\211PNG\\r\\n\\032\\nfake' > \"$out/tiny.md.png\"\n"
                "exit 0\n",
                encoding="utf-8",
            )
            os.chmod(bad_ql, 0o755)
            r_bad_png = run_cmd(
                ["bash", str(ql_script), "--iterations", "1", "--warmup", "0", "--fixture", "tiny"],
                env={
                    "FLUX_QLMANAGE_BIN": str(bad_ql),
                    "FLUX_QL_BENCH_RESULTS_DIR": str(results_dir),
                    "FLUX_QL_RESET_SLEEP_SECONDS": "0",
                },
            )
            self.assertNotEqual(r_bad_png.returncode, 0, msg="Truncated PNG thumbnail must fail validation!")
            self.assertIn("valid decodable png thumbnail", r_bad_png.stderr.lower(), msg=r_bad_png.stdout + "\n" + r_bad_png.stderr)

            # B-39 positive control: valid 1x1 PNG MUST succeed!
            good_ql = fake_bin / "qlmanage-good"
            b64_png = base64.b64encode(VALID_1X1_PNG_BYTES).decode("ascii")
            good_ql.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = \"-r\" ]; then exit 0; fi\n"
                "out=''\n"
                "while [ $# -gt 0 ]; do\n"
                "  if [ \"$1\" = \"-o\" ]; then out=\"$2\"; shift 2; continue; fi\n"
                "  shift\n"
                "done\n"
                f"printf '%s' {json.dumps(b64_png)} | /usr/bin/base64 -d > \"$out/tiny.md.png\"\n"
                "exit 0\n",
                encoding="utf-8",
            )
            os.chmod(good_ql, 0o755)
            r_good_png = run_cmd(
                ["bash", str(ql_script), "--iterations", "1", "--warmup", "0", "--fixture", "tiny"],
                env={
                    "FLUX_QLMANAGE_BIN": str(good_ql),
                    "FLUX_QL_BENCH_RESULTS_DIR": str(results_dir),
                    "FLUX_QL_RESET_SLEEP_SECONDS": "0",
                },
            )
            self.assertEqual(r_good_png.returncode, 0, msg=r_good_png.stdout + "\n" + r_good_png.stderr)

            # B-41: `--fixture fixtures` (matching the directory name only) MUST NOT select the directory!
            r_dir_filter = run_cmd(
                ["bash", str(ql_script), "--iterations", "1", "--warmup", "0", "--fixture", "fixtures"],
                env={
                    "FLUX_QLMANAGE_BIN": str(good_ql),
                    "FLUX_QL_BENCH_RESULTS_DIR": str(results_dir),
                    "FLUX_QL_RESET_SLEEP_SECONDS": "0",
                },
            )
            self.assertNotEqual(r_dir_filter.returncode, 0)
            self.assertIn("no fixture files found", r_dir_filter.stdout.lower() + r_dir_filter.stderr.lower())

            # B-40: Missing warm medians MUST report INCOMP and NOT count as -100% improvements or SAME!
            b_json = root / "before.json"
            a_json = root / "after.json"
            b_json.write_text(json.dumps({
                "meta": {"layer": "js", "timestamp": "2026-12-25T00:00:00Z"},
                "results": [
                    {"fixture": "f-drop.md", "warm": {"t2_roundtrip": {"median": 100.0}}},
                    {"fixture": "f-nobase.md", "warm": {}},
                ],
            }), encoding="utf-8")
            a_json.write_text(json.dumps({
                "meta": {"layer": "js", "timestamp": "2026-12-26T00:00:00Z"},
                "results": [
                    {"fixture": "f-drop.md", "warm": {}},
                    {"fixture": "f-nobase.md", "warm": {"t2_roundtrip": {"median": 100.0}}},
                ],
            }), encoding="utf-8")
            r_cmp = run_cmd([sys.executable, "-B", str(ROOT / "benchmark/compare.py"), str(b_json), str(a_json)])
            self.assertEqual(r_cmp.returncode, 0, msg=r_cmp.stderr)
            self.assertIn("Regressions: 0  Improvements: 0  Incomplete: 2", r_cmp.stdout, msg=r_cmp.stdout)
            self.assertNotIn("IMPR", r_cmp.stdout)
            self.assertNotIn("SAME", r_cmp.stdout)
            self.assertNotIn("100.0%", r_cmp.stdout)


import textwrap

if __name__ == "__main__":
    unittest.main()
