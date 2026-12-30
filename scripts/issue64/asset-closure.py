"""Verify emitted HTML entry, Vite module graph, license attributions, and optional Quick Look bundle stripping."""
from __future__ import annotations

import argparse
import hashlib
import html as _html_mod
import json
import os
import re
import stat
import sys
from pathlib import Path
from urllib.parse import urljoin, urlsplit

HOST_ONLY_TYPST_PATTERNS = [
    re.compile(r'^assets/typst_ts_.*_bg-.*\.wasm$'),
    re.compile(r'^assets/NewCM.*\.otf$'),
    re.compile(r'^assets/typst-native-.*\.js$'),
    re.compile(r'^assets/wasm-pack-shim-.*\.js$'),
]

# Mandatory license notices tied to the packaged MathJax and NewComputerModern engines/fonts.
# Deleting any of these in source must fail closure verification rather than silently shrinking the inventory.
MANDATORY_LICENSES = {
    'MathJax-Apache-2.0.txt',
    'MathJax-NOTICE.txt',
    'NewComputerModern-NOTICE.txt',
    'NewComputerModern.txt',
}

# B21-28: Independent pinned inventory of all 40 upstream `@mathjax/mathjax-newcm-font` dynamic
# SVG glyph modules so a shrunk source inventory cannot silently pass static or native closure!
MANDATORY_MATHJAX_GLYPH_MODULES = frozenset({
    'PUA.js',
    'accents-b-i.js',
    'accents.js',
    'arabic.js',
    'arrows.js',
    'braille-d.js',
    'braille.js',
    'calligraphic.js',
    'cherokee.js',
    'cyrillic-ss.js',
    'cyrillic.js',
    'devanagari.js',
    'double-struck.js',
    'fraktur.js',
    'greek-ss.js',
    'greek.js',
    'hebrew.js',
    'latin-b.js',
    'latin-bi.js',
    'latin-i.js',
    'latin.js',
    'marrows.js',
    'math.js',
    'monospace-ex.js',
    'monospace-l.js',
    'monospace.js',
    'mshapes.js',
    'phonetics-ss.js',
    'phonetics.js',
    'sans-serif-b.js',
    'sans-serif-bi.js',
    'sans-serif-ex.js',
    'sans-serif-i.js',
    'sans-serif-r.js',
    'sans-serif.js',
    'script.js',
    'shapes.js',
    'symbols-b-i.js',
    'symbols.js',
    'variants.js',
})


_SYNTHETIC_ORIGIN = 'https://flux-bundle.local'
_SYNTHETIC_BASE = _SYNTHETIC_ORIGIN + '/index.html'


_URL_C0_AND_SPACE = ''.join(chr(c) for c in range(0x21))


def _strip_url_c0_and_space(value: str) -> str:
    """B29-16: Strip ONLY WHATWG URL-standard ASCII C0 controls and U+0020 SPACE (0x00..0x20),
    never stripping significant Unicode characters such as U+00A0 (`&nbsp;`)."""
    return (value or '').strip(_URL_C0_AND_SPACE)


def _normalize_rel(ref: str, *, base_url: str = _SYNTHETIC_BASE) -> str:
    raw = _strip_url_c0_and_space(ref)
    if not raw:
        return ''
    # B22-51: Reject protocol-relative references (`//host/...`) and external/non-local schemes BEFORE resolution!
    if raw.startswith('//'):
        raise ValueError(f'Protocol-relative reference with external authority is not allowed in index.html: {ref}')
    parsed_raw = urlsplit(raw)
    if parsed_raw.scheme:
        raise ValueError(f'Unexpected external or scheme-qualified reference in index.html: {ref}')
    resolved = urlsplit(urljoin(base_url, raw))
    if resolved.scheme != 'https' or resolved.netloc != 'flux-bundle.local':
        raise ValueError(f'Reference escapes local bundle origin in index.html: {ref} -> {resolved.geturl()}')
    clean = resolved.path.lstrip('/')
    if not clean or clean.startswith('..') or '/../' in f'/{clean}/':
        raise ValueError(f'Escaping relative reference in index.html: {ref}')
    return clean


def _url_path_to_fs_rel(url_rel: str) -> str:
    """B27-28: Decode percent-encoding ONCE at the filesystem lookup boundary (matching
    RendererBundleSchemeHandler.swift) without re-parsing decoded `#`/`?` as URL syntax, and
    re-validate path safety components against traversal or NUL injection."""
    from urllib.parse import unquote
    decoded = unquote(url_rel)
    if not decoded or '\x00' in decoded or decoded.startswith('/'):
        raise ValueError(f'Invalid decoded bundle path from URL reference: {url_rel!r}')
    parts = decoded.split('/')
    if any(p in ('', '.', '..') for p in parts):
        raise ValueError(f'Escaping or invalid decoded bundle path from URL reference: {url_rel!r} -> {decoded!r}')
    return '/'.join(parts)


_HTML_ASCII_WS = ' \t\n\f\r'


def _strip_html_ascii_ws(value: str) -> str:
    """B28-39: Strip ONLY HTML ASCII whitespace (U+0009, U+000A, U+000C, U+000D, U+0020),
    never Unicode whitespace such as U+00A0 (&nbsp;)."""
    return (value or '').strip(_HTML_ASCII_WS)


def _split_html_ascii_ws(value: str) -> list[str]:
    stripped = _strip_html_ascii_ws(value)
    if not stripped:
        return []
    return [tok for tok in re.split(r'[ \t\n\f\r]+', stripped) if tok]


def _normalize_fs_rel(fs_rel: str) -> str:
    """B28-42: Preserve literal decoded filesystem characters (including trailing spaces from %20)
    through lookup and hashing without calling .strip()."""
    raw = fs_rel or ''
    while raw.startswith('./'):
        raw = raw[2:]
    if not raw or '\x00' in raw or raw.startswith('/'):
        raise ValueError(f'Invalid bundle filesystem path: {fs_rel!r}')
    parts = raw.split('/')
    if any(p in ('', '.', '..') for p in parts):
        raise ValueError(f'Escaping or invalid bundle filesystem path: {fs_rel!r}')
    return '/'.join(parts)


def _parse_html_srcset(value: str) -> list[str]:
    """R46 F-26: Parse HTML5 srcset image candidate strings into URL tokens (handling commas inside
    unspaced URLs and stripping optional width/density descriptors such as `480w` or `2x`)."""
    urls: list[str] = []
    s = value or ''
    n = len(s)
    i = 0
    while i < n:
        while i < n and s[i] in _HTML_ASCII_WS + ',':
            i += 1
        if i >= n:
            break
        start = i
        while i < n and s[i] not in _HTML_ASCII_WS:
            i += 1
        url_tok = s[start:i]
        if url_tok.endswith(','):
            url_tok = url_tok.rstrip(',')
            if url_tok:
                urls.append(url_tok)
            continue
        if url_tok:
            urls.append(url_tok)
        paren_depth = 0
        while i < n:
            ch = s[i]
            if ch == '(':
                paren_depth += 1
            elif ch == ')' and paren_depth > 0:
                paren_depth -= 1
            elif ch == ',' and paren_depth == 0:
                i += 1
                break
            i += 1
    return urls


def _evaluate_screen_media_query(media_raw: str) -> tuple[bool, str | None]:
    """B24-29, B25-37, B27-29 & B28-38: Evaluate CSS media query lists against the target screen
    renderer environment space (screen, width in [320px, 1280px], prefers-color-scheme in {light,
    dark}, color, hover: hover, pointer: fine) by intersecting all constraints within each clause
    BEFORE applying `not` or taking the union across comma-separated alternatives. Empty entries
    inside a non-empty comma list, `only` without a media type, and ungrouped condition-only
    negations such as `not (color) and (monochrome)` are invalid (`not all`) per CSS MQ4."""
    # B28-39: Collapse ONLY CSS/HTML ASCII whitespace, preserving non-ASCII chars like U+00A0!
    cleaned = ' '.join(_split_html_ascii_ws(media_raw.lower()))
    if not cleaned:
        return True, None
    depth = 0
    for ch in cleaned:
        if ch == '(':
            depth += 1
        elif ch == ')':
            depth -= 1
            if depth < 0:
                return False, f'Malformed media query (unbalanced parentheses): {media_raw!r}'
    if depth != 0:
        return False, f'Malformed media query (unclosed parentheses): {media_raw!r}'

    # B27-29: Preserve empty comma-separated items (e.g. `,,`) as invalid queries (`not all`)
    # instead of silently dropping them and returning `(True, None)`!
    parts = [p.strip() for p in cleaned.split(',')]

    screen_min_w = 320.0
    screen_max_w = 1280.0

    def parse_feature(expr: str):
        inner = expr.strip()
        if inner.startswith('(') and inner.endswith(')'):
            inner = inner[1:-1].strip()
        # B26-23: Tokenize feature name, optional colon, and value cleanly so minified queries
        # like `(hover:hover)` / `(prefers-color-scheme:dark)` are accepted while unitless
        # nonzero widths like `(min-width:600)` and spaced units like `(min-width: 600 px)` are rejected!
        if ':' not in inner:
            if inner == 'color':
                return ('bool', True)
            if inner == 'monochrome':
                return ('bool', False)
            return None
        feat_name, feat_val = inner.split(':', 1)
        feat_name = feat_name.strip()
        feat_val = feat_val.strip()
        if feat_name == 'hover' and feat_val == 'hover':
            return ('bool', True)
        if feat_name == 'pointer' and feat_val == 'fine':
            return ('bool', True)
        if feat_name == 'prefers-color-scheme' and feat_val == 'light':
            return ('scheme', {'light'})
        if feat_name == 'prefers-color-scheme' and feat_val == 'dark':
            return ('scheme', {'dark'})
        if feat_name in ('min-width', 'max-width'):
            m_len = re.fullmatch(r'([0-9]+(?:\.[0-9]+)?|\.[0-9]+)(px|em|rem)?', feat_val)
            if not m_len:
                return None
            val = float(m_len.group(1))
            unit = m_len.group(2)
            # CSS Values & Units: unitless lengths are valid ONLY for zero! Nonzero lengths MUST
            # carry an immediately attached dimension unit (no whitespace between number and unit).
            if unit is None:
                if val != 0.0:
                    return None
                px = 0.0
            else:
                px = val * (16.0 if unit in ('em', 'rem') else 1.0)
            return ('min_w' if feat_name == 'min-width' else 'max_w', px)
        return None

    unsupported: list[str] = []
    for part in parts:
        # B27-29: Empty entry in a non-empty comma list is invalid -> evaluates to `not all` (False).
        if not part:
            continue
        negated = False
        had_only = False
        q = part
        if q.startswith('not '):
            negated = True
            q = q[4:].strip()
        elif q == 'only' or q.startswith('only '):
            had_only = True
            q = q[4:].strip()
        tokens: list[str] = []
        buf: list[str] = []
        pdepth = 0
        i = 0
        while i < len(q):
            ch = q[i]
            if ch == '(':
                pdepth += 1
                buf.append(ch)
                i += 1
            elif ch == ')':
                pdepth -= 1
                buf.append(ch)
                i += 1
            elif pdepth == 0 and q[i:i + 5] == ' and ':
                tokens.append(''.join(buf).strip())
                buf = []
                i += 5
            else:
                buf.append(ch)
                i += 1
        if buf:
            tokens.append(''.join(buf).strip())
        if not tokens:
            if had_only:
                # `only` with no media type is invalid -> `not all` (False).
                continue
            unsupported.append(part)
            continue
        # B27-29: CSS MQ4 requires a <media-type> immediately after `only` (e.g. `only (color)` is invalid!).
        if had_only and (tokens[0].startswith('(') or not tokens[0]):
            continue
        # B28-38: Per CSS MQ4, condition-only `<media-not>` (`not (<cond>)`) takes exactly ONE
        # parenthesized condition; an ungrouped continuation like `not (color) and (monochrome)` is
        # invalid (`not all`), unlike typed `not print and (color)`!
        if negated and tokens[0].startswith('(') and len(tokens) > 1:
            continue

        type_ok = True
        other_ok = True
        req_min_w = 0.0
        req_max_w = float('inf')
        req_schemes = {'light', 'dark'}
        clause_unknown = False
        for idx, tok in enumerate(tokens):
            if idx == 0 and not tok.startswith('('):
                if tok in ('all', 'screen'):
                    type_ok = True
                elif tok in ('print', 'speech', 'tty', 'tv', 'projection', 'handheld', 'braille', 'embossed', 'aural'):
                    type_ok = False
                else:
                    clause_unknown = True
                    break
            elif tok.startswith('(') and tok.endswith(')'):
                parsed = parse_feature(tok)
                if parsed is None:
                    clause_unknown = True
                    break
                kind, val = parsed
                if kind == 'bool':
                    other_ok = other_ok and val
                elif kind == 'scheme':
                    req_schemes = req_schemes & val
                elif kind == 'min_w':
                    req_min_w = max(req_min_w, val)
                elif kind == 'max_w':
                    req_max_w = min(req_max_w, val)
            else:
                clause_unknown = True
                break
        if clause_unknown:
            unsupported.append(part)
            continue

        if not negated:
            # Does there exist at least one screen environment (w in [320, 1280], scheme in {light, dark})
            # satisfying ALL intersected constraints in this clause?
            lo = max(screen_min_w, req_min_w)
            hi = min(screen_max_w, req_max_w)
            matched = type_ok and other_ok and (lo <= hi) and bool(req_schemes)
        else:
            # `not C` matches at least one screen environment iff C does NOT cover the ENTIRE screen
            # environment space [320, 1280] x {light, dark}!
            covers_all_screen = (
                type_ok
                and other_ok
                and (req_min_w <= screen_min_w)
                and (req_max_w >= screen_max_w)
                and (req_schemes == {'light', 'dark'})
            )
            matched = not covers_all_screen
        if matched:
            return True, None
    if unsupported:
        return False, f'Unsupported stylesheet media query expression(s): {unsupported!r}'
    return False, None


def _decode_css_escapes(text: str) -> str:
    """Decode CSS backslash escapes inside strings or unquoted URLs."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        if text[i] == '\\' and i + 1 < n:
            if text[i + 1] == '\n':
                i += 2
                continue
            if text[i + 1] == '\r':
                i += 3 if (i + 2 < n and text[i + 2] == '\n') else 2
                continue
            m_hex = re.match(r'[0-9a-fA-F]{1,6}[ \t\r\n\f]?', text[i + 1:])
            if m_hex:
                code = int(m_hex.group(0).strip(), 16)
                out.append(chr(code) if 0 < code <= 0x10FFFF else '\ufffd')
                i += 1 + len(m_hex.group(0))
                continue
            out.append(text[i + 1])
            i += 2
            continue
        out.append(text[i])
        i += 1
    return ''.join(out)


def _extract_css_local_dependencies(css_text: str, *, allow_imports: bool = True) -> tuple[list[str], list[str]]:
    """B24-28, B25-36, B26-24: Tokenize emitted CSS outside comments and string literals,
    decoding CSS backslash & hex escapes (including hex whitespace terminators) while tokenizing
    at-keywords, function names, and unquoted URL values so `@\\69mport`, `u\\72l(...)`, and
    `url(\\66 ont.woff2)` are all resolved accurately while `content:"url(ghost.svg)"` stays ignored."""
    n = len(css_text)

    def _is_local_ref(raw: str, *, already_decoded: bool = False) -> str | None:
        # B28-41: Decode CSS escapes ONCE (skipping re-decode for unquoted URLs already decoded
        # during tokenization) and trim ONLY CSS ASCII whitespace!
        decoded = raw if already_decoded else _decode_css_escapes(raw)
        ref = decoded.strip(' \t\r\n\f')
        if not ref or ref.startswith('#') or ref.startswith('//'):
            return None
        parsed = urlsplit(ref)
        if parsed.scheme:
            return None
        return ref

    def _skip_ws_and_comments(pos: int) -> int:
        while pos < n:
            if css_text[pos] in ' \t\r\n\f':
                pos += 1
            elif pos + 1 < n and css_text[pos] == '/' and css_text[pos + 1] == '*':
                end = css_text.find('*/', pos + 2)
                pos = n if end < 0 else end + 2
            else:
                break
        return pos

    def _consume_escape(pos: int) -> tuple[str, int]:
        # pos points to '\'
        if pos + 1 >= n:
            return '\ufffd', n
        nxt = css_text[pos + 1]
        if nxt == '\n':
            return '', pos + 2
        if nxt == '\r':
            return '', pos + (3 if (pos + 2 < n and css_text[pos + 2] == '\n') else 2)
        if nxt == '\f':
            return '', pos + 2
        m_hex = re.match(r'[0-9a-fA-F]{1,6}(?:\r\n|[ \t\r\n\f])?', css_text[pos + 1:])
        if m_hex:
            code = int(m_hex.group(0).strip(), 16)
            ch = chr(code) if 0 < code <= 0x10FFFF else '\ufffd'
            return ch, pos + 1 + len(m_hex.group(0))
        return nxt, pos + 2

    def _read_string(pos: int) -> tuple[str, int]:
        quote = css_text[pos]
        pos += 1
        start = pos
        while pos < n:
            ch = css_text[pos]
            if ch == '\\' and pos + 1 < n:
                if css_text[pos + 1] == '\r' and pos + 2 < n and css_text[pos + 2] == '\n':
                    pos += 3
                else:
                    pos += 2
                continue
            if ch == quote:
                return css_text[start:pos], pos + 1
            if ch == '\n':
                return css_text[start:pos], pos
            pos += 1
        return css_text[start:pos], pos

    def _read_url_arg(pos: int) -> tuple[str | None, bool, int]:
        # pos points just after `url(` (or escaped equivalent).
        # Returns (value, already_decoded, next_pos) so unquoted URLs are never escape-decoded twice (B28-41).
        pos = _skip_ws_and_comments(pos)
        if pos >= n:
            return None, False, pos
        if css_text[pos] in ('"', "'"):
            raw, pos = _read_string(pos)
            pos = _skip_ws_and_comments(pos)
            if pos < n and css_text[pos] == ')':
                pos += 1
            return raw, False, pos
        parts: list[str] = []
        while pos < n:
            ch = css_text[pos]
            if ch == '\\':
                decoded_ch, pos = _consume_escape(pos)
                parts.append(decoded_ch)
                continue
            if ch == ')':
                return ''.join(parts).strip(' \t\r\n\f'), True, pos + 1
            if ch in ' \t\r\n\f':
                val = ''.join(parts)
                pos = _skip_ws_and_comments(pos)
                if pos < n and css_text[pos] == ')':
                    pos += 1
                return val, True, pos
            parts.append(ch)
            pos += 1
        return ''.join(parts).strip(' \t\r\n\f'), True, pos

    def _is_ident_char(ch: str) -> bool:
        return ch.isalnum() or ch in ('_', '-') or ord(ch) >= 0x80

    def _is_valid_escape_at(pos: int) -> bool:
        return pos + 1 < n and css_text[pos] == '\\' and css_text[pos + 1] not in ('\n', '\r', '\f')

    def _read_ident_decoded(pos: int) -> tuple[str, int]:
        parts: list[str] = []
        while pos < n:
            ch = css_text[pos]
            if _is_ident_char(ch):
                parts.append(ch)
                pos += 1
            elif _is_valid_escape_at(pos):
                decoded_ch, pos = _consume_escape(pos)
                parts.append(decoded_ch)
            else:
                break
        return ''.join(parts), pos

    def _scan_image_set(pos: int) -> int:
        """B27-30: Extract both string-literal and url(...) image candidates at top level of
        `image-set(...)` / `-webkit-image-set(...)`, ignoring strings inside nested functions
        such as `type("image/webp")`."""
        pdepth = 1
        while pos < n and pdepth > 0:
            c = css_text[pos]
            if c == '/' and pos + 1 < n and css_text[pos + 1] == '*':
                end_c = css_text.find('*/', pos + 2)
                pos = n if end_c < 0 else end_c + 2
                continue
            if c in ('"', "'"):
                raw_str, pos = _read_string(pos)
                if pdepth == 1:
                    local_ref = _is_local_ref(raw_str)
                    if local_ref:
                        urls.append(local_ref)
                continue
            if c == '(':
                pdepth += 1
                pos += 1
                continue
            if c == ')':
                pdepth -= 1
                pos += 1
                continue
            if _is_ident_char(c) or _is_valid_escape_at(pos):
                fn, after_fn = _read_ident_decoded(pos)
                if fn.lower() == 'url' and after_fn < n and css_text[after_fn] == '(':
                    raw_u, already_dec, pos = _read_url_arg(after_fn + 1)
                    if raw_u is not None:
                        local_ref = _is_local_ref(raw_u, already_decoded=already_dec)
                        if local_ref:
                            urls.append(local_ref)
                    continue
                pos = after_fn
                continue
            pos += 1
        return pos

    def _skip_to_stmt_end(pos: int) -> tuple[int, bool]:
        """Advance across a top-level at-rule prelude until `;` (statement) or `{` (block).
        Consumes CSS backslash escapes so escaped braces like `@layer foo\\{bar;` stay a statement (B28-40).
        Returns `(next_pos, hit_block)` without consuming `{`."""
        pdepth = 0
        while pos < n:
            c = css_text[pos]
            if c == '/' and pos + 1 < n and css_text[pos + 1] == '*':
                end_c = css_text.find('*/', pos + 2)
                pos = n if end_c < 0 else end_c + 2
                continue
            if c in ('"', "'"):
                _, pos = _read_string(pos)
                continue
            if _is_valid_escape_at(pos):
                _, pos = _consume_escape(pos)
                continue
            if c == '(':
                pdepth += 1
                pos += 1
                continue
            if c == ')':
                pdepth = max(0, pdepth - 1)
                pos += 1
                continue
            if pdepth == 0 and c == ';':
                return pos + 1, False
            if pdepth == 0 and c == '{':
                return pos, True
            pos += 1
        return pos, False

    imports: list[str] = []
    urls: list[str] = []
    brace_depth = 0
    imports_allowed = allow_imports
    # R61 B-F08: Skip a leading UTF-8 BOM (U+FEFF) so top-level @import rules remain active.
    i = 1 if (n > 0 and css_text[0] == '\ufeff') else 0
    while i < n:
        ch = css_text[i]
        # Skip whitespace
        if ch in ' \t\r\n\f':
            i += 1
            continue
        # Skip comments
        if ch == '/' and i + 1 < n and css_text[i + 1] == '*':
            end = css_text.find('*/', i + 2)
            i = n if end < 0 else end + 2
            continue
        if ch == '{':
            if brace_depth == 0:
                imports_allowed = False
            brace_depth += 1
            i += 1
            continue
        if ch == '}':
            brace_depth = max(0, brace_depth - 1)
            i += 1
            continue
        if ch == ';' and brace_depth == 0:
            i += 1
            continue
        # Skip standalone CSS string literals (e.g. content: "url(ghost.svg)") completely!
        if ch in ('"', "'"):
            if brace_depth == 0:
                imports_allowed = False
            _, i = _read_string(i)
            continue
        # At-rule `@import` (including CSS-escaped `@\69mport`!) — valid ONLY at top level
        # (`brace_depth == 0`) BEFORE any qualified rule or non-@charset/non-statement-@layer rule (B27-47)!
        if ch == '@' and i + 1 < n and (_is_ident_char(css_text[i + 1]) or _is_valid_escape_at(i + 1)):
            kw, after_kw = _read_ident_decoded(i + 1)
            kw_l = kw.lower()
            if kw_l == 'import':
                if brace_depth == 0 and imports_allowed:
                    pos = _skip_ws_and_comments(after_kw)
                    if pos < n and css_text[pos] in ('"', "'"):
                        raw_imp, after_ref = _read_string(pos)
                        local_ref = _is_local_ref(raw_imp)
                        if local_ref:
                            imports.append(local_ref)
                        i, _ = _skip_to_stmt_end(after_ref)
                        continue
                    if pos < n and (_is_ident_char(css_text[pos]) or _is_valid_escape_at(pos)):
                        fn_name, after_fn = _read_ident_decoded(pos)
                        if fn_name.lower() == 'url' and after_fn < n and css_text[after_fn] == '(':
                            raw_imp, already_dec, after_ref = _read_url_arg(after_fn + 1)
                            if raw_imp is not None:
                                local_ref = _is_local_ref(raw_imp, already_decoded=already_dec)
                                if local_ref:
                                    imports.append(local_ref)
                            i, _ = _skip_to_stmt_end(after_ref)
                            continue
                    i, _ = _skip_to_stmt_end(after_kw)
                    continue
                # Discarded @import (inside block or after rules): skip cleanly without requiring the file!
                i, _ = _skip_to_stmt_end(after_kw)
                continue
            if brace_depth == 0:
                if kw_l == 'charset':
                    i, _ = _skip_to_stmt_end(after_kw)
                    continue
                if kw_l == 'layer':
                    next_pos, hit_block = _skip_to_stmt_end(after_kw)
                    if hit_block:
                        imports_allowed = False
                    i = next_pos
                    continue
                imports_allowed = False
            i = after_kw
            continue
        # Identifier / function token `url(...)` or `image-set(...)` (including CSS-escaped forms!)
        if _is_ident_char(ch) or _is_valid_escape_at(i):
            if brace_depth == 0:
                imports_allowed = False
            ident, after_ident = _read_ident_decoded(i)
            ident_l = ident.lower()
            if ident_l == 'url' and after_ident < n and css_text[after_ident] == '(':
                raw_url, already_dec, i = _read_url_arg(after_ident + 1)
                if raw_url is not None:
                    local_ref = _is_local_ref(raw_url, already_decoded=already_dec)
                    if local_ref:
                        urls.append(local_ref)
                continue
            if ident_l in ('image-set', '-webkit-image-set') and after_ident < n and css_text[after_ident] == '(':
                i = _scan_image_set(after_ident + 1)
                continue
            i = after_ident
            continue
        if brace_depth == 0:
            imports_allowed = False
        i += 1
    return imports, urls


_HTML5_ASCII_WS = frozenset('\t\n\f\r ')


class EntryAssetParser:
    """Deterministic HTML5 entry scanner consistent across Python 3.9 through 3.14+ (B25-35, B29-17, B30-12, B31-11, B31-25)."""
    _RESOURCE_ATTRS = frozenset({'type', 'src', 'srcset', 'imagesrcset', 'poster', 'href', 'xlink:href', 'rel', 'media', 'disabled', 'nomodule', 'style'})
    # B32-10: In scripting-enabled HTML5 parsing, <noscript> is a RAWTEXT element (just like
    # <style>/<textarea>/<xmp>/<iframe>/<noembed>/<noframes>), so `</template>` inside `<noscript>`
    # is raw text and MUST NEVER close an enclosing `<template>`!
    _RAWTEXT_AND_RCDATA_ELEMENTS = frozenset(
        {'script', 'style', 'textarea', 'title', 'xmp', 'iframe', 'noembed', 'noframes', 'noscript'}
    )
    _RAWTEXT_END_PATTERNS = {
        tag: re.compile(rf'</{tag}(?:[\t\n\f\r /][^>]*)?>', re.IGNORECASE)
        for tag in _RAWTEXT_AND_RCDATA_ELEMENTS
    }

    def __init__(self):
        self._buf = ''
        self.refs: list[str] = []
        self.image_refs: list[str] = []
        self.module_scripts: list[str] = []
        self.stylesheets: list[str] = []
        self.inline_styles: list[str] = []
        self.inline_style_attrs: list[str] = []
        self.base_href: str | None = None
        self.unclosed_script: bool = False

    def feed(self, data: str) -> None:
        self._buf += data
        self._parse_buffer()

    def close(self) -> None:
        self._parse_buffer()
        if self.unclosed_script:
            raise ValueError('Unclosed <script> element in index.html')

    def _parse_buffer(self) -> None:
        self.refs = []
        self.image_refs = []
        self.module_scripts = []
        self.stylesheets = []
        self.inline_styles = []
        self.inline_style_attrs = []
        self.base_href = None
        self.unclosed_script = False

        html = self._buf
        n = len(html)
        i = 0
        inert_stack: list[str] = []
        svg_depth = 0

        while i < n:
            lt = html.find('<', i)
            if lt < 0:
                break
            i = lt
            if i + 1 >= n:
                break

            # Comments: HTML5 <!-- ... --> / <!-- ... --!> plus abrupt-closing <!--> and <!---> (B34-38)
            if html.startswith('<!--', i):
                if html.startswith('<!-->', i):
                    i += 5
                    continue
                if html.startswith('<!--->', i):
                    i += 6
                    continue
                end_std = html.find('-->', i + 4)
                end_bang = html.find('--!>', i + 4)
                if end_std < 0 and end_bang < 0:
                    break
                if end_bang >= 0 and (end_std < 0 or end_bang < end_std):
                    i = end_bang + 4
                else:
                    i = end_std + 3
                continue

            # Declarations / bogus comments / processing instructions: <!...> or <?...>
            nxt = html[i + 1]
            if nxt in ('!', '?'):
                gt = html.find('>', i + 2)
                if gt < 0:
                    break
                i = gt + 1
                continue

            # End tag: </name ...>
            if nxt == '/':
                j = i + 2
                if j >= n or not ('A' <= html[j] <= 'Z' or 'a' <= html[j] <= 'z'):
                    gt = html.find('>', j)
                    if gt < 0:
                        break
                    i = gt + 1
                    continue
                name_start = j
                while j < n and html[j] not in _HTML5_ASCII_WS and html[j] not in ('/', '>'):
                    j += 1
                close_name = html[name_start:j].lower()
                gt = html.find('>', j)
                if gt < 0:
                    break
                if close_name == 'template' and inert_stack:
                    for idx in range(len(inert_stack) - 1, -1, -1):
                        if inert_stack[idx] == close_name:
                            del inert_stack[idx:]
                            break
                elif not inert_stack and close_name == 'svg' and svg_depth > 0:
                    svg_depth -= 1
                i = gt + 1
                continue

            # Start tag: <name ...>
            j = i + 1
            if not ('A' <= html[j] <= 'Z' or 'a' <= html[j] <= 'z'):
                i = j
                continue
            name_start = j
            while j < n and html[j] not in _HTML5_ASCII_WS and html[j] not in ('/', '>'):
                j += 1
            tag_l = html[name_start:j].lower()

            attrs: list[tuple[str, str | None]] = []
            tag_closed = False
            self_closing = False
            while j < n:
                while j < n and html[j] in _HTML5_ASCII_WS:
                    j += 1
                if j >= n:
                    break
                if html[j] == '>':
                    j += 1
                    tag_closed = True
                    break
                if html[j] == '/':
                    if j + 1 < n and html[j + 1] == '>':
                        j += 2
                        tag_closed = True
                        self_closing = True
                        break
                    j += 1
                    continue
                attr_start = j
                while j < n and html[j] not in _HTML5_ASCII_WS and html[j] not in ('=', '>', '/'):
                    j += 1
                attr_name = html[attr_start:j].lower()
                if not attr_name:
                    j += 1
                    continue
                while j < n and html[j] in _HTML5_ASCII_WS:
                    j += 1
                attr_val: str | None = ''
                if j < n and html[j] == '=':
                    j += 1
                    while j < n and html[j] in _HTML5_ASCII_WS:
                        j += 1
                    if j < n and html[j] in ('"', "'"):
                        quote = html[j]
                        j += 1
                        val_start = j
                        while j < n and html[j] != quote:
                            j += 1
                        attr_val = _html_mod.unescape(html[val_start:j])
                        if j < n and html[j] == quote:
                            j += 1
                    else:
                        val_start = j
                        while j < n and html[j] not in _HTML5_ASCII_WS and html[j] != '>':
                            j += 1
                        attr_val = _html_mod.unescape(html[val_start:j])
                else:
                    attr_val = None
                attrs.append((attr_name, attr_val))

            if not tag_closed:
                # Incomplete start tag at EOF: cannot execute/load; flag if <script.
                if tag_l == 'script':
                    self.unclosed_script = True
                break

            if tag_l == 'plaintext':
                break

            if tag_l == 'template':
                inert_stack.append(tag_l)
                i = j
                continue

            # Raw-text / RCDATA elements (other than script): collect active opening-tag attributes
            # (R46 F-25: including `style="background:url(...)"` on <textarea>, <iframe>, <style>, etc.)
            # BEFORE scanning strictly for the HTML5 end tag, while skipping inert <template> subtrees!
            if tag_l in self._RAWTEXT_AND_RCDATA_ELEMENTS and tag_l != 'script':
                end_m = self._RAWTEXT_END_PATTERNS[tag_l].search(html, j)
                raw_body = html[j:end_m.start()] if end_m else html[j:]
                if not inert_stack:
                    rt_attrs: dict[str, str | None] = {}
                    for k, v in attrs:
                        if k in rt_attrs:
                            if k in self._RESOURCE_ATTRS:
                                raise ValueError(
                                    f'Duplicate resource-relevant attribute {k!r} on <{tag_l}> in index.html'
                                )
                            continue
                        rt_attrs[k] = v
                    rt_style_attr = rt_attrs.get('style')
                    if rt_style_attr and rt_style_attr.strip():
                        self.inline_style_attrs.append(rt_style_attr)
                    # R44 F-15: Collect active inline <style> blocks (never inside <template> inert subtrees!)
                    # so inline @import and url(...) dependencies in index.html undergo full closure verification.
                    if tag_l == 'style':
                        active_style = True
                        if 'disabled' in rt_attrs:
                            active_style = False
                        if active_style and 'type' in rt_attrs:
                            st_type = _strip_html_ascii_ws(rt_attrs.get('type') or '').lower()
                            if st_type and st_type != 'text/css':
                                active_style = False
                        if active_style:
                            st_media = _strip_html_ascii_ws(rt_attrs.get('media') or '')
                            if st_media:
                                matches_screen, unsupported_reason = _evaluate_screen_media_query(st_media)
                                if unsupported_reason is not None:
                                    raise ValueError(
                                        f'Inline <style> has unsupported media query: {unsupported_reason}'
                                    )
                                if not matches_screen:
                                    active_style = False
                        if active_style and raw_body.strip():
                            self.inline_styles.append(raw_body)
                if not end_m:
                    break
                i = end_m.end()
                continue

            if inert_stack:
                if tag_l == 'script':
                    end_m = self._RAWTEXT_END_PATTERNS['script'].search(html, j)
                    if not end_m:
                        break
                    i = end_m.end()
                    continue
                i = j
                continue

            # Active document context: apply HTML5 first-attribute precedence and reject duplicates!
            attr_map: dict[str, str | None] = {}
            for k, v in attrs:
                if k in attr_map:
                    if tag_l in ('script', 'link', 'base', 'img', 'source', 'video', 'image') and k in self._RESOURCE_ATTRS:
                        raise ValueError(
                            f'Duplicate resource-relevant attribute {k!r} on <{tag_l}> in index.html'
                        )
                    continue
                attr_map[k] = v

            if tag_l == 'svg' and not self_closing:
                svg_depth += 1

            # R45 F-12: Collect active HTML style="..." attribute declarations outside inert subtrees
            # so CSS url(...) / image-set(...) dependencies in inline style attributes are verified!
            raw_style_attr = attr_map.get('style')
            if raw_style_attr and raw_style_attr.strip():
                self.inline_style_attrs.append(raw_style_attr)

            if tag_l == 'img':
                # R46 F-26: Collect active local <img> src and srcset candidates for base-aware
                # dependency closure and reference-dist readback!
                if attr_map.get('src'):
                    self.image_refs.append(attr_map['src'])
                if attr_map.get('srcset'):
                    self.image_refs.extend(_parse_html_srcset(attr_map['srcset']))
                i = j
                continue

            if tag_l == 'image':
                # R62 B-F04: Inside active <svg>, <image> resolves href (preferred) or legacy
                # xlink:href; outside <svg>, HTML5 parses <image> as <img> (src/srcset).
                if svg_depth > 0:
                    svg_img_href = attr_map.get('href')
                    if svg_img_href is None or not svg_img_href.strip():
                        svg_img_href = attr_map.get('xlink:href')
                    if svg_img_href:
                        self.image_refs.append(svg_img_href)
                else:
                    if attr_map.get('src'):
                        self.image_refs.append(attr_map['src'])
                    if attr_map.get('srcset'):
                        self.image_refs.extend(_parse_html_srcset(attr_map['srcset']))
                i = j
                continue

            if tag_l == 'source':
                if attr_map.get('src'):
                    self.image_refs.append(attr_map['src'])
                if attr_map.get('srcset'):
                    self.image_refs.extend(_parse_html_srcset(attr_map['srcset']))
                i = j
                continue

            if tag_l == 'video':
                # R61 B-F09: Route active nonempty <video poster="..."> URLs through base-aware
                # image dependency closure while skipping inert <template> subtrees automatically.
                if attr_map.get('poster'):
                    self.image_refs.append(attr_map['poster'])
                i = j
                continue

            if tag_l == 'script':
                # B31-11 & B31-25: Require a valid HTML5 closing `</script>` tag before recording
                # any script resource or module entry, and flag unclosed `<script>` at EOF!
                end_m = self._RAWTEXT_END_PATTERNS['script'].search(html, j)
                if not end_m:
                    self.unclosed_script = True
                    break
                i = end_m.end()
                if attr_map.get('src') and 'nomodule' not in attr_map:
                    src = attr_map['src']
                    self.refs.append(src)
                    if _strip_html_ascii_ws(attr_map.get('type') or '').lower() == 'module':
                        self.module_scripts.append(src)
                continue

            if tag_l == 'base' and 'href' in attr_map and attr_map['href'] is not None:
                if self.base_href is None:
                    self.base_href = attr_map['href']
            elif tag_l == 'link' and (attr_map.get('href') or attr_map.get('imagesrcset')):
                rel_tokens = set(_split_html_ascii_ws((attr_map.get('rel') or '').lower()))
                if 'preload' in rel_tokens and attr_map.get('imagesrcset'):
                    self.image_refs.extend(_parse_html_srcset(attr_map['imagesrcset']))
                if attr_map.get('href') and (rel_tokens & {'stylesheet', 'modulepreload', 'preload', 'icon'}):
                    if 'stylesheet' in rel_tokens:
                        if 'disabled' in attr_map or 'alternate' in rel_tokens:
                            i = j
                            continue
                        # B31-11: Stylesheets with an unsupported non-CSS `type` (e.g. `type="text/plain"`)
                        # are ignored by WebKit and must never satisfy active entry CSS closure!
                        if 'type' in attr_map:
                            link_type = _strip_html_ascii_ws(attr_map.get('type') or '').lower()
                            if link_type and link_type != 'text/css':
                                i = j
                                continue
                        media_raw = _strip_html_ascii_ws(attr_map.get('media') or '')
                        if media_raw:
                            matches_screen, unsupported_reason = _evaluate_screen_media_query(media_raw)
                            if unsupported_reason is not None:
                                raise ValueError(
                                    f'Stylesheet <link href="{attr_map.get("href")}"> has unsupported media query: {unsupported_reason}'
                                )
                            if not matches_screen:
                                i = j
                                continue
                    href = attr_map['href']
                    self.refs.append(href)
                    if 'stylesheet' in rel_tokens:
                        self.stylesheets.append(href)

            i = j


def is_host_only_typst_asset(rel_path: str) -> bool:
    normalized = rel_path.lstrip('./')
    if any(pattern.match(normalized) for pattern in HOST_ONLY_TYPST_PATTERNS):
        return True
    # B22-24: Also match nested subdirectories under assets/ (e.g. assets/nested/typst-native-*.js).
    if normalized.startswith('assets/'):
        basename_rel = 'assets/' + Path(normalized).name
        return any(pattern.match(basename_rel) for pattern in HOST_ONLY_TYPST_PATTERNS)
    return False


# R44 F-09: Match Sources/Shared/RendererBundleSchemeHandler.swift's exact 32 MiB per-resource ceiling.
RENDERER_BUNDLE_MAX_RESOURCE_BYTES = 32 * 1024 * 1024  # 33_554_432 bytes

NONEMPTY_ASSET_SUFFIXES = frozenset({
    '.js', '.mjs', '.cjs', '.css', '.wasm', '.html', '.htm', '.json',
    '.woff', '.woff2', '.ttf', '.otf', '.svg',
    '.png', '.jpg', '.jpeg', '.gif', '.webp', '.avif', '.ico', '.bmp', '.tif', '.tiff',
})


FROZEN_MATHJAX_GLYPH_INVENTORY_NAME = '.mathjax-dynamic-glyphs.json'


def _load_expected_glyph_names(renderer: Path) -> tuple[list[str], bool]:
    """Load the expected upstream MathJax dynamic SVG glyph filenames.

    Returns `(expected_glyph_names, used_live_node_modules)`.
    In source checkouts with `node_modules` installed, enumerates the live upstream
    `@mathjax/mathjax-newcm-font/mjs/svg/dynamic/*.js` directory. In offline source
    archives (e.g. MacPorts tarballs created after building `web-renderer/dist` and
    stripping `node_modules`), validates and loads the frozen inventory generated at
    export time (`web-renderer/.mathjax-dynamic-glyphs.json`)."""
    dynamic = renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
    if dynamic.is_dir():
        present_glyph_names = {
            p.name for p in dynamic.glob('*.js') if p.is_file()
        }
        missing_mandatory_glyphs = sorted(MANDATORY_MATHJAX_GLYPH_MODULES - present_glyph_names)
        if missing_mandatory_glyphs:
            raise ValueError(
                f'Mandatory upstream MathJax SVG glyph module(s) missing from {dynamic}: '
                f'{", ".join(missing_mandatory_glyphs)}'
            )
        return sorted(present_glyph_names | MANDATORY_MATHJAX_GLYPH_MODULES), True

    frozen = renderer / FROZEN_MATHJAX_GLYPH_INVENTORY_NAME
    if frozen.is_symlink():
        raise ValueError(f'Frozen upstream dynamic glyph inventory must not be a symlink: {frozen}')
    if frozen.is_file():
        try:
            payload = json.loads(frozen.read_text(encoding='utf-8'))
        except Exception as exc:
            raise ValueError(f'Unreadable frozen upstream dynamic glyph inventory {frozen}: {exc}') from exc
        if (
            not isinstance(payload, dict)
            or payload.get('version') != 1
            or payload.get('source') != '@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
            or not isinstance(payload.get('modules'), list)
            or not payload['modules']
        ):
            raise ValueError(f'Invalid frozen upstream dynamic glyph inventory schema: {frozen}')
        seen: set[str] = set()
        for entry in payload['modules']:
            if (
                not isinstance(entry, str)
                or not entry.endswith('.js')
                or '/' in entry
                or '\\' in entry
                or entry in ('.js', '..js')
                or '..' in entry
                or Path(entry).name != entry
            ):
                raise ValueError(f'Invalid module name {entry!r} in frozen glyph inventory {frozen}')
            if entry in seen:
                raise ValueError(f'Duplicate module name {entry!r} in frozen glyph inventory {frozen}')
            seen.add(entry)
        missing_mandatory_glyphs = sorted(MANDATORY_MATHJAX_GLYPH_MODULES - seen)
        if missing_mandatory_glyphs:
            raise ValueError(
                f'Mandatory upstream MathJax SVG glyph module(s) missing from {frozen}: '
                f'{", ".join(missing_mandatory_glyphs)}'
            )
        return sorted(seen | MANDATORY_MATHJAX_GLYPH_MODULES), False

    raise ValueError(f'Missing upstream dynamic glyph directory: {dynamic}')


def _write_frozen_glyph_inventory(output_path: Path, glyph_names: list[str]) -> None:
    if output_path.is_symlink():
        raise ValueError(f'Refusing to write frozen glyph inventory through symlink: {output_path}')
    payload = {
        'version': 1,
        'source': '@mathjax/mathjax-newcm-font/mjs/svg/dynamic',
        'modules': sorted(glyph_names),
    }
    output_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = output_path.with_name(f'.{output_path.name}.tmp.{os.getpid()}')
    tmp_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + '\n', encoding='utf-8')
    os.replace(tmp_path, output_path)


def verify_bundle(
    bundle: Path,
    renderer: Path,
    *,
    extension_mode: bool = False,
    reference_dist: Path | None = None,
):
    if bundle.is_symlink():
        raise ValueError(f'Renderer bundle root must not be a symlink: {bundle}')
    bundle = bundle.resolve()
    if not bundle.is_dir():
        raise ValueError(f'Bundle directory not found: {bundle}')

    resolved_reference_dist: Path | None = None
    if reference_dist is not None:
        if reference_dist.is_symlink() or not reference_dist.is_dir():
            raise ValueError(f'Reference production dist directory not found or invalid: {reference_dist}')
        cand_ref = reference_dist.resolve()
        if cand_ref != bundle:
            resolved_reference_dist = cand_ref

    retained_rel_paths: set[str] = set()

    def bundled_fs_file(fs_name: str, *, display_name: str | None = None, require_nonempty: bool = False) -> Path:
        clean_fs = _normalize_fs_rel(fs_name)
        raw_path = bundle / clean_fs
        # B25-34: Reject symlinks anywhere along the relative path inside the bundle root!
        cur = bundle
        for part in Path(clean_fs).parts:
            cur = cur / part
            if cur.is_symlink():
                raise ValueError(f'Bundled resource traverses symlink: {display_name or fs_name} ({cur})')
        path = raw_path.resolve()
        if not path.is_relative_to(bundle) or not path.is_file():
            raise ValueError(f'Missing or escaping bundled resource: {display_name or fs_name}')
        # R42 F-09 & R44 F-09: Reject zero-byte assets AND any resource exceeding RendererBundleSchemeHandler's
        # 33,554,432-byte (32 MiB) per-resource ceiling BEFORE hashing or accepting!
        st_size = path.stat().st_size
        if st_size > RENDERER_BUNDLE_MAX_RESOURCE_BYTES:
            raise ValueError(
                f'Bundled resource exceeds RendererBundleSchemeHandler 32 MiB limit '
                f'({st_size} > {RENDERER_BUNDLE_MAX_RESOURCE_BYTES} bytes): {display_name or fs_name}'
            )
        if require_nonempty or path.suffix.lower() in NONEMPTY_ASSET_SUFFIXES:
            if st_size <= 0:
                raise ValueError(f'Empty (0-byte) bundled resource: {display_name or fs_name}')
        retained_rel_paths.add(clean_fs)
        return path

    def bundled_file(name: str, *, is_url: bool = False, require_nonempty: bool = False) -> Path:
        """B27-28: Keep URL resolution separate from filesystem lookup — percent-decode ONCE at
        the filesystem boundary when `is_url=True`, and use literal filesystem paths when reading
        Vite manifest entries directly."""
        if is_url:
            clean_url = _normalize_rel(name)
            clean_fs = _url_path_to_fs_rel(clean_url)
            return bundled_fs_file(clean_fs, display_name=clean_fs, require_nonempty=require_nonempty)
        return bundled_fs_file(name, display_name=name, require_nonempty=require_nonempty)

    # 1. Verify actual emitted index.html and every active script/link asset it references (B22-51).
    index_path = bundled_file('index.html')
    index_html = index_path.read_text(encoding='utf-8')
    parser = EntryAssetParser()
    parser.feed(index_html)
    parser.close()
    effective_base = _SYNTHETIC_BASE
    if parser.base_href is not None:
        raw_base = _strip_url_c0_and_space(parser.base_href)
        if raw_base.startswith('//') or urlsplit(raw_base).scheme:
            raise ValueError(f'Unexpected external or scheme-qualified <base href> in index.html: {raw_base!r}')
        resolved_base = urlsplit(urljoin(_SYNTHETIC_BASE, raw_base))
        if resolved_base.scheme != 'https' or resolved_base.netloc != 'flux-bundle.local':
            raise ValueError(f'<base href> escapes local bundle origin: {raw_base!r}')
        effective_base = resolved_base.geturl()
    entry_refs = []
    for ref in parser.refs:
        clean_ref = _normalize_rel(ref, base_url=effective_base)
        if clean_ref:
            bundled_file(clean_ref, is_url=True)
            entry_refs.append(_url_path_to_fs_rel(clean_ref))
    # R46 F-26: Verify active HTML <img> / <source> / imagesrcset local dependencies (base-aware)
    # and register them in retained_rel_paths so packaged reference-dist readback checks them too!
    for img_ref in parser.image_refs:
        raw_img = _strip_url_c0_and_space(img_ref)
        if not raw_img:
            continue
        if urlsplit(raw_img).scheme.lower() == 'data':
            continue
        clean_img = _normalize_rel(raw_img, base_url=effective_base)
        if clean_img:
            img_fs = _url_path_to_fs_rel(clean_img)
            if extension_mode and is_host_only_typst_asset(img_fs):
                raise ValueError(f'index.html image reference targets stripped host-only asset: {img_fs!r}')
            bundled_file(clean_img, is_url=True, require_nonempty=True)
            entry_refs.append(img_fs)
    if not entry_refs:
        raise ValueError('index.html contains no local script or stylesheet references')

    # 2. Verify Vite manifest closure and match parsed index.html entry script & styles explicitly.
    manifest_path = bundled_file('.vite/manifest.json')
    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    if 'index.html' not in manifest:
        raise ValueError('Vite manifest is missing index.html entry')
    bootstrap = manifest['index.html']

    expected_entry_script = _normalize_fs_rel(bootstrap['file'])
    parsed_module_scripts = [_url_path_to_fs_rel(_normalize_rel(s, base_url=effective_base)) for s in parser.module_scripts]
    if expected_entry_script not in parsed_module_scripts:
        raise ValueError(
            f'index.html is missing required <script type="module" src="..."> for entry {expected_entry_script!r} '
            f'(found module scripts: {parsed_module_scripts!r})'
        )

    parsed_stylesheet_urls = [_normalize_rel(s, base_url=effective_base) for s in parser.stylesheets]
    parsed_stylesheets = set(_url_path_to_fs_rel(u) for u in parsed_stylesheet_urls)
    for css_file in bootstrap.get('css', []):
        norm_css = _normalize_fs_rel(css_file)
        if norm_css not in parsed_stylesheets:
            raise ValueError(f'index.html is missing required stylesheet <link rel="stylesheet"> for {norm_css!r}')

    early = bootstrap.get('imports', [])
    if not early or 'renderer-compat' not in manifest[early[0]]['file']:
        raise ValueError('Renderer dependencies may execute before compatibility setup')
    if manifest[early[0]].get('imports') or manifest[early[0]].get('dynamicImports'):
        raise ValueError('Compatibility chunk must remain dependency-free')

    # Compute the complete set of eagerly (statically) reachable manifest entries from index.html.
    eager_keys = set()
    stack = ['index.html']
    while stack:
        key = stack.pop()
        if key in eager_keys:
            continue
        if key not in manifest:
            raise ValueError(f'Missing statically imported manifest entry: {key}')
        eager_keys.add(key)
        for dep in manifest[key].get('imports', []):
            stack.append(dep)

    stripped_verified = []
    stripped_keys = set()
    retained_keys = set()
    for key, entry in manifest.items():
        files = [entry['file']] + entry.get('css', []) + entry.get('assets', [])
        is_eager = key in eager_keys
        entry_has_stripped = False
        entry_has_retained = False
        for name in files:
            if extension_mode and is_host_only_typst_asset(name):
                if is_eager:
                    raise ValueError(
                        f'Host-only Typst asset {name!r} (from {key!r}) is statically reachable from index.html '
                        'and cannot be safely stripped in Quick Look extension mode'
                    )
                candidate = (bundle / _normalize_rel(name)).resolve()
                if candidate.exists():
                    raise ValueError(f'Host-only Typst asset leaked into QuickLook extension bundle: {name}')
                stripped_verified.append(name)
                entry_has_stripped = True
            else:
                bundled_file(name)
                entry_has_retained = True
        if extension_mode and entry_has_stripped and entry_has_retained:
            raise ValueError(
                f'Mixed manifest entry {key!r} combines retained extension files with stripped host-only Typst assets'
            )
        if extension_mode and entry_has_stripped:
            stripped_keys.add(key)
        else:
            retained_keys.add(key)
        for dependency in entry.get('imports', []) + entry.get('dynamicImports', []):
            if dependency not in manifest:
                raise ValueError(f'Missing module dependency: {key} -> {dependency}')

    if extension_mode:
        # B20-21: Check the static `imports` dependency closure of EVERY retained extension chunk
        # (including lazy chunks!), allowing only optional `dynamicImports` into stripped host-only chunks!
        for key in sorted(retained_keys):
            visited = set()
            q = list(manifest[key].get('imports', []))
            while q:
                dep = q.pop()
                if dep in visited:
                    continue
                visited.add(dep)
                if dep in stripped_keys:
                    raise ValueError(
                        f'Retained Quick Look extension chunk {key!r} statically imports stripped host-only '
                        f'Typst chunk {dep!r}; only optional dynamicImports may target stripped host-only chunks'
                    )
                q.extend(manifest[dep].get('imports', []))
        # B22-24 & B31-39: Scan assets/ RECURSIVELY with an error-propagating os.walk so
        # enumeration or stat errors at root or nested levels fail closed instead of silently
        # skipping uninspected subtrees!
        assets_dir = bundle / 'assets'
        try:
            assets_st = os.lstat(assets_dir)
        except FileNotFoundError:
            assets_st = None
        if assets_st is not None:
            if stat.S_ISLNK(assets_st.st_mode):
                raise ValueError(f'QuickLook extension assets directory must not be a symlink: {assets_dir}')
            if stat.S_ISDIR(assets_st.st_mode):
                def _raise_walk_error(exc: OSError) -> None:
                    raise exc
                for cur_dir, dirnames, filenames in os.walk(
                    assets_dir, topdown=True, followlinks=False, onerror=_raise_walk_error
                ):
                    dirnames.sort()
                    filenames.sort()
                    cur_p = Path(cur_dir)
                    for dname in dirnames:
                        dp = cur_p / dname
                        st = os.lstat(dp)
                        rel = dp.relative_to(bundle).as_posix()
                        if stat.S_ISLNK(st.st_mode) and is_host_only_typst_asset(rel):
                            raise ValueError(f'Host-only Typst asset present in QuickLook extension assets: {rel}')
                    for fname in filenames:
                        fp = cur_p / fname
                        st = os.lstat(fp)
                        rel = fp.relative_to(bundle).as_posix()
                        if (stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode)) and is_host_only_typst_asset(rel):
                            raise ValueError(f'Host-only Typst asset present in QuickLook extension assets: {rel}')
        if not stripped_verified:
            raise ValueError('Extension bundle check expected at least one stripped host-only Typst asset in manifest')

    # B24-28, R44 F-15 & R46 F-27: Traverse ALL active inline <style> blocks from index.html
    # (resolved against effective_base) AND all emitted stylesheets (linked from index.html +
    # manifest `css` arrays + standalone CSS-valued primary manifest `file` outputs), resolving
    # local @import and url(...) dependencies with cycle handling!
    from urllib.parse import quote as _url_quote
    manifest_css_files: set[str] = set()
    for entry in manifest.values():
        primary_file = entry.get('file')
        if isinstance(primary_file, str) and primary_file.lower().endswith('.css'):
            if not (extension_mode and is_host_only_typst_asset(primary_file)):
                manifest_css_files.add(_normalize_fs_rel(primary_file))
        for css_name in entry.get('css', []):
            if not (extension_mode and is_host_only_typst_asset(css_name)):
                manifest_css_files.add(_normalize_fs_rel(css_name))
    css_queue: list[str] = sorted(set(parsed_stylesheets) | manifest_css_files)
    visited_css: set[str] = set()
    verified_css_deps: list[str] = []
    for inline_idx, inline_css in enumerate(parser.inline_styles, start=1):
        local_imports, local_urls = _extract_css_local_dependencies(inline_css)
        for imp_ref in local_imports:
            resolved_imp_url = _normalize_rel(imp_ref, base_url=effective_base)
            if not resolved_imp_url:
                continue
            resolved_imp_fs = _url_path_to_fs_rel(resolved_imp_url)
            if extension_mode and is_host_only_typst_asset(resolved_imp_fs):
                raise ValueError(
                    f'Inline <style> #{inline_idx} in index.html imports stripped host-only asset {resolved_imp_fs!r}'
                )
            bundled_file(resolved_imp_fs, is_url=False)
            verified_css_deps.append(resolved_imp_fs)
            if resolved_imp_fs not in visited_css:
                css_queue.append(resolved_imp_fs)
        for url_ref in local_urls:
            resolved_url = _normalize_rel(url_ref, base_url=effective_base)
            if not resolved_url:
                continue
            resolved_url_fs = _url_path_to_fs_rel(resolved_url)
            if extension_mode and is_host_only_typst_asset(resolved_url_fs):
                raise ValueError(
                    f'Inline <style> #{inline_idx} in index.html references stripped host-only asset {resolved_url_fs!r}'
                )
            bundled_file(resolved_url_fs, is_url=False)
            verified_css_deps.append(resolved_url_fs)
    for attr_idx, inline_style_attr in enumerate(parser.inline_style_attrs, start=1):
        _, attr_urls = _extract_css_local_dependencies(inline_style_attr, allow_imports=False)
        for url_ref in attr_urls:
            resolved_url = _normalize_rel(url_ref, base_url=effective_base)
            if not resolved_url:
                continue
            resolved_url_fs = _url_path_to_fs_rel(resolved_url)
            if extension_mode and is_host_only_typst_asset(resolved_url_fs):
                raise ValueError(
                    f'Inline style attribute #{attr_idx} in index.html references stripped host-only asset {resolved_url_fs!r}'
                )
            bundled_file(resolved_url_fs, is_url=False)
            verified_css_deps.append(resolved_url_fs)
    while css_queue:
        css_rel = css_queue.pop(0)
        if not css_rel or css_rel in visited_css:
            continue
        visited_css.add(css_rel)
        css_file_path = bundled_file(css_rel, is_url=False)
        css_text = css_file_path.read_text(encoding='utf-8-sig')
        # B27-28: Percent-encode the filesystem path when constructing the CSS base URL so spaces
        # or literal `%` in stylesheet filenames resolve relative URLs identically to WebKit!
        css_base_url = urljoin(_SYNTHETIC_BASE, _url_quote(css_rel, safe='/'))
        local_imports, local_urls = _extract_css_local_dependencies(css_text)
        for imp_ref in local_imports:
            resolved_imp_url = _normalize_rel(imp_ref, base_url=css_base_url)
            if not resolved_imp_url:
                continue
            resolved_imp_fs = _url_path_to_fs_rel(resolved_imp_url)
            if extension_mode and is_host_only_typst_asset(resolved_imp_fs):
                raise ValueError(f'Retained stylesheet {css_rel!r} imports stripped host-only asset {resolved_imp_fs!r}')
            bundled_file(resolved_imp_fs, is_url=False)
            verified_css_deps.append(resolved_imp_fs)
            if resolved_imp_fs not in visited_css:
                css_queue.append(resolved_imp_fs)
        for url_ref in local_urls:
            resolved_url = _normalize_rel(url_ref, base_url=css_base_url)
            if not resolved_url:
                continue
            resolved_url_fs = _url_path_to_fs_rel(resolved_url)
            if extension_mode and is_host_only_typst_asset(resolved_url_fs):
                raise ValueError(f'Retained stylesheet {css_rel!r} references stripped host-only asset {resolved_url_fs!r}')
            bundled_file(resolved_url_fs, is_url=False)
            verified_css_deps.append(resolved_url_fs)

    # 3. Verify all upstream dynamic MathJax SVG glyph modules are present in the source inventory,
    # bundled in the Vite manifest as DISTINCT (unaliased) chunks, and REACHABLE from index.html
    # through static/dynamic manifest edges OVER RETAINED CHUNKS ONLY (B21-28, B22-50, B24-26)!
    reachable_keys = set()
    rstack = ['index.html']
    while rstack:
        rkey = rstack.pop()
        if rkey in reachable_keys:
            continue
        if rkey not in manifest:
            continue
        if extension_mode and rkey in stripped_keys:
            continue
        reachable_keys.add(rkey)
        for dep in manifest[rkey].get('imports', []) + manifest[rkey].get('dynamicImports', []):
            if extension_mode and dep in stripped_keys:
                continue
            rstack.append(dep)

    expected_glyph_names, _used_live_node_modules = _load_expected_glyph_names(renderer)
    modules = []
    glyph_module_map = {}
    seen_glyph_files = {}
    for glyph_name in expected_glyph_names:
        key = f'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/{glyph_name}'
        if key not in manifest:
            raise ValueError(f'Unbundled SVG glyph module: {key}')
        if key not in reachable_keys:
            raise ValueError(f'Unreachable SVG glyph module (no inbound edge from index.html): {glyph_name} ({key})')
        emitted_file = _normalize_rel(manifest[key]['file'])
        bundled_file(emitted_file, require_nonempty=True)
        prev_glyph = seen_glyph_files.get(emitted_file)
        if prev_glyph is not None:
            raise ValueError(
                f'Aliased SVG glyph chunk detected for {glyph_name}: {emitted_file!r} is already mapped to {prev_glyph}'
            )
        seen_glyph_files[emitted_file] = glyph_name
        glyph_module_map[glyph_name] = emitted_file
        modules.append(emitted_file)
    if len(modules) < len(MANDATORY_MATHJAX_GLYPH_MODULES) or len(seen_glyph_files) != len(expected_glyph_names):
        raise ValueError('Incomplete or aliased upstream dynamic glyph modules inventory')

    # 4. Verify all mandatory notices AND every file in web-renderer/public/licenses/ are bundled verbatim.
    public_licenses_dir = renderer / 'public/licenses'
    if not public_licenses_dir.is_dir():
        raise ValueError(f'Missing source licenses directory: {public_licenses_dir}')
    present_source_licenses = {p.name for p in public_licenses_dir.iterdir() if p.is_file()}
    missing_mandatory = sorted(MANDATORY_LICENSES - present_source_licenses)
    if missing_mandatory:
        raise ValueError(
            f'Mandatory attribution notice(s) missing from web-renderer/public/licenses: {", ".join(missing_mandatory)}'
        )
    expected_licenses = sorted(present_source_licenses | MANDATORY_LICENSES)
    licenses = {}
    for name in expected_licenses:
        packaged = bundled_file('licenses/' + name).read_bytes()
        if packaged != (public_licenses_dir / name).read_bytes():
            raise ValueError(f'Changed packaged attribution: {name}')
        licenses[name] = hashlib.sha256(packaged).hexdigest()

    # 5. R42 F-09: When verifying a packaged bundle against the tested production dist build,
    # compare EVERY retained packaged resource byte-for-byte (SHA-256) against reference_dist
    # so truncated or altered modules/glyphs/styles cannot pass the packaged-resource gate.
    verified_against_reference = 0
    if resolved_reference_dist is not None:
        for rel_fs in sorted(retained_rel_paths):
            if extension_mode and is_host_only_typst_asset(rel_fs):
                continue
            ref_cur = resolved_reference_dist
            for part in Path(rel_fs).parts:
                ref_cur = ref_cur / part
                if ref_cur.is_symlink():
                    raise ValueError(f'Reference dist resource traverses symlink: {rel_fs} ({ref_cur})')
            ref_path = (resolved_reference_dist / rel_fs).resolve()
            if not ref_path.is_relative_to(resolved_reference_dist) or not ref_path.is_file():
                raise ValueError(f'Packaged resource missing from tested production dist: {rel_fs}')
            pkg_digest = hashlib.sha256((bundle / rel_fs).read_bytes()).hexdigest()
            ref_digest = hashlib.sha256(ref_path.read_bytes()).hexdigest()
            if pkg_digest != ref_digest:
                raise ValueError(
                    f'Packaged resource differs from tested production dist: {rel_fs} '
                    f'(packaged={pkg_digest[:12]}, dist={ref_digest[:12]})'
                )
            verified_against_reference += 1

    return {
        'mode': 'extension' if extension_mode else 'host',
        'entryScript': expected_entry_script,
        'entryRefs': entry_refs,
        'eagerManifestEntries': len(eager_keys),
        'reachableManifestEntries': len(reachable_keys),
        'modules': modules,
        'glyphModuleNames': expected_glyph_names,
        'glyphModuleMap': glyph_module_map,
        'manifestEntries': len(manifest),
        'licenses': licenses,
        'strippedHostOnlyAssets': sorted(set(stripped_verified)),
        'verifiedAgainstReferenceDist': verified_against_reference,
    }


def resolve_renderer_root(candidate: Path) -> Path:
    """B23-36, B24-27, B25-34: Resolve exactly ONE real (non-symlink) renderer root (`dist` or
    `WebRenderer`) from an `.app`/`.appex` bundle, a `Contents/Resources` directory, or an explicit
    root path. For packaged bundle/Resources inputs, forbid symlinked `Contents`, `Resources`,
    `dist`, or `WebRenderer` entries (including broken sibling symlinks) and require strict
    containment inside the original `Resources` directory!"""
    if candidate.is_symlink():
        raise ValueError(f'Renderer bundle or Resources path must not be a symlink: {candidate}')
    if not candidate.is_dir():
        raise ValueError(f'Renderer bundle or Resources directory not found: {candidate}')
    cand = candidate.resolve()

    def _has_flat_files(d: Path) -> bool:
        return (
            (d / 'index.html').exists() or (d / 'index.html').is_symlink()
            or (d / '.vite/manifest.json').exists() or (d / '.vite/manifest.json').is_symlink()
        )

    def _resolve_from_resources(res_dir: Path) -> Path:
        if res_dir.is_symlink() or not res_dir.is_dir():
            raise ValueError(f'Packaged Resources directory must be a real directory (not a symlink): {res_dir}')
        res_real = res_dir.resolve()
        dist_dir = res_dir / 'dist'
        web_dir = res_dir / 'WebRenderer'
        has_dist = dist_dir.exists() or dist_dir.is_symlink()
        has_web = web_dir.exists() or web_dir.is_symlink()
        has_flat = _has_flat_files(res_dir)
        if has_dist and has_web:
            raise ValueError(
                f'Conflicting renderer roots found under {res_dir}: both \'dist\' and \'WebRenderer\' exist'
            )
        if has_flat and (has_dist or has_web):
            named = 'dist' if has_dist else 'WebRenderer'
            raise ValueError(
                f'Ambiguous renderer layout under {res_dir}: flat index.html/.vite/manifest.json '
                f'coexists with named root {named!r}'
            )
        for label, root_p, present in (('dist', dist_dir, has_dist), ('WebRenderer', web_dir, has_web)):
            if not present:
                continue
            if root_p.is_symlink():
                raise ValueError(
                    f'Packaged renderer root {root_p} must be a real directory inside {res_dir}, not a symlink'
                )
            if not root_p.is_dir():
                raise ValueError(f'Packaged renderer root {root_p} is not a directory')
            resolved_root = root_p.resolve()
            if not resolved_root.is_relative_to(res_real):
                raise ValueError(
                    f'Packaged renderer root {root_p} escapes Resources directory {res_dir} (-> {resolved_root})'
                )
            return resolved_root
        if has_flat:
            raise ValueError(
                f'Unexpected flat renderer files directly under Resources directory {res_dir}; '
                'packaged bundles must place renderer files under \'dist\' or \'WebRenderer\''
            )
        raise ValueError(
            f'Missing renderer root under {res_dir}: neither \'dist\' nor \'WebRenderer\' exists'
        )

    contents_dir = candidate / 'Contents'
    if contents_dir.is_symlink():
        raise ValueError(f'Packaged bundle Contents path must not be a symlink: {contents_dir}')
    contents_res = contents_dir / 'Resources'
    if contents_res.is_symlink():
        raise ValueError(f'Packaged bundle Contents/Resources must not be a symlink: {contents_res}')
    # B28-37: Classify `.app` and `.appex` inputs as packaged bundles BEFORE any loose-directory
    # fallback so a bundle missing `Contents/Resources` can never pass using misplaced top-level files!
    if candidate.suffix.lower() in ('.app', '.appex'):
        if not contents_dir.is_dir():
            raise ValueError(f'Packaged bundle {candidate} is missing required Contents directory')
        if not contents_res.is_dir():
            raise ValueError(f'Packaged bundle {candidate} is missing required Contents/Resources directory')
        return _resolve_from_resources(contents_res)
    if contents_res.is_dir():
        return _resolve_from_resources(contents_res)
    if candidate.name == 'Resources':
        return _resolve_from_resources(candidate)
    if candidate.name in ('dist', 'WebRenderer'):
        parent = candidate.parent
        sibling_name = 'WebRenderer' if candidate.name == 'dist' else 'dist'
        sibling = parent / sibling_name
        if sibling.exists() or sibling.is_symlink():
            raise ValueError(
                f'Conflicting renderer roots found under {parent}: '
                f'both {candidate.name!r} and {sibling_name!r} exist'
            )
        if parent.name == 'Resources':
            return _resolve_from_resources(parent)
        return cand
    # Non-Resources container directory: check named child roots BEFORE flat convenience fallback!
    has_child_dist = (candidate / 'dist').exists() or (candidate / 'dist').is_symlink()
    has_child_web = (candidate / 'WebRenderer').exists() or (candidate / 'WebRenderer').is_symlink()
    has_flat = (cand / 'index.html').is_file() and (cand / '.vite/manifest.json').is_file()
    if has_child_dist or has_child_web:
        return _resolve_from_resources(candidate)
    if has_flat:
        return cand
    return _resolve_from_resources(candidate)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Verify production renderer asset closure.')
    parser.add_argument('bundle', nargs='?', help='Path to dist, WebRenderer, Contents/Resources, or .app bundle')
    parser.add_argument('--extension-bundle', help='Optional path to QuickLook extension WebRenderer, Contents/Resources, or .appex bundle')
    parser.add_argument('--renderer-dir', help='Explicit path to web-renderer source directory (for snapshotted invocations)')
    parser.add_argument('--reference-dist', help='Explicit path to tested production web-renderer/dist for byte-hash verification of packaged bundles')
    parser.add_argument('--write-glyph-inventory', help='Freeze validated live node_modules MathJax dynamic glyph inventory to this JSON path')
    parser.add_argument('--resolve-root-only', action='store_true', help='Print resolved single renderer root path and exit')
    args = parser.parse_args(argv)

    renderer = Path(args.renderer_dir) if args.renderer_dir else Path(__file__).resolve().parents[2] / 'web-renderer'
    host_input = Path(args.bundle) if args.bundle else renderer / 'dist'
    host_bundle = resolve_renderer_root(host_input)
    if args.resolve_root_only:
        print(str(host_bundle))
        return
    if args.reference_dist:
        ref_dist = resolve_renderer_root(Path(args.reference_dist))
    else:
        default_dist = renderer / 'dist'
        ref_dist = default_dist.resolve() if default_dist.is_dir() and not default_dist.is_symlink() else None
    if args.write_glyph_inventory:
        _live_names, used_live = _load_expected_glyph_names(renderer)
        if not used_live:
            raise ValueError(
                'Refusing --write-glyph-inventory without live node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
            )
    result = verify_bundle(host_bundle, renderer, extension_mode=False, reference_dist=ref_dist)
    if args.extension_bundle:
        ext_bundle = resolve_renderer_root(Path(args.extension_bundle))
        ext_ref = ref_dist if ref_dist is not None else host_bundle
        result['extension'] = verify_bundle(ext_bundle, renderer, extension_mode=True, reference_dist=ext_ref)
    if args.write_glyph_inventory:
        _write_frozen_glyph_inventory(Path(args.write_glyph_inventory), result['glyphModuleNames'])
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
