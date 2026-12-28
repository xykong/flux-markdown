#!/bin/bash
# Verify Quick Look truncation logging against a token-correlated temporary probe copy (B5-27, B7-25, B7-26).
set -euo pipefail
export LC_ALL=C

TARGET_FILE="${1:-large_test.md}"
if [ ! -f "$TARGET_FILE" ]; then
    echo "❌ Input Markdown/TSV file not found: $TARGET_FILE" >&2
    echo "Usage: $0 [path/to/large.md|path/to/large.tsv]" >&2
    exit 2
fi

INPUT_EXT="$(printf '%s' "${TARGET_FILE##*.}" | /usr/bin/tr '[:upper:]' '[:lower:]')"
if [ "$INPUT_EXT" = "tsv" ]; then
    PROBE_EXT="tsv"
    EXPECTED_READ_LIMIT=512000
else
    PROBE_EXT="md"
    EXPECTED_READ_LIMIT=2097152
fi

PROBE_TOKEN=$(/usr/bin/uuidgen | /usr/bin/tr '[:lower:]' '[:upper:]')
RUN_START_EPOCH=$(/bin/date +%s)

LOG_BIN="${FLUX_LOG_BIN:-/usr/bin/log}"
QLMANAGE_BIN="${FLUX_QLMANAGE_BIN:-qlmanage}"
# R44 F-21 & R46 F-24: Validate FLUX_TRUNCATION_PREVIEW_WAIT up front (finite bounded seconds in
# (0, 60]) BEFORE starting either helper, and dynamically derive default log duration, preview
# supervisor ceiling, log supervisor ceiling, and log wait ticks from the preview window plus
# attachment (2s) and shutdown margins so valid long waits up to 60s never outlive either helper!
PREVIEW_WAIT_RAW="${FLUX_TRUNCATION_PREVIEW_WAIT:-5}"
PREVIEW_WAIT_MS=$(/usr/bin/perl -e '
    use strict;
    use warnings;
    my $raw = $ARGV[0];
    exit 1 unless defined($raw) && $raw =~ /\A[0-9]{1,3}(?:\.[0-9]{1,3})?\z/;
    my $val = 0.0 + $raw;
    exit 1 unless $val > 0.0 && $val <= 60.0;
    my $ms = int($val * 1000.0 + 0.5);
    $ms = 1 if $ms < 1;
    print $ms;
' -- "$PREVIEW_WAIT_RAW" 2>/dev/null) || {
    echo "❌ Invalid FLUX_TRUNCATION_PREVIEW_WAIT ('$PREVIEW_WAIT_RAW'): must be a finite number in (0, 60] seconds." >&2
    exit 2
}
PREVIEW_WAIT_CEIL_SEC=$(( (PREVIEW_WAIT_MS + 999) / 1000 ))
DEFAULT_LOG_TIMEOUT_SEC=$(( PREVIEW_WAIT_CEIL_SEC + 5 ))
if [ "$DEFAULT_LOG_TIMEOUT_SEC" -lt 10 ]; then
    DEFAULT_LOG_TIMEOUT_SEC=10
fi
LOG_TIMEOUT_SEC="${FLUX_TRUNCATION_LOG_TIMEOUT:-$DEFAULT_LOG_TIMEOUT_SEC}"
if ! [[ "$LOG_TIMEOUT_SEC" =~ ^[1-9][0-9]{0,2}$ ]] || [ "$LOG_TIMEOUT_SEC" -gt 180 ]; then
    echo "❌ Invalid FLUX_TRUNCATION_LOG_TIMEOUT ('$LOG_TIMEOUT_SEC'): must be a positive integer between 1 and 180." >&2
    exit 2
fi
DEFAULT_QL_MAX_LIFE=$(( PREVIEW_WAIT_CEIL_SEC + 10 ))
if [ "$DEFAULT_QL_MAX_LIFE" -lt 15 ]; then
    DEFAULT_QL_MAX_LIFE=15
fi
DEFAULT_LOG_MAX_LIFE=$(( LOG_TIMEOUT_SEC + 15 ))
if [ "$DEFAULT_LOG_MAX_LIFE" -lt 25 ]; then
    DEFAULT_LOG_MAX_LIFE=25
fi
QL_MAX_LIFE_SEC="${FLUX_TRUNCATION_QL_MAX_LIFE:-$DEFAULT_QL_MAX_LIFE}"
LOG_MAX_LIFE_SEC="${FLUX_TRUNCATION_LOG_MAX_LIFE:-$DEFAULT_LOG_MAX_LIFE}"
DEFAULT_LOG_WAIT_TICKS=$(( (LOG_TIMEOUT_SEC + 5) * 5 ))
if [ "$DEFAULT_LOG_WAIT_TICKS" -lt 75 ]; then
    DEFAULT_LOG_WAIT_TICKS=75
fi
# B12-41 & R43 F-26: Validate FLUX_LOG_WAIT_TICKS up front using bounded lexical length (1-4 decimal
# digits, 1..3600) BEFORE integer comparison so 64-bit overflowing digit strings never bypass checks!
LOG_WAIT_TICKS="${FLUX_LOG_WAIT_TICKS:-$DEFAULT_LOG_WAIT_TICKS}"
if ! [[ "$LOG_WAIT_TICKS" =~ ^[1-9][0-9]{0,3}$ ]] || [ "$LOG_WAIT_TICKS" -gt 3600 ]; then
    echo "❌ Invalid FLUX_LOG_WAIT_TICKS ('$LOG_WAIT_TICKS'): must be a positive integer between 1 and 3600." >&2
    exit 2
fi
WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-truncation-verify.XXXXXX")
PROBE_FILE="$WORK_DIR/flux-quicklook-probe-${PROBE_TOKEN}.${PROBE_EXT}"
LOG_FILE="$WORK_DIR/stream.log"
LOG_ERR="$WORK_DIR/stream.stderr"
QL_ERR="$WORK_DIR/ql.stderr"
LOG_PID=""
LOG_LSTART=""
QL_PID=""
QL_LSTART=""

PS_BIN="${FLUX_PS_BIN:-/bin/ps}"
mono_now_ms() {
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)'
}
# B14-15 & B15-25: Bound every ps identity query with ONE CLOCK_MONOTONIC deadline, own process
# group (setpgid), and non-blocking pipe drain (select + sysread) with 64 KiB cap!
bounded_ps_field() {
    local pid=$1 field=$2 budget_ms=${3:-400}
    [ -n "$pid" ] || return 0
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
        my ($ps_bin, $pid, $field, $budget_ms) = @ARGV;
        $budget_ms = 400 unless defined $budget_ms && $budget_ms =~ /^\d+$/ && $budget_ms > 0;
        pipe(my $r, my $w) or exit 0;
        my $cpid = fork();
        if (!defined $cpid) { close($r); close($w); exit 0; }
        if ($cpid == 0) {
            close($r);
            POSIX::setpgid(0, 0);
            open(STDOUT, ">&", $w) or exit 127;
            open(STDERR, ">", "/dev/null");
            exec { $ps_bin } ($ps_bin, "-p", $pid, "-o", "${field}=");
            exit 127;
        }
        close($w);
        POSIX::setpgid($cpid, $cpid);
        my $fl = fcntl($r, F_GETFL, 0);
        fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
        my $dl = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
        my ($reaped, $eof, $status, $out, $max_bytes) = (0, 0, 0, "", 65536);
        while (!$reaped || !$eof) {
            my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
            last if $rem <= 0;
            if (!$eof) {
                my $rin = "";
                vec($rin, fileno($r), 1) = 1;
                my $sl = $rem < 0.02 ? $rem : 0.02;
                if (select($rin, undef, undef, $sl) > 0) {
                    my $buf = "";
                    my $n = sysread($r, $buf, 4096);
                    if (!defined $n) { if ($! != EAGAIN && $! != EINTR) { $eof = 1; } }
                    elsif ($n == 0) { $eof = 1; }
                    else {
                        my $room = $max_bytes - length($out);
                        $out .= substr($buf, 0, $room) if $room > 0;
                        last if length($out) >= $max_bytes;
                    }
                }
            } else {
                my $sl = $rem < 0.01 ? $rem : 0.01;
                sleep($sl) if $sl > 0;
            }
            if (!$reaped) {
                my $wp = waitpid($cpid, WNOHANG);
                if ($wp == $cpid) { $status = $?; $reaped = 1; }
                elsif ($wp < 0) { $status = 1 << 8; $reaped = 1; }
            }
        }
        my $group_alive = sub {
            my ($pg) = @_;
            $! = 0;
            return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
        };
        if (!$reaped || !$eof || $group_alive->($cpid)) {
            kill("KILL", -$cpid); kill("KILL", $cpid);
            close($r);
            my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.25;
            while ((!$reaped || $group_alive->($cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                if (!$reaped) {
                    my $wp = waitpid($cpid, WNOHANG);
                    if ($wp == $cpid || $wp < 0) { $reaped = 1; }
                }
                last if $reaped && !$group_alive->($cpid);
                sleep 0.01;
            }
            exit 125 if !$reaped || $group_alive->($cpid);
            exit 0 if !$eof;
        } else {
            close($r);
        }
        exit 0 if $status != 0;
        if ($field eq "lstart") {
            $out =~ s/\s+/ /g;
            $out =~ s/^ //;
            $out =~ s/ $//;
        } else {
            $out =~ s/\s+//g;
        }
        print $out;
        exit 0;
    ' -- "${PS_BIN:-/bin/ps}" "$pid" "$field" "$budget_ms" 2>/dev/null || true
}
pid_lstart() {
    bounded_ps_field "$1" lstart "${2:-400}"
}
pid_lstart_retry() {
    local pid=$1 total_budget_ms=${2:-600} val i=0 now_ms rem_ms call_ms dl_ms
    [ "$total_budget_ms" -gt 0 ] 2>/dev/null || return 0
    dl_ms=$(( $(mono_now_ms) + total_budget_ms ))
    while [ "$i" -lt 4 ]; do
        now_ms=$(mono_now_ms)
        rem_ms=$(( dl_ms - now_ms ))
        [ "$rem_ms" -gt 0 ] || break
        call_ms=$(( rem_ms < 250 ? rem_ms : 250 ))
        val=$(pid_lstart "$pid" "$call_ms")
        if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
        kill -0 "$pid" 2>/dev/null || return 0
        now_ms=$(mono_now_ms)
        rem_ms=$(( dl_ms - now_ms ))
        [ "$rem_ms" -gt 50 ] || break
        sleep 0.05
        i=$((i+1))
    done
}
pid_ppid() {
    bounded_ps_field "$1" ppid "${2:-400}"
}
WAIT_TIMED_OUT=0
WAIT_EXIT_CODE=0
# B12-41 & B13-32: Enforce ONE absolute CLOCK_MONOTONIC deadline where BOTH ps status queries AND
# sleeps are bounded by the remaining budget so a slow or blocked ps can never overrun wait_bounded.
wait_bounded() {
    local pid=$1 max_ticks=$2
    WAIT_TIMED_OUT=0
    WAIT_EXIT_CODE=0
    [ -n "$pid" ] || return 0
    if ! [[ "$max_ticks" =~ ^[0-9]{1,5}$ ]]; then
        max_ticks=25
    fi
    local budget_ms=$(( max_ticks * 200 ))
    local poll_rc=0
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
        my ($pid, $budget_ms, $ps_bin) = @ARGV;
        my $deadline = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
        while (kill(0, $pid)) {
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 124 if $rem <= 0;
            my $ps_budget = $rem < 0.4 ? $rem : 0.4;
            my $stat = "";
            if (pipe(my $r, my $w)) {
                my $ps_pid = fork();
                if (defined $ps_pid && $ps_pid == 0) {
                    close($r);
                    POSIX::setpgid(0, 0);
                    open(STDOUT, ">&", $w) or exit 127;
                    open(STDERR, ">", "/dev/null");
                    exec { $ps_bin } ($ps_bin, "-p", $pid, "-o", "stat=");
                    exit 127;
                }
                close($w);
                if (defined $ps_pid) {
                    POSIX::setpgid($ps_pid, $ps_pid);
                    my $fl = fcntl($r, F_GETFL, 0);
                    fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
                    my $ps_dl = clock_gettime(CLOCK_MONOTONIC) + $ps_budget;
                    my ($reaped, $eof, $out, $ps_status, $truncated) = (0, 0, "", 1 << 8, 0);
                    my $group_alive = sub {
                        my ($pg) = @_;
                        $! = 0;
                        return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
                    };
                    while (!$reaped || !$eof) {
                        my $ps_rem = $ps_dl - clock_gettime(CLOCK_MONOTONIC);
                        last if $ps_rem <= 0;
                        if (!$eof) {
                            my $rin = "";
                            vec($rin, fileno($r), 1) = 1;
                            my $sl = $ps_rem < 0.02 ? $ps_rem : 0.02;
                            if (select($rin, undef, undef, $sl) > 0) {
                                my $buf = "";
                                my $n = sysread($r, $buf, 1024);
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
                        } else {
                            sleep($ps_rem < 0.01 ? $ps_rem : 0.01);
                        }
                        if (!$reaped) {
                            my $wp = waitpid($ps_pid, WNOHANG);
                            if ($wp == $ps_pid) { $ps_status = $?; $reaped = 1; }
                            elsif ($wp < 0) { $ps_status = 1 << 8; $reaped = 1; }
                        }
                    }
                    my $ps_group_unresolved = 0;
                    if (!$reaped || !$eof || $group_alive->($ps_pid)) {
                        kill("KILL", -$ps_pid); kill("KILL", $ps_pid);
                        my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.25;
                        while ((!$reaped || $group_alive->($ps_pid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                            if (!$reaped) {
                                my $wp = waitpid($ps_pid, WNOHANG);
                                if ($wp == $ps_pid || $wp < 0) { $reaped = 1; }
                            }
                            last if $reaped && !$group_alive->($ps_pid);
                            sleep 0.01;
                        }
                        $ps_group_unresolved = 1 if !$reaped || $group_alive->($ps_pid);
                    }
                    if ($ps_group_unresolved) {
                        close($r);
                        exit 125;
                    }
                    if ($reaped && $eof && $ps_status == 0 && !$truncated) {
                        # B22-41 & B28-29: Accept zombie state ONLY from one complete, untruncated ps status row.
                        $stat = $1 if $out =~ /\A[ \t]*(Z[+<NLWsEXAV>]{0,12})[ \t]*\r?\n?\z/;
                    }
                }
                close($r);
            }
            exit 0 if length($stat);
            $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 124 if $rem <= 0;
            my $sl = $rem < 0.2 ? $rem : 0.2;
            sleep($sl) if $sl > 0;
        }
        exit 0;
    ' -- "$pid" "$budget_ms" "${PS_BIN:-/bin/ps}" || poll_rc=$?
    # B15-22: ONLY fall through to blocking `wait "$pid"` when poll_rc == 0 (confirmed exit/zombie)!
    if [ "$poll_rc" -ne 0 ]; then
        WAIT_TIMED_OUT=1
        WAIT_EXIT_CODE="$poll_rc"
        return "$poll_rc"
    fi
    local rc=0 _wait_reap_to=0 _wait_alrm_pid=""
    trap '_wait_reap_to=1' ALRM
    /usr/bin/perl -MTime::HiRes=sleep -e 'my ($p,$s)=@ARGV; sleep($s); kill("ALRM",$p);' -- "$$" "${FLUX_WAIT_REAP_DEADLINE_SEC:-2.0}" &
    _wait_alrm_pid=$!
    wait "$pid" 2>/dev/null || rc=$?
    kill -KILL "$_wait_alrm_pid" 2>/dev/null || true
    wait "$_wait_alrm_pid" 2>/dev/null || true
    trap '' ALRM
    if [ "$_wait_reap_to" -eq 1 ] && kill -0 "$pid" 2>/dev/null; then
        WAIT_TIMED_OUT=1
        WAIT_EXIT_CODE=124
        return 124
    fi
    WAIT_EXIT_CODE=$rc
    return 0
}
SAFE_STOP_SIGNAL=""
safe_stop_owned() {
    local pid=$1 expected_lstart=${2:-} cur_lstart cur_ppid
    SAFE_STOP_SIGNAL=""
    [ -n "$pid" ] && [ -n "$expected_lstart" ] || return 1
    cur_lstart=$(pid_lstart "$pid" 400)
    cur_ppid=$(pid_ppid "$pid" 400)
    if [ "$cur_lstart" = "$expected_lstart" ] && [ "$cur_ppid" = "$$" ]; then
        if kill -TERM "$pid" 2>/dev/null; then
            SAFE_STOP_SIGNAL="TERM"
            sleep 0.1
            if [ "$(pid_lstart "$pid" 400)" = "$expected_lstart" ] && [ "$(pid_ppid "$pid" 400)" = "$$" ]; then
                if kill -KILL "$pid" 2>/dev/null; then
                    SAFE_STOP_SIGNAL="KILL"
                fi
            fi
            return 0
        fi
    fi
    return 1
}

# B17-08, B23-32: Supervise background helpers (qlmanage / log stream) in a direct child-owning PGID
# supervisor with an explicit stop-file channel, a pipe gate that starts the deadline and publishes
# bounded worker ownership BEFORE releasing the child to exec, and an independent monotonic ceiling!
start_supervised_child() {
    local stop_file=$1 max_life_sec=$2 out_file=$3 err_file=$4
    shift 4
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl -e '
        my ($stop_file, $max_life, $out_file, $err_file, $ps_bin, @cmd) = @ARGV;
        $max_life = 20 unless defined $max_life && $max_life =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $max_life > 0;
        my $orig_ppid = getppid();
        my $stop_sig = 0;
        $SIG{HUP}  = sub { $stop_sig ||= 1; };
        $SIG{INT}  = sub { $stop_sig ||= 2; };
        $SIG{TERM} = sub { $stop_sig ||= 15; };
        my $group_alive = sub {
            my ($pg) = @_;
            $! = 0;
            return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
        };
        # B23-32: Start the monotonic lifetime deadline BEFORE fork/identity probe and gate worker exec!
        my $dl = clock_gettime(CLOCK_MONOTONIC) + $max_life;
        pipe(my $gate_r, my $gate_w) or exit 1;
        my $cpid = fork();
        exit 1 unless defined $cpid;
        if ($cpid == 0) {
            close($gate_w);
            POSIX::setpgid(0, 0);
            my $buf = "";
            my $nr = POSIX::read(fileno($gate_r), $buf, 1);
            close($gate_r);
            exit 126 if !defined($nr) || $nr != 1 || $buf ne "G";
            open(STDIN, "<", "/dev/null");
            open(STDOUT, ">", $out_file) or exit 127;
            open(STDERR, ">", $err_file) or exit 127;
            exec { $cmd[0] } @cmd;
            exit 127;
        }
        close($gate_r);
        POSIX::setpgid($cpid, $cpid);
        # B22-47 & B23-32: Bounded worker lstart probe + durable .worker ownership write BEFORE opening gate!
        my $worker_file = $stop_file . ".worker";
        my $quiesced_file = $stop_file . ".quiesced";
        my $wlstart = "";
        my $probe_rem = $dl - clock_gettime(CLOCK_MONOTONIC);
        if ($probe_rem > 0 && !$stop_sig && !-e $stop_file && getppid() == $orig_ppid) {
            my $probe_budget = $probe_rem < 0.4 ? $probe_rem : 0.4;
            if (pipe(my $pr, my $pw)) {
                my $pp = fork();
                if (defined $pp && $pp == 0) {
                    close($pr); close($gate_w); POSIX::setpgid(0, 0);
                    open(STDOUT, ">&", $pw) or exit 127; open(STDERR, ">", "/dev/null");
                    exec { $ps_bin } ($ps_bin, "-p", $cpid, "-o", "lstart="); exit 127;
                }
                close($pw);
                if (defined $pp) {
                    POSIX::setpgid($pp, $pp);
                    my $fl = fcntl($pr, F_GETFL, 0); fcntl($pr, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
                    my $pdl = clock_gettime(CLOCK_MONOTONIC) + $probe_budget;
                    my ($preaped, $peof, $pout, $pst) = (0, 0, "", 1 << 8);
                    while ((!$preaped || !$peof) && clock_gettime(CLOCK_MONOTONIC) < $pdl && !$stop_sig && !-e $stop_file) {
                        if (!$peof) {
                            my $rin = ""; vec($rin, fileno($pr), 1) = 1;
                            if (select($rin, undef, undef, 0.02) > 0) {
                                my $b = ""; my $n = sysread($pr, $b, 256);
                                if (!defined $n || $n == 0) { $peof = 1; } else { $pout .= $b; }
                            }
                        } else { sleep 0.01; }
                        if (!$preaped) { my $w2 = waitpid($pp, WNOHANG); if ($w2 == $pp) { $pst = $?; $preaped = 1; } elsif ($w2 < 0) { $preaped = 1; } }
                    }
                    close($pr);
                    if (!$preaped || $group_alive->($pp)) {
                        kill("KILL", -$pp); kill("KILL", $pp) if !$preaped;
                        my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.3;
                        while ((!$preaped || $group_alive->($pp)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                            if (!$preaped) { my $w2 = waitpid($pp, WNOHANG); if ($w2 == $pp || $w2 < 0) { $preaped = 1; } }
                            last if $preaped && !$group_alive->($pp);
                            sleep 0.01;
                        }
                    }
                    if ($preaped && $peof && $pst == 0) {
                        $pout =~ s/^\s+|\s+$//g; $pout =~ s/\s+/ /g; $wlstart = $pout;
                    }
                } else {
                    close($pr);
                }
            }
        }
        my $write_quiesced = sub {
            if (open(my $qfh, ">", $quiesced_file)) {
                print $qfh "quiesced=true\n";
                close($qfh);
            }
        };
        if (open(my $wfh, ">", $worker_file)) {
            print $wfh "$cpid|$wlstart\n";
            close($wfh);
        }
        my $abort_pre_gate = sub {
            my ($exit_code) = @_;
            close($gate_w);
            kill("KILL", -$cpid); kill("KILL", $cpid);
            my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
            my $r_done = 0;
            while (clock_gettime(CLOCK_MONOTONIC) < $kd) {
                if (!$r_done) { my $wp = waitpid($cpid, WNOHANG); if ($wp == $cpid || $wp < 0) { $r_done = 1; } }
                last if $r_done && !$group_alive->($cpid);
                sleep 0.02;
            }
            if ($r_done && !$group_alive->($cpid)) {
                $write_quiesced->();
                exit $exit_code;
            }
            exit 125;
        };
        # B26-21 & R44 F-22: Always resolve a latched interruption signal FIRST, then parent loss,
        # then an EXPIRED monotonic deadline BEFORE a stop file (at both the pre-launch gate and the
        # poll loop) so a late stop marker never converts a timeout (124) into clean success (0)!
        if ($stop_sig) {
            $abort_pre_gate->(128 + $stop_sig);
        }
        if (getppid() != $orig_ppid) {
            $abort_pre_gate->(143);
        }
        if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
            $abort_pre_gate->(124);
        }
        if (-e $stop_file) {
            $abort_pre_gate->(0);
        }
        my $nw = POSIX::write(fileno($gate_w), "G", 1);
        close($gate_w);
        if (!defined($nw) || $nw != 1) {
            $abort_pre_gate->(125);
        }
        my ($reaped, $st, $stopped_clean, $timed_out, $stop_trigger) = (0, 0, 0, 0, "");
        while (!$reaped) {
            my $wp = waitpid($cpid, WNOHANG);
            if ($wp == $cpid) { $st = $?; $reaped = 1; last; }
            if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
            if ($stop_sig) { $stop_trigger = "signal"; last; }
            if (getppid() != $orig_ppid) { $stop_trigger = "parent-lost"; last; }
            if (clock_gettime(CLOCK_MONOTONIC) >= $dl) { $timed_out = 1; $stop_trigger = "timeout"; last; }
            if (-e $stop_file) { $stopped_clean = 1; $stop_trigger = "stop-file"; last; }
            sleep 0.02;
        }
        if (!$reaped) {
            my ($sent_term, $sent_kill) = (0, 0);
            $sent_term = 1;
            kill("TERM", -$cpid); kill("TERM", $cpid);
            my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
            while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
                if (!$reaped) {
                    my $wp = waitpid($cpid, WNOHANG);
                    if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
                }
                last if $reaped && !kill(0, -$cpid);
                sleep 0.02;
            }
            if (!$reaped || kill(0, -$cpid)) {
                $sent_kill = 1;
                kill("KILL", -$cpid); kill("KILL", $cpid);
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
                while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    if (!$reaped) {
                        my $wp = waitpid($cpid, WNOHANG);
                        if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
                    }
                    last if $reaped && !kill(0, -$cpid);
                    sleep 0.02;
                }
            }
            exit 125 if !$reaped || kill(0, -$cpid);
            $write_quiesced->();
            exit(128 + $stop_sig) if $stop_sig;
            if ($stopped_clean) {
                # B10-20 & B21-21: Require confirmed reaping + group quiescence, propagate nonzero
                # exit codes, and accept ONLY expected shutdown signals actually sent (SIGTERM/SIGKILL),
                # propagating unexpected crash signals such as SIGABRT (6) or SIGSEGV (11)!
                my $sig = $st & 127;
                if ($sig == 0) {
                    exit($st >> 8);
                }
                if (($sig == 15 && $sent_term) || ($sig == 9 && $sent_kill)) {
                    exit 0;
                }
                exit(128 + $sig);
            }
            exit($timed_out ? 124 : 143);
        }
        # R43 F-15: Recheck deadline immediately at leader reap and after natural descendant drain,
        # cap natural drain grace to remaining budget, and return a distinct non-zero status (126)
        # whenever lingering descendants required forced termination after a zero-exit leader.
        my $reaped_after_dl = (clock_gettime(CLOCK_MONOTONIC) >= $dl) ? 1 : 0;
        my $forced_descendant_cleanup = 0;
        if (kill(0, -$cpid)) {
            my $rem_nat = $dl - clock_gettime(CLOCK_MONOTONIC);
            my $nat_grace = $rem_nat > 0.15 ? 0.15 : ($rem_nat > 0 ? $rem_nat : 0);
            my $nat_dl = clock_gettime(CLOCK_MONOTONIC) + $nat_grace;
            while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
            if (kill(0, -$cpid)) {
                $forced_descendant_cleanup = 1;
                kill("TERM", -$cpid);
                my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
                while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
            }
            if (kill(0, -$cpid)) {
                $forced_descendant_cleanup = 1;
                kill("KILL", -$cpid);
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
                while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
            }
            exit 125 if kill(0, -$cpid);
        }
        my $finished_after_dl = ($reaped_after_dl || clock_gettime(CLOCK_MONOTONIC) >= $dl) ? 1 : 0;
        $write_quiesced->();
        # B27-27: Never drop a latched interruption signal received while draining descendants!
        exit(128 + $stop_sig) if $stop_sig;
        my $leader_rc = ($st & 127) ? (128 + ($st & 127)) : ($st >> 8);
        exit($leader_rc) if $leader_rc != 0;
        exit(124) if $finished_after_dl && !$forced_descendant_cleanup;
        exit(126) if $forced_descendant_cleanup;
        exit(0);
    ' -- "$stop_file" "$max_life_sec" "$out_file" "$err_file" "${PS_BIN:-/bin/ps}" "$@" </dev/null >/dev/null 2>&1 &
}

# B22-47 & B23-34: Bounded verified worker-group cleanup used when a supervisor died without
# writing .quiesced. Establishes ownership of PGID via recorded lstart (or confirms group already
# empty), then tracks process-group liveness (`kill(0, -$wpid)`) SEPARATELY from leader lstart so
# a TERM-sensitive leader leaving a TERM-ignoring child STILL escalates to SIGKILL against `-$wpid`
# and returns nonzero whenever group emptiness or ownership cannot be confirmed!
cleanup_recorded_worker_group() {
    local worker_file="$1"
    [ -f "$worker_file" ] || return 1
    local rec wpid wlstart cur_lstart
    rec=$(cat "$worker_file" 2>/dev/null || true)
    wpid="${rec%%|*}"
    wlstart="${rec#*|}"
    [[ "$wpid" =~ ^[0-9]+$ ]] || return 1
    # Check if group is already empty first:
    if /usr/bin/perl -MPOSIX=:errno_h -e 'my $pg = shift; $! = 0; exit((kill(0, -$pg) > 0 || $! == POSIX::EPERM) ? 1 : 0);' -- "$wpid"; then
        return 0
    fi
    if [ -z "$wlstart" ]; then
        echo "⚠️  Worker group pgid=$wpid is still alive without recorded lstart; ownership unverified (retaining evidence)." >&2
        return 1
    fi
    cur_lstart=$(pid_lstart "$wpid" 400)
    if [ -z "$cur_lstart" ] || [ "$cur_lstart" != "$wlstart" ]; then
        echo "⚠️  Worker group pgid=$wpid is still alive but leader identity did not match recorded lstart; ownership unverified (retaining evidence)." >&2
        return 1
    fi
    # Leader identity verified -> we own process group -$wpid! Send TERM, then check GROUP liveness
    # independently of whether the leader exited on TERM, escalating to SIGKILL on -$wpid if needed!
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:errno_h -e '
        my ($pg) = @ARGV;
        my $alive = sub {
            $! = 0;
            return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
        };
        kill("TERM", -$pg); kill("TERM", $pg);
        my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
        while ($alive->() && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
        if ($alive->()) {
            kill("KILL", -$pg); kill("KILL", $pg);
            my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
            while ($alive->() && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
        }
        exit($alive->() ? 1 : 0);
    ' -- "$wpid"
}

QL_STOP_FILE="$WORK_DIR/ql.stop"
LOG_STOP_FILE="$WORK_DIR/log.stop"
UNRESOLVED_CLEANUP=0

cleanup() {
    local code=$?
    set +e
    # B13-33, B17-08, B23-33, B23-34: Signal supervised helpers via their private stop-file channels
    # FIRST, reap with bounded waits, AND ALWAYS check BOTH ql and log quiescence receipts
    # independently of whether QL_PID / LOG_PID was cleared! Retain $WORK_DIR if any group remains unresolved!
    if [ -n "$QL_PID" ]; then
        : > "$QL_STOP_FILE" 2>/dev/null || true
        wait_bounded "$QL_PID" 15 || true
        if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
            QL_PID=""; QL_LSTART=""
        elif safe_stop_owned "$QL_PID" "$QL_LSTART"; then
            wait_bounded "$QL_PID" 10 || true
            if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
                QL_PID=""; QL_LSTART=""
            else
                UNRESOLVED_CLEANUP=1
                echo "⚠️  qlmanage (pid=$QL_PID) did not exit after trap cleanup." >&2
            fi
        else
            UNRESOLVED_CLEANUP=1
            echo "⚠️  qlmanage (pid=$QL_PID) remains alive with unverified identity; not signaling mismatched PID." >&2
        fi
    fi
    if [ -f "${QL_STOP_FILE}.worker" ] && [ ! -f "${QL_STOP_FILE}.quiesced" ]; then
        if cleanup_recorded_worker_group "${QL_STOP_FILE}.worker"; then
            printf 'quiesced=true\n' > "${QL_STOP_FILE}.quiesced" 2>/dev/null || true
        else
            UNRESOLVED_CLEANUP=1
            echo "⚠️  qlmanage worker group could not be confirmed quiescent (unresolved cleanup); retaining $WORK_DIR." >&2
        fi
    fi
    if [ -n "$LOG_PID" ]; then
        : > "$LOG_STOP_FILE" 2>/dev/null || true
        wait_bounded "$LOG_PID" 15 || true
        if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
            LOG_PID=""; LOG_LSTART=""
        elif safe_stop_owned "$LOG_PID" "$LOG_LSTART"; then
            wait_bounded "$LOG_PID" 10 || true
            if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
                LOG_PID=""; LOG_LSTART=""
            else
                UNRESOLVED_CLEANUP=1
                echo "⚠️  log stream (pid=$LOG_PID) did not exit after trap cleanup." >&2
            fi
        else
            UNRESOLVED_CLEANUP=1
            echo "⚠️  log stream (pid=$LOG_PID) remains alive with unverified identity; not signaling mismatched PID." >&2
        fi
    fi
    if [ -f "${LOG_STOP_FILE}.worker" ] && [ ! -f "${LOG_STOP_FILE}.quiesced" ]; then
        if cleanup_recorded_worker_group "${LOG_STOP_FILE}.worker"; then
            printf 'quiesced=true\n' > "${LOG_STOP_FILE}.quiesced" 2>/dev/null || true
        else
            UNRESOLVED_CLEANUP=1
            echo "⚠️  log stream worker group could not be confirmed quiescent (unresolved cleanup); retaining $WORK_DIR." >&2
        fi
    fi
    if [ "$UNRESOLVED_CLEANUP" -eq 0 ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    if [ "$UNRESOLVED_CLEANUP" -ne 0 ] && [ "$code" -eq 0 ]; then
        exit 125
    fi
}
trap cleanup EXIT

cp "$TARGET_FILE" "$PROBE_FILE"
# Measure the copied PROBE_FILE AFTER copying so truncation verification always matches the exact
# bytes fed to Quick Look even if TARGET_FILE grew concurrently before the copy (B9-51).
PROBE_FILE_SIZE=$(/usr/bin/stat -f '%z' "$PROBE_FILE")
if [ "$PROBE_FILE_SIZE" -le "$EXPECTED_READ_LIMIT" ]; then
    echo "❌ Copied probe file ($PROBE_FILE_SIZE bytes) does not exceed expected readLimit ($EXPECTED_READ_LIMIT bytes); cannot test truncation." >&2
    exit 1
fi

echo "Starting log stream for token $PROBE_TOKEN (timeout=${LOG_TIMEOUT_SEC}s)..."
start_supervised_child "$LOG_STOP_FILE" "$LOG_MAX_LIFE_SEC" "$LOG_FILE" "$LOG_ERR" \
    "$LOG_BIN" stream --predicate "subsystem == \"com.markdownquicklook.app\" AND category == \"MarkdownPreview\" AND eventMessage CONTAINS \"$PROBE_TOKEN\"" --style compact --timeout "$LOG_TIMEOUT_SEC"
LOG_PID=$!
LOG_LSTART=$(pid_lstart_retry "$LOG_PID" 600)

echo "Waiting for log stream to attach..."
sleep 2
if ! kill -0 "$LOG_PID" 2>/dev/null; then
    wait_bounded "$LOG_PID" 5 || true
    LOG_RC="$WAIT_EXIT_CODE"
    LOG_PID=""
    LOG_LSTART=""
    echo "❌ Log stream exited prematurely (rc=$LOG_RC): $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    # B27-26: Never report success (exit 0) when log stream terminates before attachment!
    if [ -z "${LOG_RC:-}" ] || [ "$LOG_RC" -eq 0 ]; then
        exit 1
    fi
    exit "$LOG_RC"
fi

echo "Triggering QuickLook for probe copy $PROBE_FILE (expected readLimit=$EXPECTED_READ_LIMIT)..."
start_supervised_child "$QL_STOP_FILE" "$QL_MAX_LIFE_SEC" "/dev/null" "$QL_ERR" \
    "$QLMANAGE_BIN" -p "$PROBE_FILE"
QL_PID=$!
QL_LSTART=$(pid_lstart_retry "$QL_PID" 600)

echo "Waiting for preview generation..."
# R44 F-21: Poll preview child liveness against a monotonic deadline instead of sleeping blindly
# so an immediate preview exit/failure returns promptly without waiting out the full delay.
PREVIEW_WAIT_DL_MS=$(( $(mono_now_ms) + PREVIEW_WAIT_MS ))
while kill -0 "$QL_PID" 2>/dev/null; do
    _pw_now=$(mono_now_ms)
    if [ "$_pw_now" -ge "$PREVIEW_WAIT_DL_MS" ]; then
        break
    fi
    _pw_rem=$(( PREVIEW_WAIT_DL_MS - _pw_now ))
    if [ "$_pw_rem" -gt 50 ]; then
        _pw_rem=50
    fi
    /usr/bin/perl -MTime::HiRes=sleep -e 'sleep($ARGV[0] / 1000.0)' -- "$_pw_rem"
done

QL_RC=0
QL_FORCED_SUPERVISOR_KILL=0
if kill -0 "$QL_PID" 2>/dev/null; then
    # Stop via supervisor stop-file channel (independent of ps identity availability — B17-08)!
    : > "$QL_STOP_FILE"
    wait_bounded "$QL_PID" 25 || true
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
        if safe_stop_owned "$QL_PID" "$QL_LSTART"; then
            QL_FORCED_SUPERVISOR_KILL=1
            wait_bounded "$QL_PID" 10 || true
        fi
    fi
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
        # B13-33: Keep QL_PID/QL_LSTART intact so EXIT trap can revalidate once more if ps recovers!
        cleanup_recorded_worker_group "${QL_STOP_FILE}.worker" || UNRESOLVED_CLEANUP=1
        echo "❌ qlmanage did not terminate within cleanup deadline; aborting without blocking." >&2
        exit "$([ "$UNRESOLVED_CLEANUP" -ne 0 ] && echo 125 || echo 124)"
    fi
    QL_RC="$WAIT_EXIT_CODE"
    # B22-47 & B26-21: NEVER map forced supervisor death (143/137) to 0 without a verified worker shutdown
    # receipt! Preserve distinct supervisor exit codes (124/125/>128) when failing verification.
    if [ ! -f "${QL_STOP_FILE}.quiesced" ] || [ "$QL_FORCED_SUPERVISOR_KILL" -eq 1 ]; then
        cleanup_recorded_worker_group "${QL_STOP_FILE}.worker" || UNRESOLVED_CLEANUP=1
        echo "❌ qlmanage supervisor terminated without verified worker shutdown receipt (rc=$QL_RC, unresolved cleanup); refusing verification." >&2
        QL_PID=""
        QL_LSTART=""
        exit "$([ "$UNRESOLVED_CLEANUP" -ne 0 ] && echo 125 || { [ "${QL_RC:-0}" -ne 0 ] && echo "$QL_RC" || echo 125; })"
    fi
else
    wait_bounded "$QL_PID" 15 || true
    QL_RC="$WAIT_EXIT_CODE"
    if [ ! -f "${QL_STOP_FILE}.quiesced" ]; then
        cleanup_recorded_worker_group "${QL_STOP_FILE}.worker" || UNRESOLVED_CLEANUP=1
        echo "❌ qlmanage supervisor exited without verified worker shutdown receipt (rc=$QL_RC, unresolved cleanup); refusing verification." >&2
        QL_PID=""
        QL_LSTART=""
        exit "$([ "$UNRESOLVED_CLEANUP" -ne 0 ] && echo 125 || { [ "${QL_RC:-0}" -ne 0 ] && echo "$QL_RC" || echo 125; })"
    fi
fi
QL_PID=""
QL_LSTART=""
if [ "$QL_RC" -ne 0 ]; then
    echo "❌ qlmanage failed (rc=$QL_RC): $(cat "$QL_ERR" 2>/dev/null || true)" >&2
    exit "$QL_RC"
fi

echo "Waiting for log stream to finish..."
wait_bounded "$LOG_PID" "$LOG_WAIT_TICKS" || true
if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
    safe_stop_owned "$LOG_PID" "$LOG_LSTART" || true
    wait_bounded "$LOG_PID" 15 || true
    if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
        LOG_PID=""
        LOG_LSTART=""
    else
        UNRESOLVED_CLEANUP=1
    fi
    # B13-33: Retain LOG_PID/LOG_LSTART when still alive so EXIT trap can revalidate once more!
    echo "❌ Log stream did not exit within bounded deadline: $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit "$([ "$UNRESOLVED_CLEANUP" -ne 0 ] && echo 125 || echo 124)"
fi
LOG_RC="$WAIT_EXIT_CODE"
LOG_PID=""
LOG_LSTART=""
if [ ! -f "${LOG_STOP_FILE}.quiesced" ]; then
    echo "❌ Log stream supervisor terminated without verified worker shutdown receipt (rc=$LOG_RC, unresolved cleanup)." >&2
    exit "$([ "${LOG_RC:-0}" -ne 0 ] && echo "$LOG_RC" || echo 125)"
fi
if [ "$LOG_RC" -ne 0 ]; then
    echo "❌ Log capture failed (rc=$LOG_RC): $(cat "$LOG_ERR" 2>/dev/null || true)" >&2
    exit "$LOG_RC"
fi

echo "--- LOG OUTPUT ---"
cat "$LOG_FILE"

# Require a structured truncation confirmation event from THIS run matching:
# - required timestamp within [RUN_START_EPOCH - 2, now + 60]
# - subsystem/category [com.markdownquicklook.app:MarkdownPreview]
# - exact per-run probe token, valid UUID attempt, exact real readLimit for the file type, and fileSize > readLimit (B7-25).
if ! python3 - "$LOG_FILE" "$PROBE_FILE_SIZE" "$EXPECTED_READ_LIMIT" "$PROBE_TOKEN" "$RUN_START_EPOCH" <<'PY'
from __future__ import annotations

from datetime import datetime
from pathlib import Path
import re
import sys
import time

log_text = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
expected_size = int(sys.argv[2])
expected_limit = int(sys.argv[3])
expected_token = sys.argv[4]
start_epoch = int(sys.argv[5])
now_epoch = int(time.time())

uuid_pat = r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
line_re = re.compile(
    r"^(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})(?:\.\d+)?\s+\S+\s+MarkdownPreview\[\d+:\d+\]\s+"
    r"\[com\.markdownquicklook\.app:MarkdownPreview\]\s+"
    r"FluxQuickLookTruncation\s+token=(" + uuid_pat + r")\s+attempt=(" + uuid_pat + r")\s+"
    r"truncated=(true|false)\s+readLimit=(\d+)\s+fileSize=(\d+)\s*$"
)

saw_valid = False
for raw_line in log_text.splitlines():
    m = line_re.match(raw_line.strip())
    if not m:
        continue
    ts_str, token_str, _attempt_str, truncated_flag, limit_str, size_str = m.groups()
    if token_str.upper() != expected_token.upper():
        continue
    if truncated_flag != "true":
        continue
    read_limit = int(limit_str)
    file_size = int(size_str)
    if read_limit != expected_limit or file_size != expected_size or file_size <= read_limit:
        continue
    try:
        evt_epoch = int(datetime.strptime(ts_str, "%Y-%m-%d %H:%M:%S").timestamp())
    except ValueError:
        continue
    if evt_epoch < start_epoch - 2 or evt_epoch > now_epoch + 60:
        continue
    saw_valid = True
    break

if not saw_valid:
    sys.stderr.write(
        f"❌ Truncation unconfirmed: no timestamped MarkdownPreview FluxQuickLookTruncation event "
        f"matching token={expected_token}, readLimit={expected_limit}, fileSize={expected_size} (> readLimit) "
        f"found in captured logs.\n"
    )
    raise SystemExit(1)
PY
then
    exit 1
fi

echo "✅ Confirmed token-correlated truncation evidence in MarkdownPreview logs."
