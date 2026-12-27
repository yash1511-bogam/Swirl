#!/bin/bash
# Sets up the key that releases for Android are signed with. Run it once, on your own Mac.
#
# Android only installs an update that's signed with the same key as the version before, so this key has to last. The
# script makes it, keeps it in your login keychain, and gives the GitHub repository a copy as the encrypted secrets
# ANDROID_KEYSTORE and ANDROID_KEYSTORE_PASSWORD, so that automatic builds can sign with it. The fingerprint of its
# certificate, which is public, goes into the project. The key and its password are never shown.
#
# Running it again uses the same key. Needs a JDK and the GitHub CLI (gh), signed in.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
project="$root/Swirl.xcodeproj/project.xcproj"
certificate="$root/Android/release-certificate.sha256"
account="Swirl for Android"
gh auth status > /dev/null 2>&1 || { echo "Sign in to GitHub first: gh auth login" >&2; exit 1; }
repository=$(sed -nE 's/.*"UPDATE_GITHUB_REPOSITORY": "([^"]+)".*/\1/p' "$project" | head -1)
[ -n "$repository" ] || { echo "Set UPDATE_GITHUB_REPOSITORY in the build settings first." >&2; exit 1; }

folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
chmod 700 "$folder"
umask 077
saved() { security find-generic-password -a "$account" -s "$1" -w 2> /dev/null; }
# Through standard input, so that it never appears in the list of running programs.
save() { printf 'add-generic-password -a "%s" -s "%s" -w "%s"\n' "$account" "$1" "$2" | security -i; }

if saved "Swirl Android key" > "$folder/key" && saved "Swirl Android password" > "$folder/password"; then
  echo "Using the key in your login keychain."
elif [ -e "$certificate" ]; then
  # Another key would lock out everyone who already has the app.
  echo "Releases are already signed with a key that isn't in this keychain. Add that one instead: see Docs/RELEASE.md." >&2
  exit 1
else
  KEY_PASSWORD=$(openssl rand -hex 24)
  export KEY_PASSWORD
  keytool -genkeypair -keystore "$folder/release.p12" -storetype PKCS12 -alias swirl -keyalg EC -groupname secp256r1 -sigalg SHA256withECDSA \
    -validity 18250 -dname "CN=Swirl" -storepass:env KEY_PASSWORD
  base64 < "$folder/release.p12" | tr -d '\n' > "$folder/key"
  printf '%s' "$KEY_PASSWORD" > "$folder/password"
  save "Swirl Android key" "$(cat "$folder/key")"
  save "Swirl Android password" "$KEY_PASSWORD"
  [ "$(saved "Swirl Android key")" = "$(cat "$folder/key")" ] || { echo "The key couldn't be saved in the keychain." >&2; exit 1; }
fi

tr -d '\n' < "$folder/key" | base64 --decode > "$folder/release.p12"
KEY_PASSWORD=$(tr -d '\n' < "$folder/password")
export KEY_PASSWORD
fingerprint=$(keytool -list -v -keystore "$folder/release.p12" -alias swirl -storepass:env KEY_PASSWORD | sed -n 's/^.*SHA256: //p' | tr -d ':' | tr 'A-F' 'a-f')
[ ${#fingerprint} = 64 ] || { echo "The key can't be read." >&2; exit 1; }
if [ -e "$certificate" ] && [ "$(cat "$certificate")" != "$fingerprint" ]; then
  echo "The key in your keychain isn't the one releases are signed with." >&2
  exit 1
fi
tr -d '\n' < "$folder/key" | gh secret set ANDROID_KEYSTORE --repo "$repository"
printf '%s' "$KEY_PASSWORD" | gh secret set ANDROID_KEYSTORE_PASSWORD --repo "$repository"
umask 022
echo "$fingerprint" > "$certificate"
echo "✓ Releases for Android are set up for $repository. Certificate: $fingerprint"
echo "  The key is in your login keychain, as “${account}”. Without it, installed copies can't be updated anymore."
