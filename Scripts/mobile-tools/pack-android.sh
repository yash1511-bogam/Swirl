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
# FFmpeg and yt-dlp run in isolated processes: these stand in for them, and the other one starts them there.
$cc $flags "$here/sandbox.c" -o "$out/libffmpegsandbox.so"
$cc $flags "$here/ytdlp-sandbox.c" -o "$out/libytdlpsandbox.so"
$cc -O2 -fPIC -shared -Wall -Wl,-z,max-page-size=16384 "$here/toolsandbox.c" -o "$out/libtoolsandbox.so"
for name in "lib$python" libssl_python libcrypto_python; do "$llvm/bin/llvm-strip" -o "$out/$name.so" "$vendor/python-android/prefix/lib/$name.so"; done
rm -f "$out"/libpy.*.so
for file in "$library"/lib-dynload/*.so; do
  name=$(basename "$file" | cut -d. -f1)
  # Tests, and what only Python's own tools for people use: the terminal, its databases, subinterpreters and statistics.
  case $name in _test*|xx*|_ctypes_test|_sqlite3|_xxtestfuzz|_lsprof|_remote_debugging|syslog|resource|_curses*|readline|_dbm|_gdbm|_interp*|_statistics|cmath) continue ;; esac
  "$llvm/bin/llvm-strip" -o "$out/libpy.$name.so" "$file"
done
"${PYTHON_HOST:-python3}" -I "$here/modules.py" "$library" "$vendor/sources/yt-dlp" "$(cat "$vendor/sources/yt-dlp.version")" "$out/libmodules.so" \
  "$here/swirl_isolated.py"
[ ! -e "$vendor/android/libffmpeg.so" ] || cp "$vendor/android/libffmpeg.so" "$out/"
# Without it, FFmpeg can't start in its isolated process.
if [ -e "$out/libffmpeg.so" ] && ! "$llvm/bin/llvm-readelf" -d "$out/libffmpeg.so" | grep -q 'RUNPATH.*\$ORIGIN'; then
  echo "error: libffmpeg.so doesn't look for its libraries next to it" >&2
  exit 1
fi
# Nothing that ships may say whose Mac it was made on. On GitHub's machines, the home folder is the one that Python's makers used too.
private=$HOME
[ -z "${CI:-}" ] || private=$root
if grep -rlaF "$private" "$out" --exclude=libSwirlBridge.so; then echo "error: these files contain $private" >&2; exit 1; fi
du -sh "$out" | cut -f1
