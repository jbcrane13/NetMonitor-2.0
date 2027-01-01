#!/bin/zsh
# #811 user flow (macOS AX procedure).
# Traceroute asks before another server is told what you trace. UITEST_NOROUTE=1 stands in for this Mac's trace and for the
# server, so nothing is sent: a local host gets no button; for another host the button is pressed, and its route says who
# traced it. The page opens as in 1083-geo-trace-hidden.sh, which says why the dashboard must never show.
# Usage: scripts/ax/run.sh 811-ask-before-remote.sh <isolated test build .app> <out-dir>
set -euo pipefail
APP=$1 OUT=$2
ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")
[[ $ID == com.netmonitor.NetMonitor.xcuitest ]] || { echo "NOT RUN: $ID is not the isolated test build (#1053)"; exit 64; }
[[ -x ${NM_MAC_WINDOW_GUARD:-} && $(cat "${track:-}/group" 2>/dev/null) == $$ ]] ||
  { echo "NOT RUN: start this flow with scripts/ax/run.sh"; exit 64; }
mkdir -p "$OUT"
rm -f "$OUT"/811-*.png(N)
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null

PID= SHOTS=$(mktemp -d) # axdrive writes the whole window, network names included, before it crops it
clean_up() { [[ -z $PID ]] || kill $PID 2>/dev/null || true; rm -rf -- "$SHOTS"; }
trap clean_up EXIT
trap 'clean_up; exit 143' HUP INT TERM
fail() { echo "FAIL: $1"; exit 1; }
expect() { echo "$1"; [[ $1 == $2* ]] || fail "$3 (got: $1)"; }
picture() { "$AX" capture-union "$SHOTS/$1" "${@:2}" || fail "no picture $1"; mv "$SHOTS/$1" "$OUT/$1"; }

for HOST in noroute-local.invalid noroute-203-0-113-9.us-west.compute.example.invalid; do
  UITEST_NOROUTE=1 "$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files --seed-heatmap-survey \
    --uitest-insight=unavailable -netmonitor.lastUsedTarget $HOST > "$OUT/app-811.log" 2>&1 &
  PID=$!
  export AX_PID=$PID
  expect "$("$AX" wait sidebar_nav_tools 40)" found "the sidebar never appeared"
  expect "$("$AX" gone contentView_nav_network 1)" gone "the dashboard opened, and it contacts outside services"
  "$AX" resize 1300 1000 > /dev/null
  [[ $("$AX" select sidebar_nav_tools) == selected* ]] || { echo "NOT COUNTED: Tools could not be selected through Accessibility"; exit 72; }
  expect "$("$AX" wait tools_card_traceroute 10)" found "Tools never showed Traceroute"
  expect "$("$AX" pressonly tools_card_traceroute)" pressed "couldn't open Traceroute"
  expect "$("$AX" wait traceroute_textfield_host 10)" found "Traceroute never opened"
  expect "$("$AX" pressonly traceroute_button_run)" pressed "couldn't start the trace"
  expect "$("$AX" text "$HOST is reachable. It answered in 12 ms." 10)" "found text" "the page doesn't say the route is unknown"
  [[ $HOST != noroute-local* ]] && break
  expect "$("$AX" gone traceroute_button_askRemote 1)" gone "a local host has the button"
  picture 811-local.png traceroute_textfield_host traceroute_text_unknown traceroute_button_clear
  kill $PID && wait $PID 2>/dev/null || true
done
expect "$("$AX" text "check-host.net will receive the name or address you typed: $HOST" 3)" "found text" "the offer doesn't name the host"
picture 811-offer.png traceroute_textfield_host traceroute_text_unknown traceroute_button_askRemote traceroute_text_offer traceroute_button_clear
expect "$("$AX" pressonly traceroute_button_askRemote)" pressed "couldn't ask"
expect "$("$AX" text "Traced by check-host.net from Vienna, Austria, not from this device." 10)" "found text" "nothing says who traced"
expect "$("$AX" text "Route to $HOST" 3)" "found text" "nothing says whose route it is"
# The stand-in counts its requests in the last row's time.
expect "$("$AX" textin traceroute_section_hops "1.00 ms" 3)" "found text" "it wasn't asked exactly once"
expect "$("$AX" text "2 hops from Vienna, Austria" 3)" "found text" "the footer doesn't say whose hops they are"
picture 811-from-another-server.png traceroute_textfield_host traceroute_text_origin traceroute_section_hops traceroute_button_clear
echo "All checks held"
