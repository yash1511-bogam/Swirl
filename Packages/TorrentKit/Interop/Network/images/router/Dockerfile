# A home router: NAT between a home network and the interop network, with UPnP IGD 2, NAT-PMP and PCP from miniupnpd.
# For port forwarding, the connection check and holepunching.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache miniupnpd-nftables=2.3.10-r0 nftables=1.1.7-r1 iproute2=7.3.0-r0
COPY start.sh miniupnpd.conf /opt/interop/
ENTRYPOINT ["/bin/sh", "/opt/interop/start.sh"]
