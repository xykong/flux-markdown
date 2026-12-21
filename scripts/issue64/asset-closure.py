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


class EntryAssetParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.refs = []

    def handle_starttag(self, tag, attrs):
        attr_map = dict(attrs)
        if tag == 'script' and attr_map.get('src'):
            self.refs.append(attr_map['src'])
        elif tag == 'link' and attr_map.get('href'):
            rel = (attr_map.get('rel') or '').lower()
            if any(token in rel.split() for token in ('stylesheet', 'modulepreload', 'preload', 'icon')):
                self.refs.append(attr_map['href'])


def is_host_only_typst_asset(rel_path: str) -> bool:
    normalized = rel_path.lstrip('./')
    return any(pattern.match(normalized) for pattern in HOST_ONLY_TYPST_PATTERNS)


def verify_bundle(bundle: Path, renderer: Path, *, extension_mode: bool = False):
    bundle = bundle.resolve()
    if not bundle.is_dir():
        raise ValueError(f'Bundle directory not found: {bundle}')

    def bundled_file(name: str) -> Path:
        clean = name.lstrip('/')
        if clean.startswith('./'):
            clean = clean[2:]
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
        clean_ref = ref.split('#', 1)[0].split('?', 1)[0]
        if clean_ref:
            bundled_file(clean_ref)
            entry_refs.append(clean_ref)
    if not entry_refs:
        raise ValueError('index.html contains no local script or stylesheet references')

    # 2. Verify Vite manifest closure.
    manifest_path = bundled_file('.vite/manifest.json')
    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    bootstrap = manifest['index.html']
    early = bootstrap.get('imports', [])
    if not early or 'renderer-compat' not in manifest[early[0]]['file']:
        raise ValueError('Renderer dependencies may execute before compatibility setup')
    if manifest[early[0]].get('imports') or manifest[early[0]].get('dynamicImports'):
        raise ValueError('Compatibility chunk must remain dependency-free')

    stripped_verified = []
    for key, entry in manifest.items():
        files = [entry['file']] + entry.get('css', []) + entry.get('assets', [])
        for name in files:
            if extension_mode and is_host_only_typst_asset(name):
                candidate = (bundle / name).resolve()
                if candidate.exists():
                    raise ValueError(f'Host-only Typst asset leaked into QuickLook extension bundle: {name}')
                stripped_verified.append(name)
            else:
                bundled_file(name)
        for dependency in entry.get('imports', []) + entry.get('dynamicImports', []):
            if dependency not in manifest:
                raise ValueError(f'Missing module dependency: {key} -> {dependency}')

    if extension_mode:
        # Also scan assets/ directly so unmanifested Typst WASM/fonts cannot sneak into the extension.
        assets_dir = bundle / 'assets'
        if assets_dir.is_dir():
            for child in assets_dir.iterdir():
                rel = f'assets/{child.name}'
                if is_host_only_typst_asset(rel):
                    raise ValueError(f'Host-only Typst asset present in QuickLook extension assets: {rel}')
        if not stripped_verified:
            raise ValueError('Extension bundle check expected at least one stripped host-only Typst asset in manifest')

    # 3. Verify all upstream dynamic MathJax SVG glyph modules are bundled.
    dynamic = renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic'
    modules = []
    for original in sorted(dynamic.glob('*.js')):
        key = original.relative_to(renderer).as_posix()
        if key not in manifest:
            raise ValueError(f'Unbundled SVG glyph module: {key}')
        modules.append(manifest[key]['file'])
    if not modules:
        raise ValueError('No upstream dynamic glyph modules found')

    # 4. Verify EVERY notice/license file in web-renderer/public/licenses/ is bundled verbatim.
    public_licenses_dir = renderer / 'public/licenses'
    expected_licenses = sorted(p.name for p in public_licenses_dir.iterdir() if p.is_file())
    if not expected_licenses:
        raise ValueError('No license files found in web-renderer/public/licenses')
    licenses = {}
    for name in expected_licenses:
        packaged = bundled_file('licenses/' + name).read_bytes()
        if packaged != (public_licenses_dir / name).read_bytes():
            raise ValueError(f'Changed packaged attribution: {name}')
        licenses[name] = hashlib.sha256(packaged).hexdigest()

    return {
        'mode': 'extension' if extension_mode else 'host',
        'entryRefs': entry_refs,
        'modules': modules,
        'manifestEntries': len(manifest),
        'licenses': licenses,
        'strippedHostOnlyAssets': sorted(set(stripped_verified)),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description='Verify production renderer asset closure.')
    parser.add_argument('bundle', nargs='?', help='Path to dist or host WebRenderer directory')
    parser.add_argument('--extension-bundle', help='Optional path to QuickLook extension WebRenderer directory')
    args = parser.parse_args(argv)

    renderer = Path(__file__).resolve().parents[2] / 'web-renderer'
    host_bundle = Path(args.bundle) if args.bundle else renderer / 'dist'
    result = verify_bundle(host_bundle, renderer, extension_mode=False)
    if args.extension_bundle:
        result['extension'] = verify_bundle(Path(args.extension_bundle), renderer, extension_mode=True)
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
