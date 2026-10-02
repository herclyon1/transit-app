#!/bin/sh
# Builds the Foundation-only transit code (grid, refinement, marching squares,
# quota ledger) with a small driver and runs it. Makes no Apple queries.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
out="${TMPDIR:-/tmp}/chizu-transit-check"
xcrun swiftc -o "$out" "$here/../../Sources/Data/Isochrone.swift" "$here/../../Sources/Data/TransitData.swift" "$here/main.swift"
"$out" "$@"
