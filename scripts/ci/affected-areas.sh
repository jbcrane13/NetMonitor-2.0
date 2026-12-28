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

# Split on newlines in the shell itself: a here-string needs a temporary file, and when that
# can't be made the loop is skipped and every area reads false.
set -f
IFS=$'\n'
for file in $files; do
    case "$file" in
        # Markdown in these folders counts too: the widget bundles its AGENTS.md. The unit-test
        # build also compiles the app's UI-test target.
        NetMonitor-iOS/* | Tests/NetMonitor-iOSTests/* | Tests/NetMonitor-iOSUITests/*) ios=true ;;
        NetMonitor-macOS/* | Tests/NetMonitor-macOSTests/* | Tests/NetMonitor-macOSUITests/*) macos=true ;;
        Tests/Fixtures-source/*) ;;
        Packages/* | Shared/* | Tests/*) ios=true macos=true packages=true ;;
        *.md | docs/*) ;;
        scripts/ci/* | scripts/coverage/*) ios=true macos=true packages=true ;;
        scripts/* | .factory/* | .githooks/*) ;;
        # CI builds the committed project, and no check proves it matches `xcodegen generate`, so
        # an edit to it can change any target.
        NetMonitor-2.0.xcodeproj/*) ios=true macos=true packages=true ;;
        # project.yml, lockfiles, workflows and anything unknown.
        *) ios=true macos=true packages=true ;;
    esac
done

echo "ios=$ios"
echo "macos=$macos"
echo "packages=$packages"
