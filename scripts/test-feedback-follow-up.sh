#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(umask 077 && mktemp -d)
PROBE_OWNERSHIP_UNCONFIRMED=0
QUIESCED_MARKER="$WORK/.probe-quiesced"
cleanup() {
  if [ "$PROBE_OWNERSHIP_UNCONFIRMED" -eq 0 ]; then
    rm -rf "$WORK"
  else
    echo "WARN: feedback follow-up probe did not confirm process-group quiescence; preserving $WORK." >&2
  fi
}
trap cleanup EXIT
if [ -n "${FLUX_TEST_FEEDBACK_FOLLOWUP_PROBE_BIN:-}" ]; then
  cp "$FLUX_TEST_FEEDBACK_FOLLOWUP_PROBE_BIN" "$WORK/probe"
  chmod 0755 "$WORK/probe"
else
  swiftc Sources/Shared/BoundedFileReader.swift Sources/Shared/HTMLEntitiesTable.swift Sources/Shared/MarkdownImageDataCollector.swift Sources/Shared/SharedPreferenceStore.swift Sources/Shared/ErrorIncident.swift Sources/Shared/FeedbackFollowUpState.swift Sources/Shared/FeedbackReproduction.swift Tests/FeedbackFollowUp/main.swift -o "$WORK/probe"
fi
# R48 F-03 & R62 B-F09: Mark child ownership unconfirmed BEFORE launching the probe and clear
# ONLY when the probe exits != 125 AND writes a regular non-symlink marker containing the exact
# expected quiescence token. If the probe returned 0 without confirmed quiescence, retain $WORK
# and exit nonzero so CI never treats unconfirmed cleanup as PASS.
PROBE_OWNERSHIP_UNCONFIRMED=1
rm -f "$QUIESCED_MARKER"
rc=0
FLUX_TEST_FEEDBACK_FOLLOWUP_QUIESCED_MARKER="$QUIESCED_MARKER" "$WORK/probe" || rc=$?
marker_verified=0
if [ ! -L "$QUIESCED_MARKER" ] && [ -f "$QUIESCED_MARKER" ]; then
  if /usr/bin/perl -e '
    use Fcntl qw(:DEFAULT :mode);
    my ($path) = @ARGV;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @st = stat($fh);
    exit 1 unless @st && S_ISREG($st[2]) && $st[7] == 9;
    my $buf = "";
    my $n = sysread($fh, $buf, 16);
    close($fh) or exit 1;
    exit(($n == 9 && $buf eq "quiesced\n") ? 0 : 1);
  ' -- "$QUIESCED_MARKER" 2>/dev/null; then
    marker_verified=1
  fi
fi
if [ "$rc" -ne 125 ] && [ "$marker_verified" -eq 1 ]; then
  PROBE_OWNERSHIP_UNCONFIRMED=0
elif [ "$rc" -eq 0 ]; then
  echo "FAIL: feedback follow-up probe exited 0 without confirmed quiescence marker; retaining $WORK." >&2
  rc=1
fi
exit "$rc"
