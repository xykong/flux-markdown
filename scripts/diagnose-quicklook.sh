#!/bin/bash
# Read-only, allowlisted diagnostics for issue #49. No file contents or paths in output.
set -u
app_path="/Applications/FluxMarkdown.app"
probe_file=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --app) [ "$#" -ge 2 ] || exit 2; app_path="$2"; shift 2 ;;
        --file) [ "$#" -ge 2 ] || exit 2; probe_file="$2"; shift 2 ;;
        *) printf '%s\n' 'Usage: diagnose-quicklook.sh [--app APP_BUNDLE] [--file MARKDOWN_FILE]'; exit 2 ;;
    esac
done

# Bound every external system query so stuck LaunchServices/pluginkit/defaults daemons
# never hang callers indefinitely (B9-38).
CMD_TIMEOUT="${FLUX_DIAG_CMD_TIMEOUT:-8}"
if ! [[ "$CMD_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$CMD_TIMEOUT" -lt 1 ]; then
    CMD_TIMEOUT=8
fi

run_bounded_output() {
    local out_file err_file pid ticks=0 max_ticks=$((CMD_TIMEOUT * 10)) rc=0
    out_file=$(mktemp) || return 1
    err_file=$(mktemp) || { rm -f "$out_file"; return 1; }
    "$@" >"$out_file" 2>"$err_file" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$ticks" -ge "$max_ticks" ]; then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 0.1
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            rm -f "$out_file" "$err_file"
            return 124
        fi
        sleep 0.1
        ticks=$((ticks + 1))
    done
    wait "$pid" 2>/dev/null || rc=$?
    cat "$out_file"
    rm -f "$out_file" "$err_file"
    return "$rc"
}

run_bounded_status() {
    local pid ticks=0 max_ticks=$((CMD_TIMEOUT * 10)) rc=0
    "$@" >/dev/null 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$ticks" -ge "$max_ticks" ]; then
            kill -TERM "$pid" 2>/dev/null || true
            sleep 0.1
            kill -KILL "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.1
        ticks=$((ticks + 1))
    done
    wait "$pid" 2>/dev/null || rc=$?
    return "$rc"
}

scalar() {
    local value="$1"
    if [ -z "$value" ]; then printf '%s' unknown
    elif [[ "$value" =~ ^[a-zA-Z0-9._-]+$ ]] && [ "${#value}" -le 128 ]; then printf '%s' "$value"
    else printf '%s' invalid
    fi
}
plist() {
    run_bounded_output /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" || true
}
field() { printf '%s=%s\n' "$1" "$(scalar "$2")"; }

MOCK_MODE="${FLUX_DIAG_MOCK_MODE:-0}"

printf '%s\n' 'FluxMarkdown QuickLook diagnostics (read-only; no document contents or paths)'
if [ "$MOCK_MODE" = "1" ]; then
    field macos_version "${FLUX_DIAG_MOCK_MACOS_VERSION:-15.0}"
    field macos_build "${FLUX_DIAG_MOCK_MACOS_BUILD:-24A335}"
    field architecture "${FLUX_DIAG_MOCK_ARCH:-arm64}"
else
    field macos_version "$(run_bounded_output /usr/bin/sw_vers -productVersion || true)"
    field macos_build "$(run_bounded_output /usr/bin/sw_vers -buildVersion || true)"
    field architecture "$(run_bounded_output /usr/bin/uname -m || true)"
fi
field app_version "$(plist "$app_path" CFBundleShortVersionString)"
field app_build "$(plist "$app_path" CFBundleVersion)"
field app_display_version "$(plist "$app_path" FMDisplayVersion)"
field app_document_rank "$(run_bounded_output /usr/libexec/PlistBuddy -c 'Print :CFBundleDocumentTypes:0:LSHandlerRank' "$app_path/Contents/Info.plist" || true)"
extension_path="$app_path/Contents/PlugIns/MarkdownPreview.appex"
field extension_version "$(plist "$extension_path" CFBundleShortVersionString)"
field extension_point "$(plist "$extension_path" NSExtension:NSExtensionPointIdentifier)"

if [ "$MOCK_MODE" = "1" ]; then
    app_sig_rc="${FLUX_DIAG_MOCK_APP_SIG_RC:-1}"
    ext_sig_rc="${FLUX_DIAG_MOCK_EXT_SIG_RC:-1}"
    spctl_rc="${FLUX_DIAG_MOCK_SPCTL_RC:-1}"
else
    run_bounded_status /usr/bin/codesign --verify --deep --strict "$app_path"; app_sig_rc=$?
    run_bounded_status /usr/bin/codesign --verify --strict "$extension_path"; ext_sig_rc=$?
    run_bounded_status /usr/sbin/spctl --assess --type execute "$app_path"; spctl_rc=$?
fi

if [ "$app_sig_rc" -eq 0 ]; then
    printf '%s\n' 'app_signature_verification=passed'
elif [ "$app_sig_rc" -eq 124 ]; then
    printf '%s\n' 'app_signature_verification=timeout'
else
    printf '%s\n' 'app_signature_verification=failed'
fi
if [ "$ext_sig_rc" -eq 0 ]; then
    printf '%s\n' 'extension_signature_verification=passed'
elif [ "$ext_sig_rc" -eq 124 ]; then
    printf '%s\n' 'extension_signature_verification=timeout'
else
    printf '%s\n' 'extension_signature_verification=failed'
fi
if [ "$spctl_rc" -eq 0 ]; then
    printf '%s\n' 'gatekeeper_assessment=accepted'
elif [ "$spctl_rc" -eq 124 ]; then
    printf '%s\n' 'gatekeeper_assessment=timeout'
else
    printf '%s\n' 'gatekeeper_assessment=rejected-or-unavailable'
fi

if [ "$MOCK_MODE" = "1" ]; then
    registrations="${FLUX_DIAG_MOCK_PLUGINKIT_OUT:-}"
    registration_status="${FLUX_DIAG_MOCK_PLUGINKIT_RC:-0}"
else
    registrations=$(run_bounded_output /usr/bin/pluginkit -m -A -D -i com.xykong.Markdown.QuickLook)
    registration_status=$?
fi
if [ "$registration_status" -eq 0 ]; then
    printf '%s\n' "$registrations" | /usr/bin/awk '
        /com\.xykong\.Markdown\.QuickLook\(/ {
            total++; if ($1 == "+") enabled++; if ($1 == "-") disabled++;
        }
        END { printf "extension_registrations=%d\nextension_enabled_registrations=%d\nextension_disabled_registrations=%d\n", total, enabled, disabled }'
else
    printf '%s\n' 'extension_registrations=unavailable'
fi

if [ "$MOCK_MODE" = "1" ]; then
    order_raw="${FLUX_DIAG_MOCK_DISPLAY_ORDER:-}"
else
    order_raw=$(run_bounded_output /usr/bin/defaults read com.apple.preferences.extensions.QuickLook displayOrder || true)
fi
first_id=$(printf '%s\n' "$order_raw" |
    /usr/bin/sed -E 's/[",()]//g; s/^[[:space:]]+//; s/[[:space:]]+$//' |
    /usr/bin/grep -E '^[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+$' | /usr/bin/head -n 1 || true)
if [ -z "$first_id" ]; then printf '%s\n' 'flux_first_in_saved_order=unknown'
elif [ "$first_id" = "com.xykong.Markdown.QuickLook" ]; then printf '%s\n' 'flux_first_in_saved_order=true'
else printf '%s\n' 'flux_first_in_saved_order=false'; fi

if [ "$MOCK_MODE" = "1" ]; then
    if [ -n "${FLUX_DIAG_MOCK_DEFAULT_MD_HANDLER+x}" ]; then
        field default_md_handler "$FLUX_DIAG_MOCK_DEFAULT_MD_HANDLER"
    else
        printf '%s\n' 'default_md_handler=unavailable'
    fi
elif command -v duti >/dev/null 2>&1; then
    field default_md_handler "$(run_bounded_output duti -x md | /usr/bin/tail -n 1 || true)"
else
    printf '%s\n' 'default_md_handler=unavailable'
fi

if [ -n "$probe_file" ]; then
    if [ "$MOCK_MODE" = "1" ]; then
        uti="${FLUX_DIAG_MOCK_PROBE_UTI:-}"
        if [ -n "$uti" ] && [ "$uti" != "(null)" ]; then
            field probe_file_uti "$uti"
        else
            printf '%s\n' 'probe_file_uti=unavailable'
        fi
    elif uti=$(run_bounded_output /usr/bin/mdls -name kMDItemContentType -raw "$probe_file") && [ "$uti" != "(null)" ]; then
        field probe_file_uti "$uti"
    else
        printf '%s\n' 'probe_file_uti=unavailable'
    fi
fi
printf '%s\n' 'selected_preview_provider=unknown' \
    'Note: registration/order/association do not prove which provider Finder actually selected.' \
    'Note: Gatekeeper rejection of an ad-hoc development build alone does not establish the cause.'
