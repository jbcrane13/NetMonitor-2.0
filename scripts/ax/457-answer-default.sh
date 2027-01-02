#!/bin/zsh
# #457 user flow (macOS AX procedure): on a fresh launch the Companion settings show
# "Answer model requests from iPhone" turned on, with nothing stored by the user.
# Launches a Debug build with --uitesting --in-memory-store, opens Settings > Companion, reads the
# toggle's value and captures the toggle only (no network details on screen).
# Usage: scripts/ax/run.sh 457-answer-default.sh <isolated test build .app> <out-dir>
set -euo pipefail
APP=$1
OUT=$2
mkdir -p "$OUT"
rm -f "$OUT"/457-*.png(N)
AX=$OUT/axdrive
swiftc -O "${0:A:h}/axdrive.swift" -o "$AX" 2>/dev/null

# The app has no isolated-defaults launch argument, so the check needs the key unset in the app's
# own preferences domain. Never lose the owner's saved choice: remember it, and put it back on every
# exit path (success, failure, signal).
DOMAIN=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")
KEY=netmonitor.companion.answersInsight
BACKUP=$OUT/457-saved-setting
# A previous run killed hard (SIGKILL) can't restore; its backup file lets this run do it first. An empty one is from
# a run stopped before it changed anything, so there is nothing to put back. The file names that run's domain. Another
# build's setting is never written from here: it may have been changed since, and it can be the installed app's, as in
# every backup made before the file named the domain.
if [[ -s $BACKUP ]]; then
    read -r left_domain left_value < "$BACKUP"
    if [[ $left_domain != "$DOMAIN" || -z $left_value ]]; then
        [[ -n $left_value ]] || { left_value=$left_domain; left_domain=com.netmonitor.NetMonitor }
        echo "$BACKUP has a setting of $left_domain that an earlier run didn't put back ($KEY: $left_value)."
        echo "NOT RUN: put it back by hand if it is still wanted, then delete that file"
        exit 64
    fi
    defaults write $DOMAIN $KEY -bool "$([[ $left_value == 1 ]] && echo YES || echo NO)"
    rm -f "$BACKUP"
fi
SAVED=$(defaults read $DOMAIN $KEY 2>/dev/null || true)
[[ -n $SAVED ]] && print -r -- "$DOMAIN $SAVED" > "$BACKUP"
restore() {
    trap - EXIT INT TERM HUP
    [[ -n ${PID:-} ]] && kill $PID 2>/dev/null || true
    [[ -n $SAVED ]] && defaults write $DOMAIN $KEY -bool "$([[ $SAVED == 1 ]] && echo YES || echo NO)"
    rm -f "$BACKUP"
    return 0
}
trap restore EXIT
trap 'restore; exit 130' INT TERM HUP
if [[ -n $SAVED ]]; then echo "saved value $SAVED, restoring on exit"; fi
defaults delete $DOMAIN $KEY 2>/dev/null || true
"$APP/Contents/MacOS/NetMonitor-macOS" --uitesting --in-memory-store --reset-history-files > "$OUT/app-457.log" 2>&1 &
PID=$!
export AX_PID=$PID

fail() { echo "FAIL: $1"; exit 1; }
expect() { echo "$1"; [[ $1 == $2* ]] || fail "$3 (got: $1)"; }

expect "$("$AX" wait networkDetail_section_devices 40)" found "the dashboard never appeared"
"$AX" menu "Settings…" > /dev/null
expect "$("$AX" wait settings_tab_Companion 10)" found "Settings never showed the Companion tab"
"$AX" click settings_tab_Companion > /dev/null
expect "$("$AX" wait settings_toggle_answersInsight 10)" found "the answer toggle is missing"
expect "$("$AX" value settings_toggle_answersInsight)" 1 "the toggle is not on by default"
"$AX" capture-element settings_toggle_answersInsight "$OUT/457-answer-toggle-on.png"
echo "All checks held"
