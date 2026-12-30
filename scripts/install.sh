#!/bin/bash

# Markdown QuickLook Installation Script
set -euo pipefail

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$DIR/.."
ORIG_PWD="$(pwd)"
cd "$PROJECT_ROOT"

SET_DEFAULT_EDITOR=false
if [ "${FLUX_SET_DEFAULT_EDITOR:-0}" = "1" ] || [ "${FLUX_SET_DEFAULT_EDITOR:-}" = "true" ]; then
    SET_DEFAULT_EDITOR=true
fi
POSITIONAL_ARGS=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --set-default-editor)
            SET_DEFAULT_EDITOR=true
            shift
            ;;
        --preserve-default-editor)
            SET_DEFAULT_EDITOR=false
            shift
            ;;
        --)
            shift
            while [ "$#" -gt 0 ]; do
                POSITIONAL_ARGS+=("$1")
                shift
            done
            ;;
        -*)
            echo "❌ Unknown option '$1'. Usage: $0 [--set-default-editor] [Release|Debug] [true|false] [development|release] [APP_PATH]" >&2
            exit 2
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            shift
            ;;
    esac
done

if [ "${#POSITIONAL_ARGS[@]}" -gt 4 ]; then
    echo "❌ Usage: $0 [--set-default-editor] [Release|Debug] [true|false] [development|release] [APP_PATH]" >&2
    exit 2
fi
CONFIGURATION=${POSITIONAL_ARGS[0]:-Release}
SKIP_BUILD=${POSITIONAL_ARGS[1]:-false}
INSTALL_MODE=${POSITIONAL_ARGS[2]:-development}
EXPLICIT_APP_PATH=${POSITIONAL_ARGS[3]:-${APP_PATH:-}}
case "$CONFIGURATION" in
    Release|Debug) ;;
    *) echo "❌ Invalid CONFIGURATION '$CONFIGURATION' (expected Release or Debug)." >&2; exit 2 ;;
esac
case "$SKIP_BUILD" in
    true|false) ;;
    *) echo "❌ Invalid SKIP_BUILD '$SKIP_BUILD' (expected true or false)." >&2; exit 2 ;;
esac
case "$INSTALL_MODE" in
    development|release) ;;
    *) echo "❌ Invalid INSTALL_MODE '$INSTALL_MODE' (expected development or release)." >&2; exit 2 ;;
esac

APP_DIR="${FLUX_INSTALL_APPDIR:-/Applications}"
# B27-05, B28-02, B28-05, B29-10 & B30-09: Reject unsupported newline/CR bytes BEFORE touching
# directories and resolve BOTH FLUX_INSTALL_APPDIR AND EXPLICIT_APP_PATH / APP_PATH against
# ORIG_PWD using a trailing 'x' sentinel across the shell boundary so trailing LF bytes can NEVER
# be silently stripped onto a sibling directory!
_reject_newline_path() {
    local label="$1" val="$2"
    case "$val" in
        *$'\n'*|*$'\r'*)
            echo "❌ Invalid $label: path must not contain newline or carriage return characters." >&2
            exit 2
            ;;
    esac
}
_resolve_install_path() {
    local label="$1" raw_val="$2"
    _reject_newline_path "$label" "$raw_val"
    local sentinel_out=""
    sentinel_out=$(python3 - "$ORIG_PWD" "$raw_val" <<'PY_RESOLVE_PATH'
import os, sys

base, raw = sys.argv[1], sys.argv[2]
path = raw if os.path.isabs(raw) else os.path.join(base, raw)
cur = "/"
parts = [p for p in path.split("/") if p and p != "."]
for part in parts:
    if part == "..":
        if not os.path.isdir(cur):
            sys.exit(f"❌ Invalid path {raw!r}: cannot traverse '..' from non-directory {cur!r}")
        cur = os.path.dirname(cur)
        continue
    nxt = os.path.join(cur, part)
    if os.path.islink(nxt):
        cur = os.path.realpath(nxt)
    else:
        cur = nxt
resolved = os.path.realpath(cur)
if "\n" in resolved or "\r" in resolved:
    sys.exit(f"❌ Invalid resolved path {resolved!r}: unsupported newline or carriage return character.")
sys.stdout.write(resolved + "x")
PY_RESOLVE_PATH
    ) || exit 2
    printf '%s' "$sentinel_out"
}
if [ -n "$APP_DIR" ]; then
    APP_DIR_SENTINEL=$(_resolve_install_path "FLUX_INSTALL_APPDIR" "$APP_DIR")
    APP_DIR="${APP_DIR_SENTINEL%x}"
    _reject_newline_path "FLUX_INSTALL_APPDIR" "$APP_DIR"
fi
if [ -n "$EXPLICIT_APP_PATH" ]; then
    EXPLICIT_APP_PATH_SENTINEL=$(_resolve_install_path "APP_PATH" "$EXPLICIT_APP_PATH")
    EXPLICIT_APP_PATH="${EXPLICIT_APP_PATH_SENTINEL%x}"
    _reject_newline_path "APP_PATH" "$EXPLICIT_APP_PATH"
fi
DEFAULTS_BIN="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"
LSREGISTER_BIN="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
PLUGINKIT_BIN="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
LOCK_TIMEOUT="${FLUX_INSTALL_LOCK_TIMEOUT:-60}"

TEMP_QUICKLOOK_ENTITLEMENTS=""
STAGE_DIR=""
RUN_STAGE_DIR=""
SWIFT_TMP_DIR=""
# B14-11, B23-07 & B01: Shared per-user Quick Look lock (FD 8), durable coordination state,
# and native GUI Quick Look repair lock (FD 7) / ledger stored under Application Support by default
# (immune to ~/Library/Caches purges and aligned with QuickLookRegistration.swift!).
if [ -n "${FLUX_QL_USER_LOCK_FILE:-}" ]; then
    QL_USER_LOCK_FILE="$FLUX_QL_USER_LOCK_FILE"
    QL_USER_COMMIT_STATE_FILE="${FLUX_QL_USER_COMMIT_STATE_FILE:-${QL_USER_LOCK_FILE}.ql-commit-state.json}"
    QL_NATIVE_REPAIR_DIR="$(/usr/bin/dirname "$QL_USER_LOCK_FILE")"
else
    QL_NATIVE_REPAIR_DIR="${HOME}/Library/Application Support/FluxMarkdown"
    QL_USER_LOCK_FILE="${QL_NATIVE_REPAIR_DIR}/ql-transaction.flock"
    QL_USER_COMMIT_STATE_FILE="${FLUX_QL_USER_COMMIT_STATE_FILE:-${QL_NATIVE_REPAIR_DIR}/ql-commit-state.json}"
fi
QL_NATIVE_REPAIR_LOCK_FILE="${FLUX_QL_NATIVE_REPAIR_LOCK_FILE:-${QL_NATIVE_REPAIR_DIR}/QuickLookRepairGlobal.lock}"
QL_NATIVE_GUI_LEDGER_FILE="${FLUX_QL_NATIVE_GUI_LEDGER_FILE:-${QL_NATIVE_REPAIR_DIR}/QuickLookRepairLedger.json}"
QL_NATIVE_REPAIR_LOCK_ACQUIRED=false
QL_USER_UNRESOLVED_FILE="${QL_USER_LOCK_FILE}.unresolved-owner"
export FLUX_QL_USER_UNRESOLVED_FILE="$QL_USER_UNRESOLVED_FILE"
QL_USER_LOCK_ACQUIRED=false
QL_BASE_COMMIT_SEQ="0"
QL_BASE_COMMIT_EPOCH=""
QL_COMMIT_TX_ID=""
LOCK_FILE="$APP_DIR/.flux-install.flock"
LOCK_ACQUIRED=false
TXN_FILE="$APP_DIR/.flux-install.txn.json"
QUARANTINE_JOURNAL_FILE="$APP_DIR/.flux-install.quarantine.json"
TXN_OWNED_BY_THIS_RUN=false
TARGET_APP="$APP_DIR/FluxMarkdown.app"
STAGE_DIR_ID=""
STAGED_OBJECT_ID=""
PLACED=false
LSREGISTER_INTENT_STARTED=false
QL_PREFS_SNAPSHOT=""
QL_PREFS_WRITE_MARKER=""
QL_ELECTION_SNAPSHOT=""
QL_ELECTION_WRITE_MARKER=""
INSTALL_COMPLETED=false
SIGNAL_EXIT=0
KEEP_STAGE_ON_EXIT=false
UNRESOLVED_CHILD_OWNERSHIP=false
DEFAULT_HANDLER_UNRESOLVED=false
INITIAL_TARGET_STATE="absent"
INITIAL_TARGET_ID=""
# B13-13 & B30-21: Parse ONE finite positive timeout in [0.01, 120] ONCE before staging, reject
# invalid or below-resolution values explicitly (never silently expanding 1e-05 to 15s!), and emit
# fixed-point decimal notation shared across shell, Python, and Perl supervisors!
RAW_CMD_TIMEOUT="${FLUX_INSTALL_CMD_TIMEOUT_SECONDS:-${FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS:-15}}"
CMD_TIMEOUT=$(python3 - "$RAW_CMD_TIMEOUT" <<'PY_TIMEOUT'
import math, sys
raw = sys.argv[1].strip()
try:
    v = float(raw)
except ValueError:
    sys.exit(f"❌ Invalid installer command timeout {raw!r}: must be a finite number in [0.01, 120].")
if not math.isfinite(v) or v < 0.01 or v > 120:
    sys.exit(f"❌ Out-of-range installer command timeout {raw!r}: must be finite in [0.01, 120] seconds.")
fmt = f"{v:.6f}".rstrip("0").rstrip(".")
print(fmt)
PY_TIMEOUT
) || exit 2
LOCK_UNRESOLVED_FILE="$APP_DIR/.flux-install.unresolved-owner"

# Record an unresolved process group so subsequent installers wait until group quiescence (B12-08, B12-09).
mark_unresolved_child_ownership() {
    UNRESOLVED_CHILD_OWNERSHIP=true
    KEEP_STAGE_ON_EXIT=true
    local pgid="${1:-}"
    if [ -n "$pgid" ] && [[ "$pgid" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$pgid" > "${LOCK_UNRESOLVED_FILE}.tmp.$$" 2>/dev/null && mv -f "${LOCK_UNRESOLVED_FILE}.tmp.$$" "$LOCK_UNRESOLVED_FILE" 2>/dev/null || true
    fi
}

# Single shared CLOCK_MONOTONIC process-group supervisor used by ALL shell AND Python steps
# (B11-05, B11-06, B12-09, B13-04, B13-10, B13-11, B13-13, B13-14):
# - Defers HUP/INT/TERM so group interrupts still stop & reap the owned worker group cleanly.
# - Persists checked fsynced in-flight ownership BEFORE releasing the worker to exec, retiring
#   the ownership marker ONLY after confirmed group quiescence.
# - Checks surviving group members on EVERY normal exit as well as timeouts/interrupts.
PERL_GROUP_SUPERVISOR='
use strict;
use warnings;
use IO::Handle;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use POSIX qw(:sys_wait_h :errno_h);

my ($timeout, $out_path, $err_path, $unresolved_path, $user_unresolved_path, @cmd) = @ARGV;
# B30-21: Parse unified finite numeric grammar and enforce [0.01, 120] strictly (rejecting values below resolution).
if (!defined($timeout) || !length($timeout)) {
    $timeout = 15;
} else {
    $timeout =~ s/^\s+|\s+$//g;
    if ($timeout !~ /\A(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?\z/) {
        warn "Invalid supervisor timeout: $timeout\n";
        exit 2;
    }
    $timeout = 0 + $timeout;
    if ($timeout < 0.01 || $timeout > 120) {
        warn "Out-of-range supervisor timeout: $timeout (must be in [0.01, 120])\n";
        exit 2;
    }
}
$user_unresolved_path = ($ENV{FLUX_QL_USER_UNRESOLVED_FILE} // "") unless defined $user_unresolved_path && length($user_unresolved_path);
my @owner_paths = ();
my %seen_owner = ();
for my $p ($unresolved_path, $user_unresolved_path) {
    next unless defined $p && length($p);
    next if $seen_owner{$p}++;
    push @owner_paths, $p;
}

# B14-12 & B15-03: Refuse to launch another helper or overwrite ANY existing unresolved ownership marker!
for my $p (@owner_paths) {
    if (-e $p || -l $p) {
        exit 125;
    }
}

my $interrupted_sig = 0;
my %sig_num = (HUP => 1, INT => 2, TERM => 15);
for my $s (keys %sig_num) {
    next if defined($SIG{$s}) && $SIG{$s} eq "IGNORE";
    my $n = $sig_num{$s};
    $SIG{$s} = sub { $interrupted_sig ||= $n; };
}

my $now = sub { clock_gettime(CLOCK_MONOTONIC) };
# B22-09: Start the shared monotonic budget BEFORE dispatch so spawn + execution share one deadline.
my $deadline = $now->() + $timeout;

pipe(my $gate_r, my $gate_w) or die "pipe failed: $!\n";
my $orig_ppid = getppid();
my $pid = fork();
die "fork failed: $!\n" unless defined $pid;
if ($pid == 0) {
    close($gate_w);
    # R41 F-04: Preserve FD 7 strictly for verified native global-lock handoff when explicitly
    # requested by reconcile_dev_editor_baseline_roles; close FD 7 for all other children!
    my $inherit_fd = defined($ENV{FLUX_QL_GLOBAL_LOCK_INHERITED_FD}) ? $ENV{FLUX_QL_GLOBAL_LOCK_INHERITED_FD} : "";
    if ($inherit_fd ne "7") {
        POSIX::close(7);
    } else {
        my $fd_flags = POSIX::fcntl(7, POSIX::F_GETFD, 0);
        if (defined($fd_flags) && ($fd_flags & POSIX::FD_CLOEXEC)) {
            POSIX::fcntl(7, POSIX::F_SETFD, $fd_flags & ~POSIX::FD_CLOEXEC);
        }
    }
    POSIX::close(8);
    POSIX::close(9);
    POSIX::setpgid(0, 0);
    $SIG{HUP} = "DEFAULT";
    $SIG{INT} = "DEFAULT";
    $SIG{TERM} = "DEFAULT";
    my $buf = "";
    my $nread = POSIX::read(fileno($gate_r), $buf, 1);
    close($gate_r);
    exit(126) if !defined($nread) || $nread != 1 || $buf ne "G";
    open(STDOUT, ">", $out_path) or exit 127;
    if (defined $err_path && length($err_path) && $err_path ne $out_path) {
        open(STDERR, ">", $err_path) or exit 127;
    } else {
        open(STDERR, ">&STDOUT") or exit 127;
    }
    exec { $cmd[0] } @cmd;
    exit 127;
}
close($gate_r);
POSIX::setpgid($pid, $pid);

my $group_alive = sub {
    $! = 0;
    my $res = kill(0, -$pid);
    return 1 if $res > 0;
    return 1 if $! == POSIX::EPERM;
    return 0;
};
my $write_one_owner = sub {
    my ($p) = @_;
    return 1 unless defined $p && length($p);
    my $tmp = "$p.tmp.$$";
    open(my $uf, ">", $tmp) or return 0;
    if (!(print $uf "$pid\n") || !$uf->flush() || !defined($uf->sync())) {
        close($uf);
        unlink($tmp);
        return 0;
    }
    if (!close($uf)) {
        unlink($tmp);
        return 0;
    }
    if (!rename($tmp, $p)) {
        unlink($tmp);
        return 0;
    }
    my $pdir = $p;
    $pdir =~ s{/[^/]+$}{};
    $pdir = "." if $pdir eq $p || !length($pdir);
    opendir(my $dh, $pdir) or return 0;
    my $dfd = fileno($dh);
    if (!defined($dfd)) { closedir($dh); return 0; }
    open(my $dfh, "<&", $dfd) or do { closedir($dh); return 0; };
    my $dsync = defined($dfh->sync());
    close($dfh);
    closedir($dh);
    return $dsync ? 1 : 0;
};
my $write_atomic_owner = sub {
    my $all_ok = 1;
    for my $p (@owner_paths) {
        if (!$write_one_owner->($p)) {
            $all_ok = 0;
        }
    }
    return $all_ok;
};
my $retire_owner = sub {
    for my $p (@owner_paths) {
        if (open(my $rf, "<", $p)) {
            my $cur = <$rf>;
            close($rf);
            $cur =~ s/^\s+|\s+$//g if defined $cur;
            unlink($p) if defined $cur && $cur eq "$pid";
        }
    }
};
my $bounded_kill_reap = sub {
    kill "KILL", -$pid;
    kill "KILL", $pid;
    my $kd = $now->() + 2.0;
    my $done_reaped = 0;
    while ($now->() < $kd) {
        my $w = waitpid($pid, WNOHANG);
        if ($w == $pid || $w < 0) { $done_reaped = 1; }
        last if $done_reaped && !$group_alive->();
        sleep 0.02;
    }
    if ($done_reaped && !$group_alive->()) {
        $retire_owner->();
    } else {
        $write_atomic_owner->();
    }
};

# B15-03: Publish BOTH destination and shared per-user ownership markers BEFORE opening execution gate!
if (!$write_atomic_owner->()) {
    close($gate_w);
    $bounded_kill_reap->();
    exit 125;
}
if (defined $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} && $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} =~ /^\d+$/ && $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} > 0) {
    sleep($ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} / 1000.0);
}
if (defined $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL} && $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL} =~ /^(1|2|15)$/) {
    $interrupted_sig ||= ($ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL} + 0);
}
# B32-18: Recheck signal, parent liveness, and shared monotonic deadline BEFORE opening the gate!
if ($interrupted_sig || getppid() != $orig_ppid || $now->() >= $deadline) {
    my $pre_sig = $interrupted_sig;
    my $pre_orphan = (getppid() != $orig_ppid) ? 1 : 0;
    my $pre_expired = (!$pre_sig && !$pre_orphan && $now->() >= $deadline) ? 1 : 0;
    close($gate_w);
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    my $reap_dl = $now->() + 1.0;
    my $pre_reaped = 0;
    while ($now->() < $reap_dl) {
        my $w = waitpid($pid, WNOHANG);
        if ($w == $pid || $w < 0) { $pre_reaped = 1; }
        last if $pre_reaped && !$group_alive->();
        sleep 0.01;
    }
    if (!$pre_reaped || $group_alive->()) {
        $bounded_kill_reap->();
        exit 125 if $group_alive->();
    } else {
        $retire_owner->();
    }
    exit(128 + $pre_sig) if $pre_sig;
    exit(124) if $pre_expired;
    exit(143);
}
my $nw = POSIX::write(fileno($gate_w), "G", 1);
close($gate_w);
if (!defined($nw) || $nw != 1) {
    $bounded_kill_reap->();
    exit 125;
}

my $reaped = 0;
my $status = 0;
my $timed_out = 0;
while (1) {
    if ($interrupted_sig || getppid() != $orig_ppid) { last; }
    my $w = waitpid($pid, WNOHANG);
    if ($w == $pid) {
        $status = $?;
        $reaped = 1;
        # B22-09: Reject post-deadline completion even if observed on the boundary wakeup.
        $timed_out = 1 if $now->() > $deadline;
        last;
    }
    if ($w < 0) { $reaped = 1; $status = 1 << 8; last; }
    my $rem = $deadline - $now->();
    if ($rem <= 0) { $timed_out = 1; last; }
    my $sl = $rem < 0.05 ? $rem : 0.05;
    sleep($sl) if $sl > 0;
}

if (!$reaped) {
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    kill "TERM", -$pid;
    kill "TERM", $pid;
    my $term_deadline = $now->() + 1.0;
    while ($now->() < $term_deadline) {
        if (!$reaped) {
            my $w = waitpid($pid, WNOHANG);
            if ($w == $pid) { $status = $?; $reaped = 1; }
            elsif ($w < 0) { $reaped = 1; }
        }
        last if $reaped && !$group_alive->();
        my $rem = $term_deadline - $now->();
        last if $rem <= 0;
        sleep($rem < 0.05 ? $rem : 0.05);
    }
    if (!$reaped || $group_alive->()) {
        kill "KILL", -$pid;
        kill "KILL", $pid if !$reaped;
        my $kill_deadline = $now->() + 5.0;
        while ($now->() < $kill_deadline) {
            if (!$reaped) {
                my $w = waitpid($pid, WNOHANG);
                if ($w == $pid) { $status = $?; $reaped = 1; }
                elsif ($w < 0) { $reaped = 1; }
            }
            last if $reaped && !$group_alive->();
            my $rem = $kill_deadline - $now->();
            last if $rem <= 0;
            sleep($rem < 0.05 ? $rem : 0.05);
        }
    }
    if (!$reaped || $group_alive->()) {
        $write_atomic_owner->();
        exit 125;
    }
    $retire_owner->();
    exit(128 + $interrupted_sig) if $interrupted_sig;
    exit 124 if $timed_out;
    exit 143;
}

my $forced_group_term = 0;
my $forced_group_kill = 0;
if ($group_alive->()) {
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    # B31-21: Cap natural descendant drain strictly at the remaining overall command budget
    # (never grant a fresh 500ms window past $deadline) and recheck expiry after natural exit.
    if (!$timed_out && !$interrupted_sig) {
        my $grace = $now->() + 0.5;
        $grace = $deadline if $deadline < $grace;
        while ($now->() < $grace && $group_alive->()) {
            my $rem = $grace - $now->();
            last if $rem <= 0;
            sleep($rem < 0.02 ? $rem : 0.02);
        }
        my $after_drain = $now->();
        if ($after_drain > $deadline || ($group_alive->() && $after_drain >= $deadline)) {
            $timed_out = 1;
        }
    }
    if ($group_alive->()) {
        # B30-08: Record forced group termination BEFORE sending the first SIGTERM so even
        # TERM-responsive lingering descendants fail closed instead of returning 0!
        $forced_group_term = 1 if !$timed_out && !$interrupted_sig;
        kill "TERM", -$pid;
        my $td = $now->() + 1.0;
        while ($now->() < $td && $group_alive->()) {
            my $rem = $td - $now->();
            last if $rem <= 0;
            sleep($rem < 0.05 ? $rem : 0.05);
        }
        if ($group_alive->()) {
            $forced_group_kill = 1 if !$timed_out && !$interrupted_sig;
            kill "KILL", -$pid;
            my $kd = $now->() + 5.0;
            while ($now->() < $kd && $group_alive->()) {
                my $rem = $kd - $now->();
                last if $rem <= 0;
                sleep($rem < 0.05 ? $rem : 0.05);
            }
        }
        if ($group_alive->()) {
            $write_atomic_owner->();
            exit 125;
        }
    }
}
$retire_owner->();
exit(128 + $interrupted_sig) if $interrupted_sig;
exit 124 if $timed_out;
# B22-09 & B30-08: Forcibly stopping surviving same-group descendants after a zero-exit leader
# (whether stopped by SIGTERM or escalated to SIGKILL) must fail closed!
exit 137 if $forced_group_kill;
exit 143 if $forced_group_term;
if (($status & 127) != 0) {
    exit(128 + ($status & 127));
}
exit($status >> 8);
'
export FLUX_INSTALL_PERL_SUPERVISOR="$PERL_GROUP_SUPERVISOR"

# Shared Python snippet delegating every supervised subprocess to PERL_GROUP_SUPERVISOR while
# deferring HUP/INT/TERM in Python until the Perl supervisor finishes stopping & reaping its group!
PY_SUPERVISED_RUNNER='
import math as _m, os as _os, signal as _sig, subprocess as _sp, tempfile as _tf

_PY_INTERRUPTED = 0
def _py_install_signal_deferral():
    for _name in ("SIGHUP", "SIGINT", "SIGTERM"):
        _sn = getattr(_sig, _name, None)
        if _sn is None:
            continue
        if _sig.getsignal(_sn) == _sig.SIG_IGN:
            continue
        def _handler(_signum, _frame):
            global _PY_INTERRUPTED
            if _PY_INTERRUPTED == 0:
                _PY_INTERRUPTED = _signum
        _sig.signal(_sn, _handler)

_py_install_signal_deferral()

def run_supervised_bytes(argv, timeout_val, unresolved_path, user_unresolved_path=""):
    if not user_unresolved_path:
        user_unresolved_path = _os.environ.get("FLUX_QL_USER_UNRESOLVED_FILE", "")
    for _up in (unresolved_path, user_unresolved_path):
        if _up and (_os.path.exists(_up) or _os.path.islink(_up)):
            return (125, b"", b"")
    perl_src = _os.environ["FLUX_INSTALL_PERL_SUPERVISOR"]
    if not (_m.isfinite(timeout_val) and 0.01 <= timeout_val <= 120):
        raise ValueError(f"Out-of-range supervised timeout {timeout_val!r} (must be finite in [0.01, 120])")
    t_str = f"{timeout_val:.6f}".rstrip("0").rstrip(".")
    out_fd, out_p = _tf.mkstemp(prefix=".flux-sup-out-")
    err_fd, err_p = _tf.mkstemp(prefix=".flux-sup-err-")
    _os.close(out_fd)
    _os.close(err_fd)
    try:
        proc = _sp.Popen(
            ["/usr/bin/perl", "-e", perl_src, "--", t_str, out_p, err_p, unresolved_path, user_unresolved_path, *argv],
            close_fds=True,
        )
        while True:
            try:
                rc = proc.wait()
                break
            except KeyboardInterrupt:
                continue
        with open(out_p, "rb") as _fo:
            out_b = _fo.read()
        with open(err_p, "rb") as _fe:
            err_b = _fe.read()
        if rc == 125:
            return (125, out_b, err_b)
        if _PY_INTERRUPTED and rc == 0:
            rc = 128 + _PY_INTERRUPTED
        return (rc, out_b, err_b)
    finally:
        for _p in (out_p, err_p):
            try:
                _os.unlink(_p)
            except OSError:
                pass
'
export FLUX_INSTALL_PY_RUNNER="$PY_SUPERVISED_RUNNER"

run_bounded_cmd() {
    local out_file="$1"
    shift
    if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ]; then
        return 125
    fi
    local rc=0
    /usr/bin/perl -e "$PERL_GROUP_SUPERVISOR" -- "$CMD_TIMEOUT" "$out_file" "$out_file" "$LOCK_UNRESOLVED_FILE" "${QL_USER_UNRESOLVED_FILE:-}" "$@" || rc=$?
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

# R42 F-08: Capture machine-readable stdout separately from stderr warnings so harmless stderr
# output never corrupts JSON parsing during role-aware editor baseline capture.
run_bounded_cmd_split_streams() {
    local out_file="$1"
    local err_file="$2"
    shift 2
    if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ]; then
        return 125
    fi
    local rc=0
    /usr/bin/perl -e "$PERL_GROUP_SUPERVISOR" -- "$CMD_TIMEOUT" "$out_file" "$err_file" "$LOCK_UNRESOLVED_FILE" "${QL_USER_UNRESOLVED_FILE:-}" "$@" || rc=$?
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

validate_staged_nested_identifiers() {
    local bundle_path="$1"
    if ! validate_flux_bundle_at_path "$bundle_path"; then
        echo "❌ Refusing staged bundle at $bundle_path: host CFBundleIdentifier is not com.xykong.Markdown." >&2
        return 1
    fi
    local ext_plist="$bundle_path/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist"
    local xpc_plist="$bundle_path/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc/Contents/Info.plist"
    local ext_id="" xpc_id=""
    ext_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ext_plist" 2>/dev/null || true)
    if [ "$ext_id" != "com.xykong.Markdown.QuickLook" ]; then
        echo "❌ Refusing staged bundle at $bundle_path: MarkdownPreview.appex CFBundleIdentifier=${ext_id:-unknown} (expected com.xykong.Markdown.QuickLook)." >&2
        return 1
    fi
    xpc_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$xpc_plist" 2>/dev/null || true)
    if [ "$xpc_id" != "com.xykong.Markdown.SearchLauncher" ]; then
        echo "❌ Refusing staged bundle at $bundle_path: FluxMarkdownSearchLauncher.xpc CFBundleIdentifier=${xpc_id:-unknown} (expected com.xykong.Markdown.SearchLauncher)." >&2
        return 1
    fi
    return 0
}

validate_flux_bundle_at_path() {
    local bundle_path="$1"
    if [ -L "$bundle_path" ] || [ ! -d "$bundle_path" ]; then
        return 1
    fi
    if [ ! -f "$bundle_path/Contents/Info.plist" ] || [ ! -x "$bundle_path/Contents/MacOS/FluxMarkdown" ]; then
        return 1
    fi
    local bid=""
    bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle_path/Contents/Info.plist" 2>/dev/null || true)
    [ "$bid" = "com.xykong.Markdown" ]
}

# Capture directory dev:ino BEFORE validation and require it to match AFTER validation (B10-01, B11-01, B12-03).
verify_replaceable_target() {
    local dst="$1"
    INITIAL_TARGET_STATE="absent"
    INITIAL_TARGET_ID=""
    if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
        return 0
    fi
    if [ -L "$dst" ]; then
        echo "❌ Refusing to replace existing symlink at $dst; move or remove it manually and retry." >&2
        return 1
    fi
    if [ ! -d "$dst" ]; then
        echo "❌ Refusing to replace existing non-bundle file at $dst; move or remove it manually and retry." >&2
        return 1
    fi
    local pre_id="" post_id=""
    pre_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$pre_id" ]; then
        echo "❌ Refusing to replace $dst because its file identity could not be read." >&2
        return 1
    fi
    if [ ! -f "$dst/Contents/Info.plist" ] || [ ! -x "$dst/Contents/MacOS/FluxMarkdown" ]; then
        echo "❌ Refusing to replace unrelated directory at $dst (missing FluxMarkdown bundle contents); move or remove it manually and retry." >&2
        return 1
    fi
    local existing_id=""
    existing_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dst/Contents/Info.plist" 2>/dev/null || true)
    if [ "$existing_id" != "com.xykong.Markdown" ]; then
        echo "❌ Refusing to replace unrelated bundle at $dst (CFBundleIdentifier=${existing_id:-unknown}); move or remove it manually and retry." >&2
        return 1
    fi
    post_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$post_id" ] || [ "$post_id" != "$pre_id" ]; then
        echo "❌ Refusing to replace $dst because its directory identity changed during validation ($pre_id -> ${post_id:-absent})." >&2
        return 1
    fi
    INITIAL_TARGET_ID="$pre_id"
    INITIAL_TARGET_STATE="present"
    return 0
}

snapshot_ql_election() {
    local out_json="$1"
    local rc=0
    python3 - "$PLUGINKIT_BIN" "$TARGET_APP" "$out_json" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" <<'PY' || rc=$?
from __future__ import annotations
import json, math, os, re, sys
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

pluginkit_bin, target_app, out_path, timeout_raw, unresolved_path = sys.argv[1:6]
timeout = float(timeout_raw)
expected_ext = str(Path(target_app) / "Contents/PlugIns/MarkdownPreview.appex")
expected_norm = os.path.normpath(expected_ext)
expected_canon = os.path.realpath(expected_ext)
target_id = "com.xykong.Markdown.QuickLook"
id_re = re.compile(r'^\s*([+\-!?])?\s*' + re.escape(target_id) + r'(?=$|\(|\s)')

def run_bounded(args: list[str]) -> tuple[int, str, str]:
    c, ob, eb = run_supervised_bytes(args, timeout, unresolved_path)
    return (c, ob.decode("utf-8", "replace"), eb.decode("utf-8", "replace"))

def extract_path(line: str) -> str | None:
    m = re.search(r'(?:^|\s)(/.*)$', line.rstrip())
    return m.group(1).strip() if m else None

def classify(output: str) -> str:
    entries = [ln for ln in output.splitlines() if id_re.match(ln)]
    if not entries:
        return "absent"
    matched = []
    for ln in entries:
        raw_p = extract_path(ln)
        if not raw_p:
            continue
        if os.path.normpath(raw_p) == expected_norm or os.path.realpath(raw_p) == expected_canon:
            matched.append(ln)
    if not matched:
        return "unmatched"
    states = set()
    for ln in matched:
        s = ln.lstrip()
        if s.startswith("-"):
            states.add("disabled")
        elif s.startswith("+"):
            states.add("enabled")
        else:
            states.add("default")
    if len(states) > 1:
        return "ambiguous"
    return next(iter(states))

rc, stdout, _ = run_bounded([pluginkit_bin, "-m", "-A", "-D", "-v", "-i", target_id])
prior = classify(stdout) if rc == 0 else "unknown"
Path(out_path).write_text(json.dumps({"priorElection": prior, "queryRc": rc}, sort_keys=True), encoding="utf-8")
if rc != 0:
    raise SystemExit(rc)
if prior in ("unmatched", "ambiguous"):
    sys.stderr.write(f"❌ Quick Look extension pre-election state for {expected_ext} is {prior}; refusing ambiguous mutation.\n")
    raise SystemExit(1)
PY
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

record_ql_election_write() {
    local snap_json="$1"
    local marker_json="$2"
    python3 - "$snap_json" "$marker_json" "${QL_BASE_COMMIT_SEQ:-0}" "${QL_BASE_COMMIT_EPOCH:-}" <<'PY'
import json, os, sys, tempfile
from pathlib import Path

snap_path, marker_path = Path(sys.argv[1]), Path(sys.argv[2])
base_seq = int(sys.argv[3]) if sys.argv[3].isdigit() else 0
base_epoch = sys.argv[4]
prior = "unknown"
if snap_path.is_file():
    try:
        prior = str(json.loads(snap_path.read_text(encoding="utf-8")).get("priorElection", "unknown"))
    except Exception:
        prior = "unknown"
if prior in ("unknown", "unmatched", "ambiguous"):
    sys.stderr.write(f"❌ Cannot journal Quick Look election write with prior state '{prior}'.\n")
    raise SystemExit(1)
# Already explicitly enabled -> no election transition to undo.
if prior == "enabled":
    raise SystemExit(0)
# Journal EVERY implicit-to-explicit (`default`/`absent` -> `use`) AND `disabled` -> `use` transition (B11-03, B12-07).
recorded_prior = "disabled" if prior == "disabled" else "default"
payload = {"priorElection": recorded_prior, "wroteElection": "use", "qlBaseCommitSeq": base_seq}
if base_epoch:
    payload["qlBaseCommitEpoch"] = base_epoch
# R44 F-11: Use a dedicated verified temporary slot inside the owned stage directory so an
# abrupt interruption before os.replace is cleanly collected on replay without leaving random
# `.ql-elec-*.tmp` scratch files rejected by stage cleaners (preserving unrelated lookalikes!).
slot_tmp = marker_path.parent / "ql-election-written.json.tmp"
if os.path.lexists(slot_tmp):
    st_t = os.lstat(slot_tmp)
    if os.path.islink(slot_tmp) or not os.path.isfile(slot_tmp) or st_t.st_uid != os.getuid():
        sys.stderr.write(f"❌ Refusing to overwrite unexpected temp slot {slot_tmp}.\n")
        raise SystemExit(1)
    os.unlink(slot_tmp)
fd = os.open(str(slot_tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(json.dumps(payload, sort_keys=True))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(slot_tmp, marker_path)
    dfd = os.open(str(marker_path.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
except BaseException:
    try:
        os.unlink(slot_tmp)
    except OSError:
        pass
    raise
PY
}

verify_ql_election_enabled() {
    local rc=0
    python3 - "$PLUGINKIT_BIN" "$TARGET_APP" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" <<'PY' || rc=$?
from __future__ import annotations
import os, re, sys
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

pluginkit_bin, target_app, timeout_raw, unresolved_path = sys.argv[1:5]
timeout = float(timeout_raw)
expected_ext = str(Path(target_app) / "Contents/PlugIns/MarkdownPreview.appex")
expected_norm = os.path.normpath(expected_ext)
expected_canon = os.path.realpath(expected_ext)
target_id = "com.xykong.Markdown.QuickLook"
id_re = re.compile(r'^\s*([+\-!?])?\s*' + re.escape(target_id) + r'(?=$|\(|\s)')

rc, stdout_b, _ = run_supervised_bytes([pluginkit_bin, "-m", "-A", "-D", "-v", "-i", target_id], timeout, unresolved_path)
stdout = stdout_b.decode("utf-8", "replace")
if rc != 0:
    sys.stderr.write(f"❌ Failed to verify Quick Look extension election readback (rc={rc}).\n")
    raise SystemExit(rc)

matched_lines = []
for ln in stdout.splitlines():
    if not id_re.match(ln):
        continue
    m = re.search(r'(?:^|\s)(/.*)$', ln.rstrip())
    if not m:
        continue
    raw_p = m.group(1).strip()
    if os.path.normpath(raw_p) == expected_norm or os.path.realpath(raw_p) == expected_canon:
        matched_lines.append(ln)

if not matched_lines:
    sys.stderr.write(f"❌ Quick Look extension readback did not report exact installed path {expected_ext}.\n")
    raise SystemExit(1)

states = set()
for ln in matched_lines:
    s = ln.lstrip()
    if s.startswith("+"):
        states.add("enabled")
    elif s.startswith("-"):
        states.add("disabled")
    else:
        states.add("default")

if states != {"enabled"}:
    sys.stderr.write(f"❌ Quick Look extension readback for {expected_ext} did not report enabled (+) state unambiguously (states={sorted(states)}).\n")
    raise SystemExit(1)
PY
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

# B22-02, B23-03, B23-07: Shared durable per-user Quick Look coordination state under FD 8 lock
# (interoperable with vendor installer), with durable epoch UUID and user-wide pending_commit decision.
read_ql_user_commit_state() {
    python3 - "$QL_USER_COMMIT_STATE_FILE" <<'PY_QL_STATE'
import json, os, re, sys
from pathlib import Path
p = Path(sys.argv[1])
if not os.path.lexists(p):
    print("absent\t0\t")
    raise SystemExit(0)
if os.path.islink(p) or not os.path.isfile(p):
    sys.exit(f"❌ Invalid Quick Look user commit state path {p}")
try:
    obj = json.loads(p.read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"❌ Corrupt Quick Look user commit state {p}: {exc}")
if not isinstance(obj, dict):
    sys.exit(f"❌ Malformed Quick Look user commit state {p}")
seq = obj.get("commit_seq")
if type(seq) is not int or seq < 0:
    sys.exit(f"❌ Invalid commit_seq in Quick Look user commit state {p}: {seq!r}")
epoch = obj.get("epoch")
if epoch is None:
    epoch = ""
if not isinstance(epoch, str) or (epoch and not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", epoch)):
    sys.exit(f"❌ Invalid epoch in Quick Look user commit state {p}: {epoch!r}")
print(f"present\t{seq}\t{epoch}")
PY_QL_STATE
}

read_ql_user_commit_seq() {
    local st="" seq="" ep=""
    IFS=$'\t' read -r st seq ep < <(read_ql_user_commit_state) || return 1
    printf '%s\n' "$seq"
}

ensure_ql_user_commit_state_initialized() {
    local state_dir
    state_dir=$(/usr/bin/dirname "$QL_USER_COMMIT_STATE_FILE")
    if [ -L "$state_dir" ]; then
        echo "❌ Refusing symlinked Quick Look commit state directory: $state_dir" >&2
        return 1
    fi
    (umask 077 && mkdir -p "$state_dir")
    if [ -L "$state_dir" ] || [ ! -d "$state_dir" ]; then
        echo "❌ Refusing unsafe Quick Look commit state directory: $state_dir" >&2
        return 1
    fi
    python3 - "$QL_USER_COMMIT_STATE_FILE" <<'PY_QL_INIT'
import json, os, re, secrets, sys, tempfile
from pathlib import Path
p = Path(sys.argv[1])
cur_seq = 0
epoch = ""
last_target = ""
last_writer = "dev"
last_tx_id = ""
pending = None
need_write = False
if os.path.lexists(p):
    if os.path.islink(p) or not os.path.isfile(p):
        sys.exit(f"❌ Invalid Quick Look user commit state path {p}")
    obj = json.loads(p.read_text(encoding="utf-8"))
    if not isinstance(obj, dict) or type(obj.get("commit_seq")) is not int or obj["commit_seq"] < 0:
        sys.exit(f"❌ Corrupt Quick Look user commit state {p}")
    cur_seq = obj["commit_seq"]
    ep = obj.get("epoch") or ""
    if not isinstance(ep, str) or (ep and not re.fullmatch(r"[A-Za-z0-9_-]{8,128}", ep)):
        sys.exit(f"❌ Invalid epoch in Quick Look user commit state {p}")
    epoch = ep
    last_target = obj.get("last_target") if isinstance(obj.get("last_target"), str) else ""
    last_writer = obj.get("last_writer") if isinstance(obj.get("last_writer"), str) else "dev"
    last_tx_id = obj.get("last_tx_id") if isinstance(obj.get("last_tx_id"), str) else ""
    pending = obj.get("pending_commit")
    if not epoch:
        epoch = secrets.token_hex(16)
        need_write = True
else:
    epoch = secrets.token_hex(16)
    need_write = True
if need_write:
    payload = {
        "schema_version": 2,
        "epoch": epoch,
        "commit_seq": cur_seq,
        "last_target": last_target,
        "last_writer": last_writer,
        "last_tx_id": last_tx_id,
        "pending_commit": pending,
    }
    fd, tmp = tempfile.mkstemp(prefix=".ql-commit.", suffix=".tmp", dir=str(p.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, p)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _dfd = os.open(str(p.parent), os.O_RDONLY)
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)
    if json.loads(p.read_text(encoding="utf-8")) != payload:
        sys.exit("❌ Quick Look user commit state readback mismatch")
print(f"{cur_seq}\t{epoch}")
PY_QL_INIT
}

record_ql_user_pending_commit() {
    local tx_id="$1"
    local committed_target="$2"
    local committed_txn_file="$3"
    local base_seq="$4"
    local base_epoch="$5"
    local owner_uid="$6"
    if [ "${FLUX_TEST_FAIL_PENDING_COMMIT:-0}" = "1" ]; then
        return 1
    fi
    python3 - "$QL_USER_COMMIT_STATE_FILE" "$tx_id" "$committed_target" "$committed_txn_file" "$base_seq" "$base_epoch" "$owner_uid" <<'PY_QL_PC'
import json, os, sys, tempfile
from pathlib import Path
p = Path(sys.argv[1])
tx_id, target, txn_f, base_seq_raw, base_epoch, uid = sys.argv[2:8]
if os.path.islink(p) or not os.path.isfile(p):
    sys.exit(f"❌ Invalid Quick Look user commit state path {p}")
obj = json.loads(p.read_text(encoding="utf-8"))
if not isinstance(obj, dict) or type(obj.get("commit_seq")) is not int or obj["commit_seq"] < 0:
    sys.exit(f"❌ Corrupt Quick Look user commit state {p}")
epoch = obj.get("epoch") or ""
if not epoch or (base_epoch and epoch != base_epoch):
    sys.exit(f"❌ Missing or mismatched epoch in Quick Look user commit state {p}")
payload = {
    "schema_version": 2,
    "epoch": epoch,
    "commit_seq": obj["commit_seq"],
    "last_target": obj.get("last_target") if isinstance(obj.get("last_target"), str) else "",
    "last_writer": obj.get("last_writer") if isinstance(obj.get("last_writer"), str) else "dev",
    "last_tx_id": obj.get("last_tx_id") if isinstance(obj.get("last_tx_id"), str) else "",
    "pending_commit": {
        "tx_id": tx_id,
        "target": target,
        "txn_file": txn_f,
        "writer": "dev",
        "user_uid": str(uid),
        "base_commit_seq": int(base_seq_raw) if base_seq_raw.isdigit() else 0,
        "base_commit_epoch": epoch,
    },
}
fd, tmp = tempfile.mkstemp(prefix=".ql-commit.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
if json.loads(p.read_text(encoding="utf-8")) != payload:
    sys.exit("❌ Quick Look pending commit readback mismatch")
PY_QL_PC
}

clear_ql_user_pending_commit() {
    local tx_id="$1"
    python3 - "$QL_USER_COMMIT_STATE_FILE" "$tx_id" <<'PY_QL_CLR' 2>/dev/null || true
import json, os, sys, tempfile
from pathlib import Path
p = Path(sys.argv[1])
tx_id = sys.argv[2]
if os.path.islink(p) or not os.path.isfile(p):
    raise SystemExit(0)
obj = json.loads(p.read_text(encoding="utf-8"))
if not isinstance(obj, dict):
    raise SystemExit(1)
pc = obj.get("pending_commit")
if not isinstance(pc, dict):
    raise SystemExit(0)
if tx_id and pc.get("tx_id") != tx_id:
    raise SystemExit(0)
obj["pending_commit"] = None
fd, tmp = tempfile.mkstemp(prefix=".ql-commit.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(obj, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
PY_QL_CLR
}

reconcile_ql_user_pending_commit() {
    local cur_uid
    cur_uid=$(id -u)
    python3 - "$QL_USER_COMMIT_STATE_FILE" "$cur_uid" <<'PY_QL_REC_PC'
import json, os, secrets, sys, tempfile
from pathlib import Path
p = Path(sys.argv[1])
cur_uid = sys.argv[2]
def _targets_equivalent(a: str, b: str) -> bool:
    if a == b:
        return True
    if os.path.basename(a) != os.path.basename(b):
        return False
    ap = os.path.realpath(os.path.dirname(a))
    bp = os.path.realpath(os.path.dirname(b))
    if not ap or ap != bp:
        return False
    try:
        ast = os.lstat(ap)
        bst = os.lstat(bp)
        return (ast.st_dev, ast.st_ino) == (bst.st_dev, bst.st_ino)
    except OSError:
        return False

if not os.path.lexists(p):
    raise SystemExit(0)
if os.path.islink(p) or not os.path.isfile(p):
    sys.exit(f"❌ Invalid Quick Look user commit state path {p}")
obj = json.loads(p.read_text(encoding="utf-8"))
if not isinstance(obj, dict) or type(obj.get("commit_seq")) is not int or obj["commit_seq"] < 0:
    sys.exit(f"❌ Corrupt Quick Look user commit state {p}")
pc = obj.get("pending_commit")
if pc is None:
    raise SystemExit(0)
if not isinstance(pc, dict):
    sys.exit(f"❌ Malformed pending_commit in {p}")
pc_tx = pc.get("tx_id")
pc_target = pc.get("target")
pc_txn_file = pc.get("txn_file")
pc_bseq = pc.get("base_commit_seq")
pc_bepoch = pc.get("base_commit_epoch") if isinstance(pc.get("base_commit_epoch"), str) else ""
pc_uid = pc.get("user_uid")
pc_writer = pc.get("writer") if isinstance(pc.get("writer"), str) else "dev"
if (
    not isinstance(pc_tx, str) or not pc_tx
    or not isinstance(pc_target, str) or not pc_target
    or not isinstance(pc_txn_file, str) or not pc_txn_file
    or type(pc_bseq) is not int or pc_bseq < 0
):
    sys.exit(f"❌ Malformed pending_commit fields in {p}")
if isinstance(pc_uid, str) and pc_uid and pc_uid != cur_uid:
    sys.exit(f"❌ Pending commit in {p} belongs to uid={pc_uid} (current uid={cur_uid}); refusing reconciliation.")
if os.path.islink(pc_txn_file) or not os.path.isfile(pc_txn_file):
    sys.exit(f"❌ Pending commit destination journal {pc_txn_file} is missing or invalid; refusing to admit rollback until reconciled.")
try:
    tf_st = os.lstat(pc_txn_file)
    trec = json.loads(Path(pc_txn_file).read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"❌ Corrupt pending commit journal {pc_txn_file}: {exc}")
# B28-01 & B28-02: Require explicit phase and matching tx_id, target (or canonical equivalent
# parent+basename), owner/uid, base commit sequence, and base commit epoch before clearing or
# advancing pending_commit; preserve pending_commit on any missing field or contradiction!
if not isinstance(trec, dict) or not isinstance(trec.get("target"), str) or not trec["target"] or not _targets_equivalent(trec["target"], pc_target):
    sys.exit(f"❌ Pending commit journal {pc_txn_file} target mismatch.")
t_phase = trec.get("phase")
if not isinstance(t_phase, str) or t_phase not in ("committed", "install", "rollback"):
    sys.exit(f"❌ Missing or invalid phase {t_phase!r} in pending commit journal {pc_txn_file}.")
t_tx = trec.get("tx_id")
if not isinstance(t_tx, str) or not t_tx or t_tx != pc_tx:
    sys.exit(f"❌ Missing or mismatched tx_id {t_tx!r} in pending commit journal {pc_txn_file} (expected {pc_tx!r}).")
t_uid_raw = trec["user_uid"] if "user_uid" in trec else (trec["uid"] if "uid" in trec else None)
if t_uid_raw is not None:
    if isinstance(t_uid_raw, bool) or not isinstance(t_uid_raw, (str, int)) or not str(t_uid_raw).isdigit():
        sys.exit(f"❌ Malformed owner uid {t_uid_raw!r} in pending commit journal {pc_txn_file}.")
    t_uid_str = str(t_uid_raw)
    if t_uid_str != cur_uid or (isinstance(pc_uid, str) and pc_uid and t_uid_str != pc_uid):
        sys.exit(f"❌ Owner uid mismatch ({t_uid_str} != {cur_uid}) in pending commit journal {pc_txn_file}.")
elif str(tf_st.st_uid) != cur_uid:
    sys.exit(f"❌ Pending commit journal {pc_txn_file} disk owner uid={tf_st.st_uid} != {cur_uid}.")
t_bseq = trec.get("ql_base_commit_seq")
if type(t_bseq) is not int or t_bseq != pc_bseq:
    sys.exit(f"❌ Missing or mismatched ql_base_commit_seq {t_bseq!r} in pending commit journal {pc_txn_file} (expected {pc_bseq}).")
t_bepoch = trec.get("ql_base_commit_epoch") if isinstance(trec.get("ql_base_commit_epoch"), str) else ""
if pc_bepoch and t_bepoch != pc_bepoch:
    sys.exit(f"❌ Missing or mismatched ql_base_commit_epoch {t_bepoch!r} in pending commit journal {pc_txn_file} (expected {pc_bepoch!r}).")
live_epoch = obj.get("epoch") if isinstance(obj.get("epoch"), str) else ""
next_seq = obj["commit_seq"]
next_target = obj.get("last_target") if isinstance(obj.get("last_target"), str) else ""
next_writer = obj.get("last_writer") if isinstance(obj.get("last_writer"), str) else "dev"
next_tx_id = obj.get("last_tx_id") if isinstance(obj.get("last_tx_id"), str) else ""
epoch_matches = True
if live_epoch and pc_bepoch and pc_bepoch != live_epoch:
    epoch_matches = False
if live_epoch and t_bepoch and t_bepoch != live_epoch:
    epoch_matches = False
if t_phase == "committed":
    if not epoch_matches:
        sys.stderr.write(f"ℹ️  Cleared cross-epoch pending Quick Look commit ({pc_tx}) for {pc_target} without advancing live epoch {live_epoch}.\n")
    elif next_seq < pc_bseq:
        # B25-06: Counter regressed below recorded commit base; rebuild on a fresh epoch at >= base + 1!
        live_epoch = secrets.token_hex(16)
        next_seq = pc_bseq + 1
        next_target = pc_target
        next_writer = pc_writer
        next_tx_id = pc_tx
        sys.stderr.write(f"ℹ️  Rebuilt regressed Quick Look coordination state from pending commit ({pc_tx}) on fresh epoch {live_epoch} (commit_seq={next_seq}).\n")
    elif next_seq == pc_bseq and next_tx_id != pc_tx:
        next_seq = pc_bseq + 1
        next_target = pc_target
        next_writer = pc_writer
        next_tx_id = pc_tx
        sys.stderr.write(f"ℹ️  Reconciled pending user-wide Quick Look commit ({pc_tx}) from {pc_target} (commit_seq={next_seq}).\n")
    else:
        sys.stderr.write(f"ℹ️  Cleared already-counted pending Quick Look commit ({pc_tx}) for {pc_target} (commit_seq={next_seq}; preserved newer writer metadata).\n")
elif t_phase in ("install", "rollback"):
    sys.stderr.write(f"ℹ️  Cleared uncommitted user-wide pending commit ({pc_tx}) for {pc_target} (phase={t_phase}).\n")
else:
    sys.exit(f"❌ Unrecognized phase {t_phase!r} in pending commit journal {pc_txn_file}.")
payload = {
    "schema_version": 2,
    "epoch": live_epoch,
    "commit_seq": next_seq,
    "last_target": next_target,
    "last_writer": next_writer,
    "last_tx_id": next_tx_id,
    "pending_commit": None,
}
fd, tmp = tempfile.mkstemp(prefix=".ql-commit.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
if json.loads(p.read_text(encoding="utf-8")) != payload:
    sys.exit("❌ Reconciled Quick Look user commit state readback mismatch")
PY_QL_REC_PC
}

advance_ql_user_commit_seq() {
    local committed_target="$1"
    local min_seq="${2:-}"
    local tx_id="${3:-}"
    local expected_epoch="${4:-}"
    if [ "${FLUX_TEST_FAIL_ADVANCE_COMMIT_SEQ:-0}" = "1" ]; then
        return 1
    fi
    local state_dir
    state_dir=$(/usr/bin/dirname "$QL_USER_COMMIT_STATE_FILE")
    (umask 077 && mkdir -p "$state_dir")
    python3 - "$QL_USER_COMMIT_STATE_FILE" "$committed_target" "$min_seq" "$tx_id" "$expected_epoch" <<'PY_QL_ADV'
import json, os, secrets, sys, tempfile
from pathlib import Path
p = Path(sys.argv[1])
target, min_seq_raw, tx_id, exp_epoch = sys.argv[2:6]
state_existed = os.path.lexists(p)
cur = 0
epoch = ""
last_target = ""
last_writer = "dev"
last_tx = ""
existing_pc = None
if state_existed:
    if os.path.islink(p) or not os.path.isfile(p):
        sys.exit(f"❌ Invalid Quick Look user commit state path {p}")
    obj = json.loads(p.read_text(encoding="utf-8"))
    if not isinstance(obj, dict) or type(obj.get("commit_seq")) is not int or obj["commit_seq"] < 0:
        sys.exit(f"❌ Corrupt Quick Look user commit state {p}")
    cur = obj["commit_seq"]
    epoch = obj.get("epoch") if isinstance(obj.get("epoch"), str) else ""
    last_target = obj.get("last_target") if isinstance(obj.get("last_target"), str) else ""
    last_writer = obj.get("last_writer") if isinstance(obj.get("last_writer"), str) else "dev"
    last_tx = obj.get("last_tx_id") if isinstance(obj.get("last_tx_id"), str) else ""
    if isinstance(obj.get("pending_commit"), dict):
        existing_pc = obj["pending_commit"]
# B24-04: Never advance an unrelated live epoch on prior-epoch replay!
if exp_epoch and epoch and epoch != exp_epoch:
    sys.stderr.write(f"ℹ️  Skipped advancing live Quick Look epoch {epoch} for prior-epoch journal ({exp_epoch}; target={target}).\n")
    raise SystemExit(0)
has_min = min_seq_raw.isdigit()
min_int = int(min_seq_raw) if has_min else 0
absent_or_regressed = (not state_existed and (bool(exp_epoch) or (has_min and min_int > 0))) or (state_existed and has_min and cur < min_int)
if absent_or_regressed:
    # B25-06: When coordination state was deleted or regressed below the recorded commit base,
    # NEVER resurrect the uncertain prior epoch or drop below base + 1; rebuild on a fresh epoch!
    epoch = secrets.token_hex(16)
    next_seq = max(cur, min_int) + 1
    next_target = target
    next_writer = "dev"
    next_tx = tx_id or last_tx
    sys.stderr.write(f"ℹ️  Rebuilt absent/regressed Quick Look coordination state on fresh epoch {epoch} (commit_seq={next_seq}).\n")
else:
    if not epoch:
        epoch = secrets.token_hex(16)
    already_counted = bool(tx_id and last_tx == tx_id) or (has_min and cur > min_int)
    next_seq = cur if already_counted else (max(cur, min_int) + 1)
    next_target = last_target if already_counted else target
    next_writer = last_writer if already_counted else "dev"
    next_tx = last_tx if already_counted else (tx_id or last_tx)
next_pc = existing_pc
if isinstance(next_pc, dict):
    pc_tx = next_pc.get("tx_id") if isinstance(next_pc.get("tx_id"), str) else ""
    if not tx_id or not pc_tx or pc_tx == tx_id:
        next_pc = None
payload = {
    "schema_version": 2,
    "epoch": epoch,
    "commit_seq": next_seq,
    "last_target": next_target,
    "last_writer": next_writer,
    "last_tx_id": next_tx,
    "pending_commit": next_pc,
}
fd, tmp = tempfile.mkstemp(prefix=".ql-commit.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
rb = json.loads(p.read_text(encoding="utf-8"))
if rb != payload:
    sys.exit("❌ Quick Look user commit state readback mismatch")
PY_QL_ADV
}

ql_rollback_superseded_by_later_commit() {
    local base_seq="${1:-}"
    local base_epoch="${2:-}"
    [ -n "$base_seq" ] || [ -n "$base_epoch" ] || return 1
    # B24-01: Reconcile any cross-directory pending_commit under the user lock BEFORE admitting rollback.
    if ! reconcile_ql_user_pending_commit; then
        echo "⚠️  Could not reconcile pending Quick Look commit state before rollback; preserving pending rollback without blind writes." >&2
        return 2
    fi
    local live_presence="" live_seq="" live_epoch=""
    if ! IFS=$'\t' read -r live_presence live_seq live_epoch < <(read_ql_user_commit_state); then
        return 2
    fi
    if [ -n "$base_epoch" ]; then
        if [ "$live_presence" != "present" ] || [ -z "$live_epoch" ] || [ "$live_epoch" != "$base_epoch" ]; then
            echo "⚠️  Quick Look commit coordination epoch mismatch or reset (journal epoch=$base_epoch, live=$live_presence/${live_epoch:-absent}); preserving pending rollback without blind writes." >&2
            return 2
        fi
    elif [ -n "$base_seq" ] && [ "$base_seq" -gt 0 ] 2>/dev/null && [ "$live_presence" != "present" ]; then
        echo "⚠️  Quick Look commit coordination state missing while journal expects base_seq=$base_seq; preserving pending rollback without blind writes." >&2
        return 2
    fi
    if [ -n "$base_seq" ]; then
        if [ "$live_seq" -lt "$base_seq" ] 2>/dev/null; then
            echo "⚠️  Quick Look commit_seq regressed ($live_seq < $base_seq); preserving pending rollback without blind writes." >&2
            return 2
        fi
        if [ "$live_seq" -gt "$base_seq" ] 2>/dev/null; then
            echo "ℹ️  Quick Look preferences/election rollback for $TARGET_APP superseded by a later committed installation (commit_seq $live_seq > $base_seq); preserving later committed values." >&2
            return 0
        fi
    fi
    return 1
}

# B23-02: Quarantine-and-verify bundle deletion helper for dev installer.
# Moves candidate via RENAME_EXCL into a private exclusively created quarantine directory inside
# expected_parent, re-verifies BOTH quarantine parent and moved bundle dev:ino BEFORE deletion!
# Exit codes: 0 = absent or verified+removed, 2 = identity/parent mismatch (preserved!), 3 = rm failed.
remove_verified_bundle_quarantined() {
    local bundle_path="$1"
    local expected_id="${2:-}"
    local expected_parent="${3:-}"
    local expected_parent_id="${4:-}"
    [ -n "$bundle_path" ] || return 0
    if [ -n "${FLUX_TEST_ROLLBACK_DELETE_READY_FILE:-}" ]; then
        # R45 F-02: Constrain writable test-barrier hook destinations to non-symlink fresh files
        # strictly inside the active test fixture's own root (never raw /tmp, /var/folders,
        # sibling temp directories, or system directories) via O_CREAT|O_EXCL|O_NOFOLLOW.
        python3 - "$FLUX_TEST_ROLLBACK_DELETE_READY_FILE" "${APP_DIR:-}" "${expected_parent:-}" "${HOME:-}" "${TMPDIR:-/tmp}" <<'PY_WRITE_READY_DEV' || true
import os, sys
p, app_dir, exp_parent, home_dir, tmp_dir = sys.argv[1:6]
parent = os.path.dirname(os.path.abspath(p))
if not os.path.isdir(parent) or os.path.islink(parent):
    raise SystemExit(1)
real_parent = os.path.realpath(parent)
temp_bases = []
for tb in ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", tmp_dir):
    if tb and os.path.isdir(tb):
        temp_bases.append(os.path.realpath(tb))
def _is_strictly_under_temp(path_real: str) -> bool:
    for tb in temp_bases:
        if path_real.startswith(tb + os.sep):
            rel = path_real[len(tb) + 1:]
            # For /var/folders, macOS TMPDIR is /private/var/folders/<xx>/<yy>/T, so require a subdir beneath TMPDIR or >=4 components
            if tb in ("/var/folders", "/private/var/folders"):
                if len([c for c in rel.split(os.sep) if c]) >= 4:
                    return True
            elif rel and os.sep not in rel or len([c for c in rel.split(os.sep) if c]) >= 1:
                return True
    return False
allowed_real = []
if exp_parent and os.path.isdir(exp_parent):
    allowed_real.append(os.path.realpath(exp_parent))
if app_dir and os.path.isdir(app_dir):
    real_app = os.path.realpath(app_dir)
    if real_app not in ("/Applications", "/System/Applications"):
        allowed_real.append(real_app)
        app_parent = os.path.dirname(real_app)
        if _is_strictly_under_temp(app_parent):
            allowed_real.append(app_parent)
if home_dir and os.path.isdir(home_dir):
    real_home = os.path.realpath(home_dir)
    if _is_strictly_under_temp(real_home):
        allowed_real.append(real_home)
if not allowed_real or not any(real_parent == ar or real_parent.startswith(ar + os.sep) for ar in allowed_real):
    raise SystemExit(1)
flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(p, flags, 0o600)
try:
    os.write(fd, b"ready\n")
finally:
    os.close(fd)
PY_WRITE_READY_DEV
    fi
    if [ -n "${FLUX_TEST_ROLLBACK_DELETE_RELEASE_FILE:-}" ]; then
        python3 - "$FLUX_TEST_ROLLBACK_DELETE_RELEASE_FILE" <<'PY_WAIT_DEL'
import os, sys, time
f = sys.argv[1]
dl = time.monotonic() + 10.0
while time.monotonic() < dl and not os.path.exists(f):
    time.sleep(0.02)
PY_WAIT_DEL
    fi
    if [ ! -e "$bundle_path" ] && [ ! -L "$bundle_path" ]; then
        return 0
    fi
    if [ -z "$expected_id" ]; then
        echo "❌ Refusing quarantined removal of $bundle_path: missing expected bundle identity; preserving untouched." >&2
        return 2
    fi
    local parent_dir
    parent_dir=$(/usr/bin/dirname "$bundle_path")
    local base_name
    base_name=$(/usr/bin/basename "$bundle_path")
    [ -n "$expected_parent" ] || expected_parent="$parent_dir"
    # B27-01: Perform parent verification, quarantine move, identity verification, bundle deletion,
    # rollback-on-delete-failure, and empty-quarantine rmdir ENTIRELY inside Python using the exact
    # argv strings (never splitting paths on tabs/LF in Bash and never running `rm -rf "$q_path"`!).
    local q_rc=0
    python3 - "$bundle_path" "$expected_id" "$parent_dir" "$expected_parent" "$expected_parent_id" "$base_name" "$QUARANTINE_JOURNAL_FILE" <<'PY_Q_REMOVE' || q_rc=$?
import ctypes, json, os, shutil, signal, subprocess, sys, tempfile

bpath, exp_id, pdir, exp_pdir, exp_pid, base_name, qjournal = sys.argv[1:8]
if os.path.islink(pdir) or not os.path.isdir(pdir):
    raise SystemExit(2)
if os.path.realpath(pdir) != os.path.realpath(exp_pdir):
    raise SystemExit(2)
pst = os.lstat(pdir)
if pst.st_uid != os.getuid() or (exp_pid and f"{pst.st_dev}:{pst.st_ino}" != exp_pid):
    raise SystemExit(2)
if not os.path.lexists(bpath):
    raise SystemExit(0)
if os.path.islink(bpath) or not os.path.isdir(bpath):
    raise SystemExit(2)
bst = os.lstat(bpath)
if f"{bst.st_dev}:{bst.st_ino}" != exp_id:
    raise SystemExit(2)

qdir = tempfile.mkdtemp(prefix=".flux-quarantine.", dir=pdir)
os.chmod(qdir, 0o700)
qst = os.lstat(qdir)
qid = f"{qst.st_dev}:{qst.st_ino}"
qtgt = os.path.join(qdir, base_name)

# B28-03: Persist quarantine directory, its identity, and the moved bundle identity BEFORE
# moving the bundle so an interruption after the rename resumes verified removal cleanly!
def _write_qjournal() -> None:
    payload = {
        "schema_version": 1,
        "quarantine_dir": qdir,
        "quarantine_dir_id": qid,
        "target_name": base_name,
        "expected_bundle_id": exp_id,
        "parent_dir": pdir,
        "parent_dir_id": f"{pst.st_dev}:{pst.st_ino}",
        "user_uid": str(os.getuid()),
    }
    fd, tmp = tempfile.mkstemp(prefix=".qjournal.", suffix=".tmp", dir=os.path.dirname(qjournal))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, qjournal)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _dfd = os.open(os.path.dirname(qjournal), os.O_RDONLY)
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)

try:
    _write_qjournal()
except OSError:
    try:
        os.rmdir(qdir)
    except OSError:
        pass
    raise SystemExit(3)

libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int

if libc.renameatx_np(-2, os.fsencode(bpath), -2, os.fsencode(qtgt), 0x00000004) != 0:
    try:
        os.rmdir(qdir)
        os.unlink(qjournal)
    except OSError:
        pass
    raise SystemExit(2)

if os.environ.get("FLUX_TEST_KILL_AFTER_QUARANTINE_MOVE") == "1":
    os.kill(os.getppid(), signal.SIGKILL)
    os.kill(os.getpid(), signal.SIGKILL)

qst2 = os.lstat(qdir)
tst2 = os.lstat(qtgt)
if (
    os.path.islink(qdir) or not os.path.isdir(qdir) or qst2.st_uid != os.getuid()
    or f"{qst2.st_dev}:{qst2.st_ino}" != qid
    or os.path.islink(qtgt) or not os.path.isdir(qtgt)
    or f"{tst2.st_dev}:{tst2.st_ino}" != exp_id
):
    if libc.renameatx_np(-2, os.fsencode(qtgt), -2, os.fsencode(bpath), 0x00000004) == 0:
        try:
            os.rmdir(qdir)
            os.unlink(qjournal)
        except OSError:
            pass
    raise SystemExit(2)

rm_cmd = os.environ.get("FLUX_TEST_QUARANTINE_RM_BIN", "").strip() or "rm"
try:
    res = subprocess.run([rm_cmd, "-rf", "--", qtgt])
    if res.returncode != 0:
        raise OSError(f"rm failed rc={res.returncode}")
except BaseException:
    if libc.renameatx_np(-2, os.fsencode(qtgt), -2, os.fsencode(bpath), 0x00000004) == 0:
        try:
            os.rmdir(qdir)
            os.unlink(qjournal)
        except OSError:
            pass
    raise SystemExit(3)

# B28-03: Remove ONLY the verified empty quarantine container (NEVER recursive rm on qdir!),
# retiring qjournal ONLY once qdir is confirmed absent!
try:
    qst3 = os.lstat(qdir)
    if not os.path.islink(qdir) and os.path.isdir(qdir) and qst3.st_uid == os.getuid() and f"{qst3.st_dev}:{qst3.st_ino}" == qid:
        os.rmdir(qdir)
        os.unlink(qjournal)
        raise SystemExit(0)
except OSError:
    raise SystemExit(2)
raise SystemExit(2)
PY_Q_REMOVE
    if [ "$q_rc" -eq 2 ]; then
        echo "❌ Refusing removal of $bundle_path: quarantined identity/parent verification failed (rc=$q_rc, expected $expected_id); preserving untouched." >&2
        return 2
    elif [ "$q_rc" -ne 0 ]; then
        return "$q_rc"
    fi
    return 0
}

# B28-03: Resume any interrupted quarantined bundle removal recorded in $QUARANTINE_JOURNAL_FILE
# BEFORE transaction/staging cleanup so a crash after quarantine rename never orphans the bundle!
reconcile_pending_quarantine_cleanup() {
    if [ ! -e "$QUARANTINE_JOURNAL_FILE" ] && [ ! -L "$QUARANTINE_JOURNAL_FILE" ]; then
        return 0
    fi
    if [ -L "$QUARANTINE_JOURNAL_FILE" ] || [ ! -f "$QUARANTINE_JOURNAL_FILE" ]; then
        echo "❌ Invalid quarantine cleanup journal $QUARANTINE_JOURNAL_FILE; resolve manually." >&2
        return 1
    fi
    python3 - "$QUARANTINE_JOURNAL_FILE" "$APP_DIR" <<'PY_Q_RECONCILE'
import json, os, shutil, sys
from pathlib import Path

jpath, app_dir = Path(sys.argv[1]), sys.argv[2]
try:
    rec = json.loads(jpath.read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"❌ Corrupt quarantine cleanup journal {jpath}: {exc}")
if not isinstance(rec, dict):
    sys.exit(f"❌ Malformed quarantine cleanup journal {jpath}")
for key in ("quarantine_dir", "quarantine_dir_id", "target_name", "expected_bundle_id", "parent_dir", "user_uid"):
    if not isinstance(rec.get(key), str) or not rec[key]:
        sys.exit(f"❌ Malformed quarantine cleanup journal {jpath} (missing {key})")
cur_uid = str(os.getuid())
if rec["user_uid"] != cur_uid:
    sys.exit(f"❌ Quarantine journal {jpath} belongs to uid={rec['user_uid']} (current uid={cur_uid}); preserving untouched.")
qdir = rec["quarantine_dir"]
qid = rec["quarantine_dir_id"]
tname = rec["target_name"]
bid = rec["expected_bundle_id"]
pdir = rec["parent_dir"]
pid = rec.get("parent_dir_id") if isinstance(rec.get("parent_dir_id"), str) else ""
if tname in (".", "..") or "/" in tname:
    sys.exit(f"❌ Invalid target_name {tname!r} in quarantine journal {jpath}")
if not os.path.basename(qdir).startswith((".flux-quarantine.", ".flux-uninstall.")):
    sys.exit(f"❌ Unexpected quarantine directory prefix in {jpath}: {qdir}")
if not os.path.lexists(qdir):
    os.unlink(jpath)
    raise SystemExit(0)
qst = os.lstat(qdir)
if os.path.islink(qdir) or not os.path.isdir(qdir) or qst.st_uid != os.getuid() or f"{qst.st_dev}:{qst.st_ino}" != qid:
    sys.exit(f"❌ Quarantine directory {qdir} failed identity/ownership verification; retaining {jpath} untouched.")
qp_real = os.path.realpath(os.path.dirname(qdir))
p_real = os.path.realpath(pdir)
app_real = os.path.realpath(app_dir)
if not qp_real or qp_real != p_real or not (qp_real == app_real or qp_real.startswith(app_real + "/")):
    sys.exit(f"❌ Quarantine parent mismatch for {qdir}; retaining {jpath} untouched.")
if pid:
    pst = os.lstat(qp_real)
    if f"{pst.st_dev}:{pst.st_ino}" != pid:
        sys.exit(f"❌ Quarantine parent identity mismatch for {qdir}; retaining {jpath} untouched.")
entries = os.listdir(qdir)
for name in entries:
    if name != tname:
        sys.exit(f"❌ Unexpected foreign entry {name!r} inside quarantine directory {qdir}; retaining {qdir} and {jpath} untouched.")
    full = os.path.join(qdir, name)
    est = os.lstat(full)
    if os.path.islink(full) or not os.path.isdir(full) or f"{est.st_dev}:{est.st_ino}" != bid:
        sys.exit(f"❌ Quarantined bundle {full} identity mismatch (expected {bid}); retaining {qdir} and {jpath} untouched.")
if entries:
    full = os.path.join(qdir, tname)
    shutil.rmtree(full, ignore_errors=False)
    if os.path.lexists(full):
        sys.exit(f"❌ Verified quarantined bundle {full} remained after removal; retaining {jpath}.")
os.rmdir(qdir)
os.unlink(jpath)
sys.stderr.write(f"ℹ️  Resumed and completed verified quarantined bundle removal for {qdir}.\n")
PY_Q_RECONCILE
}

# B22-01 & B22-11: Single ownership/identity/contents-verified dev staging cleanup helper
# used across restart recovery, live success, and EXIT cleanup.
# Exit codes: 0 = absent or verified+removed, 2 = identity/ownership/foreign-entry mismatch, 3 = removal failed.
cleanup_verified_dev_stage_dir() {
    local sdir="$1"
    local sdir_id="${2:-}"
    local owner_uid="${3:-}"
    local staged_id="${4:-}"
    local bak_id="${5:-}"
    local allow_prev_backup="${6:-0}"
    [ -n "$sdir" ] || return 0
    if [ ! -e "$sdir" ] && [ ! -L "$sdir" ]; then
        return 0
    fi
    python3 - "$sdir" "$sdir_id" "$TARGET_APP" "$owner_uid" "$staged_id" "$bak_id" "$allow_prev_backup" <<'PY_DEV_STAGE_CLEAN'
import fcntl, os, re, shutil, stat, sys
stage_dir, stage_dir_id, target_app, owner_uid_str, staged_id, bak_id, allow_prev = sys.argv[1:8]
allow_previous_backup = (allow_prev == "1")
if not stage_dir or not os.path.lexists(stage_dir):
    raise SystemExit(0)
try:
    st = os.lstat(stage_dir)
except OSError as exc:
    sys.stderr.write(f"⚠️  Could not inspect staging directory {stage_dir} ({exc}); retaining untouched.\n")
    raise SystemExit(3)
if os.path.islink(stage_dir) or not os.path.isdir(stage_dir):
    sys.stderr.write(f"⚠️  Staging path {stage_dir} is not a private directory; retaining untouched.\n")
    raise SystemExit(4)
if os.path.realpath(os.path.dirname(os.path.abspath(stage_dir))) != os.path.realpath(os.path.dirname(os.path.abspath(target_app))):
    sys.stderr.write(f"⚠️  Staging directory {stage_dir} lies outside target parent; retaining untouched.\n")
    raise SystemExit(4)
if not os.path.basename(stage_dir).startswith(".flux-dev-install."):
    sys.stderr.write(f"⚠️  Staging directory {stage_dir} has unexpected prefix; retaining untouched.\n")
    raise SystemExit(4)
if stage_dir_id and f"{st.st_dev}:{st.st_ino}" != stage_dir_id:
    sys.stderr.write(
        f"⚠️  Staging directory {stage_dir} changed identity ({st.st_dev}:{st.st_ino} != {stage_dir_id}); retaining replacement untouched.\n"
    )
    raise SystemExit(4)
cur_uid = os.getuid()
if st.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != st.st_uid):
    sys.stderr.write(f"⚠️  Staging directory {stage_dir} ownership mismatch (uid={st.st_uid}); retaining untouched.\n")
    raise SystemExit(4)
def dev_ino(p: str) -> str:
    try:
        s = os.lstat(p)
        return f"{s.st_dev}:{s.st_ino}"
    except OSError:
        return ""
known_files = {
    "FluxMarkdown.app",
    "ql-prefs-snapshot.json",
    "ql-prefs-written",
    "ql-prefs-written.tmp",
    "ql-prefs-written.ckpt.tmp",
    "ql-election-snapshot.json",
    "ql-election-written.json",
    "ql-election-written.json.tmp",
    "ql-election-written.json.retire.tmp",
    "rollback-target.app",
    "rollback-recovered.app",
    "open-register.out",
    "register-only.ack",
    "lsregister.out",
    "qlmanage.out",
    "qlmanage-cache.out",
    "pluginkit-use.out",
    "rereg-ls.out",
    "rereg-pk.out",
    "default-md-roles.out",
    "default-md-roles.err",
    "default-md-state.out",
    "default-md-state.err",
    "editor-state-before.json",
    "superseded-live-roles.json",
    "editor-reconcile.out",
    "editor-reconcile.err",
}
lock_files = {
    "editor-state-before.json.lock",
    "superseded-live-roles.json.lock",
}
if allow_previous_backup and bak_id:
    known_files.add("previous.app")
try:
    entries = os.listdir(stage_dir)
except OSError as exc:
    sys.stderr.write(f"⚠️  Could not list staging directory {stage_dir} ({exc}); retaining untouched.\n")
    raise SystemExit(3)
for name in entries:
    full = os.path.join(stage_dir, name)
    if name == "FluxMarkdown.app":
        if os.path.islink(full) or (staged_id and dev_ino(full) != staged_id):
            sys.stderr.write(f"⚠️  Staging bundle {full} does not match recorded staged_id ({staged_id}); retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
    elif name == "previous.app":
        # B23-06: Permit previous.app ONLY for an upgrade with a nonempty matching bak_id!
        if not allow_previous_backup or os.path.islink(full) or not bak_id or dev_ino(full) != bak_id:
            sys.stderr.write(f"⚠️  Unexpected or unverified backup {full} inside {stage_dir}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
    elif (name.startswith("rollback-recovered-") or name.startswith(".flux-unconfirmed-rollback-")) and name.endswith(".app"):
        if os.path.islink(full) or not staged_id or dev_ino(full) != staged_id:
            sys.stderr.write(f"⚠️  Unverified rollback object {full} inside {stage_dir}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
    elif name in ("rollback-target.app", "rollback-recovered.app"):
        if os.path.islink(full) or not staged_id or dev_ino(full) != staged_id:
            sys.stderr.write(f"⚠️  Unverified rollback slot {full} inside {stage_dir}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
    elif name in lock_files or re.fullmatch(r"superseded-live-roles-[0-9A-Za-z._-]+\.json\.lock", name):
        try:
            est = os.lstat(full)
            is_reg = stat.S_ISREG(est.st_mode)
        except OSError:
            is_reg = False
        if not is_reg:
            sys.stderr.write(f"⚠️  Unexpected non-regular-file lock entry {name!r} in {stage_dir}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
        if est.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != est.st_uid):
            sys.stderr.write(f"⚠️  Lock entry {name!r} in {stage_dir} has unexpected owner uid={est.st_uid}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
        try:
            lfd = os.open(full, os.O_RDWR)
        except OSError as exc:
            sys.stderr.write(f"⚠️  Could not open lock entry {name!r} in {stage_dir} ({exc}); retaining cleanup record.\n")
            raise SystemExit(3)
        try:
            try:
                fcntl.flock(lfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                sys.stderr.write(f"⚠️  Lock entry {name!r} in {stage_dir} is held by another process; retaining cleanup record.\n")
                raise SystemExit(3)
            fcntl.flock(lfd, fcntl.LOCK_UN)
        finally:
            os.close(lfd)
    elif name in known_files:
        # B28-04 & R44 F-11: Require a regular file (never a directory, symlink, or special object)
        # AND matching owner UID for owned temp slots before recursive stage cleanup!
        try:
            est = os.lstat(full)
            is_reg = stat.S_ISREG(est.st_mode)
        except OSError:
            is_reg = False
        if not is_reg:
            sys.stderr.write(f"⚠️  Unexpected non-regular-file scratch entry {name!r} in {stage_dir}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
        if name.endswith(".tmp") and (est.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != est.st_uid)):
            sys.stderr.write(f"⚠️  Temp slot {name!r} in {stage_dir} has unexpected owner uid={est.st_uid}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
    elif re.fullmatch(r"(?:(?:editor-state-before|superseded-live-roles)\.json\.tmp\.\d+|superseded-live-roles-[0-9A-Za-z._-]+\.json)", name):
        # R43 F-22: Recognize interrupted owned temp writes for editor-state-before.json after
        # verifying regular-file type (never symlink) and matching owner UID.
        try:
            est = os.lstat(full)
            is_reg = stat.S_ISREG(est.st_mode)
        except OSError:
            is_reg = False
        if not is_reg:
            sys.stderr.write(f"⚠️  Unexpected non-regular-file temp entry {name!r} in {stage_dir}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
        if est.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != est.st_uid):
            sys.stderr.write(f"⚠️  Temp entry {name!r} in {stage_dir} has unexpected owner uid={est.st_uid}; retaining {stage_dir} untouched.\n")
            raise SystemExit(2)
    else:
        sys.stderr.write(f"⚠️  Ambiguous entry {name!r} found in staging directory {stage_dir}; retaining {stage_dir} untouched.\n")
        raise SystemExit(2)
try:
    shutil.rmtree(stage_dir, ignore_errors=False)
except OSError as exc:
    sys.stderr.write(f"⚠️  Failed to remove verified staging directory {stage_dir} ({exc}); retaining cleanup record.\n")
    raise SystemExit(3)
if os.path.lexists(stage_dir):
    sys.stderr.write(f"⚠️  Staging directory {stage_dir} remained after removal; retaining cleanup record.\n")
    raise SystemExit(3)
sys.stderr.write(f"ℹ️  Cleaned verified staging directory {stage_dir}.\n")
raise SystemExit(0)
PY_DEV_STAGE_CLEAN
}

# R48 F-01: Write a durable 0600 retained-staging audit record (outside the `.flux-dev-install.*` glob)
# whenever terminal journal retirement preserves a verified staging directory due to ambiguous or
# foreign entries (rc=2). Fails closed if the record cannot be durably persisted.
record_retained_stage_audit_dev() {
    local txn_path="$1"
    local sdir="$2"
    local sdir_id="${3:-}"
    local target_app="${4:-$TARGET_APP}"
    local retired_phase="${5:-rollback}"
    local clean_rc="${6:-2}"
    local owner_uid="${7:-}"
    local tx_id="${8:-}"
    local staged_id="${9:-}"
    local bak_id="${10:-}"
    if [ "${FLUX_TEST_FAIL_RETAINED_STAGE_RECORD:-0}" = "1" ]; then
        echo "❌ Injected failure writing retained-staging audit record for $sdir." >&2
        return 1
    fi
    python3 - "$txn_path" "$sdir" "$sdir_id" "$target_app" "$retired_phase" "$clean_rc" "$owner_uid" "$tx_id" "$staged_id" "$bak_id" <<'PY_DEV_RETAINED_AUDIT'
import errno, json, os, re, sys, tempfile, time
txn_path, sdir, sdir_id, target_app, phase, clean_rc, owner_uid, tx_id, staged_id, bak_id = sys.argv[1:11]
parent_dir = os.path.dirname(os.path.abspath(txn_path))
base = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.basename(sdir or "stage")).lstrip(".") or "stage"
record_path = os.path.join(parent_dir, f".flux-retained-stage-{base}.json")
if os.path.islink(record_path) or (os.path.exists(record_path) and not os.path.isfile(record_path)):
    sys.stderr.write(f"❌ Refusing to overwrite non-regular retained-stage audit path {record_path}.\n")
    raise SystemExit(1)
payload = {
    "schema_version": 1,
    "writer": "dev",
    "retained_stage_dir": sdir,
    "retained_stage_dir_id": sdir_id,
    "reason": "ambiguous_or_unverified_stage_entries",
    "cleanup_exit_code": int(clean_rc),
    "retired_phase": phase,
    "target_app": target_app,
    "tx_id": tx_id,
    "owner_uid": owner_uid,
    "staged_id": staged_id,
    "backup_id": bak_id,
    "retired_at_epoch": int(time.time()),
}
fd, tmp_path = tempfile.mkstemp(prefix=f".flux-retained-stage-{base}.", suffix=".tmp", dir=parent_dir)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, sort_keys=True) + "\n")
        fh.flush()
        if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_FILE_SYNC") == "1":
            raise OSError(errno.EIO, "injected retained-stage file sync failure")
        os.fsync(fh.fileno())
    os.replace(tmp_path, record_path)
    if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_DIR_SYNC") == "1":
        raise OSError(errno.EIO, "injected retained-stage directory sync failure")
    dfd = os.open(parent_dir, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
except BaseException as exc:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    sys.stderr.write(f"❌ Failed to persist retained-stage audit record {record_path}: {exc}\n")
    raise SystemExit(1)
sys.stderr.write(f"ℹ️  Recorded retained staging directory audit trail at {record_path} (stage={sdir}, rc={clean_rc}).\n")
PY_DEV_RETAINED_AUDIT
}

restore_ql_election() {
    local marker_json="$1"
    local base_commit_seq=""
    local base_commit_epoch=""
    if [ "$#" -ge 2 ]; then
        base_commit_seq="$2"
    else
        base_commit_seq="${QL_BASE_COMMIT_SEQ:-}"
    fi
    if [ "$#" -ge 3 ]; then
        base_commit_epoch="$3"
    else
        base_commit_epoch="${QL_BASE_COMMIT_EPOCH:-}"
    fi
    if { [ -n "$base_commit_seq" ] || [ -n "$base_commit_epoch" ]; } && declare -F ql_rollback_superseded_by_later_commit >/dev/null 2>&1; then
        local sup_rc=0
        ql_rollback_superseded_by_later_commit "$base_commit_seq" "$base_commit_epoch" || sup_rc=$?
        if [ "$sup_rc" -eq 0 ]; then
            return 0
        elif [ "$sup_rc" -eq 2 ]; then
            return 1
        fi
    fi
    local rc=0
    python3 - "$PLUGINKIT_BIN" "$TARGET_APP" "$marker_json" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" "${QL_USER_COMMIT_STATE_FILE:-}" <<'PY' || rc=$?
from __future__ import annotations
import json, os, re, sys
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

pluginkit_bin, target_app, marker_path, timeout_raw, unresolved_path, commit_state_path = sys.argv[1:7]
timeout = float(timeout_raw)
expected_ext = str(Path(target_app) / "Contents/PlugIns/MarkdownPreview.appex")
expected_norm = os.path.normpath(expected_ext)
expected_canon = os.path.realpath(expected_ext)
target_id = "com.xykong.Markdown.QuickLook"
id_re = re.compile(r'^\s*([+\-!?])?\s*' + re.escape(target_id) + r'(?=$|\(|\s)')

try:
    journal = json.loads(Path(marker_path).read_text(encoding="utf-8"))
except Exception as exc:
    sys.stderr.write(f"⚠️  Quick Look election rollback journal unreadable ({exc}); preserving evidence.\n")
    raise SystemExit(1)

# B14-13: Strictly validate root object, field types, and permitted combinations; treat empty `{}`
# or malformed election markers as unresolved (exit 1) without altering user election!
if not isinstance(journal, dict):
    sys.stderr.write("⚠️  Quick Look election rollback journal root is not a JSON object; preserving evidence.\n")
    raise SystemExit(1)
if "retired" in journal:
    if journal.get("retired") is True:
        sys.stderr.write("ℹ️  Quick Look election rollback journal already retired; preserving live user election.\n")
        raise SystemExit(0)
    if journal.get("retired") is not False:
        sys.stderr.write(f"⚠️  Quick Look election rollback journal has invalid retired field ({journal.get('retired')!r}); preserving evidence.\n")
        raise SystemExit(1)
if "qlBaseCommitSeq" in journal or "qlBaseCommitEpoch" in journal:
    m_seq = journal.get("qlBaseCommitSeq")
    m_epoch = journal.get("qlBaseCommitEpoch")
    if m_seq is not None and (type(m_seq) is not int or m_seq < 0):
        sys.stderr.write("⚠️  Quick Look election rollback journal has invalid qlBaseCommitSeq; preserving evidence.\n")
        raise SystemExit(1)
    if m_epoch is not None and (not isinstance(m_epoch, str) or not m_epoch):
        sys.stderr.write("⚠️  Quick Look election rollback journal has invalid qlBaseCommitEpoch; preserving evidence.\n")
        raise SystemExit(1)
    if commit_state_path:
        if not os.path.lexists(commit_state_path):
            if m_epoch or (m_seq is not None and m_seq > 0):
                sys.stderr.write("⚠️  Quick Look user commit state missing while election journal expects prior epoch/generation; preserving evidence.\n")
                raise SystemExit(1)
        else:
            if os.path.islink(commit_state_path) or not os.path.isfile(commit_state_path):
                sys.stderr.write("⚠️  Invalid Quick Look user commit state path; preserving evidence.\n")
                raise SystemExit(1)
            cs = json.loads(Path(commit_state_path).read_text(encoding="utf-8"))
            if not isinstance(cs, dict) or type(cs.get("commit_seq")) is not int or cs["commit_seq"] < 0:
                sys.stderr.write("⚠️  Corrupt Quick Look user commit state; preserving evidence.\n")
                raise SystemExit(1)
            if m_epoch and cs.get("epoch") != m_epoch:
                sys.stderr.write("⚠️  Quick Look user commit state epoch mismatch; preserving evidence.\n")
                raise SystemExit(1)
            if m_seq is not None:
                if cs["commit_seq"] < m_seq:
                    sys.stderr.write("⚠️  Quick Look user commit_seq regressed; preserving evidence.\n")
                    raise SystemExit(1)
                if cs["commit_seq"] > m_seq:
                    sys.stderr.write(f"ℹ️  Quick Look election rollback superseded by later commit (commit_seq {cs['commit_seq']} > {m_seq}); preserving later committed election.\n")
                    raise SystemExit(0)
wrote = journal.get("wroteElection")
prior = journal.get("priorElection")
if type(wrote) is not str or type(prior) is not str:
    sys.stderr.write(f"⚠️  Quick Look election rollback journal has missing or ill-typed fields (wroteElection={wrote!r}, priorElection={prior!r}); preserving evidence.\n")
    raise SystemExit(1)
if wrote != "use" or prior not in ("disabled", "default"):
    sys.stderr.write(f"⚠️  Quick Look election rollback journal has invalid state combination (wroteElection={wrote!r}, priorElection={prior!r}); preserving evidence.\n")
    raise SystemExit(1)

undo_flag = "ignore" if prior == "disabled" else "default"

def matches_prior(state: str) -> bool:
    if prior == "default":
        return state in ("default", "absent")
    return state == "disabled"

def run_bounded(args: list[str]) -> tuple[int, str, str]:
    c, ob, eb = run_supervised_bytes(args, timeout, unresolved_path)
    return (c, ob.decode("utf-8", "replace"), eb.decode("utf-8", "replace"))

def query_state() -> tuple[int, str]:
    rc, stdout, _ = run_bounded([pluginkit_bin, "-m", "-A", "-D", "-v", "-i", target_id])
    if rc != 0:
        return (rc, "unknown")
    entries = [ln for ln in stdout.splitlines() if id_re.match(ln)]
    if not entries:
        return (0, "absent")
    matched = []
    for ln in entries:
        m = re.search(r'(?:^|\s)(/.*)$', ln.rstrip())
        if not m:
            continue
        raw_p = m.group(1).strip()
        if os.path.normpath(raw_p) == expected_norm or os.path.realpath(raw_p) == expected_canon:
            matched.append(ln)
    if not matched:
        return (0, "unmatched")
    states = set()
    for ln in matched:
        s = ln.lstrip()
        if s.startswith("-"):
            states.add("disabled")
        elif s.startswith("+"):
            states.add("enabled")
        else:
            states.add("default")
    if len(states) > 1:
        return (0, "ambiguous")
    return (0, next(iter(states)))

def persist_retired_marker() -> None:
    # R44 F-11: Write retirement checkpoint to dedicated verified slot `ql-election-written.json.retire.tmp`
    # so an interruption before os.replace is cleanly collected on replay while unrelated lookalikes stay untouched.
    mp = Path(marker_path)
    updated = dict(journal)
    updated["retired"] = True
    payload = json.dumps(updated, sort_keys=True)
    tmp_p = mp.parent / "ql-election-written.json.retire.tmp"
    if os.path.lexists(tmp_p):
        st_t = os.lstat(tmp_p)
        if os.path.islink(tmp_p) or not os.path.isfile(tmp_p) or st_t.st_uid != os.getuid():
            raise RuntimeError(f"unexpected occupant at retirement slot {tmp_p}")
        os.unlink(tmp_p)
    fd = os.open(str(tmp_p), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        if os.environ.get("FLUX_TEST_KILL_AFTER_ELECTION_RETIRE_TMP") == "1":
            os._exit(137)
        os.replace(tmp_p, mp)
        dfd = os.open(str(mp.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp_p)
        except OSError:
            pass
        raise
    readback = json.loads(mp.read_text(encoding="utf-8"))
    if not isinstance(readback, dict) or readback.get("retired") is not True:
        raise RuntimeError("retired readback verification failed")

rc_live, live = query_state()
if rc_live != 0:
    sys.stderr.write(f"⚠️  Could not read live Quick Look extension election during rollback (rc={rc_live}).\n")
    raise SystemExit(rc_live)
if live in ("unmatched", "ambiguous"):
    sys.stderr.write(f"⚠️  Live Quick Look extension election for {expected_ext} is {live}; refusing blind rollback and preserving evidence.\n")
    raise SystemExit(1)
if matches_prior(live) or live != "enabled":
    try:
        persist_retired_marker()
    except Exception as exc:
        sys.stderr.write(f"⚠️  Quick Look election already restored, but failed to persist retired marker {marker_path} ({exc}); preserving evidence.\n")
        raise SystemExit(1)
    raise SystemExit(0)

rc_undo, _, _ = run_bounded([pluginkit_bin, "-e", undo_flag, "-i", target_id])
if rc_undo != 0:
    sys.stderr.write(f"⚠️  Failed to restore Quick Look extension election via -e {undo_flag} (rc={rc_undo}).\n")
    raise SystemExit(rc_undo)

rc_ver, verified = query_state()
if rc_ver != 0 or not matches_prior(verified):
    sys.stderr.write(f"⚠️  Quick Look extension election rollback verification failed (rc={rc_ver}, expected {prior}, got {verified}).\n")
    raise SystemExit(rc_ver if rc_ver != 0 else 1)

try:
    persist_retired_marker()
except Exception as exc:
    sys.stderr.write(f"⚠️  Quick Look election rollback verified ({verified}), but failed to persist retired state in {marker_path} ({exc}); preserving evidence.\n")
    raise SystemExit(1)
PY
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

check_unresolved_owner_marker() {
    local marker_path="$1"
    local shared_deadline="${2:-}"
    local zero_budget="${3:-0}"
    if [ -e "$marker_path" ] || [ -L "$marker_path" ]; then
        if [ -L "$marker_path" ] || [ ! -f "$marker_path" ]; then
            echo "❌ Invalid installer ownership marker $marker_path; resolve manually before retrying." >&2
            return 1
        fi
        if ! /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:errno_h -e '
            my ($path, $timeout, $abs_dl, $is_zero) = @ARGV;
            $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
            open(my $fh, "<", $path) or do {
                warn "Unreadable installer ownership marker $path ($!); refusing overlapping install.\n";
                exit 2;
            };
            my $pgid = do { local $/; <$fh> };
            close($fh);
            $pgid =~ s/^\s+|\s+$//g if defined $pgid;
            if (!defined($pgid) || $pgid !~ /^\d+$/ || $pgid <= 0) {
                warn "Corrupt or empty installer ownership marker $path; verify no helper is running and remove it explicitly.\n";
                exit 2;
            }
            my $dl;
            if (defined($abs_dl) && length($abs_dl)) {
                die "invalid lock deadline\n" unless $abs_dl =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
                $dl = $abs_dl + 0;
            } else {
                die "invalid lock timeout\n" unless defined $timeout && $timeout =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout >= 0 && $timeout <= 86400;
                $is_zero = 1 if ($timeout + 0) == 0;
                $dl = clock_gettime(CLOCK_MONOTONIC) + $timeout;
            }
            while (1) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $dl) {
                    exit 1;
                }
                $! = 0;
                my $alive = kill(0, -$pgid) > 0 || $! == POSIX::EPERM;
                if (!$alive) {
                    if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $dl) {
                        exit 1;
                    }
                    unlink($path) or do { warn "Could not remove retired ownership marker $path: $!\n"; exit 2; };
                    exit 0;
                }
                exit 1 if $is_zero;
                my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
                exit 1 if $rem <= 0;
                my $sl = $rem < 0.05 ? $rem : 0.05;
                sleep($sl);
            }
        ' -- "$marker_path" "$LOCK_TIMEOUT" "$shared_deadline" "$zero_budget"; then
            echo "❌ A previous installer helper ownership marker ($marker_path) is active or invalid; refusing overlapping install." >&2
            return 1
        fi
    fi
    return 0
}

# OS-managed exclusive flock(2): ALWAYS acquire shared per-user Quick Look lock (FD 8) BEFORE
# destination-directory lock (FD 9) so different APP_DIR installs serialize Quick Look mutations (B11-30, B14-11).
# B22-10 & B32-17: Validate finite LOCK_TIMEOUT in [0, 86400] and share ONE monotonic acquisition deadline across
# both locks and both unresolved-owner marker checks, checking BEFORE and AFTER every probe while keeping
# a dedicated nonblocking one-shot mode for LOCK_TIMEOUT == 0!
acquire_install_lock() {
    local acq_meta="" acq_deadline="" acq_zero_budget="0"
    if ! acq_meta=$(/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e '
        my $t = shift @ARGV;
        if (!defined($t) || $t !~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ || ($t + 0) < 0 || ($t + 0) > 86400) {
            warn "Invalid FLUX_INSTALL_LOCK_TIMEOUT: expected finite number in [0, 86400], got " . ($t // "<undef>") . "\n";
            exit 1;
        }
        my $val = $t + 0;
        printf "%.9f %d\n", clock_gettime(CLOCK_MONOTONIC) + $val, ($val == 0 ? 1 : 0);
    ' -- "$LOCK_TIMEOUT"); then
        return 1
    fi
    read -r acq_deadline acq_zero_budget <<<"$acq_meta"
    local ql_lock_dir
    ql_lock_dir=$(/usr/bin/dirname "$QL_USER_LOCK_FILE")
    if [ -L "$ql_lock_dir" ]; then
        echo "❌ Refusing symlinked Quick Look user lock directory: $ql_lock_dir" >&2
        return 1
    fi
    (umask 077 && mkdir -p "$ql_lock_dir")
    if [ -L "$ql_lock_dir" ] || [ ! -d "$ql_lock_dir" ]; then
        echo "❌ Refusing unsafe Quick Look user lock directory: $ql_lock_dir" >&2
        return 1
    fi
    if [ -L "$QL_USER_LOCK_FILE" ] || [ -d "$QL_USER_LOCK_FILE" ]; then
        echo "❌ Refusing unsafe Quick Look user lock path: $QL_USER_LOCK_FILE" >&2
        return 1
    fi
    exec 8<>"$QL_USER_LOCK_FILE"
    if ! /usr/bin/perl -MFcntl=:flock,:DEFAULT -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my ($deadline, $is_zero) = @ARGV;
        die "invalid lock deadline\n" unless defined $deadline && $deadline =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
        $deadline += 0;
        $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
        my $contention_file = $ENV{FLUX_LOCK_CONTENTION_FILE} // "";
        open(my $fh, "+<&=", 8) or die "fdopen 8 failed: $!\n";
        my $marked = 0;
        while (1) {
            if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $deadline) {
                exit 11;
            }
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
            if (!$marked && length($contention_file)) {
                my $cflags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
                if (sysopen(my $cf, $contention_file, $cflags, 0600)) {
                    print $cf "contended\n";
                    close($cf);
                }
                $marked = 1;
            }
            exit 11 if $is_zero;
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 11 if $rem <= 0;
            my $sl = $rem < 0.05 ? $rem : 0.05;
            sleep($sl);
        }
    ' "$acq_deadline" "$acq_zero_budget"; then
        { exec 8>&-; } 2>/dev/null || true
        echo "❌ Timed out waiting for shared per-user Quick Look installer lock: $QL_USER_LOCK_FILE" >&2
        return 1
    fi
    QL_USER_LOCK_ACQUIRED=true
    if ! check_unresolved_owner_marker "$QL_USER_UNRESOLVED_FILE" "$acq_deadline" "$acq_zero_budget"; then
        release_install_lock
        return 1
    fi

    if [ -n "${FLUX_TEST_DELAY_BETWEEN_LOCKS_MS:-}" ] && [[ "$FLUX_TEST_DELAY_BETWEEN_LOCKS_MS" =~ ^[0-9]+$ ]] && [ "$FLUX_TEST_DELAY_BETWEEN_LOCKS_MS" -gt 0 ]; then
        /usr/bin/perl -MTime::HiRes=sleep -e 'sleep($ARGV[0] / 1000.0)' -- "$FLUX_TEST_DELAY_BETWEEN_LOCKS_MS"
    fi

    mkdir -p "$APP_DIR"
    if [ -L "$LOCK_FILE" ] || [ -d "$LOCK_FILE" ]; then
        echo "❌ Refusing unsafe installer lock path: $LOCK_FILE" >&2
        release_install_lock
        return 1
    fi
    exec 9<>"$LOCK_FILE"
    if ! /usr/bin/perl -MFcntl=:flock,:DEFAULT -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my ($deadline, $is_zero) = @ARGV;
        die "invalid lock deadline\n" unless defined $deadline && $deadline =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
        $deadline += 0;
        $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
        my $contention_file = $ENV{FLUX_LOCK_CONTENTION_FILE} // "";
        open(my $fh, "+<&=", 9) or die "fdopen 9 failed: $!\n";
        my $marked = 0;
        while (1) {
            if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $deadline) {
                exit 11;
            }
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
            if (!$marked && length($contention_file)) {
                my $cflags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
                if (sysopen(my $cf, $contention_file, $cflags, 0600)) {
                    print $cf "contended\n";
                    close($cf);
                }
                $marked = 1;
            }
            exit 11 if $is_zero;
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 11 if $rem <= 0;
            my $sl = $rem < 0.05 ? $rem : 0.05;
            sleep($sl);
        }
    ' "$acq_deadline" "$acq_zero_budget"; then
        { exec 9>&-; } 2>/dev/null || true
        echo "❌ Timed out waiting for concurrent installer lock: $LOCK_FILE" >&2
        release_install_lock
        return 1
    fi
    LOCK_ACQUIRED=true
    if ! check_unresolved_owner_marker "$LOCK_UNRESOLVED_FILE" "$acq_deadline" "$acq_zero_budget"; then
        release_install_lock
        return 1
    fi

    # B01: Also acquire the shared native Quick Look repair lock (FD 7) in fixed order
    # (FD 8 -> FD 9 -> FD 7) so native GUI repairs and development installs serialize Quick Look
    # preference/election writes and abandon-ledger reconciliation cleanly without deadlocking.
    local native_lock_dir
    native_lock_dir=$(/usr/bin/dirname "$QL_NATIVE_REPAIR_LOCK_FILE")
    if [ -L "$native_lock_dir" ]; then
        echo "❌ Refusing symlinked native Quick Look repair lock directory: $native_lock_dir" >&2
        release_install_lock
        return 1
    fi
    (umask 077 && mkdir -p "$native_lock_dir")
    if [ -L "$native_lock_dir" ] || [ ! -d "$native_lock_dir" ]; then
        echo "❌ Refusing unsafe native Quick Look repair lock directory: $native_lock_dir" >&2
        release_install_lock
        return 1
    fi
    if [ -L "$QL_NATIVE_REPAIR_LOCK_FILE" ] || [ -d "$QL_NATIVE_REPAIR_LOCK_FILE" ]; then
        echo "❌ Refusing unsafe native Quick Look repair lock path: $QL_NATIVE_REPAIR_LOCK_FILE" >&2
        release_install_lock
        return 1
    fi
    exec 7<>"$QL_NATIVE_REPAIR_LOCK_FILE"
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my ($deadline, $is_zero) = @ARGV;
        die "invalid lock deadline\n" unless defined $deadline && $deadline =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
        $deadline += 0;
        $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
        open(my $fh, "+<&=", 7) or die "fdopen 7 failed: $!\n";
        while (1) {
            if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $deadline) {
                exit 11;
            }
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
            exit 11 if $is_zero;
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 11 if $rem <= 0;
            my $sl = $rem < 0.05 ? $rem : 0.05;
            sleep($sl);
        }
    ' "$acq_deadline" "$acq_zero_budget"; then
        { exec 7>&-; } 2>/dev/null || true
        echo "❌ Timed out waiting for shared native Quick Look repair lock: $QL_NATIVE_REPAIR_LOCK_FILE" >&2
        release_install_lock
        return 1
    fi
    QL_NATIVE_REPAIR_LOCK_ACQUIRED=true
    return 0
}

release_install_lock() {
    if [ "$QL_NATIVE_REPAIR_LOCK_ACQUIRED" = true ]; then
        if [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 7) && flock($fh, LOCK_UN);' 2>/dev/null || true
        fi
        { exec 7>&-; } 2>/dev/null || true
        QL_NATIVE_REPAIR_LOCK_ACQUIRED=false
    fi
    if [ "$LOCK_ACQUIRED" = true ]; then
        if [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        fi
        { exec 9>&-; } 2>/dev/null || true
        LOCK_ACQUIRED=false
    fi
    if [ "$QL_USER_LOCK_ACQUIRED" = true ]; then
        if [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 8) && flock($fh, LOCK_UN);' 2>/dev/null || true
        fi
        { exec 8>&-; } 2>/dev/null || true
        QL_USER_LOCK_ACQUIRED=false
    fi
}

write_install_txn_verified() {
    local init_state="$1"
    local bak_path="$2"
    local bak_id="$3"
    local staged_path="$4"
    local stg_id="$5"
    local prefs_snap="$6"
    local prefs_marker="$7"
    local elec_marker="$8"
    local owner_uid="$9"
    local stage_dir="${10:-}"
    local stage_dir_id="${11:-}"
    local ql_reg_intent="${12:-false}"
    local base_commit_seq="${13:-${QL_BASE_COMMIT_SEQ:-0}}"
    local base_commit_epoch="${14:-${QL_BASE_COMMIT_EPOCH:-}}"
    local tx_id="${15:-${QL_COMMIT_TX_ID:-}}"
    local ed_restore_pending="${16:-false}"
    local ed_baseline_mode="${17:-}"
    local ed_baseline_file="${18:-}"
    local ed_baseline_id="${19:-}"
    local ed_baseline_sha="${20:-}"
    local ed_helper_bin="${21:-}"
    local ed_helper_id="${22:-}"
    python3 - "$TXN_FILE" "$TARGET_APP" "$init_state" "$bak_path" "$bak_id" "$staged_path" "$stg_id" \
        "$prefs_snap" "$prefs_marker" "$elec_marker" "$owner_uid" "$stage_dir" "$stage_dir_id" "$ql_reg_intent" "$base_commit_seq" "$base_commit_epoch" "$tx_id" \
        "$ed_restore_pending" "$ed_baseline_mode" "$ed_baseline_file" "$ed_baseline_id" "$ed_baseline_sha" "$ed_helper_bin" "$ed_helper_id" <<'PY_INST_TXN'
import json, os, sys, tempfile
from pathlib import Path

(
    txn, target, init_state, bak, bak_id, staged, stg_id,
    prefs_snap, prefs_marker, elec_marker, owner_uid, stage_dir, stage_dir_id, ql_reg_intent, base_seq_raw, base_epoch, tx_id,
    ed_restore_p, ed_mode, ed_file, ed_id, ed_sha, ed_helper, ed_helper_id,
) = sys.argv[1:25]
base_seq = int(base_seq_raw) if base_seq_raw.isdigit() else 0
payload = {
    "schema_version": 2,
    "writer": "dev",
    "phase": "install",
    "initial_target_state": init_state,
    "target": target,
    "backup": bak,
    "backup_id": bak_id,
    "staged": staged,
    "staged_id": stg_id,
    "stage_dir": stage_dir,
    "stage_dir_id": stage_dir_id,
    "ql_prefs_snapshot": prefs_snap,
    "ql_prefs_write_marker": prefs_marker,
    "ql_election_write_marker": elec_marker,
    "ql_registration_intent": (ql_reg_intent == "true"),
    "ql_base_commit_seq": base_seq,
    "editor_restore_pending": (ed_restore_p == "true"),
    "user_uid": owner_uid,
}
if base_epoch:
    payload["ql_base_commit_epoch"] = base_epoch
if tx_id:
    payload["tx_id"] = tx_id
if ed_mode:
    payload["editor_baseline_mode"] = ed_mode
if ed_file:
    payload["editor_baseline_file"] = ed_file
if ed_id:
    payload["editor_baseline_id"] = ed_id
if ed_sha:
    payload["editor_baseline_sha256"] = ed_sha
if ed_helper:
    payload["editor_helper_bin"] = ed_helper
if ed_helper_id:
    payload["editor_helper_id"] = ed_helper_id
p = Path(txn)
fd, tmp = tempfile.mkstemp(prefix=".txn.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
readback = json.loads(p.read_text(encoding="utf-8"))
if readback != payload:
    raise SystemExit("install transaction readback mismatch")
PY_INST_TXN
}

write_committed_txn_verified() {
    local init_state="$1"
    local bak_path="$2"
    local bak_id="$3"
    local staged_path="$4"
    local stg_id="$5"
    local owner_uid="$6"
    local stage_dir="${7:-}"
    local stage_dir_id="${8:-}"
    local base_commit_seq="${9:-${QL_BASE_COMMIT_SEQ:-0}}"
    local base_commit_epoch="${10:-${QL_BASE_COMMIT_EPOCH:-}}"
    local tx_id="${11:-${QL_COMMIT_TX_ID:-}}"
    if [ "${FLUX_TEST_FAIL_COMMIT_TXN:-0}" = "1" ]; then
        return 2
    fi
    python3 - "$TXN_FILE" "$TARGET_APP" "$init_state" "$bak_path" "$bak_id" "$staged_path" "$stg_id" \
        "$owner_uid" "$stage_dir" "$stage_dir_id" "$base_commit_seq" "$base_commit_epoch" "$tx_id" <<'PY_COMMIT_TXN'
import json, os, sys, tempfile
from pathlib import Path

txn, target, init_state, bak, bak_id, staged, stg_id, owner_uid, stage_dir, stage_dir_id, base_seq_raw, base_epoch, tx_id = sys.argv[1:14]
base_seq = int(base_seq_raw) if base_seq_raw.isdigit() else 0
payload = {
    "schema_version": 2,
    "writer": "dev",
    "phase": "committed",
    "initial_target_state": init_state,
    "target": target,
    "backup": bak,
    "backup_id": bak_id,
    "staged": staged,
    "staged_id": stg_id,
    "stage_dir": stage_dir,
    "stage_dir_id": stage_dir_id,
    "ql_base_commit_seq": base_seq,
    "user_uid": owner_uid,
}
if base_epoch:
    payload["ql_base_commit_epoch"] = base_epoch
if tx_id:
    payload["tx_id"] = tx_id
p = Path(txn)
# Exit 2 strictly for pre-replace failures (destination journal guaranteed untouched);
# exit 3 for post-replace/readback failures (destination journal already replaced!).
try:
    fd, tmp = tempfile.mkstemp(prefix=".txn.", suffix=".tmp", dir=str(p.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(payload, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, p)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
except Exception:
    raise SystemExit(2)
try:
    _dfd = os.open(str(p.parent), os.O_RDONLY)
    try:
        os.fsync(_dfd)
    finally:
        os.close(_dfd)
except Exception:
    raise SystemExit(3)
if os.environ.get("FLUX_TEST_FAIL_COMMIT_TXN_READBACK") == "1":
    raise SystemExit(3)
try:
    readback = json.loads(p.read_text(encoding="utf-8"))
except Exception:
    raise SystemExit(3)
if readback != payload:
    raise SystemExit(3)
if os.environ.get("FLUX_TEST_KILL_AFTER_COMMIT_TXN") == "1":
    import signal as _sig
    os.kill(os.getppid(), _sig.SIGKILL)
    os._exit(137)
if os.environ.get("FLUX_TEST_SIGNAL_AFTER_COMMIT_TXN") == "1":
    import signal as _sig
    os.kill(os.getppid(), _sig.SIGTERM)
PY_COMMIT_TXN
}

write_rollback_txn_verified() {
    local bundle_pending="$1"
    local rereg_pending="$2"
    local ql_prefs_pending="$3"
    local ql_elec_pending="$4"
    local bak_path="$5"
    local bak_id="$6"
    local rb_slot="$7"
    local stg_id="$8"
    local prefs_snap="$9"
    local prefs_marker="${10}"
    local elec_marker="${11}"
    local owner_uid="${12}"
    local init_state="${13:-present}"
    local stage_dir="${14:-${STAGE_DIR:-}}"
    local stage_dir_id="${15:-${STAGE_DIR_ID:-}}"
    local staged_path="${16:-${STAGE_DIR:+$STAGE_DIR/FluxMarkdown.app}}"
    local base_commit_seq=""
    if [ "$#" -ge 17 ]; then
        base_commit_seq="${17}"
    else
        base_commit_seq="${QL_BASE_COMMIT_SEQ:-}"
    fi
    local base_commit_epoch=""
    if [ "$#" -ge 18 ]; then
        base_commit_epoch="${18}"
    else
        base_commit_epoch="${QL_BASE_COMMIT_EPOCH:-}"
    fi
    local ed_restore_pending="${19:-false}"
    local ed_baseline_mode="${20:-}"
    local ed_baseline_file="${21:-}"
    local ed_baseline_id="${22:-}"
    local ed_baseline_sha="${23:-}"
    local ed_helper_bin="${24:-}"
    local ed_helper_id="${25:-}"
    local sup_live_roles_pending="${26:-false}"
    local sup_live_roles_file="${27:-}"
    if [ "${FLUX_TEST_FAIL_ROLLBACK_TXN:-0}" = "1" ]; then
        return 1
    fi
    python3 - "$TXN_FILE" "$TARGET_APP" "$bak_path" "$bak_id" "$rb_slot" "$stg_id" \
        "$bundle_pending" "$rereg_pending" "$ql_prefs_pending" "$ql_elec_pending" \
        "$prefs_snap" "$prefs_marker" "$elec_marker" "$owner_uid" "$init_state" "$stage_dir" "$stage_dir_id" "$staged_path" "$base_commit_seq" "$base_commit_epoch" \
        "$ed_restore_pending" "$ed_baseline_mode" "$ed_baseline_file" "$ed_baseline_id" "$ed_baseline_sha" "$ed_helper_bin" "$ed_helper_id" \
        "$sup_live_roles_pending" "$sup_live_roles_file" <<'PY_RB_TXN'
import json, os, sys, tempfile
from pathlib import Path

(
    txn, target, bak, bak_id, rb_slot, stg_id,
    bundle_p, rereg_p, prefs_p, elec_p,
    prefs_snap, prefs_marker, elec_marker, owner_uid, init_state, stage_dir, stage_dir_id, staged_path, base_seq_raw, base_epoch,
    ed_restore_p, ed_mode, ed_file, ed_id, ed_sha, ed_helper, ed_helper_id,
    sup_roles_p, sup_roles_file,
) = sys.argv[1:30]
payload = {
    "schema_version": 2,
    "writer": "dev",
    "phase": "rollback",
    "initial_target_state": init_state,
    "target": target,
    "backup": bak,
    "backup_id": bak_id,
    "rollback_slot": rb_slot,
    "staged": staged_path,
    "staged_id": stg_id,
    "stage_dir": stage_dir,
    "stage_dir_id": stage_dir_id,
    "bundle_pending": bundle_p == "true",
    "reregister_pending": rereg_p == "true",
    "ql_prefs_pending": prefs_p == "true",
    "ql_election_pending": elec_p == "true",
    "editor_restore_pending": ed_restore_p == "true",
    "ql_prefs_snapshot": prefs_snap,
    "ql_prefs_write_marker": prefs_marker,
    "ql_election_write_marker": elec_marker,
    "user_uid": owner_uid,
}
if sup_roles_p == "true":
    payload["superseded_live_roles_pending"] = True
if sup_roles_file:
    payload["superseded_live_roles_file"] = sup_roles_file
if base_seq_raw.isdigit():
    payload["ql_base_commit_seq"] = int(base_seq_raw)
if base_epoch:
    payload["ql_base_commit_epoch"] = base_epoch
if ed_mode:
    payload["editor_baseline_mode"] = ed_mode
if ed_file:
    payload["editor_baseline_file"] = ed_file
if ed_id:
    payload["editor_baseline_id"] = ed_id
if ed_sha:
    payload["editor_baseline_sha256"] = ed_sha
if ed_helper:
    payload["editor_helper_bin"] = ed_helper
if ed_helper_id:
    payload["editor_helper_id"] = ed_helper_id
p = Path(txn)
fd, tmp = tempfile.mkstemp(prefix=".txn.", suffix=".tmp", dir=str(p.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(payload, sort_keys=True) + "\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, p)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
_dfd = os.open(str(p.parent), os.O_RDONLY)
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
# Verify readback matches exact serialized rollback state before returning success (B16-02).
readback = json.loads(p.read_text(encoding="utf-8"))
if readback != payload:
    raise SystemExit("rollback transaction readback mismatch")
PY_RB_TXN
}

# R40 F-01 & F-02: Role-aware Markdown editor baseline validation, snapshot identity verification,
# verified helper resolution, and reconciliation (defined BEFORE reconcile_interrupted_install_txn
# so restart recovery, rollback cleanup, and normal install share one contract!).
DEV_EDITOR_BASELINE_FILE=""
DEV_EDITOR_BASELINE_MODE="unverified"
DEV_EDITOR_BASELINE_ID=""
DEV_EDITOR_BASELINE_SHA256=""
DEV_EDITOR_HELPER_BIN=""
DEV_EDITOR_HELPER_ID=""
DEV_EDITOR_RESTORE_PENDING=false
DEV_EDITOR_PRESERVATION_STATE="unconfirmed"

classify_dev_editor_baseline_file() {
    local baseline_file="$1"
    python3 - "$baseline_file" <<'PY_CHK_DEV_ED'
import json, sys
from pathlib import Path

def _no_dup_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

VALID_ROLES = {"all", "viewer", "editor"}

def _validate_role_map(mapping) -> tuple[bool, bool]:
    if not isinstance(mapping, dict):
        return (False, False)
    self_id = "com.xykong.markdown"
    has_non_self = False
    for uti, role_dict in mapping.items():
        if not isinstance(uti, str) or not uti.strip() or not isinstance(role_dict, dict):
            return (False, False)
        for role_name, bid in role_dict.items():
            if role_name not in VALID_ROLES or not isinstance(bid, str) or not bid.strip():
                return (False, False)
            if bid.strip().lower() != self_id:
                has_non_self = True
    return (True, has_non_self)

try:
    obj = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"), object_pairs_hook=_no_dup_pairs)
except Exception:
    print("corrupt")
    raise SystemExit(0)
if not isinstance(obj, dict):
    print("corrupt")
    raise SystemExit(0)

# Strictly require role-aware payloads (`format == "role-handlers"` or `preEditorRoles`).
# Flat single-ID-per-UTI dicts cannot preserve split viewer/editor selections and are rejected!
if obj.get("format") == "role-handlers":
    if set(obj.keys()) != {"format", "schemaVersion", "roles"} or type(obj.get("schemaVersion")) is not int or obj.get("schemaVersion") != 1:
        print("corrupt")
        raise SystemExit(0)
    ok, has_non_self = _validate_role_map(obj.get("roles"))
    if not ok:
        print("corrupt")
        raise SystemExit(0)
    print("needs-restore" if has_non_self else "no-prior")
    raise SystemExit(0)

if "preEditorRoles" in obj:
    ok, has_non_self = _validate_role_map(obj.get("preEditorRoles"))
    if not ok:
        print("corrupt")
        raise SystemExit(0)
    pe = obj.get("preEditors")
    if pe is not None:
        if not isinstance(pe, dict):
            print("corrupt")
            raise SystemExit(0)
        for k, v in pe.items():
            if not isinstance(k, str) or not k.strip() or not isinstance(v, str) or not v.strip():
                print("corrupt")
                raise SystemExit(0)
            if v.strip().lower() != "com.xykong.markdown":
                has_non_self = True
    print("needs-restore" if has_non_self else "no-prior")
    raise SystemExit(0)

print("incomplete")
PY_CHK_DEV_ED
}

verify_editor_baseline_snapshot() {
    local baseline_file="$1"
    local expected_id="$2"
    local expected_sha="$3"
    local expected_stage_dir="$4"
    local expected_stage_dir_id="$5"
    local expected_uid="$6"
    [ -n "$baseline_file" ] && [ -n "$expected_id" ] && [ -n "$expected_sha" ] || return 1
    python3 - "$baseline_file" "$expected_id" "$expected_sha" "$expected_stage_dir" "$expected_stage_dir_id" "$expected_uid" <<'PY_VERIFY_ED_SNAP'
import hashlib, os, re, stat, sys
from pathlib import Path

bfile, exp_id, exp_sha, sdir, sdir_id, exp_uid = sys.argv[1:7]
if not re.fullmatch(r"[0-9a-f]{64}", exp_sha):
    raise SystemExit(1)
try:
    st = os.lstat(bfile)
except OSError:
    raise SystemExit(1)
if not stat.S_ISREG(st.st_mode):
    raise SystemExit(1)
cur_uid = os.getuid()
if st.st_uid != cur_uid or (exp_uid.isdigit() and st.st_uid != int(exp_uid)):
    raise SystemExit(1)
if f"{st.st_dev}:{st.st_ino}" != exp_id:
    raise SystemExit(1)
if sdir:
    try:
        sd_st = os.lstat(sdir)
    except OSError:
        raise SystemExit(1)
    if os.path.islink(sdir) or not stat.S_ISDIR(sd_st.st_mode) or sd_st.st_uid != cur_uid:
        raise SystemExit(1)
    if sdir_id and f"{sd_st.st_dev}:{sd_st.st_ino}" != sdir_id:
        raise SystemExit(1)
    if os.path.realpath(os.path.dirname(os.path.abspath(bfile))) != os.path.realpath(sdir):
        raise SystemExit(1)
try:
    raw = Path(bfile).read_bytes()
except OSError:
    raise SystemExit(1)
if hashlib.sha256(raw).hexdigest() != exp_sha:
    raise SystemExit(1)
raise SystemExit(0)
PY_VERIFY_ED_SNAP
}

resolve_verified_editor_reconcile_helper() {
    local slot_path="$1"
    local expected_staged_id="$2"
    local stage_dir="$3"
    local expected_backup_id="$4"
    local recorded_helper="$5"
    local recorded_helper_id="$6"
    if [ -n "${FLUX_EDITOR_RECONCILE_BIN:-}" ] && [ -x "${FLUX_EDITOR_RECONCILE_BIN:-}" ]; then
        printf '%s\n' "$FLUX_EDITOR_RECONCILE_BIN"
        return 0
    fi
    local cand_bundle="" cand_id="" cand_bin=""
    for cand_bundle in "$slot_path" "${stage_dir:+$stage_dir/FluxMarkdown.app}"; do
        if [ -n "$cand_bundle" ] && [ -d "$cand_bundle" ] && [ ! -L "$cand_bundle" ] && [ -n "$expected_staged_id" ]; then
            cand_id=$(/usr/bin/stat -f '%d:%i' "$cand_bundle" 2>/dev/null || true)
            cand_bin="$cand_bundle/Contents/MacOS/FluxMarkdown"
            if [ "$cand_id" = "$expected_staged_id" ] && validate_flux_bundle_at_path "$cand_bundle" && [ -x "$cand_bin" ] && [ ! -L "$cand_bin" ]; then
                printf '%s\n' "$cand_bin"
                return 0
            fi
        fi
    done
    # R43 F-05 & R44 F-05: Rediscover a displaced staged bundle by verified `expected_staged_id`
    # across backup (`previous.app`) and recovery (`rollback-recovered.app`, `rollback-recovered-*.app`,
    # `.flux-unconfirmed-rollback-*.app`) slots inside verified stage or target parent directory!
    if [ -n "$expected_staged_id" ]; then
        local scan_dir="" unique_match="" match_count=0
        for scan_dir in "$stage_dir" "$(/usr/bin/dirname "$TARGET_APP")"; do
            [ -n "$scan_dir" ] && [ -d "$scan_dir" ] && [ ! -L "$scan_dir" ] || continue
            local entry=""
            for entry in \
                "$scan_dir"/rollback-recovered.app \
                "$scan_dir"/rollback-recovered-*.app \
                "$scan_dir"/previous.app \
                "$scan_dir"/.flux-unconfirmed-rollback-*.app
            do
                [ -d "$entry" ] && [ ! -L "$entry" ] || continue
                cand_id=$(/usr/bin/stat -f '%d:%i' "$entry" 2>/dev/null || true)
                cand_bin="$entry/Contents/MacOS/FluxMarkdown"
                if [ "$cand_id" = "$expected_staged_id" ] && validate_flux_bundle_at_path "$entry" && [ -x "$cand_bin" ] && [ ! -L "$cand_bin" ]; then
                    if [ "$entry" != "$unique_match" ]; then
                        unique_match="$entry"
                        match_count=$((match_count + 1))
                    fi
                fi
            done
        done
        if [ "$match_count" -eq 1 ] && [ -n "$unique_match" ]; then
            printf '%s\n' "$unique_match/Contents/MacOS/FluxMarkdown"
            return 0
        fi
    fi
    if [ -d "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ] && validate_flux_bundle_at_path "$TARGET_APP"; then
        cand_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
        cand_bin="$TARGET_APP/Contents/MacOS/FluxMarkdown"
        if [ -n "$cand_id" ] && { { [ -n "$expected_backup_id" ] && [ "$cand_id" = "$expected_backup_id" ]; } || { [ -n "$expected_staged_id" ] && [ "$cand_id" = "$expected_staged_id" ]; }; } && [ -x "$cand_bin" ] && [ ! -L "$cand_bin" ]; then
            printf '%s\n' "$cand_bin"
            return 0
        fi
    fi
    if [ -n "$recorded_helper" ] && [ -x "$recorded_helper" ] && [ ! -L "$recorded_helper" ] && [ -n "$recorded_helper_id" ]; then
        cand_id=$(/usr/bin/stat -f '%d:%i' "$recorded_helper" 2>/dev/null || true)
        if [ "$cand_id" = "$recorded_helper_id" ]; then
            printf '%s\n' "$recorded_helper"
            return 0
        fi
    fi
    return 1
}

reconcile_dev_editor_baseline_roles() {
    local baseline_file="$1"
    local baseline_mode="$2"
    local work_dir="$3"
    local helper_bin="$4"
    [ -n "$baseline_file" ] && [ -f "$baseline_file" ] && [ ! -L "$baseline_file" ] || return 1
    if [ "$baseline_mode" = "native-roles" ] || [ "$baseline_mode" = "native" ]; then
        local classification=""
        classification=$(classify_dev_editor_baseline_file "$baseline_file")
        if [ "$classification" = "no-prior" ]; then
            return 10
        elif [ "$classification" != "needs-restore" ]; then
            return 1
        fi
        [ -n "$helper_bin" ] && [ -x "$helper_bin" ] || return 1
        # R46 F-06: Once a write is required (`needs-restore`), NEVER pass through a child exit
        # code of 10 as `no-prior`, and ALWAYS capture before-and-after live role readback in a
        # private temporary directory so failed helpers or zero-exit no-ops are rejected!
        local vtmp=""
        vtmp=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-dev-ed-verify.XXXXXX")
        local readback_flag="--default-md-state"
        local want_roles="false"
        if python3 - "$baseline_file" <<'PY_DETECT_RB_MODE' >/dev/null 2>&1
import json, sys
from pathlib import Path
obj = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
raise SystemExit(0 if isinstance(obj, dict) and (obj.get("format") == "role-handlers" or "preEditorRoles" in obj) else 1)
PY_DETECT_RB_MODE
        then
            readback_flag="--default-md-roles"
            want_roles="true"
        fi
        local pre_rc=0
        run_bounded_cmd_split_streams "$vtmp/live-before.out" "$vtmp/live-before.err" "$helper_bin" "$readback_flag" || pre_rc=$?
        if [ "$pre_rc" -eq 125 ]; then
            UNRESOLVED_CHILD_OWNERSHIP=true
            KEEP_STAGE_ON_EXIT=true
            return 125
        fi
        if [ "$pre_rc" -ne 0 ] || [ ! -s "$vtmp/live-before.out" ]; then
            rm -rf "$vtmp" || true
            return 1
        fi
        local rec_out="$vtmp/editor-reconcile.out"
        local rec_err="$vtmp/editor-reconcile.err"
        local rec_rc=0
        # R41 F-04: Pass our held global Quick Look repair lock (FD 7) via verified lock handoff
        # so the native helper does not deadlock against install.sh while keeping external repairs serialized.
        if [ "$QL_NATIVE_REPAIR_LOCK_ACQUIRED" = true ]; then
            FLUX_QL_GLOBAL_LOCK_INHERITED_FD=7 run_bounded_cmd_split_streams "$rec_out" "$rec_err" "$helper_bin" --reconcile-editor-state "$baseline_file" || rec_rc=$?
        else
            run_bounded_cmd_split_streams "$rec_out" "$rec_err" "$helper_bin" --reconcile-editor-state "$baseline_file" || rec_rc=$?
        fi
        if [ "$rec_rc" -eq 125 ]; then
            UNRESOLVED_CHILD_OWNERSHIP=true
            KEEP_STAGE_ON_EXIT=true
            return 125
        fi
        if [ "$rec_rc" -ne 0 ]; then
            rm -rf "$vtmp" || true
            # Never return 10 (reserved strictly for `no-prior` classification) when the child failed!
            if [ "$rec_rc" -eq 10 ]; then
                return 1
            fi
            return "$rec_rc"
        fi
        local post_rc=0
        run_bounded_cmd_split_streams "$vtmp/live-after.out" "$vtmp/live-after.err" "$helper_bin" "$readback_flag" || post_rc=$?
        if [ "$post_rc" -eq 125 ]; then
            UNRESOLVED_CHILD_OWNERSHIP=true
            KEEP_STAGE_ON_EXIT=true
            return 125
        fi
        if [ "$post_rc" -ne 0 ] || [ ! -s "$vtmp/live-after.out" ]; then
            rm -rf "$vtmp" || true
            return 1
        fi
        local readback_ok=false
        if python3 - "$baseline_file" "$vtmp/live-before.out" "$vtmp/live-after.out" "$want_roles" <<'PY_VERIFY_SUP_READBACK' >/dev/null 2>&1
import json, sys
from pathlib import Path
base = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
before = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
live = json.loads(Path(sys.argv[3]).read_text(encoding="utf-8"))
want_roles = (sys.argv[4] == "true") if len(sys.argv) > 4 else True
SELF_ID = "com.xykong.markdown"
if not isinstance(base, dict) or not isinstance(before, dict) or not isinstance(live, dict):
    raise SystemExit(1)

def is_non_self(v):
    return isinstance(v, str) and bool(v.strip()) and v.strip().lower() != SELF_ID

def check_pair(rv, prev, got):
    if not is_non_self(got):
        return False
    rv_t = rv.strip().lower()
    got_t = got.strip().lower()
    if prev is not None and not isinstance(prev, str):
        return False
    if is_non_self(prev):
        return got_t == prev.strip().lower() or got_t == rv_t
    return got_t == rv_t

def verify_role_maps(saved_roles, broles, lroles):
    if not isinstance(saved_roles, dict) or not isinstance(broles, dict) or not isinstance(lroles, dict):
        raise SystemExit(1)
    for uti, rm in saved_roles.items():
        if not isinstance(rm, dict):
            continue
        for rk, rv in rm.items():
            if not is_non_self(rv):
                continue
            brm = broles.get(uti, {})
            lrm = lroles.get(uti)
            if not isinstance(brm, dict) or not isinstance(lrm, dict) or rk not in lrm:
                raise SystemExit(1)
            if not check_pair(rv, brm.get(rk), lrm.get(rk)):
                raise SystemExit(1)

if want_roles:
    for obj in (before, live):
        if obj.get("format") != "role-handlers" or type(obj.get("schemaVersion")) is not int or obj.get("schemaVersion") != 1:
            raise SystemExit(1)
        if not isinstance(obj.get("roles"), dict) or not set(obj.keys()).issubset({"format", "schemaVersion", "roles"}):
            raise SystemExit(1)
    saved_roles = base.get("preEditorRoles") if "preEditorRoles" in base else base.get("roles")
    verify_role_maps(saved_roles, before["roles"], live["roles"])
elif isinstance(base.get("preEditorRoles"), dict):
    verify_role_maps(base["preEditorRoles"], before.get("preEditorRoles"), live.get("preEditorRoles"))
else:
    saved_flat = base.get("preEditors") if "preEditors" in base else base
    if not isinstance(saved_flat, dict):
        raise SystemExit(1)
    for uti, rv in saved_flat.items():
        if not is_non_self(rv):
            continue
        if uti not in live or not check_pair(rv, before.get(uti), live.get(uti)):
            raise SystemExit(1)
PY_VERIFY_SUP_READBACK
        then
            readback_ok=true
        fi
        rm -rf "$vtmp" || true
        [ "$readback_ok" = true ]
        return $?
    fi
    return 1
}

# B14-10, B15-02, B15-11, B16-03, B17-03, B17-04, B17-17: Reconcile any interrupted forward-placement OR
# rollback transaction record under the installer lock! Refuse foreign-writer records byte-for-byte intact,
# handle absent initial target states, and roll back unconfirmed forward placements before snapshotting!
reconcile_interrupted_install_txn() {
    if [ ! -e "$TXN_FILE" ] && [ ! -L "$TXN_FILE" ]; then
        return 0
    fi
    if [ -L "$TXN_FILE" ] || [ ! -f "$TXN_FILE" ]; then
        echo "❌ Invalid interrupted-install transaction record $TXN_FILE; resolve manually." >&2
        return 1
    fi
    local rec_exports=""
    if ! rec_exports=$(python3 - "$TXN_FILE" "$TARGET_APP" "$QL_USER_COMMIT_STATE_FILE" "$QUARANTINE_JOURNAL_FILE" <<'PY_TXN_REC'
import ctypes, errno, fcntl, json, os, plistlib, re, shutil, shlex, signal, stat, sys, tempfile, time
from pathlib import Path

txn_path, target_app, commit_state_path = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
qjournal_path = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] else str(txn_path.parent / ".flux-install.quarantine.json")
try:
    rec = json.loads(txn_path.read_text(encoding="utf-8"))
except Exception as exc:
    sys.exit(f"❌ Corrupt interrupted-install transaction record {txn_path}: {exc}")
if not isinstance(rec, dict):
    sys.exit(f"❌ Malformed interrupted-install transaction record {txn_path}; inspect manually.")

# B17-03: Check schema_version and writer BEFORE any mutation so a vendor installer transaction
# is NEVER overwritten or stripped of its recovery paths!
schema_ver = rec.get("schema_version")
if schema_ver is not None and (type(schema_ver) is not int or schema_ver not in (1, 2)):
    sys.exit(f"❌ Unsupported transaction schema_version {schema_ver!r} in {txn_path}; preserving record untouched.")
eff_schema = 1 if schema_ver is None else schema_ver
writer = rec.get("writer")
if writer is not None and writer != "dev":
    sys.exit(
        f"❌ Interrupted transaction {txn_path} belongs to installer writer {writer!r} (not 'dev'); "
        f"re-run that installer to finish recovery. Preserving {txn_path} byte-for-byte untouched."
    )
if writer is None and ("ql_work_dir" in rec or "ql_change_ledger" in rec):
    sys.exit(
        f"❌ Interrupted transaction {txn_path} uses vendor installer format ('ql_work_dir'/'ql_change_ledger'); "
        f"re-run install-flux-markdown.sh to finish recovery. Preserving {txn_path} byte-for-byte untouched."
    )

def _targets_equivalent(a: str, b: str) -> bool:
    if a == b:
        return True
    if os.path.basename(a) != os.path.basename(b):
        return False
    ap = os.path.realpath(os.path.dirname(a))
    bp = os.path.realpath(os.path.dirname(b))
    if not ap or ap != bp:
        return False
    try:
        ast = os.lstat(ap)
        bst = os.lstat(bp)
        return (ast.st_dev, ast.st_ino) == (bst.st_dev, bst.st_ino)
    except OSError:
        return False

if not isinstance(rec.get("target"), str) or not _targets_equivalent(rec["target"], target_app) or not isinstance(rec.get("backup"), str) or not isinstance(rec.get("backup_id"), str):
    sys.exit(f"❌ Malformed interrupted-install transaction record {txn_path}; inspect manually.")

phase = rec.get("phase", "install")
if phase not in ("install", "rollback", "committed"):
    sys.exit(f"❌ Unsupported transaction phase {phase!r} in {txn_path}; inspect manually.")
init_state = rec.get("initial_target_state")
if init_state is None:
    init_state = "present" if (rec["backup"] and rec["backup_id"]) else "present"
if init_state not in ("present", "absent"):
    sys.exit(f"❌ Unsupported initial_target_state {init_state!r} in {txn_path}; inspect manually.")

# B22-06: Strictly validate v2 rollback pending flags (and any present boolean flags in all schemas)
# BEFORE mutating or retiring anything!
for flag_key in ("bundle_pending", "reregister_pending", "ql_prefs_pending", "ql_election_pending"):
    if flag_key in rec:
        if type(rec[flag_key]) is not bool:
            sys.exit(f"❌ Malformed transaction flag {flag_key}={rec[flag_key]!r} in {txn_path}; preserving record and recovery inputs untouched.")
    elif eff_schema == 2 and phase == "rollback":
        sys.exit(f"❌ Missing required v2 rollback flag {flag_key!r} in {txn_path}; preserving record and recovery inputs untouched.")
if "ql_registration_intent" in rec and type(rec["ql_registration_intent"]) is not bool:
    sys.exit(f"❌ Malformed ql_registration_intent={rec['ql_registration_intent']!r} in {txn_path}; preserving record untouched.")
if "editor_restore_pending" in rec and type(rec["editor_restore_pending"]) is not bool:
    sys.exit(f"❌ Malformed editor_restore_pending={rec['editor_restore_pending']!r} in {txn_path}; preserving record untouched.")
if "superseded_live_roles_pending" in rec and type(rec["superseded_live_roles_pending"]) is not bool:
    sys.exit(f"❌ Malformed superseded_live_roles_pending={rec['superseded_live_roles_pending']!r} in {txn_path}; preserving record untouched.")
if "superseded_live_roles_file" in rec and not isinstance(rec["superseded_live_roles_file"], str):
    sys.exit(f"❌ Malformed superseded_live_roles_file={rec['superseded_live_roles_file']!r} in {txn_path}; preserving record untouched.")
if "ql_base_commit_seq" in rec:
    bseq = rec["ql_base_commit_seq"]
    if type(bseq) is not int or bseq < 0:
        sys.exit(f"❌ Malformed ql_base_commit_seq={bseq!r} in {txn_path}; preserving record untouched.")
ql_base_seq_str = str(rec["ql_base_commit_seq"]) if "ql_base_commit_seq" in rec else ""
if "ql_base_commit_epoch" in rec:
    bep = rec["ql_base_commit_epoch"]
    if not isinstance(bep, str) or not bep:
        sys.exit(f"❌ Malformed ql_base_commit_epoch={bep!r} in {txn_path}; preserving record untouched.")
ql_base_epoch_str = str(rec.get("ql_base_commit_epoch") or "")
rec_tx_id = str(rec.get("tx_id") or "") if isinstance(rec.get("tx_id"), str) else ""
ql_reg_intent = rec.get("ql_registration_intent")

bak = rec["backup"]
bak_id = rec["backup_id"]
staged_path = rec.get("staged") if isinstance(rec.get("staged"), str) else ""
staged_id = rec.get("staged_id") if isinstance(rec.get("staged_id"), str) else ""
stage_dir = rec.get("stage_dir") if isinstance(rec.get("stage_dir"), str) else ""
stage_dir_id = rec.get("stage_dir_id") if isinstance(rec.get("stage_dir_id"), str) else ""
if not stage_dir and staged_path:
    cand_sd = os.path.dirname(staged_path)
    if os.path.basename(cand_sd).startswith(".flux-dev-install.") and os.path.dirname(cand_sd) == os.path.dirname(target_app):
        stage_dir = cand_sd
# B32-08: Normalize both string AND non-negative integer UIDs (without dropping 0!), reject
# malformed values, require valid user_uid on v2 journals, and use disk owner fallback ONLY on v1!
def _normalize_journal_uid(record_obj: dict) -> str:
    if "user_uid" in record_obj:
        raw_u = record_obj["user_uid"]
        if type(raw_u) is int and raw_u >= 0:
            return str(raw_u)
        if isinstance(raw_u, str) and raw_u.isdigit():
            return raw_u
        sys.exit(f"❌ Malformed user_uid ({raw_u!r}) in interrupted transaction {txn_path}; preserving record untouched.")
    if eff_schema >= 2:
        sys.exit(f"❌ Missing required user_uid in v{eff_schema} transaction {txn_path}; preserving record untouched.")
    try:
        return str(os.lstat(txn_path).st_uid)
    except OSError as exc:
        sys.exit(f"❌ Could not determine disk owner of legacy journal {txn_path} ({exc}); preserving untouched.")

owner_uid_str = _normalize_journal_uid(rec)

libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004


def dev_ino(path: str) -> str:
    try:
        st = os.lstat(path)
        return f"{st.st_dev}:{st.st_ino}"
    except OSError:
        return ""


def cleanup_verified_stage_dir(allow_previous_backup: bool = False) -> int:
    """B18-16, B18-02, B22-01, B22-11: Remove a verified private dev staging directory ONLY after
    checking ownership, identity, location, and complete known scratch inventory.
    Returns 0 if absent/cleaned, 2 if replaced/ambiguous/foreign, 3 if owned removal failed."""
    if not stage_dir or not os.path.lexists(stage_dir):
        return 0
    try:
        st = os.lstat(stage_dir)
    except OSError as exc:
        sys.stderr.write(f"⚠️  Could not inspect prior staging directory {stage_dir} ({exc}); retaining untouched.\n")
        return 3
    if os.path.islink(stage_dir) or not os.path.isdir(stage_dir):
        sys.stderr.write(f"⚠️  Prior staging path {stage_dir} is not a private directory; retaining untouched.\n")
        return 4
    if os.path.realpath(os.path.dirname(os.path.abspath(stage_dir))) != os.path.realpath(os.path.dirname(os.path.abspath(target_app))):
        sys.stderr.write(f"⚠️  Prior staging directory {stage_dir} lies outside target parent; retaining untouched.\n")
        return 4
    if not os.path.basename(stage_dir).startswith(".flux-dev-install."):
        sys.stderr.write(f"⚠️  Prior staging directory {stage_dir} has unexpected prefix; retaining untouched.\n")
        return 4
    if stage_dir_id and f"{st.st_dev}:{st.st_ino}" != stage_dir_id:
        sys.stderr.write(
            f"⚠️  Prior staging directory {stage_dir} changed identity ({st.st_dev}:{st.st_ino} != {stage_dir_id}); retaining untouched.\n"
        )
        return 4
    cur_uid = os.getuid()
    if st.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != st.st_uid):
        sys.stderr.write(
            f"⚠️  Prior staging directory {stage_dir} ownership mismatch (uid={st.st_uid}); retaining untouched.\n"
        )
        return 4
    known_files = {
        "FluxMarkdown.app",
        "ql-prefs-snapshot.json",
        "ql-prefs-written",
        "ql-prefs-written.ckpt.tmp",
        "ql-election-snapshot.json",
        "ql-election-written.json",
        "ql-election-written.json.tmp",
        "ql-election-written.json.retire.tmp",
        "rollback-target.app",
        "rollback-recovered.app",
        "open-register.out",
        "register-only.ack",
        "lsregister.out",
        "qlmanage.out",
        "qlmanage-cache.out",
        "pluginkit-use.out",
        "rereg-ls.out",
        "rereg-pk.out",
        "editor-state-before.json",
        "superseded-live-roles.json",
        "default-md-roles.out",
        "default-md-roles.err",
        "default-md-state.out",
        "default-md-state.err",
        "editor-reconcile.out",
        "editor-reconcile.err",
    }
    lock_files = {
        "editor-state-before.json.lock",
        "superseded-live-roles.json.lock",
    }
    if allow_previous_backup and bak_id:
        known_files.add("previous.app")
    try:
        entries = os.listdir(stage_dir)
    except OSError as exc:
        sys.stderr.write(f"⚠️  Could not list prior staging directory {stage_dir} ({exc}); retaining untouched.\n")
        return 3
    for name in entries:
        full = os.path.join(stage_dir, name)
        if name == "FluxMarkdown.app":
            if os.path.islink(full) or (staged_id and dev_ino(full) != staged_id):
                sys.stderr.write(
                    f"⚠️  Prior staging bundle {full} does not match recorded staged_id ({staged_id}); retaining {stage_dir} untouched.\n"
                )
                return 2
        elif name == "previous.app":
            # B23-06: Permit previous.app ONLY for an upgrade with a nonempty matching bak_id!
            if not allow_previous_backup or os.path.islink(full) or not bak_id or dev_ino(full) != bak_id:
                sys.stderr.write(
                    f"⚠️  Unexpected or unverified backup {full} inside {stage_dir}; retaining {stage_dir} untouched.\n"
                )
                return 2
        elif name.startswith("rollback-recovered-") and name.endswith(".app"):
            if os.path.islink(full) or not staged_id or dev_ino(full) != staged_id:
                sys.stderr.write(
                    f"⚠️  Unverified rollback object {full} inside {stage_dir}; retaining {stage_dir} untouched.\n"
                )
                return 2
        elif name.startswith(".flux-unconfirmed-rollback-") and name.endswith(".app"):
            if os.path.islink(full) or not staged_id or dev_ino(full) != staged_id:
                sys.stderr.write(
                    f"⚠️  Unverified unconfirmed-rollback object {full} inside {stage_dir}; retaining {stage_dir} untouched.\n"
                )
                return 2
        elif name in ("rollback-target.app", "rollback-recovered.app"):
            if os.path.islink(full) or not staged_id or dev_ino(full) != staged_id:
                sys.stderr.write(
                    f"⚠️  Unverified rollback slot {full} inside {stage_dir}; retaining {stage_dir} untouched.\n"
                )
                return 2
        elif name in lock_files or re.fullmatch(r"superseded-live-roles-[0-9A-Za-z._-]+\.json\.lock", name):
            try:
                est = os.lstat(full)
                is_reg = stat.S_ISREG(est.st_mode)
            except OSError:
                is_reg = False
            if not is_reg:
                sys.stderr.write(f"⚠️  Unexpected non-regular-file lock entry {name!r} in {stage_dir}; retaining {stage_dir} untouched.\n")
                return 2
            if est.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != est.st_uid):
                sys.stderr.write(f"⚠️  Lock entry {name!r} in {stage_dir} has unexpected owner uid={est.st_uid}; retaining {stage_dir} untouched.\n")
                return 2
            try:
                lfd = os.open(full, os.O_RDWR)
            except OSError as exc:
                sys.stderr.write(f"⚠️  Could not open lock entry {name!r} in {stage_dir} ({exc}); retaining cleanup record.\n")
                return 3
            try:
                try:
                    fcntl.flock(lfd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except OSError:
                    sys.stderr.write(f"⚠️  Lock entry {name!r} in {stage_dir} is held by another process; retaining cleanup record.\n")
                    return 3
                fcntl.flock(lfd, fcntl.LOCK_UN)
            finally:
                os.close(lfd)
        elif name in known_files:
            # B28-04 & R44 F-11: Require a regular file (never a directory, symlink, or special object)
            # AND matching owner UID for owned temp slots before recursive stage cleanup!
            try:
                est = os.lstat(full)
                is_reg = stat.S_ISREG(est.st_mode)
            except OSError:
                is_reg = False
            if not is_reg:
                sys.stderr.write(
                    f"⚠️  Unexpected non-regular-file scratch entry {name!r} in {stage_dir}; retaining {stage_dir} untouched.\n"
                )
                return 2
            if name.endswith(".tmp") and (est.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != est.st_uid)):
                sys.stderr.write(
                    f"⚠️  Temp slot {name!r} in {stage_dir} has unexpected owner uid={est.st_uid}; retaining {stage_dir} untouched.\n"
                )
                return 2
        elif re.fullmatch(r"(?:(?:editor-state-before|superseded-live-roles)\.json\.tmp\.\d+|superseded-live-roles-[0-9A-Za-z._-]+\.json)", name):
            # R43 F-22: Recognize interrupted owned temp writes for editor-state-before.json after
            # verifying regular-file type (never symlink) and matching owner UID.
            try:
                est = os.lstat(full)
                is_reg = stat.S_ISREG(est.st_mode)
            except OSError:
                is_reg = False
            if not is_reg:
                sys.stderr.write(
                    f"⚠️  Unexpected non-regular-file temp entry {name!r} in {stage_dir}; retaining {stage_dir} untouched.\n"
                )
                return 2
            if est.st_uid != cur_uid or (owner_uid_str.isdigit() and int(owner_uid_str) != est.st_uid):
                sys.stderr.write(
                    f"⚠️  Temp entry {name!r} in {stage_dir} has unexpected owner uid={est.st_uid}; retaining {stage_dir} untouched.\n"
                )
                return 2
        else:
            sys.stderr.write(
                f"⚠️  Ambiguous entry {name!r} found in prior staging directory {stage_dir}; retaining {stage_dir} untouched.\n"
            )
            return 2
    try:
        shutil.rmtree(stage_dir, ignore_errors=False)
    except OSError as exc:
        sys.stderr.write(f"⚠️  Failed to remove verified staging directory {stage_dir} ({exc}); retaining cleanup journal.\n")
        return 3
    if os.path.lexists(stage_dir):
        sys.stderr.write(f"⚠️  Verified staging directory {stage_dir} remained after removal; retaining cleanup journal.\n")
        return 3
    sys.stderr.write(f"ℹ️  Cleaned verified abandoned staging directory {stage_dir}.\n")
    return 0


def remove_verified_bundle_quarantined_py(bundle_path: str, expected_id: str, expected_parent: str = "", expected_parent_id: str = "") -> int:
    """B23-02: Move candidate bundle via RENAME_EXCL into a private exclusively created quarantine
    directory inside expected_parent and re-verify BOTH quarantine parent and moved bundle dev:ino
    before deletion; restore/preserve replacement untouched on any mismatch!"""
    if not bundle_path or not os.path.lexists(bundle_path):
        return 0
    if not expected_id:
        sys.stderr.write(f"❌ Refusing quarantined removal of {bundle_path}: missing expected_id; preserving untouched.\n")
        return 2
    pdir = os.path.dirname(os.path.abspath(bundle_path))
    exp_p = expected_parent or pdir
    if os.path.islink(pdir) or not os.path.isdir(pdir) or os.path.realpath(pdir) != os.path.realpath(exp_p):
        sys.stderr.write(f"❌ Refusing quarantined removal of {bundle_path}: parent mismatch; preserving untouched.\n")
        return 2
    pst = os.lstat(pdir)
    if pst.st_uid != os.getuid() or (expected_parent_id and f"{pst.st_dev}:{pst.st_ino}" != expected_parent_id):
        sys.stderr.write(f"❌ Refusing quarantined removal of {bundle_path}: parent identity/owner mismatch; preserving untouched.\n")
        return 2
    if os.path.islink(bundle_path) or not os.path.isdir(bundle_path) or dev_ino(bundle_path) != expected_id:
        sys.stderr.write(f"❌ Refusing quarantined removal of {bundle_path}: identity mismatch (expected {expected_id}); preserving untouched.\n")
        return 2
    qdir = tempfile.mkdtemp(prefix=".flux-quarantine.", dir=pdir)
    os.chmod(qdir, 0o700)
    qst = os.lstat(qdir)
    qid = f"{qst.st_dev}:{qst.st_ino}"
    qtgt = os.path.join(qdir, os.path.basename(bundle_path))
    # B28-03: Persist quarantine directory, its identity, and the moved bundle identity BEFORE
    # moving the bundle so an interruption after the rename resumes verified removal cleanly!
    try:
        qpayload = {
            "schema_version": 1,
            "quarantine_dir": qdir,
            "quarantine_dir_id": qid,
            "target_name": os.path.basename(bundle_path),
            "expected_bundle_id": expected_id,
            "parent_dir": pdir,
            "parent_dir_id": f"{pst.st_dev}:{pst.st_ino}",
            "user_uid": str(os.getuid()),
        }
        qfd, qtmp = tempfile.mkstemp(prefix=".qjournal.", suffix=".tmp", dir=os.path.dirname(qjournal_path))
        try:
            with os.fdopen(qfd, "w", encoding="utf-8") as qfh:
                qfh.write(json.dumps(qpayload, sort_keys=True) + "\n")
                qfh.flush()
                os.fsync(qfh.fileno())
            os.replace(qtmp, qjournal_path)
            qdfd = os.open(os.path.dirname(qjournal_path), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
            try:
                os.fsync(qdfd)
            finally:
                os.close(qdfd)
        except BaseException:
            try:
                os.unlink(qtmp)
            except OSError:
                pass
            raise
    except OSError:
        try:
            os.rmdir(qdir)
        except OSError:
            pass
        return 3
    if libc.renameatx_np(-2, os.fsencode(bundle_path), -2, os.fsencode(qtgt), RENAME_EXCL) != 0:
        try:
            os.rmdir(qdir)
            os.unlink(qjournal_path)
        except OSError:
            pass
        return 2
    if os.environ.get("FLUX_TEST_KILL_AFTER_QUARANTINE_MOVE") == "1":
        os.kill(os.getppid(), signal.SIGKILL)
        os.kill(os.getpid(), signal.SIGKILL)
    qst2 = os.lstat(qdir)
    if (
        os.path.islink(qdir) or not os.path.isdir(qdir) or qst2.st_uid != os.getuid()
        or f"{qst2.st_dev}:{qst2.st_ino}" != qid
        or os.path.islink(qtgt) or not os.path.isdir(qtgt) or dev_ino(qtgt) != expected_id
    ):
        if libc.renameatx_np(-2, os.fsencode(qtgt), -2, os.fsencode(bundle_path), RENAME_EXCL) == 0:
            try:
                os.rmdir(qdir)
                os.unlink(qjournal_path)
            except OSError:
                pass
        sys.stderr.write(f"❌ Refusing quarantined removal of {bundle_path}: post-move identity mismatch; preserving replacement untouched.\n")
        return 2
    try:
        shutil.rmtree(qtgt, ignore_errors=False)
    except OSError:
        if libc.renameatx_np(-2, os.fsencode(qtgt), -2, os.fsencode(bundle_path), RENAME_EXCL) == 0:
            try:
                os.rmdir(qdir)
                os.unlink(qjournal_path)
            except OSError:
                pass
        return 3
    # B28-03: Only rmdir verified empty quarantine container (never recursive rmtree on qdir!).
    try:
        os.rmdir(qdir)
        os.unlink(qjournal_path)
    except OSError:
        sys.stderr.write(f"❌ Quarantine directory {qdir} was not empty after removing verified bundle; retaining {qjournal_path}.\n")
        return 2
    return 0


# B18-02, B22-02, B23-11: Validate recorded UID BEFORE the committed branch updates user-specific
# state, cleans staging, or retires the journal!
if phase == "committed":
    cur_uid = os.getuid()
    txn_disk_uid = os.lstat(txn_path).st_uid
    if (owner_uid_str and owner_uid_str != str(cur_uid)) or (not owner_uid_str and txn_disk_uid != cur_uid):
        sys.exit(
            f"❌ Committed transaction journal {txn_path} belongs to uid={owner_uid_str or txn_disk_uid} "
            f"(current uid={cur_uid}); refusing user-specific finalization and preserving {txn_path} untouched."
        )
    if ql_base_seq_str:
        import secrets as _secrets
        state_existed = os.path.lexists(commit_state_path)
        cur_seq = 0
        cur_epoch = ""
        last_target = ""
        last_writer = "dev"
        last_tx = ""
        existing_pc = None
        if state_existed:
            if os.path.islink(commit_state_path) or not os.path.isfile(commit_state_path):
                sys.exit(f"❌ Invalid Quick Look user commit state path {commit_state_path}")
            cs_obj = json.loads(commit_state_path.read_text(encoding="utf-8"))
            if not isinstance(cs_obj, dict) or type(cs_obj.get("commit_seq")) is not int or cs_obj["commit_seq"] < 0:
                sys.exit(f"❌ Corrupt Quick Look user commit state {commit_state_path}")
            cur_seq = cs_obj["commit_seq"]
            cur_epoch = cs_obj.get("epoch") if isinstance(cs_obj.get("epoch"), str) else ""
            last_target = cs_obj.get("last_target") if isinstance(cs_obj.get("last_target"), str) else ""
            last_writer = cs_obj.get("last_writer") if isinstance(cs_obj.get("last_writer"), str) else "dev"
            last_tx = cs_obj.get("last_tx_id") if isinstance(cs_obj.get("last_tx_id"), str) else ""
            if isinstance(cs_obj.get("pending_commit"), dict):
                existing_pc = cs_obj["pending_commit"]
        # B24-04: Do NOT advance an unrelated live epoch when replaying a cleanup-only journal
        # from an older generation!
        if ql_base_epoch_str and cur_epoch and cur_epoch != ql_base_epoch_str:
            sys.stderr.write(
                f"ℹ️  Skipped advancing live Quick Look epoch {cur_epoch} for prior-epoch committed journal "
                f"({ql_base_epoch_str}; target={target_app}).\n"
            )
        else:
            base_int = int(ql_base_seq_str)
            absent_or_regressed = (not state_existed and (bool(ql_base_epoch_str) or base_int > 0)) or (state_existed and cur_seq < base_int)
            should_write = False
            next_seq = cur_seq
            if absent_or_regressed:
                # B25-06: Rebuild deleted/regressed coordination state on a fresh epoch at >= base + 1!
                cur_epoch = _secrets.token_hex(16)
                next_seq = max(cur_seq, base_int) + 1
                should_write = True
                sys.stderr.write(
                    f"ℹ️  Rebuilt absent/regressed Quick Look coordination state on fresh epoch {cur_epoch} (commit_seq={next_seq}).\n"
                )
            elif not (rec_tx_id and last_tx == rec_tx_id) and cur_seq <= base_int:
                if not cur_epoch:
                    cur_epoch = _secrets.token_hex(16)
                next_seq = max(cur_seq, base_int) + 1
                should_write = True
            if should_write:
                next_pc = existing_pc
                if isinstance(next_pc, dict):
                    pc_tx = next_pc.get("tx_id") if isinstance(next_pc.get("tx_id"), str) else ""
                    if not rec_tx_id or not pc_tx or pc_tx == rec_tx_id:
                        next_pc = None
                cs_payload = {
                    "schema_version": 2,
                    "epoch": cur_epoch,
                    "commit_seq": next_seq,
                    "last_target": target_app,
                    "last_writer": "dev",
                    "last_tx_id": rec_tx_id or last_tx,
                    "pending_commit": next_pc,
                }
                fd_cs, tmp_cs = tempfile.mkstemp(prefix=".ql-commit.", suffix=".tmp", dir=str(commit_state_path.parent))
                try:
                    with os.fdopen(fd_cs, "w", encoding="utf-8") as fh_cs:
                        fh_cs.write(json.dumps(cs_payload, sort_keys=True) + "\n")
                        fh_cs.flush()
                        os.fsync(fh_cs.fileno())
                    os.replace(tmp_cs, commit_state_path)
                except BaseException:
                    try:
                        os.unlink(tmp_cs)
                    except OSError:
                        pass
                    raise
                _dfd_cs = os.open(str(commit_state_path.parent), os.O_RDONLY)
                try:
                    os.fsync(_dfd_cs)
                finally:
                    os.close(_dfd_cs)
    def _record_retained_stage_audit(retired_phase: str, clean_code: int) -> None:
        if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_RECORD") == "1":
            sys.exit(f"❌ Injected failure writing retained-staging audit record for {stage_dir}; retaining {txn_path}.")
        parent_dir = os.path.dirname(os.path.abspath(str(txn_path)))
        base = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.basename(stage_dir or "stage")).lstrip(".") or "stage"
        record_path = os.path.join(parent_dir, f".flux-retained-stage-{base}.json")
        if os.path.islink(record_path) or (os.path.exists(record_path) and not os.path.isfile(record_path)):
            sys.exit(f"❌ Refusing to overwrite non-regular retained-stage audit path {record_path}; retaining {txn_path}.")
        payload = {
            "schema_version": 1,
            "writer": "dev",
            "retained_stage_dir": stage_dir,
            "retained_stage_dir_id": stage_dir_id,
            "reason": "ambiguous_or_unverified_stage_entries",
            "cleanup_exit_code": int(clean_code),
            "retired_phase": retired_phase,
            "target_app": target_app,
            "tx_id": rec_tx_id,
            "owner_uid": owner_uid_str,
            "staged_id": staged_id,
            "backup_id": bak_id,
            "retired_at_epoch": int(time.time()),
        }
        fd_r, tmp_r = tempfile.mkstemp(prefix=f".flux-retained-stage-{base}.", suffix=".tmp", dir=parent_dir)
        try:
            os.fchmod(fd_r, 0o600)
            with os.fdopen(fd_r, "w", encoding="utf-8") as fh_r:
                fh_r.write(json.dumps(payload, sort_keys=True) + "\n")
                fh_r.flush()
                if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_FILE_SYNC") == "1":
                    raise OSError(errno.EIO, "injected retained-stage file sync failure")
                os.fsync(fh_r.fileno())
            os.replace(tmp_r, record_path)
            if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_DIR_SYNC") == "1":
                raise OSError(errno.EIO, "injected retained-stage directory sync failure")
            dfd = os.open(parent_dir, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except BaseException as exc:
            try:
                os.unlink(tmp_r)
            except OSError:
                pass
            sys.exit(f"❌ Failed to persist retained-stage audit record {record_path} ({exc}); retaining {txn_path}.")
        sys.stderr.write(f"ℹ️  Recorded retained staging directory audit trail at {record_path} (stage={stage_dir}, rc={clean_code}).\n")

    clean_rc = cleanup_verified_stage_dir(allow_previous_backup=(init_state == "present" and bool(bak_id)))
    if clean_rc in (3, 4):
        sys.exit(f"❌ Owned staging cleanup failed or stage identity mismatched for committed transaction {txn_path} (rc={clean_rc}); retaining cleanup journal.")
    if clean_rc != 0 and stage_dir and os.path.lexists(os.path.join(stage_dir, "previous.app")):
        sys.exit(f"❌ Committed staging directory {stage_dir} still holds previous.app and could not be verified clean (rc={clean_rc}); retaining {stage_dir} and cleanup journal {txn_path}.")
    if clean_rc != 0:
        _record_retained_stage_audit("committed", clean_rc)
    try:
        txn_path.unlink()
    except FileNotFoundError:
        pass
    except OSError as exc:
        sys.exit(f"❌ Could not retire committed transaction journal {txn_path}: {exc}")
    sys.stderr.write(f"ℹ️  Finalized cleanup for already-committed installation journal {txn_path}.\n")
    print("TXN_HAS_POST_STEPS=false")
    raise SystemExit(0)


def is_valid_flux_bundle(path: str) -> bool:
    if not os.path.isdir(path) or os.path.islink(path):
        return False
    info_p = Path(path) / "Contents/Info.plist"
    if not info_p.is_file() or os.path.islink(info_p):
        return False
    try:
        return plistlib.loads(info_p.read_bytes()).get("CFBundleIdentifier") == "com.xykong.Markdown"
    except Exception:
        return False


def persist_updated_txn(updated: dict) -> None:
    updated = dict(updated)
    updated["schema_version"] = 2
    updated["writer"] = "dev"
    updated["initial_target_state"] = init_state
    fd, tmp = tempfile.mkstemp(prefix=".txn.", suffix=".tmp", dir=str(txn_path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(updated, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, txn_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    _dfd_txn = os.open(str(txn_path.parent), os.O_RDONLY)
    try:
        os.fsync(_dfd_txn)
    finally:
        os.close(_dfd_txn)


def resolve_verified_backup_source() -> str:
    # Support recovery even if SIGKILL hit inside RENAME_SWAP right before `staged` was renamed to `previous.app`!
    candidates = [bak]
    if staged_path and staged_path != bak:
        candidates.append(staged_path)
    for cand in candidates:
        if cand and os.path.isdir(cand) and not os.path.islink(cand) and dev_ino(cand) == bak_id and is_valid_flux_bundle(cand):
            return cand
    sys.exit(f"❌ Interrupted installation backup {bak} (id={bak_id}) is missing or invalid; retaining transaction record {txn_path}.")


def emit_post_steps(record: dict, *, cleanup_stage_if_done: bool = False) -> None:
    has_post = any(
        record.get(k) is True
        for k in (
            "reregister_pending",
            "ql_prefs_pending",
            "ql_election_pending",
            "editor_restore_pending",
            "superseded_live_roles_pending",
        )
    )
    if not has_post:
        rb_slot_done = str(record.get("rollback_slot") or "")
        if rb_slot_done and os.path.lexists(rb_slot_done):
            if os.path.islink(rb_slot_done) or not staged_id or dev_ino(rb_slot_done) != staged_id:
                sys.exit(
                    f"❌ Refusing to remove rollback slot {rb_slot_done}: identity does not match recorded staged_id "
                    f"({staged_id}); preserving {rb_slot_done} and {txn_path} untouched."
                )
        # B20-01 & R40 F-01: Persist and read back a terminal rollback record with all pending flags cleared
        # BEFORE deleting any replay inputs / staging directory!
        already_terminal = (
            record.get("phase") == "rollback"
            and record.get("bundle_pending") is False
            and record.get("reregister_pending") is False
            and record.get("ql_prefs_pending") is False
            and record.get("ql_election_pending") is False
            and record.get("editor_restore_pending", False) is False
            and record.get("superseded_live_roles_pending", False) is False
        )
        if not already_terminal:
            if os.environ.get("FLUX_TEST_FAIL_ROLLBACK_TXN") == "1":
                sys.exit(f"❌ Failed to persist terminal rollback completion record {txn_path}; retaining staging inputs.")
            term_rec = dict(record)
            term_rec["phase"] = "rollback"
            term_rec["bundle_pending"] = False
            term_rec["reregister_pending"] = False
            term_rec["ql_prefs_pending"] = False
            term_rec["ql_election_pending"] = False
            term_rec["editor_restore_pending"] = False
            term_rec["superseded_live_roles_pending"] = False
            persist_updated_txn(term_rec)
            rb_check = json.loads(txn_path.read_text(encoding="utf-8"))
            if (
                rb_check.get("phase") != "rollback"
                or rb_check.get("bundle_pending") is not False
                or rb_check.get("reregister_pending") is not False
                or rb_check.get("ql_prefs_pending") is not False
                or rb_check.get("ql_election_pending") is not False
                or rb_check.get("editor_restore_pending") is not False
                or rb_check.get("superseded_live_roles_pending", False) is not False
            ):
                sys.exit(f"❌ Terminal rollback record readback mismatch at {txn_path}; retaining staging inputs.")
        if rb_slot_done and os.path.lexists(rb_slot_done):
            rb_pdir = os.path.dirname(os.path.abspath(rb_slot_done))
            rb_pid = stage_dir_id if stage_dir and os.path.realpath(rb_pdir) == os.path.realpath(stage_dir) else ""
            if remove_verified_bundle_quarantined_py(rb_slot_done, staged_id, rb_pdir, rb_pid) != 0:
                sys.exit(f"❌ Refusing to retire journal {txn_path}: rollback slot {rb_slot_done} failed quarantined removal verification.")
        if cleanup_stage_if_done:
            clean_rc = cleanup_verified_stage_dir(allow_previous_backup=False)
            if clean_rc in (3, 4):
                sys.exit(f"❌ Owned staging cleanup failed or stage identity mismatched during rollback retirement (rc={clean_rc}); retaining cleanup journal {txn_path}.")
            if clean_rc != 0:
                if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_RECORD") == "1":
                    sys.exit(f"❌ Injected failure writing retained-staging audit record for {stage_dir}; retaining {txn_path}.")
                parent_dir = os.path.dirname(os.path.abspath(str(txn_path)))
                base = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.basename(stage_dir or "stage")).lstrip(".") or "stage"
                record_path = os.path.join(parent_dir, f".flux-retained-stage-{base}.json")
                if os.path.islink(record_path) or (os.path.exists(record_path) and not os.path.isfile(record_path)):
                    sys.exit(f"❌ Refusing to overwrite non-regular retained-stage audit path {record_path}; retaining {txn_path}.")
                payload = {
                    "schema_version": 1,
                    "writer": "dev",
                    "retained_stage_dir": stage_dir,
                    "retained_stage_dir_id": stage_dir_id,
                    "reason": "ambiguous_or_unverified_stage_entries",
                    "cleanup_exit_code": int(clean_rc),
                    "retired_phase": "rollback",
                    "target_app": target_app,
                    "tx_id": rec_tx_id,
                    "owner_uid": owner_uid_str,
                    "staged_id": staged_id,
                    "backup_id": bak_id,
                    "retired_at_epoch": int(time.time()),
                }
                fd_r, tmp_r = tempfile.mkstemp(prefix=f".flux-retained-stage-{base}.", suffix=".tmp", dir=parent_dir)
                try:
                    os.fchmod(fd_r, 0o600)
                    with os.fdopen(fd_r, "w", encoding="utf-8") as fh_r:
                        fh_r.write(json.dumps(payload, sort_keys=True) + "\n")
                        fh_r.flush()
                        if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_FILE_SYNC") == "1":
                            raise OSError(errno.EIO, "injected retained-stage file sync failure")
                        os.fsync(fh_r.fileno())
                    os.replace(tmp_r, record_path)
                    if os.environ.get("FLUX_TEST_FAIL_RETAINED_STAGE_DIR_SYNC") == "1":
                        raise OSError(errno.EIO, "injected retained-stage directory sync failure")
                    dfd = os.open(parent_dir, os.O_RDONLY)
                    try:
                        os.fsync(dfd)
                    finally:
                        os.close(dfd)
                except BaseException as exc:
                    try:
                        os.unlink(tmp_r)
                    except OSError:
                        pass
                    sys.exit(f"❌ Failed to persist retained-stage audit record {record_path} ({exc}); retaining {txn_path}.")
                sys.stderr.write(f"ℹ️  Recorded retained staging directory audit trail at {record_path} (stage={stage_dir}, rc={clean_rc}).\n")
        if os.environ.get("FLUX_TEST_KILL_AFTER_POST_STAGE_CLEANUP") == "1":
            os._exit(137)
        if os.environ.get("FLUX_TEST_FAIL_TXN_UNLINK") == "1":
            sys.exit(f"❌ Failed to unlink terminal rollback journal {txn_path}; next run will retire it cleanly.")
        try:
            txn_path.unlink()
        except FileNotFoundError:
            pass
        except OSError as exc:
            sys.exit(f"❌ Failed to unlink terminal rollback journal {txn_path} ({exc}); next run will retire it cleanly.")
        print("TXN_HAS_POST_STEPS=false")
        return
    effective_uid = _normalize_journal_uid(record)
    if effective_uid != str(os.getuid()):
        sys.exit(
            f"❌ Interrupted rollback journal belongs to uid={effective_uid} (current uid={os.getuid()}); "
            f"refusing user-scoped recovery and retaining {txn_path} untouched."
        )
    record = dict(record)
    record["user_uid"] = effective_uid
    record["phase"] = "rollback"
    record["bundle_pending"] = False
    record["reregister_pending"] = bool(record.get("reregister_pending", False))
    record["ql_prefs_pending"] = bool(record.get("ql_prefs_pending", False))
    record["ql_election_pending"] = bool(record.get("ql_election_pending", False))
    record["editor_restore_pending"] = bool(record.get("editor_restore_pending", False))
    record["superseded_live_roles_pending"] = bool(record.get("superseded_live_roles_pending", False))
    if not record.get("rollback_slot") or not os.path.lexists(str(record.get("rollback_slot") or "")):
        rediscovered = find_unique_isolated_unconfirmed_slot()
        if rediscovered:
            record["rollback_slot"] = rediscovered
    if staged_path and not record.get("staged"):
        record["staged"] = staged_path
    persist_updated_txn(record)
    print("TXN_HAS_POST_STEPS=true")
    print(f"TXN_INIT_STATE={shlex.quote(init_state)}")
    print(f"TXN_REREG_PENDING={'true' if record.get('reregister_pending') else 'false'}")
    print(f"TXN_QL_PREFS_PENDING={'true' if record.get('ql_prefs_pending') else 'false'}")
    print(f"TXN_QL_ELEC_PENDING={'true' if record.get('ql_election_pending') else 'false'}")
    print(f"TXN_EDITOR_RESTORE_PENDING={'true' if record.get('editor_restore_pending') else 'false'}")
    print(f"TXN_SUPERSEDED_LIVE_ROLES_PENDING={'true' if record.get('superseded_live_roles_pending') else 'false'}")
    print(f"TXN_SUPERSEDED_LIVE_ROLES_FILE={shlex.quote(str(record.get('superseded_live_roles_file') or ''))}")
    print(f"TXN_EDITOR_BASELINE_MODE={shlex.quote(str(record.get('editor_baseline_mode') or ''))}")
    print(f"TXN_EDITOR_BASELINE_FILE={shlex.quote(str(record.get('editor_baseline_file') or ''))}")
    print(f"TXN_EDITOR_BASELINE_ID={shlex.quote(str(record.get('editor_baseline_id') or ''))}")
    print(f"TXN_EDITOR_BASELINE_SHA256={shlex.quote(str(record.get('editor_baseline_sha256') or ''))}")
    print(f"TXN_EDITOR_HELPER_BIN={shlex.quote(str(record.get('editor_helper_bin') or ''))}")
    print(f"TXN_EDITOR_HELPER_ID={shlex.quote(str(record.get('editor_helper_id') or ''))}")
    print(f"TXN_QL_PREFS_SNAP={shlex.quote(str(record.get('ql_prefs_snapshot') or ''))}")
    print(f"TXN_QL_PREFS_MARKER={shlex.quote(str(record.get('ql_prefs_write_marker') or ''))}")
    print(f"TXN_QL_ELEC_MARKER={shlex.quote(str(record.get('ql_election_write_marker') or ''))}")
    print(f"TXN_OWNER_UID={shlex.quote(effective_uid)}")
    print(f"TXN_ROLLBACK_SLOT={shlex.quote(str(record.get('rollback_slot') or ''))}")
    print(f"TXN_BACKUP_PATH={shlex.quote(str(record.get('backup') or bak))}")
    print(f"TXN_BACKUP_ID={shlex.quote(bak_id)}")
    print(f"TXN_STAGED_PATH={shlex.quote(str(record.get('staged') or staged_path))}")
    print(f"TXN_STAGED_ID={shlex.quote(staged_id)}")
    print(f"TXN_STAGE_DIR={shlex.quote(stage_dir)}")
    print(f"TXN_STAGE_DIR_ID={shlex.quote(stage_dir_id)}")
    print(f"TXN_QL_BASE_SEQ={shlex.quote(ql_base_seq_str)}")
    print(f"TXN_QL_BASE_EPOCH={shlex.quote(ql_base_epoch_str)}")
    print(f"TXN_TX_ID={shlex.quote(rec_tx_id)}")


def detect_pending_ql_on_disk(record: dict) -> dict:
    updated = dict(record)
    pm = str(updated.get("ql_prefs_write_marker") or "")
    em = str(updated.get("ql_election_write_marker") or "")
    # B22-04: A recorded write marker ALONE is sufficient to keep ql_prefs_pending=True because
    # it stores the per-write originals; dropping ql_prefs_snapshot must NEVER drop rollback!
    if pm and os.path.isfile(pm):
        updated["ql_prefs_pending"] = True
    if em and os.path.isfile(em):
        updated["ql_election_pending"] = True
    return updated


def find_unique_isolated_unconfirmed_slot() -> str:
    """R43 F-05 & R44 F-05: Rediscover a unique displaced staged bundle matching staged_id
    across backup (`previous.app`) and recovery (`rollback-recovered.app`, `rollback-recovered-*.app`,
    `.flux-unconfirmed-rollback-*.app`) slots inside verified `stage_dir` or target parent."""
    if not staged_id:
        return ""
    candidate_dirs = []
    if stage_dir and os.path.isdir(stage_dir) and not os.path.islink(stage_dir):
        try:
            sd_st = os.lstat(stage_dir)
            if (not stage_dir_id or f"{sd_st.st_dev}:{sd_st.st_ino}" == stage_dir_id) and sd_st.st_uid == os.getuid():
                candidate_dirs.append(stage_dir)
        except OSError:
            pass
    t_parent = os.path.dirname(target_app)
    if t_parent and os.path.isdir(t_parent) and not os.path.islink(t_parent):
        if not any(os.path.realpath(t_parent) == os.path.realpath(d) for d in candidate_dirs):
            candidate_dirs.append(t_parent)
    matches = []
    for cdir in candidate_dirs:
        try:
            entries = os.listdir(cdir)
        except OSError:
            continue
        is_stage = bool(stage_dir and os.path.realpath(cdir) == os.path.realpath(stage_dir))
        for name in entries:
            if name.startswith(".flux-unconfirmed-rollback-") and name.endswith(".app"):
                pass
            elif is_stage and (
                name in ("rollback-recovered.app", "previous.app")
                or (name.startswith("rollback-recovered-") and name.endswith(".app"))
            ):
                pass
            else:
                continue
            full = os.path.join(cdir, name)
            if os.path.islink(full) or not os.path.isdir(full):
                continue
            if dev_ino(full) == staged_id and is_valid_flux_bundle(full):
                matches.append(full)
    return matches[0] if len(matches) == 1 else ""


def isolate_and_remove_unconfirmed_absent_target(record: dict, *, keep_slot: bool = False) -> tuple[dict, str]:
    parent_dir = os.path.dirname(staged_path) if staged_path else os.path.dirname(target_app)
    if not os.path.isdir(parent_dir):
        parent_dir = os.path.dirname(target_app)
    rb_slot = os.path.join(parent_dir, f".flux-unconfirmed-rollback-{os.getpid()}.app")
    updated = detect_pending_ql_on_disk(record) if phase == "install" else dict(record)
    # R43 F-05: Persist a complete schema-v2 rollback record (with all required boolean flags
    # and the intended private rollback slot) BEFORE the exclusive rename so a kill immediately
    # after isolation never strands the only verified editor helper!
    updated["phase"] = "rollback"
    updated["bundle_pending"] = True
    updated["reregister_pending"] = bool(updated.get("reregister_pending", False))
    updated["ql_prefs_pending"] = bool(updated.get("ql_prefs_pending", False))
    updated["ql_election_pending"] = bool(updated.get("ql_election_pending", False))
    updated["editor_restore_pending"] = bool(updated.get("editor_restore_pending", False))
    updated["rollback_slot"] = rb_slot
    if staged_path and not updated.get("staged"):
        updated["staged"] = staged_path
    persist_updated_txn(updated)
    rc1 = libc.renameatx_np(-2, os.fsencode(target_app), -2, os.fsencode(rb_slot), RENAME_EXCL)
    if rc1 != 0:
        err = ctypes.get_errno()
        sys.exit(f"❌ Could not isolate unconfirmed bundle at {target_app} ({os.strerror(err)}); retaining {txn_path}.")
    if dev_ino(rb_slot) != staged_id:
        libc.renameatx_np(-2, os.fsencode(rb_slot), -2, os.fsencode(target_app), RENAME_EXCL)
        sys.exit(f"❌ Target {target_app} changed identity before rollback isolation; retaining {txn_path}.")
    if os.environ.get("FLUX_TEST_KILL_AFTER_ABSENT_ISOLATION") == "1":
        os._exit(137)
    if keep_slot:
        return updated, rb_slot
    exp_pid = stage_dir_id if stage_dir and os.path.realpath(parent_dir) == os.path.realpath(stage_dir) else ""
    if remove_verified_bundle_quarantined_py(rb_slot, staged_id, parent_dir, exp_pid) != 0:
        sys.exit(f"❌ Failed quarantined removal of isolated bundle {rb_slot}; retaining {txn_path}.")
    return updated, rb_slot


def restore_previous_over_staged(record: dict) -> dict:
    bak_src = resolve_verified_backup_source()
    # B19-07, B20-04, R43 F-03 & R44 F-05: Reserve and persist the exact `rollback_slot` BEFORE
    # either RENAME_SWAP or fallback RENAME_EXCL so a second interruption immediately after swap
    # or recovery restore NEVER strands the displaced staged reconciliation helper!
    rb_slot = record.get("rollback_slot") or os.path.join(os.path.dirname(bak_src), "rollback-recovered.app")
    if os.path.lexists(rb_slot):
        rb_slot = os.path.join(os.path.dirname(bak_src), f"rollback-recovered-{os.getpid()}.app")
    record = dict(record)
    if phase == "install":
        record = detect_pending_ql_on_disk(record)
        if os.path.isdir(os.path.join(bak_src, "Contents/PlugIns/MarkdownPreview.appex")) and (
            ql_reg_intent is not False or record.get("ql_prefs_pending") or record.get("ql_election_pending")
        ):
            record["reregister_pending"] = True
    record["phase"] = "rollback"
    record["bundle_pending"] = True
    record["reregister_pending"] = bool(record.get("reregister_pending", False))
    record["ql_prefs_pending"] = bool(record.get("ql_prefs_pending", False))
    record["ql_election_pending"] = bool(record.get("ql_election_pending", False))
    record["backup"] = bak_src
    record["rollback_slot"] = rb_slot
    if staged_path:
        record["staged"] = staged_path
    persist_updated_txn(record)

    # Optional deterministic test hook right between verifying backup/staged and performing the
    # recovery exchange, allowing B18-01 tests to simulate a third-party installer replacing target.
    ready_f = os.environ.get("FLUX_TEST_RECOVERY_READY_FILE")
    release_f = os.environ.get("FLUX_TEST_RECOVERY_RELEASE_FILE")
    if ready_f:
        Path(ready_f).write_text("ready\n", encoding="utf-8")
    if release_f:
        import time as _t
        _dl = _t.monotonic() + 10.0
        while _t.monotonic() < _dl and not Path(release_f).exists():
            _t.sleep(0.02)

    restored = False
    if os.environ.get("FLUX_TEST_DISABLE_RENAME_SWAP") != "1":
        # B23-05: Re-verify BOTH backup and target identities immediately BEFORE RENAME_SWAP!
        if not bak_id or not staged_id or dev_ino(bak_src) != bak_id or dev_ino(target_app) != staged_id:
            sys.exit(
                f"❌ Target {target_app} or backup {bak_src} changed concurrently before rollback swap "
                f"(expected bak_id={bak_id}, staged_id={staged_id}); refusing swap and retaining {txn_path} untouched."
            )
        post_ready = os.environ.get("FLUX_TEST_SWAP_POST_PRECHECK_READY_FILE")
        post_rel = os.environ.get("FLUX_TEST_SWAP_POST_PRECHECK_RELEASE_FILE")
        if post_ready:
            Path(post_ready).write_text("ready\n", encoding="utf-8")
        if post_rel:
            import time as _t2
            _dl2 = _t2.monotonic() + 10.0
            while _t2.monotonic() < _dl2 and not Path(post_rel).exists():
                _t2.sleep(0.02)
        if libc.renameatx_np(-2, os.fsencode(bak_src), -2, os.fsencode(target_app), RENAME_SWAP) == 0:
            if os.environ.get("FLUX_TEST_KILL_AFTER_RECOVERY_SWAP_BEFORE_SLOT_MOVE") == "1":
                os._exit(137)
            new_target_id = dev_ino(target_app)
            displaced_id = dev_ino(bak_src)
            # B18-01, B23-02, B23-05, R44 F-05 & R45 F-07: Verify BOTH sides of RENAME_SWAP before
            # quarantined deletion, preserving displaced staged helper whenever editor recovery,
            # superseded-role recovery, or re-registration could require a capable helper!
            if new_target_id == bak_id and staged_id and displaced_id == staged_id:
                needs_helper_retention = (
                    record.get("editor_restore_pending") is True
                    or record.get("superseded_live_roles_pending") is True
                    or record.get("reregister_pending") is True
                    or record.get("ql_registration_intent") is not False
                )
                if needs_helper_retention:
                    if os.path.lexists(rb_slot):
                        rb_slot = os.path.join(os.path.dirname(bak_src), f"rollback-recovered-{os.getpid()}.app")
                        record = dict(record)
                        record["rollback_slot"] = rb_slot
                        persist_updated_txn(record)
                    if libc.renameatx_np(-2, os.fsencode(bak_src), -2, os.fsencode(rb_slot), RENAME_EXCL) == 0 and dev_ino(rb_slot) == staged_id:
                        record = dict(record)
                        record["rollback_slot"] = rb_slot
                    else:
                        sys.exit(f"❌ Could not preserve displaced staged bundle {bak_src} for pending editor recovery; retaining {txn_path} untouched.")
                else:
                    bak_pdir = os.path.dirname(os.path.abspath(bak_src))
                    bak_pid = stage_dir_id if stage_dir and os.path.realpath(bak_pdir) == os.path.realpath(stage_dir) else ""
                    if remove_verified_bundle_quarantined_py(bak_src, staged_id, bak_pdir, bak_pid) != 0:
                        sys.exit(f"❌ Displaced bundle {bak_src} failed quarantined removal after rollback swap; preserving {bak_src} and {txn_path} untouched.")
                    record = dict(record)
                    record["rollback_slot"] = ""
                restored = True
                sys.stderr.write("ℹ️  Recovered previous FluxMarkdown bundle atomically via RENAME_SWAP.\n")
            else:
                undo_note = "undo skipped (identities ambiguous)"
                if new_target_id and displaced_id:
                    if dev_ino(target_app) == new_target_id and dev_ino(bak_src) == displaced_id:
                        if libc.renameatx_np(-2, os.fsencode(bak_src), -2, os.fsencode(target_app), RENAME_SWAP) == 0:
                            if dev_ino(target_app) == displaced_id and dev_ino(bak_src) == new_target_id:
                                undo_note = f"reversed swap so bundle ({displaced_id}) stays at {target_app} and bundle ({new_target_id}) stays at {bak_src}"
                            else:
                                undo_note = f"reverse swap completed with changed identities; inspect {target_app} and {bak_src}"
                        else:
                            undo_note = f"reverse swap failed; inspect {target_app} and {bak_src}"
                sys.exit(
                    f"❌ Target {target_app} or backup {bak_src} changed concurrently before rollback swap "
                    f"(expected target={bak_id} displaced={staged_id}, got target={new_target_id or 'absent'} displaced={displaced_id or 'absent'}); "
                    f"refusing deletion ({undo_note}); retaining {txn_path} untouched."
                )
    if not restored:
        if os.path.lexists(rb_slot):
            rb_slot = os.path.join(os.path.dirname(bak_src), f"rollback-recovered-{os.getpid()}.app")
        rc1 = libc.renameatx_np(-2, os.fsencode(target_app), -2, os.fsencode(rb_slot), RENAME_EXCL)
        if rc1 != 0:
            err = ctypes.get_errno()
            sys.exit(f"❌ Could not isolate unconfirmed bundle at {target_app} ({os.strerror(err)}); retaining {txn_path}.")
        # B18-01 (P0): Verify the isolated object matches staged_id BEFORE restoring backup or deleting!
        iso_id = dev_ino(rb_slot)
        if not staged_id or iso_id != staged_id:
            undo_rc = libc.renameatx_np(-2, os.fsencode(rb_slot), -2, os.fsencode(target_app), RENAME_EXCL)
            if undo_rc == 0 and dev_ino(target_app) == iso_id:
                sys.exit(
                    f"❌ Target {target_app} changed concurrently before fallback rollback "
                    f"(expected staged_id={staged_id}, isolated {iso_id or 'absent'}); "
                    f"restored intervening bundle at {target_app}, preserved backup at {bak_src}, retaining {txn_path}."
                )
            sys.exit(
                f"❌ Target {target_app} changed concurrently before fallback rollback "
                f"(expected staged_id={staged_id}, isolated {iso_id or 'absent'}); "
                f"preserving intervening bundle untouched at {rb_slot} and backup at {bak_src}, retaining {txn_path}."
            )
        rc2 = libc.renameatx_np(-2, os.fsencode(bak_src), -2, os.fsencode(target_app), RENAME_EXCL)
        if rc2 != 0:
            err = ctypes.get_errno()
            sys.exit(f"❌ Could not restore verified backup {bak_src} -> {target_app} ({os.strerror(err)}); retaining {txn_path}.")
        if dev_ino(target_app) != bak_id:
            sys.exit(f"❌ Restored {target_app} identity mismatch during recovery; retaining {txn_path}.")
        record = dict(record)
        record["rollback_slot"] = rb_slot
        sys.stderr.write("ℹ️  Recovered previous FluxMarkdown bundle from interrupted transaction.\n")
    if os.environ.get("FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE") == "1":
        os._exit(137)
    return record


# Handle originally absent target (fresh install interrupted or rollback pending QL restoration — B17-17).
if init_state == "absent":
    if not os.path.lexists(target_app):
        rec = detect_pending_ql_on_disk(rec) if phase == "install" else rec
        # R43 F-05: Recover a unique isolated `.flux-unconfirmed-rollback-*.app` matching staged_id
        # if an older journal was interrupted after isolation and before persisting rollback_slot.
        if not rec.get("rollback_slot"):
            recovered_slot = find_unique_isolated_unconfirmed_slot()
            if recovered_slot:
                rec = dict(rec)
                rec["rollback_slot"] = recovered_slot
        emit_post_steps(rec, cleanup_stage_if_done=True)
        raise SystemExit(0)
    cur_target_id = dev_ino(target_app)
    if staged_id and cur_target_id == staged_id and is_valid_flux_bundle(target_app):
        keep_ed_slot = bool(rec.get("editor_restore_pending"))
        rec, isolated_slot = isolate_and_remove_unconfirmed_absent_target(rec, keep_slot=keep_ed_slot)
        rec["rollback_slot"] = isolated_slot
        if keep_ed_slot:
            sys.stderr.write("ℹ️  Isolated unconfirmed FluxMarkdown bundle from interrupted fresh install pending Markdown editor recovery.\n")
        else:
            sys.stderr.write("ℹ️  Removed unconfirmed FluxMarkdown bundle from interrupted fresh install.\n")
        rec = detect_pending_ql_on_disk(rec) if phase == "install" else rec
        emit_post_steps(rec, cleanup_stage_if_done=True)
        raise SystemExit(0)
    sys.exit(
        f"❌ Foreign or unrecognized object occupies {target_app} (id={cur_target_id or 'unknown'}) while interrupted fresh-install "
        f"transaction {txn_path} is pending; retaining {txn_path} untouched. Remove the obstruction and retry."
    )

# Originally present target:
if not os.path.lexists(target_app):
    bak_src = resolve_verified_backup_source()
    if phase == "install":
        rec = detect_pending_ql_on_disk(rec)
        # B22-08: Conservatively re-register verified previous appex whenever registration intent
        # was persisted, is indeterminate (legacy record without explicit false), or QL markers exist!
        if os.path.isdir(os.path.join(bak_src, "Contents/PlugIns/MarkdownPreview.appex")) and (
            ql_reg_intent is not False or rec.get("ql_prefs_pending") or rec.get("ql_election_pending")
        ):
            rec["reregister_pending"] = True
    rec = dict(rec)
    rec["phase"] = "rollback"
    rec["bundle_pending"] = True
    rec["reregister_pending"] = bool(rec.get("reregister_pending", False))
    rec["ql_prefs_pending"] = bool(rec.get("ql_prefs_pending", False))
    rec["ql_election_pending"] = bool(rec.get("ql_election_pending", False))
    rec["backup"] = bak_src
    if staged_path:
        rec["staged"] = staged_path
    persist_updated_txn(rec)
    rc = libc.renameatx_np(-2, os.fsencode(bak_src), -2, os.fsencode(target_app), RENAME_EXCL)
    if rc != 0:
        err = ctypes.get_errno()
        sys.exit(f"❌ Failed to restore interrupted installation backup {bak_src} -> {target_app} ({os.strerror(err)}); retaining {txn_path}.")
    if dev_ino(target_app) != bak_id:
        sys.exit(f"❌ Restored {target_app} identity mismatch after recovery; retaining {txn_path}.")
    sys.stderr.write(f"ℹ️  Recovered previous FluxMarkdown bundle from interrupted {phase} transaction.\n")
    if os.environ.get("FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE") == "1":
        os._exit(137)
    emit_post_steps(rec, cleanup_stage_if_done=True)
    raise SystemExit(0)

# B15-11, B17-04, B26-05 & R44 F-05: Target exists — positively classify its dev:ino against backup_id / staged_id!
def cleanup_post_swap_displaced_staged_in_backup_slot(record: dict) -> dict:
    """B26-05 & R44 F-05: When target already holds restored bak_id and `bak` inside our verified
    private stage_dir holds the displaced unconfirmed staged_id (interrupted immediately after
    rollback RENAME_SWAP), preserve it into `rollback_slot` if editor/superseded-role recovery is
    still pending; otherwise quarantine and remove ONLY that exact verified object!"""
    if not bak or not staged_id or not bak_id or staged_id == bak_id or not stage_dir or not stage_dir_id:
        return record
    if not os.path.lexists(bak) or os.path.islink(bak):
        return record
    bak_pdir = os.path.dirname(os.path.abspath(bak))
    if os.path.realpath(bak_pdir) != os.path.realpath(stage_dir) or dev_ino(bak_pdir) != stage_dir_id:
        return record
    if dev_ino(bak) != staged_id:
        return record
    needs_helper_retention = (
        record.get("editor_restore_pending") is True
        or record.get("superseded_live_roles_pending") is True
        or record.get("reregister_pending") is True
        or record.get("ql_registration_intent") is not False
    )
    if needs_helper_retention:
        updated = dict(record)
        target_slot = str(updated.get("rollback_slot") or "") or os.path.join(bak_pdir, "rollback-recovered.app")
        if os.path.lexists(target_slot) and dev_ino(target_slot) != staged_id:
            target_slot = os.path.join(bak_pdir, f"rollback-recovered-{os.getpid()}.app")
        if not os.path.lexists(target_slot):
            if libc.renameatx_np(-2, os.fsencode(bak), -2, os.fsencode(target_slot), RENAME_EXCL) == 0 and dev_ino(target_slot) == staged_id:
                updated["rollback_slot"] = target_slot
                persist_updated_txn(updated)
                return updated
            sys.exit(
                f"❌ Failed to preserve post-swap displaced staged helper {bak} -> {target_slot}; "
                f"retaining {bak} and {txn_path} untouched."
            )
        updated["rollback_slot"] = target_slot if dev_ino(target_slot) == staged_id else bak
        persist_updated_txn(updated)
        return updated
    if remove_verified_bundle_quarantined_py(bak, staged_id, stage_dir, stage_dir_id) != 0:
        sys.exit(
            f"❌ Failed quarantined removal of post-swap displaced staged bundle {bak}; "
            f"retaining {bak} and {txn_path} untouched."
        )
    return record


cur_target_id = dev_ino(target_app)
if phase == "rollback":
    if cur_target_id == bak_id and is_valid_flux_bundle(target_app):
        rec = cleanup_post_swap_displaced_staged_in_backup_slot(rec)
        emit_post_steps(rec, cleanup_stage_if_done=True)
        raise SystemExit(0)
    if staged_id and cur_target_id == staged_id and is_valid_flux_bundle(target_app):
        rec = restore_previous_over_staged(rec)
        emit_post_steps(rec, cleanup_stage_if_done=True)
        raise SystemExit(0)
    sys.exit(
        f"❌ Foreign or unrecognized object occupies {target_app} (id={cur_target_id or 'unknown'}) while interrupted rollback backup "
        f"{bak} (id={bak_id}) is pending; retaining {txn_path} and backup untouched. Remove the obstruction and retry."
    )

# Forward install phase (B17-04, B18-16 & R44 F-02):
# - If target is STILL the original backup_id, placement never happened -> only replay any QL markers if present,
#   clean up the verified abandoned staging directory, then retire journal.
# - If target is the unconfirmed staged_id -> hard stop hit BEFORE registration finished! Roll back to verified
#   backup_id, and ONLY mark reregister_pending when ql_registration_intent is not False or QL markers exist!
if cur_target_id == bak_id and is_valid_flux_bundle(target_app):
    rec = cleanup_post_swap_displaced_staged_in_backup_slot(rec)
    rec = detect_pending_ql_on_disk(rec)
    emit_post_steps(rec, cleanup_stage_if_done=True)
    raise SystemExit(0)
if staged_id and cur_target_id == staged_id and is_valid_flux_bundle(target_app):
    rec = restore_previous_over_staged(rec)
    rec = detect_pending_ql_on_disk(rec)
    if os.path.isdir(os.path.join(target_app, "Contents/PlugIns/MarkdownPreview.appex")) and (
        ql_reg_intent is not False or rec.get("ql_prefs_pending") or rec.get("ql_election_pending")
    ):
        rec["reregister_pending"] = True
    emit_post_steps(rec, cleanup_stage_if_done=True)
    raise SystemExit(0)

sys.exit(
    f"❌ Foreign or unrecognized object occupies {target_app} (id={cur_target_id or 'unknown'}) while interrupted installation backup "
    f"{bak} (id={bak_id}) is pending; retaining {txn_path} and backup untouched. Remove the obstruction and retry."
)
PY_TXN_REC
    ); then
        return 1
    fi

    local TXN_HAS_POST_STEPS=false
    local TXN_INIT_STATE="present"
    local TXN_REREG_PENDING=false
    local TXN_QL_PREFS_PENDING=false
    local TXN_QL_ELEC_PENDING=false
    local TXN_EDITOR_RESTORE_PENDING=false
    local TXN_SUPERSEDED_LIVE_ROLES_PENDING=false
    local TXN_SUPERSEDED_LIVE_ROLES_FILE=""
    local TXN_EDITOR_BASELINE_MODE=""
    local TXN_EDITOR_BASELINE_FILE=""
    local TXN_EDITOR_BASELINE_ID=""
    local TXN_EDITOR_BASELINE_SHA256=""
    local TXN_EDITOR_HELPER_BIN=""
    local TXN_EDITOR_HELPER_ID=""
    local TXN_QL_PREFS_SNAP=""
    local TXN_QL_PREFS_MARKER=""
    local TXN_QL_ELEC_MARKER=""
    local TXN_OWNER_UID=""
    local TXN_ROLLBACK_SLOT=""
    local TXN_BACKUP_PATH=""
    local TXN_BACKUP_ID=""
    local TXN_STAGED_PATH=""
    local TXN_STAGED_ID=""
    local TXN_STAGE_DIR=""
    local TXN_STAGE_DIR_ID=""
    local TXN_QL_BASE_SEQ=""
    local TXN_QL_BASE_EPOCH=""
    local TXN_TX_ID=""
    eval "$rec_exports"

    if [ "$TXN_HAS_POST_STEPS" != "true" ]; then
        return 0
    fi

    # B16-03, B18-01, B22-07, B23-02, B32-08, R40 F-01: Validate owner UID BEFORE ALL user-scoped
    # post-steps, reconcile any pending Markdown editor restoration BEFORE retiring TXN_ROLLBACK_SLOT
    # (so the verified staged helper remains available even after an interrupted fresh install!),
    # then reconcile re-registration and Quick Look preference/election journals!
    local cur_uid
    cur_uid=$(id -u)
    local all_post_ok=true

    if ! [[ "$TXN_OWNER_UID" =~ ^[0-9]+$ ]] || [ "$TXN_OWNER_UID" != "$cur_uid" ]; then
        echo "❌ Interrupted rollback journal belongs to uid=${TXN_OWNER_UID:-unknown} (current uid=$cur_uid); refusing user-scoped recovery and retaining $TXN_FILE." >&2
        return 1
    fi

    # R43 F-04 & R44 F-01: Evaluate user-scoped supersession BEFORE re-registration and editor
    # reconciliation. When superseded (`ed_sup_rc == 0`), durably persist the validated newer roles
    # AND `superseded_live_roles_pending=true` BEFORE calling `lsregister -f`; stop BEFORE
    # registration on inconclusive coordination (`ed_sup_rc == 2`) or failed role capture; restore
    # AND verify readback after every attempt (including partial failures), retaining the capture
    # until verified!
    local ed_sup_rc=1
    if [ -n "${TXN_QL_BASE_SEQ:-}" ] || [ -n "${TXN_QL_BASE_EPOCH:-}" ]; then
        ed_sup_rc=0
        ql_rollback_superseded_by_later_commit "$TXN_QL_BASE_SEQ" "$TXN_QL_BASE_EPOCH" || ed_sup_rc=$?
    fi

    _validate_superseded_roles_json_file() {
        local p="$1"
        [ -n "$p" ] && [ -f "$p" ] && [ ! -L "$p" ] || return 1
        python3 - "$p" "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TARGET_APP" "$TXN_OWNER_UID" <<'PY_VAL_SUP_ROLES' >/dev/null 2>&1
import json, os, stat, sys
from pathlib import Path

p, stage_dir, stage_dir_id, target_app, owner_uid_s = sys.argv[1:6]
if not stage_dir or not stage_dir_id:
    raise SystemExit(1)
try:
    sst = os.lstat(stage_dir)
    pst = os.lstat(p)
except OSError:
    raise SystemExit(1)
if not stat.S_ISDIR(sst.st_mode) or os.path.islink(stage_dir):
    raise SystemExit(1)
if not stat.S_ISREG(pst.st_mode) or os.path.islink(p):
    raise SystemExit(1)
if os.path.realpath(os.path.dirname(os.path.abspath(stage_dir))) != os.path.realpath(os.path.dirname(os.path.abspath(target_app))):
    raise SystemExit(1)
if not os.path.basename(stage_dir).startswith(".flux-dev-install."):
    raise SystemExit(1)
if f"{sst.st_dev}:{sst.st_ino}" != stage_dir_id:
    raise SystemExit(1)
cur_uid = os.getuid()
if sst.st_uid != cur_uid or pst.st_uid != cur_uid or (owner_uid_s.isdigit() and int(owner_uid_s) != sst.st_uid):
    raise SystemExit(1)
if os.path.realpath(os.path.dirname(os.path.abspath(p))) != os.path.realpath(stage_dir):
    raise SystemExit(1)
obj = json.loads(Path(p).read_text(encoding="utf-8"))
if not isinstance(obj, dict) or obj.get("format") != "role-handlers" or type(obj.get("schemaVersion")) is not int or obj.get("schemaVersion") != 1:
    raise SystemExit(1)
roles = obj.get("roles")
if not isinstance(roles, dict):
    raise SystemExit(1)
for uti, rm in roles.items():
    if not isinstance(uti, str) or not uti or not isinstance(rm, dict):
        raise SystemExit(1)
    for rk, rv in rm.items():
        if rk not in ("all", "viewer", "editor") or not isinstance(rv, str) or not rv.strip():
            raise SystemExit(1)
PY_VAL_SUP_ROLES
    }

    _reconcile_and_verify_superseded_roles() {
        local baseline_p="$1"
        local helper_bin="$2"
        _validate_superseded_roles_json_file "$baseline_p" || return 1
        [ -n "$helper_bin" ] && [ -x "$helper_bin" ] || return 1
        local cls=""
        cls=$(classify_dev_editor_baseline_file "$baseline_p")
        if [ "$cls" = "no-prior" ]; then
            return 0
        elif [ "$cls" != "needs-restore" ]; then
            return 1
        fi
        local rrc=0
        reconcile_dev_editor_baseline_roles "$baseline_p" "native-roles" "$TXN_STAGE_DIR" "$helper_bin" || rrc=$?
        if [ "$rrc" -eq 125 ]; then
            return 125
        fi
        [ "$rrc" -eq 0 ]
    }

    _checkpoint_txn_dev() {
        write_rollback_txn_verified "false" "$TXN_REREG_PENDING" "$TXN_QL_PREFS_PENDING" "$TXN_QL_ELEC_PENDING" \
            "$TXN_BACKUP_PATH" "$TXN_BACKUP_ID" "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" \
            "$TXN_QL_PREFS_SNAP" "$TXN_QL_PREFS_MARKER" "$TXN_QL_ELEC_MARKER" "$TXN_OWNER_UID" "$TXN_INIT_STATE" \
            "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TXN_STAGED_PATH" "$TXN_QL_BASE_SEQ" "$TXN_QL_BASE_EPOCH" \
            "$TXN_EDITOR_RESTORE_PENDING" "$TXN_EDITOR_BASELINE_MODE" "$TXN_EDITOR_BASELINE_FILE" "$TXN_EDITOR_BASELINE_ID" "$TXN_EDITOR_BASELINE_SHA256" "$TXN_EDITOR_HELPER_BIN" "$TXN_EDITOR_HELPER_ID" \
            "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" "$TXN_SUPERSEDED_LIVE_ROLES_FILE"
    }

    # R41 F-06, R43 F-09, R44 F-01 & R46 F-07/F-08/F-13: Complete pending LaunchServices/Quick Look
    # re-registration FIRST, capturing and durably persisting merged live roles BEFORE EVERY
    # rollback registration (both superseded AND equal-sequence!), refusing to discard an invalid
    # pending snapshot, and immediately repairing roles after ANY attempted registration with
    # confirmed child quiescence (including nonzero lsregister exit!).
    if [ "$TXN_REREG_PENDING" = "true" ]; then
        if [ -d "$TARGET_APP/Contents/PlugIns/MarkdownPreview.appex" ]; then
            local can_run_rereg=true
            local post_rereg_live_helper=""
            local need_pre_rereg_role_capture=false
            if [ "$ed_sup_rc" -eq 0 ] || [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" = "true" ] || [ "$TXN_EDITOR_RESTORE_PENDING" = "true" ]; then
                need_pre_rereg_role_capture=true
            elif [ -n "${TXN_STAGE_DIR:-}" ] && [ -d "$TXN_STAGE_DIR" ] && [ ! -L "$TXN_STAGE_DIR" ] && [[ "$(/usr/bin/basename "$TXN_STAGE_DIR")" == .flux-dev-install.* ]]; then
                local _probe_dev_helper=""
                _probe_dev_helper=$(resolve_verified_editor_reconcile_helper "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" "$TXN_STAGE_DIR" "$TXN_BACKUP_ID" "$TXN_EDITOR_HELPER_BIN" "$TXN_EDITOR_HELPER_ID" || true)
                if [ -n "$_probe_dev_helper" ] && /usr/bin/perl -e '
                    use strict; use warnings;
                    my ($path, $needle) = @ARGV;
                    open(my $fh, "<:raw", $path) or exit 1;
                    my $buf = ""; my $keep = length($needle) - 1;
                    while (read($fh, my $chunk, 1048576)) {
                        $buf .= $chunk;
                        if (index($buf, $needle) >= 0) { close($fh); exit 0; }
                        $buf = length($buf) > $keep ? substr($buf, -$keep) : $buf;
                    }
                    close($fh); exit 1;
                ' -- "$_probe_dev_helper" "--default-md-roles" 2>/dev/null; then
                    need_pre_rereg_role_capture=true
                fi
            fi
            if [ "$ed_sup_rc" -eq 2 ]; then
                can_run_rereg=false
                all_post_ok=false
                echo "❌ Could not verify user-scoped editor coordination state before rollback re-registration; retaining $TXN_FILE without running lsregister." >&2
            elif [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" = "true" ] && ! _validate_superseded_roles_json_file "$TXN_SUPERSEDED_LIVE_ROLES_FILE"; then
                # R46 F-08: Never replace an unreadable, missing, or unbound pending live-role snapshot!
                can_run_rereg=false
                all_post_ok=false
                echo "❌ Persisted pending live-role snapshot ${TXN_SUPERSEDED_LIVE_ROLES_FILE:-<empty>} is missing, invalid, or unbound to verified stage $TXN_STAGE_DIR; retaining $TXN_FILE without running lsregister." >&2
            elif [ "$need_pre_rereg_role_capture" = true ]; then
                post_rereg_live_helper=$(resolve_verified_editor_reconcile_helper "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" "$TXN_STAGE_DIR" "$TXN_BACKUP_ID" "$TXN_EDITOR_HELPER_BIN" "$TXN_EDITOR_HELPER_ID" || true)
                if [ -z "$post_rereg_live_helper" ]; then
                    can_run_rereg=false
                    all_post_ok=false
                    echo "❌ Cannot capture Markdown roles before rollback re-registration (no verified helper); retaining $TXN_FILE without running lsregister." >&2
                else
                    # R45 F-04/F-05 & R46 F-07/F-08: Always re-read live roles before EVERY registration attempt,
                    # merging live non-self choices (C) with any validated prior pending snapshot AND
                    # (when not superseded) the verified saved baseline for already-displaced roles,
                    # persisting exclusively into verified $TXN_STAGE_DIR!
                    local prev_sup_file=""
                    if [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" = "true" ]; then
                        prev_sup_file="$TXN_SUPERSEDED_LIVE_ROLES_FILE"
                    elif [ -n "$TXN_SUPERSEDED_LIVE_ROLES_FILE" ] && _validate_superseded_roles_json_file "$TXN_SUPERSEDED_LIVE_ROLES_FILE"; then
                        prev_sup_file="$TXN_SUPERSEDED_LIVE_ROLES_FILE"
                    fi
                    local fallback_ed_base=""
                    if [ "$ed_sup_rc" -eq 1 ] && [ "$TXN_EDITOR_RESTORE_PENDING" = "true" ]; then
                        if verify_editor_baseline_snapshot "$TXN_EDITOR_BASELINE_FILE" "$TXN_EDITOR_BASELINE_ID" "$TXN_EDITOR_BASELINE_SHA256" "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TXN_OWNER_UID"; then
                            fallback_ed_base="$TXN_EDITOR_BASELINE_FILE"
                        else
                            can_run_rereg=false
                            all_post_ok=false
                            echo "❌ Interrupted rollback editor baseline snapshot verification failed ($TXN_EDITOR_BASELINE_FILE) before re-registration; retaining $TXN_FILE untouched." >&2
                        fi
                    fi
                    if [ "$can_run_rereg" = true ]; then
                    local cap_tmp
                    cap_tmp=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-txn-live-roles.XXXXXX")
                    local cap_live_rc=0
                    run_bounded_cmd_split_streams "$cap_tmp/live-roles.out" "$cap_tmp/live-roles.err" "$post_rereg_live_helper" --default-md-roles || cap_live_rc=$?
                    if [ "$cap_live_rc" -eq 125 ]; then
                        UNRESOLVED_CHILD_OWNERSHIP=true
                        KEEP_STAGE_ON_EXIT=true
                        echo "❌ Interrupted rollback live-role capture left unresolved child ownership (rc=125); preserving $cap_tmp and $TXN_FILE." >&2
                        return 125
                    fi
                    local new_sup_file=""
                    if [ "$cap_live_rc" -eq 0 ] && [ -s "$cap_tmp/live-roles.out" ] && new_sup_file=$(python3 - "$cap_tmp/live-roles.out" "$prev_sup_file" "$fallback_ed_base" "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TARGET_APP" "$TXN_OWNER_UID" <<'PY_PERSIST_SUP_ROLES' 2>/dev/null
import json, os, secrets, stat, sys
from pathlib import Path

src_p, prev_p, base_p, stage_dir, stage_dir_id, target_app, owner_uid_s = sys.argv[1:8]

def validate_roles_map(roles):
    if not isinstance(roles, dict):
        return False
    for uti, rm in roles.items():
        if not isinstance(uti, str) or not uti or not isinstance(rm, dict):
            return False
        for rk, rv in rm.items():
            if rk not in ("all", "viewer", "editor") or not isinstance(rv, str):
                return False
    return True

def validate_roles_obj(obj):
    if not isinstance(obj, dict) or obj.get("format") != "role-handlers" or type(obj.get("schemaVersion")) is not int or obj.get("schemaVersion") != 1:
        return False
    return validate_roles_map(obj.get("roles"))

live_obj = json.loads(Path(src_p).read_text(encoding="utf-8"))
if not validate_roles_obj(live_obj):
    raise SystemExit(1)

prev_roles = {}
if prev_p:
    prev_obj = json.loads(Path(prev_p).read_text(encoding="utf-8"))
    if not validate_roles_obj(prev_obj):
        raise SystemExit(1)
    prev_roles = prev_obj["roles"]

base_roles = {}
if base_p:
    base_obj = json.loads(Path(base_p).read_text(encoding="utf-8"))
    if isinstance(base_obj, dict) and base_obj.get("format") == "role-handlers":
        if not validate_roles_obj(base_obj):
            raise SystemExit(1)
        base_roles = base_obj["roles"]
    elif isinstance(base_obj, dict) and "preEditorRoles" in base_obj:
        if not validate_roles_map(base_obj["preEditorRoles"]):
            raise SystemExit(1)
        base_roles = base_obj["preEditorRoles"]

SELF_ID = "com.xykong.markdown"
merged_roles = {}
all_utis = set(prev_roles.keys()) | set(base_roles.keys()) | set(live_obj["roles"].keys())
for uti in sorted(all_utis):
    p_rm = prev_roles.get(uti) or {}
    b_rm = base_roles.get(uti) or {}
    l_rm = live_obj["roles"].get(uti) or {}
    out_rm = {}
    for rk in sorted(set(p_rm.keys()) | set(b_rm.keys()) | set(l_rm.keys())):
        lv = l_rm.get(rk, "")
        pv = p_rm.get(rk, "")
        bv = b_rm.get(rk, "")
        if isinstance(lv, str) and lv.strip() and lv.strip().lower() != SELF_ID:
            out_rm[rk] = lv
        elif isinstance(pv, str) and pv.strip() and pv.strip().lower() != SELF_ID:
            out_rm[rk] = pv
        elif isinstance(bv, str) and bv.strip() and bv.strip().lower() != SELF_ID:
            out_rm[rk] = bv
        elif isinstance(lv, str) and lv.strip():
            out_rm[rk] = lv
    if out_rm:
        merged_roles[uti] = out_rm
merged_obj = {"format": "role-handlers", "schemaVersion": 1, "roles": merged_roles}

# R45 F-04: Strictly verify original staging directory parent, prefix, non-symlink dir, dev:ino, and owner UID!
if not stage_dir or not stage_dir_id:
    raise SystemExit(2)
try:
    st = os.lstat(stage_dir)
except OSError:
    raise SystemExit(2)
if not stat.S_ISDIR(st.st_mode) or os.path.islink(stage_dir):
    raise SystemExit(2)
if os.path.realpath(os.path.dirname(os.path.abspath(stage_dir))) != os.path.realpath(os.path.dirname(os.path.abspath(target_app))):
    raise SystemExit(2)
if not os.path.basename(stage_dir).startswith(".flux-dev-install."):
    raise SystemExit(2)
if f"{st.st_dev}:{st.st_ino}" != stage_dir_id:
    raise SystemExit(2)
cur_uid = os.getuid()
if st.st_uid != cur_uid or (owner_uid_s.isdigit() and int(owner_uid_s) != st.st_uid):
    raise SystemExit(2)

# Bind exclusively inside the verified staging directory (never overwriting an existing filename!).
payload = (json.dumps(merged_obj, sort_keys=True) + "\n").encode("utf-8")
dir_fd = os.open(stage_dir, os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0))
try:
    fst = os.fstat(dir_fd)
    if f"{fst.st_dev}:{fst.st_ino}" != stage_dir_id or fst.st_uid != cur_uid:
        raise SystemExit(2)
    fname = f"superseded-live-roles-{os.getpid()}-{secrets.token_hex(6)}.json"
    fd = os.open(fname, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600, dir_fd=dir_fd)
    try:
        view = memoryview(payload)
        written = 0
        while written < len(view):
            n = os.write(fd, view[written:])
            if n <= 0:
                raise OSError("short write")
            written += n
        os.fsync(fd)
    except Exception:
        try:
            os.unlink(fname, dir_fd=dir_fd)
        except OSError:
            pass
        raise
    finally:
        os.close(fd)
    os.fsync(dir_fd)
finally:
    os.close(dir_fd)
print(os.path.join(stage_dir, fname))
PY_PERSIST_SUP_ROLES
                    ); then
                        rm -rf "$cap_tmp" || true
                        local old_sup_file="$TXN_SUPERSEDED_LIVE_ROLES_FILE"
                        local old_sup_pending="$TXN_SUPERSEDED_LIVE_ROLES_PENDING"
                        TXN_SUPERSEDED_LIVE_ROLES_FILE="$new_sup_file"
                        TXN_SUPERSEDED_LIVE_ROLES_PENDING=true
                        if ! _checkpoint_txn_dev; then
                            rm -f "$new_sup_file" 2>/dev/null || true
                            TXN_SUPERSEDED_LIVE_ROLES_FILE="$old_sup_file"
                            TXN_SUPERSEDED_LIVE_ROLES_PENDING="$old_sup_pending"
                            can_run_rereg=false
                            all_post_ok=false
                            echo "❌ Failed to journal persisted live-role snapshot before re-registration; retaining $TXN_FILE without running lsregister." >&2
                        elif [ -n "$old_sup_file" ] && [ "$old_sup_file" != "$new_sup_file" ] && [ -f "$old_sup_file" ] && [ ! -L "$old_sup_file" ]; then
                            if [ "$(/usr/bin/dirname "$old_sup_file")" = "$TXN_STAGE_DIR" ]; then
                                rm -f "$old_sup_file" 2>/dev/null || true
                            fi
                        fi
                    else
                        rm -rf "$cap_tmp" || true
                        can_run_rereg=false
                        all_post_ok=false
                        echo "❌ Failed to capture or safely persist validated Markdown roles into verified stage directory before rollback re-registration (rc=$cap_live_rc); retaining $TXN_FILE without running lsregister." >&2
                    fi
                    fi
                fi
            fi

            if [ "$can_run_rereg" = true ]; then
                local rec_tmp
                rec_tmp=$(mktemp -d "${TMPDIR:-/tmp}/flux-txn-rec.XXXXXX")
                local ls_rc=0 pk_rc=0
                run_bounded_cmd "$rec_tmp/rereg-ls.out" "$LSREGISTER_BIN" -f "$TARGET_APP" || ls_rc=$?
                if [ "$ls_rc" -eq 0 ]; then
                    run_bounded_cmd "$rec_tmp/rereg-pk.out" "$PLUGINKIT_BIN" -a "$TARGET_APP/Contents/PlugIns/MarkdownPreview.appex" || pk_rc=$?
                fi
                if [ "$ls_rc" -eq 125 ] || [ "$pk_rc" -eq 125 ]; then
                    UNRESOLVED_CHILD_OWNERSHIP=true
                    KEEP_STAGE_ON_EXIT=true
                    # R44 F-01: NEVER delete durable $TXN_SUPERSEDED_LIVE_ROLES_FILE on exit 125!
                    echo "❌ Interrupted rollback re-registration left unresolved child ownership (ls=$ls_rc, pk=$pk_rc); preserving logs in $rec_tmp and retaining $TXN_FILE." >&2
                    return 125
                fi
                rm -rf "$rec_tmp" || true
                if [ "$ls_rc" -eq 0 ] && [ "$pk_rc" -eq 0 ]; then
                    TXN_REREG_PENDING=false
                    # B22-05: Checkpoint cleared reregister_pending immediately (retaining superseded_live_roles_pending=true until restored & verified!).
                    if ! _checkpoint_txn_dev; then
                        all_post_ok=false
                        echo "❌ Failed to checkpoint completed re-registration in $TXN_FILE; retaining recovery state." >&2
                    fi
                else
                    # R44 F-01 & R46 F-13: After ANY attempted registration with confirmed quiescence
                    # (even when lsregister exited nonzero or timed out!), immediately restore and
                    # verify saved live roles while RETAINING both pending flags for retry!
                    if [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" = "true" ] && [ -n "$post_rereg_live_helper" ]; then
                        local partial_sup_rc=0
                        _reconcile_and_verify_superseded_roles "$TXN_SUPERSEDED_LIVE_ROLES_FILE" "$post_rereg_live_helper" || partial_sup_rc=$?
                        if [ "$partial_sup_rc" -eq 125 ]; then
                            return 125
                        fi
                    fi
                    all_post_ok=false
                    echo "❌ Interrupted rollback re-registration failed (ls=$ls_rc, pk=$pk_rc); retaining $TXN_FILE and preserved live-role capture." >&2
                fi
            fi
        else
            TXN_REREG_PENDING=false
            _checkpoint_txn_dev || all_post_ok=false
        fi
    fi

    # R44 F-01 & R46 F-07: Restore and verify readback for any pending live-role capture BEFORE
    # clearing obsolete editor obligations or retiring rollback_slot!
    if [ "$TXN_REREG_PENDING" != "true" ] && [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" = "true" ]; then
        local sup_helper=""
        sup_helper=$(resolve_verified_editor_reconcile_helper "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" "$TXN_STAGE_DIR" "$TXN_BACKUP_ID" "$TXN_EDITOR_HELPER_BIN" "$TXN_EDITOR_HELPER_ID" || true)
        local sup_rec_rc=0
        if [ -n "$sup_helper" ]; then
            _reconcile_and_verify_superseded_roles "$TXN_SUPERSEDED_LIVE_ROLES_FILE" "$sup_helper" || sup_rec_rc=$?
        else
            sup_rec_rc=1
        fi
        if [ "$sup_rec_rc" -eq 125 ]; then
            return 125
        fi
        if [ "$sup_rec_rc" -eq 0 ]; then
            TXN_SUPERSEDED_LIVE_ROLES_PENDING=false
            # R46 F-07: On equal-sequence replay (`ed_sup_rc == 1`), `$TXN_SUPERSEDED_LIVE_ROLES_FILE`
            # already merged live manual choices (C) with the verified recovery baseline (A) and
            # passed readback verification; retire `TXN_EDITOR_RESTORE_PENDING` so the stale
            # unmerged baseline cannot overwrite C!
            if [ "$ed_sup_rc" -eq 1 ] && [ "$TXN_EDITOR_RESTORE_PENDING" = "true" ]; then
                TXN_EDITOR_RESTORE_PENDING=false
            fi
            if ! _checkpoint_txn_dev; then
                all_post_ok=false
                echo "❌ Failed to checkpoint verified live-role restoration in $TXN_FILE; retaining recovery state." >&2
            fi
        else
            all_post_ok=false
            echo "❌ Post-reregistration live-role restoration/verification failed (rc=$sup_rec_rc); retaining $TXN_FILE and $TXN_SUPERSEDED_LIVE_ROLES_FILE." >&2
        fi
    fi

    if [ "$TXN_REREG_PENDING" != "true" ] && [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" != "true" ] && [ "$TXN_EDITOR_RESTORE_PENDING" = "true" ]; then
        if [ "$ed_sup_rc" -eq 0 ]; then
            echo "ℹ️  Default Markdown editor rollback for $TARGET_APP superseded by a later committed installation; preserving newer user editor choice." >&2
            TXN_EDITOR_RESTORE_PENDING=false
            if ! _checkpoint_txn_dev; then
                all_post_ok=false
                echo "❌ Failed to checkpoint superseded default Markdown editor recovery in $TXN_FILE; retaining recovery state." >&2
            fi
        elif [ "$ed_sup_rc" -eq 2 ]; then
            all_post_ok=false
            echo "❌ Could not verify user-scoped editor coordination state before rollback; retaining $TXN_FILE without blind editor restoration." >&2
        elif verify_editor_baseline_snapshot "$TXN_EDITOR_BASELINE_FILE" "$TXN_EDITOR_BASELINE_ID" "$TXN_EDITOR_BASELINE_SHA256" "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TXN_OWNER_UID"; then
            local rec_ed_helper=""
            rec_ed_helper=$(resolve_verified_editor_reconcile_helper "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" "$TXN_STAGE_DIR" "$TXN_BACKUP_ID" "$TXN_EDITOR_HELPER_BIN" "$TXN_EDITOR_HELPER_ID" || true)
            local rec_ed_tmp
            rec_ed_tmp=$(mktemp -d "${TMPDIR:-/tmp}/flux-txn-ed.XXXXXX")
            local rec_ed_rc=0
            if [ -n "$rec_ed_helper" ]; then
                reconcile_dev_editor_baseline_roles "$TXN_EDITOR_BASELINE_FILE" "$TXN_EDITOR_BASELINE_MODE" "$rec_ed_tmp" "$rec_ed_helper" || rec_ed_rc=$?
            else
                rec_ed_rc=1
            fi
            if [ "$rec_ed_rc" -eq 125 ]; then
                UNRESOLVED_CHILD_OWNERSHIP=true
                KEEP_STAGE_ON_EXIT=true
                echo "❌ Interrupted rollback default Markdown editor restoration left unresolved child ownership (rc=125); preserving logs in $rec_ed_tmp and retaining $TXN_FILE." >&2
                return 125
            fi
            rm -rf "$rec_ed_tmp" || true
            if [ "$rec_ed_rc" -eq 0 ] || [ "$rec_ed_rc" -eq 10 ]; then
                TXN_EDITOR_RESTORE_PENDING=false
                if ! _checkpoint_txn_dev; then
                    all_post_ok=false
                    echo "❌ Failed to checkpoint completed default Markdown editor recovery in $TXN_FILE; retaining recovery state." >&2
                fi
            else
                all_post_ok=false
                echo "❌ Interrupted rollback default Markdown editor restoration failed (rc=$rec_ed_rc); retaining $TXN_FILE and $TXN_EDITOR_BASELINE_FILE." >&2
            fi
        else
            all_post_ok=false
            echo "❌ Interrupted rollback default Markdown editor snapshot verification failed ($TXN_EDITOR_BASELINE_FILE); retaining $TXN_FILE untouched." >&2
        fi
    fi

    if [ "$TXN_REREG_PENDING" != "true" ] && [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" != "true" ] && [ "$TXN_EDITOR_RESTORE_PENDING" != "true" ] && [ -n "$TXN_ROLLBACK_SLOT" ] && { [ -e "$TXN_ROLLBACK_SLOT" ] || [ -L "$TXN_ROLLBACK_SLOT" ]; }; then
        local rb_slot_pdir
        rb_slot_pdir=$(/usr/bin/dirname "$TXN_ROLLBACK_SLOT")
        local rb_slot_pid=""
        [ "$rb_slot_pdir" = "$TXN_STAGE_DIR" ] && rb_slot_pid="$TXN_STAGE_DIR_ID"
        if ! remove_verified_bundle_quarantined "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" "$rb_slot_pdir" "$rb_slot_pid"; then
            all_post_ok=false
            echo "❌ Refusing to remove rollback slot $TXN_ROLLBACK_SLOT: quarantined identity verification failed (expected staged_id=${TXN_STAGED_ID:-empty}); preserving $TXN_ROLLBACK_SLOT and $TXN_FILE untouched." >&2
        fi
    fi

    if [ "$TXN_QL_PREFS_PENDING" = "true" ]; then
        # B22-04 & R44 F-06: Do NOT require TXN_QL_PREFS_SNAP to exist — the write marker carries
        # per-write originals; short-circuit immediately on exit 125 without launching later steps!
        if [ -n "$TXN_QL_PREFS_MARKER" ] && [ -f "$TXN_QL_PREFS_MARKER" ]; then
            local rec_prefs_rc=0
            restore_ql_keys "$TXN_QL_PREFS_SNAP" "$TXN_QL_PREFS_MARKER" "$TXN_QL_BASE_SEQ" "$TXN_QL_BASE_EPOCH" || rec_prefs_rc=$?
            if [ "$rec_prefs_rc" -eq 125 ]; then
                UNRESOLVED_CHILD_OWNERSHIP=true
                KEEP_STAGE_ON_EXIT=true
                echo "❌ Interrupted rollback Quick Look preference restoration left unresolved child ownership (rc=125); retaining $TXN_FILE and $TXN_QL_PREFS_MARKER." >&2
                return 125
            elif [ "$rec_prefs_rc" -eq 0 ]; then
                TXN_QL_PREFS_PENDING=false
                # B22-05: Checkpoint cleared ql_prefs_pending immediately BEFORE election rollback!
                if ! _checkpoint_txn_dev; then
                    all_post_ok=false
                    echo "❌ Failed to checkpoint completed preference recovery in $TXN_FILE; retaining recovery state." >&2
                fi
            else
                all_post_ok=false
                echo "❌ Interrupted rollback Quick Look preference restoration failed (rc=$rec_prefs_rc); retaining $TXN_FILE and $TXN_QL_PREFS_MARKER." >&2
            fi
        else
            all_post_ok=false
            echo "❌ Interrupted rollback Quick Look preference journal missing ($TXN_QL_PREFS_MARKER); retaining $TXN_FILE." >&2
        fi
    fi

    if [ "$TXN_QL_ELEC_PENDING" = "true" ]; then
        if [ -n "$TXN_QL_ELEC_MARKER" ] && [ -f "$TXN_QL_ELEC_MARKER" ]; then
            local rec_elec_rc=0
            restore_ql_election "$TXN_QL_ELEC_MARKER" "$TXN_QL_BASE_SEQ" "$TXN_QL_BASE_EPOCH" || rec_elec_rc=$?
            if [ "$rec_elec_rc" -eq 125 ]; then
                UNRESOLVED_CHILD_OWNERSHIP=true
                KEEP_STAGE_ON_EXIT=true
                echo "❌ Interrupted rollback Quick Look election restoration left unresolved child ownership (rc=125); retaining $TXN_FILE and $TXN_QL_ELEC_MARKER." >&2
                return 125
            elif [ "$rec_elec_rc" -eq 0 ]; then
                TXN_QL_ELEC_PENDING=false
                _checkpoint_txn_dev || all_post_ok=false
            else
                all_post_ok=false
                echo "❌ Interrupted rollback Quick Look election restoration failed (rc=$rec_elec_rc); retaining $TXN_FILE and $TXN_QL_ELEC_MARKER." >&2
            fi
        else
            all_post_ok=false
            echo "❌ Interrupted rollback Quick Look election journal missing ($TXN_QL_ELEC_MARKER); retaining $TXN_FILE." >&2
        fi
    fi

    if [ "$all_post_ok" = true ] && [ "$TXN_REREG_PENDING" = "false" ] && [ "$TXN_QL_PREFS_PENDING" = "false" ] && [ "$TXN_QL_ELEC_PENDING" = "false" ] && [ "$TXN_EDITOR_RESTORE_PENDING" = "false" ] && [ "$TXN_SUPERSEDED_LIVE_ROLES_PENDING" = "false" ]; then
        # B20-01: Persist and read back a terminal rollback record with all pending flags cleared
        # BEFORE deleting any staging directory or replay inputs! Retain inputs on persistence failure.
        if ! write_rollback_txn_verified "false" "false" "false" "false" \
            "$TXN_BACKUP_PATH" "$TXN_BACKUP_ID" "$TXN_ROLLBACK_SLOT" "$TXN_STAGED_ID" \
            "$TXN_QL_PREFS_SNAP" "$TXN_QL_PREFS_MARKER" "$TXN_QL_ELEC_MARKER" "$TXN_OWNER_UID" "$TXN_INIT_STATE" \
            "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TXN_STAGED_PATH" "$TXN_QL_BASE_SEQ" "$TXN_QL_BASE_EPOCH" \
            "false" "$TXN_EDITOR_BASELINE_MODE" "$TXN_EDITOR_BASELINE_FILE" "$TXN_EDITOR_BASELINE_ID" "$TXN_EDITOR_BASELINE_SHA256" "$TXN_EDITOR_HELPER_BIN" "$TXN_EDITOR_HELPER_ID" \
            "false" "$TXN_SUPERSEDED_LIVE_ROLES_FILE"; then
            echo "❌ Failed to persist terminal rollback completion record $TXN_FILE; retaining $TXN_STAGE_DIR and replay inputs." >&2
            return 1
        fi
        # B22-01, B22-11 & R48 F-01: Use ONE shared ownership/identity/contents-verified stage
        # cleanup helper, retain the journal on failure or identity mismatch (rc=3/4), and record
        # a durable retained-staging audit trail before retiring the journal on rc=2!
        local post_stage_rc=0
        cleanup_verified_dev_stage_dir "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TXN_OWNER_UID" "$TXN_STAGED_ID" "$TXN_BACKUP_ID" 0 || post_stage_rc=$?
        if [ "$post_stage_rc" -eq 3 ] || [ "$post_stage_rc" -eq 4 ]; then
            echo "❌ Owned staging cleanup failed or stage identity mismatched after rollback recovery (rc=$post_stage_rc); retaining cleanup journal $TXN_FILE." >&2
            return 1
        elif [ "$post_stage_rc" -ne 0 ]; then
            if ! record_retained_stage_audit_dev "$TXN_FILE" "$TXN_STAGE_DIR" "$TXN_STAGE_DIR_ID" "$TARGET_APP" "rollback" "$post_stage_rc" "$TXN_OWNER_UID" "${TXN_TX_ID:-}" "$TXN_STAGED_ID" "$TXN_BACKUP_ID"; then
                echo "❌ Failed to persist retained-staging audit record after rollback recovery (rc=$post_stage_rc); retaining cleanup journal $TXN_FILE." >&2
                return 1
            fi
        fi
        if [ "${FLUX_TEST_KILL_AFTER_POST_STAGE_CLEANUP:-0}" = "1" ]; then
            kill -KILL $$
        fi
        if [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" = "1" ] || ! rm -f "$TXN_FILE"; then
            echo "⚠️  Completed rollback recovery and persisted terminal journal $TXN_FILE, but failed to unlink $TXN_FILE; next run will retire it cleanly." >&2
            return 1
        fi
        echo "ℹ️  Completed interrupted rollback re-registration and Quick Look preference recovery." >&2
        return 0
    fi
    _checkpoint_txn_dev || true
    return 1
}

snapshot_ql_keys() {
    local out_json="$1"
    local rc=0
    python3 - "$DEFAULTS_BIN" "$out_json" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" <<'PY' || rc=$?
from __future__ import annotations
import json, os, plistlib, sys
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

defaults_bin, out_path, timeout_raw, unresolved_path = sys.argv[1:5]
timeout = float(timeout_raw)

def run_bounded_bytes(args: list[str]) -> tuple[int, bytes, bytes]:
    return run_supervised_bytes(args, timeout, unresolved_path)

domain = "com.apple.preferences.extensions.QuickLook"
res_rc, res_out, res_err = run_bounded_bytes([defaults_bin, "export", domain, "-"])
# B14-12: Propagate supervisor rc=125 immediately BEFORE inspecting output or launching defaults domains!
if res_rc == 125:
    raise SystemExit(125)

if res_rc == 0:
    if not res_out:
        sys.stderr.write("❌ Quick Look preferences export succeeded with empty output.\n")
        raise SystemExit(1)
    try:
        data = plistlib.loads(res_out)
    except Exception as exc:
        sys.stderr.write(f"❌ Failed to parse exported Quick Look preferences: {exc}\n")
        raise SystemExit(1)
    if not isinstance(data, dict):
        sys.stderr.write("❌ Exported Quick Look preferences root is not a dictionary.\n")
        raise SystemExit(1)
    # Require lossless round-trip types (strict string list and strict bool) before touching target app or prefs (P2-02).
    has_order = "displayOrder" in data
    display_order = None
    if has_order:
        raw_order = data["displayOrder"]
        if not isinstance(raw_order, list) or not all(isinstance(x, str) for x in raw_order):
            sys.stderr.write("❌ Quick Look displayOrder is not a strict string array; refusing lossy snapshot.\n")
            raise SystemExit(1)
        display_order = raw_order
    has_flag = "userHasOrdered" in data
    user_has_ordered = None
    if has_flag:
        raw_flag = data["userHasOrdered"]
        if type(raw_flag) is not bool:
            sys.stderr.write("❌ Quick Look userHasOrdered is not a boolean; refusing lossy snapshot.\n")
            raise SystemExit(1)
        user_has_ordered = raw_flag
    snapshot = {
        "state": "ok",
        "hasDisplayOrder": has_order,
        "displayOrder": display_order,
        "hasUserHasOrdered": has_flag,
        "userHasOrdered": user_has_ordered,
    }
    Path(out_path).write_text(json.dumps(snapshot), encoding="utf-8")
    raise SystemExit(0)

err_text = (res_err.decode("utf-8", "replace") + "\n" + res_out.decode("utf-8", "replace")).strip()
if "does not exist" in err_text.lower():
    dom_rc, dom_out, _ = run_bounded_bytes([defaults_bin, "domains"])
    if dom_rc == 125:
        raise SystemExit(125)
    if dom_rc == 0:
        listed = {item.strip() for item in dom_out.decode("utf-8", "replace").split(",") if item.strip()}
        if domain not in listed:
            snapshot = {
                "state": "absent",
                "hasDisplayOrder": False,
                "displayOrder": None,
                "hasUserHasOrdered": False,
                "userHasOrdered": None,
            }
            Path(out_path).write_text(json.dumps(snapshot), encoding="utf-8")
            raise SystemExit(0)

sys.stderr.write(f"❌ Failed to snapshot Quick Look preferences ({domain}): {err_text or f'exit {res_rc}'}\n")
raise SystemExit(res_rc if res_rc != 0 else 1)
PY
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

restore_ql_keys() {
    local snap_json="$1"
    local journal_json="${2:-}"
    local base_commit_seq=""
    local base_commit_epoch=""
    if [ "$#" -ge 3 ]; then
        base_commit_seq="$3"
    else
        base_commit_seq="${QL_BASE_COMMIT_SEQ:-}"
    fi
    if [ "$#" -ge 4 ]; then
        base_commit_epoch="$4"
    else
        base_commit_epoch="${QL_BASE_COMMIT_EPOCH:-}"
    fi
    if { [ -n "$base_commit_seq" ] || [ -n "$base_commit_epoch" ]; } && declare -F ql_rollback_superseded_by_later_commit >/dev/null 2>&1; then
        local sup_rc=0
        ql_rollback_superseded_by_later_commit "$base_commit_seq" "$base_commit_epoch" || sup_rc=$?
        if [ "$sup_rc" -eq 0 ]; then
            return 0
        elif [ "$sup_rc" -eq 2 ]; then
            return 1
        fi
    fi
    local rc=0
    python3 - "$DEFAULTS_BIN" "$snap_json" "$journal_json" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" "${QL_USER_COMMIT_STATE_FILE:-}" <<'PY' || rc=$?
from __future__ import annotations
import json, os, plistlib, sys, tempfile
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

defaults_bin, snap_path, journal_path, timeout_raw, unresolved_path, commit_state_path = sys.argv[1:7]
timeout = float(timeout_raw)

domain = "com.apple.preferences.extensions.QuickLook"
journal = None
snap = None
# B22-04: When a write marker path is supplied, open and validate THAT EXACT marker ONCE and fail
# closed if it is missing, unreadable, or corrupt — NEVER silently fall back to snap_path with
# written_order=None (which would disable written-value checks and clobber external user edits!).
if journal_path:
    try:
        raw_journal = Path(journal_path).read_text(encoding="utf-8")
        parsed_journal = json.loads(raw_journal)
        if not isinstance(parsed_journal, dict):
            raise ValueError("journal root is not an object")
        journal = parsed_journal
    except Exception as exc:
        sys.stderr.write(f"⚠️  Quick Look preference write journal ({journal_path}) is missing, corrupt, or unreadable ({exc}); refusing automatic rollback and preserving evidence.\n")
        raise SystemExit(1)
else:
    if os.environ.get("FLUX_QL_ALLOW_LEGACY_NO_MARKER_ROLLBACK") != "1":
        sys.stderr.write("⚠️  Quick Look preference rollback refused: no write marker path provided.\n")
        raise SystemExit(1)
    try:
        snap = json.loads(Path(snap_path).read_text(encoding="utf-8"))
    except Exception as exc:
        sys.stderr.write(f"⚠️  Legacy Quick Look preference snapshot unreadable ({exc}); refusing rollback.\n")
        raise SystemExit(1)
    if not isinstance(snap, dict) or snap.get("state") not in ("ok", "absent"):
        sys.stderr.write("⚠️  Quick Look preference rollback refused: initial snapshot was incomplete.\n")
        raise SystemExit(1)

# B13-09, B15-04, B22-02, B22-05: Strictly validate the entire Quick Look journal BEFORE issuing ANY
# preference write or deletion, including optional checkpoint flags and qlBaseCommitSeq!
if isinstance(journal, dict):
    w_ord = journal.get("wroteDisplayOrder")
    w_flg = journal.get("wroteUserHasOrdered")
    if type(w_ord) is not bool or type(w_flg) is not bool:
        sys.stderr.write("⚠️  Incomplete Quick Look preference journal: wroteDisplayOrder/wroteUserHasOrdered must be booleans; refusing mutation.\n")
        raise SystemExit(1)
    if "displayOrderRestored" in journal and type(journal["displayOrderRestored"]) is not bool:
        sys.stderr.write("⚠️  Invalid Quick Look preference journal: displayOrderRestored must be boolean; refusing mutation.\n")
        raise SystemExit(1)
    if "userHasOrderedRestored" in journal and type(journal["userHasOrderedRestored"]) is not bool:
        sys.stderr.write("⚠️  Invalid Quick Look preference journal: userHasOrderedRestored must be boolean; refusing mutation.\n")
        raise SystemExit(1)
    if "qlBaseCommitSeq" in journal or "qlBaseCommitEpoch" in journal:
        m_seq = journal.get("qlBaseCommitSeq")
        m_epoch = journal.get("qlBaseCommitEpoch")
        if m_seq is not None and (type(m_seq) is not int or m_seq < 0):
            sys.stderr.write("⚠️  Invalid Quick Look preference journal: qlBaseCommitSeq must be non-negative int; refusing mutation.\n")
            raise SystemExit(1)
        if m_epoch is not None and (not isinstance(m_epoch, str) or not m_epoch):
            sys.stderr.write("⚠️  Invalid Quick Look preference journal: qlBaseCommitEpoch must be non-empty string; refusing mutation.\n")
            raise SystemExit(1)
        if commit_state_path:
            if not os.path.lexists(commit_state_path):
                if m_epoch or (m_seq is not None and m_seq > 0):
                    sys.stderr.write("⚠️  Quick Look user commit state missing while preference journal expects prior epoch/generation; refusing mutation.\n")
                    raise SystemExit(1)
            else:
                if os.path.islink(commit_state_path) or not os.path.isfile(commit_state_path):
                    sys.stderr.write("⚠️  Invalid Quick Look user commit state path; refusing mutation.\n")
                    raise SystemExit(1)
                cs = json.loads(Path(commit_state_path).read_text(encoding="utf-8"))
                if not isinstance(cs, dict) or type(cs.get("commit_seq")) is not int or cs["commit_seq"] < 0:
                    sys.stderr.write("⚠️  Corrupt Quick Look user commit state; refusing mutation.\n")
                    raise SystemExit(1)
                if m_epoch and cs.get("epoch") != m_epoch:
                    sys.stderr.write("⚠️  Quick Look user commit state epoch mismatch; refusing mutation.\n")
                    raise SystemExit(1)
                if m_seq is not None:
                    if cs["commit_seq"] < m_seq:
                        sys.stderr.write("⚠️  Quick Look user commit_seq regressed; refusing mutation.\n")
                        raise SystemExit(1)
                    if cs["commit_seq"] > m_seq:
                        sys.stderr.write(f"ℹ️  Quick Look preference rollback superseded by later commit (commit_seq {cs['commit_seq']} > {m_seq}); preserving later committed preferences.\n")
                        raise SystemExit(0)
    if journal.get("hasPreDisplayOrder") is False and journal.get("preDisplayOrder") is not None:
        sys.stderr.write("⚠️  Contradictory Quick Look preference journal: hasPreDisplayOrder=false with non-null preDisplayOrder; refusing mutation.\n")
        raise SystemExit(1)
    if journal.get("hasPreUserHasOrdered") is False and journal.get("preUserHasOrdered") is not None:
        sys.stderr.write("⚠️  Contradictory Quick Look preference journal: hasPreUserHasOrdered=false with non-null preUserHasOrdered; refusing mutation.\n")
        raise SystemExit(1)
    if w_ord:
        wr_ord = journal.get("writtenDisplayOrder")
        hp_ord = journal.get("hasPreDisplayOrder")
        pr_ord = journal.get("preDisplayOrder")
        if not isinstance(wr_ord, list) or not all(isinstance(x, str) for x in wr_ord):
            sys.stderr.write("⚠️  Incomplete Quick Look preference journal: missing/invalid writtenDisplayOrder; refusing mutation.\n")
            raise SystemExit(1)
        if type(hp_ord) is not bool:
            sys.stderr.write("⚠️  Incomplete Quick Look preference journal: hasPreDisplayOrder must be boolean; refusing mutation.\n")
            raise SystemExit(1)
        if hp_ord and (not isinstance(pr_ord, list) or not all(isinstance(x, str) for x in pr_ord)):
            sys.stderr.write("⚠️  Incomplete Quick Look preference journal: hasPreDisplayOrder=true requires strict string list preDisplayOrder; refusing mutation.\n")
            raise SystemExit(1)
    if w_flg:
        wr_flg = journal.get("writtenUserHasOrdered")
        hp_flg = journal.get("hasPreUserHasOrdered")
        pr_flg = journal.get("preUserHasOrdered")
        if type(wr_flg) is not bool:
            sys.stderr.write("⚠️  Incomplete Quick Look preference journal: missing/invalid writtenUserHasOrdered; refusing mutation.\n")
            raise SystemExit(1)
        if type(hp_flg) is not bool:
            sys.stderr.write("⚠️  Incomplete Quick Look preference journal: hasPreUserHasOrdered must be boolean; refusing mutation.\n")
            raise SystemExit(1)
        if hp_flg and type(pr_flg) is not bool:
            sys.stderr.write("⚠️  Incomplete Quick Look preference journal: hasPreUserHasOrdered=true requires boolean preUserHasOrdered; refusing mutation.\n")
            raise SystemExit(1)

def persist_journal_checkpoint() -> bool:
    if not journal_path or not isinstance(journal, dict):
        return True
    jp = Path(journal_path)
    tmp = jp.parent / "ql-prefs-written.ckpt.tmp"
    try:
        if os.path.lexists(tmp):
            st_t = os.lstat(tmp)
            if os.path.islink(tmp) or not os.path.isfile(tmp) or st_t.st_uid != os.getuid():
                return False
            os.unlink(tmp)
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(journal, sort_keys=True))
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, jp)
        _dfd_jp = os.open(str(jp.parent), os.O_RDONLY)
        try:
            os.fsync(_dfd_jp)
        finally:
            os.close(_dfd_jp)
        return True
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False

def run_bounded_bytes(args: list[str]) -> tuple[int, bytes, bytes]:
    return run_supervised_bytes(args, timeout, unresolved_path)

def export_live() -> tuple[str, dict | None]:
    rc, stdout, stderr = run_bounded_bytes([defaults_bin, "export", domain, "-"])
    if rc == 125:
        sys.stderr.write("⚠️  Quick Look preference read timed out with unresolved child ownership.\n")
        raise SystemExit(125)
    if rc == 0 and stdout:
        try:
            d = plistlib.loads(stdout)
            return ("ok", d) if isinstance(d, dict) else ("failed", None)
        except Exception:
            return ("failed", None)
    err_text = (stderr.decode("utf-8", "replace") + stdout.decode("utf-8", "replace")).lower()
    dom_rc, dom_out, _ = run_bounded_bytes([defaults_bin, "domains"])
    if dom_rc == 125:
        raise SystemExit(125)
    listed = {item.strip() for item in dom_out.decode("utf-8", "replace").split(",") if item.strip()} if dom_rc == 0 else None
    if "does not exist" in err_text and listed is not None and domain not in listed:
        return ("absent", {})
    return ("failed", None)

errors = []

if isinstance(journal, dict):
    has_pre_order = bool(journal.get("hasPreDisplayOrder", False))
    pre_order = journal.get("preDisplayOrder")
    has_pre_flag = bool(journal.get("hasPreUserHasOrdered", False))
    pre_flag = journal.get("preUserHasOrdered")
    wrote_order = bool(journal.get("wroteDisplayOrder", False)) and not bool(journal.get("displayOrderRestored", False))
    written_order = journal.get("writtenDisplayOrder")
    wrote_flag = bool(journal.get("wroteUserHasOrdered", False)) and not bool(journal.get("userHasOrderedRestored", False))
    written_flag = journal.get("writtenUserHasOrdered")
else:
    has_pre_order = bool(snap.get("hasDisplayOrder", False))
    pre_order = snap.get("displayOrder")
    has_pre_flag = bool(snap.get("hasUserHasOrdered", False))
    pre_flag = snap.get("userHasOrdered")
    wrote_order = True
    written_order = None
    wrote_flag = True
    written_flag = None

# B8-09 & B22-05: Verify readback and durably checkpoint EACH key IMMEDIATELY before moving to the
# next key so a retry never replays an already-completed preference restore!
if wrote_order:
    order_state, order_live = export_live()
    if order_state == "failed" or order_live is None:
        errors.append("could not read live displayOrder before rollback")
    else:
        live_order = order_live.get("displayOrder")
        if written_order is not None and (not isinstance(live_order, list) or live_order != written_order):
            sys.stderr.write("ℹ️  Quick Look displayOrder was changed externally since installer write; preserving external value.\n")
            if isinstance(journal, dict):
                journal["displayOrderRestored"] = True
                if not persist_journal_checkpoint():
                    errors.append("displayOrder checkpoint persistence failed")
        else:
            order_write_ok = True
            if has_pre_order:
                if not isinstance(pre_order, list) or not all(isinstance(x, str) for x in pre_order):
                    order_write_ok = False
                    errors.append("snapshot displayOrder is not a strict string list")
                else:
                    r_rc, _, r_err = run_bounded_bytes([defaults_bin, "write", domain, "displayOrder", "-array", *pre_order])
                    if r_rc == 125:
                        raise SystemExit(125)
                    if r_rc != 0:
                        order_write_ok = False
                        errors.append(f"displayOrder restore failed: {r_err.decode('utf-8', 'replace').strip()}")
            else:
                r_rc, r_out, r_err = run_bounded_bytes([defaults_bin, "delete", domain, "displayOrder"])
                if r_rc == 125:
                    raise SystemExit(125)
                if r_rc != 0 and "does not exist" not in (r_err.decode("utf-8", "replace") + r_out.decode("utf-8", "replace")).lower():
                    order_write_ok = False
                    errors.append(f"displayOrder delete failed: {r_err.decode('utf-8', 'replace').strip()}")
            if order_write_ok:
                after_state, after = export_live()
                if after_state == "failed" or after is None:
                    errors.append("displayOrder verify export failed")
                else:
                    verified_order = True
                    if has_pre_order:
                        if after.get("displayOrder") != pre_order:
                            verified_order = False
                            errors.append("displayOrder readback mismatch")
                    elif "displayOrder" in after:
                        verified_order = False
                        errors.append("displayOrder still present after delete")
                    if verified_order and isinstance(journal, dict):
                        journal["displayOrderRestored"] = True
                        if not persist_journal_checkpoint():
                            errors.append("displayOrder checkpoint persistence failed")

if wrote_flag:
    flag_state, flag_live = export_live()
    if flag_state == "failed" or flag_live is None:
        errors.append("could not read live userHasOrdered before rollback")
    else:
        live_flag = flag_live.get("userHasOrdered")
        if written_flag is not None and (type(live_flag) is not bool or live_flag != written_flag):
            sys.stderr.write("ℹ️  Quick Look userHasOrdered was changed externally since installer write; preserving external value.\n")
            if isinstance(journal, dict):
                journal["userHasOrderedRestored"] = True
                if not persist_journal_checkpoint():
                    errors.append("userHasOrdered checkpoint persistence failed")
        elif has_pre_flag and type(pre_flag) is bool and pre_flag == written_flag:
            if isinstance(journal, dict):
                journal["userHasOrderedRestored"] = True
                if not persist_journal_checkpoint():
                    errors.append("userHasOrdered checkpoint persistence failed")
        else:
            flag_write_ok = True
            if has_pre_flag:
                if type(pre_flag) is not bool:
                    flag_write_ok = False
                    errors.append("snapshot userHasOrdered is not a bool")
                else:
                    val = "true" if pre_flag else "false"
                    r_rc, _, r_err = run_bounded_bytes([defaults_bin, "write", domain, "userHasOrdered", "-bool", val])
                    if r_rc == 125:
                        raise SystemExit(125)
                    if r_rc != 0:
                        flag_write_ok = False
                        errors.append(f"userHasOrdered restore failed: {r_err.decode('utf-8', 'replace').strip()}")
            else:
                r_rc, r_out, r_err = run_bounded_bytes([defaults_bin, "delete", domain, "userHasOrdered"])
                if r_rc == 125:
                    raise SystemExit(125)
                if r_rc != 0 and "does not exist" not in (r_err.decode("utf-8", "replace") + r_out.decode("utf-8", "replace")).lower():
                    flag_write_ok = False
                    errors.append(f"userHasOrdered delete failed: {r_err.decode('utf-8', 'replace').strip()}")
            if flag_write_ok:
                after_state, after = export_live()
                if after_state == "failed" or after is None:
                    errors.append("userHasOrdered verify export failed")
                else:
                    verified_flag = True
                    if has_pre_flag:
                        if type(after.get("userHasOrdered")) is not bool or after.get("userHasOrdered") != pre_flag:
                            verified_flag = False
                            errors.append("userHasOrdered readback mismatch")
                    elif "userHasOrdered" in after:
                        verified_flag = False
                        errors.append("userHasOrdered still present after delete")
                    if verified_flag and isinstance(journal, dict):
                        journal["userHasOrderedRestored"] = True
                        if not persist_journal_checkpoint():
                            errors.append("userHasOrdered checkpoint persistence failed")

if errors:
    sys.stderr.write("⚠️  Quick Look preference rollback warning: " + "; ".join(errors) + "\n")
    raise SystemExit(1)
PY
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    return "$rc"
}

DEFER_SIGNALS=false
PENDING_SIGNAL=0

on_signal() {
    local sig="$1"
    if [ "${DEFER_SIGNALS:-false}" = true ]; then
        PENDING_SIGNAL="$sig"
        return 0
    fi
    SIGNAL_EXIT=$((128 + sig))
    exit "$SIGNAL_EXIT"
}

is_committed_txn_for_this_run() {
    # B21-01 (P1) & B31-22: Gate EXIT-time journal inspection/retirement strictly on BOTH held locks,
    # the immutable run staging identity ($RUN_STAGE_DIR, kept separate from mutable $STAGE_DIR),
    # and supported schema version (1 or 2).
    local stage_id_path="${RUN_STAGE_DIR:-${STAGE_DIR:-}}"
    [ "${LOCK_ACQUIRED:-false}" = true ] && [ "${QL_USER_LOCK_ACQUIRED:-false}" = true ] || return 1
    [ -n "${STAGED_OBJECT_ID:-}" ] && [ -n "$stage_id_path" ] || return 1
    [ -n "${TXN_FILE:-}" ] && [ -f "$TXN_FILE" ] && [ ! -L "$TXN_FILE" ] || return 1
    python3 - "$TXN_FILE" "${TARGET_APP:-}" "${STAGED_OBJECT_ID:-}" "$stage_id_path" <<'PY_CHK_COMMIT' 2>/dev/null
import json, sys
from pathlib import Path
txn_p, target_app, staged_id, stage_dir = sys.argv[1:5]
if not staged_id or not stage_dir:
    raise SystemExit(1)
rec = json.loads(Path(txn_p).read_text(encoding="utf-8"))
if not isinstance(rec, dict):
    raise SystemExit(1)
sv = rec.get("schema_version")
if sv is not None and (isinstance(sv, bool) or not isinstance(sv, int) or sv not in (1, 2)):
    raise SystemExit(1)
if rec.get("writer") != "dev" or rec.get("phase") != "committed":
    raise SystemExit(1)
if rec.get("target") != target_app:
    raise SystemExit(1)
if rec.get("staged_id") != staged_id or rec.get("stage_dir") != stage_dir:
    raise SystemExit(1)
raise SystemExit(0)
PY_CHK_COMMIT
}

cleanup() {
    local status=$?
    # Disable errexit inside cleanup so a secondary failure (e.g. rm failing on target)
    # NEVER aborts Quick Look preference rollback, backup reporting, or lock release (B5-01).
    set +e
    # Shield rollback against a second signal and prevent re-entrant EXIT dispatch (P1-01).
    trap '' HUP INT TERM
    trap - EXIT
    # B19-02 (P1): Honor a verified durable `phase=committed` journal on disk BEFORE consulting
    # shell flags so a signal arriving between journal replacement and `INSTALL_COMPLETED=true`
    # (or during post-commit stage removal) NEVER rolls back or deletes a committed app!
    if [ "$INSTALL_COMPLETED" != true ] && [ "${COMMIT_TXN_FAILED:-false}" != true ] && is_committed_txn_for_this_run; then
        INSTALL_COMPLETED=true
        TXN_OWNED_BY_THIS_RUN=false
    fi
    if [ "$SIGNAL_EXIT" -ne 0 ]; then
        status="$SIGNAL_EXIT"
    elif [ "$INSTALL_COMPLETED" != true ] && [ "$status" -eq 0 ]; then
        status=1
    fi
    local keep_stage="$KEEP_STAGE_ON_EXIT"
    local can_restore_previous=true
    if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ]; then
        keep_stage=true
    fi
    if [ "$INSTALL_COMPLETED" = true ] && [ "${COMMIT_TXN_FAILED:-false}" != true ]; then
        # Post-commit signal cleanup: verify stage identity/contents BEFORE removing and
        # retain cleanup journal if replaced/unverified (B19-02, B22-01, B31-22).
        local post_clean_rc=0
        if [ "$keep_stage" = false ] && [ -n "$STAGE_DIR" ] && { [ -e "$STAGE_DIR" ] || [ -L "$STAGE_DIR" ]; }; then
            local allow_post_prev=0
            if [ "$INITIAL_TARGET_STATE" = "present" ] && [ -n "$INITIAL_TARGET_ID" ]; then
                allow_post_prev=1
            fi
            cleanup_verified_dev_stage_dir "$STAGE_DIR" "$STAGE_DIR_ID" "$(id -u)" "$STAGED_OBJECT_ID" "$INITIAL_TARGET_ID" "$allow_post_prev" || post_clean_rc=$?
            if [ "$post_clean_rc" -eq 0 ]; then
                STAGE_DIR=""
            else
                keep_stage=true
                echo "⚠️  Retaining cleanup journal $TXN_FILE because post-commit staging cleanup of $STAGE_DIR was not verified (rc=$post_clean_rc)." >&2
            fi
        fi
        if [ "$post_clean_rc" -eq 0 ] && [ "$keep_stage" = false ] && [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" != "1" ] \
            && [ -n "$RUN_STAGE_DIR" ] && [ ! -e "$RUN_STAGE_DIR" ] && [ ! -L "$RUN_STAGE_DIR" ] \
            && is_committed_txn_for_this_run; then
            rm -f "$TXN_FILE" || true
        fi
    elif [ -n "$STAGE_DIR" ] && { [ -e "$STAGE_DIR" ] || [ -L "$STAGE_DIR" ]; }; then
        if [ "${COMMIT_TXN_FAILED:-false}" = true ]; then
            keep_stage=true
            echo "⚠️  Retaining transaction journal $TXN_FILE and recovery materials in $STAGE_DIR after commitment persistence failure." >&2
        elif [ "$INSTALL_COMPLETED" != true ]; then
            # B15-02, B19-01, B19-05, B19-06: Inspect BOTH staged path, previous.app, AND TARGET_APP
            # against recorded (INITIAL_TARGET_ID, STAGED_OBJECT_ID) before deciding restoration or
            # deletion! Reverse mid-swap interruptions cleanly, pin INITIAL_TARGET_ID strictly, and
            # separate pre-swap syscall failures from post-swap identity mismatches!
            local restored_by_swap=false
            local pending_cleanup_slot=""
            local mid_swap_ambiguous=false
            local backup_mismatch_detected=false
            local rb_swap_mismatch=false
            local rb_prefs_pending=false
            local rb_elec_pending=false
            local rb_rereg_pending=false
            local rb_editor_pending=false
            local rb_txn_active=false
            local rollback_slot="$STAGE_DIR/rollback-target.app"
            local prev_bak_id=""
            local rb_uid
            rb_uid=$(id -u)
            local rb_backup_path="$STAGE_DIR/previous.app"
            local rb_slot="$rollback_slot"
            # B21-07, B22-04 & R40 F-01: Write marker ALONE is sufficient to mark ql_prefs_pending=true;
            # journaled role-aware editor baseline with pending restore marks rb_editor_pending=true!
            if [ -n "$QL_PREFS_WRITE_MARKER" ] && [ -f "$QL_PREFS_WRITE_MARKER" ]; then
                rb_prefs_pending=true
            fi
            if [ -n "$QL_ELECTION_WRITE_MARKER" ] && [ -f "$QL_ELECTION_WRITE_MARKER" ]; then
                rb_elec_pending=true
            fi
            if [ "${SET_DEFAULT_EDITOR:-false}" != true ] \
                && { [ "${LSREGISTER_INTENT_STARTED:-false}" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ]; } \
                && { [ "${DEV_EDITOR_RESTORE_PENDING:-false}" = true ] || [ "${DEV_EDITOR_ROLLBACK_REQUIRED:-false}" = true ]; } \
                && [ "${DEV_EDITOR_BASELINE_MODE:-unverified}" = "native-roles" ] \
                && [ -n "${DEV_EDITOR_BASELINE_FILE:-}" ] && [ -f "${DEV_EDITOR_BASELINE_FILE:-}" ]; then
                rb_editor_pending=true
            fi
            if [ -d "$STAGE_DIR/previous.app" ] && [ ! -L "$STAGE_DIR/previous.app" ] \
                && { [ "${LSREGISTER_INTENT_STARTED:-false}" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ]; }; then
                local init_prev_bak_id=""
                init_prev_bak_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
                if [ -n "$INITIAL_TARGET_ID" ] && [ "$init_prev_bak_id" = "$INITIAL_TARGET_ID" ] && validate_flux_bundle_at_path "$STAGE_DIR/previous.app" && [ -d "$STAGE_DIR/previous.app/Contents/PlugIns/MarkdownPreview.appex" ]; then
                    rb_rereg_pending=true
                fi
            fi

            if [ "$INITIAL_TARGET_STATE" = "present" ] && [ -n "$INITIAL_TARGET_ID" ] && [ -n "$STAGED_OBJECT_ID" ] && { [ -e "$STAGE_DIR/FluxMarkdown.app" ] || [ -L "$STAGE_DIR/FluxMarkdown.app" ]; }; then
                local ms_target_id="" ms_staged_id="" ms_prev_id=""
                ms_target_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                ms_staged_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/FluxMarkdown.app" 2>/dev/null || true)
                ms_prev_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
                if [ "$ms_target_id" = "$STAGED_OBJECT_ID" ] && [ "$ms_staged_id" = "$INITIAL_TARGET_ID" ] && [ -z "$ms_prev_id" ]; then
                    # B19-01 (P1): Forward RENAME_SWAP ran, then shell + helper were interrupted
                    # BEFORE rename(staged, previous.app)! Reverse swap to put old app back at target!
                    local ms_rev_rc=0
                    python3 - "$STAGE_DIR/FluxMarkdown.app" "$TARGET_APP" "$INITIAL_TARGET_ID" "$STAGED_OBJECT_ID" <<'PY_CLEANUP_MIDSWAP_REV' || ms_rev_rc=$?
import ctypes, os, sys
staged_p, target_p, exp_old, exp_new = sys.argv[1:5]
if os.environ.get("FLUX_TEST_FAIL_CLEANUP_MIDSWAP_REV") == "1":
    raise SystemExit(1)
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
if libc.renameatx_np(-2, os.fsencode(staged_p), -2, os.fsencode(target_p), 0x00000002) != 0:
    raise SystemExit(1)
st_t = os.lstat(target_p)
st_s = os.lstat(staged_p)
if f"{st_t.st_dev}:{st_t.st_ino}" != exp_old or f"{st_s.st_dev}:{st_s.st_ino}" != exp_new:
    raise SystemExit(2)
PY_CLEANUP_MIDSWAP_REV
                    if [ "$ms_rev_rc" -eq 0 ]; then
                        restored_by_swap=true
                        PLACED=false
                        echo "⚠️  Reversed interrupted forward swap in cleanup; previous $TARGET_APP restored untouched." >&2
                    else
                        mid_swap_ambiguous=true
                        keep_stage=true
                        can_restore_previous=false
                        echo "⚠️  Could not verify mid-swap reversal (rc=$ms_rev_rc); preserving $STAGE_DIR and $TXN_FILE untouched." >&2
                    fi
                elif [ "$ms_target_id" = "$INITIAL_TARGET_ID" ] && [ "$ms_staged_id" = "$STAGED_OBJECT_ID" ] && [ -z "$ms_prev_id" ]; then
                    : # Pre-placement: original target untouched, staged copy not yet moved.
                elif [ -z "$ms_target_id" ] && [ "$ms_staged_id" = "$STAGED_OBJECT_ID" ] && [ "$ms_prev_id" = "$INITIAL_TARGET_ID" ]; then
                    : # Fallback 2-move midpoint (after mv target -> previous.app, before RENAME_EXCL); let exclusive restore put previous.app back.
                else
                    mid_swap_ambiguous=true
                    keep_stage=true
                    can_restore_previous=false
                    echo "⚠️  Ambiguous mid-swap state in cleanup (target=${ms_target_id:-absent}, staged=${ms_staged_id:-absent}, prev=${ms_prev_id:-absent}); preserving $STAGE_DIR and $TXN_FILE untouched." >&2
                fi
            fi

            if [ "$restored_by_swap" != true ] && [ "$mid_swap_ambiguous" != true ] && [ ! -e "$STAGE_DIR/FluxMarkdown.app" ] && [ ! -L "$STAGE_DIR/FluxMarkdown.app" ] && { [ -e "$TARGET_APP" ] || [ -L "$TARGET_APP" ]; } && [ -n "$STAGED_OBJECT_ID" ]; then
                local pre_iso_id
                pre_iso_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                if [ "$pre_iso_id" != "$STAGED_OBJECT_ID" ]; then
                    if [ -e "$STAGE_DIR/previous.app" ] || [ -L "$STAGE_DIR/previous.app" ] || [ "$PLACED" = true ]; then
                        keep_stage=true
                        can_restore_previous=false
                        echo "⚠️  $TARGET_APP ownership changed before rollback deletion (${pre_iso_id:-absent} != $STAGED_OBJECT_ID); leaving current target untouched and preserving backup at $STAGE_DIR/previous.app" >&2
                    fi
                else
                    local has_prev_backup=false
                    if [ -e "$STAGE_DIR/previous.app" ] || [ -L "$STAGE_DIR/previous.app" ]; then
                        if [ -d "$STAGE_DIR/previous.app" ] && [ ! -L "$STAGE_DIR/previous.app" ]; then
                            prev_bak_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
                        fi
                        # B19-05 (P2): Require exact pinned INITIAL_TARGET_ID match — NEVER adopt a substituted backup!
                        if [ -n "$INITIAL_TARGET_ID" ] && [ "$prev_bak_id" = "$INITIAL_TARGET_ID" ] && validate_flux_bundle_at_path "$STAGE_DIR/previous.app"; then
                            has_prev_backup=true
                        else
                            backup_mismatch_detected=true
                            keep_stage=true
                            can_restore_previous=false
                            echo "❌ Refusing rollback adoption of $STAGE_DIR/previous.app: identity (${prev_bak_id:-invalid}) does not match pinned original target ID (${INITIAL_TARGET_ID:-empty}); preserving $TARGET_APP, $STAGE_DIR, and $TXN_FILE untouched." >&2
                        fi
                    elif [ "$INITIAL_TARGET_STATE" = "present" ]; then
                        backup_mismatch_detected=true
                        keep_stage=true
                        can_restore_previous=false
                        echo "❌ Previous target backup $STAGE_DIR/previous.app is missing while rolling back upgrade; preserving $TARGET_APP and $TXN_FILE untouched." >&2
                    fi
                    if [ -n "$QL_PREFS_WRITE_MARKER" ] && [ -f "$QL_PREFS_WRITE_MARKER" ]; then
                        rb_prefs_pending=true
                    fi
                    if [ -n "$QL_ELECTION_WRITE_MARKER" ] && [ -f "$QL_ELECTION_WRITE_MARKER" ]; then
                        rb_elec_pending=true
                    fi
                    if [ "$has_prev_backup" = true ] && [ -d "$STAGE_DIR/previous.app/Contents/PlugIns/MarkdownPreview.appex" ] \
                        && { [ "${LSREGISTER_INTENT_STARTED:-false}" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ]; }; then
                        rb_rereg_pending=true
                    fi

                    local allow_swap_rollback=true
                    if [ "$backup_mismatch_detected" != true ] && [ "$has_prev_backup" = true ] && [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
                        if [ "$rb_rereg_pending" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ] || [ "$rb_editor_pending" = true ]; then
                            # B21-06 (P2): Require verified pre-swap rollback checkpoint whenever pending
                            # work exists; abort swap and preserve install journal + both bundles on failure!
                            if write_rollback_txn_verified "true" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                                "$rb_backup_path" "$INITIAL_TARGET_ID" "$rb_slot" "$STAGED_OBJECT_ID" \
                                "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                "$rb_editor_pending" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}"; then
                                rb_txn_active=true
                            else
                                allow_swap_rollback=false
                                keep_stage=true
                                can_restore_previous=false
                                echo "❌ Could not persist rollback checkpoint $TXN_FILE before reverse swap; leaving installed bundle at $TARGET_APP and previous backup preserved at $STAGE_DIR/previous.app." >&2
                            fi
                        fi
                    fi
                    if [ "$allow_swap_rollback" = true ] && [ "$backup_mismatch_detected" != true ] && [ "$has_prev_backup" = true ] && [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
                        local rb_swap_rc=0
                        python3 - "$STAGE_DIR/previous.app" "$TARGET_APP" "$INITIAL_TARGET_ID" "$STAGED_OBJECT_ID" <<'PY_ROLLBACK_SWAP' || rb_swap_rc=$?
import ctypes, os, sys
from pathlib import Path
prev_p, target_p, expected_prev, expected_staged = sys.argv[1:5]
ready_f = os.environ.get("FLUX_TEST_ROLLBACK_SWAP_READY_FILE")
release_f = os.environ.get("FLUX_TEST_ROLLBACK_SWAP_RELEASE_FILE")
if ready_f:
    Path(ready_f).write_text("ready\n", encoding="utf-8")
if release_f:
    import time as _t
    _dl = _t.monotonic() + 10.0
    while _t.monotonic() < _dl and not Path(release_f).exists():
        _t.sleep(0.02)
def dev_ino(p: str) -> str:
    try:
        st = os.lstat(p)
        return f"{st.st_dev}:{st.st_ino}"
    except OSError:
        return ""
# B23-05: Re-verify BOTH backup and target identities immediately BEFORE RENAME_SWAP!
if not expected_prev or not expected_staged or dev_ino(prev_p) != expected_prev or dev_ino(target_p) != expected_staged:
    raise SystemExit(2)
post_ready = os.environ.get("FLUX_TEST_SWAP_POST_PRECHECK_READY_FILE")
post_rel = os.environ.get("FLUX_TEST_SWAP_POST_PRECHECK_RELEASE_FILE")
if post_ready:
    Path(post_ready).write_text("ready\n", encoding="utf-8")
if post_rel:
    import time as _t2
    _dl2 = _t2.monotonic() + 10.0
    while _t2.monotonic() < _dl2 and not Path(post_rel).exists():
        _t2.sleep(0.02)
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(-2, os.fsencode(prev_p), -2, os.fsencode(target_p), 0x00000002)
if rc != 0:
    raise SystemExit(1)
new_t_id = dev_ino(target_p)
disp_id = dev_ino(prev_p)
if new_t_id == expected_prev and disp_id == expected_staged:
    raise SystemExit(0)
# B19-06 & B23-05: Post-swap identity mismatch (changed target OR changed backup)!
# Reverse verified swap symmetrically whenever both sides remain positively identified!
if new_t_id and disp_id and dev_ino(target_p) == new_t_id and dev_ino(prev_p) == disp_id:
    if libc.renameatx_np(-2, os.fsencode(prev_p), -2, os.fsencode(target_p), 0x00000002) == 0:
        if dev_ino(target_p) == disp_id and dev_ino(prev_p) == new_t_id:
            raise SystemExit(2)
raise SystemExit(3)
PY_ROLLBACK_SWAP
                        if [ "$rb_swap_rc" -eq 0 ]; then
                            restored_by_swap=true
                            if [ "$rb_editor_pending" = true ] || [ "$rb_rereg_pending" = true ]; then
                                # R40 F-01 & R62 I-F08: Keep the displaced staged bundle at rollback_slot
                                # until BOTH editor restoration AND rollback re-registration finish!
                                if python3 - "$STAGE_DIR/previous.app" "$rollback_slot" "$STAGED_OBJECT_ID" <<'PY_KEEP_SWAP_SLOT'
import ctypes, os, sys
src, dst, exp_id = sys.argv[1:4]
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
if libc.renameatx_np(-2, os.fsencode(src), -2, os.fsencode(dst), 0x00000004) != 0:
    raise SystemExit(1)
st = os.lstat(dst)
if f"{st.st_dev}:{st.st_ino}" != exp_id:
    raise SystemExit(2)
PY_KEEP_SWAP_SLOT
                                then
                                    pending_cleanup_slot="$rollback_slot"
                                else
                                    keep_stage=true
                                    rb_txn_active=true
                                fi
                                write_rollback_txn_verified "false" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                                    "$rb_backup_path" "$INITIAL_TARGET_ID" "${pending_cleanup_slot:-$rb_slot}" "$STAGED_OBJECT_ID" \
                                    "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                    "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                    "$rb_editor_pending" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" && rb_txn_active=true || true
                            else
                                if [ "$rb_rereg_pending" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ]; then
                                    write_rollback_txn_verified "false" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                                        "$rb_backup_path" "$INITIAL_TARGET_ID" "$rb_slot" "$STAGED_OBJECT_ID" \
                                        "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                        "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                        "false" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" && rb_txn_active=true || true
                                fi
                                # B23-02: Quarantine + verify displaced staged bundle identity BEFORE deletion!
                                local rm_prev_rc=0
                                remove_verified_bundle_quarantined "$STAGE_DIR/previous.app" "$STAGED_OBJECT_ID" "$STAGE_DIR" "$STAGE_DIR_ID" || rm_prev_rc=$?
                                if [ "$rm_prev_rc" -ne 0 ]; then
                                    keep_stage=true
                                    if [ "$rm_prev_rc" -eq 2 ]; then
                                        rb_txn_active=true
                                    fi
                                    echo "⚠️  Previous $TARGET_APP restored atomically, but failed to remove failed staged bundle at $STAGE_DIR/previous.app (rc=$rm_prev_rc)" >&2
                                elif [ "$rb_rereg_pending" != true ] && [ "$rb_prefs_pending" != true ] && [ "$rb_elec_pending" != true ]; then
                                    rm -f "$TXN_FILE" || true
                                    rb_txn_active=false
                                fi
                            fi
                        elif [ "$rb_swap_rc" -eq 2 ] || [ "$rb_swap_rc" -eq 3 ]; then
                            rb_swap_mismatch=true
                            keep_stage=true
                            can_restore_previous=false
                            if [ "$rb_swap_rc" -eq 2 ]; then
                                echo "⚠️  $TARGET_APP or $STAGE_DIR/previous.app changed concurrently before rollback swap; preserved both bundles and journal at $TXN_FILE untouched." >&2
                            else
                                echo "⚠️  $TARGET_APP or $STAGE_DIR/previous.app changed concurrently before rollback swap and reversal could not be confirmed; preserving $TARGET_APP, $STAGE_DIR/previous.app, and $TXN_FILE untouched." >&2
                            fi
                        fi
                    fi
                    if [ "$allow_swap_rollback" = true ] && [ "$restored_by_swap" != true ] && [ "$backup_mismatch_detected" != true ] && [ "$rb_swap_mismatch" != true ]; then
                        local allow_fallback_isolate=true
                        if [ "$has_prev_backup" = true ] || [ "$rb_editor_pending" = true ]; then
                            # B16-02 & R40 F-01: Require verified rollback-phase TXN write BEFORE moving TARGET_APP on fallback volumes or fresh installs with pending editor recovery!
                            if write_rollback_txn_verified "true" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                                "$rb_backup_path" "$INITIAL_TARGET_ID" "$rollback_slot" "$STAGED_OBJECT_ID" \
                                "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                "$rb_editor_pending" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}"; then
                                rb_txn_active=true
                            else
                                allow_fallback_isolate=false
                                keep_stage=true
                                can_restore_previous=false
                                echo "❌ Could not persist rollback recovery journal $TXN_FILE before moving $TARGET_APP; leaving installed bundle at $TARGET_APP and previous backup preserved at $STAGE_DIR/previous.app" >&2
                            fi
                        fi
                        if [ "$allow_fallback_isolate" = true ] && python3 - "$TARGET_APP" "$rollback_slot" <<'PY_STAGE_ROLLBACK'
import ctypes, os, sys
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(-2, os.fsencode(sys.argv[1]), -2, os.fsencode(sys.argv[2]), 0x00000004)
if rc != 0:
    raise SystemExit(1)
PY_STAGE_ROLLBACK
                        then
                            local moved_id
                            moved_id=$(/usr/bin/stat -f '%d:%i' "$rollback_slot" 2>/dev/null || true)
                            if [ "$moved_id" = "$STAGED_OBJECT_ID" ]; then
                                PLACED=true
                                pending_cleanup_slot="$rollback_slot"
                                if [ "${FLUX_TEST_EXIT_AFTER_ROLLBACK_ISOLATE:-0}" = "1" ]; then
                                    kill -KILL $$
                                fi
                            else
                                keep_stage=true
                                can_restore_previous=false
                                if python3 - "$rollback_slot" "$TARGET_APP" <<'PY_RESTORE_INTERVENING'
import ctypes, os, sys
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(-2, os.fsencode(sys.argv[1]), -2, os.fsencode(sys.argv[2]), 0x00000004)
if rc != 0:
    raise SystemExit(1)
PY_RESTORE_INTERVENING
                                then
                                    echo "⚠️  $TARGET_APP ownership changed before rollback deletion ($moved_id != $STAGED_OBJECT_ID); restored intervening directory untouched and preserving backup at $STAGE_DIR/previous.app" >&2
                                else
                                    echo "⚠️  $TARGET_APP ownership changed before rollback deletion ($moved_id != $STAGED_OBJECT_ID); preserved intervening directory at $rollback_slot and backup at $STAGE_DIR/previous.app" >&2
                                fi
                            fi
                        elif [ "$allow_fallback_isolate" = true ] && [ "$PLACED" = true ]; then
                            keep_stage=true
                            can_restore_previous=false
                            echo "⚠️  Could not isolate $TARGET_APP into private rollback slot; leaving current target untouched and preserving backup at $STAGE_DIR/previous.app" >&2
                        fi
                    fi
                fi
            fi
            # Decouple preserving diagnostic files (`keep_stage`) from restoring `previous.app` (B7-13, B15-02, B19-05),
            # restore using atomic RENAME_EXCL + pinned INITIAL_TARGET_ID verification BEFORE removing failed rollback slot,
            # AND re-register restored host & extension with bounded helpers before checking election (B13-07).
            local previous_restored_on_disk="$restored_by_swap"
            if [ "$restored_by_swap" != true ] && [ "$can_restore_previous" = true ] && { [ -e "$STAGE_DIR/previous.app" ] || [ -L "$STAGE_DIR/previous.app" ]; }; then
                if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ]; then
                    local prev_id restored_id
                    prev_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
                    if [ -z "$INITIAL_TARGET_ID" ] || [ "$prev_id" != "$INITIAL_TARGET_ID" ] || [ -L "$STAGE_DIR/previous.app" ] || ! validate_flux_bundle_at_path "$STAGE_DIR/previous.app"; then
                        backup_mismatch_detected=true
                        keep_stage=true
                        echo "❌ Refusing exclusive restore of $STAGE_DIR/previous.app: identity (${prev_id:-invalid}) does not match pinned original target ID (${INITIAL_TARGET_ID:-empty}); preserving $STAGE_DIR and $TXN_FILE untouched." >&2
                    else
                        local allow_excl_restore=true
                        # B21-07 (P2): Persist pending Quick Look / re-registration / editor rollback checkpoint
                        # BEFORE exclusive restore when target was absent so interruption never loses it!
                        if [ "${rb_txn_active:-false}" != true ] && { [ "${rb_rereg_pending:-false}" = true ] || [ "${rb_prefs_pending:-false}" = true ] || [ "${rb_elec_pending:-false}" = true ] || [ "${rb_editor_pending:-false}" = true ]; }; then
                            if write_rollback_txn_verified "true" "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${rollback_slot:-}" "$STAGED_OBJECT_ID" \
                                "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                "${rb_editor_pending:-false}" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}"; then
                                rb_txn_active=true
                            else
                                allow_excl_restore=false
                                keep_stage=true
                                echo "❌ Could not persist rollback checkpoint $TXN_FILE before exclusive restore; preserving $STAGE_DIR/previous.app and $TXN_FILE untouched." >&2
                            fi
                        fi
                        if [ "$allow_excl_restore" = true ]; then
                            if python3 - "$STAGE_DIR/previous.app" "$TARGET_APP" <<'PY_RESTORE_EXCL'
import ctypes, os, sys
AT_FDCWD = -2
RENAME_EXCL = 0x00000004
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(AT_FDCWD, os.fsencode(sys.argv[1]), AT_FDCWD, os.fsencode(sys.argv[2]), RENAME_EXCL)
if rc != 0:
    err = ctypes.get_errno()
    sys.stderr.write(f"⚠️  Atomic exclusive restore of {sys.argv[2]} failed ({os.strerror(err)}, errno={err}).\n")
    raise SystemExit(1)
PY_RESTORE_EXCL
                            then
                                restored_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                                if [ -n "$INITIAL_TARGET_ID" ] && [ "$restored_id" = "$INITIAL_TARGET_ID" ]; then
                                    if [ "${rb_rereg_pending:-false}" = true ] || [ "${rb_prefs_pending:-false}" = true ] || [ "${rb_elec_pending:-false}" = true ] || [ "${rb_editor_pending:-false}" = true ]; then
                                        write_rollback_txn_verified "false" "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                            "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${rollback_slot:-}" "$STAGED_OBJECT_ID" \
                                            "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                            "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                            "${rb_editor_pending:-false}" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" && rb_txn_active=true || true
                                    elif [ -z "$pending_cleanup_slot" ]; then
                                        rm -f "$TXN_FILE" || true
                                        rb_txn_active=false
                                    fi
                                    previous_restored_on_disk=true
                                else
                                    keep_stage=true
                                    echo "⚠️  Restored $TARGET_APP identity mismatch ($restored_id != $INITIAL_TARGET_ID)." >&2
                                fi
                            else
                                keep_stage=true
                                echo "❌ Installation failed and automatic restore failed; previous app preserved at $STAGE_DIR/previous.app" >&2
                            fi
                        fi
                    fi
                else
                    keep_stage=true
                    echo "⚠️  $TARGET_APP already exists; preserving previous app backup at $STAGE_DIR/previous.app" >&2
                fi
            fi
            if [ "$previous_restored_on_disk" = true ]; then
                # R43 F-03: Only run LaunchServices/Quick Look re-registration on live rollback
                # when `rb_rereg_pending=true` (i.e. registration intent had already started or QL
                # state was written); an abort before registration intent leaves the original bundle
                # inode untouched with zero LaunchServices mutation!
                if [ "${rb_rereg_pending:-false}" = true ]; then
                    # R42 F-04: Re-journal pending rollback editor reconciliation BEFORE running old-app
                    # registration so even a crash mid-reregistration remembers to reconcile afterward!
                    if [ "${rb_editor_pending:-false}" = true ] && { [ "${rb_txn_active:-false}" = true ] || [ "$TXN_OWNED_BY_THIS_RUN" = true ]; }; then
                        write_rollback_txn_verified "false" "true" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                            "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" \
                            "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                            "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                            "true" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" || true
                    fi
                    local rereg_ok=true
                    if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ]; then
                        rereg_ok=false
                        keep_stage=true
                        echo "⚠️  Skipped restored LaunchServices/Quick Look re-registration because a previous helper has unresolved child ownership." >&2
                    elif [ -d "$TARGET_APP/Contents/PlugIns/MarkdownPreview.appex" ]; then
                        local rereg_ls_out="$STAGE_DIR/rereg-ls.out" rereg_pk_out="$STAGE_DIR/rereg-pk.out"
                        local rereg_ls_rc=0 rereg_pk_rc=0
                        run_bounded_cmd "$rereg_ls_out" "$LSREGISTER_BIN" -f "$TARGET_APP" || rereg_ls_rc=$?
                        if [ "$rereg_ls_rc" -eq 0 ]; then
                            rm -f "$rereg_ls_out" || true
                        else
                            rereg_ok=false
                            keep_stage=true
                            if [ "$rereg_ls_rc" -eq 125 ]; then UNRESOLVED_CHILD_OWNERSHIP=true; fi
                            echo "⚠️  Restored LaunchServices registration failed (rc=$rereg_ls_rc); failure log preserved at $rereg_ls_out" >&2
                        fi
                        if [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ]; then
                            run_bounded_cmd "$rereg_pk_out" "$PLUGINKIT_BIN" -a "$TARGET_APP/Contents/PlugIns/MarkdownPreview.appex" || rereg_pk_rc=$?
                            if [ "$rereg_pk_rc" -eq 0 ]; then
                                rm -f "$rereg_pk_out" || true
                            else
                                rereg_ok=false
                                keep_stage=true
                                if [ "$rereg_pk_rc" -eq 125 ]; then UNRESOLVED_CHILD_OWNERSHIP=true; fi
                                echo "⚠️  Restored Quick Look plugin re-registration failed (rc=$rereg_pk_rc); failure log preserved at $rereg_pk_out" >&2
                            fi
                        fi
                    fi
                    if [ "$rereg_ok" = true ]; then
                        rb_rereg_pending=false
                        if [ "${rb_txn_active:-false}" = true ] || [ "$TXN_OWNED_BY_THIS_RUN" = true ]; then
                            write_rollback_txn_verified "false" "false" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" \
                                "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                "${rb_editor_pending:-false}" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" || true
                        fi
                        echo "⚠️  Installation failed; previous $TARGET_APP restored and re-registered." >&2
                    else
                        echo "⚠️  Installation failed; previous $TARGET_APP restored on disk, but re-registration recovery was incomplete (see warnings above)." >&2
                    fi
                else
                    echo "⚠️  Installation failed before registration; previous $TARGET_APP restored untouched." >&2
                fi
            fi
            local ql_keys_rc=0
            if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ]; then
                keep_stage=true
                echo "⚠️  Skipping Quick Look preference and election rollback due to unresolved child process ownership; preserving staging directory $STAGE_DIR" >&2
            else
                # F-07, R40 F-01 & R41 F-06: Only reconcile and clear editor recovery AFTER
                # rollback re-registration (`rb_rereg_pending`) has finished! If re-registration
                # is still pending, retain `rb_editor_pending=true` and `pending_cleanup_slot` so
                # the retry reconciles editors AFTER the final `lsregister -f` completes.
                if [ "${rb_rereg_pending:-false}" = true ] && [ "${rb_editor_pending:-false}" = true ]; then
                    keep_stage=true
                    rb_txn_active=true
                elif [ "${rb_editor_pending:-false}" = true ]; then
                    if verify_editor_baseline_snapshot "$DEV_EDITOR_BASELINE_FILE" "$DEV_EDITOR_BASELINE_ID" "$DEV_EDITOR_BASELINE_SHA256" "$STAGE_DIR" "$STAGE_DIR_ID" "$rb_uid"; then
                        local rb_ed_helper=""
                        rb_ed_helper=$(resolve_verified_editor_reconcile_helper "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" "$STAGE_DIR" "$INITIAL_TARGET_ID" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" || true)
                        local rb_ed_rc=0
                        if [ -n "$rb_ed_helper" ]; then
                            reconcile_dev_editor_baseline_roles "$DEV_EDITOR_BASELINE_FILE" "$DEV_EDITOR_BASELINE_MODE" "$STAGE_DIR" "$rb_ed_helper" || rb_ed_rc=$?
                        else
                            rb_ed_rc=1
                        fi
                        if [ "$rb_ed_rc" -eq 0 ] || [ "$rb_ed_rc" -eq 10 ]; then
                            rb_editor_pending=false
                            DEV_EDITOR_RESTORE_PENDING=false
                            if [ "${rb_txn_active:-false}" = true ] || [ "$TXN_OWNED_BY_THIS_RUN" = true ]; then
                                write_rollback_txn_verified "false" "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                    "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" \
                                    "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                    "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                    "false" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" || true
                            fi
                        elif [ "$rb_ed_rc" -eq 125 ]; then
                            UNRESOLVED_CHILD_OWNERSHIP=true
                            keep_stage=true
                            rb_txn_active=true
                        else
                            keep_stage=true
                            rb_txn_active=true
                            echo "⚠️  Could not verify default Markdown editor restoration during rollback (rc=$rb_ed_rc); retaining recovery state in $TXN_FILE." >&2
                        fi
                    else
                        keep_stage=true
                        rb_txn_active=true
                        echo "⚠️  Default Markdown editor baseline snapshot failed identity verification during rollback; retaining $TXN_FILE untouched." >&2
                    fi
                fi
                # B23-02, R40 F-01 & R41 F-06: Remove pending_cleanup_slot ONLY after BOTH re-registration and editor restoration are no longer pending!
                if [ "${rb_rereg_pending:-false}" != true ] && [ "${rb_editor_pending:-false}" != true ] && [ -n "$pending_cleanup_slot" ] && { [ -e "$pending_cleanup_slot" ] || [ -L "$pending_cleanup_slot" ]; }; then
                    local rm_slot_rc=0
                    remove_verified_bundle_quarantined "$pending_cleanup_slot" "$STAGED_OBJECT_ID" "$STAGE_DIR" "$STAGE_DIR_ID" || rm_slot_rc=$?
                    if [ "$rm_slot_rc" -ne 0 ]; then
                        keep_stage=true
                        if [ "$rm_slot_rc" -eq 2 ]; then
                            rb_txn_active=true
                        fi
                        echo "⚠️  Failed to remove staged rollback bundle $pending_cleanup_slot (rc=$rm_slot_rc); retaining staging directory $STAGE_DIR" >&2
                    fi
                fi
                # B22-04: Require ONLY QL_PREFS_WRITE_MARKER to exist; do NOT skip rollback when QL_PREFS_SNAPSHOT is missing!
                if [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ] && [ -n "$QL_PREFS_WRITE_MARKER" ] && [ -f "$QL_PREFS_WRITE_MARKER" ]; then
                    restore_ql_keys "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" || ql_keys_rc=$?
                    if [ "$ql_keys_rc" -eq 0 ]; then
                        rb_prefs_pending=false
                        if [ "${rb_txn_active:-false}" = true ] || [ "$TXN_OWNED_BY_THIS_RUN" = true ]; then
                            write_rollback_txn_verified "false" "${rb_rereg_pending:-false}" "false" "${rb_elec_pending:-false}" \
                                "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" \
                                "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                                "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                                "${rb_editor_pending:-false}" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" || true
                        fi
                    elif [ "$ql_keys_rc" -eq 125 ]; then
                        UNRESOLVED_CHILD_OWNERSHIP=true
                        keep_stage=true
                        echo "⚠️  Quick Look preference rollback left unresolved child ownership; skipping further writes and preserving snapshot at $QL_PREFS_SNAPSHOT" >&2
                    elif [ "$ql_keys_rc" -ne 0 ]; then
                        keep_stage=true
                        echo "⚠️  Quick Look preference rollback failed; snapshot preserved at $QL_PREFS_SNAPSHOT" >&2
                    fi
                fi
                if [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ] && [ "$ql_keys_rc" -ne 125 ] && [ -n "$QL_ELECTION_WRITE_MARKER" ] && [ -f "$QL_ELECTION_WRITE_MARKER" ]; then
                    local ql_elec_rc=0
                    restore_ql_election "$QL_ELECTION_WRITE_MARKER" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" || ql_elec_rc=$?
                    if [ "$ql_elec_rc" -eq 0 ]; then
                        rb_elec_pending=false
                    elif [ "$ql_elec_rc" -eq 125 ]; then
                        UNRESOLVED_CHILD_OWNERSHIP=true
                        keep_stage=true
                        echo "⚠️  Quick Look extension election rollback left unresolved child ownership; journal preserved at $QL_ELECTION_WRITE_MARKER" >&2
                    elif [ "$ql_elec_rc" -ne 0 ]; then
                        keep_stage=true
                        echo "⚠️  Quick Look extension election rollback failed; journal preserved at $QL_ELECTION_WRITE_MARKER" >&2
                    fi
                fi
            fi
            # B17-17, B19-01, B19-05, B19-06, R40 F-01: Persist pending rollback records whenever restoration
            # is not positively verified against pinned INITIAL_TARGET_ID or user-state/editor recovery remains!
            local bundle_restored_on_disk=false
            if [ "$INITIAL_TARGET_STATE" = "present" ]; then
                if [ "$previous_restored_on_disk" = true ]; then
                    bundle_restored_on_disk=true
                elif [ "${mid_swap_ambiguous:-false}" != true ] && [ "${backup_mismatch_detected:-false}" != true ] && [ "${rb_swap_mismatch:-false}" != true ] && [ ! -e "$STAGE_DIR/previous.app" ] && [ ! -L "$STAGE_DIR/previous.app" ] && [ "$PLACED" != true ]; then
                    local cur_chk_id=""
                    cur_chk_id=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                    if [ -n "$INITIAL_TARGET_ID" ] && [ "$cur_chk_id" = "$INITIAL_TARGET_ID" ]; then
                        bundle_restored_on_disk=true
                    fi
                fi
            else
                if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ]; then
                    bundle_restored_on_disk=true
                fi
            fi
            if [ "${rb_txn_active:-false}" = true ] || [ "$TXN_OWNED_BY_THIS_RUN" = true ] || [ "${rb_rereg_pending:-false}" = true ] || [ "${rb_prefs_pending:-false}" = true ] || [ "${rb_elec_pending:-false}" = true ] || [ "${rb_editor_pending:-false}" = true ]; then
                if [ "$bundle_restored_on_disk" = true ] && [ "$UNRESOLVED_CHILD_OWNERSHIP" != true ] && [ "${rb_rereg_pending:-false}" != true ] && [ "${rb_prefs_pending:-false}" != true ] && [ "${rb_elec_pending:-false}" != true ] && [ "${rb_editor_pending:-false}" != true ]; then
                    # B21-02 & B22-01: Persist terminal rollback record BEFORE verified stage cleanup;
                    # retain cleanup journal and replacement directory if stage verification fails!
                    local term_txn_ok=true
                    if [ -e "$TXN_FILE" ] || [ -L "$TXN_FILE" ]; then
                        if ! write_rollback_txn_verified "false" "false" "false" "false" \
                            "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" \
                            "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$rb_uid" "$INITIAL_TARGET_STATE" \
                            "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                            "false" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}"; then
                            term_txn_ok=false
                            keep_stage=true
                            echo "❌ Failed to persist terminal rollback completion record $TXN_FILE; retaining recovery inputs in $STAGE_DIR." >&2
                        fi
                    fi
                    if [ "$term_txn_ok" = true ]; then
                        local rb_clean_rc=0
                        if [ "$keep_stage" = false ]; then
                            cleanup_verified_dev_stage_dir "$STAGE_DIR" "$STAGE_DIR_ID" "$(id -u)" "$STAGED_OBJECT_ID" "$INITIAL_TARGET_ID" 0 || rb_clean_rc=$?
                            if [ "$rb_clean_rc" -eq 0 ]; then
                                STAGE_DIR=""
                            else
                                keep_stage=true
                                echo "⚠️  Retaining cleanup record $TXN_FILE because rollback staging cleanup of $STAGE_DIR was not verified (rc=$rb_clean_rc)." >&2
                            fi
                        fi
                        if [ "$rb_clean_rc" -eq 0 ] && [ "$keep_stage" = false ] && [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" != "1" ]; then
                            rm -f "$TXN_FILE" || true
                        fi
                    fi
                else
                    keep_stage=true
                    # B20-04: Preserve both backup and staged paths (and resolve actual backup location
                    # when mid-swap reversal failed while the old bundle still resides at staged)!
                    local final_bak_path="" final_bak_id=""
                    if [ "$INITIAL_TARGET_STATE" = "present" ]; then
                        final_bak_path="$STAGE_DIR/previous.app"
                        final_bak_id="$INITIAL_TARGET_ID"
                        if [ ! -e "$STAGE_DIR/previous.app" ] && [ ! -L "$STAGE_DIR/previous.app" ] && [ -d "$STAGE_DIR/FluxMarkdown.app" ] && [ ! -L "$STAGE_DIR/FluxMarkdown.app" ]; then
                            local cur_stg_bak_id=""
                            cur_stg_bak_id=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/FluxMarkdown.app" 2>/dev/null || true)
                            if [ -n "$INITIAL_TARGET_ID" ] && [ "$cur_stg_bak_id" = "$INITIAL_TARGET_ID" ]; then
                                final_bak_path="$STAGE_DIR/FluxMarkdown.app"
                            fi
                        fi
                    fi
                    write_rollback_txn_verified "$( [ "$bundle_restored_on_disk" = true ] && echo false || echo true )" \
                        "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                        "$final_bak_path" "$final_bak_id" "${pending_cleanup_slot:-$rollback_slot}" "$STAGED_OBJECT_ID" \
                        "${QL_PREFS_SNAPSHOT:-}" "${QL_PREFS_WRITE_MARKER:-}" "${QL_ELECTION_WRITE_MARKER:-}" "$(id -u)" "$INITIAL_TARGET_STATE" \
                        "$STAGE_DIR" "$STAGE_DIR_ID" "$STAGE_DIR/FluxMarkdown.app" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" \
                        "${rb_editor_pending:-false}" "${DEV_EDITOR_BASELINE_MODE:-}" "${DEV_EDITOR_BASELINE_FILE:-}" "${DEV_EDITOR_BASELINE_ID:-}" "${DEV_EDITOR_BASELINE_SHA256:-}" "${DEV_EDITOR_HELPER_BIN:-}" "${DEV_EDITOR_HELPER_ID:-}" || true
                fi
            fi
        fi
        if [ "$keep_stage" = false ] && [ -n "$STAGE_DIR" ] && { [ -e "$STAGE_DIR" ] || [ -L "$STAGE_DIR" ]; }; then
            local final_clean_rc=0
            local allow_final_prev=0
            if [ "$INSTALL_COMPLETED" = true ] && [ "$INITIAL_TARGET_STATE" = "present" ] && [ -n "$INITIAL_TARGET_ID" ]; then
                allow_final_prev=1
            fi
            cleanup_verified_dev_stage_dir "$STAGE_DIR" "$STAGE_DIR_ID" "$(id -u)" "$STAGED_OBJECT_ID" "$INITIAL_TARGET_ID" "$allow_final_prev" || final_clean_rc=$?
            if [ "$final_clean_rc" -ne 0 ]; then
                keep_stage=true
                echo "⚠️  Retaining staging path $STAGE_DIR untouched because live cleanup verification failed (rc=$final_clean_rc)." >&2
            fi
        fi
    fi
    if [ -n "$TEMP_QUICKLOOK_ENTITLEMENTS" ] && [ -f "$TEMP_QUICKLOOK_ENTITLEMENTS" ]; then
        rm -f "$TEMP_QUICKLOOK_ENTITLEMENTS" || true
    fi
    # B33-33: Preserve the post-commit helper working directory when duti/swift left unresolved
    # child ownership so active helper inputs and diagnostics are never deleted before quiescence!
    if [ -n "$SWIFT_TMP_DIR" ] && [ -d "$SWIFT_TMP_DIR" ]; then
        if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ] || [ "$DEFAULT_HANDLER_UNRESOLVED" = true ]; then
            echo "⚠️  Preserving default-handler helper directory $SWIFT_TMP_DIR because child cleanup was unresolved." >&2
        else
            rm -rf "$SWIFT_TMP_DIR" || true
        fi
    fi
    if [ "$UNRESOLVED_CHILD_OWNERSHIP" = true ] && [ "${SIGNAL_EXIT:-0}" -eq 0 ]; then
        status=125
    fi
    release_install_lock
    exit "$status"
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM
trap cleanup EXIT

echo "════════════════════════════════════════════════════════════════"
echo "  🚀 Installing Markdown QuickLook - $CONFIGURATION Configuration"
echo "════════════════════════════════════════════════════════════════"
echo ""

# 1. Build the app (skip if already built by make debug)
if [ "$SKIP_BUILD" = "false" ]; then
    echo "📦 Building application in $CONFIGURATION mode..."
    make app CONFIGURATION="$CONFIGURATION"
else
    echo "📦 Skipping build (already completed)..."
fi

# 2. Locate the built application for THIS checkout via Xcode build settings (never glob unrelated checkouts)
echo "🔍 Locating built application..."
APP_PATH="$EXPLICIT_APP_PATH"
if [ -z "$APP_PATH" ]; then
    APP_PATH="$(xcodebuild -project FluxMarkdown.xcodeproj -scheme Markdown -configuration "$CONFIGURATION" -showBuildSettings -json 2>/dev/null | python3 -c 'import json,sys; s=next(x["buildSettings"] for x in json.load(sys.stdin) if x["target"]=="Markdown"); print(s["TARGET_BUILD_DIR"]+"/"+s["FULL_PRODUCT_NAME"])')"
fi

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "❌ Error: Could not find built application at expected build path: ${APP_PATH:-<empty>}" >&2
    echo "   Please check if the build succeeded." >&2
    exit 1
fi

# Validate required nested components exist before touching target app directory
[ -x "$APP_PATH/Contents/MacOS/FluxMarkdown" ] || { echo "❌ Missing host binary in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex" ] || { echo "❌ Missing MarkdownPreview.appex in $APP_PATH" >&2; exit 1; }
[ -d "$APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc" ] || { echo "❌ Missing FluxMarkdownSearchLauncher.xpc in $APP_PATH" >&2; exit 1; }

# B33-12: BEFORE acquiring destination lock or creating staging directories, reject any overlap
# between the resolved input bundle (`APP_PATH`) and destination (`APP_DIR` / `TARGET_APP`),
# comparing BOTH canonical paths and real filesystem `(st_dev, st_ino)` ancestor identities!
python3 - "$APP_PATH" "$APP_DIR" "$TARGET_APP" <<'PY_CHK_OVERLAP'
import os, sys
from pathlib import Path

src_raw, app_dir_raw, target_raw = sys.argv[1:4]
src = Path(os.path.realpath(src_raw))
app_dir = Path(os.path.realpath(app_dir_raw))
target = app_dir / Path(target_raw).name

def _ancestors_dev_ino(p: Path) -> set[tuple[int, int]]:
    out: set[tuple[int, int]] = set()
    cur = p
    while True:
        try:
            st = os.stat(cur)
            out.add((st.st_dev, st.st_ino))
        except OSError:
            pass
        if cur.parent == cur:
            break
        cur = cur.parent
    return out

try:
    src_st = os.stat(src)
    src_id = (src_st.st_dev, src_st.st_ino)
except OSError as exc:
    sys.exit(f"❌ Cannot inspect source application bundle {src}: {exc}")

if app_dir == src or src in app_dir.parents or src_id in _ancestors_dev_ino(app_dir):
    sys.exit(
        f"❌ Refusing installation: destination directory {app_dir} lies equal to or inside input bundle {src}; "
        "refusing to create lock or staging files inside the source app."
    )

target_ancestors = _ancestors_dev_ino(src)
if src == target or target in src.parents:
    sys.exit(
        f"❌ Refusing installation: input bundle {src} lies equal to or inside replacement target {target}."
    )
if os.path.exists(target):
    try:
        tgt_st = os.stat(target)
        if (tgt_st.st_dev, tgt_st.st_ino) in target_ancestors:
            sys.exit(
                f"❌ Refusing installation: input bundle {src} aliases or lies inside existing target {target}."
            )
    except OSError:
        pass
PY_CHK_OVERLAP

echo "📋 Found app at: $APP_PATH"
echo "📋 Configuration: $CONFIGURATION"
echo "📋 Acquiring installer lock and staging bundle on target volume..."

acquire_install_lock
# B35-01: Under BOTH installer locks and BEFORE reconciling pending quarantine or interrupted
# install journals, refuse any install whose resolved source bundle (or any ancestor) overlaps
# a journal-owned stage, backup, or quarantine cleanup path so committed-recovery cleanup can
# NEVER delete a previous.app supplied as the rollback install source!
python3 - "$APP_PATH" "$TXN_FILE" "$QUARANTINE_JOURNAL_FILE" <<'PY_CHK_JOURNAL_SRC_OVERLAP' || exit 2
import json, os, sys
from pathlib import Path

src_raw, txn_raw, quar_raw = sys.argv[1:4]
src = Path(os.path.realpath(src_raw))
src_anc_ids: set[str] = set()
cur = src
while True:
    try:
        st = os.stat(cur)
        src_anc_ids.add(f"{st.st_dev}:{st.st_ino}")
    except OSError:
        pass
    if cur.parent == cur:
        break
    cur = cur.parent

def _contains_or_eq(outer: Path, inner: Path) -> bool:
    o = str(outer).rstrip("/").lower() or "/"
    i = str(inner).rstrip("/").lower() or "/"
    return i == o or i.startswith(o + "/")

for jp_str in (txn_raw, quar_raw):
    if not jp_str:
        continue
    jp = Path(jp_str)
    if jp.is_symlink() or not jp.is_file():
        continue
    try:
        obj = json.loads(jp.read_text(encoding="utf-8"))
    except Exception:
        continue
    if not isinstance(obj, dict):
        continue
    for ik in ("stage_dir_id", "backup_id", "staged_id", "quarantine_dir_id", "expected_bundle_id", "expected_id", "bundle_id"):
        iv = obj.get(ik)
        if isinstance(iv, str) and iv in src_anc_ids:
            sys.exit(
                f"❌ Refusing installation: input source ({src}) overlaps journal-owned cleanup identity "
                f"{ik}={iv} in {jp}. Copy the backup bundle outside the installer staging directory before retrying."
            )
    cleanup_paths = []
    for k in ("stage_dir", "backup", "staged", "backup_path", "staged_path", "rollback_slot", "ql_work_dir", "quarantine_dir", "quarantined_path"):
        v = obj.get(k)
        if isinstance(v, str) and v:
            cleanup_paths.append((k, v))
            if k in ("staged", "backup") and not obj.get("stage_dir"):
                sp = os.path.dirname(v)
                if os.path.basename(sp).startswith(".flux-"):
                    cleanup_paths.append((f"{k}_stage_dir", sp))
    qdir = obj.get("quarantine_dir")
    if isinstance(qdir, str) and qdir:
        for nk in ("target_name", "base_name"):
            bname = obj.get(nk)
            if isinstance(bname, str) and bname:
                cleanup_paths.append(("quarantined_entry", os.path.join(qdir, bname)))
    for k, raw_p in cleanup_paths:
        for probe in (raw_p, os.path.realpath(raw_p)):
            try:
                pst = os.lstat(probe)
                if f"{pst.st_dev}:{pst.st_ino}" in src_anc_ids:
                    sys.exit(
                        f"❌ Refusing installation: input source ({src}) overlaps journal-owned cleanup path "
                        f"{k}={raw_p} in {jp}. Copy the backup bundle outside the installer staging directory before retrying."
                    )
            except OSError:
                pass
        pr = Path(os.path.realpath(raw_p))
        if _contains_or_eq(pr, src) or _contains_or_eq(src, pr):
            sys.exit(
                f"❌ Refusing installation: input source ({src}) overlaps journal-owned cleanup path "
                f"{k}={pr} in {jp}. Copy the backup bundle outside the installer staging directory before retrying."
            )
PY_CHK_JOURNAL_SRC_OVERLAP
# B23-03 & B28-03: Reconcile ANY user-wide pending_commit and pending quarantine cleanup BEFORE
# reconciling interrupted install transactions or admitting rollback!
reconcile_ql_user_pending_commit
reconcile_pending_quarantine_cleanup
REC_TXN_RC=0
reconcile_interrupted_install_txn || REC_TXN_RC=$?
if [ "$REC_TXN_RC" -ne 0 ]; then
    if [ "$REC_TXN_RC" -eq 125 ]; then
        UNRESOLVED_CHILD_OWNERSHIP=true
        KEEP_STAGE_ON_EXIT=true
    fi
    exit "$REC_TXN_RC"
fi

# B01: Reconcile any abandoned native GUI Quick Look repair ledger under the shared native repair
# lock (FD 7) BEFORE sampling the installer Quick Look baseline so an interrupted GUI repair can
# never corrupt our baseline or undo this committed install on the next normal GUI launch!
RECON_GUI_RC=0
python3 - "$QL_NATIVE_GUI_LEDGER_FILE" "$DEFAULTS_BIN" "$PLUGINKIT_BIN" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" <<'PY_RECON_GUI_LEDGER' || RECON_GUI_RC=$?
from __future__ import annotations
import json, os, plistlib, re, stat, sys
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

ledger_path = Path(sys.argv[1])
defaults_bin, pluginkit_bin = sys.argv[2], sys.argv[3]
cmd_timeout = float(sys.argv[4])
unresolved_path = sys.argv[5]
domain = "com.apple.preferences.extensions.QuickLook"
ext_id = "com.xykong.Markdown.QuickLook"
app_id = "com.xykong.Markdown"

try:
    st = os.lstat(ledger_path)
except FileNotFoundError:
    sys.exit(0)
except OSError as exc:
    sys.exit(f"❌ Could not inspect native Quick Look repair ledger {ledger_path}: {exc}")

if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
    sys.exit(f"❌ Refusing unsafe native Quick Look repair ledger path: {ledger_path}")

def run_bounded(argv: list[str]) -> tuple[int, bytes, bytes]:
    rc, out, err = run_supervised_bytes(argv, cmd_timeout, unresolved_path)
    if rc == 125:
        sys.stderr.write(f"❌ Native Quick Look ledger reconciliation left unresolved child ownership: {argv!r}\n")
        raise SystemExit(125)
    return rc, out, err

try:
    raw_text = ledger_path.read_text(encoding="utf-8")
    obj = json.loads(raw_text)
except Exception as exc:
    sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} is unreadable or corrupt: {exc}")

if not isinstance(obj, dict):
    sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} root is not a JSON object.")

state = obj.get("transactionState")
schema_ver = obj.get("schemaVersion", 1)
if not isinstance(schema_ver, int) or isinstance(schema_ver, bool) or schema_ver not in (1, 2):
    sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has unsupported schemaVersion {schema_ver!r}; open FluxMarkdown to reconcile before installing.")
tx_id = obj.get("transactionID")
if not isinstance(tx_id, str) or not tx_id:
    sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has invalid transactionID.")

def current_tx_id_matches() -> bool:
    try:
        st2 = os.lstat(ledger_path)
        if stat.S_ISLNK(st2.st_mode) or not stat.S_ISREG(st2.st_mode):
            return False
        obj2 = json.loads(ledger_path.read_text(encoding="utf-8"))
        if not isinstance(obj2, dict):
            return False
        return obj2.get("transactionID") == tx_id
    except FileNotFoundError:
        return False
    except Exception:
        return False

def checkpoint_if_same_tx() -> None:
    if not current_tx_id_matches():
        sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} changed concurrently before checkpoint; aborting.")
    tmp_path = ledger_path.with_name(f"{ledger_path.name}.ckpt.{os.getpid()}")
    encoded = (json.dumps(obj, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
    try:
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            # R41 F-08: Loop full byte count with zero-progress guard, then verify complete
            # temp file contents before atomically replacing the live ledger!
            view = memoryview(encoded)
            total_written = 0
            while total_written < len(encoded):
                written = os.write(fd, view[total_written:])
                if written <= 0:
                    raise OSError("short or zero-progress write while checkpointing native ledger")
                total_written += written
            os.fsync(fd)
        finally:
            os.close(fd)
        if tmp_path.read_bytes() != encoded:
            raise OSError("checkpoint temporary file verification mismatch")
        os.replace(tmp_path, ledger_path)
        _dfd_led = os.open(str(ledger_path.parent), os.O_RDONLY)
        try:
            os.fsync(_dfd_led)
        finally:
            os.close(_dfd_led)
    except OSError as exc:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        sys.exit(f"❌ Failed to checkpoint native Quick Look repair ledger {ledger_path}: {exc}")

def unlink_if_same_tx() -> None:
    if not current_tx_id_matches():
        sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} changed concurrently before retirement; aborting.")
    try:
        os.unlink(ledger_path)
    except FileNotFoundError:
        pass
    except OSError as exc:
        sys.exit(f"❌ Failed to retire reconciled native Quick Look repair ledger {ledger_path}: {exc}")

if state == "committed":
    unlink_if_same_tx()
    sys.exit(0)

if state != "active":
    sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has unsupported transactionState {state!r}; open FluxMarkdown to reconcile before installing.")

# B07 & R41 F-14: Validate complete active schema-2 fields upfront (matching QuickLookRegistration.swift's
# validateCompleteActiveV2Ledger), including preEditors/preEditorRoles even when editorsRestored=true
# and election dependencies whenever wrotePluginElection=true or pluginElectionRollbackState=='pending'!
editors_restored = obj.get("editorsRestored")
if type(editors_restored) is not bool:
    sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has missing/invalid editorsRestored; open FluxMarkdown to reconcile before installing.")

has_pre_roles = "preEditorRoles" in obj and obj.get("preEditorRoles") is not None
has_pre_editors = "preEditors" in obj and obj.get("preEditors") is not None
pre_editors = obj.get("preEditors") if has_pre_editors else None
pre_roles = obj.get("preEditorRoles") if has_pre_roles else None
if has_pre_editors:
    if not isinstance(pre_editors, dict):
        sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has malformed preEditors.")
    for k, v in pre_editors.items():
        if not isinstance(k, str) or not k or not isinstance(v, str):
            sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has malformed preEditors value.")
if has_pre_roles:
    if not isinstance(pre_roles, dict):
        sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has malformed preEditorRoles.")
    for k, role_map in pre_roles.items():
        if not isinstance(k, str) or not k or not isinstance(role_map, dict):
            sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has malformed preEditorRoles entry.")
        for rk, v in role_map.items():
            if not isinstance(rk, str) or not rk or not isinstance(v, str):
                sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has malformed preEditorRoles value.")

# Check whether un-restored default-editor changes remain pending in the interrupted GUI ledger.
if not editors_restored:
    if not has_pre_roles and not has_pre_editors:
        sys.exit(
            f"❌ Native Quick Look repair ledger {ledger_path} has incomplete or malformed pre-editor baselines while editorsRestored=false; "
            "launch FluxMarkdown once to finish reconciliation before running scripts/install.sh."
        )
    has_non_self_editor = False
    if isinstance(pre_editors, dict):
        for v in pre_editors.values():
            if v and v.lower() != app_id.lower():
                has_non_self_editor = True
    if isinstance(pre_roles, dict):
        for role_map in pre_roles.values():
            for v in role_map.values():
                if v and v.lower() != app_id.lower():
                    has_non_self_editor = True
    if has_non_self_editor:
        sys.exit(
            f"❌ An interrupted GUI Quick Look repair ({ledger_path}) has un-restored default Markdown editor records; "
            "launch FluxMarkdown once to finish reconciliation before running scripts/install.sh."
        )

for bool_field in (
    "hasPreDisplayOrder",
    "hasPreUserHasOrdered",
    "wroteDisplayOrder",
    "displayOrderIntent",
    "wroteUserHasOrdered",
    "userHasOrderedIntent",
    "wrotePluginElection",
):
    if schema_ver >= 2 and type(obj.get(bool_field)) is not bool:
        sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} missing boolean {bool_field}; open FluxMarkdown to reconcile before installing.")

rollback_state = obj.get("pluginElectionRollbackState")
if schema_ver >= 2:
    if rollback_state not in ("unknown", "not-needed", "pending", "committed", "retired", "retired-ledger-failed", "rolled-back", "already-settled", "preserved-external"):
        sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has unsupported pluginElectionRollbackState {rollback_state!r}.")
    if "priorPluginElection" in obj and obj.get("priorPluginElection") is not None:
        if obj.get("priorPluginElection") not in ("unknown", "enabled", "disabled", "default", "absent", "unmatched", "ambiguous"):
            sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has unsupported priorPluginElection {obj.get('priorPluginElection')!r}.")
    # F-03: Accept valid pre-intent schema-2 baseline (unknown/unknown/wrote=false) as zero election work!
    if rollback_state == "unknown":
        if not (obj.get("wrotePluginElection") is False and obj.get("priorPluginElection") == "unknown"):
            sys.exit(f"❌ Native Quick Look repair ledger {ledger_path} has unsupported pluginElectionRollbackState {rollback_state!r}.")
    # F-04 & R41 F-14: Match native validateCompleteActiveV2Ledger dependent checks on v2!
    if obj.get("hasPreUserHasOrdered") is True:
        if type(obj.get("preUserHasOrdered")) is not bool:
            sys.exit(f"❌ Native ledger {ledger_path} has invalid preUserHasOrdered; refusing partial reconciliation.")
    elif obj.get("preUserHasOrdered") is not None:
        sys.exit(f"❌ Native ledger {ledger_path} has contradictory preUserHasOrdered; refusing partial reconciliation.")
    if obj.get("hasPreDisplayOrder") is True:
        pre_o_v2 = obj.get("preDisplayOrder")
        if not isinstance(pre_o_v2, list) or not all(isinstance(x, str) for x in pre_o_v2):
            sys.exit(f"❌ Native ledger {ledger_path} has invalid preDisplayOrder; refusing partial reconciliation.")
    elif obj.get("preDisplayOrder") is not None:
        sys.exit(f"❌ Native ledger {ledger_path} has contradictory preDisplayOrder; refusing partial reconciliation.")
    if obj.get("wrotePluginElection") is True or rollback_state == "pending":
        if obj.get("priorPluginElection") not in ("disabled", "default", "absent"):
            sys.exit(f"❌ Native schema-2 ledger {ledger_path} has invalid priorPluginElection {obj.get('priorPluginElection')!r}; refusing reconciliation.")
        v2_ext_path = obj.get("expectedExtensionPath")
        if not isinstance(v2_ext_path, str) or not v2_ext_path.startswith("/"):
            sys.exit(f"❌ Native schema-2 ledger {ledger_path} lacks valid absolute expectedExtensionPath; refusing reconciliation.")

# B-04 & F-04: Validate ALL dependent active-ledger fields, baselines, election rollback path,
# and written values UPFRONT before ANY preference/pluginkit write!
terminal_elec_states = {"not-needed", "retired", "rolled-back", "already-settled", "preserved-external"}
is_valid_pre_intent_v2 = (
    schema_ver >= 2
    and rollback_state == "unknown"
    and obj.get("wrotePluginElection") is False
    and obj.get("priorPluginElection") == "unknown"
)
elec_needs_reconcile = (not is_valid_pre_intent_v2) and (
    (rollback_state == "pending")
    or (obj.get("wrotePluginElection") is True and rollback_state not in terminal_elec_states)
)
pre_elec = obj.get("priorPluginElection")
exp_ext_path = obj.get("expectedExtensionPath")
if elec_needs_reconcile:
    if pre_elec not in ("disabled", "default", "absent"):
        sys.exit(f"❌ Native ledger {ledger_path} has unsupported priorPluginElection {pre_elec!r}; refusing partial reconciliation.")
    if schema_ver >= 2:
        if not isinstance(exp_ext_path, str) or not exp_ext_path.startswith("/"):
            sys.exit(f"❌ Native schema-2 ledger {ledger_path} lacks valid absolute expectedExtensionPath; refusing election rollback.")

need_user_ordered = (obj.get("userHasOrderedIntent") is True or obj.get("wroteUserHasOrdered") is True)
has_pre_flag = obj.get("hasPreUserHasOrdered")
pre_flag = obj.get("preUserHasOrdered")
if need_user_ordered:
    if type(has_pre_flag) is not bool:
        sys.exit(f"❌ Native ledger {ledger_path} missing boolean hasPreUserHasOrdered; refusing partial reconciliation.")
    if has_pre_flag and type(pre_flag) is not bool:
        sys.exit(f"❌ Native ledger {ledger_path} has invalid preUserHasOrdered; refusing partial reconciliation.")
    if not has_pre_flag and pre_flag is not None:
        sys.exit(f"❌ Native ledger {ledger_path} has contradictory preUserHasOrdered; refusing partial reconciliation.")
    if schema_ver >= 2:
        if obj.get("writtenUserHasOrdered") is not True:
            sys.exit(f"❌ Native schema-2 ledger {ledger_path} has missing or contradictory writtenUserHasOrdered; refusing partial reconciliation.")
elif schema_ver >= 2 and obj.get("writtenUserHasOrdered") is not None:
    if type(obj.get("writtenUserHasOrdered")) is not bool:
        sys.exit(f"❌ Native schema-2 ledger {ledger_path} has invalid writtenUserHasOrdered; refusing partial reconciliation.")

need_display_order = (obj.get("displayOrderIntent") is True or obj.get("wroteDisplayOrder") is True)
has_pre_order = obj.get("hasPreDisplayOrder")
pre_order = obj.get("preDisplayOrder")
written_order = obj.get("writtenDisplayOrder")
if need_display_order:
    if type(has_pre_order) is not bool:
        sys.exit(f"❌ Native ledger {ledger_path} missing boolean hasPreDisplayOrder; refusing partial reconciliation.")
    if has_pre_order:
        if not isinstance(pre_order, list) or not all(isinstance(x, str) for x in pre_order):
            sys.exit(f"❌ Native ledger {ledger_path} has invalid preDisplayOrder; refusing partial reconciliation.")
    elif pre_order is not None:
        sys.exit(f"❌ Native ledger {ledger_path} has contradictory preDisplayOrder; refusing partial reconciliation.")
    if schema_ver >= 2:
        if not isinstance(written_order, list) or len(written_order) == 0 or not all(isinstance(x, str) for x in written_order):
            sys.exit(f"❌ Native schema-2 ledger {ledger_path} requires nonempty string array writtenDisplayOrder; refusing partial reconciliation.")
    else:
        if written_order is not None and (not isinstance(written_order, list) or not all(isinstance(x, str) for x in written_order)):
            sys.exit(f"❌ Native ledger {ledger_path} has invalid writtenDisplayOrder; refusing partial reconciliation.")

def export_ql_prefs(label: str) -> dict:
    rc, out, err = run_bounded([defaults_bin, "export", domain, "-"])
    if rc == 0:
        if not out:
            sys.exit(f"❌ Quick Look export returned empty data during {label}")
        parsed = plistlib.loads(out)
        if not isinstance(parsed, dict):
            sys.exit(f"❌ Quick Look export root is not a dictionary during {label}")
        return parsed
    err_txt = (err.decode("utf-8", "replace") + "\n" + out.decode("utf-8", "replace")).lower()
    if "does not exist" in err_txt:
        d_rc, d_out, _ = run_bounded([defaults_bin, "domains"])
        if d_rc == 0:
            listed = {item.strip() for item in d_out.decode("utf-8", "replace").split(",") if item.strip()}
            if domain not in listed:
                return {}
    sys.exit(f"❌ Could not read Quick Look preferences during native ledger reconciliation ({label}, rc={rc})")

# 1. Reconcile userHasOrdered if owned by the interrupted GUI repair.
if need_user_ordered:
    live = export_ql_prefs("reconcile-userHasOrdered")
    # R41 F-09: Distinguish absent, valid boolean, and wrong-typed/unreadable live values so
    # malformed live preferences never silently retire outstanding recovery work!
    if "userHasOrdered" in live:
        live_flag = live["userHasOrdered"]
        if type(live_flag) is not bool:
            sys.exit(f"❌ Live Quick Look userHasOrdered has unexpected non-boolean type {type(live_flag).__name__}; retaining native ledger {ledger_path}.")
    else:
        live_flag = None
    if live_flag is True:
        if has_pre_flag:
            w_rc, _, w_err = run_bounded([defaults_bin, "write", domain, "userHasOrdered", "-bool", "true" if pre_flag else "false"])
            if w_rc != 0:
                sys.exit(f"❌ Failed restoring userHasOrdered from native ledger: {w_err.decode('utf-8', 'replace').strip()}")
        else:
            w_rc, _, w_err = run_bounded([defaults_bin, "delete", domain, "userHasOrdered"])
            if w_rc != 0:
                sys.exit(f"❌ Failed deleting userHasOrdered from native ledger: {w_err.decode('utf-8', 'replace').strip()}")
        rb = export_ql_prefs("verify-userHasOrdered")
        if has_pre_flag:
            if type(rb.get("userHasOrdered")) is not bool or rb.get("userHasOrdered") is not pre_flag:
                sys.exit("❌ Failed readback verification restoring userHasOrdered from native ledger.")
        else:
            if "userHasOrdered" in rb:
                sys.exit("❌ Failed readback verification deleting userHasOrdered from native ledger.")
    # F-05: Atomically clear reconciled userHasOrdered ownership & intent under the lock so a
    # retry after a later pluginkit failure never undoes a newer user preference choice!
    obj["wroteUserHasOrdered"] = False
    obj["userHasOrderedIntent"] = False
    if "userHasOrderedObservedComplete" in obj:
        obj["userHasOrderedObservedComplete"] = False
    obj.pop("writtenUserHasOrdered", None)
    checkpoint_if_same_tx()

# 2. Reconcile displayOrder if owned by the interrupted GUI repair.
if need_display_order:
    intended_order = written_order
    if intended_order is None:
        base_list = pre_order if has_pre_order else []
        intended_order = [ext_id] + [item for item in base_list if item != ext_id]
    live = export_ql_prefs("reconcile-displayOrder")
    # R41 F-09: Reject wrong-typed live displayOrder (non-list or non-string elements) as unreadable
    # and retain the ledger instead of treating it as an intentional third-party edit!
    if "displayOrder" in live:
        live_order = live["displayOrder"]
        if not isinstance(live_order, list) or not all(isinstance(x, str) for x in live_order):
            sys.exit(f"❌ Live Quick Look displayOrder has unexpected non-string-array type {type(live_order).__name__}; retaining native ledger {ledger_path}.")
    else:
        live_order = None
    if live_order == intended_order:
        if has_pre_order:
            if pre_order:
                w_rc, _, w_err = run_bounded([defaults_bin, "write", domain, "displayOrder", "-array", *pre_order])
            else:
                w_rc, _, w_err = run_bounded([defaults_bin, "write", domain, "displayOrder", "-array"])
            if w_rc != 0:
                sys.exit(f"❌ Failed restoring displayOrder from native ledger: {w_err.decode('utf-8', 'replace').strip()}")
        else:
            w_rc, _, w_err = run_bounded([defaults_bin, "delete", domain, "displayOrder"])
            if w_rc != 0:
                sys.exit(f"❌ Failed deleting displayOrder from native ledger: {w_err.decode('utf-8', 'replace').strip()}")
        rb = export_ql_prefs("verify-displayOrder")
        if has_pre_order:
            if rb.get("displayOrder") != pre_order:
                sys.exit("❌ Failed readback verification restoring displayOrder from native ledger.")
        else:
            if "displayOrder" in rb:
                sys.exit("❌ Failed readback verification deleting displayOrder from native ledger.")
    # F-05: Atomically clear reconciled displayOrder ownership & intent under the lock!
    obj["wroteDisplayOrder"] = False
    obj["displayOrderIntent"] = False
    if "displayOrderObservedComplete" in obj:
        obj["displayOrderObservedComplete"] = False
    obj.pop("writtenDisplayOrder", None)
    checkpoint_if_same_tx()

# 3. Reconcile pluginkit election if owned by the interrupted GUI repair using Swift's exact
#    `wrotePluginElection`, `pluginElectionRollbackState`, `priorPluginElection`, and path-bound
#    `expectedExtensionPath` contract + anchored multi-column parsing & readback verification (B07, B-03, F-06)!
if elec_needs_reconcile:
    id_re = re.compile(r'^\s*([+\-!?])?\s*' + re.escape(ext_id) + r'(?=$|\(|\s)')
    def query_copy_elections() -> tuple[list[str], list[str]]:
        p_rc, p_out, _ = run_bounded([pluginkit_bin, "-m", "-v", "-i", ext_id])
        if p_rc != 0:
            sys.exit(f"❌ Could not query pluginkit election during native ledger reconciliation (rc={p_rc}).")
        matched: list[str] = []
        all_rows: list[str] = []
        for raw_ln in p_out.decode("utf-8", "replace").splitlines():
            m_id = id_re.match(raw_ln)
            if not m_id:
                continue
            marker = m_id.group(1) or ""
            st_val = "enabled" if marker == "+" else ("disabled" if marker == "-" else "default")
            m_path = re.search(r'(?:^|\s)(/.*)$', raw_ln.rstrip())
            path_part = m_path.group(1).strip() if m_path else ""
            all_rows.append(st_val)
            if isinstance(exp_ext_path, str) and exp_ext_path:
                if not path_part:
                    sys.exit(f"❌ Native ledger {ledger_path}: unparseable pluginkit row missing absolute path for {ext_id!r}.")
                norm_exp = os.path.realpath(exp_ext_path)
                norm_cur = os.path.realpath(path_part)
                if os.path.normpath(path_part) != os.path.normpath(exp_ext_path) and norm_cur != norm_exp:
                    continue
            matched.append(st_val)
        return matched, all_rows

    matches, all_rows = query_copy_elections()
    if len(matches) == 0:
        # F-06: Retain total identifier match count before path filtering so a moved disabled
        # copy (`-`) is NEVER misclassified as absent and retired automatically!
        if len(all_rows) == 0:
            if pre_elec != "absent":
                sys.exit(f"❌ Native ledger {ledger_path}: expected extension copy {exp_ext_path!r} not found in pluginkit output.")
        elif len(all_rows) == 1:
            if all_rows[0] == "disabled" and pre_elec != "disabled":
                sys.exit(
                    f"❌ Native ledger {ledger_path}: extension is now explicitly disabled in System Settings; "
                    "open FluxMarkdown and choose Keep Disabled Setting before installing."
                )
            sys.exit(
                f"❌ Native ledger {ledger_path}: expected extension copy {exp_ext_path!r} not found at recorded path "
                "(a relocated copy is registered); open FluxMarkdown to reconcile before installing."
            )
        else:
            sys.exit(f"❌ Native ledger {ledger_path}: ambiguous pluginkit election entries for {ext_id!r}; refusing blind mutation.")
    elif len(matches) > 1 or len(set(matches)) > 1:
        sys.exit(f"❌ Native ledger {ledger_path}: ambiguous pluginkit election entries for {exp_ext_path!r}; refusing blind mutation.")
    else:
        cur_state = matches[0]
        if pre_elec == "disabled":
            if cur_state == "enabled":
                i_rc, _, i_err = run_bounded([pluginkit_bin, "-e", "ignore", "-i", ext_id])
                if i_rc != 0:
                    sys.exit(f"❌ Failed restoring disabled Quick Look election from native ledger: {i_err.decode('utf-8', 'replace').strip()}")
                rb_matches, _ = query_copy_elections()
                if rb_matches != ["disabled"]:
                    sys.exit(f"❌ Failed readback verification restoring disabled Quick Look election (observed {rb_matches!r}).")
            elif cur_state != "disabled":
                sys.exit(f"❌ Native ledger {ledger_path}: unexpected election state {cur_state!r} for prior disabled copy.")
        elif pre_elec in ("default", "absent"):
            if cur_state == "disabled":
                sys.exit(
                    f"❌ Native ledger {ledger_path}: extension is now explicitly disabled in System Settings; "
                    "open FluxMarkdown and choose Keep Disabled Setting before installing."
                )
            elif cur_state == "enabled":
                i_rc, _, i_err = run_bounded([pluginkit_bin, "-e", "default", "-i", ext_id])
                if i_rc != 0:
                    sys.exit(f"❌ Failed restoring default Quick Look election from native ledger: {i_err.decode('utf-8', 'replace').strip()}")
                rb_matches, _ = query_copy_elections()
                if rb_matches != ["default"]:
                    sys.exit(f"❌ Failed readback verification restoring default Quick Look election (observed {rb_matches!r}).")

unlink_if_same_tx()
print(f"   ✓ Reconciled abandoned native GUI Quick Look repair ledger ({ledger_path.name}) before sampling baseline.")
PY_RECON_GUI_LEDGER
if [ "$RECON_GUI_RC" -eq 125 ]; then
    UNRESOLVED_CHILD_OWNERSHIP=true
    KEEP_STAGE_ON_EXIT=true
    exit 125
elif [ "$RECON_GUI_RC" -ne 0 ]; then
    exit "$RECON_GUI_RC"
fi
# B23-07: Initialize/read durable per-user commit state (seq + epoch) AFTER reconciling prior journals!
IFS=$'\t' read -r QL_BASE_COMMIT_SEQ QL_BASE_COMMIT_EPOCH < <(ensure_ql_user_commit_state_initialized)
QL_COMMIT_TX_ID=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
verify_replaceable_target "$TARGET_APP"
STAGE_DIR=$(umask 077 && mktemp -d "$APP_DIR/.flux-dev-install.XXXXXX")
RUN_STAGE_DIR="$STAGE_DIR"
STAGE_DIR_ID=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR" 2>/dev/null || true)
COMMIT_TXN_FAILED=false
QL_PREFS_SNAPSHOT="$STAGE_DIR/ql-prefs-snapshot.json"
QL_PREFS_WRITE_MARKER="$STAGE_DIR/ql-prefs-written"
QL_ELECTION_SNAPSHOT="$STAGE_DIR/ql-election-snapshot.json"
QL_ELECTION_WRITE_MARKER="$STAGE_DIR/ql-election-written.json"
# Resolve Quick Look preference snapshot BEFORE touching target app or preferences.
# Live Quick Look election is captured immediately before Step 5a so an independent user
# enable during staging is never misclassified as an installer write (B11-03).
snapshot_ql_keys "$QL_PREFS_SNAPSHOT"

INSTALLED_APP_PATH="$STAGE_DIR/FluxMarkdown.app"
/usr/bin/ditto "$APP_PATH" "$INSTALLED_APP_PATH"
# B13-06: Verify staged host bundle ID AND both nested extension/XPC identifiers BEFORE moving any existing app!
validate_staged_nested_identifiers "$INSTALLED_APP_PATH"

if [ "$INSTALL_MODE" = "development" ]; then
    APP_ENTITLEMENTS="$PROJECT_ROOT/Sources/Markdown/Markdown.entitlements"
    QUICKLOOK_EXTENSION_PATH="$INSTALLED_APP_PATH/Contents/PlugIns/MarkdownPreview.appex"
    QUICKLOOK_ENTITLEMENTS="$PROJECT_ROOT/Sources/MarkdownPreview/MarkdownPreview.entitlements"

    BASE_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED_APP_PATH/Contents/Info.plist")
    DISPLAY_VERSION="${BASE_VERSION}-dev-$(date '+%Y%m%d-%H%M%S')"
    echo "📋 Development display version: $DISPLAY_VERSION"
    /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$INSTALLED_APP_PATH/Contents/Info.plist" 2>/dev/null || \
        /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$INSTALLED_APP_PATH/Contents/Info.plist"

    EXTENSION_INFO_PLIST="$INSTALLED_APP_PATH/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist"
    if [ -f "$EXTENSION_INFO_PLIST" ]; then
        /usr/libexec/PlistBuddy -c "Set :FMDisplayVersion $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST" 2>/dev/null || \
            /usr/libexec/PlistBuddy -c "Add :FMDisplayVersion string $DISPLAY_VERSION" "$EXTENSION_INFO_PLIST"
    fi

    echo "🔏 Re-signing staged development install..."
    TEMP_QUICKLOOK_ENTITLEMENTS=$(mktemp)
    # Expand $HOME safely via plistlib (never sed) so paths containing `&` or non-ASCII characters
    # cannot corrupt XML entitlement strings (B7-20).
    python3 - "$QUICKLOOK_ENTITLEMENTS" "$TEMP_QUICKLOOK_ENTITLEMENTS" "$HOME" <<'PY_ENT'
import plistlib, sys
from pathlib import Path

src, dst, home = sys.argv[1:4]
with Path(src).open("rb") as f:
    data = plistlib.load(f)

def expand(val):
    if isinstance(val, str):
        return val.replace("$HOME", home)
    if isinstance(val, list):
        return [expand(x) for x in val]
    if isinstance(val, dict):
        return {k: expand(v) for k, v in val.items()}
    return val

expanded = expand(data)
with Path(dst).open("wb") as f:
    plistlib.dump(expanded, f, fmt=plistlib.FMT_XML, sort_keys=True)
with Path(dst).open("rb") as f:
    reloaded = plistlib.load(f)
if reloaded != expanded:
    sys.exit("Rendered Quick Look entitlements failed readback validation")
PY_ENT
    SEARCH_LAUNCHER_PATH="$QUICKLOOK_EXTENSION_PATH/Contents/XPCServices/FluxMarkdownSearchLauncher.xpc"
    SEARCH_LAUNCHER_ENTITLEMENTS="$PROJECT_ROOT/Sources/SearchLauncher/SearchLauncher.entitlements"
    [ -d "$SEARCH_LAUNCHER_PATH" ] || { echo "❌ Missing SearchLauncher XPC inside staged bundle" >&2; exit 1; }
    [ -d "$QUICKLOOK_EXTENSION_PATH" ] || { echo "❌ Missing MarkdownPreview.appex inside staged bundle" >&2; exit 1; }
    /usr/bin/codesign --force --sign - --entitlements "$SEARCH_LAUNCHER_ENTITLEMENTS" "$SEARCH_LAUNCHER_PATH"
    /usr/bin/codesign --force --sign - --entitlements "$TEMP_QUICKLOOK_ENTITLEMENTS" "$QUICKLOOK_EXTENSION_PATH"
    /usr/bin/codesign --force --sign - --entitlements "$APP_ENTITLEMENTS" "$INSTALLED_APP_PATH"
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$INSTALLED_APP_PATH"
else
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$INSTALLED_APP_PATH"
fi

# 3. Remove quarantine attribute on staged bundle, capture role-aware Markdown editor baseline
# BEFORE placement (R43 F-03), record object identity, then swap atomically with backup
echo "🔓 Removing quarantine attribute and swapping into $APP_DIR..."
/usr/bin/xattr -cr "$INSTALLED_APP_PATH"
STAGED_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$INSTALLED_APP_PATH")

# F-07, R40 F-01, R40 F-02 & R43 F-03: Snapshot role-aware Markdown editor handlers using the
# verified staged helper BEFORE touching $TARGET_APP or writing $TXN_FILE so a failed editor
# capture in preserve mode aborts cleanly without placement or LaunchServices rollback!
DEV_EDITOR_BASELINE_FILE=""
DEV_EDITOR_BASELINE_MODE="unverified"
DEV_EDITOR_BASELINE_ID=""
DEV_EDITOR_BASELINE_SHA256=""
DEV_EDITOR_HELPER_BIN=""
DEV_EDITOR_HELPER_ID=""
DEV_EDITOR_RESTORE_PENDING=false
DEV_EDITOR_ROLLBACK_REQUIRED=false
DEV_EDITOR_PRESERVATION_STATE="unconfirmed"

if [ "$SET_DEFAULT_EDITOR" != true ]; then
    DEV_EDITOR_BASELINE_FILE="$STAGE_DIR/editor-state-before.json"
    DEV_EDITOR_HELPER_BIN="${FLUX_EDITOR_RECONCILE_BIN:-$INSTALLED_APP_PATH/Contents/MacOS/FluxMarkdown}"
    ED_ROLES_OUT="$STAGE_DIR/default-md-roles.out"
    ED_ROLES_ERR="$STAGE_DIR/default-md-roles.err"
    ED_CAP_OUT="$STAGE_DIR/default-md-state.out"
    ED_CAP_ERR="$STAGE_DIR/default-md-state.err"
    ED_ROLES_RC=1
    ED_CAP_RC=1
    ED_CAP_INCOMPLETE=false
    if [ -n "$DEV_EDITOR_HELPER_BIN" ] && [ -x "$DEV_EDITOR_HELPER_BIN" ]; then
        ED_ROLES_RC=0
        run_bounded_cmd_split_streams "$ED_ROLES_OUT" "$ED_ROLES_ERR" "$DEV_EDITOR_HELPER_BIN" --default-md-roles || ED_ROLES_RC=$?
        rm -f "$ED_ROLES_ERR" || true
        if [ "$ED_ROLES_RC" -eq 125 ]; then
            UNRESOLVED_CHILD_OWNERSHIP=true
            exit 125
        fi
        if [ "$ED_ROLES_RC" -eq 0 ]; then
            ED_ROLES_VERDICT=""
            ED_ROLES_VERDICT=$(python3 - "$ED_ROLES_OUT" "$DEV_EDITOR_BASELINE_FILE" <<'PY_SAVE_ED_ROLES'
import json, os, sys
from pathlib import Path

def _no_dup_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

VALID_ROLES = {"all", "viewer", "editor"}

raw = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").strip()
try:
    obj = json.loads(raw, object_pairs_hook=_no_dup_pairs)
except Exception:
    print("invalid")
    raise SystemExit(0)
if (
    not isinstance(obj, dict)
    or obj.get("format") != "role-handlers"
    or set(obj.keys()) != {"format", "schemaVersion", "roles"}
    or type(obj.get("schemaVersion")) is not int
    or obj.get("schemaVersion") != 1
    or not isinstance(obj.get("roles"), dict)
):
    print("invalid")
    raise SystemExit(0)
for uti, role_dict in obj["roles"].items():
    if not isinstance(uti, str) or not uti.strip() or not isinstance(role_dict, dict):
        print("invalid")
        raise SystemExit(0)
    for rname, bid in role_dict.items():
        if rname not in VALID_ROLES or not isinstance(bid, str) or not bid.strip():
            print("invalid")
            raise SystemExit(0)
out_p = Path(sys.argv[2])
tmp_p = out_p.with_name(out_p.name + f".tmp.{os.getpid()}")
with open(tmp_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps(obj, sort_keys=True) + "\n")
    fh.flush()
    os.fsync(fh.fileno())
os.replace(tmp_p, out_p)
_dfd = os.open(str(out_p.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
print("ok")
PY_SAVE_ED_ROLES
            )
            if [ "$ED_ROLES_VERDICT" = "ok" ]; then
                DEV_EDITOR_BASELINE_MODE="native-roles"
            fi
        fi
        rm -f "$ED_ROLES_OUT" || true

        if [ "$DEV_EDITOR_BASELINE_MODE" != "native-roles" ]; then
            ED_CAP_RC=0
            run_bounded_cmd_split_streams "$ED_CAP_OUT" "$ED_CAP_ERR" "$DEV_EDITOR_HELPER_BIN" --default-md-state || ED_CAP_RC=$?
            rm -f "$ED_CAP_ERR" || true
            if [ "$ED_CAP_RC" -eq 125 ]; then
                UNRESOLVED_CHILD_OWNERSHIP=true
                exit 125
            fi
            if [ "$ED_CAP_RC" -eq 0 ]; then
                ED_STATE_VERDICT=""
                ED_STATE_VERDICT=$(python3 - "$ED_CAP_OUT" "$DEV_EDITOR_BASELINE_FILE" <<'PY_SAVE_ED_STATE'
import json, os, sys
from pathlib import Path

def _no_dup_pairs(pairs):
    out = {}
    for k, v in pairs:
        if k in out:
            raise ValueError(f"duplicate JSON key {k!r}")
        out[k] = v
    return out

VALID_ROLES = {"all", "viewer", "editor"}

def _valid_role_map(mapping) -> bool:
    if not isinstance(mapping, dict):
        return False
    for uti, role_dict in mapping.items():
        if not isinstance(uti, str) or not uti.strip() or not isinstance(role_dict, dict):
            return False
        for rname, bid in role_dict.items():
            if rname not in VALID_ROLES or not isinstance(bid, str) or not bid.strip():
                return False
    return True

raw = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").strip()
try:
    obj = json.loads(raw, object_pairs_hook=_no_dup_pairs)
except Exception:
    print("invalid")
    raise SystemExit(0)
if not isinstance(obj, dict):
    print("invalid")
    raise SystemExit(0)

is_role_aware = False
if obj.get("format") == "role-handlers":
    if set(obj.keys()) == {"format", "schemaVersion", "roles"} and type(obj.get("schemaVersion")) is int and obj.get("schemaVersion") == 1 and _valid_role_map(obj.get("roles")):
        is_role_aware = True
    else:
        print("invalid")
        raise SystemExit(0)
elif "preEditorRoles" in obj:
    if _valid_role_map(obj.get("preEditorRoles")):
        is_role_aware = True
    else:
        print("invalid")
        raise SystemExit(0)
elif len(obj) == 0:
    # R42 F-08: An empty `{}` map from --default-md-state verifies the complete absence of prior
    # default Markdown handlers (zero split viewer/editor entries to lose); normalize to role-handlers.
    obj = {"format": "role-handlers", "schemaVersion": 1, "roles": {}}
    is_role_aware = True
else:
    # Non-empty flat single-ID-per-UTI capture lacks viewer/editor role separation -> incomplete (fail closed!).
    print("incomplete")
    raise SystemExit(0)

out_p = Path(sys.argv[2])
tmp_p = out_p.with_name(out_p.name + f".tmp.{os.getpid()}")
with open(tmp_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps(obj, sort_keys=True) + "\n")
    fh.flush()
    os.fsync(fh.fileno())
os.replace(tmp_p, out_p)
_dfd = os.open(str(out_p.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
try:
    os.fsync(_dfd)
finally:
    os.close(_dfd)
print("ok")
PY_SAVE_ED_STATE
                )
                if [ "$ED_STATE_VERDICT" = "ok" ]; then
                    DEV_EDITOR_BASELINE_MODE="native-roles"
                elif [ "$ED_STATE_VERDICT" = "incomplete" ]; then
                    ED_CAP_INCOMPLETE=true
                fi
            fi
            rm -f "$ED_CAP_OUT" || true
        fi

        if [ "$DEV_EDITOR_BASELINE_MODE" = "native-roles" ]; then
            DEV_EDITOR_BASELINE_ID=$(/usr/bin/stat -f '%d:%i' "$DEV_EDITOR_BASELINE_FILE" 2>/dev/null || true)
            DEV_EDITOR_BASELINE_SHA256=$(/usr/bin/shasum -a 256 "$DEV_EDITOR_BASELINE_FILE" | /usr/bin/awk '{print $1}')
            DEV_EDITOR_HELPER_ID=$(/usr/bin/stat -f '%d:%i' "$DEV_EDITOR_HELPER_BIN" 2>/dev/null || true)
            ED_CAP_CLASS=$(classify_dev_editor_baseline_file "$DEV_EDITOR_BASELINE_FILE")
            if [ "$ED_CAP_CLASS" = "needs-restore" ]; then
                DEV_EDITOR_RESTORE_PENDING=true
                DEV_EDITOR_ROLLBACK_REQUIRED=true
            elif [ "$ED_CAP_CLASS" = "no-prior" ]; then
                DEV_EDITOR_RESTORE_PENDING=false
                DEV_EDITOR_ROLLBACK_REQUIRED=false
            else
                DEV_EDITOR_BASELINE_MODE="unverified"
                DEV_EDITOR_RESTORE_PENDING=false
                DEV_EDITOR_ROLLBACK_REQUIRED=false
                rm -f "$DEV_EDITOR_BASELINE_FILE" || true
            fi
        fi
    fi
    # R42 F-08 & R43 F-03: In preserve mode (--set-default-editor omitted), NEVER place, register,
    # or commit without a verified role-aware baseline (or verified absence of prior handlers)!
    if [ "$DEV_EDITOR_BASELINE_MODE" != "native-roles" ]; then
        if [ "$ED_CAP_INCOMPLETE" = true ]; then
            echo "❌ Refusing installation in preserve-default-editor mode: captured only a flat non-role-aware Markdown handler map from $DEV_EDITOR_HELPER_BIN (could not verify split viewer/editor roles before placement/registration)." >&2
        else
            echo "❌ Refusing installation in preserve-default-editor mode: failed to capture a verified role-aware default Markdown editor baseline from $DEV_EDITOR_HELPER_BIN (roles_rc=$ED_ROLES_RC, state_rc=$ED_CAP_RC)." >&2
        fi
        exit 1
    fi
fi

# B14-10, B17-04 & R43 F-03: Persist a common placement+registration journal BEFORE either placement
# method (carrying the pre-captured editor baseline metadata with ql_registration_intent=false) and
# retire it ONLY after confirmed registration and final identity verification!
FWD_BAK_PATH=""
FWD_BAK_ID=""
if [ "$INITIAL_TARGET_STATE" = "present" ]; then
    FWD_BAK_PATH="$STAGE_DIR/previous.app"
    FWD_BAK_ID="$INITIAL_TARGET_ID"
fi
write_install_txn_verified "$INITIAL_TARGET_STATE" "$FWD_BAK_PATH" "$FWD_BAK_ID" "$INSTALLED_APP_PATH" "$STAGED_OBJECT_ID" \
    "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER" "$QL_ELECTION_WRITE_MARKER" "$(id -u)" "$STAGE_DIR" "$STAGE_DIR_ID" "false" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" "$QL_COMMIT_TX_ID" \
    "false" "$DEV_EDITOR_BASELINE_MODE" "$DEV_EDITOR_BASELINE_FILE" "$DEV_EDITOR_BASELINE_ID" "$DEV_EDITOR_BASELINE_SHA256" "$DEV_EDITOR_HELPER_BIN" "$DEV_EDITOR_HELPER_ID"
TXN_OWNED_BY_THIS_RUN=true
if [ "${FLUX_TEST_KILL_AFTER_INSTALL_TXN:-0}" = "1" ]; then
    kill -KILL $$
fi

SWAP_COMPLETED=false
if [ "$INITIAL_TARGET_STATE" = "present" ]; then
    PRE_MOVE_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
    if [ "$PRE_MOVE_ID" != "$INITIAL_TARGET_ID" ]; then
        echo "❌ Target $TARGET_APP changed during staging (${PRE_MOVE_ID:-absent} != $INITIAL_TARGET_ID); aborting without touching it." >&2
        exit 1
    fi
    if [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
        SWAP_RC=0
        python3 - "$INSTALLED_APP_PATH" "$TARGET_APP" "$STAGE_DIR/previous.app" "$INITIAL_TARGET_ID" <<'PY_SWAP' || SWAP_RC=$?
import ctypes, os, sys
staged, target, prev_path, expected_id = sys.argv[1:5]
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
RENAME_SWAP = 0x00000002
if libc.renameatx_np(-2, os.fsencode(staged), -2, os.fsencode(target), RENAME_SWAP) != 0:
    raise SystemExit(1)
if os.environ.get("FLUX_TEST_SWAP_EXIT_AFTER_SWAP") == "1":
    raise SystemExit(99)
if os.environ.get("FLUX_TEST_TERM_SHELL_AFTER_SWAP") == "1":
    import signal as _sig
    os.kill(os.getppid(), _sig.SIGTERM)
    os.kill(os.getpid(), _sig.SIGTERM)
try:
    st = os.lstat(staged)
    got_id = f"{st.st_dev}:{st.st_ino}"
except OSError:
    got_id = ""
if got_id != expected_id:
    if libc.renameatx_np(-2, os.fsencode(staged), -2, os.fsencode(target), RENAME_SWAP) != 0:
        raise SystemExit(4)
    raise SystemExit(2)
try:
    os.rename(staged, prev_path)
except OSError:
    if libc.renameatx_np(-2, os.fsencode(staged), -2, os.fsencode(target), RENAME_SWAP) != 0:
        raise SystemExit(4)
    raise SystemExit(3)
try:
    for _sync_dir in dict.fromkeys((os.path.dirname(prev_path), os.path.dirname(target))):
        _pfd = os.open(_sync_dir, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(_pfd)
        finally:
            os.close(_pfd)
except OSError:
    if libc.renameatx_np(-2, os.fsencode(prev_path), -2, os.fsencode(target), RENAME_SWAP) != 0:
        raise SystemExit(4)
    raise SystemExit(3)
PY_SWAP
        if [ "$SWAP_RC" -eq 0 ]; then
            PLACED=true
            if ! validate_flux_bundle_at_path "$STAGE_DIR/previous.app"; then
                UNSWAP_RC=0
                python3 - "$STAGE_DIR/previous.app" "$TARGET_APP" "$STAGED_OBJECT_ID" <<'PY_UNSWAP' >/dev/null 2>&1 || UNSWAP_RC=$?
import ctypes, os, sys
prev_p, target_p, expected_staged = sys.argv[1:4]
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
if libc.renameatx_np(-2, os.fsencode(prev_p), -2, os.fsencode(target_p), 0x00000002) != 0:
    raise SystemExit(1)
st_p = os.lstat(prev_p)
if f"{st_p.st_dev}:{st_p.st_ino}" != expected_staged:
    raise SystemExit(2)
PY_UNSWAP
                if [ "$UNSWAP_RC" -eq 0 ]; then
                    PLACED=false
                    # B30-10: Route reversed staged-bundle cleanup through quarantine-and-verify!
                    if remove_verified_bundle_quarantined "$STAGE_DIR/previous.app" "$STAGED_OBJECT_ID" "$STAGE_DIR" "$STAGE_DIR_ID"; then
                        echo "❌ Target $TARGET_APP failed bundle validation during atomic swap; restored untouched and aborting." >&2
                    else
                        KEEP_STAGE_ON_EXIT=true
                        echo "❌ Target $TARGET_APP failed bundle validation during atomic swap; restored target, but preserved unexpected or unremovable occupant in $STAGE_DIR." >&2
                    fi
                else
                    KEEP_STAGE_ON_EXIT=true
                    echo "❌ Target $TARGET_APP failed bundle validation during atomic swap and compensating restore could not be confirmed; preserving $STAGE_DIR untouched." >&2
                fi
                exit 1
            fi
            SWAP_COMPLETED=true
        else
            # B15-01: Classify BOTH paths (and previous.app) by dev:ino on EVERY abnormal swap exit!
            # Enter two-move fallback ONLY when positively confirmed NO swap took place (SWAP_RC==1 and
            # target still == INITIAL_TARGET_ID and staged still == STAGED_OBJECT_ID and previous absent).
            CUR_TARGET_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
            CUR_STAGED_ID=$(/usr/bin/stat -f '%d:%i' "$INSTALLED_APP_PATH" 2>/dev/null || true)
            CUR_PREV_ID=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
            if [ "$SWAP_RC" -eq 1 ] && [ "$CUR_TARGET_ID" = "$INITIAL_TARGET_ID" ] && [ "$CUR_STAGED_ID" = "$STAGED_OBJECT_ID" ] && [ -z "$CUR_PREV_ID" ]; then
                : # Confirmed swap never happened (e.g. volume lacks RENAME_SWAP); safe to fall back below.
            elif [ "$SWAP_RC" -eq 2 ] && [ "$CUR_STAGED_ID" = "$STAGED_OBJECT_ID" ] && [ -z "$CUR_PREV_ID" ]; then
                echo "❌ Target $TARGET_APP changed during atomic swap; restored untouched and aborting." >&2
                exit 1
            elif [ "$CUR_TARGET_ID" = "$STAGED_OBJECT_ID" ] && [ "$CUR_STAGED_ID" = "$INITIAL_TARGET_ID" ] && [ -z "$CUR_PREV_ID" ]; then
                # Swap succeeded right before helper exited/interrupted prior to rename -> reverse verified swap!
                REV_RC=0
                python3 - "$INSTALLED_APP_PATH" "$TARGET_APP" "$INITIAL_TARGET_ID" "$STAGED_OBJECT_ID" <<'PY_REV_SWAP' || REV_RC=$?
import ctypes, os, sys
staged, target, exp_old, exp_new = sys.argv[1:5]
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
if libc.renameatx_np(-2, os.fsencode(staged), -2, os.fsencode(target), 0x00000002) != 0:
    raise SystemExit(1)
st_t = os.lstat(target)
st_s = os.lstat(staged)
if f"{st_t.st_dev}:{st_t.st_ino}" != exp_old or f"{st_s.st_dev}:{st_s.st_ino}" != exp_new:
    raise SystemExit(2)
PY_REV_SWAP
                if [ "$REV_RC" -eq 0 ]; then
                    echo "❌ Atomic swap helper exited abnormally (rc=$SWAP_RC) after swapping; reversed swap and restored previous $TARGET_APP." >&2
                    exit 1
                else
                    KEEP_STAGE_ON_EXIT=true
                    echo "❌ Atomic swap helper exited abnormally (rc=$SWAP_RC) after swapping and reversal failed; preserving all bundles in $STAGE_DIR." >&2
                    exit 1
                fi
            elif [ "$CUR_TARGET_ID" = "$STAGED_OBJECT_ID" ] && [ "$CUR_PREV_ID" = "$INITIAL_TARGET_ID" ]; then
                REV_RC=0
                python3 - "$STAGE_DIR/previous.app" "$TARGET_APP" "$INITIAL_TARGET_ID" "$STAGED_OBJECT_ID" <<'PY_REV_PREV' || REV_RC=$?
import ctypes, os, sys
prev_p, target, exp_old, exp_new = sys.argv[1:5]
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
if libc.renameatx_np(-2, os.fsencode(prev_p), -2, os.fsencode(target), 0x00000002) != 0:
    raise SystemExit(1)
st_t = os.lstat(target)
st_p = os.lstat(prev_p)
if f"{st_t.st_dev}:{st_t.st_ino}" != exp_old or f"{st_p.st_dev}:{st_p.st_ino}" != exp_new:
    raise SystemExit(2)
PY_REV_PREV
                if [ "$REV_RC" -eq 0 ]; then
                    # B30-10: Route reversed staged-bundle cleanup through quarantine-and-verify!
                    if remove_verified_bundle_quarantined "$STAGE_DIR/previous.app" "$STAGED_OBJECT_ID" "$STAGE_DIR" "$STAGE_DIR_ID"; then
                        echo "❌ Atomic swap helper exited abnormally (rc=$SWAP_RC); reversed verified swap and restored previous $TARGET_APP." >&2
                    else
                        KEEP_STAGE_ON_EXIT=true
                        echo "❌ Atomic swap helper exited abnormally (rc=$SWAP_RC); restored previous $TARGET_APP, but preserved unexpected or unremovable occupant in $STAGE_DIR." >&2
                    fi
                    exit 1
                else
                    KEEP_STAGE_ON_EXIT=true
                    echo "❌ Atomic swap helper exited abnormally (rc=$SWAP_RC) and reversal failed; preserving all bundles in $STAGE_DIR." >&2
                    exit 1
                fi
            else
                KEEP_STAGE_ON_EXIT=true
                echo "❌ Atomic swap helper exited abnormally (rc=$SWAP_RC) with ambiguous state (target=${CUR_TARGET_ID:-absent}, staged=${CUR_STAGED_ID:-absent}, prev=${CUR_PREV_ID:-absent}); preserving all objects in $STAGE_DIR without falling back." >&2
                exit 1
            fi
        fi
    fi
    if [ "$SWAP_COMPLETED" != true ]; then
        if [ "${FLUX_TEST_OCCUPY_PREVIOUS_SLOT:-0}" = "1" ]; then
            mkdir -p "$STAGE_DIR/previous.app"
        fi
        # B31-09: Use atomic exclusive rename (RENAME_EXCL) for the backup move too so an occupied
        # $STAGE_DIR/previous.app directory can NEVER nest $TARGET_APP into previous.app/FluxMarkdown.app!
        BACKUP_MOVE_RC=0
        python3 - "$TARGET_APP" "$STAGE_DIR/previous.app" <<'PY_BACKUP_EXCL' || BACKUP_MOVE_RC=$?
import ctypes, os, sys
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(-2, os.fsencode(sys.argv[1]), -2, os.fsencode(sys.argv[2]), 0x00000004)
if rc != 0:
    raise SystemExit(1)
PY_BACKUP_EXCL
        if [ "$BACKUP_MOVE_RC" -ne 0 ]; then
            KEEP_STAGE_ON_EXIT=true
            CUR_UNTOUCHED_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
            if [ "$CUR_UNTOUCHED_ID" = "$INITIAL_TARGET_ID" ] && [ ! -L "$TARGET_APP" ]; then
                TXN_OWNED_BY_THIS_RUN=false
                rm -f "$TXN_FILE" || true
            fi
            echo "❌ Atomic exclusive backup move of $TARGET_APP to $STAGE_DIR/previous.app failed (rc=$BACKUP_MOVE_RC; slot may be occupied); left live target in place and preserved $STAGE_DIR." >&2
            exit 1
        fi
        MOVED_PREV_ID=$(/usr/bin/stat -f '%d:%i' "$STAGE_DIR/previous.app" 2>/dev/null || true)
        if [ -z "$MOVED_PREV_ID" ] || [ "$MOVED_PREV_ID" != "$INITIAL_TARGET_ID" ] || [ -e "$STAGE_DIR/previous.app/FluxMarkdown.app" ] || [ -L "$STAGE_DIR/previous.app/FluxMarkdown.app" ] || ! validate_flux_bundle_at_path "$STAGE_DIR/previous.app"; then
            RESTORE_RACE_OK=false
            if [ -n "$MOVED_PREV_ID" ] && [ ! -e "$STAGE_DIR/previous.app/FluxMarkdown.app" ] && [ ! -L "$STAGE_DIR/previous.app/FluxMarkdown.app" ]; then
                if python3 - "$STAGE_DIR/previous.app" "$TARGET_APP" <<'PY_RESTORE_RACE'
import ctypes, os, sys
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(-2, os.fsencode(sys.argv[1]), -2, os.fsencode(sys.argv[2]), 0x00000004)
if rc != 0:
    raise SystemExit(1)
PY_RESTORE_RACE
                then
                    RESTORED_RACE_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
                    if [ "$RESTORED_RACE_ID" = "$MOVED_PREV_ID" ] && [ ! -e "$STAGE_DIR/previous.app" ] && [ ! -L "$STAGE_DIR/previous.app" ] && [ ! -e "$TARGET_APP/FluxMarkdown.app" ] && [ ! -L "$TARGET_APP/FluxMarkdown.app" ]; then
                        RESTORE_RACE_OK=true
                    fi
                fi
            fi
            if [ "$RESTORE_RACE_OK" = true ]; then
                TXN_OWNED_BY_THIS_RUN=false
                rm -f "$TXN_FILE" || true
                echo "❌ Target $TARGET_APP changed or failed bundle validation after backup move (${MOVED_PREV_ID:-absent} != $INITIAL_TARGET_ID); restored verified object untouched and aborting." >&2
            else
                KEEP_STAGE_ON_EXIT=true
                echo "❌ Target $TARGET_APP changed or failed bundle validation after backup move (${MOVED_PREV_ID:-absent} != $INITIAL_TARGET_ID) and verified restore could not be confirmed; preserving $STAGE_DIR and $TXN_FILE untouched." >&2
            fi
            exit 1
        fi
        case "${FLUX_TEST_SIGNAL_AFTER_BACKUP_MOVE:-}" in
            HUP|INT|TERM)
                if [ -n "${FLUX_TEST_SIGNAL_AFTER_BACKUP_FIRED_FILE:-}" ]; then
                    : > "$FLUX_TEST_SIGNAL_AFTER_BACKUP_FIRED_FILE"
                fi
                kill "-${FLUX_TEST_SIGNAL_AFTER_BACKUP_MOVE}" $$
                ;;
        esac
        if [ -n "${FLUX_TEST_CONCURRENT_TARGET_SRC:-}" ] && [ -d "${FLUX_TEST_CONCURRENT_TARGET_SRC}" ]; then
            /usr/bin/ditto "$FLUX_TEST_CONCURRENT_TARGET_SRC" "$TARGET_APP"
        fi
    fi
fi
if [ "$SWAP_COMPLETED" != true ]; then
# Atomic exclusive placement via macOS renameatx_np(RENAME_EXCL) so a concurrent non-locked
# writer recreating FluxMarkdown.app fails cleanly instead of nesting FluxMarkdown.app/FluxMarkdown.app (P2-01).
if ! python3 - "$INSTALLED_APP_PATH" "$TARGET_APP" <<'PY'
import ctypes, os, sys
AT_FDCWD = -2
RENAME_EXCL = 0x00000004
libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renameatx_np.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
libc.renameatx_np.restype = ctypes.c_int
rc = libc.renameatx_np(AT_FDCWD, os.fsencode(sys.argv[1]), AT_FDCWD, os.fsencode(sys.argv[2]), RENAME_EXCL)
if rc != 0:
    err = ctypes.get_errno()
    sys.stderr.write(f"❌ Atomic exclusive placement of {sys.argv[2]} failed ({os.strerror(err)}, errno={err}); aborting.\n")
    raise SystemExit(1)
_tfd = os.open(os.path.dirname(sys.argv[2]), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
try:
    os.fsync(_tfd)
finally:
    os.close(_tfd)
PY
then
    exit 1
fi
fi
PLACED=true
PLACED_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
if [ "$PLACED_OBJECT_ID" != "$STAGED_OBJECT_ID" ]; then
    echo "❌ Placed $TARGET_APP identity ($PLACED_OBJECT_ID) does not match staged bundle ($STAGED_OBJECT_ID); aborting." >&2
    exit 1
fi
if [ "$SET_DEFAULT_EDITOR" != true ]; then
    DEV_EDITOR_HELPER_BIN="${FLUX_EDITOR_RECONCILE_BIN:-$TARGET_APP/Contents/MacOS/FluxMarkdown}"
fi

# 4. Register with LaunchServices (bounded, B11-05)
# B22-08, R40 F-01 & R43 F-03: Persist ql_registration_intent=true AND role-aware editor recovery state
# BEFORE running lsregister so a crash immediately after lsregister NEVER discards the saved handler!
LSREGISTER_INTENT_STARTED=true
if ! write_install_txn_verified "$INITIAL_TARGET_STATE" "$FWD_BAK_PATH" "$FWD_BAK_ID" "$INSTALLED_APP_PATH" "$STAGED_OBJECT_ID" \
    "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER" "$QL_ELECTION_WRITE_MARKER" "$(id -u)" "$STAGE_DIR" "$STAGE_DIR_ID" "true" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" "$QL_COMMIT_TX_ID" \
    "$DEV_EDITOR_RESTORE_PENDING" "$DEV_EDITOR_BASELINE_MODE" "$DEV_EDITOR_BASELINE_FILE" "$DEV_EDITOR_BASELINE_ID" "$DEV_EDITOR_BASELINE_SHA256" "$DEV_EDITOR_HELPER_BIN" "$DEV_EDITOR_HELPER_ID"; then
    echo "❌ Failed to persist pre-registration transaction intent $TXN_FILE; aborting." >&2
    exit 1
fi
echo "🔧 Registering with system..."
LSREG_OUT="$STAGE_DIR/lsregister.out"
run_bounded_cmd "$LSREG_OUT" "$LSREGISTER_BIN" -f "$TARGET_APP"
rm -f "$LSREG_OUT" || true
if [ "${FLUX_TEST_KILL_AFTER_LSREGISTER:-0}" = "1" ]; then
    kill -KILL $$
fi

# 5. Reset QuickLook cache (before launching app)
echo "🔄 Resetting QuickLook cache..."
QLM_OUT="$STAGE_DIR/qlmanage.out"
run_bounded_cmd "$QLM_OUT" qlmanage -r
rm -f "$QLM_OUT" || true

# 5a. Enable QuickLook extension (capture live election right before writing + require readback, B11-03, B11-04)
echo "🔌 Enabling QuickLook extension..."
snapshot_ql_election "$QL_ELECTION_SNAPSHOT"
record_ql_election_write "$QL_ELECTION_SNAPSHOT" "$QL_ELECTION_WRITE_MARKER"
PK_USE_OUT="$STAGE_DIR/pluginkit-use.out"
run_bounded_cmd "$PK_USE_OUT" "$PLUGINKIT_BIN" -e use -i com.xykong.Markdown.QuickLook
rm -f "$PK_USE_OUT" || true
verify_ql_election_enabled

# 5b. Ensure FluxMarkdown is FIRST in the QuickLook extension display order (even if already present later in the list).
echo "📋 Setting QuickLook extension priority..."
PRIORITY_OK=false
PRIORITY_RC=0
python3 - "$DEFAULTS_BIN" "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER" "$CMD_TIMEOUT" "$LOCK_UNRESOLVED_FILE" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" <<'PY' || PRIORITY_RC=$?
from __future__ import annotations
import json, os, plistlib, sys, tempfile
from pathlib import Path
exec(os.environ["FLUX_INSTALL_PY_RUNNER"], globals())

defaults_bin, snap_path, write_marker, timeout_raw, unresolved_path, base_seq_raw, base_epoch = sys.argv[1:8]
base_seq = int(base_seq_raw) if base_seq_raw.isdigit() else 0
# B13-13: Use the exact unified finite timeout parsed before staging (0 < t <= 120, honoring fractional limits).
cmd_timeout = float(timeout_raw)
domain = "com.apple.preferences.extensions.QuickLook"
target = "com.xykong.Markdown.QuickLook"
snap = json.loads(Path(snap_path).read_text(encoding="utf-8"))

def run_bounded_bytes(argv: list[str]) -> tuple[int, bytes, bytes]:
    rc, out, err = run_supervised_bytes(argv, cmd_timeout, unresolved_path)
    if rc == 125:
        sys.stderr.write(f"❌ Quick Look priority command left unresolved child ownership: {argv!r}\n")
        raise SystemExit(125)
    return rc, out, err

def write_journal_atomic(path_str: str, payload: dict) -> None:
    target_path = Path(path_str)
    # R62 I-F16: Use deterministic owner-verified temp slot recognized by stage cleaners.
    tmp_path = target_path.with_name(target_path.name + ".tmp")
    tmp = str(tmp_path)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(payload, sort_keys=True))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, target_path)
        dfd = os.open(str(target_path.parent), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

def export_current_prefs(label: str) -> dict:
    rc, out, err = run_bounded_bytes([defaults_bin, "export", domain, "-"])
    if rc == 0:
        if not out:
            sys.exit(f"{label} Quick Look export succeeded with empty output")
        parsed = plistlib.loads(out)
        if not isinstance(parsed, dict):
            sys.exit(f"{label} Quick Look export root is not a dictionary")
        return parsed
    err_text = (err.decode("utf-8", "replace") + "\n" + out.decode("utf-8", "replace")).lower()
    if "does not exist" in err_text:
        d_rc, d_out, _ = run_bounded_bytes([defaults_bin, "domains"])
        if d_rc == 0:
            listed = {item.strip() for item in d_out.decode("utf-8", "replace").split(",") if item.strip()}
            if domain not in listed:
                return {}
            sys.exit(f"Failed to read current Quick Look preferences ({label}; domain still listed)")
        sys.exit(f"Failed to verify Quick Look domain absence ({label})")
    sys.exit(f"Failed to read current Quick Look preferences before updating ({label}, rc={rc})")

# Read and type-check displayOrder immediately before writing displayOrder (P2-01, B8-09, B11-05).
data_for_order = export_current_prefs("pre-displayOrder")
current = data_for_order.get("displayOrder")
if current is not None and (not isinstance(current, list) or not all(isinstance(x, str) for x in current)):
    sys.exit("Current Quick Look displayOrder is not a strict string list")
order = [item for item in (current or []) if item != target]
new_order = [target] + order
journal = {
    "hasPreDisplayOrder": "displayOrder" in data_for_order,
    "preDisplayOrder": current if "displayOrder" in data_for_order else None,
    "hasPreUserHasOrdered": False,
    "preUserHasOrdered": None,
    "wroteDisplayOrder": True,
    "writtenDisplayOrder": new_order,
    "wroteUserHasOrdered": False,
    "writtenUserHasOrdered": None,
    "qlBaseCommitSeq": base_seq,
}
if base_epoch:
    journal["qlBaseCommitEpoch"] = base_epoch
write_journal_atomic(write_marker, journal)
w_rc, _, w_err = run_bounded_bytes([defaults_bin, "write", domain, "displayOrder", "-array", *new_order])
if w_rc != 0:
    sys.exit(f"displayOrder write failed (rc={w_rc}): {w_err.decode('utf-8', 'replace').strip()}")

# Re-read and type-check userHasOrdered freshly immediately before writing userHasOrdered (B8-09, B11-05).
data_for_flag = export_current_prefs("pre-userHasOrdered")
current_flag = data_for_flag.get("userHasOrdered")
if current_flag is not None and type(current_flag) is not bool:
    sys.exit("Current Quick Look userHasOrdered is not a boolean")
journal["hasPreUserHasOrdered"] = "userHasOrdered" in data_for_flag
journal["preUserHasOrdered"] = current_flag if "userHasOrdered" in data_for_flag else None
journal["wroteUserHasOrdered"] = True
journal["writtenUserHasOrdered"] = True
write_journal_atomic(write_marker, journal)
f_rc, _, f_err = run_bounded_bytes([defaults_bin, "write", domain, "userHasOrdered", "-bool", "true"])
if f_rc != 0:
    sys.exit(f"userHasOrdered write failed (rc={f_rc}): {f_err.decode('utf-8', 'replace').strip()}")
v_rc, v_out, v_err = run_bounded_bytes([defaults_bin, "export", domain, "-"])
if v_rc != 0 or not v_out:
    sys.exit(f"Quick Look readback export failed (rc={v_rc}): {v_err.decode('utf-8', 'replace').strip()}")
updated_data = plistlib.loads(v_out)
if not isinstance(updated_data, dict):
    sys.exit("Quick Look readback root is not a dictionary")
updated_order = updated_data.get("displayOrder")
updated_flag = updated_data.get("userHasOrdered")
if not isinstance(updated_order, list) or updated_order != new_order:
    sys.exit("displayOrder verification failed")
if type(updated_flag) is not bool or updated_flag is not True:
    sys.exit("userHasOrdered verification failed")
PY
if [ "$PRIORITY_RC" -eq 0 ]; then
    PRIORITY_OK=true
elif [ "$PRIORITY_RC" -eq 125 ]; then
    UNRESOLVED_CHILD_OWNERSHIP=true
    KEEP_STAGE_ON_EXIT=true
    echo "❌ Quick Look preference command left an unresolved child process; stopping further writes and preserving snapshot at $QL_PREFS_SNAPSHOT" >&2
    exit 125
else
    if [ -f "$QL_PREFS_WRITE_MARKER" ]; then
        echo "   ⚠️  Failed to verify QuickLook displayOrder priority; restoring prior Quick Look preference keys..." >&2
        INLINE_RB_RC=0
        restore_ql_keys "$QL_PREFS_SNAPSHOT" "$QL_PREFS_WRITE_MARKER" || INLINE_RB_RC=$?
        if [ "$INLINE_RB_RC" -eq 0 ]; then
            rm -f "$QL_PREFS_WRITE_MARKER"
        elif [ "$INLINE_RB_RC" -eq 125 ]; then
            UNRESOLVED_CHILD_OWNERSHIP=true
            KEEP_STAGE_ON_EXIT=true
            echo "❌ Quick Look preference rollback left an unresolved child process; stopping further writes and preserving snapshot at $QL_PREFS_SNAPSHOT" >&2
            exit 125
        else
            KEEP_STAGE_ON_EXIT=true
            echo "❌ Quick Look preference rollback failed; snapshot preserved at $QL_PREFS_SNAPSHOT" >&2
            exit 1
        fi
    else
        echo "   ⚠️  Could not read current QuickLook displayOrder before updating; leaving existing Quick Look preferences untouched." >&2
    fi
fi
QLM_CACHE_OUT="$STAGE_DIR/qlmanage-cache.out"
run_bounded_cmd "$QLM_CACHE_OUT" qlmanage -r cache
rm -f "$QLM_CACHE_OUT" || true

# 6. Launch a dedicated bounded registration instance and require per-run completion
# acknowledgment from RegisterOnlyAppDelegate.applicationDidFinishLaunching before committing (B13-14, B14-14).
echo "🚀 Launching application to complete registration..."
OPEN_REG_OUT="$STAGE_DIR/open-register.out"
REG_ACK_FILE="$STAGE_DIR/register-only.ack"
REG_ACK_TOKEN=$(/usr/bin/uuidgen | /usr/bin/tr '[:upper:]' '[:lower:]')
rm -f "$REG_ACK_FILE" || true
# B14-14: Use `open -W -n -g -o <ack_file> --env FLUX_REGISTER_ONLY_ACK_TOKEN=<token>` so the
# launched host process acknowledges `applicationDidFinishLaunching` over stdout (sandbox-safe)
# and we never commit solely because `open` exited 0 while the host failed during startup.
run_bounded_cmd "$OPEN_REG_OUT" open -W -n -g \
    -o "$REG_ACK_FILE" \
    --env "FLUX_REGISTER_ONLY_ACK_TOKEN=$REG_ACK_TOKEN" \
    "$TARGET_APP" --args --register-only
rm -f "$OPEN_REG_OUT" || true
if [ ! -f "$REG_ACK_FILE" ] || ! /usr/bin/grep -Fqx "flux_register_only_ack=$REG_ACK_TOKEN" "$REG_ACK_FILE"; then
    echo "❌ Registration launch did not confirm host startup completion (missing per-run ack); rolling back." >&2
    exit 1
fi
rm -f "$REG_ACK_FILE" || true

# F-07, R40 F-01, R40 F-02 & R41 F-05: Before committing, restore ONLY FluxMarkdown takeovers
# and verify role-aware editor preservation whenever --set-default-editor was omitted.
# For a verified pending third-party baseline (`DEV_EDITOR_RESTORE_PENDING=true`), NEVER commit
# the install or delete the journal/helper when restoration fails — abort nonzero so rollback
# or retry recovers the prior roles!
if [ "$SET_DEFAULT_EDITOR" != true ]; then
    if [ "$DEV_EDITOR_BASELINE_MODE" = "native-roles" ] && [ -n "$DEV_EDITOR_BASELINE_FILE" ] && [ -f "$DEV_EDITOR_BASELINE_FILE" ] \
        && verify_editor_baseline_snapshot "$DEV_EDITOR_BASELINE_FILE" "$DEV_EDITOR_BASELINE_ID" "$DEV_EDITOR_BASELINE_SHA256" "$STAGE_DIR" "$STAGE_DIR_ID" "$(id -u)"; then
        DEV_ED_REC_RC=0
        reconcile_dev_editor_baseline_roles "$DEV_EDITOR_BASELINE_FILE" "$DEV_EDITOR_BASELINE_MODE" "$STAGE_DIR" "$DEV_EDITOR_HELPER_BIN" || DEV_ED_REC_RC=$?
        if [ "$DEV_ED_REC_RC" -eq 0 ]; then
            DEV_EDITOR_PRESERVATION_STATE="preserved"
            DEV_EDITOR_RESTORE_PENDING=false
        elif [ "$DEV_ED_REC_RC" -eq 10 ]; then
            DEV_EDITOR_PRESERVATION_STATE="no-prior-editor"
            DEV_EDITOR_RESTORE_PENDING=false
        elif [ "$DEV_ED_REC_RC" -eq 125 ]; then
            UNRESOLVED_CHILD_OWNERSHIP=true
            DEV_EDITOR_PRESERVATION_STATE="unconfirmed"
            echo "❌ Default Markdown editor reconciliation left unresolved child ownership; rolling back." >&2
            exit 125
        else
            DEV_EDITOR_PRESERVATION_STATE="unconfirmed"
            if [ "$DEV_EDITOR_RESTORE_PENDING" = true ]; then
                echo "❌ Failed to restore prior default Markdown editor associations (rc=$DEV_ED_REC_RC); aborting commit and preserving retryable recovery state." >&2
                exit 1
            fi
        fi
    else
        DEV_EDITOR_PRESERVATION_STATE="unconfirmed"
        if [ "$DEV_EDITOR_RESTORE_PENDING" = true ]; then
            echo "❌ Verified default Markdown editor baseline snapshot is missing or altered before commit; aborting commit and preserving recovery state." >&2
            exit 1
        fi
    fi
fi

# R42 F-04: Deterministic test hook for signals arriving immediately after forward editor
# reconciliation succeeds and before signal deferral / commit begins.
case "${FLUX_TEST_SIGNAL_AFTER_DEV_FORWARD_EDITOR_RECONCILE:-}" in
    HUP|INT|TERM)
        kill "-${FLUX_TEST_SIGNAL_AFTER_DEV_FORWARD_EDITOR_RECONCILE}" $$
        ;;
esac

# Re-verify target object identity before committing and discarding backup (P2-01).
FINAL_OBJECT_ID=$(/usr/bin/stat -f '%d:%i' "$TARGET_APP" 2>/dev/null || true)
if [ "$FINAL_OBJECT_ID" != "$STAGED_OBJECT_ID" ]; then
    echo "❌ Target $TARGET_APP identity changed during registration ($FINAL_OBJECT_ID != $STAGED_OBJECT_ID); aborting." >&2
    exit 1
fi

# B18-02, B19-02, B22-01, B22-02, B23-03: Defer signals across user-wide pending_commit
# persistence, local commit persistence, user-wide Quick Look commit_seq advance, and completion
# flag handoff; verify stage identity before cleanup!
DEFER_SIGNALS=true
if ! record_ql_user_pending_commit "$QL_COMMIT_TX_ID" "$TARGET_APP" "$TXN_FILE" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" "$(id -u)"; then
    COMMIT_TXN_FAILED=true
    KEEP_STAGE_ON_EXIT=true
    DEFER_SIGNALS=false
    echo "❌ Installation registered, but could not durably record user-wide pending commit state at $QL_USER_COMMIT_STATE_FILE; retaining recovery materials in $STAGE_DIR." >&2
    exit 1
fi
COMMIT_TXN_RC=0
write_committed_txn_verified "$INITIAL_TARGET_STATE" "$FWD_BAK_PATH" "$FWD_BAK_ID" "$INSTALLED_APP_PATH" "$STAGED_OBJECT_ID" "$(id -u)" "$STAGE_DIR" "$STAGE_DIR_ID" "$QL_BASE_COMMIT_SEQ" "$QL_BASE_COMMIT_EPOCH" "$QL_COMMIT_TX_ID" || COMMIT_TXN_RC=$?
if [ "$COMMIT_TXN_RC" -ne 0 ]; then
    # B24-01: Clear user-wide pending_commit ONLY when commit persistence definitely failed BEFORE
    # replacing $TXN_FILE (rc=2). Keep pending_commit on any post-replace/readback failure!
    if [ "$COMMIT_TXN_RC" -eq 2 ]; then
        clear_ql_user_pending_commit "$QL_COMMIT_TX_ID"
    fi
    COMMIT_TXN_FAILED=true
    KEEP_STAGE_ON_EXIT=true
    DEFER_SIGNALS=false
    echo "❌ Installation registered, but could not durably record committed transaction state at $TXN_FILE (rc=$COMMIT_TXN_RC); retaining recovery materials in $STAGE_DIR." >&2
    exit 1
fi
if ! advance_ql_user_commit_seq "$TARGET_APP" "$QL_BASE_COMMIT_SEQ" "$QL_COMMIT_TX_ID" "$QL_BASE_COMMIT_EPOCH"; then
    COMMIT_TXN_FAILED=true
    KEEP_STAGE_ON_EXIT=true
    DEFER_SIGNALS=false
    echo "❌ Installation registered, but could not advance user Quick Look commit state $QL_USER_COMMIT_STATE_FILE; retaining committed journal $TXN_FILE." >&2
    exit 1
fi
TXN_OWNED_BY_THIS_RUN=false
INSTALL_COMPLETED=true
DEFER_SIGNALS=false
LIVE_CLEAN_RC=0
if [ "$KEEP_STAGE_ON_EXIT" = false ] && [ -n "$STAGE_DIR" ] && { [ -e "$STAGE_DIR" ] || [ -L "$STAGE_DIR" ]; }; then
    if [ "${FLUX_TEST_SIGNAL_DURING_STAGE_CLEANUP:-0}" = "1" ]; then
        rm -rf "$STAGE_DIR/previous.app" || true
        kill -TERM $$
    fi
    ALLOW_LIVE_PREV=0
    if [ "$INITIAL_TARGET_STATE" = "present" ] && [ -n "$FWD_BAK_ID" ]; then
        ALLOW_LIVE_PREV=1
    fi
    cleanup_verified_dev_stage_dir "$STAGE_DIR" "$STAGE_DIR_ID" "$(id -u)" "$STAGED_OBJECT_ID" "$FWD_BAK_ID" "$ALLOW_LIVE_PREV" || LIVE_CLEAN_RC=$?
    if [ "$LIVE_CLEAN_RC" -eq 0 ]; then
        STAGE_DIR=""
    else
        KEEP_STAGE_ON_EXIT=true
        echo "⚠️  Installation committed cleanly, but staging directory $STAGE_DIR failed ownership/identity verification (rc=$LIVE_CLEAN_RC); retaining replacement untouched and keeping cleanup record $TXN_FILE." >&2
    fi
fi
if [ "$LIVE_CLEAN_RC" -eq 0 ]; then
    if [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" = "1" ] || ! is_committed_txn_for_this_run || ! rm -f "$TXN_FILE"; then
        echo "⚠️  Installation committed cleanly, but failed to remove committed journal $TXN_FILE; next run will finish cleanup without rolling back." >&2
    fi
fi
if [ "${PENDING_SIGNAL:-0}" -ne 0 ]; then
    SIGNAL_EXIT=$((128 + PENDING_SIGNAL))
    exit "$SIGNAL_EXIT"
fi

# 7. Post-commit: preserve existing Markdown editor associations by default (B35-04).
# Only modify default file associations when explicitly requested via `--set-default-editor`
# or `FLUX_SET_DEFAULT_EDITOR=1`, verifying each requested association and reporting partial results.
BUNDLE_ID="com.xykong.Markdown"
DEFAULT_HANDLER_OK=true
DEFAULT_HANDLER_APPLIED=false
DEFAULT_HANDLER_VERIFIED=()
DEFAULT_HANDLER_FAILED=()

if [ "$SET_DEFAULT_EDITOR" != true ]; then
    case "$DEV_EDITOR_PRESERVATION_STATE" in
        preserved)
            echo "ℹ️  Preserving existing default Markdown editor associations (verified; pass --set-default-editor or FLUX_SET_DEFAULT_EDITOR=1 to change)."
            ;;
        no-prior-editor)
            echo "ℹ️  Preserving existing default Markdown editor associations (no prior third-party handler recorded; pass --set-default-editor or FLUX_SET_DEFAULT_EDITOR=1 to change)."
            ;;
        *)
            echo "⚠️  Preserving existing default Markdown editor associations could not be verified or fully restored; check \"Open With\" in Finder (pass --set-default-editor or FLUX_SET_DEFAULT_EDITOR=1 to opt in)."
            ;;
    esac
else
    DEFAULT_HANDLER_APPLIED=true
    echo "🔗 Setting as default handler for Markdown files (--set-default-editor requested)..."
    if command -v duti >/dev/null 2>&1; then
        echo "   Using duti to set and verify default associations..."
        SWIFT_TMP_DIR=$(umask 077 && mktemp -d)
        DUTI_OUT="$SWIFT_TMP_DIR/duti.out"
        DUTI_VERIFY_OUT="$SWIFT_TMP_DIR/duti-verify.out"
        for uti in net.daringfireball.markdown .md .markdown .mdown; do
            DUTI_RC=0
            run_bounded_cmd "$DUTI_OUT" duti -s "$BUNDLE_ID" "$uti" all || DUTI_RC=$?
            if [ "$DUTI_RC" -ne 0 ]; then
                if [ "$DUTI_RC" -eq 124 ]; then
                    echo "   ⚠️  duti timed out for $uti (incomplete default association)" >&2
                elif [ "$DUTI_RC" -eq 125 ]; then
                    echo "   ⚠️  duti left unresolved child ownership for $uti; preserving $SWIFT_TMP_DIR and skipping remaining association writes" >&2
                    DEFAULT_HANDLER_OK=false
                    DEFAULT_HANDLER_UNRESOLVED=true
                    DEFAULT_HANDLER_FAILED+=("$uti")
                    break
                else
                    echo "   ⚠️  duti failed for $uti (rc=$DUTI_RC)" >&2
                fi
                DEFAULT_HANDLER_OK=false
                DEFAULT_HANDLER_FAILED+=("$uti")
                continue
            fi
            VERIFY_MODE="uti"
            VERIFY_TARGET="$uti"
            case "$uti" in
                .*)
                    VERIFY_MODE="ext"
                    VERIFY_TARGET="${uti#.}"
                    ;;
            esac
            VERIFY_RC=0
            if [ "$VERIFY_MODE" = "ext" ]; then
                run_bounded_cmd "$DUTI_VERIFY_OUT" duti -x "$VERIFY_TARGET" || VERIFY_RC=$?
            else
                # R62 I-F14: Query UTIs with `duti -d <uti>` (1-line bundle ID), not extension-only `duti -x`!
                run_bounded_cmd "$DUTI_VERIFY_OUT" duti -d "$VERIFY_TARGET" || VERIFY_RC=$?
            fi
            if [ "$VERIFY_RC" -eq 125 ]; then
                echo "   ⚠️  duti verification left unresolved child ownership for $uti; preserving $SWIFT_TMP_DIR" >&2
                DEFAULT_HANDLER_OK=false
                DEFAULT_HANDLER_UNRESOLVED=true
                DEFAULT_HANDLER_FAILED+=("$uti")
                break
            elif [ "$VERIFY_RC" -eq 0 ] && python3 - "$DUTI_VERIFY_OUT" "$BUNDLE_ID" "$VERIFY_MODE" <<'PY_VERIFY_DUTI'
import sys
from pathlib import Path

out_path, expected_id, mode = sys.argv[1:4]
try:
    raw = Path(out_path).read_text(encoding="utf-8", errors="replace")
except OSError:
    sys.exit(1)
lines = [ln.strip() for ln in raw.splitlines() if ln.strip()]
if mode == "ext":
    # B11: `duti -x <ext>` prints 3 lines: app name, filesystem path, and exact bundle identifier.
    if len(lines) < 3:
        sys.exit(1)
    actual_bundle_id = lines[2]
else:
    # R62 I-F14: `duti -d <uti>` prints 1 line: exact bundle identifier.
    if len(lines) != 1:
        sys.exit(1)
    actual_bundle_id = lines[0]
sys.exit(0 if actual_bundle_id.lower() == expected_id.lower() else 1)
PY_VERIFY_DUTI
            then
                DEFAULT_HANDLER_VERIFIED+=("$uti")
            else
                echo "   ⚠️  Could not verify default association for $uti after duti -s (rc=$VERIFY_RC)" >&2
                DEFAULT_HANDLER_OK=false
                DEFAULT_HANDLER_FAILED+=("$uti")
            fi
        done
        if [ "$DEFAULT_HANDLER_UNRESOLVED" = false ]; then
            rm -f "$DUTI_OUT" "$DUTI_VERIFY_OUT" || true
        fi
        if [ "$DEFAULT_HANDLER_OK" = true ]; then
            echo "   ✓ Verified default associations via duti: ${DEFAULT_HANDLER_VERIFIED[*]}"
        else
            echo "   ⚠️  Partial/failed default associations via duti (verified: ${DEFAULT_HANDLER_VERIFIED[*]:-none}; failed: ${DEFAULT_HANDLER_FAILED[*]:-none})" >&2
        fi
    else
        echo "   Using Swift LaunchServices API (duti not available)..."
        SWIFT_TMP_DIR=$(umask 077 && mktemp -d)
        SWIFT_HELPER="$SWIFT_TMP_DIR/set_default_handler.swift"
        SWIFT_OUT="$SWIFT_TMP_DIR/set_default_handler.out"
        cat << 'EOF' > "$SWIFT_HELPER"
import Foundation
import CoreServices

func setAndVerifyDefaultHandler(bundleId: String, contentType: String) -> Bool {
    let cfBundleId = bundleId as CFString
    let cfContentType = contentType as CFString
    let result = LSSetDefaultRoleHandlerForContentType(cfContentType, LSRolesMask.all, cfBundleId)
    guard result == noErr else { return false }
    guard let live = LSCopyDefaultRoleHandlerForContentType(cfContentType, LSRolesMask.all)?.takeRetainedValue() as String? else {
        return false
    }
    return live.caseInsensitiveCompare(bundleId) == .orderedSame
}

let bundleId = "com.xykong.Markdown"
let types = ["net.daringfireball.markdown", "public.markdown"]

var succeeded: [String] = []
var failed: [String] = []
for type in types {
    if setAndVerifyDefaultHandler(bundleId: bundleId, contentType: type) {
        print("   ✓ Set and verified handler for \(type)")
        succeeded.append(type)
    } else {
        print("   ⚠ Failed or unverified for \(type)")
        failed.append(type)
    }
}
if !failed.isEmpty {
    print("   ⚠ Partial/failed LaunchServices update (verified: \(succeeded.isEmpty ? "none" : succeeded.joined(separator: ", ")); failed: \(failed.joined(separator: ", ")))")
}
exit(failed.isEmpty ? 0 : 1)
EOF
        SWIFT_RC=0
        run_bounded_cmd "$SWIFT_OUT" swift "$SWIFT_HELPER" || SWIFT_RC=$?
        [ -s "$SWIFT_OUT" ] && cat "$SWIFT_OUT"
        if [ "$SWIFT_RC" -ne 0 ]; then
            DEFAULT_HANDLER_OK=false
            if [ "$SWIFT_RC" -eq 124 ]; then
                echo "   ⚠️  Automatic default app setting timed out (incomplete)." >&2
            elif [ "$SWIFT_RC" -eq 125 ]; then
                DEFAULT_HANDLER_UNRESOLVED=true
                echo "   ⚠️  Automatic default app setting left unresolved child ownership; preserving $SWIFT_TMP_DIR." >&2
            else
                echo "   ⚠️  Automatic default app setting failed or was partial (rc=$SWIFT_RC)." >&2
            fi
            echo "   📝 You can set it manually or install duti: brew install duti" >&2
        fi
    fi
fi

echo ""
echo "════════════════════════════════════════════════════════════════"
echo "  ✅ Installation Complete - $CONFIGURATION Configuration"
echo "════════════════════════════════════════════════════════════════"
echo ""
echo "📋 What was done:"
echo "   ✓ Application staged, verified, and installed to $TARGET_APP"
echo "   ✓ Quarantine attribute removed (xattr -cr)"
echo "   ✓ Registered with system LaunchServices"
echo "   ✓ QuickLook extension enabled (pluginkit)"
if [ "$PRIORITY_OK" = true ]; then
    echo "   ✓ QuickLook extension prioritized first in displayOrder"
else
    echo "   ⚠ QuickLook extension displayOrder could not be confirmed"
fi
echo "   ✓ QuickLook cache reset"
echo "   ✓ Launched once to complete registration"
if [ "$DEFAULT_HANDLER_APPLIED" != true ]; then
    case "$DEV_EDITOR_PRESERVATION_STATE" in
        preserved)
            echo "   ✓ Existing default Markdown editor associations preserved (verified)"
            ;;
        no-prior-editor)
            echo "   ✓ No prior third-party default Markdown editor association recorded"
            ;;
        *)
            echo "   ⚠ Default Markdown editor preservation could not be confirmed (check \"Open With\" in Finder)"
            ;;
    esac
elif [ "$DEFAULT_HANDLER_OK" = true ]; then
    echo "   ✓ Set and verified as default handler for .md files"
else
    echo "   ⚠ Default handler for .md files was NOT fully applied (see warnings above)"
fi
echo ""
echo "🧪 Test the installation:"
echo "   qlmanage -p Tests/fixtures/feature-validation.md"
echo "   Or press Space on any .md file in Finder"
echo ""
if [ "$DEFAULT_HANDLER_UNRESOLVED" = true ]; then
    echo "⚠️  Committed application at $TARGET_APP remains installed, but default-handler helper left unresolved child ownership (working directory preserved at $SWIFT_TMP_DIR)." >&2
    exit 125
fi
