#!/bin/sh
# Starts one FTP server for FTPServerTests: the user "swirl" with the password "swirl-test", the certificate for 127.0.0.1 and
# localhost that `certs` made in /certs from the test's own authority, and the kind's own settings. Every server with TLS takes
# data only in the TLS session of the commands, as most servers do. The second argument is the first of its ten ports for data,
# which are the same inside and outside, so the address a server names for them is the one the tests reach.
#
#   start.sh certs                     makes the authority once, and the servers' certificate when it ends within a month
#   start.sh vsftpd|vsftpd-implicit|proftpd|pure-ftpd|plain <first data port>
set -eu
kind="$1"

if [ "$kind" = certs ]; then
  mkdir -p /certs
  # The authority may only vouch for this computer's own names, so a machine that trusts it trusts it for nothing else.
  if [ ! -s /certs/ca.pem ] || [ ! -s /certs/ca.key ]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 -subj "/CN=Swirl FTP test authority" \
      -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -addext "nameConstraints=critical,permitted;IP:127.0.0.1/255.255.255.255,permitted;DNS:localhost" \
      -keyout /certs/ca.key -out /certs/ca.pem
    rm -f /certs/server.pem
  fi
  if ! openssl x509 -checkend 2592000 -noout -in /certs/server.pem > /dev/null 2>&1; then
    printf '%s\n' "subjectAltName=IP:127.0.0.1,DNS:localhost" "extendedKeyUsage=serverAuth" \
      "keyUsage=critical,digitalSignature,keyEncipherment" "basicConstraints=critical,CA:FALSE" > /tmp/server.ext
    openssl req -newkey rsa:2048 -nodes -subj "/CN=127.0.0.1" -keyout /certs/server.key -out /tmp/server.csr
    openssl x509 -req -in /tmp/server.csr -CA /certs/ca.pem -CAkey /certs/ca.key -CAcreateserial -days 365 -sha256 \
      -extfile /tmp/server.ext -out /certs/server.pem
  fi
  chmod 600 /certs/ca.key /certs/server.key
  exit 0
fi

passive="$2"
last=$((passive + 9))
id swirl > /dev/null 2>&1 || useradd -m -s /bin/sh swirl
echo "swirl:swirl-test" | chpasswd
mkdir -p /etc/ssl/swirl /etc/ssl/private /var/run/vsftpd/empty
install -m 644 /certs/server.pem /etc/ssl/swirl/server.pem
install -m 600 /certs/server.key /etc/ssl/swirl/server.key

case "$kind" in
  vsftpd | vsftpd-implicit | plain)
    port=21
    [ "$kind" = vsftpd-implicit ] && port=990
    cat > /etc/vsftpd-swirl.conf << EOF
listen=YES
listen_ipv6=NO
listen_port=$port
background=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=022
chroot_local_user=YES
allow_writeable_chroot=YES
secure_chroot_dir=/var/run/vsftpd/empty
pam_service_name=vsftpd
seccomp_sandbox=NO
utf8_filesystem=YES
pasv_enable=YES
pasv_min_port=$passive
pasv_max_port=$last
pasv_address=127.0.0.1
EOF
    if [ "$kind" != plain ]; then
      cat >> /etc/vsftpd-swirl.conf << EOF
ssl_enable=YES
allow_anon_ssl=NO
force_local_logins_ssl=YES
force_local_data_ssl=YES
require_ssl_reuse=YES
ssl_ciphers=HIGH
rsa_cert_file=/etc/ssl/swirl/server.pem
rsa_private_key_file=/etc/ssl/swirl/server.key
EOF
      [ "$kind" = vsftpd-implicit ] && echo "implicit_ssl=YES" >> /etc/vsftpd-swirl.conf
    fi
    exec /usr/sbin/vsftpd /etc/vsftpd-swirl.conf
    ;;
  proftpd)
    # Without NoSessionReuseRequired in TLSOptions, mod_tls wants the session of the commands on every data connection.
    cat > /etc/proftpd/swirl.conf << EOF
ServerType standalone
ServerName "Swirl test"
DefaultServer on
Port 21
UseIPv6 off
UseReverseDNS off
User nobody
Group nogroup
Umask 022
DefaultRoot ~
RequireValidShell off
AllowOverwrite on
PassivePorts $passive $last
MasqueradeAddress 127.0.0.1
ScoreboardFile /run/proftpd.scoreboard
PidFile /run/proftpd.pid
LoadModule mod_tls.c
<IfModule mod_tls.c>
  TLSEngine on
  TLSRequired on
  TLSProtocol TLSv1.2 TLSv1.3
  TLSRSACertificateFile /etc/ssl/swirl/server.pem
  TLSRSACertificateKeyFile /etc/ssl/swirl/server.key
  TLSVerifyClient off
  TLSRenegotiate none
</IfModule>
<IfModule mod_delay.c>
  DelayEngine off
</IfModule>
EOF
    exec proftpd --nodaemon --config /etc/proftpd/swirl.conf
    ;;
  pure-ftpd)
    # Pure-FTPd reads its certificate and key from one file.
    cat /etc/ssl/swirl/server.pem /etc/ssl/swirl/server.key > /etc/ssl/private/pure-ftpd.pem
    chmod 600 /etc/ssl/private/pure-ftpd.pem
    exec /usr/sbin/pure-ftpd --login unix --noanonymous --chrooteveryone --createhomedir --dontresolve --tls=2 \
      --forcepassiveip 127.0.0.1 --passiveportrange "$passive:$last" --bind 0.0.0.0,21
    ;;
  *)
    echo "Usage: start.sh certs | vsftpd|vsftpd-implicit|proftpd|pure-ftpd|plain <first data port>" >&2
    exit 64
    ;;
esac
