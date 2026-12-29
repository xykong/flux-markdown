#!/usr/bin/env python3
"""Transaction, OS-flock concurrency, and 3-state preference rollback tests using isolated shims (never touches user prefs)."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import pathlib
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


class InstallerTests(unittest.TestCase):
    def setUp(self):
        # R59 B-F16: Own temporary fixture lifecycle via mkdtemp (NO TemporaryDirectory weakref
        # finalizer!) so setting `_retain_temp_dir = True` on unresolved process ownership reliably
        # preserves the evidence directory across garbage collection and interpreter shutdown on
        # both Python 3.9 and 3.14.
        self.temp_dir = tempfile.mkdtemp(prefix='flux-installer-tests-')
        self._retain_temp_dir = False
        # B28-62: Register temp-dir and env cleanups via addCleanup BEFORE mutating global env so a
        # mid-setUp exception never leaks temporary directories or process-wide FLUX_QL_USER_* vars!
        self.addCleanup(self._cleanup_temp_dir)
        self.base = pathlib.Path(self.temp_dir)
        self.apps = self.base / 'Applications'
        self.apps.mkdir()
        (self.apps / 'untouched.txt').write_text('keep')

        # Isolated defaults store so tests NEVER touch the logged-in user's macOS preferences!
        # Start with userHasOrdered=False so repair genuinely mutates BOTH displayOrder and userHasOrdered.
        self.prefs_file = self.base / 'ql-prefs.plist'
        self.prefs_file.write_bytes(plistlib.dumps({
            'unrelatedSetting': 'preserve-me',
            'displayOrder': ['com.other.QuickLook'],
            'userHasOrdered': False,
        }))
        self.fail_first_export_flag = self.base / 'fail-first-export'
        self.shims = self.base / 'shims'
        self.shims.mkdir()

        self.defaults_shim = self.shims / 'defaults'
        self.defaults_shim.write_text(f'''#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(self.prefs_file)!r})
fail_first = pathlib.Path({str(self.fail_first_export_flag)!r})
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "domains":
    if store.exists():
        print("com.apple.preferences.extensions.QuickLook, com.example.other")
    else:
        print("com.example.other")
    sys.exit(0)
if cmd == "export":
    out = sys.argv[3]
    if fail_first.exists():
        fail_first.unlink()
        sys.stderr.write("Transient cfprefsd export I/O error\\n")
        sys.exit(1)
    if not store.exists():
        sys.stderr.write("Domain com.apple.preferences.extensions.QuickLook does not exist\\n")
        sys.exit(1)
    data = store.read_bytes()
    if out == "-":
        sys.stdout.buffer.write(data)
    else:
        pathlib.Path(out).write_bytes(data)
elif cmd == "write":
    key = sys.argv[3]
    kind = sys.argv[4]
    data = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    if kind == "-array":
        data[key] = sys.argv[5:]
    elif kind == "-bool":
        data[key] = sys.argv[5].lower() in ("true", "1", "yes")
    store.write_bytes(plistlib.dumps(data))
elif cmd == "delete":
    key = sys.argv[3]
    data = plistlib.loads(store.read_bytes()) if store.exists() else {{}}
    if key not in data:
        sys.stderr.write("Domain/key does not exist\\n")
        sys.exit(1)
    del data[key]
    store.write_bytes(plistlib.dumps(data))
''')
        self.defaults_shim.chmod(0o755)

        self.noop_shim = self.shims / 'noop'
        self.noop_shim.write_text('#!/bin/bash\nexit 0\n')
        self.noop_shim.chmod(0o755)

        self.pluginkit_state_file = self.base / 'pluginkit-election.state'
        self.pluginkit_state_file.write_text('enabled', encoding='utf-8')
        self.pluginkit_shim = self.shims / 'pluginkit'
        expected_appex = self.apps / 'FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex'
        self.pluginkit_shim.write_text(
            f'#!/usr/bin/env python3\n'
            f'import pathlib, sys\n'
            f'sf = pathlib.Path({str(self.pluginkit_state_file)!r})\n'
            f'appex = {str(expected_appex)!r}\n'
            f'args = sys.argv[1:]\n'
            f'if "-e" in args:\n'
            f'    mode = args[args.index("-e") + 1]\n'
            f'    sf.write_text("enabled" if mode == "use" else "disabled", encoding="utf-8")\n'
            f'    sys.exit(0)\n'
            f'if "-m" in args:\n'
            f'    st = sf.read_text(encoding="utf-8").strip() if sf.exists() else "enabled"\n'
            f'    prefix = "+" if st == "enabled" else "-"\n'
            f'    print(f"{{prefix}}    com.xykong.Markdown.QuickLook(1.0.1) Path = {{appex}}")\n'
            f'    sys.exit(0)\n'
            f'sys.exit(0)\n',
            encoding='utf-8',
        )
        self.pluginkit_shim.chmod(0o755)

        self.ql_user_lock_file = self.base / 'ql-user.flock'
        self.ql_user_commit_state_file = self.base / 'ql-user-commit-state.json'
        self.ql_user_unresolved_file = self.base / 'ql-user-unresolved.marker'
        self.ql_native_gui_ledger_file = self.base / 'ql-native-gui-ledger.json'
        self.ql_native_repair_lock_file = self.base / 'ql-native-repair.lock'
        self._prev_ql_env = {
            k: v for k, v in os.environ.items()
            if k.startswith(('FLUX_QL_USER_', 'FLUX_QL_NATIVE_'))
        }

        def _restore_ql_env(prev_map=self._prev_ql_env):
            for k in list(os.environ.keys()):
                if k.startswith(('FLUX_QL_USER_', 'FLUX_QL_NATIVE_')):
                    os.environ.pop(k, None)
            os.environ.update(prev_map)

        self.addCleanup(_restore_ql_env)
        for k in list(os.environ.keys()):
            if k.startswith(('FLUX_QL_USER_', 'FLUX_QL_NATIVE_')):
                os.environ.pop(k, None)
        os.environ['FLUX_QL_USER_LOCK_FILE'] = str(self.ql_user_lock_file)
        os.environ['FLUX_QL_USER_COMMIT_STATE_FILE'] = str(self.ql_user_commit_state_file)
        os.environ['FLUX_QL_USER_UNRESOLVED_FILE'] = str(self.ql_user_unresolved_file)
        os.environ['FLUX_QL_NATIVE_GUI_LEDGER_FILE'] = str(self.ql_native_gui_ledger_file)
        os.environ['FLUX_QL_NATIVE_REPAIR_LOCK_FILE'] = str(self.ql_native_repair_lock_file)

        # Shared blocked-system-tool PATH so NO dev installer test can ever leak real
        # qlmanage, open, duti, or swift invocations onto the live host (B5-06).
        self.blocked_tools_dir = self.base / 'blocked-tools'
        self.blocked_tools_dir.mkdir()
        self.blocked_calls_log = self.base / 'blocked-calls.log'
        for tool in ('qlmanage', 'open', 'duti', 'swift'):
            stub = self.blocked_tools_dir / tool
            stub.write_text(f'#!/bin/bash\nprintf "%s\\n" "{tool}" >> "{self.blocked_calls_log}"\nexit 99\n')
            stub.chmod(0o755)
        self.safe_dev_path = f'{self.blocked_tools_dir}:/usr/bin:/bin:/usr/sbin:/sbin'

    def _cleanup_temp_dir(self):
        if self._retain_temp_dir:
            return
        if os.path.exists(self.temp_dir):
            shutil.rmtree(self.temp_dir, ignore_errors=True)

    def _collect_fixture_helper_pgids(self, extra_owner_files=None):
        """R59 B-F17: Discover detached helper process groups recorded by PERL_GROUP_SUPERVISOR
        inside this fixture's `*.unresolved-owner` markers. Returns `(pgids, bad_markers)`."""
        candidates = [
            self.apps / '.flux-install.unresolved-owner',
            self.ql_user_unresolved_file,
            pathlib.Path(f'{self.ql_user_lock_file}.unresolved-owner'),
        ]
        if extra_owner_files:
            candidates.extend(pathlib.Path(p) for p in extra_owner_files)
        try:
            for p in self.base.rglob('*.unresolved-owner'):
                candidates.append(p)
        except OSError:
            pass
        seen_paths = set()
        pgids = []
        bad_markers = []
        own_pgid = os.getpgrp()
        for p in candidates:
            key = str(p)
            if key in seen_paths:
                continue
            seen_paths.add(key)
            if not os.path.lexists(p):
                continue
            if p.is_symlink() or not p.is_file():
                bad_markers.append(f'{p} (non-regular)')
                continue
            try:
                raw = p.read_text(encoding='utf-8').strip()
                val = int(raw)
                if val <= 1 or val == own_pgid:
                    bad_markers.append(f'{p} (invalid pgid {raw!r})')
                    continue
                if val not in pgids:
                    pgids.append(val)
            except (OSError, ValueError) as exc:
                bad_markers.append(f'{p} ({exc})')
        return pgids, bad_markers

    def _terminate_pgids(self, pgids, term_grace=2.0, kill_grace=2.0):
        """Terminate and confirm quiescence of one or more distinct process groups."""
        def _alive_set(ids):
            alive = []
            for g in ids:
                try:
                    os.killpg(g, 0)
                    alive.append(g)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    alive.append(g)
            return alive

        remaining = _alive_set(pgids)
        if not remaining:
            return []
        for g in remaining:
            try:
                os.killpg(g, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                pass
        dl = time.monotonic() + term_grace
        while remaining and time.monotonic() < dl:
            remaining = _alive_set(remaining)
            if remaining:
                time.sleep(0.02)
        if remaining:
            for g in remaining:
                try:
                    os.killpg(g, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            dl = time.monotonic() + kill_grace
            while remaining and time.monotonic() < dl:
                remaining = _alive_set(remaining)
                if remaining:
                    time.sleep(0.02)
        return _alive_set(remaining)

    def _terminate_process_group(self, proc, term_grace=2.0, kill_grace=2.0, extra_owner_files=None, terminate_helper_groups=True):
        """Terminate and verify an entire isolated subprocess process group AND any detached
        fixture helper process groups recorded in `*.unresolved-owner` markers (R59 B-F17)."""
        pgid = proc.pid
        helper_pgids = []
        bad_markers = []
        if terminate_helper_groups:
            h_before, b_before = self._collect_fixture_helper_pgids(extra_owner_files)
            helper_pgids.extend(h_before)
            bad_markers.extend(b_before)

        def _group_gone(g=pgid):
            try:
                os.killpg(g, 0)
                return False
            except ProcessLookupError:
                return True
            except PermissionError:
                return False

        def _reap_leader(wait_s):
            if proc.poll() is not None:
                return True
            try:
                proc.wait(timeout=wait_s)
                return True
            except subprocess.TimeoutExpired:
                return False

        if proc.poll() is None or not _group_gone():
            try:
                os.killpg(pgid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            dl = time.monotonic() + term_grace
            while time.monotonic() < dl:
                _reap_leader(0.05)
                if proc.poll() is not None and _group_gone():
                    break
                time.sleep(0.02)
            if proc.poll() is None or not _group_gone():
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                dl = time.monotonic() + kill_grace
                while time.monotonic() < dl:
                    _reap_leader(0.05)
                    if proc.poll() is not None and _group_gone():
                        break
                    time.sleep(0.02)
        for stream in (proc.stdout, proc.stderr, proc.stdin):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass

        still_alive_helpers = []
        if terminate_helper_groups:
            h_after, b_after = self._collect_fixture_helper_pgids(extra_owner_files)
            for g in h_after:
                if g not in helper_pgids and g != pgid:
                    helper_pgids.append(g)
            for b in b_after:
                if b not in bad_markers:
                    bad_markers.append(b)
            distinct_helpers = [g for g in helper_pgids if g != pgid]
            if distinct_helpers:
                still_alive_helpers = self._terminate_pgids(
                    distinct_helpers, term_grace=term_grace, kill_grace=kill_grace
                )

        if proc.poll() is None or not _group_gone() or still_alive_helpers or bad_markers:
            self._retain_temp_dir = True
            raise RuntimeError(
                f'Installer process group {pgid} or fixture helper groups did not terminate cleanly '
                f'(leader_rc={proc.poll()}, outer_gone={_group_gone()}, '
                f'alive_helpers={still_alive_helpers}, bad_markers={bad_markers}); retaining {self.base}'
            )

    def tearDown(self):
        pass

    def write_open_ack_shim(self, path, expected_app=None):
        expected_bundle = str(Path(expected_app).resolve()) if expected_app is not None else str((self.apps / 'FluxMarkdown.app').resolve())
        path.write_text(
            '#!/bin/bash\n'
            'set -euo pipefail\n'
            'saw_W=0; saw_n=0; saw_g=0; ack_file=""; env_kv=""; target_app=""; saw_args=0\n'
            'forwarded=()\n'
            'while [ "$#" -gt 0 ]; do\n'
            '  if [ "$saw_args" -eq 1 ]; then forwarded+=("$1"); shift; continue; fi\n'
            '  case "$1" in\n'
            '    -W) saw_W=1; shift ;;\n'
            '    -n) saw_n=1; shift ;;\n'
            '    -g) saw_g=1; shift ;;\n'
            '    -o|--stdout) ack_file="$2"; shift 2 ;;\n'
            '    --env) env_kv="$2"; shift 2 ;;\n'
            '    --args) saw_args=1; shift ;;\n'
            '    -*) echo "unexpected open flag: $1" >&2; exit 64 ;;\n'
            '    *) target_app="$1"; shift ;;\n'
            '  esac\n'
            'done\n'
            f'expected_bundle="{expected_bundle}"\n'
            'if [ "$saw_W" -ne 1 ] || [ "$saw_n" -ne 1 ] || [ "$saw_g" -ne 1 ] || [ "$saw_args" -ne 1 ]; then\n'
            '  echo "open missing required -W -n -g --args flags" >&2; exit 65\n'
            'fi\n'
            'if [ -z "$ack_file" ] || [ "$target_app" != "$expected_bundle" ]; then\n'
            '  echo "open target mismatch: got=$target_app want=$expected_bundle" >&2; exit 66\n'
            'fi\n'
            'case "$env_kv" in\n'
            '  FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${env_kv#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;;\n'
            '  *) echo "open missing FLUX_REGISTER_ONLY_ACK_TOKEN env" >&2; exit 67 ;;\n'
            'esac\n'
            'if [ ! -x "$target_app/Contents/MacOS/FluxMarkdown" ]; then\n'
            '  echo "target host binary missing: $target_app" >&2; exit 68\n'
            'fi\n'
            'FLUX_REGISTER_ONLY_ACK_TOKEN="$ack_token" "$target_app/Contents/MacOS/FluxMarkdown" "${forwarded[@]}" > "$ack_file"\n'
        )
        path.chmod(0o755)

    def app(self, parent, marker, failure=False, mutate_prefs=False, delay=0.0,
            enter_signal=None, wait_release=None, with_nested_bundle=False):
        app = parent / 'FluxMarkdown.app'
        contents = app / 'Contents'
        (contents / 'MacOS').mkdir(parents=True)
        (contents / 'Resources').mkdir()
        if with_nested_bundle:
            appex = contents / 'PlugIns/MarkdownPreview.appex'
            xpc = appex / 'Contents/XPCServices/FluxMarkdownSearchLauncher.xpc'
            for sub, exe_name, bid, pkg in [
                (xpc, 'FluxMarkdownSearchLauncher', 'com.xykong.Markdown.SearchLauncher', 'XPC!'),
                (appex, 'MarkdownPreview', 'com.xykong.Markdown.QuickLook', 'XPC!'),
            ]:
                (sub / 'Contents/MacOS').mkdir(parents=True, exist_ok=True)
                (sub / 'Contents/Info.plist').write_bytes(plistlib.dumps({
                    'CFBundleIdentifier': bid,
                    'CFBundleExecutable': exe_name,
                    'CFBundlePackageType': pkg,
                    'CFBundleVersion': '1',
                    'CFBundleShortVersionString': '1.0.1',
                }))
                sub_exe = sub / 'Contents/MacOS' / exe_name
                sub_exe.write_text('#!/bin/sh\nexit 0\n')
                sub_exe.chmod(0o755)
                subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(sub)], check=True, capture_output=True)
        info = {
            'CFBundleIdentifier': 'com.xykong.Markdown',
            'CFBundleExecutable': 'FluxMarkdown',
            'CFBundlePackageType': 'APPL',
            'CFBundleVersion': '1',
            'CFBundleShortVersionString': '1.0.1',
        }
        (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
        (contents / 'Resources' / 'marker').write_text(marker)
        binary = contents / 'MacOS' / 'FluxMarkdown'
        mutate_cmd = (
            '/usr/bin/python3 - <<\'PY_MOCK_REPAIR\' || exit 71\n'
            'import json, os, pathlib, plistlib, subprocess, sys\n'
            'defaults = os.environ["FLUX_DEFAULTS_BIN"]\n'
            'domain = "com.apple.preferences.extensions.QuickLook"\n'
            'target = "com.xykong.Markdown.QuickLook"\n'
            'exp = subprocess.run([defaults, "export", domain, "-"], capture_output=True)\n'
            'pre = plistlib.loads(exp.stdout) if (exp.returncode == 0 and exp.stdout) else {}\n'
            'has_pre_order = "displayOrder" in pre and isinstance(pre["displayOrder"], list)\n'
            'pre_order = list(pre["displayOrder"]) if has_pre_order else []\n'
            'has_pre_flag = "userHasOrdered" in pre and isinstance(pre["userHasOrdered"], bool)\n'
            'pre_flag = bool(pre["userHasOrdered"]) if has_pre_flag else False\n'
            'new_order = [target] + [x for x in pre_order if x != target]\n'
            'ledger_path = os.environ.get("FLUX_QL_CHANGE_LEDGER")\n'
            'ledger = {\n'
            '    "hasPreDisplayOrder": has_pre_order,\n'
            '    "preDisplayOrder": pre_order if has_pre_order else None,\n'
            '    "wroteDisplayOrder": True,\n'
            '    "writtenDisplayOrder": new_order,\n'
            '    "hasPreUserHasOrdered": has_pre_flag,\n'
            '    "preUserHasOrdered": pre_flag if has_pre_flag else None,\n'
            '    "wroteUserHasOrdered": True,\n'
            '    "writtenUserHasOrdered": True,\n'
            '}\n'
            'if ledger_path and os.environ.get("FLUX_TEST_OMIT_LEDGER") != "1":\n'
            '    pathlib.Path(ledger_path).write_text(json.dumps(ledger), encoding="utf-8")\n'
            'subprocess.run([defaults, "write", domain, "displayOrder", "-array", *new_order], check=True)\n'
            'subprocess.run([defaults, "write", domain, "userHasOrdered", "-bool", "true"], check=True)\n'
            'PY_MOCK_REPAIR\n'
            'MID_ORDER=$("$FLUX_DEFAULTS_BIN" export com.apple.preferences.extensions.QuickLook - | /usr/bin/python3 -c "import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); print(d.get(\'displayOrder\'), d.get(\'userHasOrdered\'))") || exit 73\n'
            if mutate_prefs else 'MID_ORDER="none"\n'
        )
        signal_cmd = f'touch "{enter_signal}"\n' if enter_signal else ''
        wait_cmd = (
            f'_w=0; while [ ! -f "{wait_release}" ]; do sleep 0.05; _w=$((_w + 1)); '
            f'[ "$_w" -lt 200 ] || exit 97; done\n'
            if wait_release else ''
        )
        sleep_cmd = f'sleep {delay}\n' if delay > 0 else ''
        binary.write_text(
            '#!/bin/bash\n'
            'case "$1" in\n'
            '--default-md-roles)\n'
            '  if [ -n "${FLUX_TEST_EDITOR_STATE_FILE:-}" ] && [ -f "$FLUX_TEST_EDITOR_STATE_FILE" ]; then\n'
            '    /usr/bin/python3 -c \'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d if isinstance(d,dict) and d.get("format")=="role-handlers" else {"format":"role-handlers","schemaVersion":1,"roles":{k:{"all":v,"editor":v,"viewer":v} for k,v in d.items()}}))\' "$FLUX_TEST_EDITOR_STATE_FILE"\n'
            '  else\n'
            '    printf \'%s\' \'{"format":"role-handlers","schemaVersion":1,"roles":{"net.daringfireball.markdown":{"all":"com.example.Editor","editor":"com.example.Editor","viewer":"com.example.Editor"}}}\'\n'
            '  fi;;\n'
            '--default-md-state)\n'
            '  if [ -n "${FLUX_TEST_EDITOR_STATE_FILE:-}" ] && [ -f "$FLUX_TEST_EDITOR_STATE_FILE" ]; then\n'
            '    cat "$FLUX_TEST_EDITOR_STATE_FILE"\n'
            '  else\n'
            '    printf \'%s\' \'{"net.daringfireball.markdown":"com.example.Editor"}\'\n'
            '  fi;;\n'
            '--repair-quicklook)\n'
            f'{signal_cmd}'
            f'{wait_cmd}'
            f'{sleep_cmd}'
            f'{mutate_cmd}'
            'printf \'%s\\nMID=%s\\n\' "$*" "$MID_ORDER" > "$FLUX_TEST_RECEIPT"\n'
            f'exit {"42" if failure else "0"};;\n'
            '--reconcile-editor-state)\n'
            '  if [ "$#" -eq 3 ] && [ "$2" = "--" ] && [ -f "$3" ]; then exit 0; fi\n'
            '  [ "$#" -eq 2 ] && [ -f "$2" ] || exit 2\n'
            '  exit 0;;\n'
            '--register-only)\n'
            '  if [ "$#" -ne 1 ] || [ -z "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then exit 2; fi\n'
            '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
            '  exit 0;;\n'
            '*) exit 2;;\n'
            'esac\n'
        )
        binary.chmod(0o755)
        subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(app)], check=True, capture_output=True)
        return app

    def child_env(self, **overrides):
        """B31-43: Single sanitized child environment builder stripping ALL inherited FLUX_TEST_*
        hooks and installer overrides so a caller's environment can never write to an external
        barrier path or change installer behavior."""
        stripped_exact = {
            'FLUX_DEFAULTS_BIN',
            'FLUX_LSREGISTER_BIN',
            'FLUX_PLUGINKIT_BIN',
            'FLUX_REGISTER_ONLY_ACK_TOKEN',
            'FLUX_LOCK_CONTENTION_FILE',
            'FLUX_EDITOR_RECONCILE_BIN',
        }
        stripped_prefixes = (
            'FLUX_TEST_',
            'FLUX_QL_',
            'FLUX_INSTALL_',
        )
        env = {
            k: v for k, v in os.environ.items()
            if k not in stripped_exact and not k.startswith(stripped_prefixes)
        }
        env.update(
            FLUX_QL_USER_LOCK_FILE=str(self.ql_user_lock_file),
            FLUX_QL_USER_COMMIT_STATE_FILE=str(self.ql_user_commit_state_file),
            FLUX_QL_NATIVE_REPAIR_LOCK_FILE=str(self.base / 'QuickLookRepairGlobal.lock'),
            FLUX_QL_NATIVE_GUI_LEDGER_FILE=str(self.base / 'QuickLookRepairLedger.json'),
        )
        for k, v in overrides.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = str(v)
        return env

    def invoke(self, source, receipt_name='receipt', extra_env=None, timeout=30):
        env = self.child_env(
            FLUX_TEST_RECEIPT=str(self.base / receipt_name),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
            **(extra_env or {}),
        )
        cmd = ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(source), '--appdir', str(self.apps)]
        proc = subprocess.Popen(
            cmd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        try:
            out, err = proc.communicate(timeout=timeout)
        finally:
            self._terminate_process_group(proc)
        return subprocess.CompletedProcess(cmd, proc.returncode, out, err)

    def test_success_and_reinstall_preserve_editor_and_other_files(self):
        source = self.app(self.base / 'source', 'new')
        for _ in range(2):
            self.assertEqual(self.invoke(source).returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'new')
        self.assertIn('com.example.Editor', (self.base / 'receipt').read_text())
        self.assertEqual((self.apps / 'untouched.txt').read_text(), 'keep')

    def test_registration_failure_restores_existing_app_and_scoped_ql_keys_without_clobbering_unrelated_prefs(self):
        self.app(self.apps, 'old')
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        # Must fail specifically at repair exit 42 with a written repair receipt proving repair ran & mutated BOTH keys (P3-02)!
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        receipt = (self.base / 'receipt').read_text()
        self.assertIn('--repair-quicklook', receipt)
        self.assertIn("MID=['com.xykong.Markdown.QuickLook', 'com.other.QuickLook'] True", receipt)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False, 'userHasOrdered must be restored back from True to initial False')
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_fresh_domain_rollback_deletes_newly_added_keys_and_preserves_other_keys(self):
        self.prefs_file.write_bytes(plistlib.dumps({'unrelatedSetting': 'fresh-keep'}))
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        self.assertTrue((self.base / 'receipt').exists())
        self.assertFalse((self.apps / 'FluxMarkdown.app').exists())
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertNotIn('displayOrder', prefs)
        self.assertNotIn('userHasOrdered', prefs)
        self.assertEqual(prefs['unrelatedSetting'], 'fresh-keep')

    def test_absent_domain_succeeds_and_rolls_back_cleanly(self):
        self.prefs_file.unlink()
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertNotIn('displayOrder', prefs)
        self.assertNotIn('userHasOrdered', prefs)

    def test_failed_first_preferences_snapshot_aborts_before_mutating_app_or_deleting_user_prefs(self):
        self.app(self.apps, 'old')
        self.fail_first_export_flag.write_text('fail-once')
        source = self.app(self.base / 'source', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(source)
        self.assertNotEqual(res.returncode, 0)
        self.assertNotEqual(res.returncode, 42, 'Installer must abort BEFORE invoking repair when snapshot fails')
        self.assertFalse((self.base / 'receipt').exists(), 'Repair must not run after failed preference snapshot')
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False)
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_dev_installer_aborts_on_failed_first_preferences_snapshot_preserving_nonempty_prefs(self):
        self.app(self.apps, 'old')
        src = self.app(self.base / 'dev-src', 'new', with_nested_bundle=True)
        self.fail_first_export_flag.write_text('fail-once')
        env = self.child_env(
            PATH=self.safe_dev_path,
            FLUX_INSTALL_APPDIR=str(self.apps),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
        res = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
            cwd=ROOT, env=env, capture_output=True, text=True, timeout=30
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertFalse(self.fail_first_export_flag.exists(), 'One-shot snapshot failure flag must have been consumed')
        self.assertIn('Failed to snapshot Quick Look preferences', res.stderr)
        self.assertFalse(self.blocked_calls_log.exists(), 'No system integration commands may run after snapshot failure')
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False)
        self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_concurrent_installers_both_orderings_always_leave_good_installation_and_expected_prefs(self):
        for order in ('fail-then-good', 'good-then-fail'):
            with self.subTest(order=order):
                # Reset clean state for each ordering
                target = self.apps / 'FluxMarkdown.app'
                if target.exists():
                    subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                self.app(self.apps, 'initial')
                self.prefs_file.write_bytes(plistlib.dumps({
                    'unrelatedSetting': 'preserve-me',
                    'displayOrder': ['com.other.QuickLook'],
                    'userHasOrdered': False,
                }))

                entered = self.base / f'entered-{order}'
                release = self.base / f'release-{order}'
                if order == 'fail-then-good':
                    first_src = self.app(self.base / f's1-{order}', 'bad', failure=True, mutate_prefs=True,
                                         enter_signal=entered, wait_release=release)
                    second_src = self.app(self.base / f's2-{order}', 'good', failure=False, mutate_prefs=True)
                else:
                    first_src = self.app(self.base / f's1-{order}', 'good', failure=False, mutate_prefs=True,
                                         enter_signal=entered, wait_release=release)
                    second_src = self.app(self.base / f's2-{order}', 'bad', failure=True, mutate_prefs=True)

                contention = self.base / f'contended-{order}'
                with ThreadPoolExecutor(max_workers=2) as pool:
                    f1 = pool.submit(self.invoke, first_src, f'r1-{order}')
                    f2 = None
                    try:
                        deadline = time.time() + 10
                        while not entered.exists() and time.time() < deadline:
                            time.sleep(0.02)
                        self.assertTrue(entered.exists(), 'First installer did not enter locked repair section')
                        # Launch second installer and wait deterministically for it to observe lock contention (P3-06).
                        f2 = pool.submit(self.invoke, second_src, f'r2-{order}', {'FLUX_LOCK_CONTENTION_FILE': str(contention)})
                        c_deadline = time.time() + 10
                        while not contention.exists() and time.time() < c_deadline:
                            time.sleep(0.02)
                        self.assertTrue(contention.exists(), 'Second installer did not observe lock contention before release')
                    finally:
                        # Always write release before ThreadPoolExecutor.__exit__ waits for workers (B5-08).
                        release.write_text('go')
                    r1 = f1.result(timeout=30)
                    r2 = f2.result(timeout=30) if f2 is not None else None

                if order == 'fail-then-good':
                    self.assertEqual(r1.returncode, 42, r1.stderr)
                    self.assertEqual(r2.returncode, 0, r2.stderr)
                else:
                    self.assertEqual(r1.returncode, 0, r1.stderr)
                    self.assertEqual(r2.returncode, 42, r2.stderr)

                # In BOTH orderings, the ONLY successful install ('good') MUST win (never reverted to 'initial'!).
                self.assertTrue(target.is_dir())
                self.assertFalse((target / 'FluxMarkdown.app').exists())
                self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'good')
                prefs = plistlib.loads(self.prefs_file.read_bytes())
                self.assertEqual(prefs['displayOrder'], ['com.xykong.Markdown.QuickLook', 'com.other.QuickLook'])
                self.assertIs(prefs['userHasOrdered'], True)
                self.assertEqual(prefs['unrelatedSetting'], 'preserve-me')

    def test_killed_installer_and_legacy_empty_lock_dir_do_not_block_next_install(self):
        # 1. Pre-existing legacy empty .flux-install.lock dir from older installer must not wedge new installs.
        (self.apps / '.flux-install.lock').mkdir()
        # 2. SIGKILL an active installer while holding the OS flock; kernel must release it immediately.
        entered = self.base / 'kill-entered'
        never_release = self.base / 'never-release'
        hanging_src = self.app(self.base / 'src-hang', 'hang', enter_signal=entered, wait_release=never_release)
        env = self.child_env(
            FLUX_TEST_RECEIPT=str(self.base / 'receipt-kill'),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
        )
        # B22-69: Keep release & bounded shutdown of the separately grouped surviving worker inside
        # an outer try/finally so any earlier assertion failure never strands the worker while
        # teardown deletes its temporary directory; also assert the exact ownership conflict!
        proc = subprocess.Popen(
            ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(hanging_src), '--appdir', str(self.apps)],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True
        )
        owner_marker = self.apps / '.flux-install.unresolved-owner'
        try:
            try:
                deadline = time.time() + 10
                while not entered.exists() and time.time() < deadline:
                    time.sleep(0.02)
                self.assertTrue(entered.exists())
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=5)
                if proc.stdout:
                    proc.stdout.close()
                if proc.stderr:
                    proc.stderr.close()

            # B13-04 & B22-69: Because the first installer was SIGKILLed while its detached repair
            # worker was still alive in its own process group, the pre-exec ownership marker MUST
            # block an overlapping second install with an explicit ownership-conflict diagnostic and
            # ZERO second-run writes!
            good_src = self.app(self.base / 'src-after-kill', 'recovered')
            blocked = self.invoke(good_src, extra_env={'FLUX_INSTALL_LOCK_TIMEOUT': '0.5'})
            self.assertNotEqual(blocked.returncode, 0, 'Overlapping install must block while SIGKILL-orphaned worker is still active')
            self.assertRegex(
                blocked.stderr,
                r'(?i)(still running|unresolved|ownership marker|active helper|timed out waiting for)',
                f'Expected explicit ownership-conflict error message, got: {blocked.stderr!r}',
            )
            marker_file = self.apps / 'FluxMarkdown.app/Contents/Resources/marker'
            if marker_file.exists():
                self.assertNotEqual(marker_file.read_text(), 'recovered', 'Blocked second install must not write target bundle')

            # Release the surviving worker so its process group exits cleanly; next install must now
            # retire the ownership marker and succeed immediately!
            never_release.write_text('release', encoding='utf-8')
            res = self.invoke(good_src, extra_env={'FLUX_INSTALL_LOCK_TIMEOUT': '5'})
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'recovered')
            self.assertFalse(owner_marker.exists())
        finally:
            try:
                never_release.write_text('release', encoding='utf-8')
            except OSError:
                pass
            h_pgids, bad = self._collect_fixture_helper_pgids()
            alive = self._terminate_pgids(h_pgids, term_grace=1.5, kill_grace=2.0) if h_pgids else []
            if alive or bad:
                self._retain_temp_dir = True
                raise RuntimeError(f'Detached helper group did not quiesce (alive={alive}, bad={bad}); retaining {self.base}')
            if owner_marker.is_file():
                try:
                    raw_pgid = owner_marker.read_text(encoding='utf-8').strip()
                    if raw_pgid.isdigit() and int(raw_pgid) > 0:
                        pgid = int(raw_pgid)
                        dl = time.monotonic() + 3.0
                        while time.monotonic() < dl:
                            try:
                                os.killpg(pgid, 0)
                                time.sleep(0.02)
                            except ProcessLookupError:
                                break
                except OSError:
                    pass

    def test_failed_fresh_install_leaves_no_application(self):
        source = self.app(self.base / 'source', 'new', True)
        res = self.invoke(source)
        self.assertEqual(res.returncode, 42)
        self.assertFalse((self.apps / 'FluxMarkdown.app').exists())
        self.assertIn('incomplete installation removed', res.stderr)
        self.assertNotIn('previous application restored', res.stderr)

    def test_invalid_source_cannot_replace_existing_application(self):
        self.app(self.apps, 'old')
        self.assertNotEqual(self.invoke(self.base / 'missing.app').returncode, 0)
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'old')

    # MARK: - P1-01 & B5-07: SIGHUP/SIGINT/SIGTERM at all swap / placement / preference boundaries

    def test_signals_at_all_three_boundaries_restores_previous_app_for_both_installers(self):
        signal_cases = [
            ('HUP', signal.SIGHUP),
            ('INT', signal.SIGINT),
            ('TERM', signal.SIGTERM),
        ]
        for sig_name, sig_num in signal_cases:
            for installer in ('vendor', 'dev'):
                for boundary in ('after-move-old', 'after-place-new', 'during-prefs'):
                    with self.subTest(signal=sig_name, installer=installer, boundary=boundary):
                        target = self.apps / 'FluxMarkdown.app'
                        if target.exists() or target.is_symlink():
                            subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                        txn_p = self.apps / '.flux-install.txn.json'
                        if txn_p.exists() or txn_p.is_symlink():
                            txn_p.unlink()
                        for stale in list(self.apps.glob('.flux-*install.*')):
                            subprocess.run(['/bin/rm', '-rf', str(stale)], check=True)
                        self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                        self.prefs_file.write_bytes(plistlib.dumps({
                            'unrelatedSetting': 'preserve-me',
                            'displayOrder': ['com.other.QuickLook'],
                            'userHasOrdered': False,
                        }))

                        sig_dir = self.base / f'sig-{sig_name}-{installer}-{boundary}'
                        sig_dir.mkdir(exist_ok=True)
                        fired_flag = sig_dir / ('fired-prefs' if boundary == 'during-prefs' else 'fired')
                        lsregister_used = self.noop_shim
                        pid_file = sig_dir / 'installer.pid'
                        if boundary == 'after-move-old':
                            # B31-09 replaced plain `mv` with atomic RENAME_EXCL; trigger signal
                            # via the explicit narrow post-backup-move hook.
                            pass
                        elif boundary == 'after-place-new' and installer == 'dev':
                            # Atomic renameatx_np replaces mv for placement (P2-01), so fire immediately after placement at lsregister.
                            # Target the actual saved installer PID (NOT $PPID, which is the Perl command supervisor — B12-45).
                            ls_shim = sig_dir / 'lsregister-sig'
                            ls_shim.write_text(
                                f'#!/bin/bash\n'
                                f'if [ ! -f "{fired_flag}" ]; then\n'
                                f'  i=0\n'
                                f'  while [ ! -s "{pid_file}" ] && [ "$i" -lt 100 ]; do sleep 0.02; i=$((i+1)); done\n'
                                f'  target_pid=$(cat "{pid_file}" 2>/dev/null || true)\n'
                                f'  if [ -n "$target_pid" ]; then\n'
                                f'    touch "{fired_flag}"\n'
                                f'    kill -{sig_name} "$target_pid"\n'
                                f'    sleep 0.2\n'
                                f'  fi\n'
                                f'fi\n'
                                f'exit 0\n'
                            )
                            ls_shim.chmod(0o755)
                            lsregister_used = ls_shim

                        for tool in ('qlmanage', 'duti'):
                            t = sig_dir / tool
                            t.write_text('#!/bin/bash\nexit 0\n')
                            t.chmod(0o755)
                        self.write_open_ack_shim(sig_dir / 'open')

                        defaults_used = self.defaults_shim
                        if boundary == 'during-prefs':
                            term_defaults = sig_dir / 'defaults'
                            term_defaults.write_text(
                                f'#!/usr/bin/env python3\n'
                                f'import os, pathlib, signal, subprocess, sys\n'
                                f'res = subprocess.run([{str(self.defaults_shim)!r}] + sys.argv[1:])\n'
                                f'fired = pathlib.Path({str(fired_flag)!r})\n'
                                f'if res.returncode == 0 and len(sys.argv) > 3 and sys.argv[1] == "write" and sys.argv[3] == "displayOrder" and not fired.exists():\n'
                                f'    fired.write_text("1")\n'
                                f'    os.kill(int(pathlib.Path({str(pid_file)!r}).read_text().strip()), {int(sig_num)})\n'
                                f'sys.exit(res.returncode)\n'
                            )
                            term_defaults.chmod(0o755)
                            defaults_used = term_defaults

                        src = self.app(
                            self.base / f'src-{sig_name}-{installer}-{boundary}',
                            'new',
                            mutate_prefs=(boundary != 'after-place-new'),
                            with_nested_bundle=(installer == 'dev'),
                        )
                        if boundary == 'after-place-new' and installer == 'vendor':
                            # Fire signal against the actual saved installer PID (not the Perl command supervisor $PPID — B12-10, B12-45).
                            bin_path = src / 'Contents/MacOS/FluxMarkdown'
                            bin_path.write_text(
                                f'#!/bin/bash\n'
                                f'case "$1" in\n'
                                f'--default-md-state) printf \'%s\' \'{{"net.daringfireball.markdown":"com.example.Editor"}}\';;\n'
                                f'--reconcile-editor-state) [ "$#" -eq 2 ] && [ -f "$2" ] && exit 0 || exit 2;;\n'
                                f'--repair-quicklook)\n'
                                f'  if [ ! -f "{fired_flag}" ]; then\n'
                                f'    i=0\n'
                                f'    while [ ! -s "{pid_file}" ] && [ "$i" -lt 100 ]; do sleep 0.02; i=$((i+1)); done\n'
                                f'    target_pid=$(cat "{pid_file}" 2>/dev/null || true)\n'
                                f'    if [ -n "$target_pid" ]; then\n'
                                f'      touch "{fired_flag}"\n'
                                f'      kill -{sig_name} "$target_pid"\n'
                                f'    fi\n'
                                f'  fi\n'
                                f'  sleep 0.2\n'
                                f'  exit 0;;\n'
                                f'*) exit 2;;\n'
                                f'esac\n'
                            )
                            bin_path.chmod(0o755)
                            subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', str(src)], check=True, capture_output=True)
                        env = self.child_env(
                            PATH=f'{sig_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
                            FLUX_TEST_RECEIPT=str(sig_dir / 'receipt'),
                            FLUX_INSTALL_APPDIR=str(self.apps),
                            FLUX_DEFAULTS_BIN=str(defaults_used),
                            FLUX_LSREGISTER_BIN=str(lsregister_used),
                            FLUX_PLUGINKIT_BIN=str(self.pluginkit_shim),
                        )
                        if boundary == 'after-move-old':
                            env['FLUX_TEST_DISABLE_RENAME_SWAP'] = '1'
                            env['FLUX_TEST_SIGNAL_AFTER_BACKUP_MOVE'] = sig_name
                            env['FLUX_TEST_SIGNAL_AFTER_BACKUP_FIRED_FILE'] = str(fired_flag)
                        cmd = (
                            ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(self.apps)]
                            if installer == 'vendor'
                            else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                        )
                        proc = subprocess.Popen(
                            cmd,
                            cwd=ROOT,
                            env=env,
                            stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE,
                            text=True,
                            start_new_session=True,
                        )
                        try:
                            pid_tmp = sig_dir / 'installer.pid.tmp'
                            pid_tmp.write_text(str(proc.pid))
                            pid_tmp.replace(pid_file)
                            out, err = proc.communicate(timeout=45)
                        finally:
                            self._terminate_process_group(proc)
                        # Require the exact signal boundary to have fired AND exact 128 + sig exit code (B5-07)!
                        self.assertTrue(fired_flag.exists(), f'{sig_name}/{installer}/{boundary} never reached signal boundary! rc={proc.returncode} err={err}')
                        self.assertEqual(proc.returncode, 128 + int(sig_num), f'{sig_name}/{installer}/{boundary} expected {128 + int(sig_num)}, got {proc.returncode}: {out}{err}')
                        self.assertTrue(target.is_dir(), f'{sig_name}/{installer}/{boundary} deleted target without restoring old app! stderr={err}')
                        self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'old', f'{sig_name}/{installer}/{boundary} did not restore old app')
                        prefs = plistlib.loads(self.prefs_file.read_bytes())
                        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
                        self.assertIs(prefs['userHasOrdered'], False)

    # MARK: - P2-01: Concurrent non-locked writer recreating target fails atomically without nesting

    def test_p2_01_concurrent_target_recreation_fails_without_nesting_for_both_installers(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer):
                target = self.apps / 'FluxMarkdown.app'
                if target.exists() or target.is_symlink():
                    subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                txn_p = self.apps / '.flux-install.txn.json'
                if txn_p.exists() or txn_p.is_symlink():
                    txn_p.unlink()
                for stale in list(self.apps.glob('.flux-*install.*')):
                    subprocess.run(['/bin/rm', '-rf', str(stale)], check=True)
                self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                concurrent_src = self.app(self.base / f'concurrent-{installer}', 'concurrent', with_nested_bundle=(installer == 'dev'))
                intended_src = self.app(self.base / f'intended-{installer}', 'intended', with_nested_bundle=(installer == 'dev'))

                shim_dir = self.base / f'p201-shims-{installer}'
                shim_dir.mkdir(exist_ok=True)
                for tool in ('qlmanage', 'duti'):
                    t = shim_dir / tool
                    t.write_text('#!/bin/bash\nexit 0\n')
                    t.chmod(0o755)
                self.write_open_ack_shim(shim_dir / 'open')

                env = self.child_env(
                    PATH=f'{shim_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
                    FLUX_TEST_DISABLE_RENAME_SWAP='1',
                    FLUX_TEST_CONCURRENT_TARGET_SRC=str(concurrent_src),
                    FLUX_TEST_RECEIPT=str(shim_dir / 'receipt'),
                    FLUX_INSTALL_APPDIR=str(self.apps),
                    FLUX_DEFAULTS_BIN=str(self.defaults_shim),
                    FLUX_LSREGISTER_BIN=str(self.noop_shim),
                    FLUX_PLUGINKIT_BIN=str(self.noop_shim),
                )
                cmd = (
                    ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(intended_src), '--appdir', str(self.apps)]
                    if installer == 'vendor'
                    else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(intended_src)]
                )
                res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=30)
                self.assertNotEqual(res.returncode, 0, f'{installer} must fail atomically when target is recreated')
                self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'concurrent')
                self.assertFalse((target / 'FluxMarkdown.app').exists(), f'{installer} must NEVER nest FluxMarkdown.app/FluxMarkdown.app')
                self.assertFalse((shim_dir / 'receipt').exists(), f'{installer} must NOT invoke repair on concurrent bundle')

    # MARK: - P2-01: Dev installer partial Quick Look write failure rolls back immediately

    def test_dev_installer_rolls_back_partial_ql_preference_write(self):
        self.app(self.apps, 'old', with_nested_bundle=True)
        src = self.app(self.base / 'dev-partial-src', 'new', with_nested_bundle=True)
        tool_dir = self.base / 'dev-partial-tools'
        tool_dir.mkdir()
        for tool in ('qlmanage', 'duti'):
            s = tool_dir / tool
            s.write_text('#!/bin/bash\nexit 0\n')
            s.chmod(0o755)
        self.write_open_ack_shim(tool_dir / 'open')
        # Fail ONLY the write of userHasOrdered=true with exit 17 after displayOrder succeeds!
        fail_flag = tool_dir / 'fail-user-ordered'
        fail_flag.write_text('1')
        calls_log = tool_dir / 'defaults-calls.jsonl'
        partial_defaults = tool_dir / 'defaults'
        partial_defaults.write_text(
            f'#!/usr/bin/env python3\n'
            f'import json, pathlib, subprocess, sys\n'
            f'ff = pathlib.Path({str(fail_flag)!r})\n'
            f'log = pathlib.Path({str(calls_log)!r})\n'
            f'args = sys.argv[1:]\n'
            f'if len(args) > 4 and args[0] == "write" and args[2] == "userHasOrdered" and args[4] == "true" and ff.exists():\n'
            f'    ff.unlink()\n'
            f'    with log.open("a", encoding="utf-8") as fh:\n'
            f'        fh.write(json.dumps({{"args": args, "rc": 17}}) + "\\n")\n'
            f'    sys.stderr.write("Simulated partial userHasOrdered write error\\n")\n'
            f'    sys.exit(17)\n'
            f'res = subprocess.run([{str(self.defaults_shim)!r}] + args)\n'
            f'with log.open("a", encoding="utf-8") as fh:\n'
            f'    fh.write(json.dumps({{"args": args, "rc": res.returncode}}) + "\\n")\n'
            f'sys.exit(res.returncode)\n'
        )
        partial_defaults.chmod(0o755)
        env = self.child_env(
            PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
            FLUX_INSTALL_APPDIR=str(self.apps),
            FLUX_DEFAULTS_BIN=str(partial_defaults),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.pluginkit_shim),
        )
        res = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
            cwd=ROOT, env=env, capture_output=True, text=True, timeout=30
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn('could not be confirmed', res.stdout)
        # Verify the injected failure sentinel was actually consumed AND ordered writes/rollback ran (B9-50).
        self.assertFalse(fail_flag.exists(), 'Injected userHasOrdered write failure sentinel was never consumed')
        recorded = [json.loads(line) for line in calls_log.read_text(encoding='utf-8').splitlines() if line.strip()]
        write_calls = [c for c in recorded if c['args'] and c['args'][0] == 'write']
        self.assertGreaterEqual(len(write_calls), 3, f'Expected displayOrder write, failed userHasOrdered write, and rollback write: {write_calls}')
        first_order_idx = next((i for i, c in enumerate(write_calls) if len(c['args']) >= 5 and c['args'][2] == 'displayOrder' and 'com.xykong.Markdown.QuickLook' in c['args'] and c['rc'] == 0), None)
        self.assertIsNotNone(first_order_idx, f'Initial displayOrder write did not succeed: {write_calls}')
        fail_flag_idx = next((i for i, c in enumerate(write_calls) if i > first_order_idx and len(c['args']) >= 5 and c['args'][2] == 'userHasOrdered' and c['args'][4] == 'true' and c['rc'] == 17), None)
        self.assertIsNotNone(fail_flag_idx, f'Injected userHasOrdered rc=17 did not occur after displayOrder write: {write_calls}')
        rollback_idx = next((i for i, c in enumerate(write_calls) if i > fail_flag_idx and len(c['args']) >= 5 and c['args'][2] == 'displayOrder' and c['args'][4:] == ['com.other.QuickLook'] and c['rc'] == 0), None)
        self.assertIsNotNone(rollback_idx, f'Rollback displayOrder write did not occur after rc=17: {write_calls}')
        # displayOrder MUST be restored back to ['com.other.QuickLook'] (not left half-written)!
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
        self.assertIs(prefs['userHasOrdered'], False)

    # MARK: - P2-02: Lossy Quick Look preference types rejected before modifying app or preferences

    def test_both_installers_reject_non_lossless_ql_preference_types_before_swapping(self):
        bad_payloads = [
            ('string-order', {'displayOrder': 'legacy', 'userHasOrdered': False}),
            ('mixed-array', {'displayOrder': ['other', 17], 'userHasOrdered': False}),
            ('int-bool', {'displayOrder': ['other'], 'userHasOrdered': 1}),
        ]
        for label, payload in bad_payloads:
            for installer in ('vendor', 'dev'):
                with self.subTest(label=label, installer=installer):
                    target = self.apps / 'FluxMarkdown.app'
                    if target.exists():
                        subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                    self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                    self.prefs_file.write_bytes(plistlib.dumps(payload))
                    src = self.app(self.base / f'lossy-{label}-{installer}', 'new', failure=True, mutate_prefs=True, with_nested_bundle=(installer == 'dev'))
                    if installer == 'vendor':
                        res = self.invoke(src, f'receipt-{label}')
                        self.assertFalse((self.base / f'receipt-{label}').exists(), 'Vendor repair must not run after lossy snapshot rejection')
                    else:
                        if self.blocked_calls_log.exists():
                            self.blocked_calls_log.unlink()
                        env = dict(
                            os.environ,
                            PATH=self.safe_dev_path,
                            FLUX_INSTALL_APPDIR=str(self.apps),
                            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
                            FLUX_LSREGISTER_BIN=str(self.noop_shim),
                            FLUX_PLUGINKIT_BIN=str(self.noop_shim),
                        )
                        res = subprocess.run(
                            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
                            cwd=ROOT, env=env, capture_output=True, text=True, timeout=30
                        )
                        self.assertFalse(self.blocked_calls_log.exists(), f'Dev installer must not call system tools on lossy snapshot ({label})')
                    self.assertNotEqual(res.returncode, 0, f'{installer}/{label} must reject non-lossless snapshot')
                    self.assertTrue(
                        'refusing lossy' in res.stderr.lower() or 'not a strict' in res.stderr.lower() or 'not a boolean' in res.stderr.lower() or 'failed to snapshot' in res.stderr.lower(),
                        f'Expected explicit rejection reason in stderr for {installer}/{label}: {res.stderr}'
                    )
                    self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'old')
                    self.assertEqual(plistlib.loads(self.prefs_file.read_bytes()), payload, f'{installer}/{label} clobbered original prefs')

    # MARK: - B5-01 (P1): Cleanup rm failure never aborts preference rollback, backup reporting, or primary exit code

    def test_cleanup_rm_failure_still_restores_prefs_reports_backup_and_preserves_primary_exit(self):
        for installer in ('vendor', 'dev'):
            with self.subTest(installer=installer):
                target = self.apps / 'FluxMarkdown.app'
                if target.exists() or target.is_symlink():
                    subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                txn_p = self.apps / '.flux-install.txn.json'
                if txn_p.exists() or txn_p.is_symlink():
                    txn_p.unlink()
                for stale in list(self.apps.glob('.flux-*install.*')):
                    subprocess.run(['/bin/rm', '-rf', str(stale)], check=True)
                self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                self.prefs_file.write_bytes(plistlib.dumps({
                    'unrelatedSetting': 'preserve-me',
                    'displayOrder': ['com.other.QuickLook'],
                    'userHasOrdered': False,
                }))
                tool_dir = self.base / f'b501-{installer}'
                tool_dir.mkdir(exist_ok=True)
                # Failing `rm` shim returning 17 ONLY when removing failed staged rollback bundle
                # (either rollback-target.app on fallback volumes or swapped-out previous.app after RENAME_SWAP)!
                rm_shim = tool_dir / 'rm'
                rm_shim.write_text(
                    f'#!/bin/bash\n'
                    f'for arg in "$@"; do\n'
                    f'  if [ "$arg" = "{target}" ] || [[ "$arg" == */rollback-target.app ]] || [[ "$arg" == */previous.app ]]; then\n'
                    f'    printf "Simulated rm failure\\n" >&2\n'
                    f'    exit 17\n'
                    f'  fi\n'
                    f'done\n'
                    f'exec /bin/rm "$@"\n'
                )
                rm_shim.chmod(0o755)
                for tool in ('qlmanage', 'duti'):
                    s = tool_dir / tool
                    s.write_text('#!/bin/bash\nexit 0\n')
                    s.chmod(0o755)
                # For dev installer, fail Step 6 `open` with exit 42 AFTER Quick Look prefs were mutated!
                open_shim = tool_dir / 'open'
                open_shim.write_text('#!/bin/bash\nexit 42\n')
                open_shim.chmod(0o755)

                src = self.app(
                    self.base / f'src-b501-{installer}',
                    'new',
                    failure=True,
                    mutate_prefs=True,
                    with_nested_bundle=(installer == 'dev'),
                )
                for mode_name, disable_swap in (('swap', '0'), ('fallback', '1')):
                    if target.exists() or target.is_symlink():
                        subprocess.run(['/bin/rm', '-rf', str(target)], check=True)
                    self.app(self.apps, 'old', with_nested_bundle=(installer == 'dev'))
                    self.prefs_file.write_bytes(plistlib.dumps({
                        'unrelatedSetting': 'preserve-me',
                        'displayOrder': ['com.other.QuickLook'],
                        'userHasOrdered': False,
                    }))
                    env = self.child_env(
                        PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
                        FLUX_TEST_DISABLE_RENAME_SWAP=disable_swap,
                        FLUX_TEST_RECEIPT=str(tool_dir / 'receipt'),
                        FLUX_INSTALL_APPDIR=str(self.apps),
                        FLUX_DEFAULTS_BIN=str(self.defaults_shim),
                        FLUX_LSREGISTER_BIN=str(self.noop_shim),
                        FLUX_PLUGINKIT_BIN=str(self.pluginkit_shim),
                    )
                    cmd = (
                        ['/bin/bash', str(ROOT / 'scripts/install-flux-markdown.sh'), '--source', str(src), '--appdir', str(self.apps)]
                        if installer == 'vendor'
                        else ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)]
                    )
                    res = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, timeout=30)
                    # Primary exit code (42) must be preserved (NOT replaced by rm's 17)!
                    self.assertEqual(res.returncode, 42, f'{installer}/{mode_name} lost primary exit code: rc={res.returncode} err={res.stderr}')
                    # Quick Look preferences MUST still be rolled back!
                    prefs = plistlib.loads(self.prefs_file.read_bytes())
                    self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook'])
                    self.assertIs(prefs['userHasOrdered'], False)
                    # B15-02: Even when deleting the failed staged bundle fails, the prior working app
                    # MUST STILL be restored at `target` (never left missing!) and stage dir retained!
                    self.assertEqual((target / 'Contents/Resources/marker').read_text(), 'old', f'{installer}/{mode_name} must restore old app even when rm fails')
                    stage_dirs = list(self.apps.glob('.flux-*install.*'))
                    # R42 F-07: Swap rollback retains displaced current app at rollback-target.app
                    # until editor reconciliation completes.
                    expected_leftover = 'rollback-target.app'
                    self.assertIn(expected_leftover, res.stderr, f'{installer}/{mode_name}: expected leftover warning on stderr: {res.stderr}')
                    self.assertTrue(any((d / expected_leftover).is_dir() for d in stage_dirs), f'Unremovable {expected_leftover} not retained for {installer}/{mode_name}')
                    for d in stage_dirs:
                        subprocess.run(['/bin/rm', '-rf', str(d)], check=True)

    # MARK: - B5-02: Interrupting dev installer post-commit duti does not roll back committed app

    def test_dev_installer_sigint_during_post_commit_duti_keeps_committed_app(self):
        self.app(self.apps, 'old', with_nested_bundle=True)
        src = self.app(self.base / 'b502-src', 'new', with_nested_bundle=True)
        tool_dir = self.base / 'b502-tools'
        tool_dir.mkdir()
        for tool in ('qlmanage',):
            s = tool_dir / tool
            s.write_text('#!/bin/bash\nexit 0\n')
            s.chmod(0o755)
        self.write_open_ack_shim(tool_dir / 'open')
        duti_log = tool_dir / 'duti.log'
        pid_file = tool_dir / 'installer.pid'
        duti_shim = tool_dir / 'duti'
        duti_shim.write_text(
            f'#!/bin/bash\n'
            f'printf "%s\\n" "$*" >> "{duti_log}"\n'
            f'kill -INT "$(cat "{pid_file}")"\n'
            f'exit 0\n'
        )
        duti_shim.chmod(0o755)
        env = self.child_env(
            PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
            FLUX_INSTALL_APPDIR=str(self.apps),
            FLUX_DEFAULTS_BIN=str(self.defaults_shim),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.pluginkit_shim),
        )
        proc = subprocess.Popen(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), '--set-default-editor', 'Release', 'true', 'release', str(src)],
            cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            start_new_session=True,
        )
        try:
            pid_file.write_text(str(proc.pid))
            out, err = proc.communicate(timeout=20)
        finally:
            self._terminate_process_group(proc)
        self.assertEqual(proc.returncode, 128 + int(signal.SIGINT), out + err)
        self.assertTrue(duti_log.exists())
        # App was already committed BEFORE duti ran, so it stays 'new' instead of rolling back while leaving a dangling handler!
        self.assertEqual((self.apps / 'FluxMarkdown.app/Contents/Resources/marker').read_text(), 'new')

    # MARK: - B5-03: Dev installer failed second read never overwrites concurrent Quick Look change

    def test_dev_installer_failed_second_export_preserves_concurrent_ql_preferences(self):
        self.app(self.apps, 'old', with_nested_bundle=True)
        src = self.app(self.base / 'b503-src', 'new', with_nested_bundle=True)
        tool_dir = self.base / 'b503-tools'
        tool_dir.mkdir()
        for tool in ('qlmanage', 'duti'):
            s = tool_dir / tool
            s.write_text('#!/bin/bash\nexit 0\n')
            s.chmod(0o755)
        self.write_open_ack_shim(tool_dir / 'open')
        counter_file = tool_dir / 'export-count'
        concurrent_defaults = tool_dir / 'defaults'
        concurrent_defaults.write_text(
            f'#!/usr/bin/env python3\n'
            f'import pathlib, plistlib, subprocess, sys\n'
            f'store = pathlib.Path({str(self.prefs_file)!r})\n'
            f'cnt = pathlib.Path({str(counter_file)!r})\n'
            f'if len(sys.argv) > 1 and sys.argv[1] == "export":\n'
            f'    n = int(cnt.read_text()) if cnt.exists() else 0\n'
            f'    n += 1\n'
            f'    cnt.write_text(str(n))\n'
            f'    if n == 2:\n'
            f'        # Simulate concurrent system update to displayOrder AND failed second read!\n'
            f'        data = plistlib.loads(store.read_bytes())\n'
            f'        data["displayOrder"] = ["com.concurrent.QuickLook"]\n'
            f'        store.write_bytes(plistlib.dumps(data))\n'
            f'        sys.stderr.write("Simulated transient read error before write\\n")\n'
            f'        sys.exit(1)\n'
            f'res = subprocess.run([{str(self.defaults_shim)!r}] + sys.argv[1:])\n'
            f'sys.exit(res.returncode)\n'
        )
        concurrent_defaults.chmod(0o755)
        env = self.child_env(
            PATH=f'{tool_dir}:/usr/bin:/bin:/usr/sbin:/sbin',
            FLUX_INSTALL_APPDIR=str(self.apps),
            FLUX_DEFAULTS_BIN=str(concurrent_defaults),
            FLUX_LSREGISTER_BIN=str(self.noop_shim),
            FLUX_PLUGINKIT_BIN=str(self.pluginkit_shim),
        )
        res = subprocess.run(
            ['/bin/bash', str(ROOT / 'scripts/install.sh'), 'Release', 'true', 'release', str(src)],
            cwd=ROOT, env=env, capture_output=True, text=True, timeout=30
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.concurrent.QuickLook'], 'Pre-write read failure must NOT overwrite concurrent system displayOrder!')

    # MARK: - B5-04: Vendor installer preserves trailing LF in displayOrder strings on rollback

    def test_vendor_installer_preserves_trailing_lf_in_display_order_rollback(self):
        self.app(self.apps, 'old')
        self.prefs_file.write_bytes(plistlib.dumps({
            'unrelatedSetting': 'preserve-me',
            'displayOrder': ['com.other.QuickLook\n'],
            'userHasOrdered': False,
        }))
        src = self.app(self.base / 'b504-src', 'new', failure=True, mutate_prefs=True)
        res = self.invoke(src, 'receipt-b504')
        self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
        prefs = plistlib.loads(self.prefs_file.read_bytes())
        self.assertEqual(prefs['displayOrder'], ['com.other.QuickLook\n'])
        self.assertNotIn('did not match snapshot', res.stderr)

    # MARK: - B5-05: Vendor installer snapshots default editor AFTER acquiring lock

    def test_vendor_installer_snapshots_editor_state_after_acquiring_lock(self):
        import fcntl
        editor_file = self.base / 'editor-state.json'
        editor_file.write_text('{"net.daringfireball.markdown":"com.example.Old"}')
        contention = self.base / 'b505-contended'
        src = self.app(self.base / 'b505-src', 'new')
        lock_path = self.apps / '.flux-install.flock'

        with open(lock_path, 'a+') as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            with ThreadPoolExecutor(max_workers=1) as pool:
                fut = pool.submit(
                    self.invoke,
                    src,
                    'receipt-b505',
                    {
                        'FLUX_TEST_EDITOR_STATE_FILE': str(editor_file),
                        'FLUX_LOCK_CONTENTION_FILE': str(contention),
                    },
                )
                try:
                    deadline = time.time() + 10
                    while not contention.exists() and time.time() < deadline:
                        time.sleep(0.02)
                    self.assertTrue(contention.exists(), 'Installer did not contend on lock')
                    # Change default editor WHILE installer is waiting on the lock!
                    editor_file.write_text('{"net.daringfireball.markdown":"com.example.Current"}')
                finally:
                    fcntl.flock(lf.fileno(), fcntl.LOCK_UN)
                res = fut.result(timeout=30)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        receipt = (self.base / 'receipt-b505').read_text()
        self.assertIn('com.example.Current', receipt, f'Expected post-lock editor state Current, got: {receipt}')
        self.assertNotIn('com.example.Old', receipt)

    # MARK: - P3-01: Lock timeout prints visible error message on stderr (not silenced by exec 9>&- 2>/dev/null)

    def test_lock_timeout_prints_visible_error_to_stderr(self):
        import fcntl
        lock_path = self.apps / '.flux-install.flock'
        with open(lock_path, 'a+') as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                src = self.app(self.base / 'lock-timeout-src', 'new')
                res = self.invoke(src, extra_env={'FLUX_INSTALL_LOCK_TIMEOUT': '0'})
                self.assertNotEqual(res.returncode, 0)
                self.assertIn('Timed out waiting for concurrent FluxMarkdown installer lock', res.stderr)
            finally:
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)


    # MARK: - B31-43: Inherited FLUX_TEST_* hooks in caller env cannot write to external barrier files

    def test_inherited_flux_test_barrier_hook_is_stripped_during_rollback(self):
        barrier = self.base / 'external-barrier.txt'
        barrier.write_text('untouched-sentinel', encoding='utf-8')
        prev = os.environ.get('FLUX_TEST_ROLLBACK_SWAP_READY_FILE')
        os.environ['FLUX_TEST_ROLLBACK_SWAP_READY_FILE'] = str(barrier)
        try:
            self.app(self.apps, 'old')
            source = self.app(self.base / 'source-b43', 'new', failure=True, mutate_prefs=True)
            res = self.invoke(source, 'receipt-b43')
            self.assertEqual(res.returncode, 42, res.stdout + res.stderr)
            self.assertEqual(barrier.read_text(encoding='utf-8'), 'untouched-sentinel')
        finally:
            if prev is None:
                os.environ.pop('FLUX_TEST_ROLLBACK_SWAP_READY_FILE', None)
            else:
                os.environ['FLUX_TEST_ROLLBACK_SWAP_READY_FILE'] = prev


if __name__ == '__main__':
    unittest.main()
