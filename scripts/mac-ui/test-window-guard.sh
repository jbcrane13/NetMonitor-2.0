#!/bin/bash
# Checks the Mac UI window guard against real windows: small plain ones in the bottom-left corner of
# this Mac's screen, for about 3 minutes. Needs an unlocked screen. Don't run it on a Mac that is
# running UI tests: its windows would be on that screen too.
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
# expect NAME STATUS LOG: compares the wrapper's exit status in $status, and shows the log on a mismatch.
failures=0
expect() {
    if [[ "$status" == "$2" ]]; then
        echo "ok: $1"
    else
        echo "FAILED: $1 (exit $status, expected $2)"
        sed 's/^/    /' "$3"
        failures=$((failures + 1))
    fi
}
# run LOG COMMAND...: runs COMMAND under the wrapper and sets $status.
run() {
    local log="$1"
    shift
    status=0
    bash "$here/with-unlocked-console.sh" "$@" > "$log" 2>&1 || status=$?
}
has() { grep -q "$2" "$1" || { echo "missing '$2' in:"; cat "$1"; return 1; }; }

status=0
"$NM_MAC_WINDOW_GUARD" > "$work/log" || status=$?
expect 'no app window yet is reported' 77 "$work/log"

show AppUnderTest "$NM_MAC_UI_BUNDLE_ID" 40 120 0
status=0
"$NM_MAC_WINDOW_GUARD" > "$work/log" || status=$?
expect 'the configured app is recognised' 0 "$work/log"
status=0
env -u NM_MAC_UI_BUNDLE_ID "$NM_MAC_WINDOW_GUARD" > "$work/log" || status=$?
expect 'the default app is NetMonitor, not this one' 77 "$work/log"

show OrdinaryApp com.netmonitor.window-guard-test.ordinary 60 140 0
ordinary=$shown
show FarAlert com.netmonitor.window-guard-test.far 700 120 8
far=$shown
run "$work/log" touch "$work/ran-clear"
expect 'an ordinary window and a distant alert do not stop a run' 0 "$work/log"
[[ -e "$work/ran-clear" ]]
if grep PAUSE "$work/log"; then exit 1; fi
hide "$ordinary"
hide "$far"

show Alert com.netmonitor.window-guard-test.alert 60 140 8
alert=$shown
(sleep 15; kill "$alert") &
run "$work/log" touch "$work/ran-after-pause"
expect 'an overlapping alert pauses the run, which continues once it clears' 0 "$work/log"
has "$work/log" PAUSE
has "$work/log" 'Overlap cleared'
[[ -e "$work/ran-after-pause" ]]

show coreautha com.netmonitor.window-guard-test.auth 700 120 0
auth=$shown
started=$SECONDS
run "$work/log" touch "$work/ran-auth"
expect 'an authentication window stops the run' 75 "$work/log"
((SECONDS - started < 10))
[[ ! -e "$work/ran-auth" ]]
hide "$auth"

status=0
env -u NM_MAC_WINDOW_GUARD bash "$here/with-unlocked-console.sh" true > "$work/log" 2>&1 || status=$?
expect 'a run without the window check still runs' 0 "$work/log"
has "$work/log" 'WARNING: NM_MAC_WINDOW_GUARD is not set'

# One alert that stays: it must stop a test that is already running and keep a new one from starting.
bash "$here/with-unlocked-console.sh" bash -c "echo \$\$ > '$work/test.pid'; exec sleep 300" > "$work/running.log" 2>&1 &
running=$!
sleep 4
show Alert com.netmonitor.window-guard-test.alert 60 140 8
started=$SECONDS
run "$work/log" touch "$work/ran-blocked"
expect 'an alert that stays keeps the next test from starting' 79 "$work/log"
((SECONDS - started >= 119))
[[ ! -e "$work/ran-blocked" ]]
status=0
wait "$running" || status=$?
expect 'an alert that stays stops the running test' 79 "$work/running.log"
if kill -0 "$(cat "$work/test.pid")" 2>/dev/null; then echo 'FAILED: the test process is still running'; exit 1; fi

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo 'All window guard checks passed'
