#!/bin/sh
# The proxy's certificate, from an authority made for this start only, for its addresses in the network and for the
# gateway's on this computer. The authority's key goes once it signed, so nothing else can get a certificate the tests take.
set -eu
tls=/etc/interop/tls
mkdir -p "$tls" /authority
cd "$tls"
rm -f ./*
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj "/CN=Swirl interop proxy authority" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout ca.key -out ca.pem
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=10.66.0.29" -keyout proxy.key -out proxy.csr
printf '%s\n' "subjectAltName=IP:10.66.0.29,IP:fd66::29,IP:127.0.0.1" "basicConstraints=critical,CA:FALSE" \
  "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth" > proxy.ext
openssl x509 -req -in proxy.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 30 -extfile proxy.ext -out proxy.pem
rm -f ca.key ca.srl proxy.csr proxy.ext
chown squid:squid proxy.key proxy.pem
chmod 0600 proxy.key
# The driver's own user can read, replace and delete it, as with the clients' files.
cp ca.pem /authority/ca.pem.new
chmod 0644 /authority/ca.pem.new
mv /authority/ca.pem.new /authority/ca.pem
chown -R "${INTEROP_UID:-1000}:${INTEROP_GID:-1000}" /authority
exec squid -N -f /etc/interop/squid.conf
