"""One item per row: independent reference, actual App output, reviewer feedback."""
from __future__ import annotations

from pathlib import Path
import base64
import hashlib
import html
import json
import re

_COMMIT_HEX_RE = re.compile(r'^[0-9a-f]{40}$')
_SHA256_HEX_RE = re.compile(r'^[0-9a-f]{64}$')
# B12-42: Match percent-encoded or plain record identifiers emitted by test-issue64-product-export.sh.
_VERIFIED_PROVENANCE_RE = re.compile(r'^verified-build-record:(?:[A-Za-z0-9._-]|%[0-9A-Fa-f]{2})+$')
# B15-34: Fixed required Issue 64 case contract (M01..M13) keyed strictly by ID, never positional index.
_REQUIRED_CASE_IDS = tuple(f'M{i:02d}' for i in range(1, 14))
_REQUIRED_CASE_ID_SET = frozenset(_REQUIRED_CASE_IDS)
_CASE_NAMES = {
    'M01': '能量公式', 'M02': '不等式', 'M03': '根号与上标', 'M04': '勾股公式',
    'M05': '积分', 'M06': '求和', 'M07': '三行对齐与分式', 'M08': '矩阵与分段函数',
    'M09': '公式编号', 'M10': '编号引用', 'M11': '数学代码块', 'M12': '故意错误的公式',
    'M13': 'MathML 公式',
}
_CASE_HINTS = {
    'M01': '核对 c 的平方。', 'M02': '核对大于号方向。', 'M03': '根号应覆盖 x²。',
    'M04': '三个平方均为上标。', 'M05': '核对上下限、负指数和根号。', 'M06': '核对上下限与分母 2。',
    'M07': '应有三行；分式和“条件概率”完整。', 'M08': '矩阵两行两列，分段函数两行。',
    'M09': '右侧编号应为 (1)。', 'M10': '显示为 (1)，并对应上一条公式。',
    'M11': 'E 为粗体，ε 的下标为 0。', 'M12': '故意写错的命令不应成功导出。',
    'M13': '三个变量的指数均为 2。',
}


def validate_cases_contract(cases: object) -> list[dict]:
    """Require exactly one entry for each fixed case ID M01..M13 without duplicates or unknown IDs (B15-34)."""
    if not isinstance(cases, list):
        raise ValueError('math-cases.json must be a JSON array')
    seen: set[str] = set()
    validated: list[dict] = []
    for idx, entry in enumerate(cases):
        if not isinstance(entry, dict):
            raise ValueError(f'math-cases.json entry #{idx} must be an object')
        ident = entry.get('id')
        tex = entry.get('tex')
        if not isinstance(ident, str) or ident not in _REQUIRED_CASE_ID_SET:
            raise ValueError(f'Unknown or invalid Issue 64 case ID at index {idx}: {ident!r}')
        if ident in seen:
            raise ValueError(f'Duplicate Issue 64 case ID: {ident!r}')
        if not isinstance(tex, str) or not tex.strip():
            raise ValueError(f'Missing or empty tex payload for Issue 64 case {ident!r}')
        seen.add(ident)
        validated.append(entry)
    missing = [cid for cid in _REQUIRED_CASE_IDS if cid not in seen]
    if missing:
        raise ValueError(f'Missing required Issue 64 case IDs: {missing!r}')
    return validated


def scope_covers_required_cases(raw_scope: object) -> bool:
    """Compare review receipt scope strictly against fixed M01..M13 contract (B15-34, B18-18)."""
    if isinstance(raw_scope, str):
        norm = raw_scope.strip()
        if norm in ('all', 'M01-M13', 'M01–M13'):
            return True
        if not norm:
            return False
        # Require strictly comma/whitespace-delimited valid M01..M13 case IDs with ZERO prose,
        # exclusions (e.g. "except M13"), or unknown tokens.
        parts = [tok for tok in re.split(r'[\s,]+', norm) if tok]
        if not parts or not all(tok in _REQUIRED_CASE_ID_SET for tok in parts):
            return False
        return set(parts) == _REQUIRED_CASE_ID_SET
    if isinstance(raw_scope, list) and all(isinstance(x, str) for x in raw_scope):
        cleaned = [x.strip() for x in raw_scope]
        if not cleaned or not all(tok in _REQUIRED_CASE_ID_SET for tok in cleaned):
            return False
        return set(cleaned) == _REQUIRED_CASE_ID_SET
    return False


def validate_pdf_structure_contract(struct: object, expected_pdf_sha: str | None, label: str) -> dict:
    """B24-36 & B25-46: Shared structural PDF contract matching inspect-product-pdf.swift and
    test-issue64-product-export.sh: strictly requires a valid 64-hex expected_pdf_sha AND a
    matching non-null inspector `pdfSha256`, exactly 2 pages, and exactly 1 page-2 -> page-2 link
    with strict boolean destinationVerified=True."""
    if not isinstance(struct, dict):
        raise ValueError(f'{label} structure must be a JSON object (got {struct!r})')
    if not isinstance(expected_pdf_sha, str) or not _SHA256_HEX_RE.fullmatch(expected_pdf_sha.strip().lower()):
        raise ValueError(
            f'{label} structure requires a valid 64-hex expected PDF SHA-256 to bind inspection evidence (got {expected_pdf_sha!r})'
        )
    raw_struct_sha = struct.get('pdfSha256')
    if not isinstance(raw_struct_sha, str) or not _SHA256_HEX_RE.fullmatch(raw_struct_sha.strip().lower()):
        raise ValueError(
            f'{label} structure is missing a valid 64-hex inspector pdfSha256 (got {raw_struct_sha!r}); '
            'unbound PDF structure evidence cannot mark structureComplete'
        )
    expected_norm = expected_pdf_sha.strip().lower()
    struct_sha = raw_struct_sha.strip().lower()
    if struct_sha != expected_norm:
        raise ValueError(
            f'{label} structure.pdfSha256 mismatch (inspected={struct_sha!r}, actual={expected_norm!r})'
        )
    pages = struct.get('pages')
    if type(pages) is not int or pages != 2:
        raise ValueError(f'{label} structure failed page-count contract (expected exactly 2 pages, got {pages!r})')
    links = struct.get('internalLinks')
    if not isinstance(links, list) or len(links) != 1:
        raise ValueError(f'{label} structure must contain exactly 1 internal link (got {links!r})')
    link = links[0]
    if not isinstance(link, dict):
        raise ValueError(f'{label} internalLinks[0] must be an object (got {link!r})')
    if (
        type(link.get('sourcePage')) is not int
        or link.get('sourcePage') != 2
        or type(link.get('destinationPage')) is not int
        or link.get('destinationPage') != 2
    ):
        raise ValueError(
            f'{label} internalLinks[0] failed page-2 -> page-2 contract '
            f'(got sourcePage={link.get("sourcePage")!r}, destinationPage={link.get("destinationPage")!r})'
        )
    if link.get('destinationVerified') is not True:
        raise ValueError(
            f'{label} internalLinks[0] failed destinationVerified contract (got {link.get("destinationVerified")!r})'
        )
    return struct


def loads_json_no_duplicate_keys(raw: str | bytes, label: str = 'JSON') -> object:
    """B28-48 & B31-16: Single duplicate-key-rejecting JSON decoder for candidate provenance,
    export evidence, nested structures, case contracts, and reviewer receipts."""
    text = raw.decode('utf-8') if isinstance(raw, (bytes, bytearray)) else raw
    if not isinstance(text, str):
        raise ValueError(f'Expected JSON text or UTF-8 bytes for {label}')

    def _no_duplicate_keys_hook(pairs: list[tuple[str, object]]) -> dict[str, object]:
        obj: dict[str, object] = {}
        for k, v in pairs:
            if k in obj:
                raise ValueError(f'Duplicate JSON key {k!r} in {label}')
            obj[k] = v
        return obj

    return json.loads(text, object_pairs_hook=_no_duplicate_keys_hook)


def validate_export_evidence(export_evidence: dict | str | bytes, actual_candidate_sha: str) -> dict:
    """Validate imported Issue 64 export evidence strictly (B5-32, B9-32, B10-27, B11-40, B11-41, B24-36, B31-16)."""
    if isinstance(export_evidence, (str, bytes, bytearray)):
        export_evidence = loads_json_no_duplicate_keys(export_evidence, 'app-export-evidence.json')
    if not isinstance(export_evidence, dict):
        raise ValueError('app-export-evidence.json root must be a JSON object')
    invalid_export = export_evidence.get('invalidExport')
    if not isinstance(invalid_export, dict):
        raise ValueError('Missing invalidExport object in app-export-evidence.json')
    if (
        type(invalid_export.get('exitCode')) is not int
        or invalid_export.get('exitCode') != 1
        or invalid_export.get('outputCreated') is not False
    ):
        raise ValueError(
            f"Invalid export must exit cleanly with code 1 and create no output file "
            f"(got exitCode={invalid_export.get('exitCode')!r}, outputCreated={invalid_export.get('outputCreated')!r})"
        )
    # Require strict structured mathematics-blocker evidence (exact reason + prepare-export stage if present)
    # so image failures, missing reasons, or unrelated CLI errors can never pass as M12 math proof (B5-32, P2-14).
    raw_reason = invalid_export.get('reason')
    raw_stage = invalid_export.get('stage')
    if raw_reason != 'mathematics-blocker-prepare-export':
        raise ValueError(
            f"Invalid export evidence lacks exact 'mathematics-blocker-prepare-export' reason: {invalid_export!r}"
        )
    if raw_stage is not None and raw_stage != 'prepare-export':
        raise ValueError(
            f"Invalid export evidence stage must be 'prepare-export' when present (got {raw_stage!r})"
        )

    raw_cand_sha = export_evidence.get('candidatePDFSha256')
    raw_legacy_sha = export_evidence.get('pdfSha256')
    # B10-27: Accept canonical candidatePDFSha256 and legacy runner alias pdfSha256, rejecting conflicts.
    if raw_cand_sha is not None and raw_legacy_sha is not None and raw_cand_sha != raw_legacy_sha:
        raise ValueError(
            f"Conflicting candidatePDFSha256 ({raw_cand_sha!r}) and pdfSha256 ({raw_legacy_sha!r}) in app-export-evidence.json"
        )
    expected_candidate_sha = raw_cand_sha if raw_cand_sha is not None else raw_legacy_sha
    if not isinstance(expected_candidate_sha, str) or expected_candidate_sha != actual_candidate_sha:
        raise ValueError(
            f"candidate.pdf SHA-256 mismatch (evidence={expected_candidate_sha!r}, actual={actual_candidate_sha!r})"
        )
    # B14-20 & B24-36: Validate full structural PDF contract whenever `structure` is present!
    structure = export_evidence.get('structure')
    if structure is not None:
        validate_pdf_structure_contract(structure, actual_candidate_sha, 'candidate')
    # B14-28 & B15-32: Validate ALL present runner revision fields as 40-hex commit IDs and require
    # exact agreement across runnerCommit, runnerStartCommit, and runnerEndCommit!
    runner_fields: dict[str, str] = {}
    for field_name in ('runnerCommit', 'runnerStartCommit', 'runnerEndCommit'):
        raw_val = export_evidence.get(field_name)
        if raw_val is None:
            continue
        if not isinstance(raw_val, str) or not _COMMIT_HEX_RE.fullmatch(raw_val.strip()):
            raise ValueError(
                f"Malformed {field_name} in app-export-evidence.json (expected 40 lowercase hex chars, got {raw_val!r})"
            )
        runner_fields[field_name] = raw_val.strip()
    if len(set(runner_fields.values())) > 1:
        raise ValueError(
            f"Contradictory runner revisions in app-export-evidence.json: {runner_fields!r}"
        )

    # B15-32 & B24-36: Validate recoveryExport PDF hash pair AND structural contract when supplied!
    recovery_export = export_evidence.get('recoveryExport')
    if recovery_export is not None:
        if not isinstance(recovery_export, dict):
            raise ValueError('Malformed recoveryExport in app-export-evidence.json (expected object)')
        rec_sha_raw = recovery_export.get('pdfSha256')
        rec_struct = recovery_export.get('structure')
        rec_struct_sha_raw = rec_struct.get('pdfSha256') if isinstance(rec_struct, dict) else None
        if rec_struct is not None and not isinstance(rec_struct, dict):
            raise ValueError('Malformed recoveryExport.structure in app-export-evidence.json (expected object)')
        if rec_sha_raw is not None:
            if not isinstance(rec_sha_raw, str) or not _SHA256_HEX_RE.fullmatch(rec_sha_raw.strip()):
                raise ValueError(f'Malformed recoveryExport.pdfSha256: {rec_sha_raw!r}')
        if rec_struct_sha_raw is not None:
            if not isinstance(rec_struct_sha_raw, str) or not _SHA256_HEX_RE.fullmatch(rec_struct_sha_raw.strip()):
                raise ValueError(f'Malformed recoveryExport.structure.pdfSha256: {rec_struct_sha_raw!r}')
        if rec_sha_raw is not None and rec_struct_sha_raw is not None:
            if rec_sha_raw.strip() != rec_struct_sha_raw.strip():
                raise ValueError(
                    f"recoveryExport.pdfSha256 mismatch (recovery={rec_sha_raw.strip()!r}, structure={rec_struct_sha_raw.strip()!r})"
                )
        if rec_struct is not None:
            if not isinstance(rec_sha_raw, str) or not _SHA256_HEX_RE.fullmatch(rec_sha_raw.strip()):
                raise ValueError(
                    f'recoveryExport.structure requires a valid 64-hex recoveryExport.pdfSha256 (got {rec_sha_raw!r})'
                )
            validate_pdf_structure_contract(
                rec_struct,
                rec_sha_raw.strip(),
                'recovery',
            )

    # B23-42: Strictly require string types BEFORE trimming/validating candidate identity fields
    # (rejecting JSON integers such as 40-digit candidateCommit or 64-digit executableSha256!).
    def _require_optional_str(field: str) -> str:
        val = export_evidence.get(field)
        if val is None:
            return ''
        if not isinstance(val, str):
            raise ValueError(f'Malformed {field} in app-export-evidence.json (expected string, got {type(val).__name__})')
        return val.strip()

    raw_candidate_commit = _require_optional_str('candidateCommit')
    legacy_source_commit = _require_optional_str('sourceCommit')
    raw_provenance = _require_optional_str('candidateProvenance')
    runner_commit = next(iter(runner_fields.values()), '')
    executable_sha = _require_optional_str('executableSha256')

    # B11-40: Apply the same strict 40-hex commit, 64-hex executable digest, and non-empty record-ID
    # validation to imported evidence that the exporter applies when producing build records.
    if executable_sha and not _SHA256_HEX_RE.fullmatch(executable_sha):
        raise ValueError(
            f"Malformed executableSha256 in app-export-evidence.json (expected 64 lowercase hex chars, got {executable_sha!r})"
        )
    if raw_candidate_commit and raw_candidate_commit != 'unknown' and not _COMMIT_HEX_RE.fullmatch(raw_candidate_commit):
        raise ValueError(
            f"Malformed candidateCommit in app-export-evidence.json (expected 40 lowercase hex chars, got {raw_candidate_commit!r})"
        )

    if raw_provenance.startswith('verified-build-record:'):
        if not _VERIFIED_PROVENANCE_RE.fullmatch(raw_provenance):
            raise ValueError(
                f"Malformed candidateProvenance record identifier in app-export-evidence.json: {raw_provenance!r}"
            )
        if not _COMMIT_HEX_RE.fullmatch(raw_candidate_commit):
            raise ValueError(
                f"Verified build record requires a 40-hex candidateCommit (got {raw_candidate_commit!r})"
            )
        if not _SHA256_HEX_RE.fullmatch(executable_sha):
            raise ValueError(
                f"Verified build record requires a 64-hex executableSha256 (got {executable_sha!r})"
            )
        candidate_commit = raw_candidate_commit
        candidate_provenance = raw_provenance
    else:
        # Follow the exporter's provenance rule strictly (B9-32): never promote legacy `sourceCommit`
        # or an unproven `candidateCommit` to verified candidate provenance when `executableSha256` or
        # a `verified-build-record:` provenance marker is absent.
        candidate_commit = ''
        candidate_provenance = 'unknown'

    if not candidate_commit and not executable_sha and not legacy_source_commit:
        raise ValueError('Missing candidateCommit, executableSha256, and sourceCommit in app-export-evidence.json')

    if candidate_commit:
        candidate_display = candidate_commit[:7]
        if runner_commit and runner_commit != candidate_commit:
            candidate_display += f'（验证脚本：{runner_commit[:7]}）'
    elif executable_sha:
        candidate_display = f'未知提交（可执行文件 sha256:{executable_sha[:12]}'
        if runner_commit:
            candidate_display += f'，验证脚本：{runner_commit[:7]}'
        candidate_display += '）'
    else:
        candidate_display = '未知提交（缺少可执行文件摘要与构建证明；历史 sourceCommit 未核验）'

    return {
        'candidateCommit': candidate_commit or 'unknown',
        'candidateProvenance': candidate_provenance,
        'candidateExecutableSha256': executable_sha or None,
        'legacyUnverifiedSourceCommit': (legacy_source_commit if (legacy_source_commit and not candidate_commit) else None),
        'runnerCommit': runner_commit or None,
        'candidateDisplay': candidate_display,
        'structureComplete': bool(structure is not None),
        'recoveryStructureComplete': bool(isinstance(recovery_export, dict) and recovery_export.get('structure') is not None),
    }


def _atomic_write_bytes(path: Path, data: bytes) -> None:
    import os
    import tempfile

    fd, tmp = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
        dfd = os.open(str(path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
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


def build_review_packet(root: Path) -> Path:
    import fcntl
    import os
    import time

    out = root / 'output/pdf/issue64-review'
    out.mkdir(parents=True, exist_ok=True)
    lock_path = out / '.build-review-packet.lock'
    # B15-33 & B17-25: Acquire the output lock and invalidate any prior approval BEFORE importing
    # optional renderer dependencies (PyMuPDF/fitz) or creating items/, so an early failure can
    # NEVER leave an old `reviewerSignOff: true` beside a newly replaced candidate!
    with open(lock_path, 'w', encoding='utf-8') as lock_fh:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
        try:
            return _build_review_packet_locked(root, out, os, time)
        finally:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)


def _build_review_packet_locked(root: Path, out: Path, os, time) -> Path:
    manifest_path = out / 'manifest.json'
    # B16-16 & B17-25: Atomically invalidate any previous approval under the lock BEFORE importing
    # fitz, creating items/, or reading inputs, and persist an explicit failed status on ANY abort!
    if manifest_path.exists():
        rebuilding_stub = {
            'layout': 'one item per row; reference / actual output / feedback',
            'reviewerSignOff': False,
            'visualPageApproved': False,
            'reviewStatus': 'rebuilding',
        }
        _atomic_write_bytes(manifest_path, (json.dumps(rebuilding_stub, indent=2) + '\n').encode('utf-8'))

    try:
        import fitz
        items = out / 'items'
        items.mkdir(parents=True, exist_ok=True)
        return _build_review_packet_body(root, out, items, manifest_path, fitz, os, time)
    except BaseException as exc:
        failed_stub = {
            'layout': 'one item per row; reference / actual output / feedback',
            'reviewerSignOff': False,
            'visualPageApproved': False,
            'reviewStatus': 'failed',
            'failureReason': str(exc),
        }
        try:
            _atomic_write_bytes(manifest_path, (json.dumps(failed_stub, indent=2) + '\n').encode('utf-8'))
        except Exception:
            pass
        raise


def _build_review_packet_body(root: Path, out: Path, items: Path, manifest_path: Path, fitz, os, time) -> Path:
    cases_path = root / 'docs/research/issue64/math-cases.json'
    cases_bytes = cases_path.read_bytes()
    try:
        raw_cases = loads_json_no_duplicate_keys(cases_bytes, 'math-cases.json')
        cases = validate_cases_contract(raw_cases)
    except ValueError as exc:
        raise SystemExit(str(exc))
    reference_path = root / 'output/pdf/issue64-independent-reference.pdf'
    candidate_path = out / 'candidate.pdf'
    numbering_path = out / 'numbering-contracts.pdf'
    evidence_path = out / 'app-export-evidence.json'

    # B12-30 & B17-26: Read EVERY review input ONCE into memory and bind all crops, embedded
    # downloads, manifest digest inventory, and final pre-approval verification to those exact bytes!
    reference_bytes = reference_path.read_bytes()
    candidate_bytes = candidate_path.read_bytes()
    numbering_bytes = numbering_path.read_bytes()
    evidence_bytes = evidence_path.read_bytes()

    actual_candidate_sha = hashlib.sha256(candidate_bytes).hexdigest()
    try:
        export_evidence = loads_json_no_duplicate_keys(evidence_bytes, 'app-export-evidence.json')
        validated = validate_export_evidence(export_evidence, actual_candidate_sha)
    except ValueError as exc:
        raise SystemExit(str(exc))

    reference = fitz.open(stream=reference_bytes, filetype='pdf')
    candidate = fitz.open(stream=candidate_bytes, filetype='pdf')

    candidate_commit = '' if validated['candidateCommit'] == 'unknown' else validated['candidateCommit']
    candidate_provenance = validated['candidateProvenance']
    executable_sha = validated['candidateExecutableSha256'] or ''
    legacy_source_commit = validated['legacyUnverifiedSourceCommit'] or ''
    runner_commit = validated['runnerCommit'] or ''
    candidate_display = validated['candidateDisplay']

    # PDF-point viewports, checked against the original complete pages. No formula is re-typeset here.
    reference_boxes = {
    'M01': (64,157,114,176), 'M02': (64,196,99,214), 'M03': (64,230,114,251),
    'M04': (64,267,129,289), 'M05': (248,309,346,350), 'M06': (252,380,342,423),
    'M07': (185,451,410,548), 'M08': (201,571,394,620), 'M09': (265,650,532,678),
    'M10': (64,699,84,718), 'M11': (267,744,327,780)}
    candidate_boxes = {
    'M01': (0,(169.8,305,242.2,332)), 'M02': (0,(357,307,409,331)), 'M03': (0,(442.8,303,514,332)),
    'M04': (0,(186,347,285.5,373)), 'M05': (0,(218,431,378,484)), 'M06': (0,(222,540,372,599)),
    'M07': (1,(113,118,485,271)), 'M08': (1,(134,325,460,381)), 'M09': (1,(244,432,540,465)),
    'M10': (1,(170.5,476,193.2,503)), 'M11': (1,(247,558,348,605)), 'M13': (0,(53,200,163,229))}
    def uri_bytes(data: bytes, mime: str) -> str:
        return 'data:' + mime + ';base64,' + base64.b64encode(data).decode()
    # B14-21 & B15-34: Render ALL crops and HTML into memory FIRST, keyed strictly by case ID!
    crop_buffers: dict[Path, bytes] = {}
    def crop(document, page_number, box, filename, scale):
        path = items / filename
        pix = document[page_number].get_pixmap(matrix=fitz.Matrix(3,3),clip=fitz.Rect(box),alpha=False)
        png_bytes = pix.tobytes('png')
        crop_buffers[path] = png_bytes
        return f'<button type="button" class="formula-image" aria-label="放大公式"><img alt="公式图像" style="width:{(box[2]-box[0])*scale}px" src="{uri_bytes(png_bytes,"image/png")}"></button>'
    rows=[]
    for case in cases:
        ident=case['id']
        case_name = _CASE_NAMES[ident]
        case_hint = _CASE_HINTS[ident]
        if ident in reference_boxes:
            expected=crop(reference,0,reference_boxes[ident],ident+'-reference.png',2)
        elif ident=='M13':
            expected='<div class="native-math">'+case['tex']+'</div>'
        else:
            expected='<div class="behavior"><strong>应当报错，拒绝导出</strong><p>不能把无效命令显示成正常公式。</p></div>'
        if ident in candidate_boxes:
            p,box=candidate_boxes[ident];actual=crop(candidate,p,box,ident+'-app.png',1.35)
        else:
            actual='<div class="behavior actual"><strong>App 已拒绝导出</strong><p>未生成 PDF 文件。</p><small>来自实际 App 导出验证记录，不是错误界面截图。</small></div>'
        options=''.join(f'<label class="choice"><input type="radio" name="{ident}" value="{label}"><span>{label}</span></label>' for label in ['一致','不一致','内容一致，但排版有问题','无法判断'])
        rows.append(f'''<tr data-case="{ident}"><td><div class="item-label"><b>{ident}</b> {case_name}</div><div class="visual">{expected}</div><p class="hint">{case_hint}</p></td><td><div class="app-label">{case_name}</div><div class="visual">{actual}</div></td><td class="feedback"><fieldset><legend class="sr-only">{ident} 的反馈</legend>{options}</fieldset><textarea aria-label="{ident} 补充说明" placeholder="补充说明（可不填）" rows="2"></textarea><details><summary>查看原始输入</summary><pre>{html.escape(case['tex'])}</pre></details></td></tr>''')
    page=r'''<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Issue 64 · 逐项公式对比</title>
<style>*{box-sizing:border-box}body{margin:0;background:#f4f6fa;color:#17212e;font:16px/1.55 system-ui,sans-serif}main{max-width:1680px;margin:auto;padding:24px}h1{font-size:28px;margin:0 0 8px}.intro{margin:0 0 18px;color:#4b586a}.table-wrap{overflow:visible;border:1px solid #d8e0ea;border-radius:12px;background:white}table{border-collapse:collapse;width:100%;min-width:1050px;table-layout:fixed}col.compare{width:37%}col.feedback-col{width:26%}th{background:#eaf0f8;text-align:left;padding:16px 20px;font-size:18px;position:sticky;top:0;z-index:1}tr{scroll-margin-top:72px}td{vertical-align:top;padding:20px;border-top:1px solid #dce3ed}td+td{border-left:1px solid #e5eaf1}.item-label,.app-label{font-size:15px;margin-bottom:16px}.item-label b{color:#1c5cac;margin-right:8px}.app-label{color:#66758a}.visual{min-height:90px;display:flex;align-items:center;justify-content:center;padding:10px 0}.formula-image{border:0;padding:0;background:white;cursor:zoom-in;max-width:100%}.formula-image img{display:block;max-width:100%;height:auto}.hint{font-size:14px;color:#637087;margin:12px 0 0}.native-math{font-size:25px}.behavior{width:100%;background:#f7f8fa;padding:16px;border-radius:8px;font-size:15px}.behavior p{margin:6px 0}.behavior small{color:#66758a}.actual{background:#fff5e4}fieldset{border:0;margin:0;padding:0}.choice{display:flex;align-items:flex-start;gap:8px;padding:6px 0;cursor:pointer;font-size:15px}.choice input{margin-top:5px;accent-color:#155dcc}.feedback textarea{width:100%;margin-top:8px;border:1px solid #c8d2df;border-radius:6px;padding:8px;font:14px/1.5 system-ui;resize:vertical}details{font-size:13px;color:#69768a;margin-top:10px}summary{cursor:pointer}pre{white-space:pre-wrap;overflow-wrap:anywhere;font-size:12px}.sr-only{position:absolute;clip:rect(0,0,0,0);width:1px;height:1px;overflow:hidden}.footer{margin-top:20px;padding:20px;background:white;border:1px solid #dce3ed;border-radius:12px}.footer p{margin:0 0 12px}.primary{background:#155dcc;color:white;border:0;border-radius:7px;padding:10px 18px;font:16px system-ui;cursor:pointer}.progress{font-size:14px;color:#526075;margin-left:12px}#report{display:block;width:100%;min-height:180px;margin-top:14px;padding:12px;font:14px/1.6 system-ui;border:1px solid #c8d2df;border-radius:6px}#report[hidden]{display:none}.sources a{display:inline-block;margin:6px 20px 6px 0;color:#155dcc}dialog{max-width:94vw;max-height:92vh;border:1px solid #9ca8b7;border-radius:10px;padding:20px}dialog::backdrop{background:#0008}dialog img{display:block;max-width:85vw;max-height:75vh;width:auto;height:auto}dialog button{float:right;margin-bottom:12px;padding:6px 12px}tr.done{background:#fbfdff}@media(max-width:1100px){.table-wrap{overflow-x:auto}main{padding:12px}h1{font-size:24px}}@media print{.feedback,.footer{display:none}table{min-width:0}th,td{position:static}}</style>
<main><h1>逐项公式对比</h1><p class="intro">每行只看一项：对比左、中两列，在右侧选择。字体和字号不同可以接受；重点看公式内容、结构和编号。</p>
<div class="table-wrap"><table><colgroup><col class="compare"><col class="compare"><col class="feedback-col"></colgroup><thead><tr><th>① 正确参照</th><th>② App 实际输出</th><th>③ 你的判断</th></tr></thead><tbody>__ROWS__</tbody></table></div>
<section class="footer"><p>选完后点击下面的按钮，把生成的文字复制回聊天。不确定的项目选“无法判断”即可。</p><button class="primary" id="generate">生成反馈摘要</button><span class="progress" id="progress" aria-live="polite">已判断 0 / 13 项</span><textarea id="report" hidden readonly aria-label="复制回聊天的反馈摘要"></textarea>
<details class="sources"><summary>参照来源与完整 PDF（无需先看）</summary><p>左侧 M01–M11 截自独立 TeX 编译参照，M13 使用浏览器原生 MathML；中间有效公式截自候选 App 的实际 PDF。M12 比较错误导出行为。图片仅裁取对应区域，没有重新绘制公式。此页不自动上传反馈。</p>__LINKS__<p>候选实现：__CANDIDATE_COMMIT__。点击公式图片可放大。编号跳转可在候选 PDF 中点击 (1) 检查。</p></details></section></main>
<dialog id="zoom"><button type="button" id="closeZoom">关闭</button><img id="zoomImage" alt="放大的公式"></dialog>
<script>const rows=[...document.querySelectorAll('tr[data-case]')],dialog=document.getElementById('zoom');function update(){const n=rows.filter(r=>r.querySelector('input:checked')).length;document.getElementById('progress').textContent='已判断 '+n+' / 13 项';rows.forEach(r=>r.classList.toggle('done',!!r.querySelector('input:checked')));}document.querySelectorAll('input[type=radio]').forEach(i=>i.onchange=update);document.querySelectorAll('.formula-image').forEach(b=>b.onclick=()=>{document.getElementById('zoomImage').src=b.querySelector('img').src;dialog.showModal();});document.getElementById('closeZoom').onclick=()=>dialog.close();document.getElementById('generate').onclick=()=>{const lines=rows.map(r=>{const selected=r.querySelector('input:checked');const note=r.querySelector('textarea').value.trim();return r.dataset.case+'：'+(selected?selected.value:'未核对')+(note?'；'+note:'');});const report=document.getElementById('report');report.value='Issue 64 公式复核\n'+lines.join('\n');report.hidden=false;report.focus();report.select();};</script></html>'''
    links=[]
    for buf,label,name in [(reference_bytes,'独立参照 PDF','reference.pdf'),(candidate_bytes,'App 输出 PDF','candidate.pdf'),(numbering_bytes,'补充编号案例 PDF','numbering-contracts.pdf')]:
        links.append(f'<a download="{name}" href="{uri_bytes(buf,"application/pdf")}">{label}</a>')
    page=page.replace('__ROWS__',''.join(rows)).replace('__LINKS__',''.join(links)).replace('__CANDIDATE_COMMIT__',html.escape(candidate_display))
    page_bytes = page.encode('utf-8')
    expected_page_sha = hashlib.sha256(page_bytes).hexdigest()
    index_path = out / 'index.html'
    manifest_path = out / 'manifest.json'

    input_digests = {
        cases_path: hashlib.sha256(cases_bytes).hexdigest(),
        reference_path: hashlib.sha256(reference_bytes).hexdigest(),
        candidate_path: actual_candidate_sha,
        numbering_path: hashlib.sha256(numbering_bytes).hexdigest(),
        evidence_path: hashlib.sha256(evidence_bytes).hexdigest(),
    }
    manifest_files = {
        str(p.relative_to(root)): digest for p, digest in input_digests.items()
    }
    manifest_files[str(index_path.relative_to(root))] = expected_page_sha
    for crop_path in sorted(crop_buffers.keys()):
        manifest_files[str(crop_path.relative_to(root))] = hashlib.sha256(crop_buffers[crop_path]).hexdigest()
    # B22-62 & R40 F-04: Compute a canonical build-binding digest ONLY when a valid 64-hex
    # executableSha256 identifies the tested candidate binary so legacy sourceCommit-only packets
    # can retain visualPageApproved without ever granting build-level reviewerSignOff!
    has_valid_executable_digest = bool(_SHA256_HEX_RE.fullmatch(executable_sha))
    expected_build_binding_sha = (
        hashlib.sha256(
            json.dumps(
                {
                    'reviewedPageSha256': expected_page_sha,
                    'candidateCommit': candidate_commit or 'unknown',
                    'candidateProvenance': candidate_provenance,
                    'candidateExecutableSha256': executable_sha,
                    'appExportEvidenceSha256': input_digests[evidence_path],
                    'candidatePdfSha256': actual_candidate_sha,
                },
                sort_keys=True,
                separators=(',', ':'),
            ).encode('utf-8')
        ).hexdigest()
        if has_valid_executable_digest
        else None
    )
    manifest={'layout':'one item per row; reference / actual output / feedback','candidateCommit':candidate_commit or 'unknown','candidateProvenance':candidate_provenance,'candidateExecutableSha256':executable_sha or None,'legacyUnverifiedSourceCommit':(legacy_source_commit if (legacy_source_commit and not candidate_commit) else None),'runnerCommit':runner_commit or None,'expectedReviewedPageSha256':expected_page_sha,'expectedBuildBindingSha256':expected_build_binding_sha,'reviewerSignOff':False,'visualPageApproved':False,'originalCases':len(cases),'referencePDF':str(reference_path.relative_to(root)),'referenceCropBoxes':reference_boxes,'candidateCropBoxes':candidate_boxes,'files':manifest_files}

    # B14-21: Atomically invalidate any prior manifest approval BEFORE touching ANY visible file
    # (crops or index.html) so an interruption or unreadable receipt mid-rebuild can NEVER leave
    # an old `reviewerSignOff: true` beside newly written crops/HTML!
    if manifest_path.exists():
        rebuilding_manifest = {
            'layout': manifest['layout'],
            'candidateCommit': manifest['candidateCommit'],
            'candidateProvenance': manifest['candidateProvenance'],
            'candidateExecutableSha256': manifest['candidateExecutableSha256'],
            'runnerCommit': manifest['runnerCommit'],
            'reviewerSignOff': False,
            'visualPageApproved': False,
            'reviewStatus': 'rebuilding',
        }
        _atomic_write_bytes(manifest_path, (json.dumps(rebuilding_manifest, indent=2) + '\n').encode('utf-8'))

    # Atomically publish all staged crops and index.html
    for crop_path in sorted(crop_buffers.keys()):
        _atomic_write_bytes(crop_path, crop_buffers[crop_path])
    _atomic_write_bytes(index_path, page_bytes)

    receipt_path = out / 'human-review.json'
    manifest['reviewStatus'] = 'pending'
    if receipt_path.exists():
        receipt_bytes = receipt_path.read_bytes()
        receipt_sha = hashlib.sha256(receipt_bytes).hexdigest()
        manifest['reviewReceipt'] = str(receipt_path.relative_to(root))
        manifest['reviewReceiptSha256'] = receipt_sha
        try:
            # B28-48 & B31-16: Share the single duplicate-key-rejecting JSON decoder!
            receipt = loads_json_no_duplicate_keys(receipt_bytes, 'human-review.json')
        except Exception:
            receipt = None
        if not isinstance(receipt, dict):
            manifest['reviewStatus'] = 'invalid'
        elif receipt.get('reviewedPageSha256') != expected_page_sha:
            manifest['reviewStatus'] = 'stale'
        else:
            approved = receipt.get('approved')
            decision = receipt.get('decision')
            scope = receipt.get('scope')
            reviewer = receipt.get('reviewer')
            reviewed_at = receipt.get('reviewedAt')
            receipt_binding = receipt.get('reviewedBuildBindingSha256')
            manifest['reviewScope'] = scope
            if approved is False or decision == 'rejected':
                manifest['reviewStatus'] = 'rejected'
            elif (
                approved is True
                and decision == 'approved'
                and isinstance(reviewer, str)
                and bool(reviewer.strip())
                and isinstance(reviewed_at, str)
                and bool(reviewed_at.strip())
            ):
                if not scope_covers_required_cases(scope):
                    manifest['reviewStatus'] = 'partial'
                else:
                    manifest['visualPageApproved'] = True
                    # B22-62 & R40 F-04: Require a valid 64-hex candidate executableSha256 AND a
                    # matching reviewedBuildBindingSha256 before granting build-level reviewerSignOff=True!
                    if not has_valid_executable_digest:
                        manifest['reviewerSignOff'] = False
                        manifest['reviewStatus'] = 'missing-executable-digest'
                    elif (
                        isinstance(receipt_binding, str)
                        and _SHA256_HEX_RE.fullmatch(receipt_binding)
                        and receipt_binding == expected_build_binding_sha
                    ):
                        manifest['reviewerSignOff'] = True
                        manifest['reviewStatus'] = 'approved'
                    else:
                        manifest['reviewerSignOff'] = False
                        manifest['reviewStatus'] = 'stale-build-binding'
            else:
                manifest['reviewStatus'] = 'invalid'

    # Optional test sync hook right before final manifest publication (B15-33).
    pause_ready = os.environ.get('FLUX_TEST_PACKET_READY_FILE')
    pause_release = os.environ.get('FLUX_TEST_PACKET_RELEASE_FILE')
    if pause_ready:
        Path(pause_ready).write_text('ready\n', encoding='utf-8')
    if pause_release:
        dl = time.monotonic() + 10.0
        while time.monotonic() < dl and not Path(pause_release).exists():
            time.sleep(0.02)

    # B15-33, B17-26, B23-43 & B27-49: ALWAYS re-verify ALL referenced inputs, rendered index.html,
    # and crop buffers on disk immediately before publishing ANY review packet (pending, rejected,
    # invalid, partial, stale-build-binding, or approved!) so no packet can ever publish stale file
    # hashes, and apply receipt-specific verification whenever a receipt was read or appeared!
    is_approved_packet = bool(manifest['reviewerSignOff'] or manifest['visualPageApproved'])
    stage_desc = 'approval' if is_approved_packet else 'publication'
    for input_path, expected_digest in input_digests.items():
        if not input_path.is_file() or hashlib.sha256(input_path.read_bytes()).hexdigest() != expected_digest:
            raise SystemExit(
                f'{input_path.name} mutated on disk before final manifest {stage_desc}; refusing stale {stage_desc}.'
            )
    if not index_path.is_file() or hashlib.sha256(index_path.read_bytes()).hexdigest() != expected_page_sha:
        raise SystemExit(f'index.html mutated on disk before final manifest {stage_desc}; refusing stale {stage_desc}.')
    for crop_path, expected_buf in crop_buffers.items():
        if not crop_path.is_file() or hashlib.sha256(crop_path.read_bytes()).hexdigest() != hashlib.sha256(expected_buf).hexdigest():
            raise SystemExit(f'{crop_path.name} mutated on disk before final manifest {stage_desc}; refusing stale {stage_desc}.')
    if is_approved_packet or manifest.get('reviewReceiptSha256') is not None:
        if not receipt_path.is_file() or hashlib.sha256(receipt_path.read_bytes()).hexdigest() != manifest.get('reviewReceiptSha256'):
            raise SystemExit(f'human-review.json mutated on disk before final manifest {stage_desc}; refusing stale {stage_desc}.')
    elif os.path.lexists(receipt_path):
        raise SystemExit(f'human-review.json appeared on disk before final manifest {stage_desc}; refusing stale {stage_desc}.')

    # Atomically write + fsync final manifest.json last so it can never be truncated mid-write!
    _atomic_write_bytes(manifest_path, (json.dumps(manifest, indent=2) + '\n').encode('utf-8'))
    return index_path


def main() -> int:
    root = Path(__file__).resolve().parents[2]
    print(build_review_packet(root))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
