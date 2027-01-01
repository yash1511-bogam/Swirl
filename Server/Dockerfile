# syntax=docker/dockerfile:1
# Swirl Server's container image (Docs/SERVER.md, "In a container"), from the repository's root, on the processor it's
# built on: x86_64 or arm64.
#
#   docker build -f Server/Dockerfile --build-arg VERSION=0.26 -t swirl-server .
#
# It runs as user 10001, not as root, and only writes to /data and /downloads, so it runs with a read-only system:
#   docker run -d --read-only --tmpfs /tmp -v swirl-data:/data -v /srv/media:/downloads -p 51413:51413 -p 51413:51413/udp swirl-server
#
# The stage `package` is the package for Linux without a container, swirl-server-<version>-linux-<arch>.tar.gz.
ARG SWIFT_IMAGE=swift:6.4.4-jammy
ARG RUNTIME_IMAGE=ubuntu:24.04

# The Swift image of the version Android/Bridge/build.sh uses, on an older system, so that the package runs on systems
# from glibc 2.35 on (Ubuntu 22.04, Debian 12).
FROM ${SWIFT_IMAGE} AS build
ARG VERSION=development
ARG SOURCE_DATE_EPOCH
# OpenSSL's headers for remote control's TLS (Packages/TorrentKit/Linux/COpenSSL).
RUN apt-get update && apt-get install -y --no-install-recommends gnupg ca-certificates curl libssl-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Packages/TorrentKit Packages/TorrentKit
COPY Android/Bridge Android/Bridge
COPY App/Model App/Model
COPY App/Integration/Cloud/CloudPump.swift App/Integration/Cloud/CloudPump.swift
COPY Android/app/src/main/assets/engine Android/app/src/main/assets/engine
COPY Scripts/fetch-media-tools.sh Scripts/fetch-media-tools.sh
COPY Server Server
RUN Server/package.sh "$VERSION" /out

FROM scratch AS package
COPY --from=build /out/*.tar.gz /out/*.sha256 /

FROM ${RUNTIME_IMAGE} AS runtime
ARG VERSION=development
ARG REVISION=unknown
# libcurl and libxml2 for Foundation, OpenSSL for remote control, certificates and time zones, and FFmpeg, from the system, so
# they're updated with it.
RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates tzdata libcurl4t64 libxml2 libssl3t64 ffmpeg \
  && rm -rf /var/lib/apt/lists/* \
  && groupadd --system --gid 10001 swirl \
  && useradd --system --uid 10001 --gid swirl --home-dir /data --no-create-home --shell /usr/sbin/nologin swirl \
  && install -d -o swirl -g swirl -m 0750 /data /downloads
COPY --from=build /out/root/bin/ /usr/bin/
COPY --from=build /out/root/lib/ /usr/lib/
COPY --from=build /out/root/share/ /usr/share/
COPY Server/container.toml /etc/swirl/server.toml
USER 10001:10001
# yt-dlp, FFmpeg and QuickJS only start through Swirl's guard (/usr/lib/swirl/tools/ytdlp, ffmpeg and js/qjs), and QuickJS is the
# build that Server/tools.sh pins by version and SHA-256 for x86_64 and aarch64. They have to start here, as the user the server runs as.
RUN /usr/lib/swirl/tools/ffmpeg -hide_banner -version > /dev/null && /usr/lib/swirl/tools/js/qjs -e 'print(6 * 7)' | grep -qx 42 \
  && /usr/lib/swirl/tools/ytdlp --swirl-isolation > /dev/null
WORKDIR /data
VOLUME ["/data", "/downloads"]
# The port peers connect to (listenPort), remote control's when [remote] turns it on, and the web page's when [web] does.
# The page's files are in /usr/share/swirl/web, from the package's root.
EXPOSE 51413/tcp 51413/udp 7443/tcp 7444/tcp
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=30s --timeout=10s --start-period=3m --retries=3 CMD ["/usr/bin/swirl-server", "health"]
ENTRYPOINT ["/usr/bin/swirl-server"]
CMD ["run"]
LABEL org.opencontainers.image.title="Swirl Server" \
  org.opencontainers.image.description="Swirl's engine on a server: torrents, web downloads, video and audio, feeds and the cloud" \
  org.opencontainers.image.source="https://github.com/yash1511-bogam/Swirl" \
  org.opencontainers.image.documentation="https://github.com/yash1511-bogam/Swirl/blob/main/Docs/SERVER.md" \
  org.opencontainers.image.version="${VERSION}" \
  org.opencontainers.image.revision="${REVISION}"
