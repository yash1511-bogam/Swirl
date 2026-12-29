#!/bin/bash
# Signs the .apk that package-android-ci.sh made with the key that belongs to Swirl. Android only installs an update that's
# signed with the same key as the version before. The key is in ANDROID_KEYSTORE (a PKCS #12 file, base64) and its password
# in ANDROID_KEYSTORE_PASSWORD, both saved by Scripts/setup-android-key.sh.
#
# It's a step of its own, so that nothing which builds the app, such as Gradle and its plug-ins, ever sees the key.
#
# Usage: Scripts/sign-android.sh [output-folder]
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
output="${1:-$root/build/ci-android/output}"
name="Swirl-$(cat "$output/version")-android.apk"
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
tools=$(printf '%s\n' "$sdk"/build-tools/*/ | sort -V | tail -1)
# Signed with another key, no copy that's installed could be updated.
[ -n "${ANDROID_KEYSTORE:-}" ] || { echo "✗ The secret ANDROID_KEYSTORE is missing. Run Scripts/setup-android-key.sh." >&2; exit 1; }

echo "▸ Signing…"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
(umask 077 && printf '%s' "$ANDROID_KEYSTORE" | base64 --decode > "$work/release.p12")
export ANDROID_KEYSTORE_PASSWORD="${ANDROID_KEYSTORE_PASSWORD:?}"
(cd "$output" && shasum -a 256 --check --quiet "$name.sha256")
"$tools/apksigner" sign --ks "$work/release.p12" --ks-type pkcs12 --ks-key-alias swirl --ks-pass env:ANDROID_KEYSTORE_PASSWORD \
  --key-pass env:ANDROID_KEYSTORE_PASSWORD --v4-signing-enabled false --out "$work/signed.apk" "$output/$name"

"$tools/zipalign" -c -P 16 4 "$work/signed.apk"
signed=$("$tools/apksigner" verify --print-certs "$work/signed.apk" | sed -n 's/.*certificate SHA-256 digest: //p' | sort -u)
[ "$signed" = "$(cat "$root/Android/release-certificate.sha256")" ] || { echo "✗ The key isn't the one in Android/release-certificate.sha256." >&2; exit 1; }
cp "$work/signed.apk" "$output/$name"
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")
echo "✓ $output/$name is signed"
