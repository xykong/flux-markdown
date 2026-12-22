"""Parse the bounded numeric summary emitted by macOS leaks."""
import re

_LEAK_RE = re.compile(
    r'^Process ([0-9]+): ([0-9]+) leaks? for ([0-9]+) total leaked bytes\.$',
    re.MULTILINE,
)


def leak_summary(text):
    # Require a single unambiguous summary line and reject count/bytes contradictions (B7-32).
    matches = _LEAK_RE.findall(text)
    if len(matches) != 1:
        return None
    pid, count, size = map(int, matches[0])
    if (count == 0 and size != 0) or (count > 0 and size == 0):
        return None
    return {'pid': pid, 'count': count, 'bytes': size}
