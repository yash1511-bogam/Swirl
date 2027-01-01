#!/bin/sh
# Starts BiglyBT with its console interface and the Web Remote plugin, from a fresh configuration.
set -eu
mkdir -p /config/plugins
cp -R /opt/interop/plugins/xmwebui /config/plugins/
# Only the first start gets the harness's settings; after that, BiglyBT keeps its own.
[ -f /config/biglybt.config ] || cp /opt/interop/biglybt.config /config/biglybt.config
jar=$(find /opt/biglybt -maxdepth 3 -name BiglyBT.jar | head -n 1)
[ -n "$jar" ] || { echo "BiglyBT.jar is missing" >&2; exit 1; }
home=$(dirname "$jar")
# The console reads commands from its input and stops when that ends, so it gets one that doesn't.
exec sh -c 'sleep 2147483647 | exec java -Xmx1g -Djava.awt.headless=true -Dazureus.config.path=/config \
  -Dazureus.install.path="$1" -Dazureus.infer.app.name=false -cp "$1/*" com.biglybt.ui.Main --ui=console' biglybt "$home"
