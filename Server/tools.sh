#!/bin/bash
# Puts yt-dlp into Swirl Server's tools folder (MediaKit's `libraryDir`): its own build for Linux, of the version the apps
# have (Scripts/fetch-media-tools.sh), and only once its checksum is in a list that yt-dlp's own key signed, the key that
# MediaKit's ReleaseSignature has too. A checksum from the same place as the download would only show that it arrived whole.
# Newer releases come later as on a Mac, checked the same way. FFmpeg is the system's: package.sh links it.
#
# And QuickJS, which yt-dlp runs the scripts of some sites with, such as YouTube's: quickjs-ng's own build for Linux, of the
# version the Mac has, and only with the SHA-256 that's written here for each processor. quickjs-ng signs nothing, so the
# checksum comes from here, not from where the file does. To update it, change QUICKJS in both files and the two checksums
# below, which GitHub lists for the release's files (api.github.com/repos/quickjs-ng/quickjs/releases/tags/v<version>).
# package.sh puts Swirl's guard in front of both (Packages/TorrentKit/Linux/CLinux/ToolGuard.c).
# Usage: Server/tools.sh <tools folder>
set -euo pipefail
out=${1:?Usage: $0 <tools folder>}
root=$(cd "$(dirname "$0")/.." && pwd -P)
YTDLP=$(sed -n 's/^YTDLP=//p' "$root/Scripts/fetch-media-tools.sh")
[[ "$YTDLP" =~ ^[0-9.]+$ ]] || { echo "error: no version of yt-dlp in Scripts/fetch-media-tools.sh" >&2; exit 1; }
# "Simon Sawicki (yt-dlp signing key)", as in MediaKit/ReleaseSignature.swift.
FINGERPRINT=AC0CBBE6848D6A873464AF4E57CF65933B5A7581
QUICKJS=0.19.0
QUICKJS_X86_64=a3ccc5e977de30b9441a9100fa07479f2e307330d9df6cd62dec0ea7e14393cb
QUICKJS_AARCH64=c2169b136a273bd2663285eced4f6a192ed2d1786bc29e3e24b723dbd4ddbf12
[ "$(sed -n 's/^QUICKJS=//p' "$root/Scripts/fetch-media-tools.sh")" = "$QUICKJS" ] \
  || { echo "error: Scripts/fetch-media-tools.sh has another QuickJS than $QUICKJS: update QUICKJS and its checksums here too" >&2; exit 1; }
case "$(uname -m)" in
  aarch64 | arm64) build=yt-dlp_linux_aarch64 quickjs=qjs-linux-aarch64 quickjs_sha=$QUICKJS_AARCH64 ;;
  x86_64 | amd64) build=yt-dlp_linux quickjs=qjs-linux-x86_64 quickjs_sha=$QUICKJS_X86_64 ;;
  *) echo "error: Swirl Server's tools are for x86_64 and aarch64, not $(uname -m)" >&2; exit 1 ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
get() { # url file
  curl --fail --silent --show-error --location --retry 3 --proto '=https' --proto-redir '=https' --output "$work/$2" "$1"
}
release="https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP"
echo "Fetching yt-dlp $YTDLP for $(uname -m)…"
get "https://raw.githubusercontent.com/yt-dlp/yt-dlp/$YTDLP/public.key" public.key
get "$release/SHA2-256SUMS" SHA2-256SUMS
get "$release/SHA2-256SUMS.sig" SHA2-256SUMS.sig
get "$release/$build" "$build"

export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --import "$work/public.key" 2>/dev/null
# Whatever the file brought, only a valid signature by this key counts.
gpg --batch --status-fd 1 --verify "$work/SHA2-256SUMS.sig" "$work/SHA2-256SUMS" 2>/dev/null | grep -q "^\[GNUPG:\] VALIDSIG $FINGERPRINT " \
  || { echo "error: yt-dlp's checksums aren't signed by yt-dlp's key" >&2; exit 1; }
line=$(grep -E "^[0-9a-f]{64}  $build\$" "$work/SHA2-256SUMS") || { echo "error: $build isn't in yt-dlp's checksums" >&2; exit 1; }
(cd "$work" && echo "$line" | sha256sum --check --quiet) || { echo "error: $build doesn't match its signed checksum" >&2; exit 1; }

echo "Fetching QuickJS $QUICKJS for $(uname -m)…"
get "https://github.com/quickjs-ng/quickjs/releases/download/v$QUICKJS/$quickjs" quickjs
echo "$quickjs_sha  $work/quickjs" | sha256sum --check --quiet || { echo "error: $quickjs doesn't match its checksum in Server/tools.sh" >&2; exit 1; }

mkdir -p "$out/yt-dlp"
install -m 755 "$work/$build" "$out/yt-dlp/$build"
echo "$YTDLP" > "$out/yt-dlp/version"
install -m 755 "$work/quickjs" "$out/quickjs"
