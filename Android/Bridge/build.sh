#!/bin/bash
# Builds libSwirlBridge.so for arm64 phones and puts it where the app's Gradle build picks it up.
#
# Needs the Swift toolchain, the Swift SDK for Android and the NDK in matching versions: see README.md.
# Usage: Android/Bridge/build.sh [debug|release]
set -euo pipefail

SWIFT=6.4.4
configuration=${1:-release}
root=$(cd "$(dirname "$0")/../.." && pwd -P)
export SWIRL_ANDROID=1 ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-$HOME/Library/Android/ndk/android-ndk-r30}
# Swift looks at this one first, and it may be set to another version.
export ANDROID_NDK_ROOT=$ANDROID_NDK_HOME
toolchain=${SWIFT_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-$SWIFT-RELEASE.xctoolchain}
sdk="$HOME/Library/org.swift.swiftpm/swift-sdks/swift-$SWIFT-RELEASE_android.artifactbundle"
llvm=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*)
out="$root/Android/app/src/main/jniLibs/arm64-v8a"
for needed in "$toolchain" "$sdk" "$llvm"; do
  [ -e "$needed" ] || { echo "error: $needed is missing. See Android/Bridge/README.md." >&2; exit 1; }
done

"$toolchain/usr/bin/swift" build --package-path "$root/Android/Bridge" --scratch-path "$root/build/android-bridge" \
  --swift-sdk aarch64-unknown-linux-android29 --static-swift-stdlib -c "$configuration" -j "${JOBS:-4}" \
  -Xswiftc -file-prefix-map -Xswiftc "$HOME=~" -Xcc "-ffile-prefix-map=$HOME=~"
library=$(find "$root/build/android-bridge" -name libSwirlBridge.so -type f -ipath "*$configuration*" -print0 | xargs -0 ls -t | head -1)
mkdir -p "$out"
if [ "$configuration" = release ]; then
  "$llvm/bin/llvm-strip" --strip-unneeded -o "$out/libSwirlBridge.so" "$library"
  # Nothing that ships may say whose Mac it was made on.
  if grep -qaF "$HOME" "$out/libSwirlBridge.so"; then echo "error: the library contains the path of your home folder" >&2; exit 1; fi
else
  cp "$library" "$out/libSwirlBridge.so"
fi
cp "$llvm/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" "$out/"
ls -lh "$out" | awk 'NR > 1 { print $5, $9 }'
