#!/bin/bash
# Builds Swirl Server for this machine's processor and packs it with everything it needs beside it (Docs/SERVER.md):
#   <out>/swirl-server-<version>-linux-<arch>.tar.gz, with its .sha256, for installing without a container (install.sh)
#   <out>/root, laid out as under /usr, for the container image (Server/Dockerfile)
#
# Needs Swift 6.4.4 for Linux with its clang, libcurl, libxml2 and OpenSSL 3 with their headers, gpg and curl: the image
# swift:6.4.4-jammy has them, apart from gpg and OpenSSL's headers (libssl-dev). The package runs on systems with glibc 2.35 or later, as new as the one it's built on.
# Usage: Server/package.sh <version> <out>
set -euo pipefail
version=${1:?Usage: $0 <version> <out>}
out=${2:?Usage: $0 <version> <out>}
root=$(cd "$(dirname "$0")/.." && pwd -P)
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) echo "error: Swirl Server is built for x86_64 and arm64, not $(uname -m)" >&2; exit 1 ;;
esac
[[ "$version" =~ ^[0-9A-Za-z.+-]{1,32}$ ]] || { echo "error: $version isn't a version" >&2; exit 1; }
mkdir -p "$out"
out=$(cd "$out" && pwd -P)

# Everything is dated by the commit, so that the same commit gives the same package (Docs/RELEASE.md, "Building it again").
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git -C "$root" log -1 --format=%ct 2>/dev/null || date +%s)}

swift build --package-path "$root/Server" -c release --static-swift-stdlib -j "${JOBS:-$(nproc)}" \
  -Xswiftc -file-prefix-map -Xswiftc "$root=/swirl" -Xcc "-ffile-prefix-map=$root=/swirl"
bin=$(swift build --package-path "$root/Server" -c release --static-swift-stdlib --show-bin-path)

stage="$out/root"
rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/lib/swirl/tools" "$stage/share/swirl/strings" "$stage/share/swirl/systemd"
install -m 755 "$bin/swirl-server" "$stage/bin/swirl-server"
strip --strip-unneeded "$stage/bin/swirl-server"
# The command line (Docs/SERVER.md, "The command line"), with its completions where each shell looks for them.
install -m 755 "$bin/swirl" "$stage/bin/swirl"
strip --strip-unneeded "$stage/bin/swirl"
mkdir -p "$stage/share/bash-completion/completions" "$stage/share/zsh/site-functions" "$stage/share/fish/vendor_completions.d"
"$stage/bin/swirl" completions bash > "$stage/share/bash-completion/completions/swirl"
"$stage/bin/swirl" completions zsh > "$stage/share/zsh/site-functions/_swirl"
"$stage/bin/swirl" completions fish > "$stage/share/fish/vendor_completions.d/swirl.fish"
# Nothing that ships may say where it was built.
for program in swirl-server swirl; do
  if grep -qaF "$root" "$stage/bin/$program"; then echo "error: $program contains the folder it was built in" >&2; exit 1; fi
done
echo "$version" > "$stage/share/swirl/version"
# The command line says the version it came with, which it reads from beside it, as it does wherever install.sh links it.
[ "$("$stage/bin/swirl" version)" = "$version" ] || { echo "error: the command line doesn't say $version" >&2; exit 1; }
# The engine's messages in each language, from the same catalog as the apps (Android/tools/strings.py makes them).
install -m 644 "$root"/Android/app/src/main/assets/engine/*.json "$stage/share/swirl/strings/"
install -m 644 "$root/Server/server.toml" "$stage/share/swirl/server.toml"
# The web page for browsers (Docs/REMOTE.md, "The web page"), as the server serves it: without the page's own tests,
# package.json and hidden files, and only the kinds of files it serves.
web="$stage/share/swirl/web"
(cd "$root/Server/Web" && find . -type f ! -path './tests/*' ! -path '*/.*' ! -name package.json \
  \( -name '*.html' -o -name '*.js' -o -name '*.css' -o -name '*.json' -o -name '*.webmanifest' -o -name '*.svg' -o -name '*.png' \) -print) \
  | sort | while read -r file; do install -D -m 644 "$root/Server/Web/$file" "$web/$file"; done
[ -f "$web/index.html" ] && [ -f "$web/sw.js" ] || { echo "error: the web page in Server/Web is incomplete" >&2; exit 1; }
install -m 644 "$root/Server/systemd/swirl.service" "$root/Server/systemd/swirl.sysusers" "$stage/share/swirl/systemd/"
install -m 755 "$root/Server/install.sh" "$stage/install.sh"
# yt-dlp, checked against its own signature, and QuickJS against its checksum; FFmpeg is the system's.
tools="$stage/lib/swirl/tools"
"$root/Server/tools.sh" "$tools"
mkdir -p "$tools/js" "$tools/system"
ln -sfn /usr/bin/ffmpeg "$tools/system/ffmpeg"
# Swirl's guard, which stands in for them and starts them with only what their work needs (Docs/SERVER.md, "Video and audio"):
# one C file of the engine's, with nothing but the C library, as tools/ffmpeg for yt-dlp and Swirl, as tools/js/qjs, and as
# tools/ytdlp, which starts yt-dlp itself.
clang -std=gnu11 -O2 -Wall -Wextra -Werror -D_FORTIFY_SOURCE=2 -fstack-protector-strong -fPIE -pie -Wl,-z,relro,-z,now \
  -ffile-prefix-map="$root=/swirl" -DSWIRL_TOOL_GUARD_MAIN -I "$root/Packages/TorrentKit/Linux/CLinux/include" \
  -o "$tools/ffmpeg" "$root/Packages/TorrentKit/Linux/CLinux/ToolGuard.c"
strip --strip-unneeded "$tools/ffmpeg"
if grep -qaF "$root" "$tools/ffmpeg"; then echo "error: the guard contains the folder it was built in" >&2; exit 1; fi
install -m 755 "$tools/ffmpeg" "$tools/js/qjs"
install -m 755 "$tools/ffmpeg" "$tools/ytdlp"

# The same files, in the same order, with the same dates and owners, give the same archive.
name="swirl-server-$version-linux-$arch"
find "$stage" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
tar --sort=name --mtime="@$SOURCE_DATE_EPOCH" --owner=0 --group=0 --numeric-owner --format=gnu \
  --transform "s,^root,$name," -C "$out" -cf - root | gzip -n -9 > "$out/$name.tar.gz"
(cd "$out" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")
echo "$out/$name.tar.gz"
