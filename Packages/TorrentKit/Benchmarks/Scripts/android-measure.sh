#!/bin/bash
# Measures the Android app on a phone or an emulator through adb: cold starts, frames while the list scrolls, memory, the
# processor while it sits still, and on a phone the battery. With --library, a library of paused transfers goes in first
# (only a debuggable build allows that), so that it opens and scrolls as many transfers as the Mac's cold start has. With
# --blocklist, the app's own test loads a blocklist of a million ranges and says how long it took: install it first
# with ./gradlew :app:installDebug :app:installDebugAndroidTest in Android.
#
# Frames and the battery need a real phone: an emulator has neither its GPU nor a battery.
#
# Usage: Packages/TorrentKit/Benchmarks/Scripts/android-measure.sh [--library COUNT] [--blocklist] [--serial ID] [--output FILE]
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd -P)
root=$(cd "$here/../../.." && pwd -P)
count=""
arguments=()
while [ $# -gt 0 ]; do
  case "$1" in
    --library) count="$2"; shift 2 ;;
    *) arguments+=("$1"); shift ;;
  esac
done

xcrun swift build -c release --package-path "$here" --product swirl-bench
bench="$(xcrun swift build -c release --package-path "$here" --show-bin-path)/swirl-bench"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ -n "$count" ]; then
  # The paths are the device's: the transfers are paused, so nothing is looked for there.
  "$bench" library --count "$count" --output "$work" --download-dir /storage/emulated/0/Download/Swirl
  arguments+=(--library "$work/Library.sqlite")
fi
mkdir -p "$root/build/benchmarks"
"$bench" android --output "$root/build/benchmarks/android.json" --commit "$(git -C "$root" rev-parse HEAD 2>/dev/null || echo unknown)" \
  ${arguments[@]+"${arguments[@]}"}
