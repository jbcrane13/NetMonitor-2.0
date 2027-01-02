#!/bin/zsh
# #1086 user flow (macOS AX procedure).
# Launches a Debug build with UI-test arguments and looks at the real dashboard: the Connectivity card
# has its Public IP, DNS and Gateway rows and no ISP or Location row, and the Gateway card shows its own
# figures and a WAN row. Both cards must show 192.0.2.42 from the AX runner's Debug fixture (#1153).
# PublicIPCardTests covers a failed lookup. The DNS and gateway rows can still show real addresses.
# Keep the pictures local. This flow drives only the isolated process it started.
# Usage: scripts/ax/run.sh 1086-public-ip-only.sh <isolated test build .app> <out-dir>
set -euo pipefail
APP=$1
OUT=$2
ADDRESS=192.0.2.42
# The cards' identifiers on the live dashboard; the ones they set themselves aren't exposed under these.
CONNECTIVITY=networkDetail_card_connectivity
GATEWAY=networkDetail_card_isp
# The first lookup deletes what an earlier version saved in the app's preferences, so never run this on a regular build.
ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")
[[ $ID == com.netmonitor.NetMonitor.xcuitest ]] || { echo "NOT RUN: $ID is not the isolated test build (#1053)"; exit 64; }
mkdir -p "$OUT"
# Never validate a previous run's artifacts.
rm -f "$OUT"/1086-*.png(N)
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null

"$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files --seed-test-device \
  > "$OUT/app-1086.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
export AX_PID=$PID

fail() { echo "FAIL: $1"; exit 1; }
expect() { echo "$1"; [[ $1 == $2* ]] || fail "$3 (got: $1)"; }

expect "$("$AX" wait networkDetail_section_devices 40)" found "the dashboard never appeared"
"$AX" resize 1600 1000 > /dev/null
expect "$("$AX" wait $CONNECTIVITY 10)" found "the dashboard has no Connectivity card"
for ROW in "PUBLIC IP" DNS GATEWAY; do
  expect "$("$AX" textin $CONNECTIVITY $ROW 5)" "found text" "the Connectivity card has no $ROW row"
done
# The lookup ends within ten seconds, so by then no row can still be waiting for an answer.
sleep 11
for GONE in ISP LOCATION Detecting; do
  expect "$("$AX" notextin $CONNECTIVITY $GONE 1)" "no text" "the Connectivity card still says $GONE"
done
expect "$("$AX" textin $GATEWAY WAN 5)" "found text" "the Gateway card has no WAN row"
expect "$("$AX" textin $GATEWAY UPTIME 5)" "found text" "the Gateway card doesn't show its uptime"
for CARD in $CONNECTIVITY $GATEWAY; do
  expect "$("$AX" textin $CARD "$ADDRESS" 5)" "found text" "$CARD doesn't show the public IP address $ADDRESS"
done
"$AX" capture-element $CONNECTIVITY "$OUT/1086-connectivity.png"
"$AX" capture-element $GATEWAY "$OUT/1086-gateway.png"
echo "All checks held"
