#!/usr/bin/env python3
"""Isolated regression suite for Round 44 build, script, probe, CI, benchmark, and docs findings
(F-01..F-03, F-05..F-28, F-30..F-32; F-04 & F-29 are covered in Round44BuildAndTestIsolationTests.swift).
"""
from __future__ import annotations

import atexit
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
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
    "GIT_GRAFT_FILE",
    "GIT_CONFIG",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_NOSYSTEM",
)

_SUITE_QL_ISO_DIR = Path(tempfile.mkdtemp(prefix="flux-r44-ql-iso-"))
atexit.register(shutil.rmtree, _SUITE_QL_ISO_DIR, True)


def _clean_git_env(**extra: str) -> dict[str, str]:
    base = {
        k: v
        for k, v in os.environ.items()
        if k not in _GIT_OVERRIDE_KEYS
        and k not in ("FLUX_DIAG_CMD_TIMEOUT", "FLUX_DIAG_CMD_TIMEOUT_SECONDS")
    }
    env = ql_test_isolation.apply_ql_test_isolation(base, _SUITE_QL_ISO_DIR, overrides=extra)
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env.update(extra)
    return env


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _load_py_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_two_color_png(width: int = 80, height: int = 40) -> bytes:
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            if (x + y) % 2 == 0:
                rows.extend((255, 255, 255, 255))
            else:
                rows.extend((30, 80, 180, 255))

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(rows))) + chunk(b"IEND", b"")


def _make_fake_flux_app(app_path: Path, *, version: str = "1.0.0", helper_body: str) -> Path:
    macos = app_path / "Contents" / "MacOS"
    ext_macos = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "MacOS"
    xpc_macos = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents" / "MacOS"
    for d in (macos, ext_macos, xpc_macos):
        d.mkdir(parents=True, exist_ok=True)
    with open(app_path / "Contents" / "Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": "com.xykong.Markdown", "CFBundleShortVersionString": version, "CFBundleVersion": "100"}, f)
    with open(app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": "com.xykong.Markdown.QuickLook", "CFBundleShortVersionString": version, "CFBundleVersion": "100"}, f)
    with open(app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents" / "Info.plist", "wb") as f:
        plistlib.dump({"CFBundleIdentifier": "com.xykong.Markdown.SearchLauncher", "CFBundleShortVersionString": version, "CFBundleVersion": "100"}, f)
    _make_exec(macos / "FluxMarkdown", helper_body)
    _make_exec(ext_macos / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_exec(xpc_macos / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    return app_path


def _make_stateful_role_helper_body(roles_file: Path, *, advertise_roles: bool = True) -> str:
    # Include literal --default-md-roles marker only when advertise_roles is True!
    roles_flag = "--default-md-roles" if advertise_roles else "--legacy-only"
    return (
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "from pathlib import Path\n"
        f"ROLES_FILE = Path({str(roles_file)!r})\n"
        "args = sys.argv[1:]\n"
        "if '--register-only' in args:\n"
        "    tok = os.environ.get('FLUX_REGISTER_ONLY_ACK_TOKEN', '')\n"
        "    if tok: print(f'flux_register_only_ack={tok}')\n"
        "    raise SystemExit(0)\n"
        f"if {roles_flag!r} in args and {advertise_roles!r}:\n"
        "    if os.environ.get('FLUX_TEST_FAIL_DEFAULT_ROLES') == '1':\n"
        "        raise SystemExit(124)\n"
        "    roles = json.loads(ROLES_FILE.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({'schemaVersion': 1, 'format': 'role-handlers', 'roles': roles}))\n"
        "    raise SystemExit(0)\n"
        "if '--default-md-state' in args:\n"
        "    roles = json.loads(ROLES_FILE.read_text(encoding='utf-8'))\n"
        "    flat = {uti: rm.get('all', '') for uti, rm in roles.items()}\n"
        "    print(json.dumps(flat))\n"
        "    raise SystemExit(0)\n"
        "if '--reconcile-editor-state' in args:\n"
        "    if os.environ.get('FLUX_TEST_FAIL_RECONCILE') == '1':\n"
        "        raise SystemExit(1)\n"
        "    idx = args.index('--reconcile-editor-state')\n"
        "    snap = json.loads(Path(args[idx + 1]).read_text(encoding='utf-8'))\n"
        "    cur = json.loads(ROLES_FILE.read_text(encoding='utf-8'))\n"
        "    target_roles = snap.get('roles') if snap.get('format') == 'role-handlers' else snap.get('preEditorRoles')\n"
        "    if isinstance(target_roles, dict):\n"
        "        for uti, rm in target_roles.items():\n"
        "            cur.setdefault(uti, {})\n"
        "            for rk, rv in rm.items():\n"
        "                if rv:\n"
        "                    cur[uti][rk] = rv\n"
        "    ROLES_FILE.write_text(json.dumps(cur), encoding='utf-8')\n"
        "    raise SystemExit(0)\n"
        "if '--repair-quicklook' in args:\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(0)\n"
    )


def _make_isolated_installer_env(iso_dir: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    iso_dir.mkdir(parents=True, exist_ok=True)
    defaults_bin = _make_exec(
        iso_dir / "stub-defaults",
        "#!/bin/bash\n"
        'if [ "$1" = domains ]; then\n'
        '  echo "com.apple.preferences.extensions.QuickLook"\n'
        '  exit 0\n'
        'elif [ "$1" = export ]; then\n'
        '  out_target="$3"\n'
        '  payload=\'<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict/></plist>\'\n'
        '  if [ "$out_target" = "-" ] || [ -z "$out_target" ]; then\n'
        '    printf "%s\\n" "$payload"\n'
        '  else\n'
        '    printf "%s\\n" "$payload" > "$out_target"\n'
        '  fi\n'
        '  exit 0\n'
        'fi\n'
        'exit 0\n',
    )
    pk_state = iso_dir / "pluginkit-state.txt"
    pluginkit_bin = _make_exec(
        iso_dir / "stub-pluginkit",
        f"#!/bin/bash\n"
        f"STATE={json.dumps(str(pk_state))}\n"
        'if [ "$1" = "-a" ] && [ -n "$2" ]; then\n'
        '  printf "%s\\n" "$2" > "$STATE"\n'
        '  exit 0\n'
        'fi\n'
        'if [ "$1" = "-m" ]; then\n'
        '  if [ -s "$STATE" ]; then\n'
        '    p=$(cat "$STATE")\n'
        '    printf "+    com.xykong.Markdown.QuickLook(1.0)    %s\\n" "$p"\n'
        '  fi\n'
        '  exit 0\n'
        'fi\n'
        'exit 0\n',
    )
    lsregister_bin = _make_exec(iso_dir / "stub-lsregister", "#!/bin/sh\nexit 0\n")
    overrides = {
        "FLUX_DEFAULTS_BIN": str(defaults_bin),
        "FLUX_PLUGINKIT_BIN": str(pluginkit_bin),
        "FLUX_LSREGISTER_BIN": str(lsregister_bin),
    }
    if extra:
        overrides.update(extra)
    return ql_test_isolation.apply_ql_test_isolation(_clean_git_env(), iso_dir, overrides=overrides)


class Round44ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P0): Superseded rollback durably preserves newer third-party viewer across pluginkit failure,
    # capture failure, and reconcile failure in BOTH install.sh and install-flux-markdown.sh
    # ------------------------------------------------------------------
    def test_f01_superseded_rollback_preserves_third_party_viewer_across_partial_failures(self) -> None:
        for variant in ("dev", "vendor"):
            with self.subTest(installer=variant):
                with tempfile.TemporaryDirectory(prefix=f"flux-r44-f01-{variant}-") as d:
                    tmp = Path(d)
                    apps_a = tmp / "AppsA"
                    apps_a.mkdir()
                    iso = tmp / "iso"
                    iso.mkdir()
                    roles_file = tmp / "live-roles.json"
                    roles_file.write_text(json.dumps({
                        "net.daringfireball.markdown": {
                            "all": "com.example.ThirdPartyEditor",
                            "viewer": "com.example.ThirdPartyViewer",
                            "editor": "com.example.ThirdPartyEditor",
                        }
                    }), encoding="utf-8")

                    shims = tmp / "shims"
                    _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
                    _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
                    _make_exec(shims / "xattr", "#!/bin/sh\nexit 0\n")
                    _make_exec(shims / "duti", "#!/bin/sh\nexit 99\n")
                    _make_exec(shims / "swift", "#!/bin/sh\nexit 99\n")
                    _make_exec(
                        shims / "open",
                        '#!/bin/bash\nack=""; ev=""; app=""; args=(); sa=0\n'
                        'while [ "$#" -gt 0 ]; do\n'
                        '  if [ "$sa" -eq 1 ]; then args+=("$1"); shift; continue; fi\n'
                        '  case "$1" in -W|-n|-g) shift ;; -o|--stdout) ack="$2"; shift 2 ;; --env) ev="$2"; shift 2 ;; --args) sa=1; shift ;; *) app="$1"; shift ;; esac\n'
                        'done\n'
                        'tok="${ev#FLUX_REGISTER_ONLY_ACK_TOKEN=}"\n'
                        'FLUX_REGISTER_ONLY_ACK_TOKEN="$tok" "$app/Contents/MacOS/FluxMarkdown" "${args[@]}" > "$ack"\n',
                    )

                    ls_count_file = tmp / "ls-count.txt"
                    ls_shim = _make_exec(
                        shims / "lsregister",
                        f"#!{sys.executable}\n"
                        "import json, sys\n"
                        "from pathlib import Path\n"
                        f"cf = Path({str(ls_count_file)!r})\n"
                        "cf.write_text(str(int(cf.read_text()) + 1 if cf.exists() else 1), encoding='utf-8')\n"
                        f"rf = Path({str(roles_file)!r})\n"
                        "d = json.loads(rf.read_text(encoding='utf-8'))\n"
                        "# Simulate lsregister hijacking viewer role to FluxMarkdown!\n"
                        "d['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                        "rf.write_text(json.dumps(d), encoding='utf-8')\n",
                    )
                    pk_fail_once_flag = tmp / "pk-fail-once.flag"
                    pk_fail_once_flag.write_text("1", encoding="utf-8")
                    pk_shim = _make_exec(
                        shims / "pluginkit",
                        f"#!{sys.executable}\n"
                        "import sys\n"
                        "from pathlib import Path\n"
                        f"ff = Path({str(pk_fail_once_flag)!r})\n"
                        "if '-a' in sys.argv and ff.exists():\n"
                        "    ff.unlink()\n"
                        "    raise SystemExit(1)\n"
                        "if '-m' in sys.argv:\n"
                        f"    print('+    com.xykong.Markdown.QuickLook(1.0)    {apps_a}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')\n"
                        "raise SystemExit(0)\n",
                    )

                    helper_body = _make_stateful_role_helper_body(roles_file)
                    old_app = _make_fake_flux_app(apps_a / "FluxMarkdown.app", version="1.0.0", helper_body=helper_body)
                    src_app = _make_fake_flux_app(tmp / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=helper_body)
                    old_st = os.lstat(old_app)
                    old_id = f"{old_st.st_dev}:{old_st.st_ino}"

                    # Seed newer commit state (commit_seq=2) representing later commit B in another dir!
                    commit_state = iso / "ql-user-commit.state"
                    commit_state.write_text(json.dumps({
                        "schema_version": 2,
                        "epoch": "epoch1234567890",
                        "commit_seq": 2,
                        "last_target": str(tmp / "AppsB" / "FluxMarkdown.app"),
                        "last_writer": variant,
                    }), encoding="utf-8")

                    stage_prefix = ".flux-dev-install.f01" if variant == "dev" else ".flux-install.f01"
                    stage_dir = apps_a / stage_prefix
                    stage_dir.mkdir(mode=0o700)
                    stage_st = os.lstat(stage_dir)
                    stage_id = f"{stage_st.st_dev}:{stage_st.st_ino}"
                    rb_slot = _make_fake_flux_app(stage_dir / "rollback-recovered.app", version="2.0.0", helper_body=helper_body)
                    rb_st = os.lstat(rb_slot)
                    rb_id = f"{rb_st.st_dev}:{rb_st.st_ino}"
                    ed_before = stage_dir / "editor-state-before.json"
                    ed_before.write_text(json.dumps({
                        "schemaVersion": 1,
                        "format": "role-handlers",
                        "roles": {"net.daringfireball.markdown": {"all": "com.old.A", "viewer": "com.old.A", "editor": "com.old.A"}},
                    }), encoding="utf-8")

                    txn_file = apps_a / ".flux-install.txn.json"
                    if variant == "dev":
                        txn = {
                            "schema_version": 2,
                            "writer": "dev",
                            "phase": "rollback",
                            "initial_target_state": "present",
                            "target": str(old_app),
                            "backup": str(stage_dir / "previous.app"),
                            "backup_id": old_id,
                            "rollback_slot": str(rb_slot),
                            "staged": str(stage_dir / "FluxMarkdown.app"),
                            "staged_id": rb_id,
                            "stage_dir": str(stage_dir),
                            "stage_dir_id": stage_id,
                            "bundle_pending": False,
                            "reregister_pending": True,
                            "ql_prefs_pending": False,
                            "ql_election_pending": False,
                            "editor_restore_pending": True,
                            "editor_baseline_mode": "native-roles",
                            "editor_baseline_file": str(ed_before),
                            "editor_baseline_id": f"{os.lstat(ed_before).st_dev}:{os.lstat(ed_before).st_ino}",
                            "editor_baseline_sha256": hashlib.sha256(ed_before.read_bytes()).hexdigest(),
                            "ql_prefs_snapshot": "",
                            "ql_prefs_write_marker": "",
                            "ql_election_write_marker": "",
                            "user_uid": str(os.getuid()),
                            "ql_base_commit_seq": 1,
                            "ql_base_commit_epoch": "epoch1234567890",
                        }
                        script_p = tmp / "install.sh"
                        _make_exec(
                            script_p,
                            (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                            .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                            .replace("/usr/bin/codesign", str(shims / "codesign")),
                        )
                        cmd = ["/bin/bash", str(script_p), "--preserve-default-editor", "Debug", "true", "development", str(src_app)]
                    else:
                        txn = {
                            "schema_version": 2,
                            "writer": "vendor",
                            "phase": "rollback",
                            "initial_target_state": "present",
                            "target": str(old_app),
                            "backup": str(stage_dir / "previous.app"),
                            "backup_id": old_id,
                            "rollback_slot": str(rb_slot),
                            "staged": str(stage_dir / "FluxMarkdown.app"),
                            "staged_id": rb_id,
                            "stage_dir": str(stage_dir),
                            "stage_dir_id": stage_id,
                            "bundle_pending": False,
                            "reregister_pending": True,
                            "ql_prefs_pending": False,
                            "ql_election_pending": False,
                            "editors_pending": True,
                            "repair_in_progress": False,
                            "ql_work_dir": str(stage_dir),
                            "ql_change_ledger": str(stage_dir / "ql-changes.json"),
                            "user_uid": str(os.getuid()),
                            "ql_base_commit_seq": 1,
                            "ql_base_commit_epoch": "epoch1234567890",
                        }
                        script_p = tmp / "install-flux-markdown.sh"
                        _make_exec(
                            script_p,
                            (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                            .replace("/usr/bin/codesign", str(shims / "codesign"))
                            .replace("/usr/bin/xattr", str(shims / "xattr")),
                        )
                        cmd = ["/bin/bash", str(script_p), "--source", str(src_app), "--appdir", str(apps_a)]
                    txn_file.write_text(json.dumps(txn), encoding="utf-8")

                    env = _make_isolated_installer_env(iso, extra={
                        "FLUX_INSTALL_APPDIR": str(apps_a),
                        "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                        "FLUX_LSREGISTER_BIN": str(ls_shim),
                        "FLUX_PLUGINKIT_BIN": str(pk_shim),
                        "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
                    })
                    env.pop("FLUX_EDITOR_RECONCILE_BIN", None)

                    # Step 1: Capture failure MUST stop BEFORE lsregister (zero registrations)!
                    r_cap_fail = subprocess.run(cmd, cwd=str(ROOT), env=dict(env, FLUX_TEST_FAIL_DEFAULT_ROLES="1"), capture_output=True, text=True, timeout=30)
                    self.assertNotEqual(r_cap_fail.returncode, 0)
                    self.assertFalse(ls_count_file.exists(), f"F-01 ({variant}): Failed live-role capture must stop before lsregister")

                    # Step 2: Capture succeeds -> lsregister hijacks viewer -> pluginkit fails once!
                    # Durable capture + pending flag MUST survive, and immediate recovery restores viewer!
                    r_pk_fail = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
                    self.assertNotEqual(r_pk_fail.returncode, 0)
                    txn_mid = json.loads(txn_file.read_text(encoding="utf-8"))
                    sup_roles_path = Path(str(txn_mid.get("superseded_live_roles_file") or ""))
                    self.assertTrue(
                        sup_roles_path.is_file()
                        and sup_roles_path.parent.resolve() == stage_dir.resolve()
                        and sup_roles_path.name.startswith("superseded-live-roles-")
                        and sup_roles_path.name.endswith(".json"),
                        f"F-01 ({variant}): Durable transaction-specific superseded-live-roles snapshot must be retained inside stage_dir on pluginkit failure (got {sup_roles_path!r})",
                    )
                    self.assertTrue(txn_mid.get("superseded_live_roles_pending"), f"F-01 ({variant}): superseded_live_roles_pending must remain true")
                    self.assertEqual(
                        json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]["viewer"],
                        "com.example.ThirdPartyViewer",
                        f"F-01 ({variant}): Immediate partial-failure recovery must restore B's viewer",
                    )

                    # Step 3: Even if live viewer is hijacked again and reconcile fails once, journal stays pending!
                    r_rec_fail = subprocess.run(cmd, cwd=str(ROOT), env=dict(env, FLUX_TEST_FAIL_RECONCILE="1"), capture_output=True, text=True, timeout=30)
                    self.assertNotEqual(r_rec_fail.returncode, 0)
                    self.assertTrue(txn_file.is_file(), f"F-01 ({variant}): Failed post-reregistration reconcile must retain journal")
                    self.assertTrue(json.loads(txn_file.read_text(encoding="utf-8")).get("superseded_live_roles_pending"))

                    # Step 4: Clean retry restores B's third-party viewer, verifies readback, and succeeds!
                    r_ok = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
                    self.assertEqual(r_ok.returncode, 0, f"F-01 ({variant}) retry failed:\n{r_ok.stdout}\n{r_ok.stderr}")
                    self.assertEqual(
                        json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]["viewer"],
                        "com.example.ThirdPartyViewer",
                        f"F-01 ({variant}): Final retry must preserve B's third-party viewer",
                    )
                    self.assertFalse(txn_file.exists())

    # ------------------------------------------------------------------
    # F-02 (P0): Pre-registration rollback honors ql_registration_intent=false in BOTH installers
    # and DMG installer refuses fallback to flat .all-only map when --default-md-roles fails
    # ------------------------------------------------------------------
    def test_f02_preregistration_rollback_honors_false_intent_and_dmg_requires_role_baseline(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f02-") as d:
            tmp = Path(d)
            shims = tmp / "shims"
            _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "xattr", "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "duti", "#!/bin/sh\nexit 99\n")
            _make_exec(shims / "swift", "#!/bin/sh\nexit 99\n")

            for variant in ("dev", "vendor"):
                with self.subTest(prereg_rollback=variant):
                    vdir = tmp / variant
                    apps = vdir / "Apps"
                    apps.mkdir(parents=True)
                    iso = vdir / "iso"
                    roles_file = vdir / "roles.json"
                    roles_file.write_text(json.dumps({
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.example.SplitViewer",
                            "editor": "com.xykong.Markdown",
                        }
                    }), encoding="utf-8")
                    ls_log = vdir / "lsregister.calls"
                    ls_shim = _make_exec(
                        shims / f"lsregister-{variant}",
                        f"#!{sys.executable}\n"
                        "import json, sys\nfrom pathlib import Path\n"
                        f"Path({str(ls_log)!r}).open('a').write(' '.join(sys.argv[1:]) + '\\n')\n"
                        f"rf = Path({str(roles_file)!r})\n"
                        "d = json.loads(rf.read_text())\n"
                        "d['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                        "rf.write_text(json.dumps(d))\n",
                    )
                    helper_body = _make_stateful_role_helper_body(roles_file)
                    stage_name = ".flux-dev-install.prereg" if variant == "dev" else ".flux-install.prereg"
                    stage_dir = apps / stage_name
                    stage_dir.mkdir(mode=0o700)
                    stage_st = os.lstat(stage_dir)
                    # Placed staged app is at target; original backup is at stage_dir/previous.app
                    placed_app = _make_fake_flux_app(apps / "FluxMarkdown.app", version="2.0.0", helper_body=helper_body)
                    prev_app = _make_fake_flux_app(stage_dir / "previous.app", version="1.0.0", helper_body=helper_body)
                    src_app = _make_fake_flux_app(vdir / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=helper_body)
                    p_st, b_st = os.lstat(placed_app), os.lstat(prev_app)
                    placed_id, prev_id = f"{p_st.st_dev}:{p_st.st_ino}", f"{b_st.st_dev}:{b_st.st_ino}"

                    if variant == "dev":
                        txn = {
                            "schema_version": 2,
                            "writer": "dev",
                            "phase": "install",
                            "initial_target_state": "present",
                            "target": str(placed_app),
                            "backup": str(prev_app),
                            "backup_id": prev_id,
                            "staged": str(stage_dir / "FluxMarkdown.app"),
                            "staged_id": placed_id,
                            "stage_dir": str(stage_dir),
                            "stage_dir_id": f"{stage_st.st_dev}:{stage_st.st_ino}",
                            "ql_registration_intent": False,
                            "editor_restore_pending": False,
                            "ql_prefs_snapshot": "",
                            "ql_prefs_write_marker": "",
                            "ql_election_write_marker": "",
                            "user_uid": str(os.getuid()),
                        }
                        script_p = vdir / "install.sh"
                        _make_exec(
                            script_p,
                            (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                            .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                            .replace("/usr/bin/codesign", str(shims / "codesign")),
                        )
                        cmd = ["/bin/bash", str(script_p), "--preserve-default-editor", "Debug", "true", "development", str(src_app)]
                    else:
                        # Self-only flat editor-state-before.json alongside ql_registration_intent=false
                        (stage_dir / "editor-state-before.json").write_text(json.dumps({"net.daringfireball.markdown": "com.xykong.Markdown"}), encoding="utf-8")
                        txn = {
                            "schema_version": 2,
                            "writer": "vendor",
                            "phase": "install",
                            "initial_target_state": "present",
                            "target": str(placed_app),
                            "backup": str(prev_app),
                            "backup_id": prev_id,
                            "staged": str(stage_dir / "FluxMarkdown.app"),
                            "staged_id": placed_id,
                            "stage_dir": str(stage_dir),
                            "stage_dir_id": f"{stage_st.st_dev}:{stage_st.st_ino}",
                            "ql_registration_intent": False,
                            "repair_in_progress": False,
                            "ql_work_dir": str(stage_dir),
                            "ql_change_ledger": str(stage_dir / "ql-changes.json"),
                            "user_uid": str(os.getuid()),
                        }
                        script_p = vdir / "install-flux-markdown.sh"
                        _make_exec(
                            script_p,
                            (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                            .replace("/usr/bin/codesign", str(shims / "codesign"))
                            .replace("/usr/bin/xattr", str(shims / "xattr")),
                        )
                        cmd = ["/bin/bash", str(script_p), "--source", str(src_app), "--appdir", str(apps)]
                    (apps / ".flux-install.txn.json").write_text(json.dumps(txn), encoding="utf-8")

                    env = _make_isolated_installer_env(iso, extra={
                        "FLUX_INSTALL_APPDIR": str(apps),
                        "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                        "FLUX_LSREGISTER_BIN": str(ls_shim),
                        # Fail BEFORE forward install begins so we observe ONLY rollback behavior!
                        "FLUX_TEST_FAIL_DEFAULT_ROLES": "1",
                        "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
                    })
                    subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
                    self.assertFalse(ls_log.exists(), f"F-02 ({variant}): Pre-registration rollback must NOT invoke lsregister")
                    self.assertEqual(
                        json.loads(roles_file.read_text())["net.daringfireball.markdown"]["viewer"],
                        "com.example.SplitViewer",
                        f"F-02 ({variant}): Split viewer role must stay unchanged",
                    )
                    cur_st = os.lstat(apps / "FluxMarkdown.app")
                    self.assertEqual(f"{cur_st.st_dev}:{cur_st.st_ino}", prev_id, f"F-02 ({variant}): Previous app must be restored")
                    self.assertFalse((apps / ".flux-install.txn.json").exists(), f"F-02 ({variant}): Pre-registration journal must retire cleanly")

            # DMG forward install with --default-md-roles returning 124 must refuse flat fallback before placement!
            dmg_dir = tmp / "dmg-fail-roles"
            dmg_apps = dmg_dir / "Apps"
            dmg_apps.mkdir(parents=True)
            dmg_roles = dmg_dir / "roles.json"
            dmg_roles.write_text(json.dumps({"net.daringfireball.markdown": {"all": "com.xykong.Markdown", "viewer": "com.example.SplitViewer"}}), encoding="utf-8")
            dmg_src = _make_fake_flux_app(dmg_dir / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=_make_stateful_role_helper_body(dmg_roles, advertise_roles=True))
            dmg_script = dmg_dir / "install-flux-markdown.sh"
            _make_exec(
                dmg_script,
                (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                .replace("/usr/bin/codesign", str(shims / "codesign"))
                .replace("/usr/bin/xattr", str(shims / "xattr")),
            )
            r_dmg = subprocess.run(
                ["/bin/bash", str(dmg_script), "--source", str(dmg_src), "--appdir", str(dmg_apps)],
                cwd=str(ROOT),
                env=_make_isolated_installer_env(dmg_dir / "iso", extra={"FLUX_TEST_FAIL_DEFAULT_ROLES": "1", "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin"}),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_dmg.returncode, 0, "F-02: DMG installer must reject failed --default-md-roles instead of falling back to flat .all map")
            self.assertFalse((dmg_apps / "FluxMarkdown.app").exists(), "F-02: App must not be placed when role-aware capture failed")

    # ------------------------------------------------------------------
    # F-03 (P0): ql_test_isolation strips inherited FLUX_SET_DEFAULT_EDITOR=1 and shims block duti/swift
    # ------------------------------------------------------------------
    def test_f03_ql_isolation_strips_inherited_set_default_editor_and_blocks_duti_swift(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f03-") as d:
            tmp = Path(d)
            fake_parent = dict(os.environ, FLUX_SET_DEFAULT_EDITOR="1")
            isolated = ql_test_isolation.apply_ql_test_isolation(fake_parent, tmp / "iso")
            self.assertNotIn("FLUX_SET_DEFAULT_EDITOR", isolated, "F-03: apply_ql_test_isolation must strip inherited FLUX_SET_DEFAULT_EDITOR")

            # Verify round43 F-05 passes with zero duti/swift calls even when FLUX_SET_DEFAULT_EDITOR=1 is inherited!
            tool_log = tmp / "default-tool.log"
            shims = tmp / "shims"
            _make_exec(shims / "duti", f"#!/bin/sh\necho duti >> {json.dumps(str(tool_log))}\nexit 99\n")
            _make_exec(shims / "swift", f"#!/bin/sh\necho swift >> {json.dumps(str(tool_log))}\nexit 99\n")
            env_with_optin = dict(os.environ, FLUX_SET_DEFAULT_EDITOR="1", PATH=f"{shims}:{os.environ.get('PATH', '')}")
            r = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts" / "tests" / "round43-scripts-hardening.test.py"),
                 "Round43ScriptsHardeningTests.test_f05_fresh_install_recovery_killed_after_isolation_restores_without_helper_override"],
                cwd=str(ROOT), env=env_with_optin, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(r.returncode, 0, f"F-03: Round 43 F-05 failed under inherited FLUX_SET_DEFAULT_EDITOR=1:\n{r.stderr}")
            self.assertFalse(tool_log.exists(), "F-03: Neither duti nor swift may be invoked")

    # ------------------------------------------------------------------
    # F-05 (P1): Second interruption during development upgrade rollback never strands reconciliation helper
    # ------------------------------------------------------------------
    def test_f05_second_interruption_during_dev_upgrade_rollback_preserves_capable_helper(self) -> None:
        for kill_env in ("FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE", "FLUX_TEST_KILL_AFTER_RECOVERY_SWAP_BEFORE_SLOT_MOVE"):
            with self.subTest(second_kill=kill_env):
                with tempfile.TemporaryDirectory(prefix="flux-r44-f05-") as d:
                    tmp = Path(d)
                    apps = tmp / "Apps"
                    apps.mkdir()
                    roles_file = tmp / "roles.json"
                    roles_file.write_text(json.dumps({
                        "net.daringfireball.markdown": {
                            "all": "com.example.EditorA",
                            "viewer": "com.example.ViewerB",
                            "editor": "com.example.EditorC",
                        }
                    }), encoding="utf-8")

                    # Old installed binary CANNOT reconcile role snapshots (returns exit 2)!
                    old_helper = "#!/bin/sh\nif [ \"$1\" = '--reconcile-editor-state' ]; then exit 2; fi\nexit 0\n"
                    _make_fake_flux_app(apps / "FluxMarkdown.app", version="1.0.0", helper_body=old_helper)
                    src_app = _make_fake_flux_app(tmp / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=_make_stateful_role_helper_body(roles_file))

                    shims = tmp / "shims"
                    _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
                    _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
                    _make_exec(shims / "duti", "#!/bin/sh\nexit 99\n")
                    _make_exec(shims / "swift", "#!/bin/sh\nexit 99\n")
                    _make_exec(
                        shims / "open",
                        '#!/bin/bash\nack=""; ev=""; app=""; args=(); sa=0\n'
                        'while [ "$#" -gt 0 ]; do\n'
                        '  if [ "$sa" -eq 1 ]; then args+=("$1"); shift; continue; fi\n'
                        '  case "$1" in -W|-n|-g) shift ;; -o|--stdout) ack="$2"; shift 2 ;; --env) ev="$2"; shift 2 ;; --args) sa=1; shift ;; *) app="$1"; shift ;; esac\n'
                        'done\n'
                        'tok="${ev#FLUX_REGISTER_ONLY_ACK_TOKEN=}"\n'
                        'FLUX_REGISTER_ONLY_ACK_TOKEN="$tok" "$app/Contents/MacOS/FluxMarkdown" "${args[@]}" > "$ack"\n',
                    )
                    ls_shim = _make_exec(
                        shims / "lsregister",
                        f"#!{sys.executable}\n"
                        "import json\nfrom pathlib import Path\n"
                        f"rf = Path({str(roles_file)!r})\n"
                        "d = json.loads(rf.read_text())\n"
                        "d['net.daringfireball.markdown'] = {'all': 'com.xykong.Markdown', 'viewer': 'com.xykong.Markdown', 'editor': 'com.xykong.Markdown'}\n"
                        "rf.write_text(json.dumps(d))\n",
                    )
                    dev_script = tmp / "install.sh"
                    _make_exec(
                        dev_script,
                        (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                        .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                        .replace("/usr/bin/codesign", str(shims / "codesign")),
                    )
                    env = _make_isolated_installer_env(tmp / "iso", extra={
                        "FLUX_INSTALL_APPDIR": str(apps),
                        "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                        "FLUX_LSREGISTER_BIN": str(ls_shim),
                        "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
                    })
                    env.pop("FLUX_EDITOR_RECONCILE_BIN", None)

                    # Run 1: Upgrade killed after lsregister (old app in previous.app, new app at target).
                    r1 = subprocess.run(
                        ["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src_app)],
                        cwd=str(ROOT), env=dict(env, FLUX_TEST_KILL_AFTER_LSREGISTER="1"),
                        capture_output=True, text=True, timeout=30,
                    )
                    self.assertNotEqual(r1.returncode, 0)

                    # Run 2: Replay killed mid-rollback (either right after RENAME_SWAP or right after moving to rollback-recovered.app)!
                    r2 = subprocess.run(
                        ["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src_app)],
                        cwd=str(ROOT), env=dict(env, **{kill_env: "1"}),
                        capture_output=True, text=True, timeout=30,
                    )
                    self.assertNotEqual(r2.returncode, 0)

                    # Run 3: WITHOUT FLUX_EDITOR_RECONCILE_BIN -> must rediscover capable displaced helper and restore all roles!
                    r3 = subprocess.run(
                        ["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src_app)],
                        cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30,
                    )
                    self.assertEqual(r3.returncode, 0, f"F-05 ({kill_env}) Run 3 failed:\n{r3.stdout}\n{r3.stderr}")
                    self.assertEqual(
                        json.loads(roles_file.read_text()),
                        {"net.daringfireball.markdown": {"all": "com.example.EditorA", "viewer": "com.example.ViewerB", "editor": "com.example.EditorC"}},
                    )

    # ------------------------------------------------------------------
    # F-06 (P1): Quick Look rollback propagates supervisor exit 125 from preference and election steps
    # without launching subsequent helpers or deleting capture evidence
    # ------------------------------------------------------------------
    def test_f06_ql_rollback_short_circuits_and_propagates_125_from_prefs_and_election(self) -> None:
        # Verify BOTH dev and vendor post-step loops return exact exit 125 and skip later helpers!
        for variant in ("dev", "vendor"):
            for fail_stage in ("prefs", "election"):
                with self.subTest(installer=variant, stage=fail_stage):
                    with tempfile.TemporaryDirectory(prefix=f"flux-r44-f06-{variant}-{fail_stage}-") as d:
                        tmp = Path(d)
                        apps = tmp / "Apps"
                        apps.mkdir()
                        iso = tmp / "iso"
                        iso.mkdir()
                        helper_body = "#!/bin/sh\nexit 0\n"
                        app = _make_fake_flux_app(apps / "FluxMarkdown.app", version="1.0.0", helper_body=helper_body)
                        src = _make_fake_flux_app(tmp / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=helper_body)
                        app_st = os.lstat(app)
                        app_id = f"{app_st.st_dev}:{app_st.st_ino}"

                        stage_dir = apps / (".flux-dev-install.f06" if variant == "dev" else ".flux-install.f06")
                        stage_dir.mkdir(mode=0o700)
                        s_st = os.lstat(stage_dir)
                        s_id = f"{s_st.st_dev}:{s_st.st_ino}"

                        later_called = tmp / "later-helper.called"
                        # Simulate an unresolved child (exit 125) via trap-ignoring / immediate-exit-125 mock:
                        # For dev, run_supervised_bytes checks unresolved timeout; we simulate real 125 via short timeout + SIGTERM-ignoring child or direct unresolved marker!
                        # Actually in dev & vendor, `run_supervised_bytes` / `run_bounded_cmd` returns 125 when child ignores SIGTERM and stays alive past kill grace? No, SIGKILL always kills!
                        # Instead test BOTH: (a) unresolved-child exit 125 returned from defaults/pluginkit helper AND (b) direct wrapper check!
                        # In dev `restore_ql_keys`, rc=125 comes from `run_bounded_bytes` returning 125; stub returning exit 125 directly exercises the exact 125 branch!
                        def_125 = _make_exec(tmp / "defaults-125", "#!/bin/sh\nexit 125\n")
                        pk_125 = _make_exec(tmp / "pluginkit-125", "#!/bin/sh\nexit 125\n")
                        pk_record = _make_exec(tmp / "pluginkit-rec", f"#!/bin/sh\necho called >> {json.dumps(str(later_called))}\nexit 0\n")
                        shims = tmp / "shims"
                        _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
                        _make_exec(shims / "xattr", "#!/bin/sh\nexit 0\n")

                        if variant == "dev":
                            pm = stage_dir / "ql-prefs-written"
                            pm.write_text(json.dumps({
                                "hasPreDisplayOrder": True, "preDisplayOrder": ["A"], "wroteDisplayOrder": True, "writtenDisplayOrder": ["com.xykong.Markdown.QuickLook", "A"],
                                "hasPreUserHasOrdered": False, "wroteUserHasOrdered": False,
                            }), encoding="utf-8")
                            em = stage_dir / "ql-election-written.json"
                            em.write_text(json.dumps({"priorElection": "disabled", "wroteElection": "use"}), encoding="utf-8")
                            txn = {
                                "schema_version": 2, "writer": "dev", "phase": "rollback", "initial_target_state": "present",
                                "target": str(app), "backup": str(stage_dir / "previous.app"), "backup_id": app_id,
                                "rollback_slot": "", "staged": str(stage_dir / "FluxMarkdown.app"), "staged_id": "0:0",
                                "stage_dir": str(stage_dir), "stage_dir_id": s_id,
                                "bundle_pending": False, "reregister_pending": False,
                                "ql_prefs_pending": (fail_stage == "prefs"), "ql_election_pending": True,
                                "editor_restore_pending": False,
                                "ql_prefs_snapshot": "", "ql_prefs_write_marker": str(pm), "ql_election_write_marker": str(em),
                                "user_uid": str(os.getuid()),
                            }
                            (apps / ".flux-install.txn.json").write_text(json.dumps(txn), encoding="utf-8")
                            script_p = tmp / "install.sh"
                            _make_exec(
                                script_p,
                                (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                                .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                                .replace("/usr/bin/codesign", str(shims / "codesign")),
                            )
                            cmd = ["/bin/bash", str(script_p), "--preserve-default-editor", "Debug", "true", "development", str(src)]
                        else:
                            ledger = stage_dir / "ql-changes.json"
                            ledger.write_text(json.dumps({
                                "schemaVersion": 2,
                                "wroteDisplayOrder": True, "hasPreDisplayOrder": True, "preDisplayOrder": ["A"], "writtenDisplayOrder": ["com.xykong.Markdown.QuickLook", "A"],
                                "wroteUserHasOrdered": False, "hasPreUserHasOrdered": False,
                                "wrotePluginElection": True, "priorPluginElection": "disabled",
                                "editorsRestored": True,
                            }), encoding="utf-8")
                            txn = {
                                "schema_version": 2, "writer": "vendor", "phase": "rollback", "initial_target_state": "present",
                                "target": str(app), "backup": str(stage_dir / "previous.app"), "backup_id": app_id,
                                "rollback_slot": "", "staged": str(stage_dir / "FluxMarkdown.app"), "staged_id": "0:0",
                                "stage_dir": str(stage_dir), "stage_dir_id": s_id,
                                "bundle_pending": False, "reregister_pending": False,
                                "ql_prefs_pending": (fail_stage == "prefs"), "ql_election_pending": True,
                                "editors_pending": False, "repair_in_progress": False,
                                "ql_work_dir": str(stage_dir), "ql_change_ledger": str(ledger),
                                "user_uid": str(os.getuid()),
                            }
                            (apps / ".flux-install.txn.json").write_text(json.dumps(txn), encoding="utf-8")
                            script_p = tmp / "install-flux-markdown.sh"
                            _make_exec(
                                script_p,
                                (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                                .replace("/usr/bin/codesign", str(shims / "codesign"))
                                .replace("/usr/bin/xattr", str(shims / "xattr")),
                            )
                            cmd = ["/bin/bash", str(script_p), "--source", str(src), "--appdir", str(apps)]

                        env = _make_isolated_installer_env(iso, extra={
                            "FLUX_INSTALL_APPDIR": str(apps),
                            "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                            "FLUX_DEFAULTS_BIN": str(def_125 if fail_stage == "prefs" else (iso / "stub-defaults")),
                            "FLUX_PLUGINKIT_BIN": str(pk_record if fail_stage == "prefs" else pk_125),
                            "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
                        })
                        r = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
                        self.assertEqual(r.returncode, 125, f"F-06 ({variant}/{fail_stage}) expected 125, got {r.returncode}:\n{r.stderr}")
                        if fail_stage == "prefs":
                            self.assertFalse(later_called.exists(), f"F-06 ({variant}): Must NOT launch election helper after prefs 125")
                        if variant == "vendor" and fail_stage == "election":
                            self.assertTrue((stage_dir / "ql-election-live.out").exists(), "F-06 (vendor): Must retain election capture file on 125")
                        self.assertTrue((apps / ".flux-install.txn.json").is_file(), f"F-06 ({variant}/{fail_stage}): Pending journal must remain on 125")

    # ------------------------------------------------------------------
    # F-07 (P1): update-homebrew-cask.sh --resume-manual rejects redirected GIT_DIR / GIT_WORK_TREE
    # ------------------------------------------------------------------
    def test_f07_homebrew_resume_manual_rejects_redirected_git_dir_and_work_tree(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f07-") as d:
            tmp = Path(d)
            g_env = _clean_git_env()
            origin = tmp / "origin.git"
            subprocess.run(["git", "init", "--bare", "-b", "master", str(origin)], env=g_env, check=True, capture_output=True)
            clone_a = tmp / "tap-a"
            clone_b = tmp / "tap-b"
            subprocess.run(["git", "clone", str(origin), str(clone_a)], env=g_env, check=True, capture_output=True)
            for p in (clone_a / "Casks", clone_a / "Drafts"):
                p.mkdir(parents=True, exist_ok=True)
            cask_base = 'cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "' + ("0" * 64) + '"\nend\n'
            (clone_a / "Casks" / "flux-markdown.rb").write_text(cask_base, encoding="utf-8")
            (clone_a / "Drafts" / "flux-markdown-official.rb").write_text(cask_base, encoding="utf-8")
            for args in (
                ["config", "user.name", "Tester"],
                ["config", "user.email", "tester@example.com"],
                ["add", "."],
                ["commit", "-m", "init"],
                ["push", "origin", "master"],
            ):
                subprocess.run(["git", "-C", str(clone_a), *args], env=g_env, check=True, capture_output=True)
            subprocess.run(["git", "clone", str(origin), str(clone_b)], env=g_env, check=True, capture_output=True)
            base_oid = subprocess.check_output(["git", "-C", str(clone_b), "rev-parse", "HEAD"], env=g_env, text=True).strip()
            idx_b_before = (clone_b / ".git" / "index").read_bytes()

            # Mutate A's cask files + create pending handoff, then invoke --resume-manual with GIT_DIR/GIT_WORK_TREE -> B!
            new_cask = cask_base.replace("1.0.0", "1.2.3").replace("0" * 64, "a" * 64)
            (clone_a / "Casks" / "flux-markdown.rb").write_text(new_cask, encoding="utf-8")
            (clone_a / "Drafts" / "flux-markdown-official.rb").write_text(new_cask, encoding="utf-8")
            pending = clone_a / ".flux-cask-pending-v1.2.3.json"
            pending.write_text(json.dumps({"version": "1.2.3", "base_oid": base_oid}), encoding="utf-8")

            redir_env = _clean_git_env(
                HOMEBREW_TAP_DIR=str(clone_a),
                GIT_DIR=str(clone_b / ".git"),
                GIT_WORK_TREE=str(clone_b),
            )
            r = subprocess.run(
                ["bash", str(ROOT / "scripts" / "update-homebrew-cask.sh"), "--resume-manual", "1.2.3"],
                cwd=str(ROOT), env=redir_env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, "F-07: Must reject redirected GIT_DIR/GIT_WORK_TREE")
            self.assertIn("Redirected Git environment variable", r.stderr)
            self.assertEqual(subprocess.check_output(["git", "-C", str(clone_b), "rev-parse", "HEAD"], env=g_env, text=True).strip(), base_oid)
            self.assertEqual(subprocess.check_output(["git", "-C", str(clone_a), "rev-parse", "HEAD"], env=g_env, text=True).strip(), base_oid)
            self.assertEqual((clone_b / ".git" / "index").read_bytes(), idx_b_before)
            self.assertTrue(pending.is_file())

    # ------------------------------------------------------------------
    # F-08 (P1): generate-appcast.sh and release-manifest.py agree on legacy absent dmg_path
    # ------------------------------------------------------------------
    def test_f08_generate_appcast_manifest_dmg_resolver_handles_legacy_unique_and_rejects_ambiguous(self) -> None:
        src = (ROOT / "scripts" / "generate-appcast.sh").read_text(encoding="utf-8")
        m = re.search(r"PY_VERIFY_MANIFEST_DMG'\n(.*?)\nPY_VERIFY_MANIFEST_DMG\b", src, re.S)
        self.assertIsNotNone(m)
        py_code = m.group(1)

        with tempfile.TemporaryDirectory(prefix="flux-r44-f08-") as d:
            tmp = Path(d)
            art = tmp / "build" / "artifacts"
            art.mkdir(parents=True)
            mf = art / "release-manifest-v1.9.100.json"
            good_sha = "b" * 64

            # 1) Legacy manifest with absent dmg_path and unique .dmg in sha256 -> ACCEPTED!
            mf.write_text(json.dumps({"version": "1.9.100", "sha256": {"build/artifacts/v1.9.100/FluxMarkdown.dmg": good_sha, "other.tar.gz": "c" * 64}}), encoding="utf-8")
            r_ok = subprocess.run([sys.executable, "-c", py_code, str(tmp), "1.9.100", good_sha], capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

            # 2) Ambiguous 2 .dmg entries without dmg_path -> REJECTED!
            mf.write_text(json.dumps({"version": "1.9.100", "sha256": {"a.dmg": good_sha, "b.dmg": good_sha}}), encoding="utf-8")
            r_amb = subprocess.run([sys.executable, "-c", py_code, str(tmp), "1.9.100", good_sha], capture_output=True, text=True)
            self.assertNotEqual(r_amb.returncode, 0)

            # 3) Explicit mismatched dmg_path -> REJECTED!
            mf.write_text(json.dumps({"version": "1.9.100", "dmg_path": "missing.dmg", "sha256": {"a.dmg": good_sha}}), encoding="utf-8")
            r_mis = subprocess.run([sys.executable, "-c", py_code, str(tmp), "1.9.100", good_sha], capture_output=True, text=True)
            self.assertNotEqual(r_mis.returncode, 0)

            # 4) Hash mismatch -> REJECTED!
            mf.write_text(json.dumps({"version": "1.9.100", "sha256": {"a.dmg": "d" * 64}}), encoding="utf-8")
            r_hash = subprocess.run([sys.executable, "-c", py_code, str(tmp), "1.9.100", good_sha], capture_output=True, text=True)
            self.assertNotEqual(r_hash.returncode, 0)

    # ------------------------------------------------------------------
    # F-09 (P1) & F-15 (P2): asset-closure.py enforces 32 MiB RendererBundleSchemeHandler ceiling
    # AND traverses active inline <style> @import / url(...) dependencies while ignoring <template>
    # ------------------------------------------------------------------
    def test_f09_and_f15_asset_closure_32mib_ceiling_and_inline_style_closure(self) -> None:
        ac = _load_py_module("ac_r44", ROOT / "scripts" / "issue64" / "asset-closure.py")
        renderer = ROOT / "web-renderer"
        dist = renderer / "dist"
        if not (dist / "index.html").is_file():
            self.skipTest("web-renderer/dist not built")

        with tempfile.TemporaryDirectory(prefix="flux-r44-f09-f15-") as d:
            tmp = Path(d)
            # F-09: Verify exact 33,554,432-byte limit passes and 33,554,433 bytes fails!
            pkg = tmp / "pkg-f09"
            shutil.copytree(dist, pkg)
            manifest_p = pkg / ".vite" / "manifest.json"
            mf = json.loads(manifest_p.read_text(encoding="utf-8"))
            lazy_rel = "assets/f09-lazy-test.wasm"
            lazy_p = pkg / lazy_rel
            mf["__f09_lazy__"] = {"file": lazy_rel}
            manifest_p.write_text(json.dumps(mf), encoding="utf-8")

            # Use sparse file (truncate) so allocating 32 MiB is instant with minimal disk usage!
            with open(lazy_p, "wb") as f:
                f.truncate(33_554_432)
            res_exact = ac.verify_bundle(pkg, renderer)
            self.assertEqual(res_exact["mode"], "host")

            with open(lazy_p, "wb") as f:
                f.truncate(33_554_433)
            with self.assertRaisesRegex(ValueError, "32 MiB"):
                ac.verify_bundle(pkg, renderer)

            # F-15: Active inline <style> @import & nested url(...) must be verified; <template> inert <style> ignored!
            pkg2 = tmp / "pkg-f15"
            shutil.copytree(dist, pkg2)
            idx_p = pkg2 / "index.html"
            orig_html = idx_p.read_text(encoding="utf-8")

            # Missing inline @import -> REJECTED!
            idx_p.write_text(orig_html.replace("</head>", '<style>@import "assets/missing-inline.css";</style></head>'), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "missing-inline.css"):
                ac.verify_bundle(pkg2, renderer)

            # Present inline @import pointing to CSS with missing nested url(...) -> REJECTED!
            (pkg2 / "assets" / "present-inline.css").write_text('@import "nested-ok.css"; body { background: url("missing-bg.png"); }\n', encoding="utf-8")
            (pkg2 / "assets" / "nested-ok.css").write_text("/* ok */\n", encoding="utf-8")
            idx_p.write_text(orig_html.replace("</head>", '<style>@import "assets/present-inline.css";</style></head>'), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "missing-bg.png"):
                ac.verify_bundle(pkg2, renderer)

            # All inline + nested deps present AND inert <template><style>@import "nope.css"</style></template> -> ACCEPTED!
            (pkg2 / "assets" / "missing-bg.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            idx_p.write_text(
                orig_html.replace(
                    "</head>",
                    '<style>@import "assets/present-inline.css";</style>'
                    '<template><style>@import "assets/inert-nonexistent.css";</style></template></head>',
                ),
                encoding="utf-8",
            )
            res_f15 = ac.verify_bundle(pkg2, renderer)
            self.assertEqual(res_f15["mode"], "host")

    # ------------------------------------------------------------------
    # F-10 (P1): CI Python matrix requires distinct interpreters and 4-field executable identity
    # ------------------------------------------------------------------
    def test_f10_ci_matrix_rejects_identical_interpreters_symlinks_and_missing_fourth_field(self) -> None:
        ci_text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn('[ "$path_py_real" = "$apple_py_real" ]', ci_text)
        m_mat = re.search(r"PY_MATRIX_GUARD'\n(.*?)\n\s*PY_MATRIX_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_mat)
        mat_code = textwrap.dedent(m_mat.group(1))
        discovered = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.py"))

        with tempfile.TemporaryDirectory(prefix="flux-r44-f10-") as d:
            tmp = Path(d)
            real_a = _make_exec(tmp / "py-a", "#!/bin/sh\n")
            real_b = _make_exec(tmp / "py-b", "#!/bin/sh\n")
            alias_b = tmp / "py-b-alias"
            alias_b.symlink_to(real_b)

            # 1) Positive control: two distinct executables, 4 fields -> PASS!
            good = [f"path-python3|full|{s}|{real_a}" for s in discovered] + [f"apple-python3|full|{s}|{real_b}" for s in discovered]
            r_ok = subprocess.run([sys.executable, "-c", mat_code, *good], cwd=ROOT, env=_clean_git_env(EXPECTED_PATH_PY_REAL=str(real_a), EXPECTED_APPLE_PY_REAL=str(real_b)), capture_output=True, text=True)
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

            # 2) Identical expected executables -> FAIL!
            same = [f"path-python3|full|{s}|{real_b}" for s in discovered] + [f"apple-python3|full|{s}|{real_b}" for s in discovered]
            r_same = subprocess.run([sys.executable, "-c", mat_code, *same], cwd=ROOT, env=_clean_git_env(EXPECTED_PATH_PY_REAL=str(real_b), EXPECTED_APPLE_PY_REAL=str(real_b)), capture_output=True, text=True)
            self.assertNotEqual(r_same.returncode, 0)

            # 3) Symlink alias resolving to same realpath -> FAIL!
            aliased = [f"path-python3|full|{s}|{alias_b}" for s in discovered] + [f"apple-python3|full|{s}|{real_b}" for s in discovered]
            r_alias = subprocess.run([sys.executable, "-c", mat_code, *aliased], cwd=ROOT, env=_clean_git_env(EXPECTED_PATH_PY_REAL=str(alias_b), EXPECTED_APPLE_PY_REAL=str(real_b)), capture_output=True, text=True)
            self.assertNotEqual(r_alias.returncode, 0)

            # 4) 3-field records missing fourth identity field -> FAIL!
            three_f = [f"path-python3|full|{s}" for s in discovered] + [f"apple-python3|full|{s}" for s in discovered]
            r_3f = subprocess.run([sys.executable, "-c", mat_code, *three_f], cwd=ROOT, env=_clean_git_env(EXPECTED_PATH_PY_REAL=str(real_a), EXPECTED_APPLE_PY_REAL=str(real_b)), capture_output=True, text=True)
            self.assertNotEqual(r_3f.returncode, 0)

    # ------------------------------------------------------------------
    # F-11 (P2): Interrupted election checkpoint temp slot is cleanly collected while preserving lookalikes
    # ------------------------------------------------------------------
    def test_f11_interrupted_election_checkpoint_temp_slot_cleaned_and_lookalike_preserved(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f11-") as d:
            tmp = Path(d)
            apps = tmp / "Apps"
            apps.mkdir()
            iso = tmp / "iso"
            shims = tmp / "shims"
            _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "duti", "#!/bin/sh\nexit 99\n")
            _make_exec(shims / "swift", "#!/bin/sh\nexit 99\n")
            roles_file = tmp / "roles.json"
            roles_file.write_text(json.dumps({"net.daringfireball.markdown": {"all": "com.example.E"}}), encoding="utf-8")
            helper_body = _make_stateful_role_helper_body(roles_file)
            app = _make_fake_flux_app(apps / "FluxMarkdown.app", version="1.0.0", helper_body=helper_body)
            src = _make_fake_flux_app(tmp / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=helper_body)
            app_st = os.lstat(app)

            # Case 1: Interrupted retirement leaves dedicated `ql-election-written.json.retire.tmp` -> replay cleans stage!
            stage1 = apps / ".flux-dev-install.f11a"
            stage1.mkdir(mode=0o700)
            s1_st = os.lstat(stage1)
            em1 = stage1 / "ql-election-written.json"
            em1.write_text(json.dumps({"priorElection": "disabled", "wroteElection": "use"}), encoding="utf-8")
            (stage1 / "ql-election-written.json.retire.tmp").write_text('{"retired":true}', encoding="utf-8")
            pk_disabled = _make_exec(tmp / "pk-disabled", f"#!/bin/sh\nprintf -- '-    com.xykong.Markdown.QuickLook(1.0)    {app}/Contents/PlugIns/MarkdownPreview.appex\\n'\nexit 0\n")
            txn1 = {
                "schema_version": 2, "writer": "dev", "phase": "rollback", "initial_target_state": "present",
                "target": str(app), "backup": str(stage1 / "previous.app"), "backup_id": f"{app_st.st_dev}:{app_st.st_ino}",
                "rollback_slot": "", "staged": str(stage1 / "FluxMarkdown.app"), "staged_id": "0:0",
                "stage_dir": str(stage1), "stage_dir_id": f"{s1_st.st_dev}:{s1_st.st_ino}",
                "bundle_pending": False, "reregister_pending": False, "ql_prefs_pending": False,
                "ql_election_pending": True, "editor_restore_pending": False,
                "ql_prefs_snapshot": "", "ql_prefs_write_marker": "", "ql_election_write_marker": str(em1),
                "user_uid": str(os.getuid()),
            }
            (apps / ".flux-install.txn.json").write_text(json.dumps(txn1), encoding="utf-8")
            dev_script = tmp / "install.sh"
            _make_exec(
                dev_script,
                (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                .replace("/usr/bin/codesign", str(shims / "codesign")),
            )
            env = _make_isolated_installer_env(iso, extra={
                "FLUX_INSTALL_APPDIR": str(apps),
                "FLUX_PLUGINKIT_BIN": str(pk_disabled),
                "FLUX_TEST_FAIL_DEFAULT_ROLES": "1",
                "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
            })
            subprocess.run(["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src)], cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
            self.assertFalse(stage1.exists(), "F-11: Owned dedicated retirement temp slot must allow verified stage cleanup")

            # Case 2: Unrelated lookalike `.ql-elec-ret-foreign.tmp` MUST be preserved untouched!
            stage2 = apps / ".flux-dev-install.f11b"
            stage2.mkdir(mode=0o700)
            s2_st = os.lstat(stage2)
            em2 = stage2 / "ql-election-written.json"
            em2.write_text(json.dumps({"priorElection": "disabled", "wroteElection": "use"}), encoding="utf-8")
            lookalike = stage2 / ".ql-elec-ret-foreign.tmp"
            lookalike.write_text("KEEP-ME", encoding="utf-8")
            txn2 = dict(txn1, backup=str(stage2 / "previous.app"), staged=str(stage2 / "FluxMarkdown.app"), stage_dir=str(stage2), stage_dir_id=f"{s2_st.st_dev}:{s2_st.st_ino}", ql_election_write_marker=str(em2))
            (apps / ".flux-install.txn.json").write_text(json.dumps(txn2), encoding="utf-8")
            subprocess.run(["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src)], cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
            self.assertTrue(lookalike.is_file(), "F-11: Unrelated lookalike file must be preserved untouched")
            self.assertEqual(lookalike.read_text(encoding="utf-8"), "KEEP-ME")

    # ------------------------------------------------------------------
    # F-12 (P2) & F-13 (P2): verify-release-correction.py normalizes Sparkle identities & parses Homebrew alignment whitespace
    # ------------------------------------------------------------------
    def test_f12_and_f13_release_correction_sparkle_identity_and_homebrew_whitespace(self) -> None:
        vrc = _load_py_module("vrc_r44", ROOT / "scripts" / "verify-release-correction.py")
        with tempfile.TemporaryDirectory(prefix="flux-r44-f12-f13-") as d:
            tmp = Path(d)
            # F-12: Enclosure-attribute-only version passes; conflicting/duplicate versions fail!
            attr_before = tmp / "before.xml"
            attr_after = tmp / "after.xml"
            xml_tpl = (
                '<?xml version="1.0" encoding="utf-8"?>'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                '<channel><title>Flux</title>'
                '<item><title>v1.66.973</title><description><![CDATA[{desc}]]></description>'
                '<enclosure url="https://example.com/a.dmg" sparkle:version="973" sparkle:shortVersionString="1.66.973" length="10" type="application/octet-stream"/>'
                '</item>{extra}</channel></rss>'
            )
            attr_before.write_text(xml_tpl.format(desc="Old notes", extra=""), encoding="utf-8")
            attr_after.write_text(xml_tpl.format(desc="Updated notes", extra=""), encoding="utf-8")
            r_attr = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts" / "verify-release-correction.py"), "verify-appcast-invariance",
                 "--before", str(attr_before), "--after", str(attr_after), "--version", "1.66.973"],
                capture_output=True, text=True,
            )
            self.assertEqual(r_attr.returncode, 0, r_attr.stderr)

            # Duplicate normalized version (one element, one enclosure-only) -> REJECTED!
            dup_extra = (
                '<item><title>Dup</title><sparkle:shortVersionString>1.66.973</sparkle:shortVersionString>'
                '<description>D</description><enclosure url="https://example.com/b.dmg" sparkle:version="974" length="10" type="application/octet-stream"/></item>'
            )
            attr_before.write_text(xml_tpl.format(desc="Old", extra=dup_extra), encoding="utf-8")
            attr_after.write_text(xml_tpl.format(desc="New", extra=dup_extra), encoding="utf-8")
            r_dup = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts" / "verify-release-correction.py"), "verify-appcast-invariance",
                 "--before", str(attr_before), "--after", str(attr_after), "--version", "1.66.973"],
                capture_output=True, text=True,
            )
            self.assertNotEqual(r_dup.returncode, 0, "F-12: Duplicate normalized version must fail")

            # Conflicting element vs enclosure attribute -> REJECTED!
            conflict_xml = (
                '<?xml version="1.0" encoding="utf-8"?>'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                '<channel><item><sparkle:shortVersionString>1.66.973</sparkle:shortVersionString>'
                '<description>Notes</description>'
                '<enclosure url="https://example.com/a.dmg" sparkle:version="973" sparkle:shortVersionString="1.66.974" length="10" type="application/octet-stream"/>'
                '</item></channel></rss>'
            )
            attr_before.write_text(conflict_xml, encoding="utf-8")
            attr_after.write_text(conflict_xml, encoding="utf-8")
            r_conf = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts" / "verify-release-correction.py"), "verify-appcast-invariance",
                 "--before", str(attr_before), "--after", str(attr_after), "--version", "1.66.973"],
                capture_output=True, text=True,
            )
            self.assertNotEqual(r_conf.returncode, 0, "F-12: Conflicting element/attribute version must fail")

            # F-13: Cask parser accepts alignment spaces & tabs, ignores heredocs/nested blocks, catches duplicates!
            aligned = (
                'cask "flux-markdown" do\n'
                '  version    "1.66.973"\n'
                '  sha256\t"' + ("e" * 64) + '"\n'
                '  caveats <<~EOS\n'
                '    version "9.9.9"\n'
                '    sha256 "' + ("f" * 64) + '"\n'
                '  EOS\n'
                'end\n'
            )
            parsed = vrc._parse_cask_top_level_metadata(aligned)
            self.assertEqual(parsed["versions"], ["1.66.973"])
            self.assertEqual(parsed["sha256"], ["e" * 64])
            dup_cask = aligned.replace("end\n", '  version "1.66.974"\nend\n')
            self.assertEqual(len(vrc._parse_cask_top_level_metadata(dup_cask)["versions"]), 2)

    # ------------------------------------------------------------------
    # F-14 (P2): build-release-remotely.sh treats missing head_sha / display_title & total_count mismatch as inconclusive
    # ------------------------------------------------------------------
    def test_f14_remote_dispatch_rejects_incomplete_row_fields_and_contradictory_totals(self) -> None:
        src = (ROOT / "scripts" / "build-release-remotely.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"(def _parse_iso_utc.*?)(?=\ndef _normalize_repo_name)", src, re.S)
        self.assertIsNotNone(m_fn)
        fn_src = m_fn.group(1)

        def run_reconcile(payload):
            ns = {
                "datetime": __import__("datetime"),
                "json": json,
                "os": os,
                "re": re,
                "target_repo": "xykong/flux-markdown",
                "expected_commit": "a" * 40,
                "remaining_budget": lambda: 60.0,
                "run_bounded": lambda _argv: (0, json.dumps(payload), ""),
            }
            exec(fn_src, ns)
            return ns["reconcile_pending_dispatch"]("tok44", "")

        row1 = {"id": 1, "head_sha": "a" * 40, "display_title": "Release [tok44]", "html_url": "https://ex/1", "created_at": "2026-12-27T12:00:00Z"}
        # Missing head_sha on row carrying token -> transient-error (never found)!
        st_nosha, _, _, _ = run_reconcile({"total_count": 2, "workflow_runs": [row1, {"id": 2, "display_title": "Release [tok44]"}]})
        self.assertEqual(st_nosha, "transient-error")
        # Matching commit missing display_title -> transient-error!
        st_notitle, _, _, _ = run_reconcile({"total_count": 2, "workflow_runs": [row1, {"id": 2, "head_sha": "a" * 40}]})
        self.assertEqual(st_notitle, "transient-error")
        # 1 row returned against total_count=0 -> transient-error!
        st_zero, _, _, _ = run_reconcile({"total_count": 0, "workflow_runs": [row1]})
        self.assertEqual(st_zero, "transient-error")
        # Complete two-match page -> ambiguous!
        row2 = dict(row1, id=2, html_url="https://ex/2")
        st_amb, _, _, _ = run_reconcile({"total_count": 2, "workflow_runs": [row1, row2]})
        self.assertEqual(st_amb, "ambiguous")

    # ------------------------------------------------------------------
    # F-16 (P2): feishu-upstream-watch.cjs retrying a legacy v1 pending comment does not emit spurious comment_edited
    # ------------------------------------------------------------------
    def test_f16_feishu_legacy_pending_retry_preserves_v1_version_until_live_match(self) -> None:
        js = textwrap.dedent(f"""
        const assert = require('node:assert/strict');
        const crypto = require('node:crypto');
        const mod = require({json.dumps(str(ROOT / "scripts" / "feishu-upstream-watch.cjs"))});
        const issue = {{ title: 'PF', state: 'open', labels: [], updated_at: '2026-12-27T00:00:00Z', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' }};
        const comment = {{
          id: 555,
          user: {{ login: 'alice' }},
          body: 'Looks good',
          html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-555',
          updated_at: '2026-12-27T01:00:00Z',
        }};
        const legacyV1 = crypto.createHash('sha256').update(JSON.stringify(['alice', 'Looks good', comment.html_url]), 'utf8').digest('hex');
        const pending = {{
          eventKind: 'comment_created',
          action: 'created',
          actor: 'alice',
          issueTitle: 'PF',
          url: comment.html_url,
          body: 'msg',
          text: 'msg\\n' + comment.html_url,
          nextState: {{ commentId: '555', updatedAt: comment.updated_at, contentSha256: legacyV1 }},
        }};
        pending.pendingId = mod.computePendingTransitionId(pending);
        const state = {{
          version: 1,
          generation: 5,
          metadata: JSON.stringify({{ title: 'PF', state: 'open', labels: [] }}),
          comments: {{}},
          commentDigests: {{}},
          commentDigestVersion: 2,
          pending,
        }};
        (async () => {{
          const prepRetry = mod.prepareNextDelivery(state, issue, [comment], () => {{}}, {{
            allowBaselineInit: false,
            resolvePending: 'retry',
            expectedPendingGeneration: 5,
            expectedPendingId: pending.pendingId,
          }});
          assert.equal(prepRetry.status, 'pending-retrying');
          await mod.deliverPending(state, async () => {{}}, () => {{}});
          // Next poll with UNCHANGED comment must NOT emit comment_edited!
          const nextUnchanged = mod.prepareNextDelivery(state, issue, [comment], () => {{}}, {{ allowBaselineInit: false }});
          assert.notEqual(nextUnchanged.status, 'pending-prepared', 'Unchanged comment after legacy retry must not emit comment_edited');
          assert.equal(state.pending, undefined);
          // Genuine same-second edit MUST still emit comment_edited!
          const edited = {{ ...comment, body: 'Edited body in same second' }};
          const nextEdited = mod.prepareNextDelivery(state, issue, [edited], () => {{}}, {{ allowBaselineInit: false }});
          assert.equal(nextEdited.status, 'pending-prepared');
          assert.equal(state.pending.eventKind, 'comment_edited');
          console.log('F16_OK');
        }})();
        """)
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("F16_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-17 (P2): label-merged-pr.yml handles comma before relative revert clause AND coordinated predicates
    # ------------------------------------------------------------------
    def test_f17_label_merged_pr_comma_revert_and_coordinated_predicates(self) -> None:
        wf = (ROOT / ".github" / "workflows" / "label-merged-pr.yml").read_text(encoding="utf-8")
        m_js = re.search(r"script:\s*\|\n(.*)", wf, re.S)
        self.assertIsNotNone(m_js)
        script_body = textwrap.dedent(m_js.group(1))
        runner = textwrap.dedent(f"""
        const assert = require('node:assert/strict');
        const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
        const fn = new AsyncFunction('github', 'context', 'core', {json.dumps(script_body)});
        async function runBody(body) {{
          const added = [];
          const github = {{
            rest: {{
              issues: {{
                get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
                addLabels: async ({{ issue_number, labels }}) => {{ added.push([issue_number, labels]); }},
              }},
            }},
          }};
          const context = {{
            repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
            payload: {{ pull_request: {{ number: 500, merged: true, base: {{ ref: 'master' }}, title: 't', body }} }},
          }};
          const core = {{ setFailed: (m) => {{ throw new Error(m); }} }};
          await fn(github, context, core);
          return added.map(([n]) => n);
        }}
        (async () => {{
          assert.deepEqual(await runBody('This reverts a change, which fixed #47. Resolves #48.'), [48]);
          assert.deepEqual(await runBody('This change reverts a commit fixing #23 and fixes #24.'), [24]);
          console.log('F17_OK');
        }})();
        """)
        r = subprocess.run(["node", "-e", runner], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("F17_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-18 (P2): go/check.cjs executes blocking scripts BEFORE deferred scripts (and rejects async)
    # ------------------------------------------------------------------
    def test_f18_redirect_check_models_blocking_before_deferred_and_rejects_async(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f18-") as d:
            tmp = Path(d)
            (tmp / "channels.js").write_text("globalThis.enabled = true;\n", encoding="utf-8")
            (tmp / "redirect.js").write_text(
                "if (globalThis.enabled) {\n"
                "  const p = new URLSearchParams(location.search);\n"
                "  const vals = p.getAll('u');\n"
                "  if (vals.length === 1 && vals[0] === '1001') location.replace('https://t.xykong.cc/p/1001');\n"
                "}\n",
                encoding="utf-8",
            )
            bad_html = tmp / "mixed.html"
            bad_html.write_text('<script defer src="channels.js"></script><script src="redirect.js"></script>', encoding="utf-8")
            good_html = tmp / "both-defer.html"
            good_html.write_text('<script defer src="channels.js"></script><script defer src="redirect.js"></script>', encoding="utf-8")
            async_html = tmp / "async.html"
            async_html.write_text('<script async src="redirect.js"></script>', encoding="utf-8")

            js = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const chk = require({json.dumps(str(ROOT / "go" / "check.cjs"))});
            assert.throws(() => chk.verifyRedirectPage({json.dumps(str(bad_html))}), 'blocking before deferred must fail');
            assert.throws(() => chk.verifyRedirectPage({json.dumps(str(async_html))}), /async/i);
            chk.verifyRedirectPage({json.dumps(str(good_html))});
            console.log('F18_OK');
            """)
            r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("F18_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-19 (P2): diagnose-update.sh wait_bounded_ms sends ALRM to background subshell PID, NOT main shell $$
    # ------------------------------------------------------------------
    def test_f19_diagnose_update_background_wait_alarms_subshell_not_main(self) -> None:
        src = (ROOT / "scripts" / "diagnose-update.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"(wait_bounded_ms\(\) \{.*?\n\})", src, re.S)
        self.assertIsNotNone(m_fn)
        with tempfile.TemporaryDirectory(prefix="flux-r44-f19-") as d:
            tmp = Path(d)
            ps_stub = _make_exec(tmp / "ps-zombie", "#!/bin/sh\necho ' Z+'\nexit 0\n")
            alrm_target_log = tmp / "alrm-target.txt"
            main_alrm_flag = tmp / "main-got-alrm.flag"
            timer_wrapper = _make_exec(
                tmp / "timer-perl",
                f"#!/bin/sh\n"
                f"echo \"$PPID\" > {json.dumps(str(alrm_target_log))}\n"
                'exec /usr/bin/perl "$@"\n',
            )
            harness = tmp / "harness.sh"
            _make_exec(
                harness,
                "#!/bin/bash\nset -u\n"
                f"PS_BIN={json.dumps(str(ps_stub))}\n"
                f"export FLUX_WAIT_REAP_TIMER_BIN={json.dumps(str(timer_wrapper))}\n"
                "export FLUX_WAIT_REAP_DEADLINE_SEC=0.25\n"
                "active_wait_pid=\n"
                f"trap 'echo hit > {json.dumps(str(main_alrm_flag))}' ALRM\n"
                + m_fn.group(1) + "\n"
                "main_pid=$$\n"
                "(\n"
                "  /bin/sleep 5 &\n"
                "  child=$!\n"
                "  rc=0\n"
                "  wait_bounded_ms \"$child\" 500 || rc=$?\n"
                "  kill -KILL \"$child\" 2>/dev/null || true\n"
                "  wait \"$child\" 2>/dev/null || true\n"
                "  exit \"$rc\"\n"
                ") &\n"
                "bg_pid=$!\n"
                "bg_rc=0\n"
                "wait \"$bg_pid\" || bg_rc=$?\n"
                "echo \"MAIN=$main_pid BG=$bg_pid RC=$bg_rc\"\n",
            )
            r = subprocess.run(["/bin/bash", str(harness)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertFalse(main_alrm_flag.exists(), "F-19: Main shell must NEVER receive background wait's SIGALRM")
            self.assertIn("RC=124", r.stdout, r.stdout)
            m_ids = re.search(r"MAIN=(\d+) BG=(\d+)", r.stdout)
            self.assertIsNotNone(m_ids)
            self.assertEqual(alrm_target_log.read_text(encoding="utf-8").strip(), m_ids.group(2))

    # ------------------------------------------------------------------
    # F-20 (P2): diagnose-quicklook.sh bounds live plist export readback (rejects FIFO, replacement, oversize)
    # ------------------------------------------------------------------
    def test_f20_diagnose_quicklook_live_order_rejects_fifo_replacement_and_oversize(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f20-") as d:
            tmp = Path(d)
            app = _make_fake_flux_app(tmp / "FluxMarkdown.app", helper_body="#!/bin/sh\nexit 0\n")
            ok_stub = _make_exec(tmp / "ok", "#!/bin/sh\nexit 0\n")
            valid_plist = plistlib.dumps({"displayOrder": ["com.xykong.Markdown.QuickLook", "com.other.QL"]})
            valid_plist_file = tmp / "valid.plist"
            valid_plist_file.write_bytes(valid_plist)
            def_valid = _make_exec(tmp / "def-valid", f"#!/bin/sh\ncat {json.dumps(str(valid_plist_file))}\n")
            def_huge = _make_exec(
                tmp / "def-huge",
                f"#!{sys.executable}\nimport sys\nsys.stdout.buffer.write(b'A' * (5 * 1024 * 1024))\n",
            )

            base_env = _clean_git_env(
                FLUX_DIAG_CMD_TIMEOUT="3",
                FLUX_DIAG_CODESIGN_BIN=str(ok_stub),
                FLUX_DIAG_SPCTL_BIN=str(ok_stub),
                FLUX_DIAG_PLUGINKIT_BIN=str(ok_stub),
            )
            # 1) Valid plist -> true!
            r_ok = subprocess.run(["bash", str(ROOT / "scripts" / "diagnose-quicklook.sh"), "--app", str(app)], env=dict(base_env, FLUX_DIAG_DEFAULTS_BIN=str(def_valid)), capture_output=True, text=True, timeout=15)
            self.assertIn("flux_first_in_saved_order=true", r_ok.stdout, r_ok.stdout + r_ok.stderr)
            # 2) FIFO replacement -> bounded unknown (never hangs)!
            r_fifo = subprocess.run(["bash", str(ROOT / "scripts" / "diagnose-quicklook.sh"), "--app", str(app)], env=dict(base_env, FLUX_DIAG_DEFAULTS_BIN=str(def_valid), FLUX_DIAG_TEST_REPLACE_ORDER_WITH_FIFO="1"), capture_output=True, text=True, timeout=15)
            self.assertIn("flux_first_in_saved_order=unknown", r_fifo.stdout)
            # 3) Forged replacement regular file -> bounded unknown!
            r_forged = subprocess.run(["bash", str(ROOT / "scripts" / "diagnose-quicklook.sh"), "--app", str(app)], env=dict(base_env, FLUX_DIAG_DEFAULTS_BIN=str(def_valid), FLUX_DIAG_TEST_REPLACE_ORDER_WITH_FILE="1"), capture_output=True, text=True, timeout=15)
            self.assertIn("flux_first_in_saved_order=unknown", r_forged.stdout)
            # 4) Oversized (>4 MiB) stream -> bounded unknown!
            r_huge = subprocess.run(["bash", str(ROOT / "scripts" / "diagnose-quicklook.sh"), "--app", str(app)], env=dict(base_env, FLUX_DIAG_DEFAULTS_BIN=str(def_huge)), capture_output=True, text=True, timeout=15)
            self.assertIn("flux_first_in_saved_order=unknown", r_huge.stdout)

    # ------------------------------------------------------------------
    # F-21 (P2) & F-22 (P2): verify_truncation.sh validates PREVIEW_WAIT, polls exit promptly,
    # and gives expired monotonic deadline precedence over late stop markers
    # ------------------------------------------------------------------
    def test_f21_and_f22_verify_truncation_preview_wait_and_deadline_precedence(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-f21-f22-") as d:
            tmp = Path(d)
            big_md = tmp / "big.md"
            big_md.write_bytes(b"# H\n" + (b"x" * (2_097_152 + 128)))
            launched = tmp / "launched.flag"
            log_stub = _make_exec(tmp / "log", f"#!/bin/sh\necho log >> {json.dumps(str(launched))}\nsleep 5\n")
            ql_fail = _make_exec(tmp / "ql-fail", f"#!/bin/sh\necho ql >> {json.dumps(str(launched))}\nexit 7\n")

            # F-21a: Excessive FLUX_TRUNCATION_PREVIEW_WAIT=86400 rejected with rc=2 and ZERO launches!
            r_bad = subprocess.run(
                ["bash", str(ROOT / "scripts" / "verify_truncation.sh"), str(big_md)],
                env=_clean_git_env(FLUX_TRUNCATION_PREVIEW_WAIT="86400", FLUX_LOG_BIN=str(log_stub), FLUX_QLMANAGE_BIN=str(ql_fail)),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_bad.returncode, 2)
            self.assertFalse(launched.exists(), "F-21: Invalid preview wait must not launch helpers")

            # F-21b: Immediate qlmanage failure returns promptly even with valid 30s preview wait!
            t0 = time.monotonic()
            r_fast = subprocess.run(
                ["bash", str(ROOT / "scripts" / "verify_truncation.sh"), str(big_md)],
                env=_clean_git_env(FLUX_TRUNCATION_PREVIEW_WAIT="30", FLUX_LOG_BIN=str(log_stub), FLUX_QLMANAGE_BIN=str(ql_fail)),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r_fast.returncode, 7)
            self.assertLess(elapsed, 8.0, f"F-21: Immediate qlmanage exit took {elapsed:.2f}s instead of returning promptly")

            # F-22: Simultaneous deadline expiry + stop file yields 124 (timeout), while clean stop BEFORE expiry yields 0!
            vt_src = (ROOT / "scripts" / "verify_truncation.sh").read_text(encoding="utf-8")
            dl_pos = vt_src.find("clock_gettime(CLOCK_MONOTONIC) >= $dl")
            stop_pos = vt_src.find("if (-e $stop_file)")
            self.assertGreater(dl_pos, 0)
            self.assertGreater(stop_pos, dl_pos, "F-22: Pre-gate deadline check must precede stop-file check")
            loop_start = vt_src.find("while (!$reaped)")
            self.assertGreater(loop_start, 0)
            loop_slice = vt_src[loop_start:loop_start + 600]
            self.assertLess(
                loop_slice.find("clock_gettime(CLOCK_MONOTONIC) >= $dl"),
                loop_slice.find("if (-e $stop_file)"),
                "F-22: Poll-loop deadline check must precede stop-file check",
            )
            # Live runtime check: child sleeps past max_life=0.25s while parent drops stop_file AFTER expiry -> 124!
            ql_slow = _make_exec(tmp / "ql-slow", "#!/bin/sh\nsleep 10\n")
            r_to = subprocess.run(
                ["bash", str(ROOT / "scripts" / "verify_truncation.sh"), str(big_md)],
                env=_clean_git_env(
                    FLUX_TRUNCATION_QL_MAX_LIFE="0.25",
                    FLUX_TRUNCATION_PREVIEW_WAIT="0.6",
                    FLUX_LOG_BIN=str(log_stub),
                    FLUX_QLMANAGE_BIN=str(ql_slow),
                ),
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_to.returncode, 124, f"F-22: Expired preview with late stop file must return 124, got {r_to.returncode}:\n{r_to.stderr}")

    # ------------------------------------------------------------------
    # F-23 (P2): benchmark/js-bench/bench.mjs enforces 32-bit timer ceiling (2,147,483,647 ms)
    # ------------------------------------------------------------------
    def test_f23_js_bench_rejects_32bit_overflow_timeouts(self) -> None:
        bench_mjs = (ROOT / "benchmark" / "js-bench" / "bench.mjs").resolve()
        # 1) Env var 2147483648 rejected at module load before Playwright launches!
        r_env_bad = subprocess.run(
            ["node", "--input-type=module", "-e", f"await import({json.dumps(bench_mjs.as_uri())});"],
            env=_clean_git_env(BENCH_SAMPLE_TIMEOUT_MS="2147483648"),
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(r_env_bad.returncode, 0)
        self.assertIn("2147483647", r_env_bad.stderr)

        # 2) Exact 2147483647 accepted, and programmatic measureOnPage rejects 2147483648!
        js = textwrap.dedent(f"""
        import assert from 'node:assert/strict';
        const mod = await import({json.dumps(bench_mjs.as_uri())});
        assert.equal(mod.DEFAULT_SAMPLE_TIMEOUT_MS, 2147483647);
        const fakePage = {{ evaluate: async () => true, close: async () => {{}} }};
        await assert.rejects(() => mod.measureOnPage(fakePage, '# x', 'a.md', {{ timeoutMs: 2147483648 }}), /2147483647/);
        console.log('F23_OK');
        """)
        r_ok = subprocess.run(
            ["node", "--input-type=module", "-e", js],
            env=_clean_git_env(BENCH_SAMPLE_TIMEOUT_MS="2147483647"),
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
        self.assertIn("F23_OK", r_ok.stdout)

    # ------------------------------------------------------------------
    # F-24 (P2): monitor-memory.py refuses reused dir with probe-launch.json or *.tmp without spawning
    # ------------------------------------------------------------------
    def test_f24_monitor_memory_refuses_reused_dir_with_probe_launch_or_tmp_scratch(self) -> None:
        mon = ROOT / "scripts" / "research" / "issue64-math" / "monitor-memory.py"
        for seed_name in ("probe-launch.json", "samples.json.tmp", "process-identity.json.tmp", "extra.tmp"):
            with self.subTest(seed=seed_name):
                with tempfile.TemporaryDirectory(prefix="flux-r44-f24-") as d:
                    tmp = Path(d)
                    out_dir = tmp / "out"
                    out_dir.mkdir()
                    spawned = tmp / "spawned.flag"
                    fake_probe = _make_exec(tmp / "fake-probe", f"#!/bin/sh\necho spawned > {json.dumps(str(spawned))}\nexit 0\n")
                    sentinel = out_dir / seed_name
                    sentinel.write_text("SENTINEL-EVIDENCE-BYTES\n", encoding="utf-8")
                    # profile-footprint's monitor.log alongside sentinel stays allowed when alone
                    (out_dir / "monitor.log").write_text("parent log\n", encoding="utf-8")
                    r = subprocess.run(
                        [sys.executable, "-B", str(mon), str(fake_probe), str(out_dir)],
                        cwd=str(ROOT), env=_clean_git_env(), capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r.returncode, 0, f"F-24: Must refuse reused dir containing {seed_name}")
                    self.assertFalse(spawned.exists(), f"F-24: Must not spawn probe when {seed_name} exists")
                    self.assertEqual(sentinel.read_text(encoding="utf-8"), "SENTINEL-EVIDENCE-BYTES\n")

    # ------------------------------------------------------------------
    # F-25 (P2), F-26 (P2), F-27 (P2), F-28 (P2): Standalone Swift probes
    # ------------------------------------------------------------------
    def test_f25_f26_f27_f28_standalone_swift_probes_bounded_no_crash_and_svg_validation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r44-swift-probes-") as d:
            tmp = Path(d)
            # Compile RendererIntegration, DocumentMenuIntegration, TestWindowPolicy, FeedbackFollowUp
            p_integ = tmp / "renderer-integ"
            subprocess.run(
                ["swiftc",
                 str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                 str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                 str(ROOT / "Sources/Shared/RendererBridgePolicy.swift"),
                 str(ROOT / "Sources/Shared/RendererExportPreparation.swift"),
                 str(ROOT / "Sources/Shared/BlockCopyBridge.swift"),
                 str(ROOT / "Sources/Shared/DiagramRasterizer.swift"),
                 str(ROOT / "Sources/Shared/LocalSchemeHandler.swift"),
                 str(ROOT / "Sources/Shared/HTMLEntitiesTable.swift"),
                 str(ROOT / "Sources/Shared/MarkdownImageDataCollector.swift"),
                 str(ROOT / "Sources/Shared/BoundedFileReader.swift"),
                 str(ROOT / "Tests/RendererIntegration/main.swift"), "-o", str(p_integ)],
                check=True, capture_output=True, text=True, timeout=120,
            )
            p_win = tmp / "window-policy"
            subprocess.run(["swiftc", str(ROOT / "Tests/Support/TestWindowPolicy.swift"), str(ROOT / "Tests/TestWindowPolicy/main.swift"), "-o", str(p_win)], check=True, capture_output=True, text=True, timeout=60)
            p_doc = tmp / "doc-menu"
            subprocess.run(["swiftc", "-parse-as-library", str(ROOT / "Sources/Shared/DocumentMenuPolicy.swift"), str(ROOT / "Sources/Shared/TabMRUController.swift"), str(ROOT / "Tests/DocumentMenuIntegration/Probe.swift"), "-o", str(p_doc)], check=True, capture_output=True, text=True, timeout=60)
            p_ffu = tmp / "feedback-followup"
            subprocess.run(
                ["swiftc",
                 str(ROOT / "Sources/Shared/BoundedFileReader.swift"),
                 str(ROOT / "Sources/Shared/HTMLEntitiesTable.swift"),
                 str(ROOT / "Sources/Shared/MarkdownImageDataCollector.swift"),
                 str(ROOT / "Sources/Shared/SharedPreferenceStore.swift"),
                 str(ROOT / "Sources/Shared/ErrorIncident.swift"),
                 str(ROOT / "Sources/Shared/FeedbackFollowUpState.swift"),
                 str(ROOT / "Sources/Shared/FeedbackReproduction.swift"),
                 str(ROOT / "Tests/FeedbackFollowUp/main.swift"), "-o", str(p_ffu)],
                check=True, capture_output=True, text=True, timeout=60,
            )

            # F-25: --verify-diagram-artifacts rejects FIFO and oversized file promptly without hanging!
            png_bytes = _make_two_color_png(80, 40)
            good_png = tmp / "good.png"
            good_png.write_bytes(png_bytes)
            good_svg = tmp / "good.svg"
            good_svg.write_text('<svg xmlns="http://www.w3.org/2000/svg"><rect width="80" height="40"/><text>Alpha</text></svg>', encoding="utf-8")
            fifo_png = tmp / "stall.fifo"
            os.mkfifo(fifo_png)
            r_fifo = subprocess.run([str(p_integ), "--verify-diagram-artifacts", str(fifo_png), str(good_png), str(good_svg), "40", "20", "Alpha"], capture_output=True, text=True, timeout=5)
            self.assertEqual(r_fifo.returncode, 1, f"F-25: FIFO input must fail immediately: {r_fifo.stderr}")
            huge_png = tmp / "huge.png"
            with open(huge_png, "wb") as f:
                f.truncate(33 * 1024 * 1024)
            r_huge = subprocess.run([str(p_integ), "--verify-diagram-artifacts", str(huge_png), str(good_png), str(good_svg), "40", "20", "Alpha"], capture_output=True, text=True, timeout=5)
            self.assertEqual(r_huge.returncode, 1, "F-25: Oversized PNG must be rejected by BoundedFileReader")

            # F-26: Raw text under <g> + empty <path d=""/> MUST fail; real <text> + geometry passes; hidden label fails!
            raw_g_svg = tmp / "raw-g.svg"
            raw_g_svg.write_text('<svg xmlns="http://www.w3.org/2000/svg"><g>Alpha</g><path d=""/></svg>', encoding="utf-8")
            r_rawg = subprocess.run([str(p_integ), "--verify-diagram-artifacts", str(good_png), str(good_png), str(raw_g_svg), "40", "20", "Alpha"], capture_output=True, text=True, timeout=5)
            self.assertNotEqual(r_rawg.returncode, 0, "F-26: Raw <g> text and empty <path d=''/> must be rejected")

            raw_g_with_rect = tmp / "raw-g-rect.svg"
            raw_g_with_rect.write_text('<svg xmlns="http://www.w3.org/2000/svg"><g>Alpha</g><rect width="80" height="40"/></svg>', encoding="utf-8")
            r_rawg2 = subprocess.run([str(p_integ), "--verify-diagram-artifacts", str(good_png), str(good_png), str(raw_g_with_rect), "40", "20", "Alpha"], capture_output=True, text=True, timeout=5)
            self.assertNotEqual(r_rawg2.returncode, 0, "F-26: Unrendered text outside <text>/<tspan>/<foreignObject> must not satisfy label")

            hidden_lbl = tmp / "hidden.svg"
            hidden_lbl.write_text('<svg xmlns="http://www.w3.org/2000/svg"><rect width="80" height="40"/><text visibility="hidden">Alpha</text></svg>', encoding="utf-8")
            r_hid = subprocess.run([str(p_integ), "--verify-diagram-artifacts", str(good_png), str(good_png), str(hidden_lbl), "40", "20", "Alpha"], capture_output=True, text=True, timeout=5)
            self.assertNotEqual(r_hid.returncode, 0, "F-26: Hidden <text> label must fail")

            r_good_svg = subprocess.run([str(p_integ), "--verify-diagram-artifacts", str(good_png), str(good_png), str(good_svg), "40", "20", "Alpha"], capture_output=True, text=True, timeout=5)
            self.assertEqual(r_good_svg.returncode, 0, r_good_svg.stderr)

            # F-27: DocumentMenuIntegration non-GUI deadline & blocked-dispatch watchdog checks!
            r_dm_self = subprocess.run([str(p_doc), "--self-test"], capture_output=True, text=True, timeout=10)
            self.assertEqual(r_dm_self.returncode, 0, r_dm_self.stderr)
            r_dm_block = subprocess.run([str(p_doc), "--test-blocked-dispatch"], env=_clean_git_env(FLUX_DOC_MENU_PROBE_TIMEOUT_SECONDS="0.25"), capture_output=True, text=True, timeout=5)
            self.assertEqual(r_dm_block.returncode, 124, f"F-27: Blocked synchronous dispatch must exit 124 via watchdog, got {r_dm_block.returncode}")

            # F-28: TestWindowPolicy & FeedbackFollowUp failures exit cleanly with rc=1 (ZERO signals/traps!) and run cleanup!
            for mode in ("assert", "missing-frame"):
                r_wf = subprocess.run([str(p_win)], env=_clean_git_env(FLUX_TEST_WINDOW_POLICY_INJECT_FAIL=mode), capture_output=True, text=True, timeout=10)
                self.assertEqual(r_wf.returncode, 1, f"F-28 TestWindowPolicy ({mode}) must exit 1, not signal: rc={r_wf.returncode}")
                self.assertIn("FAIL", r_wf.stderr)

            slow_unzip = _make_exec(tmp / "slow-unzip", "#!/bin/sh\nsleep 10\n")
            ffu_root = tmp / "ffu-cleanup-root"
            r_ffu_to = subprocess.run(
                [str(p_ffu)],
                env=_clean_git_env(
                    FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT=str(ffu_root),
                    FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_BIN=str(slow_unzip),
                    FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT="0.2",
                ),
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_ffu_to.returncode, 1, f"F-28 FeedbackFollowUp timeout must exit 1 cleanly (no signal), got {r_ffu_to.returncode}")
            self.assertFalse(ffu_root.exists(), "F-28: FeedbackFollowUp defer cleanup must remove fixture root on normal timeout failure")

    # ------------------------------------------------------------------
    # F-30 (P2): ScopedProcessGroup terminates & reaps ALL owned children/siblings on TimeoutExpired or failure
    # ------------------------------------------------------------------
    def test_f30_scoped_process_group_cleans_all_children_on_timeout_or_assertion(self) -> None:
        child_pids: list[int] = []
        with self.assertRaises(subprocess.TimeoutExpired):
            with ql_test_isolation.ScopedProcessGroup(term_grace=0.2, kill_grace=0.5) as spg:
                p1 = spg.popen(["/bin/sleep", "30"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                p2 = spg.popen(["/bin/sleep", "30"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                child_pids.extend([p1.pid, p2.pid])
                p1.wait(timeout=0.05)  # raises TimeoutExpired while BOTH p1 and p2 are still alive!

        time.sleep(0.1)
        for pid in child_pids:
            alive = True
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                alive = False
            self.assertFalse(alive, f"F-30: Child pid={pid} survived ScopedProcessGroup cleanup after TimeoutExpired")

    # ------------------------------------------------------------------
    # F-31 (P3): round34-scripts-hardening.test.py passes FLUX_DIAG_CMD_TIMEOUT=2 and strips parent timeout
    # ------------------------------------------------------------------
    def test_f31_round34_uses_flux_diag_cmd_timeout_and_strips_parent_override(self) -> None:
        r34_src = (ROOT / "scripts" / "tests" / "round34-scripts-hardening.test.py").read_text(encoding="utf-8")
        self.assertIn('"FLUX_DIAG_CMD_TIMEOUT": "2"', r34_src)
        self.assertNotIn('"FLUX_DIAG_CMD_TIMEOUT_SECONDS": "2"', r34_src)
        r34_mod = _load_py_module("r34_mod_f31", ROOT / "scripts" / "tests" / "round34-scripts-hardening.test.py")
        old_val = os.environ.get("FLUX_DIAG_CMD_TIMEOUT")
        os.environ["FLUX_DIAG_CMD_TIMEOUT"] = "600"
        try:
            cleaned = r34_mod.clean_git_env()
            self.assertNotIn("FLUX_DIAG_CMD_TIMEOUT", cleaned)
        finally:
            if old_val is None:
                os.environ.pop("FLUX_DIAG_CMD_TIMEOUT", None)
            else:
                os.environ["FLUX_DIAG_CMD_TIMEOUT"] = old_val

    # ------------------------------------------------------------------
    # F-32 (P3): docs/user/AUTO_UPDATE.md warns Pages conflicts with policy and requires matching .version checkout
    # ------------------------------------------------------------------
    def test_f32_auto_update_doc_clarifies_pages_policy_and_matching_version_checkout(self) -> None:
        doc = (ROOT / "docs" / "user" / "AUTO_UPDATE.md").read_text(encoding="utf-8")
        self.assertIn("publish-release.sh", doc)
        self.assertIn("verify-release-entitlements.sh", doc)
        self.assertIn("git worktree add", doc)
        self.assertIn("checkout_version", doc)
        self.assertIn('[ "$checkout_version" != "$release_version" ]', doc)


if __name__ == "__main__":
    unittest.main()
