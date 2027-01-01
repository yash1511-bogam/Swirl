# opentracker, as Alpine builds it: one program for IPv4 and one for IPv6.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN apk add --no-cache opentracker=0_git20210823-r2 opentracker6=0_git20210823-r2
USER 65534:65534
WORKDIR /tmp
