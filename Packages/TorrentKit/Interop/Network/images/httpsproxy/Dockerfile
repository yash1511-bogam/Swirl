# Squid as an HTTPS proxy, for the proxy tests: CONNECT inside TLS on port 3129 (https_port). start.sh makes a test
# authority and the proxy's certificate each time it starts, and leaves the authority's certificate in /authority for those
# who check the proxy's: Swirl inside the network, as /work/proxy-authority/ca.pem.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache squid=7.8-r0 openssl=3.5.10-r0
COPY squid.conf /etc/interop/squid.conf
COPY start.sh /opt/interop/start.sh
ENTRYPOINT ["/bin/sh", "/opt/interop/start.sh"]
