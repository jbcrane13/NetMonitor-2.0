#!/usr/bin/env bash
# Installs the pinned SwiftFormat release binary for CI (#731). An unpinned
# `brew install swiftformat` picked up a release with a new rule and turned Lint red.
# To bump: change VERSION and SHA256 together (shasum -a 256 swiftformat.zip from the
# tagged release), and fix what the new version flags in the same PR.
set -euo pipefail

VERSION="0.64.8"
SHA256="0e72c4bbd35c795723fcb1d9baf672eecac1a9569fed1bd8afc2f79f0c0ce67b"

dir="${RUNNER_TEMP:-$(mktemp -d)}/swiftformat-$VERSION"
mkdir -p "$dir"
curl -fsSL --retry 3 -o "$dir/swiftformat.zip" \
    "https://github.com/nicklockwood/SwiftFormat/releases/download/$VERSION/swiftformat.zip"
echo "$SHA256  $dir/swiftformat.zip" | shasum -a 256 -c -
unzip -oq "$dir/swiftformat.zip" -d "$dir"
chmod +x "$dir/swiftformat"

installed="$("$dir/swiftformat" --version)"
if [[ "$installed" != "$VERSION" ]]; then
    echo "::error::SwiftFormat reports $installed, expected $VERSION"
    exit 1
fi

# Later steps of the job find it first on PATH.
if [[ -n "${GITHUB_PATH:-}" ]]; then
    echo "$dir" >> "$GITHUB_PATH"
fi
echo "SwiftFormat $installed installed at $dir"
