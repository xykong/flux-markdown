#!/usr/bin/env python3
"""Round 62 end-to-end regression tests for Wave D1-D4 script, test-harness, and doc fixes."""

import ast
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
from ql_test_isolation import ScopedProcessGroup, apply_ql_test_isolation


def _clean_env(tmp: Path, overrides=None):
    return apply_ql_test_isolation(dict(os.environ), tmp, overrides=overrides)


class Round62ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # T-F05 (P1): Executable verification of HOMEBREW_SUBMISSION.md manual snippet
    # ------------------------------------------------------------------
    def test_tf05_homebrew_manual_snippet_uses_canonical_dmg_url_and_verifies_sha(self):
        doc_text = (ROOT / "docs/release/HOMEBREW_SUBMISSION.md").read_text(encoding="utf-8")
        fence_match = re.search(
            r"```bash\n(set -euo pipefail\nVERSION=\"<NEW_VERSION>\".*?SHA256=\"\$PUBLIC_SHA256\")",
            doc_text,
            re.DOTALL,
        )
        self.assertIsNotNone(fence_match, "Expected hardened manual Homebrew verification snippet in HOMEBREW_SUBMISSION.md")
        verify_snippet = fence_match.group(1)
        self.assertIn("/releases/download/v${VERSION}/FluxMarkdown.dmg", verify_snippet)
        self.assertNotIn("FluxMarkdown-${VERSION}.dmg", verify_snippet)

        with tempfile.TemporaryDirectory(prefix="flux-r62-tf05-") as d:
            tmp = Path(d)
            repo = tmp / "repo"
            ver = "1.66.973"
            dmg_rel = f"build/artifacts/v{ver}/FluxMarkdown.dmg"
            dmg_file = repo / dmg_rel
            dmg_file.parent.mkdir(parents=True)
            dmg_bytes = b"FLUX_R62_CANONICAL_DMG_BYTES\n"
            dmg_file.write_bytes(dmg_bytes)
            dmg_sha = hashlib.sha256(dmg_bytes).hexdigest()

            manifest = repo / f"build/artifacts/release-manifest-v{ver}.json"
            manifest.write_text(
                json.dumps({"version": ver, "dmg_path": dmg_rel, "sha256": {dmg_rel: dmg_sha}}),
                encoding="utf-8",
            )

            stub_bin = tmp / "bin"
            stub_bin.mkdir()
            url_log = tmp / "curl-urls.log"
            serve_file = tmp / "served.dmg"
            serve_file.write_bytes(dmg_bytes)

            curl_stub = stub_bin / "curl"
            curl_stub.write_text(
                "#!/bin/bash\n"
                "set -euo pipefail\n"
                "out=''\n"
                "url=''\n"
                "while [ $# -gt 0 ]; do\n"
                "  case \"$1\" in\n"
                "    -o) out=\"$2\"; shift 2 ;;\n"
                "    http*://*) url=\"$1\"; shift ;;\n"
                "    *) shift ;;\n"
                "  esac\n"
                "done\n"
                f"printf '%s\\n' \"$url\" >> \"{url_log}\"\n"
                f"if [ \"$url\" != \"https://github.com/xykong/flux-markdown/releases/download/v{ver}/FluxMarkdown.dmg\" ]; then\n"
                "  echo \"404 wrong asset URL: $url\" >&2\n"
                "  exit 22\n"
                "fi\n"
                f"cp \"{serve_file}\" \"$out\"\n",
                encoding="utf-8",
            )
            curl_stub.chmod(0o755)

            script_body = verify_snippet.replace('VERSION="<NEW_VERSION>"', f'VERSION="{ver}"') + '\nprintf "VERIFIED_SHA=%s\\n" "$SHA256"\n'
            env = _clean_env(tmp, overrides={"PATH": f"{stub_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"})

            # 1. Canonical URL + matching bytes MUST succeed and print verified SHA256.
            r_ok = subprocess.run(["/bin/bash", "-c", script_body], cwd=str(repo), env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(r_ok.returncode, 0, f"Expected canonical manual snippet to succeed:\n{r_ok.stdout}\n{r_ok.stderr}")
            self.assertIn(f"VERIFIED_SHA={dmg_sha}", r_ok.stdout)
            recorded = url_log.read_text(encoding="utf-8").strip().splitlines()
            self.assertEqual(recorded, [f"https://github.com/xykong/flux-markdown/releases/download/v{ver}/FluxMarkdown.dmg"])

            # 2. Mismatched public bytes MUST fail non-zero.
            serve_file.write_bytes(b"TAMPERED_PUBLIC_DMG_BYTES\n")
            r_bad = subprocess.run(["/bin/bash", "-c", script_body], cwd=str(repo), env=env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad.returncode, 0, "Mismatched public DMG bytes must fail manual snippet")
            self.assertIn("SHA256 mismatch", r_bad.stderr)

            # 3. Malformed/empty manifest digest MUST fail non-zero before curl.
            serve_file.write_bytes(dmg_bytes)
            manifest.write_text(
                json.dumps({"version": ver, "dmg_path": dmg_rel, "sha256": {dmg_rel: "not-hex"}}),
                encoding="utf-8",
            )
            r_bad_manifest = subprocess.run(["/bin/bash", "-c", script_body], cwd=str(repo), env=env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r_bad_manifest.returncode, 0, "Invalid manifest digest must fail manual snippet")

    # ------------------------------------------------------------------
    # T-F11 (P2): ScopedProcessGroup reports and retains unresolved cleanup
    # ------------------------------------------------------------------
    def test_tf11_scoped_process_group_surfaces_unresolved_cleanup_and_preserves_body_exception(self):
        class StubProc:
            def __init__(self, pid):
                self.pid = pid

            def poll(self):
                return None  # Still pending

            def wait(self, timeout=None):
                raise subprocess.TimeoutExpired(cmd=["stub"], timeout=timeout or 0)

        fake_now = [0.0]

        def fake_monotonic():
            fake_now[0] += 0.25
            return fake_now[0]

        def fake_killpg(pgid, sig):
            if sig == 0:
                return None  # Still alive
            raise PermissionError(f"denied signal {sig} for pgid {pgid}")

        def fake_kill(pid, sig):
            if sig == 0:
                return None
            raise PermissionError(f"denied signal {sig} for pid {pid}")

        # 1. Normal body exit + unresolved leader & tracked pgid -> raises RuntimeError & retains unresolved IDs.
        with mock.patch("ql_test_isolation.time.monotonic", side_effect=fake_monotonic), \
             mock.patch("ql_test_isolation.time.sleep", return_value=None), \
             mock.patch("ql_test_isolation.os.killpg", side_effect=fake_killpg), \
             mock.patch("ql_test_isolation.os.kill", side_effect=fake_kill):
            guard = ScopedProcessGroup(term_grace=0.05, kill_grace=0.05)
            p1 = StubProc(41001)
            guard._procs.append(p1)
            guard.track_pgid(41002)
            with self.assertRaises(RuntimeError) as ctx:
                with guard:
                    pass
            self.assertIn("unresolved", str(ctx.exception).lower())
            self.assertIsNotNone(guard.last_cleanup_report)
            self.assertFalse(guard.last_cleanup_report["ok"])
            self.assertIn(41001, guard.last_cleanup_report["unresolved_pids"])
            self.assertIn(41002, guard.last_cleanup_report["unresolved_pgids"])
            self.assertGreaterEqual(len(guard.last_cleanup_report["signal_errors"]), 2)
            # Unresolved entries must remain tracked rather than silently cleared!
            self.assertEqual([p.pid for p in guard._procs], [41001])
            self.assertIn(41002, guard._extra_pgids)

        # 2. Body raises original error + unresolved cleanup -> MUST preserve original exception!
        fake_now[0] = 0.0
        with mock.patch("ql_test_isolation.time.monotonic", side_effect=fake_monotonic), \
             mock.patch("ql_test_isolation.time.sleep", return_value=None), \
             mock.patch("ql_test_isolation.os.killpg", side_effect=fake_killpg), \
             mock.patch("ql_test_isolation.os.kill", side_effect=fake_kill):
            guard2 = ScopedProcessGroup(term_grace=0.05, kill_grace=0.05)
            guard2._procs.append(StubProc(42001))
            with self.assertRaises(ValueError) as ctx2:
                with guard2:
                    raise ValueError("original test failure")
            self.assertIn("original test failure", str(ctx2.exception))
            self.assertFalse(guard2.last_cleanup_report["ok"])
            self.assertIn(42001, guard2.last_cleanup_report["unresolved_pids"])

    # ------------------------------------------------------------------
    # T-F01 & T-F12: ql_test_isolation strips APPCAST_* and FLUX_RECENT_DOC_LIVE_SYSTEM
    # ------------------------------------------------------------------
    def test_tf01_tf12_isolation_strips_appcast_and_live_recent_doc_env(self):
        with tempfile.TemporaryDirectory(prefix="flux-r62-iso-") as d:
            tmp = Path(d)
            polluted = {
                "PATH": "/usr/bin:/bin",
                "APPCAST_DIGEST_OUT": "/tmp/should-not-leak.sha256",
                "APPCAST_RECEIPT_SNAPSHOT_JSON": "/tmp/should-not-leak.json",
                "FLUX_TEST_APPCAST_BARRIER_OP": "prune",
                "FLUX_RECENT_DOC_LIVE_SYSTEM": "1",
            }
            cleaned = apply_ql_test_isolation(polluted, tmp)
            self.assertNotIn("APPCAST_DIGEST_OUT", cleaned)
            self.assertNotIn("APPCAST_RECEIPT_SNAPSHOT_JSON", cleaned)
            self.assertNotIn("FLUX_TEST_APPCAST_BARRIER_OP", cleaned)
            self.assertNotIn("FLUX_RECENT_DOC_LIVE_SYSTEM", cleaned)

            explicit = apply_ql_test_isolation(polluted, tmp, overrides={"FLUX_RECENT_DOC_LIVE_SYSTEM": "0"})
            self.assertEqual(explicit["FLUX_RECENT_DOC_LIVE_SYSTEM"], "0")

    # ------------------------------------------------------------------
    # Wave D1 / D2 / D3 invariants: zero assert in hardened Python tools & installer static rules
    # ------------------------------------------------------------------
    def test_wave_d1_d2_d3_script_invariants(self):
        # 1. Zero Python `assert` statements in hardened verification/comparison scripts.
        for rel in (
            "scripts/verify-release-correction.py",
            "scripts/release-manifest.py",
            "benchmark/quicklook-load/compare.py",
        ):
            src = (ROOT / rel).read_text(encoding="utf-8")
            tree = ast.parse(src, filename=rel)
            asserts = [node.lineno for node in ast.walk(tree) if isinstance(node, ast.Assert)]
            self.assertEqual(asserts, [], f"{rel} must not contain Python assert statements (found at lines {asserts})")

        # 2. Installer invariants: zero python3 (case-insensitive), zero POSIX::fsync, strict Encode flags.
        installer = (ROOT / "scripts/install-flux-markdown.sh").read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"python3", installer, re.IGNORECASE), "install-flux-markdown.sh must not reference python3")
        self.assertNotIn("POSIX::fsync", installer, "install-flux-markdown.sh must not call POSIX::fsync")
        for m in re.finditer(r"Encode::(?:decode|encode)\([^\n]+", installer):
            call_text = m.group(0)
            self.assertIn("FB_CROAK", call_text, f"Missing FB_CROAK in {call_text}")
            self.assertIn("LEAVE_SRC", call_text, f"Missing LEAVE_SRC in {call_text}")

        # 3. benchmark/fixture-expectations.json includes 09-table.tsv (B-F19).
        expectations = json.loads((ROOT / "benchmark/fixture-expectations.json").read_text(encoding="utf-8"))
        tsv_map = expectations.get("tsvFixtures", {})
        self.assertIn("09-table.tsv", tsv_map, "fixture-expectations.json must include tsvFixtures['09-table.tsv']")

        # 4. B-F22: monitor-memory.py requires phase-stable, identity-bracketed live samples
        # (never accepting phaseTransitionAmbiguous=True samples as valid live evidence).
        mm_src = (ROOT / "scripts/research/issue64-math/monitor-memory.py").read_text(encoding="utf-8")
        self.assertIn("def is_confirmed_live_sample(", mm_src)
        self.assertIn("sample.get('phaseTransitionAmbiguous') is False", mm_src)
        self.assertIn("ambiguousSampleCount", mm_src)

    # ------------------------------------------------------------------
    # B-F04 / B-F07: asset-closure.py rejects symlinked index.html
    # ------------------------------------------------------------------
    def test_bf04_bf07_asset_closure_rejects_symlinked_dist_entry(self):
        dist_dir = ROOT / "web-renderer/dist"
        if not (dist_dir / "index.html").is_file():
            self.skipTest("web-renderer/dist not built")
        with tempfile.TemporaryDirectory(prefix="flux-r62-closure-") as d:
            tmp = Path(d)
            dist_copy = tmp / "dist"
            shutil.copytree(dist_dir, dist_copy)
            outside = tmp / "outside.html"
            outside.write_text((dist_copy / "index.html").read_text(encoding="utf-8"), encoding="utf-8")
            (dist_copy / "index.html").unlink()
            (dist_copy / "index.html").symlink_to(outside)

            r = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts/issue64/asset-closure.py"), "--dist", str(dist_copy)],
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(r.returncode, 0, f"Symlinked index.html must be rejected by asset-closure.py:\n{r.stdout}\n{r.stderr}")

    # ------------------------------------------------------------------
    # T-F25..T-F36: Documentation accuracy invariants
    # ------------------------------------------------------------------
    def test_tf25_to_tf36_documentation_accuracy_invariants(self):
        # T-F25: TEST_LINK_ALERT.md distinguishes passive log stream from active diagnostic session + --no-ui
        link_doc = (ROOT / "Tests/TEST_LINK_ALERT.md").read_text(encoding="utf-8")
        self.assertIn("--no-ui", link_doc)
        self.assertNotIn("请使用只读诊断脚本", link_doc)

        # T-F26: IMAGES.md documents host-specific delivery (local-md:// for Host/CLI raster, imageAssets + imageAliases)
        img_doc = (ROOT / "docs/features/IMAGES.md").read_text(encoding="utf-8")
        self.assertIn("imageAssets", img_doc)
        self.assertIn("imageAliases", img_doc)
        self.assertIn("inlineFileExtensions", img_doc)

        # T-F27: TSV_PREVIEW.md documents 32 MiB admission, 500 KiB TSV preview, originalData = nil, fileWriteNoPermission
        tsv_doc = (ROOT / "docs/design/TSV_PREVIEW.md").read_text(encoding="utf-8")
        self.assertIn("fileWriteNoPermission", tsv_doc)
        self.assertIn("originalData = nil", tsv_doc)
        self.assertIn("Round7HostAppTests", tsv_doc)

        # T-F28: QUICKLOOK_DIAGNOSTIC_SESSION.md reflects shipped v1.45.774 schema 2 + historical v1.44.761 note
        ql_doc = (ROOT / "docs/support/QUICKLOOK_DIAGNOSTIC_SESSION.md").read_text(encoding="utf-8")
        self.assertIn("v1.45.774", ql_doc)
        self.assertIn("v1.44.761", ql_doc)
        self.assertNotIn("They are presently\nin the local diagnostic build", ql_doc)

        # T-F29: BUILD_COMPATIBILITY.md documents Quick Look host-only Typst stripping + --extension-bundle
        bc_doc = (ROOT / "docs/dev/BUILD_COMPATIBILITY.md").read_text(encoding="utf-8")
        self.assertIn("--extension-bundle", bc_doc)
        self.assertIn("typst_ts_*_bg-*.wasm", bc_doc)

        # T-F30: RELEASE_WORKFLOW_DESIGN.md distinguishes identical vs conflict outcomes
        rw_doc = (ROOT / "docs/release/RELEASE_WORKFLOW_DESIGN.md").read_text(encoding="utf-8")
        self.assertIn("identical", rw_doc)
        self.assertIn("conflict", rw_doc)

        # T-F31: scripts/issue64/README.md requires BOTH unlocked desktop AND secondary display
        i64_doc = (ROOT / "scripts/issue64/README.md").read_text(encoding="utf-8")
        self.assertIn("single-display", i64_doc)
        self.assertNotIn("(or explicitly opt into foreground policy on an unlocked desktop session)", i64_doc)

        # T-F32: DEVELOPMENT.md & PERFORMANCE.md document benchmark/js-bench dependency setup
        dev_doc = (ROOT / "docs/dev/DEVELOPMENT.md").read_text(encoding="utf-8")
        perf_doc = (ROOT / "docs/performance/PERFORMANCE.md").read_text(encoding="utf-8")
        self.assertIn("npm --prefix benchmark/js-bench ci", dev_doc)
        self.assertIn("npm --prefix benchmark/js-bench ci", perf_doc)

        # T-F33: .sparkle-keys/README.md distinguishes Keychain release account vs local candidate/backup files
        sk_doc = (ROOT / ".sparkle-keys/README.md").read_text(encoding="utf-8")
        self.assertIn("scripts/generate-sparkle-keys.sh", sk_doc)
        self.assertIn(".activation-intent.json", sk_doc)
        self.assertNotIn("directory does NOT contain private key files", sk_doc)

        # T-F34 & T-F36: TESTING.md zoom messages + benchmark/fixtures/ mention
        test_doc = (ROOT / "docs/testing/TESTING.md").read_text(encoding="utf-8")
        self.assertNotIn("`handleKeyDownEvent`", test_doc)
        self.assertIn("Zoom In triggered", test_doc)
        self.assertIn("benchmark/fixtures/", test_doc)
        self.assertNotIn("All fixtures in this repo live under `Tests/fixtures/`.", test_doc)

        # T-F35: DEBUG_DIAGRAM_TOOLBAR_GEOMETRY.md explicitly documents shared expanded-menu capture
        tb_doc = (ROOT / "docs/debug/DEBUG_DIAGRAM_TOOLBAR_GEOMETRY.md").read_text(encoding="utf-8")
        self.assertIn("evidence/diagram-toolbar/normal.png", tb_doc)
        self.assertIn("evidence/diagram-toolbar/menu-open.png", tb_doc)
        self.assertIn("同一张展开菜单状态截图", tb_doc)


if __name__ == "__main__":
    unittest.main()
