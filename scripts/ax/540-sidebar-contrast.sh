#!/bin/zsh
# #540: the sidebar's selection marker and icon, measured on pixels (not constants). For each
# selectable accent, in light mode, it launches the app on fixture data, selects Devices, captures
# the selected row (window only, cropped to the row) and the unselected Tools row, and prints the
# measured contrast of the marker and icon against the fill behind them. It fails below 3:1.
# Also captures one dark-mode window, and the selected row with the window unfocused. Then, with
# --uitest-increase-contrast standing in for Increase Contrast, it fails unless the selected row's
# outline is 3:1 against both the row's fill and the sidebar (the fill itself is about 1.09:1).
#   lockf -k -t 7200 /tmp/nm-node-test.lock scripts/ax/540-sidebar-contrast.sh <Debug NetMonitor-macOS.app> <out-dir>
# Launch arguments set the preferences for that process only; no defaults key is written.
set -uo pipefail
APP=$1
OUT=$2
mkdir -p "$OUT"
rm -f "$OUT"/540-*.png(N)
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null
swiftc -O "${0:A:h}/sidebar-contrast.swift" -o "$OUT/sidebar-contrast" 2>/dev/null
failed=0

launch() { # <theme> <accent hex> [extra argument]
  "$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files --seed-test-device \
    -netmonitor.appearance.theme $1 -netmonitor.appearance.accentColor $2 ${3:+$3} > "$OUT/app.log" 2>&1 &
  PID=$!
  export AX_PID=$PID
  [[ $("$AX" wait networkDetail_section_devices 90) == found* ]] || { echo "FAIL: no dashboard"; kill $PID; exit 1 }
  "$AX" click sidebar_nav_devices > /dev/null
  "$AX" resize 1300 800 > /dev/null
  sleep 2
}
quit() { [[ $("$AX" quit) == quit ]] || kill $PID 2>/dev/null; wait $PID 2>/dev/null; sleep 2 }

# <label> <row id> <window png>   (fails when the marker or icon is below 3:1; an unselected row has no
# marker, so only its icon counts)
check() {
  local line=$("$OUT/sidebar-contrast" "$3" $("$AX" frame "$2") 1300)
  echo "$1: $line"
  local m=${${line#*marker=*:}%% *} i=${line##*icon=*:}
  [[ $1 == *unselected* ]] && m=3.2
  (( m >= 3.0 && i >= 3.0 )) || { echo "FAIL: $1 below 3:1"; failed=1 }
}

for hex in '#06B6D4' '#3B82F6' '#8B5CF6' '#EC4899' '#22C55E' '#F97316'; do
  launch light $hex
  "$AX" capture "$OUT/540-light-${hex#\#}.png" > /dev/null
  check "light $hex selected (Devices)" sidebar_nav_devices "$OUT/540-light-${hex#\#}.png"
  check "light $hex unselected (Tools)" sidebar_nav_tools "$OUT/540-light-${hex#\#}.png"
  if [[ $hex == '#06B6D4' ]]; then
    osascript -e 'tell application "Finder" to activate' > /dev/null 2>&1
    sleep 1
    AX_NOACTIVATE=1 "$AX" capture "$OUT/540-light-06B6D4-unfocused.png" > /dev/null
    check "light $hex selected, window unfocused" sidebar_nav_devices "$OUT/540-light-06B6D4-unfocused.png"
  fi
  quit
done
launch dark '#06B6D4'
"$AX" capture "$OUT/540-dark-window.png" > /dev/null
quit

launch light '#3B82F6' --uitest-increase-contrast
"$AX" capture "$OUT/540-light-increase-contrast.png" > /dev/null
check "increase contrast, selected (Devices)" sidebar_nav_devices "$OUT/540-light-increase-contrast.png"
base=$("$OUT/sidebar-contrast" "$OUT/540-light-increase-contrast.png" $("$AX" frame sidebar_nav_tools) 1300)
base=${${base#fill=}%% *}
line=$("$OUT/sidebar-contrast" "$OUT/540-light-increase-contrast.png" $("$AX" frame sidebar_nav_devices) 1300 "$base")
echo "increase contrast, outline: $line"
edge=${line##*edge=\#??????:}
(( ${edge%%:*} >= 3.0 && ${edge##*:} >= 3.0 )) || { echo "FAIL: increase contrast outline below 3:1"; failed=1 }
quit
exit $failed
