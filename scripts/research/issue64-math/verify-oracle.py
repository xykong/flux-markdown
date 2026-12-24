"""Verify an independently compiled reference directory, not MathJax output."""
from __future__ import annotations

from pathlib import Path
import json
import re
import sys
import xml.etree.ElementTree as ET


def require(condition, message):
    if not condition:
        raise SystemExit(f'Oracle verification failed: {message}')


def _read_brace_group(text: str, start: int) -> tuple[str, int]:
    """Read one balanced `{...}` group starting at `start` and return (inner_text, next_index)."""
    if start >= len(text) or text[start] != '{':
        raise ValueError(f'Expected "{{" at index {start} in {text!r}')
    depth = 0
    out = []
    idx = start
    while idx < len(text):
        ch = text[idx]
        if ch == '{':
            if depth > 0:
                out.append(ch)
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return ''.join(out), idx + 1
            out.append(ch)
        else:
            out.append(ch)
        idx += 1
    raise ValueError(f'Unbalanced braces in {text!r}')


def parse_aux_newlabels(aux_text: str, filename: str) -> dict[str, str]:
    """B22-63 & B24-39: Parse full balanced `\\newlabel{key}{{num}{page}[{title}{anchor}{extra}]}`
    structure, requiring at least the number and page groups, consuming supported optional groups
    strictly to the end of outer_payload, rejecting stray text and duplicate keys."""
    labels: dict[str, str] = {}
    for lineno, raw_line in enumerate(aux_text.splitlines(), start=1):
        line = raw_line.strip()
        if not line.startswith(r'\newlabel'):
            continue
        rest_start = len(r'\newlabel')
        try:
            key, pos = _read_brace_group(line, rest_start)
            outer_payload, pos = _read_brace_group(line, pos)
            if line[pos:].strip():
                raise ValueError(f'Unexpected trailing tokens after \\newlabel: {line[pos:]!r}')
            inner_payload = outer_payload.strip()
            inner_pos = 0
            groups: list[str] = []
            while inner_pos < len(inner_payload):
                while inner_pos < len(inner_payload) and inner_payload[inner_pos].isspace():
                    inner_pos += 1
                if inner_pos >= len(inner_payload):
                    break
                grp, inner_pos = _read_brace_group(inner_payload, inner_pos)
                groups.append(grp)
            # Require at least {num} and {page}; standard hyperref/nameref emits up to 5 groups.
            if len(groups) < 2:
                raise ValueError(f'Expected at least {{num}}{{page}} groups in \\newlabel payload, got {len(groups)}: {outer_payload!r}')
            if len(groups) > 5:
                raise ValueError(f'Unexpected excess groups ({len(groups)}) in \\newlabel payload: {outer_payload!r}')
            first_group = groups[0]
            # Some LaTeX formats wrap the label number in an extra brace group `{{num}}`.
            num_text = first_group.strip()
            if num_text.startswith('{') and num_text.endswith('}'):
                inner, end_pos = _read_brace_group(num_text, 0)
                if end_pos == len(num_text):
                    num_text = inner.strip()
        except ValueError as exc:
            require(False, f'Malformed \\newlabel in {filename}.aux line {lineno}: {exc}')
        require(bool(key), f'Empty \\newlabel key in {filename}.aux line {lineno}')
        require(key not in labels, f'Duplicate \\newlabel key {key!r} in {filename}.aux line {lineno}')
        labels[key] = num_text
    return labels


MATHML_NS = 'http://www.w3.org/1998/Math/MathML'
MATHML_PREFIX = f'{{{MATHML_NS}}}'


def normalize_mathml_tree(elem: ET.Element):
    """B22-64 & B23-48: Build an exact ordered normalized MathML tree preserving arity, operand
    order, AND verifying the exact expanded MathML namespace `{http://www.w3.org/1998/Math/MathML}`
    on EVERY element recursively (rejecting namespace resets and foreign-namespace descendants)."""
    require(
        elem.tag.startswith(MATHML_PREFIX) and len(elem.tag) > len(MATHML_PREFIX),
        f'Element is not in MathML namespace {MATHML_NS!r}: {elem.tag!r}',
    )
    tag = elem.tag[len(MATHML_PREFIX):]
    children = [normalize_mathml_tree(child) for child in list(elem)]
    text = (elem.text or '').strip()
    if children:
        # Reject unexpected stray non-whitespace text mixed between child elements.
        require(not text, f'Unexpected mixed text {text!r} inside MathML <{tag}>')
        for child in list(elem):
            tail = (child.tail or '').strip()
            require(not tail, f'Unexpected trailing text {tail!r} inside MathML <{tag}>')
        return (elem.tag, '', children)
    return (elem.tag, text, [])


EXPECTED_M13_TREE = (
    f'{MATHML_PREFIX}math',
    '',
    [
        (
            f'{MATHML_PREFIX}mrow',
            '',
            [
                (f'{MATHML_PREFIX}msup', '', [(f'{MATHML_PREFIX}mi', 'x', []), (f'{MATHML_PREFIX}mn', '2', [])]),
                (f'{MATHML_PREFIX}mo', '+', []),
                (f'{MATHML_PREFIX}msup', '', [(f'{MATHML_PREFIX}mi', 'y', []), (f'{MATHML_PREFIX}mn', '2', [])]),
                (f'{MATHML_PREFIX}mo', '=', []),
                (f'{MATHML_PREFIX}msup', '', [(f'{MATHML_PREFIX}mi', 'z', []), (f'{MATHML_PREFIX}mn', '2', [])]),
            ],
        )
    ],
)


project = Path(__file__).resolve().parents[3]


def verify_oracle(oracle: Path) -> None:
    manifest = json.loads((project / 'docs/research/issue64/oracle/manifest.json').read_text())
    for filename, expected in [('reference', manifest['labelsExpected']),
                               ('identities', manifest['identityLabelsExpected'])]:
        labels = parse_aux_newlabels((oracle / (filename + '.aux')).read_text(), filename)
        require(labels == expected, f'{filename}.aux labels mismatch: {labels!r}')
        log = (oracle / (filename + '.log')).read_text()
        # B21-30, B22-63 & B28-60: Require exact job-specific `Output written on <filename>.pdf`
        # token followed by whitespace/parenthesis or EOL (rejecting `.pdf.bak` / `.pdf-old`)!
        require(bool(log.strip()), f'{filename}.log is empty')
        output_re = re.compile(rf'(?m)^Output written on\s+(?:\./)?{re.escape(filename)}\.pdf(?=[ \t]*(?:\(|$))')
        require(
            bool(output_re.search(log)),
            f'{filename}.log missing job-specific PDF output confirmation ("Output written on {filename}.pdf")',
        )
        require(
            not re.search(
                r'(?m)(?:^!\s+|Emergency stop\.|Fatal error|LaTeX Error:|Undefined control sequence|No pages of output\.|Missing character|LaTeX Warning:|Overfull|Underfull)',
                log,
            ),
            f'{filename}.log contains TeX warnings/errors',
        )
    cases = json.loads((project / 'docs/research/issue64/math-cases.json').read_text())
    root = ET.fromstring(next(case['tex'] for case in cases if case['id'] == 'M13'))
    require(root.tag == f'{MATHML_PREFIX}math', f'Unexpected M13 MathML root tag: {root.tag!r}')
    actual_tree = normalize_mathml_tree(root)
    require(actual_tree == EXPECTED_M13_TREE, f'Unexpected M13 MathML ordered tree: {actual_tree!r}')
    print('Independent TeX labels/log and original MathML structure passed.')


if __name__ == '__main__':
    verify_oracle(Path(sys.argv[1]))
