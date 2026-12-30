#!/bin/bash
# Runs the tests of the iPhone app. They're about what doesn't need a phone, so they run on the Mac, in seconds and without a simulator.
# What the app shares with the Mac app is tested in Packages/TorrentKit, and iOS/UITests needs a simulator: see iOS/README.md.
#
# Usage: Scripts/test-ios-ci.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Sources/Swirl" "$work/Tests/SwirlTests"
# What's tested. A test for something else needs its file here too.
cp "$root/iOS/App/Feel/HapticPlan.swift" "$root/Shared/SharedContainer.swift" \
  "$root/App/Integration/Updates/ReleaseChecker.swift" "$root/App/Views/Intro/ArrowThrow.swift" "$work/Sources/Swirl/"
cp "$root"/iOS/Tests/*.swift "$work/Tests/SwirlTests/"
cat > "$work/Package.swift" <<'END'
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Swirl", platforms: [.macOS(.v26)],
  targets: [.target(name: "Swirl"), .testTarget(name: "SwirlTests", dependencies: ["Swirl"])])
END
xcrun swift test --package-path "$work" 2>&1 | tee "$work/tests.log"
if grep -E "warning:" "$work/tests.log"; then echo "✗ There are warnings." >&2; exit 1; fi
# Finding no tests isn't a success.
grep -qE "Executed [1-9][0-9]* tests?, with 0 failures" "$work/tests.log"
echo "✓ Tests passed"
