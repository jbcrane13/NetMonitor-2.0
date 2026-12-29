#!/bin/zsh
# #540: the sidebar keeps keyboard and VoiceOver behaviour in light and dark. Starting on Devices,
# Down and Up move the selected row from there (Devices and Tools; Settings isn't a selectable page here), ⌘2/⌘3 select Devices/Tools, ⌘K opens
# quick jump, and the selected row reports AX selected (the two dump lines are printed).
#   lockf -k -t 7200 /tmp/nm-node-test.lock scripts/ax/540-sidebar-keys.sh <Debug NetMonitor-macOS.app> <out-dir>
set -uo pipefail
APP=$1
OUT=$2
mkdir -p "$OUT"
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null
failed=0

# expect <label> <row that should be the only selected one: devices|tools|settings>
expect() {
  local row sel=() try
  for try in 1 2 3 4; do  # the selection settles after the key press
    sel=()
    for row in devices tools settings; do
      [[ $("$AX" selected sidebar_nav_$row) == "selected=true" ]] && sel+=($row)
    done
    [[ "${sel[*]}" == "$2" ]] && break
    sleep 1
  done
  if [[ "${sel[*]}" == "$2" ]]; then echo "  ok   $1: selected row is $2"
  else echo "  FAIL $1: selected rows [${sel[*]}], expected $2"; failed=1; fi
}

for theme in light dark; do
  echo "== $theme"
  "$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files --seed-test-device \
    -netmonitor.appearance.theme $theme > "$OUT/app.log" 2>&1 &
  PID=$!
  export AX_PID=$PID
  [[ $("$AX" wait networkDetail_section_devices 90) == found* ]] || { echo "FAIL: no dashboard"; kill $PID; exit 1 }
  "$AX" click sidebar_nav_devices > /dev/null
  sleep 2
  echo "  AX dump: devices row $("$AX" selected sidebar_nav_devices), tools row $("$AX" selected sidebar_nav_tools)"
  expect "after clicking Devices" devices
  "$AX" key down; sleep 1; expect "Down from Devices" tools
  "$AX" key up; sleep 1; expect "Up" devices
  "$AX" key 3 cmd; sleep 1; expect "⌘3" tools
  "$AX" key 2 cmd; sleep 1; expect "⌘2" devices
  "$AX" key k cmd; sleep 1
  if "$AX" ids | grep -qi quickjump; then echo "  ok   ⌘K opens quick jump"
  else echo "  FAIL ⌘K did not open quick jump"; failed=1; fi
  "$AX" key esc; sleep 1  # close quick jump
  [[ $("$AX" quit) == quit ]] || kill $PID 2>/dev/null
  wait $PID 2>/dev/null; sleep 2
done
exit $failed
