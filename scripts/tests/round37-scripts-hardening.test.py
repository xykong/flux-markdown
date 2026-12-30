#!/usr/bin/env python3
"""Isolated regression tests for Round 37 Wave R37-4 (Build, Scripts, Workflows & Tests: B01..B26).

Compatible with both Homebrew Python 3.12+ and Apple system /usr/bin/python3 (3.9).
Never mutates live preferences, live /Applications, live Git repos, or remote services.
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _make_exec(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from ql_test_isolation import apply_ql_test_isolation


def _clean_git_env(tmp: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    home = tmp / "git-home"
    xdg = tmp / "git-xdg"
    home.mkdir(parents=True, exist_ok=True)
    xdg.mkdir(parents=True, exist_ok=True)
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith("GIT_") and k not in ("HOME", "XDG_CONFIG_HOME")
    }
    env["HOME"] = str(home)
    env["XDG_CONFIG_HOME"] = str(xdg)
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env = apply_ql_test_isolation(env, tmp, overrides=extra)
    return env


def _load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_fake_app(path: Path, helper_body: str = "#!/bin/sh\nexit 0\n") -> Path:
    (path / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    (path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents").mkdir(parents=True, exist_ok=True)
    (path / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.xykong.Markdown",
        "CFBundleShortVersionString": "1.66.973",
        "CFBundleVersion": "973",
    }))
    (path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "com.xykong.Markdown.QuickLook",
    }))
    _make_exec(path / "Contents" / "MacOS" / "FluxMarkdown", helper_body)
    return path


class Round37ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B01 & B10: Canonical manifest (`dmg_path` + `sha256[dmg_path]`) and
    #            strict Homebrew receipt/checkpoint verification (PYTHONOPTIMIZE=0/1)
    # ------------------------------------------------------------------
    def test_b01_b10_verifier_accepts_canonical_manifest_and_rejects_partial_receipts(self):
        helper = ROOT / "scripts" / "verify-release-correction.py"
        with tempfile.TemporaryDirectory(prefix="flux-r37-b01-") as d:
            tmp = Path(d)
            for opt in ("0", "1"):
                env = os.environ.copy()
                env["PYTHONOPTIMIZE"] = opt
                art = tmp / f"art-{opt}"
                tap = tmp / f"tap-{opt}"
                (art / "v1.2.3").mkdir(parents=True)
                (tap / "Casks").mkdir(parents=True)
                (tap / "Drafts").mkdir(parents=True)

                dmg_v = art / "v1.2.3" / "FluxMarkdown.dmg"
                dmg_v.write_bytes(b"VERSIONED-DMG-123")
                sha_v = hashlib.sha256(b"VERSIONED-DMG-123").hexdigest()
                # Shared DMG holds a completely different version!
                (art / "FluxMarkdown.dmg").write_bytes(b"SHARED-DMG-OTHER")

                # Exact schema written by scripts/release-manifest.py!
                mf_bytes = json.dumps({
                    "version": "1.2.3",
                    "dmg_path": str(dmg_v),
                    "sha256": {str(dmg_v): sha_v},
                }).encode("utf-8")
                mf_path = art / "release-manifest-v1.2.3.json"
                mf_path.write_bytes(mf_bytes)
                mf_sha = hashlib.sha256(mf_bytes).hexdigest()

                # 1. resolve-manifest-dmg MUST succeed on canonical schema!
                r_res = subprocess.run(
                    [sys.executable, str(helper), "resolve-manifest-dmg", "--version", "1.2.3", "--artifacts-dir", str(art)],
                    env=env, capture_output=True, text=True,
                )
                self.assertEqual(r_res.returncode, 0, f"B01 opt={opt}: {r_res.stderr}")
                out_obj = json.loads(r_res.stdout)
                self.assertEqual(out_obj["dmg_path"], str(dmg_v))
                self.assertEqual(out_obj["dmg_sha256"], sha_v)

                cask_bytes = f'cask "flux-markdown" do\n  version "1.2.3"\n  sha256 "{sha_v}"\nend\n'.encode("utf-8")
                cask_sha = hashlib.sha256(cask_bytes).hexdigest()
                (tap / "Casks" / "flux-markdown.rb").write_bytes(cask_bytes)
                (tap / "Drafts" / "flux-markdown-official.rb").write_bytes(cask_bytes)

                # 2. B10: Version-only receipt & minimal checkpoint MUST FAIL!
                (art / "homebrew-verified-v1.2.3.json").write_text(json.dumps({"version": "1.2.3"}), encoding="utf-8")
                (art / "publication-checkpoint-v1.2.3.json").write_text(
                    json.dumps({"version": "1.2.3", "homebrew": "complete"}), encoding="utf-8"
                )
                r_min = subprocess.run(
                    [sys.executable, str(helper), "verify-homebrew", "--version", "1.2.3", "--tap-dir", str(tap), "--artifacts-dir", str(art)],
                    env=env, capture_output=True, text=True,
                )
                self.assertNotEqual(r_min.returncode, 0, f"B10 opt={opt}: version-only receipt must fail")

                # 3. Local test origin receipt MUST FAIL!
                canonical_receipt = {
                    "version": "1.2.3",
                    "tap_repo": "xykong/homebrew-tap",
                    "canonical_origin_verified": True,
                    "local_test_origin": False,
                    "manifest_sha256": mf_sha,
                    "dmg_sha256": sha_v,
                    "remote_master_oid": "b" * 40,
                    "rendered_tap_sha256": cask_sha,
                    "rendered_official_sha256": cask_sha,
                }
                canonical_cp = {
                    "version": "1.2.3",
                    "manifest_sha256": mf_sha,
                    "github": "complete",
                    "sparkle": "complete",
                    "homebrew": "complete",
                }
                (art / "publication-checkpoint-v1.2.3.json").write_text(json.dumps(canonical_cp), encoding="utf-8")
                bad_local = dict(canonical_receipt, local_test_origin=True)
                (art / "homebrew-verified-v1.2.3.json").write_text(json.dumps(bad_local), encoding="utf-8")
                r_loc = subprocess.run(
                    [sys.executable, str(helper), "verify-homebrew", "--version", "1.2.3", "--tap-dir", str(tap), "--artifacts-dir", str(art)],
                    env=env, capture_output=True, text=True,
                )
                self.assertNotEqual(r_loc.returncode, 0, f"B10 opt={opt}: local_test_origin=True must fail")

                # 4. Complete canonical receipt + checkpoint MUST PASS!
                (art / "homebrew-verified-v1.2.3.json").write_text(json.dumps(canonical_receipt), encoding="utf-8")
                r_ok = subprocess.run(
                    [sys.executable, str(helper), "verify-homebrew", "--version", "1.2.3", "--tap-dir", str(tap), "--artifacts-dir", str(art)],
                    env=env, capture_output=True, text=True,
                )
                self.assertEqual(r_ok.returncode, 0, f"B01/B10 opt={opt}: canonical receipt failed: {r_ok.stderr}")

    # ------------------------------------------------------------------
    # B02: publish-release.sh --expected-version refuses promoting newer .version B
    #      when recovering older version A, making zero external gh calls!
    # ------------------------------------------------------------------
    def test_b02_publish_release_expected_version_blocks_newer_checkout_before_external_writes(self):
        with tempfile.TemporaryDirectory(prefix="flux-r37-b02-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            scripts_dir = repo / "scripts"
            scripts_dir.mkdir(parents=True)
            for fname in ("publish-release.sh", "release-repo-guard.sh"):
                dst = scripts_dir / fname
                dst.write_text((ROOT / "scripts" / fname).read_text(encoding="utf-8"), encoding="utf-8")
                dst.chmod(0o755)
            # Checkout .version is already prepared for newer version B (1.67.980) while recovering A (1.66.973)!
            (repo / ".version").write_text("1.67.980\n", encoding="utf-8")
            (repo / "build" / "artifacts").mkdir(parents=True)
            gh_log = tmp / "gh-calls.log"
            stub_bin = tmp / "bin"
            _make_exec(stub_bin / "gh", f"#!/bin/sh\necho \"$*\" >> {gh_log}\nexit 0\n")

            git_env = _clean_git_env(tmp, {"PATH": f"{stub_bin}:/usr/bin:/bin"})
            subprocess.check_call(["git", "init", "-b", "master"], cwd=str(repo), env=git_env, stdout=subprocess.DEVNULL)
            subprocess.check_call(["git", "config", "user.name", "T"], cwd=str(repo), env=git_env)
            subprocess.check_call(["git", "config", "user.email", "t@e.com"], cwd=str(repo), env=git_env)
            subprocess.check_call(["git", "add", "."], cwd=str(repo), env=git_env)
            subprocess.check_call(["git", "commit", "-m", "init"], cwd=str(repo), env=git_env, stdout=subprocess.DEVNULL)

            res = subprocess.run(
                ["bash", str(scripts_dir / "publish-release.sh"), "--expected-version", "1.66.973"],
                cwd=str(repo),
                env=git_env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0, "B02: mismatched --expected-version must refuse publication")
            self.assertIn("1.67.980", res.stderr)
            self.assertIn("1.66.973", res.stderr)
            self.assertFalse(gh_log.exists(), "B02: ZERO gh publication calls may execute when version mismatches")

        runbook = (ROOT / "docs" / "release" / "RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        self.assertIn('./scripts/publish-release.sh --expected-version "$release_version"', runbook)

    # ------------------------------------------------------------------
    # B03 & B04: Round 36 regressions survive hostile caller GIT_* and FLUX_SET_DEFAULT_EDITOR=1
    # ------------------------------------------------------------------
    def test_b03_b04_round36_fixtures_remain_isolated_under_hostile_caller_env(self):
        with tempfile.TemporaryDirectory(prefix="flux-r37-b03-") as d:
            tmp = Path(d)
            sentinel = tmp / "sentinel-repo"
            sentinel.mkdir()
            clean = _clean_git_env(tmp)
            subprocess.check_call(["git", "init", "-b", "master"], cwd=str(sentinel), env=clean, stdout=subprocess.DEVNULL)
            subprocess.check_call(["git", "config", "user.name", "SentinelAuthor"], cwd=str(sentinel), env=clean)
            subprocess.check_call(["git", "config", "user.email", "sentinel@example.com"], cwd=str(sentinel), env=clean)
            (sentinel / "sentinel.txt").write_text("KEEP_ME\n", encoding="utf-8")
            subprocess.check_call(["git", "add", "."], cwd=str(sentinel), env=clean)
            subprocess.check_call(["git", "commit", "-m", "sentinel"], cwd=str(sentinel), env=clean, stdout=subprocess.DEVNULL)

            cfg_before = (sentinel / ".git" / "config").read_bytes()
            idx_before = (sentinel / ".git" / "index").read_bytes()
            head_before = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=str(sentinel), env=clean, text=True).strip()

            # Hostile caller env: GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE pointed at sentinel + FLUX_SET_DEFAULT_EDITOR=1!
            hostile_env = os.environ.copy()
            hostile_env["GIT_DIR"] = str(sentinel / ".git")
            hostile_env["GIT_WORK_TREE"] = str(sentinel)
            hostile_env["GIT_INDEX_FILE"] = str(sentinel / ".git" / "index")
            hostile_env["FLUX_SET_DEFAULT_EDITOR"] = "1"
            hostile_env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"] = str(tmp / "leaked-ledger.json")

            res = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py"),
                    "Round36ScriptsHardeningTests.test_b01_install_sh_reconciles_abandoned_native_gui_ledger_before_baseline",
                    "Round36ScriptsHardeningTests.test_b02_py_commit_helpers_refuse_intervening_parent_commit",
                ],
                cwd=str(ROOT),
                env=hostile_env,
                capture_output=True,
                text=True,
                timeout=45,
            )
            self.assertEqual(res.returncode, 0, f"B03/B04 failed under hostile caller env:\n{res.stdout}\n{res.stderr}")
            self.assertEqual((sentinel / ".git" / "config").read_bytes(), cfg_before, "B03: sentinel config mutated")
            self.assertEqual((sentinel / ".git" / "index").read_bytes(), idx_before, "B03: sentinel index mutated")
            head_after = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=str(sentinel), env=clean, text=True).strip()
            self.assertEqual(head_after, head_before)

    # ------------------------------------------------------------------
    # B05 & B06: Vendor installer reconciles abandoned native GUI ledger BEFORE
    #            baseline capture AND restores hijacked editor after forced interruption!
    # ------------------------------------------------------------------
    def test_b05_b06_vendor_installer_gui_ledger_and_interrupted_editor_recovery(self):
        script_text = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"python3", script_text, re.I), "install-flux-markdown.sh must contain ZERO python3 references")

        with tempfile.TemporaryDirectory(prefix="flux-r37-b05-") as d:
            tmp = Path(d)
            home = tmp / "home"
            app_dir = tmp / "Apps"
            stub_bin = tmp / "bin"
            app_support = home / "Library" / "Application Support" / "FluxMarkdown"
            home.mkdir(); app_dir.mkdir(); stub_bin.mkdir(); app_support.mkdir(parents=True)

            ql_plist = tmp / "ql.plist"
            ql_plist.write_bytes(plistlib.dumps({
                "displayOrder": ["com.xykong.Markdown.QuickLook", "com.other.QuickLook"],
                "userHasOrdered": True,
            }))
            defaults_stub = _make_exec(stub_bin / "defaults", f"""#!{sys.executable}
import plistlib, sys
from pathlib import Path
p = Path({json.dumps(str(ql_plist))})
args = sys.argv[1:]
if not args: sys.exit(1)
if args[0] == "domains":
    print("com.apple.preferences.extensions.QuickLook"); sys.exit(0)
if args[0] == "export":
    data = p.read_bytes()
    if args[2] == "-": sys.stdout.buffer.write(data)
    else: Path(args[2]).write_bytes(data)
    sys.exit(0)
d = plistlib.loads(p.read_bytes())
if args[0] == "write":
    key = args[2]
    if args[3] == "-array": d[key] = args[4:]
    elif args[3] == "-bool": d[key] = (args[4].lower() == "true")
    p.write_bytes(plistlib.dumps(d)); sys.exit(0)
if args[0] == "delete":
    d.pop(args[2], None); p.write_bytes(plistlib.dumps(d)); sys.exit(0)
sys.exit(0)
""")
            ext_appex = app_dir / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
            pluginkit_stub = _make_exec(
                stub_bin / "pluginkit",
                f"#!/bin/sh\necho '   com.xykong.Markdown.QuickLook(1.0)\t{ext_appex}'\nexit 0\n",
            )
            lsregister_stub = _make_exec(stub_bin / "lsregister", "#!/bin/sh\nexit 0\n")
            codesign_stub = _make_exec(stub_bin / "codesign", "#!/bin/sh\nexit 0\n")

            # Live editor state file simulating LaunchServices takeover + restoration!
            editor_live = tmp / "editor-live.json"
            editor_live.write_text(json.dumps({"net.daringfireball.markdown": "com.apple.TextEdit"}), encoding="utf-8")
            reconcile_calls = tmp / "reconcile-calls.log"
            kill_once = tmp / "kill-once.flag"
            kill_once.write_text("1", encoding="utf-8")

            helper_body = f"""#!{sys.executable}
import json, os, sys
from pathlib import Path
live_p = Path({json.dumps(str(editor_live))})
calls_p = Path({json.dumps(str(reconcile_calls))})
kill_p = Path({json.dumps(str(kill_once))})
args = sys.argv[1:]
if args == ["--default-md-state"]:
    print(live_p.read_text(encoding="utf-8").strip())
    sys.exit(0)
if len(args) == 2 and args[0] == "--reconcile-editor-state":
    calls_p.write_text((calls_p.read_text() if calls_p.exists() else "") + args[1] + "\\n", encoding="utf-8")
    base = json.loads(Path(args[1]).read_text(encoding="utf-8"))
    live = json.loads(live_p.read_text(encoding="utf-8"))
    for uti, prev in base.items():
        if isinstance(prev, str) and prev and prev.lower() != "com.xykong.markdown":
            if live.get(uti, "").lower() == "com.xykong.markdown":
                live[uti] = prev
    live_p.write_text(json.dumps(live), encoding="utf-8")
    sys.exit(0)
if args and args[0] == "--repair-quicklook":
    # Simulate lsregister hijacking default editor to FluxMarkdown, THEN dying before writing ql-changes.json!
    if kill_p.exists():
        kill_p.unlink()
        live_p.write_text(json.dumps({{"net.daringfireball.markdown": "com.xykong.Markdown"}}), encoding="utf-8")
        sys.exit(137)
    sys.exit(0)
sys.exit(0)
"""
            src_app = _make_fake_app(tmp / "src" / "FluxMarkdown.app", helper_body=helper_body)

            # B06: Seed an abandoned native GUI repair ledger that moved Flux ahead of Other!
            gui_ledger = app_support / "QuickLookRepairLedger.json"
            gui_ledger.write_text(json.dumps({
                "schemaVersion": 2,
                "transactionState": "active",
                "transactionID": "gui-r37-b06",
                "expectedExtensionPath": str(ext_appex),
                "editorsRestored": True,
                "hasPreDisplayOrder": True,
                "preDisplayOrder": ["com.other.QuickLook", "com.xykong.Markdown.QuickLook"],
                "displayOrderIntent": True,
                "wroteDisplayOrder": True,
                "writtenDisplayOrder": ["com.xykong.Markdown.QuickLook", "com.other.QuickLook"],
                "hasPreUserHasOrdered": False,
                "userHasOrderedIntent": True,
                "wroteUserHasOrdered": True,
                "writtenUserHasOrdered": True,
                "priorPluginElection": "default",
                "wrotePluginElection": False,
                "pluginElectionRollbackState": "not-needed",
            }), encoding="utf-8")

            env = {
                "HOME": str(home),
                "TMPDIR": str(tmp),
                "PATH": f"{stub_bin}:/usr/bin:/bin:/usr/sbin:/sbin",
                "FLUX_DEFAULTS_BIN": str(defaults_stub),
                "FLUX_PLUGINKIT_BIN": str(pluginkit_stub),
                "FLUX_LSREGISTER_BIN": str(lsregister_stub),
                "FLUX_QL_USER_LOCK_FILE": str(app_support / "ql-transaction.flock"),
                "FLUX_QL_USER_COMMIT_STATE_FILE": str(app_support / "ql-commit-state.json"),
                "FLUX_QL_NATIVE_REPAIR_LOCK_FILE": str(app_support / "QuickLookRepairGlobal.lock"),
                "FLUX_QL_NATIVE_GUI_LEDGER_FILE": str(gui_ledger),
                "FLUX_EDITOR_RECONCILE_BIN": str(src_app / "Contents" / "MacOS" / "FluxMarkdown"),
            }
            # Patch /usr/bin/codesign call in a temp copy only? Wait: install-flux-markdown.sh calls /usr/bin/codesign
            # directly; let's ad-hoc sign our fake bundle using real /usr/bin/codesign so ZERO patching is needed!
            subprocess.check_call(
                ["/usr/bin/codesign", "--force", "--sign", "-", str(src_app / "Contents" / "PlugIns" / "MarkdownPreview.appex")],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            subprocess.check_call(
                ["/usr/bin/codesign", "--force", "--sign", "-", str(src_app)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )

            # Run 1: Reconciles abandoned GUI ledger (B06) BEFORE baseline, then helper hijacks
            # default editor to FluxMarkdown and dies without writing ql-changes.json (B05)!
            # The installer's rollback trap MUST immediately restore TextEdit via --reconcile-editor-state!
            r1 = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r1.returncode, 0, "Run 1 should fail when helper is killed mid-registration")
            self.assertFalse(gui_ledger.exists(), "B06: Abandoned native GUI ledger must be reconciled & retired BEFORE baseline capture")
            # Confirm live displayOrder was restored to [Other, Flux]!
            mid_prefs = plistlib.loads(ql_plist.read_bytes())
            self.assertEqual(mid_prefs.get("displayOrder"), ["com.other.QuickLook", "com.xykong.Markdown.QuickLook"])
            self.assertTrue(reconcile_calls.exists(), "B05: Rollback after killed registration must invoke --reconcile-editor-state")
            self.assertEqual(
                json.loads(editor_live.read_text(encoding="utf-8"))["net.daringfireball.markdown"],
                "com.apple.TextEdit",
                "B05: Previous default Markdown editor must be restored after interrupted registration",
            )

            # Run 2 (crash-recovery path): Simulate BOTH helper & installer killed (leaving an
            # interrupted repair_in_progress=true txn + hijacked editor + editor-state-before.json)!
            reconcile_calls.unlink()
            editor_live.write_text(json.dumps({"net.daringfireball.markdown": "com.xykong.Markdown"}), encoding="utf-8")
            prev_work = app_dir / ".flux-install.crashed"
            prev_work.mkdir()
            plist_path = prev_work / "ql-domain-before.plist"
            plist_bytes = ql_plist.read_bytes()
            plist_path.write_bytes(plist_bytes)
            (prev_work / "ql-domain-before.meta.json").write_text(json.dumps({
                "state": "present",
                "plist_sha256": hashlib.sha256(plist_bytes).hexdigest(),
            }), encoding="utf-8")
            (prev_work / "ql-election-before.json").write_text(json.dumps({"priorElection": "default"}), encoding="utf-8")
            (prev_work / "editor-state-before.json").write_text(json.dumps({"net.daringfireball.markdown": "com.apple.TextEdit"}), encoding="utf-8")
            p_st = os.stat(prev_work)
            (app_dir / ".flux-install.txn.json").write_text(json.dumps({
                "schema_version": 2,
                "writer": "vendor",
                "phase": "rollback",
                "target": str(app_dir / "FluxMarkdown.app"),
                "bundle_pending": False,
                "reregister_pending": False,
                "ql_prefs_pending": False,
                "ql_election_pending": False,
                "repair_in_progress": True,
                "initial_target_state": "absent",
                "backup": "",
                "backup_id": "",
                "rollback_slot": "",
                "staged": "",
                "staged_id": "",
                "ql_work_dir": str(prev_work),
                "ql_change_ledger": str(prev_work / "ql-changes.json"),
                "user_uid": str(os.getuid()),
                "stage_dir": str(prev_work),
                "stage_dir_id": f"{p_st.st_dev}:{p_st.st_ino}",
                "ql_base_commit_seq": 0,
            }), encoding="utf-8")

            r2 = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)],
                env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r2.returncode, 0, f"B05/B06 Run 2 recovery failed:\nSTDOUT:\n{r2.stdout}\nSTDERR:\n{r2.stderr}")
            self.assertTrue(reconcile_calls.exists(), "B05: Interrupted txn recovery must invoke --reconcile-editor-state")
            self.assertEqual(
                json.loads(editor_live.read_text(encoding="utf-8"))["net.daringfireball.markdown"],
                "com.apple.TextEdit",
                "B05: Interrupted txn recovery must restore hijacked default Markdown editor",
            )

    # ------------------------------------------------------------------
    # B07: Developer installer reconciles native schema-2 committed & active GUI ledgers
    #      and rejects malformed/unresolved ones!
    # ------------------------------------------------------------------
    def test_b07_install_sh_handles_native_schema2_committed_and_malformed_ledgers(self):
        r36 = _load_module(ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py", "r36_mod")
        with tempfile.TemporaryDirectory(prefix="flux-r37-b07-") as d:
            tmp = Path(d)
            env, _, app_dir = r36._install_stub_env(tmp)
            src_app = r36._make_fake_app(tmp / "src" / "FluxMarkdown.app")
            ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])

            # 1. Native schema-2 committed ledger must be retired cleanly!
            ledger.write_text(json.dumps({
                "schemaVersion": 2,
                "transactionState": "committed",
                "transactionID": "tx-committed-b07",
            }), encoding="utf-8")
            r_com = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertEqual(r_com.returncode, 0, f"B07 committed ledger failed:\n{r_com.stderr}")
            self.assertFalse(ledger.exists(), "B07: committed schema-2 ledger must be unlinked")

            # 2. Malformed ledger (missing expectedExtensionPath on pending v2 election) must fail closed!
            ledger.write_text(json.dumps({
                "schemaVersion": 2,
                "transactionState": "active",
                "transactionID": "tx-malformed-b07",
                "editorsRestored": True,
                "hasPreDisplayOrder": False,
                "hasPreUserHasOrdered": False,
                "wroteDisplayOrder": False,
                "displayOrderIntent": False,
                "wroteUserHasOrdered": False,
                "userHasOrderedIntent": False,
                "priorPluginElection": "disabled",
                "wrotePluginElection": True,
                "pluginElectionRollbackState": "pending",
            }), encoding="utf-8")
            r_bad = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)],
                cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30,
            )
            self.assertNotEqual(r_bad.returncode, 0, "B07: malformed v2 pending election ledger must fail closed")
            self.assertTrue(ledger.exists())

    # ------------------------------------------------------------------
    # B08: Case-insensitive APFS aliases cannot write inside protected source/repo roots
    # ------------------------------------------------------------------
    def test_b08_case_insensitive_aliases_blocked_across_acceptance_export_and_backend(self):
        with tempfile.TemporaryDirectory(prefix="flux-r37-b08-") as d:
            tmp = Path(d)
            src_app = _make_fake_app(tmp / "Source.app")
            # Detect whether this volume is case-insensitive (standard macOS APFS is).
            case_insensitive = (tmp / "source.app").exists()
            if case_insensitive:
                # 1. prepare-acceptance-app.sh must reject source.app/Scratch/Accepted.app without creating Scratch!
                r1 = subprocess.run(
                    ["bash", str(ROOT / "scripts" / "prepare-acceptance-app.sh"), str(src_app), str(tmp / "source.app" / "Scratch" / "Accepted.app"), "Debug"],
                    cwd=str(ROOT), capture_output=True, text=True,
                )
                self.assertNotEqual(r1.returncode, 0, "B08: prepare-acceptance-app must reject case-aliased child")
                self.assertIn("overlaps source bundle", r1.stderr, f"B-11: expected overlap diagnostic, got: {r1.stderr!r}")
                self.assertNotIn("Usage:", r1.stderr)
                self.assertNotIn("Traceback", r1.stderr)
                self.assertNotIn("TypeError", r1.stderr)
                self.assertFalse((src_app / "Scratch").exists(), "B08: Source.app must remain untouched on rejection")

                # 2. test-issue64-product-export.sh must reject source.app/Evidence without creating Evidence!
                r2 = subprocess.run(
                    ["bash", str(ROOT / "scripts" / "test-issue64-product-export.sh"), str(src_app), str(tmp / "source.app" / "Evidence")],
                    cwd=str(ROOT), capture_output=True, text=True,
                )
                self.assertNotEqual(r2.returncode, 0, "B08: test-issue64-product-export must reject case-aliased child")
                self.assertFalse((src_app / "Evidence").exists(), "B08: Candidate app must remain untouched on rejection")

                # 3. build-issue64-math-backend.sh must reject WEB-RENDERER/b08-out!
                r3 = subprocess.run(
                    ["bash", str(ROOT / "scripts" / "build-issue64-math-backend.sh"), "current", str(ROOT / "WEB-RENDERER" / "b08-out")],
                    cwd=str(ROOT), capture_output=True, text=True,
                )
                self.assertNotEqual(r3.returncode, 0, "B08: build-issue64-math-backend must reject WEB-RENDERER alias")
                self.assertFalse((ROOT / "web-renderer" / "b08-out").exists())

    # ------------------------------------------------------------------
    # B09: GIT_INDEX_FILE with leading/trailing/all whitespace is rejected literally
    # ------------------------------------------------------------------
    def test_b09_git_index_guard_handles_whitespace_pathnames_literally(self):
        guard = (ROOT / "scripts" / "release-repo-guard.sh").read_text(encoding="utf-8")
        m = re.search(r"<<'PY_GIT_INDEX_SYNC'(?: \|\| true)?\n(.*?)\nPY_GIT_INDEX_SYNC", guard, re.S)
        self.assertIsNotNone(m)
        ns = {}
        exec(m.group(1), ns)
        validate_default = ns["validate_default_git_index"]
        with tempfile.TemporaryDirectory(prefix="flux-r37-b09-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            repo.mkdir()
            clean = _clean_git_env(tmp)
            subprocess.check_call(["git", "init", "-b", "master"], cwd=str(repo), env=clean, stdout=subprocess.DEVNULL)
            # Valid exact default path succeeds
            default_idx = validate_default(repo, env={**clean, "GIT_INDEX_FILE": ".git/index"})
            self.assertEqual(default_idx, Path(os.path.realpath(str(repo / ".git" / "index"))))
            # Trailing space, leading space, and all-whitespace MUST ALL RAISE ValueError!
            for bad_val in (".git/index ", " .git/index", "   ", "\t"):
                with self.assertRaises(ValueError, msg=f"B09: must reject literal GIT_INDEX_FILE={bad_val!r}"):
                    validate_default(repo, env={**clean, "GIT_INDEX_FILE": bad_val})

    # ------------------------------------------------------------------
    # B11 & B12: Per-clause credit independence and spanning visible @handle links
    # ------------------------------------------------------------------
    def test_b11_b12_release_notes_independent_credits_and_spanning_handles(self):
        js = f"""
const mod = require({json.dumps(str(ROOT / 'scripts' / 'render-release-notes.cjs'))});
const assert = require('assert');
function check(body) {{
  const cl = `# Changelog\\n\\n## [9.9.9] - 2026-12-27\\n\\n### Fixed\\n${{body}}\\n`;
  const ex = mod.extractReleaseNotes(cl, '9.9.9');
  mod.verifyReleaseNotesParity(ex.markdown, cl, '9.9.9');
}}
// B11: Valid @bob must NEVER mask invalid reporter [Alice](.../mallory) in EITHER order!
assert.throws(() => check('- Fixed crash reported by [Alice](https://github.com/mallory), implemented by [@bob](https://github.com/bob) in [#44](https://github.com/xykong/flux-markdown/pull/44).'));
assert.throws(() => check('- Fixed crash implemented by [@bob](https://github.com/bob) in [#44](https://github.com/xykong/flux-markdown/pull/44), reported by [Alice](https://github.com/mallory).'));
assert.throws(() => check('- Fixed crash reported by [@alice](https://github.com/alice), implemented by [@bob](https://github.com/bob) in [#44](https://github.com/xykong/flux-markdown/pull/44).'));
// Valid dual-credit item with both profiles and both issue/PR links passes!
check('- Fixed crash reported by [@alice](https://github.com/alice) in [#12](https://github.com/xykong/flux-markdown/issues/12), implemented by [@bob](https://github.com/bob) in [#44](https://github.com/xykong/flux-markdown/pull/44).');
// Single-credit control still passes!
check('- Fixed crash reported by [@alice](https://github.com/alice) in [#12](https://github.com/xykong/flux-markdown/issues/12).');

// B12: Partial handle link where visible suffix falls outside the anchor MUST FAIL!
assert.throws(() => check('- Fixed crash reported by [@ali](https://github.com/ali)ce in [#12](https://github.com/xykong/flux-markdown/issues/12).'));
assert.throws(() => check('- Fixed crash reported by [@ali](https://github.com/ali)**ce** in [#12](https://github.com/xykong/flux-markdown/issues/12).'));
// Punctuation after complete link AND formatting inside complete link MUST PASS!
check('- Fixed crash reported by [@alice](https://github.com/alice), in [#12](https://github.com/xykong/flux-markdown/issues/12).');
check('- Fixed crash reported by [@ali**ce**](https://github.com/alice) in [#12](https://github.com/xykong/flux-markdown/issues/12).');
"""
        res = subprocess.run(["node", "-e", js], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, f"B11/B12 failed:\n{res.stderr}")

    # ------------------------------------------------------------------
    # B13: PR parser protects version decimals, full-width ？, and contrast clause scope
    # ------------------------------------------------------------------
    def test_b13_pr_parser_version_decimals_fullwidth_question_and_contrast_clause(self):
        wf = (ROOT / ".github" / "workflows" / "label-merged-pr.yml").read_text(encoding="utf-8")
        m_helpers = wf.index("const BLOCK_HTML_TAGS = new Set([")
        m_end = wf.index("if (issueNumbers.length === 0)")
        full_block = wf[m_helpers:m_end]
        js = f"""
const assert = require('assert');
function parseIssues(rawBody) {{
  const prBody = String(rawBody || '').replace(/\\r\\n?/g, '\\n');
{full_block}
  return issueNumbers;
}}
assert.deepStrictEqual(parseIssues('Fixes #4 on macOS 11.0?'), []);
assert.deepStrictEqual(parseIssues('Fixes #21？'), []);
assert.deepStrictEqual(parseIssues('Fixes #10, but does this fix #11?'), [10]);
assert.deepStrictEqual(parseIssues('Fixes #12 on macOS 11.0.'), [12]);
"""
        res = subprocess.run(["node", "-e", js], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, f"B13 failed:\n{res.stderr}")

    # ------------------------------------------------------------------
    # B15: Local MathML probe validator rejects empty/missing/duplicate/false cases
    # ------------------------------------------------------------------
    def test_b15_local_math_probe_validator_rejects_incomplete_evidence(self):
        mod = _load_module(ROOT / "scripts" / "issue64" / "verify-math-resource-http.py", "vmr_b15")
        url = "issue64-forbidden-math-glyph.svg"
        # 1. Incomplete empty payload MUST fail!
        with self.assertRaises(ValueError):
            mod.validate_math_probe_payload(json.dumps({"recovered": False, "cases": []}), resource_url=url)
        # 2. Valid 3-case payload passes!
        valid_cases = [
            {
                "caseId": cid,
                "observedSource": mod.expected_math_case_source(cid, url),
                "sourcePreserved": True,
                "followingFormulaRendered": True,
                "exportRejected": True,
                "feedbackTriggerPresent": True,
            }
            for cid in sorted(mod.EXPECTED_MATH_CASE_IDS)
        ]
        good = {"recovered": True, "recoveryFormulaRendered": True, "recoveryFormulaText": "y=2", "cases": valid_cases}
        self.assertEqual(mod.validate_math_probe_payload(json.dumps(good), resource_url=url)["recovered"], True)
        # 3. Duplicate caseId fails!
        dup = dict(good, cases=[valid_cases[0], valid_cases[0], valid_cases[1]])
        with self.assertRaises(ValueError):
            mod.validate_math_probe_payload(json.dumps(dup), resource_url=url)
        # 4. False flag fails!
        bad_flag = dict(good, cases=[dict(valid_cases[0], exportRejected=False), valid_cases[1], valid_cases[2]])
        with self.assertRaises(ValueError):
            mod.validate_math_probe_payload(json.dumps(bad_flag), resource_url=url)
        # 5. Missing y=2 recovery fails!
        bad_rec = dict(good, recoveryFormulaText="z=9")
        with self.assertRaises(ValueError):
            mod.validate_math_probe_payload(json.dumps(bad_rec), resource_url=url)
        # 6. Execute embedded PY_PIN_MATH_BOUNDARY and PYNATIVE blocks from test-issue64-math.sh end-to-end!
        math_sh = (ROOT / "scripts" / "test-issue64-math.sh").read_text(encoding="utf-8")
        self.assertNotIn("frozen_val_dir", math_sh, "Embedded Python blocks must reference frozen_val, not undefined frozen_val_dir")
        m_pin = re.search(r"<<'PY_PIN_MATH_BOUNDARY'\n(.*?)\nPY_PIN_MATH_BOUNDARY\n", math_sh, re.S)
        m_nat = re.search(r"<<'PYNATIVE'\n(.*?)\nPYNATIVE\n", math_sh, re.S)
        self.assertIsNotNone(m_pin)
        self.assertIsNotNone(m_nat)
        with tempfile.TemporaryDirectory(prefix="flux-r37-b15-") as td:
            tmp = Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            (repo / "web-renderer").mkdir()
            env = _clean_git_env(tmp)
            subprocess.run(["git", "init", "-q", "-b", "master"], cwd=repo, env=env, check=True)
            subprocess.run(["git", "config", "user.email", "t@example.com"], cwd=repo, env=env, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, env=env, check=True)
            (repo / "README.md").write_text("hi\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, env=env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, env=env, check=True)
            head_oid = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=env, text=True).strip()
            status_sha = hashlib.sha256(subprocess.check_output(["git", "status", "--porcelain", "-z"], cwd=repo, env=env)).hexdigest()
            frozen_dist = tmp / "dist"
            frozen_dist.mkdir()
            (frozen_dist / "index.html").write_text("<html></html>", encoding="utf-8")
            index_sha = hashlib.sha256(b"<html></html>").hexdigest()
            dist_tree = hashlib.sha256(
                json.dumps({"index.html": {"type": "file", "sha256": index_sha}}, sort_keys=True).encode("utf-8")
            ).hexdigest()
            frozen_val = tmp / "frozen-val"
            (frozen_val / "scripts/issue64").mkdir(parents=True)
            shutil.copy2(ROOT / "scripts/issue64/verify-math-resource-http.py", frozen_val / "scripts/issue64/verify-math-resource-http.py")
            run_dir = tmp / "run"
            run_dir.mkdir()
            (run_dir / "start-pin.json").write_text(json.dumps({
                "startCommit": head_oid,
                "startStatusSha256": status_sha,
                "validationSourceHashes": {},
                "rendererInputTreeHashes": {},
            }), encoding="utf-8")
            (run_dir / "frozen-dist-pin.json").write_text(json.dumps({"treeDigest": dist_tree, "bundleIndexSha256": index_sha}), encoding="utf-8")
            pending_bytes = json.dumps({
                "sourceCommit": head_oid,
                "startCommit": head_oid,
                "bundleIndexSha256": index_sha,
                "frozenBundleTreeSha256": dist_tree,
                "fixtureManifestSha256": "0" * 64,
                "mathCasesSha256": "0" * 64,
                "inputPayloadSha256": "0" * 64,
                "production": {}, "offline": {}, "assetClosure": {}, "resourceFailure": {},
                "mathResourceBoundary": {}, "mathResourceHTTP": {}, "mathLayout": {}, "mathLayoutMatrix": {},
                "referenceGeometry": {}, "firstLoadCompatibility": {},
                "nativeInteractiveSuite": "pending",
            }).encode("utf-8")
            pending_sha = hashlib.sha256(pending_bytes).hexdigest()
            (run_dir / "report.json").write_bytes(pending_bytes)
            (run_dir / "native-suite.log").write_text("PASS\n", encoding="utf-8")
            (run_dir / "math-resource-boundary.json").write_text(json.dumps(good) + "\n", encoding="utf-8")
            (run_dir / "math-resource-boundary.log").write_text("clean\n", encoding="utf-8")
            r_pin = subprocess.run(
                [sys.executable, "-B", "-c", m_pin.group(1), str(run_dir), str(frozen_val / "scripts/issue64/verify-math-resource-http.py")],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertEqual(r_pin.returncode, 0, r_pin.stderr)
            r_nat = subprocess.run(
                [sys.executable, "-B", "-c", m_nat.group(1), str(run_dir), "passed", "0", str(frozen_dist), str(frozen_val), pending_sha],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertEqual(r_nat.returncode, 0, r_nat.stderr)
            self.assertEqual(json.loads((run_dir / "report.json").read_text(encoding="utf-8"))["nativeInteractiveSuite"], "passed")
            # Missing math-resource-boundary-pin.json MUST block status=='passed'!
            (run_dir / "report.json").write_bytes(pending_bytes)
            (run_dir / "math-resource-boundary-pin.json").unlink()
            r_nat_missing = subprocess.run(
                [sys.executable, "-B", "-c", m_nat.group(1), str(run_dir), "passed", "0", str(frozen_dist), str(frozen_val), pending_sha],
                cwd=repo, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(r_nat_missing.returncode, 0, "PYNATIVE status=='passed' must reject missing math-resource-boundary-pin.json")

    # ------------------------------------------------------------------
    # B16, B18 & B21: ql-bench launch signal latching, checked NUL discovery, exclusive archives
    # ------------------------------------------------------------------
    def test_b16_b18_b21_ql_bench_signal_latch_discovery_and_same_second_archives(self):
        ql_src = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
        # B16: Verify launch signal latching exists in BOTH supervisors and never writes drained when signal hits launch!
        blocks = re.findall(r"<<'PYEOF'(?: \|\| rc=\$\?)?\n(.*?)\nPYEOF", ql_src, re.S)
        self.assertGreaterEqual(len(blocks), 2)
        for idx in (0, 1):
            self.assertIn("_in_launch = True", blocks[idx])
            self.assertIn("if not _in_cleanup and not _in_launch:", blocks[idx])
        # Simulate signal delivered inside Popen constructor in reset wrapper -> MUST NOT skip quiesce_group!
        with tempfile.TemporaryDirectory(prefix="flux-r37-b16-") as d:
            tmp = Path(d)
            receipt = tmp / "drained"
            marker = tmp / "unresolved"
            # Run a synthetic test verifying _handle_sig during _in_launch latches instead of raising!
            probe_py = textwrap.dedent(f"""
                import signal, subprocess, sys
                from pathlib import Path
                quiesced = []
                orig_popen = subprocess.Popen
                class FakeProc:
                    def __init__(self, *a, **kw):
                        self.pid = 999999
                        self.returncode = 0
                        # Deliver SIGTERM right inside Popen before assignment returns!
                        signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)
                    def communicate(self, timeout=None): return (b"", b"")
                    def poll(self): return 0
                subprocess.Popen = FakeProc
                sys.argv = ["reset", "/usr/bin/true", "5", "0", {json.dumps(str(marker))}, {json.dumps(str(receipt))}]
                ns = {{}}
                try:
                    exec({json.dumps(blocks[0])}, ns)
                except SystemExit as exc:
                    assert exc.code == 128 + signal.SIGTERM, f"expected 143, got {{exc.code}}"
                    assert Path({json.dumps(str(receipt))}).exists()
            """)
            r16 = subprocess.run([sys.executable, "-c", probe_py], capture_output=True, text=True)
            self.assertEqual(r16.returncode, 0, f"B16 launch signal latch failed:\n{r16.stderr}")

        # B18 & R45 F-23: Failing `find` after partial output must fail discovery before any
        # qlmanage reset/sample call, using the real supported results & qlmanage env overrides!
        with tempfile.TemporaryDirectory(prefix="flux-r37-b18-") as d:
            tmp = Path(d)
            stub_bin = tmp / "bin"
            res_dir = tmp / "results"
            res_dir.mkdir()
            find_log = tmp / "find.log"
            ql_log = tmp / "qlmanage.log"
            fake_ql = stub_bin / "qlmanage"
            _make_exec(
                stub_bin / "find",
                f"#!/bin/sh\necho invoked >> '{find_log}'\nprintf '%s\\0' '{ROOT}/benchmark/fixtures/01-tiny.md'\nexit 1\n",
            )
            _make_exec(
                fake_ql,
                f"#!/bin/sh\necho \"$*\" >> '{ql_log}'\nexit 0\n",
            )
            if not Path("/usr/bin/bc").exists():
                _make_exec(stub_bin / "bc", "#!/bin/sh\necho 1\n")
            r18 = subprocess.run(
                ["bash", str(ROOT / "benchmark" / "ql-bench" / "ql-bench.sh")],
                env={
                    "PATH": f"{stub_bin}:/usr/bin:/bin",
                    "FLUX_QL_BENCH_RESULTS_DIR": str(res_dir),
                    "FLUX_QLMANAGE_BIN": str(fake_ql),
                    "TMPDIR": str(tmp),
                },
                capture_output=True, text=True, timeout=15,
            )
            self.assertTrue(find_log.exists(), f"B18: fake find was never reached (stderr={r18.stderr!r})")
            self.assertNotEqual(r18.returncode, 0, "B18: failing find must abort before any benchmark run")
            self.assertFalse(ql_log.exists(), f"B18: qlmanage must not be invoked after failed discovery: {ql_log.read_text() if ql_log.exists() else ''}")
            self.assertFalse((res_dir / "ql-bench-latest.json").exists())

        # B21: Same-second archive saves must produce 2 distinct readable archives without overwrite!
        save_block = blocks[-1]
        with tempfile.TemporaryDirectory(prefix="flux-r37-b21-") as d:
            tmp = Path(d)
            res_dir = tmp / "results"
            res_dir.mkdir()
            latest = res_dir / "ql-bench-latest.json"
            row_file = tmp / "row-a.json"
            row_file.write_text(json.dumps({
                "fixture": "a.md",
                "size_kb": 1,
                "cold": {"n": 1, "median": 10, "p95": 12},
                "warm": {"n": 1, "median": 5, "p95": 6},
            }) + "\n", encoding="utf-8")
            p1 = subprocess.run([sys.executable, "-c", save_block, str(res_dir), "2026-12-27_12-00-00", str(latest), "1", str(row_file)], capture_output=True, text=True)
            p2 = subprocess.run([sys.executable, "-c", save_block, str(res_dir), "2026-12-27_12-00-00", str(latest), "1", str(row_file)], capture_output=True, text=True)
            self.assertEqual(p1.returncode, 0, p1.stderr)
            self.assertEqual(p2.returncode, 0, p2.stderr)
            a1, a2 = Path(p1.stdout.strip()), Path(p2.stdout.strip())
            self.assertNotEqual(a1.name, a2.name, "B21: Same-second runs must produce distinct archive filenames")
            self.assertTrue(a1.is_file() and a2.is_file())

    # ------------------------------------------------------------------
    # B17 & B22: JS benchmark short-write looping, zero-progress rejection, single close on rename failure
    # ------------------------------------------------------------------
    def test_b17_b22_js_bench_short_writes_and_single_close_on_rename_failure(self):
        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").as_uri()
        js = f"""
import assert from 'assert';
import fs from 'fs';
import os from 'os';
import path from 'path';
import {{ saveBenchmarkReportAtomic }} from {json.dumps(bench_url)};

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-r37-b17-'));
try {{
  const report = {{ meta: {{ timestamp: '2026-12-27T12:00:00Z' }}, results: [{{ fixture: 'a.md' }}] }};
  // 1. Short 4-byte writes must loop until complete full JSON is written!
  const res = saveBenchmarkReportAtomic(dir, 'js-bench', report, {{
    writeSync: (fd, buf, offset, len) => fs.writeSync(fd, buf, offset, Math.min(4, len)),
  }});
  const parsedArchive = JSON.parse(fs.readFileSync(res.outPath, 'utf8'));
  const parsedLatest = JSON.parse(fs.readFileSync(res.latestPath, 'utf8'));
  assert.deepStrictEqual(parsedArchive, report);
  assert.deepStrictEqual(parsedLatest, report);

  // 2. Zero-progress write must throw and NOT leave a truncated archive or corrupt prior latest!
  const beforeFiles = new Set(fs.readdirSync(dir));
  const priorLatest = fs.readFileSync(res.latestPath, 'utf8');
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', {{ meta: {{ timestamp: '2026-12-27T12:00:00Z' }}, results: [] }}, {{
    writeSync: () => 0,
  }}), /zero-progress|Short/i);
  assert.deepStrictEqual(new Set(fs.readdirSync(dir)), beforeFiles);
  assert.strictEqual(fs.readFileSync(res.latestPath, 'utf8'), priorLatest);

  // 3. B22: Rename failure must close each opened descriptor EXACTLY ONCE (never double-close)!
  let nextOpenId = 0;
  const activeFdToOpenId = new Map();
  const closesPerOpenId = new Map();
  assert.throws(() => saveBenchmarkReportAtomic(dir, 'js-bench', report, {{
    openSync: (p, flags, mode) => {{
      const fd = fs.openSync(p, flags, mode);
      const id = ++nextOpenId;
      activeFdToOpenId.set(fd, id);
      closesPerOpenId.set(id, 0);
      return fd;
    }},
    closeSync: (fd) => {{
      const id = activeFdToOpenId.get(fd);
      if (id === undefined) {{
        throw new Error(`Double close on already-closed fd ${{fd}}!`);
      }}
      closesPerOpenId.set(id, (closesPerOpenId.get(id) || 0) + 1);
      activeFdToOpenId.delete(fd);
      return fs.closeSync(fd);
    }},
    renameSync: () => {{ const e = new Error('EISDIR'); e.code = 'EISDIR'; throw e; }},
  }}), /EISDIR/);
  assert.strictEqual(nextOpenId, 2, 'Expected 2 descriptors opened (archive + temp latest)');
  assert.strictEqual(activeFdToOpenId.size, 0, 'Every opened descriptor must be closed');
  for (const [id, cnt] of closesPerOpenId.entries()) {{
    assert.strictEqual(cnt, 1, `open #${{id}} closed ${{cnt}} times`);
  }}
}} finally {{
  fs.rmSync(dir, {{ recursive: true, force: true }});
}}
"""
        res = subprocess.run(["node", "--input-type=module", "-e", js], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, f"B17/B22 failed:\n{res.stderr}")

    # ------------------------------------------------------------------
    # B19: quicklook-load/compare.py rejects forced-cleanup on swiftc before starting probes
    # ------------------------------------------------------------------
    def test_b19_quicklook_load_compare_rejects_forced_cleanup_on_swiftc(self):
        mod = _load_module(ROOT / "benchmark" / "quicklook-load" / "compare.py", "ql_compare_b19")
        calls = []
        def fake_run_probe(argv, env, timeout_s):
            calls.append(argv[0])
            return {"cleanup": "forced-cleanup", "interrupted_sig": 0, "timed_out": False, "returncode": 0, "stdout": "", "stderr": "left child", "pgid": 123}
        mod.run_probe_bounded = fake_run_probe
        with tempfile.TemporaryDirectory(prefix="flux-r37-b19-") as d:
            (Path(d) / "index.html").write_text("<!doctype html><html></html>\n", encoding="utf-8")
            old_argv = sys.argv
            try:
                sys.argv = ["compare.py", "--renderer", "cur", str(d), "--runs", "1"]
                with self.assertRaises(RuntimeError) as ctx:
                    mod.main()
                self.assertIn("forced cleanup", str(ctx.exception).lower())
                self.assertEqual(calls, ["swiftc"], "B19: Must NOT start any probe after compiler forced-cleanup")
            finally:
                sys.argv = old_argv

    # ------------------------------------------------------------------
    # B20, B23, B24, B25, B26: Harness split, crash-index regular-file read loop,
    #                          Feishu pre-send recovery ID log, appcast docs, AGENTS sandbox docs
    # ------------------------------------------------------------------
    def test_b20_b23_b24_b25_b26_remaining_contracts(self):
        # B20: Deterministic regressions live in RenderBenchmarkHarnessTests, NOT RenderBenchmarkTests!
        bench_swift = (ROOT / "benchmark" / "swift-bench" / "RenderBenchmarkTests.swift").read_text(encoding="utf-8")
        harness_swift = (ROOT / "Tests" / "MarkdownTests" / "RenderBenchmarkHarnessTests.swift").read_text(encoding="utf-8")
        self.assertNotIn("func testB15_", bench_swift)
        self.assertNotIn("func testB20_", bench_swift)
        self.assertIn("func testB15_", harness_swift)
        self.assertIn("func testB20_", harness_swift)
        self.assertIn("func testB22_", harness_swift)

        # B23: diagnose-update.sh crash-index counter rejects a directory (non-regular) and accepts empty file!
        du_src = (ROOT / "scripts" / "diagnose-update.sh").read_text(encoding="utf-8")
        m_perl = re.search(r"crash_count_out=\$\(/usr/bin/perl -e '\n(.*?)\n      ' --", du_src, re.S)
        self.assertIsNotNone(m_perl, "B23: crash-index Perl counter must check S_ISREG + sysread loop")
        self.assertIn("S_ISREG", m_perl.group(1))
        self.assertIn("sysread", m_perl.group(1))
        with tempfile.TemporaryDirectory(prefix="flux-r37-b23-") as d:
            tmp = Path(d)
            a_dir = tmp / "crash-dir"
            a_dir.mkdir()
            r_dir = subprocess.run(["/usr/bin/perl", "-e", m_perl.group(1), "--", str(a_dir)], capture_output=True, text=True)
            self.assertEqual(r_dir.returncode, 2, "B23: Directory supplied to crash-index counter must fail with exit 2")
            empty_f = tmp / "empty.txt"
            empty_f.write_bytes(b"")
            r_empty = subprocess.run(["/usr/bin/perl", "-e", m_perl.group(1), "--", str(empty_f)], capture_output=True, text=True)
            self.assertEqual(r_empty.returncode, 0)
            self.assertEqual(r_empty.stdout.strip(), "0")

        # B24: Feishu deliverPending logs validated generation, pending_id, and public URL BEFORE throwing sender!
        feishu_js = f"""
const assert = require('assert');
const mod = require({json.dumps(str(ROOT / 'scripts' / 'feishu-upstream-watch.cjs'))});
(async () => {{
  const state = {{}};
  const issue = {{ title: 't', state: 'open', labels: [], html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412' }};
  mod.prepareNextDelivery(state, issue, [], () => {{}}, {{ allowBaselineInit: true, authoritativeGeneration: {{ known: true, maxGeneration: 0, maxActiveGeneration: 0, expiredCount: 0 }} }});
  const comments = [{{ id: 101, updated_at: '2026-12-27T01:00:00Z', body: 'hello', user: {{ login: 'alice' }}, html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-101' }}];
  mod.prepareNextDelivery(state, issue, comments, () => {{}}, {{ authoritativeGeneration: {{ known: true, maxGeneration: state.generation, maxActiveGeneration: state.generation, expiredCount: 0 }} }});
  assert(state.pending && state.pending.pendingId);
  const logs = [];
  let threw = false;
  try {{
    await mod.deliverPending(state, async () => {{ throw new Error('HTTP 502'); }}, () => {{}}, {{ logger: (m) => logs.push(m) }});
  }} catch (e) {{
    threw = true;
  }}
  assert(threw, 'Expected throwing sender to throw');
  const joined = logs.join('\\n');
  assert(joined.includes('generation=' + state.generation), 'missing generation in pre-send log: ' + joined);
  assert(joined.includes('pending_id=' + state.pending.pendingId), 'missing pending_id in pre-send log: ' + joined);
  assert(joined.includes(state.pending.url), 'missing public url in pre-send log: ' + joined);
  assert(!joined.includes('hello'), 'log must not include message body');
}})().catch(e => {{ console.error(e); process.exit(1); }});
"""
        r24 = subprocess.run(["node", "-e", feishu_js], capture_output=True, text=True)
        self.assertEqual(r24.returncode, 0, f"B24 failed:\n{r24.stderr}")

        # B25: AUTO_UPDATE.md and .sparkle-keys/README.md use valid generate-appcast.sh flags & FluxMarkdown.dmg!
        auto_doc = (ROOT / "docs" / "user" / "AUTO_UPDATE.md").read_text(encoding="utf-8")
        key_doc = (ROOT / ".sparkle-keys" / "README.md").read_text(encoding="utf-8")
        gen_sh = (ROOT / "scripts" / "generate-appcast.sh").read_text(encoding="utf-8")
        self.assertNotIn("--require-tag", auto_doc)
        self.assertIn("--from-tag --require-packaged-key", auto_doc)
        self.assertNotIn("MarkdownPreviewEnhanced", key_doc)
        self.assertIn("--from-tag --require-packaged-key", key_doc)
        self.assertIn("--from-tag)", gen_sh)
        self.assertIn("--require-packaged-key)", gen_sh)

        # B26: AGENTS.md distinguishes unsandboxed host app from sandboxed Quick Look extension & SearchLauncher!
        agents = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
        self.assertNotIn("- **Sandbox**: App Sandbox enabled. Read-only access to files.", agents)
        self.assertIn("unsandboxed", agents)
        self.assertIn("MarkdownPreview", agents)
        self.assertIn("SearchLauncher", agents)


if __name__ == "__main__":
    unittest.main()
