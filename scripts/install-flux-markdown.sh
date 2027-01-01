#!/bin/bash
# Vendor-owned Homebrew Cask installer embedded in FluxMarkdown.dmg.
# Must remain self-contained, /bin/bash 3.2 compatible, with zero Python/uv/repo dependencies.
set -euo pipefail

usage() {
    printf '%s\n' 'Usage: install-flux-markdown.sh --source APP --appdir DIRECTORY' >&2
    exit 2
}

source_app=""
app_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --source)
            [ "$#" -ge 2 ] || usage
            source_app="$2"
            shift 2
            ;;
        --appdir)
            [ "$#" -ge 2 ] || usage
            app_dir="$2"
            shift 2
            ;;
        *)
            usage
            ;;
    esac
done

[[ "$source_app" = /* && "$app_dir" = /* ]] || {
    printf '%s\n' 'Absolute source and application directory required.' >&2
    exit 2
}

if [ -L "$source_app" ] || [ ! -d "$source_app" ] || [ ! -x "$source_app/Contents/MacOS/FluxMarkdown" ]; then
    printf '%s\n' "Invalid source application bundle: $source_app" >&2
    exit 2
fi

CODESIGN_BIN="${FLUX_CODESIGN_BIN:-/usr/bin/codesign}"
XATTR_BIN="${FLUX_XATTR_BIN:-/usr/bin/xattr}"
LSREGISTER_BIN="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
PLUGINKIT_BIN="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"

identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist" 2>/dev/null || true)
[ "$identifier" = 'com.xykong.Markdown' ] || {
    printf '%s\n' "Unexpected bundle identifier: ${identifier:-<missing>}" >&2
    exit 2
}

"$CODESIGN_BIN" --verify --deep --strict "$source_app"
# Preserve legacy tap quarantine handling without altering signed bundle bytes.
"$XATTR_BIN" -cr "$source_app" >/dev/null 2>&1 || true

editor_state=$("$source_app/Contents/MacOS/FluxMarkdown" --default-md-state)

mkdir -p "$app_dir"
target="$app_dir/FluxMarkdown.app"
work=$(mktemp -d "$app_dir/.flux-install.XXXXXX")
placed=false

cleanup() {
    status=$?
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "$placed" = true ]; then
        rm -rf "$target"
        if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
            mv "$work/previous.app" "$target"
            if [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                "$LSREGISTER_BIN" -f "$target" >/dev/null 2>&1 || true
                "$PLUGINKIT_BIN" -a "$target/Contents/PlugIns/MarkdownPreview.appex" >/dev/null 2>&1 || true
            fi
            printf '%s\n' 'Registration failed; previous application restored.' >&2
        else
            printf '%s\n' 'Registration failed; partial installation removed (no previous application was present to restore).' >&2
        fi
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT

/usr/bin/ditto "$source_app" "$work/FluxMarkdown.app"
"$CODESIGN_BIN" --verify --deep --strict "$work/FluxMarkdown.app"

if [ -e "$target" ] || [ -L "$target" ]; then
    mv "$target" "$work/previous.app"
fi

# Mark placed before moving into target so an interrupted swap still restores previous.app.
placed=true
mv "$work/FluxMarkdown.app" "$target"

"$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state"
printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Existing editor preferences preserved.'
