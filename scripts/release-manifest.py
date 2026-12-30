#!/usr/bin/env python3
"""Bind publication to the exact prepared tag, branch, per-commit history, notes, and package bytes."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ALLOWED_POST_TAG_FILES = {b'macports/Portfile', b'appcast.xml'}
ALLOWED_PREP_POST_TAG_FILES = {b'macports/Portfile'}


def _reject_duplicate_json_pairs(pairs: list[tuple[str, object]]) -> dict[str, object]:
    """B28-14: Reject duplicate JSON object keys at every nesting level."""
    obj: dict[str, object] = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError(f'Duplicate JSON key {k!r} in release manifest')
        obj[k] = v
    return obj


def loads_unique_json(text: str, *, context: str = 'release manifest') -> object:
    try:
        return json.loads(text, object_pairs_hook=_reject_duplicate_json_pairs)
    except ValueError as exc:
        sys.exit(f'Malformed or duplicate-key JSON in {context}: {exc}')


def _require_unredirected_git_checkout() -> None:
    """R51: Reject inherited Git redirection variables and verify git top-level equals cwd."""
    for var_name in (
        'GIT_DIR',
        'GIT_WORK_TREE',
        'GIT_COMMON_DIR',
        'GIT_OBJECT_DIRECTORY',
        'GIT_ALTERNATE_OBJECT_DIRECTORIES',
        'GIT_GRAFT_FILE',
    ):
        if os.environ.get(var_name):
            sys.exit(
                f'Redirected Git environment variable {var_name} is not supported during '
                f'release manifest operations; unset {var_name} and run from the target checkout.'
            )
    cwd_phys = Path.cwd().resolve()
    try:
        top = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'], text=True).strip()
    except subprocess.CalledProcessError as exc:
        sys.exit(f'Could not resolve Git repository top-level during release manifest operation: {exc}')
    if Path(top).resolve() != cwd_phys:
        sys.exit(
            f'Git top-level ({Path(top).resolve()}) disagrees with current working directory ({cwd_phys}); '
            'refusing cross-checkout release manifest operation.'
        )


def git_text(*args: str) -> str:
    return subprocess.check_output(['git', *args], text=True).strip()


def git_bytes(*args: str) -> bytes:
    return subprocess.check_output(['git', *args])


def _fsync_dir(dir_path: Path) -> None:
    dfd = os.open(str(dir_path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', suffix='.tmp', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    _fsync_dir(path.parent)


def verify_post_tag_history(tag_commit: str, target_commit=None, *, prep_only: bool = False) -> None:
    branch = git_text('branch', '--show-current')
    if branch != 'master':
        sys.exit(f'Release manifest requires master branch (current: {branch or "detached"})')
    head_commit = target_commit or git_text('rev-parse', 'HEAD')
    subprocess.run(['git', 'merge-base', '--is-ancestor', tag_commit, head_commit], check=True)
    if head_commit == tag_commit:
        return

    # Reject any merge commits introduced after the release tag.
    merges = [c for c in git_text('rev-list', '--merges', f'{tag_commit}..{head_commit}').splitlines() if c]
    if merges:
        sys.exit(
            f'Target commit {head_commit[:12]} contains unauthorized merge commit(s) after tag ({", ".join(merges[:3])}); '
            'refusing publication from diverged branch'
        )

    allowed_files = ALLOWED_PREP_POST_TAG_FILES if prep_only else ALLOWED_POST_TAG_FILES
    # Inspect EVERY individual post-tag commit with exact NUL-delimited byte paths (no .strip() normalization)
    # so change+revert pairs and whitespace-padded filenames cannot bypass checks.
    commits = [c for c in git_text('rev-list', f'{tag_commit}..{head_commit}').splitlines() if c]
    for commit_sha in commits:
        raw_paths = git_bytes('diff-tree', '--no-commit-id', '--name-only', '-r', '-z', commit_sha)
        changed_paths = [p for p in raw_paths.split(b'\0') if p]
        unexpected = sorted(set(changed_paths) - allowed_files)
        if unexpected:
            rendered = ', '.join(repr(p.decode('utf-8', 'surrogateescape')) for p in unexpected)
            sys.exit(
                f'Commit {commit_sha[:12]} after tag touches non-release path(s) ({rendered}); '
                'refusing publication from diverged branch'
            )

    if prep_only:
        # B12-05: Preparation pushes must NEVER carry an unverified appcast.xml change; require exact blob match with tag.
        def maybe_blob(oid: str, path: str):
            proc = subprocess.run(['git', 'cat-file', '-e', f'{oid}:{path}'], capture_output=True)
            if proc.returncode != 0:
                return None
            return git_bytes('show', f'{oid}:{path}')

        tag_appcast = maybe_blob(tag_commit, 'appcast.xml')
        head_appcast = maybe_blob(head_commit, 'appcast.xml')
        if tag_appcast != head_appcast:
            sys.exit(
                f'Preparation commit {head_commit[:12]} changes appcast.xml relative to tag {tag_commit[:12]}; '
                'reserve appcast updates strictly for publication'
            )


def compute_rmd160(payload: bytes) -> str:
    proc = subprocess.run(['openssl', 'dgst', '-rmd160'], input=payload, capture_output=True)
    if proc.returncode == 0:
        tokens = proc.stdout.decode('utf-8', 'replace').strip().split()
        if tokens and re.fullmatch(r'[0-9a-f]{40}', tokens[-1]):
            return tokens[-1]
    err_text = proc.stderr.decode('utf-8', 'replace').strip()
    err_lower = err_text.lower()
    if any(tok in err_lower for tok in ('unsupported', 'unknown option', 'invalid digest', 'legacy')):
        for cmd in (
            ['openssl', 'dgst', '-provider', 'legacy', '-provider', 'default', '-rmd160'],
            ['/usr/bin/openssl', 'dgst', '-rmd160'],
        ):
            try:
                fb = subprocess.run(cmd, input=payload, capture_output=True)
            except OSError:
                continue
            if fb.returncode == 0:
                tokens = fb.stdout.decode('utf-8', 'replace').strip().split()
                if tokens and re.fullmatch(r'[0-9a-f]{40}', tokens[-1]):
                    return tokens[-1]
            err_text = fb.stderr.decode('utf-8', 'replace').strip() or err_text
    sys.exit(f'Failed to compute RIPEMD-160 digest for MacPorts tarball: {err_text or f"rc={proc.returncode}"}')


def strip_tcl_comments(text: str) -> str:
    out_lines = []
    for raw_line in text.splitlines():
        if re.match(r'^\s*#', raw_line):
            continue
        # Remove unquoted inline Tcl comments (preceded by semicolon + optional whitespace).
        cleaned = re.sub(r';\s*#.*$', ';', raw_line)
        out_lines.append(cleaned)
    return '\n'.join(out_lines)


def _sub_non_comment_lines(raw: str, pattern: str, repl: str) -> tuple[str, int]:
    total = 0
    out_lines = []
    for ln in raw.splitlines(keepends=True):
        if re.match(r'^[ \t]*#', ln):
            out_lines.append(ln)
            continue
        m_inline = re.search(r';[ \t]*#.*$', ln)
        if m_inline:
            code_part = ln[:m_inline.start()]
            comment_part = ln[m_inline.start():]
        else:
            code_part = ln
            comment_part = ''
        updated_code, count = re.subn(pattern, repl, code_part)
        total += count
        out_lines.append(updated_code + comment_part)
    return ''.join(out_lines), total


def derive_expected_portfile_bytes(tag_commit: str, version: str, rmd160: str, sha256: str, size: int) -> bytes:
    """Independently derive the exact expected macports/Portfile bytes from tag_commit:macports/Portfile (B14-02)."""
    try:
        tag_pf_bytes = git_bytes('show', f'{tag_commit}:macports/Portfile')
    except subprocess.CalledProcessError:
        sys.exit(f'Missing required macports/Portfile at tag commit {tag_commit[:12]}; refusing release')
    text = tag_pf_bytes.decode('utf-8')
    checks = [
        ('github.setup', r'^([ \t]*github\.setup[ \t]+xykong[ \t]+flux-markdown[ \t]+)\S+([ \t]+v\b)', rf'\g<1>{version}\g<2>'),
        ('rmd160', r'(\brmd160[ \t]+)[0-9a-f]+', rf'\g<1>{rmd160}'),
        ('sha256', r'(\bsha256[ \t]+)[0-9a-f]+', rf'\g<1>{sha256}'),
        ('size', r'(\bsize[ \t]+)[0-9]+', rf'\g<1>{size}'),
    ]
    for field_name, pattern, repl in checks:
        text, count = _sub_non_comment_lines(text, pattern, repl)
        if count != 1:
            sys.exit(f'Tag macports/Portfile expected exactly 1 non-comment replacement for {field_name} (got {count})')
    return text.encode('utf-8')


def _resolve_portfile_commit_for_feed_only(tag_commit: str, feed_base_commit: str, stored: dict) -> str:
    """Resolve and verify the prepared Portfile commit for --feed-only recovery (B17-01)."""
    stored_pf_commit = stored.get('portfile_commit')
    if isinstance(stored_pf_commit, str) and re.fullmatch(r'[0-9a-f]{40}', stored_pf_commit):
        verify_post_tag_history(tag_commit, stored_pf_commit, prep_only=True)
        res = subprocess.run(['git', 'merge-base', '--is-ancestor', stored_pf_commit, feed_base_commit])
        if res.returncode != 0:
            sys.exit(
                f'Prepared Portfile commit {stored_pf_commit[:12]} is not an ancestor of '
                f'remote master ({feed_base_commit[:12]}); refusing --feed-only verification'
            )
        return stored_pf_commit

    expected_pf_sha = stored.get('macports_portfile_sha256')
    # Legacy manifest without explicit `portfile_commit`: check tag commit itself first, then walk
    # first-parent commits from tag_commit to feed_base_commit for a verified prep-only Portfile commit.
    candidates = [tag_commit]
    if feed_base_commit != tag_commit:
        walk = [
            c for c in git_text('rev-list', '--reverse', '--first-parent', f'{tag_commit}..{feed_base_commit}').splitlines()
            if c
        ]
        candidates.extend(walk)
    matched: list[str] = []
    for cand in candidates:
        try:
            pf_bytes = git_bytes('show', f'{cand}:macports/Portfile')
        except subprocess.CalledProcessError:
            continue
        if expected_pf_sha and hashlib.sha256(pf_bytes).hexdigest() != expected_pf_sha:
            continue
        # Require that tag_commit..cand only contains prep-only Portfile changes.
        try:
            verify_post_tag_history(tag_commit, cand, prep_only=True)
        except SystemExit:
            continue
        matched.append(cand)
    if matched:
        return matched[0]
    return feed_base_commit


def _require_regular_non_symlink_file(path: Path, label: str) -> None:
    """R53 F-04: Reject symlinks (including repo-relative symlink ancestors) and non-regular files
    before hashing or writing release manifest evidence."""
    if not path.is_absolute():
        cur = Path('.')
        for part in path.parts:
            cur = cur / part
            if cur.is_symlink():
                sys.exit(f'Refusing symlinked {label} path ({path}; symlink component: {cur})')
    if path.is_symlink():
        sys.exit(f'Refusing symlinked {label} path: {path}')
    if not path.is_file():
        sys.exit(f'Missing required {label}: {path}')


def build_manifest(
    version: str,
    require_prep: bool = False,
    target_commit=None,
    preferred_dmg_path=None,
    portfile_commit=None,
    expected_dmg_sha256=None,
    check_worktree_portfile: bool = False,
) -> dict:
    tag = 'v' + version
    tag_oid = git_text('rev-parse', '--verify', f'refs/tags/{tag}')
    commit = git_text('rev-parse', '--verify', f'refs/tags/{tag}^{{commit}}')
    verify_post_tag_history(commit, target_commit)
    tag_version = git_text('show', f'{commit}:.version')
    if tag_version != version:
        sys.exit(f'Tag {tag} .version ({tag_version}) does not match .version ({version})')

    tag_changelog_bytes = git_bytes('show', f'{commit}:CHANGELOG.md')
    tag_changelog_sha256 = hashlib.sha256(tag_changelog_bytes).hexdigest()

    tarball_path = f'build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz'
    versioned_dmg_path = f'build/artifacts/v{version}/FluxMarkdown.dmg'
    shared_dmg_path = 'build/artifacts/FluxMarkdown.dmg'
    if preferred_dmg_path:
        dmg_path = preferred_dmg_path
        if Path(dmg_path).name != 'FluxMarkdown.dmg':
            sys.exit(
                f'Refusing non-canonical DMG basename {Path(dmg_path).name!r} ({dmg_path}); '
                'public release downloads, Sparkle appcast, and Homebrew cask require basename FluxMarkdown.dmg'
            )
        _require_regular_non_symlink_file(Path(dmg_path), 'pinned DMG')
    else:
        v_dmg = Path(versioned_dmg_path)
        if v_dmg.is_symlink():
            sys.exit(f'Refusing symlinked versioned DMG path: {versioned_dmg_path}')
        if v_dmg.is_file():
            dmg_path = versioned_dmg_path
        else:
            dmg_path = shared_dmg_path
        _require_regular_non_symlink_file(Path(dmg_path), 'DMG')
    if Path(dmg_path).name != 'FluxMarkdown.dmg':
        sys.exit(
            f'Refusing non-canonical DMG basename {Path(dmg_path).name!r} ({dmg_path}); '
            'public release downloads require basename FluxMarkdown.dmg'
        )
    notes_path = 'release_notes_tmp.md'
    _require_regular_non_symlink_file(Path(tarball_path), 'MacPorts tarball')
    _require_regular_non_symlink_file(Path(notes_path), 'release notes')

    # Read each artifact ONCE into memory and reuse its exact digest everywhere so concurrent
    # replacements between Portfile verification and manifest hashing can never mix inputs (B7-01, B10-04, B23-01).
    dmg_bytes = Path(dmg_path).read_bytes()
    dmg_sha256 = hashlib.sha256(dmg_bytes).hexdigest()
    if expected_dmg_sha256 and dmg_sha256 != expected_dmg_sha256:
        sys.exit(
            f'DMG {dmg_path} SHA-256 ({dmg_sha256}) disagrees with verified packaging digest '
            f'({expected_dmg_sha256}); refusing manifest creation'
        )
    tarball_bytes = Path(tarball_path).read_bytes()
    tarball_sha256 = hashlib.sha256(tarball_bytes).hexdigest()
    tarball_rmd160 = compute_rmd160(tarball_bytes)
    tarball_size = len(tarball_bytes)
    notes_bytes = Path(notes_path).read_bytes()
    notes_sha256 = hashlib.sha256(notes_bytes).hexdigest()

    # Require macports/Portfile (read from exact portfile_commit or target_commit blob when pinned — B10-05, B17-01)
    # to match version, rmd160, sha256, and size exactly once outside Tcl comments on the exact same tarball bytes.
    resolved_pf_commit = portfile_commit or target_commit
    if resolved_pf_commit:
        try:
            pf_bytes = git_bytes('show', f'{resolved_pf_commit}:macports/Portfile')
        except subprocess.CalledProcessError:
            sys.exit(f'Missing required macports/Portfile at commit {resolved_pf_commit[:12]}; refusing publication manifest')
        # When both target_commit and a distinct portfile_commit are verified in non-feed-only mode,
        # confirm target_commit did not alter macports/Portfile relative to portfile_commit.
        if target_commit and portfile_commit and target_commit != portfile_commit:
            if subprocess.run(['git', 'merge-base', '--is-ancestor', portfile_commit, target_commit]).returncode == 0:
                try:
                    target_pf_bytes = git_bytes('show', f'{target_commit}:macports/Portfile')
                except subprocess.CalledProcessError:
                    sys.exit(f'Missing macports/Portfile at commit {target_commit[:12]}; refusing publication manifest')
                if target_pf_bytes != pf_bytes:
                    sys.exit(
                        f'macports/Portfile at {target_commit[:12]} differs from prepared Portfile commit '
                        f'{portfile_commit[:12]}; refusing publication manifest'
                    )
    else:
        portfile = Path('macports/Portfile')
        _require_regular_non_symlink_file(portfile, 'macports/Portfile')
        pf_bytes = portfile.read_bytes()
    def _validate_portfile_bytes(cand_bytes: bytes) -> None:
        pf_active = strip_tcl_comments(cand_bytes.decode('utf-8'))
        ver_matches = re.findall(r'^\s*github\.setup\s+xykong\s+flux-markdown\s+(\S+)\s+v\b', pf_active, re.M)
        rmd_matches = re.findall(r'\brmd160\s+([0-9a-f]+)\b', pf_active)
        sha_matches = re.findall(r'\bsha256\s+([0-9a-f]+)\b', pf_active)
        size_matches = re.findall(r'\bsize\s+(\d+)\b', pf_active)
        if ver_matches != [version]:
            sys.exit(f'macports/Portfile version mismatch: expected [{version!r}], found {ver_matches!r}')
        if rmd_matches != [tarball_rmd160]:
            sys.exit(f'macports/Portfile rmd160 mismatch: expected [{tarball_rmd160!r}], found {rmd_matches!r}')
        if sha_matches != [tarball_sha256]:
            sys.exit(f'macports/Portfile sha256 mismatch: expected [{tarball_sha256!r}], found {sha_matches!r}')
        if [int(s) for s in size_matches] != [tarball_size]:
            sys.exit(f'macports/Portfile size mismatch: expected [{tarball_size}], found {size_matches!r}')
        # B14-02: Verify complete Portfile bytes match independent derivation from tag commit blob so
        # unrelated packaging edits can never sneak into a checksum-only Portfile commit.
        expected_pf_bytes = derive_expected_portfile_bytes(commit, version, tarball_rmd160, tarball_sha256, tarball_size)
        if cand_bytes != expected_pf_bytes:
            sys.exit(
                f'macports/Portfile differs outside generated checksum/version fields relative to tag commit {commit[:12]}; '
                'refusing release manifest'
            )

    _validate_portfile_bytes(pf_bytes)
    if check_worktree_portfile:
        portfile = Path('macports/Portfile')
        if not portfile.exists() and not portfile.is_symlink():
            sys.exit('Missing required macports/Portfile; refusing publication manifest')
        _require_regular_non_symlink_file(portfile, 'macports/Portfile')
        wt_pf_bytes = portfile.read_bytes()
        _validate_portfile_bytes(wt_pf_bytes)
        if wt_pf_bytes != pf_bytes:
            sys.exit('Working-tree macports/Portfile differs from committed Portfile; refusing publication manifest')

    manifest = {
        'version': version,
        'tag': tag,
        'tag_oid': tag_oid,
        'commit': commit,
        'dmg_path': dmg_path,
        'tag_changelog_sha256': tag_changelog_sha256,
        'macports_portfile_sha256': hashlib.sha256(pf_bytes).hexdigest(),
        'macports_tarball_rmd160': tarball_rmd160,
        'sha256': {
            dmg_path: dmg_sha256,
            tarball_path: tarball_sha256,
            notes_path: notes_sha256,
        },
    }
    if resolved_pf_commit:
        manifest['portfile_commit'] = resolved_pf_commit

    prep_file = Path(f'build/artifacts/prep-v{version}.json')
    if prep_file.is_symlink():
        sys.exit(f'Refusing symlinked preparation evidence {prep_file}')
    if require_prep and not prep_file.is_file():
        sys.exit(f'Missing required preparation evidence {prep_file}; refusing to create release manifest without frozen prep record')
    if prep_file.is_file():
        _require_regular_non_symlink_file(prep_file, 'preparation evidence')
        prep = json.loads(prep_file.read_text(encoding='utf-8'))
        if prep.get('version') != version or prep.get('tag') != tag or prep.get('commit') != commit:
            sys.exit(f'Preparation metadata mismatch in {prep_file}')
        if prep.get('tag_oid') and prep.get('tag_oid') != tag_oid:
            sys.exit(f'Tag object OID ({tag_oid}) differs from frozen preparation metadata ({prep.get("tag_oid")}) in {prep_file}')
        if prep.get('changelog_sha256') and prep.get('changelog_sha256') != tag_changelog_sha256:
            sys.exit(f'Tag CHANGELOG.md digest differs from frozen preparation metadata in {prep_file}')
        if prep.get('notes_sha256') != notes_sha256:
            sys.exit(f'release_notes_tmp.md digest differs from frozen preparation metadata in {prep_file}')
        versioned_notes_path = prep.get('notes_path')
        if versioned_notes_path:
            vp = Path(versioned_notes_path)
            _require_regular_non_symlink_file(vp, 'versioned release notes')
            if hashlib.sha256(vp.read_bytes()).hexdigest() != prep.get('notes_sha256'):
                sys.exit(f'Versioned release notes {vp} digest differs from frozen preparation metadata in {prep_file}')
        manifest['prep_notes_sha256'] = prep['notes_sha256']
        if prep.get('changelog_sha256'):
            manifest['prep_changelog_sha256'] = prep['changelog_sha256']

    return manifest


def verify_portfile_blob(commit_oid: str, version: str, expected_portfile_sha256: str | None = None, tag_commit: str | None = None) -> None:
    """Validate committed macports/Portfile blob at commit_oid against independent tag derivation, tarball, and optional frozen digest (B12-14, B14-02)."""
    tarball_path = Path(f'build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz')
    _require_regular_non_symlink_file(tarball_path, 'MacPorts tarball')
    tarball_bytes = tarball_path.read_bytes()
    tarball_sha256 = hashlib.sha256(tarball_bytes).hexdigest()
    tarball_rmd160 = compute_rmd160(tarball_bytes)
    tarball_size = len(tarball_bytes)
    resolved_tag_commit = tag_commit or git_text('rev-parse', '--verify', f'refs/tags/v{version}^{{commit}}')
    expected_pf_bytes = derive_expected_portfile_bytes(resolved_tag_commit, version, tarball_rmd160, tarball_sha256, tarball_size)
    try:
        pf_bytes = git_bytes('show', f'{commit_oid}:macports/Portfile')
    except subprocess.CalledProcessError:
        sys.exit(f'Missing macports/Portfile at commit {commit_oid[:12]}')
    actual_pf_sha256 = hashlib.sha256(pf_bytes).hexdigest()
    if pf_bytes != expected_pf_bytes:
        sys.exit(
            f'Committed macports/Portfile blob mismatch at {commit_oid[:12]}: differs from expected '
            f'tag-derived Portfile ({resolved_tag_commit[:12]}) or contains unauthorized changes; refusing push'
        )
    if expected_portfile_sha256 and actual_pf_sha256 != expected_portfile_sha256:
        sys.exit(
            f'Committed macports/Portfile at {commit_oid[:12]} (sha256={actual_pf_sha256}) differs from '
            f'verified rendered digest ({expected_portfile_sha256}); refusing push'
        )
    pf_active = strip_tcl_comments(pf_bytes.decode('utf-8'))
    ver_matches = re.findall(r'^\s*github\.setup\s+xykong\s+flux-markdown\s+(\S+)\s+v\b', pf_active, re.M)
    rmd_matches = re.findall(r'\brmd160\s+([0-9a-f]+)\b', pf_active)
    sha_matches = re.findall(r'\bsha256\s+([0-9a-f]+)\b', pf_active)
    size_matches = re.findall(r'\bsize\s+(\d+)\b', pf_active)
    if ver_matches != [version]:
        sys.exit(f'Committed macports/Portfile version mismatch: expected [{version!r}], found {ver_matches!r}')
    if rmd_matches != [tarball_rmd160]:
        sys.exit(f'Committed macports/Portfile rmd160 mismatch: expected [{tarball_rmd160!r}], found {rmd_matches!r}')
    if sha_matches != [tarball_sha256]:
        sys.exit(f'Committed macports/Portfile sha256 mismatch: expected [{tarball_sha256!r}], found {sha_matches!r}')
    if [int(s) for s in size_matches] != [tarball_size]:
        sys.exit(f'Committed macports/Portfile size mismatch: expected [{tarball_size}], found {size_matches!r}')


def main(argv=None) -> int:
    _require_unredirected_git_checkout()
    args = sys.argv[1:] if argv is None else argv
    if args and args[0] == 'verify-history':
        prep_only = False
        rest = list(args[1:])
        if '--prep-only' in rest:
            prep_only = True
            rest.remove('--prep-only')
        if len(rest) in (1, 2):
            tag_commit = git_text('rev-parse', '--verify', rest[0])
            target_commit = git_text('rev-parse', '--verify', rest[1]) if len(rest) == 2 else None
            verify_post_tag_history(tag_commit, target_commit, prep_only=prep_only)
            return 0
    if args and args[0] == 'verify-portfile-blob' and len(args) in (3, 4, 5):
        commit_oid = git_text('rev-parse', '--verify', args[1])
        ver = args[2]
        expected_sha = args[3] if len(args) >= 4 and args[3] else None
        tag_commit = git_text('rev-parse', '--verify', args[4]) if len(args) == 5 and args[4] else None
        verify_portfile_blob(commit_oid, ver, expected_sha, tag_commit)
        return 0

    version = Path('.version').read_text(encoding='utf-8').strip()
    if not re.fullmatch(r'\d+\.\d+\.\d+', version):
        sys.exit(f'Invalid version in .version: {version!r}')

    versioned_record = Path(f'build/artifacts/release-manifest-v{version}.json')
    latest_record = Path('build/artifacts/release-manifest.json')

    def parse_commit_flags(flag_args: list[str]) -> tuple[str | None, str | None, str | None, bool, str | None, str | None, str | None, bool]:
        t_commit = None
        pf_commit = None
        feed_base = None
        print_snapshot = False
        expected_manifest_sha = None
        expected_dmg_path = None
        expected_dmg_sha = None
        repair_latest_alias = False
        seen_target = False
        seen_portfile = False
        seen_feed_base = False
        seen_manifest_sha = False
        seen_dmg_path = False
        seen_dmg_sha = False
        i = 0
        while i < len(flag_args):
            tok = flag_args[i]
            if tok in ('--target-commit', '--history-commit') and i + 1 < len(flag_args):
                if seen_target:
                    sys.exit('Conflicting or duplicate --target-commit / --history-commit flag; specify at most once')
                seen_target = True
                t_commit = git_text('rev-parse', '--verify', flag_args[i + 1])
                i += 2
            elif tok == '--portfile-commit' and i + 1 < len(flag_args):
                if seen_portfile:
                    sys.exit('Duplicate --portfile-commit flag; specify at most once')
                seen_portfile = True
                pf_commit = git_text('rev-parse', '--verify', flag_args[i + 1])
                i += 2
            elif tok == '--feed-base' and i + 1 < len(flag_args):
                if seen_feed_base:
                    sys.exit('Duplicate --feed-base flag; specify at most once')
                seen_feed_base = True
                feed_base = git_text('rev-parse', '--verify', flag_args[i + 1])
                i += 2
            elif tok == '--print-snapshot':
                print_snapshot = True
                i += 1
            elif tok == '--repair-latest-alias':
                repair_latest_alias = True
                i += 1
            elif tok == '--expected-manifest-sha256' and i + 1 < len(flag_args):
                if seen_manifest_sha:
                    sys.exit('Duplicate --expected-manifest-sha256 flag; specify at most once')
                seen_manifest_sha = True
                expected_manifest_sha = flag_args[i + 1].strip().lower()
                if not re.fullmatch(r'[0-9a-f]{64}', expected_manifest_sha):
                    sys.exit(f'Invalid --expected-manifest-sha256 value: {flag_args[i + 1]!r}')
                i += 2
            elif tok == '--expected-dmg-path' and i + 1 < len(flag_args):
                if seen_dmg_path:
                    sys.exit('Duplicate --expected-dmg-path flag; specify at most once')
                seen_dmg_path = True
                expected_dmg_path = flag_args[i + 1].strip()
                if not expected_dmg_path:
                    sys.exit('Invalid empty --expected-dmg-path value')
                i += 2
            elif tok == '--expected-dmg-sha256' and i + 1 < len(flag_args):
                if seen_dmg_sha:
                    sys.exit('Duplicate --expected-dmg-sha256 flag; specify at most once')
                seen_dmg_sha = True
                expected_dmg_sha = flag_args[i + 1].strip().lower()
                if not re.fullmatch(r'[0-9a-f]{64}', expected_dmg_sha):
                    sys.exit(f'Invalid --expected-dmg-sha256 value: {flag_args[i + 1]!r}')
                i += 2
            else:
                sys.exit(
                    'Usage: release-manifest.py write|verify [--target-commit OID] [--history-commit OID] '
                    '[--portfile-commit OID] [--feed-base OID] [--print-snapshot] [--expected-manifest-sha256 SHA] '
                    '[--expected-dmg-path PATH] [--expected-dmg-sha256 SHA] [--repair-latest-alias] '
                    '| verify-history <tag-commit> [target-commit]'
                )
        return t_commit, pf_commit, feed_base, print_snapshot, expected_manifest_sha, expected_dmg_path, expected_dmg_sha, repair_latest_alias

    if args and args[0] == 'write':
        target_commit, portfile_commit, feed_base, print_snapshot, expected_manifest_sha, expected_dmg_path, expected_dmg_sha, repair_latest_alias = parse_commit_flags(args[1:])
        if feed_base is not None or print_snapshot or expected_manifest_sha is not None or repair_latest_alias:
            sys.exit('--feed-base, --print-snapshot, --expected-manifest-sha256, and --repair-latest-alias are only valid with verify')
        tag_commit = git_text('rev-parse', '--verify', f'refs/tags/v{version}^{{commit}}')
        # B19-10, B26-12 & R62 RC-F12: Always resolve ONE effective target commit (defaulting to
        # HEAD when omitted) and derive the prep-only `portfile_commit` from committed Git history
        # so default `write` never freezes an uncommitted worktree Portfile.
        effective_write_target: str = target_commit or git_text('rev-parse', '--verify', 'HEAD')
        resolved_write_pf: str
        if portfile_commit is not None:
            verify_post_tag_history(tag_commit, effective_write_target, prep_only=False)
            verify_post_tag_history(tag_commit, portfile_commit, prep_only=True)
            if subprocess.run(['git', 'merge-base', '--is-ancestor', portfile_commit, effective_write_target]).returncode != 0:
                sys.exit(
                    f'Explicit --portfile-commit {portfile_commit[:12]} is not an ancestor of '
                    f'target commit {effective_write_target[:12]}; refusing manifest creation'
                )
            resolved_write_pf = portfile_commit
        else:
            verify_post_tag_history(tag_commit, effective_write_target, prep_only=False)
            derived_pf = tag_commit
            saw_appcast = False
            commits = [
                line.strip()
                for line in git_text('rev-list', '--reverse', f'{tag_commit}..{effective_write_target}').splitlines()
                if line.strip()
            ]
            for cid in commits:
                raw_paths = subprocess.check_output(
                    ['git', 'diff-tree', '--no-commit-id', '--name-only', '-r', '-z', '--root', cid]
                )
                paths = {p.decode('utf-8', 'surrogateescape') for p in raw_paths.split(b'\0') if p}
                if paths == {'macports/Portfile'} and not saw_appcast:
                    derived_pf = cid
                elif 'appcast.xml' in paths:
                    saw_appcast = True
                    if 'macports/Portfile' in paths:
                        sys.exit(
                            f'Commit {cid[:12]} mixes appcast.xml and macports/Portfile; '
                            'cannot derive a prep-only portfile_commit'
                        )
                elif 'macports/Portfile' in paths and saw_appcast:
                    sys.exit(
                        f'Commit {cid[:12]} modifies macports/Portfile after an appcast.xml commit; '
                        'cannot derive a prep-only portfile_commit'
                    )
            verify_post_tag_history(tag_commit, derived_pf, prep_only=True)
            resolved_write_pf = derived_pf

        # B22-13 & B32-15: Acquire an exclusive writer lock under a bounded monotonic deadline
        # BEFORE inspecting versioned or latest records and publishing!
        import errno, fcntl, math, time as _time
        def _acquire_manifest_lock_bounded(lp: Path) -> int:
            raw_to = os.environ.get('FLUX_RELEASE_LOCK_TIMEOUT', '60').strip()
            try:
                to_val = float(raw_to)
            except ValueError:
                sys.exit(f'Invalid FLUX_RELEASE_LOCK_TIMEOUT: {raw_to!r}')
            if not math.isfinite(to_val) or to_val < 0 or to_val > 86400:
                sys.exit(f'FLUX_RELEASE_LOCK_TIMEOUT must be finite in [0, 86400], got {raw_to!r}')
            dl = _time.monotonic() + to_val
            fd = os.open(str(lp), os.O_CREAT | os.O_RDWR, 0o600)
            try:
                first_probe = True
                while True:
                    if not first_probe and _time.monotonic() >= dl:
                        raise TimeoutError(f'Timed out after {to_val}s waiting for release manifest lock {lp}')
                    first_probe = False
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        if to_val > 0 and _time.monotonic() > dl:
                            fcntl.flock(fd, fcntl.LOCK_UN)
                            raise TimeoutError(f'Timed out after {to_val}s waiting for release manifest lock {lp}')
                        return fd
                    except OSError as lock_err:
                        if lock_err.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
                            raise
                    rem = dl - _time.monotonic()
                    if rem <= 0:
                        raise TimeoutError(f'Timed out after {to_val}s waiting for release manifest lock {lp}')
                    _time.sleep(min(0.05, rem))
            except BaseException:
                os.close(fd)
                raise

        versioned_record.parent.mkdir(parents=True, exist_ok=True)
        lock_path = versioned_record.parent / '.release-manifest.lock'
        try:
            lock_fd = _acquire_manifest_lock_bounded(lock_path)
        except TimeoutError as exc:
            sys.exit(f'❌ {exc}')
        try:
            # Formal manifest creation MUST bind to a verified prep-v<version>.json record (B7-05)
            # and refuses non-identical overwrite of EITHER an existing versioned manifest OR a
            # latest-only manifest for the same version (B7-01, B22-13).
            manifest = build_manifest(
                version,
                require_prep=True,
                target_commit=effective_write_target,
                preferred_dmg_path=expected_dmg_path,
                portfile_commit=resolved_write_pf,
                expected_dmg_sha256=expected_dmg_sha,
            )
            if 'portfile_commit' in manifest:
                verify_post_tag_history(tag_commit, manifest['portfile_commit'], prep_only=True)
            if versioned_record.is_symlink():
                sys.exit(f'Refusing symlinked manifest record {versioned_record}')
            if latest_record.is_symlink():
                sys.exit(f'Refusing symlinked manifest record {latest_record}')
            frozen_versioned_bytes: bytes | None = None
            if versioned_record.is_file():
                frozen_versioned_bytes = versioned_record.read_bytes()
                existing = loads_unique_json(frozen_versioned_bytes.decode('utf-8'), context=str(versioned_record))
                if existing != manifest:
                    sys.exit(
                        f'Existing {versioned_record} differs from newly built manifest; '
                        'refusing to overwrite frozen release evidence'
                    )
            def _archive_latest_only_manifest_bytes(other_ver: str, raw_b: bytes) -> None:
                """B33-05: Before advancing `release-manifest.json` away from a latest-only prior
                release (whose GitHub+Sparkle completed but Homebrew handoff may still be pending),
                atomically archive its exact raw bytes under `release-manifest-v<other_ver>.json`
                so its bound manifest_sha256 stays resolvable on resume."""
                other_versioned = versioned_record.parent / f'release-manifest-v{other_ver}.json'
                if other_versioned.is_symlink():
                    sys.exit(f'Refusing symlinked archive target {other_versioned} while archiving {latest_record}')
                if other_versioned.is_file():
                    if other_versioned.read_bytes() == raw_b:
                        return
                    sys.exit(
                        f'Existing archived {other_versioned} differs from latest-only {latest_record} for v{other_ver}; '
                        'refusing to overwrite frozen release evidence'
                    )
                afd, atmp = tempfile.mkstemp(prefix=f'.archive-v{other_ver}-', suffix='.tmp', dir=str(other_versioned.parent))
                try:
                    with os.fdopen(afd, 'wb') as afh:
                        afh.write(raw_b)
                        afh.flush()
                        os.fsync(afh.fileno())
                    try:
                        os.link(atmp, other_versioned)
                    except FileExistsError:
                        if other_versioned.is_symlink() or not other_versioned.is_file() or other_versioned.read_bytes() != raw_b:
                            sys.exit(
                                f'Conflicting {other_versioned} appeared while archiving latest-only {latest_record}; '
                                'refusing to overwrite frozen release evidence'
                            )
                finally:
                    try:
                        os.unlink(atmp)
                    except OSError:
                        pass
                _fsync_dir(other_versioned.parent)

            def _check_latest_record_before_publish(*, allow_archive_other: bool) -> bytes | None:
                """B31-18, B32-14, B33-04 & B33-05: Under the manifest lock, require canonical raw
                version equality (no leading/trailing whitespace), check same-version manifest
                equality BOTH before versioned creation AND immediately before replacing the latest
                alias, and atomically archive any completed latest-only prior version before
                advancing `release-manifest.json` so pending Homebrew handoffs never lose their
                pinned manifest."""
                if not latest_record.is_file():
                    return None
                raw_b = latest_record.read_bytes()
                parsed_l = loads_unique_json(raw_b.decode('utf-8'), context=str(latest_record))
                if not isinstance(parsed_l, dict):
                    sys.exit(f'Existing {latest_record} is not a valid manifest object; refusing to overwrite')
                raw_other_ver = parsed_l.get('version')
                if not isinstance(raw_other_ver, str) or not re.fullmatch(
                    r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)',
                    raw_other_ver,
                ):
                    sys.exit(
                        f'Existing latest-only {latest_record} has missing or non-canonical version '
                        f'({raw_other_ver!r}); preserving unclassifiable record and refusing to overwrite'
                    )
                other_ver = raw_other_ver
                if other_ver == version:
                    if parsed_l != manifest:
                        sys.exit(
                            f'Existing {latest_record} for v{version} differs from newly built manifest; '
                            'preserving conflicting record and refusing to overwrite frozen release evidence'
                        )
                    return raw_b
                other_versioned = versioned_record.parent / f'release-manifest-v{other_ver}.json'
                if other_versioned.is_file() and not other_versioned.is_symlink():
                    if other_versioned.read_bytes() == raw_b:
                        return None
                cp_path = versioned_record.parent / f'publication-checkpoint-v{other_ver}.json'
                if cp_path.is_file() and not cp_path.is_symlink():
                    try:
                        cp_obj = loads_unique_json(cp_path.read_text(encoding='utf-8'), context=str(cp_path))
                    except Exception:
                        cp_obj = None
                    if (
                        isinstance(cp_obj, dict)
                        and cp_obj.get('version') == other_ver
                        and cp_obj.get('github') == 'complete'
                        and cp_obj.get('sparkle') == 'complete'
                        and cp_obj.get('manifest_sha256') == hashlib.sha256(raw_b).hexdigest()
                    ):
                        if allow_archive_other:
                            _archive_latest_only_manifest_bytes(other_ver, raw_b)
                        return None
                sys.exit(
                    f'Existing latest-only {latest_record} belongs to unpublished release v{other_ver} '
                    f'without matching archived {other_versioned.name} or verified completion checkpoint; '
                    'refusing to overwrite frozen release evidence'
                )

            matched_same_ver_latest_bytes = _check_latest_record_before_publish(allow_archive_other=False)
            if matched_same_ver_latest_bytes is not None and frozen_versioned_bytes is None:
                # B27-14: When recreating a missing versioned manifest from a matching
                # same-version latest-only manifest, adopt the exact validated bytes so any
                # checkpoint bound to that latest manifest's raw SHA-256 stays valid!
                frozen_versioned_bytes = matched_same_ver_latest_bytes
            payload_bytes = (
                frozen_versioned_bytes
                if frozen_versioned_bytes is not None
                else (json.dumps(manifest, indent=2, sort_keys=True) + '\n').encode('utf-8')
            )
            if not versioned_record.is_file():
                # Exclusive creation of new versioned manifest via temp + hard-link (O_EXCL semantics).
                fd_tmp, tmp_name = tempfile.mkstemp(prefix='.release-manifest-', suffix='.tmp', dir=str(versioned_record.parent))
                try:
                    with os.fdopen(fd_tmp, 'wb') as fh_tmp:
                        fh_tmp.write(payload_bytes)
                        fh_tmp.flush()
                        os.fsync(fh_tmp.fileno())
                    try:
                        os.link(tmp_name, versioned_record)
                        frozen_versioned_bytes = payload_bytes
                    except FileExistsError:
                        frozen_versioned_bytes = versioned_record.read_bytes()
                        existing = loads_unique_json(frozen_versioned_bytes.decode('utf-8'), context=str(versioned_record))
                        if existing != manifest:
                            sys.exit(
                                f'Existing {versioned_record} differs from newly built manifest; '
                                'refusing to overwrite frozen release evidence'
                            )
                finally:
                    try:
                        os.unlink(tmp_name)
                    except OSError:
                        pass
                _fsync_dir(versioned_record.parent)
            # B24-13, B27-14, B31-18, B33-04 & B33-05: Re-check latest alias immediately before
            # replacement under lock — validating BOTH same-version equality (including files
            # restored after preflight!) AND atomically archiving any completed latest-only prior
            # version so pending Homebrew handoffs never lose their bound manifest!
            _check_latest_record_before_publish(allow_archive_other=True)
            if frozen_versioned_bytes is None:
                raise RuntimeError('Frozen versioned manifest bytes unavailable before latest publication')
            latest_record.parent.mkdir(parents=True, exist_ok=True)
            lfd, ltmp = tempfile.mkstemp(prefix=f'.{latest_record.name}.', suffix='.tmp', dir=str(latest_record.parent))
            try:
                with os.fdopen(lfd, 'wb') as lfh:
                    lfh.write(frozen_versioned_bytes)
                    lfh.flush()
                    os.fsync(lfh.fileno())
                os.replace(ltmp, latest_record)
            except BaseException:
                try:
                    os.unlink(ltmp)
                except OSError:
                    pass
                raise
            _fsync_dir(latest_record.parent)
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)
        return 0
    if args and args[0] == 'verify':
        target_commit, portfile_commit, feed_base, print_snapshot, expected_manifest_sha, expected_dmg_path, expected_dmg_sha, repair_latest_alias = parse_commit_flags(args[1:])
        if expected_dmg_path is not None or expected_dmg_sha is not None:
            sys.exit('--expected-dmg-path and --expected-dmg-sha256 are only valid with write')
        record = versioned_record if versioned_record.is_file() else latest_record
        if not record.is_file() or record.is_symlink():
            sys.exit(f'Missing {versioned_record} (and {latest_record})')
        # B22-31: Read raw manifest bytes ONCE and reuse exact digest + parsed dict everywhere!
        raw_record_bytes = record.read_bytes()
        record_sha256 = hashlib.sha256(raw_record_bytes).hexdigest()
        if expected_manifest_sha and record_sha256 != expected_manifest_sha:
            sys.exit(
                f'Manifest {record} bytes changed (expected sha256={expected_manifest_sha}, '
                f'got {record_sha256}); refusing publication'
            )
        stored = loads_unique_json(raw_record_bytes.decode('utf-8'), context=str(record))
        if not isinstance(stored, dict):
            sys.exit(f'Manifest {record} root must be a JSON object')
        require_prep = ('prep_notes_sha256' in stored) or ('prep_changelog_sha256' in stored)
        if 'dmg_path' in stored and stored.get('dmg_path') is not None:
            stored_dmg_path = stored.get('dmg_path')
            if not isinstance(stored_dmg_path, str) or not stored_dmg_path.strip():
                sys.exit(f'Manifest {record} has invalid dmg_path: {stored_dmg_path!r}')
        else:
            sha_dict = stored.get('sha256')
            dmg_keys = [k for k in (sha_dict or {}).keys() if isinstance(k, str) and k.endswith('.dmg')] if isinstance(sha_dict, dict) else []
            if len(dmg_keys) != 1:
                sys.exit(f'Manifest {record} omits dmg_path and has ambiguous/missing .dmg keys in sha256: {dmg_keys!r}')
            stored_dmg_path = dmg_keys[0]
        tag_commit = git_text('rev-parse', '--verify', f'refs/tags/v{version}^{{commit}}')
        effective_target_commit = target_commit
        resolved_pf_commit = portfile_commit
        if resolved_pf_commit is not None:
            # B21-10 & B22-15: Apply preparation history AND ancestry checks consistently whether
            # --feed-base is absent OR supplied (explicit --portfile-commit + --feed-base MUST verify
            # feed-base ancestry and agree with _resolve_portfile_commit_for_feed_only!).
            verify_post_tag_history(tag_commit, resolved_pf_commit, prep_only=True)
            if feed_base is not None:
                if subprocess.run(['git', 'merge-base', '--is-ancestor', resolved_pf_commit, feed_base]).returncode != 0:
                    sys.exit(
                        f'Explicit --portfile-commit {resolved_pf_commit[:12]} is not an ancestor of '
                        f'--feed-base {feed_base[:12]}; refusing manifest verification'
                    )
                expected_feed_pf = _resolve_portfile_commit_for_feed_only(tag_commit, feed_base, stored)
                if resolved_pf_commit != expected_feed_pf:
                    sys.exit(
                        f'Explicit --portfile-commit {resolved_pf_commit[:12]} disagrees with resolved '
                        f'feed-base Portfile commit {expected_feed_pf[:12]}; refusing manifest verification'
                    )
            else:
                head_bound = effective_target_commit or git_text('rev-parse', 'HEAD')
                if subprocess.run(['git', 'merge-base', '--is-ancestor', resolved_pf_commit, head_bound]).returncode != 0:
                    sys.exit(
                        f'Explicit --portfile-commit {resolved_pf_commit[:12]} is not an ancestor of '
                        f'target commit {head_bound[:12]}; refusing manifest verification'
                    )
                if effective_target_commit is None:
                    effective_target_commit = head_bound
        elif resolved_pf_commit is None:
            if feed_base is not None:
                # B17-01: In --feed-only recovery after master moved past the prepared release,
                # separate history verification (target_commit) from Portfile blob selection!
                resolved_pf_commit = _resolve_portfile_commit_for_feed_only(tag_commit, feed_base, stored)
            elif isinstance(stored.get('portfile_commit'), str) and re.fullmatch(r'[0-9a-f]{40}', stored['portfile_commit']):
                pf_cand = stored['portfile_commit']
                verify_post_tag_history(tag_commit, pf_cand, prep_only=True)
                head_bound = target_commit or git_text('rev-parse', 'HEAD')
                if subprocess.run(['git', 'merge-base', '--is-ancestor', pf_cand, head_bound]).returncode != 0:
                    sys.exit(
                        f'Prepared Portfile commit {pf_cand[:12]} is not an ancestor of {head_bound[:12]}; '
                        'refusing manifest verification'
                    )
                resolved_pf_commit = pf_cand
                # B18-06: Always compare the outgoing target (HEAD when --target-commit omitted in
                # normal mode) against the prepared Portfile blob before any publication mutation!
                if effective_target_commit is None:
                    effective_target_commit = head_bound
            else:
                # R62 RC-F12: Even for legacy manifests omitting `portfile_commit`, resolve the
                # outgoing target commit (defaulting to HEAD) so default `verify` checks committed
                # Git blobs consistently with `verify --target-commit HEAD` and publication!
                head_bound = target_commit or git_text('rev-parse', '--verify', 'HEAD')
                if effective_target_commit is None:
                    effective_target_commit = head_bound
                resolved_pf_commit = head_bound
        manifest = build_manifest(
            version,
            require_prep=require_prep,
            target_commit=effective_target_commit,
            preferred_dmg_path=stored_dmg_path,
            portfile_commit=resolved_pf_commit,
            check_worktree_portfile=(target_commit is None and portfile_commit is None and feed_base is None),
        )
        # Backward compatibility for pre-B10-04 / pre-B11-29 / pre-B17-01 legacy manifests.
        if 'dmg_path' not in stored:
            manifest.pop('dmg_path', None)
        if 'tag_oid' not in stored:
            manifest.pop('tag_oid', None)
        if 'portfile_commit' not in stored:
            manifest.pop('portfile_commit', None)
        if stored != manifest:
            sys.exit('Prepared release changed: refusing publication')
        if versioned_record.is_file() and latest_record.is_file():
            if latest_record.is_symlink():
                sys.exit(f'Refusing symlinked manifest record {latest_record}')
            latest_raw_bytes = latest_record.read_bytes()
            latest_stored = loads_unique_json(latest_raw_bytes.decode('utf-8'), context=str(latest_record))
            if not isinstance(latest_stored, dict):
                sys.exit(f'Manifest {latest_record} root must be a JSON object')
            if latest_stored.get('version') == version:
                if latest_stored != manifest:
                    sys.exit('Shared release-manifest.json disagrees with versioned manifest')
                if latest_raw_bytes != raw_record_bytes:
                    if repair_latest_alias:
                        # B24-13 & B25-11: Re-read BOTH the frozen versioned manifest AND the shared
                        # latest alias inside `.release-manifest.lock`, requiring the alias to still
                        # match the exact raw bytes originally classified for repair so a newer
                        # release's alias written while waiting for the lock is NEVER overwritten!
                        import errno as _errno_r, fcntl, math as _math_r, time as _time_r
                        lock_path = versioned_record.parent / '.release-manifest.lock'
                        raw_to = os.environ.get('FLUX_RELEASE_LOCK_TIMEOUT', '60').strip()
                        try:
                            to_val = float(raw_to)
                        except ValueError:
                            sys.exit(f'Invalid FLUX_RELEASE_LOCK_TIMEOUT: {raw_to!r}')
                        if not _math_r.isfinite(to_val) or to_val < 0 or to_val > 86400:
                            sys.exit(f'FLUX_RELEASE_LOCK_TIMEOUT must be finite in [0, 86400], got {raw_to!r}')
                        dl = _time_r.monotonic() + to_val
                        lock_fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
                        try:
                            ready_hook = os.environ.get('FLUX_TEST_MANIFEST_REPAIR_READY_FILE', '').strip()
                            if ready_hook:
                                Path(ready_hook).write_text('ready\n', encoding='utf-8')
                            first_probe = True
                            while True:
                                if not first_probe and _time_r.monotonic() >= dl:
                                    sys.exit(f'❌ Timed out after {to_val}s waiting for release manifest lock {lock_path} during alias repair')
                                first_probe = False
                                try:
                                    fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                                    if to_val > 0 and _time_r.monotonic() > dl:
                                        fcntl.flock(lock_fd, fcntl.LOCK_UN)
                                        sys.exit(f'❌ Timed out after {to_val}s waiting for release manifest lock {lock_path} during alias repair')
                                    break
                                except OSError as lock_err:
                                    if lock_err.errno not in (_errno_r.EWOULDBLOCK, _errno_r.EAGAIN):
                                        raise
                                rem = dl - _time_r.monotonic()
                                if rem <= 0:
                                    sys.exit(f'❌ Timed out after {to_val}s waiting for release manifest lock {lock_path} during alias repair')
                                _time_r.sleep(min(0.05, rem))
                            if versioned_record.is_symlink() or not versioned_record.is_file():
                                sys.exit(f'Frozen manifest {versioned_record} disappeared or became invalid during alias repair')
                            locked_versioned_bytes = versioned_record.read_bytes()
                            if locked_versioned_bytes != raw_record_bytes:
                                sys.exit(f'Frozen manifest {versioned_record} changed during alias repair')
                            if latest_record.is_symlink():
                                sys.exit(f'Refusing symlinked manifest record {latest_record} during alias repair')
                            if latest_record.is_file():
                                locked_latest_bytes = latest_record.read_bytes()
                                if locked_latest_bytes != latest_raw_bytes:
                                    try:
                                        locked_latest_obj = json.loads(
                                            locked_latest_bytes.decode('utf-8'),
                                            object_pairs_hook=_reject_duplicate_json_pairs,
                                        )
                                    except Exception:
                                        sys.exit(f'Shared {latest_record} changed to unreadable content during alias repair; leaving untouched')
                                    if isinstance(locked_latest_obj, dict) and locked_latest_obj.get('version') != version:
                                        sys.stderr.write(
                                            f'ℹ️  Shared {latest_record} advanced to v{locked_latest_obj.get("version")} '
                                            f'while waiting for lock; leaving newer release alias untouched.\n'
                                        )
                                    else:
                                        sys.exit(
                                            f'Shared {latest_record} changed concurrently during alias repair for v{version}; '
                                            'refusing to overwrite concurrent update'
                                        )
                                else:
                                    _atomic_write_text(latest_record, locked_versioned_bytes.decode('utf-8'))
                        finally:
                            try:
                                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                            finally:
                                os.close(lock_fd)
                    else:
                        sys.exit(
                            f'Shared {latest_record} raw bytes differ from frozen {versioned_record} '
                            '(different JSON formatting produces conflicting manifest SHA-256 digests). '
                            'Re-run with --repair-latest-alias to copy the exact frozen versioned bytes.'
                        )
        if print_snapshot:
            print(json.dumps({
                'manifest_path': str(record),
                'manifest_sha256': record_sha256,
                'manifest': stored,
            }, sort_keys=True))
        return 0
    sys.exit(
        'Usage: release-manifest.py write|verify [--target-commit OID] [--history-commit OID] '
        '[--portfile-commit OID] [--feed-base OID] [--print-snapshot] [--expected-manifest-sha256 SHA] '
        '| verify-history <tag-commit> [target-commit]'
    )


if __name__ == '__main__':
    raise SystemExit(main())
