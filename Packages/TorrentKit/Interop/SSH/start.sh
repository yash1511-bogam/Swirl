#!/bin/sh
# Starts one kind of SSH server for SSHServersTests: the user "swirl" with the password "swirl-test", the test's key and
# authority from /keys, which the first server makes and the others share, and the kind's own settings. The keys a server shows
# go to /keys too, so the tests can trust them as a person would.
set -eu
kind="$1"
name="$2"

id swirl >/dev/null 2>&1 || useradd -m -s /bin/sh swirl
echo "swirl:swirl-test" | chpasswd
# A second user who needs the key and then a code, as with a second factor.
id twofactor >/dev/null 2>&1 || useradd -m -s /bin/sh twofactor
echo "twofactor:424242" | chpasswd
mkdir -p /keys /home/swirl/.ssh /home/twofactor/.ssh /run/sshd
if mkdir /keys/.lock 2>/dev/null; then
  [ -f /keys/ca ] || ssh-keygen -q -t ed25519 -N "" -f /keys/ca -C "swirl test authority"
  [ -f /keys/user ] || ssh-keygen -q -t ed25519 -N "" -f /keys/user -C "swirl test user"
  [ -f /keys/user-cert.pub ] || ssh-keygen -q -s /keys/ca -I "swirl test" -n swirl,twofactor -V -5m:+52w /keys/user.pub
  touch /keys/.ready
fi
# The first server makes the keys in a moment. One that never does left its lock behind in a run that was cut short.
waited=0
while [ ! -f /keys/.ready ]; do
  waited=$((waited + 1))
  if [ "$waited" -gt 300 ]; then
    echo "No keys in /keys after a minute: remove build/keys and start the servers again" >&2
    exit 1
  fi
  sleep 0.2
done
for home in /home/swirl /home/twofactor; do
  cp /keys/user.pub "$home/.ssh/authorized_keys"
  chown -R "$(basename "$home")" "$home"
  chmod 700 "$home/.ssh"
done

case "$kind" in
  openssh)
    ssh-keygen -A
    # A host certificate for the name the tests use, from the test's authority.
    ssh-keygen -q -s /keys/ca -h -I "$name" -n 127.0.0.1,localhost /etc/ssh/ssh_host_ed25519_key.pub
    cat /etc/ssh/ssh_host_ed25519_key.pub > "/keys/$name.pub"
    # Older versions have no Include, so this goes at the end of the file, before any Match.
    cat >> /etc/ssh/sshd_config <<EOF
HostCertificate /etc/ssh/ssh_host_ed25519_key-cert.pub
TrustedUserCAKeys /keys/ca.pub
PasswordAuthentication yes
ChallengeResponseAuthentication yes
UsePAM yes
# New keys often, so long transfers go through several exchanges.
RekeyLimit 4M 20s
MaxStartups 50
Subsystem sftp internal-sftp
Match User twofactor
  AuthenticationMethods publickey,keyboard-interactive
EOF
    sed -i 's/^Subsystem[[:space:]]*sftp[[:space:]]*\/usr.*$//' /etc/ssh/sshd_config
    exec /usr/sbin/sshd -D -e
    ;;
  dropbear)
    mkdir -p /etc/dropbear
    [ -f /etc/dropbear/ed25519 ] || dropbearkey -t ed25519 -f /etc/dropbear/ed25519 >/dev/null 2>&1 || dropbearkey -t ecdsa -s 256 -f /etc/dropbear/ed25519 >/dev/null
    dropbearkey -y -f /etc/dropbear/ed25519 | grep -E '^(ssh|ecdsa)-' > "/keys/$name.pub"
    # Dropbear runs OpenSSH's sftp-server for SFTP, as on routers and NAS devices.
    exec /usr/sbin/dropbear -F -E -p 22 -r /etc/dropbear/ed25519
    ;;
  proftpd)
    ssh-keygen -q -t ecdsa -b 256 -N "" -m PEM -f /etc/proftpd/hostkey
    cp /etc/proftpd/hostkey.pub "/keys/$name.pub"
    # mod_sftp reads authorized keys in RFC 4716's form.
    ssh-keygen -e -f /keys/user.pub > /etc/proftpd/authorized
    cat > /etc/proftpd/proftpd.conf <<EOF
ServerType standalone
DefaultServer on
Port 22
User nobody
Group nogroup
UseIPv6 off
LoadModule mod_sftp.c
<IfModule mod_sftp.c>
  SFTPEngine on
  SFTPLog /dev/stderr
  SFTPHostKey /etc/proftpd/hostkey
  SFTPAuthMethods publickey password keyboard-interactive
  SFTPAuthorizedUserKeys file:/etc/proftpd/authorized
  SFTPCompression off
  SFTPOptions IgnoreSFTPUploadPerms
</IfModule>
EOF
    [ -f /etc/proftpd/modules.conf ] && sed -i 's/^#\?LoadModule mod_sftp.c/LoadModule mod_sftp.c/' /etc/proftpd/modules.conf || true
    exec /usr/sbin/proftpd --nodaemon -c /etc/proftpd/proftpd.conf
    ;;
  *)
    echo "Unknown kind of server: $kind" >&2
    exit 1
    ;;
esac
