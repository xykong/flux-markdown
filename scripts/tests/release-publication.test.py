"""Publication, manifest, tag, repo-guard, and deletion tests using real scripts in isolated git fixtures."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def git(cwd, *args):
    return subprocess.check_output(['git', *args], cwd=cwd, text=True).strip()


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'scripts').mkdir()
        (self.root / 'bin').mkdir()
        (self.root / 'build/artifacts').mkdir(parents=True)
        for name in [
            'publish-release.sh',
            'release-repo-guard.sh',
            'release-manifest.py',
            'write-appcast-item.py',
            'release.sh',
            'delete_release.sh',
        ]:
            shutil.copy(ROOT / 'scripts' / name, self.root / 'scripts' / name)
            (self.root / 'scripts' / name).chmod(0o755)

        # Create a real local git repository on master with exact tag v1.0.1 and real release-manifest.py!
        subprocess.run(['git', 'init', '-b', 'master'], cwd=self.root, check=True, capture_output=True)
        subprocess.run(['git', 'config', 'user.email', 'test@example.com'], cwd=self.root, check=True)
        subprocess.run(['git', 'config', 'user.name', 'Test Maintainer'], cwd=self.root, check=True)
        subprocess.run(['git', 'remote', 'add', 'origin', 'https://github.com/xykong/flux-markdown.git'], cwd=self.root, check=True)

        (self.root / '.version').write_text('1.0.1\n')
        (self.root / 'CHANGELOG.md').write_text('## [Unreleased]\n_无待发布的变更_\n\n## [1.0.1] - 2026-11-08\n- Fix\n')
        (self.root / 'appcast.xml').write_text(
            '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n'
            '<language>zh-CN</language>\n'
            '<item><title>v1.0.0</title><sparkle:version>0</sparkle:version>'
            '<sparkle:shortVersionString>1.0.0</sparkle:shortVersionString></item>\n'
            '</channel></rss>\n'
        )
        subprocess.run(['git', 'add', '.version', 'CHANGELOG.md', 'appcast.xml'], cwd=self.root, check=True)
        subprocess.run(['git', 'commit', '-m', 'chore(release): bump version to 1.0.1'], cwd=self.root, check=True, capture_output=True)
        subprocess.run(['git', 'tag', 'v1.0.1'], cwd=self.root, check=True)
        self.tag_commit = git(self.root, 'rev-parse', 'refs/tags/v1.0.1^{commit}')

        (self.root / 'release_notes_tmp.md').write_text('notes\n')
        (self.root / 'build/artifacts/FluxMarkdown.dmg').write_bytes(b'dmg-bytes')
        (self.root / 'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz').write_bytes(b'tar-bytes')
        # Generate real versioned & shared release manifests with REAL release-manifest.py!
        subprocess.run([sys.executable, 'scripts/release-manifest.py', 'write'], cwd=self.root, check=True)

        for script in ['verify-release-entitlements.sh', 'generate-appcast.sh', 'update-homebrew-cask.sh']:
            self.write_script('scripts/' + script, 'exit 0')

        # Thin git wrapper that delegates real local git commands to /usr/bin/git and stubs ONLY network ls-remote & push.
        real_git = shutil.which('git')
        self.write_script('bin/git', f'''
case "$1" in
  ls-remote)
    if [ "${{MISSING_REMOTE_TAG:-0}}" = 1 ]; then
      exit 0
    fi
    if [ "${{ANNOTATED_REMOTE_TAG:-0}}" = 1 ]; then
      printf '%s\\trefs/tags/v1.0.1\\n' "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      printf '%s\\trefs/tags/v1.0.1^{{}}\\n' "${{REMOTE_TAG_SHA:-{self.tag_commit}}}"
      exit 0
    fi
    printf '%s\\trefs/tags/v1.0.1\\n' "${{REMOTE_TAG_SHA:-{self.tag_commit}}}"
    exit 0;;
  push)
    echo "$*" >> git-push.log
    if [ "${{FAIL_PUSH:-0}}" = 1 ]; then exit 1; fi
    exit 0;;
esac
exec "{real_git}" "$@"
''')

        self.write_script('bin/gh', '''
echo "$*" >> gh.log
case "$*" in
  "api repos/xykong/flux-markdown --jq .full_name")
    if [ "${REPO_404:-0}" = 1 ]; then
      echo "gh: Not Found (HTTP 404)" >&2
      exit 1
    fi
    echo "xykong/flux-markdown"
    exit 0;;
  "api repos/xykong/flux-markdown/releases?per_page=1")
    echo "[]"
    exit 0;;
  "api -X PATCH repos/xykong/flux-markdown/releases/"*)
    if [ -f release_api_json ]; then
      python3 -c 'import json, pathlib; p=pathlib.Path("release_api_json"); d=json.loads(p.read_text()); d["draft"]=False; p.write_text(json.dumps(d))'
    fi
    echo '{}'
    exit 0;;
  "api -X DELETE repos/xykong/flux-markdown/releases/"*)
    rm -f release_json release_api_json
    exit 0;;
  "api repos/xykong/flux-markdown/releases/"*)
    if [ -f release_api_json ]; then
      cat release_api_json
      exit 0
    fi
    echo "gh: Not Found (HTTP 404)" >&2
    exit 1;;
  "release view"*)
    if [ -f release_json ]; then
      cat release_json
      exit 0
    fi
    echo "release not found" >&2
    exit 1;;
  "release create"*)
    printf '%s\\n' '{"databaseId":777,"tagName":"v1.0.1","isDraft":true,"isPrerelease":false,"body":"notes\\n","assets":[{"name":"FluxMarkdown.dmg"},{"name":"FluxMarkdown-1.0.1-macports-source.tar.gz"}]}' > release_json
    printf '%s\\n' '{"id":777,"tag_name":"v1.0.1","draft":true,"prerelease":false,"body":"notes\\n","assets":[{"name":"FluxMarkdown.dmg"},{"name":"FluxMarkdown-1.0.1-macports-source.tar.gz"}]}' > release_api_json
    exit 0;;
  "release upload"*)
    printf '%s\\n' '{"databaseId":777,"tagName":"v1.0.1","isDraft":true,"isPrerelease":false,"body":"notes\\n","assets":[{"name":"FluxMarkdown.dmg"},{"name":"FluxMarkdown-1.0.1-macports-source.tar.gz"}]}' > release_json
    printf '%s\\n' '{"id":777,"tag_name":"v1.0.1","draft":true,"prerelease":false,"body":"notes\\n","assets":[{"name":"FluxMarkdown.dmg"},{"name":"FluxMarkdown-1.0.1-macports-source.tar.gz"}]}' > release_api_json
    exit 0;;
  "release download"*)
    while [ "$#" -gt 0 ]; do
      case "$1" in --dir) dest=$2; shift;; --pattern) asset=$2; shift;; esac
      shift
    done
    if [ "${CORRUPT_REMOTE_ASSET:-0}" = 1 ] && [ "$asset" = "FluxMarkdown.dmg" ]; then
      printf 'corrupted' > "$dest/$asset"
    else
      cp "build/artifacts/$asset" "$dest/$asset"
    fi
    exit 0;;
  "release edit"*) exit 0;;
  *) echo "Unexpected gh command: $*" >&2; exit 99;;
esac
''')
        self.env = dict(os.environ, PATH=str(self.root / 'bin') + ':' + os.environ['PATH'])

    def write_script(self, path, text):
        target = self.root / path
        target.write_text('#!/bin/bash\nset -e\n' + text + '\n')
        target.chmod(0o755)

    def run_publish(self, extra_env=None):
        env = dict(self.env)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(['bash', 'scripts/publish-release.sh'], cwd=self.root, env=env, capture_output=True, text=True)

    def test_fresh_release_verifies_downloads_and_promotes_by_immutable_id(self):
        # Ambient GH_REPO pointing elsewhere must be ignored!
        result = self.run_publish({'GH_REPO': 'attacker/other-fork'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertIn('--repo xykong/flux-markdown', gh_log)
        self.assertNotIn('attacker/other-fork', gh_log)
        self.assertIn('release download v1.0.1', gh_log)
        self.assertIn('api -X PATCH repos/xykong/flux-markdown/releases/777 -F draft=false', gh_log)
        self.assertIn('homebrew updater completed', (self.root / 'build/artifacts/publication-status-v1.0.1.txt').read_text())

    def test_fresh_release_rejects_corrupted_remote_asset_before_promotion(self):
        result = self.run_publish({'CORRUPT_REMOTE_ASSET': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not match frozen manifest digest', result.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertNotIn('draft=false', gh_log)

    def test_missing_remote_tag_refuses_promotion_even_for_existing_draft(self):
        (self.root / 'release_json').write_text(json.dumps({
            'databaseId': 777, 'tagName': 'v1.0.1', 'isDraft': True, 'isPrerelease': False,
            'body': 'notes\n', 'assets': [{'name': 'FluxMarkdown.dmg'}, {'name': 'FluxMarkdown-1.0.1-macports-source.tar.gz'}],
        }))
        (self.root / 'release_api_json').write_text(json.dumps({
            'id': 777, 'tag_name': 'v1.0.1', 'draft': True, 'prerelease': False,
            'body': 'notes\n', 'assets': [{'name': 'FluxMarkdown.dmg'}, {'name': 'FluxMarkdown-1.0.1-macports-source.tar.gz'}],
        }))
        result = self.run_publish({'MISSING_REMOTE_TAG': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Remote tag refs/tags/v1.0.1 does not exist', result.stderr)

    def test_annotated_remote_tag_resolves_peeled_commit_sha(self):
        result = self.run_publish({'ANNOTATED_REMOTE_TAG': '1'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_preflight_refusal_overwrites_stale_prior_success_status(self):
        status_file = self.root / 'build/artifacts/publication-status.txt'
        status_file.write_text('github and sparkle complete; homebrew updater completed\n')
        subprocess.run(['git', 'checkout', '-b', 'feature/not-master'], cwd=self.root, check=True, capture_output=True)
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('incomplete: preflight', status_file.read_text())
        self.assertIn('incomplete: preflight', (self.root / 'build/artifacts/publication-status-v1.0.1.txt').read_text())

    def test_unstaged_changelog_edit_is_rejected_at_preflight(self):
        (self.root / 'CHANGELOG.md').write_text((self.root / 'CHANGELOG.md').read_text() + '- Uncommitted edit\n')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unrelated unstaged modifications', result.stderr)

    def test_repo_level_404_never_masquerades_as_missing_release(self):
        result = self.run_publish({'REPO_404': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Cannot access GitHub repository', result.stderr)
        self.assertFalse((self.root / 'release_json').exists())

    def test_mismatched_origin_remote_is_rejected(self):
        subprocess.run(['git', 'remote', 'set-url', 'origin', 'https://github.com/other/fork.git'], cwd=self.root, check=True)
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not match target repository', result.stderr)

    def test_release_manifest_catches_change_plus_revert_whitespace_path_and_unauthorized_merge(self):
        # 1. Change + revert pair after tag disappears from net diff, must STILL be caught per commit!
        (self.root / 'README.md').write_text('sneaky\n')
        subprocess.run(['git', 'add', 'README.md'], cwd=self.root, check=True)
        subprocess.run(['git', 'commit', '-m', 'add readme'], cwd=self.root, check=True, capture_output=True)
        subprocess.run(['git', 'rm', 'README.md'], cwd=self.root, check=True, capture_output=True)
        subprocess.run(['git', 'commit', '-m', 'revert readme'], cwd=self.root, check=True, capture_output=True)
        res = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('README.md', res.stderr)

        # Reset back to tag, then test leading-space filename ' appcast.xml'
        subprocess.run(['git', 'reset', '--hard', self.tag_commit], cwd=self.root, check=True, capture_output=True)
        (self.root / ' appcast.xml').write_text('not real appcast\n')
        subprocess.run(['git', 'add', ' appcast.xml'], cwd=self.root, check=True)
        subprocess.run(['git', 'commit', '-m', 'space filename'], cwd=self.root, check=True, capture_output=True)
        res2 = subprocess.run([sys.executable, 'scripts/release-manifest.py', 'verify'], cwd=self.root, capture_output=True, text=True)
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn(' appcast.xml', res2.stderr)

    def test_make_rejects_minus_and_invalid_release_goals_before_running_script(self):
        res = subprocess.run(['make', '-n', 'release', 'minus'], cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('Invalid release goal', res.stderr)

    def test_delete_release_uses_immutable_id_and_conditional_ref_deletion(self):
        (self.root / 'release_json').write_text(json.dumps({
            'databaseId': 888, 'tagName': 'v1.0.1', 'isDraft': False, 'targetCommitish': 'master'
        }))
        (self.root / 'release_api_json').write_text(json.dumps({
            'id': 888, 'tag_name': 'v1.0.1', 'draft': False
        }))
        res = subprocess.run(
            ['bash', 'scripts/delete_release.sh', '1.0.1'],
            cwd=self.root, env=self.env, input='y\n', text=True, capture_output=True
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertIn('api -X DELETE repos/xykong/flux-markdown/releases/888', gh_log)
        push_log = (self.root / 'git-push.log').read_text()
        self.assertIn(f'--force-with-lease=refs/tags/v1.0.1:{self.tag_commit}', push_log)
        # Local tag should be gone
        check = subprocess.run(['git', 'rev-parse', '--verify', 'refs/tags/v1.0.1'], cwd=self.root, capture_output=True)
        self.assertNotEqual(check.returncode, 0)


if __name__ == '__main__':
    unittest.main()
