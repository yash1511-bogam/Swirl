#!/bin/bash
# Makes the pictures for the App Store, the Mac App Store and Google Play from the screens in build/store.
#
# Usage: Scripts/store/render.sh [all | part of a set's name in listing.json]
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
program="$root/build/store/render"
font="$root/Vendor/Fonts/Roboto.ttf"
if [ ! -e "$font" ]; then
  mkdir -p "$(dirname "$font")"
  curl --fail --silent --show-error --location --output "$font" "https://raw.githubusercontent.com/google/fonts/main/ofl/roboto/Roboto%5Bwdth%2Cwght%5D.ttf"
fi
mkdir -p "$root/build/store"
if [ ! -x "$program" ] || [ "$root/Scripts/store/Render.swift" -nt "$program" ] || [ "$root/Shared/LayeredArrow.swift" -nt "$program" ]; then
  xcrun swiftc -O -parse-as-library -o "$program" "$root/Shared/LayeredArrow.swift" "$root/Scripts/store/Render.swift"
fi
"$program" "$root" "${1:-all}" "$font"
