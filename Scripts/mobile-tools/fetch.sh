#!/bin/bash
# Fetches what Video & Audio needs on phones besides FFmpeg, into Vendor/Mobile: the official builds of Python for
# Android and iOS, and yt-dlp. To update one, change its version and checksum.
#
# Usage: Scripts/mobile-tools/fetch.sh [android] [ios]
set -euo pipefail

PYTHON=3.15.1
PYTHON_ANDROID=04e47e4b058845faed3f7260b3ffb7e33321126c9bc1859523891dfa791b9ab4
PYTHON_IOS=49db815c8e0c724345fa3f349c5a90c7b9de3efea589a24e78e5bac3e6b2be1d

root=$(cd "$(dirname "$0")/../.." && pwd -P)
YTDLP=$(sed -n 's/^YTDLP=//p' "$root/Scripts/fetch-media-tools.sh")
YTDLP_SHA=64dc23fcd1838b1c085d20b4e60c63add7d8847f93348f58f28dc91ddf9a07cf
out="$root/Vendor/Mobile"
mkdir -p "$out/sources"

get() { # url file sha256
  local file="$out/sources/$2"
  if ! echo "$3  $file" | shasum -a 256 --check --quiet > /dev/null 2>&1; then
    curl --fail --silent --show-error --location --retry 3 --output "$file" "$1"
    echo "$3  $file" | shasum -a 256 --check --quiet || { echo "error: $2 doesn't match its checksum" >&2; exit 1; }
  fi
}
python() { # platform name sha256
  get "https://www.python.org/ftp/python/$PYTHON/python-$PYTHON-$2.tar.gz" "python-$1.tar.gz" "$3"
  [ "$(cat "$out/python-$1/version" 2>/dev/null || true)" = "$PYTHON" ] && return
  rm -rf "$out/python-$1"
  mkdir -p "$out/python-$1"
  tar xzf "$out/sources/python-$1.tar.gz" -C "$out/python-$1"
  rm -rf "$out/python-$1/testbed"
  echo "$PYTHON" > "$out/python-$1/version"
}
get "https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP/yt-dlp" yt-dlp "$YTDLP_SHA"
echo "$YTDLP" > "$out/sources/yt-dlp.version"
for platform in "${@:-android}"; do
  case $platform in
    android) python android aarch64-linux-android $PYTHON_ANDROID ;;
    ios) python ios iOS-XCframework $PYTHON_IOS ;;
  esac
done
