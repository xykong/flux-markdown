#!/usr/bin/env python3
"""Lightweight architectural guardrails for FluxMarkdown (maintainer policy 2026-12-30).

Enforces:
  1. No new chronological RoundN / codex-rN / roundN test files beyond the frozen ceiling.
  2. No bare /usr/bin/python3 invocations in build/CI entrypoints (Makefile, project.yml, workflows).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Frozen upper bounds at 2026-12-30 (monotonically decrease as legacy RoundN suites are retired).
MAX_LEGACY_SWIFT_ROUND_FILES = 123
MAX_LEGACY_TS_ROUND_FILES = 64
MAX_LEGACY_PY_ROUND_FILES = 58


def main() -> int:
    errors: list[str] = []

    swift_round = sorted(ROOT.glob("Tests/MarkdownTests/Round*.swift"))
    ts_round = sorted(ROOT.glob("web-renderer/test/codex-r*.test.ts"))
    py_round = sorted(ROOT.glob("scripts/tests/round*.test.py"))

    if len(swift_round) > MAX_LEGACY_SWIFT_ROUND_FILES:
        errors.append(
            f"New RoundN Swift test file(s) added ({len(swift_round)} > frozen ceiling {MAX_LEGACY_SWIFT_ROUND_FILES}); "
            "place new tests in a domain test file instead."
        )
    if len(ts_round) > MAX_LEGACY_TS_ROUND_FILES:
        errors.append(
            f"New codex-rN TS test file(s) added ({len(ts_round)} > frozen ceiling {MAX_LEGACY_TS_ROUND_FILES}); "
            "place new tests in a domain test file instead."
        )
    if len(py_round) > MAX_LEGACY_PY_ROUND_FILES:
        errors.append(
            f"New roundN Python test file(s) added ({len(py_round)} > frozen ceiling {MAX_LEGACY_PY_ROUND_FILES}); "
            "place new tests in a domain test file instead."
        )

    for rel in ("Makefile", "project.yml", ".github/workflows/ci.yml", ".github/workflows/release-build.yml"):
        p = ROOT / rel
        if not p.is_file():
            continue
        text = p.read_text(encoding="utf-8")
        if "/usr/bin/python3" in text:
            errors.append(f"{rel} references /usr/bin/python3 (unified uv Python 3.14 policy)")
        if rel in (".github/workflows/ci.yml", ".github/workflows/release-build.yml"):
            if re.search(r"\bapple-python3\b|\bpython@3\.13\b", text):
                errors.append(f"{rel} references deprecated Python matrix/version")

    print(
        f"Architecture guardrails: RoundN counts Swift={len(swift_round)}/{MAX_LEGACY_SWIFT_ROUND_FILES}, "
        f"TS={len(ts_round)}/{MAX_LEGACY_TS_ROUND_FILES}, Py={len(py_round)}/{MAX_LEGACY_PY_ROUND_FILES}"
    )

    if errors:
        for err in errors:
            print(f"FAIL: {err}", file=sys.stderr)
        return 1
    print("PASS: All architecture guardrails satisfied.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
