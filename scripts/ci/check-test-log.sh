#!/usr/bin/env bash
# Fails when a test log shows a crash that the test command's exit status can hide:
# xcodebuild restarts a crashed suite and can still report success.
#
#   scripts/ci/check-test-log.sh <log>
set -euo pipefail

# Read bytes: in a UTF-8 locale macOS sed stops at an invalid one, and the crash goes unseen.
export LC_ALL=C

log="$1"
failed=0

fail() {
    echo "::error::$(basename "$log"): $1"
    failed=1
}

if ! grep -aq 'Test run with' "$log"; then
    fail "no 'Test run with' line, so the Swift Testing run never finished"
fi

# Core Data logs "Fatal error.  The database at … is corrupted" when a test opens a store it
# broke on purpose. That is SQLite's wording for error 26, not a crash.
text="$(sed 's/Fatal error\.  The database at//g' "$log")"
# grep's status 1 means no match; anything else is an error and stops the script.
crashes="$(grep -anE 'Restarting after unexpected|Fatal error' <<<"$text")" || [[ $? -eq 1 ]]
if [[ -n "$crashes" ]]; then
    fail "a suite crashed"
    echo "$crashes" | head -20
fi

exit "$failed"
