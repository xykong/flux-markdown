#!/bin/bash
# Standalone, stock-macOS collector. No install, upload, sudo, or service wake-up.
set -u
umask 077
export LC_ALL=C
VERSION=1
summarize() {
  /usr/bin/awk -v allowed="${2:-}" -v app="${3:-}" '
  BEGIN { print "format=1\noutcome=unconfirmed\nattribution=process-name candidates; correlate with private PID/job evidence" }
  {
    if ($1 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ || $2 !~ /^[0-9:.]+$/) { unknown++; next }
    related=($0 ~ / (Autoupdate|Updater|FluxMarkdown|launchd|amfid|syspolicyd|sandboxd|taskgated-helper)\[/)
    if (!related) { unknown++; next }
    # Live exports require a PID observed at the expected executable/job, or an
    # explicit app job identifier. Standalone replay remains candidate evidence.
    if (allowed != "") {
      pid=$0; sub(/^.* (Autoupdate|Updater|FluxMarkdown)\[/,"",pid); sub(/:.*/,"",pid)
      if (index(allowed,"," pid ",") == 0 && index($0,"com.xykong.Markdown-sparkle-") == 0 && !(app != "" && index($0,app) > 0)) { unknown++; next }
    }
    if ($0 ~ / launchd\[/) launch++
    if ($0 ~ / Updater\[/) agent++
    category=""
    if (index($0,"OK: EdDSA signature is correct")) category="archiveSignatureAccepted"
    if (index($0,"Code signature of the new version doesn")) category="identityMismatchWarning"
    if (index($0,"Timeout: agent connection was never initiated")) category="agentConnectionTimeout"
    if (index($0,"Timeout: installation data was never received")) category="installationDataTimeout"
    if (index($0,"Agent Invalidating without having the chance to reply to installer")) category="agentInvalidated"
    if (index($0,"pending spawn, domain in on-demand-only mode:") && index($0,"com.xykong.Markdown-sparkle-")) category="onDemandPending"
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
  }' "$1"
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
[ "${#duration}" -le 3 ] && [ "$duration" -ge 1 ] && [ "$duration" -le 900 ] || exit 2
[ -f "$app/Contents/Info.plist" ] && [ -d "$parent" ] || { echo 'App or output directory missing.' >&2; exit 2; }
# Reject a different application rather than inspecting arbitrary bundles.
app=$(cd "$app" && pwd -P) || exit 2
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
[ "$bundle_id" = com.xykong.Markdown ] || { echo 'Expected FluxMarkdown bundle identifier.' >&2; exit 2; }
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
finished=0
packaging_failed=0

pid_lstart() {
  /bin/ps -p "$1" -o lstart= 2>/dev/null | /usr/bin/tr -s ' ' | /usr/bin/sed 's/^ *//;s/ *$//'
}
pid_lstart_retry() {
  local pid=$1 val i=0
  while [ "$i" -lt 4 ]; do
    val=$(pid_lstart "$pid")
    if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.05
    i=$((i+1))
  done
}
pid_ppid() {
  /bin/ps -p "$1" -o ppid= 2>/dev/null | /usr/bin/tr -d ' '
}
pid_ppid_retry() {
  local pid=$1 val i=0
  while [ "$i" -lt 4 ]; do
    val=$(pid_ppid "$pid")
    if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.05
    i=$((i+1))
  done
}
mono_now_ms() {
  /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)'
}
WAIT_TIMED_OUT=0
WAIT_EXIT_CODE=0
wait_bounded() {
  local pid=$1 max_ticks=$2 ticks=0 stat=""
  WAIT_TIMED_OUT=0
  WAIT_EXIT_CODE=0
  [ -n "$pid" ] || return 0
  while kill -0 "$pid" 2>/dev/null; do
    # Only break early when ps explicitly confirms zombie state (Z*).
    # Treat empty/unavailable ps output as unknown and keep ticking until exit or max_ticks (B8-13).
    stat=$(/bin/ps -p "$pid" -o stat= 2>/dev/null | /usr/bin/tr -d ' ')
    if [ -n "$stat" ] && [ "${stat#Z}" != "$stat" ]; then
      break
    fi
    if [ "$ticks" -ge "$max_ticks" ]; then
      WAIT_TIMED_OUT=1
      WAIT_EXIT_CODE=124
      return 124
    fi
    sleep 0.2
    ticks=$((ticks+1))
  done
  local rc=0
  wait "$pid" 2>/dev/null || rc=$?
  WAIT_EXIT_CODE=$rc
  return 0
}
# Recursively stop only live descendants whose (pid, ppid, lstart) identity still matches.
# Prevents signaling a recycled PID while guaranteeing NO subprocess is ever left suspended
# under SIGSTOP if a post-stop identity lookup fails transiently (B10-19).
stop_tree() {
  local pid=$1 expected_lstart=${2:-} expected_ppid=${3:-} cur_lstart cur_ppid child child_lstart stopped=0
  [ -n "$pid" ] && [ -n "$expected_lstart" ] || return 0
  cur_lstart=$(pid_lstart "$pid")
  [ "$cur_lstart" = "$expected_lstart" ] || return 0
  if [ -n "$expected_ppid" ]; then
    cur_ppid=$(pid_ppid "$pid")
    if [ -z "$cur_ppid" ]; then
      return 0
    fi
    if [ "$cur_ppid" != "$expected_ppid" ]; then
      [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
      return 0
    fi
  fi
  # Freeze parent with SIGSTOP before walking children so a looping subshell (e.g. baseline)
  # cannot spawn a replacement child between child-kill and parent-kill.
  if kill -STOP "$pid" 2>/dev/null; then
    stopped=1
  fi
  for child in $(/usr/bin/pgrep -P "$pid" 2>/dev/null); do
    child_lstart=$(pid_lstart "$child")
    [ -n "$child_lstart" ] && stop_tree "$child" "$child_lstart" "$pid"
  done
  # B12-25: Separate confirmed identity mismatch from temporarily unavailable metadata.
  # NEVER send SIGKILL or SIGCONT to a confirmed replacement process or unconfirmed PPID!
  cur_lstart=$(pid_lstart_retry "$pid")
  if [ -n "$cur_lstart" ] && [ "$cur_lstart" != "$expected_lstart" ]; then
    [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
    return 0
  fi
  if [ -z "$cur_lstart" ]; then
    if [ "$stopped" -eq 1 ] && kill -0 "$pid" 2>/dev/null; then
      [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
    fi
    return 0
  fi
  if [ -n "$expected_ppid" ]; then
    cur_ppid=$(pid_ppid_retry "$pid")
    if [ -z "$cur_ppid" ] || [ "$cur_ppid" != "$expected_ppid" ]; then
      [ -n "${safe:-}" ] && [ -d "${safe:-}" ] && echo 'unresolvedCleanupOwnership=true' >> "$safe/session.txt"
      return 0
    fi
  fi
  kill -KILL "$pid" 2>/dev/null || :
}
# Each capture has a bounded watchdog (default 5s, capped by remaining observation budget via
# CAPTURE_BUDGET_SEC — B12-27) and 32 KiB output cap.
process_snapshot() {
  /bin/ps -axo pid=,ppid=,etime=,comm= | /usr/bin/awk -v app="$app/Contents/" -v cache="$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle/Launcher/" 'index($0,app) || index($0,cache)'
}
capture() {
  local label=$1 pid pid_start guard guard_start self_pid status=0 began=$SECONDS
  local budget_sec="${CAPTURE_BUDGET_SEC:-5}"
  shift
  self_pid=$(exec /bin/sh -c 'echo $PPID')
  local wait_ticks
  wait_ticks=$(/usr/bin/perl -e 'my $b = shift; $b = 5 unless defined $b && $b =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $b > 0; $b = 5 if $b > 5; my $t = int(($b + 1.5) / 0.2) + 1; print($t < 2 ? 2 : $t);' "$budget_sec")
  local unverified_ticks
  unverified_ticks=$(/usr/bin/perl -e 'my $b = shift; $b = 5 unless defined $b && $b =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $b > 0; $b = 5 if $b > 5; my $t = int($b / 0.2) + 1; print($t < 2 ? 2 : $t);' "$budget_sec")
  printf '%s state=started sinceStart=%s\n' "$label" "$((SECONDS-start))" >> "$safe/checks.txt"
  (ulimit -f 32; "$@") <&0 > "$raw/$label.txt" 2>&1 & pid=$!
  pid_start=$(pid_lstart_retry "$pid")
  if [ -n "$pid_start" ]; then
    (trap - INT TERM; /usr/bin/perl -MTime::HiRes=sleep -e 'my $b = shift; $b = 5 unless defined $b && $b =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $b > 0; $b = 5 if $b > 5; sleep($b);' "$budget_sec"; if [ "$(pid_lstart "$pid")" = "$pid_start" ] && [ "$(pid_ppid "$pid")" = "$self_pid" ]; then
       : > "$raw/$label.timeout"
       stop_tree "$pid" "$pid_start" "$self_pid"
     fi) </dev/null >/dev/null 2>&1 & guard=$!
    guard_start=$(pid_lstart_retry "$guard")
    wait_bounded "$pid" "$wait_ticks" || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then status=124; else status="$WAIT_EXIT_CODE"; fi
    stop_tree "$guard" "$guard_start" "$self_pid"; wait_bounded "$guard" 10 || :
  else
    # Process identity unavailable: enforce bounded deadline without signaling an unverified PID (B7-29).
    wait_bounded "$pid" "$unverified_ticks" || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      status=124
      : > "$raw/$label.timeout"
      printf '%s identityUnverifiedTimeout=true\n' "$label" >> "$safe/checks.txt"
    else
      status="$WAIT_EXIT_CODE"
    fi
  fi
  [ ! -f "$raw/$label.timeout" ] || status=124
  printf '%s exit=%s elapsed=%s bytes=%s\n' "$label" "$status" "$((SECONDS-began))" "$(/usr/bin/stat -f %z "$raw/$label.txt")" >> "$raw/checks.txt"
  # Labels are internal constants only. No arbitrary command output enters the manifest.
  printf '%s exit=%s elapsed=%s sinceStart=%s\n' "$label" "$status" "$((SECONDS-began))" "$((SECONDS-start))" >> "$safe/checks.txt"
  if [ "$(/usr/bin/stat -f %z "$raw/$label.txt")" -ge 32768 ]; then
    printf '%s outputPossiblyTruncated=true\n' "$label" >> "$safe/checks.txt"
  fi
  return "$status"
}
capture_stdout_only() {
  local label=$1 pid pid_start guard guard_start self_pid status=0 began=$SECONDS
  shift
  self_pid=$(exec /bin/sh -c 'echo $PPID')
  printf '%s state=started sinceStart=%s\n' "$label" "$((SECONDS-start))" >> "$safe/checks.txt"
  (ulimit -f 32; "$@") <&0 > "$raw/$label.txt" 2> "$raw/$label.stderr" & pid=$!
  pid_start=$(pid_lstart_retry "$pid")
  if [ -n "$pid_start" ]; then
    (trap - INT TERM; sleep 5; if [ "$(pid_lstart "$pid")" = "$pid_start" ] && [ "$(pid_ppid "$pid")" = "$self_pid" ]; then
       : > "$raw/$label.timeout"
       stop_tree "$pid" "$pid_start" "$self_pid"
     fi) </dev/null >/dev/null 2>&1 & guard=$!
    guard_start=$(pid_lstart_retry "$guard")
    wait_bounded "$pid" 35 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then status=124; else status="$WAIT_EXIT_CODE"; fi
    stop_tree "$guard" "$guard_start" "$self_pid"; wait_bounded "$guard" 10 || :
  else
    # Process identity unavailable: enforce bounded deadline without signaling an unverified PID (B7-29).
    wait_bounded "$pid" 25 || :
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      status=124
      : > "$raw/$label.timeout"
      printf '%s identityUnverifiedTimeout=true\n' "$label" >> "$safe/checks.txt"
    else
      status="$WAIT_EXIT_CODE"
    fi
  fi
  [ ! -f "$raw/$label.timeout" ] || status=124
  printf '%s exit=%s elapsed=%s bytes=%s stderrBytes=%s\n' "$label" "$status" "$((SECONDS-began))" "$(/usr/bin/stat -f %z "$raw/$label.txt")" "$(/usr/bin/stat -f %z "$raw/$label.stderr")" >> "$raw/checks.txt"
  printf '%s exit=%s elapsed=%s sinceStart=%s\n' "$label" "$status" "$((SECONDS-began))" "$((SECONDS-start))" >> "$safe/checks.txt"
  if [ "$(/usr/bin/stat -f %z "$raw/$label.txt")" -ge 32768 ]; then
    printf '%s outputPossiblyTruncated=true\n' "$label" >> "$safe/checks.txt"
  fi
  return "$status"
}
metadata() {
  local phase=$1 key value
  for key in CFBundleShortVersionString CFBundleVersion; do
    value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$app/Contents/Info.plist" 2>/dev/null)
    if [[ "$value" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]]; then
      printf '%s.%s=%s\n' "$phase" "$key" "$value" >> "$safe/session.txt"
    else printf '%s.%s=unknown\n' "$phase" "$key" >> "$safe/session.txt"; fi
  done
}
baseline() {
  local framework="$app/Contents/Frameworks/Sparkle.framework" component i=0
  capture system /usr/bin/sw_vers
  /usr/bin/awk '$1 ~ /^(ProductVersion:|BuildVersion:)$/ && $2 ~ /^[0-9A-Za-z.]+$/ { print $1 " " $2 }' "$raw/system.txt" >> "$safe/environment.txt"
  capture architecture /usr/bin/uname -m
  /usr/bin/awk '/^(arm64|x86_64)$/ { print "architecture=" $0 }' "$raw/architecture.txt" >> "$safe/environment.txt"
  capture disk /bin/df -k "$app"
  /usr/bin/awk 'NR==2 && $4 ~ /^[0-9]+$/ { print "diskAvailableKiB=" $4 }' "$raw/disk.txt" >> "$safe/environment.txt"
  capture attributes /bin/ls -ldeO@ "$app"
  capture quarantine /usr/bin/xattr -p com.apple.quarantine "$app"
  capture sparkle-version /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$framework/Resources/Info.plist"
  /usr/bin/awk '/^[0-9]+(\.[0-9]+){1,3}$/ { print "sparkleVersion=" $0 }' "$raw/sparkle-version.txt" >> "$safe/environment.txt"
  for component in "$app" "$framework" "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework/Versions/B/XPCServices/Installer.xpc"; do
    capture "signature-$i" /usr/bin/codesign -dvvv -r- "$component"
    /usr/bin/awk -v component="$i" '
      /^Signature=adhoc$/ { print "component=" component " signature=adhoc" }
      /^CDHash=[0-9a-f]+$/ { print "component=" component " " $0 }
      /^TeamIdentifier=[A-Za-z0-9]+$/ { print "component=" component " " $0 }
    ' "$raw/signature-$i.txt" >> "$safe/signatures.txt"
    capture "integrity-$i" /usr/bin/codesign --verify --strict "$component"
    capture "permissions-$i" /bin/ls -ldeO@ "$component"
    i=$((i+1))
  done
  capture entitlements /usr/bin/codesign -d --entitlements :- "$app"
  # Metadata only; no crash contents or arbitrary home-directory search.
  # Capture stdout separately from stderr so a missing DiagnosticReports directory or find error
  # never gets counted as a crash metadata record (B9-53).
  if capture_stdout_only crash-index /usr/bin/find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -type f -mmin -10 \( -name 'Updater*' -o -name 'Autoupdate*' -o -name 'FluxMarkdown*' \) -exec /usr/bin/stat -f '%m %z %N' '{}' \;; then
    if [ "$(/usr/bin/stat -f %z "$raw/crash-index.txt")" -lt 32768 ]; then
      /usr/bin/awk 'END { print "recentCrashMetadataRecords=" NR }' "$raw/crash-index.txt" >> "$safe/environment.txt"
    else
      echo 'recentCrashMetadataRecords=truncated' >> "$safe/environment.txt"
    fi
  else
    echo 'recentCrashMetadataRecords=unavailable' >> "$safe/environment.txt"
  fi
  : > "$raw/baseline.complete"
}
artifacts_and_crashes() {
  local candidate i=0 before after hash
  local cache_root="$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle"
  local crash_root="$HOME/Library/Logs/DiagnosticReports"
  if capture_stdout_only archive-index /usr/bin/find "$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle" -maxdepth 6 -type f -mmin -10 \( -name '*.dmg' -o -name '*.zip' \) -print; then
    while IFS= read -r candidate && [ "$i" -lt 2 ]; do
      case "$candidate" in "$cache_root"/*) ;; *) continue;; esac
      [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
      before=$(/usr/bin/stat -f '%z:%m' "$candidate" 2>/dev/null) || continue
      # Never hash an unbounded file; a stable hash is still only a candidate archive.
      [ "${before%%:*}" -le 268435456 ] || continue
      if capture "archive-$i-hash" /usr/bin/shasum -a 256 "$candidate"; then
        after=$(/usr/bin/stat -f '%z:%m' "$candidate" 2>/dev/null)
        hash=$(/usr/bin/awk 'length($1)==64 && $1 ~ /^[0-9a-f]+$/ {print $1}' "$raw/archive-$i-hash.txt")
        if [ "$before" = "$after" ] && [ -n "$hash" ]; then
          printf 'candidate=%s bytes=%s sha256=%s completeness=unconfirmed ownership=app-cache\n' "$i" "${before%%:*}" "$hash" >> "$safe/artifacts.txt"
        fi
      fi
      i=$((i+1))
    done < "$raw/archive-index.txt"
  fi
  if capture_stdout_only final-crash-index /usr/bin/find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -type f -mmin -10 \( -name 'Updater*.ips' -o -name 'Autoupdate*.ips' -o -name 'FluxMarkdown*.ips' -o -name 'Updater*.crash' -o -name 'Autoupdate*.crash' -o -name 'FluxMarkdown*.crash' \) -print; then
    i=0
    while IFS= read -r candidate && [ "$i" -lt 3 ]; do
      case "$candidate" in "$crash_root"/*) ;; *) continue;; esac
      [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
      capture "crash-$i-prefix" /usr/bin/head -c 30000 "$candidate"
      /usr/bin/awk -v candidate="$i" '
        match($0,/EXC_[A-Z_]+/) { x=substr($0,RSTART,RLENGTH); if (x ~ /^(EXC_BAD_ACCESS|EXC_BAD_INSTRUCTION|EXC_ARITHMETIC|EXC_EMULATION|EXC_SOFTWARE|EXC_BREAKPOINT|EXC_SYSCALL|EXC_MACH_SYSCALL|EXC_RPC_ALERT|EXC_CRASH|EXC_RESOURCE|EXC_GUARD|EXC_CORPSE_NOTIFY)$/) print "candidate=" candidate " exception=" x }
        /"namespace"[ ]*:/ { x=$0; sub(/^.*"namespace"[ ]*:[ ]*"/,"",x); sub(/".*$/,"",x); if (x ~ /^(SIGNAL|CODESIGNING|DYLD|WATCHDOG|RUNNINGBOARD|TCC)$/) print "candidate=" candidate " namespace=" x }
      ' "$raw/crash-$i-prefix.txt" >> "$safe/crashes.txt"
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
  if [ -n "$stream_pid" ] && [ "$stream_dead" = 0 ]; then
    stop_tree "$stream_pid" "$stream_lstart" "$$"
    wait_bounded "$stream_pid" 15 || :
    # Separate true cleanup timeout from intentional SIGKILL/SIGTERM exit codes (B8-12).
    if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
      echo 'streamCleanupTimeout=true' >> "$safe/session.txt"
    fi
  fi
  stream_pid=; stream_lstart=
  if [ -n "$baseline_pid" ]; then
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
  printf 'stop=%s\nelapsed=%s\nobservationElapsed=%s\nobservationSamples=%s\nendUTC=%s\nbaselineComplete=%s\n' "$stop_reason" "$((SECONDS-start))" "$obs_elapsed" "${sample:-0}" "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$([ -f "$raw/baseline.complete" ] && echo yes || echo no)" >> "$safe/session.txt"
  if [ -f "$raw/events.log" ] && [ "$(/usr/bin/stat -f %z "$raw/events.log")" -ge 8388608 ]; then
    echo 'streamOutputLimit=true' >> "$safe/session.txt"
  fi
  metadata final
  artifacts_and_crashes
  # JXA is supplied by macOS. Both passes open with O_NOFOLLOW + fstat(S_ISREG) + bounded single-handle reads.
  if capture_stdout_only incident-summary /usr/bin/osascript -l JavaScript - "$HOME/Library/Application Support/FluxMarkdown/error-incidents.json" "$start_epoch" <<'JXA'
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
    if /usr/bin/osascript -l JavaScript - "$raw/incident-summary.txt" > "$raw/incident-summary.validated.json" 2>> "$raw/incident-summary.stderr" <<'JXA_VALID'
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
    then
      /bin/cp "$raw/incident-summary.validated.json" "$safe/incidents.json"
    fi
  fi
  capture final-integrity /usr/bin/codesign --verify --deep --strict "$app"
  capture final-processes process_snapshot
  allowed=","
  if [ -f "$raw/pids.txt" ]; then allowed=",$(/usr/bin/sort -un "$raw/pids.txt" | /usr/bin/tr '\n' ',')"; fi
  summarize "$raw/events.log" "$allowed" "$app" > "$safe/events.txt"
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
  # Unfinished checks are visible as missing completions; stream readiness never implies system-log access.
  # Write to a temp archive, verify integrity, then atomically replace; propagate failure exit status (B7-31).
  local zip_tmp="$output/shareable.zip.tmp"
  /bin/rm -f "$zip_tmp"
  if /usr/bin/ditto --norsrc --noextattr -c -k --keepParent "$safe" "$zip_tmp" \
     && /usr/bin/unzip -tq "$zip_tmp" >/dev/null 2>&1 \
     && /bin/mv -f "$zip_tmp" "$output/shareable.zip"; then
    printf '\nFinished. Attach only: %s/shareable.zip\nPrivate raw evidence: %s/raw (do not attach by default)\n' "$output" "$output"
  else
    packaging_failed=1
    /bin/rm -f "$zip_tmp" "$output/shareable.zip"
    echo "Packaging failed; safe files remain at $safe" >&2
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
trap 'stop_reason=interrupted; exit 0' INT TERM
trap on_exit EXIT
printf 'collector=%s\nsession=%s\nstartUTC=%s\nrequestedSeconds=%s\nlocation=%s\n' "$VERSION" "$session" "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$duration" "$([ "$app" = /Applications/FluxMarkdown.app ] && echo applications || echo other)" > "$safe/session.txt"
predicate='subsystem == "org.sparkle-project.Sparkle" OR (subsystem == "com.markdownquicklook.app" AND category == "Updater") OR process == "Autoupdate" OR process == "Updater" OR ((process == "launchd" OR process == "amfid" OR process == "syspolicyd" OR process == "taskgated-helper" OR process == "sandboxd") AND (eventMessage CONTAINS[c] "com.xykong.Markdown" OR eventMessage CONTAINS[c] "FluxMarkdown" OR eventMessage CONTAINS[c] "Autoupdate"))'
(ulimit -f 8192; exec /usr/bin/log stream --style compact --level debug --predicate "$predicate") > "$raw/events.log" 2>&1 & stream_pid=$!
stream_lstart=$(pid_lstart_retry "$stream_pid")
metadata initial
baseline & baseline_pid=$!
baseline_lstart=$(pid_lstart_retry "$baseline_pid")
sleep 1
if kill -0 "$stream_pid" 2>/dev/null; then
  echo 'stream=running-coverage-unconfirmed' >> "$safe/session.txt"
  echo "Observation running. Attempt ONE normal in-app update now. Auto-finish in $duration seconds; Ctrl+C finishes early."
else
  stream_status=0; wait "$stream_pid" || stream_status=$?
  stream_dead=1; stream_pid=; stream_lstart=
  printf 'stream=failed\nstreamExit=%s\n' "$stream_status" >> "$safe/session.txt"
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
  CAPTURE_BUDGET_SEC="$rem_sec" capture "sample-$sample-processes" process_snapshot
  # Match exact executable locations; unrelated Sparkle processes stay private.
  /usr/bin/awk -v sample="$sample" -v app="$app" -v cache="$HOME/Library/Caches/com.xykong.Markdown/org.sparkle-project.Sparkle/Launcher/" '
    { line=$0; sub(/^[ ]*[0-9]+[ ]+[0-9]+[ ]+[^ ]+[ ]+/,"",line)
      if (line == app "/Contents/MacOS/FluxMarkdown" ||
          line == app "/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" ||
          line == app "/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater" || (index(line,cache)==1 && line ~ /\/Updater.app\/Contents\/MacOS\/Updater$/)) {
        print $1 >> pids
        print "sample=" sample " pid=" $1 " ppid=" $2 " elapsed=" $3 " component=" (line ~ /Autoupdate$/ ? "installer" : line ~ /Updater$/ ? "agent" : "host")
      }
    }' pids="$raw/pids.txt" "$raw/sample-$sample-processes.txt" >> "$safe/processes.txt"
  budget_exhausted=0
  for domain in gui user; do
    for job in updater progress; do
      rem_sec=$(remaining_budget_sec) || { budget_exhausted=1; break; }
      CAPTURE_BUDGET_SEC="$rem_sec" capture "sample-$sample-$domain-$job" /bin/launchctl print "$domain/$uid/com.xykong.Markdown-sparkle-$job"
      /usr/bin/awk -v sample="$sample" -v domain="$domain" -v job="$job" '
        $1 == "state" && $2 == "=" && $3 ~ /^(running|waiting|exited|spawn|not|pending)$/ { print "sample=" sample " domain=" domain " job=" job " state=" $3 }
        $1 == "pid" && $2 == "=" && $3 ~ /^[0-9]+$/ { print $3 >> pids; print "sample=" sample " domain=" domain " job=" job " pid=" $3 }
        $1 == "last" && $2 == "exit" && $3 == "code" && $4 == "=" && $5 ~ /^-?[0-9]+$/ { print "sample=" sample " domain=" domain " job=" job " lastExit=" $5 }
      ' pids="$raw/pids.txt" "$raw/sample-$sample-$domain-$job.txt" >> "$safe/jobs.txt"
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
    printf 'streamExit=%s\n' "$stream_status" >> "$safe/session.txt"
    echo 'stream=exited-early-or-output-limit' >> "$safe/session.txt"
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
