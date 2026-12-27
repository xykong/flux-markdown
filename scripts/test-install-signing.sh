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
        if exe_name == "FluxMarkdown":
            exe.write_text(
                '#!/bin/bash\n'
                'if [ "$1" = "--default-md-roles" ]; then\n'
                '  printf \'{"format":"role-handlers","schemaVersion":1,"roles":{}}\\n\'\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "--default-md-state" ]; then\n'
                '  printf \'{}\\n\'\n'
                '  exit 0\n'
                'fi\n'
                'if [ "$1" = "--register-only" ] && [ "$#" -eq 1 ] && [ -n "${FLUX_REGISTER_ONLY_ACK_TOKEN:-}" ]; then\n'
                '  printf "flux_register_only_ack=%s\\n" "$FLUX_REGISTER_ONLY_ACK_TOKEN"\n'
                '  exit 0\n'
                'fi\n'
                'exit 2\n',
                encoding="utf-8",
            )
        else:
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
    pk_state = base / "pluginkit-state"
    pk_state.write_text("enabled", encoding="utf-8")
    pluginkit_shim = shims / "pluginkit"
    expected_appex = apps / "FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"
    pluginkit_shim.write_text(f"""#!/usr/bin/env python3
import pathlib, sys
state_file = pathlib.Path({str(pk_state)!r})
appex_path = {str(expected_appex)!r}
args = sys.argv[1:]
if "-e" in args:
    mode = args[args.index("-e") + 1]
    state_file.write_text("enabled" if mode == "use" else "disabled", encoding="utf-8")
    sys.exit(0)
if "-m" in args:
    st = state_file.read_text(encoding="utf-8").strip()
    prefix = "+" if st == "enabled" else "-"
    print(f"{{prefix}}    com.xykong.Markdown.QuickLook(1.2.3) Path = {{appex_path}}")
    sys.exit(0)
sys.exit(0)
""", encoding="utf-8")
    pluginkit_shim.chmod(0o755)
    for tool in ("qlmanage", "duti", "swift"):
        t = shims / tool
        t.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
        t.chmod(0o755)
    open_shim = shims / "open"
    expected_installed_app = (apps / "FluxMarkdown.app").resolve()
    open_shim.write_text(
        '#!/bin/bash\n'
        'set -euo pipefail\n'
        'saw_W=0; saw_n=0; saw_g=0; ack_file=""; env_kv=""; target_app=""; saw_args=0\n'
        'forwarded=()\n'
        'while [ "$#" -gt 0 ]; do\n'
        '  if [ "$saw_args" -eq 1 ]; then forwarded+=("$1"); shift; continue; fi\n'
        '  case "$1" in\n'
        '    -W) saw_W=1; shift ;;\n'
        '    -n) saw_n=1; shift ;;\n'
        '    -g) saw_g=1; shift ;;\n'
        '    -o|--stdout) ack_file="$2"; shift 2 ;;\n'
        '    --env) env_kv="$2"; shift 2 ;;\n'
        '    --args) saw_args=1; shift ;;\n'
        '    -*) echo "unexpected open flag: $1" >&2; exit 64 ;;\n'
        '    *) target_app="$1"; shift ;;\n'
        '  esac\n'
        'done\n'
        f'if [ "$saw_W" -ne 1 ] || [ "$saw_n" -ne 1 ] || [ "$saw_g" -ne 1 ] || [ "$saw_args" -ne 1 ] || [ -z "$ack_file" ] || [ "$target_app" != "{expected_installed_app}" ]; then\n'
        '  echo "invalid open registration invocation" >&2; exit 65\n'
        'fi\n'
        'case "$env_kv" in FLUX_REGISTER_ONLY_ACK_TOKEN=*) ack_token="${env_kv#FLUX_REGISTER_ONLY_ACK_TOKEN=}" ;; *) exit 66 ;; esac\n'
        'FLUX_REGISTER_ONLY_ACK_TOKEN="$ack_token" "$target_app/Contents/MacOS/FluxMarkdown" "${forwarded[@]}" > "$ack_file"\n',
        encoding="utf-8",
    )
    open_shim.chmod(0o755)

    # Copy install.sh into the temp dir, fixing PROJECT_ROOT and routing /usr/bin/codesign to our shim.
    script_text = install_script.read_text(encoding="utf-8")
    script_text = script_text.replace('PROJECT_ROOT="$DIR/.."', f'PROJECT_ROOT={shlex.quote(str(root_dir))}')
    script_text = script_text.replace('/usr/bin/codesign', shlex.quote(str(codesign_shim)))
    temp_script = base / "install-under-test.sh"
    temp_script.write_text(script_text, encoding="utf-8")
    temp_script.chmod(0o755)

    # B25-49, B33-45, B-09 & R43 F-23: Build environment from a small explicit allowlist (stripping
    # ALL inherited FLUX_* including FLUX_EDITOR_RECONCILE_BIN / FLUX_SET_DEFAULT_EDITOR and GIT_*)
    # and supply private paths for all four Quick Look coordination files!
    allowed_env_keys = (
        "HOME",
        "USER",
        "LOGNAME",
        "TMPDIR",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "TERM",
        "SHELL",
        "DEVELOPER_DIR",
        "SDKROOT",
        "XCODE_DEVELOPER_DIR_PATH",
    )
    env = {k: os.environ[k] for k in allowed_env_keys if k in os.environ}
    env.update(
        PATH=f"{shims}:/usr/bin:/bin:/usr/sbin:/sbin",
        FLUX_INSTALL_APPDIR=str(apps),
        FLUX_INSTALL_CMD_TIMEOUT_SECONDS="15",
        FLUX_QL_USER_LOCK_FILE=str(base / "ql-user.flock"),
        FLUX_QL_USER_COMMIT_STATE_FILE=str(base / "ql-user-commit-state.json"),
        FLUX_QL_USER_UNRESOLVED_FILE=str(base / "ql-user-unresolved.marker"),
        FLUX_QL_NATIVE_REPAIR_LOCK_FILE=str(base / "ql-native-repair.lock"),
        FLUX_QL_NATIVE_GUI_LEDGER_FILE=str(base / "ql-native-gui-ledger.json"),
        FLUX_DEFAULTS_BIN=str(defaults_shim),
        FLUX_LSREGISTER_BIN=str(noop),
        FLUX_PLUGINKIT_BIN=str(pluginkit_shim),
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

    # Assert exact inside-out signing order, exact `--sign -` identity, and exact entitlements
    # key/type/value equality for ALL THREE targets (B9-49).
    def expand_home(val, home_dir):
        if isinstance(val, str):
            return val.replace("$HOME", home_dir)
        if isinstance(val, list):
            return [expand_home(x, home_dir) for x in val]
        if isinstance(val, dict):
            return {k: expand_home(v, home_dir) for k, v in val.items()}
        return val

    def assert_plist_exact(actual_obj, expected_obj, label):
        if type(actual_obj) is not type(expected_obj):
            raise ValueError(f"{label}: type mismatch ({type(actual_obj).__name__} != {type(expected_obj).__name__})")
        if isinstance(expected_obj, dict):
            if set(actual_obj.keys()) != set(expected_obj.keys()):
                raise ValueError(f"{label}: key mismatch ({sorted(actual_obj.keys())} != {sorted(expected_obj.keys())})")
            for key in expected_obj:
                assert_plist_exact(actual_obj[key], expected_obj[key], f"{label}.{key}")
        elif isinstance(expected_obj, list):
            if len(actual_obj) != len(expected_obj):
                raise ValueError(f"{label}: list length mismatch ({len(actual_obj)} != {len(expected_obj)})")
            for idx_item, (a_item, e_item) in enumerate(zip(actual_obj, expected_obj)):
                assert_plist_exact(a_item, e_item, f"{label}[{idx_item}]")
        else:
            if actual_obj != expected_obj:
                raise ValueError(f"{label}: value mismatch ({actual_obj!r} != {expected_obj!r})")

    def verify_codesign_recording(recorded_rows, expected_ent_map):
        if len(recorded_rows) != 4:
            raise ValueError(f"Expected exactly 4 codesign calls (XPC, appex, app, verify), got {len(recorded_rows)}")
        expected_targets = [
            ("xpc", "/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"),
            ("appex", "/Contents/PlugIns/MarkdownPreview.appex"),
            ("app", "/FluxMarkdown.app"),
        ]
        for idx_call, (name, suffix) in enumerate(expected_targets):
            ent_dump_path = recorded_rows[idx_call][1]
            argv = recorded_rows[idx_call][2:]
            if "--force" not in argv or "--deep" in argv:
                raise ValueError(f"Call {idx_call} ({name}) must include --force and forbid --deep: {argv}")
            if "--sign" not in argv:
                raise ValueError(f"Call {idx_call} ({name}) missing --sign flag: {argv}")
            sign_idx = argv.index("--sign")
            if sign_idx + 1 >= len(argv) or argv[sign_idx + 1] != "-":
                raise ValueError(f"Call {idx_call} ({name}) must pass ad-hoc identity `--sign -`: {argv}")
            if "--entitlements" not in argv:
                raise ValueError(f"Call {idx_call} ({name}) missing --entitlements flag: {argv}")
            if not argv[-1].endswith(suffix):
                raise ValueError(f"Call {idx_call} ({name}) target mismatch (expected *{suffix}): {argv}")
            if not ent_dump_path or not pathlib.Path(ent_dump_path).is_file():
                raise ValueError(f"Call {idx_call} ({name}) missing captured entitlements dump")
            actual_plist = plistlib.loads(pathlib.Path(ent_dump_path).read_bytes())
            assert_plist_exact(actual_plist, expected_ent_map[name], f"{name}-entitlements")
        verify_argv = recorded_rows[3][2:]
        if not (
            "--verify" in verify_argv
            and "--strict" in verify_argv
            and "--deep" in verify_argv
            and verify_argv[-1].endswith("/FluxMarkdown.app")
        ):
            raise ValueError(f"Call 3 must run strict deep verification on FluxMarkdown.app last: {verify_argv}")

    expected_entitlements = {
        "xpc": plistlib.loads((root_dir / "Sources/SearchLauncher/SearchLauncher.entitlements").read_bytes()),
        "appex": expand_home(
            plistlib.loads((root_dir / "Sources/MarkdownPreview/MarkdownPreview.entitlements").read_bytes()),
            os.environ["HOME"],
        ),
        "app": plistlib.loads((root_dir / "Sources/Markdown/Markdown.entitlements").read_bytes()),
    }
    try:
        verify_codesign_recording(rows, expected_entitlements)
    except ValueError as exc:
        raise SystemExit(f"❌ {exc}")

    # Negative controls (B9-49): ensure our verifier rejects missing `--sign -` or dropped entitlement keys!
    bad_no_sign = [list(r) for r in rows]
    sign_pos = bad_no_sign[0].index("--sign")
    del bad_no_sign[0][sign_pos:sign_pos + 2]
    try:
        verify_codesign_recording(bad_no_sign, expected_entitlements)
        raise SystemExit("❌ Negative control failed: verifier accepted codesign call missing `--sign -`")
    except ValueError:
        pass

    tampered_ent_path = base / "tampered-ent.plist"
    tampered_dict = dict(expected_entitlements["app"])
    if "com.apple.security.network.client" not in tampered_dict:
        raise SystemExit("❌ Expected com.apple.security.network.client in Markdown.entitlements for negative control")
    del tampered_dict["com.apple.security.network.client"]
    tampered_ent_path.write_bytes(plistlib.dumps(tampered_dict))
    bad_ent_rows = [list(r) for r in rows]
    bad_ent_rows[2][1] = str(tampered_ent_path)
    try:
        verify_codesign_recording(bad_ent_rows, expected_entitlements)
        raise SystemExit("❌ Negative control failed: verifier accepted host entitlements missing network.client key")
    except ValueError:
        pass

    tampered_ql_path = base / "tampered-ql-ent.plist"
    tampered_ql = dict(expected_entitlements["appex"])
    if "com.apple.security.app-sandbox" not in tampered_ql:
        raise SystemExit("❌ Expected com.apple.security.app-sandbox in MarkdownPreview.entitlements for negative control")
    del tampered_ql["com.apple.security.app-sandbox"]
    tampered_ql_path.write_bytes(plistlib.dumps(tampered_ql))
    bad_ql_rows = [list(r) for r in rows]
    bad_ql_rows[1][1] = str(tampered_ql_path)
    try:
        verify_codesign_recording(bad_ql_rows, expected_entitlements)
        raise SystemExit("❌ Negative control failed: verifier accepted Quick Look entitlements missing app-sandbox key")
    except ValueError:
        pass
PY

echo "✅ install.sh development signing verified (static config + isolated inside-out XPC -> appex -> app -> verify execution)"
