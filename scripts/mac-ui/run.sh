#!/bin/bash
# Run on mini-pro-2, from the folder prepare.sh made.
#   run.sh build                         build both test bundles and verify the isolated app
#   run.sh test <Class/testMethod>...    one method per run, through the window guard
#   run.sh unit                         run the full hosted Mac unit suite through the window guard
# Each test invocation writes logs, result bundles and results.tsv beneath a unique runs/ folder.
# UI rows include an evidence field for skipped window captures, separate from the test verdict.
# Wait for the operator to clear the host before starting tests.
# A detached supervisor owns the lock through builds, tests and cleanup, even if the caller is killed.
# A failed cleanup leaves markers (.blocked and .in-flight) beside the shared lock.
# The blocked supervisor keeps the real lock. After verifying that leftovers are gone, an operator creates
# the release file named in the log. Once the supervisor exits, clear each remaining marker under the lock:
#   lockf -k /tmp/nm-node-test.lock rmdir <marker-path>
# Exit codes 64 and 73-79 mean BLOCKED. Exit 76 includes a failed build isolation check.
# Leave errexit off because this runner handles exit codes and cleanup explicitly.
set -uo pipefail
root="$(cd "$(dirname "$0")" && pwd -P)"; cd "$root" || exit 1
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
block_host() { host_cleanup_failed=1; }
hold_blocked_host() {
    local group release="$artifacts/$f.release-lock"
    if mkdir "$host_blocked" 2>/dev/null || [[ -d "$host_blocked" ]]; then
        echo "BLOCKED: host cleanup required before more runs ($host_blocked)"
    else
        echo "BLOCKED: could not create host block marker ($host_blocked)" >&2
    fi
    echo "BLOCKED: after verifying all leftovers are gone, create $release to release the shared lock"
    touch "$artifacts/$f.holding-lock"
    until [[ -f "$release" ]]; do sleep 1; done
    for group in "${retained_groups[@]+"${retained_groups[@]}"}"; do
        until wait_for_group_exit "$group" 2; do :; done
    done
}
stop_group() {
    # A supervisor can exit after its direct child exits, leaving other members in the group.
    echo "$2 process group $1 is still running after the command exited"
    kill -TERM -- "-$1" 2>/dev/null || true
    wait_for_group_exit "$1" 2 && return 0
    kill -KILL -- "-$1" 2>/dev/null || true
    wait_for_group_exit "$1" 2 && return 0
    echo "BLOCKED: $2 process group $1 did not exit"
    retained_groups+=("$1")
    block_host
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
    if [[ -n "$drain_group" ]] && kill -0 -- "-$lock_child" 2>/dev/null; then
        if ! stop_group "$lock_child" "$drain_group" || ((status == 0)); then status=76; fi
    fi
    lock_child=
    return "$status"
}
locked_build_stage() {
    local drain_group=Build
    locked_child timeout -k 15 "$@"
}
lock_matches_path() {
    python3 -I - "$1" <<'PYTHON'
import os
import sys

try:
    held = os.fstat(9)
    current = os.stat(sys.argv[1])
except FileNotFoundError:
    sys.exit(1)
except OSError:
    sys.exit(73)
sys.exit((held.st_dev, held.st_ino) != (current.st_dev, current.st_ino))
PYTHON
}
locked() {
    local lock_path=/tmp/nm-node-test.lock deadline=$((SECONDS + 7200)) remaining
    local host_blocked="$lock_path.blocked" in_flight="$lock_path.in-flight" host_cleanup_failed=0
    local lock_child= lock_signal= lock_status=0 status=0 drain_group=
    local retained_groups=()
    trap 'interrupt_locked TERM 143' TERM
    trap 'interrupt_locked INT 130' INT
    trap 'interrupt_locked HUP 129' HUP
    # The window wrapper handles TERM and waits for its children. QUIT uses that same cleanup path.
    trap 'interrupt_locked TERM 131' QUIT
    while ((lock_status == 0)); do
        remaining=$((deadline - SECONDS))
        ((remaining >= 0)) || { status=75; break; }
        exec 9>> "$lock_path" || { status=73; break; }
        locked_child lockf -k -t "$remaining" 9 || { status=$?; break; }
        lock_matches_path "$lock_path" || status=$?
        if ((status == 0)); then
            if [[ -e "$host_blocked" || -L "$host_blocked" ]]; then
                echo "BLOCKED: host cleanup required before more runs ($host_blocked)"
                status=76
            elif [[ -e "$in_flight" || -L "$in_flight" ]]; then
                echo "BLOCKED: unfinished test cleanup ($in_flight)"
                status=76
            elif ((lock_status == 0)); then
                "$@" || status=$?
                if ((host_cleanup_failed)); then
                    hold_blocked_host
                    status=76
                fi
            fi
            break
        fi
        ((status == 1)) || break
        # A path-form lockf owner may have unlinked and replaced the inode while we waited.
        exec 9>&-
        status=0
    done
    exec 9>&-
    trap - TERM INT HUP QUIT
    ((lock_status == 0)) || return "$lock_status"
    return "$status"
}
# Check the same selected xcodebuild that the stage will execute, including DEVELOPER_DIR.
verified_capture_toolchain() {
    local output="$artifacts/$f-xcode-version" drain_group="Xcode version check"
    local selected="${DEVELOPER_DIR:-}"
    if [[ -z "$selected" ]]; then selected="$(xcode-select -p)" || selected=; fi
    if [[ -n "$selected" && "$selected" != /* ]]; then selected="$root/$selected"; fi
    export DEVELOPER_DIR="$selected"
    if [[ -n "$selected" ]] && xcodebuild_path="$(type -P xcodebuild)"; then
        [[ "$xcodebuild_path" == /* ]] || xcodebuild_path="$root/$xcodebuild_path"
        if locked_child timeout -k 15 15 "$xcodebuild_path" -version > "$output" &&
            capture_toolchain="$(cat "$output")"; then
            # Before adding an entry, verify XCUIAutomation still names both capture switches
            # and confirm the first UI result bundle has no automatic screenshots or recordings.
            case "$capture_toolchain" in
                $'Xcode 27.3\nBuild version 27C47') return 0 ;;
            esac
        fi
    fi
    printf 'BLOCKED: NOT RUN: unverified Xcode for capture-disabled testing (%s). See the verified_capture_toolchain allowlist in run.sh.\n' \
        "${capture_toolchain//$'\n'/, }"
    return 64
}

check_product_paths() {
    local path
    for path in "$root/dd" "$root/dd/Build" "$products"; do
        if [[ -L "$path" ]]; then
            echo "BLOCKED: NOT RUN: build ancestor is a symlink: $path"
            return 64
        fi
    done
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
list_test_apps() {
    local status=0
    # The UI runner name exceeds Darwin's short process-name field. Verify the full path with ps.
    pgrep -f '(^|/)NetMonitor-macOS(UITests-Runner)?([[:space:]]|$)' || status=$?
    if ((status != 0 && status != 1)); then
        echo "BLOCKED: pgrep could not check for leftover test apps (exit $status)" >&2
        return 76
    fi
}
# A missing ps row may mean the process exited between calls. Check the current list before blocking.
checked_app_process() {
    local identity pids
    if identity="$(app_process "$1")" && [[ -n "$identity" ]]; then
        printf '%s\n' "$identity"
        return 0
    fi
    pids="$(list_test_apps)" || return 76
    [[ $'\n'"$pids"$'\n' == *$'\n'"$1"$'\n'* ]] || return 1
    echo "BLOCKED: could not verify candidate test app ($1)" >&2
    return 76
}
wait_for_app_exit() {
    local deadline=$((SECONDS + $3)) current status
    while true; do
        status=0
        current="$(checked_app_process "$1")" || status=$?
        case "$status" in
            0) [[ "$current" == "$2" ]] || return 0 ;;
            1) return 0 ;;
            *) return 76 ;;
        esac
        ((SECONDS < deadline)) || return 1
        sleep 0.2
    done
}
# Xcode can leave the app or its separately launched UI runner behind. Match only this build.
check_own_processes() {
    local mode=$1 p pids identity current kind status=0 check waited
    local runner=NetMonitor-macOSUITests-Runner
    pids="$(list_test_apps)" || { block_host; return 76; }
    for p in $pids; do
        check=0
        identity="$(checked_app_process "$p")" || check=$?
        case "$check" in
            0) ;;
            1)
                # This snapshot lost a candidate. Start over with a new list.
                ((status == 0)) && return 1
                return "$status" ;;
            *) block_host; status=76; continue ;;
        esac
        case "$identity" in
            *" $NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS") kind=app ;;
            *" $products/Debug/$runner.app/Contents/MacOS/$runner") kind=runner ;;
            *) continue ;;
        esac
        if [[ "$mode" == verify ]]; then
            echo "BLOCKED: a test $kind is still running after cleanup ($p)"
            block_host
            status=76
            continue
        fi
        own_process_seen=1
        kill -TERM "$p" 2>/dev/null || true
        waited=0
        wait_for_app_exit "$p" "$identity" 5 || waited=$?
        if ((waited == 1)); then
            check=0
            current="$(checked_app_process "$p")" || check=$?
            if ((check == 0)) && [[ "$current" == "$identity" ]]; then
                kill -KILL "$p" 2>/dev/null || true
                waited=0
                wait_for_app_exit "$p" "$identity" 2 || waited=$?
            else
                waited=0
                if ((check == 76)); then waited=76; fi
            fi
        fi
        if ((waited)); then
            echo "BLOCKED: cleanup could not verify the test app stopped ($p)"
            block_host
            status=76
        else
            echo "Closed the leftover test app ($p)"
        fi
    done
    return "$status"
}
verify_test_group_stopped() {
    if [[ -n "$1" ]] && kill -0 -- "-$1" 2>/dev/null; then
        echo "BLOCKED: XCTest process group $1 is still running"
        return 76
    fi
}
# An app that shows up late is closed and starts the 20 seconds again. The lock stays held only if that goes on for 90.
wait_for_quiet() {
    local required=$1 group=$2 quiet_until=$SECONDS deadline=$((SECONDS + 90)) scan_rc
    if ((required)); then quiet_until=$((SECONDS + 20)); fi
    while ((SECONDS <= deadline)); do
        verify_test_group_stopped "$group" || return $?
        own_process_seen=0
        scan_rc=0
        check_own_processes stop || scan_rc=$?
        ((scan_rc <= 1)) || return "$scan_rc"
        if ((required && (own_process_seen || scan_rc))); then
            quiet_until=$((SECONDS + 20))
        fi
        ((quiet_until <= deadline && SECONDS <= deadline)) || break
        if ((scan_rc == 0 && SECONDS >= quiet_until)); then
            if ((required)); then echo 'Verified a 20-second quiet window after test cleanup'; fi
            return 0
        fi
        sleep 0.5
    done
    echo 'BLOCKED: test cleanup did not reach a 20-second quiet window'
    return 76
}

verify_stable_cleanup() {
    local group=$1 deadline=$((SECONDS + 5)) clean_scans=0 scan_rc
    while ((SECONDS <= deadline)); do
        verify_test_group_stopped "$group" || return $?
        scan_rc=0
        check_own_processes verify || scan_rc=$?
        case "$scan_rc" in
            0) clean_scans=$((clean_scans + 1)) ;;
            1) clean_scans=0 ;;
            *) return "$scan_rc" ;;
        esac
        ((clean_scans < 2)) || return 0
        sleep 0.5
    done
    echo 'BLOCKED: final process list did not stabilize'
    return 76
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

    identity = "NetMonitor/network-identity.json"
    try:
        info = os.stat(os.path.join(sys.argv[1], identity), follow_symlinks=False)
    except FileNotFoundError:
        pass
    else:
        print(json.dumps((identity, info.st_size, info.st_mtime_ns)))
except OSError:
    sys.exit(1)
PYTHON
}
run_file_tool() {
    local rc=0
    locked_child python3 -I prepare-run-file.py "$@" || rc=$?
    case "$rc" in
        0|64) return "$rc" ;;
        *) return 76 ;;
    esac
}
guarded_run() {
    local before after guard rc=0 cleanup_rc=0 state_rc=0 test_group=
    local xcodebuild_path= capture_toolchain=unknown own_process_seen=0 quiet_required=0
    local control="$artifacts/$f-control" drain_group="Test supervisor" target=NetMonitor-macOSUITests
    check_product_paths || return $?
    if [[ "$2" == 1 ]]; then
        target=NetMonitor-macOSTests
        [[ -r "$root/check-test-log.sh" ]] ||
            { echo 'BLOCKED: NOT RUN: prepare again to stage the reviewed test-log checker'; return 64; }
        for guard in source/scripts/mac-ui/{with-unlocked-console.sh,mac-window-preflight.swift}; do
            grep -Fq NM_MAC_HOSTED_UNIT "$guard" ||
                { echo 'NOT RUN: prepared source predates the hosted-unit window guard'; return 75; }
        done
        grep -Fxq 'if hostedUnit, NSScreen.screens.count != 1 {' source/scripts/mac-ui/mac-window-preflight.swift ||
            { echo 'NOT RUN: prepared source predates the hosted-unit single-display guard'; return 75; }
    fi
    if [[ ! -f "$products/.isolated-build-ready" || ! -x "$NM_MAC_WINDOW_GUARD" || ! -s "$3" ]] || ! isolated; then
        echo 'NOT RUN: no verified isolated build and run file'
        return 76
    fi
    verified_capture_toolchain || return $?
    if [[ "$(cat "$products/.isolated-build-ready")" != "$capture_toolchain" ]]; then
        echo 'BLOCKED: NOT RUN: rebuild with the verified Xcode before testing'
        return 64
    fi
    local verify_args=("$3" "$target")
    if [[ "$2" == 0 ]]; then
        local selectors
        read -r -a selectors <<< "$4" || return 64
        verify_args+=(--selectors "${selectors[@]}")
    fi
    run_file_tool --verify "${verify_args[@]}" || {
        rc=$?
        if ((rc == 64)); then return 64; fi
        echo 'NOT RUN: rebuild to publish a verified capture-disabled run file'
        return 76
    }
    before="$(realstate)" || { echo 'NOT RUN: could not list or stat the real store'; return 76; }
    mkdir "$control" && touch "$control/launch" || { echo 'NOT RUN: could not create test launch control'; return 76; }
    mkdir "$in_flight" || { echo 'NOT RUN: could not create in-flight marker'; return 76; }
    # The wrapper gives its command a separate process group. Register it before xcodebuild can run.
    # Record the open attempt before submitting it, even if Launch Services hasn't started the app yet.
    locked_child timeout -k 25 "$1" env NM_MAC_HOSTED_UNIT="$2" bash -c '
        launch_control=$1
        shift
        window_check=$NM_MAC_WINDOW_GUARD
        # A nested probe may run in a command substitution whose status the guard ignores.
        # Notify this wrapper directly so every probe deadline reaches the same cleanup.
        probe_timeout() {
            trap "" USR1
            echo "BLOCKED: console or window probe timed out"
            if [[ -n "${test_pid:-}" ]]; then stop_test; else echo "NOT RUN: the command was not started"; fi
            exit 76
        }
        trap probe_timeout USR1
        bounded_probe() {
            local rc=0
            timeout --foreground -k 1 3 "$@" || rc=$?
            if ((rc == 124 || rc == 137)); then kill -USR1 "$$"; fi
            return "$rc"
        }
        ioreg() { bounded_probe ioreg "$@"; }
        plutil() { bounded_probe plutil "$@"; }
        lsappinfo() { bounded_probe lsappinfo "$@"; }
        window_probe() { bounded_probe "$window_check" "$@"; }
        NM_MAC_WINDOW_GUARD=window_probe
        export -n NM_MAC_WINDOW_GUARD
        open() {
            [[ -f "$launch_control/launch" ]] &&
                touch "$launch_control/open-requested" || return 76
            command open "$@"
        }
        source "$0"
    ' source/scripts/mac-ui/with-unlocked-console.sh "$control" \
        bash -c '
            control=$1
            shift
            read -r pgid <<< "$(ps -p "$$" -o pgid=)"
            [[ "$pgid" == "$$" ]] || { echo "NOT RUN: XCTest has no dedicated process group"; exit 76; }
            printf "%s\n" "$$" > "$control/group.tmp" && mv "$control/group.tmp" "$control/group" || exit 76
            [[ -f "$control/launch" ]] || exit 76
            # XCTest can launch processes outside this group in both test modes.
            touch "$control/test-requested" || exit 76
            exec "$@"
        ' _ "$control" "$xcodebuild_path" test-without-building -xctestrun "$3" "${@:5}" || rc=$?
    # Disable any delayed launch before reading the registered group.
    rm -f -- "$control/launch" || { echo 'BLOCKED: could not close test launch control'; block_host; cleanup_rc=76; }
    if [[ -f "$control/open-requested" || -f "$control/test-requested" ]]; then
        quiet_required=1
    fi
    if [[ -f "$control/group" ]]; then
        read -r test_group < "$control/group" || test_group=
        if [[ ! "$test_group" =~ ^[1-9][0-9]*$ || "$test_group" == 1 ]]; then
            echo 'BLOCKED: invalid XCTest process group'
            block_host
            cleanup_rc=76
        else
            if kill -0 -- "-$test_group" 2>/dev/null; then
                quiet_required=1
                if stop_group "$test_group" XCTest; then
                    # A passing exit with leftover processes is not a clean result.
                    if ((rc == 0)); then rc=76; fi
                else
                    cleanup_rc=76
                fi
            fi
        fi
    fi
    if ((cleanup_rc == 0 && host_cleanup_failed == 0)); then
        wait_for_quiet "$quiet_required" "$test_group" || { cleanup_rc=$?; block_host; }
    fi
    after="$(realstate)" || state_rc=76
    verify_stable_cleanup "$test_group" || { cleanup_rc=$?; block_host; }
    if ((cleanup_rc == 0 && host_cleanup_failed == 0)); then
        if ! rmdir "$in_flight"; then
            echo 'BLOCKED: could not clear in-flight marker'
            block_host
            cleanup_rc=76
        fi
    fi
    ((cleanup_rc == 0)) || return "$cleanup_rc"
    ((state_rc == 0)) || { echo 'BLOCKED: could not list or stat the real store after the run'; return "$state_rc"; }
    if [[ "$before" != "$after" ]]; then
        echo 'FAILED: real store changed'
        return 1
    fi
    if ((rc == 0)); then echo 'Real store metadata unchanged'; fi
    return "$rc"
}
# Run both locked stages in a new session so losing their caller cannot unlock them.
supervised_run() {
    local lock_child= lock_signal= lock_status=0 status=0
    trap 'interrupt_locked TERM 143' TERM
    trap 'interrupt_locked INT 130' INT
    trap 'interrupt_locked HUP 129' HUP
    trap 'interrupt_locked TERM 131' QUIT
    python3 -I -c '
import os
import signal
import sys
os.setsid()
signal.signal(signal.SIGINT, signal.SIG_DFL)
signal.signal(signal.SIGQUIT, signal.SIG_DFL)
os.execv("/bin/bash", ["bash", sys.argv[1], "__supervise", *sys.argv[2:]])
' "$root/run.sh" "$artifacts" "$f" "$@" </dev/null &
    lock_child=$!
    [[ -z "$lock_signal" ]] || kill -s "$lock_signal" "$lock_child" 2>/dev/null || true
    while kill -0 "$lock_child" 2>/dev/null; do
        if [[ -f "$artifacts/$f.holding-lock" ]]; then
            trap - TERM INT HUP QUIT
            return 76
        fi
        sleep 0.1
    done
    wait "$lock_child" || status=$?
    trap - TERM INT HUP QUIT
    ((lock_status == 0)) || return "$lock_status"
    return "$status"
}
create_artifacts() {
    if ! read -r source_sha < source/SOURCE_SHA || [[ ! "$source_sha" =~ ^[0-9a-f]{40}$ ]]; then
        echo 'REFUSED: missing or invalid source/SOURCE_SHA' >&2
        return 1
    fi
    mkdir -p "$root/runs" || return 1
    artifacts="$(mktemp -d "$root/runs/$(date -u +%Y%m%dT%H%M%SZ)-$$.XXXXXX")" || return 1
    mkdir "$artifacts/logs" "$artifacts/results" || return 1
    printf 'Artifacts: %s\n' "$artifacts"
}

# Invalidate any old publication before touching the build. Publish only after both run files are ready.
build_isolated() {
    local xcodebuild_path= capture_toolchain=unknown
    check_product_paths || return $?
    verified_capture_toolchain || return $?
    rm -f -- "$products/.isolated-build-ready" || return 76
    # Xcode puts the SDK version in this filename. Only the current build's output can count.
    rm -f -- "$products"/NetMonitor-macOS_*.xctestrun || return 76
    locked_build_stage 120 xcrun swiftc source/scripts/mac-ui/mac-window-preflight.swift -o window-check || return $?
    locked_build_stage 1500 bash -c '
        xcodebuild_path=$1
        shift
        cd source && bash scripts/mac-ui/check-internal-space.sh && exec "$xcodebuild_path" "$@"
    ' _ "$xcodebuild_path" build-for-testing -project NetMonitor-2.0.xcodeproj -scheme NetMonitor-macOS \
        -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$root/dd" \
        CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
        -parallel-testing-enabled NO || return $?
    isolated || { echo 'REFUSED: this build could reach the real container'; return 76; }
    local raw
    shopt -s nullglob
    raw=("$products"/NetMonitor-macOS_*.xctestrun)
    shopt -u nullglob
    [[ ${#raw[@]} == 1 ]] || { echo 'Expected one generated Mac .xctestrun'; return 76; }
    run_file_tool "${raw[0]}" "$products/no-capture.xctestrun" NetMonitor-macOSUITests || return $?
    run_file_tool "${raw[0]}" "$products/no-capture-unit.xctestrun" NetMonitor-macOSTests || return $?
    run_file_tool --verify "$products/no-capture.xctestrun" NetMonitor-macOSUITests || return $?
    run_file_tool --verify "$products/no-capture-unit.xctestrun" NetMonitor-macOSTests || return $?
    ((lock_status == 0)) || return "$lock_status"
    printf '%s\n' "$capture_toolchain" > "$products/.isolated-build-ready"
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
        124|129|130|131|137|143) echo 'STOPPED' ;;
        *) return 1 ;;
    esac
}

case "${1:-}" in
__supervise)
    artifacts=$2 f=$3 stage=$4
    shift 4
    case "$stage" in
        build) locked build_isolated ;;
        test) locked guarded_run "$@" ;;
        *) exit 64 ;;
    esac
    exit $? ;;
build)
    create_artifacts || exit 1
    rc=0
    f=build
    supervised_run build > "$artifacts/build.log" 2>&1 || rc=$?
    tail -6 "$artifacts/build.log"
    ((rc == 0)) || exit "$rc"
    echo "BUILD OK $source_sha" ;;
test)
    shift
    [[ $# -gt 0 ]] || { echo 'Usage: run.sh test <Class/testMethod> ...' >&2; exit 64; }
    seen=' '
    for n in "$@"; do
        [[ "$n" =~ ^[a-zA-Z0-9_]+/[a-zA-Z0-9_]+$ ]] || { echo "Invalid test selector: $n" >&2; exit 64; }
        [[ "$seen" != *" $n "* ]] || { echo "Duplicate test selector: $n" >&2; exit 64; }
        seen+="$n "
    done
    create_artifacts || exit 1
    batch_rc=0
    for n in "$@"; do
        suite="${n%/*}"
        method="${n#*/}"
        for try in 1 2; do
            f="${n//\//-}-$try"; [[ ! -e "$artifacts/logs/$f.log" ]] || { echo "already there: $f"; exit 1; }
            supervised_run test 420 0 "$products/no-capture.xctestrun" "$*" \
                -destination 'platform=macOS,arch=arm64' \
                -parallel-testing-enabled NO -derivedDataPath "$root/dd" -resultBundlePath "$artifacts/results/$f.xcresult" \
                "-only-testing:NetMonitor-macOSUITests/$n" > "$artifacts/logs/$f.log" 2>&1
            rc=$?
            if ((rc == 64)); then tail -6 "$artifacts/logs/$f.log"; fi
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
            evidence=
            if LC_ALL=C grep -aqE "Screenshot '.+' skipped:" "$artifacts/logs/$f.log"; then
                evidence='EVIDENCE INCOMPLETE'
            fi
            printf '%s\ttry %s\texit %s\t%s\t%s\t%s\t%s\n' "$n" "$try" "$rc" "$verdict" "$(date +%H:%M:%S)" "$evidence" "$source_sha" |
                record_result || exit 1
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
        supervised_run test 1800 1 "$products/no-capture-unit.xctestrun" '' \
            -destination 'platform=macOS,arch=arm64' \
            -parallel-testing-enabled NO -derivedDataPath "$root/dd" -resultBundlePath "$artifacts/results/$f.xcresult" \
            > "$artifacts/logs/$f.log" 2>&1
        rc=$?
        if ((rc == 0)); then
            bash "$root/check-test-log.sh" "$artifacts/logs/$f.log" >> "$artifacts/logs/$f.log" 2>&1 || rc=$?
        fi
        tail -6 "$artifacts/logs/$f.log"
        ran=FAILED
        if ((rc == 0)); then ran=PASSED; fi
        verdict="$(guard_verdict "$rc")" || verdict="$ran"
        printf 'Unit suite\ttry %s\texit %s\t%s\t%s\t%s\n' "$try" "$rc" "$verdict" "$artifacts/logs/$f.log" "$source_sha" | record_result || exit 1
        [[ $rc == 78 && $try == 1 ]] || exit "$rc"
    done ;;
*) echo 'Usage: run.sh build | test <Class/testMethod> ... | unit' >&2; exit 64 ;;
esac
