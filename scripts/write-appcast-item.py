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


def _mask_xml_comments(xml_text: str) -> str:
    """Replace XML comment bodies with same-length spaces so commented <item> examples never match (B10-28)."""
    return re.sub(r'<!--.*?-->', lambda m: ' ' * len(m.group(0)), xml_text, flags=re.S)


def _channel_item_identity(node: ET.Element):
    return (
        node.findtext(f'{{{SPARKLE}}}shortVersionString'),
        node.findtext(f'{{{SPARKLE}}}version'),
        node.findtext('title'),
    )


def _find_verified_channel_item_matches(xml_text: str, *, include_ws: bool = False):
    """Locate exact text spans of real `./channel/item` children, rejecting commented or ambiguous matches (B10-28)."""
    root = ET.fromstring(xml_text)
    channel_items = root.findall('./channel/item')
    masked = _mask_xml_comments(xml_text)
    pattern = r'[ \t]*<item\b[^>]*>.*?</item>[ \t]*(?:\r?\n)?' if include_ws else r'<item\b[^>]*>.*?</item>'
    matches = list(re.finditer(pattern, masked, re.S))
    if len(matches) != len(channel_items):
        raise ValueError(
            f'Ambiguous appcast item boundaries (regex matched {len(matches)}, XML channel has {len(channel_items)} items)'
        )
    identities = []
    for idx, (m, xml_node) in enumerate(zip(matches, channel_items)):
        raw_slice = xml_text[m.start():m.end()]
        parsed = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw_slice}</rss>')
        if len(parsed) != 1 or parsed[0].tag != 'item':
            raise ValueError(f'Ambiguous appcast item block at index {idx}')
        expected_id = _channel_item_identity(xml_node)
        actual_id = _channel_item_identity(parsed[0])
        if actual_id != expected_id:
            raise ValueError(f'Appcast item boundary identity mismatch at index {idx}: {actual_id!r} != {expected_id!r}')
        identities.append(expected_id)
    return matches, identities


def prune_items(xml_text, max_items):
    if max_items is None or max_items <= 0:
        return xml_text
    matches, identities = _find_verified_channel_item_matches(xml_text, include_ws=True)
    expected_count = min(len(matches), max_items)
    if len(matches) > max_items:
        kept = []
        pos = 0
        for idx, match in enumerate(matches):
            kept.append(xml_text[pos:match.start()])
            if idx < max_items:
                kept.append(xml_text[match.start():match.end()])
            pos = match.end()
        kept.append(xml_text[pos:])
        xml_text = ''.join(kept)
    eol = '\r\n' if '\r\n' in xml_text else '\n'
    # Collapse blank or whitespace-only lines left by removed trailing items while preserving file EOL style.
    pruned = re.sub(r'(?:[ \t]*\r?\n){2,}([ \t]*</channel>)', lambda m: eol + m.group(1), xml_text)
    after_root = ET.fromstring(pruned)
    after_ids = [_channel_item_identity(node) for node in after_root.findall('./channel/item')]
    if len(after_ids) != expected_count or after_ids != identities[:expected_count]:
        raise ValueError(
            f'Appcast prune verification failed: expected {expected_count} retained items {identities[:expected_count]!r}, got {after_ids!r}'
        )
    return pruned


def _extract_item_blocks(xml_text: str):
    matches, _ = _find_verified_channel_item_matches(xml_text, include_ws=False)
    version_tag = f'{{{SPARKLE}}}shortVersionString'
    items = []
    for m in matches:
        raw = xml_text[m.start():m.end()]
        node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw}</rss>')[0]
        items.append((node.findtext(version_tag), raw))
    ws_matches, _ = _find_verified_channel_item_matches(xml_text, include_ws=True)
    parts = []
    pos = 0
    for m in ws_matches:
        parts.append(xml_text[pos:m.start()])
        pos = m.end()
    parts.append(xml_text[pos:])
    skeleton = ''.join(parts)
    skeleton = re.sub(r'(?:[ \t]*\r?\n)+', '\n', skeleton).strip()
    return skeleton, items


def _validate_managed_target_item(raw_item: str, target_version: str) -> None:
    """Reject duplicate, missing, or delivery-restricting fields/attributes on a target appcast <item> (B7-10, B12-18)."""
    node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw_item}</rss>')[0]
    ns = {'s': SPARKLE}
    if node.attrib:
        raise ValueError(f'Target appcast <item> for {target_version} contains unexpected attributes: {sorted(node.attrib.keys())!r}')
    allowed_child_tags = {
        'title',
        'link',
        'pubDate',
        'description',
        f'{{{SPARKLE}}}version',
        f'{{{SPARKLE}}}shortVersionString',
        f'{{{SPARKLE}}}minimumSystemVersion',
        'enclosure',
    }
    for child in list(node):
        if child.tag not in allowed_child_tags:
            raise ValueError(
                f'Target appcast item for {target_version} contains unexpected/delivery-restricting element <{child.tag}>'
            )
        if child.tag != 'enclosure' and child.attrib:
            raise ValueError(
                f'Target appcast item <{child.tag}> for {target_version} contains unexpected attributes: {sorted(child.attrib.keys())!r}'
            )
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
        allowed_enc_attrs = {'url', 'length', 'type', f'{{{SPARKLE}}}edSignature'}
        extra_enc_attrs = sorted(set(enclosures[0].attrib.keys()) - allowed_enc_attrs)
        if extra_enc_attrs:
            raise ValueError(f'Target appcast item <enclosure> for {target_version} contains unexpected attributes: {extra_enc_attrs!r}')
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
    matches, _ = _find_verified_channel_item_matches(original, include_ws=False)

    # Preserve all unrelated bytes (including exact CRLF/LF line endings and XML comments),
    # while removing any existing real channel item for `version` together with its separating blank lines (B9-73, B10-28).
    masked = _mask_xml_comments(original)
    padded_matches = list(re.finditer(r'(?:[ \t]*\r?\n)*[ \t]*<item\b[^>]*>.*?</item>', masked, re.S))
    if len(padded_matches) != len(matches):
        raise ValueError('Ambiguous appcast item boundaries')
    rebuilt = []
    pos = 0
    for pm, bare_m in zip(padded_matches, matches):
        raw_bare = original[bare_m.start():bare_m.end()]
        node = ET.fromstring(f'<rss xmlns:sparkle="{SPARKLE}">{raw_bare}</rss>')[0]
        rebuilt.append(original[pos:pm.start()])
        if node.findtext(version_tag) != version:
            rebuilt.append(original[pm.start():pm.end()])
        pos = pm.end()
    rebuilt.append(original[pos:])
    updated = ''.join(rebuilt)
    # Locate the real `./channel/language` element using comment-masked XML bounds so a commented
    # `<!-- <language>...</language> -->` example can NEVER absorb the inserted item (B11-14).
    updated_root = ET.fromstring(updated)
    channel_langs = updated_root.findall('./channel/language')
    masked_updated = _mask_xml_comments(updated)
    lang_matches = list(re.finditer(r'<language\b[^>]*>.*?</language>', masked_updated, re.S))
    if len(channel_langs) != 1 or len(lang_matches) != 1:
        raise ValueError(
            f'Ambiguous or missing appcast language insertion point '
            f'(XML channel languages={len(channel_langs)}, uncommented matches={len(lang_matches)})'
        )
    lang_end = lang_matches[0].end()
    updated = updated[:lang_end] + eol + eol + item_clean + updated[lang_end:]
    updated = prune_items(updated, max_items)
    # Validate parsed XML AND require exactly one active channel item with the exact expected identity
    # before touching the live feed (B11-14).
    final_root = ET.fromstring(updated)
    expected_identity = _channel_item_identity(incoming[0])
    final_matching = [
        _channel_item_identity(node)
        for node in final_root.findall('./channel/item')
        if node.findtext(version_tag) == version
    ]
    if final_matching != [expected_identity]:
        raise ValueError(
            f'Appcast write verification failed: expected single active item {expected_identity!r}, '
            f'found {final_matching!r}'
        )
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
