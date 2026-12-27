#!/usr/bin/env python3
"""Isolated regression tests for Round 39 Wave R39-4 (Build, Scripts, Installers, Benchmarks & Docs: F-01..F-16).

Compatible with both Homebrew Python 3.12+ and Apple system /usr/bin/python3 (3.9).
Never mutates live preferences, live /Applications, live Git repos, or remote services.
"""
from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation

# RFC 8032 §7.1 Test Vector 2 (1-byte message 0x72)
RFC8032_V2_MSG = bytes.fromhex("72")
RFC8032_V2_PUB = bytes.fromhex("3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")
RFC8032_V2_SIG = bytes.fromhex(
    "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
    "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"
)


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _install_full_defaults_shim(tmp: Path, env: dict[str, str], initial: dict | None = None) -> Path:
    """Install a defaults shim handling BOTH `export <dom> -` and `export <dom> <filepath>`."""
    plist_file = tmp / "ql-prefs-full.plist"
    plist_file.write_bytes(plistlib.dumps(initial if initial is not None else {
        "displayOrder": ["com.other.QuickLook"],
        "userHasOrdered": False,
    }))
    shim = _make_exec(
        tmp / "defaults-full",
        "#!/usr/bin/env python3\n"
        "import pathlib, plistlib, sys\n"
        f"store = pathlib.Path({str(plist_file)!r})\n"
        "args = sys.argv[1:]\n"
        "cmd = args[0] if args else ''\n"
        "if cmd == 'domains':\n"
        "    print('com.apple.preferences.extensions.QuickLook' if store.exists() else '')\n"
        "    sys.exit(0)\n"
        "if cmd == 'export':\n"
        "    if not store.exists(): sys.exit(1)\n"
        "    data = store.read_bytes()\n"
        "    if args[2] == '-': sys.stdout.buffer.write(data)\n"
        "    else: pathlib.Path(args[2]).write_bytes(data)\n"
        "    sys.exit(0)\n"
        "if cmd == 'write':\n"
        "    d = plistlib.loads(store.read_bytes()) if store.exists() else {}\n"
        "    k, kind = args[2], args[3]\n"
        "    if kind == '-bool': d[k] = args[4].lower() in ('true', '1', 'yes')\n"
        "    elif kind == '-array': d[k] = args[4:]\n"
        "    store.write_bytes(plistlib.dumps(d))\n"
        "    sys.exit(0)\n"
        "if cmd == 'delete':\n"
        "    d = plistlib.loads(store.read_bytes()) if store.exists() else {}\n"
        "    d.pop(args[2], None)\n"
        "    store.write_bytes(plistlib.dumps(d))\n"
        "    sys.exit(0)\n"
        "sys.exit(0)\n",
    )
    env["FLUX_DEFAULTS_BIN"] = str(shim)
    return plist_file


def _make_signed_app(app_path: Path, *, version: str = "1.99.999", exe_body: str | None = None) -> Path:
    macos = app_path / "Contents" / "MacOS"
    appex = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    appex_macos = appex / "Contents" / "MacOS"
    xpc = appex / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc"
    xpc_macos = xpc / "Contents" / "MacOS"
    for d in (macos, appex_macos, xpc_macos):
        d.mkdir(parents=True, exist_ok=True)
    default_exe = (
        "#!/bin/sh\n"
        'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
        "  exit 0\n"
        "fi\n"
        'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
        'if [ "$1" = "--repair-quicklook" ]; then exit 0; fi\n'
        "exit 0\n"
    )
    _make_exec(macos / "FluxMarkdown", exe_body if exe_body is not None else default_exe)
    _make_exec(appex_macos / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_exec(xpc_macos / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    build = version.split(".")[-1]
    for bundle, bid, exe_name in (
        (app_path, "com.xykong.Markdown", "FluxMarkdown"),
        (appex, "com.xykong.Markdown.QuickLook", "MarkdownPreview"),
        (xpc, "com.xykong.Markdown.SearchLauncher", "FluxMarkdownSearchLauncher"),
    ):
        (bundle / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bid,
            "CFBundleExecutable": exe_name,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "LSMinimumSystemVersion": "11.0",
        }))
    for target in (xpc, appex, app_path):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(target)], check=True, capture_output=True)
    return app_path


class Round39ScriptsHardeningTests(unittest.TestCase):

    # ------------------------------------------------------------------
    # F-01 (P1): Vendor upgrades clean native ql-changes.json.lock, leave
    # zero stage/journal behind, allow subsequent dev install, and still
    # retain unrelated user files + journal on status 2!
    # ------------------------------------------------------------------
    def test_f01_vendor_upgrade_cleans_ledger_lock_and_allows_dev_install(self):
        vendor_txt = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertNotIn("python3", vendor_txt.lower(), "Vendor installer must contain ZERO python3 references")

        r36 = _load_module("r36_f01", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        with tempfile.TemporaryDirectory(prefix="flux-r39-f01-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            _install_full_defaults_shim(tmp, env)
            # Helper creates ql-changes.json AND leaves ql-changes.json.lock behind (like Swift lock)!
            helper_body = (
                "#!/bin/sh\n"
                'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
                '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
                "  exit 0\n"
                "fi\n"
                'if [ "$1" = "--default-md-state" ]; then echo "{}"; exit 0; fi\n'
                'if [ "$1" = "--repair-quicklook" ]; then\n'
                '  if [ -n "${FLUX_QL_CHANGE_LEDGER:-}" ]; then\n'
                '    printf \'%s\\n\' \'{"schemaVersion":2,"transactionState":"committed","editorsRestored":true}\' > "$FLUX_QL_CHANGE_LEDGER"\n'
                '    : > "${FLUX_QL_CHANGE_LEDGER}.lock"\n'
                "  fi\n"
                "  exit 0\n"
                "fi\n"
                "exit 0\n"
            )
            src1 = _make_signed_app(tmp / "src1" / "FluxMarkdown.app", version="1.66.971", exe_body=helper_body)
            src2 = _make_signed_app(tmp / "src2" / "FluxMarkdown.app", version="1.66.972", exe_body=helper_body)
            src3 = _make_signed_app(tmp / "src3" / "FluxMarkdown.app", version="1.66.973", exe_body=helper_body)

            # Seed initial install, then run TWO successive vendor upgrades!
            for idx, src in enumerate((src1, src2, src3), start=1):
                r_v = subprocess.run(
                    ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src), "--appdir", str(app_dir)],
                    cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
                )
                self.assertEqual(r_v.returncode, 0, f"F-01 upgrade #{idx} failed:\n{r_v.stdout}\n{r_v.stderr}")
                stages = [p for p in app_dir.glob(".flux-install.*") if p.is_dir()]
                self.assertEqual(stages, [], f"F-01 upgrade #{idx} left staging dirs behind: {stages}")
                self.assertFalse((app_dir / ".flux-install.txn.json").exists(), f"F-01 upgrade #{idx} left txn journal behind")

            # Subsequent dev install in the exact same directory MUST succeed cleanly!
            r_dev = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src3)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_dev.returncode, 0, f"F-01 dev install after vendor upgrades failed:\n{r_dev.stdout}\n{r_dev.stderr}")

            # Negative control: unrelated file alongside previous.app in a committed vendor stage dir
            # prevents deletion AND keeps txn journal so previous.app is never orphaned!
            stray_stage = app_dir / ".flux-install.stray01"
            stray_stage.mkdir()
            stray_prev = _make_signed_app(stray_stage / "previous.app", version="1.66.970")
            (stray_stage / "user-precious.txt").write_text("KEEP", encoding="utf-8")
            st_stage = os.stat(stray_stage)
            st_prev = os.stat(stray_prev)
            st_target = os.stat(app_dir / "FluxMarkdown.app")
            (app_dir / ".flux-install.txn.json").write_text(json.dumps({
                "schema_version": 2,
                "phase": "committed",
                "writer": "vendor",
                "user_uid": str(os.getuid()),
                "stage_dir": str(stray_stage),
                "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                "target": str(app_dir / "FluxMarkdown.app"),
                "staged": str(stray_stage / "FluxMarkdown.app"),
                "staged_id": f"{st_target.st_dev}:{st_target.st_ino}",
                "initial_target_state": "present",
                "backup": str(stray_prev),
                "backup_id": f"{st_prev.st_dev}:{st_prev.st_ino}",
                "ql_work_dir": str(stray_stage),
                "ql_change_ledger": "",
                "ql_base_commit_seq": 0,
                "tx_id": "tx-stray",
            }), encoding="utf-8")
            r_stray = subprocess.run(
                ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src3), "--appdir", str(app_dir)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_stray.returncode, 0, "F-01: unrelated entry with previous.app in committed stage must block journal retirement")
            self.assertEqual((stray_stage / "user-precious.txt").read_text(encoding="utf-8"), "KEEP")
            self.assertTrue((app_dir / ".flux-install.txn.json").exists(), "F-01: committed journal must remain retained when previous.app cannot be cleaned")

    # ------------------------------------------------------------------
    # F-02 (P1): Failed editor restore during vendor rollback persists
    # editors_pending and retries exactly once before retiring txn!
    # ------------------------------------------------------------------
    def test_f02_failed_editor_restore_persists_retry_until_readback_succeeds(self):
        r36 = _load_module("r36_f02", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        with tempfile.TemporaryDirectory(prefix="flux-r39-f02-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            _install_full_defaults_shim(tmp, env)
            attempts_file = tmp / "reconcile-attempts.log"
            handler_state = tmp / "handler.state"
            handler_state.write_text("com.xykong.Markdown", encoding="utf-8")

            helper_body = (
                "#!/bin/bash\n"
                f'ATTEMPTS={json.dumps(str(attempts_file))}\n'
                f'STATE={json.dumps(str(handler_state))}\n'
                'if [ "$1" = "--reconcile-editor-state" ]; then\n'
                '  n=0; [ -f "$ATTEMPTS" ] && n=$(wc -l < "$ATTEMPTS" | tr -d " ")\n'
                '  echo "attempt-$((n+1))" >> "$ATTEMPTS"\n'
                '  if [ "$n" -eq 0 ]; then\n'
                '    exit 1\n'
                '  fi\n'
                '  printf "com.example.OtherEditor" > "$STATE"\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "--default-md-state" ]; then echo \'{"md":"com.example.OtherEditor"}\'; exit 0; fi\n'
                'if [ "$1" = "--repair-quicklook" ]; then exit 0; fi\n'
                'exit 0\n'
            )
            src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app", exe_body=helper_body)
            stage_dir = app_dir / ".flux-install.f02stage"
            stage_dir.mkdir()
            rb_slot = stage_dir / "FluxMarkdown.app"
            shutil.copytree(src_app, rb_slot)
            st_stage = os.stat(stage_dir)
            st_rb = os.stat(rb_slot)
            ledger_file = stage_dir / "ql-changes.json"
            ledger_file.write_text(json.dumps({
                "schemaVersion": 2,
                "transactionID": "tx-f02",
                "transactionState": "active",
                "editorsRestored": False,
                "preEditors": {"md": "com.example.OtherEditor"},
                "hasPreDisplayOrder": False,
                "hasPreUserHasOrdered": False,
                "wroteDisplayOrder": False,
                "displayOrderIntent": False,
                "wroteUserHasOrdered": False,
                "userHasOrderedIntent": False,
                "priorPluginElection": "enabled",
                "wrotePluginElection": False,
                "pluginElectionRollbackState": "not-needed",
            }), encoding="utf-8")
            # Seed interrupted repair_in_progress rollback journal (bundle already removed on fresh install,
            # prefs/election no-ops, editor restore still pending via ledger).
            (app_dir / ".flux-install.txn.json").write_text(json.dumps({
                "schema_version": 2,
                "phase": "rollback",
                "writer": "vendor",
                "user_uid": str(os.getuid()),
                "target": str(app_dir / "FluxMarkdown.app"),
                "stage_dir": str(stage_dir),
                "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                "initial_target_state": "absent",
                "backup": str(stage_dir / "previous.app"),
                "backup_id": "",
                "rollback_slot": str(rb_slot),
                "staged": str(rb_slot),
                "staged_id": f"{st_rb.st_dev}:{st_rb.st_ino}",
                "bundle_pending": False,
                "reregister_pending": False,
                "ql_prefs_pending": False,
                "ql_election_pending": False,
                "repair_in_progress": True,
                "editors_pending": False,
                "ql_work_dir": str(stage_dir),
                "ql_change_ledger": str(ledger_file),
                "ql_base_commit_seq": 0,
            }), encoding="utf-8")

            # Restart #1: --reconcile-editor-state fails once -> replay MUST fail, persist editors_pending=true, and keep rollback slot!
            r1 = subprocess.run(
                ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r1.returncode, 0, "F-02: first replay with failing editor restore must fail")
            self.assertTrue((app_dir / ".flux-install.txn.json").exists(), "F-02: txn must remain until editor restore succeeds")
            txn1 = json.loads((app_dir / ".flux-install.txn.json").read_text(encoding="utf-8"))
            self.assertIs(txn1.get("editors_pending"), True, f"F-02: editors_pending must be persisted as true: {txn1}")
            self.assertTrue(rb_slot.exists(), "F-02: rollback helper bundle must be retained for retry")
            self.assertEqual(handler_state.read_text(encoding="utf-8"), "com.xykong.Markdown")

            # Restart #2: --reconcile-editor-state retries ONCE more, succeeds, restores third-party editor, and completes install!
            r2 = subprocess.run(
                ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r2.returncode, 0, f"F-02: second restart must recover and install:\n{r2.stdout}\n{r2.stderr}")
            self.assertEqual(handler_state.read_text(encoding="utf-8"), "com.example.OtherEditor")
            self.assertEqual(attempts_file.read_text(encoding="utf-8").splitlines(), ["attempt-1", "attempt-2"])
            self.assertFalse((app_dir / ".flux-install.txn.json").exists())

    # ------------------------------------------------------------------
    # F-03 (P1): Valid pre-intent schema-2 ledger (unknown/unknown/wrote=false)
    # requires zero election work across vendor replay & both GUI importers,
    # while pending election intent still performs verified rollback!
    # ------------------------------------------------------------------
    def test_f03_pre_intent_schema2_ledger_handled_without_blocking_and_pending_still_rolls_back(self):
        r36 = _load_module("r36_f03", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        pre_intent_ledger = {
            "schemaVersion": 2,
            "transactionID": "tx-f03-pre",
            "transactionState": "active",
            "editorsRestored": False,
            "preEditors": {},
            "hasPreDisplayOrder": False,
            "hasPreUserHasOrdered": False,
            "wroteDisplayOrder": False,
            "displayOrderIntent": False,
            "wroteUserHasOrdered": False,
            "userHasOrderedIntent": False,
            "priorPluginElection": "unknown",
            "wrotePluginElection": False,
            "pluginElectionRollbackState": "unknown",
        }

        # 1. Both dev and vendor native GUI ledger importers accept pre-intent snapshot with ZERO pluginkit -e mutations!
        for installer in ("dev", "vendor"):
            with self.subTest(phase="gui-importer", installer=installer):
                with tempfile.TemporaryDirectory(prefix="flux-r39-f03-gui-") as d:
                    tmp = Path(d)
                    env, _, app_dir = r36._install_stub_env(tmp)
                    _install_full_defaults_shim(tmp, env)
                    src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app")
                    ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])
                    ledger.write_text(json.dumps(pre_intent_ledger), encoding="utf-8")

                    pk_log = tmp / "pk-calls.log"
                    appex_path = app_dir / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
                    pk_shim = _make_exec(
                        tmp / "pluginkit",
                        "#!/bin/sh\n"
                        f'printf "%s\\n" "$*" >> {json.dumps(str(pk_log))}\n'
                        'if [ "$1" = "-m" ]; then\n'
                        f'  printf "+    com.xykong.Markdown.QuickLook(1.99.999)    Path = %s\\n" {json.dumps(str(appex_path))}\n'
                        "fi\n"
                        "exit 0\n",
                    )
                    env["FLUX_PLUGINKIT_BIN"] = str(pk_shim)

                    cmd = (
                        ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)]
                        if installer == "dev"
                        else ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)]
                    )
                    r = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45)
                    self.assertEqual(r.returncode, 0, f"F-03 ({installer}) rejected valid pre-intent baseline:\n{r.stdout}\n{r.stderr}")
                    self.assertFalse(ledger.exists(), f"F-03 ({installer}): pre-intent baseline must retire cleanly")

                    # Negative control: unknown rollback state with wrotePluginElection=true MUST fail closed!
                    bad_ledger = dict(pre_intent_ledger, wrotePluginElection=True)
                    ledger.write_text(json.dumps(bad_ledger), encoding="utf-8")
                    r_bad = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45)
                    self.assertNotEqual(r_bad.returncode, 0, f"F-03 ({installer}) must reject unknown+wrotePluginElection=true")
                    self.assertTrue(ledger.exists())

        # 2. Vendor interrupted repair_in_progress replay of pre-intent snapshot succeeds with ZERO election rollback mutations!
        with tempfile.TemporaryDirectory(prefix="flux-r39-f03-vendor-replay-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            _install_full_defaults_shim(tmp, env)
            src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app")
            stage_dir = app_dir / ".flux-install.f03pre"
            stage_dir.mkdir()
            rb_slot = stage_dir / "FluxMarkdown.app"
            shutil.copytree(src_app, rb_slot)
            st_stage = os.stat(stage_dir)
            st_rb = os.stat(rb_slot)
            ledger_file = stage_dir / "ql-changes.json"
            ledger_file.write_text(json.dumps(pre_intent_ledger), encoding="utf-8")
            (app_dir / ".flux-install.txn.json").write_text(json.dumps({
                "schema_version": 2,
                "phase": "rollback",
                "writer": "vendor",
                "user_uid": str(os.getuid()),
                "target": str(app_dir / "FluxMarkdown.app"),
                "stage_dir": str(stage_dir),
                "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                "initial_target_state": "absent",
                "backup": str(stage_dir / "previous.app"),
                "backup_id": "",
                "rollback_slot": str(rb_slot),
                "staged": str(rb_slot),
                "staged_id": f"{st_rb.st_dev}:{st_rb.st_ino}",
                "bundle_pending": False,
                "reregister_pending": False,
                "ql_prefs_pending": False,
                "ql_election_pending": False,
                "repair_in_progress": True,
                "editors_pending": False,
                "ql_work_dir": str(stage_dir),
                "ql_change_ledger": str(ledger_file),
                "ql_base_commit_seq": 0,
            }), encoding="utf-8")
            pk_log = tmp / "pk-replay.log"
            pk_shim = _make_exec(
                tmp / "pluginkit",
                "#!/bin/sh\n"
                f'printf "%s\\n" "$*" >> {json.dumps(str(pk_log))}\n'
                'if [ "$1" = "-m" ]; then\n'
                f'  printf "+    com.xykong.Markdown.QuickLook(1.99.999)    Path = %s\\n" {json.dumps(str(app_dir / "FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"))}\n'
                "fi\n"
                "exit 0\n",
            )
            env["FLUX_PLUGINKIT_BIN"] = str(pk_shim)
            r_pre = subprocess.run(
                ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_pre.returncode, 0, f"F-03 vendor replay failed on pre-intent snapshot:\n{r_pre.stdout}\n{r_pre.stderr}")
            calls = pk_log.read_text(encoding="utf-8") if pk_log.exists() else ""
            self.assertNotIn("-e ignore", calls)
            self.assertNotIn("-e default", calls)

    # ------------------------------------------------------------------
    # F-04 (P2): Both installers reject contradictory writtenUserHasOrdered=false
    # and missing/empty writtenDisplayOrder on schema-2 with ZERO writes!
    # ------------------------------------------------------------------
    def test_f04_installers_reject_contradictory_schema2_write_evidence(self):
        r36 = _load_module("r36_f04", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        cases = {
            "contradictory-writtenUserHasOrdered-false": {
                "schemaVersion": 2,
                "transactionID": "tx-f04-flag",
                "transactionState": "active",
                "editorsRestored": True,
                "hasPreDisplayOrder": False,
                "hasPreUserHasOrdered": True,
                "preUserHasOrdered": False,
                "wroteDisplayOrder": False,
                "displayOrderIntent": False,
                "wroteUserHasOrdered": True,
                "userHasOrderedIntent": True,
                "writtenUserHasOrdered": False,
                "priorPluginElection": "enabled",
                "wrotePluginElection": False,
                "pluginElectionRollbackState": "not-needed",
            },
            "missing-writtenDisplayOrder": {
                "schemaVersion": 2,
                "transactionID": "tx-f04-missing-order",
                "transactionState": "active",
                "editorsRestored": True,
                "hasPreDisplayOrder": True,
                "preDisplayOrder": ["com.other.QL"],
                "hasPreUserHasOrdered": False,
                "wroteDisplayOrder": True,
                "displayOrderIntent": True,
                "wroteUserHasOrdered": False,
                "userHasOrderedIntent": False,
                "priorPluginElection": "enabled",
                "wrotePluginElection": False,
                "pluginElectionRollbackState": "not-needed",
            },
            "empty-writtenDisplayOrder": {
                "schemaVersion": 2,
                "transactionID": "tx-f04-empty-order",
                "transactionState": "active",
                "editorsRestored": True,
                "hasPreDisplayOrder": True,
                "preDisplayOrder": ["com.other.QL"],
                "hasPreUserHasOrdered": False,
                "wroteDisplayOrder": True,
                "displayOrderIntent": True,
                "writtenDisplayOrder": [],
                "wroteUserHasOrdered": False,
                "userHasOrderedIntent": False,
                "priorPluginElection": "enabled",
                "wrotePluginElection": False,
                "pluginElectionRollbackState": "not-needed",
            },
        }
        for installer in ("dev", "vendor"):
            for case_name, ledger_obj in cases.items():
                with self.subTest(installer=installer, case=case_name):
                    with tempfile.TemporaryDirectory(prefix="flux-r39-f04-") as d:
                        tmp = Path(d)
                        env, _, app_dir = r36._install_stub_env(tmp)
                        src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app")
                        ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])
                        raw_before = json.dumps(ledger_obj)
                        ledger.write_text(raw_before, encoding="utf-8")

                        mut_log = tmp / "defaults-mut.log"
                        live_plist = tmp / "live.plist"
                        live_plist.write_bytes(plistlib.dumps({
                            "userHasOrdered": True,
                            "displayOrder": ["com.xykong.Markdown.QuickLook", "com.other.QL"],
                        }))
                        defaults_shim = _make_exec(
                            tmp / "defaults",
                            "#!/usr/bin/env python3\n"
                            "import pathlib, sys\n"
                            f"store = pathlib.Path({str(live_plist)!r})\n"
                            f"log = pathlib.Path({str(mut_log)!r})\n"
                            "args = sys.argv[1:]\n"
                            "cmd = args[0] if args else ''\n"
                            "if cmd == 'domains': print('com.apple.preferences.extensions.QuickLook'); sys.exit(0)\n"
                            "if cmd == 'export':\n"
                            "    data = store.read_bytes()\n"
                            "    if args[2] == '-': sys.stdout.buffer.write(data)\n"
                            "    else: pathlib.Path(args[2]).write_bytes(data)\n"
                            "    sys.exit(0)\n"
                            "with log.open('a', encoding='utf-8') as fh: fh.write(' '.join(args) + '\\n')\n"
                            "sys.exit(0)\n",
                        )
                        env["FLUX_DEFAULTS_BIN"] = str(defaults_shim)
                        cmd = (
                            ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)]
                            if installer == "dev"
                            else ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)]
                        )
                        res = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45)
                        self.assertNotEqual(res.returncode, 0, f"F-04 ({installer}/{case_name}) must fail closed")
                        self.assertFalse(mut_log.exists(), f"F-04 ({installer}/{case_name}) must perform ZERO defaults writes")
                        self.assertEqual(ledger.read_text(encoding="utf-8"), raw_before)

    # ------------------------------------------------------------------
    # F-05 (P2): Partially reconciled GUI repair checkpoints cleared pref
    # intent so retrying after a transient PluginKit failure NEVER replays
    # the preference write over a newer user choice!
    # ------------------------------------------------------------------
    def test_f05_partial_gui_recovery_checkpoints_prefs_so_retry_preserves_new_user_choice(self):
        r36 = _load_module("r36_f05", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        for installer in ("dev", "vendor"):
            with self.subTest(installer=installer):
                with tempfile.TemporaryDirectory(prefix="flux-r39-f05-") as d:
                    tmp = Path(d)
                    env, _, app_dir = r36._install_stub_env(tmp)
                    src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app")
                    appex_path = app_dir / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
                    ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])
                    ledger.write_text(json.dumps({
                        "schemaVersion": 2,
                        "transactionID": "tx-f05-ckpt",
                        "transactionState": "active",
                        "editorsRestored": True,
                        "hasPreDisplayOrder": False,
                        "hasPreUserHasOrdered": True,
                        "preUserHasOrdered": False,
                        "wroteDisplayOrder": False,
                        "displayOrderIntent": False,
                        "wroteUserHasOrdered": True,
                        "userHasOrderedIntent": True,
                        "writtenUserHasOrdered": True,
                        "priorPluginElection": "default",
                        "wrotePluginElection": True,
                        "pluginElectionRollbackState": "pending",
                        "expectedExtensionPath": str(appex_path),
                    }), encoding="utf-8")

                    live_plist = tmp / "ql-prefs.plist"
                    live_plist.write_bytes(plistlib.dumps({"userHasOrdered": True}))
                    flag_writes_log = tmp / "flag-writes.log"
                    defaults_shim = _make_exec(
                        tmp / "defaults",
                        "#!/usr/bin/env python3\n"
                        "import pathlib, plistlib, sys\n"
                        f"store = pathlib.Path({str(live_plist)!r})\n"
                        f"log = pathlib.Path({str(flag_writes_log)!r})\n"
                        "args = sys.argv[1:]\n"
                        "cmd = args[0] if args else ''\n"
                        "if cmd == 'domains': print('com.apple.preferences.extensions.QuickLook'); sys.exit(0)\n"
                        "if cmd == 'export':\n"
                        "    data = store.read_bytes()\n"
                        "    if args[2] == '-': sys.stdout.buffer.write(data)\n"
                        "    else: pathlib.Path(args[2]).write_bytes(data)\n"
                        "    sys.exit(0)\n"
                        "if cmd == 'write':\n"
                        "    d = plistlib.loads(store.read_bytes())\n"
                        "    k, kind = args[2], args[3]\n"
                        "    if kind == '-bool':\n"
                        "        val = args[4].lower() in ('true', '1', 'yes')\n"
                        "        d[k] = val\n"
                        "        if k == 'userHasOrdered' and not val:\n"
                        "            with log.open('a', encoding='utf-8') as fh: fh.write('write-false\\n')\n"
                        "    elif kind == '-array':\n"
                        "        d[k] = args[4:]\n"
                        "    store.write_bytes(plistlib.dumps(d))\n"
                        "    sys.exit(0)\n"
                        "sys.exit(0)\n",
                    )
                    env["FLUX_DEFAULTS_BIN"] = str(defaults_shim)

                    # Attempt 1: pluginkit query fails right after userHasOrdered=false is verified!
                    fail_pk_flag = tmp / "fail-pk"
                    fail_pk_flag.write_text("1", encoding="utf-8")
                    pk_state = tmp / "pk.state"
                    pk_state.write_text("+", encoding="utf-8")
                    pk_shim = _make_exec(
                        tmp / "pluginkit",
                        "#!/usr/bin/env python3\n"
                        "import pathlib, sys\n"
                        f"fail = pathlib.Path({str(fail_pk_flag)!r})\n"
                        f"st = pathlib.Path({str(pk_state)!r})\n"
                        f"appex = {str(appex_path)!r}\n"
                        "args = sys.argv[1:]\n"
                        "if fail.exists() and '-m' in args:\n"
                        "    sys.stderr.write('transient pluginkit failure\\n')\n"
                        "    sys.exit(1)\n"
                        "if '-e' in args:\n"
                        "    mode = args[args.index('-e') + 1]\n"
                        "    st.write_text('+' if mode == 'use' else ('' if mode == 'default' else '-'), encoding='utf-8')\n"
                        "    sys.exit(0)\n"
                        "if '-m' in args:\n"
                        "    prefix = st.read_text(encoding='utf-8').strip()\n"
                        "    lead = (prefix + '    ') if prefix else '     '\n"
                        "    print(f'{lead}com.xykong.Markdown.QuickLook(1.99.999)    Path = {appex}')\n"
                        "    sys.exit(0)\n"
                        "sys.exit(0)\n",
                    )
                    env["FLUX_PLUGINKIT_BIN"] = str(pk_shim)

                    cmd = (
                        ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)]
                        if installer == "dev"
                        else ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)]
                    )
                    r1 = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45)
                    self.assertNotEqual(r1.returncode, 0, f"F-05 ({installer}) attempt 1 must fail on pluginkit error")
                    self.assertTrue(ledger.exists(), f"F-05 ({installer}) ledger must remain after pluginkit failure")
                    ckpt = json.loads(ledger.read_text(encoding="utf-8"))
                    self.assertIs(ckpt.get("wroteUserHasOrdered"), False, f"F-05 ({installer}) must checkpoint wroteUserHasOrdered=false")
                    self.assertIs(ckpt.get("userHasOrderedIntent"), False, f"F-05 ({installer}) must checkpoint userHasOrderedIntent=false")
                    self.assertEqual(flag_writes_log.read_text(encoding="utf-8").splitlines(), ["write-false"])

                    # Between attempts: user sets a new custom order (userHasOrdered=True), and pluginkit recovers!
                    live_plist.write_bytes(plistlib.dumps({"userHasOrdered": True}))
                    fail_pk_flag.unlink()

                    r2 = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45)
                    self.assertEqual(r2.returncode, 0, f"F-05 ({installer}) attempt 2 failed:\n{r2.stdout}\n{r2.stderr}")
                    self.assertFalse(ledger.exists(), f"F-05 ({installer}) ledger must retire after attempt 2")
                    # Exactly ONE write-false across BOTH attempts (user's newer choice was NOT clobbered)!
                    self.assertEqual(flag_writes_log.read_text(encoding="utf-8").splitlines(), ["write-false"])

    # ------------------------------------------------------------------
    # F-06 (P2): Relocated disabled extension is NOT misclassified as absent!
    # ------------------------------------------------------------------
    def test_f06_relocated_disabled_extension_not_misclassified_as_absent(self):
        r36 = _load_module("r36_f06", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        for installer in ("dev", "vendor"):
            for scenario in ("relocated-disabled", "multiple-unrelated", "truly-absent"):
                with self.subTest(installer=installer, scenario=scenario):
                    with tempfile.TemporaryDirectory(prefix="flux-r39-f06-") as d:
                        tmp = Path(d)
                        env, _, app_dir = r36._install_stub_env(tmp)
                        _install_full_defaults_shim(tmp, env)
                        src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app")
                        old_appex = tmp / "OldLocation" / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
                        moved_appex = tmp / "MovedLocation" / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
                        target_appex = app_dir / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
                        ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])
                        ledger.write_text(json.dumps({
                            "schemaVersion": 2,
                            "transactionID": f"tx-f06-{scenario}",
                            "transactionState": "active",
                            "editorsRestored": True,
                            "hasPreDisplayOrder": False,
                            "hasPreUserHasOrdered": False,
                            "wroteDisplayOrder": False,
                            "displayOrderIntent": False,
                            "wroteUserHasOrdered": False,
                            "userHasOrderedIntent": False,
                            "priorPluginElection": "absent",
                            "wrotePluginElection": True,
                            "pluginElectionRollbackState": "pending",
                            "expectedExtensionPath": str(old_appex),
                        }), encoding="utf-8")

                        pk_mode_file = tmp / "pk-enabled.flag"
                        if scenario == "relocated-disabled":
                            rows_code = f"print('-    com.xykong.Markdown.QuickLook(1.99.999)    Path = {moved_appex}')"
                        elif scenario == "multiple-unrelated":
                            rows_code = (
                                f"print('     com.xykong.Markdown.QuickLook(1.99.999)    Path = {moved_appex}')\n"
                                f"print('     com.xykong.Markdown.QuickLook(1.99.999)    Path = {tmp}/Other/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')"
                            )
                        else:
                            rows_code = (
                                f"if enabled.exists(): print('+    com.xykong.Markdown.QuickLook(1.99.999)    Path = {target_appex}')"
                            )

                        pk_shim = _make_exec(
                            tmp / "pluginkit",
                            "#!/usr/bin/env python3\n"
                            "import pathlib, sys\n"
                            f"enabled = pathlib.Path({str(pk_mode_file)!r})\n"
                            "args = sys.argv[1:]\n"
                            "if '-e' in args:\n"
                            "    if args[args.index('-e') + 1] == 'use': enabled.write_text('1')\n"
                            "    sys.exit(0)\n"
                            "if '-m' in args:\n"
                            f"    {rows_code.replace(chr(10), chr(10) + '    ')}\n"
                            "    sys.exit(0)\n"
                            "sys.exit(0)\n",
                        )
                        env["FLUX_PLUGINKIT_BIN"] = str(pk_shim)
                        cmd = (
                            ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)]
                            if installer == "dev"
                            else ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)]
                        )
                        res = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45)
                        if scenario == "truly-absent":
                            self.assertEqual(res.returncode, 0, f"F-06 ({installer}/{scenario}) failed:\n{res.stdout}\n{res.stderr}")
                            self.assertFalse(ledger.exists())
                        else:
                            self.assertNotEqual(res.returncode, 0, f"F-06 ({installer}/{scenario}) must NOT auto-retire!")
                            self.assertTrue(ledger.exists(), f"F-06 ({installer}/{scenario}) ledger must remain open")

    # ------------------------------------------------------------------
    # F-07 (P2): Dev installer persists editor baseline before lsregister,
    # restores takeovers, preserves concurrent switches, recovers on rollback,
    # and does NOT falsely claim verified preservation when unconfirmed!
    # ------------------------------------------------------------------
    def test_f07_dev_installer_reconciles_editor_takeover_concurrent_switch_and_rollback(self):
        r36 = _load_module("r36_f07", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        def run_dev_case(mode: str):
            with tempfile.TemporaryDirectory(prefix=f"flux-r39-f07-{mode}-") as d:
                tmp = Path(d)
                env, _, app_dir = r36._install_stub_env(tmp)
                src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app")
                editor_state = tmp / "editor-handler.txt"
                editor_state.write_text("com.example.EditorA", encoding="utf-8")

                # Role-aware native helper shim implementing --default-md-state and --reconcile-editor-state!
                helper = _make_exec(
                    tmp / "editor-helper",
                    "#!/usr/bin/env python3\n"
                    "import json, pathlib, sys\n"
                    f"sf = pathlib.Path({str(editor_state)!r})\n"
                    "args = sys.argv[1:]\n"
                    "if args == ['--default-md-state']:\n"
                    "    cur = sf.read_text(encoding='utf-8').strip()\n"
                    "    print(json.dumps({'preEditorRoles': {'net.daringfireball.markdown': {'all': cur}}}))\n"
                    "    sys.exit(0)\n"
                    "if len(args) == 2 and args[0] == '--reconcile-editor-state':\n"
                    "    base = json.loads(pathlib.Path(args[1]).read_text(encoding='utf-8'))\n"
                    "    prior = base['preEditorRoles']['net.daringfireball.markdown']['all']\n"
                    "    cur = sf.read_text(encoding='utf-8').strip()\n"
                    "    if cur.lower() == 'com.xykong.markdown':\n"
                    "        sf.write_text(prior, encoding='utf-8')\n"
                    "    sys.exit(0)\n"
                    "sys.exit(1)\n",
                )
                # lsregister shim simulates either FluxMarkdown takeover or concurrent third-party switch!
                if mode in ("takeover", "rollback"):
                    ls_body = f"#!/bin/sh\nprintf 'com.xykong.Markdown' > {json.dumps(str(editor_state))}\nexit 0\n"
                elif mode == "concurrent-switch":
                    ls_body = f"#!/bin/sh\nprintf 'com.example.EditorB' > {json.dumps(str(editor_state))}\nexit 0\n"
                else:
                    ls_body = "#!/bin/sh\nexit 0\n"
                env["FLUX_LSREGISTER_BIN"] = str(_make_exec(tmp / "lsregister", ls_body))

                if mode != "unverifiable":
                    env["FLUX_EDITOR_RECONCILE_BIN"] = str(helper)
                else:
                    # Non-JSON app stub & failing duti -> cannot verify preservation!
                    src_app = _make_signed_app(
                        tmp / "src-unver" / "FluxMarkdown.app",
                        exe_body=(
                            "#!/bin/sh\n"
                            'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
                            '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
                            "  exit 0\n"
                            "fi\n"
                            "exit 1\n"
                        ),
                    )

                if mode == "rollback":
                    # Fail pluginkit -e use so install.sh rolls back after lsregister takeover!
                    env["FLUX_PLUGINKIT_BIN"] = str(_make_exec(
                        tmp / "pk-fail",
                        '#!/bin/sh\nif [ "$1" = "-e" ]; then exit 1; fi\nexit 0\n',
                    ))

                res = subprocess.run(
                    ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                    cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
                )
                return res.returncode, res.stdout, res.stderr, editor_state.read_text(encoding="utf-8").strip()

        rc1, out1, err1, final1 = run_dev_case("takeover")
        self.assertEqual(rc1, 0, f"F-07 takeover failed:\n{out1}\n{err1}")
        self.assertEqual(final1, "com.example.EditorA", "F-07 takeover must restore prior EditorA")
        self.assertIn("Preserving existing default Markdown editor associations (verified", out1)

        rc2, out2, err2, final2 = run_dev_case("concurrent-switch")
        self.assertEqual(rc2, 0, f"F-07 concurrent switch failed:\n{out2}\n{err2}")
        self.assertEqual(final2, "com.example.EditorB", "F-07 concurrent switch to EditorB must remain untouched")

        rc3, out3, err3, final3 = run_dev_case("rollback")
        self.assertNotEqual(rc3, 0, "F-07 rollback test must fail and roll back")
        self.assertEqual(final3, "com.example.EditorA", "F-07 rollback must restore prior EditorA after lsregister takeover")

        rc4, out4, err4, _ = run_dev_case("unverifiable")
        # R42 F-08: Unverifiable editor baseline in preserve mode fails closed before registration.
        self.assertNotEqual(rc4, 0, f"F-07/R42 F-08 unverifiable must fail closed:\n{out4}\n{err4}")
        self.assertIn("Refusing installation in preserve-default-editor mode", err4)
        self.assertNotIn("Existing default Markdown editor associations preserved (verified)", out4)

    # ------------------------------------------------------------------
    # F-08 (P2): Shared isolation helper protects caller native ledger &
    # lock across ALL round installer test suites (including round12/round27)!
    # ------------------------------------------------------------------
    def test_f08_all_installer_harnesses_strip_and_isolate_native_ql_env(self):
        with tempfile.TemporaryDirectory(prefix="flux-r39-f08-") as d:
            tmp = Path(d)
            sentinel_ledger = tmp / "outer-native-ledger.json"
            sentinel_lock = tmp / "outer-native-repair.lock"
            sentinel_user = tmp / "outer-user.flock"
            sentinel_bytes = json.dumps({
                "schemaVersion": 2,
                "transactionID": "tx-outer-sentinel",
                "transactionState": "committed",
            }).encode("utf-8")
            sentinel_ledger.write_bytes(sentinel_bytes)
            sentinel_lock.write_text("LOCK", encoding="utf-8")

            old_env = dict(os.environ)
            os.environ["FLUX_QL_NATIVE_GUI_LEDGER_FILE"] = str(sentinel_ledger)
            os.environ["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"] = str(sentinel_lock)
            os.environ["FLUX_QL_USER_LOCK_FILE"] = str(sentinel_user)
            try:
                for p in sorted((ROOT / "scripts" / "tests").glob("round*.test.py")):
                    if p.name == Path(__file__).name:
                        continue
                    mod = _load_module(f"f08_{p.stem.replace('-', '_')}", p)
                    fn = None
                    for name in ("clean_git_env", "_clean_git_env", "_clean_env", "clean_env"):
                        if hasattr(mod, name):
                            fn = getattr(mod, name)
                            break
                    if fn is None:
                        continue
                    try:
                        built = fn()
                    except TypeError:
                        built = fn(tmp)
                    self.assertNotEqual(built.get("FLUX_QL_NATIVE_GUI_LEDGER_FILE", ""), str(sentinel_ledger), p.name)
                    self.assertNotEqual(built.get("FLUX_QL_NATIVE_REPAIR_LOCK_FILE", ""), str(sentinel_lock), p.name)
                    self.assertNotEqual(built.get("FLUX_QL_USER_LOCK_FILE", ""), str(sentinel_user), p.name)
                    self.assertTrue(built.get("FLUX_QL_NATIVE_GUI_LEDGER_FILE"), f"{p.name} missing disposable native ledger")
                    self.assertTrue(built.get("FLUX_QL_NATIVE_REPAIR_LOCK_FILE"), f"{p.name} missing disposable native lock")
            finally:
                os.environ.clear()
                os.environ.update(old_env)

            # Behavioral end-to-end check: run round6's installer test under exported outer committed native ledger!
            hostile = dict(os.environ)
            hostile["FLUX_QL_NATIVE_GUI_LEDGER_FILE"] = str(sentinel_ledger)
            hostile["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"] = str(sentinel_lock)
            hostile["FLUX_QL_USER_LOCK_FILE"] = str(sentinel_user)
            r6 = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts/tests/round6-scripts-hardening.test.py"),
                 "Round6ScriptsHardeningTests.test_p2_01_p2_02_vendor_installer_exclusive_placement_and_concurrent_ql_edit_preservation"],
                cwd=str(ROOT), env=hostile, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r6.returncode, 0, f"F-08 round6 run failed:\n{r6.stdout}\n{r6.stderr}")
            self.assertTrue(sentinel_ledger.exists(), "F-08: outer native ledger must NEVER be unlinked by installer test!")
            self.assertEqual(sentinel_ledger.read_bytes(), sentinel_bytes)
            self.assertEqual(sentinel_lock.read_text(encoding="utf-8"), "LOCK")

    # ------------------------------------------------------------------
    # F-09 (P2): Standalone generate-appcast.sh rejects mismatched packaged
    # version/build OR mismatched manifest DMG digest before touching appcast!
    # ------------------------------------------------------------------
    def test_f09_standalone_appcast_rejects_mismatched_packaged_version_and_manifest_digest(self):
        with tempfile.TemporaryDirectory(prefix="flux-r39-f09-") as d:
            root = Path(d)
            (root / "scripts").mkdir()
            for name in ("generate-appcast.sh", "release-repo-guard.sh", "render-release-notes.cjs", "write-appcast-item.py", "verify-ed25519.py"):
                shutil.copy2(ROOT / "scripts" / name, root / "scripts" / name)
            (root / "web-renderer").symlink_to(ROOT / "web-renderer", target_is_directory=True)

            pub_b64 = base64.b64encode(RFC8032_V2_PUB).decode("ascii")
            sig_b64 = base64.b64encode(RFC8032_V2_SIG).decode("ascii")
            dmg = root / "FluxMarkdown.dmg"
            dmg.write_bytes(RFC8032_V2_MSG)
            dmg_sha = hashlib.sha256(RFC8032_V2_MSG).hexdigest()
            _make_exec(root / "sign_update", f'#!/bin/sh\necho \'sparkle:edSignature="{sig_b64}" length="1"\'\n')
            (root / ".version").write_text("1.2.3\n", encoding="utf-8")
            (root / "CHANGELOG.md").write_text("## [1.2.3] - 2026-12-27\n### Fixed\n- Fixed item.\n", encoding="utf-8")
            appcast = root / "appcast.xml"
            appcast_before = (
                '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n'
                "<language>zh-CN</language>\n"
                "</channel></rss>\n"
            )
            appcast.write_text(appcast_before, encoding="utf-8")
            src_plist = root / "Sources" / "Markdown" / "Info.plist"
            src_plist.parent.mkdir(parents=True)
            base_plist = {
                "SUFeedURL": "https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml",
                "SUPublicEDKey": pub_b64,
            }
            src_plist.write_bytes(plistlib.dumps(base_plist))

            plist_wrong_ver = root / "pkg-wrong-ver.plist"
            plist_wrong_ver.write_bytes(plistlib.dumps({
                **base_plist,
                "CFBundleShortVersionString": "1.2.2",
                "CFBundleVersion": "2",
            }))
            plist_right_ver = root / "pkg-right-ver.plist"
            plist_right_ver.write_bytes(plistlib.dumps({
                **base_plist,
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "3",
            }))

            env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": str(root),
                "TMPDIR": str(root),
                "LC_ALL": "C",
            }
            # 1. Wrong packaged version sharing identical feed & key MUST fail with unchanged appcast bytes!
            r_bad_ver = subprocess.run(
                ["/bin/bash", "scripts/generate-appcast.sh", "--require-packaged-key", "--packaged-info-plist", str(plist_wrong_ver), str(dmg)],
                cwd=str(root), env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_bad_ver.returncode, 0, "F-09: mismatched packaged version must be rejected")
            self.assertIn("CFBundleShortVersionString", r_bad_ver.stderr)
            self.assertEqual(appcast.read_text(encoding="utf-8"), appcast_before)

            # 2. Matching packaged version with mismatched manifest DMG digest MUST fail with unchanged appcast bytes!
            manifest = root / "build" / "artifacts" / "release-manifest-v1.2.3.json"
            manifest.parent.mkdir(parents=True)
            manifest.write_text(json.dumps({
                "version": "1.2.3",
                "dmg_path": "build/artifacts/v1.2.3/FluxMarkdown.dmg",
                "sha256": {"build/artifacts/v1.2.3/FluxMarkdown.dmg": "0" * 64},
            }), encoding="utf-8")
            r_bad_man = subprocess.run(
                ["/bin/bash", "scripts/generate-appcast.sh", "--require-packaged-key", "--packaged-info-plist", str(plist_right_ver), str(dmg)],
                cwd=str(root), env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_bad_man.returncode, 0, "F-09: mismatched manifest DMG digest must be rejected")
            self.assertIn("disagrees with verified release manifest", r_bad_man.stderr)
            self.assertEqual(appcast.read_text(encoding="utf-8"), appcast_before)

            # 3. Matching packaged version AND matching manifest DMG digest succeeds!
            manifest.write_text(json.dumps({
                "version": "1.2.3",
                "dmg_path": "build/artifacts/v1.2.3/FluxMarkdown.dmg",
                "sha256": {"build/artifacts/v1.2.3/FluxMarkdown.dmg": dmg_sha},
            }), encoding="utf-8")
            r_ok = subprocess.run(
                ["/bin/bash", "scripts/generate-appcast.sh", "--require-packaged-key", "--packaged-info-plist", str(plist_right_ver), str(dmg)],
                cwd=str(root), env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_ok.returncode, 0, f"F-09: matching plist & manifest failed:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertIn("<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>", appcast.read_text(encoding="utf-8"))

    # ------------------------------------------------------------------
    # F-10 (P2): release.sh passes --expected-version "$NEW_FULL_VERSION"
    # and prints literal version; Section C of RELEASE_RUNBOOK.md does NOT
    # reassign release_version from .version!
    # ------------------------------------------------------------------
    def test_f10_release_handoff_and_runbook_carry_verified_expected_version(self):
        rel_src = (ROOT / "scripts" / "release.sh").read_text(encoding="utf-8")
        self.assertIn('exec ./scripts/publish-release.sh --expected-version "$NEW_FULL_VERSION"', rel_src)
        self.assertIn('./scripts/publish-release.sh --expected-version $NEW_FULL_VERSION', rel_src)

        runbook = (ROOT / "docs" / "release" / "RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        m_c = re.search(r"## C\. 发布.*?(?=\n## D\.)", runbook, re.S)
        self.assertIsNotNone(m_c, "Section C not found in RELEASE_RUNBOOK.md")
        sec_c = m_c.group(0)
        self.assertNotIn("release_version=$(tr -d '[:space:]' < .version)", sec_c)
        self.assertIn(': "${release_version:?', sec_c)
        self.assertIn('./scripts/publish-release.sh --expected-version "$release_version"', sec_c)

    # ------------------------------------------------------------------
    # F-11 & F-12 (P2): Both benchmarks enforce 07-mixed.md=2 Mermaid SVGs,
    # reject .mermaid-error & Mermaid render error logs, and publish archives
    # via hidden temp + no-clobber hard-link!
    # ------------------------------------------------------------------
    def test_f11_and_f12_benchmarks_enforce_mixed_mermaid_and_hidden_link_publish(self):
        exp = json.loads((ROOT / "benchmark" / "fixture-expectations.json").read_text(encoding="utf-8"))
        self.assertEqual(exp["mermaidCounts"]["05-mermaid.md"], 8)
        self.assertEqual(exp["mermaidCounts"]["07-mixed.md"], 2)

        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").resolve().as_uri()
        js = f"""
import assert from 'assert';
import fs from 'fs';
import os from 'os';
import path from 'path';
import {{ EXPECTED_MERMAID_COUNTS, INSTRUMENT_SCRIPT, validatePhaseTimings, saveBenchmarkReportAtomic }} from {json.dumps(bench_url)};

assert.strictEqual(EXPECTED_MERMAID_COUNTS['05-mermaid.md'], 8);
assert.strictEqual(EXPECTED_MERMAID_COUNTS['07-mixed.md'], 2);
assert.ok(INSTRUMENT_SCRIPT.includes('.mermaid-error'));
assert.ok(INSTRUMENT_SCRIPT.includes('Mermaid|Vega|Graphviz|Math|Typst'));

const base = {{
  had_error_log: false, error_ui_visible: false, render_status: 'completed',
  generation_advanced: true, completed_signal: true, has_expected_content: true,
  mermaid_phase_observed: true, t_js_total_ms: 12.5, t_md_render_ms: 2.0, t_dom_ms: 1.0, t_mermaid_ms: 8.0,
}};
assert.throws(() => validatePhaseTimings({{ ...base, mermaid_count: 0 }}, '07-mixed.md'), /count mismatch/);
assert.throws(() => validatePhaseTimings({{ ...base, mermaid_count: 1 }}, '07-mixed.md'), /count mismatch/);
validatePhaseTimings({{ ...base, mermaid_count: 2 }}, '07-mixed.md');

// F-12: Aborting mid-write leaves ZERO visible .json archives; EEXIST retries linkSync cleanly!
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r39-f12-'));
try {{
  const report = {{ meta: {{ layer: 'js', timestamp: '2026-12-27T12:00:00Z' }}, results: [{{ fixture: '07-mixed.md' }}] }};
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', report, {{
    writeSync: () => {{
      const visibleJson = fs.readdirSync(dir).filter(f => f.endsWith('.json'));
      assert.deepStrictEqual(visibleJson, [], 'No visible .json archive may exist during write');
      throw new Error('simulated-abort');
    }},
  }}), /simulated-abort/);
  assert.deepStrictEqual(fs.readdirSync(dir).filter(f => f.endsWith('.json')), []);

  let linkCalls = 0;
  const res = saveBenchmarkReportAtomic(dir, 'js-bench', report, {{
    linkSync: (src, dst) => {{
      linkCalls++;
      if (linkCalls === 1) {{
        const e = new Error('EEXIST'); e.code = 'EEXIST'; throw e;
      }}
      return fs.linkSync(src, dst);
    }},
  }});
  assert.strictEqual(linkCalls, 2);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(res.outPath, 'utf8')), report);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(res.latestPath, 'utf8')), report);
  assert.deepStrictEqual(fs.readdirSync(dir).filter(f => f.startsWith('.js-bench-')), []);
}} finally {{
  fs.rmSync(dir, {{ recursive: true, force: true }});
}}
console.log('F11_F12_OK');
"""
        r = subprocess.run(["node", "--input-type=module", "-e", js], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, f"F-11/F-12 JS test failed:\n{r.stdout}\n{r.stderr}")
        self.assertIn("F11_F12_OK", r.stdout)

        swift_src = (ROOT / "benchmark" / "swift-bench" / "RenderBenchmarkTests.swift").read_text(encoding="utf-8")
        self.assertIn("fixture-expectations.json", swift_src)
        self.assertIn(".mermaid-error", swift_src)
        self.assertIn("Darwin.link", swift_src)

    # ------------------------------------------------------------------
    # F-13 (P2): Workflow PR labeler protects filename & abbreviation dots
    # ------------------------------------------------------------------
    def test_f13_workflow_security_suite_passes(self):
        r = subprocess.run(
            ["node", "--test", str(ROOT / "scripts/tests/workflow-security.test.cjs")],
            cwd=str(ROOT), capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(r.returncode, 0, f"F-13 workflow-security tests failed:\n{r.stdout}\n{r.stderr}")

    # ------------------------------------------------------------------
    # F-14 (P3): Release-notes validator rejects standalone credits with
    # platform/reproduction qualifiers while accepting inline credits!
    # ------------------------------------------------------------------
    def test_f14_release_notes_rejects_standalone_credits_with_qualifiers(self):
        js = f"""
const assert = require('node:assert/strict');
const rn = require({json.dumps(str(ROOT / 'scripts/render-release-notes.cjs'))});

const badBullets = [
  '- Thanks to [@sample](https://github.com/sample) for testing on macOS in [#42](https://github.com/xykong/flux-markdown/issues/42).',
  '- 感谢 [@sample](https://github.com/sample) 在 [#42](https://github.com/xykong/flux-markdown/issues/42) 中提供复现步骤。',
  '- Special thanks to [@sample](https://github.com/sample) for logs on Apple Silicon ([#42](https://github.com/xykong/flux-markdown/issues/42)).',
];
for (const bullet of badBullets) {{
  const cl = [
    '# Changelog',
    '',
    '## [1.70.1000] - 2026-12-27',
    '',
    '### Fixed',
    '- Fixed A.',
    bullet,
  ].join('\\n');
  const ext = rn.extractReleaseNotes(cl, '1.70.1000');
  assert.throws(
    () => rn.verifyReleaseNotesParity(ext.markdown, cl, '1.70.1000'),
    /Standalone credit-only item/i,
    `Expected rejection for: ${{bullet}}`
  );
}}

const goodBullets = [
  '- Fixed A on macOS. Thanks to [@sample](https://github.com/sample) for testing on macOS in [#42](https://github.com/xykong/flux-markdown/issues/42).',
  '- 修复问题 A（感谢 [@sample](https://github.com/sample) 在 [#42](https://github.com/xykong/flux-markdown/issues/42) 中提供复现步骤）。',
];
for (const bullet of goodBullets) {{
  const cl = [
    '# Changelog',
    '',
    '## [1.70.1000] - 2026-12-27',
    '',
    '### Fixed',
    bullet,
  ].join('\\n');
  const ext = rn.extractReleaseNotes(cl, '1.70.1000');
  rn.verifyReleaseNotesParity(ext.markdown, cl, '1.70.1000');
}}
console.log('F14_OK');
"""
        r = subprocess.run(["node", "-e", js], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, f"F-14 test failed:\n{r.stdout}\n{r.stderr}")
        self.assertIn("F14_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-15 (P3): docs/features/IMAGES.md reflects current scheme loader &
    # resolveImageSource passthrough, labeling loadHTMLString/blob as historical
    # ------------------------------------------------------------------
    def test_f15_images_guide_matches_current_scheme_loader(self):
        doc = (ROOT / "docs" / "features" / "IMAGES.md").read_text(encoding="utf-8")
        self.assertIn("RendererBundleSchemeHandler", doc)
        self.assertIn("flux-renderer://", doc)
        self.assertIn("resolveImageSource", doc)
        self.assertIn("Historical workarounds", doc)
        self.assertIn("no longer used", doc)

    # ------------------------------------------------------------------
    # F-16 (P3): test-update-locally.sh omits unconditional `open` when
    # FLUX_LOCAL_UPDATE_STOP_SERVER=1 and documents restart / regenerate
    # ------------------------------------------------------------------
    def test_f16_local_update_helper_stopped_server_summary(self):
        with tempfile.TemporaryDirectory(prefix="flux-r39-f16-") as d:
            tmp = Path(d)
            fake_app = _make_signed_app(tmp / "FluxMarkdown.app", version="1.66.973")
            env = apply_ql_test_isolation(dict(os.environ), tmp, overrides={
                "FLUX_LOCAL_UPDATE_STOP_SERVER": "1",
                "TMPDIR": str(tmp),
            })
            res = subprocess.run(
                ["bash", str(ROOT / "scripts/test-update-locally.sh"), str(fake_app)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(res.returncode, 0, f"F-16 test-update-locally.sh failed:\n{res.stdout}\n{res.stderr}")
            self.assertIn("stopped (FLUX_LOCAL_UPDATE_STOP_SERVER=1", res.stdout)
            self.assertNotIn("open ", res.stdout, "F-16: stopped-server summary must NOT print unconditional `open` command")
            self.assertIn("python3 -m http.server", res.stdout)
            self.assertIn("./scripts/test-update-locally.sh", res.stdout)


if __name__ == "__main__":
    unittest.main()
