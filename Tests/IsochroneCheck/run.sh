#!/bin/sh
# Builds the Foundation-only isochrone code with a small driver and runs it.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
out="${TMPDIR:-/tmp}/chizu-isochrone-check"
xcrun swiftc -o "$out" "$here/../../Sources/Data/Isochrone.swift" "$here/main.swift"
"$out" "$here/Fixtures" "$@"
