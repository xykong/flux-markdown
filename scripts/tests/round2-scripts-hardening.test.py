#!/usr/bin/env python3
"""End-to-end regression suite for Wave R2-5 release, entitlement, asset-closure, Homebrew, link, PR, and probe fixes."""
import base64
import hashlib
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


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R2 = create_suite_ql_isolation_dir('flux-r2-ql-')
def clean_git_env(base=None, **overrides):
    """Strip ALL GIT_* override vars (GIT_DIR, GIT_INDEX_FILE, GIT_WORK_TREE, etc.)
    so temp-repo tests never leak into or mutate an outer git repo (B7-34)."""
    src = os.environ if base is None else base
    env = {k: v for k, v in src.items() if not k.startswith('GIT_')}
    env['GIT_CONFIG_NOSYSTEM'] = '1'
    env['GIT_CONFIG_GLOBAL'] = '/dev/null'
    env['GIT_TERMINAL_PROMPT'] = '0'
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R2)
    env.update(overrides)
    return env


def git_run(cwd, *args, check=True, capture_output=True):
    return subprocess.run(['git', *args], cwd=cwd, env=clean_git_env(), check=check, capture_output=capture_output, text=True)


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

            def build_bundle(name, *, arm_minos='11.0', x86_minos='11.0', app_ls_min='11.0', appex_ls_min='11.0', pubkey=VALID_PUBKEY, feed=CANONICAL_FEED, bad_role=None, bad_arch=None):
                app = tmp / name / 'FluxMarkdown.app'
                appex = app / 'Contents/PlugIns/MarkdownPreview.appex'
                xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
                for bundle, exe_name, bid, extra in [
                    (app, 'FluxMarkdown', 'com.xykong.Markdown', {'SUPublicEDKey': pubkey, 'SUFeedURL': feed, 'LSMinimumSystemVersion': app_ls_min}),
                    (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook', {'LSMinimumSystemVersion': appex_ls_min}),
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

                # B31-14: Include a minimal universal embedded Sparkle.framework with required update helpers!
                sparkle_fw = app / 'Contents/Frameworks/Sparkle.framework'
                sparkle_v = sparkle_fw / 'Versions/B'
                sparkle_updater = sparkle_v / 'Updater.app'
                sparkle_dl = sparkle_v / 'XPCServices/Downloader.xpc'
                sparkle_inst = sparkle_v / 'XPCServices/Installer.xpc'
                (sparkle_v / 'Resources').mkdir(parents=True, exist_ok=True)
                (sparkle_v / 'Resources/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': 'org.sparkle-project.Sparkle',
                    'CFBundleExecutable': 'Sparkle',
                    'CFBundlePackageType': 'FMWK',
                    'CFBundleShortVersionString': '2.9.3',
                    'CFBundleVersion': '2060',
                }))
                compile_universal(sparkle_v / 'Sparkle', arm_minos=arm_minos, x86_minos=x86_minos)
                compile_universal(sparkle_v / 'Autoupdate', arm_minos=arm_minos, x86_minos=x86_minos)
                for helper_bundle, helper_exe, helper_bid in [
                    (sparkle_updater, 'Updater', 'org.sparkle-project.Sparkle.Updater'),
                    (sparkle_dl, 'Downloader', 'org.sparkle-project.Sparkle.Downloader'),
                    (sparkle_inst, 'Installer', 'org.sparkle-project.Sparkle.Installer'),
                ]:
                    (helper_bundle / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
                    (helper_bundle / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                        'CFBundleIdentifier': helper_bid,
                        'CFBundleExecutable': helper_exe,
                        'CFBundleShortVersionString': '2.9.3',
                        'CFBundleVersion': '2060',
                    }))
                    compile_universal(helper_bundle / 'Contents/MacOS' / helper_exe, arm_minos=arm_minos, x86_minos=x86_minos)
                    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(helper_bundle)], check=True, capture_output=True)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sparkle_v / 'Autoupdate')], check=True, capture_output=True)
                os.symlink('B', sparkle_fw / 'Versions/Current')
                os.symlink('Versions/Current/Sparkle', sparkle_fw / 'Sparkle')
                os.symlink('Versions/Current/Resources', sparkle_fw / 'Resources')
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sparkle_fw)], check=True, capture_output=True)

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
                        # Construct a REAL per-slice differing universal bundle by signing two identical
                        # bundle copies (good_ent vs bad_ent) and combining one slice from each via lipo!
                        bad_ent = dict(good_ent, **{'com.apple.security.get-task-allow': True})
                        bad_ent_file = write_entitlements(tmp / f'{name}-{role}-bad.ent', bad_ent)
                        good_copy = tmp / f'{name}-{role}-good-copy.bundle'
                        bad_copy = tmp / f'{name}-{role}-bad-copy.bundle'
                        shutil.copytree(bundle, good_copy, symlinks=True)
                        shutil.copytree(bundle, bad_copy, symlinks=True)
                        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', str(ent_file), str(good_copy)], check=True, capture_output=True)
                        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements', str(bad_ent_file), str(bad_copy)], check=True, capture_output=True)

                        # Replace bundle's _CodeSignature with good_copy's, and combine the single differing arch slice.
                        shutil.rmtree(bundle)
                        shutil.copytree(good_copy, bundle, symlinks=True)
                        exe_path = bundle / 'Contents/MacOS' / exe_name
                        slices = {}
                        for arch in ('arm64', 'x86_64'):
                            src_exe = (bad_copy if arch == bad_arch else good_copy) / 'Contents/MacOS' / exe_name
                            sl = tmp / f'{name}-{role}-{arch}'
                            subprocess.run(['/usr/bin/lipo', str(src_exe), '-thin', arch, '-output', str(sl)], check=True)
                            slices[arch] = sl
                        subprocess.run(['/usr/bin/lipo', '-create', str(slices['arm64']), str(slices['x86_64']), '-output', str(exe_path)], check=True)

                        # Independently verify BEFORE running the gate that ONLY bad_arch has get-task-allow!
                        for verify_arch in ('arm64', 'x86_64'):
                            raw_ent = subprocess.check_output(
                                ['/usr/bin/codesign', '-d', '--arch', verify_arch, '--entitlements', ':-', str(bundle)],
                                stderr=subprocess.DEVNULL,
                            )
                            parsed_ent = plistlib.loads(raw_ent)
                            if verify_arch == bad_arch:
                                self.assertIs(parsed_ent.get('com.apple.security.get-task-allow'), True, f'Fixture must keep bad entitlement on {role} ({verify_arch})')
                            else:
                                self.assertNotIn('com.apple.security.get-task-allow', parsed_ent, f'Fixture must keep clean entitlement on {role} ({verify_arch})')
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

            # 2. All 6 single-differing-slice role×arch negative controls fail with EXACT role, arch, and entitlement diagnostic!
            for role in ('FluxMarkdown.app', 'MarkdownPreview.appex', 'FluxMarkdownSearchLauncher.xpc'):
                for arch in ('arm64', 'x86_64'):
                    bad_app = build_bundle(f'bad-{role}-{arch}', bad_role=role, bad_arch=arch)
                    res = run_gate(bad_app)
                    self.assertNotEqual(res.returncode, 0, f'{role} ({arch}) bad entitlement must fail')
                    self.assertIn(f'{role} ({arch})', res.stderr, f'Gate must diagnose exact failing slice {role} ({arch}): {res.stderr}')
                    self.assertIn('com.apple.security.get-task-allow', res.stderr)

            # 3. Per-slice minos mismatch (arm64=11.0, x86_64=12.0) fails!
            wrong_minos = build_bundle('wrong-minos', arm_minos='11.0', x86_minos='12.0')
            res_minos = run_gate(wrong_minos)
            self.assertNotEqual(res_minos.returncode, 0)
            self.assertIn('is not macOS 11.0', res_minos.stderr)

            # 3b. Plist LSMinimumSystemVersion drift (12.0 despite 11.0 Mach-O minos) fails (B12-16)!
            wrong_ls_min = build_bundle('wrong-ls-min', app_ls_min='12.0')
            res_ls_min = run_gate(wrong_ls_min)
            self.assertNotEqual(res_ls_min.returncode, 0)
            self.assertIn('LSMinimumSystemVersion', res_ls_min.stderr)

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
    # R2-47, P1-02, P2-13: check-links.sh balanced parentheses, line break before destination, stock Python 3.9
    # ------------------------------------------------------------------
    def test_check_links_balanced_parentheses_and_reference_definitions(self):
        with tempfile.TemporaryDirectory(prefix='flux-links-') as d:
            tmp = Path(d)
            (tmp / 'foo(bar).md').write_text('# Target\n', encoding='utf-8')
            (tmp / 'ok.md').write_text(
                '[Balanced](foo(bar).md)\n'
                '[Escaped](foo\\(bar\\).md)\n'
                '[Wrapped](\n  foo(bar).md)\n'
                '[NotALink](\n\nmissing-after-blank-line.md)\n'
                '[RefOk][r1]\n'
                '[r1]: foo(bar).md "title"\n'
                '```md\n[Ignored](does-not-exist.md)\n```\n'
                'Inline `[Ignored](also-missing.md)`\n',
                encoding='utf-8',
            )
            env = dict(os.environ)
            if sys.platform == 'darwin' and Path('/usr/bin/python3').is_file():
                # Explicitly exercise stock macOS Python 3.9 via system PATH!
                env['PATH'] = '/usr/bin:/bin'
            ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'ok.md')], env=env, capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

            (tmp / 'broken-ref.md').write_text('[Broken][bad]\n\n[bad]: missing-ref-target.md\n', encoding='utf-8')
            bad = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'broken-ref.md')], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn('missing-ref-target.md', bad.stderr)

            # Wrapped inline destination pointing to a missing file MUST be caught!
            (tmp / 'broken-wrapped.md').write_text('[Manual](\n  missing-wrapped-target.md)\n', encoding='utf-8')
            bad_wrap = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'broken-wrapped.md')], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad_wrap.returncode, 0)
            self.assertIn('missing-wrapped-target.md', bad_wrap.stderr)

            # P3-18 (direction 1): Orphan backticks in paragraphs 1 & 3 must NOT mask a real broken link in paragraph 2!
            (tmp / 'orphan-backticks.md').write_text(
                '`quote\n\n[example](missing-between-orphans.md)\n\n`quote\n',
                encoding='utf-8',
            )
            bad_orphan = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'orphan-backticks.md')], env=env, capture_output=True, text=True)
            self.assertNotEqual(bad_orphan.returncode, 0, 'Orphan backticks in other paragraphs must not hide broken link')
            self.assertIn('missing-between-orphans.md', bad_orphan.stderr)

            # P3-18 (direction 2): Reference definition inside a single-paragraph multiline inline code span must be IGNORED!
            (tmp / 'ref-in-codespan.md').write_text(
                '`inline code line 1\n[r]: missing-inside-codespan.md\nend`\n',
                encoding='utf-8',
            )
            ok_ref_code = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(tmp / 'ref-in-codespan.md')], env=env, capture_output=True, text=True)
            self.assertEqual(ok_ref_code.returncode, 0, ok_ref_code.stdout + ok_ref_code.stderr)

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
        # Verify -m comes BEFORE -- in interactive commit and guarded --resume-manual uses isolated GIT_INDEX_FILE commit (B27-19)
        self.assertIn('git commit --only -m "$COMMIT_MSG" -- "${CHANGED_FILES[@]}"', script)
        self.assertIn('GIT_INDEX_FILE', script)
        self.assertIn('--resume-manual', script)
        self.assertNotIn('-- "${CHANGED_FILES[@]}" -m', script)
        self.assertNotIn('-- "${UNCOMMITTED_TARGET[@]}" -m', script)

        with tempfile.TemporaryDirectory(prefix='flux-tap-test-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'homebrew-tap'
            repo.mkdir()
            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            shutil.copy(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n')
            (repo / 'build/artifacts/FluxMarkdown.dmg').write_bytes(b'not-a-dmg')

            tap.mkdir()
            git_run(tap, 'init', '-b', 'feature/wrong')
            resolved_tap_git = Path(git_run(tap, 'rev-parse', '--absolute-git-dir').stdout.strip()).resolve()
            self.assertTrue(str(resolved_tap_git).startswith(str(tap.resolve())))
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text('original-tap\n')
            (tap / 'Drafts/flux-markdown-official.rb').write_text('original-official\n')
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')

            # Wrong branch must fail BEFORE touching either cask file!
            res = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap), FLUX_ALLOW_LOCAL_TAP_ORIGIN='1'),
                capture_output=True, text=True
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("branch 'master'", res.stderr)
            self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(), 'original-tap\n')
            self.assertEqual((tap / 'Drafts/flux-markdown-official.rb').read_text(), 'original-official\n')

            # B5-14: On master without FLUX_ALLOW_LOCAL_TAP_ORIGIN=1, mismatched or dual tap push URLs MUST be rejected!
            git_run(tap, 'branch', '-m', 'master')
            git_run(tap, 'remote', 'add', 'origin', 'https://github.com/wrong/homebrew-tap.git')
            res_wrong_origin = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap)),
                capture_output=True, text=True
            )
            self.assertNotEqual(res_wrong_origin.returncode, 0)
            self.assertIn('xykong/homebrew-tap', res_wrong_origin.stderr)

            git_run(tap, 'remote', 'set-url', 'origin', 'https://github.com/xykong/homebrew-tap.git')
            git_run(tap, 'config', '--add', 'remote.origin.pushurl', 'https://github.com/xykong/homebrew-tap.git')
            git_run(tap, 'config', '--add', 'remote.origin.pushurl', 'https://github.com/other/mirror-tap.git')
            res_dual_push = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap)),
                capture_output=True, text=True
            )
            self.assertNotEqual(res_dual_push.returncode, 0)
            self.assertIn('origin push URL', res_dual_push.stderr)

            # On master, missing official draft must fail!
            (tap / 'Drafts/flux-markdown-official.rb').unlink()
            res2 = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh'],
                cwd=repo,
                env=clean_git_env(HOMEBREW_TAP_DIR=str(tap), FLUX_ALLOW_LOCAL_TAP_ORIGIN='1'),
                capture_output=True, text=True
            )
            self.assertNotEqual(res2.returncode, 0)
            self.assertIn('flux-markdown-official.rb', res2.stderr)

            # P3-06 & B10-14: Mismatched version arg, duplicate version arg, and unknown flag must fail
            # with preflight exit 5 BEFORE DMG/tap ops (distinct from exit 2 pending-manual-commit)!
            for bad_args in (['9.9.9'], ['1.2.3', '1.2.3'], ['--unknown-flag']):
                res_arg = subprocess.run(
                    ['/bin/bash', 'scripts/update-homebrew-cask.sh', *bad_args],
                    cwd=repo,
                    env=clean_git_env(HOMEBREW_TAP_DIR=str(tap), FLUX_ALLOW_LOCAL_TAP_ORIGIN='1'),
                    capture_output=True, text=True
                )
                self.assertEqual(res_arg.returncode, 5, f'Args {bad_args} must fail with preflight exit 5: {res_arg.stderr}')

    @unittest.skipUnless(sys.platform == 'darwin' and Path('/usr/bin/hdiutil').is_file(), 'macOS hdiutil required')
    def test_update_homebrew_cask_positive_two_file_render_with_real_template_and_livecheck(self):
        with tempfile.TemporaryDirectory(prefix='flux-tap-pos-') as d:
            tmp = Path(d)
            repo = tmp / 'repo'
            tap = tmp / 'homebrew-tap'
            origin = tmp / 'origin.git'
            dmg_src = tmp / 'dmg-src'

            (repo / 'scripts/homebrew').mkdir(parents=True)
            (repo / 'build/artifacts').mkdir(parents=True)
            shutil.copy(ROOT / 'scripts/update-homebrew-cask.sh', repo / 'scripts/update-homebrew-cask.sh')
            shutil.copy(ROOT / 'scripts/release-repo-guard.sh', repo / 'scripts/release-repo-guard.sh')
            shutil.copy(ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in', repo / 'scripts/homebrew/flux-markdown-installer.rb.in')
            (repo / '.version').write_text('1.2.3\n')

            # Build a real mountable DMG fixture containing FluxMarkdown.app + executable install-flux-markdown.sh.
            app = dmg_src / 'FluxMarkdown.app'
            (app / 'Contents/MacOS').mkdir(parents=True)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleShortVersionString': '1.2.3',
                'CFBundleVersion': '3',
                'CFBundleExecutable': 'FluxMarkdown',
            }))
            exe = app / 'Contents/MacOS/FluxMarkdown'
            exe.write_text('#!/bin/sh\nexit 0\n')
            exe.chmod(0o755)
            installer = dmg_src / 'install-flux-markdown.sh'
            installer.write_text('#!/bin/sh\nexit 0\n')
            installer.chmod(0o755)
            dmg_path = repo / 'build/artifacts/FluxMarkdown.dmg'
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_src), '-ov', '-format', 'UDZO', str(dmg_path)],
                check=True, capture_output=True
            )

            # Set up bare origin and tap repo on master with real official draft shape (including livecheck :stable).
            subprocess.run(['git', 'init', '--bare', '-b', 'master', str(origin)], env=clean_git_env(), check=True, capture_output=True)
            subprocess.run(['git', 'init', '-b', 'master', str(tap)], env=clean_git_env(), check=True, capture_output=True)
            resolved_tap_git = Path(git_run(tap, 'rev-parse', '--absolute-git-dir').stdout.strip()).resolve()
            self.assertTrue(str(resolved_tap_git).startswith(str(tap.resolve())))
            git_run(tap, 'config', 'user.email', 't@e.com')
            git_run(tap, 'config', 'user.name', 'T')
            git_run(tap, 'remote', 'add', 'origin', str(origin))
            (tap / 'Casks').mkdir()
            (tap / 'Drafts').mkdir()
            (tap / 'Casks/flux-markdown.rb').write_text(
                (ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in').read_text(encoding='utf-8')
                .replace('@VERSION@', '1.0.0')
                .replace('@SHA256@', '0' * 64)
            )
            (tap / 'Drafts/flux-markdown-official.rb').write_text(
                'cask "flux-markdown" do\n'
                '  version "1.0.0"\n'
                f'  sha256 "{"0" * 64}"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  livecheck do\n'
                '    url :stable\n'
                '    strategy :github_latest\n'
                '  end\n'
                'end\n'
            )
            git_run(tap, 'add', '.')
            git_run(tap, 'commit', '-m', 'init')
            git_run(tap, 'push', '-u', 'origin', 'master')

            # P3-11: Explicit empty version argument ("") must be rejected (not silently fall back to .version).
            env = clean_git_env(HOMEBREW_TAP_DIR=str(tap), CI='1', FLUX_ALLOW_LOCAL_TAP_ORIGIN='1')
            r_empty = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', ''], cwd=repo, env=env, capture_output=True, text=True)
            self.assertNotEqual(r_empty.returncode, 0)
            r_dup_empty = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '', '1.2.3'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertNotEqual(r_dup_empty.returncode, 0)

            # 1. Noninteractive render with matching explicit version updates BOTH casks and exits 2 with prepared diff!
            expected_sha = hashlib.sha256((repo / 'build/artifacts/FluxMarkdown.dmg').read_bytes()).hexdigest()
            r1 = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertEqual(r1.returncode, 2, r1.stdout + r1.stderr)
            tap_text = (tap / 'Casks/flux-markdown.rb').read_text()
            official_text = (tap / 'Drafts/flux-markdown-official.rb').read_text()
            # P3-12: Verify real computed DMG sha256, download URL, and preserved livecheck block in both casks!
            self.assertIn('version "1.2.3"', tap_text)
            self.assertIn(f'sha256 "{expected_sha}"', tap_text)
            self.assertIn('appcast.xml', tap_text)
            self.assertIn('version "1.2.3"', official_text)
            self.assertIn(f'sha256 "{expected_sha}"', official_text)
            self.assertIn('url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"', official_text)
            self.assertIn('url :stable', official_text)

            # 2. Commit and push prepared diff; second render is idempotent and exits 0!
            git_run(tap, 'add', 'Casks/flux-markdown.rb', 'Drafts/flux-markdown-official.rb')
            git_run(tap, 'commit', '-m', 'chore(cask): update flux-markdown to v1.2.3')
            git_run(tap, 'push', 'origin', 'master')
            r2 = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.3'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn('Both cask files match the published tap', r2.stdout)

            # P2-10: Inject failure on 2nd os.replace -> 1st cask (tap) MUST roll back to original content!
            (repo / '.version').write_text('1.2.4\n')
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleShortVersionString': '1.2.4',
                'CFBundleVersion': '4',
                'CFBundleExecutable': 'FluxMarkdown',
            }))
            subprocess.run(
                ['/usr/bin/hdiutil', 'create', '-volname', 'FluxMarkdown', '-srcfolder', str(dmg_src), '-ov', '-format', 'UDZO', str(dmg_path)],
                check=True, capture_output=True
            )
            orig_tap_before_fail = (tap / 'Casks/flux-markdown.rb').read_text()
            orig_off_before_fail = (tap / 'Drafts/flux-markdown-official.rb').read_text()
            fault_dir = tmp / 'pyfault'
            fault_dir.mkdir()
            (fault_dir / 'sitecustomize.py').write_text(
                'import ctypes\n'
                '_orig_cdll = ctypes.CDLL\n'
                'class _Swap:\n'
                '    def __init__(self, fn):\n'
                '        self._fn = fn\n'
                '    @property\n'
                '    def argtypes(self): return self._fn.argtypes\n'
                '    @argtypes.setter\n'
                '    def argtypes(self, v): self._fn.argtypes = v\n'
                '    @property\n'
                '    def restype(self): return self._fn.restype\n'
                '    @restype.setter\n'
                '    def restype(self, v): self._fn.restype = v\n'
                '    def __call__(self, fd1, p1, fd2, p2, flags):\n'
                '        if b"flux-markdown-official.rb" in (p1 or b"") or b"flux-markdown-official.rb" in (p2 or b""):\n'
                '            return -1\n'
                '        return self._fn(fd1, p1, fd2, p2, flags)\n'
                'class _WrapLib:\n'
                '    def __init__(self, inner):\n'
                '        self._inner = inner\n'
                '        self._swap = None\n'
                '    def __getattr__(self, name):\n'
                '        if name == "renameatx_np":\n'
                '            if self._swap is None:\n'
                '                self._swap = _Swap(getattr(self._inner, name))\n'
                '            return self._swap\n'
                '        return getattr(self._inner, name)\n'
                'ctypes.CDLL = lambda *a, **kw: _WrapLib(_orig_cdll(*a, **kw))\n',
                encoding='utf-8',
            )
            r_fail = subprocess.run(
                ['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.4'],
                cwd=repo,
                env=clean_git_env(env, PYTHONPATH=str(fault_dir)),
                capture_output=True, text=True
            )
            self.assertEqual(r_fail.returncode, 1, f'Expected failure exit 1 on official swap fault, got {r_fail.returncode}: {r_fail.stdout}\n{r_fail.stderr}')
            self.assertEqual((tap / 'Casks/flux-markdown.rb').read_text(), orig_tap_before_fail, 'Tap cask must roll back when official swap fails')
            self.assertEqual((tap / 'Drafts/flux-markdown-official.rb').read_text(), orig_off_before_fail)

            # P2-10: If a hard crash left ONLY tap cask matching target 1.2.4 (and official untouched),
            # a normal retry (without --allow-dirty) resumes and completes official draft, while unrelated edits are still rejected!
            sha_124 = hashlib.sha256(dmg_path.read_bytes()).hexdigest()
            (tap / 'Casks/flux-markdown.rb').write_text(
                (ROOT / 'scripts/homebrew/flux-markdown-installer.rb.in').read_text(encoding='utf-8')
                .replace('@VERSION@', '1.2.4')
                .replace('@SHA256@', sha_124)
            )
            r_resume = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.4'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertEqual(r_resume.returncode, 2, r_resume.stdout + r_resume.stderr)
            self.assertIn('version "1.2.4"', (tap / 'Drafts/flux-markdown-official.rb').read_text())
            self.assertIn(f'sha256 "{sha_124}"', (tap / 'Drafts/flux-markdown-official.rb').read_text())
            # Unrelated edit to tap cask must STILL be rejected!
            git_run(tap, 'checkout', '--', '.')
            (tap / 'Casks/flux-markdown.rb').write_text(orig_tap_before_fail + '# unrelated local edit\n')
            r_dirty = subprocess.run(['/bin/bash', 'scripts/update-homebrew-cask.sh', '1.2.4'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertNotEqual(r_dirty.returncode, 0)
            self.assertIn('pre-existing local tracked changes', r_dirty.stderr)

    # ------------------------------------------------------------------
    # R2-19, P2-15: generate-sparkle-keys.sh capability check, staging & backup on rotation
    # ------------------------------------------------------------------
    def test_generate_sparkle_keys_refuses_overwrite_without_rotate_and_backs_up_on_rotation(self):
        with tempfile.TemporaryDirectory(prefix='flux-keys-') as d:
            tmp = Path(d)
            (tmp / 'scripts').mkdir()
            shutil.copy(ROOT / 'scripts/generate-sparkle-keys.sh', tmp / 'scripts/generate-sparkle-keys.sh')
            shutil.copy(ROOT / 'scripts/verify-ed25519.py', tmp / 'scripts/verify-ed25519.py')
            (tmp / '.gitignore').write_text('.sparkle-keys/\n')

            # P2-15: Explicitly pointing FLUX_OPENSSL_BIN at macOS LibreSSL fails early with actionable message before creating .sparkle-keys!
            if sys.platform == 'darwin' and Path('/usr/bin/openssl').is_file():
                r_libre = subprocess.run(
                    ['/bin/bash', 'scripts/generate-sparkle-keys.sh'],
                    cwd=tmp,
                    env=dict(os.environ, FLUX_OPENSSL_BIN='/usr/bin/openssl'),
                    capture_output=True, text=True
                )
                self.assertNotEqual(r_libre.returncode, 0)
                self.assertIn('FLUX_OPENSSL_BIN', r_libre.stderr)
                self.assertFalse((tmp / '.sparkle-keys').exists(), 'Failed capability check must not create .sparkle-keys/')

            # First generation succeeds with supported OpenSSL 3
            r1 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh'], cwd=tmp, capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            first_pub = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip()
            self.assertEqual(len(base64.b64decode(first_pub)), 32)

            # Second invocation without --rotate fails and preserves original key
            r2 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh'], cwd=tmp, capture_output=True, text=True)
            self.assertNotEqual(r2.returncode, 0)
            self.assertEqual((tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip(), first_pub)

            # Rotation with --rotate backs up prior pair in unique dirs even across back-to-back same-second rotations (P2-08, P2-09).
            r3 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh', '--rotate'], cwd=tmp, input='y\n', capture_output=True, text=True)
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            second_pub = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip()
            self.assertNotEqual(first_pub, second_pub)
            r4 = subprocess.run(['/bin/bash', 'scripts/generate-sparkle-keys.sh', '--rotate'], cwd=tmp, input='y\n', capture_output=True, text=True)
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            third_pub = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text().strip()
            self.assertNotEqual(second_pub, third_pub)
            backups = sorted((tmp / '.sparkle-keys/backups').glob('*/sparkle_public_key.txt'))
            self.assertEqual(len(backups), 2, 'Two back-to-back rotations must preserve BOTH backup generations')
            self.assertEqual({b.read_text().strip() for b in backups}, {first_pub, second_pub})
            readme_text = (tmp / '.sparkle-keys/README.md').read_text()
            self.assertNotIn('keep both old and new keys in `SUPublicEDKeyChain`', readme_text)

            # P2-09 & P2-07: Injected failure on the 2nd os.replace during --rotate MUST roll back the 1st replace
            # so the active pair stays 100% old; AND SIGTERM right after the 2nd os.replace completes MUST leave
            # BOTH files 100% consistent (never split private=old / public=new)!
            hook_dir = tmp / 'pyhook'
            hook_dir.mkdir()
            (hook_dir / 'sitecustomize.py').write_text(
                'import os, signal\n'
                '_orig = os.replace\n'
                '_mode = os.environ.get("FLUX_TEST_REPLACE_MODE", "")\n'
                'def _wrapped(src, dst, *args, **kwargs):\n'
                '    if str(dst).endswith("sparkle_public_key.txt"):\n'
                '        if _mode == "fail_second":\n'
                '            raise OSError("simulated 2nd replace failure")\n'
                '        if _mode == "term_after_second":\n'
                '            _orig(src, dst, *args, **kwargs)\n'
                '            os.kill(os.getpid(), signal.SIGTERM)\n'
                '            return\n'
                '    return _orig(src, dst, *args, **kwargs)\n'
                'os.replace = _wrapped\n',
                encoding='utf-8',
            )
            priv_before = (tmp / '.sparkle-keys/sparkle_private_key.pem').read_text()
            pub_before = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text()
            r_replace_fail = subprocess.run(
                ['/bin/bash', 'scripts/generate-sparkle-keys.sh', '--rotate'],
                cwd=tmp,
                input='y\n',
                env=dict(os.environ, PYTHONPATH=str(hook_dir), FLUX_TEST_REPLACE_MODE='fail_second'),
                capture_output=True, text=True,
            )
            self.assertNotEqual(r_replace_fail.returncode, 0)
            self.assertEqual((tmp / '.sparkle-keys/sparkle_private_key.pem').read_text(), priv_before, 'First replace must roll back when second replace fails')
            self.assertEqual((tmp / '.sparkle-keys/sparkle_public_key.txt').read_text(), pub_before)

            r_term_after = subprocess.run(
                ['/bin/bash', 'scripts/generate-sparkle-keys.sh', '--rotate'],
                cwd=tmp,
                input='y\n',
                env=dict(os.environ, PYTHONPATH=str(hook_dir), FLUX_TEST_REPLACE_MODE='term_after_second'),
                capture_output=True, text=True,
            )
            self.assertEqual(r_term_after.returncode, 143)
            priv_after = (tmp / '.sparkle-keys/sparkle_private_key.pem').read_text()
            pub_after = (tmp / '.sparkle-keys/sparkle_public_key.txt').read_text()
            # Pair must be strictly matched (either both old or both new — NEVER split!).
            self.assertEqual(priv_after == priv_before, pub_after == pub_before, 'Active Sparkle key pair must never be split across generations (P2-07)')

    # ------------------------------------------------------------------
    # P2-04, P2-16: Old-version release naming boundary + special-char local update appcast
    # ------------------------------------------------------------------
    @unittest.skipUnless(sys.platform == 'darwin' and Path('/usr/bin/hdiutil').is_file(), 'macOS hdiutil required')
    def test_old_version_and_local_update_fixtures_handle_rename_boundary_and_special_tmp_paths(self):
        # 1. P2-04: Default version is post-rename FluxMarkdown.dmg / FluxMarkdown.app;
        #    pre-rename 1.6.96 resolves to MarkdownPreviewEnhanced.dmg / Markdown Preview Enhanced.app.
        meta_default = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--print-metadata'],
            capture_output=True, text=True, check=True
        ).stdout
        self.assertIn('asset=FluxMarkdown.dmg', meta_default)
        self.assertIn('bundle=FluxMarkdown.app', meta_default)

        meta_pre = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--version', '1.6.96', '--print-metadata'],
            capture_output=True, text=True, check=True
        ).stdout
        self.assertIn('asset=MarkdownPreviewEnhanced.dmg', meta_pre)
        self.assertIn('bundle=Markdown Preview Enhanced.app', meta_pre)

        # Exercise mock local DMG mount on BOTH sides of the rename boundary!
        with tempfile.TemporaryDirectory(prefix='flux-old-ver-') as d:
            tmp = Path(d)
            for ver, bundle_name in (('1.6.96', 'Markdown Preview Enhanced.app'), ('1.44.761', 'FluxMarkdown.app')):
                src = tmp / f'src-{ver}'
                app = src / bundle_name
                (app / 'Contents/MacOS').mkdir(parents=True)
                (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': 'com.xykong.Markdown',
                    'CFBundleShortVersionString': ver,
                    'CFBundleVersion': ver.split('.')[-1],
                    'CFBundleExecutable': 'FluxMarkdown',
                }))
                exe = app / 'Contents/MacOS/FluxMarkdown'
                exe.write_text('#!/bin/sh\nexit 0\n')
                exe.chmod(0o755)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True, capture_output=True)
                dmg = tmp / f'{ver}.dmg'
                subprocess.run(['/usr/bin/hdiutil', 'create', '-volname', 'Test', '-srcfolder', str(src), '-ov', '-format', 'UDZO', str(dmg)], check=True, capture_output=True)
                out_tmp = tmp / f'run-{ver}'
                out_tmp.mkdir()
                res = subprocess.run(
                    ['/bin/bash', str(ROOT / 'scripts/test-update-from-old-version.sh'), '--version', ver, '--local-dmg', str(dmg)],
                    env=dict(os.environ, TMPDIR=str(out_tmp)),
                    capture_output=True, text=True
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn('Verified isolated old version ready', res.stdout)

        # 2. P2-16 + P2-05: test-update-locally.sh with spaces, '&', and '#' in TMPDIR and zh_CN.UTF-8 locale produces valid XML & English RFC-2822 pubDate!
        with tempfile.TemporaryDirectory(prefix='flux-local-upd-') as d:
            import xml.etree.ElementTree as ET
            import re
            tmp = Path(d)
            special_tmp = tmp / 'R&D #1 dir'
            special_tmp.mkdir()
            app = tmp / 'FluxMarkdown.app'
            (app / 'Contents/MacOS').mkdir(parents=True)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown',
                'CFBundleShortVersionString': '1.50.800',
                'CFBundleVersion': '800',
                'CFBundleExecutable': 'FluxMarkdown',
            }))
            exe = app / 'Contents/MacOS/FluxMarkdown'
            exe.write_text('#!/bin/sh\nexit 0\n')
            exe.chmod(0o755)
            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True, capture_output=True)

            res = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/test-update-locally.sh'), str(app)],
                env=dict(
                    os.environ,
                    TMPDIR=str(special_tmp),
                    LC_ALL='zh_CN.UTF-8',
                    LANG='zh_CN.UTF-8',
                    FLUX_LOCAL_UPDATE_SUBDIR='R&D #1',
                    FLUX_LOCAL_UPDATE_STOP_SERVER='1',
                ),
                capture_output=True, text=True
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            work_dir = next(special_tmp.glob('flux-sparkle-local-test.*'))
            parsed = ET.fromstring((work_dir / 'www/appcast.xml').read_bytes())
            enc_url = parsed.find('./channel/item/enclosure').get('url')
            # P2-07: Sparkle 2.9.3 SUAppcastItem requires http:// or https:// (rejects file:///)
            # AND special characters ('&', ' ', '#') in the HTTP path are percent-encoded & fetched cleanly!
            self.assertTrue(enc_url.startswith('http://127.0.0.1:'), f'Expected loopback HTTP URL, got {enc_url}')
            self.assertTrue(enc_url.endswith('/R%26D%20%231/FluxMarkdown-update.zip'), f'Expected encoded path, got {enc_url}')
            pub_date = parsed.findtext('./channel/item/pubDate')
            self.assertRegex(
                pub_date,
                r'^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} \+0000$'
            )
            old_info = plistlib.loads((work_dir / 'FluxMarkdown-old.app/Contents/Info.plist').read_bytes())
            self.assertTrue(old_info['SUFeedURL'].startswith('http://127.0.0.1:'))
            self.assertTrue(old_info['SUFeedURL'].endswith('/appcast.xml'))

    # ------------------------------------------------------------------
    # P2-12, P3-03, P3-04: Issue 64 stage check, monitor-memory exit status, and fixture path integrity
    # ------------------------------------------------------------------
    def test_issue64_stage_check_rejects_wrong_or_missing_stage(self):
        script_text = (ROOT / 'scripts/test-issue64-product-export.sh').read_text(encoding='utf-8')
        self.assertIn("set(stage_lines) != {'stage: prepare-export'}", script_text)
        # Extract and execute the exact embedded Python snippet against valid, contradictory, wrong-stage, and missing-stage logs.
        import re
        m = re.search(r"ISSUE64_INVALID_REASON=\$\(python3 - \"\$ISSUE64_EXPORT/invalid\.log\" <<'PY'\n(.*?)\nPY\n\)", script_text, re.S)
        self.assertIsNotNone(m)
        checker = m.group(1)
        with tempfile.TemporaryDirectory(prefix='flux-stage-') as d:
            log = Path(d) / 'invalid.log'
            log.write_text('Export blocked by mathematics rendering error\nStage: read-input\n', encoding='utf-8')
            bad = subprocess.run([sys.executable, '-c', checker, str(log)], capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0, 'Wrong Stage: read-input must be rejected')

            log.write_text('Export blocked by mathematics rendering error\nStage: prepare-export\nStage: read-input\n', encoding='utf-8')
            contradictory = subprocess.run([sys.executable, '-c', checker, str(log)], capture_output=True, text=True)
            self.assertNotEqual(contradictory.returncode, 0, 'Contradictory stages must be rejected')

            log.write_text('Export blocked by mathematics rendering error\n', encoding='utf-8')
            missing = subprocess.run([sys.executable, '-c', checker, str(log)], capture_output=True, text=True)
            self.assertNotEqual(missing.returncode, 0, 'Missing Stage line must be rejected')

            # Real CLIExporter emits Stage: prepare-export in both the top-level summary and safe diagnostic report.
            log.write_text('Export blocked by mathematics rendering error\nStage: prepare-export\n## Related operation events\nStage: prepare-export\n', encoding='utf-8')
            ok = subprocess.run([sys.executable, '-c', checker, str(log)], capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertEqual(ok.stdout.strip(), 'mathematics-blocker-prepare-export')

            # Localized CLI output (e.g. zh-Hans) emits locale-independent Stage: prepare-export + Rendering blocker: math.
            log.write_text('错误：文档中存在数学公式渲染错误，已阻止导出。\nStage: prepare-export\nRendering blocker: math\n', encoding='utf-8')
            ok_zh = subprocess.run([sys.executable, '-c', checker, str(log)], capture_output=True, text=True)
            self.assertEqual(ok_zh.returncode, 0, ok_zh.stderr)
            self.assertEqual(ok_zh.stdout.strip(), 'mathematics-blocker-prepare-export')

            # Non-math Rendering blocker must be rejected even if Stage: prepare-export matches.
            log.write_text('Export blocked by mathematics rendering error\nStage: prepare-export\nRendering blocker: mermaid\n', encoding='utf-8')
            bad_blocker = subprocess.run([sys.executable, '-c', checker, str(log)], capture_output=True, text=True)
            self.assertNotEqual(bad_blocker.returncode, 0, 'Non-math rendering blocker must be rejected')

    def test_monitor_memory_returns_nonzero_when_measured_workload_fails(self):
        with tempfile.TemporaryDirectory(prefix='flux-mon-') as d:
            tmp = Path(d)
            out = tmp / 'out'
            # Pick a PID we won't kill (a non-existent PID after reporting? Wait: monitor checks executable if PID exists,
            # so use an unused high PID that does not exist in procs -> webpid is accepted and child exits 7!).
            fake_probe = tmp / 'fake-probe'
            fake_probe.write_text(
                f'#!/bin/bash\n'
                f'echo "PROBE_WEB_CONTENT_PID 999999" >&2\n'
                f'i=0\n'
                f'while [ ! -f "{out}/process-identity.json" ] && [ "$i" -lt 80 ]; do sleep 0.05; i=$((i+1)); done\n'
                f'sleep 1.2\n'
                f'exit 7\n'
            )
            fake_probe.chmod(0o755)
            # Emit full 9-column `ps -eo pid=,rss=,stat=,lstart=,comm=` format so monitor-memory.py
            # genuinely verifies identity AND captures >= 1 live sample before probe exits 7 (B9-58).
            mock_bin = tmp / 'bin'
            mock_bin.mkdir()
            ps_shim = mock_bin / 'ps'
            ps_shim.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-p" ]; then\n'
                '  echo "Mon Dec 22 00:00:00 2026"\n'
                '  exit 0\n'
                'fi\n'
                'echo "999999 4096 S Mon Dec 22 00:00:00 2026 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n'
            )
            ps_shim.chmod(0o755)
            env = dict(os.environ, PATH=f'{mock_bin}:{os.environ["PATH"]}')
            res = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(fake_probe), str(out)],
                env=env, capture_output=True, text=True, timeout=20
            )
            self.assertEqual(res.returncode, 7, res.stdout + res.stderr)
            samples = json.loads((out / 'samples.json').read_text(encoding='utf-8'))
            self.assertEqual(samples['exit'], 7)
            self.assertEqual(samples['webpid'], 999999)
            self.assertTrue(samples['identityVerified'], f'Expected live identity verification: {samples}')
            self.assertGreaterEqual(samples['liveSampleCount'], 1, f'Expected >= 1 live sample: {samples}')
            self.assertEqual(samples['monitorStatus'], 'error', f'Non-zero exit 7 must report monitorStatus=error: {samples}')

            # P3-21: Reusing an output directory containing pre-existing process-identity.json MUST be refused!
            res_reuse = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(fake_probe), str(out)],
                env=env, capture_output=True, text=True
            )
            self.assertNotEqual(res_reuse.returncode, 0)
            self.assertIn('Refusing to mix evidence', res_reuse.stderr)

            # P3-22: Zero-sleep fast-failing probe exiting 7 preserves exit 7 AND writes samples.json!
            fast_out = tmp / 'fast-out'
            fast_probe = tmp / 'fast-probe'
            fast_probe.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 999999" >&2\nexit 7\n')
            fast_probe.chmod(0o755)
            res_fast = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(fast_probe), str(fast_out)],
                env=env, capture_output=True, text=True
            )
            self.assertEqual(res_fast.returncode, 7, res_fast.stdout + res_fast.stderr)
            fast_samples = json.loads((fast_out / 'samples.json').read_text(encoding='utf-8'))
            self.assertEqual(fast_samples['exit'], 7)
            self.assertEqual(fast_samples['webpid'], 999999)

    def test_issue64_python_verifiers_resist_pythonoptimize_and_no_rg_and_focus_classifier(self):
        # P3-23: verify-oracle.py MUST fail even under `python3 -O` / PYTHONOPTIMIZE=1!
        with tempfile.TemporaryDirectory(prefix='flux-opt-') as d:
            tmp = Path(d)
            for name in ('reference', 'identities'):
                (tmp / f'{name}.aux').write_text('', encoding='utf-8')
                (tmp / f'{name}.log').write_text('LaTeX Warning: bad\n', encoding='utf-8')
            res_opt = subprocess.run(
                [sys.executable, '-O', str(ROOT / 'scripts/research/issue64-math/verify-oracle.py'), str(tmp)],
                env=dict(os.environ, PYTHONOPTIMIZE='1'),
                capture_output=True, text=True
            )
            self.assertNotEqual(res_opt.returncode, 0, 'verify-oracle.py must fail under python3 -O')

        # P3-23 & P3-24: test-issue64-math.sh and verify-math-resource-http.py contain no acceptance `assert` or `rg`.
        math_sh = (ROOT / 'scripts/test-issue64-math.sh').read_text(encoding='utf-8')
        http_py = (ROOT / 'scripts/issue64/verify-math-resource-http.py').read_text(encoding='utf-8')
        self.assertNotIn('assert ', math_sh)
        self.assertNotIn('assert ', http_py)
        self.assertNotRegex(math_sh, r'\brg\s+-')

        # P3-25: Real native probe focus-loss message classifies as blocked-environment!
        import re
        m = re.search(r"python3 - \"\$ISSUE64_RUN\" \"\$ISSUE64_NATIVE_STATUS\" \"\$ISSUE64_NATIVE_RC\" \"\$FROZEN_DIST\" \"\$FROZEN_VALIDATION_DIR\" \"\$PENDING_REPORT_SHA256\" <<'PYNATIVE'\n(.*?)\nPYNATIVE", math_sh, re.S)
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory(prefix='flux-focus-') as d:
            tmp_focus = Path(d)
            repo_dir = tmp_focus / 'repo'
            repo_dir.mkdir()
            git_env = clean_git_env()
            subprocess.run(['git', 'init', '-b', 'master'], cwd=repo_dir, env=git_env, check=True, capture_output=True)
            subprocess.run(['git', 'config', 'user.email', 'test@example.com'], cwd=repo_dir, env=git_env, check=True)
            subprocess.run(['git', 'config', 'user.name', 'Test'], cwd=repo_dir, env=git_env, check=True)
            (repo_dir / 'README.md').write_text('hi\n', encoding='utf-8')
            subprocess.run(['git', 'add', '.'], cwd=repo_dir, env=git_env, check=True)
            subprocess.run(['git', 'commit', '-m', 'init'], cwd=repo_dir, env=git_env, check=True, capture_output=True)
            head_oid = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=repo_dir, env=git_env, text=True).strip()
            status_sha = hashlib.sha256(subprocess.check_output(['git', 'status', '--porcelain', '-z'], cwd=repo_dir, env=git_env)).hexdigest()
            frozen_dist = tmp_focus / 'dist'
            frozen_dist.mkdir()
            (frozen_dist / 'index.html').write_text('<html></html>', encoding='utf-8')
            index_sha = hashlib.sha256(b'<html></html>').hexdigest()
            dist_tree = hashlib.sha256(json.dumps({'index.html': {'type': 'file', 'sha256': index_sha}}, sort_keys=True).encode('utf-8')).hexdigest()
            frozen_val = tmp_focus / 'frozen-val'
            frozen_val.mkdir()
            run_dir = tmp_focus / 'run'
            run_dir.mkdir()
            (repo_dir / 'web-renderer').mkdir(exist_ok=True)
            (run_dir / 'start-pin.json').write_text(json.dumps({
                'startCommit': head_oid,
                'startStatusSha256': status_sha,
                'validationSourceHashes': {},
                'rendererInputTreeHashes': {},
            }), encoding='utf-8')
            (run_dir / 'frozen-dist-pin.json').write_text(json.dumps({'treeDigest': dist_tree, 'bundleIndexSha256': index_sha}), encoding='utf-8')
            pending_bytes = json.dumps({
                'sourceCommit': head_oid,
                'startCommit': head_oid,
                'bundleIndexSha256': index_sha,
                'frozenBundleTreeSha256': dist_tree,
                'fixtureManifestSha256': '0' * 64,
                'mathCasesSha256': '0' * 64,
                'inputPayloadSha256': '0' * 64,
                'production': {}, 'offline': {}, 'assetClosure': {}, 'resourceFailure': {},
                'mathResourceBoundary': {}, 'mathResourceHTTP': {}, 'mathLayout': {}, 'mathLayoutMatrix': {},
                'referenceGeometry': {}, 'firstLoadCompatibility': {},
                'nativeInteractiveSuite': 'pending',
            }).encode('utf-8')
            (run_dir / 'report.json').write_bytes(pending_bytes)
            pending_sha = hashlib.sha256(pending_bytes).hexdigest()
            (run_dir / 'native-suite.log').write_text('Error: Foreground WebKit document did not receive focus\n', encoding='utf-8')
            r = subprocess.run(
                [sys.executable, '-c', m.group(1), str(run_dir), 'failed', '1', str(frozen_dist), str(frozen_val), pending_sha],
                cwd=repo_dir, env=git_env, capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            report = json.loads((run_dir / 'report.json').read_text(encoding='utf-8'))
            self.assertEqual(report['nativeInteractiveSuite'], 'blocked-environment')

    def test_positive_fixture_image_paths_resolve_from_containing_documents(self):
        # P3-04: Positive image references in debug-paths.md and parent-link-test.md must resolve on disk.
        self.assertTrue((ROOT / 'Tests/fixtures/test-image.png').is_file())
        self.assertTrue((ROOT / 'Tests/fixtures/images/test-image.png').is_file())
        self.assertTrue((ROOT / 'Tests/fixtures/images/parent-link-test.md').is_file())
        self.assertTrue((ROOT / 'Tests/fixtures/reading-workflow/origin.md').is_file())
        self.assertTrue((ROOT / 'Tests/fixtures/reading-workflow/linked.md').is_file())
        debug_doc = (ROOT / 'Tests/fixtures/debug-paths.md').read_text(encoding='utf-8')
        self.assertIn('./images/parent-link-test.md', debug_doc)
        parent_doc = (ROOT / 'Tests/fixtures/images/parent-link-test.md').read_text(encoding='utf-8')
        self.assertIn('../test-image.png', parent_doc)
        self.assertTrue((ROOT / 'Tests/fixtures/images' / '../test-image.png').resolve().is_file())

    def test_round5_scripts_regressions(self):
        import re

        # B5-11: OpenSSL operational/I/O error (rc=2) returns exit 2 (NOT exit 1 VERIFICATION_RESULT=INVALID).
        with tempfile.TemporaryDirectory(prefix='flux-b511-') as d:
            tmp = Path(d)
            payload = tmp / 'payload.bin'
            payload.write_bytes(b'hello-world')
            fake_ossl = tmp / 'openssl'
            fake_ossl.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "version" ]; then echo "OpenSSL 3.2.0"; exit 0; fi\n'
                'in_file=""\n'
                'prev=""\n'
                'for arg in "$@"; do\n'
                '  if [ "$prev" = "-in" ]; then in_file="$arg"; fi\n'
                '  prev="$arg"\n'
                'done\n'
                'case "$in_file" in\n'
                '  *rfc8032-v2.bin)\n'
                '    sig_file=""\n'
                '    p=""\n'
                '    for arg in "$@"; do\n'
                '      if [ "$p" = "-sigfile" ]; then sig_file="$arg"; fi\n'
                '      p="$arg"\n'
                '    done\n'
                '    first_byte=$(od -An -tx1 -N1 "$sig_file" | tr -d " \\n")\n'
                '    if [ "$first_byte" = "92" ]; then echo "Signature Verified Successfully"; exit 0; fi\n'
                '    echo "Signature Verification Failure" >&2; exit 1;;\n'
                '  *)\n'
                '    echo "Error reading payload: Input/output error" >&2; exit 2;;\n'
                'esac\n',
                encoding='utf-8',
            )
            fake_ossl.chmod(0o755)
            r_io = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '--backend', 'openssl', '--openssl', str(fake_ossl),
                 str(payload), 'A' * 86 + '==', 'B' * 43 + '='],
                capture_output=True, text=True,
            )
            self.assertEqual(r_io.returncode, 2, r_io.stdout + r_io.stderr)
            self.assertNotIn('VERIFICATION_RESULT=INVALID', r_io.stderr)

        # B5-17 & B5-18: shared release-notes extractor rejects duplicate Unreleased & internal-only + nested sub-bullets.
        extractor_script = str(ROOT / 'scripts/render-release-notes.cjs')
        with tempfile.TemporaryDirectory(prefix='flux-b517-') as d:
            tmp = Path(d)
            dup = tmp / 'dup.md'
            dup.write_text('## [Unreleased]\n- User fix\n\n## [Unreleased]\n- Other\n', encoding='utf-8')
            r_dup = subprocess.run(['node', extractor_script, '--extract-unreleased', str(dup), '2.0.1', '2026-12-22', str(tmp / 'out1.md')], cwd=ROOT, capture_output=True, text=True)
            self.assertNotEqual(r_dup.returncode, 0)
            self.assertIn('exactly 1', r_dup.stderr)

            internal_only = tmp / 'internal.md'
            internal_only.write_text('## [Unreleased]\n- **Build**: internal\n  - Internal detail\n', encoding='utf-8')
            r_int = subprocess.run(['node', extractor_script, '--extract-unreleased', str(internal_only), '2.0.1', '2026-12-22', str(tmp / 'out2.md')], cwd=ROOT, capture_output=True, text=True)
            self.assertNotEqual(r_int.returncode, 0, f'Internal bullet with nested sub-bullet must fail: {r_int.stdout}')

            mixed = tmp / 'mixed.md'
            mixed.write_text('## [Unreleased]\n- **Build**: internal\n  - Secret child\n- **Fix**: visible change\n', encoding='utf-8')
            r_mix = subprocess.run(['node', extractor_script, '--extract-unreleased', str(mixed), '2.0.1', '2026-12-22', str(tmp / 'out3.md')], cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(r_mix.returncode, 0, r_mix.stderr)
            self.assertNotIn('Secret child', r_mix.stdout)
            self.assertIn('visible change', r_mix.stdout)

        # B5-25 & B5-26: check-links.sh block-aware scanner (blockquote ref-def, indented/bq-fenced code, ATX heading isolation, HTML entities).
        with tempfile.TemporaryDirectory(prefix='flux-b525-') as d:
            tmp = Path(d)
            (tmp / 'a&b.md').write_text('# Target\n', encoding='utf-8')
            ok_doc = tmp / 'ok.md'
            ok_doc.write_text(
                'Entity links: [amp](a&amp;b.md) and [num](a&#38;b.md#sec)\n\n'
                '    [indented](missing-indented.md)\n\n'
                '> ```markdown\n'
                '> [fenced-in-bq](missing-bq-fence.md)\n'
                '> ```\n',
                encoding='utf-8',
            )
            r_ok = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(ok_doc)], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)

            bq_ref = tmp / 'bq-ref.md'
            bq_ref.write_text('> [x][id]\n>\n> [id]: missing-in-bq.md\n', encoding='utf-8')
            r_bq = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(bq_ref)], capture_output=True, text=True)
            self.assertEqual(r_bq.returncode, 1, 'Broken ref-def inside blockquote must fail check-links.sh')

            atx_doc = tmp / 'atx.md'
            atx_doc.write_text('Paragraph with orphan ` backtick\n# Heading [broken](missing-heading.md) `\n', encoding='utf-8')
            r_atx = subprocess.run(['/bin/bash', str(ROOT / 'scripts/check-links.sh'), str(atx_doc)], capture_output=True, text=True)
            self.assertEqual(r_atx.returncode, 1, 'Orphan backtick must not swallow link in following ATX heading')

        # B5-27 & B10-25: verify_truncation.sh exercises over-2-MiB fixture through real log & qlmanage
        # shims independently and fails cleanly on each failing stage.
        with tempfile.TemporaryDirectory(prefix='flux-b527-') as d:
            tmp = Path(d)
            doc = tmp / 'large.md'
            doc.write_bytes(b'x' * (2 * 1024 * 1024 + 64))
            log_ran = tmp / 'log-ran'
            ql_ran = tmp / 'ql-ran'
            fail_log = tmp / 'fail-log'
            fail_log.write_text(f'#!/bin/bash\ntouch "{log_ran}"\nexit 33\n', encoding='utf-8')
            fail_log.chmod(0o755)
            ok_log = tmp / 'ok-log'
            ok_log.write_text(f'#!/bin/bash\ntouch "{log_ran}"\nsleep 3\nexit 0\n', encoding='utf-8')
            ok_log.chmod(0o755)
            fail_ql = tmp / 'fail-ql'
            fail_ql.write_text(f'#!/bin/bash\ntouch "{ql_ran}"\nexit 34\n', encoding='utf-8')
            fail_ql.chmod(0o755)

            r_log_fail = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(doc)],
                env=dict(os.environ, FLUX_LOG_BIN=str(fail_log), FLUX_QLMANAGE_BIN=str(fail_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_log_fail.returncode, 0)
            self.assertTrue(log_ran.exists(), 'Log failure negative control must actually invoke log shim')
            self.assertIn('Log stream exited prematurely (rc=33)', r_log_fail.stderr)

            log_ran.unlink()
            r_ql_fail = subprocess.run(
                ['/bin/bash', str(ROOT / 'scripts/verify_truncation.sh'), str(doc)],
                env=dict(os.environ, FLUX_LOG_BIN=str(ok_log), FLUX_QLMANAGE_BIN=str(fail_ql)),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_ql_fail.returncode, 0)
            self.assertTrue(ql_ran.exists(), 'qlmanage failure negative control must actually invoke qlmanage shim')
            self.assertIn('qlmanage failed (rc=34)', r_ql_fail.stderr)

        # B5-28, B5-29, B5-30, B5-31: monitor-memory.py locking, lstart failure race, zero-sample rejection, SIGTERM reaping.
        with tempfile.TemporaryDirectory(prefix='flux-b528-') as d:
            tmp = Path(d)
            mock_bin = tmp / 'bin'
            mock_bin.mkdir()
            ps_lstart_fail = mock_bin / 'ps'
            ps_lstart_fail.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "-p" ]; then exit 1; fi\n'
                'echo "999999 4096 S /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"\n',
                encoding='utf-8',
            )
            ps_lstart_fail.chmod(0o755)
            probe37 = tmp / 'probe37'
            probe37.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 999999" >&2\nexit 37\n', encoding='utf-8')
            probe37.chmod(0o755)
            out29 = tmp / 'out29'
            r29 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe37), str(out29)],
                env=dict(os.environ, PATH=f'{mock_bin}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r29.returncode, 37, r29.stdout + r29.stderr)
            s29 = json.loads((out29 / 'samples.json').read_text(encoding='utf-8'))
            self.assertEqual(s29['exit'], 37)
            self.assertFalse(s29['identityVerified'])

            ps_empty = tmp / 'bin-empty'
            ps_empty.mkdir()
            (ps_empty / 'ps').write_text('#!/bin/bash\nexit 0\n', encoding='utf-8')
            (ps_empty / 'ps').chmod(0o755)
            probe0 = tmp / 'probe0'
            probe0.write_text('#!/bin/bash\necho "PROBE_WEB_CONTENT_PID 888888" >&2\nexit 0\n', encoding='utf-8')
            probe0.chmod(0o755)
            out30 = tmp / 'out30'
            r30 = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(probe0), str(out30)],
                env=dict(os.environ, PATH=f'{ps_empty}:{os.environ["PATH"]}'),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r30.returncode, 0, 'Zero live samples + unverified identity must fail non-zero')
            s30 = json.loads((out30 / 'samples.json').read_text(encoding='utf-8'))
            self.assertFalse(s30['identityVerified'])

            # B5-31 & P3-05: SIGTERM to monitor-memory.py terminates AND reaps the exact child probe PID.
            import signal, time
            out31 = tmp / 'out31'
            pid_file = tmp / 'probe.pid'
            orphan_done = tmp / 'orphan-completed'
            slow_probe = tmp / 'slow-probe'
            slow_probe.write_text(
                f'#!/bin/bash\n'
                f'echo "$$" > "{pid_file}"\n'
                f'sleep 10\n'
                f'touch "{orphan_done}"\n',
                encoding='utf-8',
            )
            slow_probe.chmod(0o755)
            mon = subprocess.Popen(
                [sys.executable, str(ROOT / 'scripts/research/issue64-math/monitor-memory.py'), str(slow_probe), str(out31)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                dl = time.time() + 10
                while (not pid_file.exists() or not pid_file.read_text(encoding='utf-8').strip()) and time.time() < dl:
                    time.sleep(0.05)
                self.assertTrue(pid_file.exists())
                probe_pid = int(pid_file.read_text(encoding='utf-8').strip())
                mon.send_signal(signal.SIGTERM)
                mon.communicate(timeout=10)
            finally:
                if mon.poll() is None:
                    mon.kill()
                    mon.wait(timeout=5)
            self.assertNotEqual(mon.returncode, 0, 'Monitor terminated by SIGTERM must exit non-zero')
            # Confirm the exact child probe PID is dead/reaped (ProcessLookupError) within a bounded deadline (P3-05).
            dead = False
            dl_dead = time.time() + 3.0
            while time.time() < dl_dead:
                try:
                    os.kill(probe_pid, 0)
                except ProcessLookupError:
                    dead = True
                    break
                time.sleep(0.05)
            self.assertTrue(dead, f'Child probe PID {probe_pid} was still alive after monitor exited on SIGTERM')
            self.assertFalse(orphan_done.exists(), 'Probe child must be terminated when monitor receives SIGTERM')

        # B5-32 & B5-33: No acceptance `assert` statements in build-review-packet.py, benchmark-production.sh, compare.py, compare.sh!
        for rel in (
            'scripts/issue64/build-review-packet.py',
            'scripts/research/issue64-math/benchmark-production.sh',
            'scripts/research/issue64-math/compare.py',
            'scripts/research/issue64-math/compare.sh',
        ):
            txt = (ROOT / rel).read_text(encoding='utf-8')
            self.assertNotIn('assert ', txt, f'{rel} must not use assert (stripped under PYTHONOPTIMIZE=1)')


if __name__ == '__main__':
    unittest.main()
