#!/bin/bash
# Run on mini-pro-2, from the folder prepare.sh made.
#   run.sh build                         build both test bundles and verify the isolated app
#   run.sh test <Class/testMethod>...    one method per run, through the window guard
#   run.sh unit                         run the full hosted Mac unit suite through the window guard
# Each test invocation writes logs, result bundles and results.tsv beneath a unique runs/ folder.
# Wait for the operator to clear the host before starting tests.
# Exit codes 64 and 73-79 mean BLOCKED. Exit 76 includes a failed build isolation check.
set -uo pipefail
root="$(cd "$(dirname "$0")" && pwd)"; cd "$root" || exit 1
unset NM_MAC_HOSTED_UNIT NETMONITOR_LIVE_TESTS TEST_RUNNER_NETMONITOR_LIVE_TESTS NETMONITOR_LIVE_SCAN TEST_RUNNER_NETMONITOR_LIVE_SCAN
products="$root/dd/Build/Products"
export NM_MAC_UI_APP="$products/Debug/NetMonitor-macOS.app" NM_MAC_WINDOW_GUARD="$root/window-check"
testid=com.netmonitor.NetMonitor.xcuitest
# The shell owns the shared lock through cleanup. The descriptor form of lockf keeps the lock file.
interrupt_locked() {
    ((lock_status == 0)) || return 0
    lock_signal=$1
    lock_status=$2
    [[ -z "$lock_child" ]] || kill -s "$lock_signal" "$lock_child" 2>/dev/null || true
}
wait_for_group_exit() {
    local deadline=$((SECONDS + $2))
    while kill -0 -- "-$1" 2>/dev/null; do
        ((SECONDS < deadline)) || return 1
        sleep 0.1
    done
    return 0
}
stop_build_group() {
    # timeout can exit after its direct child exits, leaving a compiler in the same group.
    echo "Build process group $1 is still running after the command exited"
    kill -TERM -- "-$1" 2>/dev/null || true
    wait_for_group_exit "$1" 2 && return 0
    kill -KILL -- "-$1" 2>/dev/null || true
    wait_for_group_exit "$1" 2 && return 0
    echo "BLOCKED: build process group $1 did not exit"
    return 76
}
locked_child() {
    local status=0
    ((lock_status == 0)) || return "$lock_status"
    # Job control lets the asynchronous child receive SIGINT instead of inheriting it ignored.
    set -m
    if [[ "$1" == lockf ]]; then
        "$@" &
    else
        "$@" 9>&- &
    fi
    lock_child=$!
    set +m
    [[ -z "$lock_signal" ]] || kill -s "$lock_signal" "$lock_child" 2>/dev/null || true
    while true; do
        wait "$lock_child"
        status=$?
        # A trapped signal can interrupt wait before the child has finished.
        kill -0 "$lock_child" 2>/dev/null || break
    done
    if ((check_build_group)) && kill -0 -- "-$lock_child" 2>/dev/null; then
        # Even if the build returned success, it did not finish cleanly while its children were still running.
        if ! stop_build_group "$lock_child" || ((status == 0)); then status=76; fi
    fi
    lock_child=
    return "$status"
}
locked_build_stage() {
    local check_build_group=1
    locked_child timeout -k 15 "$@"
}
locked() {
    local lock_child= lock_signal= lock_status=0 status=0 check_build_group=0
    exec 9>> /tmp/nm-node-test.lock || return 73
    trap 'interrupt_locked TERM 143' TERM
    trap 'interrupt_locked INT 130' INT
    trap 'interrupt_locked HUP 129' HUP
    # The window wrapper handles TERM and waits for its children. QUIT uses that same cleanup path.
    trap 'interrupt_locked TERM 131' QUIT
    locked_child lockf -k -t 7200 9 || status=$?
    if ((status == 0 && lock_status == 0)); then
        "$@" || status=$?
    fi
    exec 9>&-
    trap - TERM INT HUP QUIT
    ((lock_status == 0)) || return "$lock_status"
    return "$status"
}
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
# Match both the executable path and process start time before escalating.
app_process() { ps -p "$1" -o lstart= -o comm=; }
wait_for_app_exit() {
    local deadline=$((SECONDS + $3))
    while [[ "$(app_process "$1")" == "$2" ]]; do
        ((SECONDS < deadline)) || return 1
        sleep 0.2
    done
    return 0
}
# The guard can leave this copy running. Only signal the exact built app.
close_own() {
    local p identity status=0
    for p in $(pgrep -x NetMonitor-macOS); do
        identity="$(app_process "$p")"
        [[ "$identity" == *" $NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ]] || continue
        kill -TERM "$p" 2>/dev/null || true
        if ! wait_for_app_exit "$p" "$identity" 5; then
            if [[ "$(app_process "$p")" == "$identity" ]]; then
                kill -KILL "$p" 2>/dev/null || true
            fi
            if ! wait_for_app_exit "$p" "$identity" 2; then
                echo "BLOCKED: cleanup could not stop the test app ($p)"
                status=76
                continue
            fi
        fi
        echo "Closed the leftover test app ($p)"
    done
    return "$status"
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
    local before after guard rc=0 cleanup_rc=0
    if [[ "$2" == 1 ]]; then
        for guard in source/scripts/mac-ui/{with-unlocked-console.sh,mac-window-preflight.swift}; do
            grep -Fq NM_MAC_HOSTED_UNIT "$guard" ||
                { echo 'NOT RUN: prepared source predates the hosted-unit window guard'; return 75; }
        done
    fi
    if [[ ! -f "$products/.isolated-build-ready" || ! -x "$NM_MAC_WINDOW_GUARD" || ! -s "$3" ]] || ! isolated; then
        echo 'NOT RUN: no verified isolated build and run file'
        return 76
    fi
    before="$(realstate)" || { echo 'NOT RUN: could not list or stat the real store'; return 76; }
    locked_child timeout "$1" env NM_MAC_HOSTED_UNIT="$2" bash source/scripts/mac-ui/with-unlocked-console.sh \
        xcodebuild test-without-building -xctestrun "$3" "${@:4}" || rc=$?
    close_own || cleanup_rc=$?
    after="$(realstate)" || { echo 'BLOCKED: could not list or stat the real store after the run'; return 76; }
    if [[ "$before" != "$after" ]]; then
        echo 'FAILED: real store changed'
        return 1
    fi
    ((cleanup_rc == 0)) || return "$cleanup_rc"
    if ((rc == 0)); then echo 'Real store metadata unchanged'; fi
    return "$rc"
}
create_artifacts() {
    mkdir -p "$root/runs" || return 1
    artifacts="$(mktemp -d "$root/runs/$(date -u +%Y%m%dT%H%M%SZ)-$$.XXXXXX")" || return 1
    mkdir "$artifacts/logs" "$artifacts/results" || return 1
    printf 'Artifacts: %s\n' "$artifacts"
}

# Invalidate any old publication before touching the build. Publish only after both run files are ready.
build_isolated() {
    rm -f -- "$products/.isolated-build-ready" || return 76
    # Xcode puts the SDK version in this filename. Only the current build's output can count.
    rm -f -- "$products"/NetMonitor-macOS_*.xctestrun || return 76
    locked_build_stage 120 xcrun swiftc source/scripts/mac-ui/mac-window-preflight.swift -o window-check || return $?
    locked_build_stage 1500 bash -c '
        cd source && bash scripts/mac-ui/check-internal-space.sh && exec xcodebuild "$@"
    ' _ build-for-testing -project NetMonitor-2.0.xcodeproj -scheme NetMonitor-macOS \
        -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$root/dd" \
        CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
        -parallel-testing-enabled NO || return $?
    isolated || { echo 'REFUSED: this build could reach the real container'; return 76; }
    local raw
    shopt -s nullglob
    raw=("$products"/NetMonitor-macOS_*.xctestrun)
    shopt -u nullglob
    [[ ${#raw[@]} == 1 ]] || { echo 'Expected one generated Mac .xctestrun'; return 76; }
    locked_child python3 -I prepare-run-file.py "${raw[0]}" "$products/no-capture.xctestrun" NetMonitor-macOSUITests || return 76
    locked_child python3 -I prepare-run-file.py "${raw[0]}" "$products/no-capture-unit.xctestrun" NetMonitor-macOSTests || return 76
    ((lock_status == 0)) || return "$lock_status"
    touch "$products/.isolated-build-ready"
}

record_result() {
    tee -a "$artifacts/results.tsv" && return 0
    echo "ARTIFACT FAILURE: could not write $artifacts/results.tsv" >&2
    return 1
}

guard_verdict() {
    case "$1" in
        78) echo 'NOT COUNTED' ;;
        64|73|74|75|76|77|79) echo 'BLOCKED' ;;
        124|129|130|131|143) echo 'STOPPED' ;;
        *) return 1 ;;
    esac
}

case "${1:-}" in
build)
    create_artifacts || exit 1
    rc=0
    locked build_isolated > "$artifacts/build.log" 2>&1 || rc=$?
    tail -6 "$artifacts/build.log"
    ((rc == 0)) || exit "$rc"
    echo "BUILD OK $(cat source/SOURCE_SHA)" ;;
test)
    shift
    [[ $# -gt 0 ]] || { echo 'Usage: run.sh test <Class/testMethod> ...' >&2; exit 64; }
    for n in "$@"; do
        [[ "$n" =~ ^[a-zA-Z0-9_]+/[a-zA-Z0-9_]+$ ]] || { echo "Invalid test selector: $n" >&2; exit 64; }
    done
    create_artifacts || exit 1
    batch_rc=0
    for n in "$@"; do
        suite="${n%/*}"
        method="${n#*/}"
        for try in 1 2; do
            f="${n//\//-}-$try"; [[ ! -e "$artifacts/logs/$f.log" ]] || { echo "already there: $f"; exit 1; }
            locked guarded_run 420 0 "$products/no-capture.xctestrun" \
                -destination 'platform=macOS,arch=arm64' \
                -parallel-testing-enabled NO -derivedDataPath "$root/dd" -resultBundlePath "$artifacts/results/$f.xcresult" \
                "-only-testing:NetMonitor-macOSUITests/$n" > "$artifacts/logs/$f.log" 2>&1
            rc=$?
            if ! verdict="$(guard_verdict "$rc")"; then
                ran="$(LC_ALL=C grep -aoE "^Test Case '-\\[([[:alnum:]_-]+\\.)?$suite $method\\]' (passed|failed|skipped) \\([0-9.]+ seconds\\)" "$artifacts/logs/$f.log" |
                    tail -1 | grep -oE '(passed|failed|skipped) \([0-9.]+ seconds\)')"
                if LC_ALL=C grep -aqE 'Restarting after unexpected|Fatal error(:|$)|Precondition failed|Assertion failed' "$artifacts/logs/$f.log"; then
                    ran="CRASHED: see the log"
                fi
                if ((rc == 0)) && [[ "$ran" != passed* ]]; then
                    echo "FAILED: no clean passing result for $n" | tee -a "$artifacts/logs/$f.log"
                    ran="${ran:-NO PASS: missing result}"
                    rc=1
                fi
                if ((rc != 0)) && [[ "$ran" == passed* ]]; then ran=FAILED; fi
                verdict="${ran:-NO RESULT}"
            fi
            printf '%s\ttry %s\texit %s\t%s\t%s\n' "$n" "$try" "$rc" "$verdict" "$(date +%H:%M:%S)" | record_result || exit 1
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
    create_artifacts || exit 1
    for try in 1 2; do
        f="unit-$try"; [[ ! -e "$artifacts/logs/$f.log" ]] || { echo "already there: $f"; exit 1; }
        locked guarded_run 1800 1 "$products/no-capture-unit.xctestrun" \
            -destination 'platform=macOS,arch=arm64' \
            -parallel-testing-enabled NO -derivedDataPath "$root/dd" -resultBundlePath "$artifacts/results/$f.xcresult" \
            > "$artifacts/logs/$f.log" 2>&1
        rc=$?
        if ((rc == 0)); then
            bash source/scripts/ci/check-test-log.sh "$artifacts/logs/$f.log" >> "$artifacts/logs/$f.log" 2>&1 || rc=$?
        fi
        tail -6 "$artifacts/logs/$f.log"
        ran=FAILED
        if ((rc == 0)); then ran=PASSED; fi
        verdict="$(guard_verdict "$rc")" || verdict="$ran"
        printf 'Unit suite\ttry %s\texit %s\t%s\t%s\n' "$try" "$rc" "$verdict" "$artifacts/logs/$f.log" | record_result || exit 1
        [[ $rc == 78 && $try == 1 ]] || exit "$rc"
    done ;;
*) echo 'Usage: run.sh build | test <Class/testMethod> ... | unit' >&2; exit 64 ;;
esac
