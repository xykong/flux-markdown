#!/usr/bin/env python3
"""Behavioral tests for the standalone DMG-embedded vendor installer (scripts/install-flux-markdown.sh).

Runs under stock /bin/bash with restricted PATH=/usr/bin:/bin and isolated temp HOME/appdir
to verify zero repo/uv/Python runtime dependencies.
"""

from __future__ import annotations

import os
import plistlib
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
VENDOR_SCRIPT = ROOT / "scripts" / "install-flux-markdown.sh"


def make_fake_app(
    app_dir: Path,
    *,
    bundle_id: str = "com.xykong.Markdown",
    version: str = "1.0.0",
    editor_state: str = '{"md":"com.apple.TextEdit"}',
    repair_exit: int = 0,
    log_file: Path | None = None,
) -> Path:
    app = app_dir / "FluxMarkdown.app"
    macos = app / "Contents" / "MacOS"
    appex = app / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    macos.mkdir(parents=True, exist_ok=True)
    appex.mkdir(parents=True, exist_ok=True)
    (app / "Contents" / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": bundle_id,
                "CFBundleExecutable": "FluxMarkdown",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": "1",
            }
        )
    )
    log_line = f'printf "%s\\n" "$*" >> "{log_file}"\n' if log_file else ""
    exe = macos / "FluxMarkdown"
    exe.write_text(
        "#!/bin/bash\n"
        f"{log_line}"
        'if [ "${1:-}" = "--default-md-state" ]; then\n'
        f"  printf '%s\\n' '{editor_state}'\n"
        "  exit 0\n"
        "fi\n"
        'if [ "${1:-}" = "--repair-quicklook" ]; then\n'
        f"  exit {repair_exit}\n"
        "fi\n"
        "exit 2\n",
        encoding="utf-8",
    )
    exe.chmod(0o755)
    return app


def make_shim(path: Path, body: str) -> Path:
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


class VendorInstallerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="flux-vendor-installer-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.appdir = self.tmp / "Applications"
        self.appdir.mkdir()
        self.shims = self.tmp / "shims"
        self.shims.mkdir()
        self.codesign_log = self.tmp / "codesign.log"
        self.codesign = make_shim(
            self.shims / "codesign",
            f'#!/bin/bash\nprintf "%s\\n" "$*" >> "{self.codesign_log}"\nexit 0\n',
        )
        self.noop = make_shim(self.shims / "noop", "#!/bin/bash\nexit 0\n")
        # Copy vendor script outside the repo to prove zero repository-relative dependencies.
        self.standalone_script = self.tmp / "install-flux-markdown.sh"
        shutil.copyfile(VENDOR_SCRIPT, self.standalone_script)
        self.standalone_script.chmod(stat.S_IMODE(VENDOR_SCRIPT.stat().st_mode) | 0o111)

    def _run_installer(
        self,
        args: list[str],
        *,
        codesign: Path | None = None,
    ) -> subprocess.CompletedProcess[str]:
        env = {
            "HOME": str(self.home),
            "PATH": "/usr/bin:/bin",
            "TMPDIR": str(self.tmp),
            "FLUX_CODESIGN_BIN": str(codesign or self.codesign),
            "FLUX_XATTR_BIN": str(self.noop),
            "FLUX_LSREGISTER_BIN": str(self.noop),
            "FLUX_PLUGINKIT_BIN": str(self.noop),
        }
        return subprocess.run(
            ["/bin/bash", str(self.standalone_script), *args],
            cwd=self.tmp,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_zero_python_perl_or_uv_dependency_in_vendor_script(self) -> None:
        text = VENDOR_SCRIPT.read_text(encoding="utf-8")
        for forbidden in ("python3", "uv ", "perl", "osascript"):
            self.assertNotIn(forbidden, text, f"Vendor installer must not depend on {forbidden!r}")

    def test_fresh_install_and_reinstall_preserve_editor_state_and_unrelated_files(self) -> None:
        unrelated = self.appdir / "OtherApp.txt"
        unrelated.write_text("keep-me\n", encoding="utf-8")

        stage1 = self.tmp / "stage1"
        log1 = self.tmp / "app1.log"
        src1 = make_fake_app(stage1, version="1.0.0", editor_state='{"md":"com.sublimetext.4"}', log_file=log1)
        r1 = self._run_installer(["--source", str(src1), "--appdir", str(self.appdir)])
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        installed = self.appdir / "FluxMarkdown.app"
        self.assertTrue(installed.is_dir())
        info1 = plistlib.loads((installed / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(info1["CFBundleShortVersionString"], "1.0.0")
        self.assertIn('--repair-quicklook --editor-state {"md":"com.sublimetext.4"}', log1.read_text(encoding="utf-8"))
        self.assertEqual(len(self.codesign_log.read_text(encoding="utf-8").splitlines()), 2)

        stage2 = self.tmp / "stage2"
        log2 = self.tmp / "app2.log"
        src2 = make_fake_app(stage2, version="2.0.0", editor_state='{"md":"com.sublimetext.4"}', log_file=log2)
        r2 = self._run_installer(["--source", str(src2), "--appdir", str(self.appdir)])
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        info2 = plistlib.loads((installed / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(info2["CFBundleShortVersionString"], "2.0.0")
        self.assertEqual(unrelated.read_text(encoding="utf-8"), "keep-me\n")
        self.assertEqual(list(self.appdir.glob(".flux-install.*")), [])

    def test_registration_failure_rolls_back_previous_app(self) -> None:
        make_fake_app(self.appdir, version="1.0.0")
        stage = self.tmp / "stage-bad-reg"
        src = make_fake_app(stage, version="2.0.0", repair_exit=1)

        r = self._run_installer(["--source", str(src), "--appdir", str(self.appdir)])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("previous application restored", r.stderr)
        info = plistlib.loads((self.appdir / "FluxMarkdown.app" / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(info["CFBundleShortVersionString"], "1.0.0")
        self.assertEqual(list(self.appdir.glob(".flux-install.*")), [])

    def test_failed_fresh_install_leaves_no_partial_app(self) -> None:
        stage = self.tmp / "stage-fresh-fail"
        src = make_fake_app(stage, version="2.0.0", repair_exit=1)

        r = self._run_installer(["--source", str(src), "--appdir", str(self.appdir)])
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("previous application restored", r.stderr)
        self.assertIn("no previous application was present to restore", r.stderr)
        self.assertFalse((self.appdir / "FluxMarkdown.app").exists())
        self.assertEqual(list(self.appdir.glob(".flux-install.*")), [])

    def test_invalid_sources_and_bad_signature_are_rejected_without_mutating_installed_app(self) -> None:
        make_fake_app(self.appdir, version="1.0.0")

        # Relative path rejected
        r_rel = self._run_installer(["--source", "relative/FluxMarkdown.app", "--appdir", str(self.appdir)])
        self.assertEqual(r_rel.returncode, 2)

        # Wrong CFBundleIdentifier rejected
        bad_id_dir = self.tmp / "bad-id"
        bad_id = make_fake_app(bad_id_dir, bundle_id="com.example.Evil", version="9.9.9")
        r_id = self._run_installer(["--source", str(bad_id), "--appdir", str(self.appdir)])
        self.assertEqual(r_id.returncode, 2)

        # Symlinked source rejected
        real_src_dir = self.tmp / "real-src"
        real_src = make_fake_app(real_src_dir, version="2.0.0")
        sym_src = self.tmp / "sym.app"
        sym_src.symlink_to(real_src)
        r_sym = self._run_installer(["--source", str(sym_src), "--appdir", str(self.appdir)])
        self.assertEqual(r_sym.returncode, 2)

        # Failing codesign verification rejected
        fail_codesign = make_shim(self.shims / "fail-codesign", "#!/bin/bash\nexit 1\n")
        r_sig = self._run_installer(["--source", str(real_src), "--appdir", str(self.appdir)], codesign=fail_codesign)
        self.assertNotEqual(r_sig.returncode, 0)

        # Original 1.0.0 app must remain intact
        info = plistlib.loads((self.appdir / "FluxMarkdown.app" / "Contents" / "Info.plist").read_bytes())
        self.assertEqual(info["CFBundleShortVersionString"], "1.0.0")


if __name__ == "__main__":
    unittest.main()
