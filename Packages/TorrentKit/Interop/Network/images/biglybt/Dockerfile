# BiglyBT without its windows, driven through its Web Remote plugin (xmwebui), which speaks Transmission's RPC.
# Both downloads are checked against their checksums.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS fetch
ADD --checksum=sha256:908f7a66523f05672a4507ca3dda20f26e8036afe57b6fda428681c4c75f181a \
  https://github.com/BiglySoftware/BiglyBT/releases/download/v4.2.0.0/GitHub_BiglyBT_unix.tar.gz /fetch/biglybt.tar.gz
ADD --checksum=sha256:0713da2b9eb995724321ebf11cc5a1eae633137a861a214b9666628af652c73f \
  https://files.biglybt.com/plugins/xmwebui_1.3.3.biglybt /fetch/xmwebui.zip
# BiglyBT puts a few bytes of its own before the plugin's archive. Alpine's small unzip can't read it then, and the whole one only
# warns about them (1).
RUN apk add --no-cache unzip=6.0-r16 && mkdir -p /out/opt/biglybt /out/plugins/xmwebui \
  && tar -xzf /fetch/biglybt.tar.gz -C /out/opt/biglybt \
  && { unzip -q /fetch/xmwebui.zip -d /out/plugins/xmwebui || [ $? -eq 1 ]; } \
  && test -s /out/plugins/xmwebui/plugin.properties

FROM eclipse-temurin:25-jre-noble@sha256:e1f573688f5faf6da5726c0edc3a52bfd8b160f512532ba3aa5a37a79d5c9ffb
COPY --from=fetch /out/opt/biglybt /opt/biglybt
COPY --from=fetch /out/plugins /opt/interop/plugins
COPY biglybt.config start.sh /opt/interop/
ENV HOME=/config
ENTRYPOINT ["/bin/sh", "/opt/interop/start.sh"]
