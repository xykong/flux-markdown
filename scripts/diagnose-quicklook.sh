#!/bin/bash
# Read-only, allowlisted diagnostics for issue #49. No file contents or paths in output.
set -u
app_path="/Applications/FluxMarkdown.app"
probe_file=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --app) [ "$#" -ge 2 ] || exit 2; app_path="$2"; shift 2 ;;
        --file) [ "$#" -ge 2 ] || exit 2; probe_file="$2"; shift 2 ;;
        *) printf '%s\n' 'Usage: diagnose-quicklook.sh [--app APP_BUNDLE] [--file MARKDOWN_FILE]'; exit 2 ;;
    esac
done

# Bound every external system query in an owned process group using CLOCK_MONOTONIC (B9-38, B10-18, B12-26, B13-30, B13-31):
# - Defers HUP/INT/TERM across launch and handshake so cancellation NEVER runs before child ownership is recorded.
# - Runs each command in its own process group (`setpgid(0,0)`) and retains group ownership until
#   both leader reaping AND full group quiescence (`kill(0, -$pid) == ESRCH`), so a leader exiting
#   on TERM can never strand a TERM-ignoring or detached-output worker/grandchild.
CMD_TIMEOUT="${FLUX_DIAG_CMD_TIMEOUT:-8}"
if ! [[ "$CMD_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$CMD_TIMEOUT" -lt 1 ]; then
    CMD_TIMEOUT=8
fi

ACTIVE_TMP_OUT=""
ACTIVE_TMP_ERR=""
ACTIVE_SUPERVISOR_PID=""

SIGNAL_EXIT=0
CLEANUP_DONE=0
cleanup_diag() {
    local code=$?
    set +e
    trap '' HUP INT TERM
    trap - EXIT
    if [ "$CLEANUP_DONE" -eq 0 ]; then
        CLEANUP_DONE=1
        local sup_pid="$ACTIVE_SUPERVISOR_PID"
        if [ -z "$sup_pid" ]; then
            sup_pid=$(jobs -p 2>/dev/null | head -n 1 || true)
        fi
        if [ -n "$sup_pid" ]; then
            kill -TERM "$sup_pid" 2>/dev/null || true
            wait "$sup_pid" 2>/dev/null || true
            ACTIVE_SUPERVISOR_PID=""
        fi
        [ -n "$ACTIVE_TMP_OUT" ] && rm -f "$ACTIVE_TMP_OUT"
        [ -n "$ACTIVE_TMP_ERR" ] && rm -f "$ACTIVE_TMP_ERR"
        ACTIVE_TMP_OUT=""
        ACTIVE_TMP_ERR=""
    fi
    if [ "$SIGNAL_EXIT" -ne 0 ]; then
        exit "$SIGNAL_EXIT"
    fi
    exit "$code"
}
on_signal_diag() {
    SIGNAL_EXIT=$((128 + $1))
    exit "$SIGNAL_EXIT"
}
trap cleanup_diag EXIT
trap 'on_signal_diag 1' HUP
trap 'on_signal_diag 2' INT
trap 'on_signal_diag 15' TERM

PERL_DIAG_SUPERVISOR='
use strict;
use warnings;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use POSIX qw(:sys_wait_h :errno_h);

my ($timeout, $out_path, $err_path, @cmd) = @ARGV;
$timeout = 8 unless defined $timeout && $timeout =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout > 0;

my $interrupted_sig = 0;
my %sig_num = (HUP => 1, INT => 2, TERM => 15);
for my $s (keys %sig_num) {
    my $n = $sig_num{$s};
    $SIG{$s} = sub { $interrupted_sig ||= $n; };
}

my $orig_ppid = getppid();
my $pid = fork();
die "fork failed: $!\n" unless defined $pid;
if ($pid == 0) {
    POSIX::setpgid(0, 0);
    $SIG{HUP} = "DEFAULT";
    $SIG{INT} = "DEFAULT";
    $SIG{TERM} = "DEFAULT";
    open(STDIN, "<", "/dev/null");
    open(STDOUT, ">", $out_path) or exit 127;
    open(STDERR, ">", $err_path) or exit 127;
    exec { $cmd[0] } @cmd;
    exit 127;
}
POSIX::setpgid($pid, $pid);

my $now = sub { clock_gettime(CLOCK_MONOTONIC) };
my $group_alive = sub {
    $! = 0;
    my $r = kill(0, -$pid);
    return 1 if $r > 0 || $! == POSIX::EPERM;
    return 0;
};

my $deadline = $now->() + $timeout;
my $reaped = 0;
my $status = 0;
my $timed_out = 0;
while (1) {
    if ($interrupted_sig || getppid() != $orig_ppid) { last; }
    my $w = waitpid($pid, WNOHANG);
    if ($w == $pid) { $status = $?; $reaped = 1; last; }
    if ($w < 0) { $reaped = 1; $status = 1 << 8; last; }
    if ($now->() >= $deadline) { $timed_out = 1; last; }
    sleep 0.05;
}

if (!$reaped || $group_alive->()) {
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    if ($reaped && !$interrupted_sig && !$timed_out) {
        # Leader exited normally while a same-group worker lingers: give brief grace then stop group.
        my $g = $now->() + 0.2;
        while ($now->() < $g && $group_alive->()) { sleep 0.02; }
    }
    if (!$reaped || $group_alive->()) {
        kill "TERM", -$pid;
        kill "TERM", $pid if !$reaped;
        my $td = $now->() + 0.5;
        while ($now->() < $td) {
            if (!$reaped) {
                my $w = waitpid($pid, WNOHANG);
                if ($w == $pid) { $status = $?; $reaped = 1; }
                elsif ($w < 0) { $reaped = 1; }
            }
            last if $reaped && !$group_alive->();
            sleep 0.02;
        }
        if (!$reaped || $group_alive->()) {
            kill "KILL", -$pid;
            kill "KILL", $pid if !$reaped;
            my $kd = $now->() + 2.0;
            while ($now->() < $kd) {
                if (!$reaped) {
                    my $w = waitpid($pid, WNOHANG);
                    if ($w == $pid) { $status = $?; $reaped = 1; }
                    elsif ($w < 0) { $reaped = 1; }
                }
                last if $reaped && !$group_alive->();
                sleep 0.02;
            }
        }
    }
    if ($interrupted_sig) { exit(128 + $interrupted_sig); }
    if ($timed_out) { exit 124; }
    if (!$reaped || $group_alive->()) { exit 125; }
}
exit(128 + $interrupted_sig) if $interrupted_sig;
if (($status & 127) != 0) {
    exit(128 + ($status & 127));
}
exit($status >> 8);
'

run_bounded_into() {
    local out_var="$1"
    shift
    local out_file err_file rc=0
    printf -v "$out_var" '%s' ''
    out_file=$(mktemp) || return 1
    err_file=$(mktemp) || { rm -f "$out_file"; return 1; }
    ACTIVE_TMP_OUT="$out_file"
    ACTIVE_TMP_ERR="$err_file"
    /usr/bin/perl -e "$PERL_DIAG_SUPERVISOR" -- "$CMD_TIMEOUT" "$out_file" "$err_file" "$@" &
    ACTIVE_SUPERVISOR_PID=$!
    wait "$ACTIVE_SUPERVISOR_PID" || rc=$?
    ACTIVE_SUPERVISOR_PID=""
    if [ "$rc" -eq 0 ]; then
        local captured=""
        captured=$(/bin/cat "$out_file" 2>/dev/null || true)
        printf -v "$out_var" '%s' "$captured"
    fi
    rm -f "$out_file" "$err_file"
    ACTIVE_TMP_OUT=""
    ACTIVE_TMP_ERR=""
    if [ "$rc" -eq 129 ] || [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ]; then
        SIGNAL_EXIT="$rc"
        exit "$rc"
    fi
    return "$rc"
}

run_bounded_status() {
    local rc=0
    /usr/bin/perl -e "$PERL_DIAG_SUPERVISOR" -- "$CMD_TIMEOUT" "/dev/null" "/dev/null" "$@" &
    ACTIVE_SUPERVISOR_PID=$!
    wait "$ACTIVE_SUPERVISOR_PID" || rc=$?
    ACTIVE_SUPERVISOR_PID=""
    if [ "$rc" -eq 129 ] || [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ]; then
        SIGNAL_EXIT="$rc"
        exit "$rc"
    fi
    return "$rc"
}

scalar() {
    local value="$1"
    if [ -z "$value" ]; then printf '%s' unknown
    elif [[ "$value" =~ ^[a-zA-Z0-9._-]+$ ]] && [ "${#value}" -le 128 ]; then printf '%s' "$value"
    else printf '%s' invalid
    fi
}
plist_into() {
    run_bounded_into "$1" /usr/libexec/PlistBuddy -c "Print :$3" "$2/Contents/Info.plist" || true
}
field() { printf '%s=%s\n' "$1" "$(scalar "$2")"; }

MOCK_MODE="${FLUX_DIAG_MOCK_MODE:-0}"

printf '%s\n' 'FluxMarkdown QuickLook diagnostics (read-only; no document contents or paths)'
if [ "$MOCK_MODE" = "1" ]; then
    field macos_version "${FLUX_DIAG_MOCK_MACOS_VERSION:-15.0}"
    field macos_build "${FLUX_DIAG_MOCK_MACOS_BUILD:-24A335}"
    field architecture "${FLUX_DIAG_MOCK_ARCH:-arm64}"
else
    macos_version_val=""
    macos_build_val=""
    arch_val=""
    run_bounded_into macos_version_val /usr/bin/sw_vers -productVersion || true
    run_bounded_into macos_build_val /usr/bin/sw_vers -buildVersion || true
    run_bounded_into arch_val /usr/bin/uname -m || true
    field macos_version "$macos_version_val"
    field macos_build "$macos_build_val"
    field architecture "$arch_val"
fi
app_ver_val=""; plist_into app_ver_val "$app_path" CFBundleShortVersionString
app_bld_val=""; plist_into app_bld_val "$app_path" CFBundleVersion
app_disp_val=""; plist_into app_disp_val "$app_path" FMDisplayVersion
app_rank_val=""; run_bounded_into app_rank_val /usr/libexec/PlistBuddy -c 'Print :CFBundleDocumentTypes:0:LSHandlerRank' "$app_path/Contents/Info.plist" || true
field app_version "$app_ver_val"
field app_build "$app_bld_val"
field app_display_version "$app_disp_val"
field app_document_rank "$app_rank_val"
extension_path="$app_path/Contents/PlugIns/MarkdownPreview.appex"
ext_ver_val=""; plist_into ext_ver_val "$extension_path" CFBundleShortVersionString
ext_pt_val=""; plist_into ext_pt_val "$extension_path" NSExtension:NSExtensionPointIdentifier
field extension_version "$ext_ver_val"
field extension_point "$ext_pt_val"

if [ "$MOCK_MODE" = "1" ]; then
    app_sig_rc="${FLUX_DIAG_MOCK_APP_SIG_RC:-1}"
    ext_sig_rc="${FLUX_DIAG_MOCK_EXT_SIG_RC:-1}"
    spctl_rc="${FLUX_DIAG_MOCK_SPCTL_RC:-1}"
else
    run_bounded_status /usr/bin/codesign --verify --deep --strict "$app_path"; app_sig_rc=$?
    run_bounded_status /usr/bin/codesign --verify --strict "$extension_path"; ext_sig_rc=$?
    run_bounded_status /usr/sbin/spctl --assess --type execute "$app_path"; spctl_rc=$?
fi

if [ "$app_sig_rc" -eq 0 ]; then
    printf '%s\n' 'app_signature_verification=passed'
elif [ "$app_sig_rc" -eq 124 ]; then
    printf '%s\n' 'app_signature_verification=timeout'
else
    printf '%s\n' 'app_signature_verification=failed'
fi
if [ "$ext_sig_rc" -eq 0 ]; then
    printf '%s\n' 'extension_signature_verification=passed'
elif [ "$ext_sig_rc" -eq 124 ]; then
    printf '%s\n' 'extension_signature_verification=timeout'
else
    printf '%s\n' 'extension_signature_verification=failed'
fi
if [ "$spctl_rc" -eq 0 ]; then
    printf '%s\n' 'gatekeeper_assessment=accepted'
elif [ "$spctl_rc" -eq 124 ]; then
    printf '%s\n' 'gatekeeper_assessment=timeout'
else
    printf '%s\n' 'gatekeeper_assessment=rejected-or-unavailable'
fi

if [ "$MOCK_MODE" = "1" ]; then
    registrations="${FLUX_DIAG_MOCK_PLUGINKIT_OUT:-}"
    registration_status="${FLUX_DIAG_MOCK_PLUGINKIT_RC:-0}"
else
    PLUGINKIT_BIN="${FLUX_DIAG_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
    registrations=""
    registration_status=0
    run_bounded_into registrations "$PLUGINKIT_BIN" -m -A -D -i com.xykong.Markdown.QuickLook || registration_status=$?
fi
if [ "$registration_status" -eq 0 ]; then
    printf '%s\n' "$registrations" | /usr/bin/awk '
        /com\.xykong\.Markdown\.QuickLook\(/ {
            total++; if ($1 == "+") enabled++; if ($1 == "-") disabled++;
        }
        END { printf "extension_registrations=%d\nextension_enabled_registrations=%d\nextension_disabled_registrations=%d\n", total, enabled, disabled }'
else
    printf '%s\n' 'extension_registrations=unavailable'
fi

# B10-32: Read the actual first array element from the exported plist (never skipping an empty or
# malformed element at index 0) and report `unknown` if missing, unreadable, or malformed.
first_order_result="unknown"
if [ "$MOCK_MODE" = "1" ]; then
    first_order_result=$(/usr/bin/python3 - "${FLUX_DIAG_MOCK_DISPLAY_ORDER:-}" <<'PY_MOCK_ORD' 2>/dev/null || echo "unknown"
import plistlib, re, sys

raw = sys.argv[1]
if not raw.strip():
    print("unknown")
    raise SystemExit(0)

first = None
# Support XML plist input OR `defaults read` OpenStep array format `(\n "id1",\n "id2"\n)`.
if raw.lstrip().startswith("<?xml") or raw.lstrip().startswith("<plist"):
    try:
        parsed = plistlib.loads(raw.encode("utf-8"))
        if isinstance(parsed, dict):
            parsed = parsed.get("displayOrder")
        if isinstance(parsed, list) and len(parsed) > 0 and isinstance(parsed[0], str):
            first = parsed[0]
        else:
            print("unknown")
            raise SystemExit(0)
    except Exception:
        print("unknown")
        raise SystemExit(0)
else:
    s = raw.strip()
    if s.startswith("(") and s.endswith(")"):
        inner = s[1:-1].strip()
        if not inner:
            print("unknown")
            raise SystemExit(0)
        # Parse the exact first comma-delimited element without skipping empty/malformed entries.
        if inner.startswith('"'):
            m = re.match(r'^"((?:\\.|[^"\\])*)"(?:\s*,|\s*$)', inner)
            if not m:
                print("unknown")
                raise SystemExit(0)
            first = m.group(1)
        else:
            tok = inner.split(",", 1)[0].strip()
            first = tok
    else:
        print("unknown")
        raise SystemExit(0)

if not isinstance(first, str) or not re.fullmatch(r'[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+', first):
    print("unknown")
elif first == "com.xykong.Markdown.QuickLook":
    print("true")
else:
    print("false")
PY_MOCK_ORD
    )
else
    order_plist_tmp=$(mktemp) || order_plist_tmp=""
    if [ -n "$order_plist_tmp" ]; then
        ACTIVE_TMP_OUT="$order_plist_tmp"
        if run_bounded_status /usr/bin/defaults export com.apple.preferences.extensions.QuickLook "$order_plist_tmp"; then
            first_order_result=$(/usr/bin/python3 - "$order_plist_tmp" <<'PY_LIVE_ORD' 2>/dev/null || echo "unknown"
import plistlib, re, sys
from pathlib import Path

try:
    data = plistlib.loads(Path(sys.argv[1]).read_bytes())
except Exception:
    print("unknown")
    raise SystemExit(0)

if not isinstance(data, dict):
    print("unknown")
    raise SystemExit(0)
arr = data.get("displayOrder")
if not isinstance(arr, list) or len(arr) == 0 or not isinstance(arr[0], str):
    print("unknown")
    raise SystemExit(0)
first = arr[0]
if not re.fullmatch(r'[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+', first):
    print("unknown")
elif first == "com.xykong.Markdown.QuickLook":
    print("true")
else:
    print("false")
PY_LIVE_ORD
            )
        fi
        rm -f "$order_plist_tmp"
        ACTIVE_TMP_OUT=""
    fi
fi
printf 'flux_first_in_saved_order=%s\n' "$first_order_result"

if [ "$MOCK_MODE" = "1" ]; then
    if [ -n "${FLUX_DIAG_MOCK_DEFAULT_MD_HANDLER+x}" ]; then
        field default_md_handler "$FLUX_DIAG_MOCK_DEFAULT_MD_HANDLER"
    else
        printf '%s\n' 'default_md_handler=unavailable'
    fi
elif command -v duti >/dev/null 2>&1; then
    duti_raw=""
    run_bounded_into duti_raw duti -x md || true
    field default_md_handler "$(printf '%s\n' "$duti_raw" | /usr/bin/tail -n 1)"
else
    printf '%s\n' 'default_md_handler=unavailable'
fi

if [ -n "$probe_file" ]; then
    if [ "$MOCK_MODE" = "1" ]; then
        uti="${FLUX_DIAG_MOCK_PROBE_UTI:-}"
        if [ -n "$uti" ] && [ "$uti" != "(null)" ]; then
            field probe_file_uti "$uti"
        else
            printf '%s\n' 'probe_file_uti=unavailable'
        fi
    else
        uti=""
        if run_bounded_into uti /usr/bin/mdls -name kMDItemContentType -raw "$probe_file" && [ "$uti" != "(null)" ]; then
            field probe_file_uti "$uti"
        else
            printf '%s\n' 'probe_file_uti=unavailable'
        fi
    fi
fi
printf '%s\n' 'selected_preview_provider=unknown' \
    'Note: registration/order/association do not prove which provider Finder actually selected.' \
    'Note: Gatekeeper rejection of an ad-hoc development build alone does not establish the cause.'
