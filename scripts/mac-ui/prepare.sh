#!/bin/bash
# Run on mini-pro-1. Prepares a pushed commit as a Mac UI TEST build source for mini-pro-2 and copies it there.
#   prepare.sh <sha> <name>      -> mini-pro-2:~/Builds/NetMonitor/<name>/source
# The app gets its own bundle ID (com.netmonitor.NetMonitor.xcuitest), so it has its own container and settings and
# keeps its data separate. The Mac test scheme is generated in the archive, leaving both checkouts alone.
set -euo pipefail
[[ $# == 2 ]] || { echo 'Usage: prepare.sh <pushed sha> <name>' >&2; exit 64; }
sha=$1 name=$2 host=blakes-mac-mini-2
[[ "$sha" =~ ^[0-9a-fA-F]{7,40}$ && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] ||
    { echo 'Expected a commit SHA and a folder name using letters, digits, hyphens or underscores' >&2; exit 64; }
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
git -C "$repo" fetch -q origin
full="$(git -C "$repo" rev-parse --verify "$sha^{commit}")"
[[ -n "$(git -C "$repo" branch -r --contains "$full" --list 'origin/*')" ]] || { echo "NOT PUSHED: $full"; exit 65; }
# The archived guard must recognize notifications before it can count a result.
git -C "$repo" merge-base --is-ancestor c15aa8132bb5a539802d55c0638a5270b3148738 "$full" ||
    { echo "REFUSED: $full does not contain the notification guard fix c15aa813" >&2; exit 65; }
git -C "$repo" merge-base --is-ancestor 7b5b53bca161786d7130a9b38cbe29376f471f87 "$full" ||
    { echo "REFUSED: $full does not contain the window-only capture fix 7b5b53bc" >&2; exit 65; }
mkdir -p "$HOME/Builds/NetMonitor"
tmp="$(mktemp -d "$HOME/Builds/NetMonitor/mac-ui-src.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 131' QUIT
trap 'exit 143' TERM
git -C "$repo" archive "$full" | tar -xf - -C "$tmp"
cd "$tmp"
python3 -I - <<'PY'
from pathlib import Path
import re

# Ancestry alone permits a revert. Inspect the helper in the archive that will actually be built.
helper = Path("Tests/NetMonitor-macOSUITests/MacOSUITestCase.swift")
source = helper.read_text() if helper.is_file() and not helper.is_symlink() else ""
code = "\n".join(line for line in source.splitlines() if not line.lstrip().startswith("//"))
window_args = r'capture.arguments = ["-x", "-o", "-l\(windowID)", file.path]'
if (code.count('capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")') != 1
        or code.count('"/usr/sbin/screencapture"') != 1 or code.count("capture.arguments") != 1
        or window_args not in code or "try capture.run()" not in code
        or re.search(r"\.\s*screenshot\b|CGDisplayCreateImage|SCScreenshotManager", code)):
    raise SystemExit("REFUSED: selected source lacks a safe window-only capture helper")

p = Path("project.yml"); s = p.read_text()
def once(old, new):
    global s
    assert s.count(old) == 1, (s.count(old), old)
    s = s.replace(old, new)
once("        PRODUCT_BUNDLE_IDENTIFIER: com.netmonitor.NetMonitor\n", "        PRODUCT_BUNDLE_IDENTIFIER: com.netmonitor.NetMonitor.xcuitest\n")
once("        keychain-access-groups:\n          - $(AppIdentifierPrefix)com.netmonitor.NetMonitor\n", "")
t = '  NetMonitor-macOS:\n    type: application\n    platform: macOS\n    deploymentTarget: "15.0"\n'
once(t, t + "    scheme:\n      testTargets:\n        - NetMonitor-macOSUITests\n        - NetMonitor-macOSTests\n")
p.write_text(s)
PY
xcodegen generate --quiet
pbx=NetMonitor-2.0.xcodeproj/project.pbxproj
[[ "$(grep -c 'PRODUCT_BUNDLE_IDENTIFIER = com.netmonitor.NetMonitor.xcuitest;' "$pbx")" == 2 ]]
if grep -q 'PRODUCT_BUNDLE_IDENTIFIER = com.netmonitor.NetMonitor;' "$pbx" ||
    grep -q keychain-access-groups NetMonitor-macOS/Resources/NetMonitor-macOS.entitlements; then
    echo 'REFUSED: the project still has the real bundle ID or the Keychain group'; exit 76
fi
[[ -f NetMonitor-2.0.xcodeproj/xcshareddata/xcschemes/NetMonitor-macOS.xcscheme ]]
echo "$full" > SOURCE_SHA
ssh -o BatchMode=yes "$host" "set -e
    parent=\$HOME/Builds/NetMonitor
    d=\$parent/$name
    mkdir -p \"\$parent\"
    mkdir \"\$d\" || { echo 'COULD NOT RESERVE:' \"\$d\"; exit 73; }
    mkdir \"\$d/source\""
rsync -a -e 'ssh -o BatchMode=yes' "$tmp/" "$host:Builds/NetMonitor/$name/source/"
rsync -a -e 'ssh -o BatchMode=yes' "$here/prepare-run-file.py" "$host:Builds/NetMonitor/$name/"
# Publish the entry point last. A failed copy leaves a reserved folder without a runnable entry point.
rsync -a -e 'ssh -o BatchMode=yes' "$here/run.sh" "$host:Builds/NetMonitor/$name/"
echo "READY $host:~/Builds/NetMonitor/$name at $full"
