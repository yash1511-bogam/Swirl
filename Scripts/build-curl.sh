#!/bin/bash
# Builds libcurl with OpenSSL for iPhone and iPad, as Vendor/Curl/Curl.xcframework, which Package.swift links into CCurl on
# iOS: the same FTP client there as on a Mac, which has macOS's libcurl, and on Android, which has the Swift SDK's. It takes a
# few minutes, once, and does nothing while its result matches this script. CI keeps the result by this script's checksum.
# It has the Mac in it too, for tests only: with SWIRL_CURL_OPENSSL=1 they use it instead of macOS's libcurl, which can't
# continue TLS 1.3 sessions.
#
# The TLS library is OpenSSL 3.5, a long-term release that's kept until April 2030, and the one curl is most used and tested
# with. It speaks TLS 1.3, and continues the TLS session of the command connection on each connection for data, with TLS 1.2
# and 1.3, which servers such as vsftpd (require_ssl_reuse), ProFTPD and FileZilla Server insist on. iOS itself checks the
# certificates (curl's Apple SecTrust), so what the device trusts counts, and nothing else does.
#
# libcurl only gets FTP and FTPS, SOCKS5 for the relay, and the threaded resolver, so that a name lookup can time out.
# Nothing in it reads files of its own: no .netrc, no CA bundle, no OpenSSL configuration.
#
# The sources are only taken with the checksums below. Where gpg is there, their makers' signatures are checked too, which
# matters most when a version changes: run it then with SWIRL_REQUIRE_SIGNATURES=1. To update one, change its version and
# checksum (curl's is the digest of the release's file on GitHub, OpenSSL's is in its .sha256), and SOURCE_DATE_EPOCH to the
# day of the newer one.
#
# Usage: Scripts/build-curl.sh
set -euo pipefail

CURL=8.24.0
CURL_SHA=fc2186817a3966cc99567da5d7284bcd5ed0538d654a634f666ebeeeebe4b174
OPENSSL=3.5.10
OPENSSL_SHA=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
# Who signs them: Daniel Stenberg for curl, and the keys in OpenSSL's doc/fingerprints.txt.
CURL_SIGNERS="27EDEAF22F3ABCEB50DB9A125CC908FDB71E12C2"
OPENSSL_SIGNERS="B146647E45A7B33947AB226B2A2C87D161692D40 BA5473A2B0587B07FB27CF2D216094DFD0CB81EF"
# 2026-12-09, the day of the newer release, for what the libraries say about when they were built.
export SOURCE_DATE_EPOCH=1796774400

root=$(cd "$(dirname "$0")/.." && pwd -P)
out="$root/Vendor/Curl"
stamp=$(shasum -a 256 < "$root/Scripts/build-curl.sh" | cut -c1-16)
[ "$(cat "$out/version" 2>/dev/null || true)" = "$stamp" ] && [ -e "$out/Curl.xcframework/Info.plist" ] && exit 0

# Always the same folder, because OpenSSL writes its compiler's flags into the library, and one without spaces, which the
# libraries' build systems don't take.
work=/tmp/swirl-curl-build
# Some steps write everything into a log. What went wrong has to be said here all the same.
exec 3>&2
finish() {
  status=$?
  if [ $status != 0 ]; then
    for log in "$work"/*.log; do if [ -s "$log" ]; then echo "── $(basename "$log")" && tail -25 "$log"; fi; done >&3
    echo "error: building curl with OpenSSL failed" >&3
  fi
  rm -rf "$work"
  exit $status
}
trap finish EXIT
rm -rf "$work"
# Making it fails if something else made it in the meantime, as for FFmpeg's.
mkdir -m 700 "$work"

# Only Xcode's tools and the system's: nothing from Homebrew or the environment may end up in the libraries. gpg is the
# exception, which only checks signatures.
gpg=$(command -v gpg || true)
export PATH="/usr/bin:/bin:/usr/sbin:/sbin" LC_ALL=C ZERO_AR_DATE=1
unset CC CXX CFLAGS CPPFLAGS LDFLAGS LIBS SDKROOT MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET PKG_CONFIG_PATH OPENSSL_CONF
jobs=${JOBS:-$(sysctl -n hw.ncpu)}

fetch() { curl --fail --silent --show-error --location --retry 3 --proto '=https' --output "$2" "$1"; }
get() { # url file sha256
  fetch "$1" "$work/$2"
  echo "$3  $work/$2" | shasum -a 256 --check --quiet || { echo "error: $2 doesn't match its checksum" >&3; exit 1; }
}

# The makers' signature, made with one of their keys. The checksums above are what counts: this shows that a new version's
# file is really theirs.
signed() { # file signature-url signers…
  local file=$1 url=$2 name signer found=0
  name=$(basename "$file")
  shift 2
  if [ -z "$gpg" ]; then
    [ -z "${SWIRL_REQUIRE_SIGNATURES:-}" ] || { echo "error: checking the signature of $name needs gpg" >&3; exit 1; }
    echo "Without gpg, $name is checked by its checksum only."
    return 0
  fi
  export GNUPGHOME="$work/gnupg"
  mkdir -p "$GNUPGHOME"
  chmod 700 "$GNUPGHOME"
  for key in "$@"; do
    if "$gpg" --batch --quiet --keyserver hkps://keyserver.ubuntu.com --recv-keys "$key" >> "$work/keys.log" 2>&1; then found=$((found + 1)); fi
  done
  if [ $found = 0 ] || ! fetch "$url" "$file.asc" 2>> "$work/keys.log"; then
    [ -z "${SWIRL_REQUIRE_SIGNATURES:-}" ] || { echo "error: the signature of $name or its keys couldn't be fetched" >&3; exit 1; }
    echo "The signature of $name or its keys couldn't be fetched, so it's checked by its checksum only."
    return 0
  fi
  # The last field of VALIDSIG is the fingerprint of the main key, also when one of its subkeys signed.
  signer=$("$gpg" --batch --status-fd 1 --verify "$file.asc" "$file" 2> /dev/null | awk '$2 == "VALIDSIG" { print $NF }' || true)
  for key in "$@"; do
    if [ "$signer" = "$key" ]; then
      echo "$name is signed by $key."
      return 0
    fi
  done
  echo "error: $name isn't signed by its makers" >&3
  exit 1
}

echo "Building curl $CURL with OpenSSL $OPENSSL for iOS and the Mac's tests. This happens once and takes a few minutes…"
get "https://curl.se/download/curl-$CURL.tar.xz" curl.tar.xz "$CURL_SHA"
get "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL/openssl-$OPENSSL.tar.gz" openssl.tar.gz "$OPENSSL_SHA"
signed "$work/curl.tar.xz" "https://curl.se/download/curl-$CURL.tar.xz.asc" $CURL_SIGNERS
signed "$work/openssl.tar.gz" "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL/openssl-$OPENSSL.tar.gz.asc" $OPENSSL_SIGNERS
unpack() { mkdir -p "$work/$1" && tar xf "$work/$2" -C "$work/$1" --strip-components 1; }
unpack curl curl.tar.xz
unpack openssl openssl.tar.gz

# The apps show these texts. When a new version changes one, the apps' copy has to change with it.
for pair in "curl/COPYING:App/Resources/Licenses/License-curl.txt" "openssl/LICENSE.txt:iOS/App/Resources/Licenses/License-OpenSSL.txt"; do
  if ! diff -qwB "$work/${pair%%:*}" "$root/${pair#*:}" > /dev/null 2>&1; then
    echo "warning: ${pair%%:*} isn't the same as ${pair#*:}. See whether its licence changed."
  fi
done

# OpenSSL's own targets, with the apps' oldest systems. Only what curl's TLS needs: no engines, modules, legacy
# algorithms, QUIC, DTLS, SSL 3, TLS 1.0 or 1.1, and no configuration file that it would read while the app runs.
build_openssl() { # ios|sim|mac
  local target version
  case $1 in
    ios) target=ios64-xcrun version=-mios-version-min=26.0 ;;
    sim) target=iossimulator-arm64-xcrun version=-mios-simulator-version-min=26.0 ;;
    mac) target=darwin64-arm64-cc version=-mmacosx-version-min=26.0 ;;
  esac
  mkdir -p "$work/openssl-$1"
  cd "$work/openssl-$1"
  "$work/openssl/Configure" "$target" --prefix=/swirl/openssl --libdir=lib --openssldir=/var/empty \
    no-shared no-module no-dso no-engine no-legacy no-apps no-docs no-tests no-ui-console no-autoload-config no-comp \
    no-ssl3 no-tls1 no-tls1_1 no-dtls no-quic no-srp no-srtp no-sctp no-weak-ssl-ciphers no-ssl-trace \
    "$version" -ffunction-sections -fdata-sections "-ffile-prefix-map=$work=."
  make -j"$jobs" build_libs
  make install_dev DESTDIR="$work/$1"
}

# The preprocessor gets the SDK too: configure looks for functions such as socket() with it alone.
# What configure leaves out by itself, such as zlib, HTTP/2 or SSH, is left out by name too, so that a machine that has
# them doesn't make another library.
build_curl() { # ios|sim|mac
  local sdk target sysroot ssl="$work/$1/swirl/openssl" log="$work/curl-$1.log" protocols features
  case $1 in
    ios) sdk=iphoneos target=arm64-apple-ios26.0 ;;
    sim) sdk=iphonesimulator target=arm64-apple-ios26.0-simulator ;;
    mac) sdk=macosx target=arm64-apple-macos26.0 ;;
  esac
  sysroot=$(xcrun --sdk $sdk --show-sdk-path)
  mkdir -p "$work/curl-$1"
  cd "$work/curl-$1"
  "$work/curl/configure" --host=arm64-apple-darwin --prefix=/swirl/curl --disable-shared --enable-static --disable-dependency-tracking \
    CC="$(xcrun --sdk $sdk --find clang)" CPPFLAGS="-target $target -isysroot $sysroot" LDFLAGS="-target $target -isysroot $sysroot" \
    CFLAGS="-target $target -isysroot $sysroot -Os -ffunction-sections -fdata-sections -ffile-prefix-map=$work=." \
    --with-openssl="$ssl" --with-apple-sectrust --without-ca-bundle --without-ca-path --without-ca-fallback \
    --disable-openssl-auto-load-config --enable-ftp --enable-proxy --enable-ipv6 --disable-ares --enable-threaded-resolver \
    --disable-http --disable-dict --disable-file --disable-gopher --disable-imap --disable-ldap --disable-ldaps --disable-mqtt \
    --disable-pop3 --disable-rtsp --disable-smtp --disable-telnet --disable-tftp --disable-netrc \
    --disable-unix-sockets --disable-verbose --disable-manual --disable-libcurl-option --without-libpsl --without-zlib \
    --without-brotli --without-zstd --without-nghttp2 --without-libidn2 --without-libssh2 --without-libssh > "$log" 2>&1
  # A name that configure doesn't know is only a warning, and then something would quietly be in or out.
  if grep -i "unrecognized options" "$log" >&3; then exit 1; fi
  protocols=$(sed -n 's/^ *Protocols: *//p' "$log" | tr '[:upper:]' '[:lower:]' | xargs)
  [ "$protocols" = "ftp ftps" ] || { echo "error: curl for $1 would speak “$protocols”, not only FTP and FTPS" >&3; exit 1; }
  features=$(sed -n 's/^ *Features: *//p' "$log")
  for feature in AppleSecTrust AsynchDNS IPv6 SSL; do
    grep -qw "$feature" <<< "$features" || { echo "error: curl for $1 is without $feature" >&3; exit 1; }
  done
  # What it needs of the system has to be what Package.swift links on iOS.
  for word in $(sed -n 's/^Libs.private: *//p' libcurl.pc); do
    case ${word#-Wl,} in
      -framework | Security | CoreFoundation | CoreServices | SystemConfiguration | -lssl | -lcrypto | -lpthread | -L*) ;;
      *) echo "error: libcurl for $1 also needs $word, which Package.swift doesn't link" >&3; exit 1 ;;
    esac
  done
  make -j"$jobs" -C lib >> "$log" 2>&1
  # One library with OpenSSL inside, and curl's headers.
  mkdir -p "$work/$1/out/include/curl"
  xcrun libtool -static -o "$work/$1/out/libswirlcurl.a" lib/.libs/libcurl.a "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a" 2>> "$log"
  cp "$work/curl/include/curl/"*.h "$work/$1/out/include/curl/"
}

# Checks what was made: Apple silicon only, every part for this platform and version 26 (1 is macOS, 2 iOS, 7 its
# simulator), and curl's functions there.
check() { # ios|sim|mac
  local library="$work/$1/out/libswirlcurl.a" platform symbols
  case $1 in ios) platform=2 ;; sim) platform=7 ;; mac) platform=1 ;; esac
  [ "$(xcrun lipo -archs "$library")" = arm64 ] || { echo "error: libcurl for $1 isn't only arm64" >&3; exit 1; }
  [ "$(xcrun otool -l "$library" | awk '$1 == "platform" { print $2 }' | sort -u | xargs)" = $platform ] \
    || { echo "error: libcurl for $1 has parts for another platform" >&3; exit 1; }
  [ "$(xcrun otool -l "$library" | awk '$1 == "minos" { print $2 }' | sort -u | xargs)" = 26.0 ] \
    || { echo "error: libcurl for $1 has parts for another version of its system" >&3; exit 1; }
  # Read once: grep -q at the end of a pipe stops nm early, which pipefail would count as a failure.
  symbols=$(xcrun nm -gU "$library")
  for name in curl_easy_init curl_easy_perform curl_easy_setopt curl_easy_getinfo curl_version_info OpenSSL_version; do
    grep -q " _$name\$" <<< "$symbols" || { echo "error: libcurl for $1 is without $name" >&3; exit 1; }
  done
}

for platform in ios sim mac; do
  echo "OpenSSL for $platform…"
  (set -e; build_openssl $platform) > "$work/openssl-$platform.log" 2>&1
  echo "curl for $platform…"
  (set -e; build_curl $platform)
  check $platform
done

xcodebuild -create-xcframework \
  -library "$work/ios/out/libswirlcurl.a" -headers "$work/ios/out/include" \
  -library "$work/sim/out/libswirlcurl.a" -headers "$work/sim/out/include" \
  -library "$work/mac/out/libswirlcurl.a" -headers "$work/mac/out/include" \
  -output "$work/Curl.xcframework" > "$work/xcframework.log" 2>&1
# Nothing that ships may say whose Mac it was made on. On GitHub's machines, the repository is in the home folder.
private=$HOME
[ -z "${CI:-}" ] || private=$root
if grep -rlaF "$private" "$work/Curl.xcframework" >&3; then echo "error: these files contain $private" >&3; exit 1; fi

rm -rf "$out"
mkdir -p "$out"
mv "$work/Curl.xcframework" "$out/"
echo "curl $CURL, OpenSSL $OPENSSL" > "$out/versions"
echo "$stamp" > "$out/version"
echo "curl $CURL with OpenSSL $OPENSSL is ready in Vendor/Curl ($(du -sh "$out/Curl.xcframework" | cut -f1 | tr -d ' '))."
