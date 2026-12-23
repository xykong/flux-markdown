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
import json, os, sys
from pathlib import Path

out_path = Path(sys.argv[1])
rec = {
    'complete': False,
    'stage': sys.argv[2],
    'status': sys.argv[3],
    'exitCode': int(sys.argv[4]),
    'timeoutSeconds': float(sys.argv[5]),
    'stdoutLog': sys.argv[6],
    'stderrLog': sys.argv[7],
}
tmp = out_path.with_name(f'{out_path.name}.tmp.{os.getpid()}')
tmp.write_text(json.dumps(rec, sort_keys=True, indent=2) + '\n', encoding='utf-8')
os.replace(tmp, out_path)
PY_INC
}

# run_supervised_stage_rc STAGE_NAME TIMEOUT_SEC STDOUT_PATH STDERR_PATH RUN_DIR [ENV=VAL ...] -- CMD [ARGS...]
# Runs CMD inside an allowlisted clean environment and its own POSIX process group under an
# independent monotonic deadline. Returns:
#   child exit code on clean completion with empty group before deadline
#   124 on timeout (after bounded TERM -> KILL -> reap)
#   125 on unresolved group ownership or forced descendant cleanup after 0-exit leader
# Writes RUN_DIR/incomplete-stage.json on timeout (124) or unresolved ownership (125).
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
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        env_args+=("$1")
        shift
    done
    if [ "${1:-}" = "--" ]; then
        shift
    fi

    local rc=0
    /usr/bin/perl -e '
        use strict;
        use warnings;
        use POSIX qw(:sys_wait_h setpgid WIFEXITED WEXITSTATUS WIFSIGNALED WTERMSIG);
        use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);

        my ($timeout_sec, $stdout_path, $stderr_path, @cmd) = @ARGV;
        my $timeout = $timeout_sec + 0.0;
        $timeout = 0.05 if $timeout < 0.05;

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
            if ($stdout_path ne "-") {
                open(STDOUT, ">", $stdout_path) or do { warn "open stdout failed: $!\n"; POSIX::_exit(126); };
            }
            if ($stderr_path ne "-") {
                open(STDERR, ">", $stderr_path) or do { warn "open stderr failed: $!\n"; POSIX::_exit(126); };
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
        my $status = 0;
        my $timed_out = 0;
        my $forced_cleanup = 0;

        my $poll_leader = sub {
            return 1 if $reaped;
            my $w = waitpid($pid, WNOHANG);
            if ($w == $pid) {
                $status = $?;
                $reaped = 1;
                return 1;
            }
            if ($w == -1) {
                $reaped = 1;
                return 1;
            }
            return 0;
        };
        my $group_alive = sub {
            $! = 0;
            return (kill(0, -$pid) > 0 || $!{EPERM}) ? 1 : 0;
        };

        while (!$sig_hit && !$poll_leader->()) {
            if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
                $timed_out = 1;
                last;
            }
            sleep(0.02);
        }
        if ($reaped && !$sig_hit && !$timed_out && clock_gettime(CLOCK_MONOTONIC) > $dl) {
            $timed_out = 1;
        }
        if ($reaped && !$sig_hit && !$timed_out && $group_alive->()) {
            my $grace = clock_gettime(CLOCK_MONOTONIC) + 0.05;
            while ($group_alive->() && clock_gettime(CLOCK_MONOTONIC) < $grace) {
                sleep(0.01);
            }
            if ($group_alive->()) {
                $forced_cleanup = 1;
            }
        }
        if ($sig_hit || !$reaped || $group_alive->()) {
            $SIG{INT} = "IGNORE"; $SIG{TERM} = "IGNORE"; $SIG{HUP} = "IGNORE";
            kill("TERM", -$pid);
            kill("TERM", $pid) if !$reaped;
            my $term_dl = clock_gettime(CLOCK_MONOTONIC) + 1.5;
            while ((!$poll_leader->() || $group_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $term_dl) {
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
            if (!$reaped || $group_alive->()) {
                exit(125);
            }
        }
        if ($sig_hit) {
            exit(128 + $sig_hit);
        }
        if ($timed_out) {
            exit(124);
        }
        if ($forced_cleanup) {
            exit(125);
        }
        if (WIFEXITED($status)) {
            exit(WEXITSTATUS($status));
        }
        if (WIFSIGNALED($status)) {
            exit(128 + WTERMSIG($status));
        }
        exit(1);
    ' "$timeout_sec" "$stdout_path" "$stderr_path" /usr/bin/env -i "${env_args[@]}" "$@" || rc=$?

    if [ "$rc" -eq 124 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "timed-out" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path"
        printf 'Issue 64 stage %s timed out after %ss\n' "$stage_name" "$timeout_sec" >&2
    elif [ "$rc" -eq 125 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "unresolved-group" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path"
        printf 'Issue 64 stage %s left unresolved or forced-cleanup process group\n' "$stage_name" >&2
    elif [ "$rc" -gt 128 ]; then
        _write_incomplete_stage_record "$run_dir" "$stage_name" "interrupted" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path"
        printf 'Issue 64 stage %s interrupted (rc=%s)\n' "$stage_name" "$rc" >&2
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
        if [ "$rc" -ne 124 ] && [ "$rc" -ne 125 ]; then
            _write_incomplete_stage_record "$run_dir" "$stage_name" "failed" "$rc" "$timeout_sec" "$stdout_path" "$stderr_path"
        fi
        return "$rc"
    fi
    return 0
}
