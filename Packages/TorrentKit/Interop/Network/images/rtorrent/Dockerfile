# rTorrent without its screen, driven through XML-RPC over SCGI on port 5000.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache rtorrent=0.16.12-r0 tini=0.19.0-r3 && mkdir -m 1777 /session
COPY rtorrent.rc /etc/interop/rtorrent.rc
ENTRYPOINT ["/sbin/tini", "--", "rtorrent", "-n", "-o", "import=/etc/interop/rtorrent.rc"]
