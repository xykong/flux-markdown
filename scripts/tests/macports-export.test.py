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
        pattern = r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" <<\'PYEOF\'\n(.*?)\nPYEOF'
        block = re.findall(pattern, script, re.DOTALL)[0]
        dummy_commit = "a" * 40
        with tempfile.TemporaryDirectory(prefix="flux-mp-fin-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            repo.mkdir()
            git_env = {
                k: v for k, v in os.environ.items()
                if not k.startswith("GIT_") and not k.startswith("FLUX_TEST_") and not k.startswith("FLUX_PORTFILE_")
            }
            git_env.update({
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "FLUX_PORTFILE_INTENT_OUT": str(tmp / "test-portfile-intent.json"),
                "FLUX_PORTFILE_DIGEST_OUT": str(tmp / "test-portfile-digest.sha256"),
            })
            subprocess.run(["git", "init", "-b", "master"], cwd=repo, env=git_env, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, env=git_env, check=True)
            staged = tmp / "staged.tar.gz"
            final_tar = tmp / "out/FluxMarkdown-1.0.2-macports-source.tar.gz"
            final_tar.parent.mkdir(parents=True)
            staged.write_bytes(b"new-tarball-payload")
            final_tar.write_bytes(b"original-tarball-bytes")
            (repo / "macports").mkdir()
            portfile = repo / "macports/Portfile"
            single_space_pf = (
                "github.setup xykong flux-markdown 1.0.1 v\n"
                "checksums rmd160 0000000000000000000000000000000000000000 \\\n"
                " sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n"
                " size 123\n"
            )
            portfile.write_text(single_space_pf, encoding="utf-8")
            subprocess.run(["git", "add", "macports/Portfile"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-m", "init portfile"], cwd=repo, env=git_env, check=True, capture_output=True)
            good_commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=git_env, text=True).strip()

            # 1. Failing openssl dgst MUST leave existing final tarball and Portfile untouched!
            bad_bin = tmp / "badbin"
            bad_bin.mkdir()
            (bad_bin / "openssl").write_text("#!/bin/sh\nexit 41\n", encoding="utf-8")
            (bad_bin / "openssl").chmod(0o755)
            r_openssl = subprocess.run(
                ["python3", "-", str(staged), str(final_tar), "1.0.2", str(portfile), good_commit],
                input=block,
                env=dict(git_env, PATH=f"{bad_bin}:{os.environ['PATH']}"),
                text=True, capture_output=True,
            )
            self.assertNotEqual(r_openssl.returncode, 0)
            self.assertEqual(final_tar.read_bytes(), b"original-tarball-bytes")
            self.assertEqual(portfile.read_text(encoding="utf-8"), single_space_pf)

            # 2. Malformed Portfile (missing sha256) committed at pinned ref MUST abort BEFORE replacing final tarball!
            bad_repo = tmp / "bad-repo"
            bad_repo.mkdir()
            subprocess.run(["git", "init", "-b", "master"], cwd=bad_repo, env=git_env, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=bad_repo, env=git_env, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=bad_repo, env=git_env, check=True)
            (bad_repo / "macports").mkdir()
            malformed_pf = bad_repo / "macports/Portfile"
            malformed_pf.write_text("github.setup xykong flux-markdown 1.0.1 v\nchecksums rmd160 0000000000000000000000000000000000000000 size 123\n", encoding="utf-8")
            subprocess.run(["git", "add", "macports/Portfile"], cwd=bad_repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-m", "malformed"], cwd=bad_repo, env=git_env, check=True, capture_output=True)
            bad_commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=bad_repo, env=git_env, text=True).strip()
            r_bad_pf = subprocess.run(
                ["python3", "-", str(staged), str(final_tar), "1.0.2", str(malformed_pf), bad_commit],
                input=block, env=git_env, text=True, capture_output=True,
            )
            self.assertNotEqual(r_bad_pf.returncode, 0)
            self.assertEqual(final_tar.read_bytes(), b"original-tarball-bytes")

            # 3. Single-space Portfile formatting updates all 4 fields AND replaces tarball cleanly!
            r_ok = subprocess.run(
                ["python3", "-", str(staged), str(final_tar), "1.0.2", str(portfile), good_commit],
                input=block, env=git_env, text=True, capture_output=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertEqual(final_tar.read_bytes(), b"new-tarball-payload")
            updated_pf = portfile.read_text(encoding="utf-8")
            self.assertIn("github.setup xykong flux-markdown 1.0.2 v", updated_pf)
            self.assertIn(f"size {len(b'new-tarball-payload')}", updated_pf)
            self.assertNotIn("0000000000000000000000000000000000000000", updated_pf)

    def test_b5_15_fresh_tarball_removed_and_failed_backup_rollback_preserved(self):
        # B5-15: (1) On fresh generation (no prior tarball), Portfile replace failure deletes the newly created tarball.
        #        (2) On overwrite where rollback os.replace ALSO fails, the backup file is preserved and reported!
        script = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        pattern = r'python3 - "\$STAGED_TARBALL" "\$TARBALL_PATH" "\$VERSION" "\$PORTFILE" "\$ARCHIVE_COMMIT" <<\'PYEOF\'\n(.*?)\nPYEOF'
        block = re.findall(pattern, script, re.DOTALL)[0]
        with tempfile.TemporaryDirectory(prefix="flux-mp-b515-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            repo.mkdir()
            git_env = {
                k: v for k, v in os.environ.items()
                if not k.startswith("GIT_") and not k.startswith("FLUX_TEST_") and not k.startswith("FLUX_PORTFILE_")
            }
            git_env.update({
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "FLUX_PORTFILE_INTENT_OUT": str(tmp / "test-portfile-intent.json"),
                "FLUX_PORTFILE_DIGEST_OUT": str(tmp / "test-portfile-digest.sha256"),
            })
            subprocess.run(["git", "init", "-b", "master"], cwd=repo, env=git_env, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, env=git_env, check=True)
            staged = tmp / "staged.tar.gz"
            staged.write_bytes(b"fresh-tarball-bytes")
            (repo / "macports").mkdir()
            portfile = repo / "macports/Portfile"
            portfile.write_text(
                "github.setup xykong flux-markdown 1.0.1 v\n"
                "checksums rmd160 0000000000000000000000000000000000000000 \\\n"
                " sha256 0000000000000000000000000000000000000000000000000000000000000000 \\\n"
                " size 123\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "add", "macports/Portfile"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-m", "init"], cwd=repo, env=git_env, check=True, capture_output=True)
            pin_commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=git_env, text=True).strip()
            orig_pf_text = portfile.read_text(encoding="utf-8")
            # 1a. Tarball os.replace failure rolls back atomically swapped Portfile and leaves fresh tarball absent.
            fresh_tar0 = tmp / "out0/FluxMarkdown-1.0.2-macports-source.tar.gz"
            fault0 = tmp / "fault0"
            fault0.mkdir()
            (fault0 / "sitecustomize.py").write_text(
                "import os\n"
                "def _r(src, dst):\n"
                "    raise OSError('Simulated tarball replace failure')\n"
                "os.replace = _r\n",
                encoding="utf-8",
            )
            r0 = subprocess.run(
                ["python3", "-", str(staged), str(fresh_tar0), "1.0.2", str(portfile), pin_commit],
                input=block,
                env=dict(git_env, PYTHONPATH=str(fault0)),
                text=True, capture_output=True,
            )
            self.assertNotEqual(r0.returncode, 0)
            self.assertFalse(fresh_tar0.exists())
            self.assertEqual(portfile.read_text(encoding="utf-8"), orig_pf_text, "Portfile must roll back when tarball replace fails")

            # 1b. Fresh tarball (no pre-existing final_tar): fail 2nd os.replace (post-tarball digest commit)
            # -> fresh tarball MUST be unlinked AND Portfile MUST be rolled back!
            fresh_tar = tmp / "out1/FluxMarkdown-1.0.2-macports-source.tar.gz"
            fault1 = tmp / "fault1"
            fault1.mkdir()
            (fault1 / "sitecustomize.py").write_text(
                "import os\n"
                "_orig = os.replace\n"
                "_n = 0\n"
                "def _r(src, dst):\n"
                "    global _n\n"
                "    _n += 1\n"
                "    if _n == 2:\n"
                "        raise OSError('Simulated post-tarball commit failure')\n"
                "    return _orig(src, dst)\n"
                "os.replace = _r\n",
                encoding="utf-8",
            )
            r1 = subprocess.run(
                ["python3", "-", str(staged), str(fresh_tar), "1.0.2", str(portfile), pin_commit],
                input=block,
                env=dict(git_env, PYTHONPATH=str(fault1), FLUX_PORTFILE_DIGEST_OUT=str(tmp / "out1/pf.sha")),
                text=True, capture_output=True,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertFalse(fresh_tar.exists(), "Newly created tarball must be unlinked when commit fails")
            self.assertEqual(portfile.read_text(encoding="utf-8"), orig_pf_text, "Portfile must roll back when commit fails")

            # 2. Pre-existing tarball where BOTH 2nd replace (post-tarball commit) AND 3rd replace (rollback) fail
            # -> backup preserved AND Portfile rolled back!
            existing_tar = tmp / "out2/FluxMarkdown-1.0.2-macports-source.tar.gz"
            existing_tar.parent.mkdir(parents=True)
            existing_tar.write_bytes(b"precious-old-tarball")
            fault2 = tmp / "fault2"
            fault2.mkdir()
            (fault2 / "sitecustomize.py").write_text(
                "import os\n"
                "_orig = os.replace\n"
                "_n = 0\n"
                "def _r(src, dst):\n"
                "    global _n\n"
                "    _n += 1\n"
                "    if _n >= 2:\n"
                "        raise OSError('Simulated commit and rollback failure')\n"
                "    return _orig(src, dst)\n"
                "os.replace = _r\n",
                encoding="utf-8",
            )
            r2 = subprocess.run(
                ["python3", "-", str(staged), str(existing_tar), "1.0.2", str(portfile), pin_commit],
                input=block,
                env=dict(git_env, PYTHONPATH=str(fault2), FLUX_PORTFILE_DIGEST_OUT=str(tmp / "out2/pf.sha")),
                text=True, capture_output=True,
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertIn("backup preserved at:", r2.stderr)
            self.assertEqual(portfile.read_text(encoding="utf-8"), orig_pf_text)
            backups = list(existing_tar.parent.glob("*.bak.*"))
            self.assertEqual(len(backups), 1, f"Backup tarball must be preserved when rollback fails: {backups}")
            self.assertEqual(backups[0].read_bytes(), b"precious-old-tarball")


if __name__ == "__main__":
    unittest.main()
