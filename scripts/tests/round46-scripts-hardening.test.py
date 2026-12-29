#!/usr/bin/env python3
"""Isolated regression tests for Wave 4 (Build, Scripts, CI, Benchmarks & Tests findings F-01..F-37)."""
from __future__ import annotations

import fcntl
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
import textwrap
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/tests"))
import ql_test_isolation  # noqa: E402

_SUITE_QL_ISO = ql_test_isolation.create_suite_ql_isolation_dir("flux-r46-ql-")


def _clean_git_env(**extra: str) -> dict[str, str]:
    env = ql_test_isolation.apply_ql_test_isolation(os.environ, _SUITE_QL_ISO, overrides=extra or None)
    for k in (
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    ):
        env.pop(k, None)
    if extra:
        env.update(extra)
    return env


def _git(repo: Path, *args: str, extra_env: dict[str, str] | None = None) -> str:
    env = _clean_git_env(**(extra_env or {}))
    r = subprocess.run(["git", *args], cwd=repo, env=env, capture_output=True, text=True, check=True)
    return r.stdout.strip()


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _make_disposable_app(
    path: Path,
    *,
    bundle_id: str = "com.xykong.Markdown",
    marker: str = "app-marker",
    with_nested: bool = True,
    exe_body: str | None = None,
) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    contents = path / "Contents"
    macos = contents / "MacOS"
    res = contents / "Resources"
    macos.mkdir(parents=True, exist_ok=True)
    res.mkdir(parents=True, exist_ok=True)
    (contents / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": bundle_id,
                "CFBundleExecutable": "FluxMarkdown",
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "3",
                "CFBundlePackageType": "APPL",
            }
        )
    )
    exe = macos / "FluxMarkdown"
    exe.write_text(
        exe_body
        or "#!/bin/bash\nif [ \"$1\" = \"--default-md-roles\" ]; then echo '{\"format\":\"role-handlers\",\"schemaVersion\":1,\"roles\":{}}'; exit 0; fi\nif [ \"$1\" = \"--default-md-state\" ]; then echo '{}'; exit 0; fi\nexit 0\n",
        encoding="utf-8",
    )
    exe.chmod(0o755)
    (res / "marker").write_text(marker, encoding="utf-8")
    if with_nested:
        appex = contents / "PlugIns/MarkdownPreview.appex/Contents"
        (appex / "MacOS").mkdir(parents=True, exist_ok=True)
        (appex / "Info.plist").write_bytes(
            plistlib.dumps(
                {
                    "CFBundleIdentifier": "com.xykong.Markdown.QuickLook",
                    "CFBundleExecutable": "MarkdownPreview",
                    "CFBundleShortVersionString": "1.2.3",
                    "CFBundleVersion": "3",
                    "CFBundlePackageType": "XPC!",
                }
            )
        )
        (appex / "MacOS/MarkdownPreview").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
        (appex / "MacOS/MarkdownPreview").chmod(0o755)
        xpc = appex / "XPCServices/FluxMarkdownSearchLauncher.xpc/Contents"
        (xpc / "MacOS").mkdir(parents=True, exist_ok=True)
        (xpc / "Info.plist").write_bytes(
            plistlib.dumps(
                {
                    "CFBundleIdentifier": "com.xykong.Markdown.SearchLauncher",
                    "CFBundleExecutable": "FluxMarkdownSearchLauncher",
                    "CFBundleShortVersionString": "1.2.3",
                    "CFBundleVersion": "3",
                    "CFBundlePackageType": "XPC!",
                }
            )
        )
        (xpc / "MacOS/FluxMarkdownSearchLauncher").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
        (xpc / "MacOS/FluxMarkdownSearchLauncher").chmod(0o755)
        subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(path)], check=True, capture_output=True)
    return path


def _make_stateful_role_helper_body(roles_file: Path, calls_log: Path) -> str:
    return (
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "from pathlib import Path\n"
        f"ROLES_FILE = Path({str(roles_file)!r})\n"
        f"CALLS_LOG = Path({str(calls_log)!r})\n"
        "args = sys.argv[1:]\n"
        "if '--register-only' in args:\n"
        "    tok = os.environ.get('FLUX_REGISTER_ONLY_ACK_TOKEN', '')\n"
        "    if tok: print(f'flux_register_only_ack={tok}')\n"
        "    raise SystemExit(0)\n"
        "if '--default-md-roles' in args:\n"
        "    roles = json.loads(ROLES_FILE.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({'schemaVersion': 1, 'format': 'role-handlers', 'roles': roles}))\n"
        "    raise SystemExit(0)\n"
        "if '--default-md-state' in args:\n"
        "    roles = json.loads(ROLES_FILE.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({uti: rm.get('all', '') for uti, rm in roles.items()}))\n"
        "    raise SystemExit(0)\n"
        "if '--reconcile-editor-state' in args:\n"
        "    with CALLS_LOG.open('a', encoding='utf-8') as f: f.write('RECONCILE\\n')\n"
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
        "raise SystemExit(0)\n"
    )


def _make_rollback_fixture(
    tmp: Path,
    *,
    installer: str,
    saved_roles: dict,
    live_roles: dict,
    base_seq: int,
    live_seq: int,
    reregister_pending: bool,
    editors_pending: bool,
    plugin_fail_once: bool,
    ls_takeover_viewer: bool,
    ls_exit_code: int = 0,
    include_rb_slot: bool = True,
) -> dict:
    iso = tmp / "iso"
    iso.mkdir(parents=True, exist_ok=True)
    apps = tmp / "Applications"
    apps.mkdir(parents=True, exist_ok=True)
    shims = tmp / "shims"
    shims.mkdir(parents=True, exist_ok=True)

    roles_file = tmp / "live-roles.json"
    roles_file.write_text(json.dumps(live_roles), encoding="utf-8")
    calls_log = tmp / "calls.log"
    calls_log.write_text("", encoding="utf-8")

    defaults_bin = _make_exec(
        shims / "defaults",
        "#!/bin/bash\n"
        'if [ "$1" = domains ]; then echo "com.apple.preferences.extensions.QuickLook"; exit 0; fi\n'
        'if [ "$1" = export ]; then\n'
        '  out="$3"\n'
        '  payload=\'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>displayOrder</key><array><string>com.xykong.Markdown.QuickLook</string></array><key>userHasOrdered</key><false/></dict></plist>\'\n'
        '  if [ "$out" = "-" ] || [ -z "$out" ]; then printf "%s\\n" "$payload"; else printf "%s\\n" "$payload" > "$out"; fi\n'
        '  exit 0\n'
        'fi\n'
        'exit 0\n',
    )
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
    ls_shim = _make_exec(
        shims / "lsregister",
        f"#!{sys.executable}\n"
        "import json, sys\n"
        "from pathlib import Path\n"
        f"with Path({str(calls_log)!r}).open('a', encoding='utf-8') as f: f.write('LSREGISTER\\n')\n"
        + (
            f"rf = Path({str(roles_file)!r})\n"
            "d = json.loads(rf.read_text(encoding='utf-8'))\n"
            "d['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
            "rf.write_text(json.dumps(d), encoding='utf-8')\n"
            if ls_takeover_viewer
            else ""
        )
        + f"raise SystemExit({ls_exit_code})\n",
    )
    pk_flag = tmp / "pk-fail-once.flag"
    if plugin_fail_once:
        pk_flag.write_text("1", encoding="utf-8")
    pk_shim = _make_exec(
        shims / "pluginkit",
        f"#!{sys.executable}\n"
        "import sys\n"
        "from pathlib import Path\n"
        f"ff = Path({str(pk_flag)!r})\n"
        "if '-a' in sys.argv and ff.exists():\n"
        "    ff.unlink()\n"
        "    raise SystemExit(1)\n"
        "if '-m' in sys.argv:\n"
        f"    print('+    com.xykong.Markdown.QuickLook(1.0)    {apps}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex')\n"
        "raise SystemExit(0)\n",
    )

    helper_body = _make_stateful_role_helper_body(roles_file, calls_log)
    old_app = _make_disposable_app(apps / "FluxMarkdown.app", marker="old", exe_body=helper_body)
    src_app = _make_disposable_app(tmp / "src/FluxMarkdown.app", marker="new", exe_body=helper_body)
    old_st = os.lstat(old_app)
    old_id = f"{old_st.st_dev}:{old_st.st_ino}"

    commit_state = iso / "ql-user-commit.state"
    commit_state.write_text(
        json.dumps(
            {
                "schema_version": 2,
                "epoch": "epoch1234567890",
                "commit_seq": live_seq,
                "last_target": str(tmp / "AppsOther/FluxMarkdown.app"),
                "last_writer": installer,
            }
        ),
        encoding="utf-8",
    )

    stage_prefix = ".flux-dev-install.r46" if installer == "dev" else ".flux-install.r46"
    stage_dir = apps / stage_prefix
    stage_dir.mkdir(mode=0o700)
    stage_st = os.lstat(stage_dir)
    stage_id = f"{stage_st.st_dev}:{stage_st.st_ino}"

    rb_slot = stage_dir / "rollback-recovered.app"
    rb_id = "0:0"
    if include_rb_slot:
        _make_disposable_app(rb_slot, marker="rb", exe_body=helper_body)
        rb_st = os.lstat(rb_slot)
        rb_id = f"{rb_st.st_dev}:{rb_st.st_ino}"

    ed_before = stage_dir / "editor-state-before.json"
    ed_before.write_text(
        json.dumps({"schemaVersion": 1, "format": "role-handlers", "roles": saved_roles}),
        encoding="utf-8",
    )
    ed_st = os.lstat(ed_before)
    ed_id = f"{ed_st.st_dev}:{ed_st.st_ino}"
    ed_sha = hashlib.sha256(ed_before.read_bytes()).hexdigest()

    helper_bin = src_app / "Contents/MacOS/FluxMarkdown"
    helper_st = os.lstat(helper_bin)
    helper_id = f"{helper_st.st_dev}:{helper_st.st_ino}"

    txn_file = apps / ".flux-install.txn.json"
    if installer == "dev":
        txn = {
            "schema_version": 2,
            "writer": "dev",
            "phase": "rollback",
            "initial_target_state": "present",
            "target": str(old_app),
            "backup": str(stage_dir / "previous.app"),
            "backup_id": old_id,
            "rollback_slot": str(rb_slot) if include_rb_slot else "",
            "staged": str(stage_dir / "FluxMarkdown.app"),
            "staged_id": rb_id,
            "stage_dir": str(stage_dir),
            "stage_dir_id": stage_id,
            "bundle_pending": False,
            "reregister_pending": reregister_pending,
            "ql_prefs_pending": False,
            "ql_election_pending": False,
            "editor_restore_pending": editors_pending,
            "editor_baseline_mode": "native-roles",
            "editor_baseline_file": str(ed_before),
            "editor_baseline_id": ed_id,
            "editor_baseline_sha256": ed_sha,
            "editor_helper_bin": str(helper_bin),
            "editor_helper_id": helper_id,
            "ql_prefs_snapshot": "",
            "ql_prefs_write_marker": "",
            "ql_election_write_marker": "",
            "user_uid": str(os.getuid()),
            "ql_base_commit_seq": base_seq,
            "ql_base_commit_epoch": "epoch1234567890",
        }
        script_p = _make_exec(
            tmp / "install.sh",
            (ROOT / "scripts/install.sh").read_text(encoding="utf-8")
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
            "rollback_slot": str(rb_slot) if include_rb_slot else "",
            "staged": str(stage_dir / "FluxMarkdown.app"),
            "staged_id": rb_id,
            "stage_dir": str(stage_dir),
            "stage_dir_id": stage_id,
            "bundle_pending": False,
            "reregister_pending": reregister_pending,
            "ql_prefs_pending": False,
            "ql_election_pending": False,
            "editors_pending": editors_pending,
            "repair_in_progress": False,
            "ql_work_dir": str(stage_dir),
            "ql_change_ledger": "",
            "user_uid": str(os.getuid()),
            "ql_base_commit_seq": base_seq,
            "ql_base_commit_epoch": "epoch1234567890",
        }
        cmd = ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(apps)]

    txn_file.write_text(json.dumps(txn, indent=2) + "\n", encoding="utf-8")
    env = _clean_git_env(
        HOME=str(tmp / "home"),
        PATH=f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
        FLUX_INSTALL_APPDIR=str(apps),
        FLUX_QL_USER_LOCK_FILE=str(iso / "ql-user.flock"),
        FLUX_QL_USER_COMMIT_STATE_FILE=str(commit_state),
        FLUX_DEFAULTS_BIN=str(defaults_bin),
        FLUX_LSREGISTER_BIN=str(ls_shim),
        FLUX_PLUGINKIT_BIN=str(pk_shim),
        FLUX_QLMANAGE_BIN=str(shims / "qlmanage"),
        FLUX_XATTR_BIN=str(shims / "xattr"),
        FLUX_OPEN_BIN=str(shims / "open"),
    )
    return {
        "apps": apps,
        "src": src_app,
        "old_app": old_app,
        "stage": stage_dir,
        "txn": txn_file,
        "roles_file": roles_file,
        "helper": helper_bin,
        "calls_log": calls_log,
        "ls_shim": ls_shim,
        "env": env,
        "cmd": cmd,
    }


class Round46ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P0): Vendor rollback binds work dir to stage dev:ino & owner before helper replay
    # ------------------------------------------------------------------
    def test_f01_vendor_rollback_rejects_replaced_work_dir_without_truncating_sentinel(self) -> None:
        installer_src = (ROOT / "scripts/install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertNotIn("python3", installer_src.lower(), "Vendor installer must contain ZERO python3 references")

        with tempfile.TemporaryDirectory(prefix="flux-r46-f01-") as d:
            tmp = Path(d)
            fx = _make_rollback_fixture(
                tmp,
                installer="vendor",
                saved_roles={
                    "net.daringfireball.markdown": {
                        "all": "com.vendor.editorA",
                        "viewer": "com.vendor.editorA",
                        "editor": "com.vendor.editorA",
                    }
                },
                live_roles={
                    "net.daringfireball.markdown": {
                        "all": "com.xykong.Markdown",
                        "viewer": "com.xykong.Markdown",
                        "editor": "com.xykong.Markdown",
                    }
                },
                base_seq=1,
                live_seq=1,
                reregister_pending=False,
                editors_pending=True,
                plugin_fail_once=False,
                ls_takeover_viewer=False,
                include_rb_slot=False,
            )
            orig_stage = fx["stage"]
            aside = fx["apps"] / "aside-stage"
            orig_stage.rename(aside)
            # Replace original stage path with a DIFFERENT directory (different inode!)
            orig_stage.mkdir()
            shutil.copy2(aside / "editor-state-before.json", orig_stage / "editor-state-before.json")
            sentinel = orig_stage / "editor-reconcile.out"
            sentinel_bytes = b"DO-NOT-TRUNCATE-UNOWNED-SENTINEL\n"
            sentinel.write_bytes(sentinel_bytes)

            r = subprocess.run(fx["cmd"], env=fx["env"], capture_output=True, text=True, timeout=30)
            self.assertNotEqual(r.returncode, 0, f"F-01: replaced work dir must fail closed:\n{r.stdout}\n{r.stderr}")
            self.assertEqual(sentinel.read_bytes(), sentinel_bytes, "F-01: unowned sentinel must stay byte-for-byte intact")
            self.assertTrue(fx["txn"].is_file(), "F-01: rollback journal must be retained on work-dir identity mismatch")
            self.assertNotIn("RECONCILE", fx["calls_log"].read_text(encoding="utf-8"))

    # ------------------------------------------------------------------
    # F-02 (P0): Standalone create_macports_tarball.sh rejects redirected GIT_DIR/GIT_WORK_TREE & dirty Portfile
    # ------------------------------------------------------------------
    def test_f02_create_macports_tarball_rejects_redirected_git_env_and_preserves_local_portfile_edit(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f02-") as d:
            tmp = Path(d)
            repo_a = tmp / "checkout-a"
            repo_b = tmp / "checkout-b"
            repo_a.mkdir()
            _git(repo_a, "init", "-b", "master")
            _git(repo_a, "config", "user.name", "Test")
            _git(repo_a, "config", "user.email", "test@example.com")
            (repo_a / ".version").write_text("1.2.3\n", encoding="utf-8")
            (repo_a / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/create_macports_tarball.sh", repo_a / "scripts/create_macports_tarball.sh")
            shutil.copy2(ROOT / "scripts/release-repo-guard.sh", repo_a / "scripts/release-repo-guard.sh")
            (repo_a / "macports").mkdir()
            orig_portfile = (
                "github.setup        xykong flux-markdown 1.2.3 v\n"
                "checksums           rmd160  0000000000000000000000000000000000000000 \\\n"
                "                    sha256  0000000000000000000000000000000000000000000000000000000000000000 \\\n"
                "                    size    123\n"
            )
            (repo_a / "macports/Portfile").write_text(orig_portfile, encoding="utf-8")
            _git(repo_a, "add", ".")
            _git(repo_a, "commit", "-m", "init")
            common_oid = _git(repo_a, "rev-parse", "HEAD")

            shutil.copytree(repo_a, repo_b)
            dirty_portfile = "# local uncommitted comment in checkout A\n" + orig_portfile
            (repo_a / "macports/Portfile").write_text(dirty_portfile, encoding="utf-8")

            env_redirected = _clean_git_env(
                GIT_DIR=str(repo_b / ".git"),
                GIT_WORK_TREE=str(repo_b),
            )
            r = subprocess.run(
                ["/bin/bash", "scripts/create_macports_tarball.sh", "1.2.3", "--commit", common_oid],
                cwd=repo_a,
                env=env_redirected,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, "F-02: redirected GIT_DIR/GIT_WORK_TREE must be rejected")
            self.assertIn("Redirected Git environment variable", r.stderr)
            self.assertEqual(
                (repo_a / "macports/Portfile").read_text(encoding="utf-8"),
                dirty_portfile,
                "F-02: local edit in checkout A must remain untouched",
            )

            # Fallback without release-repo-guard.sh also rejects redirected env!
            (repo_a / "scripts/release-repo-guard.sh").unlink()
            r_fb = subprocess.run(
                ["/bin/bash", "scripts/create_macports_tarball.sh", "1.2.3", "--commit", common_oid],
                cwd=repo_a,
                env=env_redirected,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(r_fb.returncode, 0, "F-02 fallback: redirected env must still be rejected")
            self.assertEqual((repo_a / "macports/Portfile").read_text(encoding="utf-8"), dirty_portfile)

    # ------------------------------------------------------------------
    # F-03 (P0): Tap uninstall uses verified vendor --uninstall action and preserves unrelated targets
    # ------------------------------------------------------------------
    def test_f03_vendor_uninstall_preserves_unrelated_app_and_removes_verified_install(self) -> None:
        tpl = (ROOT / "scripts/homebrew/flux-markdown-installer.rb.in").read_text(encoding="utf-8")
        self.assertNotIn("uninstall delete:", tpl, "F-03: tap cask template must not unconditionally delete by path")
        self.assertIn('executable: "install-flux-markdown.sh"', tpl)
        self.assertIn('args:       ["--uninstall", "--appdir", appdir.to_s]', tpl)

        with tempfile.TemporaryDirectory(prefix="flux-r46-f03-") as d:
            tmp = Path(d)
            apps = tmp / "Applications"
            apps.mkdir()
            tools = tmp / "tools"
            tools.mkdir()
            for name in ("lsregister", "pluginkit", "qlmanage"):
                _make_exec(tools / name, "#!/bin/bash\nexit 0\n")
            _make_exec(
                tools / "defaults",
                "#!/bin/bash\n"
                'if [ "$1" = domains ]; then echo "com.apple.preferences.extensions.QuickLook"; exit 0; fi\n'
                'if [ "$1" = export ]; then\n'
                '  cat <<\'PL\' > "$3"\n'
                '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>displayOrder</key><array><string>com.xykong.Markdown.QuickLook</string></array><key>userHasOrdered</key><false/></dict></plist>\n'
                'PL\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
            )
            src = _make_disposable_app(tmp / "src/FluxMarkdown.app", marker="installed-v1")
            env = _clean_git_env(
                HOME=str(tmp / "home"),
                FLUX_QL_USER_LOCK_FILE=str(tmp / "ql-user.flock"),
                FLUX_LSREGISTER_BIN=str(tools / "lsregister"),
                FLUX_PLUGINKIT_BIN=str(tools / "pluginkit"),
                FLUX_QLMANAGE_BIN=str(tools / "qlmanage"),
                FLUX_DEFAULTS_BIN=str(tools / "defaults"),
                PATH=f"{tools}:/usr/bin:/bin:/usr/sbin:/sbin",
            )
            r_ins = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src), "--appdir", str(apps)],
                env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_ins.returncode, 0, r_ins.stdout + r_ins.stderr)
            receipt = apps / ".flux-placement-receipt.json"
            self.assertTrue(receipt.is_file(), "F-03: committed install must write .flux-placement-receipt.json")
            self.assertEqual(list(apps.glob(".flux-install.*")), [apps / ".flux-install.flock"])

            # Replace FluxMarkdown.app with an unrelated directory of user files -> uninstall MUST refuse & preserve!
            installed = apps / "FluxMarkdown.app"
            saved_real = tmp / "saved-real.app"
            installed.rename(saved_real)
            installed.mkdir()
            user_file = installed / "important-user-notes.txt"
            user_file.write_text("do not delete my data\n", encoding="utf-8")
            r_refuse = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--uninstall", "--appdir", str(apps)],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_refuse.returncode, 0, "F-03: uninstall must refuse unrelated directory")
            self.assertEqual(user_file.read_text(encoding="utf-8"), "do not delete my data\n")

            # Replace with unrelated app bundle -> MUST refuse & preserve!
            shutil.rmtree(installed)
            _make_disposable_app(installed, bundle_id="com.example.OtherApp", marker="other-app", with_nested=False)
            r_other = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--uninstall", "--appdir", str(apps)],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertNotEqual(r_other.returncode, 0, "F-03: uninstall must refuse unrelated bundle id")
            self.assertEqual((installed / "Contents/Resources/marker").read_text(encoding="utf-8"), "other-app")

            # Restore verified installed bundle -> uninstall removes it cleanly!
            shutil.rmtree(installed)
            saved_real.rename(installed)
            r_ok = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--uninstall", "--appdir", str(apps)],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertFalse(installed.exists(), "F-03: verified FluxMarkdown.app should be uninstalled")
            self.assertFalse(receipt.exists(), "F-03: placement receipt should be cleared on uninstall")

            # Legitimate self-updated signed bundle (new inode, no receipt match, valid signature):
            upgraded = _make_disposable_app(apps / "FluxMarkdown.app", marker="upgraded-v2", with_nested=True)
            subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(upgraded)], check=True, capture_output=True)
            r_up = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--uninstall", "--appdir", str(apps)],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r_up.returncode, 0, f"F-03: legitimate signed upgrade must uninstall cleanly: {r_up.stderr}")
            self.assertFalse(upgraded.exists())

    # ------------------------------------------------------------------
    # F-04 (P0): Shared isolation strips FLUX_LOCK_CONTENTION_FILE & flock never truncates existing sentinel
    # ------------------------------------------------------------------
    def test_f04_contention_file_stripped_by_isolation_and_never_truncates_existing_sentinel(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f04-") as d:
            tmp = Path(d)
            sentinel = tmp / "external-sentinel.txt"
            sentinel_bytes = b"PROTECTED-SENTINEL-BYTES\n"
            sentinel.write_bytes(sentinel_bytes)

            iso = ql_test_isolation.apply_ql_test_isolation(
                {"FLUX_LOCK_CONTENTION_FILE": str(sentinel), "KEEP": "1"},
                _SUITE_QL_ISO,
            )
            self.assertNotIn("FLUX_LOCK_CONTENTION_FILE", iso)
            self.assertEqual(iso.get("KEEP"), "1")

            apps = tmp / "Applications"
            apps.mkdir()
            src = _make_disposable_app(tmp / "src/FluxMarkdown.app", marker="m")
            lock_f = apps / ".flux-install.flock"
            with lock_f.open("a+b") as fh:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                try:
                    env = _clean_git_env(
                        FLUX_LOCK_CONTENTION_FILE=str(sentinel),
                        FLUX_INSTALL_LOCK_TIMEOUT="0.2",
                    )
                    r = subprocess.run(
                        ["/bin/bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src), "--appdir", str(apps)],
                        env=env, capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(r.returncode, 0)
                finally:
                    fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
            self.assertEqual(sentinel.read_bytes(), sentinel_bytes, "F-04: existing contention sentinel must NEVER be truncated")

    # ------------------------------------------------------------------
    # F-05 (P0): Issue 64 math research launchers strip inherited FLUX_MATH_PROBE_* and main.swift uses O_EXCL
    # ------------------------------------------------------------------
    def test_f05_math_research_launchers_strip_inherited_probe_env(self) -> None:
        for script_rel, split_tok in (
            ("scripts/research/issue64-math/run.sh", "MATH_LAB=$("),
            ("scripts/research/issue64-math/benchmark-production.sh", "MATH_BENCH=$("),
        ):
            src = (ROOT / script_rel).read_text(encoding="utf-8")
            self.assertIn("FLUX_MATH_PROBE_*", src, f"F-05: {script_rel} must strip inherited FLUX_MATH_PROBE_*")
            self.assertIn(split_tok, src)
            with tempfile.TemporaryDirectory(prefix="flux-r46-f05-") as d:
                sentinel = Path(d) / "prior-exp.png"
                sentinel.write_bytes(b"PRIOR-EXPERIMENT-PNG")
                header = src.split(split_tok, 1)[0]
                probe_sh = header + '\nprintf "SNAP=%s|WAIT=%s|KEEP=%s\\n" "${FLUX_MATH_PROBE_SNAPSHOT:-}" "${FLUX_MATH_PROBE_CLOSE_WAIT:-}" "${UNRELATED_KEEP:-}"\n'
                r = subprocess.run(
                    ["/usr/bin/env", "bash", "-c", probe_sh],
                    env=dict(
                        os.environ,
                        FLUX_MATH_PROBE_SNAPSHOT=str(sentinel),
                        FLUX_MATH_PROBE_CLOSE_WAIT="1",
                        UNRELATED_KEEP="ok",
                    ),
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout.strip(), "SNAP=|WAIT=|KEEP=ok")
                self.assertEqual(sentinel.read_bytes(), b"PRIOR-EXPERIMENT-PNG")

        for swift_rel in (
            "scripts/research/issue64-math/main.swift",
            "benchmark/support/webkit-probe/main.swift",
        ):
            swift_src = (ROOT / swift_rel).read_text(encoding="utf-8")
            self.assertIn("O_EXCL", swift_src, f"F-05: {swift_rel} must use O_EXCL for snapshot writes")
            self.assertIn("O_NOFOLLOW", swift_src)

    # ------------------------------------------------------------------
    # F-06, F-07, F-08, F-13, F-14 (P1/P2): Installer editor reconciliation, split viewer C, corrupt pending snapshot, failed lsregister & typed readback
    # ------------------------------------------------------------------
    def test_f06_dev_installer_rejects_helper_exit_10_and_zero_exit_noop(self) -> None:
        for mode in ("exit_10", "exit_1", "zero_noop"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory(prefix=f"flux-r46-f06-{mode}-") as d:
                tmp = Path(d)
                fx = _make_rollback_fixture(
                    tmp,
                    installer="dev",
                    saved_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.vendor.editorA",
                            "viewer": "com.vendor.editorA",
                            "editor": "com.vendor.editorA",
                        }
                    },
                    live_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.xykong.Markdown",
                            "editor": "com.xykong.Markdown",
                        }
                    },
                    base_seq=1,
                    live_seq=1,
                    reregister_pending=False,
                    editors_pending=True,
                    plugin_fail_once=False,
                    ls_takeover_viewer=False,
                    include_rb_slot=False,
                )
                rc_val = 10 if mode == "exit_10" else (1 if mode == "exit_1" else 0)
                bad_helper_body = (
                    f'#!{sys.executable}\n'
                    'import json, pathlib, sys\n'
                    f'roles_f = pathlib.Path({str(fx["roles_file"])!r})\n'
                    'args = sys.argv[1:]\n'
                    'if "--default-md-roles" in args:\n'
                    '    print(json.dumps({"schemaVersion": 1, "format": "role-handlers", "roles": json.loads(roles_f.read_text(encoding="utf-8"))}))\n'
                    '    raise SystemExit(0)\n'
                    'if "--reconcile-editor-state" in args:\n'
                    f'    raise SystemExit({rc_val})\n'
                    'raise SystemExit(0)\n'
                )
                for app_p in (fx["src"], fx["old_app"]):
                    exe = app_p / "Contents/MacOS/FluxMarkdown"
                    exe.write_text(bad_helper_body, encoding="utf-8")
                    exe.chmod(0o755)
                    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(app_p)], check=True, capture_output=True)
                st_h = os.lstat(fx["helper"])
                txn_d = json.loads(fx["txn"].read_text(encoding="utf-8"))
                txn_d["editor_helper_id"] = f"{st_h.st_dev}:{st_h.st_ino}"
                fx["txn"].write_text(json.dumps(txn_d, indent=2) + "\n", encoding="utf-8")

                r = subprocess.run(fx["cmd"], cwd=ROOT, env=fx["env"], capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r.returncode, 0, f"F-06 ({mode}): must fail when prior editor is not restored")
                self.assertTrue(fx["txn"].is_file(), f"F-06 ({mode}): rollback journal MUST be retained")

    def test_f07_equal_sequence_reregistration_preserves_manual_viewer_c_and_restores_displaced_editor_a(self) -> None:
        for installer in ("vendor", "dev"):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f"flux-r46-f07-{installer}-") as d:
                tmp = Path(d)
                fx = _make_rollback_fixture(
                    tmp,
                    installer=installer,
                    saved_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.vendor.editorA",
                            "viewer": "com.vendor.editorA",
                            "editor": "com.vendor.editorA",
                        }
                    },
                    live_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.vendor.viewerC",
                            "editor": "com.xykong.Markdown",
                        }
                    },
                    base_seq=1,
                    live_seq=1,
                    reregister_pending=True,
                    editors_pending=True,
                    plugin_fail_once=False,
                    ls_takeover_viewer=True,
                )
                r = subprocess.run(fx["cmd"], cwd=ROOT, env=fx["env"], capture_output=True, text=True, timeout=40)
                self.assertEqual(r.returncode, 0, f"F-07 ({installer}): retry should succeed:\n{r.stdout}\n{r.stderr}")
                final_roles = json.loads(fx["roles_file"].read_text(encoding="utf-8"))["net.daringfireball.markdown"]
                self.assertEqual(
                    final_roles["viewer"],
                    "com.vendor.viewerC",
                    f"F-07 ({installer}): newer manual viewer C must NOT be overwritten by older saved A: {final_roles}",
                )
                self.assertEqual(
                    final_roles["editor"],
                    "com.vendor.editorA",
                    f"F-07 ({installer}): already-displaced editor role must restore saved A: {final_roles}",
                )

    def test_f08_corrupt_pending_superseded_snapshot_stops_before_lsregister(self) -> None:
        for installer in ("vendor", "dev"):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f"flux-r46-f08-{installer}-") as d:
                tmp = Path(d)
                fx = _make_rollback_fixture(
                    tmp,
                    installer=installer,
                    saved_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.vendor.editorA",
                            "viewer": "com.vendor.editorA",
                            "editor": "com.vendor.editorA",
                        }
                    },
                    live_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.vendor.viewerB",
                            "editor": "com.xykong.Markdown",
                        }
                    },
                    base_seq=1,
                    live_seq=2,
                    reregister_pending=True,
                    editors_pending=True,
                    plugin_fail_once=True,
                    ls_takeover_viewer=True,
                )
                # Attempt 1: fail reconcile after lsregister took viewer -> both rereg & sup_roles pending
                r1 = subprocess.run(
                    fx["cmd"], cwd=ROOT, env=dict(fx["env"], FLUX_TEST_FAIL_RECONCILE="1"),
                    capture_output=True, text=True, timeout=30,
                )
                self.assertNotEqual(r1.returncode, 0)
                txn_d = json.loads(fx["txn"].read_text(encoding="utf-8"))
                self.assertTrue(txn_d.get("superseded_live_roles_pending"))
                sup_path = Path(txn_d["superseded_live_roles_file"])
                self.assertTrue(sup_path.is_file())

                # Truncate the saved snapshot and clear calls log -> retry MUST stop BEFORE lsregister!
                sup_path.write_text("", encoding="utf-8")
                fx["calls_log"].write_text("", encoding="utf-8")
                r2 = subprocess.run(fx["cmd"], cwd=ROOT, env=fx["env"], capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r2.returncode, 0, f"F-08 ({installer}): truncated pending snapshot must stop retry")
                self.assertNotIn("LSREGISTER", fx["calls_log"].read_text(encoding="utf-8"))
                txn_after = json.loads(fx["txn"].read_text(encoding="utf-8"))
                self.assertEqual(txn_after.get("superseded_live_roles_file"), str(sup_path))
                self.assertTrue(txn_after.get("superseded_live_roles_pending"))

    def test_f13_nonzero_lsregister_still_immediately_repairs_displaced_viewer(self) -> None:
        for installer in ("vendor", "dev"):
            with self.subTest(installer=installer), tempfile.TemporaryDirectory(prefix=f"flux-r46-f13-{installer}-") as d:
                tmp = Path(d)
                fx = _make_rollback_fixture(
                    tmp,
                    installer=installer,
                    saved_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.vendor.editorA",
                            "viewer": "com.vendor.editorA",
                            "editor": "com.vendor.editorA",
                        }
                    },
                    live_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.vendor.viewerB",
                            "editor": "com.xykong.Markdown",
                        }
                    },
                    base_seq=1,
                    live_seq=2,
                    reregister_pending=True,
                    editors_pending=True,
                    plugin_fail_once=False,
                    ls_takeover_viewer=True,
                    ls_exit_code=1,
                )
                r = subprocess.run(fx["cmd"], cwd=ROOT, env=fx["env"], capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r.returncode, 0, f"F-13 ({installer}): nonzero lsregister must still fail retry")
                live_roles = json.loads(fx["roles_file"].read_text(encoding="utf-8"))["net.daringfireball.markdown"]
                self.assertEqual(
                    live_roles["viewer"],
                    "com.vendor.viewerB",
                    f"F-13 ({installer}): displaced viewer B must be repaired immediately even when lsregister exits 1: {live_roles}",
                )
                self.assertTrue(fx["txn"].is_file(), f"F-13 ({installer}): reregister_pending journal must be retained")

    def test_f14_vendor_readback_rejects_numeric_and_unrelated_handler_without_python3(self) -> None:
        for bad_val in (17, "com.unrelated.D"):
            with self.subTest(bad_val=bad_val), tempfile.TemporaryDirectory(prefix="flux-r46-f14-") as d:
                tmp = Path(d)
                fx = _make_rollback_fixture(
                    tmp,
                    installer="vendor",
                    saved_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.old.A",
                            "viewer": "com.old.A",
                            "editor": "com.old.A",
                        }
                    },
                    live_roles={
                        "net.daringfireball.markdown": {
                            "all": "com.xykong.Markdown",
                            "viewer": "com.xykong.Markdown",
                            "editor": "com.xykong.Markdown",
                        }
                    },
                    base_seq=1,
                    live_seq=2,
                    reregister_pending=False,
                    editors_pending=False,
                    plugin_fail_once=False,
                    ls_takeover_viewer=False,
                    include_rb_slot=False,
                )
                sup_file = fx["stage"] / "superseded-live-roles-f14.json"
                sup_file.write_text(
                    json.dumps(
                        {
                            "format": "role-handlers",
                            "schemaVersion": 1,
                            "roles": {
                                "net.daringfireball.markdown": {
                                    "all": "com.old.A",
                                    "viewer": "com.old.A",
                                    "editor": "com.old.A",
                                }
                            },
                        }
                    ),
                    encoding="utf-8",
                )
                txn_d = json.loads(fx["txn"].read_text(encoding="utf-8"))
                txn_d["superseded_live_roles_pending"] = True
                txn_d["superseded_live_roles_file"] = str(sup_file)
                fx["txn"].write_text(json.dumps(txn_d, indent=2) + "\n", encoding="utf-8")

                bad_helper_body = (
                    f'#!{sys.executable}\n'
                    'import json, pathlib, sys\n'
                    f'roles_f = pathlib.Path({str(fx["roles_file"])!r})\n'
                    'args = sys.argv[1:]\n'
                    'if "--default-md-roles" in args:\n'
                    '    print(json.dumps({"schemaVersion": 1, "format": "role-handlers", "roles": json.loads(roles_f.read_text(encoding="utf-8"))}))\n'
                    '    raise SystemExit(0)\n'
                    'if "--reconcile-editor-state" in args:\n'
                    '    d = json.loads(roles_f.read_text(encoding="utf-8"))\n'
                    f'    d["net.daringfireball.markdown"] = {{"all": {bad_val!r}, "viewer": {bad_val!r}, "editor": {bad_val!r}}}\n'
                    '    roles_f.write_text(json.dumps(d), encoding="utf-8")\n'
                    '    raise SystemExit(0)\n'
                    'raise SystemExit(0)\n'
                )
                for app_p in (fx["src"], fx["old_app"]):
                    exe = app_p / "Contents/MacOS/FluxMarkdown"
                    exe.write_text(bad_helper_body, encoding="utf-8")
                    exe.chmod(0o755)
                    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(app_p)], check=True, capture_output=True)
                r = subprocess.run(fx["cmd"], env=fx["env"], capture_output=True, text=True, timeout=30)
                self.assertNotEqual(r.returncode, 0, f"F-14 ({bad_val!r}): must reject invalid readback")
                self.assertTrue(fx["txn"].is_file(), f"F-14 ({bad_val!r}): journal must remain pending")

    # ------------------------------------------------------------------
    # F-09 (P1): publish-release.sh verifies anonymous public release asset download BEFORE Sparkle push
    # ------------------------------------------------------------------
    def test_f09_publish_blocks_sparkle_when_public_asset_download_returns_404(self) -> None:
        rp = _load_module("rp_for_r46_f09", ROOT / "scripts/tests/release-publication.test.py")
        case = rp.PublicationTests("test_fresh_release_verifies_downloads_and_promotes_by_immutable_id")
        case.setUp()
        try:
            case.seed_mock_release(release_id=888, draft=True, assets=["FluxMarkdown.dmg", "FluxMarkdown-1.0.1-macports-source.tar.gz"])
            (case.root / "mock_public_asset_status.json").write_text(json.dumps({"FluxMarkdown.dmg": 404}), encoding="utf-8")
            res = case.run_publish()
            self.assertNotEqual(res.returncode, 0, f"F-09: 404 public download must block Sparkle:\n{res.stdout}\n{res.stderr}")
            self.assertIn("Public GitHub release asset availability check failed", res.stderr)
            self.assertFalse((case.root / "mock_remote_master_oid").exists(), "F-09: Sparkle appcast must NOT be pushed when public DMG returns 404")
            cp = json.loads((case.root / "build/artifacts/publication-checkpoint-v1.0.1.json").read_text(encoding="utf-8"))
            self.assertEqual(cp["github"], "public-assets-pending")
            self.assertEqual(cp["sparkle"], "pending")
        finally:
            case.doCleanups()

    # ------------------------------------------------------------------
    # F-11 (P1): Bounded non-blocking flock observer exits cleanly even when an untracked holder keeps the lock
    # ------------------------------------------------------------------
    def test_f11_bounded_nonblocking_flock_observer_terminates_against_stalled_holder(self) -> None:
        for rel in (
            "scripts/tests/round11-scripts-hardening.test.py",
            "scripts/tests/round12-scripts-hardening.test.py",
        ):
            src = (ROOT / rel).read_text(encoding="utf-8")
            self.assertIn("fcntl.LOCK_EX | fcntl.LOCK_NB", src, f"F-11: {rel} must poll non-blocking flock")
            self.assertIn("stop_competitor", src, f"F-11: {rel} must use stop event for competitor thread")
            self.assertNotIn("fcntl.flock(fh.fileno(), fcntl.LOCK_EX)\n", src, f"F-11: {rel} must not use unbounded blocking flock")

    # ------------------------------------------------------------------
    # F-12 (P1): Incomplete mixed-version watcher cursor rejects missing digest without absorbing same-second edit
    # ------------------------------------------------------------------
    def test_f12_feishu_watcher_rejects_incomplete_mixed_version_cursor(self) -> None:
        js = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const watch = require({json.dumps(str(ROOT / 'scripts/feishu-upstream-watch.cjs'))});
            const issue = {{
              state: 'open',
              state_reason: null,
              title: 'Add flux-markdown',
              labels: [],
              updated_at: '2026-12-27T00:00:00Z',
              html_url: 'https://github.com/Homebrew/homebrew-cask/pull/1',
            }};
            const meta = JSON.stringify({{
              state: issue.state,
              state_reason: issue.state_reason,
              title: issue.title,
              labels: [],
            }});
            const damagedMixed = {{
              version: 1,
              generation: 5,
              metadata: meta,
              comments: {{ '1': '2026-12-27T00:00:00Z', '2': '2026-12-27T00:00:00Z' }},
              commentDigestVersions: {{ '1': 2 }},
            }};
            let saved = false;
            assert.throws(
              () => watch.prepareNextDelivery(damagedMixed, issue, [{{
                id: 1,
                updated_at: '2026-12-27T00:00:00Z',
                body: 'EDITED SAME-SECOND BODY',
                html_url: 'https://github.com/Homebrew/homebrew-cask/pull/1#issuecomment-1',
                user: {{ login: 'reviewer' }},
              }}], {{
                save: () => {{ saved = true; }},
                allowBaselineInit: false,
              }}),
              /Incomplete versioned \\(v2\\) upstream watch state/
            );
            assert.equal(saved, false, 'F-12: damaged mixed-version cursor must be preserved without saving');
            console.log('F12_OK');
        """)
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("F12_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-15 (P2): Makefile generate rejects missing/malformed .version without mutating it
    # ------------------------------------------------------------------
    def test_f15_makefile_generate_rejects_missing_and_malformed_version_without_mutation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f15-") as d:
            tmp = Path(d)
            shutil.copy2(ROOT / "Makefile", tmp / "Makefile")
            tools = tmp / "bin"
            tools.mkdir()
            xg_log = tmp / "xcodegen.log"
            _make_exec(tools / "xcodegen", f'#!/bin/bash\necho "$*" >> "{xg_log}"\n')
            (tmp / "web-renderer/node_modules").mkdir(parents=True)
            (tmp / "web-renderer/package.json").write_text('{"name":"t","scripts":{"build":"true"}}\n', encoding="utf-8")
            (tmp / "web-renderer/package-lock.json").write_text("{}\n", encoding="utf-8")
            (tmp / "web-renderer/node_modules/.dependencies-installed").write_text("", encoding="utf-8")

            env = _clean_git_env(PATH=f"{tools}:{os.environ['PATH']}")
            r_miss = subprocess.run(["make", "generate"], cwd=tmp, env=env, capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_miss.returncode, 0, "F-15: missing .version must fail")
            self.assertFalse((tmp / ".version").exists(), "F-15: make generate must NEVER invent .version")
            self.assertFalse(xg_log.exists(), "F-15: xcodegen must not be called when .version is missing")

            for bad in ("1.2\n", "v1.2.3\n", "1.2.3.4\n", "1.2.3\n4.5.6\n", "abc.def.ghi\n"):
                (tmp / ".version").write_text(bad, encoding="utf-8")
                r_bad = subprocess.run(["make", "generate"], cwd=tmp, env=env, capture_output=True, text=True, timeout=20)
                self.assertNotEqual(r_bad.returncode, 0, f"F-15: malformed .version {bad!r} must fail")
                self.assertEqual((tmp / ".version").read_text(encoding="utf-8"), bad)
                self.assertFalse(xg_log.exists())

            (tmp / ".version").write_text("1.25.310\n", encoding="utf-8")
            r_ok = subprocess.run(["make", "generate"], cwd=tmp, env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + r_ok.stderr)
            self.assertTrue(xg_log.exists())

    # ------------------------------------------------------------------
    # F-16 (P2): Full workflow runs page with total_count < observed unique IDs fails as transient-error
    # ------------------------------------------------------------------
    def test_f16_remote_dispatch_reconcile_rejects_full_page_contradictory_total_count(self) -> None:
        src = (ROOT / "scripts/build-release-remotely.sh").read_text(encoding="utf-8")
        m_blk = re.search(r"<<'PY_REMOTE_BUILD'\n(.*?)\nPY_REMOTE_BUILD\n", src, re.S)
        self.assertIsNotNone(m_blk, "F-16: could not extract PY_REMOTE_BUILD block")
        py_src = m_blk.group(1)
        m_iso = re.search(r"(def _parse_iso_utc\(.*?def reconcile_pending_dispatch\(.*?return 'pending', '', '', [^\n]+\n)", py_src, re.S)
        self.assertIsNotNone(m_iso, "F-16: could not extract reconcile_pending_dispatch")

        import datetime
        fake_payload = json.dumps(
            {
                "total_count": 0,
                "workflow_runs": [
                    {"id": 101, "head_sha": "a" * 40, "display_title": "Build [tok-f16]", "created_at": "2026-12-28T10:00:00Z", "html_url": "https://example.test/101"},
                    {"id": 102, "head_sha": "b" * 40, "display_title": "Other", "created_at": "2026-12-28T09:00:00Z", "html_url": "https://example.test/102"},
                ],
            }
        )
        ns = {
            "datetime": datetime,
            "json": json,
            "os": os,
            "re": re,
            "target_repo": "xykong/flux-markdown",
            "expected_commit": "a" * 40,
            "remaining_budget": lambda: 60.0,
            "run_bounded": lambda _argv: (0, fake_payload, ""),
        }
        exec("from __future__ import annotations\n" + m_iso.group(1), ns)
        os.environ["FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE"] = "2"
        try:
            res = ns["reconcile_pending_dispatch"]("tok-f16", "2026-12-28T10:00:00Z")
            self.assertEqual(res[0], "transient-error", f"F-16: contradictory full page must fail as transient-error, got {res!r}")
        finally:
            os.environ.pop("FLUX_TEST_REMOTE_DISPATCH_PAGE_SIZE", None)

    # ------------------------------------------------------------------
    # F-17 (P2): Standalone generate-appcast.sh rejects duplicate keys in release manifests
    # ------------------------------------------------------------------
    def test_f17_generate_appcast_manifest_preflight_rejects_duplicate_json_keys(self) -> None:
        src = (ROOT / "scripts/generate-appcast.sh").read_text(encoding="utf-8")
        m = re.search(r"<<'PY_VERIFY_MANIFEST_DMG'\n(.*?)\nPY_VERIFY_MANIFEST_DMG\n", src, re.S)
        self.assertIsNotNone(m)
        with tempfile.TemporaryDirectory(prefix="flux-r46-f17-") as d:
            tmp = Path(d)
            art = tmp / "build/artifacts"
            art.mkdir(parents=True)
            good_sha = "b" * 64
            bad_sha = "a" * 64
            py_f = tmp / "check_mf.py"
            py_f.write_text(m.group(1), encoding="utf-8")

            (art / "release-manifest-v1.0.1.json").write_text(
                f'{{"version":"1.0.1","sha256":{{"a.dmg":"{bad_sha}","a.dmg":"{good_sha}"}}}}\n',
                encoding="utf-8",
            )
            r1 = subprocess.run([sys.executable, "-B", str(py_f), str(tmp), "1.0.1", good_sha], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r1.returncode, 0, "F-17: duplicate nested sha256 key must be rejected")
            self.assertIn("Duplicate JSON key", r1.stderr)

            (art / "release-manifest-v1.0.1.json").unlink()
            (art / "release-manifest.json").write_text(
                f'{{"version":"0.0.1","version":"1.0.1","sha256":{{"a.dmg":"{good_sha}"}}}}\n',
                encoding="utf-8",
            )
            r2 = subprocess.run([sys.executable, "-B", str(py_f), str(tmp), "1.0.1", good_sha], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r2.returncode, 0, "F-17: duplicate top-level key in latest manifest must be rejected")
            self.assertIn("Duplicate JSON key", r2.stderr)

    # ------------------------------------------------------------------
    # F-18 (P2): verify-release-correction.py freezes baseline local hashes & rejects same-size byte swap
    # ------------------------------------------------------------------
    def test_f18_verify_release_correction_catches_equal_length_local_byte_swap_on_null_digest(self) -> None:
        helper = ROOT / "scripts/verify-release-correction.py"
        src = helper.read_text(encoding="utf-8")
        self.assertNotRegex(src, r"(?m)^\s*assert\b", "verify-release-correction.py must contain ZERO assert statements")

        with tempfile.TemporaryDirectory(prefix="flux-r46-f18-") as d:
            tmp = Path(d)
            hdir = tmp / "hist"
            hdir.mkdir()
            local_dmg = tmp / "FluxMarkdown.dmg"
            local_dmg.write_bytes(b"0123456789ab")
            hist_rel = {
                "id": 1001,
                "tag_name": "v1.2.3",
                "target_commitish": "master",
                "name": "v1.2.3",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-12-28T00:00:00Z",
                "body": "Old body",
                "assets": [{"id": 7, "name": "FluxMarkdown.dmg", "size": 12, "digest": None}],
            }
            (hdir / "release-before.json").write_text(json.dumps(hist_rel), encoding="utf-8")
            (hdir / "release-current.json").write_text(json.dumps(hist_rel), encoding="utf-8")
            (hdir / "release-after.json").write_text(json.dumps(dict(hist_rel, body="New body")), encoding="utf-8")
            (hdir / "notes-after.md").write_text("New body", encoding="utf-8")

            r_prep = subprocess.run(
                [sys.executable, "-B", str(helper), "prepare-release-patch", "--dir", str(hdir),
                 "--allow-unavailable-digest", "--verified-asset-file", f"FluxMarkdown.dmg={local_dmg}"],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_prep.returncode, 0, r_prep.stderr)
            self.assertTrue((hdir / "verified-baseline-assets.json").is_file())

            local_dmg.write_bytes(b"XXXXXXXXXXXX")
            r_swap = subprocess.run(
                [sys.executable, "-B", str(helper), "verify-release-readback", "--dir", str(hdir),
                 "--allow-unavailable-digest", "--verified-asset-file", f"FluxMarkdown.dmg={local_dmg}"],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_swap.returncode, 0, "F-18: equal-length local byte swap must fail readback")
            self.assertIn("changed unexpectedly", r_swap.stderr)

            (hdir / "verified-baseline-assets.json").unlink()
            r_no_base = subprocess.run(
                [sys.executable, "-B", str(helper), "verify-release-readback", "--dir", str(hdir),
                 "--allow-unavailable-digest", "--verified-asset-file", f"FluxMarkdown.dmg={local_dmg}"],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_no_base.returncode, 0, "F-18: missing frozen baseline must fail closed")

    # ------------------------------------------------------------------
    # F-19 (P2): Cask heredoc examples pass resume & remote finalization while true duplicates fail
    # ------------------------------------------------------------------
    def test_f19_cask_heredoc_examples_ignored_across_resume_and_finalization(self) -> None:
        upd_src = (ROOT / "scripts/update-homebrew-cask.sh").read_text(encoding="utf-8")
        pub_src = (ROOT / "scripts/publish-release.sh").read_text(encoding="utf-8")
        m_upd = re.search(r"<<'PY_RECONCILE_CASK_SHA'\n(.*?)\nPY_RECONCILE_CASK_SHA\n", upd_src, re.S)
        self.assertIsNotNone(m_upd)
        self.assertIn("def _parse_top_level_cask_meta(", pub_src)

        sha_real = "a" * 64
        sha_example = "f" * 64
        cask_with_heredoc = textwrap.dedent(f"""
            cask "flux-markdown" do
              version "1.2.3"
              sha256 "{sha_real}"

              url "https://github.com/xykong/flux-markdown/releases/download/v#{{version}}/FluxMarkdown.dmg"
              caveats <<~EOS
                Example only:
                  version "9.9.9"
                  sha256 "{sha_example}"
              EOS
            end
        """)
        cask_dup = cask_with_heredoc.replace('url "', f'sha256 "{sha_example}"\n  url "')

        with tempfile.TemporaryDirectory(prefix="flux-r46-f19-") as d:
            tmp = Path(d)
            tap_p = tmp / "tap.rb"
            off_p = tmp / "off.rb"
            tap_p.write_text(cask_with_heredoc, encoding="utf-8")
            off_p.write_text(cask_with_heredoc, encoding="utf-8")
            py_u = tmp / "reconcile.py"
            py_u.write_text(m_upd.group(1), encoding="utf-8")

            r_ok = subprocess.run([sys.executable, "-B", str(py_u), str(tap_p), str(off_p), sha_real], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, f"F-19: heredoc example must pass resume check: {r_ok.stderr}")

            off_p.write_text(cask_dup, encoding="utf-8")
            r_dup = subprocess.run([sys.executable, "-B", str(py_u), str(tap_p), str(off_p), sha_real], capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_dup.returncode, 0, "F-19: true top-level duplicate sha256 must still fail")

            m_fn = re.search(r"(def _parse_top_level_cask_meta\(.*?return top_versions, top_hashes\n)", pub_src, re.S)
            self.assertIsNotNone(m_fn)
            ns: dict = {"re": re}
            exec("from __future__ import annotations\n" + m_fn.group(1), ns)
            self.assertEqual(ns["_parse_top_level_cask_meta"](cask_with_heredoc), (["1.2.3"], [sha_real]))
            self.assertEqual(ns["_parse_top_level_cask_meta"](cask_dup), (["1.2.3"], [sha_real, sha_example]))

    # ------------------------------------------------------------------
    # F-20 (P2): AUTO_UPDATE.md Section 2.2 aborts immediately on failed intermediate command
    # ------------------------------------------------------------------
    def test_f20_auto_update_preview_stops_immediately_on_failed_npm_ci(self) -> None:
        doc = (ROOT / "docs/user/AUTO_UPDATE.md").read_text(encoding="utf-8")
        idx = doc.index("### 2.2")
        m = re.search(r"```bash\n(.*?)\n```", doc[idx:], re.S)
        self.assertIsNotNone(m)
        block = m.group(1)
        self.assertNotIn(") || preview_rc=$?", block, "F-20: must not disable set -e via || on subshell")
        self.assertIn("trap cleanup_preview EXIT", block)

        with tempfile.TemporaryDirectory(prefix="flux-r46-f20-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            repo.mkdir()
            _git(repo, "init", "-b", "master")
            _git(repo, "config", "user.name", "Test")
            _git(repo, "config", "user.email", "test@example.com")
            ver = "1.25.310"
            (repo / ".version").write_text(f"{ver}\n", encoding="utf-8")
            (repo / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/verify-release-correction.py", repo / "scripts/verify-release-correction.py")
            gen_marker = tmp / "gen-called.txt"
            _make_exec(repo / "scripts/generate-appcast.sh", f'#!/bin/bash\necho called > "{gen_marker}"\nexit 0\n')
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "init")
            _git(repo, "tag", f"v{ver}")
            dmg_dir = repo / "build/artifacts" / f"v{ver}"
            dmg_dir.mkdir(parents=True)
            dmg = dmg_dir / "FluxMarkdown.dmg"
            dmg.write_bytes(b"DMG")
            sha = hashlib.sha256(b"DMG").hexdigest()
            (repo / "build/artifacts" / f"release-manifest-v{ver}.json").write_text(
                json.dumps({"version": ver, "dmg_path": str(dmg), "sha256": {str(dmg): sha}}), encoding="utf-8"
            )
            fake_bin = tmp / "bin"
            _make_exec(fake_bin / "npm", "#!/bin/bash\nexit 23\n")
            r = subprocess.run(
                ["/bin/bash", "-c", block],
                cwd=repo,
                env=_clean_git_env(PATH=f"{fake_bin}:{os.environ['PATH']}"),
                capture_output=True, text=True, timeout=25,
            )
            self.assertEqual(r.returncode, 23, f"F-20: expected npm failure code 23, got {r.returncode}: {r.stderr}")
            self.assertFalse(gen_marker.exists(), "F-20: generate-appcast.sh must NEVER run after npm ci fails")

    # ------------------------------------------------------------------
    # F-21 & F-22 (P2): diagnose-update.sh enforces CAPTURE_DEADLINE_MS in finalization & logs failed validator status
    # ------------------------------------------------------------------
    def test_f21_f22_diagnose_update_finalization_deadline_and_validator_failure_recording(self) -> None:
        src = (ROOT / "scripts/diagnose-update.sh").read_text(encoding="utf-8")
        self.assertIn('CAPTURE_DEADLINE_MS="$pkg_dl_ms" capture_stdout_only incident-summary', src)
        self.assertIn('CAPTURE_DEADLINE_MS="$pkg_dl_ms" capture final-integrity', src)
        self.assertIn('CAPTURE_DEADLINE_MS="$pkg_dl_ms" capture_process_snapshot final-processes', src)
        self.assertIn("incidentsValidateStage=validate-incidents", src)
        self.assertIn("incidentsSummaryForcedCleanup=true", src)

        with tempfile.TemporaryDirectory(prefix="flux-r46-f21-f22-") as d:
            tmp = Path(d)
            for val_rc in (1, 123):
                s_sess = tmp / f"sess-{val_rc}.txt"
                s_chk = tmp / f"chk-{val_rc}.txt"
                s_inc = tmp / f"inc-{val_rc}.json"
                s_inc.write_text('{"stale":true}', encoding="utf-8")
                probe = textwrap.dedent(f"""
                    val_rc={val_rc}
                    if [ "$val_rc" -eq 124 ]; then
                      :
                    else
                      /bin/rm -f "{s_inc}"
                      printf 'incidentsSummaryUnavailable=true\\nincidentsValidateStage=validate-incidents\\nincidentsValidateExit=%s\\n' "$val_rc" >> "{s_sess}"
                      if [ "$val_rc" -eq 123 ]; then
                        printf 'incidentsSummaryForcedCleanup=true\\n' >> "{s_sess}"
                      fi
                      printf 'incidentsSummaryUnavailable=true stage=validate-incidents exit=%s\\n' "$val_rc" >> "{s_chk}"
                    fi
                """)
                subprocess.run(["/bin/bash", "-c", probe], check=True)
                self.assertFalse(s_inc.exists())
                self.assertIn(f"incidentsValidateExit={val_rc}", s_sess.read_text(encoding="utf-8"))
                self.assertIn(f"stage=validate-incidents exit={val_rc}", s_chk.read_text(encoding="utf-8"))

    # ------------------------------------------------------------------
    # F-23 (P2): diagnose-quicklook-session.sh preserves unresolved PGID ledger even when fallback ZIP succeeds
    # ------------------------------------------------------------------
    def test_f23_diagnose_quicklook_session_preserves_pgids_on_fallback_zip_success(self) -> None:
        src = (ROOT / "scripts/diagnose-quicklook-session.sh").read_text(encoding="utf-8")
        m = re.search(r"unset FLUX_PKG_UNRESOLVED_PGID_FILE(.*?)ZIP creation failed", src, re.S)
        self.assertIsNotNone(m)
        body = m.group(1)
        idx_recheck = body.find("local zip_cleanup_safe=1")
        idx_branch = body.find('if [ "$zip_create_rc" -eq 0 ]')
        self.assertGreater(idx_recheck, 0)
        self.assertLess(idx_recheck, idx_branch, "F-23: packaging ownership recheck must run before ZIP success branch")
        success_branch = body[idx_branch:].split("\n else\n", 1)[0]
        self.assertIn("archive-preserved-pgids=%s", success_branch)

    # ------------------------------------------------------------------
    # F-24 (P2): verify_truncation.sh dynamically derives log timeout & supervisor ceilings from PREVIEW_WAIT
    # ------------------------------------------------------------------
    def test_f24_verify_truncation_scales_log_and_ql_ceilings_for_long_preview_wait(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f24-") as d:
            tmp = Path(d)
            big_md = tmp / "big.md"
            big_md.write_bytes(b"a" * 2100000)
            log_args_file = tmp / "log-args.txt"
            log_shim = _make_exec(
                tmp / "fake-log",
                f'#!/bin/bash\nprintf "%s\\n" "$@" > "{log_args_file}"\n'
                'for ((i=1; i<=$#; i++)); do\n'
                '  if [ "${!i}" = "--predicate" ]; then\n'
                '    j=$((i+1)); pred="${!j}"\n'
                '  fi\n'
                'done\n'
                'tok=$(printf "%s" "$pred" | sed -n \'s/.*CONTAINS "\\([^"]*\\)".*/\\1/p\')\n'
                'sleep 2.2\n'
                'ts=$(date "+%Y-%m-%d %H:%M:%S.000")\n'
                'printf "%s Df MarkdownPreview[1:1] [com.markdownquicklook.app:MarkdownPreview] FluxQuickLookTruncation token=%s attempt=11111111-1111-1111-1111-111111111111 truncated=true readLimit=2097152 fileSize=2100000\\n" "$ts" "$tok"\n'
                'exit 0\n',
            )
            ql_shim = _make_exec(tmp / "fake-qlmanage", "#!/bin/bash\nsleep 0.1\nexit 0\n")

            r = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/verify_truncation.sh"), str(big_md)],
                env=_clean_git_env(
                    FLUX_TRUNCATION_PREVIEW_WAIT="20",
                    FLUX_LOG_BIN=str(log_shim),
                    FLUX_QLMANAGE_BIN=str(ql_shim),
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(r.returncode, 0, f"F-24: preview wait 20s must not timeout:\n{r.stdout}\n{r.stderr}")
            args = log_args_file.read_text(encoding="utf-8").splitlines()
            t_idx = args.index("--timeout")
            self.assertGreaterEqual(int(args[t_idx + 1]), 25, f"F-24: log --timeout must scale >= 25 for 20s wait, got {args[t_idx + 1]}")

    # ------------------------------------------------------------------
    # F-25, F-26, F-27 (P2): asset-closure.py checks raw-text inline style, HTML <img>/<source>, & standalone CSS manifest entries
    # ------------------------------------------------------------------
    def test_f25_f26_f27_asset_closure_rawtext_style_html_images_and_standalone_css_entry(self) -> None:
        ac = _load_module("ac_for_r46", ROOT / "scripts/issue64/asset-closure.py")

        def _make_minimal_bundle(root: Path, index_html: str, extra_manifest: dict | None = None, extra_files: dict[str, bytes] | None = None) -> tuple[Path, Path]:
            renderer = root / "web-renderer"
            lic_src = renderer / "public/licenses"
            lic_src.mkdir(parents=True, exist_ok=True)
            glyph_src = renderer / "node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic"
            glyph_src.mkdir(parents=True, exist_ok=True)

            bundle = root / "dist"
            (bundle / "assets").mkdir(parents=True, exist_ok=True)
            (bundle / ".vite").mkdir(parents=True, exist_ok=True)
            (bundle / "licenses").mkdir(parents=True, exist_ok=True)

            for lic in ac.MANDATORY_LICENSES:
                (lic_src / lic).write_text(f"License {lic}\n", encoding="utf-8")
                (bundle / "licenses" / lic).write_text(f"License {lic}\n", encoding="utf-8")

            manifest = {
                "index.html": {
                    "file": "assets/index.js",
                    "isEntry": True,
                    "imports": ["_renderer-compat.js"],
                    "dynamicImports": [],
                },
                "_renderer-compat.js": {
                    "file": "assets/renderer-compat.js",
                },
            }
            (bundle / "assets/index.js").write_text("console.log('ok');\n", encoding="utf-8")
            (bundle / "assets/renderer-compat.js").write_text("globalThis.__ok=1;\n", encoding="utf-8")
            for gname in sorted(ac.MANDATORY_MATHJAX_GLYPH_MODULES):
                (glyph_src / gname).write_text("export default {};\n", encoding="utf-8")
                mkey = f"node_modules/@mathjax/mathjax-newcm-font/mjs/svg/dynamic/{gname}"
                out_f = f"assets/glyph-{gname}"
                manifest["index.html"]["dynamicImports"].append(mkey)
                manifest[mkey] = {"file": out_f}
                (bundle / out_f).write_text("export default {};\n", encoding="utf-8")
            if extra_manifest:
                manifest.update(extra_manifest)
            if extra_files:
                for rel, data in extra_files.items():
                    p = bundle / rel
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(data)
            (bundle / ".vite/manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            (bundle / "index.html").write_text(index_html, encoding="utf-8")
            return bundle, renderer

        base_head = '<!doctype html><html><head><script type="module" src="assets/index.js"></script></head><body>'
        base_tail = "</body></html>"

        with tempfile.TemporaryDirectory(prefix="flux-r46-f25-") as d:
            tmp = Path(d)
            for tag in ("textarea", "iframe"):
                b_miss, r_miss = _make_minimal_bundle(
                    tmp / f"{tag}-miss",
                    f'{base_head}<{tag} style="background:url(assets/missing.png)"></{tag}>{base_tail}',
                )
                with self.assertRaises(ValueError, msg=f"F-25: missing style url on <{tag}> must fail"):
                    ac.verify_bundle(b_miss, r_miss)
                b_ok, r_ok = _make_minimal_bundle(
                    tmp / f"{tag}-ok",
                    f'{base_head}<{tag} style="background:url(assets/bg.png)"></{tag}>{base_tail}',
                    extra_files={"assets/bg.png": b"\x89PNG\r\n\x1a\n"},
                )
                ac.verify_bundle(b_ok, r_ok)
            b_inert, r_inert = _make_minimal_bundle(
                tmp / "inert",
                f'{base_head}<template><textarea style="background:url(assets/missing.png)"></textarea></template>{base_tail}',
            )
            ac.verify_bundle(b_inert, r_inert)

        with tempfile.TemporaryDirectory(prefix="flux-r46-f26-") as d:
            tmp = Path(d)
            b_img_miss, r_img_miss = _make_minimal_bundle(
                tmp / "img-miss",
                f'{base_head}<img src="assets/missing-logo.png">{base_tail}',
            )
            with self.assertRaises(ValueError, msg="F-26: missing <img src> must fail"):
                ac.verify_bundle(b_img_miss, r_img_miss)

            b_ref, r_ref = _make_minimal_bundle(
                tmp / "img-ref",
                f'{base_head}<picture><source srcset="assets/hero-1x.png 1x, assets/hero-2x.png 2x"><img src="assets/logo.png"></picture>{base_tail}',
                extra_files={
                    "assets/hero-1x.png": b"1X",
                    "assets/hero-2x.png": b"2X",
                    "assets/logo.png": b"LOGO",
                },
            )
            pkg = tmp / "packaged"
            shutil.copytree(b_ref, pkg)
            ac.verify_bundle(pkg, r_ref, reference_dist=b_ref)
            (pkg / "assets/hero-2x.png").unlink()
            with self.assertRaises(ValueError, msg="F-26: image missing from packaged copy must fail"):
                ac.verify_bundle(pkg, r_ref, reference_dist=b_ref)

        with tempfile.TemporaryDirectory(prefix="flux-r46-f27-") as d:
            tmp = Path(d)
            b_css_miss, r_css_miss = _make_minimal_bundle(
                tmp / "css-miss",
                f"{base_head}{base_tail}",
                extra_manifest={"styles.css": {"file": "assets/styles.css", "isEntry": True}},
                extra_files={"assets/styles.css": b'@import "./nested.css";\nbody{background:url(missing-img.png);}\n'},
            )
            with self.assertRaises(ValueError, msg="F-27: standalone CSS entry with missing import/url must fail"):
                ac.verify_bundle(b_css_miss, r_css_miss)

            b_css_ok, r_css_ok = _make_minimal_bundle(
                tmp / "css-ok",
                f"{base_head}{base_tail}",
                extra_manifest={"styles.css": {"file": "assets/styles.css", "isEntry": True}},
                extra_files={
                    "assets/styles.css": b'@import "./nested.css";\nbody{background:url(ok-img.png);}\n',
                    "assets/nested.css": b"h1{color:red;}\n",
                    "assets/ok-img.png": b"PNG",
                },
            )
            ac.verify_bundle(b_css_ok, r_css_ok)

    # ------------------------------------------------------------------
    # F-28 (P2): go/check.cjs drains VM microtasks before inspecting location.replace calls
    # ------------------------------------------------------------------
    def test_f28_go_check_catches_queued_microtask_redirects_in_classic_and_module_modes(self) -> None:
        js = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const chk = require({json.dumps(str(ROOT / 'go/check.cjs'))});
            const shipping = require('node:fs').readFileSync({json.dumps(str(ROOT / 'go/redirect.js'))}, 'utf8');
            for (const isModule of [false, true]) {{
              const dupCalls = chk.runRedirectCodes([{{
                code: shipping + "\\nPromise.resolve().then(() => location.replace('https://late.example'));",
                isModule,
              }}], '?u=1001');
              assert.deepEqual(dupCalls, ['https://t.xykong.cc/p/1001', 'https://late.example']);

              const unknownCalls = chk.runRedirectCodes([{{
                code: shipping + "\\nqueueMicrotask(() => location.replace('https://spurious.example'));",
                isModule,
              }}], '?u=9999');
              assert.deepEqual(unknownCalls, ['https://spurious.example']);
            }}
            console.log('F28_OK');
        """)
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("F28_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-29 & F-30 (P2): label-merged-pr.yml handles colon after unquoted revert & symmetric uncertainty boundaries
    # ------------------------------------------------------------------
    def test_f29_f30_label_merged_pr_revert_colon_and_symmetric_uncertainty_clauses(self) -> None:
        js = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const fs = require('node:fs');
            const wfText = fs.readFileSync({json.dumps(str(ROOT / '.github/workflows/label-merged-pr.yml'))}, 'utf8');
            const m = wfText.match(/script:\\s*\\|\\n([\\s\\S]+)$/);
            assert(m, 'Missing script block');
            const lines = m[1].split('\\n');
            const minIndent = Math.min(...lines.filter(l => l.trim()).map(l => l.match(/^ */)[0].length));
            const scriptSrc = lines.map(l => l.slice(minIndent)).join('\\n');
            const AsyncFunction = Object.getPrototypeOf(async function () {{}}).constructor;
            const runScript = new AsyncFunction('github', 'context', 'core', scriptSrc);
            async function runBody(body) {{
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
                  pull_request: {{ number: 460, merged: true, base: {{ ref: 'master' }}, body }},
                }},
              }};
              await runScript(github, context, {{ setFailed: m => {{ throw new Error(m); }} }});
              return labeled;
            }}
            (async () => {{
              assert.deepEqual(await runBody('Revert: the commit that fixed #12. Fixes #13.'), [13]);
              assert.deepEqual(await runBody('Revert: fixes #12.'), []);
              assert.deepEqual(await runBody('Undo: PR #9 that closed #12. Resolves #14.'), [14]);

              assert.deepEqual(await runBody('Fixes #57 (maybe), closes #58.'), [58]);
              assert.deepEqual(await runBody('This may fix #11, and this resolves #12.'), [12]);
              assert.deepEqual(await runBody('Fixes #58, closes #57 (maybe).'), [58]);
              assert.deepEqual(await runBody('This resolves #12, and this may fix #11.'), [12]);
              assert.deepEqual(await runBody('This may fix #11 and resolve #12.'), []);
              console.log('F29_F30_OK');
            }})().catch(e => {{ console.error(e); process.exit(1); }});
        """)
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("F29_F30_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-31 (P2): ql-bench.sh rejects non-finite/non-positive timeouts & late group drains
    # ------------------------------------------------------------------
    def test_f31_ql_bench_rejects_invalid_timeout_and_late_group_drain(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f31-") as d:
            tmp = Path(d)
            marker = tmp / "ql-called.txt"
            fake_ql = _make_exec(tmp / "fake-qlmanage", f'#!/bin/bash\necho "$@" >> "{marker}"\nexit 0\n')
            for bad_to in ("0", "-1", "nan", "inf", "abc"):
                r = subprocess.run(
                    ["/usr/bin/env", "bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), "--iterations", "1", "--warmup", "0", "--fixture", "01-"],
                    env=_clean_git_env(
                        FLUX_QLMANAGE_BIN=str(fake_ql),
                        FLUX_QL_BENCH_TIMEOUT_SECONDS=bad_to,
                        FLUX_QL_BENCH_RESULTS_DIR=str(tmp / "res"),
                    ),
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r.returncode, 0, f"F-31: invalid timeout {bad_to!r} must fail")
                self.assertFalse(marker.exists(), f"F-31: invalid timeout {bad_to!r} must fail before invoking qlmanage")

            # R61 B-F17: Write a genuine valid 1x1 PNG thumbnail inside the test double so the
            # fast control succeeds and the late-worker failure proves timeout / forced-cleanup
            # rejection (NOT an unrelated missing-thumbnail error)!
            png_helper = (
                "import os, struct, sys, zlib\n"
                "from pathlib import Path\n"
                "def _chunk(tag, data):\n"
                "    return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data) & 0xFFFFFFFF)\n"
                "PNG_1X1 = (\n"
                "    b'\\x89PNG\\r\\n\\x1a\\n'\n"
                "    + _chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 2, 0, 0, 0))\n"
                "    + _chunk(b'IDAT', zlib.compress(b'\\x00\\xff\\x00\\x00'))\n"
                "    + _chunk(b'IEND', b'')\n"
                ")\n"
                "out_dir = None\n"
                "fixture = None\n"
                "args = sys.argv[1:]\n"
                "i = 0\n"
                "while i < len(args):\n"
                "    if args[i] == '-o' and i + 1 < len(args):\n"
                "        out_dir = args[i + 1]; i += 2\n"
                "    elif args[i] in ('-s',):\n"
                "        i += 2\n"
                "    elif args[i].startswith('-'):\n"
                "        i += 1\n"
                "    else:\n"
                "        fixture = args[i]; i += 1\n"
                "if out_dir and fixture:\n"
                "    Path(out_dir).mkdir(parents=True, exist_ok=True)\n"
                "    (Path(out_dir) / (Path(fixture).name + '.png')).write_bytes(PNG_1X1)\n"
            )
            png_writer = tmp / "write_valid_png.py"
            png_writer.write_text(png_helper, encoding="utf-8")

            fast_ql = _make_exec(
                tmp / "fast-qlmanage",
                '#!/bin/bash\n'
                'if [ "$1" = "-r" ]; then exit 0; fi\n'
                f'"{sys.executable}" -B "{png_writer}" "$@"\n'
                'exit 0\n',
            )
            res_fast = tmp / "res-fast"
            r_fast = subprocess.run(
                ["/usr/bin/env", "bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), "--iterations", "1", "--warmup", "0", "--fixture", "01-"],
                env=_clean_git_env(
                    FLUX_QLMANAGE_BIN=str(fast_ql),
                    FLUX_QL_BENCH_TIMEOUT_SECONDS="2.0",
                    FLUX_QL_RESET_SLEEP_SECONDS="0",
                    FLUX_QL_BENCH_RESULTS_DIR=str(res_fast),
                ),
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(
                r_fast.returncode, 0,
                f"R61 B-F17: fast PNG control must succeed:\n{r_fast.stdout}\n{r_fast.stderr}",
            )
            self.assertTrue((res_fast / "ql-bench-latest.json").is_file(), "Fast control must publish latest result")

            ready_marker = tmp / "late-child.ready"
            late_ql = _make_exec(
                tmp / "late-qlmanage",
                '#!/bin/bash\n'
                'if [ "$1" = "-r" ]; then exit 0; fi\n'
                f'"{sys.executable}" -B "{png_writer}" "$@"\n'
                f'"{sys.executable}" -B -c "from pathlib import Path; import time; Path({str(ready_marker)!r}).write_text(\'ready\'); time.sleep(3.0)" >/dev/null 2>&1 &\n'
                f'for _ in $(seq 1 50); do [ -f "{ready_marker}" ] && break; sleep 0.01; done\n'
                'exit 0\n',
            )
            res_late = tmp / "res-late"
            r_late = subprocess.run(
                ["/usr/bin/env", "bash", str(ROOT / "benchmark/ql-bench/ql-bench.sh"), "--iterations", "1", "--warmup", "0", "--fixture", "01-"],
                env=_clean_git_env(
                    FLUX_QLMANAGE_BIN=str(late_ql),
                    FLUX_QL_BENCH_TIMEOUT_SECONDS="0.45",
                    FLUX_QL_RESET_SLEEP_SECONDS="0",
                    FLUX_QL_BENCH_RESULTS_DIR=str(res_late),
                ),
                capture_output=True, text=True, timeout=20,
            )
            combined_late = (r_late.stdout or "") + "\n" + (r_late.stderr or "")
            self.assertNotEqual(r_late.returncode, 0, f"F-31: late group drain must fail benchmark:\n{combined_late}")
            self.assertTrue(
                ("forced cleanup" in combined_late) or ("timed out" in combined_late) or ("did not quiesce" in combined_late),
                f"R61 B-F17: expected timeout or forced-cleanup diagnostic, got:\n{combined_late}",
            )
            self.assertNotIn("thumbnail", combined_late.lower(), f"R61 B-F17: must NOT fail on missing thumbnail:\n{combined_late}")
            self.assertFalse((res_late / "ql-bench-latest.json").exists(), "R61 B-F17: failed late-worker run must not publish a sample")

    # ------------------------------------------------------------------
    # F-32, F-33, F-35, F-36 (P2/P3): Test runner & runbook hardening invariants
    # ------------------------------------------------------------------
    def test_f32_f33_f35_f36_test_runners_and_runbook_hardening(self) -> None:
        r21 = (ROOT / "scripts/tests/round21-scripts-hardening.test.py").read_text(encoding="utf-8")
        self.assertIn("lock_path = apps / '.flux-install.flock'", r21)
        self.assertIn("R46 F-32 positive control", r21)

        rp_src = (ROOT / "scripts/tests/release-publication.test.py").read_text(encoding="utf-8")
        ac_src = (ROOT / "scripts/tests/appcast-generation.test.py").read_text(encoding="utf-8")
        self.assertIn("res_p203 = self.run_publish(", rp_src)
        self.assertIn("res_p204 = self.run_publish(", rp_src)
        self.assertIn("gd = min(deadline, time.monotonic() + 0.15)", rp_src)
        self.assertIn("gd = min(deadline, time.monotonic() + 0.15)", ac_src)

        rb = (ROOT / "docs/release/RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        self.assertIn("publish_rc=6", rb)
        self.assertIn("pending-manual-finalization", rb)
        self.assertIn("退出 6", rb)
        self.assertIn('./scripts/publish-release.sh --expected-version "$release_version"', rb)

    # ------------------------------------------------------------------
    # F-34 (P2): test-recent-document-history.sh enforces bounded probe timeout & group drain
    # ------------------------------------------------------------------
    def test_f34_recent_document_history_script_times_out_hung_probe_and_drains_group(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f34-sh-") as d:
            tmp = Path(d)
            child_pid_file = tmp / "child.pid"
            hung_bin = _make_exec(
                tmp / "hung-probe",
                f'#!/bin/bash\n'
                f'"{sys.executable}" -c "import os, time; open({str(child_pid_file)!r}, \'w\').write(str(os.getpid())); time.sleep(30)" >/dev/null 2>&1 &\n'
                'sleep 30\n',
            )
            t0 = time.monotonic()
            r = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/test-recent-document-history.sh")],
                cwd=ROOT,
                env=_clean_git_env(
                    FLUX_RECENT_DOC_PROBE_BIN=str(hung_bin),
                    FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS="0.5",
                ),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r.returncode, 124, f"F-34: hung probe must exit 124:\n{r.stdout}\n{r.stderr}")
            self.assertLess(elapsed, 6.0)
            if child_pid_file.is_file():
                cpid = int(child_pid_file.read_text(encoding="utf-8").strip())
                with self.assertRaises(ProcessLookupError, msg="F-34: background descendant must be reaped"):
                    os.kill(cpid, 0)

    # ------------------------------------------------------------------
    # F-37 (P3): check-links.sh rejects directory image targets in both modes while allowing same-line directory links
    # ------------------------------------------------------------------
    def test_f37_check_links_rejects_directory_image_while_allowing_directory_link_on_same_line(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r46-f37-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            repo.mkdir()
            _git(repo, "init", "-b", "master")
            _git(repo, "config", "user.name", "Test")
            _git(repo, "config", "user.email", "test@example.com")
            (repo / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/check-links.sh", repo / "scripts/check-links.sh")
            (repo / "assets").mkdir()
            (repo / "assets/icon.png").write_bytes(b"PNG")
            (repo / "web-renderer").mkdir()
            os.symlink(ROOT / "web-renderer/node_modules", repo / "web-renderer/node_modules")

            (repo / "README.md").write_text("See [assets](assets/) and ![logo](assets/)\n", encoding="utf-8")
            _git(repo, "add", "scripts/check-links.sh", "assets/icon.png", "README.md")
            _git(repo, "commit", "-m", "init")

            r_tracked = subprocess.run(["/bin/bash", "scripts/check-links.sh"], cwd=repo, env=_clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_tracked.returncode, 0, "F-37 tracked: directory image must fail")
            self.assertIn("IMAGE NOT A FILE", r_tracked.stderr)

            r_explicit = subprocess.run(["/bin/bash", "scripts/check-links.sh", "README.md"], cwd=repo, env=_clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertNotEqual(r_explicit.returncode, 0, "F-37 explicit: directory image must fail")
            self.assertIn("IMAGE NOT A FILE", r_explicit.stderr)

            (repo / "README.md").write_text("See [assets](assets/) and ![logo](assets/icon.png)\n", encoding="utf-8")
            r_ok_t = subprocess.run(["/bin/bash", "scripts/check-links.sh"], cwd=repo, env=_clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ok_t.returncode, 0, r_ok_t.stdout + r_ok_t.stderr)
            r_ok_e = subprocess.run(["/bin/bash", "scripts/check-links.sh", "README.md"], cwd=repo, env=_clean_git_env(), capture_output=True, text=True, timeout=20)
            self.assertEqual(r_ok_e.returncode, 0, r_ok_e.stdout + r_ok_e.stderr)


if __name__ == "__main__":
    unittest.main()
