#!/bin/bash
# Runs one UI test command while the screen is unlocked and no window is in the way.
#   swiftc scripts/mac-ui/mac-window-preflight.swift -o <out>
#   NM_MAC_WINDOW_GUARD=<out> NM_MAC_UI_APP=<built app> \
#     bash scripts/mac-ui/with-unlocked-console.sh xcodebuild test-without-building ...
# NM_MAC_WINDOW_GUARD: the built window check. Without it only the screen lock and login prompts are checked.
# NM_MAC_UI_APP: full path of the built .app the test launches. The wrapper opens it first, because a UI test closes its
# app when it ends and the check needs the app's window to see what is on top of it.
# NM_MAC_HOSTED_UNIT=1: the command is a hosted unit suite. XCTest opens its app, so the wrapper doesn't, and the
# whole screen below the menu bar is judged. Refuses to run without the window check, or unless exactly one display
# is active.
# Before the command starts, a window over the app gets 120 s to go away. Once it runs, only a notification
# banner does; any other window stops the command. The check runs about every 2 s, so a click can still land on a
# new window between two checks: this lowers that risk, it does not remove it. Any Notification Center window over
# the app counts as a banner: over SSH on mini-pro-2 its title cannot be read, and it is as big as the screen
# wherever the notification is (#796). So a notification that stays until someone dismisses it blocks every run
# after 120 s, and the log names Notification Center.
# Exits with the command's status, or: 64 no app given or a hosted unit suite without the window check, 73 low disk
# space, 74 screen locked, 75 authentication prompt, 76 window list unavailable or a hosted unit suite without
# exactly one display, 77 the app opened no window, 79 a window was in the way, 78 the command ended by itself but
# the screen was not clear all the time, 129, 130 or 143 the wrapper itself was stopped. The last line then says
# NOT RUN, STOPPED or NOT COUNTED: report the test as blocked, not as passed or failed. Run a NOT COUNTED test
# again once.
# `timeout -k` can kill this wrapper before it has stopped the command, which then runs on unguarded.
set -euo pipefail

not_run() {
    echo 'NOT RUN: the command was not started'
    exit "$1"
}
bash "$(dirname "$0")/check-internal-space.sh" || not_run $?

console_open() {
    local state
    state="$(ioreg -n Root -d1 -a | plutil -p -)" || return 1
    [[ "$state" != *'"CGSSessionScreenIsLocked" => true'* &&
       "$state" == *'"kCGSSessionOnConsoleKey" => true'* ]]
}

guard() {
    console_open || { echo 'BLOCKED: console locked or absent'; return 74; }
    local front metadata rc=0
    front="$(lsappinfo info -only bundleID "$(lsappinfo front)" 2>/dev/null || true)"
    case "$front" in
        *coreautha*|*CoreAuthUI*|*SecurityAgent*|*com.apple.installer*)
            echo 'BLOCKED: authorization prompt or Installer foreground'
            return 75 ;;
    esac
    if [[ -n "${NM_MAC_WINDOW_GUARD:-}" ]]; then
        metadata="$("$NM_MAC_WINDOW_GUARD" "$@")" || rc=$?
        if ((rc)); then
            printf '%s\n' "$metadata"
            return "$rc"
        fi
        printf '%s\n' "$metadata" | grep -E '^Allowed (small system menu-bar window|ordinary app window):' || true
    fi
}

test_pid=
interrupted=
running() { [[ -n "$test_pid" ]] && kill -0 "$test_pid" 2>/dev/null; }
# may_wait STATUS: before the command starts any window may go away by itself, after that only a banner.
may_wait() { (($1 == 78)) || { (($1 == 79)) && [[ -z "$test_pid" ]]; }; }
# wait_for_clear_window [OPTION...]: the options go to the window check.
wait_for_clear_window() {
    local deadline windows status=0
    guard "$@" || status=$?
    may_wait "$status" || return "$status"
    [[ -z "$test_pid" ]] || interrupted=1
    printf 'PAUSE: overlapping window at %s; waiting up to 120 s\n' "$(date)"
    deadline=$((SECONDS + 120))
    while ((SECONDS < deadline)); do
        sleep 2
        [[ -z "$test_pid" ]] || running || return 0
        status=0
        windows="$(guard "$@")" || status=$?
        may_wait "$status" || break
    done
    # Only the last list, not one every 2 s.
    printf '%s\n' "$windows"
    if ((status == 0)); then
        printf 'Overlap cleared at %s\n' "$(date)"
    elif may_wait "$status"; then
        printf 'BLOCKED: higher-layer overlap persisted for 120 s at %s\n' "$(date)"
        status=79
    fi
    return "$status"
}

# Opens the app under test unless it already has a window on screen. It opens on Wi-Fi Heatmap, because the dashboard
# asks for the public IP address and pings public hosts (#1083).
open_app() {
    local attempt rc
    for attempt in {0..15}; do
        rc=0
        "$NM_MAC_WINDOW_GUARD" > /dev/null || rc=$?
        ((rc == 77)) || return 0
        ((attempt > 0)) || open -g -a "$NM_MAC_UI_APP" --args --uitesting --seed-heatmap-survey --uitest-insight=unavailable || true
        sleep 1
    done
    echo 'BLOCKED: the app under test opened no window'
    return 77
}

# Run only one XCTest method per invocation. The next case cannot start
# while this wrapper checks or waits for an overlapping window.
if [[ -n "${NM_MAC_WINDOW_GUARD:-}" ]]; then
    [[ "${NM_MAC_UI_APP:-}" == /* && -d "$NM_MAC_UI_APP" ]] ||
        { echo 'BLOCKED: NM_MAC_UI_APP is not the full path of a built app'; not_run 64; }
    printf 'App under test: %s\n' "$NM_MAC_UI_APP"
    wait_for_clear_window --prelaunch || not_run $?
    [[ "${NM_MAC_HOSTED_UNIT:-}" == 1 ]] || open_app || not_run $?
else
    [[ "${NM_MAC_HOSTED_UNIT:-}" != 1 ]] || { echo 'BLOCKED: a hosted unit run needs NM_MAC_WINDOW_GUARD'; not_run 64; }
    echo 'WARNING: NM_MAC_WINDOW_GUARD is not set; overlapping windows are not checked'
fi
wait_for_clear_window || not_run $?
printf 'Unlocked console on %s at %s\n' "$(hostname)" "$(date)"
# Asks the command's process group to stop, 8 s for each signal, then kills whatever is left of it.
stop_test() {
    local signal
    test_pid="${test_pid:-$(jobs -p)}" # the signal can come before the line that sets it
    for signal in INT TERM; do
        kill "-$signal" -- "-$test_pid" 2>/dev/null || true
        for _ in {1..8}; do
            kill -0 -- "-$test_pid" 2>/dev/null || break 2
            sleep 1
        done
    done
    kill -KILL -- "-$test_pid" 2>/dev/null || true
    wait "$test_pid" 2>/dev/null || true
    # A closed terminal can no longer show this.
    echo 'STOPPED: the command was running' || true
}
trap 'stop_test; exit 129' HUP
trap 'stop_test; exit 130' INT
trap 'stop_test; exit 143' TERM
# Its own process group, so that stopping it also stops its children, even those that outlive it. A closing
# terminal then signals only the wrapper, so HUP is trapped above, and reading from the terminal would suspend
# the command, so it reads /dev/null.
set -m
"$@" < /dev/null &
test_pid=$!
set +m
while running; do
    code=0
    wait_for_clear_window --prelaunch --xcodebuild-active || code=$?
    if ((code)) && running; then
        stop_test
        exit "$code"
    fi
    ((code == 0)) || interrupted=1
    sleep 2
done
code=0
wait "$test_pid" || code=$?
if [[ -n "$interrupted" ]]; then
    printf 'NOT COUNTED: the screen was not clear during the command, which exited with %s\n' "$code"
    exit 78
fi
exit "$code"
