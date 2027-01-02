#!/bin/zsh
# #548 user flow (macOS AX procedure; XCUITest is blocked on mini-pro-1, #512).
# Launches a Debug build with UI-test arguments and --seed-security-devices (a camera with telnet 23
# and HTTP 80 saved open, a NAS with SMB 445), opens Tools > Security Readout, sees the telnet
# finding, then runs a fixture scan (Scan Network) in which the camera answers:
#   closed:   every quick-scan port answered: only 80 open, the rest refused. The telnet finding
#             leaves the readout, and the camera's detail lists 80 but no longer 23;
#   unprobed: no port gave an answer. The telnet finding stays, and the detail still lists 23.
# Screenshots are the app window cropped to the readout or the detail sheet: only fixture devices.
# Never touches an installed /Applications copy: it drives only the process it started.
# Usage: scripts/ax/run.sh 548-forget-ports.sh <isolated test build .app> <out-dir> closed|unprobed
set -euo pipefail
APP=$1
OUT=$2
MODE=$3
[[ $MODE == closed || $MODE == unprobed ]] || { echo "mode must be closed or unprobed"; exit 2; }
mkdir -p "$OUT"
# Never validate a previous run's artifacts.
rm -f "$OUT"/548-$MODE-*.png(N)
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null

UITEST_SCAN_CAMERA=$MODE \
  "$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files --seed-test-device \
  --seed-security-devices --uitest-insight=unavailable > "$OUT/app-$MODE.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
export AX_PID=$PID

fail() { echo "FAIL: $1"; exit 1; }
expect() { echo "$1"; [[ $1 == $2* ]] || fail "$3 (got: $1)"; }

TELNET="Telnet port 23 is open"
HTTP="HTTP admin page port 80 is open"

expect "$("$AX" wait networkDetail_section_devices 40)" found "the dashboard never appeared"
"$AX" click sidebar_nav_tools > /dev/null
expect "$("$AX" wait tools_card_security_readout 10)" found "Tools never showed the Security Readout card"
"$AX" click tools_card_security_readout > /dev/null
expect "$("$AX" text "$TELNET" 15)" "found text" "before the scan: the telnet finding is missing"
"$AX" capture-in screen_securityReadout "$OUT/548-$MODE-1-before.png"

# The fixture scan finishes at once; give the store and the readout a moment.
"$AX" menu "Scan Network"
sleep 4

expect "$("$AX" text "$HTTP" 10)" "found text" "after the scan: the camera's HTTP finding is missing"
if [[ $MODE == closed ]]; then
  expect "$("$AX" notext "$TELNET" 10)" "no text" "after the scan: the telnet finding is still listed"
else
  expect "$("$AX" text "$TELNET" 5)" "found text" "after the scan: the telnet finding went though 23 was never probed"
fi
"$AX" capture-in screen_securityReadout "$OUT/548-$MODE-2-after.png"

# The HTTP row opens the camera's detail; its port list follows the saved row.
http_row=$("$AX" ids | grep -m1 '^securityReadout_row_.*-http-admin-80$' || true)
[[ -n $http_row ]] || fail "no HTTP finding row to open"
"$AX" press "$http_row" > /dev/null
expect "$("$AX" wait deviceDetail_list_ports 10)" found "the camera's port list is missing"
expect "$("$AX" text uitest-camera 5)" "found text" "the detail is not the camera's"
expect "$("$AX" textin deviceDetail_list_ports 80 5)" "found text" "the detail no longer lists port 80"
if [[ $MODE == closed ]]; then
  expect "$("$AX" notextin deviceDetail_list_ports 23 5)" "no text" "the detail still lists port 23"
else
  expect "$("$AX" textin deviceDetail_list_ports 23 5)" "found text" "the detail dropped port 23"
fi
"$AX" capture-in screen_deviceDetail "$OUT/548-$MODE-3-detail.png"
echo "All checks held ($MODE)"
