# FTP servers for Swirl's tests of its FTP client (Docs/BUILDING.md, "FTP servers"): vsftpd, ProFTPD with mod_tls and Pure-FTPd.
# Debian's release decides the versions (trixie has vsftpd 3.0.5, the first that continues TLS 1.3 sessions as the tests want),
# and its dated snapshot pins every package. openssl makes the test's authority and the servers' certificate (start.sh).
#
# The base image only follows its tag, as in ../SSH/Dockerfile: before relying on exact versions, pin it here by digest
# (debian:trixie-slim@sha256:…, as `docker buildx imagetools inspect debian:trixie-slim` shows it).
ARG SUITE=trixie
FROM debian:${SUITE}-slim
ARG SUITE
ARG SNAPSHOT=20250901T000000Z
RUN printf 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/%s %s main\n' "$SNAPSHOT" "$SUITE" > /etc/apt/sources.list \
 && rm -f /etc/apt/sources.list.d/* \
 && apt-get -o Acquire::Check-Valid-Until=false update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends vsftpd proftpd-core proftpd-mod-crypto pure-ftpd openssl passwd \
 && rm -rf /var/lib/apt/lists/*
COPY start.sh /usr/local/bin/start.sh
EXPOSE 21 990
ENTRYPOINT ["/bin/sh", "/usr/local/bin/start.sh"]
