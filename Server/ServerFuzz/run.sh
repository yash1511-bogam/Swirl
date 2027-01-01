#!/bin/bash
# Swirl Server's attack tests (fuzzing): the same commands as Packages/TorrentKit/Fuzz/run.sh, which says what each does, for
# the server's own entrances in this package: passkeys, the web page's socket, the heads of requests, and the interfaces for
# programs made for Transmission and qBittorrent. Their inputs, findings and builds stay apart from the engine's, in
# build/fuzz-server unless SWIRL_FUZZ_WORK names another folder. Nothing reaches the network: the interfaces talk to an engine
# of the entrances' own, in memory.
#
# Usage: Server/ServerFuzz/run.sh list | check [runs] | fuzz <target> [seconds] | area SwirlServer [seconds] |
#        libfuzzer <target> [seconds] [flags…] | coverage <target> | replay <target> <file>… | keep <folder>
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
export SWIRL_FUZZ_PACKAGE="$here" SWIRL_FUZZ_PRODUCT=swirl-server-fuzz
export SWIRL_FUZZ_WORK=${SWIRL_FUZZ_WORK:-$root/build/fuzz-server}
exec "$root/Packages/TorrentKit/Fuzz/run.sh" "$@"
