"""Publication failure/retry tests; all external commands are isolated stubs."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'scripts').mkdir()
        (self.root / 'bin').mkdir()
        (self.root / 'build/artifacts').mkdir(parents=True)
        shutil.copy(ROOT / 'scripts/publish-release.sh', self.root / 'scripts/publish-release.sh')
        for file, text in {
            '.version': '1.0.1',
            'release_notes_tmp.md': 'notes',
            'appcast.xml': '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><language>zh-CN</language><item><sparkle:version>1</sparkle:version><sparkle:shortVersionString>1.0.1</sparkle:shortVersionString></item></channel></rss>',
            'build/artifacts/FluxMarkdown.dmg': 'dmg',
            'build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz': 'tar',
        }.items():
            (self.root / file).write_text(text)
        (self.root / 'scripts/release-manifest.py').write_text('pass\n')
        for script in ['verify-release-entitlements.sh', 'generate-appcast.sh', 'update-homebrew-cask.sh']:
            self.write_script('scripts/' + script, 'exit 0')
        self.write_script('bin/git', '''
case "$*" in
  "branch --show-current") echo "${TEST_BRANCH:-master}";;
  "diff --cached --name-only") printf '%s' "${STAGED_FILES:-}";;
  "rev-parse v1.0.1^{commit}") echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";;
  "ls-remote origin refs/tags/v1.0.1^{} refs/tags/v1.0.1") echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/tags/v1.0.1";;
  "diff --quiet -- appcast.xml") [ "${APPCAST_UNSTAGED:-0}" = 1 ] && exit 1 || exit 0;;
  "diff --cached --quiet -- appcast.xml") [ "${APPCAST_STAGED:-0}" = 1 ] && exit 1 || exit 0;;
  "add appcast.xml") echo "$*" >> git.log;;
  "commit --only appcast.xml"*) echo "$*" >> git.log;;
  push*)
    echo "$*" >> git.log
    if [ "${FAIL_PUSH:-0}" = 1 ]; then exit 1; fi;;
  *) echo "Unexpected git command: $*" >&2; exit 99;;
esac
''')
        self.write_script('bin/gh', '''
echo "$*" >> gh.log
case "$*" in
  "release view"*)
    if [ -f release_json ]; then
      cat release_json
      exit 0
    fi
    echo "release not found" >&2
    exit 1;;
  "release create"*)
    printf '{"isDraft":true,"isPrerelease":false,"body":"notes","assets":[{"name":"FluxMarkdown.dmg"},{"name":"FluxMarkdown-1.0.1-macports-source.tar.gz"}]}' > release_json;;
  "release upload"*)
    printf '{"isDraft":true,"isPrerelease":false,"body":"notes","assets":[{"name":"FluxMarkdown.dmg"},{"name":"FluxMarkdown-1.0.1-macports-source.tar.gz"}]}' > release_json;;
  "release download"*)
    while [ "$#" -gt 0 ]; do
      case "$1" in --dir) dest=$2; shift;; --pattern) asset=$2; shift;; esac
      shift
    done
    cp "build/artifacts/$asset" "$dest/$asset";;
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

    def test_preflight_failure_does_not_publish(self):
        self.write_script('scripts/generate-appcast.sh', 'exit 1')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / 'release_json').exists())

    def test_non_master_branch_refuses_publication(self):
        result = self.run_publish({'TEST_BRANCH': 'feature/unrelated'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('non-master', result.stderr)
        self.assertFalse((self.root / 'gh.log').exists())

    def test_unrelated_staged_file_refuses_publication(self):
        result = self.run_publish({'STAGED_FILES': 'README.md\n'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('unrelated staged files', result.stderr)

    def test_staged_only_appcast_is_committed_and_pushed(self):
        result = self.run_publish({'APPCAST_STAGED': '1', 'STAGED_FILES': 'appcast.xml\n'})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        git_log = (self.root / 'git.log').read_text()
        self.assertIn('commit --only appcast.xml', git_log)
        self.assertIn('push origin HEAD:master', git_log)

    def test_retry_checks_existing_assets_without_creating_release(self):
        (self.root / 'release_json').write_text(json.dumps({
            'isDraft': False,
            'isPrerelease': False,
            'body': 'notes',
            'assets': [
                {'name': 'FluxMarkdown.dmg'},
                {'name': 'FluxMarkdown-1.0.1-macports-source.tar.gz'},
            ],
        }))
        result = self.run_publish()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('release create', (self.root / 'gh.log').read_text())
        self.assertTrue((self.root / 'release_notes_tmp.md').exists())

    def test_partial_draft_uploads_missing_asset_and_verifies_both(self):
        (self.root / 'release_json').write_text(json.dumps({
            'isDraft': True,
            'isPrerelease': False,
            'body': 'notes',
            'assets': [{'name': 'FluxMarkdown.dmg'}],
        }))
        result = self.run_publish()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        gh_log = (self.root / 'gh.log').read_text()
        self.assertIn('release upload v1.0.1 build/artifacts/FluxMarkdown-1.0.1-macports-source.tar.gz', gh_log)
        self.assertIn('release edit v1.0.1 --draft=false', gh_log)

    def test_conflicting_draft_body_is_rejected(self):
        (self.root / 'release_json').write_text(json.dumps({
            'isDraft': True,
            'isPrerelease': False,
            'body': 'different old notes',
            'assets': [{'name': 'FluxMarkdown.dmg'}],
        }))
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('differs from release_notes_tmp.md', result.stderr)

    def test_feed_push_failure_is_not_success(self):
        result = self.run_publish({'FAIL_PUSH': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('sparkle', result.stderr.lower())

    def test_homebrew_failure_is_not_success(self):
        self.write_script('scripts/update-homebrew-cask.sh', 'exit 2')
        result = self.run_publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('homebrew', result.stderr.lower())

    def test_existing_target_tag_is_rejected_before_version_changes(self):
        shutil.copy(ROOT / 'scripts/release.sh', self.root / 'scripts/release.sh')
        # Strict git stub: fails on any unexpected command and matches exact computed target v1.1.2 (minor bump from 1.0.1 with commit count 2).
        self.write_script('bin/git', '\n'.join([
            'case "$*" in',
            '"branch --show-current") echo master;;',
            '"status --porcelain --untracked-files=no") ;;',
            '"rev-parse --is-shallow-repository") echo false;;',
            '"rev-list --count HEAD") echo 2;;',
            '"rev-parse --verify refs/tags/v1.1.2") exit 0;;',
            '*) echo "Unexpected git call: $*" >&2; exit 99;;',
            'esac',
        ]))
        result = subprocess.run(['bash', 'scripts/release.sh'], cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.root / '.version').read_text(), '1.0.1')
        self.assertIn('--resume', result.stderr)

    def test_shallow_clone_is_rejected_before_version_changes(self):
        shutil.copy(ROOT / 'scripts/release.sh', self.root / 'scripts/release.sh')
        self.write_script('bin/git', '\n'.join([
            'case "$*" in',
            '"branch --show-current") echo master;;',
            '"status --porcelain --untracked-files=no") ;;',
            '"rev-parse --is-shallow-repository") echo true;;',
            '*) echo "Unexpected git call: $*" >&2; exit 99;;',
            'esac',
        ]))
        result = subprocess.run(['bash', 'scripts/release.sh'], cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Shallow clone', result.stderr)
        self.assertEqual((self.root / '.version').read_text(), '1.0.1')


if __name__ == '__main__':
    unittest.main()
