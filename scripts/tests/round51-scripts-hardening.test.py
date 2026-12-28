#!/usr/bin/env python3
"""Round 51 regression tests: redirected-Git checkout rejection across standalone release/build scripts."""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402


def _clean_env(tmp_home: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"),
        "HOME": str(tmp_home),
        "TMPDIR": str(tmp_home),
        "LANG": "C",
        "LC_ALL": "C",
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    for k in (
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_INDEX_FILE",
        "GIT_GRAFT_FILE",
    ):
        env.pop(k, None)
    if extra:
        env.update(extra)
    env = ql_test_isolation.apply_ql_test_isolation(env, tmp_home / "ql-iso")
    return env


def _git(cwd: Path, env: dict[str, str], *args: str) -> str:
    return subprocess.check_output(
        ["git", *args],
        cwd=str(cwd),
        env=env,
        text=True,
        stderr=subprocess.STDOUT,
    ).strip()


def _init_clone(
    repo: Path,
    origin: Path,
    env: dict[str, str],
    *,
    version: str,
    changelog: str,
    tag: str | None = None,
    scripts_to_copy: tuple[str, ...] = (),
) -> str:
    repo.mkdir(parents=True, exist_ok=True)
    _git(repo, env, "init", "-b", "master")
    _git(repo, env, "config", "user.email", "test@example.com")
    _git(repo, env, "config", "user.name", "Test")
    _git(repo, env, "remote", "add", "origin", str(origin))
    (repo / ".version").write_text(f"{version}\n", encoding="utf-8")
    (repo / "CHANGELOG.md").write_text(changelog, encoding="utf-8")
    (repo / "scripts").mkdir(exist_ok=True)
    for name in scripts_to_copy:
        dst = repo / "scripts" / name
        shutil.copy2(ROOT / "scripts" / name, dst)
        dst.chmod(0o755)
    _git(repo, env, "add", ".")
    _git(repo, env, "commit", "-m", f"seed {version}")
    if tag:
        _git(repo, env, "tag", tag)
    return _git(repo, env, "rev-parse", "HEAD")


class Round51RedirectedGitCheckoutGuardTests(unittest.TestCase):
    def test_f01_delete_release_rejects_redirected_git_without_touching_tags_or_journal(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r51-f01-") as d:
            tmp = Path(d)
            env = _clean_env(tmp)
            origin = tmp / "origin.git"
            origin.mkdir()
            _git(origin, env, "init", "--bare")

            repo_a = tmp / "clone-a"
            repo_b = tmp / "clone-b"
            _init_clone(
                repo_a,
                origin,
                env,
                version="1.2.3",
                changelog="## [1.2.3]\n- A\n",
                tag="v1.2.3",
                scripts_to_copy=("delete_release.sh", "release-repo-guard.sh"),
            )
            _init_clone(
                repo_b,
                origin,
                env,
                version="1.2.3",
                changelog="## [1.2.3]\n- B\n",
                tag="v1.2.3",
                scripts_to_copy=("delete_release.sh", "release-repo-guard.sh"),
            )

            poisoned = dict(env)
            poisoned["GIT_DIR"] = str(repo_b / ".git")
            poisoned["GIT_WORK_TREE"] = str(repo_a)

            res = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts/delete_release.sh"), "1.2.3"],
                cwd=str(repo_a),
                env=poisoned,
                input="y\n",
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, "F-01: delete_release.sh must reject GIT_DIR/GIT_WORK_TREE redirect")
            self.assertIn("Redirected Git environment variable", res.stderr)
            self.assertFalse((repo_a / "build").exists(), "F-01: Must create no recovery journal or artifacts on rejection")
            self.assertFalse((repo_b / "build").exists(), "F-01: Must not touch clone B")
            self.assertEqual(_git(repo_a, env, "tag", "-l", "v1.2.3"), "v1.2.3")
            self.assertEqual(_git(repo_b, env, "tag", "-l", "v1.2.3"), "v1.2.3")

            # Cross-checkout cwd invocation (A's script run from B) must also fail closed!
            res_cross = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts/delete_release.sh"), "1.2.3"],
                cwd=str(repo_b),
                env=env,
                input="y\n",
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res_cross.returncode, 0)
            self.assertIn("must run inside checkout", res_cross.stderr)

    def test_f02_build_release_remotely_rejects_redirected_git_before_state_or_dispatch(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r51-f02-") as d:
            tmp = Path(d)
            tools = tmp / "bin"
            tools.mkdir()
            gh_log = tmp / "gh.log"
            gh_stub = tools / "gh"
            gh_stub.write_text(
                f'#!/bin/bash\nprintf "%s\\n" "$*" >> "{gh_log}"\nexit 0\n',
                encoding="utf-8",
            )
            gh_stub.chmod(0o755)
            env = _clean_env(tmp, {"PATH": f"{tools}:{os.environ.get('PATH', '/usr/bin:/bin')}"})
            origin = tmp / "origin.git"
            origin.mkdir()
            _git(origin, env, "init", "--bare")

            repo_a = tmp / "clone-a"
            repo_b = tmp / "clone-b"
            _init_clone(
                repo_a,
                origin,
                env,
                version="1.2.3",
                changelog="## [1.2.3]\n- A\n",
                scripts_to_copy=("build-release-remotely.sh", "release-repo-guard.sh"),
            )
            sha_b = _init_clone(
                repo_b,
                origin,
                env,
                version="1.2.4",
                changelog="## [1.2.4]\n- B\n",
                scripts_to_copy=("build-release-remotely.sh", "release-repo-guard.sh"),
            )

            poisoned = dict(env)
            poisoned["GIT_DIR"] = str(repo_b / ".git")
            poisoned["GIT_WORK_TREE"] = str(repo_a)

            res = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts/build-release-remotely.sh"), "master", sha_b],
                cwd=str(repo_a),
                env=poisoned,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, "F-02: build-release-remotely.sh must reject redirected Git")
            self.assertIn("Redirected Git environment variable", res.stderr)
            self.assertFalse((repo_a / "build").exists(), "F-02: No state file or build dir may be created on rejection")
            self.assertFalse(gh_log.exists(), "F-02: gh must never be invoked on redirected checkout rejection")

    def test_f03_generate_appcast_from_tag_rejects_redirected_git_before_writes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r51-f03-") as d:
            tmp = Path(d)
            env = _clean_env(tmp)
            origin = tmp / "origin.git"
            origin.mkdir()
            _git(origin, env, "init", "--bare")

            repo_a = tmp / "clone-a"
            repo_b = tmp / "clone-b"
            for repo, notes in ((repo_a, "## [1.2.3]\n- Notes from A\n"), (repo_b, "## [1.2.3]\n- Notes from B\n")):
                _init_clone(
                    repo,
                    origin,
                    env,
                    version="1.2.3",
                    changelog=notes,
                    tag="v1.2.3",
                    scripts_to_copy=("generate-appcast.sh", "release-repo-guard.sh", "write-appcast-item.py", "render-release-notes.cjs"),
                )

            orig_appcast = "<rss><channel><title>Unchanged</title></channel></rss>\n"
            (repo_a / "appcast.xml").write_text(orig_appcast, encoding="utf-8")
            dmg = repo_a / "FluxMarkdown.dmg"
            dmg.write_bytes(b"fake-dmg")
            digest_out = tmp / "appcast.sha256"

            poisoned = dict(env)
            poisoned["GIT_DIR"] = str(repo_b / ".git")
            poisoned["GIT_WORK_TREE"] = str(repo_a)
            poisoned["APPCAST_DIGEST_OUT"] = str(digest_out)

            res = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts/generate-appcast.sh"), "--from-tag", str(dmg)],
                cwd=str(repo_a),
                env=poisoned,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, "F-03: generate-appcast.sh --from-tag must reject redirected Git")
            self.assertIn("Redirected Git environment variable", res.stderr)
            self.assertEqual((repo_a / "appcast.xml").read_text(encoding="utf-8"), orig_appcast)
            self.assertFalse(digest_out.exists(), "F-03: No digest file may be written on rejection")

    def test_f04_create_dmg_normal_and_commit_reject_redirected_git_without_lock_or_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r51-f04-") as d:
            tmp = Path(d)
            env = _clean_env(tmp)
            origin = tmp / "origin.git"
            origin.mkdir()
            _git(origin, env, "init", "--bare")

            repo_a = tmp / "clone-a"
            repo_b = tmp / "clone-b"
            _init_clone(
                repo_a,
                origin,
                env,
                version="1.2.3",
                changelog="## [1.2.3]\n- A\n",
                scripts_to_copy=("create_dmg.sh", "release-repo-guard.sh"),
            )
            sha_b = _init_clone(
                repo_b,
                origin,
                env,
                version="1.2.4",
                changelog="## [1.2.4]\n- B\n",
                scripts_to_copy=("create_dmg.sh", "release-repo-guard.sh"),
            )

            poisoned = dict(env)
            poisoned["GIT_DIR"] = str(repo_b / ".git")
            poisoned["GIT_WORK_TREE"] = str(repo_a)

            out_normal = tmp / "out-normal.dmg"
            out_commit = tmp / "out-commit.dmg"

            for mode, argv, out_path in (
                ("normal", ["/bin/bash", str(repo_a / "scripts/create_dmg.sh"), "--output", str(out_normal)], out_normal),
                ("commit", ["/bin/bash", str(repo_a / "scripts/create_dmg.sh"), "--commit", sha_b, "--output", str(out_commit)], out_commit),
            ):
                with self.subTest(mode=mode):
                    res = subprocess.run(
                        argv,
                        cwd=str(repo_a),
                        env=poisoned,
                        capture_output=True,
                        text=True,
                        timeout=15,
                    )
                    self.assertNotEqual(res.returncode, 0, f"F-04 ({mode}): create_dmg.sh must reject redirected Git")
                    self.assertIn("Redirected Git environment variable", res.stderr)
                    self.assertFalse(out_path.exists(), f"F-04 ({mode}): Must emit no DMG on rejection")
                    self.assertFalse(list((repo_a / ".git").glob("flux-release*.lock")), f"F-04 ({mode}): Must create no lock in A")
                    self.assertFalse(list((repo_b / ".git").glob("flux-release*.lock")), f"F-04 ({mode}): Must create no lock in B")
                    self.assertFalse((repo_a / "build").exists(), f"F-04 ({mode}): Must create no build dir/manifest in A")

    def test_f05_build_issue64_math_backend_and_release_manifest_reject_redirected_git(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r51-f05-") as d:
            tmp = Path(d)
            env = _clean_env(tmp)
            origin = tmp / "origin.git"
            origin.mkdir()
            _git(origin, env, "init", "--bare")

            repo_a = tmp / "clone-a"
            repo_b = tmp / "clone-b"
            for repo, ver in ((repo_a, "1.2.3"), (repo_b, "1.2.4")):
                (repo / "web-renderer").mkdir(parents=True, exist_ok=True)
                (repo / "web-renderer/package-lock.json").write_text('{"name":"test"}\n', encoding="utf-8")
                _init_clone(
                    repo,
                    origin,
                    env,
                    version=ver,
                    changelog=f"## [{ver}]\n- test\n",
                    scripts_to_copy=("build-issue64-math-backend.sh", "release-repo-guard.sh", "release-manifest.py"),
                )

            poisoned = dict(env)
            poisoned["GIT_DIR"] = str(repo_b / ".git")
            poisoned["GIT_WORK_TREE"] = str(repo_a)

            out_dir = tmp / "math-backend-out"
            res = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts/build-issue64-math-backend.sh"), "current", str(out_dir)],
                cwd=str(repo_a),
                env=poisoned,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res.returncode, 0, "F-05: build-issue64-math-backend.sh must reject redirected Git")
            self.assertIn("Redirected Git environment variable", res.stderr)
            self.assertFalse(out_dir.exists(), "F-05: Output directory and profile.json must not be created on rejection")

            res_mf = subprocess.run(
                [sys.executable, str(repo_a / "scripts/release-manifest.py"), "verify"],
                cwd=str(repo_a),
                env=poisoned,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res_mf.returncode, 0, "release-manifest.py must also reject redirected Git")
            self.assertIn("Redirected Git environment variable", res_mf.stderr)


if __name__ == "__main__":
    unittest.main()
