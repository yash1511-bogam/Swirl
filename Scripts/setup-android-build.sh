#!/bin/bash
# Installs what building Swirl for Android needs besides a JDK and the Android SDK, for this user only: the Swift
# toolchain from swift.org, the Swift SDK for Android and Android's NDK. What's already there is kept. It downloads
# about 3 GB and takes 12 GB of space.
#
# Usage: Scripts/setup-android-build.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
SWIFT=$(sed -n 's/^SWIFT=//p' "$root/Android/Bridge/build.sh")
SWIFT_ANDROID=02cbb6152920de71709c135d21e4b6797ee136825f834ed68396246f4a20f770
NDK=r30
NDK_SHA1=c060be96767eefbb8e0a27796d6f43115fc1a0c4

toolchain="$HOME/Library/Developer/Toolchains/swift-$SWIFT-RELEASE.xctoolchain"
kits="$HOME/Library/org.swift.swiftpm/swift-sdks"
kit="$kits/swift-$SWIFT-RELEASE_android.artifactbundle"
ndk="$HOME/Library/Android/ndk/android-ndk-$NDK"
site="https://download.swift.org/swift-$SWIFT-release"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
get() { curl --fail --silent --show-error --location --retry 3 --output "$1" "$2"; }

swift() {
  [ ! -e "$toolchain" ] || return 0
  get "$work/swift.pkg" "$site/xcode/swift-$SWIFT-RELEASE/swift-$SWIFT-RELEASE-osx.pkg"
  # Signed by Swift's own team, and checked by Apple.
  signature=$(pkgutil --check-signature "$work/swift.pkg")
  grep -q 'Developer ID Installer: Swift Open Source (V9AUD2URP3)' <<< "$signature"
  installer -pkg "$work/swift.pkg" -target CurrentUserHomeDirectory > /dev/null
  rm "$work/swift.pkg"
  echo "Swift $SWIFT"
}
ndk() {
  [ ! -e "$ndk/source.properties" ] || return 0
  get "$work/ndk.zip" "https://dl.google.com/android/repository/android-ndk-$NDK-darwin.zip"
  echo "$NDK_SHA1  $work/ndk.zip" | shasum --check --quiet
  mkdir -p "$(dirname "$ndk")"
  unzip -q "$work/ndk.zip" -d "$(dirname "$ndk")"
  rm "$work/ndk.zip"
  echo "NDK $NDK"
}
# Beside each other, since they mostly wait for the network.
swift & first=$!
ndk & second=$!
wait $first
wait $second

if [ ! -e "$kit" ]; then
  "$toolchain/usr/bin/swift" sdk install "$site/android-sdk/swift-$SWIFT-RELEASE/swift-$SWIFT-RELEASE_android.artifactbundle.tar.gz" --checksum $SWIFT_ANDROID
  # Links the NDK's headers and libraries into it.
  ANDROID_NDK_HOME="$ndk" "$kit/swift-android/scripts/setup-android-sdk.sh"
fi
echo "Ready: $toolchain, $kit, $ndk"
