#!/usr/bin/env python3
"""Validate extracted codesign XML entitlements plist from stdin with strict Python type equality."""
import plistlib
import sys


EXPECTED_MAP = {
    "FluxMarkdown.app": {
        "com.apple.security.files.user-selected.read-only": True,
        "com.apple.security.network.client": True,
        "com.apple.security.cs.allow-jit": True,
        "com.apple.security.print": True,
        "com.apple.security.files.downloads.read-write": True,
    },
    "MarkdownPreview.appex": {
        "com.apple.security.app-sandbox": True,
        "com.apple.security.files.user-selected.read-only": True,
        "com.apple.security.files.bookmarks.document-scope": True,
        "com.apple.security.temporary-exception.files.home-relative-path.read-only": ["/"],
        "com.apple.security.temporary-exception.files.home-relative-path.read-write": [
            "/Library/Application Support/FluxMarkdown/Telemetry/",
        ],
        "com.apple.security.network.client": True,
        "com.apple.security.cs.allow-jit": True,
        "com.apple.security.print": True,
        "com.apple.security.files.downloads.read-only": True,
    },
    "FluxMarkdownSearchLauncher.xpc": {
        "com.apple.security.app-sandbox": True,
        "com.apple.security.files.user-selected.read-only": True,
        "com.apple.security.network.client": True,
        "com.apple.security.temporary-exception.files.home-relative-path.read-write": [
            "/Library/Application Support/FluxMarkdown/Telemetry/",
            "/Library/Application Support/FluxMarkdown/FeedbackTransfers/",
        ],
    },
}


def strict_equal(left, right) -> bool:
    """Compare values with exact Python type equality (e.g., 1 is NOT True)."""
    if type(left) is not type(right):
        return False
    if isinstance(left, dict):
        if set(left.keys()) != set(right.keys()):
            return False
        return all(strict_equal(left[k], right[k]) for k in left)
    if isinstance(left, list):
        if len(left) != len(right):
            return False
        return all(strict_equal(a, b) for a, b in zip(left, right))
    return left == right


def main(argv=None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 2:
        sys.stderr.write("Usage: verify-entitlements-plist.py <role> <arch>\n")
        return 2
    role, arch = args
    if role not in EXPECTED_MAP:
        sys.stderr.write(f"Unknown release entitlement role: {role!r}\n")
        return 2

    raw = sys.stdin.buffer.read()
    if not raw.strip():
        sys.stderr.write(f"{role} ({arch}): empty entitlements plist\n")
        return 1

    try:
        entitlements = plistlib.loads(raw)
    except Exception as exc:
        sys.stderr.write(f"{role} ({arch}): invalid entitlements plist: {exc}\n")
        return 1

    if not isinstance(entitlements, dict):
        sys.stderr.write(f"{role} ({arch}): entitlements root is not a dictionary\n")
        return 1

    expected = EXPECTED_MAP[role]
    if not strict_equal(entitlements, expected):
        missing = sorted(set(expected) - set(entitlements))
        extra = sorted(set(entitlements) - set(expected))
        changed = {
            k: (
                f"{expected[k]!r} ({type(expected[k]).__name__})",
                f"{entitlements[k]!r} ({type(entitlements[k]).__name__})",
            )
            for k in sorted(set(expected) & set(entitlements))
            if not strict_equal(expected[k], entitlements[k])
        }
        sys.stderr.write(
            f"{role} ({arch}) release entitlements differ from audited policy: "
            f"missing={missing} extra={extra} changed={changed}\n"
        )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
