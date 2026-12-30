#!/bin/bash
# Checks the Mac UI window guard against real windows, for about 7 minutes: small plain ones in the bottom-left
# corner of this Mac's screen, and a see-through one as big as the screen. Needs an unlocked screen. Run it under
# this Mac's shared test lock (AGENTS.md, Test Execution Policy): a UI test or a second copy of this script on the
# same screen would see these windows, and this script would see theirs. A real notification banner can fail a
# check: the printed log then names Notification Center where the script had no such window open. Run it again.
set -euo pipefail
unset NM_MAC_HOSTED_UNIT
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
# As a UI test does when it ends, close the app under test.
quit_app() {
    pkill -f "$NM_MAC_UI_APP/" || true
    sleep 1
}
# Every window comes from a program in $work. After a failed check one can outlive its command, and the see-through
# one would block later runs on this Mac without anyone seeing why.
trap 'kill $(jobs -p) 2>/dev/null || true; pkill -f "$work/" || true; rm -rf "$work"' EXIT
app_id=com.netmonitor.window-guard-test
export NM_MAC_UI_APP="$work/AppUnderTest.app"
export NM_MAC_WINDOW_GUARD="$work/check-windows"

cat > "$work/window.swift" <<'SWIFT'
import AppKit
// x, y and layer, then "full" for a see-through window as big as the screen. The wrapper opens the app under
// test without them, so it gets its usual place.
var numbers = CommandLine.arguments.dropFirst().compactMap { Double($0) }
if numbers.isEmpty { numbers = [40, 120, 0] }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let full = CommandLine.arguments.contains("full")
let frame = full ? NSScreen.screens[0].frame : NSRect(x: numbers[0], y: numbers[1], width: 200, height: 120)
let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
window.level = NSWindow.Level(rawValue: Int(numbers[2]))
window.ignoresMouseEvents = true
if full {
    window.isOpaque = false
    window.backgroundColor = .clear
}
window.orderFrontRegardless()
// If this script is killed, nothing else closes the window, and nobody can see the see-through one.
DispatchQueue.main.asyncAfter(deadline: .now() + 900) { exit(0) }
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
# show NAME X Y LAYER [full]: opens a window owned by an app called NAME; its pid is in $shown.
show() {
    bundle "$1" "$app_id.$1"
    "$work/$1.app/Contents/MacOS/$1" "${@:2}" 2>/dev/null &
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
last_line() { grep -qE "$1" <<< "$(tail -n 1 "$work/log")"; }
lacks() { ! grep -q "$1" "$2"; }
stopped() { ! kill -0 "$1" 2>/dev/null; }
app_running() { pgrep -f "$NM_MAC_UI_APP/" > /dev/null; }
app_not_running() { ! app_running; }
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
NM_MAC_UI_APP="$work/other/AppUnderTest.app" look
check 'though that copy has a window' test "$status" = 0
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

quit_app
show FarAlert 700 120 8
far=$shown
NM_MAC_HOSTED_UNIT=1 run touch "$work/ran-unit-blocked"
check 'a distant alert blocks the hosted unit run: exit 79' test "$status" = 79
check 'the hosted unit command did not start' test ! -e "$work/ran-unit-blocked"
check 'the guard names the distant alert' grep -q 'Overlapping higher-layer window: FarAlert' "$work/log"
hide "$far"

NM_MAC_HOSTED_UNIT=1 run touch "$work/ran-unit-clear"
check 'a clear screen allows the hosted unit run' test "$status" = 0
check 'the hosted unit command ran' test -e "$work/ran-unit-clear"
check 'the unit wrapper did not open the app' app_not_running

# Only the main display is judged, so any other number of displays must refuse the run. A copy of the check that
# takes one display for the wrong number stands in for a second one.
sed 's/NSScreen.screens.count != 1/NSScreen.screens.count == 1/' "$here/mac-window-preflight.swift" > "$work/displays.swift"
swiftc "$work/displays.swift" -o "$work/check-displays"
NM_MAC_WINDOW_GUARD="$work/check-displays" NM_MAC_HOSTED_UNIT=1 run touch "$work/ran-displays"
check 'the wrong number of displays refuses the hosted unit run: exit 76' test "$status" = 76
check 'and the command did not run' test ! -e "$work/ran-displays"
NM_MAC_WINDOW_GUARD="$work/check-displays" look
check 'a UI run does not count displays: exit 77' test "$status" = 77

NM_MAC_HOSTED_UNIT=1 timeout 45 bash "$here/with-unlocked-console.sh" bash -c \
    'echo "$$" > "$1"; exec sleep 60' _ "$work/unit.pid" > "$work/log" 2>&1 &
unit_wrapper=$!
for _ in {1..15}; do
    [[ ! -s "$work/unit.pid" ]] || break
    sleep 1
done
if [[ -s "$work/unit.pid" ]]; then
    show FarAlert 700 120 8
    far=$shown
    status=0
    wait "$unit_wrapper" || status=$?
    check 'a distant alert stops the running hosted unit command: exit 79' test "$status" = 79
    check 'the hosted unit command is stopped' stopped "$(cat "$work/unit.pid")"
    hide "$far"
else
    wait "$unit_wrapper" || true
    check 'the hosted unit command started before the alert' test -s "$work/unit.pid"
fi
run true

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
check 'though the run was paused' grep -q PAUSE "$work/log"
check 'and the command did not run' test ! -e "$work/ran-app-gone"
hide "$shown"

# Once a test runs, only a notification banner may be waited for, and then its result does not count (#795).
# The stand-in is what the check sees of a real banner on mini-pro-2 over SSH: Notification Center, layer 23, as big
# as the screen, title not readable (#796).
run true
show 'Notification Center' 0 0 23 full
banner=$shown
look
check 'a notification banner has its own code: exit 78' test "$status" = 78
screen="$(sed -n 's/^Allowed: Dock, layer=20, bounds=\(([^)]*)\).*/\1/p' "$work/log")"
check 'the stand-in banner looks like a real one' \
    grep -qF "Overlapping higher-layer window: Notification Center, layer=23, bounds=$screen, title=unreadable" "$work/log"
show Alert 60 140 8
look
check 'a banner and another window: exit 79' test "$status" = 79
hide "$shown"
hide "$banner"
# Both open their window from inside the running command.
open_banner="'$work/Notification Center.app/Contents/MacOS/Notification Center' 0 0 23 full 2> /dev/null & window=\$!;"
open_alert="'$work/Alert.app/Contents/MacOS/Alert' 60 140 8 2> /dev/null &"
run bash -c "$open_banner sleep 6; kill \$window; sleep 14; touch '$work/ran-banner'"
check 'a banner does not stop a running test' test -e "$work/ran-banner"
check 'the banner was seen' grep -q PAUSE "$work/log"
check 'and seen to clear' grep -q 'Overlap cleared' "$work/log"
check 'the pass does not count: exit 78' test "$status" = 78
check 'and the last line says so, with the real status' last_line '^NOT COUNTED: .* exited with 0$'
run bash -c "$open_banner sleep 6; kill \$window; exit 3"
check 'a failure under a banner does not count either: exit 78' test "$status" = 78
check 'and the last line has the real status' last_line '^NOT COUNTED: .* exited with 3$'
# A shell that waits for the real test, which cleans up when it is asked to stop. It ends by itself after 60 s, so
# that a window the guard misses fails a check and does not hang this script.
cat > "$work/test.sh" <<TEST
trap 'date +%s > "$work/cleaned-up"; exit 1' INT
echo \$\$ > "$work/test.pid"
for _ in {1..60}; do sleep 1; done
TEST
started=$SECONDS
run bash -c "$open_alert bash '$work/test.sh'; exit 1"
check 'any other window stops a running test: exit 79' test "$status" = 79
check 'at once' test $((SECONDS - started)) -lt 30
check 'without a pause' lacks PAUSE "$work/log"
check 'the test could clean up' test -e "$work/cleaned-up"
check 'its process is gone' stopped "$(cat "$work/test.pid")"
check 'the log names the window' grep -q 'Overlapping higher-layer window: Alert, layer=8' "$work/log"
check 'and the last line says the test was stopped' last_line '^STOPPED'
# told_to_stop_within SECONDS: from the moment under_banner's window opened. Fails if the test was never told.
told_to_stop_within() {
    local stopped_at
    stopped_at="$(cat "$work/cleaned-up")" && ((stopped_at - $(cat "$work/opened") < $1))
}
# under_banner NAME LAYER EXIT: a window of NAME that opens during a banner must still stop the test at once.
under_banner() {
    bundle "$1" "$app_id.$1"
    rm -f "$work/cleaned-up"
    run bash -c "$open_banner sleep 4; date +%s > '$work/opened'
        '$work/$1.app/Contents/MacOS/$1' 60 140 $2 2> /dev/null & bash '$work/test.sh'; exit 1"
    check "$1 during a banner: the banner was seen first" grep -q PAUSE "$work/log"
    check "$1 during a banner: stops the test, exit $3" test "$status" = "$3"
    check "$1 during a banner: the test was told to stop within 6 s" told_to_stop_within 6
}
under_banner Alert 8 79
under_banner coreautha 0 75

quit_app
show coreautha 700 120 0
auth=$shown
look
check 'an authentication window counts even before the app has a window: exit 75' test "$status" = 75
started=$SECONDS
run touch "$work/ran-auth"
check 'an authentication window stops the run: exit 75' test "$status" = 75
check 'at once' test $((SECONDS - started)) -lt 10
check 'and the command did not run' test ! -e "$work/ran-auth"
hide "$auth"

# stop_run NAME SIGNAL EXIT SETUP: sends the wrapper SIGNAL while its command, after SETUP, has a child that
# ignores signals. The wrapper must exit with EXIT and leave nothing running.
stop_run() {
    rm -f "$work/child.pid" "$work/parent.pid"
    bash "$here/with-unlocked-console.sh" bash -c "$4 echo \$\$ > '$work/parent.pid'; wait" > "$work/log" 2>&1 &
    local wrapper=$!
    for _ in {1..30}; do
        [[ ! -s "$work/child.pid" || ! -s "$work/parent.pid" ]] || break
        sleep 1
    done
    check "$1: the command is running" kill -0 "$(cat "$work/parent.pid")"
    check "$1: its child is running" kill -0 "$(cat "$work/child.pid")"
    started=$SECONDS
    kill "-$2" "$wrapper"
    status=0
    wait "$wrapper" || status=$?
    check "$1: stopping it gives exit $3" test "$status" = "$3"
    check "$1: and the last line says so" last_line '^STOPPED'
    check "$1: within 30 s" test $((SECONDS - started)) -lt 30
    check "$1: the command is gone" stopped "$(cat "$work/parent.pid")"
    check "$1: its child is gone" stopped "$(cat "$work/child.pid")"
}
child="trap '' INT TERM; sleep 90 & echo \$! > '$work/child.pid';"
stop_run 'command that ignores signals' TERM 143 "$child"
stop_run 'command that exits before its child' TERM 143 "$child trap 'exit 0' INT TERM;"
stop_run 'terminal closed' HUP 129 "$child trap 'exit 0' INT TERM;"

guard_path=$NM_MAC_WINDOW_GUARD
unset NM_MAC_WINDOW_GUARD
run cat <<< 'typed text'
export NM_MAC_WINDOW_GUARD=$guard_path
check 'a run without the window check says so' grep -q 'WARNING: NM_MAC_WINDOW_GUARD is not set' "$work/log"
check 'the command does not read the terminal' lacks 'typed text' "$work/log"
NM_MAC_WINDOW_GUARD='' NM_MAC_HOSTED_UNIT=1 run touch "$work/ran-unguarded"
check 'a hosted unit run without the window check is refused: exit 64' test "$status" = 64
check 'and the command did not run' test ! -e "$work/ran-unguarded"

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

# A banner that stays must stop the running test after 120 s.
rm "$work/test.pid"
bash "$here/with-unlocked-console.sh" bash -c "$open_banner echo \$\$ > '$work/test.pid'; exec sleep 300" > "$work/running.log" 2>&1 &
running=$!
for _ in {1..30}; do
    [[ ! -s "$work/test.pid" ]] || break
    sleep 1
done
check 'the long test is running' kill -0 "$(cat "$work/test.pid")"
started=$SECONDS
sleep 60
check 'it is still running 60 s into the banner' kill -0 "$(cat "$work/test.pid")"
status=0
wait "$running" || status=$?
cp "$work/running.log" "$work/log"
check 'a banner that stays stops the running test: exit 79' test "$status" = 79
check 'after 120 s' test $((SECONDS - started)) -ge 119
check 'and its process is gone' stopped "$(cat "$work/test.pid")"
check 'and the last line says the test was stopped' last_line '^STOPPED'

((failures == 0)) || { echo "$failures failed"; exit 1; }
echo 'All window guard checks passed'
