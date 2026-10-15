#!/bin/sh
# Builds Sources/Data/Layers.swift with a small driver and runs it.
# Run: Tests/LayersCheck/run.sh [<dir with exported layers>]
#      (the optional directory, e.g. Layers/ after Scripts/export-layers.py,
#      also decodes and converts the real layer files)
set -e
here="$(cd "$(dirname "$0")" && pwd)"
out="${TMPDIR:-/tmp}/chizu-layers-check"
mkdir -p "$out"
xcrun swiftc -O -parse-as-library -module-name LayersCheck -o "$out/layers-check" \
    "$here/../../Sources/Data/Layers.swift" "$here/main.swift"
"$out/layers-check" "$@"
