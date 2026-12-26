#!/bin/bash
# Every scene in every shape: a phone in light, a small phone in dark, large text, a tablet, and German for its long words.
#   Android/tools/shots-all.sh [phone|small|text|tablet|german …]
here=$(cd "$(dirname "$0")" && pwd -P)
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
adb() { "$sdk/platform-tools/adb" "$@" </dev/null; }
"$here/shots.sh" /dev/null
export KEEP=1
reset() {
  adb shell "wm size reset; wm density reset; cmd uimode night no; settings put system font_scale 1.0; settings put system accelerometer_rotation 0; settings put system user_rotation 0; cmd locale set-app-locales app.bitrig.swirl --locales ''"
}
for shape in "${@:-phone small text tablet german}"; do
  for one in $shape; do
    reset
    case $one in
      phone) prefix="" ;;
      small) prefix=small-; adb shell "wm size 720x1280; wm density 320; cmd uimode night yes" ;;
      text) prefix=text-; adb shell "settings put system font_scale 2.0" ;;
      german) prefix=german-; adb shell "cmd locale set-app-locales app.bitrig.swirl --locales de" ;;
      tablet) prefix=tablet-; adb shell "wm size 2560x1600; wm density 320" ;;
    esac
    sleep 3
    PREFIX=$prefix "$here/shots.sh" "$here/${SCENES:-scenes.txt}" "${OUT:-}"
  done
done
reset
