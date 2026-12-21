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
lock_dir="$app_dir/.flux-install.lock"
lock_acquired=false
work=""
placed=false
staged_object_id=""
repair_started=false
ql_domain="com.apple.preferences.extensions.QuickLook"
ql_snap_plist=""
ql_has_display_order=false
ql_has_user_has_ordered=false
ql_orig_user_has_ordered=""
ql_orig_display_order_xml=""

acquire_lock() {
    local deadline=$((SECONDS + lock_timeout))
    local my_lstart
    my_lstart=$(/bin/ps -p "$$" -o lstart= 2>/dev/null | /usr/bin/tr -s ' ' || echo "unknown")
    while true; do
        if mkdir "$lock_dir" 2>/dev/null; then
            printf '%s\n%s\n' "$$" "$my_lstart" > "$lock_dir/owner"
            lock_acquired=true
            return 0
        fi
        if [ -f "$lock_dir/owner" ]; then
            local owner_pid owner_lstart current_lstart
            owner_pid=$(sed -n '1p' "$lock_dir/owner" 2>/dev/null || true)
            owner_lstart=$(sed -n '2p' "$lock_dir/owner" 2>/dev/null || true)
            if [[ "$owner_pid" =~ ^[0-9]+$ ]]; then
                current_lstart=$(/bin/ps -p "$owner_pid" -o lstart= 2>/dev/null | /usr/bin/tr -s ' ' || true)
                if [ -z "$current_lstart" ] || { [ -n "$owner_lstart" ] && [ "$current_lstart" != "$owner_lstart" ]; }; then
                    rm -rf "$lock_dir" 2>/dev/null || true
                    continue
                fi
            fi
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            printf '%s\n' "Timed out waiting for concurrent FluxMarkdown installer lock: $lock_dir" >&2
            return 1
        fi
        sleep 0.2
    done
}

release_lock() {
    if [ "$lock_acquired" = true ] && [ -d "$lock_dir" ]; then
        local owner_pid
        owner_pid=$(sed -n '1p' "$lock_dir/owner" 2>/dev/null || true)
        if [ "$owner_pid" = "$$" ]; then
            rm -rf "$lock_dir" 2>/dev/null || true
        fi
        lock_acquired=false
    fi
}

# Snapshot ONLY the two Quick Look preference keys touched by repair (never import the whole domain).
snapshot_ql_keys() {
    ql_snap_plist="$work/ql-domain-before.plist"
    if "$defaults_bin" export "$ql_domain" "$ql_snap_plist" >/dev/null 2>&1 && [ -s "$ql_snap_plist" ]; then
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$ql_snap_plist" >/dev/null 2>&1; then
            ql_has_display_order=true
            ql_orig_display_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$ql_snap_plist" 2>/dev/null || true)
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$ql_snap_plist" >/dev/null 2>&1; then
            ql_has_user_has_ordered=true
            ql_orig_user_has_ordered=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$ql_snap_plist" 2>/dev/null || true)
        fi
    fi
}

restore_ql_keys_if_changed() {
    local after_plist="$work/ql-domain-after.plist"
    local after_has_order=false after_order_xml="" after_has_flag=false after_flag=""
    if "$defaults_bin" export "$ql_domain" "$after_plist" >/dev/null 2>&1 && [ -s "$after_plist" ]; then
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$after_plist" >/dev/null 2>&1; then
            after_has_order=true
            after_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$after_plist" 2>/dev/null || true)
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$after_plist" >/dev/null 2>&1; then
            after_has_flag=true
            after_flag=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$after_plist" 2>/dev/null || true)
        fi
    fi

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
                "$defaults_bin" write "$ql_domain" displayOrder -array "${items[@]}" || \
                    printf '%s\n' 'Warning: failed to restore Quick Look displayOrder preference.' >&2
            else
                "$defaults_bin" write "$ql_domain" displayOrder -array || \
                    printf '%s\n' 'Warning: failed to restore empty Quick Look displayOrder preference.' >&2
            fi
        elif [ "$after_has_order" = true ]; then
            "$defaults_bin" delete "$ql_domain" displayOrder || \
                printf '%s\n' 'Warning: failed to remove added Quick Look displayOrder preference.' >&2
        fi
    fi

    # Only touch userHasOrdered if it actually changed during repair.
    if [ "$ql_has_user_has_ordered" != "$after_has_flag" ] || [ "$ql_orig_user_has_ordered" != "$after_flag" ]; then
        if [ "$ql_has_user_has_ordered" = true ]; then
            "$defaults_bin" write "$ql_domain" userHasOrdered -bool "$ql_orig_user_has_ordered" || \
                printf '%s\n' 'Warning: failed to restore Quick Look userHasOrdered preference.' >&2
        elif [ "$after_has_flag" = true ]; then
            "$defaults_bin" delete "$ql_domain" userHasOrdered || \
                printf '%s\n' 'Warning: failed to remove added Quick Look userHasOrdered preference.' >&2
        fi
    fi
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
            restore_ql_keys_if_changed || true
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
