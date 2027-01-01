# aria2 with its JSON-RPC on port 6800.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache aria2=1.37.0-r2 tini=0.19.0-r3
COPY aria2.conf /etc/interop/aria2.conf
ENTRYPOINT ["/sbin/tini", "--", "aria2c", "--conf-path=/etc/interop/aria2.conf"]
