#!/bin/bash
# Runs one flow of this folder, with the lock all projects share on mini-pro-2, a time limit and the window guard:
#   scripts/ax/run.sh <flow>.sh <isolated test build .app> <out-dir> [mode]
# It takes that lock itself. Don't put the same lock in front of it: it would wait for its own caller. On mini-pro-1,
# where it runs only as the fallback in AGENTS.md, do put that Mac's own lock in front:
#   lockf -t 7200 /tmp/nm-mini1-test.lock scripts/ax/run.sh ...
# Exit: the flow's own status, 64 wrong arguments or build, 72 the app did not close, 75 no lock within 2 h, 124
# stopped after 20 minutes, 137 the guard hung then and was killed, or the guard's codes
# (scripts/mac-ui/with-unlocked-console.sh; its 75 is a login prompt, and the log says BLOCKED). 72, 75, 137 and a
# last line that says NOT RUN, STOPPED or NOT COUNTED mean blocked, not failed.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
[[ $# -ge 3 && -f "$here/$1" && -d "$2" ]] || { echo "usage: run.sh <flow>.sh <isolated test build .app> <out-dir> [mode]"; exit 64; }
flow="$here/$1"
export out="$3"
app="$(cd "$2" && pwd -P)" # ps shows the real path, so close_app needs it too
shift 3
# The guard opens the app with its saved data, so the installed app's bundle ID must never get this far.
id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")"
[[ "$id" == com.netmonitor.NetMonitor.xcuitest ]] || { echo "NOT RUN: $id is not the isolated test build (#1053)"; exit 64; }
mkdir -p "$out"
xcrun swiftc "$here/../mac-ui/mac-window-preflight.swift" -o "$out/window-check"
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
# The guard opens the app to see what covers it. The flow starts its own copy and axdrive refuses a second one, so the
# guard's copy is closed first. A run the guard blocks leaves its copy open, so it is closed again at the end.
run_flow() {
    local rc=0
    rm -f "$out/flow.pid"
    # The guard needs up to 16 s to stop the flow. One that hangs is killed after 60 s, so that it can't keep the lock.
    timeout -k 60 1200 bash "$guard" bash -c 'echo $$ > "$out/flow.pid"; close_app || exit 72; exec "$@"' run "$@" || rc=$?
    # A killed guard has not stopped the flow, which has its own process group.
    ((rc != 137)) || kill -KILL -- "-$(cat "$out/flow.pid")" 2>/dev/null
    close_app || rc=72
    return "$rc"
}
export -f close_app run_flow
exec lockf -k -t 7200 /tmp/nm-node-test.lock bash -c 'run_flow "$@"' run "$flow" "$app" "$out" "$@"
