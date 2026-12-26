#!/bin/bash
set -euo pipefail
SRC_ROOT="${FLUX_WEBKIT_SOURCE_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$SRC_ROOT"
PROBE_DIR=$(mktemp -d)
UNRESOLVED_GROUP_MARKER="$PROBE_DIR/.unresolved-group.txt"
UNRESOLVED_GROUP_DETECTED=0
cleanup() {
    local code=$?
    # B30-27 & B31-41: Preserve PROBE_DIR whenever a child process group remained unresolved
    # (detected via marker file OR independent shell exit state if marker creation failed).
    if [ -f "$UNRESOLVED_GROUP_MARKER" ]; then
        printf '⚠️  Preserving WebKit probe directory %s because a child process group remained unresolved (marker: %s, exit=%s).\n' \
            "$PROBE_DIR" "$UNRESOLVED_GROUP_MARKER" "$code" >&2
        return
    fi
    if [ "${UNRESOLVED_GROUP_DETECTED:-0}" -eq 1 ]; then
        printf '⚠️  Preserving WebKit probe directory %s because a child process group remained unresolved (marker unavailable, exit=%s).\n' \
            "$PROBE_DIR" "$code" >&2
        return
    fi
    rm -rf "$PROBE_DIR"
}
trap cleanup EXIT

# B22-73: Supervise WebKit integration steps in an owned process group under an independent outer
# monotonic deadline so a wedged rule-store callback or blocked main queue always fails boundedly
# and drains its owned group before removing PROBE_DIR!
OUTER_TIMEOUT="${FLUX_WEBKIT_OUTER_TIMEOUT_SECONDS:-300}"
RUN_BOUNDED_SEQ=0
run_bounded_group() {
    local budget_sec="$1"
    shift
    RUN_BOUNDED_SEQ=$((RUN_BOUNDED_SEQ + 1))
    local done_marker="$PROBE_DIR/.supervisor-done-$$-${RUN_BOUNDED_SEQ}"
    rm -f "$done_marker"
    local rc=0
    FLUX_WEBKIT_UNRESOLVED_MARKER="$UNRESOLVED_GROUP_MARKER" \
    FLUX_WEBKIT_SUPERVISOR_DONE_MARKER="$done_marker" \
    FLUX_WEBKIT_PROBE_DIR="$PROBE_DIR" \
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -MFcntl=:flock -e '
        use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
        my ($budget, @cmd) = @ARGV;
        my $unresolved_marker = $ENV{FLUX_WEBKIT_UNRESOLVED_MARKER} // "";
        my $done_marker = $ENV{FLUX_WEBKIT_SUPERVISOR_DONE_MARKER} // "";
        my $probe_dir = $ENV{FLUX_WEBKIT_PROBE_DIR} // "";
        my $extra_pgid_file = $ENV{FLUX_STAGE_CHILD_PGIDS_FILE} // "";
        die "Invalid timeout: $budget\n" unless defined $budget && $budget =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $budget > 0 && $budget <= 900;
        my $sig_hit = 0;
        $SIG{TERM} = sub { $sig_hit ||= 15; };
        $SIG{INT}  = sub { $sig_hit ||= 2; };
        $SIG{HUP}  = sub { $sig_hit ||= 1; };
        my $dl = clock_gettime(CLOCK_MONOTONIC) + $budget;

        # B32-23: Gate nested child execution on recording `pgid|lstart` with the outer stage
        # supervisor (`FLUX_STAGE_CHILD_PGIDS_FILE`) so SIGKILLing this inner supervisor can never
        # orphan the compiler or probe without the outer supervisor knowing its exact group identity!
        pipe(my $gate_r, my $gate_w) or die "pipe failed: $!\n";
        my $cpid = fork();
        die "fork failed: $!\n" unless defined $cpid;
        if ($cpid == 0) {
            close($gate_w);
            POSIX::setpgid(0, 0);
            $SIG{TERM} = "DEFAULT"; $SIG{INT} = "DEFAULT"; $SIG{HUP} = "DEFAULT";
            my $gbuf = "";
            my $nr = POSIX::read(fileno($gate_r), $gbuf, 1);
            close($gate_r);
            exit(126) if !defined($nr) || $nr != 1 || $gbuf ne "G";
            exec { $cmd[0] } @cmd;
            exit 127;
        }
        close($gate_r);
        POSIX::setpgid($cpid, $cpid);

        my $read_lstart = sub {
            my ($p, $cap_dl) = @_;
            return undef if $sig_hit || clock_gettime(CLOCK_MONOTONIC) >= $cap_dl;
            pipe(my $pr, my $pw) or return undef;
            my $ps_pid = fork();
            if (!defined $ps_pid) { close($pr); close($pw); return undef; }
            if ($ps_pid == 0) {
                close($pr);
                POSIX::setpgid(0, 0);
                $SIG{TERM} = "DEFAULT"; $SIG{INT} = "DEFAULT"; $SIG{HUP} = "DEFAULT";
                open(STDOUT, ">&", $pw) or exit 127;
                open(STDERR, ">", "/dev/null");
                close($pw);
                exec "/bin/ps", "-o", "lstart=", "-p", "$p";
                exit 127;
            }
            close($pw);
            POSIX::setpgid($ps_pid, $ps_pid);
            my $flags = fcntl($pr, F_GETFL, 0);
            fcntl($pr, F_SETFL, $flags | O_NONBLOCK) if defined $flags;
            my ($out, $ps_reaped, $aborted) = ("", 0, 0);
            while (1) {
                my $buf = "";
                while (1) {
                    my $nr = sysread($pr, $buf, 4096);
                    last if !defined($nr) || $nr == 0;
                    $out .= $buf if length($out) < 4096;
                }
                my $w = waitpid($ps_pid, WNOHANG);
                if ($w == $ps_pid || $w < 0) { $ps_reaped = 1; last; }
                if ($sig_hit || clock_gettime(CLOCK_MONOTONIC) >= $cap_dl) { $aborted = 1; last; }
                my $rem = $cap_dl - clock_gettime(CLOCK_MONOTONIC);
                last if $rem <= 0;
                sleep($rem < 0.02 ? $rem : 0.02);
            }
            if (!$ps_reaped) {
                kill("KILL", -$ps_pid); kill("KILL", $ps_pid);
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.5;
                while (clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    my $w = waitpid($ps_pid, WNOHANG);
                    if ($w == $ps_pid || $w < 0) { $ps_reaped = 1; last; }
                    sleep 0.02;
                }
            } else {
                my $buf = "";
                while (my $nr = sysread($pr, $buf, 4096)) { $out .= $buf if length($out) < 4096; }
            }
            close($pr);
            return undef if $aborted || $sig_hit || clock_gettime(CLOCK_MONOTONIC) >= $cap_dl;
            $out =~ s/\s+/ /g; $out =~ s/^ //; $out =~ s/ $//;
            return length($out) ? $out : undef;
        };
        my $flock_bounded = sub {
            my ($fh, $cap_dl, $honor_sig) = @_;
            while (1) {
                return 0 if ($honor_sig && $sig_hit) || clock_gettime(CLOCK_MONOTONIC) >= $cap_dl;
                if (flock($fh, LOCK_EX | LOCK_NB)) {
                    if (($honor_sig && $sig_hit) || clock_gettime(CLOCK_MONOTONIC) >= $cap_dl) {
                        flock($fh, LOCK_UN);
                        return 0;
                    }
                    return 1;
                }
                my $rem = $cap_dl - clock_gettime(CLOCK_MONOTONIC);
                return 0 if $rem <= 0;
                sleep($rem < 0.02 ? $rem : 0.02);
            }
        };
        my $registered_line = "";
        my $register_extra_pgid = sub {
            return 1 unless length($extra_pgid_file);
            return 0 if $sig_hit || clock_gettime(CLOCK_MONOTONIC) >= $dl;
            my $ls = $read_lstart->($cpid, $dl);
            return 0 unless defined($ls) && length($ls);
            $registered_line = "$cpid|$ls";
            return 0 if -l $extra_pgid_file;
            open(my $efh, ">>", $extra_pgid_file) or return 0;
            if (!$flock_bounded->($efh, $dl, 1)) {
                close($efh);
                return 0;
            }
            if ($sig_hit || clock_gettime(CLOCK_MONOTONIC) >= $dl) {
                flock($efh, LOCK_UN);
                close($efh);
                return 0;
            }
            my $pok = print $efh "$registered_line\n";
            $efh->flush();
            my $sok = defined($efh->sync());
            flock($efh, LOCK_UN);
            my $cok = close($efh);
            return ($pok && $sok && $cok) ? 1 : 0;
        };
        my $unregister_extra_pgid = sub {
            return unless length($extra_pgid_file) && length($registered_line);
            return if -l $extra_pgid_file || !-f $extra_pgid_file;
            if (open(my $efh, "+<", $extra_pgid_file)) {
                my $unreg_dl = clock_gettime(CLOCK_MONOTONIC) + 2.0;
                if ($flock_bounded->($efh, $unreg_dl, 0)) {
                    my @kept;
                    while (my $ln = <$efh>) {
                        chomp $ln;
                        next if $ln eq $registered_line;
                        push @kept, $ln if length($ln);
                    }
                    seek($efh, 0, 0);
                    truncate($efh, 0);
                    for my $k (@kept) { print $efh "$k\n"; }
                    $efh->flush();
                    $efh->sync();
                    flock($efh, LOCK_UN);
                }
                close($efh);
            }
        };

        my $group_alive = sub {
            $! = 0;
            return kill(0, -$cpid) > 0 || $! == POSIX::EPERM;
        };
        my $write_done_marker = sub {
            return 1 unless length($done_marker);
            my $ok = 0;
            if (open(my $df, ">", $done_marker)) {
                my $p_ok = print $df "quiesced\n";
                my $c_ok = close($df);
                if ($p_ok && $c_ok) {
                    $ok = 1;
                } else {
                    unlink($done_marker);
                }
            }
            return $ok;
        };
        my $write_unresolved = sub {
            my ($reason) = @_;
            if (length($unresolved_marker) && open(my $mf, ">", $unresolved_marker)) {
                print $mf "pgid=$cpid reason=$reason probe_dir=$probe_dir\n";
                close($mf);
            }
        };
        my $abort_before_gate = sub {
            my ($reason, $exit_code) = @_;
            close($gate_w);
            kill("KILL", -$cpid); kill("KILL", $cpid);
            my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
            my $rr = 0;
            while (clock_gettime(CLOCK_MONOTONIC) < $kd) {
                my $w = waitpid($cpid, WNOHANG);
                $rr = 1 if ($w == $cpid || $w < 0);
                last if $rr && !$group_alive->();
                sleep 0.02;
            }
            if ($rr && !$group_alive->()) {
                $unregister_extra_pgid->();
                $write_done_marker->();
                warn "FAIL renderer-webkit outer supervisor: aborted before opening child gate ($reason)\n";
                exit $exit_code;
            }
            $write_unresolved->($reason);
            warn "FAIL renderer-webkit outer supervisor: child pgid=$cpid unresolved during pre-gate abort ($reason)\n";
            exit 125;
        };

        if (!$register_extra_pgid->()) {
            if ($sig_hit) {
                $abort_before_gate->("signal-$sig_hit-during-register", 128 + $sig_hit);
            } elsif (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
                $abort_before_gate->("deadline-during-register", 124);
            } else {
                $abort_before_gate->("register-failed", 125);
            }
        }
        # B34-11: Recheck deadline and cancellation immediately BEFORE opening the child execution gate!
        if ($sig_hit) {
            $abort_before_gate->("signal-$sig_hit-before-gate", 128 + $sig_hit);
        }
        if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
            $abort_before_gate->("deadline-before-gate", 124);
        }
        my $nw = POSIX::write(fileno($gate_w), "G", 1);
        close($gate_w);
        if (!defined($nw) || $nw != 1) {
            kill("KILL", -$cpid); kill("KILL", $cpid);
            my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
            my $rr = 0;
            while (clock_gettime(CLOCK_MONOTONIC) < $kd) {
                my $w = waitpid($cpid, WNOHANG);
                $rr = 1 if ($w == $cpid || $w < 0);
                last if $rr && !$group_alive->();
                sleep 0.02;
            }
            if ($rr && !$group_alive->()) {
                $unregister_extra_pgid->();
                $write_done_marker->();
            }
            exit 125;
        }

        my ($reaped, $st, $timed_out, $forced_cleanup) = (0, 0, 0, 0);
        while (!$reaped) {
            my $wp = waitpid($cpid, WNOHANG);
            if ($wp == $cpid) {
                $st = $?;
                $reaped = 1;
                # B23-39: Recheck absolute deadline when observing leader completion!
                $timed_out = 1 if clock_gettime(CLOCK_MONOTONIC) > $dl;
                last;
            }
            if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
            last if $sig_hit;
            my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
            if ($rem <= 0) { $timed_out = 1; last; }
            sleep($rem < 0.05 ? $rem : 0.05);
        }
        if ($reaped && !$sig_hit && !$timed_out && $group_alive->()) {
            # B31-21: Cap natural teardown strictly at the remaining outer command budget
            # and recheck expiry after natural group exit!
            my $nat_dl = clock_gettime(CLOCK_MONOTONIC) + 0.25;
            $nat_dl = $dl if $dl < $nat_dl;
            while ($group_alive->() && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) {
                my $rem = $nat_dl - clock_gettime(CLOCK_MONOTONIC);
                last if $rem <= 0;
                sleep($rem < 0.02 ? $rem : 0.02);
            }
            my $after_nat = clock_gettime(CLOCK_MONOTONIC);
            if ($after_nat > $dl || ($group_alive->() && $after_nat >= $dl)) {
                $timed_out = 1;
            } elsif ($group_alive->()) {
                $forced_cleanup = 1;
            }
        }
        if (!$reaped || $group_alive->()) {
            $SIG{TERM} = "IGNORE"; $SIG{INT} = "IGNORE"; $SIG{HUP} = "IGNORE";
            if (!$reaped || $group_alive->()) {
                kill("TERM", -$cpid); kill("TERM", $cpid) if !$reaped;
                my $td = clock_gettime(CLOCK_MONOTONIC) + 1.0;
                while ((!$reaped || $group_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $td) {
                    if (!$reaped) { my $w = waitpid($cpid, WNOHANG); if ($w == $cpid || $w < 0) { $st = $?; $reaped = 1; } }
                    last if $reaped && !$group_alive->();
                    sleep 0.02;
                }
            }
            if (!$reaped || $group_alive->()) {
                kill("KILL", -$cpid); kill("KILL", $cpid) if !$reaped;
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
                while ((!$reaped || $group_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    if (!$reaped) { my $w = waitpid($cpid, WNOHANG); if ($w == $cpid || $w < 0) { $st = $?; $reaped = 1; } }
                    last if $reaped && !$group_alive->();
                    sleep 0.02;
                }
            }
            if (!$reaped || $group_alive->()) {
                my $marker_ok = 0;
                if (defined($unresolved_marker) && length($unresolved_marker)) {
                    if (open(my $mf, ">", $unresolved_marker)) {
                        my $p_ok = print $mf "status=unresolved-child-group\npgid=$cpid\nprobe_dir=$probe_dir\n";
                        my $c_ok = close($mf);
                        if ($p_ok && $c_ok) {
                            $marker_ok = 1;
                        } else {
                            unlink($unresolved_marker);
                        }
                    }
                }
                if ($marker_ok) {
                    warn "FAIL renderer-webkit outer supervisor: unresolved child group pgid=$cpid (preserving $probe_dir; marker=$unresolved_marker)\n";
                } else {
                    warn "FAIL renderer-webkit outer supervisor: unresolved child group pgid=$cpid (preserving $probe_dir; failed to write marker=$unresolved_marker)\n";
                }
                exit 125;
            }
        }
        # Confirmed quiescent: unregister extra PGID and require a verified completion receipt (B33-21)!
        $unregister_extra_pgid->();
        if (!$write_done_marker->()) {
            warn "FAIL renderer-webkit outer supervisor: failed to write quiescence marker $done_marker\n";
            exit 125;
        }
        exit(128 + $sig_hit) if $sig_hit;
        if ($timed_out) {
            warn "FAIL renderer-webkit outer deadline exceeded (${budget}s)\n";
            exit 124;
        }
        # B23-39, B31-41 & B32-28: Preserve distinct exit 123 for confirmed-drained forced cleanup!
        if ($forced_cleanup) {
            warn "FAIL renderer-webkit outer supervisor: surviving descendant processes required forced cleanup\n";
            exit 123;
        }
        exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
    ' -- "$budget_sec" "$@" || rc=$?
    if [ "$rc" -eq 125 ]; then
        UNRESOLVED_GROUP_DETECTED=1
        rm -f "$done_marker"
        return 125
    fi
    # B32-23 & B33-21: Require an existing quiescence marker with exact expected content; if missing
    # or invalid (even when the child exited 0!), preserve PROBE_DIR and fail nonzero (125)!
    local marker_content=""
    if [ -f "$done_marker" ] && [ ! -L "$done_marker" ]; then
        marker_content=$(cat "$done_marker" 2>/dev/null || true)
    fi
    if [ "$marker_content" != "quiesced" ]; then
        UNRESOLVED_GROUP_DETECTED=1
        rm -f "$done_marker" 2>/dev/null || true
        printf 'FAIL renderer-webkit outer supervisor: missing or invalid quiescence marker %s (rc=%s); preserving %s\n' "$done_marker" "$rc" "$PROBE_DIR" >&2
        if [ "$rc" -eq 0 ]; then
            return 125
        fi
        return "$rc"
    fi
    rm -f "$done_marker"
    # B32-28: Return 123 directly (distinct from unresolved 125!) for confirmed-drained forced cleanup!
    return "$rc"
}

COMPILE_TIMEOUT="${FLUX_WEBKIT_COMPILE_TIMEOUT_SECONDS:-120}"
SWIFTC_BIN="${FLUX_SWIFTC_BIN:-swiftc}"

# B24-34: Supervise BOTH swiftc compilation invocations under bounded process-group deadlines
# so a stalled compiler never hangs Issue 64 or CI indefinitely!
run_bounded_group "$COMPILE_TIMEOUT" "$SWIFTC_BIN" Tests/Support/TestWindowPolicy.swift Tests/TestWindowPolicy/main.swift -o "$PROBE_DIR/window-policy"
run_bounded_group 30 "$PROBE_DIR/window-policy"
run_bounded_group "$COMPILE_TIMEOUT" "$SWIFTC_BIN" Tests/Support/TestWindowPolicy.swift Sources/Shared/RendererBundleSchemeHandler.swift Sources/Shared/RendererBridgePolicy.swift Sources/Shared/RendererExportPreparation.swift Sources/Shared/BlockCopyBridge.swift Sources/Shared/DiagramRasterizer.swift Sources/Shared/LocalSchemeHandler.swift Sources/Shared/HTMLEntitiesTable.swift Sources/Shared/MarkdownImageDataCollector.swift Sources/Shared/BoundedFileReader.swift Tests/RendererIntegration/main.swift -o "$PROBE_DIR/probe"
run_bounded_group "$OUTER_TIMEOUT" "$PROBE_DIR/probe" "${1:-$PWD/web-renderer/dist}" "$PROBE_DIR"
