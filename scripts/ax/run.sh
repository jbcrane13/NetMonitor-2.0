#!/bin/bash
# Runs one flow of this folder, with the lock all projects share on mini-pro-2, a time limit and the window guard:
#   scripts/ax/run.sh <flow>.sh <isolated test build .app> <out-dir> [mode]
# It takes the lock itself. Don't put lockf in front of it: it would wait for its own caller.
# Exit: the flow's own status, 64 wrong arguments or build, 75 no lock within 2 h, 124 stopped after 20 minutes, or
# the guard's codes (scripts/mac-ui/with-unlocked-console.sh). A last line that says NOT RUN, STOPPED or NOT COUNTED
# means blocked, not failed.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
[[ $# -ge 3 && -f "$here/$1" && -d "$2" ]] || { echo "usage: run.sh <flow>.sh <isolated test build .app> <out-dir> [mode]"; exit 64; }
flow="$here/$1" out="$3"
app="$(cd "$2" && pwd)"
shift 3
# The guard opens the app with its saved data, so the installed app's bundle ID must never get this far.
id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")"
[[ "$id" == com.netmonitor.NetMonitor.xcuitest ]] || { echo "NOT RUN: $id is not the isolated test build (#1053)"; exit 64; }
mkdir -p "$out"
xcrun swiftc "$here/../mac-ui/mac-window-preflight.swift" -o "$out/window-check"
export NM_MAC_UI_APP="$app" NM_MAC_WINDOW_GUARD="$out/window-check" guard="$here/../mac-ui/with-unlocked-console.sh"

# Closes the copies that run from this build, and no other NetMonitor.
close_app() {
    local pid
    for pid in $(pgrep -x NetMonitor-macOS); do
        [[ "$(ps -p "$pid" -o comm=)" == "$NM_MAC_UI_APP/Contents/MacOS/NetMonitor-macOS" ]] || continue
        kill "$pid"
        for _ in {1..20}; do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    done
}
# The guard opens the app to see what covers it. The flow starts its own copy and axdrive refuses a second one, so the
# guard's copy is closed first. A run the guard blocks leaves its copy open, so it is closed again at the end.
run_flow() {
    local rc=0
    timeout 1200 bash "$guard" bash -c 'close_app; exec "$@"' run "$@" || rc=$?
    close_app
    return "$rc"
}
export -f close_app run_flow
exec lockf -k -t 7200 /tmp/nm-node-test.lock bash -c 'run_flow "$@"' run "$flow" "$app" "$out" "$@"
