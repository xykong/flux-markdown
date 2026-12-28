#!/usr/bin/env python3
"""Regression tests for 17e049c1 build/scripts/tests audit findings (F-01)."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402

QL_ISO_DIR = ql_test_isolation.create_suite_ql_isolation_dir("flux-r50-ql-")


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


def _make_signed_flux_app(app_path: Path, bundle_id: str = "com.xykong.Markdown") -> Path:
    macos = app_path / "Contents" / "MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    (app_path / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        f'  <key>CFBundleIdentifier</key><string>{bundle_id}</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdown</string>\n'
        '  <key>CFBundleShortVersionString</key><string>1.9.0</string>\n'
        '  <key>CFBundleVersion</key><string>90</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    exe = macos / "FluxMarkdown"
    exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    exe.chmod(0o755)
    subprocess.run(
        ["codesign", "--force", "--deep", "--sign", "-", str(app_path)],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return app_path


class Round50ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P2): Vendor installer --uninstall works from `/`, from a
    # directory under `--appdir`, and idempotently on an absent `--appdir`
    # without running the install-only source/destination guard or creating `--appdir`
    # ------------------------------------------------------------------
    def test_f01_vendor_uninstall_from_root_subdir_and_absent_appdir(self) -> None:
        vendor_script = ROOT / "scripts" / "install-flux-markdown.sh"
        self.assertNotIn("python3", vendor_script.read_text(encoding="utf-8").lower())

        with tempfile.TemporaryDirectory(prefix="flux-r50-f01-") as td:
            tmp = Path(os.path.realpath(td))

            # 1) Uninstall invoked from cwd='/' removes verified FluxMarkdown.app cleanly.
            apps_root_cwd = tmp / "apps-from-root"
            apps_root_cwd.mkdir()
            target_1 = _make_signed_flux_app(apps_root_cwd / "FluxMarkdown.app")
            r_root = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps_root_cwd)],
                cwd="/",
                env=_clean_env(),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_root.returncode, 0, f"cwd=/ uninstall failed: {r_root.stdout}\n{r_root.stderr}")
            self.assertFalse(target_1.exists(), "Verified FluxMarkdown.app must be removed when invoked from /")

            # 2) Uninstall invoked from a subdirectory below --appdir succeeds and leaves sibling untouched.
            apps_sub_cwd = tmp / "apps-from-subdir"
            sub_dir = apps_sub_cwd / "nested-cwd"
            sub_dir.mkdir(parents=True)
            target_2 = _make_signed_flux_app(apps_sub_cwd / "FluxMarkdown.app")
            r_sub = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps_sub_cwd)],
                cwd=str(sub_dir),
                env=_clean_env(),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_sub.returncode, 0, f"subdir cwd uninstall failed: {r_sub.stdout}\n{r_sub.stderr}")
            self.assertFalse(target_2.exists(), "Verified FluxMarkdown.app must be removed when invoked below --appdir")
            self.assertTrue(sub_dir.is_dir(), "Unrelated subdirectory under --appdir must remain untouched")

            # 3) Idempotent uninstall against an absent --appdir succeeds from `/` and does NOT create --appdir!
            absent_apps = tmp / "never-created-apps"
            self.assertFalse(absent_apps.exists())
            r_absent = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(absent_apps)],
                cwd="/",
                env=_clean_env(),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_absent.returncode, 0, f"absent --appdir uninstall failed: {r_absent.stdout}\n{r_absent.stderr}")
            self.assertFalse(absent_apps.exists(), "Idempotent uninstall must not create a missing --appdir")

            # 4) Safety guardrails remain intact from `/`: refuse symlinked --appdir and non-FluxMarkdown bundles!
            real_dir = tmp / "real-target-dir"
            real_dir.mkdir()
            link_dir = tmp / "symlink-appdir"
            link_dir.symlink_to(real_dir)
            r_sym = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(link_dir)],
                cwd="/",
                env=_clean_env(),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(r_sym.returncode, 0, "Symlinked --appdir must still be refused")

            apps_foreign = tmp / "apps-foreign"
            apps_foreign.mkdir()
            foreign_app = _make_signed_flux_app(apps_foreign / "FluxMarkdown.app", bundle_id="com.example.OtherApp")
            r_foreign = subprocess.run(
                ["/bin/bash", str(vendor_script), "--uninstall", "--appdir", str(apps_foreign)],
                cwd="/",
                env=_clean_env(),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(r_foreign.returncode, 0, "Unrelated bundle must still be refused from /")
            self.assertTrue(foreign_app.exists(), "Unrelated bundle must remain untouched")


if __name__ == "__main__":
    unittest.main()
