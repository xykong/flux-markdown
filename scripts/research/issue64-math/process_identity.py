"""Read only native PID markers emitted by the owned diagnostic WKWebView and normalize process identity."""
from __future__ import annotations

import os
import re
import subprocess


def format_js_diagnostic(body: str) -> str:
    """B25-48: Mirror main.swift single-line JS diagnostic escaping so multiline JS payloads
    can never inject a bare column-0 PROBE_WEB_CONTENT_PID line."""
    escaped = (
        str(body)
        .replace('\\', '\\\\')
        .replace('\r', '\\r')
        .replace('\n', '\\n')
        .replace('\u2028', '\\u2028')
        .replace('\u2029', '\\u2029')
    )
    return f'JS: {escaped}\n'


def web_content_pid(trace: str) -> int | None:
    values = set()
    for line in trace.splitlines():
        if not line.startswith('PROBE_WEB_CONTENT_PID '):
            continue
        match = re.fullmatch(r'PROBE_WEB_CONTENT_PID ([1-9][0-9]*)', line)
        if not match:
            raise ValueError('Invalid native WebContent identity')
        values.add(int(match.group(1)))
    if len(values) > 1:
        raise ValueError('WebContent identity changed during measurement')
    return next(iter(values), None)


def normalize_lstart(raw: str | None) -> str:
    """Canonicalize ps lstart output (collapses single-digit day double spaces, B7-27)."""
    if not raw:
        return ''
    return ' '.join(str(raw).split())


def process_lstart(pid: int, timeout: float = 5.0) -> str | None:
    """Read normalized LC_ALL=C lstart for a single PID with a hard timeout, or None if unavailable (B8-16)."""
    try:
        out = subprocess.check_output(
            ['ps', '-p', str(pid), '-o', 'lstart='],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            env=dict(os.environ, LC_ALL='C'),
        )
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None
    norm = normalize_lstart(out)
    return norm or None


def process_ppid(pid: int, timeout: float = 5.0) -> int | None:
    """Read numeric parent PID for a single PID with a hard timeout, or None if unavailable (B8-16)."""
    try:
        out = subprocess.check_output(
            ['ps', '-p', str(pid), '-o', 'ppid='],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            env=dict(os.environ, LC_ALL='C'),
        ).strip()
        return int(out) if out else None
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None
