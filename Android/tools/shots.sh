#!/bin/bash
# Boots the emulator without a window, installs a debug build, takes a picture of every scene and shuts it down again.
#
#   Android/tools/shots.sh Android/tools/scenes.txt [folder]
#
# A scene is "name | what to do, separated by ;":
#   start --es tab media        opens the app with sample transfers and these extras
#   tap Remove, hold Films      presses or holds what has this text or description
#   fill Name = Films           types
#   swipe 50 70 50 30 300       a finger from one place to another, in percent of the screen, and for how long
#   down 20 40, move 60 40, up  the same in steps, to take a picture halfway
#   shot name, wait 2, stop     an extra picture, a pause, closing the app
# Everything else is an adb shell command. PREFIX goes before every name. The first run saves a snapshot, so the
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
[ -n "${KEEP:-}" ] || "$adb" install -r -g "$apk" | tail -1
"$adb" logcat -c

shot() { "$adb" exec-out screencap -p > "$out/${PREFIX:-}$1.png" </dev/null; }
open() { "$adb" shell "am start -n $app/.MainActivity --ez demo true $1" >/dev/null </dev/null; }
# Percent of the screen as pixels, whichever way it's turned.
place() {
  local size
  size=$("$adb" shell dumpsys window displays </dev/null | grep -oE 'cur=[0-9]+x[0-9]+' | head -1 | cut -d= -f2)
  local wide=${size%x*} tall=${size#*x} result=() i=0
  for value in "$@"; do
    if [ $i -lt 4 ]; then
      if [ $((i % 2)) = 0 ]; then result+=($((wide * value / 100))); else result+=($((tall * value / 100))); fi
    else result+=("$value"); fi
    i=$((i + 1))
  done
  echo "${result[@]}"
}
while IFS='|' read -r scene steps; do
  scene=$(echo $scene)
  [ -z "$scene" ] || [ "${scene:0:1}" = "#" ] && continue
  IFS=';' read -ra parts <<< "$steps"
  for part in "${parts[@]}"; do
    part=$(echo "$part" | sed 's/^ *//;s/ *$//')
    case $part in
      "") ;;
      start*) open "${part#start}" ;;
      tap*) open "--es tap '${part#tap }'"; sleep 1 ;;
      hold*) open "--es hold '${part#hold }'"; sleep 1 ;;
      fill*)
        text=${part#fill }
        open "--es fill '${text%% = *}' --es with '${text#* = }'"
        sleep 1 ;;
      swipe*) "$adb" shell input swipe $(place ${part#swipe }) </dev/null ;;
      down*) last=$(place ${part#down }); "$adb" shell input motionevent DOWN $last </dev/null ;;
      move*) last=$(place ${part#move }); "$adb" shell input motionevent MOVE $last </dev/null ;;
      up) "$adb" shell input motionevent UP $last </dev/null ;;
      stop) "$adb" shell am force-stop $app </dev/null ;;
      wait*) sleep "${part#wait }" ;;
      shot*) shot "${part#shot }" ;;
      *) "$adb" shell "$part" </dev/null ;;
    esac
  done
  shot "$scene"
  echo "$scene"
done < "$1"
"$adb" logcat -d -v brief '*:W' | grep -E "swirl|Swirl|AndroidRuntime|FATAL" > "$out/log.txt"
grep -A12 "FATAL EXCEPTION" "$out/log.txt" | head -60
exit 0
