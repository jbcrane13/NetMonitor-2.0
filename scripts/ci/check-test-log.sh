#!/usr/bin/env bash
# Fails when a test log shows a failed run, or a crash that the test command's exit status can
# hide: xcodebuild restarts a crashed suite and can still report success.
#
#   scripts/ci/check-test-log.sh <log>
set -euo pipefail

# Read bytes: in a UTF-8 locale macOS tools can stop at an invalid one, and the crash goes unseen.
export LC_ALL=C

log="$1"
failed=0

fail() {
    echo "::error::$(basename "$log"): $1"
    failed=1
}

# Prints the matching lines. grep's status 1 means none; any other error stops the script.
# It reads the log itself: a here-string that can't make its temporary file also gives status 1.
matches() {
    local status=0
    grep -anE "$1" "$log" || status=$?
    if [[ "$status" -gt 1 ]]; then
        echo "::error::could not read $log" >&2
        return "$status"
    fi
}

# Swift Testing's closing line, for a run of one test or more.
runs="$(matches 'Test run with [1-9][0-9]* tests? .*(passed|failed) after [0-9.]+ seconds')"
failures="$(matches 'Test run with .* failed|\*\* TEST FAILED \*\*')"
# Core Data's "Fatal error.  The database at …", from tests that open a store they broke on
# purpose, has a full stop here. A Swift trap has a colon, or nothing when it has no message.
crashes="$(matches 'Restarting after unexpected|Fatal error(:|$)|Precondition failed|Assertion failed')"

if [[ -z "$runs" ]]; then
    fail "no finished 'Test run with N tests' line, so Swift Testing ran no test or never finished"
fi
if [[ -n "$failures" ]]; then
    fail "the test run failed"
    echo "$failures"
fi
if [[ -n "$crashes" ]]; then
    fail "a suite crashed"
    echo "$crashes"
fi

exit "$failed"
