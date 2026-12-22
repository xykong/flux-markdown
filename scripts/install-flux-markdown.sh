#!/bin/bash
# Vendor-owned Homebrew installer. This script owns placement because Homebrew's
# installer artifact runs before app artifacts; no postflight sandbox is used.
set -euo pipefail

source_app=""
app_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --source) [ "$#" -ge 2 ]; source_app="$2"; shift 2 ;;
        --appdir) [ "$#" -ge 2 ]; app_dir="$2"; shift 2 ;;
        *) printf '%s\n' 'Usage: install-flux-markdown.sh --source APP --appdir DIRECTORY' >&2; exit 2 ;;
    esac
done
[[ "$source_app" = /* && "$app_dir" = /* ]] || { printf '%s\n' 'Absolute source and application directory required.' >&2; exit 2; }
[ -d "$source_app" ] && [ -x "$source_app/Contents/MacOS/FluxMarkdown" ] || exit 2
identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist")
[ "$identifier" = 'com.xykong.Markdown' ] || exit 2
/usr/bin/codesign --verify --deep --strict "$source_app"
# Preserve the legacy third-party tap's quarantine handling, without altering bytes.
/usr/bin/xattr -cr "$source_app"
mkdir -p "$app_dir"
target="$app_dir/FluxMarkdown.app"
editor_state=""

defaults_bin="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"
lsregister_bin="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
pluginkit_bin="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
lock_timeout="${FLUX_INSTALL_LOCK_TIMEOUT:-60}"
lock_file="$app_dir/.flux-install.flock"
lock_acquired=false
work=""
placed=false
staged_object_id=""
repair_started=false
install_completed=false
signal_exit=0
ql_domain="com.apple.preferences.extensions.QuickLook"
ql_snap_plist=""
ql_snapshot_state="failed"
ql_has_display_order=false
ql_has_user_has_ordered=false
ql_orig_user_has_ordered=""
ql_orig_display_order_xml=""

# OS-managed exclusive flock(2) on inherited FD 9: automatically released by the kernel on any exit or SIGKILL,
# eliminating stale/empty lock directories forever.
acquire_lock() {
    mkdir -p "$app_dir"
    if [ -L "$lock_file" ] || [ -d "$lock_file" ]; then
        printf 'Refusing unsafe installer lock path: %s\n' "$lock_file" >&2
        return 1
    fi
    exec 9<>"$lock_file"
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
    ' "$lock_timeout"; then
        { exec 9>&-; } 2>/dev/null || true
        printf 'Timed out waiting for concurrent FluxMarkdown installer lock: %s\n' "$lock_file" >&2
        return 1
    fi
    lock_acquired=true
    return 0
}

release_lock() {
    if [ "$lock_acquired" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 9>&-; } 2>/dev/null || true
        lock_acquired=false
    fi
}

# Classify domain presence distinctly into ok / absent / failed.
ql_domain_listed() {
    local domains_out
    domains_out=$("$defaults_bin" domains 2>/dev/null) || return 2
    printf '%s\n' "$domains_out" | /usr/bin/tr ',' '\n' | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | /usr/bin/grep -Fxq "$ql_domain"
}

# Snapshot ONLY the two Quick Look preference keys touched by repair (never import the whole domain).
# Sets ql_snapshot_state to "ok", "absent", or "failed".
snapshot_ql_keys() {
    ql_snap_plist="$work/ql-domain-before.plist"
    ql_snapshot_state="failed"
    ql_has_display_order=false
    ql_has_user_has_ordered=false
    ql_orig_user_has_ordered=""
    ql_orig_display_order_xml=""

    local export_err="" export_rc=0
    export_err=$("$defaults_bin" export "$ql_domain" "$ql_snap_plist" 2>&1) || export_rc=$?
    if [ "$export_rc" -eq 0 ]; then
        if [ ! -s "$ql_snap_plist" ] || ! /usr/libexec/PlistBuddy -c 'Print' "$ql_snap_plist" >/dev/null 2>&1; then
            printf 'Quick Look preference snapshot produced an invalid or empty plist.\n' >&2
            return 1
        fi
        local root_xml=""
        root_xml=$(/usr/libexec/PlistBuddy -x -c 'Print' "$ql_snap_plist" 2>/dev/null) || {
            printf 'Failed to serialize Quick Look preference root dictionary.\n' >&2
            return 1
        }
        if ! /usr/bin/perl -0777 -ne 'exit((/<plist\b[^>]*>\s*<dict(?:\s*\/>|>)/s) ? 0 : 1)' <<<"$root_xml"; then
            printf 'Quick Look preference snapshot root is not a dictionary; refusing lossy rollback.\n' >&2
            return 1
        fi
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$ql_snap_plist" >/dev/null 2>&1; then
            ql_orig_display_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$ql_snap_plist" 2>/dev/null) || {
                printf 'Failed to serialize Quick Look displayOrder snapshot.\n' >&2
                return 1
            }
            # Require displayOrder to be a strict array of strings so rollback is guaranteed lossless (P2-02).
            if ! /usr/bin/perl -0777 -ne '
                if (m{<plist\b[^>]*>\s*<array\s*/>\s*</plist>}s) { exit 0; }
                if (m{<plist\b[^>]*>\s*<array>(.*)</array>\s*</plist>}s) {
                    my $inner = $1;
                    $inner =~ s{<string>[^<]*</string>}{}gs;
                    exit($inner =~ /^\s*$/s ? 0 : 1);
                }
                exit 1;
            ' <<<"$ql_orig_display_order_xml"; then
                printf 'Quick Look displayOrder has non-string-array value; refusing lossy snapshot.\n' >&2
                return 1
            fi
            ql_has_display_order=true
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$ql_snap_plist" >/dev/null 2>&1; then
            local flag_xml=""
            flag_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :userHasOrdered' "$ql_snap_plist" 2>/dev/null) || {
                printf 'Failed to serialize Quick Look userHasOrdered snapshot.\n' >&2
                return 1
            }
            if /usr/bin/perl -0777 -ne 'exit((m{<plist\b[^>]*>\s*<true\s*/>\s*</plist>}s) ? 0 : 1)' <<<"$flag_xml"; then
                ql_orig_user_has_ordered="true"
                ql_has_user_has_ordered=true
            elif /usr/bin/perl -0777 -ne 'exit((m{<plist\b[^>]*>\s*<false\s*/>\s*</plist>}s) ? 0 : 1)' <<<"$flag_xml"; then
                ql_orig_user_has_ordered="false"
                ql_has_user_has_ordered=true
            else
                printf 'Quick Look userHasOrdered is not a boolean; refusing lossy snapshot.\n' >&2
                return 1
            fi
        fi
        ql_snapshot_state="ok"
        return 0
    fi

    # Distinguish a genuinely absent domain from a transient/permission export failure.
    if printf '%s\n' "$export_err" | /usr/bin/grep -qi 'does not exist'; then
        local listed_rc=0
        ql_domain_listed || listed_rc=$?
        if [ "$listed_rc" -eq 1 ]; then
            ql_snapshot_state="absent"
            return 0
        fi
    fi

    printf 'Failed to snapshot Quick Look preferences (%s): %s\n' "$ql_domain" "${export_err:-exit $export_rc}" >&2
    return 1
}

restore_ql_keys_if_changed() {
    if [ "$ql_snapshot_state" != "ok" ] && [ "$ql_snapshot_state" != "absent" ]; then
        printf '%s\n' 'Warning: skipping Quick Look preference rollback because initial snapshot state is unavailable.' >&2
        return 1
    fi

    local after_plist="$work/ql-domain-after.plist"
    local after_state="failed"
    local after_has_order=false after_order_xml="" after_has_flag=false after_flag=""
    local after_err="" after_rc=0
    after_err=$("$defaults_bin" export "$ql_domain" "$after_plist" 2>&1) || after_rc=$?
    if [ "$after_rc" -eq 0 ] && [ -s "$after_plist" ] && /usr/libexec/PlistBuddy -c 'Print' "$after_plist" >/dev/null 2>&1; then
        after_state="ok"
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$after_plist" >/dev/null 2>&1; then
            after_has_order=true
            after_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$after_plist" 2>/dev/null || true)
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$after_plist" >/dev/null 2>&1; then
            after_has_flag=true
            after_flag=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$after_plist" 2>/dev/null || true)
        fi
    elif [ "$after_rc" -ne 0 ] && printf '%s\n' "$after_err" | /usr/bin/grep -qi 'does not exist'; then
        local listed_rc=0
        ql_domain_listed || listed_rc=$?
        if [ "$listed_rc" -eq 1 ]; then
            after_state="absent"
        fi
    fi

    if [ "$after_state" = "failed" ]; then
        printf 'Warning: could not inspect post-repair Quick Look preferences; preserving snapshot without destructive changes.\n' >&2
        return 1
    fi

    local restore_rc=0
    local ledger_file="$work/ql-changes.json"
    local should_restore_order=false
    local should_restore_flag=false
    local target_ql_id="com.xykong.Markdown.QuickLook"

    # Attribute preference changes strictly to THIS installer's repair step (P2-02):
    # - When FluxMarkdown emits a per-key change ledger (`ql-changes.json`), restore ONLY keys
    #   marked written whose live value still matches what repair wrote, to their exact pre-write values.
    # - When running an external/legacy binary without a ledger, ONLY treat displayOrder (and
    #   userHasOrdered) as repair-written if the live displayOrder equals the exact expected
    #   `[target_ql_id] + prior_others` result, so zero-write failures never overwrite concurrent
    #   external user edits!
    if [ -f "$ledger_file" ]; then
        /usr/bin/osascript -l JavaScript - "$defaults_bin" "$ql_domain" "$ledger_file" "$after_plist" "$after_state" "$work/ql-ledger-verify.plist" <<'JXA_LEDGER'
ObjC.import('Foundation');
function run(argv) {
    var defaultsBin = argv[0], domain = argv[1], ledgerPath = argv[2], afterPath = argv[3], afterState = argv[4], verifyPath = argv[5];
    var fm = $.NSFileManager.defaultManager;
    var ledgerData = $.NSData.dataWithContentsOfFile(ledgerPath);
    if (!ledgerData || ledgerData.isNil()) throw Error('Could not read change ledger');
    var ledger = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(ledgerData, $.NSUTF8StringEncoding)));
    var live = {};
    if (afterState === 'ok' && fm.fileExistsAtPath(afterPath)) {
        var plist = $.NSDictionary.dictionaryWithContentsOfFile(afterPath);
        if (plist && !plist.isNil()) live = ObjC.deepUnwrap(plist) || {};
    }
    function arraysEq(a, b) {
        if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
        for (var i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
    }
    function runCmd(args) {
        var task = $.NSTask.alloc.init;
        var outPipe = $.NSPipe.pipe;
        var errPipe = $.NSPipe.pipe;
        task.executableURL = $.NSURL.fileURLWithPath(defaultsBin);
        task.arguments = $(args);
        task.standardOutput = outPipe;
        task.standardError = errPipe;
        task.launchAndReturnError(null);
        task.waitUntilExit;
        var outStr = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(outPipe.fileHandleForReading.readDataToEndOfFile, $.NSUTF8StringEncoding)) || '';
        var errStr = ObjC.unwrap($.NSString.alloc.initWithDataEncoding(errPipe.fileHandleForReading.readDataToEndOfFile, $.NSUTF8StringEncoding)) || '';
        return { status: Number(task.terminationStatus), output: outStr + '\n' + errStr };
    }
    var errors = [];
    var checkOrder = false;
    var checkFlag = false;
    if (ledger.wroteDisplayOrder && arraysEq(live.displayOrder, ledger.writtenDisplayOrder)) {
        checkOrder = true;
        if (ledger.hasPreDisplayOrder && Array.isArray(ledger.preDisplayOrder)) {
            var args = ['write', domain, 'displayOrder', '-array'].concat(ledger.preDisplayOrder);
            if (runCmd(args).status !== 0) errors.push('displayOrder restore failed');
        } else {
            var delOrder = runCmd(['delete', domain, 'displayOrder']);
            if (delOrder.status !== 0 && delOrder.output.toLowerCase().indexOf('does not exist') === -1) {
                errors.push('displayOrder delete failed (rc=' + delOrder.status + ')');
            }
        }
    }
    function asBool(v) {
        if (v === true || v === 1) return true;
        if (v === false || v === 0) return false;
        return null;
    }
    if (ledger.wroteUserHasOrdered && asBool(live.userHasOrdered) === true) {
        if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean') {
            if (ledger.preUserHasOrdered !== true) {
                checkFlag = true;
                if (runCmd(['write', domain, 'userHasOrdered', '-bool', ledger.preUserHasOrdered ? 'true' : 'false']).status !== 0) {
                    errors.push('userHasOrdered restore failed');
                }
            }
        } else {
            checkFlag = true;
            var delFlag = runCmd(['delete', domain, 'userHasOrdered']);
            if (delFlag.status !== 0 && delFlag.output.toLowerCase().indexOf('does not exist') === -1) {
                errors.push('userHasOrdered delete failed (rc=' + delFlag.status + ')');
            }
        }
    }
    // Re-export and verify every key we restored (both write and delete) before claiming recovery succeeded (B7-15).
    if (errors.length === 0 && (checkOrder || checkFlag)) {
        var exp = runCmd(['export', domain, verifyPath]);
        var verified = {};
        if (exp.status === 0 && fm.fileExistsAtPath(verifyPath)) {
            var vp = $.NSDictionary.dictionaryWithContentsOfFile(verifyPath);
            if (!vp || vp.isNil()) {
                errors.push('readback plist unreadable');
            } else {
                verified = ObjC.deepUnwrap(vp) || {};
            }
        } else if (exp.output.toLowerCase().indexOf('does not exist') !== -1) {
            var doms = runCmd(['domains']);
            if (doms.status !== 0 || doms.output.indexOf(domain) !== -1) {
                errors.push('readback export failed');
            }
        } else {
            errors.push('readback export failed (rc=' + exp.status + ')');
        }
        if (errors.length === 0) {
            if (checkOrder) {
                if (ledger.hasPreDisplayOrder && Array.isArray(ledger.preDisplayOrder)) {
                    if (!arraysEq(verified.displayOrder, ledger.preDisplayOrder)) errors.push('displayOrder readback mismatch');
                } else if (Object.prototype.hasOwnProperty.call(verified, 'displayOrder')) {
                    errors.push('displayOrder still present after delete');
                }
            }
            if (checkFlag) {
                if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean') {
                    if (asBool(verified.userHasOrdered) !== ledger.preUserHasOrdered) errors.push('userHasOrdered readback mismatch');
                } else if (Object.prototype.hasOwnProperty.call(verified, 'userHasOrdered')) {
                    errors.push('userHasOrdered still present after delete');
                }
            }
        }
    }
    if (errors.length > 0) throw Error(errors.join('; '));
}
JXA_LEDGER
        return $?
    fi

    # Fallback without ledger (e.g. legacy binary or test stub): verify live displayOrder matches the
    # EXACT element-by-element expected promoted sequence `[targetId] + origOrder.filter(x != targetId)`
    # so user-driven reorders/additions (e.g. [Flux, B, A, C]) are never overwritten (B7-14, P2-02).
    if [ "$after_has_order" = true ] && { [ "$ql_has_display_order" != "$after_has_order" ] || [ "$ql_orig_display_order_xml" != "$after_order_xml" ]; }; then
        if /usr/bin/osascript -l JavaScript - "$ql_snap_plist" "$ql_has_display_order" "$after_plist" "$target_ql_id" <<'JXA_MATCH'
ObjC.import('Foundation');
function run(argv) {
    var snapPath = argv[0], hasOrig = (argv[1] === 'true'), afterPath = argv[2], targetId = argv[3];
    var origOrder = [];
    if (hasOrig) {
        var snap = $.NSDictionary.dictionaryWithContentsOfFile(snapPath);
        if (snap && !snap.isNil()) {
            var unwrapped = ObjC.deepUnwrap(snap);
            if (Array.isArray(unwrapped.displayOrder)) origOrder = unwrapped.displayOrder;
        }
    }
    var after = $.NSDictionary.dictionaryWithContentsOfFile(afterPath);
    if (!after || after.isNil()) throw Error('no-after');
    var actual = (ObjC.deepUnwrap(after) || {}).displayOrder;
    if (!Array.isArray(actual) || actual.length === 0 || origOrder[0] === targetId) {
        throw Error('not-repair-promoted');
    }
    var expected = [targetId];
    for (var i = 0; i < origOrder.length; i++) {
        if (origOrder[i] !== targetId) expected.push(origOrder[i]);
    }
    if (actual.length !== expected.length) throw Error('not-exact-promoted-order');
    for (var j = 0; j < expected.length; j++) {
        if (actual[j] !== expected[j]) throw Error('not-exact-promoted-order');
    }
}
JXA_MATCH
        then
            should_restore_order=true
            if [ "$after_has_flag" = true ] && [ "$after_flag" = "true" ] && { [ "$ql_has_user_has_ordered" != "true" ] || [ "$ql_orig_user_has_ordered" != "true" ]; }; then
                should_restore_flag=true
            fi
        fi
    fi

    if [ "$should_restore_order" = false ] && [ "$should_restore_flag" = false ]; then
        return 0
    fi

    # Only touch displayOrder when confirmed written by repair.
    if [ "$should_restore_order" = true ]; then
        if [ "$ql_has_display_order" = true ]; then
            local expected_count=0 count=0 idx=0 item
            expected_count=$(/usr/bin/perl -0777 -ne 'my $n = 0; $n++ while m{<string>[^<]*</string>}gs; print $n;' <<<"$ql_orig_display_order_xml")
            local -a items
            items=()
            while [ "$idx" -lt "$expected_count" ]; do
                local item_raw=""
                # Preserve trailing LF characters inside array items by appending a sentinel
                # after PlistBuddy's own single trailing newline and stripping only that exact 2-char suffix (B5-04).
                if ! item_raw=$({ /usr/libexec/PlistBuddy -c "Print :displayOrder:$idx" "$ql_snap_plist" 2>/dev/null; rc=$?; printf 'X'; exit "$rc"; }); then
                    printf 'Warning: failed to read Quick Look displayOrder item %s during rollback.\n' "$idx" >&2
                    restore_rc=1
                    break
                fi
                item="${item_raw%$'\nX'}"
                if [ "$item" = "$item_raw" ]; then
                    item="${item_raw%X}"
                fi
                items+=("$item")
                idx=$((idx + 1))
            done
            count=${#items[@]}
            if [ "$restore_rc" -eq 0 ] && [ "$count" -eq "$expected_count" ]; then
                if [ "$count" -gt 0 ]; then
                    "$defaults_bin" write "$ql_domain" displayOrder -array "${items[@]}" || {
                        printf '%s\n' 'Warning: failed to restore Quick Look displayOrder preference.' >&2
                        restore_rc=1
                    }
                else
                    "$defaults_bin" write "$ql_domain" displayOrder -array || {
                        printf '%s\n' 'Warning: failed to restore empty Quick Look displayOrder preference.' >&2
                        restore_rc=1
                    }
                fi
            else
                restore_rc=1
            fi
        elif [ "$after_has_order" = true ]; then
            "$defaults_bin" delete "$ql_domain" displayOrder || {
                printf '%s\n' 'Warning: failed to remove added Quick Look displayOrder preference.' >&2
                restore_rc=1
            }
        fi
    fi

    # Only touch userHasOrdered when confirmed written by repair.
    if [ "$should_restore_flag" = true ]; then
        if [ "$ql_has_user_has_ordered" = true ]; then
            "$defaults_bin" write "$ql_domain" userHasOrdered -bool "$ql_orig_user_has_ordered" || {
                printf '%s\n' 'Warning: failed to restore Quick Look userHasOrdered preference.' >&2
                restore_rc=1
            }
        elif [ "$after_has_flag" = true ]; then
            "$defaults_bin" delete "$ql_domain" userHasOrdered || {
                printf '%s\n' 'Warning: failed to remove added Quick Look userHasOrdered preference.' >&2
                restore_rc=1
            }
        fi
    fi

    # Verify round-trip readback after restoring keys (P2-02).
    if [ "$restore_rc" -eq 0 ]; then
        local verify_plist="$work/ql-domain-verify.plist"
        local v_err="" v_rc=0 v_has_order=false v_order_xml="" v_has_flag=false v_flag=""
        v_err=$("$defaults_bin" export "$ql_domain" "$verify_plist" 2>&1) || v_rc=$?
        if [ "$v_rc" -eq 0 ] && [ -s "$verify_plist" ] && /usr/libexec/PlistBuddy -c 'Print' "$verify_plist" >/dev/null 2>&1; then
            if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$verify_plist" >/dev/null 2>&1; then
                v_has_order=true
                v_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$verify_plist" 2>/dev/null || true)
            fi
            if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$verify_plist" >/dev/null 2>&1; then
                v_has_flag=true
                v_flag=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$verify_plist" 2>/dev/null || true)
            fi
        elif [ "$v_rc" -ne 0 ] && printf '%s\n' "$v_err" | /usr/bin/grep -qi 'does not exist'; then
            local listed_rc=0
            ql_domain_listed || listed_rc=$?
            if [ "$listed_rc" -ne 1 ]; then
                restore_rc=1
            fi
        else
            restore_rc=1
        fi
        if [ "$restore_rc" -eq 0 ]; then
            if [ "$ql_has_display_order" != "$v_has_order" ] || [ "$ql_orig_display_order_xml" != "$v_order_xml" ] \
                || [ "$ql_has_user_has_ordered" != "$v_has_flag" ] || [ "$ql_orig_user_has_ordered" != "$v_flag" ]; then
                printf '%s\n' 'Warning: restored Quick Look preferences did not match snapshot on readback.' >&2
                restore_rc=1
            fi
        fi
    fi

    return "$restore_rc"
}

on_signal() {
    local sig="$1"
    signal_exit=$((128 + sig))
    exit "$signal_exit"
}

cleanup() {
    local status=$?
    # Disable errexit inside cleanup so a secondary failure (e.g. rm failing on target)
    # NEVER aborts Quick Look preference rollback, backup reporting, or lock release (B5-01).
    set +e
    # Shield rollback against a second signal and prevent re-entrant EXIT dispatch (P1-01).
    trap '' HUP INT TERM
    trap - EXIT
    if [ "$signal_exit" -ne 0 ]; then
        status="$signal_exit"
    elif [ "$install_completed" != true ] && [ "$status" -eq 0 ]; then
        status=1
    fi
    local keep_work=false
    if { [ "$status" -ne 0 ] || [ "$install_completed" != true ]; } && [ -n "$work" ] && [ -d "$work" ]; then
        if { [ -e "$target" ] || [ -L "$target" ]; } && [ -n "$staged_object_id" ]; then
            local current_id
            current_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            if [ "$current_id" = "$staged_object_id" ]; then
                if rm -rf "$target"; then
                    placed=true
                else
                    keep_work=true
                    printf 'Failed to remove staged %s during rollback; backup preserved at %s/previous.app\n' "$target" "$work" >&2
                fi
            elif [ "$placed" = true ]; then
                keep_work=true
                printf 'Target %s ownership changed during rollback; leaving current installation untouched and preserving backup at %s/previous.app\n' "$target" "$work" >&2
            fi
        fi
        if [ "$keep_work" = false ]; then
            if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
                if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                    local prev_id restored_id
                    prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
                    # Atomic exclusive restore via renameatx_np(RENAME_EXCL) + dev:ino check so a
                    # concurrent installer creating target cannot cause previous.app nesting (B7-18).
                    if /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" <<'JXA_RESTORE_EXCL'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) {
        throw Error('renameatx_np RENAME_EXCL restore failed for ' + argv[1] + ' (rc=' + rc + ')');
    }
}
JXA_RESTORE_EXCL
                    then
                        restored_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
                        if [ -n "$prev_id" ] && [ "$restored_id" = "$prev_id" ]; then
                            if [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                                "$lsregister_bin" -f "$target" >/dev/null 2>&1 || true
                                "$pluginkit_bin" -a "$target/Contents/PlugIns/MarkdownPreview.appex" >/dev/null 2>&1 || true
                            fi
                            printf '%s\n' 'Registration failed; previous application restored.' >&2
                        else
                            keep_work=true
                            printf 'Restored %s identity mismatch (%s != %s).\n' "$target" "$restored_id" "$prev_id" >&2
                        fi
                    else
                        keep_work=true
                        printf 'Registration failed and restoring the previous application failed; backup preserved at %s/previous.app\n' "$work" >&2
                    fi
                else
                    keep_work=true
                    printf 'Target %s already exists; backup preserved at %s/previous.app\n' "$target" "$work" >&2
                fi
            elif [ "$placed" = true ]; then
                printf '%s\n' 'Registration failed; incomplete installation removed.' >&2
            fi
        fi
        if [ "$repair_started" = true ]; then
            if ! restore_ql_keys_if_changed; then
                keep_work=true
                printf 'Quick Look preference recovery failed; original snapshot preserved at %s\n' "$ql_snap_plist" >&2
            fi
        fi
    fi
    if [ "$keep_work" = false ] && [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work" || true
    fi
    release_lock
    exit "$status"
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM
trap cleanup EXIT

acquire_lock
# Snapshot default Markdown editor state AFTER acquiring the installer lock so concurrent
# user/installer changes made while waiting on the lock are never reverted (B5-05).
editor_state=$("$source_app/Contents/MacOS/FluxMarkdown" --default-md-state)
work=$(umask 077 && mktemp -d "$app_dir/.flux-install.XXXXXX")
# Resolve snapshot errors BEFORE copying, placing, modifying preferences, or starting repair.
snapshot_ql_keys

/usr/bin/ditto "$source_app" "$work/FluxMarkdown.app"
/usr/bin/codesign --verify --deep --strict "$work/FluxMarkdown.app"
staged_object_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app")

if [ -e "$target" ] || [ -L "$target" ]; then
    mv "$target" "$work/previous.app"
fi
# Atomic exclusive placement via macOS renameatx_np(RENAME_EXCL) so a concurrent non-locked
# writer recreating FluxMarkdown.app fails cleanly instead of nesting FluxMarkdown.app/FluxMarkdown.app (P2-01).
if ! /usr/bin/osascript -l JavaScript - "$work/FluxMarkdown.app" "$target" <<'JXA_PLACE'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) {
        throw Error('renameatx_np RENAME_EXCL failed for ' + argv[1] + ' (rc=' + rc + ')');
    }
}
JXA_PLACE
then
    printf 'Atomic exclusive placement of %s failed (target may have been recreated concurrently); aborting.\n' "$target" >&2
    exit 1
fi
placed=true
placed_object_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
if [ "$placed_object_id" != "$staged_object_id" ]; then
    printf 'Placed %s identity (%s) does not match staged bundle (%s); aborting.\n' "$target" "$placed_object_id" "$staged_object_id" >&2
    exit 1
fi

repair_started=true
FLUX_QL_CHANGE_LEDGER="$work/ql-changes.json" "$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state"
final_object_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
if [ "$final_object_id" != "$staged_object_id" ]; then
    printf 'Target %s identity changed during repair (%s != %s); aborting.\n' "$target" "$final_object_id" "$staged_object_id" >&2
    exit 1
fi
install_completed=true
printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Existing editor preferences preserved.'
