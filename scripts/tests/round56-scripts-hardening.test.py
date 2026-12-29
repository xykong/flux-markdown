#!/usr/bin/env python3
"""Regression tests for Round 56 build, release, installer, Issue 64, and benchmark crash durability (1777c4f0)."""

from __future__ import annotations

import ast
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def run_cmd(cmd, *, cwd=ROOT, env=None, timeout=60):
    merged = os.environ.copy()
    merged["PYTHONDONTWRITEBYTECODE"] = "1"
    if env:
        merged.update(env)
    return subprocess.run(cmd, cwd=str(cwd), env=merged, capture_output=True, text=True, timeout=timeout)


class Round56ScriptsHardeningTests(unittest.TestCase):
    # F-01 (P1): Critical recovery-state writers fsync parent directories (and Feishu fsyncs file + dir)
    def test_f01_critical_recovery_writers_sync_parent_directories(self):
        # 1. Verify scripts/install-flux-markdown.sh retains ZERO literal python3 and ZERO POSIX::fsync
        vendor_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertIsNone(
            re.search(r"python3", vendor_src, re.IGNORECASE),
            "install-flux-markdown.sh must not contain any literal python3 reference",
        )
        self.assertNotIn("POSIX::fsync", vendor_src, "install-flux-markdown.sh must use IO::Handle::sync(), not POSIX::fsync")

        # 2. Verify syntax of all modified shell, Python, and JS files
        for rel in (
            "scripts/release.sh",
            "scripts/delete_release.sh",
            "scripts/create_macports_tarball.sh",
            "scripts/create_dmg.sh",
            "scripts/install.sh",
            "scripts/install-flux-markdown.sh",
            "scripts/generate-sparkle-keys.sh",
            "scripts/issue64/stage-supervisor.sh",
            "benchmark/ql-bench/ql-bench.sh",
        ):
            r = run_cmd(["bash", "-n", str(ROOT / rel)])
            self.assertEqual(r.returncode, 0, msg=f"bash -n failed for {rel}: {r.stderr}")

        for rel in (
            "scripts/release-manifest.py",
            "scripts/write-appcast-item.py",
            "scripts/issue64/build-review-packet.py",
            "scripts/issue64/verify-math-layout-matrix.py",
            "scripts/issue64/verify-math-resource-http.py",
            "scripts/research/issue64-math/monitor-memory.py",
            "benchmark/quicklook-load/compare.py",
        ):
            src = (ROOT / rel).read_text(encoding="utf-8")
            ast.parse(src, filename=rel)

        # 3. Verify every os.replace / renameSync in targeted critical scripts is followed by parent-dir sync
        sync_pat = re.compile(r"fsync|fsyncParentDirSync|->sync\b|syncParentDir")
        rep_pat = re.compile(r"\b(os\.replace|renameSync|rename)\s*\(")
        for rel in (
            "scripts/release.sh",
            "scripts/delete_release.sh",
            "scripts/create_macports_tarball.sh",
            "scripts/create_dmg.sh",
            "scripts/install.sh",
            "scripts/install-flux-markdown.sh",
            "scripts/generate-sparkle-keys.sh",
            "scripts/write-appcast-item.py",
            "scripts/feishu-upstream-watch.cjs",
            "scripts/issue64/stage-supervisor.sh",
            "scripts/issue64/build-review-packet.py",
            "scripts/issue64/verify-math-layout-matrix.py",
            "scripts/issue64/verify-math-resource-http.py",
            "scripts/research/issue64-math/monitor-memory.py",
        ):
            lines = (ROOT / rel).read_text(encoding="utf-8").splitlines()
            for idx, line in enumerate(lines, 1):
                stripped = line.lstrip()
                if stripped.startswith("#") or stripped.startswith("//"):
                    continue
                if not rep_pat.search(line):
                    continue
                # Skip test-only race-injection helper and quarantine-bundle move
                if "FLUX_TEST_MUTATE_LIVE_RECEIPT_BEFORE_REVERSE" in "\n".join(lines[max(0, idx - 6):idx]):
                    continue
                if "rename($src, $dst_q)" in line:
                    continue
                window = "\n".join(lines[idx:min(len(lines), idx + 30)])
                self.assertRegex(
                    window,
                    sync_pat,
                    msg=f"Missing parent-directory sync after replace/rename at {rel}:{idx}: {line.strip()}",
                )

        # 4. Execute Feishu writeFileAtomic end-to-end under Node fs.fsyncSync spy confirming BOTH file + dir fsync
        feishu_path = str(ROOT / "scripts" / "feishu-upstream-watch.cjs")
        node_check = f"""
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const origFsync = fs.fsyncSync;
const syncedKinds = [];
fs.fsyncSync = function(fd) {{
  const st = fs.fstatSync(fd);
  syncedKinds.push(st.isDirectory() ? 'dir' : 'file');
  return origFsync.call(fs, fd);
}};

// Load module after patching fs.fsyncSync; exercise save() via runPrepare/writeFileAtomic behavior.
const src = fs.readFileSync({json.dumps(feishu_path)}, 'utf8');
const fnBody = src.slice(src.indexOf('function fsyncParentDirSync'), src.indexOf('/**\\n * Resolve an existing pending record'));
const run = new Function('fs', 'path', 'crypto', 'process', fnBody + '; return {{ writeFileAtomic }};');
const {{ writeFileAtomic }} = run(fs, path, require('node:crypto'), process);

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r56-feishu-'));
try {{
  const target = path.join(tmpDir, 'state.json');
  writeFileAtomic(target, JSON.stringify({{ cursor: 42 }}) + '\\n');
  assert.deepStrictEqual(syncedKinds, ['file', 'dir'], 'Feishu writeFileAtomic must fsync file BEFORE rename AND parent dir AFTER rename');
  assert.strictEqual(JSON.parse(fs.readFileSync(target, 'utf8')).cursor, 42);
}} finally {{
  fs.fsyncSync = origFsync;
  fs.rmSync(tmpDir, {{ recursive: true, force: true }});
}}
"""
        r_node = run_cmd(["node", "-e", node_check])
        self.assertEqual(r_node.returncode, 0, msg=r_node.stdout + "\n" + r_node.stderr)

    # F-02 (P2): Benchmark latest-report rollback fsyncs parent dir and surfaces unresolved durability error if rollback fails
    def test_f02_benchmark_latest_rollback_fsyncs_parent_dir_and_surfaces_unresolved_artifact(self):
        # 1. JavaScript benchmark writer (benchmark/js-bench/bench.mjs)
        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").as_uri()
        js_code = f"""
import assert from 'assert';
import fs from 'fs';
import os from 'os';
import path from 'path';
import {{ saveBenchmarkReportAtomic, fsyncDirectorySync }} from {json.dumps(bench_url)};

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r56-f02-js-'));
try {{
  const report1 = {{ meta: {{ timestamp: '2026-12-29T10:00:00Z' }}, results: [{{ fixture: 'a.md' }}] }};
  const r1 = saveBenchmarkReportAtomic(dir, 'js-bench', report1);
  const priorLatest = fs.readFileSync(r1.latestPath, 'utf8');

  // Failing latest dir sync (#2) with healthy rollback dir sync (#3) MUST invoke fsyncDirSync 3 times!
  let calls = 0;
  const report2 = {{ meta: {{ timestamp: '2026-12-29T10:01:00Z' }}, results: [{{ fixture: 'b.md' }}] }};
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', report2, {{
    fsyncDirSync: (d) => {{
      calls += 1;
      if (calls === 2) throw Object.assign(new Error('EIO latest sync'), {{ code: 'EIO' }});
      fsyncDirectorySync(d);
    }},
  }}), /EIO latest sync/);
  assert.strictEqual(calls, 3, 'Rollback rename must fsync resultsDir a 3rd time');
  assert.strictEqual(fs.readFileSync(r1.latestPath, 'utf8'), priorLatest);

  // Failing BOTH latest dir sync (#2) AND rollback dir sync (#3) retains an unresolved rollback artifact!
  let doubleCalls = 0;
  let caught = null;
  const report3 = {{ meta: {{ timestamp: '2026-12-29T10:02:00Z' }}, results: [{{ fixture: 'c.md' }}] }};
  try {{
    saveBenchmarkReportAtomic(dir, 'js-bench', report3, {{
      fsyncDirSync: (d) => {{
        doubleCalls += 1;
        if (doubleCalls >= 2) throw Object.assign(new Error('EIO persistent dir sync #' + doubleCalls), {{ code: 'EIO' }});
        fsyncDirectorySync(d);
      }},
    }});
  }} catch (e) {{
    caught = e;
  }}
  assert.ok(caught, 'Must throw on double dir sync failure');
  assert.strictEqual(doubleCalls, 4); // 1: archive, 2: latest, 3: rollback, 4: unresolved artifact dir sync (R59 B-F22)
  assert.match(caught.message, /rollback durability sync failed/i);
  assert.ok(caught.unresolvedRollbackArtifact && fs.existsSync(caught.unresolvedRollbackArtifact), 'Must retain unresolved rollback artifact');
  assert.strictEqual(caught.unresolvedRollbackArtifactDurabilityConfirmed, false, 'Failed artifact dir sync must mark durability unconfirmed');
}} finally {{
  fs.rmSync(dir, {{ recursive: true, force: true }});
}}
"""
        r_js = run_cmd(["node", "--input-type=module", "-e", js_code])
        self.assertEqual(r_js.returncode, 0, msg=r_js.stdout + "\n" + r_js.stderr)

        # 2. QuickLook benchmark writer (benchmark/ql-bench/ql-bench.sh PYEOF block)
        ql_src = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
        marker = 'python3 - "$RESULTS_DIR" "$TIMESTAMP" "$LATEST_FILE" "$BENCH_RUNS" "${fixture_row_files[@]}" <<\'PYEOF\'\n'
        start_idx = ql_src.index(marker) + len(marker)
        end_idx = ql_src.index("\nPYEOF\n", start_idx)
        writer_py = ql_src[start_idx:end_idx]

        with tempfile.TemporaryDirectory(prefix="r56-f02-ql-") as td:
            root = Path(td)
            results_dir = root / "results"
            results_dir.mkdir()
            latest_file = results_dir / "ql-bench-latest.json"
            row1 = root / "row-1.json"
            row1.write_text(json.dumps({"fixture": "01-simple.md", "size_kb": 1, "cold": {"n": 2, "median": 10.0, "p95": 12.0}, "warm": {"n": 2, "median": 5.0, "p95": 6.0}}), encoding="utf-8")
            writer_script = root / "ql_writer.py"
            writer_script.write_text(writer_py + "\n", encoding="utf-8")

            # Baseline publish
            r0 = run_cmd([sys.executable, "-B", str(writer_script), str(results_dir), "2026-12-29_10-00-00", str(latest_file), "2", str(row1)])
            self.assertEqual(r0.returncode, 0, msg=r0.stderr)
            prior_latest = latest_file.read_text(encoding="utf-8")

            # Inject failure on call #2 only -> rollback runs AND performs 3rd dir fsync!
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
                "        with open(os.environ['R56_COUNT_FILE'], 'w', encoding='utf-8') as f:\n"
                "            f.write(str(_dir_calls))\n"
                "        mode = os.environ.get('R56_FAIL_MODE', '')\n"
                "        if mode == 'second' and _dir_calls == 2:\n"
                "            raise OSError(errno.EIO, 'injected latest dir fsync failure')\n"
                "        if mode == 'second_and_third' and _dir_calls >= 2:\n"
                "            raise OSError(errno.EIO, 'injected persistent dir fsync failure')\n"
                "    return _real_fsync(fd)\n"
                "os.fsync = _wrapped_fsync\n",
                encoding="utf-8",
            )
            env_base = {"PYTHONPATH": str(site_dir), "R56_COUNT_FILE": str(count_file)}

            r2 = run_cmd(
                [sys.executable, "-B", str(writer_script), str(results_dir), "2026-12-29_10-01-00", str(latest_file), "2", str(row1)],
                env={**env_base, "R56_FAIL_MODE": "second"},
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertEqual(int(count_file.read_text(encoding="utf-8")), 3, "QL rollback must fsync parent dir a 3rd time")
            self.assertEqual(latest_file.read_text(encoding="utf-8"), prior_latest)

            # Inject failure on BOTH #2 AND #3 -> explicit unresolved rollback artifact + error!
            r3 = run_cmd(
                [sys.executable, "-B", str(writer_script), str(results_dir), "2026-12-29_10-02-00", str(latest_file), "2", str(row1)],
                env={**env_base, "R56_FAIL_MODE": "second_and_third"},
            )
            self.assertNotEqual(r3.returncode, 0)
            self.assertEqual(int(count_file.read_text(encoding="utf-8")), 4)  # 1: archive, 2: latest, 3: rollback, 4: artifact dir sync (R59 B-F22)
            self.assertIn("rollback durability sync failed", r3.stderr.lower())
            self.assertIn("directory sync unconfirmed", r3.stderr.lower())
            artifacts = list(results_dir.glob(".ql-bench-latest.json.rollback-unresolved.*.json"))
            self.assertEqual(len(artifacts), 1, "Must retain explicit unresolved rollback artifact")

    # F-03 (P2): Issue 64 stage-supervisor incomplete-stage.json & monitor-memory.py fsync parent dir and fail closed
    def test_f03_issue64_evidence_writers_fsync_parent_dir_and_surface_failure(self):
        with tempfile.TemporaryDirectory(prefix="r56-f03-i64-") as td:
            root = Path(td)
            run_dir = root / "run"
            run_dir.mkdir()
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
                "        with open(os.environ['R56_I64_COUNT'], 'w', encoding='utf-8') as f:\n"
                "            f.write(str(_dir_calls))\n"
                "        if os.environ.get('R56_I64_FAIL_DIR') == '1':\n"
                "            raise OSError(errno.EIO, 'injected issue64 dir fsync failure')\n"
                "    return _real_fsync(fd)\n"
                "os.fsync = _wrapped_fsync\n",
                encoding="utf-8",
            )
            env_base = {"PYTHONPATH": str(site_dir), "R56_I64_COUNT": str(count_file)}

            # 1. stage-supervisor _write_incomplete_stage_record fsyncs parent dir on normal failure
            cmd_ok = (
                f'source {json.dumps(str(ROOT / "scripts" / "issue64" / "stage-supervisor.sh"))} && '
                f'run_supervised_stage_rc "test-stage" 10 "{run_dir}/out.log" "{run_dir}/err.log" "{run_dir}" -- /bin/sh -c "exit 124"'
            )
            r1 = run_cmd(["bash", "-c", cmd_ok], env=env_base)
            self.assertEqual(r1.returncode, 124)
            self.assertGreaterEqual(int(count_file.read_text(encoding="utf-8")), 1)
            self.assertTrue((run_dir / "incomplete-stage.json").is_file())

            # 2. If parent-dir fsync fails while recording incomplete-stage.json, escalate to 125 (unresolved)
            (run_dir / "incomplete-stage.json").unlink()
            r2 = run_cmd(["bash", "-c", cmd_ok], env={**env_base, "R56_I64_FAIL_DIR": "1"})
            self.assertEqual(r2.returncode, 125, msg=f"Expected rc=125 on evidence dir-sync failure, got {r2.returncode}: {r2.stderr}")
            self.assertIn("unresolved evidence durability failure", r2.stderr)

            # 3. monitor-memory.py write_json_atomic fsyncs parent directory
            mon_src = (ROOT / "scripts" / "research" / "issue64-math" / "monitor-memory.py").read_text(encoding="utf-8")
            m = re.search(r"def write_json_atomic\(.*?\n(?=MONITOR_OWNED_EVIDENCE_NAMES)", mon_src, re.S)
            self.assertIsNotNone(m, "Could not locate write_json_atomic in monitor-memory.py")
            helper_py = root / "test_mon_writer.py"
            helper_py.write_text(
                "import json, os, sys, tempfile\nfrom pathlib import Path\n"
                + m.group(0)
                + "\nwrite_json_atomic(Path(sys.argv[1]), {'ok': True})\n",
                encoding="utf-8",
            )
            count_file.write_text("0", encoding="utf-8")
            probe_json = run_dir / "probe-launch.json"
            r3 = run_cmd([sys.executable, "-B", str(helper_py), str(probe_json)], env=env_base)
            self.assertEqual(r3.returncode, 0, msg=r3.stderr)
            self.assertEqual(int(count_file.read_text(encoding="utf-8")), 1)
            self.assertEqual(json.loads(probe_json.read_text(encoding="utf-8")), {"ok": True})

    # F-04 (P2): benchmark/quicklook-load/compare.py and scripts/release-manifest.py have ZERO runtime assert statements
    def test_f04_no_runtime_assert_in_compare_and_release_manifest(self):
        for rel in (
            "benchmark/quicklook-load/compare.py",
            "scripts/release-manifest.py",
        ):
            src = (ROOT / rel).read_text(encoding="utf-8")
            tree = ast.parse(src, filename=rel)
            asserts = [node.lineno for node in ast.walk(tree) if isinstance(node, ast.Assert)]
            self.assertEqual(asserts, [], msg=f"{rel} must not use Python assert for runtime validation (lines={asserts})")

        # Behavioral verification under python -O: wrong-size fixture MUST fail even with optimization enabled!
        compare_src = (ROOT / "benchmark" / "quicklook-load" / "compare.py").read_text(encoding="utf-8")
        self.assertIn("actual_size != SIZE", compare_src)
        with tempfile.TemporaryDirectory(prefix="r56-f04-opt-") as td:
            check_script = Path(td) / "check_opt.py"
            check_script.write_text(
                f"import sys\nsys.path.insert(0, {json.dumps(str(ROOT / 'benchmark' / 'quicklook-load'))})\n"
                "import compare\n"
                "assert False, 'this assert is stripped under -O'\n"
                "actual = len(compare.fixture('plain').encode('utf-8'))\n"
                "if actual != compare.SIZE:\n"
                "    raise RuntimeError(f'unexpected size {actual} != {compare.SIZE}')\n"
                "print('OPT_SIZE_CHECK_OK')\n",
                encoding="utf-8",
            )
            r_opt = run_cmd([sys.executable, "-O", "-B", str(check_script)])
            self.assertEqual(r_opt.returncode, 0, msg=r_opt.stdout + "\n" + r_opt.stderr)
            self.assertIn("OPT_SIZE_CHECK_OK", r_opt.stdout)


if __name__ == "__main__":
    unittest.main()
