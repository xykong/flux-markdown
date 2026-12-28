"""Black-box coverage/privacy tests for the distributable, stock-macOS collector."""
from pathlib import Path
import subprocess
import tempfile
import plistlib
import os
import signal
import time
import zipfile
import json
from concurrent.futures import ThreadPoolExecutor
import re
import hashlib
import unittest

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / 'scripts/diagnose-update.sh'

class DiagnosticsTests(unittest.TestCase):
    def summarize(self, text):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'events.log'
            log.write_text(text)
            result = subprocess.run(['bash', str(TOOL), '--summarize', str(log)], text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout

    def test_timeout_does_not_invent_launchd_cause(self):
        output = self.summarize('''2026-11-02 19:32:42.759 Df Autoupdate[77103:1] [org.sparkle-project.Sparkle:Sparkle] OK: EdDSA signature is correct
2026-11-02 19:32:42.795 E Autoupdate[77103:1] [org.sparkle-project.Sparkle:Sparkle] Code signature of the new version doesn't match the old version
2026-11-02 19:33:01.089 E Autoupdate[77103:1] [org.sparkle-project.Sparkle:Sparkle] Error: Timeout: agent connection was never initiated
''')
        self.assertIn('agentConnectionTimeout', output)
        self.assertIn('archiveSignatureAccepted', output)
        self.assertIn('launchdRecords=0', output)
        self.assertIn('updaterRecords=0', output)
        self.assertNotIn('cause=signature', output)
        self.assertNotIn('onDemandPending', output)

    def test_private_and_unknown_lines_never_exported(self):
        output = self.summarize('''2026-11-02 19:33:01.089 E Autoupdate[1:1] Error: Timeout: agent connection was never initiated /Users/secret/file.md https://private.test/?token=secret
unknown arbitrary text password=hunter2
2026-11-02 19:33:01.090 Df OtherApp[22:1] OK: EdDSA signature is correct
''')
        for value in ['secret', 'private.test', 'hunter2', 'OtherApp', 'archiveSignatureAccepted']:
            self.assertNotIn(value, output)
        self.assertIn('unclassifiedRecords=', output)

    def test_signature_warning_is_not_timeout(self):
        output = self.summarize("2026-11-02 19:32:42.795 E Autoupdate[77103:1] Code signature of the new version doesn't match the old version\n")
        self.assertNotIn('agentConnectionTimeout', output)
        self.assertIn('outcome=unconfirmed', output)

    def test_other_terminal_branches(self):
        for raw, category in [('Timeout: installation data was never received', 'installationDataTimeout'), ('Agent Invalidating without having the chance to reply to installer', 'agentInvalidated'), ('pending spawn, domain in on-demand-only mode: com.xykong.Markdown-sparkle-progress', 'onDemandPending')]:
            self.assertIn(category, self.summarize('2026-11-02 19:33:01.089 E launchd[1:1] ' + raw + '\n'))

    def _isolated_env(self, root: Path):
        fake_home = root / 'fake-home'
        (fake_home / 'Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle').mkdir(parents=True, exist_ok=True)
        (fake_home / 'Library/Logs/DiagnosticReports').mkdir(parents=True, exist_ok=True)
        (fake_home / 'Library/Application Support/FluxMarkdown').mkdir(parents=True, exist_ok=True)
        return fake_home, dict(os.environ, HOME=str(fake_home))

    def _cleanup_session_processes(self, proc: subprocess.Popen, root: Path) -> None:
        """B27-38: Orderly SIGTERM -> bounded wait -> SIGKILL escalation for the collector session
        AND any shim process groups launched inside `root` before TemporaryDirectory removes fixtures."""
        def _shim_pids() -> list[int]:
            r = subprocess.run(['pgrep', '-f', str(root / 'shim')], capture_output=True, text=True)
            if r.returncode != 0:
                return []
            return [int(tok) for tok in r.stdout.split() if tok.strip().isdigit()]

        if proc.poll() is None:
            try:
                os.kill(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            dl = time.monotonic() + 3.0
            while proc.poll() is None and time.monotonic() < dl:
                time.sleep(0.05)
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            dl = time.monotonic() + 1.0
            while proc.poll() is None and time.monotonic() < dl:
                time.sleep(0.05)
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                os.kill(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                pass
        # Also clean up any detached child shim sessions created under this fixture root!
        for spid in _shim_pids():
            try:
                pg = os.getpgid(spid)
                if pg != os.getpgrp():
                    os.killpg(pg, signal.SIGTERM)
                else:
                    os.kill(spid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except OSError:
                pass
        dl2 = time.monotonic() + 1.0
        while _shim_pids() and time.monotonic() < dl2:
            time.sleep(0.05)
        for spid in _shim_pids():
            try:
                pg = os.getpgid(spid)
                if pg != os.getpgrp():
                    os.killpg(pg, signal.SIGKILL)
                else:
                    os.kill(spid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError:
                pass
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except OSError:
                    pass

    def run_session(self, *, fail_stream=False, hang=False, interrupt=False, interrupt_signal=signal.SIGTERM, waiting=False, flood=False, extra_commands=None, session_timeout=18):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            fake_home, iso_env = self._isolated_env(root)
            app = root / 'Private User' / 'FluxMarkdown.app'
            (app / 'Contents').mkdir(parents=True)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier':'com.xykong.Markdown', 'CFBundleShortVersionString':'1.38.608', 'CFBundleVersion':'608'}))
            # Substitute only in a disposable test copy. Production has no executable override.
            script = TOOL.read_text().replace('sleep 5;', 'sleep 1;')
            incident = fake_home / 'Library/Application Support/FluxMarkdown/error-incidents.json'
            incident.write_text(json.dumps([{'kind':'update', 'date':time.time()-978307200,
                'environment':{'appVersion':'1.38.608','targetVersion':'1.42.645','private':'secret'},
                'codes':[{'domain':'SUSparkleErrorDomain','code':4005}], 'notes':'/Users/secret'}]))
            cache = fake_home / 'Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle'
            (cache / 'private-update.dmg').write_bytes(b'test archive')
            crashes = fake_home / 'Library/Logs/DiagnosticReports'
            (crashes / 'Updater-secret.ips').write_text('{"exception":{"type":"EXC_BAD_ACCESS"},"namespace":"SIGNAL","private":"/Users/secret"}\n')
            commands = {
                '/usr/bin/log': 'exit 77' if fail_stream else 'while true; do echo "2026-11-02 19:33:01.089 E Autoupdate[123:1] Error: Timeout: agent connection was never initiated /Users/secret"; sleep 0.1; done',
                '/bin/launchctl': 'echo "state = waiting"' if waiting else 'echo "state = running"; echo "pid = 123"; echo "last exit code = 0"',
                '/usr/bin/codesign': 'sleep 30' if hang else 'exit 0',
            }
            if flood:
                commands['/usr/bin/log'] = '/usr/bin/yes "private raw flood /Users/secret"'
            if extra_commands:
                commands.update(extra_commands)
            for i, (command, body) in enumerate(commands.items()):
                shim = root / ('shim' + str(i))
                shim.write_text('#!/bin/bash\n' + body + '\n')
                shim.chmod(0o700)
                script = script.replace(command, str(shim))
            tool = root / 'diagnose.sh'
            tool.write_text(script)
            proc = subprocess.Popen(['bash', str(tool), '--duration', '4', '--app', str(app), '--output', str(root)], env=iso_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
            try:
                if interrupt:
                    time.sleep(1.5)
                    os.kill(proc.pid, interrupt_signal)
                stdout, stderr = proc.communicate(timeout=session_timeout)
                expected_rc = (128 + int(interrupt_signal)) if interrupt else 0
                self.assertEqual(proc.returncode, expected_rc, stderr.decode())
                directory = next(root.glob('flux-update-session.*'))
                self.assertEqual(directory.stat().st_mode & 0o777, 0o700)
                with zipfile.ZipFile(directory / 'shareable.zip') as z:
                    self.assertFalse(any('/raw/' in name for name in z.namelist()))
                    exported = '\n'.join(z.read(name).decode() for name in z.namelist() if not name.endswith('/'))
                    self.assertNotIn('/Users/secret', exported)
                    self.assertNotIn('Private User', exported)
                    self.assertLess(sum(i.file_size for i in z.infolist()), 2*1024*1024)
                # The collector owns only children; all must be gone after finalization.
                descendants = subprocess.run(['pgrep', '-f', str(root / 'shim')], capture_output=True)
                self.assertNotEqual(descendants.returncode, 0, descendants.stdout)
                return exported
            finally:
                self._cleanup_session_processes(proc, root)

    def test_live_job_evidence_and_private_bundle(self):
        out = self.run_session()
        self.assertIn('baselineFinished=yes', out, 'All-fast baseline checks must finish promptly instead of sleeping through every watchdog')
        self.assertIn('job=progress pid=123', out)
        self.assertIn('agentConnectionTimeout', out)
        self.assertIn('stop=duration', out)
        self.assertIn('1.42.645', out)
        self.assertIn(hashlib.sha256(b'test archive').hexdigest(), out)
        self.assertIn('exception=EXC_BAD_ACCESS', out)
        self.assertNotIn('private-update', out)
        self.assertNotIn('private-crashes', out)

    def test_denied_stream_and_hung_check_preserve_partial_evidence(self):
        out = self.run_session(fail_stream=True, hang=True)
        self.assertIn('stream=failed', out)
        self.assertIn('exit=124', out)
        self.assertIn('absenceDoesNotProveNonexistence=true', out)

    def test_interruption_cleans_up_and_packages(self):
        self.assertIn('stop=interrupted', self.run_session(interrupt=True, interrupt_signal=signal.SIGTERM))
        self.assertIn('stop=interrupted', self.run_session(interrupt=True, interrupt_signal=signal.SIGINT))

    def test_waiting_agent_is_observed_without_inventing_a_pid(self):
        out = self.run_session(waiting=True)
        self.assertIn('job=progress state=waiting', out)
        self.assertNotIn('job=progress pid=', out)
        self.assertNotIn('agentConnectionTimeout', out)  # uncorrelated log PID excluded

    def test_stream_output_cap_and_parallel_session_isolation(self):
        with ThreadPoolExecutor(max_workers=2) as pool:
            first = pool.submit(self.run_session, flood=True)
            second = pool.submit(self.run_session)
            a, b = first.result(), second.result()
        self.assertIn('streamOutputLimit=true', a)
        self.assertNotEqual(re.search(r'session=([^\n]+)', a)[1], re.search(r'session=([^\n]+)', b)[1])

    def test_bad_arguments_do_not_collect(self):
        for args in [['--duration', '0'], ['--duration', '901'], ['--duration', 'oops']]:
            result = subprocess.run(['bash', str(TOOL), *args], capture_output=True)
            self.assertEqual(result.returncode, 2)

    def test_incident_summary_stderr_never_leaks_into_shareable_json(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            fake_home, iso_env = self._isolated_env(root)
            app = root / 'FluxMarkdown.app'
            (app / 'Contents').mkdir(parents=True)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                'CFBundleIdentifier': 'com.xykong.Markdown', 'CFBundleShortVersionString': '1.38.608', 'CFBundleVersion': '608'}))
            incident = fake_home / 'Library/Application Support/FluxMarkdown/error-incidents.json'
            incident.write_text(json.dumps([{'kind': 'update', 'date': time.time() - 978307200,
                'environment': {'appVersion': '1.38.608', 'targetVersion': '1.42.645'},
                'codes': [{'domain': 'SUSparkleErrorDomain', 'code': 4005}]}]))
            shim = root / 'osascript-shim'
            shim.write_text(
                '#!/bin/bash\n'
                'echo "WARNING /Users/secret-stderr-marker/private.md" >&2\n'
                'exec /usr/bin/osascript "$@"\n'
            )
            shim.chmod(0o700)
            script = TOOL.read_text().replace('sleep 5;', 'sleep 1;')
            script = script.replace('/usr/bin/osascript', str(shim))
            for cmd, body in [('/usr/bin/log', 'exit 77'), ('/bin/launchctl', 'echo "state = waiting"'), ('/usr/bin/codesign', 'exit 0')]:
                s = root / ('s-' + Path(cmd).name)
                s.write_text('#!/bin/bash\n' + body + '\n')
                s.chmod(0o700)
                script = script.replace(cmd, str(s))
            tool = root / 'diagnose.sh'
            tool.write_text(script)
            r = subprocess.run(['bash', str(tool), '--duration', '1', '--app', str(app), '--output', str(root)], env=iso_env, capture_output=True, text=True, timeout=18)
            self.assertEqual(r.returncode, 0, r.stderr)
            folder = next(root.glob('flux-update-session.*'))
            with zipfile.ZipFile(folder / 'shareable.zip') as z:
                incidents_json = z.read('shareable/incidents.json').decode()
                self.assertNotIn('secret-stderr-marker', incidents_json)
                parsed = json.loads(incidents_json)
                self.assertEqual(len(parsed['matchingIncidents']), 1)

    def test_symlinked_and_oversized_incident_store_are_rejected_without_export(self):
        for case in ('symlink', 'oversized'):
            with tempfile.TemporaryDirectory() as d:
                root = Path(d)
                fake_home, iso_env = self._isolated_env(root)
                app = root / 'FluxMarkdown.app'
                (app / 'Contents').mkdir(parents=True)
                (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': 'com.xykong.Markdown', 'CFBundleShortVersionString': '1.38.608', 'CFBundleVersion': '608'}))
                incident = fake_home / 'Library/Application Support/FluxMarkdown/error-incidents.json'
                if case == 'symlink':
                    real_file = root / 'real-incidents.json'
                    real_file.write_text(json.dumps([{'kind': 'update', 'date': time.time() - 978307200}]))
                    incident.symlink_to(real_file)
                else:
                    incident.write_text('[' + (' ' * 70000) + ']')
                script = TOOL.read_text().replace('sleep 5;', 'sleep 1;')
                for cmd, body in [('/usr/bin/log', 'exit 77'), ('/bin/launchctl', 'echo "state = waiting"'), ('/usr/bin/codesign', 'exit 0')]:
                    s = root / ('s-' + Path(cmd).name)
                    s.write_text('#!/bin/bash\n' + body + '\n')
                    s.chmod(0o700)
                    script = script.replace(cmd, str(s))
                tool = root / 'diagnose.sh'
                tool.write_text(script)
                r = subprocess.run(['bash', str(tool), '--duration', '1', '--app', str(app), '--output', str(root)], env=iso_env, capture_output=True, text=True, timeout=18)
                self.assertEqual(r.returncode, 0, r.stderr)
                folder = next(root.glob('flux-update-session.*'))
                with zipfile.ZipFile(folder / 'shareable.zip') as z:
                    self.assertNotIn('shareable/incidents.json', z.namelist(), f'{case} incident store must be rejected')

    def test_b27_38_session_timeout_cleans_up_collector_and_shims_before_fixture_removal(self):
        # B27-38: Stub final zip packager to stall and shorten session_timeout; verify TimeoutExpired
        # is raised AND try/finally reaps both the collector session and its looping log shim!
        tracked_roots = []
        orig_tempdir = tempfile.TemporaryDirectory

        class RecordingTempDir(orig_tempdir):
            def __enter__(self):
                p = super().__enter__()
                tracked_roots.append(p)
                return p

        orig_td = tempfile.TemporaryDirectory
        tempfile.TemporaryDirectory = RecordingTempDir
        try:
            with self.assertRaises(subprocess.TimeoutExpired):
                self.run_session(
                    extra_commands={'/usr/bin/zip': 'sleep 30'},
                    session_timeout=2,
                )
        finally:
            tempfile.TemporaryDirectory = orig_td
        self.assertTrue(tracked_roots, 'expected fixture temp root to be recorded')
        leftover = subprocess.run(['pgrep', '-f', tracked_roots[-1]], capture_output=True, text=True)
        self.assertNotEqual(
            leftover.returncode,
            0,
            f'B27-38: Collector or shim processes survived run_session timeout: {leftover.stdout}',
        )

if __name__ == '__main__':
    unittest.main()
