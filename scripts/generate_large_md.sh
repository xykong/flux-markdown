#!/bin/bash
# Generate a large markdown file (> 2 MiB preview read limit) safely without
# clobbering existing files or masking write errors (B8-20).
set -euo pipefail

FORCE=0
OUTPUT_PATH="large_test.md"
OUTPUT_PATH_SET=0
LINE_COUNT="${FLUX_LARGE_MD_LINES:-100000}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --force)
            FORCE=1
            shift
            ;;
        -h|--help)
            echo "Usage: $0 [--force] [output_path]"
            exit 0
            ;;
        --)
            shift
            while [ "$#" -gt 0 ]; do
                if [ "$OUTPUT_PATH_SET" -ne 0 ]; then
                    echo "❌ Unexpected extra operand: $1 (expected at most one output_path)" >&2
                    exit 2
                fi
                OUTPUT_PATH="$1"
                OUTPUT_PATH_SET=1
                shift
            done
            ;;
        -*)
            echo "❌ Unknown option: $1" >&2
            exit 2
            ;;
        *)
            if [ "$OUTPUT_PATH_SET" -ne 0 ]; then
                echo "❌ Unexpected extra operand: $1 (expected at most one output_path)" >&2
                exit 2
            fi
            OUTPUT_PATH="$1"
            OUTPUT_PATH_SET=1
            shift
            ;;
    esac
done

if ! [[ "$LINE_COUNT" =~ ^[0-9]+$ ]] || [ "$LINE_COUNT" -lt 1 ]; then
    echo "❌ Invalid FLUX_LARGE_MD_LINES value: $LINE_COUNT" >&2
    exit 2
fi

python3 - "$OUTPUT_PATH" "$FORCE" "$LINE_COUNT" <<'PY_GEN'
import os
import sys
import tempfile
from pathlib import Path

output_path = Path(sys.argv[1])
force = sys.argv[2] == "1"
line_count = int(sys.argv[3])
min_bytes = 2 * 1024 * 1024 + 1  # Strictly exceeds 2 MiB Quick Look preview read limit

if not force and (output_path.exists() or output_path.is_symlink()):
    sys.stderr.write(f"❌ Refusing to overwrite existing path (pass --force to replace): {output_path}\n")
    raise SystemExit(1)

output_path.parent.mkdir(parents=True, exist_ok=True)
header = b"# Large File Test\n"
chunk_lines = []

def write_all(fh):
    fh.write(header)
    for start in range(1, line_count + 1, 2000):
        end = min(start + 2000, line_count + 1)
        block = "".join(
            f"This is line {i} of the large markdown file to test performance truncation. **Bold text** and *italic text*.\n"
            for i in range(start, end)
        ).encode("utf-8")
        fh.write(block)
    fh.flush()
    os.fsync(fh.fileno())

# Always stage into a private temporary file, fsync, and verify minimum byte size BEFORE
# publishing to output_path so undersized generations NEVER clobber an existing file or leave
# behind a partial/undersized target (B9-25).
fd, tmp_name = tempfile.mkstemp(prefix=".large-md-", suffix=".tmp", dir=str(output_path.parent))
published = False
try:
    with os.fdopen(fd, "wb") as fh:
        write_all(fh)
        fh.flush()
        os.fsync(fh.fileno())
        final_size = os.fstat(fh.fileno()).st_size
    if final_size < min_bytes:
        sys.stderr.write(
            f"❌ Generated file {output_path} is only {final_size} bytes (expected >= {min_bytes} bytes to exceed 2 MiB preview limit)\n"
        )
        raise SystemExit(1)
    os.chmod(tmp_name, 0o644)
    if force:
        os.replace(tmp_name, output_path)
        published = True
    else:
        try:
            # Atomic non-overwriting publish via hard-link + unlink of temp name.
            os.link(tmp_name, output_path)
            published = True
        except FileExistsError:
            sys.stderr.write(f"❌ Refusing to overwrite existing path (pass --force to replace): {output_path}\n")
            raise SystemExit(1)
        finally:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
    _dfd_gen = os.open(str(output_path.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(_dfd_gen)
    finally:
        os.close(_dfd_gen)
finally:
    if not published:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass

print(f"DONE {output_path.resolve()} ({final_size} bytes)")
PY_GEN
