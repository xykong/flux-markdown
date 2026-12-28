"""Shared Quick Look & native repair ledger test-environment isolation helpers (F-08).

Strips ALL inherited `FLUX_QL_USER_*` and `FLUX_QL_NATIVE_*` environment variables and
assigns disposable paths inside an isolated temporary directory before applying explicit
test overrides, preventing any installer test harness from consuming or unlinking a
caller's live or sibling repair ledger / lock files.
"""
from __future__ import annotations

import atexit
import errno
import os
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

# R45 F-02: Strip ALL inherited `FLUX_TEST_*` hook variables alongside `FLUX_QL_USER_*` and
# `FLUX_QL_NATIVE_*` before applying each test case's explicit `overrides`, so parent-inherited
# writable barrier/hook paths (such as `FLUX_TEST_ROLLBACK_DELETE_READY_FILE`) can never truncate
# or signal files outside a test fixture.
QL_ISOLATED_ENV_PREFIXES = ("FLUX_QL_USER_", "FLUX_QL_NATIVE_", "FLUX_TEST_")
# R44 F-03 & R46 F-04: Never inherit developer default-editor opt-ins or contention-signal
# output paths into isolated installer tests unless explicitly passed via `overrides`.
QL_STRIPPED_EXACT_ENV_KEYS = frozenset({
    "FLUX_SET_DEFAULT_EDITOR",
    "FLUX_LOCK_CONTENTION_FILE",
})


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
    """Return a copy of `env` with all inherited FLUX_QL_USER_*, FLUX_QL_NATIVE_*, and
    live default-editor opt-in variables stripped and replaced by disposable paths inside
    `isolated_dir`, then apply any deliberate `overrides`.

    When a test explicitly overrides `FLUX_QL_USER_LOCK_FILE` without overriding
    `FLUX_QL_USER_COMMIT_STATE_FILE` or `FLUX_QL_USER_UNRESOLVED_FILE`, derive the
    paired companion paths beside that disposable lock file (matching the installers'
    default derivation) while keeping `FLUX_QL_NATIVE_*` isolated.
    """
    iso = Path(isolated_dir)
    out = {
        k: v
        for k, v in env.items()
        if not k.startswith(QL_ISOLATED_ENV_PREFIXES) and k not in QL_STRIPPED_EXACT_ENV_KEYS
    }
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


class ScopedProcessGroup:
    """R44 F-30: Scoped subprocess manager that records every owned Popen (and optional external
    session PIDs), closes pipes, applies bounded TERM -> KILL to every process group, reaps
    leaders, and verifies descendants are gone in `finally` even on TimeoutExpired or assertion failure."""

    def __init__(self, *, term_grace: float = 0.5, kill_grace: float = 1.0) -> None:
        self.term_grace = term_grace
        self.kill_grace = kill_grace
        self._procs: list[subprocess.Popen] = []
        self._extra_pgids: list[int] = []

    def __enter__(self) -> "ScopedProcessGroup":
        return self

    def __exit__(self, _exc_type, _exc, _tb) -> None:
        self.cleanup_all()

    def popen(self, argv, **kwargs) -> subprocess.Popen:
        kwargs.setdefault("start_new_session", True)
        proc = subprocess.Popen(argv, **kwargs)
        self._procs.append(proc)
        return proc

    def track(self, proc: subprocess.Popen) -> subprocess.Popen:
        self._procs.append(proc)
        return proc

    def track_pgid(self, pgid: int) -> None:
        if isinstance(pgid, int) and pgid > 1 and pgid not in self._extra_pgids:
            self._extra_pgids.append(pgid)

    @staticmethod
    def _group_alive(pgid: int) -> bool:
        try:
            os.killpg(pgid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        except OSError as exc:
            return exc.errno != errno.ESRCH

    @staticmethod
    def _signal_group(pgid: int, sig: int) -> None:
        try:
            os.killpg(pgid, sig)
        except ProcessLookupError:
            pass
        except OSError:
            pass

    @staticmethod
    def _close_pipes(proc: subprocess.Popen) -> None:
        for stream in (getattr(proc, "stdin", None), getattr(proc, "stdout", None), getattr(proc, "stderr", None)):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass

    def _terminate_and_reap_proc(self, proc: subprocess.Popen) -> None:
        pid = getattr(proc, "pid", None)
        try:
            if proc.poll() is None:
                if isinstance(pid, int) and pid > 1:
                    self._signal_group(pid, signal.SIGTERM)
                else:
                    try:
                        proc.terminate()
                    except OSError:
                        pass
                dl = time.monotonic() + self.term_grace
                while proc.poll() is None and time.monotonic() < dl:
                    time.sleep(0.01)
                if proc.poll() is None:
                    if isinstance(pid, int) and pid > 1:
                        self._signal_group(pid, signal.SIGKILL)
                    else:
                        try:
                            proc.kill()
                        except OSError:
                            pass
                    try:
                        proc.wait(timeout=self.kill_grace)
                    except subprocess.TimeoutExpired:
                        pass
            if isinstance(pid, int) and pid > 1 and self._group_alive(pid):
                self._signal_group(pid, signal.SIGTERM)
                dl = time.monotonic() + self.term_grace
                while self._group_alive(pid) and time.monotonic() < dl:
                    time.sleep(0.01)
                if self._group_alive(pid):
                    self._signal_group(pid, signal.SIGKILL)
                    kdl = time.monotonic() + self.kill_grace
                    while self._group_alive(pid) and time.monotonic() < kdl:
                        time.sleep(0.01)
        finally:
            self._close_pipes(proc)

    def cleanup_all(self) -> None:
        for proc in reversed(self._procs):
            try:
                self._terminate_and_reap_proc(proc)
            except Exception:
                pass
        self._procs.clear()
        for pgid in reversed(self._extra_pgids):
            try:
                if self._group_alive(pgid):
                    self._signal_group(pgid, signal.SIGTERM)
                    dl = time.monotonic() + self.term_grace
                    while self._group_alive(pgid) and time.monotonic() < dl:
                        time.sleep(0.01)
                    if self._group_alive(pgid):
                        self._signal_group(pgid, signal.SIGKILL)
                        kdl = time.monotonic() + self.kill_grace
                        while self._group_alive(pgid) and time.monotonic() < kdl:
                            time.sleep(0.01)
            except Exception:
                pass
        self._extra_pgids.clear()
