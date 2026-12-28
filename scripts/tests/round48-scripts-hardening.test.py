#!/usr/bin/env python3
"""Regression tests for eb18370e build/scripts/benchmarks/tests audit findings (F-01..F-05)."""

from __future__ import annotations

import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "tests"))
import ql_test_isolation  # noqa: E402

QL_ISO_DIR = ql_test_isolation.create_suite_ql_isolation_dir("flux-r48-ql-")


def _clean_env(**extra: str) -> dict:
    base = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("GIT_") and not k.startswith("FLUX_")
    }
    base["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:" + base.get("PATH", "")
    env = ql_test_isolation.apply_ql_test_isolation(base, QL_ISO_DIR, overrides=extra or None)
    if extra:
        env.update(extra)
    return env


def _make_fake_app(app_path: Path, version: str = "1.9.0", build: str = "90") -> Path:
    macos = app_path / "Contents" / "MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    info = app_path / "Contents" / "Info.plist"
    info.write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
        '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdown</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    exe = macos / "FluxMarkdown"
    exe.write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "--default-md-state" ]; then echo \'{}\'; exit 0; fi\n'
        'if [ "$1" = "--repair-quicklook" ]; then exit 0; fi\n'
        "exit 0\n",
        encoding="utf-8",
    )
    exe.chmod(0o755)
    appex_contents = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents"
    appex_macos = appex_contents / "MacOS"
    appex_macos.mkdir(parents=True, exist_ok=True)
    (appex_contents / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.QuickLook</string>\n'
        '  <key>CFBundleExecutable</key><string>MarkdownPreview</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    appex_bin = appex_macos / "MarkdownPreview"
    appex_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    appex_bin.chmod(0o755)
    xpc_contents = appex_contents / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents"
    xpc_macos = xpc_contents / "MacOS"
    xpc_macos.mkdir(parents=True, exist_ok=True)
    (xpc_contents / "Info.plist").write_text(
        '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<plist version="1.0"><dict>\n'
        '  <key>CFBundleIdentifier</key><string>com.xykong.Markdown.SearchLauncher</string>\n'
        '  <key>CFBundleExecutable</key><string>FluxMarkdownSearchLauncher</string>\n'
        f'  <key>CFBundleShortVersionString</key><string>{version}</string>\n'
        f'  <key>CFBundleVersion</key><string>{build}</string>\n'
        '</dict></plist>\n',
        encoding="utf-8",
    )
    xpc_bin = xpc_macos / "FluxMarkdownSearchLauncher"
    xpc_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    xpc_bin.chmod(0o755)
    subprocess.run(
        ["codesign", "--force", "--deep", "--sign", "-", str(app_path)],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return app_path


def _make_installer_shims(shim_dir: Path, target_app: Path) -> dict:
    shim_dir.mkdir(parents=True, exist_ok=True)
    noop = shim_dir / "noop"
    noop.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    noop.chmod(0o755)

    appex_path = target_app / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    pluginkit = shim_dir / "pluginkit"
    pluginkit.write_text(
        "#!/bin/sh\n"
        f'echo "+    com.xykong.Markdown.QuickLook(1.9.0)    11111111-2222-3333-4444-555555555555    2026-12-28 00:00:00 +0000    {appex_path}"\n'
        "exit 0\n",
        encoding="utf-8",
    )
    pluginkit.chmod(0o755)

    defaults = shim_dir / "defaults"
    defaults.write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "export" ]; then\n'
        '  echo "Domain com.apple.preferences.extensions.QuickLook does not exist" >&2\n'
        "  exit 1\n"
        "fi\n"
        "exit 0\n",
        encoding="utf-8",
    )
    defaults.chmod(0o755)

    open_shim = shim_dir / "open"
    open_shim.write_text(
        "#!/bin/bash\n"
        'ack_file=""\n'
        'ack_tok=""\n'
        "while [ $# -gt 0 ]; do\n"
        '  case "$1" in\n'
        '    -o) ack_file="$2"; shift 2 ;;\n'
        '    --env) ack_tok="${2#FLUX_REGISTER_ONLY_ACK_TOKEN=}"; shift 2 ;;\n'
        "    *) shift ;;\n"
        "  esac\n"
        "done\n"
        'if [ -n "$ack_file" ]; then printf "flux_register_only_ack=%s\\n" "$ack_tok" > "$ack_file"; fi\n'
        "exit 0\n",
        encoding="utf-8",
    )
    open_shim.chmod(0o755)

    return {
        "FLUX_LSREGISTER_BIN": str(noop),
        "FLUX_QLMANAGE_BIN": str(noop),
        "FLUX_PLUGINKIT_BIN": str(pluginkit),
        "FLUX_DEFAULTS_BIN": str(defaults),
        "FLUX_OPEN_BIN": str(open_shim),
        "FLUX_KILLALL_BIN": str(noop),
        "FLUX_XATTR_BIN": str(noop),
        "PATH": f"{shim_dir}:/usr/bin:/bin:/usr/sbin:/sbin:" + os.environ.get("PATH", ""),
    }


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


class Round48ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # F-01 (P1): Terminal installer recovery writes durable retained-stage
    # audit record on rc=2 and fails closed if persisting that record fails
    # ------------------------------------------------------------------
    def test_f01_terminal_installer_recovery_records_retained_stage_audit_and_fails_closed(self):
        for installer in ("vendor", "dev"):
            for phase in ("rollback", "committed"):
                with self.subTest(installer=installer, phase=phase):
                    with tempfile.TemporaryDirectory(prefix=f"flux-r48-f01-{installer}-{phase}-") as td:
                        tmp = Path(os.path.realpath(td))
                        apps = tmp / "Apps"
                        apps.mkdir()
                        src_app = _make_fake_app(tmp / "src" / "FluxMarkdown.app", version="2.3.0", build="23")
                        target_app = _make_fake_app(apps / "FluxMarkdown.app", version="2.2.0", build="22")
                        shims = _make_installer_shims(tmp / "shims", target_app)

                        is_vendor = installer == "vendor"
                        stage_name = ".flux-install.r48test" if is_vendor else ".flux-dev-install.r48test"
                        stage_dir = apps / stage_name
                        stage_dir.mkdir(mode=0o700)
                        foreign_note = stage_dir / "foreign-note.txt"
                        foreign_note.write_text("KEEP-USER-NOTE\n", encoding="utf-8")

                        st_stage = os.lstat(stage_dir)
                        st_target = os.lstat(target_app)
                        stage_id = f"{st_stage.st_dev}:{st_stage.st_ino}"
                        target_id = f"{st_target.st_dev}:{st_target.st_ino}"
                        txn_file = apps / ".flux-install.txn.json"

                        txn_payload = {
                            "schema_version": 2,
                            "writer": "vendor" if is_vendor else "dev",
                            "tx_id": f"r48-tx-{installer}-{phase}",
                            "phase": phase,
                            "target": str(target_app),
                            "initial_target_state": "present",
                            "stage_dir": str(stage_dir),
                            "stage_dir_id": stage_id,
                            "staged": str(stage_dir / "FluxMarkdown.app"),
                            "staged_id": target_id,
                            "backup": str(stage_dir / "previous.app"),
                            "backup_id": target_id,
                            "user_uid": str(os.getuid()),
                            "owner_uid": str(os.getuid()),
                            "bundle_pending": False,
                            "reregister_pending": False,
                            "ql_prefs_pending": False,
                            "ql_election_pending": False,
                            "editor_restore_pending": False,
                            "superseded_live_roles_pending": False,
                        }
                        txn_file.write_text(json.dumps(txn_payload) + "\n", encoding="utf-8")

                        if is_vendor:
                            cmd = [
                                "/bin/bash",
                                str(ROOT / "scripts" / "install-flux-markdown.sh"),
                                "--source",
                                str(src_app),
                                "--appdir",
                                str(apps),
                            ]
                        else:
                            cmd = [
                                "/bin/bash",
                                str(ROOT / "scripts" / "install.sh"),
                                "Release",
                                "true",
                                "release",
                                str(src_app),
                            ]

                        # 1) Fail-closed when persisting the retained-stage audit record fails:
                        #    MUST exit nonzero and RETAIN `.flux-install.txn.json` AND `foreign-note.txt`!
                        r_fail = subprocess.run(
                            cmd,
                            env=_clean_env(
                                **shims,
                                FLUX_INSTALL_APPDIR=str(apps),
                                FLUX_TEST_FAIL_RETAINED_STAGE_RECORD="1",
                            ),
                            capture_output=True,
                            text=True,
                            timeout=30,
                        )
                        self.assertNotEqual(
                            r_fail.returncode,
                            0,
                            f"Expected fail-closed exit when retained-stage audit write fails:\n{r_fail.stderr}",
                        )
                        self.assertTrue(txn_file.exists(), "Journal must be retained when audit record write fails")
                        self.assertTrue(foreign_note.exists(), "Foreign note inside stage dir must remain untouched")

                        # 2) Normal rerun succeeds, preserves `foreign-note.txt`, retires `.flux-install.txn.json`,
                        #    and writes a durable 0600 `.flux-retained-stage-*.json` audit record explaining why!
                        r_ok = subprocess.run(
                            cmd,
                            env=_clean_env(**shims, FLUX_INSTALL_APPDIR=str(apps)),
                            capture_output=True,
                            text=True,
                            timeout=30,
                        )
                        self.assertEqual(
                            r_ok.returncode,
                            0,
                            f"Expected clean install after recording retained-stage audit:\n{r_ok.stdout}\n{r_ok.stderr}",
                        )
                        self.assertEqual(foreign_note.read_text(encoding="utf-8"), "KEEP-USER-NOTE\n")
                        self.assertFalse(txn_file.exists(), "Completed journal should retire after audit record commits")

                        audit_files = list(apps.glob(".flux-retained-stage-*.json"))
                        self.assertEqual(
                            len(audit_files),
                            1,
                            f"Expected 1 durable retained-stage audit record, found {audit_files}",
                        )
                        audit_path = audit_files[0]
                        self.assertEqual(stat.S_IMODE(os.lstat(audit_path).st_mode), 0o600)
                        audit_obj = json.loads(audit_path.read_text(encoding="utf-8"))
                        self.assertEqual(audit_obj["retained_stage_dir"], str(stage_dir))
                        self.assertEqual(audit_obj["reason"], "ambiguous_or_unverified_stage_entries")
                        self.assertEqual(audit_obj["cleanup_exit_code"], 2)
                        self.assertEqual(audit_obj["retired_phase"], phase)
                        self.assertEqual(audit_obj["target_app"], str(target_app))
                        # Audit filename must NOT match `.flux-install.*` glob (preserves round13:677).
                        self.assertFalse(audit_path.name.startswith(".flux-install."))

    # ------------------------------------------------------------------
    # F-02 (P1): test-recent-document-history.sh reaps separate-session
    # probe process group on SIGTERM (zero leaked child processes)
    # ------------------------------------------------------------------
    def test_f02_recent_document_supervisor_reaps_probe_group_on_signal(self):
        with tempfile.TemporaryDirectory(prefix="flux-r48-f02-") as td:
            tmp = Path(os.path.realpath(td))
            pids_file = tmp / "probe-pids.txt"
            probe_shim = tmp / "slow-probe.sh"
            probe_shim.write_text(
                "#!/bin/sh\n"
                "trap '' TERM\n"
                "sleep 30 &\n"
                "child=$!\n"
                f'printf "%s %s\\n" "$$" "$child" > "{pids_file}"\n'
                "wait\n",
                encoding="utf-8",
            )
            probe_shim.chmod(0o755)

            env = _clean_env(
                FLUX_RECENT_DOC_PROBE_BIN=str(probe_shim),
                FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS="20",
            )
            proc = subprocess.Popen(
                ["/bin/bash", str(ROOT / "scripts" / "test-recent-document-history.sh")],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            probe_pid = None
            child_pid = None
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl:
                    if pids_file.exists():
                        parts = pids_file.read_text(encoding="utf-8").strip().split()
                        if len(parts) == 2:
                            probe_pid, child_pid = int(parts[0]), int(parts[1])
                            break
                    if proc.poll() is not None:
                        break
                    time.sleep(0.05)

                self.assertIsNotNone(probe_pid, "Slow probe shim did not start in time")
                self.assertIsNotNone(child_pid, "Slow probe child did not start in time")
                self.assertTrue(_pid_alive(probe_pid))
                self.assertTrue(_pid_alive(child_pid))

                # Send SIGTERM to the test-recent-document-history.sh process group (simulating CI cancel).
                os.killpg(proc.pid, signal.SIGTERM)
                out, err = proc.communicate(timeout=10.0)
                self.assertNotEqual(proc.returncode, 0, f"Interrupted script must exit nonzero:\n{out}\n{err}")

                # Wait briefly for SIGKILL reap to settle, then confirm ZERO leaked probe/child processes!
                settle_dl = time.monotonic() + 4.0
                while time.monotonic() < settle_dl and (_pid_alive(probe_pid) or _pid_alive(child_pid)):
                    time.sleep(0.05)
                self.assertFalse(_pid_alive(probe_pid), f"Orphaned probe PID {probe_pid} still alive after SIGTERM")
                self.assertFalse(_pid_alive(child_pid), f"Orphaned child PID {child_pid} still alive after SIGTERM")
            finally:
                for p in (probe_pid, child_pid):
                    if p:
                        try:
                            os.kill(p, signal.SIGKILL)
                        except OSError:
                            pass
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    pass
                try:
                    proc.wait(timeout=2.0)
                except Exception:
                    pass

    # ------------------------------------------------------------------
    # F-03 (P1): test-feedback-follow-up.sh reaps unzip group on SIGINT
    # and preserves WORK when quiescence is not confirmed (rc=125)
    # ------------------------------------------------------------------
    def test_f03_feedback_follow_up_reaps_unzip_group_on_signal_and_preserves_work_on_unresolved(self):
        with tempfile.TemporaryDirectory(prefix="flux-r48-f03-") as td:
            tmp = Path(os.path.realpath(td))

            # Compile the Swift probe once so signal timing is deterministic.
            probe_bin = tmp / "followup-probe"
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
                timeout=60,
            )
            self.assertEqual(comp.returncode, 0, f"Failed to compile FeedbackFollowUp probe:\n{comp.stderr}")

            # 1) Interrupt running probe with SIGINT while unzip shim traps SIGTERM -> group MUST be reaped!
            pids_file = tmp / "unzip-pids.txt"
            unzip_shim = tmp / "slow-unzip.sh"
            unzip_shim.write_text(
                "#!/bin/sh\n"
                "trap '' TERM\n"
                "sleep 30 &\n"
                "child=$!\n"
                f'printf "%s %s\\n" "$$" "$child" > "{pids_file}"\n'
                "wait\n",
                encoding="utf-8",
            )
            unzip_shim.chmod(0o755)

            fixture_root = tmp / "fixture-root"
            env = _clean_env(
                FLUX_TEST_FEEDBACK_FOLLOWUP_PROBE_BIN=str(probe_bin),
                FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_BIN=str(unzip_shim),
                FLUX_TEST_FEEDBACK_FOLLOWUP_UNZIP_TIMEOUT="20",
                FLUX_TEST_FEEDBACK_FOLLOWUP_ROOT=str(fixture_root),
            )
            proc = subprocess.Popen(
                ["/bin/bash", str(ROOT / "scripts" / "test-feedback-follow-up.sh")],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            unzip_pid = None
            child_pid = None
            try:
                dl = time.monotonic() + 10.0
                while time.monotonic() < dl:
                    if pids_file.exists():
                        parts = pids_file.read_text(encoding="utf-8").strip().split()
                        if len(parts) == 2:
                            unzip_pid, child_pid = int(parts[0]), int(parts[1])
                            break
                    if proc.poll() is not None:
                        break
                    time.sleep(0.05)

                self.assertIsNotNone(unzip_pid, "Unzip shim did not start in time")
                self.assertIsNotNone(child_pid, "Unzip child did not start in time")
                self.assertTrue(_pid_alive(unzip_pid))
                self.assertTrue(_pid_alive(child_pid))

                # Deliver SIGINT to the probe process group (simulating Ctrl-C during unzip -t).
                os.killpg(proc.pid, signal.SIGINT)
                out, err = proc.communicate(timeout=10.0)
                self.assertNotEqual(proc.returncode, 0, f"Interrupted follow-up test must exit nonzero:\n{out}\n{err}")

                settle_dl = time.monotonic() + 4.0
                while time.monotonic() < settle_dl and (_pid_alive(unzip_pid) or _pid_alive(child_pid)):
                    time.sleep(0.05)
                self.assertFalse(_pid_alive(unzip_pid), f"Orphaned unzip PID {unzip_pid} still alive after SIGINT")
                self.assertFalse(_pid_alive(child_pid), f"Orphaned unzip child PID {child_pid} still alive after SIGINT")
            finally:
                for p in (unzip_pid, child_pid):
                    if p:
                        try:
                            os.kill(p, signal.SIGKILL)
                        except OSError:
                            pass
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    pass
                try:
                    proc.wait(timeout=2.0)
                except Exception:
                    pass

            # 2) When probe exits 125 without writing quiesced marker, shell MUST preserve WORK!
            unresolved_shim = tmp / "unresolved-probe.sh"
            unresolved_shim.write_text("#!/bin/sh\nexit 125\n", encoding="utf-8")
            unresolved_shim.chmod(0o755)
            r_unres = subprocess.run(
                ["/bin/bash", str(ROOT / "scripts" / "test-feedback-follow-up.sh")],
                env=_clean_env(FLUX_TEST_FEEDBACK_FOLLOWUP_PROBE_BIN=str(unresolved_shim)),
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(r_unres.returncode, 125)
            m = re.search(r"preserving (\S+)\.\s*$", r_unres.stderr, re.MULTILINE)
            self.assertIsNotNone(m, f"Expected preserved WORK warning in stderr, got:\n{r_unres.stderr}")
            preserved_work = Path(m.group(1))
            try:
                self.assertTrue(preserved_work.is_dir(), f"Expected preserved WORK dir {preserved_work} to still exist")
            finally:
                shutil.rmtree(preserved_work, ignore_errors=True)

    # ------------------------------------------------------------------
    # F-04 (P2): benchmark/js-bench/bench.mjs blocks sibling traversal,
    # escaping symlinks, and malformed URI escapes without crashing
    # ------------------------------------------------------------------
    def test_f04_js_bench_static_server_blocks_traversal_symlinks_and_bad_uri(self):
        with tempfile.TemporaryDirectory(prefix="flux-r48-f04-") as td:
            tmp = Path(os.path.realpath(td))
            dist = tmp / "dist"
            dist.mkdir()
            (dist / "index.html").write_text("<h1>OK</h1>", encoding="utf-8")
            sibling = tmp / "dist-secrets"
            sibling.mkdir()
            secret = sibling / "private.json"
            secret.write_text('{"secret":"TOP-SECRET"}', encoding="utf-8")
            os.symlink(secret, dist / "escape.json")

            bench_uri = (ROOT / "benchmark" / "js-bench" / "bench.mjs").resolve().as_uri()
            node_script = (
                "import net from 'net';\n"
                f"import {{ startDistServer }} from {json.dumps(bench_uri)};\n"
                f"const {{ server, url }} = await startDistServer({json.dumps(str(dist))});\n"
                "const port = new URL(url).port;\n"
                "function rawGet(pathStr) {\n"
                "  return new Promise((resolve, reject) => {\n"
                "    const sock = net.connect(Number(port), '127.0.0.1', () => {\n"
                "      sock.write(`GET ${pathStr} HTTP/1.0\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n`);\n"
                "    });\n"
                "    let data = '';\n"
                "    sock.on('data', chunk => { data += chunk.toString('utf8'); });\n"
                "    sock.on('end', () => {\n"
                "      const [head, ...rest] = data.split('\\r\\n\\r\\n');\n"
                "      const status = Number((head.split(' ')[1]) || 0);\n"
                "      resolve({ status, body: rest.join('\\r\\n\\r\\n') });\n"
                "    });\n"
                "    sock.on('error', reject);\n"
                "  });\n"
                "}\n"
                "try {\n"
                "  const results = {\n"
                "    ok1: await rawGet('/index.html'),\n"
                "    badUri: await rawGet('/%E0%A4%A'),\n"
                "    nulByte: await rawGet('/%00index.html'),\n"
                "    siblingRaw: await rawGet('/../dist-secrets/private.json'),\n"
                "    siblingEnc: await rawGet('/%2e%2e/dist-secrets/private.json'),\n"
                "    symlinkEscape: await rawGet('/escape.json'),\n"
                "    okAfterBad: await rawGet('/index.html'),\n"
                "  };\n"
                "  console.log(JSON.stringify(results));\n"
                "} finally {\n"
                "  server.close();\n"
                "}\n"
            )
            r = subprocess.run(
                ["node", "--input-type=module", "-e", node_script],
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(r.returncode, 0, f"Node static server check failed:\n{r.stdout}\n{r.stderr}")
            res = json.loads(r.stdout.strip())
            self.assertEqual(res["ok1"]["status"], 200)
            self.assertEqual(res["ok1"]["body"], "<h1>OK</h1>")
            self.assertEqual(res["badUri"]["status"], 400)
            self.assertEqual(res["nulByte"]["status"], 400)
            self.assertEqual(res["siblingRaw"]["status"], 404)
            self.assertNotIn("TOP-SECRET", res["siblingRaw"]["body"])
            self.assertEqual(res["siblingEnc"]["status"], 404)
            self.assertNotIn("TOP-SECRET", res["siblingEnc"]["body"])
            self.assertEqual(res["symlinkEscape"]["status"], 404)
            self.assertNotIn("TOP-SECRET", res["symlinkEscape"]["body"])
            # Server must survive malformed URL requests without crashing!
            self.assertEqual(res["okAfterBad"]["status"], 200)
            self.assertEqual(res["okAfterBad"]["body"], "<h1>OK</h1>")

    # ------------------------------------------------------------------
    # F-05 (P3): benchmark/compare.py strictly validates ISO-8601
    # meta.timestamp and rejects missing/malformed/naive values
    # ------------------------------------------------------------------
    def test_f05_benchmark_compare_strict_iso8601_timestamp_validation(self):
        comp = ROOT / "benchmark" / "compare.py"
        with tempfile.TemporaryDirectory(prefix="flux-r48-f05-") as td:
            tmp = Path(td)
            valid_before = tmp / "valid_before.json"
            valid_before.write_text(
                json.dumps(
                    {
                        "meta": {"layer": "js", "timestamp": "2026-02-21T17:13:59.870Z"},
                        "results": [{"fixture": "01.md", "warm": {"median": 10.0}}],
                    }
                ),
                encoding="utf-8",
            )

            # All valid emitted formats (Z, fractional 3/6 digits, explicit offset) must pass.
            for good_ts, expected_date in (
                ("2026-02-21T17:00:31.995777Z", "2026-02-21"),
                ("2026-12-09T13:55:22Z", "2026-12-09"),
                ("2026-12-28T01:30:00+08:00", "2026-12-27"),
            ):
                good_after = tmp / "valid_after.json"
                good_after.write_text(
                    json.dumps(
                        {
                            "meta": {"layer": "js", "timestamp": good_ts},
                            "results": [{"fixture": "01.md", "warm": {"median": 9.5}}],
                        }
                    ),
                    encoding="utf-8",
                )
                r_ok = subprocess.run(
                    [sys.executable, "-B", str(comp), str(valid_before), str(good_after)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(r_ok.returncode, 0, f"Valid timestamp {good_ts!r} rejected:\n{r_ok.stderr}")
                self.assertIn(f"({expected_date})", r_ok.stdout)

            # Missing, non-string, malformed, naive, or invalid calendar timestamps must exit 2!
            bad_metas = [
                {"layer": "js"},
                {"layer": "js", "timestamp": None},
                {"layer": "js", "timestamp": 1735344000},
                {"layer": "js", "timestamp": ""},
                {"layer": "js", "timestamp": "unknown"},
                {"layer": "js", "timestamp": "2026-12-28"},
                {"layer": "js", "timestamp": "2026-12-28T10:00:00"},
                {"layer": "js", "timestamp": "2026-02-30T00:00:00Z"},
                {"layer": "js", "timestamp": " 2026-12-28T00:00:00Z "},
            ]
            for idx, bad_meta in enumerate(bad_metas):
                bad_file = tmp / f"bad_{idx}.json"
                bad_file.write_text(
                    json.dumps(
                        {
                            "meta": bad_meta,
                            "results": [{"fixture": "01.md", "warm": {"median": 10.0}}],
                        }
                    ),
                    encoding="utf-8",
                )
                r_bad = subprocess.run(
                    [sys.executable, "-B", str(comp), str(valid_before), str(bad_file)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(
                    r_bad.returncode,
                    2,
                    f"Malformed meta {bad_meta!r} should exit 2, got rc={r_bad.returncode} stdout={r_bad.stdout}",
                )
                self.assertIn("meta.timestamp", r_bad.stderr)
                self.assertNotIn("(unknown)", r_bad.stdout)


if __name__ == "__main__":
    unittest.main()
