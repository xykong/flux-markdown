#!/usr/bin/env python3
"""Exercise the real MacPorts export transforms and parse their output with XcodeGen."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class MacPortsExportTests(unittest.TestCase):
    def test_staging_directory_is_invocation_unique_and_uses_flock(self):
        script = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        self.assertIn('mktemp -d "${TMPDIR:-/tmp}/flux-macports-staging.XXXXXX"', script)
        self.assertNotIn('rm -rf "build/macports-staging"', script)
        self.assertIn("fcntl.flock", script)

    @unittest.skipUnless(shutil.which("xcodegen"), "XcodeGen is needed to validate exported projects")
    def test_removing_sparkle_and_tests_leaves_a_valid_project_without_broken_test_target(self):
        script = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        project = (ROOT / "project.yml").read_text(encoding="utf-8")
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            (stage / "project.yml").write_text(project, encoding="utf-8")
            paths = re.findall(r"^\s+- (Sources/[^\s]+|Tests/[^\s]+|benchmark/[^\s]+)", project, re.MULTILINE)
            for name in paths:
                path = stage / name
                if path.suffix == ".swift":
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text("// Fixture\n", encoding="utf-8")
                else:
                    path.mkdir(parents=True, exist_ok=True)
                    (path / "Fixture.swift").write_text("// Fixture\n", encoding="utf-8")
            (stage / "web-renderer/dist").mkdir(parents=True)
            (stage / "web-renderer/dist/index.html").write_text("<html></html>", encoding="utf-8")
            for name in ["MarkdownApp.swift", "UpdateDelegate.swift", "AppUpdaterController.swift"]:
                shutil.copyfile(ROOT / "Sources/Markdown" / name, stage / "Sources/Markdown" / name)
            for argument, target in [("\"$STAGING_DIR/project.yml\"", stage / "project.yml"), ("\"$STAGING_DIR\"", stage)]:
                pattern = r"python3 - " + re.escape(argument) + r" <<'PYEOF'\n(.*?)\nPYEOF"
                block = re.findall(pattern, script, re.DOTALL)[0]
                subprocess.run(["python3", "-", str(target)], input=block, text=True, check=True, capture_output=True)

            transformed_yml = (stage / "project.yml").read_text(encoding="utf-8")
            self.assertNotIn("MarkdownTests:", transformed_yml)
            self.assertNotIn("Sparkle", transformed_yml)

            app = (stage / "Sources/Markdown/MarkdownApp.swift").read_text(encoding="utf-8")
            self.assertNotIn("updaterController", app)
            self.assertNotIn("import Sparkle", app)

            env = dict(os.environ, MARKETING_VERSION="1.0.1", CURRENT_PROJECT_VERSION="1")
            result = subprocess.run(
                ["xcodegen", "generate", "--quiet", "--spec", str(stage / "project.yml"), "--project", str(stage)],
                env=env, text=True, capture_output=True
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            generated = (stage / "FluxMarkdown.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
            self.assertNotIn("XCSwiftPackageProductDependency", generated)
            self.assertNotIn("MarkdownTests.xctest", generated)

    def test_finalization_validates_digests_and_portfile_before_replacing_tarball(self):
        # P2-11: Extract and execute the real finalization Python block from create_macports_tarball.sh.
        script = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        pattern = r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" <<\'PYEOF\'\n(.*?)\nPYEOF'
        block = re.findall(pattern, script, re.DOTALL)[0]
        with tempfile.TemporaryDirectory(prefix="flux-mp-fin-") as d:
            tmp = Path(d)
            staged = tmp / "staged.tar.gz"
            final_tar = tmp / "out/FluxMarkdown-1.0.2-macports-source.tar.gz"
            final_tar.parent.mkdir(parents=True)
            staged.write_bytes(b"new-tarball-payload")
            final_tar.write_bytes(b"original-tarball-bytes")
            portfile = tmp / "Portfile"
            single_space_pf = (
                "github.setup xykong flux-markdown 1.0.1 v\n"
                "checksums rmd160 0000000000000000000000000000000000000000 \\\n"
                " sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n"
                " size 123\n"
            )
            portfile.write_text(single_space_pf, encoding="utf-8")

            # 1. Failing openssl dgst MUST leave existing final tarball and Portfile untouched!
            bad_bin = tmp / "badbin"
            bad_bin.mkdir()
            (bad_bin / "openssl").write_text("#!/bin/sh\nexit 41\n", encoding="utf-8")
            (bad_bin / "openssl").chmod(0o755)
            r_openssl = subprocess.run(
                ["python3", "-", str(staged), str(final_tar), "1.0.2", str(portfile)],
                input=block,
                env=dict(os.environ, PATH=f"{bad_bin}:{os.environ['PATH']}"),
                text=True, capture_output=True,
            )
            self.assertNotEqual(r_openssl.returncode, 0)
            self.assertEqual(final_tar.read_bytes(), b"original-tarball-bytes")
            self.assertEqual(portfile.read_text(encoding="utf-8"), single_space_pf)

            # 2. Malformed Portfile (missing sha256) MUST abort BEFORE replacing final tarball!
            malformed_pf = tmp / "MalformedPortfile"
            malformed_pf.write_text("github.setup xykong flux-markdown 1.0.1 v\nchecksums rmd160 0000000000000000000000000000000000000000 size 123\n", encoding="utf-8")
            r_bad_pf = subprocess.run(
                ["python3", "-", str(staged), str(final_tar), "1.0.2", str(malformed_pf)],
                input=block, text=True, capture_output=True,
            )
            self.assertNotEqual(r_bad_pf.returncode, 0)
            self.assertEqual(final_tar.read_bytes(), b"original-tarball-bytes")

            # 3. Single-space Portfile formatting updates all 4 fields AND replaces tarball cleanly!
            r_ok = subprocess.run(
                ["python3", "-", str(staged), str(final_tar), "1.0.2", str(portfile)],
                input=block, text=True, capture_output=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertEqual(final_tar.read_bytes(), b"new-tarball-payload")
            updated_pf = portfile.read_text(encoding="utf-8")
            self.assertIn("github.setup xykong flux-markdown 1.0.2 v", updated_pf)
            self.assertIn(f"size {len(b'new-tarball-payload')}", updated_pf)
            self.assertNotIn("0000000000000000000000000000000000000000", updated_pf)


if __name__ == "__main__":
    unittest.main()
