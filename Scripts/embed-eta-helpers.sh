#!/bin/sh
# Xcode build phase (Chizu target, macOS only): builds Sources/EtaHelper into
# one executable, then copies it into Chizu.app/Contents/Helpers as eta1 ...
# eta20, each ad-hoc signed with its own identifier com.herclyon.chizu.etaN.
#
# Why twenty: Apple rate-limits MKDirections ETA requests per code-signing
# identifier (BurstThrottler, 50 requests per 60 s window, keyed on
# "app:<identifier>"). Twenty identifiers give 1000 requests a minute: one
# ~400-point transit grid plus the refinement round. Keep COUNT in step with
# TransitReachService.helperCount and the phase's output paths. The app's
# own CodeSign step runs after this phase and does not re-sign nested code,
# so the identifiers survive.
#
# Can also run by hand: Scripts/embed-eta-helpers.sh <path/to/Chizu.app>
set -eu

COUNT=20
if [ $# -ge 1 ]; then
    app="$1"
    srcroot="$(cd "$(dirname "$0")/.." && pwd)"
    work="${TMPDIR:-/tmp}/chizu-eta-helper"
    archs="$(uname -m)"
    target_os="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
    sdk="$(xcrun --sdk macosx --show-sdk-path)"
else
    [ "${PLATFORM_NAME:-}" = macosx ] || { echo "eta helpers: skipped for ${PLATFORM_NAME:-unknown}"; exit 0; }
    app="$TARGET_BUILD_DIR/$WRAPPER_NAME"
    srcroot="$SRCROOT"
    work="$DERIVED_FILE_DIR/eta-helper"
    archs="$ARCHS"
    target_os="$MACOSX_DEPLOYMENT_TARGET"
    sdk="$SDKROOT"
fi

src="$srcroot/Sources/EtaHelper/main.swift"
mkdir -p "$work"
slices=""
for arch in $archs; do
    xcrun --sdk macosx swiftc -O -sdk "$sdk" -target "$arch-apple-macos$target_os" \
        -module-cache-path "$work/ModuleCache" -o "$work/eta-helper-$arch" "$src"
    slices="$slices $work/eta-helper-$arch"
done
# shellcheck disable=SC2086
xcrun lipo -create $slices -output "$work/eta-helper"

mkdir -p "$app/Contents/Helpers"
n=1
while [ $n -le $COUNT ]; do
    dest="$app/Contents/Helpers/eta$n"
    cp -f "$work/eta-helper" "$dest"
    codesign --force --sign - --identifier "com.herclyon.chizu.eta$n" "$dest"
    n=$((n + 1))
done
echo "eta helpers: $COUNT copies in $app/Contents/Helpers"
