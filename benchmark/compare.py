#!/usr/bin/env python3
"""Compare two benchmark result sets and print a regression/improvement table."""

import json
import math
import re
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

RESULTS_DIR = Path(__file__).parent / "results"
_ISO8601_UTC_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$"
)


def parse_iso8601_utc_timestamp(ts: object, label: str) -> str:
    """R48 F-05: Strictly validate an ISO-8601 timezone-aware timestamp and return its UTC YYYY-MM-DD date."""
    if not isinstance(ts, str) or not ts or ts != ts.strip():
        raise ValueError(f"{label}: missing or non-string 'meta.timestamp'")
    m = _ISO8601_UTC_RE.fullmatch(ts)
    if not m:
        raise ValueError(f"{label}: malformed ISO-8601 'meta.timestamp': {ts!r}")
    base, frac, tz = m.groups()
    if tz != "Z":
        # R59 B-F24: Strictly validate timezone offset hours (00-23) and minutes (00-59) BEFORE
        # datetime.fromisoformat (which on Python 3.14 normalizes e.g. +00:99 into the previous day!).
        tz_hours = int(tz[1:3])
        tz_minutes = int(tz[4:6])
        if tz_hours > 23 or tz_minutes > 59:
            raise ValueError(f"{label}: invalid timezone offset in 'meta.timestamp': {ts!r}")
    frac_part = f".{(frac + '000000')[:6]}" if frac else ""
    tz_part = "+00:00" if tz == "Z" else tz
    try:
        parsed = datetime.fromisoformat(f"{base}{frac_part}{tz_part}")
    except ValueError as exc:
        raise ValueError(f"{label}: invalid calendar/clock 'meta.timestamp' {ts!r}: {exc}")
    if parsed.tzinfo is None:
        raise ValueError(f"{label}: timezone-naive 'meta.timestamp': {ts!r}")
    return parsed.astimezone(timezone.utc).strftime("%Y-%m-%d")


def load(path: Path) -> dict:
    with open(path) as f:
        return json.load(f)


def _positive_finite_float(val) -> Optional[float]:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return None
    try:
        f = float(val)
    except (OverflowError, ValueError):
        return None
    if not math.isfinite(f) or f <= 0:
        return None
    return f


def extract_warm_median(result: dict, metric: str = "t2_roundtrip") -> Optional[float]:
    if not isinstance(result, dict):
        return None
    warm = result.get("warm")
    if isinstance(warm, dict):
        if metric in warm:
            sub = warm[metric]
            if isinstance(sub, dict):
                return _positive_finite_float(sub.get("median"))
            return None
        return _positive_finite_float(warm.get("median"))
    return None


def fmt_delta(before: Optional[float], after: Optional[float]) -> str:
    if before is None or after is None or before <= 0:
        return "N/A"
    delta = after - before
    pct = delta / before * 100
    if delta > 0:
        arrow = "▲"
    elif delta < 0:
        arrow = "▼"
    else:
        return "0.0% (0.0ms)"
    return f"{arrow}{abs(pct):.1f}% ({delta:+.1f}ms)"


def validate_and_index_results(payload: object, label: str) -> tuple[str, str, dict]:
    """B17: Require dict payload, valid meta layer/timestamp, nonempty results, and unique nonempty fixture IDs."""
    if not isinstance(payload, dict):
        raise ValueError(f"{label}: top-level JSON must be an object")
    meta = payload.get("meta")
    if not isinstance(meta, dict):
        raise ValueError(f"{label}: missing or non-object 'meta'")
    layer = meta.get("layer")
    if not isinstance(layer, str) or not layer.strip():
        raise ValueError(f"{label}: missing or empty 'meta.layer'")
    ts_str = parse_iso8601_utc_timestamp(meta.get("timestamp"), label)
    results = payload.get("results")
    if not isinstance(results, list) or len(results) == 0:
        raise ValueError(f"{label}: 'results' must be a non-empty list")
    indexed = {}
    for idx, row in enumerate(results):
        if not isinstance(row, dict):
            raise ValueError(f"{label}: results[{idx}] must be an object")
        fixture = row.get("fixture")
        if not isinstance(fixture, str) or not fixture.strip():
            raise ValueError(f"{label}: results[{idx}] has missing or empty 'fixture'")
        if fixture in indexed:
            raise ValueError(f"{label}: duplicate fixture identifier {fixture!r} in results")
        indexed[fixture] = row
    return layer.strip(), ts_str, indexed


def compare(before_path: Path, after_path: Path):
    before = load(before_path)
    after = load(after_path)

    try:
        b_layer, b_ts, b_results = validate_and_index_results(before, str(before_path))
        a_layer, a_ts, a_results = validate_and_index_results(after, str(after_path))
    except ValueError as exc:
        sys.stderr.write(f"ERROR: invalid benchmark input: {exc}\n")
        sys.exit(2)

    if b_layer != a_layer:
        sys.stderr.write(f"ERROR: incompatible benchmark layers ({b_layer!r} vs {a_layer!r})\n")
        sys.exit(2)

    all_fixtures = sorted(set(b_results) | set(a_results))

    print(f"\nLayer: {b_layer}")
    print(f"Before: {before_path.name}  ({b_ts})")
    print(f"After:  {after_path.name}  ({a_ts})")
    print()
    print(f"  {'Fixture':<24} {'Before p50':>10} {'After p50':>10} {'Delta':>20} {'Status':>10}")
    print("  " + "─" * 78)

    regressions = 0
    improvements = 0
    incomplete = 0

    for fixture in all_fixtures:
        if fixture not in b_results or fixture not in a_results:
            incomplete += 1
            print(f"  {fixture:<24} {'(missing)':>10} {'':>10} {'N/A':>20} {'⚠️ INCOMP':>10}")
            continue

        b_val = extract_warm_median(b_results[fixture])
        a_val = extract_warm_median(a_results[fixture])

        if b_val is None or a_val is None:
            incomplete += 1
            b_str = f"{b_val:>8.1f}ms" if b_val is not None else f"{'N/A':>10}"
            a_str = f"{a_val:>8.1f}ms" if a_val is not None else f"{'N/A':>10}"
            print(f"  {fixture:<24} {b_str:>10} {a_str:>10} {'N/A':>20} {'⚠️ INCOMP':>10}")
            continue

        delta_str = fmt_delta(b_val, a_val)
        pct = (a_val - b_val) / b_val * 100

        if pct > 5:
            status = "❌ REGR"
            regressions += 1
        elif pct < -5:
            status = "✅ IMPR"
            improvements += 1
        else:
            status = "  SAME"

        print(f"  {fixture:<24} {b_val:>8.1f}ms {a_val:>8.1f}ms {delta_str:>20} {status:>10}")

    print()
    print(f"  Regressions: {regressions}  Improvements: {improvements}  Incomplete: {incomplete}")


def main():
    args = sys.argv[1:]

    if len(args) == 2:
        before_path = Path(args[0])
        after_path = Path(args[1])
    elif len(args) == 0:
        jsons = sorted(RESULTS_DIR.glob("js-bench-*.json"), key=lambda p: p.stat().st_mtime)
        jsons = [p for p in jsons if "latest" not in p.name]
        if len(jsons) < 2:
            print("Need at least 2 result files to compare.")
            print(f"Usage: {sys.argv[0]} <before.json> <after.json>")
            sys.exit(1)
        before_path, after_path = jsons[-2], jsons[-1]
        print(f"Auto-selected: comparing last two results")
    else:
        print(f"Usage: {sys.argv[0]} [<before.json> <after.json>]")
        sys.exit(1)

    compare(before_path, after_path)


if __name__ == "__main__":
    main()
