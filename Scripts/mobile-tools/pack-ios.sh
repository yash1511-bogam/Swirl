#!/bin/bash
# Prepares what Video & Audio needs inside the iOS app: frameworks for Python, its modules written in C, FFmpeg and
# what runs them, and a zip with yt-dlp. iOS/Tools/embed.sh copies them into the app. Run fetch.sh and build-ffmpeg.sh
# before.
#
# Usage: Scripts/mobile-tools/pack-ios.sh ios|sim
set -euo pipefail
platform=$1
root=$(cd "$(dirname "$0")/../.." && pwd -P)
here="$root/Scripts/mobile-tools"
vendor="$root/Vendor/Mobile"
out="$vendor/$platform/app"
if [ $platform = ios ]; then
  sdk=iphoneos target=arm64-apple-ios26.0 slice=ios-arm64
else
  sdk=iphonesimulator target=arm64-apple-ios26.0-simulator slice=ios-arm64_x86_64-simulator
fi
python="$vendor/python-ios/Python.xcframework"
version=$(ls "$python/lib" | grep -E '^python3\.[0-9]+$')
sysroot=$(xcrun --sdk $sdk --show-sdk-path)
rm -rf "$out"
mkdir -p "$out/Frameworks" "$out/Tools"

framework() { # binary name
  local folder="$out/Frameworks/$2.framework"
  mkdir -p "$folder"
  if [ "$(lipo -archs "$1")" = arm64 ]; then cp "$1" "$folder/$2"; else lipo "$1" -thin arm64 -output "$folder/$2"; fi
  "$here/framework-info.sh" "$2" $platform > "$folder/Info.plist"
}
framework "$python/$slice/Python.framework/Python" Python
for file in "$python/$slice"/lib-arm64/"$version"/lib-dynload/*.so; do
  name=$(basename "$file" | cut -d. -f1)
  # Tests, and what only Python's own tools for people use: the terminal, its databases, subinterpreters and statistics.
  case $name in _test*|xx*|_ctypes_test|_sqlite3|_lsprof|_remote_debugging|syslog|resource|_curses*|readline|_dbm|_gdbm|_interp*|_statistics|cmath) continue ;; esac
  framework "$file" "py-$name"
done
cp -R "$vendor/$platform/FFmpeg.framework" "$out/Frameworks/"

mkdir -p "$out/Frameworks/SwirlTools.framework"
xcrun --sdk $sdk clang -target $target -isysroot "$sysroot" -Os -Wall -Werror=implicit-function-declaration -fvisibility=hidden -dynamiclib \
  -I"$python/$slice/Python.framework/Headers" "$here/inside.c" -F"$out/Frameworks" -framework Python -framework FFmpeg -framework JavaScriptCore \
  -Wl,-rpath,@loader_path/.. -install_name @rpath/SwirlTools.framework/SwirlTools -o "$out/Frameworks/SwirlTools.framework/SwirlTools"
"$here/framework-info.sh" SwirlTools $platform > "$out/Frameworks/SwirlTools.framework/Info.plist"

"${PYTHON_HOST:-python3}" -I "$here/modules.py" "$python/lib/$version" "$vendor/sources/yt-dlp" "$(cat "$vendor/sources/yt-dlp.version")" \
  "$out/Tools/modules.zip" "$here/inside.py"
# yt-dlp only believes in tools whose files exist. These stand for the ones inside SwirlTools.framework: see inside.py.
mkdir -p "$out/Tools/js"
for name in ffmpeg js/qjs; do echo "Built into SwirlTools.framework" > "$out/Tools/$name"; done
# The certificates macOS trusts, which are Mozilla's. iOS doesn't give programs its own.
cp /etc/ssl/cert.pem "$out/Tools/cacert.pem"
# Nothing that ships may say whose Mac it was made on. On GitHub's machines, the home folder is the one that Python's makers used too.
private=$HOME
[ -z "${CI:-}" ] || private=$root
if grep -rlaF "$private" "$out"; then echo "error: these files contain $private" >&2; exit 1; fi
du -sh "$out/Frameworks" "$out/Tools"
