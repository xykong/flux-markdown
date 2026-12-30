#!/usr/bin/env python3
"""Parallel, hermetic runner for FluxMarkdown Python engineering script test suites.

Requires unified Python 3.14 (provisioned via uv / scripts/lib/python.sh).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TESTS_DIR = ROOT / "scripts" / "tests"


def discover_suites(suite_filter: str | None) -> list[Path]:
    all_suites = sorted(TESTS_DIR.glob("*.test.py"))
    if not suite_filter:
        return all_suites
    matched = [p for p in all_suites if suite_filter in p.name or suite_filter in p.as_posix()]
    if not matched:
        raise SystemExit(f"error: no Python test suite matched filter {suite_filter!r}")
    return matched


def run_one(suite: Path, py_exe: str) -> tuple[str, int, float, str]:
    rel = suite.relative_to(ROOT).as_posix()
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="flux-pytest-") as tmp:
        tmp_path = Path(tmp)
        fake_home = tmp_path / "home"
        fake_tmp = tmp_path / "tmp"
        fake_home.mkdir()
        fake_tmp.mkdir()

        env = os.environ.copy()
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["HOME"] = str(fake_home)
        env["TMPDIR"] = str(fake_tmp)
        # Keep release-publication strict PATH check aligned with CI while using absolute Python 3.14.
        if rel == "scripts/tests/release-publication.test.py":
            env["PATH"] = f"/usr/bin:/bin:{env.get('PATH', '')}"

        proc = subprocess.run(
            [py_exe, "-B", str(suite)],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
        )
    elapsed = time.monotonic() - t0
    output = ""
    if proc.returncode != 0:
        output = (proc.stdout + "\n" + proc.stderr).strip()
    return rel, proc.returncode, elapsed, output


def main() -> int:
    if sys.version_info[:2] != (3, 14):
        print(
            f"error: FluxMarkdown requires unified Python 3.14 (got {sys.version_info.major}.{sys.version_info.minor} at {sys.executable})",
            file=sys.stderr,
        )
        return 2

    parser = argparse.ArgumentParser(description="Run FluxMarkdown Python script test suites.")
    parser.add_argument("--suite", default="", help="Optional substring filter for suite filename")
    parser.add_argument(
        "--workers",
        type=int,
        default=min(6, max(1, os.cpu_count() or 4)),
        help="Parallel worker count (default: min(6, cpu_count))",
    )
    args = parser.parse_args()

    suites = discover_suites(args.suite.strip() or None)
    py_exe = os.path.realpath(sys.executable)
    workers = max(1, min(args.workers, len(suites)))
    t_start = time.monotonic()

    print(f"Running {len(suites)} Python suite(s) with Python 3.14 ({py_exe}), workers={workers}...")
    results: list[tuple[str, int, float, str]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [pool.submit(run_one, s, py_exe) for s in suites]
        for fut in concurrent.futures.as_completed(futs):
            rel, rc, elapsed, out = fut.result()
            results.append((rel, rc, elapsed, out))
            status = "PASS" if rc == 0 else f"FAIL({rc})"
            print(f"  [{status}] {rel} ({elapsed:.1f}s)", flush=True)

    wall = time.monotonic() - t_start
    failed = [r for r in results if r[1] != 0]
    slowest = sorted(results, key=lambda r: -r[2])[:8]

    print(f"\nCompleted {len(results)} suite(s) in {wall:.1f}s wall ({len(failed)} failed).")
    if len(results) > 1:
        print("Slowest suites:")
        for rel, _, elapsed, _ in slowest:
            print(f"  {elapsed:6.1f}s  {rel}")

    if failed:
        print("\nFailures:", file=sys.stderr)
        for rel, rc, _, out in failed:
            print(f"=== {rel} (exit {rc}) ===\n{out[-3000:]}\n", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
