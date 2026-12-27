#!/bin/bash
# Build phase of the app: puts Python, yt-dlp and FFmpeg inside it and signs them. Scripts/mobile-tools prepares them,
# which takes a while the first time. Without them the app works, except for Video & Audio.
set -euo pipefail
# Scripts/test-ios-ci.sh builds the app without them.
[ "${SWIRL_VIDEO_TOOLS:-YES}" = YES ] || exit 0
platform=$([ "$PLATFORM_NAME" = iphoneos ] && echo ios || echo sim)
source="$SRCROOT/../Vendor/Mobile/$platform/app"
app="$TARGET_BUILD_DIR/$WRAPPER_NAME"
if [ ! -e "$source/Frameworks/SwirlTools.framework" ]; then
  echo "warning: Video & Audio needs its tools: run Scripts/mobile-tools/prepare.sh $platform"
  exit 0
fi
mkdir -p "$app/Frameworks"
rsync -a "$source/Frameworks/" "$app/Frameworks/"
rsync -a "$source/Tools" "$app/"
for framework in "$source"/Frameworks/*.framework; do
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$app/Frameworks/$(basename "$framework")" 2> /dev/null
done
