#!/usr/bin/env python3
"""Round 53 hardening regression tests for release, Homebrew, manifest, and benchmark scripts."""
from __future__ import annotations

import ast
import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ql_test_isolation  # noqa: E402

VALID_1X1_PNG_BYTES = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)


def _clean_env(tmp_dir: Path, **extra: str) -> dict[str, str]:
    env = dict(os.environ)
    for k in (
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_GRAFT_FILE",
        "GIT_PREFIX",
        "GIT_SUPER_PREFIX",
        "GIT_CONFIG_PARAMETERS",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_SYSTEM",
        "GH_REPO",
        "RELEASE_TARGET_REPO",
        "FLUX_QL_BENCH_RESULTS_DIR",
        "FLUX_QLMANAGE_BIN",
        "FLUX_QL_BENCH_TIMEOUT_SECONDS",
        "FLUX_QL_RESET_SLEEP_SECONDS",
        "WARMUP",
        "ITERATIONS",
        "COLD_RUNS",
    ):
        env.pop(k, None)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env.update(extra)
    env = ql_test_isolation.apply_ql_test_isolation(env, tmp_dir)
    return env


def _git(repo: Path, env: dict[str, str], *args: str) -> str:
    res = subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env,
        capture_output=True,
        text=True,
        check=True,
        timeout=20,
    )
    return res.stdout.strip()


class Round53ScriptsHardeningTests(unittest.TestCase):
    # MARK: - F-01 (P1): Release/Homebrew Python heredocs are Python 3.9-compatible

    def test_f01_release_and_benchmark_python_heredocs_compatible_with_python_39(self) -> None:
        heredoc_re = re.compile(r"python3[^\n]*<<'([A-Za-z0-9_]+)'\n(.*?)\n\1(?:\n|\Z)", re.S)
        checked = 0
        for script_path in sorted(
            list((ROOT / "scripts").glob("*.sh")) + list((ROOT / "benchmark").rglob("*.sh"))
        ):
            text = script_path.read_text(encoding="utf-8")
            for match in heredoc_re.finditer(text):
                checked += 1
                tag, body = match.group(1), match.group(2)
                tree = ast.parse(body, filename=f"{script_path.name}:{tag}")
                has_future_ann = any(
                    isinstance(node, ast.ImportFrom)
                    and node.module == "__future__"
                    and any(alias.name == "annotations" for alias in node.names)
                    for node in tree.body
                )
                if not has_future_ann:
                    for node in ast.walk(tree):
                        anns = []
                        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                            anns.extend(
                                a.annotation
                                for a in (
                                    node.args.posonlyargs
                                    + node.args.args
                                    + node.args.kwonlyargs
                                )
                                if a.annotation is not None
                            )
                            if node.args.vararg and node.args.vararg.annotation:
                                anns.append(node.args.vararg.annotation)
                            if node.args.kwarg and node.args.kwarg.annotation:
                                anns.append(node.args.kwarg.annotation)
                            if node.returns is not None:
                                anns.append(node.returns)
                        elif isinstance(node, ast.AnnAssign) and node.annotation is not None:
                            anns.append(node.annotation)
                        for ann in anns:
                            for sub in ast.walk(ann):
                                if isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.BitOr):
                                    self.fail(
                                        f"PEP 604 union annotation without 'from __future__ import annotations' "
                                        f"in {script_path.relative_to(ROOT)} heredoc {tag}"
                                    )
        self.assertGreater(checked, 100, "Expected to inspect all embedded python3 heredocs")

        # Execute the exact extracted cask parsers from PY_FINALIZE_HB and PY_RECONCILE_CASK_SHA
        # under the active Python interpreter (covering BOTH Python 3.14 and Apple Python 3.9).
        sample_cask = (
            'cask "flux-markdown" do\n'
            '  version "1.99.999"\n'
            '  sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"\n'
            '  caveats <<~EOS\n'
            '    version "0.0.0"\n'
            '    sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"\n'
            '  EOS\n'
            'end\n'
        )

        pub_text = (ROOT / "scripts/publish-release.sh").read_text(encoding="utf-8")
        m_pub = re.search(r"<<'PY_FINALIZE_HB'\n(.*?)\nPY_FINALIZE_HB", pub_text, re.S)
        self.assertIsNotNone(m_pub)
        pub_body = m_pub.group(1)
        self.assertTrue(pub_body.startswith("from __future__ import annotations\n"))
        fn_start = pub_body.index("def _parse_top_level_cask_meta(")
        fn_end = pub_body.index("\nfor label, raw in", fn_start)
        pub_ns: dict[str, object] = {}
        exec("from __future__ import annotations\nimport re\n" + pub_body[fn_start:fn_end], pub_ns)
        versions, hashes = pub_ns["_parse_top_level_cask_meta"](sample_cask)
        self.assertEqual(versions, ["1.99.999"])
        self.assertEqual(hashes, ["a" * 64])

        hb_text = (ROOT / "scripts/update-homebrew-cask.sh").read_text(encoding="utf-8")
        m_hb = re.search(r"<<'PY_RECONCILE_CASK_SHA'\n(.*?)\nPY_RECONCILE_CASK_SHA", hb_text, re.S)
        self.assertIsNotNone(m_hb)
        hb_body = m_hb.group(1)
        self.assertTrue(hb_body.startswith("from __future__ import annotations\n"))
        hb_fn_start = hb_body.index("def parse_top_level_sha256(")
        hb_fn_end = hb_body.index("\ntap_p, off_p", hb_fn_start)
        hb_ns: dict[str, object] = {}
        exec("from __future__ import annotations\nimport re\n" + hb_body[hb_fn_start:hb_fn_end], hb_ns)
        self.assertEqual(hb_ns["parse_top_level_sha256"](sample_cask), ["a" * 64])

    # MARK: - F-02 (P2): --clear-pending-intent binds to VERIFIED_CHECKOUT_ROOT, not $PWD

    def test_f02_clear_pending_intent_resolves_checkout_root_from_subdir_and_rejects_external_cwd(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r53-f02-") as td:
            tmp = Path(td)
            env = _clean_env(tmp)
            checkout = tmp / "checkout"
            external = tmp / "elsewhere"
            checkout.mkdir()
            external.mkdir()

            _git(checkout, env, "init", "-q")
            scripts_dir = checkout / "scripts"
            scripts_dir.mkdir()
            for fn in ("build-release-remotely.sh", "release-repo-guard.sh"):
                shutil.copy2(ROOT / "scripts" / fn, scripts_dir / fn)

            art_dir = checkout / "build" / "artifacts"
            art_dir.mkdir(parents=True)
            commit_a = "1" * 40
            commit_b = "2" * 40
            key_a = f"xykong/flux-markdown|1.88.100|{commit_a}"
            key_b = f"xykong/flux-markdown|1.88.100|{commit_b}"
            rec_a = {
                "version": "1.88.100",
                "commit": commit_a,
                "repo": "xykong/flux-markdown",
                "dispatch_state": "dispatching",
                "dispatch_token": "tok-sub",
                "run_id": "",
            }
            rec_b = {
                "version": "1.88.100",
                "commit": commit_b,
                "repo": "xykong/flux-markdown",
                "dispatch_state": "dispatched",
                "dispatch_token": "tok-live",
                "run_id": "123456789",
            }
            state_file = art_dir / "remote-build-run-v1.88.100.json"
            payload = dict(rec_a)
            payload["by_identity"] = {key_a: rec_a, key_b: rec_b}
            state_file.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

            script_abs = str(scripts_dir / "build-release-remotely.sh")

            # 1) External CWD outside checkout must be rejected (never falsely exiting 0 "nothing to clear").
            res_ext = subprocess.run(
                ["bash", script_abs, "--clear-pending-intent", "1.88.100", commit_a, "tok-sub", "xykong/flux-markdown"],
                cwd=str(external),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res_ext.returncode, 0, "External cwd must fail closed")
            self.assertIn("must run inside checkout", res_ext.stderr)
            self.assertIn(key_a, json.loads(state_file.read_text(encoding="utf-8"))["by_identity"])

            # 2) Non-default GIT_INDEX_FILE must be rejected before mutating state.
            poisoned_idx = dict(env)
            poisoned_idx["GIT_INDEX_FILE"] = str(tmp / "alternate.index")
            res_idx = subprocess.run(
                ["bash", script_abs, "--clear-pending-intent", "1.88.100", commit_a, "tok-sub", "xykong/flux-markdown"],
                cwd=str(scripts_dir),
                env=poisoned_idx,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res_idx.returncode, 0, "Non-default GIT_INDEX_FILE must be rejected")
            self.assertIn(key_a, json.loads(state_file.read_text(encoding="utf-8"))["by_identity"])

            # 3) Invoking from <checkout>/scripts MUST clear <checkout>/build/artifacts/... (not scripts/build/...).
            res_sub = subprocess.run(
                ["bash", script_abs, "--clear-pending-intent", "1.88.100", commit_a, "tok-sub", "xykong/flux-markdown"],
                cwd=str(scripts_dir),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res_sub.returncode, 0, res_sub.stderr)
            updated = json.loads(state_file.read_text(encoding="utf-8"))
            self.assertNotIn(key_a, updated["by_identity"])
            self.assertIn(key_b, updated["by_identity"])
            self.assertFalse((scripts_dir / "build").exists(), "Must never create state under scripts/build")

    # MARK: - F-03 (P2): run-all.sh forwards cold budget to ql-bench.sh & ql-bench records meta budgets

    def test_f03_ql_bench_cold_options_meta_and_run_all_forwarding(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r53-f03-") as td:
            root = Path(td)
            env = _clean_env(root)

            # Part A: ql-bench.sh executes exact cold_warmup, cold_iterations, warmup, iterations and records them in meta.
            fake_bin = root / "bin"
            fake_bin.mkdir()
            calls_log = root / "ql-calls.jsonl"
            fake_ql = fake_bin / "fake-qlmanage"
            fake_ql.write_text(
                f"#!{sys.executable}\n"
                "import json, pathlib, sys\n"
                f"png = {VALID_1X1_PNG_BYTES!r}\n"
                f"with open({str(calls_log)!r}, 'a', encoding='utf-8') as fh:\n"
                "    fh.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "args = sys.argv[1:]\n"
                "if '-r' in args:\n"
                "    raise SystemExit(0)\n"
                "out_dir = pathlib.Path(args[args.index('-o') + 1])\n"
                "src = pathlib.Path(args[-1])\n"
                "(out_dir / (src.name + '.png')).write_bytes(png)\n",
                encoding="utf-8",
            )
            fake_ql.chmod(0o755)

            results_dir = root / "results"
            results_dir.mkdir()
            ql_env = dict(env)
            ql_env["FLUX_QLMANAGE_BIN"] = str(fake_ql)
            ql_env["FLUX_QL_BENCH_RESULTS_DIR"] = str(results_dir)
            ql_env["FLUX_QL_RESET_SLEEP_SECONDS"] = "0.01"

            res_ql = subprocess.run(
                [
                    "bash",
                    str(ROOT / "benchmark/ql-bench/ql-bench.sh"),
                    "--warmup", "0",
                    "--iterations", "3",
                    "--cold-warmup", "1",
                    "--cold-iterations", "2",
                    "--fixture", "01-tiny",
                ],
                env=ql_env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res_ql.returncode, 0, res_ql.stdout + "\n" + res_ql.stderr)

            report = json.loads((results_dir / "ql-bench-latest.json").read_text(encoding="utf-8"))
            meta = report["meta"]
            self.assertEqual(meta["warmup_runs"], 0)
            self.assertEqual(meta["bench_runs"], 3)
            self.assertEqual(meta["cold_warmup_runs"], 1)
            self.assertEqual(meta["cold_bench_runs"], 2)
            self.assertEqual(len(report["results"]), 1)
            self.assertEqual(report["results"][0]["cold"]["n"], 2)
            self.assertEqual(report["results"][0]["warm"]["n"], 3)

            # Verify exact qlmanage invocation counts: cold = 1 warmup + 2 measured = 3 (-r + -r cache) resets + 3 renders;
            # warm = 0 warmup + 3 measured = 3 renders.
            logged = [json.loads(line) for line in calls_log.read_text(encoding="utf-8").splitlines() if line]
            resets_plain = [c for c in logged if c == ["-r"]]
            resets_cache = [c for c in logged if c == ["-r", "cache"]]
            renders = [c for c in logged if "-t" in c]
            self.assertEqual(len(resets_plain), 3, f"Expected 3 cold `-r` resets (1+2), got {len(resets_plain)}")
            self.assertEqual(len(resets_cache), 3, f"Expected 3 cold `-r cache` resets (1+2), got {len(resets_cache)}")
            self.assertEqual(len(renders), 6, f"Expected 6 renders (3 cold + 3 warm), got {len(renders)}")

            # Reject missing / flag-like / duplicate values for new cold flags with exit 2.
            for bad_args in (
                ["--cold-warmup"],
                ["--cold-iterations"],
                ["--cold-warmup", "--iterations", "2"],
                ["--cold-iterations", "--warmup", "0"],
                ["--cold-iterations", "1", "--cold-iterations", "2"],
            ):
                r_bad = subprocess.run(
                    ["bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), *bad_args],
                    env=ql_env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(r_bad.returncode, 2, f"Expected exit 2 for {bad_args}: {r_bad.stderr}")

            # Part B: run-all.sh forwards WARMUP, ITERATIONS, and COLD_RUNS to ql-bench.sh!
            ql_args_log = root / "ql-forwarded.json"
            fake_bench_root = root / "bench-root"
            (fake_bench_root / "ql-bench").mkdir(parents=True)
            fake_ql_script = fake_bench_root / "ql-bench" / "ql-bench.sh"
            # run_ql_bench invokes `bash "$SCRIPT_DIR/ql-bench/ql-bench.sh" ...`, so provide a bash stub:
            fake_ql_script.write_text(
                "#!/usr/bin/env bash\n"
                f'python3 -c \'import json, sys; open(sys.argv[1], "w", encoding="utf-8").write(json.dumps(sys.argv[2:]))\' "{ql_args_log}" "$@"\n',
                encoding="utf-8",
            )

            run_all_src = (ROOT / "benchmark/run-all.sh").read_text(encoding="utf-8")
            harness = root / "run-all-ql-only.sh"
            trimmed = run_all_src.replace(
                "build_renderer\nrun_js_bench\nrun_swift_bench\nrun_ql_bench\nprint_summary",
                "run_ql_bench",
            ).replace(
                'SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"',
                f'SCRIPT_DIR="{fake_bench_root}"',
            )
            harness.write_text(trimmed, encoding="utf-8")

            fwd_env = dict(env)
            fwd_env["WARMUP"] = "0"
            fwd_env["ITERATIONS"] = "5"
            fwd_env["COLD_RUNS"] = "2"
            res_fwd = subprocess.run(["bash", str(harness)], env=fwd_env, capture_output=True, text=True, timeout=15)
            self.assertEqual(res_fwd.returncode, 0, res_fwd.stderr)
            self.assertEqual(
                json.loads(ql_args_log.read_text(encoding="utf-8")),
                ["--warmup", "0", "--iterations", "5", "--cold-warmup", "0", "--cold-iterations", "2"],
            )

    # MARK: - F-04 (P2): release-manifest.py write rejects symlinked fallback DMG & other artifacts

    def test_f04_release_manifest_write_rejects_symlinked_fallback_dmg_and_artifacts(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r53-f04-") as td:
            tmp = Path(td)
            env = _clean_env(tmp)
            repo = tmp / "repo"
            repo.mkdir()
            external_dmg = tmp / "external.dmg"
            external_dmg.write_bytes(b"EXTERNAL-DMG-CONTENT")

            _git(repo, env, "init", "-q")
            _git(repo, env, "config", "user.email", "test@example.com")
            _git(repo, env, "config", "user.name", "Test User")

            version = "1.77.200"
            (repo / ".version").write_text(f"{version}\n", encoding="utf-8")
            (repo / "CHANGELOG.md").write_text(f"## [{version}]\n- Test entry\n", encoding="utf-8")
            (repo / "macports").mkdir()
            tarball_bytes = b"TARBALL-BYTES-FOR-R53-F04"
            tarball_sha = hashlib.sha256(tarball_bytes).hexdigest()
            rmd_res = subprocess.run(
                ["openssl", "dgst", "-rmd160"],
                input=tarball_bytes,
                capture_output=True,
                check=True,
            )
            tarball_rmd = rmd_res.stdout.decode("utf-8").strip().split()[-1]
            portfile_text = (
                f"PortSystem          1.0\n"
                f"github.setup        xykong flux-markdown {version} v\n"
                f"checksums           rmd160  {tarball_rmd} \\\n"
                f"                    sha256  {tarball_sha} \\\n"
                f"                    size    {len(tarball_bytes)}\n"
            )
            (repo / "macports/Portfile").write_text(portfile_text, encoding="utf-8")
            (repo / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/release-manifest.py", repo / "scripts/release-manifest.py")

            _git(repo, env, "add", ".")
            _git(repo, env, "commit", "-q", "-m", "chore: initial release fixture")
            commit = _git(repo, env, "rev-parse", "HEAD")
            _git(repo, env, "tag", "-a", f"v{version}", "-m", f"Release v{version}")
            tag_oid = _git(repo, env, "rev-parse", f"refs/tags/v{version}")

            art_dir = repo / "build" / "artifacts"
            ver_dir = art_dir / f"v{version}"
            ver_dir.mkdir(parents=True)
            (art_dir / f"FluxMarkdown-{version}-macports-source.tar.gz").write_bytes(tarball_bytes)
            notes_bytes = b"## Release Notes\n- Verified\n"
            (repo / "release_notes_tmp.md").write_bytes(notes_bytes)
            notes_sha = hashlib.sha256(notes_bytes).hexdigest()
            ver_notes = art_dir / f"release-notes-v{version}.md"
            ver_notes.write_bytes(notes_bytes)
            prep_payload = {
                "version": version,
                "tag": f"v{version}",
                "tag_oid": tag_oid,
                "commit": commit,
                "notes_sha256": notes_sha,
                "notes_path": str(ver_notes.relative_to(repo)),
                "changelog_sha256": hashlib.sha256((repo / "CHANGELOG.md").read_bytes()).hexdigest(),
            }
            (art_dir / f"prep-v{version}.json").write_text(json.dumps(prep_payload, indent=2), encoding="utf-8")

            # Case 1: Versioned fallback DMG is a symlink -> MUST fail before writing any manifest!
            ver_dmg = ver_dir / "FluxMarkdown.dmg"
            ver_dmg.symlink_to(external_dmg)
            # Also plant a regular shared DMG to prove a symlinked versioned DMG does NOT silently fall back.
            shared_dmg = art_dir / "FluxMarkdown.dmg"
            shared_dmg.write_bytes(b"REGULAR-SHARED-DMG")

            res_ver_sym = subprocess.run(
                [sys.executable, str(repo / "scripts/release-manifest.py"), "write"],
                cwd=str(repo),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res_ver_sym.returncode, 0, "Symlinked versioned DMG must be rejected")
            self.assertIn("symlink", res_ver_sym.stderr.lower())
            self.assertFalse((art_dir / f"release-manifest-v{version}.json").exists())
            self.assertFalse((art_dir / "release-manifest.json").exists())

            # Case 2: Shared fallback DMG is a symlink (no versioned DMG) -> MUST fail!
            ver_dmg.unlink()
            shared_dmg.unlink()
            shared_dmg.symlink_to(external_dmg)
            res_shared_sym = subprocess.run(
                [sys.executable, str(repo / "scripts/release-manifest.py"), "write"],
                cwd=str(repo),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertNotEqual(res_shared_sym.returncode, 0, "Symlinked shared DMG must be rejected")
            self.assertIn("symlink", res_shared_sym.stderr.lower())
            self.assertFalse((art_dir / f"release-manifest-v{version}.json").exists())

            # Case 3: Regular non-symlink versioned DMG succeeds cleanly AND verifies!
            shared_dmg.unlink()
            ver_dmg.write_bytes(b"VALID-REGULAR-DMG")
            res_ok = subprocess.run(
                [sys.executable, str(repo / "scripts/release-manifest.py"), "write"],
                cwd=str(repo),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            res_verify = subprocess.run(
                [sys.executable, str(repo / "scripts/release-manifest.py"), "verify"],
                cwd=str(repo),
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res_verify.returncode, 0, res_verify.stderr)

    # MARK: - F-05 (P3): benchmark/js-bench/bench.mjs strict CLI allowlist with exit 2

    def test_f05_js_bench_rejects_unknown_missing_and_duplicate_cli_options_with_exit_2(self) -> None:
        bench_mjs = (ROOT / "benchmark/js-bench/bench.mjs").resolve()
        with tempfile.TemporaryDirectory(prefix="flux-r53-f05-") as td:
            env = _clean_env(Path(td))
            bad_invocations = [
                (["--iteratons", "2"], "Unknown"),
                (["--unknown-flag=1"], "Unknown"),
                (["positional-junk"], "Unknown"),
                (["--iterations"], "Missing value"),
                (["--warmup"], "Missing value"),
                (["--cold-warmup"], "Missing value"),
                (["--cold-iterations"], "Missing value"),
                (["--iterations", "--warmup", "1"], "Invalid --iterations"),
                (["--iterations=2", "--iterations", "5"], "Duplicate option"),
                (["--warmup", "1", "--warmup", "2"], "Duplicate option"),
                (["--cold-iterations", "1", "--cold-iterations=3"], "Duplicate option"),
                (["--iterations", "0"], "Invalid --iterations"),
            ]
            for argv, expected_msg in bad_invocations:
                res = subprocess.run(
                    ["node", str(bench_mjs), *argv],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
                self.assertEqual(
                    res.returncode,
                    2,
                    f"Expected exit 2 for {argv!r}, got {res.returncode}; stderr={res.stderr!r}",
                )
                self.assertIn(expected_msg, res.stderr, f"Unexpected stderr for {argv!r}: {res.stderr!r}")

            # Verify valid options parse cleanly via exported parseCliArgs without launching Playwright.
            js_check = (
                f"import assert from 'node:assert/strict';\n"
                f"import {{ parseCliArgs }} from {json.dumps(bench_mjs.as_uri())};\n"
                "const m = parseCliArgs(['--warmup', '0', '--iterations=4', '--cold-warmup', '1', '--cold-iterations=2', '--fixture', '01-tiny']);\n"
                "assert.equal(m.get('--warmup'), '0');\n"
                "assert.equal(m.get('--iterations'), '4');\n"
                "assert.equal(m.get('--cold-warmup'), '1');\n"
                "assert.equal(m.get('--cold-iterations'), '2');\n"
                "assert.equal(m.get('--fixture'), '01-tiny');\n"
            )
            res_ok = subprocess.run(
                ["node", "--input-type=module", "-e", js_check],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)


if __name__ == "__main__":
    unittest.main()
