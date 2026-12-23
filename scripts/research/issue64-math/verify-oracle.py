"""Verify an independently compiled reference directory, not MathJax output."""
from pathlib import Path
import json
import re
import sys
import xml.etree.ElementTree as ET

def require(condition, message):
    if not condition:
        raise SystemExit(f'Oracle verification failed: {message}')


project = Path(__file__).resolve().parents[3]
oracle = Path(sys.argv[1])
manifest = json.loads((project / 'docs/research/issue64/oracle/manifest.json').read_text())
for filename, expected in [('reference', manifest['labelsExpected']),
                           ('identities', manifest['identityLabelsExpected'])]:
    labels = {}
    for line in (oracle / (filename + '.aux')).read_text().splitlines():
        if not line.startswith(r'\newlabel'):
            continue
        key = line.split('{', 1)[1].split('}', 1)[0]
        payload = line.split('}{{', 1)[1]
        labels[key] = (payload[1:] if payload.startswith('{') else payload).split('}', 1)[0]
    require(labels == expected, f'{filename}.aux labels mismatch: {labels!r}')
    log = (oracle / (filename + '.log')).read_text()
    # B21-30: Require BOTH a positive TeX/Tectonic completion marker AND absence of fatal TeX
    # errors or warnings so an empty, truncated, or Emergency-stopped compilation NEVER passes!
    require(bool(log.strip()), f'{filename}.log is empty')
    require(
        bool(re.search(r'(?m)^(?:Output written on\b|Transcript written on\b)', log)),
        f'{filename}.log missing TeX completion marker (Output/Transcript written on)'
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
ns = {'m': 'http://www.w3.org/1998/Math/MathML'}
powers = root.findall('m:mrow/m:msup', ns)
require([node.find('m:mi', ns).text for node in powers] == ['x', 'y', 'z'], 'Unexpected M13 MathML bases')
require([node.find('m:mn', ns).text for node in powers] == ['2', '2', '2'], 'Unexpected M13 MathML exponents')
require([node.text for node in root.findall('m:mrow/m:mo', ns)] == ['+', '='], 'Unexpected M13 MathML operators')
print('Independent TeX labels/log and original MathML structure passed.')
