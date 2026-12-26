#!/bin/bash
# Boots the emulator without a window, installs a debug build, takes a picture of every scene and shuts it down again.
#
#   Android/tools/shots.sh Android/tools/scenes.txt [folder]
#
# A scene is "name | what to run on the device, separated by ;". "start" opens the app with sample transfers and the
# given extras, "wait 2" waits, and everything else is an adb shell command. The first run saves a snapshot, so the
# next ones start in seconds.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
adb=$sdk/platform-tools/adb
out=${2:-$root/build/screens/android}
name=${AVD:-Swirl}
apk=${APK:-$root/Android/app/build/outputs/apk/debug/app-debug.apk}
app=app.bitrig.swirl
mkdir -p "$out"

# Uses an emulator that's already running, and otherwise runs its own for as long as it takes.
if ! "$adb" get-state >/dev/null 2>&1; then
  if ! "$sdk/emulator/emulator" -list-avds | grep -qx "$name"; then
    echo no | "$sdk"/cmdline-tools/latest/bin/avdmanager create avd -n "$name" -k "system-images;android-37.2;google_apis;arm64-v8a" -d "${DEVICE:-pixel_9}" >/dev/null
    { echo "hw.ramSize=2048"; echo "hw.keyboard=yes"; } >> "$HOME/.android/avd/$name.avd/config.ini"
  fi
  "$sdk/emulator/emulator" -avd "$name" -no-window -no-audio -no-boot-anim -gpu auto > "$out/emulator.log" 2>&1 &
  emulator=$!
  finish() {
    "$adb" emu kill >/dev/null 2>&1
    wait $emulator 2>/dev/null
  }
  trap finish EXIT
  "$adb" wait-for-device
fi
until [ "$("$adb" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do sleep 2; done
"$adb" shell settings put global stay_on_while_plugged_in 3
"$adb" shell input keyevent KEYCODE_WAKEUP
"$adb" shell wm dismiss-keyguard
"$adb" install -r -g "$apk" | tail -1
"$adb" logcat -c

shot() { "$adb" exec-out screencap -p > "$out/$1.png"; }
while IFS='|' read -r scene steps; do
  scene=$(echo $scene)
  [ -z "$scene" ] || [ "${scene:0:1}" = "#" ] && continue
  IFS=';' read -ra parts <<< "$steps"
  for part in "${parts[@]}"; do
    part=$(echo "$part" | sed 's/^ *//;s/ *$//')
    case $part in
      "") ;;
      start*) "$adb" shell "am start -n $app/.MainActivity --ez demo true ${part#start}" >/dev/null </dev/null ;;
      stop) "$adb" shell am force-stop $app </dev/null ;;
      wait*) sleep "${part#wait }" ;;
      shot*) shot "${part#shot }" </dev/null ;;
      *) "$adb" shell "$part" </dev/null ;;
    esac
  done
  shot "$scene" </dev/null
  echo "$scene"
done < "$1"
"$adb" logcat -d -v brief '*:W' | grep -E "swirl|Swirl|AndroidRuntime|FATAL" > "$out/log.txt"
grep -A12 "FATAL EXCEPTION" "$out/log.txt" | head -60
exit 0
