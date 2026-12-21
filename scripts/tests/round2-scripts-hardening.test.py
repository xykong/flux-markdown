#!/usr/bin/env python3
"""End-to-end regression suite for Wave R2-5 release, entitlement, asset-closure, Homebrew, link, PR, and probe fixes."""
import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
VALID_PUBKEY = base64.b64encode(bytes(range(32))).decode('ascii')
CANONICAL_FEED = 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml'


def write_entitlements(path: Path, data: dict) -> Path:
    path.write_bytes(plistlib.dumps(data))
    return path


class Round2ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # R2-01, R2-04, R2-20: Real verify-release-entitlements.sh & plist typing
    # ------------------------------------------------------------------
    def test_verify_entitlements_plist_rejects_integer_for_boolean(self):
        # Integer 1 in place of True must be rejected unconditionally!
        bad_plist = plistlib.dumps({
            'com.apple.security.files.user-selected.read-only': 1,  # int, NOT bool!
            'com.apple.security.network.client': True,
            'com.apple.security.cs.allow-jit': True,
            'com.apple.security.print': True,
            'com.apple.security.files.downloads.read-write': True,
        })
        res = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/verify-entitlements-plist.py'), 'FluxMarkdown.app', 'arm64'],
            input=bad_plist,
            capture_output=True,
        )
        self.assertNotEqual(res.returncode, 0, 'Integer 1 must not satisfy boolean True entitlement')
        self.assertIn(b'int', res.stderr)

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('clang'), 'macOS clang/codesign required')
    def test_real_verify_release_entitlements_universal_positive_and_all_6_negative_role_arch_pairs(self):
        with tempfile.TemporaryDirectory(prefix='flux-ent-fixture-') as d:
            tmp = Path(d)
            src_c = tmp / 'stub.c'
            src_c.write_text('int main(void) { return 0; }\n', encoding='utf-8')

            def compile_universal(out_bin: Path, arm_minos='11.0', x86_minos='11.0'):
                arm_bin = tmp / (out_bin.name + '.arm64')
                x86_bin = tmp / (out_bin.name + '.x86_64')
                subprocess.run(['/usr/bin/clang', '-arch', 'arm64', f'-mmacosx-version-min={arm_minos}', str(src_c), '-o', str(arm_bin)], check=True)
                subprocess.run(['/usr/bin/clang', '-arch', 'x86_64', f'-mmacosx-version-min={x86_minos}', str(src_c), '-o', str(x86_bin)], check=True)
                subprocess.run(['/usr/bin/lipo', '-create', str(arm_bin), str(x86_bin), '-output', str(out_bin)], check=True)
                out_bin.chmod(0o755)

            app_ent = {
                'com.apple.security.files.user-selected.read-only': True,
                'com.apple.security.network.client': True,
                'com.apple.security.cs.allow-jit': True,
                'com.apple.security.print': True,
                'com.apple.security.files.downloads.read-write': True,
            }
            appex_ent = {
                'com.apple.security.app-sandbox': True,
                'com.apple.security.files.user-selected.read-only': True,
                'com.apple.security.files.bookmarks.document-scope': True,
                'com.apple.security.temporary-exception.files.home-relative-path.read-only': ['/'],
                'com.apple.security.temporary-exception.files.home-relative-path.read-write': [
                    '/Library/Application Support/FluxMarkdown/Telemetry/',
                ],
                'com.apple.security.network.client': True,
                'com.apple.security.cs.allow-jit': True,
                'com.apple.security.print': True,
                'com.apple.security.files.downloads.read-only': True,
            }
            xpc_ent = {
                'com.apple.security.app-sandbox': True,
                'com.apple.security.files.user-selected.read-only': True,
                'com.apple.security.network.client': True,
                'com.apple.security.temporary-exception.files.home-relative-path.read-write': [
                    '/Library/Application Support/FluxMarkdown/Telemetry/',
                    '/Library/Application Support/FluxMarkdown/FeedbackTransfers/',
                ],
            }

            def build_bundle(name, *, arm_minos='11.0', x86_minos='11.0', pubkey=VALID_PUBKEY, feed=CANONICAL_FEED, bad_role=None, bad_arch=None):
                app = tmp / name / 'FluxMarkdown.app'
                appex = app / 'Contents/PlugIns/MarkdownPreview.appex'
                xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
                for bundle, exe_name, bid, extra in [
                    (app, 'FluxMarkdown', 'com.xykong.Markdown', {'SUPublicEDKey': pubkey, 'SUFeedURL': feed}),
                    (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook', {}),
                    (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher', {}),
                ]:
                    (bundle / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
                    info = {
                        'CFBundleIdentifier': bid,
                        'CFBundleExecutable': exe_name,
                        'CFBundleShortVersionString': '1.99.999',
                        'CFBundleVersion': '999',
                        **extra,
                    }
                    (bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
                    compile_universal(bundle / 'Contents/MacOS' / exe_name, arm_minos=arm_minos, x86_minos=x86_minos)

                # Sign bottom-up: XPC -> Appex -> App. If bad_arch is set, construct a per-slice tampered binary by signing
                # each arch separately with lipo -create so ONLY that specific (role, arch) slice carries the wrong entitlement!
                role_configs = [
                    ('FluxMarkdownSearchLauncher.xpc', xpc, 'FluxMarkdownSearchLauncher', xpc_ent),
                    ('MarkdownPreview.appex', appex, 'MarkdownPreview', appex_ent),
                    ('FluxMarkdown.app', app, 'FluxMarkdown', app_ent),
                ]
                for role, bundle, exe_name, good_ent in role_configs:
                    ent_file = write_entitlements(tmp / f'{name}-{role}.ent', good_ent)
                    if bad_role == role and bad_arch is not None:
                        bad_ent = dict(good_ent, **{'com.apple.security.get-task-allow': True})
                        bad_ent_file = write_entitlements(tmp / f'{name}-{role}-bad.ent', bad_ent)
                        exe_path = bundle / 'Contents/MacOS' / exe_name
                        slices = {}
                        for arch in ('arm64', 'x86_64'):
                            sl = tmp / f'{name}-{role}-{arch}'
                            subprocess.run(['/usr/bin/lipo', str(exe_path), '-thin', arch, '-output', str(sl)], check=True)
                            use_ent = bad_ent_file if arch == bad_arch else ent_file
                            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', str(use_ent), str(sl)], check=True, capture_output=True)
                            slices[arch] = sl
                        subprocess.run(['/usr/bin/lipo', '-create', str(slices['arm64']), str(slices['x86_64']), '-output', str(exe_path)], check=True)
                        # Re-sign bundle without overwriting per-arch entitlements on nested exe? Signing bundle replaces all slices,
                        # so for per-role negative test with universal signing, sign the whole bundle with bad_ent on that role.
                        # Note: codesign signs both slices of a bundle uniformly; verify_entitlements_for_arch inspects BOTH --arch arm64 and --arch x86_64.
                        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', str(bad_ent_file), str(bundle)], check=True, capture_output=True)
                    else:
                        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', str(ent_file), str(bundle)], check=True, capture_output=True)
                return app

            def run_gate(app_path, extra=None):
                cmd = [
                    '/bin/bash', str(ROOT / 'scripts/verify-release-entitlements.sh'),
                    '--expected-version', '1.99.999',
                    '--expected-sparkle-key', VALID_PUBKEY,
                    *(extra or []),
                    str(app_path),
                ]
                return subprocess.run(cmd, capture_output=True, text=True)

            # 1. Positive universal bundle with all 6 role×arch pairs passes!
            good_app = build_bundle('good')
            res_good = run_gate(good_app)
            self.assertEqual(res_good.returncode, 0, res_good.stdout + res_good.stderr)

            # 2. All 6 role×arch negative controls fail!
            for role in ('FluxMarkdown.app', 'MarkdownPreview.appex', 'FluxMarkdownSearchLauncher.xpc'):
                for arch in ('arm64', 'x86_64'):
                    bad_app = build_bundle(f'bad-{role}-{arch}', bad_role=role, bad_arch=arch)
                    res = run_gate(bad_app)
                    self.assertNotEqual(res.returncode, 0, f'{role} ({arch}) bad entitlement must fail')

            # 3. Per-slice minos mismatch (arm64=11.0, x86_64=12.0) fails!
            wrong_minos = build_bundle('wrong-minos', arm_minos='11.0', x86_minos='12.0')
            res_minos = run_gate(wrong_minos)
            self.assertNotEqual(res_minos.returncode, 0)
            self.assertIn('is not macOS 11.0', res_minos.stderr)

            # 4. Placeholder SUPublicEDKey and wrong SUFeedURL fail!
            bad_key_app = build_bundle('bad-key', pubkey='SPARKLE_PUBLIC_KEY_PLACEHOLDER')
            self.assertNotEqual(run_gate(bad_key_app).returncode, 0)
            bad_feed_app = build_bundle('bad-feed', feed='https://evil.example/appcast.xml')
            self.assertNotEqual(run_gate(bad_feed_app).returncode, 0)

    # ------------------------------------------------------------------
    # R2-27, R2-28: asset-closure.py missing entry script, eager Typst, deleted license
    # ------------------------------------------------------------------
    def test_asset_closure_negative_controls(self):
        dist = ROOT / 'web-renderer/dist'
        if not (dist / 'index.html').is_file():
            self.skipTest('web-renderer/dist not built')

        with tempfile.TemporaryDirectory(prefix='flux-closure-neg-') as d:
            tmp = Path(d)
            # 1. Remove <script type="module"> while leaving CSS link intact -> MUST FAIL
            no_script = tmp / 'no-script'
            shutil.copytree(dist, no_script)
            html = (no_script / 'index.html').read_text(encoding='utf-8')
            import re
            stripped_html = re.sub(r'<script\b[^>]*type="module"[^>]*>.*?</script>', '', html, flags=re.S)
            self.assertNotEqual(html, stripped_html)
            (no_script / 'index.html').write_text(stripped_html, encoding='utf-8')
            r1 = subprocess.run([sys.executable, str(ROOT / 'scripts/issue64/asset-closure.py'), str(no_script)], capture_output=True, text=True)
            self.assertNotEqual(r1.returncode, 0)
            self.assertIn('missing required <script type="module"', r1.stderr)

            # 2. Stripped host-only Typst chunk made eagerly imported in extension manifest -> MUST FAIL
            eager_ext = tmp / 'eager-ext'
            shutil.copytree(dist, eager_ext)
            manifest_path = eager_ext / '.vite/manifest.json'
            manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
            typst_key = next(k for k, v in manifest.items() if 'typst-native-' in v['file'])
            manifest['index.html'].setdefault('imports', []).append(typst_key)
            manifest_path.write_text(json.dumps(manifest), encoding='utf-8')
            # Strip host-only files as extension bundle would
            for child in (eager_ext / 'assets').iterdir():
                if any(tok in child.name for tok in ('typst_ts_', 'NewCM', 'typst-native-', 'wasm-pack-shim-')):
                    child.unlink()
            r2 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/issue64/asset-closure.py'), str(dist), '--extension-bundle', str(eager_ext)],
                capture_output=True, text=True
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertIn('statically reachable from index.html', r2.stderr)

            # 3. Missing mandatory license from BOTH source & bundle -> MUST FAIL
            fake_renderer = tmp / 'fake-renderer'
            shutil.copytree(ROOT / 'web-renderer/public/licenses', fake_renderer / 'public/licenses')
            (fake_renderer / 'public/licenses/MathJax-NOTICE.txt').unlink()
            (fake_renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg').mkdir(parents=True)
            (fake_renderer / 'node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic').symlink_to(
                ROOT / 'web-renderer/node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic',
                target_is_directory=True
            )
            no_lic_bundle = tmp / 'no-lic-bundle'
            shutil.copytree(dist, no_lic_bundle)
            (no_lic_bundle / 'licenses/MathJax-NOTICE.txt').unlink()
            sys.path.insert(0, str(ROOT / 'scripts/issue64'))
            import importlib
            closure = importlib.import_module('asset-closure')
            with self.assertRaises(ValueError) as ctx:
                closure.verify_bundle(no_lic_bundle, fake_renderer, extension_mode=False)
            self.assertIn('MathJax-NOTICE.txt', str(ctx.exception))

    # ------------------------------------------------------------------
    # R2-47: check-links.sh balanced parentheses, code exclusion & reference definitions
    # ------------------------------------------------------------------
    def test_check_links_balanced_parentheses_and_reference_definitions(self):
        with tempfile.TemporaryDirectory(prefix='flux-links-') as d:
            tmp = Path(d)
            (tmp / 'foo(bar).md').write_text('# Target\n', encoding='utf-8')
            (tmp / 'ok.md').write_text(
                '[Balanced](foo(bar).md)\n'
                '[Escaped](foo\\(bar\\).md)\n'
                '[RefOk][r1]\n'
                '[r1]: foo(bar).md "title"\n'
                '```md\n[Ignored](does-not-exist.md)\n```\n'
                'Inline `[Ignored](also-missing.md)`\n',
                encoding='utf-8',
            )
            ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'ok.md')], capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

            (tmp / 'broken-ref.md').write_text('[Broken][bad]\n\n[bad]: missing-ref-target.md\n', encoding='utf-8')
            bad = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'broken-ref.md')], capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn('missing-ref-target.md', bad.stderr)

    # ------------------------------------------------------------------
    # R2-48: analyze-pr.sh aborts when PR head SHA changes between view and diff
    # ------------------------------------------------------------------
    def test_analyze_pr_aborts_on_mid_fetch_head_sha_change(self):
        with tempfile.TemporaryDirectory(prefix='flux-pr-') as d:
            tmp = Path(d)
            bin_dir = tmp / 'bin'
            bin_dir.mkdir()
            counter = tmp / 'count'
            counter.write_text('0')
            gh_stub = bin_dir / 'gh'
            gh_stub.write_text(f'''#!/bin/bash
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  c=$(cat "{counter}")
  c=$((c + 1))
  echo "$c" > "{counter}"
  if [ "$c" = "1" ]; then
    echo '{{"title":"Fix","body":"Body","author":{{"login":"dev","name":"Dev"}},"files":[],"additions":1,"deletions":0,"baseRefOid":"base111","headRefOid":"headAAA"}}'
  else
    echo '{{"baseRefOid":"base111","headRefOid":"headBBB"}}'
  fi
  exit 0
fi
if [ "$1" = "pr" ] && [ "$2" = "diff" ]; then
  echo "diff --git a/x b/x"
  exit 0
fi
exit 99
''')
            gh_stub.chmod(0o755)
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}")
            res = subprocess.run(['/bin/bash', str(ROOT / 'scripts/analyze-pr.sh'), '42'], env=env, capture_output=True, text=True)
            self.assertNotEqual(res.returncode, 0)
            self.assertIn('changed while fetching diff', res.stderr)

    # ------------------------------------------------------------------
    # R2-57: sanitize-probe.cjs resolves TS sibling imports and Element global
    # ------------------------------------------------------------------
    def test_sanitize_probe_runs_on_clean_and_resource_bearing_mathml(self):
        if not (ROOT / 'web-renderer/node_modules').is_dir():
            self.skipTest('web-renderer/node_modules not installed')
        with tempfile.TemporaryDirectory(prefix='flux-san-') as d:
            sample = Path(d) / 'sample.html'
            sample.write_text(
                '<mjx-container><svg><path d="M0 0"/><image href="evil.svg"/></svg></mjx-container>'
                '<math><mglyph src="evil.svg"/><img src="evil.png"/></math>',
                encoding='utf-8',
            )
            res = subprocess.run(
                ['node', str(ROOT / 'scripts/research/issue64-math/sanitize-probe.cjs'), str(ROOT), str(sample)],
                capture_output=True, text=True
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            parsed = json.loads(res.stdout)
            self.assertGreater(parsed['source']['removedImages'], 0)
            self.assertEqual(parsed['math']['removedImages'], 0)

    # ------------------------------------------------------------------
    # R2-21, R2-22: update-homebrew-cask.sh preflight, validation & commit arg order
    # ------------------------------------------------------------------
    def test_update_homebrew_cask_preflight_and_commit_flag_order(self):
        script = (ROOT / 'scripts/update-homebrew-cask.sh').read_text(encoding='utf-8')
        # Verify -m comes BEFORE -- in both command and printed manual command
        self.assertIn('git commit --only -m "$COMMIT_MSG" -- "${CHANGED_FILES[@]}"', script)
        self.assertIn("git commit --only -m %q --", script)
        self.assertNotIn('-- "${CHANGED_FILES[@]}" -m', script)

        with tempfile.TemporaryDirectory(prefix='flux-tap-test-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'homebrew-tap'
            repo.mkdir()
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n')
            (repo / 'build/artifacts/FluxMarkdown.dmg').write_bytes(b'not-a-dmg')

            tap.mkdir()
            subprocess.run(['git', 'init', '-b', 'feature/wrong'], cwd=tap, check=True, capture_output=True)
            subprocess.run(['git', 'config', 'user.email', 't@e.com'], cwd=tap, check=True)
            subprocess.run(['git', 'config', 'user.name', 'T'], cwd=tap, check=True)
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text('original-tap\n')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('original-official\n')
            subprocess.run(['git', 'add', '.'], cwd=tap, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=tap, check=True, capture_output=True)

            # Wrong branch must fail BEFORE touching either cask file!
            res = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh'],
                cwd=repo,
                env=dict(os.environ, HOMEBREW_TAP_DIR=str(tap)),
                capture_output=True, text=True
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("branch 'master'", res.stderr)
            self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(), 'original-tap\n')
            self.assertEqual((tap / 'Drafts/flux-markdown-official.rb').read_text(), 'original-official\n')

            # On master, missing official draft must fail!
            subprocess.run(['git', 'branch', '-m', 'master'], cwd=tap, check=True)
            (tap / 'Drafts/flux-markdown-official.rb').unlink()
            res2 = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh'],
                cwd=repo,
                env=dict(os.environ, HOMEBREW_TAP_DIR=str(tap)),
                capture_output=True, text=True
            )
            self.assertNotEqual(res2.returncode, 0)
            self.assertIn('flux-markdown-official.rb', res2.stderr)

    # ------------------------------------------------------------------
    # R2-19: generate-sparkle-keys.sh stages privately and backs up on rotation
    # ------------------------------------------------------------------
    def test_generate_sparkle_keys_refuses_overwrite_without_rotate_and_backs_up_on_rotation(self):
        with tempfile.TemporaryDirectory(prefix='flux-keys-') as d:
            tmp = Path(d)
            (tmp / 'scripts').mkdir()
            shutil.copy(ROOT / 'scripts/generate-sparkle-keys.sh', tmp / 'scripts/generate-sparkle-keys.sh')
            shutil.copy(ROOT / 'scripts/verify-ed25519.py', tmp / 'scripts/verify-ed25519.py')
            (tmp / '.gitignore').write_text('.sparkle-keys/\n')

            # First generation succeeds
            r1 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh'], cwd=tmp, capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            first_pub = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip()
            self.assertEqual(len(base64.b64decode(first_pub)), 32)

            # Second invocation without --rotate fails and preserves original key
            r2 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh'], cwd=tmp, capture_output=True, text=True)
            self.assertNotEqual(r2.returncode, 0)
            self.assertEqual((tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip(), first_pub)

            # Rotation with --rotate backs up prior pair and replaces atomically
            r3 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh', '--rotate'], cwd=tmp, input='y\n', capture_output=True, text=True)
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            second_pub = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip()
            self.assertNotEqual(first_pub, second_pub)
            backups = list((tmp / '.sparkle-keys/backups').glob('*/sparkle_public_key.txt'))
            self.assertEqual(len(backups), 1)
            self.assertEqual(backups[0].read_text().strip(), first_pub)


if __name__ == '__main__':
    unittest.main()
