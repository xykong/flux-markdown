#!/usr/bin/env python3
"""Regression tests for build, installer, recent-document, and diagnostics findings (c48bc442)."""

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
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ql_test_isolation


_SUITE_QL_ISO = ql_test_isolation.create_suite_ql_isolation_dir("flux-r47-ql-")


def _clean_git_env(**extra: str) -> dict:
    env = ql_test_isolation.apply_ql_test_isolation(os.environ, _SUITE_QL_ISO, overrides=extra or None)
    for k in (
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_NAMESPACE",
        "GIT_PREFIX",
        "GIT_SUPER_PREFIX",
    ):
        env.pop(k, None)
    if extra:
        env.update(extra)
    return env


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _make_fake_app(app: Path, *, version: str, marker: str) -> Path:
    exe_dir = app / "Contents/MacOS"
    appex_dir = app / "Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS"
    xpc_dir = app / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/MacOS"
    for d in (exe_dir, appex_dir, xpc_dir):
        d.mkdir(parents=True, exist_ok=True)
    (app / "Contents/Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "com.xykong.Markdown",
                "CFBundleExecutable": "FluxMarkdown",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": "100",
            }
        )
    )
    (app / "Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "com.xykong.Markdown.QuickLook",
                "CFBundleExecutable": "MarkdownPreview",
                "CFBundlePackageType": "XPC!",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": "100",
            }
        )
    )
    (app / "Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "com.xykong.Markdown.SearchLauncher",
                "CFBundleExecutable": "FluxMarkdownSearchLauncher",
                "CFBundlePackageType": "XPC!",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": "100",
            }
        )
    )
    (app / "Contents/marker.txt").write_text(marker, encoding="utf-8")
    _make_exec(
        exe_dir / "FluxMarkdown",
        "#!/bin/bash\n"
        'if [ "$1" = "--default-md-roles" ]; then\n'
        '  printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'\n'
        "  exit 0\n"
        "fi\n"
        'if [ "$1" = "--default-md-state" ]; then\n'
        "  printf '{}\\n'\n"
        "  exit 0\n"
        "fi\n"
        'if [ "$1" = "--register-only" ]; then\n'
        '  [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ] && printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
        "  exit 0\n"
        "fi\n"
        "exit 0\n",
    )
    _make_exec(appex_dir / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_exec(xpc_dir / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    return app


def _make_vendor_shims(tmp: Path, apps: Path) -> dict:
    shims = tmp / "shims"
    shims.mkdir(parents=True, exist_ok=True)
    iso = tmp / "iso"
    iso.mkdir(parents=True, exist_ok=True)
    _make_exec(shims / "codesign", "#!/bin/sh\nexit 0\n")
    _make_exec(shims / "xattr", "#!/bin/sh\nexit 0\n")
    _make_exec(shims / "qlmanage", "#!/bin/sh\nexit 0\n")
    _make_exec(shims / "duti", "#!/bin/sh\nexit 99\n")
    _make_exec(shims / "swift", "#!/bin/sh\nexit 99\n")
    _make_exec(shims / "lsregister", "#!/bin/sh\nexit 0\n")
    _make_exec(
        shims / "pluginkit",
        "#!/bin/bash\n"
        'for arg in "$@"; do\n'
        '  if [ "$arg" = "-m" ] || [ "$arg" = "-mv" ] || [ "$arg" = "-mAv" ]; then\n'
        f'    echo "+    com.xykong.Markdown.QuickLook(1.0)    {apps}/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"\n'
        "    exit 0\n"
        "  fi\n"
        "done\n"
        "exit 0\n",
    )
    _make_exec(
        shims / "defaults",
        "#!/bin/bash\n"
        'if [ "$1" = domains ]; then echo "com.apple.preferences.extensions.QuickLook"; exit 0; fi\n'
        'if [ "$1" = export ]; then\n'
        '  out="$3"\n'
        '  payload=\'<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>displayOrder</key><array><string>com.xykong.Markdown.QuickLook</string></array><key>userHasOrdered</key><false/></dict></plist>\'\n'
        '  if [ "$out" = "-" ] || [ -z "$out" ]; then printf "%s\\n" "$payload"; else printf "%s\\n" "$payload" > "$out"; fi\n'
        "  exit 0\n"
        "fi\n"
        "exit 0\n",
    )
    _make_exec(
        shims / "open",
        '#!/bin/bash\nack=""; ev=""; app=""; args=(); sa=0\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  if [ "$sa" -eq 1 ]; then args+=("$1"); shift; continue; fi\n'
        '  case "$1" in -W|-n|-g) shift ;; -o|--stdout) ack="$2"; shift 2 ;; --env) ev="$2"; shift 2 ;; --args) sa=1; shift ;; *) app="$1"; shift ;; esac\n'
        "done\n"
        'tok="${ev#FLUX_REGISTER_ONLY_ACK_TOKEN=}"\n'
        'FLUX_REGISTER_ONLY_ACK_TOKEN="$tok" "$app/Contents/MacOS/FluxMarkdown" "${args[@]}" > "$ack"\n',
    )
    vendor_script = _make_exec(
        tmp / "install-flux-markdown.sh",
        (ROOT / "scripts/install-flux-markdown.sh")
        .read_text(encoding="utf-8")
        .replace("/usr/bin/codesign", str(shims / "codesign")),
    )
    env = _clean_git_env(
        HOME=str(tmp / "home"),
        PATH=f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
        FLUX_QL_USER_LOCK_FILE=str(iso / "ql-user.flock"),
        FLUX_QL_USER_COMMIT_STATE_FILE=str(iso / "ql-user-commit.state"),
        FLUX_DEFAULTS_BIN=str(shims / "defaults"),
        FLUX_LSREGISTER_BIN=str(shims / "lsregister"),
        FLUX_PLUGINKIT_BIN=str(shims / "pluginkit"),
        FLUX_QLMANAGE_BIN=str(shims / "qlmanage"),
        FLUX_XATTR_BIN=str(shims / "xattr"),
        FLUX_OPEN_BIN=str(shims / "open"),
    )
    return {"script": vendor_script, "env": env}


class Round47ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P1): Fresh vendor install and upgrade leave ZERO staging dir or txn journal
    # ------------------------------------------------------------------
    def test_f01_vendor_fresh_install_and_upgrade_clean_stage_dir_and_journal(self) -> None:
        src_text = (ROOT / "scripts/install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"python3", src_text, re.IGNORECASE))

        with tempfile.TemporaryDirectory(prefix="flux-r47-f01-") as td:
            tmp = Path(td)
            apps = tmp / "Applications"
            apps.mkdir()
            fx = _make_vendor_shims(tmp, apps)
            src_v1 = _make_fake_app(tmp / "src-v1/FluxMarkdown.app", version="1.0.0", marker="V1")
            src_v2 = _make_fake_app(tmp / "src-v2/FluxMarkdown.app", version="2.0.0", marker="V2")

            # Fresh install
            r1 = subprocess.run(
                ["/bin/bash", str(fx["script"]), "--source", str(src_v1), "--appdir", str(apps)],
                cwd=str(tmp),
                env=fx["env"],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r1.returncode, 0, f"Fresh vendor install failed:\n{r1.stdout}\n{r1.stderr}")
            self.assertEqual((apps / "FluxMarkdown.app/Contents/marker.txt").read_text(encoding="utf-8"), "V1")
            leftover1 = [p.name for p in apps.glob(".flux-install.*") if p.name != ".flux-install.flock"]
            self.assertEqual(leftover1, [], f"F-01: Fresh install leaked staging/txn entries: {leftover1}")

            # Upgrade install
            r2 = subprocess.run(
                ["/bin/bash", str(fx["script"]), "--source", str(src_v2), "--appdir", str(apps)],
                cwd=str(tmp),
                env=fx["env"],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r2.returncode, 0, f"Upgrade vendor install failed:\n{r2.stdout}\n{r2.stderr}")
            self.assertEqual((apps / "FluxMarkdown.app/Contents/marker.txt").read_text(encoding="utf-8"), "V2")
            leftover2 = [p.name for p in apps.glob(".flux-install.*") if p.name != ".flux-install.flock"]
            self.assertEqual(leftover2, [], f"F-01: Upgrade install leaked staging/txn entries: {leftover2}")

    # ------------------------------------------------------------------
    # F-02 (P2): Committed & rollback recovery retain journal when stage dir identity mismatches (rc=4)
    # ------------------------------------------------------------------
    def test_f02_vendor_recovery_retains_journal_on_stage_identity_mismatch_without_previous_app(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r47-f02-") as td:
            tmp = Path(td)
            for phase in ("committed", "rollback"):
                with self.subTest(phase=phase):
                    cdir = tmp / phase
                    apps = cdir / "Applications"
                    apps.mkdir(parents=True)
                    fx = _make_vendor_shims(cdir, apps)
                    target = _make_fake_app(apps / "FluxMarkdown.app", version="1.0.0", marker="OLD")
                    src = _make_fake_app(cdir / "src/FluxMarkdown.app", version="2.0.0", marker="NEW")
                    orig_stage = apps / ".flux-install.r47f02"
                    orig_stage.mkdir(mode=0o700)
                    st_orig = os.lstat(orig_stage)
                    orig_stage_id = f"{st_orig.st_dev}:{st_orig.st_ino}"

                    # Replace stage dir with a brand-new foreign directory (different inode, NO previous.app!)
                    orig_stage.rmdir()
                    orig_stage.mkdir(mode=0o700)
                    foreign_marker = orig_stage / "foreign-note.txt"
                    foreign_marker.write_text("KEEP-ME\n", encoding="utf-8")

                    txn = {
                        "schema_version": 2,
                        "writer": "vendor",
                        "phase": phase,
                        "target": str(target),
                        "bundle_pending": False,
                        "reregister_pending": False,
                        "ql_prefs_pending": False,
                        "ql_election_pending": False,
                        "editors_pending": False,
                        "repair_in_progress": False,
                        "superseded_live_roles_pending": False,
                        "initial_target_state": "absent",
                        "backup": "",
                        "backup_id": "",
                        "rollback_slot": "",
                        "staged_id": "0:0",
                        "stage_dir": str(orig_stage),
                        "stage_dir_id": orig_stage_id,
                        "staged": str(orig_stage / "FluxMarkdown.app"),
                        "user_uid": str(os.getuid()),
                    }
                    txn_file = apps / ".flux-install.txn.json"
                    txn_file.write_text(json.dumps(txn, indent=2) + "\n", encoding="utf-8")

                    r = subprocess.run(
                        ["/bin/bash", str(fx["script"]), "--source", str(src), "--appdir", str(apps)],
                        cwd=str(cdir),
                        env=fx["env"],
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    self.assertNotEqual(r.returncode, 0, f"F-02 ({phase}): Replaced stage dir must fail closed:\n{r.stdout}\n{r.stderr}")
                    self.assertTrue(txn_file.is_file(), f"F-02 ({phase}): Transaction journal must be retained on stage identity mismatch")
                    self.assertTrue(foreign_marker.is_file(), f"F-02 ({phase}): Replacement directory must remain untouched")
                    self.assertEqual(foreign_marker.read_text(encoding="utf-8"), "KEEP-ME\n")

    # ------------------------------------------------------------------
    # F-03 (P1): RecentDocumentIntegration probe rejects non-disposable bundles & cleans up .sfl* files
    # ------------------------------------------------------------------
    def test_f03_recent_document_probe_guards_bundle_id_and_cleans_disposable_sfl(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r47-f03-") as td:
            tmp = Path(td)
            probe_bin = tmp / "HistoryProbe"
            comp = subprocess.run(
                [
                    "swiftc",
                    str(ROOT / "Sources/Shared/RecentDocumentHistory.swift"),
                    str(ROOT / "Tests/RecentDocumentIntegration/main.swift"),
                    "-o",
                    str(probe_bin),
                ],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(comp.returncode, 0, comp.stderr)

            # 1) Running probe directly without --mock-system-store (or with --live-system outside
            #    a com.xykong.history-test.* bundle) MUST exit 2 without touching NSDocumentController!
            for bad_args in (["--system-only", "--clear"], ["--live-system", "--system-only", "--clear"]):
                r_unbundled = subprocess.run(
                    [str(probe_bin)] + bad_args,
                    capture_output=True,
                    text=True,
                    timeout=15,
                )
                self.assertEqual(r_unbundled.returncode, 2, f"F-03 ({bad_args}): Probe must refuse with exit 2:\n{r_unbundled.stderr}")
                self.assertIn("com.xykong.history-test.", r_unbundled.stderr)

            # 2) Running scripts/test-recent-document-history.sh (default isolated CI mode) must pass
            #    using the mock system controller and NEVER touch live sharedfilelistd (.sfl*)!
            sfl_dir = Path.home() / "Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments"
            before_sfl = set(sfl_dir.glob("com.xykong.history-test.*.sfl*")) if sfl_dir.is_dir() else set()
            r_script = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts/test-recent-document-history.sh")],
                cwd=str(ROOT),
                env=_clean_git_env(FLUX_RECENT_DOC_PROBE_BIN=str(probe_bin), FLUX_RECENT_DOC_LIVE_SYSTEM="0"),
                capture_output=True,
                text=True,
                timeout=45,
            )
            self.assertEqual(r_script.returncode, 0, f"F-03: test-recent-document-history.sh failed:\n{r_script.stdout}\n{r_script.stderr}")
            self.assertIn("PASS [backend=mock] simulated system history loss via mock store", r_script.stdout)
            self.assertIn("PASS [backend=mock] migration, changed identity, unavailable file and explicit clear", r_script.stdout)
            after_sfl = set(sfl_dir.glob("com.xykong.history-test.*.sfl*")) if sfl_dir.is_dir() else set()
            new_sfl = sorted(p.name for p in (after_sfl - before_sfl))
            self.assertEqual(new_sfl, [], f"F-03: Isolated CI mode must not create any .sfl files: {new_sfl}")

    # ------------------------------------------------------------------
    # F-04 (P2): Invalid/negative/octal/overflow FLUX_PACKAGING_TIMEOUT_MS never aborts diagnostic finalization
    # ------------------------------------------------------------------
    def test_f04_invalid_packaging_timeout_values_do_not_abort_diagnostic_collectors(self) -> None:
        update_src = (ROOT / "scripts/diagnose-update.sh").read_text(encoding="utf-8")
        ql_src = (ROOT / "scripts/diagnose-quicklook-session.sh").read_text(encoding="utf-8")

        # Extract the exact validation logic from diagnose-update.sh and resolve_packaging_timeout_ms from diagnose-quicklook-session.sh
        m_ql = re.search(r"(resolve_packaging_timeout_ms\(\)\{.*?\n\})", ql_src, re.S)
        self.assertIsNotNone(m_ql, "F-04: resolve_packaging_timeout_ms helper missing in diagnose-quicklook-session.sh")
        ql_helper = m_ql.group(1)

        m_upd = re.search(r"(  local pkg_budget_ms=12000\n.*?  local pkg_dl_ms=[^\n]+)", update_src, re.S)
        self.assertIsNotNone(m_upd, "F-04: validated pkg_budget_ms block missing in diagnose-update.sh")
        upd_block = m_upd.group(1)

        bad_inputs = [
            "abc",
            "-500",
            "0",
            "600001",
            "9999999999999999999999999",
            "100+200",
            "12.5",
        ]
        valid_inputs = [
            ("5000", "5000"),
            ("08000", "8000"),  # Leading zero must be parsed base-10, not fail as invalid octal!
            ("600000", "600000"),
            ("", "12000"),
        ]

        with tempfile.TemporaryDirectory(prefix="flux-r47-f04-") as td:
            tmp = Path(td)
            for raw in bad_inputs:
                health = tmp / f"ql-health-{abs(hash(raw))}.txt"
                sess = tmp / f"upd-sess-{abs(hash(raw))}.txt"
                health.write_text("", encoding="utf-8")
                sess.write_text("", encoding="utf-8")

                # Quick Look session helper under set -euo pipefail
                ql_cmd = (
                    "set -euo pipefail\n"
                    f"{ql_helper}\n"
                    f'val="$(resolve_packaging_timeout_ms "{health}")"\n'
                    'echo "VAL=$val"\n'
                )
                r_ql = subprocess.run(
                    ["/bin/bash", "-c", ql_cmd],
                    env=_clean_git_env(FLUX_PACKAGING_TIMEOUT_MS=raw),
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(r_ql.returncode, 0, f"F-04 QL bad input {raw!r} aborted:\n{r_ql.stderr}")
                self.assertIn("VAL=12000", r_ql.stdout)
                self.assertIn("packaging-timeout-invalid=yes", health.read_text(encoding="utf-8"))

                # Update diagnostics block under set -euo pipefail
                upd_cmd = (
                    "set -euo pipefail\n"
                    "mono_now_ms() { echo 1000; }\n"
                    f'safe="{tmp}"\n'
                    "run_blk() {\n"
                    f"{upd_block}\n"
                    '  echo "BUDGET=$pkg_budget_ms DL=$pkg_dl_ms"\n'
                    "}\n"
                    f'mv "{sess}" "$safe/session.txt"\n'
                    "run_blk\n"
                )
                r_upd = subprocess.run(
                    ["/bin/bash", "-c", upd_cmd],
                    env=_clean_git_env(FLUX_PACKAGING_TIMEOUT_MS=raw),
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(r_upd.returncode, 0, f"F-04 Update bad input {raw!r} aborted:\n{r_upd.stderr}")
                self.assertIn("BUDGET=12000 DL=13000", r_upd.stdout)
                self.assertIn("packagingTimeoutInvalid=yes", (tmp / "session.txt").read_text(encoding="utf-8"))

            for raw, expected in valid_inputs:
                ql_cmd = (
                    "set -euo pipefail\n"
                    f"{ql_helper}\n"
                    'val="$(resolve_packaging_timeout_ms "")"\n'
                    'echo "VAL=$val"\n'
                )
                r_ql = subprocess.run(
                    ["/bin/bash", "-c", ql_cmd],
                    env=_clean_git_env(FLUX_PACKAGING_TIMEOUT_MS=raw),
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(r_ql.returncode, 0, f"F-04 QL valid input {raw!r} failed:\n{r_ql.stderr}")
                self.assertIn(f"VAL={expected}", r_ql.stdout)


if __name__ == "__main__":
    unittest.main()
