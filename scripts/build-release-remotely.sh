#!/bin/bash
# Build this exact commit using the pinned macOS 11-capable CI toolchain.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

ref=${1:?Usage: build-release-remotely.sh REF [EXPECTED_COMMIT]}
pinned_commit="${2:-}"
resolve_canonical_release_repo
verify_origin_matches_target_repo
verify_github_repo_access

expected_commit=$(git rev-parse --verify "$ref^{commit}")
if [ -n "$pinned_commit" ]; then
    pinned_resolved=$(git rev-parse --verify "${pinned_commit}^{commit}")
    if [ "$expected_commit" != "$pinned_resolved" ]; then
        echo "❌ Ref $ref ($expected_commit) does not match pinned release commit ($pinned_resolved)." >&2
        exit 1
    fi
    expected_commit="$pinned_resolved"
fi
expected_version=$(git show "${expected_commit}:.version" | tr -d '[:space:]')
run_url=$(gh workflow run release-build.yml --repo "$TARGET_REPO" --ref "$ref")
printf '%s\n' "$run_url" >&2
run_id=${run_url##*/}
[[ "$run_id" =~ ^[0-9]+$ ]] || { echo 'Missing workflow run ID' >&2; exit 1; }
gh run watch "$run_id" --repo "$TARGET_REPO" --exit-status >&2
actual_commit=$(gh run view "$run_id" --repo "$TARGET_REPO" --json headSha --jq .headSha)
[ "$actual_commit" = "$expected_commit" ] || { echo 'Workflow commit mismatch' >&2; exit 1; }
output="$PWD/build/remote-release-$run_id"
mkdir -p "$output"
gh run download "$run_id" --repo "$TARGET_REPO" -n release-app -D "$output"
[ "$(tr -d '[:space:]' < "$output/commit.txt")" = "$expected_commit" ] || exit 1
[ "$(tr -d '[:space:]' < "$output/version.txt")" = "$expected_version" ] || exit 1
checksum=$(awk '{print $1}' "$output/SHA256SUMS")
[ "$(shasum -a 256 "$output/FluxMarkdown.app.zip" | awk '{print $1}')" = "$checksum" ] || exit 1
ditto -x -k "$output/FluxMarkdown.app.zip" "$output"
app="$output/FluxMarkdown.app"
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" = "$expected_version" ] || exit 1

# verify-release-entitlements.sh enforces exact arm64+x86_64 arch sets, per-slice macOS 11.0 minos,
# packaged Sparkle key/feed URL, codesign integrity, and all 6 role×arch entitlement policies.
"$SCRIPT_DIR/verify-release-entitlements.sh" --expected-version "$expected_version" "$app" >&2
printf '%s\n' "$app"
