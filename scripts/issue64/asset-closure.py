"""Verify emitted HTML entry, Vite module graph, license attributions, and optional Quick Look bundle stripping."""
import argparse
import hashlib
import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path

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


def _normalize_rel(ref: str) -> str:
    clean = ref.split('#', 1)[0].split('?', 1)[0].lstrip('/')
    if clean.startswith('./'):
        clean = clean[2:]
    return clean


class EntryAssetParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.refs = []
        self.module_scripts = []
        self.stylesheets = []
        # B21-27: Ignore inert `<template>` (and `<noscript>`) subtrees so non-executing markup
        # can NEVER satisfy active entry module or stylesheet requirements!
        self._inert_depth = 0

    def handle_starttag(self, tag, attrs):
        tag_l = tag.lower()
        if tag_l == 'template':
            self._inert_depth += 1
            return
        if self._inert_depth > 0:
            return
        attr_map = dict(attrs)
        if tag_l == 'script' and attr_map.get('src'):
            src = attr_map['src']
            self.refs.append(src)
            if (attr_map.get('type') or '').strip().lower() == 'module':
                self.module_scripts.append(src)
        elif tag_l == 'link' and attr_map.get('href'):
            rel_tokens = set((attr_map.get('rel') or '').lower().split())
            if rel_tokens & {'stylesheet', 'modulepreload', 'preload', 'icon'}:
                href = attr_map['href']
                self.refs.append(href)
                if 'stylesheet' in rel_tokens:
                    self.stylesheets.append(href)

    def handle_endtag(self, tag):
        if tag.lower() == 'template' and self._inert_depth > 0:
            self._inert_depth -= 1


def is_host_only_typst_asset(rel_path: str) -> bool:
    normalized = rel_path.lstrip('./')
    return any(pattern.match(normalized) for pattern in HOST_ONLY_TYPST_PATTERNS)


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

    # 1. Verify actual emitted index.html and every script/link asset it references.
    index_path = bundled_file('index.html')
    index_html = index_path.read_text(encoding='utf-8')
    parser = EntryAssetParser()
    parser.feed(index_html)
    entry_refs = []
    for ref in parser.refs:
        if re.match(r'^(?:https?:|data:|blob:)', ref, re.I):
            raise ValueError(f'Unexpected external reference in index.html: {ref}')
        clean_ref = _normalize_rel(ref)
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
    parsed_module_scripts = [_normalize_rel(s) for s in parser.module_scripts]
    if expected_entry_script not in parsed_module_scripts:
        raise ValueError(
            f'index.html is missing required <script type="module" src="..."> for entry {expected_entry_script!r} '
            f'(found module scripts: {parsed_module_scripts!r})'
        )

    parsed_stylesheets = set(_normalize_rel(s) for s in parser.stylesheets)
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
        # Also scan assets/ directly so unmanifested Typst WASM/fonts cannot sneak into the extension.
        assets_dir = bundle / 'assets'
        if assets_dir.is_dir():
            for child in assets_dir.iterdir():
                rel = f'assets/{child.name}'
                if is_host_only_typst_asset(rel):
                    raise ValueError(f'Host-only Typst asset present in QuickLook extension assets: {rel}')
        if not stripped_verified:
            raise ValueError('Extension bundle check expected at least one stripped host-only Typst asset in manifest')

    # 3. Verify all upstream dynamic MathJax SVG glyph modules are present in the source inventory
    # AND bundled in the Vite manifest (B21-28: enforce pinned 40-module inventory independently!).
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
    for glyph_name in expected_glyph_names:
        key = f'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/{glyph_name}'
        if key not in manifest:
            raise ValueError(f'Unbundled SVG glyph module: {key}')
        bundled_file(manifest[key]['file'])
        modules.append(manifest[key]['file'])
    if len(modules) < len(MANDATORY_MATHJAX_GLYPH_MODULES):
        raise ValueError('Incomplete upstream dynamic glyph modules inventory')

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
        'modules': modules,
        'glyphModuleNames': expected_glyph_names,
        'manifestEntries': len(manifest),
        'licenses': licenses,
        'strippedHostOnlyAssets': sorted(set(stripped_verified)),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description='Verify production renderer asset closure.')
    parser.add_argument('bundle', nargs='?', help='Path to dist or host WebRenderer directory')
    parser.add_argument('--extension-bundle', help='Optional path to QuickLook extension WebRenderer directory')
    parser.add_argument('--renderer-dir', help='Explicit path to web-renderer source directory (for snapshotted invocations)')
    args = parser.parse_args(argv)

    renderer = Path(args.renderer_dir) if args.renderer_dir else Path(__file__).resolve().parents[2] / 'web-renderer'
    host_bundle = Path(args.bundle) if args.bundle else renderer / 'dist'
    result = verify_bundle(host_bundle, renderer, extension_mode=False)
    if args.extension_bundle:
        result['extension'] = verify_bundle(Path(args.extension_bundle), renderer, extension_mode=True)
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
