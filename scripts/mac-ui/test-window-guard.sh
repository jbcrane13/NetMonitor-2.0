#!/bin/bash
# Checks the Mac UI window guard against real windows: small plain ones in the bottom-left corner of
# this Mac's screen, for about 6 minutes. Needs an unlocked screen. Run it under this Mac's shared
# test lock (AGENTS.md, Test Execution Policy): a UI test or a second copy of this script on the same screen
# would see these windows, and this script would see theirs.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
# As a UI test does when it ends, close the app under test.
quit_app() {
    pkill -f "$NM_MAC_UI_APP/" || true
    sleep 1
}
trap 'kill $(jobs -p) 2>/dev/null || true; quit_app; rm -rf "$work"' EXIT
app_id=com.netmonitor.window-guard-test
export NM_MAC_UI_APP="$work/AppUnderTest.app"
export NM_MAC_WINDOW_GUARD="$work/check-windows"

cat > "$work/window.swift" <<'SWIFT'
import AppKit
// x, y and layer. The wrapper opens the app under test without them, so it gets its usual place.
var numbers = CommandLine.arguments.dropFirst().compactMap { Double($0) }
if numbers.isEmpty { numbers = [40, 120, 0] }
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

# bundle NAME BUNDLE_ID: makes NAME.app, which opens one plain window.
bundle() {
    local contents="$work/$1.app/Contents"
    mkdir -p "$contents/MacOS"
    cp "$work/window" "$contents/MacOS/$1"
    plutil -create xml1 "$contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "$2" "$contents/Info.plist"
    plutil -insert CFBundleExecutable -string "$1" "$contents/Info.plist"
    plutil -insert CFBundleName -string "$1" "$contents/Info.plist"
}
# show NAME X Y LAYER: opens a window owned by an app called NAME; its pid is in $shown.
show() {
    bundle "$1" "$app_id.$1"
    "$work/$1.app/Contents/MacOS/$1" "$2" "$3" "$4" 2>/dev/null &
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
        grep -vE '^(Allowed|Nonblocking)' "$work/log" | sed 's/^/    /' || true
        failures=$((failures + 1))
    fi
}
lacks() { ! grep -q "$1" "$2"; }
stopped() { ! kill -0 "$1" 2>/dev/null; }
app_running() { pgrep -f "$NM_MAC_UI_APP/" > /dev/null; }
# look: runs the window check alone. run COMMAND...: runs COMMAND under the wrapper.
# Both set $status and $work/log.
look() {
    status=0
    "$NM_MAC_WINDOW_GUARD" > "$work/log" || status=$?
}
run() {
    status=0
    bash "$here/with-unlocked-console.sh" "$@" > "$work/log" 2>&1 || status=$?
}

bundle AppUnderTest "$app_id"
look
check 'no app window yet: exit 77' test "$status" = 77
status=0
env -u NM_MAC_UI_APP bash "$here/with-unlocked-console.sh" touch "$work/ran-no-app" > "$work/log" 2>&1 || status=$?
check 'no app given: exit 64' test "$status" = 64
check 'and the command did not run' test ! -e "$work/ran-no-app"
bundle NoWindow "$app_id.NoWindow"
printf '#!/bin/bash\nexec sleep 40\n' > "$work/NoWindow.app/Contents/MacOS/NoWindow"
status=0
NM_MAC_UI_APP="$work/NoWindow.app" bash "$here/with-unlocked-console.sh" touch "$work/ran-no-window" > "$work/log" 2>&1 || status=$?
check 'an app that opens no window: exit 77' test "$status" = 77
check 'and the command did not run' test ! -e "$work/ran-no-window"
mkdir "$work/other"
cp -R "$NM_MAC_UI_APP" "$work/other/"
"$work/other/AppUnderTest.app/Contents/MacOS/AppUnderTest" 40 120 0 2>/dev/null &
other=$!
sleep 2
look
check 'another copy of the same app does not count' test "$status" = 77
hide "$other"

show OrdinaryApp 60 140 0
ordinary=$shown
show FarAlert 700 120 8
far=$shown
run touch "$work/ran-clear"
check 'the wrapper opens the app under test' app_running
check 'an ordinary window and a distant alert do not stop a run' test "$status" = 0
check 'the command ran' test -e "$work/ran-clear"
check 'without a pause' lacks PAUSE "$work/log"
look
check 'the app is recognised' grep -q 'App under test window: AppUnderTest' "$work/log"
check 'the ordinary window was on screen' grep -q 'Allowed ordinary app window: OrdinaryApp' "$work/log"
check 'the distant alert was on screen' grep -q 'Nonblocking window: FarAlert' "$work/log"
hide "$ordinary"
hide "$far"

show Alert 60 140 8
alert=$shown
(sleep 15; kill "$alert") &
run touch "$work/ran-after-pause"
check 'an overlapping alert pauses the run' grep -q PAUSE "$work/log"
check 'the run continues once it clears' grep -q 'Overlap cleared' "$work/log"
check 'and succeeds' test "$status" = 0
check 'and the command ran' test -e "$work/ran-after-pause"

quit_app
show Alert 60 140 8
(sleep 8; quit_app) &
run touch "$work/ran-app-gone"
check 'the app quitting during a pause does not count as clear: exit 77' test "$status" = 77
check 'and the command did not run' test ! -e "$work/ran-app-gone"
hide "$shown"

(sleep 8; exec "$work/Alert.app/Contents/MacOS/Alert" 60 140 8 2>/dev/null) &
alert=$!
run bash -c 'sleep 12; exit 3'
check 'a test that fails under an alert keeps its own result' test "$status" = 3
check 'though the alert was seen' grep -q PAUSE "$work/log"
check 'and is not reported as stopped' lacks STOPPED "$work/log"
hide "$alert"

show coreautha 700 120 0
auth=$shown
started=$SECONDS
run touch "$work/ran-auth"
check 'an authentication window stops the run: exit 75' test "$status" = 75
check 'at once' test $((SECONDS - started)) -lt 10
check 'and the command did not run' test ! -e "$work/ran-auth"
hide "$auth"

# stop_run NAME SETUP: stops the wrapper while its command, after SETUP, has a child that ignores signals.
stop_run() {
    rm -f "$work/child.pid" "$work/parent.pid"
    bash "$here/with-unlocked-console.sh" bash -c "$2 echo \$\$ > '$work/parent.pid'; wait" > "$work/log" 2>&1 &
    local wrapper=$!
    for _ in {1..30}; do
        [[ ! -s "$work/child.pid" || ! -s "$work/parent.pid" ]] || break
        sleep 1
    done
    check "$1: the command is running" kill -0 "$(cat "$work/parent.pid")" "$(cat "$work/child.pid")"
    started=$SECONDS
    kill -TERM "$wrapper"
    status=0
    wait "$wrapper" || status=$?
    check "$1: stopping it gives exit 143" test "$status" = 143
    # Normally 20 s at most; a busy Mac takes longer. A hang lasts at least as long as the child, 90 s.
    check "$1: within 60 s" test $((SECONDS - started)) -lt 60
    check "$1: the command is gone" stopped "$(cat "$work/parent.pid")"
    check "$1: without a warning about leftovers" lacks 'WARNING: could not confirm' "$work/log"
    check "$1: its child is gone" stopped "$(cat "$work/child.pid")"
}
child="trap '' INT TERM; sleep 90 & echo \$! > '$work/child.pid';"
stop_run 'command that ignores signals' "$child"
stop_run 'command that exits before its child' "$child trap 'exit 0' INT TERM;"
stop_run 'child in its own process group' "set -m; $child set +m; trap 'exit 0' INT TERM;"
stop_run 'child whose parent exited earlier' "(set -m; $child); trap 'exit 0' INT TERM; sleep 90 &"
stop_run 'child started while stopping' "stop() { set -m; $child sleep 3; exit 0; }; $child trap stop INT TERM;"
stop_run 'command that keeps starting children' \
    "trap '' INT TERM; echo \$\$ > '$work/parent.pid'; set -m; while :; do $child sleep 0.7; done;"
mkdir "$work/broken"
printf '#!/bin/bash\nexit 1\n' > "$work/broken/ps"
chmod +x "$work/broken/ps"
PATH="$work/broken:$PATH" stop_run 'ps not working' "set -m; $child set +m; trap 'exit 0' INT TERM;"

guard_path=$NM_MAC_WINDOW_GUARD
unset NM_MAC_WINDOW_GUARD
run true
export NM_MAC_WINDOW_GUARD=$guard_path
check 'a run without the window check says so' grep -q 'WARNING: NM_MAC_WINDOW_GUARD is not set' "$work/log"

# Between two tests the app is closed. An alert that sits where it opens must keep the next test from
# starting, say why, and let the same test run once it is gone.
quit_app
show Alert 60 140 8
alert=$shown
started=$SECONDS
run touch "$work/ran-next"
check 'an alert that stays keeps the next test from starting: exit 79' test "$status" = 79
check 'after 120 s' test $((SECONDS - started)) -ge 119
check 'and the command did not run' test ! -e "$work/ran-next"
check 'the log names the window' grep -q 'Overlapping higher-layer window: Alert, layer=8' "$work/log"
check 'and gives the reason' grep -q 'BLOCKED: higher-layer overlap persisted for 120 s' "$work/log"
check 'and says the test was not run' grep -q '^NOT RUN' "$work/log"
hide "$alert"
run touch "$work/ran-next"
check 'the same test runs on retry' test "$status" = 0
check 'and really ran' test -e "$work/ran-next"

# An alert that appears during a test and stays must stop that test.
bash "$here/with-unlocked-console.sh" bash -c "echo \$\$ > '$work/test.pid'; exec sleep 300" > "$work/running.log" 2>&1 &
running=$!
for _ in {1..30}; do
    [[ ! -s "$work/test.pid" ]] || break
    sleep 1
done
check 'the long test is running' kill -0 "$(cat "$work/test.pid")"
show Alert 60 140 8
sleep 60
check 'it is still running 60 s into the overlap' kill -0 "$(cat "$work/test.pid")"
status=0
wait "$running" || status=$?
cp "$work/running.log" "$work/log"
check 'an alert that stays stops the running test: exit 79' test "$status" = 79
check 'and its process is gone' stopped "$(cat "$work/test.pid")"
check 'and the log says it was stopped' grep -q '^STOPPED' "$work/log"

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo 'All window guard checks passed'
