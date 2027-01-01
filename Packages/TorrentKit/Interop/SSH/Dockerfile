# One SSH server for Swirl's tests of its own SSH client (Docs/BUILDING.md, "SSH servers"). Debian's release decides the
# version, and its dated snapshot pins every package: OpenSSH 9.2 (bookworm), 8.4 (bullseye) and 7.9 (buster), Dropbear, and
# ProFTPD's mod_sftp, an SFTP server that isn't OpenSSH's.
#
# The base image only follows its tag, since each release has a digest of its own, and the packages it already has may be
# newer than the snapshot's. Before relying on exact versions, pin it here by digest (debian:bookworm-slim@sha256:…, as
# `docker buildx imagetools inspect debian:bookworm-slim` shows it), for each release.
ARG SUITE=bookworm
FROM debian:${SUITE}-slim
ARG SUITE
ARG SNAPSHOT=20250601T000000Z
ARG PACKAGES="openssh-server"
RUN printf 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/%s %s main\n' "$SNAPSHOT" "$SUITE" > /etc/apt/sources.list \
 && rm -f /etc/apt/sources.list.d/* \
 && apt-get -o Acquire::Check-Valid-Until=false update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $PACKAGES openssh-client openssh-sftp-server passwd \
 && rm -rf /var/lib/apt/lists/*
COPY start.sh /usr/local/bin/start.sh
EXPOSE 22
ENTRYPOINT ["/bin/sh", "/usr/local/bin/start.sh"]
