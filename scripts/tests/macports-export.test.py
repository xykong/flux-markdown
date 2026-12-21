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


if __name__ == "__main__":
    unittest.main()
