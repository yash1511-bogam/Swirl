# Swirl's engine inside the network, for `interop run --placement network` (Docs/COMPATIBILITY.md), and the driver for the
# Linux machine that starts the containers. The context is Packages/TorrentKit, which Package.swift builds for Linux by itself:
#
#   docker build -f Interop/Network/images/swirl/Dockerfile -t swirl-interop/swirl:local .   the image, which `interop run` makes
#   docker build -f Interop/Network/images/swirl/Dockerfile --target build -t swirl-interop/build:local .
#                                                       the build, whose /usr/local/bin/interop is the driver for that machine
#
# The toolchain is the one check.yml's Linux job and Android/Bridge/build.sh use, pinned by its digest. Server/Dockerfile builds
# Swirl Server from the repository's root on an older system, for a package that runs on many; swirl-node only needs this
# package, and only runs here, so its image is the toolchain's with the program in it, and shares its layers with the build.
FROM swift:6.4.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS build
# OpenSSL's headers for remote control's TLS (Linux/COpenSSL), which the package links on Linux. Ubuntu's archive keeps only
# its newest build, so this one is the build day's, as in Server/Dockerfile; the system's own OpenSSL comes with it.
RUN apt-get update && apt-get install -y --no-install-recommends libssl-dev && rm -rf /var/lib/apt/lists/*
# Swift knows the package next door by its folder's name, which Interop/Package.swift says.
WORKDIR /src/TorrentKit
COPY . .
# Both programs in one build. Without Swift's own libraries in them, the driver also runs on a Linux machine without Swift
# (it needs that system's libcurl, OpenSSL and libxml2, as Foundation does).
RUN cd Interop \
  && swift build -c release --static-swift-stdlib \
  && bin="$(swift build -c release --static-swift-stdlib --show-bin-path)" \
  && install -m 0755 "$bin/swirl-node" "$bin/interop" /usr/local/bin/

FROM swift:6.4.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64
COPY --from=build /usr/local/bin/swirl-node /usr/local/bin/swirl-node
# The driver runs it as the user whose files the work folder holds; anyone else gets nobody, never root.
USER 65534:65534
ENTRYPOINT ["/usr/local/bin/swirl-node"]
