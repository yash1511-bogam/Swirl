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
# What's tested. A test for something else needs its file here too. The release comes from the engine, and is the only file of it
# that's needed: the engine's own tests check it as well, in Packages/TorrentKit.
cp "$root/iOS/App/Feel/HapticPlan.swift" "$root/Shared/SharedContainer.swift" "$root/Shared/SharedServers.swift" "$root/iOS/App/Integration/UpdateHandOver.swift" "$root/iOS/Shared/SharedInbox.swift" \
  "$root/Packages/TorrentKit/Sources/TorrentEngine/Updates/SwirlRelease.swift" "$root/App/Views/Intro/ArrowThrow.swift" "$work/Sources/Swirl/"
# Tests that need the engine, its other modules or the widgets run with the app in the simulator (the target Swirl Tests).
for file in "$root"/iOS/Tests/*.swift; do
  grep -qE '^(@testable )?import (TorrentCore|TorrentEngine|CloudStorage|MediaKit|DownloadKit|NetworkRoute|RemoteKit|RemoteModel|WidgetKit)$' "$file" || cp "$file" "$work/Tests/SwirlTests/"
done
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
