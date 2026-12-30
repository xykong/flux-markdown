#!/bin/bash
# Shared repository identity and authoritative GitHub access checks for release scripts.
# Intended to be sourced by release.sh, publish-release.sh, delete_release.sh, and build-release-remotely.sh.

resolve_canonical_release_repo() {
    local requested_repo="${RELEASE_TARGET_REPO:-xykong/flux-markdown}"
    if ! [[ "$requested_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        echo "❌ Error: Invalid RELEASE_TARGET_REPO '$requested_repo' (expected owner/repo)." >&2
        return 1
    fi
    # Never let ambient GH_REPO redirect gh operations to a different repository.
    unset GH_REPO
    CANONICAL_TARGET_REPO=$(printf '%s' "$requested_repo" | tr '[:upper:]' '[:lower:]')
    # Distribution channels (Sparkle feed, Homebrew tap/official cask, MacPorts Portfile, release notes)
    # are bound to canonical xykong/flux-markdown; reject alternate repositories before any remote write (B10-12).
    if [ "$CANONICAL_TARGET_REPO" != "xykong/flux-markdown" ]; then
        echo "❌ Error: Alternate RELEASE_TARGET_REPO '$requested_repo' is unsupported; release distribution is canonical-only (xykong/flux-markdown)." >&2
        return 1
    fi
    TARGET_REPO="xykong/flux-markdown"
    export TARGET_REPO CANONICAL_TARGET_REPO
}

# Bounded hdiutil runner: executes hdiutil in its own process group with a strict monotonic
# timeout or absolute monotonic deadline (`--deadline <mono>`), HUP/INT/TERM interception from
# before launch through reaping, and verified PGID quiescence so an interrupted, stalled, or
# surviving disk utility group never masquerades as success (B16-06, B17-02, B18-09, B22-20, B22-21).
_run_bounded_hdiutil() {
    local mode="relative"
    local deadline_arg=""
    local timeout_secs=""
    if [ "${1:-}" = "--deadline" ]; then
        mode="deadline"
        deadline_arg="$2"
        timeout_secs="$3"
        shift 3
    else
        timeout_secs="$1"
        shift
    fi
    python3 - "$mode" "$deadline_arg" "$timeout_secs" "$@" <<'PY_HDIUTIL'
from __future__ import annotations
import errno, math, os, signal, subprocess, sys, time

mode, dl_raw, cap_raw = sys.argv[1:4]
argv = sys.argv[4:]

def _parse_finite_positive(raw: str, label: str, max_val: float = 3600.0) -> float:
    try:
        v = float(raw)
    except ValueError:
        sys.stderr.write(f"❌ Invalid {label}: {raw!r} (expected finite positive number <= {max_val:g})\n")
        raise SystemExit(2)
    if not math.isfinite(v) or v <= 0 or v > max_val:
        sys.stderr.write(f"❌ Out-of-range {label}: {raw!r} (expected finite positive number <= {max_val:g})\n")
        raise SystemExit(2)
    return v

cap_secs = _parse_finite_positive(cap_raw, "hdiutil command timeout")
if mode == "deadline":
    try:
        abs_dl = float(dl_raw)
    except ValueError:
        sys.stderr.write(f"❌ Invalid monotonic deadline: {dl_raw!r}\n")
        raise SystemExit(2)
    if not math.isfinite(abs_dl):
        sys.stderr.write(f"❌ Non-finite monotonic deadline: {dl_raw!r}\n")
        raise SystemExit(2)
    # B22-21: Recheck remaining budget right before spawn without 50ms inflation!
    rem_before_spawn = abs_dl - time.monotonic()
    if rem_before_spawn <= 0:
        raise SystemExit(124)
    timeout = min(cap_secs, rem_before_spawn)
else:
    abs_dl = time.monotonic() + cap_secs
    timeout = cap_secs


class _InterruptedSignal(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(f"interrupted by signal {signum}")
        self.signum = signum


_launching = False
_deferred_sig: int | None = None


def _on_signal(signum: int, _frame) -> None:
    global _deferred_sig
    if _deferred_sig is None:
        _deferred_sig = signum
    if not _launching:
        raise _InterruptedSignal(signum)


for _sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    if signal.getsignal(_sig) != signal.SIG_IGN:
        signal.signal(_sig, _on_signal)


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


def _quiesce_group(proc: subprocess.Popen) -> bool:
    for _s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(_s, signal.SIG_IGN)
    pgid = proc.pid
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    td = time.monotonic() + 0.5
    while time.monotonic() < td:
        if proc.poll() is not None and not _group_alive(pgid):
            break
        time.sleep(0.02)
    if proc.poll() is None or _group_alive(pgid):
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        kd = time.monotonic() + 3.0
        while time.monotonic() < kd:
            if proc.poll() is not None and not _group_alive(pgid):
                break
            time.sleep(0.02)
    if proc.poll() is None:
        try:
            proc.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            pass
    for pipe in (proc.stdout, proc.stderr):
        if pipe is not None:
            try:
                pipe.close()
            except OSError:
                pass
    return proc.poll() is not None and not _group_alive(pgid)


proc: subprocess.Popen | None = None
try:
    if mode == "deadline" and time.monotonic() >= abs_dl:
        raise SystemExit(124)
    _launching = True
    proc = subprocess.Popen(
        argv,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    _launching = False
    if _deferred_sig is not None:
        raise _InterruptedSignal(_deferred_sig)
    rem_comm = min(timeout, abs_dl - time.monotonic())
    if rem_comm <= 0:
        quiesced = _quiesce_group(proc)
        raise SystemExit(124 if quiesced else 125)
    out, err = proc.communicate(timeout=rem_comm)
    # B22-20 & R62 RC-F19: Verify complete process-group quiescence BEFORE returning leader status;
    # if surviving descendants cannot be quiesced, return 125 (unresolved); if forced termination
    # was required after a zero-exit leader, return 123 instead of 0!
    forced_cleanup = False
    if _group_alive(proc.pid):
        nat_dl = time.monotonic() + min(0.15, max(0.0, abs_dl - time.monotonic()))
        while _group_alive(proc.pid) and time.monotonic() < nat_dl:
            time.sleep(0.02)
        if _group_alive(proc.pid):
            quiesced = _quiesce_group(proc)
            if not quiesced:
                if err:
                    sys.stderr.buffer.write(err)
                    sys.stderr.buffer.flush()
                raise SystemExit(125)
            forced_cleanup = True
    if out:
        sys.stdout.buffer.write(out)
        sys.stdout.buffer.flush()
    final_rc = 123 if (forced_cleanup and proc.returncode == 0) else proc.returncode
    # R62 RC-F22: Forward captured child stderr on failure while reserving stdout for parsed output.
    if final_rc != 0 and err:
        sys.stderr.buffer.write(err)
        sys.stderr.buffer.flush()
    raise SystemExit(final_rc)
except subprocess.TimeoutExpired:
    assert proc is not None
    quiesced = _quiesce_group(proc)
    raise SystemExit(124 if quiesced else 125)
except _InterruptedSignal as sig_exc:
    if proc is not None:
        quiesced = _quiesce_group(proc)
        if not quiesced:
            raise SystemExit(125)
    raise SystemExit(128 + sig_exc.signum)
except BaseException as exc:
    if not isinstance(exc, SystemExit):
        if proc is not None and (proc.poll() is None or _group_alive(proc.pid)):
            if not _quiesce_group(proc):
                raise SystemExit(125)
    raise
PY_HDIUTIL
}

# Create a private image snapshot (prefer APFS zero-copy clone, fall back to full copy) so
# verification/appcast attaches always have an exclusively owned backing path for detach reconciliation (B17-12).
make_private_dmg_snapshot() {
    local src_dmg="$1"
    local dst_dmg="$2"
    if ! cp -c "$src_dmg" "$dst_dmg" 2>/dev/null; then
        cp -f "$src_dmg" "$dst_dmg"
    fi
}

# Bounded DMG attach helper: attaches read-only under a finite monotonic deadline with -plist,
# captures any attached whole-disk dev-entry into global ATTACHED_DMG_DEV (even on partial failure),
# and returns 124 on timeout (B17-02, B17-12).
# B24-12: Persistent unresolved hdiutil process-group guard so EXIT cleanup can NEVER discard
# a private backing DMG image after an earlier attach/detach returned 125 (even if a fresh
# `hdiutil info` inventory happens to report no active attachment!).
FLUX_HDIUTIL_UNRESOLVED_GROUP=0
ATTACHED_DMG_DEV=""
attach_dmg_mount_bounded() {
    local dmg_path="$1"
    local mount_point="$2"
    local timeout_secs="${3:-${FLUX_HDIUTIL_CMD_TIMEOUT:-60}}"
    ATTACHED_DMG_DEV=""
    local attach_out="" attach_rc=0
    attach_out=$(_run_bounded_hdiutil "$timeout_secs" hdiutil attach "$dmg_path" -mountpoint "$mount_point" -nobrowse -readonly -plist) || attach_rc=$?
    if [ "$attach_rc" -eq 125 ]; then
        FLUX_HDIUTIL_UNRESOLVED_GROUP=1
    fi
    if [ -n "$attach_out" ]; then
        ATTACHED_DMG_DEV=$(python3 - "$attach_out" <<'PY_PARSE_ATTACH' 2>/dev/null || true
import plistlib, sys
text = sys.argv[1]
idx = text.find("<?xml")
if idx < 0:
    raise SystemExit(0)
try:
    parsed = plistlib.loads(text[idx:].encode("utf-8"))
except Exception:
    raise SystemExit(0)
ents = parsed.get("system-entities") if isinstance(parsed, dict) else None
if not isinstance(ents, list):
    raise SystemExit(0)
devs = [str(e.get("dev-entry") or "").strip() for e in ents if isinstance(e, dict) and str(e.get("dev-entry") or "").strip()]
if devs:
    devs.sort(key=lambda d: (len(d), d))
    print(devs[0])
PY_PARSE_ATTACH
        )
    fi
    return "$attach_rc"
}

_hdiutil_remaining_budget() {
    local deadline_mono="${1:-}"
    local cmd_cap="${2:-${FLUX_HDIUTIL_CMD_TIMEOUT:-30}}"
    python3 - "$deadline_mono" "$cmd_cap" <<'PY_REM'
import math, sys, time
dl_raw, cap_raw = sys.argv[1:3]
try:
    cap = float(cap_raw)
except ValueError:
    raise SystemExit(2)
if not math.isfinite(cap) or cap <= 0 or cap > 3600.0:
    raise SystemExit(2)
if not dl_raw:
    print(f"{cap:.6f}")
    raise SystemExit(0)
try:
    dl = float(dl_raw)
except ValueError:
    raise SystemExit(2)
if not math.isfinite(dl):
    raise SystemExit(2)
rem = dl - time.monotonic()
if rem <= 0:
    raise SystemExit(1)
print(f"{min(cap, rem):.6f}")
PY_REM
}

_run_hdiutil_with_deadline() {
    local deadline_mono="${1:-}"
    local cmd_cap="${2:-${FLUX_HDIUTIL_CMD_TIMEOUT:-30}}"
    shift 2
    if [ -n "$deadline_mono" ]; then
        _run_bounded_hdiutil --deadline "$deadline_mono" "$cmd_cap" "$@"
    else
        _run_bounded_hdiutil "$cmd_cap" "$@"
    fi
}

# Query actual attachment state for a DMG mountpoint AND/OR backing image device (B13-19, B15-16, B16-06, B22-20):
# Prints one of: absent | not-attached | attached | unknown | unresolved
# Inspects hdiutil info -plist under a finite deadline by backing image path and device entries
# INDEPENDENTLY of whether mount_point exists, so an unmounted-but-still-attached disk device is detected!
_query_dmg_mount_state() {
    local mount_point="${1:-}"
    local backing_image="${2:-}"
    local captured_dev="${3:-}"
    local deadline_mono="${4:-}"
    if [ -z "$mount_point" ] && [ -z "$backing_image" ] && [ -z "$captured_dev" ]; then
        printf 'absent\n'
        return 0
    fi
    local info_plist="" info_rc=0
    info_plist=$(_run_hdiutil_with_deadline "$deadline_mono" "${FLUX_HDIUTIL_CMD_TIMEOUT:-30}" hdiutil info -plist) || info_rc=$?
    if [ "$info_rc" -eq 125 ]; then
        printf 'unresolved\n'
        return 0
    fi
    if [ "$info_rc" -eq 124 ]; then
        printf 'unknown\n'
        return 0
    fi
    python3 - "$mount_point" "$backing_image" "$captured_dev" "$info_rc" "$info_plist" <<'PY_MOUNT_STATE'
import os, plistlib, sys

mp_raw, img_raw, cap_dev_raw, info_rc_raw, info_text = sys.argv[1:6]
info_rc = int(info_rc_raw)
mp_exists = bool(mp_raw) and os.path.exists(mp_raw)
mp_real = os.path.realpath(mp_raw) if mp_raw else ""
img_real = os.path.realpath(img_raw) if img_raw else ""
cap_dev = cap_dev_raw.strip()

# 1. OS mount-boundary check when mount_point exists: mounted filesystem has different st_dev than parent.
same_dev = True
dir_empty = True
if mp_exists:
    try:
        st_mp = os.lstat(mp_raw)
        st_parent = os.lstat(os.path.dirname(os.path.abspath(mp_raw)) or "/")
        same_dev = (st_mp.st_dev == st_parent.st_dev)
        if os.path.isdir(mp_raw) and not os.path.islink(mp_raw):
            dir_empty = (len(os.listdir(mp_raw)) == 0)
        else:
            dir_empty = False
    except OSError:
        print("unknown")
        raise SystemExit(0)
    if not same_dev:
        print("attached")
        raise SystemExit(0)

# 2. Authoritative hdiutil info -plist inspection (runs EVEN when mount_point is absent/unmounted!).
plist_valid = False
saw_uninterpretable = False
if info_rc == 0 and info_text.strip().startswith("<?xml"):
    try:
        parsed = plistlib.loads(info_text.encode("utf-8"))
        if isinstance(parsed, dict) and isinstance(parsed.get("images"), list):
            plist_valid = True
            for image in parsed["images"]:
                if not isinstance(image, dict):
                    # B27-11: Non-dict inventory element cannot exclude our target!
                    saw_uninterpretable = True
                    continue
                raw_entities = image.get("system-entities")
                ent_img = str(image.get("image-path") or "").strip()
                img_matched = False
                img_explicit_conflict = False
                if img_real:
                    if ent_img and (ent_img == img_raw or os.path.realpath(ent_img) == img_real):
                        img_matched = True
                    elif ent_img:
                        img_explicit_conflict = True
                if not isinstance(raw_entities, list):
                    if img_matched:
                        # B20-09: Matching backing image with missing/malformed system-entities
                        # cannot prove detachment — classify as unknown and retain snapshot!
                        print("unknown")
                        raise SystemExit(0)
                    # B27-11: Entry lacking usable system-entities AND not explicitly excluded by
                    # another image-path cannot prove detachment for a known target!
                    if not img_explicit_conflict:
                        saw_uninterpretable = True
                    continue
                ents = [e for e in raw_entities if isinstance(e, dict)]
                if len(ents) != len(raw_entities):
                    if not img_explicit_conflict:
                        saw_uninterpretable = True
                if not ents and not img_explicit_conflict:
                    saw_uninterpretable = True
                matched_usable_entity = False
                image_has_usable_entity = False
                for ent in ents:
                    ent_mp = str(ent.get("mount-point") or "").strip()
                    ent_dev = str(ent.get("dev-entry") or "").strip()
                    if ent_dev or ent_mp:
                        image_has_usable_entity = True
                    if mp_raw and ent_mp and (ent_mp == mp_raw or os.path.realpath(ent_mp) == mp_real):
                        # B19-04 & B23-15: Never classify a mountpoint owned by a conflicting or
                        # missing backing image (when img_real was required) as unambiguously ours!
                        if img_explicit_conflict or (img_real and not img_matched):
                            print("unknown")
                        else:
                            print("attached")
                        raise SystemExit(0)
                    if cap_dev and ent_dev and (ent_dev == cap_dev or ent_dev.startswith(cap_dev + "s")):
                        # B19-04 & B23-15: If backing_image was supplied, require affirmative
                        # image-path match! A missing image-path on a matching device number is
                        # incomplete evidence -> classify as unknown (NOT owned/attached)!
                        if img_explicit_conflict:
                            continue
                        if img_real and not img_matched:
                            print("unknown")
                            raise SystemExit(0)
                        print("attached")
                        raise SystemExit(0)
                    if img_matched and (ent_dev or ent_mp):
                        # Backing image still owns a live device (even if unmounted or mounted elsewhere!) (B15-16).
                        matched_usable_entity = True
                        print("attached")
                        raise SystemExit(0)
                if img_matched and not matched_usable_entity:
                    # B20-09: Matching backing image with empty or entity-less system-entities
                    # cannot prove detachment — classify as unknown and retain snapshot!
                    print("unknown")
                    raise SystemExit(0)
                # B28-13: An image with system-entities dicts lacking BOTH dev-entry and mount-point
                # (e.g. `[{}]`) AND lacking an explicit conflicting image-path cannot prove detachment!
                if not image_has_usable_entity and not img_explicit_conflict:
                    saw_uninterpretable = True
    except Exception:
        plist_valid = False

if plist_valid and saw_uninterpretable and (img_raw or cap_dev or mp_raw):
    # B27-11: Incomplete or uninterpretable image entries cannot conclusively exclude our target!
    print("unknown")
elif plist_valid:
    print("not-attached" if mp_exists else "absent")
elif info_rc != 0:
    print("unknown")
elif img_raw or cap_dev:
    # B19-15 (P2): When a backing image or captured device is known, an unparseable, truncated,
    # or empty `hdiutil info -plist` cannot prove absence — preserve evidence as `unknown`!
    print("unknown")
elif not mp_exists:
    print("absent" if not info_text.strip() else "unknown")
elif same_dev and dir_empty:
    # Stubbed hdiutil in mount-only tests with confirmed empty local directory on same device -> not attached.
    print("not-attached")
else:
    print("attached")
PY_MOUNT_STATE
}

# Enumerate owned disk devices (dev-entry) for a DMG mountpoint and/or backing image path (B15-16, B16-06, B19-04).
_list_owned_dmg_devices() {
    local mount_point="${1:-}"
    local backing_image="${2:-}"
    local captured_dev="${3:-}"
    local deadline_mono="${4:-}"
    local info_plist="" info_rc=0
    info_plist=$(_run_hdiutil_with_deadline "$deadline_mono" "${FLUX_HDIUTIL_CMD_TIMEOUT:-30}" hdiutil info -plist) || info_rc=$?
    if [ "$info_rc" -eq 125 ]; then
        return 125
    fi
    [ "$info_rc" -eq 0 ] || return 0
    python3 - "$mount_point" "$backing_image" "$captured_dev" "$info_plist" <<'PY_LIST_DEVS'
import os, plistlib, sys

mp_raw, img_raw, cap_dev, info_text = sys.argv[1:5]
if not info_text.strip().startswith("<?xml"):
    raise SystemExit(0)
try:
    parsed = plistlib.loads(info_text.encode("utf-8"))
except Exception:
    raise SystemExit(0)
if not isinstance(parsed, dict) or not isinstance(parsed.get("images"), list):
    raise SystemExit(0)

mp_real = os.path.realpath(mp_raw) if mp_raw else ""
img_real = os.path.realpath(img_raw) if img_raw else ""
seen = []

for image in parsed["images"]:
    if not isinstance(image, dict):
        continue
    ents = [e for e in (image.get("system-entities") or []) if isinstance(e, dict)]
    ent_img = str(image.get("image-path") or "").strip()
    img_matched = False
    img_explicit_conflict = False
    if img_real:
        if ent_img and (ent_img == img_raw or os.path.realpath(ent_img) == img_real):
            img_matched = True
        elif ent_img:
            img_explicit_conflict = True
    matched = img_matched
    # B23-15: When backing_image (img_real) was supplied, NEVER adopt a device solely from
    # cap_dev or mount-point when image-path is missing or unmatched!
    if not matched and not img_explicit_conflict and not img_real and (mp_raw or cap_dev):
        for ent in ents:
            ent_mp = ent.get("mount-point")
            ent_dev = str(ent.get("dev-entry") or "").strip()
            if mp_raw and ent_mp and (ent_mp == mp_raw or os.path.realpath(ent_mp) == mp_real):
                matched = True
                break
            if cap_dev and ent_dev and (ent_dev == cap_dev or ent_dev.startswith(cap_dev + "s")):
                matched = True
                break
    if not matched:
        continue
    # Prefer top-level whole-disk dev-entry (e.g. /dev/disk4 before /dev/disk4s1).
    devs = [str(e.get("dev-entry") or "").strip() for e in ents if str(e.get("dev-entry") or "").strip()]
    devs.sort(key=lambda d: (len(d), d))
    for d in devs:
        if d not in seen:
            seen.append(d)

for d in seen:
    print(d)
PY_LIST_DEVS
}

# Revalidate ownership of a specific detach target (mountpoint or /dev/disk*) right before EVERY
# retry and BEFORE `-force` so a reused device belonging to an unrelated image is NEVER detached (B19-04).
# Prints: owned | not-owned | unknown.
_verify_dmg_target_ownership() {
    local target="${1:-}"
    local mount_point="${2:-}"
    local backing_image="${3:-}"
    local captured_dev="${4:-}"
    local deadline_mono="${5:-}"
    local info_plist="" info_rc=0
    info_plist=$(_run_hdiutil_with_deadline "$deadline_mono" "${FLUX_HDIUTIL_CMD_TIMEOUT:-15}" hdiutil info -plist) || info_rc=$?
    if [ "$info_rc" -eq 125 ]; then
        printf 'unresolved\n'
        return 0
    fi
    if [ "$info_rc" -ne 0 ]; then
        printf 'unknown\n'
        return 0
    fi
    python3 - "$target" "$mount_point" "$backing_image" "$captured_dev" "$info_plist" <<'PY_OWN_CHECK'
import os, plistlib, sys

target_raw, mp_raw, img_raw, cap_dev, info_text = sys.argv[1:6]
if not info_text.strip().startswith("<?xml"):
    # Allow mountpoint-only stubbed tests when neither backing_image nor captured_dev is set.
    if not img_raw and not cap_dev and not info_text.strip() and target_raw == mp_raw:
        print("owned")
    else:
        print("unknown")
    raise SystemExit(0)
try:
    parsed = plistlib.loads(info_text.encode("utf-8"))
except Exception:
    print("unknown")
    raise SystemExit(0)
if not isinstance(parsed, dict) or not isinstance(parsed.get("images"), list):
    print("unknown")
    raise SystemExit(0)

target_real = os.path.realpath(target_raw) if target_raw and os.path.exists(target_raw) else target_raw
mp_real = os.path.realpath(mp_raw) if mp_raw else ""
img_real = os.path.realpath(img_raw) if img_raw else ""

for image in parsed["images"]:
    if not isinstance(image, dict):
        continue
    ents = [e for e in (image.get("system-entities") or []) if isinstance(e, dict)]
    ent_img = str(image.get("image-path") or "").strip()
    img_matched = False
    img_explicit_conflict = False
    if img_real:
        if ent_img and (ent_img == img_raw or os.path.realpath(ent_img) == img_real):
            img_matched = True
        elif ent_img:
            img_explicit_conflict = True
    for ent in ents:
        ent_mp = ent.get("mount-point")
        ent_dev = str(ent.get("dev-entry") or "").strip()
        target_hits_mp = bool(ent_mp and (ent_mp == target_raw or os.path.realpath(ent_mp) == target_real))
        target_hits_dev = bool(ent_dev and (ent_dev == target_raw or ent_dev.startswith(target_raw + "s")))
        if not (target_hits_mp or target_hits_dev):
            continue
        if img_explicit_conflict:
            print("not-owned")
            raise SystemExit(0)
        if img_matched:
            print("owned")
            raise SystemExit(0)
        # B23-15: When backing_image (img_real) was supplied, missing image-path on a matching
        # device/mountpoint MUST return "unknown" (NEVER "owned") so unrelated reused devices are never detached!
        if img_real:
            print("unknown")
            raise SystemExit(0)
        if target_hits_mp and mp_raw and (ent_mp == mp_raw or os.path.realpath(ent_mp) == mp_real):
            print("owned")
            raise SystemExit(0)
        if target_hits_dev and cap_dev and (ent_dev == cap_dev or ent_dev.startswith(cap_dev + "s")):
            print("owned")
            raise SystemExit(0)

print("not-owned")
PY_OWN_CHECK
}

# Bounded DMG detach helper: enforces finite per-command deadlines AND a shared monotonic cleanup
# budget across ALL hdiutil info/detach invocations, reaps timed-out utilities, revalidates device
# ownership before every retry and `-force`, reports unknown state when verification cannot finish,
# and preserves backing files on uncertainty (B10-29, B13-19, B15-16, B16-06, B19-04, B19-15).
detach_dmg_mount_verified() {
    local mount_point="${1:-}"
    local backing_image="${2:-}"
    local captured_dev="${3:-}"
    local total_budget="${FLUX_DMG_DETACH_BUDGET:-45}"
    local cmd_cap="${FLUX_HDIUTIL_CMD_TIMEOUT:-15}"
    local deadline_mono=""
    # B22-21: Strictly validate finite positive bounds for BOTH budget and per-command timeout
    # BEFORE any early return so invalid configuration never silently passes!
    if ! deadline_mono=$(python3 - "$total_budget" "$cmd_cap" <<'PY_DL'
import math, sys, time
try:
    b = float(sys.argv[1])
    c = float(sys.argv[2])
except ValueError:
    sys.stderr.write("❌ Invalid non-numeric FLUX_DMG_DETACH_BUDGET or FLUX_HDIUTIL_CMD_TIMEOUT.\n")
    raise SystemExit(2)
if not math.isfinite(b) or b <= 0 or b > 3600.0:
    sys.stderr.write(f"❌ Invalid FLUX_DMG_DETACH_BUDGET: {sys.argv[1]!r} (expected finite positive number <= 3600).\n")
    raise SystemExit(2)
if not math.isfinite(c) or c <= 0 or c > 3600.0:
    sys.stderr.write(f"❌ Invalid FLUX_HDIUTIL_CMD_TIMEOUT: {sys.argv[2]!r} (expected finite positive number <= 3600).\n")
    raise SystemExit(2)
print(f"{time.monotonic() + b:.6f}")
PY_DL
    ); then
        return 2
    fi
    if [ -z "$mount_point" ] && [ -z "$backing_image" ] && [ -z "$captured_dev" ]; then
        return 0
    fi
    # B24-12: If an earlier attach or detach left an unresolved hdiutil process group (rc=125),
    # NEVER consult a fresh inventory to declare the image safe for deletion — preserve it!
    if [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        echo "⚠️  Earlier hdiutil process group remained unresolved (rc=125); preserving backing image ${backing_image:-$mount_point} untouched." >&2
        return 125
    fi
    local state
    state=$(_query_dmg_mount_state "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
    if [ "$state" = "unresolved" ]; then
        FLUX_HDIUTIL_UNRESOLVED_GROUP=1
        echo "⚠️  hdiutil process group remained unresolved while querying DMG attachment state for ${mount_point:-$backing_image}; preserving backing image ${backing_image:-$mount_point}." >&2
        return 125
    fi
    if [ "$state" = "absent" ]; then
        return 0
    fi
    if [ "$state" = "not-attached" ]; then
        if [ -z "$mount_point" ] || [ ! -e "$mount_point" ]; then
            return 0
        fi
        if [ -d "$mount_point" ] && [ ! -L "$mount_point" ]; then
            if rmdir "$mount_point" 2>/dev/null && [ ! -e "$mount_point" ]; then
                return 0
            fi
            echo "⚠️  Unmounted DMG directory could not be removed (not empty or busy): $mount_point" >&2
            return 1
        fi
        return 1
    fi
    if [ "$state" = "unknown" ]; then
        echo "⚠️  Could not determine DMG attachment state (state=unknown) for ${mount_point:-$backing_image}; preserving backing image ${backing_image:-$mount_point}." >&2
        return 1
    fi

    # Build owned detach targets strictly from verified owned entries (NEVER blindly queuing an
    # unverified captured_dev that may now belong to an unrelated disk image, B19-04!).
    local -a detach_targets=()
    if [ -n "$mount_point" ] && [ -e "$mount_point" ]; then
        detach_targets+=("$mount_point")
    fi
    local owned_devs_out="" list_rc=0
    owned_devs_out=$(_list_owned_dmg_devices "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono") || list_rc=$?
    if [ "$list_rc" -eq 125 ]; then
        FLUX_HDIUTIL_UNRESOLVED_GROUP=1
        echo "⚠️  hdiutil process group remained unresolved while listing DMG devices; preserving backing image ${backing_image:-$mount_point}." >&2
        return 125
    fi
    local owned_dev=""
    while IFS= read -r owned_dev; do
        [ -n "$owned_dev" ] && detach_targets+=("$owned_dev")
    done <<< "$owned_devs_out"
    if [ "${#detach_targets[@]}" -eq 0 ] && [ -n "$captured_dev" ] && [ -z "$backing_image" ]; then
        local cap_own=""
        cap_own=$(_verify_dmg_target_ownership "$captured_dev" "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
        if [ "$cap_own" = "unresolved" ]; then
            FLUX_HDIUTIL_UNRESOLVED_GROUP=1
            echo "⚠️  hdiutil process group remained unresolved while verifying device ownership; preserving backing image ${backing_image:-$mount_point}." >&2
            return 125
        fi
        if [ "$cap_own" = "owned" ]; then
            detach_targets+=("$captured_dev")
        fi
    fi
    if [ "${#detach_targets[@]}" -eq 0 ]; then
        echo "⚠️  DMG reported attached but no owned mountpoint or device could be verified; refusing cleanup." >&2
        return 1
    fi

    local target="" attempt=1 detach_rc=0 own_state="" sleep_secs=""
    for target in "${detach_targets[@]}"; do
        attempt=1
        while [ "$attempt" -le 5 ]; do
            own_state=$(_verify_dmg_target_ownership "$target" "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
            if [ "$own_state" = "unresolved" ]; then
                FLUX_HDIUTIL_UNRESOLVED_GROUP=1
                echo "⚠️  hdiutil process group remained unresolved while revalidating $target; stopping and preserving backing image." >&2
                return 125
            elif [ "$own_state" = "not-owned" ]; then
                break
            elif [ "$own_state" = "unknown" ]; then
                echo "⚠️  Lost verifiable ownership inventory while detaching $target; stopping without forced detach." >&2
                break 2
            fi
            detach_rc=0
            _run_hdiutil_with_deadline "$deadline_mono" "$cmd_cap" hdiutil detach "$target" -quiet >/dev/null || detach_rc=$?
            if [ "$detach_rc" -eq 125 ]; then
                FLUX_HDIUTIL_UNRESOLVED_GROUP=1
                echo "⚠️  hdiutil detach left an unresolved utility group for $target; stopping retries and preserving backing image." >&2
                return 125
            fi
            if [ "$detach_rc" -eq 0 ]; then
                break
            fi
            if [ "$detach_rc" -eq 124 ]; then
                echo "⚠️  hdiutil detach timed out for $target; reaped utility subprocess." >&2
                break
            fi
            # B22-21: Cap retry sleep strictly to remaining deadline budget (never sleep past budget!).
            if ! sleep_secs=$(_hdiutil_remaining_budget "$deadline_mono" "0.4"); then
                break 2
            fi
            python3 -c 'import sys, time; s = float(sys.argv[1]); time.sleep(s) if s > 0 else None' "$sleep_secs"
            attempt=$((attempt + 1))
        done
        local mid_state
        mid_state=$(_query_dmg_mount_state "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
        if [ "$mid_state" = "unresolved" ]; then
            FLUX_HDIUTIL_UNRESOLVED_GROUP=1
            echo "⚠️  hdiutil process group remained unresolved after detach of $target; preserving backing image." >&2
            return 125
        fi
        if [ "$mid_state" = "absent" ] || [ "$mid_state" = "not-attached" ]; then
            break
        fi
        if [ "$mid_state" = "unknown" ]; then
            break
        fi
        # B19-04 (P1): Revalidate ownership of THIS exact target right before `-force`!
        own_state=$(_verify_dmg_target_ownership "$target" "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
        if [ "$own_state" = "unresolved" ]; then
            FLUX_HDIUTIL_UNRESOLVED_GROUP=1
            echo "⚠️  hdiutil process group remained unresolved before forced detach of $target; preserving backing image." >&2
            return 125
        fi
        if [ "$own_state" != "owned" ]; then
            if [ "$own_state" = "unknown" ]; then
                echo "⚠️  Could not revalidate ownership of $target before forced detach; stopping." >&2
                break
            fi
            continue
        fi
        detach_rc=0
        _run_hdiutil_with_deadline "$deadline_mono" "$cmd_cap" hdiutil detach -force "$target" -quiet >/dev/null || detach_rc=$?
        if [ "$detach_rc" -eq 125 ]; then
            FLUX_HDIUTIL_UNRESOLVED_GROUP=1
            echo "⚠️  hdiutil detach -force left an unresolved utility group for $target; stopping retries and preserving backing image." >&2
            return 125
        fi
        if [ "$detach_rc" -eq 124 ]; then
            echo "⚠️  hdiutil detach -force timed out for $target; reaped utility subprocess." >&2
        fi
        mid_state=$(_query_dmg_mount_state "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
        if [ "$mid_state" = "unresolved" ]; then
            FLUX_HDIUTIL_UNRESOLVED_GROUP=1
            echo "⚠️  hdiutil process group remained unresolved after forced detach of $target; preserving backing image." >&2
            return 125
        fi
        if [ "$mid_state" = "absent" ] || [ "$mid_state" = "not-attached" ] || [ "$mid_state" = "unknown" ]; then
            break
        fi
    done

    local post_state
    post_state=$(_query_dmg_mount_state "$mount_point" "$backing_image" "$captured_dev" "$deadline_mono")
    if [ "$post_state" = "unresolved" ]; then
        FLUX_HDIUTIL_UNRESOLVED_GROUP=1
        echo "⚠️  hdiutil process group remained unresolved during final verification for ${mount_point:-$backing_image}; preserving backing image ${backing_image:-$mount_point}." >&2
        return 125
    fi
    if [ "$post_state" = "absent" ]; then
        return 0
    fi
    if [ "$post_state" = "not-attached" ]; then
        if [ -z "$mount_point" ] || [ ! -e "$mount_point" ]; then
            return 0
        fi
        if [ -d "$mount_point" ] && [ ! -L "$mount_point" ] && rmdir "$mount_point" 2>/dev/null && [ ! -e "$mount_point" ]; then
            return 0
        fi
        echo "⚠️  DMG detached but mount directory could not be removed cleanly: $mount_point" >&2
        return 1
    fi
    echo "⚠️  Failed to detach DMG mount/device (state=$post_state): ${mount_point:-$backing_image}; preserving backing image ${backing_image:-$mount_point}." >&2
    return 1
}

# Centralized strict classification for `gh release view <tag>` absence checks (B13-03):
# Requires definitive release-not-found stderr with NO contradictory HTTP status (e.g. HTTP 502)
# or transport/auth error, AND verifies repository access via GitHub API before returning 0.
is_definitive_gh_release_not_found() {
    local err_text="$1"
    local verdict
    verdict=$(python3 - "$err_text" <<'PY_TAG_NOT_FOUND'
import re, sys

text = sys.argv[1] or ""
lower = text.lower()

# Must explicitly state release not found.
if "release not found" not in lower:
    print("inconclusive")
    raise SystemExit(0)

# Reject ANY contradictory HTTP status code (only 404 is compatible with release not found).
http_codes = [int(m.group(1)) for m in re.finditer(r'\bHTTP\s+([1-5][0-9]{2})\b', text)]
if any(code != 404 for code in http_codes):
    print("inconclusive")
    raise SystemExit(0)

# Reject transport, proxy, timeout, TLS, rate-limit, or auth error indicators.
contradictory_patterns = (
    r'\b(?:500|502|503|504|429|401|403)\b',
    r'bad gateway',
    r'service unavailable',
    r'gateway timeout',
    r'internal server error',
    r'rate limit',
    r'secondary rate',
    r'bad credentials',
    r'authentication',
    r'could not resolve host',
    r'no such host',
    r'connection refused',
    r'connection reset',
    r'i/o timeout',
    r'timed out',
    r'dial tcp',
    r'\beof\b',
    r'tls:',
)
for pat in contradictory_patterns:
    if re.search(pat, lower):
        print("inconclusive")
        raise SystemExit(0)

print("not-found")
PY_TAG_NOT_FOUND
    )
    if [ "$verdict" != "not-found" ]; then
        return 1
    fi
    if ! verify_github_repo_access >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

_extract_github_owner_repo() {
    local url="$1"
    python3 - "$url" <<'PY'
import re, sys
url = sys.argv[1].strip()
patterns = [
    r'^https?://github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$',
    r'^git@github\.com:([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?$',
    r'^ssh://git@github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$',
]
for pat in patterns:
    m = re.match(pat, url)
    if m:
        print(m.group(1))
        raise SystemExit(0)
raise SystemExit(1)
PY
}

verify_origin_matches_target_repo() {
    local expected_repo="${1:-$TARGET_REPO}"
    local repo_dir="${2:-}"
    local fetch_url fetch_repo expected_lower push_urls_raw push_url push_repo push_count
    if [ -n "$repo_dir" ]; then
        fetch_url=$(git -C "$repo_dir" remote get-url origin 2>/dev/null) || {
            echo "❌ Error: git remote 'origin' is not configured in $repo_dir." >&2
            return 1
        }
        push_urls_raw=$(git -C "$repo_dir" remote get-url --push --all origin 2>/dev/null) || {
            echo "❌ Error: git push URL for remote 'origin' is not configured in $repo_dir." >&2
            return 1
        }
    else
        fetch_url=$(git remote get-url origin 2>/dev/null) || {
            echo "❌ Error: git remote 'origin' is not configured." >&2
            return 1
        }
        push_urls_raw=$(git remote get-url --push --all origin 2>/dev/null) || {
            echo "❌ Error: git push URL for remote 'origin' is not configured." >&2
            return 1
        }
    fi

    fetch_repo=$(_extract_github_owner_repo "$fetch_url" 2>/dev/null || true)
    expected_lower=$(printf '%s' "$expected_repo" | tr '[:upper:]' '[:lower:]')

    if [ "$(printf '%s' "$fetch_repo" | tr '[:upper:]' '[:lower:]')" != "$expected_lower" ]; then
        echo "❌ Error: origin fetch URL ($fetch_url) does not match target repository $expected_repo." >&2
        return 1
    fi

    # Expand ALL effective push URLs and reject multiple targets or any mismatched target (P2-05, B5-14).
    push_count=0
    while IFS= read -r push_url; do
        [ -n "$push_url" ] || continue
        push_count=$((push_count + 1))
        push_repo=$(_extract_github_owner_repo "$push_url" 2>/dev/null || true)
        if [ "$(printf '%s' "$push_repo" | tr '[:upper:]' '[:lower:]')" != "$expected_lower" ]; then
            echo "❌ Error: origin push URL ($push_url) does not match target repository $expected_repo." >&2
            return 1
        fi
    done <<EOF
$push_urls_raw
EOF
    if [ "$push_count" -ne 1 ]; then
        echo "❌ Error: origin must resolve to exactly 1 push URL matching $expected_repo (found $push_count)." >&2
        return 1
    fi
}

verify_github_repo_access() {
    local timeout_secs="${1:-${RELEASE_GH_API_TIMEOUT_SECONDS:-60}}"
    local err_file rc=0 actual_repo expected_lower
    err_file=$(mktemp)
    actual_repo=$(_run_bounded_hdiutil "$timeout_secs" gh api "repos/$TARGET_REPO" --jq '.full_name' 2>"$err_file") || rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 124 ]; then
            echo "❌ Error: Timed out (${timeout_secs}s) verifying GitHub repository access for $TARGET_REPO." >&2
        else
            echo "❌ Error: Cannot access GitHub repository $TARGET_REPO (refusing to infer missing releases from auth/repo errors):" >&2
            cat "$err_file" >&2
        fi
        rm -f "$err_file"
        return "$rc"
    fi
    expected_lower=$(printf '%s' "$TARGET_REPO" | tr '[:upper:]' '[:lower:]')
    if [ "$(printf '%s' "$actual_repo" | tr '[:upper:]' '[:lower:]')" != "$expected_lower" ]; then
        echo "❌ Error: GitHub API resolved repository '$actual_repo', expected '$TARGET_REPO'." >&2
        rm -f "$err_file"
        return 1
    fi
    # Confirm releases inventory endpoint is also readable for this repo under the finite budget.
    rc=0
    _run_bounded_hdiutil "$timeout_secs" gh api "repos/$TARGET_REPO/releases?per_page=1" >/dev/null 2>"$err_file" || rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$rc" -eq 124 ]; then
            echo "❌ Error: Timed out (${timeout_secs}s) reading GitHub releases inventory for $TARGET_REPO." >&2
        else
            echo "❌ Error: Cannot read GitHub releases inventory for $TARGET_REPO:" >&2
            cat "$err_file" >&2
        fi
        rm -f "$err_file"
        return "$rc"
    fi
    rm -f "$err_file"
}

RELEASE_CHECKOUT_LOCK_ACQUIRED=false
RELEASE_CHECKOUT_LOCK_FILE=""
RELEASE_OP_LOCK_ACQUIRED=false
RELEASE_OP_LOCK_FILE=""

_acquire_flock_fd() {
    local fd_num="$1"
    local lock_file="$2"
    local timeout="$3"
    if [ -L "$lock_file" ] || [ -d "$lock_file" ]; then
        echo "❌ Refusing unsafe release lock path: $lock_file" >&2
        return 1
    fi
    if [ "$fd_num" = "7" ]; then
        exec 7<>"$lock_file"
    else
        exec 8<>"$lock_file"
    fi
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MScalar::Util=looks_like_number -MPOSIX=isfinite -e '
        my ($fd, $timeout) = @ARGV;
        die "invalid lock timeout: $timeout\n"
            if !defined($timeout) || !looks_like_number($timeout) || $timeout !~ /\A[0-9]+(?:\.[0-9]+)?\z/;
        my $t = 0.0 + $timeout;
        die "lock timeout out of range: $timeout\n"
            if !isfinite($t) || $t < 0 || $t > 86400;
        open(my $fh, "+<&=", $fd) or die "fdopen $fd failed: $!\n";
        my $start = clock_gettime(CLOCK_MONOTONIC);
        my $deadline = $start + $t;
        # B31-45: Zero denotes a single immediate nonblocking attempt; otherwise check remaining
        # budget before every retry, clamp sleep strictly to remaining time, and release any lock
        # acquired after the deadline.
        if (flock($fh, LOCK_EX | LOCK_NB)) {
            if ($t > 0 && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                flock($fh, LOCK_UN);
                exit 11;
            }
            exit 0;
        }
        exit 11 if $t == 0;
        while (1) {
            my $now = clock_gettime(CLOCK_MONOTONIC);
            my $rem = $deadline - $now;
            exit 11 if $rem <= 0;
            sleep($rem < 0.05 ? $rem : 0.05);
            exit 11 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
        }
    ' "$fd_num" "$timeout"; then
        if [ "$fd_num" = "7" ]; then
            { exec 7>&-; } 2>/dev/null || true
        else
            { exec 8>&-; } 2>/dev/null || true
        fi
        echo "❌ Timed out waiting for concurrent release lock: $lock_file" >&2
        return 1
    fi
    return 0
}

# Repo-independent checkout-wide OS flock(2) on FD 7 acquired BEFORE reading .version/git state
# or mutating shared build/artifacts/publication-status.txt so two concurrent release bumps,
# case-variant repo names (B9-10), or preflight failures (B9-11) can never race or overwrite
# another publisher's status.
# Lock order invariant (deadlock-free): ALWAYS acquire checkout lock (FD 7) before version lock (FD 8).
acquire_checkout_release_lock() {
    local _repo="${1:-}"
    local timeout="${FLUX_RELEASE_LOCK_TIMEOUT:-60}"
    local git_common_dir
    git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null || printf '.git')
    mkdir -p "$git_common_dir"
    RELEASE_CHECKOUT_LOCK_FILE="${git_common_dir}/flux-release-checkout.flock"
    _acquire_flock_fd 7 "$RELEASE_CHECKOUT_LOCK_FILE" "$timeout" || return 1
    RELEASE_CHECKOUT_LOCK_ACQUIRED=true
    return 0
}

release_checkout_release_lock() {
    if [ "${RELEASE_CHECKOUT_LOCK_ACQUIRED:-false}" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 7) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 7>&-; } 2>/dev/null || true
        RELEASE_CHECKOUT_LOCK_ACQUIRED=false
    fi
}

# OS-managed exclusive flock(2) on FD 8 coordinating release preparation, publication and deletion
# for the same repository + version so concurrent publish/delete cannot race (P1-01, B9-10).
acquire_release_operation_lock() {
    local repo="$1"
    local version="$2"
    local timeout="${FLUX_RELEASE_LOCK_TIMEOUT:-60}"
    local git_common_dir safe_repo
    git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null || printf '.git')
    # Canonicalize repository identity to lowercase so case variants acquire the exact same lock on
    # case-sensitive filesystems (B9-10).
    safe_repo=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._-' '_')
    mkdir -p "$git_common_dir"
    RELEASE_OP_LOCK_FILE="${git_common_dir}/flux-release-${safe_repo}-${version}.flock"
    _acquire_flock_fd 8 "$RELEASE_OP_LOCK_FILE" "$timeout" || return 1
    RELEASE_OP_LOCK_ACQUIRED=true
    return 0
}

release_release_operation_lock() {
    if [ "${RELEASE_OP_LOCK_ACQUIRED:-false}" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 8) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 8>&-; } 2>/dev/null || true
        RELEASE_OP_LOCK_ACQUIRED=false
    fi
    release_checkout_release_lock
}

# B29-04, B29-05, B29-06, B29-08, B30-01, B30-02, B30-03 & B30-20: Single-source-of-truth atomic
# Git index synchronization, timeout validation, and branch-bound ref update helpers exported
# alongside release-repo-guard.sh so release.sh, publish-release.sh, and update-homebrew-cask.sh
# always have them (even inside minimal copied test checkouts!).
IFS= read -r -d '' FLUX_GIT_INDEX_SYNC_PY <<'PY_GIT_INDEX_SYNC' || true
from __future__ import annotations

import errno
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from typing import Callable

MIN_GIT_INDEX_LOCK_TIMEOUT = 0.01
MAX_GIT_INDEX_LOCK_TIMEOUT = 600.0


def parse_git_index_lock_timeout(
    raw: str | float | int | None = None,
    *,
    default: float = 5.0,
    min_val: float = MIN_GIT_INDEX_LOCK_TIMEOUT,
    max_val: float = MAX_GIT_INDEX_LOCK_TIMEOUT,
) -> float:
    """Validate `FLUX_GIT_INDEX_LOCK_TIMEOUT` (or explicit timeout) as a finite bounded float."""
    if raw is None:
        env_raw = os.environ.get("FLUX_GIT_INDEX_LOCK_TIMEOUT")
        if env_raw is None or not env_raw.strip():
            raw = default
        else:
            raw = env_raw
    if isinstance(raw, bool):
        raise ValueError(
            f"FLUX_GIT_INDEX_LOCK_TIMEOUT must be a finite number in [{min_val}, {max_val}], got {raw!r}"
        )
    if isinstance(raw, str):
        stripped = raw.strip()
        if not stripped:
            raise ValueError(
                f"FLUX_GIT_INDEX_LOCK_TIMEOUT must be a finite number in [{min_val}, {max_val}], got {raw!r}"
            )
        try:
            val = float(stripped)
        except ValueError as exc:
            raise ValueError(
                f"FLUX_GIT_INDEX_LOCK_TIMEOUT must be a finite number in [{min_val}, {max_val}], got {raw!r}"
            ) from exc
    elif isinstance(raw, (int, float)):
        val = float(raw)
    else:
        raise ValueError(
            f"FLUX_GIT_INDEX_LOCK_TIMEOUT must be a finite number in [{min_val}, {max_val}], got {raw!r}"
        )
    if not math.isfinite(val) or val < min_val or val > max_val:
        raise ValueError(
            f"FLUX_GIT_INDEX_LOCK_TIMEOUT must be a finite number in [{min_val}, {max_val}], got {raw!r}"
        )
    return val


def resolve_git_dir(repo_dir: str | Path, *, env: dict[str, str] | None = None) -> Path:
    repo = Path(repo_dir)
    raw = subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "--git-dir"],
        text=True,
        env=env,
    ).strip()
    git_dir = Path(raw)
    if not git_dir.is_absolute():
        git_dir = (repo / git_dir).resolve()
    return git_dir


def _strip_single_newline(raw: str) -> str:
    if raw.endswith("\r\n"):
        return raw[:-2]
    if raw.endswith("\n"):
        return raw[:-1]
    return raw


def _resolve_literal_path(repo: Path, raw_path: str) -> Path:
    p = Path(raw_path)
    full = p if p.is_absolute() else (repo / p)
    return Path(os.path.realpath(str(full)))


def resolve_git_index_path(repo_dir: str | Path, *, env: dict[str, str] | None = None) -> Path:
    """B31-05 & B09: Resolve the effective Git index path literally (never stripping spaces from
    `GIT_INDEX_FILE` and stripping only the trailing newline delimiter from `git rev-parse`)."""
    repo = Path(repo_dir)
    effective_env = env if env is not None else os.environ
    custom = effective_env.get("GIT_INDEX_FILE")
    if custom is not None and custom != "":
        return _resolve_literal_path(repo, custom)
    raw = _strip_single_newline(subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "--git-path", "index"],
        text=True,
        env=env,
    ))
    return _resolve_literal_path(repo, raw)


def validate_default_git_index(repo_dir: str | Path, *, env: dict[str, str] | None = None, context: str = "release operation") -> Path:
    """B32-04 & B09: Validate that `GIT_INDEX_FILE`, if set in `env`, literally resolves to the
    repository's own default Git index (`<git-dir>/index`). Rejects leading/trailing/all-whitespace
    and alternate index overrides so Git and the atomic synchronizer always target the same file."""
    repo = Path(repo_dir)
    effective_env = dict(env) if env is not None else dict(os.environ)
    clean_env = dict(effective_env)
    clean_env.pop("GIT_INDEX_FILE", None)
    default_idx = resolve_git_index_path(repo, env=clean_env)
    raw_custom = effective_env.get("GIT_INDEX_FILE")
    if raw_custom is not None and raw_custom != "":
        if raw_custom.strip() == "":
            raise ValueError(
                f"Whitespace-only GIT_INDEX_FILE={raw_custom!r} is not supported for {context} in {repo} "
                f"(expected default index {default_idx}); unset GIT_INDEX_FILE and retry."
            )
        effective_idx = resolve_git_index_path(repo, env=effective_env)
        if effective_idx != default_idx:
            raise ValueError(
                f"Custom GIT_INDEX_FILE={raw_custom!r} is not supported for {context} in {repo} "
                f"(expected default index {default_idx}); unset GIT_INDEX_FILE and retry."
            )
    return default_idx


def _fsync_dir_checked(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def _record_displaced_index_cleanup(lock_path: Path, displaced_identity: tuple[int, int], reason: str, marker_hint: str | Path | None) -> Path:
    """B32-13 & R55 B-03: Persist a cleanup record durably (including parent-directory fsync)
    when a displaced old Git index cannot be unlinked from `index.lock` after a Darwin
    RENAME_SWAP, failing closed if the cleanup record or directory sync cannot be persisted."""
    rec_path = lock_path.parent / f".{lock_path.name}.displaced-cleanup.json"
    payload = json.dumps(
        {
            "lock_path": str(lock_path),
            "displaced_dev": displaced_identity[0],
            "displaced_ino": displaced_identity[1],
            "reason": reason,
            "marker_hint": str(marker_hint) if marker_hint else None,
        },
        indent=2,
        sort_keys=True,
    ) + "\n"
    fd, tmp = tempfile.mkstemp(prefix=f".{rec_path.name}.", suffix=".tmp", dir=str(rec_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, rec_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _fsync_dir_checked(rec_path.parent)
    return rec_path


def _publish_owned_lock_over_index(
    lock_fd: int,
    lock_identity: tuple[int, int],
    lock_path: Path,
    index_path: Path,
    new_bytes: bytes,
    *,
    marker_hint: str | Path | None = None,
) -> bool:
    """B31-01: Write `new_bytes` to the open owned `lock_fd`, keep `lock_fd` open through
    publication so its inode cannot be reused, verify `lock_path` still points to `lock_identity`
    immediately before publication, and on Darwin use RENAME_SWAP with post-swap identity
    verification + reverse-swap recovery so another writer's `index.lock` can NEVER be installed
    over `index_path` or silently discarded."""
    hint = f"; retaining sync journal {marker_hint}" if marker_hint else ""

    def _verify_lock_path_identity() -> bool:
        try:
            cur_st = os.lstat(lock_path)
            return (cur_st.st_dev, cur_st.st_ino) == lock_identity
        except OSError:
            return False

    if not _verify_lock_path_identity():
        sys.stderr.write(
            f"❌ Refusing Git index publication: {lock_path} disappeared or was replaced by another writer "
            f"(expected {lock_identity}); preserving foreign lock{hint}.\n"
        )
        return False

    os.lseek(lock_fd, 0, os.SEEK_SET)
    os.ftruncate(lock_fd, 0)
    write_all_checked(lock_fd, new_bytes)

    if not _verify_lock_path_identity():
        sys.stderr.write(
            f"❌ Refusing Git index publication after write: {lock_path} changed identity "
            f"(expected {lock_identity}); preserving foreign lock{hint}.\n"
        )
        return False

    # Keep `lock_fd` open across rename/swap so `lock_identity` remains pinned in the kernel!
    used_checked_swap = False
    if sys.platform == "darwin" and os.path.lexists(index_path):
        try:
            import ctypes as _ct_idx
            orig_idx_st = os.lstat(index_path)
            orig_idx_id = (orig_idx_st.st_dev, orig_idx_st.st_ino)
            _libc_idx = _ct_idx.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
            _libc_idx.renameatx_np.argtypes = [
                _ct_idx.c_int, _ct_idx.c_char_p, _ct_idx.c_int, _ct_idx.c_char_p, _ct_idx.c_uint
            ]
            _libc_idx.renameatx_np.restype = _ct_idx.c_int
            if _libc_idx.renameatx_np(-2, os.fsencode(str(lock_path)), -2, os.fsencode(str(index_path)), 0x00000002) == 0:
                used_checked_swap = True
                try:
                    live_idx_st = os.lstat(index_path)
                    live_idx_id = (live_idx_st.st_dev, live_idx_st.st_ino)
                except OSError:
                    live_idx_id = None
                if live_idx_id != lock_identity:
                    # B33-07: Either a foreign lock raced OR lstat(index_path) failed transiently!
                    # Check the reverse swap return value AND both resulting identities:
                    # - If reversal succeeds and our OWN `lock_identity` returns to `lock_path`,
                    #   unlink our verified lock so we never strand it!
                    # - If reversal fails or either identity cannot be verified, journal the
                    #   unresolved placement with exact paths instead of claiming a clean restore!
                    rev_verified = False
                    rev_reason = ""
                    try:
                        disp_st = os.lstat(lock_path)
                        disp_id = (disp_st.st_dev, disp_st.st_ino)
                    except OSError as disp_err:
                        disp_id = None
                        rev_reason = f"lstat({lock_path}) failed: {disp_err}"
                    if disp_id == orig_idx_id:
                        rev_rc = _libc_idx.renameatx_np(
                            -2, os.fsencode(str(lock_path)), -2, os.fsencode(str(index_path)), 0x00000002
                        )
                        if rev_rc != 0:
                            rev_err = _ct_idx.get_errno()
                            rev_reason = f"reverse RENAME_SWAP failed (rc={rev_rc}, errno={rev_err})"
                        else:
                            try:
                                post_idx_st = os.lstat(index_path)
                                post_idx_id = (post_idx_st.st_dev, post_idx_st.st_ino)
                            except OSError as pi_err:
                                post_idx_id = None
                                rev_reason = f"post-reverse lstat({index_path}) failed: {pi_err}"
                            try:
                                post_lock_st = os.lstat(lock_path)
                                post_lock_id = (post_lock_st.st_dev, post_lock_st.st_ino)
                            except OSError:
                                post_lock_id = None
                            if post_idx_id == orig_idx_id:
                                rev_verified = True
                                if post_lock_id == lock_identity:
                                    # Our own owned lock inode returned to `index.lock`! Remove it
                                    # cleanly so subsequent Git operations are not blocked.
                                    try:
                                        os.unlink(lock_path)
                                    except FileNotFoundError:
                                        pass
                                    except OSError as rm_own_err:
                                        rec_p = _record_displaced_index_cleanup(
                                            lock_path, lock_identity, f"unlink restored owned lock failed: {rm_own_err}", marker_hint
                                        )
                                        sys.stderr.write(
                                            f"❌ Restored original Git index at {index_path}, but failed to remove "
                                            f"our own lock {lock_path} (identity={lock_identity}: {rm_own_err}; "
                                            f"cleanup record={rec_p}){hint}.\n"
                                        )
                                        return False
                            else:
                                if not rev_reason:
                                    rev_reason = (
                                        f"post-reverse {index_path} identity={post_idx_id} != original={orig_idx_id} "
                                        f"({lock_path} identity={post_lock_id})"
                                    )
                    else:
                        if not rev_reason:
                            rev_reason = (
                                f"displaced {lock_path} identity={disp_id} != original={orig_idx_id}; "
                                f"live {index_path} identity={live_idx_id}"
                            )
                    if rev_verified:
                        sys.stderr.write(
                            f"❌ Detected unverified or foreign lock swap on {lock_path}; verified original index restored at {index_path}{hint}.\n"
                        )
                    else:
                        rec_p = _record_displaced_index_cleanup(
                            lock_path, orig_idx_id, f"unverified reverse swap: {rev_reason}", marker_hint
                        )
                        sys.stderr.write(
                            f"❌ Post-swap Git index verification failed and rollback could not be verified "
                            f"(index={index_path}, lock={lock_path}, reason={rev_reason}; cleanup record={rec_p}){hint}.\n"
                        )
                    return False
                # Verified: `index_path` now holds our exact `lock_identity`! Remove displaced old index
                # ONLY if `lock_path` still holds `orig_idx_id`. Handle missing path separately from
                # read/unlink errors so a surviving displaced index at `index.lock` NEVER retires the
                # sync journal silently (B32-13), and fsync the index parent directory before returning
                # success so the published entry is crash-durable (R55 B-03)!
                try:
                    disp_st = os.lstat(lock_path)
                except FileNotFoundError:
                    try:
                        _fsync_dir_checked(index_path.parent)
                    except OSError as sync_err:
                        sys.stderr.write(
                            f"❌ Published Git index at {index_path}, but parent directory fsync failed ({sync_err}){hint}.\n"
                        )
                        return False
                    return True
                except OSError as stat_err:
                    try:
                        rec_p = _record_displaced_index_cleanup(lock_path, orig_idx_id, f"lstat failed: {stat_err}", marker_hint)
                    except OSError as rec_err:
                        sys.stderr.write(
                            f"❌ Published new Git index, failed to inspect displaced {lock_path} ({stat_err}), "
                            f"AND failed to persist cleanup record ({rec_err}){hint}.\n"
                        )
                        return False
                    sys.stderr.write(
                        f"❌ Published new Git index, but could not inspect displaced old index at {lock_path} "
                        f"(expected displaced identity={orig_idx_id}: {stat_err}); "
                        f"cleanup record={rec_p}{hint}.\n"
                    )
                    return False
                if (disp_st.st_dev, disp_st.st_ino) == orig_idx_id:
                    try:
                        if os.environ.get("FLUX_TEST_FAIL_DISPLACED_INDEX_LOCK_UNLINK") == "1":
                            raise OSError(errno.EIO, "Injected displaced index.lock unlink failure")
                        os.unlink(lock_path)
                    except FileNotFoundError:
                        pass
                    except OSError as unlink_err:
                        try:
                            rec_p = _record_displaced_index_cleanup(lock_path, orig_idx_id, f"unlink failed: {unlink_err}", marker_hint)
                        except OSError as rec_err:
                            sys.stderr.write(
                                f"❌ Published new Git index, failed to remove displaced {lock_path} ({unlink_err}), "
                                f"AND failed to persist cleanup record ({rec_err}){hint}.\n"
                            )
                            return False
                        sys.stderr.write(
                            f"❌ Published new Git index, but failed to remove displaced old index at {lock_path} "
                            f"(displaced identity={orig_idx_id}: {unlink_err}); remove {lock_path} only after "
                            f"confirming its dev:ino matches {orig_idx_id} (cleanup record={rec_p}){hint}.\n"
                        )
                        return False
                try:
                    _fsync_dir_checked(index_path.parent)
                except OSError as sync_err:
                    sys.stderr.write(
                        f"❌ Published Git index at {index_path}, but parent directory fsync failed ({sync_err}){hint}.\n"
                    )
                    return False
                return True
        except OSError as swap_err:
            if used_checked_swap:
                sys.stderr.write(
                    f"❌ Git index publication failed after Darwin RENAME_SWAP ({swap_err}){hint}.\n"
                )
                return False

    if not used_checked_swap:
        if not _verify_lock_path_identity():
            sys.stderr.write(
                f"❌ Refusing Git index replace: {lock_path} changed identity right before replace{hint}.\n"
            )
            return False
        os.replace(lock_path, index_path)
        try:
            _fsync_dir_checked(index_path.parent)
        except OSError as sync_err:
            sys.stderr.write(
                f"❌ Published Git index at {index_path}, but parent directory fsync failed ({sync_err}){hint}.\n"
            )
            return False
    return True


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


def verify_head_branch_target(
    repo_dir: str | Path,
    expected_branch_ref: str,
    *,
    expected_oid: str | None = None,
    env: dict[str, str] | None = None,
) -> tuple[bool, str]:
    """Verify HEAD is symbolically attached to `expected_branch_ref` (using `symref-verify`)
    and optionally that both `expected_branch_ref` and `HEAD` resolve to `expected_oid`."""
    sym = subprocess.run(
        ["git", "-C", str(repo_dir), "symbolic-ref", "-q", "HEAD"],
        capture_output=True,
        text=True,
        env=env,
    )
    actual_ref = sym.stdout.strip() if sym.returncode == 0 else "<detached>"
    if sym.returncode != 0 or actual_ref != expected_branch_ref:
        return False, f"HEAD points to {actual_ref!r} instead of {expected_branch_ref!r}"
    sv = subprocess.run(
        ["git", "-C", str(repo_dir), "update-ref", "--no-deref", "--stdin"],
        input=f"symref-verify HEAD {expected_branch_ref}\n",
        capture_output=True,
        text=True,
        env=env,
    )
    if sv.returncode != 0:
        return False, (sv.stderr.strip() or f"symref-verify HEAD {expected_branch_ref} failed")
    if expected_oid is not None:
        branch_oid = _git_out(repo_dir, "rev-parse", "--verify", expected_branch_ref, env=env).strip()
        head_oid = _git_out(repo_dir, "rev-parse", "--verify", "HEAD", env=env).strip()
        if branch_oid != expected_oid or head_oid != expected_oid:
            return (
                False,
                f"branch {expected_branch_ref} ({branch_oid[:12]}) / HEAD ({head_oid[:12]}) != expected {expected_oid[:12]}",
            )
    return True, ""


def advance_branch_ref_checked(
    repo_dir: str | Path,
    expected_branch_ref: str,
    new_commit: str,
    old_head: str,
    commit_msg: str,
    *,
    env: dict[str, str] | None = None,
) -> None:
    """B33-11: Atomically verify HEAD is symbolically attached to `expected_branch_ref` AND
    compare-and-swap `expected_branch_ref` from `old_head` to `new_commit` without any race window.

    Git's `update-ref --stdin` forbids combining `symref-verify HEAD <ref>` and `update <ref>` in
    one transaction (`multiple updates for 'HEAD' including one via its referent`). On Git's `files`
    ref backend, we follow Git's own ref lock protocol: acquire `HEAD.lock` (`O_CREAT|O_EXCL`),
    verify `HEAD` literally points to `ref: <expected_branch_ref>`, acquire `<ref>.lock`, verify
    `<expected_branch_ref>` resolves to `old_head`, atomically replace `<ref>` via `os.replace`,
    append reflog entries, and release `HEAD.lock` in `finally` — so NO concurrent branch switch can
    ever slip between HEAD verification and branch ref update!"""
    ok, reason = verify_head_branch_target(
        repo_dir, expected_branch_ref, expected_oid=old_head, env=env
    )
    if not ok:
        raise RuntimeError(f"Refusing branch ref update: {reason}")
    if not expected_branch_ref.startswith("refs/heads/") or ".." in expected_branch_ref:
        raise RuntimeError(f"Invalid branch ref for atomic update: {expected_branch_ref!r}")
    if not re.fullmatch(r"[0-9a-f]{40}", new_commit) or not re.fullmatch(r"[0-9a-f]{40}", old_head):
        raise RuntimeError(f"Invalid commit OIDs for atomic update: old={old_head!r} new={new_commit!r}")
    # Verify new_commit is a real commit object before taking any ref locks.
    chk_new = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "--verify", f"{new_commit}^{{commit}}"],
        capture_output=True,
        text=True,
        env=env,
    )
    if chk_new.returncode != 0 or chk_new.stdout.strip() != new_commit:
        raise RuntimeError(f"Target object {new_commit!r} is not a valid commit")

    fmt_res = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "--show-ref-format"],
        capture_output=True,
        text=True,
        env=env,
    )
    ref_format = fmt_res.stdout.strip() if fmt_res.returncode == 0 else "files"
    if ref_format != "files":
        # B34-04: Refuse before the first write on ref backends that cannot atomically guard
        # symbolic HEAD together with the target branch ref update (e.g. reftable), so a
        # concurrent branch switch can never leave the release branch moved after failure.
        raise RuntimeError(
            f"Refusing atomic branch ref update on unsupported Git ref backend {ref_format!r}: "
            f"cannot atomically guard HEAD=={expected_branch_ref} together with branch CAS; "
            f"convert checkout to the 'files' ref format before running release commits."
        )

    repo_root_p = Path(repo_dir)

    def _git_path(rel: str) -> Path:
        raw_p = _git_out(repo_dir, "rev-parse", "--git-path", rel, env=env).strip()
        p = Path(raw_p)
        return p if p.is_absolute() else (repo_root_p / p)

    head_path = _git_path("HEAD")
    ref_path = _git_path(expected_branch_ref)
    head_lock = head_path.with_name(head_path.name + ".lock")
    ref_lock = ref_path.with_name(ref_path.name + ".lock")

    timeout_s = parse_git_index_lock_timeout()
    deadline = time.monotonic() + timeout_s

    # B34-03: Install catchable termination signal handlers BEFORE acquiring the first Git ref
    # lock, deferring signals around O_EXCL lock creation until owner identity is recorded, so
    # SIGTERM/SIGHUP/SIGINT during lock wait ALWAYS unwinds through `finally` and removes only
    # owned lockfiles (verified by st_dev/st_ino).
    _ref_pending_sig: list[int] = []
    _ref_defer_depth = [0]
    _prev_sig_handlers: dict[int, object] = {}

    class _RefLockInterrupted(BaseException):
        def __init__(self, signum: int) -> None:
            super().__init__(f"Interrupted by signal {signum}")
            self.signum = signum

    def _on_ref_signal(signum: int, _frame: object) -> None:
        if not _ref_pending_sig:
            _ref_pending_sig.append(signum)
        if _ref_defer_depth[0] == 0:
            raise _RefLockInterrupted(signum)

    def _check_ref_signal() -> None:
        if _ref_pending_sig:
            raise _RefLockInterrupted(_ref_pending_sig[0])

    for _sig_name in ("SIGTERM", "SIGHUP", "SIGINT"):
        _sig = getattr(signal, _sig_name, None)
        if _sig is not None:
            try:
                _prev_sig_handlers[_sig] = signal.getsignal(_sig)
                signal.signal(_sig, _on_ref_signal)
            except (ValueError, OSError):
                pass

    def _acquire_excl_lock(lock_p: Path, label: str, slot: list[tuple[int | None, tuple[int, int] | None]]) -> tuple[int, tuple[int, int]]:
        lock_p.parent.mkdir(parents=True, exist_ok=True)
        while True:
            _check_ref_signal()
            _ref_defer_depth[0] += 1
            try:
                try:
                    lfd = os.open(str(lock_p), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600)
                except FileExistsError:
                    lfd = None
                if lfd is not None:
                    st = os.fstat(lfd)
                    ident = (st.st_dev, st.st_ino)
                    slot[0] = (lfd, ident)
            finally:
                _ref_defer_depth[0] -= 1
            if slot[0][0] is not None:
                lfd, ident = slot[0][0], slot[0][1]
                assert lfd is not None and ident is not None
                _check_ref_signal()
                if timeout_s > 0 and time.monotonic() > deadline:
                    raise RuntimeError(
                        f"Timed out waiting for Git {label} lock {lock_p} after {timeout_s:g}s"
                    )
                return lfd, ident
            _check_ref_signal()
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise RuntimeError(
                    f"Timed out waiting for Git {label} lock {lock_p} after {timeout_s:g}s"
                )
            time.sleep(min(0.05, rem))

    def _unlink_owned_lock(lock_p: Path, expected_id: tuple[int, int] | None) -> None:
        if expected_id is None:
            return
        try:
            st = os.lstat(lock_p)
            if (st.st_dev, st.st_ino) == expected_id:
                os.unlink(lock_p)
        except OSError:
            pass

    head_slot: list[tuple[int | None, tuple[int, int] | None]] = [(None, None)]
    ref_slot: list[tuple[int | None, tuple[int, int] | None]] = [(None, None)]
    ref_committed = False
    try:
        try:
            head_fd, head_id = _acquire_excl_lock(head_lock, "HEAD", head_slot)
            _check_ref_signal()
            try:
                head_raw = head_path.read_text(encoding="utf-8").strip()
            except OSError as exc:
                raise RuntimeError(f"Could not read {head_path} under HEAD.lock: {exc}") from exc
            if head_raw != f"ref: {expected_branch_ref}":
                raise RuntimeError(
                    f"Atomic HEAD precondition failed under HEAD.lock: HEAD is {head_raw!r}, "
                    f"expected 'ref: {expected_branch_ref}'; leaving {expected_branch_ref} untouched"
                )

            ref_fd, ref_id = _acquire_excl_lock(ref_lock, expected_branch_ref, ref_slot)
            _check_ref_signal()
            cur_ref_res = subprocess.run(
                ["git", "-C", str(repo_dir), "rev-parse", "--verify", f"{expected_branch_ref}^{{commit}}"],
                capture_output=True,
                text=True,
                env=env,
            )
            cur_oid = cur_ref_res.stdout.strip() if cur_ref_res.returncode == 0 else ""
            if cur_oid != old_head:
                raise RuntimeError(
                    f"Atomic ref CAS mismatch for {expected_branch_ref}: live OID {cur_oid!r} != expected {old_head!r}"
                )
            _ref_defer_depth[0] += 1
            try:
                expected_ref_payload = f"{new_commit}\n".encode("ascii")
                write_all_checked(ref_fd, expected_ref_payload)
                # B35-02: Optional deterministic test seams to simulate external lock replacement
                # before final identity verification and publication.
                if os.environ.get("FLUX_TEST_REPLACE_REF_LOCK_BEFORE_PUBLISH") == "1":
                    try:
                        os.unlink(ref_lock)
                    except OSError:
                        pass
                    ref_lock.write_text("", encoding="ascii")
                if os.environ.get("FLUX_TEST_REPLACE_HEAD_LOCK_BEFORE_PUBLISH") == "1":
                    try:
                        os.unlink(head_lock)
                    except OSError:
                        pass
                    head_lock.write_text("", encoding="ascii")
                # B35-02: Keep BOTH lock descriptors open until AFTER verifying live pathname
                # `(st_dev, st_ino)` for BOTH HEAD.lock and refs/heads/<branch>.lock (preventing
                # inode reuse while we hold the FDs), verifying HEAD still points to the branch,
                # and verifying the lockfile bytes before publishing!
                try:
                    cur_head_lstat = os.lstat(head_lock)
                except OSError as exc:
                    raise RuntimeError(f"HEAD.lock disappeared before branch publication: {exc}") from exc
                if (cur_head_lstat.st_dev, cur_head_lstat.st_ino) != head_id:
                    raise RuntimeError(
                        f"HEAD.lock was replaced by another writer before branch publication "
                        f"(observed={(cur_head_lstat.st_dev, cur_head_lstat.st_ino)}, owned={head_id}); "
                        f"leaving {expected_branch_ref} untouched"
                    )
                if head_path.read_text(encoding="utf-8").strip() != f"ref: {expected_branch_ref}":
                    raise RuntimeError(f"HEAD moved away from {expected_branch_ref} before branch publication")
                try:
                    cur_ref_lstat = os.lstat(ref_lock)
                except OSError as exc:
                    raise RuntimeError(f"{ref_lock} disappeared before branch publication: {exc}") from exc
                if (cur_ref_lstat.st_dev, cur_ref_lstat.st_ino) != ref_id:
                    raise RuntimeError(
                        f"{ref_lock} was replaced by another writer before branch publication "
                        f"(observed={(cur_ref_lstat.st_dev, cur_ref_lstat.st_ino)}, owned={ref_id}); "
                        f"refusing to install foreign lockfile as {expected_branch_ref}"
                    )
                if ref_lock.read_bytes() != expected_ref_payload:
                    raise RuntimeError(
                        f"{ref_lock} contents diverged before branch publication; leaving {expected_branch_ref} untouched"
                    )
                # Keep `ref_fd` open across `os.replace` so our inode remains pinned; close only after swap!
                os.replace(ref_lock, ref_path)
                ref_committed = True
                try:
                    os.close(ref_fd)
                finally:
                    ref_slot[0] = (None, ref_slot[0][1])
            finally:
                _ref_defer_depth[0] -= 1
            # R55 B-04: Parent-directory fsync is mandatory for branch-ref crash durability;
            # fail closed on EIO/ENOSPC instead of swallowing OSError and reporting success!
            try:
                _fsync_dir_checked(ref_path.parent)
            except OSError as sync_exc:
                raise RuntimeError(
                    f"Advanced {expected_branch_ref} to {new_commit[:12]}, but parent directory fsync failed ({sync_exc})"
                ) from sync_exc

            # Best-effort Git reflog update matching Git's format while still holding HEAD.lock.
            ident_res = subprocess.run(
                ["git", "-C", str(repo_dir), "var", "GIT_COMMITTER_IDENT"],
                capture_output=True,
                text=True,
                env=env,
            )
            ident_str = ident_res.stdout.strip() if ident_res.returncode == 0 and ident_res.stdout.strip() else f"FluxMarkdown <noreply@local> {int(time.time())} +0000"
            safe_msg = re.sub(r"[\r\n]+", " ", f"commit: {commit_msg}").strip()
            reflog_line = f"{old_head} {new_commit} {ident_str}\t{safe_msg}\n".encode("utf-8")
            for log_rel in (f"logs/{expected_branch_ref}", "logs/HEAD"):
                try:
                    lp = _git_path(log_rel)
                    if lp.is_file() and not lp.is_symlink():
                        with open(lp, "ab") as lfh:
                            lfh.write(reflog_line)
                except OSError:
                    pass
        finally:
            _ref_defer_depth[0] += 1
            try:
                cur_ref_fd, cur_ref_id = ref_slot[0]
                if cur_ref_fd is not None:
                    try:
                        os.close(cur_ref_fd)
                    except OSError:
                        pass
                if not ref_committed:
                    _unlink_owned_lock(ref_lock, cur_ref_id)
                cur_head_fd, cur_head_id = head_slot[0]
                if cur_head_fd is not None:
                    try:
                        os.close(cur_head_fd)
                    except OSError:
                        pass
                _unlink_owned_lock(head_lock, cur_head_id)
            finally:
                _ref_defer_depth[0] -= 1
                for _sig, _prev in _prev_sig_handlers.items():
                    try:
                        signal.signal(_sig, _prev)
                    except (ValueError, OSError):
                        pass
    except _RefLockInterrupted as exc:
        raise SystemExit(128 + exc.signum)
    if _ref_pending_sig:
        raise SystemExit(128 + _ref_pending_sig[0])

    post_ok, post_reason = verify_head_branch_target(
        repo_dir, expected_branch_ref, expected_oid=new_commit, env=env
    )
    if not post_ok:
        raise RuntimeError(
            f"Branch changed right after advancing {expected_branch_ref} to {new_commit[:12]}: {post_reason}"
        )


def verify_live_index_reconciled(
    repo_dir: str | Path,
    entries_map: dict[str, dict[str, str]],
    *,
    env: dict[str, str] | None = None,
    allow_nondefault_index: bool = False,
) -> tuple[bool, list[str]]:
    """Return `(True, [])` iff NO tracked path in `entries_map` remains stuck at its stale
    `(orig_idx_mode, orig_idx_oid)` stage-0 entry when `new` differs from `orig`."""
    if not allow_nondefault_index:
        validate_default_git_index(repo_dir, env=env, context="Git index reconciliation check")
        if env is not None:
            env = dict(env)
            env.pop("GIT_INDEX_FILE", None)
        else:
            env = dict(os.environ)
            env.pop("GIT_INDEX_FILE", None)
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
        if orig_m == "" and orig_o == "":
            if len(stage_lines) == 0:
                stale.append(rel)
        elif len(stage_lines) == 1:
            pm = stage_lines[0].split("\t", 1)[0].split()
            if len(pm) >= 3 and pm[2] == "0" and pm[0] == orig_m and pm[1] == orig_o:
                stale.append(rel)
    return (len(stale) == 0), stale


def sync_git_index_entries_atomically(
    repo_dir: str | Path,
    entries_map: dict[str, dict[str, str]],
    *,
    lock_timeout: float | str | None = 5.0,
    allow_test_partial: bool = False,
    marker_hint: str | Path | None = None,
    on_before_write: Callable[[bytes], None] | None = None,
    on_after_lock_acquired: Callable[[Path], None] | None = None,
    expected_branch_ref: str | None = None,
    expected_head_oid: str | None = None,
    env: dict[str, str] | None = None,
    allow_nondefault_index: bool = False,
) -> tuple[bool, list[str]]:
    """Acquire Git's real `index.lock` exclusively (`O_CREAT | O_EXCL`) with catchable termination
    signals deferred across lock ownership, copy `.git/index` into a private scratch index, update
    ONLY entries whose live stage-0 `(mode, oid)` still equals the exact recorded pre-commit
    `(orig_idx_mode, orig_idx_oid)`, write the updated index completely via `write_all_checked`,
    and atomically `os.replace` `index.lock` over `index`. On interruption or error, verify
    `(st_dev, st_ino)` before unlinking `index.lock` so a foreign lock is never deleted."""
    validated_timeout = parse_git_index_lock_timeout(lock_timeout)
    base_env = (env.copy() if env is not None else os.environ.copy())
    repo_path = Path(repo_dir)
    if not allow_nondefault_index:
        validate_default_git_index(repo_path, env=base_env, context="atomic Git index synchronization")
        base_env.pop("GIT_INDEX_FILE", None)
    if not entries_map:
        return True, []

    git_dir = resolve_git_dir(repo_path, env=base_env)
    index_path = resolve_git_index_path(repo_path, env=base_env)
    lock_path = Path(f"{index_path}.lock")

    can_defer_signals = threading.current_thread() is threading.main_thread()
    deferred_signals: list[int] = []
    prev_handlers: dict[int, object] = {}

    def _defer_sig(signum: int, _frame: object) -> None:
        if not deferred_signals:
            deferred_signals.append(signum)

    lock_fd: int | None = None
    lock_identity: tuple[int, int] | None = None
    scratch_idx: str | None = None
    updated_any = False
    incomplete_rels: list[str] = []
    synced_rels: list[str] = []
    lock_replaced = False

    def _release_owned_lock_verified() -> None:
        nonlocal lock_fd, lock_identity, lock_replaced
        if lock_fd is not None:
            try:
                os.close(lock_fd)
            except OSError:
                pass
            lock_fd = None
        if not lock_replaced and lock_identity is not None:
            try:
                cur_st = os.lstat(lock_path)
                if (cur_st.st_dev, cur_st.st_ino) == lock_identity:
                    os.unlink(lock_path)
                else:
                    sys.stderr.write(
                        f"⚠️  Refusing to unlink {lock_path}: inode changed "
                        f"(owned={lock_identity}, current={(cur_st.st_dev, cur_st.st_ino)}); "
                        "verify no active Git writer owns it before removing.\n"
                    )
            except FileNotFoundError:
                pass
            except OSError as rm_err:
                sys.stderr.write(
                    f"⚠️  Could not remove Git index lock {lock_path} ({rm_err}); "
                    "verify no active Git writer (e.g. `lsof` on index.lock) before manual removal.\n"
                )
            lock_identity = None

    def _check_interrupted(stage: str) -> None:
        if deferred_signals:
            sig = deferred_signals[0]
            hint = f"; preserved sync journal {marker_hint} for retry" if marker_hint else ""
            sys.stderr.write(
                f"⚠️  Interrupted by signal {sig} during Git index sync ({stage}); "
                f"releasing owned index lock{hint}. "
                f"(After a hard crash, verify no active Git writer owns {lock_path} before removing it.)\n"
            )
            raise SystemExit(128 + sig)

    try:
        if can_defer_signals:
            for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                prev_handlers[sig] = signal.getsignal(sig)
                signal.signal(sig, _defer_sig)

        # B33-15: Bound every wait slice to remaining time, check expiry BEFORE every retry AND
        # immediately AFTER acquiring `index.lock` (releasing ONLY our recorded owned lock inode on
        # expiry!) so a late lock acquisition never mutates the live index past the timeout!
        deadline = time.monotonic() + validated_timeout
        first_probe = True
        while True:
            _check_interrupted("waiting-for-lock")
            if not first_probe and time.monotonic() >= deadline:
                hint = f"; retaining sync journal {marker_hint}" if marker_hint else ""
                sys.stderr.write(
                    f"⚠️  Timed out waiting for Git index lock {lock_path}{hint}. "
                    f"(If a prior process crashed hard, verify no active Git writer owns {lock_path} before removing it.)\n"
                )
                return False, sorted(entries_map.keys())
            first_probe = False
            try:
                lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600)
                st = os.fstat(lock_fd)
                lock_identity = (st.st_dev, st.st_ino)
                if validated_timeout > 0 and time.monotonic() > deadline:
                    _release_owned_lock_verified()
                    hint = f"; retaining sync journal {marker_hint}" if marker_hint else ""
                    sys.stderr.write(
                        f"⚠️  Timed out right after acquiring Git index lock {lock_path}; released owned lock{hint}.\n"
                    )
                    return False, sorted(entries_map.keys())
                break
            except FileExistsError:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    hint = f"; retaining sync journal {marker_hint}" if marker_hint else ""
                    sys.stderr.write(
                        f"⚠️  Timed out waiting for Git index lock {lock_path}{hint}. "
                        f"(If a prior process crashed hard, verify no active Git writer owns {lock_path} before removing it.)\n"
                    )
                    return False, sorted(entries_map.keys())
                time.sleep(min(0.05, rem))

        if on_after_lock_acquired is not None:
            on_after_lock_acquired(lock_path)
        _check_interrupted("post-lock-acquire")

        if expected_branch_ref is not None:
            br_ok, br_reason = verify_head_branch_target(
                repo_path,
                expected_branch_ref,
                expected_oid=expected_head_oid,
                env=base_env,
            )
            if not br_ok:
                hint = f"; retaining sync journal {marker_hint}" if marker_hint else ""
                sys.stderr.write(
                    f"❌ Refusing Git index synchronization after branch/HEAD change ({br_reason}){hint}.\n"
                )
                return False, sorted(entries_map.keys())

        sfd, scratch_idx = tempfile.mkstemp(prefix="flux-git-sync-", dir=str(index_path.parent))
        os.close(sfd)
        if index_path.is_file():
            shutil.copy2(index_path, scratch_idx)
        else:
            os.unlink(scratch_idx)
        sync_env = base_env.copy()
        sync_env["GIT_INDEX_FILE"] = scratch_idx
        ordered_rels = sorted(entries_map.keys())
        for idx_pos, rel in enumerate(ordered_rels):
            _check_interrupted(f"before-entry:{rel}")
            spec = entries_map[rel]
            orig_m, orig_o = spec["orig_idx_mode"], spec["orig_idx_oid"]
            new_m, new_o = spec["new_mode"], spec["new_oid"]
            stage_lines = [
                ln
                for ln in _git_out(repo_path, "ls-files", "--stage", "--", rel, env=sync_env).splitlines()
                if ln.strip()
            ]
            # Removal entry: new_mode == "" and new_oid == ""
            if new_m == "" and new_o == "":
                if len(stage_lines) == 0:
                    synced_rels.append(rel)
                    continue
                if len(stage_lines) != 1:
                    incomplete_rels.append(rel)
                    continue
                pm = stage_lines[0].split("\t", 1)[0].split()
                if len(pm) < 3 or pm[2] != "0":
                    incomplete_rels.append(rel)
                    continue
                if pm[0] == orig_m and pm[1] == orig_o:
                    subprocess.run(
                        ["git", "-C", str(repo_path), "update-index", "--force-remove", "--", rel],
                        env=sync_env,
                        check=True,
                    )
                    updated_any = True
                    synced_rels.append(rel)
                else:
                    incomplete_rels.append(rel)
                continue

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
                    and base_env.get("FLUX_TEST_HB_STOP_BETWEEN_INDEX_ENTRIES") == "1"
                ):
                    new_bytes = Path(scratch_idx).read_bytes()
                    if on_before_write is not None:
                        on_before_write(new_bytes)
                    pub_ok = _publish_owned_lock_over_index(
                        lock_fd,
                        lock_identity,
                        lock_path,
                        index_path,
                        new_bytes,
                        marker_hint=marker_hint,
                    )
                    os.close(lock_fd)
                    lock_fd = None
                    if not pub_ok:
                        lock_identity = None
                        return False, sorted(entries_map.keys())
                    lock_replaced = True
                    os._exit(97)
            else:
                incomplete_rels.append(rel)

        _check_interrupted("before-commit-index")

        if updated_any:
            subprocess.run(
                ["git", "-C", str(repo_path), "update-index", "-q", "--refresh"],
                env=sync_env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            _check_interrupted("before-write-lock")
            new_bytes = Path(scratch_idx).read_bytes()
            if on_before_write is not None:
                on_before_write(new_bytes)
            _check_interrupted("before-replace")
            pub_ok = _publish_owned_lock_over_index(
                lock_fd,
                lock_identity,
                lock_path,
                index_path,
                new_bytes,
                marker_hint=marker_hint,
            )
            os.close(lock_fd)
            lock_fd = None
            if not pub_ok:
                lock_identity = None
                return False, sorted(entries_map.keys())
            lock_replaced = True
        else:
            _release_owned_lock_verified()
            lock_replaced = True
    finally:
        _release_owned_lock_verified()
        if scratch_idx is not None:
            try:
                os.unlink(scratch_idx)
            except OSError:
                pass
        for sig, handler in prev_handlers.items():
            try:
                signal.signal(sig, handler)
            except (ValueError, OSError):
                pass

    if deferred_signals:
        raise SystemExit(128 + deferred_signals[0])

    if incomplete_rels:
        sys.stderr.write(
            f"⚠️  Preserved concurrent index edit(s) on {incomplete_rels!r} during Git index synchronization.\n"
        )
    return True, incomplete_rels
PY_GIT_INDEX_SYNC
export FLUX_GIT_INDEX_SYNC_PY

validate_git_index_lock_timeout() {
    python3 - <<'PY_VAL_IDX_TO'
import os, sys
ns = {}
exec(os.environ["FLUX_GIT_INDEX_SYNC_PY"], ns)
try:
    ns["parse_git_index_lock_timeout"]()
except ValueError as exc:
    sys.exit(f"❌ {exc}")
PY_VAL_IDX_TO
}

# B32-04 & B09: Enforce that GIT_INDEX_FILE (if set) literally resolves to the target repository's
# own default `<git-dir>/index` before any inspection, recovery, or ref update, then unset a
# validated override so all subsequent subprocesses consistently target the default index.
require_default_git_index_for_repo() {
    local repo_dir="${1:-.}"
    local context="${2:-release operation}"
    if [ "${GIT_INDEX_FILE+x}" = "x" ] && [ -n "$GIT_INDEX_FILE" ]; then
        python3 - "$repo_dir" "$context" <<'PY_REQ_DEF_IDX'
import os, sys
ns = {}
exec(os.environ["FLUX_GIT_INDEX_SYNC_PY"], ns)
try:
    ns["validate_default_git_index"](sys.argv[1], context=sys.argv[2])
except ValueError as exc:
    sys.exit(f"❌ Error: {exc}")
PY_REQ_DEF_IDX
        unset GIT_INDEX_FILE
    fi
}

require_unredirected_git_env() {
    local context="${1:-release operation}"
    local var_name
    for var_name in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE; do
        if [ "${!var_name+x}" = "x" ] && [ -n "${!var_name}" ]; then
            echo "❌ Error: Redirected Git environment variable ${var_name} is not supported during ${context}; unset ${var_name} and run from the target checkout." >&2
            return 1
        fi
    done
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE
}

# R43 F-01: Reject inherited Git repository-redirection environment variables and bind physical
# script root, current working directory, and `git rev-parse --show-toplevel` BEFORE any lock,
# preflight read, or ref/file mutation so release preparation can never edit one checkout while
# advancing another clone's Git state.
require_unredirected_release_checkout() {
    local expected_root="$1"
    local context="${2:-release operation}"
    require_unredirected_git_env "$context" || return 1

    # Validate non-default GIT_INDEX_FILE early against PWD (read-only) so invalid index overrides
    # always report a clear GIT_INDEX_FILE rejection before checkout-root validation.
    require_default_git_index_for_repo "$PWD" "$context"

    local phys_expected phys_cwd git_top phys_top
    phys_expected=$(cd "$expected_root" && pwd -P) || {
        echo "❌ Error: Could not resolve physical repository root for ${context}: ${expected_root}" >&2
        return 1
    }
    phys_cwd=$(pwd -P)
    if [ "$phys_cwd" != "$phys_expected" ]; then
        echo "❌ Error: ${context} must run from repository root ${phys_expected} (current working directory is ${phys_cwd})." >&2
        return 1
    fi
    git_top=$(git rev-parse --show-toplevel 2>/dev/null) || {
        echo "❌ Error: Could not resolve Git repository top-level during ${context}." >&2
        return 1
    }
    phys_top=$(cd "$git_top" && pwd -P) || {
        echo "❌ Error: Could not resolve physical Git top-level (${git_top}) during ${context}." >&2
        return 1
    }
    if [ "$phys_top" != "$phys_expected" ] || [ "$phys_top" != "$phys_cwd" ]; then
        echo "❌ Error: Git top-level (${phys_top}) disagrees with checkout root (${phys_expected}) during ${context}; refusing cross-checkout operation." >&2
        return 1
    fi
    require_default_git_index_for_repo "$phys_expected" "$context"
}

# R51 B-01: Variant for scripts that legitimately support invocation from a nested subdirectory
# of the same checkout (e.g. `cd scripts && ./delete_release.sh`), while still rejecting ALL
# inherited Git redirection environment variables and cross-checkout invocations.
require_unredirected_release_checkout_or_subdir() {
    local expected_root="$1"
    local context="${2:-release operation}"
    require_unredirected_git_env "$context" || return 1

    local phys_expected phys_cwd git_top phys_top
    phys_expected=$(cd "$expected_root" && pwd -P) || {
        echo "❌ Error: Could not resolve physical repository root for ${context}: ${expected_root}" >&2
        return 1
    }
    phys_cwd=$(pwd -P)
    if [ "$phys_cwd" != "$phys_expected" ] && [[ "$phys_cwd" != "$phys_expected/"* ]]; then
        echo "❌ Error: ${context} must run inside checkout ${phys_expected} (current working directory is ${phys_cwd})." >&2
        return 1
    fi
    require_default_git_index_for_repo "$phys_expected" "$context"
    git_top=$(git rev-parse --show-toplevel 2>/dev/null) || {
        echo "❌ Error: Could not resolve Git repository top-level during ${context}." >&2
        return 1
    }
    phys_top=$(cd "$git_top" && pwd -P) || {
        echo "❌ Error: Could not resolve physical Git top-level (${git_top}) during ${context}." >&2
        return 1
    }
    if [ "$phys_top" != "$phys_expected" ]; then
        echo "❌ Error: Git top-level (${phys_top}) disagrees with checkout root (${phys_expected}) during ${context}; refusing cross-checkout operation." >&2
        return 1
    fi
}
