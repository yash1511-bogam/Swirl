#!/bin/sh
# The image's own start, after the harness's settings: its interface lets the gateway in without a password.
set -eu
mkdir -p /config/qBittorrent/config
cp /opt/interop/qBittorrent.conf /config/qBittorrent/config/qBittorrent.conf
exec /entrypoint.sh "$@"
