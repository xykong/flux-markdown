"""Verify emitted HTML entry, Vite module graph, license attributions, and optional Quick Look bundle stripping."""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from html.parser import HTMLParser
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


def _normalize_rel(ref: str, *, base_url: str = _SYNTHETIC_BASE) -> str:
    raw = (ref or '').strip()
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


def _evaluate_screen_media_query(media_raw: str) -> tuple[bool, str | None]:
    """B24-29: Evaluate CSS media query lists for the target screen renderer environment
    (desktop WebKit screen >= 320px width, color). Returns (matches_screen, unsupported_reason)."""
    cleaned = ' '.join(media_raw.strip().lower().split())
    if not cleaned:
        return True, None
    # Reject unbalanced parentheses up front.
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

    parts = [p.strip() for p in cleaned.split(',') if p.strip()]
    if not parts:
        return True, None

    def eval_feature(expr: str) -> bool | None:
        inner = expr.strip()
        if inner.startswith('(') and inner.endswith(')'):
            inner = inner[1:-1].strip()
        if inner in ('color', 'hover: hover', 'pointer: fine'):
            return True
        if inner in ('monochrome', 'prefers-color-scheme: light', 'prefers-color-scheme: dark'):
            return inner != 'monochrome'
        m_min_w = re.fullmatch(r'min-width\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*(px|em|rem)?', inner)
        if m_min_w:
            val = float(m_min_w.group(1))
            unit = m_min_w.group(2) or 'px'
            px = val * (16.0 if unit in ('em', 'rem') else 1.0)
            return px <= 1280.0
        m_max_w = re.fullmatch(r'max-width\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*(px|em|rem)?', inner)
        if m_max_w:
            val = float(m_max_w.group(1))
            unit = m_max_w.group(2) or 'px'
            px = val * (16.0 if unit in ('em', 'rem') else 1.0)
            return px >= 320.0
        return None

    unsupported: list[str] = []
    for part in parts:
        negated = False
        q = part
        if q.startswith('not '):
            negated = True
            q = q[4:].strip()
        elif q.startswith('only '):
            q = q[5:].strip()
        # Split top-level `and` clauses outside parentheses.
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
            unsupported.append(part)
            continue

        clause_vals: list[bool] = []
        clause_unknown = False
        for idx, tok in enumerate(tokens):
            if idx == 0 and not tok.startswith('('):
                if tok in ('all', 'screen'):
                    clause_vals.append(True)
                elif tok in ('print', 'speech', 'tty', 'tv', 'projection', 'handheld', 'braille', 'embossed', 'aural'):
                    clause_vals.append(False)
                else:
                    clause_unknown = True
                    break
            elif tok.startswith('(') and tok.endswith(')'):
                fv = eval_feature(tok)
                if fv is None:
                    clause_unknown = True
                    break
                clause_vals.append(fv)
            else:
                clause_unknown = True
                break
        if clause_unknown:
            unsupported.append(part)
            continue
        matched = all(clause_vals)
        if negated:
            matched = not matched
        if matched:
            return True, None
    if unsupported:
        return False, f'Unsupported stylesheet media query expression(s): {unsupported!r}'
    return False, None


def _extract_css_local_dependencies(css_text: str) -> tuple[list[str], list[str]]:
    """B24-28: Tokenize emitted CSS (skipping comments and honoring quotes/escapes) and return
    (local_imports, local_resource_urls) while ignoring data:/http:/https:///#fragment URLs."""
    # Strip CSS block comments while preserving line structure.
    out_chars: list[str] = []
    i = 0
    n = len(css_text)
    in_quote: str | None = None
    while i < n:
        ch = css_text[i]
        if in_quote is not None:
            out_chars.append(ch)
            if ch == '\\' and i + 1 < n:
                out_chars.append(css_text[i + 1])
                i += 2
                continue
            if ch == in_quote:
                in_quote = None
            i += 1
            continue
        if ch in ('"', "'"):
            in_quote = ch
            out_chars.append(ch)
            i += 1
            continue
        if ch == '/' and i + 1 < n and css_text[i + 1] == '*':
            end = css_text.find('*/', i + 2)
            i = n if end < 0 else (end + 2)
            out_chars.append(' ')
            continue
        out_chars.append(ch)
        i += 1
    clean = ''.join(out_chars)

    def _is_local_ref(raw: str) -> str | None:
        ref = raw.strip()
        if not ref or ref.startswith('#') or ref.startswith('//'):
            return None
        parsed = urlsplit(ref)
        if parsed.scheme:
            return None
        return ref

    imports: list[str] = []
    urls: list[str] = []
    # @import "foo.css"; or @import url("foo.css") screen;
    for m in re.finditer(
        r'@import\s+(?:url\(\s*(?:"([^"]*)"|\'([^\']*)\'|([^\s)\'"]+))\s*\)|"([^"]*)"|\'([^\']*)\')',
        clean,
        flags=re.IGNORECASE,
    ):
        raw_ref = next((g for g in m.groups() if g is not None), '')
        local_ref = _is_local_ref(raw_ref)
        if local_ref:
            imports.append(local_ref)
    for m in re.finditer(
        r'url\(\s*(?:"([^"]*)"|\'([^\']*)\'|([^\s)\'"]+))\s*\)',
        clean,
        flags=re.IGNORECASE,
    ):
        raw_ref = next((g for g in m.groups() if g is not None), '')
        local_ref = _is_local_ref(raw_ref)
        if local_ref:
            urls.append(local_ref)
    return imports, urls


class EntryAssetParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.refs = []
        self.module_scripts = []
        self.stylesheets = []
        self.base_href = None
        # B21-27 & B22-51: Track BOTH `<template>` AND `<noscript>` as inert in a scripting-enabled
        # WebKit context so non-executing markup can NEVER satisfy active module/stylesheet requirements!
        self._inert_stack = []

    def handle_starttag(self, tag, attrs):
        tag_l = tag.lower()
        if tag_l in ('template', 'noscript'):
            self._inert_stack.append(tag_l)
            return
        if self._inert_stack:
            return
        attr_map = {k.lower(): v for k, v in attrs}
        if tag_l == 'base' and 'href' in attr_map and attr_map['href'] is not None:
            if self.base_href is None:
                self.base_href = attr_map['href']
            return
        if tag_l == 'script' and attr_map.get('src'):
            src = attr_map['src']
            self.refs.append(src)
            if (attr_map.get('type') or '').strip().lower() == 'module':
                self.module_scripts.append(src)
        elif tag_l == 'link' and attr_map.get('href'):
            rel_tokens = set((attr_map.get('rel') or '').lower().split())
            if rel_tokens & {'stylesheet', 'modulepreload', 'preload', 'icon'}:
                if 'stylesheet' in rel_tokens:
                    # B22-51 & B23-44: Disabled stylesheets, unselected alternate stylesheets, and
                    # non-screen media queries (e.g. media="print" or media="not all") are NOT
                    # active screen stylesheets in WebKit and must never satisfy entry CSS closure!
                    if 'disabled' in attr_map or 'alternate' in rel_tokens:
                        return
                    media_raw = (attr_map.get('media') or '').strip()
                    if media_raw:
                        matches_screen, unsupported_reason = _evaluate_screen_media_query(media_raw)
                        if unsupported_reason is not None:
                            raise ValueError(
                                f'Stylesheet <link href="{attr_map.get("href")}"> has unsupported media query: {unsupported_reason}'
                            )
                        if not matches_screen:
                            return
                href = attr_map['href']
                self.refs.append(href)
                if 'stylesheet' in rel_tokens:
                    self.stylesheets.append(href)

    def handle_endtag(self, tag):
        tag_l = tag.lower()
        if tag_l in ('template', 'noscript') and self._inert_stack:
            # Pop matching inert tag (tolerate minor nesting mismatch safely)
            for idx in range(len(self._inert_stack) - 1, -1, -1):
                if self._inert_stack[idx] == tag_l:
                    del self._inert_stack[idx:]
                    break


def is_host_only_typst_asset(rel_path: str) -> bool:
    normalized = rel_path.lstrip('./')
    if any(pattern.match(normalized) for pattern in HOST_ONLY_TYPST_PATTERNS):
        return True
    # B22-24: Also match nested subdirectories under assets/ (e.g. assets/nested/typst-native-*.js).
    if normalized.startswith('assets/'):
        basename_rel = 'assets/' + Path(normalized).name
        return any(pattern.match(basename_rel) for pattern in HOST_ONLY_TYPST_PATTERNS)
    return False


def verify_bundle(bundle: Path, renderer: Path, *, extension_mode: bool = False):
    bundle = bundle.resolve()
    if not bundle.is_dir():
        raise ValueError(f'Bundle directory not found: {bundle}')

    def bundled_file(name: str) -> Path:
        clean = _normalize_rel(name)
        path = (bundle / clean).resolve()
        if not path.is_relative_to(bundle) or not path.is_file():
            raise ValueError(f'Missing or escaping bundled resource: {name}')
        return path

    # 1. Verify actual emitted index.html and every active script/link asset it references (B22-51).
    index_path = bundled_file('index.html')
    index_html = index_path.read_text(encoding='utf-8')
    parser = EntryAssetParser()
    parser.feed(index_html)
    effective_base = _SYNTHETIC_BASE
    if parser.base_href is not None:
        raw_base = parser.base_href.strip()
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
            bundled_file(clean_ref)
            entry_refs.append(clean_ref)
    if not entry_refs:
        raise ValueError('index.html contains no local script or stylesheet references')

    # 2. Verify Vite manifest closure and match parsed index.html entry script & styles explicitly.
    manifest_path = bundled_file('.vite/manifest.json')
    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    if 'index.html' not in manifest:
        raise ValueError('Vite manifest is missing index.html entry')
    bootstrap = manifest['index.html']

    expected_entry_script = _normalize_rel(bootstrap['file'])
    parsed_module_scripts = [_normalize_rel(s, base_url=effective_base) for s in parser.module_scripts]
    if expected_entry_script not in parsed_module_scripts:
        raise ValueError(
            f'index.html is missing required <script type="module" src="..."> for entry {expected_entry_script!r} '
            f'(found module scripts: {parsed_module_scripts!r})'
        )

    parsed_stylesheets = set(_normalize_rel(s, base_url=effective_base) for s in parser.stylesheets)
    for css_file in bootstrap.get('css', []):
        norm_css = _normalize_rel(css_file)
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
        # B22-24: Scan assets/ RECURSIVELY so unmanifested Typst WASM/fonts in nested subdirectories
        # cannot sneak into the Quick Look extension bundle!
        assets_dir = bundle / 'assets'
        if assets_dir.is_dir():
            for child in sorted(assets_dir.rglob('*')):
                if not child.is_file() and not child.is_symlink():
                    continue
                rel = child.relative_to(bundle).as_posix()
                if is_host_only_typst_asset(rel):
                    raise ValueError(f'Host-only Typst asset present in QuickLook extension assets: {rel}')
        if not stripped_verified:
            raise ValueError('Extension bundle check expected at least one stripped host-only Typst asset in manifest')

    # B24-28: Traverse all emitted stylesheets (linked from index.html + manifest CSS entries),
    # resolving local @import and url(...) dependencies relative to each CSS file with cycle handling!
    css_queue: list[str] = sorted(set(parsed_stylesheets) | {
        _normalize_rel(css_name)
        for entry in manifest.values()
        for css_name in entry.get('css', [])
        if not (extension_mode and is_host_only_typst_asset(css_name))
    })
    visited_css: set[str] = set()
    verified_css_deps: list[str] = []
    while css_queue:
        css_rel = css_queue.pop(0)
        if not css_rel or css_rel in visited_css:
            continue
        visited_css.add(css_rel)
        css_file_path = bundled_file(css_rel)
        css_text = css_file_path.read_text(encoding='utf-8')
        css_base_url = urljoin(_SYNTHETIC_BASE, css_rel)
        local_imports, local_urls = _extract_css_local_dependencies(css_text)
        for imp_ref in local_imports:
            resolved_imp = _normalize_rel(imp_ref, base_url=css_base_url)
            if not resolved_imp:
                continue
            if extension_mode and is_host_only_typst_asset(resolved_imp):
                raise ValueError(f'Retained stylesheet {css_rel!r} imports stripped host-only asset {resolved_imp!r}')
            bundled_file(resolved_imp)
            verified_css_deps.append(resolved_imp)
            if resolved_imp not in visited_css:
                css_queue.append(resolved_imp)
        for url_ref in local_urls:
            resolved_url = _normalize_rel(url_ref, base_url=css_base_url)
            if not resolved_url:
                continue
            if extension_mode and is_host_only_typst_asset(resolved_url):
                raise ValueError(f'Retained stylesheet {css_rel!r} references stripped host-only asset {resolved_url!r}')
            bundled_file(resolved_url)
            verified_css_deps.append(resolved_url)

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

    dynamic = renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
    if not dynamic.is_dir():
        raise ValueError(f'Missing upstream dynamic glyph directory: {dynamic}')
    present_glyph_names = {p.name for p in dynamic.glob('*.js') if p.is_file()}
    missing_mandatory_glyphs = sorted(MANDATORY_MATHJAX_GLYPH_MODULES - present_glyph_names)
    if missing_mandatory_glyphs:
        raise ValueError(
            f'Mandatory upstream MathJax SVG glyph module(s) missing from {dynamic}: '
            f'{", ".join(missing_mandatory_glyphs)}'
        )
    expected_glyph_names = sorted(present_glyph_names | MANDATORY_MATHJAX_GLYPH_MODULES)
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
        bundled_file(emitted_file)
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
    }


def resolve_renderer_root(candidate: Path) -> Path:
    """B23-36 & B24-27: Resolve exactly ONE renderer root (`dist` or `WebRenderer`) from an
    `.app`/`.appex` bundle, a `Contents/Resources` directory, or an explicit root path.
    Recognize the Resources contract BEFORE the flat-root convenience case and reject ambiguous
    layouts combining flat entry files with named roots or dual named roots!"""
    cand = candidate.resolve()
    if not cand.is_dir():
        raise ValueError(f'Renderer bundle or Resources directory not found: {candidate}')

    def _has_flat_files(d: Path) -> bool:
        return (d / 'index.html').exists() or (d / '.vite/manifest.json').exists()

    def _resolve_from_resources(res_dir: Path) -> Path:
        dist_dir = res_dir / 'dist'
        web_dir = res_dir / 'WebRenderer'
        has_dist = dist_dir.exists()
        has_web = web_dir.exists()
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
        if has_dist and dist_dir.is_dir():
            return dist_dir.resolve()
        if has_web and web_dir.is_dir():
            return web_dir.resolve()
        if has_flat:
            raise ValueError(
                f'Unexpected flat renderer files directly under Resources directory {res_dir}; '
                'packaged bundles must place renderer files under \'dist\' or \'WebRenderer\''
            )
        raise ValueError(
            f'Missing renderer root under {res_dir}: neither \'dist\' nor \'WebRenderer\' exists'
        )

    if (cand / 'Contents/Resources').is_dir():
        return _resolve_from_resources((cand / 'Contents/Resources').resolve())
    if cand.name == 'Resources':
        return _resolve_from_resources(cand)
    if cand.name in ('dist', 'WebRenderer'):
        sibling_name = 'WebRenderer' if cand.name == 'dist' else 'dist'
        sibling = cand.parent / sibling_name
        if sibling.exists():
            raise ValueError(
                f'Conflicting renderer roots found under {cand.parent}: '
                f'both {cand.name!r} and {sibling_name!r} exist'
            )
        if cand.parent.name == 'Resources' and _has_flat_files(cand.parent):
            raise ValueError(
                f'Ambiguous renderer layout under {cand.parent}: flat index.html/.vite/manifest.json '
                f'coexists with named root {cand.name!r}'
            )
        return cand
    # Non-Resources container directory: check named child roots BEFORE flat convenience fallback!
    has_child_dist = (cand / 'dist').exists()
    has_child_web = (cand / 'WebRenderer').exists()
    has_flat = (cand / 'index.html').is_file() and (cand / '.vite/manifest.json').is_file()
    if has_child_dist or has_child_web:
        return _resolve_from_resources(cand)
    if has_flat:
        return cand
    return _resolve_from_resources(cand)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Verify production renderer asset closure.')
    parser.add_argument('bundle', nargs='?', help='Path to dist, WebRenderer, Contents/Resources, or .app bundle')
    parser.add_argument('--extension-bundle', help='Optional path to QuickLook extension WebRenderer, Contents/Resources, or .appex bundle')
    parser.add_argument('--renderer-dir', help='Explicit path to web-renderer source directory (for snapshotted invocations)')
    parser.add_argument('--resolve-root-only', action='store_true', help='Print resolved single renderer root path and exit')
    args = parser.parse_args(argv)

    renderer = Path(args.renderer_dir) if args.renderer_dir else Path(__file__).resolve().parents[2] / 'web-renderer'
    host_input = Path(args.bundle) if args.bundle else renderer / 'dist'
    host_bundle = resolve_renderer_root(host_input)
    if args.resolve_root_only:
        print(str(host_bundle))
        return
    result = verify_bundle(host_bundle, renderer, extension_mode=False)
    if args.extension_bundle:
        ext_bundle = resolve_renderer_root(Path(args.extension_bundle))
        result['extension'] = verify_bundle(ext_bundle, renderer, extension_mode=True)
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
