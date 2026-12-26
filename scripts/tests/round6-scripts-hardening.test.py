#!/usr/bin/env python3
"""Regression tests for Round 6 Codex audit build, release, installer, workflow, and diagnostic fixes."""
from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class Round6ScriptsHardeningTests(unittest.TestCase):
    def test_p2_05_p2_06_release_sh_changelog_extraction_and_category_filter(self):
        # Exercise the shared CommonMark AST extractor used by scripts/release.sh and generate-appcast.sh (P2-05, P2-06, B7-11, B8-07, B8-22)!
        extractor_script = str(ROOT / 'scripts/render-release-notes.cjs')

        with tempfile.TemporaryDirectory(prefix='flux-r6-cl-') as d:
            tmp = Path(d)
            out_cl = tmp / 'out.md'

            # 1. Empty ## [Unreleased] immediately followed by ## [1.0.1] MUST fail (never borrow old release!)
            cl1 = tmp / 'empty-adj.md'
            cl1.write_text('## [Unreleased]\n## [1.0.1] - 2026-01-01\n- old only\n', encoding='utf-8')
            r1 = subprocess.run(['node', extractor_script, '--extract-unreleased', str(cl1), '1.0.2', '2026-12-22', str(out_cl)], cwd=ROOT, capture_output=True, text=True)
            self.assertNotEqual(r1.returncode, 0, 'Empty Unreleased adjacent to prior heading must fail')

            # 2. Duplicate version with date (`## [1.0.2] - 2026-01-01`) MUST be rejected!
            cl2 = tmp / 'dup-ver.md'
            cl2.write_text('## [Unreleased]\n- **Feature**: new\n\n## [1.0.2] - 2026-01-01\n- existing\n', encoding='utf-8')
            r2 = subprocess.run(['node', extractor_script, '--extract-unreleased', str(cl2), '1.0.2', '2026-12-22', str(out_cl)], cwd=ROOT, capture_output=True, text=True)
            self.assertNotEqual(r2.returncode, 0, 'Duplicate version section with date must be rejected')

            # 3. `**ASCII**: Backtick fix` MUST be kept (not filtered by substring `CI`!), while
            # `**内部**：...` (full-width colon) and `**Test**: ...` MUST be filtered!
            cl3 = tmp / 'cats.md'
            cl3.write_text(
                '## [Unreleased]\n'
                '- **ASCII**: Backtick fix\n'
                '- **内部**：构建变化\n'
                '- **Test**: internal harness tweak\n',
                encoding='utf-8',
            )
            r3 = subprocess.run(['node', extractor_script, '--extract-unreleased', str(cl3), '1.0.3', '2026-12-22', str(out_cl)], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertIn('ASCII', r3.stdout)
            self.assertNotIn('内部', r3.stdout)
            self.assertNotIn('Test', r3.stdout)

            # 4. Only internal items (full-width + ASCII) -> MUST fail as no user-facing entries!
            cl4 = tmp / 'only-internal.md'
            cl4.write_text('## [Unreleased]\n- **内部**：构建变化\n- **Test**: internal\n', encoding='utf-8')
            r4 = subprocess.run(['node', extractor_script, '--extract-unreleased', str(cl4), '1.0.4', '2026-12-22', str(out_cl)], cwd=ROOT, capture_output=True, text=True)
            self.assertNotEqual(r4.returncode, 0, 'Only internal items must fail release note extraction')

    def test_p2_10_label_merged_pr_strips_list_fences_multiline_code_and_code_html_comments(self):
        yml = (ROOT / '.github/workflows/label-merged-pr.yml').read_text(encoding='utf-8')
        m = re.search(r"const BLOCK_HTML_TAGS = .*?const issueNumbers = \[\.\.\.issueSet\];", yml, re.S)
        self.assertIsNotNone(m)
        harness = (
            "const prBody = process.argv[1].replace(/\\r\\n?/g, '\\n');\n"
            + m.group(0)
            + "\nconsole.log(JSON.stringify(issueNumbers));\n"
        )
        cases = [
            ('- ~~~text\n  Fixes #43\n  ~~~\n\nFixes #44', [44]),
            ('`line1\nFixes #41\nline3`\n\nFixes #42', [42]),
            ('Use `<!--` syntax.\n\nFixes #45', [45]),
            ('Does not fix #99, closes #46', [46]),
        ]
        for body, expected in cases:
            res = subprocess.run(['node', '-e', harness, '--', body], capture_output=True, text=True, check=True)
            self.assertEqual(json.loads(res.stdout), expected, f'Failed for body: {body!r}')

    def test_p2_11_check_links_handles_lists_fences_refdefs_and_html_comments_per_commonmark(self):
        with tempfile.TemporaryDirectory(prefix='flux-r6-links-') as d:
            tmp = Path(d)
            # 1. Orphan backtick in list item 1 must NOT swallow broken link in list item 2!
            f1 = tmp / 'list-backtick.md'
            f1.write_text('- item with ` orphan\n- item with [broken](MISSING.md) and `\n', encoding='utf-8')
            r1 = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(f1)], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 1, 'Broken link in list item 2 must be detected')
            self.assertIn('MISSING.md', r1.stderr)

            # 2. Reference definition inside a list item MUST be checked!
            f2 = tmp / 'list-refdef.md'
            f2.write_text('[a][ref]\n\n- [ref]: MISSING.md\n', encoding='utf-8')
            r2 = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(f2)], capture_output=True, text=True)
            self.assertEqual(r2.returncode, 1, 'Broken ref-def inside list item must be detected')

            # 3. Fenced code block inside list item AND HTML comment links must NOT false-positive!
            f3 = tmp / 'safe-examples.md'
            f3.write_text(
                '- ~~~text\n'
                '  [ignored](MISSING.md)\n'
                '  ~~~\n\n'
                '<!-- [also-ignored](MISSING.md) -->\n',
                encoding='utf-8',
            )
            r3 = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(f3)], capture_output=True, text=True)
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)

    def test_p2_12_verify_truncation_rejects_unrelated_window_log_and_accepts_structured_event(self):
        with tempfile.TemporaryDirectory(prefix='flux-r6-trunc-') as d:
            tmp = Path(d)
            big = tmp / 'big.md'
            big_size = 2 * 1024 * 1024 + 64
            big.write_bytes(b'x' * big_size)
            ql_invoked = tmp / 'ql-invoked'
            log_invoked = tmp / 'log-invoked'
            fake_ql = tmp / 'ql'
            fake_ql.write_text(f'#!/bin/bash\ntouch "{ql_invoked}"\nexit 0\n', encoding='utf-8')
            fake_ql.chmod(0o755)

            # B10-25: Use over-2-MiB fixture so unrelated window log actually exercises both shims
            # and fails at the downstream log parser stage (NOT the 2 MiB size guard).
            fake_log_bad = tmp / 'log-bad'
            fake_log_bad.write_text(
                f'#!/bin/bash\ntouch "{log_invoked}"\nsleep 2.5\necho "[windowDidChangeScreen] Window changed screen"\nexit 0\n',
                encoding='utf-8',
            )
            fake_log_bad.chmod(0o755)
            r_bad = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big)],
                env=dict(os.environ, FLUX_LOG_BIN=str(fake_log_bad), FLUX_QLMANAGE_BIN=str(fake_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_bad.returncode, 0, 'Unrelated window log must NOT pass truncation verification')
            self.assertTrue(log_invoked.exists() and ql_invoked.exists(), 'Both log and qlmanage shims must run on over-limit fixture')
            self.assertIn('Truncation unconfirmed', r_bad.stderr)

            # Exact structured token-correlated MarkdownPreview FluxQuickLookTruncation event with real 2 MiB limit MUST pass (B7-25)!
            fake_log_ok = tmp / 'log-ok'
            fake_log_ok.write_text(
                f'#!/bin/bash\n'
                f'TOKEN=$(printf "%s" "$*" | sed -nE \'s/.*CONTAINS "([0-9A-Fa-f-]+)".*/\\1/p\')\n'
                f'TS=$(date "+%Y-%m-%d %H:%M:%S.000")\n'
                f'sleep 2.5\n'
                f'echo "$TS Df MarkdownPreview[1234:567] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=$TOKEN attempt=11111111-1111-4111-8111-111111111111 truncated=true readLimit=2097152 fileSize={big_size}"\n'
                f'exit 0\n',
                encoding='utf-8',
            )
            fake_log_ok.chmod(0o755)
            r_ok = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(big)],
                env=dict(os.environ, FLUX_LOG_BIN=str(fake_log_ok), FLUX_QLMANAGE_BIN=str(fake_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

    def test_p2_13_monitor_memory_fails_on_pid_reuse_with_changed_lstart(self):
        with tempfile.TemporaryDirectory(prefix='flux-r6-pidreuse-') as d:
            tmp = Path(d)
            mock_bin = tmp / 'bin'
            mock_bin.mkdir()
            out_dir = tmp / 'out'
            ps_mock = mock_bin / 'ps'
            ps_mock.write_text(
                f'#!/bin/bash\n'
                f'if [ -f "{out_dir}/process-identity.json" ]; then\n'
                f'  echo "777777 999999 S Tue Dec 22 10:05:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n'
                f'else\n'
                f'  echo "777777 345 S Tue Dec 22 10:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n'
                f'fi\n',
                encoding='utf-8',
            )
            ps_mock.chmod(0o755)
            probe = tmp / 'probe'
            probe.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 777777" >&2\nsleep 3.0\nexit 0\n', encoding='utf-8')
            probe.chmod(0o755)
            res = subprocess.run(
                [sys.executable, '-O', str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe), str(out_dir)],
                env=dict(os.environ, PATH=f'{mock_bin}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(res.returncode, 0, 'Reused PID with different lstart must fail monitor-memory.py')
            samples = json.loads((out_dir / 'samples.json').read_text(encoding='utf-8'))
            self.assertTrue(samples['pidReused'])
            self.assertFalse(samples['identityVerified'])

    def test_p3_01_feishu_upstream_watch_rejects_invalid_date_and_normalizes_utc_instant(self):
        script = """
        const watch = require('./scripts/feishu-upstream-watch.cjs');
        const issue = { title: 't', state: 'open', state_reason: null, labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' };
        const meta = JSON.stringify(['t', 'open', null, []]);
        const comments = [{ id: 5, updated_at: '2026-12-22T00:00:00Z', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-5', body: 'hi', user: { login: 'u' } }];
        const state1 = { version: 1, metadata: meta, comments: {}, pending: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-5' };
        const res1 = watch.prepareNextDelivery(state1, issue, comments, () => {}, {
          resolvePending: 'delivered',
          expectedPendingGeneration: '0',
          expectedPendingId: watch.computePendingTransitionId(state1.pending),
          legacyCursor: 'comment:5:2026-12-22T08:00:00+08:00:' + watch.commentContentDigest(comments[0])
        });
        if (res1.status !== 'pending-resolved' || res1.persisted !== true) throw new Error('Expected pending-resolved (persisted=true) for equivalent +08:00 instant, got ' + JSON.stringify(res1));

        const state2 = { version: 1, metadata: meta, comments: {}, pending: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-5' };
        let threwBadDate = false;
        try {
          watch.prepareNextDelivery(state2, issue, comments, () => {}, {
            resolvePending: 'delivered',
            expectedPendingGeneration: '0',
            expectedPendingId: watch.computePendingTransitionId(state2.pending),
            legacyCursor: 'comment:5:2026-02-30T12:00:00Z'
          });
        } catch (e) { threwBadDate = true; }
        if (!threwBadDate) throw new Error('2026-02-30 must be rejected');
        console.log('OK');
        """
        res = subprocess.run(['node', '-e', script], cwd=ROOT, capture_output=True, text=True, check=True)
        self.assertEqual(res.stdout.strip(), 'OK')

    def test_p3_03_diagnose_quicklook_session_flags_truncated_stage_marker_as_invalid(self):
        with tempfile.TemporaryDirectory(prefix='flux-r6-qls-') as d:
            tmp = Path(d)
            t_self = '11111111-1111-4111-8111-111111111111'
            t_find = '22222222-2222-4222-8222-222222222222'
            attempt = '33333333-3333-4333-8333-333333333333'
            exe = '/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview'
            cfg = tmp / 'cfg.json'
            cfg.write_text(json.dumps({
                'selfToken': t_self, 'finderToken': t_find,
                'expectedExecutable': exe, 'version': '1.0.0', 'build': '1',
                'observed': 'blank', 'stream': 'completed', 'selfTest': 'rendered',
            }), encoding='utf-8')
            logs = tmp / 'logs.json'
            logs.write_text(json.dumps([
                {
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe,
                    'processID': 100,
                    'eventMessage': f'FluxQuickLookStage schema=2 token={t_find} version=1.0.0 build=1 attempt={attempt} context=quicklook stage=rendered error=none code=0',
                },
                {
                    'subsystem': 'com.markdownquicklook.app',
                    'processImagePath': exe,
                    'processID': 100,
                    'eventMessage': f'FluxQuickLookStage schema=2 token={t_find} version=1.0.0 build=1 attempt={attempt} context=quicklook stage=rendererFailed error=other code=',
                },
            ]), encoding='utf-8')
            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/diagnose-quicklook-session.sh'), '--summarize', str(logs), str(cfg)],
                capture_output=True, text=True, check=True,
            )
            summary = json.loads(res.stdout)
            self.assertEqual(summary['capture']['invalidRecords'], 1)
            self.assertEqual(summary['visibleOutcomeCorrelation'], 'uncorrelated-incomplete-capture')
            self.assertFalse(summary['visibleOutcomeMismatch'])

    def test_p2_01_p2_02_vendor_installer_exclusive_placement_and_concurrent_ql_edit_preservation(self):
        # Verify JXA RENAME_EXCL refuses overwriting a concurrently recreated FluxMarkdown.app (P2-01)
        # AND zero-write repair failure preserves concurrent external Quick Look edits (P2-02)!
        with tempfile.TemporaryDirectory(prefix='flux-r6-inst-') as d:
            tmp = Path(d)
            apps = tmp / 'Applications'
            apps.mkdir()
            prefs = tmp / 'ql-prefs.plist'
            prefs.write_bytes(plistlib.dumps({
                'displayOrder': ['com.other.QuickLook'],
                'userHasOrdered': False,
            }))
            defaults_shim = tmp / 'defaults'
            defaults_shim.write_text(f'''#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(prefs)!r})
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "domains":
    print("com.apple.preferences.extensions.QuickLook"); sys.exit(0)
if cmd == "export":
    out = sys.argv[3]
    data = store.read_bytes()
    if out == "-": sys.stdout.buffer.write(data)
    else: pathlib.Path(out).write_bytes(data)
elif cmd == "write":
    key, kind = sys.argv[3], sys.argv[4]
    d = plistlib.loads(store.read_bytes())
    d[key] = sys.argv[5:] if kind == "-array" else (sys.argv[5].lower() in ("true","1","yes"))
    store.write_bytes(plistlib.dumps(d))
elif cmd == "delete":
    d = plistlib.loads(store.read_bytes()); d.pop(sys.argv[3], None)
    store.write_bytes(plistlib.dumps(d))
''', encoding='utf-8')
            defaults_shim.chmod(0o755)
            noop = tmp / 'noop'
            noop.write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            noop.chmod(0o755)

            # Build fake source app whose --repair-quicklook simulates an external user changing QL prefs
            # to [com.concurrent.QuickLook] / True while repair itself fails without writing preferences!
            src = tmp / 'src/FluxMarkdown.app'
            (src / 'Contents/MacOS').mkdir(parents=True)
            (src / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleExecutable': 'FluxMarkdown',
                'CFBundlePackageType': 'APPL',
                'CFBundleVersion': '1',
                'CFBundleShortVersionString': '1.0.1',
            }))
            exe = src / 'Contents/MacOS/FluxMarkdown'
            exe.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "--default-md-state" ]; then echo \'{"net.daringfireball.markdown":"com.example.Ed"}\'; exit 0; fi\n'
                'if [ "$1" = "--repair-quicklook" ]; then\n'
                '  "$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook displayOrder -array com.concurrent.QuickLook\n'
                '  "$FLUX_DEFAULTS_BIN" write com.apple.preferences.extensions.QuickLook userHasOrdered -bool true\n'
                '  exit 42\n'
                'fi\n'
                'exit 2\n',
                encoding='utf-8',
            )
            exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(src)], check=True, capture_output=True)

            # B27-37: Strip inherited FLUX_QL_USER_* variables so caller commit state/markers stay untouched!
            env = {k: v for k, v in os.environ.items() if not k.startswith('FLUX_QL_USER_')}
            env.update({
                'FLUX_QL_USER_LOCK_FILE': str(apps.parent / 'ql-user.flock'),
                'FLUX_QL_USER_COMMIT_STATE_FILE': str(apps.parent / 'ql-user-commit.state'),
                'FLUX_QL_USER_UNRESOLVED_FILE': str(apps.parent / 'ql-user-unresolved.marker'),
                'FLUX_DEFAULTS_BIN': str(defaults_shim),
                'FLUX_LSREGISTER_BIN': str(noop),
                'FLUX_PLUGINKIT_BIN': str(noop),
            })
            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(apps)],
                env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(res.returncode, 42)
            final_prefs = plistlib.loads(prefs.read_bytes())
            self.assertEqual(final_prefs['displayOrder'], ['com.concurrent.QuickLook'], 'Concurrent user edit must survive zero-write repair failure (P2-02)')
            self.assertIs(final_prefs['userHasOrdered'], True)


if __name__ == '__main__':
    unittest.main()
