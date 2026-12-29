#!/usr/bin/env python3
"""Regression tests for Round 54 build, scripts, benchmarks, and test isolation hardening."""

import errno
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402

_QL_ISO_DIR = ql_test_isolation.create_suite_ql_isolation_dir("r54-iso-")


def _clean_env(extra=None):
    env = dict(os.environ)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env = ql_test_isolation.apply_ql_test_isolation(env, _QL_ISO_DIR, overrides=extra)
    return env


def run_cmd(args, *, cwd=None, env=None, timeout=60):
    return subprocess.run(
        args,
        cwd=str(cwd or ROOT),
        env=_clean_env(env),
        text=True,
        capture_output=True,
        timeout=timeout,
    )


def _load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class Round54ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P2): Swift benchmark budgets cannot be overridden by ambient BENCH_*
    # ------------------------------------------------------------------
    def test_r54_f01_run_all_clears_ambient_bench_env_and_swift_prefers_canonical_keys(self):
        run_all_src = (ROOT / "benchmark" / "run-all.sh").read_text(encoding="utf-8")
        self.assertIn("-u BENCH_WARMUP", run_all_src)
        self.assertIn("-u BENCH_ITERATIONS", run_all_src)
        self.assertIn("-u BENCH_COLD_RUNS", run_all_src)

        # Extract run_swift_bench() and execute with stubbed make + xcodebuild while
        # exporting ambient BENCH_* overrides to verify xcodebuild receives ONLY the
        # canonical TEST_RUNNER_BENCH_* values with legacy BENCH_* unset!
        start_idx = run_all_src.index("run_swift_bench() {")
        end_idx = run_all_src.index("\nrun_ql_bench() {")
        fn_src = run_all_src[start_idx:end_idx]

        with tempfile.TemporaryDirectory(prefix="r54-f01-") as td:
            root = Path(td)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            captured_env = root / "xcodebuild-env.json"

            fake_make = fake_bin / "make"
            fake_make.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(fake_make, 0o755)

            fake_xb = fake_bin / "xcodebuild"
            fake_xb.write_text(
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                f"with open({json.dumps(str(captured_env))}, 'w', encoding='utf-8') as f:\n"
                "    json.dump({k: os.environ.get(k) for k in [\n"
                "        'BENCH_WARMUP', 'BENCH_ITERATIONS', 'BENCH_COLD_RUNS',\n"
                "        'TEST_RUNNER_BENCH_WARMUP', 'TEST_RUNNER_BENCH_ITERATIONS', 'TEST_RUNNER_BENCH_COLD_RUNS',\n"
                "    ]}, f)\n",
                encoding="utf-8",
            )
            os.chmod(fake_xb, 0o755)

            driver = root / "driver.sh"
            driver.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                f"SCRIPT_DIR={json.dumps(str(ROOT / 'benchmark'))}\n"
                "WARMUP=1\nITERATIONS=2\nCOLD_RUNS=3\n"
                + fn_src
                + "\nrun_swift_bench\n",
                encoding="utf-8",
            )
            r = run_cmd(
                ["bash", str(driver)],
                env={
                    "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                    "BENCH_WARMUP": "99",
                    "BENCH_ITERATIONS": "77",
                    "BENCH_COLD_RUNS": "88",
                },
            )
            self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
            got = json.loads(captured_env.read_text(encoding="utf-8"))
            self.assertIsNone(got["BENCH_WARMUP"])
            self.assertIsNone(got["BENCH_ITERATIONS"])
            self.assertIsNone(got["BENCH_COLD_RUNS"])
            self.assertEqual(got["TEST_RUNNER_BENCH_WARMUP"], "1")
            self.assertEqual(got["TEST_RUNNER_BENCH_ITERATIONS"], "2")
            self.assertEqual(got["TEST_RUNNER_BENCH_COLD_RUNS"], "3")

        swift_bench_src = (ROOT / "benchmark" / "swift-bench" / "RenderBenchmarkTests.swift").read_text(encoding="utf-8")
        self.assertIn("static func configuredRunCounts(env: [String: String] = ProcessInfo.processInfo.environment) throws", swift_bench_src)
        self.assertIn('canonicalKey: "TEST_RUNNER_BENCH_ITERATIONS", legacyKey: "BENCH_ITERATIONS"', swift_bench_src)

    # ------------------------------------------------------------------
    # F-02 (P2): Release state writers fsync parent directories and fail closed
    # ------------------------------------------------------------------
    def test_r54_f02_release_state_writers_fsync_parent_dirs_and_fail_closed(self):
        rm_mod = _load_module(ROOT / "scripts" / "release-manifest.py", "r54_release_manifest")
        real_fsync = os.fsync

        with tempfile.TemporaryDirectory(prefix="r54-f02-rm-") as td:
            root = Path(td)
            target = root / "state.json"
            synced_kinds = []

            def spy_fsync(fd):
                mode = os.fstat(fd).st_mode
                synced_kinds.append("dir" if stat.S_ISDIR(mode) else "file")
                return real_fsync(fd)

            os.fsync = spy_fsync
            try:
                rm_mod._atomic_write_text(target, '{"ok":true}\n')
            finally:
                os.fsync = real_fsync

            self.assertEqual(synced_kinds, ["file", "dir"], "release-manifest _atomic_write_text must fsync file AND parent dir")

            def fail_dir_fsync(fd):
                if stat.S_ISDIR(os.fstat(fd).st_mode):
                    raise OSError(errno.EIO, "simulated dir fsync failure")
                return real_fsync(fd)

            os.fsync = fail_dir_fsync
            try:
                with self.assertRaises(OSError):
                    rm_mod._atomic_write_text(root / "fail.json", '{"fail":true}\n')
            finally:
                os.fsync = real_fsync

        # Verify release-manifest.py syncs parent dir on archive link, versioned link, and latest replace!
        rm_src = (ROOT / "scripts" / "release-manifest.py").read_text(encoding="utf-8")
        self.assertGreaterEqual(rm_src.count("_fsync_dir("), 4)

        # Verify publish-release.sh atomic_write_status syncs src file & parent dir via IO::Handle::sync (never POSIX::fsync)
        pub_src = (ROOT / "scripts" / "publish-release.sh").read_text(encoding="utf-8")
        self.assertNotIn("POSIX::fsync", pub_src)
        s_idx = pub_src.index("atomic_write_status()")
        e_idx = pub_src.index("\nload_existing_checkpoint()")
        status_fn = pub_src[s_idx:e_idx]
        self.assertIn("$sfh->sync", status_fn)
        self.assertIn("$dfh->sync", status_fn)

        with tempfile.TemporaryDirectory(prefix="r54-f02-pub-") as td:
            root = Path(td)
            out_status = root / "publication-status.txt"
            drv = root / "status-driver.sh"
            drv.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\n"
                + status_fn
                + f"\natomic_write_status {json.dumps(str(out_status))} 'github=complete sparkle=complete homebrew=pending (v1.2.3)'\n",
                encoding="utf-8",
            )
            r = run_cmd(["bash", str(drv)])
            self.assertEqual(r.returncode, 0, msg=r.stdout + "\n" + r.stderr)
            self.assertEqual(
                out_status.read_text(encoding="utf-8"),
                "github=complete sparkle=complete homebrew=pending (v1.2.3)\n",
            )

        # Verify publish-release.sh PY_FINALIZE_HB, PY_CP_SAVE, and PY_COMMIT_APPCAST all sync parent dir
        self.assertIn("_fsync_dir(art_dir)", pub_src)
        self.assertIn("os.fsync(_dfd)", pub_src)
        self.assertIn("_fsync_dir(ac_marker.parent)", pub_src)
        self.assertIn("os.fsync(_dfd_ac)", pub_src)

        # Verify build-release-remotely.sh atomic_write_json and _durable_unlink sync parent dir & fail closed
        brr_src = (ROOT / "scripts" / "build-release-remotely.sh").read_text(encoding="utf-8")
        self.assertIn("def _fsync_dir(", brr_src)
        self.assertIn("def _durable_unlink(", brr_src)
        self.assertIn("_fsync_dir(rt.parent)", brr_src)
        self.assertIn("_fsync_dir_clear(state_path.parent)", brr_src)

        aw_start = brr_src.index("def _fsync_dir(")
        aw_end = brr_src.index("\nclass _InterruptedSignal")
        helper_code = "import json, os, tempfile\nfrom pathlib import Path\n" + brr_src[aw_start:aw_end]
        ns = {}
        exec(compile(helper_code, "build-release-remotely.sh", "exec"), ns)

        with tempfile.TemporaryDirectory(prefix="r54-f02-brr-") as td:
            root = Path(td)
            p = root / "remote-state.json"
            synced = []

            def spy_brr(fd):
                synced.append("dir" if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")
                return real_fsync(fd)

            os.fsync = spy_brr
            try:
                ns["atomic_write_json"](p, {"run_id": 1})
                ns["_durable_unlink"](p)
            finally:
                os.fsync = real_fsync

            self.assertEqual(synced, ["file", "dir", "dir"], "atomic_write_json + _durable_unlink must fsync parent dir")
            self.assertFalse(p.exists())

            os.fsync = fail_dir_fsync
            try:
                with self.assertRaises(OSError):
                    ns["atomic_write_json"](root / "fail-remote.json", {"run_id": 2})
            finally:
                os.fsync = real_fsync

    # ------------------------------------------------------------------
    # F-03 (P2): XCTest suite never mutates UserDefaults.standard or bare UserDefaults()
    # ------------------------------------------------------------------
    def test_r54_f03_xctest_suite_never_uses_standard_remove_or_bare_user_defaults(self):
        tests_dir = ROOT / "Tests" / "MarkdownTests"
        bad_remove_pat = re.compile(r"UserDefaults(?:\.standard|\(\))\.removePersistentDomain\b")
        bare_ud_pat = re.compile(r"\bUserDefaults\(\s*\)")
        violations = []
        for swift_file in sorted(tests_dir.glob("*.swift")):
            for line_no, raw_line in enumerate(swift_file.read_text(encoding="utf-8").splitlines(), 1):
                code = raw_line.split("//", 1)[0]
                if bad_remove_pat.search(code):
                    violations.append(f"{swift_file.name}:{line_no}: disallowed removePersistentDomain: {raw_line.strip()}")
                elif bare_ud_pat.search(code):
                    violations.append(f"{swift_file.name}:{line_no}: disallowed bare UserDefaults(): {raw_line.strip()}")
        self.assertEqual(violations, [], msg="XCTest UserDefaults isolation violations:\n" + "\n".join(violations))

    # ------------------------------------------------------------------
    # F-04 (P3): ql-bench.sh rejects empty, whitespace, and dash-prefixed --fixture values
    # ------------------------------------------------------------------
    def test_r54_f04_ql_bench_rejects_empty_whitespace_and_dash_fixture_filters(self):
        ql_bench = ROOT / "benchmark" / "ql-bench" / "ql-bench.sh"
        bad_invocations = [
            ["--fixture", ""],
            ["--fixture", "   "],
            ["--fixture="],
            ["--fixture=   "],
            ["--fixture", "-bad"],
            ["--fixture=-bad"],
            ["--fixture", "--warmup"],
        ]
        for argv in bad_invocations:
            r = run_cmd(["bash", str(ql_bench), *argv])
            self.assertEqual(
                r.returncode,
                2,
                msg=f"Expected exit 2 for {argv!r}, got rc={r.returncode}, stdout={r.stdout!r}, stderr={r.stderr!r}",
            )
            self.assertIn("--fixture", r.stderr, msg=f"Expected --fixture diagnostic for {argv!r}")

    # ------------------------------------------------------------------
    # F-05 (P2): All 3 benchmark report writers fsync parent dir and preserve prior latest on failure
    # ------------------------------------------------------------------
    def test_r54_f05_js_and_ql_benchmark_writers_sync_parent_dir_and_preserve_latest(self):
        # 1. JS benchmark writer (`benchmark/js-bench/bench.mjs`)
        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").as_uri()
        js_code = f"""
import assert from 'assert';
import fs from 'fs';
import os from 'os';
import path from 'path';
import {{ saveBenchmarkReportAtomic, fsyncDirectorySync }} from {json.dumps(bench_url)};

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r54-f05-js-'));
try {{
  // Real OS directory fsync succeeds cleanly
  fsyncDirectorySync(dir);

  const syncedDirs = [];
  const report1 = {{ meta: {{ timestamp: '2026-12-29T09:00:00Z' }}, results: [{{ fixture: 'a.md' }}] }};
  const r1 = saveBenchmarkReportAtomic(dir, 'js-bench', report1, {{
    fsyncDirSync: (d) => {{ syncedDirs.push(d); fsyncDirectorySync(d); }},
  }});
  assert.strictEqual(syncedDirs.length, 2, 'Must fsync resultsDir after archive hard-link AND latest rename');
  const priorLatest = fs.readFileSync(r1.latestPath, 'utf8');

  // Archive-stage dir sync failure preserves prior latest untouched!
  const report2 = {{ meta: {{ timestamp: '2026-12-29T09:01:00Z' }}, results: [{{ fixture: 'b.md' }}] }};
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', report2, {{
    fsyncDirSync: () => {{ throw Object.assign(new Error('EIO dir sync'), {{ code: 'EIO' }}); }},
  }}), /EIO/);
  assert.strictEqual(fs.readFileSync(r1.latestPath, 'utf8'), priorLatest);

  // Latest-stage dir sync failure rolls back prior latest!
  let calls = 0;
  const report3 = {{ meta: {{ timestamp: '2026-12-29T09:02:00Z' }}, results: [{{ fixture: 'c.md' }}] }};
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', report3, {{
    fsyncDirSync: (d) => {{
      calls += 1;
      if (calls === 2) throw Object.assign(new Error('EIO latest dir sync'), {{ code: 'EIO' }});
      fsyncDirectorySync(d);
    }},
  }}), /EIO/);
  assert.strictEqual(fs.readFileSync(r1.latestPath, 'utf8'), priorLatest);
}} finally {{
  fs.rmSync(dir, {{ recursive: true, force: true }});
}}
"""
        r_js = run_cmd(["node", "--input-type=module", "-e", js_code])
        self.assertEqual(r_js.returncode, 0, msg=r_js.stdout + "\n" + r_js.stderr)

        # 2. QuickLook benchmark writer (`benchmark/ql-bench/ql-bench.sh` PYEOF block)
        ql_src = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
        marker = 'python3 - "$RESULTS_DIR" "$TIMESTAMP" "$LATEST_FILE" "$BENCH_RUNS" "${fixture_row_files[@]}" <<\'PYEOF\'\n'
        start_idx = ql_src.index(marker) + len(marker)
        end_idx = ql_src.index("\nPYEOF\n", start_idx)
        writer_py = ql_src[start_idx:end_idx]

        with tempfile.TemporaryDirectory(prefix="r54-f05-ql-") as td:
            root = Path(td)
            results_dir = root / "results"
            results_dir.mkdir()
            latest_file = results_dir / "ql-bench-latest.json"
            row_file = root / "row-1.json"
            row_file.write_text(
                json.dumps({
                    "fixture": "01-simple.md",
                    "size_kb": 1,
                    "cold": {"n": 2, "median": 10.0, "p95": 12.0},
                    "warm": {"n": 2, "median": 5.0, "p95": 6.0},
                }),
                encoding="utf-8",
            )
            writer_script = root / "ql_writer.py"
            writer_script.write_text(writer_py + "\n", encoding="utf-8")

            # Run with sitecustomize wrapper counting dir fsyncs AND testing failure on call #1 & #2!
            site_dir = root / "site"
            site_dir.mkdir()
            count_file = root / "dir-sync-count.txt"
            (site_dir / "sitecustomize.py").write_text(
                "import errno, os, stat\n"
                "_real_fsync = os.fsync\n"
                "_dir_calls = 0\n"
                "def _wrapped_fsync(fd):\n"
                "    global _dir_calls\n"
                "    if stat.S_ISDIR(os.fstat(fd).st_mode):\n"
                "        _dir_calls += 1\n"
                "        with open(os.environ['R54_COUNT_FILE'], 'w', encoding='utf-8') as f:\n"
                "            f.write(str(_dir_calls))\n"
                "        fail_on = int(os.environ.get('R54_FAIL_DIR_SYNC_ON', '0'))\n"
                "        if fail_on and _dir_calls == fail_on:\n"
                "            raise OSError(errno.EIO, 'injected dir fsync failure')\n"
                "    return _real_fsync(fd)\n"
                "os.fsync = _wrapped_fsync\n",
                encoding="utf-8",
            )

            base_env = {
                "PYTHONPATH": str(site_dir),
                "R54_COUNT_FILE": str(count_file),
                "QL_BENCH_WARMUP_RUNS": "1",
                "QL_BENCH_COLD_WARMUP_RUNS": "1",
                "QL_BENCH_COLD_BENCH_RUNS": "2",
            }
            # Normal run: 2 dir fsyncs (archive + latest)
            r_ok = run_cmd(
                [sys.executable, "-B", str(writer_script), str(results_dir), "2026-12-29_09-00-00", str(latest_file), "2", str(row_file)],
                env={**base_env, "R54_FAIL_DIR_SYNC_ON": "0"},
            )
            self.assertEqual(r_ok.returncode, 0, msg=r_ok.stdout + "\n" + r_ok.stderr)
            self.assertEqual(count_file.read_text(encoding="utf-8"), "2")
            prior_latest_bytes = latest_file.read_bytes()

            # Mutate row payload so any unintended overwrite is detectable
            row_file.write_text(
                json.dumps({
                    "fixture": "02-changed.md",
                    "size_kb": 2,
                    "cold": {"n": 2, "median": 20.0, "p95": 22.0},
                    "warm": {"n": 2, "median": 9.0, "p95": 11.0},
                }),
                encoding="utf-8",
            )

            # Fail on call #1 (archive dir sync) -> non-zero & prior latest untouched!
            r_fail1 = run_cmd(
                [sys.executable, "-B", str(writer_script), str(results_dir), "2026-12-29_09-01-00", str(latest_file), "2", str(row_file)],
                env={**base_env, "R54_FAIL_DIR_SYNC_ON": "1"},
            )
            self.assertNotEqual(r_fail1.returncode, 0)
            self.assertEqual(latest_file.read_bytes(), prior_latest_bytes)

            # Fail on call #2 (latest dir sync) -> non-zero & prior latest restored!
            r_fail2 = run_cmd(
                [sys.executable, "-B", str(writer_script), str(results_dir), "2026-12-29_09-02-00", str(latest_file), "2", str(row_file)],
                env={**base_env, "R54_FAIL_DIR_SYNC_ON": "2"},
            )
            self.assertNotEqual(r_fail2.returncode, 0)
            self.assertEqual(latest_file.read_bytes(), prior_latest_bytes)

        # 3. Swift benchmark writer static check (runtime tested in RenderBenchmarkHarnessTests.testR54F05_*)
        swift_bench_src = (ROOT / "benchmark" / "swift-bench" / "RenderBenchmarkTests.swift").read_text(encoding="utf-8")
        self.assertGreaterEqual(swift_bench_src.count("try fsyncResultsDir()"), 2)


if __name__ == "__main__":
    unittest.main()
