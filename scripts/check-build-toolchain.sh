#!/bin/bash
set -euo pipefail
# This gate never changes xcode-select or the product deployment target.
TARGET=${1:-11.0}
if ! [[ "$TARGET" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "Invalid deployment target '$TARGET' (expected numeric version such as 11.0 or 12.0)." >&2
    exit 2
fi
XCODE_VERSION_OUT=$(xcodebuild -version) || {
    echo "Failed to query Xcode version via xcodebuild -version." >&2
    exit 1
}
XCODE_MAJOR=$(printf '%s\n' "$XCODE_VERSION_OUT" | awk '
    /^Xcode[[:space:]]+[0-9]+(\.[0-9]+)*([[:space:]]*)$/ {
        split($2, v, ".")
        count++
        major = v[1]
    }
    END {
        if (count == 1 && major ~ /^[0-9]+$/) {
            print major
        } else {
            exit 1
        }
    }
') || {
    echo "Could not parse a unique numeric Xcode version from xcodebuild -version output:" >&2
    printf '%s\n' "$XCODE_VERSION_OUT" >&2
    exit 1
}
if [ "$XCODE_MAJOR" -ge 27 ] && [ "${TARGET%%.*}" -lt 12 ]; then
    echo 'This Xcode cannot build the macOS 11 product target. Use DEVELOPER_DIR pointing to Xcode 16.4 (the release CI toolchain).' >&2
    echo 'For local diagnostics only, make app LOCAL_DEPLOYMENT_TARGET=12.0 explicitly opts into a higher local minimum; do not distribute that build as macOS 11-compatible.' >&2
    exit 1
fi
