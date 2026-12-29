#!/usr/bin/env python3
"""Validate Issue 64 math layout matrix completeness and effective runtime fidelity (B17-24)."""
from __future__ import annotations

import json
import math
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


def _reject_nonfinite_json_constant(token: str):
    """B21-29: Reject non-standard JSON NaN/Infinity/-Infinity constants at decode time."""
    raise ValueError(f"Non-finite JSON constant is not allowed: {token!r}")


def _require_finite_number(val, name: str, idx: int) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        raise ValueError(f"Case #{idx} missing numeric {name}: {val!r}")
    fval = float(val)
    if not math.isfinite(fval):
        raise ValueError(f"Case #{idx} non-finite numeric {name}: {val!r}")
    return fval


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

        req_w_f = _require_finite_number(req_w, "requestedWidth", idx)
        req_z_f = _require_finite_number(req_z, "requestedZoom", idx)
        eff_w_f = _require_finite_number(eff_w, "effectiveWidth", idx)
        eff_z_f = _require_finite_number(eff_z, "effectiveZoom", idx)
        css_width_f = _require_finite_number(css_width, "width", idx)
        # B22-52: Require viewportPoints, zoom, firstFormulaWidth, computedDirection, and copyControls
        # to be PRESENT and mutually consistent with the producer schema!
        viewport_pts_f = _require_finite_number(row.get("viewportPoints"), "viewportPoints", idx)
        zoom_f = _require_finite_number(row.get("zoom"), "zoom", idx)
        first_formula_w_f = _require_finite_number(row.get("firstFormulaWidth"), "firstFormulaWidth", idx)

        if context not in EXPECTED_CONTEXTS:
            raise ValueError(f"Case #{idx} invalid context: {context!r}")
        if first_formula_w_f <= 0.0:
            raise ValueError(f"Case #{idx} firstFormulaWidth must be positive, got {first_formula_w_f!r}")
        if abs(zoom_f - eff_z_f) > 1e-3:
            raise ValueError(
                f"Case #{idx} zoom ({zoom_f}) disagrees with effectiveZoom ({eff_z})"
            )
        if abs(viewport_pts_f - css_width_f * eff_z_f) > 1.0 or abs(viewport_pts_f - req_w_f) > 2.5:
            raise ValueError(
                f"Case #{idx} viewportPoints ({viewport_pts_f}) disagrees with width*effectiveZoom ({css_width_f * eff_z_f}) / requestedWidth ({req_w})"
            )
        copy_controls = row.get("copyControls")
        expected_copy_controls = 0 if context == "finder" else 13
        if isinstance(copy_controls, bool) or not isinstance(copy_controls, int) or copy_controls != expected_copy_controls:
            raise ValueError(
                f"Case #{idx} copyControls ({copy_controls!r}) disagrees with expected {expected_copy_controls} for context={context!r}"
            )

        if abs(eff_z_f - req_z_f) > 1e-3:
            raise ValueError(
                f"Case #{idx} effectiveZoom ({eff_z}) disagrees with requestedZoom ({req_z})"
            )
        if abs(eff_w_f - req_w_f) > 0.5:
            raise ValueError(
                f"Case #{idx} effectiveWidth ({eff_w}) disagrees with requestedWidth ({req_w})"
            )
        if abs(css_width_f * eff_z_f - req_w_f) > 2.5:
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
        # B20-20 & B22-52: Require BOTH documentDirection AND computedDirection present and matching!
        if lang not in EXPECTED_LANGUAGES:
            raise ValueError(f"Case #{idx} invalid uiLanguage: {lang!r}")
        expected_dir = "rtl" if lang == "ar" else "ltr"
        doc_dir = row.get("documentDirection")
        if doc_dir != expected_dir:
            raise ValueError(
                f"Case #{idx} documentDirection ({doc_dir!r}) disagrees with expected {expected_dir!r} for uiLanguage={lang!r}"
            )
        computed_dir = row.get("computedDirection")
        if computed_dir != expected_dir:
            raise ValueError(
                f"Case #{idx} computedDirection ({computed_dir!r}) disagrees with expected {expected_dir!r} for uiLanguage={lang!r}"
            )
        if row.get("formulas") != 13 or row.get("localScroll") is not True or row.get("referenceValid") is not True:
            raise ValueError(f"Case #{idx} failed layout invariants: {row!r}")

        # B19-21: Require exact membership in allowed requestedWidth/requestedZoom (no rounding
        # 1.2/2.4 into 1/2); tolerances apply strictly to measured runtime outputs above!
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


def _atomic_write_text(dest: Path, text: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".layout-matrix.", suffix=".tmp", dir=str(dest.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, dest)
        dfd = os.open(str(dest.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _canon_path(p: Path) -> str:
    parent_real = os.path.realpath(str(p.parent if str(p.parent) else "."))
    cand = os.path.join(parent_real, p.name)
    return os.path.realpath(cand) if os.path.lexists(cand) else os.path.normpath(cand)


def _file_id(p: Path) -> tuple[int, int] | None:
    try:
        st = os.stat(str(p))
        return (st.st_dev, st.st_ino)
    except OSError:
        return None


def _ancestor_and_tail_identity(p: Path) -> tuple[tuple[int, int] | None, tuple[str, ...]]:
    expanded = os.path.expanduser(str(p))
    if not os.path.isabs(expanded):
        expanded = os.path.join(os.getcwd(), expanded)
    norm = Path(os.path.normpath(expanded))
    tail: list[str] = []
    cur = norm
    while True:
        fid = _file_id(cur)
        if fid is not None:
            return (fid, tuple(part.casefold() for part in reversed(tail)))
        parent = cur.parent
        if parent == cur:
            return (None, tuple(part.casefold() for part in reversed(tail)))
        tail.append(cur.name)
        cur = parent


def _paths_collide(p1: Path, p2: Path) -> bool:
    """B-01: Detect path collisions reliably across symlinks and case-insensitive volumes
    (including directory-name case aliases like `Cases/input.json` vs `cases/input.json`)
    for both existing inputs and prospective output destinations."""
    try:
        if os.path.exists(str(p1)) and os.path.exists(str(p2)) and os.path.samefile(str(p1), str(p2)):
            return True
    except OSError:
        pass
    c1, c2 = _canon_path(p1), _canon_path(p2)
    if c1 == c2:
        return True
    if os.path.dirname(c1) == os.path.dirname(c2) and os.path.basename(c1).casefold() == os.path.basename(c2).casefold():
        return True
    id1, tail1 = _ancestor_and_tail_identity(p1)
    id2, tail2 = _ancestor_and_tail_identity(p2)
    if id1 is not None and id1 == id2 and tail1 == tail2:
        return True
    # Also handle one existing path whose deepest existing ancestor is itself vs a prospective
    # alias whose deepest existing ancestor is an enclosing directory (e.g. parent case alias).
    parent1_id, parent1_tail = _ancestor_and_tail_identity(p1.parent)
    parent2_id, parent2_tail = _ancestor_and_tail_identity(p2.parent)
    if parent1_id is not None and parent1_id == parent2_id and parent1_tail == parent2_tail:
        if p1.name.casefold() == p2.name.casefold():
            return True
    return False


def validate_distinct_io_paths(files: list[Path], output_path: Path | None, bundle_output_path: Path | None) -> None:
    """B24-40: Reject overlapping summary/bundle outputs or outputs aliasing any input file BEFORE
    reading or writing anything so summary writes can never overwrite raw case evidence!"""
    if output_path is not None and bundle_output_path is not None and _paths_collide(output_path, bundle_output_path):
        raise ValueError(
            f'Refusing overlapping --output ({output_path}) and --bundle-output ({bundle_output_path}) destinations'
        )
    for label, out_p in (('--output', output_path), ('--bundle-output', bundle_output_path)):
        if out_p is None:
            continue
        for fp in files:
            if _paths_collide(out_p, fp):
                raise ValueError(
                    f'Refusing {label} ({out_p}) because it overlaps input evidence file ({fp})'
                )


def main(argv: list[str] | None = None) -> int:
    raw_args = list(sys.argv[1:] if argv is None else argv)
    output_path: Path | None = None
    bundle_output_path: Path | None = None
    positional: list[str] = []
    idx = 0
    while idx < len(raw_args):
        tok = raw_args[idx]
        if tok in ("-o", "--output"):
            if idx + 1 >= len(raw_args):
                sys.exit("Usage: verify-math-layout-matrix.py [--output SUMMARY_JSON] [--bundle-output BUNDLE_JSON] <layout-json-or-dir> [...]")
            output_path = Path(raw_args[idx + 1])
            idx += 2
        elif tok == "--bundle-output":
            if idx + 1 >= len(raw_args):
                sys.exit("Usage: verify-math-layout-matrix.py [--output SUMMARY_JSON] [--bundle-output BUNDLE_JSON] <layout-json-or-dir> [...]")
            bundle_output_path = Path(raw_args[idx + 1])
            idx += 2
        else:
            positional.append(tok)
            idx += 1
    if not positional:
        sys.exit("Usage: verify-math-layout-matrix.py [--output SUMMARY_JSON] [--bundle-output BUNDLE_JSON] <layout-json-or-dir> [...]")
    files = collect_case_files(positional)
    try:
        validate_distinct_io_paths(files, output_path, bundle_output_path)
    except ValueError as exc:
        sys.exit(str(exc))
    def _reject_duplicate_json_pairs(pairs: list[tuple[str, object]]) -> dict:
        obj: dict = {}
        for k, v in pairs:
            if k in obj:
                raise ValueError(f"Duplicate JSON key {k!r}")
            obj[k] = v
        return obj

    cases: list[dict] = []
    for fp in files:
        # B32-22: Reject duplicate keys AND non-finite numeric constants at first read so
        # contradictory layout evidence can never be silently collapsed before bundling!
        try:
            data = json.loads(
                fp.read_text(encoding="utf-8"),
                object_pairs_hook=_reject_duplicate_json_pairs,
                parse_constant=_reject_nonfinite_json_constant,
            )
        except Exception as exc:
            sys.exit(f"Invalid JSON in {fp}: {exc}")
        if isinstance(data, dict) and isinstance(data.get("cases"), list):
            cases.extend(data["cases"])
        elif isinstance(data, list):
            cases.extend(data)
        else:
            sys.exit(f"Unexpected JSON structure in {fp}")
    summary = validate_layout_matrix(cases)
    rendered = json.dumps(summary, indent=2, sort_keys=True, allow_nan=False) + "\n"
    if bundle_output_path is not None:
        # B21-24: Emit ONE atomic document binding the exact validated case rows + summary!
        bundle_rendered = json.dumps(
            {"cases": cases, "summary": summary},
            indent=2,
            sort_keys=True,
            allow_nan=False,
        ) + "\n"
        _atomic_write_text(bundle_output_path, bundle_rendered)
    if output_path is not None:
        _atomic_write_text(output_path, rendered)
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
