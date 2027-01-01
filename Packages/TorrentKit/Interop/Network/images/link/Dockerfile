# Shares a client's network namespace: gives it its routes (start.sh), and the driver shapes its line with tc netem and resets
# its connections with ss.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache iproute2=7.3.0-r0
COPY start.sh /opt/interop/start.sh
ENTRYPOINT ["/bin/sh", "/opt/interop/start.sh"]
