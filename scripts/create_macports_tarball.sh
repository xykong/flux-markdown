#!/bin/bash
# Creates a MacPorts-compatible source tarball for flux-markdown.
#
# What's included vs. the default GitHub source tarball:
#   - web-renderer/dist    (pre-built; MacPorts sandbox has no npm)
#   - FluxMarkdown.xcodeproj (pre-generated; MacPorts has no xcodegen)
#   - Sparkle AND the Sparkle-dependent MarkdownTests target are REMOVED from
#     project.yml + Swift sources (MacPorts manages updates)
#
# Usage: ./scripts/create_macports_tarball.sh [VERSION]
#   VERSION defaults to the content of .version

set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$SCRIPT_DIR/.."
cd "$PROJECT_ROOT"

VERSION="${1:-$(tr -d '[:space:]' < .version)}"
TARBALL_NAME="FluxMarkdown-${VERSION}-macports-source.tar.gz"
OUTPUT_DIR="build/artifacts"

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

# ── 1. Prepare invocation-unique isolated staging directory from exact git tag ──
echo "📂 Preparing isolated staging directory from tag v${VERSION}..."
STAGING_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/flux-macports-staging.XXXXXX")
STAGING_DIR="$STAGING_ROOT/FluxMarkdown-${VERSION}"
mkdir -p "$STAGING_DIR"
trap 'rm -rf "$STAGING_ROOT"' EXIT

# Extract ONLY the exact git tag so working-tree edits or untracked public/ assets never leak in.
git archive "refs/tags/v$VERSION" | tar -x -C "$STAGING_DIR"

# ── 2. Build web-renderer inside isolated tag staging using its lockfile ─────
echo "🔨 Building web-renderer inside isolated tag staging..."
(
    cd "$STAGING_DIR/web-renderer"
    npm ci --no-audit --no-fund --loglevel=warn
    npm run build
    rm -rf node_modules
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

content = re.sub(
    r'[ \t]*CommandGroup\(after: \.appInfo\) \{\s*\n[ \t]*CheckForUpdatesView\(updaterController: appDelegate\.updaterController\)\s*\n[ \t]*\}\s*\n',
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

python3 - "$STAGED_TARBALL" "$TARBALL_PATH" "$VERSION" "$PORTFILE" <<'PYEOF'
import fcntl
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

staged_tarball = Path(sys.argv[1])
final_tarball = Path(sys.argv[2])
version = sys.argv[3]
portfile = Path(sys.argv[4])

final_tarball.parent.mkdir(parents=True, exist_ok=True)
lock_path = final_tarball.parent / ".macports-export.lock"

with open(lock_path, "w", encoding="utf-8") as lock_file:
    fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
    try:
        # Compute ALL digests on the staged tarball BEFORE touching the final tarball or Portfile (P2-11).
        data = staged_tarball.read_bytes()
        sha256 = hashlib.sha256(data).hexdigest()
        size = len(data)
        rmd_proc = subprocess.run(["openssl", "dgst", "-rmd160", str(staged_tarball)], capture_output=True, text=True, check=True)
        rmd160 = rmd_proc.stdout.strip().split()[-1]
        if not re.fullmatch(r"[0-9a-f]{40}", rmd160):
            sys.exit(f"❌ Unexpected rmd160 digest from openssl: {rmd160!r}")

        # Prepare and verify updated Portfile in memory + temp file BEFORE replacing final tarball (P2-11).
        ptmp = None
        if portfile.is_file():
            orig_pf = portfile.read_text(encoding="utf-8")
            text = orig_pf
            checks = [
                ("github.setup", r"^([ \t]*github\.setup[ \t]+xykong[ \t]+flux-markdown[ \t]+)\S+([ \t]+v\b)", rf"\g<1>{version}\g<2>"),
                ("rmd160", r"(\brmd160[ \t]+)[0-9a-f]+", rf"\g<1>{rmd160}"),
                ("sha256", r"(\bsha256[ \t]+)[0-9a-f]+", rf"\g<1>{sha256}"),
                ("size", r"(\bsize[ \t]+)[0-9]+", rf"\g<1>{size}"),
            ]
            for field_name, pattern, repl in checks:
                text, count = re.subn(pattern, repl, text, flags=re.M)
                if count != 1:
                    sys.exit(f"❌ macports/Portfile expected exactly 1 replacement for {field_name} (got {count}); aborting before replacing tarball")
            # Readback check on rendered Portfile text.
            if not (
                re.search(rf"^\s*github\.setup\s+xykong\s+flux-markdown\s+{re.escape(version)}\s+v\b", text, re.M)
                and re.search(rf"\brmd160\s+{rmd160}\b", text)
                and re.search(rf"\bsha256\s+{sha256}\b", text)
                and re.search(rf"\bsize\s+{size}\b", text)
            ):
                sys.exit("❌ Rendered macports/Portfile failed post-substitution verification")
            pfd, ptmp = tempfile.mkstemp(prefix=".Portfile.", suffix=".tmp", dir=str(portfile.parent))
            try:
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

        # Stage final tarball copy in destination directory, keep rollback backup of existing tarball, then swap both.
        fd, tmp_tar = tempfile.mkstemp(prefix=f".{final_tarball.name}.", suffix=".tmp", dir=str(final_tarball.parent))
        os.close(fd)
        tar_backup = None
        tar_replaced = False
        try:
            shutil.copyfile(staged_tarball, tmp_tar)
            with open(tmp_tar, "rb") as tf:
                os.fsync(tf.fileno())
            if final_tarball.is_file():
                bfd, tar_backup = tempfile.mkstemp(prefix=f".{final_tarball.name}.bak.", dir=str(final_tarball.parent))
                os.close(bfd)
                shutil.copyfile(final_tarball, tar_backup)
            os.replace(tmp_tar, final_tarball)
            tmp_tar = None
            tar_replaced = True
            if ptmp is not None:
                os.replace(ptmp, portfile)
                ptmp = None
        except BaseException:
            if tar_replaced and tar_backup is not None and os.path.exists(tar_backup):
                try:
                    os.replace(tar_backup, final_tarball)
                    tar_backup = None
                except OSError:
                    pass
            raise
        finally:
            for leftover in (tmp_tar, ptmp, tar_backup):
                if leftover is not None and os.path.exists(leftover):
                    try:
                        os.unlink(leftover)
                    except OSError:
                        pass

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
