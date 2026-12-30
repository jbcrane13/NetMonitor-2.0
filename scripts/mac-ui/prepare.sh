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
mkdir -p "$HOME/Builds/NetMonitor"
tmp="$(mktemp -d "$HOME/Builds/NetMonitor/mac-ui-src.XXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 131' QUIT
trap 'exit 143' TERM
git -C "$repo" archive "$full" | tar -xf - -C "$tmp"
cd "$tmp"
python3 -I - "$here" <<'PY'
from pathlib import Path
import re
import shutil
import sys

# Stage the runner's reviewed guards, regardless of the archived revision's guard contents.
guard_dir = Path("scripts/mac-ui")
if guard_dir.is_symlink() or guard_dir.parent.is_symlink():
    raise SystemExit("REFUSED: archived guard directory is a symlink")
guard_dir.mkdir(parents=True, exist_ok=True)
for name in ("mac-window-preflight.swift", "with-unlocked-console.sh"):
    destination = guard_dir / name
    destination.unlink(missing_ok=True)
    shutil.copy2(Path(sys.argv[1]) / name, destination)

def source_code(path):
    return "\n".join(line for line in path.read_text(errors="replace").splitlines() if not line.lstrip().startswith("//"))


# Check the source tree that will actually be built, including tests that bypass the helper.
test_root = Path("Tests/NetMonitor-macOSUITests")
helper = test_root / "MacOSUITestCase.swift"
if test_root.is_symlink() or test_root.parent.is_symlink():
    raise SystemExit("REFUSED: archived Mac UI test directory is a symlink")
code = source_code(helper) if helper.is_file() and not helper.is_symlink() else ""
window_args = r'capture.arguments = ["-x", "-o", "-l\(windowID)", file.path]'
if (code.count('capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")') != 1
        or code.count('"/usr/sbin/screencapture"') != 1 or code.count("capture.arguments") != 1
        or window_args not in code or "try capture.run()" not in code
        or re.search(r"\.\s*screenshot\b|CGDisplayCreateImage|CGWindowListCreateImage|CGDisplayStream|SCScreenshotManager|\bSCStream\b", code)):
    raise SystemExit("REFUSED: selected source lacks a safe window-only capture helper")

direct_capture = re.compile(r"\bscreenshot\b|\bscreencapture\b|CGDisplayCreateImage|CGWindowListCreateImage|CGDisplayStream|SCScreenshotManager|\bSCStream\b")
for source in test_root.rglob("*"):
    if source.is_symlink():
        raise SystemExit(f"REFUSED: symlink in archived Mac UI test target: {source}")
    if source != helper and source.is_file() and direct_capture.search(source_code(source)):
        raise SystemExit(f"REFUSED: direct capture outside the window-only helper: {source}")

p = Path("project.yml"); s = p.read_text()
ui_target = re.search(r"(?m)^  NetMonitor-macOSUITests:\n((?:    .*\n|\n)*)", s)
if not ui_target or not re.search(
    r"(?m)^    sources:\n      - path: Tests/NetMonitor-macOSUITests\n(?=    \S|\Z)", ui_target[1]
):
    raise SystemExit("REFUSED: Mac UI test sources differ from the checked directory")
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
[[ "$(grep -c 'PRODUCT_BUNDLE_IDENTIFIER = com.netmonitor.NetMonitor.xcuitest;' "$pbx")" == 2 ]] ||
    { echo 'REFUSED: expected two isolated app bundle IDs in the generated project' >&2; exit 76; }
if grep -q 'PRODUCT_BUNDLE_IDENTIFIER = com.netmonitor.NetMonitor;' "$pbx" ||
    grep -q keychain-access-groups NetMonitor-macOS/Resources/NetMonitor-macOS.entitlements; then
    echo 'REFUSED: the project still has the real bundle ID or the Keychain group'; exit 76
fi
[[ -f NetMonitor-2.0.xcodeproj/xcshareddata/xcschemes/NetMonitor-macOS.xcscheme ]] ||
    { echo 'REFUSED: generated project is missing the NetMonitor-macOS scheme' >&2; exit 76; }
echo "$full" > SOURCE_SHA
ssh -o BatchMode=yes "$host" "set -e
    parent=\$HOME/Builds/NetMonitor
    d=\$parent/$name
    mkdir -p \"\$parent\"
    mkdir \"\$d\" || { echo 'COULD NOT RESERVE:' \"\$d\"; exit 73; }
    mkdir \"\$d/source\""
rsync -a -e 'ssh -o BatchMode=yes' "$tmp/" "$host:Builds/NetMonitor/$name/source/"
rsync -a -e 'ssh -o BatchMode=yes' "$here/prepare-run-file.py" "$host:Builds/NetMonitor/$name/"
rsync -a -e 'ssh -o BatchMode=yes' "$here/../ci/check-test-log.sh" "$host:Builds/NetMonitor/$name/"
# Publish the entry point last. A failed copy leaves a reserved folder without a runnable entry point.
rsync -a -e 'ssh -o BatchMode=yes' "$here/run.sh" "$host:Builds/NetMonitor/$name/"
echo "READY $host:~/Builds/NetMonitor/$name at $full"
