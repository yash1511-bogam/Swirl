#!/bin/bash
# Installs Swirl Server from its package, as a system service, and goes back to the version before when asked
# (Docs/SERVER.md). Each version stays in a folder of its own under /opt/swirl; /opt/swirl/current is the one that runs.
#
#   sudo ./install.sh             installs the version of this package, keeping the one before
#   sudo ./install.sh rollback    goes back to the version before
#   sudo ./install.sh versions    lists what's installed
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
base=/opt/swirl
[ "$(id -u)" -eq 0 ] || { echo "error: run it as root, with sudo" >&2; exit 1; }
command -v systemctl > /dev/null || { echo "error: this needs systemd; without it, see Docs/SERVER.md, \"In a container\"" >&2; exit 1; }

# One rename, so that `current` is never missing.
point() { # name target
  ln -sfn "$2" "$base/.$1.new"
  mv -Tf "$base/.$1.new" "$base/$1"
}

restart() {
  systemctl daemon-reload
  if systemctl is-active --quiet swirl; then
    systemctl restart swirl
    echo "Swirl Server $(basename "$(readlink "$base/current")") runs."
  else
    echo "Start it with: sudo systemctl enable --now swirl"
  fi
}

case "${1:-install}" in
  install)
    version=$(cat "$here/share/swirl/version")
    [[ "$version" =~ ^[0-9A-Za-z.+-]{1,32}$ ]] || { echo "error: the package has no version" >&2; exit 1; }
    # The web page's files come with the program, and [web] serves them from there.
    [ -f "$here/share/swirl/web/index.html" ] || { echo "error: the package has no web page (share/swirl/web)" >&2; exit 1; }
    destination="$base/$version"
    mkdir -p "$base"
    current=$(readlink "$base/current" || true)
    if [ "$current" != "$destination" ]; then
      rm -rf "$destination.new"
      cp -a "$here" "$destination.new"
      # Whoever unpacked the package owns its files: only root may change what runs as the service, and this script.
      chown -hR root:root "$destination.new"
      chmod -R go-w "$destination.new"
      rm -rf "$destination"
      mv "$destination.new" "$destination"
      [ -n "$current" ] && [ -d "$current" ] && point previous "$current"
      point current "$destination"
    fi
    install -D -m 644 "$destination/share/swirl/systemd/swirl.sysusers" /usr/lib/sysusers.d/swirl.conf
    systemd-sysusers /usr/lib/sysusers.d/swirl.conf
    install -m 644 "$destination/share/swirl/systemd/swirl.service" /etc/systemd/system/swirl.service
    # The command line on everyone's path, with bash's completions; it follows the version that's current.
    ln -sfn "$base/current/bin/swirl" /usr/local/bin/swirl
    install -d /usr/local/share/bash-completion/completions
    ln -sfn "$base/current/share/bash-completion/completions/swirl" /usr/local/share/bash-completion/completions/swirl
    if [ ! -e /etc/swirl/server.toml ]; then
      install -d -m 750 -g swirl /etc/swirl
      install -m 640 -g swirl "$destination/share/swirl/server.toml" /etc/swirl/server.toml
    fi
    command -v ffmpeg > /dev/null || echo "note: without FFmpeg (apt install ffmpeg), video and audio can't be converted"
    # The two that are linked stay, and the newest other one: older ones go.
    keep=$(readlink "$base/previous" || true)
    find "$base" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2- \
      | { grep -vxF -e "$destination" -e "${keep:-/}" || true; } | tail -n +2 | while read -r old; do rm -rf "$old"; done
    restart
    ;;
  rollback)
    previous=$(readlink "$base/previous" || true)
    [ -n "$previous" ] && [ -d "$previous" ] || { echo "error: there's no version before to go back to" >&2; exit 1; }
    current=$(readlink "$base/current")
    point current "$previous"
    point previous "$current"
    install -m 644 "$previous/share/swirl/systemd/swirl.service" /etc/systemd/system/swirl.service
    restart
    echo "If it can't read what the newer version wrote: sudo systemctl stop swirl,"
    echo "sudo -u swirl $base/current/bin/swirl-server restore $(basename "$previous"), and sudo systemctl start swirl."
    ;;
  versions)
    echo "Runs: $(basename "$(readlink "$base/current" || echo none)"), before: $(basename "$(readlink "$base/previous" || echo none)")"
    find "$base" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | sort -V
    ;;
  *)
    echo "Usage: $0 [install|rollback|versions]" >&2
    exit 64
    ;;
esac
