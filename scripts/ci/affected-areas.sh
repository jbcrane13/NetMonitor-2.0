#!/usr/bin/env bash
# Prints the test areas a diff needs, one per line, for a workflow or a person:
#
#   scripts/ci/affected-areas.sh origin/main HEAD
#   ios=true
#   macos=false
#   packages=false
#
# The diff starts at the merge base, so commits that only <base> has don't count.
# A path no rule knows needs every area. Rules are tested in test_ci_scripts.py.
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "usage: $0 <base> <head>" >&2
    exit 2
fi

ios=false
macos=false
packages=false

# --no-renames lists both ends of a move. A name git still quotes matches no rule: every area.
files="$(git -c core.quotePath=false diff --name-only --no-renames "$1...$2")"

while IFS= read -r file; do
    case "$file" in
        "") ;;
        # Bundled with the package or its tests, whatever the file type.
        Packages/*/Resources/* | Packages/*/TestFixtures/*) ios=true macos=true packages=true ;;
        *.md | docs/*) ;;
        # The unit-test build also compiles the app's UI-test target.
        NetMonitor-iOS/* | Tests/NetMonitor-iOSTests/* | Tests/NetMonitor-iOSUITests/*) ios=true ;;
        NetMonitor-macOS/* | Tests/NetMonitor-macOSTests/* | Tests/NetMonitor-macOSUITests/*) macos=true ;;
        scripts/ci/* | scripts/coverage/*) ios=true macos=true packages=true ;;
        scripts/* | .factory/* | .githooks/* | Tests/Fixtures-source/*) ;;
        # Packages, Shared, Tests/Shared, project.yml, lockfiles, workflows and anything unknown.
        *) ios=true macos=true packages=true ;;
    esac
done <<<"$files"

echo "ios=$ios"
echo "macos=$macos"
echo "packages=$packages"
