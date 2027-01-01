#!/bin/bash
# Builds Swirl for Apple silicon and packages it as a disk image, without an Apple Developer
# account. GitHub Actions runs this for every push to main; it works the same on a Mac.
#
# The app is signed ad hoc, which Apple silicon needs, but not notarized. For a notarized release,
# use package-release.sh.
#
# sign-feed.sh comes next. It writes the feed that lets installed copies update themselves.
#
# Usage: Scripts/package-ci.sh <build-number> [output-folder]
set -euo pipefail

number="${1:?Usage: $0 <build-number> [output-folder]}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
output="${2:-$root/build/ci/output}"
work="$root/build/ci"
products="$work/derived/Build/Products/Release"
# What people see. Updates go by the build number, which has to keep rising.
version=$("$root/Scripts/version.sh" "$number")
rm -rf "$work/staging" "$output"
mkdir -p "$output"

# Compiled code is cached by content in build/cache, so a fresh checkout only compiles what changed.
# The grep drops notes Xcode prints about having no particular Mac to run on, which building doesn't need.
echo "▸ Building (Release, arm64 only)…"
xcodebuild build \
  -project "$root/Swirl.xcodeproj" \
  -scheme Swirl \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$work/derived" \
  -clonedSourcePackagesDirPath "$root/build/packages" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CURRENT_PROJECT_VERSION="$number" MARKETING_VERSION="$version" \
  COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$root/build/cache" \
  COMPILATION_CACHE_LIMIT_SIZE=1G \
  -quiet 2> >(grep -v '\[MT\] IDE' >&2)

echo "▸ Removing Intel code…"
mkdir -p "$work/staging"
app="$work/staging/Swirl.app"
ditto "$products/Swirl.app" "$app"
"$root/Scripts/thin-arm64.sh" "$app"
# The command line comes inside, so that it's signed and updated with the app (Docs/BUILDING.md, "The command line on a Mac").
"$root/Scripts/build-command-line.sh" "$app"
helper="$app/Contents/Helpers/swirl"

# All of it gets the hardened runtime, which keeps other programs from putting code into the app. Xcode leaves that out
# without a developer account.
echo "▸ Signing, from the inside out…"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
service="$app/Contents/XPCServices/Swirl Media Service.xpc"
for item in "$service" "$app"/Contents/PlugIns/*.appex "$sparkle"/Versions/B/XPCServices/*.xpc "$sparkle/Versions/B/Autoupdate" \
  "$sparkle/Versions/B/Updater.app" "$sparkle"; do
  codesign --force --sign - --options runtime --preserve-metadata=entitlements "$item"
done
# The command line has no entitlements. Its identifier stays from version to version, as the keychain knows it by that.
codesign --force --sign - --options runtime --identifier app.bitrig.swirl.command-line "$helper"
# Frameworks have to come from the same developer as the app, which nobody can tell without an account. So this app may load
# its Sparkle all the same.
codesign -d --entitlements - --xml "$app" > "$work/entitlements.plist" 2> /dev/null
plutil -replace 'com\.apple\.security\.cs\.disable-library-validation' -bool YES "$work/entitlements.plist"
codesign --force --sign - --options runtime --entitlements "$work/entitlements.plist" "$app"

echo "▸ Checking…"
codesign --verify --deep --strict "$app"
for item in "$app" "$service" "$app"/Contents/PlugIns/*.appex "$sparkle" "$helper"; do
  about=$(codesign -d --verbose=2 "$item" 2>&1)
  grep -q 'flags=.*runtime' <<< "$about" || { echo "✗ No hardened runtime: $item" >&2; exit 1; }
done
"$root/Scripts/verify-arm64.sh" "$app" | tail -5
tools="$service/Contents/Resources/Tools"
echo "  yt-dlp $("$tools/yt-dlp/yt-dlp_macos" --version), $("$tools/ffmpeg" -version | head -1 | cut -d' ' -f1-3)"

[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ]
[ "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" = "$number" ]
# It starts, and says the app's version, which it reads from the app around it.
[ "$("$helper" version)" = "$version" ] || { echo "✗ The command line doesn't say $version" >&2; exit 1; }
name="Swirl-$version-arm64.dmg"

echo "▸ Creating ${name}…"
"$root/Scripts/make-dmg.sh" "$app" "$output/$name"
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")

echo "$version" > "$output/version"
echo "✓ $output/$name ($(du -h "$output/$name" | cut -f1 | tr -d ' '))"
