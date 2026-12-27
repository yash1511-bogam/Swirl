#!/bin/bash
# Runs the tests of the iPhone app in the simulator. What it shares with the Mac app is tested in Packages/TorrentKit.
#
# Usage: Scripts/test-ios-ci.sh [simulator's identifier]
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
device="${1:-$(xcrun simctl list devices available -j | python3 -I -c '
import json, sys
phones = [(runtime, phone["udid"]) for runtime, all in json.load(sys.stdin)["devices"].items() if ".iOS-" in runtime
          for phone in all if phone["name"].startswith("iPhone")]
print(max(phones, key=lambda phone: [int(part) for part in phone[0].rsplit("iOS-", 1)[1].split("-")])[1])')}"
# These tests don't download videos, so the tools for that are left out.
xcodebuild test \
  -project "$root/iOS/Swirl.xcodeproj" \
  -scheme Swirl \
  "-only-testing:Swirl Tests" \
  -destination "id=$device" \
  -derivedDataPath "$root/build/ci-ios/tests" \
  -parallel-testing-enabled NO \
  -jobs "${JOBS:-$(sysctl -n hw.ncpu)}" \
  SWIRL_VIDEO_TOOLS=NO \
  COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$root/build/cache" \
  COMPILATION_CACHE_LIMIT_SIZE=1G \
  -quiet
echo "✓ Tests passed"
