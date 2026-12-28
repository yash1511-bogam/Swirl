#!/bin/bash
# Takes the Mac app's pictures for Scripts/store/render.sh: the app photographs its own windows, filled with samples.
# It runs as a copy with its own identifier and no data, so an installed Swirl isn't touched, and stays in the background.
#
# Usage: Scripts/store/mac-screens.sh <a debug build of Swirl.app>
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
source="${1:?Usage: $0 <a debug build of Swirl.app>}"
name=app.bitrig.swirl.pictures
app="$root/build/store/Swirl Pictures.app"
out="$root/build/store/mac"
taken="$HOME/Library/Containers/$name/Data/tmp/Snapshots"
mkdir -p "$out"
rsync -a --delete "$source/" "$app/"
# Its widgets belong to the real one.
rm -rf "$app/Contents/PlugIns"
plutil -replace CFBundleIdentifier -string $name "$app/Contents/Info.plist"
entitlements="$root/build/store/pictures.entitlements"
cat > "$entitlements" <<'END'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.network.client</key><true/>
</dict></plist>
END
codesign --force --sign - --entitlements "$entitlements" "$app"

open -g -n "$app" --args -store -hasCompletedOnboarding YES -SUEnableAutomaticChecks NO -AppleLanguages '(en)'
sleep 1
trap 'pkill -f "Swirl Pictures.app/Contents/MacOS/Swirl" || true' EXIT
tell() { for action in "$@"; do notifyutil -p "app.bitrig.swirl.debug.$action"; sleep 0.4; done; }
picture() { # <name> <the window's title>
  local file="$taken/$2.png" before after
  sleep 1.4
  before=$(stat -f %m "$file" 2> /dev/null || echo 0)
  sleep 1
  tell snapshot
  for _ in {1..20}; do
    after=$(stat -f %m "$file" 2> /dev/null || echo 0)
    [ "$after" -le "$before" ] || break
    sleep 0.3
  done
  sleep 0.4
  cp "$file" "$out/$1.png"
  echo "$1 $(sips -g pixelWidth -g pixelHeight "$out/$1.png" | awk '/pixel/{printf "%s ", $2}')"
}
sleep 8
tell introskip onboarded dark open samples cloudsample
# All windows are the same size, so that their words are, too. These come first, while the welcome leaves.
tell media storesize
sleep 3
tell looksactive focusside
picture video "Video & Audio"
# Drawing it in another appearance in between lets the sidebar forget what was chosen before.
tell cloudfiles light dark looksactive focusside
picture cloud "My Storage"
tell feeds light dark looksactive focusside
picture feeds "Feeds"
tell all tab.general select light dark looksactive focuslist
picture transfers "All Transfers"
tell tab.pieces focuslist
picture pieces "All Transfers"
tell tab.general light looksactive focuslist
picture light "All Transfers"

# The widgets have a program of their own, since only the system can show them where they belong.
xcrun swiftc -Onone -parse-as-library -o "$root/build/store/mac-widgets" "$root"/Shared/*.swift "$root/Widget Extension/TransfersWidget.swift" "$root/Scripts/store/MacWidgets.swift"
"$root/build/store/mac-widgets" "$out/widgets.png"
