#!/bin/bash
# Run on mini-pro-2, from the folder prepare.sh made.
#   run.sh build                         build both test bundles and verify the isolated app
#   run.sh test <Class/testMethod>...    one method per run, through the window guard
#   run.sh unit                         run the full hosted Mac unit suite through the window guard
# Wait for the operator to clear the host before starting tests.
# Exit codes 64 and 73-79 mean BLOCKED. Exit 76 includes a failed build isolation check.
set -uo pipefail
root="$(cd "$(dirname "$0")" && pwd)"; cd "$root" || exit 1
unset NM_MAC_HOSTED_UNIT NETMONITOR_LIVE_TESTS TEST_RUNNER_NETMONITOR_LIVE_TESTS NETMONITOR_LIVE_SCAN TEST_RUNNER_NETMONITOR_LIVE_SCAN
products="$root/dd/Build/Products"
export NM_MAC_UI_APP="$products/Debug/NetMonitor-macOS.app" NM_MAC_WINDOW_GUARD="$root/window-check"
testid=com.netmonitor.NetMonitor.xcuitest
# The one lock all projects share on this Mac. -k keeps the file, or two waiting runs can both get the lock.
locked() { lockf -k -t 7200 /tmp/nm-node-test.lock "$@"; }
# Fails closed: a build with the real bundle ID, a team signature, no sandbox or a Keychain group is refused.
isolated() {
    local ent sig
    codesign --verify --strict "$NM_MAC_UI_APP" || return 1
    ent="$(codesign -d --xml --entitlements - "$NM_MAC_UI_APP" 2>/dev/null)" && sig="$(codesign -dv --verbose=4 "$NM_MAC_UI_APP" 2>&1)" || return 1
    [[ "$(plutil -extract CFBundleIdentifier raw "$NM_MAC_UI_APP/Contents/Info.plist")" == "$testid" ]] &&
        grep -Fxq "Identifier=$testid" <<<"$sig" && grep -Fxq "Signature=adhoc" <<<"$sig" && grep -Fxq 'TeamIdentifier=not set' <<<"$sig" &&
        [[ "$(plutil -extract 'com\.apple\.security\.app-sandbox' raw - <<<"$ent")" == true ]] &&
        ! grep -q 'keychain-access-groups\|application-identifier' <<<"$ent"
}
# The guard opens this copy of the app, and a blocked test leaves it running. Closes only this folder's copy.
close_own() {
    local p
    for p in $(pgrep -x NetMonitor-macOS); do
        [[ "$(ps -p "$p" -o comm=)" == "$NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ]] && kill -TERM "$p" && echo "closed the leftover test app ($p)"
    done
}
# Compare only path, size and mtime metadata. Never open the installed app's files.
realstate() {
    python3 -I - "$HOME/Library/Containers/com.netmonitor.NetMonitor/Data/Library/Application Support" <<'PYTHON'
import json
import os
import sys

try:
    entries = os.scandir(sys.argv[1])
except FileNotFoundError:
    sys.exit(0)
except OSError:
    sys.exit(1)

try:
    with entries:
        stores = sorted((entry for entry in entries if entry.name.startswith("default.store")), key=lambda entry: entry.name)
        for entry in stores:
            info = entry.stat(follow_symlinks=False)
            print(json.dumps((entry.name, info.st_size, info.st_mtime_ns)))
except OSError:
    sys.exit(1)
PYTHON
}
guarded_run() {
    local before after rc=0
    before="$(realstate)" || { echo 'NOT RUN: could not list or stat the real store'; return 76; }
    timeout "$1" env NM_MAC_HOSTED_UNIT="$2" bash source/scripts/mac-ui/with-unlocked-console.sh "${@:3}" || rc=$?
    close_own
    after="$(realstate)" || { echo 'BLOCKED: could not list or stat the real store after the run'; return 76; }
    if [[ "$before" != "$after" ]]; then
        echo 'FAILED: real store changed'
        return 1
    fi
    if ((rc == 0)); then echo 'Real store metadata unchanged'; fi
    return "$rc"
}
# Hold the lock across the metadata checks, the guarded command and cleanup.
run_locked() {
    locked bash -c "$(declare -f realstate close_own guarded_run)"'; guarded_run "$@"' _ "$@"
}

case "${1:-}" in
build)
    locked timeout 120 xcrun swiftc source/scripts/mac-ui/mac-window-preflight.swift -o window-check || exit $?
    (cd source && locked timeout 1500 bash -c '
        bash scripts/mac-ui/check-internal-space.sh && exec xcodebuild "$@"
    ' _ build-for-testing -project NetMonitor-2.0.xcodeproj -scheme NetMonitor-macOS \
        -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$root/dd" \
        CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
        -parallel-testing-enabled NO) > build.log 2>&1
    rc=$?; tail -3 build.log; ((rc == 0)) || exit $rc
    isolated || { echo 'REFUSED: this build could reach the real container'; exit 76; }
    shopt -s nullglob
    raw=("$products"/NetMonitor-macOS_*.xctestrun); [[ ${#raw[@]} == 1 ]] || { echo 'Expected one generated Mac .xctestrun'; exit 1; }
    python3 -I prepare-run-file.py "${raw[0]}" "$products/no-capture.xctestrun" NetMonitor-macOSUITests || exit 1
    python3 -I prepare-run-file.py "${raw[0]}" "$products/no-capture-unit.xctestrun" NetMonitor-macOSTests || exit 1
    echo "BUILD OK $(cat source/SOURCE_SHA)" ;;
test)
    shift
    [[ $# -gt 0 ]] || { echo 'Usage: run.sh test <Class/testMethod> ...' >&2; exit 64; }
    for n in "$@"; do
        [[ "$n" =~ ^[a-zA-Z0-9_]+/[a-zA-Z0-9_]+$ ]] || { echo "Invalid test selector: $n" >&2; exit 64; }
    done
    mkdir -p logs results || exit 1
    isolated || { echo 'REFUSED: this build could reach the real container'; exit 76; }
    batch_rc=0
    for n in "$@"; do
        suite="${n%/*}"
        method="${n#*/}"
        for try in 1 2; do
            f="${n//\//-}-$try"; [[ ! -e logs/$f.log ]] || { echo "already there: $f"; exit 1; }
            run_locked 420 0 xcodebuild test-without-building \
                -xctestrun "$products/no-capture.xctestrun" -destination 'platform=macOS,arch=arm64' \
                -parallel-testing-enabled NO -derivedDataPath "$root/dd" -resultBundlePath "results/$f.xcresult" \
                "-only-testing:NetMonitor-macOSUITests/$n" > "logs/$f.log" 2>&1
            rc=$?
            ran="$(LC_ALL=C grep -aoE "^Test Case '-\\[([[:alnum:]_-]+\\.)?$suite $method\\]' (passed|failed|skipped) \\([0-9.]+ seconds\\)" "logs/$f.log" |
                tail -1 | grep -oE '(passed|failed|skipped) \([0-9.]+ seconds\)')"
            if LC_ALL=C grep -aqE 'Restarting after unexpected|Fatal error(:|$)|Precondition failed|Assertion failed' "logs/$f.log"; then
                ran="CRASHED: see the log"
            fi
            if ((rc == 0)) && [[ "$ran" != passed* ]]; then
                echo "FAILED: no clean passing result for $n" | tee -a "logs/$f.log"
                ran="${ran:-NO PASS: missing result}"
                rc=1
            fi
            printf '%s\ttry %s\texit %s\t%s\t%s\n' "$n" "$try" "$rc" "${ran:-NOT RUN: blocked}" "$(date +%H:%M:%S)" | tee -a results.tsv
            [[ $rc == 78 && $try == 1 ]] || break
        done
        case $rc in
            0) ;;
            65) batch_rc=65 ;;
            *) echo "STOPPED at $n: exit $rc"; batch_rc=$rc; break ;;
        esac
    done
    exit "$batch_rc" ;;
unit)
    [[ $# == 1 ]] || { echo 'Usage: run.sh unit' >&2; exit 64; }
    for guard in source/scripts/mac-ui/{with-unlocked-console.sh,mac-window-preflight.swift}; do
        grep -Fq NM_MAC_HOSTED_UNIT "$guard" ||
            { echo 'NOT RUN: prepared source predates the hosted-unit window guard'; exit 75; }
    done
    mkdir -p logs results || exit 1
    isolated || { echo 'REFUSED: this build could reach the real container'; exit 76; }
    for try in 1 2; do
        f="unit-$try"; [[ ! -e logs/$f.log ]] || { echo "already there: $f"; exit 1; }
        run_locked 1800 1 xcodebuild test-without-building \
            -xctestrun "$products/no-capture-unit.xctestrun" -destination 'platform=macOS,arch=arm64' \
            -parallel-testing-enabled NO -derivedDataPath "$root/dd" -resultBundlePath "results/$f.xcresult" \
            > "logs/$f.log" 2>&1
        rc=$?
        if ((rc == 0)); then
            bash source/scripts/ci/check-test-log.sh "logs/$f.log" >> "logs/$f.log" 2>&1 || rc=$?
        fi
        tail -6 "logs/$f.log"
        printf 'Unit suite\ttry %s\texit %s\t%s\n' "$try" "$rc" "logs/$f.log" | tee -a results.tsv
        [[ $rc == 78 && $try == 1 ]] || exit "$rc"
    done ;;
*) echo 'Usage: run.sh build | test <Class/testMethod> ... | unit' >&2; exit 64 ;;
esac
