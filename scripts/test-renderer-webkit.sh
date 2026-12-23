#!/bin/bash
set -euo pipefail
SRC_ROOT="${FLUX_WEBKIT_SOURCE_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$SRC_ROOT"
PROBE_DIR=$(mktemp -d)
trap 'rm -rf "$PROBE_DIR"' EXIT

# B22-73: Supervise WebKit integration steps in an owned process group under an independent outer
# monotonic deadline so a wedged rule-store callback or blocked main queue always fails boundedly
# and drains its owned group before removing PROBE_DIR!
OUTER_TIMEOUT="${FLUX_WEBKIT_OUTER_TIMEOUT_SECONDS:-300}"
run_bounded_group() {
    local budget_sec="$1"
    shift
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
        my ($budget, @cmd) = @ARGV;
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
        my ($reaped, $st, $timed_out) = (0, 0, 0);
        while (!$reaped) {
            my $wp = waitpid($cpid, WNOHANG);
            if ($wp == $cpid) { $st = $?; $reaped = 1; last; }
            if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
            last if $sig_hit;
            my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
            if ($rem <= 0) { $timed_out = 1; last; }
            sleep($rem < 0.05 ? $rem : 0.05);
        }
        if (!$reaped || kill(0, -$cpid)) {
            $SIG{TERM} = "IGNORE"; $SIG{INT} = "IGNORE"; $SIG{HUP} = "IGNORE";
            if (!$reaped || kill(0, -$cpid)) {
                kill("TERM", -$cpid); kill("TERM", $cpid) if !$reaped;
                my $td = clock_gettime(CLOCK_MONOTONIC) + 1.0;
                while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
                    if (!$reaped) { my $w = waitpid($cpid, WNOHANG); if ($w == $cpid || $w < 0) { $st = $?; $reaped = 1; } }
                    last if $reaped && !kill(0, -$cpid);
                    sleep 0.02;
                }
            }
            if (!$reaped || kill(0, -$cpid)) {
                kill("KILL", -$cpid); kill("KILL", $cpid) if !$reaped;
                my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
                while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
                    if (!$reaped) { my $w = waitpid($cpid, WNOHANG); if ($w == $cpid || $w < 0) { $st = $?; $reaped = 1; } }
                    last if $reaped && !kill(0, -$cpid);
                    sleep 0.02;
                }
            }
            if (!$reaped || kill(0, -$cpid)) {
                warn "FAIL renderer-webkit outer supervisor: unresolved child group\n";
                exit 125;
            }
        }
        exit(128 + $sig_hit) if $sig_hit;
        if ($timed_out) {
            warn "FAIL renderer-webkit outer deadline exceeded (${budget}s)\n";
            exit 124;
        }
        exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
    ' -- "$budget_sec" "$@"
}

swiftc Tests/Support/TestWindowPolicy.swift Tests/TestWindowPolicy/main.swift -o "$PROBE_DIR/window-policy"
run_bounded_group 30 "$PROBE_DIR/window-policy"
swiftc Tests/Support/TestWindowPolicy.swift Sources/Shared/RendererBundleSchemeHandler.swift Sources/Shared/RendererBridgePolicy.swift Sources/Shared/RendererExportPreparation.swift Sources/Shared/BlockCopyBridge.swift Sources/Shared/DiagramRasterizer.swift Sources/Shared/LocalSchemeHandler.swift Sources/Shared/HTMLEntitiesTable.swift Sources/Shared/MarkdownImageDataCollector.swift Sources/Shared/BoundedFileReader.swift Tests/RendererIntegration/main.swift -o "$PROBE_DIR/probe"
run_bounded_group "$OUTER_TIMEOUT" "$PROBE_DIR/probe" "${1:-$PWD/web-renderer/dist}" "$PROBE_DIR"
