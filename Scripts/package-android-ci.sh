#!/bin/bash
# Tests Swirl for Android, builds it and packages it as an .apk. GitHub Actions runs this for every push to main; it
# works the same on a Mac that has what Scripts/setup-android-build.sh installs.
#
# Android only installs an update that's signed with the same key as the version before. The key is in
# ANDROID_KEYSTORE (a PKCS #12 file, base64) and its password in ANDROID_KEYSTORE_PASSWORD, both saved by
# Scripts/setup-android-key.sh. Without them the app is signed with this Mac's debug key, for trying it out.
#
# Usage: Scripts/package-android-ci.sh <build-number> [output-folder]
set -euo pipefail

number="${1:?Usage: $0 <build-number> [output-folder]}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
work="$root/build/ci-android"
output="${2:-$work/output}"
version=$("$root/Scripts/version.sh" "$number")
name="Swirl-$version-android.apk"
certificate="$root/Android/release-certificate.sha256"
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
rm -rf "$output"
mkdir -p "$output"

if [ -n "${ANDROID_KEYSTORE:-}" ]; then
  keys=$(mktemp -d)
  trap 'rm -rf "$keys"' EXIT
  (umask 077 && printf '%s' "$ANDROID_KEYSTORE" | base64 --decode > "$keys/release.p12")
  export SWIRL_KEYSTORE="$keys/release.p12" SWIRL_KEYSTORE_PASSWORD="${ANDROID_KEYSTORE_PASSWORD:?}"
elif [ -n "${CI:-}" ]; then
  # Signed with another key, no copy that's installed could be updated.
  echo "✗ The secret ANDROID_KEYSTORE is missing. Run Scripts/setup-android-key.sh." >&2
  exit 1
fi

# The pipeline makes these on their own, or has them from an earlier run.
if [ "${NATIVE_IS_READY:-}" = true ]; then
  for part in libSwirlBridge libffmpeg libytdlp libmodules; do test -s "$root/Android/app/src/main/jniLibs/arm64-v8a/$part.so"; done
else
  echo "▸ Preparing Python, yt-dlp and FFmpeg…"
  "$root/Scripts/mobile-tools/prepare.sh" android

  echo "▸ Building the engine…"
  "$root/Android/Bridge/build.sh" release
fi

echo "▸ Testing, checking and building the app…"
# The configuration isn't kept, because it would contain the key's password.
(cd "$root/Android" && ./gradlew --no-daemon --no-configuration-cache --console=plain --quiet --warning-mode=fail \
  -Pswirl.build="$number" -Pswirl.version="$version" :app:testDebugUnitTest :app:lintRelease :app:assembleRelease)
cp "$root/Android/app/build/outputs/apk/release/app-release.apk" "$output/$name"

echo "▸ Checking…"
tools=$(printf '%s\n' "$sdk"/build-tools/*/ | sort -V | tail -1)
about=$("$tools/aapt2" dump badging "$output/$name")
grep -q "versionCode='$number' versionName='$version'" <<< "$about"
grep -q "native-code: 'arm64-v8a'" <<< "$about"
"$tools/zipalign" -c -P 16 4 "$output/$name"
signed=$("$tools/apksigner" verify --print-certs "$output/$name" | sed -n 's/.*certificate SHA-256 digest: //p' | head -1)
if [ -n "${ANDROID_KEYSTORE:-}" ]; then
  [ "$signed" = "$(cat "$certificate")" ] || { echo "✗ The key isn't the one in Android/release-certificate.sha256." >&2; exit 1; }
fi
contents=$(unzip -Z1 "$output/$name")
for part in libSwirlBridge libytdlp libffmpeg libqjs libmodules; do grep -q "lib/arm64-v8a/$part.so" <<< "$contents"; done

(cd "$output" && shasum -a 256 "$name" > "$name.sha256")
echo "$version" > "$output/version"
echo "✓ $output/$name ($(du -h "$output/$name" | cut -f1 | tr -d ' '))"
