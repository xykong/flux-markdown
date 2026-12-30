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
# B35-22: Preserve trailing line feeds with a sentinel when physically resolving BOTH
# app_path and output_parent, and verify both requested-to-resolved identities match!
app_path_orig="$app_path"
output_parent_orig="$output_parent"
app_path_sent=$(cd -P -- "$app_path" && pwd -P && printf 'x') || { echo 'Cannot physically resolve application directory.' >&2; exit 2; }
app_path="${app_path_sent%$'\nx'}"
output_parent_sent=$(cd -P -- "$output_parent" && pwd -P && printf 'x') || { echo 'Cannot physically resolve output directory.' >&2; exit 2; }
output_parent="${output_parent_sent%$'\nx'}"
/usr/bin/perl -MFile::Basename=dirname -e '
  my ($app_orig, $app_real, $out_orig, $out_real) = @ARGV;
  my @orig_st = stat($app_orig) or die "Cannot stat application path: $app_orig\n";
  my @app_st = stat($app_real) or die "Cannot stat resolved application path: $app_real\n";
  if ("$orig_st[0]:$orig_st[1]" ne "$app_st[0]:$app_st[1]") {
    die "Resolved application path ($app_real) does not match requested application ($app_orig).\n";
  }
  my @out_orig_st = stat($out_orig) or die "Cannot stat output directory: $out_orig\n";
  my @out_real_st = stat($out_real) or die "Cannot stat resolved output directory: $out_real\n";
  if ("$out_orig_st[0]:$out_orig_st[1]" ne "$out_real_st[0]:$out_real_st[1]") {
    die "Resolved output directory ($out_real) does not match requested output directory ($out_orig).\n";
  }
  my $app_id = "$app_st[0]:$app_st[1]";
  my $probe = $out_real;
  while (1) {
    if (my @pst = stat($probe)) {
      if ("$pst[0]:$pst[1]" eq $app_id) {
        die "Refusing output directory inside the inspected application bundle ($out_real). Choose a separate writable folder.\n";
      }
    }
    my ($al, $pl) = (lc($app_real), lc($probe));
    if ($pl eq $al || index($pl, "$al/") == 0) {
      die "Refusing output directory inside the inspected application bundle ($out_real). Choose a separate writable folder.\n";
    }
    my $par = dirname($probe);
    last if $par eq $probe;
    $probe = $par;
  }
' -- "$app_path_orig" "$app_path" "$output_parent_orig" "$output_parent" || exit 2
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

COLLECTOR_HAD_ERROR=0
COLLECTOR_HAD_COMMIT_ERROR=0
COLLECTOR_HAD_INCOMPLETE=0

ACTIVE_CAPTURE_PID=""
ACTIVE_CAPTURE_LABEL=""
ACTIVE_CAPTURE_LAUNCHING=0
DEFERRED_SIGNAL=""
on_collector_signal() {
  local sig="$1"
  # B20-17: If a signal hits between spawning the background Perl supervisor and assigning its PID,
  # defer exit until ACTIVE_CAPTURE_PID is captured so we always forward the signal and wait!
  if [ "${ACTIVE_CAPTURE_LAUNCHING:-0}" = "1" ] && [ -z "${ACTIVE_CAPTURE_PID:-}" ]; then
    if [ -z "${DEFERRED_SIGNAL:-}" ]; then
      DEFERRED_SIGNAL="$sig"
    fi
    return 0
  fi
  trap '' HUP INT TERM
  local wait_rc=0
  if [ -n "${ACTIVE_CAPTURE_PID:-}" ]; then
    kill "-$sig" "$ACTIVE_CAPTURE_PID" 2>/dev/null || true
    wait "$ACTIVE_CAPTURE_PID" 2>/dev/null || wait_rc=$?
  fi
  # R61 B-F13: Preserve unresolved process-group cleanup status (125) and record `unresolvedGroup=true`
  # instead of discarding the supervisor wait status behind the ordinary signal exit code!
  if [ "$wait_rc" -eq 125 ]; then
    COLLECTOR_HAD_ERROR=1
    if [ -n "${ACTIVE_CAPTURE_LABEL:-}" ] && [ -n "${output_dir:-}" ] && [ -d "${output_dir:-}" ]; then
      printf '%s exit=125 timedOut=false truncated=false unresolvedGroup=true collectorError=true\n' "$ACTIVE_CAPTURE_LABEL" >> "$output_dir/checks.txt"
    fi
    exit 125
  fi
  exit $((128 + sig))
}
trap 'on_collector_signal 1' HUP
trap 'on_collector_signal 2' INT
trap 'on_collector_signal 15' TERM

capture() {
  local label=$1
  shift
  local out_file="$output_dir/$label.txt"
  local meta_file="$output_dir/.$label.meta"
  local perl_rc=0 status=1 timed_out=false truncated=false io_err=false collector_error=false
  # B18-22, B19-19 & B20-17: Check every sysread/print/close($ofh) and metadata write return value;
  # defer HUP/INT/TERM across BOTH the shell launch-to-PID window AND Perl fork so interrupting
  # evidence collection NEVER orphans the supervisor or diagnostic probe!
  DEFERRED_SIGNAL=""
  ACTIVE_CAPTURE_LABEL="$label"
  ACTIVE_CAPTURE_LAUNCHING=1
  FLUX_EVIDENCE_LABEL="$label" /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
    my ($timeout_raw, $max_bytes_raw, $out_file, $meta_file, @cmd) = @ARGV;
    my $timeout = (defined $timeout_raw && $timeout_raw =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout_raw > 0) ? ($timeout_raw + 0) : 30.0;
    $timeout = 120.0 if $timeout > 120.0;
    my $max_bytes = (defined $max_bytes_raw && $max_bytes_raw =~ /^\d+$/ && $max_bytes_raw > 0) ? int($max_bytes_raw) : 4194304;

    my %sig_num = (HUP => 1, INT => 2, TERM => 15);
    my $got_sig = 0;
    for my $sn (keys %sig_num) {
      $SIG{$sn} = sub { $got_sig = $sig_num{$sn} unless $got_sig; };
    }

    open(my $ofh, ">:raw", $out_file) or exit 97;
    pipe(my $r, my $w) or exit 97;
    my $cpid = fork();
    exit 97 unless defined $cpid;
    if ($cpid == 0) {
      for my $sn (keys %sig_num) { $SIG{$sn} = "DEFAULT"; }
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
    my ($written, $truncated, $timed_out, $eof, $reaped, $st, $io_err) = (0, 0, 0, 0, 0, 0, 0);
    while (!$reaped || !$eof) {
      last if $got_sig;
      my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
      if ($rem <= 0) {
        $timed_out = 1;
        last;
      }
      if (!$eof) {
        my $rin = "";
        vec($rin, fileno($r), 1) = 1;
        my $sl = $rem < 0.05 ? $rem : 0.05;
        my $sel = select($rin, undef, undef, $sl);
        last if $got_sig;
        if ($sel > 0) {
          my $buf = "";
          my $n = sysread($r, $buf, 8192);
          if (!defined $n) {
            if ($! != EAGAIN && $! != EINTR) {
              $io_err = 1;
              last;
            }
          } elsif ($n == 0) {
            $eof = 1;
          } else {
            my $room = $max_bytes - $written;
            if ($room > 0) {
              my $take = $n <= $room ? $n : $room;
              my $ok = print $ofh substr($buf, 0, $take);
              if (!$ok) {
                $io_err = 1;
                last;
              }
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
        last if $got_sig;
      }
      if (!$reaped) {
        my $wp = waitpid($cpid, WNOHANG);
        if ($wp == $cpid) { $st = $?; $reaped = 1; }
        elsif ($wp < 0) { $st = 1 << 8; $reaped = 1; }
      }
      if ($reaped && $eof && !$got_sig && clock_gettime(CLOCK_MONOTONIC) > $dl) {
        $timed_out = 1;
        last;
      }
    }
    if (!$got_sig && !$timed_out && !$truncated && !$io_err && clock_gettime(CLOCK_MONOTONIC) > $dl) {
      $timed_out = 1;
    }
    close($r);
    my $unresolved_group = 0;
    my $forced_group_cleanup = 0;
    {
      local @SIG{qw(HUP INT TERM)} = ("IGNORE", "IGNORE", "IGNORE");
      my $group_alive = sub {
        $! = 0;
        my $r = kill(0, -$cpid);
        return ($r > 0 || $! == POSIX::EPERM) ? 1 : 0;
      };
      if ($reaped && !$got_sig && !$timed_out && !$truncated && $group_alive->()) {
        my $now_nat = clock_gettime(CLOCK_MONOTONIC);
        my $rem_nat = $dl - $now_nat;
        if ($rem_nat > 0) {
          my $nat_dl = $now_nat + ($rem_nat < 0.05 ? $rem_nat : 0.05);
          while ($group_alive->() && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) {
            sleep 0.01;
          }
        }
        if (clock_gettime(CLOCK_MONOTONIC) > $dl) {
          $timed_out = 1;
        }
      }
      if (!$reaped || $group_alive->()) {
        # B32-21: Record forced process-group termination independently from unresolved ownership
        # and leader exit status so a leader exiting 0 with a lingering descendant is never logged
        # as a clean exit!
        $forced_group_cleanup = 1 if !$got_sig;
        kill("TERM", -$cpid); kill("TERM", $cpid);
        my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
        while ((!$reaped || $group_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $td) {
          if (!$reaped) {
            my $wp = waitpid($cpid, WNOHANG);
            if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
          }
          last if $reaped && !$group_alive->();
          sleep 0.02;
        }
        if (!$reaped || $group_alive->()) {
          kill("KILL", -$cpid); kill("KILL", $cpid);
          my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
          while ((!$reaped || $group_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
            if (!$reaped) {
              my $wp = waitpid($cpid, WNOHANG);
              if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
            }
            last if $reaped && !$group_alive->();
            sleep 0.02;
          }
        }
      }
      # B22-45: Explicitly check final leader reaping AND process-group quiescence after cleanup!
      $unresolved_group = (!$reaped || $group_alive->()) ? 1 : 0;
    }
    if ($got_sig) {
      close($ofh);
      unlink($meta_file);
      exit($unresolved_group ? 125 : (128 + $got_sig));
    }
    if (!close($ofh)) {
      $io_err = 1;
    }
    my $lbl = $ENV{FLUX_EVIDENCE_LABEL} // "";
    if ($lbl ne "" && ($ENV{FLUX_TEST_INJECT_EVIDENCE_CLOSE_FAIL_LABEL} // "") eq $lbl) {
      $io_err = 1;
    }
    if ($lbl ne "" && ($ENV{FLUX_TEST_INJECT_EVIDENCE_META_FAIL_LABEL} // "") eq $lbl) {
      exit 98;
    }
    my $exit_code = $unresolved_group ? 125 : ($timed_out ? 124 : ($truncated ? 141 : (($st & 127) ? (128 + ($st & 127)) : ($st >> 8))));
    my $mf;
    if (!open($mf, ">", $meta_file)) {
      exit 98;
    }
    if (!(printf $mf "%d %s %s %s %s %s\n", $exit_code, ($timed_out ? "true" : "false"), ($truncated ? "true" : "false"), ($io_err ? "true" : "false"), ($unresolved_group ? "true" : "false"), ($forced_group_cleanup ? "true" : "false"))) {
      close($mf);
      unlink($meta_file);
      exit 98;
    }
    if (!close($mf)) {
      unlink($meta_file);
      exit 98;
    }
    exit($unresolved_group ? 125 : ($io_err ? 97 : 0));
  ' -- "$cmd_timeout_sec" "$max_output_bytes" "$out_file" "$meta_file" "$@" &
  local launched_pid=$!
  if [ -n "${FLUX_TEST_COLLECT_BEFORE_PID_READY_FILE:-}" ] && [ "${FLUX_TEST_COLLECT_BEFORE_PID_LABEL:-$label}" = "$label" ]; then
    printf '%s\n' "$$" > "$FLUX_TEST_COLLECT_BEFORE_PID_READY_FILE"
    local _bw_i=0
    while [ "$_bw_i" -lt 250 ] && [ -z "${DEFERRED_SIGNAL:-}" ]; do
      if [ -n "${FLUX_TEST_COLLECT_BEFORE_PID_RELEASE_FILE:-}" ] && [ -e "$FLUX_TEST_COLLECT_BEFORE_PID_RELEASE_FILE" ]; then
        break
      fi
      /bin/sleep 0.02 &
      local _sw_pid=$!
      wait "$_sw_pid" 2>/dev/null || true
      _bw_i=$((_bw_i + 1))
    done
  fi
  ACTIVE_CAPTURE_PID="$launched_pid"
  ACTIVE_CAPTURE_LAUNCHING=0
  if [ -n "${DEFERRED_SIGNAL:-}" ]; then
    local _dsig="$DEFERRED_SIGNAL"
    DEFERRED_SIGNAL=""
    on_collector_signal "$_dsig"
  fi
  wait "$ACTIVE_CAPTURE_PID" || perl_rc=$?
  ACTIVE_CAPTURE_PID=""
  ACTIVE_CAPTURE_LABEL=""
  if [ "$perl_rc" -ge 128 ] && [ "$perl_rc" -le 159 ]; then
    exit "$perl_rc"
  fi
  local meta_parsed=false unresolved_group=false forced_cleanup=false
  if [ -f "$meta_file" ]; then
    local raw_st="" raw_to="" raw_tr="" raw_io="" raw_ug="" raw_fc=""
    if read -r raw_st raw_to raw_tr raw_io raw_ug raw_fc < "$meta_file"; then
      if [[ "$raw_st" =~ ^[0-9]+$ ]] && [[ "$raw_to" =~ ^(true|false)$ ]] && [[ "$raw_tr" =~ ^(true|false)$ ]] && [[ "$raw_io" =~ ^(true|false)$ ]] && [[ "$raw_ug" =~ ^(true|false)$ ]] && [[ "$raw_fc" =~ ^(true|false)$ ]]; then
        status="$raw_st"
        timed_out="$raw_to"
        truncated="$raw_tr"
        io_err="$raw_io"
        unresolved_group="$raw_ug"
        forced_cleanup="$raw_fc"
        meta_parsed=true
      fi
    fi
    rm -f "$meta_file" || true
  fi
  local fc_suffix=""
  if [ "$forced_cleanup" = true ]; then
    fc_suffix=" forcedCleanup=true"
  fi
  if [ "$unresolved_group" = true ] || [ "$perl_rc" -eq 125 ]; then
    collector_error=true
    COLLECTOR_HAD_ERROR=1
    COLLECTOR_HAD_COMMIT_ERROR=1
    status=125
    printf '%s exit=%s timedOut=%s truncated=%s%s unresolvedGroup=true collectorError=true\n' "$label" "$status" "$timed_out" "$truncated" "$fc_suffix" >> "$output_dir/checks.txt"
  elif [ "$perl_rc" -ne 0 ] || [ "$meta_parsed" != true ] || [ "$io_err" = true ]; then
    collector_error=true
    COLLECTOR_HAD_ERROR=1
    COLLECTOR_HAD_COMMIT_ERROR=1
    if [ "$meta_parsed" != true ]; then
      status="${perl_rc:-98}"
      [ "$status" -eq 0 ] && status=98
    elif [ "$status" -eq 0 ]; then
      status="${perl_rc:-97}"
      [ "$status" -eq 0 ] && status=97
    fi
    printf '%s exit=%s timedOut=%s truncated=%s%s collectorError=true\n' "$label" "$status" "$timed_out" "$truncated" "$fc_suffix" >> "$output_dir/checks.txt"
  elif [ "$forced_cleanup" = true ] && [ "$timed_out" = false ] && [ "$truncated" = false ]; then
    # B32-21 & R62 B-F25: Surviving same-group child had to be terminated after leader exit; flag
    # probe as incomplete separately from output/metadata commit failures!
    COLLECTOR_HAD_ERROR=1
    COLLECTOR_HAD_INCOMPLETE=1
    printf '%s exit=%s timedOut=%s truncated=%s forcedCleanup=true incomplete=true\n' "$label" "$status" "$timed_out" "$truncated" >> "$output_dir/checks.txt"
  else
    printf '%s exit=%s timedOut=%s truncated=%s%s\n' "$label" "$status" "$timed_out" "$truncated" "$fc_suffix" >> "$output_dir/checks.txt"
  fi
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
if [ "$COLLECTOR_HAD_ERROR" -ne 0 ]; then
  if [ "$COLLECTOR_HAD_COMMIT_ERROR" -ne 0 ] && [ "$COLLECTOR_HAD_INCOMPLETE" -ne 0 ]; then
    printf '❌ One or more evidence checks failed to commit output or metadata (collectorError=true) and other checks required forced cleanup (forcedCleanup=true incomplete=true); inspect %s/checks.txt.\n' "$output_dir" >&2
  elif [ "$COLLECTOR_HAD_COMMIT_ERROR" -ne 0 ]; then
    printf '❌ One or more evidence checks failed to commit output or metadata (collectorError=true); inspect %s/checks.txt.\n' "$output_dir" >&2
  else
    printf '❌ One or more evidence checks were incomplete after forced descendant cleanup (forcedCleanup=true incomplete=true); inspect %s/checks.txt.\n' "$output_dir" >&2
  fi
  exit 1
fi
