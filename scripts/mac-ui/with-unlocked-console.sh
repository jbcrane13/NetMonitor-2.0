#!/bin/bash
# Runs one UI test command while the screen is unlocked and no window is in the way.
#   swiftc scripts/mac-ui/mac-window-preflight.swift -o <out>
#   NM_MAC_WINDOW_GUARD=<out> bash scripts/mac-ui/with-unlocked-console.sh xcodebuild test-without-building ...
# NM_MAC_WINDOW_GUARD: the built window check. Without it only the screen lock and login prompts are checked.
# NM_MAC_UI_BUNDLE_ID: the app under test (default: com.netmonitor.NetMonitor, what this repo builds).
# Exits with the command's status, or 73 low disk space, 74 screen locked, 75 authentication prompt,
# 76 window list unavailable, 79 a window overlapped the app under test for 120 s.
set -euo pipefail
bash "$(dirname "$0")/check-internal-space.sh"

console_open() {
    local state
    state="$(ioreg -n Root -d1 -a | plutil -p -)" || return 1
    [[ "$state" != *'"CGSSessionScreenIsLocked" => true'* &&
       "$state" == *'"kCGSSessionOnConsoleKey" => true'* ]]
}

app_seen=0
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
        [[ "$metadata" != *'App under test window:'* ]] || app_seen=1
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
[[ -n "${NM_MAC_WINDOW_GUARD:-}" ]] || echo 'WARNING: NM_MAC_WINDOW_GUARD is not set; overlapping windows are not checked'
app_under_test="${NM_MAC_UI_BUNDLE_ID:-com.netmonitor.NetMonitor (default)}"
printf 'App under test: %s\n' "$app_under_test"
wait_for_clear_window
printf 'Unlocked console on %s at %s\n' "$(hostname)" "$(date)"
"$@" &
test_pid=$!
stop_test() {
    kill -INT "$test_pid" 2>/dev/null || true
    for _ in {1..8}; do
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
if [[ -n "${NM_MAC_WINDOW_GUARD:-}" ]] && ((app_seen == 0)); then
    echo "WARNING: no window of the app under test was seen, so overlaps were not checked: $app_under_test"
fi
wait "$test_pid"
