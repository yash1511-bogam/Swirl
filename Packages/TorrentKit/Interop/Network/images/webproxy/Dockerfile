# tinyproxy, an HTTP proxy with CONNECT to any port, for the proxy tests. Only the user "interop" with the password
# "interop" may use it, with Basic (RFC 7617): everyone else gets 407.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache tinyproxy=1.11.3-r0
COPY tinyproxy.conf /etc/interop/tinyproxy.conf
USER 65534:65534
ENTRYPOINT ["tinyproxy", "-d", "-c", "/etc/interop/tinyproxy.conf"]
