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
# R48 F-03: Mark child ownership unconfirmed BEFORE launching the probe and clear ONLY when
# the probe exits != 125 AND affirmatively writes the quiescence marker after reaping its unzip group.
PROBE_OWNERSHIP_UNCONFIRMED=1
rm -f "$QUIESCED_MARKER"
rc=0
FLUX_TEST_FEEDBACK_FOLLOWUP_QUIESCED_MARKER="$QUIESCED_MARKER" "$WORK/probe" || rc=$?
if [ "$rc" -ne 125 ] && [ -f "$QUIESCED_MARKER" ]; then
  PROBE_OWNERSHIP_UNCONFIRMED=0
fi
exit "$rc"
