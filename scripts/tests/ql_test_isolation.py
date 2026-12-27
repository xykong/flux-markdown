"""Shared Quick Look & native repair ledger test-environment isolation helpers (F-08).

Strips ALL inherited `FLUX_QL_USER_*` and `FLUX_QL_NATIVE_*` environment variables and
assigns disposable paths inside an isolated temporary directory before applying explicit
test overrides, preventing any installer test harness from consuming or unlinking a
caller's live or sibling repair ledger / lock files.
"""
from __future__ import annotations

import atexit
import shutil
import tempfile
from pathlib import Path

QL_ISOLATED_ENV_PREFIXES = ("FLUX_QL_USER_", "FLUX_QL_NATIVE_")


def create_suite_ql_isolation_dir(prefix: str = "flux-ql-iso-") -> str:
    """Create a process-scoped temporary directory cleaned up at interpreter exit."""
    d = tempfile.mkdtemp(prefix=prefix)
    atexit.register(shutil.rmtree, d, True)
    return d


def apply_ql_test_isolation(
    env: dict[str, str],
    isolated_dir: str | Path,
    *,
    overrides: dict[str, str] | None = None,
) -> dict[str, str]:
    """Return a copy of `env` with all inherited FLUX_QL_USER_* and FLUX_QL_NATIVE_*
    variables stripped and replaced by disposable paths inside `isolated_dir`, then
    apply any deliberate `overrides`.

    When a test explicitly overrides `FLUX_QL_USER_LOCK_FILE` without overriding
    `FLUX_QL_USER_COMMIT_STATE_FILE` or `FLUX_QL_USER_UNRESOLVED_FILE`, derive the
    paired companion paths beside that disposable lock file (matching the installers'
    default derivation) while keeping `FLUX_QL_NATIVE_*` isolated.
    """
    iso = Path(isolated_dir)
    out = {k: v for k, v in env.items() if not k.startswith(QL_ISOLATED_ENV_PREFIXES)}
    out["FLUX_QL_USER_LOCK_FILE"] = str(iso / "ql-user.flock")
    out["FLUX_QL_USER_COMMIT_STATE_FILE"] = str(iso / "ql-user-commit.state")
    out["FLUX_QL_USER_UNRESOLVED_FILE"] = str(iso / "ql-user-unresolved.marker")
    out["FLUX_QL_NATIVE_GUI_LEDGER_FILE"] = str(iso / "ql-native-gui-ledger.json")
    out["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"] = str(iso / "ql-native-repair.lock")
    if overrides:
        lock_override = overrides.get("FLUX_QL_USER_LOCK_FILE")
        if lock_override:
            if "FLUX_QL_USER_COMMIT_STATE_FILE" not in overrides:
                out["FLUX_QL_USER_COMMIT_STATE_FILE"] = f"{lock_override}.ql-commit-state.json"
            if "FLUX_QL_USER_UNRESOLVED_FILE" not in overrides:
                out["FLUX_QL_USER_UNRESOLVED_FILE"] = f"{lock_override}.unresolved-owner"
        out.update(overrides)
    return out
