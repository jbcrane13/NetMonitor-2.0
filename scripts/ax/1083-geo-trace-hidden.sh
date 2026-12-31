#!/bin/zsh
# #1083 user flow (macOS AX procedure).
# Launches a Debug build with UI-test arguments and opens Tools: Wake on LAN has a card and Geo Trace,
# which stood beside it, has none. Then Traceroute still works: a trace to this Mac lists one hop with
# its address and time. No outside service is asked: a host saved by an earlier run is replaced at launch, and
# --seed-heatmap-survey opens the app on Wi-Fi Heatmap, so the dashboard, which asks for the public IP
# address and pings public hosts, never shows. TracerouteToolPageTests covers a silent hop and Stop.
# Screenshots are the app window cropped to the tool cards or the Traceroute page: no network names.
# Never touches an installed /Applications copy: it drives only the process it started.
# Usage: scripts/ax/run.sh 1083-geo-trace-hidden.sh <isolated test build .app> <out-dir>
set -euo pipefail
APP=$1
OUT=$2
# Traceroute saves the last host in the app's preferences, so never run this on a regular build.
ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")
[[ $ID == com.netmonitor.NetMonitor.xcuitest ]] || { echo "NOT RUN: $ID is not the isolated test build (#1053)"; exit 64; }
# scripts/ax/run.sh sets this. A direct run would skip the lock and the window guard.
[[ -x ${NM_MAC_WINDOW_GUARD:-} ]] || { echo "NOT RUN: start this flow with scripts/ax/run.sh"; exit 64; }
mkdir -p "$OUT"
# Never validate a previous run's artifacts.
rm -f "$OUT"/1083-*.png(N)
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null

PID= SHOTS=
clean_up() { [[ -z $PID ]] || kill $PID 2>/dev/null || true; [[ -z $SHOTS ]] || rm -rf -- "$SHOTS"; }
trap clean_up EXIT
trap 'clean_up; exit 143' HUP INT TERM # zsh skips the EXIT trap when a signal comes inside a function
# axdrive writes the whole window, network names included, before it crops it. That file stays in here.
SHOTS=$(mktemp -d)
"$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files --seed-heatmap-survey \
  --uitest-insight=unavailable -netmonitor.lastUsedTarget 127.0.0.1 > "$OUT/app-1083.log" 2>&1 &
PID=$!
export AX_PID=$PID

fail() { echo "FAIL: $1"; exit 1; }
expect() { echo "$1"; [[ $1 == $2* ]] || fail "$3 (got: $1)"; }
# picture <name> <id>...: only the cropped picture reaches the output folder.
picture() { "$AX" capture-union "$SHOTS/$1" "${@:2}" || fail "no picture $1"; mv "$SHOTS/$1" "$OUT/$1"; }

expect "$("$AX" wait sidebar_nav_tools 40)" found "the sidebar never appeared"
expect "$("$AX" gone contentView_nav_network 1)" gone "the dashboard opened, and it contacts outside services"
# The Actions cards are the last ones, and cards out of view don't exist yet.
"$AX" resize 1300 1000 > /dev/null
# No step of this flow sends a mouse or key event, so none can reach another program.
[[ $("$AX" select sidebar_nav_tools) == selected* && $("$AX" wait contentView_nav_tools 10) == found* ]] ||
  { echo "NOT COUNTED: Tools could not be selected through Accessibility"; exit 72; }
expect "$("$AX" wait tools_card_wake_on_lan 10)" found "Tools never showed the Wake on LAN card"
expect "$("$AX" gone tools_card_geo_trace 1)" gone "Tools still shows a Geo Trace card"
expect "$("$AX" notext "Geo Trace" 1)" "no text" "something is still called Geo Trace"
# From Monitoring down to Actions, as wide as a full row, so the free place beside Wake on LAN shows.
picture 1083-tools-actions.png tools_section_monitoring tools_card_speed_test tools_card_wifi_heatmap \
  tools_section_actions tools_card_wake_on_lan

expect "$("$AX" pressonly tools_card_traceroute)" pressed "couldn't open Traceroute"
expect "$("$AX" wait traceroute_textfield_host 10)" found "Traceroute never opened"
# The launch argument fills in the host. The trace must never go to another one.
HOST=$("$AX" value traceroute_textfield_host)
[[ $HOST == 127.0.0.1 ]] || fail "the host field says $HOST"
expect "$("$AX" pressonly traceroute_button_run)" pressed "couldn't start the trace"
expect "$("$AX" wait traceroute_button_clear 30)" found "the trace never finished"
expect "$("$AX" textin traceroute_section_hops 127.0.0.1 3)" "found text" "the hop has no address"
expect "$("$AX" textin traceroute_section_hops " ms" 3)" "found text" "the hop has no time"
expect "$("$AX" text "1/1 hops completed" 3)" "found text" "the trace to this Mac isn't one completed hop"
picture 1083-traceroute-this-mac.png traceroute_textfield_host traceroute_button_run \
  traceroute_section_hops traceroute_button_clear
# run.sh says PASS, once the window guard and the cleanup agree.
echo "All checks held"
