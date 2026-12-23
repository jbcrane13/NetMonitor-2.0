#!/bin/bash
# Checks the Mac UI window guard against real windows: small plain ones in the bottom-left corner of
# this Mac's screen, for about 3 minutes. Needs an unlocked screen, with NetMonitor not running. Don't
# run it on a Mac that is running UI tests: its windows would be on that screen too.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$work"' EXIT
export NM_MAC_UI_BUNDLE_ID=com.netmonitor.window-guard-test
export NM_MAC_WINDOW_GUARD="$work/check-windows"

cat > "$work/window.swift" <<'SWIFT'
import AppKit
let numbers = CommandLine.arguments.dropFirst().compactMap { Double($0) }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let frame = NSRect(x: numbers[0], y: numbers[1], width: 200, height: 120)
let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
window.level = NSWindow.Level(rawValue: Int(numbers[2]))
window.ignoresMouseEvents = true
window.orderFrontRegardless()
app.run()
SWIFT
swiftc "$here/mac-window-preflight.swift" -o "$NM_MAC_WINDOW_GUARD"
swiftc "$work/window.swift" -o "$work/window"

# show NAME BUNDLE_ID X Y LAYER: opens a window owned by an app called NAME; its pid is in $shown.
show() {
    local contents="$work/$1.app/Contents"
    mkdir -p "$contents/MacOS"
    cp "$work/window" "$contents/MacOS/$1"
    plutil -create xml1 "$contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "$2" "$contents/Info.plist"
    plutil -insert CFBundleExecutable -string "$1" "$contents/Info.plist"
    plutil -insert CFBundleName -string "$1" "$contents/Info.plist"
    "$contents/MacOS/$1" "$3" "$4" "$5" 2>/dev/null &
    shown=$!
    sleep 2
}
hide() {
    kill "$1"
    wait "$1" 2>/dev/null || true
    sleep 1
}
# check NAME COMMAND...: COMMAND must succeed. Use it for every check: under macOS's bash 3.2, set -e
# ignores a failing [[ ]] or (( )).
failures=0
check() {
    local name="$1"
    shift
    if "$@"; then
        echo "ok: $name"
    else
        echo "FAILED: $name ($*)"
        [[ ! -f "$work/log" ]] || sed 's/^/    /' "$work/log"
        failures=$((failures + 1))
    fi
}
lacks() { ! grep -q "$1" "$2"; }
stopped() { ! kill -0 "$1" 2>/dev/null; }
# look [NAME=VALUE...]: runs the window check alone. run COMMAND...: runs COMMAND under the wrapper.
# Both set $status and $work/log.
look() {
    status=0
    env "$@" "$NM_MAC_WINDOW_GUARD" > "$work/log" || status=$?
}
run() {
    status=0
    bash "$here/with-unlocked-console.sh" "$@" > "$work/log" 2>&1 || status=$?
}

look
check 'no app window yet: exit 77' test "$status" = 77

show AppUnderTest "$NM_MAC_UI_BUNDLE_ID" 40 120 0
look
check 'the configured app is recognised' test "$status" = 0
look -u NM_MAC_UI_BUNDLE_ID
check 'unset app setting: NetMonitor' grep -q 'window of com.netmonitor.NetMonitor yet' "$work/log"
look NM_MAC_UI_BUNDLE_ID=
check 'empty app setting: NetMonitor' grep -q 'window of com.netmonitor.NetMonitor yet' "$work/log"

show OrdinaryApp com.netmonitor.window-guard-test.ordinary 60 140 0
ordinary=$shown
show FarAlert com.netmonitor.window-guard-test.far 700 120 8
far=$shown
look
check 'the ordinary window is on screen' grep -q 'Allowed ordinary app window: OrdinaryApp' "$work/log"
check 'the distant alert is on screen' grep -q 'Nonblocking window: FarAlert' "$work/log"
run touch "$work/ran-clear"
check 'neither stops a run' test "$status" = 0
check 'the command ran' test -e "$work/ran-clear"
check 'without a pause' lacks PAUSE "$work/log"
check 'and without a warning' lacks WARNING "$work/log"
hide "$ordinary"
hide "$far"

show Alert com.netmonitor.window-guard-test.alert 60 140 8
alert=$shown
(sleep 15; kill "$alert") &
run touch "$work/ran-after-pause"
check 'an overlapping alert pauses the run' grep -q PAUSE "$work/log"
check 'the run continues once it clears' grep -q 'Overlap cleared' "$work/log"
check 'and succeeds' test "$status" = 0
check 'and the command ran' test -e "$work/ran-after-pause"

show coreautha com.netmonitor.window-guard-test.auth 700 120 0
auth=$shown
started=$SECONDS
run touch "$work/ran-auth"
check 'an authentication window stops the run: exit 75' test "$status" = 75
check 'at once' test $((SECONDS - started)) -lt 10
check 'and the command did not run' test ! -e "$work/ran-auth"
hide "$auth"

guard_path=$NM_MAC_WINDOW_GUARD
unset NM_MAC_WINDOW_GUARD
run true
export NM_MAC_WINDOW_GUARD=$guard_path
check 'a run without the window check says so' grep -q 'WARNING: NM_MAC_WINDOW_GUARD is not set' "$work/log"
app_id=$NM_MAC_UI_BUNDLE_ID
NM_MAC_UI_BUNDLE_ID=com.netmonitor.window-guard-test.wrong
run sleep 3
NM_MAC_UI_BUNDLE_ID=$app_id
check 'a run that never saw its app says so' grep -q 'WARNING: no window of the app under test' "$work/log"

# One alert that stays: it must stop a test that is already running and keep a new one from starting.
bash "$here/with-unlocked-console.sh" bash -c "echo \$\$ > '$work/test.pid'; exec sleep 300" > "$work/running.log" 2>&1 &
running=$!
for _ in {1..30}; do
    [[ ! -s "$work/test.pid" ]] || break
    sleep 1
done
check 'the long test is running' kill -0 "$(cat "$work/test.pid")"
show Alert com.netmonitor.window-guard-test.alert 60 140 8
started=$SECONDS
(sleep 60; kill -0 "$(cat "$work/test.pid")" && touch "$work/alive-after-60") &
run touch "$work/ran-blocked"
check 'an alert that stays keeps the next test from starting: exit 79' test "$status" = 79
check 'after 120 s' test $((SECONDS - started)) -ge 119
check 'and the command did not run' test ! -e "$work/ran-blocked"
status=0
wait "$running" || status=$?
cp "$work/running.log" "$work/log"
check 'the running test is still going 60 s into the overlap' test -e "$work/alive-after-60"
check 'an alert that stays stops the running test: exit 79' test "$status" = 79
check 'and its process is gone' stopped "$(cat "$work/test.pid")"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo 'All window guard checks passed'
