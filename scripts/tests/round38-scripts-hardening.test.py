#!/usr/bin/env python3
"""Isolated regression tests for Round 38 Wave R38-4 (Build, Release, Install, Benchmarks & Docs: B-01..B-23)."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_fake_app(app_dir: Path, min_os: str = "11.0") -> Path:
    (app_dir / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    (app_dir / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    info = {
        "CFBundleIdentifier": "com.xykong.Markdown",
        "CFBundleExecutable": "FluxMarkdown",
        "CFBundleShortVersionString": "1.66.973",
        "CFBundleVersion": "973",
        "LSMinimumSystemVersion": min_os,
    }
    (app_dir / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))
    bin_file = app_dir / "Contents" / "MacOS" / "FluxMarkdown"
    bin_file.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    bin_file.chmod(0o755)
    return app_dir


def _make_valid_layout_cases() -> list[dict]:
    mod = _load_module("verify_math_layout_matrix_r38", ROOT / "scripts" / "issue64" / "verify-math-layout-matrix.py")
    cases = []
    for w in mod.EXPECTED_WIDTHS:
        for z in mod.EXPECTED_ZOOMS:
            for t in mod.EXPECTED_THEMES:
                for c in mod.EXPECTED_CONTEXTS:
                    for l in mod.EXPECTED_LANGUAGES:
                        cases.append({
                            "width": w,
                            "zoom": z,
                            "theme": t,
                            "context": c,
                            "language": l,
                            "caseWidth": float(w) / float(z),
                            "overflowPx": 0.0,
                            "clipped": False,
                            "formulaCount": 10,
                            "renderedCount": 10,
                            "errorCount": 0,
                        })
    return cases


class Round38ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B-01 (P0): Case-aliased directory name collides BEFORE any write
    # ------------------------------------------------------------------
    def test_b01_verify_math_layout_matrix_rejects_case_aliased_directory_outputs(self):
        with tempfile.TemporaryDirectory(prefix="flux-r38-b01-") as d:
            tmp = Path(d)
            cases_dir = tmp / "Cases"
            cases_dir.mkdir()
            inp = cases_dir / "input.json"
            payload_obj = {"cases": _make_valid_layout_cases()}
            original_text = json.dumps(payload_obj, indent=2) + "\n"
            inp.write_text(original_text, encoding="utf-8")

            if (tmp / "cases" / "input.json").exists():
                for flag in ("--output", "--bundle-output"):
                    aliased_out = tmp / "cases" / "input.json"
                    res = subprocess.run(
                        [sys.executable, "-B", str(ROOT / "scripts/issue64/verify-math-layout-matrix.py"),
                         flag, str(aliased_out), str(inp)],
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(res.returncode, 0, f"B-01: {flag} colliding via directory case alias must fail")
                    self.assertEqual(inp.read_text(encoding="utf-8"), original_text, f"B-01: raw input must stay byte-identical ({flag})")

                # Prospective aliased pair (--output Cases/out.json --bundle-output cases/out.json)
                res_pair = subprocess.run(
                    [sys.executable, "-B", str(ROOT / "scripts/issue64/verify-math-layout-matrix.py"),
                     "--output", str(tmp / "Cases" / "out.json"),
                     "--bundle-output", str(tmp / "cases" / "out.json"),
                     str(inp)],
                    capture_output=True, text=True, timeout=20,
                )
                self.assertNotEqual(res_pair.returncode, 0, "B-01: prospective aliased output pair must fail")
                self.assertFalse((tmp / "Cases" / "out.json").exists())

    # ------------------------------------------------------------------
    # B-02 (P1) & B-07 (P2): prepare-release-patch writes payload atomically
    # under normal and -O Python; readback requires matching positive int id
    # ------------------------------------------------------------------
    def test_b02_and_b07_verify_release_correction_patch_roundtrip_and_id_binding(self):
        script = ROOT / "scripts" / "verify-release-correction.py"
        for opt_flags in ([], ["-O"]):
            with tempfile.TemporaryDirectory(prefix="flux-r38-b02-") as d:
                tmp = Path(d)
                rel = {
                    "id": 123456,
                    "tag_name": "v1.66.973",
                    "target_commitish": "master",
                    "name": "v1.66.973",
                    "draft": False,
                    "prerelease": False,
                    "published_at": "2026-12-20T00:00:00Z",
                    "body": "Old body",
                    "assets": [{"id": 1, "name": "FluxMarkdown.dmg", "size": 1024, "digest": "sha256:" + "a" * 64}],
                }
                notes_after = "# Release v1.66.973 🎉\n\n- Unicode 庆祝插画\n- Line 2\n"
                (tmp / "release-before.json").write_text(json.dumps(rel), encoding="utf-8")
                (tmp / "release-current.json").write_text(json.dumps(rel), encoding="utf-8")
                (tmp / "notes-after.md").write_text(notes_after, encoding="utf-8")

                r_prep = subprocess.run(
                    [sys.executable, "-B", *opt_flags, str(script), "prepare-release-patch", "--dir", str(tmp)],
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r_prep.returncode, 0, f"B-02 ({opt_flags}): prepare-release-patch failed: {r_prep.stderr}")
                payload_path = tmp / "payload.json"
                self.assertTrue(payload_path.is_file())
                decoded = json.loads(payload_path.read_text(encoding="utf-8"))
                self.assertEqual(decoded, {"body": notes_after})

                # Valid readback with same positive integer id succeeds!
                rel_after_ok = dict(rel, body=notes_after)
                (tmp / "release-after.json").write_text(json.dumps(rel_after_ok), encoding="utf-8")
                r_ok = subprocess.run(
                    [sys.executable, "-B", *opt_flags, str(script), "verify-release-readback", "--dir", str(tmp)],
                    capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(r_ok.returncode, 0, f"B-07 ({opt_flags}): same-ID readback failed: {r_ok.stderr}")

                # B-07: Different ID, missing ID, bool ID, or string ID must all fail!
                for bad_id in (999999, None, True, "123456", 0, -5):
                    rel_bad = dict(rel, body=notes_after)
                    if bad_id is None:
                        rel_bad.pop("id", None)
                    else:
                        rel_bad["id"] = bad_id
                    (tmp / "release-after.json").write_text(json.dumps(rel_bad), encoding="utf-8")
                    r_bad = subprocess.run(
                        [sys.executable, "-B", *opt_flags, str(script), "verify-release-readback", "--dir", str(tmp)],
                        capture_output=True, text=True, timeout=20,
                    )
                    self.assertNotEqual(r_bad.returncode, 0, f"B-07 ({opt_flags}): bad id={bad_id!r} must be rejected")

    # ------------------------------------------------------------------
    # B-03 (P1) & B-04 (P1): Multi-column pluginkit parsing & upfront
    # schema-2 active ledger validation in BOTH dev & vendor installers
    # ------------------------------------------------------------------
    def test_b03_and_b04_installers_validate_complete_v2_ledger_upfront_and_parse_multicolumn_pluginkit(self):
        r36 = _load_module("round36_hardening_r38", ROOT / "scripts" / "tests" / "round36-scripts-hardening.test.py")

        # 1. B-04: Incomplete 4-field active v2 ledger AND pending election missing expectedExtensionPath
        #    with userHasOrderedIntent=true must fail closed with ZERO defaults mutations in BOTH installers!
        for installer in ("dev", "vendor"):
            for case_name, ledger_obj in (
                ("four-field-v2", {
                    "schemaVersion": 2,
                    "transactionID": "tx-b04-four",
                    "transactionState": "active",
                    "editorsRestored": True,
                }),
                ("missing-path-with-ordered-intent", {
                    "schemaVersion": 2,
                    "transactionID": "tx-b04-missing-path",
                    "transactionState": "active",
                    "editorsRestored": True,
                    "hasPreDisplayOrder": False,
                    "hasPreUserHasOrdered": False,
                    "wroteDisplayOrder": False,
                    "displayOrderIntent": False,
                    "wroteUserHasOrdered": True,
                    "userHasOrderedIntent": True,
                    "priorPluginElection": "disabled",
                    "wrotePluginElection": True,
                    "pluginElectionRollbackState": "pending",
                }),
            ):
                with self.subTest(installer=installer, case=case_name):
                    with tempfile.TemporaryDirectory(prefix="flux-r38-b04-") as d:
                        tmp = Path(d)
                        env, log_dir, app_dir = r36._install_stub_env(tmp)
                        src_app = r36._make_fake_app(tmp / "src" / "FluxMarkdown.app")
                        ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])
                        raw_before = json.dumps(ledger_obj)
                        ledger.write_text(raw_before, encoding="utf-8")

                        # Replace defaults shim to return live userHasOrdered=true (for both `-` and file export)
                        # and log every write/delete!
                        mut_log = tmp / "defaults-mut.log"
                        defaults_shim = Path(env["FLUX_DEFAULTS_BIN"])
                        defaults_shim.write_text(
                            "#!/bin/bash\n"
                            "if [ \"$1\" = domains ]; then\n"
                            "  echo 'com.apple.preferences.extensions.QuickLook'\n"
                            "  exit 0\n"
                            "fi\n"
                            "if [ \"$1\" = export ]; then\n"
                            "  xml='<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>userHasOrdered</key><true/></dict></plist>'\n"
                            "  if [ \"$3\" = - ]; then printf '%s' \"$xml\"; else printf '%s' \"$xml\" > \"$3\"; fi\n"
                            "  exit 0\n"
                            "fi\n"
                            "if [ \"$1\" = write ] || [ \"$1\" = delete ]; then\n"
                            f"  printf '%s\\n' \"$*\" >> \"{mut_log}\"\n"
                            "fi\n"
                            "exit 0\n",
                            encoding="utf-8",
                        )
                        defaults_shim.chmod(0o755)

                        cmd = (
                            ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)]
                            if installer == "dev"
                            else ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(app_dir)]
                        )
                        res = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
                        combined = res.stdout + "\n" + res.stderr
                        self.assertNotEqual(res.returncode, 0, f"B-04 ({installer}/{case_name}): must fail closed")
                        expected_diag = "hasPreDisplayOrder" if case_name == "four-field-v2" else "expectedExtensionPath"
                        self.assertIn(expected_diag, combined, f"B-04 ({installer}/{case_name}): expected upfront ledger rejection ({expected_diag}), got:\n{combined}")
                        self.assertEqual(ledger.read_text(encoding="utf-8"), raw_before, f"B-04 ({installer}/{case_name}): ledger must remain untouched")
                        self.assertFalse(mut_log.exists(), f"B-04 ({installer}/{case_name}): zero defaults mutations permitted before validation")

        # 2. B-03: Multi-column pluginkit output (with spaces in appex path, version, date, UUID, tab)
        #    for priorPluginElection="absent" MUST issue `pluginkit -e default` and verify readback before retiring!
        for installer in ("dev", "vendor"):
            with self.subTest(installer=installer, case="b03-multicolumn"):
                with tempfile.TemporaryDirectory(prefix="flux-r38-b03-") as d:
                    tmp = Path(d)
                    env, _, app_dir = r36._install_stub_env(tmp)
                    space_app_dir = tmp / "My Apps"
                    space_app_dir.mkdir()
                    src_app = r36._make_fake_app(tmp / "src" / "FluxMarkdown.app")
                    fake_bin = src_app / "Contents" / "MacOS" / "FluxMarkdown"
                    fake_bin.write_text("#!/bin/sh\nif [ \"$1\" = \"--default-md-state\" ]; then printf '{}\\n'; fi\nexit 0\n", encoding="utf-8")
                    fake_bin.chmod(0o755)
                    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(src_app)], check=True, capture_output=True)
                    exp_ext = Path(os.path.realpath(str(space_app_dir))) / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
                    ledger = Path(env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"])
                    ledger.write_text(json.dumps({
                        "schemaVersion": 2,
                        "transactionID": "tx-b03-multi",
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
                        "expectedExtensionPath": str(exp_ext),
                    }), encoding="utf-8")

                    # Upgrade defaults stub so BOTH `defaults export <domain> -` AND `defaults export <domain> <file>` work!
                    defaults_shim = Path(env["FLUX_DEFAULTS_BIN"])
                    defaults_shim.write_text(
                        "#!/bin/bash\n"
                        "if [ \"$1\" = domains ]; then\n"
                        "  echo 'com.apple.preferences.extensions.QuickLook'\n"
                        "  exit 0\n"
                        "fi\n"
                        "if [ \"$1\" = export ]; then\n"
                        "  xml='<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>displayOrder</key><array><string>com.xykong.Markdown.QuickLook</string></array><key>userHasOrdered</key><true/></dict></plist>'\n"
                        "  if [ \"$3\" = - ]; then printf '%s' \"$xml\"; else printf '%s' \"$xml\" > \"$3\"; fi\n"
                        "  exit 0\n"
                        "fi\n"
                        "exit 0\n",
                        encoding="utf-8",
                    )
                    defaults_shim.chmod(0o755)

                    pk_state = tmp / "pk-state.txt"
                    pk_state.write_text("+", encoding="utf-8")
                    pk_log = tmp / "pk-calls.log"
                    pk_shim = Path(env["FLUX_PLUGINKIT_BIN"])
                    pk_shim.write_text(
                        "#!/bin/bash\n"
                        f"printf '%s\\n' \"$*\" >> \"{pk_log}\"\n"
                        "if [ \"$1\" = -e ] && [ \"$2\" = default ]; then\n"
                        f"  printf '' > \"{pk_state}\"\n"
                        "  exit 0\n"
                        "fi\n"
                        "if [ \"$1\" = -e ] && [ \"$2\" = use ]; then\n"
                        f"  printf '+' > \"{pk_state}\"\n"
                        "  exit 0\n"
                        "fi\n"
                        f"mk=$(cat \"{pk_state}\")\n"
                        f"printf '%s    com.xykong.Markdown.QuickLook(1.66.973)\\t2026-12-27 12:00:00 +0000\\t12345678-1234-1234-1234-1234567890AB\\t%s\\n' \"$mk\" \"{exp_ext}\"\n"
                        "exit 0\n",
                        encoding="utf-8",
                    )
                    pk_shim.chmod(0o755)
                    env["FLUX_INSTALL_APPDIR"] = str(space_app_dir)

                    cmd = (
                        ["bash", str(ROOT / "scripts/install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)]
                        if installer == "dev"
                        else ["bash", str(ROOT / "scripts/install-flux-markdown.sh"), "--source", str(src_app), "--appdir", str(space_app_dir)]
                    )
                    res = subprocess.run(cmd, cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=30)
                    self.assertEqual(res.returncode, 0, f"B-03 ({installer}): multi-column rollback failed:\n{res.stdout}\n{res.stderr}")
                    self.assertFalse(ledger.exists(), f"B-03 ({installer}): ledger must retire after verified default readback")
                    calls = pk_log.read_text(encoding="utf-8")
                    self.assertIn("-e default -i com.xykong.Markdown.QuickLook", calls, f"B-03 ({installer}): must call pluginkit -e default on multi-column row")

        # Verify vendor DMG installer still contains ZERO literal `python3`!
        vendor_src = (ROOT / "scripts" / "install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertNotIn("python3", vendor_src.lower(), "Vendor installer must contain zero python3 references")

    # ------------------------------------------------------------------
    # B-05 (P1): Duplicate JSON keys in publication checkpoints rejected
    # ------------------------------------------------------------------
    def test_b05_duplicate_json_keys_in_checkpoints_rejected(self):
        release_src = (ROOT / "scripts" / "release.sh").read_text(encoding="utf-8")
        publish_src = (ROOT / "scripts" / "publish-release.sh").read_text(encoding="utf-8")
        hb_src = (ROOT / "scripts" / "update-homebrew-cask.sh").read_text(encoding="utf-8")
        self.assertIn("object_pairs_hook=_strict_json_pairs", release_src)
        self.assertIn("object_pairs_hook=_strict_prep_cp_pairs", release_src)
        self.assertIn("object_pairs_hook=_strict_cp_pairs", publish_src)
        self.assertIn("object_pairs_hook=_strict_pairs", publish_src)
        self.assertIn("object_pairs_hook=_strict_pairs", hb_src)

        # Exercise the exact PY_CP_SAVE and PY_CP_LOAD blocks directly on both duplicate orders!
        m_load = re.search(r"<<'PY_CP_LOAD'\n(.*?)\nPY_CP_LOAD", publish_src, re.S)
        m_save = re.search(r"<<'PY_CP_SAVE'\n(.*?)\nPY_CP_SAVE", publish_src, re.S)
        self.assertIsNotNone(m_load)
        self.assertIsNotNone(m_save)
        for dup_json in (
            '{"version":"1.2.3","manifest_sha256":"' + "a" * 64 + '","github":"complete","sparkle":"pending","sparkle":"complete"}',
            '{"version":"1.2.3","manifest_sha256":"' + "a" * 64 + '","github":"complete","sparkle":"complete","sparkle":"pending"}',
        ):
            with tempfile.TemporaryDirectory(prefix="flux-r38-b05-") as d:
                cp = Path(d) / "publication-checkpoint-v1.2.3.json"
                cp.write_text(dup_json, encoding="utf-8")
                r_load = subprocess.run(
                    [sys.executable, "-B", "-c", m_load.group(1), str(cp), "1.2.3", "a" * 64],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r_load.returncode, 2, f"B-05: PY_CP_LOAD must reject duplicate key: {r_load.stderr}")
                self.assertIn("duplicate JSON key", r_load.stderr)

                r_save = subprocess.run(
                    [sys.executable, "-B", "-c", m_save.group(1), str(cp), "1.2.3", "a" * 64, "complete", "pending", "pending"],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertNotEqual(r_save.returncode, 0, "B-05: PY_CP_SAVE must refuse overwriting duplicate-key checkpoint")
                self.assertEqual(cp.read_text(encoding="utf-8"), dup_json, "B-05: malformed checkpoint must be preserved for inspection")

    # ------------------------------------------------------------------
    # B-06 (P1) & B-11 (P2): prepare-acceptance-app.sh preflight runs under
    # Apple Python 3.9 for both valid sibling and rejected overlap cases
    # ------------------------------------------------------------------
    def test_b06_and_b11_prepare_acceptance_app_preflight_python39_and_specific_diagnostics(self):
        script_src = (ROOT / "scripts" / "prepare-acceptance-app.sh").read_text(encoding="utf-8")
        m_chk = re.search(r"<<'PY_CHK_OVERLAP'\n(.*?)\nPY_CHK_OVERLAP", script_src, re.S)
        self.assertIsNotNone(m_chk)
        py39 = "/usr/bin/python3" if os.path.exists("/usr/bin/python3") else sys.executable

        with tempfile.TemporaryDirectory(prefix="flux-r38-b06-") as d:
            tmp = Path(d)
            src_app = _make_fake_app(tmp / "Source.app")
            good_out = tmp / "SiblingOut.app"

            # Valid sibling preflight under Apple Python 3.9 produces exact 2-line output!
            r_ok = subprocess.run(
                [py39, "-B", "-c", m_chk.group(1), str(src_app), str(good_out)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_ok.returncode, 0, f"B-06: preflight failed on {py39}: {r_ok.stderr}")
            lines = r_ok.stdout.strip().splitlines()
            self.assertEqual(len(lines), 2)
            self.assertEqual(lines[1], "SiblingOut.app")

            # Nested invalid pair under Apple Python 3.9 emits specific overlap diagnostic (no TypeError/Traceback)!
            r_bad = subprocess.run(
                [py39, "-B", "-c", m_chk.group(1), str(src_app), str(src_app / "Nested.app")],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn("overlaps source bundle", r_bad.stderr)
            self.assertNotIn("TypeError", r_bad.stderr)
            self.assertNotIn("Traceback", r_bad.stderr)

    # ------------------------------------------------------------------
    # B-08 (P2): update-homebrew-cask.sh directs retry to --resume-manual
    # when pending handoff exists (while retaining --finalize-homebrew anchor)
    # ------------------------------------------------------------------
    def test_b08_homebrew_retry_directs_to_resume_manual_when_handoff_exists(self):
        hb_src = (ROOT / "scripts" / "update-homebrew-cask.sh").read_text(encoding="utf-8")
        self.assertIn('"$SCRIPT_DIR/publish-release.sh" --finalize-homebrew', hb_src)
        self.assertIn('--resume-manual', hb_src)
        self.assertIn('if [ -e "$PENDING_MANUAL_FILE" ] || [ -L "$PENDING_MANUAL_FILE" ]; then', hb_src)
        runbook = (ROOT / "docs" / "release" / "RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        self.assertIn("--resume-manual <version>", runbook)

    # ------------------------------------------------------------------
    # B-09 (P2): Installer test harnesses strip inherited FLUX_QL_NATIVE_*
    # ------------------------------------------------------------------
    def test_b09_installer_harnesses_isolate_all_four_ql_env_vars(self):
        signing_src = (ROOT / "scripts" / "test-install-signing.sh").read_text(encoding="utf-8")
        r18_src = (ROOT / "scripts" / "tests" / "round18-scripts-hardening.test.py").read_text(encoding="utf-8")
        for label, src in (("test-install-signing.sh", signing_src), ("round18-scripts-hardening.test.py", r18_src)):
            self.assertIn("FLUX_QL_NATIVE_REPAIR_LOCK_FILE", src, f"B-09: {label} must set isolated FLUX_QL_NATIVE_REPAIR_LOCK_FILE")
            self.assertIn("FLUX_QL_NATIVE_GUI_LEDGER_FILE", src, f"B-09: {label} must set isolated FLUX_QL_NATIVE_GUI_LEDGER_FILE")

        r18 = _load_module("round18_env_check_r38", ROOT / "scripts" / "tests" / "round18-scripts-hardening.test.py")
        with tempfile.TemporaryDirectory(prefix="flux-r38-b09-") as d:
            sentinel_ledger = Path(d) / "outer-sentinel-ledger.json"
            sentinel_lock = Path(d) / "outer-sentinel.lock"
            cleaned = r18.clean_git_env(base={
                "FLUX_QL_NATIVE_GUI_LEDGER_FILE": str(sentinel_ledger),
                "FLUX_QL_NATIVE_REPAIR_LOCK_FILE": str(sentinel_lock),
                "FLUX_QL_USER_LOCK_FILE": str(Path(d) / "outer-user.lock"),
            })
            self.assertNotEqual(cleaned["FLUX_QL_NATIVE_GUI_LEDGER_FILE"], str(sentinel_ledger))
            self.assertNotEqual(cleaned["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"], str(sentinel_lock))

    # ------------------------------------------------------------------
    # B-10 (P2): sparkle-on-demand/prepare.py rejects case-aliased output
    # inside Source.app, SDK framework, and runtime framework
    # ------------------------------------------------------------------
    def test_b10_sparkle_prepare_rejects_case_aliased_source_roots(self):
        with tempfile.TemporaryDirectory(prefix="flux-r38-b10-") as d:
            tmp = Path(d)
            old_app = _make_fake_app(tmp / "Source.app")
            sdk = tmp / "Sdk.framework"
            (sdk / "Headers").mkdir(parents=True)
            (sdk / "Headers" / "Sparkle.h").write_text("// h\n", encoding="utf-8")
            rt = tmp / "Runtime.framework"
            rt.mkdir()
            (rt / "Sparkle").write_text("bin", encoding="utf-8")

            if (tmp / "source.app").exists():
                for label, bad_out, expected_msg in (
                    ("app", tmp / "source.app" / "Probe", "overlaps old app"),
                    ("sdk", tmp / "sdk.framework" / "Probe", "overlaps SDK framework"),
                    ("runtime", tmp / "runtime.framework" / "Probe", "overlaps runtime framework"),
                ):
                    res = subprocess.run(
                        [sys.executable, "-B", str(ROOT / "scripts/tests/sparkle-on-demand/prepare.py"),
                         str(old_app), str(sdk), str(rt), str(bad_out)],
                        capture_output=True, text=True, timeout=15,
                    )
                    self.assertNotEqual(res.returncode, 0, f"B-10 ({label}): case alias must be rejected")
                    self.assertIn(expected_msg, res.stderr)
                    self.assertFalse(bad_out.exists(), f"B-10 ({label}): must NOT create output inside source root")

    # ------------------------------------------------------------------
    # B-13 (P2): test-update-locally.sh derives minimumSystemVersion from
    # archived build and rejects 12.0 build paired with 11.0 declaration
    # ------------------------------------------------------------------
    def test_b13_local_update_feed_derives_and_enforces_build_min_os(self):
        src = (ROOT / "scripts" / "test-update-locally.sh").read_text(encoding="utf-8")
        self.assertIn("ACTUAL_MIN_OS", src)
        self.assertIn("/usr/bin/otool", src)
        self.assertIn("understates archived build minimum", src)
        self.assertNotIn('minimumSystemVersion").text = "11.0"', src)

    # ------------------------------------------------------------------
    # B-14 (P2): diagnose-update.sh stages incidents.json via temp + cmp
    # ------------------------------------------------------------------
    def test_b14_diagnose_update_stages_incidents_copy_with_status_and_cmp(self):
        src = (ROOT / "scripts" / "diagnose-update.sh").read_text(encoding="utf-8")
        self.assertIn('local inc_tmp="$raw/incidents.json.staged.$$"', src)
        self.assertIn('/usr/bin/cmp -s "$raw/incident-summary.validated.json" "$inc_tmp"', src)
        self.assertIn("incidentsSummaryUnavailable=true", src)
        self.assertNotIn('/bin/cp "$raw/incident-summary.validated.json" "$safe/incidents.json"', src)

    # ------------------------------------------------------------------
    # B-15 (P2): JS & Swift renderer benchmarks reject 0 or 7 Mermaid
    # diagrams for 05-mermaid.md and accept 8 + plain text 0
    # ------------------------------------------------------------------
    def test_b15_renderer_benchmarks_validate_expected_mermaid_count(self):
        node_code = (
            "import { validatePhaseTimings } from './benchmark/js-bench/bench.mjs';\n"
            "const base = {\n"
            "  had_error_log: false, error_ui_visible: false, render_status: 'completed',\n"
            "  generation_advanced: true, completed_signal: true, has_expected_content: true,\n"
            "  t_js_total_ms: 12, t_md_render_ms: 4, t_dom_ms: 3, t_mermaid_ms: 5,\n"
            "};\n"
            "let failed0 = false;\n"
            "try { validatePhaseTimings({ ...base, mermaid_count: 0, mermaid_phase_observed: false, t_mermaid_ms: 0 }, '05-mermaid.md'); } catch { failed0 = true; }\n"
            "if (!failed0) throw new Error('Must reject 0 diagrams for 05-mermaid.md');\n"
            "let failed7 = false;\n"
            "try { validatePhaseTimings({ ...base, mermaid_count: 7, mermaid_phase_observed: true }, '05-mermaid.md'); } catch { failed7 = true; }\n"
            "if (!failed7) throw new Error('Must reject 7 diagrams for 05-mermaid.md');\n"
            "let failedNoPhase = false;\n"
            "try { validatePhaseTimings({ ...base, mermaid_count: 8, mermaid_phase_observed: false, t_mermaid_ms: 0 }, '05-mermaid.md'); } catch { failedNoPhase = true; }\n"
            "if (!failedNoPhase) throw new Error('Must require Mermaid phase evidence for 05-mermaid.md');\n"
            "validatePhaseTimings({ ...base, mermaid_count: 8, mermaid_phase_observed: true }, '05-mermaid.md');\n"
            "validatePhaseTimings({ ...base, mermaid_count: 0, mermaid_phase_observed: false, t_mermaid_ms: 0 }, '01-small-plain.md');\n"
            "console.log('OK_B15_JS');\n"
        )
        res = subprocess.run(
            ["node", "--input-type=module", "-e", node_code],
            cwd=str(ROOT), capture_output=True, text=True, timeout=20,
        )
        self.assertEqual(res.returncode, 0, f"B-15 JS check failed: {res.stderr}")
        self.assertIn("OK_B15_JS", res.stdout)

        swift_bench = (ROOT / "benchmark" / "swift-bench" / "RenderBenchmarkTests.swift").read_text(encoding="utf-8")
        self.assertIn('"05-mermaid.md": 8', swift_bench)
        self.assertIn('"07-mixed.md": 2', swift_bench)
        self.assertIn("Self.expectedMermaidCount(", swift_bench)
        self.assertIn("mermaid_count: mermaidCount", swift_bench)

    # ------------------------------------------------------------------
    # B-16 (P2): ql-bench.sh preserves relative paths & filenames with `|`
    # and round-trips cleanly through benchmark/compare.py
    # ------------------------------------------------------------------
    def test_b16_ql_bench_relative_ids_and_pipe_filename_roundtrip(self):
        ql_src = (ROOT / "benchmark" / "ql-bench" / "ql-bench.sh").read_text(encoding="utf-8")
        m_sort = re.search(r"<<'PY_SORT_FIXTURES'\n(.*?)\nPY_SORT_FIXTURES", ql_src, re.S)
        m_row = re.search(r"<<'PY_ROW_JSON'\n(.*?)\nPY_ROW_JSON", ql_src, re.S)
        pyeof_blocks = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", ql_src, re.S)
        self.assertIsNotNone(m_sort)
        self.assertIsNotNone(m_row)
        self.assertTrue(pyeof_blocks)
        pub_code = pyeof_blocks[-1]

        with tempfile.TemporaryDirectory(prefix="flux-r38-b16-") as d:
            tmp = Path(d)
            fix = tmp / "fixtures"
            (fix / "a").mkdir(parents=True)
            (fix / "b").mkdir(parents=True)
            f1 = fix / "a" / "example.md"
            f2 = fix / "b" / "example.md"
            f3 = fix / "a|b.md"
            for f in (f1, f2, f3):
                f.write_text("# Heading\n", encoding="utf-8")

            list_f = tmp / "list.nul"
            list_f.write_bytes(b"".join(os.fsencode(str(f)) + b"\x00" for f in (f1, f2, f3)))
            sorted_f = tmp / "sorted.nul"
            ids_f = tmp / "ids.nul"
            r_sort = subprocess.run(
                [sys.executable, "-B", "-c", m_sort.group(1), str(fix), str(list_f), str(sorted_f), str(ids_f)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_sort.returncode, 0, f"B-16 sort failed: {r_sort.stderr}")
            rel_ids = [os.fsdecode(x) for x in ids_f.read_bytes().split(b"\x00") if x]
            self.assertEqual(rel_ids, ["a/example.md", "a|b.md", "b/example.md"])

            row_files = []
            sample_stats = json.dumps({"n": 2, "median": 10.0, "p95": 11.0, "mean": 10.0})
            for idx, fid in enumerate(rel_ids):
                rf = tmp / f"row-{idx}.json"
                r_rw = subprocess.run(
                    [sys.executable, "-B", "-c", m_row.group(1), str(rf), fid, "1", sample_stats, sample_stats],
                    capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(r_rw.returncode, 0, f"B-16 row writer failed: {r_rw.stderr}")
                row_files.append(str(rf))

            res_dir = tmp / "results"
            res_dir.mkdir()
            latest = res_dir / "ql-bench-latest.json"
            r_pub = subprocess.run(
                [sys.executable, "-B", "-c", pub_code, str(res_dir), "2026-12-27_00-00-00", str(latest), "2", *row_files],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_pub.returncode, 0, f"B-16 report writer failed: {r_pub.stderr}")
            report = json.loads(latest.read_text(encoding="utf-8"))
            self.assertEqual([r["fixture"] for r in report["results"]], ["a/example.md", "a|b.md", "b/example.md"])

            # Comparator accepts self-comparison with unique nested & pipe-containing identifiers!
            r_cmp = subprocess.run(
                [sys.executable, "-B", str(ROOT / "benchmark" / "compare.py"), str(latest), str(latest)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_cmp.returncode, 0, f"B-16 compare.py rejected report:\n{r_cmp.stdout}\n{r_cmp.stderr}")

    # ------------------------------------------------------------------
    # B-19..B-23 (P3): Documentation alignment checks
    # ------------------------------------------------------------------
    def test_b19_to_b23_documentation_contracts(self):
        troubleshooting = (ROOT / "docs" / "user" / "TROUBLESHOOTING.md").read_text(encoding="utf-8")
        self.assertIn("com.xykong.Markdown.QuickLook", troubleshooting)
        self.assertNotIn("com.markdownquicklook.app.MarkdownPreview", troubleshooting)
        self.assertIn("TARGET_BUILD_DIR", troubleshooting)

        testing_doc = (ROOT / "docs" / "testing" / "TESTING.md").read_text(encoding="utf-8")
        self.assertIn("TARGET_BUILD_DIR", testing_doc)
        self.assertNotIn("DerivedData/FluxMarkdown-*/Build/Products/Debug", testing_doc)

        arch = (ROOT / "docs" / "dev" / "ARCHITECTURE.md").read_text(encoding="utf-8")
        self.assertIn("RELEASE_1.66.973.md", arch)
        self.assertIn("2,097,152", arch)
        self.assertIn("512,000", arch)

        compat = (ROOT / "docs" / "dev" / "BUILD_COMPATIBILITY.md").read_text(encoding="utf-8")
        self.assertIn("2,097,152", compat)
        self.assertIn("512,000", compat)

        feishu_doc = (ROOT / "docs" / "automation" / "FEISHU_GITHUB_NOTIFICATIONS.md").read_text(encoding="utf-8")
        self.assertNotIn("HTTP 429/5xx", feishu_doc)
        self.assertIn("HTTP 429", feishu_doc)
        self.assertIn("HTTP 5xx", feishu_doc)


if __name__ == "__main__":
    unittest.main(verbosity=2)
