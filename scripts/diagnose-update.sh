#!/bin/bash
# Standalone, stock-macOS collector. No install, upload, sudo, or service wake-up.
set -u
umask 077
export LC_ALL=C
VERSION=1
FLUX_SUMMARIZE_AWK='
  BEGIN {
    allowed = ENVIRON["FLUX_DIAG_ALLOWED"]
    app = ENVIRON["FLUX_DIAG_APP"]
    print "format=1\noutcome=unconfirmed\nattribution=process-name candidates; correlate with private PID/job evidence"
  }
  function has_delimited_path(text, target,    pos, tlen, before, after, rest) {
    if (target == "") return 0
    tlen = length(target)
    rest = text
    while ((pos = index(rest, target)) > 0) {
      before = (pos > 1) ? substr(rest, pos - 1, 1) : ""
      after = substr(rest, pos + tlen, 1)
      if ((before == "" || before ~ /[[:space:]"'"'"'(=:,\[{]/) &&
          (after == "" || after == "/" || after ~ /[[:space:]"'"'"')=:,\]};]/)) {
        return 1
      }
      rest = substr(rest, pos + 1)
    }
    return 0
  }
  function has_delimited_job(text, prefix,    pos, plen, before, tail, rest) {
    plen = length(prefix)
    rest = text
    while ((pos = index(rest, prefix)) > 0) {
      before = (pos > 1) ? substr(rest, pos - 1, 1) : ""
      tail = substr(rest, pos + plen)
      if ((before == "" || before == "/" || before ~ /[[:space:]"'"'"'(=:,\[{]/) &&
          tail ~ /^(updater|progress)($|[[:space:]"'"'"')=:,\]};\/])/) {
        return 1
      }
      rest = substr(rest, pos + 1)
    }
    return 0
  }
  {
    if ($1 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ || $2 !~ /^[0-9:.]+$/) { unknown++; next }
    sender_tok = ""
    if ($3 ~ /^[A-Za-z]{1,2}$/ && $4 ~ /^(Autoupdate|Updater|FluxMarkdown|launchd|amfid|syspolicyd|sandboxd|taskgated-helper)\[[0-9]+:[0-9a-fA-Fx]+\]$/) {
      sender_tok = $4
    } else if ($3 ~ /^(Autoupdate|Updater|FluxMarkdown|launchd|amfid|syspolicyd|sandboxd|taskgated-helper)\[[0-9]+:[0-9a-fA-Fx]+\]$/) {
      sender_tok = $3
    }
    if (sender_tok == "") { unknown++; next }
    sender_name = sender_tok; sub(/\[.*/, "", sender_name)
    sender_pid = sender_tok; sub(/^[^\[]*\[/, "", sender_pid); sub(/:.*/, "", sender_pid)
    # Live exports require a PID observed at the expected executable/job, or an
    # explicit delimited app job/bundle identifier. Standalone replay remains candidate evidence.
    if (allowed != "") {
      pid_ok = ((sender_name == "Autoupdate" || sender_name == "Updater" || sender_name == "FluxMarkdown") && index(allowed, "," sender_pid ",") > 0)
      job_ok = has_delimited_job($0, "com.xykong.Markdown-sparkle-")
      app_ok = (app != "" && has_delimited_path($0, app))
      if (!pid_ok && !job_ok && !app_ok) { unknown++; next }
    }
    if (sender_name == "launchd") launch++
    if (sender_name == "Updater") agent++
    category=""
    if (index($0,"OK: EdDSA signature is correct")) category="archiveSignatureAccepted"
    if (index($0,"Code signature of the new version doesn")) category="identityMismatchWarning"
    if (index($0,"Timeout: agent connection was never initiated")) category="agentConnectionTimeout"
    if (index($0,"Timeout: installation data was never received")) category="installationDataTimeout"
    if (index($0,"Agent Invalidating without having the chance to reply to installer")) category="agentInvalidated"
    if (index($0,"pending spawn, domain in on-demand-only mode:") && has_delimited_job($0,"com.xykong.Markdown-sparkle-")) category="onDemandPending"
    if (index($0,"No space left on device")) category="diskFullObservation"
    if (index($0,"Permission denied") || index($0,"Operation not permitted")) category="permissionDeniedObservation"
    if (index($0,"EdDSA signature is invalid") || index($0,"EdDSA signature verification failed")) category="archiveSignatureRejectedObservation"
    if (category != "") {
      counts[category]++
      if (shown++ < 200) print $1 "T" $2 " category=" category
    } else unknown++
  }
  END { print "launchdRecords=" launch+0; print "updaterRecords=" agent+0; print "unclassifiedRecords=" unknown+0
    print "eventTruncation=" (shown>200 ? "yes" : "no")
    print "absenceDoesNotProveNonexistence=true"
  }'
summarize() {
  # B28-34: Parse sender & PID strictly from the compact log prefix (never greedy across message
  # text), pass literal app path & allowlist via ENVIRON (preventing awk -v backslash expansion),
  # and require delimited job/bundle matches so `.backup` suffixes never pass substring checks!
  FLUX_DIAG_ALLOWED="${2:-}" FLUX_DIAG_APP="${3:-}" "${FLUX_AWK_BIN:-/usr/bin/awk}" "$FLUX_SUMMARIZE_AWK" "$1"
}
if [ "${1:-}" = --summarize ]; then
  [ "$#" = 2 ] && [ -f "$2" ] || exit 2
  summarize "$2"
  exit
fi
duration=180
app=/Applications/FluxMarkdown.app
parent=.
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help) cat <<'HELP'
Usage: bash diagnose-update.sh [--duration 180] [--app /Applications/FluxMarkdown.app] [--output DIR]
Starts live observation BEFORE you attempt ONE normal in-app update.
Automatically finishes after 1–900 seconds; Ctrl+C finishes early and keeps partial evidence.
No sudo, third-party runtime, upload, service wake-up or app changes.
Only share the generated shareable.zip. Raw evidence stays in a private raw/ directory
and may contain private paths and unrelated Sparkle activity. Do not attach raw/ by default.
HELP
      exit 0 ;;
    --duration|--app|--output)
      [ "$#" -ge 2 ] || exit 2
      case "$1" in --duration) duration=$2;; --app) app=$2;; --output) parent=$2;; esac
      shift 2 ;;
    *) echo 'Unknown option; use --help.' >&2; exit 2 ;;
  esac
done
case "$duration" in ''|*[!0-9]*) exit 2;; esac
[ "${#duration}" -le 3 ] || exit 2
# B13-43: Parse validated decimal digits strictly in base 10 so leading zeros (e.g. 08, 010) never trigger octal parsing!
duration=$((10#$duration))
[ "$duration" -ge 1 ] && [ "$duration" -le 900 ] || exit 2
[ -f "$app/Contents/Info.plist" ] && [ -d "$parent" ] || { echo 'App or output directory missing.' >&2; exit 2; }
# B34-09, B34-25 & B35-22: Physically resolve BOTH --app and --output preserving any trailing
# line feeds via a sentinel, verify BOTH requested-to-resolved identities match, and reject
# writing diagnostics inside the inspected app bundle!
app_orig="$app"
parent_orig="$parent"
app_sent=$(cd -P -- "$app" && pwd -P && printf 'x') || { echo 'Cannot physically resolve application directory.' >&2; exit 2; }
app="${app_sent%$'\nx'}"
parent_sent=$(cd -P -- "$parent" && pwd -P && printf 'x') || { echo 'Cannot physically resolve output directory.' >&2; exit 2; }
parent="${parent_sent%$'\nx'}"
/usr/bin/perl -MFile::Basename=dirname -e '
  my ($app_orig, $app_real, $out_orig, $out_real) = @ARGV;
  my @orig_st = stat($app_orig) or die "Cannot stat requested application: $app_orig\n";
  my @app_st = stat($app_real) or die "Cannot stat resolved application: $app_real\n";
  if ("$orig_st[0]:$orig_st[1]" ne "$app_st[0]:$app_st[1]") {
    die "Resolved application ($app_real) does not match requested path ($app_orig).\n";
  }
  my @out_orig_st = stat($out_orig) or die "Cannot stat requested output directory: $out_orig\n";
  my @out_real_st = stat($out_real) or die "Cannot stat resolved output directory: $out_real\n";
  if ("$out_orig_st[0]:$out_orig_st[1]" ne "$out_real_st[0]:$out_real_st[1]") {
    die "Resolved output directory ($out_real) does not match requested path ($out_orig).\n";
  }
  my $app_id = "$app_st[0]:$app_st[1]";
  my $probe = $out_real;
  while (1) {
    if (my @pst = stat($probe)) {
      if ("$pst[0]:$pst[1]" eq $app_id) {
        die "Refusing --output directory inside the inspected application bundle ($out_real). Choose a separate writable folder.\n";
      }
    }
    my ($al, $pl) = (lc($app_real), lc($probe));
    if ($pl eq $al || index($pl, "$al/") == 0) {
      die "Refusing --output directory inside the inspected application bundle ($out_real). Choose a separate writable folder.\n";
    }
    my $par = dirname($probe);
    last if $par eq $probe;
    $probe = $par;
  }
' -- "$app_orig" "$app" "$parent_orig" "$parent" || exit 2
# Reject a different application rather than inspecting arbitrary bundles.
# R62 B-F05: Bound the initial CFBundleIdentifier read with a monotonic deadline and clean
# process-group termination so a stalled volume or metadata reader fails early instead of hanging.
PLISTBUDDY_BIN="${FLUX_PLISTBUDDY_BIN:-/usr/libexec/PlistBuddy}"
INIT_META_TIMEOUT_MS=5000
if [ -n "${FLUX_INIT_METADATA_TIMEOUT_MS:-}" ]; then
  if [[ "${FLUX_INIT_METADATA_TIMEOUT_MS}" =~ ^[0-9]{1,7}$ ]] && [ "$((10#${FLUX_INIT_METADATA_TIMEOUT_MS}))" -ge 1 ] && [ "$((10#${FLUX_INIT_METADATA_TIMEOUT_MS}))" -le 60000 ]; then
    INIT_META_TIMEOUT_MS=$((10#${FLUX_INIT_METADATA_TIMEOUT_MS}))
  fi
fi
bundle_id_rc=0
bundle_id=$(/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
  my ($budget_ms, $bin, $plist) = @ARGV;
  pipe(my $r, my $w) or exit 1;
  my $cpid = fork();
  if (!defined $cpid) { close($r); close($w); exit 1; }
  if ($cpid == 0) {
    close($r);
    POSIX::setpgid(0, 0);
    open(STDOUT, ">&", $w) or exit 127;
    open(STDERR, ">", "/dev/null");
    exec { $bin } ($bin, "-c", "Print :CFBundleIdentifier", $plist);
    exit 127;
  }
  close($w);
  POSIX::setpgid($cpid, $cpid);
  my $fl = fcntl($r, F_GETFL, 0);
  fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
  my $dl = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
  my ($reaped, $eof, $st, $out) = (0, 0, 0, "");
  while (!$reaped || !$eof) {
    my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
    last if $rem <= 0;
    if (!$eof) {
      my $rin = "";
      vec($rin, fileno($r), 1) = 1;
      my $sl = $rem < 0.02 ? $rem : 0.02;
      if (select($rin, undef, undef, $sl) > 0) {
        my $buf = "";
        my $n = sysread($r, $buf, 1024);
        if (!defined $n) { if ($! != EAGAIN && $! != EINTR) { $eof = 1; } }
        elsif ($n == 0) { $eof = 1; }
        else { $out .= substr($buf, 0, 1024 - length($out)) if length($out) < 1024; }
      }
    } else {
      sleep($rem < 0.01 ? $rem : 0.01);
    }
    if (!$reaped) {
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid) { $st = $?; $reaped = 1; }
      elsif ($wp < 0) { $st = 1 << 8; $reaped = 1; }
    }
  }
  my $grp_alive = sub { $! = 0; kill(0, -$cpid) > 0 || $! == POSIX::EPERM; };
  if (!$reaped || !$eof || $grp_alive->() || clock_gettime(CLOCK_MONOTONIC) > $dl) {
    kill("TERM", -$cpid); kill("TERM", $cpid);
    my $td = clock_gettime(CLOCK_MONOTONIC) + 0.3;
    while ((!$reaped || $grp_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $td) {
      if (!$reaped) { my $wp = waitpid($cpid, WNOHANG); $reaped = 1 if $wp == $cpid || $wp < 0; }
      last if $reaped && !$grp_alive->();
      sleep 0.01;
    }
    if (!$reaped || $grp_alive->()) {
      kill("KILL", -$cpid); kill("KILL", $cpid);
      my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.5;
      while ((!$reaped || $grp_alive->()) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
        if (!$reaped) { my $wp = waitpid($cpid, WNOHANG); $reaped = 1 if $wp == $cpid || $wp < 0; }
        last if $reaped && !$grp_alive->();
        sleep 0.01;
      }
    }
    close($r);
    exit((!$reaped || $grp_alive->()) ? 125 : 124);
  }
  close($r);
  exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8)) if $st != 0;
  $out =~ s/\r?\n\z//;
  print $out;
  exit 0;
' -- "$INIT_META_TIMEOUT_MS" "$PLISTBUDDY_BIN" "$app/Contents/Info.plist" 2>/dev/null) || bundle_id_rc=$?
if [ "$bundle_id_rc" -eq 124 ] || [ "$bundle_id_rc" -eq 125 ]; then
  echo 'Timed out reading application CFBundleIdentifier.' >&2
  exit "$bundle_id_rc"
fi
[ "$bundle_id_rc" -eq 0 ] && [ "$bundle_id" = com.xykong.Markdown ] || { echo 'Expected FluxMarkdown bundle identifier.' >&2; exit 2; }
output=$(/usr/bin/mktemp -d "$parent/flux-update-session.XXXXXX") || exit 1
mkdir "$output/raw" "$output/shareable" || exit 1
raw="$output/raw"
safe="$output/shareable"
session=$(/usr/bin/uuidgen)
start=$SECONDS
start_epoch=$(/bin/date +%s)
stop_reason=duration
stream_pid=
stream_lstart=
stream_dead=0
baseline_pid=
baseline_lstart=
active_capture_pid=
active_capture_lstart=
active_guard_pid=
active_guard_lstart=
active_wait_pid=
declare -a unresolved_captures=()
finished=0
packaging_failed=0
PS_BIN="${FLUX_PS_BIN:-/bin/ps}"
PGREP_BIN="${FLUX_PGREP_BIN:-/usr/bin/pgrep}"

# B14-15 & B15-25: Bound EVERY ps/pgrep invocation with ONE shared CLOCK_MONOTONIC deadline,
# own process group (setpgid), non-blocking pipe drain (select + sysread) with a 64 KiB cap,
# and group SIGKILL on expiry so inherited stdout holders or large outputs can NEVER stall!
bounded_ps_field() {
  local pid=$1 field=$2 budget_ms=${3:-400}
  [ -n "$pid" ] || return 0
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
    my ($ps_bin, $pid, $field, $budget_ms) = @ARGV;
    $budget_ms = 400 unless defined $budget_ms && $budget_ms =~ /^\d+$/ && $budget_ms > 0;
    my $cpid;
    my $kill_grp = sub {
      return unless defined $cpid;
      kill("KILL", -$cpid);
      kill("KILL", $cpid);
    };
    $SIG{TERM} = sub { $kill_grp->(); exit 143; };
    $SIG{INT}  = sub { $kill_grp->(); exit 130; };
    pipe(my $r, my $w) or exit 0;
    $cpid = fork();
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
    my $flags = fcntl($r, F_GETFL, 0);
    fcntl($r, F_SETFL, $flags | O_NONBLOCK) if defined $flags;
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
          if (!defined $n) {
            if ($! != EAGAIN && $! != EINTR) { $eof = 1; }
          } elsif ($n == 0) {
            $eof = 1;
          } else {
            my $room = $max_bytes - length($out);
            $out .= substr($buf, 0, $room) if $room > 0;
            if (length($out) >= $max_bytes) { last; }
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
      $kill_grp->();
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
  ' -- "${PS_BIN:-/bin/ps}" "$pid" "$field" "$budget_ms" 2>/dev/null || :
}
bounded_pgrep_children() {
  local ppid=$1 budget_ms=${2:-400}
  [ -n "$ppid" ] || return 0
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
    my ($pgrep_bin, $ppid, $budget_ms) = @ARGV;
    $budget_ms = 400 unless defined $budget_ms && $budget_ms =~ /^\d+$/ && $budget_ms > 0;
    my $cpid;
    my $kill_grp = sub {
      return unless defined $cpid;
      kill("KILL", -$cpid);
      kill("KILL", $cpid);
    };
    $SIG{TERM} = sub { $kill_grp->(); exit 143; };
    $SIG{INT}  = sub { $kill_grp->(); exit 130; };
    pipe(my $r, my $w) or exit 0;
    $cpid = fork();
    if (!defined $cpid) { close($r); close($w); exit 0; }
    if ($cpid == 0) {
      close($r);
      POSIX::setpgid(0, 0);
      open(STDOUT, ">&", $w) or exit 127;
      open(STDERR, ">", "/dev/null");
      exec { $pgrep_bin } ($pgrep_bin, "-P", $ppid);
      exit 127;
    }
    close($w);
    POSIX::setpgid($cpid, $cpid);
    my $flags = fcntl($r, F_GETFL, 0);
    fcntl($r, F_SETFL, $flags | O_NONBLOCK) if defined $flags;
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
          if (!defined $n) {
            if ($! != EAGAIN && $! != EINTR) { $eof = 1; }
          } elsif ($n == 0) {
            $eof = 1;
          } else {
            my $room = $max_bytes - length($out);
            $out .= substr($buf, 0, $room) if $room > 0;
            if (length($out) >= $max_bytes) { last; }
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
      $kill_grp->();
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
    my @pids = ($out =~ /\b(\d+)\b/g);
    print join("\n", @pids) if @pids;
    exit 0;
  ' -- "${PGREP_BIN:-/usr/bin/pgrep}" "$ppid" "$budget_ms" 2>/dev/null || :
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
pid_ppid_retry() {
  local pid=$1 total_budget_ms=${2:-600} val i=0 now_ms rem_ms call_ms dl_ms
  [ "$total_budget_ms" -gt 0 ] 2>/dev/null || return 0
  dl_ms=$(( $(mono_now_ms) + total_budget_ms ))
  while [ "$i" -lt 4 ]; do
    now_ms=$(mono_now_ms)
    rem_ms=$(( dl_ms - now_ms ))
    [ "$rem_ms" -gt 0 ] || break
    call_ms=$(( rem_ms < 250 ? rem_ms : 250 ))
    val=$(pid_ppid "$pid" "$call_ms")
    if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
    kill -0 "$pid" 2>/dev/null || return 0
    now_ms=$(mono_now_ms)
    rem_ms=$(( dl_ms - now_ms ))
    [ "$rem_ms" -gt 50 ] || break
    sleep 0.05
    i=$((i+1))
  done
}
mono_now_ms() {
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)'
}
WAIT_TIMED_OUT=0
WAIT_EXIT_CODE=0
# B13-32 & B14-15: Enforce ONE absolute CLOCK_MONOTONIC deadline where BOTH ps status queries AND sleeps
# are bounded by the remaining budget so slow or blocked ps reads can never overrun cleanup waits.
wait_bounded_ms() {
  local pid=$1 budget_ms=$2
  WAIT_TIMED_OUT=0
  WAIT_EXIT_CODE=0
  [ -n "$pid" ] || return 0
  if ! [[ "$budget_ms" =~ ^[0-9]+$ ]] || [ "$budget_ms" -le 0 ]; then
    if kill -0 "$pid" 2>/dev/null; then
      WAIT_TIMED_OUT=1
      WAIT_EXIT_CODE=124
      return 124
    fi
    local fast_rc=0
    wait "$pid" 2>/dev/null || fast_rc=$?
    WAIT_EXIT_CODE=$fast_rc
    return 0
  fi
  local poll_rc=0
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
    my ($pid, $budget_ms, $ps_bin) = @ARGV;
    my $ps_pid;
    my $kill_ps = sub {
      return unless defined $ps_pid;
      kill("KILL", -$ps_pid);
      kill("KILL", $ps_pid);
    };
    $SIG{TERM} = sub { $kill_ps->(); exit 143; };
    $SIG{INT}  = sub { $kill_ps->(); exit 130; };
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
    while (kill(0, $pid)) {
      my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
      exit 124 if $rem <= 0;
      my $ps_budget = $rem < 0.4 ? $rem : 0.4;
      my $stat = "";
      if (pipe(my $r, my $w)) {
        $ps_pid = fork();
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
            $kill_ps->();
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
            $ps_pid = undef;
            close($r);
            exit 125;
          }
          if ($reaped && $eof && $ps_status == 0 && !$truncated) {
            # B22-41 & B28-29: Accept zombie state ONLY from one complete, untruncated ps status row.
            $stat = $1 if $out =~ /\A[ \t]*(Z[+<NLWsEXAV>]{0,12})[ \t]*\r?\n?\z/;
          }
        }
        $ps_pid = undef;
        close($r);
      }
      exit 0 if length($stat);
      $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
      exit 124 if $rem <= 0;
      my $sl = $rem < 0.2 ? $rem : 0.2;
      sleep($sl) if $sl > 0;
    }
    exit 0;
  ' -- "$pid" "$budget_ms" "${PS_BIN:-/bin/ps}" &
  active_wait_pid=$!
  wait "$active_wait_pid" || poll_rc=$?
  active_wait_pid=
  # B15-22: ONLY fall through to blocking `wait "$pid"` when poll_rc == 0 (confirmed exit/zombie).
  # On ANY non-zero poll exit (124, 125, 143, 130, etc.), treat wait as inconclusive/timed-out and return!
  if [ "$poll_rc" -ne 0 ]; then
    WAIT_TIMED_OUT=1
    WAIT_EXIT_CODE="$poll_rc"
    return "$poll_rc"
  fi
  local rc=0 _wait_reap_to=0 _wait_alrm_pid=""
  trap '_wait_reap_to=1' ALRM
  # R44 F-19: Target the actual waiting shell's PID (`getppid()` of the direct timer child)
  # rather than `$$` (which stays the top-level main shell PID inside background subshells like `baseline &`).
  "${FLUX_WAIT_REAP_TIMER_BIN:-/usr/bin/perl}" -MTime::HiRes=sleep -e 'my ($s)=@ARGV; my $p=getppid(); sleep($s); kill("ALRM",$p) if $p > 1 && getppid() == $p;' -- "${FLUX_WAIT_REAP_DEADLINE_SEC:-2.0}" &
  _wait_alrm_pid=$!
  wait "$pid" 2>/dev/null || rc=$?
  kill -KILL "$_wait_alrm_pid" 2>/dev/null || :
  wait "$_wait_alrm_pid" 2>/dev/null || :
  trap '' ALRM
  if [ "$_wait_reap_to" -eq 1 ] && kill -0 "$pid" 2>/dev/null; then
    WAIT_TIMED_OUT=1
    WAIT_EXIT_CODE=124
    return 124
  fi
  WAIT_EXIT_CODE=$rc
  return 0
}
wait_bounded() {
  local pid=$1 max_ticks=$2
  wait_bounded_ms "$pid" $(( max_ticks * 200 ))
}
# B13-28 & B14-15: Terminate owned subtrees TOP-DOWN using a pre-signal verified (pid, lstart) snapshot
# under a bounded cleanup allowance WITHOUT ever suspending children via SIGSTOP.
_stop_remaining_ms() {
  local dl_ms=${1:-0} now_ms rem_ms
  if [ "$dl_ms" -le 0 ] 2>/dev/null; then printf '300'; return 0; fi
  now_ms=$(mono_now_ms)
  rem_ms=$(( dl_ms - now_ms ))
  if [ "$rem_ms" -le 0 ]; then printf '0'; return 1; fi
  if [ "$rem_ms" -gt 300 ]; then rem_ms=300; fi
  printf '%s' "$rem_ms"
  return 0
}
_collect_tree_snapshot() {
  local node=$1 expected_lstart=$2 expected_ppid=${3:-} stop_dl_ms=${4:-0}
  local cur_lstart cur_ppid child child_lstart q_ms
  [ -n "$node" ] && [ -n "$expected_lstart" ] || return 0
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
  cur_lstart=$(pid_lstart "$node" "$q_ms")
  [ "$cur_lstart" = "$expected_lstart" ] || return 0
  if [ -n "$expected_ppid" ]; then
    q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
    cur_ppid=$(pid_ppid "$node" "$q_ms")
    if [ -z "$cur_ppid" ]; then
      return 0
    fi
    if [ "$cur_ppid" != "$expected_ppid" ]; then
      [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
      return 0
    fi
  fi
  _TREE_NODES+=("${node}|${expected_lstart}|${expected_ppid}")
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
  for child in $(bounded_pgrep_children "$node" "$q_ms"); do
    q_ms=$(_stop_remaining_ms "$stop_dl_ms") || break
    child_lstart=$(pid_lstart "$child" "$q_ms")
    [ -n "$child_lstart" ] && _collect_tree_snapshot "$child" "$child_lstart" "$node" "$stop_dl_ms"
  done
}
_signal_verified_node() {
  local sig=$1 node=$2 expected_lstart=$3 expected_ppid=${4:-} stop_dl_ms=${5:-0} cur_lstart cur_ppid q_ms
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
  cur_lstart=$(pid_lstart_retry "$node" "$q_ms")
  if [ -z "$cur_lstart" ]; then
    return 0
  fi
  if [ "$cur_lstart" != "$expected_lstart" ]; then
    [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
    return 0
  fi
  if [ -n "$expected_ppid" ]; then
    q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
    cur_ppid=$(pid_ppid_retry "$node" "$q_ms")
    if [ -z "$cur_ppid" ] || [ "$cur_ppid" != "$expected_ppid" ]; then
      [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
      return 0
    fi
  fi
  kill "-$sig" "$node" 2>/dev/null || :
}
stop_tree() {
  local pid=$1 expected_lstart=${2:-} expected_ppid=${3:-} budget_ms=${4:-1500}
  [ -n "$pid" ] && [ -n "$expected_lstart" ] || return 0
  local stop_dl_ms=$(( $(mono_now_ms) + budget_ms ))
  local -a _TREE_NODES=()
  _collect_tree_snapshot "$pid" "$expected_lstart" "$expected_ppid" "$stop_dl_ms"
  [ "${#_TREE_NODES[@]}" -gt 0 ] || return 0
  local entry node nlstart nppid idx=0 any_alive=0 child child_lstart q_ms
  # Pass 1: SIGTERM top-down (root first, requiring ppid match on root; snapshotted descendants by lstart).
  local root_ok=1
  for entry in "${_TREE_NODES[@]}"; do
    node="${entry%%|*}"
    local rest="${entry#*|}"
    nlstart="${rest%%|*}"
    nppid="${rest#*|}"
    if [ "$idx" -eq 0 ]; then
      q_ms=$(_stop_remaining_ms "$stop_dl_ms") || { root_ok=0; break; }
      if [ "$(pid_lstart_retry "$node" "$q_ms")" != "$nlstart" ]; then
        [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
        root_ok=0
        break
      fi
      if [ -n "$nppid" ]; then
        q_ms=$(_stop_remaining_ms "$stop_dl_ms") || { root_ok=0; break; }
        if [ "$(pid_ppid_retry "$node" "$q_ms")" != "$nppid" ]; then
          [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
          root_ok=0
          break
        fi
      fi
      kill -TERM "$node" 2>/dev/null || :
    else
      _signal_verified_node TERM "$node" "$nlstart" "" "$stop_dl_ms"
    fi
    idx=$((idx + 1))
  done
  [ "$root_ok" -eq 1 ] || return 0
  sleep 0.1
  # B15-08: Revalidate saved parent lstart (and root ppid) BEFORE enumerating children in the sweep,
  # and require child expected_ppid == node before signaling so reused PIDs can NEVER lose unrelated children!
  idx=0
  for entry in "${_TREE_NODES[@]}"; do
    node="${entry%%|*}"
    local rest="${entry#*|}"
    nlstart="${rest%%|*}"
    nppid="${rest#*|}"
    if kill -0 "$node" 2>/dev/null; then
      q_ms=$(_stop_remaining_ms "$stop_dl_ms") || break
      local cur_nlstart cur_nppid
      cur_nlstart=$(pid_lstart "$node" "$q_ms")
      if [ -z "$cur_nlstart" ] || [ "$cur_nlstart" != "$nlstart" ]; then
        [ -n "$cur_nlstart" ] && [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
        idx=$((idx + 1))
        continue
      fi
      if [ "$idx" -eq 0 ] && [ -n "$nppid" ]; then
        q_ms=$(_stop_remaining_ms "$stop_dl_ms") || break
        cur_nppid=$(pid_ppid "$node" "$q_ms")
        if [ -z "$cur_nppid" ] || [ "$cur_nppid" != "$nppid" ]; then
          [ -n "$cur_nppid" ] && [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
          idx=$((idx + 1))
          continue
        fi
      fi
      any_alive=1
      q_ms=$(_stop_remaining_ms "$stop_dl_ms") || break
      for child in $(bounded_pgrep_children "$node" "$q_ms"); do
        q_ms=$(_stop_remaining_ms "$stop_dl_ms") || break
        child_lstart=$(pid_lstart "$child" "$q_ms")
        [ -n "$child_lstart" ] && _signal_verified_node KILL "$child" "$child_lstart" "$node" "$stop_dl_ms"
      done
    fi
    idx=$((idx + 1))
  done
  if [ "$any_alive" -eq 1 ]; then
    idx=0
    for entry in "${_TREE_NODES[@]}"; do
      node="${entry%%|*}"
      local rest="${entry#*|}"
      nlstart="${rest%%|*}"
      nppid="${rest#*|}"
      if kill -0 "$node" 2>/dev/null; then
        if [ "$idx" -eq 0 ]; then
          _signal_verified_node KILL "$node" "$nlstart" "$nppid" "$stop_dl_ms"
        else
          _signal_verified_node KILL "$node" "$nlstart" "" "$stop_dl_ms"
        fi
      fi
      idx=$((idx + 1))
    done
  fi
}
# Each capture has a bounded watchdog (default 5s, capped by remaining observation budget via
# CAPTURE_BUDGET_SEC — B12-27) and 32 KiB output cap.
# B15-24 & B17-19: Run the process snapshot pipeline inside an explicit `/bin/bash -o pipefail -c`
# child with positional arguments so supervised `/bin/sh -c 'exec "$@"'` execution actually launches it
# (never failing with rc=127 trying to exec a Bash shell function name) while failing closed if ps fails!
process_snapshot() {
  # B27-43: Pass literal paths through environment variables (`ENVIRON`) instead of awk `-v`
  # so valid paths containing backslashes (e.g. `\t`) are never escape-interpreted by awk!
  /bin/bash -o pipefail -c '"$1" -axo pid=,ppid=,etime=,comm= 2>/dev/null | FLUX_AWK_APP="$2/Contents/" FLUX_AWK_CACHE="$3" /usr/bin/awk '\''index($0,ENVIRON["FLUX_AWK_APP"]) || index($0,ENVIRON["FLUX_AWK_CACHE"])'\''' _ \
    "${PS_BIN:-/bin/ps}" "$app" "$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle/Launcher/"
}
capture_process_snapshot() {
  local label=$1
  # B25-29 & B27-43: Separate ps stderr and pass literal paths via ENVIRON (not awk -v)!
  capture_stdout_only "$label" /bin/bash -o pipefail -c '"$1" -axo pid=,ppid=,etime=,comm= | FLUX_AWK_APP="$2/Contents/" FLUX_AWK_CACHE="$3" /usr/bin/awk '\''index($0,ENVIRON["FLUX_AWK_APP"]) || index($0,ENVIRON["FLUX_AWK_CACHE"])'\''' _ \
    "${PS_BIN:-/bin/ps}" "$app" "$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle/Launcher/"
}
# B15-21: Parent-owned supervisor for open-ended background collectors (e.g. `log stream`) with an
# explicit stop-file channel AND an independent monotonic lifetime ceiling so even an initial
# identity-query outage can never leave a runaway collector behind.
start_supervised_stream() {
  local stop_file=$1 max_life_sec=$2 out_file=$3
  shift 3
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
    my ($stop_file, $max_life, $out_file, @cmd) = @ARGV;
    $max_life = 120 unless defined $max_life && $max_life =~ /^\d+$/ && $max_life > 0;
    my $orig_ppid = getppid();
    my $stop_sig = 0;
    $SIG{HUP}  = sub { $stop_sig ||= 1; };
    $SIG{INT}  = sub { $stop_sig ||= 2; };
    $SIG{TERM} = sub { $stop_sig ||= 15; };
    my $cpid = fork();
    exit 1 unless defined $cpid;
    if ($cpid == 0) {
      POSIX::setpgid(0, 0);
      open(STDOUT, ">", $out_file) or exit 127;
      open(STDERR, ">&STDOUT") or exit 127;
      exec { $cmd[0] } @cmd;
      exit 127;
    }
    POSIX::setpgid($cpid, $cpid);
    my $dl = clock_gettime(CLOCK_MONOTONIC) + $max_life;
    my $quiesced_file = $stop_file . ".quiesced";
    my $write_quiesced = sub {
      if (open(my $qfh, ">", $quiesced_file)) {
        print $qfh "quiesced=true\n";
        close($qfh);
      }
    };
    my ($reaped, $st, $stop_trigger) = (0, 0, "");
    while (!$reaped) {
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid) { $st = $?; $reaped = 1; last; }
      if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
      # B26-21: Always evaluate a latched interruption signal BEFORE a stop file so an interrupted
      # stream is never silently recorded as a clean ordinary stop!
      if ($stop_sig) { $stop_trigger = "signal"; last; }
      if (-e $stop_file) { $stop_trigger = "stop-file"; last; }
      if (getppid() != $orig_ppid) { $stop_trigger = "parent-lost"; last; }
      if (clock_gettime(CLOCK_MONOTONIC) >= $dl) { $stop_trigger = "timeout"; last; }
      sleep 0.05;
    }
    if (!$reaped) {
      my ($sent_term, $sent_kill) = (0, 0);
      $sent_term = 1;
      kill("TERM", -$cpid); kill("TERM", $cpid);
      my $td = clock_gettime(CLOCK_MONOTONIC) + 1.0;
      while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
        if (!$reaped) {
          my $wp = waitpid($cpid, WNOHANG);
          if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
        }
        last if $reaped && !kill(0, -$cpid);
        sleep 0.05;
      }
      if (!$reaped || kill(0, -$cpid)) {
        $sent_kill = 1;
        kill("KILL", -$cpid); kill("KILL", $cpid);
        my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
        while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
          if (!$reaped) {
            my $wp = waitpid($cpid, WNOHANG);
            if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
          }
          last if $reaped && !kill(0, -$cpid);
          sleep 0.05;
        }
      }
      exit 125 if !$reaped || kill(0, -$cpid);
      $write_quiesced->();
      # B23-29, B25-33, B26-21: Report a latched interruption signal BEFORE classifying stop-file
      # shutdown as clean; on stop-file without signal inspect worker actual wait status!
      exit(128 + $stop_sig) if $stop_sig;
      if ($stop_trigger eq "stop-file") {
        my $sig = $st & 127;
        if ($sig == 0) {
          exit($st >> 8);
        }
        if (($sig == 15 && $sent_term) || ($sig == 9 && $sent_kill)) {
          exit 0;
        }
        exit(128 + $sig);
      }
      exit 124 if $stop_trigger eq "timeout";
      exit(128 + ($stop_sig || 15)) if $stop_trigger eq "signal";
      exit 143;
    }
    # B21-19: Always check same-group descendants after leader exits early, draining with bounded
    # TERM -> KILL waits and exiting 125 if cleanup cannot confirm group quiescence!
    if (kill(0, -$cpid)) {
      my $nat_dl = clock_gettime(CLOCK_MONOTONIC) + 0.15;
      while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
      if (kill(0, -$cpid)) {
        kill("TERM", -$cpid);
        my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
        while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
      }
      if (kill(0, -$cpid)) {
        kill("KILL", -$cpid);
        my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
        while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
      }
      exit 125 if kill(0, -$cpid);
    }
    $write_quiesced->();
    # B27-27: Never drop a latched interruption signal received while draining descendants!
    exit(128 + $stop_sig) if $stop_sig;
    exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
  ' -- "$stop_file" "$max_life_sec" "$out_file" "$@" &
}
# B15-26, B20-15, B25-32: Run a packaging/verification step under ONE shared ABSOLUTE monotonic
# deadline (`dl_ms`), rechecking the exact deadline before launch, after launch, and after reaping,
# and exiting 125 whenever the child process group survives KILL escalation!
run_packaging_step_bounded_out() {
  local dl_ms=$1 out_file=$2
  shift 2
  [ "$(mono_now_ms)" -lt "$dl_ms" ] || return 124
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
    my ($deadline_ms, $out_file, @cmd) = @ARGV;
    my $dl = $deadline_ms / 1000.0;
    exit 124 if clock_gettime(CLOCK_MONOTONIC) >= $dl;
    my $cpid = fork();
    exit 1 unless defined $cpid;
    if ($cpid == 0) {
      POSIX::setpgid(0, 0);
      if (defined $out_file && length($out_file)) {
        open(STDOUT, ">", $out_file) or exit 127;
      } else {
        open(STDOUT, ">", "/dev/null");
      }
      open(STDERR, ">", "/dev/null");
      exec { $cmd[0] } @cmd;
      exit 127;
    }
    POSIX::setpgid($cpid, $cpid);
    my ($reaped, $st, $timed_out) = (0, 0, 0);
    while (1) {
      if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
        my $wp = waitpid($cpid, WNOHANG);
        if ($wp == $cpid) { $st = $?; $reaped = 1; }
        elsif ($wp < 0) { $st = 1 << 8; $reaped = 1; }
        $timed_out = 1;
        last;
      }
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid) { $st = $?; $reaped = 1; last; }
      if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
      sleep 0.02;
    }
    if (!$reaped) {
      kill("TERM", -$cpid); kill("TERM", $cpid);
      my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
      while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
        if (!$reaped) {
          my $wp = waitpid($cpid, WNOHANG);
          if ($wp == $cpid || $wp < 0) { $reaped = 1; }
        }
        last if $reaped && !kill(0, -$cpid);
        sleep 0.02;
      }
      if (!$reaped || kill(0, -$cpid)) {
        kill("KILL", -$cpid); kill("KILL", $cpid);
        my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
        while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
          if (!$reaped) {
            my $wp = waitpid($cpid, WNOHANG);
            if ($wp == $cpid || $wp < 0) { $reaped = 1; }
          }
          last if $reaped && !kill(0, -$cpid);
          sleep 0.02;
        }
      }
      if (!$reaped || kill(0, -$cpid)) {
        if (defined $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE} && length $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE}) {
          if (open(my $ufh, ">>", $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE})) { print $ufh "$cpid\n"; close($ufh); }
        }
        exit 125;
      }
      exit 124;
    }
    my $forced_cleanup = 0;
    if (kill(0, -$cpid)) {
      my $now = clock_gettime(CLOCK_MONOTONIC);
      my $rem = $dl - $now;
      my $nat_dl = $now + ($rem > 0 ? ($rem < 0.15 ? $rem : 0.15) : 0);
      while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
      if (kill(0, -$cpid)) {
        $forced_cleanup = 1;
        kill("TERM", -$cpid);
        $now = clock_gettime(CLOCK_MONOTONIC);
        $rem = $dl - $now;
        my $t_wait = $rem > 0 ? ($rem < 0.5 ? $rem : 0.5) : 0.1;
        my $td = $now + $t_wait;
        while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
      }
      if (kill(0, -$cpid)) {
        $forced_cleanup = 1;
        kill("KILL", -$cpid);
        my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
        while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
      }
      if (kill(0, -$cpid)) {
        if (defined $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE} && length $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE}) {
          if (open(my $ufh, ">>", $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE})) { print $ufh "$cpid\n"; close($ufh); }
        }
        exit 125;
      }
    }
    exit 124 if $timed_out || clock_gettime(CLOCK_MONOTONIC) > $dl;
    # B35-23: Never return leader exit 0 after forcibly signaling surviving same-group workers!
    exit 123 if $forced_cleanup;
    exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
  ' -- "$dl_ms" "$out_file" "$@"
}
run_packaging_step_bounded() {
  local dl_ms=$1
  shift
  run_packaging_step_bounded_out "$dl_ms" "" "$@"
}
# B15-20: Reusable bounded drain for retained timed-out captures (used in baseline subshell,
# pre-archive finalization, AND post-archive finalization writing survivors outside frozen members).
drain_unresolved_captures() {
  local checks_log="${1:-$safe/checks.txt}"
  local session_log="${2:-$safe/session.txt}"
  if [ "${#unresolved_captures[@]}" -eq 0 ]; then
    return 0
  fi
  local urec upid ustart uppid ulabel urest
  for urec in "${unresolved_captures[@]}"; do
    upid="${urec%%|*}"
    urest="${urec#*|}"
    ustart="${urest%%|*}"
    urest="${urest#*|}"
    uppid="${urest%%|*}"
    ulabel="${urest#*|}"
    [ -n "$upid" ] || continue
    if kill -0 "$upid" 2>/dev/null; then
      if [ -n "$ustart" ]; then
        stop_tree "$upid" "$ustart" "$uppid" 1500
        wait_bounded "$upid" 10 || :
      else
        wait_bounded "$upid" 5 || :
      fi
      if [ "$WAIT_TIMED_OUT" -eq 1 ] || kill -0 "$upid" 2>/dev/null; then
        printf '%s cleanupSurvivor=true\n' "$ulabel" >> "$checks_log"
        [ -n "$session_log" ] && echo 'unresolvedCaptureSurvivor=true' >> "$session_log"
      fi
    else
      wait "$upid" 2>/dev/null || :
    fi
  done
  unresolved_captures=()
}
# B16-12, B21-19, B21-20, B33-30, B33-31: Launch each capture inside a parent-owned
# process-group supervisor receiving the exact pre-launch absolute CLOCK_MONOTONIC deadline,
# rejecting already-expired launches before fork, tracking forced descendant termination
# separately (exit 123 + forced marker) from timeout (124) and unresolved ownership (125)!
_start_supervised_capture() {
  local deadline_ms=$1 fsize_blocks=$2 out_file=$3 err_file=$4 timeout_marker=$5 forced_marker=$6
  shift 6
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
    my ($deadline_ms, $fsize_blocks, $out_file, $err_file, $timeout_marker, $forced_marker, @cmd) = @ARGV;
    my $dl = $deadline_ms / 1000.0;
    if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
      if (defined $timeout_marker && length($timeout_marker)) {
        if (open(my $tf, ">", $timeout_marker)) { close($tf); }
      }
      exit 124;
    }
    my $stop_sig = 0;
    $SIG{HUP}  = sub { $stop_sig ||= 1; };
    $SIG{INT}  = sub { $stop_sig ||= 2; };
    $SIG{TERM} = sub { $stop_sig ||= 15; };
    my $cpid = fork();
    exit 1 unless defined $cpid;
    if ($cpid == 0) {
      POSIX::setpgid(0, 0);
      open(STDOUT, ">", $out_file) or exit 127;
      if (defined $err_file && length($err_file)) {
        open(STDERR, ">", $err_file) or exit 127;
      } else {
        open(STDERR, ">&STDOUT") or exit 127;
      }
      exec("/bin/sh", "-c", "ulimit -f " . int($fsize_blocks) . "; exec \"\$@\"", "--", @cmd);
      exit 127;
    }
    POSIX::setpgid($cpid, $cpid);
    my ($reaped, $st, $timed_out, $reap_time) = (0, 0, 0, 0);
    while (!$reaped) {
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid) { $st = $?; $reaped = 1; $reap_time = clock_gettime(CLOCK_MONOTONIC); last; }
      if ($wp < 0) { $st = 1 << 8; $reaped = 1; $reap_time = clock_gettime(CLOCK_MONOTONIC); last; }
      if ($stop_sig) { last; }
      if (clock_gettime(CLOCK_MONOTONIC) >= $dl) { $timed_out = 1; last; }
      sleep 0.02;
    }
    if (!$reaped) {
      if ($timed_out && defined $timeout_marker && length($timeout_marker)) {
        if (open(my $tf, ">", $timeout_marker)) { close($tf); }
      }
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
      exit 124 if $timed_out;
      exit(128 + ($stop_sig || 15));
    }
    my $forced_cleanup = 0;
    if (kill(0, -$cpid)) {
      my $now = clock_gettime(CLOCK_MONOTONIC);
      my $rem = $dl - $now;
      my $nat_dl = $now + ($rem > 0 ? ($rem < 0.15 ? $rem : 0.15) : 0);
      while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
      if (kill(0, -$cpid)) {
        $forced_cleanup = 1;
        if (defined $forced_marker && length($forced_marker)) {
          if (open(my $ff, ">", $forced_marker)) { print $ff "forcedCleanup=true\n"; close($ff); }
        }
        kill("TERM", -$cpid);
        my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
        while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
      }
      if (kill(0, -$cpid)) {
        kill("KILL", -$cpid);
        my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
        while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
      }
      exit 125 if kill(0, -$cpid);
    }
    if ($reap_time > $dl || clock_gettime(CLOCK_MONOTONIC) > $dl) {
      if (defined $timeout_marker && length($timeout_marker)) {
        if (open(my $tf, ">", $timeout_marker)) { close($tf); }
      }
      exit 124;
    }
    exit 123 if $forced_cleanup;
    exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
  ' -- "$deadline_ms" "$fsize_blocks" "$out_file" "$err_file" "$timeout_marker" "$forced_marker" "$@" <&0 >/dev/null 2>&1 &
}
capture() {
  if [ "${IN_BASELINE:-0}" = 1 ] && [ -f "$raw/baseline.stop" ]; then
    exit 143
  fi
  local label=$1 pid pid_start="" guard guard_start="" self_pid status=0 began=$SECONDS
  local budget_sec="${CAPTURE_BUDGET_SEC:-5}"
  shift
  self_pid=$(exec /bin/sh -c 'echo $PPID')
  # B14-15, B16-12, B21-20, B33-30, B33-31: Start ONE CLOCK_MONOTONIC capture deadline BEFORE
  # launch, cap at any caller-supplied absolute CAPTURE_DEADLINE_MS, and track forced cleanup!
  local now_ms cap_budget_ms cap_deadline_ms rem_ms id_budget_ms watch_sec wait_ms
  now_ms=$(mono_now_ms)
  cap_budget_ms=$(/usr/bin/perl -e 'my $b = shift; $b = 5 unless defined $b && $b =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $b > 0; $b = 5 if $b > 5; print int($b * 1000);' "$budget_sec")
  cap_deadline_ms=$(( now_ms + cap_budget_ms ))
  if [ -n "${CAPTURE_DEADLINE_MS:-}" ] && [[ "${CAPTURE_DEADLINE_MS}" =~ ^[0-9]+$ ]]; then
    if [ "$CAPTURE_DEADLINE_MS" -lt "$cap_deadline_ms" ]; then
      cap_deadline_ms="$CAPTURE_DEADLINE_MS"
    fi
    cap_budget_ms=$(( cap_deadline_ms - now_ms ))
    if [ "$cap_budget_ms" -le 0 ]; then
      : > "$raw/$label.txt"
      : > "$raw/$label.timeout"
      : > "$raw/$label.skipped-expired"
      printf '%s exit=124 elapsed=0 bytes=0 skippedExpired=true\n' "$label" >> "$raw/checks.txt"
      printf '%s exit=124 elapsed=0 sinceStart=%s skippedExpired=true\n' "$label" "$((SECONDS-start))" >> "$safe/checks.txt"
      return 124
    fi
  fi
  /bin/rm -f "$raw/$label.timeout" "$raw/$label.forced-cleanup" "$raw/$label.skipped-expired"
  printf '%s state=started sinceStart=%s\n' "$label" "$((SECONDS-start))" >> "$safe/checks.txt"
  _start_supervised_capture "$cap_deadline_ms" 32 "$raw/$label.txt" "" "$raw/$label.timeout" "$raw/$label.forced-cleanup" "$@"
  pid=$!
  active_capture_pid="$pid"
  local fast_ms=$(( cap_budget_ms < 80 ? cap_budget_ms : 80 ))
  local timed_out_flag=0 unresolved_flag=0 forced_cleanup_flag=0
  wait_bounded_ms "$pid" "$fast_ms" || :
  if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
    local completed_ms
    completed_ms=$(mono_now_ms)
    if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
      unresolved_flag=1
    fi
    if [ -f "$raw/$label.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
      forced_cleanup_flag=1
    fi
    if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$label.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
      timed_out_flag=1
      : > "$raw/$label.timeout"
    fi
    status="$WAIT_EXIT_CODE"
    active_capture_pid=; active_capture_lstart=
  else
  rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
  if [ "$rem_ms" -gt 0 ]; then
    id_budget_ms=$(( rem_ms < 400 ? rem_ms : 400 ))
    pid_start=$(pid_lstart_retry "$pid" "$id_budget_ms")
  fi
  active_capture_lstart="$pid_start"
  if [ -n "$pid_start" ]; then
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    [ "$rem_ms" -gt 0 ] || rem_ms=0
    watch_sec=$(/usr/bin/perl -e 'my $ms = shift; printf "%.3f", ($ms > 0 ? $ms / 1000.0 : 0);' "$rem_ms")
    (trap - INT TERM; /usr/bin/perl -MTime::HiRes=sleep -e 'my $b = shift; sleep($b) if defined $b && $b > 0;' "$watch_sec"; if [ "$(pid_lstart "$pid" 400)" = "$pid_start" ] && [ "$(pid_ppid "$pid" 400)" = "$self_pid" ]; then
       : > "$raw/$label.timeout"
       stop_tree "$pid" "$pid_start" "$self_pid" 1500
     fi) </dev/null >/dev/null 2>&1 & guard=$!
    active_guard_pid="$guard"
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    if [ "$rem_ms" -gt 0 ]; then
      id_budget_ms=$(( rem_ms < 300 ? rem_ms : 300 ))
      guard_start=$(pid_lstart_retry "$guard" "$id_budget_ms")
    fi
    active_guard_lstart="$guard_start"
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    wait_ms=$(( (rem_ms > 0 ? rem_ms : 0) + 1800 ))
    wait_bounded_ms "$pid" "$wait_ms" || :
    local completed_ms
    completed_ms=$(mono_now_ms)
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      timed_out_flag=1
      : > "$raw/$label.timeout"
      # B14-16: Retain timed-out capture identity for final cleanup instead of forgetting it!
      unresolved_captures+=("${pid}|${pid_start}|${self_pid}|${label}")
    else
      if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
        unresolved_flag=1
      fi
      if [ -f "$raw/$label.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
        forced_cleanup_flag=1
      fi
      if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$label.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
        # B15-23 & B23-28: Record timeout independently without hiding exit 125 unresolved ownership!
        timed_out_flag=1
        : > "$raw/$label.timeout"
      fi
      status="$WAIT_EXIT_CODE"
    fi
    active_capture_pid=; active_capture_lstart=
    stop_tree "$guard" "$guard_start" "$self_pid" 1500; wait_bounded "$guard" 10 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      unresolved_captures+=("${guard}|${guard_start}|${self_pid}|guard-${label}")
    fi
    active_guard_pid=; active_guard_lstart=
  else
    # Process identity unavailable: never signal an unverified PID, while the supervisor owns and
    # reaps its private child process group independently at the exact monotonic deadline (B7-29, B14-15, B16-12, B21-20)!
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    wait_ms=$(( (rem_ms > 0 ? rem_ms : 0) + 1800 ))
    wait_bounded_ms "$pid" "$wait_ms" || :
    local completed_ms
    completed_ms=$(mono_now_ms)
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      timed_out_flag=1
      : > "$raw/$label.timeout"
      printf '%s identityUnverifiedTimeout=true\n' "$label" >> "$safe/checks.txt"
      unresolved_captures+=("${pid}||${self_pid}|${label}")
    else
      if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
        unresolved_flag=1
      fi
      if [ -f "$raw/$label.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
        forced_cleanup_flag=1
      fi
      if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$label.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
        timed_out_flag=1
        : > "$raw/$label.timeout"
        printf '%s identityUnverifiedTimeout=true\n' "$label" >> "$safe/checks.txt"
      fi
      status="$WAIT_EXIT_CODE"
    fi
    active_capture_pid=; active_capture_lstart=
  fi
  fi
  # B23-28 & B33-30: Prioritize unresolved worker ownership (125) over timeout (124) and forced
  # descendant cleanup (123) while recording each flag explicitly in shared health output!
  [ ! -f "$raw/$label.timeout" ] || timed_out_flag=1
  [ ! -f "$raw/$label.forced-cleanup" ] || forced_cleanup_flag=1
  local fc_suffix=""
  if [ "$forced_cleanup_flag" -eq 1 ]; then
    fc_suffix=" forcedCleanup=true"
  fi
  if [ "$unresolved_flag" -eq 1 ]; then
    status=125
    printf '%s unresolvedOwner=true timedOut=%s forcedCleanup=%s\n' "$label" "$([ "$timed_out_flag" -eq 1 ] && echo true || echo false)" "$([ "$forced_cleanup_flag" -eq 1 ] && echo true || echo false)" >> "$safe/checks.txt"
    echo 'unresolvedCaptureSurvivor=true' >> "$safe/session.txt"
  elif [ "$timed_out_flag" -eq 1 ]; then
    status=124
    if [ "$forced_cleanup_flag" -eq 1 ]; then
      printf '%s forcedCleanup=true incomplete=true\n' "$label" >> "$safe/checks.txt"
    fi
  elif [ "$forced_cleanup_flag" -eq 1 ]; then
    status=123
    printf '%s forcedCleanup=true incomplete=true\n' "$label" >> "$safe/checks.txt"
  fi
  [ -f "$raw/$label.txt" ] || : > "$raw/$label.txt"
  printf '%s exit=%s elapsed=%s bytes=%s%s\n' "$label" "$status" "$((SECONDS-began))" "$(/usr/bin/stat -f %z "$raw/$label.txt")" "$fc_suffix" >> "$raw/checks.txt"
  # Labels are internal constants only. No arbitrary command output enters the manifest.
  printf '%s exit=%s elapsed=%s sinceStart=%s%s\n' "$label" "$status" "$((SECONDS-began))" "$((SECONDS-start))" "$fc_suffix" >> "$safe/checks.txt"
  if [ "$(/usr/bin/stat -f %z "$raw/$label.txt")" -ge 32768 ]; then
    printf '%s outputPossiblyTruncated=true\n' "$label" >> "$safe/checks.txt"
  fi
  return "$status"
}
capture_stdout_only() {
  if [ "${IN_BASELINE:-0}" = 1 ] && [ -f "$raw/baseline.stop" ]; then
    exit 143
  fi
  local label=$1 pid pid_start="" guard guard_start="" self_pid status=0 began=$SECONDS
  local budget_sec="${CAPTURE_BUDGET_SEC:-5}"
  shift
  self_pid=$(exec /bin/sh -c 'echo $PPID')
  local now_ms cap_budget_ms cap_deadline_ms rem_ms id_budget_ms watch_sec wait_ms
  now_ms=$(mono_now_ms)
  cap_budget_ms=$(/usr/bin/perl -e 'my $b = shift; $b = 5 unless defined $b && $b =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $b > 0; $b = 5 if $b > 5; print int($b * 1000);' "$budget_sec")
  cap_deadline_ms=$(( now_ms + cap_budget_ms ))
  if [ -n "${CAPTURE_DEADLINE_MS:-}" ] && [[ "${CAPTURE_DEADLINE_MS}" =~ ^[0-9]+$ ]]; then
    if [ "$CAPTURE_DEADLINE_MS" -lt "$cap_deadline_ms" ]; then
      cap_deadline_ms="$CAPTURE_DEADLINE_MS"
    fi
    cap_budget_ms=$(( cap_deadline_ms - now_ms ))
    if [ "$cap_budget_ms" -le 0 ]; then
      : > "$raw/$label.txt"
      : > "$raw/$label.stderr"
      : > "$raw/$label.timeout"
      : > "$raw/$label.skipped-expired"
      printf '%s exit=124 elapsed=0 bytes=0 stderrBytes=0 skippedExpired=true\n' "$label" >> "$raw/checks.txt"
      printf '%s exit=124 elapsed=0 sinceStart=%s skippedExpired=true\n' "$label" "$((SECONDS-start))" >> "$safe/checks.txt"
      return 124
    fi
  fi
  /bin/rm -f "$raw/$label.timeout" "$raw/$label.forced-cleanup" "$raw/$label.skipped-expired"
  printf '%s state=started sinceStart=%s\n' "$label" "$((SECONDS-start))" >> "$safe/checks.txt"
  _start_supervised_capture "$cap_deadline_ms" 32 "$raw/$label.txt" "$raw/$label.stderr" "$raw/$label.timeout" "$raw/$label.forced-cleanup" "$@"
  pid=$!
  active_capture_pid="$pid"
  local fast_ms=$(( cap_budget_ms < 80 ? cap_budget_ms : 80 ))
  local timed_out_flag=0 unresolved_flag=0 forced_cleanup_flag=0
  wait_bounded_ms "$pid" "$fast_ms" || :
  if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
    local completed_ms
    completed_ms=$(mono_now_ms)
    if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
      unresolved_flag=1
    fi
    if [ -f "$raw/$label.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
      forced_cleanup_flag=1
    fi
    if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$label.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
      timed_out_flag=1
      : > "$raw/$label.timeout"
    fi
    status="$WAIT_EXIT_CODE"
    active_capture_pid=; active_capture_lstart=
  else
  rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
  if [ "$rem_ms" -gt 0 ]; then
    id_budget_ms=$(( rem_ms < 400 ? rem_ms : 400 ))
    pid_start=$(pid_lstart_retry "$pid" "$id_budget_ms")
  fi
  active_capture_lstart="$pid_start"
  if [ -n "$pid_start" ]; then
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    [ "$rem_ms" -gt 0 ] || rem_ms=0
    watch_sec=$(/usr/bin/perl -e 'my $ms = shift; printf "%.3f", ($ms > 0 ? $ms / 1000.0 : 0);' "$rem_ms")
    (trap - INT TERM; /usr/bin/perl -MTime::HiRes=sleep -e 'my $b = shift; sleep($b) if defined $b && $b > 0;' "$watch_sec"; if [ "$(pid_lstart "$pid" 400)" = "$pid_start" ] && [ "$(pid_ppid "$pid" 400)" = "$self_pid" ]; then
       : > "$raw/$label.timeout"
       stop_tree "$pid" "$pid_start" "$self_pid" 1500
     fi) </dev/null >/dev/null 2>&1 & guard=$!
    active_guard_pid="$guard"
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    if [ "$rem_ms" -gt 0 ]; then
      id_budget_ms=$(( rem_ms < 300 ? rem_ms : 300 ))
      guard_start=$(pid_lstart_retry "$guard" "$id_budget_ms")
    fi
    active_guard_lstart="$guard_start"
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    wait_ms=$(( (rem_ms > 0 ? rem_ms : 0) + 1800 ))
    wait_bounded_ms "$pid" "$wait_ms" || :
    local completed_ms
    completed_ms=$(mono_now_ms)
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      timed_out_flag=1
      : > "$raw/$label.timeout"
      unresolved_captures+=("${pid}|${pid_start}|${self_pid}|${label}")
    else
      if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
        unresolved_flag=1
      fi
      if [ -f "$raw/$label.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
        forced_cleanup_flag=1
      fi
      if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$label.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
        timed_out_flag=1
        : > "$raw/$label.timeout"
      fi
      status="$WAIT_EXIT_CODE"
    fi
    active_capture_pid=; active_capture_lstart=
    stop_tree "$guard" "$guard_start" "$self_pid" 1500; wait_bounded "$guard" 10 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      unresolved_captures+=("${guard}|${guard_start}|${self_pid}|guard-${label}")
    fi
    active_guard_pid=; active_guard_lstart=
  else
    rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
    wait_ms=$(( (rem_ms > 0 ? rem_ms : 0) + 1800 ))
    wait_bounded_ms "$pid" "$wait_ms" || :
    local completed_ms
    completed_ms=$(mono_now_ms)
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      timed_out_flag=1
      : > "$raw/$label.timeout"
      printf '%s identityUnverifiedTimeout=true\n' "$label" >> "$safe/checks.txt"
      unresolved_captures+=("${pid}||${self_pid}|${label}")
    else
      if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
        unresolved_flag=1
      fi
      if [ -f "$raw/$label.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
        forced_cleanup_flag=1
      fi
      if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$label.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
        timed_out_flag=1
        : > "$raw/$label.timeout"
        printf '%s identityUnverifiedTimeout=true\n' "$label" >> "$safe/checks.txt"
      fi
      status="$WAIT_EXIT_CODE"
    fi
    active_capture_pid=; active_capture_lstart=
  fi
  fi
  [ ! -f "$raw/$label.timeout" ] || timed_out_flag=1
  [ ! -f "$raw/$label.forced-cleanup" ] || forced_cleanup_flag=1
  local fc_suffix=""
  if [ "$forced_cleanup_flag" -eq 1 ]; then
    fc_suffix=" forcedCleanup=true"
  fi
  if [ "$unresolved_flag" -eq 1 ]; then
    status=125
    printf '%s unresolvedOwner=true timedOut=%s forcedCleanup=%s\n' "$label" "$([ "$timed_out_flag" -eq 1 ] && echo true || echo false)" "$([ "$forced_cleanup_flag" -eq 1 ] && echo true || echo false)" >> "$safe/checks.txt"
    echo 'unresolvedCaptureSurvivor=true' >> "$safe/session.txt"
  elif [ "$timed_out_flag" -eq 1 ]; then
    status=124
    if [ "$forced_cleanup_flag" -eq 1 ]; then
      printf '%s forcedCleanup=true incomplete=true\n' "$label" >> "$safe/checks.txt"
    fi
  elif [ "$forced_cleanup_flag" -eq 1 ]; then
    status=123
    printf '%s forcedCleanup=true incomplete=true\n' "$label" >> "$safe/checks.txt"
  fi
  [ -f "$raw/$label.txt" ] || : > "$raw/$label.txt"
  [ -f "$raw/$label.stderr" ] || : > "$raw/$label.stderr"
  printf '%s exit=%s elapsed=%s bytes=%s stderrBytes=%s%s\n' "$label" "$status" "$((SECONDS-began))" "$(/usr/bin/stat -f %z "$raw/$label.txt")" "$(/usr/bin/stat -f %z "$raw/$label.stderr")" "$fc_suffix" >> "$raw/checks.txt"
  printf '%s exit=%s elapsed=%s sinceStart=%s%s\n' "$label" "$status" "$((SECONDS-began))" "$((SECONDS-start))" "$fc_suffix" >> "$safe/checks.txt"
  if [ "$(/usr/bin/stat -f %z "$raw/$label.txt")" -ge 32768 ]; then
    printf '%s outputPossiblyTruncated=true\n' "$label" >> "$safe/checks.txt"
  fi
  return "$status"
}
metadata() {
  # R62 B-F05: Bound both initial and final PlistBuddy version queries with a monotonic deadline
  # and process-group supervision so a stalled metadata reader never wedges finalization!
  local phase=$1 outer_dl_ms=${2:-} per_field_cap_ms=${3:-} key value rc=0 step_dl_ms now_ms tmp_out
  for key in CFBundleShortVersionString CFBundleVersion; do
    now_ms=$(mono_now_ms)
    if [ -n "$outer_dl_ms" ] && [[ "$outer_dl_ms" =~ ^[0-9]+$ ]]; then
      step_dl_ms="$outer_dl_ms"
      if [ -n "$per_field_cap_ms" ] && [[ "$per_field_cap_ms" =~ ^[0-9]+$ ]] && [ "$per_field_cap_ms" -gt 0 ]; then
        local capped_dl_ms=$(( now_ms + per_field_cap_ms ))
        if [ "$capped_dl_ms" -lt "$step_dl_ms" ]; then
          step_dl_ms="$capped_dl_ms"
        fi
      fi
    else
      step_dl_ms=$(( now_ms + ${INIT_META_TIMEOUT_MS:-5000} ))
    fi
    tmp_out="$raw/metadata-${phase}-${key}.txt"
    /bin/rm -f "$tmp_out"
    rc=0
    run_packaging_step_bounded_out "$step_dl_ms" "$tmp_out" "$PLISTBUDDY_BIN" -c "Print :$key" "$app/Contents/Info.plist" || rc=$?
    if [ "$rc" -eq 0 ]; then
      value=$(/usr/bin/tr -d '\r\n' < "$tmp_out" 2>/dev/null || true)
      if [[ "$value" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]]; then
        printf '%s.%s=%s\n' "$phase" "$key" "$value" >> "$safe/session.txt"
      else
        printf '%s.%s=unknown\n' "$phase" "$key" >> "$safe/session.txt"
      fi
    else
      printf '%s.%s=unavailable\n' "$phase" "$key" >> "$safe/session.txt"
      printf 'metadata-%s-%s exit=%s\n' "$phase" "$key" "$rc" >> "$safe/checks.txt"
      printf 'metadata-%s-%s exit=%s\n' "$phase" "$key" "$rc" >> "$raw/checks.txt"
      if [ "$rc" -eq 124 ]; then
        printf 'metadataTimeout=true\nmetadataTimeoutStage=metadata-%s-%s\n' "$phase" "$key" >> "$safe/session.txt"
      elif [ "$rc" -eq 123 ]; then
        printf 'metadataForcedCleanup=true\n' >> "$safe/session.txt"
        printf 'packagingForcedCleanup=true stage=metadata-%s-%s\n' "$phase" "$key" >> "$raw/checks.txt"
      elif [ "$rc" -eq 125 ]; then
        pkg_unresolved=1
        printf 'metadataUnresolvedOwner=true\nunresolvedCaptureSurvivor=true\n' >> "$safe/session.txt"
        printf 'packagingUnresolvedOwner=true stage=metadata-%s-%s\n' "$phase" "$key" >> "$raw/checks.txt"
      fi
    fi
  done
}
# B22-44 & B33-30: Helper verifying a capture exited 0, did not time out, did not require forced
# descendant cleanup, and was not truncated at 32 KiB.
_capture_complete_ok() {
  local lbl=$1 rc=$2
  [ "$rc" -eq 0 ] && [ ! -f "$raw/$lbl.timeout" ] && [ ! -f "$raw/$lbl.forced-cleanup" ] && [ -f "$raw/$lbl.txt" ] && [ "$(/usr/bin/stat -f %z "$raw/$lbl.txt" 2>/dev/null || echo 32768)" -lt 32768 ]
}
_capture_failure_status() {
  local lbl=$1 rc=$2
  if [ -f "$raw/$lbl.timeout" ] || [ "$rc" -eq 124 ] || [ -f "$raw/$lbl.forced-cleanup" ] || [ "$rc" -eq 123 ]; then
    printf 'partial'
  elif [ -f "$raw/$lbl.txt" ] && [ "$(/usr/bin/stat -f %z "$raw/$lbl.txt" 2>/dev/null || echo 0)" -ge 32768 ]; then
    printf 'partial'
  else
    printf 'unknown'
  fi
}
baseline() {
  trap 'drain_unresolved_captures "$raw/baseline-survivors.txt" ""' EXIT
  trap 'drain_unresolved_captures "$raw/baseline-survivors.txt" ""; exit 143' INT TERM
  IN_BASELINE=1
  local framework="$app/Contents/Frameworks/Sparkle.framework" component i=0 cap_rc=0 baseline_all_ok=1
  cap_rc=0; capture system /usr/bin/sw_vers || cap_rc=$?
  if _capture_complete_ok system "$cap_rc"; then
    /usr/bin/awk '$1 ~ /^(ProductVersion:|BuildVersion:)$/ && $2 ~ /^[0-9A-Za-z.]+$/ { print $1 " " $2 }' "$raw/system.txt" >> "$safe/environment.txt"
  else
    baseline_all_ok=0
    printf 'system=%s\n' "$(_capture_failure_status system "$cap_rc")" >> "$safe/environment.txt"
  fi
  cap_rc=0; capture architecture /usr/bin/uname -m || cap_rc=$?
  if _capture_complete_ok architecture "$cap_rc"; then
    /usr/bin/awk '/^(arm64|x86_64)$/ { print "architecture=" $0 }' "$raw/architecture.txt" >> "$safe/environment.txt"
  else
    baseline_all_ok=0
    printf 'architecture=%s\n' "$(_capture_failure_status architecture "$cap_rc")" >> "$safe/environment.txt"
  fi
  cap_rc=0; capture disk /bin/df -k "$app" || cap_rc=$?
  if _capture_complete_ok disk "$cap_rc"; then
    /usr/bin/awk 'NR==2 && $4 ~ /^[0-9]+$/ { print "diskAvailableKiB=" $4 }' "$raw/disk.txt" >> "$safe/environment.txt"
  else
    baseline_all_ok=0
    printf 'diskAvailableKiB=%s\n' "$(_capture_failure_status disk "$cap_rc")" >> "$safe/environment.txt"
  fi
  cap_rc=0; capture attributes /bin/ls -ldeO@ "$app" || cap_rc=$?
  _capture_complete_ok attributes "$cap_rc" || baseline_all_ok=0
  cap_rc=0; capture quarantine /usr/bin/xattr -p com.apple.quarantine "$app" || cap_rc=$?
  if [ -f "$raw/quarantine.timeout" ] || [ -f "$raw/quarantine.forced-cleanup" ] || [ "$cap_rc" -eq 123 ] || [ "$cap_rc" -eq 125 ] || [ "$(/usr/bin/stat -f %z "$raw/quarantine.txt" 2>/dev/null || echo 32768)" -ge 32768 ]; then
    baseline_all_ok=0
  fi
  cap_rc=0; capture sparkle-version /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$framework/Resources/Info.plist" || cap_rc=$?
  if _capture_complete_ok sparkle-version "$cap_rc"; then
    /usr/bin/awk '/^[0-9]+(\.[0-9]+){1,3}$/ { print "sparkleVersion=" $0 }' "$raw/sparkle-version.txt" >> "$safe/environment.txt"
  else
    baseline_all_ok=0
    printf 'sparkleVersion=%s\n' "$(_capture_failure_status sparkle-version "$cap_rc")" >> "$safe/environment.txt"
  fi
  for component in "$app" "$framework" "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework/Versions/B/XPCServices/Installer.xpc"; do
    cap_rc=0; capture "signature-$i" /usr/bin/codesign -dvvv -r- "$component" || cap_rc=$?
    if _capture_complete_ok "signature-$i" "$cap_rc"; then
      /usr/bin/awk -v component="$i" '
        /^Signature=adhoc$/ { print "component=" component " signature=adhoc" }
        /^CDHash=[0-9a-f]+$/ { print "component=" component " " $0 }
        /^TeamIdentifier=[A-Za-z0-9]+$/ { print "component=" component " " $0 }
      ' "$raw/signature-$i.txt" >> "$safe/signatures.txt"
    else
      baseline_all_ok=0
      printf 'component=%s signature=%s\n' "$i" "$(_capture_failure_status "signature-$i" "$cap_rc")" >> "$safe/signatures.txt"
    fi
    cap_rc=0; capture "integrity-$i" /usr/bin/codesign --verify --strict "$component" || cap_rc=$?
    if [ -f "$raw/integrity-$i.timeout" ] || [ -f "$raw/integrity-$i.forced-cleanup" ] || [ "$cap_rc" -eq 123 ] || [ "$cap_rc" -eq 125 ] || [ "$(/usr/bin/stat -f %z "$raw/integrity-$i.txt" 2>/dev/null || echo 32768)" -ge 32768 ]; then
      baseline_all_ok=0
    fi
    cap_rc=0; capture "permissions-$i" /bin/ls -ldeO@ "$component" || cap_rc=$?
    _capture_complete_ok "permissions-$i" "$cap_rc" || baseline_all_ok=0
    i=$((i+1))
  done
  cap_rc=0; capture entitlements /usr/bin/codesign -d --entitlements :- "$app" || cap_rc=$?
  if [ -f "$raw/entitlements.timeout" ] || [ -f "$raw/entitlements.forced-cleanup" ] || [ "$cap_rc" -eq 123 ] || [ "$cap_rc" -eq 125 ] || [ "$(/usr/bin/stat -f %z "$raw/entitlements.txt" 2>/dev/null || echo 32768)" -ge 32768 ]; then
    baseline_all_ok=0
  fi
  # Metadata only; no crash contents or arbitrary home-directory search.
  # B9-53 & B22: Share the exact `.ips`/`.crash` suffix filters with `artifacts_and_crashes()` and
  # count complete NUL-delimited records (`-print0`) so non-crash files like `FluxMarkdown.log` are
  # excluded and filenames containing embedded newlines never double-count!
  if capture_stdout_only crash-index /usr/bin/find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -type f -mmin -10 \( -name 'Updater*.ips' -o -name 'Autoupdate*.ips' -o -name 'FluxMarkdown*.ips' -o -name 'Updater*.crash' -o -name 'Autoupdate*.crash' -o -name 'FluxMarkdown*.crash' \) -print0; then
    local crash_idx_bytes=0
    crash_idx_bytes=$(/usr/bin/stat -f %z "$raw/crash-index.txt" 2>/dev/null || echo 32768)
    if [ "$crash_idx_bytes" -lt 32768 ]; then
      local crash_count_out=""
      if crash_count_out=$(/usr/bin/perl -e '
        use strict;
        use warnings;
        use Fcntl qw(:DEFAULT :mode);
        my ($path, $expected_max) = @ARGV;
        $expected_max = 32768 unless defined $expected_max;
        sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or exit 2;
        my @st = stat($fh);
        if (!@st || !S_ISREG($st[2])) {
          close($fh);
          exit 2;
        }
        my $size = $st[7];
        if ($size >= $expected_max) {
          close($fh);
          exit 3;
        }
        my $data = "";
        while (1) {
          my $n = sysread($fh, my $buf, 8192);
          if (!defined $n) {
            next if $!{EINTR};
            close($fh);
            exit 2;
          }
          last if $n == 0;
          $data .= $buf;
          if (length($data) >= $expected_max) {
            close($fh);
            exit 3;
          }
        }
        close($fh) or exit 2;
        if (length($data) != $size) {
          exit 2;
        }
        if (length($data) == 0) {
          print "0\n";
          exit 0;
        }
        # Any non-empty `-print0` capture not ending in NUL is truncated/incomplete.
        if (substr($data, -1) ne "\0") {
          exit 3;
        }
        my @recs = grep { length($_) > 0 } split(/\0/, $data);
        print scalar(@recs), "\n";
        exit 0;
      ' -- "$raw/crash-index.txt" 32768 2>/dev/null); then
        printf 'recentCrashMetadataRecords=%s\n' "$crash_count_out" >> "$safe/environment.txt"
      else
        local cc_rc=$?
        baseline_all_ok=0
        if [ "$cc_rc" -eq 3 ]; then
          echo 'recentCrashMetadataRecords=truncated' >> "$safe/environment.txt"
        else
          echo 'recentCrashMetadataRecords=unavailable' >> "$safe/environment.txt"
        fi
      fi
    else
      baseline_all_ok=0
      echo 'recentCrashMetadataRecords=truncated' >> "$safe/environment.txt"
    fi
  else
    baseline_all_ok=0
    echo 'recentCrashMetadataRecords=unavailable' >> "$safe/environment.txt"
  fi
  if [ "${#unresolved_captures[@]}" -gt 0 ]; then
    baseline_all_ok=0
  fi
  drain_unresolved_captures "$safe/checks.txt" "$safe/session.txt"
  : > "$raw/baseline.finished"
  if [ "$baseline_all_ok" -eq 1 ]; then
    : > "$raw/baseline.complete"
  fi
}
artifacts_and_crashes() {
  local dl_ms=${1:-} candidate i=0 before after hash cp_rc=0
  local cache_root="$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle"
  local crash_root="$HOME/Library/Logs/DiagnosticReports"
  # B27-45 & R62 B-F05: Use NUL-delimited `-print0` / `read -r -d ''` and bound ALL final
  # artifact/crash probes by the shared finalization deadline (`CAPTURE_DEADLINE_MS`).
  if CAPTURE_DEADLINE_MS="$dl_ms" capture_stdout_only archive-index /usr/bin/find "$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle" -maxdepth 6 -type f -mmin -10 \( -name '*.dmg' -o -name '*.zip' \) -print0; then
    while IFS= read -r -d '' candidate && [ "$i" -lt 2 ]; do
      case "$candidate" in "$cache_root"/*) ;; *) continue;; esac
      [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
      before=$(/usr/bin/stat -f '%z:%m' "$candidate" 2>/dev/null) || continue
      # Never hash an unbounded file; a stable hash is still only a candidate archive.
      [ "${before%%:*}" -le 268435456 ] || continue
      if CAPTURE_DEADLINE_MS="$dl_ms" capture "archive-$i-hash" /usr/bin/shasum -a 256 "$candidate"; then
        after=$(/usr/bin/stat -f '%z:%m' "$candidate" 2>/dev/null)
        hash=$(/usr/bin/awk 'length($1)==64 && $1 ~ /^[0-9a-f]+$/ {print $1}' "$raw/archive-$i-hash.txt")
        if [ "$before" = "$after" ] && [ -n "$hash" ]; then
          printf 'candidate=%s bytes=%s sha256=%s completeness=unconfirmed ownership=app-cache\n' "$i" "${before%%:*}" "$hash" >> "$safe/artifacts.txt"
        fi
      fi
      i=$((i+1))
    done < "$raw/archive-index.txt"
  fi
  if CAPTURE_DEADLINE_MS="$dl_ms" capture_stdout_only final-crash-index /usr/bin/find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -type f -mmin -10 \( -name 'Updater*.ips' -o -name 'Autoupdate*.ips' -o -name 'FluxMarkdown*.ips' -o -name 'Updater*.crash' -o -name 'Autoupdate*.crash' -o -name 'FluxMarkdown*.crash' \) -print0; then
    i=0
    while IFS= read -r -d '' candidate && [ "$i" -lt 3 ]; do
      case "$candidate" in "$crash_root"/*) ;; *) continue;; esac
      [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
      cp_rc=0; CAPTURE_DEADLINE_MS="$dl_ms" capture "crash-$i-prefix" /usr/bin/head -c 30000 "$candidate" || cp_rc=$?
      if _capture_complete_ok "crash-$i-prefix" "$cp_rc"; then
        /usr/bin/awk -v candidate="$i" '
          match($0,/EXC_[A-Z_]+/) { x=substr($0,RSTART,RLENGTH); if (x ~ /^(EXC_BAD_ACCESS|EXC_BAD_INSTRUCTION|EXC_ARITHMETIC|EXC_EMULATION|EXC_SOFTWARE|EXC_BREAKPOINT|EXC_SYSCALL|EXC_MACH_SYSCALL|EXC_RPC_ALERT|EXC_CRASH|EXC_RESOURCE|EXC_GUARD|EXC_CORPSE_NOTIFY)$/) print "candidate=" candidate " exception=" x }
          /"namespace"[ ]*:/ { x=$0; sub(/^.*"namespace"[ ]*:[ ]*"/,"",x); sub(/".*$/,"",x); if (x ~ /^(SIGNAL|CODESIGNING|DYLD|WATCHDOG|RUNNINGBOARD|TCC)$/) print "candidate=" candidate " namespace=" x }
        ' "$raw/crash-$i-prefix.txt" >> "$safe/crashes.txt"
      else
        printf 'candidate=%s status=%s\n' "$i" "$(_capture_failure_status "crash-$i-prefix" "$cp_rc")" >> "$safe/crashes.txt"
      fi
      i=$((i+1))
    done < "$raw/final-crash-index.txt"
  fi
}
finalize() {
  [ "$finished" = 0 ] || return
  finished=1
  trap '' INT TERM
  # Record observation end before cleanup so observationElapsed excludes stream/baseline teardown (B12-27).
  if [ -n "${observe_start_ms:-}" ] && [ -z "${observe_end_ms:-}" ]; then
    observe_end_ms=$(mono_now_ms)
  fi
  # B13-29: Quiesce and reap any in-flight wait helper + foreground capture + watchdog pair BEFORE final evidence collection!
  if [ -n "$active_wait_pid" ]; then
    kill -TERM "$active_wait_pid" 2>/dev/null || :
    wait "$active_wait_pid" 2>/dev/null || :
  fi
  active_wait_pid=
  if [ -n "$active_capture_pid" ]; then
    if [ -z "$active_capture_lstart" ] && [ "$(pid_ppid "$active_capture_pid" 400)" = "$$" ]; then
      active_capture_lstart=$(pid_lstart "$active_capture_pid" 400)
    fi
    stop_tree "$active_capture_pid" "$active_capture_lstart" "$$"
    wait_bounded "$active_capture_pid" 15 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      echo 'captureCleanupTimeout=true' >> "$safe/session.txt"
    fi
  fi
  active_capture_pid=; active_capture_lstart=
  if [ -n "$active_guard_pid" ]; then
    if [ -z "$active_guard_lstart" ] && [ "$(pid_ppid "$active_guard_pid" 400)" = "$$" ]; then
      active_guard_lstart=$(pid_lstart "$active_guard_pid" 400)
    fi
    stop_tree "$active_guard_pid" "$active_guard_lstart" "$$"
    wait_bounded "$active_guard_pid" 15 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      echo 'guardCleanupTimeout=true' >> "$safe/session.txt"
    fi
  fi
  active_guard_pid=; active_guard_lstart=
  # B14-16 & B15-20: Drain retained timed-out captures before final collection!
  drain_unresolved_captures "$safe/checks.txt" "$safe/session.txt"
  # B28-36: Classify EVERY stream exit (startup, main loop, finalize) through one helper so exit
  # 125 or a missing `.quiesced` marker ALWAYS records streamCleanupUnresolved & unresolvedCleanupOwnership!
  if [ -n "$stream_pid" ] && [ "$stream_dead" = 0 ]; then
    # B15-21 & B22-40: Signal stop-file channel FIRST and wait the supervisor's full drain window
    # (3.5s) before escalating to stop_tree so its owned process group drains completely!
    : > "$raw/stream.stop"
    wait_bounded_ms "$stream_pid" 3500 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      if [ -n "$stream_lstart" ]; then
        stop_tree "$stream_pid" "$stream_lstart" "$$"
      fi
      wait_bounded_ms "$stream_pid" 1500 || :
    fi
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      echo 'streamCleanupTimeout=true' >> "$safe/session.txt"
      echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
    else
      classify_stream_exit "$WAIT_EXIT_CODE" finalize
    fi
  fi
  stream_pid=; stream_lstart=
  if [ -n "$baseline_pid" ]; then
    : > "$raw/baseline.stop"
    stop_tree "$baseline_pid" "$baseline_lstart" "$$"
    wait_bounded "$baseline_pid" 15 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      echo 'baselineCleanupTimeout=true' >> "$safe/session.txt"
    fi
  fi
  baseline_pid=; baseline_lstart=
  local obs_elapsed=0
  if [ -n "${observe_start_ms:-}" ] && [ -n "${observe_end_ms:-}" ]; then
    obs_elapsed=$(( (observe_end_ms - observe_start_ms + 500) / 1000 ))
  elif [ -n "${observe_start:-}" ]; then
    obs_elapsed=$((SECONDS - observe_start))
  fi
  printf 'stop=%s\nelapsed=%s\nobservationElapsed=%s\nobservationSamples=%s\nendUTC=%s\nbaselineFinished=%s\nbaselineComplete=%s\n' "$stop_reason" "$((SECONDS-start))" "$obs_elapsed" "${sample:-0}" "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$([ -f "$raw/baseline.finished" ] && echo yes || echo no)" "$([ -f "$raw/baseline.complete" ] && echo yes || echo no)" >> "$safe/session.txt"
  if [ -f "$raw/events.log" ] && [ "$(/usr/bin/stat -f %z "$raw/events.log")" -ge 8388608 ]; then
    echo 'streamOutputLimit=true' >> "$safe/session.txt"
  fi
  # R45 F-10, R47 F-04 & R62 B-F05: Validate FLUX_PACKAGING_TIMEOUT_MS and start the shared
  # finalization deadline BEFORE final metadata collection and artifact/crash probes so a stalled
  # PlistBuddy or artifact scan can never hang finalize() indefinitely!
  local pkg_budget_ms=12000
  local raw_pkg_ms="${FLUX_PACKAGING_TIMEOUT_MS:-}"
  if [ -n "$raw_pkg_ms" ]; then
    if [[ "$raw_pkg_ms" =~ ^[0-9]{1,9}$ ]] && [ "$((10#$raw_pkg_ms))" -ge 1 ] && [ "$((10#$raw_pkg_ms))" -le 600000 ]; then
      pkg_budget_ms=$((10#$raw_pkg_ms))
    else
      printf 'WARN: invalid FLUX_PACKAGING_TIMEOUT_MS=%s; falling back to %s ms\n' "$raw_pkg_ms" "$pkg_budget_ms" >&2
      printf 'packagingTimeoutInvalid=yes\npackagingTimeoutFallbackMs=%s\n' "$pkg_budget_ms" >> "$safe/session.txt"
    fi
  fi
  local pkg_dl_ms=$(( $(mono_now_ms) + pkg_budget_ms ))
  local pkg_unresolved=0
  local pkg_pgid_file="$raw/packaging-unresolved-pgids.txt"
  /bin/rm -f "$pkg_pgid_file"
  export FLUX_PKG_UNRESOLVED_PGID_FILE="$pkg_pgid_file"
  local meta_field_cap_ms=$(( pkg_budget_ms / 4 ))
  [ "$meta_field_cap_ms" -gt 2000 ] && meta_field_cap_ms=2000
  metadata final "$pkg_dl_ms" "$meta_field_cap_ms"
  artifacts_and_crashes "$pkg_dl_ms"
  # JXA is supplied by macOS. Both passes open with O_NOFOLLOW + fstat(S_ISREG) + bounded single-handle reads.
  # R46 F-21: Pass the shared finalization deadline `CAPTURE_DEADLINE_MS="$pkg_dl_ms"` into ALL
  # finalization captures so no new capture runs past expiry!
  if CAPTURE_DEADLINE_MS="$pkg_dl_ms" capture_stdout_only incident-summary /usr/bin/osascript -l JavaScript - "$HOME/Library/Application Support/FluxMarkdown/error-incidents.json" "$start_epoch" <<'JXA'
ObjC.import('Foundation');
ObjC.bindFunction('open', ['int', ['string', 'int', 'int']]);
ObjC.bindFunction('fstat', ['int', ['int', 'void*']]);
function readRegularLimited(path, maxBytes) {
  // Single handle: O_RDONLY | O_NONBLOCK (0x4) | O_NOFOLLOW (0x100)
  var fd = $.open(path, 0x0104, 0);
  if (fd < 0) throw Error('incident store unavailable or symlink');
  var fh = $.NSFileHandle.alloc.initWithFileDescriptorCloseOnDealloc(fd, true);
  try {
    var buf = $.NSMutableData.dataWithLength(256);
    if ($.fstat(fd, buf.mutableBytes) !== 0) throw Error('fstat failed');
    var b64 = ObjC.unwrap(buf.base64EncodedStringWithOptions(0));
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var bytes = [];
    for (var i = 0; i < 8; i += 4) {
      var c0 = chars.indexOf(b64[i]), c1 = chars.indexOf(b64[i+1]), c2 = chars.indexOf(b64[i+2]), c3 = chars.indexOf(b64[i+3]);
      bytes.push((c0 << 2) | (c1 >> 4));
      bytes.push(((c1 & 15) << 4) | (c2 >> 2));
      bytes.push(((c2 & 3) << 6) | c3);
    }
    var st_mode = bytes[4] | (bytes[5] << 8);
    if ((st_mode & 0xF000) !== 0x8000) throw Error('incident store is not a regular file');
    var data = fh.readDataOfLength(maxBytes + 1);
    if (Number(data.length) > maxBytes) throw Error('incident store oversized');
    var text = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
    if (!text || text.isNil()) throw Error('incident store encoding invalid');
    return ObjC.unwrap(text);
  } finally {
    fh.closeFile;
  }
}
function run(args) {
  var items = JSON.parse(readRegularLimited(args[0], 65536));
  if (!Array.isArray(items) || items.length > 100) throw Error('invalid incident store');
  var domains=['SUSparkleErrorDomain','NSCocoaErrorDomain','NSPOSIXErrorDomain','NSURLErrorDomain','NSOSStatusErrorDomain','other'];
  var result = items.filter(function(x) {return x.kind==='update' && typeof x.date==='number' && isFinite(x.date) && x.date+978307200>=Number(args[1])-2 && x.date+978307200<=Date.now()/1000+2;}).map(function(x) {
    var out={timeUTC:new Date((x.date+978307200)*1000).toISOString()};
    if (typeof x.id==='string' && /^[0-9a-f-]{36}$/i.test(x.id)) out.incident=x.id;
    if (x.environment) ['appVersion','targetVersion','appBuild','macOS','macOSBuild','architecture'].forEach(function(k) {
      var v=x.environment[k];
      if (typeof v==='string' && v.length<=32 && /^(\d+(\.\d+){0,3}|\d+[A-Z]\d+[a-z]?|arm64|x86_64)$/.test(v)) out[k]=v;
    });
    out.codes=Array.isArray(x.codes) ? x.codes.slice(0,8).filter(function(c) {return domains.indexOf(c.domain)>=0 && typeof c.code==='number' && isFinite(c.code) && Math.floor(c.code)===c.code;}).map(function(c) {return {domain:c.domain,code:c.code};}) : [];
    if (x.updateSession && Array.isArray(x.updateSession.events)) {
      var stages=['observationStarted','checkStarted','appcastLoaded','updateFound','noUpdate','downloadStarted','downloadCompleted','downloadFailed','cancelled','extractionStarted','extractionCompleted','installHandoff','failed','cycleFinished'];
      out.stages=x.updateSession.events.slice(-32).filter(function(e) {
        return stages.indexOf(e.stage)>=0 && typeof e.elapsed==='number' && isFinite(e.elapsed) && e.elapsed>=0 && e.elapsed<=604800;
      }).map(function(e) { return {stage:e.stage,elapsed:e.elapsed}; });
    }
    return out;
  });
  return JSON.stringify({matchingIncidents:result});
}
JXA
  then
    local inc_val_js="$raw/incident-validator.js"
    cat > "$inc_val_js" <<'JXA_VALID'
ObjC.import('Foundation');
ObjC.bindFunction('open', ['int', ['string', 'int', 'int']]);
ObjC.bindFunction('fstat', ['int', ['int', 'void*']]);
function readRegularLimited(path, maxBytes) {
  var fd = $.open(path, 0x0104, 0);
  if (fd < 0) throw Error('unavailable or symlink');
  var fh = $.NSFileHandle.alloc.initWithFileDescriptorCloseOnDealloc(fd, true);
  try {
    var buf = $.NSMutableData.dataWithLength(256);
    if ($.fstat(fd, buf.mutableBytes) !== 0) throw Error('fstat failed');
    var b64 = ObjC.unwrap(buf.base64EncodedStringWithOptions(0));
    var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    var bytes = [];
    for (var i = 0; i < 8; i += 4) {
      var c0 = chars.indexOf(b64[i]), c1 = chars.indexOf(b64[i+1]), c2 = chars.indexOf(b64[i+2]), c3 = chars.indexOf(b64[i+3]);
      bytes.push((c0 << 2) | (c1 >> 4));
      bytes.push(((c1 & 15) << 4) | (c2 >> 2));
      bytes.push(((c2 & 3) << 6) | c3);
    }
    var st_mode = bytes[4] | (bytes[5] << 8);
    if ((st_mode & 0xF000) !== 0x8000) throw Error('not regular file');
    var data = fh.readDataOfLength(maxBytes + 1);
    if (Number(data.length) > maxBytes) throw Error('invalid size');
    var text = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
    if (!text || text.isNil()) throw Error('encoding invalid');
    return ObjC.unwrap(text);
  } finally {
    fh.closeFile;
  }
}
function run(args) {
  var parsed = JSON.parse(readRegularLimited(args[0], 32768));
  if (!parsed || typeof parsed !== 'object' || !Array.isArray(parsed.matchingIncidents)) throw Error('invalid shape');
  return JSON.stringify({ matchingIncidents: parsed.matchingIncidents });
}
JXA_VALID
    local val_rc=0
    run_packaging_step_bounded_out "$pkg_dl_ms" "$raw/incident-summary.validated.json" /usr/bin/osascript -l JavaScript "$inc_val_js" "$raw/incident-summary.txt" || val_rc=$?
    if [ "$val_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=validate-incidents\n' >> "$raw/checks.txt"; fi
    if [ "$val_rc" -eq 125 ]; then
      pkg_unresolved=1
      printf 'packagingUnresolvedOwner=true stage=validate-incidents\n' >> "$raw/checks.txt"
      /bin/rm -f "$safe/incidents.json"
      printf 'incidentsSummaryUnavailable=true\nincidentsSummaryUnresolvedOwner=true\nincidentsValidateStage=validate-incidents\nincidentsValidateExit=%s\n' "$val_rc" >> "$safe/session.txt"
      printf 'incidentsSummaryUnavailable=true stage=validate-incidents exit=%s\n' "$val_rc" >> "$safe/checks.txt"
    elif [ "$val_rc" -eq 0 ]; then
      # B-14 & R45 F-10: Copy validated incidents JSON via bounded process-group step into a private
      # staging file with byte-for-byte comparison BEFORE atomic rename into shareable/.
      local inc_tmp="$raw/incidents.json.staged.$$"
      local cp_rc=0 cmp_rc=0
      /bin/rm -f "$inc_tmp"
      run_packaging_step_bounded "$pkg_dl_ms" "${FLUX_CP_BIN:-/bin/cp}" "$raw/incident-summary.validated.json" "$inc_tmp" || cp_rc=$?
      if [ "$cp_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=copy-incidents\n' >> "$raw/checks.txt"; fi
      if [ "$cp_rc" -eq 125 ]; then
        pkg_unresolved=1
        printf 'packagingUnresolvedOwner=true stage=copy-incidents\n' >> "$raw/checks.txt"
        /bin/rm -f "$safe/incidents.json"
        printf 'incidentsSummaryUnavailable=true\nincidentsSummaryUnresolvedOwner=true\nincidentsCopyExit=%s\n' "$cp_rc" >> "$safe/session.txt"
        printf 'incidentsSummaryUnavailable=true exit=%s\n' "$cp_rc" >> "$safe/checks.txt"
      elif [ "$cp_rc" -eq 0 ]; then
        run_packaging_step_bounded "$pkg_dl_ms" /usr/bin/cmp -s "$raw/incident-summary.validated.json" "$inc_tmp" || cmp_rc=$?
        if [ "$cmp_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=cmp-incidents\n' >> "$raw/checks.txt"; fi
        if [ "$cmp_rc" -eq 125 ]; then
          pkg_unresolved=1
          printf 'packagingUnresolvedOwner=true stage=cmp-incidents\n' >> "$raw/checks.txt"
          /bin/rm -f "$safe/incidents.json"
          printf 'incidentsSummaryUnavailable=true\nincidentsSummaryUnresolvedOwner=true\nincidentsCopyExit=%s\n' "$cmp_rc" >> "$safe/session.txt"
          printf 'incidentsSummaryUnavailable=true exit=%s\n' "$cmp_rc" >> "$safe/checks.txt"
        elif [ "$cmp_rc" -eq 0 ] && /bin/mv -f "$inc_tmp" "$safe/incidents.json"; then
          :
        else
          /bin/rm -f "$inc_tmp" "$safe/incidents.json"
          printf 'incidentsSummaryUnavailable=true\nincidentsCopyExit=%s\n' "$cmp_rc" >> "$safe/session.txt"
          printf 'incidentsSummaryUnavailable=true exit=%s\n' "$cmp_rc" >> "$safe/checks.txt"
        fi
      else
        /bin/rm -f "$inc_tmp" "$safe/incidents.json"
        printf 'incidentsSummaryUnavailable=true\nincidentsCopyExit=%s\n' "$cp_rc" >> "$safe/session.txt"
        printf 'incidentsSummaryUnavailable=true exit=%s\n' "$cp_rc" >> "$safe/checks.txt"
      fi
    elif [ "$val_rc" -eq 124 ]; then
      /bin/rm -f "$safe/incidents.json"
      printf 'incidentsSummaryUnavailable=true\nincidentsSummaryTimeout=true\nincidentsValidateStage=validate-incidents\nincidentsValidateExit=%s\n' "$val_rc" >> "$safe/session.txt"
      printf 'incidentsSummaryUnavailable=true stage=validate-incidents exit=%s\n' "$val_rc" >> "$safe/checks.txt"
    else
      # R46 F-22: Record allowlisted validation stage, unavailable flag, and actual exit status
      # for EVERY failed validator outcome (including status 1 and forced cleanup 123), keeping
      # invalid incidents.json out of shareable/.
      /bin/rm -f "$safe/incidents.json"
      printf 'incidentsSummaryUnavailable=true\nincidentsValidateStage=validate-incidents\nincidentsValidateExit=%s\n' "$val_rc" >> "$safe/session.txt"
      if [ "$val_rc" -eq 123 ]; then
        printf 'incidentsSummaryForcedCleanup=true\n' >> "$safe/session.txt"
      fi
      printf 'incidentsSummaryUnavailable=true stage=validate-incidents exit=%s\n' "$val_rc" >> "$safe/checks.txt"
    fi
  fi
  CAPTURE_DEADLINE_MS="$pkg_dl_ms" capture final-integrity /usr/bin/codesign --verify --deep --strict "$app" || :
  CAPTURE_DEADLINE_MS="$pkg_dl_ms" capture_process_snapshot final-processes || :
  # B15-20: Drain ANY timed-out captures from final collection BEFORE freezing shareable/!
  drain_unresolved_captures "$safe/checks.txt" "$safe/session.txt"
  allowed=","
  if [ -f "$raw/pids.txt" ]; then allowed=",$(/usr/bin/sort -un "$raw/pids.txt" | /usr/bin/tr '\n' ',')"; fi
  # B26-22 & R45 F-10: Stage events.txt in a private temporary file under the shared finalization
  # deadline, check summarize exit status AND verify complete header/footer format BEFORE renaming
  # into shareable/. On timeout/failure publish a deliberate unavailable record (retaining temp
  # file on unresolved exit 125).
  local events_tmp="$raw/events.txt.staged.$$"
  local events_unavail_tmp="$raw/events.unavail.staged.$$"
  local sum_rc=0 events_ready=0
  /bin/rm -f "$events_tmp" "$events_unavail_tmp"
  if declare -F run_packaging_step_bounded_out >/dev/null 2>&1 && [ -n "${pkg_dl_ms:-}" ]; then
    run_packaging_step_bounded_out "$pkg_dl_ms" "$events_tmp" /usr/bin/env "FLUX_DIAG_ALLOWED=$allowed" "FLUX_DIAG_APP=$app" "${FLUX_AWK_BIN:-/usr/bin/awk}" "$FLUX_SUMMARIZE_AWK" "$raw/events.log" || sum_rc=$?
    if [ "$sum_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=summarize-events\n' >> "$raw/checks.txt"; fi
    if [ "$sum_rc" -eq 125 ]; then
      pkg_unresolved=1
      printf 'packagingUnresolvedOwner=true stage=summarize-events\n' >> "$raw/checks.txt"
    fi
  else
    summarize "$raw/events.log" "$allowed" "$app" > "$events_tmp" || sum_rc=$?
  fi
  if [ "$sum_rc" -eq 0 ] \
    && [ -s "$events_tmp" ] \
    && /usr/bin/head -n 1 "$events_tmp" | /usr/bin/grep -qx 'format=1' \
    && /usr/bin/tail -n 1 "$events_tmp" | /usr/bin/grep -qx 'absenceDoesNotProveNonexistence=true' \
    && /bin/mv -f "$events_tmp" "$safe/events.txt"; then
    events_ready=1
  else
    if [ "$sum_rc" -ne 125 ]; then
      /bin/rm -f "$events_tmp"
    fi
    printf 'eventsSummaryUnavailable=true\neventsSummaryExit=%s\n' "$sum_rc" >> "$safe/session.txt"
    if [ "$sum_rc" -eq 124 ]; then
      printf 'eventsSummaryTimeout=true\n' >> "$safe/session.txt"
    elif [ "$sum_rc" -eq 125 ]; then
      printf 'eventsSummaryUnresolvedOwner=true\n' >> "$safe/session.txt"
    fi
    printf 'eventsSummaryUnavailable=true exit=%s\n' "$sum_rc" >> "$safe/checks.txt"
    if printf 'format=1\noutcome=summary-unavailable\neventsSummaryUnavailable=true\nabsenceDoesNotProveNonexistence=true\n' > "$events_unavail_tmp" \
      && /bin/mv -f "$events_unavail_tmp" "$safe/events.txt"; then
      :
    else
      /bin/rm -f "$events_unavail_tmp" "$safe/events.txt"
      packaging_failed=1
    fi
  fi
  printf 'artifactHash=see-artifacts-if-available-completeness-unconfirmed\nexpectedTarget=see-incidents-if-captured\ncrashCause=see-crash-candidates-if-available-not-proven-causal\n' >> "$safe/session.txt"
  cat > "$safe/README.txt" <<'NOTE'
No data was uploaded. This is an allowlisted summary; raw logs are excluded.
Event categories are process-name candidates, not proof of ownership or cause.
Inspect private raw process/job evidence locally to correlate helper PIDs with this app.
Missing records do not prove a process did not run. Nonzero checks can mean missing,
denied, failed or timed out; raw check output distinguishes these locally.
No explicit full install success is inferred. Compare initial/final version and verify
app launch/signature separately. Target version/archive/crash cause may be unavailable.
Only attach shareable.zip. Raw evidence requires a separate deliberate review/export.
NOTE
  # Explicitly label the private evidence directory; it is never in the zip.
  printf 'PRIVATE RAW DATA — do not attach by default. May contain paths, URLs and unrelated activity.\n' > "$raw/README.txt"
  # B15-26, B20-16, B23-27: Build shareable.zip from a private staging directory copying ONLY the
  # explicit closed allowlist of generated diagnostic filenames (excluding/rejecting any unexpected
  # files, hidden files, symlinks, or subdirectories placed in shareable/ during collection!).
  local zip_tmp="$output/shareable.zip.tmp"
  local pkg_stage=""
  local expected_list="$raw/zip-expected.txt"
  local members_raw="$raw/zip-members.raw"
  local extracted_tmp="$raw/zip-member.tmp"
  local zip_stage_root="$raw/.zip-stage-$$"
  local zip_stage_dir="$zip_stage_root/shareable"
  /bin/rm -rf "$zip_stage_root"
  /bin/rm -f "$zip_tmp" "$expected_list" "$members_raw" "$extracted_tmp"
  if ! /usr/bin/perl -MFile::Copy -e '
    my ($safe_dir, $stage_dir, $out_file) = @ARGV;
    my @required = qw(README.txt checks.txt events.txt session.txt);
    my @allowlist = qw(
      README.txt
      artifacts.txt
      checks.txt
      crashes.txt
      environment.txt
      events.txt
      incidents.json
      jobs.txt
      processes.txt
      session.txt
      signatures.txt
    );
    my %allowed = map { $_ => 1 } @allowlist;
    my $stage_root = $stage_dir;
    $stage_root =~ s{/shareable$}{};
    mkdir($stage_root, 0700) or exit 1;
    mkdir($stage_dir, 0700) or exit 1;
    my @staged;
    for my $name (@allowlist) {
      my $src = "$safe_dir/$name";
      next unless -e $src || -l $src;
      exit 1 if -l $src || !-f $src;
      my $dst = "$stage_dir/$name";
      File::Copy::copy($src, $dst) or exit 1;
      push @staged, $name;
    }
    my %have = map { $_ => 1 } @staged;
    for my $req (@required) {
      exit 1 unless $have{$req};
    }
    @staged = sort @staged;
    open(my $fh, ">", $out_file) or exit 1;
    for my $r (@staged) { print $fh "$r\n" or exit 1; }
    close($fh) or exit 1;
  ' -- "$safe" "$zip_stage_dir" "$expected_list"; then
    pkg_stage="freeze-expected"
  elif ! { pkg_step_rc=0; run_packaging_step_bounded "$pkg_dl_ms" "${FLUX_DITTO_BIN:-/usr/bin/ditto}" --norsrc --noextattr -c -k --keepParent "$zip_stage_dir" "$zip_tmp" || pkg_step_rc=$?; [ "$pkg_step_rc" -eq 0 ]; }; then
    pkg_stage="create-zip"
    if [ "$pkg_step_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
    if [ "$pkg_step_rc" -eq 125 ]; then pkg_unresolved=1; printf 'packagingUnresolvedOwner=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
  elif ! { pkg_step_rc=0; run_packaging_step_bounded "$pkg_dl_ms" "${FLUX_UNZIP_BIN:-/usr/bin/unzip}" -tq "$zip_tmp" || pkg_step_rc=$?; [ "$pkg_step_rc" -eq 0 ]; }; then
    pkg_stage="verify-zip"
    if [ "$pkg_step_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
    if [ "$pkg_step_rc" -eq 125 ]; then pkg_unresolved=1; printf 'packagingUnresolvedOwner=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
  elif ! { pkg_step_rc=0; run_packaging_step_bounded_out "$pkg_dl_ms" "$members_raw" "${FLUX_UNZIP_BIN:-/usr/bin/unzip}" -Z1 "$zip_tmp" || pkg_step_rc=$?; [ "$pkg_step_rc" -eq 0 ]; }; then
    pkg_stage="list-zip"
    if [ "$pkg_step_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
    if [ "$pkg_step_rc" -eq 125 ]; then pkg_unresolved=1; printf 'packagingUnresolvedOwner=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
  elif ! /usr/bin/perl -e '
    my ($exp_file, $raw_file) = @ARGV;
    open(my $efh, "<", $exp_file) or exit 1;
    my @expected = map { chomp; "shareable/$_" } <$efh>;
    close($efh);
    open(my $rfh, "<", $raw_file) or exit 1;
    my @entries = map { chomp; $_ } <$rfh>;
    close($rfh);
    my %seen;
    my @files;
    for my $e (@entries) {
      next if $e eq "";
      exit 1 if $seen{$e}++; # reject duplicate ZIP entries
      if ($e =~ m{/$}) {
        exit 1 unless $e eq "shareable/";
        next;
      }
      exit 1 unless $e =~ m{^shareable/[^/]+$};
      push @files, $e;
    }
    @files = sort @files;
    @expected = sort @expected;
    exit 1 unless scalar(@files) == scalar(@expected);
    for (my $i = 0; $i < @expected; $i++) {
      exit 1 unless $files[$i] eq $expected[$i];
    }
  ' -- "$expected_list" "$members_raw"; then
    pkg_stage="verify-zip-members"
  else
    local rel_entry="" pkg_step_rc=0
    while IFS= read -r rel_entry; do
      [ -n "$rel_entry" ] || continue
      pkg_step_rc=0
      run_packaging_step_bounded_out "$pkg_dl_ms" "$extracted_tmp" "${FLUX_UNZIP_BIN:-/usr/bin/unzip}" -p "$zip_tmp" "shareable/$rel_entry" || pkg_step_rc=$?
      if [ "$pkg_step_rc" -ne 0 ]; then
        pkg_stage="extract-zip-member"
        if [ "$pkg_step_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
        if [ "$pkg_step_rc" -eq 125 ]; then pkg_unresolved=1; printf 'packagingUnresolvedOwner=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
        break
      fi
      pkg_step_rc=0
      run_packaging_step_bounded "$pkg_dl_ms" /usr/bin/cmp -s "$extracted_tmp" "$zip_stage_dir/$rel_entry" || pkg_step_rc=$?
      if [ "$pkg_step_rc" -ne 0 ]; then
        pkg_stage="verify-zip-bytes"
        if [ "$pkg_step_rc" -eq 123 ]; then printf 'packagingForcedCleanup=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
        if [ "$pkg_step_rc" -eq 125 ]; then pkg_unresolved=1; printf 'packagingUnresolvedOwner=true stage=%s\n' "$pkg_stage" >> "$raw/checks.txt"; fi
        break
      fi
    done < "$expected_list"
    if [ -z "$pkg_stage" ]; then
      # B25-32: Recheck shared monotonic packaging deadline immediately BEFORE publishing shareable.zip!
      if [ "$(mono_now_ms)" -gt "$pkg_dl_ms" ]; then
        pkg_stage="packaging-deadline"
      elif ! /bin/mv -f "$zip_tmp" "$output/shareable.zip"; then
        pkg_stage="publish-zip"
      fi
    fi
  fi
  unset FLUX_PKG_UNRESOLVED_PGID_FILE
  local pkg_cleanup_safe=1
  if [ "$pkg_unresolved" -eq 1 ]; then
    # B34-10: Confirm recorded packaging process group(s) actually exited in a bounded follow-up
    # before deleting staging files, comparison files, or temporary ZIP!
    if ! /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:errno_h -e '
      my ($pf) = @ARGV;
      open(my $fh, "<", $pf) or exit 1;
      my @pgids = grep { /^\d+$/ && $_ > 0 } map { s/^\s+|\s+$//gr } <$fh>;
      close($fh);
      exit 1 unless @pgids;
      my $dl = clock_gettime(CLOCK_MONOTONIC) + 0.5;
      while (1) {
        my $any = 0;
        for my $pg (@pgids) {
          $! = 0;
          if (kill(0, -$pg) > 0 || $! == POSIX::EPERM) { $any = 1; last; }
        }
        exit 0 unless $any;
        exit 1 if clock_gettime(CLOCK_MONOTONIC) >= $dl;
        sleep 0.02;
      }
    ' -- "$pkg_pgid_file"; then
      pkg_cleanup_safe=0
    fi
  fi
  if [ "$pkg_cleanup_safe" -eq 1 ]; then
    /bin/rm -rf "$zip_stage_root"
    /bin/rm -f "$expected_list" "$members_raw" "$extracted_tmp" "$pkg_pgid_file"
  fi
  # B15-20: Drain any lingering captures AFTER packaging too, recording outside frozen shareable/.
  drain_unresolved_captures "$raw/packaging-survivors.txt" ""
  if [ -z "$pkg_stage" ]; then
    printf '\nFinished. Attach only: %s/shareable.zip\nPrivate raw evidence: %s/raw (do not attach by default)\n' "$output" "$output"
  else
    packaging_failed=1
    /bin/rm -f "$output/shareable.zip"
    if [ "$pkg_cleanup_safe" -eq 1 ]; then
      /bin/rm -f "$zip_tmp"
    else
      printf 'packagingPreservedStage=%s\npackagingPreservedTempZip=%s\npackagingPreservedList=%s\npackagingPreservedMembers=%s\npackagingPreservedExtracted=%s\n' \
        "$zip_stage_root" "$zip_tmp" "$expected_list" "$members_raw" "$extracted_tmp" >> "$raw/checks.txt"
      printf 'Packaging worker ownership remains unresolved at stage %s; withheld shareable.zip and preserved private working files (%s, %s, %s, %s, %s).\n' \
        "$pkg_stage" "$zip_stage_root" "$zip_tmp" "$expected_list" "$members_raw" "$extracted_tmp" >&2
    fi
    printf 'packagingFailedStage=%s\n' "$pkg_stage" >> "$raw/checks.txt"
    echo "Packaging failed at stage '$pkg_stage'; safe files remain at $safe" >&2
  fi
}
classify_stream_exit() {
  local exit_code="$1" phase="$2"
  if [ "$phase" = "startup" ]; then
    printf 'stream=failed\nstreamExit=%s\n' "$exit_code" >> "$safe/session.txt"
  elif [ "$phase" = "loop" ]; then
    printf 'streamExit=%s\n' "$exit_code" >> "$safe/session.txt"
    echo 'stream=exited-early-or-output-limit' >> "$safe/session.txt"
  fi
  if [ ! -f "$raw/stream.stop.quiesced" ] || [ "$exit_code" -eq 125 ]; then
    echo 'streamCleanupUnresolved=true' >> "$safe/session.txt"
    echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
  elif [ "$phase" = "finalize" ] && [ "$exit_code" -ne 0 ]; then
    printf 'streamExit=%s\nstreamIncomplete=true\n' "$exit_code" >> "$safe/session.txt"
  fi
}
on_exit() {
  local rc=$?
  finalize
  if [ "$packaging_failed" != 0 ] && [ "$rc" = 0 ]; then
    exit 1
  fi
  exit "$rc"
}
trap 'stop_reason=interrupted; exit 130' INT
trap 'stop_reason=interrupted; exit 143' TERM
trap on_exit EXIT
printf 'collector=%s\nsession=%s\nstartUTC=%s\nrequestedSeconds=%s\nlocation=%s\n' "$VERSION" "$session" "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$duration" "$([ "$app" = /Applications/FluxMarkdown.app ] && echo applications || echo other)" > "$safe/session.txt"
predicate='subsystem == "org.sparkle-project.Sparkle" OR (subsystem == "com.markdownquicklook.app" AND category == "Updater") OR process == "Autoupdate" OR process == "Updater" OR ((process == "launchd" OR process == "amfid" OR process == "syspolicyd" OR process == "taskgated-helper" OR process == "sandboxd") AND (eventMessage CONTAINS[c] "com.xykong.Markdown" OR eventMessage CONTAINS[c] "FluxMarkdown" OR eventMessage CONTAINS[c] "Autoupdate"))'
# B15-21: Supervise open-ended `log stream` with stop channel + independent lifetime ceiling!
start_supervised_stream "$raw/stream.stop" "$((duration + 60))" "$raw/events.log" /bin/bash -c 'ulimit -f 8192; exec /usr/bin/log stream --style compact --level debug --predicate "$1"' _ "$predicate"
stream_pid=$!
stream_lstart=$(pid_lstart_retry "$stream_pid" 800)
metadata initial
baseline & baseline_pid=$!
baseline_lstart=$(pid_lstart_retry "$baseline_pid" 800)
sleep 1
if kill -0 "$stream_pid" 2>/dev/null; then
  echo 'stream=running-coverage-unconfirmed' >> "$safe/session.txt"
  echo "Observation running. Attempt ONE normal in-app update now. Auto-finish in $duration seconds; Ctrl+C finishes early."
else
  stream_status=0; wait "$stream_pid" || stream_status=$?
  stream_dead=1; stream_pid=; stream_lstart=
  classify_stream_exit "$stream_status" startup
  echo 'Log stream unavailable; collecting degraded process/job evidence. Do not repeat an update solely for this capture.'
fi
uid=$(/usr/bin/id -u)
sample=0
# B12-27: Enforce a single CLOCK_MONOTONIC observation deadline capping EVERY sample capture
# watchdog and inter-sample sleep, stopping new samples immediately when the budget expires,
# and recording observe_end_ms before cleanup begins.
observe_start=$SECONDS
observe_start_ms=$(mono_now_ms)
observe_deadline_ms=$((observe_start_ms + duration * 1000))
observe_end_ms=""
remaining_budget_sec() {
  local now_ms rem_ms
  now_ms=$(mono_now_ms)
  rem_ms=$((observe_deadline_ms - now_ms))
  if [ "$rem_ms" -le 0 ]; then
    printf '0'
    return 1
  fi
  /usr/bin/perl -e 'my $ms = shift; my $s = $ms / 1000.0; $s = 5.0 if $s > 5.0; printf "%.3f", $s;' "$rem_ms"
  return 0
}
while true; do
  rem_sec=$(remaining_budget_sec) || break
  # Reap completed baseline handle promptly so its PID can never be reused and later signaled.
  if [ -n "$baseline_pid" ] && ! kill -0 "$baseline_pid" 2>/dev/null; then
    wait "$baseline_pid" 2>/dev/null || :
    baseline_pid=; baseline_lstart=
  fi
  sample=$((sample+1))
  snap_rc=0
  CAPTURE_BUDGET_SEC="$rem_sec" CAPTURE_DEADLINE_MS="${observe_deadline_ms:-}" capture_process_snapshot "sample-$sample-processes" || snap_rc=$?
  if [ -f "$raw/sample-$sample-processes.skipped-expired" ]; then
    sample=$((sample-1))
    break
  fi
  # B15-24 & B33-30: Only feed verified exit=0 non-forced-cleanup process snapshots into pids.txt and safe/processes.txt!
  if [ "$snap_rc" -eq 0 ] && [ ! -f "$raw/sample-$sample-processes.forced-cleanup" ]; then
    # B25-29, B26-36 & B27-43: Enforce strict PID, PPID, and ps etime grammar INCLUDING component
    # ranges, escape literal Updater\.app dot, emit a fixed marker on malformed rows without
    # attributing PIDs, and pass literal paths via ENVIRON so backslashes never get unescaped!
    FLUX_AWK_APP="$app" FLUX_AWK_CACHE="$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle/Launcher/" FLUX_AWK_PIDS="$raw/pids.txt" \
    /usr/bin/awk -v sample="$sample" '
      BEGIN {
        app = ENVIRON["FLUX_AWK_APP"]
        cache = ENVIRON["FLUX_AWK_CACHE"]
        pids = ENVIRON["FLUX_AWK_PIDS"]
      }
      function valid_etime(et,    rest, parts, n, hh, mm, ss) {
        if (et ~ /^[0-9]+-/) {
          if (et !~ /^[0-9]+-[0-9]{1,2}:[0-9]{2}:[0-9]{2}$/) return 0
          rest = et
          sub(/^[0-9]+-/, "", rest)
          n = split(rest, parts, ":")
          if (n != 3) return 0
          hh = parts[1] + 0; mm = parts[2] + 0; ss = parts[3] + 0
          return (hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59 && ss >= 0 && ss <= 59)
        }
        if (et ~ /^[0-9]{1,2}:[0-9]{2}:[0-9]{2}$/) {
          n = split(et, parts, ":")
          hh = parts[1] + 0; mm = parts[2] + 0; ss = parts[3] + 0
          return (hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59 && ss >= 0 && ss <= 59)
        }
        if (et ~ /^[0-9]{1,2}:[0-9]{2}$/) {
          n = split(et, parts, ":")
          mm = parts[1] + 0; ss = parts[2] + 0
          return (mm >= 0 && mm <= 59 && ss >= 0 && ss <= 59)
        }
        return 0
      }
      function valid_pid(v, allow_zero) {
        if (allow_zero && v == "0") return 1
        return (v ~ /^[1-9][0-9]{0,5}$/)
      }
      /^[[:space:]]*$/ { next }
      {
        if (NF < 4 || !valid_pid($1, 0) || !valid_pid($2, 1) || !valid_etime($3)) {
          malformed = 1
          next
        }
        line = $0
        if (sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+([0-9]+-)?([0-9]{1,2}:)?[0-9]{1,2}:[0-9]{2}[[:space:]]+/, "", line) != 1) {
          malformed = 1
          next
        }
        if (line == app "/Contents/MacOS/FluxMarkdown" ||
            line == app "/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" ||
            line == app "/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater" ||
            (index(line, cache) == 1 && line ~ /\/Updater\.app\/Contents\/MacOS\/Updater$/)) {
          print $1 >> pids
          print "sample=" sample " pid=" $1 " ppid=" $2 " elapsed=" $3 " component=" (line ~ /Autoupdate$/ ? "installer" : line ~ /Updater$/ ? "agent" : "host")
        }
      }
      END {
        if (malformed) {
          print "sample=" sample " processRowMalformed=true"
        }
      }' "$raw/sample-$sample-processes.txt" >> "$safe/processes.txt"
  else
    printf 'sample=%s processSnapshotFailed=true exit=%s%s\n' "$sample" "$snap_rc" "$([ -f "$raw/sample-$sample-processes.forced-cleanup" ] || [ "$snap_rc" -eq 123 ] && echo ' forcedCleanup=true' || echo '')" >> "$safe/processes.txt"
    if [ "$snap_rc" -eq 124 ] && [ -n "${observe_deadline_ms:-}" ] && [ "$(mono_now_ms)" -ge "$observe_deadline_ms" ]; then
      break
    fi
  fi
  budget_exhausted=0
  for domain in gui user; do
    for job in updater progress; do
      rem_sec=$(remaining_budget_sec) || { budget_exhausted=1; break; }
      # B16-13, B33-30, B33-31: Capture launchctl print stdout-only under the shared absolute
      # observe_deadline_ms, emit a failed/forced-cleanup marker on any error, and parse ONLY
      # complete exit=0 non-forced-cleanup samples into safe/jobs.txt and pids.txt!
      job_rc=0
      CAPTURE_BUDGET_SEC="$rem_sec" CAPTURE_DEADLINE_MS="${observe_deadline_ms:-}" capture_stdout_only "sample-$sample-$domain-$job" "${FLUX_LAUNCHCTL_BIN:-/bin/launchctl}" print "$domain/$uid/com.xykong.Markdown-sparkle-$job" || job_rc=$?
      if [ -f "$raw/sample-$sample-$domain-$job.skipped-expired" ]; then
        budget_exhausted=1
        break
      fi
      if [ "$job_rc" -eq 0 ] && [ ! -f "$raw/sample-$sample-$domain-$job.forced-cleanup" ] && [ "$(/usr/bin/stat -f %z "$raw/sample-$sample-$domain-$job.txt")" -lt 32768 ]; then
        # B24-21, B25-30, B27-43, B27-44 & B31-36: Parse ONLY direct top-level fields of the
        # requested launchd job block, require any named root header to match the exact requested
        # service target (`FLUX_AWK_TARGET`, or domain/job pattern if invoked standalone), pass
        # pids via ENVIRON, and flag mismatched/ambiguous roots as launchctlAmbiguous=true!
        FLUX_AWK_TARGET="$domain/$uid/com.xykong.Markdown-sparkle-$job" FLUX_AWK_PIDS="$raw/pids.txt" /usr/bin/awk -v sample="$sample" -v domain="$domain" -v job="$job" '
          function is_struct_close(s) {
            return (s ~ /^[[:space:]]*\}[[:space:]]*$/)
          }
          function is_struct_empty(s) {
            return (s !~ /=>/ && (s ~ /^[[:space:]]*\{\}[[:space:]]*$/ || s ~ /^[[:space:]]*[^={}]*[^=[:space:]][[:space:]]*=[[:space:]]*\{\}[[:space:]]*$/))
          }
          function is_struct_open(s) {
            return (s !~ /=>/ && (s ~ /^[[:space:]]*\{[[:space:]]*$/ || s ~ /^[[:space:]]*[^={}]*[^=[:space:]][[:space:]]*=[[:space:]]*\{[[:space:]]*$/))
          }
          function is_scalar_map_open(s) {
            return (s ~ /^[[:space:]]*((inherited|default)[[:space:]]+)?(environment|arguments)[[:space:]]*=[[:space:]]*\{[[:space:]]*$/)
          }
          function root_header_valid(s,    hdr, expected) {
            if (s ~ /^[[:space:]]*\{\}[[:space:]]*$/ || s ~ /^[[:space:]]*\{[[:space:]]*$/) {
              return 1
            }
            hdr = s
            sub(/^[[:space:]]*/, "", hdr)
            sub(/[[:space:]]*=[[:space:]]*\{[[:space:]]*\}?[[:space:]]*$/, "", hdr)
            expected = ENVIRON["FLUX_AWK_TARGET"]
            if (expected != "") {
              return (hdr == expected) ? 1 : 0
            }
            return (hdr ~ ("^" domain "/[0-9]+/com\\.xykong\\.Markdown-sparkle-" job "$")) ? 1 : 0
          }
          function record_scalar(line, prefix) {
            if ($1 == "state" && $2 == "=") {
              raw = line
              sub(/^[[:space:]]*state[[:space:]]*=[[:space:]]*/, "", raw)
              sub(/[[:space:]]+$/, "", raw)
              gsub(/[[:space:]]+/, " ", raw)
              norm = "unknown"
              if (raw == "running") norm = "running"
              else if (raw == "waiting") norm = "waiting"
              else if (raw == "exited") norm = "exited"
              else if (raw == "not running") norm = "not_running"
              else if (raw == "spawn scheduled") norm = "spawn_scheduled"
              else if (raw == "pending") norm = "pending"
              else if (raw == "pending spawn") norm = "pending_spawn"
              else if (raw == "active") norm = "active"
              else if (raw == "inactive") norm = "inactive"
              if (prefix == "b") {
                if (b_state_count == 0) b_state_val = norm
                else if (b_state_val != norm) b_state_conflict = 1
                b_state_count++
              } else {
                if (f_state_count == 0) f_state_val = norm
                else if (f_state_val != norm) f_state_conflict = 1
                f_state_count++
              }
            } else if ($1 == "pid" && $2 == "=") {
              # B28-35 & B33-42: Require a single positive in-range PID (1..999999) and mark ANY
              # malformed or duplicate pid row (including identical duplicates) ambiguous BEFORE
              # promoting any PID into pids.txt!
              if (NF == 3 && $3 ~ /^[1-9][0-9]{0,5}$/) {
                if (prefix == "b") {
                  if (b_pid_count == 0) b_pid_val = $3
                  else b_pid_conflict = 1
                  b_pid_count++
                } else {
                  if (f_pid_count == 0) f_pid_val = $3
                  else f_pid_conflict = 1
                  f_pid_count++
                }
              } else {
                if (prefix == "b") {
                  b_pid_conflict = 1
                  b_pid_count++
                } else {
                  f_pid_conflict = 1
                  f_pid_count++
                }
              }
            } else if ($1 == "last" && $2 == "exit" && $3 == "code" && $4 == "=") {
              if (NF == 5 && $5 ~ /^-?[0-9]+$/) {
                if (prefix == "b") {
                  if (b_exit_count == 0) b_exit_val = $5
                  else if (b_exit_val != $5) b_exit_conflict = 1
                  b_exit_count++
                } else {
                  if (f_exit_count == 0) f_exit_val = $5
                  else if (f_exit_val != $5) f_exit_conflict = 1
                  f_exit_count++
                }
              } else {
                if (prefix == "b") {
                  b_exit_conflict = 1
                  b_exit_count++
                } else {
                  f_exit_conflict = 1
                  f_exit_count++
                }
              }
            }
          }
          BEGIN {
            depth = 0; saw_brace = 0; seen_root = 0; root_closed = 0; malformed = 0; scalar_map_depth = 0
            b_state_count = 0; b_state_val = ""; b_state_conflict = 0
            b_pid_count = 0; b_pid_val = ""; b_pid_conflict = 0
            b_exit_count = 0; b_exit_val = ""; b_exit_conflict = 0
            f_state_count = 0; f_state_val = ""; f_state_conflict = 0
            f_pid_count = 0; f_pid_val = ""; f_pid_conflict = 0
            f_exit_count = 0; f_exit_val = ""; f_exit_conflict = 0
          }
          {
            line = $0
            if (is_struct_close(line)) {
              saw_brace = 1
              if (!seen_root || root_closed || depth <= 0) {
                malformed = 1
              } else {
                if (scalar_map_depth > 0 && depth == scalar_map_depth) {
                  scalar_map_depth = 0
                }
                depth--
                if (depth == 0) root_closed = 1
              }
              next
            }
            if (scalar_map_depth > 0) {
              next
            }
            if (is_struct_empty(line)) {
              saw_brace = 1
              if (!seen_root) {
                if ((f_state_count + f_pid_count + f_exit_count) == 0 && root_header_valid(line)) {
                  seen_root = 1
                  root_closed = 1
                } else {
                  malformed = 1
                }
              } else if (root_closed) {
                malformed = 1
              }
              next
            }
            if (is_struct_open(line)) {
              saw_brace = 1
              if (!seen_root) {
                if ((f_state_count + f_pid_count + f_exit_count) == 0 && root_header_valid(line)) {
                  seen_root = 1
                  depth = 1
                } else {
                  malformed = 1
                }
              } else if (root_closed) {
                malformed = 1
              } else {
                depth++
                if (is_scalar_map_open(line)) {
                  scalar_map_depth = depth
                }
              }
              next
            }
            if (!saw_brace) {
              record_scalar(line, "f")
            } else if (seen_root && !root_closed && depth == 1) {
              record_scalar(line, "b")
            } else if (root_closed) {
              # B26-35: Reject recognized top-level status fields appearing AFTER the single braced
              # root closes (symmetric with flat fields appearing BEFORE the root opens), withholding
              # PID attribution and flagging launchctlAmbiguous=true!
              if (($1 == "state" && $2 == "=") ||
                  ($1 == "pid" && $2 == "=") ||
                  ($1 == "last" && $2 == "exit" && $3 == "code" && $4 == "=")) {
                malformed = 1
              }
            }
          }
          END {
            pids = ENVIRON["FLUX_AWK_PIDS"]
            if (saw_brace) {
              if (!seen_root || !root_closed || depth != 0 || malformed) {
                print "sample=" sample " domain=" domain " job=" job " launchctlAmbiguous=true"
                exit 0
              }
              state_count = b_state_count; state_val = b_state_val; state_conflict = b_state_conflict
              pid_count = b_pid_count; pid_val = b_pid_val; pid_conflict = b_pid_conflict
              exit_count = b_exit_count; exit_val = b_exit_val; exit_conflict = b_exit_conflict
            } else {
              state_count = f_state_count; state_val = f_state_val; state_conflict = f_state_conflict
              pid_count = f_pid_count; pid_val = f_pid_val; pid_conflict = f_pid_conflict
              exit_count = f_exit_count; exit_val = f_exit_val; exit_conflict = f_exit_conflict
            }
            if ((state_count + pid_count + exit_count) == 0) {
              print "sample=" sample " domain=" domain " job=" job " launchctlAmbiguous=true"
              exit 0
            }
            if (state_conflict) {
              print "sample=" sample " domain=" domain " job=" job " state=ambiguous"
            } else if (state_count > 0) {
              print "sample=" sample " domain=" domain " job=" job " state=" state_val
            }
            if (pid_conflict || pid_count > 1) {
              print "sample=" sample " domain=" domain " job=" job " pid=ambiguous"
            } else if (pid_count == 1) {
              print pid_val >> pids
              print "sample=" sample " domain=" domain " job=" job " pid=" pid_val
            }
            if (exit_conflict) {
              print "sample=" sample " domain=" domain " job=" job " lastExit=ambiguous"
            } else if (exit_count > 0) {
              print "sample=" sample " domain=" domain " job=" job " lastExit=" exit_val
            }
          }
        ' "$raw/sample-$sample-$domain-$job.txt" >> "$safe/jobs.txt"
      else
        printf 'sample=%s domain=%s job=%s launchctlFailed=true exit=%s%s\n' "$sample" "$domain" "$job" "$job_rc" "$([ -f "$raw/sample-$sample-$domain-$job.forced-cleanup" ] || [ "$job_rc" -eq 123 ] && echo ' forcedCleanup=true' || echo '')" >> "$safe/jobs.txt"
        if [ "$job_rc" -eq 124 ] && [ -n "${observe_deadline_ms:-}" ] && [ "$(mono_now_ms)" -ge "$observe_deadline_ms" ]; then
          budget_exhausted=1
          break
        fi
      fi
    done
    [ "$budget_exhausted" -eq 0 ] || break
  done
  printf 'sample=%s elapsed=%s\n' "$sample" "$((SECONDS-start))" >> "$safe/session.txt"
  [ "$budget_exhausted" -eq 0 ] || break
  kb=$(/usr/bin/du -sk "$raw" | /usr/bin/awk '{print $1}')
  if [ "$kb" -ge 18000 ]; then stop_reason=sizeLimit; break; fi
  if [ "$stream_dead" = 0 ] && [ -n "$stream_pid" ] && ! kill -0 "$stream_pid" 2>/dev/null; then
    stream_status=0; wait "$stream_pid" || stream_status=$?
    stream_dead=1; stream_pid=; stream_lstart=
    classify_stream_exit "$stream_status" loop
    # Keep sampling jobs even if the log stream failed.
  fi
  now_ms=$(mono_now_ms)
  rem_ms=$((observe_deadline_ms - now_ms))
  if [ "$rem_ms" -le 0 ]; then
    break
  fi
  /usr/bin/perl -MTime::HiRes=sleep -e 'my $ms = shift; my $s = $ms / 1000.0; $s = 1.0 if $s > 1.0; sleep($s) if $s > 0;' "$rem_ms"
done
observe_end_ms=$(mono_now_ms)
