#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

frameworks="$(xcode-select -p)/Library/Frameworks"
out=$(mktemp -d "${EYEBUILD_DIR:-${TMPDIR:-/tmp}}/SwiftalCanvas.XXXXXX")
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 6 -F "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" \
    SwiftalPreviewExtension/*.swift Tests/main.swift -o "$out/check"
"$out/check"
swift build --package-path Example --scratch-path "$out/example"
