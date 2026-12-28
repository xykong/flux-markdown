#!/usr/bin/env python3
"""Isolated regression tests for Round 42 Wave R42-4 (Build, Scripts & Tests: F-02..F-29)."""

from __future__ import annotations

import atexit
import fcntl
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import urllib.parse
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402

_GIT_OVERRIDE_KEYS = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CONFIG",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_NOSYSTEM",
)


_SUITE_QL_ISO_DIR = Path(tempfile.mkdtemp(prefix="flux-r42-ql-iso-"))
atexit.register(shutil.rmtree, _SUITE_QL_ISO_DIR, True)


def _clean_git_env(**extra: str) -> dict[str, str]:
    base = {k: v for k, v in os.environ.items() if k not in _GIT_OVERRIDE_KEYS}
    env = ql_test_isolation.apply_ql_test_isolation(base, _SUITE_QL_ISO_DIR, overrides=extra)
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env.update(extra)
    return env


def _load_py_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _upgrade_defaults_stub_for_vendor(env: dict[str, str]) -> None:
    """Ensure `defaults export <domain> <file>` AND `defaults export <domain> -` both write valid XML."""
    defaults_shim = Path(env["FLUX_DEFAULTS_BIN"])
    defaults_shim.write_text(
        "#!/bin/bash\n"
        'if [ "$1" = domains ]; then\n'
        "  echo 'com.apple.preferences.extensions.QuickLook'\n"
        "  exit 0\n"
        "fi\n"
        'if [ "$1" = export ]; then\n'
        "  xml='<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>displayOrder</key><array><string>com.xykong.Markdown.QuickLook</string></array><key>userHasOrdered</key><true/></dict></plist>'\n"
        '  if [ "$3" = - ]; then printf \'%s\' "$xml"; else printf \'%s\' "$xml" > "$3"; fi\n'
        "  exit 0\n"
        "fi\n"
        "exit 0\n",
        encoding="utf-8",
    )
    defaults_shim.chmod(0o755)


def _make_signed_app(app_path: Path, *, exe_body: str, version: str = "1.66.973") -> Path:
    r36 = _load_py_module("r36_r42", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
    app = r36._make_fake_app(app_path, version=version)
    exe = app / "Contents" / "MacOS" / "FluxMarkdown"
    exe.write_text(exe_body, encoding="utf-8")
    exe.chmod(0o755)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
    return app


def _role_helper_script(
    roles_file: Path,
    *,
    fail_repair_once_marker: Path | None = None,
    write_ledger_editors_restored: bool = False,
    ledger_work_log: Path | None = None,
    reconcile_log: Path | None = None,
    stderr_on_roles: str = "",
) -> str:
    return (
        f"#!{sys.executable}\n"
        "import json, os, pathlib, sys\n"
        f"ROLES_P = pathlib.Path({str(roles_file)!r})\n"
        f"FAIL_M = pathlib.Path({str(fail_repair_once_marker)!r}) if {fail_repair_once_marker is not None!r} else None\n"
        f"WRITE_LEDGER = {write_ledger_editors_restored!r}\n"
        f"REC_LOG = pathlib.Path({str(reconcile_log)!r}) if {reconcile_log is not None!r} else None\n"
        f"STDERR_ROLES = {stderr_on_roles!r}\n"
        "args = sys.argv[1:]\n"
        "if args == ['--default-md-roles']:\n"
        "    if STDERR_ROLES:\n"
        "        sys.stderr.write(STDERR_ROLES + '\\n')\n"
        "    roles = json.loads(ROLES_P.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({'format': 'role-handlers', 'schemaVersion': 1, 'roles': roles}))\n"
        "    sys.exit(0)\n"
        "if args == ['--default-md-state']:\n"
        "    roles = json.loads(ROLES_P.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({'format': 'role-handlers', 'schemaVersion': 1, 'roles': roles}))\n"
        "    sys.exit(0)\n"
        "if len(args) >= 2 and args[0] == '--reconcile-editor-state':\n"
        "    bp = args[2] if (len(args) >= 3 and args[1] == '--') else args[1]\n"
        "    if REC_LOG is not None:\n"
        "        with open(REC_LOG, 'a', encoding='utf-8') as fh:\n"
        "            fh.write(f'reconcile:{bp}:fd={os.environ.get(\"FLUX_QL_GLOBAL_LOCK_INHERITED_FD\", \"\")}\\n')\n"
        "    base = json.loads(pathlib.Path(bp).read_text(encoding='utf-8'))\n"
        "    saved_roles = base.get('preEditorRoles') or base.get('roles') or {}\n"
        "    live = json.loads(ROLES_P.read_text(encoding='utf-8'))\n"
        "    for uti, srm in saved_roles.items():\n"
        "        if not isinstance(srm, dict): continue\n"
        "        lrm = live.setdefault(uti, {})\n"
        "        for rk, sv in srm.items():\n"
        "            if isinstance(sv, str) and sv and sv.lower() != 'com.xykong.markdown':\n"
        "                if str(lrm.get(rk, '')).lower() == 'com.xykong.markdown':\n"
        "                    lrm[rk] = sv\n"
        "    ROLES_P.write_text(json.dumps(live), encoding='utf-8')\n"
        "    sys.exit(0)\n"
        "if args and args[0] == '--repair-quicklook':\n"
        "    if FAIL_M is not None and FAIL_M.exists():\n"
        "        FAIL_M.unlink()\n"
        "        live = json.loads(ROLES_P.read_text(encoding='utf-8'))\n"
        "        if WRITE_LEDGER and os.environ.get('FLUX_QL_CHANGE_LEDGER'):\n"
        "            # Native repair restored roles (editorsRestored=True) then failed another step.\n"
        "            ledger_p = pathlib.Path(os.environ['FLUX_QL_CHANGE_LEDGER'])\n"
        "            ledger_p.write_text(json.dumps({\n"
        "                'schemaVersion': 2,\n"
        "                'transactionID': 'tx-r42-f03',\n"
        "                'transactionState': 'active',\n"
        "                'editorsRestored': True,\n"
        "                'preEditorRoles': live,\n"
        "                'hasPreDisplayOrder': False,\n"
        "                'hasPreUserHasOrdered': False,\n"
        "                'wroteDisplayOrder': False,\n"
        "                'displayOrderIntent': False,\n"
        "                'wroteUserHasOrdered': False,\n"
        "                'userHasOrderedIntent': False,\n"
        "                'priorPluginElection': 'enabled',\n"
        "                'wrotePluginElection': False,\n"
        "                'pluginElectionRollbackState': 'not-needed',\n"
        "            }), encoding='utf-8')\n"
        "        else:\n"
        "            # Fail repair before ql-changes.json is written after viewer takeover.\n"
        "            for uti in live:\n"
        "                live[uti]['viewer'] = 'com.xykong.Markdown'\n"
        "            ROLES_P.write_text(json.dumps(live), encoding='utf-8')\n"
        "        sys.exit(1)\n"
        "    print('editor_verification=preserved')\n"
        "    sys.exit(0)\n"
        "sys.exit(0)\n"
    )


def _png_chunk(ctype: bytes, cdata: bytes) -> bytes:
    crc = zlib.crc32(ctype + cdata) & 0xFFFFFFFF
    return struct.pack(">I4s", len(cdata), ctype) + cdata + struct.pack(">I", crc)


def _make_1x1_rgba_png(*, extra_chunks_after_ihdr=(), split_idat=False, append_second_zlib=False, trailing_bytes=b"") -> bytes:
    sig = b"\x89PNG\r\n\x1a\n"
    ihdr = _png_chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))
    z1 = zlib.compress(b"\x00\xff\x00\x00\xff")
    if append_second_zlib:
        z1 = z1 + zlib.compress(b"\x00\x00\xff\x00\xff")
    if split_idat:
        mid = max(1, len(z1) // 2)
        idats = _png_chunk(b"IDAT", z1[:mid]) + _png_chunk(b"IDAT", z1[mid:])
    else:
        idats = _png_chunk(b"IDAT", z1)
    iend = _png_chunk(b"IEND", b"")
    return sig + ihdr + b"".join(extra_chunks_after_ihdr) + idats + iend + trailing_bytes


class Round42ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-02 (P0), F-03 (P0), F-07 (P1), F-14 (P1): Vendor installer hardening
    # ------------------------------------------------------------------
    def test_f02_vendor_kill_after_rereg_checkpoint_retains_editor_obligation_and_recovers(self) -> None:
        r36 = _load_py_module("r36_f02", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        vendor_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertNotIn("python3", vendor_src.lower(), "Vendor DMG installer must contain zero python3 references")

        with tempfile.TemporaryDirectory(prefix="flux-r42-f02-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            _upgrade_defaults_stub_for_vendor(env)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"public.markdown": {"all": "com.example.Writer", "editor": "com.example.Writer", "viewer": "com.example.Viewer"}}),
                encoding="utf-8",
            )
            fail_once = tmp / "fail-once"
            fail_once.write_text("1", encoding="utf-8")
            # Old installed app (no-op binary) + new source app with full role helper.
            _make_signed_app(app_dir / "FluxMarkdown.app", exe_body="#!/bin/sh\nexit 0\n", version="1.65.0")
            src_app = _make_signed_app(
                tmp / "src" / "FluxMarkdown.app",
                exe_body=_role_helper_script(roles_file, fail_repair_once_marker=fail_once),
            )
            ls_hijack_viewer = _make_exec(
                tmp / "ls-viewer",
                f"#!{sys.executable}\nimport json, pathlib\n"
                f"p = pathlib.Path({str(roles_file)!r})\n"
                "d = json.loads(p.read_text())\n"
                "d['public.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                "p.write_text(json.dumps(d))\n",
            )
            # Kill immediately after rollback reregistration checkpoint!
            r1 = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_hijack_viewer), FLUX_TEST_KILL_AFTER_REREG_CKPT="1"),
                capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r1.returncode, 0)
            txn_p = app_dir / ".flux-install.txn.json"
            self.assertTrue(txn_p.is_file(), "F-02: Rollback txn must survive kill after reregistration checkpoint")
            txn = json.loads(txn_p.read_text(encoding="utf-8"))
            self.assertTrue(txn.get("editors_pending"), f"F-02: editors_pending must remain true after rereg checkpoint: {txn}")

            # Restart with isolated helpers (NO FLUX_EDITOR_RECONCILE_BIN override!) -> MUST recover Viewer + Writer before retiring!
            ls_noop = _make_exec(tmp / "ls-noop", "#!/bin/sh\nexit 0\n")
            r2 = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_noop)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r2.returncode, 0, f"F-02 restart failed:\n{r2.stdout}\n{r2.stderr}")
            final_roles = json.loads(roles_file.read_text(encoding="utf-8"))["public.markdown"]
            self.assertEqual(final_roles["viewer"], "com.example.Viewer")
            self.assertEqual(final_roles["editor"], "com.example.Writer")
            self.assertFalse(txn_p.exists())

    def test_f03_and_f07_vendor_stale_editors_restored_ledger_and_reverse_swap_helper_retention(self) -> None:
        r36 = _load_py_module("r36_f03", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        # Part A (F-03 live + F-07 no-op old target & unsupported-command old target, NO FLUX_EDITOR_RECONCILE_BIN!):
        for old_label, old_body in (
            ("noop-old", "#!/bin/sh\nexit 0\n"),
            ("unsupported-old", "#!/bin/sh\nif [ \"$1\" = \"--reconcile-editor-state\" ]; then exit 2; fi\nexit 0\n"),
        ):
            with self.subTest(old_target=old_label):
                with tempfile.TemporaryDirectory(prefix=f"flux-r42-f03-{old_label}-") as d:
                    tmp = Path(d)
                    env, _, app_dir = r36._install_stub_env(tmp)
                    _upgrade_defaults_stub_for_vendor(env)
                    roles_file = tmp / "roles.json"
                    roles_file.write_text(
                        json.dumps({
                            "public.markdown": {
                                "all": "com.example.Writer",
                                "editor": "com.example.Writer",
                                "viewer": "com.example.Viewer",
                            },
                            "net.daringfireball.markdown": {
                                "all": "com.example.Writer",
                                "editor": "com.example.Writer",
                                "viewer": "com.example.Viewer",
                            },
                        }),
                        encoding="utf-8",
                    )
                    fail_once = tmp / "fail-once"
                    fail_once.write_text("1", encoding="utf-8")
                    rec_log = tmp / "rec.log"
                    _make_signed_app(app_dir / "FluxMarkdown.app", exe_body=old_body, version="1.64.0")
                    src_app = _make_signed_app(
                        tmp / "src" / "FluxMarkdown.app",
                        exe_body=_role_helper_script(
                            roles_file,
                            fail_repair_once_marker=fail_once,
                            write_ledger_editors_restored=True,
                            reconcile_log=rec_log,
                        ),
                    )
                    # Rollback lsregister hijacks viewer on public.markdown, while leaving concurrent third-party switch on net.daringfireball!
                    ls_takeover = _make_exec(
                        tmp / "ls-takeover",
                        f"#!{sys.executable}\nimport json, pathlib\n"
                        f"p = pathlib.Path({str(roles_file)!r})\n"
                        "d = json.loads(p.read_text())\n"
                        "d['public.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                        "d['net.daringfireball.markdown']['viewer'] = 'com.example.ConcurrentThirdParty'\n"
                        "p.write_text(json.dumps(d))\n",
                    )
                    r_fail = subprocess.run(
                        ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                        cwd=str(ROOT),
                        env=dict(env, FLUX_LSREGISTER_BIN=str(ls_takeover)),
                        capture_output=True, text=True, timeout=45,
                    )
                    self.assertNotEqual(r_fail.returncode, 0)
                    final = json.loads(roles_file.read_text(encoding="utf-8"))
                    self.assertEqual(
                        final["public.markdown"]["viewer"], "com.example.Viewer",
                        f"F-03/F-07 ({old_label}): Rollback must reconcile viewer even when ledger had editorsRestored=true and old target is {old_label}",
                    )
                    self.assertEqual(
                        final["net.daringfireball.markdown"]["viewer"], "com.example.ConcurrentThirdParty",
                        f"F-03 ({old_label}): Concurrent third-party viewer choice must remain untouched",
                    )
                    self.assertTrue(rec_log.exists(), f"F-07 ({old_label}): Verified current helper must perform reconciliation")
                    self.assertIn("fd=7", rec_log.read_text(encoding="utf-8"), "F-14: Reconcile helper must inherit FD 7")

        # Part B (F-03 resumed replay path with editorsRestored=true in ledger + pending reregister):
        with tempfile.TemporaryDirectory(prefix="flux-r42-f03-replay-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            _upgrade_defaults_stub_for_vendor(env)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"public.markdown": {"all": "com.example.Writer", "editor": "com.example.Writer", "viewer": "com.example.Viewer"}}),
                encoding="utf-8",
            )
            old_app = _make_signed_app(app_dir / "FluxMarkdown.app", exe_body="#!/bin/sh\nexit 0\n", version="1.64.0")
            src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app", exe_body=_role_helper_script(roles_file))
            stage_dir = app_dir / ".flux-install.f03replay"
            stage_dir.mkdir()
            rb_slot = stage_dir / "rollback-target.app"
            shutil.copytree(src_app, rb_slot)
            st_stage = os.stat(stage_dir)
            st_old = os.stat(old_app)
            st_rb = os.stat(rb_slot)
            ledger_p = stage_dir / "ql-changes.json"
            ledger_p.write_text(json.dumps({
                "schemaVersion": 2,
                "transactionID": "tx-f03-replay",
                "transactionState": "active",
                "editorsRestored": True,
                "preEditorRoles": {"public.markdown": {"all": "com.example.Writer", "editor": "com.example.Writer", "viewer": "com.example.Viewer"}},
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
            (app_dir / ".flux-install.txn.json").write_text(json.dumps({
                "schema_version": 2,
                "phase": "rollback",
                "writer": "vendor",
                "user_uid": str(os.getuid()),
                "target": str(old_app),
                "stage_dir": str(stage_dir),
                "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                "initial_target_state": "present",
                "backup": str(stage_dir / "previous.app"),
                "backup_id": f"{st_old.st_dev}:{st_old.st_ino}",
                "rollback_slot": str(rb_slot),
                "staged": str(rb_slot),
                "staged_id": f"{st_rb.st_dev}:{st_rb.st_ino}",
                "bundle_pending": False,
                "reregister_pending": True,
                "ql_prefs_pending": False,
                "ql_election_pending": False,
                "editors_pending": False,
                "repair_in_progress": False,
                "ql_work_dir": str(stage_dir),
                "ql_change_ledger": str(ledger_p),
            }), encoding="utf-8")
            ls_hijack = _make_exec(
                tmp / "ls-hijack",
                f"#!{sys.executable}\nimport json, pathlib\n"
                f"p = pathlib.Path({str(roles_file)!r})\n"
                "d = json.loads(p.read_text())\n"
                "d['public.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                "p.write_text(json.dumps(d))\n",
            )
            r_rep = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_hijack)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_rep.returncode, 0, f"F-03 replay failed:\n{r_rep.stdout}\n{r_rep.stderr}")
            self.assertEqual(
                json.loads(roles_file.read_text(encoding="utf-8"))["public.markdown"]["viewer"],
                "com.example.Viewer",
                "F-03 replay: Must reconcile viewer even though ledger started with editorsRestored=true",
            )

    def test_f14_vendor_journal_replay_blocks_until_native_global_lock_released(self) -> None:
        r36 = _load_py_module("r36_f14", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        with tempfile.TemporaryDirectory(prefix="flux-r42-f14-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            _upgrade_defaults_stub_for_vendor(env)
            roles_file = tmp / "roles.json"
            roles_file.write_text(json.dumps({}), encoding="utf-8")
            old_app = _make_signed_app(app_dir / "FluxMarkdown.app", exe_body=_role_helper_script(roles_file), version="1.64.0")
            src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app", exe_body=_role_helper_script(roles_file))
            stage_dir = app_dir / ".flux-install.f14replay"
            stage_dir.mkdir()
            st_stage = os.stat(stage_dir)
            st_old = os.stat(old_app)
            (app_dir / ".flux-install.txn.json").write_text(json.dumps({
                "schema_version": 2,
                "phase": "rollback",
                "writer": "vendor",
                "user_uid": str(os.getuid()),
                "target": str(old_app),
                "stage_dir": str(stage_dir),
                "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                "initial_target_state": "present",
                "backup": str(stage_dir / "previous.app"),
                "backup_id": f"{st_old.st_dev}:{st_old.st_ino}",
                "rollback_slot": str(stage_dir / "rollback-target.app"),
                "staged": str(stage_dir / "FluxMarkdown.app"),
                "staged_id": "0:0",
                "bundle_pending": False,
                "reregister_pending": True,
                "ql_prefs_pending": False,
                "ql_election_pending": False,
                "editors_pending": False,
                "repair_in_progress": False,
                "ql_work_dir": str(stage_dir),
                "ql_change_ledger": str(stage_dir / "ql-changes.json"),
            }), encoding="utf-8")

            ls_log = tmp / "ls-calls.log"
            ls_spy = _make_exec(tmp / "ls-spy", f"#!/bin/sh\necho \"$*\" >> {json.dumps(str(ls_log))}\nexit 0\n")

            # Hold QuickLookRepairGlobal.lock in another file descriptor -> vendor replay MUST time out with ZERO lsregister calls!
            lock_p = Path(env["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"])
            lock_p.parent.mkdir(parents=True, exist_ok=True)
            lock_fd = os.open(str(lock_p), os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                r_blocked = subprocess.run(
                    ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                    cwd=str(ROOT),
                    env=dict(env, FLUX_LSREGISTER_BIN=str(ls_spy), FLUX_INSTALL_LOCK_TIMEOUT="0.3"),
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(r_blocked.returncode, 0, "F-14: Must fail lock acquisition while native lock is held")
                self.assertFalse(ls_log.exists(), "F-14: Must execute ZERO lsregister mutations before acquiring native global lock")
            finally:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
                os.close(lock_fd)

            # Once native lock is released, replay completes cleanly!
            r_ok = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_spy), FLUX_INSTALL_LOCK_TIMEOUT="5"),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_ok.returncode, 0, f"F-14 replay after lock release failed:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertTrue(ls_log.exists())

    # ------------------------------------------------------------------
    # F-04 (P0) & F-08 (P1): Development installer (scripts/install.sh)
    # ------------------------------------------------------------------
    def test_f04_dev_signal_after_forward_editor_reconcile_still_reconciles_after_old_app_rereg(self) -> None:
        r36 = _load_py_module("r36_f04", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")
        with tempfile.TemporaryDirectory(prefix="flux-r42-f04-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"public.markdown": {"all": "com.example.Writer", "editor": "com.example.Writer", "viewer": "com.example.Viewer"}}),
                encoding="utf-8",
            )
            rec_log = tmp / "rec.log"
            _make_signed_app(app_dir / "FluxMarkdown.app", exe_body="#!/bin/sh\nexit 0\n", version="1.65.0")
            src_app = _make_signed_app(
                tmp / "src" / "FluxMarkdown.app",
                exe_body=_role_helper_script(roles_file, reconcile_log=rec_log),
            )
            ls_count = tmp / "ls-count"
            ls_hijack = _make_exec(
                tmp / "ls-hijack",
                f"#!{sys.executable}\nimport json, pathlib\n"
                f"cp = pathlib.Path({str(ls_count)!r})\n"
                "n = int(cp.read_text()) + 1 if cp.exists() else 1\n"
                "cp.write_text(str(n))\n"
                f"p = pathlib.Path({str(roles_file)!r})\n"
                "d = json.loads(p.read_text())\n"
                "d['public.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                "p.write_text(json.dumps(d))\n",
            )
            res = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT),
                env=dict(
                    env,
                    FLUX_LSREGISTER_BIN=str(ls_hijack),
                    FLUX_TEST_SIGNAL_AFTER_DEV_FORWARD_EDITOR_RECONCILE="TERM",
                ),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(res.returncode, 143, f"F-04: Expected SIGTERM exit 143, got {res.returncode}:\n{res.stdout}\n{res.stderr}")
            self.assertEqual(int(ls_count.read_text()), 2, "F-04: Both forward and rollback lsregister -f must have run")
            rec_lines = rec_log.read_text(encoding="utf-8").splitlines()
            self.assertGreaterEqual(len(rec_lines), 2, f"F-04: Must run second editor reconcile after rollback lsregister: {rec_lines}")
            final = json.loads(roles_file.read_text(encoding="utf-8"))["public.markdown"]
            self.assertEqual(final["viewer"], "com.example.Viewer")
            self.assertEqual(final["editor"], "com.example.Writer")

    def test_f08_dev_preserve_mode_separates_stderr_and_fails_closed_on_missing_or_flat_baseline(self) -> None:
        r36 = _load_py_module("r36_f08", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        # Case 1: Valid role-handlers JSON on stdout PLUS warning on stderr -> succeeds cleanly!
        with tempfile.TemporaryDirectory(prefix="flux-r42-f08-stderr-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"public.markdown": {"all": "com.example.Writer", "editor": "com.example.Writer", "viewer": "com.example.Viewer"}}),
                encoding="utf-8",
            )
            src_app = _make_signed_app(
                tmp / "src" / "FluxMarkdown.app",
                exe_body=_role_helper_script(roles_file, stderr_on_roles="Warning: transient launchservices note"),
            )
            r_ok = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_ok.returncode, 0, f"F-08 stderr warning broke valid stdout JSON:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertIn("Preserving existing default Markdown editor", r_ok.stdout)

        # Cases 2-4: Nonzero capture, malformed JSON, and non-empty flat-only fallback WITHOUT FLUX_EDITOR_RECONCILE_BIN ->
        # ALL MUST fail closed BEFORE running lsregister or advancing commit record!
        bad_helpers = {
            "nonzero": "#!/bin/sh\nexit 1\n",
            "malformed": "#!/bin/sh\necho 'not-json'\nexit 0\n",
            "flat-only": (
                "#!/bin/sh\n"
                'if [ "$1" = "--default-md-roles" ]; then exit 2; fi\n'
                'if [ "$1" = "--default-md-state" ]; then echo \'{"public.markdown":"com.example.Writer"}\'; exit 0; fi\n'
                "exit 0\n"
            ),
        }
        for case_name, helper_code in bad_helpers.items():
            with self.subTest(case=case_name):
                with tempfile.TemporaryDirectory(prefix=f"flux-r42-f08-{case_name}-") as d:
                    tmp = Path(d)
                    env, _, app_dir = r36._install_stub_env(tmp)
                    src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app", exe_body=helper_code)
                    ls_log = tmp / "ls.log"
                    ls_spy = _make_exec(tmp / "ls-spy", f"#!/bin/sh\necho \"$*\" >> {json.dumps(str(ls_log))}\nexit 0\n")
                    commit_state_p = Path(env["FLUX_QL_USER_COMMIT_STATE_FILE"])
                    commit_before = commit_state_p.read_text(encoding="utf-8") if commit_state_p.exists() else None
                    r_bad = subprocess.run(
                        ["/bin/bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                        cwd=str(ROOT),
                        env=dict(env, FLUX_LSREGISTER_BIN=str(ls_spy)),
                        capture_output=True, text=True, timeout=45,
                    )
                    self.assertNotEqual(r_bad.returncode, 0, f"F-08 ({case_name}): must fail closed in preserve mode")
                    self.assertFalse(ls_log.exists(), f"F-08 ({case_name}): must NOT run lsregister on unverified baseline")
                    commit_after = commit_state_p.read_text(encoding="utf-8") if commit_state_p.exists() else None
                    if commit_before is not None and commit_after is not None:
                        self.assertEqual(json.loads(commit_after).get("commit_seq"), json.loads(commit_before).get("commit_seq"))

    # ------------------------------------------------------------------
    # F-05 (P0) & F-16 (P2): create_dmg.sh committed pair protection & deferred signal propagation
    # ------------------------------------------------------------------
    def test_f05_and_f16_create_dmg_preserves_verified_pair_and_propagates_deferred_signals(self) -> None:
        dmg_src = (ROOT / "scripts/create_dmg.sh").read_text(encoding="utf-8")
        m_pub = re.search(r"<<'PY_PUB_DMG'\n(.*?)\nPY_PUB_DMG\n", dmg_src, re.S)
        self.assertIsNotNone(m_pub)
        pub_code = m_pub.group(1)

        with tempfile.TemporaryDirectory(prefix="flux-r42-f05-16-") as d:
            root = Path(d)
            py_script = root / "pub_dmg.py"
            py_script.write_text(pub_code, encoding="utf-8")

            # F-05 Case 1 & 2: Exact matching receipt placed at barrier (with AND without prior DMG, plus intent-unlink failure!)
            for label, with_prior, fail_intent_unlink in (
                ("no-prior", False, False),
                ("with-prior", True, False),
                ("intent-unlink-fail", False, True),
            ):
                with self.subTest(f05_case=label):
                    out_dir = root / f"f05-{label}"
                    out_dir.mkdir()
                    stage_dir = out_dir / ".stage"
                    stage_dir.mkdir()
                    out_dmg = out_dir / "FluxMarkdown.dmg"
                    out_sha = out_dir / "FluxMarkdown.dmg.sha256"
                    if with_prior:
                        out_dmg.write_bytes(b"OLD_DMG_BYTES")
                    staged_dmg = stage_dir / "cand.dmg"
                    new_bytes = f"NEW_DMG_{label}".encode() * 32
                    staged_dmg.write_bytes(new_bytes)
                    st = os.lstat(staged_dmg)
                    new_sha = hashlib.sha256(new_bytes).hexdigest()
                    snap_json = json.dumps({"dev": st.st_dev, "ino": st.st_ino, "size": st.st_size, "sha256": new_sha})
                    ready_f = root / f"ready-{label}"
                    rel_f = root / f"rel-{label}"
                    expected_receipt = json.dumps({"dmg_path": str(out_dmg), "sha256": new_sha, "size": st.st_size}, sort_keys=True) + "\n"

                    def _barrier():
                        dl = time.monotonic() + 10.0
                        while time.monotonic() < dl and not ready_f.exists():
                            time.sleep(0.02)
                        out_sha.write_text(expected_receipt, encoding="utf-8")
                        rel_f.write_text("go\n", encoding="utf-8")

                    th = threading.Thread(target=_barrier, daemon=True)
                    th.start()
                    env = {
                        **os.environ,
                        "FLUX_TEST_DMG_READY_FILE": str(ready_f),
                        "FLUX_TEST_DMG_RELEASE_FILE": str(rel_f),
                    }
                    if fail_intent_unlink:
                        env["FLUX_TEST_FAIL_DMG_INTENT_UNLINK"] = "1"
                    r = subprocess.run(
                        [sys.executable, "-B", str(py_script), str(staged_dmg), str(out_dmg), snap_json, str(out_sha)],
                        env=env, capture_output=True, text=True, timeout=20,
                    )
                    th.join(timeout=5)
                    self.assertNotEqual(r.returncode, 0)
                    # CRITICAL F-05: Verified DMG + receipt pair MUST remain intact and matching (NEVER rolled back)!
                    self.assertTrue(out_dmg.is_file(), f"F-05 ({label}): Committed DMG must NOT be rolled back")
                    self.assertTrue(out_sha.is_file())
                    self.assertEqual(hashlib.sha256(out_dmg.read_bytes()).hexdigest(), new_sha)
                    self.assertEqual(out_sha.read_text(encoding="utf-8"), expected_receipt)
                    if fail_intent_unlink:
                        self.assertTrue((out_dir / ".FluxMarkdown.dmg.pub-intent.json").is_file())

            # F-05 Control: Genuinely mismatched receipt at barrier MUST roll back DMG!
            out_mis = root / "f05-mismatch"
            out_mis.mkdir()
            st_dir = out_mis / ".stage"
            st_dir.mkdir()
            out_dmg_m = out_mis / "FluxMarkdown.dmg"
            out_sha_m = out_mis / "FluxMarkdown.dmg.sha256"
            cand_m = st_dir / "cand.dmg"
            b_m = b"NEW_DMG_MISMATCH" * 16
            cand_m.write_bytes(b_m)
            stm = os.lstat(cand_m)
            sham = hashlib.sha256(b_m).hexdigest()
            snap_m = json.dumps({"dev": stm.st_dev, "ino": stm.st_ino, "size": stm.st_size, "sha256": sham})
            ready_m = root / "ready-m"
            rel_m = root / "rel-m"

            def _barrier_mismatch():
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl and not ready_m.exists():
                    time.sleep(0.02)
                out_sha_m.write_text(json.dumps({"dmg_path": str(out_dmg_m), "sha256": "0" * 64, "size": 1}) + "\n", encoding="utf-8")
                rel_m.write_text("go\n", encoding="utf-8")

            tm = threading.Thread(target=_barrier_mismatch, daemon=True)
            tm.start()
            rm = subprocess.run(
                [sys.executable, "-B", str(py_script), str(cand_m), str(out_dmg_m), snap_m, str(out_sha_m)],
                env={**os.environ, "FLUX_TEST_DMG_READY_FILE": str(ready_m), "FLUX_TEST_DMG_RELEASE_FILE": str(rel_m)},
                capture_output=True, text=True, timeout=20,
            )
            tm.join(timeout=5)
            self.assertNotEqual(rm.returncode, 0)
            self.assertFalse(out_dmg_m.exists(), "F-05 control: Mismatched receipt must still roll back unverified DMG")

            # F-16: Deferred SIGINT/SIGTERM/SIGHUP after commit MUST exit 130/143/129 with pair intact!
            for env_flag, expected_rc in (
                ("FLUX_TEST_SIGINT_AFTER_DMG_RECEIPT_COMMIT", 130),
                ("FLUX_TEST_SIGTERM_AFTER_DMG_RECEIPT_COMMIT", 143),
                ("FLUX_TEST_SIGHUP_AFTER_DMG_RECEIPT_COMMIT", 129),
            ):
                with self.subTest(f16_sig=env_flag):
                    od = root / f"f16-{expected_rc}"
                    od.mkdir()
                    sd = od / ".stage"
                    sd.mkdir()
                    cand = sd / "cand.dmg"
                    bs = f"F16_{expected_rc}".encode() * 32
                    cand.write_bytes(bs)
                    st = os.lstat(cand)
                    sh = hashlib.sha256(bs).hexdigest()
                    sj = json.dumps({"dev": st.st_dev, "ino": st.st_ino, "size": st.st_size, "sha256": sh})
                    odmg = od / "FluxMarkdown.dmg"
                    osha = od / "FluxMarkdown.dmg.sha256"
                    rsig = subprocess.run(
                        [sys.executable, "-B", str(py_script), str(cand), str(odmg), sj, str(osha)],
                        env={**os.environ, env_flag: "1"},
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertEqual(rsig.returncode, expected_rc, f"F-16: Expected {expected_rc}, got {rsig.returncode}: {rsig.stderr}")
                    self.assertEqual(hashlib.sha256(odmg.read_bytes()).hexdigest(), sh)
                    self.assertIn(sh, osha.read_text(encoding="utf-8"))
                    self.assertNotIn("DMG created successfully", rsig.stdout)

    # ------------------------------------------------------------------
    # F-06 (P0): Makefile app target never truncates/deletes checkout build_error.log
    # ------------------------------------------------------------------
    def test_f06_makefile_app_preserves_preexisting_build_error_log_and_symlinks(self) -> None:
        mk_text = (ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertNotIn("build_error.log", mk_text, "F-06: Makefile must not touch fixed checkout build_error.log")

        with tempfile.TemporaryDirectory(prefix="flux-r42-f06-") as d:
            tmp = Path(d)
            shutil.copy2(ROOT / "Makefile", tmp / "Makefile")
            scripts_dir = tmp / "scripts"
            scripts_dir.mkdir()
            _make_exec(scripts_dir / "check-build-toolchain.sh", "#!/bin/sh\nexit 0\n")
            wr = tmp / "web-renderer"
            (wr / "node_modules").mkdir(parents=True)
            (wr / "package.json").write_text("{}", encoding="utf-8")
            (wr / "package-lock.json").write_text("{}", encoding="utf-8")
            (wr / "node_modules" / ".dependencies-installed").write_text("ok", encoding="utf-8")
            (tmp / ".version").write_text("1.66.973\n", encoding="utf-8")

            stub_bin = tmp / "bin"
            _make_exec(stub_bin / "npm", "#!/bin/sh\nexit 0\n")
            _make_exec(stub_bin / "xcodegen", "#!/bin/sh\nexit 0\n")
            _make_exec(
                stub_bin / "xcodebuild",
                "#!/bin/sh\nif [ \"${FAIL_BUILD:-0}\" = \"1\" ]; then echo \"BUILD_ERR_${TAG:-1}\" >&2; exit 1; fi\nexit 0\n",
            )
            env = {**os.environ, "PATH": f"{stub_bin}:{os.environ.get('PATH', '')}"}

            # Regular sentinel file + symlink sentinel target
            sentinel = tmp / "build_error.log"
            sentinel.write_text("DO_NOT_TRUNCATE_ME\n", encoding="utf-8")
            r_ok = subprocess.run(["make", "app"], cwd=tmp, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "DO_NOT_TRUNCATE_ME\n")

            # Symlink sentinel + concurrent failing builds (R44 F-30: scoped process-group cleanup)
            real_target = tmp / "external-target.log"
            real_target.write_text("SYMLINK_REFERENT_SAFE\n", encoding="utf-8")
            sentinel.unlink()
            sentinel.symlink_to(real_target)
            with ql_test_isolation.ScopedProcessGroup() as spg:
                p1 = spg.popen(["make", "app"], cwd=tmp, env={**env, "FAIL_BUILD": "1", "TAG": "A"}, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                p2 = spg.popen(["make", "app"], cwd=tmp, env={**env, "FAIL_BUILD": "1", "TAG": "B"}, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                o1, e1 = p1.communicate(timeout=20)
                o2, e2 = p2.communicate(timeout=20)
            self.assertNotEqual(p1.returncode, 0)
            self.assertNotEqual(p2.returncode, 0)
            self.assertIn("BUILD_ERR_A", o1 + e1)
            self.assertIn("BUILD_ERR_B", o2 + e2)
            self.assertTrue(sentinel.is_symlink(), "F-06: Pre-existing build_error.log symlink must survive")
            self.assertEqual(real_target.read_text(encoding="utf-8"), "SYMLINK_REFERENT_SAFE\n")

    # ------------------------------------------------------------------
    # F-09 (P1): asset-closure.py rejects zero-byte and altered packaged modules against production dist
    # ------------------------------------------------------------------
    def test_f09_asset_closure_rejects_empty_and_altered_packaged_assets(self) -> None:
        ac = _load_py_module("ac_r42_f09", ROOT / "scripts" / "issue64" / "asset-closure.py")
        renderer = ROOT / "web-renderer"
        dist = renderer / "dist"
        if not (dist / "index.html").is_file():
            self.skipTest("web-renderer/dist not built")

        with tempfile.TemporaryDirectory(prefix="flux-r42-f09-") as d:
            tmp = Path(d)
            pkg = tmp / "pkg"
            shutil.copytree(dist, pkg)

            # Control: identical copy passes against reference_dist
            ok_res = ac.verify_bundle(pkg, renderer, extension_mode=False, reference_dist=dist)
            self.assertGreater(ok_res["verifiedAgainstReferenceDist"], 40)

            manifest = json.loads((pkg / ".vite" / "manifest.json").read_text(encoding="utf-8"))
            entry_file = pkg / manifest["index.html"]["file"]
            entry_orig = entry_file.read_bytes()

            # 1) Zero-byte entry script MUST fail (even without reference_dist!)
            entry_file.write_bytes(b"")
            with self.assertRaises(ValueError):
                ac.verify_bundle(pkg, renderer, extension_mode=False)

            # 2) Nonempty altered entry script MUST fail against reference_dist!
            entry_file.write_bytes(b"console.log('tampered');\n")
            with self.assertRaises(ValueError):
                ac.verify_bundle(pkg, renderer, extension_mode=False, reference_dist=dist)
            entry_file.write_bytes(entry_orig)

            # 3) Zero-byte and altered dynamic glyph module MUST fail!
            glyph_key = next(k for k in manifest if k.startswith("node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/"))
            glyph_file = pkg / manifest[glyph_key]["file"]
            glyph_orig = glyph_file.read_bytes()
            glyph_file.write_bytes(b"")
            with self.assertRaises(ValueError):
                ac.verify_bundle(pkg, renderer, extension_mode=False)
            glyph_file.write_bytes(b"export default {};\n")
            with self.assertRaises(ValueError):
                ac.verify_bundle(pkg, renderer, extension_mode=False, reference_dist=dist)
            glyph_file.write_bytes(glyph_orig)

            # 4) Valid stripped extension copy passes against reference_dist!
            ext_pkg = tmp / "ext_pkg"
            shutil.copytree(dist, ext_pkg)
            for p in list((ext_pkg / "assets").rglob("*")):
                if p.is_file() and ac.is_host_only_typst_asset(p.relative_to(ext_pkg).as_posix()):
                    p.unlink()
            ext_res = ac.verify_bundle(ext_pkg, renderer, extension_mode=True, reference_dist=dist)
            self.assertEqual(ext_res["mode"], "extension")
            self.assertGreater(ext_res["verifiedAgainstReferenceDist"], 40)

    # ------------------------------------------------------------------
    # F-10 (P1): CI enforces full matrix across BOTH interpreters + Node suite discovery guard
    # ------------------------------------------------------------------
    def test_f10_ci_matrix_and_node_suite_guards_reject_omissions_and_partial_runs(self) -> None:
        ci_text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        # 1) Extract PY_MATRIX_GUARD and verify complete 4-field distinct-interpreter matrix passes,
        # missing interpreter/suite fails, partial fails, and 3-field identity-less records fail (R44 F-10)!
        m_mat = re.search(r"python3 - \"\$\{executed_matrix_records\[@\]\}\" <<'PY_MATRIX_GUARD'\n(.*?)\n\s*PY_MATRIX_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_mat, "F-10: Missing PY_MATRIX_GUARD in ci.yml")
        mat_code = textwrap.dedent(m_mat.group(1))
        discovered_py = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.py"))
        m_formula = re.search(r"brew install[^\n]*\bpython@(\d+\.\d+)\b", ci_text)
        self.assertIsNotNone(m_formula, "F-10: CI workflow must declare an explicit Homebrew python@X.Y formula")
        declared_py_ver = m_formula.group(1)
        self.assertEqual(declared_py_ver, "3.14", "F-10: CI Homebrew Python formula must match advertised 3.14 compatibility column")
        declared_path_py = f"/opt/homebrew/bin/python{declared_py_ver}"
        full_records = (
            [f"path-python3|full|{s}|{declared_path_py}" for s in discovered_py]
            + [f"apple-python3|full|{s}|/usr/bin/python3" for s in discovered_py]
        )
        guard_env = _clean_git_env(
            EXPECTED_PATH_PY_REAL=declared_path_py,
            EXPECTED_APPLE_PY_REAL="/usr/bin/python3",
            EXPECTED_PATH_PY_VER=declared_py_ver,
            EXPECTED_APPLE_PY_VER="3.9",
        )

        r_ok = subprocess.run([sys.executable, "-c", mat_code, *full_records], cwd=ROOT, env=guard_env, capture_output=True, text=True)
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

        # Missing one apple-python3 suite -> MUST FAIL!
        r_miss = subprocess.run([sys.executable, "-c", mat_code, *full_records[:-1]], cwd=ROOT, env=guard_env, capture_output=True, text=True)
        self.assertNotEqual(r_miss.returncode, 0)
        self.assertIn("apple-python3", r_miss.stderr)

        # Selected-method/partial run instead of full -> MUST FAIL!
        partial_records = full_records[:-1] + [f"apple-python3|partial|{discovered_py[-1]}|/usr/bin/python3"]
        r_part = subprocess.run([sys.executable, "-c", mat_code, *partial_records], cwd=ROOT, env=guard_env, capture_output=True, text=True)
        self.assertNotEqual(r_part.returncode, 0)

        # 3-field records missing executable identity -> MUST FAIL (R44 F-10)!
        no_id_records = [f"path-python3|full|{s}" for s in discovered_py] + [f"apple-python3|full|{s}" for s in discovered_py]
        r_noid = subprocess.run([sys.executable, "-c", mat_code, *no_id_records], cwd=ROOT, env=guard_env, capture_output=True, text=True)
        self.assertNotEqual(r_noid.returncode, 0)

        # 2) Extract PY_NODE_GUARD and verify complete Node list passes and unregistered Node file fails!
        m_node = re.search(r"python3 - \"\$\{executed_node_suites\[@\]\}\" <<'PY_NODE_GUARD'\n(.*?)\n\s*PY_NODE_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_node, "F-10: Missing PY_NODE_GUARD in ci.yml")
        node_code = textwrap.dedent(m_node.group(1))
        discovered_cjs = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.cjs"))
        r_nok = subprocess.run([sys.executable, "-c", node_code, *discovered_cjs], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(r_nok.returncode, 0, r_nok.stderr)
        r_nmiss = subprocess.run([sys.executable, "-c", node_code, *discovered_cjs[:-1]], cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(r_nmiss.returncode, 0)
        self.assertIn(discovered_cjs[-1], r_nmiss.stderr)

    # ------------------------------------------------------------------
    # F-11 (P1) & F-26 (P3): update-homebrew-cask.sh --refresh-handoff-base tree check & quoted command
    # ------------------------------------------------------------------
    def test_f11_and_f26_refresh_handoff_base_rejects_ls_tree_errors_and_quotes_tap_paths(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r42-f11-26-") as d:
            tmp = Path(d)
            origin = tmp / "origin.git"
            tap = tmp / "Tap's Checkout Dir"
            git_env = _clean_git_env()
            subprocess.run(["git", "init", "--bare", str(origin)], env=git_env, check=True, capture_output=True)
            subprocess.run(["git", "clone", str(origin), str(tap)], env=git_env, check=True, capture_output=True)
            subprocess.run(["git", "-C", str(tap), "config", "user.email", "t@example.com"], env=git_env, check=True)
            subprocess.run(["git", "-C", str(tap), "config", "user.name", "Test"], env=git_env, check=True)
            subprocess.run(["git", "-C", str(tap), "checkout", "-b", "master"], env=git_env, check=True, capture_output=True)
            (tap / "Casks").mkdir()
            (tap / "Drafts").mkdir()
            (tap / "Casks" / "flux-markdown.rb").write_text('cask "flux-markdown" do\n  version "1.0.0"\nend\n', encoding="utf-8")
            (tap / "Drafts" / "flux-markdown-official.rb").write_text('cask "flux-markdown" do\n  version "1.0.0"\nend\n', encoding="utf-8")
            subprocess.run(["git", "-C", str(tap), "add", "."], env=git_env, check=True)
            subprocess.run(["git", "-C", str(tap), "commit", "-m", "base"], env=git_env, check=True, capture_output=True)
            base_oid = subprocess.check_output(["git", "-C", str(tap), "rev-parse", "HEAD"], env=git_env, text=True).strip()
            subprocess.run(["git", "-C", str(tap), "push", "-u", "origin", "master"], env=git_env, check=True, capture_output=True)

            # Fast-forward unrelated commit on origin/master
            (tap / "README.md").write_text("unrelated\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(tap), "add", "README.md"], env=git_env, check=True)
            subprocess.run(["git", "-C", str(tap), "commit", "-m", "unrelated"], env=git_env, check=True, capture_output=True)
            subprocess.run(["git", "-C", str(tap), "push", "origin", "master"], env=git_env, check=True, capture_output=True)
            ff_oid = subprocess.check_output(["git", "-C", str(tap), "rev-parse", "HEAD"], env=git_env, text=True).strip()
            subprocess.run(["git", "-C", str(tap), "reset", "--hard", base_oid], env=git_env, check=True, capture_output=True)

            ver = "9.99.999"
            pending = tap / f".flux-cask-pending-v{ver}.json"
            handoff_bytes = (json.dumps({
                "schema_version": 2,
                "version": ver,
                "tap_has_origin": True,
                "tap_repo": "xykong/homebrew-tap",
                "expected_base_oid": base_oid,
                "local_test_origin": True,
            }, indent=2, sort_keys=True) + "\n").encode("utf-8")
            pending.write_bytes(handoff_bytes)

            # F-11: Failing git ls-tree double MUST reject refresh and leave handoff byte-identical!
            real_git = shutil.which("git")
            assert real_git is not None
            fake_bin = tmp / "fake-git-bin"
            _make_exec(
                fake_bin / "git",
                "#!/bin/sh\n"
                'for a in "$@"; do if [ "$a" = "ls-tree" ]; then exit 128; fi; done\n'
                f'exec {json.dumps(real_git)} "$@"\n',
            )
            r_err = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/update-homebrew-cask.sh"), "--refresh-handoff-base", ver],
                cwd=str(ROOT),
                env=_clean_git_env(
                    PATH=f"{fake_bin}:{os.environ.get('PATH', '')}",
                    HOMEBREW_TAP_DIR=str(tap),
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN="1",
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_err.returncode, 0, "F-11: Failing ls-tree must reject handoff refresh")
            self.assertEqual(pending.read_bytes(), handoff_bytes, "F-11: Handoff must remain byte-identical on ls-tree error")

            # F-11 + F-26: Genuine unrelated fast-forward with space + apostrophe path succeeds and prints replayable quoted command!
            other_cwd = tmp / "other-cwd"
            other_cwd.mkdir()
            rel_tap = os.path.relpath(tap, other_cwd)
            r_ok = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/update-homebrew-cask.sh"), "--refresh-handoff-base", ver],
                cwd=str(other_cwd),
                env=_clean_git_env(
                    HOMEBREW_TAP_DIR=rel_tap,
                    FLUX_ALLOW_LOCAL_TAP_ORIGIN="1",
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ok.returncode, 0, f"F-11/F-26 refresh failed:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertEqual(json.loads(pending.read_text(encoding="utf-8"))["expected_base_oid"], ff_oid)
            # Extract printed continuation line and verify shell parsing & absolute tap path from another directory!
            cont_lines = [ln.strip() for ln in r_ok.stdout.splitlines() if "--resume-manual" in ln]
            self.assertTrue(cont_lines, f"F-26: Missing continuation command in stdout:\n{r_ok.stdout}")
            cont_cmd = cont_lines[-1]
            # Replay printed continuation with stubbed script path via bash -c from unrelated cwd!
            probe_cmd = cont_cmd.replace(
                str(ROOT / "scripts/update-homebrew-cask.sh"),
                str(_make_exec(tmp / "echo-args.sh", '#!/bin/sh\nprintf "TAP=%s|ARGS=%s\\n" "$HOMEBREW_TAP_DIR" "$*"\n')),
            )
            r_replay = subprocess.run(["/bin/bash", "-c", probe_cmd], cwd=str(tmp), capture_output=True, text=True, timeout=10)
            self.assertEqual(r_replay.returncode, 0, r_replay.stderr)
            self.assertIn(f"TAP={os.path.realpath(str(tap))}|ARGS=--resume-manual {ver}", r_replay.stdout)

    # ------------------------------------------------------------------
    # F-12 (P1): check-links.sh & Issue 64 scripts isolate GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE
    # ------------------------------------------------------------------
    def test_f12_check_links_and_issue64_scripts_ignore_caller_git_env_overrides(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r42-f12-") as d:
            tmp = Path(d)
            repo_a = tmp / "repoA"
            repo_b = tmp / "repoB"
            git_env = _clean_git_env()
            for r in (repo_a, repo_b):
                r.mkdir()
                subprocess.run(["git", "init", "-b", "master"], cwd=r, env=git_env, check=True, capture_output=True)
                subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=r, env=git_env, check=True)
                subprocess.run(["git", "config", "user.name", "Test"], cwd=r, env=git_env, check=True)

            # Repo B has only one clean doc; Repo A has that clean doc + a broken link doc!
            (repo_b / "README.md").write_text("# Clean B\n", encoding="utf-8")
            subprocess.run(["git", "add", "README.md"], cwd=repo_b, env=git_env, check=True)
            subprocess.run(["git", "commit", "-m", "init B"], cwd=repo_b, env=git_env, check=True, capture_output=True)

            (repo_a / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts" / "check-links.sh", repo_a / "scripts" / "check-links.sh")
            (repo_a / "web-renderer").mkdir()
            (repo_a / "web-renderer" / "node_modules").symlink_to(ROOT / "web-renderer" / "node_modules")
            (repo_a / "README.md").write_text("# Clean A\n", encoding="utf-8")
            (repo_a / "BROKEN.md").write_text("[Missing](does-not-exist.md)\n", encoding="utf-8")
            subprocess.run(["git", "add", "README.md", "BROKEN.md", "scripts/check-links.sh"], cwd=repo_a, env=git_env, check=True)
            subprocess.run(["git", "commit", "-m", "init A"], cwd=repo_a, env=git_env, check=True, capture_output=True)

            # Run check-links.sh from repoA with GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE pointing to repoB!
            polluted_env = _clean_git_env(
                GIT_DIR=str(repo_b / ".git"),
                GIT_WORK_TREE=str(repo_b),
                GIT_INDEX_FILE=str(repo_b / ".git" / "index"),
            )
            r_links = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts" / "check-links.sh")],
                cwd=str(repo_a), env=polluted_env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_links.returncode, 0, "F-12: check-links.sh must catch broken link in repoA despite repoB GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE")
            self.assertIn("BROKEN.md", r_links.stdout + r_links.stderr)

            # Verify Issue 64 scripts also strip Git override env vars and check git top-level!
            for rel in ("scripts/test-issue64-product-export.sh", "scripts/test-issue64-math.sh"):
                txt = (ROOT / rel).read_text(encoding="utf-8")
                self.assertIn("unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE", txt, f"F-12: {rel} must unset git env overrides")
                self.assertIn("rev-parse --show-toplevel", txt, f"F-12: {rel} must verify git top-level")

    # ------------------------------------------------------------------
    # F-13 (P1) & F-28 (P3): ql-bench.sh PNG validation & stdin statistics mode
    # ------------------------------------------------------------------
    def test_f13_and_f28_ql_bench_png_validator_and_stdin_stats(self) -> None:
        ql_src = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
        m_val = re.search(r"(    def validate_png_thumbnail\(png_path: Path\).*?        return \(True, f\"\{width\}x\{height\}\"\))", ql_src, re.S)
        m_stats = re.search(r"compute_stats_json\(\)\s*\{\n(.*?\nPYEOF)\n\}\n", ql_src, re.S)
        self.assertIsNotNone(m_val, "F-13: Missing Python validate_png_thumbnail in ql-bench.sh")
        self.assertIsNotNone(m_stats, "F-28: Missing compute_stats_json in ql-bench.sh")

        val_ns = {"Path": Path}
        exec(textwrap.dedent(m_val.group(1)), val_ns)
        validate_png_thumbnail = val_ns["validate_png_thumbnail"]

        with tempfile.TemporaryDirectory(prefix="flux-r42-f13-28-") as d:
            tmp = Path(d)
            helper_sh = tmp / "ql-helpers.sh"
            helper_sh.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                f"compute_stats_json() {{\n{m_stats.group(1)}\n}}\n"
                'cmd="$1"; shift\n"$cmd" "$@"\n',
                encoding="utf-8",
            )
            helper_sh.chmod(0o755)

            # F-13 PNG cases
            cases = [
                ("valid", _make_1x1_rgba_png(), True),
                ("split-idat", _make_1x1_rgba_png(split_idat=True), True),
                ("dup-ihdr", _make_1x1_rgba_png(extra_chunks_after_ihdr=[_png_chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0))]), False),
                ("unknown-critical", _make_1x1_rgba_png(extra_chunks_after_ihdr=[_png_chunk(b"TEST", b"1234")]), False),
                ("second-zlib-stream", _make_1x1_rgba_png(append_second_zlib=True), False),
                ("trailing-after-iend", _make_1x1_rgba_png(trailing_bytes=b"EXTRA"), False),
            ]
            for name, payload, expect_ok in cases:
                with self.subTest(png=name):
                    p = tmp / f"{name}.png"
                    p.write_bytes(payload)
                    ok, info = validate_png_thumbnail(p)
                    if expect_ok:
                        self.assertTrue(ok, f"F-13 ({name}): valid PNG rejected: {info}")
                    else:
                        self.assertFalse(ok, f"F-13 ({name}): malformed PNG accepted: {info}")

            # F-28 stdin stats vs CSV vs file + empty stdin
            r_csv = subprocess.run(["/bin/bash", str(helper_sh), "compute_stats_json", "1,2,3"], capture_output=True, text=True, check=True)
            r_stdin = subprocess.run(["/bin/bash", str(helper_sh), "compute_stats_json", "-"], input="1,2,3\n", capture_output=True, text=True, check=True)
            sf = tmp / "samples.txt"
            sf.write_text("1\n2\n3\n", encoding="utf-8")
            r_file = subprocess.run(["/bin/bash", str(helper_sh), "compute_stats_json", "--file", str(sf)], capture_output=True, text=True, check=True)
            r_empty = subprocess.run(["/bin/bash", str(helper_sh), "compute_stats_json", "-"], input="", capture_output=True, text=True, check=True)
            self.assertEqual(json.loads(r_stdin.stdout), json.loads(r_csv.stdout), "F-28: stdin mode must match CSV mode")
            self.assertEqual(json.loads(r_stdin.stdout), json.loads(r_file.stdout), "F-28: stdin mode must match file mode")
            self.assertEqual(json.loads(r_stdin.stdout)["n"], 3)
            self.assertEqual(json.loads(r_empty.stdout), {})

    # ------------------------------------------------------------------
    # F-15 (P2): generate-appcast.sh identical fast path preserves parent directory identity checks
    # ------------------------------------------------------------------
    def test_f15_generate_appcast_identical_fast_path_uses_full_snapshot_loader(self) -> None:
        gen_src = (ROOT / "scripts" / "generate-appcast.sh").read_text(encoding="utf-8")
        # Extract identical-entry branch and verify it delegates straight to _wai._snapshot_digest_output!
        self.assertIn("_snap = _wai._snapshot_digest_output(_appcast_p, Path(out_sha_file))", gen_src)
        self.assertNotIn('_sd = json.loads(_snap_raw)', gen_src, "F-15: Must not strip parent identity fields via partial dict rebuild")

        wai = _load_py_module("wai_r42_f15", ROOT / "scripts" / "write-appcast-item.py")
        with tempfile.TemporaryDirectory(prefix="flux-r42-f15-") as d:
            tmp = Path(d)
            appcast = tmp / "appcast.xml"
            appcast.write_text("<rss/>", encoding="utf-8")

            # Case 1: Rotate real parent directory between snapshot and publish -> MUST FAIL without depositing receipt!
            dir_a = tmp / "dir-a"
            dir_a.mkdir()
            receipt_a = dir_a / "appcast.sha256"
            st_a = os.stat(dir_a)
            snap_env_a = json.dumps({
                "raw_path": str(receipt_a),
                "path_real": os.path.realpath(str(receipt_a)),
                "parent_real": os.path.realpath(str(dir_a)),
                "parent_dev_ino": [st_a.st_dev, st_a.st_ino],
                "existed": False,
                "dev_ino": None,
                "bytes_b64": "",
            })
            # Replace dir-a with a brand new empty directory at the same path!
            dir_a.rename(tmp / "dir-a-old")
            dir_a.mkdir()
            old_env = os.environ.get("APPCAST_RECEIPT_SNAPSHOT_JSON")
            try:
                os.environ["APPCAST_RECEIPT_SNAPSHOT_JSON"] = snap_env_a
                with self.assertRaises(ValueError):
                    wai._snapshot_digest_output(appcast, receipt_a)
                self.assertFalse(receipt_a.exists())

                # Case 2: Retarget parent symlink -> MUST FAIL!
                real1 = tmp / "real1"
                real2 = tmp / "real2"
                real1.mkdir()
                real2.mkdir()
                link_dir = tmp / "link-parent"
                link_dir.symlink_to(real1)
                receipt_l = link_dir / "appcast.sha256"
                st_r1 = os.stat(real1)
                os.environ["APPCAST_RECEIPT_SNAPSHOT_JSON"] = json.dumps({
                    "raw_path": str(receipt_l),
                    "path_real": os.path.realpath(str(receipt_l)),
                    "parent_real": os.path.realpath(str(link_dir)),
                    "parent_dev_ino": [st_r1.st_dev, st_r1.st_ino],
                    "existed": False,
                    "dev_ino": None,
                    "bytes_b64": "",
                })
                link_dir.unlink()
                link_dir.symlink_to(real2)
                with self.assertRaises(ValueError):
                    wai._snapshot_digest_output(appcast, receipt_l)
                self.assertFalse(receipt_l.exists())

                # Case 3: Unchanged directory control -> SUCCEEDS!
                dir_ok = tmp / "dir-ok"
                dir_ok.mkdir()
                receipt_ok = dir_ok / "appcast.sha256"
                st_ok = os.stat(dir_ok)
                os.environ["APPCAST_RECEIPT_SNAPSHOT_JSON"] = json.dumps({
                    "raw_path": str(receipt_ok),
                    "path_real": os.path.realpath(str(receipt_ok)),
                    "parent_real": os.path.realpath(str(dir_ok)),
                    "parent_dev_ino": [st_ok.st_dev, st_ok.st_ino],
                    "existed": False,
                    "dev_ino": None,
                    "bytes_b64": "",
                })
                snap_ok = wai._snapshot_digest_output(appcast, receipt_ok)
                wai._verify_digest_snapshot_unchanged(appcast, receipt_ok, snap_ok)
            finally:
                if old_env is None:
                    os.environ.pop("APPCAST_RECEIPT_SNAPSHOT_JSON", None)
                else:
                    os.environ["APPCAST_RECEIPT_SNAPSHOT_JSON"] = old_env

    # ------------------------------------------------------------------
    # F-17 (P2): build-release-remotely.sh rejects short/page-cap-truncated listings as unique
    # ------------------------------------------------------------------
    def test_f17_remote_dispatch_reconcile_rejects_truncated_and_capped_listings(self) -> None:
        src = (ROOT / "scripts" / "build-release-remotely.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"(def _parse_iso_utc.*?)(?=\ndef _normalize_repo_name)", src, re.S)
        self.assertIsNotNone(m_fn)
        fn_src = m_fn.group(1)

        def run_reconcile(pages_by_num, *, per_page=100, started_at=""):
            visited_pages: list[int] = []
            ns = {
                "datetime": __import__("datetime"),
                "json": json,
                "os": os,
                "re": re,
                "target_repo": "xykong/flux-markdown",
                "expected_commit": "a" * 40,
                "remaining_budget": lambda: 60.0,
            }

            def fake_run_bounded(argv):
                ep = argv[-1]
                qs = urllib.parse.parse_qs(urllib.parse.urlsplit(ep).query)
                pno = int(qs["page"][0]) if "page" in qs else 1
                visited_pages.append(pno)
                payload = pages_by_num(pno)
                return 0, json.dumps(payload), ""

            ns["run_bounded"] = fake_run_bounded
            old_ps = os.environ.get("FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE")
            os.environ["FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE"] = str(per_page)
            try:
                exec(fn_src, ns)
                return ns["reconcile_pending_dispatch"]("tok123", started_at), visited_pages
            finally:
                if old_ps is None:
                    os.environ.pop("FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE", None)
                else:
                    os.environ["FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE"] = old_ps

        match_row = {"id": 1001, "head_sha": "a" * 40, "display_title": "Release [tok123]", "html_url": "https://example/1001", "created_at": "2026-12-27T12:00:00Z"}
        match_row_2 = {"id": 1002, "head_sha": "a" * 40, "display_title": "Release [tok123]", "html_url": "https://example/1002", "created_at": "2026-12-27T12:00:00Z"}
        other_row = lambda rid, ts="2026-12-27T12:00:00Z": {"id": rid, "head_sha": "b" * 40, "display_title": "Other", "html_url": f"https://example/{rid}", "created_at": ts}

        # 1) Short page inconsistent with total_count=2 -> MUST return transient-error (NOT found!)
        (st1, _, _, _), pages1 = run_reconcile(lambda p: {"total_count": 2, "workflow_runs": [match_row]})
        self.assertEqual(st1, "transient-error", "F-17: Short page with total_count=2 must not return found")
        self.assertEqual(pages1, [1])

        # 2) Exhausts 50-page cap with no cutoff -> MUST visit pages 1..50 and return transient-error (NOT found!)
        (st2, _, _, _), pages2 = run_reconcile(
            lambda p: {"total_count": 5001, "workflow_runs": [match_row] if p == 1 else [other_row(2000 + p)]},
            per_page=1,
            started_at="",
        )
        self.assertEqual(st2, "transient-error", "F-17: Hitting 50-page cap without cutoff must not return found")
        self.assertEqual(pages2, list(range(1, 51)), "R43 F-24: Must visit distinct pages 1..50 (never parse per_page=1 as page=1)")

        # 3) Repeated/empty second page (seen distinct < total_count) -> transient-error!
        (st3, _, _, _), pages3 = run_reconcile(
            lambda p: {"total_count": 5, "workflow_runs": [match_row] if p == 1 else []},
            per_page=1,
        )
        self.assertEqual(st3, "transient-error")
        self.assertEqual(pages3, [1, 2])

        # 4) True unique match at verified end -> found!
        (st4, rid4, _, _), pages4 = run_reconcile(lambda p: {"total_count": 1, "workflow_runs": [match_row]})
        self.assertEqual((st4, rid4), ("found", "1001"))
        self.assertEqual(pages4, [1])

        # 5) Verified date cutoff reached with 1 match -> found!
        (st5, rid5, _, _), pages5 = run_reconcile(
            lambda p: {"total_count": 500, "workflow_runs": [match_row, other_row(2002, "2026-12-27T10:00:00Z")]},
            per_page=2,
            started_at="2026-12-27T12:00:00Z",
        )
        self.assertEqual((st5, rid5), ("found", "1001"))
        self.assertEqual(pages5, [1])

        # 6) R43 F-24: Duplicate matching dispatch token on a later page MUST be classified as ambiguous!
        (st6, _, _, _), pages6 = run_reconcile(
            lambda p: {"total_count": 2, "workflow_runs": [match_row] if p == 1 else ([match_row_2] if p == 2 else [])},
            per_page=1,
        )
        self.assertEqual(st6, "ambiguous", "R43 F-24: Duplicate matching token on page 2 must be ambiguous")
        self.assertEqual(pages6, [1, 2, 3])

    # ------------------------------------------------------------------
    # F-18 (P2): feishu-upstream-watch.cjs ignores login renames & /pull/ vs /issues/ URL churn
    # ------------------------------------------------------------------
    def test_f18_upstream_watch_ignores_login_and_url_form_changes_but_detects_body_edit(self) -> None:
        js = f"""
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const watch = require({json.dumps(str(ROOT / "scripts/feishu-upstream-watch.cjs"))});
const issue = {{
  title: 'flux-markdown',
  state: 'open',
  state_reason: null,
  labels: [],
  html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/pull/5412',
}};
const cBase = {{
  id: 123,
  user: {{ id: 55, login: 'alice-old' }},
  body: 'Looks good!',
  updated_at: '2026-12-27T10:00:00Z',
  html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/pull/5412#issuecomment-123',
}};
const state = {{}};
const initRes = watch.prepareNextDelivery(state, issue, [cBase], () => {{}}, {{ allowBaselineInit: true }});
assert.equal(initRes.status, 'baseline-initialized');
assert.equal(state.commentDigestVersion, 2);

// 1) Author login rename only -> quiet up-to-date!
const cRenamed = {{ ...cBase, user: {{ id: 55, login: 'alice-renamed' }} }};
const r1 = watch.prepareNextDelivery(state, issue, [cRenamed], () => {{}});
assert.equal(r1.status, 'up-to-date', 'F-18: Author login rename must not prepare edit notification');

// 2) URL /pull/5412 -> /issues/5412 with same fragment -> quiet up-to-date!
const cUrlForm = {{ ...cRenamed, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-123' }};
const r2 = watch.prepareNextDelivery(state, issue, [cUrlForm], () => {{}});
assert.equal(r2.status, 'up-to-date', 'F-18: /pull/ vs /issues/ URL equivalence must not prepare edit notification');

// 3) Legacy v1 state migrates quietly without replaying history!
const legacyV1Digest = crypto.createHash('sha256').update(JSON.stringify(['alice-old', 'Looks good!', cBase.html_url]), 'utf8').digest('hex');
const v1State = {{
  version: 1,
  generation: 5,
  metadata: state.metadata,
  comments: {{ '123': cBase.updated_at }},
  commentDigests: {{ '123': legacyV1Digest }},
}};
const rMig = watch.prepareNextDelivery(v1State, issue, [{{ ...cBase, html_url: cUrlForm.html_url }}], () => {{}});
assert.equal(rMig.status, 'migrated-digests');
assert.equal(v1State.commentDigestVersion, 2);

// 4) Genuine same-second body edit -> prepares exactly one comment_edited notification!
const cEdited = {{ ...cUrlForm, body: 'Looks great with tweak!' }};
const r3 = watch.prepareNextDelivery(state, issue, [cEdited], () => {{}});
assert.equal(r3.status, 'pending-prepared');
assert.equal(state.pending.eventKind, 'comment_edited');
"""
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # ------------------------------------------------------------------
    # F-19 (P2): label-merged-pr.yml ignores quoted titles governed by revert verbs
    # ------------------------------------------------------------------
    def test_f19_label_merged_pr_excludes_reverted_quoted_titles_and_keeps_real_fixes(self) -> None:
        wf_text = (ROOT / ".github" / "workflows" / "label-merged-pr.yml").read_text(encoding="utf-8")
        m_script = re.search(r"script:\s*\|\n(.*?)(?=\n\s*\Z)", wf_text, re.S)
        self.assertIsNotNone(m_script)
        script_body = textwrap.dedent(m_script.group(1))
        js = f"""
const assert = require('node:assert/strict');
const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
const fn = new AsyncFunction('github', 'context', 'core', {json.dumps(script_body)});

async function runBody(body) {{
  const labeled = [];
  const github = {{
    rest: {{
      issues: {{
        get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
        addLabels: async ({{ issue_number, labels }}) => {{ labeled.push([issue_number, labels]); }},
      }},
    }},
  }};
  const context = {{
    repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
    payload: {{
      pull_request: {{
        merged: true,
        number: 999,
        base: {{ ref: 'master' }},
        body,
      }},
      repository: {{ default_branch: 'master' }},
    }},
  }};
  const core = {{ setFailed: (m) => {{ throw new Error(m); }} }};
  await fn(github, context, core);
  return labeled.map(([n]) => n);
}}

(async () => {{
  assert.deepEqual(await runBody('Revert "Fixes #12" and fixes #14'), [14]);
  assert.deepEqual(await runBody('Revert "Fixes #12"'), []);
  assert.deepEqual(await runBody("Reverts 'Closes #21'. Also resolves #22."), [22]);
  assert.deepEqual(await runBody('Fixes #30'), [30]);
}})().catch(err => {{ console.error(err); process.exit(1); }});
"""
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # ------------------------------------------------------------------
    # F-20 (P2): diagnose-quicklook.sh never hangs on FIFO capture replacement & rejects replaced/missing files
    # ------------------------------------------------------------------
    def test_f20_diagnose_quicklook_nonblocking_capture_rejects_fifo_replacement_and_missing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r42-f20-") as d:
            tmp = Path(d)
            fake_bin = tmp / "bin"
            _make_exec(fake_bin / "pluginkit", "#!/bin/sh\necho '+ com.xykong.Markdown.QuickLook(1.0)'\n")
            _make_exec(fake_bin / "defaults", "#!/bin/sh\necho '( \"com.xykong.Markdown.QuickLook\" )'\n")
            _make_exec(fake_bin / "qlmanage", "#!/bin/sh\necho 'ok'\n")
            for mode_env in (
                "FLUX_DIAG_TEST_REPLACE_CAPTURE_WITH_FIFO",
                "FLUX_DIAG_TEST_REPLACE_CAPTURE_WITH_FILE",
                "FLUX_DIAG_TEST_UNLINK_CAPTURE_BEFORE_READ",
            ):
                with self.subTest(capture_fault=mode_env):
                    t0 = time.monotonic()
                    r = subprocess.run(
                        ["/bin/bash", str(ROOT / "scripts/diagnose-quicklook.sh")],
                        cwd=str(ROOT),
                        env={
                            **os.environ,
                            "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                            "FLUX_DIAG_CMD_TIMEOUT": "2",
                            mode_env: "1",
                        },
                        capture_output=True, text=True, timeout=12,
                    )
                    elapsed = time.monotonic() - t0
                    self.assertLess(elapsed, 8.0, f"F-20 ({mode_env}): Capture readback hung ({elapsed:.2f}s)")
                    self.assertNotIn("forged replacement", r.stdout, f"F-20 ({mode_env}): Must not consume replaced capture file")
                    self.assertIn("unavailable", r.stdout.lower(), f"F-20 ({mode_env}): Should mark failed capture unavailable and continue")

    # ------------------------------------------------------------------
    # F-21 (P2) & F-27 (P3): benchmark/js-bench/bench.mjs bounded setup & strict --fixture validation
    # ------------------------------------------------------------------
    def test_f21_and_f27_js_bench_setup_timeouts_and_fixture_arg_validation(self) -> None:
        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").as_uri()
        with tempfile.TemporaryDirectory(prefix="flux-r42-f21-27-") as d:
            fix = Path(d) / "01-mini.md"
            fix.write_text("# Hi\n", encoding="utf-8")
            js = f"""
import assert from 'node:assert/strict';
import {{ benchmarkFixture, parseFixtureFilterArg }} from {json.dumps(bench_url)};

// F-27: Fixture argument parsing
assert.equal(parseFixtureFilterArg([]), null);
assert.equal(parseFixtureFilterArg(['--fixture', '03-medium']), '03-medium');
assert.equal(parseFixtureFilterArg(['--fixture=03-medium']), '03-medium');
for (const bad of [['--fixture'], ['--fixture', ''], ['--fixture', '   '], ['--fixture', '--iterations'], ['--fixture=']]) {{
  assert.throws(() => parseFixtureFilterArg(bad), /Invalid --fixture/);
}}

// F-21 Case 1: Never-resolving browser.newPage() times out cleanly!
const neverBrowser = {{ newPage: () => new Promise(() => {{}}) }};
const t0 = Date.now();
await assert.rejects(
  benchmarkFixture(neverBrowser, 'http://127.0.0.1/index.html', {json.dumps(str(fix))}, '01-mini.md', {{ timeoutMs: 25, closeTimeoutMs: 50, coldWarmupRuns: 0, coldBenchRuns: 1, warmupRuns: 0, benchRuns: 1 }}),
  /timed out/i
);
assert.ok(Date.now() - t0 < 1000, 'F-21: Never-resolving newPage must time out quickly');

// F-21 Case 2: Late-resolving newPage() gets closed automatically!
let lateClosed = false;
let resolveLate;
const lateBrowser = {{
  newPage: () => new Promise(r => {{ resolveLate = r; }}),
}};
await assert.rejects(
  benchmarkFixture(lateBrowser, 'http://127.0.0.1/index.html', {json.dumps(str(fix))}, '01-mini.md', {{ timeoutMs: 25, closeTimeoutMs: 50, coldWarmupRuns: 0, coldBenchRuns: 1, warmupRuns: 0, benchRuns: 1 }}),
  /timed out/i
);
resolveLate({{ close: async () => {{ lateClosed = true; }} }});
await new Promise(r => setTimeout(r, 40));
assert.equal(lateClosed, true, 'F-21: Late-resolving page must be closed after timeout');

// F-21 Case 3: waitForFunction receives options as 3rd arg (2nd arg undefined) AND never-ready renderer times out in both cold & warm!
let seenArgs = null;
let readyPageClosed = false;
const stuckReadyBrowser = {{
  newPage: async () => ({{
    goto: async () => {{}},
    waitForFunction: (...a) => {{ seenArgs = a; return new Promise(() => {{}}); }},
    waitForTimeout: async () => {{}},
    close: async () => {{ readyPageClosed = true; }},
  }}),
}};
await assert.rejects(
  benchmarkFixture(stuckReadyBrowser, 'http://127.0.0.1/index.html', {json.dumps(str(fix))}, '01-mini.md', {{ timeoutMs: 25, closeTimeoutMs: 50, coldWarmupRuns: 0, coldBenchRuns: 1, warmupRuns: 0, benchRuns: 1 }}),
  /timed out/i
);
assert.equal(seenArgs.length, 3, 'F-21: waitForFunction must pass (fn, undefined, {{ timeout }})');
assert.equal(seenArgs[1], undefined);
assert.ok(seenArgs[2] && typeof seenArgs[2].timeout === 'number');
assert.equal(readyPageClosed, true);
"""
            r = subprocess.run(["node", "--input-type=module", "-e", js], capture_output=True, text=True, timeout=20)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    # ------------------------------------------------------------------
    # F-22 (P2): Swift probes validate timeout upfront, arm off-main watchdog immediately, reject FIFO/oversized
    # ------------------------------------------------------------------
    def test_f22_swift_probes_validate_timeout_and_reject_fifo_and_blocked_main_queue(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r42-f22-") as d:
            tmp = Path(d)
            sep_bin = tmp / "separate-call-probe"
            subprocess.run(
                [
                    "swiftc",
                    "-parse-as-library",
                    str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                    str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                    str(ROOT / "scripts/research/issue64-math/separate-call-probe.swift"),
                    "-o", str(sep_bin),
                ],
                check=True, capture_output=True, text=True, timeout=90,
            )
            fifo = tmp / "blocked.fifo"
            os.mkfifo(fifo)
            ok_script = tmp / "s.js"
            ok_script.write_text("return {};\n", encoding="utf-8")
            ok_src = tmp / "doc.md"
            ok_src.write_text("# Hi\n", encoding="utf-8")
            fake_root = tmp / "dist"
            fake_root.mkdir()

            # 1) Malformed timeout -> rejected immediately (exit 2, stage=parse-arguments)
            r_bad_to = subprocess.run(
                [str(sep_bin), "flux-renderer://app/index.html", str(fake_root), str(ok_script), str(ok_src), "not-a-number"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_bad_to.returncode, 2)
            self.assertIn("stage=parse-arguments", r_bad_to.stderr)

            # 2) Missing input -> exit 2, stage=read-source-fixture
            r_miss = subprocess.run(
                [str(sep_bin), "flux-renderer://app/index.html", str(fake_root), str(ok_script), str(tmp / "missing.md"), "2"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_miss.returncode, 2)
            self.assertIn("stage=read-source-fixture", r_miss.stderr)

            # 3) Nonregular FIFO input (no writer) -> rejected immediately without hanging!
            t0 = time.monotonic()
            r_fifo = subprocess.run(
                [str(sep_bin), "flux-renderer://app/index.html", str(fake_root), str(fifo), str(ok_src), "2"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_fifo.returncode, 2)
            self.assertLess(time.monotonic() - t0, 3.0)
            self.assertIn("not a regular file", r_fifo.stderr)

            # 4) Blocked main queue -> off-main watchdog terminates promptly with exit 124!
            t1 = time.monotonic()
            r_blk = subprocess.run(
                [str(sep_bin), "flux-renderer://app/index.html", str(fake_root), str(ok_script), str(ok_src), "0.3"],
                env={**os.environ, "FLUX_MATH_PROBE_BLOCK_MAIN_FOR_TEST": "1"},
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_blk.returncode, 124, f"F-22: Expected 124 on blocked main queue, got {r_blk.returncode}: {r_blk.stderr}")
            self.assertLess(time.monotonic() - t1, 4.0)
            self.assertIn("Probe timeout", r_blk.stderr)

            # Also verify main.swift and webkit-probe/main.swift compile cleanly and reject bad timeouts & FIFOs!
            for label, src_rel in (
                ("issue64-main", "scripts/research/issue64-math/main.swift"),
                ("webkit-probe", "benchmark/support/webkit-probe/main.swift"),
            ):
                b = tmp / label
                subprocess.run(
                    [
                        "swiftc",
                        str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                        str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                        str(ROOT / src_rel),
                        "-o", str(b),
                    ],
                    check=True, capture_output=True, text=True, timeout=90,
                )
                rb = subprocess.run([str(b), "flux-renderer://app/index.html", str(fake_root), str(fifo), str(ok_src), "1"], capture_output=True, text=True, timeout=10)
                self.assertEqual(rb.returncode, 2, f"F-22 ({label}): FIFO must exit 2")
                self.assertIn("not a regular file", rb.stderr)
                rt = subprocess.run([str(b), "flux-renderer://app/index.html", str(fake_root), str(ok_script), str(ok_src), "NaN"], capture_output=True, text=True, timeout=10)
                self.assertEqual(rt.returncode, 2, f"F-22 ({label}): NaN timeout must exit 2")

    # ------------------------------------------------------------------
    # F-23 (P2) & F-24 (P2): RendererIntegration missing-arg handling & diagram artifact validation
    # ------------------------------------------------------------------
    def test_f23_and_f24_renderer_integration_arg_validation_and_diagram_content_checks(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r42-f23-24-") as d:
            tmp = Path(d)
            bin_p = tmp / "RendererIntegration"
            subprocess.run(
                [
                    "swiftc",
                    str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                    str(ROOT / "Sources/Shared/RendererBridgePolicy.swift"),
                    str(ROOT / "Sources/Shared/RendererExportPreparation.swift"),
                    str(ROOT / "Sources/Shared/BlockCopyBridge.swift"),
                    str(ROOT / "Sources/Shared/DiagramRasterizer.swift"),
                    str(ROOT / "Sources/Shared/LocalSchemeHandler.swift"),
                    str(ROOT / "Sources/Shared/HTMLEntitiesTable.swift"),
                    str(ROOT / "Sources/Shared/MarkdownImageDataCollector.swift"),
                    str(ROOT / "Sources/Shared/BoundedFileReader.swift"),
                    str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                    str(ROOT / "Tests/RendererIntegration/main.swift"),
                    "-o", str(bin_p),
                ],
                check=True, capture_output=True, text=True, timeout=120,
            )

            # F-23: Zero and one positional argument MUST exit 2 with usage (no crash/SIGTRAP!)
            for argv in ([str(bin_p)], [str(bin_p), str(tmp)]):
                r = subprocess.run(argv, capture_output=True, text=True, timeout=10)
                self.assertEqual(r.returncode, 2, f"F-23: Expected exit 2 for {argv}, got {r.returncode}: {r.stderr}")
                self.assertIn("Usage: RendererIntegration", r.stderr)

            # F-24: Build a valid 40x24 2-color PNG, a transparent 1x1 PNG, an unrelated 40x24 PNG,
            # a valid drawable SVG, and an empty <svg viewBox="0 0 100 100"></svg>!
            def make_rgba_png(w: int, h: int, pixel_fn) -> bytes:
                rows = []
                for y in range(h):
                    row = bytearray([0])
                    for x in range(w):
                        row.extend(pixel_fn(x, y))
                    rows.append(bytes(row))
                ihdr = _png_chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
                idat = _png_chunk(b"IDAT", zlib.compress(b"".join(rows)))
                iend = _png_chunk(b"IEND", b"")
                return b"\x89PNG\r\n\x1a\n" + ihdr + idat + iend

            good_png = tmp / "good.png"
            good_png.write_bytes(make_rgba_png(40, 24, lambda x, y: (30, 120, 200, 255) if x < 20 else (250, 250, 250, 255)))
            unrelated_png = tmp / "unrelated.png"
            unrelated_png.write_bytes(make_rgba_png(40, 24, lambda x, y: (200, 40, 40, 255) if y < 12 else (10, 10, 10, 255)))
            trans_1x1 = tmp / "trans1x1.png"
            trans_1x1.write_bytes(make_rgba_png(1, 1, lambda x, y: (0, 0, 0, 0)))
            trunc_png = tmp / "trunc.png"
            trunc_png.write_bytes(good_png.read_bytes()[:20])

            good_svg = tmp / "good.svg"
            good_svg.write_text(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><rect width="120" height="60" fill="#fff"/><text>Standalone diagram</text><text>Native PNG and SVG</text></svg>',
                encoding="utf-8",
            )
            empty_svg = tmp / "empty.svg"
            empty_svg.write_text('<svg viewBox="0 0 100 100"></svg>', encoding="utf-8")

            # Known-good diagram passes!
            r_good = subprocess.run(
                [str(bin_p), "--verify-diagram-artifacts", str(good_png), str(good_png), str(good_svg), "20", "20", "Standalone diagram", "Native PNG and SVG"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_good.returncode, 0, r_good.stdout + r_good.stderr)

            # Empty SVG, transparent 1x1 PNG, unrelated PNG, and truncated PNG ALL FAIL!
            for label, c_p, e_p, s_p in (
                ("empty-svg", good_png, good_png, empty_svg),
                ("trans-1x1", good_png, trans_1x1, good_svg),
                ("unrelated-png", good_png, unrelated_png, good_svg),
                ("truncated-png", good_png, trunc_png, good_svg),
            ):
                with self.subTest(artifact_case=label):
                    rb = subprocess.run(
                        [str(bin_p), "--verify-diagram-artifacts", str(c_p), str(e_p), str(s_p), "20", "20", "Standalone diagram"],
                        capture_output=True, text=True, timeout=10,
                    )
                    self.assertNotEqual(rb.returncode, 0, f"F-24 ({label}): invalid artifact must be rejected")

    # ------------------------------------------------------------------
    # F-25 (P2): RELEASE_RUNBOOK.md Section C handles missing shared status & stale prior status cleanly
    # ------------------------------------------------------------------
    def test_f25_release_runbook_section_c_guards_optional_status_and_reads_versioned_checkpoint(self) -> None:
        doc = (ROOT / "docs" / "release" / "RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        m_sec = re.search(r"## C\. 发布当前版本与历史 Homebrew 恢复.*?```bash\n(.*?)\n```", doc, re.S)
        self.assertIsNotNone(m_sec)
        snippet = m_sec.group(1)
        self.assertIn('./scripts/publish-release.sh --expected-version "$release_version"', snippet)

        with tempfile.TemporaryDirectory(prefix="flux-r42-f25-") as d:
            tmp = Path(d)
            (tmp / "scripts").mkdir()
            (tmp / "build" / "artifacts").mkdir(parents=True)
            _make_exec(tmp / "scripts" / "publish-release.sh", '#!/bin/sh\necho "preflight failed" >&2\nexit 5\n')
            cp = tmp / "build" / "artifacts" / "publication-checkpoint-v1.99.1.json"
            cp.write_text('{"version":"1.99.1","github":"pending"}\n', encoding="utf-8")

            # Case 1: No shared publication-status.txt -> MUST NOT abort before reading versioned checkpoint!
            r1 = subprocess.run(
                ["/bin/bash", "-c", snippet],
                cwd=tmp, env={**os.environ, "release_version": "1.99.1"},
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn("publish_rc=5", r1.stdout)
            self.assertIn("prior_or_partial_checkpoint", r1.stdout)
            self.assertIn('"version":"1.99.1"', r1.stdout)

            # Case 2: Stale success in shared publication-status.txt from another version -> MUST NOT print stale success!
            (tmp / "build" / "artifacts" / "publication-status.txt").write_text("published: v1.98.0 complete\n", encoding="utf-8")
            r2 = subprocess.run(
                ["/bin/bash", "-c", snippet],
                cwd=tmp, env={**os.environ, "release_version": "1.99.1"},
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertNotIn("v1.98.0 complete", r2.stdout, "F-25: Stale shared status from another version must not appear")

    # ------------------------------------------------------------------
    # F-29 (P3): benchmark/fixtures/02-small-gfm.md relative README target exists
    # ------------------------------------------------------------------
    def test_f29_benchmark_gfm_fixture_relative_readme_link_resolves(self) -> None:
        fix = ROOT / "benchmark" / "fixtures" / "02-small-gfm.md"
        text = fix.read_text(encoding="utf-8")
        m = re.search(r"\[Relative Link\]\(([^)]+)\)", text)
        self.assertIsNotNone(m)
        target = (fix.parent / m.group(1)).resolve()
        self.assertEqual(target, (ROOT / "README.md").resolve())
        self.assertTrue(target.is_file())


if __name__ == "__main__":
    unittest.main()
