# The gateway and the DHT router: one script of the harness's own, on Python's standard library only.
FROM python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
COPY relay.py /opt/interop/relay.py
USER 65534:65534
ENTRYPOINT ["python3", "-u", "/opt/interop/relay.py"]
