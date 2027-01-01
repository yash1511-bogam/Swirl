# Dante, a SOCKS5 proxy with CONNECT, BIND and UDP ASSOCIATE, for the proxy tests. The user "interop" with the
# password "interop" is for RFC 1929; without a name, it's open too.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache dante-server=1.4.4-r1 && adduser -D -H interop && echo "interop:interop" | chpasswd
COPY sockd.conf /etc/interop/sockd.conf
ENTRYPOINT ["sockd", "-f", "/etc/interop/sockd.conf"]
