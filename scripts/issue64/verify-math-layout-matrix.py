#!/usr/bin/env python3
"""Validate Issue 64 math layout matrix completeness and effective runtime fidelity (B17-24)."""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import sys
import tempfile

EXPECTED_WIDTHS = (320, 600, 960)
EXPECTED_ZOOMS = (1, 2)
EXPECTED_THEMES = ("light", "dark")
EXPECTED_CONTEXTS = ("app", "quicklook", "finder")
EXPECTED_LANGUAGES = ("en", "ar")
_CASE_FILENAME_RE = re.compile(r"^layout-(?:320|600|960)-(?:1|2)-(?:light|dark)\.json$")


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
        # B20-20: Validate the actual computed containing-block direction independently against uiLanguage!
        if lang not in EXPECTED_LANGUAGES:
            raise ValueError(f"Case #{idx} invalid uiLanguage: {lang!r}")
        expected_dir = "rtl" if lang == "ar" else "ltr"
        doc_dir = row.get("documentDirection")
        if doc_dir != expected_dir:
            raise ValueError(
                f"Case #{idx} documentDirection ({doc_dir!r}) disagrees with expected {expected_dir!r} for uiLanguage={lang!r}"
            )
        if "computedDirection" in row and row.get("computedDirection") != expected_dir:
            raise ValueError(
                f"Case #{idx} computedDirection ({row.get('computedDirection')!r}) disagrees with expected {expected_dir!r} for uiLanguage={lang!r}"
            )
        if row.get("formulas") != 13 or row.get("localScroll") is not True or row.get("referenceValid") is not True:
            raise ValueError(f"Case #{idx} failed layout invariants: {row!r}")

        # B19-21: Require exact membership in allowed requestedWidth/requestedZoom (no rounding
        # 1.2/2.4 into 1/2); tolerances apply strictly to measured runtime outputs above!
        req_w_f = float(req_w)
        req_z_f = float(req_z)
        if req_w_f != int(req_w_f) or int(req_w_f) not in EXPECTED_WIDTHS:
            raise ValueError(f"Case #{idx} requestedWidth ({req_w!r}) must be an exact member of {EXPECTED_WIDTHS}")
        if req_z_f != int(req_z_f) or int(req_z_f) not in EXPECTED_ZOOMS:
            raise ValueError(f"Case #{idx} requestedZoom ({req_z!r}) must be an exact member of {EXPECTED_ZOOMS}")

        key = (int(req_w_f), int(req_z_f), str(req_t), str(context), str(lang))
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


def expected_case_filenames() -> list[str]:
    return [
        f"layout-{w}-{z}-{t}.json"
        for w in EXPECTED_WIDTHS
        for z in EXPECTED_ZOOMS
        for t in EXPECTED_THEMES
    ]


def collect_case_files(raw_args: list[str]) -> list[Path]:
    files: list[Path] = []
    for raw in raw_args:
        p = Path(raw)
        if p.is_dir():
            # B18-04: Prefer dedicated `layout-cases/` subdirectory when present, and in flat
            # directory mode select ONLY the 12 layout case files (never the summary JSON itself!).
            cases_subdir = p / "layout-cases"
            search_dir = cases_subdir if cases_subdir.is_dir() else p
            matched = sorted(
                fp for fp in search_dir.glob("layout-*.json")
                if _CASE_FILENAME_RE.match(fp.name)
            )
            files.extend(matched)
        else:
            files.append(p)
    return files


def main(argv: list[str] | None = None) -> int:
    raw_args = list(sys.argv[1:] if argv is None else argv)
    output_path: Path | None = None
    positional: list[str] = []
    idx = 0
    while idx < len(raw_args):
        tok = raw_args[idx]
        if tok in ("-o", "--output"):
            if idx + 1 >= len(raw_args):
                sys.exit("Usage: verify-math-layout-matrix.py [--output SUMMARY_JSON] <layout-json-or-dir> [...]")
            output_path = Path(raw_args[idx + 1])
            idx += 2
        else:
            positional.append(tok)
            idx += 1
    if not positional:
        sys.exit("Usage: verify-math-layout-matrix.py [--output SUMMARY_JSON] <layout-json-or-dir> [...]")
    files = collect_case_files(positional)
    cases: list[dict] = []
    for fp in files:
        data = json.loads(fp.read_text(encoding="utf-8"))
        if isinstance(data, dict) and isinstance(data.get("cases"), list):
            cases.extend(data["cases"])
        elif isinstance(data, list):
            cases.extend(data)
        else:
            sys.exit(f"Unexpected JSON structure in {fp}")
    summary = validate_layout_matrix(cases)
    rendered = json.dumps(summary, indent=2, sort_keys=True) + "\n"
    if output_path is not None:
        output_path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".layout-matrix.", suffix=".tmp", dir=str(output_path.parent))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(rendered)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, output_path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
