#!/bin/bash
# Boots the emulator without a window, installs a debug build, takes a picture of every scene and shuts it down again.
#
#   Android/tools/shots.sh Android/tools/scenes.txt [folder]
#
# A scene is "name | what to do, separated by ;":
#   start --es tab media        opens the app with sample transfers and these extras
#   tap Remove, hold Films#2    presses or holds what has this text or description, or the second one
#   fill Name = Films           types
#   swipe 50 70 50 30 300       a finger from one place to another, in percent of the screen, and for how long
#   down 20 40, move 60 40, up  the same in steps, to take a picture halfway
#   grab Reorder, drag 0 5      a finger on something, and then on from there
#   shot name, wait 2, stop     an extra picture, a pause, closing the app
#   push file /sdcard/file      a file from this computer
# Everything else is an adb shell command. PREFIX goes before every name. The first run saves a snapshot, so the
# next ones start in seconds.
set -uo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
sdk=${ANDROID_HOME:-$HOME/Library/Android/sdk}
adb=$sdk/platform-tools/adb
out=${2:-$root/build/screens/android}
[ -n "$out" ] || out=$root/build/screens/android
name=${AVD:-Swirl}
apk=${APK:-$root/Android/app/build/outputs/apk/debug/app-debug.apk}
app=app.bitrig.swirl
mkdir -p "$out"

started() {
  # An emulator that can't start says why in its log and ends. Waiting for it would never stop.
  i=0
  until [ "$("$adb" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
    i=$((i + 1))
    # One that was there already and is gone now doesn't come back either.
    if [ -n "${emulator:-}" ] && ! kill -0 "$emulator" 2>/dev/null || [ -z "${emulator:-}" ] && ! "$adb" get-state >/dev/null 2>&1 || [ $i -gt 200 ]; then
      echo "error: the emulator didn't start" >&2
      grep -E "FATAL|ERROR" "$log" >&2 || true
      exit 1
    fi
    sleep 2
  done
}

# Uses an emulator that's already running, and otherwise runs its own for as long as it takes.
if ! "$adb" get-state >/dev/null 2>&1; then
  if ! "$sdk/emulator/emulator" -list-avds | grep -qx "$name"; then
    echo no | "$sdk"/cmdline-tools/latest/bin/avdmanager create avd -n "$name" -k "system-images;android-37.2;google_apis;arm64-v8a" -d "${DEVICE:-pixel_9}" >/dev/null
    { echo "hw.ramSize=2048"; echo "hw.keyboard=yes"; } >> "$HOME/.android/avd/$name.avd/config.ini"
  fi
  "$sdk/emulator/emulator" -avd "$name" -no-window -no-audio -no-boot-anim -no-snapshot -gpu "${GPU:-host}" > "$out/emulator.log" 2>&1 &
  emulator=$!
  finish() {
    "$adb" emu kill >/dev/null 2>&1
    wait $emulator 2>/dev/null
  }
  trap finish EXIT
fi
log=$out/emulator.log
started
"$adb" shell settings put global stay_on_while_plugged_in 3
# On a busy computer the system itself can be late, and its message about that would be on every picture.
"$adb" shell settings put global hide_error_dialogs 1
# Nearly at once, but not turned off: the app shows less when it's told to do without animations.
"$adb" shell settings put global animator_duration_scale "${ANIMATIONS:-0.05}"
# A run that was stopped can have left it locked, and then every picture would be of that.
"$adb" shell locksettings set-disabled true >/dev/null
"$adb" shell input keyevent KEYCODE_WAKEUP
"$adb" shell wm dismiss-keyguard
if [ -z "${KEEP:-}" ]; then
  # Android doesn't put an older version over a newer one, such as the one from a release build.
  "$adb" install -r -g "$apk" 2>&1 | grep -E "^Success" || { "$adb" uninstall $app >/dev/null; "$adb" install -g "$apk" 2>&1 | tail -1; }
  # As a new phone would have it, whatever was looked at last time.
  "$adb" shell "pm clear $app; wm size reset; wm density reset; cmd uimode night no; settings put system font_scale 1.0; settings put system accelerometer_rotation 0; settings put system user_rotation 0; settings put secure contrast_level 0.0; settings put global disable_window_blurs 0; cmd locale set-app-locales $app --locales ''"
  # Not every version of Android has all of them.
  for permission in POST_NOTIFICATIONS ACCESS_LOCAL_NETWORK; do "$adb" shell pm grant $app android.permission.$permission 2>/dev/null; done
fi
"$adb" logcat -c

# With two displays, screencap writes a warning in front of the picture.
shot() { "$adb" exec-out screencap -p </dev/null | perl -0777 -pe 's/^.*?(?=\x89PNG)//s' > "$out/${PREFIX:-}$1.png"; }
step=0
isThere=no
# The app says when a step is done and nothing moves any more. A picture that didn't wait for that shows something else.
settled() {
  # A film never stands still, but everything before it does.
  [ -n "${NOWAIT:-}" ] && [ "${1:-}" != start ] && { sleep 0.3; return; }
  local tries=0
  until "$adb" logcat -d -s SwirlReady </dev/null | grep -q "step $step\$"; do
    tries=$((tries + 1))
    [ $tries -gt 200 ] && { echo "  LATE: $scene"; return; }
    sleep 0.2
  done
  sleep 0.25
}
open() {
  step=$((step + 1))
  # The system may already run the app for its widgets, and then it's too late for the sample.
  [ $isThere = yes ] || "$adb" shell am force-stop $app </dev/null
  isThere=yes
  "$adb" shell "am start -n $app/.MainActivity --ez demo true --ei step $step $1" >/dev/null </dev/null
  settled start
}
tell() { # [extras]
  [ $isThere = yes ] || return
  step=$((step + 1))
  "$adb" shell "am broadcast --receiver-foreground -a $app.DEMO -p $app --ei step $step ${1:-}" >/dev/null </dev/null
  settled
}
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
      tap*) tell "--es tap '${part#tap }'" ;;
      hold*) tell "--es hold '${part#hold }'" ;;
      fill*)
        text=${part#fill }
        tell "--es fill '${text%% = *}' --es with '${text#* = }'" ;;
      swipe*) "$adb" shell input swipe $(place ${part#swipe }) </dev/null; tell ;;
      down*) last=$(place ${part#down }); "$adb" shell input motionevent DOWN $last </dev/null ;;
      move*) last=$(place ${part#move }); "$adb" shell input motionevent MOVE $last </dev/null; tell ;;
      grab*)
        tell "--es find '${part#grab }'"
        last=$("$adb" logcat -d -s SwirlAt </dev/null | tail -1 | grep -oE '[0-9]+ [0-9]+$')
        "$adb" shell input motionevent DOWN $last </dev/null
        sleep 0.6 ;;
      drag*)
        by=($(place ${part#drag }))
        last="$((${last% *} + by[0])) $((${last#* } + by[1]))"
        "$adb" shell input motionevent MOVE $last </dev/null
        tell ;;
      up) "$adb" shell input motionevent UP $last </dev/null; tell ;;
      "input keyevent BACK") "$adb" shell input keyevent BACK </dev/null; tell ;;
      stop) "$adb" shell am force-stop $app </dev/null; isThere=no ;;
      wait*) sleep "${part#wait }" ;;
      shot*) shot "${part#shot }" ;;
      push*) "$adb" push ${part#push } >/dev/null </dev/null ;;
      *) "$adb" shell "$part" </dev/null ;;
    esac
  done
  shot "$scene"
  echo "$scene"
  "$adb" logcat -d -s SwirlCall </dev/null | grep "Nothing to" | tail -1 > "$out/missed.txt"
  if [ -s "$out/missed.txt" ] && ! cmp -s "$out/missed.txt" "$out/missed-before.txt"; then
    echo "  MISSED: $(sed 's/.*Nothing/nothing/' "$out/missed.txt")"
    cp "$out/missed.txt" "$out/missed-before.txt"
  fi
done < <(cat "$1")
"$adb" logcat -d -v brief '*:W' | grep -E "swirl|Swirl|AndroidRuntime|FATAL" > "$out/log.txt"
grep -A12 "FATAL EXCEPTION" "$out/log.txt" | head -60
"$adb" logcat -d -b events -s am_anr </dev/null | grep "$app"
! grep -q "FATAL EXCEPTION" "$out/log.txt" && ! "$adb" logcat -d -b events -s am_anr </dev/null | grep -q "$app"
