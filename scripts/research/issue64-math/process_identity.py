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


def read_trace_text_raw(trace_path) -> str:
    """B28-55: Read raw trace bytes and decode UTF-8 WITHOUT Python universal newline translation
    so bare CR (`\\r`) progress updates or split CRLF writes are never converted into synthetic LF!"""
    return trace_path.read_bytes().decode('utf-8', errors='replace')


def split_physical_lines(trace: str, *, allow_partial_trailing: bool = False) -> list[str]:
    """B26-28: Frame native records strictly on physical LF delimiters (matching main.swift),
    NEVER Python `str.splitlines()` (which splits on \\x0b, \\x0c, \\x1c-\\x1e, \\x85, U+2028/2029!).
    Strip at most one trailing CR per line, and optionally defer an unterminated final fragment
    while sampling an active log."""
    if not trace:
        return []
    parts = trace.split('\n')
    if trace.endswith('\n'):
        parts = parts[:-1]
    elif allow_partial_trailing:
        parts = parts[:-1]
    return [line[:-1] if line.endswith('\r') else line for line in parts]


def extract_memphase_lines(trace: str, *, allow_partial_trailing: bool = False) -> list[str]:
    """B27-50: Share strict physical LF framing and exact emitted phase prefix (`JS: MEMPHASE ` or
    bare line-start `MEMPHASE `) between monitor-memory.py and profile-footprint.py so arbitrary
    diagnostics mentioning `MEMPHASE ` mid-line or partial trailing writes are ignored."""
    out: list[str] = []
    for line in split_physical_lines(trace, allow_partial_trailing=allow_partial_trailing):
        if line.startswith('JS: MEMPHASE ') or line.startswith('MEMPHASE '):
            out.append(line)
    return out


def extract_memphase_records(trace: str, *, allow_partial_trailing: bool = False) -> list[tuple[str, object, str]]:
    """Parse strictly framed, exact-prefix MEMPHASE lines into `(phase_name, parsed_json, raw_json)`."""
    import json as _json
    records: list[tuple[str, object, str]] = []
    for line in extract_memphase_lines(trace, allow_partial_trailing=allow_partial_trailing):
        rest = line[len('JS: MEMPHASE '):] if line.startswith('JS: MEMPHASE ') else line[len('MEMPHASE '):]
        parts = rest.strip().split(' ', 1)
        if not parts or not parts[0]:
            continue
        phase_name = parts[0]
        raw_payload = parts[1] if len(parts) > 1 else ''
        payload = None
        if raw_payload:
            try:
                payload = _json.loads(raw_payload.strip())
            except ValueError:
                payload = None
        records.append((phase_name, payload, raw_payload))
    return records


def web_content_pid(trace: str, *, allow_partial_trailing: bool = False) -> int | None:
    values = set()
    for line in split_physical_lines(trace, allow_partial_trailing=allow_partial_trailing):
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
