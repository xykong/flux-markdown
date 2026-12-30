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
MAX_LEGACY_SWIFT_ROUND_FILES = 121
MAX_LEGACY_TS_ROUND_FILES = 64
MAX_LEGACY_PY_ROUND_FILES = 0

# Tier-1 Auxiliary Feedback subsystem LOC ceilings (maintainer policy 2026-12-30:
# never allow the Feedback subsystem to balloon into multi-10k-LOC monoliths again).
MAX_FEEDBACK_SWIFT_TOTAL_LOC = 9500
MAX_FEEDBACK_SWIFT_FILE_LOC = 800
FEEDBACK_SWIFT_GLOBS = (
    "Sources/Markdown/Feedback*.swift",
    "Sources/Shared/Error*.swift",
    "Sources/Shared/Feedback*.swift",
    "Sources/Shared/Incident*.swift",
    "Sources/Shared/RendererErrorRegistry.swift",
    "Sources/Shared/SettingsHistoryStore.swift",
    "Sources/Shared/ToolbarFeedbackNotificationRouter.swift",
)


def main() -> int:
    errors: list[str] = []

    swift_round = sorted(ROOT.glob("Tests/MarkdownTests/Round*.swift"))
    ts_round = sorted(ROOT.glob("web-renderer/test/codex-r*.test.ts"))
    py_round = sorted(ROOT.glob("scripts/tests/round*.test.py"))

    feedback_files = sorted({p for pattern in FEEDBACK_SWIFT_GLOBS for p in ROOT.glob(pattern)})
    feedback_total_loc = 0
    max_fb_file = ("", 0)
    for p in feedback_files:
        loc = len(p.read_text(encoding="utf-8").splitlines())
        feedback_total_loc += loc
        rel = str(p.relative_to(ROOT))
        if loc > max_fb_file[1]:
            max_fb_file = (rel, loc)
        if loc > MAX_FEEDBACK_SWIFT_FILE_LOC:
            errors.append(
                f"Tier-1 Feedback file {rel} has {loc} LOC (> ceiling {MAX_FEEDBACK_SWIFT_FILE_LOC}); "
                "keep Feedback files modular and lean."
            )
    if feedback_total_loc > MAX_FEEDBACK_SWIFT_TOTAL_LOC:
        errors.append(
            f"Tier-1 Feedback subsystem totals {feedback_total_loc} LOC (> ceiling {MAX_FEEDBACK_SWIFT_TOTAL_LOC}); "
            "simplify before adding more auxiliary feedback machinery."
        )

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
        f"TS={len(ts_round)}/{MAX_LEGACY_TS_ROUND_FILES}, Py={len(py_round)}/{MAX_LEGACY_PY_ROUND_FILES}; "
        f"Feedback Swift LOC={feedback_total_loc}/{MAX_FEEDBACK_SWIFT_TOTAL_LOC} (max file {max_fb_file[0]}={max_fb_file[1]}/{MAX_FEEDBACK_SWIFT_FILE_LOC})"
    )

    if errors:
        for err in errors:
            print(f"FAIL: {err}", file=sys.stderr)
        return 1
    print("PASS: All architecture guardrails satisfied.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
