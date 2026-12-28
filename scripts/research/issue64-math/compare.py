from __future__ import annotations

import os, pathlib, subprocess, json, time, math

p = pathlib.Path(__file__).parent
EXPECTED_VIEWPORT = [960, 900]
EXPECTED_ZOOM = 1.0
EXPECTED_THEME = 'system'
EXPECTED_WARM_SIZES = ('13', '100', '1000')


def build_probe_env(base_env: dict[str, str] | None = None) -> dict[str, str]:
    """R45 F-19: Strip all inherited FLUX_MATH_PROBE_* variables (such as CLOSE_WAIT or SNAPSHOT)
    before applying explicit comparison inputs so unrelated probe sessions never skew timings
    or overwrite external snapshot images."""
    src = os.environ if base_env is None else base_env
    cleaned = {k: v for k, v in src.items() if not k.startswith('FLUX_MATH_PROBE_')}
    cleaned['FLUX_MATH_PROBE_WIDTH'] = str(EXPECTED_VIEWPORT[0])
    cleaned['FLUX_MATH_PROBE_ZOOM'] = '1'
    cleaned['FLUX_MATH_PROBE_THEME'] = EXPECTED_THEME
    return cleaned


probe_env = build_probe_env()


def _reject_nonfinite(token: str):
    raise ValueError(f'Non-finite JSON constant not allowed: {token!r}')


def _require_finite(val, name: str, label: str) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(float(val)):
        raise SystemExit(f'Invalid non-finite or non-numeric {name} in {label}: {val!r}')
    return float(val)


def _is_expected_chtml_math_family(norm_family: str) -> bool:
    if not norm_family:
        return False
    return any(tok in norm_family for tok in ('mjx', 'mathjax', 'newcm', 'katex', 'stix', 'computer modern'))


_MISSING = object()


def _verify_font_status(font_status, expected_engine: str, label: str, used_font_families=_MISSING) -> None:
    """B23-47, B24-37, B25-39 & B28-59: Reject error/loading/missing/malformed FontFace status
    records, require explicit typed `usedFontFamilies` lists (never letting missing or null bypass
    the agreement check!), require every referenced/used font family to reach 'loaded', and for
    CHTML strictly require at least one USED & LOADED expected math font family while preserving
    SVG's empty-font policy!"""
    if not isinstance(font_status, list):
        raise SystemExit(f'Missing or malformed fontStatus list in {label}: {font_status!r}')
    valid_statuses = {'loaded', 'unloaded'}
    used_families: dict[str, set[str]] = {}
    loaded_families: set[str] = set()
    loaded_used_math_families: set[str] = set()
    loaded_used_count = 0
    for idx, entry in enumerate(font_status):
        if not isinstance(entry, dict):
            raise SystemExit(f'Malformed fontStatus[{idx}] in {label}: {entry!r}')
        family = entry.get('family')
        status = entry.get('status')
        if not isinstance(family, str) or not family.strip():
            raise SystemExit(f'Missing or invalid font family in fontStatus[{idx}] of {label}: {entry!r}')
        if not isinstance(status, str) or status not in valid_statuses:
            raise SystemExit(f'Invalid or failed FontFace status in fontStatus[{idx}] of {label}: {entry!r}')
        norm = family.strip().strip('"\'').lower()
        if status == 'loaded':
            loaded_families.add(norm)
        used = entry.get('used')
        if used is not None and not isinstance(used, bool):
            raise SystemExit(f'Invalid used flag in fontStatus[{idx}] of {label}: {entry!r}')
        if used:
            used_families.setdefault(norm, set()).add(status)
            if status == 'loaded':
                loaded_used_count += 1
                if _is_expected_chtml_math_family(norm):
                    loaded_used_math_families.add(norm)
    for norm_family, statuses in sorted(used_families.items()):
        if 'loaded' not in statuses:
            raise SystemExit(f'Referenced font family {norm_family!r} did not load in {label}: {sorted(statuses)!r}')
    if used_font_families is _MISSING or used_font_families is None:
        raise SystemExit(f'Missing or null usedFontFamilies in {label}: {used_font_families!r}')
    if not isinstance(used_font_families, list) or not all(isinstance(f, str) and f.strip() for f in used_font_families):
        raise SystemExit(f'Malformed usedFontFamilies in {label}: {used_font_families!r}')
    if expected_engine == 'chtml':
        expected_math_fams = {
            f.strip().strip('"\'').lower()
            for f in used_font_families
            if _is_expected_chtml_math_family(f.strip().strip('"\'').lower())
        }
        if not expected_math_fams:
            raise SystemExit(
                f'CHTML run in {label} referenced zero expected math font families in usedFontFamilies: {used_font_families!r}'
            )
        # B26-27: Require the SAME normalized math font family set to qualify across BOTH
        # `usedFontFamilies` AND `fontStatus` (used=True & status='loaded') so contradictory or
        # disjoint family sets can never pass!
        for fam in sorted(expected_math_fams):
            if fam not in loaded_used_math_families:
                raise SystemExit(
                    f'Expected CHTML math font family {fam!r} in usedFontFamilies is not marked BOTH used and loaded in fontStatus for {label}: '
                    f'loaded_used={sorted(loaded_used_math_families)!r}'
                )
        if not (expected_math_fams & loaded_used_math_families) or loaded_used_math_families != expected_math_fams:
            raise SystemExit(
                f'CHTML font evidence disagreement in {label}: usedFontFamilies math={sorted(expected_math_fams)!r} '
                f'!= fontStatus loaded+used math={sorted(loaded_used_math_families)!r}'
            )
    if expected_engine == 'chtml':
        if not font_status:
            raise SystemExit(f'CHTML run in {label} reported empty fontStatus (no usable font evidence)')
        if loaded_used_count == 0 or not loaded_used_math_families:
            raise SystemExit(
                f'CHTML run in {label} loaded zero USED expected math font faces (fallback-only fonts are rejected): {font_status!r}'
            )


def verify_sample_payload(payload: dict, expected_engine: str, label: str, *, require_warm: bool = False) -> None:
    if not isinstance(payload, dict):
        raise SystemExit(f'Payload in {label} is not a JSON object')
    # B22-67: Verify returned backend engine matches requested engine!
    if payload.get('engine') != expected_engine:
        raise SystemExit(f'Engine mismatch in {label}: expected {expected_engine!r}, got {payload.get("engine")!r}')
    vp = payload.get('viewport')
    zoom = payload.get('zoom')
    theme = payload.get('theme')
    if vp != EXPECTED_VIEWPORT:
        raise SystemExit(f'Viewport mismatch in {label}: expected {EXPECTED_VIEWPORT!r}, got {vp!r}')
    zoom_f = _require_finite(zoom, 'zoom', label)
    if abs(zoom_f - EXPECTED_ZOOM) > 1e-6:
        raise SystemExit(f'Zoom mismatch in {label}: expected {EXPECTED_ZOOM!r}, got {zoom!r}')
    if theme != EXPECTED_THEME:
        raise SystemExit(f'Theme mismatch in {label}: expected {EXPECTED_THEME!r}, got {theme!r}')
    _require_finite(payload.get('startupMs'), 'startupMs', label)
    _require_finite(payload.get('firstMs'), 'firstMs', label)
    sample = payload.get('sample')
    if not isinstance(sample, dict):
        raise SystemExit(f'Missing sample object in {label}')
    # B28-59: Enforce exact non-boolean `int` counters (rejecting JSON `true` for errors=1!) and
    # require explicit typed `usedFontFamilies` presence on BOTH cold and warm samples!
    if not (
        type(sample.get('assistiveCount')) is int and sample['assistiveCount'] == 13
        and type(sample.get('mathCount')) is int and sample['mathCount'] == 13
        and type(sample.get('errors')) is int and sample['errors'] == 1
    ):
        raise SystemExit(f'Unexpected math sample counts in {label}: {sample!r}')
    _verify_font_status(
        sample.get('fontStatus'),
        expected_engine,
        f'{label} sample',
        used_font_families=sample.get('usedFontFamilies', _MISSING),
    )
    if require_warm:
        measurements = payload.get('measurements')
        if not isinstance(measurements, dict):
            raise SystemExit(f'Missing measurements object in {label}')
        for size_key in EXPECTED_WARM_SIZES:
            entry = measurements.get(size_key)
            if not isinstance(entry, dict):
                raise SystemExit(f'Missing warm measurement size {size_key!r} in {label}')
            samples_ms = entry.get('samplesMs')
            if not isinstance(samples_ms, list) or len(samples_ms) != 30:
                raise SystemExit(f'Expected 30 warm samples for size {size_key!r} in {label}')
            for idx, s_val in enumerate(samples_ms):
                _require_finite(s_val, f'measurements[{size_key}].samplesMs[{idx}]', label)
            dom_bytes = _require_finite(entry.get('domBytes'), f'measurements[{size_key}].domBytes', label)
            if dom_bytes <= 0:
                raise SystemExit(f'Non-positive domBytes for size {size_key!r} in {label}: {dom_bytes!r}')
            _verify_font_status(
                entry.get('fontStatus'),
                expected_engine,
                f'{label} warm[{size_key}]',
                used_font_families=entry.get('usedFontFamilies', _MISSING),
            )


def main() -> int:
    out = {
        'method': {
            'coldSamples': 20,
            'warmup': 5,
            'warmSamples': 30,
            'viewport': EXPECTED_VIEWPORT,
            'zoom': EXPECTED_ZOOM,
            'theme': EXPECTED_THEME,
            'fontReadiness': 'force layout, await font readiness, reflow and verify no loading fonts; no throttled setTimeout',
            'coldMeaning': 'new process and nonpersistent WebKit data store; OS disk cache not flushed',
        },
        'engines': {},
    }
    for engine in ['svg', 'chtml']:
        cold = []
        distinct_asset_sets = set()
        for i in range(20):
            t = time.monotonic()
            r = subprocess.run(
                [str(p / 'probe-traced'), f'flux-renderer://bundle/{engine}.html?cold=1', str(p), str(p / 'compare.js'), str(p / 'cases.json'), '25'],
                capture_output=True, text=True, check=True, timeout=30, env=probe_env,
            )
            v = json.loads(r.stdout, parse_constant=_reject_nonfinite)
            if 'JS: CSP' in r.stderr:
                raise SystemExit(f'Unexpected CSP violation in {engine} cold run {i}')
            verify_sample_payload(v, engine, f'{engine} cold run {i}', require_warm=False)
            run_assets = [{'bytes': int(line.split(' ', 2)[1]), 'url': line.split(' ', 2)[2]} for line in r.stderr.splitlines() if line.startswith('ASSET ')]
            distinct_asset_sets.add(json.dumps(run_assets, sort_keys=True))
            cold.append({
                'startupMs': v['startupMs'],
                'firstMs': v['firstMs'],
                'processWallMs': round((time.monotonic() - t) * 1000, 3),
                'assets': run_assets,
            })
        r = subprocess.run(
            [str(p / 'probe-traced'), f'flux-renderer://bundle/{engine}.html', str(p), str(p / 'compare.js'), str(p / 'cases.json'), '175'],
            capture_output=True, text=True, check=True, timeout=180, env=probe_env,
        )
        if 'JS: CSP' in r.stderr:
            raise SystemExit(f'Unexpected CSP violation in {engine} warm run')
        v = json.loads(r.stdout, parse_constant=_reject_nonfinite)
        verify_sample_payload(v, engine, f'{engine} warm run', require_warm=True)
        out['engines'][engine] = {
            'cold': cold,
            'firstRequestAssets': cold[0]['assets'],
            'coldAssetsConsistent': len(distinct_asset_sets) == 1,
            'sample': v['sample'],
            'warm': v['measurements'],
        }
        print(engine, 'complete', flush=True)
    (p / 'design-comparison.json').write_text(json.dumps(out, indent=2, allow_nan=False) + '\n')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
