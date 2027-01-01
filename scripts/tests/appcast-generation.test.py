"""Exercise the real appcast generator and Ed25519 verifier on macOS (/bin/bash) and Linux."""
import base64
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
NS = {'s': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
BASH_BIN = '/bin/bash' if Path('/bin/bash').is_file() else 'bash'

# RFC 8032 §7.1 Test Vector 2 (1-byte message 0x72)
RFC8032_V2_MSG = bytes.fromhex('72')
RFC8032_V2_PUB = bytes.fromhex('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c')
RFC8032_V2_SIG = bytes.fromhex(
    '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
    '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00'
)


class AppcastTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'scripts').mkdir()
        for name in ['generate-appcast.sh', 'release-repo-guard.sh', 'render-release-notes.cjs', 'write-appcast-item.py', 'verify-ed25519.py']:
            if (ROOT / 'scripts' / name).exists():
                shutil.copy(ROOT / 'scripts' / name, self.root / 'scripts' / name)
        (self.root / 'web-renderer').symlink_to(ROOT / 'web-renderer', target_is_directory=True)
        signer = self.root / 'sign_update'
        signer.write_text(
            '#!/bin/sh\n'
            'printf "%s\\n" "$*" > sign_args.log\n'
            'echo \'sparkle:edSignature="fake-signature" length="3"\'\n'
        )
        signer.chmod(0o755)
        (self.root / 'test.dmg').write_bytes(b'dmg')
        (self.root / '.version').write_text('1.2.3')
        (self.root / 'appcast.xml').write_text('''<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<language>zh-CN</language>
<item><title>newer</title><sparkle:shortVersionString>1.3.4</sparkle:shortVersionString><enclosure url="newer" length="9" sparkle:edSignature="unchanged"/><description>newer notes</description></item>
<item><title>older</title><sparkle:shortVersionString>1.1.2</sparkle:shortVersionString><description>older notes</description></item>
</channel></rss>''')
        (self.root / 'CHANGELOG.md').write_text('''## [Unreleased]
- Future
## [1.2.3] - 2026-11-08
### Fixed
- Thanks [@angedell](https://github.com/angedell), @Ctrl-Alb and @3mrr4dy; 中文.
## [1.1.2]
- Wrong version
''')

    def generate(self, answer='', extra_args=None, extra_env=None, timeout=45.0):
        # Use a clean minimal environment so ambient maintainer vars (e.g. SPARKLE_SIGN_UPDATE) never leak (P3-10).
        # B24-45: Run child shell script in a test-owned process group under an outer monotonic deadline
        # with bounded pipe draining and complete TERM -> KILL group reaping!
        import signal, time
        env = {
            'PATH': os.environ.get('PATH', '/usr/bin:/bin:/usr/sbin:/sbin'),
            'HOME': str(self.root),
            'TMPDIR': str(self.root),
            'LANG': 'C',
            'LC_ALL': 'C',
        }
        if 'FLUX_OPENSSL_BIN' in os.environ:
            env['FLUX_OPENSSL_BIN'] = os.environ['FLUX_OPENSSL_BIN']
        if extra_env:
            env.update(extra_env)
        cmd = [BASH_BIN, 'scripts/generate-appcast.sh', *(extra_args or []), 'test.dmg']

        def _group_alive(pgid: int) -> bool:
            try:
                os.killpg(pgid, 0)
                return True
            except ProcessLookupError:
                return False
            except PermissionError:
                return True
            except OSError:
                return False

        def _reap_group(proc: subprocess.Popen, pgid: int) -> bool:
            for sig, wait_s in ((signal.SIGTERM, 1.5), (signal.SIGKILL, 2.0)):
                try:
                    os.killpg(pgid, sig)
                except OSError:
                    pass
                dl = time.monotonic() + wait_s
                while time.monotonic() < dl and (proc.poll() is None or _group_alive(pgid)):
                    time.sleep(0.02)
                if proc.poll() is not None and not _group_alive(pgid):
                    return True
            return proc.poll() is not None and not _group_alive(pgid)

        deadline = time.monotonic() + max(0.05, float(timeout))
        proc = subprocess.Popen(
            cmd, cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, env=env, start_new_session=True,
        )
        pgid = proc.pid
        try:
            rem = max(0.01, deadline - time.monotonic())
            out, err = proc.communicate(input=answer, timeout=rem)
            if time.monotonic() > deadline:
                quiesced = _reap_group(proc, pgid) if _group_alive(pgid) else True
                return subprocess.CompletedProcess(cmd, 124 if quiesced else 125, out or '', (err or '') + '\n[test-runner-timeout]\n')
            if _group_alive(pgid):
                # R46 F-36: Cap post-exit natural grace by the remaining monotonic budget and
                # recheck deadline AFTER drain so a late child never masks a deadline miss!
                gd = min(deadline, time.monotonic() + 0.15)
                while _group_alive(pgid) and time.monotonic() < gd:
                    time.sleep(0.02)
                if _group_alive(pgid):
                    quiesced = _reap_group(proc, pgid)
                    timed_out_code = 124 if (quiesced and time.monotonic() >= deadline) else 125
                    return subprocess.CompletedProcess(cmd, timed_out_code, out or '', (err or '') + '\n[test-runner-lingering-group]\n')
            if time.monotonic() > deadline:
                return subprocess.CompletedProcess(cmd, 124, out or '', (err or '') + '\n[test-runner-timeout]\n')
            return subprocess.CompletedProcess(cmd, proc.returncode, out or '', err or '')
        except subprocess.TimeoutExpired:
            quiesced = _reap_group(proc, pgid)
            try:
                out, err = proc.communicate(timeout=0.3) if quiesced else ('', '')
            except subprocess.TimeoutExpired:
                out, err = '', ''
            return subprocess.CompletedProcess(
                cmd,
                124 if quiesced else 125,
                out or '',
                (err or '') + f'\n[test-runner-timeout after {timeout}s; quiesced={quiesced}]\n',
            )

    def items(self):
        return ET.parse(self.root / 'appcast.xml').findall('./channel/item')

    def test_system_bash_handles_default_and_explicit_sparkle_account(self):
        # Default mode (SPARKLE_ACCOUNT unset) must NOT fail on macOS /bin/bash 3.2 set -u.
        # B22-25: generate-appcast.sh signs a private immutable DMG snapshot (appcast-source.dmg).
        res1 = self.generate()
        self.assertEqual(res1.returncode, 0, res1.stdout + res1.stderr)
        sign_args1 = (self.root / 'sign_args.log').read_text().strip().split()
        self.assertEqual(len(sign_args1), 1, sign_args1)
        self.assertTrue(sign_args1[0].endswith('/appcast-source.dmg'), sign_args1)

        # Explicit SPARKLE_ACCOUNT passes --account.
        res2 = self.generate(extra_env={'SPARKLE_ACCOUNT': 'release-key'})
        self.assertEqual(res2.returncode, 0, res2.stdout + res2.stderr)
        sign_args2 = (self.root / 'sign_args.log').read_text().strip().split()
        self.assertEqual(sign_args2[:2], ['--account', 'release-key'], sign_args2)
        self.assertEqual(len(sign_args2), 3, sign_args2)
        self.assertTrue(sign_args2[2].endswith('/appcast-source.dmg'), sign_args2)

    def test_ed25519_verifier_checks_rfc8032_vector_and_distinguishes_tool_error(self):
        payload = self.root / 'rfc.bin'
        payload.write_bytes(RFC8032_V2_MSG)
        pub_b64 = base64.b64encode(RFC8032_V2_PUB).decode('ascii')
        sig_b64 = base64.b64encode(RFC8032_V2_SIG).decode('ascii')

        ok = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), str(payload), sig_b64, pub_b64],
            capture_output=True, text=True
        )
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

        # P3-09: Broken DEVELOPER_DIR with --backend cryptokit must exit 2 (tool error), NEVER VERIFICATION_RESULT=INVALID!
        if sys.platform == 'darwin':
            broken_env = dict(os.environ, DEVELOPER_DIR=str(self.root / 'nonexistent-dev-dir'))
            tool_err = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '--backend', 'cryptokit', str(payload), sig_b64, pub_b64],
                env=broken_env, capture_output=True, text=True
            )
            self.assertEqual(tool_err.returncode, 2, tool_err.stdout + tool_err.stderr)
            self.assertNotIn('VERIFICATION_RESULT=INVALID', tool_err.stderr)

        # Mutated payload -> exit code 1 (signature mismatch, NOT tool error)
        payload.write_bytes(b'X')
        bad = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), str(payload), sig_b64, pub_b64],
            capture_output=True, text=True
        )
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)

        # Explicitly verify --backend openssl directly on any supported OpenSSL 3 installation (macOS & Linux).
        openssl3_candidates = [
            os.environ.get('FLUX_OPENSSL_BIN'),
            '/opt/homebrew/opt/openssl@3/bin/openssl',
            '/usr/local/opt/openssl@3/bin/openssl',
            shutil.which('openssl'),
        ]
        supported_openssl = None
        for cand in openssl3_candidates:
            if cand and Path(cand).is_file():
                ver = subprocess.run([cand, 'version'], capture_output=True, text=True)
                if ver.returncode == 0 and 'OpenSSL 3' in ver.stdout:
                    supported_openssl = cand
                    break
        if supported_openssl is not None:
            payload.write_bytes(RFC8032_V2_MSG)
            ossl_ok = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '--backend', 'openssl', '--openssl', supported_openssl, str(payload), sig_b64, pub_b64],
                capture_output=True, text=True
            )
            self.assertEqual(ossl_ok.returncode, 0, ossl_ok.stdout + ossl_ok.stderr)
            payload.write_bytes(b'Y')
            ossl_bad = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '--backend', 'openssl', '--openssl', supported_openssl, str(payload), sig_b64, pub_b64],
                capture_output=True, text=True
            )
            self.assertEqual(ossl_bad.returncode, 1, ossl_bad.stdout + ossl_bad.stderr)
            self.assertIn('VERIFICATION_RESULT=INVALID', ossl_bad.stderr)

        # On macOS, explicitly verify unified Python, CryptoKit backend, AND LibreSSL returning exit 2.
        if sys.platform == 'darwin':
            payload.write_bytes(RFC8032_V2_MSG)
            ck_ok = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '--backend', 'cryptokit', str(payload), sig_b64, pub_b64],
                capture_output=True, text=True
            )
            self.assertEqual(ck_ok.returncode, 0, ck_ok.stdout + ck_ok.stderr)

            libressl = subprocess.run(
                [sys.executable, str(ROOT / 'scripts/verify-ed25519.py'), '--backend', 'openssl', '--openssl', '/usr/bin/openssl', str(payload), sig_b64, pub_b64],
                capture_output=True, text=True
            )
            self.assertEqual(libressl.returncode, 2, 'LibreSSL must report tool unavailable (exit 2), not signature mismatch')

    def test_pubdate_stays_english_rfc2822_under_non_english_locale_and_rejects_localized_reuse(self):
        import re
        rfc2822_en = re.compile(
            r'^(Mon|Tue|Wed|Thu|Fri|Sat|Sun), \d{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{4} \d{2}:\d{2}:\d{2} \+0000$'
        )
        res = self.generate(extra_env={'LC_ALL': 'zh_CN.UTF-8', 'LANG': 'zh_CN.UTF-8'})
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        pub_date = self.items()[0].findtext('pubDate').strip()
        self.assertRegex(pub_date, rfc2822_en, f'pubDate must be English RFC-2822 even under zh_CN.UTF-8: {pub_date!r}')

        # Corrupt pubDate to a localized non-English date -> reuse must treat as conflict, not identical!
        appcast_path = self.root / 'appcast.xml'
        appcast_path.write_text(appcast_path.read_text().replace(pub_date, '一, 21 12月 2026 20:42:24 +0000'))
        conflict = self.generate('n\n')
        self.assertNotEqual(conflict.returncode, 0)
        self.assertIn('Cancelled replacement', conflict.stderr)

    def test_packaged_key_verification_and_skip_refusal_in_publication_mode(self):
        pub_b64 = base64.b64encode(RFC8032_V2_PUB).decode('ascii')
        sig_b64 = base64.b64encode(RFC8032_V2_SIG).decode('ascii')
        (self.root / 'test.dmg').write_bytes(RFC8032_V2_MSG)
        (self.root / 'sign_update').write_text(f'#!/bin/sh\necho \'sparkle:edSignature="{sig_b64}" length="1"\'\n')
        (self.root / 'sign_update').chmod(0o755)

        src_plist = self.root / 'Sources/Markdown/Info.plist'
        src_plist.parent.mkdir(parents=True)
        plist_data = {
            'SUFeedURL': 'https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml',
            'SUPublicEDKey': pub_b64,
        }
        src_plist.write_bytes(plistlib.dumps(plist_data))
        pkg_plist_data = {
            **plist_data,
            'CFBundleShortVersionString': '1.2.3',
            'CFBundleVersion': '3',
        }
        pkg_plist = self.root / 'packaged-Info.plist'
        pkg_plist.write_bytes(plistlib.dumps(pkg_plist_data))

        # Publication mode refuses SPARKLE_SKIP_KEY_VERIFY=1
        skip_res = self.generate(
            extra_args=['--require-packaged-key', '--packaged-info-plist', str(pkg_plist)],
            extra_env={'SPARKLE_SKIP_KEY_VERIFY': '1'},
        )
        self.assertNotEqual(skip_res.returncode, 0)
        self.assertIn('forbidden during release publication', skip_res.stderr)

        # Valid signature matching packaged & source key succeeds
        ok_res = self.generate(extra_args=['--require-packaged-key', '--packaged-info-plist', str(pkg_plist)])
        self.assertEqual(ok_res.returncode, 0, ok_res.stdout + ok_res.stderr)

        # Packaged key mismatch vs source config fails
        other_pub = base64.b64encode(bytes([0x42] * 32)).decode('ascii')
        pkg_plist.write_bytes(plistlib.dumps({**pkg_plist_data, 'SUPublicEDKey': other_pub}))
        mismatch_res = self.generate(extra_args=['--require-packaged-key', '--packaged-info-plist', str(pkg_plist)])
        self.assertNotEqual(mismatch_res.returncode, 0)
        self.assertIn('differs from approved source', mismatch_res.stderr)

    def test_handles_links_and_literal_text_are_data(self):
        changelog = self.root / 'CHANGELOG.md'
        changelog.write_text(changelog.read_text().replace('## [1.1.2]',
            '- Literal `$HOME | \\path @inside` and <script>alert(1)</script> & text.\n## [1.1.2]'))
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        description = self.items()[0].findtext('description')
        for text in ['@Ctrl-Alb', '@3mrr4dy', '中文', '$HOME | \\path @inside',
                     '<a href="https://github.com/angedell">@angedell</a>',
                     '&lt;script&gt;', '&amp; text']:
            self.assertIn(text, description)
        self.assertNotIn('<script>', description)
        self.assertNotIn('Wrong version', description)

    def test_replacing_older_item_preserves_other_items(self):
        original = [ET.tostring(i) for i in self.items()]
        self.assertEqual(self.generate().returncode, 0)
        path = self.root / 'appcast.xml'
        root = ET.parse(path)
        channel = root.getroot().find('channel')
        items = channel.findall('item')
        channel.remove(items[1])
        channel.insert(list(channel).index(items[0]), items[1])
        ET.register_namespace('sparkle', NS['s'])
        root.write(path, encoding='unicode')
        (self.root / 'sign_update').write_text('#!/bin/sh\necho \'sparkle:edSignature="different-sig" length="3"\'\n')
        (self.root / 'sign_update').chmod(0o755)
        result = self.generate('y\n')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        other = [ET.tostring(i) for i in self.items()
                 if i.findtext('s:shortVersionString', namespaces=NS) != '1.2.3']
        self.assertEqual(len(other), 2)
        for before, after in zip(original, other):
            self.assertEqual(ET.tostring(ET.fromstring(before)), ET.tostring(ET.fromstring(after)))

    def test_identical_existing_item_reuses_idempotently_and_conflicts_on_minos_description_or_duplicate_build(self):
        self.assertEqual(self.generate().returncode, 0)
        before = (self.root / 'appcast.xml').read_bytes()
        # Exact identical entry is idempotently reused (exit 0, bytes unchanged).
        self.assertEqual(self.generate('n\n').returncode, 0)
        self.assertEqual(before, (self.root / 'appcast.xml').read_bytes())

        # Conflicting minimumSystemVersion (e.g., 13.0 instead of 12.0) must NOT be treated as identical!
        appcast_path = self.root / 'appcast.xml'
        appcast_path.write_text(appcast_path.read_text().replace('<sparkle:minimumSystemVersion>12.0</sparkle:minimumSystemVersion>',
                                                                 '<sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>'))
        res_minos = self.generate('n\n')
        self.assertNotEqual(res_minos.returncode, 0)
        self.assertIn('Cancelled replacement', res_minos.stderr)

        # Restore original, then edit CHANGELOG description -> must detect description conflict (not identical)
        appcast_path.write_bytes(before)
        (self.root / 'CHANGELOG.md').write_text('## [1.2.3]\n### Fixed\n- Edited release note\n')
        res_desc = self.generate('n\n')
        self.assertNotEqual(res_desc.returncode, 0)
        self.assertIn('Cancelled replacement', res_desc.stderr)

        # Duplicate build number used by a DIFFERENT shortVersionString must be rejected immediately.
        (self.root / '.version').write_text('1.2.9')
        (self.root / 'CHANGELOG.md').write_text('## [1.2.9]\n### Fixed\n- Same build test\n')
        appcast_path.write_text(
            f'<rss xmlns:sparkle="{NS["s"]}"><channel>\n<language>zh-CN</language>\n'
            '<item><title>v1.2.8</title><sparkle:version>9</sparkle:version>'
            '<sparkle:shortVersionString>1.2.8</sparkle:shortVersionString></item>\n'
            '</channel></rss>'
        )
        res_dup = self.generate()
        self.assertNotEqual(res_dup.returncode, 0)
        self.assertIn('Duplicate Sparkle build number', res_dup.stderr)

    def test_verify_baseline_rejects_unrelated_older_item_edit(self):
        base = self.root / 'baseline.xml'
        shutil.copy(self.root / 'appcast.xml', base)
        self.assertEqual(self.generate().returncode, 0)
        ok = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--verify-baseline', str(base), str(self.root / 'appcast.xml'), '1.2.3'],
            capture_output=True, text=True
        )
        self.assertEqual(ok.returncode, 0, ok.stderr)

        # Tamper with an unrelated older item's signature
        tampered = (self.root / 'appcast.xml').read_text().replace('sparkle:edSignature="unchanged"', 'sparkle:edSignature="TAMPERED"')
        (self.root / 'appcast.xml').write_text(tampered)
        bad = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/write-appcast-item.py'), '--verify-baseline', str(base), str(self.root / 'appcast.xml'), '1.2.3'],
            capture_output=True, text=True
        )
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn('unrelated historical items', bad.stderr)

    def test_mismatched_dmg_length_is_rejected(self):
        (self.root / 'sign_update').write_text('#!/bin/sh\necho \'sparkle:edSignature="fake-signature" length="999"\'\n')
        (self.root / 'sign_update').chmod(0o755)
        res = self.generate()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('does not match actual DMG size', res.stderr)

    def test_duplicate_changelog_version_heading_is_rejected(self):
        changelog = self.root / 'CHANGELOG.md'
        changelog.write_text(changelog.read_text() + '\n## [1.2.3] - 2026-11-09\n- Duplicate\n')
        res = self.generate()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn('Duplicate CHANGELOG section', res.stderr)

    def test_does_not_truncate_credit_after_fifty_lines(self):
        (self.root / 'CHANGELOG.md').write_text('## [1.2.3]\n### Fixed\n' +
            '- Detail\n' * 55 + '- Thanks [@last-reporter](https://github.com/last-reporter)\n')
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('@last-reporter', self.items()[0].findtext('description'))

    def test_prunes_older_items_beyond_retention_window(self):
        extra = '\n'.join(
            f'<item><title>v1.0.{i}</title><sparkle:shortVersionString>1.0.{i}</sparkle:shortVersionString><description>n{i}</description></item>'
            for i in range(25, 0, -1)
        )
        (self.root / 'appcast.xml').write_text(
            f'<rss xmlns:sparkle="{NS["s"]}"><channel>\n<language>zh-CN</language>\n{extra}\n</channel></rss>'
        )
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        versions = [item.findtext('s:shortVersionString', namespaces=NS) for item in self.items()]
        self.assertEqual(len(versions), 15)
        self.assertEqual(versions[0], '1.2.3')
        self.assertEqual(versions[1], '1.0.25')
        self.assertEqual(versions[-1], '1.0.12')

    def test_identical_derived_data_sign_update_binaries_are_deduplicated(self):
        # Remove project-root signer so DerivedData lookup runs under HOME=self.root
        (self.root / 'sign_update').unlink()
        signer_body = (
            '#!/bin/sh\n'
            'echo \'sparkle:edSignature="fake-signature" length="3"\'\n'
        )
        for suffix in ('aaa111', 'bbb222'):
            bin_dir = (
                self.root
                / 'Library/Developer/Xcode/DerivedData'
                / f'FluxMarkdown-{suffix}'
                / 'SourcePackages/artifacts/sparkle/Sparkle/bin'
            )
            bin_dir.mkdir(parents=True, exist_ok=True)
            s = bin_dir / 'sign_update'
            s.write_text(signer_body, encoding='utf-8')
            s.chmod(0o755)
        result = self.generate()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('identical sign_update binaries in DerivedData', result.stderr)

    def test_distinct_derived_data_sign_update_binaries_still_fail_fast(self):
        (self.root / 'sign_update').unlink()
        for suffix, sig in (('aaa111', 'sig-a'), ('bbb222', 'sig-b')):
            bin_dir = (
                self.root
                / 'Library/Developer/Xcode/DerivedData'
                / f'FluxMarkdown-{suffix}'
                / 'SourcePackages/artifacts/sparkle/Sparkle/bin'
            )
            bin_dir.mkdir(parents=True, exist_ok=True)
            s = bin_dir / 'sign_update'
            s.write_text(f'#!/bin/sh\necho \'sparkle:edSignature="{sig}" length="3"\'\n', encoding='utf-8')
            s.chmod(0o755)
        result = self.generate()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Multiple different sign_update binaries found in DerivedData', result.stderr)

    def test_conflicting_appcast_item_fails_fast_under_flux_noninteractive(self):
        # Seed a conflicting 1.2.3 entry, then verify FLUX_NONINTERACTIVE=1 fails immediately without prompting
        self.assertEqual(self.generate().returncode, 0)
        (self.root / 'CHANGELOG.md').write_text('## [1.2.3] - 2026-11-08\n### Fixed\n- Updated note\n', encoding='utf-8')
        result = self.generate(extra_env={'FLUX_NONINTERACTIVE': '1'})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('non-interactive mode requires APPCAST_FORCE_REPLACE=1', result.stderr)


if __name__ == '__main__':
    unittest.main()
