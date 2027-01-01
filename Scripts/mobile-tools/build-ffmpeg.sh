#!/bin/bash
# Builds FFmpeg for phones from the same sources and with the same parts as Scripts/build-ffmpeg.sh.
#   android     a program, libffmpeg.so, that the app starts: Android only runs programs packed like libraries
#   ios, sim    FFmpeg.framework, with ffmpeg's own command line as a function, for a device or the simulator
# The result is kept in Vendor/Mobile/<platform>. It takes several minutes for each.
#
# Usage: Scripts/mobile-tools/build-ffmpeg.sh android|ios|sim
set -euo pipefail

platform=$1
root=$(cd "$(dirname "$0")/../.." && pwd -P)
out="$root/Vendor/Mobile/$platform"
stamp=$(cat "$root/Scripts/build-ffmpeg.sh" "$root/Scripts/requirements/ffmpeg.txt" "$0" "$root"/Scripts/mobile-tools/ffmpeg-inside.* "$root"/Scripts/mobile-tools/ffmpeg-sandbox.* | shasum -a 256 | cut -c1-16)
[ "$(cat "$out/version" 2>/dev/null || true)" = "$stamp" ] && exit 0

# The versions, checksums and formats are the Mac's.
eval "$(sed -n '/^FFMPEG=/,/^"$/p' "$root/Scripts/build-ffmpeg.sh")"
sources="$root/Vendor/Mobile/sources"
mkdir -p "$sources"
# Named after what's built and the same on every Mac, as for Scripts/build-ffmpeg.sh, because FFmpeg keeps the folder in what it builds.
work="/tmp/ffmpeg-$platform-$stamp"
rm -rf "$work"
mkdir -m 700 "$work"
# Some steps write everything into a log. What went wrong has to be said here all the same.
exec 3>&2
finish() {
  status=$?
  if [ $status != 0 ]; then
    for log in "$work"/*.log; do if [ -s "$log" ]; then echo "── $(basename "$log")" && tail -25 "$log"; fi; done >&3
    echo "error: building FFmpeg for $platform failed" >&3
  fi
  rm -rf "$work"
  exit $status
}
trap finish EXIT
# The codecs rarely change, so they're kept, unlike FFmpeg itself.
prefix="$root/Vendor/Mobile/libs-$platform"
jobs=${JOBS:-4}
mkdir -p "$prefix/lib/pkgconfig"

echo "$SOURCES" | while read -r name sum url; do
  [ -n "$name" ] || continue
  if ! echo "$sum  $sources/$name" | shasum -a 256 --check --quiet > /dev/null 2>&1; then
    curl --fail --silent --show-error --location --retry 3 --output "$sources/$name" "$url"
    echo "$sum  $sources/$name" | shasum -a 256 --check --quiet || { echo "error: $name doesn't match its checksum" >&2; exit 1; }
  fi
done
unpack() { mkdir -p "$work/$1" && tar xf "$sources/$1".tar.* -C "$work/$1" --strip-components 1 && cd "$work/$1"; }

python3 -m venv "$work/tools"
"$work/tools/bin/pip" install --quiet --disable-pip-version-check --require-hashes --only-binary :all: --requirement "$root/Scripts/requirements/ffmpeg.txt"
export PATH="$work/tools/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_PATH="$prefix/lib/pkgconfig" PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"

# Each platform's compiler, and what its FFmpeg gets from the system.
base="-ffunction-sections -fdata-sections"
case $platform in
  android)
    ndk=${ANDROID_NDK_HOME:-$HOME/Library/Android/ndk/android-ndk-r30}
    llvm=$(echo "$ndk"/toolchains/llvm/prebuilt/*)
    export CC="$llvm/bin/aarch64-linux-android29-clang" CXX="$llvm/bin/aarch64-linux-android29-clang++"
    export AR="$llvm/bin/llvm-ar" RANLIB="$llvm/bin/llvm-ranlib" STRIP="$llvm/bin/llvm-strip" NM="$llvm/bin/llvm-nm" AS="$llvm/bin/aarch64-linux-android29-clang"
    host=aarch64-linux-android vpx=arm64-android-gcc system=android meson_system=android
    flags="$base -fPIC"
    # Newer phones may use memory pages of 16 KB.
    link="-Wl,--gc-sections -Wl,-z,max-page-size=16384 -pie"
    # TLS comes from the OpenSSL that Python for Android has with it.
    python="$root/Vendor/Mobile/python-android/prefix"
    [ -e "$python/include/openssl" ] || { echo "error: run fetch.sh first" >&2; exit 1; }
    mkdir -p "$prefix/ssl"
    for name in ssl crypto; do cp "$python/lib/lib${name}_python.so" "$prefix/ssl/lib$name.so"; done
    cp -R "$python/include/openssl" "$prefix/ssl/"
    printf 'Name: openssl\nVersion: 3.5.9\nDescription: From Python\nLibs: -L%s -lssl -lcrypto\nCflags: -I%s\n' "$prefix/ssl" "$prefix/ssl" \
      > "$prefix/lib/pkgconfig/openssl.pc"
    special="--target-os=android --enable-jni --enable-mediacodec --enable-pic --enable-openssl"
    encoders="h264_mediacodec,hevc_mediacodec" sound=aac ;;
  ios|sim)
    if [ $platform = ios ]; then sdk=iphoneos target=arm64-apple-ios26.0; else sdk=iphonesimulator target=arm64-apple-ios26.0-simulator; fi
    sysroot=$(xcrun --sdk $sdk --show-sdk-path)
    export CC="$(xcrun --find clang) -target $target -isysroot $sysroot" CXX="$(xcrun --find clang++) -target $target -isysroot $sysroot"
    export AR=$(xcrun --find ar) RANLIB=$(xcrun --find ranlib) STRIP=$(xcrun --find strip) NM=$(xcrun --find nm) AS="$CC"
    host=aarch64-apple-darwin vpx=arm64-darwin23-gcc system=darwin meson_system=darwin
    flags="$base" link="-Wl,-dead_strip"
    special="--target-os=darwin --enable-securetransport --enable-videotoolbox --enable-audiotoolbox --enable-bzlib --enable-iconv --enable-libxml2"
    encoders="h264_videotoolbox,hevc_videotoolbox" sound=aac,aac_at ;;
esac
static() { ./configure -q --host=$host --prefix="$prefix" --disable-shared CFLAGS="-O3 $flags" "$@" && make -sj"$jobs" install; }

dav1d() {
  unpack dav1d
  python3 - "$meson_system" "$flags" > cross.txt <<'END'
import os, shlex, sys
q = lambda v: "[" + ", ".join(repr(x) for x in shlex.split(v)) + "]"
print("[binaries]")
for name, key in (("c", "CC"), ("ar", "AR"), ("strip", "STRIP")):
    print(f"{name} = {q(os.environ[key])}")
print(f"[built-in options]\nc_args = {q(sys.argv[2])}")
print(f"[host_machine]\nsystem = '{sys.argv[1]}'\ncpu_family = 'aarch64'\ncpu = 'aarch64'\nendian = 'little'")
END
  env -u CC -u CXX -u AR -u STRIP -u NM -u AS -u RANLIB meson setup build --cross-file cross.txt --prefix="$prefix" --libdir=lib --buildtype=release \
    --default-library=static -Denable_tools=false -Denable_tests=false -Denable_examples=false
  ninja -j"$jobs" -C build install
}
vorbis() {
  unpack ogg
  static
  unpack vorbis
  sed -i '' 's/-force_cpusubtype_ALL//g' configure
  static --with-ogg="$prefix" --disable-docs --disable-examples --disable-oggtest
}
opus() { unpack opus; static --disable-doc --disable-extra-programs; }
lame() { unpack lame; static --disable-frontend --disable-decoder; }
vpx() {
  unpack vpx
  if [ $platform != android ]; then
    # It only knows macOS and old names for iOS, and adds flags for them, which this leaves out again.
    for tool in CC CXX; do
      printf '#!/bin/bash\nkeep=(); skip=\nfor a in "$@"; do\n  if [ -n "$skip" ]; then skip=; continue; fi\n  case $a in -isysroot|-arch) skip=1 ;; -mmacosx-version-min=*|-miphoneos-version-min=*) ;; *) keep+=("$a") ;; esac\ndone\nexec %s "${keep[@]}"\n' "${!tool}" > "$work/vpx-$tool"
      chmod +x "$work/vpx-$tool"
    done
    local CC="$work/vpx-CC" CXX="$work/vpx-CXX" LD="$work/vpx-CC"
    export CC CXX LD
  fi
  ./configure --target=$vpx --prefix="$prefix" --disable-vp8 --disable-vp9-decoder --enable-vp9-highbitdepth --enable-pic \
    --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-runtime-cpu-detect --extra-cflags="$flags"
  # Like FFmpeg, it remembers its configuration.
  sed -i '' -E 's|(cfg = ).*|\1"for Swirl";|' vpx_config.c
  grep -q 'for Swirl' vpx_config.c
  make -sj"$jobs" install
}
# One after another: this may run beside other builds.
for library in dav1d vorbis opus lame vpx; do
  sum=$(echo "$SOURCES $flags" | shasum -a 256 | cut -c1-16)
  [ "$(cat "$prefix/$library" 2>/dev/null || true)" = "$sum" ] && continue
  # In braces: with some languages, this bash takes the "…" for a part of the name.
  echo "${library}…"
  (set -e; $library) > "$work/$library.log" 2>&1
  echo "$sum" > "$prefix/$library"
done

if [ $platform != android ]; then
  printf 'Name: libXML\nVersion: 2.9.13\nDescription: The copy in iOS\nLibs: -lxml2\nCflags: -I%s/usr/include/libxml2\n' "$sysroot" > "$prefix/lib/pkgconfig/libxml-2.0.pc"
fi

echo "ffmpeg…"
unpack ffmpeg
python3 "$root/Scripts/mobile-tools/ffmpeg-inside.patch.py" "$platform" .
# On Android it runs in an isolated process, and finds its files and connections the way sandbox.c hands them over.
[ $platform != android ] || python3 "$root/Scripts/mobile-tools/ffmpeg-sandbox.patch.py" .
./configure --cc="$CC" --cxx="$CXX" --ar="$AR" --ranlib="$RANLIB" --nm="$NM" --strip="$STRIP" --arch=arm64 --enable-cross-compile $special \
  --pkg-config="$work/tools/bin/pkgconf" --pkg-config-flags=--static --optflags=-Os \
  --disable-shared --enable-static --disable-debug --disable-doc --disable-ffplay --disable-ffprobe --disable-autodetect \
  --extra-cflags="-I$prefix/include $flags" --extra-ldflags="-L$prefix/lib $link" --enable-version3 --enable-zlib \
  --enable-libdav1d --enable-libmp3lame --enable-libopus --enable-libvorbis --enable-libvpx \
  --disable-protocols --disable-demuxers --disable-decoders \
  --enable-protocol="$PROTOCOLS" --enable-demuxer="$DEMUXERS" --enable-decoder="$DECODERS" \
  --disable-indevs --disable-outdevs --disable-encoders --disable-muxers --disable-filters \
  --enable-encoder=$encoders,mpeg4,libvpx_vp9,png,mjpeg \
  --enable-encoder=$sound,alac,flac,libmp3lame,libopus,libvorbis,'pcm_*',mov_text,srt,subrip,webvtt,ass \
  --enable-muxer=mp4,mov,ipod,m4v,tgp,tg2,matroska,matroska_audio,webm,avi,flv,mpegts,h264,hevc \
  --enable-muxer=mp3,adts,wav,flac,ogg,oga,ogv,opus,aiff,caf,ac3,eac3,'pcm_*',image2,mjpeg,null,ffmetadata,srt,webvtt,ass \
  --enable-filter=scale,format,aformat,aresample,null,anull,trim,atrim,fps,setpts,asetpts,settb,asettb,setsar,setdar \
  --enable-filter=crop,pad,transpose,hflip,vflip,rotate,volume,pan,concat,copy,acopy,tonemap,colorspace,yadif \
  --enable-filter=hwdownload,hwupload,select,aselect,overlay,split,asplit >> "$work/ffmpeg.log" 2>&1
# Phones have no XML library for one of them.
if grep "did not match anything" "$work/ffmpeg.log"; then exit 1; fi
# FFmpeg remembers how it was configured, with every path on this Mac.
sed -i '' -E 's|^(#define FFMPEG_CONFIGURATION) .*|\1 "for Swirl"|' config.h
sed -n '/^\$(addprefix/,/^libavutil\/tx/p' "$root/Scripts/build-ffmpeg.sh" >> ffbuild/config.mak
# Its TLS lies next to it. The isolated process it runs in says nothing about where that is. For make, and then for the shell.
[ $platform != android ] || printf '%s\n' 'LDFLAGS += -Wl,-rpath,\$$ORIGIN' >> ffbuild/config.mak
if [ $platform = android ]; then make -sj"$jobs" ffmpeg; else
  # Its parts, but not the program: that has no main anymore.
  # Asked from make itself, since the list names other lists. It can also say what it's making first, on lines of its own.
  objects=$(printf 'include Makefile\nswirl-parts:\n\t@echo "parts: $(OBJS-ffmpeg)"\n' | make -s -f - swirl-parts | sed -n 's/^parts: //p')
  case $objects in *.o*) ;; *) echo "error: FFmpeg doesn't say what its program is made of: $objects"; exit 1 ;; esac
  make -sj"$jobs" $objects lib{avcodec,avfilter,avformat,avutil,swresample,swscale,avdevice}/lib{avcodec,avfilter,avformat,avutil,swresample,swscale,avdevice}.a || make -kj"$jobs" ffmpeg || true
  # Only linking may fail there. All of the parts have to be complete.
  for object in $objects; do [ -s "$object" ] || { echo "error: $object wasn't built"; exit 1; }; done
fi >> "$work/ffmpeg.log" 2>&1

rm -rf "$out"
mkdir -p "$out"
if [ $platform = android ]; then
  "$STRIP" -o "$out/libffmpeg.so" ffmpeg
else
  # Everything the program is made of in one library, with only the function that runs it to call.
  $CC -Os -I. -I"$prefix/include" -Ifftools -c "$root/Scripts/mobile-tools/ffmpeg-inside.c" -o inside.o 2>> "$work/ffmpeg.log"
  libraries=$(sed -n 's/^EXTRALIBS-[a-z0-9]*=//p' ffbuild/config.mak | tr ' ' '\n' | awk '
    /^-framework$/ { getline name; print "-framework " name; next } /^-l/ { print }' | sort -u | grep -vE -- '-l(dav1d|mp3lame|opus|vorbis|vorbisenc|ogg|vpx)$' | tr '\n' ' ')
  mkdir -p "$out/FFmpeg.framework"
  printf '_swirl_ffmpeg_run\n_swirl_ffmpeg_cancel\n' > exports.txt
  $CC -dynamiclib -o "$out/FFmpeg.framework/FFmpeg" -install_name @rpath/FFmpeg.framework/FFmpeg -exported_symbols_list exports.txt -Wl,-dead_strip \
    inside.o $(find fftools -name '*.o' ! -name 'ffprobe*' ! -name 'ffplay*') lib*/lib*.a "$prefix"/lib/lib{dav1d,mp3lame,opus,vorbis,vorbisenc,ogg,vpx}.a \
    $libraries -liconv 2>> "$work/ffmpeg.log"
  "$STRIP" -x "$out/FFmpeg.framework/FFmpeg"
  "$root/Scripts/mobile-tools/framework-info.sh" FFmpeg "$platform" > "$out/FFmpeg.framework/Info.plist"
fi
echo "$stamp" > "$out/version"
ls -lh "$out" | awk 'NR > 1 { print $5, $9 }'
