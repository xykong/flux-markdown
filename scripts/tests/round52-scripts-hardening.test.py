#!/usr/bin/env python3
"""Regression tests for Round 52 scripts, benchmarks, and documentation fixes."""
from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ql_test_isolation


def _clean_env(tmp_root: Path) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("GIT_") and not k.startswith("FLUX_")
    }
    env = ql_test_isolation.apply_ql_test_isolation(env, tmp_root)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    return env


class Round52ScriptsHardeningTests(unittest.TestCase):
    # MARK: - F-01 (P2): diagnose-update.sh preserves signal-specific nonzero exit codes (130 INT, 143 TERM)

    def _run_interrupted_diagnose_update(self, sig: int) -> tuple[int, str]:
        with tempfile.TemporaryDirectory(prefix="flux-r52-f01-") as td:
            root = Path(td)
            env = _clean_env(root)
            fake_home = Path(env["HOME"])
            for rel in (
                "Library/Application Support/FluxMarkdown",
                "Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle",
                "Library/Logs/DiagnosticReports",
            ):
                (fake_home / rel).mkdir(parents=True, exist_ok=True)

            app = root / "FluxMarkdown.app"
            (app / "Contents").mkdir(parents=True)
            (app / "Contents/Info.plist").write_bytes(
                plistlib.dumps(
                    {
                        "CFBundleIdentifier": "com.xykong.Markdown",
                        "CFBundleShortVersionString": "1.60.1000",
                        "CFBundleVersion": "1000",
                    }
                )
            )

            script = (ROOT / "scripts/diagnose-update.sh").read_text(encoding="utf-8").replace("sleep 5;", "sleep 1;")
            commands = {
                "/usr/bin/log": 'while true; do echo "2026-12-28 12:00:00.000 I Autoupdate[123:1] Heartbeat"; sleep 0.1; done',
                "/bin/launchctl": 'echo "state = waiting"',
                "/usr/bin/codesign": "exit 0",
            }
            for idx, (cmd, body) in enumerate(commands.items()):
                shim = root / f"shim{idx}"
                shim.write_text("#!/bin/bash\n" + body + "\n", encoding="utf-8")
                shim.chmod(0o700)
                script = script.replace(cmd, str(shim))

            tool = root / "diagnose-update.sh"
            tool.write_text(script, encoding="utf-8")
            proc = subprocess.Popen(
                ["bash", str(tool), "--duration", "6", "--app", str(app), "--output", str(root)],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            try:
                # Wait until session.txt exists so traps are installed and observation is active.
                deadline = time.monotonic() + 8.0
                sess_dir = None
                while time.monotonic() < deadline:
                    found = list(root.glob("flux-update-session.*"))
                    if found and (found[0] / "shareable/session.txt").exists():
                        sess_dir = found[0]
                        break
                    if proc.poll() is not None:
                        break
                    time.sleep(0.05)
                self.assertIsNotNone(sess_dir, "diagnose-update.sh did not initialize session directory")
                time.sleep(0.4)
                os.kill(proc.pid, sig)
                stdout, stderr = proc.communicate(timeout=20)
                self.assertEqual(
                    proc.returncode,
                    128 + int(sig),
                    f"Expected exit {128 + int(sig)} for signal {sig}, got {proc.returncode}; stderr={stderr.decode(errors='replace')}",
                )
                shareable = sess_dir / "shareable.zip"
                self.assertTrue(shareable.is_file(), f"shareable.zip missing after signal {sig}")
                with zipfile.ZipFile(shareable) as zf:
                    exported = "\n".join(
                        zf.read(name).decode("utf-8", errors="replace")
                        for name in zf.namelist()
                        if not name.endswith("/")
                    )
                descendants = subprocess.run(["pgrep", "-f", str(root / "shim")], capture_output=True)
                self.assertNotEqual(descendants.returncode, 0, descendants.stdout)
                return proc.returncode, exported
            finally:
                if proc.poll() is None:
                    try:
                        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                    except OSError:
                        pass
                    proc.wait(timeout=5)
                for pipe in (proc.stdout, proc.stderr):
                    if pipe is not None:
                        try:
                            pipe.close()
                        except OSError:
                            pass

    def test_f01_diagnose_update_preserves_int_130_and_term_143_with_interrupted_evidence(self):
        rc_int, out_int = self._run_interrupted_diagnose_update(signal.SIGINT)
        self.assertEqual(rc_int, 130)
        self.assertIn("stop=interrupted", out_int)

        rc_term, out_term = self._run_interrupted_diagnose_update(signal.SIGTERM)
        self.assertEqual(rc_term, 143)
        self.assertIn("stop=interrupted", out_term)

    # MARK: - F-02 (P2): benchmark/run-all.sh forwards WARMUP & COLD_RUNS to JS bench.mjs

    def test_f02_run_all_forwards_cold_warmup_and_cold_iterations_to_js_bench(self):
        with tempfile.TemporaryDirectory(prefix="flux-r52-f02-") as td:
            root = Path(td)
            env = _clean_env(root)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            args_log = root / "node-args.json"

            # Shim npm (no-op) and node (record forwarded argv to JSON).
            npm_shim = fake_bin / "npm"
            npm_shim.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            npm_shim.chmod(0o755)

            node_shim = fake_bin / "node"
            node_shim.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                f"open({str(args_log)!r}, 'w', encoding='utf-8').write(json.dumps(sys.argv[1:]))\n",
                encoding="utf-8",
            )
            node_shim.chmod(0o755)

            env["PATH"] = f"{fake_bin}:{env.get('PATH', '/usr/bin:/bin')}"
            env["WARMUP"] = "1"
            env["ITERATIONS"] = "2"
            env["COLD_RUNS"] = "4"

            # Run only banner validation + run_js_bench from run-all.sh without rebuilding or invoking Xcode/QL.
            run_all_src = (ROOT / "benchmark/run-all.sh").read_text(encoding="utf-8")
            harness = root / "run-all-js-only.sh"
            trimmed = run_all_src.replace(
                "build_renderer\nrun_js_bench\nrun_swift_bench\nrun_ql_bench\nprint_summary",
                "run_js_bench",
            )
            # Point SCRIPT_DIR to the real benchmark/ directory so cd "$SCRIPT_DIR/js-bench" succeeds.
            trimmed = trimmed.replace(
                'SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"',
                f'SCRIPT_DIR="{ROOT / "benchmark"}"',
            )
            harness.write_text(trimmed, encoding="utf-8")

            res = subprocess.run(["bash", str(harness)], env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("Cold Runs (JS/Swift/QL): 4 / 4 / 4", res.stdout)

            forwarded = json.loads(args_log.read_text(encoding="utf-8"))
            self.assertEqual(
                forwarded,
                ["bench.mjs", "--warmup", "1", "--iterations", "2", "--cold-warmup", "1", "--cold-iterations", "4"],
            )

            # Verify bench.mjs parses those exact forwarded arguments into matching cold metadata.
            real_node = subprocess.run(["which", "node"], capture_output=True, text=True)
            if real_node.returncode == 0:
                bench_src = (ROOT / "benchmark/js-bench/bench.mjs").read_text(encoding="utf-8")
                self.assertIn("const COLD_WARMUP_RUNS = parseStrictIntArg('--cold-warmup'", bench_src)
                self.assertIn("const COLD_BENCH_RUNS = parseStrictIntArg('--cold-iterations'", bench_src)

    # MARK: - F-03 (P3): Sparkle lessons documentation references only existing repository scripts

    def test_f03_lessons_sparkle_doc_script_paths_exist(self):
        doc_path = ROOT / "docs/history/lessons/LESSONS_SPARKLE_AUTO_UPDATE.md"
        text = doc_path.read_text(encoding="utf-8")
        self.assertNotIn("verify-sparkle-signature.sh", text)
        self.assertIn("scripts/verify-ed25519.py", text)
        self.assertIn("scripts/test-update-from-old-version.sh", text)

        referenced = sorted(set(re.findall(r"(?:\./)?(scripts/[A-Za-z0-9._/-]+\.(?:sh|py|cjs|mjs))", text)))
        self.assertGreaterEqual(len(referenced), 2)
        for rel in referenced:
            self.assertTrue((ROOT / rel).is_file(), f"Documented script does not exist: {rel}")

    # MARK: - F-04 (P3): ql-bench.sh rejects missing or flag-like option values cleanly with exit 2

    def test_f04_ql_bench_missing_or_flag_option_values_exit_2_without_unbound_error(self):
        ql_bench = ROOT / "benchmark/ql-bench/ql-bench.sh"
        bad_invocations = [
            (["--iterations"], "--iterations"),
            (["--warmup"], "--warmup"),
            (["--fixture"], "--fixture"),
            (["--warmup", "1", "--iterations"], "--iterations"),
            (["--iterations", "2", "--warmup"], "--warmup"),
            (["--iterations", "2", "--fixture"], "--fixture"),
            (["--iterations", "--warmup", "1"], "--iterations"),
            (["--warmup", "--fixture", "01-tiny"], "--warmup"),
            (["--fixture", "--iterations", "2"], "--fixture"),
        ]
        with tempfile.TemporaryDirectory(prefix="flux-r52-f04-") as td:
            env = _clean_env(Path(td))
            for argv, expected_flag in bad_invocations:
                res = subprocess.run(
                    ["bash", str(ql_bench), *argv],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(
                    res.returncode,
                    2,
                    f"Expected exit 2 for {argv!r}, got {res.returncode}; stderr={res.stderr!r}",
                )
                self.assertNotIn("unbound variable", res.stderr.lower(), f"Unbound variable leaked for {argv!r}: {res.stderr!r}")
                self.assertIn(expected_flag, res.stderr, f"Missing option name in stderr for {argv!r}: {res.stderr!r}")


if __name__ == "__main__":
    unittest.main()
