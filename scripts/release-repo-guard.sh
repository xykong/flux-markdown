#!/bin/bash
# Shared repository identity and authoritative GitHub access checks for release scripts.
# Intended to be sourced by release.sh, publish-release.sh, delete_release.sh, and build-release-remotely.sh.

resolve_canonical_release_repo() {
    TARGET_REPO="${RELEASE_TARGET_REPO:-xykong/flux-markdown}"
    if ! [[ "$TARGET_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        echo "❌ Error: Invalid RELEASE_TARGET_REPO '$TARGET_REPO' (expected owner/repo)." >&2
        return 1
    fi
    # Never let ambient GH_REPO redirect gh operations to a different repository.
    unset GH_REPO
    export TARGET_REPO
}

_extract_github_owner_repo() {
    local url="$1"
    python3 - "$url" <<'PY'
import re, sys
url = sys.argv[1].strip()
patterns = [
    r'^https?://github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$',
    r'^git@github\.com:([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?$',
    r'^ssh://git@github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$',
]
for pat in patterns:
    m = re.match(pat, url)
    if m:
        print(m.group(1))
        raise SystemExit(0)
raise SystemExit(1)
PY
}

verify_origin_matches_target_repo() {
    local expected_repo="${1:-$TARGET_REPO}"
    local repo_dir="${2:-}"
    local fetch_url fetch_repo expected_lower push_urls_raw push_url push_repo push_count
    if [ -n "$repo_dir" ]; then
        fetch_url=$(git -C "$repo_dir" remote get-url origin 2>/dev/null) || {
            echo "❌ Error: git remote 'origin' is not configured in $repo_dir." >&2
            return 1
        }
        push_urls_raw=$(git -C "$repo_dir" remote get-url --push --all origin 2>/dev/null) || {
            echo "❌ Error: git push URL for remote 'origin' is not configured in $repo_dir." >&2
            return 1
        }
    else
        fetch_url=$(git remote get-url origin 2>/dev/null) || {
            echo "❌ Error: git remote 'origin' is not configured." >&2
            return 1
        }
        push_urls_raw=$(git remote get-url --push --all origin 2>/dev/null) || {
            echo "❌ Error: git push URL for remote 'origin' is not configured." >&2
            return 1
        }
    fi

    fetch_repo=$(_extract_github_owner_repo "$fetch_url" 2>/dev/null || true)
    expected_lower=$(printf '%s' "$expected_repo" | tr '[:upper:]' '[:lower:]')

    if [ "$(printf '%s' "$fetch_repo" | tr '[:upper:]' '[:lower:]')" != "$expected_lower" ]; then
        echo "❌ Error: origin fetch URL ($fetch_url) does not match target repository $expected_repo." >&2
        return 1
    fi

    # Expand ALL effective push URLs and reject multiple targets or any mismatched target (P2-05, B5-14).
    push_count=0
    while IFS= read -r push_url; do
        [ -n "$push_url" ] || continue
        push_count=$((push_count + 1))
        push_repo=$(_extract_github_owner_repo "$push_url" 2>/dev/null || true)
        if [ "$(printf '%s' "$push_repo" | tr '[:upper:]' '[:lower:]')" != "$expected_lower" ]; then
            echo "❌ Error: origin push URL ($push_url) does not match target repository $expected_repo." >&2
            return 1
        fi
    done <<EOF
$push_urls_raw
EOF
    if [ "$push_count" -ne 1 ]; then
        echo "❌ Error: origin must resolve to exactly 1 push URL matching $expected_repo (found $push_count)." >&2
        return 1
    fi
}

verify_github_repo_access() {
    local err_file rc=0 actual_repo expected_lower
    err_file=$(mktemp)
    actual_repo=$(gh api "repos/$TARGET_REPO" --jq '.full_name' 2>"$err_file") || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "❌ Error: Cannot access GitHub repository $TARGET_REPO (refusing to infer missing releases from auth/repo errors):" >&2
        cat "$err_file" >&2
        rm -f "$err_file"
        return 1
    fi
    expected_lower=$(printf '%s' "$TARGET_REPO" | tr '[:upper:]' '[:lower:]')
    if [ "$(printf '%s' "$actual_repo" | tr '[:upper:]' '[:lower:]')" != "$expected_lower" ]; then
        echo "❌ Error: GitHub API resolved repository '$actual_repo', expected '$TARGET_REPO'." >&2
        rm -f "$err_file"
        return 1
    fi
    # Confirm releases inventory endpoint is also readable for this repo.
    if ! gh api "repos/$TARGET_REPO/releases?per_page=1" >/dev/null 2>"$err_file"; then
        echo "❌ Error: Cannot read GitHub releases inventory for $TARGET_REPO:" >&2
        cat "$err_file" >&2
        rm -f "$err_file"
        return 1
    fi
    rm -f "$err_file"
}

RELEASE_OP_LOCK_ACQUIRED=false
RELEASE_OP_LOCK_FILE=""

# OS-managed exclusive flock(2) on FD 8 coordinating release publication and deletion
# for the same repository + version so concurrent publish/delete cannot race (P1-01).
acquire_release_operation_lock() {
    local repo="$1"
    local version="$2"
    local timeout="${FLUX_RELEASE_LOCK_TIMEOUT:-60}"
    local git_common_dir safe_repo
    git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null || printf '.git')
    safe_repo=$(printf '%s' "$repo" | tr -c 'A-Za-z0-9._-' '_')
    mkdir -p "$git_common_dir"
    RELEASE_OP_LOCK_FILE="${git_common_dir}/flux-release-${safe_repo}-${version}.flock"
    if [ -L "$RELEASE_OP_LOCK_FILE" ] || [ -d "$RELEASE_OP_LOCK_FILE" ]; then
        echo "❌ Refusing unsafe release operation lock path: $RELEASE_OP_LOCK_FILE" >&2
        return 1
    fi
    exec 8<>"$RELEASE_OP_LOCK_FILE"
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=time,sleep -e '
        my $timeout = shift @ARGV;
        open(my $fh, "+<&=", 8) or die "fdopen 8 failed: $!\n";
        my $deadline = time() + $timeout;
        while (1) {
            exit 0 if flock($fh, LOCK_EX | LOCK_NB);
            exit 11 if time() >= $deadline;
            sleep 0.05;
        }
    ' "$timeout"; then
        { exec 8>&-; } 2>/dev/null || true
        echo "❌ Timed out waiting for concurrent release lock: $RELEASE_OP_LOCK_FILE" >&2
        return 1
    fi
    RELEASE_OP_LOCK_ACQUIRED=true
    return 0
}

release_release_operation_lock() {
    if [ "${RELEASE_OP_LOCK_ACQUIRED:-false}" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 8) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 8>&-; } 2>/dev/null || true
        RELEASE_OP_LOCK_ACQUIRED=false
    fi
}
