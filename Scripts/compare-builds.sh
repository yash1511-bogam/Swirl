#!/bin/bash
# Compares two builds of Swirl, file by file, and leaves out what only signing changes: Android's signing block, the code signatures
# in the Mac's and iPhone's programs, and their _CodeSignature folders. It says which files differ, and nothing else, and fails if any
# do. See Docs/RELEASE.md, "Building it again".
#
# Usage: Scripts/compare-builds.sh <first> <second>
#   Each is an .apk, an .ipa or a .dmg, or a folder with the files of one release, which are then compared two by two.
# The .ipa and the .dmg need a Mac, for codesign and hdiutil. diffoscope, where it's installed, shows how two files differ.
set -euo pipefail

first="${1:?Usage: $0 <first> <second>}"
second="${2:?Usage: $0 <first> <second>}"
work=$(mktemp -d)
mounted=()
finish() {
  for volume in "${mounted[@]+"${mounted[@]}"}"; do hdiutil detach "$volume" -force -quiet || true; done
  rm -rf "$work"
}
trap finish EXIT

# Takes a Mach-O file's signature out, in place. Everything else stays as it is.
unsign() {
  local file="$1" kind
  # Read into a variable first: with pipefail, a grep that stops early would make it look like no program.
  kind=$(file -b "$file")
  if [[ "$kind" == *Mach-O* ]]; then
    chmod u+w "$file"
    codesign --remove-signature "$file" 2> /dev/null || true
  fi
}

# Unpacks one build into a folder, without what signing adds.
unpack() { # file folder
  local file="$1" into="$2"
  mkdir -p "$into"
  case "$file" in
    *.apk)
      # The signing block lies between the entries and their directory, so unzip never sees it. Old schemes add files in META-INF.
      # Each step says when it fails: errexit doesn't hold inside a function that's called with ||, as compare is.
      unzip -qq -o "$file" -d "$into" || { echo "✗ $(basename "$file") can't be unpacked." >&2; exit 2; }
      find "$into/META-INF" -maxdepth 1 \( -name '*.SF' -o -name '*.RSA' -o -name '*.DSA' -o -name '*.EC' -o -name 'MANIFEST.MF' \) -delete 2> /dev/null || true
      ;;
    *.ipa | *.dmg)
      [ "$(uname)" = Darwin ] || { echo "✗ $(basename "$file") can only be compared on a Mac." >&2; exit 2; }
      if [[ "$file" == *.ipa ]]; then
        ditto -x -k "$file" "$into" || { echo "✗ $(basename "$file") can't be unpacked." >&2; exit 2; }
      else
        local volume="$work/volume-${#mounted[@]}"
        mkdir "$volume"
        hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$volume" "$file" > /dev/null \
          || { echo "✗ $(basename "$file") can't be opened." >&2; exit 2; }
        mounted+=("$volume")
        ditto "$volume" "$into" || { echo "✗ $(basename "$file") can't be copied." >&2; exit 2; }
      fi
      # Sparkle, the media tools and the frameworks are signed one by one, inside out.
      find "$into" -name _CodeSignature -type d -prune -exec rm -rf {} +
      find "$into" \( -name embedded.mobileprovision -o -name CodeResources -o -name '.DS_Store' -o -name '.fseventsd' \) -prune -exec rm -rf {} +
      while IFS= read -r -d '' item; do unsign "$item"; done < <(find "$into" -type f -print0)
      ;;
    *) echo "✗ $(basename "$file") is no .apk, .ipa or .dmg." >&2; exit 2 ;;
  esac
}

# A line for each file and link, with its checksum or where it points, sorted the same way everywhere.
inventory() { # folder
  (cd "$1" && find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' item; do
    if [ -L "$item" ]; then printf '%s -> %s\n' "$item" "$(readlink "$item")"; else printf '%s %s\n' "$(shasum -a 256 < "$item" | cut -d' ' -f1)" "$item"; fi
  done)
}

compare() { # first second
  local a="$work/a-$(basename "$1")" b="$work/b-$(basename "$2")"
  unpack "$1" "$a"
  unpack "$2" "$b"
  if diff <(inventory "$a") <(inventory "$b") > "$work/differences"; then
    echo "✓ $(basename "$1") and $(basename "$2") are the same, apart from their signatures."
    return 0
  fi
  echo "✗ $(basename "$1") and $(basename "$2") differ in:"
  grep -E '^[<>]' "$work/differences" | sed -E 's/^[<>] ([0-9a-f]{64} )?//' | LC_ALL=C sort -u | sed 's/^/    /'
  # The unpacked folders are gone once this ends, so diffoscope gets the files themselves.
  if command -v diffoscope > /dev/null; then echo "  diffoscope \"$1\" \"$2\" shows how."; fi
  return 1
}

status=0
if [ -d "$first" ] && [ -d "$second" ]; then
  found=0
  for ending in -android.apk -ios.ipa -arm64.dmg; do
    one=$(find "$first" -maxdepth 1 -name "*$ending" | head -1)
    other=$(find "$second" -maxdepth 1 -name "*$ending" | head -1)
    if [ -n "$one" ] && [ -n "$other" ]; then
      found=1
      compare "$one" "$other" || status=1
    fi
  done
  [ "$found" = 1 ] || { echo "✗ The folders have no files of the same kind." >&2; exit 2; }
else
  compare "$first" "$second" || status=1
fi
exit $status
