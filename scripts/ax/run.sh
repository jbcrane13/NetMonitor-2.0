#!/bin/bash
# Runs one flow of this folder, with the lock all projects share on mini-pro-2, a time limit and the window guard:
#   scripts/ax/run.sh <flow>.sh <isolated test build .app> <out-dir> [mode]
# It takes that lock itself. Don't put a lockf in front of it: with the same lock it would wait for its own caller, and
# any other lock is let go as soon as the terminal closes, while the flow is still stopping. On mini-pro-1, where it
# runs only as the fallback in AGENTS.md, name that Mac's own lock too, and it holds both until the flow is gone:
#   NM_HOST_LOCK=/tmp/nm-mini1-test.lock scripts/ax/run.sh ...
# Leave that out under a wrapper that already holds that lock. kill -9 leaves the flow running.
# PASS as the last line means that the flow, the guard and the cleanup all succeeded.
# Exit: the flow's own status, 64 wrong arguments or build, 72 the app or the flow did not stop or could not be tracked or driven,
# or its tracking folder could not be removed,
# 75 no lock within 2 h, 124 stopped after 20 minutes, 129, 130 or 143 run.sh was told to stop, 137 the guard hung and
# was killed, or the guard's codes (scripts/mac-ui/with-unlocked-console.sh; its 75 is a login prompt, and the log says
# BLOCKED). 72, 75, 137 and a last line that says NOT RUN, STOPPED or NOT COUNTED mean blocked, not failed.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
[[ $# -ge 3 && -f "$here/$1" && -d "$2" ]] || { echo "usage: run.sh <flow>.sh <isolated test build .app> <out-dir> [mode]"; exit 64; }
flow="$here/$1"
export out="$3"
app="$(cd "$2" && pwd -P)" # ps shows the real path, so close_app needs it too
shift 3
# The guard opens the app with its saved data, so the installed app's bundle ID must never get this far.
id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)" || id='a build without a bundle ID'
[[ "$id" == com.netmonitor.NetMonitor.xcuitest ]] || { echo "NOT RUN: $id is not the isolated test build (#1053)"; exit 64; }
mkdir -p "$out"
timeout -k 10 300 xcrun swiftc "$here/../mac-ui/mac-window-preflight.swift" -o "$out/window-check" ||
    { echo 'NOT RUN: the window check did not build'; exit 64; }
# Give each flow the dashboard fixtures for its public IP lookup and automatic pings (#1153).
export UITEST_FAKE_ISP=1 UITEST_FAKE_PING=1
export NM_MAC_UI_APP="$app" NM_MAC_WINDOW_GUARD="$out/window-check" guard="$here/../mac-ui/with-unlocked-console.sh"

# Closes the copies that run from this build, and no other NetMonitor. Fails if one is still there after a kill.
close_app() {
    local pid signal
    for pid in $(pgrep -x NetMonitor-macOS); do
        [[ "$(ps -p "$pid" -o comm=)" == "$NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ]] || continue
        for signal in TERM KILL; do
            kill "-$signal" "$pid" 2>/dev/null
            for _ in {1..20}; do kill -0 "$pid" 2>/dev/null || continue 3; sleep 0.5; done
        done
        echo "NOT COUNTED: the app (process $pid) did not close"
        return 1
    done
}
# Stops what is left of the flow. The guard has normally done that, but one that was killed has not, and the flow has its
# own process group. It gets 10 s before the kill, because some flows put back a setting they changed.
stop_flow() {
    local group signal
    rm -f "$track/go" # first, so that a flow that hasn't recorded itself yet doesn't start
    group="$(cat "$track/group" 2>/dev/null)" && [[ -n "$group" ]] || return 0
    for signal in TERM KILL; do
        kill "-$signal" -- "-$group" 2>/dev/null || return 0
        for _ in {1..20}; do kill -0 -- "-$group" 2>/dev/null || return 0; sleep 0.5; done
    done
    echo "NOT COUNTED: the flow (process group $group) did not stop"
    return 1
}
# Told to stop, this shell passes that on to the job it runs and waits for it, so that the lock goes last.
stopped=0
pass_on() {
    trap '' HUP INT TERM
    stopped=$1
    kill -TERM $(jobs -p) 2>/dev/null || true
}
trap 'pass_on 129' HUP
trap 'pass_on 130' INT
trap 'pass_on 143' TERM
run_job() {
    local rc
    ((stopped == 0)) || return "$stopped"
    set -m # its own process group, and it can still be interrupted
    "$@" &
    set +m
    ((stopped == 0)) || kill -TERM "$!" 2>/dev/null || true # the signal came just before the job did
    while :; do
        rc=0
        wait "$!" || rc=$? # a signal ends the wait early
        kill -0 "$!" 2>/dev/null || return "$rc"
    done
}
# take_lock <descriptor> <file>. This shell holds the lock itself: `lockf <file> <command>` lets go of it when it is
# told to stop, while the command runs on.
take_lock() {
    while :; do
        eval "exec $1>> \"\$2\"" || return
        run_job lockf -s -t 7200 "$1" || return
        # lockf without -k deletes the file when its command ends, and a lock on a deleted file keeps nobody out.
        [[ "$(stat -f %i "$2" 2>/dev/null)" != "$(stat -f %i <&"$1")" ]] || return 0
    done
}
# The guard opens the app to see what covers it. The flow starts its own copy and axdrive refuses a second one, so the
# guard's copy is closed first. A run the guard blocks leaves its copy open, so it is closed again at the end.
run_flow() {
    local rc=0
    track="$(mktemp -d "${TMPDIR:-/tmp}/netmonitor-ax.XXXXXX")" || { echo 'NOT RUN: no way to track the flow'; return 72; }
    : > "$track/go" || { rm -rf -- "$track"; echo 'NOT RUN: no way to track the flow'; return 72; }
    export track AX_CAPTURE_TMP="$track"
    # The guard needs up to 16 s to stop the flow. One that hangs is killed after 60 s, so that it can't keep the lock.
    # `timeout` has the locks too, in case this shell is killed. The flow doesn't: what it leaves behind would keep them.
    run_job timeout -k 60 1200 bash -c 'exec 8>&- 9>&-; exec bash "$@"' guard "$guard" bash -c '
        echo $$ > "$track/group" && [[ -e "$track/go" ]] || { echo "NOT RUN: the run is over, or no way to track the flow"; exit 72; }
        close_app || exit 72
        exec "$@"' run "$@" || rc=$?
    stop_flow || rc=72
    close_app || rc=72
    rm -rf -- "$track" || {
        echo "NOT COUNTED: could not remove the flow tracking directory $track"
        ((rc != 0)) || rc=72
    }
    return "$rc"
}
export -f close_app

rc=0
[[ -z "${NM_HOST_LOCK:-}" ]] || take_lock 8 "$NM_HOST_LOCK" || rc=$?
((rc != 0)) || take_lock 9 /tmp/nm-node-test.lock || rc=$?
if ((rc == 0)); then
    run_flow "$flow" "$app" "$out" "$@" || rc=$?
elif ((stopped == 0)); then
    echo "NOT RUN: no lock (lockf exit $rc)"
fi
((stopped == 0)) || { echo 'STOPPED: run.sh was told to stop'; rc=$stopped; }
((rc != 0)) || echo PASS
exit "$rc"
