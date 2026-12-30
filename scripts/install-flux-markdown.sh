#!/bin/bash
# Vendor-owned Homebrew installer. This script owns placement because Homebrew's
# installer artifact runs before app artifacts; no postflight sandbox is used.
set -euo pipefail

uninstall_mode=false
source_app=""
app_dir=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --uninstall) uninstall_mode=true; shift ;;
        --source) [ "$#" -ge 2 ]; source_app="$2"; shift 2 ;;
        --appdir) [ "$#" -ge 2 ]; app_dir="$2"; shift 2 ;;
        *) printf '%s\n' 'Usage: install-flux-markdown.sh --source APP --appdir DIRECTORY | --uninstall --appdir DIRECTORY' >&2; exit 2 ;;
    esac
done
if [ "$uninstall_mode" = true ]; then
    if [ -n "$source_app" ]; then
        printf '%s\n' 'Usage: install-flux-markdown.sh --uninstall --appdir DIRECTORY (do not combine with --source)' >&2
        exit 2
    fi
    [[ "$app_dir" = /* ]] || { printf '%s\n' 'Absolute application directory required.' >&2; exit 2; }
    case "$app_dir" in
        *$'\n'*|*$'\r'*) printf '%s\n' 'Application directory path must not contain newline or carriage return characters.' >&2; exit 2 ;;
    esac
    app_dir_sentinel=$(/usr/bin/perl -MFile::Spec -e '
        my $d = $ARGV[0];
        my $n = File::Spec->canonpath($d);
        die "Invalid appdir\n" unless defined($n) && length($n);
        print $n, "x";
    ' -- "$app_dir") || exit 2
    app_dir="${app_dir_sentinel%x}"
    case "$app_dir" in
        *$'\n'*|*$'\r'*) printf '%s\n' 'Normalized application directory path contains unsupported newline characters.' >&2; exit 2 ;;
    esac
else
[[ "$source_app" = /* && "$app_dir" = /* ]] || { printf '%s\n' 'Absolute source and application directory required.' >&2; exit 2; }
# B30-09: Reject unsupported newline/CR bytes BEFORE creating directories and normalize path
# across the shell boundary using a trailing sentinel so trailing LF bytes can NEVER be stripped
# onto a sibling directory!
case "$source_app" in
    *$'\n'*|*$'\r'*) printf '%s\n' 'Source application path must not contain newline or carriage return characters.' >&2; exit 2 ;;
esac
case "$app_dir" in
    *$'\n'*|*$'\r'*) printf '%s\n' 'Application directory path must not contain newline or carriage return characters.' >&2; exit 2 ;;
esac
[ -d "$source_app" ] && [ -x "$source_app/Contents/MacOS/FluxMarkdown" ] || exit 2
identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$source_app/Contents/Info.plist")
[ "$identifier" = 'com.xykong.Markdown' ] || exit 2
/usr/bin/codesign --verify --deep --strict "$source_app"
# B28-02 & B30-09: Normalize trailing slashes and redundant path components while preserving all
# path bytes via a trailing 'x' sentinel; check helper exit and reject resolved newlines BEFORE mkdir!
app_dir_sentinel=$(/usr/bin/perl -MFile::Spec -e '
    my $d = $ARGV[0];
    my $n = File::Spec->canonpath($d);
    die "Invalid appdir\n" unless defined($n) && length($n);
    print $n, "x";
' -- "$app_dir") || exit 2
app_dir="${app_dir_sentinel%x}"
case "$app_dir" in
    *$'\n'*|*$'\r'*) printf '%s\n' 'Normalized application directory path contains unsupported newline characters.' >&2; exit 2 ;;
esac
# R61 B-F10: Enforce the exact same final-component non-symlink directory rule on install as on
# uninstall BEFORE creating directories, staging files, or touching locks so an install can never
# succeed under a symlinked --appdir that `--uninstall` refuses to remove.
if [ -L "$app_dir" ] || { [ -e "$app_dir" ] && [ ! -d "$app_dir" ]; }; then
    printf 'Refusing installation: application directory %s is a symlink or non-directory; pass the real directory path.\n' "$app_dir" >&2
    exit 2
fi
# Keep $source_app strictly read-only: BEFORE creating directories or locks, resolve existing
# ancestors, compare filesystem identities, and reject any containment of the staging parent
# inside the source bundle OR any overlap between the source bundle and final target (B8-11, B32-07).
/usr/bin/perl -MCwd=realpath -MFile::Spec -MFile::Basename=dirname -e '
    my ($src_raw, $dir_raw) = @ARGV;
    my $src_real = realpath($src_raw);
    die "Cannot resolve source application path: $src_raw\n" unless defined($src_real) && length($src_real);
    my @src_st = stat($src_real) or die "Cannot stat source application: $src_real ($!)\n";
    my $src_id = "$src_st[0]:$src_st[1]";

    my $resolve_with_ancestors = sub {
        my ($p) = @_;
        my @tail = ();
        my $cur = File::Spec->canonpath($p);
        while (!-e $cur && !-l $cur) {
            my $parent = dirname($cur);
            last if $parent eq $cur;
            my $base = $cur;
            $base =~ s{\A.*/}{};
            if ($base eq "..") {
                die "Refusing destination --appdir ($dir_raw) containing '..' traversal after nonexistent directory component\n";
            }
            unshift @tail, $base if length($base);
            $cur = $parent;
        }
        for my $seg (@tail) {
            if ($seg eq "..") {
                die "Refusing destination --appdir ($dir_raw) containing '..' traversal after nonexistent directory component\n";
            }
        }
        my $base_real = realpath($cur);
        die "Cannot resolve ancestor of path: $p\n" unless defined($base_real) && length($base_real);
        return @tail ? File::Spec->canonpath(File::Spec->catfile($base_real, @tail)) : $base_real;
    };

    my $dir_real = $resolve_with_ancestors->($dir_raw);
    my $tgt_real = $resolve_with_ancestors->(File::Spec->catfile($dir_real, "FluxMarkdown.app"));

    my $contains_or_eq = sub {
        my ($outer, $inner) = @_;
        my $o = ($outer eq "/") ? "/" : $outer;
        my $i = ($inner eq "/") ? "/" : $inner;
        return 1 if $i eq $o;
        return 1 if $o eq "/" || index($i, "$o/") == 0;
        # Also catch macOS case-insensitive APFS spelling aliases!
        my $ol = lc($o);
        my $il = lc($i);
        return 1 if $il eq $ol || index($il, "$ol/") == 0;
        return 0;
    };

    # Walk existing ancestors of $dir_real and compare (dev, ino) with $src_real.
    my $probe = $dir_real;
    while (1) {
        if (-e $probe) {
            if (my @pst = stat($probe)) {
                if ("$pst[0]:$pst[1]" eq $src_id) {
                    die "Refusing destination --appdir inside source bundle ($dir_raw -> $dir_real overlaps $src_real)\n";
                }
            }
        }
        my $par = dirname($probe);
        last if $par eq $probe;
        $probe = $par;
    }

    if ($contains_or_eq->($src_real, $dir_real)) {
        die "Refusing destination --appdir ($dir_raw -> $dir_real) inside source bundle ($src_real)\n";
    }
    if ($contains_or_eq->($src_real, $tgt_real) || $contains_or_eq->($tgt_real, $src_real)) {
        die "Refusing overlapping source ($src_real) and installation target ($tgt_real)\n";
    }
    if (-e $tgt_real || -l $tgt_real) {
        if (my @tst = stat($tgt_real)) {
            if ("$tst[0]:$tst[1]" eq $src_id) {
                die "Refusing target ($tgt_real) that resolves to the source application ($src_real)\n";
            }
        }
    }
' -- "$source_app" "$app_dir" || exit 2
mkdir -p "$app_dir"
fi
# B34-05: Recheck physical (st_dev, st_ino) and containment of $app_dir and $app_dir/FluxMarkdown.app
# against $source_app AFTER mkdir and again before target replacement/exchange so source can NEVER be overwritten!
verify_source_distinct_from_destination() {
    /usr/bin/perl -MCwd=realpath -MFile::Spec -MFile::Basename=dirname -e '
        my ($src_raw, $dir_raw) = @ARGV;
        my $src_real = realpath($src_raw);
        die "Cannot resolve source application path: $src_raw\n" unless defined($src_real) && length($src_real);
        my @src_st = stat($src_real) or die "Cannot stat source application: $src_real ($!)\n";
        my $src_id = "$src_st[0]:$src_st[1]";

        my $dir_real = realpath($dir_raw);
        die "Cannot resolve application directory path: $dir_raw\n" unless defined($dir_real) && length($dir_real);
        my $tgt_real = File::Spec->catfile($dir_real, "FluxMarkdown.app");

        my $contains_or_eq = sub {
            my ($outer, $inner) = @_;
            my $o = ($outer eq "/") ? "/" : $outer;
            my $i = ($inner eq "/") ? "/" : $inner;
            return 1 if $i eq $o || $o eq "/" || index($i, "$o/") == 0;
            my ($ol, $il) = (lc($o), lc($i));
            return 1 if $il eq $ol || index($il, "$ol/") == 0;
            return 0;
        };

        my $probe = $dir_real;
        while (1) {
            if (my @pst = stat($probe)) {
                if ("$pst[0]:$pst[1]" eq $src_id) {
                    die "Refusing destination --appdir ($dir_raw -> $dir_real) overlapping source bundle ($src_real)\n";
                }
            }
            my $par = dirname($probe);
            last if $par eq $probe;
            $probe = $par;
        }
        if ($contains_or_eq->($src_real, $dir_real)) {
            die "Refusing destination --appdir ($dir_raw -> $dir_real) inside source bundle ($src_real)\n";
        }
        if ($contains_or_eq->($src_real, $tgt_real) || $contains_or_eq->($tgt_real, $src_real)) {
            die "Refusing overlapping source ($src_real) and installation target ($tgt_real)\n";
        }
        if (-e $tgt_real || -l $tgt_real) {
            if (my @tst = stat($tgt_real)) {
                if ("$tst[0]:$tst[1]" eq $src_id) {
                    die "Refusing installation target ($tgt_real) matching source bundle identity ($src_real)\n";
                }
            }
        }
    ' -- "$source_app" "$app_dir"
}
if [ "$uninstall_mode" != true ]; then
    verify_source_distinct_from_destination || exit 2
fi
# B30-21: Validate explicit command timeout once against the unified finite decimal range [0.01, 120]
# and emit non-exponent decimal notation so callers and the Perl supervisor agree strictly.
if [ -n "${FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS:-}" ]; then
    validated_cmd_timeout=$(/usr/bin/perl -e '
        my $raw = $ARGV[0];
        $raw =~ s/^\s+|\s+$//g;
        die "Invalid FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS: $ARGV[0] (must be finite decimal in [0.01, 120])\n"
            unless defined($raw) && $raw =~ /\A(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?\z/;
        my $val = 0 + $raw;
        die "Invalid FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS: $ARGV[0] (must be in [0.01, 120])\n"
            unless $val >= 0.01 && $val <= 120;
        my $fmt = sprintf("%.6f", $val);
        $fmt =~ s/\.?0+\z//;
        print $fmt;
    ' -- "$FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS") || exit 2
    export FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS="$validated_cmd_timeout"
fi
target="$app_dir/FluxMarkdown.app"
quarantine_journal_file="$app_dir/.flux-install.quarantine.json"
editor_state=""

defaults_bin="${FLUX_DEFAULTS_BIN:-/usr/bin/defaults}"
lsregister_bin="${FLUX_LSREGISTER_BIN:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
pluginkit_bin="${FLUX_PLUGINKIT_BIN:-/usr/bin/pluginkit}"
lock_timeout="${FLUX_INSTALL_LOCK_TIMEOUT:-60}"
# B14-11 & B23-07: Shared per-user lock (FD 8) and durable Quick Look coordination state
# stored under Application Support by default (immune to ~/Library/Caches purges!).
if [ -n "${FLUX_QL_USER_LOCK_FILE:-}" ]; then
    ql_user_lock_file="$FLUX_QL_USER_LOCK_FILE"
    ql_user_commit_state_file="${FLUX_QL_USER_COMMIT_STATE_FILE:-${ql_user_lock_file}.ql-commit-state.json}"
    ql_native_repair_dir="$(/usr/bin/dirname "$ql_user_lock_file")"
else
    ql_native_repair_dir="${HOME}/Library/Application Support/FluxMarkdown"
    ql_user_lock_file="${ql_native_repair_dir}/ql-transaction.flock"
    ql_user_commit_state_file="${FLUX_QL_USER_COMMIT_STATE_FILE:-${ql_native_repair_dir}/ql-commit-state.json}"
fi
ql_native_repair_lock_file="${FLUX_QL_NATIVE_REPAIR_LOCK_FILE:-${ql_native_repair_dir}/QuickLookRepairGlobal.lock}"
ql_native_gui_ledger_file="${FLUX_QL_NATIVE_GUI_LEDGER_FILE:-${ql_native_repair_dir}/QuickLookRepairLedger.json}"
ql_user_unresolved_file="${ql_user_lock_file}.unresolved-owner"
export FLUX_QL_USER_UNRESOLVED_FILE="$ql_user_unresolved_file"
ql_user_lock_acquired=false
ql_native_repair_lock_acquired=false
ql_base_commit_seq=""
ql_base_commit_epoch=""
ql_commit_tx_id=""
lock_file="$app_dir/.flux-install.flock"
lock_acquired=false
txn_file="$app_dir/.flux-install.txn.json"
placement_receipt_file="$app_dir/.flux-placement-receipt.json"
txn_owned_by_this_run=false
work=""
owned_work=""
run_stage_dir=""
work_dir_id=""
placed=false
staged_object_id=""
editor_baseline_needs_restore=false
repair_started=false
repair_in_progress_recorded=false
ql_registration_intent_recorded=false
install_completed=false
signal_exit=0
keep_work_on_exit=false
unresolved_child_ownership=false
lock_unresolved_file="$app_dir/.flux-install.unresolved-owner"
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

validate_flux_bundle_at_path() {
    local bundle_path="$1"
    if [ -L "$bundle_path" ] || [ ! -d "$bundle_path" ]; then
        return 1
    fi
    if [ ! -f "$bundle_path/Contents/Info.plist" ] || [ ! -x "$bundle_path/Contents/MacOS/FluxMarkdown" ]; then
        return 1
    fi
    local bid=""
    bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle_path/Contents/Info.plist" 2>/dev/null || true)
    [ "$bid" = 'com.xykong.Markdown' ]
}

# Capture directory dev:ino BEFORE validation and require it to match AFTER validation (B10-01, B11-01, B12-03).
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
    local pre_id="" post_id=""
    pre_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$pre_id" ]; then
        printf 'Refusing to replace %s because its file identity could not be read.\n' "$dst" >&2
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
    post_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$post_id" ] || [ "$post_id" != "$pre_id" ]; then
        printf 'Refusing to replace %s because its directory identity changed during validation (%s -> %s).\n' "$dst" "$pre_id" "${post_id:-absent}" >&2
        return 1
    fi
    verify_source_distinct_from_destination || return 1
    initial_target_id="$pre_id"
    initial_target_state="present"
    return 0
}

# Bounded command helper using CLOCK_MONOTONIC:
# - Defers HUP/INT/TERM inside the supervisor so a group-wide interrupt still stops & reaps the
#   owned worker process group before exiting (B13-04).
# - Persists a checked, fsynced in-flight ownership record BEFORE releasing the worker to exec,
#   and retires it ONLY after confirmed process-group quiescence (B13-04, B13-11).
# - Tracks BOTH leader PID reaping AND full process-group quiescence through SIGTERM -> SIGKILL
#   escalation, returning 125 whenever any process-group member survives (B10-17, B11-05, B11-06, B12-08, B12-09).
PERL_GROUP_SUPERVISOR='
use strict;
use warnings;
use IO::Handle;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
use POSIX qw(:sys_wait_h :errno_h);

my ($timeout, $out_path, $err_path, $unresolved_path, $user_unresolved_path, $marker_path, @cmd) = @ARGV;
# B30-21: Parse unified finite numeric grammar and enforce [0.01, 120] strictly (rejecting values below resolution).
if (!defined($timeout) || !length($timeout)) {
    $timeout = 15;
} else {
    $timeout =~ s/^\s+|\s+$//g;
    if ($timeout !~ /\A(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][+-]?\d+)?\z/) {
        warn "Invalid supervisor timeout: $timeout\n";
        exit 2;
    }
    $timeout = 0 + $timeout;
    if ($timeout < 0.01 || $timeout > 120) {
        warn "Out-of-range supervisor timeout: $timeout (must be in [0.01, 120])\n";
        exit 2;
    }
}
$user_unresolved_path = ($ENV{FLUX_QL_USER_UNRESOLVED_FILE} // "") unless defined $user_unresolved_path && length($user_unresolved_path);
my @owner_paths = ();
my %seen_owner = ();
for my $p ($unresolved_path, $user_unresolved_path) {
    next unless defined $p && length($p);
    next if $seen_owner{$p}++;
    push @owner_paths, $p;
}

# B14-12 & B15-03: Refuse to launch another helper or overwrite ANY existing unresolved ownership marker!
for my $p (@owner_paths) {
    if (-e $p || -l $p) {
        exit 125;
    }
}

my $interrupted_sig = 0;
my %sig_num = (HUP => 1, INT => 2, TERM => 15);
for my $s (keys %sig_num) {
    next if defined($SIG{$s}) && $SIG{$s} eq "IGNORE";
    my $n = $sig_num{$s};
    $SIG{$s} = sub { $interrupted_sig ||= $n; };
}

my $now = sub { clock_gettime(CLOCK_MONOTONIC) };
# B22-09: Start the shared monotonic budget BEFORE dispatch so spawn + execution share one deadline.
my $deadline = $now->() + $timeout;

pipe(my $gate_r, my $gate_w) or die "pipe failed: $!\n";
my $orig_ppid = getppid();
my $pid = fork();
die "fork failed: $!\n" unless defined $pid;
if ($pid == 0) {
    close($gate_w);
    # R42 F-14: Preserve FD 7 strictly for verified native global-lock handoff when explicitly
    # requested by cooperating native helpers; close FD 7 for all other child processes!
    my $inherit_fd = defined($ENV{FLUX_QL_GLOBAL_LOCK_INHERITED_FD}) ? $ENV{FLUX_QL_GLOBAL_LOCK_INHERITED_FD} : "";
    if ($inherit_fd ne "7") {
        POSIX::close(7);
    } else {
        my $fd_flags = POSIX::fcntl(7, POSIX::F_GETFD, 0);
        if (defined($fd_flags) && ($fd_flags & POSIX::FD_CLOEXEC)) {
            POSIX::fcntl(7, POSIX::F_SETFD, $fd_flags & ~POSIX::FD_CLOEXEC);
        }
    }
    POSIX::close(8);
    POSIX::close(9);
    POSIX::setpgid(0, 0);
    $SIG{HUP} = "DEFAULT";
    $SIG{INT} = "DEFAULT";
    $SIG{TERM} = "DEFAULT";
    my $buf = "";
    my $nread = POSIX::read(fileno($gate_r), $buf, 1);
    close($gate_r);
    exit(126) if !defined($nread) || $nread != 1 || $buf ne "G";
    open(STDOUT, ">", $out_path) or exit 127;
    if (defined $err_path && length($err_path) && $err_path ne $out_path) {
        open(STDERR, ">", $err_path) or exit 127;
    } else {
        open(STDERR, ">&STDOUT") or exit 127;
    }
    exec { $cmd[0] } @cmd;
    exit 127;
}
close($gate_r);
POSIX::setpgid($pid, $pid);

my $group_alive = sub {
    $! = 0;
    my $res = kill(0, -$pid);
    return 1 if $res > 0;
    return 1 if $! == POSIX::EPERM;
    return 0;
};
my $write_atomic_owner = sub {
    my ($path) = @_;
    return 1 unless defined $path && length($path);
    my $tmp = "$path.tmp.$$";
    open(my $uf, ">", $tmp) or return 0;
    if (!(print $uf "$pid\n") || !$uf->flush() || !defined($uf->sync())) {
        close($uf);
        unlink($tmp);
        return 0;
    }
    if (!close($uf)) {
        unlink($tmp);
        return 0;
    }
    if (!rename($tmp, $path)) {
        unlink($tmp);
        return 0;
    }
    my $pdir = $path;
    $pdir =~ s{/[^/]+$}{};
    $pdir = "." if $pdir eq $path || !length($pdir);
    opendir(my $dh, $pdir) or return 0;
    my $dfd = fileno($dh);
    if (!defined($dfd)) { closedir($dh); return 0; }
    open(my $dfh, "<&", $dfd) or do { closedir($dh); return 0; };
    my $dsync = defined($dfh->sync());
    close($dfh);
    closedir($dh);
    return $dsync ? 1 : 0;
};
my $write_all_owners = sub {
    my $all_ok = 1;
    for my $p (@owner_paths) {
        if (!$write_atomic_owner->($p)) {
            $all_ok = 0;
        }
    }
    return $all_ok;
};
my $retire_owner = sub {
    for my $p (@owner_paths) {
        if (open(my $rf, "<", $p)) {
            my $cur = <$rf>;
            close($rf);
            $cur =~ s/^\s+|\s+$//g if defined $cur;
            unlink($p) if defined $cur && $cur eq "$pid";
        }
    }
};
my $mark_unresolved_extra = sub {
    if (defined $marker_path && length($marker_path)) {
        $write_atomic_owner->($marker_path);
    }
    $write_all_owners->();
};
my $bounded_kill_reap = sub {
    kill "KILL", -$pid;
    kill "KILL", $pid;
    my $kd = $now->() + 2.0;
    my $done_reaped = 0;
    while ($now->() < $kd) {
        my $w = waitpid($pid, WNOHANG);
        if ($w == $pid || $w < 0) { $done_reaped = 1; }
        last if $done_reaped && !$group_alive->();
        sleep 0.02;
    }
    if ($done_reaped && !$group_alive->()) {
        $retire_owner->();
    } else {
        $mark_unresolved_extra->();
    }
};

# Checked prerequisite (B15-03): persist BOTH destination and per-user group ownership BEFORE releasing child!
if (!$write_all_owners->()) {
    close($gate_w);
    $bounded_kill_reap->();
    exit 125;
}
if (defined $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} && $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} =~ /^\d+$/ && $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} > 0) {
    sleep($ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_DELAY_MS} / 1000.0);
}
if (defined $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL} && $ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL} =~ /^(1|2|15)$/) {
    $interrupted_sig ||= ($ENV{FLUX_TEST_SUPERVISOR_PRE_GATE_SIGNAL} + 0);
}
# B32-18: Recheck signal, parent liveness, and shared monotonic deadline BEFORE opening the gate!
if ($interrupted_sig || getppid() != $orig_ppid || $now->() >= $deadline) {
    my $pre_sig = $interrupted_sig;
    my $pre_orphan = (getppid() != $orig_ppid) ? 1 : 0;
    my $pre_expired = (!$pre_sig && !$pre_orphan && $now->() >= $deadline) ? 1 : 0;
    close($gate_w);
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    my $reap_dl = $now->() + 1.0;
    my $pre_reaped = 0;
    while ($now->() < $reap_dl) {
        my $w = waitpid($pid, WNOHANG);
        if ($w == $pid || $w < 0) { $pre_reaped = 1; }
        last if $pre_reaped && !$group_alive->();
        sleep 0.01;
    }
    if (!$pre_reaped || $group_alive->()) {
        $bounded_kill_reap->();
        exit 125 if $group_alive->();
    } else {
        $retire_owner->();
    }
    exit(128 + $pre_sig) if $pre_sig;
    exit(124) if $pre_expired;
    exit(143);
}
my $nw = POSIX::write(fileno($gate_w), "G", 1);
close($gate_w);
if (!defined($nw) || $nw != 1) {
    $bounded_kill_reap->();
    exit 125;
}

my $reaped = 0;
my $status = 0;
my $timed_out = 0;
while (1) {
    if ($interrupted_sig || getppid() != $orig_ppid) { last; }
    my $w = waitpid($pid, WNOHANG);
    if ($w == $pid) {
        $status = $?;
        $reaped = 1;
        # B22-09: Reject post-deadline completion even if observed on the boundary wakeup.
        $timed_out = 1 if $now->() > $deadline;
        last;
    }
    if ($w < 0) { $reaped = 1; $status = 1 << 8; last; }
    my $rem = $deadline - $now->();
    if ($rem <= 0) { $timed_out = 1; last; }
    my $sl = $rem < 0.05 ? $rem : 0.05;
    sleep($sl) if $sl > 0;
}

if (!$reaped) {
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    kill "TERM", -$pid;
    kill "TERM", $pid;
    my $term_deadline = $now->() + 1.0;
    while ($now->() < $term_deadline) {
        if (!$reaped) {
            my $w = waitpid($pid, WNOHANG);
            if ($w == $pid) { $status = $?; $reaped = 1; }
            elsif ($w < 0) { $reaped = 1; }
        }
        last if $reaped && !$group_alive->();
        my $rem = $term_deadline - $now->();
        last if $rem <= 0;
        sleep($rem < 0.05 ? $rem : 0.05);
    }
    if (!$reaped || $group_alive->()) {
        kill "KILL", -$pid;
        kill "KILL", $pid if !$reaped;
        my $kill_deadline = $now->() + 5.0;
        while ($now->() < $kill_deadline) {
            if (!$reaped) {
                my $w = waitpid($pid, WNOHANG);
                if ($w == $pid) { $status = $?; $reaped = 1; }
                elsif ($w < 0) { $reaped = 1; }
            }
            last if $reaped && !$group_alive->();
            my $rem = $kill_deadline - $now->();
            last if $rem <= 0;
            sleep($rem < 0.05 ? $rem : 0.05);
        }
    }
    if (!$reaped || $group_alive->()) {
        $mark_unresolved_extra->();
        exit 125;
    }
    $retire_owner->();
    exit(128 + $interrupted_sig) if $interrupted_sig;
    exit 124 if $timed_out;
    exit 143;
}

my $forced_group_term = 0;
my $forced_group_kill = 0;
if ($group_alive->()) {
    $SIG{HUP} = "IGNORE";
    $SIG{INT} = "IGNORE";
    $SIG{TERM} = "IGNORE";
    # B31-21: Cap natural descendant drain strictly at the remaining overall command budget
    # (never grant a fresh 500ms window past $deadline) and recheck expiry after natural exit.
    if (!$timed_out && !$interrupted_sig) {
        my $grace = $now->() + 0.5;
        $grace = $deadline if $deadline < $grace;
        while ($now->() < $grace && $group_alive->()) {
            my $rem = $grace - $now->();
            last if $rem <= 0;
            sleep($rem < 0.02 ? $rem : 0.02);
        }
        my $after_drain = $now->();
        if ($after_drain > $deadline || ($group_alive->() && $after_drain >= $deadline)) {
            $timed_out = 1;
        }
    }
    if ($group_alive->()) {
        # B30-08: Record forced group termination BEFORE sending the first SIGTERM so even
        # TERM-responsive lingering descendants fail closed instead of returning 0!
        $forced_group_term = 1 if !$timed_out && !$interrupted_sig;
        kill "TERM", -$pid;
        my $td = $now->() + 1.0;
        while ($now->() < $td && $group_alive->()) {
            my $rem = $td - $now->();
            last if $rem <= 0;
            sleep($rem < 0.05 ? $rem : 0.05);
        }
        if ($group_alive->()) {
            $forced_group_kill = 1 if !$timed_out && !$interrupted_sig;
            kill "KILL", -$pid;
            my $kd = $now->() + 5.0;
            while ($now->() < $kd && $group_alive->()) {
                my $rem = $kd - $now->();
                last if $rem <= 0;
                sleep($rem < 0.05 ? $rem : 0.05);
            }
        }
        if ($group_alive->()) {
            $mark_unresolved_extra->();
            exit 125;
        }
    }
}
$retire_owner->();
exit(128 + $interrupted_sig) if $interrupted_sig;
exit 124 if $timed_out;
# B22-09 & B30-08: Forcibly stopping surviving same-group descendants after a zero-exit leader
# (whether stopped by SIGTERM or escalated to SIGKILL) must fail closed!
exit 137 if $forced_group_kill;
exit 143 if $forced_group_term;
if (($status & 127) != 0) {
    exit(128 + ($status & 127));
}
exit($status >> 8);
'

run_bounded_cmd_streams() {
    local timeout_sec="${FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS:-15}"
    local out_file="$1"
    local err_file="$2"
    shift 2
    if [ "$unresolved_child_ownership" = true ]; then
        return 125
    fi
    local rc=0
    /usr/bin/perl -e "$PERL_GROUP_SUPERVISOR" -- "$timeout_sec" "$out_file" "$err_file" "$lock_unresolved_file" "${ql_user_unresolved_file:-}" "" "$@" || rc=$?
    if [ "$rc" -eq 125 ]; then
        unresolved_child_ownership=true
        keep_work_on_exit=true
    fi
    return "$rc"
}

run_bounded_cmd() {
    local out_file="$1"
    shift
    run_bounded_cmd_streams "$out_file" "$out_file" "$@"
}

# Parse complete identifier and exact canonical path fields without substring or all-row fallback (B12-06).
parse_ql_election_output() {
    local output="$1"
    local expected_ext="${2:-}"
    /usr/bin/perl -MCwd=abs_path -MFile::Spec -e '
        my ($out, $ext) = @ARGV;
        my $tid = "com.xykong.Markdown.QuickLook";
        my @lines = grep { /^\s*(?:[+\-!?]\s*)?\Q$tid\E(?:$|\(|\s)/ } split(/\r?\n/, $out);
        if (!@lines) { print "absent"; exit 0; }
        my $exp_norm = (defined $ext && length $ext) ? File::Spec->canonpath($ext) : "";
        my $exp_canon = (defined $ext && length $ext) ? (abs_path($ext) // $exp_norm) : "";
        my @chosen = ();
        for my $line (@lines) {
            next unless $line =~ /(?:^|\s)(\/.*)$/;
            my $raw_p = $1;
            $raw_p =~ s/\s+$//;
            my $p_norm = File::Spec->canonpath($raw_p);
            my $p_canon = abs_path($raw_p) // $p_norm;
            if ($p_norm eq $exp_norm || $p_canon eq $exp_canon) {
                push @chosen, $line;
            }
        }
        if (!@chosen) { print "unmatched"; exit 0; }
        my %states = ();
        for my $line (@chosen) {
            if ($line =~ /^\s*-/) { $states{disabled} = 1; }
            elsif ($line =~ /^\s*\+/) { $states{enabled} = 1; }
            else { $states{default} = 1; }
        }
        my @keys = keys %states;
        if (@keys > 1) { print "ambiguous"; exit 0; }
        print $keys[0];
    ' -- "$output" "$expected_ext"
}

# B34-06: Shared destination-aware election classifier used by BOTH initial snapshot and
# interrupted-install recovery. Converts `unmatched` -> `absent` ONLY when the destination
# app is truly absent AND every matching extension row carries a valid absolute path.
classify_ql_election_for_target() {
    local pk_out="$1"
    local dst_app="$2"
    local parsed=""
    parsed=$(parse_ql_election_output "$pk_out" "$dst_app/Contents/PlugIns/MarkdownPreview.appex")
    if [ "$parsed" = "unmatched" ] && [ ! -e "$dst_app" ] && [ ! -L "$dst_app" ]; then
        if /usr/bin/perl -e '
            my ($out) = @ARGV;
            my $tid = "com.xykong.Markdown.QuickLook";
            my @lines = grep { /^\s*(?:[+\-!?]\s*)?\Q$tid\E(?:$|\(|\s)/ } split(/\r?\n/, $out);
            exit 1 unless @lines;
            for my $line (@lines) {
                exit 1 unless $line =~ /(?:^|\s)\/\S/;
            }
            exit 0;
        ' -- "$pk_out"; then
            parsed="absent"
        fi
    fi
    printf '%s' "$parsed"
}

# B35-13: Strictly read a regular, non-symlink capture file to EOF without swallowing read errors
# so a failed/unreadable pluginkit output file can NEVER masquerade as an empty ("absent") list.
read_regular_capture_file() {
    local capture_path="$1"
    /usr/bin/perl -e '
        my ($p) = @ARGV;
        die "missing capture path\n" unless defined($p) && length($p);
        my @lst = lstat($p) or die "lstat capture failed: $!\n";
        die "capture path is symlink or non-regular\n" if -l _ || !-f _;
        open(my $fh, "<:raw", $p) or die "open capture failed: $!\n";
        my @fst = stat($fh) or die "fstat capture failed: $!\n";
        die "capture identity changed on open\n" unless "$lst[0]:$lst[1]" eq "$fst[0]:$fst[1]" && -f _;
        my $buf = "";
        while (1) {
            my $n = read($fh, my $chunk, 65536);
            die "read capture failed: $!\n" unless defined $n;
            last if $n == 0;
            $buf .= $chunk;
        }
        close($fh) or die "close capture failed: $!\n";
        print $buf;
    ' -- "$capture_path"
}

snapshot_ql_election() {
    ql_election_snap="$work/ql-election-before.json"
    ql_prior_election="unknown"
    local pk_out_file="$work/ql-election-snap.out"
    local pk_out=""
    local pk_rc=0
    local pk_read_ok=false
    run_bounded_cmd "$pk_out_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || pk_rc=$?
    if [ "$pk_rc" -eq 0 ]; then
        if pk_out=$(read_regular_capture_file "$pk_out_file" 2>/dev/null); then
            pk_read_ok=true
            ql_prior_election=$(classify_ql_election_for_target "$pk_out" "$target")
        else
            ql_prior_election="read-error"
        fi
    fi
    rm -f "$pk_out_file" || true
    # B33-03 & B35-13: Reject unsuccessful, unreadable, or inconclusive election snapshots BEFORE
    # copying the application or writing repair_in_progress=true!
    if [ "$pk_rc" -eq 125 ]; then
        printf 'Failed to snapshot Quick Look extension election state (unresolved pluginkit process group, rc=125); aborting before modifying application.\n' >&2
        return 125
    fi
    if [ "$pk_rc" -ne 0 ] || [ "$pk_read_ok" != true ]; then
        printf 'Failed to snapshot Quick Look extension election state before installation (pluginkit rc=%s, state=%s); aborting without modifying application.\n' "$pk_rc" "$ql_prior_election" >&2
        if [ "$pk_rc" -eq 124 ]; then
            return 124
        fi
        return 1
    fi
    case "$ql_prior_election" in
        enabled|disabled|default|absent)
            printf '{"priorElection":"%s"}\n' "$ql_prior_election" > "$ql_election_snap"
            ;;
        *)
            printf 'Quick Look extension election snapshot is inconclusive (%s); aborting without modifying application.\n' "$ql_prior_election" >&2
            return 1
            ;;
    esac
}

# B22-02, B23-03, B23-07: Shared durable per-user Quick Look coordination state under FD 8 lock
# with durable epoch UUID and user-wide pending_commit decision so cache purges and cross-destination
# crashes between local commit and sequence advance can NEVER cause a stale rollback to undo a committed install!
read_ql_user_commit_state() {
    /usr/bin/perl -MEncode -MJSON::PP -e '
        my ($path) = @ARGV;
        if (!-e $path && !-l $path) {
            print "absent\t0\t\n";
            exit 0;
        }
        if (-l $path || !-f $path) {
            warn "Invalid Quick Look user commit state path $path\n";
            exit 1;
        }
        open(my $fh, "<:raw", $path) or do { warn "Unreadable Quick Look user commit state $path: $!\n"; exit 1; };
        my $raw = do { local $/; <$fh> };
        close($fh);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        if (ref($obj) ne "HASH") {
            warn "Corrupt Quick Look user commit state $path\n";
            exit 1;
        }
        my $seq = $obj->{commit_seq};
        if (!defined($seq) || ref($seq) || $seq !~ /\A\d+\z/) {
            warn "Invalid commit_seq in Quick Look user commit state $path\n";
            exit 1;
        }
        my $epoch = defined($obj->{epoch}) ? $obj->{epoch} : "";
        if (ref($epoch) || ($epoch ne "" && $epoch !~ /\A[A-Za-z0-9_-]{8,128}\z/)) {
            warn "Invalid epoch in Quick Look user commit state $path\n";
            exit 1;
        }
        print "present\t$seq\t$epoch\n";
    ' -- "$ql_user_commit_state_file"
}

read_ql_user_commit_seq() {
    local st="" seq="" ep=""
    IFS=$'\t' read -r st seq ep < <(read_ql_user_commit_state) || return 1
    printf '%s\n' "$seq"
}

ensure_ql_user_commit_state_initialized() {
    local state_dir
    state_dir=$(/usr/bin/dirname "$ql_user_commit_state_file")
    if [ -L "$state_dir" ]; then
        printf 'Refusing symlinked Quick Look commit state directory: %s\n' "$state_dir" >&2
        return 1
    fi
    (umask 077 && mkdir -p "$state_dir")
    if [ -L "$state_dir" ] || [ ! -d "$state_dir" ]; then
        printf 'Refusing unsafe Quick Look commit state directory: %s\n' "$state_dir" >&2
        return 1
    fi
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($path) = @ARGV;
        my $gen_id = sub {
            open(my $uf, "<:raw", "/dev/urandom") or die "urandom open failed: $!\n";
            my $buf = "";
            my $n = read($uf, $buf, 16);
            close($uf);
            die "urandom read failed\n" unless defined($n) && $n == 16;
            return unpack("H*", $buf);
        };
        my ($cur_seq, $epoch, $last_target, $last_writer, $last_tx_id, $pending, $need_write) = (0, "", "", "vendor", "", undef, 0);
        if (-e $path || -l $path) {
            die "Invalid Quick Look user commit state path $path\n" if -l $path || !-f $path;
            open(my $rfh, "<:raw", $path) or die "Unreadable Quick Look user commit state $path: $!\n";
            my $raw = do { local $/; <$rfh> };
            close($rfh);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            die "Corrupt Quick Look user commit state $path\n" unless ref($obj) eq "HASH";
            my $seq = $obj->{commit_seq};
            die "Invalid commit_seq in $path\n" unless defined($seq) && !ref($seq) && $seq =~ /\A\d+\z/;
            $cur_seq = int($seq);
            $epoch = defined($obj->{epoch}) ? $obj->{epoch} : "";
            die "Invalid epoch in $path\n" if ref($epoch) || ($epoch ne "" && $epoch !~ /\A[A-Za-z0-9_-]{8,128}\z/);
            $last_target = defined($obj->{last_target}) && !ref($obj->{last_target}) ? $obj->{last_target} : "";
            $last_writer = defined($obj->{last_writer}) && !ref($obj->{last_writer}) ? $obj->{last_writer} : "vendor";
            $last_tx_id = defined($obj->{last_tx_id}) && !ref($obj->{last_tx_id}) ? $obj->{last_tx_id} : "";
            $pending = $obj->{pending_commit};
            if ($epoch eq "") {
                $epoch = $gen_id->();
                $need_write = 1;
            }
        } else {
            $epoch = $gen_id->();
            $need_write = 1;
        }
        if ($need_write) {
            my $payload = {
                schema_version => 2,
                epoch => $epoch,
                commit_seq => $cur_seq,
                last_target => $last_target,
                last_writer => $last_writer,
                last_tx_id => $last_tx_id,
                pending_commit => $pending,
            };
            my $json = JSON::PP->new->utf8->canonical->encode($payload);
            my $tmp = "$path.tmp.$$";
            open(my $fh, ">:raw", $tmp) or die "commit state open failed: $!\n";
            print $fh "$json\n" or die "commit state write failed: $!\n";
            $fh->flush() and defined($fh->sync()) or die "commit state fsync failed: $!\n";
            close($fh) or die "commit state close failed: $!\n";
            rename($tmp, $path) or do { unlink($tmp); die "commit state rename failed: $!\n"; };
            { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or die "commit state dir open failed: $!\n"; defined($dfh->sync()) or die "commit state dir sync failed: $!\n"; close($dfh) or die "commit state dir close failed: $!\n"; }
            open(my $v, "<:raw", $path) or die "commit state readback open failed: $!\n";
            my $rb = do { local $/; <$v> };
            close($v);
            $rb =~ s/\r?\n\z// if defined $rb;
            die "commit state readback mismatch\n" unless defined($rb) && $rb eq $json;
        }
        print "$cur_seq\t$epoch\n";
    ' -- "$ql_user_commit_state_file"
}

record_ql_user_pending_commit() {
    local tx_id="$1"
    local committed_target="$2"
    local committed_txn_file="$3"
    local base_seq="$4"
    local base_epoch="$5"
    local owner_uid="$6"
    if [ "${FLUX_TEST_FAIL_PENDING_COMMIT:-0}" = "1" ]; then
        return 1
    fi
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($path, $tx_id_raw, $target_raw, $txn_f_raw, $base_seq, $base_epoch_raw, $uid) = @ARGV;
        my $tx_id = Encode::decode("UTF-8", $tx_id_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $target = Encode::decode("UTF-8", $target_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $txn_f = Encode::decode("UTF-8", $txn_f_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $base_epoch = Encode::decode("UTF-8", $base_epoch_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        die "Invalid Quick Look user commit state path $path\n" if !-f $path || -l $path;
        open(my $rfh, "<:raw", $path) or die "Unreadable Quick Look user commit state $path: $!\n";
        my $raw = do { local $/; <$rfh> };
        close($rfh);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        die "Corrupt Quick Look user commit state $path\n" unless ref($obj) eq "HASH";
        my $seq = $obj->{commit_seq};
        die "Invalid commit_seq in $path\n" unless defined($seq) && !ref($seq) && $seq =~ /\A\d+\z/;
        my $epoch = $obj->{epoch} // "";
        die "Missing or mismatched epoch in $path\n" if $epoch eq "" || ($base_epoch ne "" && $epoch ne $base_epoch);
        my $payload = {
            schema_version => 2,
            epoch => $epoch,
            commit_seq => int($seq),
            last_target => (defined($obj->{last_target}) && !ref($obj->{last_target}) ? $obj->{last_target} : ""),
            last_writer => (defined($obj->{last_writer}) && !ref($obj->{last_writer}) ? $obj->{last_writer} : "vendor"),
            last_tx_id => (defined($obj->{last_tx_id}) && !ref($obj->{last_tx_id}) ? $obj->{last_tx_id} : ""),
            pending_commit => {
                tx_id => $tx_id,
                target => $target,
                txn_file => $txn_f,
                writer => "vendor",
                user_uid => "$uid",
                base_commit_seq => int($base_seq),
                base_commit_epoch => $epoch,
            },
        };
        my $json = JSON::PP->new->utf8->canonical->encode($payload);
        my $tmp = "$path.tmp.$$";
        open(my $fh, ">:raw", $tmp) or die "pending commit open failed: $!\n";
        print $fh "$json\n" or die "pending commit write failed: $!\n";
        $fh->flush() and defined($fh->sync()) or die "pending commit fsync failed: $!\n";
        close($fh) or die "pending commit close failed: $!\n";
        rename($tmp, $path) or do { unlink($tmp); die "pending commit rename failed: $!\n"; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or die "pending commit dir open failed: $!\n"; defined($dfh->sync()) or die "pending commit dir sync failed: $!\n"; close($dfh) or die "pending commit dir close failed: $!\n"; }
        open(my $v, "<:raw", $path) or die "pending commit readback open failed: $!\n";
        my $rb = do { local $/; <$v> };
        close($v);
        $rb =~ s/\r?\n\z// if defined $rb;
        die "pending commit readback mismatch\n" unless defined($rb) && $rb eq $json;
    ' -- "$ql_user_commit_state_file" "$tx_id" "$committed_target" "$committed_txn_file" "$base_seq" "$base_epoch" "$owner_uid"
}

clear_ql_user_pending_commit() {
    local tx_id="$1"
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($path, $tx_id_raw) = @ARGV;
        my $tx_id = Encode::decode("UTF-8", $tx_id_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        exit 0 if !-f $path || -l $path;
        open(my $rfh, "<:raw", $path) or exit 1;
        my $raw = do { local $/; <$rfh> };
        close($rfh);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        exit 1 unless ref($obj) eq "HASH";
        my $pc = $obj->{pending_commit};
        exit 0 unless ref($pc) eq "HASH";
        exit 0 if $tx_id ne "" && (($pc->{tx_id} // "") ne $tx_id);
        $obj->{pending_commit} = undef;
        my $json = JSON::PP->new->utf8->canonical->encode($obj);
        my $tmp = "$path.tmp.$$";
        open(my $fh, ">:raw", $tmp) or exit 1;
        print $fh "$json\n" or exit 1;
        $fh->flush() and defined($fh->sync()) or exit 1;
        close($fh) or exit 1;
        rename($tmp, $path) or do { unlink($tmp); exit 1; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or exit 1; defined($dfh->sync()) or exit 1; close($dfh) or exit 1; }
    ' -- "$ql_user_commit_state_file" "$tx_id" 2>/dev/null || true
}

reconcile_ql_user_pending_commit() {
    local cur_uid
    cur_uid=$(id -u)
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -MCwd=abs_path -MFile::Basename=dirname,basename -e '
        my ($path, $cur_uid) = @ARGV;
        my $gen_id = sub {
            open(my $uf, "<:raw", "/dev/urandom") or die "urandom open failed: $!\n";
            my $buf = "";
            my $n = read($uf, $buf, 16);
            close($uf);
            die "urandom read failed\n" unless defined($n) && $n == 16;
            return unpack("H*", $buf);
        };
        my $targets_equivalent = sub {
            my ($a_str, $b_str) = @_;
            return 1 if $a_str eq $b_str;
            my $a_fs = Encode::encode("UTF-8", $a_str, Encode::FB_CROAK | Encode::LEAVE_SRC);
            my $b_fs = Encode::encode("UTF-8", $b_str, Encode::FB_CROAK | Encode::LEAVE_SRC);
            return 0 unless basename($a_fs) eq basename($b_fs);
            my $ap = abs_path(dirname($a_fs));
            my $bp = abs_path(dirname($b_fs));
            return 0 unless defined($ap) && defined($bp) && $ap eq $bp;
            my @ast = lstat($ap);
            my @bst = lstat($bp);
            return (@ast && @bst && "$ast[0]:$ast[1]" eq "$bst[0]:$bst[1]") ? 1 : 0;
        };
        exit 0 if !-e $path && !-l $path;
        die "Invalid Quick Look user commit state path $path\n" if -l $path || !-f $path;
        open(my $rfh, "<:raw", $path) or die "Unreadable Quick Look user commit state $path: $!\n";
        my $raw = do { local $/; <$rfh> };
        close($rfh);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        die "Corrupt Quick Look user commit state $path\n" unless ref($obj) eq "HASH";
        my $seq = $obj->{commit_seq};
        die "Invalid commit_seq in $path\n" unless defined($seq) && !ref($seq) && $seq =~ /\A\d+\z/;
        my $pc = $obj->{pending_commit};
        exit 0 if !defined($pc);
        die "Malformed pending_commit in $path\n" unless ref($pc) eq "HASH";
        my $pc_tx = $pc->{tx_id};
        my $pc_target = $pc->{target};
        my $pc_txn_file = $pc->{txn_file};
        my $pc_bseq = $pc->{base_commit_seq};
        my $pc_bepoch = defined($pc->{base_commit_epoch}) && !ref($pc->{base_commit_epoch}) ? $pc->{base_commit_epoch} : "";
        my $pc_uid = $pc->{user_uid};
        my $pc_writer = $pc->{writer} // "vendor";
        die "Malformed pending_commit fields in $path\n"
            unless defined($pc_tx) && !ref($pc_tx) && length($pc_tx) > 0
                && defined($pc_target) && !ref($pc_target) && length($pc_target) > 0
                && defined($pc_txn_file) && !ref($pc_txn_file) && length($pc_txn_file) > 0
                && defined($pc_bseq) && !ref($pc_bseq) && $pc_bseq =~ /\A\d+\z/;
        if (defined($pc_uid) && !ref($pc_uid) && length($pc_uid) > 0 && "$pc_uid" ne "$cur_uid") {
            die "Pending commit in $path belongs to uid=$pc_uid (current uid=$cur_uid); refusing reconciliation.\n";
        }
        my $pc_txn_file_fs = Encode::encode("UTF-8", $pc_txn_file, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $pc_target_bytes = Encode::encode("UTF-8", $pc_target, Encode::FB_CROAK | Encode::LEAVE_SRC);
        if (-l $pc_txn_file_fs || !-f $pc_txn_file_fs) {
            die "Pending commit destination journal $pc_txn_file_fs is missing or invalid; refusing to admit rollback until reconciled.\n";
        }
        my @tf_st = lstat($pc_txn_file_fs);
        die "Could not inspect pending commit journal $pc_txn_file_fs\n" unless @tf_st;
        open(my $tfh, "<:raw", $pc_txn_file_fs) or die "Could not read pending commit journal $pc_txn_file_fs: $!\n";
        my $traw = do { local $/; <$tfh> };
        close($tfh);
        my $trec = eval { JSON::PP->new->utf8->decode($traw) };
        die "Corrupt pending commit journal $pc_txn_file_fs\n" unless ref($trec) eq "HASH";
        # B28-01 & B28-02: Require explicit phase and matching tx_id, target (or canonical
        # equivalent parent+basename), owner/uid, base commit sequence, and base commit epoch
        # before clearing or advancing pending_commit; preserve pending_commit on any contradiction!
        my $t_target = $trec->{target};
        die "Pending commit journal $pc_txn_file_fs target mismatch\n"
            unless defined($t_target) && !ref($t_target) && length($t_target) > 0 && $targets_equivalent->($t_target, $pc_target);
        my $t_phase = $trec->{phase};
        die "Missing or invalid phase in pending commit journal $pc_txn_file_fs\n"
            unless defined($t_phase) && !ref($t_phase) && ($t_phase eq "committed" || $t_phase eq "install" || $t_phase eq "rollback");
        my $t_tx = $trec->{tx_id};
        die "Missing or mismatched tx_id in pending commit journal $pc_txn_file_fs\n"
            unless defined($t_tx) && !ref($t_tx) && length($t_tx) > 0 && $t_tx eq $pc_tx;
        my $t_uid_raw = exists($trec->{user_uid}) ? $trec->{user_uid} : (exists($trec->{uid}) ? $trec->{uid} : undef);
        if (defined($t_uid_raw)) {
            die "Malformed owner uid in pending commit journal $pc_txn_file_fs\n"
                if ref($t_uid_raw) || "$t_uid_raw" !~ /\A\d+\z/;
            die "Owner uid mismatch in pending commit journal $pc_txn_file_fs\n"
                if "$t_uid_raw" ne "$cur_uid" || (defined($pc_uid) && !ref($pc_uid) && length($pc_uid) > 0 && "$t_uid_raw" ne "$pc_uid");
        } elsif ("$tf_st[4]" ne "$cur_uid") {
            die "Pending commit journal $pc_txn_file_fs disk owner uid=$tf_st[4] != $cur_uid\n";
        }
        my $t_bseq = $trec->{ql_base_commit_seq};
        die "Missing or mismatched ql_base_commit_seq in pending commit journal $pc_txn_file_fs\n"
            unless defined($t_bseq) && !ref($t_bseq) && "$t_bseq" =~ /\A\d+\z/ && int($t_bseq) == int($pc_bseq);
        my $t_bepoch = defined($trec->{ql_base_commit_epoch}) && !ref($trec->{ql_base_commit_epoch}) ? $trec->{ql_base_commit_epoch} : "";
        if ($pc_bepoch ne "") {
            die "Missing or mismatched ql_base_commit_epoch in pending commit journal $pc_txn_file_fs\n"
                unless $t_bepoch ne "" && $t_bepoch eq $pc_bepoch;
        }
        my $live_epoch = defined($obj->{epoch}) && !ref($obj->{epoch}) ? $obj->{epoch} : "";
        my $next_seq = int($seq);
        my $next_target = defined($obj->{last_target}) && !ref($obj->{last_target}) ? $obj->{last_target} : "";
        my $next_writer = defined($obj->{last_writer}) && !ref($obj->{last_writer}) ? $obj->{last_writer} : "vendor";
        my $next_tx_id = defined($obj->{last_tx_id}) && !ref($obj->{last_tx_id}) ? $obj->{last_tx_id} : "";
        my $epoch_matches = 1;
        if ($live_epoch ne "" && $pc_bepoch ne "" && $pc_bepoch ne $live_epoch) {
            $epoch_matches = 0;
        }
        if ($live_epoch ne "" && $t_bepoch ne "" && $t_bepoch ne $live_epoch) {
            $epoch_matches = 0;
        }
        if ($t_phase eq "committed") {
            if (!$epoch_matches) {
                warn "Cleared cross-epoch pending Quick Look commit ($pc_tx) for $pc_target_bytes without advancing live epoch $live_epoch.\n";
            } elsif ($next_seq < int($pc_bseq)) {
                # B25-06: Counter regressed below recorded commit base; rebuild at >= base + 1 on a fresh epoch!
                $live_epoch = $gen_id->();
                $next_seq = int($pc_bseq) + 1;
                $next_target = $pc_target;
                $next_writer = $pc_writer;
                $next_tx_id = $pc_tx;
                warn "Rebuilt regressed Quick Look coordination state from pending commit ($pc_tx) on fresh epoch $live_epoch (commit_seq=$next_seq).\n";
            } elsif ($next_seq == int($pc_bseq) && $next_tx_id ne $pc_tx) {
                $next_seq = int($pc_bseq) + 1;
                $next_target = $pc_target;
                $next_writer = $pc_writer;
                $next_tx_id = $pc_tx;
                warn "Reconciled pending user-wide Quick Look commit ($pc_tx) from $pc_target_bytes (commit_seq=$next_seq).\n";
            } else {
                warn "Cleared already-counted pending Quick Look commit ($pc_tx) for $pc_target_bytes (commit_seq=$next_seq; preserved newer writer metadata).\n";
            }
        } elsif ($t_phase eq "install" || $t_phase eq "rollback") {
            warn "Cleared uncommitted user-wide pending commit ($pc_tx) for $pc_target_bytes (phase=$t_phase).\n";
        } else {
            die "Unrecognized phase $t_phase in pending commit journal $pc_txn_file_fs\n";
        }
        my $payload = {
            schema_version => 2,
            epoch => $live_epoch,
            commit_seq => $next_seq,
            last_target => $next_target,
            last_writer => $next_writer,
            last_tx_id => $next_tx_id,
            pending_commit => undef,
        };
        my $json = JSON::PP->new->utf8->canonical->encode($payload);
        my $tmp = "$path.tmp.$$";
        open(my $fh, ">:raw", $tmp) or die "reconcile commit state open failed: $!\n";
        print $fh "$json\n" or die "reconcile commit state write failed: $!\n";
        $fh->flush() and defined($fh->sync()) or die "reconcile commit state fsync failed: $!\n";
        close($fh) or die "reconcile commit state close failed: $!\n";
        rename($tmp, $path) or do { unlink($tmp); die "reconcile commit state rename failed: $!\n"; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or die "reconcile commit state dir open failed: $!\n"; defined($dfh->sync()) or die "reconcile commit state dir sync failed: $!\n"; close($dfh) or die "reconcile commit state dir close failed: $!\n"; }
        open(my $v, "<:raw", $path) or die "reconcile commit state readback open failed: $!\n";
        my $rb = do { local $/; <$v> };
        close($v);
        $rb =~ s/\r?\n\z// if defined $rb;
        die "reconcile commit state readback mismatch\n" unless defined($rb) && $rb eq $json;
    ' -- "$ql_user_commit_state_file" "$cur_uid"
}

advance_ql_user_commit_seq() {
    local committed_target="$1"
    local min_seq="${2:-}"
    local tx_id="${3:-}"
    local expected_epoch="${4:-}"
    if [ "${FLUX_TEST_FAIL_ADVANCE_COMMIT_SEQ:-0}" = "1" ]; then
        return 1
    fi
    local state_dir
    state_dir=$(/usr/bin/dirname "$ql_user_commit_state_file")
    (umask 077 && mkdir -p "$state_dir")
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($path, $target_raw, $min_seq, $tx_id_raw, $exp_epoch_raw) = @ARGV;
        my $target = Encode::decode("UTF-8", $target_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $tx_id = Encode::decode("UTF-8", $tx_id_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $exp_epoch = Encode::decode("UTF-8", $exp_epoch_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $gen_id = sub {
            open(my $uf, "<:raw", "/dev/urandom") or die "urandom open failed: $!\n";
            my $buf = "";
            my $n = read($uf, $buf, 16);
            close($uf);
            die "urandom read failed\n" unless defined($n) && $n == 16;
            return unpack("H*", $buf);
        };
        my $state_existed = (-e $path || -l $path) ? 1 : 0;
        my $cur = 0;
        my $epoch = "";
        my $last_target = "";
        my $last_writer = "vendor";
        my $last_tx = "";
        my $existing_pc = undef;
        if ($state_existed) {
            die "Invalid Quick Look user commit state path $path\n" if -l $path || !-f $path;
            open(my $rfh, "<:raw", $path) or die "Unreadable Quick Look user commit state $path: $!\n";
            my $raw = do { local $/; <$rfh> };
            close($rfh);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            die "Corrupt Quick Look user commit state $path\n" unless ref($obj) eq "HASH";
            my $seq = $obj->{commit_seq};
            die "Invalid commit_seq in $path\n" unless defined($seq) && !ref($seq) && $seq =~ /\A\d+\z/;
            $cur = int($seq);
            $epoch = defined($obj->{epoch}) && !ref($obj->{epoch}) ? $obj->{epoch} : "";
            $last_target = defined($obj->{last_target}) && !ref($obj->{last_target}) ? $obj->{last_target} : "";
            $last_writer = defined($obj->{last_writer}) && !ref($obj->{last_writer}) ? $obj->{last_writer} : "vendor";
            $last_tx = defined($obj->{last_tx_id}) && !ref($obj->{last_tx_id}) ? $obj->{last_tx_id} : "";
            $existing_pc = $obj->{pending_commit} if ref($obj->{pending_commit}) eq "HASH";
        }
        # B24-04: Never advance an unrelated live Quick Look epoch when replaying an older
        # committed journal from a prior generation!
        if ($exp_epoch ne "" && $epoch ne "" && $epoch ne $exp_epoch) {
            warn "Skipped advancing live Quick Look epoch $epoch for prior-epoch journal ($exp_epoch; target=$target_raw).\n";
            exit 0;
        }
        my $has_min = (defined($min_seq) && $min_seq =~ /\A\d+\z/) ? 1 : 0;
        my $min_int = $has_min ? int($min_seq) : 0;
        my $absent_or_regressed = (!$state_existed && ($exp_epoch ne "" || ($has_min && $min_int > 0)))
            || ($state_existed && $has_min && $cur < $min_int);
        my ($next, $next_target, $next_writer, $next_tx);
        if ($absent_or_regressed) {
            # B25-06: When coordination state was deleted or regressed below the recorded commit
            # base, NEVER resurrect the uncertain prior epoch or drop below base + 1; rebuild on a
            # fresh epoch at max(cur, base) + 1!
            $epoch = $gen_id->();
            my $floor_seq = ($has_min && $min_int > $cur) ? $min_int : $cur;
            $next = $floor_seq + 1;
            $next_target = $target;
            $next_writer = "vendor";
            $next_tx = ($tx_id ne "" ? $tx_id : $last_tx);
            warn "Rebuilt absent/regressed Quick Look coordination state on fresh epoch $epoch (commit_seq=$next).\n";
        } else {
            $epoch = $gen_id->() if $epoch eq "";
            my $already_counted = ($tx_id ne "" && $last_tx eq $tx_id)
                || ($has_min && $cur > $min_int);
            $next = $already_counted ? $cur : (($has_min && $min_int > $cur ? $min_int : $cur) + 1);
            $next_target = $already_counted ? $last_target : $target;
            $next_writer = $already_counted ? $last_writer : "vendor";
            $next_tx = $already_counted ? $last_tx : ($tx_id ne "" ? $tx_id : $last_tx);
        }
        my $next_pc = $existing_pc;
        if (defined($next_pc)) {
            my $pc_tx = defined($next_pc->{tx_id}) && !ref($next_pc->{tx_id}) ? $next_pc->{tx_id} : "";
            if ($tx_id eq "" || $pc_tx eq "" || $pc_tx eq $tx_id) {
                $next_pc = undef;
            }
        }
        my $payload = {
            schema_version => 2,
            epoch => $epoch,
            commit_seq => $next,
            last_target => $next_target,
            last_writer => $next_writer,
            last_tx_id => $next_tx,
            pending_commit => $next_pc,
        };
        my $json = JSON::PP->new->utf8->canonical->encode($payload);
        my $tmp = "$path.tmp.$$";
        open(my $fh, ">:raw", $tmp) or die "commit state open failed: $!\n";
        print $fh "$json\n" or die "commit state write failed: $!\n";
        $fh->flush() and defined($fh->sync()) or die "commit state fsync failed: $!\n";
        close($fh) or die "commit state close failed: $!\n";
        rename($tmp, $path) or do { unlink($tmp); die "commit state rename failed: $!\n"; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or die "commit state dir open failed: $!\n"; defined($dfh->sync()) or die "commit state dir sync failed: $!\n"; close($dfh) or die "commit state dir close failed: $!\n"; }
        open(my $v, "<:raw", $path) or die "commit state readback open failed: $!\n";
        my $rb = do { local $/; <$v> };
        close($v);
        $rb =~ s/\r?\n\z// if defined $rb;
        die "commit state readback mismatch\n" unless defined($rb) && $rb eq $json;
    ' -- "$ql_user_commit_state_file" "$committed_target" "$min_seq" "$tx_id" "$expected_epoch"
}

ql_rollback_superseded_by_later_commit() {
    local base_seq="${1:-}"
    local base_epoch="${2:-}"
    [ -n "$base_seq" ] || [ -n "$base_epoch" ] || return 1
    # B24-01: Reconcile any cross-directory pending_commit under the user lock BEFORE deciding
    # whether a rollback is superseded so a prior destination whose commit readback failed cannot
    # be overwritten by an older rollback!
    if ! reconcile_ql_user_pending_commit; then
        printf 'Warning: could not reconcile pending Quick Look commit state before rollback; preserving pending rollback without blind writes.\n' >&2
        return 2
    fi
    local live_presence="" live_seq="" live_epoch=""
    if ! IFS=$'\t' read -r live_presence live_seq live_epoch < <(read_ql_user_commit_state); then
        return 2
    fi
    # B23-07: Detect missing or reset coordination epoch (or missing state when base_seq > 0)
    # and fail closed (return 2) instead of treating absence as generation 0!
    if [ -n "$base_epoch" ]; then
        if [ "$live_presence" != "present" ] || [ -z "$live_epoch" ] || [ "$live_epoch" != "$base_epoch" ]; then
            printf 'Warning: Quick Look commit coordination epoch mismatch or reset (journal epoch=%s, live=%s/%s); preserving pending rollback without blind writes.\n' "$base_epoch" "$live_presence" "${live_epoch:-absent}" >&2
            return 2
        fi
    elif [ -n "$base_seq" ] && [ "$base_seq" -gt 0 ] 2>/dev/null && [ "$live_presence" != "present" ]; then
        printf 'Warning: Quick Look commit coordination state missing while journal expects base_seq=%s; preserving pending rollback without blind writes.\n' "$base_seq" >&2
        return 2
    fi
    if [ -n "$base_seq" ]; then
        if [ "$live_seq" -lt "$base_seq" ] 2>/dev/null; then
            printf 'Warning: Quick Look commit_seq regressed (%s < %s); preserving pending rollback without blind writes.\n' "$live_seq" "$base_seq" >&2
            return 2
        fi
        if [ "$live_seq" -gt "$base_seq" ] 2>/dev/null; then
            printf 'Notice: Quick Look preferences/election rollback for %s superseded by a later committed installation (commit_seq %s > %s); preserving later committed values.\n' "$target" "$live_seq" "$base_seq" >&2
            return 0
        fi
    fi
    return 1
}

# B23-02: Quarantine-and-verify bundle deletion helper. NEVER runs rm -rf directly on a shared
# mutable slot name after checkpoint I/O! Moves candidate via RENAME_EXCL into a private exclusively
# created quarantine directory inside the verified parent, re-verifies BOTH quarantine parent and moved
# bundle dev:ino against expected_id BEFORE deleting, and restores/preserves replacement on mismatch!
# Exit codes: 0 = absent or verified+removed, 2 = identity/parent mismatch (preserved!), 3 = rm failed.
remove_verified_bundle_quarantined() {
    local bundle_path="$1"
    local expected_id="${2:-}"
    local expected_parent="${3:-}"
    local expected_parent_id="${4:-}"
    [ -n "$bundle_path" ] || return 0
    if [ -n "${FLUX_TEST_ROLLBACK_DELETE_READY_FILE:-}" ]; then
        # R45 F-02: Constrain writable test-barrier hook destinations to non-symlink fresh files
        # strictly inside the active test fixture's own root (never raw /tmp, /var/folders,
        # sibling temp directories, or system directories) via O_CREAT|O_EXCL|O_NOFOLLOW.
        /usr/bin/perl -MFcntl -MFile::Basename -MCwd=abs_path -e '
            use strict; use warnings;
            my ($p, $tapp, $exp_parent, $home_dir, $tdir) = @ARGV;
            my $pdir = dirname($p);
            exit 1 if !-d $pdir || -l $pdir;
            my $real_p = abs_path($pdir) // "";
            exit 1 if $real_p eq "";
            my @temp_bases;
            for my $tb ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders", $tdir) {
                next unless defined $tb && $tb ne "" && -d $tb;
                my $rtb = abs_path($tb) // next;
                push @temp_bases, $rtb;
            }
            my $under_temp = sub {
                my ($rp) = @_;
                for my $tb (@temp_bases) {
                    if (index($rp, "$tb/") == 0) {
                        my $rel = substr($rp, length($tb) + 1);
                        my @parts = grep { length($_) > 0 } split("/", $rel);
                        if ($tb eq "/var/folders" || $tb eq "/private/var/folders") {
                            return 1 if scalar(@parts) >= 4;
                        } elsif (scalar(@parts) >= 1) {
                            return 1;
                        }
                    }
                }
                return 0;
            };
            my @allowed;
            if (defined $exp_parent && $exp_parent ne "" && -d $exp_parent) {
                my $re = abs_path($exp_parent);
                push @allowed, $re if defined $re;
            }
            if (defined $tapp && $tapp ne "" && -d dirname($tapp)) {
                my $ra = abs_path(dirname($tapp));
                if (defined $ra && $ra ne "/Applications" && $ra ne "/System/Applications") {
                    push @allowed, $ra;
                    my $ap = dirname($ra);
                    push @allowed, $ap if $under_temp->($ap);
                }
            }
            if (defined $home_dir && $home_dir ne "" && -d $home_dir) {
                my $rh = abs_path($home_dir);
                push @allowed, $rh if defined $rh && $under_temp->($rh);
            }
            my $ok = 0;
            for my $ar (@allowed) {
                if ($real_p eq $ar || index($real_p, "$ar/") == 0) { $ok = 1; last; }
            }
            exit 1 unless $ok;
            my $flags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
            sysopen(my $fh, $p, $flags, 0600) or exit 1;
            print $fh "ready\n";
            close($fh);
        ' -- "$FLUX_TEST_ROLLBACK_DELETE_READY_FILE" "${target:-}" "${expected_parent:-}" "${HOME:-}" "${TMPDIR:-/tmp}" 2>/dev/null || true
    fi
    if [ -n "${FLUX_TEST_ROLLBACK_DELETE_RELEASE_FILE:-}" ]; then
        /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
            my $f = $ARGV[0];
            my $dl = clock_gettime(CLOCK_MONOTONIC) + 10.0;
            while (clock_gettime(CLOCK_MONOTONIC) < $dl && !-e $f) { sleep 0.02; }
        ' -- "$FLUX_TEST_ROLLBACK_DELETE_RELEASE_FILE"
    fi
    if [ ! -e "$bundle_path" ] && [ ! -L "$bundle_path" ]; then
        return 0
    fi
    if [ -z "$expected_id" ]; then
        printf 'Refusing quarantined removal of %s: missing expected bundle identity; preserving untouched.\n' "$bundle_path" >&2
        return 2
    fi
    local parent_dir
    parent_dir=$(/usr/bin/dirname "$bundle_path")
    local base_name
    base_name=$(/usr/bin/basename "$bundle_path")
    if [ -z "$expected_parent" ]; then
        expected_parent="$parent_dir"
    fi
    local pre_ok=0
    /usr/bin/perl -MCwd=abs_path -e '
        my ($bpath, $exp_id, $pdir, $exp_pdir, $exp_pid) = @ARGV;
        exit 2 if -l $pdir || !-d $pdir;
        my $ap = abs_path($pdir) // "";
        my $ep = abs_path($exp_pdir) // "";
        exit 2 if $ap eq "" || $ap ne $ep;
        my @pst = lstat($pdir);
        exit 2 unless @pst && $pst[4] == $<;
        exit 2 if $exp_pid ne "" && "$pst[0]:$pst[1]" ne $exp_pid;
        my @bst = lstat($bpath);
        exit 0 unless @bst;
        exit 2 if -l $bpath || !-d _;
        exit 2 if "$bst[0]:$bst[1]" ne $exp_id;
        exit 0;
    ' -- "$bundle_path" "$expected_id" "$parent_dir" "$expected_parent" "$expected_parent_id" || pre_ok=$?
    if [ "$pre_ok" -ne 0 ]; then
        printf 'Refusing removal of %s: pre-quarantine identity/parent mismatch (expected %s); preserving replacement untouched.\n' "$bundle_path" "$expected_id" >&2
        return 2
    fi
    local qdir=""
    if ! qdir=$(umask 077 && mktemp -d "$parent_dir/.flux-quarantine.XXXXXX"); then
        printf 'Failed to create private quarantine directory under %s for %s; preserving untouched.\n' "$parent_dir" "$bundle_path" >&2
        return 3
    fi
    local qdir_id=""
    qdir_id=$(/usr/bin/stat -f '%d:%i' "$qdir" 2>/dev/null || true)
    local q_target="$qdir/$base_name"
    local cur_uid_q
    cur_uid_q=$(id -u)
    local parent_real_id=""
    parent_real_id=$(/usr/bin/stat -f '%d:%i' "$parent_dir" 2>/dev/null || true)
    # B28-03: Persist quarantine directory, its identity, and the moved bundle identity BEFORE
    # moving the bundle so an interruption after the rename resumes verified removal cleanly!
    if ! /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($jpath, $qdir_raw, $qid, $tname_raw, $bid, $pdir_raw, $pid, $uid) = @ARGV;
        my $dec = sub { Encode::decode("UTF-8", $_[0], Encode::FB_CROAK | Encode::LEAVE_SRC) };
        my $payload = {
            schema_version => 1,
            quarantine_dir => $dec->($qdir_raw),
            quarantine_dir_id => $qid,
            target_name => $dec->($tname_raw),
            expected_bundle_id => $bid,
            parent_dir => $dec->($pdir_raw),
            parent_dir_id => $pid,
            user_uid => "$uid",
        };
        my $json = JSON::PP->new->utf8->canonical->encode($payload);
        my $tmp = "$jpath.tmp.$$";
        open(my $fh, ">:raw", $tmp) or exit 1;
        print $fh "$json\n" or exit 1;
        $fh->flush() and defined($fh->sync()) or exit 1;
        close($fh) or exit 1;
        rename($tmp, $jpath) or do { unlink($tmp); exit 1; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($jpath), Fcntl::O_RDONLY()) or exit 1; defined($dfh->sync()) or exit 1; close($dfh) or exit 1; }
    ' -- "$quarantine_journal_file" "$qdir" "$qdir_id" "$base_name" "$expected_id" "$parent_dir" "$parent_real_id" "$cur_uid_q"; then
        rmdir "$qdir" 2>/dev/null || true
        printf 'Failed to persist quarantine cleanup record for %s; preserving untouched.\n' "$bundle_path" >&2
        return 3
    fi
    local move_rc=0
    /usr/bin/osascript -l JavaScript - "$bundle_path" "$q_target" "$expected_id" "$qdir" "$qdir_id" <<'JXA_QUARANTINE_MOVE' >/dev/null 2>&1 || move_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    var src = argv[0], dst = argv[1], expId = argv[2], qdir = argv[3], expQId = argv[4];
    if ($.renameatx_np(-2, src, -2, dst, 4) !== 0) $.exit(1);
    if (devIno(qdir) !== expQId || devIno(dst) !== expId) {
        if ($.renameatx_np(-2, dst, -2, src, 4) === 0) $.exit(2);
        $.exit(4);
    }
}
JXA_QUARANTINE_MOVE
    if [ "$move_rc" -ne 0 ]; then
        if [ "$move_rc" -eq 1 ] || [ "$move_rc" -eq 2 ]; then
            rmdir "$qdir" 2>/dev/null && rm -f "$quarantine_journal_file" 2>/dev/null || true
        fi
        printf 'Refusing removal of %s: quarantined move identity verification failed (rc=%s, expected %s); preserving untouched.\n' "$bundle_path" "$move_rc" "$expected_id" >&2
        return 2
    fi
    if [ "${FLUX_TEST_KILL_AFTER_QUARANTINE_MOVE:-0}" = "1" ]; then
        kill -9 $$
    fi
    # Final post-move check (symlink + owner + dev:ino) immediately before deletion!
    local post_ok=0
    /usr/bin/perl -e '
        my ($qdir, $qid, $qtgt, $exp_id) = @ARGV;
        my @qst = lstat($qdir);
        exit 2 unless @qst && !-l $qdir && -d _ && $qst[4] == $< && "$qst[0]:$qst[1]" eq $qid;
        my @tst = lstat($qtgt);
        exit 2 unless @tst && !-l $qtgt && -d _ && "$tst[0]:$tst[1]" eq $exp_id;
        exit 0;
    ' -- "$qdir" "$qdir_id" "$q_target" "$expected_id" || post_ok=$?
    if [ "$post_ok" -ne 0 ]; then
        /usr/bin/osascript -l JavaScript - "$q_target" "$bundle_path" <<'JXA_QUARANTINE_UNDO' >/dev/null 2>&1 || true
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) { $.renameatx_np(-2, argv[0], -2, argv[1], 4); }
JXA_QUARANTINE_UNDO
        rmdir "$qdir" 2>/dev/null && rm -f "$quarantine_journal_file" 2>/dev/null || true
        printf 'Refusing removal of %s: post-quarantine verification failed; preserving untouched.\n' "$bundle_path" >&2
        return 2
    fi
    if ! rm -rf "$q_target"; then
        # Restore unremovable bundle to its original slot if unoccupied so caller sees exact leftover path.
        /usr/bin/osascript -l JavaScript - "$q_target" "$bundle_path" <<'JXA_QUARANTINE_RESTORE' >/dev/null 2>&1 || true
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) { $.renameatx_np(-2, argv[0], -2, argv[1], 4); }
JXA_QUARANTINE_RESTORE
        rmdir "$qdir" 2>/dev/null && rm -f "$quarantine_journal_file" 2>/dev/null || true
        return 3
    fi
    # B28-03: Only rmdir the verified empty quarantine container (NEVER rm -rf $qdir!); retain
    # cleanup record if unexpected contents prevent rmdir.
    if rmdir "$qdir" 2>/dev/null; then
        rm -f "$quarantine_journal_file" 2>/dev/null || true
        return 0
    fi
    printf 'Quarantine directory %s was not empty after removing verified bundle; retaining %s.\n' "$qdir" "$quarantine_journal_file" >&2
    return 2
}

# B28-03: Resume any interrupted quarantined bundle removal recorded in $quarantine_journal_file
# BEFORE transaction/staging cleanup so a crash after quarantine rename never orphans the bundle!
reconcile_pending_quarantine_cleanup() {
    if [ ! -e "$quarantine_journal_file" ] && [ ! -L "$quarantine_journal_file" ]; then
        return 0
    fi
    if [ -L "$quarantine_journal_file" ] || [ ! -f "$quarantine_journal_file" ]; then
        printf 'Invalid quarantine cleanup journal %s; resolve manually.\n' "$quarantine_journal_file" >&2
        return 1
    fi
    local cur_uid_q
    cur_uid_q=$(id -u)
    /usr/bin/perl -MEncode -MJSON::PP -MCwd=abs_path -MFile::Basename=dirname,basename -MFile::Path=remove_tree -e '
        my ($jpath, $app_dir_raw, $cur_uid) = @ARGV;
        open(my $fh, "<:raw", $jpath) or die "Could not read quarantine journal $jpath: $!\n";
        my $raw = do { local $/; <$fh> };
        close($fh);
        my $rec = eval { JSON::PP->new->utf8->decode($raw) };
        die "Corrupt quarantine journal $jpath\n" unless ref($rec) eq "HASH";
        for my $k (qw(quarantine_dir quarantine_dir_id target_name expected_bundle_id parent_dir user_uid)) {
            die "Malformed quarantine journal $jpath (missing $k)\n"
                unless defined($rec->{$k}) && !ref($rec->{$k}) && length($rec->{$k}) > 0;
        }
        die "Quarantine journal $jpath belongs to uid=$rec->{user_uid} (current uid=$cur_uid)\n"
            unless "$rec->{user_uid}" eq "$cur_uid";
        my $qdir = Encode::encode("UTF-8", $rec->{quarantine_dir}, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $qid = $rec->{quarantine_dir_id};
        my $tname = Encode::encode("UTF-8", $rec->{target_name}, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $bid = $rec->{expected_bundle_id};
        my $pdir = Encode::encode("UTF-8", $rec->{parent_dir}, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $pid = defined($rec->{parent_dir_id}) && !ref($rec->{parent_dir_id}) ? $rec->{parent_dir_id} : "";
        die "Invalid target_name in quarantine journal $jpath\n" if $tname eq "." || $tname eq ".." || $tname =~ m{/};
        die "Invalid quarantine directory basename in $jpath\n" unless basename($qdir) =~ /^\.flux-(?:quarantine|uninstall)\./;
        if (!-e $qdir && !-l $qdir) {
            unlink($jpath) or die "Could not retire settled quarantine journal $jpath: $!\n";
            exit 0;
        }
        my @qst = lstat($qdir);
        die "Quarantine path $qdir is not a verified owned directory; retaining $jpath untouched.\n"
            unless @qst && !-l $qdir && -d _ && $qst[4] == $< && "$qst[0]:$qst[1]" eq $qid;
        my $qp_real = abs_path(dirname($qdir)) // "";
        my $p_real = abs_path($pdir) // "";
        my $app_real = abs_path($app_dir_raw) // "";
        die "Quarantine parent mismatch for $qdir; retaining $jpath untouched.\n"
            unless $qp_real ne "" && $qp_real eq $p_real && ($qp_real eq $app_real || index($qp_real, "$app_real/") == 0);
        if ($pid ne "") {
            my @pst = lstat($qp_real);
            die "Quarantine parent identity mismatch for $qdir; retaining $jpath untouched.\n"
                unless @pst && "$pst[0]:$pst[1]" eq $pid;
        }
        opendir(my $dh, $qdir) or die "Could not list quarantine directory $qdir: $!\n";
        my @entries = grep { $_ ne "." && $_ ne ".." } readdir($dh);
        closedir($dh);
        for my $name (@entries) {
            if ($name ne $tname) {
                die "Unexpected foreign entry \"$name\" inside quarantine directory $qdir; retaining $qdir and $jpath untouched.\n";
            }
            my $full = "$qdir/$name";
            my @est = lstat($full);
            die "Quarantined bundle $full identity mismatch (expected $bid); retaining $qdir and $jpath untouched.\n"
                unless @est && !-l $full && -d _ && "$est[0]:$est[1]" eq $bid;
        }
        if (@entries) {
            my $full = "$qdir/$tname";
            my $rm_err;
            remove_tree($full, { error => \$rm_err });
            if ((ref($rm_err) eq "ARRAY" && @$rm_err) || -e $full || -l $full) {
                die "Failed to remove verified quarantined bundle $full; retaining $jpath.\n";
            }
        }
        rmdir($qdir) or die "Could not remove empty quarantine directory $qdir ($!); retaining $jpath.\n";
        unlink($jpath) or die "Could not retire quarantine journal $jpath ($!).\n";
        warn "Resumed and completed verified quarantined bundle removal for $qdir.\n";
        exit 0;
    ' -- "$quarantine_journal_file" "$app_dir" "$cur_uid_q"
}

# B22-01 & B22-11: Single ownership/identity/contents-verified staging directory cleanup helper
# used across restart recovery, live success, and EXIT cleanup.
# Exit codes: 0 = absent or verified+removed, 2 = verified stage has ambiguous/foreign entry (retained untouched), 3 = removal/lock failed, 4 = stage directory identity/ownership/location mismatch (retained untouched).
cleanup_verified_vendor_stage_dir() {
    local sdir="$1"
    local sdir_id="${2:-}"
    local owner_uid="${3:-}"
    local staged_id="${4:-}"
    local bak_id="${5:-}"
    local allow_prev_backup="${6:-0}"
    local target_app="${7:-${target:-}}"
    [ -n "$sdir" ] || return 0
    if [ ! -e "$sdir" ] && [ ! -L "$sdir" ]; then
        return 0
    fi
    /usr/bin/perl -MFcntl=:flock -MFile::Basename -MFile::Path=remove_tree -MCwd=abs_path -e '
        my ($sdir, $sdir_id, $target_app, $owner_uid, $staged_id, $bak_id, $allow_prev) = @ARGV;
        my @st = lstat($sdir);
        if (!@st) { exit 0; }
        if (-l $sdir || !-d _) {
            warn "Staging path $sdir is not a private directory; retaining untouched.\n";
            exit 4;
        }
        my $s_parent = abs_path(dirname($sdir)) // "";
        my $t_parent = (defined($target_app) && length($target_app)) ? (abs_path(dirname($target_app)) // "") : "";
        if ($s_parent eq "" || $s_parent ne $t_parent || basename($sdir) !~ /^\.flux-install\./) {
            warn "Staging directory $sdir has unexpected location or prefix; retaining untouched.\n";
            exit 4;
        }
        if ($sdir_id ne "" && "$st[0]:$st[1]" ne $sdir_id) {
            warn "Staging directory $sdir changed identity ($st[0]:$st[1] != $sdir_id); retaining replacement untouched.\n";
            exit 4;
        }
        if ($st[4] != $< || ($owner_uid =~ /^\d+$/ && $owner_uid != $st[4])) {
            warn "Staging directory $sdir ownership mismatch (uid=$st[4]); retaining untouched.\n";
            exit 4;
        }
        my %known = map { $_ => 1 } (
            "FluxMarkdown.app",
            "ql-domain-before.plist",
            "ql-domain-before.meta.json",
            "ql-domain-after.plist",
            "ql-domain-after.err",
            "ql-domain-verify.plist",
            "ql-domain-verify.err",
            "ql-domain-flag-recheck.plist",
            "ql-domain-flag-recheck.err",
            "ql-domains-after.out",
            "ql-domains-snap.out",
            "ql-changes.json",
            "ql-ledger-live.plist",
            "ql-ledger-verify.plist",
            "ql-election-before.json",
            "ql-election-before.txt",
            "ql-election-before.out",
            "ql-election-live.out",
            "ql-election-undo.out",
            "ql-election-verify.out",
            "ql-election-snap.out",
            "ql-export-snap.out",
            "ql-legacy-flag.out",
            "ql-legacy-order.out",
            "ql-legacy-order-del.out",
            "default-md-state.out",
            "default-md-state.err",
            "default-md-roles.out",
            "default-md-roles.err",
            "editor-state-before.json",
            "superseded-live-roles.json",
            "editor-reconcile.out",
            "editor-reconcile.err",
            "repair-quicklook.out",
            "repair-quicklook.err",
            "rereg-ls.out",
            "rereg-pk.out",
            "rollback-target.app",
            "rollback-recovered.app",
            ".unresolved-child-ownership",
        );
        my %lock_files = map { $_ => 1 } (
            "ql-changes.json.lock",
            "editor-state-before.json.lock",
            "superseded-live-roles.json.lock",
        );
        $known{"previous.app"} = 1 if $allow_prev eq "1" && $bak_id ne "";
        opendir(my $dh, $sdir) or do {
            warn "Could not list staging directory $sdir ($!); retaining untouched.\n";
            exit 3;
        };
        my @entries = grep { $_ ne "." && $_ ne ".." } readdir($dh);
        closedir($dh);
        for my $name (@entries) {
            my $full = "$sdir/$name";
            my @est = lstat($full);
            my $eid = @est ? "$est[0]:$est[1]" : "";
            if ($name eq "FluxMarkdown.app") {
                if (-l $full || ($staged_id ne "" && $eid ne $staged_id)) {
                    warn "Staging bundle $full does not match recorded staged_id ($staged_id); retaining $sdir untouched.\n";
                    exit 2;
                }
            } elsif ($name eq "previous.app") {
                # B23-06: Permit previous.app ONLY for an upgrade with a nonempty matching bak_id!
                if ($allow_prev ne "1" || -l $full || $bak_id eq "" || $eid ne $bak_id) {
                    warn "Unexpected or unverified backup $full inside $sdir; retaining $sdir untouched.\n";
                    exit 2;
                }
            } elsif ($name =~ /^(?:rollback-recovered(?:-.+)?|\.flux-unconfirmed-rollback-.+|rollback-target)\.app$/) {
                if (-l $full || $staged_id eq "" || $eid ne $staged_id) {
                    warn "Unverified rollback object $full inside $sdir; retaining $sdir untouched.\n";
                    exit 2;
                }
            } elsif ($lock_files{$name} || $name =~ /^superseded-live-roles-[0-9A-Za-z._-]+\.json\.lock$/) {
                # F-01: Recognize exact private ledger lock files created by native coordinated
                # locking, verifying regular-file type, matching owner UID, and unlocked state!
                if (!@est || -l $full || !-f _) {
                    warn "Unexpected non-regular-file lock entry \"$name\" in $sdir; retaining $sdir untouched.\n";
                    exit 2;
                }
                if ($est[4] != $< || ($owner_uid =~ /^\d+$/ && $owner_uid != $est[4])) {
                    warn "Lock entry \"$name\" in $sdir has unexpected owner uid=$est[4]; retaining $sdir untouched.\n";
                    exit 2;
                }
                open(my $lfh, "+<", $full) or do {
                    warn "Could not open private ledger lock \"$name\" in $sdir ($!); retaining cleanup record.\n";
                    exit 3;
                };
                if (!flock($lfh, LOCK_EX | LOCK_NB)) {
                    close($lfh);
                    warn "Private ledger lock \"$name\" in $sdir is currently held by another process; retaining cleanup record.\n";
                    exit 3;
                }
                flock($lfh, LOCK_UN);
                close($lfh);
            } elsif ($name =~ /^(?:ql-ledger-live\.plist\.cmd-\d+\.(?:out|err)|(?:editor-state-before|superseded-live-roles)\.json\.tmp\.\d+|superseded-live-roles-[0-9A-Za-z._-]+\.json|ql-changes\.json\.edckpt\.\d+|ql-changes\.json\.elec\.tmp\.\d+|ql-changes\.json\.ckpt\.tmp|ql-changes\.json\.edinv\.\d+|ql-domain-before\.meta\.json\.tmp\.\d+)$/) {
                # R43 F-22: Verify regular-file type AND matching owner UID for temp checkpoint files.
                if (!@est || -l $full || !-f _) {
                    warn "Unexpected non-file scratch entry \"$name\" in $sdir; retaining $sdir untouched.\n";
                    exit 2;
                }
                if ($est[4] != $< || ($owner_uid =~ /^\d+$/ && $owner_uid != $est[4])) {
                    warn "Temp scratch entry \"$name\" in $sdir has unexpected owner uid=$est[4]; retaining $sdir untouched.\n";
                    exit 2;
                }
            } elsif ($known{$name}) {
                # B28-04: Require a regular file (never a directory, symlink, or special object)
                # for every non-bundle scratch entry before recursive stage cleanup!
                if (!@est || -l $full || !-f _) {
                    warn "Unexpected non-regular-file scratch entry \"$name\" in $sdir; retaining $sdir untouched.\n";
                    exit 2;
                }
            } else {
                warn "Ambiguous entry \"$name\" found in staging directory $sdir; retaining $sdir untouched.\n";
                exit 2;
            }
        }
        my $rm_err;
        remove_tree($sdir, { error => \$rm_err });
        if ((ref($rm_err) eq "ARRAY" && @$rm_err) || -e $sdir || -l $sdir) {
            warn "Failed to remove verified staging directory $sdir; retaining cleanup record.\n";
            exit 3;
        }
        warn "Cleaned verified staging directory $sdir.\n";
        exit 0;
    ' -- "$sdir" "$sdir_id" "$target_app" "$owner_uid" "$staged_id" "$bak_id" "$allow_prev_backup"
}

# R48 F-01: Write a durable 0600 retained-staging audit record (outside the `.flux-install.*` glob)
# whenever terminal journal retirement preserves a verified staging directory due to ambiguous or
# foreign entries (rc=2). Fails closed if the record cannot be durably persisted.
record_retained_stage_audit_vendor() {
    local txn_path="$1"
    local sdir="$2"
    local sdir_id="${3:-}"
    local target_app="${4:-$target}"
    local retired_phase="${5:-rollback}"
    local clean_rc="${6:-2}"
    local owner_uid="${7:-}"
    local tx_id="${8:-}"
    local staged_id="${9:-}"
    local bak_id="${10:-}"
    if [ "${FLUX_TEST_FAIL_RETAINED_STAGE_RECORD:-0}" = "1" ]; then
        printf 'Injected failure writing retained-staging audit record for %s.\n' "$sdir" >&2
        return 1
    fi
    /usr/bin/perl -MEncode -MJSON::PP -MFile::Basename -MFcntl=:DEFAULT -e '
        use strict;
        use warnings;
        my ($txn_path, $sdir, $sdir_id, $target_app, $phase, $clean_rc, $owner_uid, $tx_id, $staged_id, $bak_id) = @ARGV;
        # R61 B-F11: Strictly decode raw UTF-8 path arguments before JSON encoding so non-ASCII
        # directory paths are persisted accurately (never Latin-1 double-encoded) and fail closed
        # retaining the journal if decoding fails.
        my $dec = sub {
            my ($v) = @_;
            return "" unless defined($v);
            return Encode::decode("UTF-8", $v, Encode::FB_CROAK | Encode::LEAVE_SRC);
        };
        my ($sdir_u, $target_u, $phase_u);
        eval {
            $sdir_u = $dec->($sdir);
            $target_u = $dec->($target_app);
            $phase_u = $dec->($phase);
            1;
        } or do {
            warn "Invalid UTF-8 path while writing retained-stage audit record for $sdir: $@\n";
            exit 1;
        };
        my $dir = dirname($txn_path);
        my $base = basename($sdir || "stage");
        $base =~ s/[^A-Za-z0-9._-]+/_/g;
        $base =~ s/^\.+//;
        $base = "stage" if $base eq "";
        my $record_path = "$dir/.flux-retained-stage-$base.json";
        my $tmp_path = "$dir/.flux-retained-stage-$base.tmp.$$";
        if (-l $record_path || (-e $record_path && !-f $record_path)) {
            warn "Refusing to overwrite non-regular retained-stage audit path $record_path.\n";
            exit 1;
        }
        my $payload = JSON::PP->new->utf8->canonical->encode({
            schema_version => 1,
            writer => "vendor",
            retained_stage_dir => $sdir_u,
            retained_stage_dir_id => $sdir_id,
            reason => "ambiguous_or_unverified_stage_entries",
            cleanup_exit_code => int($clean_rc),
            retired_phase => $phase_u,
            target_app => $target_u,
            tx_id => $tx_id,
            owner_uid => $owner_uid,
            staged_id => $staged_id,
            backup_id => $bak_id,
            retired_at_epoch => time(),
        }) . "\n";
        sysopen(my $fh, $tmp_path, O_WRONLY | O_CREAT | O_EXCL, 0600) or do {
            warn "Could not create temp retained-stage audit record $tmp_path ($!).\n";
            exit 1;
        };
        my $written = syswrite($fh, $payload);
        if (!defined($written) || $written != length($payload)) {
            close($fh);
            unlink($tmp_path);
            warn "Short write persisting retained-stage audit record $tmp_path.\n";
            exit 1;
        }
        require IO::Handle;
        if (($ENV{"FLUX_TEST_FAIL_RETAINED_STAGE_FILE_SYNC"} // "0") eq "1" || !defined($fh->sync())) {
            my $sync_err = $!;
            close($fh);
            unlink($tmp_path);
            warn "File sync failed persisting retained-stage audit record $tmp_path ($sync_err).\n";
            exit 1;
        }
        close($fh) or do {
            unlink($tmp_path);
            warn "Close failed persisting retained-stage audit record $tmp_path ($!).\n";
            exit 1;
        };
        if (!rename($tmp_path, $record_path)) {
            unlink($tmp_path);
            warn "Could not publish retained-stage audit record $record_path ($!).\n";
            exit 1;
        }
        if (($ENV{"FLUX_TEST_FAIL_RETAINED_STAGE_DIR_SYNC"} // "0") eq "1") {
            warn "Directory sync failed persisting retained-stage audit record $record_path (injected).\n";
            exit 1;
        }
        opendir(my $dh, $dir) or do {
            warn "Could not open parent directory $dir to sync retained-stage audit record $record_path ($!).\n";
            exit 1;
        };
        my $dfd = fileno($dh);
        if (!defined($dfd)) {
            closedir($dh);
            warn "Could not obtain file descriptor for parent directory $dir to sync retained-stage audit record $record_path.\n";
            exit 1;
        }
        open(my $dfh, "<&", $dfd) or do {
            my $dup_err = $!;
            closedir($dh);
            warn "Could not duplicate descriptor for parent directory $dir to sync retained-stage audit record $record_path ($dup_err).\n";
            exit 1;
        };
        my $dir_sync_rc = $dfh->sync();
        my $dir_sync_err = $!;
        close($dfh);
        closedir($dh);
        if (!defined($dir_sync_rc)) {
            warn "Directory sync failed for parent directory $dir after publishing retained-stage audit record $record_path ($dir_sync_err).\n";
            exit 1;
        }
        warn "Recorded retained staging directory audit trail at $record_path (stage=$sdir, rc=$clean_rc).\n";
        exit 0;
    ' -- "$txn_path" "$sdir" "$sdir_id" "$target_app" "$retired_phase" "$clean_rc" "$owner_uid" "$tx_id" "$staged_id" "$bak_id"
}

restore_ql_election_if_changed() {
    local active_work="${1:-$work}"
    local ledger_file="${2:-$active_work/ql-changes.json}"
    local base_commit_seq=""
    local base_commit_epoch=""
    if [ "$#" -ge 3 ]; then
        base_commit_seq="$3"
    else
        base_commit_seq="${ql_base_commit_seq:-}"
    fi
    if [ "$#" -ge 4 ]; then
        base_commit_epoch="$4"
    else
        base_commit_epoch="${ql_base_commit_epoch:-}"
    fi
    # Require explicit, typed ledger evidence before reversing Quick Look election so an independent
    # user enable or incomplete legacy record never silently flips election (B11-03, H11-28, B12-07, B12-34).
    if [ ! -f "$ledger_file" ]; then
        return 0
    fi
    if { [ -n "$base_commit_seq" ] || [ -n "$base_commit_epoch" ]; } && declare -F ql_rollback_superseded_by_later_commit >/dev/null 2>&1; then
        local sup_rc=0
        ql_rollback_superseded_by_later_commit "$base_commit_seq" "$base_commit_epoch" || sup_rc=$?
        if [ "$sup_rc" -eq 0 ]; then
            return 0
        elif [ "$sup_rc" -eq 2 ]; then
            return 1
        fi
    fi
    local ledger_election=""
    ledger_election=$(/usr/bin/osascript -l JavaScript - "$ledger_file" <<'JXA_ELEC' 2>/dev/null || echo 'corrupt'
ObjC.import('Foundation');
function run(argv) {
    var d = $.NSData.dataWithContentsOfFile(argv[0]);
    if (!d || d.isNil()) return 'corrupt';
    var j = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(d, $.NSUTF8StringEncoding)));
    if (!j || typeof j !== 'object' || Array.isArray(j)) return 'corrupt';
    var hasOwn = Object.prototype.hasOwnProperty;
    var hasState = hasOwn.call(j, 'pluginElectionRollbackState');
    var hasWrote = hasOwn.call(j, 'wrotePluginElection');
    var hasPrior = hasOwn.call(j, 'priorPluginElection');
    // B14-13: Distinguish missing legacy fields from present-but-ill-typed fields (null/number/object/array).
    if (hasState && typeof j.pluginElectionRollbackState !== 'string') return 'corrupt';
    if (hasWrote && typeof j.wrotePluginElection !== 'boolean') return 'corrupt';
    if (hasPrior && typeof j.priorPluginElection !== 'string') return 'corrupt';
    var validPrior = (j.priorPluginElection === 'disabled' || j.priorPluginElection === 'default' || j.priorPluginElection === 'absent');
    var mappedPrior = (j.priorPluginElection === 'disabled') ? 'disabled' : 'default';
    if (hasState) {
        var st = j.pluginElectionRollbackState;
        if (st === 'retired' || st === 'not-needed') {
            if (j.wrotePluginElection === true && st === 'not-needed') return 'unknown';
            return 'retired';
        }
        // F-03: Native schema-2 pre-intent baseline written BEFORE election intent is valid
        // with zero election mutations when prior/state are both "unknown" and wrotePluginElection=false!
        if (st === 'unknown') {
            if (j.schemaVersion === 2 && j.wrotePluginElection === false && j.priorPluginElection === 'unknown') {
                return 'retired';
            }
            return 'unknown';
        }
        if (st === 'retired-ledger-failed' || st === 'pending') {
            if (j.wrotePluginElection === true && validPrior) return 'wrote:' + mappedPrior;
            return 'unknown';
        }
        return 'unknown';
    }
    if (!hasWrote) {
        return hasPrior ? 'unknown' : 'retired';
    }
    if (j.wrotePluginElection === false) return 'retired';
    if (j.wrotePluginElection === true && validPrior) return 'wrote:' + mappedPrior;
    return 'unknown';
}
JXA_ELEC
    )
    if [ "$ledger_election" = "retired" ]; then
        return 0
    elif [ "$ledger_election" = "corrupt" ] || [ "$ledger_election" = "unknown" ]; then
        printf 'Warning: Quick Look election rollback state is %s; preserving evidence without blindly changing user election.\n' "$ledger_election" >&2
        # B17-18: Reserve distinct internal status 65 for invalid/corrupt ledger schema so an external
        # pluginkit exit status of 2 can NEVER cancel a pending election repair!
        return 65
    fi
    local expected_prior="" undo_flag=""
    case "$ledger_election" in
        wrote:disabled)
            expected_prior="disabled"
            undo_flag="ignore"
            ;;
        wrote:default)
            expected_prior="default"
            undo_flag="default"
            ;;
        *)
            return 0
            ;;
    esac
    local live_file="$active_work/ql-election-live.out"
    local live_rc=0
    run_bounded_cmd "$live_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || live_rc=$?
    if [ "$live_rc" -ne 0 ]; then
        if [ "$live_rc" -eq 125 ]; then
            # R44 F-06: Retain capture evidence on exit 125 (unresolved child ownership).
            unresolved_child_ownership=true
            keep_work_on_exit=true
            printf 'Warning: Quick Look extension election read left unresolved child ownership (rc=125); preserving %s.\n' "$live_file" >&2
            return 125
        fi
        rm -f "$live_file" || true
        printf 'Warning: could not read Quick Look extension election during rollback (rc=%s).\n' "$live_rc" >&2
        return 1
    fi
    local live_out=""
    if ! live_out=$(read_regular_capture_file "$live_file" 2>/dev/null); then
        rm -f "$live_file" || true
        printf 'Warning: could not read Quick Look extension election capture during rollback (%s); preserving evidence.\n' "$live_file" >&2
        return 1
    fi
    rm -f "$live_file" || true
    local live_state
    live_state=$(classify_ql_election_for_target "$live_out" "$target")
    if [ "$live_state" = "unmatched" ] || [ "$live_state" = "ambiguous" ]; then
        printf 'Warning: live Quick Look extension election for %s is %s; preserving evidence without blind rollback.\n' "$target" "$live_state" >&2
        return 1
    fi
    # B35-05: Atomically retire election state in the ledger and verify readback for BOTH no-op
    # already-restored states and post-undo verified states; keep transaction unresolved on failure!
    _retire_ql_election_ledger_verified() {
        local lp="$1"
        /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -MFile::Basename=dirname -e '
            my ($path) = @ARGV;
            die "invalid ledger path\n" unless defined($path) && length($path) && -f $path && !-l $path;
            open(my $rfh, "<:raw", $path) or die "open ledger failed: $!\n";
            my $raw = do { local $/; <$rfh> };
            close($rfh) or die "close ledger failed: $!\n";
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            die "parse ledger failed\n" unless ref($obj) eq "HASH";
            $obj->{pluginElectionRollbackState} = "retired";
            my $json = JSON::PP->new->utf8->canonical->encode($obj);
            my $tmp = "$path.elec.tmp.$$";
            open(my $fh, ">:raw", $tmp) or die "open tmp ledger failed: $!\n";
            if (!(print($fh "$json\n") && $fh->flush() && defined($fh->sync()) && close($fh))) {
                close($fh);
                unlink($tmp);
                die "write/sync tmp ledger failed: $!\n";
            }
            if (!rename($tmp, $path)) {
                unlink($tmp);
                die "rename tmp ledger failed: $!\n";
            }
            my $pdir = dirname($path);
            opendir(my $dh, $pdir) or die "opendir $pdir failed: $!\n";
            my $dfd = fileno($dh);
            if (!defined($dfd)) { closedir($dh); die "fileno $pdir failed\n"; }
            open(my $dfh, "<&", $dfd) or do { my $e = $!; closedir($dh); die "dup $pdir failed: $e\n"; };
            my $dsync = defined($dfh->sync());
            my $se = $!;
            close($dfh);
            closedir($dh);
            die "dir sync $pdir failed: $se\n" unless $dsync;
            open(my $vfh, "<:raw", $path) or die "readback open failed: $!\n";
            my $vraw = do { local $/; <$vfh> };
            close($vfh) or die "readback close failed: $!\n";
            my $vobj = eval { JSON::PP->new->utf8->decode($vraw) };
            die "readback verify failed\n" unless ref($vobj) eq "HASH" && ($vobj->{pluginElectionRollbackState} // "") eq "retired";
        ' -- "$lp"
    }
    if [ "$live_state" = "$expected_prior" ] || { [ "$expected_prior" = "default" ] && [ "$live_state" = "absent" ]; } || [ "$live_state" != "enabled" ]; then
        if ! _retire_ql_election_ledger_verified "$ledger_file"; then
            printf 'Warning: Quick Look extension election already matched %s, but failed to persist retirement in %s; keeping transaction pending.\n' "$live_state" "$ledger_file" >&2
            return 1
        fi
        return 0
    fi
    local undo_file="$active_work/ql-election-undo.out"
    local undo_rc=0
    run_bounded_cmd "$undo_file" "$pluginkit_bin" -e "$undo_flag" -i com.xykong.Markdown.QuickLook || undo_rc=$?
    if [ "$undo_rc" -eq 125 ]; then
        unresolved_child_ownership=true
        keep_work_on_exit=true
        printf 'Warning: Quick Look extension election restore left unresolved child ownership (rc=125); preserving %s.\n' "$undo_file" >&2
        return 125
    fi
    rm -f "$undo_file" || true
    if [ "$undo_rc" -ne 0 ]; then
        printf 'Warning: failed to restore Quick Look extension election via -e %s (rc=%s).\n' "$undo_flag" "$undo_rc" >&2
        return 1
    fi
    local verify_file="$active_work/ql-election-verify.out"
    local verify_rc=0
    run_bounded_cmd "$verify_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || verify_rc=$?
    if [ "$verify_rc" -eq 125 ]; then
        unresolved_child_ownership=true
        keep_work_on_exit=true
        printf 'Warning: Quick Look extension election verify left unresolved child ownership (rc=125); preserving %s.\n' "$verify_file" >&2
        return 125
    fi
    local verify_out=""
    local verify_read_ok=false
    if [ "$verify_rc" -eq 0 ]; then
        if verify_out=$(read_regular_capture_file "$verify_file" 2>/dev/null); then
            verify_read_ok=true
        fi
    fi
    rm -f "$verify_file" || true
    if [ "$verify_rc" -ne 0 ] || [ "$verify_read_ok" != true ]; then
        printf 'Warning: could not verify restored Quick Look extension election (rc=%s, read_ok=%s).\n' "$verify_rc" "$verify_read_ok" >&2
        return 1
    fi
    local verified_state
    verified_state=$(classify_ql_election_for_target "$verify_out" "$target")
    if [ "$verified_state" != "$expected_prior" ] && ! { [ "$expected_prior" = "default" ] && [ "$verified_state" = "absent" ]; }; then
        printf 'Warning: Quick Look extension election readback mismatch after rollback (expected %s, got %s).\n' "$expected_prior" "$verified_state" >&2
        return 1
    fi
    if ! _retire_ql_election_ledger_verified "$ledger_file"; then
        printf 'Warning: Quick Look extension election restored to %s, but failed to persist retirement in %s; keeping transaction pending.\n' "$verified_state" "$ledger_file" >&2
        return 1
    fi
    return 0
}

check_unresolved_owner_marker() {
    local marker_path="$1"
    local shared_deadline="${2:-}"
    local zero_budget="${3:-0}"
    if [ -e "$marker_path" ] || [ -L "$marker_path" ]; then
        if [ -L "$marker_path" ] || [ ! -f "$marker_path" ]; then
            printf 'Invalid installer ownership marker %s; resolve manually before retrying.\n' "$marker_path" >&2
            return 1
        fi
        if ! /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:errno_h -e '
            my ($path, $timeout, $abs_dl, $is_zero) = @ARGV;
            $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
            open(my $fh, "<", $path) or do {
                warn "Unreadable installer ownership marker $path ($!); refusing overlapping install.\n";
                exit 2;
            };
            my $pgid = do { local $/; <$fh> };
            close($fh);
            $pgid =~ s/^\s+|\s+$//g if defined $pgid;
            if (!defined($pgid) || $pgid !~ /^\d+$/ || $pgid <= 0) {
                warn "Corrupt or empty installer ownership marker $path; verify no helper is running and remove it explicitly.\n";
                exit 2;
            }
            my $dl;
            if (defined($abs_dl) && length($abs_dl)) {
                die "invalid lock deadline\n" unless $abs_dl =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
                $dl = $abs_dl + 0;
            } else {
                die "invalid lock timeout\n" unless defined $timeout && $timeout =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ && $timeout >= 0 && $timeout <= 86400;
                $is_zero = 1 if ($timeout + 0) == 0;
                $dl = clock_gettime(CLOCK_MONOTONIC) + $timeout;
            }
            while (1) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $dl) {
                    exit 1;
                }
                $! = 0;
                my $alive = kill(0, -$pgid) > 0 || $! == POSIX::EPERM;
                if (!$alive) {
                    if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $dl) {
                        exit 1;
                    }
                    unlink($path) or do { warn "Could not remove retired ownership marker $path: $!\n"; exit 2; };
                    exit 0;
                }
                exit 1 if $is_zero;
                my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
                exit 1 if $rem <= 0;
                my $sl = $rem < 0.05 ? $rem : 0.05;
                sleep($sl);
            }
        ' -- "$marker_path" "$lock_timeout" "$shared_deadline" "$zero_budget"; then
            printf 'Previous installer helper ownership marker (%s) is active or invalid; refusing overlapping install.\n' "$marker_path" >&2
            return 1
        fi
    fi
    return 0
}

# OS-managed exclusive flock(2): ALWAYS acquire shared per-user Quick Look lock (FD 8) BEFORE
# destination-directory lock (FD 9) so different APP_DIR installs serialize Quick Look mutations (B11-30, B14-11).
# B22-10 & B32-17: Validate finite lock_timeout in [0, 86400] and enforce ONE shared monotonic deadline across
# both locks and both unresolved-owner marker checks, checking BEFORE and AFTER every probe while keeping
# a dedicated nonblocking one-shot mode for lock_timeout == 0!
acquire_lock() {
    local acq_meta="" acq_deadline="" acq_zero_budget="0"
    if ! acq_meta=$(/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e '
        my $t = shift @ARGV;
        if (!defined($t) || $t !~ /^(?:\d+(?:\.\d+)?|\.\d+)$/ || ($t + 0) < 0 || ($t + 0) > 86400) {
            warn "Invalid FLUX_INSTALL_LOCK_TIMEOUT: expected finite number in [0, 86400], got " . ($t // "<undef>") . "\n";
            exit 1;
        }
        my $val = $t + 0;
        printf "%.9f %d\n", clock_gettime(CLOCK_MONOTONIC) + $val, ($val == 0 ? 1 : 0);
    ' -- "$lock_timeout"); then
        return 1
    fi
    read -r acq_deadline acq_zero_budget <<<"$acq_meta"
    local ql_lock_dir
    ql_lock_dir=$(/usr/bin/dirname "$ql_user_lock_file")
    if [ -L "$ql_lock_dir" ]; then
        printf 'Refusing symlinked Quick Look user lock directory: %s\n' "$ql_lock_dir" >&2
        return 1
    fi
    (umask 077 && mkdir -p "$ql_lock_dir")
    if [ -L "$ql_lock_dir" ] || [ ! -d "$ql_lock_dir" ]; then
        printf 'Refusing unsafe Quick Look user lock directory: %s\n' "$ql_lock_dir" >&2
        return 1
    fi
    if [ -L "$ql_user_lock_file" ] || [ -d "$ql_user_lock_file" ]; then
        printf 'Refusing unsafe Quick Look user lock path: %s\n' "$ql_user_lock_file" >&2
        return 1
    fi
    exec 8<>"$ql_user_lock_file"
    if ! /usr/bin/perl -MFcntl=:flock,:DEFAULT -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my ($deadline, $is_zero) = @ARGV;
        die "invalid lock deadline\n" unless defined $deadline && $deadline =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
        $deadline += 0;
        $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
        my $contention_file = $ENV{FLUX_LOCK_CONTENTION_FILE} // "";
        open(my $fh, "+<&=", 8) or die "fdopen 8 failed: $!\n";
        my $marked = 0;
        while (1) {
            if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $deadline) {
                exit 11;
            }
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
            if (!$marked && length($contention_file)) {
                my $cflags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
                if (sysopen(my $cf, $contention_file, $cflags, 0600)) {
                    print $cf "contended\n";
                    close($cf);
                }
                $marked = 1;
            }
            exit 11 if $is_zero;
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 11 if $rem <= 0;
            my $sl = $rem < 0.05 ? $rem : 0.05;
            sleep($sl);
        }
    ' "$acq_deadline" "$acq_zero_budget"; then
        { exec 8>&-; } 2>/dev/null || true
        printf 'Timed out waiting for shared per-user Quick Look installer lock: %s\n' "$ql_user_lock_file" >&2
        return 1
    fi
    ql_user_lock_acquired=true
    if ! check_unresolved_owner_marker "$ql_user_unresolved_file" "$acq_deadline" "$acq_zero_budget"; then
        release_lock
        return 1
    fi

    if [ -n "${FLUX_TEST_DELAY_BETWEEN_LOCKS_MS:-}" ] && [[ "$FLUX_TEST_DELAY_BETWEEN_LOCKS_MS" =~ ^[0-9]+$ ]] && [ "$FLUX_TEST_DELAY_BETWEEN_LOCKS_MS" -gt 0 ]; then
        /usr/bin/perl -MTime::HiRes=sleep -e 'sleep($ARGV[0] / 1000.0)' -- "$FLUX_TEST_DELAY_BETWEEN_LOCKS_MS"
    fi

    if [ "$uninstall_mode" = true ]; then
        if [ ! -e "$app_dir" ] && [ ! -L "$app_dir" ]; then
            release_lock
            return 20
        fi
        if [ -L "$app_dir" ] || [ ! -d "$app_dir" ]; then
            printf 'Refusing uninstall: application directory %s is not a real directory; preserving untouched.\n' "$app_dir" >&2
            release_lock
            return 1
        fi
    else
        if [ -L "$app_dir" ] || { [ -e "$app_dir" ] && [ ! -d "$app_dir" ]; }; then
            printf 'Refusing installation: application directory %s is a symlink or non-directory; pass the real directory path.\n' "$app_dir" >&2
            release_lock
            exit 2
        fi
        mkdir -p "$app_dir"
        verify_source_distinct_from_destination || { release_lock; exit 2; }
    fi
    if [ -L "$lock_file" ] || [ -d "$lock_file" ]; then
        printf 'Refusing unsafe installer lock path: %s\n' "$lock_file" >&2
        release_lock
        return 1
    fi
    exec 9<>"$lock_file"
    if ! /usr/bin/perl -MFcntl=:flock,:DEFAULT -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my ($deadline, $is_zero) = @ARGV;
        die "invalid lock deadline\n" unless defined $deadline && $deadline =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
        $deadline += 0;
        $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
        my $contention_file = $ENV{FLUX_LOCK_CONTENTION_FILE} // "";
        open(my $fh, "+<&=", 9) or die "fdopen 9 failed: $!\n";
        my $marked = 0;
        while (1) {
            if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $deadline) {
                exit 11;
            }
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
            if (!$marked && length($contention_file)) {
                my $cflags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
                if (sysopen(my $cf, $contention_file, $cflags, 0600)) {
                    print $cf "contended\n";
                    close($cf);
                }
                $marked = 1;
            }
            exit 11 if $is_zero;
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 11 if $rem <= 0;
            my $sl = $rem < 0.05 ? $rem : 0.05;
            sleep($sl);
        }
    ' "$acq_deadline" "$acq_zero_budget"; then
        { exec 9>&-; } 2>/dev/null || true
        printf 'Timed out waiting for concurrent FluxMarkdown installer lock: %s\n' "$lock_file" >&2
        release_lock
        return 1
    fi
    lock_acquired=true
    if ! check_unresolved_owner_marker "$lock_unresolved_file" "$acq_deadline" "$acq_zero_budget"; then
        release_lock
        return 1
    fi

    # R42 F-14: Acquire the shared native Quick Look repair lock (FD 7) in fixed order
    # (FD 8 -> FD 9 -> FD 7) BEFORE journal replay so interrupted vendor rollback registration
    # and preference/election recovery can never race with an active native GUI repair!
    local native_lock_dir
    native_lock_dir=$(/usr/bin/dirname "$ql_native_repair_lock_file")
    if [ -L "$native_lock_dir" ]; then
        printf 'Refusing symlinked native Quick Look repair lock directory: %s\n' "$native_lock_dir" >&2
        release_lock
        return 1
    fi
    (umask 077 && mkdir -p "$native_lock_dir")
    if [ -L "$native_lock_dir" ] || [ ! -d "$native_lock_dir" ]; then
        printf 'Refusing unsafe native Quick Look repair lock directory: %s\n' "$native_lock_dir" >&2
        release_lock
        return 1
    fi
    if [ -L "$ql_native_repair_lock_file" ] || [ -d "$ql_native_repair_lock_file" ]; then
        printf 'Refusing unsafe native Quick Look repair lock path: %s\n' "$ql_native_repair_lock_file" >&2
        release_lock
        return 1
    fi
    exec 7<>"$ql_native_repair_lock_file"
    if ! /usr/bin/perl -MFcntl=:flock -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
        my ($deadline, $is_zero) = @ARGV;
        die "invalid lock deadline\n" unless defined $deadline && $deadline =~ /^(?:\d+(?:\.\d+)?|\.\d+)$/;
        $deadline += 0;
        $is_zero = (defined($is_zero) && $is_zero eq "1") ? 1 : 0;
        open(my $fh, "+<&=", 7) or die "fdopen 7 failed: $!\n";
        while (1) {
            if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) >= $deadline) {
                exit 11;
            }
            if (flock($fh, LOCK_EX | LOCK_NB)) {
                if (!$is_zero && clock_gettime(CLOCK_MONOTONIC) > $deadline) {
                    flock($fh, LOCK_UN);
                    exit 11;
                }
                exit 0;
            }
            exit 11 if $is_zero;
            my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
            exit 11 if $rem <= 0;
            my $sl = $rem < 0.05 ? $rem : 0.05;
            sleep($sl);
        }
    ' "$acq_deadline" "$acq_zero_budget"; then
        { exec 7>&-; } 2>/dev/null || true
        printf 'Timed out waiting for native Quick Look repair lock: %s\n' "$ql_native_repair_lock_file" >&2
        release_lock
        return 1
    fi
    ql_native_repair_lock_acquired=true
    return 0
}

release_lock() {
    if [ "$ql_native_repair_lock_acquired" = true ]; then
        if [ "$unresolved_child_ownership" != true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 7) && flock($fh, LOCK_UN);' 2>/dev/null || true
        fi
        { exec 7>&-; } 2>/dev/null || true
        ql_native_repair_lock_acquired=false
    fi
    if [ "$lock_acquired" = true ]; then
        if [ "$unresolved_child_ownership" != true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 9) && flock($fh, LOCK_UN);' 2>/dev/null || true
        fi
        { exec 9>&-; } 2>/dev/null || true
        lock_acquired=false
    fi
    if [ "$ql_user_lock_acquired" = true ]; then
        if [ "$unresolved_child_ownership" != true ]; then
            /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, "+<&=", 8) && flock($fh, LOCK_UN);' 2>/dev/null || true
        fi
        { exec 8>&-; } 2>/dev/null || true
        ql_user_lock_acquired=false
    fi
}

write_install_txn_verified() {
    local init_state="$1"
    local bak_path="$2"
    local bak_id="$3"
    local staged_path="$4"
    local stg_id="$5"
    local ql_work="$6"
    local ql_ledger="$7"
    local owner_uid="$8"
    local stage_dir="${9:-$ql_work}"
    local stage_dir_id="${10:-}"
    local repair_in_prog="${11:-false}"
    local ql_reg_intent="${12:-false}"
    local base_commit_seq="${13:-${ql_base_commit_seq:-0}}"
    local base_commit_epoch="${14:-${ql_base_commit_epoch:-}}"
    local tx_id="${15:-${ql_commit_tx_id:-}}"
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($txn, $target, $init_state, $backup, $bak_id, $staged, $stg_id, $qw, $ql, $uid, $sdir, $sdir_id, $rip, $qri, $bseq, $bepoch, $tx_id) = @ARGV;
        my $dec = sub { defined($_[0]) ? Encode::decode("UTF-8", $_[0], Encode::FB_CROAK | Encode::LEAVE_SRC) : "" };
        $bseq = "0" unless defined($bseq) && $bseq =~ /\A\d+\z/;
        my $tmp = "$txn.tmp.$$";
        my $obj = {
            schema_version => 2,
            writer => "vendor",
            phase => "install",
            initial_target_state => $dec->($init_state),
            target => $dec->($target),
            backup => $dec->($backup),
            backup_id => $dec->($bak_id),
            staged => $dec->($staged),
            staged_id => $dec->($stg_id),
            stage_dir => $dec->($sdir),
            stage_dir_id => $dec->($sdir_id),
            ql_work_dir => $dec->($qw),
            ql_change_ledger => $dec->($ql),
            repair_in_progress => ($rip eq "true" ? JSON::PP::true : JSON::PP::false),
            ql_registration_intent => ($qri eq "true" ? JSON::PP::true : JSON::PP::false),
            ql_base_commit_seq => int($bseq),
            user_uid => $dec->($uid),
        };
        $obj->{ql_base_commit_epoch} = $dec->($bepoch) if defined($bepoch) && length($bepoch) > 0;
        $obj->{tx_id} = $dec->($tx_id) if defined($tx_id) && length($tx_id) > 0;
        my $json = JSON::PP->new->utf8->canonical->encode($obj);
        open(my $fh, ">:raw", $tmp) or die "txn open failed: $!\n";
        print $fh "$json\n" or die "txn write failed: $!\n";
        $fh->flush() and defined($fh->sync()) or die "txn fsync failed: $!\n";
        close($fh) or die "txn close failed: $!\n";
        rename($tmp, $txn) or do { unlink($tmp); die "txn rename failed: $!\n"; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($txn), Fcntl::O_RDONLY()) or die "txn dir open failed: $!\n"; defined($dfh->sync()) or die "txn dir sync failed: $!\n"; close($dfh) or die "txn dir close failed: $!\n"; }
        open(my $rfh, "<:raw", $txn) or die "txn readback open failed: $!\n";
        my $rb = do { local $/; <$rfh> };
        close($rfh);
        $rb =~ s/\r?\n\z// if defined $rb;
        die "txn readback mismatch\n" unless defined($rb) && $rb eq $json;
    ' -- "$txn_file" "$target" "$init_state" "$bak_path" "$bak_id" "$staged_path" "$stg_id" "$ql_work" "$ql_ledger" "$owner_uid" "$stage_dir" "$stage_dir_id" "$repair_in_prog" "$ql_reg_intent" "$base_commit_seq" "$base_commit_epoch" "$tx_id" 2>/dev/null
}

write_committed_txn_verified() {
    local init_state="$1"
    local bak_path="$2"
    local bak_id="$3"
    local staged_path="$4"
    local stg_id="$5"
    local owner_uid="$6"
    local stage_dir="${7:-}"
    local stage_dir_id="${8:-}"
    local base_commit_seq="${9:-${ql_base_commit_seq:-0}}"
    local base_commit_epoch="${10:-${ql_base_commit_epoch:-}}"
    local tx_id="${11:-${ql_commit_tx_id:-}}"
    if [ "${FLUX_TEST_FAIL_COMMIT_TXN:-0}" = "1" ]; then
        return 2
    fi
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($txn, $target, $init_state, $backup, $bak_id, $staged, $stg_id, $uid, $sdir, $sdir_id, $bseq, $bepoch, $tx_id) = @ARGV;
        my $dec = sub { defined($_[0]) ? Encode::decode("UTF-8", $_[0], Encode::FB_CROAK | Encode::LEAVE_SRC) : "" };
        $bseq = "0" unless defined($bseq) && $bseq =~ /\A\d+\z/;
        my $tmp = "$txn.tmp.$$";
        my $obj = {
            schema_version => 2,
            writer => "vendor",
            phase => "committed",
            initial_target_state => $dec->($init_state),
            target => $dec->($target),
            backup => $dec->($backup),
            backup_id => $dec->($bak_id),
            staged => $dec->($staged),
            staged_id => $dec->($stg_id),
            stage_dir => $dec->($sdir),
            stage_dir_id => $dec->($sdir_id),
            ql_base_commit_seq => int($bseq),
            user_uid => $dec->($uid),
        };
        $obj->{ql_base_commit_epoch} = $dec->($bepoch) if defined($bepoch) && length($bepoch) > 0;
        $obj->{tx_id} = $dec->($tx_id) if defined($tx_id) && length($tx_id) > 0;
        my $json = JSON::PP->new->utf8->canonical->encode($obj);
        # Exit 2 strictly for pre-rename failures (destination journal guaranteed untouched);
        # exit 3 for post-rename/readback failures (destination journal already replaced!).
        open(my $fh, ">:raw", $tmp) or exit 2;
        print $fh "$json\n" or do { close($fh); unlink($tmp); exit 2; };
        $fh->flush() and defined($fh->sync()) or do { close($fh); unlink($tmp); exit 2; };
        close($fh) or do { unlink($tmp); exit 2; };
        rename($tmp, $txn) or do { unlink($tmp); exit 2; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($txn), Fcntl::O_RDONLY()) or exit 3; defined($dfh->sync()) or exit 3; close($dfh) or exit 3; }
        if (($ENV{FLUX_TEST_FAIL_COMMIT_TXN_READBACK} // "") eq "1") {
            exit 3;
        }
        open(my $rfh, "<:raw", $txn) or exit 3;
        my $rb = do { local $/; <$rfh> };
        close($rfh);
        $rb =~ s/\r?\n\z// if defined $rb;
        exit 3 unless defined($rb) && $rb eq $json;
        if (($ENV{FLUX_TEST_KILL_AFTER_COMMIT_TXN} // "") eq "1") {
            kill("KILL", getppid());
            kill("KILL", $$);
        }
        if (($ENV{FLUX_TEST_SIGNAL_AFTER_COMMIT_TXN} // "") eq "1") {
            kill("TERM", getppid());
        }
    ' -- "$txn_file" "$target" "$init_state" "$bak_path" "$bak_id" "$staged_path" "$stg_id" "$owner_uid" "$stage_dir" "$stage_dir_id" "$base_commit_seq" "$base_commit_epoch" "$tx_id" 2>/dev/null
}

write_rollback_txn_verified() {
    local bundle_p="$1"
    local rereg_p="$2"
    local ql_prefs_p="$3"
    local ql_elec_p="$4"
    local bak_path="$5"
    local bak_id="$6"
    local rb_slot="$7"
    local stg_id="$8"
    local ql_work="$9"
    local ql_ledger="${10}"
    local owner_uid="${11}"
    local init_state="${12:-present}"
    local stage_dir="${13:-$ql_work}"
    local stage_dir_id="${14:-${work_dir_id:-}}"
    local staged_path="${15:-${work:+$work/FluxMarkdown.app}}"
    local repair_in_prog="${16:-false}"
    local base_commit_seq=""
    if [ "$#" -ge 17 ]; then
        base_commit_seq="${17}"
    else
        base_commit_seq="${ql_base_commit_seq:-}"
    fi
    local base_commit_epoch=""
    if [ "$#" -ge 18 ]; then
        base_commit_epoch="${18}"
    else
        base_commit_epoch="${ql_base_commit_epoch:-}"
    fi
    local editors_p="${19:-false}"
    local sup_roles_p="${20:-false}"
    local sup_roles_file="${21:-}"
    if [ "${FLUX_TEST_FAIL_ROLLBACK_TXN:-0}" = "1" ]; then
        return 1
    fi
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -e '
        my ($txn, $target, $backup, $bak_id, $rb_slot, $stg_id, $bp, $rp, $pp, $ep, $qw, $ql, $uid, $init_state, $sdir, $sdir_id, $staged_p, $rip, $bseq, $bepoch, $edp, $srp, $srf) = @ARGV;
        my $dec = sub { defined($_[0]) ? Encode::decode("UTF-8", $_[0], Encode::FB_CROAK | Encode::LEAVE_SRC) : "" };
        my $tmp = "$txn.tmp.$$";
        my $obj = {
            schema_version => 2,
            writer => "vendor",
            phase => "rollback",
            initial_target_state => $dec->($init_state),
            target => $dec->($target),
            backup => $dec->($backup),
            backup_id => $dec->($bak_id),
            rollback_slot => $dec->($rb_slot),
            staged => $dec->($staged_p),
            staged_id => $dec->($stg_id),
            stage_dir => $dec->($sdir),
            stage_dir_id => $dec->($sdir_id),
            bundle_pending => ($bp eq "true" ? JSON::PP::true : JSON::PP::false),
            reregister_pending => ($rp eq "true" ? JSON::PP::true : JSON::PP::false),
            ql_prefs_pending => ($pp eq "true" ? JSON::PP::true : JSON::PP::false),
            ql_election_pending => ($ep eq "true" ? JSON::PP::true : JSON::PP::false),
            editors_pending => ($edp eq "true" ? JSON::PP::true : JSON::PP::false),
            repair_in_progress => ($rip eq "true" ? JSON::PP::true : JSON::PP::false),
            ql_work_dir => $dec->($qw),
            ql_change_ledger => $dec->($ql),
            user_uid => $dec->($uid),
        };
        if (defined($srp) && $srp eq "true") {
            $obj->{superseded_live_roles_pending} = JSON::PP::true;
        }
        if (defined($srf) && length($srf) > 0) {
            $obj->{superseded_live_roles_file} = $dec->($srf);
        }
        if (defined($bseq) && $bseq =~ /\A\d+\z/) {
            $obj->{ql_base_commit_seq} = int($bseq);
        }
        if (defined($bepoch) && length($bepoch) > 0) {
            $obj->{ql_base_commit_epoch} = $dec->($bepoch);
        }
        my $json = JSON::PP->new->utf8->canonical->encode($obj);
        open(my $fh, ">:raw", $tmp) or die "txn open failed: $!\n";
        print $fh "$json\n" or die "txn write failed: $!\n";
        $fh->flush() and defined($fh->sync()) or die "txn fsync failed: $!\n";
        close($fh) or die "txn close failed: $!\n";
        rename($tmp, $txn) or do { unlink($tmp); die "txn rename failed: $!\n"; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($txn), Fcntl::O_RDONLY()) or die "txn dir open failed: $!\n"; defined($dfh->sync()) or die "txn dir sync failed: $!\n"; close($dfh) or die "txn dir close failed: $!\n"; }
        open(my $rfh, "<:raw", $txn) or die "txn readback open failed: $!\n";
        my $rb = do { local $/; <$rfh> };
        close($rfh);
        $rb =~ s/\r?\n\z// if defined $rb;
        die "txn readback mismatch\n" unless defined($rb) && $rb eq $json;
    ' -- "$txn_file" "$target" "$bak_path" "$bak_id" "$rb_slot" "$stg_id" \
         "$bundle_p" "$rereg_p" "$ql_prefs_p" "$ql_elec_p" "$ql_work" "$ql_ledger" "$owner_uid" "$init_state" "$stage_dir" "$stage_dir_id" "$staged_path" "$repair_in_prog" "$base_commit_seq" "$base_commit_epoch" "$editors_p" "$sup_roles_p" "$sup_roles_file" 2>/dev/null
}

# B14-10, B15-02, B15-11, B16-03, B17-03, B17-04, B17-05, B17-17: Reconcile any interrupted forward-placement
# OR rollback transaction under the lock! Refuse foreign-writer records byte-for-byte untouched, pass replay
# paths explicitly without mutating global $work, handle fresh installs, and roll back unconfirmed placements!
reconcile_interrupted_install_txn() {
    if [ ! -e "$txn_file" ] && [ ! -L "$txn_file" ]; then
        return 0
    fi
    if [ -L "$txn_file" ] || [ ! -f "$txn_file" ]; then
        printf 'Invalid interrupted-install transaction record %s; resolve manually.\n' "$txn_file" >&2
        return 1
    fi
    local txn_fields=""
    txn_fields=$(/usr/bin/osascript -l JavaScript - "$txn_file" <<'JXA_TXN' 2>/dev/null || echo 'CORRUPT'
ObjC.import('Foundation');
function run(argv) {
    var d = $.NSData.dataWithContentsOfFile(argv[0]);
    if (!d || d.isNil()) return 'CORRUPT';
    var j = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(d, $.NSUTF8StringEncoding)));
    if (!j || typeof j !== 'object' || Array.isArray(j)) return 'CORRUPT';
    var hasOwn = Object.prototype.hasOwnProperty;
    var schemaVer = hasOwn.call(j, 'schema_version') ? j.schema_version : 1;
    if (schemaVer !== 1 && schemaVer !== 2) {
        return 'UNSUPPORTED_SCHEMA:' + String(j.schema_version);
    }
    if (hasOwn.call(j, 'writer') && j.writer !== 'vendor') {
        return 'FOREIGN_WRITER:' + String(j.writer);
    }
    if (!hasOwn.call(j, 'writer') && (hasOwn.call(j, 'ql_prefs_snapshot') || hasOwn.call(j, 'ql_prefs_write_marker') || hasOwn.call(j, 'ql_election_write_marker'))) {
        return 'FOREIGN_WRITER:dev';
    }
    if (typeof j.target !== 'string' || typeof j.backup !== 'string' || typeof j.backup_id !== 'string') return 'CORRUPT';
    var phase = (j.phase === undefined || j.phase === null) ? 'install' : j.phase;
    if (phase !== 'install' && phase !== 'rollback' && phase !== 'committed') return 'CORRUPT';
    var initState = (j.initial_target_state === undefined || j.initial_target_state === null) ? 'present' : j.initial_target_state;
    if (initState !== 'present' && initState !== 'absent') return 'CORRUPT';
    // B22-06: Strictly validate v2 rollback pending flags (and any present boolean flags in all schemas)
    // BEFORE mutating or retiring anything!
    var flagNames = ['bundle_pending', 'reregister_pending', 'ql_prefs_pending', 'ql_election_pending'];
    for (var fi = 0; fi < flagNames.length; fi++) {
        var fk = flagNames[fi];
        if (hasOwn.call(j, fk)) {
            if (typeof j[fk] !== 'boolean') return 'CORRUPT';
        } else if (schemaVer === 2 && phase === 'rollback') {
            return 'CORRUPT';
        }
    }
    var optBools = ['repair_in_progress', 'ql_registration_intent', 'editors_pending', 'superseded_live_roles_pending'];
    for (var oi = 0; oi < optBools.length; oi++) {
        var ok = optBools[oi];
        if (hasOwn.call(j, ok) && typeof j[ok] !== 'boolean') return 'CORRUPT';
    }
    if (hasOwn.call(j, 'superseded_live_roles_file') && typeof j.superseded_live_roles_file !== 'string') {
        return 'CORRUPT';
    }
    var baseCommitSeq = '';
    if (hasOwn.call(j, 'ql_base_commit_seq')) {
        if (typeof j.ql_base_commit_seq !== 'number' || !isFinite(j.ql_base_commit_seq) || Math.floor(j.ql_base_commit_seq) !== j.ql_base_commit_seq || j.ql_base_commit_seq < 0) {
            return 'CORRUPT';
        }
        baseCommitSeq = String(j.ql_base_commit_seq);
    }
    var baseCommitEpoch = '';
    if (hasOwn.call(j, 'ql_base_commit_epoch')) {
        if (typeof j.ql_base_commit_epoch !== 'string' || !/^[A-Za-z0-9_-]{8,128}$/.test(j.ql_base_commit_epoch)) {
            return 'CORRUPT';
        }
        baseCommitEpoch = j.ql_base_commit_epoch;
    }
    var txId = '';
    if (hasOwn.call(j, 'tx_id')) {
        if (typeof j.tx_id !== 'string') return 'CORRUPT';
        txId = j.tx_id;
    }
    var stagedPath = (typeof j.staged === 'string') ? j.staged : '';
    var stagedId = (typeof j.staged_id === 'string') ? j.staged_id : '';
    var rbSlot = (typeof j.rollback_slot === 'string') ? j.rollback_slot : '';
    var bundleP = (j.bundle_pending === true) ? 'true' : 'false';
    var reregP = (j.reregister_pending === true) ? 'true' : 'false';
    var prefsP = (j.ql_prefs_pending === true) ? 'true' : 'false';
    var elecP = (j.ql_election_pending === true) ? 'true' : 'false';
    var repairInProg = (j.repair_in_progress === true) ? 'true' : 'false';
    var editorsP = (j.editors_pending === true) ? 'true' : 'false';
    var supRolesP = (j.superseded_live_roles_pending === true) ? 'true' : 'false';
    var supRolesFile = (typeof j.superseded_live_roles_file === 'string') ? j.superseded_live_roles_file : '';
    var qlRegIntent = hasOwn.call(j, 'ql_registration_intent') ? (j.ql_registration_intent ? 'true' : 'false') : 'unknown';
    var qlWork = (typeof j.ql_work_dir === 'string') ? j.ql_work_dir : '';
    var qlLedger = (typeof j.ql_change_ledger === 'string') ? j.ql_change_ledger : '';
    // B32-08: Normalize both string AND non-negative integer UIDs (preserving 0!), reject malformed
    // owner values, and require an explicit valid user_uid on v2 journals!
    var uid = '';
    var hasUidField = hasOwn.call(j, 'user_uid');
    if (hasUidField) {
        if (typeof j.user_uid === 'number' && isFinite(j.user_uid) && Math.floor(j.user_uid) === j.user_uid && j.user_uid >= 0) {
            uid = String(j.user_uid);
        } else if (typeof j.user_uid === 'string' && /^\d+$/.test(j.user_uid)) {
            uid = j.user_uid;
        } else {
            return 'CORRUPT';
        }
    } else if (schemaVer >= 2) {
        return 'CORRUPT';
    }
    var stageDir = (typeof j.stage_dir === 'string' && j.stage_dir.length > 0) ? j.stage_dir : qlWork;
    var stageDirId = (typeof j.stage_dir_id === 'string') ? j.stage_dir_id : '';
    // B27-04: Percent-encode every journal field into pure single-line ASCII separated by `|`
    // so paths containing newlines (`\n`), unit separators (`\x1f`), tabs, or spaces round-trip
    // losslessly without splitting in Bash `read`!
    var fields = [j.target, j.backup, j.backup_id, phase, initState, stagedPath, stagedId, rbSlot, bundleP, reregP, prefsP, elecP, qlWork, qlLedger, uid, stageDir, stageDirId, repairInProg, qlRegIntent, baseCommitSeq, baseCommitEpoch, txId, editorsP, supRolesP, supRolesFile];
    return 'OK|' + fields.map(function(v) { return encodeURIComponent(String(v)); }).join('|');
}
JXA_TXN
    )
    case "$txn_fields" in
        FOREIGN_WRITER:*)
            printf 'Interrupted transaction %s belongs to installer writer %s (not vendor); re-run that installer to finish recovery. Preserving %s byte-for-byte untouched.\n' "$txn_file" "${txn_fields#FOREIGN_WRITER:}" "$txn_file" >&2
            return 1
            ;;
        UNSUPPORTED_SCHEMA:*)
            printf 'Unsupported transaction schema_version %s in %s; preserving record untouched.\n' "${txn_fields#UNSUPPORTED_SCHEMA:}" "$txn_file" >&2
            return 1
            ;;
        OK\|*)
            ;;
        *)
            printf 'Corrupt interrupted-install transaction record %s; inspect and recover manually.\n' "$txn_file" >&2
            return 1
            ;;
    esac
    local rec_target="" rec_backup="" rec_backup_id="" rec_phase="" rec_init_state="" rec_staged_path="" rec_staged_id="" rec_rb_slot=""
    local rec_bundle_p="false" rec_rereg_p="false" rec_prefs_p="false" rec_elec_p="false" rec_ql_work="" rec_ql_ledger="" rec_uid="" rec_stage_dir="" rec_stage_dir_id=""
    local rec_repair_in_prog="false" rec_ql_reg_intent="unknown" rec_ql_base_seq="" rec_ql_base_epoch="" rec_tx_id="" rec_editors_p="false"
    local rec_sup_roles_p="false" rec_sup_roles_file=""
    local _txn_decoded_ok=false
    if {
        IFS= read -r -d '' rec_target &&
        IFS= read -r -d '' rec_backup &&
        IFS= read -r -d '' rec_backup_id &&
        IFS= read -r -d '' rec_phase &&
        IFS= read -r -d '' rec_init_state &&
        IFS= read -r -d '' rec_staged_path &&
        IFS= read -r -d '' rec_staged_id &&
        IFS= read -r -d '' rec_rb_slot &&
        IFS= read -r -d '' rec_bundle_p &&
        IFS= read -r -d '' rec_rereg_p &&
        IFS= read -r -d '' rec_prefs_p &&
        IFS= read -r -d '' rec_elec_p &&
        IFS= read -r -d '' rec_ql_work &&
        IFS= read -r -d '' rec_ql_ledger &&
        IFS= read -r -d '' rec_uid &&
        IFS= read -r -d '' rec_stage_dir &&
        IFS= read -r -d '' rec_stage_dir_id &&
        IFS= read -r -d '' rec_repair_in_prog &&
        IFS= read -r -d '' rec_ql_reg_intent &&
        IFS= read -r -d '' rec_ql_base_seq &&
        IFS= read -r -d '' rec_ql_base_epoch &&
        IFS= read -r -d '' rec_tx_id &&
        IFS= read -r -d '' rec_editors_p &&
        IFS= read -r -d '' rec_sup_roles_p &&
        IFS= read -r -d '' rec_sup_roles_file
    } < <(/usr/bin/perl -e '
        use strict; use warnings;
        my $raw = $ARGV[0];
        $raw =~ s/^OK\|// or exit 1;
        my @parts = split(/\|/, $raw, -1);
        exit 1 unless @parts == 25;
        binmode(STDOUT);
        for my $p (@parts) {
            $p =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/eg;
            print $p, "\0";
        }
    ' -- "$txn_fields"); then
        _txn_decoded_ok=true
    fi
    if [ "$_txn_decoded_ok" != true ]; then
        printf 'Corrupt interrupted-install transaction record %s; inspect and recover manually.\n' "$txn_file" >&2
        return 1
    fi
    # B28-02: Accept equivalent target spellings (e.g. trailing slash or parent alias) ONLY after
    # verifying identical canonical parent directory dev:ino and identical bundle basename!
    if [ "$rec_target" != "$target" ]; then
        if ! /usr/bin/perl -MCwd=abs_path -MFile::Basename=dirname,basename -e '
            my ($a, $b) = @ARGV;
            exit 1 unless basename($a) eq basename($b);
            my $ap = abs_path(dirname($a));
            my $bp = abs_path(dirname($b));
            exit 1 unless defined($ap) && defined($bp) && $ap eq $bp;
            my @ast = lstat($ap);
            my @bst = lstat($bp);
            exit 1 unless @ast && @bst && "$ast[0]:$ast[1]" eq "$bst[0]:$bst[1]";
            exit 0;
        ' -- "$rec_target" "$target"; then
            printf 'Interrupted-install transaction target mismatch (%s != %s); inspect manually.\n' "$rec_target" "$target" >&2
            return 1
        fi
    fi

    _cleanup_verified_vendor_stage_dir() {
        local allow_prev_backup="${1:-0}"
        cleanup_verified_vendor_stage_dir "$rec_stage_dir" "$rec_stage_dir_id" "$rec_uid" "$rec_staged_id" "$rec_backup_id" "$allow_prev_backup"
    }

    local cur_uid
    cur_uid=$(id -u)

    # B22-03, B23-08, B32-08 & R62 I-F07: Normalize legacy v1 missing user_uid from disk owner
    # IMMEDIATELY after decoding (BEFORE any rollback journal persistence!) so a schema-v2
    # rewrite NEVER persists `"user_uid": ""` and self-corrupts the journal on crash or unlink failure!
    local effective_rec_uid="$rec_uid"
    if [ -z "$effective_rec_uid" ]; then
        effective_rec_uid=$(/usr/bin/stat -f '%u' "$txn_file" 2>/dev/null || true)
        if ! [[ "$effective_rec_uid" =~ ^[0-9]+$ ]]; then
            printf 'Could not determine numeric disk owner for legacy transaction journal %s; preserving untouched.\n' "$txn_file" >&2
            return 1
        fi
        rec_uid="$effective_rec_uid"
    fi

    # B23-11: Validate recorded UID BEFORE the committed branch performs ANY user-specific
    # commit_seq update, stage cleanup, or journal removal!
    if [ "$rec_phase" = "committed" ]; then
        if [ "$rec_uid" != "$cur_uid" ]; then
            printf 'Committed transaction journal %s belongs to uid=%s (current uid=%s); refusing user-specific finalization and preserving %s untouched.\n' "$txn_file" "$rec_uid" "$cur_uid" "$txn_file" >&2
            return 1
        fi
        if [ -n "$rec_ql_base_seq" ]; then
            advance_ql_user_commit_seq "$target" "$rec_ql_base_seq" "$rec_tx_id" "$rec_ql_base_epoch" || return 1
        fi
        local allow_commit_prev=0
        if [ "$rec_init_state" = "present" ] && [ -n "$rec_backup_id" ]; then
            allow_commit_prev=1
        fi
        local clean_rc=0
        _cleanup_verified_vendor_stage_dir "$allow_commit_prev" || clean_rc=$?
        if [ "$clean_rc" -eq 3 ] || [ "$clean_rc" -eq 4 ]; then
            printf 'Owned staging cleanup failed or stage identity mismatched for committed transaction %s (rc=%s); retaining cleanup journal.\n' "$txn_file" "$clean_rc" >&2
            return 1
        elif [ "$clean_rc" -ne 0 ] && [ -n "$rec_stage_dir" ] && { [ -e "$rec_stage_dir/previous.app" ] || [ -L "$rec_stage_dir/previous.app" ]; }; then
            printf 'Committed staging directory %s still holds previous.app and could not be verified clean (rc=%s); retaining %s and cleanup journal %s.\n' "$rec_stage_dir" "$clean_rc" "$rec_stage_dir" "$txn_file" >&2
            return 1
        elif [ "$clean_rc" -ne 0 ]; then
            if ! record_retained_stage_audit_vendor "$txn_file" "$rec_stage_dir" "$rec_stage_dir_id" "$target" "committed" "$clean_rc" "$rec_uid" "$rec_tx_id" "$rec_staged_id" "$rec_backup_id"; then
                printf 'Failed to persist retained-staging audit record for committed transaction %s (rc=%s); retaining cleanup journal.\n' "$txn_file" "$clean_rc" >&2
                return 1
            fi
        fi
        if ! rm -f "$txn_file"; then
            printf 'Could not retire committed transaction journal %s.\n' "$txn_file" >&2
            return 1
        fi
        printf 'Finalized cleanup for already-committed installation journal %s.\n' "$txn_file" >&2
        return 0
    fi

    _resolve_verified_backup_src() {
        local cand=""
        for cand in "$rec_backup" "$rec_staged_path"; do
            [ -n "$cand" ] || continue
            if [ -d "$cand" ] && [ ! -L "$cand" ]; then
                local cid=""
                cid=$(/usr/bin/stat -f '%d:%i' "$cand" 2>/dev/null || true)
                if [ -n "$cid" ] && [ "$cid" = "$rec_backup_id" ] && validate_flux_bundle_at_path "$cand"; then
                    printf '%s' "$cand"
                    return 0
                fi
            fi
        done
        return 1
    }

    local bundle_ok=false
    if [ "$rec_init_state" = "absent" ]; then
        # R62 I-F01: Infer pending post-step flags BEFORE isolating/removing `$target` so fresh-install
        # recovery retains the verified helper bundle in a journaled `rollback_slot` whenever editor or
        # repair recovery still needs it (critical for `--uninstall` where `source_app` is empty!).
        if [ "$rec_phase" = "install" ]; then
            if [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; then
                rec_prefs_p="true"
                rec_elec_p="true"
                rec_editors_p="true"
            elif [ "$rec_repair_in_prog" = "true" ]; then
                rec_editors_p="true"
            fi
        fi
        local abs_needs_helper=false
        if [ "$rec_rereg_p" = "true" ] || [ "$rec_editors_p" = "true" ] || [ "$rec_sup_roles_p" = "true" ] || [ "$rec_repair_in_prog" = "true" ]; then
            abs_needs_helper=true
        fi
        if [ ! -e "$target" ] && [ ! -L "$target" ]; then
            if [ -z "$rec_rb_slot" ] && [ -n "$rec_staged_id" ] && [ -n "$rec_stage_dir" ] && [ -d "$rec_stage_dir" ] && [ ! -L "$rec_stage_dir" ]; then
                local cand_slot=""
                for cand_slot in "$rec_stage_dir/rollback-target.app" "$rec_stage_dir/rollback-recovered.app"; do
                    if [ -d "$cand_slot" ] && [ ! -L "$cand_slot" ] && [ "$(/usr/bin/stat -f '%d:%i' "$cand_slot" 2>/dev/null || true)" = "$rec_staged_id" ]; then
                        rec_rb_slot="$cand_slot"
                        break
                    fi
                done
            fi
            bundle_ok=true
        else
            local cur_target_id=""
            cur_target_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            if [ -n "$rec_staged_id" ] && [ "$cur_target_id" = "$rec_staged_id" ] && [ -d "$target" ] && [ ! -L "$target" ] && validate_flux_bundle_at_path "$target"; then
                local abs_parent="$app_dir"
                [ -n "$rec_stage_dir" ] && [ -d "$rec_stage_dir" ] && [ ! -L "$rec_stage_dir" ] && abs_parent="$rec_stage_dir"
                if [ "$abs_parent" = "$app_dir" ] && [ -n "$rec_ql_work" ] && [ -d "$rec_ql_work" ] && [ ! -L "$rec_ql_work" ]; then
                    abs_parent="$rec_ql_work"
                fi
                local abs_slot=""
                if [ "$abs_needs_helper" = true ]; then
                    abs_slot="${rec_rb_slot:-$abs_parent/rollback-recovered.app}"
                    if [ -e "$abs_slot" ] || [ -L "$abs_slot" ]; then
                        abs_slot="$abs_parent/rollback-recovered-$$.app"
                    fi
                    write_rollback_txn_verified "true" "$rec_rereg_p" "$rec_prefs_p" "$rec_elec_p" \
                        "$rec_backup" "$rec_backup_id" "$abs_slot" "$rec_staged_id" \
                        "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "$rec_repair_in_prog" "$rec_ql_base_seq" "$rec_ql_base_epoch" "$rec_editors_p" "$rec_sup_roles_p" "$rec_sup_roles_file" || return 1
                else
                    abs_slot="$abs_parent/.flux-unconfirmed-rollback-$$.app"
                fi
                if /usr/bin/osascript -l JavaScript - "$target" "$abs_slot" <<'JXA_ABS_ISO' >/dev/null 2>&1
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) { if ($.renameatx_np(-2, argv[0], -2, argv[1], 4) !== 0) $.exit(1); }
JXA_ABS_ISO
                then
                    if [ "$(/usr/bin/stat -f '%d:%i' "$abs_slot" 2>/dev/null || true)" = "$rec_staged_id" ]; then
                        if [ "$abs_needs_helper" = true ]; then
                            rec_rb_slot="$abs_slot"
                            bundle_ok=true
                            printf 'Isolated unconfirmed FluxMarkdown bundle to %s for interrupted fresh-install recovery.\n' "$rec_rb_slot" >&2
                        elif remove_verified_bundle_quarantined "$abs_slot" "$rec_staged_id" "$abs_parent" "$( [ "$abs_parent" = "$rec_stage_dir" ] && printf '%s' "$rec_stage_dir_id" || true )"; then
                            bundle_ok=true
                            printf 'Removed unconfirmed FluxMarkdown bundle from interrupted fresh install.\n' >&2
                        fi
                    else
                        /usr/bin/osascript -l JavaScript - "$abs_slot" "$target" <<'JXA_ABS_UNDO' >/dev/null 2>&1 || true
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) { $.renameatx_np(-2, argv[0], -2, argv[1], 4); }
JXA_ABS_UNDO
                    fi
                fi
            fi
        fi
        if [ "$bundle_ok" != true ]; then
            printf 'Foreign or unrecognized object occupies %s while interrupted fresh-install transaction %s is pending; retaining %s untouched.\n' "$target" "$txn_file" "$txn_file" >&2
            return 1
        fi
    elif [ ! -e "$target" ] && [ ! -L "$target" ]; then
        local bak_src=""
        if bak_src=$(_resolve_verified_backup_src); then
            if [ "$rec_phase" = "install" ]; then
                if [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; then
                    rec_prefs_p="true"
                    rec_elec_p="true"
                    rec_editors_p="true"
                fi
                # B22-08: Conservatively re-register verified previous appex when registration intent
                # was recorded, indeterminate (legacy), repair was in progress, or a ledger exists.
                if [ -d "$bak_src/Contents/PlugIns/MarkdownPreview.appex" ] && { [ "$rec_ql_reg_intent" != "false" ] || [ "$rec_repair_in_prog" = "true" ] || [ "$rec_prefs_p" = "true" ]; }; then
                    rec_rereg_p="true"
                fi
            fi
            # B19-07 & B20-04: Persist `phase=rollback`, resolved `bak_src`, preserved `staged`,
            # and pending registration/QL flags BEFORE moving bundle!
            rec_backup="$bak_src"
            write_rollback_txn_verified "true" "$rec_rereg_p" "$rec_prefs_p" "$rec_elec_p" \
                "$bak_src" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
                "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "$rec_repair_in_prog" "$rec_ql_base_seq" "$rec_ql_base_epoch" "$rec_editors_p" "$rec_sup_roles_p" "$rec_sup_roles_file" || return 1
            if /usr/bin/osascript -l JavaScript - "$bak_src" "$target" <<'JXA_TXN_RESTORE'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) throw Error('txn restore RENAME_EXCL failed rc=' + rc);
}
JXA_TXN_RESTORE
            then
                local restored_chk_id=""
                restored_chk_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
                if [ "$restored_chk_id" = "$rec_backup_id" ]; then
                    bundle_ok=true
                    printf 'Recovered previous FluxMarkdown bundle from interrupted %s transaction.\n' "$rec_phase" >&2
                    if [ "${FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE:-0}" = "1" ]; then
                        kill -KILL $$
                    fi
                fi
            fi
        fi
        if [ "$bundle_ok" != true ]; then
            printf 'Interrupted %s left %s missing and backup %s could not be verified/restored; retaining %s.\n' "$rec_phase" "$target" "$rec_backup" "$txn_file" >&2
            return 1
        fi
    else
        # B15-11 & B17-04: Target exists — classify its dev:ino against recorded backup_id / staged_id!
        local cur_target_id=""
        cur_target_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
        if [ -n "$cur_target_id" ] && [ "$cur_target_id" = "$rec_backup_id" ] && [ -d "$target" ] && [ ! -L "$target" ] && validate_flux_bundle_at_path "$target"; then
            # B26-05: Recognize exact post-swap rollback state where target already holds the
            # restored backup_id while `rec_backup` inside our verified private stage directory
            # holds the displaced unconfirmed staged_id! Quarantine and remove ONLY that exact
            # verified object; retain the journal on failure and leave foreign replacements untouched.
            if [ -n "$rec_backup" ] && [ -n "$rec_staged_id" ] && [ "$rec_staged_id" != "$rec_backup_id" ] && [ -n "$rec_stage_dir" ] && [ -n "$rec_stage_dir_id" ] && [ -e "$rec_backup" ] && [ ! -L "$rec_backup" ]; then
                local post_swap_pdir post_swap_pid post_swap_bid
                post_swap_pdir=$(/usr/bin/dirname "$rec_backup")
                post_swap_pid=$(/usr/bin/stat -f '%d:%i' "$post_swap_pdir" 2>/dev/null || true)
                post_swap_bid=$(/usr/bin/stat -f '%d:%i' "$rec_backup" 2>/dev/null || true)
                if [ "$post_swap_pdir" = "$rec_stage_dir" ] && [ "$post_swap_pid" = "$rec_stage_dir_id" ] && [ "$post_swap_bid" = "$rec_staged_id" ]; then
                    # R42 F-07, R45 F-07 & R62 I-F01: If rollback re-registration or editor/superseded-role
                    # reconciliation is still pending, assign & persist `rec_rb_slot` when empty and move
                    # the verified current helper bundle into `rec_rb_slot` instead of deleting it!
                    if [ "$rec_rereg_p" = "true" ] || [ "$rec_editors_p" = "true" ] || [ "$rec_sup_roles_p" = "true" ] || [ "$rec_repair_in_prog" = "true" ]; then
                        if [ -z "$rec_rb_slot" ]; then
                            rec_rb_slot="$rec_stage_dir/rollback-recovered.app"
                            if [ -e "$rec_rb_slot" ] || [ -L "$rec_rb_slot" ]; then
                                rec_rb_slot="$rec_stage_dir/rollback-recovered-$$.app"
                            fi
                            write_rollback_txn_verified "false" "$rec_rereg_p" "$rec_prefs_p" "$rec_elec_p" \
                                "$rec_backup" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
                                "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "$rec_repair_in_prog" "$rec_ql_base_seq" "$rec_ql_base_epoch" "$rec_editors_p" "$rec_sup_roles_p" "$rec_sup_roles_file" || return 1
                        fi
                        if [ ! -e "$rec_rb_slot" ] && [ ! -L "$rec_rb_slot" ]; then
                            if ! /usr/bin/osascript -l JavaScript - "$rec_backup" "$rec_rb_slot" <<'JXA_REC_PRESERVE_HELPER' >/dev/null 2>&1
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 4) !== 0) throw Error('RENAME_EXCL failed');
}
JXA_REC_PRESERVE_HELPER
                            then
                                printf 'Failed to preserve current helper bundle from %s to %s; retaining %s.\n' "$rec_backup" "$rec_rb_slot" "$txn_file" >&2
                                return 1
                            fi
                        fi
                    elif ! remove_verified_bundle_quarantined "$rec_backup" "$rec_staged_id" "$rec_stage_dir" "$rec_stage_dir_id"; then
                        printf 'Failed quarantined removal of post-swap displaced staged bundle %s; retaining %s.\n' "$rec_backup" "$txn_file" >&2
                        return 1
                    fi
                fi
            fi
            bundle_ok=true
            if [ "$rec_phase" = "install" ] && [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; then
                rec_prefs_p="true"
                rec_elec_p="true"
            fi
        elif [ -n "$rec_staged_id" ] && [ "$cur_target_id" = "$rec_staged_id" ] && [ -d "$target" ] && [ ! -L "$target" ] && validate_flux_bundle_at_path "$target"; then
            # In BOTH phase=rollback AND phase=install (hard stop after placement before registration!),
            # persist pending re-registration/QL rollback BEFORE restoring the verified previous backup (B19-07)!
            local bak_src=""
            local identity_race_detected=false
            if bak_src=$(_resolve_verified_backup_src); then
                if [ "$rec_phase" = "install" ]; then
                    local _has_ql_ledger=false
                    if [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; then
                        _has_ql_ledger=true
                    fi
                    # R44 F-02: Honor persisted `ql_registration_intent=false` when neither repair
                    # started nor a native ledger was written so pre-registration rollback never
                    # triggers `lsregister -f` and risks overwriting split viewer roles!
                    if [ -d "$bak_src/Contents/PlugIns/MarkdownPreview.appex" ] && { [ "$rec_ql_reg_intent" != "false" ] || [ "$rec_repair_in_prog" = "true" ] || [ "$_has_ql_ledger" = true ]; }; then
                        rec_rereg_p="true"
                    fi
                    if [ "$_has_ql_ledger" = true ]; then
                        rec_prefs_p="true"
                        rec_elec_p="true"
                        rec_editors_p="true"
                    elif [ "$rec_repair_in_prog" = "true" ] || { [ "$rec_rereg_p" = "true" ] && [ -n "$rec_ql_work" ] && [ -f "$rec_ql_work/editor-state-before.json" ]; }; then
                        # R41 F-06 & R44 F-02: Keep editor recovery pending when repair or registration
                        # ran (or is indeterminate), while skipping unnecessary editor replay on pure
                        # pre-registration bundle rollback!
                        rec_editors_p="true"
                    fi
                fi
                # B20-04 & R62 I-F01: Reserve and persist a non-empty `rec_rb_slot` BEFORE the reverse
                # exchange whenever post-step recovery needs the current helper bundle (so neither
                # RENAME_SWAP nor a mid-recovery crash discards the only capable helper binary!).
                local upg_needs_helper=false
                if [ "$rec_rereg_p" = "true" ] || [ "$rec_editors_p" = "true" ] || [ "$rec_sup_roles_p" = "true" ] || [ "$rec_repair_in_prog" = "true" ]; then
                    upg_needs_helper=true
                    if [ -z "$rec_rb_slot" ] && [ -n "$rec_stage_dir" ] && [ -d "$rec_stage_dir" ] && [ ! -L "$rec_stage_dir" ]; then
                        rec_rb_slot="$rec_stage_dir/rollback-recovered.app"
                        if [ -e "$rec_rb_slot" ] || [ -L "$rec_rb_slot" ]; then
                            rec_rb_slot="$rec_stage_dir/rollback-recovered-$$.app"
                        fi
                    fi
                fi
                rec_backup="$bak_src"
                write_rollback_txn_verified "true" "$rec_rereg_p" "$rec_prefs_p" "$rec_elec_p" \
                    "$bak_src" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
                    "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "$rec_repair_in_prog" "$rec_ql_base_seq" "$rec_ql_base_epoch" "$rec_editors_p" "$rec_sup_roles_p" "$rec_sup_roles_file" || return 1
                # Optional deterministic test hook right between verifying backup/staged and
                # performing the recovery exchange so B18-01 / B23-05 tests can inject bundle C!
                if [ -n "${FLUX_TEST_RECOVERY_READY_FILE:-}" ]; then
                    printf 'ready\n' > "$FLUX_TEST_RECOVERY_READY_FILE"
                fi
                if [ -n "${FLUX_TEST_RECOVERY_RELEASE_FILE:-}" ]; then
                    /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
                        my $f = $ARGV[0];
                        my $dl = clock_gettime(CLOCK_MONOTONIC) + 10.0;
                        while (clock_gettime(CLOCK_MONOTONIC) < $dl && !-e $f) { sleep 0.02; }
                    ' -- "$FLUX_TEST_RECOVERY_RELEASE_FILE"
                fi
                if [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
                    local rb_swap_rc=0
                    /usr/bin/osascript -l JavaScript - "$bak_src" "$target" "$rec_backup_id" "$rec_staged_id" <<'JXA_TXN_RB_SWAP' >/dev/null 2>&1 || rb_swap_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    var bakSrc = argv[0], tgt = argv[1], bakId = argv[2], stgId = argv[3];
    // B23-05: Re-verify BOTH backup and target identities immediately BEFORE RENAME_SWAP!
    if (!bakId || !stgId || devIno(bakSrc) !== bakId || devIno(tgt) !== stgId) {
        $.exit(2);
    }
    var postReady = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_SWAP_POST_PRECHECK_READY_FILE');
    if (postReady && !postReady.isNil()) {
        $.NSString.stringWithString('ready\n').writeToFileAtomicallyEncodingError(ObjC.unwrap(postReady), true, $.NSUTF8StringEncoding, null);
    }
    var postRel = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_SWAP_POST_PRECHECK_RELEASE_FILE');
    if (postRel && !postRel.isNil()) {
        var relPath = ObjC.unwrap(postRel);
        var fm = $.NSFileManager.defaultManager;
        var startMs = Date.now();
        while ((Date.now() - startMs) < 10000 && !fm.fileExistsAtPath(relPath)) {
            $.NSThread.sleepForTimeInterval(0.02);
        }
    }
    if ($.renameatx_np(-2, bakSrc, -2, tgt, 2) !== 0) $.exit(1);
    var newTgtId = devIno(tgt);
    var dispId = devIno(bakSrc);
    if (newTgtId === bakId && stgId.length > 0 && dispId === stgId) {
        return;
    }
    // B18-01 & B23-05: Displaced OR restored side did NOT match expected IDs (e.g. target OR backup
    // was substituted with C)! Undo symmetrically whenever both sides remain positively identified!
    if (newTgtId.length > 0 && dispId.length > 0 && devIno(tgt) === newTgtId && devIno(bakSrc) === dispId) {
        if ($.renameatx_np(-2, bakSrc, -2, tgt, 2) === 0 && devIno(tgt) === dispId && devIno(bakSrc) === newTgtId) {
            $.exit(2);
        }
    }
    $.exit(3);
}
JXA_TXN_RB_SWAP
                    if [ "$rb_swap_rc" -eq 0 ]; then
                        if [ "$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)" = "$rec_backup_id" ] && [ "$(/usr/bin/stat -f '%d:%i' "$bak_src" 2>/dev/null || true)" = "$rec_staged_id" ]; then
                            if [ "$upg_needs_helper" = true ] && [ -n "$rec_rb_slot" ] && [ ! -e "$rec_rb_slot" ] && [ ! -L "$rec_rb_slot" ]; then
                                # R62 I-F01: Retain verified displaced current helper bundle in `rec_rb_slot`
                                # until re-registration / editor / repair post-steps complete!
                                if /usr/bin/osascript -l JavaScript - "$bak_src" "$rec_rb_slot" <<'JXA_REC_KEEP_SWAP_HELPER' >/dev/null 2>&1
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 4) !== 0) throw Error('RENAME_EXCL retain helper failed');
}
JXA_REC_KEEP_SWAP_HELPER
                                then
                                    bundle_ok=true
                                    printf 'Recovered previous FluxMarkdown bundle atomically via RENAME_SWAP (retained helper at %s).\n' "$rec_rb_slot" >&2
                                    if [ "${FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE:-0}" = "1" ]; then
                                        kill -KILL $$
                                    fi
                                else
                                    identity_race_detected=true
                                    printf 'Failed to retain displaced helper bundle %s at %s after rollback swap; preserving %s and %s untouched.\n' "$bak_src" "$rec_rb_slot" "$bak_src" "$txn_file" >&2
                                fi
                            else
                                local bak_parent_dir
                                bak_parent_dir=$(/usr/bin/dirname "$bak_src")
                                local bak_parent_id=""
                                [ "$bak_parent_dir" = "$rec_stage_dir" ] && bak_parent_id="$rec_stage_dir_id"
                                if remove_verified_bundle_quarantined "$bak_src" "$rec_staged_id" "$bak_parent_dir" "$bak_parent_id"; then
                                    bundle_ok=true
                                    printf 'Recovered previous FluxMarkdown bundle atomically via RENAME_SWAP.\n' >&2
                                    if [ "${FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE:-0}" = "1" ]; then
                                        kill -KILL $$
                                    fi
                                else
                                    identity_race_detected=true
                                    printf 'Displaced staged bundle %s failed quarantined deletion verification after rollback swap; preserving %s and %s untouched.\n' "$bak_src" "$bak_src" "$txn_file" >&2
                                fi
                            fi
                        else
                            identity_race_detected=true
                            printf 'Target %s or displaced backup %s changed identity right after rollback swap; preserving both and %s untouched.\n' "$target" "$bak_src" "$txn_file" >&2
                        fi
                    elif [ "$rb_swap_rc" -eq 2 ] || [ "$rb_swap_rc" -eq 3 ]; then
                        identity_race_detected=true
                        printf 'Target %s or backup %s changed concurrently before rollback swap (rc=%s, expected bak_id=%s staged_id=%s); refusing deletion and preserving %s, %s, and %s untouched.\n' "$target" "$bak_src" "$rb_swap_rc" "$rec_backup_id" "$rec_staged_id" "$target" "$bak_src" "$txn_file" >&2
                    fi
                fi
                if [ "$bundle_ok" != true ] && [ "$identity_race_detected" != true ]; then
                    local fb_slot="${rec_rb_slot:-$(/usr/bin/dirname "$bak_src")/rollback-recovered.app}"
                    if [ -e "$fb_slot" ] || [ -L "$fb_slot" ]; then
                        fb_slot="$(/usr/bin/dirname "$bak_src")/rollback-recovered-$$.app"
                    fi
                    local fb_rc=0
                    /usr/bin/osascript -l JavaScript - "$target" "$fb_slot" "$bak_src" "$rec_staged_id" "$rec_backup_id" <<'JXA_TXN_RB_FB' >/dev/null 2>&1 || fb_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    var tgt = argv[0], slot = argv[1], bakSrc = argv[2], stgId = argv[3], bakId = argv[4];
    if ($.renameatx_np(-2, tgt, -2, slot, 4) !== 0) $.exit(1);
    // B18-01 (P0): Verify isolated bundle matches staged_id BEFORE restoring backup or deleting!
    var isoId = devIno(slot);
    if (!stgId || isoId !== stgId) {
        if ($.renameatx_np(-2, slot, -2, tgt, 4) === 0 && devIno(tgt) === isoId) {
            $.exit(3);
        }
        $.exit(4);
    }
    if ($.renameatx_np(-2, bakSrc, -2, tgt, 4) !== 0) $.exit(2);
    if (devIno(tgt) !== bakId) $.exit(5);
}
JXA_TXN_RB_FB
                    if [ "$fb_rc" -eq 0 ] && [ "$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)" = "$rec_backup_id" ]; then
                        rec_rb_slot="$fb_slot"
                        bundle_ok=true
                        printf 'Recovered previous FluxMarkdown bundle from interrupted %s transaction.\n' "$rec_phase" >&2
                        if [ "${FLUX_TEST_KILL_AFTER_RECOVERY_RESTORE:-0}" = "1" ]; then
                            kill -KILL $$
                        fi
                    elif [ "$fb_rc" -eq 3 ] || [ "$fb_rc" -eq 4 ]; then
                        printf 'Target %s changed concurrently before fallback rollback (rc=%s, expected staged_id=%s); preserving intervening bundle (%s / %s), backup %s, and %s untouched.\n' "$target" "$fb_rc" "$rec_staged_id" "$target" "$fb_slot" "$bak_src" "$txn_file" >&2
                    fi
                fi
            fi
        fi
        if [ "$bundle_ok" != true ]; then
            printf 'Foreign or unrecognized object occupies %s (id=%s) while interrupted %s backup %s (id=%s) is pending; retaining %s and backup untouched. Remove the obstruction and retry.\n' "$target" "${cur_target_id:-unknown}" "$rec_phase" "$rec_backup" "$rec_backup_id" "$txn_file" >&2
            return 1
        fi
    fi

    # B22-03, B23-08 & B32-08: Verify effective journal owner UID (requiring exact match with
    # current user, using disk-owner fallback ONLY on legacy v1 journals where rec_uid was omitted)
    # BEFORE mutating the journal or running ANY user-scoped operation!
    local effective_rec_uid="$rec_uid"
    if [ -z "$effective_rec_uid" ]; then
        effective_rec_uid=$(/usr/bin/stat -f '%u' "$txn_file" 2>/dev/null || true)
    fi
    if [ "$rec_repair_in_prog" = "true" ]; then
        if [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; then
            if ! [[ "$effective_rec_uid" =~ ^[0-9]+$ ]] || [ "$effective_rec_uid" != "$cur_uid" ]; then
                printf 'Interrupted rollback journal belongs to uid=%s (current uid=%s); refusing ledger discovery and retaining %s.\n' "${effective_rec_uid:-unknown}" "$cur_uid" "$txn_file" >&2
                return 1
            fi
            rec_uid="$effective_rec_uid"
            rec_prefs_p="true"
            rec_elec_p="true"
            rec_editors_p="true"
            if [ "$rec_init_state" = "present" ] && [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                rec_rereg_p="true"
            fi
            rec_repair_in_prog="false"
            if ! write_rollback_txn_verified "false" "$rec_rereg_p" "$rec_prefs_p" "$rec_elec_p" \
                "$rec_backup" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
                "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "false" "$rec_ql_base_seq" "$rec_ql_base_epoch" "$rec_editors_p" "$rec_sup_roles_p" "$rec_sup_roles_file"; then
                printf 'Failed to persist discovered repair ledger recovery state in %s; retaining recovery inputs.\n' "$txn_file" >&2
                return 1
            fi
        fi
    fi

    if [ "$rec_rereg_p" != "true" ] && [ "$rec_prefs_p" != "true" ] && [ "$rec_elec_p" != "true" ] && [ "$rec_editors_p" != "true" ] && [ "$rec_repair_in_prog" != "true" ] && [ "$rec_sup_roles_p" != "true" ]; then
        if [ -n "$rec_rb_slot" ] && { [ -e "$rec_rb_slot" ] || [ -L "$rec_rb_slot" ]; }; then
            local rb_cur_id=""
            rb_cur_id=$(/usr/bin/stat -f '%d:%i' "$rec_rb_slot" 2>/dev/null || true)
            if [ -L "$rec_rb_slot" ] || [ -z "$rec_staged_id" ] || [ "$rb_cur_id" != "$rec_staged_id" ]; then
                printf 'Refusing to remove rollback slot %s: identity (%s) does not match recorded staged_id (%s); preserving %s and %s untouched.\n' "$rec_rb_slot" "${rb_cur_id:-unknown}" "${rec_staged_id:-empty}" "$rec_rb_slot" "$txn_file" >&2
                return 1
            fi
        fi
        # B20-01: Persist a terminal rollback record with all pending flags clear BEFORE deleting
        # rollback slots or staging inputs; skip rewrite only when already terminal on disk.
        if [ "$rec_phase" != "rollback" ] || [ "$rec_bundle_p" = "true" ]; then
            if ! write_rollback_txn_verified "false" "false" "false" "false" \
                "$rec_backup" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
                "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "false" "$rec_ql_base_seq" "$rec_ql_base_epoch" "false" "false" "$rec_sup_roles_file"; then
                printf 'Failed to persist terminal rollback completion record %s; retaining %s and replay inputs.\n' "$txn_file" "${rec_stage_dir:-$rec_ql_work}" >&2
                return 1
            fi
        fi
        if [ -n "$rec_rb_slot" ] && { [ -e "$rec_rb_slot" ] || [ -L "$rec_rb_slot" ]; }; then
            local rb_slot_pdir
            rb_slot_pdir=$(/usr/bin/dirname "$rec_rb_slot")
            local rb_slot_pid=""
            [ "$rb_slot_pdir" = "$rec_stage_dir" ] && rb_slot_pid="$rec_stage_dir_id"
            if ! remove_verified_bundle_quarantined "$rec_rb_slot" "$rec_staged_id" "$rb_slot_pdir" "$rb_slot_pid"; then
                printf 'Refusing to retire journal %s because rollback slot %s failed quarantined removal verification.\n' "$txn_file" "$rec_rb_slot" >&2
                return 1
            fi
        fi
        local clean_rc=0
        _cleanup_verified_vendor_stage_dir 0 || clean_rc=$?
        if [ "$clean_rc" -eq 3 ] || [ "$clean_rc" -eq 4 ]; then
            printf 'Owned staging cleanup failed or stage identity mismatched during rollback retirement (rc=%s); retaining cleanup journal %s.\n' "$clean_rc" "$txn_file" >&2
            return 1
        elif [ "$clean_rc" -ne 0 ]; then
            if ! record_retained_stage_audit_vendor "$txn_file" "$rec_stage_dir" "$rec_stage_dir_id" "$target" "rollback" "$clean_rc" "$rec_uid" "$rec_tx_id" "$rec_staged_id" "$rec_backup_id"; then
                printf 'Failed to persist retained-staging audit record during rollback retirement (rc=%s); retaining cleanup journal %s.\n' "$clean_rc" "$txn_file" >&2
                return 1
            fi
        fi
        if [ "${FLUX_TEST_KILL_AFTER_POST_STAGE_CLEANUP:-0}" = "1" ]; then
            kill -KILL $$
        fi
        if [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" = "1" ] || ! rm -f "$txn_file"; then
            printf 'Completed rollback recovery and persisted terminal journal %s, but failed to unlink %s; next run will retire it cleanly.\n' "$txn_file" "$txn_file" >&2
            return 1
        fi
        return 0
    fi

    # B22-07 & B32-08: Verify owner UID strictly BEFORE rewriting the rollback journal or running
    # ANY user-scoped post-steps (including re-registration!) so another user's session NEVER mutates
    # or clears A's pending recovery journal!
    if ! [[ "$effective_rec_uid" =~ ^[0-9]+$ ]] || [ "$effective_rec_uid" != "$cur_uid" ]; then
        printf 'Interrupted rollback journal belongs to uid=%s (current uid=%s); refusing user-scoped recovery and retaining %s.\n' "${effective_rec_uid:-unknown}" "$cur_uid" "$txn_file" >&2
        return 1
    fi
    rec_uid="$effective_rec_uid"

    _checkpoint_txn_vendor() {
        write_rollback_txn_verified "false" "$rec_rereg_p" "$rec_prefs_p" "$rec_elec_p" \
            "$rec_backup" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
            "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "$rec_repair_in_prog" "$rec_ql_base_seq" "$rec_ql_base_epoch" "$rec_editors_p" "$rec_sup_roles_p" "$rec_sup_roles_file"
    }

    _verify_vendor_replay_work_dir() {
        local wdir="$1"
        [ -n "$wdir" ] || return 1
        /usr/bin/perl -MFile::Basename -MCwd=abs_path -e '
            use strict; use warnings;
            my ($wdir, $sdir, $sdir_id, $tapp, $owner_uid) = @ARGV;
            exit 1 unless defined($wdir) && length($wdir) > 0;
            exit 1 unless defined($sdir) && length($sdir) > 0;
            my @wst = lstat($wdir);
            exit 1 unless @wst && !-l $wdir && -d _;
            my @sst = lstat($sdir);
            exit 1 unless @sst && !-l $sdir && -d _;
            exit 1 unless "$wst[0]:$wst[1]" eq "$sst[0]:$sst[1]";
            my $w_parent = abs_path(dirname($wdir)) // "";
            my $t_parent = abs_path(dirname($tapp)) // "";
            exit 1 unless $w_parent ne "" && $w_parent eq $t_parent;
            exit 1 unless basename($wdir) =~ /^\.flux-install\./;
            if (defined($sdir_id) && length($sdir_id) > 0) {
                exit 1 unless "$wst[0]:$wst[1]" eq $sdir_id;
            }
            exit 1 unless $wst[4] == $<;
            exit 1 if defined($owner_uid) && $owner_uid =~ /^\d+$/ && $owner_uid != $wst[4];
            exit 0;
        ' -- "$wdir" "$rec_stage_dir" "$rec_stage_dir_id" "$target" "$rec_uid" 2>/dev/null
    }

    _validate_vendor_superseded_roles_file() {
        local p="$1"
        [ -n "$p" ] && [ -f "$p" ] && [ ! -L "$p" ] || return 1
        _verify_vendor_replay_work_dir "$rec_stage_dir" || return 1
        /usr/bin/perl -MB -MJSON::PP -MFile::Basename -MCwd=abs_path -e '
            use strict; use warnings;
            my ($p, $sdir, $sdir_id, $owner_uid) = @ARGV;
            sub is_json_str {
                my ($v) = @_;
                return 0 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                return (B::svref_2object(\$v)->FLAGS & B::SVf_POK) ? 1 : 0;
            }
            my $p_parent = abs_path(dirname($p)) // "";
            my $s_real = abs_path($sdir) // "";
            exit 1 unless $p_parent ne "" && $p_parent eq $s_real;
            my @pst = lstat($p);
            exit 1 unless @pst && !-l $p && -f _ && $pst[4] == $<;
            exit 1 if defined($owner_uid) && $owner_uid =~ /^\d+$/ && $owner_uid != $pst[4];
            my @sst = lstat($sdir);
            exit 1 unless @sst && !-l $sdir && -d _ && (!length($sdir_id) || "$sst[0]:$sst[1]" eq $sdir_id);
            open(my $fh, "<:raw", $p) or exit 1;
            local $/ = undef; my $raw = <$fh>; close($fh);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            exit 1 unless ref($obj) eq "HASH";
            exit 1 unless is_json_str($obj->{format}) && $obj->{format} eq "role-handlers";
            my $sv = $obj->{schemaVersion};
            exit 1 unless defined($sv) && !ref($sv) && !JSON::PP::is_bool($sv) && !(B::svref_2object(\$sv)->FLAGS & B::SVf_POK) && $sv == 1;
            my $roles = $obj->{roles};
            exit 1 unless ref($roles) eq "HASH";
            for my $uti (keys %$roles) {
                exit 1 unless defined($uti) && length($uti) > 0 && ref($roles->{$uti}) eq "HASH";
                for my $rk (keys %{$roles->{$uti}}) {
                    exit 1 unless $rk eq "all" || $rk eq "viewer" || $rk eq "editor";
                    exit 1 unless is_json_str($roles->{$uti}{$rk});
                }
            }
            exit 0;
        ' -- "$p" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_uid" 2>/dev/null
    }

    _checkpoint_txn_vendor || true

    local all_post_ok=true

    # R43 F-04, R44 F-01, R46 F-07, F-08 & F-13: Evaluate user-scoped supersession BEFORE
    # re-registration and editor reconciliation. Capture and persist merged live roles before
    # EVERY rollback registration (both superseded and equal-sequence retries!), stop BEFORE
    # registration whenever an existing pending snapshot is missing/unreadable/unbound or
    # coordination is inconclusive, and restore & verify readback immediately after ANY
    # attempted registration with confirmed quiescence (even on nonzero lsregister status!).
    local rec_ed_sup_rc=1
    if [ -n "${rec_ql_base_seq:-}" ] || [ -n "${rec_ql_base_epoch:-}" ]; then
        rec_ed_sup_rc=0
        ql_rollback_superseded_by_later_commit "$rec_ql_base_seq" "$rec_ql_base_epoch" || rec_ed_sup_rc=$?
    fi

    local rec_rereg_ran="false"
    if [ "$rec_rereg_p" = "true" ]; then
        if [ "$rec_ed_sup_rc" -eq 1 ] && [ -n "$rec_ql_work" ] && _verify_vendor_replay_work_dir "$rec_ql_work" && { [ -f "$rec_ql_work/editor-state-before.json" ] || { [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; }; }; then
            rec_editors_p="true"
        fi
        if [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
            local can_run_rereg=true
            local rec_live_helper=""
            local need_pre_rereg_role_capture=false
            if [ "$rec_ed_sup_rc" -eq 0 ] || [ "$rec_sup_roles_p" = "true" ]; then
                need_pre_rereg_role_capture=true
            elif [ -n "${rec_stage_dir:-}" ] && _verify_vendor_replay_work_dir "$rec_stage_dir"; then
                # R46 F-07: On equal-sequence rollback retries (`rec_ed_sup_rc == 1`), require
                # pre-registration live-role capture & merge whenever a role-aware baseline exists
                # OR a role-aware helper (`--default-md-roles`) is present, while staying compatible
                # with legacy `--default-md-state`-only bundles that have no role baseline.
                local _has_role_baseline=false
                if [ -n "$rec_ql_work" ] && _verify_vendor_replay_work_dir "$rec_ql_work"; then
                    if /usr/bin/perl -MJSON::PP -e '
                        use strict; use warnings;
                        for my $p (@ARGV) {
                            next unless defined($p) && length($p) && -f $p && !-l $p;
                            open(my $fh, "<:raw", $p) or next;
                            local $/ = undef; my $raw = <$fh>; close($fh);
                            my $o = eval { JSON::PP->new->utf8->decode($raw) };
                            next unless ref($o) eq "HASH";
                            exit 0 if (($o->{format} // "") eq "role-handlers") || ref($o->{preEditorRoles}) eq "HASH";
                        }
                        exit 1;
                    ' -- "$rec_ql_work/editor-state-before.json" "${rec_ql_ledger:-}" 2>/dev/null; then
                        _has_role_baseline=true
                    fi
                fi
                if [ "$_has_role_baseline" = true ]; then
                    need_pre_rereg_role_capture=true
                else
                    local _probe_helper=""
                    _probe_helper=$(resolve_verified_vendor_helper "$rec_rb_slot" "$rec_staged_id" "$rec_stage_dir" "$rec_stage_dir_id" || true)
                    if [ -n "$_probe_helper" ] && /usr/bin/perl -e '
                        use strict; use warnings;
                        my ($path, $needle) = @ARGV;
                        open(my $fh, "<:raw", $path) or exit 1;
                        my $buf = ""; my $keep = length($needle) - 1;
                        while (read($fh, my $chunk, 1048576)) {
                            $buf .= $chunk;
                            if (index($buf, $needle) >= 0) { close($fh); exit 0; }
                            $buf = length($buf) > $keep ? substr($buf, -$keep) : $buf;
                        }
                        close($fh); exit 1;
                    ' -- "$_probe_helper" "--default-md-roles" 2>/dev/null; then
                        need_pre_rereg_role_capture=true
                    fi
                fi
            fi
            if [ "$rec_ed_sup_rc" -eq 2 ]; then
                can_run_rereg=false
                all_post_ok=false
                printf 'Could not verify user-scoped editor coordination state before rollback re-registration; retaining %s without running lsregister.\n' "$txn_file" >&2
            elif [ "$rec_sup_roles_p" = "true" ] && ! _validate_vendor_superseded_roles_file "$rec_sup_roles_file"; then
                # R46 F-08: Never discard an unreadable, missing, or unbound pending live-role
                # snapshot by overwriting it with already-displaced roles!
                can_run_rereg=false
                all_post_ok=false
                printf 'Persisted pending live-role snapshot %s is missing, invalid, or unbound to verified stage %s; retaining %s without running lsregister.\n' "${rec_sup_roles_file:-<empty>}" "${rec_stage_dir:-<empty>}" "$txn_file" >&2
            elif [ "$need_pre_rereg_role_capture" = true ]; then
                rec_live_helper=$(resolve_verified_vendor_helper "$rec_rb_slot" "$rec_staged_id" "$rec_stage_dir" "$rec_stage_dir_id" || true)
                if [ -z "$rec_live_helper" ]; then
                    can_run_rereg=false
                    all_post_ok=false
                    printf 'Cannot capture Markdown roles before rollback re-registration (no verified helper); retaining %s without running lsregister.\n' "$txn_file" >&2
                elif ! _verify_vendor_replay_work_dir "$rec_stage_dir"; then
                    can_run_rereg=false
                    all_post_ok=false
                    printf 'Original rollback staging directory %s failed identity verification before re-registration; retaining %s without running lsregister.\n' "${rec_stage_dir:-<empty>}" "$txn_file" >&2
                else
                    # R45 F-04/F-05 & R46 F-07/F-08: Always re-read live roles before EVERY registration attempt
                    # (both superseded and equal-sequence!), merging current non-self choices with
                    # any validated prior pending snapshot and (when not superseded) the verified
                    # saved recovery baseline for already-displaced roles!
                    local prev_sup_file=""
                    if [ "$rec_sup_roles_p" = "true" ]; then
                        prev_sup_file="$rec_sup_roles_file"
                    elif [ -n "$rec_sup_roles_file" ] && _validate_vendor_superseded_roles_file "$rec_sup_roles_file"; then
                        prev_sup_file="$rec_sup_roles_file"
                    fi
                    local fallback_ed_base=""
                    if [ "$rec_ed_sup_rc" -eq 1 ] && [ -n "$rec_ql_work" ] && _verify_vendor_replay_work_dir "$rec_ql_work"; then
                        if [ -f "$rec_ql_work/editor-state-before.json" ] && [ ! -L "$rec_ql_work/editor-state-before.json" ]; then
                            fallback_ed_base="$rec_ql_work/editor-state-before.json"
                        elif [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ] && [ ! -L "$rec_ql_ledger" ]; then
                            fallback_ed_base="$rec_ql_ledger"
                        fi
                    fi
                    local cap_tmp=""
                    cap_tmp=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-vendor-live-roles.XXXXXX")
                    local cap_lr_rc=0
                    run_bounded_cmd_streams "$cap_tmp/live-roles.out" "$cap_tmp/live-roles.err" "$rec_live_helper" --default-md-roles || cap_lr_rc=$?
                    if [ "$cap_lr_rc" -eq 125 ]; then
                        unresolved_child_ownership=true
                        keep_work_on_exit=true
                        printf 'Interrupted rollback live-role capture left unresolved child ownership (rc=125); preserving %s and %s.\n' "$cap_tmp" "$txn_file" >&2
                        return 125
                    fi
                    local new_sup_file=""
                    if [ "$cap_lr_rc" -eq 0 ] && [ -s "$cap_tmp/live-roles.out" ] && new_sup_file=$(/usr/bin/perl -MB -MJSON::PP -MIO::Handle -MFcntl -MFile::Basename -MCwd=abs_path -e '
                        use strict; use warnings;
                        my ($in_p, $prev_p, $base_p, $sdir, $sdir_id, $tapp, $owner_uid) = @ARGV;
                        sub is_json_str {
                            my ($v) = @_;
                            return 0 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                            return (B::svref_2object(\$v)->FLAGS & B::SVf_POK) ? 1 : 0;
                        }
                        sub validate_role_map {
                            my ($roles) = @_;
                            return 0 unless ref($roles) eq "HASH";
                            for my $uti (keys %$roles) {
                                return 0 unless defined($uti) && length($uti) > 0 && ref($roles->{$uti}) eq "HASH";
                                for my $rk (keys %{$roles->{$uti}}) {
                                    return 0 unless $rk eq "all" || $rk eq "viewer" || $rk eq "editor";
                                    return 0 unless is_json_str($roles->{$uti}{$rk});
                                }
                            }
                            return 1;
                        }
                        sub validate_obj {
                            my ($obj) = @_;
                            return 0 unless ref($obj) eq "HASH";
                            return 0 unless is_json_str($obj->{format}) && $obj->{format} eq "role-handlers";
                            my $sv = $obj->{schemaVersion};
                            return 0 unless defined($sv) && !ref($sv) && !JSON::PP::is_bool($sv) && !(B::svref_2object(\$sv)->FLAGS & B::SVf_POK) && $sv == 1;
                            return validate_role_map($obj->{roles});
                        }
                        open(my $in, "<:raw", $in_p) or exit 1;
                        local $/ = undef; my $raw = <$in>; close($in);
                        my $live_obj = eval { JSON::PP->new->utf8->decode($raw) };
                        exit 1 unless validate_obj($live_obj);

                        my $prev_roles = {};
                        if (defined $prev_p && $prev_p ne "") {
                            open(my $pfh, "<:raw", $prev_p) or exit 1;
                            local $/ = undef; my $praw = <$pfh>; close($pfh);
                            my $prev_obj = eval { JSON::PP->new->utf8->decode($praw) };
                            exit 1 unless validate_obj($prev_obj);
                            $prev_roles = $prev_obj->{roles};
                        }
                        my $base_roles = {};
                        if (defined $base_p && $base_p ne "") {
                            open(my $bfh, "<:raw", $base_p) or exit 1;
                            local $/ = undef; my $braw = <$bfh>; close($bfh);
                            my $bobj = eval { JSON::PP->new->utf8->decode($braw) };
                            exit 1 unless ref($bobj) eq "HASH";
                            if (exists($bobj->{format}) && is_json_str($bobj->{format}) && $bobj->{format} eq "role-handlers") {
                                exit 1 unless validate_obj($bobj);
                                $base_roles = $bobj->{roles};
                            } elsif (exists($bobj->{preEditorRoles})) {
                                exit 1 unless validate_role_map($bobj->{preEditorRoles});
                                $base_roles = $bobj->{preEditorRoles};
                            } elsif (exists($bobj->{preEditors})) {
                                # R62 I-F04: Preserve legacy preEditors-only ledger entries during role merge!
                                exit 1 unless ref($bobj->{preEditors}) eq "HASH";
                                for my $bk (keys %{$bobj->{preEditors}}) {
                                    my $bv = $bobj->{preEditors}{$bk};
                                    exit 1 unless defined($bk) && length($bk) > 0 && is_json_str($bv);
                                    $base_roles->{$bk} = { all => $bv } if length($bv) > 0;
                                }
                            } else {
                                # R62 I-F04: Preserve legacy flat editor-state-before.json entries during role merge!
                                for my $bk (keys %$bobj) {
                                    my $bv = $bobj->{$bk};
                                    exit 1 unless defined($bk) && length($bk) > 0 && is_json_str($bv);
                                    $base_roles->{$bk} = { all => $bv } if length($bv) > 0;
                                }
                            }
                        }

                        my %utis = map { $_ => 1 } (keys %$prev_roles, keys %$base_roles, keys %{$live_obj->{roles}});
                        my %mroles;
                        for my $uti (sort keys %utis) {
                            my $prm = $prev_roles->{$uti} || {};
                            my $brm = $base_roles->{$uti} || {};
                            my $lrm = $live_obj->{roles}{$uti} || {};
                            my %rks = map { $_ => 1 } (keys %$prm, keys %$brm, keys %$lrm);
                            my %orm;
                            for my $rk (sort keys %rks) {
                                my $lv = is_json_str($lrm->{$rk}) ? $lrm->{$rk} : "";
                                my $pv = is_json_str($prm->{$rk}) ? $prm->{$rk} : "";
                                my $bv = is_json_str($brm->{$rk}) ? $brm->{$rk} : "";
                                if ($lv ne "" && lc($lv) ne "com.xykong.markdown") {
                                    $orm{$rk} = $lv;
                                } elsif ($pv ne "" && lc($pv) ne "com.xykong.markdown") {
                                    $orm{$rk} = $pv;
                                } elsif ($bv ne "" && lc($bv) ne "com.xykong.markdown") {
                                    $orm{$rk} = $bv;
                                } elsif ($lv ne "") {
                                    $orm{$rk} = $lv;
                                }
                            }
                            $mroles{$uti} = \%orm if scalar(keys %orm) > 0;
                        }
                        my $merged_obj = { format => "role-handlers", schemaVersion => 1, roles => \%mroles };

                        # R45 F-04: Strictly verify original staging directory parent, prefix, non-symlink dir, dev:ino, and owner UID!
                        exit 2 unless defined $sdir && $sdir ne "" && defined $sdir_id && $sdir_id ne "";
                        my @st = lstat($sdir);
                        exit 2 unless @st && !-l $sdir && -d _;
                        my $s_parent = abs_path(dirname($sdir)) // "";
                        my $t_parent = abs_path(dirname($tapp)) // "";
                        exit 2 unless $s_parent ne "" && $s_parent eq $t_parent && basename($sdir) =~ /^\.flux-install\./;
                        exit 2 unless "$st[0]:$st[1]" eq $sdir_id;
                        exit 2 unless $st[4] == $< && (!defined($owner_uid) || $owner_uid !~ /^\d+$/ || $owner_uid == $st[4]);

                        my $rand_hex = sprintf("%06x%06x", int(rand(0x1000000)), int(rand(0x1000000)));
                        my $out_p = "$sdir/superseded-live-roles-$$-$rand_hex.json";
                        my $flags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
                        sysopen(my $out, $out_p, $flags, 0600) or exit 2;
                        binmode($out);
                        my $payload = JSON::PP->new->utf8->canonical->encode($merged_obj) . "\n";
                        print $out $payload or do { close($out); unlink($out_p); exit 2; };
                        $out->flush() and defined($out->sync()) or do { close($out); unlink($out_p); exit 2; };
                        close($out) or do { unlink($out_p); exit 2; };
                        my @st2 = lstat($sdir);
                        if (!@st2 || -l $sdir || !-d _ || "$st2[0]:$st2[1]" ne $sdir_id) {
                            unlink($out_p);
                            exit 2;
                        }
                        print "$out_p\n";
                    ' -- "$cap_tmp/live-roles.out" "$prev_sup_file" "$fallback_ed_base" "$rec_stage_dir" "$rec_stage_dir_id" "$target" "$rec_uid" 2>/dev/null); then
                        rm -rf "$cap_tmp" || true
                        local old_sup_file="$rec_sup_roles_file"
                        local old_sup_pending="$rec_sup_roles_p"
                        rec_sup_roles_file="$new_sup_file"
                        rec_sup_roles_p="true"
                        if ! _checkpoint_txn_vendor; then
                            rm -f "$new_sup_file" 2>/dev/null || true
                            rec_sup_roles_file="$old_sup_file"
                            rec_sup_roles_p="$old_sup_pending"
                            can_run_rereg=false
                            all_post_ok=false
                            printf 'Failed to journal persisted live-role snapshot before re-registration; retaining %s without running lsregister.\n' "$txn_file" >&2
                        elif [ -n "$old_sup_file" ] && [ "$old_sup_file" != "$new_sup_file" ] && [ -f "$old_sup_file" ] && [ ! -L "$old_sup_file" ]; then
                            if [ "$(/usr/bin/dirname "$old_sup_file")" = "$rec_stage_dir" ]; then
                                rm -f "$old_sup_file" 2>/dev/null || true
                            fi
                        fi
                    else
                        rm -rf "$cap_tmp" || true
                        can_run_rereg=false
                        all_post_ok=false
                        printf 'Failed to capture or safely persist validated Markdown roles into verified stage directory before rollback re-registration (rc=%s); retaining %s without running lsregister.\n' "$cap_lr_rc" "$txn_file" >&2
                    fi
                fi
            fi

            if [ "$can_run_rereg" = true ]; then
                local rec_tmp
                rec_tmp=$(mktemp -d "${TMPDIR:-/tmp}/flux-vendor-rec.XXXXXX")
                local ls_rc=0 pk_rc=0
                run_bounded_cmd "$rec_tmp/rereg-ls.out" "$lsregister_bin" -f "$target" || ls_rc=$?
                if [ "$ls_rc" -eq 0 ]; then
                    rec_rereg_ran="true"
                    run_bounded_cmd "$rec_tmp/rereg-pk.out" "$pluginkit_bin" -a "$target/Contents/PlugIns/MarkdownPreview.appex" || pk_rc=$?
                fi
                if [ "$ls_rc" -eq 125 ] || [ "$pk_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    keep_work_on_exit=true
                    # R44 F-01: NEVER delete durable $rec_sup_roles_file on exit 125!
                    printf 'Interrupted rollback re-registration left unresolved child ownership (ls=%s, pk=%s); preserving logs in %s and retaining %s.\n' "$ls_rc" "$pk_rc" "$rec_tmp" "$txn_file" >&2
                    return 125
                fi
                rm -rf "$rec_tmp" || true
                if [ "$ls_rc" -eq 0 ] && [ "$pk_rc" -eq 0 ]; then
                    if [ "$rec_ed_sup_rc" -ne 0 ] && [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ] && [ ! -L "$rec_ql_ledger" ] && _verify_vendor_replay_work_dir "$rec_ql_work"; then
                        if ! invalidate_ledger_editors_restored "$rec_ql_ledger"; then
                            all_post_ok=false
                            printf 'Failed to invalidate pre-reregistration editorsRestored flag in %s; retaining recovery state.\n' "$rec_ql_ledger" >&2
                        fi
                    fi
                    rec_rereg_p="false"
                    # B22-05: Checkpoint cleared reregister_pending immediately (retaining superseded_live_roles_pending=true until restored & verified!).
                    if ! _checkpoint_txn_vendor; then
                        all_post_ok=false
                        printf 'Failed to checkpoint completed re-registration in %s; retaining recovery state.\n' "$txn_file" >&2
                    fi
                else
                    # R44 F-01 & R46 F-13: After ANY attempted registration with confirmed quiescence
                    # (including lsregister nonzero exit or timeout!), immediately restore and verify
                    # readback of saved live roles while RETAINING both reregister_pending=true and
                    # superseded_live_roles_pending=true for retry!
                    if [ "$rec_sup_roles_p" = "true" ] && _validate_vendor_superseded_roles_file "$rec_sup_roles_file"; then
                        local partial_ed_rc=0
                        reconcile_interrupted_editor_state "$rec_ql_work" "" "true" "${rec_rb_slot:-}" "true" "$rec_sup_roles_file" || partial_ed_rc=$?
                        if [ "$partial_ed_rc" -eq 125 ]; then
                            unresolved_child_ownership=true
                            keep_work_on_exit=true
                            return 125
                        fi
                    fi
                    all_post_ok=false
                    printf 'Interrupted rollback re-registration failed (ls=%s, pk=%s); retaining %s and preserved live-role capture.\n' "$ls_rc" "$pk_rc" "$txn_file" >&2
                fi
            fi
        else
            rec_rereg_p="false"
            _checkpoint_txn_vendor || all_post_ok=false
        fi
    fi

    # R44 F-01 & R46 F-07: Dedicated post-reregistration live-role restoration & readback verification!
    if [ "$rec_rereg_p" != "true" ] && [ "$rec_sup_roles_p" = "true" ]; then
        if _validate_vendor_superseded_roles_file "$rec_sup_roles_file"; then
            local sup_ed_rc=0
            reconcile_interrupted_editor_state "$rec_ql_work" "" "true" "${rec_rb_slot:-}" "true" "$rec_sup_roles_file" || sup_ed_rc=$?
            if [ "$sup_ed_rc" -eq 125 ]; then
                unresolved_child_ownership=true
                keep_work_on_exit=true
                return 125
            elif [ "$sup_ed_rc" -eq 0 ]; then
                rec_sup_roles_p="false"
                # R46 F-07: On equal-sequence replay (`rec_ed_sup_rc == 1`), `$rec_sup_roles_file`
                # merged live manual viewer choices (C) with the original saved baseline (A) and
                # verified every role; clear `rec_editors_p` (and checkpoint ledger editorsRestored)
                # so the older unmerged baseline never overwrites newer manual choice C!
                if [ "$rec_ed_sup_rc" -eq 1 ] && [ "$rec_editors_p" = "true" ]; then
                    if [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ] && [ ! -L "$rec_ql_ledger" ] && _verify_vendor_replay_work_dir "$rec_ql_work"; then
                        /usr/bin/perl -MJSON::PP -MIO::Handle -e '
                            use strict; use warnings;
                            my ($path) = @ARGV;
                            open(my $in, "<:raw", $path) or exit 1;
                            local $/ = undef; my $raw = <$in>; close($in);
                            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
                            exit 1 unless ref($obj) eq "HASH";
                            $obj->{editorsRestored} = JSON::PP::true;
                            my $tmp = "$path.edckpt.$$";
                            open(my $out, ">:raw", $tmp) or exit 1;
                            print $out JSON::PP->new->utf8->canonical->encode($obj), "\n" or exit 1;
                            $out->flush() and defined($out->sync()) or exit 1;
                            close($out) or exit 1;
                            rename($tmp, $path) or do { unlink($tmp); exit 1; };
                            { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or exit 1; defined($dfh->sync()) or exit 1; close($dfh) or exit 1; }
                            exit 0;
                        ' -- "$rec_ql_ledger" || all_post_ok=false
                    fi
                    rec_editors_p="false"
                fi
                if ! _checkpoint_txn_vendor; then
                    all_post_ok=false
                    printf 'Failed to checkpoint verified live-role restoration in %s; retaining recovery state.\n' "$txn_file" >&2
                fi
            else
                all_post_ok=false
                printf 'Post-reregistration live-role restoration/verification failed (rc=%s); retaining %s and %s.\n' "$sup_ed_rc" "$txn_file" "$rec_sup_roles_file" >&2
            fi
        else
            all_post_ok=false
            printf 'Persisted live-role snapshot %s is missing, malformed, or unbound; retaining %s.\n' "${rec_sup_roles_file:-<empty>}" "$txn_file" >&2
        fi
    fi

    # B22-03, B23-10, B32-09, B05 & R41 F-06: If repair_in_progress was still active after quiescence WITHOUT a
    # change ledger, require explicit persisted snapshot metadata + digest (ql-domain-before.meta.json),
    # verify live Quick Look preferences, verify live extension election, AND reconcile any hijacked
    # pre-registration default Markdown editors (only after re-registration has completed!).
    if [ "$rec_repair_in_prog" = "true" ] && { [ -z "$rec_ql_ledger" ] || [ ! -f "$rec_ql_ledger" ]; }; then
        local rip_sup_rc=0
        ql_rollback_superseded_by_later_commit "$rec_ql_base_seq" "$rec_ql_base_epoch" || rip_sup_rc=$?
        if [ "$rip_sup_rc" -eq 0 ] && [ "$rec_rereg_p" != "true" ]; then
            rec_repair_in_prog="false"
        elif [ "$rip_sup_rc" -eq 2 ] || [ "$rec_rereg_p" = "true" ]; then
            all_post_ok=false
        elif [ -n "$rec_ql_work" ] && _verify_vendor_replay_work_dir "$rec_ql_work"; then
            local rip_prefs_ok=false
            local rip_elec_ok=false
            local rip_editors_ok=false
            local rip_ed_rc=0
            reconcile_interrupted_editor_state "$rec_ql_work" "" "true" "${rec_rb_slot:-}" || rip_ed_rc=$?
            if [ "$rip_ed_rc" -eq 125 ]; then
                unresolved_child_ownership=true
                keep_work_on_exit=true
                return 125
            elif [ "$rip_ed_rc" -eq 0 ]; then
                rip_editors_ok=true
                rec_editors_p="false"
            else
                rec_editors_p="true"
                all_post_ok=false
            fi
            local rip_live_plist="$rec_ql_work/ql-domain-after.plist"
            local rip_live_err="$rec_ql_work/ql-domain-after.err"
            local rip_snap_meta="$rec_ql_work/ql-domain-before.meta.json"
            local rip_snap_state="unknown"
            local rip_snap_sha=""
            if [ -f "$rip_snap_meta" ] && [ ! -L "$rip_snap_meta" ]; then
                local meta_parsed=""
                meta_parsed=$(/usr/bin/perl -MJSON::PP -e '
                    my ($p) = @ARGV;
                    open(my $fh, "<:raw", $p) or exit 1;
                    my $raw = do { local $/; <$fh> };
                    close($fh);
                    my $obj = eval { JSON::PP->new->utf8->decode($raw) };
                    exit 1 unless ref($obj) eq "HASH";
                    my $st = $obj->{state};
                    exit 1 unless defined($st) && !ref($st) && ($st eq "present" || $st eq "absent");
                    my $sha = "";
                    if ($st eq "present") {
                        $sha = $obj->{plist_sha256};
                        exit 1 unless defined($sha) && !ref($sha) && $sha =~ /\A[0-9a-f]{64}\z/;
                    }
                    print "$st $sha\n";
                ' -- "$rip_snap_meta" 2>/dev/null || echo "corrupt ")
                read -r rip_snap_state rip_snap_sha <<<"$meta_parsed"
            elif [ -f "$rec_ql_work/ql-domain-before.plist" ] && [ ! -L "$rec_ql_work/ql-domain-before.plist" ]; then
                # Legacy journal created before ql-domain-before.meta.json existed: allow comparison
                # ONLY when ql-domain-before.plist is actually present on disk! Never treat missing
                # plist as evidence of prior absence (B32-09).
                rip_snap_state="present_legacy"
            fi

            local rip_exp_rc=0
            run_bounded_cmd "$rip_live_err" "$defaults_bin" export "$ql_domain" "$rip_live_plist" || rip_exp_rc=$?
            if [ "$rip_exp_rc" -eq 125 ]; then
                unresolved_child_ownership=true
                keep_work_on_exit=true
                printf 'Interrupted repair Quick Look preference export left unresolved child ownership (rc=125); retaining %s and %s.\n' "$rec_ql_work" "$txn_file" >&2
                return 125
            fi
            local rip_check_rc=0
            if [ "$rip_snap_state" = "present" ] || [ "$rip_snap_state" = "present_legacy" ]; then
                local plist_digest_ok=true
                if [ ! -f "$rec_ql_work/ql-domain-before.plist" ] || [ -L "$rec_ql_work/ql-domain-before.plist" ]; then
                    plist_digest_ok=false
                elif [ "$rip_snap_state" = "present" ]; then
                    local actual_snap_sha=""
                    actual_snap_sha=$(/usr/bin/perl -MDigest::SHA=sha256_hex -e '
                        open(my $fh, "<:raw", $ARGV[0]) or exit 1;
                        local $/; my $d = <$fh>; close($fh);
                        print sha256_hex($d);
                    ' -- "$rec_ql_work/ql-domain-before.plist" 2>/dev/null || true)
                    if [ "$actual_snap_sha" != "$rip_snap_sha" ]; then
                        plist_digest_ok=false
                    fi
                fi
                if [ "$plist_digest_ok" = true ] && [ "$rip_exp_rc" -eq 0 ]; then
                    /usr/bin/osascript -l JavaScript - "$rec_ql_work/ql-domain-before.plist" "$rip_live_plist" <<'JXA_RIP_CMP' >/dev/null 2>&1 || rip_check_rc=$?
ObjC.import('Foundation');
function run(argv) {
    var a = $.NSDictionary.dictionaryWithContentsOfFile(argv[0]);
    var b = $.NSDictionary.dictionaryWithContentsOfFile(argv[1]);
    if (!a || a.isNil() || !b || b.isNil()) throw Error('unreadable');
    var ua = ObjC.deepUnwrap(a) || {};
    var ub = ObjC.deepUnwrap(b) || {};
    if (JSON.stringify(ua.displayOrder === undefined ? null : ua.displayOrder) !== JSON.stringify(ub.displayOrder === undefined ? null : ub.displayOrder)) throw Error('order-diff');
    if (JSON.stringify(ua.userHasOrdered === undefined ? null : ua.userHasOrdered) !== JSON.stringify(ub.userHasOrdered === undefined ? null : ub.userHasOrdered)) throw Error('flag-diff');
}
JXA_RIP_CMP
                    if [ "$rip_check_rc" -eq 0 ]; then
                        rip_prefs_ok=true
                    else
                        all_post_ok=false
                        printf 'Previous repair helper exited without writing change ledger %s while Quick Look preferences differ from pre-repair snapshot; retaining %s and %s for manual resolution.\n' "${rec_ql_ledger:-<empty>}" "$rec_ql_work" "$txn_file" >&2
                    fi
                else
                    all_post_ok=false
                    printf 'Previous repair helper exited without writing change ledger %s and pre-repair Quick Look preference snapshot is missing, tampered, or incomparable (state=%s, rc=%s); retaining %s and %s.\n' "${rec_ql_ledger:-<empty>}" "$rip_snap_state" "$rip_exp_rc" "$rec_ql_work" "$txn_file" >&2
                fi
            elif [ "$rip_snap_state" = "absent" ] && [ "$rip_exp_rc" -ne 0 ] && [ -f "$rip_live_err" ] && /usr/bin/grep -qi 'does not exist' "$rip_live_err"; then
                # B32-09: Confirmed prior absence via typed metadata; verify current absence with
                # the same `defaults domains` check before counting preferences equivalent!
                local rip_dom_rc=0
                ql_domain_listed "$rec_ql_work" || rip_dom_rc=$?
                if [ "$rip_dom_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    keep_work_on_exit=true
                    printf 'Interrupted repair Quick Look domain probe left unresolved child ownership (rc=125); retaining %s and %s.\n' "$rec_ql_work" "$txn_file" >&2
                    return 125
                elif [ "$rip_dom_rc" -eq 1 ]; then
                    rip_prefs_ok=true
                else
                    all_post_ok=false
                    printf 'Previous repair helper exited without writing change ledger %s and live Quick Look domain absence could not be confirmed via defaults domains (rc=%s); retaining %s and %s.\n' "${rec_ql_ledger:-<empty>}" "$rip_dom_rc" "$rec_ql_work" "$txn_file" >&2
                fi
            else
                all_post_ok=false
                printf 'Previous repair helper exited without writing change ledger %s and typed pre-repair Quick Look preference evidence is missing or invalid (state=%s, rc=%s); retaining %s and %s.\n' "${rec_ql_ledger:-<empty>}" "$rip_snap_state" "$rip_exp_rc" "$rec_ql_work" "$txn_file" >&2
            fi
            rm -f "$rip_live_plist" "$rip_live_err" || true

            # B23-10: Also verify saved ql-election-before.json against live pluginkit election!
            local rip_elec_snap="$rec_ql_work/ql-election-before.json"
            if [ -f "$rip_elec_snap" ] && [ ! -L "$rip_elec_snap" ]; then
                local saved_prior_elec=""
                saved_prior_elec=$(/usr/bin/perl -MEncode -MJSON::PP -e '
                    my ($p) = @ARGV;
                    open(my $fh, "<:raw", $p) or exit 1;
                    my $raw = do { local $/; <$fh> };
                    close($fh);
                    my $obj = eval { JSON::PP->new->utf8->decode($raw) };
                    exit 1 unless ref($obj) eq "HASH";
                    my $pe = $obj->{priorElection};
                    exit 1 unless defined($pe) && !ref($pe);
                    print $pe;
                ' -- "$rip_elec_snap" 2>/dev/null || echo 'corrupt')
                case "$saved_prior_elec" in
                    enabled|disabled|default|absent)
                        local rip_pk_file="$rec_ql_work/ql-election-live.out"
                        local rip_pk_rc=0
                        run_bounded_cmd "$rip_pk_file" "$pluginkit_bin" -m -A -D -v -i com.xykong.Markdown.QuickLook || rip_pk_rc=$?
                        if [ "$rip_pk_rc" -eq 125 ]; then
                            unresolved_child_ownership=true
                            keep_work_on_exit=true
                            printf 'Interrupted repair Quick Look election probe left unresolved child ownership (rc=125); retaining %s and %s.\n' "$rec_ql_work" "$txn_file" >&2
                            return 125
                        fi
                        local rip_pk_out=""
                        local rip_pk_read_ok=false
                        if [ "$rip_pk_rc" -eq 0 ]; then
                            if rip_pk_out=$(read_regular_capture_file "$rip_pk_file" 2>/dev/null); then
                                rip_pk_read_ok=true
                            fi
                        fi
                        rm -f "$rip_pk_file" || true
                        if [ "$rip_pk_rc" -eq 0 ] && [ "$rip_pk_read_ok" = true ]; then
                            local rip_live_elec=""
                            rip_live_elec=$(classify_ql_election_for_target "$rip_pk_out" "$target")
                            if [ "$rip_live_elec" = "$saved_prior_elec" ]; then
                                rip_elec_ok=true
                            else
                                all_post_ok=false
                                printf 'Previous repair helper exited without writing change ledger %s while Quick Look extension election changed (prior=%s, live=%s); preserving %s and %s without blind election writes.\n' "${rec_ql_ledger:-<empty>}" "$saved_prior_elec" "$rip_live_elec" "$rec_ql_work" "$txn_file" >&2
                            fi
                        else
                            all_post_ok=false
                            printf 'Previous repair helper exited without writing change ledger %s and live Quick Look extension election could not be queried/read (rc=%s, read_ok=%s); retaining %s and %s.\n' "${rec_ql_ledger:-<empty>}" "$rip_pk_rc" "$rip_pk_read_ok" "$rec_ql_work" "$txn_file" >&2
                        fi
                        ;;
                    *)
                        all_post_ok=false
                        printf 'Previous repair helper exited without writing change ledger %s and saved Quick Look election snapshot %s is inconclusive (%s); retaining %s and %s.\n' "${rec_ql_ledger:-<empty>}" "$rip_elec_snap" "$saved_prior_elec" "$rec_ql_work" "$txn_file" >&2
                        ;;
                esac
            else
                all_post_ok=false
                printf 'Previous repair helper exited without writing change ledger %s and Quick Look election snapshot %s is missing; retaining %s and %s.\n' "${rec_ql_ledger:-<empty>}" "$rip_elec_snap" "$rec_ql_work" "$txn_file" >&2
            fi

            if [ "$rip_prefs_ok" = true ] && [ "$rip_elec_ok" = true ] && [ "$rip_editors_ok" = true ]; then
                rec_repair_in_prog="false"
            fi
        else
            all_post_ok=false
            printf 'Previous repair helper left repair_in_progress=true with missing staging evidence (%s); retaining %s.\n' "${rec_ql_work:-<empty>}" "$txn_file" >&2
        fi
        if [ "$rec_repair_in_prog" = "false" ]; then
            # R45 F-08: Always use `_checkpoint_txn_vendor` so all 21 journal fields (including
            # `rec_sup_roles_p` and `rec_sup_roles_file`) are preserved across nonterminal transitions!
            if ! _checkpoint_txn_vendor; then
                all_post_ok=false
            fi
        fi
    fi

    if [ "$rec_editors_p" = "true" ] || [ "$rec_prefs_p" = "true" ] || [ "$rec_elec_p" = "true" ]; then
        if ! _verify_vendor_replay_work_dir "$rec_ql_work"; then
            # R46 F-01: Refuse reading replay inputs or running helpers against a missing,
            # moved, symlinked, or identity-mismatched working directory!
            all_post_ok=false
            printf 'Interrupted rollback working directory %s failed stage identity/ownership verification (expected stage_dir=%s, stage_dir_id=%s); preserving replacement untouched and retaining %s.\n' "${rec_ql_work:-<empty>}" "${rec_stage_dir:-<empty>}" "${rec_stage_dir_id:-<empty>}" "$txn_file" >&2
        elif [ -n "$rec_ql_work" ] && [ -d "$rec_ql_work" ] && [ -n "$rec_ql_ledger" ] && [ -f "$rec_ql_ledger" ]; then
            # B05, F-02, R41 F-06, R43 F-04 & R44 F-01: Only reconcile and clear `editors_pending` AFTER
            # `rec_rereg_p` AND `rec_sup_roles_p` are both clear!
            if [ "$rec_rereg_p" = "true" ] || [ "$rec_sup_roles_p" = "true" ]; then
                all_post_ok=false
            elif [ "$rec_ed_sup_rc" -eq 0 ]; then
                printf 'Notice: Default Markdown editor rollback for %s superseded by a later committed installation; preserving newer user editor choice.\n' "$target" >&2
                if [ "$rec_editors_p" = "true" ]; then
                    rec_editors_p="false"
                    _checkpoint_txn_vendor || all_post_ok=false
                fi
            elif [ "$rec_ed_sup_rc" -eq 2 ]; then
                all_post_ok=false
                printf 'Could not verify user-scoped editor coordination state before rollback; retaining %s without blind editor restoration.\n' "$txn_file" >&2
            else
                local ledger_ed_rc=0
                local force_ed="false"
                if [ "$rec_rereg_ran" = "true" ] || [ "$rec_editors_p" = "true" ]; then
                    force_ed="true"
                fi
                reconcile_interrupted_editor_state "$rec_ql_work" "$rec_ql_ledger" "false" "${rec_rb_slot:-}" "$force_ed" || ledger_ed_rc=$?
                if [ "$ledger_ed_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    keep_work_on_exit=true
                    return 125
                elif [ "$ledger_ed_rc" -eq 0 ]; then
                    if [ "$rec_editors_p" = "true" ]; then
                        rec_editors_p="false"
                        _checkpoint_txn_vendor || all_post_ok=false
                    fi
                else
                    rec_editors_p="true"
                    all_post_ok=false
                fi
            fi
            # B17-05, B20-05 & R44 F-06: Pass replay paths explicitly without mutating global $work,
            # short-circuit immediately on exit 125 (unresolved child ownership), and treat malformed
            # ledgers (rc=65) as incomplete recovery!
            if [ "$rec_prefs_p" = "true" ]; then
                local kp_rc=0
                restore_ql_keys_if_changed "$rec_ql_work" "$rec_ql_ledger" "$rec_ql_work/ql-domain-before.plist" "ok" "$rec_ql_base_seq" "$rec_ql_base_epoch" || kp_rc=$?
                if [ "$kp_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    keep_work_on_exit=true
                    printf 'Interrupted rollback Quick Look preference restoration left unresolved child ownership (rc=125); retaining %s and %s.\n' "$rec_ql_work" "$txn_file" >&2
                    return 125
                elif [ "$kp_rc" -eq 0 ]; then
                    rec_prefs_p="false"
                    # B22-05: Checkpoint cleared ql_prefs_pending immediately BEFORE election rollback!
                    if ! _checkpoint_txn_vendor; then
                        all_post_ok=false
                        printf 'Failed to checkpoint completed preference recovery in %s; retaining recovery state.\n' "$txn_file" >&2
                    fi
                elif [ "$kp_rc" -eq 65 ]; then
                    all_post_ok=false
                    printf 'Interrupted rollback Quick Look preference ledger %s is malformed or unusable (rc=65); retaining %s and %s untouched without blind writes.\n' "$rec_ql_ledger" "$rec_ql_work" "$txn_file" >&2
                else
                    all_post_ok=false
                    printf 'Interrupted rollback Quick Look preference restoration failed (rc=%s); retaining %s.\n' "$kp_rc" "$txn_file" >&2
                fi
            fi
            if [ "$rec_elec_p" = "true" ]; then
                local ep_rc=0
                restore_ql_election_if_changed "$rec_ql_work" "$rec_ql_ledger" "$rec_ql_base_seq" "$rec_ql_base_epoch" || ep_rc=$?
                if [ "$ep_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    keep_work_on_exit=true
                    printf 'Interrupted rollback Quick Look election restoration left unresolved child ownership (rc=125); retaining %s and %s.\n' "$rec_ql_work" "$txn_file" >&2
                    return 125
                elif [ "$ep_rc" -eq 0 ]; then
                    rec_elec_p="false"
                    _checkpoint_txn_vendor || all_post_ok=false
                elif [ "$ep_rc" -eq 65 ]; then
                    all_post_ok=false
                    printf 'Interrupted rollback Quick Look election ledger %s is malformed or unusable (rc=65); retaining %s and %s untouched without blind writes.\n' "$rec_ql_ledger" "$rec_ql_work" "$txn_file" >&2
                else
                    all_post_ok=false
                    printf 'Interrupted rollback Quick Look election restoration failed (rc=%s); retaining %s.\n' "$ep_rc" "$txn_file" >&2
                fi
            fi
        elif [ "$rec_editors_p" = "true" ] && [ -n "$rec_ql_work" ] && [ -d "$rec_ql_work" ] && [ -f "$rec_ql_work/editor-state-before.json" ]; then
            if [ "$rec_rereg_p" = "true" ] || [ "$rec_sup_roles_p" = "true" ]; then
                all_post_ok=false
            elif [ "$rec_ed_sup_rc" -eq 0 ]; then
                printf 'Notice: Default Markdown editor rollback for %s superseded by a later committed installation; preserving newer user editor choice.\n' "$target" >&2
                rec_editors_p="false"
            elif [ "$rec_ed_sup_rc" -eq 2 ]; then
                all_post_ok=false
                printf 'Could not verify user-scoped editor coordination state before rollback; retaining %s without blind editor restoration.\n' "$txn_file" >&2
            else
                local flat_ed_rc=0
                reconcile_interrupted_editor_state "$rec_ql_work" "" "true" "${rec_rb_slot:-}" || flat_ed_rc=$?
                if [ "$flat_ed_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    keep_work_on_exit=true
                    return 125
                elif [ "$flat_ed_rc" -eq 0 ]; then
                    rec_editors_p="false"
                else
                    all_post_ok=false
                fi
            fi
            if [ "$rec_prefs_p" = "true" ] || [ "$rec_elec_p" = "true" ]; then
                all_post_ok=false
                printf 'Interrupted rollback Quick Look ledger missing (%s); retaining %s.\n' "${rec_ql_ledger:-<empty>}" "$txn_file" >&2
            fi
        else
            all_post_ok=false
            printf 'Interrupted rollback Quick Look ledger missing (%s); retaining %s.\n' "${rec_ql_ledger:-<empty>}" "$txn_file" >&2
        fi
    fi

    # F-02, R41 F-06 & R44 F-01: Retain rollback slot helper binary until `rec_rereg_p`, `rec_sup_roles_p`,
    # `rec_editors_p`, and `rec_repair_in_prog` are ALL verified cleared!
    if [ "$rec_rereg_p" != "true" ] && [ "$rec_sup_roles_p" != "true" ] && [ "$rec_editors_p" != "true" ] && [ "$rec_repair_in_prog" != "true" ] && [ -n "$rec_rb_slot" ] && { [ -e "$rec_rb_slot" ] || [ -L "$rec_rb_slot" ]; }; then
        local rb_slot_pdir2
        rb_slot_pdir2=$(/usr/bin/dirname "$rec_rb_slot")
        local rb_slot_pid2=""
        [ "$rb_slot_pdir2" = "$rec_stage_dir" ] && rb_slot_pid2="$rec_stage_dir_id"
        if ! remove_verified_bundle_quarantined "$rec_rb_slot" "$rec_staged_id" "$rb_slot_pdir2" "$rb_slot_pid2"; then
            all_post_ok=false
            printf 'Refusing to remove rollback slot %s: quarantined identity verification failed (expected staged_id=%s); preserving %s and %s untouched.\n' "$rec_rb_slot" "${rec_staged_id:-empty}" "$rec_rb_slot" "$txn_file" >&2
        fi
    fi

    if [ "$all_post_ok" = true ] && [ "$rec_rereg_p" = "false" ] && [ "$rec_prefs_p" = "false" ] && [ "$rec_elec_p" = "false" ] && [ "$rec_editors_p" = "false" ] && [ "$rec_repair_in_prog" = "false" ] && [ "$rec_sup_roles_p" = "false" ]; then
        # B20-01: Persist and read back a terminal rollback record with all pending flags cleared
        # BEFORE deleting any staging directory or replay inputs! Retain inputs on persistence failure.
        if ! write_rollback_txn_verified "false" "false" "false" "false" \
            "$rec_backup" "$rec_backup_id" "$rec_rb_slot" "$rec_staged_id" \
            "$rec_ql_work" "$rec_ql_ledger" "$rec_uid" "$rec_init_state" "$rec_stage_dir" "$rec_stage_dir_id" "$rec_staged_path" "false" "$rec_ql_base_seq" "$rec_ql_base_epoch" "false" "false" "$rec_sup_roles_file"; then
            printf 'Failed to persist terminal rollback completion record %s; retaining %s and replay inputs.\n' "$txn_file" "${rec_stage_dir:-$rec_ql_work}" >&2
            return 1
        fi
        local clean_rc=0
        _cleanup_verified_vendor_stage_dir 0 || clean_rc=$?
        if [ "$clean_rc" -eq 3 ] || [ "$clean_rc" -eq 4 ]; then
            printf 'Owned staging cleanup failed or stage identity mismatched after rollback recovery (rc=%s); retaining cleanup journal %s.\n' "$clean_rc" "$txn_file" >&2
            return 1
        elif [ "$clean_rc" -ne 0 ]; then
            if ! record_retained_stage_audit_vendor "$txn_file" "$rec_stage_dir" "$rec_stage_dir_id" "$target" "rollback" "$clean_rc" "$rec_uid" "$rec_tx_id" "$rec_staged_id" "$rec_backup_id"; then
                printf 'Failed to persist retained-staging audit record after rollback recovery (rc=%s); retaining cleanup journal %s.\n' "$clean_rc" "$txn_file" >&2
                return 1
            fi
        fi
        if [ "${FLUX_TEST_KILL_AFTER_POST_STAGE_CLEANUP:-0}" = "1" ]; then
            kill -KILL $$
        fi
        if [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" = "1" ] || ! rm -f "$txn_file"; then
            printf 'Completed rollback recovery and persisted terminal journal %s, but failed to unlink %s; next run will retire it cleanly.\n' "$txn_file" "$txn_file" >&2
            return 1
        fi
        printf 'Completed interrupted rollback re-registration and Quick Look preference recovery.\n' >&2
        return 0
    fi
    _checkpoint_txn_vendor || true
    return 1
}

# B05: Top-level helper shared by BOTH `cleanup()` and `reconcile_interrupted_install_txn()` to
# R42 F-03: Invalidate stale pre-rollback `editorsRestored=true` inside ql-changes.json after
# rollback re-registration (`lsregister -f`) ran so live cleanup and resumed replay always perform
# a fresh role-aware reconciliation against the saved baseline.
invalidate_ledger_editors_restored() {
    local ledger_path="$1"
    [ -n "$ledger_path" ] && [ -f "$ledger_path" ] && [ ! -L "$ledger_path" ] || return 0
    /usr/bin/perl -MJSON::PP -MIO::Handle -e '
        use strict;
        use warnings;
        my ($path) = @ARGV;
        open(my $in, "<:raw", $path) or exit 1;
        local $/ = undef;
        my $raw = <$in>;
        close($in);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        exit 0 unless ref($obj) eq "HASH";
        exit 0 unless exists($obj->{editorsRestored}) && JSON::PP::is_bool($obj->{editorsRestored}) && $obj->{editorsRestored};
        $obj->{editorsRestored} = JSON::PP::false;
        my $tmp = "$path.edinv.$$";
        open(my $out, ">:raw", $tmp) or exit 1;
        print $out JSON::PP->new->utf8->canonical->encode($obj), "\n" or exit 1;
        $out->flush() and defined($out->sync()) or exit 1;
        close($out) or exit 1;
        rename($tmp, $path) or do { unlink($tmp); exit 1; };
        { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or exit 1; defined($dfh->sync()) or exit 1; close($dfh) or exit 1; }
        exit 0;
    ' -- "$ledger_path"
}

# R42 F-02: Classify whether a durable pre-repair baseline file contains any non-self handler
# (returning 0 if non-self or unreadable/fail-closed, 1 if cleanly self-only/empty).
vendor_editor_baseline_has_non_self() {
    local path="$1"
    local mode="${2:-flat}"
    [ -n "$path" ] && [ -f "$path" ] && [ ! -L "$path" ] || return 1
    local verdict=""
    verdict=$(/usr/bin/perl -MJSON::PP -e '
        use strict; use warnings;
        my ($p, $m) = @ARGV;
        open(my $fh, "<:raw", $p) or exit 2;
        local $/ = undef; my $raw = <$fh>; close($fh);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        exit 2 unless ref($obj) eq "HASH";
        my $self_id = "com.xykong.markdown";
        my $has = 0;
        if ($m eq "ledger") {
            if (exists $obj->{preEditors}) {
                exit 2 unless ref($obj->{preEditors}) eq "HASH";
                for my $v (values %{$obj->{preEditors}}) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
            }
            if (exists $obj->{preEditorRoles}) {
                exit 2 unless ref($obj->{preEditorRoles}) eq "HASH";
                for my $rm (values %{$obj->{preEditorRoles}}) {
                    exit 2 unless ref($rm) eq "HASH";
                    for my $v (values %$rm) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
                }
            }
        } elsif (exists($obj->{format}) && defined($obj->{format}) && !ref($obj->{format}) && $obj->{format} eq "role-handlers") {
            my $roles = $obj->{roles}; exit 2 unless ref($roles) eq "HASH";
            for my $rm (values %$roles) {
                exit 2 unless ref($rm) eq "HASH";
                for my $v (values %$rm) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
            }
        } else {
            for my $v (values %$obj) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
        }
        print($has ? "needs-restore\n" : "no-non-self\n");
    ' -- "$path" "$mode" 2>/dev/null || echo "needs-restore")
    [ "$verdict" != "no-non-self" ]
}

# R62 I-F17: Resolve and verify helper executable (non-symlink bundle, parent containment inside
# verified staging dir, pinned staged_id, valid FluxMarkdown bundle, non-symlink binary) before execution.
resolve_verified_vendor_helper() {
    local slot_path="${1:-}"
    local exp_staged_id="${2:-}"
    local exp_stage_dir="${3:-}"
    local exp_stage_dir_id="${4:-}"
    if [ -n "${FLUX_EDITOR_RECONCILE_BIN:-}" ] && [ -x "${FLUX_EDITOR_RECONCILE_BIN}" ]; then
        printf '%s' "$FLUX_EDITOR_RECONCILE_BIN"
        return 0
    fi
    if [ -n "$slot_path" ] && [ -d "$slot_path" ] && [ ! -L "$slot_path" ] && [ -n "$exp_staged_id" ]; then
        local slot_bin="$slot_path/Contents/MacOS/FluxMarkdown"
        local slot_id=""
        slot_id=$(/usr/bin/stat -f '%d:%i' "$slot_path" 2>/dev/null || true)
        if [ "$slot_id" = "$exp_staged_id" ] && [ -f "$slot_bin" ] && [ ! -L "$slot_bin" ] && [ -x "$slot_bin" ] && validate_flux_bundle_at_path "$slot_path"; then
            local slot_parent_ok=true
            if [ -n "$exp_stage_dir" ]; then
                if ! /usr/bin/perl -MCwd=abs_path -MFile::Basename=dirname -e '
                    my ($slot, $sdir, $sdir_id) = @ARGV;
                    my @sst = lstat($sdir);
                    exit 1 unless @sst && !-l $sdir && -d _;
                    exit 1 if defined($sdir_id) && length($sdir_id) && "$sst[0]:$sst[1]" ne $sdir_id;
                    my $sp = abs_path(dirname($slot)) // "";
                    my $sd = abs_path($sdir) // "";
                    exit 1 unless $sp ne "" && $sp eq $sd;
                    exit 0;
                ' -- "$slot_path" "$exp_stage_dir" "$exp_stage_dir_id" 2>/dev/null; then
                    slot_parent_ok=false
                fi
            fi
            if [ "$slot_parent_ok" = true ]; then
                printf '%s' "$slot_bin"
                return 0
            fi
        fi
    fi
    if [ -n "${source_app:-}" ] && [ -d "$source_app" ] && [ ! -L "$source_app" ]; then
        local src_bin="$source_app/Contents/MacOS/FluxMarkdown"
        if [ -f "$src_bin" ] && [ ! -L "$src_bin" ] && [ -x "$src_bin" ]; then
            printf '%s' "$src_bin"
            return 0
        fi
    fi
    if [ -n "${target:-}" ] && [ -d "$target" ] && [ ! -L "$target" ]; then
        local tgt_bin="$target/Contents/MacOS/FluxMarkdown"
        if [ -f "$tgt_bin" ] && [ ! -L "$tgt_bin" ] && [ -x "$tgt_bin" ]; then
            printf '%s' "$tgt_bin"
            return 0
        fi
    fi
    return 1
}

# reconcile interrupted default Markdown editor takeovers from `ql-changes.json` or durable
# `editor-state-before.json` using stock macOS `/usr/bin/perl` + native `--reconcile-editor-state`.
reconcile_interrupted_editor_state() {
    local ed_work="$1"
    local ed_ledger="$2"
    local ed_require_file="$3"
    local ed_rb_slot="${4:-}"
    local ed_force_reconcile="${5:-false}"
    local ed_override_baseline_file="${6:-}"
    local ed_exp_staged_id="${7:-${rec_staged_id:-${staged_object_id:-}}}"
    local ed_exp_stage_dir="${8:-${rec_stage_dir:-${work:-}}}"
    local ed_exp_stage_dir_id="${9:-${rec_stage_dir_id:-${work_dir_id:-}}}"
    local ed_baseline_file=""
    local ed_mode=""
    if [ -n "$ed_override_baseline_file" ] && [ -f "$ed_override_baseline_file" ] && [ ! -L "$ed_override_baseline_file" ]; then
        ed_baseline_file="$ed_override_baseline_file"
        ed_mode="flat"
    elif [ -n "$ed_ledger" ] && [ -f "$ed_ledger" ] && [ ! -L "$ed_ledger" ]; then
        ed_baseline_file="$ed_ledger"
        ed_mode="ledger"
    elif [ -n "$ed_work" ] && [ -f "$ed_work/editor-state-before.json" ] && [ ! -L "$ed_work/editor-state-before.json" ]; then
        ed_baseline_file="$ed_work/editor-state-before.json"
        ed_mode="flat"
    else
        if [ "$ed_require_file" = "true" ]; then
            printf 'Previous repair helper left repair_in_progress=true without durable editor-state baseline (%s); retaining %s.\n' "${ed_work:-<empty>}" "$txn_file" >&2
            return 1
        fi
        return 0
    fi

    local ed_companion=""
    if [ "$ed_mode" = "ledger" ] && [ -n "$ed_work" ] && [ -f "$ed_work/editor-state-before.json" ] && [ ! -L "$ed_work/editor-state-before.json" ]; then
        ed_companion="$ed_work/editor-state-before.json"
    fi

    local ed_check=""
    if ! ed_check=$(/usr/bin/perl -MJSON::PP -e '
        use strict;
        use warnings;
        my ($path, $mode, $force, $companion) = @ARGV;
        open(my $fh, "<:raw", $path) or exit 2;
        local $/ = undef;
        my $raw = <$fh>;
        close($fh);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        exit 2 unless ref($obj) eq "HASH";
        my $self_id = "com.xykong.markdown";
        my $valid_role_map = sub {
            my ($roles) = @_;
            return 0 unless ref($roles) eq "HASH";
            for my $uti (keys %$roles) {
                return 0 unless defined($uti) && length($uti) > 0;
                my $rm = $roles->{$uti};
                return 0 unless ref($rm) eq "HASH";
                for my $rk (keys %$rm) {
                    return 0 unless $rk eq "all" || $rk eq "viewer" || $rk eq "editor";
                    my $v = $rm->{$rk};
                    return 0 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                }
            }
            return 1;
        };
        my $role_map_has_non_self = sub {
            my ($roles) = @_;
            for my $rm (values %$roles) {
                for my $v (values %$rm) {
                    return 1 if length($v) > 0 && lc($v) ne $self_id;
                }
            }
            return 0;
        };
        if ($mode eq "ledger") {
            if (exists $obj->{editorsRestored}) {
                if (!JSON::PP::is_bool($obj->{editorsRestored})) {
                    exit 2;
                }
                if ($force ne "true" && $obj->{editorsRestored}) {
                    print "done\n";
                    exit 0;
                }
            } elsif (!exists($obj->{preEditorRoles}) && !exists($obj->{preEditors})) {
                print "legacy-none\n";
                exit 0;
            }
            my $has_non_self = 0;
            my $use_companion_roles = 0;
            if (exists $obj->{preEditors}) {
                exit 2 unless ref($obj->{preEditors}) eq "HASH";
                for my $v (values %{$obj->{preEditors}}) {
                    exit 2 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                    $has_non_self = 1 if length($v) > 0 && lc($v) ne $self_id;
                }
            }
            if (exists $obj->{preEditorRoles}) {
                exit 2 unless $valid_role_map->($obj->{preEditorRoles});
                $has_non_self = 1 if $role_map_has_non_self->($obj->{preEditorRoles});
            } elsif (defined($companion) && length($companion) > 0) {
                # R43 F-06: Select and validate the richer role-handlers companion snapshot BEFORE
                # classifying restoration needs even when ledger preEditors is empty or self-only!
                open(my $cfh, "<:raw", $companion) or exit 2;
                local $/ = undef;
                my $craw = <$cfh>;
                close($cfh);
                my $cobj = eval { JSON::PP->new->utf8->decode($craw) };
                exit 2 unless ref($cobj) eq "HASH";
                if (exists($cobj->{format}) && defined($cobj->{format}) && !ref($cobj->{format}) && $cobj->{format} eq "role-handlers") {
                    my $csv = $cobj->{schemaVersion};
                    exit 2 unless defined($csv) && !ref($csv) && !JSON::PP::is_bool($csv) && $csv == 1;
                    exit 2 unless $valid_role_map->($cobj->{roles});
                    $use_companion_roles = 1;
                    $has_non_self = 1 if $role_map_has_non_self->($cobj->{roles});
                } elsif (exists($cobj->{preEditorRoles})) {
                    exit 2 unless $valid_role_map->($cobj->{preEditorRoles});
                    $use_companion_roles = 1;
                    $has_non_self = 1 if $role_map_has_non_self->($cobj->{preEditorRoles});
                } else {
                    for my $v (values %$cobj) {
                        exit 2 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                        $has_non_self = 1 if length($v) > 0 && lc($v) ne $self_id;
                    }
                }
            } elsif (!exists($obj->{preEditors})) {
                print "legacy-none\n";
                exit 0;
            }
            if ($has_non_self) {
                print($use_companion_roles ? "needs-restore-companion\n" : "needs-restore\n");
            } else {
                print "no-non-self\n";
            }
            exit 0;
        }
        my $has_non_self = 0;
        # R41 F-07: Support BOTH schemaVersion 1 role-handlers snapshots AND legacy flat maps!
        if (exists($obj->{format}) && defined($obj->{format}) && !ref($obj->{format}) && $obj->{format} eq "role-handlers") {
            my $sv = $obj->{schemaVersion};
            exit 2 unless defined($sv) && !ref($sv) && !JSON::PP::is_bool($sv) && $sv == 1;
            exit 2 unless $valid_role_map->($obj->{roles});
            $has_non_self = $role_map_has_non_self->($obj->{roles});
            print($has_non_self ? "needs-restore\n" : "no-non-self\n");
            exit 0;
        }
        for my $v (values %$obj) {
            exit 2 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
            $has_non_self = 1 if length($v) > 0 && lc($v) ne $self_id;
        }
        print($has_non_self ? "needs-restore\n" : "no-non-self\n");
        exit 0;
    ' -- "$ed_baseline_file" "$ed_mode" "$ed_force_reconcile" "$ed_companion" 2>/dev/null); then
        printf 'Pre-registration editor baseline %s is malformed or unreadable; retaining %s.\n' "$ed_baseline_file" "$txn_file" >&2
        return 1
    fi

    if [ "$ed_check" = "done" ]; then
        return 0
    fi
    if [ "$ed_check" = "legacy-none" ]; then
        if [ -n "$ed_work" ] && [ -f "$ed_work/editor-state-before.json" ] && [ ! -L "$ed_work/editor-state-before.json" ]; then
            reconcile_interrupted_editor_state "$ed_work" "" "true" "$ed_rb_slot" "$ed_force_reconcile"
            return $?
        fi
        return 0
    fi

    if [ "$ed_check" = "needs-restore" ] || [ "$ed_check" = "needs-restore-companion" ]; then
        # R42 F-07 & R62 I-F17: Prefer verified CURRENT helper (explicit override -> identity-verified
        # retained rollback slot -> verified source bundle) BEFORE falling back to restored target!
        local helper_bin=""
        helper_bin=$(resolve_verified_vendor_helper "$ed_rb_slot" "$ed_exp_staged_id" "$ed_exp_stage_dir" "$ed_exp_stage_dir_id" || true)
        if [ -z "$helper_bin" ]; then
            printf 'Cannot reconcile interrupted default Markdown editor changes: no verified FluxMarkdown helper binary available; retaining %s.\n' "$txn_file" >&2
            return 1
        fi
        # R42 F-03 & R43 F-06: Use the richer validated role-handlers companion snapshot whenever selected.
        local effective_baseline="$ed_baseline_file"
        if [ "$ed_check" = "needs-restore-companion" ] && [ -n "$ed_companion" ]; then
            effective_baseline="$ed_companion"
        fi
        # R46 F-01 & F-14: Keep all capture files inside a private temporary directory (never
        # writing inside `$ed_work`), take a pre-write live-role snapshot, enforce strict typed
        # JSON strings via `B::SVf_POK` (rejecting numbers like `17`), and require exact readback
        # of saved values for roles that required a write while preserving verified third-party choices!
        local ed_cap_tmp=""
        ed_cap_tmp=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-vendor-ed-rec.XXXXXX")
        local want_roles=false
        if /usr/bin/perl -MB -MJSON::PP -e '
            use strict; use warnings;
            my ($p) = @ARGV;
            open(my $f, "<:raw", $p) or exit 1; local $/ = undef; my $o = eval { JSON::PP->new->utf8->decode(<$f>) }; close($f);
            exit 0 if ref($o) eq "HASH" && ((defined($o->{format}) && !ref($o->{format}) && $o->{format} eq "role-handlers") || exists($o->{preEditorRoles}));
            exit 1;
        ' -- "$effective_baseline" 2>/dev/null; then
            want_roles=true
        fi
        local pre_out="$ed_cap_tmp/editor-precheck.out"
        local pre_err="$ed_cap_tmp/editor-precheck.err"
        local pre_rc=0
        if [ "$want_roles" = true ]; then
            run_bounded_cmd_streams "$pre_out" "$pre_err" "$helper_bin" --default-md-roles || pre_rc=$?
        else
            run_bounded_cmd_streams "$pre_out" "$pre_err" "$helper_bin" --default-md-state || pre_rc=$?
        fi
        if [ "$pre_rc" -eq 125 ]; then
            unresolved_child_ownership=true
            keep_work_on_exit=true
            return 125
        fi
        if [ "$pre_rc" -ne 0 ] || [ ! -s "$pre_out" ]; then
            rm -rf "$ed_cap_tmp" || true
            printf 'Pre-reconciliation default Markdown editor capture failed (helper=%s, pre_rc=%s); retaining %s.\n' "$helper_bin" "$pre_rc" "$txn_file" >&2
            return 1
        fi
        local ed_out="$ed_cap_tmp/editor-reconcile.out"
        local ed_err="$ed_cap_tmp/editor-reconcile.err"
        local ed_rc=0
        if [ "$ql_native_repair_lock_acquired" = true ]; then
            FLUX_QL_GLOBAL_LOCK_INHERITED_FD=7 run_bounded_cmd_streams "$ed_out" "$ed_err" "$helper_bin" --reconcile-editor-state "$effective_baseline" || ed_rc=$?
        else
            run_bounded_cmd_streams "$ed_out" "$ed_err" "$helper_bin" --reconcile-editor-state "$effective_baseline" || ed_rc=$?
        fi
        if [ -s "$ed_err" ]; then
            cat "$ed_err" >&2
        fi
        if [ "$ed_rc" -eq 125 ]; then
            unresolved_child_ownership=true
            keep_work_on_exit=true
            return 125
        fi
        if [ "$ed_rc" -ne 0 ]; then
            rm -rf "$ed_cap_tmp" || true
            printf 'Interrupted default Markdown editor restoration failed (rc=%s); retaining %s.\n' "$ed_rc" "$txn_file" >&2
            return 1
        fi
        # R42 F-07, R43 F-07 & R46 F-14: Postcondition readback — require strict typed JSON
        # strings (never numbers/bools) AND exact before-and-after verification!
        local post_out="$ed_cap_tmp/editor-postcheck.out"
        local post_err="$ed_cap_tmp/editor-postcheck.err"
        local post_rc=0
        if [ "$want_roles" = true ]; then
            run_bounded_cmd_streams "$post_out" "$post_err" "$helper_bin" --default-md-roles || post_rc=$?
        else
            run_bounded_cmd_streams "$post_out" "$post_err" "$helper_bin" --default-md-state || post_rc=$?
        fi
        if [ "$post_rc" -eq 125 ]; then
            unresolved_child_ownership=true
            keep_work_on_exit=true
            return 125
        fi
        local post_ok=false
        if [ "$post_rc" -eq 0 ] && [ -s "$post_out" ]; then
            if /usr/bin/perl -MJSON::PP -e '
                use strict; use warnings;
                use B ();
                my ($base_p, $live_p, $want_roles, $pre_p) = @ARGV;
                open(my $bf, "<:raw", $base_p) or exit 1; local $/ = undef; my $base = eval { JSON::PP->new->utf8->decode(<$bf>) }; close($bf);
                open(my $lf, "<:raw", $live_p) or exit 1; my $live = eval { JSON::PP->new->utf8->decode(<$lf>) }; close($lf);
                my $has_pre = (defined($pre_p) && length($pre_p)) ? 1 : 0;
                my $before;
                if ($has_pre) {
                    open(my $pf, "<:raw", $pre_p) or exit 1; $before = eval { JSON::PP->new->utf8->decode(<$pf>) }; close($pf);
                    exit 1 unless ref($before) eq "HASH";
                }
                exit 1 unless ref($base) eq "HASH" && ref($live) eq "HASH";
                my $self_id = "com.xykong.markdown";
                my $is_json_str = sub {
                    my ($v) = @_;
                    return 0 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                    return (B::svref_2object(\$v)->FLAGS & B::SVf_POK) ? 1 : 0;
                };
                my $is_valid_non_self_bid = sub {
                    my ($v) = @_;
                    return 0 unless $is_json_str->($v);
                    (my $t = $v) =~ s/^\s+|\s+$//g;
                    return 0 unless length($t) > 0;
                    return 0 if lc($t) eq $self_id;
                    return 1;
                };
                my $check_pair = sub {
                    my ($sv, $prev, $got) = @_;
                    return 0 unless $is_valid_non_self_bid->($got);
                    return 1 unless $has_pre;
                    (my $sv_t = $sv) =~ s/^\s+|\s+$//g;
                    (my $got_t = $got) =~ s/^\s+|\s+$//g;
                    if (defined($prev) && $is_valid_non_self_bid->($prev)) {
                        (my $prev_t = $prev) =~ s/^\s+|\s+$//g;
                        return (lc($got_t) eq lc($prev_t) || lc($got_t) eq lc($sv_t)) ? 1 : 0;
                    }
                    # Role was self or missing/empty before reconcile: require exact saved value!
                    return (lc($got_t) eq lc($sv_t)) ? 1 : 0;
                };
                if ($want_roles eq "true") {
                    my @check_objs = $has_pre ? ($before, $live) : ($live);
                    for my $obj (@check_objs) {
                        exit 1 unless $is_json_str->($obj->{format}) && $obj->{format} eq "role-handlers";
                        my $sv_o = $obj->{schemaVersion};
                        exit 1 unless defined($sv_o) && !ref($sv_o) && !JSON::PP::is_bool($sv_o) && !(B::svref_2object(\$sv_o)->FLAGS & B::SVf_POK) && $sv_o == 1;
                        exit 1 unless ref($obj->{roles}) eq "HASH";
                        for my $lk (keys %$obj) {
                            exit 1 unless $lk eq "format" || $lk eq "schemaVersion" || $lk eq "roles";
                        }
                    }
                    my $saved_roles = exists($base->{preEditorRoles}) ? $base->{preEditorRoles} : $base->{roles};
                    exit 1 unless ref($saved_roles) eq "HASH";
                    my $before_roles = $has_pre ? $before->{roles} : undef;
                    my $live_roles = $live->{roles};
                    for my $uti (keys %$saved_roles) {
                        my $srm = $saved_roles->{$uti};
                        next unless ref($srm) eq "HASH";
                        for my $rk (keys %$srm) {
                            my $sv = $srm->{$rk};
                            next unless $is_valid_non_self_bid->($sv);
                            exit 1 unless exists($live_roles->{$uti}) && ref($live_roles->{$uti}) eq "HASH";
                            my $lrm = $live_roles->{$uti};
                            exit 1 unless exists($lrm->{$rk});
                            my $pv;
                            if ($has_pre) {
                                if (exists($before_roles->{$uti})) {
                                    exit 1 unless ref($before_roles->{$uti}) eq "HASH";
                                    my $brm = $before_roles->{$uti};
                                    $pv = exists($brm->{$rk}) ? $brm->{$rk} : undef;
                                    exit 1 if defined($pv) && !$is_json_str->($pv);
                                }
                            }
                            exit 1 unless $check_pair->($sv, $pv, $lrm->{$rk});
                        }
                    }
                    exit 0;
                } else {
                    my $saved_flat = exists($base->{preEditors}) ? $base->{preEditors} : $base;
                    exit 1 unless ref($saved_flat) eq "HASH";
                    for my $uti (keys %$saved_flat) {
                        my $sv = $saved_flat->{$uti};
                        next unless $is_valid_non_self_bid->($sv);
                        exit 1 unless exists($live->{$uti});
                        my $pv;
                        if ($has_pre) {
                            $pv = exists($before->{$uti}) ? $before->{$uti} : undef;
                            exit 1 if defined($pv) && !$is_json_str->($pv);
                        }
                        exit 1 unless $check_pair->($sv, $pv, $live->{$uti});
                    }
                    exit 0;
                }
            ' -- "$effective_baseline" "$post_out" "$want_roles" "$pre_out" 2>/dev/null; then
                post_ok=true
            fi
        fi
        rm -rf "$ed_cap_tmp" || true
        if [ "$post_ok" != true ]; then
            printf 'Post-reconciliation default Markdown editor verification failed (helper=%s, post_rc=%s); retaining %s.\n' "$helper_bin" "$post_rc" "$txn_file" >&2
            return 1
        fi
    fi

    if [ "$ed_mode" = "ledger" ]; then
        if ! /usr/bin/perl -MJSON::PP -MIO::Handle -e '
            use strict;
            use warnings;
            my ($path) = @ARGV;
            open(my $in, "<:raw", $path) or exit 1;
            local $/ = undef;
            my $raw = <$in>;
            close($in);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            exit 1 unless ref($obj) eq "HASH";
            $obj->{editorsRestored} = JSON::PP::true;
            my $tmp = "$path.edckpt.$$";
            open(my $out, ">:raw", $tmp) or exit 1;
            print $out JSON::PP->new->utf8->canonical->encode($obj), "\n" or exit 1;
            $out->flush() and defined($out->sync()) or exit 1;
            close($out) or exit 1;
            rename($tmp, $path) or do { unlink($tmp); exit 1; };
            { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($path), Fcntl::O_RDONLY()) or exit 1; defined($dfh->sync()) or exit 1; close($dfh) or exit 1; }
            exit 0;
        ' -- "$ed_baseline_file"; then
            printf 'Failed to persist editorsRestored=true checkpoint in %s; retaining %s.\n' "$ed_baseline_file" "$txn_file" >&2
            return 1
        fi
    fi
    return 0
}

# Classify domain presence distinctly into ok / absent / failed using bounded command execution (B11-05, B14-12).
ql_domain_listed() {
    local dom_dir="${1:-$work}"
    local dom_file="$dom_dir/ql-domains-snap.out"
    local dom_rc=0
    run_bounded_cmd "$dom_file" "$defaults_bin" domains || dom_rc=$?
    if [ "$dom_rc" -eq 125 ]; then
        return 125
    fi
    if [ "$dom_rc" -ne 0 ] || [ ! -f "$dom_file" ]; then
        rm -f "$dom_file" || true
        return 2
    fi
    local domains_out=""
    domains_out=$(cat "$dom_file" 2>/dev/null || true)
    rm -f "$dom_file" || true
    printf '%s\n' "$domains_out" | /usr/bin/tr ',' '\n' | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | /usr/bin/grep -Fxq "$ql_domain"
}

write_ql_snapshot_meta() {
    local meta_state="$1"
    local plist_path="${2:-}"
    local meta_out="$work/ql-domain-before.meta.json"
    /usr/bin/perl -MDigest::SHA=sha256_hex -MJSON::PP -MIO::Handle -MFile::Basename=dirname -e '
        my ($out, $st, $plist) = @ARGV;
        my %obj = (schema_version => 1, state => $st);
        if ($st eq "present") {
            open(my $pfh, "<:raw", $plist) or die "cannot read $plist: $!\n";
            local $/; my $bytes = <$pfh>; close($pfh);
            $obj{plist_sha256} = sha256_hex($bytes);
        }
        my $tmp = "$out.tmp.$$";
        open(my $fh, ">:raw", $tmp) or die "cannot write $tmp: $!\n";
        print $fh JSON::PP->new->utf8->canonical->encode(\%obj), "\n" or die "write failed: $!\n";
        $fh->flush() and defined($fh->sync()) or die "sync failed: $!\n";
        close($fh) or die "close failed: $!\n";
        rename($tmp, $out) or do { unlink($tmp); die "rename failed: $!\n"; };
        my $pdir = dirname($out);
        opendir(my $dh, $pdir) or die "opendir $pdir failed: $!\n";
        my $dfd = fileno($dh);
        if (!defined($dfd)) { closedir($dh); die "fileno $pdir failed\n"; }
        open(my $dfh, "<&", $dfd) or do { my $e = $!; closedir($dh); die "dup $pdir failed: $e\n"; };
        my $dsync = defined($dfh->sync());
        my $se = $!;
        close($dfh);
        closedir($dh);
        die "dir sync $pdir failed: $se\n" unless $dsync;
    ' -- "$meta_out" "$meta_state" "$plist_path"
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
    # B14-12: Propagate supervisor rc=125 immediately BEFORE inspecting export output or querying domains!
    if [ "$export_rc" -eq 125 ]; then
        unresolved_child_ownership=true
        keep_work_on_exit=true
        return 125
    fi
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
        write_ql_snapshot_meta "present" "$ql_snap_plist" || return 1
        return 0
    fi

    # Distinguish a genuinely absent domain from a transient/permission export failure (propagating rc=125 immediately, B14-12).
    if printf '%s\n' "$export_err" | /usr/bin/grep -qi 'does not exist'; then
        local listed_rc=0
        ql_domain_listed "$work" || listed_rc=$?
        if [ "$listed_rc" -eq 125 ]; then
            unresolved_child_ownership=true
            keep_work_on_exit=true
            return 125
        fi
        if [ "$listed_rc" -eq 1 ]; then
            ql_snapshot_state="absent"
            write_ql_snapshot_meta "absent" || return 1
            return 0
        fi
    fi

    printf 'Failed to snapshot Quick Look preferences (%s): %s\n' "$ql_domain" "${export_err:-exit $export_rc}" >&2
    return 1
}

restore_ql_keys_if_changed() {
    local active_work="${1:-${work:-}}"
    local ledger_file="${2:-$active_work/ql-changes.json}"
    local active_snap_plist="${3:-${ql_snap_plist:-}}"
    local active_snap_state="${4:-${ql_snapshot_state:-}}"
    local base_commit_seq=""
    local base_commit_epoch=""
    if [ "$#" -ge 5 ]; then
        base_commit_seq="$5"
    else
        base_commit_seq="${ql_base_commit_seq:-}"
    fi
    if [ "$#" -ge 6 ]; then
        base_commit_epoch="$6"
    else
        base_commit_epoch="${ql_base_commit_epoch:-}"
    fi
    if [ "$active_snap_state" != "ok" ] && [ "$active_snap_state" != "absent" ]; then
        printf '%s\n' 'Warning: skipping Quick Look preference rollback because initial snapshot state is unavailable.' >&2
        return 1
    fi
    if { [ -n "$base_commit_seq" ] || [ -n "$base_commit_epoch" ]; } && declare -F ql_rollback_superseded_by_later_commit >/dev/null 2>&1; then
        local sup_rc=0
        ql_rollback_superseded_by_later_commit "$base_commit_seq" "$base_commit_epoch" || sup_rc=$?
        if [ "$sup_rc" -eq 0 ]; then
            return 0
        elif [ "$sup_rc" -eq 2 ]; then
            return 1
        fi
    fi

    local restore_rc=0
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
        local unresolved_marker="$active_work/.unresolved-child-ownership"
        rm -f "$unresolved_marker" || true
        local jxa_rc=0
        /usr/bin/osascript -l JavaScript - "$defaults_bin" "$ql_domain" "$ledger_file" "$active_work/ql-ledger-live.plist" "$active_work/ql-ledger-verify.plist" "$unresolved_marker" "$lock_unresolved_file" "${ql_user_unresolved_file:-}" "$PERL_GROUP_SUPERVISOR" <<'JXA_LEDGER' || jxa_rc=$?
ObjC.import('Foundation');
function run(argv) {
    var defaultsBin = argv[0], domain = argv[1], ledgerPath = argv[2], livePath = argv[3], verifyPath = argv[4], unresolvedMarker = argv[5], lockUnresolvedPath = argv[6], userUnresolvedPath = argv[7], perlSupervisor = argv[8];
    var fm = $.NSFileManager.defaultManager;
    var ledgerData = $.NSData.dataWithContentsOfFile(ledgerPath);
    if (!ledgerData || ledgerData.isNil()) throw Error('Could not read change ledger');
    function failSchema(msg) {
        ObjC.import('stdlib');
        $.NSFileHandle.fileHandleWithStandardError.writeData(
            $.NSString.stringWithString(String(msg) + '\n').dataUsingEncoding($.NSUTF8StringEncoding)
        );
        $.exit(65);
    }
    var ledger = null;
    try {
        ledger = JSON.parse(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(ledgerData, $.NSUTF8StringEncoding)));
    } catch (parseErr) {
        failSchema('Invalid JSON in Quick Look change ledger');
    }
    if (!ledger || typeof ledger !== 'object' || Array.isArray(ledger)) failSchema('Invalid change ledger root');
    function isStrictStringArray(v) {
        if (!Array.isArray(v)) return false;
        for (var i = 0; i < v.length; i++) if (typeof v[i] !== 'string') return false;
        return true;
    }
    // B13-09 & B15-04: Strictly validate the entire Quick Look ledger BEFORE issuing ANY preference write
    // or deletion. Reject contradictory non-null pre* values when hasPre* === false!
    if (typeof ledger.wroteDisplayOrder !== 'boolean' || typeof ledger.wroteUserHasOrdered !== 'boolean') {
        failSchema('Incomplete Quick Look change ledger: wroteDisplayOrder/wroteUserHasOrdered must be booleans');
    }
    if (ledger.hasPreDisplayOrder === false && ledger.preDisplayOrder !== undefined && ledger.preDisplayOrder !== null) {
        failSchema('Contradictory Quick Look change ledger: hasPreDisplayOrder=false with non-null preDisplayOrder');
    }
    if (ledger.hasPreUserHasOrdered === false && ledger.preUserHasOrdered !== undefined && ledger.preUserHasOrdered !== null) {
        failSchema('Contradictory Quick Look change ledger: hasPreUserHasOrdered=false with non-null preUserHasOrdered');
    }
    if (Object.prototype.hasOwnProperty.call(ledger, 'displayOrderRestored') && typeof ledger.displayOrderRestored !== 'boolean') {
        failSchema('Invalid Quick Look change ledger: displayOrderRestored must be boolean');
    }
    if (Object.prototype.hasOwnProperty.call(ledger, 'userHasOrderedRestored') && typeof ledger.userHasOrderedRestored !== 'boolean') {
        failSchema('Invalid Quick Look change ledger: userHasOrderedRestored must be boolean');
    }
    ObjC.bindFunction('rename', ['int', ['string', 'string']]);
    ObjC.bindFunction('open', ['int', ['string', 'int']]);
    ObjC.bindFunction('fsync', ['int', ['int']]);
    ObjC.bindFunction('close', ['int', ['int']]);
    function syncParentDir(filePath) {
        var dirPath = $(filePath).stringByDeletingLastPathComponent.js;
        if (!dirPath) dirPath = '.';
        var dfd = $.open(dirPath, 0);
        if (dfd < 0) return false;
        var rc = $.fsync(dfd);
        $.close(dfd);
        return rc === 0;
    }
    function persistLedgerCheckpoint() {
        var encoded = JSON.stringify(ledger) + '\n';
        var tmpPath = ledgerPath + '.ckpt.tmp';
        var data = $.NSString.stringWithString(encoded).dataUsingEncoding($.NSUTF8StringEncoding);
        if (!data || data.isNil()) return false;
        if (!data.writeToFileAtomically(tmpPath, true)) return false;
        if ($.rename(tmpPath, ledgerPath) !== 0) {
            fm.removeItemAtPathError(tmpPath, $());
            return false;
        }
        if (!syncParentDir(ledgerPath)) return false;
        return true;
    }
    if (ledger.wroteDisplayOrder) {
        if (!isStrictStringArray(ledger.writtenDisplayOrder)) {
            failSchema('Incomplete Quick Look change ledger: missing or invalid writtenDisplayOrder');
        }
        if (typeof ledger.hasPreDisplayOrder !== 'boolean') {
            failSchema('Incomplete Quick Look change ledger: hasPreDisplayOrder must be boolean');
        }
        if (ledger.hasPreDisplayOrder && !isStrictStringArray(ledger.preDisplayOrder)) {
            failSchema('Incomplete Quick Look change ledger: hasPreDisplayOrder=true requires strict string array preDisplayOrder');
        }
    }
    if (ledger.wroteUserHasOrdered) {
        if (typeof ledger.writtenUserHasOrdered !== 'boolean') {
            failSchema('Incomplete Quick Look change ledger: missing or invalid writtenUserHasOrdered');
        }
        if (typeof ledger.hasPreUserHasOrdered !== 'boolean') {
            failSchema('Incomplete Quick Look change ledger: hasPreUserHasOrdered must be boolean');
        }
        if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered !== 'boolean') {
            failSchema('Incomplete Quick Look change ledger: hasPreUserHasOrdered=true requires boolean preUserHasOrdered');
        }
    }
    function arraysEq(a, b) {
        if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
        for (var i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
        return true;
    }
    var cmdSeq = 0;
    var envDict = $.NSProcessInfo.processInfo.environment;
    var timeoutRaw = envDict.objectForKey('FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS');
    var cmdTimeoutStr = '15';
    if (timeoutRaw && !timeoutRaw.isNil()) {
        var rawTimeoutText = String(ObjC.unwrap(timeoutRaw)).trim();
        if (rawTimeoutText.length > 0) {
            var parsedTimeout = Number(rawTimeoutText);
            if (!isFinite(parsedTimeout) || parsedTimeout < 0.01 || parsedTimeout > 120) {
                failSchema('Invalid FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS (must be finite in [0.01, 120]): ' + rawTimeoutText);
            }
            cmdTimeoutStr = parsedTimeout.toFixed(6).replace(/\.?0+$/, '');
        }
    }
    function runCmd(args) {
        cmdSeq += 1;
        var outFile = livePath + '.cmd-' + cmdSeq + '.out';
        var errFile = livePath + '.cmd-' + cmdSeq + '.err';
        if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
        if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
        fm.createFileAtPathContentsAttributes(outFile, $.NSData.data, $({ NSFilePosixPermissions: 0o600 }));
        fm.createFileAtPathContentsAttributes(errFile, $.NSData.data, $({ NSFilePosixPermissions: 0o600 }));
        var task = $.NSTask.alloc.init;
        task.executableURL = $.NSURL.fileURLWithPath('/usr/bin/perl');
        var fullArgs = ['-e', perlSupervisor, '--', cmdTimeoutStr, outFile, errFile, lockUnresolvedPath, userUnresolvedPath, unresolvedMarker, defaultsBin].concat(args);
        task.arguments = $(fullArgs);
        var launched = false;
        try {
            launched = Boolean(task.launchAndReturnError(null));
        } catch (e) {
            launched = false;
        }
        if (!launched) {
            if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
            if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
            return { status: 127, output: 'failed to launch defaults command', timedOut: false };
        }
        task.waitUntilExit;
        var st = Number(task.terminationStatus);
        var outData = $.NSData.dataWithContentsOfFile(outFile);
        var errData = $.NSData.dataWithContentsOfFile(errFile);
        var outStr = (outData && !outData.isNil()) ? (ObjC.unwrap($.NSString.alloc.initWithDataEncoding(outData, $.NSUTF8StringEncoding)) || '') : '';
        var errStr = (errData && !errData.isNil()) ? (ObjC.unwrap($.NSString.alloc.initWithDataEncoding(errData, $.NSUTF8StringEncoding)) || '') : '';
        if (st === 125 || fm.fileExistsAtPath(unresolvedMarker)) {
            // R44 F-06: Preserve out/err captures AND record unresolvedMarker so the shell caller
            // always sees rc=125 instead of osascript's uncaught-exception status 1!
            $.NSString.stringWithString('unresolved\n').writeToFileAtomicallyEncodingError(unresolvedMarker, true, $.NSUTF8StringEncoding, null);
            throw Error('UNRESOLVED_CHILD_OWNERSHIP: rollback child group still running');
        }
        if (fm.fileExistsAtPath(outFile)) fm.removeItemAtPathError(outFile, null);
        if (fm.fileExistsAtPath(errFile)) fm.removeItemAtPathError(errFile, null);
        return { status: st, output: outStr + '\n' + errStr, timedOut: st === 124 };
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
    // B22-05: Verify and durably checkpoint EACH restored key into the ledger IMMEDIATELY
    // before moving on to the next key so a retry never replays a completed key restore!
    if (ledger.wroteDisplayOrder && ledger.displayOrderRestored !== true) {
        var orderSnap = readLivePlist(livePath);
        if (!orderSnap.ok) {
            errors.push('live displayOrder read failed: ' + orderSnap.error);
        } else if (!arraysEq(orderSnap.data.displayOrder, ledger.writtenDisplayOrder)) {
            ledger.displayOrderRestored = true;
            if (!persistLedgerCheckpoint()) errors.push('displayOrder checkpoint persistence failed');
        } else {
            var orderWriteOk = true;
            if (ledger.hasPreDisplayOrder && Array.isArray(ledger.preDisplayOrder)) {
                var args = ['write', domain, 'displayOrder', '-array'].concat(ledger.preDisplayOrder);
                if (runCmd(args).status !== 0) {
                    orderWriteOk = false;
                    errors.push('displayOrder restore failed');
                }
            } else {
                var delOrder = runCmd(['delete', domain, 'displayOrder']);
                if (delOrder.status !== 0 && delOrder.output.toLowerCase().indexOf('does not exist') === -1) {
                    orderWriteOk = false;
                    errors.push('displayOrder delete failed (rc=' + delOrder.status + ')');
                }
            }
            if (orderWriteOk) {
                var orderVerify = readLivePlist(verifyPath);
                if (!orderVerify.ok) {
                    errors.push('displayOrder readback ' + orderVerify.error);
                } else {
                    var orderVerifiedOk = true;
                    if (ledger.hasPreDisplayOrder && Array.isArray(ledger.preDisplayOrder)) {
                        if (!arraysEq(orderVerify.data.displayOrder, ledger.preDisplayOrder)) {
                            orderVerifiedOk = false;
                            errors.push('displayOrder readback mismatch');
                        }
                    } else if (Object.prototype.hasOwnProperty.call(orderVerify.data, 'displayOrder')) {
                        orderVerifiedOk = false;
                        errors.push('displayOrder still present after delete');
                    }
                    if (orderVerifiedOk) {
                        ledger.displayOrderRestored = true;
                        if (!persistLedgerCheckpoint()) errors.push('displayOrder checkpoint persistence failed');
                    }
                }
            }
        }
    }
    if (ledger.wroteUserHasOrdered && ledger.userHasOrderedRestored !== true) {
        // Re-read and type-check userHasOrdered freshly AFTER displayOrder restore (B8-09).
        var flagSnap = readLivePlist(livePath);
        if (!flagSnap.ok) {
            errors.push('live userHasOrdered read failed: ' + flagSnap.error);
        } else {
            var liveFlag = strictBoolFromRaw(flagSnap.raw, 'userHasOrdered');
            var expectedWrittenFlag = (typeof ledger.writtenUserHasOrdered === 'boolean') ? ledger.writtenUserHasOrdered : true;
            if (liveFlag !== expectedWrittenFlag) {
                ledger.userHasOrderedRestored = true;
                if (!persistLedgerCheckpoint()) errors.push('userHasOrdered checkpoint persistence failed');
            } else if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean' && ledger.preUserHasOrdered === expectedWrittenFlag) {
                ledger.userHasOrderedRestored = true;
                if (!persistLedgerCheckpoint()) errors.push('userHasOrdered checkpoint persistence failed');
            } else {
                var flagWriteOk = true;
                if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean') {
                    if (runCmd(['write', domain, 'userHasOrdered', '-bool', ledger.preUserHasOrdered ? 'true' : 'false']).status !== 0) {
                        flagWriteOk = false;
                        errors.push('userHasOrdered restore failed');
                    }
                } else {
                    var delFlag = runCmd(['delete', domain, 'userHasOrdered']);
                    if (delFlag.status !== 0 && delFlag.output.toLowerCase().indexOf('does not exist') === -1) {
                        flagWriteOk = false;
                        errors.push('userHasOrdered delete failed (rc=' + delFlag.status + ')');
                    }
                }
                if (flagWriteOk) {
                    var flagVerify = readLivePlist(verifyPath);
                    if (!flagVerify.ok) {
                        errors.push('userHasOrdered readback ' + flagVerify.error);
                    } else {
                        var flagVerifiedOk = true;
                        if (ledger.hasPreUserHasOrdered && typeof ledger.preUserHasOrdered === 'boolean') {
                            if (strictBoolFromRaw(flagVerify.raw, 'userHasOrdered') !== ledger.preUserHasOrdered) {
                                flagVerifiedOk = false;
                                errors.push('userHasOrdered readback mismatch');
                            }
                        } else if (Object.prototype.hasOwnProperty.call(flagVerify.data, 'userHasOrdered')) {
                            flagVerifiedOk = false;
                            errors.push('userHasOrdered still present after delete');
                        }
                        if (flagVerifiedOk) {
                            ledger.userHasOrderedRestored = true;
                            if (!persistLedgerCheckpoint()) errors.push('userHasOrdered checkpoint persistence failed');
                        }
                    }
                }
            }
        }
    }
    if (errors.length > 0) throw Error(errors.join('; '));
}
JXA_LEDGER
        if [ -f "$unresolved_marker" ]; then
            unresolved_child_ownership=true
            keep_work_on_exit=true
            return 125
        fi
        return "$jxa_rc"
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

    # Only touch displayOrder when confirmed written by repair; route EVERY legacy defaults command
    # through run_bounded_cmd and halt immediately on rc 125 unresolved ownership (B13-12).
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
                local leg_ord_out="$work/ql-legacy-order.out" leg_ord_rc=0
                if [ "$count" -gt 0 ]; then
                    run_bounded_cmd "$leg_ord_out" "$defaults_bin" write "$ql_domain" displayOrder -array "${items[@]}" || leg_ord_rc=$?
                else
                    run_bounded_cmd "$leg_ord_out" "$defaults_bin" write "$ql_domain" displayOrder -array || leg_ord_rc=$?
                fi
                rm -f "$leg_ord_out" || true
                if [ "$leg_ord_rc" -eq 125 ]; then
                    return 125
                elif [ "$leg_ord_rc" -ne 0 ]; then
                    printf '%s\n' 'Warning: failed to restore Quick Look displayOrder preference.' >&2
                    restore_rc=1
                fi
            else
                restore_rc=1
            fi
        elif [ "$after_has_order" = true ]; then
            local leg_del_out="$work/ql-legacy-order-del.out" leg_del_rc=0
            run_bounded_cmd "$leg_del_out" "$defaults_bin" delete "$ql_domain" displayOrder || leg_del_rc=$?
            rm -f "$leg_del_out" || true
            if [ "$leg_del_rc" -eq 125 ]; then
                return 125
            elif [ "$leg_del_rc" -ne 0 ]; then
                printf '%s\n' 'Warning: failed to remove added Quick Look displayOrder preference.' >&2
                restore_rc=1
            fi
        fi
    fi

    # Re-read and type-check userHasOrdered freshly immediately before restoring it in legacy mode (B8-09, B13-12).
    if [ "$should_restore_flag" = true ] && [ "$unresolved_child_ownership" != true ]; then
        local flag_recheck_plist="$work/ql-domain-flag-recheck.plist"
        local flag_recheck_err="$work/ql-domain-flag-recheck.err"
        local fr_rc=0 fr_flag="" fr_flag_xml=""
        run_bounded_cmd "$flag_recheck_err" "$defaults_bin" export "$ql_domain" "$flag_recheck_plist" || fr_rc=$?
        rm -f "$flag_recheck_err" || true
        if [ "$fr_rc" -eq 125 ]; then
            return 125
        fi
        if [ "$fr_rc" -eq 0 ] && [ -s "$flag_recheck_plist" ] && /usr/libexec/PlistBuddy -c 'Print :userHasOrdered' "$flag_recheck_plist" >/dev/null 2>&1; then
            fr_flag_xml=$(/usr/libexec/PlistBuddy -x -c 'Print :userHasOrdered' "$flag_recheck_plist" 2>/dev/null || true)
            if /usr/bin/perl -0777 -ne 'exit((m{<plist\b[^>]*>\s*<true\s*/>\s*</plist>}s) ? 0 : 1)' <<<"$fr_flag_xml"; then
                fr_flag="true"
            fi
        fi
        if [ "$fr_flag" = "true" ]; then
            local leg_flag_out="$work/ql-legacy-flag.out" leg_flag_rc=0
            if [ "$ql_has_user_has_ordered" = true ]; then
                run_bounded_cmd "$leg_flag_out" "$defaults_bin" write "$ql_domain" userHasOrdered -bool "$ql_orig_user_has_ordered" || leg_flag_rc=$?
            else
                run_bounded_cmd "$leg_flag_out" "$defaults_bin" delete "$ql_domain" userHasOrdered || leg_flag_rc=$?
            fi
            rm -f "$leg_flag_out" || true
            if [ "$leg_flag_rc" -eq 125 ]; then
                return 125
            elif [ "$leg_flag_rc" -ne 0 ]; then
                printf '%s\n' 'Warning: failed to restore Quick Look userHasOrdered preference.' >&2
                restore_rc=1
            fi
        else
            should_restore_flag=false
        fi
    fi

    # Verify round-trip readback after restoring keys using bounded command supervision (P2-02, B13-12).
    if [ "$restore_rc" -eq 0 ] && [ "$unresolved_child_ownership" != true ]; then
        local verify_plist="$work/ql-domain-verify.plist"
        local verify_err_file="$work/ql-domain-verify.err"
        local v_err="" v_rc=0 v_has_order=false v_order_xml="" v_has_flag=false v_flag=""
        run_bounded_cmd "$verify_err_file" "$defaults_bin" export "$ql_domain" "$verify_plist" || v_rc=$?
        [ -f "$verify_err_file" ] && v_err=$(cat "$verify_err_file" 2>/dev/null || true)
        rm -f "$verify_err_file" || true
        if [ "$v_rc" -eq 125 ]; then
            return 125
        fi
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
            if [ "$listed_rc" -eq 125 ]; then
                return 125
            elif [ "$listed_rc" -ne 1 ]; then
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

defer_signals=false
pending_signal=0

on_signal() {
    local sig="$1"
    if [ "${defer_signals:-false}" = true ]; then
        pending_signal="$sig"
        return 0
    fi
    signal_exit=$((128 + sig))
    exit "$signal_exit"
}

is_committed_txn_for_this_run() {
    # B21-01 (P1) & B31-22: Gate EXIT-time journal inspection/retirement strictly on BOTH held locks,
    # the immutable run staging identity ($run_stage_dir, kept separate from mutable $owned_work),
    # and supported schema version (1 or 2).
    local stage_id_path="${run_stage_dir:-${owned_work:-}}"
    [ "${lock_acquired:-false}" = true ] && [ "${ql_user_lock_acquired:-false}" = true ] || return 1
    [ -n "${staged_object_id:-}" ] && [ -n "$stage_id_path" ] || return 1
    [ -n "${txn_file:-}" ] && [ -f "$txn_file" ] && [ ! -L "$txn_file" ] || return 1
    /usr/bin/perl -MEncode -MJSON::PP -e '
        my ($txn, $target_raw, $staged_id, $stage_dir_raw) = @ARGV;
        exit 1 if $staged_id eq "" || $stage_dir_raw eq "";
        my $target = Encode::decode("UTF-8", $target_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        my $stage_dir = Encode::decode("UTF-8", $stage_dir_raw, Encode::FB_CROAK | Encode::LEAVE_SRC);
        open(my $fh, "<:raw", $txn) or exit 1;
        my $raw = do { local $/; <$fh> };
        close($fh);
        my $rec = eval { JSON::PP->new->utf8->decode($raw) };
        exit 1 unless ref($rec) eq "HASH";
        my $sv = $rec->{schema_version};
        exit 1 if defined($sv) && (ref($sv) || $sv !~ /\A[12]\z/);
        exit 1 unless ($rec->{writer} // "") eq "vendor" && ($rec->{phase} // "") eq "committed";
        exit 1 unless ($rec->{target} // "") eq $target;
        exit 1 unless ($rec->{staged_id} // "") eq $staged_id;
        exit 1 unless ($rec->{stage_dir} // "") eq $stage_dir;
        exit 0;
    ' -- "$txn_file" "${target:-}" "${staged_object_id:-}" "$stage_id_path" 2>/dev/null
}

cleanup() {
    local status=$?
    # Disable errexit inside cleanup so a secondary failure (e.g. rm failing on target)
    # NEVER aborts Quick Look preference rollback, backup reporting, or lock release (B5-01).
    set +e
    # Shield rollback against a second signal and prevent re-entrant EXIT dispatch (P1-01).
    trap '' HUP INT TERM
    trap - EXIT
    if [ "${uninstall_mode:-false}" = true ]; then
        if [ "$signal_exit" -ne 0 ]; then
            status="$signal_exit"
        fi
        release_lock
        exit "$status"
    fi
    # B19-02 (P1): Honor a verified durable `phase=committed` journal on disk BEFORE consulting
    # shell flags or exit status so a signal arriving during commit or stage removal can NEVER
    # roll back or delete an already committed application!
    if [ "$install_completed" != true ] && [ "${commit_txn_failed:-false}" != true ] && is_committed_txn_for_this_run; then
        install_completed=true
        txn_owned_by_this_run=false
    fi
    if [ "$signal_exit" -ne 0 ]; then
        status="$signal_exit"
    elif [ "$install_completed" != true ] && [ "$status" -eq 0 ]; then
        status=1
    fi
    local keep_work="$keep_work_on_exit"
    if [ "$unresolved_child_ownership" = true ] || { [ -n "$owned_work" ] && [ -f "$owned_work/.unresolved-child-ownership" ]; }; then
        unresolved_child_ownership=true
        keep_work=true
    fi
    # B17-05, B18-02, B19-02: Restrict rollback cleanup strictly to $owned_work and NEVER roll back
    # once committed (even on post-commit signal/non-zero exit)!
    if [ "${commit_txn_failed:-false}" = true ]; then
        keep_work=true
        printf 'Retaining transaction journal %s and recovery materials in %s after commitment persistence failure.\n' "$txn_file" "$owned_work" >&2
    elif [ "$install_completed" = true ]; then
        local post_clean_rc=0
        if [ "$keep_work" = false ] && [ -n "$owned_work" ] && { [ -e "$owned_work" ] || [ -L "$owned_work" ]; }; then
            local allow_post_prev=0
            if [ "$initial_target_state" = "present" ] && [ -n "$initial_target_id" ]; then
                allow_post_prev=1
            fi
            cleanup_verified_vendor_stage_dir "$owned_work" "$work_dir_id" "$(id -u)" "$staged_object_id" "$initial_target_id" "$allow_post_prev" || post_clean_rc=$?
            if [ "$post_clean_rc" -eq 0 ]; then
                owned_work=""
            else
                keep_work=true
                printf 'Retaining cleanup journal %s because post-commit staging cleanup of %s was not verified (rc=%s).\n' "$txn_file" "$owned_work" "$post_clean_rc" >&2
            fi
        fi
        if [ "$post_clean_rc" -eq 0 ] && [ "$keep_work" = false ] && [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" != "1" ] \
            && [ -n "$run_stage_dir" ] && [ ! -e "$run_stage_dir" ] && [ ! -L "$run_stage_dir" ] \
            && is_committed_txn_for_this_run; then
            rm -f "$txn_file" || true
        fi
    elif [ "$install_completed" != true ] && [ -n "$owned_work" ] && [ -d "$owned_work" ]; then
        local can_restore_previous=true
        local restored_by_swap=false
        local pending_cleanup_slot=""
        local mid_swap_ambiguous=false
        local backup_mismatch_detected=false
        local rb_swap_mismatch=false
        local rb_rereg_pending=false
        local rb_prefs_pending=false
        local rb_elec_pending=false
        local rb_editors_pending=false
        local rb_repair_in_prog=false
        local rb_txn_active=false
        local rollback_slot="$work/rollback-target.app"
        local prev_bak_id=""
        local rb_uid
        rb_uid=$(id -u)
        local rb_ledger="$work/ql-changes.json"
        # B21-07, B22-03 & R42 F-02: Compute pending Quick Look compensation flags, unresolved
        # repair state, AND editor recovery obligation from durable pre-repair baselines BEFORE
        # modifying the bundle so NO checkpoint or crash can prematurely clear editors_pending!
        if [ "$repair_started" = true ] || [ "$repair_in_progress_recorded" = true ]; then
            if [ -f "$rb_ledger" ]; then
                rb_prefs_pending=true
                rb_elec_pending=true
                if vendor_editor_baseline_has_non_self "$rb_ledger" "ledger"; then
                    rb_editors_pending=true
                fi
            fi
            if [ "$editor_baseline_needs_restore" = true ] || vendor_editor_baseline_has_non_self "$work/editor-state-before.json" "flat"; then
                rb_editors_pending=true
            fi
            if [ "$unresolved_child_ownership" = true ]; then
                rb_repair_in_prog=true
            fi
        fi
        if [ -d "$work/previous.app" ] && [ ! -L "$work/previous.app" ]; then
            local init_prev_bak_id=""
            init_prev_bak_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
            # R62 I-F02: Only require rollback re-registration when registration/repair actually started
            # or was recorded; pre-registration bundle rollbacks must NOT run lsregister -f!
            if [ -n "$initial_target_id" ] && [ "$init_prev_bak_id" = "$initial_target_id" ] && validate_flux_bundle_at_path "$work/previous.app" && [ -d "$work/previous.app/Contents/PlugIns/MarkdownPreview.appex" ] && { [ "${ql_registration_intent_recorded:-false}" = true ] || [ "$repair_started" = true ] || [ "${repair_in_progress_recorded:-false}" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ]; }; then
                rb_rereg_pending=true
            fi
        fi

        # B19-01 (P1): Inspect staged path, target, and previous.app against recorded IDs BEFORE
        # deciding restoration or deletion so interrupting between RENAME_SWAP and rename(staged, previous.app)
        # reverses the swap cleanly instead of deleting the only previous app!
        if [ "$initial_target_state" = "present" ] && [ -n "$initial_target_id" ] && [ -n "$staged_object_id" ] && { [ -e "$work/FluxMarkdown.app" ] || [ -L "$work/FluxMarkdown.app" ]; }; then
            local ms_target_id="" ms_staged_id="" ms_prev_id=""
            ms_target_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            ms_staged_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app" 2>/dev/null || true)
            ms_prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
            if [ "$ms_target_id" = "$staged_object_id" ] && [ "$ms_staged_id" = "$initial_target_id" ] && [ -z "$ms_prev_id" ]; then
                local ms_rev_rc=0
                /usr/bin/osascript -l JavaScript - "$work/FluxMarkdown.app" "$target" "$initial_target_id" "$staged_object_id" <<'JXA_CLEANUP_MIDSWAP_REV' >/dev/null 2>&1 || ms_rev_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    var failFlag = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_FAIL_CLEANUP_MIDSWAP_REV');
    if (failFlag && !failFlag.isNil() && String(ObjC.unwrap(failFlag)) === '1') $.exit(1);
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 2) !== 0) $.exit(1);
    if (devIno(argv[1]) !== argv[2] || devIno(argv[0]) !== argv[3]) $.exit(2);
}
JXA_CLEANUP_MIDSWAP_REV
                if [ "$ms_rev_rc" -eq 0 ]; then
                    restored_by_swap=true
                    placed=false
                    printf 'Reversed interrupted forward swap in cleanup; previous %s restored untouched.\n' "$target" >&2
                else
                    mid_swap_ambiguous=true
                    keep_work=true
                    can_restore_previous=false
                    printf 'Could not verify mid-swap reversal (rc=%s); preserving %s and %s untouched.\n' "$ms_rev_rc" "$work" "$txn_file" >&2
                fi
            elif [ "$ms_target_id" = "$initial_target_id" ] && [ "$ms_staged_id" = "$staged_object_id" ] && [ -z "$ms_prev_id" ]; then
                : # Pre-placement: original target untouched, staged copy not yet moved.
            elif [ -z "$ms_target_id" ] && [ "$ms_staged_id" = "$staged_object_id" ] && [ "$ms_prev_id" = "$initial_target_id" ]; then
                : # Fallback 2-move midpoint (after mv target -> previous.app, before RENAME_EXCL); let exclusive restore put previous.app back.
            else
                mid_swap_ambiguous=true
                keep_work=true
                can_restore_previous=false
                printf 'Ambiguous mid-swap state in cleanup (target=%s, staged=%s, prev=%s); preserving %s and %s untouched.\n' "${ms_target_id:-absent}" "${ms_staged_id:-absent}" "${ms_prev_id:-absent}" "$work" "$txn_file" >&2
            fi
        fi

        # B15-02, B19-05, B19-06: Prefer atomic RENAME_SWAP rollback pinned strictly to initial_target_id;
        # separate pre-swap failures from post-swap identity mismatches!
        if [ "$restored_by_swap" != true ] && [ "$mid_swap_ambiguous" != true ] && [ ! -e "$work/FluxMarkdown.app" ] && [ ! -L "$work/FluxMarkdown.app" ] && { [ -e "$target" ] || [ -L "$target" ]; } && [ -n "$staged_object_id" ]; then
            local pre_iso_id
            pre_iso_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            if [ "$pre_iso_id" != "$staged_object_id" ]; then
                if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ] || [ "$placed" = true ]; then
                    keep_work=true
                    can_restore_previous=false
                    printf 'Target %s ownership changed before rollback deletion (%s != %s); leaving current installation untouched and preserving backup at %s/previous.app\n' "$target" "${pre_iso_id:-absent}" "$staged_object_id" "$work" >&2
                fi
            else
                local has_prev_backup=false
                if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
                    if [ -d "$work/previous.app" ] && [ ! -L "$work/previous.app" ]; then
                        prev_bak_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
                    fi
                    # B19-05 (P2): Require pinned initial_target_id — NEVER adopt a replacement backup!
                    if [ -n "$initial_target_id" ] && [ "$prev_bak_id" = "$initial_target_id" ] && validate_flux_bundle_at_path "$work/previous.app"; then
                        has_prev_backup=true
                    else
                        backup_mismatch_detected=true
                        keep_work=true
                        can_restore_previous=false
                        printf 'Refusing rollback adoption of %s/previous.app: identity (%s) does not match pinned original target ID (%s); preserving %s, %s, and %s untouched.\n' "$work" "${prev_bak_id:-invalid}" "${initial_target_id:-empty}" "$target" "$work" "$txn_file" >&2
                    fi
                elif [ "$initial_target_state" = "present" ]; then
                    backup_mismatch_detected=true
                    keep_work=true
                    can_restore_previous=false
                    printf 'Previous target backup %s/previous.app is missing while rolling back upgrade; preserving %s and %s untouched.\n' "$work" "$target" "$txn_file" >&2
                fi
                if [ "$has_prev_backup" = true ] && [ -d "$work/previous.app/Contents/PlugIns/MarkdownPreview.appex" ] && { [ "${ql_registration_intent_recorded:-false}" = true ] || [ "$repair_started" = true ] || [ "${repair_in_progress_recorded:-false}" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ]; }; then
                    rb_rereg_pending=true
                fi
                if [ "$repair_started" = true ] && [ -f "$rb_ledger" ]; then
                    rb_prefs_pending=true
                    rb_elec_pending=true
                fi
                local allow_swap_rollback=true
                if [ "$backup_mismatch_detected" != true ] && [ "$has_prev_backup" = true ] && [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
                    if [ "$rb_rereg_pending" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ] || [ "$rb_editors_pending" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; then
                        # B21-06, B23-09 & R42 F-02: Carry full recovery state (including rb_editors_pending,
                        # rb_repair_in_prog, ql_base_commit_seq, ql_base_commit_epoch) in EVERY rollback checkpoint!
                        if write_rollback_txn_verified "true" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                            "$work/previous.app" "$initial_target_id" "$rollback_slot" "$staged_object_id" \
                            "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}"; then
                            rb_txn_active=true
                        else
                            allow_swap_rollback=false
                            keep_work=true
                            can_restore_previous=false
                            printf 'Could not persist rollback checkpoint %s before reverse swap; leaving installed bundle at %s and previous backup preserved at %s/previous.app.\n' "$txn_file" "$target" "$work" >&2
                        fi
                    fi
                fi
                if [ "$allow_swap_rollback" = true ] && [ "$backup_mismatch_detected" != true ] && [ "$has_prev_backup" = true ] && [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
                    if [ -n "${FLUX_TEST_ROLLBACK_SWAP_READY_FILE:-}" ]; then
                        printf 'ready\n' > "$FLUX_TEST_ROLLBACK_SWAP_READY_FILE"
                    fi
                    if [ -n "${FLUX_TEST_ROLLBACK_SWAP_RELEASE_FILE:-}" ]; then
                        /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -e '
                            my $f = $ARGV[0];
                            my $dl = clock_gettime(CLOCK_MONOTONIC) + 10.0;
                            while (clock_gettime(CLOCK_MONOTONIC) < $dl && !-e $f) { sleep 0.02; }
                        ' -- "$FLUX_TEST_ROLLBACK_SWAP_RELEASE_FILE"
                    fi
                    local rb_swap_rc=0
                    /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" "$initial_target_id" "$staged_object_id" <<'JXA_RB_SWAP' >/dev/null 2>&1 || rb_swap_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    var prevP = argv[0], tgtP = argv[1], expPrev = argv[2], expStg = argv[3];
    // B23-05: Re-verify BOTH backup and target identities immediately BEFORE RENAME_SWAP!
    if (!expPrev || !expStg || devIno(prevP) !== expPrev || devIno(tgtP) !== expStg) {
        $.exit(2);
    }
    var postReady = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_SWAP_POST_PRECHECK_READY_FILE');
    if (postReady && !postReady.isNil()) {
        $.NSString.stringWithString('ready\n').writeToFileAtomicallyEncodingError(ObjC.unwrap(postReady), true, $.NSUTF8StringEncoding, null);
    }
    var postRel = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_SWAP_POST_PRECHECK_RELEASE_FILE');
    if (postRel && !postRel.isNil()) {
        var relPath = ObjC.unwrap(postRel);
        var fm = $.NSFileManager.defaultManager;
        var startMs = Date.now();
        while ((Date.now() - startMs) < 10000 && !fm.fileExistsAtPath(relPath)) {
            $.NSThread.sleepForTimeInterval(0.02);
        }
    }
    if ($.renameatx_np(-2, prevP, -2, tgtP, 2) !== 0) $.exit(1);
    var newTgtId = devIno(tgtP);
    var dispId = devIno(prevP);
    if (newTgtId === expPrev && dispId === expStg) return;
    // B19-06 & B23-05: Post-swap identity mismatch (changed target OR changed backup)!
    // Reverse verified swap symmetrically whenever both sides remain positively identified!
    if (newTgtId.length > 0 && dispId.length > 0 && devIno(tgtP) === newTgtId && devIno(prevP) === dispId) {
        if ($.renameatx_np(-2, prevP, -2, tgtP, 2) === 0 && devIno(tgtP) === dispId && devIno(prevP) === newTgtId) {
            $.exit(2);
        }
    }
    $.exit(3);
}
JXA_RB_SWAP
                    if [ "$rb_swap_rc" -eq 0 ]; then
                        restored_by_swap=true
                        if [ "$rb_rereg_pending" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ] || [ "$rb_editors_pending" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; then
                            write_rollback_txn_verified "false" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                                "$work/previous.app" "$initial_target_id" "$rollback_slot" "$staged_object_id" \
                                "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}" && rb_txn_active=true || true
                            if [ "${FLUX_TEST_KILL_AFTER_POST_SWAP_CKPT:-0}" = "1" ]; then
                                kill -KILL $$
                            fi
                        fi
                        # B23-02 & R42 F-07: If editor recovery or re-registration is still pending,
                        # move the verified current helper bundle from `$work/previous.app` into
                        # `$rollback_slot` so BOTH live cleanup and resumed replay retain the current
                        # compatible helper through final role readback! Otherwise quarantine & remove.
                        if { [ "$rb_editors_pending" = true ] || [ "$rb_rereg_pending" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; } \
                            && [ ! -e "$rollback_slot" ] && [ ! -L "$rollback_slot" ]; then
                            local mv_prev_id=""
                            mv_prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
                            if [ "$mv_prev_id" = "$staged_object_id" ] && /usr/bin/osascript -l JavaScript - "$work/previous.app" "$rollback_slot" <<'JXA_RETAIN_HELPER' >/dev/null 2>&1
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 4) !== 0) throw Error('RENAME_EXCL retain helper failed');
}
JXA_RETAIN_HELPER
                            then
                                pending_cleanup_slot="$rollback_slot"
                            else
                                keep_work=true
                                rb_txn_active=true
                                printf 'Previous %s restored atomically, but could not stage helper bundle into %s; preserving %s.\n' "$target" "$rollback_slot" "$work" >&2
                            fi
                        else
                            local rm_prev_rc=0
                            remove_verified_bundle_quarantined "$work/previous.app" "$staged_object_id" "$work" "$work_dir_id" || rm_prev_rc=$?
                            if [ "$rm_prev_rc" -ne 0 ]; then
                                keep_work=true
                                if [ "$rm_prev_rc" -eq 2 ]; then
                                    rb_txn_active=true
                                fi
                                printf 'Previous %s restored atomically, but failed to remove failed staged bundle at %s/previous.app (rc=%s)\n' "$target" "$work" "$rm_prev_rc" >&2
                            elif [ "$rb_rereg_pending" != true ] && [ "$rb_prefs_pending" != true ] && [ "$rb_elec_pending" != true ] && [ "$rb_editors_pending" != true ] && [ "${rb_repair_in_prog:-false}" != true ]; then
                                rm -f "$txn_file" || true
                                rb_txn_active=false
                            fi
                        fi
                    elif [ "$rb_swap_rc" -eq 2 ] || [ "$rb_swap_rc" -eq 3 ]; then
                        rb_swap_mismatch=true
                        keep_work=true
                        can_restore_previous=false
                        if [ "$rb_swap_rc" -eq 2 ]; then
                            printf 'Target %s or backup %s/previous.app changed concurrently before rollback swap; preserved both bundles and journal at %s untouched.\n' "$target" "$work" "$txn_file" >&2
                        else
                            printf 'Target %s or backup %s/previous.app changed concurrently before rollback swap and reversal could not be confirmed; preserving %s, %s/previous.app, and %s untouched.\n' "$target" "$work" "$target" "$work" "$txn_file" >&2
                        fi
                    fi
                fi
                if [ "$allow_swap_rollback" = true ] && [ "$restored_by_swap" != true ] && [ "$backup_mismatch_detected" != true ] && [ "$rb_swap_mismatch" != true ]; then
                    local allow_fallback_isolate=true
                    # R62 I-F01: Persist rollback checkpoint WITH `rollback_slot` BEFORE isolating `$target`
                    # on BOTH upgrades AND fresh installs with pending repair/editor/QL recovery so a crash
                    # right after isolation never leaves `--uninstall` without its helper bundle!
                    if [ "$has_prev_backup" = true ] || [ "$rb_rereg_pending" = true ] || [ "$rb_prefs_pending" = true ] || [ "$rb_elec_pending" = true ] || [ "$rb_editors_pending" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; then
                        local fb_bak_path=""
                        [ "$has_prev_backup" = true ] && fb_bak_path="$work/previous.app"
                        # B16-02, B23-09 & R42 F-02: Carry full recovery state (including rb_editors_pending) in fallback rollback checkpoint!
                        if write_rollback_txn_verified "true" "$rb_rereg_pending" "$rb_prefs_pending" "$rb_elec_pending" \
                            "$fb_bak_path" "$initial_target_id" "$rollback_slot" "$staged_object_id" \
                            "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}"; then
                            rb_txn_active=true
                        else
                            allow_fallback_isolate=false
                            keep_work=true
                            can_restore_previous=false
                            printf 'Could not persist rollback recovery journal %s before moving %s; leaving installed bundle at %s and previous backup preserved at %s/previous.app\n' "$txn_file" "$target" "$target" "$work" >&2
                        fi
                    fi
                    if [ "$allow_fallback_isolate" = true ] && /usr/bin/osascript -l JavaScript - "$target" "$rollback_slot" <<'JXA_STAGE_ROLLBACK'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) throw Error('rollback isolation RENAME_EXCL failed rc=' + rc);
}
JXA_STAGE_ROLLBACK
                    then
                        local moved_id
                        moved_id=$(/usr/bin/stat -f '%d:%i' "$rollback_slot" 2>/dev/null || true)
                        if [ "$moved_id" = "$staged_object_id" ]; then
                            placed=true
                            pending_cleanup_slot="$rollback_slot"
                            if [ "${FLUX_TEST_EXIT_AFTER_ROLLBACK_ISOLATE:-0}" = "1" ]; then
                                kill -KILL $$
                            fi
                        else
                            keep_work=true
                            can_restore_previous=false
                            if /usr/bin/osascript -l JavaScript - "$rollback_slot" "$target" <<'JXA_RESTORE_INTERVENING'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) throw Error('restore intervening RENAME_EXCL failed rc=' + rc);
}
JXA_RESTORE_INTERVENING
                            then
                                printf 'Target %s ownership changed before rollback deletion (%s != %s); restored intervening installation untouched and preserving backup at %s/previous.app\n' "$target" "$moved_id" "$staged_object_id" "$work" >&2
                            else
                                printf 'Target %s ownership changed before rollback deletion (%s != %s); preserved intervening installation at %s and backup at %s/previous.app\n' "$target" "$moved_id" "$staged_object_id" "$rollback_slot" "$work" >&2
                            fi
                        fi
                    elif [ "$allow_fallback_isolate" = true ] && [ "$placed" = true ]; then
                        keep_work=true
                        can_restore_previous=false
                        printf 'Could not isolate %s into private rollback slot; leaving current installation untouched and preserving backup at %s/previous.app\n' "$target" "$work" >&2
                    fi
                fi
            fi
        fi
        local previous_restored_on_disk="$restored_by_swap"
        if [ "$restored_by_swap" != true ] && [ "$can_restore_previous" = true ]; then
            if [ -e "$work/previous.app" ] || [ -L "$work/previous.app" ]; then
                if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                    local prev_id restored_id
                    prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
                    if [ -z "$initial_target_id" ] || [ "$prev_id" != "$initial_target_id" ] || [ -L "$work/previous.app" ] || ! validate_flux_bundle_at_path "$work/previous.app"; then
                        backup_mismatch_detected=true
                        keep_work=true
                        printf 'Refusing exclusive restore of %s/previous.app: identity (%s) does not match pinned original target ID (%s); preserving %s and %s untouched.\n' "$work" "${prev_id:-invalid}" "${initial_target_id:-empty}" "$work" "$txn_file" >&2
                    else
                        local allow_excl_restore=true
                        # B21-07, B23-09 & R42 F-02: Carry full recovery state (including rb_editors_pending) before exclusive restore!
                        if [ "${rb_txn_active:-false}" != true ] && { [ "${rb_rereg_pending:-false}" = true ] || [ "${rb_prefs_pending:-false}" = true ] || [ "${rb_elec_pending:-false}" = true ] || [ "${rb_editors_pending:-false}" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; }; then
                            if write_rollback_txn_verified "true" "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                "$work/previous.app" "$initial_target_id" "${rollback_slot:-}" "$staged_object_id" \
                                "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}"; then
                                rb_txn_active=true
                            else
                                allow_excl_restore=false
                                keep_work=true
                                printf 'Could not persist rollback checkpoint %s before exclusive restore; preserving %s/previous.app and %s untouched.\n' "$txn_file" "$work" "$txn_file" >&2
                            fi
                        fi
                        if [ "$allow_excl_restore" = true ]; then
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
                                if [ -n "$initial_target_id" ] && [ "$restored_id" = "$initial_target_id" ]; then
                                    if [ "${rb_rereg_pending:-false}" = true ] || [ "${rb_prefs_pending:-false}" = true ] || [ "${rb_elec_pending:-false}" = true ] || [ "${rb_editors_pending:-false}" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; then
                                        write_rollback_txn_verified "false" "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                            "$work/previous.app" "$initial_target_id" "${rollback_slot:-}" "$staged_object_id" \
                                            "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}" && rb_txn_active=true || true
                                        if [ "${FLUX_TEST_KILL_AFTER_POST_EXCL_CKPT:-0}" = "1" ]; then
                                            kill -KILL $$
                                        fi
                                    elif [ -z "$pending_cleanup_slot" ]; then
                                        rm -f "$txn_file" || true
                                        rb_txn_active=false
                                    fi
                                    previous_restored_on_disk=true
                                else
                                    keep_work=true
                                    printf 'Restored %s identity mismatch (%s != %s).\n' "$target" "$restored_id" "$initial_target_id" >&2
                                fi
                            else
                                keep_work=true
                                printf 'Failed to restore previous %s; backup preserved at %s/previous.app\n' "$target" "$work" >&2
                            fi
                        fi
                    fi
                else
                    keep_work=true
                    printf 'Target %s already exists; preserving previous installation backup at %s/previous.app\n' "$target" "$work" >&2
                fi
            fi
        fi
        local live_rereg_ran=false
        if [ "$previous_restored_on_disk" = true ]; then
            if [ "${rb_rereg_pending:-false}" = true ]; then
                            local rereg_ok=true
                            if [ "$unresolved_child_ownership" = true ]; then
                                rereg_ok=false
                                keep_work=true
                                printf 'Warning: skipped LaunchServices/Quick Look re-registration because a previous helper still has unresolved child ownership.\n' >&2
                            elif [ -d "$target/Contents/PlugIns/MarkdownPreview.appex" ]; then
                                local rereg_ls_out="$work/rereg-ls.out" rereg_pk_out="$work/rereg-pk.out"
                                local rereg_ls_rc=0 rereg_pk_rc=0
                                run_bounded_cmd "$rereg_ls_out" "$lsregister_bin" -f "$target" || rereg_ls_rc=$?
                                if [ "$rereg_ls_rc" -eq 0 ]; then
                                    live_rereg_ran=true
                                    rm -f "$rereg_ls_out" || true
                                elif [ "$rereg_ls_rc" -eq 125 ]; then
                                    rereg_ok=false
                                    unresolved_child_ownership=true
                                    keep_work=true
                                    printf 'Warning: restored LaunchServices registration timed out with unresolved child ownership (log preserved at %s).\n' "$rereg_ls_out" >&2
                                else
                                    # B12-11: Surface ALL nonzero lsregister failures, retain failure log, and
                                    # distinguish filesystem restoration from registration recovery.
                                    rereg_ok=false
                                    keep_work=true
                                    printf 'Warning: restored LaunchServices registration failed (rc=%s); failure log preserved at %s\n' "$rereg_ls_rc" "$rereg_ls_out" >&2
                                fi
                                if [ "$unresolved_child_ownership" != true ]; then
                                    run_bounded_cmd "$rereg_pk_out" "$pluginkit_bin" -a "$target/Contents/PlugIns/MarkdownPreview.appex" || rereg_pk_rc=$?
                                    if [ "$rereg_pk_rc" -eq 0 ]; then
                                        rm -f "$rereg_pk_out" || true
                                    else
                                        rereg_ok=false
                                        keep_work=true
                                        if [ "$rereg_pk_rc" -eq 125 ]; then
                                            unresolved_child_ownership=true
                                        fi
                                        printf 'Warning: restored Quick Look plugin re-registration failed (rc=%s); failure log preserved at %s\n' "$rereg_pk_rc" "$rereg_pk_out" >&2
                                    fi
                                fi
                            fi
                            if [ "$rereg_ok" = true ]; then
                                if [ "$live_rereg_ran" = true ]; then
                                    # R42 F-03: Invalidate any pre-rollback ledger editorsRestored=true
                                    # after rollback lsregister -f ran so live & resumed paths reconcile!
                                    invalidate_ledger_editors_restored "$rb_ledger" || keep_work=true
                                    if [ "$editor_baseline_needs_restore" = true ] || vendor_editor_baseline_has_non_self "$rb_ledger" "ledger" || vendor_editor_baseline_has_non_self "$work/editor-state-before.json" "flat"; then
                                        rb_editors_pending=true
                                    fi
                                fi
                                rb_rereg_pending=false
                                if [ "${rb_txn_active:-false}" = true ] || [ "$txn_owned_by_this_run" = true ]; then
                                    write_rollback_txn_verified "false" "false" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                        "$work/previous.app" "$initial_target_id" "${rollback_slot:-}" "$staged_object_id" \
                                        "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}" || true
                                fi
                                if [ "${FLUX_TEST_KILL_AFTER_REREG_CKPT:-0}" = "1" ]; then
                                    kill -KILL $$
                                fi
                                printf '%s\n' 'Registration failed; previous application restored.' >&2
                            else
                                printf '%s\n' 'Registration failed; previous application bundle restored on disk, but re-registration recovery failed (see warnings above).' >&2
                            fi
            else
                printf '%s\n' 'Installation aborted before registration; previous application restored.' >&2
            fi
        elif [ "$placed" = true ] && [ ! -e "$work/previous.app" ] && [ ! -L "$work/previous.app" ] && [ ! -e "$target" ] && [ ! -L "$target" ]; then
            printf '%s\n' 'Registration failed; incomplete installation removed.' >&2
        fi
        if [ "$repair_started" = true ] || [ "${rb_editors_pending:-false}" = true ]; then
            if [ "$unresolved_child_ownership" = true ]; then
                rb_repair_in_prog=true
                rb_editors_pending=true
                keep_work=true
                printf 'Warning: skipping Quick Look preference and election recovery due to unresolved child process ownership; preserving evidence in %s\n' "$work" >&2
            else
                # B05 & R41 F-06: Only reconcile and retire default Markdown editors AFTER
                # rollback re-registration has completed! If `rb_rereg_pending` is still true
                # and the saved baseline contains any non-self handler (or cannot be verified
                # as empty/self-only), retain `rb_editors_pending=true` and the helper slot.
                if [ "${rb_rereg_pending:-false}" = true ]; then
                    local rereg_ed_class="needs-restore"
                    local rereg_ed_file=""
                    local rereg_ed_mode=""
                    if [ -n "$rb_ledger" ] && [ -f "$rb_ledger" ] && [ ! -L "$rb_ledger" ]; then
                        rereg_ed_file="$rb_ledger"
                        rereg_ed_mode="ledger"
                    elif [ -n "$work" ] && [ -f "$work/editor-state-before.json" ] && [ ! -L "$work/editor-state-before.json" ]; then
                        rereg_ed_file="$work/editor-state-before.json"
                        rereg_ed_mode="flat"
                    fi
                    if [ -n "$rereg_ed_file" ]; then
                        rereg_ed_class=$(/usr/bin/perl -MJSON::PP -e '
                            use strict; use warnings;
                            my ($path, $mode) = @ARGV;
                            open(my $fh, "<:raw", $path) or exit 2;
                            local $/ = undef; my $raw = <$fh>; close($fh);
                            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
                            exit 2 unless ref($obj) eq "HASH";
                            my $self_id = "com.xykong.markdown";
                            my $has = 0;
                            if ($mode eq "ledger") {
                                if (exists $obj->{preEditors}) {
                                    exit 2 unless ref($obj->{preEditors}) eq "HASH";
                                    for my $v (values %{$obj->{preEditors}}) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
                                }
                                if (exists $obj->{preEditorRoles}) {
                                    exit 2 unless ref($obj->{preEditorRoles}) eq "HASH";
                                    for my $rm (values %{$obj->{preEditorRoles}}) {
                                        exit 2 unless ref($rm) eq "HASH";
                                        for my $v (values %$rm) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
                                    }
                                }
                            } elsif (exists($obj->{format}) && defined($obj->{format}) && !ref($obj->{format}) && $obj->{format} eq "role-handlers") {
                                my $roles = $obj->{roles}; exit 2 unless ref($roles) eq "HASH";
                                for my $rm (values %$roles) {
                                    exit 2 unless ref($rm) eq "HASH";
                                    for my $v (values %$rm) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
                                }
                            } else {
                                for my $v (values %$obj) { exit 2 unless defined($v) && !ref($v); $has = 1 if length($v) && lc($v) ne $self_id; }
                            }
                            print($has ? "needs-restore\n" : "no-non-self\n");
                        ' -- "$rereg_ed_file" "$rereg_ed_mode" 2>/dev/null || echo "needs-restore")
                    fi
                    if [ "$rereg_ed_class" = "no-non-self" ]; then
                        rb_editors_pending=false
                    else
                        rb_editors_pending=true
                        keep_work=true
                    fi
                else
                    local ed_cleanup_rc=0
                    local live_force_ed="false"
                    if [ "$live_rereg_ran" = true ] || [ "${rb_editors_pending:-false}" = true ]; then
                        live_force_ed="true"
                    fi
                    reconcile_interrupted_editor_state "$work" "$rb_ledger" "true" "${rollback_slot:-}" "$live_force_ed" || ed_cleanup_rc=$?
                    if [ "$ed_cleanup_rc" -eq 125 ]; then
                        unresolved_child_ownership=true
                        rb_editors_pending=true
                        rb_repair_in_prog=true
                        keep_work=true
                    elif [ "$ed_cleanup_rc" -ne 0 ]; then
                        rb_editors_pending=true
                        rb_repair_in_prog=true
                        keep_work=true
                        printf 'Default Markdown editor recovery failed during rollback (rc=%s); retaining evidence in %s\n' "$ed_cleanup_rc" "$work" >&2
                    else
                        rb_editors_pending=false
                        if [ "${rb_txn_active:-false}" = true ] || [ "$txn_owned_by_this_run" = true ]; then
                            write_rollback_txn_verified "false" "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                                "$work/previous.app" "$initial_target_id" "${rollback_slot:-}" "$staged_object_id" \
                                "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "false" || true
                        fi
                    fi
                fi
                if [ "$repair_started" = true ]; then
                local ql_keys_rc=0
                restore_ql_keys_if_changed || ql_keys_rc=$?
                if [ "$ql_keys_rc" -eq 0 ]; then
                    rb_prefs_pending=false
                    if [ "${rb_txn_active:-false}" = true ] || [ "$txn_owned_by_this_run" = true ]; then
                        write_rollback_txn_verified "false" "${rb_rereg_pending:-false}" "false" "${rb_elec_pending:-false}" \
                            "$work/previous.app" "$initial_target_id" "${rollback_slot:-}" "$staged_object_id" \
                            "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}" || true
                    fi
                elif [ "$ql_keys_rc" -eq 65 ]; then
                    # Permanently malformed/incomplete ledger schema: preserve evidence in $work
                    # without wedging all future installs on an unrecoverable rollback TXN.
                    rb_prefs_pending=false
                    keep_work=true
                elif [ "$ql_keys_rc" -eq 125 ]; then
                    unresolved_child_ownership=true
                    rb_repair_in_prog=true
                    keep_work=true
                    printf 'Quick Look preference recovery left unresolved child ownership; skipping further writes and preserving evidence in %s\n' "$work" >&2
                elif [ "$ql_keys_rc" -ne 0 ]; then
                    keep_work=true
                    printf 'Quick Look preference recovery failed; original snapshot preserved at %s\n' "$ql_snap_plist" >&2
                fi
                if [ "$unresolved_child_ownership" != true ] && [ "$ql_keys_rc" -ne 125 ]; then
                    local ql_elec_rc=0
                    restore_ql_election_if_changed || ql_elec_rc=$?
                    if [ "$ql_elec_rc" -eq 0 ]; then
                        rb_elec_pending=false
                    elif [ "$ql_elec_rc" -eq 65 ]; then
                        # Permanently corrupt/incomplete election ledger: preserve evidence in $work
                        # without leaving a rollback TXN that would wedge all future installs.
                        rb_elec_pending=false
                        keep_work=true
                    elif [ "$ql_elec_rc" -eq 125 ]; then
                        unresolved_child_ownership=true
                        rb_repair_in_prog=true
                        keep_work=true
                        printf 'Quick Look extension election recovery left unresolved child ownership; original snapshot preserved at %s\n' "$ql_election_snap" >&2
                    elif [ "$ql_elec_rc" -ne 0 ]; then
                        keep_work=true
                        printf 'Quick Look extension election recovery failed; original snapshot preserved at %s\n' "$ql_election_snap" >&2
                    fi
                fi
                fi
            fi
        fi
        # B23-02 & R41 F-06: Remove pending_cleanup_slot ONLY after re-registration and editor
        # recovery are no longer pending so the verified staged helper stays available!
        if [ "${rb_rereg_pending:-false}" != true ] && [ "${rb_editors_pending:-false}" != true ] && [ "${rb_repair_in_prog:-false}" != true ] \
            && [ -n "$pending_cleanup_slot" ] && { [ -e "$pending_cleanup_slot" ] || [ -L "$pending_cleanup_slot" ]; }; then
            local rm_slot_rc=0
            remove_verified_bundle_quarantined "$pending_cleanup_slot" "$staged_object_id" "$work" "$work_dir_id" || rm_slot_rc=$?
            if [ "$rm_slot_rc" -ne 0 ]; then
                keep_work=true
                if [ "$rm_slot_rc" -eq 2 ]; then
                    rb_txn_active=true
                fi
                printf 'Failed to remove staged rollback bundle %s (rc=%s); retaining staging directory %s\n' "$pending_cleanup_slot" "$rm_slot_rc" "$work" >&2
            fi
        fi
        # B17-17, B19-01, B19-05, B19-06: Persist pending rollback records whenever restoration
        # is not positively verified against pinned initial_target_id or user-state recovery remains!
        local bundle_restored_on_disk=false
        if [ "$initial_target_state" = "present" ]; then
            if [ "$previous_restored_on_disk" = true ]; then
                bundle_restored_on_disk=true
            elif [ "${mid_swap_ambiguous:-false}" != true ] && [ "${backup_mismatch_detected:-false}" != true ] && [ "${rb_swap_mismatch:-false}" != true ] && [ ! -e "$work/previous.app" ] && [ ! -L "$work/previous.app" ] && [ "$placed" != true ]; then
                local cur_chk_id=""
                cur_chk_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
                if [ -n "$initial_target_id" ] && [ "$cur_chk_id" = "$initial_target_id" ]; then
                    bundle_restored_on_disk=true
                fi
            fi
        else
            if [ ! -e "$target" ] && [ ! -L "$target" ]; then
                bundle_restored_on_disk=true
            fi
        fi
        if [ "$unresolved_child_ownership" = true ] && { [ "$repair_started" = true ] || [ "$repair_in_progress_recorded" = true ]; }; then
            rb_repair_in_prog=true
        fi
        if [ "${rb_txn_active:-false}" = true ] || [ "$txn_owned_by_this_run" = true ] || [ "${rb_rereg_pending:-false}" = true ] || [ "${rb_prefs_pending:-false}" = true ] || [ "${rb_elec_pending:-false}" = true ] || [ "${rb_editors_pending:-false}" = true ] || [ "${rb_repair_in_prog:-false}" = true ]; then
            if [ "$bundle_restored_on_disk" = true ] && [ "$unresolved_child_ownership" != true ] && [ "${rb_rereg_pending:-false}" != true ] && [ "${rb_prefs_pending:-false}" != true ] && [ "${rb_elec_pending:-false}" != true ] && [ "${rb_editors_pending:-false}" != true ] && [ "${rb_repair_in_prog:-false}" != true ]; then
                # B21-02 & B22-01: Persist and read back a terminal rollback record BEFORE verified stage
                # cleanup; retain the cleanup journal and replacement directory if stage verification fails!
                local term_txn_ok=true
                if [ -e "$txn_file" ] || [ -L "$txn_file" ]; then
                    if ! write_rollback_txn_verified "false" "false" "false" "false" \
                        "$work/previous.app" "$initial_target_id" "${rollback_slot:-}" "$staged_object_id" \
                        "$work" "$rb_ledger" "$rb_uid" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "false" "$ql_base_commit_seq" "$ql_base_commit_epoch"; then
                        term_txn_ok=false
                        keep_work=true
                        printf 'Failed to persist terminal rollback completion record %s; retaining recovery inputs in %s.\n' "$txn_file" "$work" >&2
                    fi
                fi
                if [ "$term_txn_ok" = true ]; then
                    local rb_clean_rc=0
                    if [ "$keep_work" = false ] && [ -n "$owned_work" ] && { [ -e "$owned_work" ] || [ -L "$owned_work" ]; }; then
                        cleanup_verified_vendor_stage_dir "$owned_work" "$work_dir_id" "$(id -u)" "$staged_object_id" "$initial_target_id" 0 || rb_clean_rc=$?
                        if [ "$rb_clean_rc" -eq 0 ]; then
                            owned_work=""
                        else
                            keep_work=true
                            printf 'Retaining cleanup record %s because rollback staging cleanup of %s was not verified (rc=%s).\n' "$txn_file" "$owned_work" "$rb_clean_rc" >&2
                        fi
                    fi
                    if [ "$rb_clean_rc" -eq 0 ] && [ "$keep_work" = false ] && [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" != "1" ]; then
                        rm -f "$txn_file" || true
                    fi
                fi
            else
                keep_work=true
                # B20-04: Preserve both backup and staged paths (and resolve actual backup location
                # when mid-swap reversal failed while the old bundle still resides at staged)!
                local final_bak_path="" final_bak_id=""
                if [ "$initial_target_state" = "present" ]; then
                    final_bak_path="$work/previous.app"
                    final_bak_id="$initial_target_id"
                    if [ ! -e "$work/previous.app" ] && [ ! -L "$work/previous.app" ] && [ -d "$work/FluxMarkdown.app" ] && [ ! -L "$work/FluxMarkdown.app" ]; then
                        local cur_stg_bak_id=""
                        cur_stg_bak_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app" 2>/dev/null || true)
                        if [ -n "$initial_target_id" ] && [ "$cur_stg_bak_id" = "$initial_target_id" ]; then
                            final_bak_path="$work/FluxMarkdown.app"
                        fi
                    fi
                fi
                write_rollback_txn_verified "$( [ "$bundle_restored_on_disk" = true ] && echo false || echo true )" \
                    "${rb_rereg_pending:-false}" "${rb_prefs_pending:-false}" "${rb_elec_pending:-false}" \
                    "$final_bak_path" "$final_bak_id" "${rollback_slot:-}" "$staged_object_id" \
                    "$work" "$work/ql-changes.json" "$(id -u)" "$initial_target_state" "$work" "$work_dir_id" "$work/FluxMarkdown.app" "${rb_repair_in_prog:-false}" "$ql_base_commit_seq" "$ql_base_commit_epoch" "${rb_editors_pending:-false}" || true
            fi
        fi
    fi
    if [ "$unresolved_child_ownership" = true ]; then
        keep_work=true
    fi
    if [ "$keep_work" = false ] && [ -n "$owned_work" ] && { [ -e "$owned_work" ] || [ -L "$owned_work" ]; }; then
        local final_clean_rc=0
        local allow_final_prev=0
        if [ "$install_completed" = true ] && [ "$initial_target_state" = "present" ] && [ -n "$initial_target_id" ]; then
            allow_final_prev=1
        fi
        cleanup_verified_vendor_stage_dir "$owned_work" "$work_dir_id" "$(id -u)" "$staged_object_id" "$initial_target_id" "$allow_final_prev" || final_clean_rc=$?
        if [ "$final_clean_rc" -ne 0 ]; then
            keep_work=true
            printf 'Retaining staging path %s untouched because live cleanup verification failed (rc=%s).\n' "$owned_work" "$final_clean_rc" >&2
        fi
    fi
    if [ "$unresolved_child_ownership" = true ] && [ "${signal_exit:-0}" -eq 0 ]; then
        status=125
    fi
    release_lock
    exit "$status"
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM
trap cleanup EXIT

# B35-01: Under BOTH installer locks and BEFORE reconciling pending quarantine or interrupted
# install journals, refuse any install whose resolved source bundle (or any ancestor) overlaps
# a journal-owned stage, backup, or quarantine cleanup path so committed-recovery cleanup can
# NEVER delete a previous.app supplied as the rollback install source!
verify_source_distinct_from_journal_cleanup_paths() {
    /usr/bin/perl -MCwd=abs_path -MFile::Basename=dirname -MJSON::PP -e '
        use Encode ();
        use File::Basename qw(basename);
        my ($src_raw, $txn_p, $quar_p) = @ARGV;
        my $src_real = abs_path($src_raw) // die "Cannot physically resolve source bundle: $src_raw\n";
        my %src_anc_ids = ();
        my @src_anc_paths = ();
        my $cur = $src_real;
        while (1) {
            push @src_anc_paths, $cur;
            if (my @st = stat($cur)) {
                $src_anc_ids{"$st[0]:$st[1]"} = $cur;
            }
            my $par = dirname($cur);
            last if $par eq $cur;
            $cur = $par;
        }
        my $contains_or_eq = sub {
            my ($outer, $inner) = @_;
            return 0 unless defined($outer) && length($outer) && defined($inner) && length($inner);
            my ($ol, $il) = (lc($outer), lc($inner));
            $ol =~ s{/+$}{} unless $ol eq "/";
            $il =~ s{/+$}{} unless $il eq "/";
            return 1 if $il eq $ol || index($il, "$ol/") == 0;
            return 0;
        };
        my $to_fs_bytes = sub {
            my ($s) = @_;
            return Encode::encode("UTF-8", $s, Encode::FB_CROAK | Encode::LEAVE_SRC);
        };
        my @cleanup_paths = ();
        my @cleanup_ids = ();
        for my $jp ($txn_p, $quar_p) {
            next unless defined($jp) && length($jp) && -f $jp && !-l $jp;
            open(my $fh, "<:raw", $jp) or next;
            my $raw = do { local $/; <$fh> };
            close($fh);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            next unless ref($obj) eq "HASH";
            # R62 I-F12: Inspect the actual schema keys (`backup`, `staged`, `target_name`,
            # `expected_bundle_id`, plus stage parent derived from `staged`/`backup` on legacy v1
            # journals) and encode decoded JSON paths to UTF-8 bytes before filesystem/byte checks!
            for my $k (qw(stage_dir backup staged backup_path staged_path rollback_slot ql_work_dir quarantine_dir quarantined_path)) {
                my $v = $obj->{$k};
                if (defined($v) && !ref($v) && length($v)) {
                    my $vb = $to_fs_bytes->($v);
                    push @cleanup_paths, [$jp, $k, $vb];
                    if (($k eq "staged" || $k eq "backup") && (!defined($obj->{stage_dir}) || !length($obj->{stage_dir}))) {
                        my $sp = dirname($vb);
                        if (basename($sp) =~ /^\.flux-/) {
                            push @cleanup_paths, [$jp, "${k}_stage_dir", $sp];
                        }
                    }
                }
            }
            if (defined($obj->{quarantine_dir}) && !ref($obj->{quarantine_dir}) && length($obj->{quarantine_dir})) {
                my $qdb = $to_fs_bytes->($obj->{quarantine_dir});
                for my $nk (qw(target_name base_name)) {
                    if (defined($obj->{$nk}) && !ref($obj->{$nk}) && length($obj->{$nk})) {
                        my $nb = $to_fs_bytes->($obj->{$nk});
                        push @cleanup_paths, [$jp, "quarantined_entry", "$qdb/$nb"];
                    }
                }
            }
            for my $ik (qw(stage_dir_id backup_id staged_id quarantine_dir_id expected_bundle_id expected_id bundle_id)) {
                my $iv = $obj->{$ik};
                if (defined($iv) && !ref($iv) && $iv =~ /^\d+:\d+$/) {
                    push @cleanup_ids, [$jp, $ik, $iv];
                }
            }
        }
        for my $entry (@cleanup_ids) {
            my ($jp, $ik, $iv) = @$entry;
            if (exists $src_anc_ids{$iv}) {
                die "Refusing installation: input source ($src_real) overlaps journal-owned cleanup identity $ik=$iv in $jp. Copy the backup bundle outside the installer staging directory before retrying.\n";
            }
        }
        for my $entry (@cleanup_paths) {
            my ($jp, $k, $p) = @$entry;
            my $pr = abs_path($p) // $p;
            if (my @pst = lstat($p)) {
                if (exists $src_anc_ids{"$pst[0]:$pst[1]"}) {
                    die "Refusing installation: input source ($src_real) overlaps journal-owned cleanup path $k=$p in $jp. Copy the backup bundle outside the installer staging directory before retrying.\n";
                }
            }
            if (my @prst = stat($pr)) {
                if (exists $src_anc_ids{"$prst[0]:$prst[1]"}) {
                    die "Refusing installation: input source ($src_real) overlaps journal-owned cleanup path $k=$pr in $jp. Copy the backup bundle outside the installer staging directory before retrying.\n";
                }
            }
            if ($contains_or_eq->($pr, $src_real) || $contains_or_eq->($src_real, $pr)) {
                die "Refusing installation: input source ($src_real) overlaps journal-owned cleanup path $k=$pr in $jp. Copy the backup bundle outside the installer staging directory before retrying.\n";
            }
        }
    ' -- "$source_app" "$txn_file" "$quarantine_journal_file"
}

# B06 & R42 F-14: Reconcile any abandoned native GUI Quick Look repair ledger AND capture our
# vendor baseline snapshots under the ALREADY-HELD shared native repair lock (FD 7, acquired by
# `acquire_lock` before journal replay), keeping FD 7 held across the full transaction and rollback!
reconcile_native_gui_ledger_and_capture_baseline() {
    if [ "$ql_native_repair_lock_acquired" != true ]; then
        printf 'Internal error: native Quick Look repair lock (FD 7) is not held.\n' >&2
        return 1
    fi

    local recon_rc=0
    if [ -e "$ql_native_gui_ledger_file" ] || [ -L "$ql_native_gui_ledger_file" ]; then
        /usr/bin/perl -MJSON::PP -MCwd=realpath -MIO::Handle -MB -e '
            use strict;
            use warnings;
            use Encode ();
            my ($ledger_path, $defaults_bin, $pluginkit_bin, $cmd_to, $unresolved_file, $user_unresolved_file, $sup_code) = @ARGV;
            my $domain = "com.apple.preferences.extensions.QuickLook";
            my $ext_id = "com.xykong.Markdown.QuickLook";
            my $app_id = "com.xykong.markdown";
            my @st = lstat($ledger_path);
            exit 0 if !@st && $!{ENOENT};
            die "Could not inspect native Quick Look repair ledger $ledger_path: $!\n" unless @st;
            die "Refusing unsafe native Quick Look repair ledger path: $ledger_path\n" if -l _ || !-f _;

            sub run_sup {
                my (@cmd) = @_;
                my $out_f = "$ledger_path.sup.out.$$";
                my $err_f = "$ledger_path.sup.err.$$";
                my $rc_raw = system("/usr/bin/perl", "-e", $sup_code, "--", $cmd_to, $out_f, $err_f, $unresolved_file, $user_unresolved_file, "", @cmd);
                # R41 F-10: Decode spawn failure (-1), signal death (& 127 -> 128 + sig), and normal exit separately!
                my $rc;
                if ($rc_raw == -1) {
                    $rc = 127;
                } elsif (($rc_raw & 127) != 0) {
                    $rc = 128 + ($rc_raw & 127);
                } else {
                    $rc = $rc_raw >> 8;
                }
                # R43 F-08: Strictly read supervised stdout/stderr capture files (verifying regular
                # non-symlink file + clean open/read/close) so a missing or unreadable pluginkit
                # stdout capture NEVER masquerades as empty output and retires an active GUI ledger!
                my $read_cap_strict = sub {
                    my ($cpath, $label) = @_;
                    my @cst = lstat($cpath);
                    return (0, "", "missing capture file $label ($cpath): $!") unless @cst;
                    return (0, "", "unsafe non-regular capture file $label ($cpath)") if -l _ || !-f _;
                    open(my $cfh, "<:raw", $cpath) or return (0, "", "cannot open capture file $label ($cpath): $!");
                    my $buf = "";
                    while (1) {
                        my $n = sysread($cfh, my $chunk, 65536);
                        if (!defined $n) {
                            my $e = "$!";
                            close($cfh);
                            return (0, "", "read error on capture file $label ($cpath): $e");
                        }
                        last if $n == 0;
                        $buf .= $chunk;
                    }
                    close($cfh) or return (0, "", "close error on capture file $label ($cpath): $!");
                    return (1, $buf, "");
                };
                my ($out_ok, $out, $out_io_err) = $read_cap_strict->($out_f, "stdout");
                my ($err_ok, $err, $err_io_err) = $read_cap_strict->($err_f, "stderr");
                unlink($out_f, $err_f);
                if ($rc == 125) {
                    warn "Native Quick Look ledger reconciliation left unresolved child ownership.\n";
                    exit 125;
                }
                if (!$out_ok) {
                    die "Supervised command stdout capture unreadable ($out_io_err); keeping $ledger_path.\n";
                }
                if (!$err_ok && $rc != 0) {
                    $err = $err_io_err;
                }
                return ($rc, $out, $err);
            }

            open(my $fh, "<:raw", $ledger_path) or die "Unreadable native ledger $ledger_path: $!\n";
            local $/ = undef;
            my $raw = <$fh>;
            close($fh);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            die "Corrupt native ledger $ledger_path\n" unless ref($obj) eq "HASH";
            my $state = $obj->{transactionState};
            my $schema = exists($obj->{schemaVersion}) ? $obj->{schemaVersion} : 1;
            die "Unsupported schemaVersion in $ledger_path\n" unless defined($schema) && !ref($schema) && !JSON::PP::is_bool($schema) && ($schema == 1 || $schema == 2);
            my $tx_id = $obj->{transactionID};
            die "Invalid transactionID in $ledger_path\n" unless defined($tx_id) && !ref($tx_id) && length($tx_id) > 0;

            sub checkpoint_same_tx {
                my @st2 = lstat($ledger_path);
                die "Ledger changed before checkpoint\n" unless @st2 && !-l _ && -f _;
                open(my $f2, "<:raw", $ledger_path) or die "Cannot reread ledger before checkpoint\n";
                local $/ = undef;
                my $r2 = <$f2>;
                close($f2);
                my $o2 = eval { JSON::PP->new->utf8->decode($r2) };
                die "Ledger transactionID changed concurrently before checkpoint\n"
                    unless ref($o2) eq "HASH" && defined($o2->{transactionID}) && $o2->{transactionID} eq $tx_id;
                my $tmp = "$ledger_path.ckpt.$$";
                my $enc = JSON::PP->new->utf8->canonical->encode($obj);
                open(my $cfh, ">:raw", $tmp) or die "Cannot open ledger checkpoint $tmp: $!\n";
                print $cfh "$enc\n" or do { close($cfh); unlink($tmp); die "Cannot write ledger checkpoint: $!\n"; };
                $cfh->flush() and defined($cfh->sync()) or do { close($cfh); unlink($tmp); die "Cannot fsync ledger checkpoint: $!\n"; };
                close($cfh) or do { unlink($tmp); die "Cannot close ledger checkpoint: $!\n"; };
                rename($tmp, $ledger_path) or do { unlink($tmp); die "Cannot commit ledger checkpoint: $!\n"; };
                { require Fcntl; require File::Basename; sysopen(my $dfh, File::Basename::dirname($ledger_path), Fcntl::O_RDONLY()) or die "Cannot open ledger dir: $!\n"; defined($dfh->sync()) or die "Cannot fsync ledger dir: $!\n"; close($dfh) or die "Cannot close ledger dir: $!\n"; }
            }

            sub unlink_same_tx {
                my @st2 = lstat($ledger_path);
                die "Ledger changed before retirement\n" unless @st2 && !-l _ && -f _;
                open(my $f2, "<:raw", $ledger_path) or die "Cannot reread ledger before retirement\n";
                local $/ = undef;
                my $r2 = <$f2>;
                close($f2);
                my $o2 = eval { JSON::PP->new->utf8->decode($r2) };
                die "Ledger transactionID changed concurrently before retirement\n"
                    unless ref($o2) eq "HASH" && defined($o2->{transactionID}) && $o2->{transactionID} eq $tx_id;
                unlink($ledger_path) or die "Failed to unlink reconciled native ledger $ledger_path: $!\n";
            }

            if (defined($state) && $state eq "committed") {
                unlink_same_tx();
                exit 0;
            }
            die "Unsupported native ledger transactionState in $ledger_path\n" unless defined($state) && $state eq "active";

            # R41 F-14: Always validate preEditors / preEditorRoles when present (even when editorsRestored=true)
            # and enforce full active schema-2 election dependencies upfront before any system writes!
            die "Invalid editorsRestored in $ledger_path\n" unless exists($obj->{editorsRestored}) && JSON::PP::is_bool($obj->{editorsRestored});
            my $has_pe = exists($obj->{preEditors}) && defined($obj->{preEditors});
            my $has_pr = exists($obj->{preEditorRoles}) && defined($obj->{preEditorRoles});
            my $has_non_self = 0;
            if ($has_pe) {
                die "Malformed preEditors\n" unless ref($obj->{preEditors}) eq "HASH";
                for my $k (keys %{$obj->{preEditors}}) {
                    die "Malformed preEditors key\n" unless defined($k) && length($k) > 0;
                    my $v = $obj->{preEditors}{$k};
                    die "Malformed preEditors entry\n" unless defined($v) && !ref($v);
                    $has_non_self = 1 if length($v) > 0 && lc($v) ne $app_id;
                }
            }
            if ($has_pr) {
                die "Malformed preEditorRoles\n" unless ref($obj->{preEditorRoles}) eq "HASH";
                for my $k (keys %{$obj->{preEditorRoles}}) {
                    die "Malformed preEditorRoles key\n" unless defined($k) && length($k) > 0;
                    my $rm = $obj->{preEditorRoles}{$k};
                    die "Malformed preEditorRoles entry\n" unless ref($rm) eq "HASH";
                    for my $rk (keys %$rm) {
                        die "Malformed preEditorRoles role key\n" unless defined($rk) && length($rk) > 0;
                        my $v = $rm->{$rk};
                        die "Malformed preEditorRoles value\n" unless defined($v) && !ref($v);
                        $has_non_self = 1 if length($v) > 0 && lc($v) ne $app_id;
                    }
                }
            }
            if (!$obj->{editorsRestored}) {
                die "Missing pre-editor baseline in active native ledger $ledger_path\n" unless $has_pe || $has_pr;
                die "Interrupted GUI repair has un-restored default Markdown editors; launch FluxMarkdown to reconcile first.\n" if $has_non_self;
            }

            if ($schema >= 2) {
                for my $bf (qw(
                    hasPreDisplayOrder
                    hasPreUserHasOrdered
                    wroteDisplayOrder
                    displayOrderIntent
                    wroteUserHasOrdered
                    userHasOrderedIntent
                    wrotePluginElection
                )) {
                    die "Native schema-2 ledger $ledger_path missing boolean $bf\n"
                        unless exists($obj->{$bf}) && JSON::PP::is_bool($obj->{$bf});
                }
                my $rb_chk = $obj->{pluginElectionRollbackState};
                my %valid_rb = map { $_ => 1 } qw(unknown not-needed pending committed retired retired-ledger-failed rolled-back already-settled preserved-external);
                die "Unsupported pluginElectionRollbackState in $ledger_path\n"
                    unless defined($rb_chk) && !ref($rb_chk) && $valid_rb{$rb_chk};
                my %valid_prior_v2 = map { $_ => 1 } qw(unknown enabled disabled default absent unmatched ambiguous);
                if (exists($obj->{priorPluginElection}) && defined($obj->{priorPluginElection})) {
                    die "Unsupported priorPluginElection in $ledger_path\n"
                        unless !ref($obj->{priorPluginElection}) && $valid_prior_v2{$obj->{priorPluginElection}};
                }
                # F-03: Accept valid pre-intent schema-2 baseline (unknown/unknown/wrote=false) as
                # zero election work; reject ambiguous unknown combinations!
                if ($rb_chk eq "unknown") {
                    die "Unsupported pluginElectionRollbackState unknown in $ledger_path\n"
                        unless !$obj->{wrotePluginElection}
                            && defined($obj->{priorPluginElection})
                            && !ref($obj->{priorPluginElection})
                            && $obj->{priorPluginElection} eq "unknown";
                }
                # F-04 & R41 F-14: Match native validateCompleteActiveV2Ledger dependent checks on v2!
                if ($obj->{hasPreUserHasOrdered}) {
                    die "Invalid preUserHasOrdered\n" unless exists($obj->{preUserHasOrdered}) && JSON::PP::is_bool($obj->{preUserHasOrdered});
                } elsif (defined($obj->{preUserHasOrdered})) {
                    die "Contradictory preUserHasOrdered\n";
                }
                if ($obj->{hasPreDisplayOrder}) {
                    die "Invalid preDisplayOrder\n"
                        unless ref($obj->{preDisplayOrder}) eq "ARRAY"
                            && !grep { !defined($_) || ref($_) } @{$obj->{preDisplayOrder}};
                } elsif (defined($obj->{preDisplayOrder})) {
                    die "Contradictory preDisplayOrder\n";
                }
                if ($obj->{wrotePluginElection} || $rb_chk eq "pending") {
                    my $v2_prior = $obj->{priorPluginElection};
                    die "Invalid priorPluginElection in schema-2 ledger\n"
                        unless defined($v2_prior) && !ref($v2_prior) && ($v2_prior eq "disabled" || $v2_prior eq "default" || $v2_prior eq "absent");
                    my $v2_ep = $obj->{expectedExtensionPath};
                    die "Missing valid absolute expectedExtensionPath in schema-2 ledger\n"
                        unless defined($v2_ep) && !ref($v2_ep) && $v2_ep =~ m{^/};
                }
            }

            # B-04 & F-04: Validate ALL dependent active-ledger baselines, election rollback path,
            # and written values BEFORE performing any preference/pluginkit writes!
            my $rb_st = $obj->{pluginElectionRollbackState};
            my %term = map { $_ => 1 } qw(not-needed retired rolled-back already-settled preserved-external);
            my $is_valid_pre_intent_v2 = ($schema >= 2 && defined($rb_st) && $rb_st eq "unknown" && !$obj->{wrotePluginElection} && defined($obj->{priorPluginElection}) && $obj->{priorPluginElection} eq "unknown");
            my $elec_needed = !$is_valid_pre_intent_v2 && ((defined($rb_st) && $rb_st eq "pending") || ($obj->{wrotePluginElection} && !(defined($rb_st) && $term{$rb_st})));
            my $prior = $obj->{priorPluginElection};
            my $exp_path = $obj->{expectedExtensionPath};
            if ($elec_needed) {
                die "Invalid priorPluginElection\n" unless defined($prior) && ($prior eq "disabled" || $prior eq "default" || $prior eq "absent");
                if ($schema >= 2) {
                    die "Missing valid absolute expectedExtensionPath\n" unless defined($exp_path) && !ref($exp_path) && $exp_path =~ m{^/};
                }
            }

            my $need_user_flag = ($obj->{userHasOrderedIntent} || $obj->{wroteUserHasOrdered}) ? 1 : 0;
            my $has_pre_flag = 0;
            my $pre_flag = undef;
            if ($need_user_flag) {
                die "Missing boolean hasPreUserHasOrdered\n" unless exists($obj->{hasPreUserHasOrdered}) && JSON::PP::is_bool($obj->{hasPreUserHasOrdered});
                $has_pre_flag = $obj->{hasPreUserHasOrdered} ? 1 : 0;
                $pre_flag = $obj->{preUserHasOrdered};
                die "Invalid preUserHasOrdered\n" if $has_pre_flag && !JSON::PP::is_bool($pre_flag);
                die "Contradictory preUserHasOrdered\n" if !$has_pre_flag && defined($pre_flag);
                if ($schema >= 2) {
                    die "Invalid or contradictory writtenUserHasOrdered in schema-2 ledger\n"
                        unless exists($obj->{writtenUserHasOrdered})
                            && JSON::PP::is_bool($obj->{writtenUserHasOrdered})
                            && $obj->{writtenUserHasOrdered};
                }
            } elsif ($schema >= 2 && defined($obj->{writtenUserHasOrdered})) {
                die "Invalid writtenUserHasOrdered in schema-2 ledger\n"
                    unless JSON::PP::is_bool($obj->{writtenUserHasOrdered});
            }

            my $need_disp_order = ($obj->{displayOrderIntent} || $obj->{wroteDisplayOrder}) ? 1 : 0;
            my $has_pre_ord = 0;
            my $pre_ord = undef;
            my $written_ord = undef;
            if ($need_disp_order) {
                die "Missing boolean hasPreDisplayOrder\n" unless exists($obj->{hasPreDisplayOrder}) && JSON::PP::is_bool($obj->{hasPreDisplayOrder});
                $has_pre_ord = $obj->{hasPreDisplayOrder} ? 1 : 0;
                $pre_ord = $obj->{preDisplayOrder};
                if ($has_pre_ord) {
                    die "Invalid preDisplayOrder\n" unless ref($pre_ord) eq "ARRAY" && !grep { !defined($_) || ref($_) } @$pre_ord;
                } else {
                    die "Contradictory preDisplayOrder\n" if defined($pre_ord);
                }
                $written_ord = $obj->{writtenDisplayOrder};
                if ($schema >= 2) {
                    die "Missing or invalid writtenDisplayOrder in schema-2 ledger\n"
                        unless defined($written_ord)
                            && ref($written_ord) eq "ARRAY"
                            && scalar(@$written_ord) > 0
                            && !grep { !defined($_) || ref($_) } @$written_ord;
                } else {
                    if (defined($written_ord)) {
                        die "Invalid writtenDisplayOrder\n" unless ref($written_ord) eq "ARRAY" && !grep { !defined($_) || ref($_) } @$written_ord;
                    } else {
                        my @base = $has_pre_ord ? @$pre_ord : ();
                        $written_ord = [$ext_id, grep { $_ ne $ext_id } @base];
                    }
                }
            }

            sub export_ql_json {
                my ($rc, $out, $err) = run_sup($defaults_bin, "export", $domain, "-");
                if ($rc == 0) {
                    die "Empty Quick Look export\n" unless length($out) > 0;
                    my $pf = "$ledger_path.pl.$$";
                    open(my $w, ">:raw", $pf) or die "Cannot write temp plist: $!\n";
                    print $w $out;
                    close($w);
                    # R62 I-F06: Read ONLY `userHasOrdered` and `displayOrder` via key-scoped
                    # `plutil -type` / `-extract` after confirming a dictionary root via `xml1`,
                    # so unrelated `<date>` / `<data>` / non-finite `<real>` plist keys never fail!
                    my ($xrc, $xout, $xerr) = run_sup("/usr/bin/plutil", "-convert", "xml1", "-o", "-", $pf);
                    if ($xrc != 0) {
                        unlink($pf);
                        die "Failed to parse Quick Look plist: $xerr\n";
                    }
                    if ($xout !~ m{<plist\b[^>]*>\s*<dict(?:\s*/>|>)}s) {
                        unlink($pf);
                        die "Quick Look export root is not a dictionary\n";
                    }
                    my %d = ();
                    my ($urc, $utype, $uerr) = run_sup("/usr/bin/plutil", "-type", "userHasOrdered", $pf);
                    if ($urc == 0) {
                        $utype =~ s/^\s+|\s+$//g;
                        if ($utype eq "bool") {
                            my ($vrc, $vout, $verr) = run_sup("/usr/bin/plutil", "-extract", "userHasOrdered", "raw", "-o", "-", $pf);
                            if ($vrc != 0) {
                                unlink($pf);
                                die "Failed to extract userHasOrdered from Quick Look plist: $verr\n";
                            }
                            $vout =~ s/^\s+|\s+$//g;
                            if ($vout eq "true") {
                                $d{userHasOrdered} = JSON::PP::true;
                            } elsif ($vout eq "false") {
                                $d{userHasOrdered} = JSON::PP::false;
                            } else {
                                $d{userHasOrdered} = "non-bool:$vout";
                            }
                        } else {
                            $d{userHasOrdered} = "non-bool:$utype";
                        }
                    } elsif (lc("$uerr\n$utype") !~ /no value at that key path/) {
                        unlink($pf);
                        die "Failed to inspect userHasOrdered type in Quick Look plist: $uerr\n";
                    }
                    my ($drc, $dtype, $derr) = run_sup("/usr/bin/plutil", "-type", "displayOrder", $pf);
                    if ($drc == 0) {
                        $dtype =~ s/^\s+|\s+$//g;
                        if ($dtype eq "array") {
                            my ($jrc, $jout, $jerr) = run_sup("/usr/bin/plutil", "-extract", "displayOrder", "json", "-o", "-", $pf);
                            if ($jrc != 0) {
                                # Non-JSON element inside displayOrder (e.g. <date>/<data>) -> mark malformed array element
                                $d{displayOrder} = [{}];
                            } else {
                                my $arr = eval { JSON::PP->new->utf8->decode($jout) };
                                $d{displayOrder} = (ref($arr) eq "ARRAY") ? $arr : [{}];
                            }
                        } else {
                            $d{displayOrder} = "non-array:$dtype";
                        }
                    } elsif (lc("$derr\n$dtype") !~ /no value at that key path/) {
                        unlink($pf);
                        die "Failed to inspect displayOrder type in Quick Look plist: $derr\n";
                    }
                    unlink($pf);
                    return \%d;
                }
                if (lc("$err\n$out") =~ /does not exist/) {
                    my ($drc, $dout, $derr) = run_sup($defaults_bin, "domains");
                    if ($drc == 0) {
                        my %doms = map { s/^\s+|\s+$//gr => 1 } split(/,/, $dout);
                        return {} unless $doms{$domain};
                    }
                }
                die "Could not export Quick Look preferences (rc=$rc)\n";
            }

            if ($need_user_flag) {
                my $live = export_ql_json();
                # R41 F-09: Distinguish absent, valid boolean, and wrong-typed live values!
                if (exists($live->{userHasOrdered})) {
                    die "Malformed live userHasOrdered value (expected boolean); retaining native ledger\n"
                        unless JSON::PP::is_bool($live->{userHasOrdered});
                }
                if (exists($live->{userHasOrdered}) && $live->{userHasOrdered}) {
                    my ($wrc, $wo, $we) = $has_pre_flag
                        ? run_sup($defaults_bin, "write", $domain, "userHasOrdered", "-bool", ($pre_flag ? "true" : "false"))
                        : run_sup($defaults_bin, "delete", $domain, "userHasOrdered");
                    die "Failed restoring userHasOrdered: $we\n" unless $wrc == 0;
                    my $rb = export_ql_json();
                    if ($has_pre_flag) {
                        die "Readback mismatch for userHasOrdered\n" unless exists($rb->{userHasOrdered}) && JSON::PP::is_bool($rb->{userHasOrdered}) && (!!$rb->{userHasOrdered} == !!$pre_flag);
                    } else {
                        die "Readback mismatch deleting userHasOrdered\n" if exists($rb->{userHasOrdered});
                    }
                }
                # F-05: Atomically clear reconciled userHasOrdered ownership & intent under the
                # lock so a retry after a later pluginkit failure never undoes a newer user choice!
                $obj->{wroteUserHasOrdered} = JSON::PP::false;
                $obj->{userHasOrderedIntent} = JSON::PP::false;
                $obj->{userHasOrderedObservedComplete} = JSON::PP::false if exists($obj->{userHasOrderedObservedComplete});
                delete $obj->{writtenUserHasOrdered};
                checkpoint_same_tx();
            }

            if ($need_disp_order) {
                my $live = export_ql_json();
                # R41 F-09: Reject wrong-typed live displayOrder (non-array or non-string elements)
                # as unreadable and retain the ledger instead of treating it as a user edit!
                if (exists($live->{displayOrder})) {
                    my $live_ord_chk = $live->{displayOrder};
                    die "Malformed live displayOrder value (expected string array); retaining native ledger\n"
                        unless ref($live_ord_chk) eq "ARRAY";
                    for my $el (@$live_ord_chk) {
                        die "Malformed live displayOrder element (expected string); retaining native ledger\n"
                            unless defined($el) && !ref($el) && !JSON::PP::is_bool($el)
                                && ((B::svref_2object(\$el)->FLAGS & B::SVf_POK()) != 0);
                    }
                }
                my $live_ord = $live->{displayOrder};
                if (ref($live_ord) eq "ARRAY" && JSON::PP->new->encode($live_ord) eq JSON::PP->new->encode($written_ord)) {
                    my ($wrc, $wo, $we) = $has_pre_ord
                        ? run_sup($defaults_bin, "write", $domain, "displayOrder", "-array", @$pre_ord)
                        : run_sup($defaults_bin, "delete", $domain, "displayOrder");
                    die "Failed restoring displayOrder: $we\n" unless $wrc == 0;
                    my $rb = export_ql_json();
                    if ($has_pre_ord) {
                        die "Readback mismatch for displayOrder\n"
                            unless ref($rb->{displayOrder}) eq "ARRAY" && JSON::PP->new->encode($rb->{displayOrder}) eq JSON::PP->new->encode($pre_ord);
                    } else {
                        die "Readback mismatch deleting displayOrder\n" if exists($rb->{displayOrder});
                    }
                }
                # F-05: Atomically clear reconciled displayOrder ownership & intent under the lock!
                $obj->{wroteDisplayOrder} = JSON::PP::false;
                $obj->{displayOrderIntent} = JSON::PP::false;
                $obj->{displayOrderObservedComplete} = JSON::PP::false if exists($obj->{displayOrderObservedComplete});
                delete $obj->{writtenDisplayOrder};
                checkpoint_same_tx();
            }

            if ($elec_needed) {
                my $query_matches = sub {
                    my ($prc, $pout, $perr) = run_sup($pluginkit_bin, "-m", "-v", "-i", $ext_id);
                    die "pluginkit query failed (rc=$prc)\n" unless $prc == 0;
                    my @m;
                    my @all;
                    for my $ln (split(/\r?\n/, $pout)) {
                        next unless $ln =~ /^\s*([+\-!?])?\s*\Q$ext_id\E(?=$|\(|\s)/;
                        my $mk = $1 // "";
                        my $st_val = ($mk eq "+" ? "enabled" : ($mk eq "-" ? "disabled" : "default"));
                        (my $trimmed = $ln) =~ s/\s+$//;
                        my ($pp) = ($trimmed =~ /(?:^|\s)(\/.*)$/);
                        $pp = defined($pp) ? $pp : "";
                        $pp =~ s/^\s+|\s+$//g;
                        push @all, $st_val;
                        if (defined($exp_path) && length($exp_path) > 0) {
                            die "Unparseable pluginkit row missing absolute path for $ext_id\n" unless length($pp) > 0;
                            # R62 I-F11: Encode JSON-decoded expectedExtensionPath to UTF-8 bytes so
                            # byte-level comparison against raw pluginkit output works for non-ASCII paths!
                            my $exp_path_fs = Encode::encode("UTF-8", $exp_path, Encode::FB_CROAK | Encode::LEAVE_SRC);
                            my $ne = eval { realpath($exp_path_fs) } // $exp_path_fs;
                            my $nc = eval { realpath($pp) } // $pp;
                            next unless $pp eq $exp_path_fs || $nc eq $ne;
                        }
                        push @m, $st_val;
                    }
                    return (\@m, \@all);
                };
                my ($m_ref, $all_ref) = $query_matches->();
                my @matches = @$m_ref;
                my @all_rows = @$all_ref;
                if (@matches == 0) {
                    # F-06: Retain total identifier match count before path filtering so a relocated
                    # disabled copy (-) is NEVER misclassified as absent and retired automatically!
                    if (@all_rows == 0) {
                        die "Expected extension copy not found in pluginkit\n" unless $prior eq "absent";
                    } elsif (@all_rows == 1) {
                        if ($all_rows[0] eq "disabled" && $prior ne "disabled") {
                            die "Extension is explicitly disabled in System Settings; open FluxMarkdown and choose Keep Disabled Setting first.\n";
                        }
                        die "Expected extension copy not found at recorded path (relocated copy present); open FluxMarkdown to reconcile first.\n";
                    } else {
                        die "Ambiguous pluginkit election entries\n";
                    }
                } elsif (@matches > 1) {
                    die "Ambiguous pluginkit election entries\n";
                } else {
                    my $cur = $matches[0];
                    if ($prior eq "disabled") {
                        if ($cur eq "enabled") {
                            my ($irc, $io, $ie) = run_sup($pluginkit_bin, "-e", "ignore", "-i", $ext_id);
                            die "Failed restoring disabled election: $ie\n" unless $irc == 0;
                            my ($rb_ref, undef) = $query_matches->();
                            die "Readback mismatch restoring disabled election\n" unless @$rb_ref == 1 && $rb_ref->[0] eq "disabled";
                        } elsif ($cur ne "disabled") {
                            die "Unexpected election state $cur for prior disabled copy\n";
                        }
                    } else {
                        die "Extension is explicitly disabled in System Settings; open FluxMarkdown and choose Keep Disabled Setting first.\n" if $cur eq "disabled";
                        if ($cur eq "enabled") {
                            my ($irc, $io, $ie) = run_sup($pluginkit_bin, "-e", "default", "-i", $ext_id);
                            die "Failed restoring default election: $ie\n" unless $irc == 0;
                            my ($rb_ref, undef) = $query_matches->();
                            die "Readback mismatch restoring default election\n" unless @$rb_ref == 1 && $rb_ref->[0] eq "default";
                        }
                    }
                }
            }
            unlink_same_tx();
            exit 0;
        ' -- "$ql_native_gui_ledger_file" "$defaults_bin" "$pluginkit_bin" "${FLUX_QL_ROLLBACK_CMD_TIMEOUT_SECONDS:-15}" "$lock_unresolved_file" "${ql_user_unresolved_file:-}" "$PERL_GROUP_SUPERVISOR" || recon_rc=$?
    fi
    if [ "$recon_rc" -eq 125 ]; then
        unresolved_child_ownership=true
        keep_work_on_exit=true
        return 125
    elif [ "$recon_rc" -ne 0 ]; then
        return "$recon_rc"
    fi

    local snap_rc=0
    snapshot_ql_keys || snap_rc=$?
    if [ "$snap_rc" -ne 0 ]; then
        return "$snap_rc"
    fi
    snapshot_ql_election || snap_rc=$?
    return "$snap_rc"
}

# R46 F-03: Durable placement receipt written on committed install and verified on
# `--uninstall --appdir` so uninstalling the Homebrew cask NEVER deletes an unrelated
# application, user directory, or symlink placed at FluxMarkdown.app after ownership changes,
# while still removing either the exact installed placement OR a legitimately upgraded
# signed FluxMarkdown bundle.
write_install_receipt_verified() {
    local dst="$1"
    local obj_id="$2"
    [ -n "$dst" ] && [ -n "$obj_id" ] || return 1
    local bver="" sver=""
    bver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$dst/Contents/Info.plist" 2>/dev/null || true)
    sver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$dst/Contents/Info.plist" 2>/dev/null || true)
    /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -MFcntl -MFile::Basename -e '
        use strict; use warnings;
        my ($rpath, $dst, $obj_id, $bver, $sver, $uid) = @ARGV;
        exit 1 if -l $rpath || (-e $rpath && !-f $rpath);
        my $dst_str = eval { Encode::decode("UTF-8", $dst, Encode::FB_CROAK | Encode::LEAVE_SRC) }; exit 1 if $@;
        my $obj_str = eval { Encode::decode("UTF-8", $obj_id, Encode::FB_CROAK | Encode::LEAVE_SRC) }; exit 1 if $@;
        my $bver_str = eval { Encode::decode("UTF-8", $bver, Encode::FB_CROAK | Encode::LEAVE_SRC) }; exit 1 if $@;
        my $sver_str = eval { Encode::decode("UTF-8", $sver, Encode::FB_CROAK | Encode::LEAVE_SRC) }; exit 1 if $@;
        my $uid_str = eval { Encode::decode("UTF-8", $uid, Encode::FB_CROAK | Encode::LEAVE_SRC) }; exit 1 if $@;
        my $dir = dirname($rpath);
        my $rand_hex = sprintf("%06x%06x", int(rand(0x1000000)), int(rand(0x1000000)));
        my $tmp = "$dir/.flux-placement-receipt.$$.$rand_hex.tmp";
        my $flags = O_WRONLY | O_CREAT | O_EXCL | (eval { O_NOFOLLOW() } || 0);
        sysopen(my $fh, $tmp, $flags, 0600) or exit 1;
        binmode($fh);
        my $obj = {
            schema_version => 2,
            bundle_identifier => "com.xykong.Markdown",
            target => $dst_str,
            installed_object_id => $obj_str,
            bundle_version => $bver_str,
            short_version => $sver_str,
            user_uid => $uid_str,
        };
        print $fh JSON::PP->new->utf8->canonical->encode($obj), "\n" or do { close($fh); unlink($tmp); exit 1; };
        $fh->flush() and defined($fh->sync()) or do { close($fh); unlink($tmp); exit 1; };
        close($fh) or do { unlink($tmp); exit 1; };
        rename($tmp, $rpath) or do { unlink($tmp); exit 1; };
        opendir(my $dh, $dir) or exit 1;
        my $dfd = fileno($dh);
        if (!defined($dfd)) { closedir($dh); exit 1; }
        open(my $dfh, "<&", $dfd) or do { closedir($dh); exit 1; };
        my $dsync = defined($dfh->sync());
        close($dfh);
        closedir($dh);
        exit($dsync ? 0 : 1);
    ' -- "$placement_receipt_file" "$dst" "$obj_id" "$bver" "$sver" "$(id -u)" 2>/dev/null
}

perform_verified_uninstall() {
    if [ ! -e "$app_dir" ] && [ ! -L "$app_dir" ]; then
        return 0
    fi
    if [ -L "$app_dir" ] || [ ! -d "$app_dir" ]; then
        printf 'Refusing uninstall: application directory %s is not a real directory; preserving untouched.\n' "$app_dir" >&2
        return 1
    fi
    local lock_rc=0
    acquire_lock || lock_rc=$?
    if [ "$lock_rc" -eq 20 ]; then
        return 0
    fi
    if [ "$lock_rc" -ne 0 ]; then
        return "$lock_rc"
    fi
    if [ ! -e "$app_dir" ] && [ ! -L "$app_dir" ]; then
        release_lock
        return 0
    fi
    # R59 B-F03: Reconcile any pending Quick Look commit, quarantine cleanup, or interrupted
    # install transaction under the acquired locks BEFORE deciding what to uninstall so removing
    # the live app never strands a pending journal behind a missing backup!
    local rec_commit_rc=0
    reconcile_ql_user_pending_commit || rec_commit_rc=$?
    if [ "$rec_commit_rc" -ne 0 ]; then
        printf 'Refusing to uninstall %s: pending Quick Look commit reconciliation failed (rc=%d); resolve the pending installation before uninstalling.\n' "$target" "$rec_commit_rc" >&2
        release_lock
        return "$rec_commit_rc"
    fi
    local rec_q_rc=0
    reconcile_pending_quarantine_cleanup || rec_q_rc=$?
    if [ "$rec_q_rc" -ne 0 ]; then
        printf 'Refusing to uninstall %s: pending quarantine cleanup reconciliation failed (rc=%d); resolve the pending cleanup before uninstalling.\n' "$target" "$rec_q_rc" >&2
        release_lock
        return "$rec_q_rc"
    fi
    local rec_txn_rc=0
    reconcile_interrupted_install_txn || rec_txn_rc=$?
    if [ "$rec_txn_rc" -ne 0 ]; then
        printf 'Refusing to uninstall %s: interrupted installation transaction could not be reconciled (rc=%d); re-run the installer or inspect %s before retrying uninstall.\n' "$target" "$rec_txn_rc" "$app_dir" >&2
        if [ "$rec_txn_rc" -eq 125 ]; then
            unresolved_child_ownership=true
            keep_work_on_exit=true
        fi
        release_lock
        return "$rec_txn_rc"
    fi
    local dst="$target"
    if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
        if [ -f "$placement_receipt_file" ] && [ ! -L "$placement_receipt_file" ]; then
            rm -f "$placement_receipt_file" || true
        fi
        release_lock
        return 0
    fi
    if [ -L "$dst" ] || [ ! -d "$dst" ]; then
        printf 'Refusing to uninstall %s: target is a symlink or non-directory rather than a FluxMarkdown bundle; preserving untouched.\n' "$dst" >&2
        release_lock
        return 1
    fi
    local pre_id=""
    pre_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$pre_id" ]; then
        printf 'Refusing to uninstall %s: could not read directory identity; preserving untouched.\n' "$dst" >&2
        release_lock
        return 1
    fi
    if ! validate_flux_bundle_at_path "$dst"; then
        local found_bid=""
        found_bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$dst/Contents/Info.plist" 2>/dev/null || true)
        printf 'Refusing to uninstall %s: path does not belong to FluxMarkdown (CFBundleIdentifier=%s, expected com.xykong.Markdown); preserving untouched.\n' "$dst" "${found_bid:-none}" >&2
        release_lock
        return 1
    fi
    local receipt_matches_inode=false
    if [ -f "$placement_receipt_file" ] && [ ! -L "$placement_receipt_file" ]; then
        if /usr/bin/perl -MB -MEncode -MJSON::PP -MCwd=abs_path -MFile::Basename -e '
            use strict; use warnings;
            my ($rpath, $dst, $cur_id) = @ARGV;
            sub is_json_str {
                my ($v) = @_;
                return 0 unless defined($v) && !ref($v) && !JSON::PP::is_bool($v);
                return (B::svref_2object(\$v)->FLAGS & B::SVf_POK) ? 1 : 0;
            }
            sub matches_target_bytes {
                my ($cand_bytes, $dst_bytes) = @_;
                return 0 unless defined($cand_bytes) && $cand_bytes ne "";
                my $rp = abs_path(dirname($cand_bytes)) // "";
                my $dp = abs_path(dirname($dst_bytes)) // "";
                return 0 unless $rp ne "" && $rp eq $dp;
                return 1 if basename($cand_bytes) eq basename($dst_bytes);
                my $full_r = abs_path($cand_bytes) // "";
                my $full_d = abs_path($dst_bytes) // "";
                return ($full_r ne "" && $full_r eq $full_d) ? 1 : 0;
            }
            open(my $fh, "<:raw", $rpath) or exit 1;
            local $/ = undef; my $raw = <$fh>; close($fh);
            my $o = eval { JSON::PP->new->utf8->decode($raw) };
            exit 1 unless ref($o) eq "HASH";
            my $sv = $o->{schema_version};
            exit 1 unless defined($sv) && !ref($sv) && !JSON::PP::is_bool($sv) && ($sv == 1 || $sv == 2);
            exit 1 unless is_json_str($o->{bundle_identifier}) && $o->{bundle_identifier} eq "com.xykong.Markdown";
            exit 1 unless is_json_str($o->{installed_object_id}) && $o->{installed_object_id} eq $cur_id;
            exit 1 unless is_json_str($o->{target});
            my $target_utf8 = eval { Encode::encode("UTF-8", $o->{target}, Encode::FB_CROAK | Encode::LEAVE_SRC) };
            exit 1 if $@;
            exit 0 if matches_target_bytes($target_utf8, $dst);
            if ($sv == 1 && $o->{target} !~ /[^\x00-\xFF]/) {
                my $legacy_raw = Encode::encode("ISO-8859-1", $o->{target}, Encode::FB_CROAK | Encode::LEAVE_SRC);
                my $legacy_valid = eval { Encode::decode("UTF-8", $legacy_raw, Encode::FB_CROAK | Encode::LEAVE_SRC); 1 };
                if ($legacy_valid && matches_target_bytes($legacy_raw, $dst)) {
                    exit 0;
                }
            }
            exit 1;
        ' -- "$placement_receipt_file" "$dst" "$pre_id" 2>/dev/null; then
            receipt_matches_inode=true
        fi
    fi
    if [ "$receipt_matches_inode" != true ]; then
        # Legitimate in-place/Sparkle app update or pre-receipt install: require strict
        # codesign verification AND verified FluxMarkdown bundle identity before removing!
        if ! /usr/bin/codesign --verify --deep --strict "$dst" >/dev/null 2>&1 || ! validate_flux_bundle_at_path "$dst"; then
            printf 'Refusing to uninstall %s: bundle does not match placement receipt and failed FluxMarkdown product verification; preserving untouched.\n' "$dst" >&2
            release_lock
            return 1
        fi
    fi
    local post_id=""
    post_id=$(/usr/bin/stat -f '%d:%i' "$dst" 2>/dev/null || true)
    if [ -z "$post_id" ] || [ "$post_id" != "$pre_id" ]; then
        printf 'Refusing to uninstall %s: target identity changed during verification (%s -> %s); preserving untouched.\n' "$dst" "$pre_id" "${post_id:-absent}" >&2
        release_lock
        return 1
    fi
    # R59 B-F09 & R61 B-F12: Validate staging directory allocation explicitly AND durably journal
    # parent, staging, and target bundle identities into `$quarantine_journal_file` BEFORE moving
    # `$dst` so a crash after rename or partway through deletion reconciles cleanly on retry
    # BEFORE the absent-target early exit!
    local qdir=""
    if ! qdir=$(umask 077 && mktemp -d "$app_dir/.flux-uninstall.XXXXXX") || [ -z "$qdir" ] || [ -L "$qdir" ] || [ ! -d "$qdir" ]; then
        printf 'Refusing to uninstall %s: could not allocate uninstall staging directory in %s; preserving untouched.\n' "$dst" "$app_dir" >&2
        release_lock
        return 1
    fi
    local qdir_id="" parent_id_uninst="" cur_uid_uninst=""
    qdir_id=$(/usr/bin/stat -f '%d:%i' "$qdir" 2>/dev/null || true)
    parent_id_uninst=$(/usr/bin/stat -f '%d:%i' "$app_dir" 2>/dev/null || true)
    cur_uid_uninst=$(id -u)
    if [ -z "$qdir_id" ] || [ -z "$parent_id_uninst" ]; then
        rmdir "$qdir" 2>/dev/null || true
        printf 'Refusing to uninstall %s: could not inspect uninstall staging/parent identities; preserving untouched.\n' "$dst" >&2
        release_lock
        return 1
    fi
    local q_journal="${quarantine_journal_file:-$app_dir/.flux-install.quarantine.json}"
    if ! /usr/bin/perl -MEncode -MJSON::PP -MIO::Handle -MFcntl -MFile::Basename -e '
        use strict; use warnings;
        my ($jpath, $qdir_raw, $qid, $tname_raw, $bid, $pdir_raw, $pid, $uid) = @ARGV;
        my $dec = sub { Encode::decode("UTF-8", $_[0], Encode::FB_CROAK | Encode::LEAVE_SRC) };
        my $payload = eval {
            {
                schema_version => 1,
                quarantine_dir => $dec->($qdir_raw),
                quarantine_dir_id => $qid,
                target_name => $dec->($tname_raw),
                expected_bundle_id => $bid,
                parent_dir => $dec->($pdir_raw),
                parent_dir_id => $pid,
                user_uid => "$uid",
            };
        };
        exit 1 if $@ || !defined($payload);
        my $json = JSON::PP->new->utf8->canonical->encode($payload);
        my $tmp = "$jpath.tmp.$$";
        open(my $fh, ">:raw", $tmp) or exit 1;
        print $fh "$json\n" or do { close($fh); unlink($tmp); exit 1; };
        $fh->flush() and defined($fh->sync()) or do { close($fh); unlink($tmp); exit 1; };
        close($fh) or do { unlink($tmp); exit 1; };
        rename($tmp, $jpath) or do { unlink($tmp); exit 1; };
        sysopen(my $dfh, File::Basename::dirname($jpath), Fcntl::O_RDONLY()) or exit 1;
        my $ok = defined($dfh->sync());
        close($dfh) or $ok = 0;
        exit($ok ? 0 : 1);
    ' -- "$q_journal" "$qdir" "$qdir_id" "FluxMarkdown.app" "$pre_id" "$app_dir" "$parent_id_uninst" "$cur_uid_uninst"; then
        rmdir "$qdir" 2>/dev/null || true
        printf 'Refusing to uninstall %s: failed to persist uninstall cleanup journal %s; preserving untouched.\n' "$dst" "$q_journal" >&2
        release_lock
        return 1
    fi
    local q_rc=0
    /usr/bin/perl -MIO::Handle -MFcntl -e '
        use strict; use warnings;
        my ($src, $dst_q, $expected_id, $pdir, $qdir) = @ARGV;
        my @st = lstat($src);
        exit 2 unless @st && !-l $src && -d _ && "$st[0]:$st[1]" eq $expected_id;
        rename($src, $dst_q) or exit 3;
        my @qst = lstat($dst_q);
        exit 4 unless @qst && !-l $dst_q && -d _ && "$qst[0]:$qst[1]" eq $expected_id;
        for my $d ($qdir, $pdir) {
            if (sysopen(my $dfh, $d, Fcntl::O_RDONLY())) {
                $dfh->sync();
                close($dfh);
            }
        }
        exit 0;
    ' -- "$dst" "$qdir/FluxMarkdown.app" "$pre_id" "$app_dir" "$qdir" || q_rc=$?
    if [ "$q_rc" -ne 0 ]; then
        # R59 B-F02: NEVER `rm -rf "$qdir"` when identity verification fails! If a concurrent
        # replacement was moved into `$qdir/FluxMarkdown.app`, restore it exclusively via
        # RENAME_EXCL when `$dst` is vacant, or retain it untouched and report its exact location.
        if [ -e "$qdir/FluxMarkdown.app" ] || [ -L "$qdir/FluxMarkdown.app" ]; then
            if /usr/bin/osascript -l JavaScript - "$qdir/FluxMarkdown.app" "$dst" <<'JXA_UNINST_RESTORE' >/dev/null 2>&1; then
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 4) !== 0) $.exit(1);
}
JXA_UNINST_RESTORE
                rmdir "$qdir" 2>/dev/null && rm -f "$q_journal" 2>/dev/null || true
                printf 'Refusing to uninstall %s: quarantined identity check failed (rc=%d); restored moved item untouched to %s.\n' "$dst" "$q_rc" "$dst" >&2
            else
                printf 'Refusing to uninstall %s: quarantined identity check failed (rc=%d) and %s could not be restored exclusively; preserved moved item untouched at %s.\n' "$dst" "$q_rc" "$dst" "$qdir/FluxMarkdown.app" >&2
            fi
        else
            rmdir "$qdir" 2>/dev/null && rm -f "$q_journal" 2>/dev/null || true
            printf 'Refusing to uninstall %s: quarantined identity check failed (rc=%d); preserving untouched.\n' "$dst" "$q_rc" >&2
        fi
        release_lock
        return 1
    fi
    if [ "${FLUX_TEST_KILL_AFTER_UNINSTALL_MOVE:-0}" = "1" ]; then
        kill -9 $$
    fi
    # Remove ONLY the verified bundle inside `$qdir` (never blind `rm -rf "$qdir"`), then rmdir
    # the empty container and retire `$q_journal`!
    if [ "${FLUX_TEST_PARTIAL_UNINSTALL_REMOVE:-0}" = "1" ]; then
        rm -f "$qdir/FluxMarkdown.app/Contents/Info.plist" 2>/dev/null || true
        printf 'Simulated partial uninstall removal failure in %s; retaining cleanup journal %s.\n' "$qdir" "$q_journal" >&2
        release_lock
        return 1
    fi
    rm -rf "$qdir/FluxMarkdown.app" || {
        printf 'Moved verified FluxMarkdown bundle to %s, but removal failed; retaining cleanup journal %s for retry.\n' "$qdir" "$q_journal" >&2
        release_lock
        return 1
    }
    if ! rmdir "$qdir" 2>/dev/null; then
        printf 'Uninstall staging directory %s was not empty after removing verified bundle; retaining %s.\n' "$qdir" "$q_journal" >&2
        release_lock
        return 1
    fi
    rm -f "$q_journal" 2>/dev/null || {
        printf 'Removed verified bundle from %s, but failed to retire cleanup journal %s.\n' "$qdir" "$q_journal" >&2
        release_lock
        return 1
    }
    if [ -f "$placement_receipt_file" ] && [ ! -L "$placement_receipt_file" ]; then
        rm -f "$placement_receipt_file" || true
    fi
    release_lock
    printf 'Removed verified FluxMarkdown application from %s.\n' "$dst" >&2
    return 0
}

if [ "$uninstall_mode" = true ]; then
    uninstall_rc=0
    perform_verified_uninstall || uninstall_rc=$?
    exit "$uninstall_rc"
fi

acquire_lock
verify_source_distinct_from_journal_cleanup_paths || exit 2
# B23-03 & B28-03: Reconcile ANY user-wide pending_commit and pending quarantine cleanup BEFORE
# reconciling interrupted install transactions or admitting rollback!
reconcile_ql_user_pending_commit
reconcile_pending_quarantine_cleanup
rec_txn_rc=0
reconcile_interrupted_install_txn || rec_txn_rc=$?
if [ "$rec_txn_rc" -ne 0 ]; then
    if [ "$rec_txn_rc" -eq 125 ]; then
        unresolved_child_ownership=true
        keep_work_on_exit=true
    fi
    exit "$rec_txn_rc"
fi
# B23-07: Initialize/read durable per-user commit state (seq + epoch) AFTER reconciling prior journals!
IFS=$'\t' read -r ql_base_commit_seq ql_base_commit_epoch < <(ensure_ql_user_commit_state_initialized)
ql_commit_tx_id=$(/usr/bin/perl -e 'open(my $f, "<:raw", "/dev/urandom") or die; read($f, my $b, 16) == 16 or die; print unpack("H*", $b);')
verify_replaceable_target "$target"
work=$(umask 077 && mktemp -d "$app_dir/.flux-install.XXXXXX")
owned_work="$work"
run_stage_dir="$work"
work_dir_id=$(/usr/bin/stat -f '%d:%i' "$work" 2>/dev/null || true)
commit_txn_failed=false
# B06: Reconcile any abandoned native GUI Quick Look repair ledger AND capture our baseline
# snapshots atomically under the shared native repair lock BEFORE copying, placing, or repairing!
reconcile_native_gui_ledger_and_capture_baseline

# Copy source into private staging BEFORE clearing quarantine or executing any helper so the
# caller's source bundle remains byte-for-byte and metadata-identical on both success and failure (B8-11).
/usr/bin/ditto "$source_app" "$work/FluxMarkdown.app"
/usr/bin/xattr -dr com.apple.quarantine "$work/FluxMarkdown.app"
/usr/bin/codesign --verify --deep --strict "$work/FluxMarkdown.app"
staged_object_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app")
# Snapshot role-aware default Markdown editor state AFTER acquiring the installer lock using
# the private staged copy, falling back to flat `--default-md-state` only for older binaries that
# do not advertise or return valid `role-handlers` JSON from `--default-md-roles` (B5-05, B8-11, B12-10, B05, R41 F-07).
editor_state_out="$work/default-md-state.out"
editor_state_err="$work/default-md-state.err"
editor_roles_out="$work/default-md-roles.out"
editor_roles_err="$work/default-md-roles.err"
editor_baseline_persisted=false
editor_supports_roles=false
if /usr/bin/perl -e '
    use strict;
    use warnings;
    my ($path, $needle) = @ARGV;
    open(my $fh, "<:raw", $path) or exit 1;
    my $buf = "";
    my $keep = length($needle) - 1;
    while (read($fh, my $chunk, 1048576)) {
        $buf .= $chunk;
        if (index($buf, $needle) >= 0) { close($fh); exit 0; }
        $buf = length($buf) > $keep ? substr($buf, -$keep) : $buf;
    }
    close($fh);
    exit 1;
' -- "$work/FluxMarkdown.app/Contents/MacOS/FluxMarkdown" "--default-md-roles" 2>/dev/null; then
    editor_supports_roles=true
fi
if [ "$editor_supports_roles" = true ]; then
    editor_roles_rc=0
    run_bounded_cmd_streams "$editor_roles_out" "$editor_roles_err" "$work/FluxMarkdown.app/Contents/MacOS/FluxMarkdown" --default-md-roles || editor_roles_rc=$?
    if [ "$editor_roles_rc" -eq 125 ]; then
        [ -s "$editor_roles_err" ] && cat "$editor_roles_err" >&2
        printf 'Failed to capture role-aware default Markdown editor state (rc=125).\n' >&2
        exit 125
    fi
    if [ "$editor_roles_rc" -eq 0 ] && [ -s "$editor_roles_out" ]; then
        if /usr/bin/perl -MJSON::PP -MIO::Handle -e '
            use strict;
            use warnings;
            my ($in_path, $out_path) = @ARGV;
            open(my $in, "<:raw", $in_path) or exit 2;
            local $/ = undef;
            my $raw = <$in>;
            close($in);
            my $obj = eval { JSON::PP->new->utf8->decode($raw) };
            exit 2 unless ref($obj) eq "HASH";
            my $sv = $obj->{schemaVersion};
            exit 2 unless defined($sv) && !ref($sv) && !JSON::PP::is_bool($sv) && $sv == 1;
            exit 2 unless defined($obj->{format}) && !ref($obj->{format}) && $obj->{format} eq "role-handlers";
            my $roles = $obj->{roles};
            exit 2 unless ref($roles) eq "HASH";
            for my $uti (keys %$roles) {
                exit 2 unless defined($uti) && length($uti) > 0;
                my $rm = $roles->{$uti};
                exit 2 unless ref($rm) eq "HASH";
                for my $rk (keys %$rm) {
                    exit 2 unless defined($rk) && ($rk eq "all" || $rk eq "viewer" || $rk eq "editor");
                    my $v = $rm->{$rk};
                    exit 2 unless defined($v) && !ref($v);
                }
            }
            my $tmp = "$out_path.tmp.$$";
            open(my $out, ">:raw", $tmp) or die "Cannot write $tmp: $!\n";
            print $out JSON::PP->new->utf8->canonical->encode($obj), "\n" or die "Write failed: $!\n";
            $out->flush() and defined($out->sync()) or die "Sync failed: $!\n";
            close($out) or die "Close failed: $!\n";
            rename($tmp, $out_path) or do { unlink($tmp); die "Rename failed: $!\n"; };
            my $pdir = $out_path;
            $pdir =~ s{/[^/]+$}{};
            $pdir = "." if $pdir eq $out_path || !length($pdir);
            opendir(my $dh, $pdir) or die "opendir $pdir failed: $!\n";
            my $dfd = fileno($dh);
            if (!defined($dfd)) { closedir($dh); die "fileno $pdir failed\n"; }
            open(my $dfh, "<&", $dfd) or do { my $e = $!; closedir($dh); die "dup $pdir failed: $e\n"; };
            my $dsync = defined($dfh->sync());
            my $se = $!;
            close($dfh);
            closedir($dh);
            die "dir sync $pdir failed: $se\n" unless $dsync;
        ' -- "$editor_roles_out" "$work/editor-state-before.json" 2>/dev/null; then
            editor_baseline_persisted=true
        fi
    fi
    rm -f "$editor_roles_out" "$editor_roles_err" || true
    # R44 F-02: When the staged binary supports `--default-md-roles`, NEVER silently fall back to
    # flat `--default-md-state` (which only reports `.all` and can drop split viewer roles after a
    # timeout/error!). Fail closed before placement or registration!
    if [ "$editor_baseline_persisted" != true ]; then
        printf 'Failed to capture verified role-aware default Markdown editor baseline via --default-md-roles (rc=%s); refusing fallback to flat .all-only map.\n' "$editor_roles_rc" >&2
        if [ "$editor_roles_rc" -ne 0 ]; then
            exit "$editor_roles_rc"
        fi
        exit 1
    fi
fi

if [ "$editor_baseline_persisted" != true ]; then
    editor_state_rc=0
    run_bounded_cmd_streams "$editor_state_out" "$editor_state_err" "$work/FluxMarkdown.app/Contents/MacOS/FluxMarkdown" --default-md-state || editor_state_rc=$?
    if [ -s "$editor_state_err" ]; then
        cat "$editor_state_err" >&2
    fi
    if [ "$editor_state_rc" -ne 0 ]; then
        printf 'Failed to capture default Markdown editor state (rc=%s).\n' "$editor_state_rc" >&2
        exit "$editor_state_rc"
    fi
    # B05: Durably persist the validated pre-registration editor baseline into `$work/editor-state-before.json`
    # BEFORE placing or starting registration so an interruption after `lsregister -f` can always restore
    # hijacked default Markdown handlers even if no change ledger was written!
    if ! /usr/bin/perl -MJSON::PP -MIO::Handle -e '
        use strict;
        use warnings;
        my ($in_path, $out_path) = @ARGV;
        open(my $in, "<:raw", $in_path) or die "Cannot read $in_path: $!\n";
        local $/ = undef;
        my $raw = <$in>;
        close($in);
        my $obj = eval { JSON::PP->new->utf8->decode($raw) };
        die "Invalid default-md-state JSON\n" unless ref($obj) eq "HASH";
        for my $v (values %$obj) {
            die "Invalid default-md-state value\n" unless defined($v) && !ref($v);
        }
        my $tmp = "$out_path.tmp.$$";
        open(my $out, ">:raw", $tmp) or die "Cannot write $tmp: $!\n";
        print $out JSON::PP->new->utf8->canonical->encode($obj), "\n" or die "Write failed: $!\n";
        $out->flush() and defined($out->sync()) or die "Sync failed: $!\n";
        close($out) or die "Close failed: $!\n";
        rename($tmp, $out_path) or do { unlink($tmp); die "Rename failed: $!\n"; };
        my $pdir = $out_path;
        $pdir =~ s{/[^/]+$}{};
        $pdir = "." if $pdir eq $out_path || !length($pdir);
        opendir(my $dh, $pdir) or die "opendir $pdir failed: $!\n";
        my $dfd = fileno($dh);
        if (!defined($dfd)) { closedir($dh); die "fileno $pdir failed\n"; }
        open(my $dfh, "<&", $dfd) or do { my $e = $!; closedir($dh); die "dup $pdir failed: $e\n"; };
        my $dsync = defined($dfh->sync());
        my $se = $!;
        close($dfh);
        closedir($dh);
        die "dir sync $pdir failed: $se\n" unless $dsync;
    ' -- "$editor_state_out" "$work/editor-state-before.json"; then
        printf 'Failed to persist pre-registration editor baseline %s.\n' "$work/editor-state-before.json" >&2
        exit 1
    fi
fi
editor_state=$(cat "$work/editor-state-before.json")
rm -f "$editor_state_out" "$editor_state_err" || true
if vendor_editor_baseline_has_non_self "$work/editor-state-before.json" "flat"; then
    editor_baseline_needs_restore=true
fi

# B14-10 & B17-04: Persist a common placement+registration journal BEFORE either placement method
# (RENAME_SWAP or fallback RENAME_EXCL, and fresh installs too!) and retire it ONLY after confirmed
# repair completion and final identity verification!
fwd_bak_path=""
fwd_bak_id=""
if [ "$initial_target_state" = "present" ]; then
    fwd_bak_path="$work/previous.app"
    fwd_bak_id="$initial_target_id"
fi
write_install_txn_verified "$initial_target_state" "$fwd_bak_path" "$fwd_bak_id" "$work/FluxMarkdown.app" "$staged_object_id" \
    "$work" "$work/ql-changes.json" "$(id -u)" "$work" "$work_dir_id" "false" "false" "$ql_base_commit_seq" "$ql_base_commit_epoch" "$ql_commit_tx_id"
txn_owned_by_this_run=true
if [ "${FLUX_TEST_KILL_AFTER_INSTALL_TXN:-0}" = "1" ]; then
    kill -KILL $$
fi

swap_completed=false
verify_source_distinct_from_destination || exit 2
if [ "$initial_target_state" = "present" ]; then
    pre_move_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
    if [ "$pre_move_id" != "$initial_target_id" ]; then
        printf 'Target %s changed during staging (%s != %s); aborting without touching it.\n' "$target" "${pre_move_id:-absent}" "$initial_target_id" >&2
        exit 1
    fi
    if [ "${FLUX_TEST_DISABLE_RENAME_SWAP:-0}" != "1" ]; then
        swap_rc=0
        /usr/bin/osascript -l JavaScript - "$work/FluxMarkdown.app" "$target" "$work/previous.app" "$initial_target_id" <<'JXA_SWAP' >/dev/null 2>&1 || swap_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
ObjC.bindFunction('rename', ['int', ['string', 'string']]);
ObjC.bindFunction('open', ['int', ['string', 'int']]);
ObjC.bindFunction('fsync', ['int', ['int']]);
ObjC.bindFunction('close', ['int', ['int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    var staged = argv[0], target = argv[1], prev = argv[2], expectedId = argv[3];
    if ($.renameatx_np(-2, staged, -2, target, 2) !== 0) {
        $.exit(1);
    }
    var envFlag = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_SWAP_EXIT_AFTER_SWAP');
    if (envFlag && !envFlag.isNil() && String(ObjC.unwrap(envFlag)) === '1') {
        $.exit(99);
    }
    var termFlag = $.NSProcessInfo.processInfo.environment.objectForKey('FLUX_TEST_TERM_SHELL_AFTER_SWAP');
    if (termFlag && !termFlag.isNil() && String(ObjC.unwrap(termFlag)) === '1') {
        ObjC.bindFunction('kill', ['int', ['int', 'int']]);
        ObjC.bindFunction('getppid', ['int', []]);
        ObjC.bindFunction('getpid', ['int', []]);
        $.kill($.getppid(), 15);
        $.kill($.getpid(), 15);
    }
    if (devIno(staged) !== expectedId) {
        if ($.renameatx_np(-2, staged, -2, target, 2) !== 0) $.exit(4);
        $.exit(2);
    }
    if ($.rename(staged, prev) !== 0) {
        if ($.renameatx_np(-2, staged, -2, target, 2) !== 0) $.exit(4);
        $.exit(3);
    }
    var prevDir = $(prev).stringByDeletingLastPathComponent.js;
    var syncOk = false;
    if (prevDir) {
        var pdfd = $.open(prevDir, 0);
        if (pdfd >= 0) {
            syncOk = ($.fsync(pdfd) === 0);
            $.close(pdfd);
        }
    }
    if (!syncOk) {
        if ($.renameatx_np(-2, prev, -2, target, 2) !== 0) $.exit(4);
        $.exit(3);
    }
}
JXA_SWAP
        if [ "$swap_rc" -eq 0 ]; then
            placed=true
            if ! validate_flux_bundle_at_path "$work/previous.app"; then
                unswap_rc=0
                /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" "$staged_object_id" <<'JXA_UNSWAP' >/dev/null 2>&1 || unswap_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 2) !== 0) $.exit(1);
    if (devIno(argv[0]) !== argv[2]) $.exit(2);
}
JXA_UNSWAP
                if [ "$unswap_rc" -eq 0 ]; then
                    placed=false
                    # B30-10: Never run bare `rm -rf` by pathname after unswap; route through
                    # private quarantine-and-verify removal so a replacement is preserved untouched!
                    if remove_verified_bundle_quarantined "$work/previous.app" "$staged_object_id" "$work" "$work_dir_id"; then
                        printf 'Target %s failed bundle validation during atomic swap; restored untouched and aborting.\n' "$target" >&2
                    else
                        keep_work_on_exit=true
                        printf 'Target %s failed bundle validation during atomic swap; restored target, but preserved unexpected or unremovable occupant in %s.\n' "$target" "$work" >&2
                    fi
                else
                    keep_work_on_exit=true
                    printf 'Target %s failed bundle validation during atomic swap and compensating restore failed; preserving %s untouched.\n' "$target" "$work" >&2
                fi
                exit 1
            fi
            swap_completed=true
        else
            # B15-01: Classify BOTH paths (and previous.app) by dev:ino on EVERY abnormal swap exit!
            cur_target_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            cur_staged_id=$(/usr/bin/stat -f '%d:%i' "$work/FluxMarkdown.app" 2>/dev/null || true)
            cur_prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
            if [ "$swap_rc" -eq 1 ] && [ "$cur_target_id" = "$initial_target_id" ] && [ "$cur_staged_id" = "$staged_object_id" ] && [ -z "$cur_prev_id" ]; then
                : # Positively confirmed no swap happened; safe to enter fallback below.
            elif [ "$swap_rc" -eq 2 ] && [ "$cur_staged_id" = "$staged_object_id" ] && [ -z "$cur_prev_id" ]; then
                printf 'Target %s changed during atomic swap; restored untouched and aborting.\n' "$target" >&2
                exit 1
            elif [ "$cur_target_id" = "$staged_object_id" ] && [ "$cur_staged_id" = "$initial_target_id" ] && [ -z "$cur_prev_id" ]; then
                rev_rc=0
                /usr/bin/osascript -l JavaScript - "$work/FluxMarkdown.app" "$target" "$initial_target_id" "$staged_object_id" <<'JXA_REV_SWAP' >/dev/null 2>&1 || rev_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 2) !== 0) $.exit(1);
    if (devIno(argv[1]) !== argv[2] || devIno(argv[0]) !== argv[3]) $.exit(2);
}
JXA_REV_SWAP
                if [ "$rev_rc" -eq 0 ]; then
                    printf 'Atomic swap helper exited abnormally (rc=%s) after swapping; reversed swap and restored previous %s.\n' "$swap_rc" "$target" >&2
                    exit 1
                else
                    keep_work_on_exit=true
                    printf 'Atomic swap helper exited abnormally (rc=%s) after swapping and reversal failed; preserving all bundles in %s.\n' "$swap_rc" "$work" >&2
                    exit 1
                fi
            elif [ "$cur_target_id" = "$staged_object_id" ] && [ "$cur_prev_id" = "$initial_target_id" ]; then
                rev_rc=0
                /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" "$initial_target_id" "$staged_object_id" <<'JXA_REV_PREV' >/dev/null 2>&1 || rev_rc=$?
ObjC.import('Foundation');
ObjC.import('stdlib');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function devIno(path) {
    var attrs = $.NSFileManager.defaultManager.attributesOfItemAtPathError(path, null);
    if (!attrs || attrs.isNil()) return '';
    var d = attrs.objectForKey($.NSFileSystemNumber);
    var i = attrs.objectForKey($.NSFileSystemFileNumber);
    if (!d || d.isNil() || !i || i.isNil()) return '';
    return String(ObjC.unwrap(d)) + ':' + String(ObjC.unwrap(i));
}
function run(argv) {
    if ($.renameatx_np(-2, argv[0], -2, argv[1], 2) !== 0) $.exit(1);
    if (devIno(argv[1]) !== argv[2] || devIno(argv[0]) !== argv[3]) $.exit(2);
}
JXA_REV_PREV
                if [ "$rev_rc" -eq 0 ]; then
                    # B30-10: Route reversed staged-bundle cleanup through quarantine-and-verify!
                    if remove_verified_bundle_quarantined "$work/previous.app" "$staged_object_id" "$work" "$work_dir_id"; then
                        printf 'Atomic swap helper exited abnormally (rc=%s); reversed verified swap and restored previous %s.\n' "$swap_rc" "$target" >&2
                    else
                        keep_work_on_exit=true
                        printf 'Atomic swap helper exited abnormally (rc=%s); restored previous %s, but preserved unexpected or unremovable occupant in %s.\n' "$swap_rc" "$target" "$work" >&2
                    fi
                    exit 1
                else
                    keep_work_on_exit=true
                    printf 'Atomic swap helper exited abnormally (rc=%s) and reversal failed; preserving all bundles in %s.\n' "$swap_rc" "$work" >&2
                    exit 1
                fi
            else
                keep_work_on_exit=true
                printf 'Atomic swap helper exited abnormally (rc=%s) with ambiguous state (target=%s, staged=%s, prev=%s); preserving all objects in %s without falling back.\n' "$swap_rc" "${cur_target_id:-absent}" "${cur_staged_id:-absent}" "${cur_prev_id:-absent}" "$work" >&2
                exit 1
            fi
        fi
    fi
    if [ "$swap_completed" != true ]; then
        if [ "${FLUX_TEST_OCCUPY_PREVIOUS_SLOT:-0}" = "1" ]; then
            mkdir -p "$work/previous.app"
        fi
        # B31-09: Use atomic exclusive rename (RENAME_EXCL) for the backup move too so an occupied
        # $work/previous.app directory can NEVER nest $target into previous.app/FluxMarkdown.app!
        backup_move_rc=0
        /usr/bin/osascript -l JavaScript - "$target" "$work/previous.app" <<'JXA_BACKUP_EXCL' >/dev/null 2>&1 || backup_move_rc=$?
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) throw Error('backup RENAME_EXCL failed rc=' + rc);
}
JXA_BACKUP_EXCL
        if [ "$backup_move_rc" -ne 0 ]; then
            keep_work_on_exit=true
            cur_untouched_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
            if [ "$cur_untouched_id" = "$initial_target_id" ] && [ ! -L "$target" ]; then
                txn_owned_by_this_run=false
                rm -f "$txn_file" || true
            fi
            printf 'Atomic exclusive backup move of %s to %s/previous.app failed (rc=%s; slot may be occupied); left live target in place and preserved %s.\n' "$target" "$work" "$backup_move_rc" "$work" >&2
            exit 1
        fi
        moved_prev_id=$(/usr/bin/stat -f '%d:%i' "$work/previous.app" 2>/dev/null || true)
        if [ -z "$moved_prev_id" ] || [ "$moved_prev_id" != "$initial_target_id" ] || [ -e "$work/previous.app/FluxMarkdown.app" ] || [ -L "$work/previous.app/FluxMarkdown.app" ] || ! validate_flux_bundle_at_path "$work/previous.app"; then
            restore_race_ok=false
            if [ -n "$moved_prev_id" ] && [ ! -e "$work/previous.app/FluxMarkdown.app" ] && [ ! -L "$work/previous.app/FluxMarkdown.app" ]; then
                if /usr/bin/osascript -l JavaScript - "$work/previous.app" "$target" <<'JXA_RESTORE_RACE'
ObjC.import('Foundation');
ObjC.bindFunction('renameatx_np', ['int', ['int', 'string', 'int', 'string', 'unsigned int']]);
function run(argv) {
    var rc = $.renameatx_np(-2, argv[0], -2, argv[1], 4);
    if (rc !== 0) throw Error('restore race failed rc=' + rc);
}
JXA_RESTORE_RACE
                then
                    restored_race_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
                    if [ "$restored_race_id" = "$moved_prev_id" ] && [ ! -e "$work/previous.app" ] && [ ! -L "$work/previous.app" ] && [ ! -e "$target/FluxMarkdown.app" ] && [ ! -L "$target/FluxMarkdown.app" ]; then
                        restore_race_ok=true
                    fi
                fi
            fi
            if [ "$restore_race_ok" = true ]; then
                txn_owned_by_this_run=false
                rm -f "$txn_file" || true
                printf 'Target %s changed or failed bundle validation after backup move (%s != %s); restored verified object untouched and aborting.\n' "$target" "${moved_prev_id:-absent}" "$initial_target_id" >&2
            else
                keep_work_on_exit=true
                printf 'Target %s changed or failed bundle validation after backup move (%s != %s) and verified restore could not be confirmed; preserving %s and %s untouched.\n' "$target" "${moved_prev_id:-absent}" "$initial_target_id" "$work" "$txn_file" >&2
            fi
            exit 1
        fi
        case "${FLUX_TEST_SIGNAL_AFTER_BACKUP_MOVE:-}" in
            HUP|INT|TERM)
                if [ -n "${FLUX_TEST_SIGNAL_AFTER_BACKUP_FIRED_FILE:-}" ]; then
                    : > "$FLUX_TEST_SIGNAL_AFTER_BACKUP_FIRED_FILE"
                fi
                kill "-${FLUX_TEST_SIGNAL_AFTER_BACKUP_MOVE}" $$
                ;;
        esac
        if [ -n "${FLUX_TEST_CONCURRENT_TARGET_SRC:-}" ] && [ -d "${FLUX_TEST_CONCURRENT_TARGET_SRC}" ]; then
            /usr/bin/ditto "$FLUX_TEST_CONCURRENT_TARGET_SRC" "$target"
        fi
    fi
fi
if [ "$swap_completed" != true ]; then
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
fi
placed=true
placed_object_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
if [ "$placed_object_id" != "$staged_object_id" ]; then
    printf 'Placed %s identity (%s) does not match staged bundle (%s); aborting.\n' "$target" "$placed_object_id" "$staged_object_id" >&2
    exit 1
fi

# B22-03 & B22-08: Persist repair_in_progress=true AND ql_registration_intent=true BEFORE
# dispatching --repair-quicklook so unresolved exit 125 or missing-target crash never loses them!
if ! write_install_txn_verified "$initial_target_state" "$fwd_bak_path" "$fwd_bak_id" "$work/FluxMarkdown.app" "$staged_object_id" \
    "$work" "$work/ql-changes.json" "$(id -u)" "$work" "$work_dir_id" "true" "true" "$ql_base_commit_seq" "$ql_base_commit_epoch" "$ql_commit_tx_id"; then
    printf 'Failed to persist pre-repair transaction state %s; aborting before Quick Look repair.\n' "$txn_file" >&2
    exit 1
fi
repair_in_progress_recorded=true
ql_registration_intent_recorded=true
repair_started=true
repair_out_file="$work/repair-quicklook.out"
repair_err_file="$work/repair-quicklook.err"
repair_rc=0
if [ "$ql_native_repair_lock_acquired" = true ]; then
    FLUX_QL_GLOBAL_LOCK_INHERITED_FD=7 FLUX_QL_CHANGE_LEDGER="$work/ql-changes.json" run_bounded_cmd_streams "$repair_out_file" "$repair_err_file" "$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state" || repair_rc=$?
else
    FLUX_QL_CHANGE_LEDGER="$work/ql-changes.json" run_bounded_cmd_streams "$repair_out_file" "$repair_err_file" "$target/Contents/MacOS/FluxMarkdown" --repair-quicklook --editor-state "$editor_state" || repair_rc=$?
fi
if [ -s "$repair_err_file" ]; then
    cat "$repair_err_file" >&2
fi
repair_output=""
[ -f "$repair_out_file" ] && repair_output=$(cat "$repair_out_file")
if [ "$repair_rc" -ne 0 ]; then
    if [ -n "$repair_output" ]; then
        printf '%s\n' "$repair_output"
    fi
    printf 'Quick Look repair helper failed (rc=%s).\n' "$repair_rc" >&2
    exit "$repair_rc"
fi
rm -f "$repair_out_file" "$repair_err_file" || true
if [ -n "$repair_output" ]; then
    printf '%s\n' "$repair_output"
fi
final_object_id=$(/usr/bin/stat -f '%d:%i' "$target" 2>/dev/null || true)
if [ "$final_object_id" != "$staged_object_id" ]; then
    printf 'Target %s identity changed during repair (%s != %s); aborting.\n' "$target" "$final_object_id" "$staged_object_id" >&2
    exit 1
fi
editor_verification=$(printf '%s\n' "$repair_output" | /usr/bin/awk -F= '$1 == "editor_verification" { val = $2 } END { print val }')
# B18-02, B19-02, B22-01, B22-02, B23-03: Defer signals across user-wide pending_commit
# persistence, local commit persistence, user-wide Quick Look commit_seq advance, and completion
# flag handoff; verify stage identity before cleanup!
defer_signals=true
if ! record_ql_user_pending_commit "$ql_commit_tx_id" "$target" "$txn_file" "$ql_base_commit_seq" "$ql_base_commit_epoch" "$(id -u)"; then
    commit_txn_failed=true
    keep_work_on_exit=true
    defer_signals=false
    printf 'Installation registered, but could not durably record user-wide pending commit state at %s; retaining recovery materials in %s.\n' "$ql_user_commit_state_file" "$work" >&2
    exit 1
fi
commit_txn_rc=0
write_committed_txn_verified "$initial_target_state" "$fwd_bak_path" "$fwd_bak_id" "$work/FluxMarkdown.app" "$staged_object_id" "$(id -u)" "$work" "$work_dir_id" "$ql_base_commit_seq" "$ql_base_commit_epoch" "$ql_commit_tx_id" || commit_txn_rc=$?
if [ "$commit_txn_rc" -ne 0 ]; then
    # B24-01: Clear user-wide pending_commit ONLY when commit persistence definitely failed BEFORE
    # replacing $txn_file (rc=2). On any post-rename/readback/ambiguous failure (rc!=2), keep
    # pending_commit intact so cross-directory reconciliation preserves ordering under the user lock!
    if [ "$commit_txn_rc" -eq 2 ]; then
        clear_ql_user_pending_commit "$ql_commit_tx_id"
    fi
    commit_txn_failed=true
    keep_work_on_exit=true
    defer_signals=false
    printf 'Installation registered, but could not durably record committed transaction state at %s (rc=%s); retaining recovery materials in %s.\n' "$txn_file" "$commit_txn_rc" "$work" >&2
    exit 1
fi
if ! advance_ql_user_commit_seq "$target" "$ql_base_commit_seq" "$ql_commit_tx_id" "$ql_base_commit_epoch"; then
    commit_txn_failed=true
    keep_work_on_exit=true
    defer_signals=false
    printf 'Installation registered, but could not advance user Quick Look commit state %s; retaining committed journal %s.\n' "$ql_user_commit_state_file" "$txn_file" >&2
    exit 1
fi
txn_owned_by_this_run=false
install_completed=true
write_install_receipt_verified "$target" "$final_object_id" || true
defer_signals=false
live_clean_rc=0
if [ "$keep_work_on_exit" = false ] && [ -n "$owned_work" ] && { [ -e "$owned_work" ] || [ -L "$owned_work" ]; }; then
    if [ "${FLUX_TEST_SIGNAL_DURING_STAGE_CLEANUP:-0}" = "1" ]; then
        rm -rf "$owned_work/previous.app" || true
        kill -TERM $$
    fi
    allow_live_prev=0
    if [ "$initial_target_state" = "present" ] && [ -n "$fwd_bak_id" ]; then
        allow_live_prev=1
    fi
    cleanup_verified_vendor_stage_dir "$owned_work" "$work_dir_id" "$(id -u)" "$staged_object_id" "$fwd_bak_id" "$allow_live_prev" || live_clean_rc=$?
    if [ "$live_clean_rc" -eq 0 ]; then
        owned_work=""
    else
        keep_work_on_exit=true
        printf 'Warning: installation committed cleanly, but staging directory %s failed ownership/identity verification (rc=%s); retaining replacement untouched and keeping cleanup record %s.\n' "$owned_work" "$live_clean_rc" "$txn_file" >&2
    fi
fi
if [ "$live_clean_rc" -eq 0 ]; then
    if [ "${FLUX_TEST_FAIL_TXN_UNLINK:-0}" = "1" ] || ! is_committed_txn_for_this_run || ! rm -f "$txn_file"; then
        printf 'Warning: installation committed cleanly, but failed to remove committed journal %s; next run will finish cleanup without rolling back.\n' "$txn_file" >&2
    fi
fi
if [ "${pending_signal:-0}" -ne 0 ]; then
    signal_exit=$((128 + pending_signal))
    exit "$signal_exit"
fi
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
