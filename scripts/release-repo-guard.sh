#!/bin/bash
# Shared repository identity and authoritative GitHub access checks for release scripts.
# Intended to be sourced by release.sh, publish-release.sh, delete_release.sh, and build-release-remotely.sh.

resolve_canonical_release_repo() {
    local requested_repo="${RELEASE_TARGET_REPO:-xykong/flux-markdown}"
    if ! [[ "$requested_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        echo "❌ Error: Invalid RELEASE_TARGET_REPO '$requested_repo' (expected owner/repo)." >&2
        return 1
    fi
    # Never let ambient GH_REPO redirect gh operations to a different repository.
    unset GH_REPO
    CANONICAL_TARGET_REPO=$(printf '%s' "$requested_repo" | tr '[:upper:]' '[:lower:]')
    # Distribution channels (Sparkle feed, Homebrew tap/official cask, MacPorts Portfile, release notes)
    # are bound to canonical xykong/flux-markdown; reject alternate repositories before any remote write (B10-12).
    if [ "$CANONICAL_TARGET_REPO" != "xykong/flux-markdown" ]; then
        echo "❌ Error: Alternate RELEASE_TARGET_REPO '$requested_repo' is unsupported; release distribution is canonical-only (xykong/flux-markdown)." >&2
        return 1
    fi
    TARGET_REPO="xykong/flux-markdown"
    export TARGET_REPO CANONICAL_TARGET_REPO
}

# Query actual attachment state for a DMG mountpoint (B13-19):
# Prints one of: absent | not-attached | attached | unknown
_query_dmg_mount_state() {
    local mount_point="$1"
    local backing_image="${2:-}"
    if [ -z "$mount_point" ] || [ ! -e "$mount_point" ]; then
        printf 'absent\n'
        return 0
    fi
    local info_plist="" info_rc=0
    info_plist=$(hdiutil info -plist 2>/dev/null) || info_rc=$?
    python3 - "$mount_point" "$backing_image" "$info_rc" "$info_plist" <<'PY_MOUNT_STATE'
import os, plistlib, sys

mp_raw, img_raw, info_rc_raw, info_text = sys.argv[1:5]
info_rc = int(info_rc_raw)
if not os.path.exists(mp_raw):
    print("absent")
    raise SystemExit(0)

mp_real = os.path.realpath(mp_raw)
img_real = os.path.realpath(img_raw) if img_raw else ""

# 1. OS mount-boundary check: a mounted filesystem has a different st_dev than its parent directory.
same_dev = False
dir_empty = False
try:
    st_mp = os.lstat(mp_raw)
    st_parent = os.lstat(os.path.dirname(os.path.abspath(mp_raw)) or "/")
    same_dev = (st_mp.st_dev == st_parent.st_dev)
    if os.path.isdir(mp_raw) and not os.path.islink(mp_raw):
        dir_empty = (len(os.listdir(mp_raw)) == 0)
except OSError:
    print("unknown")
    raise SystemExit(0)

if not same_dev:
    print("attached")
    raise SystemExit(0)

# 2. Authoritative hdiutil info -plist inspection when available.
plist_valid = False
if info_rc == 0 and info_text.strip().startswith("<?xml"):
    try:
        parsed = plistlib.loads(info_text.encode("utf-8"))
        if isinstance(parsed, dict) and isinstance(parsed.get("images"), list):
            plist_valid = True
            for image in parsed["images"]:
                if not isinstance(image, dict):
                    continue
                for ent in (image.get("system-entities") or []):
                    if not isinstance(ent, dict):
                        continue
                    ent_mp = ent.get("mount-point")
                    if ent_mp and (ent_mp == mp_raw or os.path.realpath(ent_mp) == mp_real):
                        print("attached")
                        raise SystemExit(0)
                if img_real:
                    ent_img = image.get("image-path")
                    if ent_img and os.path.realpath(ent_img) == img_real:
                        for ent in (image.get("system-entities") or []):
                            if isinstance(ent, dict) and ent.get("mount-point"):
                                ent_mp = ent["mount-point"]
                                if ent_mp == mp_raw or os.path.realpath(ent_mp) == mp_real:
                                    print("attached")
                                    raise SystemExit(0)
    except Exception:
        plist_valid = False

if plist_valid:
    print("not-attached")
elif info_rc == 0 and same_dev and dir_empty:
    # Stubbed hdiutil in tests with confirmed empty local directory on same device -> not attached.
    print("not-attached")
elif info_rc != 0:
    print("unknown")
else:
    # Non-empty directory with unparseable/stubbed hdiutil info -> treat as attached so detach runs.
    print("attached")
PY_MOUNT_STATE
}

# Bounded DMG detach helper: queries actual attachment state before/after detach, cleans empty
# pre-mount directories cleanly without false errors, checks rmdir, and preserves backing files
# whenever attachment state remains active or unknown (B10-29, B13-19).
detach_dmg_mount_verified() {
    local mount_point="$1"
    local backing_image="${2:-}"
    if [ -z "$mount_point" ] || [ ! -e "$mount_point" ]; then
        return 0
    fi
    local state
    state=$(_query_dmg_mount_state "$mount_point" "$backing_image")
    if [ "$state" = "absent" ]; then
        return 0
    fi
    if [ "$state" = "not-attached" ]; then
        if [ -d "$mount_point" ] && [ ! -L "$mount_point" ]; then
            if rmdir "$mount_point" 2>/dev/null && [ ! -e "$mount_point" ]; then
                return 0
            fi
            echo "⚠️  Unmounted DMG directory could not be removed (not empty or busy): $mount_point" >&2
            return 1
        fi
        return 1
    fi

    local attempt=1
    local detach_rc=1
    while [ "$attempt" -le 5 ]; do
        if hdiutil detach "$mount_point" -quiet >/dev/null 2>&1; then
            detach_rc=0
            break
        fi
        sleep 0.4
        attempt=$((attempt + 1))
    done
    if [ "$detach_rc" -ne 0 ]; then
        if hdiutil detach -force "$mount_point" -quiet >/dev/null 2>&1; then
            detach_rc=0
        fi
    fi

    local post_state
    post_state=$(_query_dmg_mount_state "$mount_point" "$backing_image")
    if [ "$post_state" = "absent" ]; then
        return 0
    fi
    if [ "$post_state" = "not-attached" ]; then
        if [ -d "$mount_point" ] && [ ! -L "$mount_point" ] && rmdir "$mount_point" 2>/dev/null && [ ! -e "$mount_point" ]; then
            return 0
        fi
        echo "⚠️  DMG detached but mount directory could not be removed cleanly: $mount_point" >&2
        return 1
    fi
    echo "⚠️  Failed to detach DMG mount (state=$post_state): $mount_point (detach manually with: hdiutil detach -force '$mount_point')" >&2
    return 1
}

# Centralized strict classification for `gh release view <tag>` absence checks (B13-03):
# Requires definitive release-not-found stderr with NO contradictory HTTP status (e.g. HTTP 502)
# or transport/auth error, AND verifies repository access via GitHub API before returning 0.
is_definitive_gh_release_not_found() {
    local err_text="$1"
    local verdict
    verdict=$(python3 - "$err_text" <<'PY_TAG_NOT_FOUND'
import re, sys

text = sys.argv[1] or ""
lower = text.lower()

# Must explicitly state release not found.
if "release not found" not in lower:
    print("inconclusive")
    raise SystemExit(0)

# Reject ANY contradictory HTTP status code (only 404 is compatible with release not found).
http_codes = [int(m.group(1)) for m in re.finditer(r'\bHTTP\s+([1-5][0-9]{2})\b', text)]
if any(code != 404 for code in http_codes):
    print("inconclusive")
    raise SystemExit(0)

# Reject transport, proxy, timeout, TLS, rate-limit, or auth error indicators.
contradictory_patterns = (
    r'\b(?:500|502|503|504|429|401|403)\b',
    r'bad gateway',
    r'service unavailable',
    r'gateway timeout',
    r'internal server error',
    r'rate limit',
    r'secondary rate',
    r'bad credentials',
    r'authentication',
    r'could not resolve host',
    r'no such host',
    r'connection refused',
    r'connection reset',
    r'i/o timeout',
    r'timed out',
    r'dial tcp',
    r'\beof\b',
    r'tls:',
)
for pat in contradictory_patterns:
    if re.search(pat, lower):
        print("inconclusive")
        raise SystemExit(0)

print("not-found")
PY_TAG_NOT_FOUND
    )
    if [ "$verdict" != "not-found" ]; then
        return 1
    fi
    if ! verify_github_repo_access >/dev/null 2>&1; then
        return 1
    fi
    return 0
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

RELEASE_CHECKOUT_LOCK_ACQUIRED=false
RELEASE_CHECKOUT_LOCK_FILE=""
RELEASE_OP_LOCK_ACQUIRED=false
RELEASE_OP_LOCK_FILE=""

_acquire_flock_fd() {
    local fd_num="$1"
    local lock_file="$2"
    local timeout="$3"
    if [ -L "$lock_file" ] || [ -d "$lock_file" ]; then
        echo "❌ Refusing unsafe release lock path: $lock_file" >&2
        return 1
    fi
    if [ "$fd_num" = "7" ]; then
        exec 7<>"$lock_file"
    else
        exec 8<>"$lock_file"
    fi
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MScalar::Util=looks_like_number -e '
        my ($fd, $timeout) = @ARGV;
        die "invalid lock timeout: $timeout\n"
            if !defined($timeout) || !looks_like_number($timeout) || $timeout !~ /\A[0-9]+(?:\.[0-9]+)?\z/;
        open(my $fh, "+<&=", $fd) or die "fdopen $fd failed: $!\n";
        my $deadline = clock_gettime(CLOCK_MONOTONIC) + $timeout;
        while (1) {
            exit 0 if flock($fh, LOCK_EX | LOCK_NB);
            exit 11 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
            sleep 0.05;
        }
    ' "$fd_num" "$timeout"; then
        if [ "$fd_num" = "7" ]; then
            { exec 7>&-; } 2>/dev/null || true
        else
            { exec 8>&-; } 2>/dev/null || true
        fi
        echo "❌ Timed out waiting for concurrent release lock: $lock_file" >&2
        return 1
    fi
    return 0
}

# Repo-independent checkout-wide OS flock(2) on FD 7 acquired BEFORE reading .version/git state
# or mutating shared build/artifacts/publication-status.txt so two concurrent release bumps,
# case-variant repo names (B9-10), or preflight failures (B9-11) can never race or overwrite
# another publisher's status.
# Lock order invariant (deadlock-free): ALWAYS acquire checkout lock (FD 7) before version lock (FD 8).
acquire_checkout_release_lock() {
    local _repo="${1:-}"
    local timeout="${FLUX_RELEASE_LOCK_TIMEOUT:-60}"
    local git_common_dir
    git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null || printf '.git')
    mkdir -p "$git_common_dir"
    RELEASE_CHECKOUT_LOCK_FILE="${git_common_dir}/flux-release-checkout.flock"
    _acquire_flock_fd 7 "$RELEASE_CHECKOUT_LOCK_FILE" "$timeout" || return 1
    RELEASE_CHECKOUT_LOCK_ACQUIRED=true
    return 0
}

release_checkout_release_lock() {
    if [ "${RELEASE_CHECKOUT_LOCK_ACQUIRED:-false}" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 7) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 7>&-; } 2>/dev/null || true
        RELEASE_CHECKOUT_LOCK_ACQUIRED=false
    fi
}

# OS-managed exclusive flock(2) on FD 8 coordinating release preparation, publication and deletion
# for the same repository + version so concurrent publish/delete cannot race (P1-01, B9-10).
acquire_release_operation_lock() {
    local repo="$1"
    local version="$2"
    local timeout="${FLUX_RELEASE_LOCK_TIMEOUT:-60}"
    local git_common_dir safe_repo
    git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null || printf '.git')
    # Canonicalize repository identity to lowercase so case variants acquire the exact same lock on
    # case-sensitive filesystems (B9-10).
    safe_repo=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9._-' '_')
    mkdir -p "$git_common_dir"
    RELEASE_OP_LOCK_FILE="${git_common_dir}/flux-release-${safe_repo}-${version}.flock"
    _acquire_flock_fd 8 "$RELEASE_OP_LOCK_FILE" "$timeout" || return 1
    RELEASE_OP_LOCK_ACQUIRED=true
    return 0
}

release_release_operation_lock() {
    if [ "${RELEASE_OP_LOCK_ACQUIRED:-false}" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 8) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 8>&-; } 2>/dev/null || true
        RELEASE_OP_LOCK_ACQUIRED=false
    fi
    release_checkout_release_lock
}
