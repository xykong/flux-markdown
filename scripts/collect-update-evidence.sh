#!/bin/bash
# Read-only, local-only Sparkle investigation. Never uploads diagnostics.
set -eu
umask 077
if [ "${1:-}" = "--live" ]; then
  shift
  exec /bin/bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/diagnose-update.sh" "$@"
fi
if [ "${1:-}" = "--help" ]; then
  cat <<'HELP'
Usage: bash scripts/collect-update-evidence.sh [APP_PATH] [OUTPUT_PARENT]
       bash scripts/collect-update-evidence.sh --live [--duration 180] [--app APP_PATH] [--output DIR]
For ONE new reproduction, prefer --live: observation starts before the attempt and
creates an allowlisted shareable.zip, with raw evidence kept separate locally.
Run immediately after ONE failed in-app update, before reinstalling or clearing caches.
Defaults: /Applications/FluxMarkdown.app and the current directory.
Creates a private, uniquely named directory; reads the last 10 minutes of logs.
Does not change the app, settings, quarantine, caches, or signing, and does not upload.
Raw logs may contain private paths, URLs and other apps' Sparkle activity.
Review/redact locally before sharing. No sudo required; denied checks are recorded.
HELP
  exit 0
fi
if [ "$#" -gt 2 ]; then
  echo 'Too many arguments. Use --help.' >&2
  exit 2
fi
app_path=${1:-/Applications/FluxMarkdown.app}
output_parent=${2:-.}
if [ ! -f "$app_path/Contents/Info.plist" ]; then
  echo 'Application Info.plist not found; supply an installed FluxMarkdown.app.' >&2
  exit 2
fi
if [ ! -d "$output_parent" ]; then
  echo 'Output parent must be an existing directory.' >&2
  exit 2
fi
output_dir=$(mktemp -d "$output_parent/flux-update-evidence.XXXXXX")
# B17-07: Bound every diagnostic probe with an independent monotonic deadline and output byte cap
# under a child process-group supervisor, recording timeout and truncation separately so a hung or
# runaway system tool never stalls evidence collection or fills disk!
cmd_timeout_sec="${FLUX_EVIDENCE_CMD_TIMEOUT_SEC:-30}"
max_output_bytes="${FLUX_EVIDENCE_MAX_OUTPUT_BYTES:-4194304}"
date_bin="${FLUX_DATE_BIN:-/bin/date}"
sw_vers_bin="${FLUX_SW_VERS_BIN:-/usr/bin/sw_vers}"
uname_bin="${FLUX_UNAME_BIN:-/usr/bin/uname}"
plistbuddy_bin="${FLUX_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
codesign_bin="${FLUX_CODESIGN_BIN:-/usr/bin/codesign}"
ls_bin="${FLUX_LS_BIN:-/bin/ls}"
xattr_bin="${FLUX_XATTR_BIN:-/usr/bin/xattr}"
pgrep_bin="${FLUX_PGREP_BIN:-/usr/bin/pgrep}"
log_bin="${FLUX_LOG_BIN:-/usr/bin/log}"

capture() {
  local label=$1
  shift
  local out_file="$output_dir/$label.txt"
  local meta_file="$output_dir/.$label.meta"
  local status=0 timed_out=false truncated=false
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
    my ($timeout_raw, $max_bytes_raw, $out_file, $meta_file, @cmd) = @ARGV;
    my $timeout = (defined $timeout_raw && $timeout_raw =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout_raw > 0) ? ($timeout_raw + 0) : 30.0;
    $timeout = 120.0 if $timeout > 120.0;
    my $max_bytes = (defined $max_bytes_raw && $max_bytes_raw =~ /^\d+$/ && $max_bytes_raw > 0) ? int($max_bytes_raw) : 4194304;

    open(my $ofh, ">:raw", $out_file) or exit 1;
    pipe(my $r, my $w) or exit 1;
    my $cpid = fork();
    exit 1 unless defined $cpid;
    if ($cpid == 0) {
      close($r);
      close($ofh);
      POSIX::setpgid(0, 0);
      open(STDIN, "<", "/dev/null");
      open(STDOUT, ">&", $w) or exit 127;
      open(STDERR, ">&", $w) or exit 127;
      exec { $cmd[0] } @cmd;
      exit 127;
    }
    close($w);
    POSIX::setpgid($cpid, $cpid);
    my $fl = fcntl($r, F_GETFL, 0);
    fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;

    my $dl = clock_gettime(CLOCK_MONOTONIC) + $timeout;
    my ($written, $truncated, $timed_out, $eof, $reaped, $st) = (0, 0, 0, 0, 0, 0);
    while (!$reaped || !$eof) {
      my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
      if ($rem <= 0) {
        $timed_out = 1;
        last;
      }
      if (!$eof) {
        my $rin = "";
        vec($rin, fileno($r), 1) = 1;
        my $sl = $rem < 0.05 ? $rem : 0.05;
        if (select($rin, undef, undef, $sl) > 0) {
          my $buf = "";
          my $n = sysread($r, $buf, 8192);
          if (!defined $n) {
            if ($! != EAGAIN && $! != EINTR) { $eof = 1; }
          } elsif ($n == 0) {
            $eof = 1;
          } else {
            my $room = $max_bytes - $written;
            if ($room > 0) {
              my $take = $n <= $room ? $n : $room;
              print $ofh substr($buf, 0, $take);
              $written += $take;
            }
            if ($n > $room) {
              $truncated = 1;
              last;
            }
          }
        }
      } else {
        my $sl = $rem < 0.02 ? $rem : 0.02;
        sleep($sl) if $sl > 0;
      }
      if (!$reaped) {
        my $wp = waitpid($cpid, WNOHANG);
        if ($wp == $cpid) { $st = $?; $reaped = 1; }
        elsif ($wp < 0) { $st = 1 << 8; $reaped = 1; }
      }
    }
    close($r);
    if (!$reaped || kill(0, -$cpid)) {
      kill("TERM", -$cpid); kill("TERM", $cpid);
      my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
      while (!$reaped && clock_gettime(CLOCK_MONOTONIC) < $td) {
        my $wp = waitpid($cpid, WNOHANG);
        if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; last; }
        sleep 0.02;
      }
      if (!$reaped || kill(0, -$cpid)) {
        kill("KILL", -$cpid); kill("KILL", $cpid);
        my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
        while (!$reaped && clock_gettime(CLOCK_MONOTONIC) < $kd) {
          my $wp = waitpid($cpid, WNOHANG);
          if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; last; }
          sleep 0.02;
        }
      }
    }
    close($ofh);
    my $exit_code = $timed_out ? 124 : ($truncated ? 141 : (($st & 127) ? (128 + ($st & 127)) : ($st >> 8)));
    if (open(my $mf, ">", $meta_file)) {
      printf $mf "%d %s %s\n", $exit_code, ($timed_out ? "true" : "false"), ($truncated ? "true" : "false");
      close($mf);
    }
    exit 0;
  ' -- "$cmd_timeout_sec" "$max_output_bytes" "$out_file" "$meta_file" "$@" || status=$?
  if [ -f "$meta_file" ]; then
    read -r status timed_out truncated < "$meta_file" || true
    rm -f "$meta_file" || true
  fi
  printf '%s exit=%s timedOut=%s truncated=%s\n' "$label" "$status" "$timed_out" "$truncated" >> "$output_dir/checks.txt"
}
cat > "$output_dir/README.txt" <<'NOTE'
LOCAL RAW EVIDENCE — NOT READY TO UPLOAD
No files have been sent. Review/redact paths, URLs and unrelated app activity before sharing.
The log window is the 10 minutes preceding collection, not proof of one incident.
Record the failure time/timezone, source/target versions and visible error separately.
Nonzero checks can mean denied access or missing optional components, not a root cause.
No cache deletion, quarantine removal, re-signing, settings changes or installation performed.
Crash reports are not copied automatically: inspect DiagnosticReports locally if needed.
NOTE
capture time "$date_bin" -u '+%Y-%m-%dT%H:%M:%SZ'
capture system "$sw_vers_bin"
capture architecture "$uname_bin" -m
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion SUFeedURL SUPublicEDKey SUEnableInstallerLauncherService SUEnableInstallerConnectionService SUVerifyUpdateBeforeExtraction; do
  capture "app-$key" "$plistbuddy_bin" -c "Print :$key" "$app_path/Contents/Info.plist"
done
capture bundle-verification "$codesign_bin" --verify --deep --strict --verbose=4 "$app_path"
capture app-attributes "$ls_bin" -ldeO@ "$app_path"
capture quarantine "$xattr_bin" -p com.apple.quarantine "$app_path"
framework="$app_path/Contents/Frameworks/Sparkle.framework"
capture sparkle-version "$plistbuddy_bin" -c 'Print :CFBundleShortVersionString' "$framework/Resources/Info.plist"
paths=("$app_path" "$framework" "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework/Versions/B/XPCServices/Installer.xpc" "$framework/Versions/B/XPCServices/Downloader.xpc")
i=0
for component in "${paths[@]}"; do
  capture "component-$i-signature" "$codesign_bin" -dvvv -r- "$component"
  capture "component-$i-entitlements" "$codesign_bin" -d --entitlements :- "$component"
  i=$((i + 1))
done
capture processes "$pgrep_bin" -fl 'FluxMarkdown|Autoupdate|org.sparkle-project|/Updater.app/'
# Include narrowly filtered system rejection messages alongside Sparkle lifecycle logs.
predicate='subsystem == "org.sparkle-project.Sparkle" OR process == "Autoupdate" OR process == "Updater" OR process == "FluxMarkdown" OR ((process == "amfid" OR process == "syspolicyd" OR process == "launchd" OR process == "taskgated-helper" OR process == "sandboxd") AND (eventMessage CONTAINS[c] "FluxMarkdown" OR eventMessage CONTAINS[c] "com.xykong.Markdown" OR eventMessage CONTAINS[c] "org.sparkle-project" OR eventMessage CONTAINS[c] "Autoupdate"))'
capture update-log "$log_bin" show --last 10m --style compact --info --debug --predicate "$predicate"
printf 'Evidence saved locally: %s\nReview README.txt and checks.txt before sharing.\n' "$output_dir"
