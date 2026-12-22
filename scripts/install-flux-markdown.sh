#!/bin/bash
# Vendor-owned Homebrew installer. This script owns placement because Homebrew's
# installer artifact runs before app artifacts; no postflight sandbox is used.
set -euo pipefail

source_app=""
app_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --source) [ "$#" -ge 2 ]; source_app="$2"; shift 2 ;;
        --appdir) [ "$#" -ge 2 ]; app_dir="$2"; shift 2 ;;
        *) printf '%s\n' 'Usage: install-flux-markdown.sh --source APP --appdir DIRECTORY' >&2; exit 2 ;;
    esac
done
[[ "$source_app" = /* && "$app_dir" = /* ]] || { printf '%s\n' 'Absolute source and application directory required.' >&2; exit 2; }
[ -d "$source_app" ] && [ -x "$source_app/Contents/MacOS/FluxMarkdown" ] || exit 2
identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist")
[ "$identifier" = 'com.xykong.Markdown' ] || exit 2
/usr/bin/codesign --verify --deep --strict "$source_app"
# Keep $source_app strictly read-only: quarantine removal happens ONLY on the private
# staged copy after acquiring the installer lock (B8-11).
mkdir -p "$app_dir"
target="$app_dir/FluxMarkdown.app"
editor_state=""

defaults_bin="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"
lsregister_bin="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
pluginkit_bin="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
lock_timeout="${FLUX_INSTALL_LOCK_TIMEOUT:-60}"
lock_file="$app_dir/.flux-install.flock"
lock_acquired=false
work=""
placed=false
staged_object_id=""
repair_started=false
install_completed=false
signal_exit=0
ql_domain="com.apple.preferences.extensions.QuickLook"
ql_snap_plist=""
ql_snapshot_state="failed"
ql_has_display_order=false
ql_has_user_has_ordered=false
ql_orig_user_has_ordered=""
ql_orig_display_order_xml=""
ql_prior_election="unknown"
ql_election_snap=""
initial_target_state="absent"
initial_target_id=""

# Verify an existing destination path is a genuine FluxMarkdown bundle before moving it to
# previous.app and record its exact absence or dev:ino identity so an unrelated directory or
# replacement arriving during staging is NEVER moved or discarded (B10-01, B11-01).
verify_replaceable_target() {
    local dst="$1"
    initial_target_state="absent"
    initial_target_id=""
    if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
        return 0
    fi
    if [ -L "$dst" ]; then
        printf 'Refusing to replace existing symlink at %s; move or remove it manually and retry.\n' "$dst" >&2
        return 1
    fi
    if [ ! -d "$dst" ]; then
        printf 'Refusing to replace existing non-bundle file at %s; move or remove it manually and retry.\n' "$dst" >&2
        return 1
    fi
    if [ ! -f "$dst/Contents/Info.plist" ] || [ ! -x "$dst/Contents/MacOS/FluxMarkdown" ]; then
        printf 'Refusing to replace unrelated directory at %s (missing FluxMarkdown bundle contents); move or remove it manually and retry.\n' "$dst" >&2
        return 1
    fi
    local existing_id=""
    existing_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dst/Contents/Info.plist" 2>/dev/null || true)
    if [ "$existing_id" != 'com.xykong.Markdown' ]; then
        printf 'Refusing to replace unrelated bundle at %s (CFBundleIdentifier=%s); move or remove it manually and retry.\n' "$dst" "${existing_id:-unknown}" >&2
        return 1
    fi
    initial_target_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$initial_target_id" ]; then
        printf 'Refusing to replace %s because its file identity could not be read.\n' "$dst" >&2
        return 1
    fi
    initial_target_state="present"
    return 0
}

# Bounded command helper using CLOCK_MONOTONIC: enforces timeout, escalates SIGTERM -> SIGKILL
# strictly against the owned child PID, reaps before returning, and exits 125 if child ownership
# remains unresolved so callers stop further writes before releasing the lock (B10-17, B11-05, B11-06).
run_bounded_cmd() {
    local timeout_sec="${FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS:-15}"
    local out_file="$1"
    shift
    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
        my ($timeout, $out_path, @cmd) = @ARGV;
        $timeout = 15 unless defined $timeout && $timeout =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout > 0 && $timeout <= 120;
        my $pid = fork();
        die "fork failed: $!\n" unless defined $pid;
        if ($pid == 0) {
            POSIX::setpgid(0, 0);
            open(STDOUT, ">", $out_path) or exit 127;
            open(STDERR, ">&STDOUT") or exit 127;
            exec { $cmd[0] } @cmd;
            exit 127;
        }
        my $now = sub { clock_gettime(CLOCK_MONOTONIC) };
        my $deadline = $now->() + $timeout;
        my $reaped = 0;
        my $status = 0;
        while ($now->() < $deadline) {
            my $w = waitpid($pid, WNOHANG);
            if ($w == $pid) { $status = $?; $reaped = 1; last; }
            if ($w < 0) { $reaped = 1; $status = 1 << 8; last; }
            sleep 0.05;
        }
        if (!$reaped) {
            kill "TERM", -$pid;
            kill "TERM", $pid;
            my $term_deadline = $now->() + 1.0;
            while ($now->() < $term_deadline) {
                my $w = waitpid($pid, WNOHANG);
                if ($w == $pid) { $status = $?; $reaped = 1; last; }
                if ($w < 0) { $reaped = 1; last; }
                sleep 0.05;
            }
            if (!$reaped) {
                kill "KILL", -$pid;
                kill "KILL", $pid;
                my $kill_deadline = $now->() + 5.0;
                while ($now->() < $kill_deadline) {
                    my $w = waitpid($pid, WNOHANG);
                    if ($w == $pid) { $status = $?; $reaped = 1; last; }
                    if ($w < 0) { $reaped = 1; last; }
                    sleep 0.05;
                }
            }
            exit($reaped ? 124 : 125);
        }
        if (($status & 127) != 0) {
            exit(128 + ($status & 127));
        }
        exit($status >> 8);
    ' "$timeout_sec" "$out_file" "$@"
}

parse_ql_election_output() {
    local output="$1"
    local expected_ext="${2:-}"
    /usr/bin/perl -e '
        my ($out, $ext) = @ARGV;
        my @lines = grep { index($_, "com.xykong.Markdown.QuickLook") >= 0 } split(/\r?\n/, $out);
        if (!@lines) { print "absent"; exit 0; }
        my @chosen = ();
        if (defined $ext && length $ext) {
            @chosen = grep { index($_, $ext) >= 0 } @lines;
        }
        @chosen = @lines unless @chosen;
        my ($has_disabled, $has_enabled) = (0, 0);
        for my $line (@chosen) {
            if ($line =~ /^\s*-/) { $has_disabled = 1; }
            elsif ($line =~ /^\s*\+/) { $has_enabled = 1; }
        }
        if ($has_disabled && !$has_enabled) { print "disabled"; }
        elsif ($has_enabled && !$has_disabled) { print "enabled"; }
        elsif ($has_disabled) { print "disabled"; }
        else { print "default"; }
    ' "$output" "$expected_ext"
}

snapshot_ql_election() {
    ql_election_snap="$work/ql-election-before.json"
    ql_prior_election="unknown"
    local pk_out_file="$work/ql-election-snap.out"
    local pk_rc=0
    run_bounded_cmd "$pk_out_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || pk_rc=$?
    if [ "$pk_rc" -eq 0 ] && [ -f "$pk_out_file" ]; then
        local pk_out=""
        pk_out=$(cat "$pk_out_file" 2>/dev/null || true)
        ql_prior_election=$(parse_ql_election_output "$pk_out" "$target/Contents/PlugIns/MarkdownPreview.appex")
    fi
    rm -f "$pk_out_file" || true
    printf '{"priorElection":"%s"}\n' "$ql_prior_election" > "$ql_election_snap"
}

restore_ql_election_if_changed() {
    local ledger_file="$work/ql-changes.json"
    # Require explicit ledger evidence before reversing Quick Look election so an independent user
    # enable during staging is NEVER undone when repair fails before writing election (B11-03, H11-28).
    if [ ! -f "$ledger_file" ]; then
        return 0
    fi
    local ledger_election=""
    ledger_election=$(/usr/bin/osascript -l JavaScript - "$ledger_file" <<'JXA_ELEC' 2>/dev/null || echo 'corrupt'
ObjC.import('Foundation');
function run(argv) {
    var d = $.NSData.dataWithContentsOfFile(argv[0]);
    if (!d || d.isNil()) return 'corrupt';
    var j = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(d, $.NSUTF8StringEncoding)));
    if (typeof j.pluginElectionRollbackState === 'string') {
        if (j.pluginElectionRollbackState === 'retired' || j.pluginElectionRollbackState === 'not-needed') return 'retired';
        if (j.pluginElectionRollbackState === 'pending') return 'wrote:' + (typeof j.priorPluginElection === 'string' ? j.priorPluginElection : 'disabled');
        if (j.pluginElectionRollbackState === 'unknown') return 'unknown';
    }
    if (j.wrotePluginElection === false) return 'retired';
    if (j.wrotePluginElection === true && typeof j.priorPluginElection === 'string') return 'wrote:' + j.priorPluginElection;
    return 'unknown';
}
JXA_ELEC
    )
    if [ "$ledger_election" = "retired" ]; then
        return 0
    elif [ "$ledger_election" = "corrupt" ] || [ "$ledger_election" = "unknown" ]; then
        printf 'Warning: Quick Look election rollback state is %s; preserving evidence without blindly changing user election.\n' "$ledger_election" >&2
        return 1
    elif [[ "$ledger_election" != wrote:disabled ]]; then
        return 0
    fi
    local live_file="$work/ql-election-live.out"
    local live_rc=0
    run_bounded_cmd "$live_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || live_rc=$?
    if [ "$live_rc" -ne 0 ]; then
        rm -f "$live_file" || true
        printf 'Warning: could not read Quick Look extension election during rollback (rc=%s).\n' "$live_rc" >&2
        return "$live_rc"
    fi
    local live_out=""
    live_out=$(cat "$live_file" 2>/dev/null || true)
    rm -f "$live_file" || true
    local live_state
    live_state=$(parse_ql_election_output "$live_out" "$target/Contents/PlugIns/MarkdownPreview.appex")
    if [ "$live_state" = "disabled" ] || [ "$live_state" != "enabled" ]; then
        return 0
    fi
    local ignore_file="$work/ql-election-ignore.out"
    local ignore_rc=0
    run_bounded_cmd "$ignore_file" "$pluginkit_bin" -e ignore -i com.xykong.Markdown.QuickLook || ignore_rc=$?
    rm -f "$ignore_file" || true
    if [ "$ignore_rc" -ne 0 ]; then
        printf 'Warning: failed to restore disabled Quick Look extension election (rc=%s).\n' "$ignore_rc" >&2
        return "$ignore_rc"
    fi
    local verify_file="$work/ql-election-verify.out"
    local verify_rc=0
    run_bounded_cmd "$verify_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || verify_rc=$?
    local verify_out=""
    [ -f "$verify_file" ] && verify_out=$(cat "$verify_file" 2>/dev/null || true)
    rm -f "$verify_file" || true
    if [ "$verify_rc" -ne 0 ]; then
        printf 'Warning: could not verify restored Quick Look extension election (rc=%s).\n' "$verify_rc" >&2
        return "$verify_rc"
    fi
    local verified_state
    verified_state=$(parse_ql_election_output "$verify_out" "$target/Contents/PlugIns/MarkdownPreview.appex")
    if [ "$verified_state" != "disabled" ]; then
        printf 'Warning: Quick Look extension election readback mismatch after rollback (expected disabled, got %s).\n' "$verified_state" >&2
        return 1
    fi
    return 0
}

# OS-managed exclusive flock(2) on inherited FD 9 with CLOCK_MONOTONIC deadline (B11-30).
acquire_lock() {
    mkdir -p "$app_dir"
    if [ -L "$lock_file" ] || [ -d "$lock_file" ]; then
        printf 'Refusing unsafe installer lock path: %s\n' "$lock_file" >&2
        return 1
    fi
    exec 9<>"$lock_file"
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my $timeout = shift @ARGV;
        die "invalid lock timeout\n" unless defined $timeout && $timeout =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout >= 0;
        my $contention_file = $ENV{FLUX_LOCK_CONTENTION_FILE} // "";
        open(my $fh, "+<&=", 9) or die "fdopen 9 failed: $!\n";
        my $deadline = clock_gettime(CLOCK_MONOTONIC) + $timeout;
        my $marked = 0;
        while (1) {
            exit 0 if flock($fh, LOCK_EX | LOCK_NB);
            if (!$marked && length($contention_file)) {
                if (open(my $cf, ">", $contention_file)) {
                    print $cf "contended\n";
                    close($cf);
                }
                $marked = 1;
            }
            exit 11 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
            sleep 0.05;
        }
    ' "$lock_timeout"; then
        { exec 9>&-; } 2>/dev/null || true
        printf 'Timed out waiting for concurrent FluxMarkdown installer lock: %s\n' "$lock_file" >&2
        return 1
    fi
    lock_acquired=true
    return 0
}

release_lock() {
    if [ "$lock_acquired" = true ]; then
        /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        { exec 9>&-; } 2>/dev/null || true
        lock_acquired=false
    fi
}

# Classify domain presence distinctly into ok / absent / failed using bounded command execution (B11-05).
ql_domain_listed() {
    local dom_file="$work/ql-domains-snap.out"
    local dom_rc=0
    run_bounded_cmd "$dom_file" "$defaults_bin" domains || dom_rc=$?
    if [ "$dom_rc" -ne 0 ] || [ ! -f "$dom_file" ]; then
        rm -f "$dom_file" || true
        return 2
    fi
    local domains_out=""
    domains_out=$(cat "$dom_file" 2>/dev/null || true)
    rm -f "$dom_file" || true
    printf '%s\n' "$domains_out" | /usr/bin/tr ',' '\n' | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | /usr/bin/grep -Fxq "$ql_domain"
}

# Snapshot ONLY the two Quick Look preference keys touched by repair (never import the whole domain).
# Sets ql_snapshot_state to "ok", "absent", or "failed".
snapshot_ql_keys() {
    ql_snap_plist="$work/ql-domain-before.plist"
    ql_snapshot_state="failed"
    ql_has_display_order=false
    ql_has_user_has_ordered=false
    ql_orig_user_has_ordered=""
    ql_orig_display_order_xml=""

    local export_out_file="$work/ql-export-snap.out"
    local export_err="" export_rc=0
    run_bounded_cmd "$export_out_file" "$defaults_bin" export "$ql_domain" "$ql_snap_plist" || export_rc=$?
    [ -f "$export_out_file" ] && export_err=$(cat "$export_out_file" 2>/dev/null || true)
    rm -f "$export_out_file" || true
    if [ "$export_rc" -eq 0 ]; then
        if [ ! -s "$ql_snap_plist" ] || ! /usr/libexec/PlistBuddy -c 'Print' "$ql_snap_plist" >/dev/null 2>&1; then
            printf 'Quick Look preference snapshot produced an invalid or empty plist.\n' >&2
            return 1
        fi
        local root_xml=""
        root_xml=$(/usr/libexec/PlistBuddy -x -c 'Print' "$ql_snap_plist" 2>/dev/null) || {
            printf 'Failed to serialize Quick Look preference root dictionary.\n' >&2
            return 1
        }
        if ! /usr/bin/perl -0777 -ne 'exit((/<plist\b[^>]*>\s*<dict(?:\s*\/>|>)/s) ? 0 : 1)' <<<"$root_xml"; then
            printf 'Quick Look preference snapshot root is not a dictionary; refusing lossy rollback.\n' >&2
            return 1
        fi
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$ql_snap_plist" >/dev/null 2>&1; then
            ql_orig_display_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$ql_snap_plist" 2>/dev/null) || {
                printf 'Failed to serialize Quick Look displayOrder snapshot.\n' >&2
                return 1
            }
            # Require displayOrder to be a strict array of strings so rollback is guaranteed lossless (P2-02).
            if ! /usr/bin/perl -0777 -ne '
                if (m{<plist\b[^>]*>\s*<array\s*/>\s*</plist>}s) { exit 0; }
                if (m{<plist\b[^>]*>\s*<array>(.*)</array>\s*</plist>}s) {
                    my $inner = $1;
                    $inner =~ s{<string>[^<]*</string>}{}gs;
                    exit($inner =~ /^\s*$/s ? 0 : 1);
                }
                exit 1;
            ' <<<"$ql_orig_display_order_xml"; then
                printf 'Quick Look displayOrder has non-string-array value; refusing lossy snapshot.\n' >&2
                return 1
            fi
            ql_has_display_order=true
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$ql_snap_plist" >/dev/null 2>&1; then
            local flag_xml=""
            flag_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :userHasOrdered' "$ql_snap_plist" 2>/dev/null) || {
                printf 'Failed to serialize Quick Look userHasOrdered snapshot.\n' >&2
                return 1
            }
            if /usr/bin/perl -0777 -ne 'exit((m{<plist\b[^>]*>\s*<true\s*/>\s*</plist>}s) ? 0 : 1)' <<<"$flag_xml"; then
                ql_orig_user_has_ordered="true"
                ql_has_user_has_ordered=true
            elif /usr/bin/perl -0777 -ne 'exit((m{<plist\b[^>]*>\s*<false\s*/>\s*</plist>}s) ? 0 : 1)' <<<"$flag_xml"; then
                ql_orig_user_has_ordered="false"
                ql_has_user_has_ordered=true
            else
                printf 'Quick Look userHasOrdered is not a boolean; refusing lossy snapshot.\n' >&2
                return 1
            fi
        fi
        ql_snapshot_state="ok"
        return 0
    fi

    # Distinguish a genuinely absent domain from a transient/permission export failure.
    if printf '%s\n' "$export_err" | /usr/bin/grep -qi 'does not exist'; then
        local listed_rc=0
        ql_domain_listed || listed_rc=$?
        if [ "$listed_rc" -eq 1 ]; then
            ql_snapshot_state="absent"
            return 0
        fi
    fi

    printf 'Failed to snapshot Quick Look preferences (%s): %s\n' "$ql_domain" "${export_err:-exit $export_rc}" >&2
    return 1
}

restore_ql_keys_if_changed() {
    if [ "$ql_snapshot_state" != "ok" ] && [ "$ql_snapshot_state" != "absent" ]; then
        printf '%s\n' 'Warning: skipping Quick Look preference rollback because initial snapshot state is unavailable.' >&2
        return 1
    fi

    local restore_rc=0
    local ledger_file="$work/ql-changes.json"
    local should_restore_order=false
    local should_restore_flag=false
    local target_ql_id="com.xykong.Markdown.QuickLook"

    # Attribute preference changes strictly to THIS installer's repair step (P2-02, B8-09, B8-10, B10-17):
    # - Bypass preliminary unbounded `defaults export` whenever the change ledger exists so the
    #   configured rollback timeout always governs EVERY subprocess call (B10-17).
    # - Re-read and type-check each key individually IMMEDIATELY before rolling back that key so
    #   external changes occurring between the two restores are never overwritten (B8-09).
    # - Because the current native helper writes the ledger before touching preferences, a missing
    #   ledger means zero proven preference writes; skip heuristic rollback unless legacy mode is
    #   explicitly requested via FLUX_QL_ALLOW_LEGACY_NO_LEDGER_ROLLBACK=1 (B8-10).
    if [ -f "$ledger_file" ]; then
        /usr/bin/osascript -l JavaScript - "$defaults_bin" "$ql_domain" "$ledger_file" "$work/ql-ledger-live.plist" "$work/ql-ledger-verify.plist" <<'JXA_LEDGER'
ObjC.import('Foundation');
ObjC.bindFunction('kill', ['int', ['int', 'int']]);
function run(argv) {
    var defaultsBin = argv[0], domain = argv[1], ledgerPath = argv[2], livePath = argv[3], verifyPath = argv[4];
    var fm = $.NSFileManager.defaultManager;
    var ledgerData = $.NSData.dataWithContentsOfFile(ledgerPath);
    if (!ledgerData || ledgerData.isNil()) throw Error('Could not read change ledger');
    var ledger = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(ledgerData, $.NSUTF8StringEncoding)));
    function arraysEq(a, b) {
        if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
        for (var i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
    }
    var cmdSeq = 0;
    var envDict = $.NSProcessInfo.processInfo.environment;
    var timeoutRaw = envDict.objectForKey('FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS');
    var cmdTimeoutSec = 15.0;
    if (timeoutRaw && !timeoutRaw.isNil()) {
        var parsedTimeout = Number(ObjC.unwrap(timeoutRaw));
        if (isFinite(parsedTimeout) && parsedTimeout > 0 && parsedTimeout <= 120) {
            cmdTimeoutSec = parsedTimeout;
        }
    }
    function runCmd(args) {
        // Redirect stdout/stderr to private temp files inside the staging work directory instead
        // of NSPipe so large output (e.g. `defaults domains`) can NEVER deadlock waitUntilExit,
        // and bound runtime so the installer lock is always released (B9-23).
        cmdSeq += 1;
        var outFile = livePath + '.cmd-' + cmdSeq + '.out';
        var errFile = livePath + '.cmd-' + cmdSeq + '.err';
        if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
        if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
        fm.createFileAtPathContentsAttributes(outFile, $.NSData.data, $({ NSFilePosixPermissions: 0o600 }));
        fm.createFileAtPathContentsAttributes(errFile, $.NSData.data, $({ NSFilePosixPermissions: 0o600 }));
        var outHandle = $.NSFileHandle.fileHandleForWritingAtPath(outFile);
        var errHandle = $.NSFileHandle.fileHandleForWritingAtPath(errFile);
        if (!outHandle || outHandle.isNil() || !errHandle || errHandle.isNil()) {
            if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
            if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
            return { status: 127, output: 'failed to open rollback command temp files', timedOut: false };
        }
        var task = $.NSTask.alloc.init;
        task.executableURL = $.NSURL.fileURLWithPath(defaultsBin);
        task.arguments = $(args);
        task.standardOutput = outHandle;
        task.standardError = errHandle;
        var launched = false;
        try {
            launched = Boolean(task.launchAndReturnError(null));
        } catch (e) {
            launched = false;
        }
        if (!launched) {
            try { outHandle.closeFile; } catch (e) {}
            try { errHandle.closeFile; } catch (e) {}
            if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
            if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
            return { status: 127, output: 'failed to launch defaults command', timedOut: false };
        }
        var monoNow = function() { return Number($.NSProcessInfo.processInfo.systemUptime); };
        var deadline = monoNow() + cmdTimeoutSec;
        var timedOut = false;
        var unreaped = false;
        while (task.isRunning) {
            if (monoNow() >= deadline) {
                timedOut = true;
                var childPid = Number(task.processIdentifier);
                try { task.terminate; } catch (e) {}
                var termDeadline = monoNow() + 1.0;
                while (task.isRunning && monoNow() < termDeadline) {
                    $.NSThread.sleepForTimeInterval(0.05);
                }
                // Escalate strictly against the owned unreaped NSTask child PID using monotonic time
                // and abort further writes if child exit cannot be confirmed (B10-17, B11-06).
                if (task.isRunning && childPid > 0) {
                    try { $.kill(childPid, 9); } catch (e) {}
                    var killDeadline = monoNow() + 5.0;
                    while (task.isRunning && monoNow() < killDeadline) {
                        $.NSThread.sleepForTimeInterval(0.05);
                    }
                }
                if (!task.isRunning) {
                    try { task.waitUntilExit; } catch (e) {}
                } else {
                    unreaped = true;
                }
                break;
            }
            $.NSThread.sleepForTimeInterval(0.05);
        }
        try { outHandle.closeFile; } catch (e) {}
        try { errHandle.closeFile; } catch (e) {}
        var outData = $.NSData.dataWithContentsOfFile(outFile);
        var errData = $.NSData.dataWithContentsOfFile(errFile);
        var outStr = (outData && !outData.isNil()) ? (ObjC.unwrap($.NSString.alloc.initWithDataEncoding(outData, $.NSUTF8StringEncoding)) || '') : '';
        var errStr = (errData && !errData.isNil()) ? (ObjC.unwrap($.NSString.alloc.initWithDataEncoding(errData, $.NSUTF8StringEncoding)) || '') : '';
        if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
        if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
        if (timedOut) {
            var msg = 'command timed out after ' + cmdTimeoutSec + 's' + (unreaped ? ' (child still running)' : '');
            if (unreaped) {
                throw Error('UNRESOLVED_CHILD_OWNERSHIP: ' + msg);
            }
            return { status: 124, output: msg + '\n' + outStr + '\n' + errStr, timedOut: true };
        }
        return { status: Number(task.terminationStatus), output: outStr + '\n' + errStr, timedOut: false };
    }
    function readLivePlist(outPath) {
        if (fm.fileExistsAtPath(outPath)) fm.removeItemAtPathError(outPath, null);
        var exp = runCmd(['export', domain, outPath]);
        if (exp.status === 0 && fm.fileExistsAtPath(outPath)) {
            var vp = $.NSDictionary.dictionaryWithContentsOfFile(outPath);
            if (!vp || vp.isNil()) return { ok: false, data: {}, error: 'plist unreadable' };
            return { ok: true, data: ObjC.deepUnwrap(vp) || {}, raw: vp };
        }
        if (exp.output.toLowerCase().indexOf('does not exist') !== -1) {
            var doms = runCmd(['domains']);
            if (doms.status === 0 && doms.output.indexOf(domain) === -1) {
                return { ok: true, data: {}, raw: null };
            }
        }
        return { ok: false, data: {}, error: 'export failed (rc=' + exp.status + ')' };
    }
    function strictBoolFromRaw(rawDict, key) {
        if (!rawDict || rawDict.isNil()) return null;
        var obj = rawDict.objectForKey(key);
        if (!obj || obj.isNil()) return null;
        // Distinguish CFBoolean from plain integer/string NSNumber in ObjC/JXA.
        if ($.CFGetTypeID(obj) !== $.CFBooleanGetTypeID()) return null;
        return Boolean(ObjC.unwrap(obj));
    }
    var errors = [];
    var checkOrder = false;
    var checkFlag = false;
    if (ledger.wroteDisplayOrder) {
        var orderSnap = readLivePlist(livePath);
        if (!orderSnap.ok) {
            errors.push('live displayOrder read failed: ' + orderSnap.error);
        } else if (arraysEq(orderSnap.data.displayOrder, ledger.writtenDisplayOrder)) {
            checkOrder = true;
            if (ledger.hasPreDisplayOrder && Array.isArray(ledger.preDisplayOrder)) {
                var args = ['write', domain, 'displayOrder', '-array'].concat(ledger.preDisplayOrder);
                if (runCmd(args).status !== 0) errors.push('displayOrder restore failed');
            } else {
                var delOrder = runCmd(['delete', domain, 'displayOrder']);
                if (delOrder.status !== 0 && delOrder.output.toLowerCase().indexOf('does not exist') === -1) {
                    errors.push('displayOrder delete failed (rc=' + delOrder.status + ')');
                }
            }
        }
    }
    if (ledger.wroteUserHasOrdered) {
        // Re-read and type-check userHasOrdered freshly AFTER displayOrder restore (B8-09).
        var flagSnap = readLivePlist(livePath);
        if (!flagSnap.ok) {
            errors.push('live userHasOrdered read failed: ' + flagSnap.error);
        } else {
            var liveFlag = strictBoolFromRaw(flagSnap.raw, 'userHasOrdered');
            var expectedWrittenFlag = (typeof ledger.writtenUserHasOrdered === 'boolean') ? ledger.writtenUserHasOrdered : true;
            if (liveFlag === expectedWrittenFlag) {
                if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean') {
                    if (ledger.preUserHasOrdered !== expectedWrittenFlag) {
                        checkFlag = true;
                        if (runCmd(['write', domain, 'userHasOrdered', '-bool', ledger.preUserHasOrdered ? 'true' : 'false']).status !== 0) {
                            errors.push('userHasOrdered restore failed');
                        }
                    }
                } else {
                    checkFlag = true;
                    var delFlag = runCmd(['delete', domain, 'userHasOrdered']);
                    if (delFlag.status !== 0 && delFlag.output.toLowerCase().indexOf('does not exist') === -1) {
                        errors.push('userHasOrdered delete failed (rc=' + delFlag.status + ')');
                    }
                }
            }
        }
    }
    // Re-export and verify every key we restored (both write and delete) before claiming recovery succeeded (B7-15).
    if (errors.length === 0 && (checkOrder || checkFlag)) {
        var verifySnap = readLivePlist(verifyPath);
        if (!verifySnap.ok) {
            errors.push('readback ' + verifySnap.error);
        } else {
            var verified = verifySnap.data;
            if (checkOrder) {
                if (ledger.hasPreDisplayOrder && Array.isArray(ledger.preDisplayOrder)) {
                    if (!arraysEq(verified.displayOrder, ledger.preDisplayOrder)) errors.push('displayOrder readback mismatch');
                } else if (Object.prototype.hasOwnProperty.call(verified, 'displayOrder')) {
                    errors.push('displayOrder still present after delete');
                }
            }
            if (checkFlag) {
                if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean') {
                    if (strictBoolFromRaw(verifySnap.raw, 'userHasOrdered') !== ledger.preUserHasOrdered) errors.push('userHasOrdered readback mismatch');
                } else if (Object.prototype.hasOwnProperty.call(verified, 'userHasOrdered')) {
                    errors.push('userHasOrdered still present after delete');
                }
            }
        }
    }
    if (errors.length > 0) throw Error(errors.join('; '));
}
JXA_LEDGER
        return $?
    fi

    # Bounded post-repair inspection only when no change ledger exists (B10-17).
    local after_plist="$work/ql-domain-after.plist"
    local after_out_file="$work/ql-domain-after.err"
    local after_state="failed"
    local after_has_order=false after_order_xml="" after_has_flag=false after_flag=""
    local after_err="" after_rc=0
    run_bounded_cmd "$after_out_file" "$defaults_bin" export "$ql_domain" "$after_plist" || after_rc=$?
    [ -f "$after_out_file" ] && after_err=$(cat "$after_out_file" 2>/dev/null || true)
    rm -f "$after_out_file" || true
    if [ "$after_rc" -eq 0 ] && [ -s "$after_plist" ] && /usr/libexec/PlistBuddy -c 'Print' "$after_plist" >/dev/null 2>&1; then
        after_state="ok"
        if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$after_plist" >/dev/null 2>&1; then
            after_has_order=true
            after_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$after_plist" 2>/dev/null || true)
        fi
        if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$after_plist" >/dev/null 2>&1; then
            after_has_flag=true
            after_flag=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$after_plist" 2>/dev/null || true)
        fi
    elif [ "$after_rc" -ne 0 ] && printf '%s\n' "$after_err" | /usr/bin/grep -qi 'does not exist'; then
        local dom_file="$work/ql-domains-after.out"
        local dom_rc=0
        run_bounded_cmd "$dom_file" "$defaults_bin" domains || dom_rc=$?
        if [ "$dom_rc" -eq 0 ] && [ -f "$dom_file" ]; then
            if ! /usr/bin/tr ',' '\n' < "$dom_file" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | /usr/bin/grep -Fxq "$ql_domain"; then
                after_state="absent"
            fi
        fi
        rm -f "$dom_file" || true
    fi

    if [ "$after_state" = "failed" ]; then
        printf 'Warning: could not inspect post-repair Quick Look preferences; preserving snapshot without destructive changes.\n' >&2
        return 1
    fi

    if [ "${FLUX_QL_ALLOW_LEGACY_NO_LEDGER_ROLLBACK:-0}" != "1" ]; then
        if [ "$ql_has_display_order" != "$after_has_order" ] || [ "$ql_orig_display_order_xml" != "$after_order_xml" ] || [ "$ql_has_user_has_ordered" != "$after_has_flag" ] || [ "$ql_orig_user_has_ordered" != "$after_flag" ]; then
            printf 'Notice: Quick Look repair did not emit a change ledger; skipping heuristic preference rollback to avoid overwriting concurrent user edits.\n' >&2
        fi
        return 0
    fi

    # Fallback without ledger (e.g. legacy binary or test stub): verify live displayOrder matches the
    # EXACT element-by-element expected promoted sequence `[targetId] + origOrder.filter(x != targetId)`
    # so user-driven reorders/additions (e.g. [Flux, B, A, C]) are never overwritten (B7-14, P2-02).
    if [ "$after_has_order" = true ] && { [ "$ql_has_display_order" != "$after_has_order" ] || [ "$ql_orig_display_order_xml" != "$after_order_xml" ]; }; then
        if /usr/bin/osascript -l JavaScript - "$ql_snap_plist" "$ql_has_display_order" "$after_plist" "$target_ql_id" <<'JXA_MATCH'
ObjC.import('Foundation');
function run(argv) {
    var snapPath = argv[0], hasOrig = (argv[1] === 'true'), afterPath = argv[2], targetId = argv[3];
    var origOrder = [];
    if (hasOrig) {
        var snap = $.NSDictionary.dictionaryWithContentsOfFile(snapPath);
        if (snap && !snap.isNil()) {
            var unwrapped = ObjC.deepUnwrap(snap);
            if (Array.isArray(unwrapped.displayOrder)) origOrder = unwrapped.displayOrder;
        }
    }
    var after = $.NSDictionary.dictionaryWithContentsOfFile(afterPath);
    if (!after || after.isNil()) throw Error('no-after');
    var actual = (ObjC.deepUnwrap(after) || {}).displayOrder;
    if (!Array.isArray(actual) || actual.length === 0 || origOrder[0] === targetId) {
        throw Error('not-repair-promoted');
    }
    var expected = [targetId];
    for (var i = 0; i < origOrder.length; i++) {
        if (origOrder[i] !== targetId) expected.push(origOrder[i]);
    }
    if (actual.length !== expected.length) throw Error('not-exact-promoted-order');
    for (var j = 0; j < expected.length; j++) {
        if (actual[j] !== expected[j]) throw Error('not-exact-promoted-order');
    }
}
JXA_MATCH
        then
            should_restore_order=true
            if [ "$after_has_flag" = true ] && [ "$after_flag" = "true" ] && { [ "$ql_has_user_has_ordered" != "true" ] || [ "$ql_orig_user_has_ordered" != "true" ]; }; then
                should_restore_flag=true
            fi
        fi
    fi

    if [ "$should_restore_order" = false ] && [ "$should_restore_flag" = false ]; then
        return 0
    fi

    # Only touch displayOrder when confirmed written by repair.
    if [ "$should_restore_order" = true ]; then
        if [ "$ql_has_display_order" = true ]; then
            local expected_count=0 count=0 idx=0 item
            expected_count=$(/usr/bin/perl -0777 -ne 'my $n = 0; $n++ while m{<string>[^<]*</string>}gs; print $n;' <<<"$ql_orig_display_order_xml")
            local -a items
            items=()
            while [ "$idx" -lt "$expected_count" ]; do
                local item_raw=""
                # Preserve trailing LF characters inside array items by appending a sentinel
                # after PlistBuddy's own single trailing newline and stripping only that exact 2-char suffix (B5-04).
                if ! item_raw=$({ /usr/libexec/PlistBuddy -c "Print :displayOrder:$idx" "$ql_snap_plist" 2>/dev/null; rc=$?; printf 'X'; exit "$rc"; }); then
                    printf 'Warning: failed to read Quick Look displayOrder item %s during rollback.\n' "$idx" >&2
                    restore_rc=1
                    break
                fi
                item="${item_raw%$'\nX'}"
                if [ "$item" = "$item_raw" ]; then
                    item="${item_raw%X}"
                fi
                items+=("$item")
                idx=$((idx + 1))
            done
            count=${#items[@]}
            if [ "$restore_rc" -eq 0 ] && [ "$count" -eq "$expected_count" ]; then
                if [ "$count" -gt 0 ]; then
                    "$defaults_bin" write "$ql_domain" displayOrder -array "${items[@]}" || {
                        printf '%s\n' 'Warning: failed to restore Quick Look displayOrder preference.' >&2
                        restore_rc=1
                    }
                else
                    "$defaults_bin" write "$ql_domain" displayOrder -array || {
                        printf '%s\n' 'Warning: failed to restore empty Quick Look displayOrder preference.' >&2
                        restore_rc=1
                    }
                fi
            else
                restore_rc=1
            fi
        elif [ "$after_has_order" = true ]; then
            "$defaults_bin" delete "$ql_domain" displayOrder || {
                printf '%s\n' 'Warning: failed to remove added Quick Look displayOrder preference.' >&2
                restore_rc=1
            }
        fi
    fi

    # Re-read and type-check userHasOrdered freshly immediately before restoring it in legacy mode (B8-09).
    if [ "$should_restore_flag" = true ]; then
        local flag_recheck_plist="$work/ql-domain-flag-recheck.plist"
        local fr_rc=0 fr_flag="" fr_flag_xml=""
        "$defaults_bin" export "$ql_domain" "$flag_recheck_plist" >/dev/null 2>&1 || fr_rc=$?
        if [ "$fr_rc" -eq 0 ] && [ -s "$flag_recheck_plist" ] && /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$flag_recheck_plist" >/dev/null 2>&1; then
            fr_flag_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :userHasOrdered' "$flag_recheck_plist" 2>/dev/null || true)
            if /usr/bin/perl -0777 -ne 'exit((m{<plist\b[^>]*>\s*<true\s*/>\s*</plist>}s) ? 0 : 1)' <<<"$fr_flag_xml"; then
                fr_flag="true"
            fi
        fi
        if [ "$fr_flag" = "true" ]; then
            if [ "$ql_has_user_has_ordered" = true ]; then
                "$defaults_bin" write "$ql_domain" userHasOrdered -bool "$ql_orig_user_has_ordered" || {
                    printf '%s\n' 'Warning: failed to restore Quick Look userHasOrdered preference.' >&2
                    restore_rc=1
                }
            else
                "$defaults_bin" delete "$ql_domain" userHasOrdered || {
                    printf '%s\n' 'Warning: failed to remove added Quick Look userHasOrdered preference.' >&2
                    restore_rc=1
                }
            fi
        else
            should_restore_flag=false
        fi
    fi

    # Verify round-trip readback after restoring keys (P2-02).
    if [ "$restore_rc" -eq 0 ]; then
        local verify_plist="$work/ql-domain-verify.plist"
        local v_err="" v_rc=0 v_has_order=false v_order_xml="" v_has_flag=false v_flag=""
        v_err=$("$defaults_bin" export "$ql_domain" "$verify_plist" 2>&1) || v_rc=$?
        if [ "$v_rc" -eq 0 ] && [ -s "$verify_plist" ] && /usr/libexec/PlistBuddy -c 'Print' "$verify_plist" >/dev/null 2>&1; then
            if /usr/libexec/PlistBuddy -c 'Print :displayOrder' "$verify_plist" >/dev/null 2>&1; then
                v_has_order=true
                v_order_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :displayOrder' "$verify_plist" 2>/dev/null || true)
            fi
            if /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$verify_plist" >/dev/null 2>&1; then
                v_has_flag=true
                v_flag=$(/usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$verify_plist" 2>/dev/null || true)
            fi
        elif [ "$v_rc" -ne 0 ] && printf '%s\n' "$v_err" | /usr/bin/grep -qi 'does not exist'; then
            local listed_rc=0
            ql_domain_listed || listed_rc=$?
            if [ "$listed_rc" -ne 1 ]; then
                restore_rc=1
            fi
        else
            restore_rc=1
        fi
        if [ "$restore_rc" -eq 0 ]; then
            if [ "$ql_has_display_order" != "$v_has_order" ] || [ "$ql_orig_display_order_xml" != "$v_order_xml" ] \
                || [ "$ql_has_user_has_ordered" != "$v_has_flag" ] || [ "$ql_orig_user_has_ordered" != "$v_flag" ]; then
                printf '%s\n' 'Warning: restored Quick Look preferences did not match snapshot on readback.' >&2
                restore_rc=1
            fi
        fi
    fi

    return "$restore_rc"
}

on_signal() {
    local sig="$1"
    signal_exit=$((128 + sig))
    exit "$signal_exit"
}

cleanup() {
    local status=$?
    # Disable errexit inside cleanup so a secondary failure (e.g. rm failing on target)
    # NEVER aborts Quick Look preference rollback, backup reporting, or lock release (B5-01).
    set +e
    # Shield rollback against a second signal and prevent re-entrant EXIT dispatch (P1-01).
    trap '' HUP INT TERM
    trap - EXIT
    if [ "$signal_exit" -ne 0 ]; then
        status="$signal_exit"
    elif [ "$install_completed" != true ] && [ "$status" -eq 0 ]; then
        status=1
    fi
    local keep_work=false
    if { [ "$status" -ne 0 ] || [ "$install_completed" != true ]; } && [ -n "$work" ] && [ -d "$work" ]; then
        if { [ -e "$target" ] || [ -L "$target" ]; } && [ -n "$staged_object_id" ]; then
            local current_id
            current_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            if [ "$current_id" = "$staged_object_id" ]; then
                if rm -rf "$target"; then
                    placed=true
                else
                    keep_work=true
                    printf 'Failed to remove staged %s during rollback; backup preserved at %s/previous.app\n' "$target" "$work" >&2
                fi
            elif [ "$placed" = true ]; then
                keep_work=true
                printf 'Target %s ownership changed during rollback; leaving current installation untouched and preserving backup at %s/previous.app\n' "$target" "$work" >&2
            fi
        fi
        if [ "$keep_work" = false ]; then
            if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
                if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                    local prev_id restored_id
                    prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
                    # Atomic exclusive restore via renameatx_np(RENAME_EXCL) + dev:ino check so a
                    # concurrent installer creating target cannot cause previous.app nesting (B7-18).
                    if /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" <<'JXA_RESTORE_EXCL'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) {
        throw Error('renameatx_np RENAME_EXCL restore failed for ' + argv[1] + ' (rc=' + rc + ')');
    }
}
JXA_RESTORE_EXCL
                    then
                        restored_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
                        if [ -n "$prev_id" ] && [ "$restored_id" = "$prev_id" ]; then
                            if [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                                local rereg_ls_out="$work/rereg-ls.out" rereg_pk_out="$work/rereg-pk.out"
                                local rereg_ls_rc=0 rereg_pk_rc=0
                                run_bounded_cmd "$rereg_ls_out" "$lsregister_bin" -f "$target" || rereg_ls_rc=$?
                                rm -f "$rereg_ls_out" || true
                                if [ "$rereg_ls_rc" -eq 125 ]; then
                                    keep_work=true
                                    printf 'Warning: restored LaunchServices registration timed out with unresolved child ownership.\n' >&2
                                else
                                    run_bounded_cmd "$rereg_pk_out" "$pluginkit_bin" -a "$target/Contents/PlugIns/MarkdownPreview.appex" || rereg_pk_rc=$?
                                    rm -f "$rereg_pk_out" || true
                                    if [ "$rereg_pk_rc" -ne 0 ]; then
                                        keep_work=true
                                        printf 'Warning: restored Quick Look plugin re-registration failed (rc=%s).\n' "$rereg_pk_rc" >&2
                                    fi
                                fi
                            fi
                            printf '%s\n' 'Registration failed; previous application restored.' >&2
                        else
                            keep_work=true
                            printf 'Restored %s identity mismatch (%s != %s).\n' "$target" "$restored_id" "$prev_id" >&2
                        fi
                    else
                        keep_work=true
                        printf 'Registration failed and restoring the previous application failed; backup preserved at %s/previous.app\n' "$work" >&2
                    fi
                else
                    keep_work=true
                    printf 'Target %s already exists; backup preserved at %s/previous.app\n' "$target" "$work" >&2
                fi
            elif [ "$placed" = true ]; then
                printf '%s\n' 'Registration failed; incomplete installation removed.' >&2
            fi
        fi
        if [ "$repair_started" = true ]; then
            local ql_keys_rc=0
            restore_ql_keys_if_changed || ql_keys_rc=$?
            if [ "$ql_keys_rc" -ne 0 ]; then
                keep_work=true
                printf 'Quick Look preference recovery failed; original snapshot preserved at %s\n' "$ql_snap_plist" >&2
            fi
            if [ "$ql_keys_rc" -ne 125 ]; then
                if ! restore_ql_election_if_changed; then
                    keep_work=true
                    printf 'Quick Look extension election recovery failed; original snapshot preserved at %s\n' "$ql_election_snap" >&2
                fi
            fi
        fi
    fi
    if [ "$keep_work" = false ] && [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work" || true
    fi
    release_lock
    exit "$status"
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM
trap cleanup EXIT

acquire_lock
verify_replaceable_target "$target"
work=$(umask 077 && mktemp -d "$app_dir/.flux-install.XXXXXX")
# Resolve snapshot errors BEFORE copying, placing, modifying preferences, or starting repair.
snapshot_ql_keys
snapshot_ql_election

# Copy source into private staging BEFORE clearing quarantine or executing any helper so the
# caller's source bundle remains byte-for-byte and metadata-identical on both success and failure (B8-11).
/usr/bin/ditto "$source_app" "$work/FluxMarkdown.app"
/usr/bin/xattr -dr com.apple.quarantine "$work/FluxMarkdown.app"
/usr/bin/codesign --verify --deep --strict "$work/FluxMarkdown.app"
staged_object_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app")
# Snapshot default Markdown editor state AFTER acquiring the installer lock using the private staged copy (B5-05, B8-11).
editor_state=$("$work/FluxMarkdown.app/Contents/MacOS/FluxMarkdown" --default-md-state)

# Only move a previously verified FluxMarkdown bundle; if destination was initially absent,
# go straight to RENAME_EXCL so an unrelated directory created during staging is NEVER discarded (B11-01).
if [ "$initial_target_state" = "present" ]; then
    pre_move_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
    if [ "$pre_move_id" != "$initial_target_id" ]; then
        printf 'Target %s changed during staging (%s != %s); aborting without touching it.\n' "$target" "${pre_move_id:-absent}" "$initial_target_id" >&2
        exit 1
    fi
    mv "$target" "$work/previous.app"
    moved_prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
    if [ "$moved_prev_id" != "$initial_target_id" ]; then
        if /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" <<'JXA_RESTORE_RACE'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) throw Error('restore race failed rc=' + rc);
}
JXA_RESTORE_RACE
        then
            printf 'Target %s changed during backup move (%s != %s); restored untouched and aborting.\n' "$target" "$moved_prev_id" "$initial_target_id" >&2
        else
            keep_work=true
            printf 'Target %s changed during backup move (%s != %s); preserved moved directory at %s/previous.app.\n' "$target" "$moved_prev_id" "$initial_target_id" "$work" >&2
        fi
        exit 1
    fi
fi
# Atomic exclusive placement via macOS renameatx_np(RENAME_EXCL) so a concurrent non-locked
# writer recreating FluxMarkdown.app fails cleanly instead of nesting FluxMarkdown.app/FluxMarkdown.app (P2-01).
if ! /usr/bin/osascript -l JavaScript - "$work/FluxMarkdown.app" "$target" <<'JXA_PLACE'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) {
        throw Error('renameatx_np RENAME_EXCL failed for ' + argv[1] + ' (rc=' + rc + ')');
    }
}
JXA_PLACE
then
    printf 'Atomic exclusive placement of %s failed (target may have been recreated concurrently); aborting.\n' "$target" >&2
    exit 1
fi
placed=true
placed_object_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
if [ "$placed_object_id" != "$staged_object_id" ]; then
    printf 'Placed %s identity (%s) does not match staged bundle (%s); aborting.\n' "$target" "$placed_object_id" "$staged_object_id" >&2
    exit 1
fi

repair_started=true
repair_output=$(FLUX_QL_CHANGE_LEDGER="$work/ql-changes.json" "$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state")
if [ -n "$repair_output" ]; then
    printf '%s\n' "$repair_output"
fi
final_object_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
if [ "$final_object_id" != "$staged_object_id" ]; then
    printf 'Target %s identity changed during repair (%s != %s); aborting.\n' "$target" "$final_object_id" "$staged_object_id" >&2
    exit 1
fi
editor_verification=$(printf '%s\n' "$repair_output" | /usr/bin/awk -F= '$1 == "editor_verification" { val = $2 } END { print val }')
install_completed=true
case "$editor_verification" in
    preserved)
        printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Existing editor preferences preserved.'
        ;;
    no-prior-editor)
        printf '%s\n' 'FluxMarkdown installed and Quick Look registered. No prior Markdown editor preference was recorded.'
        ;;
    third-party-changed)
        printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Existing editor preference could not be restored automatically; check "Open With" in Finder.'
        ;;
    *)
        printf '%s\n' 'FluxMarkdown installed and Quick Look registered. Editor preference preservation could not be confirmed; check "Open With" in Finder if needed.'
        ;;
esac
