#!/usr/bin/env python3
"""Round 58 regression tests for build, scripts, benchmark, and test-harness hardening."""
from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Round58ScriptsHardeningTests(unittest.TestCase):
    # F-01 (P2): test-update-locally.sh DER public-key validation must survive python3 -O / PYTHONOPTIMIZE=1
    def test_f01_test_update_locally_rejects_malformed_der_under_python_optimize(self):
        src = (ROOT / "scripts" / "test-update-locally.sh").read_text(encoding="utf-8")
        self.assertEqual(subprocess.run(["bash", "-n", str(ROOT / "scripts" / "test-update-locally.sh")], capture_output=True).returncode, 0)
        m = re.search(r"EPHEMERAL_PUBKEY=\$\(python3 - \"\$KEY_PUB_DER\" <<'PY'\n(.*?)\nPY\n\)", src, re.S)
        self.assertIsNotNone(m, "Could not locate EPHEMERAL_PUBKEY embedded Python block")
        py_block = m.group(1)
        self.assertNotIn("assert ", py_block, "DER validation must not rely on assert")

        with tempfile.TemporaryDirectory(prefix="flux-r58-der-") as td:
            bad_der = Path(td) / "bad.pub.der"
            bad_der.write_bytes(b"short-invalid-der")
            env = dict(os.environ)
            env["PYTHONOPTIMIZE"] = "1"
            r = subprocess.run(
                [sys.executable, "-B", "-O", "-c", py_block, str(bad_der)],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r.returncode, 0, f"Malformed DER must fail under -O/PYTHONOPTIMIZE=1: stdout={r.stdout!r}")
            self.assertIn("Invalid Ed25519", r.stderr)

            # Valid 44-byte Ed25519 SPKI DER succeeds cleanly under -O
            good_der = Path(td) / "good.pub.der"
            prefix = bytes.fromhex("302a300506032b6570032100")
            good_der.write_bytes(prefix + bytes(range(32)))
            r_ok = subprocess.run(
                [sys.executable, "-B", "-O", "-c", py_block, str(good_der)],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertTrue(r_ok.stdout.strip())

    # F-02 (P2): prepare-acceptance-app.sh fsyncs staged tree and parent directory before reporting success
    def test_f02_prepare_acceptance_app_fsyncs_parent_dir_and_fails_on_sync_error(self):
        prep_path = ROOT / "scripts" / "prepare-acceptance-app.sh"
        self.assertEqual(subprocess.run(["bash", "-n", str(prep_path)], capture_output=True).returncode, 0)
        src = prep_path.read_text(encoding="utf-8")
        self.assertIn("PY_FSYNC_STAGE", src)
        self.assertIn("PY_FSYNC_PARENT", src)
        self.assertIn("O_DIRECTORY", src)
        # Ensure parent fsync runs AFTER JXA_PLACE and BEFORE printf '%s\n' "$display"
        idx_place = src.index("JXA_PLACE")
        idx_parent = src.index("PY_FSYNC_PARENT")
        idx_print = src.index('printf \'%s\\n\' "$display"')
        self.assertLess(idx_place, idx_parent)
        self.assertLess(idx_parent, idx_print)

        # Exercise the embedded PY_FSYNC_PARENT block under injected OSError
        m = re.search(r"if ! python3 - \"\$output_parent\" <<'PY_FSYNC_PARENT'\n(.*?)\nPY_FSYNC_PARENT", src, re.S)
        self.assertIsNotNone(m)
        parent_block = m.group(1)
        with tempfile.TemporaryDirectory(prefix="flux-r58-prep-") as td:
            r_ok = subprocess.run([sys.executable, "-B", "-c", parent_block, td], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            env_fail = dict(os.environ, FLUX_TEST_FAIL_ACCEPTANCE_PARENT_FSYNC="1")
            r_fail = subprocess.run([sys.executable, "-B", "-c", parent_block, td], env=env_fail, capture_output=True, text=True)
            self.assertNotEqual(r_fail.returncode, 0)

    # F-03 (P2): test-vendor-installer.py launches signal tests in new sessions and reaps entire process group
    def test_f03_vendor_installer_harness_terminates_entire_process_group_including_descendants(self):
        tvi_path = ROOT / "Tests" / "scripts" / "test-vendor-installer.py"
        tvi_src = tvi_path.read_text(encoding="utf-8")
        # Both signal-boundary Popen sites use start_new_session=True and _terminate_process_group
        self.assertGreaterEqual(tvi_src.count("self._terminate_process_group(proc)"), 2)
        self.assertGreaterEqual(tvi_src.count("start_new_session=True"), 3)

        mod = _load_module("tvi_r58", tvi_path)
        inst = mod.InstallerTests("test_signals_at_all_three_boundaries_restores_previous_app_for_both_installers")
        # R59 B-F18: Register `inst.doCleanups` BEFORE `inst.setUp()` so all environment overrides
        # (`_restore_ql_env`) and temp dirs are always restored, and guard `proc` immediately in
        # try/finally so early assertion/PID failures still reap the entire process group!
        self.addCleanup(inst.doCleanups)
        inst.setUp()
        child_pid_file = inst.base / "descendant.pid"
        # Leader spawns a SIGTERM-ignoring descendant in the same session, then hangs.
        shim = inst.base / "forking-shim.py"
        shim.write_text(
            "import os, pathlib, signal, subprocess, sys, time\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'])\n"
            f"pathlib.Path({str(child_pid_file)!r}).write_text(str(child.pid))\n"
            "time.sleep(30)\n",
            encoding="utf-8",
        )
        proc = subprocess.Popen(
            [sys.executable, "-B", str(shim)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        try:
            dl = time.monotonic() + 5.0
            while not child_pid_file.exists() and time.monotonic() < dl:
                time.sleep(0.02)
            self.assertTrue(child_pid_file.exists(), "Forked descendant never wrote PID")
            desc_pid = int(child_pid_file.read_text(encoding="utf-8").strip())
            # Verify descendant is alive before group teardown
            os.kill(desc_pid, 0)

            inst._terminate_process_group(proc, term_grace=0.2, kill_grace=2.0)
            self.assertIsNotNone(proc.poll())
            with self.assertRaises(ProcessLookupError):
                os.kill(desc_pid, 0)
            self.assertFalse(inst._retain_temp_dir)
        finally:
            inst._terminate_process_group(proc, term_grace=0.2, kill_grace=2.0)

    # F-04 (P2): ql-bench.sh drain receipts fsync parent directory and fail unresolved (125) on error
    def test_f04_ql_bench_drain_receipt_fsyncs_parent_dir_and_marks_unresolved_on_error(self):
        qlb_path = ROOT / "benchmark" / "ql-bench" / "ql-bench.sh"
        self.assertEqual(subprocess.run(["bash", "-n", str(qlb_path)], capture_output=True).returncode, 0)
        src = qlb_path.read_text(encoding="utf-8")
        blocks = re.findall(r"(def write_drained\(\) -> None:.*?raise SystemExit\(125\))", src, re.S)
        self.assertEqual(len(blocks), 2, f"Expected 2 hardened write_drained() definitions, found {len(blocks)}")
        for idx, block in enumerate(blocks):
            self.assertIn("O_DIRECTORY", block)
            self.assertIn("os.fsync(dfd)", block)
            with tempfile.TemporaryDirectory(prefix=f"flux-r58-drain-{idx}-") as td:
                receipt = Path(td) / "step.drained"
                marker = Path(td) / "unresolved.marker"
                harness = (
                    "import os, sys\n"
                    f"drained_receipt = {str(receipt)!r}\n"
                    f"unresolved_marker = {str(marker)!r}\n"
                    + block
                    + "\nwrite_drained()\n"
                )
                # Normal path writes drained receipt cleanly
                r_ok = subprocess.run([sys.executable, "-B", "-c", harness], capture_output=True, text=True)
                self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
                self.assertEqual(receipt.read_text(encoding="utf-8").strip(), "drained")
                self.assertFalse(marker.exists())

                # Injected directory fsync failure must remove receipt, write unresolved marker, and exit 125!
                receipt.unlink()
                env_fail = dict(os.environ, FLUX_TEST_FAIL_QL_DRAIN_DIR_FSYNC="1")
                r_fail = subprocess.run([sys.executable, "-B", "-c", harness], env=env_fail, capture_output=True, text=True)
                self.assertEqual(r_fail.returncode, 125, r_fail.stderr)
                self.assertFalse(receipt.exists(), "Un-synced drained receipt must not remain after fsync failure")
                self.assertTrue(marker.exists(), "Unresolved marker must be written on drain receipt fsync failure")

    # F-05 (P3): benchmark/compare.py fmt_delta renders neutral output when before == after (no downward arrow)
    def test_f05_benchmark_compare_fmt_delta_neutral_for_equal_values(self):
        mod = _load_module("bench_compare_r58", ROOT / "benchmark" / "compare.py")
        zero_str = mod.fmt_delta(10.0, 10.0)
        self.assertNotIn("▼", zero_str, f"Zero delta must not render downward arrow: {zero_str!r}")
        self.assertNotIn("▲", zero_str, f"Zero delta must not render upward arrow: {zero_str!r}")
        self.assertIn("0.0%", zero_str)
        self.assertTrue(mod.fmt_delta(10.0, 12.0).startswith("▲"))
        self.assertTrue(mod.fmt_delta(10.0, 8.0).startswith("▼"))
        self.assertEqual(mod.fmt_delta(None, 10.0), "N/A")
        self.assertEqual(mod.fmt_delta(0.0, 10.0), "N/A")


if __name__ == "__main__":
    unittest.main()
