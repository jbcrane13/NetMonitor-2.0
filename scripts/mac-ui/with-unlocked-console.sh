#!/bin/bash
set -euo pipefail
bash "$(dirname "$0")/check-internal-space.sh"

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
        metadata="$("$NM_MAC_WINDOW_GUARD" --prelaunch "$@")" || rc=$?
        if ((rc)); then
            printf '%s\n' "$metadata"
            return "$rc"
        fi
        printf '%s\n' "$metadata" | grep -E '^Allowed (small system menu-bar window|ordinary app window):' || true
    fi
}

wait_for_clear_window() {
    local deadline now remaining status=0
    guard "$@" || status=$?
    ((status == 79)) || return "$status"
    deadline=$((SECONDS + 120))
    while :; do
        now=$SECONDS
        if ((now >= deadline)); then
            printf 'BLOCKED: higher-layer overlap persisted for 120 s at %s\n' "$(date)"
            return 79
        fi
        remaining=$((deadline - now))
        printf 'PAUSE: overlapping window at %s; %s s until overlap cutoff\n' "$(date)" "$remaining"
        sleep "$((remaining < 10 ? remaining : 10))"
        status=0
        if [[ "${1:-}" == --xcodebuild-active ]] && ! kill -0 "$test_pid" 2>/dev/null; then
            set --
        fi
        guard "$@" || status=$?
        if ((status == 0)); then
            printf 'Overlap cleared at %s\n' "$(date)"
            return 0
        fi
        ((status == 79)) || return "$status"
    done
}

# Run only one XCTest method per invocation. The next case cannot start
# while this wrapper checks or waits for an overlapping window.
wait_for_clear_window
printf 'Unlocked console on %s at %s\n' "$(hostname)" "$(date)"
"$@" &
test_pid=$!
stop_test() {
    kill -INT "$test_pid" 2>/dev/null || true
    for attempt in {1..8}; do
        kill -0 "$test_pid" 2>/dev/null || break
        sleep 1
    done
    kill -TERM "$test_pid" 2>/dev/null || true
    wait "$test_pid" 2>/dev/null || true
}
trap 'stop_test; exit 130' INT
trap 'stop_test; exit 143' TERM
while kill -0 "$test_pid" 2>/dev/null; do
    code=0
    wait_for_clear_window --xcodebuild-active || code=$?
    if ((code)); then
        stop_test
        exit "$code"
    fi
    sleep 2
done
wait "$test_pid"
