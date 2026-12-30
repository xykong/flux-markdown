#!/usr/bin/env bash
# Content-addressed incremental stamp for web-renderer/dist.
# Keeps the stamp outside web-renderer/dist/ so Vite's emptyOutDir never wipes it
# and Xcode never copies it into app/extension bundles.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STAMP_FILE="$ROOT/build/renderer-dist.sha256"

compute_fingerprint() {
  (
    cd "$ROOT"
    printf 'node=%s\n' "$(node --version)"
    find web-renderer/src web-renderer/public \
      -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r rel; do
      shasum -a 256 "$rel"
    done
    for f in \
      web-renderer/index.html \
      web-renderer/vite.config.ts \
      web-renderer/tsconfig.json \
      web-renderer/package.json \
      web-renderer/package-lock.json; do
      if [ -f "$f" ]; then
        shasum -a 256 "$f"
      fi
    done
  ) | shasum -a 256 | awk '{print $1}'
}

dist_outputs_present() {
  [ -f "$ROOT/web-renderer/dist/index.html" ] \
    && [ -f "$ROOT/web-renderer/dist/.vite/manifest.json" ] \
    && [ -d "$ROOT/web-renderer/dist/assets" ]
}

case "${1:-check}" in
  check)
    if [ "${FORCE_RENDERER:-0}" = "1" ]; then
      exit 1
    fi
    if ! dist_outputs_present || [ ! -f "$STAMP_FILE" ]; then
      exit 1
    fi
    current="$(compute_fingerprint)"
    recorded="$(cat "$STAMP_FILE" 2>/dev/null || true)"
    [ "$current" = "$recorded" ]
    ;;
  write)
    mkdir -p "$(dirname "$STAMP_FILE")"
    compute_fingerprint > "$STAMP_FILE"
    ;;
  *)
    echo "Usage: $0 [check|write]" >&2
    exit 2
    ;;
esac
