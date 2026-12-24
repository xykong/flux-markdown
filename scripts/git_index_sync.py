#!/usr/bin/env python3
"""Direct Python import facade for the single-source-of-truth Git index sync helpers in
`scripts/release-repo-guard.sh` (`PY_GIT_INDEX_SYNC`)."""
from __future__ import annotations

from pathlib import Path


def _load_guard_source() -> str:
    guard_path = Path(__file__).with_name("release-repo-guard.sh")
    lines = guard_path.read_text(encoding="utf-8").splitlines()
    for idx, line in enumerate(lines):
        if "<<'PY_GIT_INDEX_SYNC'" in line:
            body: list[str] = []
            for j in range(idx + 1, len(lines)):
                if lines[j].strip() == "PY_GIT_INDEX_SYNC":
                    return "\n".join(body) + "\n"
                body.append(lines[j])
            break
    raise RuntimeError(f"Could not locate PY_GIT_INDEX_SYNC block in {guard_path}")


exec(compile(_load_guard_source(), str(Path(__file__).with_name("release-repo-guard.sh")), "exec"), globals())
