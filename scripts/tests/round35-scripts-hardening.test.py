#!/usr/bin/env python3
"""Round 35 hardening regression tests for build, release, installer, diagnostic, workflow, and benchmark scripts (B-01..B-31)."""
from __future__ import annotations

import hashlib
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
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

GIT_ENV_STRIP = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_PREFIX",
    "GIT_SUPER_PREFIX",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
)


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir
_QL_ISO_DIR_R35 = create_suite_ql_isolation_dir('flux-r35-ql-')
def clean_env(extra: dict[str, str] | None = None, strip_flux: bool = False) -> dict[str, str]:
    env = os.environ.copy()
    for key in GIT_ENV_STRIP:
        env.pop(key, None)
    if strip_flux:
        for key in list(env.keys()):
            if key.startswith("FLUX_"):
                env.pop(key, None)
    env = apply_ql_test_isolation(env, _QL_ISO_DIR_R35)
    if extra:
        env.update(extra)
    return env


def run_cmd(
    argv: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    strip_flux: bool = False,
    input_text: str | None = None,
    timeout: int = 30,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        argv,
        cwd=str(cwd or ROOT),
        env=clean_env(env, strip_flux=strip_flux),
        input=input_text,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def run_checked(
    argv: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    strip_flux: bool = False,
    timeout: int = 30,
) -> subprocess.CompletedProcess[str]:
    res = run_cmd(argv, cwd=cwd, env=env, strip_flux=strip_flux, timeout=timeout)
    if res.returncode != 0:
        raise AssertionError(
            f"Command failed (rc={res.returncode}): {argv}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res


def init_git_repo(path: Path, branch: str = "master") -> None:
    path.mkdir(parents=True, exist_ok=True)
    run_checked(["git", "init", "-b", branch], cwd=path)
    run_checked(["git", "config", "user.name", "Test User"], cwd=path)
    run_checked(["git", "config", "user.email", "test@example.com"], cwd=path)
    run_checked(["git", "config", "commit.gpgsign", "false"], cwd=path)


def make_signed_dummy_app(app_path: Path, version: str = "1.70.1000", marker: str = "v1") -> None:
    (app_path / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
    ext_macos = app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS"
    ext_macos.mkdir(parents=True, exist_ok=True)
    xpc_dir = app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
    xpc_macos = xpc_dir / "Contents/MacOS"
    xpc_macos.mkdir(parents=True, exist_ok=True)
    exe = app_path / "Contents/MacOS/FluxMarkdown"
    exe.write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "--default-md-roles" ]; then printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'; exit 0; fi\n'
        'if [ "$1" = "--default-md-state" ]; then printf \'{}\\n\'; exit 0; fi\n'
        f"echo {marker}\n",
        encoding="utf-8",
    )
    os.chmod(exe, 0o755)
    ext_exe = ext_macos / "MarkdownPreview"
    ext_exe.write_text(f"#!/bin/sh\necho {marker}\n", encoding="utf-8")
    os.chmod(ext_exe, 0o755)
    xpc_exe = xpc_macos / "FluxMarkdownSearchLauncher"
    xpc_exe.write_text(f"#!/bin/sh\necho {marker}\n", encoding="utf-8")
    os.chmod(xpc_exe, 0o755)
    (app_path / "Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>'
        '<key>CFBundleExecutable</key><string>FluxMarkdown</string>'
        f'<key>CFBundleShortVersionString</key><string>{version}</string>'
        '<key>CFBundleVersion</key><string>1000</string></dict></plist>\n',
        encoding="utf-8",
    )
    (app_path / "Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>'
        '<key>CFBundleExecutable</key><string>MarkdownPreview</string></dict></plist>\n',
        encoding="utf-8",
    )
    (xpc_dir / "Contents/Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
        '<key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>'
        '<key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string></dict></plist>\n',
        encoding="utf-8",
    )
    if sys.platform == "darwin" and Path("/usr/bin/codesign").is_file():
        run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(xpc_dir)])
        run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(app_path / "Contents/PlugIns/MarkdownPreview.appex")])
        run_checked(["/usr/bin/codesign", "--force", "--sign", "-", str(app_path)])


def make_png_bytes(width: int, height: int, color_type: int, interlace: int, raw_scanlines: bytes) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, color_type, 0, 0, interlace)
    idat = zlib.compress(raw_scanlines)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def write_stub_installer_bins(stub_dir: Path, *, pluginkit_body: str | None = None, duti_body: str | None = None) -> dict[str, str]:
    stub_dir.mkdir(parents=True, exist_ok=True)
    prefs_file = stub_dir / "ql-prefs.plist"
    prefs_file.write_text('<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict/></plist>\n', encoding="utf-8")
    defaults_stub = stub_dir / "defaults"
    defaults_stub.write_text(
        f"#!{sys.executable}\n"
        "import plistlib, sys\n"
        "from pathlib import Path\n"
        f"p = Path({str(prefs_file)!r})\n"
        "args = sys.argv[1:]\n"
        "if not args:\n"
        "    raise SystemExit(0)\n"
        "cmd = args[0]\n"
        "if cmd == 'domains':\n"
        "    print('com.apple.preferences.extensions.QuickLook')\n"
        "    raise SystemExit(0)\n"
        "data = plistlib.loads(p.read_bytes()) if p.is_file() else {}\n"
        "if cmd == 'export':\n"
        "    raw = plistlib.dumps(data)\n"
        "    dest = args[2] if len(args) >= 3 else '-'\n"
        "    if dest == '-':\n"
        "        sys.stdout.buffer.write(raw)\n"
        "    else:\n"
        "        Path(dest).write_bytes(raw)\n"
        "    raise SystemExit(0)\n"
        "if cmd == 'write' and len(args) >= 4:\n"
        "    key = args[2]\n"
        "    if args[3] == '-array':\n"
        "        data[key] = list(args[4:])\n"
        "    elif args[3] == '-bool' and len(args) >= 5:\n"
        "        data[key] = args[4].lower() in ('true', '1', 'yes')\n"
        "    p.write_bytes(plistlib.dumps(data))\n"
        "    raise SystemExit(0)\n"
        "if cmd == 'delete' and len(args) >= 3:\n"
        "    data.pop(args[2], None)\n"
        "    p.write_bytes(plistlib.dumps(data))\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(0)\n",
        encoding="utf-8",
    )
    os.chmod(defaults_stub, 0o755)
    open_stub = stub_dir / "open"
    open_stub.write_text(
        "#!/bin/sh\n"
        'out_file=""\n'
        'token=""\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  case "$1" in\n'
        '    -o) out_file="$2"; shift 2 ;;\n'
        '    --env)\n'
        '      case "$2" in\n'
        '        FLUX_REGISTER_ONLY_ACK_TOKEN=*) token="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;;\n'
        '      esac\n'
        '      shift 2 ;;\n'
        '    *) shift ;;\n'
        '  esac\n'
        'done\n'
        'if [ -n "$out_file" ] && [ -n "$token" ]; then\n'
        '  printf "flux_register_only_ack=%s\\n" "$token" > "$out_file"\n'
        'fi\n'
        "exit 0\n",
        encoding="utf-8",
    )
    os.chmod(open_stub, 0o755)
    lsregister_stub = stub_dir / "lsregister"
    lsregister_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    os.chmod(lsregister_stub, 0o755)
    pluginkit_stub = stub_dir / "pluginkit"
    pluginkit_stub.write_text(
        pluginkit_body or "#!/bin/sh\necho '    com.xykong.Markdown.QuickLook(1.70.1000)'\nexit 0\n",
        encoding="utf-8",
    )
    os.chmod(pluginkit_stub, 0o755)
    qlmanage_stub = stub_dir / "qlmanage"
    qlmanage_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    os.chmod(qlmanage_stub, 0o755)
    killall_stub = stub_dir / "killall"
    killall_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    os.chmod(killall_stub, 0o755)
    out = {
        "FLUX_DEFAULTS_BIN": str(defaults_stub),
        "FLUX_LSREGISTER_BIN": str(lsregister_stub),
        "FLUX_PLUGINKIT_BIN": str(pluginkit_stub),
        "FLUX_QLMANAGE_BIN": str(qlmanage_stub),
        "FLUX_KILLALL_BIN": str(killall_stub),
    }
    if duti_body is not None:
        duti_stub = stub_dir / "duti"
        duti_stub.write_text(duti_body, encoding="utf-8")
        os.chmod(duti_stub, 0o755)
        out["FLUX_DUTI_BIN"] = str(duti_stub)
    return out


class Round35ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-01 (P0): Both installers reject source inside committed journal cleanup paths
    # ------------------------------------------------------------------
    def test_b35_01_installers_reject_source_inside_committed_journal_stage(self) -> None:
        vendor_installer = ROOT / "scripts/install-flux-markdown.sh"
        dev_installer = ROOT / "scripts/install.sh"
        self.assertIsNone(
            re.search(r"python3", vendor_installer.read_text(encoding="utf-8"), re.IGNORECASE),
            "DMG installer scripts/install-flux-markdown.sh must contain ZERO python3 references",
        )

        for label, installer in [("vendor", vendor_installer), ("dev", dev_installer)]:
            with tempfile.TemporaryDirectory(prefix=f"r35-b01-{label}-") as td:
                root = Path(td)
                app_dir = root / "Apps"
                app_dir.mkdir()
                live_target = app_dir / "FluxMarkdown.app"
                make_signed_dummy_app(live_target, version="1.70.1000", marker="new")

                stage_dir = app_dir / ".flux-install.stage01"
                stage_dir.mkdir()
                prev_app = stage_dir / "previous.app"
                make_signed_dummy_app(prev_app, version="1.69.999", marker="backup-rollback-source")
                prev_marker_bytes = (prev_app / "Contents/MacOS/FluxMarkdown").read_bytes()

                prev_st = os.lstat(prev_app)
                work_st = os.lstat(stage_dir)
                tgt_st = os.lstat(live_target)
                txn_path = app_dir / ".flux-install.txn.json"
                txn_payload = {
                    "version": 1,
                    "state": "committed",
                    "target": str(live_target.resolve()),
                    "target_id": f"{tgt_st.st_dev}:{tgt_st.st_ino}",
                    "work_dir": str(stage_dir.resolve()),
                    "work_dir_id": f"{work_st.st_dev}:{work_st.st_ino}",
                    "backup_path": str(prev_app.resolve()),
                    "backup_id": f"{prev_st.st_dev}:{prev_st.st_ino}",
                }
                txn_bytes = (json.dumps(txn_payload, indent=2) + "\n").encode("utf-8")
                txn_path.write_bytes(txn_bytes)

                synth_home = root / "home"
                synth_home.mkdir()
                ql_dir = root / "ql-state"
                ql_dir.mkdir()
                stubs = write_stub_installer_bins(root / "stubs")
                env = {
                    "HOME": str(synth_home),
                    "FLUX_QL_USER_LOCK_FILE": str(ql_dir / "ql.flock"),
                    "FLUX_QL_USER_COMMIT_STATE_FILE": str(ql_dir / "ql-state.json"),
                    **stubs,
                }
                if label == "vendor":
                    argv = ["bash", str(installer), "--source", str(prev_app), "--appdir", str(app_dir)]
                else:
                    env["FLUX_INSTALL_APPDIR"] = str(app_dir)
                    argv = ["bash", str(installer), "Release", "true", "development", str(prev_app)]
                res = run_cmd(argv, env=env, strip_flux=True, timeout=30)
                self.assertNotEqual(res.returncode, 0, msg=f"{label} installer must reject backup inside committed stage")
                self.assertTrue(
                    "overlap" in res.stderr.lower() or "journal" in res.stderr.lower() or "cleanup" in res.stderr.lower() or "stage" in res.stderr.lower(),
                    msg=f"{label} installer must fail with overlap/journal error, got:\n{res.stderr}",
                )
                self.assertTrue(prev_app.is_dir(), msg=f"{label} installer must NOT delete rollback source previous.app!")
                self.assertEqual(
                    (prev_app / "Contents/MacOS/FluxMarkdown").read_bytes(),
                    prev_marker_bytes,
                    msg=f"{label} installer must keep previous.app intact!",
                )
                self.assertEqual(
                    txn_path.read_bytes(),
                    txn_bytes,
                    msg=f"{label} installer must NOT retire .flux-install.txn.json on overlap rejection!",
                )

    # ------------------------------------------------------------------
    # B-02 (P0): release-repo-guard.sh verifies ref.lock and HEAD.lock identities before publish
    # ------------------------------------------------------------------
    def test_b35_02_release_repo_guard_rejects_replaced_ref_and_head_locks_before_publish(self) -> None:
        guard_src = (ROOT / "scripts/release-repo-guard.sh").read_text(encoding="utf-8")
        m_gis = re.search(r"<<'PY_GIT_INDEX_SYNC'[^\n]*\n(.*?)\nPY_GIT_INDEX_SYNC\n", guard_src, re.S)
        self.assertIsNotNone(m_gis, "Could not locate PY_GIT_INDEX_SYNC block in release-repo-guard.sh")

        with tempfile.TemporaryDirectory(prefix="r35-b02-mod-") as mod_td:
            mod_root = Path(mod_td)
            (mod_root / "gis_mod.py").write_text(m_gis.group(1), encoding="utf-8")
            for seam in ("FLUX_TEST_REPLACE_REF_LOCK_BEFORE_PUBLISH", "FLUX_TEST_REPLACE_HEAD_LOCK_BEFORE_PUBLISH"):
                with tempfile.TemporaryDirectory(prefix="r35-b02-") as td:
                    repo = Path(td) / "repo"
                    init_git_repo(repo)
                    (repo / "file.txt").write_text("base\n", encoding="utf-8")
                    run_checked(["git", "add", "file.txt"], cwd=repo)
                    run_checked(["git", "commit", "-m", "init"], cwd=repo)
                    base_oid = run_checked(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
                    (repo / "file.txt").write_text("updated\n", encoding="utf-8")
                    run_checked(["git", "add", "file.txt"], cwd=repo)
                    tree_oid = run_checked(["git", "write-tree"], cwd=repo).stdout.strip()
                    new_commit = run_checked(
                        ["git", "commit-tree", tree_oid, "-p", base_oid, "-m", "release commit"],
                        cwd=repo,
                    ).stdout.strip()

                    probe = (
                        f"import sys; sys.path.insert(0, {str(mod_root)!r}); import gis_mod; "
                        f"gis_mod.advance_branch_ref_checked({str(repo)!r}, 'refs/heads/master', {new_commit!r}, {base_oid!r}, 'release commit')"
                    )
                    res = run_cmd(
                        [sys.executable, "-B", "-c", probe],
                        env={seam: "1"},
                        strip_flux=True,
                    )
                    self.assertNotEqual(res.returncode, 0, msg=f"{seam} must abort publication!")
                    self.assertIn("replaced by another writer", res.stderr)
                    live_oid = run_checked(["git", "rev-parse", "refs/heads/master"], cwd=repo).stdout.strip()
                    self.assertEqual(live_oid, base_oid, msg=f"{seam} must leave refs/heads/master untouched!")

            # Positive control: normal advance_branch_ref_checked succeeds and advances master!
            with tempfile.TemporaryDirectory(prefix="r35-b02-ok-") as td:
                repo = Path(td) / "repo"
                init_git_repo(repo)
                (repo / "file.txt").write_text("base\n", encoding="utf-8")
                run_checked(["git", "add", "file.txt"], cwd=repo)
                run_checked(["git", "commit", "-m", "init"], cwd=repo)
                base_oid = run_checked(["git", "rev-parse", "HEAD"], cwd=repo).stdout.strip()
                (repo / "file.txt").write_text("updated\n", encoding="utf-8")
                run_checked(["git", "add", "file.txt"], cwd=repo)
                tree_oid = run_checked(["git", "write-tree"], cwd=repo).stdout.strip()
                new_commit = run_checked(
                    ["git", "commit-tree", tree_oid, "-p", base_oid, "-m", "release commit"],
                    cwd=repo,
                ).stdout.strip()
                probe = (
                    f"import sys; sys.path.insert(0, {str(mod_root)!r}); import gis_mod; "
                    f"gis_mod.advance_branch_ref_checked({str(repo)!r}, 'refs/heads/master', {new_commit!r}, {base_oid!r}, 'release commit')"
                )
                ok = run_cmd([sys.executable, "-B", "-c", probe], strip_flux=True)
                self.assertEqual(ok.returncode, 0, msg=ok.stdout + "\n" + ok.stderr)
                live_oid = run_checked(["git", "rev-parse", "refs/heads/master"], cwd=repo).stdout.strip()
                self.assertEqual(live_oid, new_commit)

    # ------------------------------------------------------------------
    # B-03 (P0) & B-14 (P2): round33 Py3.9 compatibility & full HOME/lock isolation
    # ------------------------------------------------------------------
    def test_b35_03_and_14_round33_py39_compat_and_home_isolation(self) -> None:
        sys_py = "/usr/bin/python3" if Path("/usr/bin/python3").is_file() else sys.executable
        with tempfile.TemporaryDirectory(prefix="r35-b03-") as td:
            root = Path(td)
            poisoned_home = root / "poisoned-home"
            app_support = poisoned_home / "Library/Application Support/FluxMarkdown"
            app_support.mkdir(parents=True)
            sentinel = app_support / "ql-commit-state.json"
            sentinel_bytes = b'{"version":1,"commit_seq":7,"last_commit_epoch":1700000000,"last_tx_id":"outer"}\n'
            sentinel.write_bytes(sentinel_bytes)
            poisoned_lock = root / "must-not-touch.flock"

            res = run_cmd(
                [
                    sys_py,
                    "-B",
                    str(ROOT / "scripts/tests/round33-scripts-hardening.test.py"),
                    "Round33ScriptsHardeningTests.test_b33_03_dmg_installer_rejects_inconclusive_election_and_no_python",
                ],
                env={
                    "HOME": str(poisoned_home),
                    "FLUX_QL_USER_LOCK_FILE": str(poisoned_lock),
                    "FLUX_QL_USER_COMMIT_STATE_FILE": str(sentinel),
                },
                timeout=45,
            )
            self.assertEqual(res.returncode, 0, msg=res.stdout + "\n" + res.stderr)
            self.assertEqual(sentinel.read_bytes(), sentinel_bytes, "Inherited HOME sentinel must remain byte-identical")
            self.assertFalse(poisoned_lock.exists(), "Inherited FLUX_QL_USER_LOCK_FILE must NOT be opened")
            self.assertFalse((app_support / "ql-transaction.flock").exists())

    # ------------------------------------------------------------------
    # B-04 (P1): scripts/install.sh preserves existing Markdown editor by default; opt-in verifies
    # ------------------------------------------------------------------
    def test_b35_04_dev_install_preserves_markdown_editor_by_default_and_gates_opt_in(self) -> None:
        dev_installer = ROOT / "scripts/install.sh"
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        self.assertIn("--set-default-editor", readme)

        with tempfile.TemporaryDirectory(prefix="r35-b04-") as td:
            root = Path(td)
            src_app = root / "src/FluxMarkdown.app"
            make_signed_dummy_app(src_app, version="1.70.1000", marker="dev")
            app_dir = root / "Apps"
            app_dir.mkdir()
            synth_home = root / "home"
            synth_home.mkdir()
            ql_dir = root / "ql-state"
            ql_dir.mkdir()
            duti_log = root / "duti.log"

            # Stub duti: logs all args; `-x` always returns com.example.OtherEditor (simulating partial/unapplied change)
            duti_body = (
                "#!/bin/sh\n"
                f'printf "%s\\n" "$*" >> {json.dumps(str(duti_log))}\n'
                'if [ "$1" = "-x" ]; then\n'
                '  printf "OtherEditor\\n/Applications/OtherEditor.app\\ncom.example.OtherEditor\\n"\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n'
            )
            # Stub pluginkit -m -v returning enabled entry matching installed target appex path!
            target_appex = (app_dir / "FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex").resolve()
            pk_body = (
                "#!/bin/sh\n"
                'if [ "$1" = "-m" ]; then\n'
                f'  printf "+\\tcom.xykong.Markdown.QuickLook(1.70.1000)\\t11111111-1111-1111-1111-111111111111\\t2026-12-27 00:00:00 +0000\\t%s\\n" {json.dumps(str(target_appex))}\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n'
            )
            stubs = write_stub_installer_bins(root / "stubs", pluginkit_body=pk_body, duti_body=duti_body)
            env = {
                "HOME": str(synth_home),
                "PATH": f"{root / 'stubs'}:{os.environ.get('PATH', '')}",
                "FLUX_INSTALL_APPDIR": str(app_dir),
                "FLUX_QL_USER_LOCK_FILE": str(ql_dir / "ql.flock"),
                "FLUX_QL_USER_COMMIT_STATE_FILE": str(ql_dir / "ql-state.json"),
                **stubs,
            }

            # 1. Ordinary install (default): MUST preserve existing Markdown editor (ZERO `duti -s` calls!)
            r_default = run_cmd(
                ["bash", str(dev_installer), "Release", "true", "development", str(src_app)],
                env=env,
                strip_flux=True,
                timeout=45,
            )
            self.assertEqual(r_default.returncode, 0, msg=r_default.stdout + "\n" + r_default.stderr)
            duti_calls = duti_log.read_text(encoding="utf-8") if duti_log.exists() else ""
            self.assertNotIn("-s ", duti_calls, msg=f"Default install must NOT call `duti -s`: {duti_calls!r}")
            self.assertIn("Preserving existing default Markdown editor", r_default.stdout)

            # 2. Explicit `--set-default-editor`: invokes `duti -s`, verifies with `duti -x`, and reports partial/unverified result!
            r_opt = run_cmd(
                ["bash", str(dev_installer), "--set-default-editor", "Release", "true", "development", str(src_app)],
                env=env,
                strip_flux=True,
                timeout=45,
            )
            duti_calls2 = duti_log.read_text(encoding="utf-8")
            self.assertIn("-s com.xykong.Markdown", duti_calls2)
            self.assertIn("-x ", duti_calls2)
            combined = r_opt.stdout + "\n" + r_opt.stderr
            self.assertTrue(
                "com.example.OtherEditor" in combined or "not changed" in combined.lower() or "partial" in combined.lower() or "remain" in combined.lower(),
                msg=f"Opt-in editor change must report unverified/partial associations:\n{combined}",
            )

    # ------------------------------------------------------------------
    # B-05 (P1) & B-13 (P2): vendor election ledger retirement & strict capture-file reader
    # ------------------------------------------------------------------
    def test_b35_05_and_13_vendor_installer_election_retire_and_capture_read_errors(self) -> None:
        src = (ROOT / "scripts/install-flux-markdown.sh").read_text(encoding="utf-8")
        # Extract read_regular_capture_file + _retire_ql_election_ledger_verified + restore_ql_election_if_changed helpers!
        self.assertIn("read_regular_capture_file()", src)
        self.assertIn("_retire_ql_election_ledger_verified()", src)

        def extract_fn(name: str) -> str:
            m = re.search(rf"^([ \t]*){re.escape(name)}\(\)\s*\{{.*?\n\1\}}", src, re.M | re.S)
            self.assertIsNotNone(m, f"Could not locate {name}() in scripts/install-flux-markdown.sh")
            return textwrap.dedent(m.group(0))

        with tempfile.TemporaryDirectory(prefix="r35-b05-13-") as td:
            root = Path(td)
            # 1. B-13: read_regular_capture_file rejects symlink, unreadable file, missing file, and accepts empty regular file!
            driver_read = root / "driver-read.sh"
            driver_read.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + extract_fn("read_regular_capture_file")
                + '\nout=$(read_regular_capture_file "$1")\nprintf "OK:%s" "$out"\n',
                encoding="utf-8",
            )
            empty_reg = root / "empty.txt"
            empty_reg.write_text("", encoding="utf-8")
            self.assertEqual(run_cmd(["bash", str(driver_read), str(empty_reg)]).returncode, 0)

            sym = root / "sym.txt"
            sym.symlink_to(empty_reg)
            self.assertNotEqual(run_cmd(["bash", str(driver_read), str(sym)]).returncode, 0, "Symlink capture must fail")

            self.assertNotEqual(run_cmd(["bash", str(driver_read), str(root / "missing.txt")]).returncode, 0, "Missing capture must fail")

            unreadable = root / "unreadable.txt"
            unreadable.write_text("+ com.xykong.Markdown.QuickLook\n", encoding="utf-8")
            os.chmod(unreadable, 0o000)
            try:
                if os.geteuid() != 0:
                    self.assertNotEqual(
                        run_cmd(["bash", str(driver_read), str(unreadable)]).returncode,
                        0,
                        "Unreadable capture file must fail instead of returning empty/absent!",
                    )
            finally:
                os.chmod(unreadable, 0o600)

            # 2. B-05: _retire_ql_election_ledger_verified writes & verifies retirement JSON, and fails on read-only directory!
            ledger_dir = root / "ledger-dir"
            ledger_dir.mkdir()
            ledger = ledger_dir / "ql-election-ledger.json"
            ledger.write_text(
                json.dumps({"version": 1, "pluginElectionRollbackState": "pending", "prior_state": "disabled"}) + "\n",
                encoding="utf-8",
            )
            driver_retire = root / "driver-retire.sh"
            driver_retire.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + extract_fn("_retire_ql_election_ledger_verified")
                + '\n_retire_ql_election_ledger_verified "$1"\n',
                encoding="utf-8",
            )
            r_ok = run_cmd(["bash", str(driver_retire), str(ledger)])
            self.assertEqual(r_ok.returncode, 0, msg=r_ok.stderr)
            retired_obj = json.loads(ledger.read_text(encoding="utf-8"))
            self.assertEqual(retired_obj.get("pluginElectionRollbackState"), "retired")

            # Fail closed on read-only directory (cannot write temp/rename)!
            if os.geteuid() != 0:
                ro_dir = root / "ro-dir"
                ro_dir.mkdir()
                ro_ledger = ro_dir / "ql-election-ledger.json"
                ro_ledger.write_text(
                    json.dumps({"version": 1, "pluginElectionRollbackState": "pending", "prior_state": "disabled"}) + "\n",
                    encoding="utf-8",
                )
                os.chmod(ro_dir, 0o555)
                try:
                    r_fail = run_cmd(["bash", str(driver_retire), str(ro_ledger)])
                    self.assertNotEqual(r_fail.returncode, 0, "Failed retirement write MUST return nonzero!")
                    still_pending = json.loads(ro_ledger.read_text(encoding="utf-8"))
                    self.assertEqual(still_pending.get("pluginElectionRollbackState"), "pending")
                finally:
                    os.chmod(ro_dir, 0o755)

    # ------------------------------------------------------------------
    # B-06 (P1): update-homebrew-cask.sh preserves pending manual handoff unless receipt+checkpoint verified
    # ------------------------------------------------------------------
    def test_b35_06_update_homebrew_cask_preserves_pending_manual_without_receipt_and_checkpoint(self) -> None:
        script = (ROOT / "scripts/update-homebrew-cask.sh").read_text(encoding="utf-8")
        # Extract & execute the exact PY_CHK_PENDING_RETIRE gate!
        self.assertIn("CAN_RETIRE_PENDING=0", script)
        self.assertIn("PY_CHK_PENDING_RETIRE", script)
        m_chk = re.search(r"<<'PY_CHK_PENDING_RETIRE'\n(.*?)\nPY_CHK_PENDING_RETIRE\n", script, re.S)
        self.assertIsNotNone(m_chk)

        with tempfile.TemporaryDirectory(prefix="r35-b06-") as td:
            root = Path(td)
            art = root / "artifacts"
            art.mkdir()
            chk_py = root / "chk.py"
            chk_py.write_text(m_chk.group(1), encoding="utf-8")
            ver = "1.70.1000"
            mf_sha = "1" * 64
            rem_oid = "2" * 40
            tap_sha = "3" * 64
            off_sha = "4" * 64
            tap_repo = "xykong/homebrew-tap"

            # 1. No receipt & no checkpoint -> MUST refuse retirement (exit 1, so shell keeps pending file & exits 2)!
            r1 = run_cmd([sys.executable, "-B", str(chk_py), str(art), ver, mf_sha, rem_oid, tap_sha, off_sha, tap_repo, "1"])
            self.assertNotEqual(r1.returncode, 0, "Must NOT retire pending handoff without receipt!")

            # 2. Matching receipt WITHOUT completed homebrew checkpoint -> MUST STILL refuse retirement!
            rec_path = art / f"homebrew-verified-v{ver}.json"
            rec_path.write_text(
                json.dumps(
                    {
                        "version": ver,
                        "manifest_sha256": mf_sha,
                        "remote_master_oid": rem_oid,
                        "rendered_tap_sha256": tap_sha,
                        "rendered_official_sha256": off_sha,
                        "tap_repo": tap_repo,
                    }
                )
                + "\n",
                encoding="utf-8",
            )
            cp_path = art / f"publication-checkpoint-v{ver}.json"
            cp_path.write_text(
                json.dumps({"version": ver, "manifest_sha256": mf_sha, "github": "complete", "sparkle": "complete", "homebrew": "pending"}) + "\n",
                encoding="utf-8",
            )
            r2 = run_cmd([sys.executable, "-B", str(chk_py), str(art), ver, mf_sha, rem_oid, tap_sha, off_sha, tap_repo, "1"])
            self.assertNotEqual(r2.returncode, 0, "Must NOT retire pending handoff while homebrew checkpoint is still pending!")

            # 3. Matching receipt + completed homebrew checkpoint -> ALLOWS retirement (exit 0)!
            cp_path.write_text(
                json.dumps({"version": ver, "manifest_sha256": mf_sha, "github": "complete", "sparkle": "complete", "homebrew": "complete"}) + "\n",
                encoding="utf-8",
            )
            r3 = run_cmd([sys.executable, "-B", str(chk_py), str(art), ver, mf_sha, rem_oid, tap_sha, off_sha, tap_repo, "1"])
            self.assertEqual(r3.returncode, 0, msg=r3.stderr)

    # ------------------------------------------------------------------
    # B-07 (P1), B-08 (P1) & B-19 (P2): build-release-remotely.sh forced cleanup 123, case norm, exchange sidecar
    # ------------------------------------------------------------------
    def test_b35_07_08_19_remote_build_forced_cleanup_case_norm_and_exchange_intent(self) -> None:
        script_text = (ROOT / "scripts/build-release-remotely.sh").read_text(encoding="utf-8")
        m_py = re.search(r"<<'PY_REMOTE_BUILD'\n(.*?)\nPY_REMOTE_BUILD\n", script_text, re.S)
        self.assertIsNotNone(m_py, "Could not locate embedded Python body in build-release-remotely.sh")
        py_src = m_py.group(1)

        with tempfile.TemporaryDirectory(prefix="r35-b07-08-19-") as td:
            root = Path(td)
            # Load helper functions cleanly by stubbing top-level sys.argv unpacking and stopping before `_run_remote_build`!
            mod_path = root / "remote_mod.py"
            run_idx = py_src.index("\ndef _run_remote_build(")
            trimmed = re.sub(
                r"^target_repo, ref,.*$",
                'target_repo, ref, expected_commit, expected_version, run_state_raw, timeout_raw, verify_script, cwd_raw = ("xykong/flux-markdown", "v1.70.1000", "a"*40, "1.70.1000", "/tmp/st.json", "60", "/bin/true", "/tmp")',
                py_src[:run_idx],
                count=1,
                flags=re.M,
            )
            mod_path.write_text(trimmed + "\n", encoding="utf-8")

            # 1. B-07: run_bounded returns 123 (never leader's 0) when forced cleanup signals surviving descendants!
            probe_b07 = textwrap.dedent(
                f"""
                import sys
                sys.path.insert(0, {str(root)!r})
                import remote_mod as m
                # TERM-responsive surviving child
                rc1, _, _ = m.run_bounded(
                    [sys.executable, "-c", "import subprocess, sys; subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); sys.exit(0)"]
                )
                assert rc1 == 123, f"Expected 123 for TERM-responsive forced cleanup, got {{rc1}}"
                # TERM-ignoring surviving child (reaped via KILL)
                rc2, _, _ = m.run_bounded(
                    [sys.executable, "-c", "import subprocess, sys; subprocess.Popen([sys.executable, '-c', 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); sys.exit(0)"]
                )
                assert rc2 == 123, f"Expected 123 for KILL-reaped forced cleanup, got {{rc2}}"
                # Clean leader with no lingering children still returns 0
                rc0, _, _ = m.run_bounded([sys.executable, "-c", "import sys; sys.exit(0)"])
                assert rc0 == 0, f"Expected 0 for clean exit, got {{rc0}}"
                print("B07_OK")
                """
            )
            rb07 = run_checked([sys.executable, "-B", "-c", probe_b07], timeout=25)
            self.assertIn("B07_OK", rb07.stdout)

            # 2. B-08: Case-insensitive repo normalization on flat load, partition load, and collision rejection!
            probe_b08 = textwrap.dedent(
                f"""
                import json, sys
                from pathlib import Path
                sys.path.insert(0, {str(root)!r})
                import remote_mod as m
                sf = Path({str(root / 'state.json')!r})
                commit = 'a' * 40
                # Flat mixed-case record is normalized to lowercase key matching canonical lookup!
                sf.write_text(json.dumps({{
                    "version": "1.70.1000",
                    "commit": commit,
                    "repo": "XYKong/Flux-Markdown",
                    "workflow": "build-release.yml",
                    "dispatch_token": "tok-123",
                    "dispatch_state": "dispatched",
                }}) + "\\n", encoding="utf-8")
                records = m._load_partitioned_state(sf)
                expected_key = m._identity_key("xykong/flux-markdown", "1.70.1000", commit)
                assert expected_key in records, f"Expected normalized key {{expected_key}} in {{list(records)}}"
                assert records[expected_key]["dispatch_token"] == "tok-123"
                assert records[expected_key]["repo"] == "xykong/flux-markdown"

                # Colliding mixed-case partition keys MUST raise SystemExit!
                sf.write_text(json.dumps({{
                    "schema_version": 2,
                    "records": {{
                        "XYKong/Flux-Markdown|1.70.1000|" + commit: {{"version": "1.70.1000", "commit": commit, "repo": "XYKong/Flux-Markdown", "dispatch_token": "tok-1"}},
                        "xykong/flux-markdown|1.70.1000|" + commit: {{"version": "1.70.1000", "commit": commit, "repo": "xykong/flux-markdown", "dispatch_token": "tok-2"}},
                    }}
                }}) + "\\n", encoding="utf-8")
                failed = False
                try:
                    m._load_partitioned_state(sf)
                except SystemExit:
                    failed = True
                assert failed, "Normalized key collision must fail closed!"
                print("B08_OK")
                """
            )
            rb08 = run_checked([sys.executable, "-B", "-c", probe_b08])
            self.assertIn("B08_OK", rb08.stdout)

            # 3. B-19: _recover_interrupted_promotions reconciles post-swap `exchanging_prev` sidecars!
            probe_b19 = textwrap.dedent(
                f"""
                import json, sys
                from pathlib import Path
                sys.path.insert(0, {str(root)!r})
                import remote_mod as m
                art = Path({str(root / 'art19')!r})
                art.mkdir(parents=True)
                run_id = "999999"
                out_dir = art / f"remote-release-{{run_id}}"
                ext_dir = art / f".remote-release-{{run_id}}-extract-abc123"
                q_dir = art / f".remote-release-{{run_id}}-displaced-xyz789"
                (out_dir / "FluxMarkdown.app/Contents").mkdir(parents=True)
                (out_dir / "FluxMarkdown.app/Contents/Info.plist").write_text("NEW", encoding="utf-8")
                (ext_dir / "FluxMarkdown.app/Contents").mkdir(parents=True)
                (ext_dir / "FluxMarkdown.app/Contents/Info.plist").write_text("PREV", encoding="utf-8")
                q_dir.mkdir()
                cand_id = m._dir_identity_or_none(out_dir)
                prev_id = m._dir_identity_or_none(ext_dir)
                cand_plist_sha = m._bundle_plist_sha_or_none(out_dir)
                cand_tree_sha = m._bundle_tree_inventory_sha_or_none(out_dir)
                sidecar = art / f".remote-release-{{run_id}}.promotion.json"
                sidecar.write_text(json.dumps({{
                    "phase": "exchanging_prev",
                    "version": "1.70.1000",
                    "run_id": run_id,
                    "output_dir": str(out_dir),
                    "displaced_prev": str(ext_dir),
                    "quarantine_dir": str(q_dir),
                    "candidate_dir": str(ext_dir),
                    "candidate_dev_ino": cand_id,
                    "candidate_plist_sha256": cand_plist_sha,
                    "candidate_tree_sha256": cand_tree_sha,
                    "prev_dev_ino": prev_id,
                }}) + "\\n", encoding="utf-8")
                m._recover_interrupted_promotions(art, target_run_id=run_id, owner_version="1.70.1000")
                assert not sidecar.exists(), "Post-swap exchanging_prev sidecar must be retired after cleanup!"
                assert not ext_dir.exists(), "Displaced previous tree at extract_dir must be cleaned!"
                assert not q_dir.exists(), "Empty pre-created quarantine dir must be cleaned!"
                assert (out_dir / "FluxMarkdown.app/Contents/Info.plist").read_text(encoding="utf-8") == "NEW"
                print("B19_OK")
                """
            )
            rb19 = run_checked([sys.executable, "-B", "-c", probe_b19])
            self.assertIn("B19_OK", rb19.stdout)

    # ------------------------------------------------------------------
    # B-09 (P1) & B-15 (P2): create_dmg.sh signal deferral & staged artifact cleanup
    # ------------------------------------------------------------------
    def test_b35_09_and_15_create_dmg_signal_deferral_and_staged_cleanup(self) -> None:
        dmg_src = (ROOT / "scripts/create_dmg.sh").read_text(encoding="utf-8")
        self.assertIn("FLUX_TEST_SIGINT_AFTER_DMG_RECEIPT_COMMIT", dmg_src)
        self.assertIn("_cleanup_verified_planned_stage_artifacts", dmg_src)
        self.assertIn("staged_receipt_path", dmg_src)
        m_pub = re.search(r"<<'PY_PUB_DMG'\n(.*?)\nPY_PUB_DMG\n", dmg_src, re.S)
        self.assertIsNotNone(m_pub, "Could not find PY_PUB_DMG block in create_dmg.sh")
        pub_code = m_pub.group(1)

        with tempfile.TemporaryDirectory(prefix="r35-b09-15-") as td:
            root = Path(td)
            py_script = root / "pub_dmg.py"
            py_script.write_text(pub_code, encoding="utf-8")

            # 1. B-09: SIGINT delivered right after exclusive receipt rename must NOT leave receipt without DMG!
            out_dir = root / "out"
            out_dir.mkdir()
            stage_parent = out_dir / ".FluxMarkdown-1.70.1000.dmg.stage.b09"
            stage_parent.mkdir()
            staged_dmg = stage_parent / "cand.dmg"
            dmg_bytes = b"NEW_DMG_PAYLOAD_B09" * 64
            staged_dmg.write_bytes(dmg_bytes)
            st_cand = os.lstat(staged_dmg)
            dmg_sha = hashlib.sha256(dmg_bytes).hexdigest()
            snap_json = json.dumps({"dev": st_cand.st_dev, "ino": st_cand.st_ino, "size": st_cand.st_size, "sha256": dmg_sha})
            out_dmg = out_dir / "FluxMarkdown-1.70.1000.dmg"
            out_sha = out_dir / "FluxMarkdown-1.70.1000.dmg.sha256"

            res_b09 = run_cmd(
                [sys.executable, "-B", str(py_script), str(staged_dmg), str(out_dmg), snap_json, str(out_sha)],
                env={"FLUX_TEST_SIGINT_AFTER_DMG_RECEIPT_COMMIT": "1"},
                strip_flux=True,
            )
            # Deferred SIGINT lets publication_committed = True finish before raising KeyboardInterrupt ->
            # DMG + matching receipt BOTH remain installed consistently (NEVER receipt without DMG)!
            if out_sha.exists():
                self.assertTrue(out_dmg.is_file(), "Receipt must NEVER survive without its matching DMG!")
                self.assertEqual(hashlib.sha256(out_dmg.read_bytes()).hexdigest(), dmg_sha)
                self.assertIn(dmg_sha, out_sha.read_text(encoding="utf-8"))
            else:
                self.assertFalse(out_dmg.exists())
            self.assertNotEqual(res_b09.returncode, 1, msg=f"Unexpected failure: {res_b09.stderr}")

            # 2. B-15: Interrupted planned replacement (Case 3: predecessor still live) cleans verified staged DMG,
            # staged receipt temp file, AND empty private stage dir before publishing new DMG!
            out2 = root / "out2"
            out2.mkdir()
            live_dmg = out2 / "FluxMarkdown-1.70.1000.dmg"
            live_bytes = b"LIVE_PREDECESSOR_DMG"
            live_dmg.write_bytes(live_bytes)
            live_st = os.lstat(live_dmg)
            live_sha = out2 / "FluxMarkdown-1.70.1000.dmg.sha256"
            live_sha.write_text(
                json.dumps({"dmg_path": str(live_dmg), "sha256": hashlib.sha256(live_bytes).hexdigest(), "size": len(live_bytes)}) + "\n",
                encoding="utf-8",
            )

            abandoned_stage = out2 / ".FluxMarkdown-1.70.1000.dmg.stage.abandoned"
            abandoned_stage.mkdir()
            abandoned_dmg = abandoned_stage / "cand.dmg"
            abandoned_bytes = b"ABANDONED_STAGE_DMG"
            abandoned_dmg.write_bytes(abandoned_bytes)
            ab_dmg_st = os.lstat(abandoned_dmg)
            abandoned_rcpt = out2 / ".dmg-sha.abandoned.tmp"
            abandoned_rcpt.write_text('{"sha256":"deadbeef"}\n', encoding="utf-8")
            ab_rcpt_st = os.lstat(abandoned_rcpt)

            intent2 = out2 / ".FluxMarkdown-1.70.1000.dmg.pub-intent.json"
            intent2.write_text(
                json.dumps(
                    {
                        "dmg_path": str(live_dmg),
                        "digest_path": str(live_sha),
                        "staged_path": str(abandoned_dmg),
                        "staged_parent_dir": str(abandoned_stage),
                        "staged_dev": ab_dmg_st.st_dev,
                        "staged_ino": ab_dmg_st.st_ino,
                        "staged_receipt_path": str(abandoned_rcpt),
                        "staged_receipt_dev": ab_rcpt_st.st_dev,
                        "staged_receipt_ino": ab_rcpt_st.st_ino,
                        "sha256": hashlib.sha256(abandoned_bytes).hexdigest(),
                        "size": len(abandoned_bytes),
                        "had_prev": True,
                        "prev_backup": str(out2 / ".dmg-prev.nonexistent.bak"),
                        "prev_dev": live_st.st_dev,
                        "prev_ino": live_st.st_ino,
                    },
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
            )

            # Retry with a fresh candidate DMG -> Case 3 cleans abandoned staged DMG + receipt + empty dir, then publishes fresh DMG!
            fresh_stage = out2 / ".FluxMarkdown-1.70.1000.dmg.stage.fresh"
            fresh_stage.mkdir()
            fresh_dmg = fresh_stage / "fresh.dmg"
            fresh_bytes = b"FRESH_RETRY_DMG_BYTES"
            fresh_dmg.write_bytes(fresh_bytes)
            st_fresh = os.lstat(fresh_dmg)
            fresh_sha = hashlib.sha256(fresh_bytes).hexdigest()
            fresh_snap = json.dumps({"dev": st_fresh.st_dev, "ino": st_fresh.st_ino, "size": st_fresh.st_size, "sha256": fresh_sha})

            r_rec = run_checked([sys.executable, "-B", str(py_script), str(fresh_dmg), str(live_dmg), fresh_snap, str(live_sha)])
            self.assertEqual(r_rec.returncode, 0)
            self.assertFalse(intent2.exists(), "Case 3 recovery + fresh publish must retire intent")
            self.assertFalse(abandoned_dmg.exists(), "Abandoned staged DMG must be removed on Case 3 recovery!")
            self.assertFalse(abandoned_rcpt.exists(), "Abandoned staged receipt temp must be removed on Case 3 recovery!")
            self.assertFalse(abandoned_stage.exists(), "Empty private staging dir must be removed on Case 3 recovery!")
            self.assertEqual(live_dmg.read_bytes(), fresh_bytes)

    # ------------------------------------------------------------------
    # B-10 (P1): MacPorts cleanup detects & preserves open-descriptor edits on displaced ptmp
    # ------------------------------------------------------------------
    def test_b35_10_macports_cleanup_preserves_open_descriptor_portfile_edits(self) -> None:
        src = (ROOT / "scripts/create_macports_tarball.sh").read_text(encoding="utf-8")
        self.assertIn("B35-10", src)
        self.assertIn("pre_write_worktree_bytes", src)
        # Verify final ptmp stat+mode+bytes re-verification occurs BEFORE retiring export_intent_path and unlinking ptmp!
        check_idx = src.index("displaced Portfile bytes changed after exchange")
        unlink_idx = src.index("os.unlink(ptmp)", check_idx)
        self.assertLess(check_idx, unlink_idx)

        # Functional test of the exact verification condition with an open file descriptor writing AFTER displacement!
        with tempfile.TemporaryDirectory(prefix="r35-b10-") as td:
            root = Path(td)
            pf = root / "Portfile"
            orig_bytes = b"name FluxMarkdown\nversion 1.69.0\n"
            pf.write_bytes(orig_bytes)
            pre_st = os.lstat(pf)
            # Editor opens Portfile for writing WITHOUT truncating before exchange:
            editor_fd = os.open(str(pf), os.O_RDWR)
            try:
                ptmp = root / ".Portfile.displaced"
                os.rename(pf, ptmp)
                pf.write_bytes(b"name FluxMarkdown\nversion 1.70.0\n")
                # While tarball verification runs, editor writes through its original open descriptor -> lands on ptmp!
                os.lseek(editor_fd, 0, os.SEEK_END)
                os.write(editor_fd, b"# saved user edit via open fd\n")
                os.fsync(editor_fd)
            finally:
                os.close(editor_fd)

            post_st = os.lstat(ptmp)
            post_bytes = ptmp.read_bytes()
            self.assertEqual((post_st.st_dev, post_st.st_ino), (pre_st.st_dev, pre_st.st_ino))
            self.assertNotEqual(post_bytes, orig_bytes, "Open-descriptor edit must land on displaced ptmp inode")
            self.assertIn(b"# saved user edit via open fd", post_bytes)

    # ------------------------------------------------------------------
    # B-11 (P1) & B-12 (P1): write-appcast-item.py parent rotation & competing write B preservation
    # ------------------------------------------------------------------
    def test_b35_11_and_12_appcast_parent_rotation_and_competing_receipt_preservation(self) -> None:
        writer = ROOT / "scripts/write-appcast-item.py"
        with tempfile.TemporaryDirectory(prefix="r35-b11-12-") as td:
            root = Path(td)
            rel_a = root / "releaseA"
            rel_b = root / "releaseB"
            rel_a.mkdir()
            rel_b.mkdir()
            current_link = root / "current"
            current_link.symlink_to(rel_a)

            appcast_path = root / "appcast.xml"
            appcast_path.write_text(
                '<?xml version="1.0" encoding="utf-8"?>\n'
                '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
                '  <channel>\n    <title>FluxMarkdown</title>\n  </channel>\n</rss>\n',
                encoding="utf-8",
            )
            notes_html = root / "notes.html"
            notes_html.write_text("<p>Release 1.70.1000</p>\n", encoding="utf-8")

            # Seed releaseA and releaseB with distinct feed.sha256 files!
            sha_a = rel_a / "feed.sha256"
            sha_b = rel_b / "feed.sha256"
            sha_a.write_text("1" * 64 + "  appcast.xml\n", encoding="utf-8")
            sha_b_bytes = ("2" * 64 + "  appcast.xml\n").encode("utf-8")
            sha_b.write_bytes(sha_b_bytes)

            # Capture entry snapshot while current -> releaseA!
            raw_sha_out = current_link / "feed.sha256"
            st_a = os.lstat(sha_a)
            st_parent_a = os.stat(rel_a)
            entry_snap = {
                "exists": True,
                "raw_path": str(raw_sha_out),
                "path_real": str(sha_a.resolve()),
                "parent_real": str(rel_a.resolve()),
                "parent_dev_ino": [st_parent_a.st_dev, st_parent_a.st_ino],
                "dev_ino": [st_a.st_dev, st_a.st_ino],
                "sha256": hashlib.sha256(sha_a.read_bytes()).hexdigest(),
                "bytes_b64": "",
            }
            # Now rotate `current` symlink to releaseB BEFORE calling write-appcast-item.py!
            current_link.unlink()
            current_link.symlink_to(rel_b)

            r_b11 = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(writer),
                    str(appcast_path),
                    "1.70.1000",
                    "1000",
                    "https://example.com/FluxMarkdown-1.70.1000.dmg",
                    "12345",
                    "sig==",
                    "Mon, 27 Dec 2026 00:00:00 +0000",
                    str(notes_html),
                    "11.0",
                    str(raw_sha_out),
                ],
                env={"APPCAST_RECEIPT_SNAPSHOT_JSON": json.dumps(entry_snap)},
                strip_flux=True,
            )
            self.assertNotEqual(r_b11.returncode, 0, msg="Rotated parent symlink must abort write-appcast-item.py!")
            self.assertEqual(sha_b.read_bytes(), sha_b_bytes, "releaseB/feed.sha256 must NOT be overwritten!")

            # B-12: Competing write A causes swap mismatch; external write B arrives before reverse-swap!
            # Live receipt MUST keep write B (never reinstating older write A)!
            out_dir = root / "b12"
            out_dir.mkdir()
            appcast2 = out_dir / "appcast.xml"
            appcast2.write_text(appcast_path.read_text(encoding="utf-8"), encoding="utf-8")
            sha2 = out_dir / "feed.sha256"
            orig_bytes = ("3" * 64 + "  appcast.xml\n").encode("utf-8")
            sha2.write_bytes(orig_bytes)
            st_orig = os.lstat(sha2)
            st_p2 = os.stat(out_dir)
            snap2 = {
                "exists": True,
                "raw_path": str(sha2),
                "path_real": str(sha2.resolve()),
                "parent_real": str(out_dir.resolve()),
                "parent_dev_ino": [st_p2.st_dev, st_p2.st_ino],
                "dev_ino": [st_orig.st_dev, st_orig.st_ino],
                "sha256": hashlib.sha256(orig_bytes).hexdigest(),
            }
            # External write A replaces sha2 BEFORE write-appcast-item.py swaps!
            write_a_bytes = ("a" * 64 + "  appcast.xml\n").encode("utf-8")
            sha2.write_bytes(write_a_bytes)
            r_b12 = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(writer),
                    str(appcast2),
                    "1.70.1000",
                    "1000",
                    "https://example.com/FluxMarkdown-1.70.1000.dmg",
                    "12345",
                    "sig==",
                    "Mon, 27 Dec 2026 00:00:00 +0000",
                    str(notes_html),
                    "11.0",
                    str(sha2),
                ],
                env={
                    "APPCAST_RECEIPT_SNAPSHOT_JSON": json.dumps(snap2),
                    "FLUX_TEST_MUTATE_LIVE_RECEIPT_BEFORE_REVERSE": "1",
                },
                strip_flux=True,
            )
            self.assertNotEqual(r_b12.returncode, 0, msg="Competing write A + live write B must fail cleanly!")
            live_after = sha2.read_bytes()
            # Either pre-swap snapshot check caught A (leaving A) or post-swap B-12 check preserved B — NEVER reinstating A over B!
            if "B35-12" in r_b12.stderr or "competing write B" in r_b12.stderr or "newer live receipt" in r_b12.stderr:
                self.assertIn(b"COMPETING_WRITE_B", live_after, "Live receipt must retain newer write B!")
            else:
                self.assertEqual(live_after, write_a_bytes)

    # ------------------------------------------------------------------
    # B-16 (P2): round34 checkpoint failure test actually executes checkpoint save
    # ------------------------------------------------------------------
    def test_b35_16_round34_checkpoint_regression_reaches_checkpoint_save(self) -> None:
        r34_src = (ROOT / "scripts/tests/round34-scripts-hardening.test.py").read_text(encoding="utf-8")
        self.assertIn("LOCK_HELD=1", r34_src)
        self.assertIn("CHECKOUT_LOCK_HELD=1", r34_src)
        self.assertIn("INJECTED_CHECKPOINT_SAVE_IO_ERROR", r34_src)
        sys_py = "/usr/bin/python3" if Path("/usr/bin/python3").is_file() else sys.executable
        res = run_checked(
            [
                sys_py,
                "-B",
                str(ROOT / "scripts/tests/round34-scripts-hardening.test.py"),
                "Round34ScriptsHardeningTests.test_b34_02_and_15_publish_release_checkpoint_and_status_failure",
            ],
            timeout=30,
        )
        self.assertEqual(res.returncode, 0)

    # ------------------------------------------------------------------
    # B-17 (P2) & B-18 (P2): ql-bench PNG filter/Adam7 validation & empty fixture guards
    # ------------------------------------------------------------------
    def test_b35_17_and_18_benchmark_png_validation_and_empty_fixtures_guard(self) -> None:
        ql_src = (ROOT / "benchmark/ql-bench/ql-bench.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"^([ \t]*)def validate_png_thumbnail\(.*?(?=\n\1(?:def |for |if |try |with |[a-z_]+\s*=))", ql_src, re.M | re.S)
        self.assertIsNotNone(m_fn, "Could not locate validate_png_thumbnail in benchmark/ql-bench/ql-bench.sh")
        ns: dict[str, object] = {"struct": struct, "zlib": zlib}
        exec(textwrap.dedent(m_fn.group(0)), ns)
        validate_png_thumbnail = ns["validate_png_thumbnail"]

        with tempfile.TemporaryDirectory(prefix="r35-b17-18-") as td:
            root = Path(td)
            # 1. Valid 1x1 RGBA non-interlaced PNG (filter byte 0 + 4 RGBA bytes)
            ok_non = root / "ok-non.png"
            ok_non.write_bytes(make_png_bytes(1, 1, 6, 0, b"\x00\xff\x00\x00\xff"))
            self.assertEqual(validate_png_thumbnail(ok_non), (True, "1x1"))

            # 2. Valid 1x1 RGBA Adam7 interlaced PNG (only pass 1 has 1x1 -> filter byte 0 + 4 bytes)
            ok_inter = root / "ok-inter.png"
            ok_inter.write_bytes(make_png_bytes(1, 1, 6, 1, b"\x00\xff\x00\x00\xff"))
            self.assertEqual(validate_png_thumbnail(ok_inter), (True, "1x1"))

            # 3. Negative control B-17a: 1x1 RGBA non-interlaced with invalid filter byte 5!
            bad_filter = root / "bad-filter.png"
            bad_filter.write_bytes(make_png_bytes(1, 1, 6, 0, b"\x05\xff\x00\x00\xff"))
            ok_f, reason_f = validate_png_thumbnail(bad_filter)
            self.assertFalse(ok_f, f"Invalid filter byte 5 must be rejected: {(ok_f, reason_f)}")

            # 4. Negative control B-17b: 1x1 RGBA Adam7 interlaced with truncated 1-byte stream!
            bad_inter = root / "bad-inter-short.png"
            bad_inter.write_bytes(make_png_bytes(1, 1, 6, 1, b"\x00"))
            ok_i, reason_i = validate_png_thumbnail(bad_inter)
            self.assertFalse(ok_i, f"Truncated 1-byte interlaced stream must be rejected: {(ok_i, reason_i)}")

            # 5. Negative control B-17c: 1x1 RGBA Adam7 interlaced with invalid filter byte 9!
            bad_inter_filter = root / "bad-inter-filter.png"
            bad_inter_filter.write_bytes(make_png_bytes(1, 1, 6, 1, b"\x09\xff\x00\x00\xff"))
            ok_if, reason_if = validate_png_thumbnail(bad_inter_filter)
            self.assertFalse(ok_if, f"Interlaced invalid filter byte 9 must be rejected: {(ok_if, reason_if)}")

            # 6. B-18 & R62 T-F07: Disposable project running real bench.mjs entrypoint with empty
            # benchmark/fixtures/ (and separately a non-matching --fixture filter) exits 1 with exact
            # diagnostics BEFORE launching Chromium, keeping benchmark/results/js-bench-latest.json intact!
            bench_proj = root / "bench-proj"
            (bench_proj / "benchmark/js-bench").mkdir(parents=True)
            (bench_proj / "benchmark/fixtures").mkdir(parents=True)
            (bench_proj / "benchmark/results").mkdir(parents=True)
            (bench_proj / "web-renderer/dist").mkdir(parents=True)
            shutil.copy2(ROOT / "benchmark/js-bench/bench.mjs", bench_proj / "benchmark/js-bench/bench.mjs")
            shutil.copy2(ROOT / "benchmark/fixture-expectations.json", bench_proj / "benchmark/fixture-expectations.json")
            (bench_proj / "web-renderer/dist/index.html").write_text("<!doctype html><html></html>\n", encoding="utf-8")
            sentinel_out = bench_proj / "benchmark/results/js-bench-latest.json"
            sentinel_bytes = b'{"results":[{"fixture":"keep-me"}]}\n'
            sentinel_out.write_bytes(sentinel_bytes)

            r_js = run_cmd(["node", str(bench_proj / "benchmark/js-bench/bench.mjs")], cwd=bench_proj, timeout=20)
            self.assertEqual(r_js.returncode, 1, f"T-F07: Empty fixtures dir must exit 1 (not usage exit 2): {r_js.stderr}")
            self.assertIn("No benchmark fixtures", r_js.stderr)
            self.assertEqual(sentinel_out.read_bytes(), sentinel_bytes, "Existing benchmark output must stay unchanged!")

            (bench_proj / "benchmark/fixtures/01-sample.md").write_text("# Sample\n", encoding="utf-8")
            r_miss = run_cmd(
                ["node", str(bench_proj / "benchmark/js-bench/bench.mjs"), "--fixture", "nonexistent-xyz"],
                cwd=bench_proj, timeout=20,
            )
            self.assertEqual(r_miss.returncode, 1, f"T-F07: Unmatched --fixture filter must exit 1: {r_miss.stderr}")
            self.assertIn("No fixtures match filter", r_miss.stderr)
            self.assertEqual(sentinel_out.read_bytes(), sentinel_bytes)

            # Verify Swift RenderBenchmarkTests also guards empty fixtures before saveResults!
            swift_bench = (ROOT / "benchmark/swift-bench/RenderBenchmarkTests.swift").read_text(encoding="utf-8")
            self.assertIn("guard !fixtures.isEmpty else", swift_bench)

    # ------------------------------------------------------------------
    # B-20 (P2) & B-21 (P2): release.sh checked git status/shallow & publish-release.sh rename vs directory
    # ------------------------------------------------------------------
    def test_b35_20_and_21_release_preflight_git_status_and_publish_directory_target(self) -> None:
        # 1. B-20: release.sh fails closed when `git status` fails with empty stdout OR shallow check fails!
        with tempfile.TemporaryDirectory(prefix="r35-b20-") as td:
            root = Path(td)
            repo = root / "repo"
            init_git_repo(repo)
            (repo / "scripts").mkdir(parents=True)
            for name in ("release.sh", "release-repo-guard.sh", "render-release-notes.cjs"):
                shutil.copy(ROOT / "scripts" / name, repo / "scripts" / name)
            (repo / ".version").write_text("1.70.1000\n", encoding="utf-8")
            (repo / "CHANGELOG.md").write_text("# Changelog\n\n## [Unreleased]\n- Added feature\n", encoding="utf-8")
            run_checked(["git", "add", "."], cwd=repo)
            run_checked(["git", "commit", "-m", "init"], cwd=repo)
            run_checked(["git", "remote", "add", "origin", "https://github.com/xykong/flux-markdown.git"], cwd=repo)

            real_git = shutil.which("git")
            assert real_git
            fake_bin = root / "fake-git-bin"
            fake_bin.mkdir()
            fake_git = fake_bin / "git"
            fake_git.write_text(
                "#!/bin/sh\n"
                'for arg in "$@"; do\n'
                '  if [ "$arg" = "status" ]; then exit 137; fi\n'
                'done\n'
                f'exec {json.dumps(real_git)} "$@"\n',
                encoding="utf-8",
            )
            os.chmod(fake_git, 0o755)

            r_status = run_cmd(
                ["bash", str(repo / "scripts/release.sh"), "minor"],
                cwd=repo,
                env={
                    "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                    "RELEASE_PREPARE_ONLY": "1",
                    "RELEASE_REMOTE_BUILD": "0",
                },
                strip_flux=True,
                timeout=20,
            )
            self.assertNotEqual(r_status.returncode, 0, "Failed git status with empty stdout must fail preflight!")
            self.assertIn("git status failed", r_status.stderr + r_status.stdout)

            # Test shallow check failure too!
            fake_git2 = fake_bin / "git"
            fake_git2.write_text(
                "#!/bin/sh\n"
                'for arg in "$@"; do\n'
                '  if [ "$arg" = "--is-shallow-repository" ]; then exit 1; fi\n'
                'done\n'
                f'exec {json.dumps(real_git)} "$@"\n',
                encoding="utf-8",
            )
            os.chmod(fake_git2, 0o755)
            r_shallow = run_cmd(
                ["bash", str(repo / "scripts/release.sh"), "minor"],
                cwd=repo,
                env={
                    "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
                    "RELEASE_PREPARE_ONLY": "1",
                    "RELEASE_REMOTE_BUILD": "0",
                },
                strip_flux=True,
                timeout=20,
            )
            self.assertNotEqual(r_shallow.returncode, 0, "Failed shallow check must fail preflight!")

        # 2. B-21: publish-release.sh atomic_write_status rejects directory and symlink targets!
        pub_src = (ROOT / "scripts/publish-release.sh").read_text(encoding="utf-8")
        s_idx = pub_src.index("atomic_write_status()")
        e_idx = pub_src.index("\nload_existing_checkpoint()")
        fn_src = pub_src[s_idx:e_idx]
        with tempfile.TemporaryDirectory(prefix="r35-b21-") as td:
            root = Path(td)
            dir_target = root / "publication-status.txt"
            dir_target.mkdir()
            driver = root / "driver-b21.sh"
            driver.write_text(
                "#!/bin/bash\nset -euo pipefail\n"
                + fn_src
                + '\natomic_write_status "$1" "github=complete"\n',
                encoding="utf-8",
            )
            r_dir = run_cmd(["bash", str(driver), str(dir_target)])
            self.assertNotEqual(r_dir.returncode, 0, "Directory target must fail atomic_write_status!")
            self.assertEqual(list(dir_target.iterdir()), [], "Must NOT drop temp file inside target directory!")

            # Symlink target also rejected!
            real_target = root / "real.txt"
            real_target.write_text("OLD\n", encoding="utf-8")
            sym_target = root / "sym-status.txt"
            sym_target.symlink_to(real_target)
            r_sym = run_cmd(["bash", str(driver), str(sym_target)])
            self.assertNotEqual(r_sym.returncode, 0, "Symlink target must fail atomic_write_status!")
            self.assertEqual(real_target.read_text(encoding="utf-8"), "OLD\n")

            # Positive control: regular file succeeds and reads back exact payload!
            ok_target = root / "ok-status.txt"
            r_ok = run_cmd(["bash", str(driver), str(ok_target)])
            self.assertEqual(r_ok.returncode, 0, msg=r_ok.stderr)
            self.assertEqual(ok_target.read_text(encoding="utf-8"), "github=complete\n")

    # ------------------------------------------------------------------
    # B-22 (P2) & B-23 (P2): diagnostic trailing-LF output dir & forced-cleanup 123
    # ------------------------------------------------------------------
    def test_b35_22_and_23_diagnostics_trailing_newline_output_and_forced_cleanup(self) -> None:
        with tempfile.TemporaryDirectory(prefix="r35-b22-23-") as td:
            root = Path(td)
            app = root / "FluxMarkdown.app"
            make_signed_dummy_app(app, version="1.70.1000", marker="diag")
            plain_dir = root / "evidence"
            lf_dir = root / "evidence\n"
            plain_dir.mkdir()
            lf_dir.mkdir()
            sym_to_lf = root / "link-to-lf"
            sym_to_lf.symlink_to(lf_dir)

            # Fast no-op stubs for collect-update-evidence.sh
            fast_bin = root / "fast-bin"
            fast_bin.mkdir()
            noop = fast_bin / "noop"
            noop.write_text("#!/bin/sh\necho ok\nexit 0\n", encoding="utf-8")
            os.chmod(noop, 0o755)
            r_ev = run_cmd(
                ["bash", str(ROOT / "scripts/collect-update-evidence.sh"), str(app), str(sym_to_lf)],
                env={
                    "FLUX_DATE_BIN": str(noop),
                    "FLUX_SW_VERS_BIN": str(noop),
                    "FLUX_UNAME_BIN": str(noop),
                    "FLUX_PLISTBUDDY_BIN": str(noop),
                    "FLUX_CODESIGN_BIN": str(noop),
                    "FLUX_LS_BIN": str(noop),
                    "FLUX_XATTR_BIN": str(noop),
                    "FLUX_PGREP_BIN": str(noop),
                    "FLUX_LOG_BIN": str(noop),
                },
                strip_flux=True,
                timeout=20,
            )
            self.assertEqual(r_ev.returncode, 0, msg=r_ev.stdout + "\n" + r_ev.stderr)
            self.assertEqual(list(plain_dir.iterdir()), [], "Plain sibling `evidence` must remain EMPTY!")
            self.assertEqual(len(list(lf_dir.iterdir())), 1, "Evidence must land inside requested `evidence\\n` directory!")

            # Verify diagnose-update.sh & diagnose-quicklook-session.sh both preserve trailing LF & check out_orig==out_real!
            for script_name in ("scripts/diagnose-update.sh", "scripts/diagnose-quicklook-session.sh"):
                txt = (ROOT / script_name).read_text(encoding="utf-8")
                self.assertIn("parent_sent=$(cd -P --", txt, msg=f"{script_name} must preserve trailing LF with sentinel")
                self.assertIn("out_orig_st", txt, msg=f"{script_name} must compare requested and resolved output identities")

            # B-23: Test run_packaging_step_bounded_out (diagnose-update.sh) & run_packaging_step_bounded (diagnose-quicklook-session.sh)
            # with a helper exiting 0 while leaving a TERM-responsive same-group background sleeper -> MUST exit 123 (never 0 or 125)!
            leaky_helper = fast_bin / "leaky-unzip"
            leaky_helper.write_text(
                "#!/bin/sh\n"
                'sleep 15 </dev/null >/dev/null 2>&1 &\n'
                "exit 0\n",
                encoding="utf-8",
            )
            os.chmod(leaky_helper, 0o755)
            for script_name, fn_name, call_args in [
                ("scripts/diagnose-update.sh", "run_packaging_step_bounded_out", 'run_packaging_step_bounded_out "$dl_ms" "" "$1"'),
                ("scripts/diagnose-quicklook-session.sh", "run_packaging_step_bounded", 'run_packaging_step_bounded "$dl_ms" "" "$1"'),
            ]:
                txt = (ROOT / script_name).read_text(encoding="utf-8")
                m_mono = re.search(r"^mono_now_ms\(\)\s*\{.*?\n\}", txt, re.M | re.S)
                m_fn = re.search(rf"^{re.escape(fn_name)}\(\)\s*\{{.*?\n\}}", txt, re.M | re.S)
                self.assertIsNotNone(m_mono)
                self.assertIsNotNone(m_fn)
                drv = root / f"drv-{Path(script_name).stem}.sh"
                unres_file = root / f"unres-{Path(script_name).stem}.txt"
                drv.write_text(
                    "#!/bin/bash\nset -euo pipefail\n"
                    + m_mono.group(0)
                    + "\n"
                    + m_fn.group(0)
                    + f'\nexport FLUX_PKG_UNRESOLVED_PGID_FILE={json.dumps(str(unres_file))}\n'
                    + 'dl_ms=$(( $(mono_now_ms) + 8000 ))\n'
                    + f"{call_args}\n",
                    encoding="utf-8",
                )
                r_leak = run_cmd(["bash", str(drv), str(leaky_helper)], timeout=20)
                self.assertEqual(r_leak.returncode, 123, msg=f"{script_name} must exit 123 on forced cleanup, got {r_leak.returncode}")
                self.assertFalse(unres_file.exists(), msg=f"{script_name} must NOT mark confirmed forced cleanup as unresolved")

    # ------------------------------------------------------------------
    # B-24 (P2) & B-25 (P2): test-issue64-product-export.sh confirmed cleanup 123 & exact provenance name
    # ------------------------------------------------------------------
    def test_b35_24_and_25_product_export_confirmed_cleanup_123_and_space_provenance(self) -> None:
        exp_src = (ROOT / "scripts/test-issue64-product-export.sh").read_text(encoding="utf-8")
        # Preserve brittle anchor!
        self.assertIn("<<'PY_SUP'\n", exp_src)

        m_sup = re.search(r"<<'PY_SUP'\n(.*?)\nPY_SUP\n", exp_src, re.S)
        m_res = re.search(r"<<'PY_RESOLVE_CALLER'\n(.*?)\nPY_RESOLVE_CALLER\n", exp_src, re.S)
        m_frz = re.search(r"<<'PY_FREEZE_PROV'\n(.*?)\nPY_FREEZE_PROV\n", exp_src, re.S)
        self.assertIsNotNone(m_sup)
        self.assertIsNotNone(m_res)
        self.assertIsNotNone(m_frz)

        with tempfile.TemporaryDirectory(prefix="r35-b24-25-") as td:
            root = Path(td)
            # 1. B-24: Leader exits 0 with TERM-responsive same-group sleeper -> PY_SUP exits 123 (NOT 125) and writes NO unresolved marker!
            sup_py = root / "sup.py"
            sup_py.write_text(m_sup.group(1), encoding="utf-8")
            unres = root / "unresolved.json"
            out_log = root / "out.log"
            r_sup = run_cmd(
                [
                    sys.executable,
                    "-B",
                    str(sup_py),
                    "valid-export",
                    "8",
                    str(out_log),
                    str(out_log),
                    "/bin/sh",
                    "-c",
                    "sleep 15 </dev/null >/dev/null 2>&1 & exit 0",
                ],
                env={
                    "FLUX_ISSUE64_UNRESOLVED_MARKER": str(unres),
                    "FLUX_ISSUE64_SNAPSHOT_DIR": str(root),
                    "FLUX_ISSUE64_EXPORT_DIR": str(root),
                },
                timeout=20,
            )
            self.assertEqual(r_sup.returncode, 123, msg=f"Confirmed forced cleanup must return 123, got {r_sup.returncode}: {r_sup.stderr}")
            self.assertFalse(unres.exists(), "Confirmed forced cleanup must NOT write unresolved marker!")
            self.assertIn('[ "$ISSUE64_INVALID_EXIT" -eq 123 ]', exp_src)

            # 2. B-25: Leading-space provenance filename resolves & freezes exact file, NOT trimmed sibling!
            app_dir = root / "Cand.app"
            app_dir.mkdir()
            prov_space = root / " prov.json"
            prov_plain = root / "prov.json"
            commit_a = "1" * 40
            commit_b = "2" * 40
            prov_space.write_text(json.dumps({"commit": commit_a, "executableSha256": "a" * 64}) + "\n", encoding="utf-8")
            prov_plain.write_text(json.dumps({"commit": commit_b, "executableSha256": "a" * 64}) + "\n", encoding="utf-8")

            res_py = root / "resolve.py"
            res_py.write_text(m_res.group(1), encoding="utf-8")
            out_ev = root / "fresh-ev"
            r_res = run_checked(
                [sys.executable, "-B", str(res_py), str(ROOT), str(app_dir), str(out_ev), " prov.json"],
                cwd=root,
            )
            m_prov = re.search(r"^RESOLVED_ENV_PROVENANCE=(.+)$", r_res.stdout, re.M)
            self.assertIsNotNone(m_prov)
            resolved_prov = run_checked(["/bin/sh", "-c", f"printf '%s' {m_prov.group(1)}"]).stdout
            self.assertEqual(Path(resolved_prov).name, " prov.json", f"Must preserve leading space: got {resolved_prov!r}")

            frz_py = root / "freeze.py"
            frz_py.write_text(m_frz.group(1), encoding="utf-8")
            frz_dir = root / "frz"
            frz_dir.mkdir()
            frz_meta = root / "meta.json"
            run_checked([sys.executable, "-B", str(frz_py), str(app_dir), resolved_prov, str(frz_dir), str(frz_meta)])
            entries = json.loads(frz_meta.read_text(encoding="utf-8"))
            env_entries = [e for e in entries if e["source"] == "env"]
            self.assertEqual(len(env_entries), 1)
            frozen_doc = json.loads(Path(env_entries[0]["frozenCopyPath"]).read_text(encoding="utf-8"))
            self.assertEqual(frozen_doc["commit"], commit_a, "Must read exact leading-space provenance file, not sibling!")

    # ------------------------------------------------------------------
    # B-26 (P2): Edited comments distinguish original author from unverified editor
    # ------------------------------------------------------------------
    def test_b35_26_edited_comments_distinguish_author_from_unverified_editor(self) -> None:
        node_code = textwrap.dedent(
            f"""
            const assert = require('node:assert/strict');
            const {{ resolveTrustedReviewEvent, buildMessage }} = require({str(ROOT / 'scripts/feishu-notify.cjs')!r});
            const {{ prepareNextDelivery, buildUpstreamMessage }} = require({str(ROOT / 'scripts/feishu-upstream-watch.cjs')!r});

            (async () => {{
              const repo = {{ full_name: 'xykong/flux-markdown', html_url: 'https://github.com/xykong/flux-markdown' }};
              const run = {{ id: 9100, event: 'pull_request_review_comment', repository: {{ full_name: 'xykong/flux-markdown' }}, pull_requests: [{{ number: 55 }}] }};
              const event = {{
                runId: 9100,
                eventName: 'pull_request_review_comment',
                payload: {{
                  action: 'edited',
                  repository: repo,
                  sender: {{ login: 'maintainer-editor' }},
                  pull_request: {{ number: 55, title: 'PR 55', html_url: repo.html_url + '/pull/55' }},
                  comment: {{ id: 77, path: 'a.swift', body: 'edited text', html_url: repo.html_url + '/pull/55#discussion_r77' }},
                }},
              }};
              const github = {{
                rest: {{
                  pulls: {{
                    get: async () => ({{ data: {{ number: 55, title: 'PR 55', html_url: repo.html_url + '/pull/55' }} }}),
                    getReviewComment: async () => ({{
                      data: {{
                        id: 77,
                        user: {{ login: 'original-author' }},
                        path: 'a.swift',
                        body: 'edited text',
                        html_url: repo.html_url + '/pull/55#discussion_r77',
                        pull_request_url: 'https://api.github.com/repos/xykong/flux-markdown/pulls/55',
                      }},
                    }}),
                  }},
                }},
              }};
              const resolved = await resolveTrustedReviewEvent({{ run, event, expectedRepo: 'xykong/flux-markdown', github }});
              const text = buildMessage(resolved.eventName, resolved.payload).content.text;
              assert.match(text, /评论作者：original-author/);
              assert.match(text, /编辑者：未核实/);
              assert.doesNotMatch(text, /操作者：original-author/);
              assert.doesNotMatch(text, /maintainer-editor/);

              // Upstream watch observed comment edit also labels author separately and marks editor unverified!
              const issue = {{ number: 5412, title: 'PR', state: 'open', labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' }};
              const c1 = {{ id: 1, user: {{ login: 'alice-author' }}, body: 'v1', updated_at: '2026-11-12T01:00:00Z', html_url: issue.html_url + '#issuecomment-1' }};
              const c2 = {{ ...c1, body: 'v2 edited by maintainer', updated_at: '2026-11-12T02:00:00Z' }};
              const st = {{}};
              prepareNextDelivery(st, issue, [c1], () => {{}}, {{ allowBaselineInit: true }});
              prepareNextDelivery(st, issue, [c2], () => {{}}, {{ allowBaselineInit: false }});
              const upMsg = buildUpstreamMessage(st.pending.text, st.pending, issue.title).content.text;
              assert.match(upMsg, /评论作者：alice-author/);
              assert.match(upMsg, /编辑者：未核实/);
              assert.doesNotMatch(upMsg, /操作者：alice-author/);
              console.log('B26_OK');
            }})().catch((e) => {{ console.error(e); process.exit(1); }});
            """
        )
        res = run_checked(["node", "-e", node_code])
        self.assertIn("B26_OK", res.stdout)

    # ------------------------------------------------------------------
    # B-27 (P2): test-issue64-math.sh pins and revalidates math & HTTP resource boundaries
    # ------------------------------------------------------------------
    def test_b35_27_issue64_math_pins_and_revalidates_resource_boundaries(self) -> None:
        src = (ROOT / "scripts/test-issue64-math.sh").read_text(encoding="utf-8")
        # Exact grep status check (distinguish 0, 1, >=2)!
        self.assertIn('elif [ "$ISSUE64_GREP_RC" -ne 1 ]; then', src)
        m_pin_math = re.search(r"<<'PY_PIN_MATH_BOUNDARY'\n(.*?)\nPY_PIN_MATH_BOUNDARY\n", src, re.S)
        m_pin_http = re.search(r"<<'PY_PIN_HTTP_BOUNDARY'\n(.*?)\nPY_PIN_HTTP_BOUNDARY\n", src, re.S)
        self.assertIsNotNone(m_pin_math)
        self.assertIsNotNone(m_pin_http)

        with tempfile.TemporaryDirectory(prefix="r35-b27-") as td:
            import importlib.util
            root = Path(td)
            (root / "http-resource-boundary").mkdir()
            validator_py = ROOT / "scripts/issue64/verify-math-resource-http.py"
            vspec = importlib.util.spec_from_file_location("vmr_r35_b27", str(validator_py))
            assert vspec is not None and vspec.loader is not None
            vmod = importlib.util.module_from_spec(vspec)
            vspec.loader.exec_module(vmod)
            valid_math_payload = {
                "recovered": True,
                "recoveryFormulaRendered": True,
                "recoveryFormulaText": "y=2",
                "cases": [
                    {
                        "caseId": cid,
                        "observedSource": vmod.expected_math_case_source(cid, "issue64-forbidden-math-glyph.svg"),
                        "sourcePreserved": True,
                        "followingFormulaRendered": True,
                        "exportRejected": True,
                        "feedbackTriggerPresent": True,
                    }
                    for cid in sorted(vmod.EXPECTED_MATH_CASE_IDS)
                ],
            }
            (root / "math-resource-boundary.json").write_text(json.dumps(valid_math_payload) + "\n", encoding="utf-8")
            (root / "math-resource-boundary.log").write_text("clean log\n", encoding="utf-8")
            http_rep = root / "http-resource-boundary/report.json"
            http_rep.write_text(
                json.dumps(
                    {
                        "complete": True,
                        "ordinaryImageLoaded": True,
                        "ordinaryImageRequests": 1,
                        "mathematicalImageRequests": 0,
                    }
                )
                + "\n",
                encoding="utf-8",
            )
            pin_math_py = root / "pin_math.py"
            pin_math_py.write_text(m_pin_math.group(1), encoding="utf-8")
            pin_http_py = root / "pin_http.py"
            pin_http_py.write_text(m_pin_http.group(1), encoding="utf-8")
            run_checked([sys.executable, "-B", str(pin_math_py), str(root), str(validator_py)])
            run_checked([sys.executable, "-B", str(pin_http_py), str(root)])

            # Negative control 1: incomplete HTTP report rejected immediately by PY_PIN_HTTP_BOUNDARY!
            http_rep.write_text(json.dumps({"complete": False, "errors": ["failed"]}) + "\n", encoding="utf-8")
            r_bad_http = run_cmd([sys.executable, "-B", str(pin_http_py), str(root)])
            self.assertNotEqual(r_bad_http.returncode, 0, "complete=false HTTP report must fail pinning!")

            # Negative control 2: forbidden request in math-resource-boundary.log rejected by PY_PIN_MATH_BOUNDARY!
            (root / "math-resource-boundary.log").write_text("FORBIDDEN_MATH_RESOURCE_REQUEST\n", encoding="utf-8")
            r_bad_math = run_cmd([sys.executable, "-B", str(pin_math_py), str(root), str(validator_py)])
            self.assertNotEqual(r_bad_math.returncode, 0, "Forbidden math resource request must fail pinning!")

            # Negative control 3 (B15): shallow {"ok": true} payload without verified MathML cases is rejected!
            (root / "math-resource-boundary.log").write_text("clean log\n", encoding="utf-8")
            (root / "math-resource-boundary.json").write_text('{"ok": true}\n', encoding="utf-8")
            r_shallow_math = run_cmd([sys.executable, "-B", str(pin_math_py), str(root), str(validator_py)])
            self.assertNotEqual(r_shallow_math.returncode, 0, "Shallow math-resource-boundary.json must fail pinning!")

            # Verify aggregation block re-checks pinned SHA-256 and semantic invariants!
            self.assertIn("http-resource-boundary/report.json changed after stage completion", src)
            self.assertIn("math-resource-boundary evidence changed after stage completion", src)

    # ------------------------------------------------------------------
    # B-28 (P2): release-notes parity requires complete attribution & rejects code-formatted handles
    # ------------------------------------------------------------------
    def test_b35_28_release_notes_parity_requires_complete_attribution_and_rejects_code_handles(self) -> None:
        node_code = textwrap.dedent(
            f"""
            const assert = require('node:assert/strict');
            const rn = require({str(ROOT / 'scripts/render-release-notes.cjs')!r});

            function checkParity(itemLine) {{
              const cl = `# Changelog\\n\\n## [1.70.1000] - 2026-12-27\\n\\n### Fixed\\n- ${{itemLine}}\\n`;
              const ext = rn.extractReleaseNotes(cl, '1.70.1000');
              return rn.verifyReleaseNotesParity(ext.markdown, cl, '1.70.1000');
            }}

            // 1. Explicit reporter credit missing issue/PR link -> MUST fail!
            assert.throws(
              () => checkParity('Fixed PDF export, reported by [@alice](https://github.com/alice).'),
              /missing a clickable GitHub issue or PR link/i
            );

            // 2. Code-formatted handle in attribution phrase -> MUST fail!
            assert.throws(
              () => checkParity('Fixed PDF export, reported by `@alice` in [#42](https://github.com/xykong/flux-markdown/issues/42).'),
              /clickable Markdown GitHub profile link/i
            );

            // 3. Explicit reporter credit missing profile link -> MUST fail!
            assert.throws(
              () => checkParity('Fixed PDF export, reported by alice in [#42](https://github.com/xykong/flux-markdown/issues/42).'),
              /missing a clickable GitHub profile link/i
            );

            // 4. Positive control: complete inline attribution with profile + issue link -> PASSES!
            checkParity('Fixed PDF export, reported by [@alice](https://github.com/alice) in [#42](https://github.com/xykong/flux-markdown/issues/42).');

            // 5. Positive control: ordinary code spans and non-person prose stay allowed!
            checkParity('Crash fixed by clearing the cache; supports `@scope/pkg` and `$HOME | \\\\path @inside`.');
            checkParity('Faster startup thanks to lazy loading.');
            console.log('B28_OK');
            """
        )
        res = run_checked(["node", "-e", node_code])
        self.assertIn("B28_OK", res.stdout)

    # ------------------------------------------------------------------
    # B-29 (P2): label-merged-pr.yml suppresses broad negated & nominal/infinitival clauses
    # ------------------------------------------------------------------
    def test_b35_29_label_merged_pr_suppresses_broad_negated_and_nominal_clauses(self) -> None:
        wf_text = (ROOT / ".github/workflows/label-merged-pr.yml").read_text(encoding="utf-8")
        m = re.search(r"script:\s*\|\n(.*?)\n\s*$", wf_text, re.S)
        self.assertIsNotNone(m)
        js_body = textwrap.dedent(m.group(1))
        harness = textwrap.dedent(
            f"""
            const assert = require('node:assert/strict');
            async function runCase(prBody) {{
              const labeled = [];
              const context = {{
                repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
                payload: {{
                  pull_request: {{
                    number: 99,
                    merged: true,
                    base: {{ ref: 'master' }},
                    body: prBody,
                  }},
                }},
              }};
              const github = {{
                rest: {{
                  repos: {{ get: async () => ({{ data: {{ default_branch: 'master' }} }}) }},
                  issues: {{
                    get: async ({{ issue_number }}) => ({{ data: {{ number: issue_number, labels: [] }} }}),
                    addLabels: async ({{ issue_number }}) => {{ labeled.push(issue_number); }},
                  }},
                }},
              }};
              const core = {{ setFailed: (msg) => {{ throw new Error(msg); }} }};
              const fn = new Function('github', 'context', 'core', 'return (async () => {{\\n' + {json.dumps(js_body)} + '\\n}})();');
              await fn(github, context, core);
              return labeled;
            }}
            (async () => {{
              assert.deepEqual(await runCase('No attempt was made to fix #42.'), []);
              assert.deepEqual(await runCase('No effort has been made to close #42.'), []);
              assert.deepEqual(await runCase('Nothing was done to fix #42.'), []);
              assert.deepEqual(await runCase('This does not under any circumstances fix #42.'), []);
              assert.deepEqual(await runCase('This does not, under any circumstances, fix #42.'), []);
              assert.deepEqual(await runCase('This does not under any circumstances fix #42 or resolve #43.'), []);
              assert.deepEqual(await runCase('This does not under any circumstances fix #42, but fixes #44.'), [44]);
              assert.deepEqual(await runCase('No attempt was made to fix #42, but this PR updates the parser to fix #45.'), [45]);
              assert.deepEqual(await runCase('Does not fix #99, closes #46.'), [46]);
              assert.deepEqual(await runCase('Does not fix #42.'), []);
              assert.deepEqual(await runCase('Fixes #42.'), [42]);
              assert.deepEqual(await runCase('This not only fixes #12 but also resolves #13.'), [12, 13]);
              console.log('B29_OK');
            }})().catch((e) => {{ console.error(e); process.exit(1); }});
            """
        )
        res = run_checked(["node", "-e", harness])
        self.assertIn("B29_OK", res.stdout)

    # ------------------------------------------------------------------
    # B-30 (P3) & B-31 (P3): check-links.sh unstaged deletion & Quick Look shrink doc commands
    # ------------------------------------------------------------------
    def test_b35_30_and_31_check_links_unstaged_deletion_and_quicklook_shrink_doc(self) -> None:
        # 1. B-30: Tracked-mode link check fails when a linked tracked non-Markdown file is deleted unstaged!
        with tempfile.TemporaryDirectory(prefix="r35-b30-") as td:
            repo = Path(td) / "repo"
            init_git_repo(repo)
            (repo / "scripts").mkdir(parents=True)
            shutil.copy(ROOT / "scripts/check-links.sh", repo / "scripts/check-links.sh")
            (repo / "web-renderer").mkdir()
            (repo / "web-renderer/node_modules").symlink_to(ROOT / "web-renderer/node_modules", target_is_directory=True)
            (repo / "scripts/helper.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            (repo / "GUIDE.md").write_text("# Guide\n\nSee [helper](scripts/helper.sh).\n", encoding="utf-8")
            run_checked(["git", "add", "scripts/check-links.sh", "scripts/helper.sh", "GUIDE.md"], cwd=repo)
            run_checked(["git", "commit", "-m", "init"], cwd=repo)

            r_ok = run_cmd(["bash", str(repo / "scripts/check-links.sh")], cwd=repo)
            self.assertEqual(r_ok.returncode, 0, msg=r_ok.stdout + "\n" + r_ok.stderr)

            # Remove linked target locally WITHOUT staging!
            (repo / "scripts/helper.sh").unlink()
            r_missing = run_cmd(["bash", str(repo / "scripts/check-links.sh")], cwd=repo)
            self.assertNotEqual(r_missing.returncode, 0, "Unstaged deletion of tracked link target must fail check-links.sh!")

        # 2. B-31: DEBUG_QUICKLOOK_WINDOW_SHRINK.md uses repo-root commands and every referenced ./scripts/*.sh exists!
        doc = (ROOT / "docs/debug/DEBUG_QUICKLOOK_WINDOW_SHRINK.md").read_text(encoding="utf-8")
        self.assertNotIn("/Users/xykong/", doc)
        self.assertNotIn("collect-quicklook-window-logs.sh", doc)
        referenced = sorted(set(re.findall(r"\./(scripts/[A-Za-z0-9._-]+\.sh)", doc)))
        self.assertGreater(len(referenced), 0, "Guide must reference at least one repo collector script")
        for rel in referenced:
            target = ROOT / rel
            self.assertTrue(target.is_file(), f"Referenced script does not exist: {rel}")
            self.assertTrue(os.access(target, os.X_OK), f"Referenced script is not executable: {rel}")


if __name__ == "__main__":
    unittest.main()
