#!/usr/bin/env python3
"""Domain tests for renderer asset closure, QuickLook bundle strip, Issue 64 aggregation,
unified uv Python 3.14 tooling, and CI suite registration guards.
"""

from __future__ import annotations

import ast
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent


def _load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_quicklook_strip_script() -> str:
    proj_txt = (ROOT / "project.yml").read_text(encoding="utf-8")
    marker = "      - name: Strip Host-Only Typst WASM & Fonts from QuickLook Extension\n"
    start = proj_txt.index(marker)
    script_key = "        script: |\n"
    s_start = proj_txt.index(script_key, start) + len(script_key)
    lines = []
    for raw_line in proj_txt[s_start:].splitlines():
        if raw_line.startswith("          "):
            lines.append(raw_line[10:])
        elif raw_line == "":
            lines.append("")
        else:
            break
    return "\n".join(lines) + "\n"


class AssetClosureAndCITests(unittest.TestCase):
    def test_asset_closure_rejects_symlinks_conflicts_and_html_bypasses(self) -> None:
        ac = _load_module(ROOT / "scripts" / "issue64" / "asset-closure.py", "ac_domain_test")
        with tempfile.TemporaryDirectory(prefix="flux-ac-domain-") as td:
            tmp = Path(td)
            bundle = tmp / "dist"
            (bundle / ".vite").mkdir(parents=True)
            (bundle / "assets").mkdir(parents=True)
            (bundle / "assets" / "compat.js").write_text("export const ok = 1;\n", encoding="utf-8")
            (bundle / "assets" / "app.js").write_text('import "./compat.js";\n', encoding="utf-8")
            (bundle / "assets" / "app.css").write_text("body{}\n", encoding="utf-8")
            (bundle / ".vite" / "manifest.json").write_text(
                json.dumps(
                    {
                        "index.html": {
                            "file": "assets/app.js",
                            "css": ["assets/app.css"],
                            "imports": ["_renderer-compat.js"],
                        },
                        "_renderer-compat.js": {"file": "assets/compat.js"},
                    }
                ),
                encoding="utf-8",
            )

            # Reject &nbsp; / <textarea> / <title> rawtext asset bypasses
            for label, html_body in [
                ("nbsp-script", '<script type="module" src="&nbsp;assets/app.js"></script><link rel="stylesheet" href="assets/app.css">'),
                ("textarea-script", '<textarea><script type="module" src="assets/app.js"></script></textarea><link rel="stylesheet" href="assets/app.css">'),
                ("title-css", '<title><link rel="stylesheet" href="assets/app.css"></title><script type="module" src="assets/app.js"></script>'),
            ]:
                with self.subTest(label=label):
                    (bundle / "index.html").write_text(
                        f"<!doctype html><html><head>{html_body}</head><body></body></html>\n",
                        encoding="utf-8",
                    )
                    with self.assertRaises(ValueError):
                        ac.verify_bundle(bundle, ROOT / "web-renderer")

            # Reject symlinked index.html
            real_index = tmp / "outside.html"
            real_index.write_text("<!doctype html><html></html>\n", encoding="utf-8")
            (bundle / "index.html").unlink()
            (bundle / "index.html").symlink_to(real_index)
            r_sym = subprocess.run(
                [sys.executable, "-B", str(ROOT / "scripts" / "issue64" / "asset-closure.py"), "--dist", str(bundle)],
                cwd=ROOT,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r_sym.returncode, 0)

    def test_quicklook_strip_script_is_pure_shell_and_enforces_invariants(self) -> None:
        strip_script = _extract_quicklook_strip_script()
        self.assertNotIn("/usr/bin/python3", strip_script)
        self.assertIn(".vite/manifest.json", strip_script)

        # 1. Symlinked host-only asset rejected
        with tempfile.TemporaryDirectory(prefix="flux-ql-strip-sym-") as td:
            root = Path(td)
            assets = root / "MarkdownPreview.appex" / "Contents" / "Resources" / "WebRenderer" / "assets"
            assets.mkdir(parents=True)
            real = root / "real.js"
            real.write_text("1\n", encoding="utf-8")
            (assets / "typst-native-sneaky.js").symlink_to(real)
            r = subprocess.run(
                ["/bin/bash", "-c", strip_script],
                env={
                    "PATH": "/usr/bin:/bin",
                    "TARGET_BUILD_DIR": str(root),
                    "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MarkdownPreview.appex/Contents/Resources",
                    "WRAPPER_NAME": "MarkdownPreview.appex",
                    "SRCROOT": str(ROOT),
                },
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("Symlinked host-only", r.stderr)

        # 2. Surviving directory named like host-only font rejected
        with tempfile.TemporaryDirectory(prefix="flux-ql-strip-dir-") as td:
            root = Path(td)
            assets = root / "MarkdownPreview.appex" / "Contents" / "Resources" / "WebRenderer" / "assets"
            (assets / "NewCM10-Regular.otf").mkdir(parents=True)
            r = subprocess.run(
                ["/bin/bash", "-c", strip_script],
                env={
                    "PATH": "/usr/bin:/bin",
                    "TARGET_BUILD_DIR": str(root),
                    "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MarkdownPreview.appex/Contents/Resources",
                    "WRAPPER_NAME": "MarkdownPreview.appex",
                    "SRCROOT": str(ROOT),
                },
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("survived QuickLook strip", r.stderr)

        # 3. Valid bundle strips Typst files and passes when index.html + manifest exist
        with tempfile.TemporaryDirectory(prefix="flux-ql-strip-ok-") as td:
            root = Path(td)
            wb = root / "MarkdownPreview.appex" / "Contents" / "Resources" / "WebRenderer"
            (wb / "assets").mkdir(parents=True)
            (wb / ".vite").mkdir(parents=True)
            (wb / "index.html").write_text("<html></html>\n", encoding="utf-8")
            (wb / ".vite" / "manifest.json").write_text("{}\n", encoding="utf-8")
            (wb / "assets" / "typst_ts_web_compiler_bg-abc.wasm").write_bytes(b"wasm")
            (wb / "assets" / "NewCM10-Regular.otf").write_bytes(b"font")
            r = subprocess.run(
                ["/bin/bash", "-c", strip_script],
                env={
                    "PATH": "/usr/bin:/bin",
                    "TARGET_BUILD_DIR": str(root),
                    "UNLOCALIZED_RESOURCES_FOLDER_PATH": "MarkdownPreview.appex/Contents/Resources",
                    "WRAPPER_NAME": "MarkdownPreview.appex",
                    "SRCROOT": str(ROOT),
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(list((wb / "assets").iterdir()), [])

    def test_issue64_math_aggregation_imports_os_and_writes_digest_arg4(self) -> None:
        src = (ROOT / "scripts" / "test-issue64-math.sh").read_text(encoding="utf-8")
        m = re.search(
            r'python3 - "\$ISSUE64_RUN" "\$FROZEN_DIST" "\$FROZEN_VALIDATION_DIR" "\$PENDING_REPORT_DIGEST_FILE" <<\'PY\'\n(.*?)\nPY\n',
            src,
            re.S,
        )
        self.assertIsNotNone(m, "Aggregation heredoc with 4th digest argument missing")
        block = m.group(1)
        tree = ast.parse(block)
        imported = {a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
        self.assertIn("os", imported)
        self.assertIn("digest_out=Path(sys.argv[4])", block)

        with tempfile.TemporaryDirectory(prefix="flux-i64-dir-") as td:
            r = subprocess.run(
                [sys.executable, "-B", "-c", block, td, td, td, td],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("got directory", r.stderr)

    def test_unified_python_314_helper_and_architecture_guardrails(self) -> None:
        r_py = subprocess.run(
            ["/bin/bash", str(ROOT / "scripts" / "lib" / "python.sh"), "-c", "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')"],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r_py.returncode, 0, r_py.stderr)
        self.assertEqual(r_py.stdout.strip(), "3.14")

        r_guard = subprocess.run(
            [sys.executable, "-B", str(ROOT / "scripts" / "check-architecture-guardrails.py")],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r_guard.returncode, 0, r_guard.stdout + r_guard.stderr)

    def test_ci_workflow_suite_guards_and_unified_python_314_policy(self) -> None:
        ci_text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        rel_text = (ROOT / ".github" / "workflows" / "release-build.yml").read_text(encoding="utf-8")
        for text in (ci_text, rel_text):
            self.assertIn("uses: astral-sh/setup-uv@", text)
            self.assertIn("uv python install --managed-python 3.14", text)
            self.assertNotIn("apple-python3", text)
            self.assertNotIn("python@3.13", text)

        discovered_py = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.py"))
        self.assertIn("scripts/tests/asset-closure-and-ci.test.py", discovered_py)

        # Verify PY_SUITE_GUARD accepts complete 4-field Python 3.14 records and rejects omissions/mismatches.
        m_mat = re.search(r"\"\$py_bin\" - \"\$\{executed_suite_records\[@\]\}\" <<'PY_SUITE_GUARD'\n(.*?)\n\s*PY_SUITE_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_mat, "Missing PY_SUITE_GUARD in ci.yml")
        mat_code = textwrap.dedent(m_mat.group(1))
        py_real = os.path.realpath(sys.executable)
        good_recs = [f"python3.14|full|{s}|{py_real}" for s in discovered_py]
        env_ok = {**os.environ, "EXPECTED_PY_REAL": py_real, "EXPECTED_PY_VER": "3.14"}

        r_ok = subprocess.run([sys.executable, "-B", "-c", mat_code, *good_recs], cwd=ROOT, env=env_ok, capture_output=True, text=True)
        self.assertEqual(r_ok.returncode, 0, r_ok.stderr)

        r_miss = subprocess.run([sys.executable, "-B", "-c", mat_code, *good_recs[:-1]], cwd=ROOT, env=env_ok, capture_output=True, text=True)
        self.assertNotEqual(r_miss.returncode, 0)

        r_bad_exe = subprocess.run(
            [sys.executable, "-B", "-c", mat_code, *(good_recs[:-1] + [f"python3.14|full|{discovered_py[-1]}|/usr/bin/python3"])],
            cwd=ROOT,
            env=env_ok,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(r_bad_exe.returncode, 0)

        r_bad_ver = subprocess.run(
            [sys.executable, "-B", "-c", mat_code, *good_recs],
            cwd=ROOT,
            env={**env_ok, "EXPECTED_PY_VER": "3.9"},
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(r_bad_ver.returncode, 0)

        # Verify PY_NODE_GUARD covers all *.test.cjs suites.
        m_node = re.search(r"python3 - \"\$\{executed_node_suites\[@\]\}\" <<'PY_NODE_GUARD'\n(.*?)\n\s*PY_NODE_GUARD\b", ci_text, re.S)
        self.assertIsNotNone(m_node, "Missing PY_NODE_GUARD in ci.yml")
        node_code = textwrap.dedent(m_node.group(1))
        discovered_cjs = sorted(p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts" / "tests").glob("*.test.cjs"))
        r_nok = subprocess.run([sys.executable, "-B", "-c", node_code, *discovered_cjs], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(r_nok.returncode, 0, r_nok.stderr)
        r_nmiss = subprocess.run([sys.executable, "-B", "-c", node_code, *discovered_cjs[:-1]], cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(r_nmiss.returncode, 0)


if __name__ == "__main__":
    unittest.main()
