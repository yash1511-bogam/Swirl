#!/bin/bash
# Gets the pictures of real devices that Scripts/store/render.sh puts the screens into, from their makers, into
# Vendor/Devices, which git ignores: they may be shown in pictures of the app, but not passed on.
#
# Apple's come with a licence, which this shows and asks you to agree to. They're only for apps for Apple's systems, and
# may not be changed: no shadows, nothing in front of them, not tilted or cut off.
# Google's are Android Studio's own. The newest that it has are the Pixel 10 Pro and the Pixel 10 Pro Fold.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
out="$root/Vendor/Devices"
work=$(mktemp -d)
mkdir -p "$out"
finish() {
  if [ -d "$work/disk" ]; then hdiutil detach "$work/disk" -quiet || true; fi
  rm -rf "$work"
}
trap finish EXIT

apple() { # <name of the package> <pictures…>
  local package=$1 name
  shift
  for name in "$@"; do [ -e "$out/$(basename "$name")" ] || break; done
  if [ -e "$out/$(basename "$name")" ]; then return; fi
  curl --fail --silent --show-error --location --output "$work/$package" "https://devimages-cdn.apple.com/design/resources/download/$package"
  mkdir -p "$work/disk"
  hdiutil attach "$work/$package" -nobrowse -readonly -mountpoint "$work/disk"
  for name in "$@"; do cp "$work/disk/PNG/$name" "$out/"; done
  hdiutil detach "$work/disk" -quiet
}
apple "Bezel-iPhone-18.dmg" "iPhone 18 Pro/iPhone 18 Pro - Silver - Portrait.png"
apple "Bezel-iPhone-Duo.dmg" "iPhone Duo - Night Sky - Inner Open Landscape.png" "iPhone Duo - Night Sky - Outer Closed Portrait.png"
apple "Bezel-iPad-Pro-(M5).dmg" 'iPad Pro (M5) 13" - Space Black - Landscape.png'

artwork="https://android.googlesource.com/platform/tools/adt/idea/+/refs/heads/mirror-goog-studio-main/artwork/resources/device-art-resources"
for device in pixel_10_pro pixel_tablet; do
  for part in back mask; do
    [ -s "$out/$device-$part.webp" ] || curl --fail --silent --show-error "$artwork/$device/$part.webp?format=TEXT" | base64 --decode > "$out/$device-$part.webp"
  done
done
for state in default closed; do
  name=pixel_10_pro_fold$([ $state = default ] || echo _$state)
  for part in back mask; do
    [ -s "$out/$name-$part.webp" ] || curl --fail --silent --show-error "$artwork/pixel_10_pro_fold/$state/$part.webp?format=TEXT" | base64 --decode > "$out/$name-$part.webp"
  done
done
ls "$out"
