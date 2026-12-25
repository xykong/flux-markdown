#!/bin/bash
set -euo pipefail
SRC_ROOT="${FLUX_WEBKIT_SOURCE_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$SRC_ROOT"
PROBE_DIR=$(mktemp -d)
UNRESOLVED_GROUP_MARKER="$PROBE_DIR/.unresolved-group.txt"
cleanup() {
    local code=$?
    # B30-27: Preserve PROBE_DIR and unresolved PGID evidence when a child process group
    # remained alive after TERM/KILL deadlines; clean up normally for drained runs.
    if [ -f "$UNRESOLVED_GROUP_MARKER" ]; then
        printf '⚠️  Preserving WebKit probe directory %s because a child process group remained unresolved (marker: %s, exit=%s).\n' \
            "$PROBE_DIR" "$UNRESOLVED_GROUP_MARKER" "$code" >&2
        return
    fi
    rm -rf "$PROBE_DIR"
}
trap cleanup EXIT

# B22-73: Supervise WebKit integration steps in an owned process group under an independent outer
# monotonic deadline so a wedged rule-store callback or blocked main queue always fails boundedly
# and drains its owned group before removing PROBE_DIR!
OUTER_TIMEOUT="${FLUX_WEBKIT_OUTER_TIMEOUT_SECONDS:-300}"
run_bounded_group() {
    local budget_sec="$1"
    shift
    FLUX_WEBKIT_UNRESOLVED_MARKER="$UNRESOLVED_GROUP_MARKER" \
    FLUX_WEBKIT_PROBE_DIR="$PROBE_DIR" \
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
        my ($budget, @cmd) = @ARGV;
        my $unresolved_marker = $ENV{FLUX_WEBKIT_UNRESOLVED_MARKER} // "";
        my $probe_dir = $ENV{FLUX_WEBKIT_PROBE_DIR} // "";
        die "Invalid timeout: $budget\n" unless defined $budget && $budget =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $budget > 0 && $budget <= 900;
        my $sig_hit = 0;
        $SIG{TERM} = sub { $sig_hit ||= 15; };
        $SIG{INT}  = sub { $sig_hit ||= 2; };
        $SIG{HUP}  = sub { $sig_hit ||= 1; };
        my $dl = clock_gettime(CLOCK_MONOTONIC) + $budget;
        my $cpid = fork();
        die "fork failed: $!\n" unless defined $cpid;
        if ($cpid == 0) {
            POSIX::setpgid(0, 0);
            $SIG{TERM} = "DEFAULT"; $SIG{INT} = "DEFAULT"; $SIG{HUP} = "DEFAULT";
            exec { $cmd[0] } @cmd;
            exit 127;
        }
        POSIX::setpgid($cpid, $cpid);
        my ($reaped, $st, $timed_out, $forced_cleanup) = (0, 0, 0, 0);
        my $group_alive = sub {
            $! = 0;
            return kill(0, -$cpid) > 0 || $! == POSIX::EPERM;
        };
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
            # Brief natural teardown grace before treating surviving descendants as a leak!
            my $nat_dl = clock_gettime(CLOCK_MONOTONIC) + 0.25;
            while ($group_alive->() && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) {
                sleep 0.02;
            }
            if ($group_alive->()) {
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
                if (defined($unresolved_marker) && length($unresolved_marker)) {
                    if (open(my $mf, ">", $unresolved_marker)) {
                        print $mf "status=unresolved-child-group\npgid=$cpid\nprobe_dir=$probe_dir\n";
                        close($mf);
                    }
                }
                warn "FAIL renderer-webkit outer supervisor: unresolved child group pgid=$cpid (preserving $probe_dir)\n";
                exit 125;
            }
        }
        exit(128 + $sig_hit) if $sig_hit;
        if ($timed_out) {
            warn "FAIL renderer-webkit outer deadline exceeded (${budget}s)\n";
            exit 124;
        }
        # B23-39: Treat forced TERM/KILL escalation on surviving descendants after zero-exit leader as failure!
        if ($forced_cleanup) {
            warn "FAIL renderer-webkit outer supervisor: surviving descendant processes required forced cleanup\n";
            exit 125;
        }
        exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
    ' -- "$budget_sec" "$@"
}

COMPILE_TIMEOUT="${FLUX_WEBKIT_COMPILE_TIMEOUT_SECONDS:-120}"
SWIFTC_BIN="${FLUX_SWIFTC_BIN:-swiftc}"

# B24-34: Supervise BOTH swiftc compilation invocations under bounded process-group deadlines
# so a stalled compiler never hangs Issue 64 or CI indefinitely!
run_bounded_group "$COMPILE_TIMEOUT" "$SWIFTC_BIN" Tests/Support/TestWindowPolicy.swift Tests/TestWindowPolicy/main.swift -o "$PROBE_DIR/window-policy"
run_bounded_group 30 "$PROBE_DIR/window-policy"
run_bounded_group "$COMPILE_TIMEOUT" "$SWIFTC_BIN" Tests/Support/TestWindowPolicy.swift Sources/Shared/RendererBundleSchemeHandler.swift Sources/Shared/RendererBridgePolicy.swift Sources/Shared/RendererExportPreparation.swift Sources/Shared/BlockCopyBridge.swift Sources/Shared/DiagramRasterizer.swift Sources/Shared/LocalSchemeHandler.swift Sources/Shared/HTMLEntitiesTable.swift Sources/Shared/MarkdownImageDataCollector.swift Sources/Shared/BoundedFileReader.swift Tests/RendererIntegration/main.swift -o "$PROBE_DIR/probe"
run_bounded_group "$OUTER_TIMEOUT" "$PROBE_DIR/probe" "${1:-$PWD/web-renderer/dist}" "$PROBE_DIR"
