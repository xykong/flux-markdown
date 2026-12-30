#!/usr/bin/env python3
"""Isolated regression tests for Round 36 Wave R36-4 (Build, Release, Installers, Workflows, Diagnostics & Benchmarks: B01..B26)."""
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
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _make_executable(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return path


def _make_fake_app(app_path: Path, version: str = "1.99.999") -> Path:
    macos = app_path / "Contents" / "MacOS"
    appex_macos = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "MacOS"
    xpc_macos = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents" / "MacOS"
    for d in (macos, appex_macos, xpc_macos):
        d.mkdir(parents=True, exist_ok=True)
    _make_executable(
        macos / "FluxMarkdown",
        "#!/bin/sh\n"
        'if [ "$1" = "--default-md-roles" ]; then printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'; exit 0; fi\n'
        'if [ "$1" = "--default-md-state" ]; then printf \'{}\\n\'; exit 0; fi\n'
        "exit 0\n",
    )
    _make_executable(appex_macos / "MarkdownPreview", "#!/bin/sh\nexit 0\n")
    _make_executable(xpc_macos / "FluxMarkdownSearchLauncher", "#!/bin/sh\nexit 0\n")
    with (app_path / "Contents" / "Info.plist").open("wb") as fh:
        plistlib.dump({
            "CFBundleIdentifier": "com.xykong.Markdown",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "999",
            "CFBundleExecutable": "FluxMarkdown",
        }, fh)
    with (app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "Info.plist").open("wb") as fh:
        plistlib.dump({
            "CFBundleIdentifier": "com.xykong.Markdown.QuickLook",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "999",
            "CFBundleExecutable": "MarkdownPreview",
        }, fh)
    with (app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc" / "Contents" / "Info.plist").open("wb") as fh:
        plistlib.dump({
            "CFBundleIdentifier": "com.xykong.Markdown.SearchLauncher",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "999",
            "CFBundleExecutable": "FluxMarkdownSearchLauncher",
        }, fh)
    # Ad-hoc sign bottom-up so release-mode codesign --verify --deep --strict passes cleanly.
    xpc_bundle = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex" / "Contents" / "XPCServices" / "FluxMarkdownSearchLauncher.xpc"
    appex_bundle = app_path / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    for target_bundle in (xpc_bundle, appex_bundle, app_path):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(target_bundle)], check=True, capture_output=True)
    return app_path


def _install_stub_env(tmp: Path, *, duti_stub_body: str = "") -> tuple[dict, Path, Path]:
    """Create isolated PATH + plist-backed defaults/pluginkit/lsregister/open/qlmanage stubs for install.sh."""
    home = tmp / "home"
    app_dir = tmp / "Applications"
    stub_bin = tmp / "bin"
    home.mkdir(parents=True, exist_ok=True)
    app_dir.mkdir(parents=True, exist_ok=True)
    stub_bin.mkdir(parents=True, exist_ok=True)

    ql_plist = tmp / "ql-prefs.plist"
    with ql_plist.open("wb") as fh:
        plistlib.dump({
            "displayOrder": ["com.xykong.Markdown.QuickLook", "com.other.QuickLook"],
            "userHasOrdered": True,
        }, fh)
    appex_path = Path(os.path.realpath(str(app_dir))) / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"
    election_file = tmp / "pluginkit-election.txt"
    election_file.write_text(f"+\tcom.xykong.Markdown.QuickLook(1.0)\t2026-12-27\t00000000-0000-0000-0000-000000000001\t{appex_path}\n", encoding="utf-8")

    defaults_stub = _make_executable(stub_bin / "defaults", f"""#!{sys.executable}
import plistlib, sys
from pathlib import Path

plist_path = Path({str(ql_plist)!r})
args = sys.argv[1:]
if args[:1] == ["domains"]:
    print("com.apple.preferences.extensions.QuickLook")
    sys.exit(0)
if len(args) >= 3 and args[0] == "export" and args[2] == "-":
    if not plist_path.exists():
        sys.stderr.write("Domain does not exist\\n")
        sys.exit(1)
    sys.stdout.buffer.write(plist_path.read_bytes())
    sys.exit(0)
if len(args) >= 4 and args[0] == "write":
    data = plistlib.loads(plist_path.read_bytes()) if plist_path.exists() else {{}}
    key = args[2]
    if args[3] == "-array":
        data[key] = list(args[4:])
    elif args[3] == "-bool":
        data[key] = (args[4].lower() == "true")
    with plist_path.open("wb") as fh:
        plistlib.dump(data, fh)
    sys.exit(0)
if len(args) >= 3 and args[0] == "delete":
    data = plistlib.loads(plist_path.read_bytes()) if plist_path.exists() else {{}}
    data.pop(args[2], None)
    with plist_path.open("wb") as fh:
        plistlib.dump(data, fh)
    sys.exit(0)
sys.exit(0)
""")

    pluginkit_stub = _make_executable(stub_bin / "pluginkit", f"""#!{sys.executable}
import sys
from pathlib import Path

ef = Path({str(election_file)!r})
appex = {str(appex_path)!r}
args = sys.argv[1:]
if "-e" in args:
    idx = args.index("-e")
    mode = args[idx + 1] if idx + 1 < len(args) else ""
    if mode == "use":
        ef.write_text(f"+\\tcom.xykong.Markdown.QuickLook(1.0)\\t2026-12-27\\t00000000-0000-0000-0000-000000000001\\t{{appex}}\\n", encoding="utf-8")
    elif mode == "ignore":
        ef.write_text(f"-\\tcom.xykong.Markdown.QuickLook(1.0)\\t2026-12-27\\t00000000-0000-0000-0000-000000000001\\t{{appex}}\\n", encoding="utf-8")
    sys.exit(0)
if ef.exists():
    sys.stdout.write(ef.read_text(encoding="utf-8"))
sys.exit(0)
""")

    lsregister_stub = _make_executable(stub_bin / "lsregister", "#!/bin/sh\nexit 0\n")
    _make_executable(stub_bin / "qlmanage", "#!/bin/sh\nexit 0\n")
    _make_executable(stub_bin / "open", f"""#!{sys.executable}
import sys
from pathlib import Path

args = sys.argv[1:]
out_file = None
token = None
for i, a in enumerate(args):
    if a == "-o" and i + 1 < len(args):
        out_file = args[i + 1]
    elif a == "--env" and i + 1 < len(args) and args[i + 1].startswith("FLUX_REGISTER_ONLY_ACK_TOKEN="):
        token = args[i + 1].split("=", 1)[1]
if out_file and token:
    Path(out_file).write_text(f"flux_register_only_ack={{token}}\\n", encoding="utf-8")
sys.exit(0)
""")
    if duti_stub_body:
        _make_executable(stub_bin / "duti", duti_stub_body)
    else:
        # B04: Fail loudly if an isolated preservation test ever tries to invoke real `duti`!
        _make_executable(
            stub_bin / "duti",
            "#!/bin/sh\necho 'REFUSING real duti call in isolated test' >&2\nexit 99\n",
        )
    # B04: Install a fail-on-call `swift` stub so no test can invoke LSSetDefaultRoleHandlerForContentType!
    _make_executable(
        stub_bin / "swift",
        "#!/bin/sh\necho 'REFUSING real swift setter call in isolated test' >&2\nexit 99\n",
    )

    # B04: Construct environment strictly from an allowlist so inherited FLUX_SET_DEFAULT_EDITOR=1
    # or inherited FLUX_QL_* state/ledger/lock overrides can NEVER leak out of the fixture!
    app_support = home / "Library" / "Application Support" / "FluxMarkdown"
    app_support.mkdir(parents=True, exist_ok=True)
    env = {}
    for k in ("LANG", "LC_ALL", "LC_CTYPE", "TERM", "USER", "LOGNAME"):
        if k in os.environ:
            env[k] = os.environ[k]
    env["HOME"] = str(home)
    env["TMPDIR"] = str(tmp)
    env["PATH"] = f"{stub_bin}:/usr/bin:/bin:/usr/sbin:/sbin"
    env["FLUX_INSTALL_APPDIR"] = str(app_dir)
    env["FLUX_DEFAULTS_BIN"] = str(defaults_stub)
    env["FLUX_PLUGINKIT_BIN"] = str(pluginkit_stub)
    env["FLUX_LSREGISTER_BIN"] = str(lsregister_stub)
    env["FLUX_QL_USER_LOCK_FILE"] = str(app_support / "ql-transaction.flock")
    env["FLUX_QL_USER_COMMIT_STATE_FILE"] = str(app_support / "ql-commit-state.json")
    env["FLUX_QL_NATIVE_REPAIR_LOCK_FILE"] = str(app_support / "QuickLookRepairGlobal.lock")
    env["FLUX_QL_NATIVE_GUI_LEDGER_FILE"] = str(app_support / "QuickLookRepairLedger.json")
    return env, ql_plist, app_dir


def _isolated_git_env(tmp: Path) -> dict[str, str]:
    """B03: Build a fully isolated Git environment clearing ALL inherited GIT_* routing/index/config
    variables so temporary repo fixtures can NEVER touch the caller's repository."""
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
    return env


class Round36ScriptsHardeningTests(unittest.TestCase):
    # ------------------------------------------------------------------
    # B01: Interrupted GUI repair must be reconciled BEFORE install.sh
    #      samples baseline and commits, so normal startup never reverts!
    # ------------------------------------------------------------------
    def test_b01_install_sh_reconciles_abandoned_native_gui_ledger_before_baseline(self):
        with tempfile.TemporaryDirectory(prefix="flux-b01-") as d:
            tmp = Path(d)
            env, ql_plist, app_dir = _install_stub_env(tmp)
            src_app = _make_fake_app(tmp / "src" / "FluxMarkdown.app")

            # Simulate interrupted GUI repair leaving active QuickLookRepairLedger.json
            # using Swift's canonical schema-2 keys (`transactionState`, `wrotePluginElection`, etc.).
            ledger_dir = Path(env["HOME"]) / "Library" / "Application Support" / "FluxMarkdown"
            ledger_dir.mkdir(parents=True, exist_ok=True)
            ledger_file = ledger_dir / "QuickLookRepairLedger.json"
            ledger_file.write_text(json.dumps({
                "schemaVersion": 2,
                "transactionState": "active",
                "transactionID": "gui-tx-b01",
                "expectedExtensionPath": str(app_dir / "FluxMarkdown.app" / "Contents" / "PlugIns" / "MarkdownPreview.appex"),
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

            res = subprocess.run(
                ["bash", str(ROOT / "scripts" / "install.sh"), "--preserve-default-editor", "Release", "true", "release", str(src_app)],
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(res.returncode, 0, f"install.sh failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertFalse(ledger_file.exists(), "B01: Abandoned GUI repair ledger must be reconciled & retired so next normal launch cannot revert displayOrder")
            final_prefs = plistlib.loads(ql_plist.read_bytes())
            self.assertEqual(final_prefs.get("displayOrder"), ["com.xykong.Markdown.QuickLook", "com.other.QuickLook"])
            self.assertIs(final_prefs.get("userHasOrdered"), True)
            self.assertTrue((app_dir / "FluxMarkdown.app").is_dir())

    # ------------------------------------------------------------------
    # B02: Intervening commit on master must NOT become parent of Portfile
    #      or Sparkle appcast commits; master tip must remain untouched!
    # ------------------------------------------------------------------
    def test_b02_py_commit_helpers_refuse_intervening_parent_commit(self):
        rel_txt = (ROOT / "scripts" / "release.sh").read_text(encoding="utf-8")
        pub_txt = (ROOT / "scripts" / "publish-release.sh").read_text(encoding="utf-8")
        m_pf = re.search(r"<<'PY_COMMIT_PF'\n(.*?)\nPY_COMMIT_PF", rel_txt, re.S)
        m_ac = re.search(r"<<'PY_COMMIT_APPCAST'\n(.*?)\nPY_COMMIT_APPCAST", pub_txt, re.S)
        self.assertIsNotNone(m_pf, "release.sh must contain PY_COMMIT_PF")
        self.assertIsNotNone(m_ac, "publish-release.sh must contain PY_COMMIT_APPCAST")
        self.assertIn('"$APPROVED_PUSH_COMMIT"', rel_txt)
        self.assertIn('"$PREFLIGHT_HEAD_OID"', pub_txt)
        self.assertNotIn("SPARKLE_PUSH_COMMIT=$(git rev-parse --verify HEAD)", pub_txt)

        with tempfile.TemporaryDirectory(prefix="flux-b02-") as d:
            tmp = Path(d)
            git_env = _isolated_git_env(tmp)
            repo = tmp / "repo"
            repo.mkdir()
            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "core.hooksPath=/dev/null", *args],
                    cwd=str(repo),
                    env=git_env,
                    text=True,
                ).strip()

            git("init", "-b", "master")
            git("config", "user.name", "Tester")
            git("config", "user.email", "tester@example.com")
            (repo / "README.md").write_text("# v1\n", encoding="utf-8")
            (repo / "macports").mkdir()
            (repo / "macports" / "Portfile").write_text("version 1.0.0\n", encoding="utf-8")
            (repo / "appcast.xml").write_text("<rss><channel/></rss>\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "initial")
            approved_oid = git("rev-parse", "HEAD")

            # Land an unrelated intervening README commit on master!
            (repo / "README.md").write_text("# v1 + unrelated edit\n", encoding="utf-8")
            git("add", "README.md")
            git("commit", "-m", "docs: unrelated readme update")
            intervening_oid = git("rev-parse", "HEAD")
            self.assertNotEqual(approved_oid, intervening_oid)

            # 1. PY_COMMIT_PF must reject intervening parent and keep master at intervening_oid!
            new_pf = b"version 1.1.0\n"
            (repo / "macports" / "Portfile").write_bytes(new_pf)
            pf_sha = hashlib.sha256(new_pf).hexdigest()
            pf_res = subprocess.run(
                [sys.executable, "-c", m_pf.group(1), "v1.1.0", pf_sha, approved_oid],
                cwd=str(repo),
                env=git_env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(pf_res.returncode, 0, "B02: PY_COMMIT_PF must fail when HEAD moved past approved_parent")
            self.assertEqual(git("rev-parse", "HEAD"), intervening_oid, "B02: master tip must remain at intervening commit")

            # 2. PY_COMMIT_APPCAST must reject intervening parent and keep master at intervening_oid!
            orig_ac = (repo / "appcast.xml").read_bytes()
            orig_idx_sha = hashlib.sha256(orig_ac).hexdigest()
            orig_idx_oid = git("ls-files", "--stage", "--", "appcast.xml").split()[1]
            new_ac = b"<rss><channel><item/></channel></rss>\n"
            (repo / "appcast.xml").write_bytes(new_ac)
            ac_sha = hashlib.sha256(new_ac).hexdigest()
            ac_res = subprocess.run(
                [
                    sys.executable, "-c", m_ac.group(1),
                    ac_sha, "100644", orig_idx_sha, "100644", orig_idx_oid,
                    "chore(sparkle): update appcast.xml for v1.1.0", str(ROOT / "scripts"), approved_oid,
                ],
                cwd=str(repo),
                env=git_env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(ac_res.returncode, 0, "B02: PY_COMMIT_APPCAST must fail when HEAD moved past approved_parent")
            self.assertEqual(git("rev-parse", "HEAD"), intervening_oid, "B02: master tip must remain at intervening commit")

    # ------------------------------------------------------------------
    # B03 & B04 & B05 & B06: Optimization-safe release verifier under BOTH
    # PYTHONOPTIMIZE=0 and PYTHONOPTIMIZE=1 + runbook/auto-update checks
    # ------------------------------------------------------------------
    def test_b03_b04_b05_b06_release_correction_safeguards_survive_pythonoptimize(self):
        helper = ROOT / "scripts" / "verify-release-correction.py"
        self.assertTrue(helper.is_file())
        helper_src = helper.read_text(encoding="utf-8")
        self.assertNotRegex(helper_src, r"(?m)^\s*assert\b", "B03: helper must contain zero Python assert statements")

        with tempfile.TemporaryDirectory(prefix="flux-b03-") as d:
            tmp = Path(d)
            for opt in ("0", "1"):
                env = os.environ.copy()
                env["PYTHONOPTIMIZE"] = opt
                # 1. prepare-release-patch: changed body must fail & NEVER write payload.json!
                cdir = tmp / f"corr-body-{opt}"
                cdir.mkdir()
                base_rel = {
                    "id": 100, "tag_name": "v1.2.3", "target_commitish": "master",
                    "name": "v1.2.3", "draft": False, "prerelease": False,
                    "published_at": "2026-12-27T00:00:00Z", "body": "old body",
                    "assets": [{"id": 1, "name": "FluxMarkdown.dmg", "size": 10, "digest": "sha256:" + "a" * 64}],
                }
                changed_body = dict(base_rel, body="concurrently edited body")
                (cdir / "release-before.json").write_text(json.dumps(base_rel), encoding="utf-8")
                (cdir / "release-current.json").write_text(json.dumps(changed_body), encoding="utf-8")
                (cdir / "notes-after.md").write_text("new notes", encoding="utf-8")
                r = subprocess.run([sys.executable, str(helper), "prepare-release-patch", "--dir", str(cdir)], env=env, capture_output=True, text=True)
                self.assertNotEqual(r.returncode, 0, f"B03 opt={opt}: changed body must fail")
                self.assertFalse((cdir / "payload.json").exists(), f"B03 opt={opt}: payload.json must not be written on failure")

                # 2. prepare-release-patch: changed asset must fail!
                changed_asset = dict(base_rel, assets=[{"id": 1, "name": "FluxMarkdown.dmg", "size": 999, "digest": "sha256:" + "b" * 64}])
                (cdir / "release-current.json").write_text(json.dumps(changed_asset), encoding="utf-8")
                r2 = subprocess.run([sys.executable, str(helper), "prepare-release-patch", "--dir", str(cdir)], env=env, capture_output=True, text=True)
                self.assertNotEqual(r2.returncode, 0, f"B03 opt={opt}: changed asset must fail")

                # 3. verify-appcast-invariance: changed non-target metadata must fail!
                xml_before = tmp / f"before-{opt}.xml"
                xml_after = tmp / f"after-{opt}.xml"
                xml_before.write_text(
                    '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
                    '<item><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString><description>old</description></item>'
                    '<item><sparkle:shortVersionString>1.2.2</sparkle:shortVersionString><description>keep</description></item>'
                    '</channel></rss>',
                    encoding="utf-8",
                )
                xml_after.write_text(
                    '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>'
                    '<item><sparkle:shortVersionString>1.2.3</sparkle:shortVersionString><description>new</description></item>'
                    '<item><sparkle:shortVersionString>1.2.2</sparkle:shortVersionString><description>MUTATED</description></item>'
                    '</channel></rss>',
                    encoding="utf-8",
                )
                r3 = subprocess.run(
                    [sys.executable, str(helper), "verify-appcast-invariance", "--before", str(xml_before), "--after", str(xml_after), "--version", "1.2.3"],
                    env=env, capture_output=True, text=True,
                )
                self.assertNotEqual(r3.returncode, 0, f"B03 opt={opt}: non-target appcast change must fail")

                # 4. verify-homebrew: uses manifest-bound DMG (not shared copy) AND rejects missing receipt!
                art = tmp / f"art-{opt}"
                tap = tmp / f"tap-{opt}"
                (art / "v1.2.3").mkdir(parents=True)
                (tap / "Casks").mkdir(parents=True)
                (tap / "Drafts").mkdir(parents=True)
                dmg_a = art / "v1.2.3" / "FluxMarkdown-1.2.3.dmg"
                dmg_a.write_bytes(b"DMG-A-BYTES")
                sha_a = hashlib.sha256(b"DMG-A-BYTES").hexdigest()
                # Shared DMG belongs to newer release B!
                (art / "FluxMarkdown.dmg").write_bytes(b"DMG-B-DIFFERENT")
                manifest_path = art / "release-manifest-v1.2.3.json"
                manifest_bytes = json.dumps({
                    "version": "1.2.3",
                    "dmg_path": str(dmg_a),
                    "sha256": {str(dmg_a): sha_a},
                }).encode("utf-8")
                manifest_path.write_bytes(manifest_bytes)
                manifest_sha = hashlib.sha256(manifest_bytes).hexdigest()
                cask_body = f'cask "flux-markdown" do\n  version "1.2.3"\n  sha256 "{sha_a}"\nend\n'
                cask_bytes = cask_body.encode("utf-8")
                cask_sha = hashlib.sha256(cask_bytes).hexdigest()
                (tap / "Casks" / "flux-markdown.rb").write_bytes(cask_bytes)
                (tap / "Drafts" / "flux-markdown-official.rb").write_bytes(cask_bytes)
                (art / "publication-checkpoint-v1.2.3.json").write_text(json.dumps({
                    "version": "1.2.3",
                    "manifest_sha256": manifest_sha,
                    "github": "complete",
                    "sparkle": "complete",
                    "homebrew": "complete",
                }), encoding="utf-8")
                # Missing verified receipt must fail even under PYTHONOPTIMIZE=1!
                r4 = subprocess.run(
                    [sys.executable, str(helper), "verify-homebrew", "--version", "1.2.3", "--tap-dir", str(tap), "--artifacts-dir", str(art)],
                    env=env, capture_output=True, text=True,
                )
                self.assertNotEqual(r4.returncode, 0, f"B03 opt={opt}: missing verified receipt must fail")
                # With valid canonical receipt, must PASS against manifest-bound DMG A even while shared FluxMarkdown.dmg holds B!
                (art / "homebrew-verified-v1.2.3.json").write_text(json.dumps({
                    "version": "1.2.3",
                    "tap_repo": "xykong/homebrew-tap",
                    "canonical_origin_verified": True,
                    "local_test_origin": False,
                    "manifest_sha256": manifest_sha,
                    "dmg_sha256": sha_a,
                    "remote_master_oid": "a" * 40,
                    "rendered_tap_sha256": cask_sha,
                    "rendered_official_sha256": cask_sha,
                }), encoding="utf-8")
                r5 = subprocess.run(
                    [sys.executable, str(helper), "verify-homebrew", "--version", "1.2.3", "--tap-dir", str(tap), "--artifacts-dir", str(art)],
                    env=env, capture_output=True, text=True,
                )
                self.assertEqual(r5.returncode, 0, f"B05 opt={opt}: manifest-bound verify-homebrew failed: {r5.stderr}")

        runbook = (ROOT / "docs" / "release" / "RELEASE_RUNBOOK.md").read_text(encoding="utf-8")
        self.assertNotIn("assert ", runbook, "B03: RELEASE_RUNBOOK.md must not rely on Python assert safeguards")
        self.assertIn("publish_rc=0", runbook)
        self.assertIn("--expected-version", runbook)
        self.assertIn("verify-release-correction.py", runbook)
        auto_update = (ROOT / "docs" / "user" / "AUTO_UPDATE.md").read_text(encoding="utf-8")
        self.assertIn("RELEASE_RUNBOOK.md", auto_update)
        self.assertIn("publish-release.sh", auto_update)

    # ------------------------------------------------------------------
    # B07, B08, B21: Release notes complete handle, repo/route binding,
    #                and software-agent prose exemption
    # ------------------------------------------------------------------
    def test_b07_b08_b21_release_notes_attribution_and_issue_link_strictness(self):
        script = f"""
const mod = require({json.dumps(str(ROOT / 'scripts' / 'render-release-notes.cjs'))});
const assert = require('assert');

function check(sectionBody) {{
  const cl = `# Changelog\\n\\n## [9.9.9] - 2026-12-27\\n\\n### Fixed\\n${{sectionBody}}\\n`;
  const extracted = mod.extractReleaseNotes(cl, '9.9.9');
  mod.verifyReleaseNotesParity(extracted.markdown, cl, '9.9.9');
}}

// B07-1: Missing @handle in explicit credit must fail
assert.throws(
  () => check('- Fixed crash (reported by [Alice](https://github.com/mallory), [#44](https://github.com/xykong/flux-markdown/issues/44)).'),
  /complete matching @username|GitHub profile/i
);

// B07-2: Formatted label [@ali**ce**](https://github.com/ali) mismatches full visible username @alice -> must fail!
assert.throws(
  () => check('- Fixed crash (reported by [@ali**ce**](https://github.com/ali), [#44](https://github.com/xykong/flux-markdown/issues/44)).'),
  /full username|GitHub profile/i
);

// B07-3: Formatted label [@ali**ce**](https://github.com/alice) matches full visible username @alice -> must pass!
check('- Fixed crash (reported by [@ali**ce**](https://github.com/alice), [#44](https://github.com/xykong/flux-markdown/issues/44)).');

// B08-1: Unqualified #44 pointing to a foreign repository must fail!
assert.throws(
  () => check('- Fixed crash (reported by [@alice](https://github.com/alice), [#44](https://github.com/different/unrelated/issues/44)).'),
  /xykong\\/flux-markdown|foreign/i
);

// B08-2: Malformed extra path segment after issue number must fail!
assert.throws(
  () => check('- Fixed crash (reported by [@alice](https://github.com/alice), [#44](https://github.com/xykong/flux-markdown/issues/44/does-not-exist)).'),
  /Malformed|valid GitHub issue/i
);

// B08-3: Valid comment fragment & explicitly qualified foreign repo reference must pass!
check('- Fixed crash (reported by [@alice](https://github.com/alice), [#44](https://github.com/xykong/flux-markdown/issues/44#issuecomment-12345)).');
check('- Tracked upstream fix (reported by [@alice](https://github.com/alice), [different/upstream#44](https://github.com/different/upstream/issues/44)).');

// B21-1: Software-agent prose ("reported by macOS") must NOT be rejected as an unlinked human credit!
check('- Fixed an error reported by macOS when opening local files.');

// B21-2: Unlinked human reporter name MUST still be rejected!
assert.throws(
  () => check('- Fixed crash reported by Alice when opening local files.'),
  /GitHub profile/i
);
console.log('OK_B07_B08_B21');
"""
        r = subprocess.run(["node", "-e", script], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, f"B07/B08/B21 check failed:\nSTDOUT:{r.stdout}\nSTDERR:{r.stderr}")
        self.assertIn("OK_B07_B08_B21", r.stdout)

    # ------------------------------------------------------------------
    # B09: Repreparing pending Feishu notification keeps unverified marker
    # ------------------------------------------------------------------
    def test_b09_feishu_watch_preserves_unverified_timestamp_across_prepare_and_reprepare(self):
        script = f"""
const assert = require('assert');
const mod = require({json.dumps(str(ROOT / 'scripts' / 'feishu-upstream-watch.cjs'))});

const T = '2026-12-20T10:00:00Z';
const T60 = '2026-12-20T10:01:00Z';

const issueUrl = 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412';
const baseIssue = {{
  number: 5412,
  state: 'open',
  state_reason: null,
  labels: [{{ name: 'hosting-request' }}],
  title: 'Parameter Foundry #5412',
  html_url: issueUrl,
  updated_at: T60,
}};
const meta = JSON.stringify([baseIssue.title, baseIssue.state, null, ['hosting-request']]);

// Start with a legacy confirmed pending comment missing from upstream snapshot -> records unverifiedCommentTimestamps['99']=T.
let persisted = JSON.stringify({{
  version: 1,
  generation: 1,
  metadata: meta,
  comments: {{ '99': T }},
  commentDigests: {{}},
  unverifiedCommentTimestamps: {{ '99': T }},
}});
const load = () => JSON.parse(persisted);
let state = load();
const save = () => {{ persisted = JSON.stringify(state); }};

// Step 1: Prepare T+60s edit (does NOT deliver yet!) -> marker for '99' MUST stay preserved across save!
const prepRes = mod.prepareNextDelivery(
  state,
  baseIssue,
  [{{ id: 99, updated_at: T60, body: 'Edited at T+60', html_url: `${{issueUrl}}#issuecomment-99`, user: {{ login: 'reviewer' }} }}],
  save,
  {{ allowBaselineInit: false }}
);
assert.strictEqual(prepRes.status, 'pending-prepared');
const restored = load();
assert.strictEqual(restored.unverifiedCommentTimestamps && restored.unverifiedCommentTimestamps['99'], T, 'B09: prepareNextDelivery must preserve unverifiedCommentTimestamps[99]');

// Step 2: Restore saved state and request reprepare against regressed upstream snapshot showing DIFFERENT content at T -> MUST throw requiring confirmation, NOT silently absorb!
state = restored;
assert.throws(
  () => mod.prepareNextDelivery(
    state,
    {{ ...baseIssue, updated_at: T }},
    [{{ id: 99, updated_at: T, body: 'Different same-second content at T', html_url: `${{issueUrl}}#issuecomment-99`, user: {{ login: 'reviewer' }} }}],
    save,
    {{ allowBaselineInit: false, resolvePending: 'reprepare', expectedPendingGeneration: prepRes.generation, expectedPendingId: prepRes.pendingId }}
  ),
  /acknowledged without a content digest|same-second edit/i
);
console.log('OK_B09');
"""
        r = subprocess.run(["node", "-e", script], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, f"B09 check failed:\nSTDOUT:{r.stdout}\nSTDERR:{r.stderr}")
        self.assertIn("OK_B09", r.stdout)

    # ------------------------------------------------------------------
    # B10: PR labeler excludes questions, uncertain clauses & unchecked tasks
    # ------------------------------------------------------------------
    def test_b10_label_merged_pr_excludes_questions_uncertainty_and_unchecked_tasks(self):
        wf_text = (ROOT / ".github" / "workflows" / "label-merged-pr.yml").read_text(encoding="utf-8")
        m_start = wf_text.index("const prBody =")
        m_end = wf_text.index("if (issueNumbers.length === 0)")
        snippet = wf_text[m_start:m_end]
        node_test = f"""
const assert = require('assert');
function extractIssues(inputBody) {{
  const pr = {{ body: inputBody }};
  {snippet}
  return issueNumbers.sort((a, b) => a - b);
}}
assert.deepStrictEqual(extractIssues('Does this fix #42?'), [], 'Question must not label #42');
assert.deepStrictEqual(extractIssues('Fixes #1.\\nDoes this fix #42?'), [1], 'Positive sentence must remain labeled alongside question');
assert.deepStrictEqual(extractIssues('Could this fix #43 or resolve #44?'), [], 'Uncertain question must not label');
assert.deepStrictEqual(extractIssues('Might fix #45, but definitely fixes #46.'), [46], 'Uncertain clause excluded while post-contrast affirmative kept');
assert.deepStrictEqual(
  extractIssues('Fixes #1\\n- [ ] Fixes #2\\n- [x] Fixes #3\\n- [X] Resolves #4'),
  [1, 3, 4],
  'Unchecked task excluded while checked tasks and positive prose kept'
);
console.log('OK_B10');
"""
        r = subprocess.run(["node", "-e", node_test], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, f"B10 check failed:\nSTDOUT:{r.stdout}\nSTDERR:{r.stderr}")
        self.assertIn("OK_B10", r.stdout)

    # ------------------------------------------------------------------
    # B11: duti -x verification requires exact bundle ID field match
    # ------------------------------------------------------------------
    def test_b11_install_sh_duti_verification_rejects_suffixed_id_and_path_match(self):
        cases = [
            ("suffixed-id", "OtherApp.app\n/Applications/OtherApp.app\ncom.xykong.Markdown.Other\n", False),
            ("path-only-match", "OtherApp.app\n/Users/me/com.xykong.Markdown/OtherApp.app\ncom.other.Editor\n", False),
            ("exact-match", "FluxMarkdown.app\n/Applications/FluxMarkdown.app\ncom.xykong.Markdown\n", True),
        ]
        for label, duti_out, expect_verified in cases:
            with tempfile.TemporaryDirectory(prefix=f"flux-b11-{label}-") as d:
                tmp = Path(d)
                duti_lines = [ln for ln in duti_out.splitlines() if ln.strip()]
                duti_bid = duti_lines[-1] if duti_lines else ""
                duti_d_out = duti_bid + "\n"
                duti_stub = f"""#!{sys.executable}
import sys
if len(sys.argv) >= 2 and sys.argv[1] == "-x":
    sys.stdout.write({duti_out!r})
elif len(sys.argv) >= 2 and sys.argv[1] == "-d":
    sys.stdout.write({duti_d_out!r})
sys.exit(0)
"""
                env, _, _ = _install_stub_env(tmp, duti_stub_body=duti_stub)
                src_app = _make_fake_app(tmp / "src" / "FluxMarkdown.app")
                res = subprocess.run(
                    ["bash", str(ROOT / "scripts" / "install.sh"), "--set-default-editor", "Release", "true", "release", str(src_app)],
                    cwd=str(ROOT),
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(res.returncode, 0, f"{label}: install.sh failed: {res.stderr}")
                if expect_verified:
                    self.assertIn("Set and verified as default handler", res.stdout, f"{label}: expected verified output")
                else:
                    self.assertIn("Default handler for .md files was NOT fully applied", res.stdout, f"{label}: must NOT report verified for {duti_out!r}")

    # ------------------------------------------------------------------
    # B12: prepare-acceptance-app.sh must NEVER mutate Source.app via
    #      parent traversal through a missing component!
    # ------------------------------------------------------------------
    def test_b12_prepare_acceptance_app_rejects_missing_parent_traversal_without_mutating_source(self):
        with tempfile.TemporaryDirectory(prefix="flux-b12-") as d:
            tmp = Path(d)
            src_app = _make_fake_app(tmp / "Source.app")
            before_entries = sorted(p.relative_to(src_app).as_posix() for p in src_app.rglob("*"))
            bad_out = f"{src_app}/Scratch/../../Accepted.app"
            res = subprocess.run(
                ["bash", str(ROOT / "scripts" / "prepare-acceptance-app.sh"), str(src_app), bad_out, "Debug"],
                cwd=str(ROOT),
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertNotEqual(res.returncode, 0, "B12: traversal through missing directory inside Source.app must be rejected")
            self.assertIn("traverses '..' after a missing path component", res.stderr, f"B-11: expected traversal diagnostic, got: {res.stderr!r}")
            self.assertNotIn("Usage:", res.stderr)
            self.assertNotIn("Traceback", res.stderr)
            self.assertNotIn("TypeError", res.stderr)
            after_entries = sorted(p.relative_to(src_app).as_posix() for p in src_app.rglob("*"))
            self.assertEqual(after_entries, before_entries, "B12: Source.app tree must remain completely unmodified")
            self.assertFalse((src_app / "Scratch").exists())
            self.assertFalse((tmp / "Accepted.app").exists())

    # ------------------------------------------------------------------
    # B14: diagnose-quicklook.sh capture read failure reports unavailable
    #      (never 0 registrations), while genuine empty output reports 0!
    # ------------------------------------------------------------------
    def test_b14_diagnose_quicklook_capture_read_failure_reports_unavailable_not_zero(self):
        with tempfile.TemporaryDirectory(prefix="flux-b14-") as d:
            tmp = Path(d)
            fake_app = _make_fake_app(tmp / "FluxMarkdown.app")
            stub_pk = _make_executable(tmp / "pluginkit-empty", "#!/bin/sh\nexit 0\n")

            # 1. Capture file disappears after exit 0 -> MUST emit extension_registrations=unavailable!
            env_fail = os.environ.copy()
            env_fail["FLUX_DIAG_PLUGINKIT_BIN"] = str(stub_pk)
            env_fail["FLUX_DIAG_TEST_UNLINK_CAPTURE_BEFORE_READ"] = "1"
            r_fail = subprocess.run(
                ["bash", str(ROOT / "scripts" / "diagnose-quicklook.sh"), "--app", str(fake_app)],
                cwd=str(ROOT),
                env=env_fail,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertIn("extension_registrations=unavailable", r_fail.stdout, f"B14: unreadable capture must report unavailable:\n{r_fail.stdout}")
            self.assertNotIn("extension_registrations=0", r_fail.stdout)

            # 2. Genuinely empty exit-0 pluginkit output -> still emits extension_registrations=0!
            env_ok = os.environ.copy()
            env_ok["FLUX_DIAG_PLUGINKIT_BIN"] = str(stub_pk)
            r_ok = subprocess.run(
                ["bash", str(ROOT / "scripts" / "diagnose-quicklook.sh"), "--app", str(fake_app)],
                cwd=str(ROOT),
                env=env_ok,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertIn("extension_registrations=0", r_ok.stdout, f"B14: genuine empty pluginkit must still emit 0:\n{r_ok.stdout}")

    # ------------------------------------------------------------------
    # B15 & B20: JS benchmark rejects fulfilled ERROR render & saves atomically
    # ------------------------------------------------------------------
    def test_b15_b20_js_bench_rejects_error_page_and_writes_atomically(self):
        bench_url = (ROOT / "benchmark" / "js-bench" / "bench.mjs").as_uri()
        script = f"""
import assert from 'assert';
import fs from 'fs';
import os from 'os';
import path from 'path';
import {{ validatePhaseTimings, saveBenchmarkReportAtomic }} from {json.dumps(bench_url)};

// B15: Fulfilled error page with finite timings MUST be rejected!
assert.throws(() => validatePhaseTimings({{
  t_js_total_ms: 4.2, t_md_render_ms: 1.5, t_dom_ms: 0.4, t_mermaid_ms: 0, mermaid_count: 0,
  render_status: 'failed', generation_advanced: true, had_error_log: true, error_ui_visible: true,
  completed_signal: false, has_expected_content: false,
}}, '01-tiny.md'), /ERROR|error UI|complete/i);

// B15: Valid completed Markdown & TSV samples pass!
validatePhaseTimings({{
  t_js_total_ms: 4.2, t_md_render_ms: 1.5, t_dom_ms: 0.4, t_mermaid_ms: 0, mermaid_count: 0,
  render_status: 'completed', generation_advanced: true, had_error_log: false, error_ui_visible: false,
  completed_signal: true, has_expected_content: true,
}}, '01-tiny.md');
validatePhaseTimings({{
  t_js_total_ms: 2.1, t_md_render_ms: 0.8, t_dom_ms: 0.3, t_mermaid_ms: 0, mermaid_count: 0,
  render_status: 'completed', generation_advanced: true, had_error_log: false, error_ui_visible: false,
  completed_signal: true, has_expected_content: true,
  tsv_row_count: 11, tsv_min_col_count: 7, tsv_max_col_count: 7,
  tsv_first_header_cell: 'id', tsv_last_row_cells: ['10', 'search-index', 'ap-south', '3.9', '8.2', '13.4', 'ok'],
}}, '09-table.tsv');

// B20: Atomic latest replacement preserves previous latest on write failure + collision-resistant archive names!
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-b20-js-'));
const latestPath = path.join(tmp, 'js-bench-latest.json');
fs.writeFileSync(latestPath, '{{"previous":true}}');
const report = {{ meta: {{ layer: 'js', timestamp: '2026-12-27T12:00:00.000Z' }}, results: [] }};

assert.throws(() => saveBenchmarkReportAtomic(tmp, 'js-bench', report, {{
  writeTempAndRename() {{ throw Object.assign(new Error('ENOSPC'), {{ code: 'ENOSPC' }}); }}
}}), /ENOSPC/);
assert.strictEqual(fs.readFileSync(latestPath, 'utf8'), '{{"previous":true}}', 'B20: previous latest must survive failed write');

const r1 = saveBenchmarkReportAtomic(tmp, 'js-bench', {{ ...report, results: [{{ fixture: 'a.md' }}] }});
const r2 = saveBenchmarkReportAtomic(tmp, 'js-bench', {{ ...report, results: [{{ fixture: 'b.md' }}] }});
assert.notStrictEqual(r1.outPath, r2.outPath, 'B20: same-second archives must have unique names');
assert.strictEqual(JSON.parse(fs.readFileSync(r1.outPath, 'utf8')).results[0].fixture, 'a.md');
assert.strictEqual(JSON.parse(fs.readFileSync(r2.latestPath, 'utf8')).results[0].fixture, 'b.md');
fs.rmSync(tmp, {{ recursive: true, force: true }});
console.log('OK_B15_B20_JS');
"""
        r = subprocess.run(["node", "--input-type=module", "-e", script], cwd=str(ROOT), capture_output=True, text=True, timeout=20)
        self.assertEqual(r.returncode, 0, f"B15/B20 JS failed:\nSTDOUT:{r.stdout}\nSTDERR:{r.stderr}")
        self.assertIn("OK_B15_B20_JS", r.stdout)

    # ------------------------------------------------------------------
    # B17: benchmark/compare.py rejects empty results, duplicates, and
    #      incompatible layers while still supporting valid partial runs
    # ------------------------------------------------------------------
    def test_b17_benchmark_compare_validates_inputs(self):
        comp = ROOT / "benchmark" / "compare.py"
        with tempfile.TemporaryDirectory(prefix="flux-b17-") as d:
            tmp = Path(d)
            empty_a = tmp / "empty_a.json"
            empty_b = tmp / "empty_b.json"
            empty_a.write_text(json.dumps({"meta": {"layer": "js", "timestamp": "2026-12-27T00:00:00Z"}, "results": []}), encoding="utf-8")
            empty_b.write_text(json.dumps({"meta": {"layer": "js", "timestamp": "2026-12-27T00:00:00Z"}, "results": []}), encoding="utf-8")
            r_empty = subprocess.run([sys.executable, str(comp), str(empty_a), str(empty_b)], capture_output=True, text=True)
            self.assertNotEqual(r_empty.returncode, 0, "B17: empty results must exit nonzero")

            good_b = tmp / "good_b.json"
            dup_a = tmp / "dup_a.json"
            good_b.write_text(json.dumps({"meta": {"layer": "js", "timestamp": "2026-12-27T00:00:00Z"}, "results": [{"fixture": "01.md", "warm": {"median": 10.0}}]}), encoding="utf-8")
            dup_a.write_text(json.dumps({"meta": {"layer": "js", "timestamp": "2026-12-27T00:00:00Z"}, "results": [
                {"fixture": "01.md", "warm": {"median": 99.0}},
                {"fixture": "01.md", "warm": {"median": 10.0}},
            ]}), encoding="utf-8")
            r_dup = subprocess.run([sys.executable, str(comp), str(good_b), str(dup_a)], capture_output=True, text=True)
            self.assertNotEqual(r_dup.returncode, 0, "B17: duplicate fixture rows must exit nonzero")

            other_layer = tmp / "swift.json"
            other_layer.write_text(json.dumps({"meta": {"layer": "swift", "timestamp": "2026-12-27T00:00:00Z"}, "results": [{"fixture": "01.md", "warm": {"median": 10.0}}]}), encoding="utf-8")
            r_layer = subprocess.run([sys.executable, str(comp), str(good_b), str(other_layer)], capture_output=True, text=True)
            self.assertNotEqual(r_layer.returncode, 0, "B17: incompatible layers must exit nonzero")

            partial_a = tmp / "partial_a.json"
            partial_a.write_text(json.dumps({"meta": {"layer": "js", "timestamp": "2026-12-27T00:00:00Z"}, "results": [
                {"fixture": "01.md", "warm": {"median": 10.0}},
                {"fixture": "02.md", "warm": {"median": 20.0}},
            ]}), encoding="utf-8")
            r_part = subprocess.run([sys.executable, str(comp), str(good_b), str(partial_a)], capture_output=True, text=True)
            self.assertEqual(r_part.returncode, 0, f"B17: valid partial comparison should succeed: {r_part.stderr}")
            self.assertIn("Incomplete: 1", r_part.stdout)

    # ------------------------------------------------------------------
    # B18: quicklook-load/compare.py signal during process acquisition
    #      still runs cleanup and returns unresolved outcome cleanly!
    # ------------------------------------------------------------------
    def test_b18_quicklook_load_probe_signal_during_startup_returns_cleanup_outcome(self):
        mod_path = ROOT / "benchmark" / "quicklook-load" / "compare.py"
        spec = importlib.util.spec_from_file_location("ql_load_compare", str(mod_path))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        class FakeProc:
            def __init__(self, pid):
                self.pid = pid
                self.returncode = None
            def communicate(self, timeout=None):
                return ("", "")

        # Case 1: Signal arrives DURING Popen before proc is assigned -> must NOT lose proc; must invoke _quiesce_group and return unresolved!
        quiesce_calls = []
        orig_popen = mod.subprocess.Popen
        orig_quiesce = mod._quiesce_group
        try:
            def fake_popen(*args, **kwargs):
                fp = FakeProc(424242)
                # Invoke the registered SIGTERM handler right before Popen returns!
                handler = signal.getsignal(signal.SIGTERM)
                if callable(handler):
                    handler(signal.SIGTERM, None)
                return fp
            def fake_quiesce(proc, natural_grace_s=0.0):
                quiesce_calls.append(proc.pid)
                return "unresolved"
            mod.subprocess.Popen = fake_popen
            mod._quiesce_group = fake_quiesce

            res = mod.run_probe_bounded(["/usr/bin/true"], {}, 5.0)
            self.assertEqual(quiesce_calls, [424242], "B18: Signal during Popen must still quiesce the spawned process")
            self.assertEqual(res["cleanup"], "unresolved")
            self.assertEqual(res["interrupted_sig"], signal.SIGTERM)
            self.assertEqual(res["pgid"], 424242)

            # Case 2: Signal arrives AFTER Popen assignment during monotonic deadline calc -> must still return unresolved (never escape)!
            quiesce_calls.clear()
            orig_mono = mod.time.monotonic
            mono_calls = [0]
            def fake_popen_clean(*args, **kwargs):
                return FakeProc(515151)
            def fake_mono():
                mono_calls[0] += 1
                if mono_calls[0] == 2:
                    handler = signal.getsignal(signal.SIGTERM)
                    if callable(handler):
                        handler(signal.SIGTERM, None)
                return orig_mono()
            mod.subprocess.Popen = fake_popen_clean
            mod.time.monotonic = fake_mono
            try:
                res2 = mod.run_probe_bounded(["/usr/bin/true"], {}, 5.0)
            finally:
                mod.time.monotonic = orig_mono
            self.assertEqual(quiesce_calls, [515151])
            self.assertEqual(res2["cleanup"], "unresolved")
            self.assertEqual(res2["interrupted_sig"], signal.SIGTERM)
        finally:
            mod.subprocess.Popen = orig_popen
            mod._quiesce_group = orig_quiesce

    # ------------------------------------------------------------------
    # B19: benchmark/run-all.sh run_js_bench never falls back to npm install
    # ------------------------------------------------------------------
    def test_b19_benchmark_run_all_refuses_unlocked_npm_install_fallback(self):
        run_all = (ROOT / "benchmark" / "run-all.sh").read_text(encoding="utf-8")
        non_comment = "\n".join(ln for ln in run_all.splitlines() if not ln.lstrip().startswith("#"))
        self.assertNotIn("npm install", non_comment, "B19: run-all.sh must not invoke unlocked npm install")
        with tempfile.TemporaryDirectory(prefix="flux-b19-") as d:
            tmp = Path(d)
            log_file = tmp / "npm.log"
            stub_bin = tmp / "bin"
            _make_executable(stub_bin / "npm", f"""#!/bin/sh
echo "$*" >> {str(log_file)!r}
echo "simulated lockfile mismatch" >&2
exit 1
""")
            m_fn = re.search(r"run_js_bench\(\)\s*\{.*?\n\}", run_all, re.S)
            self.assertIsNotNone(m_fn)
            fn_script = f"""set -euo pipefail
SCRIPT_DIR={json.dumps(str(ROOT / 'benchmark'))}
WARMUP=1
ITERATIONS=1
{m_fn.group(0)}
run_js_bench
"""
            env = os.environ.copy()
            env["PATH"] = f"{stub_bin}:{env.get('PATH', '/usr/bin:/bin')}"
            r = subprocess.run(["bash", "-c", fn_script], env=env, capture_output=True, text=True, timeout=15)
            self.assertNotEqual(r.returncode, 0, "B19: failing npm ci must abort run_js_bench")
            self.assertIn("simulated lockfile mismatch", r.stderr)
            calls = log_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(calls), 1, f"B19: expected only one npm ci call, got {calls!r}")
            self.assertTrue(calls[0].startswith("ci "), f"B19: unexpected npm invocation: {calls[0]!r}")

    # ------------------------------------------------------------------
    # B22: diagnose-update.sh baseline excludes non-crash files and counts
    #      newline-containing .ips filenames as 1 record
    # ------------------------------------------------------------------
    def test_b22_diagnose_update_crash_count_excludes_non_crash_and_handles_newlines(self):
        diag_text = (ROOT / "scripts" / "diagnose-update.sh").read_text(encoding="utf-8")
        self.assertIn("FluxMarkdown*.ips", diag_text)
        self.assertIn("-print0", diag_text)
        # Extract the exact crash-index find + perl counter behavior using a real temp DiagnosticReports dir
        with tempfile.TemporaryDirectory(prefix="flux-b22-") as d:
            diag_dir = Path(d) / "DiagnosticReports"
            diag_dir.mkdir()
            (diag_dir / "FluxMarkdown.log").write_text("not a crash\n", encoding="utf-8")
            (diag_dir / "Updater-2026\nnewline.ips").write_text("{}\n", encoding="utf-8")
            (diag_dir / "FluxMarkdown-2026.crash").write_text("crash\n", encoding="utf-8")
            out = subprocess.check_output(
                [
                    "/usr/bin/find", str(diag_dir), "-maxdepth", "1", "-type", "f", "-mmin", "-10",
                    "(", "-name", "Updater*.ips", "-o", "-name", "Autoupdate*.ips", "-o", "-name", "FluxMarkdown*.ips",
                    "-o", "-name", "Updater*.crash", "-o", "-name", "Autoupdate*.crash", "-o", "-name", "FluxMarkdown*.crash", ")",
                    "-print0",
                ]
            )
            idx_file = Path(d) / "crash-index.txt"
            idx_file.write_bytes(out)
            m = re.search(r"crash_count_out=\$\(/usr/bin/perl -e '\n(.*?)\n      ' --", diag_text, re.S)
            self.assertIsNotNone(m, "B22: expected perl NUL-record counter in diagnose-update.sh")
            cnt = subprocess.check_output(["/usr/bin/perl", "-e", m.group(1), "--", str(idx_file)], text=True).strip()
            self.assertEqual(cnt, "2", "B22: should count exactly 2 crash files (.ips with newline + .crash), excluding FluxMarkdown.log")

    # ------------------------------------------------------------------
    # B23, B24, B25, B26: Docs, Node check, Homebrew personal checkbox
    # ------------------------------------------------------------------
    def test_b23_b24_b25_b26_docs_node_check_and_homebrew_checkbox(self):
        dev_doc = (ROOT / "docs" / "dev" / "DEVELOPMENT.md").read_text(encoding="utf-8")
        self.assertIn("FLUX_TEST_WINDOW_POLICY=secondary-foreground ./scripts/test-renderer-webkit.sh", dev_doc)
        self.assertNotIn("FLUX_TEST_WINDOW_POLICY=ci-foreground ./scripts/test-renderer-webkit.sh", dev_doc)
        self.assertIn("^20.19.0 || >=22.12.0", dev_doc)

        makefile = (ROOT / "Makefile").read_text(encoding="utf-8")
        self.assertIn("check_node", makefile)

        perf_doc = (ROOT / "docs" / "performance" / "PERFORMANCE.md").read_text(encoding="utf-8")
        self.assertIn("First observed DOM insertion", perf_doc)
        self.assertNotIn("First DOM paint", perf_doc)

        sub_sh = (ROOT / "scripts" / "submit-to-homebrew.sh").read_text(encoding="utf-8")
        self.assertIn('GUIDELINES_CHECK_MARK=" "', sub_sh)
        self.assertIn("HOMEBREW_GUIDELINES_READ", sub_sh)
        self.assertIn("- [${GUIDELINES_CHECK_MARK}] I have read the [contribution guidelines]", sub_sh)
        self.assertNotIn("- [x] I have read the [contribution guidelines]", sub_sh)

        hb_doc = (ROOT / "docs" / "release" / "HOMEBREW_SUBMISSION.md").read_text(encoding="utf-8")
        self.assertIn("HOMEBREW_GUIDELINES_READ=1", hb_doc)


if __name__ == "__main__":
    unittest.main()
