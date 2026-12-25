#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/release-repo-guard.sh
source "$SCRIPT_DIR/release-repo-guard.sh"

OFFICIAL_CASK_FILE="../homebrew-tap/Drafts/flux-markdown-official.rb"
VERSION_FILE=".version"
LOCAL_DMG_PATH="build/artifacts/FluxMarkdown.dmg"
EXPECTED_UPSTREAM_URL="https://github.com/Homebrew/homebrew-cask.git"
CHECK_ONLY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --check-only)
            CHECK_ONLY=1
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./scripts/submit-to-homebrew.sh [--check-only]

Submits ../homebrew-tap/Drafts/flux-markdown-official.rb to Homebrew/homebrew-cask.
Refuses to submit unless the referenced release DMG is signed with Apple Developer ID
and passes macOS Gatekeeper + notarization validation.

Options:
  --check-only   Run cask style, SHA256, signing, and notarization preflight checks without
                 forking, cloning, or opening a GitHub PR.
EOF
            exit 0
            ;;
        *)
            echo "❌ Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if [ ! -f "$VERSION_FILE" ]; then
    echo "❌ Error: Version file not found. Run from project root." >&2
    exit 1
fi

if [ ! -f "$OFFICIAL_CASK_FILE" ]; then
    echo "❌ Error: Official cask not found at $OFFICIAL_CASK_FILE" >&2
    echo "Run ./scripts/update-homebrew-cask.sh first." >&2
    exit 1
fi

VERSION=$(tr -d '[:space:]' < "$VERSION_FILE")
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Error: Invalid version format in $VERSION_FILE: '$VERSION'" >&2
    exit 1
fi
EXPECTED_BUILD=$(echo "$VERSION" | cut -d'.' -f3)

WORK_DIR=$(mktemp -d)
DMG_FILE=""
MOUNT_DIR=""
MOUNT_DEV=""
ATTACH_ATTEMPTED=0
KEEP_WORK_ON_EXIT=0
cleanup() {
    local code=$?
    local detach_ok=true
    if [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -eq 1 ]; then
        detach_ok=false
    elif [ "${ATTACH_ATTEMPTED:-0}" -eq 1 ] || [ -n "$MOUNT_DIR" ] || [ -n "$MOUNT_DEV" ]; then
        if detach_dmg_mount_verified "${MOUNT_DIR:-}" "${DMG_FILE:-}" "${MOUNT_DEV:-}"; then
            MOUNT_DIR=""
            MOUNT_DEV=""
            ATTACH_ATTEMPTED=0
        else
            detach_ok=false
        fi
    fi
    if [ "$KEEP_WORK_ON_EXIT" -eq 0 ] && [ "$detach_ok" = true ] && [ "${FLUX_HDIUTIL_UNRESOLVED_GROUP:-0}" -ne 1 ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    elif [ -d "$WORK_DIR" ]; then
        echo "📝 Retained temporary Homebrew submission directory: $WORK_DIR" >&2
        echo "   Cleanup: rm -rf $(printf '%q' "$WORK_DIR")" >&2
    fi
    if [ "$detach_ok" != true ] && [ "$code" -eq 0 ]; then
        exit 125
    fi
}
trap cleanup EXIT

# Freeze an immutable snapshot FIRST before parsing any metadata from the cask.
FROZEN_CASK="$WORK_DIR/frozen-flux-markdown.rb"
cp "$OFFICIAL_CASK_FILE" "$FROZEN_CASK"

PARSED_META_FILE="$WORK_DIR/parsed-metadata.env"
python3 - "$FROZEN_CASK" "$VERSION" > "$PARSED_META_FILE" <<'PY'
from __future__ import annotations

import pathlib, re, shlex, sys

cask_path = pathlib.Path(sys.argv[1])
expected_version = sys.argv[2]
content = cask_path.read_text(encoding="utf-8")

top_versions: list[str] = []
top_hashes: list[str] = []
top_urls: list[str] = []
livecheck_urls: list[str] = []

depth = 0
in_livecheck = False
livecheck_depth = 0
heredoc_end: str | None = None

for raw_line in content.splitlines():
    if heredoc_end is not None:
        if raw_line.strip() == heredoc_end:
            heredoc_end = None
        continue

    stripped = raw_line.strip()
    if not stripped or stripped.startswith("#"):
        continue

    hd_match = re.search(r'<<[-~]?[\'"]?([A-Za-z_][A-Za-z0-9_]*)[\'"]?', stripped)
    if hd_match:
        heredoc_end = hd_match.group(1)

    if re.match(r'^end\b', stripped):
        if in_livecheck and depth == livecheck_depth:
            in_livecheck = False
            livecheck_depth = 0
        if depth > 0:
            depth -= 1
        continue

    if depth == 0 and re.match(r'^cask[ \t]+"[^"]+"[ \t]+do\b', stripped):
        depth = 1
        continue

    if depth == 1 and re.match(r'^livecheck[ \t]+do\b', stripped):
        depth = 2
        in_livecheck = True
        livecheck_depth = 2
        continue

    if depth >= 1 and re.search(r'\bdo\b(?:\s*\|[^|]*\|)?\s*$', stripped):
        depth += 1
        continue

    if depth == 1:
        vm = re.match(r'^version[ \t]+"([^"]+)"[ \t]*$', stripped)
        if vm:
            top_versions.append(vm.group(1))
            continue
        sm = re.match(r'^sha256[ \t]+"([^"]+)"[ \t]*$', stripped)
        if sm:
            top_hashes.append(sm.group(1))
            continue
        um = re.match(r'^url[ \t]+"([^"]+)"', stripped)
        if um:
            top_urls.append(um.group(1))
            continue
    elif in_livecheck and depth == livecheck_depth:
        um = re.match(r'^url[ \t]+"([^"]+)"', stripped)
        if um:
            livecheck_urls.append(um.group(1))
            continue
        sym = re.match(r'^url[ \t]+(:[a-z_][a-z0-9_]*)\b', stripped)
        if sym:
            livecheck_urls.append(sym.group(1))
            continue

if len(top_versions) != 1 or len(top_hashes) != 1 or len(top_urls) != 1:
    sys.exit(
        f"❌ Expected exactly one top-level version, sha256, and url in frozen cask "
        f"(found versions={top_versions!r}, sha256={top_hashes!r}, urls={top_urls!r})"
    )

cask_version = top_versions[0]
cask_sha = top_hashes[0]
cask_url_template = top_urls[0]
expected_url_template = 'https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg'
expected_appcast_url = 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml'

if cask_version != expected_version:
    sys.exit(f"❌ Official cask draft version ({cask_version}) does not match .version ({expected_version}).")
if not re.fullmatch(r'[0-9a-f]{64}', cask_sha):
    sys.exit(f"❌ Invalid sha256 in official cask draft: {cask_sha!r}")
if cask_url_template != expected_url_template:
    sys.exit(f"❌ Unexpected download URL template in official cask draft: {cask_url_template!r}")
if livecheck_urls not in ([":stable"], [expected_appcast_url]):
    sys.exit(f"❌ Unexpected livecheck URL(s) in official cask draft: {livecheck_urls!r}")

resolved_url = cask_url_template.replace('#{version}', cask_version)
print(f"CASK_VERSION={shlex.quote(cask_version)}")
print(f"CASK_SHA256={shlex.quote(cask_sha)}")
print(f"CASK_URL={shlex.quote(resolved_url)}")
PY
# shellcheck source=/dev/null
. "$PARSED_META_FILE"

echo "🔍 Checking official cask style..."
mkdir -p "$WORK_DIR/style-check/Casks/f"
cp "$FROZEN_CASK" "$WORK_DIR/style-check/Casks/f/flux-markdown.rb"
brew style "$WORK_DIR/style-check/Casks/f/flux-markdown.rb"
echo "✅ Cask style check passed"

echo ""
echo "🔐 Verifying public download URL, SHA256, bundle identity, Apple Developer ID signing, and notarization for v$CASK_VERSION..."
# B22-39: Validate finite connect and transfer deadlines for the public DMG download and remove
# partial downloads cleanly on error/timeout so a stalled endpoint never holds submission indefinitely!
CURL_CONNECT_TIMEOUT="${FLUX_HOMEBREW_DOWNLOAD_CONNECT_TIMEOUT:-30}"
CURL_MAX_TIME="${FLUX_HOMEBREW_DOWNLOAD_MAX_TIME:-300}"
python3 - "$CURL_CONNECT_TIMEOUT" "$CURL_MAX_TIME" <<'PY_CURL_TIMEOUT'
import math, sys
for label, raw, cap in (
    ("FLUX_HOMEBREW_DOWNLOAD_CONNECT_TIMEOUT", sys.argv[1], 300.0),
    ("FLUX_HOMEBREW_DOWNLOAD_MAX_TIME", sys.argv[2], 3600.0),
):
    try:
        v = float(raw)
    except ValueError:
        sys.exit(f"❌ Invalid {label}: {raw!r} (expected finite positive number <= {cap:g})")
    if not math.isfinite(v) or v <= 0 or v > cap:
        sys.exit(f"❌ Out-of-range {label}: {raw!r} (expected finite positive number <= {cap:g})")
PY_CURL_TIMEOUT
DMG_FILE="$WORK_DIR/FluxMarkdown.dmg"
echo "   Downloading public release DMG: $CASK_URL (connect<=${CURL_CONNECT_TIMEOUT}s, total<=${CURL_MAX_TIME}s)"
if ! curl -fsSL --connect-timeout "$CURL_CONNECT_TIMEOUT" --max-time "$CURL_MAX_TIME" "$CASK_URL" -o "$DMG_FILE"; then
    rm -f "$DMG_FILE" || true
    echo "❌ Error: Failed or timed out downloading public release DMG from $CASK_URL (connect<=${CURL_CONNECT_TIMEOUT}s, total<=${CURL_MAX_TIME}s); partial download removed." >&2
    exit 1
fi
DOWNLOADED_SHA=$(shasum -a 256 "$DMG_FILE" | awk '{print $1}')
if [ "$DOWNLOADED_SHA" != "$CASK_SHA256" ]; then
    echo "❌ Error: Downloaded DMG SHA256 ($DOWNLOADED_SHA) does not match cask ($CASK_SHA256)." >&2
    exit 1
fi
if [ -f "$LOCAL_DMG_PATH" ]; then
    LOCAL_SHA=$(shasum -a 256 "$LOCAL_DMG_PATH" | awk '{print $1}')
    if [ "$LOCAL_SHA" != "$CASK_SHA256" ]; then
        echo "⚠️  Note: Local DMG differs from public release DMG; continuing with verified public DMG." >&2
    fi
fi

MOUNT_DIR=$(mktemp -d)
ATTACH_ATTEMPTED=1
ATTACH_RC=0
attach_dmg_mount_bounded "$DMG_FILE" "$MOUNT_DIR" "${FLUX_HDIUTIL_CMD_TIMEOUT:-60}" || ATTACH_RC=$?
MOUNT_DEV="$ATTACHED_DMG_DEV"
if [ "$ATTACH_RC" -ne 0 ]; then
    if [ "$ATTACH_RC" -eq 124 ]; then
        echo "❌ Error: Timed out attaching public release DMG: $DMG_FILE" >&2
    else
        echo "❌ Error: Failed to attach public release DMG (rc=$ATTACH_RC): $DMG_FILE" >&2
    fi
    exit "$ATTACH_RC"
fi
APP_PATH="$MOUNT_DIR/FluxMarkdown.app"
if [ ! -d "$APP_PATH" ]; then
    echo "❌ Error: FluxMarkdown.app not found inside $DMG_FILE" >&2
    exit 1
fi

APP_BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
APP_SHORT_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
APP_BUILD_VER=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
if [ "$APP_BUNDLE_ID" != "com.xykong.Markdown" ]; then
    echo "❌ Error: Mounted app bundle identifier mismatch: '$APP_BUNDLE_ID' (expected com.xykong.Markdown)" >&2
    exit 1
fi
if [ "$APP_SHORT_VER" != "$CASK_VERSION" ] || [ "$APP_BUILD_VER" != "$EXPECTED_BUILD" ]; then
    echo "❌ Error: Mounted app version ($APP_SHORT_VER / $APP_BUILD_VER) does not match cask ($CASK_VERSION / $EXPECTED_BUILD)" >&2
    exit 1
fi

CODESIGN_INFO=$(codesign -dvv "$APP_PATH" 2>&1 || true)
if echo "$CODESIGN_INFO" | grep -q "Signature=adhoc" || ! echo "$CODESIGN_INFO" | grep -q "Authority=Developer ID Application:"; then
    echo "❌ Error: FluxMarkdown v$CASK_VERSION is NOT signed with an Apple Developer ID Application certificate." >&2
    echo "   Official Homebrew/homebrew-cask CI rejects unsigned/ad-hoc signed apps (see Homebrew/homebrew-cask#259976)." >&2
    echo "   See docs/release/HOMEBREW_SUBMISSION.md; use the personal tap until releases are Developer ID signed and notarized:" >&2
    echo "     brew install --cask xykong/tap/flux-markdown" >&2
    exit 1
fi

if ! spctl -a -vvv -t exec "$APP_PATH" >/dev/null 2>&1; then
    echo "❌ Error: FluxMarkdown.app failed macOS Gatekeeper (spctl) assessment." >&2
    echo "   Ensure the release is Developer ID signed and notarized before submitting to Homebrew/homebrew-cask." >&2
    exit 1
fi

if ! xcrun stapler validate "$APP_PATH" >/dev/null 2>&1 && ! xcrun stapler validate "$DMG_FILE" >/dev/null 2>&1; then
    echo "❌ Error: Neither FluxMarkdown.app nor FluxMarkdown.dmg has a valid stapled notarization ticket." >&2
    echo "   Notarize and staple the release before submitting to Homebrew/homebrew-cask." >&2
    exit 1
fi

detach_dmg_mount_verified "$MOUNT_DIR" "$DMG_FILE" "$MOUNT_DEV" || { echo "❌ Failed to detach DMG mount: $MOUNT_DIR" >&2; exit 1; }
MOUNT_DIR=""
MOUNT_DEV=""
ATTACH_ATTEMPTED=0
echo "✅ Bundle identity, Developer ID signature, Gatekeeper, and notarization ticket verified"

if [ "$CHECK_ONLY" -eq 1 ]; then
    echo ""
    echo "✅ Preflight checks passed for flux-markdown v$CASK_VERSION (--check-only)."
    exit 0
fi

GITHUB_USER=$(gh api user --jq '.login' 2>/dev/null || echo "")

if [ -z "$GITHUB_USER" ]; then
    echo "❌ Error: gh CLI not authenticated. Run: gh auth login" >&2
    exit 1
fi

echo ""
echo "🍺 Preparing to submit flux-markdown v$CASK_VERSION to Homebrew/homebrew-cask"
echo "   GitHub user: $GITHUB_USER"
echo ""

if ! gh repo view "$GITHUB_USER/homebrew-cask" &>/dev/null 2>&1; then
    echo "🔀 Forking Homebrew/homebrew-cask (this takes a moment)..."
    gh repo fork Homebrew/homebrew-cask --clone=false
    sleep 5
fi

echo "📥 Cloning your fork..."
gh repo clone "$GITHUB_USER/homebrew-cask" "$WORK_DIR/homebrew-cask"
cd "$WORK_DIR/homebrew-cask"

# Configure and verify trusted upstream remote, then branch DIRECTLY from upstream/master
# so independent commits on a diverged fork master can NEVER enter the submission PR.
if git remote get-url upstream >/dev/null 2>&1; then
    git remote set-url upstream "$EXPECTED_UPSTREAM_URL"
else
    git remote add upstream "$EXPECTED_UPSTREAM_URL"
fi
ACTUAL_UPSTREAM=$(git remote get-url upstream)
if [ "$ACTUAL_UPSTREAM" != "$EXPECTED_UPSTREAM_URL" ]; then
    echo "❌ Error: Unexpected upstream remote URL: $ACTUAL_UPSTREAM" >&2
    exit 1
fi
git fetch upstream master

BRANCH="add-flux-markdown-${CASK_VERSION}"
UPSTREAM_MASTER_OID=$(git rev-parse --verify upstream/master)
# B10-15, B14-22, B15-18, B16-07: Query GitHub REST pulls endpoint with supported `head=owner:branch`
# parameter and pagination (`gh api --paginate --slurp`), fail closed on ANY API / JSON / schema /
# ambiguity error BEFORE mutating branches, validate owner/branch/base/OID, and permit fresh
# submission ONLY on a verified empty list `[]`!
PR_LIST_ERR_FILE="$WORK_DIR/gh-pr-list.err"
PR_LIST_RC=0
ENCODED_HEAD=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${GITHUB_USER}:${BRANCH}")
EXISTING_PR_JSON=$(gh api --paginate --slurp "repos/Homebrew/homebrew-cask/pulls?state=open&head=${ENCODED_HEAD}&per_page=100" 2>"$PR_LIST_ERR_FILE") || PR_LIST_RC=$?
if [ "$PR_LIST_RC" -ne 0 ]; then
    echo "❌ Failed to query existing open Homebrew PRs for ${GITHUB_USER}:${BRANCH} (rc=$PR_LIST_RC); refusing to assume none exist:" >&2
    cat "$PR_LIST_ERR_FILE" >&2 || true
    exit 1
fi
EXISTING_PR_META=$(python3 - "$EXISTING_PR_JSON" "$GITHUB_USER" "$BRANCH" <<'PY_OPEN_PR'
import json, re, sys
raw, expected_owner, expected_branch = sys.argv[1:4]
if not raw.strip():
    sys.exit("❌ Open Homebrew PR lookup returned empty output; refusing to assume no PR exists.")
try:
    parsed = json.loads(raw)
except Exception as exc:
    sys.exit(f"❌ Open Homebrew PR lookup returned malformed JSON ({exc}); refusing to proceed.")
if not isinstance(parsed, list):
    sys.exit(f"❌ Open Homebrew PR lookup returned non-list JSON ({type(parsed).__name__}); refusing to proceed.")
# `--paginate --slurp` returns a list of pages (`[[...], ...]`), while single-page mocks may return `[...]`.
items = []
for entry in parsed:
    if isinstance(entry, list):
        items.extend(entry)
    elif isinstance(entry, dict):
        items.append(entry)
    else:
        sys.exit(f"❌ Open Homebrew PR lookup returned unexpected element ({type(entry).__name__}); refusing to proceed.")
if not items:
    raise SystemExit(0)
if len(items) > 1:
    urls = [str(it.get("html_url") or it.get("url") or "") for it in items if isinstance(it, dict)]
    sys.exit(f"❌ Open Homebrew PR lookup returned multiple ambiguous PRs ({urls!r}); resolve manually.")
pr = items[0]
if not isinstance(pr, dict):
    sys.exit("❌ Open Homebrew PR entry is not a JSON object; refusing to proceed.")
url = str(pr.get("html_url") or pr.get("url") or "").strip()
num = pr.get("number")
base_obj = pr.get("base") if isinstance(pr.get("base"), dict) else {}
head_obj = pr.get("head") if isinstance(pr.get("head"), dict) else {}
base = str(base_obj.get("ref") or pr.get("baseRefName") or "").strip()
head_oid = str(head_obj.get("sha") or pr.get("headRefOid") or "").strip()
head_ref = str(head_obj.get("ref") or pr.get("headRefName") or "").strip()
head_user = head_obj.get("user") if isinstance(head_obj.get("user"), dict) else {}
head_repo = head_obj.get("repo") if isinstance(head_obj.get("repo"), dict) else {}
head_repo_owner = head_repo.get("owner") if isinstance(head_repo.get("owner"), dict) else {}
head_owner_obj = pr.get("headRepositoryOwner")
head_owner = str(
    head_user.get("login")
    or head_repo_owner.get("login")
    or (head_owner_obj.get("login") if isinstance(head_owner_obj, dict) else (head_owner_obj or ""))
).strip()
if not url or not isinstance(num, int) or num <= 0:
    sys.exit(f"❌ Open Homebrew PR entry missing required url/number fields: {pr!r}")
if head_ref != expected_branch:
    sys.exit(f"❌ Open Homebrew PR head ref mismatch (got {head_ref!r}, expected {expected_branch!r}): {url}")
if head_owner.lower() != expected_owner.lower():
    sys.exit(f"❌ Open Homebrew PR head owner mismatch (got {head_owner!r}, expected {expected_owner!r}): {url}")
if base != "master" or not re.fullmatch(r"[0-9a-f]{40}", head_oid):
    sys.exit(f"❌ Open Homebrew PR ({url}) has unexpected base={base!r} or head sha={head_oid!r}; inspect manually.")
print(f"{url}\t{num}\t{base}\t{head_oid}")
PY_OPEN_PR
)
# B21-17: Shared live PR readback verifier used after BOTH existing-PR reuse AND fresh PR creation
# so a fork branch or PR head moving between lookup and creation/announcement is NEVER reported as success!
verify_live_homebrew_pr_readback() {
    local pr_num="$1" expected_oid="$2" known_url="${3:-}"
    if ! [[ "$pr_num" =~ ^[0-9]+$ ]] || [ "$pr_num" -le 0 ]; then
        echo "❌ Unresolved Homebrew PR verification: could not determine numeric PR number from '${known_url:-<empty>}'; inspect manually without creating a duplicate PR." >&2
        return 1
    fi
    local pr_view_out="" pr_view_rc=0
    pr_view_out=$(gh pr view "$pr_num" --repo Homebrew/homebrew-cask \
        --json number,url,state,baseRefName,headRefName,headRefOid,headRepositoryOwner) || pr_view_rc=$?
    if [ "$pr_view_rc" -ne 0 ]; then
        echo "❌ Unresolved Homebrew PR verification: failed to read back PR #$pr_num (${known_url:-https://github.com/Homebrew/homebrew-cask/pull/$pr_num}) (gh exit=$pr_view_rc); inspect manually without creating a duplicate PR." >&2
        return 1
    fi
    python3 - "$pr_view_out" "$pr_num" "$expected_oid" "$GITHUB_USER" "$BRANCH" "$known_url" <<'PY_VERIFY_LIVE_PR'
import json, re, sys

raw, expected_num_s, expected_oid, expected_owner, expected_branch, known_url = sys.argv[1:7]
expected_num = int(expected_num_s)
try:
    pr = json.loads(raw)
except Exception as exc:
    sys.exit(
        f"❌ Unresolved Homebrew PR #{expected_num} ({known_url or f'https://github.com/Homebrew/homebrew-cask/pull/{expected_num}'}): "
        f"malformed gh pr view JSON ({exc}); inspect manually without creating a duplicate PR."
    )
if not isinstance(pr, dict):
    sys.exit(f"❌ Unresolved Homebrew PR #{expected_num}: unexpected gh pr view response shape; inspect manually.")

expected_canonical_url = f"https://github.com/Homebrew/homebrew-cask/pull/{expected_num}"
raw_url = pr.get("url")
url = raw_url.strip() if isinstance(raw_url, str) else ""
num = pr.get("number")
state = str(pr.get("state") or "").strip().upper()
base = str(pr.get("baseRefName") or "").strip()
head_ref = str(pr.get("headRefName") or "").strip()
head_oid = str(pr.get("headRefOid") or "").strip()
owner_obj = pr.get("headRepositoryOwner")
head_owner = str(owner_obj.get("login") if isinstance(owner_obj, dict) else (owner_obj or "")).strip()

# B22-38: Require exact positive integer number == expected_num AND exact canonical upstream PR URL!
problems = []
if type(num) is not int or num != expected_num:
    problems.append(f"number={num!r} (expected integer {expected_num})")
if url != expected_canonical_url:
    problems.append(f"url={raw_url!r} (expected {expected_canonical_url!r})")
if state != "OPEN":
    problems.append(f"state={state!r} (expected 'OPEN')")
if base != "master":
    problems.append(f"baseRefName={base!r} (expected 'master')")
if head_ref != expected_branch:
    problems.append(f"headRefName={head_ref!r} (expected {expected_branch!r})")
if head_owner.lower() != expected_owner.lower():
    problems.append(f"headRepositoryOwner={head_owner!r} (expected {expected_owner!r})")
if not re.fullmatch(r"[0-9a-f]{40}", head_oid) or head_oid != expected_oid:
    problems.append(f"headRefOid={head_oid!r} (expected verified commit {expected_oid!r})")

if problems:
    display_url = url or known_url or expected_canonical_url
    sys.exit(
        f"❌ Unresolved Homebrew PR {display_url}: live readback disagrees with verified submission "
        f"({'; '.join(problems)}). Inspect or update that existing PR manually without creating a duplicate PR."
    )
PY_VERIFY_LIVE_PR
}

if [ -n "$EXISTING_PR_META" ]; then
    IFS=$'\t' read -r EXISTING_PR_URL EXISTING_PR_NUM EXISTING_PR_BASE EXISTING_PR_HEAD_OID <<< "$EXISTING_PR_META"
    if [ "$EXISTING_PR_BASE" != "master" ] || ! [[ "$EXISTING_PR_HEAD_OID" =~ ^[0-9a-f]{40}$ ]]; then
        echo "❌ Open Homebrew PR ($EXISTING_PR_URL) has unexpected base='$EXISTING_PR_BASE' or headRefOid='$EXISTING_PR_HEAD_OID'; inspect manually before retrying." >&2
        exit 1
    fi
    # Fetch exact PR head commit (preferring fork branch, falling back to upstream PR ref).
    if ! git cat-file -e "${EXISTING_PR_HEAD_OID}^{commit}" 2>/dev/null; then
        git fetch origin "$BRANCH" >/dev/null 2>&1 || true
    fi
    if ! git cat-file -e "${EXISTING_PR_HEAD_OID}^{commit}" 2>/dev/null && [ -n "$EXISTING_PR_NUM" ]; then
        git fetch upstream "pull/${EXISTING_PR_NUM}/head" >/dev/null 2>&1 || true
    fi
    if ! git cat-file -e "${EXISTING_PR_HEAD_OID}^{commit}" 2>/dev/null; then
        echo "❌ Could not fetch commit $EXISTING_PR_HEAD_OID for open Homebrew PR $EXISTING_PR_URL to verify its cask bytes." >&2
        exit 1
    fi
    PR_MERGE_BASE=$(git merge-base "$UPSTREAM_MASTER_OID" "$EXISTING_PR_HEAD_OID" 2>/dev/null || true)
    if [ -z "$PR_MERGE_BASE" ]; then
        echo "❌ Open Homebrew PR $EXISTING_PR_URL ($EXISTING_PR_HEAD_OID) shares no history with upstream/master." >&2
        exit 1
    fi
    # B31-38: Enforce the exact same single-commit, sole-parent, zero-merge, single-file, and
    # 100644 mode validation on open PRs (against PR merge base) as on reused fork branches!
    PR_COMMIT_COUNT=$(git rev-list --count "${PR_MERGE_BASE}..${EXISTING_PR_HEAD_OID}")
    PR_PARENTS=$(git rev-list --parents -n 1 "$EXISTING_PR_HEAD_OID")
    PR_MERGES=$(git rev-list --merges "${PR_MERGE_BASE}..${EXISTING_PR_HEAD_OID}")
    PR_DIFF_FILES=$(git diff --name-only "${PR_MERGE_BASE}..${EXISTING_PR_HEAD_OID}")
    PR_CASK_MODE=$(git ls-tree "${EXISTING_PR_HEAD_OID}" -- Casks/f/flux-markdown.rb | awk '{print $1}')
    if [ "$PR_COMMIT_COUNT" != "1" ] || [ "$PR_PARENTS" != "${EXISTING_PR_HEAD_OID} ${PR_MERGE_BASE}" ] || [ -n "$PR_MERGES" ] || [ "$PR_DIFF_FILES" != "Casks/f/flux-markdown.rb" ] || [ "$PR_CASK_MODE" != "100644" ]; then
        echo "❌ Open Homebrew PR $EXISTING_PR_URL ($EXISTING_PR_HEAD_OID) has unexpected commits/parents/files/mode (commits=$PR_COMMIT_COUNT, mode='$PR_CASK_MODE', files='$PR_DIFF_FILES'); inspect manually." >&2
        exit 1
    fi
    PR_CASK_TMP="$WORK_DIR/open-pr-cask.rb"
    if ! git show "${EXISTING_PR_HEAD_OID}:Casks/f/flux-markdown.rb" > "$PR_CASK_TMP" 2>/dev/null; then
        echo "❌ Open Homebrew PR $EXISTING_PR_URL ($EXISTING_PR_HEAD_OID) is missing Casks/f/flux-markdown.rb." >&2
        exit 1
    fi
    if ! cmp -s "$FROZEN_CASK" "$PR_CASK_TMP"; then
        echo "❌ Open Homebrew PR $EXISTING_PR_URL (head $EXISTING_PR_HEAD_OID) differs from the freshly verified frozen cask; update or close that PR manually." >&2
        exit 1
    fi
    # B21-17: Re-read live PR state by number right before announcing reuse so a concurrent push
    # to the open PR while its earlier snapshot was verified is caught!
    verify_live_homebrew_pr_readback "$EXISTING_PR_NUM" "$EXISTING_PR_HEAD_OID" "$EXISTING_PR_URL"
    echo "✅ Open Homebrew PR already exists and matches frozen cask (${GITHUB_USER}:${BRANCH}, head ${EXISTING_PR_HEAD_OID:0:12}): $EXISTING_PR_URL"
    exit 0
fi

KEEP_WORK_ON_EXIT=1
REUSE_REMOTE_BRANCH=0
VERIFIED_PR_OID=""
# B20-13: Check git ls-remote exit status explicitly so a transport error NEVER falls through
# into the fresh-branch path and overwrites/fast-forwards an unverified existing fork branch!
LS_REMOTE_BRANCH_RC=0
LS_REMOTE_BRANCH_OUT=$(git ls-remote --heads origin "refs/heads/${BRANCH}") || LS_REMOTE_BRANCH_RC=$?
if [ "$LS_REMOTE_BRANCH_RC" -ne 0 ]; then
    echo "❌ Error: Failed to query remote fork branch origin/$BRANCH (git ls-remote exit=$LS_REMOTE_BRANCH_RC); aborting without modifying fork." >&2
    exit 1
fi
if [ -n "$LS_REMOTE_BRANCH_OUT" ]; then
    echo "ℹ️  Found existing fork branch origin/$BRANCH; verifying whether it matches the checked cask..."
    git fetch origin "$BRANCH"
    REMOTE_BRANCH_OID=$(git rev-parse --verify FETCH_HEAD)
    if ! git merge-base --is-ancestor "$UPSTREAM_MASTER_OID" "$REMOTE_BRANCH_OID" 2>/dev/null; then
        echo "❌ Existing fork branch origin/$BRANCH ($REMOTE_BRANCH_OID) is not based on upstream/master; inspect or delete it manually before retrying." >&2
        exit 1
    fi
    # B12-20: Enforce the exact same single-commit, sole-parent, and single-file diff invariants on
    # reused fork branches as on fresh branches so multi-commit change+revert history can never slip into a PR!
    REMOTE_COMMIT_COUNT=$(git rev-list --count "${UPSTREAM_MASTER_OID}..${REMOTE_BRANCH_OID}")
    REMOTE_PARENTS=$(git rev-list --parents -n 1 "$REMOTE_BRANCH_OID")
    REMOTE_MERGES=$(git rev-list --merges "${UPSTREAM_MASTER_OID}..${REMOTE_BRANCH_OID}")
    REMOTE_DIFF_FILES=$(git diff --name-only "${UPSTREAM_MASTER_OID}..${REMOTE_BRANCH_OID}")
    REMOTE_CASK_MODE=$(git ls-tree "${REMOTE_BRANCH_OID}" -- Casks/f/flux-markdown.rb | awk '{print $1}')
    if [ "$REMOTE_COMMIT_COUNT" != "1" ] || [ "$REMOTE_PARENTS" != "${REMOTE_BRANCH_OID} ${UPSTREAM_MASTER_OID}" ] || [ -n "$REMOTE_MERGES" ] || [ "$REMOTE_DIFF_FILES" != "Casks/f/flux-markdown.rb" ] || [ "$REMOTE_CASK_MODE" != "100644" ]; then
        echo "❌ Existing fork branch origin/$BRANCH has divergent commits/parents/files/mode (commits=$REMOTE_COMMIT_COUNT, mode='$REMOTE_CASK_MODE', files='$REMOTE_DIFF_FILES'); inspect or delete it manually before retrying." >&2
        exit 1
    fi
    REMOTE_CASK_TMP="$WORK_DIR/remote-branch-cask.rb"
    git show "${REMOTE_BRANCH_OID}:Casks/f/flux-markdown.rb" > "$REMOTE_CASK_TMP"
    if ! cmp -s "$FROZEN_CASK" "$REMOTE_CASK_TMP"; then
        echo "❌ Existing fork branch origin/$BRANCH contains different Casks/f/flux-markdown.rb bytes than the verified frozen cask; inspect or delete it manually before retrying." >&2
        exit 1
    fi
    git checkout -B "$BRANCH" "$REMOTE_BRANCH_OID"
    # Verify checked-out bytes and run style + online audit even on a resumed fork branch so the
    # PR checklist never claims an unrun audit (B11-18).
    cmp -s "$FROZEN_CASK" Casks/f/flux-markdown.rb || {
        echo "❌ Error: Checked-out reused fork branch cask differs from verified frozen snapshot; aborting." >&2
        exit 1
    }
    brew style Casks/f/flux-markdown.rb
    echo "✅ Final style check passed (reused branch)"
    brew audit --cask --new --online Casks/f/flux-markdown.rb
    echo "✅ Online cask audit passed (reused branch)"
    REUSE_REMOTE_BRANCH=1
    VERIFIED_PR_OID="$REMOTE_BRANCH_OID"
    echo "✅ Reusing verified fork branch origin/$BRANCH ($REMOTE_BRANCH_OID); proceeding to PR creation."
fi

if [ "$REUSE_REMOTE_BRANCH" -eq 0 ]; then
    git checkout -B "$BRANCH" upstream/master

    mkdir -p Casks/f
    cp "$FROZEN_CASK" "Casks/f/flux-markdown.rb"

    echo ""
    echo "📄 Cask to be submitted:"
    echo "─────────────────────────────────"
    cat Casks/f/flux-markdown.rb
    echo "─────────────────────────────────"
    echo ""

    brew style Casks/f/flux-markdown.rb
    echo "✅ Final style check passed"
    brew audit --cask --new --online Casks/f/flux-markdown.rb
    echo "✅ Online cask audit passed"
    echo ""

    # Verify byte-for-byte identity against frozen checked cask and clean single-file PR diff against upstream/master.
    cmp -s "$FROZEN_CASK" Casks/f/flux-markdown.rb || {
        echo "❌ Error: Staged cask differs from verified frozen snapshot; aborting." >&2
        exit 1
    }

    git add -- Casks/f/flux-markdown.rb
    git commit --only -m "Add flux-markdown" -- Casks/f/flux-markdown.rb

    COMMIT_OID=$(git rev-parse --verify HEAD)
    COMMIT_COUNT=$(git rev-list --count "upstream/master..${COMMIT_OID}")
    DIFF_FILES=$(git diff --name-only "upstream/master..${COMMIT_OID}")
    if [ "$COMMIT_COUNT" != "1" ] || [ "$DIFF_FILES" != "Casks/f/flux-markdown.rb" ]; then
        echo "❌ Error: Submission branch diff against upstream/master is unexpected (commits=$COMMIT_COUNT, files='$DIFF_FILES'); aborting push." >&2
        exit 1
    fi
    # B11-17: Verify committed Git blob matches verified frozen cask BEFORE pushing so commit hooks
    # or clean filters cannot alter the submitted cask after style/audit checks.
    COMMITTED_CASK_TMP="$WORK_DIR/committed-branch-cask.rb"
    git show "${COMMIT_OID}:Casks/f/flux-markdown.rb" > "$COMMITTED_CASK_TMP"
    if ! cmp -s "$FROZEN_CASK" "$COMMITTED_CASK_TMP"; then
        echo "❌ Error: Committed blob at ${COMMIT_OID}:Casks/f/flux-markdown.rb differs from verified frozen cask; aborting push." >&2
        exit 1
    fi

    # B20-13: Make fresh fork branch creation conditional on an absent ref so a branch appearing
    # after lookup is rejected atomically instead of fast-forwarding an unverified branch!
    git push --force-with-lease="refs/heads/${BRANCH}:" origin "${COMMIT_OID}:refs/heads/${BRANCH}"
    VERIFIED_PR_OID="$COMMIT_OID"
fi

# B12-20: Reconfirm remote origin/$BRANCH still points at the exact verified OID immediately before creating the PR.
LIVE_REMOTE_BRANCH_OID=$(git ls-remote --heads origin "refs/heads/${BRANCH}" | awk -v ref="refs/heads/${BRANCH}" '$2 == ref {print $1}' | head -n 1)
if [ -z "$LIVE_REMOTE_BRANCH_OID" ] || [ "$LIVE_REMOTE_BRANCH_OID" != "$VERIFIED_PR_OID" ]; then
    echo "❌ Remote fork branch origin/$BRANCH (${LIVE_REMOTE_BRANCH_OID:-<empty>}) moved away from verified commit (${VERIFIED_PR_OID}); refusing PR creation." >&2
    exit 1
fi

INSTALL_CHECK_MARK=" "
if [ "${HOMEBREW_INSTALL_VERIFIED:-0}" = "1" ]; then
    INSTALL_CHECK_MARK="x"
fi

echo ""
echo "🚀 Creating PR to Homebrew/homebrew-cask..."

PR_URL=$(gh pr create \
    --repo Homebrew/homebrew-cask \
    --base master \
    --head "${GITHUB_USER}:${BRANCH}" \
    --title "Add flux-markdown" \
    --body "## flux-markdown

- **Name:** FluxMarkdown
- **Homepage:** https://github.com/xykong/flux-markdown
- **Desc:** Markdown previews in Finder QuickLook with diagrams and math
- **License:** GPL-3.0

**Checklist:**
- [x] I have read the [contribution guidelines](https://github.com/Homebrew/homebrew-cask/blob/master/CONTRIBUTING.md)
- [x] Release bundle is signed with Apple Developer ID and notarized (\`codesign\`, \`spctl\`, and \`xcrun stapler validate\` verified)
- [x] \`brew style Casks/f/flux-markdown.rb\` passes
- [x] \`brew audit --cask --new --online Casks/f/flux-markdown.rb\` passes
- [${INSTALL_CHECK_MARK}] Verified install works cleanly on macOS

**About:**
FluxMarkdown is a native macOS Markdown Quick Look extension and standalone document viewer supporting GitHub Flavored Markdown, Mermaid, Graphviz, Vega-Lite, Typst, MathJax/KaTeX math, syntax highlighting, table of contents, and PDF/HTML export.")

# B21-17: Extract the created PR number and read back its live state/base/owner/branch/headRefOid
# BEFORE reporting success so a fork branch advance between lookup and creation is caught!
CREATED_PR_URL=$(printf '%s\n' "$PR_URL" | grep -Eo 'https://github\.com/Homebrew/homebrew-cask/pull/[0-9]+' | tail -n 1 || true)
CREATED_PR_NUM="${CREATED_PR_URL##*/}"
if [ -z "$CREATED_PR_URL" ] || ! [[ "$CREATED_PR_NUM" =~ ^[0-9]+$ ]]; then
    echo "❌ Unresolved Homebrew PR creation: could not parse PR URL/number from gh pr create output ('$PR_URL'); inspect manually without creating a duplicate PR." >&2
    exit 1
fi
verify_live_homebrew_pr_readback "$CREATED_PR_NUM" "$VERIFIED_PR_OID" "$CREATED_PR_URL"

echo ""
echo "🎉 PR created: $CREATED_PR_URL"
echo ""
echo "📝 Temp work dir: $WORK_DIR/homebrew-cask"
printf '   Cleanup: rm -rf %q\n' "$WORK_DIR"
