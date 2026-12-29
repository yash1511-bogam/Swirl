#!/bin/bash
# Writes appcast.xml, the signed feed that lets installed copies on Macs update themselves, for a disk image that
# package-ci.sh made. It needs the project's private update key in SPARKLE_PRIVATE_KEY (see Scripts/setup-update-key.sh).
# RELEASE_NOTES is what the update window shows.
#
# It's a step of its own, so that nothing which builds or packages the app ever sees the key.
#
# Usage: Scripts/sign-feed.sh <build-number> [output-folder]
set -euo pipefail

number="${1:?Usage: $0 <build-number> [output-folder]}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
output="${2:-$root/build/ci/output}"
app="$root/build/ci/staging/Swirl.app"
version=$(cat "$output/version")
name="Swirl-$version-arm64.dmg"
[ -n "$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist" 2> /dev/null || true)" ] || { echo "This copy doesn't update itself."; exit 0; }
# Publishing without a feed would leave every installed copy unable to update.
[ -n "${SPARKLE_PRIVATE_KEY:-}" ] || { echo "✗ The secret SPARKLE_PRIVATE_KEY is missing. Run Scripts/setup-update-key.sh." >&2; exit 1; }

echo "▸ Signing the update feed…"
(cd "$output" && shasum -a 256 --check --quiet "$name.sha256")
feed=$(plutil -extract SUFeedURL raw "$app/Contents/Info.plist")
updates=$(mktemp -d)
trap 'rm -rf "$updates"' EXIT
cp "$output/$name" "$updates/"
if [ -n "${RELEASE_NOTES:-}" ]; then printf '%s\n' "$RELEASE_NOTES" > "$updates/${name%.dmg}.md"; fi
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$root/build/packages/artifacts/sparkle/Sparkle/bin/generate_appcast" \
  --ed-key-file - --embed-release-notes --maximum-deltas 0 \
  --download-url-prefix "${feed%latest/download/*}download/v$version/" "$updates"
# With a key that doesn't belong to the app's public key, the feed has no signature, and no copy would accept it.
grep -q 'sparkle:edSignature="[^"]' "$updates/appcast.xml" || { echo "✗ The private key doesn't match UPDATE_PUBLIC_KEY." >&2; exit 1; }
grep -q "<sparkle:version>$number</sparkle:version>" "$updates/appcast.xml"
cp "$updates/appcast.xml" "$output/"
echo "✓ $output/appcast.xml"
