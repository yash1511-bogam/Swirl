#!/bin/bash
# Builds the command line `swirl` (Server/CommandLine, Docs/SERVER.md "The command line") for Apple silicon, and puts it into a
# Mac app as Contents/Helpers/swirl, where it comes, and updates, with the app. It reads the app's version from there.
#
# It isn't signed here: the scripts that sign the app sign it too, from the inside out and with the app's identity
# (package-ci.sh ad hoc, package-release.sh with the Developer ID), so run it on the app before they sign.
#
# Usage: Scripts/build-command-line.sh path/to/Swirl.app
set -euo pipefail

app="${1:?Usage: $0 path/to/Swirl.app}"
[[ -f "$app/Contents/Info.plist" ]] || { echo "error: $app is not an app bundle" >&2; exit 2; }
# Like the app, it's only for Apple silicon, and SwiftPM builds for the Mac it runs on.
[ "$(uname -m)" = arm64 ] || { echo "error: the command line is built on a Mac with Apple silicon" >&2; exit 1; }
root=$(cd "$(dirname "$0")/.." && pwd -P)
# A build folder of its own, outside Server, so the package's own builds and tests don't share it.
# Without information for debugging, which would be taken out again below.
options=(--package-path "$root/Server" --scratch-path "$root/build/command-line" -c release -debug-info-format none)

echo "▸ Building the command line…"
# Nothing that ships may say where it was built: the sources go by their place in the repository.
xcrun swift build "${options[@]}" --product swirl \
  -Xswiftc -file-prefix-map -Xswiftc "$root=/swirl" -Xcc "-ffile-prefix-map=$root=/swirl"
program="$(xcrun swift build "${options[@]}" --show-bin-path)/swirl"
[ "$(lipo -archs "$program")" = arm64 ] || { echo "error: $program isn't for Apple silicon only" >&2; exit 1; }

mkdir -p "$app/Contents/Helpers"
helper="$app/Contents/Helpers/swirl"
# Without local symbols and the linker's notes for debugging, which name every object file, and so the folder it was built in.
strip -x -S -o "$helper" "$program"
chmod 755 "$helper"
if grep -qaF "$root" "$helper"; then echo "error: the command line contains the folder it was built in" >&2; exit 1; fi
echo "✓ ${helper#"$app"/} ($(du -h "$helper" | cut -f1 | tr -d ' '))"
