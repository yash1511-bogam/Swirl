#!/bin/sh
# NAT from the home network (LAN_ADDRESS) to the interop network (WAN_ADDRESS), then miniupnpd on top of it.
set -eu
interface() { ip -o -4 addr show | awk -v address="$1" '{ split($4, parts, "/"); if (parts[1] == address) { print $2; exit } }'; }
wan=$(interface "$WAN_ADDRESS")
lan=$(interface "$LAN_ADDRESS")
if [ -z "$wan" ] || [ -z "$lan" ]; then
  echo "No interface with $WAN_ADDRESS or $LAN_ADDRESS" >&2
  exit 1
fi
# The chains that miniupnpd fills, named in miniupnpd.conf, and the NAT itself. What comes from outside unasked is dropped
# without an answer, as by most home routers, before it becomes a connection of its own: one that holds the port that a punch
# from inside is about to use would have the NAT give that punch another port, and holepunching would fail.
nft -f - <<EOF
table inet miniupnpd {
  chain forward { type filter hook forward priority 0; policy drop; ct state established,related accept; iifname "$lan" accept; }
  chain input { type filter hook input priority 0; policy accept; iifname "$wan" ct state new drop; }
}
table ip miniupnpd {
  chain prerouting { type nat hook prerouting priority -100; }
  chain postrouting { type nat hook postrouting priority 100; oifname "$wan" masquerade; }
}
EOF
exec miniupnpd -d -f /opt/interop/miniupnpd.conf -i "$wan" -a "$lan" -u "$ROUTER_UUID"
