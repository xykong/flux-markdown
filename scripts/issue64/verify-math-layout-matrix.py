#!/usr/bin/env python3
"""Validate Issue 64 math layout matrix completeness and effective runtime fidelity (B17-24)."""
from __future__ import annotations

import json
from pathlib import Path
import sys

EXPECTED_WIDTHS = (320, 600, 960)
EXPECTED_ZOOMS = (1, 2)
EXPECTED_THEMES = ("light", "dark")
EXPECTED_CONTEXTS = ("app", "quicklook", "finder")
EXPECTED_LANGUAGES = ("en", "ar")


def validate_layout_matrix(cases: list[dict]) -> dict:
    if not isinstance(cases, list):
        raise ValueError("mathLayout must be a list of case records")

    expected_keys = {
        (w, z, t, c, l)
        for w in EXPECTED_WIDTHS
        for z in EXPECTED_ZOOMS
        for t in EXPECTED_THEMES
        for c in EXPECTED_CONTEXTS
        for l in EXPECTED_LANGUAGES
    }
    seen: dict[tuple[int, int, str, str, str], dict] = {}
    duplicates: list[tuple[int, int, str, str, str]] = []

    for idx, row in enumerate(cases):
        if not isinstance(row, dict):
            raise ValueError(f"Case #{idx} is not an object")
        req_w = row.get("requestedWidth")
        req_z = row.get("requestedZoom")
        req_t = row.get("requestedTheme")
        eff_w = row.get("effectiveWidth")
        eff_z = row.get("effectiveZoom")
        eff_app = row.get("effectiveAppearance")
        prefers_dark = row.get("prefersDarkMedia")
        css_width = row.get("width")
        context = row.get("context")
        lang = row.get("uiLanguage")

        for name, val in (
            ("requestedWidth", req_w),
            ("requestedZoom", req_z),
            ("effectiveWidth", eff_w),
            ("effectiveZoom", eff_z),
            ("width", css_width),
        ):
            if isinstance(val, bool) or not isinstance(val, (int, float)):
                raise ValueError(f"Case #{idx} missing numeric {name}: {val!r}")

        if abs(float(eff_z) - float(req_z)) > 1e-3:
            raise ValueError(
                f"Case #{idx} effectiveZoom ({eff_z}) disagrees with requestedZoom ({req_z})"
            )
        if abs(float(eff_w) - float(req_w)) > 0.5:
            raise ValueError(
                f"Case #{idx} effectiveWidth ({eff_w}) disagrees with requestedWidth ({req_w})"
            )
        if abs(float(css_width) * float(eff_z) - float(req_w)) > 2.5:
            raise ValueError(
                f"Case #{idx} CSS innerWidth ({css_width}) * effectiveZoom ({eff_z}) does not match requestedWidth ({req_w})"
            )
        if req_t not in EXPECTED_THEMES:
            raise ValueError(f"Case #{idx} invalid requestedTheme: {req_t!r}")
        if eff_app != req_t:
            raise ValueError(
                f"Case #{idx} effectiveAppearance ({eff_app!r}) disagrees with requestedTheme ({req_t!r})"
            )
        if prefers_dark is not (req_t == "dark"):
            raise ValueError(
                f"Case #{idx} prefersDarkMedia ({prefers_dark!r}) disagrees with requestedTheme ({req_t!r})"
            )
        if row.get("theme") != req_t:
            raise ValueError(f"Case #{idx} rendered theme ({row.get('theme')!r}) disagrees with requestedTheme ({req_t!r})")
        if row.get("formulas") != 13 or row.get("localScroll") is not True or row.get("referenceValid") is not True:
            raise ValueError(f"Case #{idx} failed layout invariants: {row!r}")

        key = (int(round(float(req_w))), int(round(float(req_z))), str(req_t), str(context), str(lang))
        if key in seen:
            duplicates.append(key)
        else:
            seen[key] = row

    if duplicates:
        raise ValueError(f"Duplicate layout matrix combinations detected: {duplicates[:5]}")
    missing = sorted(expected_keys - set(seen.keys()))
    extra = sorted(set(seen.keys()) - expected_keys)
    if missing or extra:
        raise ValueError(
            f"Incomplete or unexpected math layout cross-product (expected {len(expected_keys)}, got {len(seen)}; "
            f"missing={missing[:5]}, extra={extra[:5]})"
        )

    # Cross-check zoom=1 vs zoom=2 CSS viewport widths for every (width, theme, context, language) tuple.
    for w in EXPECTED_WIDTHS:
        for t in EXPECTED_THEMES:
            for c in EXPECTED_CONTEXTS:
                for l in EXPECTED_LANGUAGES:
                    r1 = seen[(w, 1, t, c, l)]
                    r2 = seen[(w, 2, t, c, l)]
                    w1 = float(r1["width"])
                    w2 = float(r2["width"])
                    if abs(w2 * 2.0 - w1) > 2.5:
                        raise ValueError(
                            f"Zoom 2x CSS width mismatch for ({w}, {t}, {c}, {l}): zoom1={w1}, zoom2={w2}"
                        )

    return {
        "totalCases": len(seen),
        "expectedCases": len(expected_keys),
        "verified": True,
    }


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if not args:
        sys.exit("Usage: verify-math-layout-matrix.py <layout-json-or-dir> [...]")
    cases: list[dict] = []
    for raw in args:
        p = Path(raw)
        if p.is_dir():
            files = sorted(p.glob("layout-*.json"))
        else:
            files = [p]
        for fp in files:
            data = json.loads(fp.read_text(encoding="utf-8"))
            if isinstance(data, dict) and isinstance(data.get("cases"), list):
                cases.extend(data["cases"])
            elif isinstance(data, list):
                cases.extend(data)
            else:
                sys.exit(f"Unexpected JSON structure in {fp}")
    summary = validate_layout_matrix(cases)
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
