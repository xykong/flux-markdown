#!/usr/bin/env python3
"""Atomic Git index synchronization helpers shared by release, Sparkle, and Homebrew scripts.

Provides:
- Checked full-buffer write (`write_all_checked`) that loops until every byte is written,
  fails on zero progress or I/O errors, verifies `os.fstat(fd).st_size == len(data)`,
  and `os.fsync`s before replacing `.git/index` (B29-06).
- Exclusive `.git/index.lock` (`O_CREAT | O_EXCL`) scratch-index comparison and installation
  (`sync_git_index_entries_atomically`) so concurrent staged edits on the same path are
  detected and preserved atomically instead of being overwritten (B29-04).
- Live index verification (`verify_live_index_reconciled`) so sync journals are retired
  only after confirming no entry remains at its stale pre-commit blob (B29-05, B29-08).
"""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Callable


def resolve_git_dir(repo_dir: str | Path) -> Path:
    repo = Path(repo_dir)
    raw = subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "--git-dir"],
        text=True,
    ).strip()
    git_dir = Path(raw)
    if not git_dir.is_absolute():
        git_dir = (repo / git_dir).resolve()
    return git_dir


def write_all_checked(fd: int, data: bytes) -> None:
    """Write every byte of `data` to `fd` in a checked loop, verify size via fstat, and fsync."""
    view = memoryview(data)
    written = 0
    total = len(data)
    while written < total:
        n = os.write(fd, view[written:])
        if n <= 0:
            raise OSError(
                f"Short or zero-progress write to Git index lock ({written}/{total} bytes written)"
            )
        written += n
    st = os.fstat(fd)
    if st.st_size != total:
        raise OSError(
            f"Git index lock size mismatch after write (fstat={st.st_size}, expected={total})"
        )
    os.fsync(fd)


def _git_out(repo_dir: str | Path, *args: str, env: dict[str, str] | None = None) -> str:
    return subprocess.check_output(
        ["git", "-C", str(repo_dir), *args],
        text=True,
        env=env,
    )


def verify_live_index_reconciled(
    repo_dir: str | Path,
    entries_map: dict[str, dict[str, str]],
    *,
    env: dict[str, str] | None = None,
) -> tuple[bool, list[str]]:
    """Return `(True, [])` iff NO tracked path in `entries_map` remains stuck at its stale
    `(orig_idx_mode, orig_idx_oid)` stage-0 entry when `new` differs from `orig`."""
    stale: list[str] = []
    for rel in sorted(entries_map.keys()):
        spec = entries_map[rel]
        orig_m = spec["orig_idx_mode"]
        orig_o = spec["orig_idx_oid"]
        new_m = spec["new_mode"]
        new_o = spec["new_oid"]
        if (orig_m, orig_o) == (new_m, new_o):
            continue
        stage_lines = [
            ln
            for ln in _git_out(repo_dir, "ls-files", "--stage", "--", rel, env=env).splitlines()
            if ln.strip()
        ]
        if len(stage_lines) == 1:
            pm = stage_lines[0].split("\t", 1)[0].split()
            if len(pm) >= 3 and pm[2] == "0" and pm[0] == orig_m and pm[1] == orig_o:
                stale.append(rel)
    return (len(stale) == 0), stale


def sync_git_index_entries_atomically(
    repo_dir: str | Path,
    entries_map: dict[str, dict[str, str]],
    *,
    lock_timeout: float = 5.0,
    allow_test_partial: bool = False,
    marker_hint: str | Path | None = None,
    on_before_write: Callable[[bytes], None] | None = None,
) -> tuple[bool, list[str]]:
    """Acquire Git's real `index.lock` exclusively (`O_CREAT | O_EXCL`), copy `.git/index`
    into a private scratch index, update ONLY entries whose live stage-0 `(mode, oid)` still
    equals the exact recorded pre-commit `(orig_idx_mode, orig_idx_oid)`, write the updated
    index completely via `write_all_checked`, and atomically `os.replace` `index.lock` over
    `index`.

    Returns `(sync_ok, preserved_diverging_rels)`.
    - When `index.lock` times out, returns `(False, list(entries_map.keys()))`.
    - When a competing staged edit already modified an entry before we acquired `index.lock`,
      that competing entry is left untouched and reported in `preserved_diverging_rels`.
    """
    if not entries_map:
        return True, []

    repo_path = Path(repo_dir)
    git_dir = resolve_git_dir(repo_path)
    index_path = git_dir / "index"
    lock_path = git_dir / "index.lock"

    lock_fd: int | None = None
    deadline = time.monotonic() + float(lock_timeout)
    while True:
        try:
            lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600)
            break
        except FileExistsError:
            if time.monotonic() >= deadline:
                hint = f"; retaining sync journal {marker_hint}" if marker_hint else ""
                sys.stderr.write(
                    f"⚠️  Timed out waiting for Git index lock {lock_path}{hint}.\n"
                )
                return False, sorted(entries_map.keys())
            time.sleep(0.05)

    scratch_idx: str | None = None
    updated_any = False
    incomplete_rels: list[str] = []
    synced_rels: list[str] = []
    lock_replaced = False
    try:
        sfd, scratch_idx = tempfile.mkstemp(prefix="flux-git-sync-", dir=str(git_dir))
        os.close(sfd)
        if index_path.is_file():
            shutil.copy2(index_path, scratch_idx)
        else:
            os.unlink(scratch_idx)
        sync_env = os.environ.copy()
        sync_env["GIT_INDEX_FILE"] = scratch_idx
        ordered_rels = sorted(entries_map.keys())
        for idx_pos, rel in enumerate(ordered_rels):
            spec = entries_map[rel]
            orig_m, orig_o = spec["orig_idx_mode"], spec["orig_idx_oid"]
            new_m, new_o = spec["new_mode"], spec["new_oid"]
            stage_lines = [
                ln
                for ln in _git_out(repo_path, "ls-files", "--stage", "--", rel, env=sync_env).splitlines()
                if ln.strip()
            ]
            if len(stage_lines) != 1:
                incomplete_rels.append(rel)
                continue
            pm = stage_lines[0].split("\t", 1)[0].split()
            if len(pm) < 3 or pm[2] != "0":
                incomplete_rels.append(rel)
                continue
            cur_m, cur_o = pm[0], pm[1]
            if cur_m == new_m and cur_o == new_o:
                synced_rels.append(rel)
                continue
            if cur_m == orig_m and cur_o == orig_o:
                subprocess.run(
                    ["git", "-C", str(repo_path), "update-index", "--cacheinfo", f"{new_m},{new_o},{rel}"],
                    env=sync_env,
                    check=True,
                )
                updated_any = True
                synced_rels.append(rel)
                if (
                    allow_test_partial
                    and idx_pos == 0
                    and len(ordered_rels) > 1
                    and os.environ.get("FLUX_TEST_HB_STOP_BETWEEN_INDEX_ENTRIES") == "1"
                ):
                    new_bytes = Path(scratch_idx).read_bytes()
                    if on_before_write is not None:
                        on_before_write(new_bytes)
                    os.lseek(lock_fd, 0, os.SEEK_SET)
                    os.ftruncate(lock_fd, 0)
                    write_all_checked(lock_fd, new_bytes)
                    os.close(lock_fd)
                    lock_fd = None
                    os.replace(lock_path, index_path)
                    lock_replaced = True
                    os._exit(97)
            else:
                incomplete_rels.append(rel)
        if updated_any:
            subprocess.run(
                ["git", "-C", str(repo_path), "update-index", "-q", "--refresh"],
                env=sync_env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            new_bytes = Path(scratch_idx).read_bytes()
            if on_before_write is not None:
                on_before_write(new_bytes)
            os.lseek(lock_fd, 0, os.SEEK_SET)
            os.ftruncate(lock_fd, 0)
            write_all_checked(lock_fd, new_bytes)
            os.close(lock_fd)
            lock_fd = None
            os.replace(lock_path, index_path)
            lock_replaced = True
        else:
            os.close(lock_fd)
            lock_fd = None
            os.unlink(lock_path)
            lock_replaced = True
    finally:
        if lock_fd is not None:
            try:
                os.close(lock_fd)
            except OSError:
                pass
        if not lock_replaced:
            try:
                os.unlink(lock_path)
            except OSError:
                pass
        if scratch_idx is not None:
            try:
                os.unlink(scratch_idx)
            except OSError:
                pass

    if incomplete_rels:
        sys.stderr.write(
            f"⚠️  Preserved concurrent index edit(s) on {incomplete_rels!r} during Git index synchronization.\n"
        )
    return True, incomplete_rels
