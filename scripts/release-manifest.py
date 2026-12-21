#!/usr/bin/env python3
"""Bind publication to the exact prepared tag, branch, notes, and package bytes."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

ALLOWED_POST_TAG_FILES = {'macports/Portfile', 'appcast.xml'}


def git(*args):
    return subprocess.check_output(['git', *args], text=True).strip()


def verify_post_tag_history(tag_commit):
    branch = git('branch', '--show-current')
    if branch != 'master':
        sys.exit(f'Release manifest requires master branch (current: {branch or "detached"})')
    subprocess.run(['git', 'merge-base', '--is-ancestor', tag_commit, 'HEAD'], check=True)
    head_commit = git('rev-parse', 'HEAD')
    if head_commit == tag_commit:
        return
    # Only reviewed release-metadata commits touching macports/Portfile or appcast.xml may follow the tag.
    changed_files = [
        line.strip()
        for line in git('diff', '--name-only', f'{tag_commit}..HEAD').splitlines()
        if line.strip()
    ]
    unexpected = sorted(set(changed_files) - ALLOWED_POST_TAG_FILES)
    if unexpected:
        sys.exit(
            f'HEAD contains non-release changes after tag ({", ".join(unexpected)}); '
            'refusing publication from diverged branch'
        )


version = Path('.version').read_text(encoding='utf-8').strip()
if not re.fullmatch(r'\d+\.\d+\.\d+', version):
    sys.exit(f'Invalid version in .version: {version!r}')
tag = 'v' + version
commit = git('rev-parse', tag + '^{commit}')
verify_post_tag_history(commit)
tag_version = git('show', tag + ':.version')
if tag_version != version:
    sys.exit(f'Tag {tag} .version ({tag_version}) does not match .version ({version})')

paths = [
    'build/artifacts/FluxMarkdown.dmg',
    f'build/artifacts/FluxMarkdown-{version}-macports-source.tar.gz',
    'release_notes_tmp.md',
]
manifest = {
    'version': version,
    'commit': commit,
    'sha256': {path: hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in paths},
}
record = Path('build/artifacts/release-manifest.json')
if sys.argv[1:] == ['write']:
    record.parent.mkdir(parents=True, exist_ok=True)
    record.write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
elif sys.argv[1:] == ['verify']:
    if not record.is_file():
        sys.exit('Missing build/artifacts/release-manifest.json')
    if json.loads(record.read_text(encoding='utf-8')) != manifest:
        sys.exit('Prepared release changed: refusing publication')
else:
    sys.exit('Usage: release-manifest.py write|verify')
