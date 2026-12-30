#!/usr/bin/env python3
"""Regression tests for b0fdad59 build/scripts/tests audit findings (F-01..F-02)."""

from __future__ import annotations

import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402

QL_ISO_DIR = ql_test_isolation.create_suite_ql_isolation_dir("flux-r49-ql-")


def _clean_env(**extra: str) -> dict:
    base = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("GIT_") and not k.startswith("FLUX_")
    }
    base["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:" + base.get("PATH", "")
    env = ql_test_isolation.apply_ql_test_isolation(base, QL_ISO_DIR, overrides=extra or None)
    if extra:
        env.update(extra)
    return env


def _make_fake_app(app_path: Path, version: str = "1.9.0", build: str = "90") -> Path:
    macos = app_path / "Contents" / "MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    (app_path / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdown</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    exe = macos / "FluxMarkdown"
    exe.write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "--default-md-state" ]; then echo \'{}\'; exit 0; fi\n'
        'if [ "$1" = "--repair-quicklook" ]; then exit 0; fi\n'
        "exit 0\n",
        encoding="utf-8",
    )
    exe.chmod(0o755)
    appex_contents = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents"
    appex_macos = appex_contents / "MacOS"
    appex_macos.mkdir(parents=True, exist_ok=True)
    (appex_contents / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>\n'
        '  <key>CFBundleExecutable</key><string>MarkdownPreview</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    appex_bin = appex_macos / "MarkdownPreview"
    appex_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    appex_bin.chmod(0o755)
    xpc_contents = appex_contents / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents"
    xpc_macos = xpc_contents / "MacOS"
    xpc_macos.mkdir(parents=True, exist_ok=True)
    (xpc_contents / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    xpc_bin = xpc_macos / "FluxMarkdownSearchLauncher"
    xpc_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    xpc_bin.chmod(0o755)
    subprocess.run(
        ["codesign", "--force", "--deep", "--sign", "-", str(app_path)],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return app_path


def _make_installer_shims(shim_dir: Path, target_app: Path) -> dict:
    shim_dir.mkdir(parents=True, exist_ok=True)
    noop = shim_dir / "noop"
    noop.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    noop.chmod(0o755)

    appex_path = target_app / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    pluginkit = shim_dir / "pluginkit"
    pluginkit.write_text(
        "#!/bin/sh\n"
        f'echo "+    com.xykong.Markdown.QuickLook(1.9.0)    11111111-2222-3333-4444-555555555555    2026-12-28 00:00:00 +0000    {appex_path}"\n'
        "exit 0\n",
        encoding="utf-8",
    )
    pluginkit.chmod(0o755)

    defaults = shim_dir / "defaults"
    defaults.write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "export" ]; then\n'
        '  echo "Domain com.apple.preferences.extensions.QuickLook does not exist" >&2\n'
        "  exit 1\n"
        "fi\n"
        "exit 0\n",
        encoding="utf-8",
    )
    defaults.chmod(0o755)

    open_shim = shim_dir / "open"
    open_shim.write_text(
        "#!/bin/bash\n"
        'ack_file=""\n'
        'ack_tok=""\n'
        "while [ $# -gt 0 ]; do\n"
        '  case "$1" in\n'
        '    -o) ack_file="$2"; shift 2 ;;\n'
        '    --env) ack_tok="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}"; shift 2 ;;\n'
        "    *) shift ;;\n"
        "  esac\n"
        "done\n"
        'if [ -n "$ack_file" ]; then printf "flux_register_only_ack=%s\\n" "$ack_tok" > "$ack_file"; fi\n'
        "exit 0\n",
        encoding="utf-8",
    )
    open_shim.chmod(0o755)

    return {
        "FLUX_LSREGISTER_BIN": str(noop),
        "FLUX_QLMANAGE_BIN": str(noop),
        "FLUX_PLUGINKIT_BIN": str(pluginkit),
        "FLUX_DEFAULTS_BIN": str(defaults),
        "FLUX_OPEN_BIN": str(open_shim),
        "FLUX_KILLALL_BIN": str(noop),
        "FLUX_XATTR_BIN": str(noop),
        "PATH": f"{shim_dir}:/usr/bin:/bin:/usr/sbin:/sbin:" + os.environ.get("PATH", ""),
    }


class Round49ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P2): Retained-stage audit writers strictly check BOTH file and
    # parent-directory fsync and fail closed before retiring the journal
    # ------------------------------------------------------------------
    def test_f01_retained_stage_audit_checks_file_and_dir_sync_and_fails_closed(self) -> None:
        vendor_text = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertNotIn("python3", vendor_text.lower(), "Vendor installer must remain completely python3-free")
        # Ensure vendor writer no longer wraps $fh->sync() or directory sync in unchecked eval blocks.
        self.assertNotIn("eval { require IO::Handle; $fh->sync(); }", vendor_text)

        for installer in ("vendor", "dev"):
            for phase in ("rollback", "committed"):
                with self.subTest(installer=installer, phase=phase):
                    with tempfile.TemporaryDirectory(prefix=f"flux-r49-f01-{installer}-{phase}-") as td:
                        tmp = Path(os.path.realpath(td))
                        apps = tmp / "Apps"
                        apps.mkdir()
                        src_app = _make_fake_app(tmp / "src" / "FluxMarkdown.app", version="2.4.0", build="24")
                        target_app = _make_fake_app(apps / "FluxMarkdown.app", version="2.3.0", build="23")
                        shims = _make_installer_shims(tmp / "shims", target_app)

                        is_vendor = installer == "vendor"
                        stage_name = ".flux-install.r49sync" if is_vendor else ".flux-dev-install.r49sync"
                        stage_dir = apps / stage_name
                        stage_dir.mkdir(mode=0o700)
                        foreign_note = stage_dir / "user-artifact.txt"
                        foreign_note.write_text("PRESERVE-ME\n", encoding="utf-8")

                        st_stage = os.lstat(stage_dir)
                        st_target = os.lstat(target_app)
                        stage_id = f"{st_stage.st_dev}:{st_stage.st_ino}"
                        target_id = f"{st_target.st_dev}:{st_target.st_ino}"
                        txn_file = apps / ".flux-install.txn.json"
                        txn_payload = {
                            "schema_version": 2,
                            "writer": "vendor" if is_vendor else "dev",
                            "tx_id": f"r49-sync-{installer}-{phase}",
                            "phase": phase,
                            "target": str(target_app),
                            "initial_target_state": "present",
                            "stage_dir": str(stage_dir),
                            "stage_dir_id": stage_id,
                            "staged": str(stage_dir / "FluxMarkdown.app"),
                            "staged_id": target_id,
                            "backup": str(stage_dir / "previous.app"),
                            "backup_id": target_id,
                            "user_uid": str(os.getuid()),
                            "owner_uid": str(os.getuid()),
                            "bundle_pending": False,
                            "reregister_pending": False,
                            "ql_prefs_pending": False,
                            "ql_election_pending": False,
                            "editor_restore_pending": False,
                            "superseded_live_roles_pending": False,
                        }
                        txn_file.write_text(json.dumps(txn_payload) + "\n", encoding="utf-8")

                        if is_vendor:
                            cmd = [
                                "/bin/bash",
                                str(ROOT / "scripts" / "install-flux-markdown.sh"),
                                "--source",
                                str(src_app),
                                "--appdir",
                                str(apps),
                            ]
                        else:
                            cmd = [
                                "/bin/bash",
                                str(ROOT / "scripts" / "install.sh"),
                                "Release",
                                "true",
                                "release",
                                str(src_app),
                            ]

                        # 1) File fsync failure MUST fail closed and retain .flux-install.txn.json!
                        r_fsync = subprocess.run(
                            cmd,
                            env=_clean_env(
                                **shims,
                                FLUX_INSTALL_APPDIR=str(apps),
                                FLUX_TEST_FAIL_RETAINED_STAGE_FILE_SYNC="1",
                            ),
                            capture_output=True,
                            text=True,
                            timeout=30,
                        )
                        self.assertNotEqual(r_fsync.returncode, 0, r_fsync.stdout + r_fsync.stderr)
                        self.assertTrue(txn_file.exists(), "File sync failure must retain transaction journal")
                        self.assertTrue(foreign_note.exists(), "Foreign stage artifact must stay untouched")
                        self.assertEqual(
                            list(apps.glob(".flux-retained-stage-*.tmp*")),
                            [],
                            "Failed file sync must clean up temp audit file",
                        )

                        # 2) Parent-directory fsync failure MUST fail closed and retain .flux-install.txn.json!
                        r_dsync = subprocess.run(
                            cmd,
                            env=_clean_env(
                                **shims,
                                FLUX_INSTALL_APPDIR=str(apps),
                                FLUX_TEST_FAIL_RETAINED_STAGE_DIR_SYNC="1",
                            ),
                            capture_output=True,
                            text=True,
                            timeout=30,
                        )
                        self.assertNotEqual(r_dsync.returncode, 0, r_dsync.stdout + r_dsync.stderr)
                        self.assertTrue(txn_file.exists(), "Parent-directory sync failure must retain transaction journal")
                        self.assertTrue(foreign_note.exists())

                        # 3) Clean run with both file + parent-directory fsync succeeding persists 0600 audit and retires journal!
                        r_ok = subprocess.run(
                            cmd,
                            env=_clean_env(
                                **shims,
                                FLUX_INSTALL_APPDIR=str(apps),
                            ),
                            capture_output=True,
                            text=True,
                            timeout=30,
                        )
                        self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
                        self.assertFalse(txn_file.exists(), "Journal must retire once audit + sync succeed")
                        audit_files = list(apps.glob(".flux-retained-stage-*.json"))
                        self.assertEqual(len(audit_files), 1, f"Expected 1 audit file, got {audit_files}")
                        mode = stat.S_IMODE(os.lstat(audit_files[0]).st_mode)
                        self.assertEqual(mode, 0o600)
                        rec = json.loads(audit_files[0].read_text(encoding="utf-8"))
                        self.assertEqual(rec["retained_stage_dir"], str(stage_dir))
                        self.assertEqual(rec["retired_phase"], phase)

    # ------------------------------------------------------------------
    # F-02 (P2): CI installs and enforces unified Python 3.14 via uv (no dual-Python matrix)
    # ------------------------------------------------------------------
    def test_f02_ci_workflow_exercises_and_enforces_python_3_14_compatibility_column(self) -> None:
        ci_text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")

        # 1) Workflow must provision unified Python 3.14 via pinned astral-sh/setup-uv (not python@3.13, and no apple-python3 matrix).
        self.assertIn("uses: astral-sh/setup-uv@", ci_text)
        self.assertIn("brew install xcodegen", ci_text)
        self.assertIn("uv python install --managed-python 3.14", ci_text)
        self.assertIn('py_bin="$(uv python find --managed-python 3.14)"', ci_text)
        self.assertNotIn("python@3.13", ci_text, "CI must not install outdated python@3.13")
        self.assertNotIn("apple-python3", ci_text, "CI must not run a dual Python matrix")

        # 2) Workflow must explicitly check Python 3.14 version before running suites.
        self.assertIn('if [ -z "$py_real" ] || [ "$py_ver" != "3.14" ]; then', ci_text)
        self.assertIn('EXPECTED_PY_VER="$py_ver"', ci_text)

        # 3) Extracted PY_SUITE_GUARD must reject mismatched versions (3.13 / 3.9) and accept 3.14!
        m_mat = re.search(r"PY_SUITE_GUARD'\n(.*?)\n\s*PY_SUITE_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_mat)
        mat_code = textwrap.dedent(m_mat.group(1))
        discovered = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.py"))
        self.assertIn("scripts/tests/round49-scripts-hardening.test.py", discovered)

        uv_py = "/Users/runner/.local/share/uv/python/cpython-3.14/bin/python3.14"
        recs = [f"python3.14|full|{s}|{uv_py}" for s in discovered]
        r_good = subprocess.run(
            [sys.executable, "-c", mat_code, *recs],
            cwd=ROOT,
            env=_clean_env(
                EXPECTED_PY_REAL=uv_py,
                EXPECTED_PY_VER="3.14",
            ),
            capture_output=True,
            text=True,
        )
        self.assertEqual(r_good.returncode, 0, r_good.stderr)

        for wrong_ver in ("3.13", "3.9"):
            r_wrong = subprocess.run(
                [sys.executable, "-c", mat_code, *recs],
                cwd=ROOT,
                env=_clean_env(
                    EXPECTED_PY_REAL=uv_py,
                    EXPECTED_PY_VER=wrong_ver,
                ),
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_wrong.returncode, 0, f"Suite guard must fail when Python version is {wrong_ver} instead of 3.14")
            self.assertIn("3.14", r_wrong.stderr)


if __name__ == "__main__":
    unittest.main()
