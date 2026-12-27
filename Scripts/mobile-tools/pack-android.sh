#!/bin/bash
# Puts yt-dlp, Python and FFmpeg into the Android app, all named like libraries: Android only unpacks those, and only
# runs programs from where it unpacked them. Run fetch.sh and build-ffmpeg.sh before.
#
# Usage: Scripts/mobile-tools/pack-android.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
here="$root/Scripts/mobile-tools"
vendor="$root/Vendor/Mobile"
out="$root/Android/app/src/main/jniLibs/arm64-v8a"
ndk=${ANDROID_NDK_HOME:-$HOME/Library/Android/ndk/android-ndk-r30}
llvm=$(echo "$ndk"/toolchains/llvm/prebuilt/*)
cc="$llvm/bin/aarch64-linux-android29-clang"
python=$(ls "$vendor/python-android/prefix/lib" | grep -E '^python3\.[0-9]+$')
library="$vendor/python-android/prefix/lib/$python"
flags="-O2 -fPIE -pie -Wall -Wl,-z,max-page-size=16384 -Wl,-rpath,\$ORIGIN"
mkdir -p "$out"

$cc $flags -I"$vendor/python-android/prefix/include/$python" "$here/launcher.c" -L"$vendor/python-android/prefix/lib" "-l$python" -o "$out/libytdlp.so"
$cc $flags "$here/javascript.c" -o "$out/libqjs.so"
for name in "lib$python" libssl_python libcrypto_python; do "$llvm/bin/llvm-strip" -o "$out/$name.so" "$vendor/python-android/prefix/lib/$name.so"; done
rm -f "$out"/libpy.*.so
for file in "$library"/lib-dynload/*.so; do
  name=$(basename "$file" | cut -d. -f1)
  case $name in _test*|xx*|_ctypes_test|_sqlite3|_xxtestfuzz|_lsprof|_remote_debugging|syslog|resource) continue ;; esac
  "$llvm/bin/llvm-strip" -o "$out/libpy.$name.so" "$file"
done
"${PYTHON_HOST:-python3}" -I "$here/modules.py" "$library" "$vendor/sources/yt-dlp" "$(cat "$vendor/sources/yt-dlp.version")" "$out/libmodules.so"
[ ! -e "$vendor/android/libffmpeg.so" ] || cp "$vendor/android/libffmpeg.so" "$out/"
# Nothing that ships may say whose Mac it was made on. On GitHub's machines, the home folder is the one that Python's makers used too.
private=$HOME
[ -z "${CI:-}" ] || private=$root
if grep -rlaF "$private" "$out" --exclude=libSwirlBridge.so; then echo "error: these files contain $private" >&2; exit 1; fi
du -sh "$out" | cut -f1
