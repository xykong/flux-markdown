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
# B28-33: Normalize and range-check decimal timeout strictly in base 10 once before launching any
# process (avoiding Bash octal `08`/`010` errors and 64-bit integer overflow on long digit strings).
_normalize_diag_timeout() {
    local raw="${1:-}" stripped
    if ! [[ "$raw" =~ ^[0-9]+$ ]]; then
        printf '8'
        return 1
    fi
    stripped="${raw#"${raw%%[!0]*}"}"
    if [ -z "$stripped" ] || [ "${#stripped}" -gt 3 ]; then
        printf '8'
        return 1
    fi
    local val=$((10#$stripped))
    if [ "$val" -lt 1 ] || [ "$val" -gt 600 ]; then
        printf '8'
        return 1
    fi
    printf '%s' "$val"
    return 0
}
CMD_TIMEOUT=$(_normalize_diag_timeout "${FLUX_DIAG_CMD_TIMEOUT:-8}" || true)

ACTIVE_TMP_OUT=""
ACTIVE_TMP_ERR=""
ACTIVE_SUPERVISOR_PID=""
ACTIVE_SUPERVISOR_LSTART=""
ACTIVE_WATCHDOG_PID=""
ACTIVE_WATCHDOG_PS_FILE=""

SIGNAL_EXIT=0
CLEANUP_DONE=0
# B23-30 & B23-31: Single bounded process-table reader querying both ppid & lstart under a
# caller-supplied monotonic budget, requiring clean EOF + exit 0 before accepting results, and
# independently draining/killing the entire `ps` process group even after leader exit!
_bounded_diag_proc_info() {
    local target_pid="$1"
    local budget_ms="${2:-400}"
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl -e '
        my ($pid, $budget_ms, $ps_bin) = @ARGV;
        exit 0 unless defined $pid && $pid =~ /^\d+$/;
        $budget_ms = 400 unless defined $budget_ms && $budget_ms =~ /^\d+$/ && $budget_ms > 0;
        my $group_alive = sub {
            my ($pg) = @_;
            $! = 0;
            return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
        };
        if (pipe(my $r, my $w)) {
            my $p = fork();
            if (defined $p && $p == 0) {
                close($r); POSIX::setpgid(0, 0);
                open(STDOUT, ">&", $w) or exit 127; open(STDERR, ">", "/dev/null");
                exec { $ps_bin } ($ps_bin, "-p", $pid, "-o", "ppid=,lstart="); exit 127;
            }
            close($w);
            if (defined $p) {
                POSIX::setpgid($p, $p);
                my $fl = fcntl($r, F_GETFL, 0); fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
                my $dl = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
                my ($reaped, $eof, $out, $st) = (0, 0, "", 1 << 8);
                while ((!$reaped || !$eof) && clock_gettime(CLOCK_MONOTONIC) < $dl) {
                    if (!$eof) {
                        my $rin = ""; vec($rin, fileno($r), 1) = 1;
                        if (select($rin, undef, undef, 0.02) > 0) {
                            my $buf = ""; my $n = sysread($r, $buf, 512);
                            if (!defined $n || $n == 0) { $eof = 1; } else { $out .= $buf; }
                        }
                    } else { sleep 0.01; }
                    if (!$reaped) { my $w2 = waitpid($p, WNOHANG); if ($w2 == $p) { $st = $?; $reaped = 1; } elsif ($w2 < 0) { $reaped = 1; } }
                }
                close($r);
                # B23-31: ALWAYS check and reap the entire ps process group independently of leader exit!
                if (!$reaped || $group_alive->($p)) {
                    kill("KILL", -$p); kill("KILL", $p) if !$reaped;
                    my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.3;
                    while ((!$reaped || $group_alive->($p)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                        if (!$reaped) {
                            my $w2 = waitpid($p, WNOHANG);
                            if ($w2 == $p || $w2 < 0) { $reaped = 1; }
                        }
                        last if $reaped && !$group_alive->($p);
                        sleep 0.01;
                    }
                }
                if ($reaped && $eof && $st == 0 && !$group_alive->($p)) {
                    $out =~ s/^\s+|\s+$//g;
                    if ($out =~ /^(\d+)\s+(.+)$/s) {
                        my ($ppid, $ls) = ($1, $2);
                        $ls =~ s/\s+/ /g;
                        print "$ppid|$ls";
                    }
                }
            } else {
                close($r);
            }
        }
    ' -- "$target_pid" "$budget_ms" "${PS_BIN:-/bin/ps}" 2>/dev/null || true
}
_bounded_diag_lstart() {
    local info=""
    info=$(_bounded_diag_proc_info "$1" "${2:-400}")
    if [ -n "$info" ]; then
        printf '%s' "${info#*|}"
    fi
}
_poll_supervisor_perl='
my ($pid, $budget_ms, $ps_bin, $ps_rec_file) = @ARGV;
my $orig_ppid = getppid();
my $dl = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
my $group_alive = sub {
    my ($pg) = @_;
    $! = 0;
    return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
};
my $active_ps_pid;
my $stop_sig = 0;
my $record_ps_pg = sub {
    my ($pg) = @_;
    return unless defined $ps_rec_file && length($ps_rec_file);
    if (open(my $rfh, ">", $ps_rec_file)) {
        print $rfh "$pg\n";
        close($rfh);
    }
};
my $clear_ps_pg = sub {
    return unless defined $ps_rec_file && length($ps_rec_file);
    unlink($ps_rec_file);
};
my $kill_active_ps = sub {
    return unless defined $active_ps_pid;
    kill("KILL", -$active_ps_pid);
    kill("KILL", $active_ps_pid);
};
$SIG{HUP}  = sub { $stop_sig ||= 1;  $kill_active_ps->(); };
$SIG{INT}  = sub { $stop_sig ||= 2;  $kill_active_ps->(); };
$SIG{TERM} = sub { $stop_sig ||= 15; $kill_active_ps->(); };
while (kill(0, $pid)) {
    exit(128 + $stop_sig) if $stop_sig;
    exit 0 if getppid() != $orig_ppid;
    my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
    exit 124 if $rem <= 0;
    my $is_z = 0;
    if (pipe(my $r, my $w)) {
        my $p = fork();
        if (defined $p && $p == 0) {
            close($r); POSIX::setpgid(0, 0);
            $SIG{HUP} = "DEFAULT"; $SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT";
            open(STDOUT, ">&", $w) or exit 127; open(STDERR, ">", "/dev/null");
            exec { $ps_bin } ($ps_bin, "-p", $pid, "-o", "stat="); exit 127;
        }
        close($w);
        if (defined $p) {
            POSIX::setpgid($p, $p);
            $active_ps_pid = $p;
            $record_ps_pg->($p);
            my $fl = fcntl($r, F_GETFL, 0); fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
            my $pdl = clock_gettime(CLOCK_MONOTONIC) + ($rem < 0.3 ? $rem : 0.3);
            my ($reaped, $eof, $out, $st, $truncated) = (0, 0, "", 1 << 8, 0);
            while ((!$reaped || !$eof) && !$stop_sig && clock_gettime(CLOCK_MONOTONIC) < $pdl) {
                if (!$eof) {
                    my $rin = ""; vec($rin, fileno($r), 1) = 1;
                    if (select($rin, undef, undef, 0.02) > 0) {
                        my $buf = ""; my $n = sysread($r, $buf, 256);
                        if (!defined $n) { if ($! != EAGAIN && $! != EINTR) { $eof = 1; } }
                        elsif ($n == 0) { $eof = 1; }
                        else {
                            if (length($out) + length($buf) > 256) {
                                $truncated = 1;
                                my $room = 256 - length($out);
                                $out .= substr($buf, 0, $room) if $room > 0;
                            } else {
                                $out .= $buf;
                            }
                        }
                    }
                } else { sleep 0.01; }
                if (!$reaped) { my $w2 = waitpid($p, WNOHANG); if ($w2 == $p) { $st = $?; $reaped = 1; } elsif ($w2 < 0) { $reaped = 1; } }
            }
            close($r);
            # B23-31 & B28-30: ALWAYS check and kill the entire ps process group independently of
            # leader exit or cancellation signal, and retain ownership marker until confirmed dead!
            if (!$reaped || !$eof || $stop_sig || $group_alive->($p)) {
                kill("KILL", -$p); kill("KILL", $p) if !$reaped;
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.3;
                while ((!$reaped || $group_alive->($p)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    if (!$reaped) {
                        my $w2 = waitpid($p, WNOHANG);
                        if ($w2 == $p || $w2 < 0) { $reaped = 1; }
                    }
                    last if $reaped && !$group_alive->($p);
                    sleep 0.01;
                }
            }
            my $ps_unresolved = (!$reaped || $group_alive->($p)) ? 1 : 0;
            $active_ps_pid = undef;
            $clear_ps_pg->() unless $ps_unresolved;
            exit 125 if $ps_unresolved;
            exit(128 + $stop_sig) if $stop_sig;
            if ($reaped && $eof && $st == 0 && !$truncated) {
                # B28-29: Strict single-row macOS BSD ps stat token check.
                $is_z = 1 if $out =~ /\A[ \t]*(Z[+<NLWsEXAV>]{0,12})[ \t]*\r?\n?\z/;
            }
        } else {
            close($r);
        }
    }
    exit(128 + $stop_sig) if $stop_sig;
    exit 0 if $is_z;
    $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
    exit 124 if $rem <= 0;
    sleep($rem < 0.05 ? $rem : 0.05);
}
exit 0;
'
_wait_supervisor_bounded() {
    local sup_pid="$1" sup_lstart="${2:-}" budget_ms="${3:-3500}" interruptible="${4:-0}"
    local poll_rc=0
    if [ "$interruptible" -eq 1 ]; then
        ACTIVE_WATCHDOG_PS_FILE=$(mktemp 2>/dev/null || true)
        # Run poller in background and wait with shell builtin so HUP/INT/TERM traps fire immediately!
        /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl -e "$_poll_supervisor_perl" -- "$sup_pid" "$budget_ms" "${PS_BIN:-/bin/ps}" "$ACTIVE_WATCHDOG_PS_FILE" &
        ACTIVE_WATCHDOG_PID=$!
        wait "$ACTIVE_WATCHDOG_PID" 2>/dev/null || poll_rc=$?
        ACTIVE_WATCHDOG_PID=""
        [ -n "$ACTIVE_WATCHDOG_PS_FILE" ] && rm -f "$ACTIVE_WATCHDOG_PS_FILE"
        ACTIVE_WATCHDOG_PS_FILE=""
    else
        /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl -e "$_poll_supervisor_perl" -- "$sup_pid" "$budget_ms" "${PS_BIN:-/bin/ps}" "" || poll_rc=$?
    fi
    return "$poll_rc"
}
_reap_supervisor_with_deadline() {
    # B28-29: Guard final `wait "$sup_pid"` with an independent bounded alarm so even a misleading
    # status provider cannot wedge the shell indefinitely!
    local sup_pid="$1"
    local _rc=0 _to=0 _alrm_pid=""
    trap '_to=1' ALRM
    /usr/bin/perl -MTime::HiRes=sleep -e 'my ($p,$s)=@ARGV; sleep($s); kill("ALRM",$p);' -- "$$" "${FLUX_WAIT_REAP_DEADLINE_SEC:-2.0}" &
    _alrm_pid=$!
    wait "$sup_pid" 2>/dev/null || _rc=$?
    kill -KILL "$_alrm_pid" 2>/dev/null || true
    wait "$_alrm_pid" 2>/dev/null || true
    trap '' ALRM
    if [ "$_to" -eq 1 ] && kill -0 "$sup_pid" 2>/dev/null; then
        return 124
    fi
    return "$_rc"
}
cleanup_diag() {
    local code=$?
    set +e
    trap '' HUP INT TERM
    trap - EXIT
    if [ "$CLEANUP_DONE" -eq 0 ]; then
        CLEANUP_DONE=1
        if [ -n "$ACTIVE_WATCHDOG_PID" ]; then
            # B28-30: Send TERM first so the watchdog cleanly terminates and reaps its active
            # `ps` process group before falling back to KILL + recorded PGID verification!
            kill -TERM "$ACTIVE_WATCHDOG_PID" 2>/dev/null || true
            local _wd_wait=0
            while [ "$_wd_wait" -lt 40 ] && kill -0 "$ACTIVE_WATCHDOG_PID" 2>/dev/null; do
                sleep 0.02
                _wd_wait=$((_wd_wait + 1))
            done
            if kill -0 "$ACTIVE_WATCHDOG_PID" 2>/dev/null; then
                kill -KILL "$ACTIVE_WATCHDOG_PID" 2>/dev/null || true
            fi
            wait "$ACTIVE_WATCHDOG_PID" 2>/dev/null || true
            ACTIVE_WATCHDOG_PID=""
        fi
        if [ -n "$ACTIVE_WATCHDOG_PS_FILE" ]; then
            if [ -f "$ACTIVE_WATCHDOG_PS_FILE" ]; then
                local _ps_pg=""
                _ps_pg=$(head -n 1 "$ACTIVE_WATCHDOG_PS_FILE" 2>/dev/null || true)
                if [[ "$_ps_pg" =~ ^[1-9][0-9]*$ ]]; then
                    kill -KILL "-$_ps_pg" 2>/dev/null || true
                    local _pg_w=0
                    while [ "$_pg_w" -lt 15 ] && kill -0 "-$_ps_pg" 2>/dev/null; do
                        sleep 0.02
                        _pg_w=$((_pg_w + 1))
                    done
                    if kill -0 "-$_ps_pg" 2>/dev/null; then
                        printf 'unresolved_probe_ownership=true\n'
                        printf '❌ Watchdog status-query group (pgid=%s) remained alive during cleanup.\n' "$_ps_pg" >&2
                        [ "$code" -eq 0 ] && [ "$SIGNAL_EXIT" -eq 0 ] && code=125
                    fi
                fi
                rm -f "$ACTIVE_WATCHDOG_PS_FILE"
            fi
            ACTIVE_WATCHDOG_PS_FILE=""
        fi
        local sup_pid="$ACTIVE_SUPERVISOR_PID"
        local sup_lstart="$ACTIVE_SUPERVISOR_LSTART"
        if [ -z "$sup_pid" ]; then
            sup_pid=$(jobs -p 2>/dev/null | head -n 1 || true)
        fi
        if [ -n "$sup_pid" ]; then
            # B22-46 & B23-30: Bound cleanup wait AND identity lookup (`ppid=` + `lstart=`) under
            # ONE finite monotonic cleanup budget so a stalled `ps` can NEVER hang shell exit!
            local cleanup_wait_ms="${FLUX_DIAG_CLEANUP_WAIT_MS:-3000}"
            local id_cap_ms=$(( cleanup_wait_ms < 400 ? cleanup_wait_ms : 400 ))
            kill -TERM "$sup_pid" 2>/dev/null || true
            if _wait_supervisor_bounded "$sup_pid" "$sup_lstart" "$cleanup_wait_ms" 0; then
                wait "$sup_pid" 2>/dev/null || true
            else
                local cur_info="" cur_ppid="" cur_lstart=""
                cur_info=$(_bounded_diag_proc_info "$sup_pid" "$id_cap_ms")
                if [ -n "$cur_info" ]; then
                    cur_ppid="${cur_info%%|*}"
                    cur_lstart="${cur_info#*|}"
                fi
                if [ "$cur_ppid" = "$$" ] && { [ -z "$sup_lstart" ] || [ "$cur_lstart" = "$sup_lstart" ]; }; then
                    kill -KILL "$sup_pid" 2>/dev/null || true
                    if _wait_supervisor_bounded "$sup_pid" "$sup_lstart" 1000 0; then
                        wait "$sup_pid" 2>/dev/null || true
                    fi
                fi
                if kill -0 "$sup_pid" 2>/dev/null; then
                    printf 'unresolved_probe_ownership=true\n'
                    printf '❌ Diagnostic supervisor (pid=%s) did not terminate within cleanup budget.\n' "$sup_pid" >&2
                    [ "$code" -eq 0 ] && [ "$SIGNAL_EXIT" -eq 0 ] && code=125
                fi
            fi
            ACTIVE_SUPERVISOR_PID=""
            ACTIVE_SUPERVISOR_LSTART=""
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
my $forced_cleanup = 0;
while (1) {
    if ($interrupted_sig || getppid() != $orig_ppid) { last; }
    my $w = waitpid($pid, WNOHANG);
    if ($w == $pid) {
        $status = $?;
        $reaped = 1;
        # B28-32: Recheck the monotonic deadline immediately upon observing completion so a late
        # exit finishing during the last sleep interval is never promoted as on-time output!
        if ($now->() > $deadline) { $timed_out = 1; }
        last;
    }
    if ($w < 0) { $reaped = 1; $status = 1 << 8; last; }
    if ($now->() >= $deadline) { $timed_out = 1; last; }
    sleep 0.05;
}

if (!$reaped || $group_alive->()) {
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    if ($reaped && !$interrupted_sig && !$timed_out) {
        # B34-26: Cap natural descendant drain strictly to the remaining deadline budget and
        # recheck the deadline immediately after drain; never treat forced cleanup as success!
        my $rem = $deadline - $now->();
        my $g = $now->() + ($rem > 0 ? ($rem < 0.2 ? $rem : 0.2) : 0);
        while ($now->() < $g && $group_alive->()) { sleep 0.02; }
        if ($now->() > $deadline) { $timed_out = 1; }
    }
    if (!$reaped || $group_alive->()) {
        $forced_cleanup = 1 if ($reaped && !$interrupted_sig && !$timed_out);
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
    # B22-46 & B34-26: Prioritize unresolved ownership (125) > signal (128+sig) > timeout (124) > forced cleanup (123)!
    if (!$reaped || $group_alive->()) { exit 125; }
    if ($interrupted_sig) { exit(128 + $interrupted_sig); }
    if ($now->() > $deadline) { $timed_out = 1; }
    if ($timed_out) { exit 124; }
    if ($forced_cleanup) { exit 123; }
}
exit(128 + $interrupted_sig) if $interrupted_sig;
if ($now->() > $deadline) { $timed_out = 1; }
exit 124 if $timed_out;
exit 123 if $forced_cleanup;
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
    local orig_out_id=""
    orig_out_id=$(/usr/bin/perl -e '
        my @st = lstat($ARGV[0]) or exit 1;
        print "$st[0]:$st[1]";
    ' -- "$out_file" 2>/dev/null) || { rm -f "$out_file" "$err_file"; return 1; }
    ACTIVE_TMP_OUT="$out_file"
    ACTIVE_TMP_ERR="$err_file"
    /usr/bin/perl -e "$PERL_DIAG_SUPERVISOR" -- "$CMD_TIMEOUT" "$out_file" "$err_file" "$@" &
    ACTIVE_SUPERVISOR_PID=$!
    ACTIVE_SUPERVISOR_LSTART=$(_bounded_diag_lstart "$ACTIVE_SUPERVISOR_PID")
    local outer_budget_ms=$(( CMD_TIMEOUT * 1000 + 4500 ))
    if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" "$outer_budget_ms" 1; then
        _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || rc=$?
    else
        kill -TERM "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
        if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" 1500 0; then
            _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || true
        else
            local cur_lstart=""
            cur_lstart=$(_bounded_diag_lstart "$ACTIVE_SUPERVISOR_PID")
            if [ -z "$ACTIVE_SUPERVISOR_LSTART" ] || [ "$cur_lstart" = "$ACTIVE_SUPERVISOR_LSTART" ]; then
                kill -KILL "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
                if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" 1000 0; then
                    _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || true
                fi
            fi
        fi
        rc=125
    fi
    ACTIVE_SUPERVISOR_PID=""
    ACTIVE_SUPERVISOR_LSTART=""
    if [ "$rc" -eq 0 ]; then
        # B14 & R42 F-20: Open capture file NONBLOCK + NOFOLLOW so a FIFO replacement cannot hang
        # past the command timeout, verify regular file type AND original (dev, ino) identity
        # (rejecting replaced regular files too), and bound readback with a monotonic deadline!
        local captured="" read_rc=0
        if [ -n "${FLUX_DIAG_TEST_UNLINK_CAPTURE_BEFORE_READ:-}" ] && [ "${FLUX_DIAG_TEST_UNLINK_CAPTURE_BEFORE_READ}" = "1" ]; then
            rm -f "$out_file" 2>/dev/null || true
        fi
        if [ -n "${FLUX_DIAG_TEST_REPLACE_CAPTURE_WITH_FIFO:-}" ] && [ "${FLUX_DIAG_TEST_REPLACE_CAPTURE_WITH_FIFO}" = "1" ]; then
            rm -f "$out_file" 2>/dev/null || true
            mkfifo "$out_file" 2>/dev/null || true
        fi
        if [ -n "${FLUX_DIAG_TEST_REPLACE_CAPTURE_WITH_FILE:-}" ] && [ "${FLUX_DIAG_TEST_REPLACE_CAPTURE_WITH_FILE}" = "1" ]; then
            rm -f "$out_file" 2>/dev/null || true
            printf 'forged replacement\n' > "$out_file" 2>/dev/null || true
        fi
        captured=$(/usr/bin/perl -MFcntl=O_RDONLY,O_NONBLOCK,O_NOFOLLOW -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e '
            use strict;
            use warnings;
            my ($p, $expected_id, $read_timeout) = @ARGV;
            $read_timeout = 2.0 unless defined $read_timeout && $read_timeout > 0;
            my $deadline = clock_gettime(CLOCK_MONOTONIC) + $read_timeout;
            sysopen(my $fh, $p, O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 1;
            my @st = stat($fh) or do { close($fh); exit 1; };
            if (!(-f $fh)) { close($fh); exit 1; }
            if ("$st[0]:$st[1]" ne $expected_id) { close($fh); exit 1; }
            my $max_bytes = 16 * 1024 * 1024;
            my $buf = "";
            while (1) {
                if (clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    close($fh);
                    exit 124;
                }
                my $chunk = "";
                my $n = sysread($fh, $chunk, 65536);
                if (!defined($n)) {
                    close($fh);
                    exit 1;
                }
                last if $n == 0;
                if (length($buf) + $n > $max_bytes) {
                    close($fh);
                    exit 1;
                }
                $buf .= $chunk;
            }
            close($fh) or exit 1;
            print $buf;
            exit 0;
        ' -- "$out_file" "$orig_out_id" "$CMD_TIMEOUT" 2>/dev/null) || read_rc=$?
        if [ "$read_rc" -eq 0 ]; then
            printf -v "$out_var" '%s' "$captured"
        else
            printf -v "$out_var" '%s' ''
            rc=1
        fi
    fi
    rm -f "$out_file" "$err_file"
    ACTIVE_TMP_OUT=""
    ACTIVE_TMP_ERR=""
    if [ "$rc" -eq 125 ]; then
        printf 'unresolved_probe_ownership=true\n'
        printf '❌ Diagnostic probe left an unresolved process group (exit 125); stopping further probes.\n' >&2
        exit 125
    fi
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
    ACTIVE_SUPERVISOR_LSTART=$(_bounded_diag_lstart "$ACTIVE_SUPERVISOR_PID")
    local outer_budget_ms=$(( CMD_TIMEOUT * 1000 + 4500 ))
    if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" "$outer_budget_ms" 1; then
        _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || rc=$?
    else
        kill -TERM "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
        if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" 1500 0; then
            _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || true
        else
            local cur_lstart=""
            cur_lstart=$(_bounded_diag_lstart "$ACTIVE_SUPERVISOR_PID")
            if [ -z "$ACTIVE_SUPERVISOR_LSTART" ] || [ "$cur_lstart" = "$ACTIVE_SUPERVISOR_LSTART" ]; then
                kill -KILL "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
                if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" 1000 0; then
                    _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || true
                fi
            fi
        fi
        rc=125
    fi
    ACTIVE_SUPERVISOR_PID=""
    ACTIVE_SUPERVISOR_LSTART=""
    if [ "$rc" -eq 125 ]; then
        printf 'unresolved_probe_ownership=true\n'
        printf '❌ Diagnostic probe left an unresolved process group (exit 125); stopping further probes.\n' >&2
        exit 125
    fi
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
PLISTBUDDY_BIN="${FLUX_DIAG_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
SW_VERS_BIN="${FLUX_DIAG_SW_VERS_BIN:-/usr/bin/sw_vers}"
UNAME_BIN="${FLUX_DIAG_UNAME_BIN:-/usr/bin/uname}"
DEFAULTS_BIN="${FLUX_DIAG_DEFAULTS_BIN:-/usr/bin/defaults}"
CODESIGN_BIN="${FLUX_DIAG_CODESIGN_BIN:-/usr/bin/codesign}"
SPCTL_BIN="${FLUX_DIAG_SPCTL_BIN:-/usr/sbin/spctl}"

plist_into() {
    run_bounded_into "$1" "$PLISTBUDDY_BIN" -c "Print :$3" "$2/Contents/Info.plist" || true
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
    run_bounded_into macos_version_val "$SW_VERS_BIN" -productVersion || true
    run_bounded_into macos_build_val "$SW_VERS_BIN" -buildVersion || true
    run_bounded_into arch_val "$UNAME_BIN" -m || true
    field macos_version "$macos_version_val"
    field macos_build "$macos_build_val"
    field architecture "$arch_val"
fi
app_ver_val=""; plist_into app_ver_val "$app_path" CFBundleShortVersionString
app_bld_val=""; plist_into app_bld_val "$app_path" CFBundleVersion
app_disp_val=""; plist_into app_disp_val "$app_path" FMDisplayVersion
app_rank_val=""; run_bounded_into app_rank_val "$PLISTBUDDY_BIN" -c 'Print :CFBundleDocumentTypes:0:LSHandlerRank' "$app_path/Contents/Info.plist" || true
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
    run_bounded_status "$CODESIGN_BIN" --verify --deep --strict "$app_path"; app_sig_rc=$?
    run_bounded_status "$CODESIGN_BIN" --verify --strict "$extension_path"; ext_sig_rc=$?
    run_bounded_status "$SPCTL_BIN" --assess --type execute "$app_path"; spctl_rc=$?
fi

if [ "$app_sig_rc" -eq 0 ]; then
    printf '%s\n' 'app_signature_verification=passed'
elif [ "$app_sig_rc" -eq 124 ]; then
    printf '%s\n' 'app_signature_verification=timeout'
elif [ "$app_sig_rc" -eq 123 ]; then
    printf '%s\n' 'app_signature_verification=inconclusive-forced-cleanup'
else
    printf '%s\n' 'app_signature_verification=failed'
fi
if [ "$ext_sig_rc" -eq 0 ]; then
    printf '%s\n' 'extension_signature_verification=passed'
elif [ "$ext_sig_rc" -eq 124 ]; then
    printf '%s\n' 'extension_signature_verification=timeout'
elif [ "$ext_sig_rc" -eq 123 ]; then
    printf '%s\n' 'extension_signature_verification=inconclusive-forced-cleanup'
else
    printf '%s\n' 'extension_signature_verification=failed'
fi
if [ "$spctl_rc" -eq 0 ]; then
    printf '%s\n' 'gatekeeper_assessment=accepted'
elif [ "$spctl_rc" -eq 124 ]; then
    printf '%s\n' 'gatekeeper_assessment=timeout'
elif [ "$spctl_rc" -eq 123 ]; then
    printf '%s\n' 'gatekeeper_assessment=inconclusive-forced-cleanup'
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
    # B29-26: Match exact extension identifier boundaries and parse optional leading +/- marker
    # with or without intervening spaces (consistent with install.sh and install-flux-markdown.sh).
    printf '%s\n' "$registrations" | /usr/bin/awk '
        /^[[:space:]]*([+\-!?][[:space:]]*)?com\.xykong\.Markdown\.QuickLook($|\(|[[:space:]])/ {
            total++
            line = $0
            sub(/^[[:space:]]+/, "", line)
            marker = substr(line, 1, 1)
            if (marker == "+") enabled++
            else if (marker == "-") disabled++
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
    # R44 F-20: Capture `defaults export <domain> -` into a pre-created regular file under the
    # bounded supervisor, verify nonblocking O_NOFOLLOW + regular file + original (dev, ino)
    # identity + 4 MiB ceiling, and run plist parsing under the same bounded supervisor so a
    # FIFO replacement, forged replacement file, or oversized export never hangs or OOMs.
    order_plist_tmp=$(mktemp) || order_plist_tmp=""
    order_plist_err=$(mktemp) || order_plist_err=""
    if [ -n "$order_plist_tmp" ] && [ -n "$order_plist_err" ]; then
        order_orig_id=$(/usr/bin/perl -e 'my @st = lstat($ARGV[0]) or exit 1; print "$st[0]:$st[1]";' -- "$order_plist_tmp" 2>/dev/null || true)
        ACTIVE_TMP_OUT="$order_plist_tmp"
        ACTIVE_TMP_ERR="$order_plist_err"
        export_rc=0
        /usr/bin/perl -e "$PERL_DIAG_SUPERVISOR" -- "$CMD_TIMEOUT" "$order_plist_tmp" "$order_plist_err" "$DEFAULTS_BIN" export com.apple.preferences.extensions.QuickLook - &
        ACTIVE_SUPERVISOR_PID=$!
        ACTIVE_SUPERVISOR_LSTART=$(_bounded_diag_lstart "$ACTIVE_SUPERVISOR_PID")
        outer_ord_ms=$(( CMD_TIMEOUT * 1000 + 4500 ))
        if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" "$outer_ord_ms" 1; then
            _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || export_rc=$?
        else
            kill -TERM "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
            if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" 1500 0; then
                _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || true
            else
                cur_ord_ls=$(_bounded_diag_lstart "$ACTIVE_SUPERVISOR_PID")
                if [ -z "$ACTIVE_SUPERVISOR_LSTART" ] || [ "$cur_ord_ls" = "$ACTIVE_SUPERVISOR_LSTART" ]; then
                    kill -KILL "$ACTIVE_SUPERVISOR_PID" 2>/dev/null || true
                    if _wait_supervisor_bounded "$ACTIVE_SUPERVISOR_PID" "$ACTIVE_SUPERVISOR_LSTART" 1000 0; then
                        _reap_supervisor_with_deadline "$ACTIVE_SUPERVISOR_PID" || true
                    fi
                fi
            fi
            export_rc=125
        fi
        ACTIVE_SUPERVISOR_PID=""
        ACTIVE_SUPERVISOR_LSTART=""
        if [ "$export_rc" -eq 125 ]; then
            rm -f "$order_plist_tmp" "$order_plist_err"
            ACTIVE_TMP_OUT=""
            ACTIVE_TMP_ERR=""
            printf 'unresolved_probe_ownership=true\n'
            printf '❌ Diagnostic probe left an unresolved process group (exit 125); stopping further probes.\n' >&2
            exit 125
        fi
        if [ "$export_rc" -eq 129 ] || [ "$export_rc" -eq 130 ] || [ "$export_rc" -eq 143 ]; then
            rm -f "$order_plist_tmp" "$order_plist_err"
            ACTIVE_TMP_OUT=""
            ACTIVE_TMP_ERR=""
            SIGNAL_EXIT="$export_rc"
            exit "$export_rc"
        fi
        if [ "$export_rc" -eq 0 ] && [ -n "$order_orig_id" ]; then
            if [ "${FLUX_DIAG_TEST_REPLACE_ORDER_WITH_FIFO:-0}" = "1" ]; then
                rm -f "$order_plist_tmp" 2>/dev/null || true
                mkfifo "$order_plist_tmp" 2>/dev/null || true
            elif [ "${FLUX_DIAG_TEST_REPLACE_ORDER_WITH_FILE:-0}" = "1" ]; then
                rm -f "$order_plist_tmp" 2>/dev/null || true
                printf '<?xml version="1.0"?><plist version="1.0"><dict><key>displayOrder</key><array><string>com.xykong.Markdown.QuickLook</string></array></dict></plist>\n' > "$order_plist_tmp" 2>/dev/null || true
            fi
            parsed_order=""
            if run_bounded_into parsed_order /usr/bin/python3 -c '
import os, plistlib, re, stat, sys

path, expected_id = sys.argv[1], sys.argv[2]
max_bytes = 4 * 1024 * 1024
fd = -1
try:
    flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        print("unknown")
        raise SystemExit(0)
    if f"{st.st_dev}:{st.st_ino}" != expected_id:
        print("unknown")
        raise SystemExit(0)
    if st.st_size > max_bytes:
        print("unknown")
        raise SystemExit(0)
    chunks = []
    total = 0
    while True:
        chunk = os.read(fd, 65536)
        if not chunk:
            break
        total += len(chunk)
        if total > max_bytes:
            print("unknown")
            raise SystemExit(0)
        chunks.append(chunk)
    raw = b"".join(chunks)
except Exception:
    print("unknown")
    raise SystemExit(0)
finally:
    if fd >= 0:
        try:
            os.close(fd)
        except OSError:
            pass

try:
    data = plistlib.loads(raw)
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
if not re.fullmatch(r"[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)+", first):
    print("unknown")
elif first == "com.xykong.Markdown.QuickLook":
    print("true")
else:
    print("false")
' "$order_plist_tmp" "$order_orig_id"; then
                case "$parsed_order" in
                    true|false|unknown) first_order_result="$parsed_order" ;;
                    *) first_order_result="unknown" ;;
                esac
            fi
        fi
        rm -f "$order_plist_tmp" "$order_plist_err"
        ACTIVE_TMP_OUT=""
        ACTIVE_TMP_ERR=""
    else
        rm -f "${order_plist_tmp:-}" "${order_plist_err:-}" 2>/dev/null || true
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
    'Note: rendered Markdown formatting alone is an observation (another provider can render the same heading/bold text); matching stage and nonce logs are required for attribution.' \
    'Note: Gatekeeper rejection of an ad-hoc development build alone does not establish the cause.'
