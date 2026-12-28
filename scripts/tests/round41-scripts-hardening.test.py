#!/usr/bin/env python3
"""Isolated regression tests for Wave R41-4 (build, scripts, benchmarks, workflows, and docs)."""
from __future__ import annotations

import fcntl
import hashlib
import importlib.util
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
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation, create_suite_ql_isolation_dir

_SUITE_QL_ISO_DIR = create_suite_ql_isolation_dir(prefix="flux-r41-ql-iso-")


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _clean_git_env(extra: dict[str, str] | None = None) -> dict[str, str]:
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
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=_clean_git_env(env),
        capture_output=True,
        text=True,
        check=True,
    )


def _png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
    return struct.pack(">I4s", len(data), ctype) + data + struct.pack(">I", crc)


def _build_png(width: int, height: int, bit_depth: int, color_type: int, raw_scanlines: bytes,
               plte: bytes | None = None, interlace: int = 0) -> bytes:
    ihdr = struct.pack(">IIBBBBB", width, height, bit_depth, color_type, 0, 0, interlace)
    parts = [b"\x89PNG\r\n\x1a\n", _png_chunk(b"IHDR", ihdr)]
    if plte is not None:
        parts.append(_png_chunk(b"PLTE", plte))
    parts.append(_png_chunk(b"IDAT", zlib.compress(raw_scanlines)))
    parts.append(_png_chunk(b"IEND", b""))
    return b"".join(parts)


def _extract_validate_png_fn():
    text = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
    m = re.search(r"(    def validate_png_thumbnail\(.*?\n        return \(True, f\"\{width\}x\{height\}\"\)\n)", text, re.S)
    assert m is not None, "Could not locate validate_png_thumbnail in benchmark/ql-bench/ql-bench.sh"
    src = "\n".join(line[4:] if line.startswith("    ") else line for line in m.group(1).splitlines())
    ns = {"os": os, "stat": stat, "Path": Path}
    exec(src, ns)
    return ns["validate_png_thumbnail"]


def _extract_dev_native_ledger_py() -> str:
    text = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
    m = re.search(r"<<'PY_RECON_GUI_LEDGER'[^\n]*\n(.*?)\nPY_RECON_GUI_LEDGER", text, re.S)
    assert m is not None, "Could not locate PY_RECON_GUI_LEDGER in scripts/install.sh"
    return m.group(1)


def _extract_vendor_native_ledger_pl() -> str:
    text = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
    marker = "my ($ledger_path, $defaults_bin, $pluginkit_bin, $cmd_to, $unresolved_file, $user_unresolved_file, $sup_code) = @ARGV;"
    idx = text.index(marker)
    start = text.rindex("/usr/bin/perl", 0, idx)
    q_start = text.index("'\n", start) + 2
    q_end = text.index("' -- \"$ql_native_gui_ledger_file\"", idx)
    return text[q_start:q_end]


def _extract_vendor_perl_supervisor() -> str:
    text = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
    m = re.search(r"PERL_GROUP_SUPERVISOR='(.*?)\n'\n", text, re.S)
    assert m is not None, "Could not locate PERL_GROUP_SUPERVISOR in scripts/install-flux-markdown.sh"
    return m.group(1)


def _extract_dev_perl_supervisor() -> str:
    text = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
    m = re.search(r"PERL_GROUP_SUPERVISOR='(.*?)\n'\nexport FLUX_INSTALL_PERL_SUPERVISOR", text, re.S)
    assert m is not None, "Could not locate PERL_GROUP_SUPERVISOR in scripts/install.sh"
    return m.group(1)


def _extract_dev_py_runner() -> str:
    text = (ROOT / "scripts" / "install.sh").read_text(encoding="utf-8")
    m = re.search(r"PY_SUPERVISED_RUNNER='(.*?)\n'\nexport FLUX_INSTALL_PY_RUNNER", text, re.S)
    assert m is not None, "Could not locate PY_SUPERVISED_RUNNER in scripts/install.sh"
    return m.group(1)


def _make_signed_fake_vendor_app(bundle: Path, exe_body: str) -> Path:
    macos = bundle / "Contents" / "MacOS"
    appex_macos = bundle / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "MacOS"
    xpc_macos = bundle / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents" / "MacOS"
    for p in (macos, appex_macos, xpc_macos):
        p.mkdir(parents=True, exist_ok=True)
    with open(bundle / "Contents" / "Info.plist", "wb") as fh:
        plistlib.dump({
            "CFBundleIdentifier": "com.xykong.Markdown",
            "CFBundleExecutable": "FluxMarkdown",
            "CFBundleShortVersionString": "1.99.0",
            "CFBundleVersion": "999",
        }, fh)
    with open(bundle / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "Info.plist", "wb") as fh:
        plistlib.dump({
            "CFBundleIdentifier": "com.xykong.Markdown.QuickLook",
            "CFBundleExecutable": "MarkdownPreview",
            "CFBundleShortVersionString": "1.99.0",
            "CFBundleVersion": "999",
        }, fh)
    with open(bundle / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents" / "Info.plist", "wb") as fh:
        plistlib.dump({
            "CFBundleIdentifier": "com.xykong.Markdown.SearchLauncher",
            "CFBundleExecutable": "FluxMarkdownSearchLauncher",
            "CFBundleShortVersionString": "1.99.0",
            "CFBundleVersion": "999",
        }, fh)
    _make_exec(macos / "FluxMarkdown", exe_body)
    _make_exec(appex_macos / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_exec(xpc_macos / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    subprocess.check_call(
        ["/usr/bin/codesign", "--force", "--sign", "-", str(bundle / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc")],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    subprocess.check_call(
        ["/usr/bin/codesign", "--force", "--sign", "-", str(bundle / "Contents" / "PlugIns" / "MarkdownPreview.appex")],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    subprocess.check_call(
        ["/usr/bin/codesign", "--force", "--sign", "-", str(bundle)],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    return bundle


def _make_lock_obeying_role_helper(
    state_file: Path,
    global_lock_path: Path,
    fail_once_marker: Path | None = None,
    calls_log: Path | None = None,
) -> str:
    return (
        f"#!{sys.executable}\n"
        "import fcntl, json, os, stat, sys\n"
        "from pathlib import Path\n"
        f"state_file = Path({json.dumps(str(state_file))})\n"
        f"global_lock = Path({json.dumps(str(global_lock_path))})\n"
        f"fail_marker = Path({json.dumps(str(fail_once_marker))}) if {fail_once_marker is not None} else None\n"
        f"calls_log = Path({json.dumps(str(calls_log))}) if {calls_log is not None} else None\n"
        "args = sys.argv[1:]\n"
        "if calls_log is not None:\n"
        "    with open(calls_log, 'a', encoding='utf-8') as lf:\n"
        "        lf.write(json.dumps(args) + '\\n')\n"
        "if args == ['--default-md-roles']:\n"
        "    cur = json.loads(state_file.read_text(encoding='utf-8'))\n"
        "    print(json.dumps({'schemaVersion': 1, 'format': 'role-handlers', 'roles': cur}, sort_keys=True))\n"
        "    sys.exit(0)\n"
        "if args == ['--default-md-state']:\n"
        "    cur = json.loads(state_file.read_text(encoding='utf-8'))\n"
        "    flat = {u: m.get('all', '') for u, m in cur.items()}\n"
        "    print(json.dumps(flat, sort_keys=True))\n"
        "    sys.exit(0)\n"
        "if len(args) >= 2 and args[0] == '--reconcile-editor-state':\n"
        "    # Enforce the REAL QuickLookRegistration global lock protocol!\n"
        "    inherited = os.environ.get('FLUX_QL_GLOBAL_LOCK_INHERITED_FD', '').strip()\n"
        "    lock_ok = False\n"
        "    acquired_fd = None\n"
        "    if inherited.isdigit() and int(inherited) >= 3:\n"
        "        ifd = int(inherited)\n"
        "        try:\n"
        "            st_fd = os.fstat(ifd)\n"
        "            st_p = os.lstat(global_lock)\n"
        "            if stat.S_ISREG(st_fd.st_mode) and stat.S_ISREG(st_p.st_mode) and st_fd.st_dev == st_p.st_dev and st_fd.st_ino == st_p.st_ino:\n"
        "                pfd = os.open(str(global_lock), os.O_RDONLY)\n"
        "                try:\n"
        "                    try:\n"
        "                        fcntl.flock(pfd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
        "                        fcntl.flock(pfd, fcntl.LOCK_UN)\n"
        "                    except BlockingIOError:\n"
        "                        fcntl.flock(ifd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
        "                        lock_ok = True\n"
        "                finally:\n"
        "                    os.close(pfd)\n"
        "        except OSError:\n"
        "            lock_ok = False\n"
        "    if not lock_ok:\n"
        "        try:\n"
        "            global_lock.parent.mkdir(parents=True, exist_ok=True)\n"
        "            acquired_fd = os.open(str(global_lock), os.O_CREAT | os.O_RDWR, 0o600)\n"
        "            fcntl.flock(acquired_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
        "            lock_ok = True\n"
        "        except BlockingIOError:\n"
        "            if acquired_fd is not None:\n"
        "                os.close(acquired_fd)\n"
        "            sys.stderr.write('global-lock-busy\\n')\n"
        "            sys.exit(1)\n"
        "    try:\n"
        "        if fail_marker is not None and fail_marker.exists():\n"
        "            fail_marker.unlink()\n"
        "            sys.stderr.write('injected-one-shot-reconcile-failure\\n')\n"
        "            sys.exit(1)\n"
        "        bp = args[2] if args[1] == '--' and len(args) >= 3 else args[1]\n"
        "        raw = json.loads(Path(bp).read_text(encoding='utf-8'))\n"
        "        if isinstance(raw, dict) and raw.get('format') == 'role-handlers':\n"
        "            baseline_roles = raw['roles']\n"
        "        else:\n"
        "            baseline_roles = {u: {'all': v, 'viewer': v, 'editor': v} for u, v in raw.items()}\n"
        "        cur = json.loads(state_file.read_text(encoding='utf-8'))\n"
        "        for u, rm in baseline_roles.items():\n"
        "            live = cur.setdefault(u, {})\n"
        "            for role, prior in rm.items():\n"
        "                if isinstance(live.get(role), str) and live[role].lower() == 'com.xykong.markdown':\n"
        "                    live[role] = prior\n"
        "        state_file.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
        "        sys.exit(0)\n"
        "    finally:\n"
        "        if acquired_fd is not None:\n"
        "            fcntl.flock(acquired_fd, fcntl.LOCK_UN)\n"
        "            os.close(acquired_fd)\n"
        "sys.exit(2)\n"
    )


class Round41ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P0) & R43 F-02 (P1): Round 40 & Round 42 Git tests isolate inherited GIT_INDEX_FILE / GIT_DIR.
    # ------------------------------------------------------------------
    def test_f01_round40_homebrew_test_isolates_caller_git_index(self):
        with tempfile.TemporaryDirectory(prefix="flux-r41-f01-") as d:
            tmp = Path(d)
            caller = tmp / "caller-repo"
            caller.mkdir()
            iso_cfg = {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}
            _git(caller, "init", "-b", "master", env=iso_cfg)
            (caller / "README.md").write_text("# Keep my staged caller README (size != # Clean B)\n", encoding="utf-8")
            (caller / "user-note.md").write_text("# Keep my staged note\n", encoding="utf-8")
            alt_index = tmp / "caller.index"
            _git(caller, "add", "README.md", "user-note.md", env={**iso_cfg, "GIT_INDEX_FILE": str(alt_index)})
            before_index = alt_index.read_bytes()
            before_ls = _git(caller, "ls-files", "--stage", env={**iso_cfg, "GIT_INDEX_FILE": str(alt_index)}).stdout
            clean_ref_env = {
                k: v for k, v in os.environ.items()
                if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")
            }
            clean_ref_env.update(iso_cfg)
            before_refs = subprocess.run(
                ["git", "-C", str(caller), "show-ref"],
                env=clean_ref_env, capture_output=True, text=True,
            ).stdout
            before_cfg = (caller / ".git" / "config").read_bytes()

            targets = [
                (
                    str(ROOT / "scripts" / "tests" / "round40-scripts-hardening.test.py"),
                    "Round40ScriptsHardeningTests.test_f12_homebrew_finalizer_and_retirement_reject_duplicate_receipt_keys",
                    True,
                ),
                (
                    str(ROOT / "scripts" / "tests" / "round42-scripts-hardening.test.py"),
                    "Round42ScriptsHardeningTests.test_f11_and_f26_refresh_handoff_base_rejects_ls_tree_errors_and_quotes_tap_paths",
                    False,
                ),
                (
                    str(ROOT / "scripts" / "tests" / "round42-scripts-hardening.test.py"),
                    "Round42ScriptsHardeningTests.test_f12_check_links_and_issue64_scripts_ignore_caller_git_env_overrides",
                    False,
                ),
            ]
            for script_path, test_name, set_git_dir in targets:
                poisoned_env = {
                    k: v
                    for k, v in os.environ.items()
                    if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")
                }
                poisoned_env.update(
                    GIT_INDEX_FILE=str(alt_index),
                    GIT_CONFIG_NOSYSTEM="1",
                    GIT_CONFIG_GLOBAL="/dev/null",
                    PYTHONDONTWRITEBYTECODE="1",
                )
                if set_git_dir:
                    poisoned_env["GIT_DIR"] = str(caller / ".git")
                    poisoned_env["GIT_WORK_TREE"] = str(caller)
                r = subprocess.run(
                    [sys.executable, "-B", script_path, test_name],
                    cwd=str(ROOT),
                    env=poisoned_env,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                self.assertEqual(r.returncode, 0, f"F-01/R43 F-02 test {test_name} failed:\n{r.stdout}\n{r.stderr}")
                self.assertEqual(alt_index.read_bytes(), before_index, f"{test_name}: Caller GIT_INDEX_FILE bytes changed!")
                self.assertEqual(
                    _git(caller, "ls-files", "--stage", env={**iso_cfg, "GIT_INDEX_FILE": str(alt_index)}).stdout,
                    before_ls,
                )
                self.assertEqual(
                    subprocess.run(
                        ["git", "-C", str(caller), "show-ref"],
                        env=clean_ref_env, capture_output=True, text=True,
                    ).stdout,
                    before_refs,
                )
                self.assertEqual((caller / ".git" / "config").read_bytes(), before_cfg)

    # ------------------------------------------------------------------
    # F-02 (P0): release.sh stages release_notes.md atomically, preserving hard links & refusing symlinks.
    # ------------------------------------------------------------------
    def test_f02_release_notes_staging_preserves_hardlink_and_refuses_symlink(self):
        rel_text = (ROOT / "scripts" / "release.sh").read_text(encoding="utf-8")
        m = re.search(r"<<'PY_STAGE_RELEASE_NOTES'\n(.*?)\nPY_STAGE_RELEASE_NOTES", rel_text, re.S)
        self.assertIsNotNone(m, "F-02: Missing PY_STAGE_RELEASE_NOTES block in scripts/release.sh")
        stage_py = m.group(1)

        with tempfile.TemporaryDirectory(prefix="flux-r41-f02-") as d:
            tmp = Path(d)
            src = tmp / "release_notes_tmp.md"
            src.write_text("new notes\n", encoding="utf-8")

            # 1) Hard link at destination: external linked file MUST stay 'previous'!
            ext_hard = tmp / "saved-hard.md"
            ext_hard.write_text("previous\n", encoding="utf-8")
            dst_hard = tmp / "release_notes_hard.md"
            os.link(ext_hard, dst_hard)
            r1 = subprocess.run([sys.executable, "-c", stage_py, str(src), str(dst_hard)], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertEqual(dst_hard.read_text(encoding="utf-8"), "new notes\n")
            self.assertEqual(ext_hard.read_text(encoding="utf-8"), "previous\n", "F-02: Hard-linked file was overwritten!")

            # 2) Symlink at destination: MUST refuse nonzero and keep external target untouched!
            ext_sym = tmp / "saved-sym.md"
            ext_sym.write_text("previous\n", encoding="utf-8")
            dst_sym = tmp / "release_notes_sym.md"
            os.symlink(ext_sym, dst_sym)
            r2 = subprocess.run([sys.executable, "-c", stage_py, str(src), str(dst_sym)], capture_output=True, text=True)
            self.assertNotEqual(r2.returncode, 0, "F-02: Must refuse symlink at destination")
            self.assertEqual(ext_sym.read_text(encoding="utf-8"), "previous\n", "F-02: Symlink target was overwritten!")

            # 3) Missing source leaves existing complete destination intact!
            r3 = subprocess.run([sys.executable, "-c", stage_py, str(tmp / "missing.md"), str(dst_hard)], capture_output=True, text=True)
            self.assertNotEqual(r3.returncode, 0)
            self.assertEqual(dst_hard.read_text(encoding="utf-8"), "new notes\n")

    # ------------------------------------------------------------------
    # F-03 (P0): Native Swift probes validate arity and handle I/O/UTF-8 errors without try! traps.
    # ------------------------------------------------------------------
    def test_f03_swift_probes_validate_arguments_and_handle_io_errors_without_trapping(self):
        for rel in (
            "scripts/research/issue64-math/main.swift",
            "scripts/research/issue64-math/separate-call-probe.swift",
            "benchmark/support/webkit-probe/main.swift",
            "Tests/RendererIntegration/main.swift",
        ):
            src = (ROOT / rel).read_text(encoding="utf-8")
            self.assertNotIn("try!", src, f"F-03: Unchecked try! remains in {rel}")

        swiftc = shutil.which("swiftc")
        if not swiftc:
            self.skipTest("swiftc unavailable")
        with tempfile.TemporaryDirectory(prefix="flux-r41-f03-") as d:
            tmp = Path(d)
            bin_path = tmp / "math-probe"
            comp = subprocess.run(
                [
                    swiftc,
                    str(ROOT / "Sources/Shared/RendererBundleSchemeHandler.swift"),
                    str(ROOT / "Tests/Support/TestWindowPolicy.swift"),
                    str(ROOT / "scripts/research/issue64-math/main.swift"),
                    "-o", str(bin_path),
                ],
                capture_output=True,
                text=True,
                timeout=90,
            )
            self.assertEqual(comp.returncode, 0, f"F-03 compile failed:\n{comp.stderr}")

            # 1) Missing arguments -> normal exit 2 (not signal trap!) + stage diagnostic
            r_args = subprocess.run([str(bin_path), "flux-renderer://bundle/index.html"], capture_output=True, text=True, timeout=15)
            self.assertEqual(r_args.returncode, 2, f"Expected exit 2, got {r_args.returncode}: {r_args.stderr}")
            self.assertIn("stage=parse-arguments", r_args.stderr)

            # 2) Missing workload script -> normal exit 2 + stage diagnostic
            good_md = tmp / "doc.md"
            good_md.write_text("# hi\n", encoding="utf-8")
            r_miss = subprocess.run(
                [str(bin_path), "flux-renderer://bundle/index.html", str(tmp), str(tmp / "no-such.js"), str(good_md)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_miss.returncode, 2, f"Expected exit 2, got {r_miss.returncode}: {r_miss.stderr}")
            self.assertIn("stage=read-workload-script", r_miss.stderr)

            # 3) Invalid UTF-8 bytes in source fixture -> normal exit 2 + stage diagnostic (no SIGTRAP!)
            good_js = tmp / "work.js"
            good_js.write_text("console.log('ok');\n", encoding="utf-8")
            bad_md = tmp / "bad-utf8.md"
            bad_md.write_bytes(b"\xff\xfe\xfd\x80")
            r_utf8 = subprocess.run(
                [str(bin_path), "flux-renderer://bundle/index.html", str(tmp), str(good_js), str(bad_md)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_utf8.returncode, 2, f"Expected exit 2, got {r_utf8.returncode}: {r_utf8.stderr}")
            self.assertIn("stage=read-source-fixture", r_utf8.stderr)

    # ------------------------------------------------------------------
    # F-04 & F-05 (P1): dev install.sh passes verified FD 7 lock handoff without self-deadlock,
    # keeps competing writers blocked, and refuses to commit on pending editor restore failure!
    # ------------------------------------------------------------------
    def test_f04_and_f05_dev_installer_lock_handoff_and_refuse_commit_on_restore_failure(self):
        r36 = _load_module("r36_r41_f04", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        with tempfile.TemporaryDirectory(prefix="flux-r41-f04-") as d:
            tmp = Path(d)
            base_env, _, app_dir = r36._install_stub_env(tmp)
            src_app = _make_signed_fake_vendor_app(tmp / "Built" / "FluxMarkdown.app", "#!/bin/sh\nexit 0\n")

            state_file = tmp / "editor-roles.json"
            initial_roles = {
                "net.daringfireball.markdown": {
                    "all": "com.example.Writer",
                    "viewer": "com.example.Reader",
                    "editor": "com.example.Writer",
                },
                "public.markdown": {
                    "all": "com.example.Writer",
                    "viewer": "com.example.Reader",
                    "editor": "com.example.Writer",
                },
            }
            state_file.write_text(json.dumps(initial_roles, sort_keys=True), encoding="utf-8")

            global_lock = Path(base_env["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"])
            global_lock.parent.mkdir(parents=True, exist_ok=True)
            fail_once = tmp / "fail-once.flag"
            calls_log = tmp / "helper-calls.log"
            helper_bin = _make_exec(
                tmp / "helper-bin" / "FluxMarkdown",
                _make_lock_obeying_role_helper(state_file, global_lock, fail_once, calls_log),
            )

            # Fake lsregister that hijacks viewer role to FluxMarkdown!
            lsreg = _make_exec(
                tmp / "fake-lsregister",
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "from pathlib import Path\n"
                f"sf = Path({json.dumps(str(state_file))})\n"
                "cur = json.loads(sf.read_text(encoding='utf-8'))\n"
                "for u in cur: cur[u]['viewer'] = 'com.xykong.Markdown'\n"
                "sf.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
                "sys.exit(0)\n",
            )
            env = dict(
                base_env,
                FLUX_LSREGISTER_BIN=str(lsreg),
                FLUX_EDITOR_RECONCILE_BIN=str(helper_bin),
                PYTHONDONTWRITEBYTECODE="1",
            )

            # 1) F-04: Normal run with lock-obeying helper succeeds immediately without self-deadlock AND restores split Reader/Writer!
            r_ok = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "Release", "true", "release", str(src_app)],
                env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_ok.returncode, 0, f"F-04 lock-handoff install failed:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertEqual(json.loads(state_file.read_text(encoding="utf-8")), initial_roles)

            # 2) F-05: Inject a one-shot restore failure after takeover on a fresh install!
            shutil.rmtree(app_dir / "FluxMarkdown.app")
            fail_once.write_text("fail-first-attempt\n", encoding="utf-8")
            r_fail = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "Release", "true", "release", str(src_app)],
                env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_fail.returncode, 0, "F-05: Must exit nonzero when pending editor restoration fails!")
            self.assertEqual(json.loads(state_file.read_text(encoding="utf-8")), initial_roles)
            self.assertFalse((app_dir / "FluxMarkdown.app").exists(), "F-05: Failed fresh install must NOT be left committed!")

            # 3) F-05 retryable restart: Fail BOTH forward AND rollback restore (persistent failure marker),
            # confirm retryable txn + snapshot survive, then clear failure and verify restart restores roles
            # while respecting a concurrent user switch on one UTI to Editor B!
            always_fail = tmp / "always-fail.flag"
            always_fail.write_text("1", encoding="utf-8")
            helper_bin2 = _make_exec(
                tmp / "helper-bin" / "FluxMarkdown2",
                _make_lock_obeying_role_helper(state_file, global_lock, None, calls_log).replace(
                    "if fail_marker is not None and fail_marker.exists():\n            fail_marker.unlink()",
                    f"if Path({json.dumps(str(always_fail))}).exists():",
                ),
            )
            env2 = dict(env, FLUX_EDITOR_RECONCILE_BIN=str(helper_bin2))
            r_persist_fail = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "Release", "true", "release", str(src_app)],
                env=env2, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r_persist_fail.returncode, 0)
            self.assertTrue((app_dir / ".flux-install.txn.json").exists(), "F-05: Retryable txn must survive double failure")
            txn = json.loads((app_dir / ".flux-install.txn.json").read_text(encoding="utf-8"))
            self.assertTrue(txn.get("editor_restore_pending"), "F-05: editor_restore_pending must stay true")
            self.assertNotEqual(txn.get("phase"), "committed")

            # Simulate user switching public.markdown viewer to EditorB before retry!
            live = json.loads(state_file.read_text(encoding="utf-8"))
            live["public.markdown"]["viewer"] = "com.example.EditorB"
            state_file.write_text(json.dumps(live, sort_keys=True), encoding="utf-8")
            always_fail.unlink()
            r_retry = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "Release", "true", "release", str(src_app)],
                env=env2, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r_retry.returncode, 0, f"F-05 retry failed:\n{r_retry.stdout}\n{r_retry.stderr}")
            final_roles = json.loads(state_file.read_text(encoding="utf-8"))
            self.assertEqual(final_roles["net.daringfireball.markdown"]["viewer"], "com.example.Reader")
            self.assertEqual(final_roles["public.markdown"]["viewer"], "com.example.EditorB", "F-05: Must preserve later user EditorB choice")

    # ------------------------------------------------------------------
    # F-06 (dev installer): Interrupted upgrade keeps editor recovery pending through
    # final rollback `lsregister -f` and reconciles AFTER re-registration completes!
    # ------------------------------------------------------------------
    def test_f06_dev_installer_reconciles_editors_after_final_reregistration(self):
        r36 = _load_module("r36_r41_f06", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        with tempfile.TemporaryDirectory(prefix="flux-r41-f06-dev-") as d:
            tmp = Path(d)
            base_env, _, app_dir = r36._install_stub_env(tmp)
            # Pre-existing old app in app_dir (upgrade scenario).
            _make_signed_fake_vendor_app(app_dir / "FluxMarkdown.app", "#!/bin/sh\nexit 0\n")
            src_app = _make_signed_fake_vendor_app(tmp / "Built" / "FluxMarkdown.app", "#!/bin/sh\nexit 0\n")

            state_file = tmp / "editor-roles.json"
            initial_roles = {
                "net.daringfireball.markdown": {
                    "all": "com.example.Writer",
                    "viewer": "com.example.Reader",
                    "editor": "com.example.Writer",
                },
            }
            state_file.write_text(json.dumps(initial_roles, sort_keys=True), encoding="utf-8")
            global_lock = Path(base_env["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"])
            global_lock.parent.mkdir(parents=True, exist_ok=True)
            order_log = tmp / "dev-order.log"

            helper_bin = _make_exec(
                tmp / "helper-bin" / "FluxMarkdown",
                _make_lock_obeying_role_helper(state_file, global_lock).replace(
                    "if len(args) >= 2 and args[0] == '--reconcile-editor-state':",
                    f"if len(args) >= 2 and args[0] == '--reconcile-editor-state':\n"
                    f"    open({json.dumps(str(order_log))}, 'a').write('reconcile\\n')",
                ),
            )
            ls_counter = tmp / "ls-count.txt"
            lsreg = _make_exec(
                tmp / "fake-lsregister",
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "from pathlib import Path\n"
                f"sf = Path({json.dumps(str(state_file))})\n"
                f"cnt_p = Path({json.dumps(str(ls_counter))})\n"
                f"olog = Path({json.dumps(str(order_log))})\n"
                "n = int(cnt_p.read_text()) + 1 if cnt_p.exists() else 1\n"
                "cnt_p.write_text(str(n))\n"
                "# Call 1: forward install lsregister (hijacks viewer)\n"
                "# Call 2: first rollback reregistration -> FAILS!\n"
                "# Call 3+: retry rollback reregistration -> SUCCEEDS and hijacks viewer!\n"
                "if n == 2:\n"
                "    open(olog, 'a').write('lsregister-fail\\n')\n"
                "    sys.exit(1)\n"
                "open(olog, 'a').write(f'lsregister-ok-{n}\\n')\n"
                "cur = json.loads(sf.read_text(encoding='utf-8'))\n"
                "cur['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                "sf.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
                "sys.exit(0)\n",
            )
            # Fail forward install right after lsregister by making pluginkit -e fail once!
            pk_fail = tmp / "pk-fail-once.flag"
            pk_fail.write_text("1", encoding="utf-8")
            base_pk = base_env["FLUX_PLUGINKIT_BIN"]
            wrapped_pk = _make_exec(
                tmp / "fake-pluginkit",
                "#!/bin/sh\n"
                f'if [ "$1" = "-e" ] && [ -f "{pk_fail}" ]; then rm -f "{pk_fail}"; exit 1; fi\n'
                f'exec "{base_pk}" "$@"\n',
            )
            env = dict(
                base_env,
                FLUX_LSREGISTER_BIN=str(lsreg),
                FLUX_PLUGINKIT_BIN=str(wrapped_pk),
                FLUX_EDITOR_RECONCILE_BIN=str(helper_bin),
                PYTHONDONTWRITEBYTECODE="1",
            )

            # Run 1: forward fails -> rollback reregistration fails -> editor restore MUST stay pending (NOT reconciled early)!
            r1 = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "Release", "true", "release", str(src_app)],
                env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r1.returncode, 0)
            events1 = order_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(events1, ["lsregister-ok-1", "lsregister-fail"], f"F-06 dev: reconcile must not run while rereg pending: {events1}")
            txn1 = json.loads((app_dir / ".flux-install.txn.json").read_text(encoding="utf-8"))
            self.assertTrue(txn1.get("reregister_pending"))
            self.assertTrue(txn1.get("editor_restore_pending"))

            # Run 2: restart completes reregistration (call 3, which hijacks viewer again) THEN reconciles editors BEFORE starting new install!
            r2 = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "Release", "true", "release", str(src_app)],
                env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertEqual(r2.returncode, 0, f"F-06 dev restart failed:\n{r2.stdout}\n{r2.stderr}")
            events2 = order_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("lsregister-ok-3", events2)
            idx_rereg = events2.index("lsregister-ok-3")
            self.assertEqual(events2[idx_rereg + 1], "reconcile", f"F-06 dev: reconcile must immediately follow final rollback reregistration: {events2}")
            self.assertEqual(json.loads(state_file.read_text(encoding="utf-8")), initial_roles)

    # ------------------------------------------------------------------
    # F-06 & F-07 (P1): Vendor installer preserves distinct viewer & editor roles via
    # --default-md-roles across no-ledger rollback AND reconciles editors AFTER final lsregister!
    # ------------------------------------------------------------------
    def test_f06_and_f07_vendor_installer_role_aware_no_ledger_rollback_and_post_rereg_order(self):
        with tempfile.TemporaryDirectory(prefix="flux-r41-f06f07-") as d:
            tmp = Path(d)
            app_dir = tmp / "Applications"
            app_dir.mkdir()
            app_support = tmp / "Library" / "Application Support" / "FluxMarkdown"
            app_support.mkdir(parents=True)

            state_file = tmp / "editor-roles.json"
            initial_roles = {
                "net.daringfireball.markdown": {
                    "all": "com.example.Writer",
                    "viewer": "com.example.Reader",
                    "editor": "com.example.Writer",
                },
            }
            state_file.write_text(json.dumps(initial_roles, sort_keys=True), encoding="utf-8")
            repair_args_log = tmp / "repair-args.log"
            order_log = tmp / "order.log"

            # Existing old app in app_dir + new source app whose --repair-quicklook dies BEFORE writing ledger!
            old_app = _make_signed_fake_vendor_app(app_dir / "FluxMarkdown.app", "#!/bin/sh\nexit 0\n")
            _ = old_app
            src_exe = (
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                "from pathlib import Path\n"
                f"sf = Path({json.dumps(str(state_file))})\n"
                f"rlog = Path({json.dumps(str(repair_args_log))})\n"
                f"olog = Path({json.dumps(str(order_log))})\n"
                "args = sys.argv[1:]\n"
                "if args == ['--default-md-roles']:\n"
                "    cur = json.loads(sf.read_text(encoding='utf-8'))\n"
                "    print(json.dumps({'schemaVersion': 1, 'format': 'role-handlers', 'roles': cur}, sort_keys=True))\n"
                "    sys.exit(0)\n"
                "if args and args[0] == '--repair-quicklook':\n"
                "    rlog.write_text(json.dumps(args), encoding='utf-8')\n"
                "    # Hijack viewer and exit nonzero BEFORE writing ql-changes.json!\n"
                "    cur = json.loads(sf.read_text(encoding='utf-8'))\n"
                "    cur['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                "    sf.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
                "    sys.exit(42)\n"
                "if len(args) >= 2 and args[0] == '--reconcile-editor-state':\n"
                "    with open(olog, 'a', encoding='utf-8') as f: f.write('reconcile\\n')\n"
                "    bp = args[2] if args[1] == '--' and len(args) >= 3 else args[1]\n"
                "    raw = json.loads(Path(bp).read_text(encoding='utf-8'))\n"
                "    assert raw.get('format') == 'role-handlers', f'expected role-handlers, got {raw}'\n"
                "    cur = json.loads(sf.read_text(encoding='utf-8'))\n"
                "    for u, rm in raw['roles'].items():\n"
                "        for role, prior in rm.items():\n"
                "            if cur.get(u, {}).get(role, '').lower() == 'com.xykong.markdown':\n"
                "                cur[u][role] = prior\n"
                "    sf.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
                "    sys.exit(0)\n"
                "sys.exit(2)\n"
            )
            src_app = _make_signed_fake_vendor_app(tmp / "Source" / "FluxMarkdown.app", src_exe)

            # lsregister stub: fails on FIRST rollback call, succeeds on SECOND call while taking over viewer!
            ls_fail_flag = tmp / "ls-fail-once.flag"
            ls_fail_flag.write_text("1", encoding="utf-8")
            fake_bin = tmp / "fake-bin"
            fake_bin.mkdir()
            lsreg = _make_exec(
                fake_bin / "lsregister",
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "from pathlib import Path\n"
                f"sf = Path({json.dumps(str(state_file))})\n"
                f"olog = Path({json.dumps(str(order_log))})\n"
                f"ff = Path({json.dumps(str(ls_fail_flag))})\n"
                "if ff.exists():\n"
                "    ff.unlink()\n"
                "    with open(olog, 'a', encoding='utf-8') as f: f.write('lsregister-fail\\n')\n"
                "    sys.exit(1)\n"
                "with open(olog, 'a', encoding='utf-8') as f: f.write('lsregister-ok\\n')\n"
                "cur = json.loads(sf.read_text(encoding='utf-8'))\n"
                "cur['net.daringfireball.markdown']['viewer'] = 'com.xykong.Markdown'\n"
                "sf.write_text(json.dumps(cur, sort_keys=True), encoding='utf-8')\n"
                "sys.exit(0)\n",
            )
            ql_plist = tmp / "ql.plist"
            with open(ql_plist, "wb") as fh:
                plistlib.dump({"displayOrder": ["com.other.QuickLook"], "userHasOrdered": True}, fh)
            fake_defaults = _make_exec(
                fake_bin / "defaults",
                f"#!{sys.executable}\n"
                "import shutil, sys\n"
                f"pl = {json.dumps(str(ql_plist))}\n"
                "if len(sys.argv) >= 2 and sys.argv[1] == 'domains':\n"
                "    print('com.apple.preferences.extensions.QuickLook')\n"
                "    sys.exit(0)\n"
                "if len(sys.argv) >= 4 and sys.argv[1] == 'export':\n"
                "    if sys.argv[3] == '-':\n"
                "        sys.stdout.buffer.write(open(pl, 'rb').read())\n"
                "    else:\n"
                "        shutil.copyfile(pl, sys.argv[3])\n"
                "    sys.exit(0)\n"
                "sys.exit(0)\n",
            )
            fake_pluginkit = _make_exec(
                fake_bin / "pluginkit",
                "#!/bin/sh\n"
                'if [ "$1" = "-m" ]; then\n'
                f'  printf "    com.xykong.Markdown.QuickLook(1.0)\\tUUID\\t%s/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex\\n" "{app_dir}"\n'
                "fi\n"
                "exit 0\n",
            )

            env = dict(
                os.environ,
                HOME=str(tmp),
                FLUX_LSREGISTER_BIN=str(lsreg),
                FLUX_DEFAULTS_BIN=str(fake_defaults),
                FLUX_PLUGINKIT_BIN=str(fake_pluginkit),
                FLUX_QL_USER_LOCK_FILE=str(app_support / "ql-transaction.flock"),
                FLUX_QL_USER_COMMIT_STATE_FILE=str(app_support / "ql-commit-state.json"),
                FLUX_QL_NATIVE_REPAIR_LOCK_FILE=str(app_support / "QuickLookRepairGlobal.lock"),
                FLUX_QL_NATIVE_GUI_LEDGER_FILE=str(app_support / "QuickLookRepairLedger.json"),
                FLUX_EDITOR_RECONCILE_BIN=str(src_app / "Contents" / "MacOS" / "FluxMarkdown"),
                PYTHONDONTWRITEBYTECODE="1",
            )

            # Run 1: repair fails before ledger + first rollback lsregister fails -> editor recovery MUST remain pending!
            r1 = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                env=env, capture_output=True, text=True, timeout=45,
            )
            self.assertNotEqual(r1.returncode, 0)
            self.assertTrue(repair_args_log.exists(), f"F-07: --repair-quicklook was not reached:\nSTDOUT:\n{r1.stdout}\nSTDERR:\n{r1.stderr}")
            # Confirm --repair-quicklook received role-handlers JSON!
            rep_args = json.loads(repair_args_log.read_text(encoding="utf-8"))
            self.assertIn("--editor-state", rep_args)
            passed_payload = json.loads(rep_args[rep_args.index("--editor-state") + 1])
            self.assertEqual(passed_payload.get("format"), "role-handlers")
            self.assertEqual(passed_payload["roles"]["net.daringfireball.markdown"]["viewer"], "com.example.Reader")
            self.assertEqual(passed_payload["roles"]["net.daringfireball.markdown"]["editor"], "com.example.Writer")
            # Confirm reconcile did NOT run before reregistration succeeded!
            self.assertEqual(order_log.read_text(encoding="utf-8").splitlines(), ["lsregister-fail"])

            # Run 2: restart completes reregistration (which hijacks viewer again!) THEN reconciles roles -> BOTH Reader & Writer survive!
            r2 = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                env=env, capture_output=True, text=True, timeout=45,
            )
            # Run 2 finishes interrupted rollback first, then fails again in the fresh repair attempt (exit 42),
            # whose cleanup runs lsregister-ok THEN reconcile! Verify the order log has lsregister-ok BEFORE reconcile!
            self.assertNotEqual(r2.returncode, 0)
            events = order_log.read_text(encoding="utf-8").splitlines()
            self.assertIn("lsregister-ok", events)
            self.assertIn("reconcile", events)
            self.assertEqual(events[-2:], ["lsregister-ok", "reconcile"], f"F-06: Final reconcile must run AFTER final lsregister-ok: {events}")
            self.assertEqual(json.loads(state_file.read_text(encoding="utf-8")), initial_roles, "F-07: Distinct Reader viewer and Writer editor must both survive!")

    # ------------------------------------------------------------------
    # F-08 (P1): dev install.sh checkpoint_if_same_tx loops short writes & preserves ledger on error.
    # ------------------------------------------------------------------
    def test_f08_dev_installer_checkpoint_handles_short_write_and_preserves_ledger_on_error(self):
        py_src = _extract_dev_native_ledger_py()
        m = re.search(r"(def checkpoint_if_same_tx\(\) -> None:.*?\n)\ndef unlink_if_same_tx", py_src, re.S)
        self.assertIsNotNone(m, "F-08: Could not locate checkpoint_if_same_tx in scripts/install.sh")
        fn_src = m.group(1)

        with tempfile.TemporaryDirectory(prefix="flux-r41-f08-") as d:
            tmp = Path(d)
            ledger = tmp / "ledger.json"
            orig_obj = {"transactionID": "tx-f08", "wroteDisplayOrder": True, "wroteUserHasOrdered": True}
            orig_bytes = (json.dumps(orig_obj, sort_keys=True) + "\n").encode("utf-8")
            ledger.write_bytes(orig_bytes)

            # 1) Short write (5 bytes per os.write call) -> loop completes full write cleanly!
            real_write = os.write
            write_calls = []

            def short_write_ok(fd, data):
                chunk = bytes(data)[:5]
                write_calls.append(len(chunk))
                return real_write(fd, chunk)

            ns = {
                "os": type("FakeOS", (), {**os.__dict__, "write": staticmethod(short_write_ok)})(),
                "json": json,
                "sys": sys,
                "ledger_path": ledger,
                "obj": {"transactionID": "tx-f08", "wroteDisplayOrder": True, "wroteUserHasOrdered": False},
                "current_tx_id_matches": lambda: True,
            }
            exec(fn_src, ns)
            ns["checkpoint_if_same_tx"]()
            self.assertGreater(len(write_calls), 3)
            self.assertEqual(json.loads(ledger.read_text(encoding="utf-8"))["wroteUserHasOrdered"], False)

            # 2) Short write followed by ENOSPC -> aborts nonzero and preserves previous ledger byte-identical!
            before_err = ledger.read_bytes()
            err_calls = {"n": 0}

            def short_write_then_fail(fd, data):
                err_calls["n"] += 1
                if err_calls["n"] == 1:
                    return real_write(fd, bytes(data)[:5])
                raise OSError(28, "No space left on device")

            ns2 = {
                "os": type("FakeOS", (), {**os.__dict__, "write": staticmethod(short_write_then_fail)})(),
                "json": json,
                "sys": sys,
                "ledger_path": ledger,
                "obj": {"transactionID": "tx-f08", "wroteDisplayOrder": False, "wroteUserHasOrdered": False},
                "current_tx_id_matches": lambda: True,
            }
            exec(fn_src, ns2)
            with self.assertRaises(SystemExit):
                ns2["checkpoint_if_same_tx"]()
            self.assertEqual(ledger.read_bytes(), before_err, "F-08: Failed short write must preserve previous ledger intact!")

    # ------------------------------------------------------------------
    # F-09, F-10 & F-14 (P1/P2): Both installers reject malformed live QL values,
    # vendor run_sup decodes signal death as nonzero, and BOTH enforce full active-v2 schema!
    # ------------------------------------------------------------------
    def test_f09_f10_f14_native_ledger_validation_malformed_live_values_and_signal_decode(self):
        dev_py = _extract_dev_native_ledger_py()
        vendor_pl = _extract_vendor_native_ledger_pl()
        dev_sup = _extract_dev_perl_supervisor()
        dev_py_runner = _extract_dev_py_runner()
        vendor_sup = _extract_vendor_perl_supervisor()

        with tempfile.TemporaryDirectory(prefix="flux-r41-f09f14-") as d:
            tmp = Path(d)
            fake_bin = tmp / "bin"
            fake_bin.mkdir()
            live_plist = tmp / "live.plist"
            write_log = tmp / "writes.log"

            fake_defaults = _make_exec(
                fake_bin / "defaults",
                f"#!{sys.executable}\n"
                "import sys\n"
                f"pl = {json.dumps(str(live_plist))}\n"
                f"wlog = {json.dumps(str(write_log))}\n"
                "if len(sys.argv) >= 4 and sys.argv[1] == 'export' and sys.argv[3] == '-':\n"
                "    sys.stdout.buffer.write(open(pl, 'rb').read())\n"
                "    sys.exit(0)\n"
                "with open(wlog, 'a', encoding='utf-8') as f: f.write('defaults ' + ' '.join(sys.argv[1:]) + '\\n')\n"
                "sys.exit(0)\n",
            )
            fake_pluginkit = _make_exec(
                fake_bin / "pluginkit",
                f"#!{sys.executable}\n"
                "import sys\n"
                f"wlog = {json.dumps(str(write_log))}\n"
                "with open(wlog, 'a', encoding='utf-8') as f: f.write('pluginkit ' + ' '.join(sys.argv[1:]) + '\\n')\n"
                "sys.exit(0)\n",
            )

            def run_dev(ledger_path: Path):
                env = dict(
                    os.environ,
                    FLUX_INSTALL_PERL_SUPERVISOR=dev_sup,
                    FLUX_INSTALL_PY_RUNNER=dev_py_runner,
                    PYTHONDONTWRITEBYTECODE="1",
                )
                return subprocess.run(
                    [sys.executable, "-c", dev_py, str(ledger_path), str(fake_defaults), str(fake_pluginkit), "5", str(tmp / "unres"), ""],
                    env=env, capture_output=True, text=True, timeout=20,
                )

            def run_vendor(ledger_path: Path, pk_bin: Path = fake_pluginkit, sup_override: str | None = None):
                return subprocess.run(
                    ["/usr/bin/perl", "-MJSON::PP", "-MCwd=realpath", "-MIO::Handle", "-MB", "-e", vendor_pl, "--", str(ledger_path), str(fake_defaults), str(pk_bin), "5", str(tmp / "v-unres"), "", sup_override or vendor_sup],
                    capture_output=True, text=True, timeout=20,
                )

            # --- F-14: Invalid active schema-2 ledgers rejected upfront with ZERO system writes ---
            invalid_v2_cases = {
                "editorsRestored-true-array-preEditorRoles": {
                    "schemaVersion": 2,
                    "transactionID": "tx-bad-1",
                    "transactionState": "active",
                    "editorsRestored": True,
                    "preEditorRoles": ["not-a-dict"],
                    "hasPreDisplayOrder": False,
                    "hasPreUserHasOrdered": False,
                    "wroteDisplayOrder": False,
                    "displayOrderIntent": False,
                    "wroteUserHasOrdered": False,
                    "userHasOrderedIntent": False,
                    "wrotePluginElection": False,
                    "pluginElectionRollbackState": "not-needed",
                },
                "wrotePluginElection-true-retired-enabled-no-path": {
                    "schemaVersion": 2,
                    "transactionID": "tx-bad-2",
                    "transactionState": "active",
                    "editorsRestored": True,
                    "hasPreDisplayOrder": False,
                    "hasPreUserHasOrdered": False,
                    "wroteDisplayOrder": False,
                    "displayOrderIntent": False,
                    "wroteUserHasOrdered": False,
                    "userHasOrderedIntent": False,
                    "wrotePluginElection": True,
                    "pluginElectionRollbackState": "retired",
                    "priorPluginElection": "enabled",
                },
            }
            for label, payload in invalid_v2_cases.items():
                raw_bytes = (json.dumps(payload, sort_keys=True) + "\n").encode("utf-8")
                for tag, runner in (("dev", run_dev), ("vendor", run_vendor)):
                    lp = tmp / f"bad-{tag}-{label}.json"
                    lp.write_bytes(raw_bytes)
                    if write_log.exists():
                        write_log.unlink()
                    res = runner(lp)
                    self.assertNotEqual(res.returncode, 0, f"F-14 ({tag}/{label}): invalid v2 ledger must be rejected")
                    self.assertTrue(lp.exists() and lp.read_bytes() == raw_bytes, f"F-14 ({tag}/{label}): invalid ledger must remain byte-identical")
                    self.assertFalse(write_log.exists(), f"F-14 ({tag}/{label}): must perform ZERO system writes")

            # --- F-09: Malformed live Quick Look values (string "true", int 123) retain ledger ---
            with open(live_plist, "wb") as fh:
                plistlib.dump({"userHasOrdered": "true", "displayOrder": 123}, fh)
            valid_owned = {
                "schemaVersion": 2,
                "transactionID": "tx-f09",
                "transactionState": "active",
                "editorsRestored": True,
                "hasPreDisplayOrder": False,
                "hasPreUserHasOrdered": False,
                "wroteDisplayOrder": True,
                "displayOrderIntent": True,
                "writtenDisplayOrder": ["com.xykong.Markdown.QuickLook"],
                "wroteUserHasOrdered": True,
                "userHasOrderedIntent": True,
                "writtenUserHasOrdered": True,
                "wrotePluginElection": False,
                "pluginElectionRollbackState": "not-needed",
            }
            owned_bytes = (json.dumps(valid_owned, sort_keys=True) + "\n").encode("utf-8")
            for tag, runner in (("dev", run_dev), ("vendor", run_vendor)):
                lp = tmp / f"f09-{tag}.json"
                lp.write_bytes(owned_bytes)
                res = runner(lp)
                self.assertNotEqual(res.returncode, 0, f"F-09 ({tag}): malformed live values must retain ledger")
                self.assertTrue(lp.exists() and lp.read_bytes() == owned_bytes)

            # Genuine third-party edits (valid bool False + valid different string list) settle cleanly!
            with open(live_plist, "wb") as fh:
                plistlib.dump({"userHasOrdered": False, "displayOrder": ["com.other.QuickLook"]}, fh)
            for tag, runner in (("dev", run_dev), ("vendor", run_vendor)):
                lp = tmp / f"f09-ok-{tag}.json"
                lp.write_bytes(owned_bytes)
                res = runner(lp)
                self.assertEqual(res.returncode, 0, f"F-09 ({tag}) valid external values failed: {res.stderr}")
                self.assertFalse(lp.exists(), f"F-09 ({tag}): settled ledger should be retired")

            # --- F-10: Vendor run_sup treats supervisor signal death (SIGKILL -> raw status 9) as nonzero ---
            pending_absent = {
                "schemaVersion": 2,
                "transactionID": "tx-f10",
                "transactionState": "active",
                "editorsRestored": True,
                "hasPreDisplayOrder": False,
                "hasPreUserHasOrdered": False,
                "wroteDisplayOrder": False,
                "displayOrderIntent": False,
                "wroteUserHasOrdered": False,
                "userHasOrderedIntent": False,
                "wrotePluginElection": True,
                "pluginElectionRollbackState": "pending",
                "priorPluginElection": "absent",
                "expectedExtensionPath": "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex",
            }
            lp_sig = tmp / "f10-sig.json"
            lp_sig.write_text(json.dumps(pending_absent, sort_keys=True) + "\n", encoding="utf-8")
            # Supervisor snippet that self-kills with SIGKILL (exit status raw 9, empty output)!
            kill_self_sup = "kill 'KILL', $$;"
            res_sig = run_vendor(lp_sig, sup_override=kill_self_sup)
            self.assertNotEqual(res_sig.returncode, 0, "F-10: Signal-killed supervisor must NOT be treated as rc=0 / absent!")
            self.assertTrue(lp_sig.exists(), "F-10: Signal-killed supervisor must retain recovery ledger")

            # Clean zero-row control: supervisor exits 0 with empty output -> absent matches prior -> retired!
            lp_clean = tmp / "f10-clean.json"
            lp_clean.write_text(json.dumps(pending_absent, sort_keys=True) + "\n", encoding="utf-8")
            res_clean = run_vendor(lp_clean)
            self.assertEqual(res_clean.returncode, 0, f"F-10 clean control failed: {res_clean.stderr}")
            self.assertFalse(lp_clean.exists())

    # ------------------------------------------------------------------
    # F-11 (P1): submit-to-homebrew.sh strips inherited GIT_DIR and verifies clone root/git-dir.
    # ------------------------------------------------------------------
    def test_f11_submit_to_homebrew_strips_inherited_git_dir_and_verifies_clone(self):
        script_text = (ROOT / "scripts" / "submit-to-homebrew.sh").read_text(encoding="utf-8")
        self.assertIn("unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE", script_text)
        self.assertIn("rev-parse --show-toplevel", script_text)
        self.assertIn("rev-parse --absolute-git-dir", script_text)

        # Extract the exact clone + verification + upstream remote setup block and run with poisoned GIT_DIR!
        start = script_text.index("unset GIT_DIR GIT_WORK_TREE")
        end = script_text.index("git fetch upstream master", start)
        block = script_text[start:end]

        with tempfile.TemporaryDirectory(prefix="flux-r41-f11-") as d:
            tmp = Path(d)
            caller = tmp / "caller"
            caller.mkdir()
            _git(caller, "init", "-b", "master")
            _git(caller, "remote", "add", "upstream", "https://example.invalid/caller-upstream.git")
            before_cfg = (caller / ".git" / "config").read_bytes()

            bare_fork = tmp / "fork.git"
            _git(tmp, "init", "--bare", "-b", "master", str(bare_fork))
            work_dir = tmp / "work"
            work_dir.mkdir()
            fake_bin = tmp / "fake-bin"
            real_git = shutil.which("git")
            assert real_git is not None
            _make_exec(
                fake_bin / "gh",
                "#!/bin/sh\n"
                'if [ "$1" = "repo" ] && [ "$2" = "clone" ]; then\n'
                f'  exec "{real_git}" clone "{bare_fork}" "$4"\n'
                "fi\n"
                "exit 1\n",
            )
            env = dict(
                os.environ,
                PATH=f"{fake_bin}:{os.environ.get('PATH', '')}",
                GIT_DIR=str(caller / ".git"),
                GIT_WORK_TREE=str(caller),
                GIT_CONFIG_NOSYSTEM="1",
                GIT_CONFIG_GLOBAL="/dev/null",
                WORK_DIR=str(work_dir),
                GITHUB_USER="testuser",
                EXPECTED_UPSTREAM_URL="https://github.com/Homebrew/homebrew-cask.git",
                GIT_ALLOW_PROTOCOL="file",
            )
            r = subprocess.run(["bash", "-euo", "pipefail", "-c", block], env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(r.returncode, 0, f"F-11 block failed:\n{r.stdout}\n{r.stderr}")
            self.assertEqual((caller / ".git" / "config").read_bytes(), before_cfg, "F-11: Caller repo config was modified!")
            clone_up = _git(work_dir / "homebrew-cask", "remote", "get-url", "upstream").stdout.strip()
            self.assertEqual(clone_up, "https://github.com/Homebrew/homebrew-cask.git")

    # ------------------------------------------------------------------
    # F-15 & F-16 (P2): Quick Look diagnostic validates UUID/fixture writes and clarifies attribution.
    # ------------------------------------------------------------------
    def test_f15_and_f16_quicklook_diagnostic_validates_uuid_fixture_and_attribution_copy(self):
        sess_script = ROOT / "scripts" / "diagnose-quicklook-session.sh"
        sess_text = sess_script.read_text(encoding="utf-8")
        self.assertIn("# FluxMarkdown Quick Look Test", sess_text)
        self.assertIn("**Rendered Markdown** is an observation only", sess_text)
        self.assertIn("<!-- flux-probe-nonce:%s -->", sess_text)
        self.assertNotIn("**Rendered Markdown** confirms the extension was selected.", sess_text)

        diag_text = (ROOT / "scripts" / "diagnose-quicklook.sh").read_text(encoding="utf-8")
        self.assertIn("rendered Markdown formatting alone is an observation", diag_text)

        ts_text = (ROOT / "docs" / "user" / "TROUBLESHOOTING.md").read_text(encoding="utf-8")
        self.assertNotIn("绕过注册机制", ts_text)

        doc_text = (ROOT / "docs" / "support" / "QUICKLOOK_DIAGNOSTIC_SESSION.md").read_text(encoding="utf-8")
        self.assertIn("matching\n  stage and nonce log evidence is required", doc_text)

        with tempfile.TemporaryDirectory(prefix="flux-r41-f15-") as d:
            tmp = Path(d)
            fake_app = _make_signed_fake_vendor_app(tmp / "FluxMarkdown.app", "#!/bin/sh\nexit 0\n")
            out_parent = tmp / "out"
            out_parent.mkdir()
            bad_uuid = _make_exec(tmp / "bad-uuidgen", "#!/bin/sh\necho not-a-uuid\nexit 0\n")
            r_uuid = subprocess.run(
                ["bash", str(sess_script), "--app", str(fake_app), "--output", str(out_parent), "--no-ui", "--duration", "1"],
                env=dict(os.environ, FLUX_UUIDGEN_BIN=str(bad_uuid)),
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_uuid.returncode, 0, "F-15: Invalid UUID generator must abort nonzero")
            self.assertNotIn("Session ready:", r_uuid.stdout + r_uuid.stderr)

    # ------------------------------------------------------------------
    # F-17 & F-25 (P2/P3): AUTO_UPDATE.md pins --expected-version and quotes DMG path (no redirection!).
    # ------------------------------------------------------------------
    def test_f17_and_f25_auto_update_doc_pins_expected_version_and_quotes_dmg_path(self):
        doc = (ROOT / "docs" / "user" / "AUTO_UPDATE.md").read_text(encoding="utf-8")
        self.assertIn('./scripts/publish-release.sh --expected-version "$release_version"', doc)
        self.assertNotIn("v<version>/FluxMarkdown.dmg", doc)
        self.assertIn('./scripts/generate-appcast.sh --from-tag --require-packaged-key "$dmg_path"', doc)

        with tempfile.TemporaryDirectory(prefix="flux-r41-f25-") as d:
            tmp = Path(d)
            args_out = tmp / "args.json"
            scripts_dir = tmp / "scripts"
            _make_exec(
                scripts_dir / "generate-appcast.sh",
                f"#!{sys.executable}\n"
                "import json, sys\n"
                f"open({json.dumps(str(args_out))}, 'w').write(json.dumps(sys.argv[1:]))\n",
            )
            cmd = 'release_version="1.25.310"\n./scripts/generate-appcast.sh --from-tag --require-packaged-key "build/artifacts/v${release_version}/FluxMarkdown.dmg"\n'
            r = subprocess.run(["bash", "-euo", "pipefail", "-c", cmd], cwd=str(tmp), capture_output=True, text=True, timeout=10)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(
                json.loads(args_out.read_text(encoding="utf-8")),
                ["--from-tag", "--require-packaged-key", "build/artifacts/v1.25.310/FluxMarkdown.dmg"],
            )

    # ------------------------------------------------------------------
    # F-20 (P2): js-bench bounds instrumentation under sample timeout, closes once, and shuts down server.
    # ------------------------------------------------------------------
    def test_f20_js_bench_bounds_instrumentation_single_close_and_server_shutdown(self):
        bench_mjs = (ROOT / "benchmark" / "js-bench" / "bench.mjs").resolve()
        with tempfile.TemporaryDirectory(prefix="flux-r41-f20-") as d:
            fx = Path(d) / "stall.md"
            fx.write_text("# Stall fixture\n", encoding="utf-8")
            probe = f"""
import assert from 'node:assert/strict';
import {{ pathToFileURL }} from 'node:url';
const mod = await import(pathToFileURL({json.dumps(str(bench_mjs))}).href);

let closeCalls = 0;
const stalledPage = {{
  goto: async () => {{}},
  waitForFunction: async () => {{}},
  waitForTimeout: async () => {{}},
  evaluate: () => new Promise(() => {{}}),
  close: () => {{ closeCalls += 1; return new Promise(() => {{}}); }},
}};
const mockBrowser = {{ newPage: async () => stalledPage }};

const t0 = Date.now();
let failedErr = null;
try {{
  await mod.benchmarkFixture(mockBrowser, 'http://127.0.0.1:1/', {json.dumps(str(fx))}, 'stall.md', {{
    timeoutMs: 40,
    closeTimeoutMs: 50,
    coldWarmupRuns: 0,
    coldBenchRuns: 1,
    warmupRuns: 0,
    benchRuns: 1,
  }});
}} catch (err) {{
  failedErr = err;
}}
const elapsed = Date.now() - t0;
assert.ok(failedErr && /timed out/i.test(String(failedErr.message)), 'Expected timeout error, got: ' + failedErr);
assert.equal(closeCalls, 1, 'Page close must be called at most once, got ' + closeCalls);
assert.ok(elapsed < 1500, 'Stalled evaluate + stalled close took too long: ' + elapsed + 'ms');
console.log('F20_OK');
"""
            r = subprocess.run(["node", "--input-type=module", "-e", probe], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, f"F-20 probe failed:\n{r.stdout}\n{r.stderr}")
            self.assertIn("F20_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-21 & F-22 (P2): ql-bench validates indexed PNG PLTE/indices + bounds, and streams 200k samples.
    # ------------------------------------------------------------------
    def test_f21_and_f22_ql_bench_validates_indexed_png_and_streams_200k_samples(self):
        validate_png = _extract_validate_png_fn()
        with tempfile.TemporaryDirectory(prefix="flux-r41-f21f22-") as d:
            tmp = Path(d)

            # 1) 1x1 color-type-3 PNG WITHOUT PLTE -> MUST be rejected!
            no_plte = tmp / "no-plte.png"
            no_plte.write_bytes(_build_png(1, 1, 8, 3, b"\x00\x00", plte=None))
            ok, msg = validate_png(no_plte)
            self.assertFalse(ok, f"F-21: Indexed PNG without PLTE must be rejected (got {ok}, {msg})")

            # 2) 1x1 color-type-3 PNG with out-of-range palette index (index 2 with 2-entry PLTE) -> rejected!
            bad_idx = tmp / "bad-idx.png"
            bad_idx.write_bytes(_build_png(1, 1, 8, 3, b"\x00\x02", plte=b"\xff\x00\x00\x00\xff\x00"))
            ok2, msg2 = validate_png(bad_idx)
            self.assertFalse(ok2, f"F-21: Out-of-range palette index must be rejected (got {ok2}, {msg2})")

            # 3) Valid 1x1 color-type-3 PNG with valid PLTE and in-range index -> accepted!
            good_idx = tmp / "good-idx.png"
            good_idx.write_bytes(_build_png(1, 1, 8, 3, b"\x00\x01", plte=b"\xff\x00\x00\x00\xff\x00"))
            ok3, msg3 = validate_png(good_idx)
            self.assertTrue(ok3, f"F-21: Valid indexed PNG rejected: {msg3}")

            # 4) Valid Adam7 interlaced 2x2 color-type-3 PNG (pass 1: 1x1, pass 6: 1x1, pass 7: 2x1) -> accepted!
            adam7_raw = b"\x00\x00" + b"\x00\x01" + b"\x00\x00\x01"
            good_interlaced = tmp / "good-adam7.png"
            good_interlaced.write_bytes(_build_png(2, 2, 8, 3, adam7_raw, plte=b"\xff\x00\x00\x00\xff\x00", interlace=1))
            ok4, msg4 = validate_png(good_interlaced)
            self.assertTrue(ok4, f"F-21: Valid Adam7 interlaced indexed PNG rejected: {msg4}")

            # 5) Excess decoded output (zlib bomb for 1x1 image) -> rejected cleanly!
            bomb = tmp / "bomb.png"
            bomb.write_bytes(_build_png(1, 1, 8, 2, b"\x00" * (2 * 1024 * 1024)))
            ok5, msg5 = validate_png(bomb)
            self.assertFalse(ok5, f"F-21: Excess decoded payload must be rejected (got {ok5}, {msg5})")

            # 6) F-22: Stream 200,000 synthetic timing rows through compute_stats_json --file (no E2BIG!).
            samples_file = tmp / "samples-200k.txt"
            with open(samples_file, "w", encoding="utf-8") as fh:
                fh.write("123.000\n" * 200_000)
            ql_bench_text = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
            m_fn = re.search(r"(compute_stats_json\(\) \{.*?\nPYEOF\n\})", ql_bench_text, re.S)
            self.assertIsNotNone(m_fn)
            r_stats = subprocess.run(
                ["bash", "-c", f"{m_fn.group(1)}\ncompute_stats_json --file \"$1\"", "_", str(samples_file)],
                capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_stats.returncode, 0, f"F-22 200k aggregation failed:\n{r_stats.stderr}")
            parsed = json.loads(r_stats.stdout)
            self.assertEqual(parsed["n"], 200_000)
            self.assertEqual(parsed["median"], 123.0)
            self.assertEqual(parsed["p95"], 123.0)
            self.assertEqual(parsed["p99"], 123.0)

    # ------------------------------------------------------------------
    # F-26..F-29 (P3): Zoom docs, bug report/classifier math labels, ES shortcuts, zero python3 in vendor installer.
    # ------------------------------------------------------------------
    def test_f26_f27_f28_f29_docs_templates_es_shortcuts_and_zero_python3_in_vendor(self):
        testing_md = (ROOT / "docs" / "testing" / "TESTING.md").read_text(encoding="utf-8")
        zoom_md = (ROOT / "docs" / "features" / "ZOOM.md").read_text(encoding="utf-8")
        self.assertTrue((ROOT / "Tests" / "fixtures" / "zoom-test.md").is_file())
        self.assertNotIn("test-zoom.md", testing_md)
        self.assertIn("open -R Tests/fixtures/zoom-test.md", testing_md)
        self.assertIn("open -R Tests/fixtures/zoom-test.md", zoom_md)
        self.assertNotIn("transform: scale(", zoom_md)
        self.assertNotIn("outputDiv.style.transform = `scale(", zoom_md)
        self.assertIn("web-renderer/src/reading-zoom.ts", zoom_md)
        self.assertIn("--diagram-controls-zoom", zoom_md)
        self.assertIn("width: auto", zoom_md)

        bug_yml = (ROOT / ".github" / "ISSUE_TEMPLATE" / "bug_report.yml").read_text(encoding="utf-8")
        classify_yml = (ROOT / ".github" / "workflows" / "classify-issues.yml").read_text(encoding="utf-8")
        self.assertIn("MathJax 4", bug_yml)
        self.assertIn("Typst", bug_yml)
        self.assertIn("MathJax 4", classify_yml)
        self.assertIn("Typst", classify_yml)

        es_md = (ROOT / "README_ES.md").read_text(encoding="utf-8")
        self.assertIn("`Ctrl` + `Tab` / `Ctrl` + `Shift` + `Tab`", es_md)
        self.assertIn("`Esc`", es_md)
        self.assertIn("General", es_md)
        self.assertIn("`Cmd` + `Shift` + `[` / `]`", es_md)

        vendor_text = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"python3", vendor_text, re.I), "Vendor installer MUST contain ZERO python3 references!")


if __name__ == "__main__":
    unittest.main()
