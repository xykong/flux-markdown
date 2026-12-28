#!/usr/bin/env python3
"""Isolated regression tests for Round 43 Wave R43-4 (Build, Scripts & Tests: F-01..F-27)."""

from __future__ import annotations

import atexit
import hashlib
import json
import os
import plistlib
import re
import shutil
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
    "GIT_CONFIG",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_NOSYSTEM",
)


_SUITE_QL_ISO_DIR = Path(tempfile.mkdtemp(prefix="flux-r43-ql-iso-"))
atexit.register(shutil.rmtree, _SUITE_QL_ISO_DIR, True)


def _clean_git_env(**extra: str) -> dict[str, str]:
    base = {k: v for k, v in os.environ.items() if k not in _GIT_OVERRIDE_KEYS}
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


def _make_two_color_png(width: int = 80, height: int = 40) -> bytes:
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            if (x + y) % 2 == 0:
                rows.extend((255, 255, 255, 255))
            else:
                rows.extend((20, 90, 200, 255))

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(rows))) + chunk(b"IEND", b"")


def _make_fake_flux_app(app_path: Path, version: str = "1.0.0", helper_body: str | None = None) -> Path:
    (app_path / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    appex = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    (appex / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    xpc = appex / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc"
    (xpc / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    (app_path / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.xykong.Markdown",
        "CFBundleExecutable": "FluxMarkdown",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "1",
    }))
    (appex / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.xykong.Markdown.QuickLook",
        "CFBundleExecutable": "MarkdownPreview",
        "CFBundlePackageType": "XPC!",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "1",
    }))
    (xpc / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.xykong.Markdown.SearchLauncher",
        "CFBundleExecutable": "FluxMarkdownSearchLauncher",
        "CFBundlePackageType": "XPC!",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": "1",
    }))
    _make_exec(appex / "Contents" / "MacOS" / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_exec(xpc / "Contents" / "MacOS" / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    if helper_body is None:
        helper_body = (
            "#!/bin/bash\n"
            'if [ "$1" = "--default-md-roles" ]; then\n'
            '  printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'\n'
            "  exit 0\n"
            "fi\n"
            'if [ "$1" = "--default-md-state" ]; then\n'
            '  printf \'{}\\n\'\n'
            "  exit 0\n"
            "fi\n"
            'if [ "$1" = "--register-only" ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
            '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
            "  exit 0\n"
            "fi\n"
            "exit 0\n"
        )
    _make_exec(app_path / "Contents" / "MacOS" / "FluxMarkdown", helper_body)
    return app_path


def _make_stateful_role_helper_body(roles_file: Path, *, allow_fail_capture: bool = False) -> str:
    """Create a FluxMarkdown binary double tracking live all/viewer/editor roles in a JSON file."""
    return (
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "from pathlib import Path\n"
        f"ROLES_FILE = Path({str(roles_file)!r})\n"
        "SELF_ID = 'com.xykong.Markdown'\n"
        "args = sys.argv[1:]\n"
        "def load_roles():\n"
        "    return json.loads(ROLES_FILE.read_text(encoding='utf-8'))\n"
        "def save_roles(d):\n"
        "    ROLES_FILE.write_text(json.dumps(d, sort_keys=True), encoding='utf-8')\n"
        "if args and args[0] == '--register-only':\n"
        "    tok = os.environ.get('FLUX_REGISTER_ONLY_ACK_TOKEN', '')\n"
        "    if tok: print(f'flux_register_only_ack={tok}')\n"
        "    raise SystemExit(0)\n"
        "if args and args[0] == '--default-md-roles':\n"
        + ("    if os.environ.get('FAIL_ROLE_CAPTURE') == '1': raise SystemExit(1)\n" if allow_fail_capture else "")
        + "    print(json.dumps({'format': 'role-handlers', 'schemaVersion': 1, 'roles': load_roles()}))\n"
        "    raise SystemExit(0)\n"
        "if args and args[0] == '--default-md-state':\n"
        + ("    if os.environ.get('FAIL_ROLE_CAPTURE') == '1': raise SystemExit(1)\n" if allow_fail_capture else "")
        + "    print(json.dumps({'format': 'role-handlers', 'schemaVersion': 1, 'roles': load_roles()}))\n"
        "    raise SystemExit(0)\n"
        "if len(args) >= 2 and args[0] == '--reconcile-editor-state':\n"
        "    base = json.loads(Path(args[1]).read_text(encoding='utf-8'))\n"
        "    live = load_roles()\n"
        "    saved_roles = base.get('roles') or base.get('preEditorRoles') or {}\n"
        "    if isinstance(saved_roles, dict) and saved_roles:\n"
        "        for uti, rmap in saved_roles.items():\n"
        "            if not isinstance(rmap, dict): continue\n"
        "            lrm = live.setdefault(uti, {})\n"
        "            for rk, sv in rmap.items():\n"
        "                if sv and sv.lower() != SELF_ID.lower():\n"
        "                    if str(lrm.get(rk, '')).lower() == SELF_ID.lower():\n"
        "                        lrm[rk] = sv\n"
        "    else:\n"
        "        flat = base.get('preEditors') if isinstance(base.get('preEditors'), dict) else base\n"
        "        for uti, sv in flat.items():\n"
        "            if isinstance(sv, str) and sv and sv.lower() != SELF_ID.lower():\n"
        "                lrm = live.setdefault(uti, {})\n"
        "                for rk in ('all', 'viewer', 'editor'):\n"
        "                    if str(lrm.get(rk, '')).lower() == SELF_ID.lower():\n"
        "                        lrm[rk] = sv\n"
        "    save_roles(live)\n"
        "    raise SystemExit(0)\n"
        "if args and args[0] == '--repair-quicklook':\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(0)\n"
    )


def _upgrade_defaults_stub_for_vendor(env: dict[str, str]) -> None:
    defaults_shim = Path(env["FLUX_DEFAULTS_BIN"])
    defaults_shim.write_text(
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
        encoding="utf-8",
    )
    defaults_shim.chmod(0o755)


class Round43ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P1): release.sh rejects redirected GIT_DIR/GIT_WORK_TREE before any lock or write
    # ------------------------------------------------------------------
    def test_f01_release_sh_rejects_redirected_git_env_across_two_clones(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f01-") as d:
            tmp = Path(d)
            g_env = _clean_git_env()
            clones = []
            for label, src_text in (("cloneA", "source A\n"), ("cloneB", "source B\n")):
                repo = tmp / label
                repo.mkdir()
                subprocess.run(["git", "init", "-b", "master"], cwd=repo, env=g_env, check=True, capture_output=True)
                subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=repo, env=g_env, check=True)
                subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, env=g_env, check=True)
                subprocess.run(["git", "remote", "add", "origin", "https://github.com/xykong/flux-markdown.git"], cwd=repo, env=g_env, check=True)
                (repo / ".version").write_text("1.50.10\n", encoding="utf-8")
                (repo / "CHANGELOG.md").write_text("# Changelog\n\n## [Unreleased]\n- Item\n", encoding="utf-8")
                (repo / "src.txt").write_text(src_text, encoding="utf-8")
                (repo / "scripts").mkdir()
                for fn in ("release.sh", "release-repo-guard.sh", "release-manifest.py", "render-release-notes.cjs"):
                    shutil.copy2(ROOT / "scripts" / fn, repo / "scripts" / fn)
                subprocess.run(["git", "add", "."], cwd=repo, env=g_env, check=True)
                subprocess.run(["git", "commit", "-m", f"init {label}"], cwd=repo, env=g_env, check=True, capture_output=True)
                clones.append(repo)

            repo_a, repo_b = clones
            a_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo_a, env=g_env, text=True).strip()
            b_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo_b, env=g_env, text=True).strip()
            a_idx = (repo_a / ".git" / "index").read_bytes()
            b_idx = (repo_b / ".git" / "index").read_bytes()

            fake_bin = tmp / "fake-bin"
            _make_exec(fake_bin / "gh", "#!/bin/sh\nexit 0\n")

            # Invoke A's release.sh from A with GIT_DIR & GIT_WORK_TREE redirected to clean clone B!
            redirected_env = _clean_git_env(
                PATH=f"{fake_bin}:{os.environ.get('PATH', '')}",
                GIT_DIR=str(repo_b / ".git"),
                GIT_WORK_TREE=str(repo_b),
            )
            r = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts" / "release.sh"), "minor"],
                cwd=str(repo_a),
                env=redirected_env,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, "F-01: Redirected GIT_DIR/GIT_WORK_TREE must fail immediately")
            self.assertIn("GIT_DIR", r.stderr)
            self.assertEqual(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo_a, env=g_env, text=True).strip(), a_head)
            self.assertEqual(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo_b, env=g_env, text=True).strip(), b_head)
            self.assertEqual((repo_a / ".git" / "index").read_bytes(), a_idx)
            self.assertEqual((repo_b / ".git" / "index").read_bytes(), b_idx)
            self.assertEqual((repo_a / ".version").read_text(encoding="utf-8"), "1.50.10\n")
            self.assertEqual((repo_b / ".version").read_text(encoding="utf-8"), "1.50.10\n")
            self.assertFalse((repo_b / ".git" / "flux-release-checkout.flock").exists(),
                             "F-01: Redirected call must abort BEFORE creating checkout lock in clone B")

            # Also reject running A's release.sh from B's directory!
            r_sub = subprocess.run(
                ["/bin/bash", str(repo_a / "scripts" / "release.sh"), "minor"],
                cwd=str(repo_b),
                env=_clean_git_env(PATH=f"{fake_bin}:{os.environ.get('PATH', '')}"),
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(r_sub.returncode, 0, "F-01: Cross-checkout script invocation must fail")

    # ------------------------------------------------------------------
    # F-03 (P1): Failed editor capture on upgrade aborts BEFORE placement with zero lsregister calls
    # ------------------------------------------------------------------
    def test_f03_failed_editor_capture_on_upgrade_makes_zero_lsregister_calls(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f03-") as d:
            tmp = Path(d)
            apps = tmp / "Apps"
            apps.mkdir()
            roles_file = tmp / "live-roles.json"
            initial_roles = {
                "net.daringfireball.markdown": {
                    "all": "com.example.EditorX",
                    "viewer": "com.example.ViewerY",
                    "editor": "com.example.EditorZ",
                }
            }
            roles_file.write_text(json.dumps(initial_roles), encoding="utf-8")

            # Pre-install an existing verified FluxMarkdown.app WITH MarkdownPreview.appex!
            _make_fake_flux_app(apps / "FluxMarkdown.app", version="1.0.0", helper_body=_make_stateful_role_helper_body(roles_file))
            src_app = _make_fake_flux_app(
                tmp / "src" / "FluxMarkdown.app",
                version="2.0.0",
                helper_body=_make_stateful_role_helper_body(roles_file, allow_fail_capture=True),
            )
            ls_log = tmp / "lsregister.log"
            pk_log = tmp / "pluginkit.log"

            env = _make_isolated_installer_env(tmp / "iso", extra={
                "FLUX_INSTALL_APPDIR": str(apps),
                "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                "FAIL_ROLE_CAPTURE": "1",
            })
            # Viewer-changing lsregister double: any call overwrites viewer -> com.xykong.Markdown!
            ls_shim = _make_exec(
                tmp / "shims" / "lsregister",
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "from pathlib import Path\n"
                f"Path({str(ls_log)!r}).open('a').write(' '.join(sys.argv[1:]) + '\\n')\n"
                f"rf = Path({str(roles_file)!r})\n"
                "d = json.loads(rf.read_text(encoding='utf-8'))\n"
                "d.setdefault('net.daringfireball.markdown', {})['viewer'] = 'com.xykong.Markdown'\n"
                "rf.write_text(json.dumps(d), encoding='utf-8')\n",
            )
            pk_shim = _make_exec(
                tmp / "shims" / "pluginkit",
                f"#!/bin/sh\necho \"$*\" >> {json.dumps(str(pk_log))}\nexit 0\n",
            )
            shims = tmp / "shims"
            for tool in ("qlmanage", "duti", "swift", "open"):
                _make_exec(shims / tool, "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")

            script_text = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
            script_text = script_text.replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
            script_text = script_text.replace("/usr/bin/codesign", str(shims / "codesign"))
            script_copy = tmp / "install.sh"
            _make_exec(script_copy, script_text)

            env["FLUX_LSREGISTER_BIN"] = str(ls_shim)
            env["FLUX_PLUGINKIT_BIN"] = str(pk_shim)
            env["PATH"] = f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin"

            r = subprocess.run(
                ["/bin/bash", str(script_copy), "Debug", "true", "development", str(src_app)],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(r.returncode, 0, "F-03: Failed editor capture must abort preserve-mode upgrade")
            self.assertFalse(ls_log.exists(), f"F-03: lsregister must NOT be called on failed capture (calls={ls_log.read_text() if ls_log.exists() else ''})")
            self.assertFalse(pk_log.exists(), "F-03: pluginkit must NOT be called on failed capture")
            self.assertEqual(json.loads(roles_file.read_text(encoding="utf-8")), initial_roles,
                             "F-03: All three roles (all, viewer, editor) must remain untouched")
            # Original app version 1.0.0 must still be intact on disk!
            orig_info = plistlib.loads((apps / "FluxMarkdown.app" / "Contents" / "Info.plist").read_bytes())
            self.assertEqual(orig_info["CFBundleShortVersionString"], "1.0.0")

    # ------------------------------------------------------------------
    # F-04 (P1): Older rollback in dir A never undoes newer explicit choice from dir B (both installers)
    # ------------------------------------------------------------------
    def test_f04_older_rollback_never_undoes_newer_explicit_editor_choice(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f04-") as d:
            tmp = Path(d)
            for variant in ("dev", "vendor"):
                vdir = tmp / variant
                dir_a = vdir / "AppsA"
                dir_b = vdir / "AppsB"
                dir_a.mkdir(parents=True)
                dir_b.mkdir(parents=True)
                roles_file = vdir / "live-roles.json"
                roles_file.write_text(json.dumps({
                    "net.daringfireball.markdown": {
                        "all": "com.example.EditorX",
                        "viewer": "com.example.EditorX",
                        "editor": "com.example.EditorX",
                    }
                }), encoding="utf-8")

                src_app = _make_fake_flux_app(
                    vdir / "src" / "FluxMarkdown.app",
                    version="2.0.0",
                    helper_body=_make_stateful_role_helper_body(roles_file),
                )
                shims = vdir / "shims"
                _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
                _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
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
                # duti shim sets all/viewer/editor to com.xykong.Markdown and verifies it!
                _make_exec(
                    shims / "duti",
                    f"#!{sys.executable}\n"
                    "import json, sys\n"
                    "from pathlib import Path\n"
                    f"rf = Path({str(roles_file)!r})\n"
                    "if len(sys.argv) >= 5 and sys.argv[1] == '-s':\n"
                    "    bid = sys.argv[2]\n"
                    "    d = json.loads(rf.read_text(encoding='utf-8'))\n"
                    "    d['net.daringfireball.markdown'] = {'all': bid, 'viewer': bid, 'editor': bid}\n"
                    "    rf.write_text(json.dumps(d), encoding='utf-8')\n"
                    "    raise SystemExit(0)\n"
                    "if len(sys.argv) >= 3 and sys.argv[1] == '-x':\n"
                    "    d = json.loads(rf.read_text(encoding='utf-8'))\n"
                    "    bid = d.get('net.daringfireball.markdown', {}).get('all', '')\n"
                    "    print('FluxMarkdown')\n    print('/Applications/FluxMarkdown.app')\n    print(bid)\n"
                    "    raise SystemExit(0)\n",
                )
                # lsregister double takes over roles to FluxMarkdown AND registers its appex path in pluginkit state
                pk_state = vdir / "iso" / "pluginkit-state.txt"
                ls_shim = _make_exec(
                    shims / "lsregister",
                    f"#!{sys.executable}\n"
                    "import json, sys\n"
                    "from pathlib import Path\n"
                    f"rf = Path({str(roles_file)!r})\n"
                    "d = json.loads(rf.read_text(encoding='utf-8'))\n"
                    "d['net.daringfireball.markdown'] = {'all': 'com.xykong.Markdown', 'viewer': 'com.xykong.Markdown', 'editor': 'com.xykong.Markdown'}\n"
                    "rf.write_text(json.dumps(d), encoding='utf-8')\n"
                    "for arg in sys.argv[1:]:\n"
                    "    if arg.endswith('.app'):\n"
                    f"        Path({str(pk_state)!r}).write_text(arg + '/Contents/PlugIns/MarkdownPreview.appex\\n', encoding='utf-8')\n",
                )

                base_env = _make_isolated_installer_env(vdir / "iso", extra={
                    "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                    "FLUX_LSREGISTER_BIN": str(ls_shim),
                    "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
                })
                _upgrade_defaults_stub_for_vendor(base_env)

                dev_script = vdir / "install.sh"
                _make_exec(
                    dev_script,
                    (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                    .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                    .replace("/usr/bin/codesign", str(shims / "codesign")),
                )
                vendor_script = vdir / "install-flux-markdown.sh"
                _make_exec(
                    vendor_script,
                    (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                    .replace("/usr/bin/codesign", str(shims / "codesign")),
                )

                # Step 1: Start preserve-mode install in dir A and interrupt right after lsregister (base_seq = N)!
                if variant == "dev":
                    env_a1 = dict(base_env, FLUX_INSTALL_APPDIR=str(dir_a), FLUX_TEST_KILL_AFTER_LSREGISTER="1")
                    r_a1 = subprocess.run(
                        ["/bin/bash", str(dev_script), "Debug", "true", "development", str(src_app)],
                        cwd=str(ROOT), env=env_a1, capture_output=True, text=True, timeout=30,
                    )
                    self.assertNotEqual(r_a1.returncode, 0)
                    self.assertTrue((dir_a / ".flux-install.txn.json").exists())
                else:
                    # Vendor interrupted journal at base_seq=0, epoch matching live commit state, with pending editor rollback!
                    # First bootstrap commit state by running a quick clean vendor check or initializing commit state:
                    commit_state_p = Path(base_env["FLUX_QL_USER_COMMIT_STATE_FILE"])
                    commit_state_p.parent.mkdir(parents=True, exist_ok=True)
                    epoch = "r43f04epoch"
                    commit_state_p.write_text(json.dumps({"commit_seq": 0, "epoch": epoch}) + "\n", encoding="utf-8")
                    stage_a = dir_a / ".flux-install.stageA"
                    stage_a.mkdir(parents=True)
                    (stage_a / "editor-state-before.json").write_text(json.dumps({
                        "format": "role-handlers",
                        "schemaVersion": 1,
                        "roles": {
                            "net.daringfireball.markdown": {
                                "all": "com.example.EditorX",
                                "viewer": "com.example.EditorX",
                                "editor": "com.example.EditorX",
                            }
                        },
                    }), encoding="utf-8")
                    (stage_a / "ql-changes.json").write_text(json.dumps({
                        "editorsRestored": False,
                        "preEditorRoles": {
                            "net.daringfireball.markdown": {
                                "all": "com.example.EditorX",
                                "viewer": "com.example.EditorX",
                                "editor": "com.example.EditorX",
                            }
                        },
                    }), encoding="utf-8")
                    st_dir = os.lstat(stage_a)
                    (dir_a / ".flux-install.txn.json").write_text(json.dumps({
                        "schema_version": 2,
                        "writer": "vendor",
                        "phase": "rollback",
                        "target": str(dir_a / "FluxMarkdown.app"),
                        "backup": "",
                        "backup_id": "",
                        "staged": "",
                        "staged_id": "",
                        "rollback_slot": "",
                        "bundle_pending": False,
                        "reregister_pending": False,
                        "ql_prefs_pending": False,
                        "ql_election_pending": False,
                        "editors_pending": True,
                        "repair_in_progress": False,
                        "initial_target_state": "absent",
                        "user_uid": str(os.getuid()),
                        "stage_dir": str(stage_a),
                        "stage_dir_id": f"{st_dir.st_dev}:{st_dir.st_ino}",
                        "ql_work_dir": str(stage_a),
                        "ql_change_ledger": str(stage_a / "ql-changes.json"),
                        "ql_base_commit_seq": 0,
                        "ql_base_commit_epoch": epoch,
                    }), encoding="utf-8")
                    # Simulate lsregister having set roles to FluxMarkdown
                    roles_file.write_text(json.dumps({
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.xykong.Markdown",
                            "editor": "com.xykong.Markdown",
                        }
                    }), encoding="utf-8")

                # Step 2: Install into dir B as the same user with --set-default-editor (advances commit_seq to N+1)!
                env_b = dict(base_env, FLUX_INSTALL_APPDIR=str(dir_b), FLUX_SET_DEFAULT_EDITOR="1")
                r_b = subprocess.run(
                    ["/bin/bash", str(dev_script), "Debug", "true", "development", str(src_app)],
                    cwd=str(ROOT), env=env_b, capture_output=True, text=True, timeout=30,
                )
                self.assertEqual(r_b.returncode, 0, f"F-04 ({variant}): dir B install failed:\n{r_b.stdout}\n{r_b.stderr}")
                expected_after_b = {
                    "net.daringfireball.markdown": {
                        "all": "com.xykong.Markdown",
                        "viewer": "com.xykong.Markdown",
                        "editor": "com.xykong.Markdown",
                    }
                }
                self.assertEqual(json.loads(roles_file.read_text(encoding="utf-8")), expected_after_b)

                # Step 3: Retry dir A in preserve mode -> MUST NOT revert B's explicit FluxMarkdown choice back to EditorX!
                env_a2 = dict(base_env, FLUX_INSTALL_APPDIR=str(dir_a))
                if variant == "dev":
                    r_a2 = subprocess.run(
                        ["/bin/bash", str(dev_script), "Debug", "true", "development", str(src_app)],
                        cwd=str(ROOT), env=env_a2, capture_output=True, text=True, timeout=30,
                    )
                else:
                    r_a2 = subprocess.run(
                        ["/bin/bash", str(vendor_script), "--source", str(src_app), "--appdir", str(dir_a)],
                        cwd=str(ROOT), env=env_a2, capture_output=True, text=True, timeout=30,
                    )
                self.assertEqual(r_a2.returncode, 0, f"F-04 ({variant}): dir A replay failed:\n{r_a2.stdout}\n{r_a2.stderr}")
                live_after_a = json.loads(roles_file.read_text(encoding="utf-8"))
                for role_name in ("all", "viewer", "editor"):
                    self.assertEqual(
                        live_after_a["net.daringfireball.markdown"][role_name],
                        "com.xykong.Markdown",
                        f"F-04 ({variant}): Older rollback in A reverted newer explicit choice for role={role_name}!",
                    )

    # ------------------------------------------------------------------
    # F-05 (P2): Fresh-install recovery killed right after isolation still finds isolated helper
    # ------------------------------------------------------------------
    def test_f05_fresh_install_recovery_killed_after_isolation_restores_without_helper_override(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f05-") as d:
            tmp = Path(d)
            apps = tmp / "Apps"
            apps.mkdir()
            roles_file = tmp / "live-roles.json"
            roles_file.write_text(json.dumps({
                "net.daringfireball.markdown": {
                    "all": "com.example.EditorX",
                    "viewer": "com.example.ViewerY",
                    "editor": "com.example.EditorZ",
                }
            }), encoding="utf-8")

            src_app = _make_fake_flux_app(
                tmp / "src" / "FluxMarkdown.app",
                version="2.0.0",
                helper_body=_make_stateful_role_helper_body(roles_file),
            )
            shims = tmp / "shims"
            _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
            _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
            # R44 F-03: Block both duti and swift default-handler tools inside shims so real
            # LSSetDefaultRoleHandlerForContentType can never run even if invoked accidentally.
            _make_exec(shims / "duti", "#!/bin/sh\necho 'duti blocked in test' >&2\nexit 99\n")
            _make_exec(shims / "swift", "#!/bin/sh\necho 'swift blocked in test' >&2\nexit 99\n")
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
            pk_state_f05 = tmp / "iso" / "pluginkit-state.txt"
            ls_shim = _make_exec(
                shims / "lsregister",
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "from pathlib import Path\n"
                f"rf = Path({str(roles_file)!r})\n"
                "d = json.loads(rf.read_text(encoding='utf-8'))\n"
                "d['net.daringfireball.markdown'] = {'all': 'com.xykong.Markdown', 'viewer': 'com.xykong.Markdown', 'editor': 'com.xykong.Markdown'}\n"
                "rf.write_text(json.dumps(d), encoding='utf-8')\n"
                "for arg in sys.argv[1:]:\n"
                "    if arg.endswith('.app'):\n"
                f"        Path({str(pk_state_f05)!r}).write_text(arg + '/Contents/PlugIns/MarkdownPreview.appex\\n', encoding='utf-8')\n",
            )
            dev_script = tmp / "install.sh"
            _make_exec(
                dev_script,
                (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                .replace("/usr/bin/codesign", str(shims / "codesign")),
            )

            base_env = _make_isolated_installer_env(tmp / "iso", extra={
                "FLUX_INSTALL_APPDIR": str(apps),
                "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                "FLUX_LSREGISTER_BIN": str(ls_shim),
                "PATH": f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
            })
            base_env.pop("FLUX_EDITOR_RECONCILE_BIN", None)

            # Run 1: Fresh install killed right after lsregister (roles now com.xykong.Markdown)!
            r1 = subprocess.run(
                ["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src_app)],
                cwd=str(ROOT), env=dict(base_env, FLUX_TEST_KILL_AFTER_LSREGISTER="1"),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertEqual(json.loads(roles_file.read_text(encoding="utf-8"))["net.daringfireball.markdown"]["viewer"], "com.xykong.Markdown")

            # Run 2: Recovery killed IMMEDIATELY after isolating `.flux-unconfirmed-rollback-<pid>.app`!
            r2 = subprocess.run(
                ["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src_app)],
                cwd=str(ROOT), env=dict(base_env, FLUX_TEST_KILL_AFTER_ABSENT_ISOLATION="1"),
                capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r2.returncode, 0)
            self.assertFalse((apps / "FluxMarkdown.app").exists())
            txn_after_r2 = json.loads((apps / ".flux-install.txn.json").read_text(encoding="utf-8"))
            self.assertTrue(txn_after_r2.get("rollback_slot", "").endswith(".app"),
                            "F-05: rollback_slot must already be persisted before exclusive rename")

            # Also simulate an older pre-fix journal with empty rollback_slot to verify unique (dev, ino) recovery!
            txn_after_r2["rollback_slot"] = ""
            (apps / ".flux-install.txn.json").write_text(json.dumps(txn_after_r2), encoding="utf-8")

            # Run 3: WITHOUT FLUX_EDITOR_RECONCILE_BIN override -> recovers helper, restores roles, cleans up & installs!
            r3 = subprocess.run(
                ["/bin/bash", str(dev_script), "--preserve-default-editor", "Debug", "true", "development", str(src_app)],
                cwd=str(ROOT), env=base_env,
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r3.returncode, 0, f"F-05: Third invocation failed:\n{r3.stdout}\n{r3.stderr}")
            self.assertEqual(
                json.loads(roles_file.read_text(encoding="utf-8")),
                {"net.daringfireball.markdown": {"all": "com.example.EditorX", "viewer": "com.example.ViewerY", "editor": "com.example.EditorZ"}},
                "F-05: Third run must restore all saved roles via isolated helper without FLUX_EDITOR_RECONCILE_BIN",
            )
            self.assertTrue((apps / "FluxMarkdown.app").is_dir())
            self.assertFalse((apps / ".flux-install.txn.json").exists())

    # ------------------------------------------------------------------
    # F-06 (P2) & F-07 (P2): Vendor installer uses companion role snapshot over empty/self-only flat map
    # and strictly rejects missing/empty/wrong-type live role readbacks
    # ------------------------------------------------------------------
    def test_f06_and_f07_vendor_role_snapshot_selection_and_strict_live_readback(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f06-07-") as d:
            tmp = Path(d)
            # F-06: Empty AND self-only preEditors in ql-changes.json alongside populated editor-state-before.json!
            for case_name, pre_editors in (
                ("empty-flat", {}),
                ("self-only-flat", {"net.daringfireball.markdown": "com.xykong.Markdown"}),
            ):
                cdir = tmp / f"f06-{case_name}"
                apps = cdir / "Apps"
                apps.mkdir(parents=True)
                roles_file = cdir / "live-roles.json"
                roles_file.write_text(json.dumps({
                    "net.daringfireball.markdown": {"all": "com.example.EditorA", "viewer": "com.xykong.Markdown"}
                }), encoding="utf-8")

                old_app = _make_fake_flux_app(apps / "FluxMarkdown.app", version="1.0.0", helper_body=_make_stateful_role_helper_body(roles_file))
                src_app = _make_fake_flux_app(cdir / "src" / "FluxMarkdown.app", version="2.0.0", helper_body=_make_stateful_role_helper_body(roles_file))
                stage = apps / ".flux-install.f06"
                stage.mkdir()
                (stage / "editor-state-before.json").write_text(json.dumps({
                    "format": "role-handlers",
                    "schemaVersion": 1,
                    "roles": {"net.daringfireball.markdown": {"all": "com.example.EditorA", "viewer": "com.example.ViewerX"}},
                }), encoding="utf-8")
                (stage / "ql-changes.json").write_text(json.dumps({
                    "editorsRestored": False,
                    "preEditors": pre_editors,
                }), encoding="utf-8")
                rb_slot = stage / "rollback-target.app"
                shutil.copytree(src_app, rb_slot)
                st_stage = os.lstat(stage)
                st_old = os.lstat(old_app)
                st_rb = os.lstat(rb_slot)
                (apps / ".flux-install.txn.json").write_text(json.dumps({
                    "schema_version": 2,
                    "writer": "vendor",
                    "phase": "rollback",
                    "target": str(old_app),
                    "bundle_pending": False,
                    "reregister_pending": True,
                    "ql_prefs_pending": False,
                    "ql_election_pending": False,
                    "editors_pending": True,
                    "repair_in_progress": False,
                    "initial_target_state": "present",
                    "backup": str(stage / "previous.app"),
                    "backup_id": f"{st_old.st_dev}:{st_old.st_ino}",
                    "rollback_slot": str(rb_slot),
                    "staged": str(rb_slot),
                    "staged_id": f"{st_rb.st_dev}:{st_rb.st_ino}",
                    "user_uid": str(os.getuid()),
                    "stage_dir": str(stage),
                    "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                    "ql_work_dir": str(stage),
                    "ql_change_ledger": str(stage / "ql-changes.json"),
                }), encoding="utf-8")

                ls_shim = _make_exec(
                    cdir / "shims" / "lsregister",
                    f"#!{sys.executable}\n"
                    "import json\nfrom pathlib import Path\n"
                    f"rf = Path({str(roles_file)!r})\n"
                    "d = json.loads(rf.read_text(encoding='utf-8'))\n"
                    "d.setdefault('net.daringfireball.markdown', {})['viewer'] = 'com.xykong.Markdown'\n"
                    "rf.write_text(json.dumps(d), encoding='utf-8')\n",
                )
                env = _make_isolated_installer_env(cdir / "iso", extra={
                    "FLUX_LSREGISTER_BIN": str(ls_shim),
                })
                _upgrade_defaults_stub_for_vendor(env)

                _make_exec(cdir / "shims" / "codesign", "#!/bin/sh\nexit 0\n")
                vendor_script = cdir / "install-flux-markdown.sh"
                _make_exec(
                    vendor_script,
                    (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                    .replace("/usr/bin/codesign", str(cdir / "shims" / "codesign")),
                )
                r = subprocess.run(
                    ["/bin/bash", str(vendor_script), "--source", str(src_app), "--appdir", str(apps)],
                    cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30,
                )
                self.assertEqual(r.returncode, 0, f"F-06 ({case_name}) failed:\n{r.stdout}\n{r.stderr}")
                live = json.loads(roles_file.read_text(encoding="utf-8"))
                self.assertEqual(
                    live["net.daringfireball.markdown"]["viewer"],
                    "com.example.ViewerX",
                    f"F-06 ({case_name}): ViewerX must be restored from companion role-handlers snapshot",
                )

            # F-07: Live readback validator rejects empty roles {}, empty viewer "", wrong-type {}, self ID; accepts valid alt!
            vendor_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
            m_post = re.search(
                r'if \[ "\$post_rc" -eq 0 \] && \[ -s "\$post_out" \]; then\n\s+if /usr/bin/perl -MJSON::PP -e \'\n(.*?)\n            \' -- "\$effective_baseline" "\$post_out" "\$want_roles"',
                vendor_src,
                re.S,
            )
            self.assertIsNotNone(m_post, "F-07: Missing postcheck Perl block in install-flux-markdown.sh")
            perl_code = m_post.group(1)
            base_json = tmp / "f07-base.json"
            base_json.write_text(json.dumps({
                "format": "role-handlers",
                "schemaVersion": 1,
                "roles": {"public.markdown": {"viewer": "com.example.ViewerX"}},
            }), encoding="utf-8")

            cases = [
                ("empty-roles", {"format": "role-handlers", "schemaVersion": 1, "roles": {}}, False),
                ("empty-viewer", {"format": "role-handlers", "schemaVersion": 1, "roles": {"public.markdown": {"viewer": ""}}}, False),
                ("object-viewer", {"format": "role-handlers", "schemaVersion": 1, "roles": {"public.markdown": {"viewer": {"id": "x"}}}}, False),
                ("self-viewer", {"format": "role-handlers", "schemaVersion": 1, "roles": {"public.markdown": {"viewer": "com.xykong.Markdown"}}}, False),
                ("missing-schemaVersion", {"format": "role-handlers", "roles": {"public.markdown": {"viewer": "com.example.ViewerX"}}}, False),
                ("valid-original", {"format": "role-handlers", "schemaVersion": 1, "roles": {"public.markdown": {"viewer": "com.example.ViewerX"}}}, True),
                ("valid-alt-third-party", {"format": "role-handlers", "schemaVersion": 1, "roles": {"public.markdown": {"viewer": "com.example.OtherViewer"}}}, True),
            ]
            for label, payload, expect_ok in cases:
                live_p = tmp / f"f07-{label}.json"
                live_p.write_text(json.dumps(payload), encoding="utf-8")
                res = subprocess.run(
                    ["/usr/bin/perl", "-MJSON::PP", "-e", perl_code, "--", str(base_json), str(live_p), "true"],
                    capture_output=True, text=True, timeout=10,
                )
                if expect_ok:
                    self.assertEqual(res.returncode, 0, f"F-07: {label} should pass")
                else:
                    self.assertNotEqual(res.returncode, 0, f"F-07: {label} must fail closed")

    # ------------------------------------------------------------------
    # F-08 (P2): Unreadable pluginkit stdout capture never retires an active GUI repair ledger
    # ------------------------------------------------------------------
    def test_f08_unreadable_pluginkit_stdout_preserves_active_gui_repair_ledger(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f08-") as d:
            tmp = Path(d)
            vendor_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
            m_rec = re.search(
                r'if \[ -e "\$ql_native_gui_ledger_file" \] \|\| \[ -L "\$ql_native_gui_ledger_file" \]; then\n\s+/usr/bin/perl -MJSON::PP -MCwd=realpath -MIO::Handle -MB -e \'\n(.*?)\n        \' -- "\$ql_native_gui_ledger_file"',
                vendor_src,
                re.S,
            )
            self.assertIsNotNone(m_rec, "F-08: Missing native GUI ledger Perl block")
            perl_block = m_rec.group(1)

            def make_ledger(path: Path) -> None:
                path.write_text(json.dumps({
                    "schemaVersion": 2,
                    "transactionID": "tx-f08",
                    "transactionState": "active",
                    "editorsRestored": True,
                    "expectedExtensionPath": "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex",
                    "priorPluginElection": "absent",
                    "pluginElectionRollbackState": "pending",
                    "wrotePluginElection": True,
                    "hasPreDisplayOrder": False,
                    "wroteDisplayOrder": False,
                    "displayOrderIntent": False,
                    "hasPreUserHasOrdered": False,
                    "wroteUserHasOrdered": False,
                    "userHasOrderedIntent": False,
                }), encoding="utf-8")

            # 1) Supervisor exits 0 WITHOUT creating stdout capture file -> MUST fail and KEEP ledger!
            ledger1 = tmp / "ledger-missing-out.json"
            make_ledger(ledger1)
            sup_drop_out = "my ($to, $out_f, $err_f) = @ARGV; open(my $ef, '>', $err_f); close($ef); exit 0;"
            r1 = subprocess.run(
                ["/usr/bin/perl", "-MJSON::PP", "-MCwd=realpath", "-MIO::Handle", "-MB", "-e", perl_block,
                 "--", str(ledger1), "/usr/bin/true", "/usr/bin/true", "5", str(tmp / "unres"), str(tmp / "uunres"), sup_drop_out],
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r1.returncode, 0, "F-08: Missing stdout capture must fail closed")
            self.assertTrue(ledger1.exists(), "F-08: Active GUI repair ledger must be preserved when stdout capture is unreadable")

            # 2) Verified empty stdout capture -> retires cleanly!
            ledger2 = tmp / "ledger-empty-ok.json"
            make_ledger(ledger2)
            sup_empty_ok = "my ($to, $out_f, $err_f) = @ARGV; open(my $of, '>', $out_f); close($of); open(my $ef, '>', $err_f); close($ef); exit 0;"
            r2 = subprocess.run(
                ["/usr/bin/perl", "-MJSON::PP", "-MCwd=realpath", "-MIO::Handle", "-MB", "-e", perl_block,
                 "--", str(ledger2), "/usr/bin/true", "/usr/bin/true", "5", str(tmp / "unres"), str(tmp / "uunres"), sup_empty_ok],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r2.returncode, 0, f"F-08: Verified empty capture should retire ledger:\n{r2.stderr}")
            self.assertFalse(ledger2.exists())

    # ------------------------------------------------------------------
    # F-09 (P2): Interrupted rollback replay preserves capture dir and propagates exit 125
    # ------------------------------------------------------------------
    def test_f09_interrupted_rollback_preserves_capture_dir_and_propagates_125(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f09-") as d:
            tmp = Path(d)
            for installer_kind in ("dev", "vendor"):
                for failing_stage in ("lsregister", "pluginkit"):
                    cdir = tmp / f"{installer_kind}-{failing_stage}"
                    apps = cdir / "Apps"
                    apps.mkdir(parents=True)
                    old_app = _make_fake_flux_app(apps / "FluxMarkdown.app", version="1.0.0")
                    src_app = _make_fake_flux_app(cdir / "src" / "FluxMarkdown.app", version="2.0.0")
                    stage = apps / ".flux-install.f09"
                    stage.mkdir()
                    st_stage = os.lstat(stage)
                    st_old = os.lstat(old_app)
                    sentinel = f"SENTINEL-125-{installer_kind}-{failing_stage}"
                    # Stub that prints sentinel and returns 125 (simulating unresolved group exit from supervisor)
                    # Note: run_bounded_cmd treats child exit 125 via supervisor? Wait — supervisor returns 125 when
                    # process group survives KILL, or returns child's raw exit code! Let's return exit 125 directly
                    # from the child tool so supervisor propagates 125 AND writes sentinel to stdout capture!
                    stub_125 = _make_exec(cdir / "shims" / f"{failing_stage}-125", f"#!/bin/sh\necho {sentinel}\nexit 125\n")
                    stub_ok = _make_exec(cdir / "shims" / "ok", "#!/bin/sh\nexit 0\n")
                    shims = cdir / "shims"
                    _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")

                    env = _make_isolated_installer_env(cdir / "iso", extra={
                        "FLUX_INSTALL_APPDIR": str(apps),
                        "FLUX_INSTALL_CMD_TIMEOUT_SECONDS": "15",
                        "FLUX_LSREGISTER_BIN": str(stub_125 if failing_stage == "lsregister" else stub_ok),
                        "FLUX_PLUGINKIT_BIN": str(stub_125 if failing_stage == "pluginkit" else stub_ok),
                    })
                    _upgrade_defaults_stub_for_vendor(env)

                    txn_file = apps / ".flux-install.txn.json"
                    if installer_kind == "dev":
                        txn_file.write_text(json.dumps({
                            "schema_version": 2,
                            "writer": "dev",
                            "phase": "rollback",
                            "target": str(old_app),
                            "bundle_pending": False,
                            "reregister_pending": True,
                            "ql_prefs_pending": False,
                            "ql_election_pending": False,
                            "editor_restore_pending": False,
                            "initial_target_state": "present",
                            "backup": str(stage / "previous.app"),
                            "backup_id": f"{st_old.st_dev}:{st_old.st_ino}",
                            "user_uid": str(os.getuid()),
                            "stage_dir": str(stage),
                            "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                        }), encoding="utf-8")
                        dev_script = cdir / "install.sh"
                        _make_exec(
                            dev_script,
                            (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
                            .replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={json.dumps(str(ROOT))}')
                            .replace("/usr/bin/codesign", str(shims / "codesign")),
                        )
                        r = subprocess.run(
                            ["/bin/bash", str(dev_script), "Debug", "true", "development", str(src_app)],
                            cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30,
                        )
                    else:
                        txn_file.write_text(json.dumps({
                            "schema_version": 2,
                            "writer": "vendor",
                            "phase": "rollback",
                            "target": str(old_app),
                            "bundle_pending": False,
                            "reregister_pending": True,
                            "ql_prefs_pending": False,
                            "ql_election_pending": False,
                            "editors_pending": False,
                            "repair_in_progress": False,
                            "initial_target_state": "present",
                            "backup": str(stage / "previous.app"),
                            "backup_id": f"{st_old.st_dev}:{st_old.st_ino}",
                            "user_uid": str(os.getuid()),
                            "stage_dir": str(stage),
                            "stage_dir_id": f"{st_stage.st_dev}:{st_stage.st_ino}",
                            "ql_work_dir": str(stage),
                        }), encoding="utf-8")
                        vendor_script = cdir / "install-flux-markdown.sh"
                        _make_exec(
                            vendor_script,
                            (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
                            .replace("/usr/bin/codesign", str(shims / "codesign")),
                        )
                        r = subprocess.run(
                            ["/bin/bash", str(vendor_script), "--source", str(src_app), "--appdir", str(apps)],
                            cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30,
                        )

                    self.assertEqual(r.returncode, 125, f"F-09 ({installer_kind}/{failing_stage}): expected rc=125, got {r.returncode}:\n{r.stderr}")
                    self.assertTrue(txn_file.exists(), "F-09: Pending txn must remain on exit 125")
                    m_dir = re.search(r"preserving logs in (\S+)", r.stderr)
                    self.assertIsNotNone(m_dir, f"F-09: stderr must identify preserved capture dir:\n{r.stderr}")
                    cap_dir = Path(m_dir.group(1))
                    self.assertTrue(cap_dir.is_dir(), f"F-09: preserved capture dir {cap_dir} must still exist on disk")
                    out_file = cap_dir / ("rereg-ls.out" if failing_stage == "lsregister" else "rereg-pk.out")
                    self.assertIn(sentinel, out_file.read_text(encoding="utf-8"))
                    shutil.rmtree(cap_dir, ignore_errors=True)

    # ------------------------------------------------------------------
    # F-10 (P2): build-release-remotely.sh rejects anonymous/ID-less rows & contradictory short pages
    # ------------------------------------------------------------------
    def test_f10_remote_dispatch_rejects_anonymous_rows_and_short_page_cutoff(self) -> None:
        src = (ROOT / "scripts" / "build-release-remotely.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"(def _parse_iso_utc.*?)(?=\ndef _normalize_repo_name)", src, re.S)
        self.assertIsNotNone(m_fn)
        fn_src = m_fn.group(1)

        def run_reconcile(payload, *, per_page=100, started_at=""):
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
            old = os.environ.get("FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE")
            os.environ["FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE"] = str(per_page)
            try:
                exec(fn_src, ns)
                return ns["reconcile_pending_dispatch"]("tok123", started_at)
            finally:
                if old is None:
                    os.environ.pop("FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE", None)
                else:
                    os.environ["FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE"] = old

        row_1001 = {"id": 1001, "head_sha": "a" * 40, "display_title": "Release [tok123]", "html_url": "https://example/1001", "created_at": "2026-12-27T12:00:00Z"}
        row_anon = {"head_sha": "a" * 40, "display_title": "Release [tok123]", "html_url": "https://example/anon", "created_at": "2026-12-27T12:00:00Z"}
        row_old = {"id": 2002, "head_sha": "b" * 40, "display_title": "Old", "html_url": "https://example/2002", "created_at": "2026-12-27T10:00:00Z"}

        # 1) Second matching row missing ID -> MUST return transient-error (never found)!
        st1, _, _, _ = run_reconcile({"total_count": 2, "workflow_runs": [row_1001, row_anon]})
        self.assertEqual(st1, "transient-error", "F-10: Missing-ID row must never yield found")

        # 2) Short page (2 rows < per_page=100) with total_count=3 and old timestamp -> MUST return transient-error!
        st2, _, _, _ = run_reconcile(
            {"total_count": 3, "workflow_runs": [row_1001, row_old]},
            per_page=100,
            started_at="2026-12-27T12:00:00Z",
        )
        self.assertEqual(st2, "transient-error", "F-10: Contradictory short page must reject cutoff shortcut")

    # ------------------------------------------------------------------
    # F-11 (P2): update-homebrew-cask.sh rejects failed ls-tree on 100755 base before creating handoff
    # ------------------------------------------------------------------
    def test_f11_homebrew_handoff_rejects_failed_ls_tree_on_100755_base(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f11-") as d:
            tmp = Path(d)
            g_env = _clean_git_env()
            origin = tmp / "origin.git"
            tap = tmp / "tap"
            subprocess.run(["git", "init", "--bare", str(origin)], env=g_env, check=True, capture_output=True)
            subprocess.run(["git", "clone", str(origin), str(tap)], env=g_env, check=True, capture_output=True)
            subprocess.run(["git", "-C", str(tap), "config", "user.email", "t@example.com"], env=g_env, check=True)
            subprocess.run(["git", "-C", str(tap), "config", "user.name", "Test"], env=g_env, check=True)
            subprocess.run(["git", "-C", str(tap), "checkout", "-b", "master"], env=g_env, check=True, capture_output=True)
            (tap / "Casks").mkdir()
            (tap / "Drafts").mkdir()
            cask_p = tap / "Casks" / "flux-markdown.rb"
            off_p = tap / "Drafts" / "flux-markdown-official.rb"
            cask_p.write_text('cask "flux-markdown" do\n  version "1.0.0"\n  sha256 "0000"\nend\n', encoding="utf-8")
            off_p.write_text(
                'cask "flux-markdown" do\n'
                '  version "1.0.0"\n'
                '  sha256 "0000000000000000000000000000000000000000000000000000000000000000"\n'
                '  url "https://github.com/xykong/flux-markdown/releases/download/v#{version}/FluxMarkdown.dmg"\n'
                '  name "FluxMarkdown"\n'
                '  desc "Fast Markdown preview"\n'
                '  homepage "https://github.com/xykong/flux-markdown"\n'
                '  app "FluxMarkdown.app"\n'
                'end\n',
                encoding="utf-8",
            )
            cask_p.chmod(0o755)
            off_p.chmod(0o755)
            subprocess.run(["git", "-C", str(tap), "add", "."], env=g_env, check=True)
            subprocess.run(["git", "-C", str(tap), "commit", "-m", "init 100755"], env=g_env, check=True, capture_output=True)
            subprocess.run(["git", "-C", str(tap), "push", "-u", "origin", "master"], env=g_env, check=True, capture_output=True)

            # Extract and test the strict mode lookup block from scripts/update-homebrew-cask.sh directly!
            hb_src = (ROOT / "scripts" / "update-homebrew-cask.sh").read_text(encoding="utf-8")
            m_strict = re.search(r"python3 - \"\$TAP_DIR\" \"\$base_oid\" \"\$CASK_REL\" <<'PY_STRICT_MODE'\n(.*?)\nPY_STRICT_MODE", hb_src, re.S)
            self.assertIsNotNone(m_strict, "F-11: Missing PY_STRICT_MODE in update-homebrew-cask.sh")
            strict_py = m_strict.group(1)
            base_oid = subprocess.check_output(["git", "-C", str(tap), "rev-parse", "HEAD"], env=g_env, text=True).strip()

            # 1) Healthy git -> returns exact 100755!
            r_ok = subprocess.run(
                [sys.executable, "-c", strict_py, str(tap), base_oid, "Casks/flux-markdown.rb"],
                env=g_env, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stderr)
            self.assertEqual(r_ok.stdout.strip(), "100755")

            # 2) Failing git ls-tree -> exits non-zero (never invents 100644)!
            real_git = shutil.which("git")
            assert real_git is not None
            fake_git_dir = tmp / "fake-git"
            _make_exec(
                fake_git_dir / "git",
                "#!/bin/sh\n"
                'for a in "$@"; do if [ "$a" = "ls-tree" ]; then echo "fatal: mock ls-tree error" >&2; exit 128; fi; done\n'
                f'exec {json.dumps(real_git)} "$@"\n',
            )
            r_fail = subprocess.run(
                [sys.executable, "-c", strict_py, str(tap), base_oid, "Casks/flux-markdown.rb"],
                env=_clean_git_env(PATH=f"{fake_git_dir}:{os.environ.get('PATH', '')}"),
                capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(r_fail.returncode, 0, "F-11: Failing ls-tree must fail closed instead of inventing 100644")
            self.assertEqual(r_fail.stdout.strip(), "")

    # ------------------------------------------------------------------
    # F-12 (P2): CI matrix captures absolute PATH python3 before PATH=/usr/bin:/bin and verifies executables
    # ------------------------------------------------------------------
    def test_f12_ci_matrix_runs_distinct_path_and_apple_python_for_release_publication(self) -> None:
        ci_text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn('path_py_bin="$(command -v python3)"', ci_text)
        self.assertIn('env PATH="/usr/bin:/bin:$PATH" "$path_py_bin"', ci_text)
        self.assertNotIn('env PATH="/usr/bin:/bin:$PATH" python3', ci_text)

        # Verify ci.yml explicitly installs and exposes Python 3.14, and derive expected path from it!
        m_formula = re.search(r"brew install[^\n]*\bpython@(\d+\.\d+)\b", ci_text)
        self.assertIsNotNone(m_formula, "F-12: CI workflow must install explicit Homebrew python@X.Y formula")
        declared_ver = m_formula.group(1)
        self.assertEqual(declared_ver, "3.14", "F-12: CI workflow must install python@3.14 for the advertised 3.14 matrix column")
        self.assertIn(f'$(brew --prefix python@{declared_ver})/libexec/bin', ci_text)

        # Verify PY_MATRIX_GUARD rejects a release-publication path-python3 entry that actually ran apple_py!
        m_mat = re.search(r"PY_MATRIX_GUARD'\n(.*?)\n\s*PY_MATRIX_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_mat)
        mat_code = textwrap.dedent(m_mat.group(1))
        discovered = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.py"))
        declared_path_py = f"/opt/homebrew/bin/python{declared_ver}"
        good_recs = [f"path-python3|full|{s}|{declared_path_py}" for s in discovered] + [
            f"apple-python3|full|{s}|/usr/bin/python3" for s in discovered
        ]
        env_guard = _clean_git_env(
            EXPECTED_PATH_PY_REAL=declared_path_py,
            EXPECTED_APPLE_PY_REAL="/usr/bin/python3",
            EXPECTED_PATH_PY_VER=declared_ver,
            EXPECTED_APPLE_PY_VER="3.9",
        )
        r_ok = subprocess.run([sys.executable, "-c", mat_code, *good_recs], cwd=ROOT, env=env_guard, capture_output=True, text=True)
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

        bad_recs = [
            f"path-python3|full|{s}|{'/usr/bin/python3' if s.endswith('release-publication.test.py') else declared_path_py}"
            for s in discovered
        ] + [f"apple-python3|full|{s}|/usr/bin/python3" for s in discovered]
        r_bad = subprocess.run([sys.executable, "-c", mat_code, *bad_recs], cwd=ROOT, env=env_guard, capture_output=True, text=True)
        self.assertNotEqual(r_bad.returncode, 0, "F-12: Matrix guard must fail if path-python3 actually executed Apple Python")

    # ------------------------------------------------------------------
    # F-13 (P2): label-merged-pr.yml excludes unquoted revert clauses & parenthesized revert titles
    # ------------------------------------------------------------------
    def test_f13_label_merged_pr_excludes_unquoted_and_parenthesized_reverts(self) -> None:
        wf = (ROOT / ".github" / "workflows" / "label-merged-pr.yml").read_text(encoding="utf-8")
        m_js = re.search(r"script:\s*\|\n(.*)", wf, re.S)
        self.assertIsNotNone(m_js)
        script_body = textwrap.dedent(m_js.group(1))
        probe = f"""
const assert = require('node:assert/strict');
const AsyncFunction = Object.getPrototypeOf(async function(){{}}).constructor;
const fn = new AsyncFunction('github', 'context', 'core', {json.dumps(script_body)});
async function runBody(body, title = 'PR') {{
  const labeled = [];
  const github = {{
    rest: {{
      issues: {{
        get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
        addLabels: async ({{ issue_number }}) => {{ labeled.push(issue_number); }},
      }},
    }},
  }};
  const context = {{
    repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
    payload: {{
      repository: {{ default_branch: 'master' }},
      pull_request: {{ number: 1, merged: true, base: {{ ref: 'master' }}, title, body }},
    }},
  }};
  const core = {{ setFailed: (m) => {{ throw new Error(m); }} }};
  await fn(github, context, core);
  return labeled.sort((a, b) => a - b);
}}
(async () => {{
  assert.deepEqual(await runBody('This change reverts the patch that fixes #42.'), []);
  assert.deepEqual(await runBody('Reverts commit abc123 (Fixes #42).'), []);
  assert.deepEqual(await runBody('Reverts commit abc123 (Fixes #42), but resolves #43.'), [43]);
  assert.deepEqual(await runBody('This change reverts the patch that fixes #42, but resolves #43.'), [43]);
  assert.deepEqual(await runBody('Does not fix #42, but resolves #43.'), [43]);
  assert.deepEqual(await runBody('Revert "Fixes #12" and fixes #14'), [14]);
  console.log('OK');
}})().catch(e => {{ console.error(e); process.exit(1); }});
"""
        r = subprocess.run(["node", "-e", probe], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f"F-13 failed:\n{r.stdout}\n{r.stderr}")

    # ------------------------------------------------------------------
    # F-14 (P2): Feishu watch partial comment digest migration never queues duplicate edit
    # ------------------------------------------------------------------
    def test_f14_feishu_watch_partial_migration_preserves_unmigrated_legacy_comment_versions(self) -> None:
        watch_js = (ROOT / "scripts" / "feishu-upstream-watch.cjs").resolve()
        probe = f"""
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const mod = require({json.dumps(str(watch_js))});
function legacyV1(c) {{
  return crypto.createHash('sha256').update(JSON.stringify([c.user.login, c.body, c.html_url]), 'utf8').digest('hex');
}}
const issue = {{
  number: 5412, title: 'Sub', state: 'open', labels: [], draft: false, merged: false,
  html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  updated_at: '2026-12-27T00:05:00Z',
}};
const c1 = {{ id: 1, updated_at: '2026-12-27T00:05:00Z', body: 'First', user: {{ login: 'alice' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-1' }};
const c2 = {{ id: 2, updated_at: '2026-12-27T00:05:00Z', body: 'Second', user: {{ login: 'bob' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-2' }};
const c2Stale = {{ ...c2, updated_at: '2026-12-27T00:03:00Z', body: 'Older' }};

let saved = null;
const save = () => {{ saved = JSON.parse(JSON.stringify(state)); }};
const state = {{
  version: 1,
  generation: 5,
  metadata: JSON.stringify([issue.title, issue.state, null, []]),
  comments: {{ '1': '2026-12-27T00:05:00Z', '2': '2026-12-27T00:05:00Z' }},
  commentDigests: {{ '1': legacyV1(c1), '2': legacyV1(c2) }},
}};

// Poll 1: comment 1 matches at 00:05Z, comment 2 is stale (00:03Z) -> migrate comment 1 ONLY, do NOT promote global v2!
const r1 = mod.prepareNextDelivery(state, issue, [c1, c2Stale], save, {{
  authoritativeGeneration: {{ known: true, maxGeneration: 5, latestCreatedAt: '2026-12-27T00:00:00Z', latestExpiresAt: '2027-03-01T00:00:00Z' }},
}});
assert.equal(r1.status, 'migrated-digests');
assert.notEqual(state.commentDigestVersion, 2, 'Global commentDigestVersion must NOT become 2 while comment 2 is still v1');

// Poll 2: original 00:05Z snapshot returns unchanged -> migrate comment 2 cleanly, ZERO duplicate edit, NOW promote global v2!
const r2 = mod.prepareNextDelivery(state, issue, [c1, c2], save, {{
  authoritativeGeneration: {{ known: true, maxGeneration: state.generation, latestCreatedAt: '2026-12-27T00:00:00Z', latestExpiresAt: '2027-03-01T00:00:00Z' }},
}});
assert.equal(r2.status, 'migrated-digests', 'Unchanged comment 2 must migrate instead of queueing comment_edited');
assert.equal(state.commentDigestVersion, 2, 'Global commentDigestVersion promotes to 2 once all retained comments migrated');

// Poll 3: genuine same-second edit on comment 2 -> MUST queue comment_edited!
const c2Edited = {{ ...c2, body: 'Second edited' }};
const r3 = mod.prepareNextDelivery(state, issue, [c1, c2Edited], save, {{
  authoritativeGeneration: {{ known: true, maxGeneration: state.generation, latestCreatedAt: '2026-12-27T00:00:00Z', latestExpiresAt: '2027-03-01T00:00:00Z' }},
}});
assert.equal(r3.status, 'pending-prepared');
assert.equal(state.pending.eventKind, 'comment_edited');
assert.equal(state.pending.nextState.commentId, '2');
console.log('OK');
"""
        r = subprocess.run(["node", "-e", probe], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f"F-14 failed:\n{r.stdout}\n{r.stderr}")

    # ------------------------------------------------------------------
    # F-15 (P2) & F-26 (P3): verify_truncation.sh lexical ticks validation + forced-cleanup / deadline check
    # ------------------------------------------------------------------
    def test_f15_and_f26_verify_truncation_ticks_overflow_and_lingering_worker(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f15-26-") as d:
            tmp = Path(d)
            big_md = tmp / "big.md"
            big_md.write_bytes(b"# Big\n" + (b"x" * 2_200_000))
            launch_log = tmp / "launched.log"
            fake_log = _make_exec(tmp / "fake-log", f"#!/bin/sh\necho log >> {json.dumps(str(launch_log))}\nexit 0\n")
            fake_ql = _make_exec(tmp / "fake-ql", f"#!/bin/sh\necho ql >> {json.dumps(str(launch_log))}\nexit 0\n")

            # F-26: 3601 and 2^64 MUST exit 2 BEFORE launching any helper!
            for bad_ticks in ("3601", "18446744073709551616", "0", "99999"):
                r_bad = subprocess.run(
                    ["/bin/bash", str(ROOT / "scripts" / "verify_truncation.sh"), str(big_md)],
                    env=_clean_git_env(
                        FLUX_LOG_WAIT_TICKS=bad_ticks,
                        FLUX_LOG_BIN=str(fake_log),
                        FLUX_QLMANAGE_BIN=str(fake_ql),
                    ),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r_bad.returncode, 2, f"F-26: ticks={bad_ticks} must exit 2")
                self.assertFalse(launch_log.exists(), f"F-26: ticks={bad_ticks} must not launch helpers")

            # F-15: Zero-exit qlmanage leader leaving a lingering TERM-ignoring descendant MUST fail (rc=126)!
            ql_linger = _make_exec(
                tmp / "ql-linger",
                f"#!{sys.executable}\n"
                "import os, signal, subprocess, sys\n"
                f"subprocess.Popen([{json.dumps(sys.executable)}, '-c', 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'])\n"
                "raise SystemExit(0)\n",
            )
            log_ok = _make_exec(
                tmp / "log-ok",
                "#!/bin/sh\nsleep 4\nexit 0\n",
            )
            r_linger = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts" / "verify_truncation.sh"), str(big_md)],
                env=_clean_git_env(
                    FLUX_LOG_BIN=str(log_ok),
                    FLUX_QLMANAGE_BIN=str(ql_linger),
                    FLUX_TRUNCATION_PREVIEW_WAIT="1",
                    FLUX_TRUNCATION_QL_MAX_LIFE="5",
                    FLUX_TRUNCATION_LOG_MAX_LIFE="10",
                    FLUX_LOG_WAIT_TICKS="50",
                ),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_linger.returncode, 126, f"F-15: Lingering worker requiring forced cleanup must exit 126:\n{r_linger.stdout}\n{r_linger.stderr}")

            # F-15 Part 2: Leader exiting immediately AFTER deadline (within 20ms poll window) -> must exit 124!
            ql_late = _make_exec(
                tmp / "ql-late",
                f"#!{sys.executable}\nimport time; time.sleep(0.35); raise SystemExit(0)\n",
            )
            r_late = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts" / "verify_truncation.sh"), str(big_md)],
                env=_clean_git_env(
                    FLUX_LOG_BIN=str(log_ok),
                    FLUX_QLMANAGE_BIN=str(ql_late),
                    FLUX_TRUNCATION_PREVIEW_WAIT="1",
                    FLUX_TRUNCATION_QL_MAX_LIFE="0.25",
                    FLUX_TRUNCATION_LOG_MAX_LIFE="10",
                    FLUX_LOG_WAIT_TICKS="50",
                ),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r_late.returncode, 124, f"F-15: Late natural exit past deadline must exit 124:\n{r_late.stdout}\n{r_late.stderr}")

    # ------------------------------------------------------------------
    # F-17 (P2) & F-18 (P2): Watchdogs exit 124 on full undrained stderr pipe; SVG validator checks visible tree
    # ------------------------------------------------------------------
    def test_f17_and_f18_probe_watchdogs_nonblocking_stderr_and_svg_visibility(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f17-18-") as d:
            tmp = Path(d)
            # Compile all 3 native Swift probes once into tmp
            p_main = tmp / "math-main"
            p_sep = tmp / "math-sep"
            p_integ = tmp / "renderer-integ"
            subprocess.run(
                ["swiftc", str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                 str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                 str(ROOT / "scripts/research/issue64-math/main.swift"), "-o", str(p_main)],
                check=True, capture_output=True, text=True, timeout=120,
            )
            subprocess.run(
                ["swiftc", str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                 str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                 str(ROOT / "scripts/research/issue64-math/separate-call-probe.swift"), "-o", str(p_sep)],
                check=True, capture_output=True, text=True, timeout=120,
            )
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

            # F-17 & R44 F-30: Create an anonymous pipe filled completely to capacity (never drained!)
            # and attach as stderr, running every probe inside ScopedProcessGroup so timeouts kill & reap!
            def run_with_full_stderr(argv: list[str], env_extra: dict[str, str]) -> int:
                r_fd, w_fd = os.pipe()
                try:
                    os.set_blocking(w_fd, False)
                    chunk = b"X" * 4096
                    while True:
                        try:
                            os.write(w_fd, chunk)
                        except BlockingIOError:
                            break
                    os.set_blocking(w_fd, True)
                    with ql_test_isolation.ScopedProcessGroup() as spg:
                        proc = spg.popen(
                            argv,
                            stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL,
                            stderr=w_fd,
                            env=_clean_git_env(**env_extra),
                        )
                        os.close(w_fd)
                        w_fd = -1
                        return proc.wait(timeout=8.0)
                finally:
                    if w_fd >= 0:
                        os.close(w_fd)
                    os.close(r_fd)

            # Create a FIFO workload so math probes block on read until watchdog fires at 0.25s!
            fifo_path = tmp / "stall.fifo"
            os.mkfifo(fifo_path)
            # Keep dummy writer open on FIFO so open() doesn't EOF immediately; actually O_RDONLY blocks until writer opens!
            src_dummy = tmp / "src.json"
            src_dummy.write_text("[]", encoding="utf-8")
            bundle_dir = tmp / "bundle"
            bundle_dir.mkdir()

            # main.swift and separate-call-probe.swift: pass blocked FIFO as script path & 0.25s timeout!
            rc_main = run_with_full_stderr([str(p_main), "flux-math://local/index.html", str(bundle_dir), str(fifo_path), str(src_dummy), "0.25"], {})
            self.assertEqual(rc_main, 124, "F-17: issue64-math/main.swift must exit 124 even with full undrained stderr pipe")

            rc_sep = run_with_full_stderr([str(p_sep), "flux-math://local/index.html", str(bundle_dir), str(fifo_path), str(src_dummy), "0.25"], {})
            self.assertEqual(rc_sep, 124, "F-17: separate-call-probe.swift must exit 124 even with full undrained stderr pipe")

            # RendererIntegration: point dist at empty dir (never sends ready) + 0.35s timeout + full stderr pipe!
            dist_empty = tmp / "empty-dist"
            dist_empty.mkdir()
            (dist_empty / "index.html").write_text("<html><body></body></html>", encoding="utf-8")
            probe_out = tmp / "probe-out"
            probe_out.mkdir()
            rc_integ = run_with_full_stderr(
                [str(p_integ), str(dist_empty), str(probe_out)],
                {"FLUX_WEBKIT_TIMEOUT_SECONDS": "0.35", "FLUX_WEBKIT_ALLOW_NETWORK": "1"},
            )
            self.assertEqual(rc_integ, 124, "F-17: RendererIntegration must exit 124 even with full undrained stderr pipe")

            # F-18: SVG visibility verification!
            png_bytes = _make_two_color_png(80, 40)
            copy_png = tmp / "copy.png"
            exp_png = tmp / "exp.png"
            copy_png.write_bytes(png_bytes)
            exp_png.write_bytes(png_bytes)

            svg_cases = [
                ("defs-only", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><defs><text>Standalone diagram</text><text>Native PNG and SVG</text></defs></svg>', False),
                ("hidden-display-none", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><g style="display: none"><rect width="100" height="40"/><text>Standalone diagram</text><text>Native PNG and SVG</text></g></svg>', False),
                ("hidden-visibility", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><g visibility="hidden"><rect width="100" height="40"/><text>Standalone diagram</text><text>Native PNG and SVG</text></g></svg>', False),
                ("hidden-opacity-zero", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><g opacity="0"><rect width="100" height="40"/><text>Standalone diagram</text><text>Native PNG and SVG</text></g></svg>', False),
                ("visible-use-ref", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><defs><g id="diag"><rect width="100" height="40"/><text>Standalone diagram</text><text>Native PNG and SVG</text></g></defs><use href="#diag"/></svg>', True),
                ("visible-mermaid-style", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60"><g><path d="M0 0 L10 10"/><foreignObject width="100" height="40"><div><span>Standalone diagram</span><span>Native PNG and SVG</span></div></foreignObject></g></svg>', True),
            ]
            for label, svg_xml, expect_ok in svg_cases:
                svg_p = tmp / f"{label}.svg"
                svg_p.write_text(svg_xml, encoding="utf-8")
                rv = subprocess.run(
                    [str(p_integ), "--verify-diagram-artifacts", str(copy_png), str(exp_png), str(svg_p), "60", "30", "Standalone diagram", "Native PNG and SVG"],
                    capture_output=True, text=True, timeout=10,
                )
                if expect_ok:
                    self.assertEqual(rv.returncode, 0, f"F-18 ({label}) should pass:\n{rv.stderr}")
                else:
                    self.assertNotEqual(rv.returncode, 0, f"F-18 ({label}) must fail")

    # ------------------------------------------------------------------
    # F-19 (P2): bench.mjs propagates page/browser cleanup failures and withholds latest report
    # ------------------------------------------------------------------
    def test_f19_js_bench_propagates_page_and_browser_cleanup_failures(self) -> None:
        bench_mjs = (ROOT / "benchmark" / "js-bench" / "bench.mjs").resolve()
        with tempfile.TemporaryDirectory(prefix="flux-r43-f19-") as d:
            fx = Path(d) / "sample.md"
            fx.write_text("# Hello\n", encoding="utf-8")
            probe = f"""
import assert from 'node:assert/strict';
import {{ pathToFileURL }} from 'node:url';
const mod = await import(pathToFileURL({json.dumps(str(bench_mjs))}).href);

const fakeSample = {{
  render_status: 'completed',
  generation_advanced: true,
  completed_signal: true,
  has_expected_content: true,
  t_js_total_ms: 5,
  t_md_render_ms: 2,
  t_dom_ms: 1,
  t_mermaid_ms: 0,
  mermaid_count: 0,
  html_length: 100,
}};
function makeBrowser(pageCloseFactory, browserCloseFactory) {{
  let newPageCount = 0;
  return {{
    getNewPageCount: () => newPageCount,
    newPage: async () => {{
      newPageCount += 1;
      return {{
        goto: async () => {{}},
        waitForFunction: async () => {{}},
        waitForTimeout: async () => {{}},
        evaluate: async (fn) => (String(fn).includes('__benchmarkInstrumented') ? true : fakeSample),
        close: pageCloseFactory,
      }};
    }},
    close: browserCloseFactory,
  }};
}}

// 1) Rejecting page.close() -> MUST reject immediately and skip remaining samples!
const b1 = makeBrowser(() => Promise.reject(new Error('boom-page')), async () => {{}});
await assert.rejects(
  mod.benchmarkFixture(b1, 'http://127.0.0.1:1', {json.dumps(str(fx))}, 'sample.md', {{
    coldWarmupRuns: 1, coldBenchRuns: 2, warmupRuns: 1, benchRuns: 1, closeTimeoutMs: 80,
  }}),
  (e) => e.code === 'BENCH_PAGE_CLEANUP_FAILED'
);
assert.equal(b1.getNewPageCount(), 1, 'Later cold/warm pages must be skipped after page cleanup rejection');

// 2) Never-settling page.close() -> MUST reject with BENCH_PAGE_CLEANUP_TIMEOUT!
const b2 = makeBrowser(() => new Promise(() => {{}}), async () => {{}});
await assert.rejects(
  mod.benchmarkFixture(b2, 'http://127.0.0.1:1', {json.dumps(str(fx))}, 'sample.md', {{
    coldWarmupRuns: 1, coldBenchRuns: 1, warmupRuns: 0, benchRuns: 1, closeTimeoutMs: 60,
  }}),
  (e) => e.code === 'BENCH_PAGE_CLEANUP_TIMEOUT'
);
assert.equal(b2.getNewPageCount(), 1);

// 3) Rejecting & hanging browser.close() -> runFixturesWithBrowserCleanup rejects BEFORE publish and closes server!
let serverClosed1 = false;
const b3 = makeBrowser(async () => {{}}, () => Promise.reject(new Error('boom-browser')));
await assert.rejects(
  mod.runFixturesWithBrowserCleanup(b3, {{ close: () => {{ serverClosed1 = true; }} }}, 'http://127.0.0.1:1', [{{ name: 'sample.md', path: {json.dumps(str(fx))} }}], {{
    coldWarmupRuns: 0, coldBenchRuns: 1, warmupRuns: 0, benchRuns: 1, browserCloseTimeoutMs: 80,
  }}),
  (e) => e.code === 'BENCH_BROWSER_CLEANUP_FAILED'
);
assert.equal(serverClosed1, true);

let serverClosed2 = false;
const b4 = makeBrowser(async () => {{}}, () => new Promise(() => {{}}));
await assert.rejects(
  mod.runFixturesWithBrowserCleanup(b4, {{ close: () => {{ serverClosed2 = true; }} }}, 'http://127.0.0.1:1', [{{ name: 'sample.md', path: {json.dumps(str(fx))} }}], {{
    coldWarmupRuns: 0, coldBenchRuns: 1, warmupRuns: 0, benchRuns: 1, browserCloseTimeoutMs: 60,
  }}),
  (e) => e.code === 'BENCH_BROWSER_CLEANUP_TIMEOUT'
);
assert.equal(serverClosed2, true);
console.log('OK');
"""
            r = subprocess.run(["node", "--input-type=module", "-e", probe], capture_output=True, text=True, timeout=20)
            self.assertEqual(r.returncode, 0, f"F-19 failed:\n{r.stdout}\n{r.stderr}")

    # ------------------------------------------------------------------
    # F-20 (P2) & F-21 (P2): compare.js checks pseudo-element visibility & freezes elapsed before inspectFonts
    # ------------------------------------------------------------------
    def test_f20_and_f21_compare_js_pseudo_visibility_and_clean_typesetting_timing(self) -> None:
        compare_js = (ROOT / "scripts" / "research" / "issue64-math" / "compare.js").read_text(encoding="utf-8")
        # Extract everything up to `const firstRender=await render(cases);`
        body_prefix = compare_js.split("const firstRender=await render(cases);")[0]
        body_prefix = body_prefix.replace("await MathJax.startup.promise;", "")
        body_prefix = body_prefix.replace("const startupMs=performance.now();", "")
        body_prefix = body_prefix.replace("const cases=JSON.parse(source),root=document.getElementById('root'),engine=MathJax.config.startup.output;", "")

        probe = f"""
const assert = require('node:assert/strict');
let nowVal = 0;
let inspectCostPerStyleCall = 0;
const performance = {{ now: () => nowVal }};

function makeHarness(pseudoStyle) {{
  let node = {{
    nodeType: 1, parentElement: null, children: [], childNodes: [],
    closest: () => null,
    getBoundingClientRect: () => ({{ width: 12, height: 12 }}),
  }};
  const root = {{
    nodeType: 1, parentElement: null,
    replaceChildren: () => {{}},
    append: () => {{}},
    getBoundingClientRect: () => ({{ width: 100, height: 40 }}),
    querySelectorAll: (sel) => {{
      if (sel === 'mjx-container, mjx-container *') return [node];
      if (sel === 'mjx-container' || sel === 'mjx-assistive-mml math') return [node];
      return [];
    }},
  }};
  const document = {{
    createElement: () => ({{ id: '', textContent: '', innerHTML: '' }}),
    fonts: [{{ family: 'MJX-A', status: 'loaded' }}],
  }};
  document.fonts.ready = Promise.resolve();
  const getComputedStyle = (_el, pseudo) => {{
    nowVal += inspectCostPerStyleCall;
    if (pseudo === '::before') return pseudoStyle;
    if (pseudo === '::after') return {{ content: 'none', display: 'inline', visibility: 'visible', opacity: '1' }};
    return {{ display: 'inline-block', visibility: 'visible', opacity: '1', fontFamily: 'MJX-A' }};
  }};
  const MathJax = {{
    typesetClear: () => {{}},
    texReset: () => {{}},
    typesetPromise: async () => {{ nowVal += 4; }},
  }};
  const engine = 'chtml';
  const AsyncFn = Object.getPrototypeOf(async function(){{}}).constructor;
  const loader = new AsyncFn('performance', 'root', 'document', 'getComputedStyle', 'MathJax', 'engine', {json.dumps(body_prefix)} + '\\nreturn {{ inspectFonts, render }};');
  return loader(performance, root, document, getComputedStyle, MathJax, engine);
}}

(async () => {{
  // F-20: hidden pseudo-elements must NOT credit MJX-A!
  for (const hiddenPseudo of [
    {{ content: '"x"', fontFamily: 'MJX-A', display: 'none', visibility: 'visible', opacity: '1' }},
    {{ content: '"x"', fontFamily: 'MJX-A', display: 'inline', visibility: 'hidden', opacity: '1' }},
    {{ content: '"x"', fontFamily: 'MJX-A', display: 'inline', visibility: 'collapse', opacity: '1' }},
    {{ content: '"x"', fontFamily: 'MJX-A', display: 'inline', visibility: 'visible', opacity: '0' }},
  ]) {{
    const h = await makeHarness(hiddenPseudo);
    assert.throws(() => h.inspectFonts({{
      querySelectorAll: () => [{{ nodeType: 1, parentElement: null, children: [], childNodes: [], closest: () => null, getBoundingClientRect: () => ({{ width: 10, height: 10 }}) }}],
    }}), /zero expected math font/);
  }}

  // F-20 control + F-21: visible pseudo passes, and varying inspectFonts style cost from 0ms to 3ms leaves elapsed == 4ms!
  const visPseudo = {{ content: '"x"', fontFamily: 'MJX-A', display: 'inline', visibility: 'visible', opacity: '1' }};
  nowVal = 0; inspectCostPerStyleCall = 0;
  const h0 = await makeHarness(visPseudo);
  const r0 = await h0.render([{{ id: 'a', tex: 'x', display: false }}]);
  assert.equal(r0.elapsed, 4);
  assert.deepEqual(r0.usedFontFamilies, ['mjx-a']);

  nowVal = 0; inspectCostPerStyleCall = 3;
  const h3 = await makeHarness(visPseudo);
  const r3 = await h3.render([{{ id: 'a', tex: 'x', display: false }}]);
  assert.equal(r3.elapsed, 4, 'F-21: inspectFonts style cost must NOT inflate typesetting elapsed time');
  assert.ok(r3.inspectionMs > 0, 'F-21: inspectionMs should report inspection cost separately');
  console.log('OK');
}})().catch(e => {{ console.error(e); process.exit(1); }});
"""
        r = subprocess.run(["node", "-e", probe], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, f"F-20/F-21 failed:\n{r.stdout}\n{r.stderr}")

    # ------------------------------------------------------------------
    # F-22 (P3): Staging cleanup removes owned interrupted temp files while preserving symlinks & unrelated files
    # ------------------------------------------------------------------
    def test_f22_staging_cleanup_removes_owned_temp_files_and_preserves_symlinks_and_unrelated(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f22-") as d:
            tmp = Path(d)
            # 1) Dev installer cleanup_verified_dev_stage_dir: allows regular owned editor-state-before.json.tmp.<pid>, rejects symlink & unknown!
            dev_src = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
            m_dev = re.search(r"python3 - \"\$sdir\".*?<<'PY_DEV_STAGE_CLEAN'\n(.*?)\nPY_DEV_STAGE_CLEAN", dev_src, re.S)
            self.assertIsNotNone(m_dev)
            dev_clean_py = m_dev.group(1)

            sd1 = tmp / ".flux-dev-install.ok"
            sd1.mkdir()
            (sd1 / "editor-state-before.json.tmp.98765").write_text("{}", encoding="utf-8")
            st1 = os.lstat(sd1)
            r_dev_ok = subprocess.run(
                [sys.executable, "-c", dev_clean_py, str(sd1), f"{st1.st_dev}:{st1.st_ino}", str(tmp / "Target.app"), str(os.getuid()), "", "", "0"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_dev_ok.returncode, 0, r_dev_ok.stderr)
            self.assertFalse(sd1.exists())

            sd2 = tmp / ".flux-dev-install.symlink"
            sd2.mkdir()
            ext_file = tmp / "keep-me.txt"
            ext_file.write_text("keep", encoding="utf-8")
            (sd2 / "editor-state-before.json.tmp.98765").symlink_to(ext_file)
            st2 = os.lstat(sd2)
            r_dev_sym = subprocess.run(
                [sys.executable, "-c", dev_clean_py, str(sd2), f"{st2.st_dev}:{st2.st_ino}", str(tmp / "Target.app"), str(os.getuid()), "", "", "0"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_dev_sym.returncode, 2)
            self.assertTrue(sd2.exists())

            # 2) Vendor installer cleanup_verified_vendor_stage_dir: allows regular owned ql-changes.json.elec.tmp.<pid>, rejects symlink & unrelated!
            ven_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
            m_ven = re.search(
                r"cleanup_verified_vendor_stage_dir\(\) \{\n.*?\n    /usr/bin/perl -MFcntl=:flock -MFile::Basename -MFile::Path=remove_tree -MCwd=abs_path -e '\n(.*?)\n    ' --",
                ven_src,
                re.S,
            )
            self.assertIsNotNone(m_ven)
            ven_clean_pl = m_ven.group(1)

            sv1 = tmp / ".flux-install.ok"
            sv1.mkdir()
            (sv1 / "ql-changes.json.elec.tmp.54321").write_text("{}", encoding="utf-8")
            stv1 = os.lstat(sv1)
            r_ven_ok = subprocess.run(
                ["/usr/bin/perl", "-MFcntl=:flock", "-MFile::Basename", "-MFile::Path=remove_tree", "-MCwd=abs_path", "-e", ven_clean_pl,
                 "--", str(sv1), f"{stv1.st_dev}:{stv1.st_ino}", str(tmp / "Target.app"), str(os.getuid()), "", "", "0"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_ven_ok.returncode, 0, r_ven_ok.stderr)
            self.assertFalse(sv1.exists())

            sv2 = tmp / ".flux-install.unrel"
            sv2.mkdir()
            (sv2 / "ql-changes.json.elec.tmp.54321").write_text("{}", encoding="utf-8")
            (sv2 / "user-notes.txt").write_text("preserve", encoding="utf-8")
            stv2 = os.lstat(sv2)
            r_ven_unrel = subprocess.run(
                ["/usr/bin/perl", "-MFcntl=:flock", "-MFile::Basename", "-MFile::Path=remove_tree", "-MCwd=abs_path", "-e", ven_clean_pl,
                 "--", str(sv2), f"{stv2.st_dev}:{stv2.st_ino}", str(tmp / "Target.app"), str(os.getuid()), "", "", "0"],
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(r_ven_unrel.returncode, 2)
            self.assertTrue((sv2 / "user-notes.txt").exists())

    # ------------------------------------------------------------------
    # F-23 (P3): test-install-signing.sh strips FLUX_EDITOR_RECONCILE_BIN and FLUX_SET_DEFAULT_EDITOR
    # ------------------------------------------------------------------
    def test_f23_test_install_signing_ignores_caller_editor_env_overrides(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f23-") as d:
            tmp = Path(d)
            sentinel_log = tmp / "sentinel-called.log"
            sentinel_bin = _make_exec(
                tmp / "sentinel-editor.sh",
                f"#!/bin/sh\necho CALLED >> {json.dumps(str(sentinel_log))}\nexit 1\n",
            )
            for set_def in ("0", "1"):
                r = subprocess.run(
                    ["/bin/bash", str(ROOT / "scripts" / "test-install-signing.sh")],
                    cwd=str(ROOT),
                    env=_clean_git_env(
                        FLUX_EDITOR_RECONCILE_BIN=str(sentinel_bin),
                        FLUX_SET_DEFAULT_EDITOR=set_def,
                    ),
                    capture_output=True, text=True, timeout=45,
                )
                self.assertEqual(r.returncode, 0, f"F-23 (FLUX_SET_DEFAULT_EDITOR={set_def}) failed:\n{r.stdout}\n{r.stderr}")
                self.assertFalse(sentinel_log.exists(), f"F-23: sentinel editor binary must NEVER be called (set_def={set_def})")

    # ------------------------------------------------------------------
    # F-25 (P3): verify-release-correction.py rejects empty or whitespace-only appcast description
    # ------------------------------------------------------------------
    def test_f25_verify_appcast_invariance_rejects_blank_and_whitespace_description(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r43-f25-") as d:
            tmp = Path(d)
            orig = (ROOT / "appcast.xml").read_text(encoding="utf-8")
            m_ver = re.search(r"<sparkle:shortVersionString>([^<]+)</sparkle:shortVersionString>", orig)
            self.assertIsNotNone(m_ver)
            target_ver = m_ver.group(1)

            before_p = tmp / "before.xml"
            before_p.write_text(orig, encoding="utf-8")

            def replace_first_item_desc(xml_text: str, replacement: str) -> str:
                item_idx = xml_text.index("<item>")
                return xml_text[:item_idx] + re.sub(r"<description>.*?</description>", replacement, xml_text[item_idx:], count=1, flags=re.S)

            # 1) Empty <description></description> -> MUST FAIL!
            empty_xml = replace_first_item_desc(orig, "<description></description>")
            empty_p = tmp / "empty.xml"
            empty_p.write_text(empty_xml, encoding="utf-8")
            r_empty = subprocess.run(
                [sys.executable, str(ROOT / "scripts" / "verify-release-correction.py"),
                 "verify-appcast-invariance", "--before", str(before_p), "--after", str(empty_p), "--version", target_ver],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_empty.returncode, 0, "F-25: Empty <description> must be rejected")

            # 2) Whitespace-only <description>   \n  </description> -> MUST FAIL!
            ws_xml = replace_first_item_desc(orig, "<description>   \n  </description>")
            ws_p = tmp / "ws.xml"
            ws_p.write_text(ws_xml, encoding="utf-8")
            r_ws = subprocess.run(
                [sys.executable, str(ROOT / "scripts" / "verify-release-correction.py"),
                 "verify-appcast-invariance", "--before", str(before_p), "--after", str(ws_p), "--version", target_ver],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_ws.returncode, 0, "F-25: Whitespace-only <description> must be rejected")

            # 3) Valid non-empty HTML credit correction -> MUST PASS!
            valid_xml = replace_first_item_desc(orig, "<description><![CDATA[<h3>Updated</h3><p>Reported by @example (#123)</p>]]></description>")
            valid_p = tmp / "valid.xml"
            valid_p.write_text(valid_xml, encoding="utf-8")
            r_valid = subprocess.run(
                [sys.executable, str(ROOT / "scripts" / "verify-release-correction.py"),
                 "verify-appcast-invariance", "--before", str(before_p), "--after", str(valid_p), "--version", target_ver],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_valid.returncode, 0, f"F-25: Valid HTML credit correction should pass:\n{r_valid.stderr}")


if __name__ == "__main__":
    unittest.main()
