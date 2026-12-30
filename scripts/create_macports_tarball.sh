#!/bin/bash
# Creates a MacPorts-compatible source tarball for flux-markdown.
#
# What's included vs. the default GitHub source tarball:
#   - web-renderer/dist    (pre-built; MacPorts sandbox has no npm)
#   - FluxMarkdown.xcodeproj (pre-generated; MacPorts has no xcodegen)
#   - Sparkle AND the Sparkle-dependent MarkdownTests target are REMOVED from
#     project.yml + Swift sources (MacPorts manages updates)
#
# Usage: ./scripts/create_macports_tarball.sh [VERSION] [--commit OID]
#   VERSION defaults to the content of .version
#   --commit (or RELEASE_PACKAGE_COMMIT) pins the exact git commit OID to archive instead of re-resolving refs/tags/v$VERSION.

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$SCRIPT_DIR/.."
if [ -f "$SCRIPT_DIR/release-repo-guard.sh" ]; then
    # shellcheck source=scripts/release-repo-guard.sh
    source "$SCRIPT_DIR/release-repo-guard.sh"
else
    RELEASE_CHECKOUT_LOCK_ACQUIRED=false
    RELEASE_CHECKOUT_LOCK_FILE=""
    acquire_checkout_release_lock() {
        local timeout="${FLUX_RELEASE_LOCK_TIMEOUT:-60}"
        local git_common_dir
        git_common_dir=$(git rev-parse --git-common-dir 2>/dev/null || printf '.git')
        mkdir -p "$git_common_dir"
        RELEASE_CHECKOUT_LOCK_FILE="${git_common_dir}/flux-release-checkout.flock"
        if [ -L "$RELEASE_CHECKOUT_LOCK_FILE" ] || [ -d "$RELEASE_CHECKOUT_LOCK_FILE" ]; then
            echo "❌ Refusing unsafe release lock path: $RELEASE_CHECKOUT_LOCK_FILE" >&2
            return 1
        fi
        exec 7<>"$RELEASE_CHECKOUT_LOCK_FILE"
        if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MScalar::Util=looks_like_number -e '
            my ($fd, $t) = @ARGV;
            die "invalid lock timeout: $t\n" if !defined($t) || !looks_like_number($t) || $t !~ /\A[0-9]+(?:\.[0-9]+)?\z/;
            open(my $fh, "+<&=", $fd) or die "fdopen $fd failed: $!\n";
            my $dl = clock_gettime(CLOCK_MONOTONIC) + $t;
            while (1) { exit 0 if flock($fh, LOCK_EX | LOCK_NB); exit 11 if clock_gettime(CLOCK_MONOTONIC) >= $dl; sleep 0.05; }
        ' 7 "$timeout"; then
            { exec 7>&-; } 2>/dev/null || true
            echo "❌ Timed out waiting for concurrent release lock: $RELEASE_CHECKOUT_LOCK_FILE" >&2
            return 1
        fi
        RELEASE_CHECKOUT_LOCK_ACQUIRED=true
    }
    release_checkout_release_lock() {
        if [ "${RELEASE_CHECKOUT_LOCK_ACQUIRED:-false}" = true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 7) && flock($fh, LOCK_UN);' 2>/dev/null || true
            { exec 7>&-; } 2>/dev/null || true
            RELEASE_CHECKOUT_LOCK_ACQUIRED=false
        fi
    }
    require_unredirected_release_checkout() {
        local expected_root="$1"
        local context="${2:-MacPorts tarball export}"
        local var_name
        for var_name in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES; do
            if [ "${!var_name+x}" = "x" ] && [ -n "${!var_name}" ]; then
                echo "❌ Error: Redirected Git environment variable ${var_name} is not supported during ${context}; unset ${var_name} and run from the target checkout." >&2
                return 1
            fi
        done
        unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
        local phys_expected phys_cwd git_top phys_top
        phys_expected=$(cd "$expected_root" && pwd -P) || {
            echo "❌ Error: Could not resolve physical repository root for ${context}: ${expected_root}" >&2
            return 1
        }
        phys_cwd=$(pwd -P)
        if [ "$phys_cwd" != "$phys_expected" ]; then
            echo "❌ Error: ${context} must run from repository root ${phys_expected} (current working directory is ${phys_cwd})." >&2
            return 1
        fi
        git_top=$(git rev-parse --show-toplevel 2>/dev/null) || {
            echo "❌ Error: Could not resolve Git repository top-level during ${context}." >&2
            return 1
        }
        phys_top=$(cd "$git_top" && pwd -P) || {
            echo "❌ Error: Could not resolve physical Git top-level (${git_top}) during ${context}." >&2
            return 1
        }
        if [ "$phys_top" != "$phys_expected" ] || [ "$phys_top" != "$phys_cwd" ]; then
            echo "❌ Error: Git top-level (${phys_top}) disagrees with checkout root (${phys_expected}) during ${context}; refusing cross-checkout operation." >&2
            return 1
        fi
        if [ "${GIT_INDEX_FILE+x}" = "x" ] && [ -n "$GIT_INDEX_FILE" ]; then
            local default_index
            default_index=$(git rev-parse --git-path index 2>/dev/null || true)
            python3 - "$phys_expected" "$GIT_INDEX_FILE" "$default_index" "$context" <<'PY_FALLBACK_IDX' || return 1
import os, sys
root, supplied, default_idx, ctx = sys.argv[1:5]
if not default_idx:
    sys.exit(f"❌ Error: Could not resolve default Git index for {ctx}")
def_abs = os.path.realpath(default_idx if os.path.isabs(default_idx) else os.path.join(root, default_idx))
sup_abs = os.path.realpath(supplied if os.path.isabs(supplied) else os.path.join(root, supplied))
if sup_abs != def_abs:
    sys.exit(f"❌ Error: Non-default GIT_INDEX_FILE ({supplied}) is not supported during {ctx}")
PY_FALLBACK_IDX
            unset GIT_INDEX_FILE
        fi
    }
fi
cd "$PROJECT_ROOT"
# R46 F-02: Enforce unredirected checkout + default Git index guard at the standalone entry boundary
# BEFORE reading .version, acquiring locks, or inspecting git status so cross-checkout GIT_DIR /
# GIT_WORK_TREE redirection can NEVER inspect one clone while replacing another clone's Portfile!
require_unredirected_release_checkout "$PROJECT_ROOT" "MacPorts tarball export"

HOLDING_LOCK="${RELEASE_HOLDING_LOCK:-0}"
ACQUIRED_LOCAL_LOCK=false
STAGING_ROOT=""
cleanup() {
    if [ -n "$STAGING_ROOT" ] && [ -d "$STAGING_ROOT" ]; then
        rm -rf "$STAGING_ROOT"
    fi
    if [ "$ACQUIRED_LOCAL_LOCK" = true ]; then
        release_checkout_release_lock
    fi
}
trap cleanup EXIT

VERSION=""
VERSION_ARG_PROVIDED=0
PINNED_COMMIT="${RELEASE_PACKAGE_COMMIT:-}"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --commit)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "❌ Missing or empty value for --commit" >&2; exit 2; }
            PINNED_COMMIT="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [VERSION] [--commit OID]"
            exit 0
            ;;
        -*)
            echo "❌ Unknown option: $1" >&2
            exit 2
            ;;
        *)
            if [ "$VERSION_ARG_PROVIDED" -ne 0 ]; then
                echo "❌ Unexpected positional argument: $1" >&2
                exit 2
            fi
            [ -n "$1" ] || { echo "❌ VERSION argument must not be empty" >&2; exit 2; }
            VERSION="$1"
            VERSION_ARG_PROVIDED=1
            shift
            ;;
    esac
done
if [ "$VERSION_ARG_PROVIDED" -eq 0 ]; then
    VERSION="$(tr -d '[:space:]' < .version)"
fi
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "❌ Invalid VERSION format '$VERSION' (expected MAJOR.MINOR.BUILD)" >&2
    exit 2
fi
TARBALL_NAME="FluxMarkdown-${VERSION}-macports-source.tar.gz"
OUTPUT_DIR="build/artifacts"

# B23-17, B24-10, B25-13: Reject colliding receipt/intent output paths against macports/Portfile,
# final tarball, each other, AND ALL reserved release evidence files (prep records, manifests,
# publication checkpoints/status, Homebrew receipts) BEFORE staging, and validate any pre-existing
# auxiliary target is a recognized record of that kind!
python3 - "$OUTPUT_DIR/$TARBALL_NAME" "macports/Portfile" "${FLUX_PORTFILE_DIGEST_OUT:-}" "${FLUX_PORTFILE_INTENT_OUT:-}" "$VERSION" "$OUTPUT_DIR" <<'PY_PREFLIGHT_COLLIDE'
import json, os, re, sys
from pathlib import Path

tarball_raw, portfile_raw, digest_raw, intent_raw, ver, out_dir_raw = sys.argv[1:7]
tarball_p = Path(tarball_raw)
portfile_p = Path(portfile_raw)
out_dir = Path(out_dir_raw)
intent_p = Path(intent_raw.strip()) if intent_raw.strip() else (tarball_p.parent / f".portfile-export-intent-v{ver}.json")
digest_p = Path(digest_raw.strip()) if digest_raw.strip() else None

def canon(p: Path) -> str:
    parent_real = os.path.realpath(str(p.parent if str(p.parent) else "."))
    cand = os.path.join(parent_real, p.name)
    return os.path.realpath(cand) if os.path.lexists(cand) else os.path.normpath(cand)

def collides(c1: str, c2: str) -> bool:
    return c1 == c2 or (
        os.path.dirname(c1) == os.path.dirname(c2)
        and os.path.basename(c1).casefold() == os.path.basename(c2).casefold()
    )

named = [
    ("final_tarball", canon(tarball_p), str(tarball_p)),
    ("macports/Portfile", canon(portfile_p), str(portfile_p)),
    ("FLUX_PORTFILE_INTENT_OUT", canon(intent_p), str(intent_p)),
]
if digest_p is not None:
    named.append(("FLUX_PORTFILE_DIGEST_OUT", canon(digest_p), str(digest_p)))

for idx in range(len(named)):
    for jdx in range(idx + 1, len(named)):
        k1, c1, r1 = named[idx]
        k2, c2, r2 = named[jdx]
        if collides(c1, c2):
            sys.exit(
                f"❌ Refusing MacPorts export: {k1} ({r1}) collides with {k2} ({r2}) "
                f"(canonical path: {c1} vs {c2}). Supply distinct output paths."
            )

# B25-13 & B30-06: Reserve prep records, manifests, checkpoints, status files, and the export lock
# file itself against auxiliary outputs!
reserved_paths: list[tuple[str, Path]] = [
    (".macports-export.lock", tarball_p.parent / ".macports-export.lock"),
    (".macports-export.lock", out_dir / ".macports-export.lock"),
    (f"prep-v{ver}.json", out_dir / f"prep-v{ver}.json"),
    (f"prep-intent-v{ver}.json", out_dir / f"prep-intent-v{ver}.json"),
    (f"release-manifest-v{ver}.json", out_dir / f"release-manifest-v{ver}.json"),
    ("release-manifest.json", out_dir / "release-manifest.json"),
    (f"publication-checkpoint-v{ver}.json", out_dir / f"publication-checkpoint-v{ver}.json"),
    (f"publication-status-v{ver}.txt", out_dir / f"publication-status-v{ver}.txt"),
    ("publication-status.txt", out_dir / "publication-status.txt"),
    (f"homebrew-verified-v{ver}.json", out_dir / f"homebrew-verified-v{ver}.json"),
]
if out_dir.is_dir():
    for pattern in ("prep-v*.json", "prep-intent-v*.json", "release-manifest*.json", "publication-checkpoint-v*.json", "publication-status*.txt", "homebrew-verified-*.json"):
        for ep in out_dir.glob(pattern):
            reserved_paths.append((ep.name, ep))

aux_targets: list[tuple[str, Path, str]] = [("FLUX_PORTFILE_INTENT_OUT", intent_p, canon(intent_p))]
if digest_p is not None:
    aux_targets.append(("FLUX_PORTFILE_DIGEST_OUT", digest_p, canon(digest_p)))

for aux_name, aux_p, aux_c in aux_targets:
    for r_label, r_p in reserved_paths:
        if collides(aux_c, canon(r_p)):
            sys.exit(
                f"❌ Refusing MacPorts export: {aux_name} ({aux_p}) collides with reserved release evidence "
                f"{r_label} ({r_p}). Supply a distinct auxiliary path."
            )
    if os.path.islink(aux_p) or os.path.isdir(aux_p):
        sys.exit(f"❌ Refusing MacPorts export: {aux_name} ({aux_p}) is a symlink or directory.")
    if aux_p.is_file():
        raw_existing = aux_p.read_text(encoding="utf-8", errors="replace").strip()
        if aux_name == "FLUX_PORTFILE_DIGEST_OUT":
            if raw_existing and not re.fullmatch(r"[0-9a-f]{64}", raw_existing):
                sys.exit(
                    f"❌ Refusing MacPorts export: pre-existing {aux_name} ({aux_p}) is not a recognized "
                    "64-hex Portfile digest receipt; preserving file untouched."
                )
        else:
            # B27-23, B28-21 & R62 PC-F03: Refuse to overwrite ANY non-empty pre-existing export
            # intent record from another transaction UNLESS it is a verified pending rollback
            # record (`tarball_rollback_pending`, `portfile_rollback_sync_pending`, or an untagged
            # R60 B-F04 unsynced Portfile rollback whose live Portfile already matches the recorded
            # original digest) for this exact version (reconciled cleanly under the export lock!).
            if raw_existing:
                allow_pending_rb = False
                try:
                    existing_obj = json.loads(raw_existing)
                    if isinstance(existing_obj, dict) and existing_obj.get("version") == ver:
                        rb_phase = existing_obj.get("rollback_phase")
                        if rb_phase in ("tarball_rollback_pending", "portfile_rollback_sync_pending"):
                            allow_pending_rb = True
                        elif not rb_phase:
                            import hashlib as _hl
                            _orig_sha = str(existing_obj.get("original_portfile_sha256") or "")
                            _rend_sha = str(existing_obj.get("rendered_portfile_sha256") or "")
                            _disp_pf = str(existing_obj.get("displaced_portfile_path") or "")
                            if (
                                re.fullmatch(r"[0-9a-f]{64}", _orig_sha)
                                and re.fullmatch(r"[0-9a-f]{64}", _rend_sha)
                                and _disp_pf
                                and portfile_p.is_file()
                                and not portfile_p.is_symlink()
                                and _hl.sha256(portfile_p.read_bytes()).hexdigest() == _orig_sha
                                and Path(_disp_pf).is_file()
                                and not Path(_disp_pf).is_symlink()
                                and _hl.sha256(Path(_disp_pf).read_bytes()).hexdigest() == _rend_sha
                            ):
                                allow_pending_rb = True
                except (json.JSONDecodeError, ValueError, TypeError, OSError):
                    allow_pending_rb = False
                if not allow_pending_rb:
                    sys.exit(
                        f"❌ Refusing MacPorts export: outstanding {aux_name} already exists at {aux_p}; "
                        "reconcile or resume that transaction instead of overwriting it."
                    )
PY_PREFLIGHT_COLLIDE

echo "📦 Creating MacPorts source tarball for v${VERSION}..."

# ── 0. Prerequisites ──────────────────────────────────────────────────────────
if ! command -v xcodegen >/dev/null 2>&1; then
    echo "❌ xcodegen is required. Install with: brew install xcodegen" >&2
    exit 1
fi
if ! command -v npm >/dev/null 2>&1; then
    echo "❌ npm is required." >&2
    exit 1
fi

# B18-15: Coordinate standalone MacPorts export with the checkout-wide release lock so an
# independent export cannot race between release preparation and manifest freezing and overwrite
# a newly frozen release archive! Parent callers (scripts/release.sh) pass RELEASE_HOLDING_LOCK=1.
if [ "$HOLDING_LOCK" != "1" ]; then
    acquire_checkout_release_lock ""
    ACQUIRED_LOCAL_LOCK=true
fi

# ── 1. Prepare invocation-unique isolated staging directory from pinned commit OID ──
if [ -n "$PINNED_COMMIT" ]; then
    ARCHIVE_COMMIT=$(git rev-parse --verify "${PINNED_COMMIT}^{commit}")
    echo "📂 Preparing isolated staging directory from pinned commit ${ARCHIVE_COMMIT:0:12} (v${VERSION})..."
else
    ARCHIVE_COMMIT=$(git rev-parse --verify "refs/tags/v${VERSION}^{commit}")
    echo "📂 Preparing isolated staging directory from tag v${VERSION} (${ARCHIVE_COMMIT:0:12})..."
fi
ARCHIVED_VERSION=$(git show "${ARCHIVE_COMMIT}:.version" | tr -d '[:space:]')
if [ "$ARCHIVED_VERSION" != "$VERSION" ]; then
    echo "❌ Pinned commit ${ARCHIVE_COMMIT} .version ($ARCHIVED_VERSION) does not match requested v${VERSION}; aborting." >&2
    exit 1
fi
# Bind source commit provenance against frozen prep record when present BEFORE archiving or modifying Portfile (B11-07).
PREP_RECORD="${OUTPUT_DIR}/prep-v${VERSION}.json"
if [ -f "$PREP_RECORD" ]; then
    python3 - "$PREP_RECORD" "$VERSION" "$ARCHIVE_COMMIT" <<'PY_PREP_BIND'
import json, sys
from pathlib import Path
prep_path, version, archive_commit = sys.argv[1:4]
try:
    prep = json.loads(Path(prep_path).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"❌ Unreadable prep record {prep_path} ({exc}); refusing MacPorts export.")
if prep.get("version") != version or prep.get("commit") != archive_commit:
    sys.exit(
        f"❌ Source commit {archive_commit} does not match frozen prep record {prep_path} "
        f"(version={prep.get('version')!r}, commit={prep.get('commit')!r}); refusing MacPorts export."
    )
PY_PREP_BIND
fi
STAGING_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/flux-macports-staging.XXXXXX")
STAGING_DIR="$STAGING_ROOT/FluxMarkdown-${VERSION}"
mkdir -p "$STAGING_DIR"

# Extract ONLY the exact pinned commit OID so a concurrently moved tag or working-tree edit can NEVER leak in (B11-07).
git archive "$ARCHIVE_COMMIT" | tar -x -C "$STAGING_DIR"

# ── 2. Build web-renderer inside isolated tag staging using its lockfile ─────
echo "🔨 Building web-renderer inside isolated tag staging..."
(
    cd "$STAGING_DIR/web-renderer"
    npm ci --no-audit --no-fund --loglevel=warn
    npm run build
    # R59 B-F01: Freeze validated upstream MathJax dynamic glyph inventory before removing
    # node_modules so offline MacPorts Xcode builds run MarkdownPreview's asset-closure.py
    # post-build verification without requiring node_modules. Require the freeze + offline
    # self-check whenever the archived commit ships scripts/issue64/asset-closure.py or its
    # project.yml invokes asset-closure.py.
    if [ -f "$STAGING_DIR/scripts/issue64/asset-closure.py" ] || { [ -f "$STAGING_DIR/project.yml" ] && grep -q 'asset-closure\.py' "$STAGING_DIR/project.yml"; }; then
        if [ ! -f "$STAGING_DIR/scripts/issue64/asset-closure.py" ]; then
            echo "❌ Archived project.yml references asset-closure.py, but scripts/issue64/asset-closure.py is missing from commit ${ARCHIVE_COMMIT}." >&2
            exit 1
        fi
        PYTHONDONTWRITEBYTECODE=1 python3 -B "$STAGING_DIR/scripts/issue64/asset-closure.py" \
            --renderer-dir "$STAGING_DIR/web-renderer" \
            --write-glyph-inventory "$STAGING_DIR/web-renderer/.mathjax-dynamic-glyphs.json" \
            "$STAGING_DIR/web-renderer/dist" >/dev/null
        rm -rf node_modules
        # Self-verify offline asset-closure right after stripping node_modules.
        PYTHONDONTWRITEBYTECODE=1 python3 -B "$STAGING_DIR/scripts/issue64/asset-closure.py" \
            --renderer-dir "$STAGING_DIR/web-renderer" \
            "$STAGING_DIR/web-renderer/dist" >/dev/null
    else
        rm -rf node_modules
    fi
)

# ── 3. Strip Sparkle AND Sparkle-dependent MarkdownTests target from project.yml ──
echo "🔧 Removing Sparkle and Sparkle-dependent test target from project.yml..."
python3 - "$STAGING_DIR/project.yml" <<'PYEOF'
import re
import sys


def remove_yaml_block(text: str, key: str) -> str:
    """Remove a YAML mapping block keyed by `key:` and all strictly more-indented following lines."""
    lines = text.splitlines(keepends=True)
    result = []
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.lstrip(' ')
        if stripped.startswith(f"{key}:") and (stripped == f"{key}:\n" or stripped == f"{key}:" or stripped.startswith(f"{key}: ")):
            base_indent = len(line) - len(stripped)
            i += 1
            while i < len(lines):
                nxt = lines[i]
                if not nxt.strip():
                    i += 1
                    continue
                nxt_indent = len(nxt) - len(nxt.lstrip(' '))
                if nxt_indent > base_indent:
                    i += 1
                    continue
                break
            continue
        result.append(line)
        i += 1
    return "".join(result)


path = sys.argv[1]
with open(path, 'r', encoding='utf-8') as f:
    content = f.read()

# 1. Remove the Sparkle package declaration block
content = remove_yaml_block(content, "packages")

# 2. Remove Sparkle product dependency lines under remaining targets
content = re.sub(
    r'[ \t]*- package: Sparkle\s*\n[ \t]*product: Sparkle\s*\n',
    '',
    content
)

# 3. Remove the Sparkle-dependent MarkdownTests target and scheme test action
content = remove_yaml_block(content, "MarkdownTests")
content = remove_yaml_block(content, "test")

# 4. Drop any empty `dependencies:` header left behind
lines = content.splitlines(keepends=True)
kept = []
for index, line in enumerate(lines):
    if line.strip() == "dependencies:":
        indent = len(line) - len(line.lstrip())
        following = next(
            (candidate for candidate in lines[index + 1:] if candidate.strip() and not candidate.lstrip().startswith("#")),
            None
        )
        if following is None or len(following) - len(following.lstrip()) <= indent:
            continue
    kept.append(line)
content = "".join(kept)

with open(path, 'w', encoding='utf-8') as f:
    f.write(content)

print("  ✅ Sparkle and MarkdownTests removed from project.yml")
PYEOF

# ── 4. Generate .xcodeproj (without Sparkle or Sparkle-dependent tests) ──────
echo "🗂  Generating FluxMarkdown.xcodeproj..."
FULL_V="$VERSION"
BUILD=$(echo "$FULL_V" | cut -d'.' -f3)

(
    cd "$STAGING_DIR"
    MARKETING_VERSION="$FULL_V" CURRENT_PROJECT_VERSION="$BUILD" \
        xcodegen generate --quiet
)
echo "  ✅ .xcodeproj generated"

# ── 5. Strip Sparkle from Swift sources ──────────────────────────────────────
echo "🩹 Removing Sparkle from Swift sources..."
python3 - "$STAGING_DIR" <<'PYEOF'
import sys, re
from pathlib import Path

staging = Path(sys.argv[1])

# --- UpdateDelegate.swift: replace entire file with a stub ---
ud = staging / "Sources/Markdown/UpdateDelegate.swift"
ud.write_text("import Cocoa\n\n// Sparkle auto-updater disabled for MacPorts builds.\n", encoding="utf-8")
print("  ✅ UpdateDelegate.swift stubbed")
controller = staging / "Sources/Markdown/AppUpdaterController.swift"
if controller.exists():
    controller.write_text("// Sparkle auto-updater disabled for MacPorts builds.\n", encoding="utf-8")

# --- MarkdownApp.swift: remove Sparkle import + updaterController + CheckForUpdatesView ---
ma = staging / "Sources/Markdown/MarkdownApp.swift"
content = ma.read_text(encoding="utf-8")

content = content.replace("import Sparkle\n", "")

content = re.sub(
    r'[ \t]*let updaterController = (?:SPUStandardUpdaterController|AppUpdaterController)\([^)]*\)\s*\n',
    '',
    content,
    flags=re.DOTALL
)

# Strip lazy updaterController & testing hook added for H7-21.
content = re.sub(
    r'[ \t]*///[^\n]*updater[^\n]*\n[ \t]*static var updaterFactoryForTesting:[^\n]*\n[ \t]*private var _updaterController:[^\n]*\n\n[ \t]*///[^\n]*\n[ \t]*var updaterController: AppUpdaterController\? \{.*?\n    \}\n',
    '',
    content,
    flags=re.DOTALL
)
content = re.sub(r'[ \t]*_ = updaterController\n', '', content)
content = re.sub(r'[ \t]*os_log\("Sparkle updater controller initialized"[^\n]*\n', '', content)

content = re.sub(
    r'[ \t]*CommandGroup\(after: \.appInfo\) \{\s*\n(?:[ \t]*if let updater = appDelegate\.updaterController \{\s*\n)?[ \t]*CheckForUpdatesView\(updaterController: (?:appDelegate\.updaterController|updater)\)\s*\n(?:[ \t]*\}\s*\n)?[ \t]*\}\s*\n',
    '',
    content
)

content = re.sub(
    r'\nstruct CheckForUpdatesView: View \{.*',
    '\n',
    content,
    flags=re.DOTALL
)

ma.write_text(content, encoding="utf-8")
print("  ✅ MarkdownApp.swift cleaned")
PYEOF

# ── 6. Create tarball in invocation-private temp dir, then publish atomically under flock ──
echo "🗜  Creating tarball..."
mkdir -p "$OUTPUT_DIR"
STAGED_TARBALL="$STAGING_ROOT/$TARBALL_NAME"
tar -czf "$STAGED_TARBALL" \
    -C "$STAGING_ROOT" \
    "FluxMarkdown-${VERSION}"

PORTFILE="$PROJECT_ROOT/macports/Portfile"
TARBALL_PATH="$OUTPUT_DIR/$TARBALL_NAME"

python3 - "$STAGED_TARBALL" "$TARBALL_PATH" "$VERSION" "$PORTFILE" "$ARCHIVE_COMMIT" <<'PYEOF'
from __future__ import annotations

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

staged_tarball = Path(sys.argv[1])
final_tarball = Path(sys.argv[2])
version = sys.argv[3]
portfile = Path(sys.argv[4])
archive_commit = sys.argv[5]

final_tarball.parent.mkdir(parents=True, exist_ok=True)
lock_path = final_tarball.parent / ".macports-export.lock"


def compute_rmd160(payload: bytes) -> str:
    proc = subprocess.run(["openssl", "dgst", "-rmd160"], input=payload, capture_output=True)
    if proc.returncode == 0:
        out = proc.stdout.decode("utf-8", "replace").strip().split()
        if out and re.fullmatch(r"[0-9a-f]{40}", out[-1]):
            return out[-1]
    err_text = proc.stderr.decode("utf-8", "replace").strip()
    err_lower = err_text.lower()
    if any(tok in err_lower for tok in ("unsupported", "unknown option", "invalid digest", "legacy")):
        for cmd in (
            ["openssl", "dgst", "-provider", "legacy", "-provider", "default", "-rmd160"],
            ["/usr/bin/openssl", "dgst", "-rmd160"],
        ):
            try:
                fb = subprocess.run(cmd, input=payload, capture_output=True)
            except OSError:
                continue
            if fb.returncode == 0:
                out = fb.stdout.decode("utf-8", "replace").strip().split()
                if out and re.fullmatch(r"[0-9a-f]{40}", out[-1]):
                    return out[-1]
            err_text = fb.stderr.decode("utf-8", "replace").strip() or err_text
    sys.exit(f"❌ Failed to calculate rmd160 digest: {err_text or f'rc={proc.returncode}'}")


# B30-06 & B32-15: Open the export lock file WITHOUT truncating (O_CREAT|O_RDWR|O_NOFOLLOW),
# verify regular file type before & after flock, and bound BOTH lock contention AND path-replacement
# identity retries under ONE shared monotonic deadline (`FLUX_RELEASE_LOCK_TIMEOUT`)!
def _acquire_export_lock(path_obj: Path) -> int:
    import errno as _errno_mp, math as _math_mp, time as _time_mp
    raw_to = os.environ.get("FLUX_RELEASE_LOCK_TIMEOUT", "60").strip()
    try:
        timeout = float(raw_to)
    except ValueError:
        sys.exit(f"❌ Invalid FLUX_RELEASE_LOCK_TIMEOUT: {raw_to!r}")
    if not _math_mp.isfinite(timeout) or timeout < 0 or timeout > 86400:
        sys.exit(f"❌ FLUX_RELEASE_LOCK_TIMEOUT must be finite in [0, 86400], got {raw_to!r}")
    deadline = _time_mp.monotonic() + timeout
    first_probe = True
    while True:
        if not first_probe and _time_mp.monotonic() >= deadline:
            sys.exit(f"❌ Timed out after {timeout}s waiting for MacPorts export lock {path_obj}")
        first_probe = False
        if os.path.islink(path_obj) or os.path.isdir(path_obj):
            sys.exit(f"❌ Refusing unsafe MacPorts export lock path (symlink or directory): {path_obj}")
        open_flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
        lfd = os.open(str(path_obj), open_flags, 0o600)
        try:
            fst = os.fstat(lfd)
            if not stat.S_ISREG(fst.st_mode):
                raise OSError(f"MacPorts export lock {path_obj} is not a regular file")
            try:
                fcntl.flock(lfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as lock_err:
                if lock_err.errno in (_errno_mp.EWOULDBLOCK, _errno_mp.EAGAIN):
                    os.close(lfd)
                    rem = deadline - _time_mp.monotonic()
                    if rem <= 0:
                        sys.exit(f"❌ Timed out after {timeout}s waiting for MacPorts export lock {path_obj}")
                    _time_mp.sleep(min(0.05, rem))
                    continue
                raise
            if timeout > 0 and _time_mp.monotonic() > deadline:
                fcntl.flock(lfd, fcntl.LOCK_UN)
                os.close(lfd)
                sys.exit(f"❌ Timed out after {timeout}s waiting for MacPorts export lock {path_obj}")
            try:
                pst = os.lstat(path_obj)
            except FileNotFoundError:
                fcntl.flock(lfd, fcntl.LOCK_UN)
                os.close(lfd)
                rem = deadline - _time_mp.monotonic()
                if rem <= 0:
                    sys.exit(f"❌ Timed out after {timeout}s stabilizing MacPorts export lock {path_obj}")
                _time_mp.sleep(min(0.02, rem))
                continue
            if not stat.S_ISREG(pst.st_mode) or (pst.st_dev, pst.st_ino) != (fst.st_dev, fst.st_ino):
                fcntl.flock(lfd, fcntl.LOCK_UN)
                os.close(lfd)
                rem = deadline - _time_mp.monotonic()
                if rem <= 0:
                    sys.exit(f"❌ Timed out after {timeout}s stabilizing MacPorts export lock {path_obj}")
                _time_mp.sleep(min(0.02, rem))
                continue
            return lfd
        except BaseException:
            try:
                os.close(lfd)
            except OSError:
                pass
            raise


_export_lock_fd = _acquire_export_lock(lock_path)
with os.fdopen(_export_lock_fd, "r+b", buffering=0) as lock_file:
    try:
        # Compute ALL digests on the exact staged tarball bytes BEFORE touching final tarball or Portfile (P2-11).
        data = staged_tarball.read_bytes()
        sha256 = hashlib.sha256(data).hexdigest()
        size = len(data)
        rmd160 = compute_rmd160(data)

        # B9-09 & B15-17: Respect any frozen release manifest for this version; treat versioned
        # `release-manifest-v<version>.json` strictly by filename (rejecting conflicting version,
        # missing tarball key, or non-64-hex sha256) and validate matching `release-manifest.json` too!
        versioned_mf_path = final_tarball.parent / f"release-manifest-v{version}.json"
        latest_mf_path = final_tarball.parent / "release-manifest.json"
        tarball_rel_key = f"build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz"

        def stage_rebuilt_copy() -> str:
            alt_fd, alt_path = tempfile.mkstemp(
                prefix=f".FluxMarkdown-{version}-rebuilt-mismatch-",
                suffix=".tar.gz",
                dir=str(final_tarball.parent),
            )
            os.close(alt_fd)
            shutil.copyfile(staged_tarball, alt_path)
            return alt_path

        def _no_dup_pairs(pairs: list[tuple[str, object]]) -> dict[str, object]:
            out: dict[str, object] = {}
            for k, v in pairs:
                if k in out:
                    raise ValueError(f"duplicate JSON key {k!r}")
                out[k] = v
            return out

        def validate_all_frozen_manifests(stage_label: str) -> None:
            # B9-09, B15-17, B18-15, B19-24, B34-08: Validate EVERY applicable frozen manifest (both
            # versioned `release-manifest-v<version>.json` AND shared `release-manifest.json`),
            # rejecting duplicate JSON keys, unclassifiable/non-canonical latest manifest versions,
            # or cross-version tarball bindings BEFORE skipping any manifest as unrelated!
            matched: list[tuple[Path, str]] = []
            for mf_path, is_versioned_file in ((versioned_mf_path, True), (latest_mf_path, False)):
                if not mf_path.is_file():
                    continue
                try:
                    mf = json.loads(mf_path.read_text(encoding="utf-8"), object_pairs_hook=_no_dup_pairs)
                    if not isinstance(mf, dict):
                        raise ValueError("manifest root is not a JSON object")
                except Exception as exc:
                    alt_path = stage_rebuilt_copy()
                    sys.exit(
                        f"❌ Frozen manifest {mf_path} is unreadable ({stage_label}: {exc}); refusing to overwrite {final_tarball}. "
                        f"Rebuilt copy staged separately at {alt_path}."
                    )
                mf_ver = mf.get("version")
                if is_versioned_file:
                    if mf_ver != version:
                        alt_path = stage_rebuilt_copy()
                        sys.exit(
                            f"❌ Versioned release manifest {mf_path} declares conflicting version {mf_ver!r} (expected {version!r}); "
                            f"refusing to overwrite {final_tarball}. Rebuilt copy staged separately at {alt_path}."
                        )
                else:
                    if not isinstance(mf_ver, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", mf_ver):
                        alt_path = stage_rebuilt_copy()
                        sys.exit(
                            f"❌ Latest release manifest {mf_path} declares unclassifiable version {mf_ver!r} ({stage_label}); "
                            f"refusing to overwrite {final_tarball}. Rebuilt copy staged separately at {alt_path}."
                        )
                    if mf_ver != version:
                        sha_map_other = mf.get("sha256")
                        if isinstance(sha_map_other, dict) and tarball_rel_key in sha_map_other:
                            alt_path = stage_rebuilt_copy()
                            sys.exit(
                                f"❌ Latest release manifest {mf_path} declares version {mf_ver!r} but binds target tarball {tarball_rel_key}; "
                                f"refusing to overwrite {final_tarball}. Rebuilt copy staged separately at {alt_path}."
                            )
                        continue
                sha_map = mf.get("sha256")
                frozen_sha = sha_map.get(tarball_rel_key) if isinstance(sha_map, dict) else None
                if not isinstance(frozen_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", frozen_sha):
                    alt_path = stage_rebuilt_copy()
                    sys.exit(
                        f"❌ Frozen release manifest {mf_path} is missing a valid 64-hex sha256 for {tarball_rel_key} "
                        f"(got {frozen_sha!r}); refusing to overwrite {final_tarball}. Rebuilt copy staged separately at {alt_path}."
                    )
                if sha256 == frozen_sha and final_tarball.is_file() and hashlib.sha256(final_tarball.read_bytes()).hexdigest() == frozen_sha:
                    matched.append((mf_path, frozen_sha))
                    continue
                alt_path = stage_rebuilt_copy()
                sys.exit(
                    f"❌ Refusing to overwrite frozen MacPorts tarball for v{version}: "
                    f"manifest {mf_path} binds sha256={frozen_sha}, rebuilt sha256={sha256}. "
                    f"Existing tarball and macports/Portfile left untouched; rebuilt copy saved at {alt_path}."
                )
            if matched:
                names = ", ".join(str(p) for p, _ in matched)
                print(f"✅ Rebuilt tarball matches frozen manifest(s) {names} (sha256={sha256}); existing tarball and Portfile preserved unchanged.")
                raise SystemExit(0)

        validate_all_frozen_manifests("preflight")

        # Re-verify prep record commit binding under the export lock before modifying Portfile (B11-07).
        prep_path = final_tarball.parent / f"prep-v{version}.json"
        if prep_path.is_file():
            try:
                prep_data = json.loads(prep_path.read_text(encoding="utf-8"))
            except Exception as exc:
                sys.exit(f"❌ Frozen prep record {prep_path} is unreadable ({exc}); refusing to update {portfile}")
            if prep_data.get("version") != version or prep_data.get("commit") != archive_commit:
                sys.exit(
                    f"❌ Archived commit {archive_commit} differs from frozen prep record {prep_path} "
                    f"({prep_data.get('commit')!r}); refusing to update {portfile}"
                )

        # B14-02: Render strictly from the pinned tag/commit Portfile blob (`git show ARCHIVE_COMMIT:macports/Portfile`),
        # refuse to overwrite a dirty index or working-copy macports/Portfile (preserving user edits!),
        # and verify the live file was not concurrently edited right before atomic placement.
        if not portfile.is_file():
            sys.exit(f"❌ Missing required macports/Portfile at {portfile}; aborting before replacing tarball")

        def git_portfile_status() -> str:
            proc = subprocess.run(
                ["git", "status", "--porcelain=v1", "--", "macports/Portfile"],
                capture_output=True,
                text=True,
                cwd=str(portfile.parent.parent),
            )
            if proc.returncode != 0:
                sys.exit(f"❌ Failed to inspect git status for macports/Portfile: {proc.stderr.strip()}")
            return proc.stdout.strip()

        dirty_before = git_portfile_status()
        if dirty_before:
            sys.exit(
                f"❌ Refusing to overwrite locally modified or staged macports/Portfile ({dirty_before}); "
                "your edits were left untouched."
            )

        pre_write_stat = os.lstat(portfile)
        pre_write_worktree_bytes = portfile.read_bytes()
        orig_pf_mode = stat.S_IMODE(pre_write_stat.st_mode)
        # R46 F-02: Independently compare this checkout's working macports/Portfile bytes AND mode
        # against its own Git index entry BEFORE rendering/swapping so a local edit can never be lost!
        idx_blob_proc = subprocess.run(
            ["git", "show", ":macports/Portfile"],
            capture_output=True,
            cwd=str(portfile.parent.parent),
        )
        idx_ls_proc = subprocess.run(
            ["git", "ls-files", "-s", "--", "macports/Portfile"],
            capture_output=True,
            text=True,
            cwd=str(portfile.parent.parent),
        )
        if idx_blob_proc.returncode != 0 or idx_ls_proc.returncode != 0 or not idx_ls_proc.stdout.strip():
            sys.exit("❌ Failed to verify macports/Portfile against this checkout's Git index; refusing to overwrite.")
        if pre_write_worktree_bytes != idx_blob_proc.stdout:
            sys.exit(
                "❌ Refusing to overwrite macports/Portfile: working copy bytes differ from this checkout's Git index; "
                "your local edits were left untouched."
            )
        idx_mode_str = idx_ls_proc.stdout.strip().splitlines()[0].split()[0]
        expected_exec = (idx_mode_str == "100755")
        actual_exec = bool(orig_pf_mode & 0o111)
        if idx_mode_str not in ("100644", "100755") or expected_exec != actual_exec:
            sys.exit(
                f"❌ Refusing to overwrite macports/Portfile: working copy mode ({oct(orig_pf_mode)}) "
                f"differs from Git index mode ({idx_mode_str}); your local edits were left untouched."
            )
        tag_pf_proc = subprocess.run(
            ["git", "show", f"{archive_commit}:macports/Portfile"],
            capture_output=True,
            cwd=str(portfile.parent.parent),
        )
        if tag_pf_proc.returncode != 0:
            sys.exit(
                f"❌ Failed to read macports/Portfile from pinned commit {archive_commit[:12]}: "
                f"{tag_pf_proc.stderr.decode('utf-8', 'replace').strip()}"
            )
        tag_pf_text = tag_pf_proc.stdout.decode("utf-8")

        def strip_tcl_comments(raw: str) -> str:
            cleaned_lines = []
            for ln in raw.splitlines():
                if re.match(r"^\s*#", ln):
                    continue
                cleaned_lines.append(re.sub(r";\s*#.*$", ";", ln))
            return "\n".join(cleaned_lines)

        def sub_non_comment_lines(raw: str, pattern: str, repl: str) -> tuple[str, int]:
            total = 0
            out_lines = []
            for ln in raw.splitlines(keepends=True):
                if re.match(r"^[ \t]*#", ln):
                    out_lines.append(ln)
                    continue
                m_inline = re.search(r";[ \t]*#.*$", ln)
                if m_inline:
                    code_part = ln[:m_inline.start()]
                    comment_part = ln[m_inline.start():]
                else:
                    code_part = ln
                    comment_part = ""
                updated_code, count = re.subn(pattern, repl, code_part)
                total += count
                out_lines.append(updated_code + comment_part)
            return "".join(out_lines), total

        text = tag_pf_text
        checks = [
            ("github.setup", r"^([ \t]*github\.setup[ \t]+xykong[ \t]+flux-markdown[ \t]+)\S+([ \t]+v\b)", rf"\g<1>{version}\g<2>"),
            ("rmd160", r"(\brmd160[ \t]+)[0-9a-f]+", rf"\g<1>{rmd160}"),
            ("sha256", r"(\bsha256[ \t]+)[0-9a-f]+", rf"\g<1>{sha256}"),
            ("size", r"(\bsize[ \t]+)[0-9]+", rf"\g<1>{size}"),
        ]
        for field_name, pattern, repl in checks:
            text, count = sub_non_comment_lines(text, pattern, repl)
            if count != 1:
                sys.exit(f"❌ macports/Portfile expected exactly 1 non-comment replacement for {field_name} (got {count}); aborting before replacing tarball")

        active_text = strip_tcl_comments(text)
        ver_matches = re.findall(r"^\s*github\.setup\s+xykong\s+flux-markdown\s+(\S+)\s+v\b", active_text, re.M)
        rmd_matches = re.findall(r"\brmd160\s+([0-9a-f]+)\b", active_text)
        sha_matches = re.findall(r"\bsha256\s+([0-9a-f]+)\b", active_text)
        size_matches = re.findall(r"\bsize\s+(\d+)\b", active_text)
        if ver_matches != [version] or rmd_matches != [rmd160] or sha_matches != [sha256] or [int(s) for s in size_matches] != [size]:
            sys.exit("❌ Rendered macports/Portfile failed comment-stripped post-substitution verification")

        # B28-21 & B29-02: Define rename primitives and reconcile any durable
        # `tarball_rollback_pending` intent BEFORE staging ptmp or snapshotting destination
        # tarball identity/bytes so a restored archive becomes the true baseline of the next swap!
        import ctypes
        _libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        _libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        _libc.renameatx_np.restype = ctypes.c_int

        def _rename_swap(a: str, b: str) -> bool:
            return _libc.renameatx_np(-2, os.fsencode(a), -2, os.fsencode(b), 0x00000002) == 0

        def _rename_excl(src: str, dst: str) -> bool:
            return _libc.renameatx_np(-2, os.fsencode(src), -2, os.fsencode(dst), 0x00000004) == 0

        def _fsync_dir(dir_path: Path) -> None:
            dfd = os.open(str(dir_path), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)

        _pre_intent_raw = os.environ.get("FLUX_PORTFILE_INTENT_OUT", "").strip()
        _pre_intent_path = (
            Path(_pre_intent_raw)
            if _pre_intent_raw
            else (final_tarball.parent / f".portfile-export-intent-v{version}.json")
        )
        if _pre_intent_path.is_file() and not _pre_intent_path.is_symlink():
            try:
                _pre_intent_obj = json.loads(_pre_intent_path.read_text(encoding="utf-8"))
            except (json.JSONDecodeError, ValueError, TypeError):
                _pre_intent_obj = None
            if (
                isinstance(_pre_intent_obj, dict)
                and _pre_intent_obj.get("version") == version
                and _pre_intent_obj.get("rollback_phase") == "tarball_rollback_pending"
            ):
                _orig_pf_sha_rb = str(_pre_intent_obj.get("original_portfile_sha256") or "")
                _cur_pf_sha_rb = hashlib.sha256(portfile.read_bytes()).hexdigest() if portfile.is_file() else ""
                if not re.fullmatch(r"[0-9a-f]{64}", _orig_pf_sha_rb) or _cur_pf_sha_rb != _orig_pf_sha_rb:
                    sys.exit(
                        f"❌ Pending tarball rollback intent {_pre_intent_path} does not match live macports/Portfile; "
                        "preserving archive and intent untouched."
                    )
                _rb_had_existing = (_pre_intent_obj.get("had_existing_tar") is True)
                _rb_bak_raw = str(_pre_intent_obj.get("tarball_backup_path") or "")
                _rb_orig_tar_sha = str(_pre_intent_obj.get("original_tarball_sha256") or "")
                _rb_staged_sha = str(_pre_intent_obj.get("staged_tarball_sha256") or "")
                _rb_placed_id = str(_pre_intent_obj.get("placed_tarball_dev_ino") or "")
                _rb_staged_path = str(_pre_intent_obj.get("staged_tarball_path") or "")
                if _rb_had_existing:
                    _live_tar_sha = hashlib.sha256(final_tarball.read_bytes()).hexdigest() if (final_tarball.is_file() and not final_tarball.is_symlink()) else ""
                    if _live_tar_sha != _rb_orig_tar_sha:
                        _bak_p = Path(_rb_bak_raw) if _rb_bak_raw else None
                        if _bak_p is None or not _bak_p.is_file() or _bak_p.is_symlink() or hashlib.sha256(_bak_p.read_bytes()).hexdigest() != _rb_orig_tar_sha:
                            sys.exit(f"❌ Missing or mismatched backup archive {_rb_bak_raw!r} for pending tarball rollback; preserving {_pre_intent_path}.")
                        _cur_live_st = os.lstat(final_tarball) if os.path.lexists(final_tarball) else None
                        if _cur_live_st is None:
                            if not _rename_excl(str(_bak_p), str(final_tarball)):
                                sys.exit(f"❌ Could not restore backup archive into {final_tarball}; preserving {_pre_intent_path}.")
                            _fsync_dir(final_tarball.parent)
                        else:
                            if (
                                os.path.islink(final_tarball)
                                or not final_tarball.is_file()
                                or (_rb_placed_id and f"{_cur_live_st.st_dev}:{_cur_live_st.st_ino}" != _rb_placed_id)
                                or (_rb_staged_sha and _live_tar_sha != _rb_staged_sha)
                            ):
                                sys.exit(f"❌ Live tarball {final_tarball} changed during pending tarball rollback; preserving occupant and {_pre_intent_path}.")
                            if os.environ.get("FLUX_TEST_MACPORTS_FAIL_TARBALL_ROLLBACK") == "1" or not _rename_swap(str(_bak_p), str(final_tarball)):
                                sys.exit(f"❌ Failed to restore backup archive into {final_tarball}; preserving {_bak_p} and {_pre_intent_path}.")
                            _fsync_dir(final_tarball.parent)
                            try:
                                if hashlib.sha256(_bak_p.read_bytes()).hexdigest() == _rb_staged_sha:
                                    _bak_p.unlink(missing_ok=True)
                            except OSError:
                                pass
                    else:
                        if _rb_bak_raw and Path(_rb_bak_raw).is_file() and not Path(_rb_bak_raw).is_symlink():
                            try:
                                if hashlib.sha256(Path(_rb_bak_raw).read_bytes()).hexdigest() == _rb_orig_tar_sha:
                                    Path(_rb_bak_raw).unlink(missing_ok=True)
                            except OSError:
                                pass
                else:
                    # B31-04: Mirror release.sh strictly — when `had_existing_tar=False`, permit
                    # ONLY confirmed absence OR the exact recorded placed candidate `(dev:ino, sha256)`;
                    # fail closed and preserve occupant + intent on ANY divergent file, type, or missing metadata!
                    if os.path.lexists(final_tarball):
                        if os.path.islink(final_tarball) or not final_tarball.is_file():
                            sys.exit(
                                f"❌ Live tarball {final_tarball} is a symlink or non-regular file during pending "
                                f"tarball rollback; preserving occupant and {_pre_intent_path}."
                            )
                        _cur_live_st = os.lstat(final_tarball)
                        _live_tar_sha = hashlib.sha256(final_tarball.read_bytes()).hexdigest()
                        if (
                            not _rb_placed_id
                            or not re.fullmatch(r"[0-9a-f]{64}", _rb_staged_sha)
                            or f"{_cur_live_st.st_dev}:{_cur_live_st.st_ino}" != _rb_placed_id
                            or _live_tar_sha != _rb_staged_sha
                        ):
                            sys.exit(
                                f"❌ Live tarball {final_tarball} diverged from pending rollback intent "
                                f"(live={_cur_live_st.st_dev}:{_cur_live_st.st_ino}/{_live_tar_sha[:12]} "
                                f"expected={_rb_placed_id}/{_rb_staged_sha[:12]}); "
                                f"preserving occupant and {_pre_intent_path} untouched."
                            )
                        if os.environ.get("FLUX_TEST_MACPORTS_FAIL_TARBALL_ROLLBACK") == "1":
                            sys.exit(f"❌ Injected tarball rollback failure; preserving {_pre_intent_path}.")
                        final_tarball.unlink()
                        _fsync_dir(final_tarball.parent)
                if _rb_staged_path and Path(_rb_staged_path).is_file() and not Path(_rb_staged_path).is_symlink():
                    try:
                        if hashlib.sha256(Path(_rb_staged_path).read_bytes()).hexdigest() == _rb_staged_sha:
                            Path(_rb_staged_path).unlink(missing_ok=True)
                    except OSError:
                        pass
                _pre_intent_path.unlink(missing_ok=True)
                _fsync_dir(_pre_intent_path.parent)
                sys.stderr.write(f"ℹ️  Completed pending MacPorts archive rollback from {_pre_intent_path}.\n")
                if os.environ.get("FLUX_TEST_MACPORTS_RECONCILE_ONLY") == "1":
                    raise SystemExit(0)
            elif (
                isinstance(_pre_intent_obj, dict)
                and _pre_intent_obj.get("version") == version
                and _pre_intent_obj.get("rollback_phase") in (None, "", "portfile_rollback_sync_pending")
            ):
                # R60 B-F04: Reconcile a retained pre-tarball-replace export intent left after an
                # unsynced Portfile reverse swap (when the original Portfile is visible and the
                # destination archive still reflects its pre-swap state): sync `portfile.parent`
                # durably FIRST, then clean verified displaced/staged artifacts and retire intent!
                _orig_pf_sha_u = str(_pre_intent_obj.get("original_portfile_sha256") or "")
                _rend_pf_sha_u = str(_pre_intent_obj.get("rendered_portfile_sha256") or "")
                _cur_pf_sha_u = hashlib.sha256(portfile.read_bytes()).hexdigest() if (portfile.is_file() and not portfile.is_symlink()) else ""
                _u_had_existing = (_pre_intent_obj.get("had_existing_tar") is True)
                _u_orig_tar_sha = str(_pre_intent_obj.get("original_tarball_sha256") or "")
                _u_staged_sha = str(_pre_intent_obj.get("staged_tarball_sha256") or "")
                _u_disp_pf = str(_pre_intent_obj.get("displaced_portfile_path") or "")
                _u_staged_tar = str(_pre_intent_obj.get("staged_tarball_path") or "")
                _u_bak_tar = str(_pre_intent_obj.get("tarball_backup_path") or "")
                _tar_matches_pre = (
                    (
                        _u_had_existing
                        and final_tarball.is_file()
                        and not final_tarball.is_symlink()
                        and re.fullmatch(r"[0-9a-f]{64}", _u_orig_tar_sha) is not None
                        and hashlib.sha256(final_tarball.read_bytes()).hexdigest() == _u_orig_tar_sha
                    )
                    or (
                        not _u_had_existing
                        and not os.path.lexists(final_tarball)
                    )
                )
                _disp_pf_ok = (
                    bool(_u_disp_pf)
                    and Path(_u_disp_pf).is_file()
                    and not Path(_u_disp_pf).is_symlink()
                    and re.fullmatch(r"[0-9a-f]{64}", _rend_pf_sha_u) is not None
                    and hashlib.sha256(Path(_u_disp_pf).read_bytes()).hexdigest() == _rend_pf_sha_u
                )
                if (
                    re.fullmatch(r"[0-9a-f]{64}", _orig_pf_sha_u)
                    and _cur_pf_sha_u == _orig_pf_sha_u
                    and _tar_matches_pre
                    and _disp_pf_ok
                ):
                    try:
                        _fsync_dir(portfile.parent)
                    except OSError as _sync_rec_err:
                        sys.exit(
                            f"❌ Cannot retire retained MacPorts export intent {_pre_intent_path}: "
                            f"Portfile parent directory sync failed ({_sync_rec_err}); keeping intent and staged inputs intact."
                        )
                    try:
                        Path(_u_disp_pf).unlink(missing_ok=True)
                    except OSError:
                        pass
                    if _u_staged_tar and Path(_u_staged_tar).is_file() and not Path(_u_staged_tar).is_symlink():
                        try:
                            if re.fullmatch(r"[0-9a-f]{64}", _u_staged_sha) and hashlib.sha256(Path(_u_staged_tar).read_bytes()).hexdigest() == _u_staged_sha:
                                Path(_u_staged_tar).unlink(missing_ok=True)
                        except OSError:
                            pass
                    if _u_bak_tar and Path(_u_bak_tar).is_file() and not Path(_u_bak_tar).is_symlink():
                        try:
                            if re.fullmatch(r"[0-9a-f]{64}", _u_orig_tar_sha) and hashlib.sha256(Path(_u_bak_tar).read_bytes()).hexdigest() == _u_orig_tar_sha:
                                Path(_u_bak_tar).unlink(missing_ok=True)
                        except OSError:
                            pass
                    _pre_intent_path.unlink(missing_ok=True)
                    sys.stderr.write(f"ℹ️  Completed pending MacPorts Portfile rollback sync from {_pre_intent_path}.\n")
                    if os.environ.get("FLUX_TEST_MACPORTS_RECONCILE_ONLY") == "1":
                        raise SystemExit(0)

        pfd, ptmp = tempfile.mkstemp(prefix=".Portfile.", suffix=".tmp", dir=str(portfile.parent))
        try:
            os.fchmod(pfd, orig_pf_mode)
            with os.fdopen(pfd, "w", encoding="utf-8") as handle:
                handle.write(text)
                handle.flush()
                os.fsync(handle.fileno())
        except BaseException:
            try:
                os.unlink(ptmp)
            except OSError:
                pass
            raise

        # B15-06, B25-14, B25-15 & B29-02: Snapshot destination tarball existence, (dev:ino), and
        # SHA-256 AFTER reconciling any pending tarball rollback so the next transaction records
        # the restored tarball's true identity!
        if os.path.islink(final_tarball) or os.path.isdir(final_tarball):
            try:
                os.unlink(ptmp)
            except OSError:
                pass
            sys.exit(f"❌ Refusing MacPorts export: final tarball destination {final_tarball} is a symlink or directory.")
        had_existing_tar = final_tarball.is_file()
        orig_tar_dev_ino = None
        orig_tar_sha256 = None
        orig_tar_bytes = None
        if had_existing_tar:
            orig_tar_stat = os.lstat(final_tarball)
            orig_tar_dev_ino = f"{orig_tar_stat.st_dev}:{orig_tar_stat.st_ino}"
            orig_tar_bytes = final_tarball.read_bytes()
            orig_tar_sha256 = hashlib.sha256(orig_tar_bytes).hexdigest()
            tar_mode = stat.S_IMODE(orig_tar_stat.st_mode)
        else:
            tar_mode = 0o644
        fd, tmp_tar = tempfile.mkstemp(prefix=f".{final_tarball.name}.", suffix=".tmp", dir=str(final_tarball.parent))
        os.fchmod(fd, tar_mode)
        os.close(fd)
        tar_backup = None
        preserve_tar_backup = False
        preserve_tmp_tar = False
        tar_replaced = False
        placed_tar_dev_ino = None
        portfile_swapped = False
        digest_placed = False
        digest_dp: Path | None = None
        placed_digest_dev_ino: tuple[int, int] | None = None
        placed_digest_bytes: bytes | None = None
        digest_displaced_tmp: str | None = None
        preserve_digest_displaced = False
        retain_export_intent = False
        export_intent_path = None
        intent_installed_by_this_run = False
        installed_intent_dev_ino = None
        deferred_sig = []
        prev_handlers = {}

        def _defer_sig(signum, _frame):
            if not deferred_sig:
                deferred_sig.append(signum)

        def _verify_tarball_matches_digests(path_obj: Path, stage_desc: str) -> None:
            """B21-12: Re-verify staged/final tarball size and sha256 against the exact digests
            written into macports/Portfile so a modified or truncated copy can never be published."""
            actual_bytes = path_obj.read_bytes()
            actual_size = len(actual_bytes)
            actual_sha = hashlib.sha256(actual_bytes).hexdigest()
            if actual_size != size or actual_sha != sha256:
                raise ValueError(
                    f"MacPorts tarball integrity mismatch at {stage_desc}: expected "
                    f"size={size} sha256={sha256}, observed size={actual_size} sha256={actual_sha}"
                )

        def _persist_export_intent_update(path_obj: Path, updated_payload: dict) -> tuple[tuple[int, int], bytes]:
            encoded = (json.dumps(updated_payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
            ufd, utmp = tempfile.mkstemp(prefix=".pf-intent-upd.", suffix=".tmp", dir=str(path_obj.parent))
            try:
                with os.fdopen(ufd, "wb") as ufh:
                    ufh.write(encoded)
                    ufh.flush()
                    os.fsync(ufh.fileno())
                os.replace(utmp, path_obj)
                _fsync_dir(path_obj.parent)
            except BaseException:
                try:
                    os.unlink(utmp)
                except OSError:
                    pass
                raise
            ust = os.lstat(path_obj)
            return (ust.st_dev, ust.st_ino), encoded

        def _validate_aux_output_path(aux_p: Path, aux_label: str) -> None:
            def _canon(p: Path) -> str:
                pr = os.path.realpath(str(p.parent if str(p.parent) else "."))
                c = os.path.join(pr, p.name)
                return os.path.realpath(c) if os.path.lexists(c) else os.path.normpath(c)
            def _coll(c1: str, c2: str) -> bool:
                return c1 == c2 or (os.path.dirname(c1) == os.path.dirname(c2) and os.path.basename(c1).casefold() == os.path.basename(c2).casefold())
            ac = _canon(aux_p)
            art_dir = final_tarball.parent
            res_candidates = [
                lock_path,
                art_dir / ".macports-export.lock",
                art_dir / f"prep-v{version}.json",
                art_dir / f"prep-intent-v{version}.json",
                art_dir / f"release-manifest-v{version}.json",
                art_dir / "release-manifest.json",
                art_dir / f"publication-checkpoint-v{version}.json",
                art_dir / f"publication-status-v{version}.txt",
                art_dir / "publication-status.txt",
                art_dir / f"homebrew-verified-v{version}.json",
            ]
            if art_dir.is_dir():
                for pat in ("prep-v*.json", "prep-intent-v*.json", "release-manifest*.json", "publication-checkpoint-v*.json", "publication-status*.txt", "homebrew-verified-*.json"):
                    res_candidates.extend(art_dir.glob(pat))
            for rp in res_candidates:
                if _coll(ac, _canon(rp)):
                    raise ValueError(f"{aux_label} ({aux_p}) collides with reserved release evidence {rp}")
            if os.path.islink(aux_p) or os.path.isdir(aux_p):
                raise ValueError(f"{aux_label} ({aux_p}) is a symlink or directory")
            if aux_p.is_file():
                txt = aux_p.read_text(encoding="utf-8", errors="replace").strip()
                if aux_label == "FLUX_PORTFILE_DIGEST_OUT":
                    if txt and not re.fullmatch(r"[0-9a-f]{64}", txt):
                        raise ValueError(f"Pre-existing {aux_label} ({aux_p}) is not a recognized 64-hex digest receipt")
                else:
                    # B27-23: NEVER overwrite an existing non-empty MacPorts export intent from
                    # another transaction (even if it looks JSON-shaped)! Only an absent or empty
                    # destination may be claimed exclusively.
                    if txt:
                        raise ValueError(
                            f"Outstanding MacPorts export intent already exists at {aux_p}; "
                            "reconcile or resume that transaction instead of overwriting it."
                        )

        try:
            for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                prev_handlers[sig] = signal.getsignal(sig)
                signal.signal(sig, _defer_sig)

            # B21-12: Write the exact already-hashed `data` bytes into the private staged temp file
            # instead of re-reading staged_tarball from disk.
            with open(tmp_tar, "wb") as tf:
                tf.write(data)
                tf.flush()
                os.fsync(tf.fileno())
            if had_existing_tar and orig_tar_bytes is not None:
                bfd, tar_backup = tempfile.mkstemp(prefix=f".{final_tarball.name}.bak.", dir=str(final_tarball.parent))
                os.fchmod(bfd, tar_mode)
                with os.fdopen(bfd, "wb") as bfh:
                    bfh.write(orig_tar_bytes)
                    bfh.flush()
                    os.fsync(bfh.fileno())
            # Optional deterministic test sync hook right after large tarball staging completes (B15-06).
            ready_hook = os.environ.get("FLUX_TEST_MACPORTS_READY_FILE")
            release_hook = os.environ.get("FLUX_TEST_MACPORTS_RELEASE_FILE")
            if ready_hook:
                Path(ready_hook).write_text("ready\n", encoding="utf-8")
            if release_hook:
                import time as _t
                _dl = _t.monotonic() + 10.0
                while _t.monotonic() < _dl and not Path(release_hook).exists():
                    _t.sleep(0.02)

            if deferred_sig:
                raise SystemExit(128 + deferred_sig[0])

            # B18-15 & B19-24: Re-check ALL applicable frozen release manifests right after staging/barrier!
            validate_all_frozen_manifests("post-stage")

            # B21-12: Re-verify staged tarball bytes right after staging/barrier BEFORE swapping Portfile!
            _verify_tarball_matches_digests(Path(tmp_tar), "post-stage")

            # Re-verify git status/index AND Portfile bytes AFTER large tarball staging completes (B15-06).
            dirty_after = git_portfile_status()
            if dirty_after or portfile.read_bytes() != pre_write_worktree_bytes:
                sys.exit(
                    "❌ Detected concurrent edit to macports/Portfile during MacPorts export; "
                    "aborting before replacing tarball or Portfile so your edits are preserved."
                )

            # B17-10, B18-14, B25-13, B25-14, B25-15, B26-03: Recheck auxiliary output reservations
            # BEFORE assigning or touching export_intent_path! Record ownership (dev:ino) ONLY AFTER
            # this execution installs the intent so failed validation or mkstemp error can NEVER delete
            # a pre-existing or substituted file!
            rendered_pf_sha = hashlib.sha256(text.encode("utf-8")).hexdigest()
            orig_pf_sha = hashlib.sha256(pre_write_worktree_bytes).hexdigest()
            orig_pf_dev_ino = f"{pre_write_stat.st_dev}:{pre_write_stat.st_ino}"
            digest_out = os.environ.get("FLUX_PORTFILE_DIGEST_OUT", "").strip()
            intent_out_raw = os.environ.get("FLUX_PORTFILE_INTENT_OUT", "").strip()
            cand_intent_path = (
                Path(intent_out_raw)
                if intent_out_raw
                else (final_tarball.parent / f".portfile-export-intent-v{version}.json")
            )
            _validate_aux_output_path(cand_intent_path, "FLUX_PORTFILE_INTENT_OUT")
            digest_orig_snap = None
            if digest_out:
                _dp_pre = Path(digest_out)
                _validate_aux_output_path(_dp_pre, "FLUX_PORTFILE_DIGEST_OUT")
                if _dp_pre.is_file() and not _dp_pre.is_symlink():
                    _st_dpre = os.lstat(_dp_pre)
                    digest_orig_snap = (_st_dpre.st_dev, _st_dpre.st_ino, _dp_pre.read_bytes())
            cand_intent_path.parent.mkdir(parents=True, exist_ok=True)
            ifd, itmp = tempfile.mkstemp(prefix=".pf-intent.", suffix=".tmp", dir=str(cand_intent_path.parent))
            try:
                export_intent_dict = {
                    "version": version,
                    "original_portfile_sha256": orig_pf_sha,
                    "original_portfile_dev_ino": orig_pf_dev_ino,
                    "rendered_portfile_sha256": rendered_pf_sha,
                    "displaced_portfile_path": ptmp,
                    "final_tarball_path": str(final_tarball),
                    "staged_tarball_path": tmp_tar,
                    "staged_tarball_sha256": sha256,
                    "staged_tarball_rmd160": rmd160,
                    "staged_tarball_size": size,
                    "tarball_backup_path": tar_backup,
                    "tarball_backup_sha256": orig_tar_sha256,
                    "original_tarball_dev_ino": orig_tar_dev_ino,
                    "original_tarball_sha256": orig_tar_sha256,
                    "had_existing_tar": had_existing_tar,
                    "digest_out_path": digest_out or None,
                }
                intent_payload = json.dumps(export_intent_dict, indent=2, sort_keys=True) + "\n"
                with os.fdopen(ifd, "w", encoding="utf-8") as ih:
                    ih.write(intent_payload)
                    ih.flush()
                    os.fsync(ih.fileno())
                # B27-23: Claim the export intent exclusively (removing an empty 0-byte placeholder
                # only if still 0 bytes, never replacing a non-empty intent from another transaction)!
                if os.path.lexists(cand_intent_path):
                    if os.path.islink(cand_intent_path) or os.path.isdir(cand_intent_path) or os.lstat(cand_intent_path).st_size != 0:
                        raise ValueError(
                            f"Outstanding MacPorts export intent appeared at {cand_intent_path}; refusing to overwrite."
                        )
                    os.replace(itmp, cand_intent_path)
                else:
                    try:
                        os.link(itmp, cand_intent_path)
                    except FileExistsError:
                        raise ValueError(
                            f"Concurrent MacPorts export intent appeared at {cand_intent_path}; refusing to overwrite."
                        )
                    try:
                        os.unlink(itmp)
                    except OSError:
                        pass
                _idfd = os.open(str(cand_intent_path.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
                try:
                    os.fsync(_idfd)
                finally:
                    os.close(_idfd)
                export_intent_path = cand_intent_path
                intent_installed_by_this_run = True
                ist = os.lstat(export_intent_path)
                installed_intent_dev_ino = (ist.st_dev, ist.st_ino)
                installed_intent_bytes = intent_payload.encode("utf-8")
            except BaseException:
                try:
                    os.unlink(itmp)
                except OSError:
                    pass
                raise

            if os.environ.get("FLUX_TEST_MACPORTS_KILL_AFTER_INTENT_INSTALL") == "1":
                os._exit(137)

            # Atomically exchange staged Portfile with working Portfile so any last-microsecond edit
            # lands safely in `ptmp` instead of being discarded!
            staged_pf_st = os.lstat(ptmp)
            staged_pf_dev_ino = (staged_pf_st.st_dev, staged_pf_st.st_ino)
            staged_pf_mode = staged_pf_st.st_mode & 0o7777
            rendered_pf_bytes = text.encode("utf-8")
            if not _rename_swap(ptmp, str(portfile)):
                raise OSError(f"Atomic RENAME_SWAP failed for {portfile}")
            portfile_swapped = True
            displaced_pf_stat = os.lstat(ptmp)
            displaced_pf_bytes = Path(ptmp).read_bytes()
            idx_after = subprocess.run(
                ["git", "diff", "--cached", "--name-only", "--", "macports/Portfile"],
                capture_output=True, text=True, cwd=str(portfile.parent.parent),
            )
            if (
                (displaced_pf_stat.st_dev, displaced_pf_stat.st_ino) != (pre_write_stat.st_dev, pre_write_stat.st_ino)
                or (displaced_pf_stat.st_mode & 0o7777) != (pre_write_stat.st_mode & 0o7777)
                or displaced_pf_bytes != pre_write_worktree_bytes
                or idx_after.returncode != 0
                or idx_after.stdout.strip()
            ):
                raise ValueError("Concurrent edit to macports/Portfile detected during atomic exchange")
            _fsync_dir(portfile.parent)

            if os.environ.get("FLUX_TEST_MACPORTS_KILL_AFTER_PORTFILE_SWAP") == "1":
                os._exit(137)

            if deferred_sig:
                raise SystemExit(128 + deferred_sig[0])

            # B21-12, B22-36, B25-14 & R59 B-F06: Capture staged tarball inode BEFORE renaming and
            # place final tarball using exclusive RENAME_EXCL when absent or atomic RENAME_SWAP with
            # displaced-occupant verification when pre-existing so a post-rename _fsync_dir failure
            # always knows the placed inode for verified rollback!
            staged_tar_recorded_path = tmp_tar
            _verify_tarball_matches_digests(Path(tmp_tar), "pre-replace")
            staged_tar_st = os.lstat(tmp_tar)
            staged_tar_dev_ino = f"{staged_tar_st.st_dev}:{staged_tar_st.st_ino}"
            if os.environ.get("FLUX_TEST_MACPORTS_FAIL_TARBALL_REPLACE") == "1":
                raise OSError("injected tarball replace failure")
            if not had_existing_tar:
                if not _rename_excl(tmp_tar, str(final_tarball)):
                    raise ValueError(
                        f"Refusing to overwrite unexpected tarball created at {final_tarball} after staging began; "
                        "preserving existing destination untouched."
                    )
                tmp_tar = None
                tar_replaced = True
                placed_tar_dev_ino = staged_tar_dev_ino
                _fsync_dir(final_tarball.parent)
            else:
                if not _rename_swap(tmp_tar, str(final_tarball)):
                    raise OSError(f"Atomic RENAME_SWAP failed for {final_tarball} (destination may have been removed concurrently)")
                # B26-04 & R62 PC-F02: Immediately mark displaced-file ownership & intent retention
                # BEFORE any fallible lstat/read, tracking `tar_inspect_failed` separately so outer
                # recovery ONLY skips Portfile rollback when post-swap inspection actually failed
                # while our staged tarball still occupies `final_tarball`!
                tar_replaced = True
                tar_inspect_failed = False
                placed_tar_dev_ino = staged_tar_dev_ino
                preserve_tmp_tar = True
                preserve_tar_backup = True
                retain_export_intent = True
                try:
                    displaced_tar_st = os.lstat(tmp_tar)
                    displaced_tar_id = f"{displaced_tar_st.st_dev}:{displaced_tar_st.st_ino}"
                    displaced_tar_bytes = Path(tmp_tar).read_bytes()
                except OSError:
                    tar_inspect_failed = True
                    raise
                if displaced_tar_id != orig_tar_dev_ino or displaced_tar_bytes != orig_tar_bytes:
                    # Concurrent tarball replacement detected! Verify live candidate identity
                    # BEFORE reversing so we never clobber a third concurrent write!
                    live_cand_ok = False
                    try:
                        live_st = os.lstat(final_tarball)
                        live_cand_ok = (
                            placed_tar_dev_ino is not None
                            and f"{live_st.st_dev}:{live_st.st_ino}" == placed_tar_dev_ino
                            and hashlib.sha256(final_tarball.read_bytes()).hexdigest() == sha256
                        )
                    except OSError:
                        live_cand_ok = False
                    if live_cand_ok and _rename_swap(tmp_tar, str(final_tarball)):
                        # B30-14: Keep preservation flags set until BOTH sides of the reverse
                        # exchange are verified! If a second concurrent save B replaced
                        # `final_tarball` right before reverse-swap, `tmp_tar` now holds B and
                        # MUST be preserved untouched along with its mapping!
                        rev_tmp_ok = False
                        rev_live_ok = False
                        try:
                            rt_st = os.lstat(tmp_tar)
                            rt_bytes = Path(tmp_tar).read_bytes()
                            rev_tmp_ok = (
                                not os.path.islink(tmp_tar)
                                and stat.S_ISREG(rt_st.st_mode)
                                and placed_tar_dev_ino is not None
                                and f"{rt_st.st_dev}:{rt_st.st_ino}" == placed_tar_dev_ino
                                and hashlib.sha256(rt_bytes).hexdigest() == sha256
                            )
                            rl_st = os.lstat(final_tarball)
                            rev_live_ok = (
                                not os.path.islink(final_tarball)
                                and stat.S_ISREG(rl_st.st_mode)
                                and f"{rl_st.st_dev}:{rl_st.st_ino}" == displaced_tar_id
                            )
                        except OSError:
                            rev_tmp_ok = False
                            rev_live_ok = False
                        if rev_tmp_ok and rev_live_ok:
                            tar_replaced = False
                            try:
                                _fsync_dir(final_tarball.parent)
                            except OSError:
                                preserve_tmp_tar = True
                                preserve_tar_backup = True
                                retain_export_intent = True
                            else:
                                preserve_tmp_tar = False
                                preserve_tar_backup = False
                                retain_export_intent = False
                        else:
                            # Second concurrent save landed in `tmp_tar` (or verification failed):
                            # preserve `tmp_tar`, `tar_backup`, and updated intent without clobbering `final_tarball`!
                            tar_replaced = False
                            preserve_tmp_tar = True
                            preserve_tar_backup = True
                            retain_export_intent = True
                            if export_intent_path is not None and intent_installed_by_this_run:
                                conflict_intent = dict(export_intent_dict)
                                conflict_intent["rollback_phase"] = "concurrent_tarball_conflict"
                                conflict_intent["preserved_divergent_tarball_path"] = tmp_tar
                                conflict_intent["live_tarball_path"] = str(final_tarball)
                                try:
                                    installed_intent_dev_ino, installed_intent_bytes = _persist_export_intent_update(
                                        export_intent_path, conflict_intent
                                    )
                                except OSError:
                                    pass
                            sys.stderr.write(
                                f"⚠️  Second concurrent archive edit detected during reverse exchange for {final_tarball}; "
                                f"preserved divergent archive at {tmp_tar} and recovery mapping at {export_intent_path}.\n"
                            )
                    else:
                        if not live_cand_ok:
                            # R62 PC-F02: A foreign file already replaced `final_tarball`, so our
                            # staged tarball is no longer live — clear `tar_replaced` so outer
                            # rollback cleanly restores `macports/Portfile`!
                            tar_replaced = False
                        sys.stderr.write(
                            f"⚠️  Concurrent tarball edit detected at {final_tarball} and safe reverse-swap could not be verified; "
                            f"preserved displaced concurrent tarball untouched at {tmp_tar}\n"
                        )
                    raise ValueError(
                        f"Concurrent replacement detected at {final_tarball} during atomic exchange "
                        f"(id={displaced_tar_id} expected {orig_tar_dev_ino}); preserved concurrent file."
                    )
                # Displaced file verified as exact recorded original; durably fsync final_tarball
                # parent directory BEFORE retiring swap temp and clearing preservation flags (R57 F-01).
                _fsync_dir(final_tarball.parent)
                preserve_tmp_tar = False
                preserve_tar_backup = False
                retain_export_intent = False
                try:
                    os.unlink(tmp_tar)
                except OSError:
                    pass
                tmp_tar = None

            # B21-12: Verify published final tarball bytes on disk agree with Portfile checksums
            # before writing digest_out or retiring the export intent!
            _verify_tarball_matches_digests(final_tarball, "post-replace")

            # B33-08: Verify the live macports/Portfile STILL matches the staged candidate's
            # identity (dev, ino), mode, exact rendered bytes, AND clean Git index BEFORE committing
            # the digest receipt or retiring the export intent! On conflict, preserve the live edit,
            # displaced original, and export intent untouched.
            if os.environ.get("FLUX_TEST_MACPORTS_MUTATE_PORTFILE_BEFORE_COMMIT") == "1":
                portfile.write_text("# concurrent edit after tarball verification\n", encoding="utf-8")
            live_pf_ok = False
            live_pf_reason = ""
            try:
                if portfile.is_symlink() or not portfile.is_file():
                    live_pf_reason = "macports/Portfile is missing or not a regular file"
                else:
                    live_pf_st = os.lstat(portfile)
                    live_pf_bytes = portfile.read_bytes()
                    idx_final = subprocess.run(
                        ["git", "diff", "--cached", "--name-only", "--", "macports/Portfile"],
                        capture_output=True, text=True, cwd=str(portfile.parent.parent),
                    )
                    if (live_pf_st.st_dev, live_pf_st.st_ino) != staged_pf_dev_ino:
                        live_pf_reason = (
                            f"macports/Portfile identity changed "
                            f"({(live_pf_st.st_dev, live_pf_st.st_ino)} != {staged_pf_dev_ino})"
                        )
                    elif (live_pf_st.st_mode & 0o7777) != staged_pf_mode:
                        live_pf_reason = (
                            f"macports/Portfile mode changed "
                            f"({oct(live_pf_st.st_mode & 0o7777)} != {oct(staged_pf_mode)})"
                        )
                    elif live_pf_bytes != rendered_pf_bytes:
                        live_pf_reason = "macports/Portfile bytes diverged from staged candidate"
                    elif idx_final.returncode != 0 or idx_final.stdout.strip():
                        live_pf_reason = "macports/Portfile has staged index changes"
                    else:
                        live_pf_ok = True
            except OSError as pf_chk_err:
                live_pf_reason = f"could not inspect live macports/Portfile ({pf_chk_err})"
            if not live_pf_ok:
                portfile_swapped = False
                tar_replaced = False
                retain_export_intent = True
                preserve_tar_backup = True
                ptmp = None
                sys.stderr.write(
                    f"❌ Live macports/Portfile diverged before commit ({live_pf_reason}); "
                    f"preserving live edit, tarball, displaced backup, and recovery intent at {export_intent_path}.\n"
                )
                raise SystemExit(1)

            if os.environ.get("FLUX_TEST_MACPORTS_KILL_AFTER_TARBALL_REPLACE") == "1":
                os._exit(137)

            # B12-14, B25-13, B30-16 & R59 B-F07: Freeze exact verified rendered Portfile digest
            # inside the SAME transaction as Portfile + tarball using exclusive insertion when absent
            # or reversible verified exchange when pre-existing so any pre-commit failure (including
            # `_fsync_dir(dp.parent)` or intent retirement) rolls back or preserves digest state
            # symmetrically with the archive and Portfile!
            if digest_out:
                dp = Path(digest_out)
                _validate_aux_output_path(dp, "FLUX_PORTFILE_DIGEST_OUT")
                dp.parent.mkdir(parents=True, exist_ok=True)
                digest_payload = (rendered_pf_sha + "\n").encode("utf-8")
                dfd, dtmp = tempfile.mkstemp(prefix=".pf-sha.", suffix=".tmp", dir=str(dp.parent))
                preserve_dtmp = False
                try:
                    with os.fdopen(dfd, "wb") as dh:
                        dh.write(digest_payload)
                        dh.flush()
                        os.fsync(dh.fileno())
                    st_dtmp = os.lstat(dtmp)
                    dtmp_id = (st_dtmp.st_dev, st_dtmp.st_ino)
                    if os.environ.get("FLUX_TEST_FAIL_MACPORTS_DIGEST_RENAME") == "1":
                        raise OSError("injected digest rename failure")
                    if digest_orig_snap is None:
                        if not _rename_excl(dtmp, str(dp)):
                            raise ValueError(
                                f"Concurrent file appeared at FLUX_PORTFILE_DIGEST_OUT ({dp}); preserving competing file untouched."
                            )
                        digest_placed = True
                        digest_dp = dp
                        placed_digest_dev_ino = dtmp_id
                        placed_digest_bytes = digest_payload
                        dtmp = None
                        _fsync_dir(dp.parent)
                    else:
                        if not _rename_swap(dtmp, str(dp)):
                            raise OSError(f"Atomic RENAME_SWAP failed for FLUX_PORTFILE_DIGEST_OUT ({dp})")
                        preserve_dtmp = True
                        # B31-12 & R59 B-F07: Swap succeeded — `dtmp` holds the displaced prior
                        # receipt; retain `digest_displaced_tmp` until commit so failures restore it.
                        digest_placed = True
                        digest_dp = dp
                        placed_digest_dev_ino = dtmp_id
                        placed_digest_bytes = digest_payload
                        digest_displaced_tmp = dtmp
                        preserve_digest_displaced = True
                        try:
                            disp_d_st = os.lstat(dtmp)
                            disp_d_bytes = Path(dtmp).read_bytes()
                        except OSError as inspect_d_err:
                            rev_d_ok = False
                            try:
                                ld_st = os.lstat(dp)
                                if (ld_st.st_dev, ld_st.st_ino) == dtmp_id and dp.read_bytes() == digest_payload:
                                    if _rename_swap(dtmp, str(dp)):
                                        if Path(dtmp).read_bytes() == digest_payload:
                                            _fsync_dir(dp.parent)
                                            preserve_dtmp = False
                                            digest_placed = False
                                            digest_displaced_tmp = None
                                            preserve_digest_displaced = False
                                            rev_d_ok = True
                            except OSError:
                                rev_d_ok = False
                            if not rev_d_ok:
                                retain_export_intent = True
                                digest_placed = False
                            raise ValueError(
                                f"Could not inspect displaced FLUX_PORTFILE_DIGEST_OUT ({dp}: {inspect_d_err})"
                                + ("; restored original digest untouched" if rev_d_ok else f"; preserved displaced copy at {dtmp}")
                            ) from inspect_d_err
                        if (disp_d_st.st_dev, disp_d_st.st_ino) != (digest_orig_snap[0], digest_orig_snap[1]) or disp_d_bytes != digest_orig_snap[2]:
                            live_d_ok = False
                            try:
                                ld_st = os.lstat(dp)
                                live_d_ok = (ld_st.st_dev, ld_st.st_ino) == dtmp_id and dp.read_bytes() == digest_payload
                            except OSError:
                                live_d_ok = False
                            if live_d_ok and _rename_swap(dtmp, str(dp)):
                                try:
                                    if Path(dtmp).read_bytes() == digest_payload:
                                        _fsync_dir(dp.parent)
                                        preserve_dtmp = False
                                        digest_placed = False
                                        digest_displaced_tmp = None
                                        preserve_digest_displaced = False
                                    else:
                                        preserve_dtmp = True
                                        retain_export_intent = True
                                        digest_placed = False
                                except OSError:
                                    preserve_dtmp = True
                                    retain_export_intent = True
                                    digest_placed = False
                            else:
                                retain_export_intent = True
                                digest_placed = False
                            raise ValueError(
                                f"Concurrent replacement detected at FLUX_PORTFILE_DIGEST_OUT ({dp}); preserving competing file untouched"
                                + (f" (preserved competing copy at {dtmp})" if preserve_dtmp else "")
                            )
                        # Displaced receipt positively verified identical to `digest_orig_snap`!
                        _fsync_dir(dp.parent)
                        dtmp = None
                except BaseException:
                    if dtmp is not None and not preserve_dtmp:
                        try:
                            os.unlink(dtmp)
                        except OSError:
                            pass
                    raise

            # B35-10: Before retiring the recovery intent OR unlinking the displaced original
            # Portfile (`ptmp`), perform a FINAL identity, mode, and exact byte verification on
            # `ptmp` so edits written through an editor's pre-swap open file descriptor are NEVER
            # silently unlinked! On any mismatch or read error, preserve `ptmp` and the intent!
            ptmp_unchanged = False
            ptmp_mismatch_reason = ""
            try:
                if not ptmp or os.path.islink(ptmp) or not os.path.isfile(ptmp):
                    ptmp_mismatch_reason = f"displaced Portfile {ptmp!r} is missing or non-regular"
                else:
                    final_disp_st = os.lstat(ptmp)
                    final_disp_bytes = Path(ptmp).read_bytes()
                    if (final_disp_st.st_dev, final_disp_st.st_ino) != (pre_write_stat.st_dev, pre_write_stat.st_ino):
                        ptmp_mismatch_reason = (
                            f"displaced Portfile identity changed "
                            f"({(final_disp_st.st_dev, final_disp_st.st_ino)} != {(pre_write_stat.st_dev, pre_write_stat.st_ino)})"
                        )
                    elif (final_disp_st.st_mode & 0o7777) != (pre_write_stat.st_mode & 0o7777):
                        ptmp_mismatch_reason = (
                            f"displaced Portfile mode changed "
                            f"({oct(final_disp_st.st_mode & 0o7777)} != {oct(pre_write_stat.st_mode & 0o7777)})"
                        )
                    elif final_disp_bytes != pre_write_worktree_bytes:
                        ptmp_mismatch_reason = "displaced Portfile bytes changed after exchange (open-descriptor edit detected)"
                    else:
                        ptmp_unchanged = True
            except OSError as ptmp_err:
                ptmp_mismatch_reason = f"could not inspect displaced Portfile {ptmp!r} ({ptmp_err})"
            if not ptmp_unchanged:
                preserved_ptmp_loc = ptmp
                portfile_swapped = False
                tar_replaced = False
                digest_placed = False
                retain_export_intent = True
                preserve_tar_backup = True
                ptmp = None
                sys.stderr.write(
                    f"❌ Refusing to unlink displaced Portfile ({ptmp_mismatch_reason}); "
                    f"preserved edited/changed predecessor untouched at {preserved_ptmp_loc} "
                    f"and retained recovery intent at {export_intent_path}.\n"
                )
                raise SystemExit(1)

            # B20-08 & B27-23: Make export intent retirement a checked transition verifying BOTH
            # installed identity (dev, ino) AND exact payload bytes so a concurrently replaced file
            # at `export_intent_path` is NEVER unlinked!
            try:
                if os.environ.get("FLUX_TEST_FAIL_MACPORTS_INTENT_UNLINK") == "1":
                    raise OSError("injected export intent unlink failure")
                if os.path.lexists(export_intent_path):
                    if os.path.islink(export_intent_path) or not export_intent_path.is_file():
                        raise OSError(f"export intent {export_intent_path} changed type before retirement")
                    cur_ist = os.lstat(export_intent_path)
                    if (
                        installed_intent_dev_ino is None
                        or (cur_ist.st_dev, cur_ist.st_ino) != installed_intent_dev_ino
                        or export_intent_path.read_bytes() != installed_intent_bytes
                    ):
                        raise OSError(f"export intent {export_intent_path} was replaced concurrently before retirement")
                    export_intent_path.unlink()
            except OSError as unlink_err:
                portfile_swapped = False
                tar_replaced = False
                digest_placed = False
                retain_export_intent = True
                ptmp = None
                preserve_tar_backup = True
                sys.stderr.write(
                    f"❌ Failed to retire MacPorts export intent {export_intent_path} ({unlink_err}); "
                    f"retaining displaced original Portfile and verified receipt for --resume.\n"
                )
                raise SystemExit(1)
            if digest_displaced_tmp is not None:
                try:
                    os.unlink(digest_displaced_tmp)
                except OSError:
                    pass
                digest_displaced_tmp = None
                preserve_digest_displaced = False
            try:
                os.unlink(ptmp)
            except OSError:
                pass
            ptmp = None
        except BaseException:
            # B26-04 & R62 PC-F02: Skip Portfile rollback ONLY when post-swap displaced tarball
            # inspection actually failed (`tar_inspect_failed` is True while `tar_replaced` is True)
            # so our staged tarball is still live at `final_tarball`.
            if tar_replaced and locals().get("tar_inspect_failed") is True:
                preserve_tar_backup = True
                ptmp = None
                sys.stderr.write(
                    f"⚠️  Post-swap displaced tarball inspection failed; preserving displaced file at {tmp_tar}, "
                    f"installed tarball at {final_tarball}, backup at {tar_backup}, and intent at {export_intent_path}.\n"
                )
                raise
            if portfile_swapped and ptmp is not None:
                rollback_swap_ok = (
                    os.environ.get("FLUX_TEST_MACPORTS_FAIL_PORTFILE_ROLLBACK") != "1"
                    and _rename_swap(ptmp, str(portfile))
                )
                if rollback_swap_ok:
                    # B19-03 & R60 B-F04: Keep `portfile_swapped = True` until BOTH displaced-byte
                    # inspection AND `_fsync_dir(portfile.parent)` succeed! Retain the export intent
                    # and all staged/backup inputs on either inspection failure or directory-sync
                    # failure, reporting distinct diagnostics for each.
                    try:
                        displaced_rb_bytes = Path(ptmp).read_bytes()
                    except OSError as read_err:
                        retain_export_intent = True
                        preserve_tmp_tar = True
                        preserve_tar_backup = True
                        sys.stderr.write(
                            f"⚠️  Could not inspect displaced macports/Portfile temp after rollback ({read_err}); "
                            f"preserved untouched at {ptmp} and retained export intent at {export_intent_path}\n"
                        )
                        ptmp = None
                    else:
                        is_concurrent_pf_edit = (displaced_rb_bytes != text.encode("utf-8"))
                        try:
                            _fsync_dir(portfile.parent)
                        except OSError as sync_err:
                            retain_export_intent = True
                            preserve_tmp_tar = True
                            preserve_tar_backup = True
                            if export_intent_path is not None and intent_installed_by_this_run:
                                sync_pending_intent = dict(export_intent_dict)
                                sync_pending_intent["rollback_phase"] = "portfile_rollback_sync_pending"
                                try:
                                    installed_intent_dev_ino, installed_intent_bytes = _persist_export_intent_update(
                                        export_intent_path, sync_pending_intent
                                    )
                                except OSError:
                                    pass
                            sys.stderr.write(
                                f"⚠️  Restored macports/Portfile during rollback, but parent directory sync failed ({sync_err}); "
                                f"preserved displaced temp at {ptmp} and retained export intent at {export_intent_path}\n"
                            )
                            ptmp = None
                        else:
                            portfile_swapped = False
                            if is_concurrent_pf_edit:
                                sys.stderr.write(
                                    f"⚠️  Concurrent edit displaced from macports/Portfile during rollback; "
                                    f"preserved untouched at {ptmp}\n"
                                )
                                ptmp = None
                else:
                    # B21-11: When rolling back macports/Portfile fails, the export intent stays
                    # outstanding; preserve BOTH the displaced Portfile (`ptmp`), the staged
                    # tarball (`tmp_tar`), AND any backup tarball (`tar_backup`) so `--resume`
                    # has every recovery input intact!
                    preserve_tmp_tar = True
                    preserve_tar_backup = True
                    sys.stderr.write(
                        f"⚠️  Failed to restore displaced macports/Portfile after abort; "
                        f"displaced original preserved at {ptmp}"
                        + (f" and staged tarball preserved at {tmp_tar}" if tmp_tar else "")
                        + "\n"
                    )
                    ptmp = None
            if tar_replaced:
                if portfile_swapped or retain_export_intent:
                    # B22-36 & B28-20: Portfile rollback FAILED while the export intent remains active!
                    # NEVER destroy the validated new tarball required by the retained intent!
                    # Move verified new tarball back to staging exclusively, restore old archive via
                    # RENAME_EXCL (respecting any concurrent occupant), and durably record the restored
                    # copy's dev:ino in export_intent_path so `--resume` converges cleanly while still
                    # rejecting any genuine later substitution!
                    preserve_tmp_tar = True
                    preserve_tar_backup = True
                    preserved_new_ok = False
                    if "staged_tar_recorded_path" in locals() and staged_tar_recorded_path and final_tarball.is_file() and not final_tarball.is_symlink():
                        try:
                            cur_st = os.lstat(final_tarball)
                            if f"{cur_st.st_dev}:{cur_st.st_ino}" == placed_tar_dev_ino:
                                if _rename_excl(str(final_tarball), staged_tar_recorded_path):
                                    tmp_tar = staged_tar_recorded_path
                                    preserved_new_ok = True
                        except OSError as pres_err:
                            sys.stderr.write(
                                f"⚠️  Could not move validated new tarball to {staged_tar_recorded_path} ({pres_err}); "
                                f"leaving new tarball intact at {final_tarball} for --resume.\n"
                            )
                    if preserved_new_ok and had_existing_tar and tar_backup is not None and os.path.exists(tar_backup):
                        rfd_rb, rtmp_rb = tempfile.mkstemp(prefix=f".{final_tarball.name}.restore.", dir=str(final_tarball.parent))
                        try:
                            os.fchmod(rfd_rb, tar_mode)
                            with os.fdopen(rfd_rb, "wb") as rfh_rb:
                                rfh_rb.write(Path(tar_backup).read_bytes())
                                rfh_rb.flush()
                                os.fsync(rfh_rb.fileno())
                            if not _rename_excl(rtmp_rb, str(final_tarball)):
                                try:
                                    os.unlink(rtmp_rb)
                                except OSError:
                                    pass
                                sys.stderr.write(
                                    f"⚠️  Validated new tarball preserved at {staged_tar_recorded_path}; "
                                    f"destination {final_tarball} was occupied concurrently; preserving occupant and backup at {tar_backup}.\n"
                                )
                            else:
                                _fsync_dir(final_tarball.parent)
                                rst_rb = os.lstat(final_tarball)
                                restored_dev_ino = f"{rst_rb.st_dev}:{rst_rb.st_ino}"
                                if export_intent_path is not None and intent_installed_by_this_run:
                                    updated_intent = dict(export_intent_dict)
                                    updated_intent["original_tarball_dev_ino"] = restored_dev_ino
                                    updated_intent["original_tarball_sha256"] = orig_tar_sha256
                                    installed_intent_dev_ino, installed_intent_bytes = _persist_export_intent_update(export_intent_path, updated_intent)
                        except OSError as cp_err:
                            try:
                                if os.path.exists(rtmp_rb):
                                    os.unlink(rtmp_rb)
                            except OSError:
                                pass
                            sys.stderr.write(
                                f"⚠️  Validated new tarball preserved at {staged_tar_recorded_path}; "
                                f"failed to restore old tarball back to {final_tarball} ({cp_err}); old backup preserved at {tar_backup}.\n"
                            )
                elif had_existing_tar:
                    if tar_backup is not None and os.path.exists(tar_backup):
                        # B25-14 & B28-21: Restore via atomic RENAME_SWAP and verify displaced bytes
                        # match our newly placed tarball BEFORE unlinking tar_backup; if archive
                        # rollback fails, RETAIN export_intent_path with `tarball_rollback_pending`
                        # so retry restores a consistent pair instead of dropping the recovery record!
                        if (
                            os.environ.get("FLUX_TEST_MACPORTS_FAIL_TARBALL_ROLLBACK") != "1"
                            and _rename_swap(tar_backup, str(final_tarball))
                        ):
                            try:
                                if hashlib.sha256(Path(tar_backup).read_bytes()).hexdigest() != sha256:
                                    preserve_tar_backup = True
                                    sys.stderr.write(
                                        f"⚠️  Concurrent tarball edit displaced from {final_tarball} during rollback; "
                                        f"preserved untouched at {tar_backup}\n"
                                    )
                                _fsync_dir(final_tarball.parent)
                            except OSError:
                                preserve_tar_backup = True
                                retain_export_intent = True
                        else:
                            preserve_tar_backup = True
                            retain_export_intent = True
                            if export_intent_path is not None and intent_installed_by_this_run:
                                updated_intent = dict(export_intent_dict)
                                updated_intent["rollback_phase"] = "tarball_rollback_pending"
                                updated_intent["placed_tarball_dev_ino"] = placed_tar_dev_ino
                                try:
                                    installed_intent_dev_ino, installed_intent_bytes = _persist_export_intent_update(export_intent_path, updated_intent)
                                except OSError:
                                    pass
                            sys.stderr.write(
                                f"❌ Failed to restore previous tarball {final_tarball} after failure; "
                                f"backup preserved at: {tar_backup} and recovery intent retained at: {export_intent_path}\n"
                            )
                else:
                    # B25-14, B28-21 & R59 B-F06: Only unlink newly created tarball if it STILL
                    # matches our placed (dev:ino) and sha256; if identity verification or removal
                    # durability fails, retain export_intent_path so no silent divergence occurs!
                    try:
                        if os.path.lexists(final_tarball):
                            if final_tarball.is_file() and not final_tarball.is_symlink():
                                cur_st = os.lstat(final_tarball)
                                if (
                                    placed_tar_dev_ino is not None
                                    and f"{cur_st.st_dev}:{cur_st.st_ino}" == placed_tar_dev_ino
                                    and hashlib.sha256(final_tarball.read_bytes()).hexdigest() == sha256
                                ):
                                    if os.environ.get("FLUX_TEST_MACPORTS_FAIL_TARBALL_ROLLBACK") == "1":
                                        raise OSError("injected tarball rollback unlink failure")
                                    os.unlink(final_tarball)
                                    _fsync_dir(final_tarball.parent)
                                else:
                                    retain_export_intent = True
                                    sys.stderr.write(
                                        f"⚠️  {final_tarball} changed after placement; preserving concurrent occupant "
                                        f"untouched and retaining export intent at {export_intent_path}.\n"
                                    )
                            else:
                                retain_export_intent = True
                                sys.stderr.write(
                                    f"⚠️  {final_tarball} changed type after placement; preserving untouched "
                                    f"and retaining export intent at {export_intent_path}.\n"
                                )
                    except OSError as rm_err:
                        retain_export_intent = True
                        if export_intent_path is not None and intent_installed_by_this_run:
                            updated_intent = dict(export_intent_dict)
                            updated_intent["rollback_phase"] = "tarball_rollback_pending"
                            updated_intent["placed_tarball_dev_ino"] = placed_tar_dev_ino
                            try:
                                installed_intent_dev_ino, installed_intent_bytes = _persist_export_intent_update(export_intent_path, updated_intent)
                            except OSError:
                                pass
                        sys.stderr.write(
                            f"⚠️  Failed to remove newly created tarball {final_tarball} after Portfile failure ({rm_err}); "
                            f"retained recovery intent at {export_intent_path}.\n"
                        )
            # R59 B-F07: Roll back newly placed or swapped Portfile digest inside the same
            # transaction so an abandoned export NEVER leaves a contradictory digest receipt behind!
            if digest_placed and digest_dp is not None:
                if digest_orig_snap is None:
                    try:
                        if os.path.lexists(digest_dp):
                            if digest_dp.is_file() and not digest_dp.is_symlink():
                                cur_dst = os.lstat(digest_dp)
                                if (
                                    placed_digest_dev_ino is not None
                                    and (cur_dst.st_dev, cur_dst.st_ino) == placed_digest_dev_ino
                                    and digest_dp.read_bytes() == placed_digest_bytes
                                ):
                                    os.unlink(digest_dp)
                                    _fsync_dir(digest_dp.parent)
                                else:
                                    retain_export_intent = True
                                    sys.stderr.write(
                                        f"⚠️  {digest_dp} changed after placement during rollback; preserving occupant "
                                        f"and retaining export intent at {export_intent_path}.\n"
                                    )
                            else:
                                retain_export_intent = True
                    except OSError as d_rm_err:
                        retain_export_intent = True
                        sys.stderr.write(
                            f"⚠️  Failed to remove newly created Portfile digest {digest_dp} during rollback ({d_rm_err}); "
                            f"retaining recovery intent at {export_intent_path}.\n"
                        )
                elif digest_displaced_tmp is not None and os.path.exists(digest_displaced_tmp):
                    restored_digest_ok = False
                    try:
                        if digest_dp.is_file() and not digest_dp.is_symlink():
                            cur_dst = os.lstat(digest_dp)
                            if (
                                placed_digest_dev_ino is not None
                                and (cur_dst.st_dev, cur_dst.st_ino) == placed_digest_dev_ino
                                and digest_dp.read_bytes() == placed_digest_bytes
                                and _rename_swap(digest_displaced_tmp, str(digest_dp))
                            ):
                                if Path(digest_displaced_tmp).read_bytes() == placed_digest_bytes:
                                    _fsync_dir(digest_dp.parent)
                                    preserve_digest_displaced = False
                                    try:
                                        os.unlink(digest_displaced_tmp)
                                    except OSError:
                                        pass
                                    digest_displaced_tmp = None
                                    restored_digest_ok = True
                    except OSError:
                        restored_digest_ok = False
                    if not restored_digest_ok:
                        retain_export_intent = True
                        preserve_digest_displaced = True
                        sys.stderr.write(
                            f"⚠️  Failed to restore previous Portfile digest {digest_dp} during rollback; "
                            f"preserved prior digest at {digest_displaced_tmp} and retained intent at {export_intent_path}.\n"
                        )
            # B26-03: Retire export intent ONLY if THIS execution actually installed that exact
            # inode AND Portfile was rolled back cleanly (never unlink a rejected or pre-existing file!).
            if intent_installed_by_this_run and not portfile_swapped and not retain_export_intent:
                try:
                    if export_intent_path is not None and os.path.lexists(export_intent_path) and not os.path.islink(export_intent_path):
                        cur_ist = os.lstat(export_intent_path)
                        if installed_intent_dev_ino is not None and (cur_ist.st_dev, cur_ist.st_ino) == installed_intent_dev_ino:
                            export_intent_path.unlink(missing_ok=True)
                except OSError:
                    pass
            elif portfile_swapped or retain_export_intent:
                preserve_tmp_tar = True
                preserve_tar_backup = True
            raise
        finally:
            if tmp_tar is not None and not preserve_tmp_tar and os.path.exists(tmp_tar):
                try:
                    os.unlink(tmp_tar)
                except OSError:
                    pass
            if ptmp is not None and os.path.exists(ptmp):
                try:
                    os.unlink(ptmp)
                except OSError:
                    pass
            if tar_backup is not None and not preserve_tar_backup and os.path.exists(tar_backup):
                try:
                    os.unlink(tar_backup)
                except OSError:
                    pass
            for sig, handler in prev_handlers.items():
                signal.signal(sig, handler)

        if deferred_sig:
            raise SystemExit(128 + deferred_sig[0])

        print("")
        print(f"✅ Created: {final_tarball}")
        print(f"   Size: {size} bytes")
        print("")
        print("📋 Checksums:")
        print(f"   sha256  {sha256}")
        print(f"   rmd160  {rmd160}")
        print(f"   size    {size}")
        if portfile.is_file():
            print("  ✅ macports/Portfile updated")
    finally:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
PYEOF
