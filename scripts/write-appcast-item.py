"""Insert an already-rendered item as data, without interpreting its contents."""
from __future__ import annotations

import argparse
import contextlib
import ctypes
import email.utils
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
import xml.parsers.expat
from xml.sax.saxutils import quoteattr

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
DEFAULT_MAX_ITEMS = 15
_RFC2822_ENGLISH_RE = re.compile(
    r'^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} [+-]\d{4}$'
)


def _parse_lock_timeout() -> float:
    import math
    raw = os.environ.get('FLUX_RELEASE_LOCK_TIMEOUT', '60').strip()
    try:
        val = float(raw)
    except ValueError:
        sys.exit(f'❌ Invalid FLUX_RELEASE_LOCK_TIMEOUT: {raw!r}')
    if not math.isfinite(val) or val < 0 or val > 86400:
        sys.exit(f'❌ FLUX_RELEASE_LOCK_TIMEOUT must be finite in [0, 86400], got {raw!r}')
    return val


def acquire_appcast_lock_fd(path: Path) -> tuple[int, Path]:
    """B19-12 & B32-15: Acquire `.appcast.xml.lock` under a bounded monotonic deadline so a
    paused standalone writer can never pin release locks indefinitely."""
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.parent / f'.{path.name}.lock'
    timeout = _parse_lock_timeout()
    deadline = time.monotonic() + timeout
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        first_probe = True
        while True:
            if not first_probe and time.monotonic() >= deadline:
                sys.exit(f'❌ Timed out after {timeout}s waiting for appcast lock {lock_path}')
            first_probe = False
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                if timeout > 0 and time.monotonic() > deadline:
                    fcntl.flock(fd, fcntl.LOCK_UN)
                    sys.exit(f'❌ Timed out after {timeout}s waiting for appcast lock {lock_path}')
                return fd, lock_path
            except OSError as exc:
                if exc.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
                    raise
                contention_file = os.environ.get('FLUX_TEST_APPCAST_LOCK_CONTENTION_FILE', '').strip()
                if contention_file:
                    try:
                        Path(contention_file).write_text('contended\n', encoding='utf-8')
                    except OSError:
                        pass
            rem = deadline - time.monotonic()
            if rem <= 0:
                sys.exit(f'❌ Timed out after {timeout}s waiting for appcast lock {lock_path}')
            time.sleep(min(0.05, rem))
    except BaseException:
        os.close(fd)
        raise


@contextlib.contextmanager
def _appcast_lock(path: Path):
    """Serialize all mutating appcast.xml reads/computations/replacements via bounded flock (B19-12, B32-15)."""
    fd, _ = acquire_appcast_lock_fd(path)
    try:
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def _maybe_test_barrier(op_name: str) -> None:
    """Optional deterministic barrier inside the exclusive appcast lock for concurrency tests."""
    if os.environ.get('FLUX_TEST_APPCAST_BARRIER_OP') != op_name:
        return
    ready = os.environ.get('FLUX_TEST_APPCAST_BARRIER_READY_FILE', '').strip()
    release = os.environ.get('FLUX_TEST_APPCAST_BARRIER_RELEASE_FILE', '').strip()
    if ready:
        Path(ready).write_text(f'{op_name}\n', encoding='utf-8')
    if release:
        dl = time.monotonic() + 10.0
        while time.monotonic() < dl and not Path(release).exists():
            time.sleep(0.02)


def _read_exact_text(path: Path) -> str:
    """Read UTF-8 text preserving exact original CRLF/LF line endings (B9-73)."""
    return path.read_bytes().decode('utf-8')


def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def _atomic_write_text(path: Path, text: str) -> None:
    """Atomically write UTF-8 bytes preserving exact CRLF/LF line endings (B9-73)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(text.encode('utf-8'))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, path)
        _fsync_dir(path.parent)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _atomic_publish_checked_appcast(path: Path, text: str, expected_prior_bytes: bytes) -> None:
    """Publish updated appcast.xml while preserving EVERY concurrent external non-locking edit
    (B21-03, B22-26, R61 B-F02). Re-verifies live bytes before publishing, gives the displaced
    feed a durable recovery name in BOTH RENAME_SWAP and fallback branches, re-verifies displaced
    identity, mode, and exact bytes AFTER parent-directory fsync right before retirement, and
    preserves and reports any conflicting copy before returning or issuing a digest receipt."""
    generated_bytes = text.encode('utf-8')
    orig_st = os.lstat(path)
    if stat.S_ISLNK(orig_st.st_mode) or not stat.S_ISREG(orig_st.st_mode):
        raise ValueError(f'Refusing to publish appcast onto non-regular destination: {path}')
    orig_id = (orig_st.st_dev, orig_st.st_ino)
    orig_mode = stat.S_IMODE(orig_st.st_mode)
    live_before = path.read_bytes()
    if live_before != expected_prior_bytes:
        raise ValueError(
            'Concurrent external edit to appcast.xml detected before publication; '
            'aborting write to preserve concurrent edits'
        )
    path.parent.mkdir(parents=True, exist_ok=True)
    # R61 B-F02: Use a durable recovery name for the staged/displaced file in BOTH branches so
    # any preserved open-descriptor edit or sync conflict survives under an identifiable path.
    fd, tmp_name = tempfile.mkstemp(
        prefix=f'.{path.name}.displaced.{os.getpid()}.{time.time_ns()}.',
        suffix='.bak',
        dir=str(path.parent),
    )
    tmp_path = Path(tmp_name)
    preserve_tmp_path = False

    def _verify_displaced_unchanged_before_retire(displaced_p: Path) -> str | None:
        try:
            if displaced_p.is_symlink() or not displaced_p.is_file():
                return 'displaced feed backup is missing or non-regular'
            dst_st = os.lstat(displaced_p)
            dst_bytes = displaced_p.read_bytes()
            if (dst_st.st_dev, dst_st.st_ino) != orig_id:
                return f'identity changed ({(dst_st.st_dev, dst_st.st_ino)} != {orig_id})'
            if stat.S_IMODE(dst_st.st_mode) != orig_mode:
                return f'mode changed ({oct(stat.S_IMODE(dst_st.st_mode))} != {oct(orig_mode)})'
            if dst_bytes != expected_prior_bytes:
                return 'bytes changed after placement (open-descriptor edit detected)'
        except OSError as inspect_err:
            return f'could not inspect displaced feed backup ({inspect_err})'
        return None

    try:
        os.fchmod(fd, orig_mode)
        with os.fdopen(fd, 'wb') as handle:
            handle.write(generated_bytes)
            handle.flush()
            os.fsync(handle.fileno())

        swapped = False
        libc = None
        if sys.platform == 'darwin' and os.environ.get('FLUX_TEST_DISABLE_RENAME_SWAP') != '1':
            libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
            libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
            libc.renameatx_np.restype = ctypes.c_int
            rc = libc.renameatx_np(-2, os.fsencode(tmp_name), -2, os.fsencode(str(path)), 0x00000002)
            if rc == 0:
                swapped = True
            else:
                err = ctypes.get_errno()
                if err not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EXDEV, errno.EINVAL):
                    raise OSError(err, os.strerror(err), str(path))

        if swapped:
            displaced_bytes = tmp_path.read_bytes()
            if displaced_bytes != expected_prior_bytes:
                # B22-26: External save A was displaced into tmp_path. Check live `path` BEFORE
                # attempting reversal: if a second concurrent save B already replaced `path`, do NOT
                # overwrite B with A — keep B live at `path` and preserve A at `tmp_path`!
                live_now = path.read_bytes()
                if live_now != generated_bytes:
                    preserve_tmp_path = True
                    raise ValueError(
                        'Two concurrent external edits to appcast.xml detected during publication; '
                        f'preserving latest live edit at {path} and displaced edit at {tmp_path}'
                    )
                rb_rc = libc.renameatx_np(-2, os.fsencode(tmp_name), -2, os.fsencode(str(path)), 0x00000002)
                if rb_rc != 0:
                    preserve_tmp_path = True
                    raise ValueError(
                        f'Concurrent external edit to appcast.xml detected during publication and reverse swap failed '
                        f'(rc={rb_rc}); displaced edit preserved untouched at {tmp_path}'
                    )
                # Confirm the file swapped back into tmp_path actually contains OUR generated bytes!
                # If a second concurrent save B raced the reverse swap, tmp_path now holds B — preserve it!
                after_rev_bytes = tmp_path.read_bytes()
                if after_rev_bytes != generated_bytes:
                    preserve_tmp_path = True
                    raise ValueError(
                        'Second concurrent external edit to appcast.xml detected during rollback reversal; '
                        f'first edit restored at {path} and second concurrent edit preserved untouched at {tmp_path}'
                    )
                _fsync_dir(path.parent)
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
                raise ValueError(
                    'Concurrent external edit to appcast.xml detected during publication; '
                    'restored concurrent edits untouched'
                )
            _fsync_dir(path.parent)
            # R61 B-F02: Revalidate displaced original identity, mode, and exact bytes AFTER
            # parent-directory fsync before retiring it so an open-descriptor edit completed during
            # directory sync is preserved and reported as a conflict BEFORE any success receipt!
            post_sync_conflict = _verify_displaced_unchanged_before_retire(tmp_path)
            if post_sync_conflict is not None:
                preserve_tmp_path = True
                raise ValueError(
                    f'Conflict detected on displaced appcast.xml backup ({tmp_path}) after directory sync: '
                    f'{post_sync_conflict}; preserved displaced copy untouched'
                )
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
        else:
            # B25-22 & B31-30: Non-Darwin or non-RENAME_SWAP volume fallback: FIRST preflight
            # same-directory hard-link support BEFORE moving the live `appcast.xml` so a filesystem
            # that rejects `os.link` never leaves `appcast.xml` absent!
            probe_link = path.parent / f'.{path.name}.linkprobe.{os.getpid()}.{time.time_ns()}'
            try:
                os.link(tmp_name, str(probe_link))
            except OSError as probe_err:
                raise OSError(
                    f'Fallback appcast placement cannot preserve concurrent edits safely without hard-link support '
                    f'({probe_err}); left live {path} untouched'
                ) from probe_err
            else:
                try:
                    os.unlink(probe_link)
                except OSError:
                    pass
            recovery_name = str(path.parent / f'.{path.name}.displaced.{os.getpid()}.{time.time_ns()}.bak')
            recovery_path = Path(recovery_name)
            moved_live = False
            def _restore_recovery_no_replace() -> tuple[bool, str]:
                """B30-05: Restore displaced prior feed strictly via no-replace os.link so a
                concurrently saved feed at `path` can NEVER be overwritten."""
                try:
                    os.link(recovery_name, str(path))
                    _fsync_dir(path.parent)
                except FileExistsError:
                    return (
                        False,
                        f'live feed {path} was concurrently recreated; preserving live feed at {path} '
                        f'and displaced prior feed at {recovery_path}',
                    )
                except OSError as rest_err:
                    return (
                        False,
                        f'exclusive restore to {path} failed ({rest_err}); preserving displaced prior '
                        f'feed at {recovery_path} (target: {path})',
                    )
                try:
                    os.unlink(recovery_name)
                except OSError:
                    pass
                return True, ''

            try:
                os.rename(path, recovery_path)
                # R59 B-F04: Record live displacement IMMEDIATELY after rename succeeds (before the
                # first fallible `_fsync_dir`) so an error during directory sync triggers verified
                # no-replace restoration instead of leaving `appcast.xml` missing!
                moved_live = True
                _fsync_dir(path.parent)
                displaced_bytes = recovery_path.read_bytes()
                if displaced_bytes != expected_prior_bytes:
                    # Concurrent external save (atomic OR in-place!) captured safely in recovery_path.
                    restored_ok, rest_detail = _restore_recovery_no_replace()
                    if restored_ok:
                        moved_live = False
                        raise ValueError(
                            'Concurrent external edit to appcast.xml detected during fallback publication; '
                            'restored concurrent edits untouched'
                        )
                    moved_live = False
                    raise ValueError(
                        'Concurrent external edit to appcast.xml detected during fallback publication; '
                        + rest_detail
                    )
                # Displaced bytes verified identical to expected_prior_bytes; place exclusively via os.link!
                try:
                    os.link(tmp_name, str(path))
                except FileExistsError:
                    # Another editor recreated `path` right after os.rename; keep their live file!
                    # Re-verify recovery_path before retiring it so an open-fd edit is never lost.
                    fe_conflict = _verify_displaced_unchanged_before_retire(recovery_path)
                    moved_live = False
                    if fe_conflict is None:
                        try:
                            os.unlink(recovery_name)
                        except OSError:
                            pass
                        raise ValueError(
                            'Concurrent external save created appcast.xml during fallback publication; '
                            'preserving concurrent file untouched'
                        )
                    raise ValueError(
                        'Concurrent external save created appcast.xml during fallback publication and '
                        f'displaced backup also changed ({fe_conflict}); preserving live {path} and {recovery_path}'
                    )
                except OSError as link_err:
                    # B30-05: Restore strictly via no-replace link; if live `path` was concurrently
                    # recreated or exclusive restore is unsupported, preserve recovery_path untouched
                    # and identify BOTH paths in the error!
                    restored_ok, rest_detail = _restore_recovery_no_replace()
                    moved_live = False
                    if restored_ok:
                        raise OSError(
                            f'Fallback appcast placement cannot preserve concurrent edits safely ({link_err}); '
                            f'restored prior feed at {path}'
                        ) from link_err
                    raise OSError(
                        f'Fallback appcast placement cannot preserve concurrent edits safely ({link_err}); '
                        f'{rest_detail}'
                    ) from link_err
                # Exclusive placement succeeded; durably fsync parent dir BEFORE re-verifying and
                # unlinking staged temp and verified prior backup (R57 F-01, R61 B-F02).
                _fsync_dir(path.parent)
                moved_live = False
                post_sync_conflict = _verify_displaced_unchanged_before_retire(recovery_path)
                try:
                    os.unlink(tmp_name)
                except OSError:
                    pass
                if post_sync_conflict is not None:
                    raise ValueError(
                        f'Conflict detected on displaced appcast.xml backup ({recovery_path}) after directory sync: '
                        f'{post_sync_conflict}; preserved displaced copy untouched'
                    )
                try:
                    os.unlink(recovery_name)
                except OSError:
                    pass
            except BaseException as exc:
                if moved_live and recovery_path.exists():
                    restored_ok, rest_detail = _restore_recovery_no_replace()
                    if not restored_ok:
                        sys.stderr.write(f'⚠️  Fallback appcast rollback could not replace {path}: {rest_detail}\n')
                        raise OSError(
                            f'Fallback appcast publication failed ({exc}); {rest_detail}'
                        ) from exc
                raise
    except BaseException:
        if not preserve_tmp_path and tmp_path.exists():
            try:
                # Never unlink tmp_path unless it is positively verified to hold ONLY our generated bytes!
                if tmp_path.read_bytes() == generated_bytes:
                    os.unlink(tmp_name)
            except OSError:
                pass
        raise


def _read_regular_receipt_nonblocking(path: Path, max_bytes: int = 128) -> tuple[os.stat_result, bytes]:
    """B33-44: Verify `path` is a regular file (rejecting FIFOs, sockets, devices, directories,
    and symlinks BEFORE opening), then open nonblocking with O_NOFOLLOW, verify fstat S_ISREG,
    and perform a small bounded read so a named pipe can never stall the writer."""
    import stat as _stat
    st = os.lstat(path)
    if _stat.S_ISLNK(st.st_mode) or not _stat.S_ISREG(st.st_mode):
        raise ValueError(
            f'Refusing digest output destination {path}: existing entry is not a regular file (mode={oct(st.st_mode)})'
        )
    flags = os.O_RDONLY | getattr(os, 'O_NONBLOCK', 0) | getattr(os, 'O_NOFOLLOW', 0)
    fd = os.open(str(path), flags)
    try:
        fst = os.fstat(fd)
        if not _stat.S_ISREG(fst.st_mode):
            raise ValueError(
                f'Refusing digest output destination {path}: opened descriptor is not a regular file (mode={oct(fst.st_mode)})'
            )
        chunks = []
        total = 0
        while total <= max_bytes:
            chunk = os.read(fd, max_bytes + 1 - total)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        raw = b''.join(chunks)
        if len(raw) > max_bytes:
            raise ValueError(
                f'Refusing digest output destination {path}: existing file exceeds digest receipt size limit'
            )
        return fst, raw
    finally:
        os.close(fd)


def _validate_distinct_digest_output(appcast_path: Path, out_sha_target: Path | None) -> None:
    """Reject digest output destinations that alias feed/lock, symlinks, directories, FIFOs/special
    files, or existing non-empty unrelated files (B21-13, B22-27, B33-44)."""
    if out_sha_target is None:
        return
    if out_sha_target.is_symlink() or out_sha_target.is_dir():
        raise ValueError(
            f'Refusing digest output destination {out_sha_target}: path must be a regular file, not a symlink or directory'
        )
    feed_real = os.path.realpath(str(appcast_path))
    lock_real = os.path.realpath(str(appcast_path.parent / f'.{appcast_path.name}.lock'))
    out_real = os.path.realpath(str(out_sha_target))
    if out_real == feed_real or out_real == lock_real:
        raise ValueError(
            f'Refusing digest output destination {out_sha_target}: resolves to protected feed/lock path {out_real}'
        )
    if os.path.lexists(out_sha_target):
        _, existing_raw = _read_regular_receipt_nonblocking(out_sha_target)
        if existing_raw and not re.fullmatch(rb'[0-9a-f]{64}\r?\n?', existing_raw):
            raise ValueError(
                f'Refusing digest output destination {out_sha_target}: existing non-empty file does not look like a digest receipt'
            )


def _snapshot_digest_output(appcast_path: Path, out_sha_target: Path | None):
    """B25-23, B27-17, B33-44 & B35-11: Validate and snapshot the original digest receipt existence,
    parent directory identity, target identity, and contents. When APPCAST_RECEIPT_SNAPSHOT_JSON is
    provided for this destination, abort if the parent symlink or resolved destination moved rather
    than silently adopting a different directory's receipt!"""
    if out_sha_target is None:
        return None
    _validate_distinct_digest_output(appcast_path, out_sha_target)
    cur_real = os.path.realpath(str(out_sha_target))
    cur_parent_real = os.path.realpath(str(out_sha_target.parent))
    cur_parent_st = os.stat(cur_parent_real) if os.path.isdir(cur_parent_real) else None
    cur_parent_id = (cur_parent_st.st_dev, cur_parent_st.st_ino) if cur_parent_st is not None else None
    env_snap_raw = os.environ.get('APPCAST_RECEIPT_SNAPSHOT_JSON', '').strip()
    if env_snap_raw:
        try:
            env_snap = json.loads(env_snap_raw)
        except Exception as exc:
            raise ValueError(f'Invalid APPCAST_RECEIPT_SNAPSHOT_JSON: {exc}') from exc
        if not isinstance(env_snap, dict):
            raise ValueError('Invalid APPCAST_RECEIPT_SNAPSHOT_JSON: expected object')
        snap_raw_path = env_snap.get('raw_path')
        snap_real = env_snap.get('path_real')
        snap_parent_real = env_snap.get('parent_real')
        snap_parent_id = tuple(env_snap['parent_dev_ino']) if env_snap.get('parent_dev_ino') else None
        # If the snapshot carries `raw_path` for this target (or has no raw_path at all, i.e., legacy
        # caller binding the single active APPCAST_DIGEST_OUT), destination/parent rotation MUST abort!
        same_supplied_target = (snap_raw_path is None) or (str(snap_raw_path) == str(out_sha_target)) or (os.path.abspath(str(snap_raw_path)) == os.path.abspath(str(out_sha_target)))
        if same_supplied_target:
            if snap_real and snap_real != cur_real:
                raise ValueError(
                    f'Digest output destination {out_sha_target} moved between preparation and insertion '
                    f'({snap_real!r} -> {cur_real!r}); refusing to overwrite moved target'
                )
            if snap_parent_real and snap_parent_real != cur_parent_real:
                raise ValueError(
                    f'Digest output parent directory moved between preparation and insertion '
                    f'({snap_parent_real!r} -> {cur_parent_real!r}); refusing to overwrite moved target'
                )
            if snap_parent_id is not None and cur_parent_id != snap_parent_id:
                raise ValueError(
                    f'Digest output parent directory identity changed between preparation and insertion '
                    f'({snap_parent_id!r} -> {cur_parent_id!r}); refusing to overwrite moved target'
                )
            import base64 as _b64
            return {
                'existed': bool(env_snap.get('existed')),
                'dev_ino': tuple(env_snap['dev_ino']) if env_snap.get('dev_ino') else None,
                'bytes': _b64.b64decode(env_snap.get('bytes_b64') or '') if env_snap.get('existed') else None,
                'path_real': cur_real,
                'parent_real': cur_parent_real,
                'parent_dev_ino': cur_parent_id,
            }
    if os.path.lexists(out_sha_target):
        st, raw = _read_regular_receipt_nonblocking(out_sha_target)
        return {
            'existed': True,
            'dev_ino': (st.st_dev, st.st_ino),
            'bytes': raw,
            'path_real': cur_real,
            'parent_real': cur_parent_real,
            'parent_dev_ino': cur_parent_id,
        }
    return {
        'existed': False,
        'dev_ino': None,
        'bytes': None,
        'path_real': cur_real,
        'parent_real': cur_parent_real,
        'parent_dev_ino': cur_parent_id,
    }


def _verify_digest_snapshot_unchanged(appcast_path: Path, out_sha_target: Path | None, snap) -> None:
    """B25-23 & B35-11: Re-verify under lock that BOTH the digest receipt parent directory AND
    destination file still match their captured snapshot."""
    if out_sha_target is None or snap is None:
        return
    _validate_distinct_digest_output(appcast_path, out_sha_target)
    cur_real = os.path.realpath(str(out_sha_target))
    cur_parent_real = os.path.realpath(str(out_sha_target.parent))
    if snap.get('path_real') and cur_real != snap['path_real']:
        raise ValueError(
            f'Digest output destination {out_sha_target} moved under lock '
            f'({snap["path_real"]!r} -> {cur_real!r}); refusing to overwrite moved target'
        )
    if snap.get('parent_real') and cur_parent_real != snap['parent_real']:
        raise ValueError(
            f'Digest output parent directory moved under lock '
            f'({snap["parent_real"]!r} -> {cur_parent_real!r}); refusing to overwrite moved target'
        )
    if snap.get('parent_dev_ino') is not None:
        cur_pst = os.stat(cur_parent_real) if os.path.isdir(cur_parent_real) else None
        cur_pid = (cur_pst.st_dev, cur_pst.st_ino) if cur_pst is not None else None
        if cur_pid != snap['parent_dev_ino']:
            raise ValueError(
                f'Digest output parent directory identity changed under lock '
                f'({snap["parent_dev_ino"]!r} -> {cur_pid!r}); refusing to overwrite moved target'
            )
    if not snap['existed']:
        if os.path.lexists(out_sha_target):
            raise ValueError(
                f'Digest output destination {out_sha_target} was created concurrently while waiting; '
                'preserving existing file untouched'
            )
    else:
        if not os.path.lexists(out_sha_target):
            raise ValueError(
                f'Digest output destination {out_sha_target} was removed concurrently while waiting; '
                'refusing silent recreation'
            )
        st = os.lstat(out_sha_target)
        raw = out_sha_target.read_bytes()
        if (st.st_dev, st.st_ino) != snap['dev_ino'] or raw != snap['bytes']:
            raise ValueError(
                f'Digest output destination {out_sha_target} was replaced concurrently while waiting; '
                'preserving concurrent file untouched'
            )


def _receipt_recovery_path(out_sha_target: Path) -> Path:
    return out_sha_target.parent / f'.{out_sha_target.name}.recovery.json'


def _encode_receipt_recovery(payload: dict) -> bytes:
    return (json.dumps(payload, indent=2, sort_keys=True) + '\n').encode('utf-8')


def _write_receipt_recovery_exclusive(
    rec_map_path: Path,
    out_sha_target: Path,
    payload: dict,
) -> tuple[tuple[int, int], bytes]:
    """R60 B-F03: Reconcile any pre-existing `.recovery.json` under the feed lock BEFORE claiming
    the name, rejecting symlinks, non-regular files, unrecognized sentinels, or recognized records
    with a surviving separate displaced backup. Creates the new mapping exclusively via `os.link`
    and returns its owned `(dev, ino)` identity and exact bytes for checked updates/retirement."""
    rec_map_path.parent.mkdir(parents=True, exist_ok=True)
    if os.path.lexists(rec_map_path):
        if rec_map_path.is_symlink() or not rec_map_path.is_file():
            raise ValueError(
                f'Refusing to overwrite non-regular recovery path {rec_map_path}; '
                f'resolve manually before updating {out_sha_target}'
            )
        try:
            existing_raw = rec_map_path.read_bytes()
            existing_st = os.lstat(rec_map_path)
            existing_info = json.loads(existing_raw.decode('utf-8'))
        except Exception as exc:
            raise ValueError(
                f'Refusing to overwrite unreadable or non-JSON file at {rec_map_path} ({exc}); '
                f'preserving existing file untouched'
            ) from exc
        if not _is_valid_receipt_recovery_record(existing_info, out_sha_target):
            raise ValueError(
                f'Refusing to overwrite unrecognized file at {rec_map_path}; '
                f'preserving existing file untouched'
            )
        disp_raw = existing_info.get('displaced_path')
        if isinstance(disp_raw, str) and disp_raw and disp_raw != str(out_sha_target) and os.path.lexists(disp_raw):
            raise ValueError(
                f'Unresolved prior receipt recovery record at {rec_map_path} references surviving '
                f'displaced backup {disp_raw}; preserving both untouched'
            )
        # Recognized prior diagnostic-only record with NO surviving separate displaced backup:
        # verify identity/bytes remained unchanged before clearing so exclusive link can claim it.
        cur_st = os.lstat(rec_map_path)
        if (cur_st.st_dev, cur_st.st_ino) != (existing_st.st_dev, existing_st.st_ino) or rec_map_path.read_bytes() != existing_raw:
            raise ValueError(
                f'Recovery record {rec_map_path} changed concurrently before claim; preserving untouched'
            )
        rec_map_path.unlink()
        _fsync_dir(rec_map_path.parent)

    payload_bytes = _encode_receipt_recovery(payload)
    # Use O_CREAT|O_EXCL|O_NOFOLLOW directly (rather than os.link) so exclusive recovery-record
    # creation NEVER overwrites a concurrent occupant AND still succeeds on filesystems where
    # hard-linking (`os.link`) is unavailable or returns EPERM!
    open_flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_NOFOLLOW', 0)
    try:
        rfd = os.open(str(rec_map_path), open_flags, 0o600)
    except FileExistsError as exists_err:
        raise ValueError(
            f'Concurrent file appeared at recovery path {rec_map_path}; preserving existing file untouched'
        ) from exists_err
    created_id: tuple[int, int] | None = None
    try:
        st_new = os.fstat(rfd)
        created_id = (st_new.st_dev, st_new.st_ino)
        with os.fdopen(rfd, 'wb') as rfh:
            rfh.write(payload_bytes)
            rfh.flush()
            os.fsync(rfh.fileno())
        _fsync_dir(rec_map_path.parent)
        return created_id, payload_bytes
    except BaseException:
        if created_id is not None:
            try:
                st_cur = os.lstat(rec_map_path)
                if (st_cur.st_dev, st_cur.st_ino) == created_id:
                    os.unlink(rec_map_path)
            except OSError:
                pass
        raise


def _update_owned_receipt_recovery(
    rec_map_path: Path,
    owned_state: tuple[tuple[int, int], bytes],
    payload: dict,
) -> tuple[tuple[int, int], bytes]:
    """R60 B-F03: Update an owned `.recovery.json` ONLY after confirming its live `(dev, ino)` and
    exact bytes still match this run's previously written record (never clobbering another occupant)."""
    expected_id, expected_bytes = owned_state
    if rec_map_path.is_symlink() or not rec_map_path.is_file():
        raise ValueError(f'Owned recovery record {rec_map_path} changed type before update; preserving untouched')
    cur_st = os.lstat(rec_map_path)
    if (cur_st.st_dev, cur_st.st_ino) != expected_id or rec_map_path.read_bytes() != expected_bytes:
        raise ValueError(f'Owned recovery record {rec_map_path} was modified concurrently before update; preserving untouched')
    payload_bytes = _encode_receipt_recovery(payload)
    rfd, rtmp = tempfile.mkstemp(prefix=f'.{rec_map_path.name}.', suffix='.tmp', dir=str(rec_map_path.parent))
    try:
        with os.fdopen(rfd, 'wb') as rfh:
            rfh.write(payload_bytes)
            rfh.flush()
            os.fsync(rfh.fileno())
        st_new = os.lstat(rtmp)
        new_id = (st_new.st_dev, st_new.st_ino)
        os.replace(rtmp, rec_map_path)
        _fsync_dir(rec_map_path.parent)
        return new_id, payload_bytes
    except BaseException:
        try:
            os.unlink(rtmp)
        except OSError:
            pass
        raise


def _retire_owned_receipt_recovery(
    rec_map_path: Path,
    owned_state: tuple[tuple[int, int], bytes],
) -> None:
    """R60 B-F03: Unlink `.recovery.json` ONLY when its live `(dev, ino)` and bytes still match
    this run's owned record."""
    expected_id, expected_bytes = owned_state
    if not os.path.lexists(rec_map_path) or rec_map_path.is_symlink() or not rec_map_path.is_file():
        return
    try:
        cur_st = os.lstat(rec_map_path)
        if (cur_st.st_dev, cur_st.st_ino) == expected_id and rec_map_path.read_bytes() == expected_bytes:
            rec_map_path.unlink(missing_ok=True)
            _fsync_dir(rec_map_path.parent)
    except OSError:
        pass


def _write_receipt_recovery(rec_map_path: Path, payload: dict) -> None:
    """Compatibility helper; delegates to checked exclusive write when target receipt is in payload."""
    target_raw = payload.get('receipt_path') if isinstance(payload, dict) else None
    target_p = Path(target_raw) if isinstance(target_raw, str) and target_raw else rec_map_path
    _write_receipt_recovery_exclusive(rec_map_path, target_p, payload)


_RECOGNIZED_RECEIPT_RECOVERY_STATUSES = {
    'new-receipt-link-failed',
    'preflight-link-unavailable',
    'displaced',
    'concurrent-conflict-preserved',
    'concurrent-new-receipt-conflict',
}
_RECOGNIZED_RECEIPT_RECOVERY_PREFIXES = (
    'displaced-preserved-',
    'restored-',
    'concurrent-occupant-',
)


def _is_valid_receipt_recovery_record(info: object, out_sha_target: Path) -> bool:
    """B30-17: Validate recognized status, matching receipt_path, and strict field types before
    claiming or deleting any `.recovery.json` sibling file."""
    if not isinstance(info, dict):
        return False
    status = info.get('status')
    if not isinstance(status, str) or (
        status not in _RECOGNIZED_RECEIPT_RECOVERY_STATUSES
        and not any(status.startswith(pref) for pref in _RECOGNIZED_RECEIPT_RECOVERY_PREFIXES)
    ):
        return False
    rec_target = info.get('receipt_path')
    if not isinstance(rec_target, str) or not rec_target:
        return False
    if os.path.realpath(rec_target) != os.path.realpath(str(out_sha_target)) and rec_target != str(out_sha_target):
        return False
    app_sha = info.get('appcast_sha256')
    if not isinstance(app_sha, str) or not re.fullmatch(r'[0-9a-f]{64}', app_sha):
        return False
    disp_raw = info.get('displaced_path')
    if disp_raw is not None and not isinstance(disp_raw, str):
        return False
    prior_sha = info.get('prior_sha256')
    if prior_sha is not None and not isinstance(prior_sha, str):
        return False
    prior_dev_ino = info.get('prior_dev_ino')
    if prior_dev_ino is not None:
        if (
            not isinstance(prior_dev_ino, list)
            or len(prior_dev_ino) != 2
            or not all(isinstance(v, int) and not isinstance(v, bool) for v in prior_dev_ino)
        ):
            return False
    return True


def _reconcile_prior_receipt_recovery(out_sha_target: Path) -> None:
    """B26-15 & B30-17: After a receipt is cleanly committed on retry, clean up ONLY a recognized
    recovery mapping owned by `out_sha_target`, and retain the mapping whenever a referenced
    displaced backup fails verification or cannot be removed."""
    rec_map_path = _receipt_recovery_path(out_sha_target)
    if not rec_map_path.is_file() or rec_map_path.is_symlink():
        return
    try:
        info = json.loads(rec_map_path.read_text(encoding='utf-8'))
    except Exception:
        return
    if not _is_valid_receipt_recovery_record(info, out_sha_target):
        return
    disp_raw = info.get('displaced_path')
    prior_dev_ino = info.get('prior_dev_ino')
    prior_sha = info.get('prior_sha256')
    if isinstance(disp_raw, str) and disp_raw and disp_raw != str(out_sha_target):
        disp_p = Path(disp_raw)
        if os.path.lexists(disp_p):
            if disp_p.is_symlink() or not disp_p.is_file():
                # Unresolved/unexpected backup occupant -> retain recovery map!
                return
            try:
                st = os.lstat(disp_p)
                id_ok = (
                    isinstance(prior_dev_ino, list)
                    and len(prior_dev_ino) == 2
                    and (st.st_dev, st.st_ino) == (prior_dev_ino[0], prior_dev_ino[1])
                )
                body_ok = (
                    isinstance(prior_sha, str)
                    and disp_p.read_text(encoding='utf-8', errors='replace').strip() == prior_sha
                )
                if not (id_ok and body_ok):
                    # Displaced backup diverged -> preserve BOTH backup and recovery map!
                    return
                disp_p.unlink()
            except OSError:
                # Could not verify or unlink backup -> retain recovery map!
                return
    try:
        rec_map_path.unlink(missing_ok=True)
    except OSError:
        pass


def _atomic_publish_checked_digest(out_sha_target: Path, written_sha: str, snap) -> None:
    """B25-23 & B26-15: Publish digest receipt using exclusive or reversible checked placement so a
    concurrent file saved at out_sha_target is NEVER overwritten, preflighting link capability and
    persisting a durable recovery mapping of BOTH digests and paths on non-swap fallback failures."""
    payload_bytes = (written_sha + '\n').encode('utf-8')
    out_sha_target.parent.mkdir(parents=True, exist_ok=True)
    rec_map_path = _receipt_recovery_path(out_sha_target)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{out_sha_target.name}.', suffix='.tmp', dir=str(out_sha_target.parent))
    tmp_path = Path(tmp_name)
    preserve_tmp = False
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(payload_bytes)
            handle.flush()
            os.fsync(handle.fileno())
        if not snap['existed']:
            try:
                os.link(tmp_name, str(out_sha_target))
                _fsync_dir(out_sha_target.parent)
            except FileExistsError:
                raise ValueError(
                    f'Receipt conflict: {out_sha_target} was created concurrently after feed update '
                    f'(computed appcast sha256={written_sha}); preserving competing file untouched'
                )
            except OSError as link_err:
                rec_detail = f'recorded in {rec_map_path}'
                try:
                    _write_receipt_recovery_exclusive(rec_map_path, out_sha_target, {
                        'status': 'new-receipt-link-failed',
                        'receipt_path': str(out_sha_target),
                        'appcast_sha256': written_sha,
                        'prior_sha256': None,
                        'displaced_path': None,
                        'error': str(link_err),
                    })
                except ValueError as rec_err:
                    rec_detail = f'could not record recovery mapping ({rec_err})'
                raise ValueError(
                    f'Receipt placement failed for {out_sha_target} ({link_err}); '
                    f'computed appcast sha256={written_sha} ({rec_detail})'
                ) from link_err
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            _reconcile_prior_receipt_recovery(out_sha_target)
            return

        # Pre-existing hash-shaped receipt: use RENAME_SWAP on macOS (or checked fallback) and
        # verify displaced bytes match the captured snapshot before retiring!
        # B35-12: Capture our staged candidate `(st_dev, st_ino)` BEFORE swapping so rollback NEVER
        # reverse-swaps an older displaced write A over a newer competing live write B!
        cand_st_pre = os.lstat(tmp_name)
        cand_id = (cand_st_pre.st_dev, cand_st_pre.st_ino)
        swapped = False
        libc = None
        if sys.platform == 'darwin' and os.environ.get('FLUX_TEST_DISABLE_RENAME_SWAP') != '1':
            libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
            libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
            libc.renameatx_np.restype = ctypes.c_int
            rc = libc.renameatx_np(-2, os.fsencode(tmp_name), -2, os.fsencode(str(out_sha_target)), 0x00000002)
            if rc == 0:
                swapped = True
            else:
                err = ctypes.get_errno()
                if err not in (errno.ENOTSUP, errno.EOPNOTSUPP, errno.EXDEV, errno.EINVAL):
                    raise ValueError(
                        f'Receipt conflict: could not swap {out_sha_target} (errno={err}, computed appcast sha256={written_sha}); '
                        'preserving competing file untouched'
                    )
        if swapped:
            disp_st = os.lstat(tmp_path)
            disp_id = (disp_st.st_dev, disp_st.st_ino)
            disp_bytes = tmp_path.read_bytes()
            if disp_id != snap['dev_ino'] or disp_bytes != snap['bytes']:
                if os.environ.get('FLUX_TEST_MUTATE_LIVE_RECEIPT_BEFORE_REVERSE') == '1':
                    t2_fd, t2_name = tempfile.mkstemp(prefix='.receipt-race-b.', dir=str(out_sha_target.parent))
                    with os.fdopen(t2_fd, 'wb') as t2fh:
                        t2fh.write(b'b' * 64 + b'\n')
                        t2fh.flush()
                    os.replace(t2_name, out_sha_target)
                # B35-12: Verify live `out_sha_target` is STILL our exact installed candidate before
                # attempting reverse swap; if another writer B already replaced the live path, keep B
                # live and preserve displaced A at `tmp_path` with both paths & identities reported!
                live_still_ours = False
                live_id = None
                try:
                    if not out_sha_target.is_symlink() and out_sha_target.is_file():
                        lst = os.lstat(out_sha_target)
                        live_id = (lst.st_dev, lst.st_ino)
                        live_still_ours = (live_id == cand_id and out_sha_target.read_bytes() == payload_bytes)
                except OSError:
                    live_still_ours = False
                if not live_still_ours:
                    preserve_tmp = True
                    raise ValueError(
                        f'Receipt conflict: {out_sha_target} (live_id={live_id!r}) was replaced by a newer competing '
                        f'write before rollback could reverse displaced copy {tmp_path} (disp_id={disp_id!r}); '
                        f'preserving latest live file at {out_sha_target} and displaced copy at {tmp_path} '
                        f'(computed appcast sha256={written_sha})'
                    )
                if libc.renameatx_np(-2, os.fsencode(tmp_name), -2, os.fsencode(str(out_sha_target)), 0x00000002) != 0:
                    preserve_tmp = True
                    raise ValueError(
                        f'Receipt conflict: {out_sha_target} changed concurrently and reverse-swap failed '
                        f'(computed appcast sha256={written_sha}); competing file preserved at {tmp_path} (id={disp_id!r})'
                    )
                try:
                    rev_st = os.lstat(tmp_path)
                    rev_id = (rev_st.st_dev, rev_st.st_ino)
                    rev_bytes = tmp_path.read_bytes()
                except OSError:
                    rev_id = None
                    rev_bytes = b''
                if rev_id != cand_id or rev_bytes != payload_bytes:
                    preserve_tmp = True
                    raise ValueError(
                        f'Receipt conflict: ambiguous reverse-swap at {out_sha_target} — another writer raced '
                        f'during rollback; preserved swapped-out live file at {tmp_path} (id={rev_id!r}) and '
                        f'restored file at {out_sha_target} (id={disp_id!r}; computed appcast sha256={written_sha})'
                    )
                try:
                    _fsync_dir(out_sha_target.parent)
                except OSError:
                    preserve_tmp = True
                raise ValueError(
                    f'Receipt conflict: {out_sha_target} was replaced concurrently after feed update '
                    f'(computed appcast sha256={written_sha}); restored competing file untouched'
                )
            _fsync_dir(out_sha_target.parent)
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            _reconcile_prior_receipt_recovery(out_sha_target)
        else:
            prior_sha_text = snap['bytes'].decode('utf-8', errors='replace').strip()
            prior_dev_ino_list = [snap['dev_ino'][0], snap['dev_ino'][1]] if snap['dev_ino'] else None
            # R60 B-F03: Reconcile and validate any pre-existing `.recovery.json` BEFORE probing or
            # displacing the live receipt so neither an unrelated file nor an unresolved earlier
            # mapping with a surviving backup is ever overwritten or unlinked!
            if os.path.lexists(rec_map_path):
                if rec_map_path.is_symlink() or not rec_map_path.is_file():
                    raise ValueError(
                        f'Refusing to overwrite non-regular recovery path {rec_map_path}; '
                        f'prior receipt left untouched at {out_sha_target}'
                    )
                try:
                    pre_rec_info = json.loads(rec_map_path.read_text(encoding='utf-8'))
                except Exception as pre_rec_err:
                    raise ValueError(
                        f'Refusing to overwrite unreadable or non-JSON file at {rec_map_path} ({pre_rec_err}); '
                        f'prior receipt left untouched at {out_sha_target}'
                    ) from pre_rec_err
                if not _is_valid_receipt_recovery_record(pre_rec_info, out_sha_target):
                    raise ValueError(
                        f'Refusing to overwrite unrecognized file at {rec_map_path}; '
                        f'prior receipt left untouched at {out_sha_target}'
                    )
                pre_disp_raw = pre_rec_info.get('displaced_path')
                if isinstance(pre_disp_raw, str) and pre_disp_raw and pre_disp_raw != str(out_sha_target) and os.path.lexists(pre_disp_raw):
                    raise ValueError(
                        f'Unresolved prior receipt recovery record at {rec_map_path} references surviving '
                        f'displaced backup {pre_disp_raw}; preserving both and leaving {out_sha_target} untouched'
                    )
            # B26-15: Preflight hard-link placement capability BEFORE displacing the live receipt!
            probe_link = str(out_sha_target.parent / f'.{out_sha_target.name}.linkprobe.{os.getpid()}.{time.time_ns()}')
            try:
                os.link(tmp_name, probe_link)
            except OSError as preflight_err:
                rec_detail = f'recorded in {rec_map_path}'
                try:
                    _write_receipt_recovery_exclusive(rec_map_path, out_sha_target, {
                        'status': 'preflight-link-unavailable',
                        'receipt_path': str(out_sha_target),
                        'appcast_sha256': written_sha,
                        'prior_sha256': prior_sha_text,
                        'prior_dev_ino': prior_dev_ino_list,
                        'displaced_path': str(out_sha_target),
                        'error': str(preflight_err),
                    })
                except ValueError as rec_err:
                    rec_detail = f'could not record recovery mapping ({rec_err})'
                raise ValueError(
                    f'Receipt fallback cannot hard-link onto {out_sha_target} ({preflight_err}); '
                    f'prior receipt left untouched at {out_sha_target} and computed appcast sha256={written_sha} '
                    f'({rec_detail})'
                ) from preflight_err
            else:
                try:
                    os.unlink(probe_link)
                except OSError:
                    pass

            rec_name = str(out_sha_target.parent / f'.{out_sha_target.name}.displaced.{os.getpid()}.{time.time_ns()}.bak')
            rec_path = Path(rec_name)
            # Persist durable recovery mapping EXCLUSIVELY BEFORE displacing live receipt and bind
            # all later updates/retirement to this run's owned `(dev, ino)` & bytes (R60 B-F03)!
            owned_rec = _write_receipt_recovery_exclusive(rec_map_path, out_sha_target, {
                'status': 'displaced',
                'receipt_path': str(out_sha_target),
                'appcast_sha256': written_sha,
                'prior_sha256': prior_sha_text,
                'prior_dev_ino': prior_dev_ino_list,
                'displaced_path': rec_name,
            })
            def _restore_displaced_or_record(reason_label: str, exc_obj: BaseException) -> None:
                nonlocal owned_rec
                restored_loc = rec_name
                status_label = f'displaced-preserved-{reason_label}'
                try:
                    os.link(rec_name, str(out_sha_target))
                    _fsync_dir(out_sha_target.parent)
                    st_r = os.lstat(out_sha_target)
                    if snap['dev_ino'] is None or (st_r.st_dev, st_r.st_ino) == snap['dev_ino']:
                        try:
                            os.unlink(rec_name)
                        except OSError:
                            pass
                        restored_loc = str(out_sha_target)
                        status_label = f'restored-{reason_label}'
                except FileExistsError:
                    status_label = f'concurrent-occupant-{reason_label}'
                except OSError:
                    pass
                try:
                    owned_rec = _update_owned_receipt_recovery(rec_map_path, owned_rec, {
                        'status': status_label,
                        'receipt_path': str(out_sha_target),
                        'appcast_sha256': written_sha,
                        'prior_sha256': prior_sha_text,
                        'prior_dev_ino': prior_dev_ino_list,
                        'displaced_path': restored_loc,
                        'error': str(exc_obj),
                    })
                except ValueError:
                    pass
                raise ValueError(
                    f'Receipt fallback failed ({reason_label}: {exc_obj}); '
                    f'prior receipt preserved at {restored_loc}, computed appcast sha256={written_sha}, '
                    f'recovery mapping recorded at {rec_map_path}'
                ) from exc_obj

            os.rename(out_sha_target, rec_path)
            try:
                _fsync_dir(out_sha_target.parent)
            except OSError as sync_err:
                _restore_displaced_or_record('displaced-dir-sync-error', sync_err)

            try:
                disp_st = os.lstat(rec_path)
                disp_bytes = rec_path.read_bytes()
            except OSError as read_err:
                _restore_displaced_or_record('displaced-read-error', read_err)

            if (disp_st.st_dev, disp_st.st_ino) != snap['dev_ino'] or disp_bytes != snap['bytes']:
                try:
                    os.link(rec_name, str(out_sha_target))
                    _fsync_dir(out_sha_target.parent)
                    os.unlink(rec_name)
                    _retire_owned_receipt_recovery(rec_map_path, owned_rec)
                except OSError:
                    try:
                        owned_rec = _update_owned_receipt_recovery(rec_map_path, owned_rec, {
                            'status': 'concurrent-conflict-preserved',
                            'receipt_path': str(out_sha_target),
                            'appcast_sha256': written_sha,
                            'prior_sha256': prior_sha_text,
                            'prior_dev_ino': prior_dev_ino_list,
                            'displaced_path': rec_name,
                        })
                    except ValueError:
                        pass
                    raise ValueError(
                        f'Receipt conflict: {out_sha_target} changed concurrently '
                        f'(computed appcast sha256={written_sha}); competing file preserved at {rec_path} '
                        f'(recovery mapping: {rec_map_path})'
                    )
                raise ValueError(
                    f'Receipt conflict: {out_sha_target} was replaced concurrently after feed update '
                    f'(computed appcast sha256={written_sha}); restored competing file untouched'
                )
            try:
                os.link(tmp_name, str(out_sha_target))
            except FileExistsError:
                try:
                    os.unlink(rec_name)
                except OSError:
                    pass
                _retire_owned_receipt_recovery(rec_map_path, owned_rec)
                raise ValueError(
                    f'Receipt conflict: {out_sha_target} was recreated concurrently after feed update '
                    f'(computed appcast sha256={written_sha}); preserving competing file untouched'
                )
            except OSError as link_err:
                _restore_displaced_or_record('candidate-link-error', link_err)
            # R57 F-01: Durably fsync parent directory after final public receipt link BEFORE
            # removing backup/recovery mapping so an unresolved dir-sync retains recovery state.
            _fsync_dir(out_sha_target.parent)
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            try:
                os.unlink(rec_name)
            except OSError:
                pass
            _retire_owned_receipt_recovery(rec_map_path, owned_rec)
            _reconcile_prior_receipt_recovery(out_sha_target)
    finally:
        if not preserve_tmp and tmp_path.exists():
            try:
                if tmp_path.read_bytes() == payload_bytes:
                    os.unlink(tmp_name)
            except OSError:
                pass


def _mask_xml_comments(xml_text: str) -> str:
    """Replace XML comment bodies with same-length spaces so commented <item> examples never match (B10-28)."""
    return re.sub(r'<!--.*?-->', lambda m: ' ' * len(m.group(0)), xml_text, flags=re.S)


def _channel_item_identity(node: ET.Element):
    return (
        node.findtext(f'{{{SPARKLE}}}shortVersionString'),
        node.findtext(f'{{{SPARKLE}}}version'),
        node.findtext('title'),
    )


def _expand_span_across_real_ws(
    xml_text: str,
    start: int,
    end: int,
    *,
    include_leading_blank_lines: bool = False,
    include_trailing_line: bool = False,
) -> tuple[int, int]:
    """Expand a bare <item>...</item> span ONLY across actual whitespace in original `xml_text`
    (never across space-masked XML comments!), preserving adjacent comments verbatim (B13-42)."""
    s = start
    if include_leading_blank_lines:
        # Exact original-bytes equivalent of `(?:[ \t]*\r?\n)*[ \t]*`:
        # walk backwards over horizontal spaces/tabs and preceding newline-terminated whitespace,
        # stopping immediately at any non-whitespace character (including `>` of `<!-- keep -->`).
        while s > 0 and xml_text[s - 1] in (' ', '\t'):
            s -= 1
        while s > 0 and xml_text[s - 1] == '\n':
            prev = s - 1
            if prev > 0 and xml_text[prev - 1] == '\r':
                prev -= 1
            while prev > 0 and xml_text[prev - 1] in (' ', '\t'):
                prev -= 1
            s = prev
    else:
        while s > 0 and xml_text[s - 1] in (' ', '\t'):
            s -= 1

    e = end
    if include_trailing_line:
        probe = e
        while probe < len(xml_text) and xml_text[probe] in (' ', '\t'):
            probe += 1
        if probe < len(xml_text) and xml_text[probe] == '\r' and probe + 1 < len(xml_text) and xml_text[probe + 1] == '\n':
            e = probe + 2
        elif probe < len(xml_text) and xml_text[probe] == '\n':
            e = probe + 1
        else:
            e = probe
    return s, e


def _require_single_rss_channel(root: ET.Element, context: str = 'Appcast validation') -> ET.Element:
    """B27-18: Require an unqualified <rss> root element containing exactly one direct <channel>
    child so multi-channel feeds can never flatten unrelated items into one retention budget."""
    if root.tag != 'rss':
        raise ValueError(f'{context} failed: expected unqualified <rss> root element, got <{root.tag}>')
    channels = root.findall('./channel')
    if len(channels) != 1:
        raise ValueError(
            f'{context} failed: expected exactly 1 direct <channel> under <rss>, found {len(channels)}'
        )
    return channels[0]


def _locate_xml_structure_spans(raw_bytes: bytes):
    """B24-15, B26-14 & B27-18: Locate exact UTF-8 byte spans of real `./channel/item` children,
    `./channel/language`, and the real closing `</channel>` tag using `xml.parsers.expat`,
    enforcing an unqualified `<rss>` root with exactly one direct `<channel>`, and capturing exact
    inherited `xmlns`/`xmlns:*` declarations on `<rss>` and `<channel>`."""
    import xml.parsers.expat as expat

    parser = expat.ParserCreate()
    stack: list[str] = []
    item_starts: dict[int, int] = {}
    item_spans: list[tuple[int, int]] = []
    lang_start: int | None = None
    lang_spans: list[tuple[int, int]] = []
    channel_close_start: int | None = None
    channel_count = 0
    in_scope_ns: dict[str, str] = {}

    def _find_open_tag_close(start_idx: int) -> int:
        i = start_idx
        n = len(raw_bytes)
        quote = 0
        while i < n:
            b = raw_bytes[i]
            if quote:
                if b == quote:
                    quote = 0
            else:
                if b in (0x22, 0x27):
                    quote = b
                elif b == 0x3E:
                    return i
            i += 1
        raise ValueError(f'Malformed XML opening tag starting at byte offset {start_idx}')

    def _element_end_offset(start_idx: int, end_cb_idx: int) -> int:
        """B25-24: Return exact end byte offset for BOTH paired closing tags (`</tag>`) AND
        empty self-closing elements (`<language/>`, `<item/>`) where Expat's CurrentByteIndex
        in EndElementHandler already points immediately past `/>` (even when followed immediately
        by `</channel>`)."""
        open_gt = _find_open_tag_close(start_idx)
        if open_gt + 1 == end_cb_idx and open_gt > start_idx and raw_bytes[open_gt - 1:open_gt + 1] == b'/>':
            return end_cb_idx
        if raw_bytes[end_cb_idx:end_cb_idx + 2] == b'</':
            gt = raw_bytes.find(b'>', end_cb_idx)
            if gt < 0:
                raise ValueError('Malformed XML closing tag without >')
            return gt + 1
        raise ValueError(f'Unexpected XML element end boundary at byte offset {end_cb_idx}')

    def on_start(name, attrs):
        nonlocal lang_start, channel_count
        byte_idx = parser.CurrentByteIndex
        if stack == []:
            if name != 'rss':
                raise ValueError(f'Invalid appcast root element: expected <rss>, got <{name}>')
            for k, v in attrs.items():
                if k == 'xmlns' or k.startswith('xmlns:'):
                    in_scope_ns[k] = v
        elif stack == ['rss'] and name == 'channel':
            channel_count += 1
            if channel_count > 1:
                raise ValueError('Ambiguous appcast structure: multiple direct <channel> elements under <rss>')
            for k, v in attrs.items():
                if k == 'xmlns' or k.startswith('xmlns:'):
                    in_scope_ns[k] = v
        if stack == ['rss', 'channel'] and name == 'item':
            item_starts[len(stack)] = byte_idx
        elif stack == ['rss', 'channel'] and name == 'language':
            lang_start = byte_idx
        stack.append(name)

    def on_end(name):
        nonlocal lang_start, channel_close_start
        byte_idx = parser.CurrentByteIndex
        stack.pop()
        if stack == ['rss', 'channel'] and name == 'item':
            s = item_starts.pop(len(stack))
            e = _element_end_offset(s, byte_idx)
            item_spans.append((s, e))
        elif stack == ['rss', 'channel'] and name == 'language' and lang_start is not None:
            e = _element_end_offset(lang_start, byte_idx)
            lang_spans.append((lang_start, e))
            lang_start = None
        elif stack == ['rss'] and name == 'channel':
            channel_close_start = byte_idx

    parser.StartElementHandler = on_start
    parser.EndElementHandler = on_end
    parser.Parse(raw_bytes, True)
    if channel_count != 1:
        raise ValueError(f'Invalid appcast structure: expected exactly 1 direct <channel> under <rss>, found {channel_count}')
    return item_spans, lang_spans, channel_close_start, in_scope_ns


def _format_ns_wrapper_attrs(in_scope_ns: dict[str, str]) -> str:
    merged = dict(in_scope_ns)
    if 'xmlns:sparkle' not in merged:
        merged['xmlns:sparkle'] = SPARKLE
    return ' '.join(f'{k}={quoteattr(v)}' for k, v in sorted(merged.items()))


def _bytes_to_char_offset(raw_bytes: bytes, byte_idx: int) -> int:
    return len(raw_bytes[:byte_idx].decode('utf-8'))


def _find_verified_channel_item_spans(xml_text: str, *, include_ws: bool = False):
    """Locate exact (start, end) character spans of real `./channel/item` children via Expat byte
    offsets, expanding only over actual original whitespace and carrying exact in-scope namespace
    bindings from `<rss>`/`<channel>` so inherited namespaces (e.g. `xmlns:dc` or alternate Sparkle
    prefixes) are preserved byte-for-byte (B10-28, B13-42, B24-15, B26-14)."""
    raw_bytes = xml_text.encode('utf-8')
    root = ET.fromstring(raw_bytes)
    channel = _require_single_rss_channel(root, context='Appcast item span lookup')
    channel_items = channel.findall('item')
    byte_spans, _, _, in_scope_ns = _locate_xml_structure_spans(raw_bytes)
    if len(byte_spans) != len(channel_items):
        raise ValueError(
            f'Ambiguous appcast item boundaries (Expat located {len(byte_spans)}, XML channel has {len(channel_items)} items)'
        )
    ns_attrs = _format_ns_wrapper_attrs(in_scope_ns)
    spans = []
    identities = []
    for idx, ((bs, be), xml_node) in enumerate(zip(byte_spans, channel_items)):
        cs = _bytes_to_char_offset(raw_bytes, bs)
        ce = _bytes_to_char_offset(raw_bytes, be)
        raw_slice = xml_text[cs:ce]
        parsed = ET.fromstring(f'<rss {ns_attrs}>{raw_slice}</rss>')
        if len(parsed) != 1 or parsed[0].tag != 'item':
            raise ValueError(f'Ambiguous appcast item block at index {idx}')
        expected_id = _channel_item_identity(xml_node)
        actual_id = _channel_item_identity(parsed[0])
        if actual_id != expected_id:
            raise ValueError(f'Appcast item boundary identity mismatch at index {idx}: {actual_id!r} != {expected_id!r}')
        identities.append(expected_id)
        if include_ws:
            # Expand across real horizontal spaces + trailing newline ONLY when not followed on the
            # same line by a comment/tag (avoid swallowing same-line adjacent comments!).
            s = cs
            ws_s = s
            while ws_s > 0 and xml_text[ws_s - 1] in (' ', '\t'):
                ws_s -= 1
            if ws_s == 0 or xml_text[ws_s - 1] == '\n':
                s = ws_s
            e = ce
            ws_e = e
            while ws_e < len(xml_text) and xml_text[ws_e] in (' ', '\t'):
                ws_e += 1
            if ws_e < len(xml_text) and xml_text[ws_e] == '\r' and ws_e + 1 < len(xml_text) and xml_text[ws_e + 1] == '\n':
                if s == 0 or xml_text[s - 1] == '\n':
                    e = ws_e + 2
            elif ws_e < len(xml_text) and xml_text[ws_e] == '\n':
                if s == 0 or xml_text[s - 1] == '\n':
                    e = ws_e + 1
            spans.append((s, e))
        else:
            spans.append((cs, ce))
    return spans, identities


def prune_items(xml_text, max_items):
    # B27-18: Always validate single unqualified <rss>/<channel> structure even when pruning is a no-op!
    _require_single_rss_channel(ET.fromstring(xml_text.encode('utf-8')), context='Appcast prune')
    if max_items is None or max_items <= 0:
        return xml_text
    spans, identities = _find_verified_channel_item_spans(xml_text, include_ws=True)
    expected_count = min(len(spans), max_items)
    if len(spans) <= max_items:
        # B24-15: Preserve feed bytes verbatim when no items are removed!
        return xml_text
    kept = []
    pos = 0
    for idx, (s, e) in enumerate(spans):
        kept.append(xml_text[pos:s])
        if idx < max_items:
            kept.append(xml_text[s:e])
        pos = e
    kept.append(xml_text[pos:])
    xml_text = ''.join(kept)
    eol = '\r\n' if '\r\n' in xml_text else '\n'
    # B24-15: Collapse trailing blank lines ONLY immediately before the REAL closing `</channel>`
    # tag (located via Expat) so textual `</channel>` inside CDATA is NEVER rewritten!
    raw_after = xml_text.encode('utf-8')
    _, _, chan_close_byte, _ = _locate_xml_structure_spans(raw_after)
    if chan_close_byte is not None:
        chan_close_char = _bytes_to_char_offset(raw_after, chan_close_byte)
        prefix = xml_text[:chan_close_char]
        suffix = xml_text[chan_close_char:]
        # Walk backwards across horizontal indent of `</channel>` and preceding blank lines.
        indent_start = len(prefix)
        while indent_start > 0 and prefix[indent_start - 1] in (' ', '\t'):
            indent_start -= 1
        indent = prefix[indent_start:]
        before_indent = prefix[:indent_start]
        collapsed_before = re.sub(r'(?:[ \t]*\r?\n){2,}\Z', eol, before_indent)
        pruned = collapsed_before + indent + suffix
    else:
        pruned = xml_text
    after_root = ET.fromstring(pruned)
    after_ids = [_channel_item_identity(node) for node in after_root.findall('./channel/item')]
    if len(after_ids) != expected_count or after_ids != identities[:expected_count]:
        raise ValueError(
            f'Appcast prune verification failed: expected {expected_count} retained items {identities[:expected_count]!r}, got {after_ids!r}'
        )
    return pruned


def _normalized_short_version(node: ET.Element) -> str:
    """Canonical shortVersionString reader (B16-08, B23-20): inspects BOTH item-level
    <sparkle:shortVersionString> elements AND legacy <enclosure sparkle:shortVersionString="...">
    attributes, rejecting multiple shortVersionString elements, nested children/attributes, or
    contradictory element vs enclosure values!"""
    short_tag = f'{{{SPARKLE}}}shortVersionString'
    elems = node.findall(short_tag)
    if len(elems) > 1:
        raise ValueError(f'Appcast <item> contains duplicate <sparkle:shortVersionString> elements ({len(elems)})')
    candidates: list[str] = []
    for elem in elems:
        if list(elem):
            raise ValueError('Appcast <item> <sparkle:shortVersionString> contains nested XML children')
        if elem.attrib:
            raise ValueError(
                f'Appcast <item> <sparkle:shortVersionString> contains unexpected attributes: {sorted(elem.attrib.keys())!r}'
            )
        candidates.append((elem.text or '').strip())
    enclosures = node.findall('enclosure')
    if len(enclosures) > 1:
        raise ValueError(f'Appcast <item> contains multiple <enclosure> elements ({len(enclosures)})')
    for enc in enclosures:
        if short_tag in enc.attrib:
            candidates.append((enc.attrib[short_tag] or '').strip())
    if not candidates:
        return ''
    unique = set(candidates)
    if len(unique) > 1:
        raise ValueError(f'Appcast <item> has conflicting sparkle:shortVersionString values: {candidates!r}')
    val = next(iter(unique))
    if not val:
        raise ValueError('Appcast <item> has empty sparkle:shortVersionString')
    return val


def _extract_item_blocks(xml_text: str):
    """B25-20, B26-14, B27-18 & B27-41: Extract channel items with exact bare spans and structural
    seam offsets (`lang_end`, `chan_close`) under a single validated `<rss>/<channel>` root."""
    raw_bytes = xml_text.encode('utf-8')
    root = ET.fromstring(raw_bytes)
    channel = _require_single_rss_channel(root, context='Appcast structure extraction')
    doc_items = channel.findall('item')
    bare_spans, _ = _find_verified_channel_item_spans(xml_text, include_ws=False)
    items = []
    for (s, e), node in zip(bare_spans, doc_items):
        raw = xml_text[s:e]
        items.append((_normalized_short_version(node), raw, s, e))
    _, lang_byte_spans, channel_close_byte, _ = _locate_xml_structure_spans(raw_bytes)
    lang_end = _bytes_to_char_offset(raw_bytes, lang_byte_spans[0][1]) if len(lang_byte_spans) == 1 else None
    chan_close = _bytes_to_char_offset(raw_bytes, channel_close_byte) if channel_close_byte is not None else None
    return (lang_end, chan_close), items


def _slot_segments_match(a_segs: list[str], b_segs: list[str]) -> bool:
    """B27-41: Compare two anchored gap segment lists in O(N), permitting `[ \\t\\r\\n]` differences
    strictly at authorized seam boundaries (where target/pruned items, `lang_end`, or `chan_close`
    split the slot) while verifying all untouched non-item text and interior whitespace verbatim."""
    ws = (' ', '\t', '\r', '\n')
    ai, ap = 0, 0
    bi, bp = 0, 0
    na, nb = len(a_segs), len(b_segs)

    def _skip_ws_a():
        nonlocal ai, ap
        while ai < na and ap < len(a_segs[ai]) and a_segs[ai][ap] in ws:
            ap += 1

    def _skip_ws_b():
        nonlocal bi, bp
        while bi < nb and bp < len(b_segs[bi]) and b_segs[bi][bp] in ws:
            bp += 1

    while ai < na or bi < nb:
        a_done = ai >= na
        b_done = bi >= nb
        if a_done:
            _skip_ws_b()
            if bi < nb and bp >= len(b_segs[bi]):
                bi += 1
                bp = 0
                continue
            return False
        if b_done:
            _skip_ws_a()
            if ai < na and ap >= len(a_segs[ai]):
                ai += 1
                ap = 0
                continue
            return False
        if ap >= len(a_segs[ai]):
            ai += 1
            ap = 0
            _skip_ws_b()
            continue
        if bp >= len(b_segs[bi]):
            bi += 1
            bp = 0
            _skip_ws_a()
            continue
        if a_segs[ai][ap] != b_segs[bi][bp]:
            return False
        ap += 1
        bp += 1
    return True


def _build_anchored_slot_segments(
    xml_text: str,
    items: list[tuple[str, str, int, int]],
    retained_indices: set[int],
    lang_end: int | None,
    chan_close: int | None,
) -> list[list[str]]:
    """Partition the item region `(lang_end .. chan_close)` of `xml_text` into
    `len(retained_indices) + 1` anchored gap slots separated by retained historical items,
    splitting each slot ONLY at excluded (target/pruned) item spans so whitespace differences are
    permitted exclusively at item boundaries while pre-`lang_end` and post-`chan_close` regions
    are compared byte-for-byte in `verify_baseline_diff` (B27-41, B28-16)."""
    region_start = lang_end if lang_end is not None else 0
    region_end = chan_close if chan_close is not None else len(xml_text)
    ordered_retained = sorted(retained_indices)
    slot_bounds: list[tuple[int, int]] = []
    prev_end = region_start
    for idx in ordered_retained:
        _, _, s, e = items[idx]
        slot_bounds.append((prev_end, s))
        prev_end = e
    slot_bounds.append((prev_end, region_end))

    excluded_spans = [
        (s, e) for idx, (_, _, s, e) in enumerate(items) if idx not in retained_indices
    ]
    ws_chars = ' \t\r\n'
    slots: list[list[str]] = []
    for sl_s, sl_e in slot_bounds:
        pieces: list[tuple[int, int]] = []
        cursor = sl_s
        for es, ee in excluded_spans:
            if es >= sl_s and ee <= sl_e:
                pieces.append((cursor, es))
                cursor = ee
        pieces.append((cursor, sl_e))

        segs: list[str] = []
        for ps, pe in pieces:
            chunk = xml_text[ps:pe].strip(ws_chars)
            if chunk:
                segs.append(chunk)
        slots.append(segs)
    return slots


def validate_historical_item_build(node: ET.Element, idx: int) -> int | None:
    """Shared strict historical appcast <item> build validator (B14-05, B15-12):
    Enumerates ALL direct <sparkle:version> elements and <enclosure> attributes, rejects duplicate
    <sparkle:version> elements, nested child markup, unexpected attributes, non-decimal values, or
    conflicting builds across elements/attributes."""
    ns = {'s': SPARKLE}
    sparkle_ver_attr = f'{{{SPARKLE}}}version'
    enclosures = node.findall('enclosure')
    if len(enclosures) > 1:
        raise ValueError(f'Historical appcast item #{idx} contains multiple <enclosure> elements ({len(enclosures)})')
    ver_elems = node.findall('s:version', namespaces=ns)
    if len(ver_elems) > 1:
        raise ValueError(f'Historical appcast item #{idx} contains duplicate <sparkle:version> elements ({len(ver_elems)})')
    raw_candidates = []
    for ve in ver_elems:
        if list(ve):
            raise ValueError(f'Historical appcast item #{idx} <sparkle:version> contains nested XML children')
        if ve.attrib:
            raise ValueError(f'Historical appcast item #{idx} <sparkle:version> contains unexpected attributes: {sorted(ve.attrib.keys())!r}')
        raw_candidates.append(ve.text or '')
    for enc in enclosures:
        if sparkle_ver_attr in enc.attrib:
            raw_candidates.append(enc.attrib[sparkle_ver_attr])
    if not raw_candidates:
        return None
    parsed = set()
    for raw_val in raw_candidates:
        trimmed = raw_val.strip()
        if not re.fullmatch(r'[0-9]+', trimmed):
            raise ValueError(f'Historical appcast item #{idx} has invalid sparkle:version ({raw_val!r})')
        parsed.add(int(trimmed))
    if len(parsed) != 1:
        raise ValueError(f'Historical appcast item #{idx} has conflicting sparkle:version values ({raw_candidates!r})')
    return next(iter(parsed))


def validate_managed_item_element(
    node: ET.Element,
    target_version: str,
    *,
    expected_enclosure_url: str | None = None,
    expected_enclosure_length: int | None = None,
    expected_build: str | None = None,
    expected_link: str | None = None,
) -> None:
    """Shared strict appcast <item> validator (B7-10, B12-18, B13-21, B20-02):
    Enforces allowed direct child tags, leaf-only scalar elements (ZERO nested XML children inside
    description/version/title/etc.), strictly empty <enclosure>, whitespace-only structural text/tails,
    AND exact presence of ALL mandatory Sparkle delivery fields (including <enclosure> url/length/type/edSignature)."""
    ns = {'s': SPARKLE}
    if node.attrib:
        raise ValueError(f'Target appcast <item> for {target_version} contains unexpected attributes: {sorted(node.attrib.keys())!r}')
    if (node.text or '').strip():
        raise ValueError(f'Target appcast <item> for {target_version} contains unexpected text outside child elements')
    allowed_child_tags = {
        'title',
        'link',
        'pubDate',
        'description',
        f'{{{SPARKLE}}}version',
        f'{{{SPARKLE}}}shortVersionString',
        f'{{{SPARKLE}}}minimumSystemVersion',
        'enclosure',
    }
    for child in list(node):
        if child.tag not in allowed_child_tags:
            raise ValueError(
                f'Target appcast item for {target_version} contains unexpected/delivery-restricting element <{child.tag}>'
            )
        if (child.tail or '').strip():
            raise ValueError(
                f'Target appcast item for {target_version} contains unexpected trailing text after <{child.tag}>'
            )
        if list(child):
            raise ValueError(
                f'Target appcast item <{child.tag}> for {target_version} must be a leaf element without nested XML children'
            )
        if child.tag == 'enclosure':
            if (child.text or '').strip():
                raise ValueError(
                    f'Target appcast item <enclosure> for {target_version} must be empty without inner text'
                )
        elif child.attrib:
            raise ValueError(
                f'Target appcast item <{child.tag}> for {target_version} contains unexpected attributes: {sorted(child.attrib.keys())!r}'
            )
    for tag, use_ns in (
        ('title', False),
        ('link', False),
        ('pubDate', False),
        ('description', False),
        ('s:version', True),
        ('s:shortVersionString', True),
        ('s:minimumSystemVersion', True),
        ('enclosure', False),
    ):
        found = node.findall(tag, namespaces=ns) if use_ns else node.findall(tag)
        if len(found) == 0:
            raise ValueError(f'Target appcast item for {target_version} is missing required <{tag}> element')
        if len(found) > 1:
            raise ValueError(f'Target appcast item for {target_version} contains duplicate <{tag}> elements ({len(found)})')
    sv = node.findall('s:shortVersionString', namespaces=ns)
    if (sv[0].text or '').strip() != target_version:
        raise ValueError(f'Target appcast item shortVersionString mismatch for {target_version}')
    ver_text = (node.findall('s:version', namespaces=ns)[0].text or '').strip()
    if not re.fullmatch(r'[0-9]+', ver_text):
        raise ValueError(f'Target appcast item <sparkle:version> must be a decimal build number (got {ver_text!r})')
    if expected_build is not None and ver_text != str(expected_build).strip():
        raise ValueError(f'Target appcast item <sparkle:version> mismatch: expected {expected_build!r}, got {ver_text!r}')
    titles = node.findall('title')
    if (titles[0].text or '').strip() != f'Version {target_version}':
        raise ValueError(f'Target appcast item title must be "Version {target_version}" (got {(titles[0].text or "")!r})')
    link_text = (node.findall('link')[0].text or '').strip()
    if not link_text:
        raise ValueError(f'Target appcast item <link> for {target_version} must be non-empty')
    if expected_link is not None and link_text != expected_link:
        raise ValueError(f'Target appcast item <link> mismatch: expected {expected_link!r}, got {link_text!r}')
    pub_date_text = (node.findall('pubDate')[0].text or '').strip()
    if not _RFC2822_ENGLISH_RE.match(pub_date_text):
        raise ValueError(f'Target appcast item <pubDate> for {target_version} is invalid RFC 2822 date ({pub_date_text!r})')
    try:
        email.utils.parsedate_to_datetime(pub_date_text)
    except Exception as exc:
        raise ValueError(f'Target appcast item <pubDate> for {target_version} failed date parsing ({pub_date_text!r}): {exc}')
    desc_text = (node.findall('description')[0].text or '').strip()
    if not desc_text:
        raise ValueError(f'Target appcast item <description> for {target_version} must be non-empty')
    min_sys = node.findall('s:minimumSystemVersion', namespaces=ns)
    if (min_sys[0].text or '').strip() != '11.0':
        raise ValueError(f'Target appcast item minimumSystemVersion must be 11.0 (got {(min_sys[0].text or "")!r})')
    enc = node.findall('enclosure')[0]
    sig_attr = f'{{{SPARKLE}}}edSignature'
    required_enc_attrs = {'url', 'length', 'type', sig_attr}
    actual_enc_attrs = set(enc.attrib.keys())
    extra_enc_attrs = sorted(actual_enc_attrs - required_enc_attrs)
    if extra_enc_attrs:
        raise ValueError(f'Target appcast item <enclosure> for {target_version} contains unexpected attributes: {extra_enc_attrs!r}')
    missing_enc_attrs = sorted(required_enc_attrs - actual_enc_attrs)
    if missing_enc_attrs:
        raise ValueError(f'Target appcast item <enclosure> for {target_version} is missing required attributes: {missing_enc_attrs!r}')
    enc_url = (enc.get('url') or '').strip()
    if not enc_url:
        raise ValueError(f'Target appcast item <enclosure> url for {target_version} must be non-empty')
    if expected_enclosure_url is not None and enc_url != expected_enclosure_url:
        raise ValueError(f'Target appcast item <enclosure> url mismatch: expected {expected_enclosure_url!r}, got {enc_url!r}')
    enc_len = (enc.get('length') or '').strip()
    if not re.fullmatch(r'[1-9][0-9]*', enc_len):
        raise ValueError(f'Target appcast item <enclosure> length for {target_version} must be a positive integer (got {enc_len!r})')
    if expected_enclosure_length is not None and int(enc_len) != int(expected_enclosure_length):
        raise ValueError(
            f'Target appcast item <enclosure> length mismatch: expected {expected_enclosure_length}, got {enc_len}'
        )
    enc_type = enc.get('type')
    if enc_type != 'application/octet-stream':
        raise ValueError(f'Target appcast item enclosure MIME type must be application/octet-stream (got {enc_type!r})')
    enc_sig = (enc.get(sig_attr) or '').strip()
    if not enc_sig:
        raise ValueError(f'Target appcast item <enclosure> sparkle:edSignature for {target_version} must be non-empty')


def _validate_managed_target_item(
    raw_item: str,
    target_version: str,
    *,
    expected_enclosure_url: str | None = None,
    expected_enclosure_length: int | None = None,
    expected_build: str | None = None,
    expected_link: str | None = None,
    parsed_node: ET.Element | None = None,
) -> None:
    node = parsed_node if parsed_node is not None else ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw_item}</rss>')[0]
    validate_managed_item_element(
        node,
        target_version,
        expected_enclosure_url=expected_enclosure_url,
        expected_enclosure_length=expected_enclosure_length,
        expected_build=expected_build,
        expected_link=expected_link,
    )


def validate_feed_uniqueness(root: ET.Element, context: str = 'appcast validation') -> None:
    """B22-30 & B27-18: Enforce single `<rss>/<channel>` structure and feed-wide uniqueness of
    normalized shortVersionString and strict integer Sparkle build numbers across ALL channel items!"""
    channel = _require_single_rss_channel(root, context=context)
    seen_versions: set[str] = set()
    seen_builds: set[int] = set()
    for idx, node in enumerate(channel.findall('item'), start=1):
        nv = _normalized_short_version(node)
        if nv:
            if nv in seen_versions:
                raise ValueError(f'{context} failed: duplicate normalized version {nv!r}')
            seen_versions.add(nv)
        build_val = validate_historical_item_build(node, idx)
        if build_val is not None:
            if build_val in seen_builds:
                raise ValueError(f'{context} failed: duplicate build number {build_val}')
            seen_builds.add(build_val)


def _verify_baseline_diff_texts(
    curr_text: str,
    base_text: str,
    target_version: str,
    max_items: int = DEFAULT_MAX_ITEMS,
    require_target: bool = False,
    *,
    expected_enclosure_url: str | None = None,
    expected_enclosure_length: int | None = None,
    expected_build: str | None = None,
    expected_link: str | None = None,
) -> None:
    """In-memory baseline diff validator shared by `verify_baseline_diff` and prospective pre-publish
    checks in `write_item` (B20-02, B22-30, B33-32)."""
    curr_root = ET.fromstring(curr_text)
    validate_feed_uniqueness(curr_root, context='Appcast baseline verification')
    base_root = ET.fromstring(base_text)
    _require_single_rss_channel(base_root, context='Appcast baseline verification')
    (base_lang_end, base_chan_close), base_items = _extract_item_blocks(base_text)
    (curr_lang_end, curr_chan_close), curr_items = _extract_item_blocks(curr_text)
    curr_targets = [raw for ver, raw, _, _ in curr_items if ver == target_version]
    curr_target_nodes = [
        n for n in curr_root.findall('./channel/item')
        if _normalized_short_version(n) == target_version
    ]
    if require_target and len(curr_targets) != 1:
        raise ValueError(f'Expected exactly 1 appcast item for target version {target_version} (found {len(curr_targets)})')
    if len(curr_targets) == 1:
        _validate_managed_target_item(
            curr_targets[0],
            target_version,
            expected_enclosure_url=expected_enclosure_url,
            expected_enclosure_length=expected_enclosure_length,
            expected_build=expected_build,
            expected_link=expected_link,
            parsed_node=curr_target_nodes[0] if len(curr_target_nodes) == 1 else None,
        )
    if base_text == curr_text:
        return

    if len(curr_targets) > 1:
        raise ValueError(f'Multiple appcast items found for target version {target_version}')

    base_other_indices = [idx for idx, (ver, _, _, _) in enumerate(base_items) if ver != target_version]
    curr_other_indices = [idx for idx, (ver, _, _, _) in enumerate(curr_items) if ver != target_version]
    base_others = [base_items[idx][1] for idx in base_other_indices]
    curr_others = [curr_items[idx][1] for idx in curr_other_indices]

    expected_other_count = len(base_others)
    if max_items and max_items > 0:
        limit_for_others = max(0, max_items - len(curr_targets))
        expected_other_count = min(expected_other_count, limit_for_others)

    if curr_others != base_others[:len(curr_others)] or len(curr_others) not in (len(base_others), expected_other_count):
        raise ValueError('Unexpected edits to unrelated historical items in appcast.xml')

    if base_lang_end is None or curr_lang_end is None or base_text[:base_lang_end] != curr_text[:curr_lang_end]:
        raise ValueError('Unexpected edits to XML/channel header before </language> in appcast.xml')
    if base_chan_close is None or curr_chan_close is None or base_text[base_chan_close:] != curr_text[curr_chan_close:]:
        raise ValueError('Unexpected edits or trailing bytes at/after </channel> and </rss> in appcast.xml')

    retained_base_set = set(base_other_indices[:len(curr_others)])
    retained_curr_set = set(curr_other_indices)
    base_slots = _build_anchored_slot_segments(
        base_text, base_items, retained_base_set, base_lang_end, base_chan_close
    )
    curr_slots = _build_anchored_slot_segments(
        curr_text, curr_items, retained_curr_set, curr_lang_end, curr_chan_close
    )
    if len(base_slots) != len(curr_slots) or any(
        not _slot_segments_match(bs, cs) for bs, cs in zip(base_slots, curr_slots)
    ):
        raise ValueError('Unexpected edits or reordered channel metadata/comments outside <item> entries in appcast.xml')


def _require_clean_single_item_xml(item_text: str, ns_attrs: str) -> ET.Element:
    """B33-32: Parse `item_text` wrapped in `<rss ...>` with Expat AND ElementTree, locate the
    exact `<item>...</item>` span, and reject any leading/trailing text, comments, or processing
    instructions outside that single `<item>` element (XML whitespace only)."""
    prefix = f'<rss {ns_attrs}>'
    suffix = '</rss>'
    wrapped_str = f'{prefix}{item_text}{suffix}'
    wrapped_bytes = wrapped_str.encode('utf-8')
    prefix_bytes_len = len(prefix.encode('utf-8'))
    suffix_start_bytes = len(wrapped_bytes) - len(suffix.encode('utf-8'))

    incoming = ET.fromstring(wrapped_bytes)
    if len(incoming) != 1 or incoming[0].tag != 'item':
        raise ValueError('Expected exactly one release item')
    if (incoming.text or '').strip(' \t\r\n') != '' or (incoming[0].tail or '').strip(' \t\r\n') != '':
        raise ValueError('Unexpected non-whitespace text outside <item>...</item>')

    parser = xml.parsers.expat.ParserCreate(namespace_separator=' ')
    depth = 0
    item_spans: list[tuple[int, int]] = []
    open_start: int | None = None

    def _start(name, _attrs):
        nonlocal depth, open_start
        depth += 1
        if depth == 2 and name == 'item':
            open_start = parser.CurrentByteIndex

    def _end(name):
        nonlocal depth, open_start
        if depth == 2 and name == 'item' and open_start is not None:
            close_start = parser.CurrentByteIndex
            close_gt = wrapped_bytes.find(b'>', close_start)
            if close_gt < 0:
                raise ValueError('Malformed </item> closing tag')
            item_spans.append((open_start, close_gt + 1))
            open_start = None
        depth -= 1

    parser.StartElementHandler = _start
    parser.EndElementHandler = _end
    parser.Parse(wrapped_bytes, True)

    if len(item_spans) != 1:
        raise ValueError(f'Expected exactly one <item> span in input (found {len(item_spans)})')
    item_s, item_e = item_spans[0]
    before_bytes = wrapped_bytes[prefix_bytes_len:item_s]
    after_bytes = wrapped_bytes[item_e:suffix_start_bytes]
    if before_bytes.strip(b' \t\r\n') or after_bytes.strip(b' \t\r\n'):
        raise ValueError(
            'Unexpected non-whitespace content (such as text, comments, or logs) outside <item>...</item>'
        )
    return incoming[0]


def verify_baseline_diff(
    current_path: Path,
    baseline_path: Path,
    target_version: str,
    max_items: int = DEFAULT_MAX_ITEMS,
    require_target: bool = False,
    *,
    expected_sha256: str | None = None,
    expected_enclosure_url: str | None = None,
    expected_enclosure_length: int | None = None,
    expected_build: str | None = None,
    expected_link: str | None = None,
) -> None:
    """Verify current_path differs from baseline_path ONLY by target_version and optional retention pruning,
    under the shared appcast lock and bound to exact expected digest/artifact fields when supplied (B20-02, B22-30)."""
    with _appcast_lock(current_path):
        curr_bytes = current_path.read_bytes()
        if expected_sha256 is not None:
            actual_sha = hashlib.sha256(curr_bytes).hexdigest()
            if actual_sha != expected_sha256:
                raise ValueError(
                    f'appcast.xml bytes diverged from locked generation digest '
                    f'(expected {expected_sha256[:12]}, got {actual_sha[:12]})'
                )
        base_text = _read_exact_text(baseline_path)
        curr_text = curr_bytes.decode('utf-8')
        _verify_baseline_diff_texts(
            curr_text,
            base_text,
            target_version,
            max_items=max_items,
            require_target=require_target,
            expected_enclosure_url=expected_enclosure_url,
            expected_enclosure_length=expected_enclosure_length,
            expected_build=expected_build,
            expected_link=expected_link,
        )


def write_item(
    path,
    version,
    item,
    max_items=DEFAULT_MAX_ITEMS,
    expected_input_sha256=None,
    output_sha256_file: Path | None = None,
):
    out_sha_target = output_sha256_file
    if out_sha_target is None:
        env_out = os.environ.get('APPCAST_DIGEST_OUT', '').strip()
        if env_out:
            out_sha_target = Path(env_out)
    # B21-13 & B25-23: Snapshot & validate digest output BEFORE locking and re-verify under lock
    # before publishing so a competing file saved during lock wait or barrier is NEVER overwritten!
    receipt_snap = _snapshot_digest_output(path, out_sha_target)
    with _appcast_lock(path):
        _verify_digest_snapshot_unchanged(path, out_sha_target, receipt_snap)
        raw_bytes = path.read_bytes()
        if expected_input_sha256 is not None:
            actual_in_sha = hashlib.sha256(raw_bytes).hexdigest()
            if actual_in_sha != expected_input_sha256:
                raise ValueError(
                    f'Stale appcast.xml input detected under lock '
                    f'(expected {expected_input_sha256[:12]}, got {actual_in_sha[:12]}); refusing overwrite'
                )
        original = raw_bytes.decode('utf-8')
        _maybe_test_barrier('write')
        _verify_digest_snapshot_unchanged(path, out_sha_target, receipt_snap)
        eol = '\r\n' if '\r\n' in original else '\n'
        item_clean = item.strip('\r\n')
        if eol == '\r\n':
            item_clean = item_clean.replace('\r\n', '\n').replace('\n', '\r\n')
        root = ET.fromstring(original)
        _require_single_rss_channel(root, context='Appcast write')
        _, _, _, orig_ns = _locate_xml_structure_spans(raw_bytes)
        incoming_item = _require_clean_single_item_xml(item_clean, _format_ns_wrapper_attrs(orig_ns))
        version_tag = f'{{{SPARKLE}}}shortVersionString'
        version_norm = str(version).strip()
        if _normalized_short_version(incoming_item) != version_norm or incoming_item.findtext(version_tag) != version_norm:
            raise ValueError('Release item version mismatch')
        # B21-14: Validate EVERY mandatory Sparkle delivery field (build, title, link, pubDate,
        # description, minimumSystemVersion, enclosure) on the incoming managed item BEFORE mutating!
        validate_managed_item_element(incoming_item, version_norm)
        bare_spans, _ = _find_verified_channel_item_spans(original, include_ws=False)
        existing_nodes = root.findall('./channel/item')

        # Preserve all unrelated bytes (including exact CRLF/LF line endings, inherited XML
        # namespaces, and adjacent XML comments!), expanding removal bounds ONLY across actual
        # original whitespace and matching normalized shortVersionString using already-parsed nodes
        # (B9-73, B10-28, B13-42, B16-08, B26-14).
        rebuilt = []
        pos = 0
        for (bare_s, bare_e), node in zip(bare_spans, existing_nodes):
            if _normalized_short_version(node) == version_norm:
                # Expand strictly over real original leading whitespace/blank lines, never over adjacent comments!
                rem_s, rem_e = _expand_span_across_real_ws(
                    original, bare_s, bare_e, include_leading_blank_lines=True, include_trailing_line=False
                )
                rem_s = max(pos, rem_s)
                rebuilt.append(original[pos:rem_s])
                pos = rem_e
            else:
                rebuilt.append(original[pos:bare_e])
                pos = bare_e
        rebuilt.append(original[pos:])
        updated = ''.join(rebuilt)
        # Locate the real `./channel/language` element using Expat offsets so neither commented
        # examples nor CDATA text can ever absorb the inserted item (B11-14, B24-15).
        updated_bytes = updated.encode('utf-8')
        updated_root = ET.fromstring(updated_bytes)
        channel_langs = updated_root.findall('./channel/language')
        _, lang_byte_spans, _, _ = _locate_xml_structure_spans(updated_bytes)
        if len(channel_langs) != 1 or len(lang_byte_spans) != 1:
            raise ValueError(
                f'Ambiguous or missing appcast language insertion point '
                f'(XML channel languages={len(channel_langs)}, Expat matches={len(lang_byte_spans)})'
            )
        lang_end = _bytes_to_char_offset(updated_bytes, lang_byte_spans[0][1])
        updated = updated[:lang_end] + eol + eol + item_clean + updated[lang_end:]
        updated = prune_items(updated, max_items)
        # Validate parsed XML AND require exactly one active channel item with normalized version match
        # plus unique normalized shortVersionString and build numbers across the resulting feed (B11-14, B16-08).
        final_root = ET.fromstring(updated)
        expected_identity = _channel_item_identity(incoming_item)
        final_items = final_root.findall('./channel/item')
        final_matching_nodes = [
            node for node in final_items
            if _normalized_short_version(node) == version_norm
        ]
        final_matching = [_channel_item_identity(node) for node in final_matching_nodes]
        if final_matching != [expected_identity] or len(final_matching_nodes) != 1:
            raise ValueError(
                f'Appcast write verification failed: expected single active item {expected_identity!r}, '
                f'found {final_matching!r}'
            )
        # B21-14, B22-30 & B33-32: Re-verify final parsed target item, feed-wide uniqueness, AND
        # the full prospective baseline diff in memory BEFORE touching `appcast.xml` on disk!
        validate_managed_item_element(final_matching_nodes[0], version_norm)
        validate_feed_uniqueness(final_root, context='Appcast write verification')
        _verify_baseline_diff_texts(
            updated,
            original,
            version_norm,
            max_items=max_items,
            require_target=True,
        )
        _verify_digest_snapshot_unchanged(path, out_sha_target, receipt_snap)
        _atomic_publish_checked_appcast(path, updated, raw_bytes)
        if out_sha_target is not None:
            written_sha = hashlib.sha256(updated.encode('utf-8')).hexdigest()
            _atomic_publish_checked_digest(out_sha_target, written_sha, receipt_snap)


def prune_file(
    path,
    max_items=DEFAULT_MAX_ITEMS,
    expected_input_sha256=None,
    output_sha256_file: Path | None = None,
):
    # B24-16, B25-21, B25-23: Snapshot & validate digest receipt before locking, enforce feed-wide
    # Sparkle build/version uniqueness under lock before publishing, and use checked receipt placement!
    out_sha_target = output_sha256_file
    if out_sha_target is None:
        env_out = os.environ.get('APPCAST_DIGEST_OUT', '').strip()
        if env_out:
            out_sha_target = Path(env_out)
    receipt_snap = _snapshot_digest_output(path, out_sha_target)
    with _appcast_lock(path):
        _verify_digest_snapshot_unchanged(path, out_sha_target, receipt_snap)
        raw_bytes = path.read_bytes()
        if expected_input_sha256 is not None:
            actual_in_sha = hashlib.sha256(raw_bytes).hexdigest()
            if actual_in_sha != expected_input_sha256:
                raise ValueError(
                    f'Stale appcast.xml input detected under lock '
                    f'(expected {expected_input_sha256[:12]}, got {actual_in_sha[:12]}); refusing prune overwrite'
                )
        original = raw_bytes.decode('utf-8')
        _maybe_test_barrier('prune')
        _verify_digest_snapshot_unchanged(path, out_sha_target, receipt_snap)
        orig_root = ET.fromstring(original)
        _require_single_rss_channel(orig_root, context='Appcast prune')
        updated = prune_items(original, max_items)
        final_root = ET.fromstring(updated)
        validate_feed_uniqueness(final_root, context='Appcast prune verification')
        _verify_digest_snapshot_unchanged(path, out_sha_target, receipt_snap)
        _atomic_publish_checked_appcast(path, updated, raw_bytes)
        if out_sha_target is not None:
            written_sha = hashlib.sha256(updated.encode('utf-8')).hexdigest()
            _atomic_publish_checked_digest(out_sha_target, written_sha, receipt_snap)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Update, prune, or verify Sparkle appcast.xml items.')
    parser.add_argument('path', type=Path)
    parser.add_argument('version', nargs='?')
    parser.add_argument('--max-items', type=int, default=DEFAULT_MAX_ITEMS,
                        help=f'Maximum items to retain in appcast.xml (default: {DEFAULT_MAX_ITEMS}; 0 keeps all)')
    parser.add_argument('--prune-only', action='store_true',
                        help='Only prune existing items to --max-items without inserting a new item')
    parser.add_argument('--expected-input-sha256', default=None,
                        help='Require locked input bytes to match this SHA-256 hex digest before mutating')
    parser.add_argument('--output-sha256-file', type=Path, default=None,
                        help='Atomically record the SHA-256 hex digest of the written appcast bytes under lock')
    parser.add_argument('--verify-baseline', type=Path, default=None,
                        help='Verify path differs from baseline XML only by version insert/replace and retention pruning')
    parser.add_argument('--require-target', action='store_true',
                        help='Require target version to appear uniquely in path during --verify-baseline')
    parser.add_argument('--expected-sha256', default=None,
                        help='Require locked appcast bytes to match this exact SHA-256 during --verify-baseline')
    parser.add_argument('--expected-enclosure-url', default=None,
                        help='Require target item <enclosure url> to match this exact URL during --verify-baseline')
    parser.add_argument('--expected-enclosure-length', type=int, default=None,
                        help='Require target item <enclosure length> to match this exact byte length during --verify-baseline')
    parser.add_argument('--expected-build', default=None,
                        help='Require target item <sparkle:version> to match this exact build number during --verify-baseline')
    parser.add_argument('--expected-link', default=None,
                        help='Require target item <link> to match this exact release URL during --verify-baseline')
    args = parser.parse_args(argv)
    if args.verify_baseline is not None:
        if not args.version:
            parser.error('version is required with --verify-baseline')
        verify_baseline_diff(
            args.path,
            args.verify_baseline,
            args.version,
            max_items=args.max_items,
            require_target=args.require_target,
            expected_sha256=args.expected_sha256,
            expected_enclosure_url=args.expected_enclosure_url,
            expected_enclosure_length=args.expected_enclosure_length,
            expected_build=args.expected_build,
            expected_link=args.expected_link,
        )
    elif args.prune_only:
        prune_file(
            args.path,
            max_items=args.max_items,
            expected_input_sha256=args.expected_input_sha256,
            output_sha256_file=args.output_sha256_file,
        )
    else:
        if not args.version:
            parser.error('version is required unless --prune-only is set')
        write_item(
            args.path,
            args.version,
            sys.stdin.read(),
            max_items=args.max_items,
            expected_input_sha256=args.expected_input_sha256,
            output_sha256_file=args.output_sha256_file,
        )


if __name__ == '__main__':
    main()
