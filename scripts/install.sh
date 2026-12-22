#!/bin/bash

# Markdown QuickLook Installation Script
set -euo pipefail

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$DIR/.."
cd "$PROJECT_ROOT"

CONFIGURATION=${1:-Release}
SKIP_BUILD=${2:-false}
INSTALL_MODE=${3:-development}
EXPLICIT_APP_PATH=${4:-${APP_PATH:-}}

APP_DIR="${FLUX_INSTALL_APPDIR:-/Applications}"
DEFAULTS_BIN="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"
LSREGISTER_BIN="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
PLUGINKIT_BIN="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
LOCK_TIMEOUT="${FLUX_INSTALL_LOCK_TIMEOUT:-60}"

TEMP_QUICKLOOK_ENTITLEMENTS=""
STAGE_DIR=""
SWIFT_TMP_DIR=""
LOCK_FILE="$APP_DIR/.flux-install.flock"
LOCK_ACQUIRED=false
TARGET_APP="$APP_DIR/FluxMarkdown.app"
STAGED_OBJECT_ID=""
PLACED=false
QL_PREFS_SNAPSHOT=""
QL_PREFS_WRITE_MARKER=""
QL_ELECTION_SNAPSHOT=""
QL_ELECTION_WRITE_MARKER=""
INSTALL_COMPLETED=false
SIGNAL_EXIT=0
KEEP_STAGE_ON_EXIT=false

# Verify an existing destination path is a genuine FluxMarkdown bundle before moving it to
# previous.app so an unrelated file, symlink, user data folder, or other app is NEVER destroyed (B10-01).
verify_replaceable_target() {
    local dst="$1"
    if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
        return 0
    fi
    if [ -L "$dst" ]; then
        echo "❌ Refusing to replace existing symlink at $dst; move or remove it manually and retry." >&2
        return 1
    fi
    if [ ! -d "$dst" ]; then
        echo "❌ Refusing to replace existing non-bundle file at $dst; move or remove it manually and retry." >&2
        return 1
    fi
    if [ ! -f "$dst/Contents/Info.plist" ] || [ ! -x "$dst/Contents/MacOS/FluxMarkdown" ]; then
        echo "❌ Refusing to replace unrelated directory at $dst (missing FluxMarkdown bundle contents); move or remove it manually and retry." >&2
        return 1
    fi
    local existing_id=""
    existing_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dst/Contents/Info.plist" 2>/dev/null || true)
    if [ "$existing_id" != "com.xykong.Markdown" ]; then
        echo "❌ Refusing to replace unrelated bundle at $dst (CFBundleIdentifier=${existing_id:-unknown}); move or remove it manually and retry." >&2
        return 1
    fi
    return 0
}

snapshot_ql_election() {
    local out_json="$1"
    python3 - "$PLUGINKIT_BIN" "$TARGET_APP" "$out_json" <<'PY'
import json, subprocess, sys
from pathlib import Path

pluginkit_bin, target_app, out_path = sys.argv[1:4]
expected_ext = str(Path(target_app) / "Contents/PlugIns/MarkdownPreview.appex")
target_id = "com.xykong.Markdown.QuickLook"

def classify(output: str) -> str:
    lines = [ln for ln in output.splitlines() if target_id in ln]
    if not lines:
        return "absent"
    matched = [ln for ln in lines if expected_ext in ln] or lines
    has_disabled = any(ln.lstrip().startswith("-") for ln in matched)
    has_enabled = any(ln.lstrip().startswith("+") for ln in matched)
    if has_disabled and not has_enabled:
        return "disabled"
    if has_enabled and not has_disabled:
        return "enabled"
    if has_disabled:
        return "disabled"
    return "default"

res = subprocess.run([pluginkit_bin, "-m", "-A", "-D", "-v", "-i", target_id], capture_output=True, text=True)
prior = classify(res.stdout) if res.returncode == 0 else "unknown"
Path(out_path).write_text(json.dumps({"priorElection": prior}, sort_keys=True), encoding="utf-8")
PY
}

record_ql_election_write() {
    local snap_json="$1"
    local marker_json="$2"
    python3 - "$snap_json" "$marker_json" <<'PY'
import json, os, sys, tempfile
from pathlib import Path

snap_path, marker_path = Path(sys.argv[1]), Path(sys.argv[2])
prior = "unknown"
if snap_path.is_file():
    try:
        prior = str(json.loads(snap_path.read_text(encoding="utf-8")).get("priorElection", "unknown"))
    except Exception:
        prior = "unknown"
payload = {"priorElection": prior, "wroteElection": "use"}
fd, tmp = tempfile.mkstemp(prefix=".ql-elec-", suffix=".tmp", dir=str(marker_path.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(json.dumps(payload, sort_keys=True))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, marker_path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

restore_ql_election() {
    local marker_json="$1"
    python3 - "$PLUGINKIT_BIN" "$TARGET_APP" "$marker_json" <<'PY'
import json, subprocess, sys
from pathlib import Path

pluginkit_bin, target_app, marker_path = sys.argv[1:4]
expected_ext = str(Path(target_app) / "Contents/PlugIns/MarkdownPreview.appex")
target_id = "com.xykong.Markdown.QuickLook"
try:
    journal = json.loads(Path(marker_path).read_text(encoding="utf-8"))
except Exception as exc:
    sys.stderr.write(f"⚠️  Quick Look election rollback journal unreadable ({exc}); preserving evidence.\n")
    raise SystemExit(1)

if journal.get("priorElection") != "disabled":
    raise SystemExit(0)

def query_state() -> tuple[bool, str]:
    res = subprocess.run([pluginkit_bin, "-m", "-A", "-D", "-v", "-i", target_id], capture_output=True, text=True)
    if res.returncode != 0:
        return (False, "unknown")
    lines = [ln for ln in res.stdout.splitlines() if target_id in ln]
    if not lines:
        return (True, "absent")
    matched = [ln for ln in lines if expected_ext in ln] or lines
    has_disabled = any(ln.lstrip().startswith("-") for ln in matched)
    has_enabled = any(ln.lstrip().startswith("+") for ln in matched)
    if has_disabled and not has_enabled:
        return (True, "disabled")
    if has_enabled and not has_disabled:
        return (True, "enabled")
    if has_disabled:
        return (True, "disabled")
    return (True, "default")

ok, live = query_state()
if not ok:
    sys.stderr.write("⚠️  Could not read live Quick Look extension election during rollback.\n")
    raise SystemExit(1)
if live == "disabled":
    raise SystemExit(0)
if live != "enabled":
    raise SystemExit(0)

r = subprocess.run([pluginkit_bin, "-e", "ignore", "-i", target_id], capture_output=True, text=True)
if r.returncode != 0:
    sys.stderr.write(f"⚠️  Failed to restore disabled Quick Look extension election (rc={r.returncode}).\n")
    raise SystemExit(1)

ok2, verified = query_state()
if not ok2 or verified != "disabled":
    sys.stderr.write(f"⚠️  Quick Look extension election rollback verification failed (got {verified}).\n")
    raise SystemExit(1)
PY
}

# OS-managed exclusive flock(2) on inherited FD 9 (shared with install-flux-markdown.sh).
acquire_install_lock() {
    mkdir -p "$APP_DIR"
    if [ -L "$LOCK_FILE" ] || [ -d "$LOCK_FILE" ]; then
        echo "❌ Refusing unsafe installer lock path: $LOCK_FILE" >&2
        return 1
    fi
    exec 9<>"$LOCK_FILE"
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=time,sleep -e '
        my $timeout = shift @ARGV;
        my $contention_file = $ENV{FLUX_LOCK_CONTENTION_FILE} // "";
        open(my $fh, "+<&=", 9) or die "fdopen 9 failed: $!\n";
        my $deadline = time() + $timeout;
        my $marked = 0;
        while (1) {
            exit 0 if flock($fh, LOCK_EX | LOCK_NB);
            if (!$marked && length($contention_file)) {
                if (open(my $cf, ">", $contention_file)) {
                    print $cf "contended\n";
                    close($cf);
                }
                $marked = 1;
            }
            exit 11 if time() >= $deadline;
            sleep 0.05;
        }
    ' "$LOCK_TIMEOUT"; then
        { exec 9>&-; } 2>/dev/null || true
        echo "❌ Timed out waiting for concurrent installer lock: $LOCK_FILE" >&2
        return 1
    fi
    LOCK_ACQUIRED=true
    return 0
}

release_install_lock() {
    if [ "$LOCK_ACQUIRED" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 9>&-; } 2>/dev/null || true
        LOCK_ACQUIRED=false
    fi
}

snapshot_ql_keys() {
    local out_json="$1"
    python3 - "$DEFAULTS_BIN" "$out_json" <<'PY'
from __future__ import annotations

import json, plistlib, subprocess, sys
from pathlib import Path

defaults_bin, out_path = sys.argv[1:3]
domain = "com.apple.preferences.extensions.QuickLook"
res = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True)

if res.returncode == 0:
    if not res.stdout:
        sys.stderr.write("❌ Quick Look preferences export succeeded with empty output.\n")
        raise SystemExit(1)
    try:
        data = plistlib.loads(res.stdout)
    except Exception as exc:
        sys.stderr.write(f"❌ Failed to parse exported Quick Look preferences: {exc}\n")
        raise SystemExit(1)
    if not isinstance(data, dict):
        sys.stderr.write("❌ Exported Quick Look preferences root is not a dictionary.\n")
        raise SystemExit(1)
    # Require lossless round-trip types (strict string list and strict bool) before touching target app or prefs (P2-02).
    has_order = "displayOrder" in data
    display_order = None
    if has_order:
        raw_order = data["displayOrder"]
        if not isinstance(raw_order, list) or not all(isinstance(x, str) for x in raw_order):
            sys.stderr.write("❌ Quick Look displayOrder is not a strict string array; refusing lossy snapshot.\n")
            raise SystemExit(1)
        display_order = raw_order
    has_flag = "userHasOrdered" in data
    user_has_ordered = None
    if has_flag:
        raw_flag = data["userHasOrdered"]
        if type(raw_flag) is not bool:
            sys.stderr.write("❌ Quick Look userHasOrdered is not a boolean; refusing lossy snapshot.\n")
            raise SystemExit(1)
        user_has_ordered = raw_flag
    snapshot = {
        "state": "ok",
        "hasDisplayOrder": has_order,
        "displayOrder": display_order,
        "hasUserHasOrdered": has_flag,
        "userHasOrdered": user_has_ordered,
    }
    Path(out_path).write_text(json.dumps(snapshot), encoding="utf-8")
    raise SystemExit(0)

err_text = (res.stderr.decode("utf-8", "replace") + "\n" + res.stdout.decode("utf-8", "replace")).strip()
if "does not exist" in err_text.lower():
    dom = subprocess.run([defaults_bin, "domains"], capture_output=True, text=True)
    if dom.returncode == 0:
        listed = {item.strip() for item in dom.stdout.split(",") if item.strip()}
        if domain not in listed:
            snapshot = {
                "state": "absent",
                "hasDisplayOrder": False,
                "displayOrder": None,
                "hasUserHasOrdered": False,
                "userHasOrdered": None,
            }
            Path(out_path).write_text(json.dumps(snapshot), encoding="utf-8")
            raise SystemExit(0)

sys.stderr.write(f"❌ Failed to snapshot Quick Look preferences ({domain}): {err_text or f'exit {res.returncode}'}\n")
raise SystemExit(1)
PY
}

restore_ql_keys() {
    local snap_json="$1"
    local journal_json="${2:-}"
    python3 - "$DEFAULTS_BIN" "$snap_json" "$journal_json" <<'PY'
from __future__ import annotations

import json, plistlib, subprocess, sys
from pathlib import Path

defaults_bin, snap_path, journal_path = sys.argv[1:4]
domain = "com.apple.preferences.extensions.QuickLook"
snap = json.loads(Path(snap_path).read_text(encoding="utf-8"))
journal = None
if journal_path and Path(journal_path).is_file():
    try:
        parsed_journal = json.loads(Path(journal_path).read_text(encoding="utf-8"))
        if not isinstance(parsed_journal, dict):
            raise ValueError("journal root is not an object")
        journal = parsed_journal
    except Exception as exc:
        # Refuse unconditional rollback when an existing write journal is truncated/corrupt
        # so external user preference changes are never overwritten blindly (B7-16).
        sys.stderr.write(f"⚠️  Quick Look preference write journal is corrupt/unreadable ({exc}); refusing automatic rollback and preserving evidence.\n")
        raise SystemExit(1)

if journal is None and snap.get("state") not in ("ok", "absent"):
    sys.stderr.write("⚠️  Quick Look preference rollback refused: initial snapshot was incomplete.\n")
    raise SystemExit(1)

def export_live() -> tuple[str, dict | None]:
    res = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True)
    if res.returncode == 0 and res.stdout:
        try:
            d = plistlib.loads(res.stdout)
            return ("ok", d) if isinstance(d, dict) else ("failed", None)
        except Exception:
            return ("failed", None)
    err_text = (res.stderr.decode("utf-8", "replace") + res.stdout.decode("utf-8", "replace")).lower()
    dom = subprocess.run([defaults_bin, "domains"], capture_output=True, text=True)
    listed = {item.strip() for item in dom.stdout.split(",") if item.strip()} if dom.returncode == 0 else None
    if "does not exist" in err_text and listed is not None and domain not in listed:
        return ("absent", {})
    return ("failed", None)

errors = []
check_order = False
check_flag = False

# Use the exact pre-write snapshot and written values recorded immediately before writing so
# concurrent external user edits made before OR after our write are NEVER overwritten (P2-02).
if isinstance(journal, dict):
    has_pre_order = bool(journal.get("hasPreDisplayOrder", False))
    pre_order = journal.get("preDisplayOrder")
    has_pre_flag = bool(journal.get("hasPreUserHasOrdered", False))
    pre_flag = journal.get("preUserHasOrdered")
    wrote_order = bool(journal.get("wroteDisplayOrder", False))
    written_order = journal.get("writtenDisplayOrder")
    wrote_flag = bool(journal.get("wroteUserHasOrdered", False))
    written_flag = journal.get("writtenUserHasOrdered")
else:
    has_pre_order = bool(snap.get("hasDisplayOrder", False))
    pre_order = snap.get("displayOrder")
    has_pre_flag = bool(snap.get("hasUserHasOrdered", False))
    pre_flag = snap.get("userHasOrdered")
    wrote_order = True
    written_order = None
    wrote_flag = True
    written_flag = None

# Re-read and type-check EACH key immediately before rolling back that specific key so
# external edits occurring while displayOrder is restored are never clobbered (B8-09).
if wrote_order:
    order_state, order_live = export_live()
    if order_state == "failed" or order_live is None:
        errors.append("could not read live displayOrder before rollback")
    else:
        live_order = order_live.get("displayOrder")
        if written_order is not None and (not isinstance(live_order, list) or live_order != written_order):
            sys.stderr.write("ℹ️  Quick Look displayOrder was changed externally since installer write; preserving external value.\n")
        else:
            check_order = True
            if has_pre_order:
                if not isinstance(pre_order, list) or not all(isinstance(x, str) for x in pre_order):
                    errors.append("snapshot displayOrder is not a strict string list")
                else:
                    r = subprocess.run([defaults_bin, "write", domain, "displayOrder", "-array", *pre_order], capture_output=True, text=True)
                    if r.returncode != 0:
                        errors.append(f"displayOrder restore failed: {r.stderr.strip()}")
            else:
                r = subprocess.run([defaults_bin, "delete", domain, "displayOrder"], capture_output=True, text=True)
                if r.returncode != 0 and "does not exist" not in (r.stderr + r.stdout).lower():
                    errors.append(f"displayOrder delete failed: {r.stderr.strip()}")

if wrote_flag:
    flag_state, flag_live = export_live()
    if flag_state == "failed" or flag_live is None:
        errors.append("could not read live userHasOrdered before rollback")
    else:
        live_flag = flag_live.get("userHasOrdered")
        if written_flag is not None and (type(live_flag) is not bool or live_flag != written_flag):
            sys.stderr.write("ℹ️  Quick Look userHasOrdered was changed externally since installer write; preserving external value.\n")
        elif has_pre_flag and type(pre_flag) is bool and pre_flag == written_flag:
            pass
        else:
            check_flag = True
            if has_pre_flag:
                if type(pre_flag) is not bool:
                    errors.append("snapshot userHasOrdered is not a bool")
                else:
                    val = "true" if pre_flag else "false"
                    r = subprocess.run([defaults_bin, "write", domain, "userHasOrdered", "-bool", val], capture_output=True, text=True)
                    if r.returncode != 0:
                        errors.append(f"userHasOrdered restore failed: {r.stderr.strip()}")
            else:
                r = subprocess.run([defaults_bin, "delete", domain, "userHasOrdered"], capture_output=True, text=True)
                if r.returncode != 0 and "does not exist" not in (r.stderr + r.stdout).lower():
                    errors.append(f"userHasOrdered delete failed: {r.stderr.strip()}")

# Verify round-trip readback for every key we actually rolled back (P2-01, P2-02).
if not errors and (check_order or check_flag):
    after_state, after = export_live()
    if after_state == "failed" or after is None:
        errors.append("verify export failed")
    else:
        if check_order:
            if has_pre_order:
                if after.get("displayOrder") != pre_order:
                    errors.append("displayOrder readback mismatch")
            elif "displayOrder" in after:
                errors.append("displayOrder still present after delete")
        if check_flag:
            if has_pre_flag:
                if type(after.get("userHasOrdered")) is not bool or after.get("userHasOrdered") != pre_flag:
                    errors.append("userHasOrdered readback mismatch")
            elif "userHasOrdered" in after:
                errors.append("userHasOrdered still present after delete")

if errors:
    sys.stderr.write("⚠️  Quick Look preference rollback warning: " + "; ".join(errors) + "\n")
    raise SystemExit(1)
PY
}

on_signal() {
    local sig="$1"
    SIGNAL_EXIT=$((128 + sig))
    exit "$SIGNAL_EXIT"
}

cleanup() {
    local status=$?
    # Disable errexit inside cleanup so a secondary failure (e.g. rm failing on target)
    # NEVER aborts Quick Look preference rollback, backup reporting, or lock release (B5-01).
    set +e
    # Shield rollback against a second signal and prevent re-entrant EXIT dispatch (P1-01).
    trap '' HUP INT TERM
    trap - EXIT
    if [ "$SIGNAL_EXIT" -ne 0 ]; then
        status="$SIGNAL_EXIT"
    elif [ "$INSTALL_COMPLETED" != true ] && [ "$status" -eq 0 ]; then
        status=1
    fi
    local keep_stage="$KEEP_STAGE_ON_EXIT"
    local can_restore_previous=true
    if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
        if [ "$INSTALL_COMPLETED" != true ]; then
            if { [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; } && [ -n "$STAGED_OBJECT_ID" ]; then
                local current_id
                current_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                if [ "$current_id" = "$STAGED_OBJECT_ID" ]; then
                    if rm -rf "$TARGET_APP"; then
                        PLACED=true
                    else
                        keep_stage=true
                        can_restore_previous=false
                        echo "❌ Failed to remove staged $TARGET_APP during rollback; preserving previous app backup at $STAGE_DIR/previous.app" >&2
                    fi
                elif [ "$PLACED" = true ]; then
                    keep_stage=true
                    can_restore_previous=false
                    echo "⚠️  $TARGET_APP ownership changed during rollback; leaving current target untouched and preserving backup at $STAGE_DIR/previous.app" >&2
                fi
            fi
            # Decouple preserving diagnostic files (`keep_stage`) from restoring `previous.app` (B7-13),
            # and restore using atomic RENAME_EXCL + dev:ino verification (B7-18).
            if [ "$can_restore_previous" = true ] && { [ -e "$STAGE_DIR/previous.app" ] || [ -L "$STAGE_DIR/previous.app" ]; }; then
                if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ]; then
                    local prev_id restored_id
                    prev_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
                    if python3 - "$STAGE_DIR/previous.app" "$TARGET_APP" <<'PY_RESTORE_EXCL'
import ctypes, os, sys
AT_FDCWD = -2
RENAME_EXCL = 0x00000004
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(AT_FDCWD, os.fsencode(sys.argv[1]), AT_FDCWD, os.fsencode(sys.argv[2]), RENAME_EXCL)
if rc != 0:
    err = ctypes.get_errno()
    sys.stderr.write(f"⚠️  Atomic exclusive restore of {sys.argv[2]} failed ({os.strerror(err)}, errno={err}).\n")
    raise SystemExit(1)
PY_RESTORE_EXCL
                    then
                        restored_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                        if [ -n "$prev_id" ] && [ "$restored_id" = "$prev_id" ]; then
                            echo "⚠️  Installation failed; previous $TARGET_APP restored." >&2
                        else
                            keep_stage=true
                            echo "⚠️  Restored $TARGET_APP identity mismatch ($restored_id != $prev_id)." >&2
                        fi
                    else
                        keep_stage=true
                        echo "❌ Installation failed and automatic restore failed; previous app preserved at $STAGE_DIR/previous.app" >&2
                    fi
                else
                    keep_stage=true
                    echo "⚠️  $TARGET_APP already exists; preserving previous app backup at $STAGE_DIR/previous.app" >&2
                fi
            fi
            if [ -n "$QL_PREFS_WRITE_MARKER" ] && [ -f "$QL_PREFS_WRITE_MARKER" ] && [ -n "$QL_PREFS_SNAPSHOT" ] && [ -f "$QL_PREFS_SNAPSHOT" ]; then
                if ! restore_ql_keys "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER"; then
                    keep_stage=true
                    echo "⚠️  Quick Look preference rollback failed; snapshot preserved at $QL_PREFS_SNAPSHOT" >&2
                fi
            fi
            if [ -n "$QL_ELECTION_WRITE_MARKER" ] && [ -f "$QL_ELECTION_WRITE_MARKER" ]; then
                if ! restore_ql_election "$QL_ELECTION_WRITE_MARKER"; then
                    keep_stage=true
                    echo "⚠️  Quick Look extension election rollback failed; journal preserved at $QL_ELECTION_WRITE_MARKER" >&2
                fi
            fi
        fi
        if [ "$keep_stage" = false ]; then
            rm -rf "$STAGE_DIR" || true
        fi
    fi
    if [ -n "$TEMP_QUICKLOOK_ENTITLEMENTS" ] && [ -f "$TEMP_QUICKLOOK_ENTITLEMENTS" ]; then
        rm -f "$TEMP_QUICKLOOK_ENTITLEMENTS" || true
    fi
    if [ -n "$SWIFT_TMP_DIR" ] && [ -d "$SWIFT_TMP_DIR" ]; then
        rm -rf "$SWIFT_TMP_DIR" || true
    fi
    release_install_lock
    exit "$status"
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM
trap cleanup EXIT

echo "════════════════════════════════════════════════════════════════"
echo "  🚀 Installing Markdown QuickLook - $CONFIGURATION Configuration"
echo "════════════════════════════════════════════════════════════════"
echo ""

# 1. Build the app (skip if already built by make debug)
if [ "$SKIP_BUILD" = "false" ]; then
    echo "📦 Building application in $CONFIGURATION mode..."
    make app CONFIGURATION="$CONFIGURATION"
else
    echo "📦 Skipping build (already completed)..."
fi

# 2. Locate the built application for THIS checkout via Xcode build settings (never glob unrelated checkouts)
echo "🔍 Locating built application..."
APP_PATH="$EXPLICIT_APP_PATH"
if [ -z "$APP_PATH" ]; then
    APP_PATH="$(xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration "$CONFIGURATION" -showBuildSettings -json 2>/dev/null | python3 -c 'import json,sys; s=next(x["buildSettings"] for x in json.load(sys.stdin) if x["target"]=="Markdown"); print(s["TARGET_BUILD_DIR"]+"/"+s["FULL_PRODUCT_NAME"])')"
fi

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "❌ Error: Could not find built application at expected build path: ${APP_PATH:-<empty>}" >&2
    echo "   Please check if the build succeeded." >&2
    exit 1
fi

# Validate required nested components exist before touching target app directory
[ -x "$APP_PATH/Contents/MacOS/FluxMarkdown" ] || { echo "❌ Missing host binary in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex" ] || { echo "❌ Missing MarkdownPreview.appex in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc" ] || { echo "❌ Missing FluxMarkdownSearchLauncher.xpc in $APP_PATH" >&2; exit 1; }

echo "📋 Found app at: $APP_PATH"
echo "📋 Configuration: $CONFIGURATION"
echo "📋 Acquiring installer lock and staging bundle on target volume..."

acquire_install_lock
verify_replaceable_target "$TARGET_APP"
STAGE_DIR=$(umask 077 && mktemp -d "$APP_DIR/.flux-dev-install.XXXXXX")
QL_PREFS_SNAPSHOT="$STAGE_DIR/ql-prefs-snapshot.json"
QL_PREFS_WRITE_MARKER="$STAGE_DIR/ql-prefs-written"
QL_ELECTION_SNAPSHOT="$STAGE_DIR/ql-election-snapshot.json"
QL_ELECTION_WRITE_MARKER="$STAGE_DIR/ql-election-written.json"
# Resolve Quick Look preference and election snapshots BEFORE touching target app or preferences.
snapshot_ql_keys "$QL_PREFS_SNAPSHOT"
snapshot_ql_election "$QL_ELECTION_SNAPSHOT"

INSTALLED_APP_PATH="$STAGE_DIR/FluxMarkdown.app"
/usr/bin/ditto "$APP_PATH" "$INSTALLED_APP_PATH"

if [ "$INSTALL_MODE" = "development" ]; then
    APP_ENTITLEMENTS="$PROJECT_ROOT/Sources/Markdown/Markdown.entitlements"
    QUICKLOOK_EXTENSION_PATH="$INSTALLED_APP_PATH/Contents/PlugIns/MarkdownPreview.appex"
    QUICKLOOK_ENTITLEMENTS="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreview.entitlements"

    BASE_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED_APP_PATH/Contents/Info.plist")
    DISPLAY_VERSION="${BASE_VERSION}-dev-$(date '+%Y%m%d-%H%M%S')"
    echo "📋 Development display version: $DISPLAY_VERSION"
    /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$INSTALLED_APP_PATH/Contents/Info.plist" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$INSTALLED_APP_PATH/Contents/Info.plist"

    EXTENSION_INFO_PLIST="$INSTALLED_APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist"
    if [ -f "$EXTENSION_INFO_PLIST" ]; then
        /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST" 2>/dev/null || \
            /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST"
    fi

    echo "🔏 Re-signing staged development install..."
    TEMP_QUICKLOOK_ENTITLEMENTS=$(mktemp)
    # Expand $HOME safely via plistlib (never sed) so paths containing `&` or non-ASCII characters
    # cannot corrupt XML entitlement strings (B7-20).
    python3 - "$QUICKLOOK_ENTITLEMENTS" "$TEMP_QUICKLOOK_ENTITLEMENTS" "$HOME" <<'PY_ENT'
import plistlib, sys
from pathlib import Path

src, dst, home = sys.argv[1:4]
with Path(src).open("rb") as f:
    data = plistlib.load(f)

def expand(val):
    if isinstance(val, str):
        return val.replace("$HOME", home)
    if isinstance(val, list):
        return [expand(x) for x in val]
    if isinstance(val, dict):
        return {k: expand(v) for k, v in val.items()}
    return val

expanded = expand(data)
with Path(dst).open("wb") as f:
    plistlib.dump(expanded, f, fmt=plistlib.FMT_XML, sort_keys=True)
with Path(dst).open("rb") as f:
    reloaded = plistlib.load(f)
if reloaded != expanded:
    sys.exit("Rendered Quick Look entitlements failed readback validation")
PY_ENT
    SEARCH_LAUNCHER_PATH="$QUICKLOOK_EXTENSION_PATH/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
    SEARCH_LAUNCHER_ENTITLEMENTS="$PROJECT_ROOT/Sources/SearchLauncher/SearchLauncher.entitlements"
    [ -d "$SEARCH_LAUNCHER_PATH" ] || { echo "❌ Missing SearchLauncher XPC inside staged bundle" >&2; exit 1; }
    [ -d "$QUICKLOOK_EXTENSION_PATH" ] || { echo "❌ Missing MarkdownPreview.appex inside staged bundle" >&2; exit 1; }
    /usr/bin/codesign --force --sign - --entitlements "$SEARCH_LAUNCHER_ENTITLEMENTS" "$SEARCH_LAUNCHER_PATH"
    /usr/bin/codesign --force --sign - --entitlements "$TEMP_QUICKLOOK_ENTITLEMENTS" "$QUICKLOOK_EXTENSION_PATH"
    /usr/bin/codesign --force --sign - --entitlements "$APP_ENTITLEMENTS" "$INSTALLED_APP_PATH"
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$INSTALLED_APP_PATH"
else
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$INSTALLED_APP_PATH"
fi

# 3. Remove quarantine attribute on staged bundle, record object identity, then swap atomically with backup
echo "🔓 Removing quarantine attribute and swapping into $APP_DIR..."
/usr/bin/xattr -cr "$INSTALLED_APP_PATH"
STAGED_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$INSTALLED_APP_PATH")
if [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; then
    mv "$TARGET_APP" "$STAGE_DIR/previous.app"
fi
# Atomic exclusive placement via macOS renameatx_np(RENAME_EXCL) so a concurrent non-locked
# writer recreating FluxMarkdown.app fails cleanly instead of nesting FluxMarkdown.app/FluxMarkdown.app (P2-01).
if ! python3 - "$INSTALLED_APP_PATH" "$TARGET_APP" <<'PY'
import ctypes, os, sys
AT_FDCWD = -2
RENAME_EXCL = 0x00000004
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(AT_FDCWD, os.fsencode(sys.argv[1]), AT_FDCWD, os.fsencode(sys.argv[2]), RENAME_EXCL)
if rc != 0:
    err = ctypes.get_errno()
    sys.stderr.write(f"❌ Atomic exclusive placement of {sys.argv[2]} failed ({os.strerror(err)}, errno={err}); aborting.\n")
    raise SystemExit(1)
PY
then
    exit 1
fi
PLACED=true
PLACED_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
if [ "$PLACED_OBJECT_ID" != "$STAGED_OBJECT_ID" ]; then
    echo "❌ Placed $TARGET_APP identity ($PLACED_OBJECT_ID) does not match staged bundle ($STAGED_OBJECT_ID); aborting." >&2
    exit 1
fi

# 4. Register with LaunchServices
echo "🔧 Registering with system..."
"$LSREGISTER_BIN" -f "$TARGET_APP"

# 5. Reset QuickLook cache (before launching app)
echo "🔄 Resetting QuickLook cache..."
qlmanage -r

# 5a. Enable QuickLook extension (required on macOS Ventura+)
echo "🔌 Enabling QuickLook extension..."
record_ql_election_write "$QL_ELECTION_SNAPSHOT" "$QL_ELECTION_WRITE_MARKER"
"$PLUGINKIT_BIN" -e use -i com.xykong.Markdown.QuickLook

# 5b. Ensure FluxMarkdown is FIRST in the QuickLook extension display order (even if already present later in the list).
echo "📋 Setting QuickLook extension priority..."
PRIORITY_OK=false
if python3 - "$DEFAULTS_BIN" "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER" <<'PY'
from __future__ import annotations

import json, os, plistlib, subprocess, sys, tempfile
from pathlib import Path

defaults_bin, snap_path, write_marker = sys.argv[1:4]
domain = "com.apple.preferences.extensions.QuickLook"
target = "com.xykong.Markdown.QuickLook"
snap = json.loads(Path(snap_path).read_text(encoding="utf-8"))

def write_journal_atomic(path_str: str, payload: dict) -> None:
    target_path = Path(path_str)
    fd, tmp = tempfile.mkstemp(prefix=".ql-journal-", suffix=".tmp", dir=str(target_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(payload, sort_keys=True))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, target_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

def export_current_prefs(label: str) -> dict:
    res = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True)
    if res.returncode == 0:
        if not res.stdout:
            sys.exit(f"{label} Quick Look export succeeded with empty output")
        parsed = plistlib.loads(res.stdout)
        if not isinstance(parsed, dict):
            sys.exit(f"{label} Quick Look export root is not a dictionary")
        return parsed
    err_text = (res.stderr.decode("utf-8", "replace") + "\n" + res.stdout.decode("utf-8", "replace")).lower()
    if "does not exist" in err_text:
        dom = subprocess.run([defaults_bin, "domains"], capture_output=True, text=True)
        if dom.returncode == 0:
            listed = {item.strip() for item in dom.stdout.split(",") if item.strip()}
            if domain not in listed:
                return {}
            sys.exit(f"Failed to read current Quick Look preferences ({label}; domain still listed)")
        sys.exit(f"Failed to verify Quick Look domain absence ({label})")
    sys.exit(f"Failed to read current Quick Look preferences before updating ({label})")

# Read and type-check displayOrder immediately before writing displayOrder (P2-01, B8-09).
data_for_order = export_current_prefs("pre-displayOrder")
current = data_for_order.get("displayOrder")
if current is not None and (not isinstance(current, list) or not all(isinstance(x, str) for x in current)):
    sys.exit("Current Quick Look displayOrder is not a strict string list")
order = [item for item in (current or []) if item != target]
new_order = [target] + order
journal = {
    "hasPreDisplayOrder": "displayOrder" in data_for_order,
    "preDisplayOrder": current if "displayOrder" in data_for_order else None,
    "hasPreUserHasOrdered": False,
    "preUserHasOrdered": None,
    "wroteDisplayOrder": True,
    "writtenDisplayOrder": new_order,
    "wroteUserHasOrdered": False,
    "writtenUserHasOrdered": None,
}
write_journal_atomic(write_marker, journal)
subprocess.run([defaults_bin, "write", domain, "displayOrder", "-array", *new_order], check=True)

# Re-read and type-check userHasOrdered freshly immediately before writing userHasOrdered (B8-09).
data_for_flag = export_current_prefs("pre-userHasOrdered")
current_flag = data_for_flag.get("userHasOrdered")
if current_flag is not None and type(current_flag) is not bool:
    sys.exit("Current Quick Look userHasOrdered is not a boolean")
journal["hasPreUserHasOrdered"] = "userHasOrdered" in data_for_flag
journal["preUserHasOrdered"] = current_flag if "userHasOrdered" in data_for_flag else None
journal["wroteUserHasOrdered"] = True
journal["writtenUserHasOrdered"] = True
write_journal_atomic(write_marker, journal)
subprocess.run([defaults_bin, "write", domain, "userHasOrdered", "-bool", "true"], check=True)
verify = subprocess.run([defaults_bin, "export", domain, "-"], capture_output=True, check=True)
updated_data = plistlib.loads(verify.stdout)
if not isinstance(updated_data, dict):
    sys.exit("Quick Look readback root is not a dictionary")
updated_order = updated_data.get("displayOrder")
updated_flag = updated_data.get("userHasOrdered")
if not isinstance(updated_order, list) or updated_order != new_order:
    sys.exit("displayOrder verification failed")
if type(updated_flag) is not bool or updated_flag is not True:
    sys.exit("userHasOrdered verification failed")
PY
then
    PRIORITY_OK=true
else
    if [ -f "$QL_PREFS_WRITE_MARKER" ]; then
        echo "   ⚠️  Failed to verify QuickLook displayOrder priority; restoring prior Quick Look preference keys..." >&2
        if restore_ql_keys "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER"; then
            rm -f "$QL_PREFS_WRITE_MARKER"
        else
            KEEP_STAGE_ON_EXIT=true
            echo "❌ Quick Look preference rollback failed; snapshot preserved at $QL_PREFS_SNAPSHOT" >&2
            exit 1
        fi
    else
        echo "   ⚠️  Could not read current QuickLook displayOrder before updating; leaving existing Quick Look preferences untouched." >&2
    fi
fi
qlmanage -r cache

# 6. Launch app once to complete system registration
echo "🚀 Launching application to complete registration..."
open -g "$TARGET_APP" --args --register-only
sleep 2

# Re-verify target object identity before committing and discarding backup (P2-01).
FINAL_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
if [ "$FINAL_OBJECT_ID" != "$STAGED_OBJECT_ID" ]; then
    echo "❌ Target $TARGET_APP identity changed during registration ($FINAL_OBJECT_ID != $STAGED_OBJECT_ID); aborting." >&2
    exit 1
fi

# Commit the installed application and Quick Look registration BEFORE modifying optional default
# file associations so interrupting Step 7 can never roll back/remove the installed app while
# leaving dangling .md associations pointing at a rolled-back bundle (B5-02).
INSTALL_COMPLETED=true
if [ "$KEEP_STAGE_ON_EXIT" = false ] && [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR" || true
    STAGE_DIR=""
fi

# 7. Post-commit: set as default handler for .md files (isolated private temp dir if falling back to Swift)
echo "🔗 Setting as default handler for Markdown files..."
BUNDLE_ID="com.xykong.Markdown"
DEFAULT_HANDLER_OK=true

if command -v duti >/dev/null 2>&1; then
    echo "   Using duti to set default associations..."
    for uti in net.daringfireball.markdown .md .markdown .mdown; do
        if ! duti -s "$BUNDLE_ID" "$uti" all; then
            echo "   ⚠️  duti failed for $uti" >&2
            DEFAULT_HANDLER_OK=false
        fi
    done
    if [ "$DEFAULT_HANDLER_OK" = true ]; then
        echo "   ✓ Default associations set via duti"
    fi
else
    echo "   Using Swift LaunchServices API (duti not available)..."
    SWIFT_TMP_DIR=$(umask 077 && mktemp -d)
    SWIFT_HELPER="$SWIFT_TMP_DIR/set_default_handler.swift"
    cat << 'EOF' > "$SWIFT_HELPER"
import Foundation
import CoreServices

func setDefaultHandler(bundleId: String, contentType: String) -> Bool {
    let cfBundleId = bundleId as CFString
    let cfContentType = contentType as CFString
    let result = LSSetDefaultRoleHandlerForContentType(cfContentType, LSRolesMask.all, cfBundleId)
    return result == noErr
}

let bundleId = "com.xykong.Markdown"
let types = ["net.daringfireball.markdown", "public.markdown"]

var allSuccess = true
for type in types {
    if setDefaultHandler(bundleId: bundleId, contentType: type) {
        print("   ✓ Set handler for \(type)")
    } else {
        print("   ⚠ Failed for \(type)")
        allSuccess = false
    }
}
exit(allSuccess ? 0 : 1)
EOF
    if ! swift "$SWIFT_HELPER"; then
        DEFAULT_HANDLER_OK=false
        echo "   ⚠️  Automatic default app setting failed." >&2
        echo "   📝 You can set it manually or install duti: brew install duti" >&2
    fi
fi

echo ""
echo "════════════════════════════════════════════════════════════════"
echo "  ✅ Installation Complete - $CONFIGURATION Configuration"
echo "════════════════════════════════════════════════════════════════"
echo ""
echo "📋 What was done:"
echo "   ✓ Application staged, verified, and installed to $TARGET_APP"
echo "   ✓ Quarantine attribute removed (xattr -cr)"
echo "   ✓ Registered with system LaunchServices"
echo "   ✓ QuickLook extension enabled (pluginkit)"
if [ "$PRIORITY_OK" = true ]; then
    echo "   ✓ QuickLook extension prioritized first in displayOrder"
else
    echo "   ⚠ QuickLook extension displayOrder could not be confirmed"
fi
echo "   ✓ QuickLook cache reset"
echo "   ✓ Launched once to complete registration"
if [ "$DEFAULT_HANDLER_OK" = true ]; then
    echo "   ✓ Set as default handler for .md files"
else
    echo "   ⚠ Default handler for .md files was NOT fully applied (see warnings above)"
fi
echo ""
echo "🧪 Test the installation:"
echo "   qlmanage -p Tests/fixtures/feature-validation.md"
echo "   Or press Space on any .md file in Finder"
echo ""
