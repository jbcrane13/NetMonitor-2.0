#!/bin/bash
# Runs one UI test command while the screen is unlocked and no window is in the way.
#   swiftc scripts/mac-ui/mac-window-preflight.swift -o <out>
#   NM_MAC_WINDOW_GUARD=<out> NM_MAC_UI_APP=<built app> \
#     bash scripts/mac-ui/with-unlocked-console.sh xcodebuild test-without-building ...
# NM_MAC_WINDOW_GUARD: the built window check. Without it only the screen lock and login prompts are checked.
# NM_MAC_UI_APP: full path of the built .app the test launches. The wrapper opens it first, because a UI test closes its
# app when it ends and the check needs the app's window to see what is on top of it.
# Exits with the command's status, or, when it blocked the command: 64 no app given, 73 low disk space,
# 74 screen locked, 75 authentication prompt, 76 window list unavailable, 77 the app opened no window,
# 79 a window overlapped the app for 120 s. The last line then says NOT RUN or STOPPED: report that as
# blocked, not as a test failure.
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
running() { [[ -n "$test_pid" ]] && kill -0 "$test_pid" 2>/dev/null; }
# wait_for_clear_window [OPTION...]: the options go to the window check.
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
        # A test that ended during the wait keeps its own result.
        [[ -z "$test_pid" ]] || running || return 0
        guard "$@" || status=$?
        if ((status == 0)); then
            printf 'Overlap cleared at %s\n' "$(date)"
            return 0
        fi
        ((status == 79)) || return "$status"
    done
}

# Opens the app under test unless it already has a window on screen.
open_app() {
    local attempt rc
    for attempt in {0..15}; do
        rc=0
        "$NM_MAC_WINDOW_GUARD" > /dev/null || rc=$?
        ((rc == 77)) || return 0
        ((attempt > 0)) || open -g -a "$NM_MAC_UI_APP" --args --uitesting || true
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
    open_app || not_run $?
else
    echo 'WARNING: NM_MAC_WINDOW_GUARD is not set; overlapping windows are not checked'
fi
wait_for_clear_window || not_run $?
printf 'Unlocked console on %s at %s\n' "$(hostname)" "$(date)"
# The command gets its own session. Everything it starts stays in that session, even in another process
# group or after its parent has exited, so stopping it can find them all.
python3 -c '
import os, signal, sys
for name in (signal.SIGINT, signal.SIGPIPE, signal.SIGXFSZ):
    signal.signal(name, signal.SIG_DFL)
os.setsid()
os.execvp(sys.argv[1], sys.argv[1:])' "$@" &
test_pid=$!
# Kills everything in the session, looking again until three looks in a row find nothing, for up to 10 s.
# One empty look isn't enough: a process can start a child and exit while the list is being read.
kill_session() {
    python3 -c '
import ctypes, os, signal, sys, time
session = int(sys.argv[1])
system = ctypes.CDLL(None)
def in_session(pid):
    try:
        return pid > 0 and os.getsid(pid) == session
    except OSError:
        return False
deadline = time.monotonic() + 10
empty = 0
while empty < 3 and time.monotonic() < deadline:
    pids = (ctypes.c_int * (system.proc_listallpids(None, 0) + 1000))()
    count = system.proc_listallpids(pids, ctypes.sizeof(pids))
    found = [pid for pid in pids[:max(count, 0)] if in_session(pid)]
    for pid in found:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    empty = 0 if found or count <= 0 else empty + 1
    time.sleep(0.05)
sys.exit(empty < 3)' "$1"
}
# Asks the command to stop, 8 s for each signal, then kills whatever is left of it and what it started.
stop_test() {
    local signal deadline
    for signal in INT TERM; do
        kill "-$signal" "$test_pid" 2>/dev/null || true
        deadline=$((SECONDS + 8))
        while ((SECONDS < deadline)); do
            kill -0 "$test_pid" 2>/dev/null || break 2
            sleep 1
        done
    done
    if ! kill_session "$test_pid"; then
        echo 'WARNING: could not confirm that everything the command started has stopped'
        kill -KILL "$test_pid" 2>/dev/null || true
    fi
    wait "$test_pid" 2>/dev/null || true
}
trap 'stop_test; exit 130' INT
trap 'stop_test; exit 143' TERM
while running; do
    code=0
    wait_for_clear_window --prelaunch --xcodebuild-active || code=$?
    if ((code)) && running; then
        stop_test
        echo 'STOPPED: the command was running'
        exit "$code"
    fi
    sleep 2
done
wait "$test_pid"
