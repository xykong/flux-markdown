#!/usr/bin/env python3
"""Round 40 Wave R40-4 isolated hardening regression tests (F-01..F-13)."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir

_SUITE_QL_ISO_DIR = create_suite_ql_isolation_dir(prefix="flux-r40-ql-iso-")


def _load_module(name: str, path: Path):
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


def _make_signed_app(app_path: Path, *, exe_body: str = "") -> Path:
    macos = app_path / "Contents" / "MacOS"
    plugins = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    xpc = plugins / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc"
    for p in (macos, plugins / "Contents" / "MacOS", xpc / "Contents" / "MacOS"):
        p.mkdir(parents=True, exist_ok=True)
    (app_path / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>'
        '<key>CFBundleExecutable</key><string>FluxMarkdown</string>'
        '<key>CFBundleShortVersionString</key><string>1.70.0</string>'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    (plugins / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>'
        '<key>CFBundleExecutable</key><string>MarkdownPreview</string>'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    (xpc / "Contents" / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>'
        '<key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string>'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    default_exe = (
        "#!/bin/sh\n"
        'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
        "  exit 0\n"
        "fi\n"
        "exit 1\n"
    )
    _make_exec(macos / "FluxMarkdown", exe_body or default_exe)
    _make_exec(plugins / "Contents" / "MacOS" / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_exec(xpc / "Contents" / "MacOS" / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(xpc)], check=True, capture_output=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(plugins)], check=True, capture_output=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(app_path)], check=True, capture_output=True)
    return app_path


def _role_aware_helper_script(
    state_file: Path,
    *,
    fail_once_marker: Path | None = None,
    reconcile_log: Path | None = None,
    support_roles_flag: bool = True,
    flat_only_state: bool = False,
) -> str:
    """Emit a self-contained executable simulating the real FluxMarkdown CLI schema:
    --default-md-roles -> {"format":"role-handlers","schemaVersion":1,"roles":{...}}
    --reconcile-editor-state <path> -> restores ONLY roles currently hijacked by com.xykong.Markdown,
    leaving concurrent third-party role changes untouched!"""
    return (
        f"#!{sys.executable}\n"
        "import json, os, pathlib, sys\n"
        f"sf = pathlib.Path({str(state_file)!r})\n"
        f"fail_marker = pathlib.Path({str(fail_once_marker)!r}) if {fail_once_marker is not None!r} else None\n"
        f"rec_log = pathlib.Path({str(reconcile_log)!r}) if {reconcile_log is not None!r} else None\n"
        f"support_roles = {support_roles_flag!r}\n"
        f"flat_only = {flat_only_state!r}\n"
        "args = sys.argv[1:]\n"
        "if args == ['--register-only']:\n"
        "    tok = os.environ.get('FLUX_REGISTER_ONLY_ACK_TOKEN', '')\n"
        "    if tok:\n"
        "        print(f'flux_register_only_ack={tok}')\n"
        "    sys.exit(0)\n"
        "if args == ['--default-md-roles']:\n"
        "    if not support_roles:\n"
        "        sys.exit(2)\n"
        "    cur = json.loads(sf.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({'format': 'role-handlers', 'schemaVersion': 1, 'roles': cur}, sort_keys=True))\n"
        "    sys.exit(0)\n"
        "if args == ['--default-md-state']:\n"
        "    cur = json.loads(sf.read_text(encoding='utf-8'))\n"
        "    if flat_only:\n"
        "        flat = {uti: (rm.get('all') or rm.get('editor') or rm.get('viewer') or '') for uti, rm in cur.items()}\n"
        "        print(json.dumps({k: v for k, v in flat.items() if v}, sort_keys=True))\n"
        "        sys.exit(0)\n"
        "    sys.exit(2)\n"
        "if len(args) == 2 and args[0] == '--reconcile-editor-state':\n"
        "    if rec_log is not None:\n"
        "        with rec_log.open('a', encoding='utf-8') as fh:\n"
        "            fh.write(args[1] + '\\n')\n"
        "    if fail_marker is not None and fail_marker.exists():\n"
        "        fail_marker.unlink()\n"
        "        sys.exit(1)\n"
        "    base = json.loads(pathlib.Path(args[1]).read_text(encoding='utf-8'))\n"
        "    if base.get('format') == 'role-handlers' and base.get('schemaVersion') == 1:\n"
        "        baseline_roles = base['roles']\n"
        "    elif 'preEditorRoles' in base:\n"
        "        baseline_roles = base['preEditorRoles']\n"
        "    else:\n"
        "        sys.exit(2)\n"
        "    cur = json.loads(sf.read_text(encoding='utf-8'))\n"
        "    for uti, role_map in baseline_roles.items():\n"
        "        live = cur.setdefault(uti, {})\n"
        "        for role, prior in role_map.items():\n"
        "            if isinstance(live.get(role), str) and live[role].lower() == 'com.xykong.markdown':\n"
        "                live[role] = prior\n"
        "    sf.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
        "    sys.exit(0)\n"
        "sys.exit(2)\n"
    )


def _clean_git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """Strip all inherited GIT_* and FLUX_QL_* vars and isolate config/transport for disposable fixture repos (R41 F-01)."""
    base = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env = apply_ql_test_isolation(base, _SUITE_QL_ISO_DIR, overrides=extra)
    env.update({
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_ALLOW_PROTOCOL": "file",
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "PYTHONDONTWRITEBYTECODE": "1",
    })
    if extra:
        env.update(extra)
    return env


def _git(cwd: Path, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    clean_env = _clean_git_env(env)
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=clean_env,
        capture_output=True,
        text=True,
        check=True,
    )


class Round40ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P1): Restart recovery preserves and restores saved Markdown
    # handler after a killed fresh install (with failing first restore,
    # second restart using preserved rollback helper, concurrent switch
    # to Editor B, AND failed ordinary rollback!).
    # ------------------------------------------------------------------
    def test_f01_dev_installer_restart_recovery_preserves_and_restores_saved_handler(self):
        r36 = _load_module("r36_r40_f01", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        # Subcase 1: Fresh install killed right after lsregister takeover (ZERO QL write markers!),
        # Restart #1 fails first reconcile -> preserves txn + rollback_slot + snapshot,
        # Restart #2 succeeds WITHOUT FLUX_EDITOR_RECONCILE_BIN (via verified rollback_slot helper!) -> restores EditorA!
        with tempfile.TemporaryDirectory(prefix="flux-r40-f01-kill-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"net.daringfireball.markdown": {"all": "com.example.EditorA", "editor": "com.example.EditorA", "viewer": "com.example.ViewerA"}}),
                encoding="utf-8",
            )
            fail_once = tmp / "fail-first-reconcile"
            fail_once.write_text("1", encoding="utf-8")
            rec_log = tmp / "reconcile.log"

            # Put the role-aware CLI INSIDE the staged FluxMarkdown.app itself (no FLUX_EDITOR_RECONCILE_BIN!).
            src_app = _make_signed_app(
                tmp / "src" / "FluxMarkdown.app",
                exe_body=_role_aware_helper_script(roles_file, fail_once_marker=fail_once, reconcile_log=rec_log),
            )
            # lsregister hijacks all 3 roles to FluxMarkdown!
            ls_hijack = _make_exec(
                tmp / "ls-hijack",
                f"#!{sys.executable}\n"
                "import json, pathlib\n"
                f"p = pathlib.Path({str(roles_file)!r})\n"
                "d = json.loads(p.read_text(encoding='utf-8'))\n"
                "d['net.daringfireball.markdown'] = {'all': 'com.xykong.Markdown', 'editor': 'com.xykong.Markdown', 'viewer': 'com.xykong.Markdown'}\n"
                "p.write_text(json.dumps(d), encoding='utf-8')\n",
            )
            env_kill = dict(env, FLUX_LSREGISTER_BIN=str(ls_hijack), FLUX_TEST_KILL_AFTER_LSREGISTER="1")
            r_kill = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT), env=env_kill, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_kill.returncode, 0, "Run 1 must terminate via SIGKILL right after lsregister")

            # Verify journal persisted role-aware snapshot identity & editor_restore_pending=True!
            txn_path = app_dir / ".flux-install.txn.json"
            self.assertTrue(txn_path.is_file(), "F-01: Install transaction journal must exist after kill")
            txn1 = json.loads(txn_path.read_text(encoding="utf-8"))
            self.assertTrue(txn1.get("editor_restore_pending"), f"F-01: editor_restore_pending must be journaled: {txn1}")
            self.assertEqual(txn1.get("editor_baseline_mode"), "native-roles")
            snap_file = Path(txn1["editor_baseline_file"])
            self.assertTrue(snap_file.is_file(), "F-01: Saved editor baseline snapshot must exist in stage dir")
            self.assertEqual(
                hashlib.sha256(snap_file.read_bytes()).hexdigest(),
                txn1.get("editor_baseline_sha256"),
            )

            # Restart #1: --reconcile-editor-state fails ONCE -> MUST NOT delete snapshot, rollback_slot, or txn!
            ls_noop = _make_exec(tmp / "ls-noop", "#!/bin/sh\nexit 0\n")
            env_restart = dict(env, FLUX_LSREGISTER_BIN=str(ls_noop))
            r_r1 = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT), env=env_restart, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_r1.returncode, 0, f"F-01 Restart #1 must fail when first reconcile fails:\n{r_r1.stdout}\n{r_r1.stderr}")
            self.assertTrue(txn_path.is_file(), "F-01: Journal must remain intact after failed first restore")
            txn2 = json.loads(txn_path.read_text(encoding="utf-8"))
            self.assertEqual(txn2.get("phase"), "rollback")
            self.assertTrue(txn2.get("editor_restore_pending"), f"F-01: editor_restore_pending must stay true: {txn2}")
            self.assertTrue(snap_file.is_file(), "F-01: editor-state-before.json must survive failed first restore")
            rb_slot = Path(txn2["rollback_slot"])
            self.assertTrue(rb_slot.is_dir(), "F-01: Verified rollback_slot bundle must survive failed first restore")
            self.assertFalse((app_dir / "FluxMarkdown.app").exists(), "F-01: Unconfirmed fresh-install target must stay removed")

            # Restart #2: reconcile succeeds via preserved rollback_slot helper -> EditorA + ViewerA restored, install completes!
            r_r2 = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT), env=env_restart, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_r2.returncode, 0, f"F-01 Restart #2 failed:\n{r_r2.stdout}\n{r_r2.stderr}")
            final_roles = json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]
            self.assertEqual(final_roles["all"], "com.example.EditorA")
            self.assertEqual(final_roles["editor"], "com.example.EditorA")
            self.assertEqual(final_roles["viewer"], "com.example.ViewerA")
            self.assertFalse(txn_path.exists(), "F-01: Journal must retire once recovery and install succeed")
            self.assertFalse(rb_slot.exists(), "F-01: Rollback slot must be cleaned after editor restoration succeeds")
            self.assertFalse(snap_file.exists(), "F-01: Old snapshot must be retired only after verified recovery")

        # Subcase 2: Concurrent user switch to EditorB after killed takeover MUST survive restart recovery!
        with tempfile.TemporaryDirectory(prefix="flux-r40-f01-editorB-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"net.daringfireball.markdown": {"all": "com.example.EditorA", "editor": "com.example.EditorA", "viewer": "com.example.ViewerA"}}),
                encoding="utf-8",
            )
            src_app = _make_signed_app(
                tmp / "src" / "FluxMarkdown.app",
                exe_body=_role_aware_helper_script(roles_file),
            )
            ls_hijack = _make_exec(
                tmp / "ls-hijack",
                f"#!{sys.executable}\n"
                "import json, pathlib\n"
                f"p = pathlib.Path({str(roles_file)!r})\n"
                "d = json.loads(p.read_text(encoding='utf-8'))\n"
                "d['net.daringfireball.markdown'] = {'all': 'com.xykong.Markdown', 'editor': 'com.xykong.Markdown', 'viewer': 'com.xykong.Markdown'}\n"
                "p.write_text(json.dumps(d), encoding='utf-8')\n",
            )
            r_kill = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_hijack), FLUX_TEST_KILL_AFTER_LSREGISTER="1"),
                capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_kill.returncode, 0)

            # User switches to EditorB BEFORE restart!
            roles_file.write_text(
                json.dumps({"net.daringfireball.markdown": {"all": "com.example.EditorB", "editor": "com.example.EditorB", "viewer": "com.example.ViewerB"}}),
                encoding="utf-8",
            )
            ls_noop = _make_exec(tmp / "ls-noop", "#!/bin/sh\nexit 0\n")
            r_rec = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_noop)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_rec.returncode, 0, f"F-01 EditorB restart failed:\n{r_rec.stdout}\n{r_rec.stderr}")
            final_b = json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]
            self.assertEqual(final_b["all"], "com.example.EditorB")
            self.assertEqual(final_b["editor"], "com.example.EditorB")
            self.assertEqual(final_b["viewer"], "com.example.ViewerB")

        # Subcase 3: Ordinary failed rollback where editor restore fails in cleanup() MUST NOT mark rollback terminal!
        with tempfile.TemporaryDirectory(prefix="flux-r40-f01-rb-fail-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            roles_file = tmp / "roles.json"
            roles_file.write_text(
                json.dumps({"net.daringfireball.markdown": {"all": "com.example.EditorA", "editor": "com.example.EditorA", "viewer": "com.example.ViewerA"}}),
                encoding="utf-8",
            )
            fail_once = tmp / "fail-cleanup-reconcile"
            fail_once.write_text("1", encoding="utf-8")
            src_app = _make_signed_app(
                tmp / "src" / "FluxMarkdown.app",
                exe_body=_role_aware_helper_script(roles_file, fail_once_marker=fail_once),
            )
            ls_hijack = _make_exec(
                tmp / "ls-hijack",
                f"#!{sys.executable}\n"
                "import json, pathlib\n"
                f"p = pathlib.Path({str(roles_file)!r})\n"
                "d = json.loads(p.read_text(encoding='utf-8'))\n"
                "d['net.daringfireball.markdown'] = {'all': 'com.xykong.Markdown', 'editor': 'com.xykong.Markdown', 'viewer': 'com.xykong.Markdown'}\n"
                "p.write_text(json.dumps(d), encoding='utf-8')\n",
            )
            pk_fail = _make_exec(tmp / "pk-fail", '#!/bin/sh\nif [ "$1" = "-e" ]; then exit 1; fi\nexit 0\n')
            r_rb = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_hijack), FLUX_PLUGINKIT_BIN=str(pk_fail)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_rb.returncode, 0)
            txn_path = app_dir / ".flux-install.txn.json"
            self.assertTrue(txn_path.is_file(), "F-01: Failed editor rollback inside cleanup() must retain txn journal")
            rb_txn = json.loads(txn_path.read_text(encoding="utf-8"))
            self.assertTrue(rb_txn.get("editor_restore_pending"), f"F-01: Rollback txn must keep editor_restore_pending=True: {rb_txn}")
            self.assertTrue(Path(rb_txn["editor_baseline_file"]).is_file())
            self.assertTrue(Path(rb_txn["rollback_slot"]).is_dir())

            # Next run recovers EditorA + ViewerA cleanly!
            ls_noop = _make_exec(tmp / "ls-noop", "#!/bin/sh\nexit 0\n")
            r_rec2 = subprocess.run(
                ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                cwd=str(ROOT),
                env=dict(env, FLUX_LSREGISTER_BIN=str(ls_noop)),
                capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_rec2.returncode, 0, f"F-01 post-cleanup retry failed:\n{r_rec2.stdout}\n{r_rec2.stderr}")
            final_c = json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]
            self.assertEqual(final_c["all"], "com.example.EditorA")
            self.assertEqual(final_c["editor"], "com.example.EditorA")
            self.assertEqual(final_c["viewer"], "com.example.ViewerA")

    # ------------------------------------------------------------------
    # F-02 (P1): Role-aware capture preserves split viewer/editor independently,
    # respects concurrent third-party role switches, and treats flat-only
    # incomplete capture as unverified without flattening roles!
    # ------------------------------------------------------------------
    def test_f02_dev_installer_role_aware_capture_preserves_split_viewer_and_editor(self):
        r36 = _load_module("r36_r40_f02", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        def run_split_case(scenario: str):
            with tempfile.TemporaryDirectory(prefix=f"flux-r40-f02-{scenario}-") as d:
                tmp = Path(d)
                env, _, _ = r36._install_stub_env(tmp)
                roles_file = tmp / "roles.json"
                roles_file.write_text(
                    json.dumps({
                        "net.daringfireball.markdown": {
                            "all": "com.example.Writer",
                            "editor": "com.example.Writer",
                            "viewer": "com.example.Viewer",
                        }
                    }),
                    encoding="utf-8",
                )
                rec_log = tmp / "reconcile.log"
                if scenario == "flat-incomplete":
                    exe_body = _role_aware_helper_script(
                        roles_file, reconcile_log=rec_log, support_roles_flag=False, flat_only_state=True
                    )
                else:
                    exe_body = _role_aware_helper_script(
                        roles_file, reconcile_log=rec_log, support_roles_flag=True, flat_only_state=False
                    )
                src_app = _make_signed_app(tmp / "src" / "FluxMarkdown.app", exe_body=exe_body)

                if scenario in ("viewer-takeover", "viewer-rollback", "flat-incomplete"):
                    # lsregister takes ONLY the viewer role (leaving all & editor as Writer)!
                    ls_body = (
                        f"#!{sys.executable}\n"
                        "import json, pathlib\n"
                        f"p = pathlib.Path({str(roles_file)!r})\n"
                        "d = json.loads(p.read_text(encoding='utf-8'))\n"
                        "d['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                        "p.write_text(json.dumps(d), encoding='utf-8')\n"
                    )
                elif scenario == "concurrent-third-party":
                    # lsregister takes editor, while user concurrently switches viewer to PreviewC!
                    ls_body = (
                        f"#!{sys.executable}\n"
                        "import json, pathlib\n"
                        f"p = pathlib.Path({str(roles_file)!r})\n"
                        "d = json.loads(p.read_text(encoding='utf-8'))\n"
                        "d['net.daringfireball.markdown']['editor'] = 'com.xykong.Markdown'\n"
                        "d['net.daringfireball.markdown']['viewer'] = 'com.example.PreviewC'\n"
                        "p.write_text(json.dumps(d), encoding='utf-8')\n"
                    )
                else:
                    raise ValueError(scenario)

                run_env = dict(env, FLUX_LSREGISTER_BIN=str(_make_exec(tmp / "ls", ls_body)))
                if scenario == "viewer-rollback":
                    run_env["FLUX_PLUGINKIT_BIN"] = str(_make_exec(
                        tmp / "pk-fail", '#!/bin/sh\nif [ "$1" = "-e" ]; then exit 1; fi\nexit 0\n'
                    ))

                res = subprocess.run(
                    ["bash", str(ROOT / "scripts/install.sh"), "Release", "true", "release", str(src_app)],
                    cwd=str(ROOT), env=run_env, capture_output=True, text=True, timeout=45,
                )
                final_roles = json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]
                rec_calls = rec_log.read_text(encoding="utf-8").splitlines() if rec_log.exists() else []
                return res.returncode, res.stdout, res.stderr, final_roles, rec_calls

        # 1. Viewer-only takeover during normal install -> restores Viewer independently (NEVER Writer!)
        rc1, out1, err1, roles1, calls1 = run_split_case("viewer-takeover")
        self.assertEqual(rc1, 0, f"F-02 viewer-takeover failed:\n{out1}\n{err1}")
        self.assertEqual(roles1["all"], "com.example.Writer")
        self.assertEqual(roles1["editor"], "com.example.Writer")
        self.assertEqual(roles1["viewer"], "com.example.Viewer", "F-02: Split Viewer role must NOT be flattened to Writer")
        self.assertTrue(len(calls1) >= 1)
        self.assertIn("Preserving existing default Markdown editor associations (verified", out1)

        # 2. Concurrent third-party viewer switch survives while hijacked editor restores to Writer!
        rc2, out2, err2, roles2, _ = run_split_case("concurrent-third-party")
        self.assertEqual(rc2, 0, f"F-02 concurrent-third-party failed:\n{out2}\n{err2}")
        self.assertEqual(roles2["all"], "com.example.Writer")
        self.assertEqual(roles2["editor"], "com.example.Writer")
        self.assertEqual(roles2["viewer"], "com.example.PreviewC", "F-02: Concurrent third-party viewer selection must survive")

        # 3. Viewer-only takeover during rollback -> restores Viewer independently!
        rc3, _, _, roles3, _ = run_split_case("viewer-rollback")
        self.assertNotEqual(rc3, 0)
        self.assertEqual(roles3["all"], "com.example.Writer")
        self.assertEqual(roles3["editor"], "com.example.Writer")
        self.assertEqual(roles3["viewer"], "com.example.Viewer")

        # 4. Incomplete flat-only CLI capture -> fails closed BEFORE registration (R42 F-08), ZERO flattening reconcile calls, split Viewer intact!
        rc4, out4, err4, roles4, calls4 = run_split_case("flat-incomplete")
        self.assertNotEqual(rc4, 0, f"F-02/R42 F-08: flat-incomplete must fail closed before registration:\n{out4}\n{err4}")
        self.assertEqual(calls4, [], "F-02: Flat-only capture must NOT invoke flat reconciliation that overwrites Viewer")
        self.assertEqual(roles4["viewer"], "com.example.Viewer", "F-02/R42 F-08: Must NEVER run lsregister or overwrite Viewer")
        self.assertIn("flat non-role-aware", out4 + "\n" + err4)
        self.assertNotIn("Existing default Markdown editor associations preserved (verified)", out4)

    # ------------------------------------------------------------------
    # F-03 (P2): verify-release-correction.py rejects empty & whitespace-only
    # release bodies in BOTH prepare-release-patch and verify-release-readback
    # while still accepting ordinary inline credit corrections!
    # ------------------------------------------------------------------
    def test_f03_verify_release_correction_rejects_empty_and_whitespace_notes(self):
        script = ROOT / "scripts" / "verify-release-correction.py"
        base_release = {
            "id": 123456,
            "tag_name": "v1.66.973",
            "name": "v1.66.973",
            "draft": False,
            "prerelease": False,
            "target_commitish": "master",
            "body": "![Banner](https://example.com/art.webp)\n\n### Fixed\n- Original fix.\n",
            "assets": [{"id": 1, "name": "FluxMarkdown.dmg", "size": 100, "digest": "sha256:" + "a" * 64}],
        }

        for label, bad_notes in (("empty", ""), ("whitespace-only", "   \n\t \n  ")):
            with tempfile.TemporaryDirectory(prefix=f"flux-r40-f03-{label}-") as d:
                tmp = Path(d)
                (tmp / "release-before.json").write_text(json.dumps(base_release), encoding="utf-8")
                (tmp / "release-current.json").write_text(json.dumps(base_release), encoding="utf-8")
                (tmp / "notes-after.md").write_text(bad_notes, encoding="utf-8")

                r_prep = subprocess.run(
                    [sys.executable, str(script), "prepare-release-patch", "--dir", str(tmp)],
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r_prep.returncode, 0, f"F-03 ({label}): prepare-release-patch must reject blank body")
                self.assertFalse((tmp / "payload.json").exists(), f"F-03 ({label}): payload.json must NOT be written")

                # Even if release-after.json also returns empty/whitespace body, readback MUST reject it!
                bad_after = dict(base_release, body=bad_notes)
                (tmp / "release-after.json").write_text(json.dumps(bad_after), encoding="utf-8")
                r_rb = subprocess.run(
                    [sys.executable, str(script), "verify-release-readback", "--dir", str(tmp)],
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r_rb.returncode, 0, f"F-03 ({label}): verify-release-readback must reject blank body")

        # Positive control: ordinary inline credit correction passes both steps!
        with tempfile.TemporaryDirectory(prefix="flux-r40-f03-ok-") as d:
            tmp = Path(d)
            good_notes = "![Banner](https://example.com/art.webp)\n\n### Fixed\n- Original fix. Thanks to [@alice](https://github.com/alice) for reporting [#42](https://github.com/xykong/flux-markdown/issues/42).\n"
            (tmp / "release-before.json").write_text(json.dumps(base_release), encoding="utf-8")
            (tmp / "release-current.json").write_text(json.dumps(base_release), encoding="utf-8")
            (tmp / "notes-after.md").write_text(good_notes, encoding="utf-8")
            r_prep_ok = subprocess.run(
                [sys.executable, str(script), "prepare-release-patch", "--dir", str(tmp)],
                capture_output=True, text=True,
            )
            self.assertEqual(r_prep_ok.returncode, 0, r_prep_ok.stderr)
            self.assertEqual(json.loads((tmp / "payload.json").read_text(encoding="utf-8")), {"body": good_notes})

            (tmp / "release-after.json").write_text(json.dumps(dict(base_release, body=good_notes)), encoding="utf-8")
            r_rb_ok = subprocess.run(
                [sys.executable, str(script), "verify-release-readback", "--dir", str(tmp)],
                capture_output=True, text=True,
            )
            self.assertEqual(r_rb_ok.returncode, 0, r_rb_ok.stderr)

    # ------------------------------------------------------------------
    # F-04 (P2): build-review-packet.py requires a valid 64-hex executable
    # digest for reviewerSignOff while retaining visualPageApproved separately,
    # and expires prior build approval when ONLY executableSha256 changes!
    # ------------------------------------------------------------------
    def test_f04_build_review_packet_requires_executable_digest_and_expires_on_change(self):
        with tempfile.TemporaryDirectory(prefix="flux-r40-f04-") as d:
            root = Path(d)
            (root / "docs/research/issue64").mkdir(parents=True)
            shutil.copy2(ROOT / "docs/research/issue64/math-cases.json", root / "docs/research/issue64/math-cases.json")
            out = root / "output/pdf/issue64-review"
            out.mkdir(parents=True)
            (root / "output/pdf/issue64-independent-reference.pdf").write_bytes(b"%PDF-1.4\nREF")
            cand_bytes = b"%PDF-1.4\nCAND_IDENTICAL"
            cand_sha = hashlib.sha256(cand_bytes).hexdigest()
            (out / "candidate.pdf").write_bytes(cand_bytes)
            (out / "numbering-contracts.pdf").write_bytes(b"%PDF-1.4\nNUM")

            fake_fitz = root / "fake_fitz"
            fake_fitz.mkdir()
            (fake_fitz / "fitz.py").write_text(
                "class Matrix:\n    def __init__(self, a, b): pass\n"
                "class Rect:\n    def __init__(self, box): pass\n"
                "class _Pix:\n    def __init__(self, p): self._p = p\n    def tobytes(self, f): return b'PNG:' + self._p\n"
                "class _Page:\n    def __init__(self, p): self._p = p\n    def get_pixmap(self, matrix=None, clip=None, alpha=False): return _Pix(self._p)\n"
                "class _Doc:\n    def __init__(self, p): self._p = p\n    def __getitem__(self, i): return _Page(self._p)\n"
                "def open(stream=b'', filetype='pdf'): return _Doc(stream)\n",
                encoding="utf-8",
            )
            driver = (
                "import importlib.util, pathlib; "
                f"s = importlib.util.spec_from_file_location('brp', {str(ROOT / 'scripts/issue64/build-review-packet.py')!r}); "
                "m = importlib.util.module_from_spec(s); s.loader.exec_module(m); "
                f"m.build_review_packet(pathlib.Path({str(root)!r}))"
            )
            py_env = dict(os.environ, PYTHONPATH=str(fake_fitz), PYTHONDONTWRITEBYTECODE="1")

            def write_evidence(*, exe_sha: str | None = None, source_commit: str | None = None):
                ev = {
                    "candidatePDFSha256": cand_sha,
                    "structure": {
                        "pdfSha256": cand_sha,
                        "pages": 2,
                        "internalLinks": [{"sourcePage": 2, "destinationPage": 2, "destinationVerified": True}],
                    },
                    "invalidExport": {
                        "exitCode": 1,
                        "outputCreated": False,
                        "reason": "mathematics-blocker-prepare-export",
                        "stage": "prepare-export",
                    },
                }
                if exe_sha is not None:
                    ev["executableSha256"] = exe_sha
                if source_commit is not None:
                    ev["sourceCommit"] = source_commit
                (out / "app-export-evidence.json").write_text(json.dumps(ev), encoding="utf-8")

            # 1. Legacy sourceCommit-only evidence (NO executableSha256)
            write_evidence(source_commit="1" * 40)
            subprocess.run([sys.executable, "-c", driver], env=py_env, check=True, capture_output=True)
            m_legacy_0 = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            self.assertIsNone(m_legacy_0["expectedBuildBindingSha256"])
            page_legacy_sha = m_legacy_0["expectedReviewedPageSha256"]

            # Supply complete M01-M13 approval (even with reviewedBuildBindingSha256: null!)
            (out / "human-review.json").write_text(json.dumps({
                "approved": True,
                "decision": "approved",
                "scope": "M01-M13",
                "reviewer": "qa",
                "reviewedAt": "2026-12-27T00:00:00Z",
                "reviewedPageSha256": page_legacy_sha,
                "reviewedBuildBindingSha256": None,
            }), encoding="utf-8")
            subprocess.run([sys.executable, "-c", driver], env=py_env, check=True, capture_output=True)
            m_legacy_1 = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            self.assertTrue(m_legacy_1["visualPageApproved"], "F-04: Visual approval must be preserved for historical packet")
            self.assertFalse(m_legacy_1["reviewerSignOff"], "F-04: Missing executable digest must NEVER grant build sign-off")
            self.assertEqual(m_legacy_1["reviewStatus"], "missing-executable-digest")

            # 2. Supply valid 64-hex executableSha256 #1 -> sign-off succeeds with matching build binding!
            (out / "human-review.json").unlink()
            write_evidence(exe_sha="a" * 64)
            subprocess.run([sys.executable, "-c", driver], env=py_env, check=True, capture_output=True)
            m_exe1_0 = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            binding1 = m_exe1_0["expectedBuildBindingSha256"]
            self.assertIsInstance(binding1, str)
            self.assertEqual(len(binding1), 64)
            (out / "human-review.json").write_text(json.dumps({
                "approved": True,
                "decision": "approved",
                "scope": "M01-M13",
                "reviewer": "qa",
                "reviewedAt": "2026-12-27T00:00:00Z",
                "reviewedPageSha256": m_exe1_0["expectedReviewedPageSha256"],
                "reviewedBuildBindingSha256": binding1,
            }), encoding="utf-8")
            subprocess.run([sys.executable, "-c", driver], env=py_env, check=True, capture_output=True)
            m_exe1_ok = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            self.assertTrue(m_exe1_ok["reviewerSignOff"])
            self.assertEqual(m_exe1_ok["reviewStatus"], "approved")

            # 3. Change ONLY executableSha256 (a*64 -> b*64, identical PDF) -> previous build approval MUST expire!
            write_evidence(exe_sha="b" * 64)
            subprocess.run([sys.executable, "-c", driver], env=py_env, check=True, capture_output=True)
            m_exe2 = json.loads((out / "manifest.json").read_text(encoding="utf-8"))
            self.assertFalse(m_exe2["reviewerSignOff"], "F-04: Changing executableSha256 must expire prior build sign-off")
            self.assertIn(m_exe2["reviewStatus"], ("stale", "stale-build-binding"))
            self.assertNotEqual(m_exe2["expectedBuildBindingSha256"], binding1)

    # ------------------------------------------------------------------
    # F-09 (P2): benchmark/js-bench/bench.mjs bounds stalled renders on
    # the Node side, closes the affected page, names fixture+iteration,
    # and still resolves normal renders cleanly!
    # ------------------------------------------------------------------
    def test_f09_js_bench_bounds_stalled_render_and_closes_page(self):
        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").resolve().as_uri()
        probe = f"""
import assert from 'node:assert/strict';
import {{ measureOnPage }} from {json.dumps(bench_url)};

let stalledClosed = false;
const stalledPage = {{
  async evaluate(fn) {{
    if (typeof fn === 'function' && fn.toString().includes('__benchmarkInstrumented')) return true;
    return await new Promise(() => {{}});
  }},
  async close() {{
    stalledClosed = true;
  }},
}};

const t0 = Date.now();
let caught = null;
try {{
  await measureOnPage(stalledPage, '# hello', '05-mermaid.md', {{ iterationLabel: 'warm-2', timeoutMs: 120 }});
}} catch (err) {{
  caught = err;
}}
const elapsed = Date.now() - t0;
assert.ok(caught instanceof Error, 'Stalled render must reject');
assert.match(caught.message, /05-mermaid\\.md/, 'Error must name fixture');
assert.match(caught.message, /warm-2/, 'Error must name iteration');
assert.equal(stalledClosed, true, 'Stalled page must be closed on timeout');
assert.ok(elapsed < 3000, `Expected bounded timeout, took ${{elapsed}}ms`);

let okClosed = false;
const okPage = {{
  async evaluate(fn) {{
    if (typeof fn === 'function' && fn.toString().includes('__benchmarkInstrumented')) return true;
    return {{
      t_js_total_ms: 4.2,
      t_md_render_ms: 2.1,
      t_dom_ms: 0.8,
      t_mermaid_ms: 0,
      mermaid_count: 0,
      mermaid_phase_observed: false,
      html_length: 42,
      render_status: 'completed',
      render_generation: 2,
      prev_generation: 1,
      generation_advanced: true,
      had_error_log: false,
      error_ui_visible: false,
      completed_signal: true,
      has_expected_content: true,
    }};
  }},
  async close() {{
    okClosed = true;
  }},
}};
const okRes = await measureOnPage(okPage, '# ok', '01-small.md', {{ iterationLabel: 'cold-0', timeoutMs: 2000 }});
assert.equal(okRes.t_js_total_ms, 4.2);
assert.equal(okClosed, false, 'Healthy page should not be closed inside measureOnPage');
console.log('F09_OK');
"""
        res = subprocess.run(["node", "--input-type=module", "-e", probe], capture_output=True, text=True, timeout=15)
        self.assertEqual(res.returncode, 0, f"F-09 bench timeout check failed:\n{res.stdout}\n{res.stderr}")
        self.assertIn("F09_OK", res.stdout)

    # ------------------------------------------------------------------
    # F-10 (P2) & R41 F-12: Rendered Markdown + Sparkle HTML preserve Quick Look's
    # 32 images / 8 MiB combined budget using a fixed fixture (never breaking after
    # a release bump!) while checking the live CHANGELOG across [Unreleased] or released sections.
    # ------------------------------------------------------------------
    def test_f10_changelog_and_rendered_notes_state_quicklook_8mib_combined_budget(self):
        changelog = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
        self.assertIn("32 images, 8 MiB each and 8 MiB combined", changelog)
        self.assertNotIn("32 images / 64 MiB", changelog)

        fixed_changelog = (
            "# Changelog\n\n"
            "## [Unreleased]\n\n"
            "### Fixed\n"
            "- **Quick Look local images**: Enforce the 32 images, 8 MiB each and 8 MiB combined budget consistently.\n\n"
            "## [1.45.0] - 2026-10-01\n\n"
            "### Fixed\n"
            "- Prior release entry.\n"
        )
        render_js = str((ROOT / "scripts" / "render-release-notes.cjs").resolve())
        probe = f"""
const assert = require('node:assert/strict');
const {{ extractUnreleasedAndBump, renderReleaseNotes, verifyReleaseNotesParity }} = require({json.dumps(render_js)});
const raw = {json.dumps(fixed_changelog)};
const {{ notesMarkdown, updatedChangelog }} = extractUnreleasedAndBump(raw, '9.99.9999', '2026-12-27');
verifyReleaseNotesParity(notesMarkdown, updatedChangelog, '9.99.9999');
const html = renderReleaseNotes(updatedChangelog, '9.99.9999');
assert.ok(notesMarkdown.includes('32 images, 8 MiB each and 8 MiB combined'), 'Markdown notes missing 8 MiB combined text');
assert.ok(!notesMarkdown.includes('32 images / 64 MiB'), 'Markdown notes still advertise 64 MiB');
assert.ok(html.includes('32 images, 8 MiB each and 8 MiB combined'), 'Sparkle HTML missing 8 MiB combined text');
assert.ok(!html.includes('32 images / 64 MiB'), 'Sparkle HTML still advertises 64 MiB');
// Also verify next-cycle bump after a release transition succeeds with an unrelated new entry!
const nextCycle = updatedChangelog.replace('## [Unreleased]\\n', '## [Unreleased]\\n\\n### Fixed\\n- Next cycle item.\\n');
const {{ notesMarkdown: nextNotes, updatedChangelog: nextLog }} = extractUnreleasedAndBump(nextCycle, '9.100.10000', '2026-12-28');
verifyReleaseNotesParity(nextNotes, nextLog, '9.100.10000');
assert.ok(nextLog.includes('32 images, 8 MiB each and 8 MiB combined'), 'Released entry must survive next-cycle bump');
console.log('F10_OK');
"""
        res = subprocess.run(["node", "-e", probe], capture_output=True, text=True, timeout=15)
        self.assertEqual(res.returncode, 0, f"F-10 notes parity check failed:\n{res.stdout}\n{res.stderr}")
        self.assertIn("F10_OK", res.stdout)

    # ------------------------------------------------------------------
    # F-11 (P2): scripts/generate_large_md.sh rejects extra positional
    # operands (explicit & wildcard expansion, with or without --force)
    # with exit code 2 BEFORE touching any filesystem path!
    # ------------------------------------------------------------------
    def test_f11_generate_large_md_rejects_second_positional_operand(self):
        script = ROOT / "scripts" / "generate_large_md.sh"
        with tempfile.TemporaryDirectory(prefix="flux-r40-f11-") as d:
            tmp = Path(d)
            planned = tmp / "planned.md"
            existing = tmp / "existing.md"
            existing.write_text("DO_NOT_OVERWRITE\n", encoding="utf-8")

            # 1. Explicit two operands with --force -> exit 2, neither file created/modified!
            r1 = subprocess.run(
                ["bash", str(script), "--force", str(planned), str(existing)],
                cwd=str(tmp), capture_output=True, text=True,
            )
            self.assertEqual(r1.returncode, 2, f"Expected exit 2, got {r1.returncode}: {r1.stderr}")
            self.assertFalse(planned.exists())
            self.assertEqual(existing.read_text(encoding="utf-8"), "DO_NOT_OVERWRITE\n")

            # 2. Explicit two operands without --force -> exit 2!
            r2 = subprocess.run(
                ["bash", str(script), str(planned), str(existing)],
                cwd=str(tmp), capture_output=True, text=True,
            )
            self.assertEqual(r2.returncode, 2, f"Expected exit 2, got {r2.returncode}: {r2.stderr}")
            self.assertFalse(planned.exists())
            self.assertEqual(existing.read_text(encoding="utf-8"), "DO_NOT_OVERWRITE\n")

            # 3. Shell wildcard expansion matching two files with --force -> exit 2, BOTH files preserved!
            other = tmp / "alpha.md"
            other.write_text("KEEP_ALPHA\n", encoding="utf-8")
            r3 = subprocess.run(
                ["bash", "-c", f'"{script}" --force *.md'],
                cwd=str(tmp), capture_output=True, text=True,
            )
            self.assertEqual(r3.returncode, 2, f"Expected exit 2 on wildcard expansion, got {r3.returncode}: {r3.stderr}")
            self.assertEqual(other.read_text(encoding="utf-8"), "KEEP_ALPHA\n")
            self.assertEqual(existing.read_text(encoding="utf-8"), "DO_NOT_OVERWRITE\n")

            # 4. Positive control: single operand succeeds and exceeds 2 MiB!
            out_ok = tmp / "ok-large.md"
            r4 = subprocess.run(
                ["bash", str(script), str(out_ok)],
                cwd=str(tmp),
                env=dict(os.environ, FLUX_LARGE_MD_LINES="25000"),
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r4.returncode, 0, f"Single operand failed: {r4.stderr}")
            self.assertGreater(out_ok.stat().st_size, 2 * 1024 * 1024)

    # ------------------------------------------------------------------
    # F-12 (P3), R41 F-01 & R41 F-13: Homebrew finalizer and handoff retirement
    # run in a disposable checkout with isolated GIT_* env + real HOMEBREW_TAP_DIR,
    # reject duplicate JSON keys in BOTH orders with an explicit diagnostic, AND
    # succeed on a valid receipt positive control without touching the caller's repo/tap!
    # ------------------------------------------------------------------
    def test_f12_homebrew_finalizer_and_retirement_reject_duplicate_receipt_keys(self):
        ver = "1.70.999"
        dmg_sha = "1" * 64
        stale_mf = "f" * 64

        with tempfile.TemporaryDirectory(prefix="flux-r40-f12-") as d:
            tmp = Path(d)
            # Build disposable FluxMarkdown checkout so publish-release.sh reads build/artifacts
            # strictly inside `tmp` and never touches the caller checkout or sibling tap!
            checkout = tmp / "checkout"
            (checkout / "scripts").mkdir(parents=True)
            art = checkout / "build" / "artifacts"
            art.mkdir(parents=True)
            for script_name in ("publish-release.sh", "release-repo-guard.sh"):
                shutil.copy2(ROOT / "scripts" / script_name, checkout / "scripts" / script_name)
            _git(checkout, "init", "-b", "master")
            (checkout / "README.md").write_text("# Disposable checkout\n", encoding="utf-8")
            _git(checkout, "add", "README.md")
            _git(checkout, "commit", "-m", "init disposable checkout")

            # Build isolated bare canonical remote + local tap clone with valid casks for v1.70.999.
            bare = tmp / "remote.git"
            _git(tmp, "init", "--bare", "-b", "master", str(bare))
            tap = tmp / "homebrew-tap"
            _git(tmp, "clone", str(bare), str(tap))
            # R41 F-01: Verify tap worktree and git-dir before writing or staging!
            self.assertEqual(os.path.realpath(_git(tap, "rev-parse", "--show-toplevel").stdout.strip()), os.path.realpath(tap))
            self.assertEqual(os.path.realpath(_git(tap, "rev-parse", "--absolute-git-dir").stdout.strip()), os.path.realpath(tap / ".git"))
            (tap / "Casks").mkdir()
            (tap / "Drafts").mkdir()
            tap_rb = f'cask "flux-markdown" do\n  version "{ver}"\n  sha256 "{dmg_sha}"\nend\n'
            off_rb = f'cask "flux-markdown" do\n  version "{ver}"\n  sha256 "{dmg_sha}"\nend\n'
            (tap / "Casks" / "flux-markdown.rb").write_text(tap_rb, encoding="utf-8")
            (tap / "Drafts" / "flux-markdown-official.rb").write_text(off_rb, encoding="utf-8")
            _git(tap, "add", ".")
            _git(tap, "commit", "-m", f"Update to {ver}")
            _git(tap, "push", "origin", "master")
            rem_oid = _git(tap, "rev-parse", "HEAD").stdout.strip()
            tap_sha = hashlib.sha256(tap_rb.encode("utf-8")).hexdigest()
            off_sha = hashlib.sha256(off_rb.encode("utf-8")).hexdigest()

            mf_obj = {
                "version": ver,
                "dmg_path": f"FluxMarkdown-{ver}.dmg",
                "sha256": {f"FluxMarkdown-{ver}.dmg": dmg_sha},
            }
            mf_path = art / f"release-manifest-v{ver}.json"
            mf_bytes = (json.dumps(mf_obj, sort_keys=True) + "\n").encode("utf-8")
            mf_path.write_bytes(mf_bytes)
            mf_sha = hashlib.sha256(mf_bytes).hexdigest()

            cp_path = art / f"publication-checkpoint-v{ver}.json"
            cp_initial = {
                "version": ver,
                "manifest_sha256": mf_sha,
                "github": "complete",
                "sparkle": "complete",
                "homebrew": "pending",
            }
            cp_path.write_text(json.dumps(cp_initial, indent=2, sort_keys=True) + "\n", encoding="utf-8")

            rec_path = art / f"homebrew-verified-v{ver}.json"
            # Test BOTH duplicate orders of `manifest_sha256`!
            dup_receipts = {
                "stale-then-valid": (
                    "{\n"
                    f'  "version": "{ver}",\n'
                    '  "tap_repo": "xykong/homebrew-tap",\n'
                    '  "canonical_origin_verified": true,\n'
                    '  "local_test_origin": false,\n'
                    f'  "manifest_sha256": "{stale_mf}",\n'
                    f'  "manifest_sha256": "{mf_sha}",\n'
                    f'  "dmg_sha256": "{dmg_sha}",\n'
                    f'  "remote_master_oid": "{rem_oid}",\n'
                    f'  "rendered_tap_sha256": "{tap_sha}",\n'
                    f'  "rendered_official_sha256": "{off_sha}"\n'
                    "}\n"
                ),
                "valid-then-stale": (
                    "{\n"
                    f'  "version": "{ver}",\n'
                    '  "tap_repo": "xykong/homebrew-tap",\n'
                    '  "canonical_origin_verified": true,\n'
                    '  "local_test_origin": false,\n'
                    f'  "manifest_sha256": "{mf_sha}",\n'
                    f'  "manifest_sha256": "{stale_mf}",\n'
                    f'  "dmg_sha256": "{dmg_sha}",\n'
                    f'  "remote_master_oid": "{rem_oid}",\n'
                    f'  "rendered_tap_sha256": "{tap_sha}",\n'
                    f'  "rendered_official_sha256": "{off_sha}"\n'
                    "}\n"
                ),
            }

            # Point publish-release.sh --finalize-homebrew at our isolated tap via the REAL
            # `HOMEBREW_TAP_DIR` variable and a git wrapper reporting canonical origin URL on `remote get-url`!
            real_git = shutil.which("git")
            assert real_git is not None
            fake_bin = tmp / "fake-bin"
            _make_exec(
                fake_bin / "git",
                "#!/bin/sh\n"
                'if [ "$3" = "remote" ] && [ "$4" = "get-url" ]; then\n'
                '  echo "https://github.com/xykong/homebrew-tap.git"\n'
                "  exit 0\n"
                "fi\n"
                f'exec "{real_git}" "$@"\n',
            )
            fin_env = _clean_git_env({
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                "HOMEBREW_TAP_DIR": str(tap),
            })

            # Extract PY_CHK_PENDING_RETIRE snippet from scripts/update-homebrew-cask.sh to test directly too!
            upd_text = (ROOT / "scripts" / "update-homebrew-cask.sh").read_text(encoding="utf-8")
            start_tag = "<<'PY_CHK_PENDING_RETIRE'\n"
            end_tag = "\nPY_CHK_PENDING_RETIRE"
            self.assertIn(start_tag, upd_text)
            retire_py = upd_text.split(start_tag, 1)[1].split(end_tag, 1)[0]

            for label, raw_rec in dup_receipts.items():
                cp_path.write_text(json.dumps(cp_initial, indent=2, sort_keys=True) + "\n", encoding="utf-8")
                rec_path.write_text(raw_rec, encoding="utf-8")

                r_fin = subprocess.run(
                    ["bash", str(checkout / "scripts/publish-release.sh"), "--finalize-homebrew", ver],
                    cwd=str(checkout), env=fin_env, capture_output=True, text=True, timeout=30,
                )
                self.assertNotEqual(r_fin.returncode, 0, f"F-12 ({label}): finalizer must reject duplicate receipt keys")
                combined_fin = r_fin.stdout + "\n" + r_fin.stderr
                self.assertIn("duplicate JSON key", combined_fin, f"F-13 ({label}): expected duplicate-key diagnostic, got:\n{combined_fin}")
                cp_after = json.loads(cp_path.read_text(encoding="utf-8"))
                self.assertEqual(cp_after["homebrew"], "pending", f"F-12 ({label}): checkpoint must remain pending")

                # Also verify update-homebrew-cask.sh handoff retirement rejects duplicate receipt keys even if checkpoint says complete!
                cp_done = dict(cp_initial, homebrew="complete")
                cp_path.write_text(json.dumps(cp_done, indent=2, sort_keys=True) + "\n", encoding="utf-8")
                r_ret = subprocess.run(
                    [sys.executable, "-c", retire_py, str(art), ver, mf_sha, rem_oid, tap_sha, off_sha, "xykong/homebrew-tap", "1"],
                    env=_clean_git_env(),
                    capture_output=True, text=True,
                )
                self.assertNotEqual(r_ret.returncode, 0, f"F-12 ({label}): handoff retirement must reject duplicate receipt keys")

            # Positive control (R41 F-13): valid receipt in the disposable checkout MUST finalize cleanly!
            valid_receipt = {
                "version": ver,
                "tap_repo": "xykong/homebrew-tap",
                "canonical_origin_verified": True,
                "local_test_origin": False,
                "manifest_sha256": mf_sha,
                "dmg_sha256": dmg_sha,
                "remote_master_oid": rem_oid,
                "rendered_tap_sha256": tap_sha,
                "rendered_official_sha256": off_sha,
            }
            cp_path.write_text(json.dumps(cp_initial, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            rec_path.write_text(json.dumps(valid_receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")
            r_ok = subprocess.run(
                ["bash", str(checkout / "scripts/publish-release.sh"), "--finalize-homebrew", ver],
                cwd=str(checkout), env=fin_env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_ok.returncode, 0, f"R41 F-13 positive control failed:\n{r_ok.stdout}\n{r_ok.stderr}")
            cp_final = json.loads(cp_path.read_text(encoding="utf-8"))
            self.assertEqual(cp_final["homebrew"], "complete")

    # ------------------------------------------------------------------
    # F-13 (P3): User & testing docs name MathJax 4, use $$ or ```math
    # fences (never ```tex), and use single backslashes in LaTeX commands.
    # ------------------------------------------------------------------
    def test_f13_docs_math_examples_use_mathjax4_and_single_backslashes(self):
        help_md = (ROOT / "docs" / "user" / "HELP.md").read_text(encoding="utf-8")
        testing_md = (ROOT / "docs" / "testing" / "TESTING.md").read_text(encoding="utf-8")

        self.assertIn("MathJax 4", help_md)
        self.assertNotIn("KaTeX", help_md)
        self.assertNotIn("```tex", help_md)
        self.assertIn("$$\n\\int_a^b f(x)\\,dx\n$$", help_md)
        self.assertIn("```math\n\\int_a^b f(x)\\,dx\n```", help_md)

        self.assertIn("## Math (MathJax 4)", testing_md)
        self.assertNotIn("KaTeX", testing_md)
        self.assertNotIn("\\\\frac", testing_md)
        self.assertNotIn("\\\\pm", testing_md)
        self.assertNotIn("\\\\sqrt", testing_md)
        self.assertIn("$$\n\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}\n$$", testing_md)


if __name__ == "__main__":
    unittest.main()
