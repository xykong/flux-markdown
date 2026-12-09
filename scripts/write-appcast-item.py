"""Insert an already-rendered item as data, without interpreting its contents."""
import argparse
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
DEFAULT_MAX_ITEMS = 15


def prune_items(xml_text, max_items):
    if max_items is None or max_items <= 0:
        return xml_text
    matches = list(re.finditer(r'[ \t]*<item\b[^>]*>.*?</item>[ \t]*\n?', xml_text, re.S))
    if len(matches) > max_items:
        kept = []
        pos = 0
        for idx, match in enumerate(matches):
            kept.append(xml_text[pos:match.start()])
            if idx < max_items:
                kept.append(match.group(0))
            pos = match.end()
        kept.append(xml_text[pos:])
        xml_text = ''.join(kept)
    # Collapse blank or whitespace-only lines left by removed trailing items.
    return re.sub(r'(?:[ \t]*\n){2,}([ \t]*</channel>)', r'\n\1', xml_text)


def write_item(path, version, item, max_items=DEFAULT_MAX_ITEMS):
    original = path.read_text()
    root = ET.fromstring(original)
    incoming = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{item}</rss>')
    if len(incoming) != 1 or incoming[0].tag != 'item':
        raise ValueError('Expected exactly one release item')
    version_tag = f'{{{SPARKLE}}}shortVersionString'
    if incoming[0].findtext(version_tag) != version:
        raise ValueError('Release item version mismatch')
    blocks = list(re.finditer(r'<item\b[^>]*>.*?</item>', original, re.S))
    if len(blocks) != len(root.findall('./channel/item')):
        raise ValueError('Ambiguous appcast item boundaries')

    # Preserve all unrelated bytes, including older signatures and descriptions.
    def keep_other(match):
        node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{match[0]}</rss>')[0]
        return '' if node.findtext(version_tag) == version else match[0]

    updated = re.sub(r'<item\b[^>]*>.*?</item>', keep_other, original, flags=re.S)
    updated, count = re.subn(r'(<language>.*?</language>)',
                            lambda match: match[0] + '\n\n' + item,
                            updated, count=1, flags=re.S)
    if count != 1:
        raise ValueError('Missing appcast language insertion point')
    updated = prune_items(updated, max_items)
    ET.fromstring(updated)  # Validate before touching the live feed.
    path.write_text(updated)


def prune_file(path, max_items=DEFAULT_MAX_ITEMS):
    original = path.read_text()
    ET.fromstring(original)
    updated = prune_items(original, max_items)
    ET.fromstring(updated)
    path.write_text(updated)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Update or prune Sparkle appcast.xml items.')
    parser.add_argument('path', type=Path)
    parser.add_argument('version', nargs='?')
    parser.add_argument('--max-items', type=int, default=DEFAULT_MAX_ITEMS,
                        help=f'Maximum items to retain in appcast.xml (default: {DEFAULT_MAX_ITEMS}; 0 keeps all)')
    parser.add_argument('--prune-only', action='store_true',
                        help='Only prune existing items to --max-items without inserting a new item')
    args = parser.parse_args(argv)
    if args.prune_only:
        prune_file(args.path, max_items=args.max_items)
    else:
        if not args.version:
            parser.error('version is required unless --prune-only is set')
        write_item(args.path, args.version, sys.stdin.read(), max_items=args.max_items)


if __name__ == '__main__':
    main()
