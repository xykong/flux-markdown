"""Insert an already-rendered item as data, without interpreting its contents."""
import argparse
import os
from pathlib import Path
import re
import sys
import tempfile
import xml.etree.ElementTree as ET

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
DEFAULT_MAX_ITEMS = 15


def _read_exact_text(path: Path) -> str:
    """Read UTF-8 text preserving exact original CRLF/LF line endings (B9-73)."""
    return path.read_bytes().decode('utf-8')


def _atomic_write_text(path: Path, text: str) -> None:
    """Atomically write UTF-8 bytes preserving exact CRLF/LF line endings (B9-73)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(text.encode('utf-8'))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def prune_items(xml_text, max_items):
    if max_items is None or max_items <= 0:
        return xml_text
    matches = list(re.finditer(r'[ \t]*<item\b[^>]*>.*?</item>[ \t]*(?:\r?\n)?', xml_text, re.S))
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
    eol = '\r\n' if '\r\n' in xml_text else '\n'
    # Collapse blank or whitespace-only lines left by removed trailing items while preserving file EOL style.
    return re.sub(r'(?:[ \t]*\r?\n){2,}([ \t]*</channel>)', lambda m: eol + m.group(1), xml_text)


def _extract_item_blocks(xml_text: str):
    root = ET.fromstring(xml_text)
    blocks = list(re.finditer(r'<item\b[^>]*>.*?</item>', xml_text, re.S))
    if len(blocks) != len(root.findall('./channel/item')):
        raise ValueError('Ambiguous appcast item boundaries')
    version_tag = f'{{{SPARKLE}}}shortVersionString'
    items = []
    for m in blocks:
        raw = m.group(0)
        node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw}</rss>')[0]
        items.append((node.findtext(version_tag), raw))
    skeleton = re.sub(r'[ \t]*<item\b[^>]*>.*?</item>[ \t]*(?:\r?\n)?', '', xml_text, flags=re.S)
    skeleton = re.sub(r'(?:[ \t]*\r?\n)+', '\n', skeleton).strip()
    return skeleton, items


def _validate_managed_target_item(raw_item: str, target_version: str) -> None:
    """Reject duplicate/conflicting managed fields on a target appcast <item> (B7-10)."""
    node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw_item}</rss>')[0]
    ns = {'s': SPARKLE}
    for tag, use_ns in (
        ('title', False),
        ('link', False),
        ('pubDate', False),
        ('description', False),
        ('s:version', True),
        ('s:shortVersionString', True),
        ('s:minimumSystemVersion', True),
        ('enclosure', False),
    ):
        found = node.findall(tag, namespaces=ns) if use_ns else node.findall(tag)
        if len(found) > 1:
            raise ValueError(f'Target appcast item for {target_version} contains duplicate <{tag}> elements ({len(found)})')
    sv = node.findall('s:shortVersionString', namespaces=ns)
    if len(sv) != 1 or (sv[0].text or '').strip() != target_version:
        raise ValueError(f'Target appcast item shortVersionString mismatch for {target_version}')
    titles = node.findall('title')
    if titles and (titles[0].text or '').strip() != f'Version {target_version}':
        raise ValueError(f'Target appcast item title must be "Version {target_version}" (got {(titles[0].text or "")!r})')
    min_sys = node.findall('s:minimumSystemVersion', namespaces=ns)
    if min_sys and (min_sys[0].text or '').strip() != '11.0':
        raise ValueError(f'Target appcast item minimumSystemVersion must be 11.0 (got {(min_sys[0].text or "")!r})')
    enclosures = node.findall('enclosure')
    if enclosures:
        enc_type = enclosures[0].get('type')
        if enc_type is not None and enc_type != 'application/octet-stream':
            raise ValueError(f'Target appcast item enclosure MIME type must be application/octet-stream (got {enc_type!r})')


def verify_baseline_diff(
    current_path: Path,
    baseline_path: Path,
    target_version: str,
    max_items: int = DEFAULT_MAX_ITEMS,
    require_target: bool = False,
) -> None:
    """Verify current_path differs from baseline_path ONLY by target_version and optional retention pruning."""
    base_text = _read_exact_text(baseline_path)
    curr_text = _read_exact_text(current_path)
    base_skel, base_items = _extract_item_blocks(base_text)
    curr_skel, curr_items = _extract_item_blocks(curr_text)
    curr_targets = [raw for ver, raw in curr_items if ver == target_version]
    if require_target and len(curr_targets) != 1:
        raise ValueError(f'Expected exactly 1 appcast item for target version {target_version} (found {len(curr_targets)})')
    if len(curr_targets) == 1:
        _validate_managed_target_item(curr_targets[0], target_version)
    if base_text == curr_text:
        return
    if base_skel != curr_skel:
        raise ValueError('Unexpected edits outside <item> entries in appcast.xml')

    base_others = [raw for ver, raw in base_items if ver != target_version]
    curr_others = [raw for ver, raw in curr_items if ver != target_version]

    if len(curr_targets) > 1:
        raise ValueError(f'Multiple appcast items found for target version {target_version}')

    expected_other_count = len(base_others)
    if max_items and max_items > 0:
        limit_for_others = max(0, max_items - len(curr_targets))
        expected_other_count = min(expected_other_count, limit_for_others)

    if curr_others != base_others[:len(curr_others)] or len(curr_others) not in (len(base_others), expected_other_count):
        raise ValueError('Unexpected edits to unrelated historical items in appcast.xml')


def write_item(path, version, item, max_items=DEFAULT_MAX_ITEMS):
    original = _read_exact_text(path)
    eol = '\r\n' if '\r\n' in original else '\n'
    item_clean = item.strip('\r\n')
    if eol == '\r\n':
        item_clean = item_clean.replace('\r\n', '\n').replace('\n', '\r\n')
    root = ET.fromstring(original)
    incoming = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{item_clean}</rss>')
    if len(incoming) != 1 or incoming[0].tag != 'item':
        raise ValueError('Expected exactly one release item')
    version_tag = f'{{{SPARKLE}}}shortVersionString'
    if incoming[0].findtext(version_tag) != version:
        raise ValueError('Release item version mismatch')
    blocks = list(re.finditer(r'<item\b[^>]*>.*?</item>', original, re.S))
    if len(blocks) != len(root.findall('./channel/item')):
        raise ValueError('Ambiguous appcast item boundaries')

    # Preserve all unrelated bytes (including exact CRLF/LF line endings of historical items),
    # while removing any existing item for `version` together with its separating blank lines (B9-73).
    def keep_other(match):
        node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{match[0]}</rss>')[0]
        return '' if node.findtext(version_tag) == version else match[0]

    updated = re.sub(r'(?:[ \t]*\r?\n)*[ \t]*<item\b[^>]*>.*?</item>', keep_other, original, flags=re.S)
    updated, count = re.subn(r'(<language>.*?</language>)',
                            lambda match: match[0] + eol + eol + item_clean,
                            updated, count=1, flags=re.S)
    if count != 1:
        raise ValueError('Missing appcast language insertion point')
    updated = prune_items(updated, max_items)
    ET.fromstring(updated)  # Validate before touching the live feed.
    _atomic_write_text(path, updated)


def prune_file(path, max_items=DEFAULT_MAX_ITEMS):
    original = _read_exact_text(path)
    ET.fromstring(original)
    updated = prune_items(original, max_items)
    ET.fromstring(updated)
    _atomic_write_text(path, updated)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Update, prune, or verify Sparkle appcast.xml items.')
    parser.add_argument('path', type=Path)
    parser.add_argument('version', nargs='?')
    parser.add_argument('--max-items', type=int, default=DEFAULT_MAX_ITEMS,
                        help=f'Maximum items to retain in appcast.xml (default: {DEFAULT_MAX_ITEMS}; 0 keeps all)')
    parser.add_argument('--prune-only', action='store_true',
                        help='Only prune existing items to --max-items without inserting a new item')
    parser.add_argument('--verify-baseline', type=Path, default=None,
                        help='Verify path differs from baseline XML only by version insert/replace and retention pruning')
    parser.add_argument('--require-target', action='store_true',
                        help='Require target version to appear uniquely in path during --verify-baseline')
    args = parser.parse_args(argv)
    if args.verify_baseline is not None:
        if not args.version:
            parser.error('version is required with --verify-baseline')
        verify_baseline_diff(
            args.path,
            args.verify_baseline,
            args.version,
            max_items=args.max_items,
            require_target=args.require_target,
        )
    elif args.prune_only:
        prune_file(args.path, max_items=args.max_items)
    else:
        if not args.version:
            parser.error('version is required unless --prune-only is set')
        write_item(args.path, args.version, sys.stdin.read(), max_items=args.max_items)


if __name__ == '__main__':
    main()
