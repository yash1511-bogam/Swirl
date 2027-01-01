#!/bin/bash
# Builds Swirl for iPhone and iPad and packages it as an .ipa, without an Apple Developer account. GitHub Actions
# runs this for every push to main; it works the same on a Mac.
#
# An iPhone only opens apps that are signed for it. This one is signed ad hoc, which no iPhone accepts as it is, but
# which keeps the entitlements where tools like AltStore and Sideloadly look for them when they sign it again with a
# person's own Apple Account.
#
# Usage: Scripts/package-ios-ci.sh <build-number> [output-folder]
set -euo pipefail

number="${1:?Usage: $0 <build-number> [output-folder]}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
work="$root/build/ci-ios"
output="${2:-$work/output}"
version=$("$root/Scripts/version.sh" "$number")
name="Swirl-$version-ios.ipa"
rm -rf "$work/staging" "$output"
mkdir -p "$output"

echo "▸ Preparing Python, yt-dlp and FFmpeg…"
"$root/Scripts/mobile-tools/prepare.sh" ios
# FTP links it: see Package.swift. Nothing happens while it's ready.
"$root/Scripts/build-curl.sh"

echo "▸ Building (Release, for devices)…"
xcodebuild build \
  -project "$root/iOS/Swirl.xcodeproj" \
  -scheme Swirl \
  -configuration Release \
  -destination generic/platform=iOS \
  -derivedDataPath "$work/derived" \
  -jobs "${JOBS:-$(sysctl -n hw.ncpu)}" \
  CODE_SIGNING_ALLOWED=NO \
  CURRENT_PROJECT_VERSION="$number" MARKETING_VERSION="$version" \
  COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$root/build/cache" \
  COMPILATION_CACHE_LIMIT_SIZE=1G \
  -quiet

echo "▸ Signing, from the inside out…"
app="$work/staging/Payload/Swirl.app"
mkdir -p "$work/staging/Payload"
ditto "$work/derived/Build/Products/Release-iphoneos/Swirl.app" "$app"
for framework in "$app"/Frameworks/*.framework; do codesign --force --sign - --timestamp=none "$framework"; done
for item in "$app"/PlugIns/*.appex; do
  codesign --force --sign - --timestamp=none --generate-entitlement-der --entitlements "$root/iOS/Swirl.entitlements" "$item"
done
# Only the app reads the Wi-Fi's name, so only it has that entitlement.
codesign --force --sign - --timestamp=none --generate-entitlement-der --entitlements "$root/iOS/SwirlApp.entitlements" "$app"

echo "▸ Checking…"
codesign --verify --deep --strict "$app"
for item in "$app" "$app"/PlugIns/*.appex; do
  [ "$(plutil -extract CFBundleShortVersionString raw "$item/Info.plist")" = "$version" ]
  [ "$(plutil -extract CFBundleVersion raw "$item/Info.plist")" = "$number" ]
  program="$item/$(plutil -extract CFBundleExecutable raw "$item/Info.plist")"
  [ "$(lipo -archs "$program")" = arm64 ]
  grep -q 'platform IOS$' <<< "$(xcrun vtool -show-build "$program")"
  # Read into a variable first: with pipefail, a grep that stops early would make codesign fail.
  entitlements=$(codesign -d --entitlements - --xml "$item" 2> /dev/null)
  grep -q group.app.bitrig.swirl <<< "$entitlements"
done
for part in SwirlTools Python FFmpeg; do [ -e "$app/Frameworks/$part.framework/$part" ]; done
[ -e "$app/Tools/modules.zip" ]
# Nothing that ships may say whose Mac it was made on. On GitHub's machines, the home folder is the one that Python's makers used too.
private=$HOME
[ -z "${CI:-}" ] || private=$root
if grep -rlaF "$private" "$app"; then echo "✗ These files contain $private." >&2; exit 1; fi

echo "▸ Creating ${name}…"
# The same app gives the same file, so that others can build it again and compare (Docs/RELEASE.md, "Building it again"): every entry
# has the commit's date, they come in the same order, nobody else may write them, and the zip leaves out this Mac's users and times (-X).
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$root" log -1 --format=%ct 2> /dev/null || echo 315532800)}
moment=$(TZ=UTC date -r "$epoch" +%Y%m%d%H%M.%S)
(cd "$work/staging" && chmod -R go-w Payload && find Payload -exec env TZ=UTC touch -h -t "$moment" {} + \
  && find Payload | LC_ALL=C sort | TZ=UTC zip -qXy -9 -@ "$output/$name")
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")
echo "$version" > "$output/version"
echo "✓ $output/$name ($(du -h "$output/$name" | cut -f1 | tr -d ' '))"
