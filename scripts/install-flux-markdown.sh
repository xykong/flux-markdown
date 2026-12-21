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
work=$(umask 077 && mktemp -d "$app_dir/.flux-install.XXXXXX")

# Snapshot Quick Look displayOrder preferences before any registration mutation so partial failures can restore them.
ql_prefs_backup="$work/ql-prefs.plist"
ql_prefs_captured=false
if /usr/bin/defaults export com.apple.preferences.extensions.QuickLook "$ql_prefs_backup" >/dev/null 2>&1; then
    ql_prefs_captured=true
fi

placed=false
had_previous=false
repair_started=false

cleanup() {
    status=$?
    trap - EXIT
    local keep_work=false
    if [ "$status" -ne 0 ] && { [ "$placed" = true ] || [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; }; then
        rm -rf "$target"
        if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
            if mv "$work/previous.app" "$target"; then
                if [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$target" >/dev/null 2>&1 || true
                    /usr/bin/pluginkit -a "$target/Contents/PlugIns/MarkdownPreview.appex" >/dev/null 2>&1 || true
                fi
                printf '%s\n' 'Registration failed; previous application restored.' >&2
            else
                keep_work=true
                printf 'Registration failed and restoring the previous application failed; backup preserved at %s/previous.app\n' "$work" >&2
            fi
        else
            printf '%s\n' 'Registration failed; incomplete installation removed.' >&2
        fi
        if [ "$repair_started" = true ] && [ "$ql_prefs_captured" = true ] && [ -f "$ql_prefs_backup" ]; then
            /usr/bin/defaults import com.apple.preferences.extensions.QuickLook "$ql_prefs_backup" >/dev/null 2>&1 || true
        fi
    fi
    if [ "$keep_work" = false ]; then
        rm -rf "$work"
    fi
    exit "$status"
}
trap cleanup EXIT

/usr/bin/ditto "$source_app" "$work/FluxMarkdown.app"
/usr/bin/codesign --verify --deep --strict "$work/FluxMarkdown.app"
if [ -e "$target" ] || [ -L "$target" ]; then
    had_previous=true
    mv "$target" "$work/previous.app"
fi
placed=true
mv "$work/FluxMarkdown.app" "$target"
repair_started=true
"$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state"
printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Existing editor preferences preserved.'
