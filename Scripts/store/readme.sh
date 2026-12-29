#!/bin/bash
# Makes the small pictures in README.md from the ones for the stores, in Docs/Images/store. They're WebP at twice the size
# they're shown at, so the page loads quickly and is sharp on every display. It only reads the ones for the stores and never
# changes them. Run it after Scripts/store/render.sh. The phones' are in their order without a gap, because each set is one picture.
# Needs cwebp: brew install webp.
#
# Usage: Scripts/store/readme.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd -P)
from="$root/Store Pictures" out="$root/Docs/Images/store"
rm -rf "$out"
mkdir -p "$out"
make() { cwebp -quiet -q "${4:-84}" -m 6 -sharp_yuv -resize "$3" 0 "$from/$1.png" -o "$out/$2.webp"; } # picture, name, width

make "Play Store/Banner and Icon/Banner" banner 1024 92
make "App Store/Mac/1_transfers" mac-transfers 1800
for shot in 2_video 3_cloud; do make "App Store/Mac/$shot" "mac-${shot#*_}" 900; done
for shot in 1_transfers 2_details 3_video 4_overview 5_cloud; do make "App Store/iPhone/6.9 inch/$shot" "iphone-${shot#*_}" 440; done
for shot in 1_transfers 2_details 3_video 4_cloud 5_live; do make "Play Store/Phone/$shot" "android-${shot#*_}" 440; done
for shot in 1_transfers 2_video; do make "App Store/iPad/$shot" "ipad-${shot#*_}" 900; done
for shot in 1_transfers 2_video; do make "Play Store/Tablet/10 inch/$shot" "tablet-${shot#*_}" 900; done
for shot in 1_transfers 2_video 5_feeds 6_standby; do make "App Store/iPhone Foldable/Inner Screen/$shot" "duo-${shot#*_}" 900; done
for shot in 1_transfers 2_details 3_overview; do make "App Store/iPhone Foldable/Outer Screen/$shot" "duo-closed-${shot#*_}" 640; done
for shot in 1_open 2_feeds; do make "Play Store/Foldable/Both Screens/$shot" "foldable-${shot#*_}" 900; done
for shot in 1_transfers 2_video 3_details; do make "Play Store/Foldable/Inner Screen/$shot" "foldable-inner-${shot#*_}" 640; done
du -sh "$out"
