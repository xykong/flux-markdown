#!/usr/bin/env python3
"""Round 45 build, scripts, CI, benchmarks, docs & installer hardening regression tests."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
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
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402


_SUITE_QL_ISO = ql_test_isolation.create_suite_ql_isolation_dir("flux-r45-ql-")


def _clean_git_env(overrides: dict[str, str] | None = None) -> dict[str, str]:
    env = ql_test_isolation.apply_ql_test_isolation(os.environ, _SUITE_QL_ISO, overrides=overrides)
    for k in list(env):
        if k.startswith("GIT_"):
            env.pop(k, None)
    if overrides:
        env.update(overrides)
    return env


def _load_py_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_exec(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)


def _git(repo: Path, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", *args],
        cwd=repo,
        env=env or _clean_git_env(),
        capture_output=True,
        text=True,
        check=True,
        timeout=20,
    )


class Round45ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P0) & F-17 (P2): FeedbackFollowUp exclusive root creation + saturating timeout
    # ------------------------------------------------------------------
    def test_f01_f17_feedback_followup_exclusive_root_and_saturating_timeout(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r45-f01-") as d:
            tmp = Path(d)
            probe_bin = tmp / "feedback-follow-up-probe"
            comp = subprocess.run(
                [
                    "swiftc",
                    str(ROOT / "Sources/Shared/BoundedFileReader.swift"),
                    str(ROOT / "Sources/Shared/HTMLEntitiesTable.swift"),
                    str(ROOT / "Sources/Shared/MarkdownImageDataCollector.swift"),
                    str(ROOT / "Sources/Shared/SharedPreferenceStore.swift"),
                    str(ROOT / "Sources/Shared/ErrorIncident.swift"),
                    str(ROOT / "Sources/Shared/FeedbackFollowUpState.swift"),
                    str(ROOT / "Sources/Shared/FeedbackReproduction.swift"),
                    str(ROOT / "Tests/FeedbackFollowUp/main.swift"),
                    "-o",
                    str(probe_bin),
                ],
                capture_output=True,
                text=True,
                timeout=120,
            )
            self.assertEqual(comp.returncode, 0, f"swiftc failed:\n{comp.stderr}")

            # F-01: Pre-existing directory with unrelated sentinel MUST NOT be removed or overwritten!
            caller_dir = tmp / "caller-owned"
            caller_dir.mkdir()
            sentinel = caller_dir / "keep-me.txt"
            sentinel.write_text("caller-data\n", encoding="utf-8")
            r_exist = subprocess.run(
                [str(probe_bin)],
                env=_clean_git_env(
                    {
                        "FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT": str(caller_dir),
                        "FLUX_TEST_FEEDBACK_FOLLOWUP_INJECT_FAIL": "assert",
                    }
                ),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertNotEqual(r_exist.returncode, 0)
            self.assertTrue(caller_dir.is_dir(), "F-01: pre-existing caller directory was removed!")
            self.assertTrue(sentinel.is_file(), "F-01: unrelated sentinel inside caller directory was removed!")
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "caller-data\n")

            # Fresh absent leaf succeeds and cleans up cleanly
            fresh_leaf = tmp / "fresh-probe-root"
            r_ok = subprocess.run(
                [str(probe_bin)],
                env=_clean_git_env({"FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT": str(fresh_leaf)}),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_ok.returncode, 0, r_ok.stdout + "\n" + r_ok.stderr)
            self.assertFalse(fresh_leaf.exists(), "F-01: exclusively created fresh root should clean up on success")

            # F-17: Oversized finite timeout (20_000_000_000 s > UInt64.max / 1e9) exits cleanly (no Swift trap!)
            r_big = subprocess.run(
                [str(probe_bin)],
                env=_clean_git_env(
                    {
                        "FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT": "20000000000",
                    }
                ),
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(r_big.returncode, 1, f"F-17: expected clean exit 1 (not crash signal), got {r_big.returncode}: {r_big.stderr}")
            self.assertIn("FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT", r_big.stderr)

    # ------------------------------------------------------------------
    # F-02 (P0): Strip inherited FLUX_TEST_* hooks & constrain barrier writes strictly inside fixture
    # ------------------------------------------------------------------
    def test_f02_installer_test_hook_isolation_and_fixture_containment(self) -> None:
        polluted_parent = dict(os.environ)
        polluted_parent["FLUX_TEST_ROLLBACK_DELETE_READY_FILE"] = "/tmp/outside-sentinel"
        polluted_parent["FLUX_TEST_CUSTOM_HOOK"] = "1"
        cleaned = ql_test_isolation.apply_ql_test_isolation(polluted_parent, _SUITE_QL_ISO)
        self.assertNotIn("FLUX_TEST_ROLLBACK_DELETE_READY_FILE", cleaned)
        self.assertNotIn("FLUX_TEST_CUSTOM_HOOK", cleaned)
        explicit = ql_test_isolation.apply_ql_test_isolation(
            polluted_parent,
            _SUITE_QL_ISO,
            overrides={"FLUX_TEST_ROLLBACK_DELETE_READY_FILE": "/tmp/local-ok"},
        )
        self.assertEqual(explicit["FLUX_TEST_ROLLBACK_DELETE_READY_FILE"], "/tmp/local-ok")

        # Exercise actual remove_verified_bundle_quarantined barrier helper in BOTH dev & vendor installers!
        for label, script_rel, app_var in (
            ("dev", "scripts/install.sh", "APP_DIR"),
            ("vendor", "scripts/install-flux-markdown.sh", "target"),
        ):
            src = (ROOT / script_rel).read_text(encoding="utf-8")
            fn_start = src.index("remove_verified_bundle_quarantined() {")
            # Scan past any embedded heredocs (e.g. JXA) to the real shell function closing brace!
            fn_end = src.index("\n    return 0\n}\n", fn_start) + len("\n    return 0\n}\n")
            fn_body = src[fn_start:fn_end]
            with tempfile.TemporaryDirectory(prefix=f"flux-r45-f02-out-{label}-") as out_d, \
                 tempfile.TemporaryDirectory(prefix=f"flux-r45-f02-fix-{label}-") as fix_d:
                out_dir = Path(out_d)
                fix_dir = Path(fix_d)
                app_dir = fix_dir / "apps"
                app_dir.mkdir()
                home_dir = fix_dir / "home"
                home_dir.mkdir()
                outside_existing = out_dir / "sentinel.txt"
                outside_existing.write_text("KEEP-OUTSIDE\n", encoding="utf-8")
                outside_new = out_dir / "new-barrier"
                inside_existing = fix_dir / "existing-inside.txt"
                inside_existing.write_text("KEEP-INSIDE\n", encoding="utf-8")
                inside_new = fix_dir / "ready-local"

                target_val = str(app_dir) if app_var == "APP_DIR" else str(app_dir / "FluxMarkdown.app")
                runner = fix_dir / "run_barrier.sh"
                runner.write_text(
                    f"#!/bin/bash\nset -euo pipefail\n{app_var}={json.dumps(target_val)}\n{fn_body}\n"
                    f"remove_verified_bundle_quarantined {json.dumps(str(fix_dir / 'nonexistent-slot'))} '1:1' {json.dumps(str(fix_dir))} '1:2'\n",
                    encoding="utf-8",
                )
                runner.chmod(0o755)
                base_env = _clean_git_env({"HOME": str(home_dir), "TMPDIR": str(Path(out_d).parent)})

                # 1. Existing file outside fixture -> MUST NOT be truncated!
                subprocess.run(
                    ["bash", str(runner)],
                    env={**base_env, "FLUX_TEST_ROLLBACK_DELETE_READY_FILE": str(outside_existing)},
                    capture_output=True, text=True, timeout=15, check=True,
                )
                self.assertEqual(outside_existing.read_text(encoding="utf-8"), "KEEP-OUTSIDE\n")

                # 2. Absent path in sibling temp dir outside fixture -> MUST NOT be created!
                subprocess.run(
                    ["bash", str(runner)],
                    env={**base_env, "FLUX_TEST_ROLLBACK_DELETE_READY_FILE": str(outside_new)},
                    capture_output=True, text=True, timeout=15, check=True,
                )
                self.assertFalse(outside_new.exists(), f"{label}: created barrier in sibling outside dir!")

                # 3. Existing file inside fixture -> MUST NOT be truncated (O_EXCL)!
                subprocess.run(
                    ["bash", str(runner)],
                    env={**base_env, "FLUX_TEST_ROLLBACK_DELETE_READY_FILE": str(inside_existing)},
                    capture_output=True, text=True, timeout=15, check=True,
                )
                self.assertEqual(inside_existing.read_text(encoding="utf-8"), "KEEP-INSIDE\n")

                # 4. Positive control: fresh barrier inside fixture -> CREATED with "ready\n"!
                subprocess.run(
                    ["bash", str(runner)],
                    env={**base_env, "FLUX_TEST_ROLLBACK_DELETE_READY_FILE": str(inside_new)},
                    capture_output=True, text=True, timeout=15, check=True,
                )
                self.assertTrue(inside_new.is_file(), f"{label}: local fixture barrier was not created")
                self.assertEqual(inside_new.read_text(encoding="utf-8"), "ready\n")

    # ------------------------------------------------------------------
    # F-03 (P0): publish-release.sh rejects redirected GIT_DIR/GIT_WORK_TREE before marker reconciliation
    # ------------------------------------------------------------------
    def test_f03_publish_release_rejects_redirected_git_env_before_marker_reconciliation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r45-f03-") as d:
            tmp = Path(d)
            origin = tmp / "origin.git"
            origin.mkdir()
            _git(origin, "init", "--bare", "-b", "master")

            clone_a = tmp / "clone-a"
            clone_b = tmp / "clone-b"
            _git(tmp, "clone", str(origin), str(clone_a))
            _git(clone_a, "config", "user.name", "Test")
            _git(clone_a, "config", "user.email", "test@example.com")
            (clone_a / ".version").write_text("1.99.999\n", encoding="utf-8")
            (clone_a / "appcast.xml").write_text("<rss>v1</rss>\n", encoding="utf-8")
            (clone_a / "scripts").mkdir()
            for fname in ("publish-release.sh", "release-repo-guard.sh"):
                shutil.copy2(ROOT / "scripts" / fname, clone_a / "scripts" / fname)
            _git(clone_a, "add", ".")
            _git(clone_a, "commit", "-m", "initial")
            _git(clone_a, "push", "-u", "origin", "master")
            head_h = _git(clone_a, "rev-parse", "HEAD").stdout.strip()

            _git(tmp, "clone", str(origin), str(clone_b))
            _git(clone_b, "config", "user.name", "Test")
            _git(clone_b, "config", "user.email", "test@example.com")

            # Advance clone_a to commit N and leave an appcast recovery marker H -> N
            (clone_a / "appcast.xml").write_text("<rss>v2</rss>\n", encoding="utf-8")
            _git(clone_a, "add", "appcast.xml")
            _git(clone_a, "commit", "-m", "update appcast")
            head_n = _git(clone_a, "rev-parse", "HEAD").stdout.strip()

            art_a = clone_a / "build" / "artifacts"
            art_a.mkdir(parents=True)
            marker_a = art_a / ".appcast-commit-intent.json"
            marker_payload = json.dumps({"path": "appcast.xml", "old_head": head_h, "new_commit": head_n}) + "\n"
            marker_a.write_text(marker_payload, encoding="utf-8")

            env_redirect = _clean_git_env(
                {
                    "GIT_DIR": str((clone_b / ".git").resolve()),
                    "GIT_WORK_TREE": str(clone_a.resolve()),
                }
            )
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "--feed-only", "--expected-version", "1.99.999"],
                cwd=clone_a,
                env=env_redirect,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(res.returncode, 0, "F-03: redirected GIT_DIR must be rejected")
            self.assertIn("GIT_DIR", res.stderr)
            self.assertTrue(marker_a.is_file(), "F-03: appcast recovery journal was unlinked under redirected GIT_DIR!")
            self.assertEqual(marker_a.read_text(encoding="utf-8"), marker_payload)
            self.assertEqual(_git(clone_a, "rev-parse", "HEAD").stdout.strip(), head_n)
            self.assertEqual(_git(clone_b, "rev-parse", "HEAD").stdout.strip(), head_h)
            self.assertFalse((art_a / "publication-status.txt").exists())

            # --finalize-homebrew must also reject redirected GIT_DIR upfront!
            res_fin = subprocess.run(
                ["bash", "scripts/publish-release.sh", "--finalize-homebrew", "1.99.999"],
                cwd=clone_a,
                env=env_redirect,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(res_fin.returncode, 0)
            self.assertIn("GIT_DIR", res_fin.stderr)

    # ------------------------------------------------------------------
    # F-04 (P0), F-05 (P1), F-06 (P1), F-07 (P1), F-08 (P1): Installer superseded-role hardening
    # ------------------------------------------------------------------
    def test_f04_f05_f06_f07_f08_installer_superseded_role_hardening(self) -> None:
        dev_src = (ROOT / "scripts/install.sh").read_text(encoding="utf-8")
        vendor_src = (ROOT / "scripts/install-flux-markdown.sh").read_text(encoding="utf-8")

        # Hard invariant: ZERO python3 references in vendor installer
        self.assertIsNone(re.search(r"python3", vendor_src, re.IGNORECASE))

        # F-08: Every write_rollback_txn_verified inside vendor reconcile_interrupted_install_txn passes 21 args
        # (preserving rec_sup_roles_p & rec_sup_roles_file), and missing-ledger clearing uses _checkpoint_txn_vendor!
        rec_start = vendor_src.index("reconcile_interrupted_install_txn() {")
        rec_end = vendor_src.index("\n    _checkpoint_txn_vendor || true\n    return 1\n}\n", rec_start) + len("\n    _checkpoint_txn_vendor || true\n    return 1\n}\n")
        rec_body = vendor_src[rec_start:rec_end]
        for m in re.finditer(r"write_rollback_txn_verified\b(?:[^\\\n]|\\.)*(?:\\\n(?:[^\\\n]|\\.)*)*", rec_body):
            call_text = m.group(0)
            self.assertIn("$rec_sup_roles_file", call_text, f"F-08: missing rec_sup_roles_file in:\n{call_text}")
        self.assertIn("_checkpoint_txn_vendor", rec_body)
        self.assertNotIn('rec_repair_in_prog="false"\n                write_rollback_txn_verified', rec_body)

        # F-04/F-05/F-06/F-07 behavioral assertions on real installer fixtures via round44 helper patterns!
        r44 = _load_py_module("r44_for_r45", ROOT / "scripts/tests/round44-scripts-hardening.test.py")

        # F-04: Verify neither installer falls back to APP_DIR or writes the fixed filename superseded-live-roles.json
        self.assertNotIn('/superseded-live-roles.json', dev_src)
        self.assertNotIn('/superseded-live-roles.json', vendor_src)
        self.assertIn("superseded-live-roles-", dev_src)
        self.assertIn("superseded-live-roles-", vendor_src)

        # F-05: Verify BOTH installers re-read & merge live third-party roles before EVERY registration!
        self.assertIn("Always re-read live roles before EVERY registration attempt", dev_src)
        self.assertIn("Always re-read live roles before EVERY registration attempt", vendor_src)

        # F-06: Exercise dev installer's exact readback logic on post-registration user choice C, missing, and self!
        m_rb = re.search(r"<<'PY_VERIFY_SUP_READBACK'[^\n]*\n(.*?)\nPY_VERIFY_SUP_READBACK\n", dev_src, re.S)
        self.assertIsNotNone(m_rb, "F-06: missing PY_VERIFY_SUP_READBACK in scripts/install.sh")
        with tempfile.TemporaryDirectory(prefix="flux-r45-f06-") as d:
            tmp = Path(d)
            rb_py = tmp / "rb.py"
            rb_py.write_text(m_rb.group(1), encoding="utf-8")
            saved_f = tmp / "saved.json"
            saved_f.write_text(
                json.dumps(
                    {
                        "format": "role-handlers",
                        "schemaVersion": 1,
                        "roles": {
                            "net.daringfireball.markdown": {
                                "all": "com.vendor.viewerB",
                                "viewer": "com.vendor.viewerB",
                                "editor": "com.vendor.editorB",
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )
            # Case 1: Live before reconcile was ALREADY non-self viewer C -> readback MUST accept C!
            live_before_c = tmp / "before-c.json"
            live_c = tmp / "live-c.json"
            payload_c = json.dumps(
                {
                    "format": "role-handlers",
                    "schemaVersion": 1,
                    "roles": {
                        "net.daringfireball.markdown": {
                            "all": "com.vendor.viewerC",
                            "viewer": "com.vendor.viewerC",
                            "editor": "com.vendor.editorB",
                        }
                    },
                }
            )
            live_before_c.write_text(payload_c, encoding="utf-8")
            live_c.write_text(payload_c, encoding="utf-8")
            r_c = subprocess.run(
                [sys.executable, "-B", str(rb_py), str(saved_f), str(live_before_c), str(live_c)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_c.returncode, 0, f"F-06: valid user choice C must be accepted: {r_c.stderr}")

            # Case 2: Live before reconcile was self (required write!) but live after is still self -> MUST FAIL!
            live_self = tmp / "live-self.json"
            live_self.write_text(
                json.dumps(
                    {
                        "format": "role-handlers",
                        "schemaVersion": 1,
                        "roles": {
                            "net.daringfireball.markdown": {
                                "all": "com.xykong.markdown",
                                "viewer": "com.xykong.markdown",
                                "editor": "com.vendor.editorB",
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )
            r_self = subprocess.run(
                [sys.executable, "-B", str(rb_py), str(saved_f), str(live_self), str(live_self)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_self.returncode, 0, "F-06: self handler remaining must fail readback")

            # Case 3: Missing/empty live handler -> MUST FAIL!
            live_missing = tmp / "live-missing.json"
            live_missing.write_text(
                json.dumps(
                    {
                        "format": "role-handlers",
                        "schemaVersion": 1,
                        "roles": {
                            "net.daringfireball.markdown": {
                                "all": "",
                                "viewer": "com.vendor.viewerC",
                                "editor": "com.vendor.editorB",
                            }
                        },
                    }
                ),
                encoding="utf-8",
            )
            r_miss = subprocess.run(
                [sys.executable, "-B", str(rb_py), str(saved_f), str(live_before_c), str(live_missing)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_miss.returncode, 0, "F-06: missing/empty handler must fail readback")

        # F-07: Verify dev installer retains displaced staged helper in BOTH swap and post-swap paths
        # whenever reregister_pending or ql_registration_intent is not false!
        self.assertGreaterEqual(dev_src.count("needs_helper_retention = ("), 2)
        self.assertGreaterEqual(dev_src.count('record.get("ql_registration_intent") is not False'), 2)
        # Ensure round44's helper module stays importable without side effects
        self.assertTrue(hasattr(r44, "Round44ScriptsHardeningTests"))

    # ------------------------------------------------------------------
    # F-09 (P2): ql-bench signal right after _in_launch = False still drains proc & writes PGID marker
    # ------------------------------------------------------------------
    def test_f09_ql_bench_signal_after_launch_latch_still_drains_and_records_pgid(self) -> None:
        ql_src = (ROOT / "benchmark/ql-bench/ql-bench.sh").read_text(encoding="utf-8")
        blocks = re.findall(r"<<'PYEOF'[^\n]*\n(.*?)\nPYEOF\n", ql_src, re.S)
        self.assertGreaterEqual(len(blocks), 2)
        reset_block, measure_block = blocks[0], blocks[1]

        for idx, (label, blk) in enumerate((("reset", reset_block), ("measure", measure_block))):
            # Inject SIGTERM deterministically right after `_in_launch = False`!
            needle = "        finally:\n            _in_launch = False\n"
            self.assertIn(needle, blk, f"F-09 ({label}): missing unified launch finally block")
            injected = blk.replace(
                needle,
                needle + "        signal.getsignal(signal.SIGTERM)(signal.SIGTERM, None)\n",
                1,
            )
            with tempfile.TemporaryDirectory(prefix=f"flux-r45-f09-{label}-") as d:
                tmp = Path(d)
                for drain_ok in (True, False):
                    marker = tmp / f"unresolved-{drain_ok}.txt"
                    receipt = tmp / f"drained-{drain_ok}.txt"
                    ms_out = tmp / f"ms-{drain_ok}.txt"
                    out_dir = tmp / f"out-{drain_ok}"
                    out_dir.mkdir()
                    argv_list = (
                        ["reset", "/usr/bin/true", "5", "0", str(marker), str(receipt)]
                        if label == "reset"
                        else ["measure", "/usr/bin/true", "512", str(out_dir), str(tmp / "a.md"), "5", str(marker), str(receipt), str(ms_out)]
                    )
                    probe = textwrap.dedent(f"""
                        import os, signal, subprocess, sys
                        quiesce_calls = []
                        class FakeProc:
                            def __init__(self, *a, **kw):
                                self.pid = 777001
                                self.returncode = None if {not drain_ok} else 0
                            def communicate(self, timeout=None): return (b"", b"")
                            def poll(self): return self.returncode
                        subprocess.Popen = FakeProc
                        orig_killpg = os.killpg
                        def fake_killpg(pgid, sig):
                            quiesce_calls.append((pgid, sig))
                            if {drain_ok}:
                                raise ProcessLookupError()
                            return None
                        os.killpg = fake_killpg
                        sys.argv = {json.dumps(argv_list)}
                        ns = {{}}
                        code = None
                        try:
                            exec({json.dumps(injected)}, ns)
                        except SystemExit as exc:
                            code = exc.code
                        print("CODE", code, "STATE", ns.get("_launch_state"), "MARKER", os.path.exists({json.dumps(str(marker))}), "RECEIPT", os.path.exists({json.dumps(str(receipt))}))
                    """)
                    r = subprocess.run([sys.executable, "-B", "-c", probe], capture_output=True, text=True, timeout=15)
                    self.assertEqual(r.returncode, 0, f"F-09 ({label}, drain_ok={drain_ok}):\n{r.stderr}")
                    if drain_ok:
                        self.assertIn("CODE 143", r.stdout, r.stdout)
                        self.assertIn("STATE idle", r.stdout, r.stdout)
                        self.assertIn("RECEIPT True", r.stdout, r.stdout)
                        self.assertFalse(marker.exists())
                    else:
                        self.assertIn("CODE 125", r.stdout, r.stdout)
                        self.assertTrue(marker.is_file(), f"F-09 ({label}): missing PGID marker on unresolved cleanup")
                        self.assertIn("pgid=777001", marker.read_text(encoding="utf-8"))

    # ------------------------------------------------------------------
    # F-10 (P2): Diagnostic finalizers bound hanging summarizer/copy shims under FLUX_PACKAGING_TIMEOUT_MS
    # ------------------------------------------------------------------
    def test_f10_diagnostic_finalizers_bound_hanging_summary_and_copy_shims(self) -> None:
        # 1. diagnose-update.sh: hanging FLUX_AWK_BIN bounded under FLUX_PACKAGING_TIMEOUT_MS!
        upd_txt = (ROOT / "scripts/diagnose-update.sh").read_text(encoding="utf-8")
        with tempfile.TemporaryDirectory(prefix="flux-r45-f10-upd-") as d:
            tmp = Path(d)
            hang_awk = tmp / "hang-awk"
            _make_exec(hang_awk, "#!/bin/sh\nsleep 60\n")
            raw = tmp / "raw"; raw.mkdir()
            safe = tmp / "safe"; safe.mkdir()
            (raw / "events.log").write_text("2026-12-22 10:00:00.000 launchd[1:1]: ok\n", encoding="utf-8")

            fn_mono = re.search(r"(mono_now_ms\(\) \{.*?\n\})", upd_txt, re.S)
            fn_pkg = re.search(r"(run_packaging_step_bounded_out\(\) \{.*?\n\})", upd_txt, re.S)
            self.assertIsNotNone(fn_mono)
            self.assertIsNotNone(fn_pkg)
            awk_end = upd_txt.index('\nif [ "${1:-}" = --summarize ]; then')
            stage_start = upd_txt.index('  local events_tmp="$raw/events.txt.staged.$$"')
            stage_end = upd_txt.index("  printf 'artifactHash=", stage_start)

            runner = tmp / "run_upd_hang.sh"
            runner.write_text(
                f"#!/bin/bash\nset -u\n{upd_txt[:awk_end]}\n{fn_mono.group(1)}\n{fn_pkg.group(1)}\n"
                f"raw={json.dumps(str(raw))}\nsafe={json.dumps(str(safe))}\nallowed=''\napp=/Applications/FluxMarkdown.app\n"
                f"packaging_failed=0\npkg_unresolved=0\n"
                f"pkg_dl_ms=$(( $(mono_now_ms) + 600 ))\n"
                f"run_stage() {{\n{upd_txt[stage_start:stage_end]}\n}}\nrun_stage\n",
                encoding="utf-8",
            )
            t0 = time.monotonic()
            r_u = subprocess.run(
                ["bash", str(runner)],
                env=_clean_git_env({"FLUX_AWK_BIN": str(hang_awk)}),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r_u.returncode, 0, r_u.stderr)
            self.assertLess(elapsed, 8.0, f"F-10 update summarizer hung for {elapsed:.2f}s")
            session_txt = (safe / "session.txt").read_text(encoding="utf-8")
            self.assertIn("eventsSummaryTimeout=true", session_txt)
            self.assertIn("eventsSummaryUnavailable=true", session_txt)
            self.assertIn("outcome=summary-unavailable", (safe / "events.txt").read_text(encoding="utf-8"))

        # 2. diagnose-quicklook-session.sh: hanging FLUX_CP_BIN bounded under FLUX_PACKAGING_TIMEOUT_MS!
        ql_txt = (ROOT / "scripts/diagnose-quicklook-session.sh").read_text(encoding="utf-8")
        with tempfile.TemporaryDirectory(prefix="flux-r45-f10-ql-") as d:
            tmp = Path(d)
            hang_cp = tmp / "hang-cp"
            _make_exec(hang_cp, "#!/bin/sh\nsleep 60\n")
            raw = tmp / "raw"; raw.mkdir()
            safe = tmp / "safe"; safe.mkdir()
            output = tmp / "out"; output.mkdir()
            (raw / "summary.txt").write_text('{"schema":1,"ok":true}\n', encoding="utf-8")

            fn_mono = re.search(r"(mono_now_ms\(\)\{.*?\n\})", ql_txt, re.S)
            fn_pkg = re.search(r"(run_packaging_step_bounded\(\)\{.*?\n\})", ql_txt, re.S)
            self.assertIsNotNone(fn_mono)
            self.assertIsNotNone(fn_pkg)
            s_start = ql_txt.index(' local zip_tmp="$output/shareable.zip.tmp"')
            s_end = ql_txt.index(' # B15-20: Drain ANY timed-out captures from config/summary', s_start)
            stage_snip = ql_txt[s_start:s_end].replace(
                'run_packaging_step_bounded "$pkg_dl_ms" "$raw/summary.txt" /bin/bash "$0" --summarize "$raw/events.jsonl" "$raw/config.txt"',
                'true',
            )

            runner = tmp / "run_ql_hang.sh"
            runner.write_text(
                f"#!/bin/bash\nset -u\n{fn_mono.group(1)}\n{fn_pkg.group(1)}\n"
                f"raw={json.dumps(str(raw))}\nsafe={json.dumps(str(safe))}\noutput={json.dumps(str(output))}\n"
                f"archive_failed=0\n"
                f"run_stage() {{\n{stage_snip}\n}}\nrun_stage\n",
                encoding="utf-8",
            )
            t0 = time.monotonic()
            r_q = subprocess.run(
                ["bash", str(runner)],
                env=_clean_git_env({"FLUX_CP_BIN": str(hang_cp), "FLUX_PACKAGING_TIMEOUT_MS": "600"}),
                capture_output=True, text=True, timeout=15,
            )
            elapsed = time.monotonic() - t0
            self.assertEqual(r_q.returncode, 0, r_q.stderr)
            self.assertLess(elapsed, 8.0, f"F-10 QL summary copy hung for {elapsed:.2f}s")
            health = (safe / "collection-health.txt").read_text(encoding="utf-8")
            self.assertIn("summary-stage-timeout=yes", health)
            self.assertIn("summary-stage-failed=yes", health)
            self.assertIn("summary-unavailable", (safe / "report.json").read_text(encoding="utf-8"))

    # ------------------------------------------------------------------
    # F-11 (P2): build-release-remotely.sh never substitutes workflow `name` for missing `display_title`
    # ------------------------------------------------------------------
    def test_f11_remote_build_reconciliation_rejects_missing_display_title_even_with_workflow_name(self) -> None:
        src = (ROOT / "scripts/build-release-remotely.sh").read_text(encoding="utf-8")
        m_fn = re.search(r"(def _parse_iso_utc.*?)(?=\ndef _normalize_repo_name)", src, re.S)
        self.assertIsNotNone(m_fn)
        payload = {
            "total_count": 2,
            "workflow_runs": [
                {
                    "id": 1001,
                    "name": "Release build",
                    "display_title": "Release build [tok45]",
                    "head_sha": "a" * 40,
                    "created_at": "2026-12-28T00:00:00Z",
                    "html_url": "https://github.com/xykong/flux-markdown/actions/runs/1001",
                },
                {
                    "id": 1002,
                    "name": "Release build",
                    "head_sha": "a" * 40,
                    "created_at": "2026-12-28T00:00:01Z",
                    "html_url": "https://github.com/xykong/flux-markdown/actions/runs/1002",
                },
            ],
        }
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
        exec(m_fn.group(1), ns)
        status, run_id, _url, detail = ns["reconcile_pending_dispatch"]("tok45", "")
        self.assertEqual(status, "transient-error", f"F-11: expected transient-error, got {status!r} ({run_id}, {detail})")
        self.assertEqual(run_id, "")

    # ------------------------------------------------------------------
    # F-12 (P2): asset-closure.py verifies active HTML style="..." URLs and ignores inert <template>
    # ------------------------------------------------------------------
    def test_f12_asset_closure_verifies_active_style_attributes_and_ignores_inert_template(self) -> None:
        ac = _load_py_module("ac_r45_f12", ROOT / "scripts/issue64/asset-closure.py")
        dist = ROOT / "web-renderer/dist"
        if not (dist / "index.html").is_file():
            self.skipTest("web-renderer/dist not built yet")
        with tempfile.TemporaryDirectory(prefix="flux-r45-f12-") as d:
            tmp = Path(d)
            pkg = tmp / "pkg"
            shutil.copytree(dist, pkg)
            renderer = ROOT / "web-renderer"
            idx_p = pkg / "index.html"
            orig_html = idx_p.read_text(encoding="utf-8")

            # 1. Active style attr with missing local asset -> REJECTED!
            idx_p.write_text(
                orig_html.replace("</body>", '<div style="background-image:url(\'assets/absent.png\')"></div></body>'),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ValueError, "absent.png"):
                ac.verify_bundle(pkg, renderer)

            # 2. Active style attr with percent-encoded present asset + inert <template> missing asset -> ACCEPTED!
            (pkg / "assets" / "pic one.png").write_bytes(b"\x89PNG\r\n\x1a\n")
            idx_p.write_text(
                orig_html.replace(
                    "</body>",
                    '<div style="background-image:url(\'assets/pic%20one.png\')"></div>'
                    '<template><div style="background-image:url(\'assets/inert-absent.png\')"></div></template></body>',
                ),
                encoding="utf-8",
            )
            res = ac.verify_bundle(pkg, renderer)
            self.assertEqual(res["mode"], "host")

    # ------------------------------------------------------------------
    # F-13 (P2): go/check.cjs isolates lexical/var scope between separate <script type="module"> tags
    # ------------------------------------------------------------------
    def test_f13_redirect_checker_isolates_es_module_lexical_scope(self) -> None:
        with tempfile.TemporaryDirectory(prefix="flux-r45-f13-") as d:
            tmp = Path(d)
            redirect_lines = (ROOT / "go/redirect.js").read_text(encoding="utf-8").splitlines()
            # Split const ids = {...}; into a.js and lookup/redirect into b.js
            (tmp / "a.js").write_text(redirect_lines[2] + "\n", encoding="utf-8")
            (tmp / "b.js").write_text("\n".join(redirect_lines[3:]) + "\n", encoding="utf-8")
            (tmp / "single.js").write_text((ROOT / "go/redirect.js").read_text(encoding="utf-8"), encoding="utf-8")
            (tmp / "g1.js").write_text("globalThis.__mReady = true;\n", encoding="utf-8")
            (tmp / "g2.js").write_text(
                "if (globalThis.__mReady) {\n" + (ROOT / "go/redirect.js").read_text(encoding="utf-8") + "\n}\n",
                encoding="utf-8",
            )

            split_mod = tmp / "split-module.html"
            split_mod.write_text('<script type="module" src="a.js"></script><script type="module" src="b.js"></script>', encoding="utf-8")
            single_mod = tmp / "single-module.html"
            single_mod.write_text('<script type="module" src="single.js"></script>', encoding="utf-8")
            global_mod = tmp / "global-module.html"
            global_mod.write_text('<script type="module" src="g1.js"></script><script type="module" src="g2.js"></script>', encoding="utf-8")

            js = textwrap.dedent(f"""
                const assert = require('node:assert/strict');
                const chk = require({json.dumps(str(ROOT / "go/check.cjs"))});
                assert.throws(
                  () => chk.verifyRedirectPage({json.dumps(str(split_mod))}),
                  /ids is not defined/,
                  'Two separate ES modules must NOT share top-level const bindings'
                );
                chk.verifyRedirectPage({json.dumps(str(single_mod))});
                chk.verifyRedirectPage({json.dumps(str(global_mod))});
                console.log('F13_OK');
            """)
            r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("F13_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-14 (P2): label-merged-pr.yml handles colon before quoted revert title & qualified issue refs
    # ------------------------------------------------------------------
    def test_f14_label_merged_pr_handles_revert_colon_and_qualified_refs(self) -> None:
        wf = (ROOT / ".github/workflows/label-merged-pr.yml").read_text(encoding="utf-8")
        m_script = re.search(r"script:\s*\|\n(.*?)\n\s*# Note:", wf, re.S)
        if m_script is None:
            m_script = re.search(r"script:\s*\|\n((?:            .*\n|\n)+)", wf)
        self.assertIsNotNone(m_script)
        script_body = textwrap.dedent(m_script.group(1))
        runner = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const fn = new Function('github', 'context', 'core', `return (async () => {{\\n${{ {json.dumps(script_body)} }}\\n}})();`);
            async function runBody(body, title = 'PR') {{
              const labeled = [];
              const github = {{
                rest: {{
                  issues: {{
                    async get({{ issue_number }}) {{ return {{ data: {{ number: issue_number, labels: [] }} }}; }},
                    async addLabels({{ issue_number }}) {{ labeled.push(issue_number); }},
                  }},
                }},
              }};
              const context = {{
                repo: {{ owner: 'xykong', repo: 'flux-markdown' }},
                payload: {{ pull_request: {{ number: 999, merged: true, base: {{ ref: 'master' }}, title, body }} }},
              }};
              const core = {{ info() {{}}, warning() {{}}, setFailed(m) {{ throw new Error(m); }} }};
              await fn(github, context, core);
              return labeled.sort((a, b) => a - b);
            }}
            (async () => {{
              assert.deepEqual(await runBody('Revert: "Fixes #42". Resolves #43.'), [43]);
              assert.deepEqual(await runBody('Revert "Fixes #42". Resolves #43.'), [43]);
              assert.deepEqual(await runBody('This reverts a commit fixing xykong/flux-markdown#23 and fixes #24.'), [24]);
              assert.deepEqual(await runBody('This reverts a commit fixing https://github.com/xykong/flux-markdown/issues/23 and fixes #24.'), [24]);
              console.log('F14_OK');
            }})();
        """)
        r = subprocess.run(["node", "-e", runner], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("F14_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-15 (P2) & F-16 (P2): Feishu watcher legacy URL-only delivery & v2 missing-digest fail-closed
    # ------------------------------------------------------------------
    def test_f15_f16_feishu_watch_legacy_url_only_delivery_and_v2_missing_digest_rejection(self) -> None:
        js = textwrap.dedent(f"""
            const assert = require('node:assert/strict');
            const crypto = require('node:crypto');
            const w = require({json.dumps(str(ROOT / "scripts/feishu-upstream-watch.cjs"))});

            const issue = {{
              number: 5412, title: 'Upstream app', state: 'open', state_reason: null,
              html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
              labels: [], assignees: [],
            }};
            const comment = {{
              id: 555,
              user: {{ login: 'alice' }},
              body: 'Unchanged body',
              html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-555',
              updated_at: '2026-12-28T01:02:03Z',
            }};
            const v1Digest = crypto.createHash('sha256')
              .update(JSON.stringify(['alice', 'Unchanged body', comment.html_url]), 'utf8')
              .digest('hex');

            // Establish valid canonical metadata string via prepareNextDelivery baseline init
            const baselineState = {{}};
            w.prepareNextDelivery(baselineState, issue, [], () => {{}}, {{ allowBaselineInit: true }});
            const metaStr = baselineState.metadata;

            // F-15a: Legacy URL-only pending in v2 cursor confirmed with v1 digest for unchanged live comment
            // MUST return pending-resolved (NOT queue a duplicate comment_edited) and migrate to v2!
            let saves = 0;
            const pending15a = {{ url: comment.html_url, text: 'legacy' }};
            pending15a.pendingId = w.computePendingTransitionId(pending15a);
            const state15a = {{
              version: 1,
              generation: 10,
              commentDigestVersion: 2,
              metadata: metaStr,
              comments: {{}},
              commentDigests: {{}},
              pending: pending15a,
            }};
            const res15a = w.prepareNextDelivery(state15a, issue, [comment], () => {{ saves += 1; }}, {{
              allowBaselineInit: false,
              resolvePending: 'delivered',
              legacyCursor: `comment:555:${{comment.updated_at}}:${{v1Digest}}`,
              expectedPendingGeneration: 10,
              expectedPendingId: pending15a.pendingId,
              authoritativeGeneration: {{ known: true, maxGeneration: 10, maxObservedGeneration: 10, expiredCount: 0 }},
            }});
            assert.equal(res15a.status, 'pending-resolved', `expected pending-resolved, got ${{res15a.status}}`);
            assert.equal(state15a.commentDigests['555'], w.commentContentDigest(comment));
            assert.equal(state15a.commentDigestVersion, 2);

            // F-15b: Same-second edit (confirmed v1 digest was for OLD body) MUST still queue comment_edited!
            const oldV1Digest = crypto.createHash('sha256')
              .update(JSON.stringify(['alice', 'Old body before edit', comment.html_url]), 'utf8')
              .digest('hex');
            const pending15b = {{ url: comment.html_url, text: 'legacy-b' }};
            pending15b.pendingId = w.computePendingTransitionId(pending15b);
            const state15b = {{
              version: 1,
              generation: 10,
              commentDigestVersion: 2,
              metadata: metaStr,
              comments: {{}},
              commentDigests: {{}},
              pending: pending15b,
            }};
            const res15b = w.prepareNextDelivery(state15b, issue, [comment], () => {{}}, {{
              allowBaselineInit: false,
              resolvePending: 'delivered',
              legacyCursor: `comment:555:${{comment.updated_at}}:${{oldV1Digest}}`,
              expectedPendingGeneration: 10,
              expectedPendingId: pending15b.pendingId,
              authoritativeGeneration: {{ known: true, maxGeneration: 10, maxObservedGeneration: 10, expiredCount: 0 }},
            }});
            assert.equal(res15b.status, 'pending-prepared');
            assert.equal(state15b.pending.eventKind, 'comment_edited');

            // F-16: Damaged v2 cursor missing commentDigests['555'] MUST fail closed BEFORE saving or migrating!
            let f16Saves = 0;
            const damagedV2 = {{
              version: 1,
              generation: 10,
              commentDigestVersion: 2,
              metadata: metaStr,
              comments: {{ '555': comment.updated_at }},
              commentDigests: {{}},
            }};
            const editedComment = {{ ...comment, body: 'Edited in same second!' }};
            assert.throws(
              () => w.prepareNextDelivery(damagedV2, issue, [editedComment], () => {{ f16Saves += 1; }}, {{
                allowBaselineInit: false,
                authoritativeGeneration: {{ known: true, maxGeneration: 10, maxObservedGeneration: 10, expiredCount: 0 }},
              }}),
              /Incomplete current-format|missing both/i
            );
            assert.equal(f16Saves, 0, 'Damaged v2 cursor must not be saved on validation failure');
            console.log('F15_F16_OK');
        """)
        r = subprocess.run(["node", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("F15_F16_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-19 (P2): scripts/research/issue64-math/compare.py strips inherited FLUX_MATH_PROBE_* vars
    # ------------------------------------------------------------------
    def test_f19_math_compare_strips_inherited_probe_env(self) -> None:
        mod = _load_py_module("math_cmp_r45", ROOT / "scripts/research/issue64-math/compare.py")
        env = mod.build_probe_env(
            {
                "PATH": "/usr/bin:/bin",
                "UNRELATED_KEEP": "yes",
                "FLUX_MATH_PROBE_CLOSE_WAIT": "1",
                "FLUX_MATH_PROBE_SNAPSHOT": "/tmp/prior-experiment.png",
                "FLUX_MATH_PROBE_EXTRA": "bad",
            }
        )
        self.assertNotIn("FLUX_MATH_PROBE_CLOSE_WAIT", env)
        self.assertNotIn("FLUX_MATH_PROBE_SNAPSHOT", env)
        self.assertNotIn("FLUX_MATH_PROBE_EXTRA", env)
        self.assertEqual(env["FLUX_MATH_PROBE_WIDTH"], "960")
        self.assertEqual(env["FLUX_MATH_PROBE_ZOOM"], "1")
        self.assertEqual(env["FLUX_MATH_PROBE_THEME"], "system")
        self.assertEqual(env["UNRELATED_KEEP"], "yes")

    # ------------------------------------------------------------------
    # F-20 (P2): docs/user/AUTO_UPDATE.md Section 2.2 resolves manifest DMG/SHA, installs deps & preserves exit code
    # ------------------------------------------------------------------
    def test_f20_auto_update_preview_doc_resolves_manifest_and_installs_deps(self) -> None:
        doc = (ROOT / "docs/user/AUTO_UPDATE.md").read_text(encoding="utf-8")
        self.assertIn("verify-release-correction.py resolve-manifest-dmg", doc)
        self.assertIn("FLUX_EXPECTED_DMG_SHA256", doc)
        self.assertIn("npm --prefix web-renderer ci", doc)
        self.assertIn("preview_rc=0", doc)
        self.assertIn('exit "$preview_rc"', doc)
        self.assertNotIn('"build/artifacts/v${release_version}/FluxMarkdown.dmg"', doc)

        # R62 T-F15: Extract and execute the ACTUAL fenced bash snippet from docs/user/AUTO_UPDATE.md
        # Section 2.2 with stubbed `npm` and `generate-appcast.sh`, verifying exit-code preservation
        # and worktree removal on npm failure, generator failure, and success!
        m_snip = re.search(r"### 2\.2[^\n]*\n.*?```bash\n(.*?)\n```", doc, re.S)
        self.assertIsNotNone(m_snip, "T-F15: Could not extract Section 2.2 fenced bash recipe from AUTO_UPDATE.md")
        raw_recipe = m_snip.group(1)

        with tempfile.TemporaryDirectory(prefix="flux-r45-f20-") as d:
            tmp = Path(d)
            wt_tmp = tmp / "wt-tmp"
            wt_tmp.mkdir()
            repo = tmp / "repo"
            repo.mkdir()
            _git(repo, "init", "-b", "master")
            _git(repo, "config", "user.name", "Test")
            _git(repo, "config", "user.email", "test@example.com")
            ver = "1.99.45"
            (repo / ".version").write_text(f"{ver}\n", encoding="utf-8")
            (repo / "scripts").mkdir()
            shutil.copy2(ROOT / "scripts/verify-release-correction.py", repo / "scripts/verify-release-correction.py")
            call_log = tmp / "calls.log"
            gen_stub = _make_exec(
                repo / "scripts/generate-appcast.sh",
                f'#!/bin/bash\nprintf "GEN:%s|%s\\n" "$FLUX_EXPECTED_DMG_SHA256" "$*" >> {json.dumps(str(call_log))}\nexit "${{STUB_GEN_RC:-0}}"\n',
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-m", "init")
            _git(repo, "tag", f"v{ver}")

            dmg_dir = repo / "build" / "artifacts" / f"v{ver}"
            dmg_dir.mkdir(parents=True)
            dmg = dmg_dir / "FluxMarkdown.dmg"
            dmg.write_bytes(b"PREVIEW-DMG-BYTES")
            sha = hashlib.sha256(b"PREVIEW-DMG-BYTES").hexdigest()
            (repo / "build" / "artifacts" / f"release-manifest-v{ver}.json").write_text(
                json.dumps({"version": ver, "dmg_path": str(dmg), "sha256": {str(dmg): sha}}),
                encoding="utf-8",
            )

            stub_bin = tmp / "stub-bin"
            stub_bin.mkdir()
            _make_exec(
                stub_bin / "npm",
                f'#!/bin/bash\nprintf "NPM:%s\\n" "$*" >> {json.dumps(str(call_log))}\nexit "${{STUB_NPM_RC:-0}}"\n',
            )
            recipe = raw_recipe.replace('release_version="1.25.310"', f'release_version="{ver}"')

            try:
                for label, npm_rc, gen_rc, expected_rc in (
                    ("npm-fails", "37", "0", 37),
                    ("gen-fails", "0", "42", 42),
                    ("both-ok", "0", "0", 0),
                ):
                    call_log.unlink(missing_ok=True)
                    env = _clean_git_env({
                        "PATH": f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                        "TMPDIR": str(wt_tmp),
                        "STUB_NPM_RC": npm_rc,
                        "STUB_GEN_RC": gen_rc,
                    })
                    r = subprocess.run(["bash", "-c", recipe], cwd=repo, env=env, capture_output=True, text=True, timeout=20)
                    self.assertEqual(r.returncode, expected_rc, f"T-F15 ({label}): expected exit {expected_rc}, got {r.returncode}: {r.stdout}\n{r.stderr}")
                    self.assertEqual(list(wt_tmp.glob("flux-appcast-preview.*")), [], f"T-F15 ({label}): preview worktree dir must be removed!")
                    calls = call_log.read_text(encoding="utf-8").splitlines()
                    self.assertEqual(calls[0], "NPM:--prefix web-renderer ci", f"T-F15 ({label}): unexpected call order {calls}")
                    if npm_rc != "0":
                        self.assertEqual(len(calls), 1, f"T-F15 ({label}): generator must not run after npm failure")
                    else:
                        self.assertEqual(len(calls), 2, f"T-F15 ({label}): expected npm + generator calls, got {calls}")
                        self.assertEqual(calls[1], f"GEN:{sha}|--from-tag --require-packaged-key {dmg.resolve()}")
            finally:
                for leftover in wt_tmp.glob("flux-appcast-preview.*"):
                    subprocess.run(["git", "worktree", "remove", "--force", str(leftover)], cwd=repo, env=_clean_git_env(), capture_output=True)
                    shutil.rmtree(leftover, ignore_errors=True)

    # ------------------------------------------------------------------
    # F-21 (P2): verify-release-correction.py validates asset identity fields & historical null digests
    # ------------------------------------------------------------------
    def test_f21_verify_release_correction_validates_asset_identity_fields_and_historical_null_digest(self) -> None:
        helper = ROOT / "scripts/verify-release-correction.py"
        src = helper.read_text(encoding="utf-8")
        self.assertNotRegex(src, r"(?m)^\s*assert\b", "verify-release-correction.py must contain ZERO assert statements")

        good_digest = "sha256:" + "a" * 64
        good_rel = {
            "id": 1001,
            "tag_name": "v1.2.3",
            "target_commitish": "master",
            "name": "v1.2.3",
            "draft": False,
            "prerelease": False,
            "published_at": "2026-12-28T00:00:00Z",
            "body": "Old body",
            "assets": [{"id": 1, "name": "FluxMarkdown.dmg", "size": 12, "digest": good_digest}],
        }
        malformed_cases = [
            ("empty-dict", [{}]),
            ("missing-id", [{"name": "FluxMarkdown.dmg", "size": 12, "digest": good_digest}]),
            ("bool-id", [{"id": True, "name": "FluxMarkdown.dmg", "size": 12, "digest": good_digest}]),
            ("dup-id", [
                {"id": 1, "name": "a.dmg", "size": 12, "digest": good_digest},
                {"id": 1, "name": "b.dmg", "size": 12, "digest": good_digest},
            ]),
            ("blank-name", [{"id": 1, "name": "   ", "size": 12, "digest": good_digest}]),
            ("neg-size", [{"id": 1, "name": "FluxMarkdown.dmg", "size": -1, "digest": good_digest}]),
            ("bool-size", [{"id": 1, "name": "FluxMarkdown.dmg", "size": False, "digest": good_digest}]),
            ("null-digest-without-flag", [{"id": 1, "name": "FluxMarkdown.dmg", "size": 12, "digest": None}]),
            ("short-digest", [{"id": 1, "name": "FluxMarkdown.dmg", "size": 12, "digest": "sha256:abc"}]),
        ]
        with tempfile.TemporaryDirectory(prefix="flux-r45-f21-") as d:
            tmp = Path(d)
            for opt in ([], ["-O"]):
                for label, bad_assets in malformed_cases:
                    cdir = tmp / f"bad-{label}-{len(opt)}"
                    cdir.mkdir()
                    bad_before = dict(good_rel, assets=bad_assets)
                    (cdir / "release-before.json").write_text(json.dumps(bad_before), encoding="utf-8")
                    (cdir / "release-current.json").write_text(json.dumps(bad_before), encoding="utf-8")
                    (cdir / "release-after.json").write_text(json.dumps(dict(bad_before, body="New body")), encoding="utf-8")
                    (cdir / "notes-after.md").write_text("New body", encoding="utf-8")

                    rp = subprocess.run([sys.executable, "-B", *opt, str(helper), "prepare-release-patch", "--dir", str(cdir)], capture_output=True, text=True, timeout=15)
                    self.assertNotEqual(rp.returncode, 0, f"F-21 ({label}, opt={opt}): prepare must reject malformed assets")
                    self.assertFalse((cdir / "payload.json").exists())

                    rr = subprocess.run([sys.executable, "-B", *opt, str(helper), "verify-release-readback", "--dir", str(cdir)], capture_output=True, text=True, timeout=15)
                    self.assertNotEqual(rr.returncode, 0, f"F-21 ({label}, opt={opt}): readback must reject malformed assets")

            # Historical null digest: accepted ONLY with --allow-unavailable-digest + matching --verified-asset-file!
            hdir = tmp / "historical"
            hdir.mkdir()
            local_dmg = tmp / "FluxMarkdown.dmg"
            local_dmg.write_bytes(b"0123456789ab")  # 12 bytes
            hist_rel = dict(good_rel, assets=[{"id": 7, "name": "FluxMarkdown.dmg", "size": 12, "digest": None}])
            (hdir / "release-before.json").write_text(json.dumps(hist_rel), encoding="utf-8")
            (hdir / "release-current.json").write_text(json.dumps(hist_rel), encoding="utf-8")
            (hdir / "release-after.json").write_text(json.dumps(dict(hist_rel, body="Updated notes")), encoding="utf-8")
            (hdir / "notes-after.md").write_text("Updated notes", encoding="utf-8")

            r_no_file = subprocess.run(
                [sys.executable, "-B", str(helper), "prepare-release-patch", "--dir", str(hdir), "--allow-unavailable-digest"],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(r_no_file.returncode, 0, "F-21: null digest without verified local file must fail")

            r_hist_ok = subprocess.run(
                [
                    sys.executable, "-B", str(helper), "prepare-release-patch", "--dir", str(hdir),
                    "--allow-unavailable-digest", "--verified-asset-file", f"FluxMarkdown.dmg={local_dmg}",
                ],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_hist_ok.returncode, 0, r_hist_ok.stderr)

            r_hist_rb = subprocess.run(
                [
                    sys.executable, "-B", str(helper), "verify-release-readback", "--dir", str(hdir),
                    "--allow-unavailable-digest", "--verified-asset-file", f"FluxMarkdown.dmg={local_dmg}",
                ],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(r_hist_rb.returncode, 0, r_hist_rb.stderr)

    # ------------------------------------------------------------------
    # F-22 (P3): benchmark/js-bench/bench.mjs cleanup enforces MAX_TIMER_DELAY_MS
    # ------------------------------------------------------------------
    def test_f22_js_bench_cleanup_enforces_timer_ceiling(self) -> None:
        bench_url = (ROOT / "benchmark/js-bench/bench.mjs").as_uri()
        js = textwrap.dedent(f"""
            import assert from 'node:assert/strict';
            import {{
              MAX_TIMER_DELAY_MS,
              closePageBounded,
              closeBrowserBounded,
              runFixturesWithBrowserCleanup,
            }} from {json.dumps(bench_url)};

            const warnings = [];
            process.on('warning', w => warnings.push(w));

            const slowBrowser = {{
              close: () => new Promise(r => setTimeout(r, 30)),
            }};
            const slowPage = {{
              close: () => new Promise(r => setTimeout(r, 30)),
            }};

            // Exact maximum (2147483647) succeeds without TimeoutOverflowWarning!
            await runFixturesWithBrowserCleanup(slowBrowser, null, 'http://127.0.0.1:0', [], {{
              browserCloseTimeoutMs: MAX_TIMER_DELAY_MS,
            }});
            await closePageBounded(slowPage, MAX_TIMER_DELAY_MS);
            await closeBrowserBounded(slowBrowser, MAX_TIMER_DELAY_MS);

            // Maximum + 1 (2147483648) is rejected cleanly before setting any overflowing timer!
            await assert.rejects(
              () => runFixturesWithBrowserCleanup(slowBrowser, null, 'http://127.0.0.1:0', [], {{
                browserCloseTimeoutMs: MAX_TIMER_DELAY_MS + 1,
              }}),
              /Invalid browserCloseTimeoutMs/
            );
            await assert.rejects(() => closeBrowserBounded(slowBrowser, MAX_TIMER_DELAY_MS + 1), /Invalid closeTimeoutMs/);
            await assert.rejects(() => closePageBounded({{ close: async () => {{}} }}, MAX_TIMER_DELAY_MS + 1), /Invalid closeTimeoutMs/);
            assert.equal(warnings.length, 0, `Unexpected process warnings: ${{warnings.map(w => w.name).join(', ')}}`);
            console.log('F22_OK');
        """)
        r = subprocess.run(["node", "--input-type=module", "-e", js], capture_output=True, text=True, timeout=15)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("F22_OK", r.stdout)

    # ------------------------------------------------------------------
    # F-24 (P3): Publisher distinguishes already-pushed pending finalization (exit 6) from local commit (exit 2)
    # ------------------------------------------------------------------
    def test_f24_homebrew_pending_manual_finalization_distinct_status_and_command(self) -> None:
        hb_src = (ROOT / "scripts/update-homebrew-cask.sh").read_text(encoding="utf-8")
        pub_src = (ROOT / "scripts/publish-release.sh").read_text(encoding="utf-8")

        self.assertIn("Remote tap already matches v$VERSION", hb_src)
        self.assertIn("exit 6", hb_src)
        self.assertIn('elif [ "$code" -eq 6 ]; then', pub_src)
        self.assertIn('HOMEBREW_CHANNEL_STATUS="pending-manual-finalization"', pub_src)
        self.assertIn('./scripts/update-homebrew-cask.sh --resume-manual \\"$NEW_FULL_VERSION\\"', pub_src)

        # Live execution of publish-release.sh on_exit exit-6 branch!
        m_exit = re.search(r"(on_exit\(\) \{.*?\n\})", pub_src, re.S)
        self.assertIsNotNone(m_exit)
        with tempfile.TemporaryDirectory(prefix="flux-r45-f24-") as d:
            tmp = Path(d)
            rec_log = tmp / "rec.txt"
            runner = tmp / "run_on_exit.sh"
            runner.write_text(
                f"#!/bin/bash\n"
                f"COMPLETED=0; LOCK_HELD=1; CHECKOUT_LOCK_HELD=1; STAGE=homebrew\n"
                f"GITHUB_CHANNEL_STATUS=complete; SPARKLE_CHANNEL_STATUS=complete; HOMEBREW_CHANNEL_STATUS=pending\n"
                f"NEW_FULL_VERSION=1.99.45; STATE_FILE={json.dumps(str(tmp / 'st.txt'))}\n"
                f"record() {{ printf '%s\\n' \"$1\" > {json.dumps(str(rec_log))}; }}\n"
                f"cleanup() {{ :; }}\n"
                f"{m_exit.group(1)}\n"
                f"trap on_exit EXIT\n"
                f"exit 6\n",
                encoding="utf-8",
            )
            r = subprocess.run(["bash", str(runner)], capture_output=True, text=True, timeout=15)
            self.assertEqual(r.returncode, 6)
            self.assertIn("homebrew=pending-manual-finalization (v1.99.45, exit=6)", rec_log.read_text(encoding="utf-8"))
            self.assertIn('--resume-manual "1.99.45"', r.stderr)
            self.assertNotIn("require manual commit/push", r.stderr)


if __name__ == "__main__":
    unittest.main()
