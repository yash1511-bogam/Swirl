#!/bin/bash
# Everything Video & Audio needs on a phone, from nothing: prepare.sh android|ios|sim
# Fetches about 25 MB for Android or 90 MB for iOS, and builds FFmpeg, which takes several minutes the first time.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
case ${1:-} in
  android) "$here/fetch.sh" android; "$here/build-ffmpeg.sh" android; "$here/pack-android.sh" ;;
  ios|sim) "$here/fetch.sh" ios; "$here/build-ffmpeg.sh" "$1"; "$here/pack-ios.sh" "$1" ;;
  *) echo "Usage: prepare.sh android|ios|sim" >&2; exit 1 ;;
esac
