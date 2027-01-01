#!/bin/sh
# Routes in a client's network namespace, as a home network has them, then it stays for the driver to shape the line.
#
# Docker's internal networks have no default route, and libtorrent takes an address without one for a network that can't
# reach the internet, where it starts no DHT. DEFAULT_ROUTE is an address that nobody has, or a router, so the clients act
# as at home while nothing leaves: the network has no way out, whatever a route says. A route that can't be set stops it here,
# with the reason in its log, rather than leaving a client that tests something else.
set -eu
if [ -n "${DEFAULT_ROUTE:-}" ]; then ip route replace default via "$DEFAULT_ROUTE"; fi
if [ -n "${DEFAULT_ROUTE6:-}" ]; then ip -6 route replace default via "$DEFAULT_ROUTE6"; fi
# Local Peer Discovery's group stays on the cable, for clients that send to it without naming an interface.
ip route replace 224.0.0.0/4 dev eth0
# Clients look at the routes again when an address changes, not when a route does: one comes and goes, for a client that
# started before its routes were there.
ip address add 192.0.2.66/32 dev eth0 && sleep 1 && ip address del 192.0.2.66/32 dev eth0
exec sleep infinity
