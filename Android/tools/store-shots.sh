#!/bin/bash
# Takes the pictures for Google Play in build/store, from the debug build. See scenes-store.txt.
#
# Usage: Android/tools/store-shots.sh [other scenes]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
adb=$sdk/platform-tools/adb
if "$adb" get-state > /dev/null 2>&1; then echo "error: close the device or emulator that's connected first" >&2; exit 1; fi
mkdir -p "$root/build/store"

start() {
  "$sdk/emulator/emulator" -avd "${AVD:-Swirl}" -no-window -no-audio -no-boot-anim -no-snapshot -gpu "${GPU:-host}" > "$root/build/store/emulator.log" 2>&1 &
  emulator=$!
  # An emulator that can't start says why in its log and ends. Waiting for it would never stop.
  for _ in {1..200}; do
    if [ "$("$adb" shell getprop sys.boot_completed 2> /dev/null | tr -d '\r')" = 1 ]; then return; fi
    kill -0 "$emulator" 2> /dev/null || break
    sleep 2
  done
  echo "error: the emulator didn't start" >&2
  grep -E "FATAL|ERROR" "$root/build/store/emulator.log" >&2 || true
  exit 1
}
stop() {
  "$adb" emu kill > /dev/null 2>&1 || true
  wait "$emulator" 2> /dev/null || true
}
trap stop EXIT
start

# Tablets have a handle for windows above every app, and a tip about it. Neither is Swirl's.
if [ "$("$adb" shell settings get global development_override_desktop_mode_features | tr -d '\r')" != 0 ]; then
  "$adb" shell settings put global development_override_desktop_mode_features 0
  "$adb" shell sync
  stop
  start
fi

# "Wallpaper & style", in the colour of the paper. The system only follows a change, and only once it has settled.
colour() { "$adb" shell cmd overlay lookup android android:color/system_accent1_200 | tr -d '\r' | grep -oE '[0-9a-f]{8}$'; }
# Much more red than blue. Which orange it is differs between devices.
isWarm() { local now; now=$(colour) && [ $((16#${now:2:2} - 16#${now:6:2})) -gt 64 ]; }
for _ in {1..12}; do
  sleep 10
  # A connection that was lost doesn't always come back by itself.
  if ! "$adb" shell true > /dev/null 2>&1; then
    "$adb" kill-server > /dev/null 2>&1 || true
    "$adb" start-server > /dev/null 2>&1 || true
    continue
  fi
  # Its system can still be starting, or start again.
  if ! "$adb" shell settings get global adb_enabled > /dev/null 2>&1; then continue; fi
  "$adb" shell settings delete secure theme_customization_overlay_packages > /dev/null
  sleep 3
  "$adb" shell < /dev/null "settings put secure theme_customization_overlay_packages '{\"android.theme.customization.system_palette\":\"C8702F\",\"android.theme.customization.theme_style\":\"TONAL_SPOT\",\"android.theme.customization.color_source\":\"preset\"}'"
  sleep 7
  if isWarm; then break; fi
done
isWarm || { echo "error: the colour is $(colour), which isn't warm" >&2; exit 1; }
echo "The colour is set"

"$here/shots.sh" "${1:-$here/scenes-store.txt}" "$root/build/store"
