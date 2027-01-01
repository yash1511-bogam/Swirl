# Swirl Server

Swirl Server is Swirl's engine on an always-on computer: a Linux machine, a NAS or a rented server. It does the work itself,
torrents, web downloads, video and audio, feeds and uploads to the cloud, so a phone that's switched off doesn't stop anything.
It's the same engine and the same rules as in the apps: the same shared model and the same calls as the Android app
(`Android/Bridge`), in a program without windows.

This document is for whoever runs one. How it's built is in [ARCHITECTURE.md](ARCHITECTURE.md#swirl-server), and the connection
the apps use to control it in [REMOTE.md](REMOTE.md).

## What it needs

- Any system that runs containers, such as a NAS, on x86_64 or arm64. Or, as a system service, Linux with glibc 2.35 or later,
  libcurl 4, libxml2 2.13 or older (`libxml2.so.2`) and OpenSSL 3 (for remote control): Ubuntu 22.04 and 24.04, Debian 12 and 13,
  and Fedora 45 with its package `libxml2_2.13`. Ubuntu 26.04 only has a newer libxml2, so there it's the container.
- 1 GB of memory is enough, also with files that go straight to the cloud: what's on its way to a destination waits in memory
  that the server shares between its people (see "Memory"), and only pieces that are still incomplete wait on the disk.
- FFmpeg from the system (`apt install ffmpeg`), for video and audio and for converting films for other devices. The image has it.
  Swirl only starts it through a guard of its own (see "Video and audio"), which uses Landlock from Linux 5.13 and Landlock's
  limits on TCP ports from Linux 6.7. Older kernels work, with less of it.

## Installing

The [README](../README.md#linux-server) has every step to copy, from an empty system to the first connected device. This is what
they do, and what else there is.

### As a system service

Install what it needs: `curl libcurl4 libxml2 libssl3 ffmpeg` on Ubuntu and Debian, `curl libcurl libxml2_2.13 openssl3-libs
ffmpeg-free` on Fedora 45. Then download `swirl-server-<version>-linux-<arch>.tar.gz` with its `.sha256` from the
[release](https://github.com/yash1511-bogam/Swirl/releases/latest), check it, unpack it and install it. For version 0.26 on x86_64:

```sh
sha256sum -c swirl-server-0.26-linux-x86_64.tar.gz.sha256
tar -xzf swirl-server-0.26-linux-x86_64.tar.gz
sudo ./swirl-server-0.26-linux-x86_64/install.sh
sudo systemctl enable --now swirl
```

`install.sh` puts the version into `/opt/swirl/<version>`, points `/opt/swirl/current` at it, makes the user `swirl` (sysusers.d),
installs `swirl.service`, and puts the example settings into `/etc/swirl/server.toml` when there are none yet. The service runs
as `swirl`, without any capabilities or privileges, with the system read-only apart from `/var/lib/swirl` and `/var/cache/swirl`.
Its log is in the journal: `journalctl -u swirl`.

### In a container

The image is `ghcr.io/yash1511-bogam/swirl-server`, for x86_64 and arm64, tagged with each version and `latest`.

```sh
docker run -d --name swirl --restart unless-stopped --read-only --tmpfs /tmp \
  -v swirl-data:/data -v /srv/media:/downloads \
  -p 51413:51413 -p 51413:51413/udp \
  ghcr.io/yash1511-bogam/swirl-server:0.26
```

- It runs as user 10001, never as root, and only writes to `/data` (libraries, settings, keys, cache) and `/downloads`. The folders
  you mount there have to be writable for user 10001.
- Its settings are in `/etc/swirl/server.toml` (`Server/container.toml`). Mount your own file there to change them, read-only; it has
  to name the container's folders too: `data = "/data"`, `downloads = "/downloads"` and `cache = "/data/cache"`.
- Its health check asks the status address inside the container (`swirl-server health`).
- It stops within 8 seconds, so Docker's usual 10 are enough. With `stop-within` higher, give `--stop-timeout` more.
- For peers to reach it, the listening port (51413 unless `listenPort` says otherwise) is published for TCP and UDP. Port forwarding on the
  router (UPnP, PCP, NAT-PMP) doesn't work from a container's own network: use `--network host`, or forward the port by hand.

## Settings

Everything is in one file, `/etc/swirl/server.toml` (or where `--config` or `SWIRL_CONFIG` says), in [TOML](https://toml.io).
`Server/server.toml` has every setting with what it does. Without a file, everything is as described here.

```toml
[server]
data = "/var/lib/swirl"          # libraries, settings and keys: users/<name> for each person, keys/ for the keys
downloads = "/var/lib/swirl/downloads"
cache = "/var/cache/swirl"
language = "de"                  # the messages people see in the apps
memory = "256 MB"                # for everyone together; otherwise see "Memory"

[status]
listen = ["127.0.0.1:8471"]

[settings]                       # every setting the apps have, for everyone
downloadLimitEnabled = true
downloadLimit = 10000
```

- `swirl-server check` reads the file and says everything that's wrong at once, each with its line, and starts nothing. The server
  does the same when it starts, and doesn't start with a mistake in the file.
- `[settings]` has every setting of the apps, by the names of the Android bridge's `settings.set` (the `settings` event in
  [MOBILE.md](MOBILE.md#android-bridge)): `downloadLimit`, `maxConnections`, `encryption`, `route`, `queue`, `disk`, `trackers`,
  `blocklists`, `categories`, `watchedFolders` and the others. Values are checked against the engine's own list: a name that doesn't
  exist, a value of the wrong kind or a table the engine can't read is an error with its line.
- **The file and the apps:** a setting from the file applies when it's new in the file or changed there since the last time.
  What someone changes in an app stays, until the owner changes that setting in the file. Each person's folder keeps what was
  applied in `Server Settings.json`.
- **Changing it while it runs:** `systemctl reload swirl` (or `kill -HUP`) reads the file again, checks it, and applies the changed
  settings at once. Changes to people, folders, addresses and keys apply at the next start.
- `downloadFolderPath` isn't set in `[settings]`: each person's downloads are the server's `downloads`, or their own.
- `uploadSlots` without `uploadSlotsAutomatic` stays the most upload slots there are, as before there were Automatic ones;
  with `uploadSlotsAutomatic = true`, or without either, Swirl opens more while the line has room for them.

| Section | Setting | Usually | What it is |
| --- | --- | --- | --- |
| `[server]` | `name` | `Swirl Server` | What devices that connect see |
| | `data`, `downloads`, `cache` | `/var/lib/swirl`, `…/downloads`, `/var/cache/swirl` | Folders, as full paths |
| | `tools` | `<prefix>/lib/swirl/tools` | yt-dlp, QuickJS, and Swirl's guard for them and FFmpeg (see "Video and audio") |
| | `strings` | `<prefix>/share/swirl/strings` | The engine's messages in each language |
| | `language`, `time-zone` | `en`, the system's | For messages and schedules |
| | `memory` | see "Memory" | What's on its way, for everyone together, such as `"256 MB"` |
| | `stop-within` | `8` | Seconds that stopping may take, from 2 to 60 |
| | `log-level` | `notice` | `trace`, `debug`, `info`, `notice`, `warning` or `error` |
| `[status]` | `listen` | `["127.0.0.1:8471"]` | Up to 8 addresses; `[]` turns it off |
| `[streaming]` | `listen` | `[]` | Playing on other devices; off until it listens somewhere |
| | `address` | | Where devices reach it, such as `"http://nas.local:8472"` |
| | `conversions`, `threads` | `1`, `2` | Conversions at once (0 to 8), and FFmpeg's threads for each |
| `[keys]` | `kind` | `file` | `file`, `system`, `password` or `none` (see "Saved passwords") |
| | `file` | `<data>/keys/vault.key` | The key file for `file` |
| | `credential` | `swirl-vault-key` | systemd's credential for `system` |
| `[control]` | `socket` | `<data>/control.sock` | The command line's socket (see "The command line"); `""` turns it off |
| `[compatibility.transmission]`, `[compatibility.qbittorrent]` | see "Programs made for Transmission or qBittorrent" | off | |
| `[remote]` | `enabled` | `false` | Remote control from the apps (see "Remote control") |
| | `listen`, `reach`, `announce` | `["0.0.0.0:7443", "[::]:7443"]`, `homeNetwork`, `true` | Where it listens, who may connect, and whether it's announced in the home network |
| | `addresses`, `rights` | `[]`, `control` | Where devices reach it from outside, and what a new device may do |
| `[web]` | `enabled` | `false` | The web page for browsers (see "The web page") |
| | `listen`, `names` | `["0.0.0.0:7444", "[::]:7444"]`, `[]` | Where it listens, and the names and addresses it's reached at besides the computer's own |
| | `certificate`, `key`, `files` | the server's own, `<prefix>/share/swirl/web` | The certificate chain and its key as PEM files, and the page's files |
| `[settings]` | every setting of the apps | the apps' | See above |
| `[[users]]` | see "Several people" | | |

Amounts are bytes, or text such as `"500 GB"`, `"1.5 TB"` or `"800 MiB"`. Addresses are numbers with a port: `"127.0.0.1:8471"`,
`"[::1]:8471"`, `"0.0.0.0:8471"`.

## Several people

Each person has their own transfers, folders, limits and space, in an engine of their own: a process of its own with its own
library, settings and saved passwords. One person can't see another's transfers, and an engine that ends is started again by
itself, without the others noticing.

```toml
[[users]]
name = "anna"                    # small letters, digits, - and _
space = "500 GB"                 # what her folders may take, at least 1 GB
downloads = "/srv/media/anna"    # otherwise <downloads>/anna
memory = "128 MB"                # otherwise a share of the server's
language = "de"

[users.settings]                 # on top of [settings]
uploadLimitEnabled = true
uploadLimit = 2000

[[users]]
name = "ben"
```

- Without `[[users]]`, the server has one person, `owner`, with the server's own `downloads`.
- Data is in `<data>/users/<name>` unless `data` says otherwise; cache in `<cache>/<name>`. No two people may share a folder, or have
  one inside the other's.
- **Ports:** every engine listens for peers on a port of its own. Whoever has no `listenPort` of their own gets the server's
  (51413 unless `[settings]` says) plus their place in the file minus one: 51413, 51414, … Two people on one port are an error.
- **Space:** when someone's folders (data, downloads and cache) reach their `space`, their unfinished downloads pause and new
  ones are refused, with a message in their language. Seeding goes on. Downloads straight to the cloud are still allowed, since
  they only keep pieces on the server for a while. Once a few percent (at least 1 GB) are free again, what was paused goes on. Swirl
  measures the folders every one to fifteen minutes, longer for larger ones, without following links or entering other disks.
- Logs and numbers never name a person: they say "user 2", by the place in the file.

## Memory

What's on its way, pieces before they're checked and while they go to the cloud, uploads, and blocks for peers, is counted in one
budget for each engine (the engine's memory budget, [ARCHITECTURE.md](ARCHITECTURE.md)). The server has a kind of device of its own
for it, `server`, which allows at most 512 MB.

- Without `memory`, everyone together gets a quarter of what the computer has free when the server starts, at least 64 MB and at
  most 512 MB. In a container or a service with a memory limit (cgroup v2's `memory.max`), it's a quarter of what's left of that.
- People with their own `memory` get it; the others share what's left equally, at least 32 MB each.
- Every five seconds each engine looks at the service's memory and at how long processes waited for memory (PSI): from 85% of the
  service's limit, or when processes waited a fifth of the time, it keeps to half of its budget; from 95%, or when everything waited
  a tenth of the time, to a quarter, as phones do when Android asks. It goes back up half a minute after that's over.

## Saved passwords

Cloud accounts, proxies and other sign-ins are kept encrypted (`SecretFile`), as in the apps: each file with a key of its own
from ML-KEM-1024, which is kept wrapped with AES-256-GCM. Phones wrap it with their secure hardware. A server has none, so its key
comes from one of these, set with `[keys] kind`:

| `kind` | Where the key is | It protects the saved passwords against | It doesn't protect against | Starting |
| --- | --- | --- | --- | --- |
| `file` (usual) | A file of 32 random bytes, `<data>/keys/vault.key`, made at the first start | Copies of the people's folders and backups that don't have the key file | Anyone who can read the key file: root, the user `swirl`, a copy of the whole disk | By itself |
| `system` | systemd's credential `swirl-vault-key`, sealed by the computer's TPM, or by the host's own key without one | A copied or stolen disk: the TPM only opens it on this computer | Someone who controls the running computer as root | By itself |
| `password` | Only in memory, from a password typed at each start (scrypt, N = 2^17, r = 8, p = 1) | A stolen computer or disk, as long as it's switched off | Someone who controls the running computer; a weak password | Someone has to type it |
| `none` | Nowhere | | | Nothing is saved: cloud accounts and proxies with passwords can't be added |

- **A key file** has to belong to the server's user (or to root, readable only by the server's group: `root:swirl`, mode 0440), and
  nobody else may read it: 0600 or 0400. Swirl refuses one that others can read or change, that isn't a file, or that has fewer than
  32 bytes. `swirl-server make-key /path/to/key` makes one; keep a copy somewhere safe, since without it the saved passwords can't
  be opened. In a container, a secret works as the key: `file = "/run/secrets/swirl-vault-key"`, mounted for user 10001 with mode 0400.
- **systemd's credentials:** make the credential once, sealed by the TPM where there is one, then add it to the service:
  ```sh
  head -c 32 /dev/urandom | sudo systemd-creds encrypt --name=swirl-vault-key - /etc/credstore.encrypted/swirl-vault-key
  sudo systemctl edit swirl     # [Service] LoadCredentialEncrypted=swirl-vault-key
  ```
  and set `kind = "system"`. systemd hands it to the service in memory only. The kernel's own keyring and the desktop's Secret
  Service lose the key at every restart or need someone signed in, so they aren't used.
- **A password** is asked in the terminal when `swirl-server run` is started in one, and otherwise through systemd's agents:
  `sudo systemd-tty-ask-password-agent` answers it. Give the service `TimeoutStartSec=infinity` then. It needs at least 12 characters,
  and it's asked twice the first time.
- **Each person's own key** comes from the server's and a random salt in their folder (`Vault Salt`), so one person's files don't
  open with another's key, and the server's key never reaches their engine.
- **Changing the kind** later can't open what was saved before: Swirl refuses to start with another key, rather than putting the
  saved passwords aside. Go back to the key they were saved with, or delete `<data>/keys/check.json` to start without them: the old
  files are then put aside as `.damaged`, not deleted, and people sign in to their cloud accounts again.

## Monitoring

The status address (`[status] listen`, `127.0.0.1:8471` unless the file says otherwise) has:

| Path | Answer |
| --- | --- |
| `/health` | `200 ok` when every engine runs; `503` with `starting`, `stopping`, or which people's engines don't run |
| `/status` | JSON: `version`, `uptime` in seconds, `users`, `running`, `failed`, `stopping`, `streams`, `conversions` |
| `/metrics` | The numbers in Prometheus's text format |

| Metric | Labels | What |
| --- | --- | --- |
| `swirl_build_info` | `version` | 1 |
| `swirl_uptime_seconds`, `swirl_server_resident_bytes`, `swirl_users` | | The server's process |
| `swirl_engine_up`, `swirl_engine_restarts_total` | `user` | Whether each engine runs, and how often it was started again |
| `swirl_download_bytes_per_second`, `swirl_upload_bytes_per_second` | `user` | Speeds |
| `swirl_downloaded_bytes_total`, `swirl_uploaded_bytes_total` | `user` | Since the library was made |
| `swirl_transfers` | `user`, `kind` (torrent, web, media, upload), `state` | Transfers by state, such as `downloading` |
| `swirl_peers`, `swirl_listening`, `swirl_dht_nodes` (`family`) | `user` | Peers, whether peers can connect, DHT nodes |
| `swirl_memory_bytes` (`part`: limit, ceiling, reserved, peak, promised), `swirl_memory_use_bytes` (`use`), `swirl_memory_waiting`, `swirl_memory_pressure` (`level`) | `user` | The memory budget |
| `swirl_process_resident_bytes` | `user` | Each engine's process |
| `swirl_space_used_bytes`, `swirl_space_limit_bytes`, `swirl_space_full` | `user` | For people with `space` |
| `swirl_errors_total` (`kind`: torrent, web, media, problem, watchedFolder), `swirl_call_errors_total` (`code`) | `user` | Errors by kind |
| `swirl_streams`, `swirl_conversions`, `swirl_wrong_secrets_total` | | Playing on other devices |

- The numbers and the status never have names of transfers, files, folders, servers or people, nor addresses or passwords: people
  are `user="2"`, by their place in the file, and every other label is one of Swirl's own words.
- **The log** has the same rules as the apps': what a message says about a file, a server, an address or a password is left
  out, and errors are given by their kind. Under systemd it goes to the journal with each line's level; in a container, to standard
  error.
- Only this computer reaches the status address unless `listen` says otherwise. For Prometheus on another computer, listen on the
  address of a network only it reaches; the numbers have no secrets, but there's no reason to show them to everyone.

## Remote control

Swirl's apps on phones, tablets and computers control the server from afar: transfers, adding, feeds, the cloud and the settings,
as on the device itself ([REMOTE.md](REMOTE.md)). Every connection is TLS 1.3 in which both sides prove their keys, and every
device has rights of its own. It's off until the settings file turns it on:

```toml
[remote]
enabled = true
```

Start the server again (`systemctl restart swirl`), and pair a device:

```sh
sudo -u swirl /opt/swirl/current/bin/swirl-server pair --user anna     # as a system service
docker exec -it swirl swirl-server pair                                 # in a container
```

The terminal shows a QR code, eight digits and the start of the server's key. Scan the code with the device's camera, or open
Swirl there, add a server and type the digits; the device shows the same key. Both work once and for five minutes, and Ctrl-C
closes them. A new device may look, add and control downloads (`control`), unless `--rights look|add|control|manage` or
`[remote] rights` say otherwise; `manage` also changes settings, cloud accounts and the paired devices.

- **Each person's devices** pair with that person (`--user`, which one person can leave out), see and change only their
  transfers, and name only their downloads as folders. A device belongs to one person: to give it to another, remove it first.
  Only one pairing is open on the server at a time.
- `swirl-server devices` lists everyone's devices with their rights and when they were last used (`--user` for one person,
  `--json` for programs). `devices rights <id> <right>`, `devices rename <id> <name>` and `devices remove <id>` change them; the
  id's first four characters are enough. While the server runs, a removed device's connections end at once and its key no longer
  gets through; while it's stopped, the list is changed in its file. Devices with `manage` can do all of it from afar.
- The server's key for remote control is `<data>/keys/remote.key`, sealed with the key of the saved passwords (with
  `kind = "none"`, kept as it is, readable only by the server's user). Keep it with the backups: a new key means pairing every
  device again, so one that can't be opened stops the server (exit 77) rather than being replaced. Each person's devices are in
  `<their data>/Remote Devices.json`.
- The server announces itself in the home network as `_swirl._tcp`, so that devices find it by its name, on interfaces with a
  home network's address only; `announce = false` stops that. Pairing by the QR code doesn't need it.
- The QR code and what a device hears when it connects name only the addresses remote control listens on: with `listen` on one
  address, only that one, each with its own port; with `0.0.0.0` or `::`, the addresses of every interface of that kind. Both
  leave out what `reach` doesn't let connect, and put `addresses` first.
- Changes to `[remote]` apply at the next start. The log says when a device paired, by the person's number, never with names,
  addresses or keys.

| `[remote]` | Usually | What it is |
| --- | --- | --- |
| `enabled` | `false` | Remote control from the apps |
| `listen` | `["0.0.0.0:7443", "[::]:7443"]` | Up to 8 addresses. The usual ones leave out IPv6 where the computer has none; those of the file all have to work |
| `reach` | `homeNetwork` | Who may connect: `homeNetwork` (private addresses and the home network's IPv6), `homeAndVPN` (also Tailscale's), or `anywhere` |
| `announce` | `true` | Announce the server in the home network |
| `addresses` | `[]` | Where devices reach it from outside, such as `"nas.tail1234.ts.net:7443"`: up to 8, before the home network's in the QR code |
| `rights` | `control` | What a new device may do |

### From outside the home network

1. **Tailscale or a VPN of your own** is the recommended way: nothing is open to the internet. With Tailscale on the server, set
   `reach = "homeAndVPN"` and add its Tailscale name to `addresses` (`"nas.tail1234.ts.net:7443"`), so that devices use it when
   they're away.
2. **A forwarded port**: forward TCP 7443 on the router to the server, set `reach = "anywhere"`, and add the router's name or
   address to `addresses`. The port is then reachable by everyone, and only pairing and the keys protect it; every failed try
   makes its address wait longer, up to 15 minutes. Swirl's own port forwarding (`portMapping`) is for peers, not for this.

### Firewall and containers

- Remote control is TCP 7443 (`listen`), and announcing is UDP 5353 to 224.0.0.251 and ff02::fb. Open them for the home network
  only, such as with ufw: `sudo ufw allow from 192.168.0.0/16 to any port 7443 proto tcp` and
  `sudo ufw allow from 192.168.0.0/16 to any port 5353 proto udp`.
- In a container, publish the port (`-p 7443:7443`), and add the computer's own address to `addresses`, since the container only
  knows its own network. Announcing needs `--network host`, since multicast doesn't cross Docker's network; pairing by the QR code
  works without it.

## The web page

Every device with a browser, also one without Swirl, controls the server through Swirl's web page: transfers, adding, details,
feeds, video and audio, the cloud with playing, the settings and the paired devices, as far as its rights go
([REMOTE.md](REMOTE.md#the-web-page)). It's HTTPS on a port of its own, and off until the settings file turns it on:

```toml
[web]
enabled = true
names = ["nas.tail1234.ts.net"]              # the names browsers use; the first one goes into invitations
certificate = "/var/lib/swirl/keys/web.crt"  # the chain and its key as PEM files, such as `tailscale cert` makes them
key = "/var/lib/swirl/keys/web.key"
```

Start the server again, and invite a browser:

```sh
sudo -u swirl /opt/swirl/current/bin/swirl-server invite anna      # as a system service
docker exec swirl swirl-server invite anna                          # in a container
```

The terminal shows a link, as text and as a QR code, and eight digits. Open the link in the browser, or open the page there and
type the digits: both work once and for five minutes, and three wrong codes end them. The browser then makes a passkey, or a
password of at least 10 characters with a code from an authenticator app, whose QR code the page shows. It may do what
`--rights look|add|control|manage` says, `[remote] rights` otherwise; `--name` suggests the name a password signs in with.
A browser that manages invites others from the page's settings too, and every device that manages can with `remote.invite`
([REMOTE.md](REMOTE.md#signing-in)). One invitation is open on the server at a time: a new one ends the one before.

- **The server's own pages** are under Settings › This Server: its time plans and conditions with the week they make, the route with
  the proxy, the watched folders, backups (made into a file on the server, always with a password), restoring and moving in from
  another app, bans and blocklists, statistics with the history, which the browser saves as a file itself, and the diagnostics
  report. Web downloads move in the queue, get a speed limit of their own, mirrors and Replace Link for a link that expired;
  transfers super seed, and a transfer's peer can be banned. A proxy's password is only ever sent, and the page only says whether
  one is saved. The server can't tell its battery, heat, Wi-Fi name or whether someone uses it, and the page says so where the
  conditions are. What a browser may only look at, it sees without the controls (REMOTE.md, "Rights").
- **Each browser is a paired device** of its person, with `system` "web", in `swirl-server devices` and wherever paired devices
  are listed, with rights of its own. Removing it ends its sessions and its socket at once, and deletes its passkeys and its password; a removed
  browser needs a new invitation. A session lasts 7 days without use and 30 days at most; signing out ends it, or every session of
  that browser.
- **Passkeys need a name** with a certificate the browser trusts: Tailscale's (`tailscale cert nas.tail1234.ts.net`, then give the
  files to the server's user) or your own domain's. With a bare address or the server's own certificate, browsers warn first and
  it's the password and the code. The page only answers its own names and the computer's own names and addresses (Host), so other
  websites can't reach it through their names.
- **Who may connect** is `[remote] reach`, also while `[remote]` itself is off. Every failed try makes the next one from that address,
  and for that name, wait longer, up to 15 minutes; a wrong name, password or code take the same time and get the same answer.
- Passwords are kept only as scrypt, and the passkeys, the authenticators' secrets and the sessions (only the SHA-256 of their
  cookies) in `<their data>/Web Sign-ins.json`, sealed with the key of the saved passwords (with `kind = "none"`, readable only by
  the server's user). One that can't be opened is put aside as `.unreadable`, and browsers need a new invitation.
- Files play in the browser while they download, and once they're done, from the page's own address with the session's cookie and
  the file's secret; what the browser can't play, the server converts as it goes (see "Watching from the server").
- The page is TCP 7444 (`listen`): open it for the home network only, such as `sudo ufw allow from 192.168.0.0/16 to any port
  7444 proto tcp`. In a container, publish it (`-p 7444:7444`) and add the computer's name or address to `names`, since the
  container only knows its own network.
- `swirl-server check` also checks the page's files and the certificate. The log says when a browser was invited, set up or
  removed, by the person's number, never with names, addresses or links. Changes to `[web]` apply at the next start.

| `[web]` | Usually | What it is |
| --- | --- | --- |
| `enabled` | `false` | The web page |
| `listen` | `["0.0.0.0:7444", "[::]:7444"]` | Up to 8 addresses. The usual ones leave out IPv6 where the computer has none |
| `names` | `[]` | Up to 16 names or addresses without a port, besides the computer's own name and addresses. Invitations name the first |
| `certificate`, `key` | the server's own, which browsers warn about | The certificate chain and its private key, as PEM files, together |
| `files` | `<prefix>/share/swirl/web` | The page's files, which the package installs |

## Video and audio

yt-dlp looks up and downloads videos and music from websites as in the apps, with QuickJS (quickjs-ng 0.19.0, as on a Mac) for
the sites that need JavaScript, such as YouTube, and FFmpeg puts picture and sound together and converts them. FFmpeg takes apart
files from anyone and QuickJS runs scripts from sites, so neither starts by itself: `tools/ffmpeg` and `tools/js/qjs` are Swirl's
guard (`Packages/TorrentKit/Linux/CLinux/ToolGuard.c`), which yt-dlp and the server start instead. It starts the system's FFmpeg
(`tools/system/ffmpeg`, a link to `/usr/bin/ffmpeg`) or QuickJS (`tools/quickjs`) with only what the run needs. Don't put another
program at `tools/ffmpeg`, and no `ffprobe` beside it, since yt-dlp would start that one as it is.

- **Where FFmpeg may go.** Its command line is read the way FFmpeg reads it. Inputs from the web are http and https only, each
  through Swirl's relay, which takes the way of video and audio in the route's settings, and each with a list of the protocols that
  it and the parts of its playlists may use. rtmp, rtsp, srt, tcp, udp, tls, ftp and every other protocol are refused with a
  message that says so, and so are outputs to the network, options that write elsewhere or listen, filters that open addresses
  or load code, and devices. Only the exact name `localhost` and loopback addresses by their number are this computer, never a
  name such as `x.localhost`. The server's conversions for watching read the one address of the engine on this computer, and only
  kinds of files that hold films and songs. Joining what comes through pipes, QuickJS, and FFmpeg's answers to yt-dlp's questions
  get no network at all.
- **yt-dlp** starts through the guard too, as `tools/ytdlp`, which the engine hands the program to start: the bundled
  `tools/yt-dlp/yt-dlp_linux` (or `_aarch64`), or a newer one that was checked against yt-dlp's signature, which it only reads and
  runs. It reads the system's files and its own program, writes only into a folder of its own for the run (`Media/Scratch`, its home
  and where it unpacks itself), the download's folder and its cache, reads only the lookup it's given, and runs only itself, the
  guard and the tools behind it. Over TCP it reaches only the relay, from Linux 6.7, and its environment has nothing of the engine's
  but the relay and those folders. The same seccomp filter holds, except that it may signal the programs it started, by their
  number, but never a group, everyone or the engine; from Linux 6.12 Landlock keeps its signals to its own programs. It has at most
  10 minutes of processor time to look a link up and a day to download, and room for 512 more processes and threads besides what
  the server's user runs.
- **The kernel's limits**, each where the kernel has it: no new privileges; resource limits (no core files, at most 1,024 open
  files, an address space of twice the memory and at least 8 GB); a network namespace without any network for runs that need none, where
  unprivileged user namespaces are allowed; Landlock (Linux 5.13), so that it reads only the system's programs, libraries and
  certificates and its own download, writes only into that download's folder and executes only the tool, and from Linux 6.7 connects
  over TCP only to the one port it needs and listens nowhere; and a seccomp filter: no UDP, raw, packet, netlink or Unix sockets,
  no io_uring, no namespaces, no tracing of other processes, and signals only to itself.
- **What this system allows** is in the log when the server starts ("yt-dlp, FFmpeg and QuickJS run with: …"), and `swirl-server check` says
  it too. Under `swirl.service` the network namespace stays off, because `RestrictNamespaces=yes` is safer for the engines, and
  Docker's usual seccomp profile doesn't allow it either; those runs can't make any socket all the same.
- **What it doesn't cover.** Before Linux 5.13 there's no Landlock, so yt-dlp, like FFmpeg, can read what the server's user can,
  and before 6.12 a yt-dlp that a site took over can end other programs of the server's user by their number. A video that takes
  FFmpeg over in a run that reads from the web reaches the web through the relay, as yt-dlp does, and before Linux 6.7 it can open
  TCP connections anywhere, since then only the check of the command line keeps FFmpeg to the relay. That check can't see into a
  playlist: one that a hostile site serves can name its parts as `httpproxy://host/…`, which FFmpeg's list of protocols has to
  allow for https through the relay, and before 6.7 FFmpeg then fetches them from that host past the relay and the route. From 6.7 Landlock allows the
  relay's port on any address, since it limits ports, not addresses. Without Landlock it can read what the server's user can. The program that loads FFmpeg
  can load others, which Landlock doesn't see as executing them.

## Watching from the server

Files play on any device while they still download. `torrent.streamURL`, `media.playURL` and `cloud.playURL` give the server's
address for a file to devices that control it, instead of the engine's own, which only works on the server itself:
`/play/<secret>/<name>`, with a secret of 256 random bits for each file, which works for six hours after it was last used and a day
at most. Players can seek, since their ranges go to the engine, and the engine fetches the pieces under the read head first.
What a player asks for beside the file, such as a playlist's parts, stays in its folder: a part of the path that's `.`, `..` or
empty, a backslash, NUL, or a dot, slash or backslash written as an escape is refused, while a name with dots in it, such as
`Film..mkv`, plays like any other.

- `?convert=1080p`, `720p`, `480p` or `audio`, with `&start=<seconds>` for where to begin, has FFmpeg make a fragmented MP4 (H.264
  and AAC, or AAC alone) that suits the device and its line, as it goes. `[streaming] conversions` says how many may run at once.
- The apps ask for the same conversions through remote control's connection, where the device can't play a file as it is or a
  smaller quality suits its line (REMOTE.md, "Converting while it plays"): the server cuts what FFmpeg makes into a playlist that
  grows, a little ahead of what's watched, and `[streaming] conversions` counts theirs and the web page's together. A finished video
  or song that's a file on the server is converted too: FFmpeg reads it from the engine's own address for it, as a torrent's file or
  a file in the cloud, and never opens the file, for the web page as well. Without FFmpeg among the tools, or with `conversions = 0`,
  the apps say that the server can't convert, and the web page doesn't offer it.
- Paired devices play through remote control's own connection, encrypted, with a stream for each file that only that device can
  read (REMOTE.md, "Playing from the server"). `[streaming] listen` serves the same files over plain HTTP for players that can't
  use it, such as a TV, which is off unless the file turns it on: only for the home network, or behind a VPN such as Tailscale.
  With `[streaming] address`, devices get that address too (`playAddress`). Whoever tries 20 wrong secrets in a minute waits five
  minutes.

## Updating and going back

- **Packages:** install the new version with its `install.sh`. The one before stays in `/opt/swirl`, and
  `sudo /opt/swirl/current/install.sh rollback` goes back to it. `install.sh versions` lists them. Only the newest three stay.
- **Containers:** every version has its own tag, and they stay: go back by starting the tag before, such as
  `ghcr.io/yash1511-bogam/swirl-server:0.26`, with the same volumes.
- **Libraries and settings keep working across versions**, as in the apps: a newer version reads what an older one wrote. Before a
  version opens a person's library for the first time, it keeps a copy of the library, the lists and the settings as the version
  before left them, in `<their data>/Earlier Versions/<version>` (the three latest). If an older version can't read what a newer one
  wrote, stop the server and put the copy back with `swirl-server restore <version>`, as the server's user:
  ```sh
  sudo systemctl stop swirl
  sudo -u swirl /opt/swirl/current/bin/swirl-server restore 0.26
  sudo systemctl start swirl
  ```
  What changed since that copy (transfers added since, for example) is gone then; downloaded files stay where they are.
- Images and packages come with a signed proof of where they were built, and the image with a list of what's inside
  ([RELEASE.md](RELEASE.md#swirl-server)).

## Stopping

`systemctl stop swirl`, `docker stop` or Ctrl-C stop every engine at once: each saves its library and what's on its way, and tells
its trackers that its transfers stopped, for at most 300 milliseconds. An engine that's still running after three quarters of
`stop-within` gets SIGTERM, and one that's still there at the end is ended, so the server is gone within `stop-within` (8 seconds
unless the file says otherwise). A second Ctrl-C ends it at once.

## Programs made for Transmission or qBittorrent

Sonarr, Radarr, browser extensions, phone apps and home automations that know how to talk to Transmission or qBittorrent can
talk to Swirl Server instead, without changes: it has Transmission's RPC (`/transmission/rpc`, protocol 17 of Transmission 4.0)
and qBittorrent's WebUI API v2 (`/api/v2/…`, as qBittorrent 4.6.7 with WebAPI 2.9.3 has it, with qBittorrent 5's `stop` and
`start` too). Their protection is weaker than remote control's (REMOTE.md), so each one is off until the file turns it on, and
then:

- **Only the home network**, by remote control's rules (private and link-local addresses, IPv6 addresses of the server's own
  networks; `reach = "home-and-vpn"` adds Tailscale's), **or an encrypted address in front of it**: a reverse proxy with HTTPS
  that the owner sets up, such as Caddy, nginx or `tailscale serve`, listed in `proxies`. A request from a proxy counts as
  encrypted only when its `X-Forwarded-Proto` (or `Forwarded`) says `https`, and comes from whom its `X-Forwarded-For` names;
  a proxy that doesn't say is refused. List every proxy on this computer, or everyone behind it looks like this computer.
- **Always a password**, kept in the file only as a scrypt hash (N = 2^17, r = 8, p = 1, unless `swirl hash-password --cost`
  says otherwise): `swirl hash-password` asks for it twice and prints what goes into `password-hash`. Checking one takes 128 MB
  for a moment, one at a time; a sign-in that worked is then remembered for its session, or for an hour with Transmission's
  authentication, which comes with every request. Every wrong one makes the address wait longer: 1, 2, 4 … seconds, at most 15
  minutes. Keep the file readable only by root and the server's group (`install.sh` makes it 0640).
- **Rights of their own**, which never include managing the server: `add` (torrents and magnet links), `control` (start, stop,
  check, remove from the list, priorities, files, trackers, limits, labels, categories, moving and renaming, and the speed
  limits of everything) and `delete` (the downloaded files with a transfer). Looking is always allowed. Every other setting,
  feeds, cloud accounts and devices stay for Swirl's apps: such a change is refused, unless it's the value there already, as
  programs often send back what they read. Folders have to be inside the person's downloads.
- **Against websites**: the Host header has to be an address, `localhost`, this computer's name or one of `hosts`, so that DNS
  rebinding gets nowhere. Transmission's interface wants its `X-Transmission-Session-Id`, which only a 409 hands out; qBittorrent's
  refuses requests whose `Origin` or `Referer` names another site (`origins` lists a browser extension's own), its cookie is
  `HttpOnly` and `SameSite=Strict`, and changes have to be POSTs. No answer allows other origins or frames.
- **Limits**: 600 requests a minute from one address, 32 connections for each address it listens on, 16 MB for a request
  (a torrent file), 8 KB before signing in, 64 MB of bodies for everyone at once.

```toml
[compatibility.qbittorrent]
enabled = true
address = "0.0.0.0"              # or a list; with port, the address it listens on
port = 8080
user = "swirl"
password-hash = "$scrypt$ln=17,r=8,p=1$…"
person = "anna"                  # whose transfers, with several people; the first one's otherwise
rights = ["add", "control"]      # and "delete"
hosts = ["nas.local"]
```

Transmission's section has the same settings, with port 9091 and without `origins`. Behind a reverse proxy, let it listen on
`127.0.0.1` and name the proxy and its name: `address = "127.0.0.1"`, `proxies = ["127.0.0.1"]`, `hosts = ["swirl.example.org"]`;
Caddy's `swirl.example.org { reverse_proxy 127.0.0.1:8080 }` sends both headers by itself. In a container, publish the ports only
on the home network's address (`-p 192.168.1.5:8080:8080`).

**How Swirl's things map.** Categories are Swirl's categories, by their names, with their place as qBittorrent's save path;
tags and Transmission's labels are Swirl's labels. Hashes are the v1 info hash, or the first 40 digits of the v2 one. A web
address to add is fetched by the engine itself, along its route, and only from a public address, since no person typed it
into the apps; the torrent goes into the usual folder. Seeding goals set by a program are kept as it set them. Transmission's
speeds are KiB/s, which its `units` say; qBittorrent's are bytes a second.

**What has no equivalent** is answered as the program expects when it's off or empty: Transmission's bandwidth groups (none),
idle seeding limits, scripts, `session-close` (refused), `torrent-set-location` without `move` (refused: Swirl moves files
itself), renaming a folder inside a torrent (refused), and a torrent file named by its path on the server (refused);
qBittorrent's RSS and search (not there), its log (empty), `editCategory` and `removeCategories` (refused, for the apps),
`createTags` (a label exists once a transfer has it), first and last pieces first and automatic management (accepted, without
effect), `buildInfo` (empty), and the bytes of this session alone (0). Seeding time is counted from when a download finished.
`port-test` and `connection_status` come from Swirl's connection check, never made up; `port-test` starts a new one only with
`control`, and otherwise answers with the last one's result.

Programs that work by the descriptions, for the owner to check with these versions:

| Program | Version | Interface | Checked |
| --- | --- | --- | --- |
| Sonarr | 4.0 | Transmission, qBittorrent | |
| Radarr | 5.x | Transmission, qBittorrent | |
| Lidarr | 2.x | Transmission, qBittorrent | |
| Prowlarr | 1.x | Transmission, qBittorrent | |
| Home Assistant's integrations | 2024.12 | Transmission, qBittorrent | |
| Transmission Remote GUI (transgui) | 5.18 | Transmission | |
| Tremotesf | 2.7 | Transmission | |
| Torrent Control (browser extension) | 2.4 | Transmission, qBittorrent | |
| qbittorrent-api (Python) | 2024.11 | qBittorrent | |
| qBitControl (iPhone) | 2.x | qBittorrent | |

## Commands

| Command | What it does |
| --- | --- |
| `swirl-server run` | Runs the server (the usual) |
| `swirl-server check` | Checks the settings file and the key, says which of the kernel's limits FFmpeg and QuickJS get, and starts nothing |
| `swirl-server health` | Asks the running server whether all is well: 0 when it is |
| `swirl-server make-key [file]` | Makes a key file for the saved passwords |
| `swirl-server restore <version>` | Puts back each person's library as that version left it |
| `swirl-server pair [--user <name>] [--rights <right>]` | Pairs a device for remote control (see "Remote control") |
| `swirl-server devices [rights\|rename\|remove <id> …] [--user <name>] [--json]` | Lists the paired devices, or changes one |
| `swirl-server invite <name> [--rights <right>] [--name <sign-in>]` | Invites a browser to the web page (see "The web page") |
| `swirl-server connections …` | The cloud connections, as `swirl connections` (see "Cloud connections"), which gets every word after `connections`, `--help` and `--version` too |
| `swirl-server version` | Says the version |

Exit codes: 64 for a wrong command, 69 when the running server can't be reached, 70 when no engine started, 71 when an address can't
be listened on, 73 for folders that can't be made, 75 when another server uses the same folders, 77 for the key, 78 for the settings
file. `pair` ends with 0 once a device paired, 1 when the code ended without one, and 130 after Ctrl-C. systemd doesn't try again after
64, 75, 77 and 78, since those don't get better by themselves.

## The command line

`swirl` controls Swirl Server from a terminal or a script, on Linux and on the Mac. The package puts it in `/usr/local/bin`,
with completions for bash; the image has it too (`docker exec swirl swirl list`). On a Mac it comes inside the app, and updates with
it: `sudo ln -sf /Applications/Swirl.app/Contents/Helpers/swirl /usr/local/bin/swirl` puts it on the path (Docs/BUILDING.md, "The
command line on a Mac").

```sh
swirl list --filter downloading
swirl add ~/Downloads/debian.torrent "magnet:?xt=urn:btih:…" https://example.org/file.torrent --category tv
swirl pause aaf4c6 && swirl resume all
swirl speed --down 5000 --up off
swirl settings set maxConnections=300
swirl status --json
```

- **On the server itself** it talks to `[control] socket` (`<data>/control.sock`), whose permissions are the check: the server's
  user and its group may use it, for every person (`--user anna`), with every right. Add your own user to the group `swirl` to
  use it without sudo. `swirl pair` and `swirl devices` there go to remote control's own socket, as `swirl-server pair` and
  `devices` do, which only the server's user and root may use.
- **From another computer**, `swirl pair <link>` (the QR code's link) or `swirl pair --code 1234 5678 --address nas.local:7443`
  pairs it like a phone, and `--server <name>` then sends every command there through remote control, with the rights it got.
  Its key is in `~/.config/swirl` on Linux and in the keychain on the Mac. `swirl servers` lists the servers; `servers forget`
  also takes the computer off the server.
- **On the Mac** there's no socket: the app, or its background part while it's closed, answers remote control when it's on in
  Settings, and `swirl pair --code … --address 127.0.0.1:7443` pairs the command line with it like any other device.
- `swirl add` reads a torrent file on this computer and sends it along, up to 11 MB to the server's socket and up to 3 MB to a
  paired server, whose messages are smaller. Magnet links go as they are. On the server itself a web address is opened as a link
  pasted into the apps, along the server's route, so a torrent's address becomes a transfer; a paired server takes it as a web
  download of its own, so there the file is only downloaded.
- Transfers are named by the start of their hash (as `swirl list` shows it), their whole name, or `all`. `--json` prints one JSON
  document instead of words, also for errors. `swirl completions bash|zsh|fish` prints completions; `swirl help <command>` says more.
- What comes from elsewhere, such as the names of transfers, files and devices, paths, trackers' addresses and what the engine or a
  paired server says, is printed without control characters and the escape sequences they start, and without the marks that turn
  text around, so that a hostile name can't command the terminal or pass for another one (`TerminalText` in ServerCore). `swirl-server
  pair` and `devices` do the same. `--json` keeps every name as it is, with those characters written as `\u` escapes.
- **Backups**: `swirl backup` lists the automatic copies, newest first, and their folder. `swirl backup create <file>` writes everything
  into one file on the server (`.swirlbackup` is added); `--encrypt` asks twice for a password without showing it, or `--stdin` reads one
  line, and then the saved passwords go into it too. `swirl backup restore <file|copy|latest>` opens a file, an automatic copy by its name
  or the newest one, asks for its password when it has one, and brings back the transfers, settings, feeds and connections (`--only
  transfers,feeds` for some), with `--map 'D:\Films=/srv/media/films'` for a folder of the backup, `--fallback <folder>` for what has no
  place, `--replace` for transfers that are here already and `--check full`; the server suggests the other folders. The server then
  starts that person's engine again by itself, which puts the settings and feeds in place: its transfers stop and are saved as when
  the server stops, and go on by themselves. Devices and the web page see it restart. While the engine makes a backup, a torrent or
  another restore, which that would cut off, or while the server stops, the restore says that they come back at the next start
  (`systemctl restart swirl`). A restore that finishes while the engine starts again already, after another one, says that this
  start puts its settings and feeds in place too. A restore from the apps or the web page does the same.
- **Moving in**: `swirl import <folder>` brings the transfers of qBittorrent, Transmission, Deluge or µTorrent from their folder on the
  server, such as qBittorrent's `BT_backup`, with `--client` when the app isn't found by itself, `--map` and `--fallback` as above, and
  their categories as labels. They come paused unless `--keep-states`, so that two apps never write the same files; `--dry-run` shows
  what would come in, and where.
- **The proxy's password**: `swirl proxy-password` asks twice for the password of the proxy in the route's settings, without showing it,
  or reads one line with `--stdin`, and keeps it in the person's encrypted store; `--clear` removes it. It's never an argument that `ps`
  would show, and nothing answers with it.
- On the server itself these read and write files as the server's user, for the person `--user` names. With `--server` the files have
  to be inside the folders the server allows and the computer needs the right to manage it; a backup is then always encrypted, and what
  a restore or an import brings back stays inside those folders ([REMOTE.md](REMOTE.md), "Rights").
- Exit codes: 0 done, 1 refused or not found, 64 a wrong command, 65 input that can't be used, 69 the server can't be reached,
  75 it's busy, 77 not allowed.

## Cloud connections

The server uploads to cloud connections of its own: Amazon S3, Backblaze B2, Cloudflare R2, Google Cloud Storage and Azure with keys,
and SFTP, FTP/FTPS, WebDAV and SMB with an address and a password. It keeps their passwords and keys in its own encrypted store (see
"Saved passwords"; with `kind = "none"` none can be added), and never sends them anywhere. They're added, changed, tested and removed:

- **In the apps and on the web page**, while the server is shown, by a device or browser with the right to manage it: the same form
  as for a device's own connections, sent over the encrypted connection as the bridge's `cloud.connect` ([REMOTE.md](REMOTE.md)). The
  server checks a connection by saving a small file there. What it keeps isn't shown again, and a field that's left empty keeps it. A
  key in a phone's Keystore or a Mac's Secure Enclave only signs on that device, so an SFTP connection of the server uses a password or
  a private key that's pasted or picked as a file. Without `manage`, the pages say so instead of offering the form.
- **On the server**, with `swirl connections`, or `swirl-server connections`, which runs it with the same settings file:

```sh
swirl connections
swirl connections add s3 --name Films --key-id AKIA… --region eu-central-1 --bucket films
swirl connections add sftp --name NAS --host nas.local --username anna --private-key ~/.ssh/id_ed25519
swirl connections change Films --secret
swirl connections test NAS
swirl connections remove Films
```

- Secrets are never arguments, which everyone on the computer sees while the command runs (`ps`) and the shell keeps: `add` asks for
  those its service needs in the terminal, without showing them, and `change` for `--password` and `--secret`. `--stdin` reads them from
  standard input instead, one line each, for scripts. A private key is read from its file; with `--password`, the password is its
  passphrase. An address with a password in it (`https://anna:secret@…`) is refused.
- An SFTP server that's new, or whose key changed, shows its key's fingerprint before anything about the person is sent: type `yes`, or
  paste the fingerprint its owner gave you, which the server compares with all of its keys. Without a terminal, run the command again
  with `--trust <fingerprint>`.
- The fields are `--key-id`, `--account-id`, `--account-name`, `--region`, `--bucket` (`--container` for Azure), `--host` (WebDAV's
  whole address), `--port`, `--security`, `--username`, `--share`, `--folder` (inside SMB's share) and `--domain`, with `--name` for the
  connection's own; `swirl help connections` says which service has which. A connection is its name or the start of its id.
- On the server itself it needs the socket's user or group, as every `swirl` command there does; with `--server`, the right to manage
  the server. Encrypting a connection's files, and an SFTP connection's certificate, authorities and server in between, are set in
  the apps and on the web page.

## What isn't there yet

- **Remote control** and the web page run, but the independent audit hasn't covered them yet: keep them to the home
  network or a VPN until then.
- **Only on the server itself**: the settings file's own parts, such as `[remote]`, `[web]`, `[keys]` and the people (`[[users]]`);
  `swirl-server`'s commands, such as `pair`, `restore <version>` and `make-key`; and files and folders outside those the server
  allows, which `swirl` reaches there and no device does.
- **From afar**, nothing lists the server's folders: paths are typed or picked among the folders the server is known to allow. The
  watched folders can't be changed while one of them lies outside the allowed folders, since the whole list is checked. A file of
  feed rules isn't taken, since it can name any folder (REMOTE.md, "Rights"). A repair of the library from the Mac, iPhone or iPad
  uses only what the server keeps itself: what's left of its list, its automatic copies and its torrent files. Android and the web
  page can also name a folder of torrent files there.
- **The web page** doesn't have what its Settings list under "Not from Afar": feed logins, categories with their rules, the extra
  trackers, creating torrents and uploading files. Nor does it have OPML and rule files, Move to Category and Edit Transfers, a
  tracker's new address in every transfer, renaming, moving, copying, links, search and the free space in the cloud, folders kept
  in step, unfinished uploads, or checksums, sign-ins and "Let the service fetch it" for web downloads.
- **`swirl connections`** doesn't set a connection's encryption, nor an SFTP connection's certificate, authorities or server in
  between: the apps and the web page do (see "Cloud connections").
- **Conditions** of battery, heat, roaming, Wi-Fi names and use hold nothing back on a server, since Linux doesn't tell Swirl Server
  those. Nor do web downloads have **HTTP/3** on Linux, whose FoundationNetworking doesn't offer it.
- **Notifications** on phones when something finished, which need a service of the publisher's.
- **yt-dlp, FFmpeg and QuickJS are kept apart** only as far as the kernel allows (see "Video and audio", and
  [SECURITY-MODEL.md](SECURITY-MODEL.md)): without Landlock (before Linux 5.13) they can read what the server's user can. Before
  Linux 6.7 yt-dlp, and a video that takes FFmpeg over, can open TCP connections anywhere, and a hostile playlist can lead FFmpeg
  past the relay with parts named `httpproxy://host/…`; from 6.7 the relay's port on another computer is reachable too. Before 6.12
  a yt-dlp that a site took over can end other programs of the server's user by their number.
