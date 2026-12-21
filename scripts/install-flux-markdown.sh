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
editor_state=$("$source_app/Contents/MacOS/FluxMarkdown" --default-md-state)
mkdir -p "$app_dir"
target="$app_dir/FluxMarkdown.app"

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
        open(my $fh, "+<&=", 9) or die "fdopen 9 failed: $!\n";
        my $deadline = time() + $timeout;
        while (1) {
            exit 0 if flock($fh, LOCK_EX | LOCK_NB);
            exit 11 if time() >= $deadline;
            sleep 0.1;
        }
    ' "$lock_timeout"; then
        exec 9>&- 2>/dev/null || true
        printf 'Timed out waiting for concurrent FluxMarkdown installer lock: %s\n' "$lock_file" >&2
        return 1
    fi
    lock_acquired=true
    return 0
}

release_lock() {
    if [ "$lock_acquired" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        exec 9>&- 2>/dev/null || true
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
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$ql_snap_plist" >/dev/null 2>&1; then
            ql_orig_display_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$ql_snap_plist" 2>/dev/null) || {
                printf 'Failed to serialize Quick Look displayOrder snapshot.\n' >&2
                return 1
            }
            ql_has_display_order=true
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$ql_snap_plist" >/dev/null 2>&1; then
            ql_orig_user_has_ordered=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$ql_snap_plist" 2>/dev/null) || {
                printf 'Failed to read Quick Look userHasOrdered snapshot.\n' >&2
                return 1
            }
            case "$ql_orig_user_has_ordered" in
                true|false) ql_has_user_has_ordered=true ;;
                *) printf 'Unexpected Quick Look userHasOrdered value in snapshot: %s\n' "$ql_orig_user_has_ordered" >&2; return 1 ;;
            esac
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

    # Only touch displayOrder if it actually changed during repair.
    if [ "$ql_has_display_order" != "$after_has_order" ] || [ "$ql_orig_display_order_xml" != "$after_order_xml" ]; then
        if [ "$ql_has_display_order" = true ]; then
            local count=0 idx=0 item
            local -a items
            items=()
            while item=$(/usr/libexec/PlistBuddy -c "Print :displayOrder:$idx" "$ql_snap_plist" 2>/dev/null); do
                items+=("$item")
                idx=$((idx + 1))
            done
            count=${#items[@]}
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
        elif [ "$after_has_order" = true ]; then
            "$defaults_bin" delete "$ql_domain" displayOrder || {
                printf '%s\n' 'Warning: failed to remove added Quick Look displayOrder preference.' >&2
                restore_rc=1
            }
        fi
    fi

    # Only touch userHasOrdered if it actually changed during repair.
    if [ "$ql_has_user_has_ordered" != "$after_has_flag" ] || [ "$ql_orig_user_has_ordered" != "$after_flag" ]; then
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

    return "$restore_rc"
}

cleanup() {
    local status=$?
    trap - EXIT
    local keep_work=false
    if [ "$status" -ne 0 ] && [ -n "$work" ] && [ -d "$work" ]; then
        if [ "$placed" = true ] && { [ -e "$target" ] || [ -L "$target" ]; }; then
            local current_id
            current_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            if [ -n "$staged_object_id" ] && [ "$current_id" = "$staged_object_id" ]; then
                rm -rf "$target"
            else
                keep_work=true
                printf 'Target %s ownership changed during rollback; leaving current installation untouched.\n' "$target" >&2
            fi
        fi
        if [ "$keep_work" = false ]; then
            if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
                if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                    if mv "$work/previous.app" "$target"; then
                        if [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                            "$lsregister_bin" -f "$target" >/dev/null 2>&1 || true
                            "$pluginkit_bin" -a "$target/Contents/PlugIns/MarkdownPreview.appex" >/dev/null 2>&1 || true
                        fi
                        printf '%s\n' 'Registration failed; previous application restored.' >&2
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
        rm -rf "$work"
    fi
    release_lock
    exit "$status"
}
trap cleanup EXIT

acquire_lock
work=$(umask 077 && mktemp -d "$app_dir/.flux-install.XXXXXX")
# Resolve snapshot errors BEFORE copying, placing, modifying preferences, or starting repair.
snapshot_ql_keys

/usr/bin/ditto "$source_app" "$work/FluxMarkdown.app"
/usr/bin/codesign --verify --deep --strict "$work/FluxMarkdown.app"
staged_object_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app")

if [ -e "$target" ] || [ -L "$target" ]; then
    mv "$target" "$work/previous.app"
fi
if [ -e "$target" ] || [ -L "$target" ]; then
    printf 'Target %s unexpectedly exists before placement; aborting.\n' "$target" >&2
    exit 1
fi
mv "$work/FluxMarkdown.app" "$target"
placed=true

repair_started=true
"$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state"
printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Existing editor preferences preserved.'
