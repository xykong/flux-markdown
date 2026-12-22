#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SCRIPT="$ROOT_DIR/scripts/install.sh"

fail() {
    echo "❌ $1" >&2
    exit 1
}

require_text() {
    local needle="$1"
    local description="$2"

    if ! grep -Fq -- "$needle" "$INSTALL_SCRIPT"; then
        fail "$description"
    fi
}

# 1. Static configuration checks (confirming expected paths and disallowing --force --deep repair-signing).
if grep -Eq '/usr/bin/codesign .*--force.*--deep|/usr/bin/codesign .*--deep.*--force' "$INSTALL_SCRIPT"; then
    fail "install.sh must not repair-sign the app with codesign --deep; it strips nested appex entitlements"
fi

require_text 'APP_ENTITLEMENTS="$PROJECT_ROOT/Sources/Markdown/Markdown.entitlements"' \
    "install.sh must define the main app entitlements path"
require_text 'QUICKLOOK_ENTITLEMENTS="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreview.entitlements"' \
    "install.sh must define the QuickLook extension entitlements path"
require_text 'SEARCH_LAUNCHER_ENTITLEMENTS="$PROJECT_ROOT/Sources/SearchLauncher/SearchLauncher.entitlements"' \
    "install.sh must define the SearchLauncher XPC entitlements path"

# 2. Isolated behavioral verification: run scripts/install.sh in a disposable temp sandbox with a
#    fake nested bundle + recording codesign wrapper to assert EXACT nested signing order
#    (SearchLauncher.xpc -> MarkdownPreview.appex -> FluxMarkdown.app -> --verify --strict --deep)
#    and exact entitlements contents without touching /Applications or user preferences (B5-42).
python3 - "$ROOT_DIR" "$INSTALL_SCRIPT" <<'PY'
import os
import pathlib
import plistlib
import shlex
import subprocess
import tempfile

root_dir = pathlib.Path(os.sys.argv[1])
install_script = pathlib.Path(os.sys.argv[2])

with tempfile.TemporaryDirectory(prefix="flux-install-signing-test-") as td:
    base = pathlib.Path(td)
    apps = base / "Applications"
    apps.mkdir()
    src = base / "src/FluxMarkdown.app"
    appex = src / "Contents/PlugIns/MarkdownPreview.appex"
    xpc = appex / "Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"

    for bundle, exe_name, bid, pkg in [
        (xpc, "FluxMarkdownSearchLauncher", "com.xykong.Markdown.SearchLauncher", "XPC!"),
        (appex, "MarkdownPreview", "com.xykong.Markdown.QuickLook", "XPC!"),
        (src, "FluxMarkdown", "com.xykong.Markdown", "APPL"),
    ]:
        (bundle / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": bid,
            "CFBundleExecutable": exe_name,
            "CFBundlePackageType": pkg,
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.2.3",
        }))
        exe = bundle / "Contents/MacOS" / exe_name
        exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        exe.chmod(0o755)

    # Create a modified copy of install.sh whose /usr/bin/codesign calls route to our recorder shim
    # (so we assert the EXACT order, targets, and expanded entitlements of every codesign call).
    shims = base / "shims"
    shims.mkdir()
    log_file = base / "codesign-calls.log"
    ent_dump_dir = base / "entitlements-seen"
    ent_dump_dir.mkdir()

    codesign_shim = shims / "codesign"
    codesign_shim.write_text(f"""#!/usr/bin/env python3
import pathlib, shutil, sys
log = pathlib.Path({str(log_file)!r})
ent_dir = pathlib.Path({str(ent_dump_dir)!r})
args = sys.argv[1:]
idx = len(log.read_text().splitlines()) if log.exists() else 0
ent_copy = ""
if "--entitlements" in args:
    ep = pathlib.Path(args[args.index("--entitlements") + 1])
    if not ep.is_file():
        sys.stderr.write(f"Missing entitlements file: {{ep}}\\n")
        sys.exit(1)
    dst = ent_dir / f"{{idx}}-{{ep.name}}"
    shutil.copyfile(ep, dst)
    ent_copy = str(dst)
with log.open("a", encoding="utf-8") as fh:
    fh.write(f"{{idx}}\\t{{ent_copy}}\\t" + "\\t".join(args) + "\\n")
sys.exit(0)
""", encoding="utf-8")
    codesign_shim.chmod(0o755)

    prefs_file = base / "ql-prefs.plist"
    prefs_file.write_bytes(plistlib.dumps({
        "displayOrder": ["com.other.QuickLook"],
        "userHasOrdered": False,
    }))
    defaults_shim = shims / "defaults"
    defaults_shim.write_text(f"""#!/usr/bin/env python3
import pathlib, plistlib, sys
store = pathlib.Path({str(prefs_file)!r})
cmd = sys.argv[1]
if cmd == "domains":
    print("com.apple.preferences.extensions.QuickLook")
elif cmd == "export":
    data = store.read_bytes()
    if sys.argv[3] == "-":
        sys.stdout.buffer.write(data)
    else:
        pathlib.Path(sys.argv[3]).write_bytes(data)
elif cmd == "write":
    data = plistlib.loads(store.read_bytes())
    key, kind = sys.argv[3], sys.argv[4]
    data[key] = sys.argv[5:] if kind == "-array" else (sys.argv[5].lower() == "true")
    store.write_bytes(plistlib.dumps(data))
""", encoding="utf-8")
    defaults_shim.chmod(0o755)

    noop = shims / "noop"
    noop.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
    noop.chmod(0o755)
    for tool in ("qlmanage", "open", "duti", "swift"):
        t = shims / tool
        t.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
        t.chmod(0o755)

    # Copy install.sh into the temp dir, fixing PROJECT_ROOT and routing /usr/bin/codesign to our shim.
    script_text = install_script.read_text(encoding="utf-8")
    script_text = script_text.replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={shlex.quote(str(root_dir))}')
    script_text = script_text.replace('/usr/bin/codesign', shlex.quote(str(codesign_shim)))
    temp_script = base / "install-under-test.sh"
    temp_script.write_text(script_text, encoding="utf-8")
    temp_script.chmod(0o755)

    env = dict(
        os.environ,
        PATH=f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
        FLUX_INSTALL_APPDIR=str(apps),
        FLUX_DEFAULTS_BIN=str(defaults_shim),
        FLUX_LSREGISTER_BIN=str(noop),
        FLUX_PLUGINKIT_BIN=str(noop),
    )
    res = subprocess.run(
        ["/bin/bash", str(temp_script), "Debug", "true", "development", str(src)],
        cwd=root_dir,
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode != 0:
        raise SystemExit(f"❌ Isolated install.sh development signing run failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")

    rows = [line.split("\t") for line in log_file.read_text(encoding="utf-8").splitlines() if line.strip()]
    if len(rows) != 4:
        raise SystemExit(f"❌ Expected exactly 4 codesign calls (XPC, appex, app, verify), got {len(rows)}:\n{rows}")

    # Assert exact inside-out signing order: XPC -> appex -> host app -> --verify --strict --deep.
    call0, call1, call2, call3 = [r[2:] for r in rows]
    if not (
        "--force" in call0
        and "--deep" not in call0
        and call0[-1].endswith("/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc")
        and call0[call0.index("--entitlements") + 1].endswith("/Sources/SearchLauncher/SearchLauncher.entitlements")
    ):
        raise SystemExit(f"❌ Call 0 must sign FluxMarkdownSearchLauncher.xpc first with SearchLauncher.entitlements: {call0}")

    if not (
        "--force" in call1
        and "--deep" not in call1
        and call1[-1].endswith("/Contents/PlugIns/MarkdownPreview.appex")
    ):
        raise SystemExit(f"❌ Call 1 must sign MarkdownPreview.appex second: {call1}")
    # Parse rendered Quick Look entitlements via plistlib so valid XML-escaped paths like /Users/R&D
    # (`&amp;` in XML) validate cleanly without false failures (B8-31).
    ql_ent_parsed = plistlib.loads(pathlib.Path(rows[1][1]).read_bytes())
    def collect_strings(obj):
        if isinstance(obj, str):
            return [obj]
        if isinstance(obj, list):
            out = []
            for item in obj:
                out.extend(collect_strings(item))
            return out
        if isinstance(obj, dict):
            out = []
            for val in obj.values():
                out.extend(collect_strings(val))
            return out
        return []
    all_ent_strings = collect_strings(ql_ent_parsed)
    if any("$HOME" in s for s in all_ent_strings):
        raise SystemExit("❌ QuickLook entitlements passed to codesign still contained unexpanded $HOME")
    home_prefix = os.environ["HOME"].rstrip("/") + "/"
    if not any(s.startswith(home_prefix) or s == os.environ["HOME"] for s in all_ent_strings):
        raise SystemExit(f"❌ Expanded QuickLook entitlements missing current $HOME path ({os.environ['HOME']!r}): {all_ent_strings}")

    if not (
        "--force" in call2
        and "--deep" not in call2
        and call2[-1].endswith("/FluxMarkdown.app")
        and call2[call2.index("--entitlements") + 1].endswith("/Sources/Markdown/Markdown.entitlements")
    ):
        raise SystemExit(f"❌ Call 2 must sign FluxMarkdown.app third with Markdown.entitlements: {call2}")

    if not (
        "--verify" in call3
        and "--strict" in call3
        and "--deep" in call3
        and call3[-1].endswith("/FluxMarkdown.app")
    ):
        raise SystemExit(f"❌ Call 3 must run strict deep verification on FluxMarkdown.app last: {call3}")
PY

echo "✅ install.sh development signing verified (static config + isolated inside-out XPC -> appex -> app -> verify execution)"
