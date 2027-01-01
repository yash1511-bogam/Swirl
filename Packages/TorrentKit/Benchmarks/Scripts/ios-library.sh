#!/bin/bash
# Puts a library of paused transfers into the iPhone app on a simulator, so that iOS/UITests/PerformanceTests measure opening
# and scrolling as many transfers as the Mac's cold start does. The app has to be on the simulator already: build it for
# testing, or run it once from Xcode. Its own library is replaced, so use a simulator that's only for this.
#
# Usage: Packages/TorrentKit/Benchmarks/Scripts/ios-library.sh [count] [simulator]   (default: 5000, booted)
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd -P)
count=${1:-5000}
device=${2:-booted}
bundle=app.bitrig.swirl.ios

container=$(xcrun simctl get_app_container "$device" "$bundle" data)
library="$container/Library/Application Support/Swirl"

xcrun swift build -c release --package-path "$here" --product swirl-bench
bench="$(xcrun swift build -c release --package-path "$here" --show-bin-path)/swirl-bench"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Where the app keeps downloads, so that the paths in the library are its own.
"$bench" library --count "$count" --output "$work" --download-dir "$container/Documents"

xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
mkdir -p "$library"
rm -f "$library/Library.sqlite-wal" "$library/Library.sqlite-shm"
cp "$work/Library.sqlite" "$library/Library.sqlite"
echo "✓ $count transfers in the app on $device. Now: xcodebuild test -project iOS/Swirl.xcodeproj -scheme Swirl -configuration Release \\"
echo "    -destination 'platform=iOS Simulator,id=…' -only-testing:'Swirl UI Tests/PerformanceTests' TEST_RUNNER_SWIRL_LIBRARY=$count"
