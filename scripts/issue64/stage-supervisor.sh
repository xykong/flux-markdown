#!/bin/bash
# B23-38: Monotonic process-group supervisor and allowlisted stage environment for Issue 64
# verification stages so a blocked WebKit main queue or hung compiler can never stall validation
# indefinitely or leak orphaned child processes.

# B22-74: Allowlist child environments so ambient FLUX_MATH_PROBE_* / FLUX_WEBKIT_* debug, output,
# fixture, or network overrides NEVER contaminate acceptance stages while preserving explicit window policy!
run_clean_stage_env() {
    local -a clean_args=(
        "PATH=${PATH}"
        "HOME=${HOME}"
        "TMPDIR=${TMPDIR:-/tmp}"
        "USER=${USER:-}"
        "LOGNAME=${LOGNAME:-}"
        "LANG=${LANG:-en_US.UTF-8}"
        "LC_ALL=${LC_ALL:-}"
        "LC_CTYPE=${LC_CTYPE:-}"
        "TERM=${TERM:-xterm-256color}"
    )
    [ -n "${DEVELOPER_DIR:-}" ] && clean_args+=("DEVELOPER_DIR=${DEVELOPER_DIR}")
    [ -n "${SDKROOT:-}" ] && clean_args+=("SDKROOT=${SDKROOT}")
    [ -n "${FLUX_TEST_WINDOW_POLICY:-}" ] && clean_args+=("FLUX_TEST_WINDOW_POLICY=${FLUX_TEST_WINDOW_POLICY}")
    while [ "$#" -gt 0 ] && [[ "$1" == *=* ]]; do
        clean_args+=("$1")
        shift
    done
    env -i "${clean_args[@]}" "$@"
}

_write_incomplete_stage_record() {
    local run_dir="$1"
    local stage_name="$2"
    local status_label="$3"
    local exit_code="$4"
    local timeout_sec="$5"
    local stdout_path="$6"
    local stderr_path="$7"
    [ -n "$run_dir" ] || return 0
    [ -d "$run_dir" ] || return 0
    python3 - "$run_dir/incomplete-stage.json" "$stage_name" "$status_label" "$exit_code" "$timeout_sec" "$stdout_path" "$stderr_path" <<'PY_INC'
import json, math, os, sys, tempfile
from pathlib import Path

out_path = Path(sys.argv[1])
raw_timeout = sys.argv[5]
parsed_timeout = None
try:
    t_val = float(raw_timeout)
    if math.isfinite(t_val) and t_val > 0:
        parsed_timeout = t_val
except ValueError:
    parsed_timeout = None
rec = {
    'complete': False,
    'stage': sys.argv[2],
    'status': sys.argv[3],
    'exitCode': int(sys.argv[4]),
    'timeoutSeconds': parsed_timeout,
    'stdoutLog': sys.argv[6],
    'stderrLog': sys.argv[7],
}
fd, tmp_name = tempfile.mkstemp(prefix=f'.{out_path.name}.', suffix='.tmp', dir=str(out_path.parent))
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as fh:
        fh.write(json.dumps(rec, sort_keys=True, indent=2) + '\n')
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp_name, out_path)
    dfd = os.open(str(out_path.parent), os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)
except BaseException:
    try:
        os.unlink(tmp_name)
    except OSError:
        pass
    raise
PY_INC
}

# run_supervised_stage_rc STAGE_NAME TIMEOUT_SEC STDOUT_PATH STDERR_PATH RUN_DIR [ENV=VAL ...] -- CMD [ARGS...]
# Runs CMD inside an allowlisted clean environment and its own POSIX process group under an
# independent monotonic deadline. Returns:
#   child exit code on clean completion with empty group before deadline
#   2 on invalid/non-finite/out-of-range timeout (before spawning!)
#   124 on timeout (after bounded TERM -> KILL -> reap)
#   125 on unresolved group ownership, irretrievable wait status (ECHILD), or forced descendant cleanup
#   128+sig on cleanly quiesced signal interruption
run_supervised_stage_rc() {
    local stage_name="$1"
    local timeout_sec="$2"
    local stdout_path="$3"
    local stderr_path="$4"
    local run_dir="$5"
    shift 5

    local -a env_args=(
        "PATH=${PATH}"
        "HOME=${HOME}"
        "TMPDIR=${TMPDIR:-/tmp}"
        "USER=${USER:-}"
        "LOGNAME=${LOGNAME:-}"
        "LANG=${LANG:-en_US.UTF-8}"
        "LC_ALL=${LC_ALL:-}"
        "LC_CTYPE=${LC_CTYPE:-}"
        "TERM=${TERM:-xterm-256color}"
    )
    [ -n "${DEVELOPER_DIR:-}" ] && env_args+=("DEVELOPER_DIR=${DEVELOPER_DIR}")
    [ -n "${SDKROOT:-}" ] && env_args+=("SDKROOT=${SDKROOT}")
    [ -n "${FLUX_TEST_WINDOW_POLICY:-}" ] && env_args+=("FLUX_TEST_WINDOW_POLICY=${FLUX_TEST_WINDOW_POLICY}")
    [ -n "${NODE_OPTIONS:-}" ] && env_args+=("NODE_OPTIONS=${NODE_OPTIONS}")
    [ -n "${NPM_CONFIG_CACHE:-}" ] && env_args+=("NPM_CONFIG_CACHE=${NPM_CONFIG_CACHE}")
    [ -n "${CI:-}" ] && env_args+=("CI=${CI}")
    [ -n "${FLUX_STAGE_PS_BIN:-}" ] && env_args+=("FLUX_STAGE_PS_BIN=${FLUX_STAGE_PS_BIN}")
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        env_args+=("$1")
        shift
    done
    if [ "${1:-}" = "--" ]; then
        shift
    fi

    # B25-42: Validate finite positive bounded stage timeout BEFORE spawning any child!
    if ! /usr/bin/perl -e '
        use strict; use warnings;
        my ($raw) = @ARGV;
        exit 2 unless defined($raw) && $raw =~ /\A[0-9]+(?:\.[0-9]+)?\z/;
        my $v = $raw + 0.0;
        my $inf = 9**9**9;
        exit 2 unless $v == $v && $v != $inf && $v != -$inf && $v > 0 && $v <= 86400;
        exit 0;
    ' -- "$timeout_sec"; then
        printf 'Invalid or non-finite Issue 64 stage timeout for %s: %s (expected finite positive number <= 86400)\n' "$stage_name" "$timeout_sec" >&2
        _write_incomplete_stage_record "$run_dir" "$stage_name" "invalid-timeout" 2 "" "$stdout_path" "$stderr_path"
        return 2
    fi

    local rc=0
    local safe_stage_name="${stage_name//[^A-Za-z0-9._-]/_}"
    local extra_pgids_file="$run_dir/.stage-${safe_stage_name}-child-pgids.$$"
    rm -f "$extra_pgids_file"
    FLUX_STAGE_PS_BIN="${FLUX_STAGE_PS_BIN:-/bin/ps}" FLUX_STAGE_CHILD_PGIDS_FILE="$extra_pgids_file" /usr/bin/perl -e '
        use strict;
        use warnings;
        use Cwd qw(abs_path);
        use File::Basename qw(dirname basename);
        use POSIX qw(:sys_wait_h :errno_h setpgid WIFEXITED WEXITSTATUS WIFSIGNALED WTERMSIG);
        use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);

        my ($timeout_sec, $stdout_path, $stderr_path, @cmd) = @ARGV;
        if (!defined($timeout_sec) || $timeout_sec !~ /\A[0-9]+(?:\.[0-9]+)?\z/) {
            warn "Invalid stage timeout: $timeout_sec\n";
            exit(2);
        }
        my $timeout = $timeout_sec + 0.0;
        my $inf = 9**9**9;
        if (!($timeout == $timeout) || $timeout == $inf || $timeout == -$inf || $timeout <= 0 || $timeout > 86400) {
            warn "Out-of-range or non-finite stage timeout: $timeout_sec\n";
            exit(2);
        }
        # B33-35: Honor validated sub-50ms timeouts directly instead of silently lengthening them to 0.05s!

        my $canonical_path = sub {
            my ($p) = @_;
            return "" if !defined($p) || $p eq "-";
            my $dir = dirname($p);
            my $base = basename($p);
            my $rdir = abs_path($dir);
            return defined($rdir) ? "$rdir/$base" : $p;
        };
        my $same_log_path = ($stdout_path ne "-" && $stderr_path ne "-"
            && ($stdout_path eq $stderr_path || $canonical_path->($stdout_path) eq $canonical_path->($stderr_path)));

        # B24-33: Handle INT/TERM/HUP across fork & startup handoff so interrupting the supervisor
        # ALWAYS tears down the child process group with bounded quiescence, and require the
        # explicit startup byte ("1") so pipe EOF on early parent crash never launches the workload!
        my $sig_hit = 0;
        $SIG{INT}  = sub { $sig_hit ||= 2; };
        $SIG{TERM} = sub { $sig_hit ||= 15; };
        $SIG{HUP}  = sub { $sig_hit ||= 1; };

        pipe(my $gate_r, my $gate_w) or die "pipe failed: $!\n";
        my $pid = fork();
        die "fork failed: $!\n" unless defined $pid;
        if ($pid == 0) {
            close($gate_w);
            setpgid(0, 0);
            $SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT"; $SIG{HUP} = "DEFAULT";
            my $go = "";
            my $nread = sysread($gate_r, $go, 1);
            close($gate_r);
            if (!defined($nread) || $nread != 1 || $go ne "1") {
                POSIX::_exit(125);
            }
            # B25-43: When stdout and stderr target the same pathname, open ONCE and dup FD so
            # stderr and stdout share one file offset instead of clobbering each other!
            if ($same_log_path) {
                open(STDOUT, ">", $stdout_path) or do { warn "open shared log failed: $!\n"; POSIX::_exit(126); };
                open(STDERR, ">&STDOUT") or do { warn "dup stderr to stdout failed: $!\n"; POSIX::_exit(126); };
            } else {
                if ($stdout_path ne "-") {
                    open(STDOUT, ">", $stdout_path) or do { warn "open stdout failed: $!\n"; POSIX::_exit(126); };
                }
                if ($stderr_path ne "-") {
                    open(STDERR, ">", $stderr_path) or do { warn "open stderr failed: $!\n"; POSIX::_exit(126); };
                }
            }
            exec { $cmd[0] } @cmd;
            warn "exec $cmd[0] failed: $!\n";
            POSIX::_exit(127);
        }
        close($gate_r);
        setpgid($pid, $pid);
        my $dl = clock_gettime(CLOCK_MONOTONIC) + $timeout;
        if ($sig_hit) {
            close($gate_w);
        } else {
            syswrite($gate_w, "1");
            close($gate_w);
        }

        my $reaped = 0;
        my $reaped_status_valid = 0;
        my $status = 0;
        my $timed_out = 0;
        my $forced_cleanup = 0;

        # B25-45: Retry EINTR on waitpid and track whether a real exit status was obtained so
        # ECHILD / missing wait status NEVER decodes as a successful exit 0!
        my $poll_leader = sub {
            return 1 if $reaped;
            my $w;
            do {
                $! = 0;
                $w = waitpid($pid, WNOHANG);
            } while ($w == -1 && $!{EINTR});
            if ($w == $pid) {
                $status = $?;
                $reaped = 1;
                $reaped_status_valid = 1;
                return 1;
            }
            if ($w == -1) {
                $reaped = 1;
                $reaped_status_valid = 0;
                return 1;
            }
            return 0;
        };
        my $group_alive = sub {
            $! = 0;
            return (kill(0, -$pid) > 0 || $!{EPERM}) ? 1 : 0;
        };

        my $extra_pgid_file = $ENV{FLUX_STAGE_CHILD_PGIDS_FILE} // "";
        my $ps_bin = $ENV{FLUX_STAGE_PS_BIN} || "/bin/ps";
        my $read_pgid_lstart = sub {
            my ($pg) = @_;
            return undef unless defined($pg) && $pg =~ /\A[1-9][0-9]*\z/;
            pipe(my $pr, my $pw) or return undef;
            my $pp = fork();
            if (!defined $pp) { close($pr); close($pw); return undef; }
            if ($pp == 0) {
                close($pr);
                setpgid(0, 0);
                open(STDOUT, ">&", $pw) or exit 127;
                open(STDERR, ">", "/dev/null");
                exec { $ps_bin } ($ps_bin, "-p", $pg, "-o", "lstart=");
                exit 127;
            }
            close($pw);
            setpgid($pp, $pp);
            my $pdl = clock_gettime(CLOCK_MONOTONIC) + 0.4;
            my ($preaped, $peof, $pout, $pst) = (0, 0, "", 1 << 8);
            while ((!$preaped || !$peof) && clock_gettime(CLOCK_MONOTONIC) < $pdl) {
                if (!$peof) {
                    my $rin = "";
                    vec($rin, fileno($pr), 1) = 1;
                    if (select($rin, undef, undef, 0.02) > 0) {
                        my $buf = "";
                        my $n = sysread($pr, $buf, 256);
                        if (!defined($n) || $n == 0) { $peof = 1; }
                        else { $pout .= $buf if length($pout) < 512; }
                    }
                } else {
                    sleep(0.01);
                }
                if (!$preaped) {
                    my $wp = waitpid($pp, WNOHANG);
                    if ($wp == $pp) { $pst = $?; $preaped = 1; }
                    elsif ($wp < 0) { $preaped = 1; }
                }
            }
            close($pr);
            if (!$preaped || !$peof || kill(0, -$pp) > 0) {
                kill("KILL", -$pp);
                kill("KILL", $pp) if !$preaped;
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.2;
                while (!$preaped && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    my $wp = waitpid($pp, WNOHANG);
                    if ($wp == $pp || $wp < 0) { $preaped = 1; last; }
                    sleep(0.01);
                }
                return undef;
            }
            return undef if $pst != 0;
            $pout =~ s/\s+/ /g;
            $pout =~ s/^ //;
            $pout =~ s/ $//;
            return length($pout) ? $pout : undef;
        };
        my $read_extra_pgids = sub {
            my @res;
            return @res unless length($extra_pgid_file) && -f $extra_pgid_file && !-l $extra_pgid_file;
            if (open(my $efh, "<", $extra_pgid_file)) {
                while (my $ln = <$efh>) {
                    chomp $ln;
                    next unless $ln =~ /^([1-9][0-9]*)\|(.*)$/;
                    my ($epg, $elstart) = ($1 + 0, $2);
                    $elstart =~ s/\s+/ /g;
                    $elstart =~ s/^ //;
                    $elstart =~ s/ $//;
                    next if $epg == $pid;
                    push @res, [$epg, $elstart];
                }
                close($efh);
            }
            return @res;
        };
        my $pgid_alive = sub {
            my ($pg) = @_;
            $! = 0;
            return (kill(0, -$pg) > 0 || $!{EPERM}) ? 1 : 0;
        };
        # B28-50: Verify recorded non-empty leader `lstart` immediately before EVERY signal so a
        # reused PGID or blank identity is NEVER signaled and instead reported unresolved (125)!
        my $verify_extra_owner = sub {
            my ($epg, $elstart) = @_;
            return "dead" unless $pgid_alive->($epg);
            return "unverified" unless defined($elstart) && length($elstart);
            my $cur = $read_pgid_lstart->($epg);
            return (defined($cur) && $cur eq $elstart) ? "verified" : "unverified";
        };
        my $extra_groups_alive = sub {
            for my $rec ($read_extra_pgids->()) {
                return 1 if $pgid_alive->($rec->[0]);
            }
            return 0;
        };
        my $quiesce_extra_groups = sub {
            my @extras = $read_extra_pgids->();
            return 1 unless @extras;
            my $unresolved = 0;
            my @verified_for_term;
            for my $rec (@extras) {
                my ($epg, $elstart) = @$rec;
                my $st = $verify_extra_owner->($epg, $elstart);
                next if $st eq "dead";
                if ($st ne "verified") {
                    $unresolved = 1;
                    next;
                }
                kill("TERM", -$epg);
                push @verified_for_term, $rec;
            }
            if (@verified_for_term) {
                my $et_dl = clock_gettime(CLOCK_MONOTONIC) + 0.6;
                while (clock_gettime(CLOCK_MONOTONIC) < $et_dl) {
                    last unless grep { $pgid_alive->($_->[0]) } @verified_for_term;
                    sleep(0.02);
                }
            }
            my @verified_for_kill;
            for my $rec (@extras) {
                my ($epg, $elstart) = @$rec;
                my $st = $verify_extra_owner->($epg, $elstart);
                next if $st eq "dead";
                if ($st ne "verified") {
                    $unresolved = 1;
                    next;
                }
                kill("KILL", -$epg);
                push @verified_for_kill, $rec;
            }
            if (@verified_for_kill) {
                my $ek_dl = clock_gettime(CLOCK_MONOTONIC) + 2.0;
                while (clock_gettime(CLOCK_MONOTONIC) < $ek_dl) {
                    last unless grep { $pgid_alive->($_->[0]) } @verified_for_kill;
                    sleep(0.02);
                }
                for my $rec (@verified_for_kill) {
                    $unresolved = 1 if $pgid_alive->($rec->[0]);
                }
            }
            return $unresolved ? 0 : 1;
        };

        while (!$sig_hit && !$poll_leader->()) {
            my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
            if ($rem <= 0) {
                $timed_out = 1;
                last;
            }
            sleep($rem < 0.02 ? $rem : 0.02);
        }
        if ($reaped && !$sig_hit && !$timed_out && clock_gettime(CLOCK_MONOTONIC) > $dl) {
            $timed_out = 1;
        }
        if ($reaped && !$sig_hit && !$timed_out && ($group_alive->() || $extra_groups_alive->())) {
            # B31-21: Cap natural descendant drain strictly at the remaining stage budget and
            # recheck expiry after natural exit so late completions fail with 124!
            my $grace = clock_gettime(CLOCK_MONOTONIC) + 0.05;
            $grace = $dl if $dl < $grace;
            while (($group_alive->() || $extra_groups_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $grace) {
                my $rem = $grace - clock_gettime(CLOCK_MONOTONIC);
                last if $rem <= 0;
                sleep($rem < 0.01 ? $rem : 0.01);
            }
            my $after_drain = clock_gettime(CLOCK_MONOTONIC);
            if ($after_drain > $dl || (($group_alive->() || $extra_groups_alive->()) && $after_drain >= $dl)) {
                $timed_out = 1;
            } elsif ($group_alive->() || $extra_groups_alive->()) {
                $forced_cleanup = 1;
            }
        }
        if ($sig_hit || !$reaped || $group_alive->() || $extra_groups_alive->()) {
            $SIG{INT} = "IGNORE"; $SIG{TERM} = "IGNORE"; $SIG{HUP} = "IGNORE";
            kill("TERM", -$pid);
            kill("TERM", $pid) if !$reaped;
            my $term_dl = clock_gettime(CLOCK_MONOTONIC) + 1.5;
            while ((!$poll_leader->() || $group_alive->() || $extra_groups_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $term_dl) {
                sleep(0.02);
            }
            if (!$reaped || $group_alive->()) {
                kill("KILL", -$pid);
                kill("KILL", $pid) if !$reaped;
                my $kill_dl = clock_gettime(CLOCK_MONOTONIC) + 2.0;
                while ((!$poll_leader->() || $group_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $kill_dl) {
                    sleep(0.02);
                }
            }
            # B27-35: Always verify and tear down any registered nested child process groups
            # (e.g. HTTP math probe sessions) even if the outer child had to be SIGKILLed!
            my $extras_ok = $quiesce_extra_groups->();
            if (!$reaped || $group_alive->() || !$extras_ok) {
                exit(125);
            }
        }
        unlink($extra_pgid_file) if length($extra_pgid_file) && -f $extra_pgid_file && !-l $extra_pgid_file;
        if ($sig_hit) {
            exit(128 + $sig_hit);
        }
        if ($timed_out) {
            exit(124);
        }
        # B32-28: Keep distinct exit 123 for confirmed-drained forced cleanup vs 125 for unresolved/lost status!
        if (!$reaped_status_valid) {
            exit(125);
        }
        if ($forced_cleanup) {
            exit(123);
        }
        if (WIFEXITED($status)) {
            exit(WEXITSTATUS($status));
        }
        if (WIFSIGNALED($status)) {
            exit(128 + WTERMSIG($status));
        }
        exit(1);
    ' "$timeout_sec" "$stdout_path" "$stderr_path" /usr/bin/env -i "FLUX_STAGE_CHILD_PGIDS_FILE=$extra_pgids_file" "${env_args[@]}" "$@" || rc=$?

    local evidence_rc=0
    if [ "$rc" -eq 124 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "timed-out" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path" || evidence_rc=$?
        printf 'Issue 64 stage %s timed out after %ss\n' "$stage_name" "$timeout_sec" >&2
    elif [ "$rc" -eq 123 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "forced-cleanup" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path" || evidence_rc=$?
        printf 'Issue 64 stage %s required forced cleanup of surviving descendants (drained cleanly)\n' "$stage_name" >&2
    elif [ "$rc" -eq 125 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "unresolved-group" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path" || evidence_rc=$?
        printf 'Issue 64 stage %s left unresolved process group or lost wait status\n' "$stage_name" >&2
    elif [ "$rc" -gt 128 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "interrupted" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path" || evidence_rc=$?
        printf 'Issue 64 stage %s interrupted (rc=%s)\n' "$stage_name" "$rc" >&2
    fi
    if [ "$evidence_rc" -ne 0 ]; then
        printf 'Issue 64 stage %s unresolved evidence durability failure (rc=%s, evidence_rc=%s); preserving run directory %s\n' \
            "$stage_name" "$rc" "$evidence_rc" "$run_dir" >&2
        return 125
    fi
    return "$rc"
}

run_supervised_stage() {
    local stage_name="$1"
    local timeout_sec="$2"
    local stdout_path="$3"
    local stderr_path="$4"
    local run_dir="$5"
    shift 5
    local rc=0
    run_supervised_stage_rc "$stage_name" "$timeout_sec" "$stdout_path" "$stderr_path" "$run_dir" "$@" || rc=$?
    if [ "$rc" -ne 0 ]; then
        # B25-44 & B32-28: Preserve `forced-cleanup` (123), `timed-out` (124), `unresolved-group` (125),
        # `interrupted` (>128), and `invalid-timeout` without overwriting them as `failed`!
        if [ "$rc" -ne 123 ] && [ "$rc" -ne 124 ] && [ "$rc" -ne 125 ] && [ "$rc" -le 128 ] && [ ! -f "$run_dir/incomplete-stage.json" ]; then
            if ! _write_incomplete_stage_record "$run_dir" "$stage_name" "failed" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path"; then
                printf 'Issue 64 stage %s unresolved evidence durability failure (rc=%s); preserving run directory %s\n' \
                    "$stage_name" "$rc" "$run_dir" >&2
                return 125
            fi
        fi
        return "$rc"
    fi
    return 0
}
