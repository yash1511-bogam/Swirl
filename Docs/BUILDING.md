# Building and Testing Swirl

## Requirements
- A Mac with Apple silicon (arm64). Intel Macs are not supported.
- macOS 26 or later to run; Xcode 27.2 or later (macOS 27.3 SDK used during development).

## Build
Open `Swirl.xcodeproj` and run the **Swirl** scheme, or from the command line:

```sh
xcodebuild -project Swirl.xcodeproj -scheme Swirl -destination 'generic/platform=macOS' build
```

The project builds for `arm64` only (`ARCHS = arm64`, `EXCLUDED_ARCHS = x86_64`) with Swift 6
language mode and complete strict-concurrency checking. The widget extension and media service are
embedded automatically. So is the launch agent of "Keep working in the background", which is only a
property list (`Background/app.bitrig.swirl.background.plist`, copied to `Contents/Library/LaunchAgents`):
its program is Swirl itself, so there's nothing more to build or sign for it.

The first build prepares yt-dlp, FFmpeg and QuickJS in `Vendor`, which Git ignores. That includes
building FFmpeg from source, which takes about five minutes, once. It needs `python3`, which comes with
Xcode's command line tools. To update a tool, change its version and checksum in
`Scripts/fetch-media-tools.sh` or `Scripts/build-ffmpeg.sh`, and the versions in `App/Resources/Licenses`.

FTP is libcurl on every system (`CCurl/ccurl.c`): macOS's on a Mac, the Swift SDK's on Android, and on iPhones and iPads one
with OpenSSL 3.5 that `Scripts/build-curl.sh` builds into `Vendor/Curl/Curl.xcframework`, once, in a few minutes. Run it before
the first build for iOS: `Package.swift` links it when it's there, and without it only the iOS build stops, with a message that
names the script (after running it, Xcode may need File › Packages › Reset Package Caches). It takes the sources only with the
checksums in the script, and checks their makers' signatures where `gpg` is installed; `SWIRL_REQUIRE_SIGNATURES=1` makes that a
must, which is how to run it after changing a version. Only FTP and FTPS are built in, with SOCKS5 for the relay, and iOS checks
the certificates itself (Apple SecTrust).

### The command line on a Mac
The Mac app of every release has the command line `swirl` ([SERVER.md](SERVER.md), "The command line") inside it, as
`Swirl.app/Contents/Helpers/swirl`. `Scripts/build-command-line.sh` builds it from `Server` for Apple silicon and puts it there, and
`Scripts/package-ci.sh` and `Scripts/package-release.sh` sign it with the app's identity and the hardened runtime, as
`app.bitrig.swirl.command-line`, before they sign the app around it. So it's notarized, and updated, with the app, and says the
app's version. A build from Xcode leaves it out. To install the command line tool, link it once into a folder on the path, and
remove the link to uninstall it; updates replace the program behind the link:

```sh
sudo ln -sf /Applications/Swirl.app/Contents/Helpers/swirl /usr/local/bin/swirl
swirl version
swirl completions zsh   # also bash and fish, for the shell's completions
```

Its key for remote control is in the login keychain. The first time a new version uses it, macOS may ask whether `swirl` may use it,
since the builds without a Developer ID differ in their signature from one version to the next.

### The connection check's service
"Check from Outside" on the Connection page asks a service to connect back to the device. It's only in builds that name
one, and none is named in the repository, so the button isn't shown and the page judges from what the device sees by itself.
Whoever runs a service puts its plain HTTP address, such as `http://check.example.org`, in the build setting
`CONNECTION_CHECK_SERVICE` of `Swirl.xcodeproj` and `iOS/Swirl.xcodeproj` (into Info.plist's `ConnectionCheckService`). Android's
Gradle reads the Mac project's, or `-Pswirl.connectionCheck=…`. What the service has to do, and what it may keep (nothing), is in
`Docs/ARCHITECTURE.md` under "Check from outside". The engine's tests (`ReachabilityTests`) need no service.

## Test

The nightly attack tests, the benchmarks and the runs with other clients and proxies take place on a schedule. What this page says
they aim for isn't a result: those are with each run in GitHub Actions.

The engine lives in the `TorrentKit` Swift package. Run its tests from the package folder:

```sh
cd Packages/TorrentKit
TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=6 \
  xcodebuild test -scheme TorrentKit-Package -destination platform=macOS,arch=arm64
```

Many of the tests run whole sessions that talk to each other and to made-up trackers. The variable lets six tests run at a time:
all at once, they take each other's time, and some reach their limits on a Mac with little memory.

The suite covers bencode, metainfo (v1/v2/hybrid creation and per-piece verification), magnet
links, the piece picker and priorities, bandwidth allocation, encryption primitives, the wire
protocol, and real end-to-end transfers between two sessions over loopback (plaintext and
encrypted, `.torrent` and magnet link, restart, and recovery after an interruption).
`EncryptionTests` plays strangers who stop at every step of an encrypted handshake, send too much padding or unusable keys, and
come by the thousand, and checks the Montgomery arithmetic against schoolbook arithmetic written in the test, from a fixed seed.
`LargePieceTests` checks pieces of up to 256 MB in sparse files of about 400 MB in the temporary folder, which take almost no
room on APFS and ext4, but a while to hash. `LargePieceStreamTests` sends torrents with 256 MB pieces to a made-up cloud within a
phone's budget; the v1 one writes its encrypted spill, up to about 520 MB, to the temporary folder and removes it again.
`TransferWorkTests` and `KeepAwakeTests` decide when a device stays awake from made-up torrents, times and batteries, and when
"When everything is done" may begin: not during a sync, an unpacking, a move or a batch. `SessionWorkTests` holds a batch's move
behind a closed gate and reads the session's update while it waits, and `WhenDoneTests` downloads from a real seed over the
loopback interface and takes the updates in as `WorkMonitor` does: a download that waits for its turn, or whose seed went away
long ago, is still left to do, a paused or removed one isn't, and seeding never counts. On a Mac,
`pmset -g assertions` shows Swirl's assertion while something moves, and none once it's done.
`UTPSharingTests` fill a simulated bottleneck with uTP on a clock of its own: after the quick start no packet waits longer than
LEDBAT's target of 100 ms and two packets' time for each connection, and two, three or five connections that start together
each get within a fifth of an equal share. `HolepunchJourneyTests` puts two real sessions behind closed routers on a line that
runs in real time, with addresses from the documentation ranges, and a third that both reach: the transfers' own peer exchange,
rendezvous and punch bring the file across, which takes about a minute, mostly waiting for the third's first peer exchange.
Because it goes by the protocol's own clocks, it only runs when `SWIRL_REAL_TIME=1` is set (`TEST_RUNNER_SWIRL_REAL_TIME=1`
with `xcodebuild`), as `.github/workflows/reliability.yml` does every night.
`LibraryBackupTests` backs up a library of 1,000 made-up transfers and brings it back, also with the folders of another device,
and repairs a damaged library. Backups in tests use a small scrypt cost (N = 2^10), so they stay quick, and `BackupFileTests`
checks scrypt with RFC 7914's vectors. `ClientImportTests` and `PickleReaderTests` read lists made the way qBittorrent,
Transmission, Deluge (pickles of protocol 0 and 2) and µTorrent write them, damaged ones too. They only write in the temporary folder.

Set `SWIRL_TRACE=1` (or `TEST_RUNNER_SWIRL_TRACE=1` with `xcodebuild`) to print
connection traces.

`QuietLogsTests` reads every source that ships, Swift, Kotlin and C, and fails when a log line or a crash message could carry a
name, an address, a link or a password: every value in a log message says what it may show (`privacy: .private`, `.private(mask: .hash)`
to tell lines apart, or `.public` with a reason in its list), and errors are logged by `kindForLog`. `AndroidLogTests` checks what the
stand-in for Apple's Logger leaves out on Android, and `SwirlReleaseTests` that no update is older than the app, also for Sparkle's settings.

Remote control's tests (`RemoteKitTests`) run in memory, with CPace's test vectors from its draft. The ones over real TLS 1.3 make
keys in the keychain, which a test process may not be allowed to use, so they only run with `SWIRL_REMOTE_TLS=1`
(`TEST_RUNNER_SWIRL_REMOTE_TLS=1` with `xcodebuild`). They remove their keys afterwards. See [REMOTE.md](REMOTE.md).
`check.yml` runs them for every pull request, in a keychain of the run's own that it opens before the engine's tests.
`RemoteEngineTests` puts a dispatcher that answers like the Android bridge behind the server, so rights, folders, patches and
streams are checked the way the Mac and Swirl Server use them; streams read files from the temporary folder and nothing else.
`RemoteModelTests` reads the bridge's states as a server sends them (`ServerStatesTests` for feeds, rules, video and audio,
uploads, the cloud and the settings). `ShownChangesTests` checks how the apps' copy of a server (`App/Model/ServerMirror.swift`)
keeps this device's changes to feeds, uploads and the cloud: shown at once, taken back when the server refuses, kept for
`PendingChanges.grace` after a yes and dropped after `PendingChanges.patience` without an answer, on times the test gives.

`SMBArrivalTests` lets the simulated SMB server change a byte, lose a block it said it kept, and lose the end of a file: the
cut one never gets its name and leaves nothing, and the other two only ever say "Size matches", which reading them back
(`readBack`, the apps' "Compare") finds out. `FTPServerTests` does the same for FTP on real servers (below).

Notifications from a paired server while Swirl is closed need Apple's push service and a sender of the publisher's, so the iPhone's
and iPad's half is off: add `SWIRL_REMOTE_PUSH` to the iOS target's Active Compilation Conditions and the `aps-environment`
entitlement once there is one (`iOS/App/Integration/RemotePush.swift`, [REMOTE.md](REMOTE.md)).

The Mac target also compiles the Android bridge's dispatcher (`Android/Bridge/Sources/SwirlBridge`), so the Mac build catches a
bridge file that doesn't compile on macOS. Files only Android or Linux can build are left out in `Swirl.xcodeproj/project.xcproj`
or put under `#if os(Android) || os(Linux)`, and no file there may have the name of one in `App`.

### Keep working in the background
`LibraryHandOverTests` checks the hand-over between the app and its background part with real locks in the temporary folder:
an app gets a free library at once, the background part gives it back when asked, one that hangs is ended, an app is never
ended, a second app is told that one is open, and the background part waits until the app quits. Damaged lock notes and links
in place of the lock's file are refused.

To try the background part itself, copy a build to Applications, where macOS keeps its registration (an app opened from a disk
image or from Downloads may run from a hidden copy), turn the switch on in Settings › General and quit Swirl. Then:

```sh
launchctl print gui/$(id -u)/app.bitrig.swirl.background   # its state, and its process while it runs
log stream --predicate 'subsystem == "Swirl" && category == "Background"'
```

Opening Swirl again shows the small "Opening Swirl…" window while the background part saves, and then everything. To run the
background part from Xcode, turn the switch on and add `--background` to the scheme's arguments; it then waits for the library
like the agent does. System Settings › General › Login Items & Extensions lists it under Swirl; `sfltool resetbtm` forgets every
registration of the Mac, for a clean start.

### SSH servers
`SecureShellSignInTests` plays an SSH server in the test process: keyboard-interactive over several rounds, a key and then a
code, keys that sign like Android's Keystore, user and host certificates, and a server in between that forwards (`direct-tcpip`).
`SSHCertificateTests` makes certificates with an authority of its own and damages them, and `SSHAgentTests` asks Swirl's own
agent with macOS's `ssh-add` and `ssh-keygen`. They all run with the engine's tests.

`SSHServersTests` uses real servers of several kinds and ages from `Packages/TorrentKit/Interop/SSH`: OpenSSH 9.2, 8.4 and 7.9
(Debian bookworm, bullseye and buster, their packages pinned by Debian's dated snapshot archive; the base images follow their
tags until the owner pins them by digest in `Interop/SSH/Dockerfile`), Dropbear with OpenSSH's sftp-server, as on
routers and NAS devices, and ProFTPD's mod_sftp, an implementation of its own. OpenSSH shows a host certificate from the test's
authority, takes its user certificates, makes new keys every 4 MB, and wants a key and then a code from the user `twofactor`.
The tests send 24 MB with new keys every megabyte, write one byte and 256 KB, and cut the connection after 1 to 8,000 bytes:

```sh
docker compose -f Packages/TorrentKit/Interop/SSH/compose.yaml up -d --build   # on 127.0.0.1:2221–2225, keys in build/keys
SWIRL_SSH_SERVERS=1 swift test --filter SSHServersTests
docker compose -f Packages/TorrentKit/Interop/SSH/compose.yaml down
```

`.github/workflows/integration.yml` runs them every night on a Mac with Docker, which GitHub doesn't offer: the one that
`interop.yml` uses, if the owner registered one (the repository variable `INTEROP_RUNNER`).

The Windows port of OpenSSH (Win32-OpenSSH, the one Windows installs as an optional feature) can't run in a container. To try
it, add the user `swirl` with the password `swirl-test` on a Windows machine, start the "OpenSSH SSH Server" service, and connect
to it from the app: its SFTP paths start with a drive (`/C:/Users/swirl`), names don't differ by case, and administrators' keys
are in `C:\ProgramData\ssh\administrators_authorized_keys` instead of their own folder.

### With other clients
`Packages/TorrentKit/Interop` runs Swirl's engine against qBittorrent, Transmission, Deluge, rTorrent, BiglyBT and aria2
in a closed network of containers. It needs Docker (Docker Desktop, OrbStack or Colima) and a few gigabytes for the images.
Nothing in it reaches the public network; building the images once does, to download them. From that folder:

```sh
swift build -c release                    # the driver, interop, and Swirl's engine in a process of its own, swirl-node
.build/release/interop up                 # builds and starts the network, and checks that it has no way out
.build/release/interop run --set quick    # a few minutes; --set nightly runs every combination, for hours
.build/release/interop run --client qbittorrent --filter magnet   # a few cells
.build/release/interop list --set nightly # every cell, and why some don't run
.build/release/interop report --docs      # Docs/COMPATIBILITY.md from the last run
.build/release/interop down
swift test                                # the driver's own tests, without containers
```

Results go to `build/results` in that folder, as `results.json` and `results.md`; `run` fails if a cell fails or a deliberate
error goes unnoticed. A failed cell's folder stays in `build/work`. `--profile proxy` and `--profile routers` with `up` also start
the proxies and the home routers; `run` starts the proxies by itself when a cell goes through one.

The proxy cells (`--filter proxy`) send a transfer and a web download through Dante (SOCKS5 with a sign-in), tinyproxy (HTTP
CONNECT with a sign-in) and Squid (HTTPS, with a test authority that its container makes in `build/work/proxy-authority`), and
once stop the SOCKS5 proxy: then Swirl may connect to nobody and receive nothing for 45 seconds. That one and the HTTPS ones need
Swirl inside the network: on the Mac, Swirl couldn't go around the proxy anyway, and the system doesn't trust the test authority.

On a Mac, Swirl runs beside the network by default (`--placement host`). `--placement network`, the default on Linux, puts
Swirl's engine for Linux in a container of the network, where the DHT, peer exchange, Local Peer Discovery and holepunching
run too: `run` builds the image from `Network/images/swirl/Dockerfile` (the engine from this package, in the toolchain's image
that `check.yml` uses), starts the routers with the rest, and puts Swirl behind the first router for holepunching. On a Linux
machine without Swift, the driver comes out of the same image; from `Packages/TorrentKit`:

```sh
docker build -f Interop/Network/images/swirl/Dockerfile --target build -t swirl-interop/build:local .
mkdir -p Interop/build/driver && id=$(docker create swirl-interop/build:local)
docker cp "$id:/usr/local/bin/interop" Interop/build/driver/interop && docker rm "$id"
Interop/build/driver/interop run --set quick                        # Swirl inside the network
Interop/build/driver/interop report --results A.json --results B.json --docs   # parts of one run as one table
```

`.github/workflows/interop.yml` runs the cells inside the network on GitHub's Linux machines, the nightly set as a job for each
client and direction that the last job puts together, and with the Mac's own build beside the network on a Mac with Docker, if
one is registered as a runner (see the workflow). See [COMPATIBILITY.md](COMPATIBILITY.md).

### Large files to the cloud
`LargeVideoTests` sends a converted video of 3 GB, made on the way, to simulated S3 and Azure services that
keep only checksums, while it's made, so it's never held in memory. `UnfinishedUploadTests` and `PaceTests` run against the same services.

### FTP servers
`FTPServerTests` save, list, read, rename and delete files on real servers, with the same client as every system. Give them as
`name=address`, with `ftp://` for plain FTP, `ftpes://` for TLS after `AUTH TLS` and `ftps://` for TLS from the first byte, and
`#tls12` after a server that doesn't speak TLS 1.3:

```sh
FTP_TEST_SERVERS="vsftpd=ftpes://swirl:secret@127.0.0.1:2121 proftpd=ftpes://swirl:secret@127.0.0.1:2122" \
  swift test --package-path Packages/TorrentKit --filter FTPServerTests
```

Each TLS server is used with TLS 1.2 and with 1.3, and has to take the data only in the TLS session of the commands, as most
servers do; a client that didn't continue it fails there. macOS's libcurl can't continue TLS 1.3 sessions, so that half runs with
`SWIRL_CURL_OPENSSL=1`, which links the OpenSSL build of `Scripts/build-curl.sh` for the Mac too, as on iPhones. Try at least these:
- **vsftpd** 3.0.5 or later: `ssl_enable=YES`, `force_local_logins_ssl=YES`, `force_local_data_ssl=YES`, `require_ssl_reuse=YES`,
  a certificate in `rsa_cert_file`, and `pasv_min_port`/`pasv_max_port`. With `implicit_ssl=YES` it's `ftps://`.
- **ProFTPD** with mod_tls: `TLSEngine on`, `TLSRequired on`, `TLSProtocol TLSv1.2 TLSv1.3`, without `NoSessionReuseRequired` in
  `TLSOptions`.
- **Pure-FTPd** started with `--tls=2` and a certificate in `/etc/ssl/private/pure-ftpd.pem`.
- **FileZilla Server** 1.x on Windows, with "Require TLS session resumption on data connection" on, as it comes.

A certificate of the server's own has to be one the client trusts: with `SWIRL_CURL_OPENSSL=1` certificates are checked by macOS,
as on iPhones, so add it, or the CA that signed it, to the keychain as trusted. macOS's own libcurl checks against its own list
of authorities instead.

`Packages/TorrentKit/Interop/FTP` has the first three in containers, set up as above, on 127.0.0.1 only: vsftpd on 2121 and, with
TLS from the first byte, on 2990, ProFTPD on 2122, Pure-FTPd on 2123, and vsftpd without TLS on 2120, each with ten ports for data
of its own. All of them take the user `swirl` with the password `swirl-test`. Their certificate comes from a test authority that
the service `certs` makes once in `build/certs` of that folder, or in the folder `SWIRL_FTP_CERTS` names, and that may only vouch
for 127.0.0.1 and localhost, so trusting it lets it stand in for nobody else. Trust it once, then test:

```sh
docker compose -f Packages/TorrentKit/Interop/FTP/compose.yaml up -d --build
security add-trusted-cert -r trustRoot -p ssl -k ~/Library/Keychains/login.keychain-db Packages/TorrentKit/Interop/FTP/build/certs/ca.pem
FTP_TEST_SERVERS="plain=ftp://swirl:swirl-test@127.0.0.1:2120" swift test --package-path Packages/TorrentKit --filter FTPServerTests
Scripts/build-curl.sh
SWIRL_CURL_OPENSSL=1 FTP_TEST_SERVERS="vsftpd=ftpes://swirl:swirl-test@127.0.0.1:2121 vsftpd-implicit=ftps://swirl:swirl-test@127.0.0.1:2990 \
  proftpd=ftpes://swirl:swirl-test@127.0.0.1:2122 pure-ftpd=ftpes://swirl:swirl-test@127.0.0.1:2123" \
  swift test --package-path Packages/TorrentKit --filter FTPServerTests
docker compose -f Packages/TorrentKit/Interop/FTP/compose.yaml down
```

`integration.yml` runs both on the Mac with Docker that SSH's servers use. Trusting an authority takes the user's password, once, so
there the authority has to outlast the checkout: set the repository variable `SWIRL_FTP_CERTS` to a folder of that Mac, let one
night's run make the authority in it, and trust its `ca.pem` as above, logged in as the runner's user. Until then, the run tests only
the server without TLS, and says so.

On Android, WebDAV with a certificate of the server's own goes through libcurl (`PinnedHTTP`). To try it, connect to a NAS or a
WebDAV server with a self-signed certificate: the form shows its fingerprint, and after **Trust This Server** files go as anywhere
else. Replace the certificate, and the next request says that it changed. `PinnedHTTPTests` checks what's decided on a Mac.

### Uploads that the system sends
`HandOverTests` gives prepared parts to a test transport that sends them from what it was given, as iOS's background transfers
do, to the simulated S3, Backblaze, R2, Google Cloud Storage and Azure, which check presigned addresses and shared
access signatures like the real ones. It covers damage on the way, parts that are taken back, and a launch that goes on from a
checkpoint without sending again what the system sent. How long iOS really takes, and what it does after a restart of the device
or between Wi-Fi and mobile data, needs a real iPhone: start a large upload, lock it, and look at the uploads card afterwards.
`UploadJobTest` covers what Android's upload job decides.

### Downloads that the system loads
`HandOffTests` lends a running download to a stand-in for iOS's background downloads and takes the parts back: only what's missing
is lent, in parts with `Range` and `If-Range` and no sign-in, its own connections never ask for a lent byte, and a part that's
another stretch, of another file, from an address in the same network or cut short is given back and loaded by the download
itself, with the file right at the end. What iOS really does needs a real iPhone or iPad: start a large web download, leave Swirl,
lock the device, and open Swirl again later; try it once with a proxy in Swirl's route, where the downloads wait and Settings ›
Background and Battery says why. `WebDownloadJobTest` covers what Android's web downloads job decides.

### SSH
`SSHVectorTests` checks every cryptographic step of Swirl's own SSH client with the values its standards publish: X25519
(RFC 7748), Ed25519 (RFC 8032), ECDSA (RFC 6979's P-256 key), ChaCha20 and Poly1305 (RFC 8439), AES-GCM and HMAC-SHA2, ML-KEM-768
against FIPS 203's own definitions (ρ in the key, and the implicit rejection J(z || c), with a small SHA-3 in the test), and
Blowfish's tables for bcrypt_pbkdf. No document publishes SSH's exchange hash or the framing of its ciphers, so those are written
out by hand from the standards and the published values of their parts. `SecureShellProtocolTests` plays a server in the test
that goes away at every step, sends what Terrapin would, offers only some ciphers, sends packets up to and over 256 KB, announces
keys with right and wrong proofs, and answers new key exchanges while data goes both ways. `SecureShellTests` runs macOS's own
`sshd` without special rights on a port of its own, with every kind of key and protection, rekeying by either side, a second host
key that it announces, and servers that only have something outdated. Other servers (Dropbear, NAS devices, Windows) aren't
covered yet.

### HTTP trackers over each kind of address
`TrackerFamilyTests` runs an HTTP tracker on the Mac's loopback for 127.0.0.1 and ::1 at once (through `localhost`), which gets
one announcement over each kind of address with no `ipv4=` or `ipv6=` in it, and checks the result for each in the status,
damaged, oversized and packed answers, and the redirects that are refused. On Android the engine links `CCurl` for this, with
the Swift SDK's libcurl and its TLS (`CCurl/tracker.c`); that path needs a phone or an emulator, with a tracker that has IPv4
and IPv6.

### With real routers
`PortMappingTests` runs PCP, NAT-PMP and UPnP IGD 1 and 2 against simulated routers on the computer itself, and the `routers`
profile above against miniupnpd. One of them hands out another outside port than the local one: trackers on 127.0.0.1 and
::1, a peer over each, the DHT and the connection check must hear the router's port over IPv4 and the local one over IPv6.
Real routers differ, so port forwarding is also tried on at least five of different makers, with a transfer running: the
Connection page shows the protocol, the outside address and the renewal; the router's own list shows Swirl's mappings for TCP
and UDP; after quitting, none are left; and after a restart of the router they're back within five minutes. Note each router
here:

| Router | Software | Protocol Swirl used | IPv6 | Mappings gone after quitting | Back after a restart | Date |
| --- | --- | --- | --- | --- | --- | --- |
| | | | | | | |
| | | | | | | |
| | | | | | | |
| | | | | | | |
| | | | | | | |

Swirl's log says what it did, under the category `PortMapping`. On iOS, UPnP is found by asking the router directly unless the app has
Apple's multicast permission; on Android 17, Swirl needs the permission for the local network.

### Attack tests (fuzzing)
The attack tests feed damaged input to these readers of what strangers send: torrent files, magnet links and bencode; peer, extension and hash
messages; MSE, and its arithmetic against schoolbook arithmetic (`montgomery`); the DHT, HTTP and UDP trackers, Local Peer Discovery and the sorting of UDP datagrams; the player's requests;
SSH keys, packets and a server's first messages; SFTP and FTP answers and listings; S3 and Azure answers; feeds and OPML lists; Metalink and checksum files; SOCKS5 and HTTP CONNECT answers; routers' PCP, NAT-PMP and
UPnP answers; Deluge's state files; remote-control frames; the library's records; and the Android bridge's arguments. Some play
a peer that changes its behaviour halfway against a real session, over loopback. Local Peer Discovery's target joins its
multicast group, so it only runs from `run.sh`.

The second round added what came after: uTP's packets, and one connection fed the input's packets, writes, reads and timers on
a clock of its own (`utp-packet`, `utp-connection`); KRPC with BEP 32, 33, 42 and 43 (`krpc`); BEP 55's holepunching and the
scope of addresses (`holepunch`); the Fast extension, lt_donthave and the pace of requests (`peer-wire`); UPnP's SSDP,
descriptions, SOAP and HTTP (`upnp`) and PCP and NAT-PMP with their epochs (`pcp`); STUN (`stun`); name servers' answers to the
lookups Linux makes itself (`name-answer`); blocklists in every form and packing, and the compiled table, also damaged
(`blocklist`); watched folders' files (`watched-file`); qBittorrent's, Transmission's, µTorrent's and Deluge's folders
(`client-import`); backups and the folders they're mapped to (`backup`); feed rules' patterns and release names (`feed-rule`);
web seeds' answers cut into blocks (`web-seed`); the diagnostics report, which must carry no names (`diagnostics`); answers'
heads, pages and pasted links (`http-answer`, `page-links`); the first bytes of downloaded files and the hosts of links
(`file-start`, `link-host`); pairing links and CPace, the web page's guard and the redaction of
passwords (`remote-pairing`, `web-guard`, `redaction`); encrypted folders (`crypt`); SMB's answers, NTLM and SPNEGO
(`smb-answer`); and SSH certificates (`ssh-certificate`). An entrance whose
parser was written for another system builds here too: `name-answer` links `Android/Network/NameQuery.swift`.

The third round added the archives that a category's "afterwards: unpack" opens, as whole files of each kind through the
unpacker with small limits, and as DEFLATE, xz and tar alone with their checksums made right (`unpack`); Local Peer
Discovery's messages without the network (`local-discovery-message`); what a TLS server sends, as the engine's own TLS for HTTPS
proxies on Android and Linux reads it before the library does, in one piece and in two (`tls-records`); Multicast DNS as Swirl Server's responder on Linux reads
and answers it (`mdns`); and Swirl Server's own readers, in a package of their own, `Server/ServerFuzz`: the heads of requests
(`request-head`); passkeys' CBOR, authenticator data, client data, and both ceremonies with a key of the process's own
(`passkey-cbor`, `passkey-authenticator-data`, `passkey-client-data`, `passkey-ceremony`); the web page's socket and its
upgrade (`web-socket`); and the interfaces for programs made for Transmission and qBittorrent, whose calls go to an engine of
the entrances' own that checks every call it gets against the interface's rights and folders (`transmission-rpc`,
`qbittorrent-api`), their decisions before a body is read (`compatibility-open`) and their forms (`compatibility-form`).

Every entrance, by area. `run.sh list` prints the same; an asterisk marks an exchange, which plays a peer, a server or a
session over loopback or in memory instead of calling a parser.

| Area | Entrances |
| --- | --- |
| TorrentCore | `bencode`, `torrent-file`, `metadata`, `magnet-link` |
| TorrentEngine | `peer-message`, `peer-extension`, `peer-hashes`, `peer-wire`, `mse`\*, `peer-sequence`\*, `montgomery`, `utp-packet`, `utp-connection`, `krpc`, `dht`\*, `holepunch`, `udp-sort`, `tracker-http-answer`, `tracker-http`\*, `tracker-udp`\*, `upnp`, `pcp`, `router`, `local-discovery-message`, `local-discovery`\*, `feed`, `opml`, `feed-rule`, `blocklist`, `pickle`, `client-import`, `backup`, `watched-file`, `unpack`, `web-seed`, `stream-request`\*, `library`\*, `diagnostics`, `bridge-arguments` |
| NetworkRoute | `socks5-datagram`, `http-head`, `proxy-answer`\*, `stun`, `name-answer`, `tls-records` |
| DownloadKit | `http-answer`, `page-links`, `file-start`, `link-host`, `metalink`, `checksums` |
| RemoteKit | `remote-frames`, `remote-pairing`, `web-guard`, `redaction`, `mdns` |
| CloudStorage (Mac only) | `ssh-key`, `ssh-certificate`, `ssh-packet`\*, `ssh-server`\*, `sftp`\*, `ftp-list`, `ftp-server`\*, `webdav-answer`, `smb-answer`, `cloud-answer`\*, `crypt` |
| SwirlServer (`Server/ServerFuzz`) | `request-head`, `passkey-cbor`, `passkey-authenticator-data`, `passkey-client-data`, `passkey-ceremony`, `web-socket`, `transmission-rpc`\*, `qbittorrent-api`\*, `compatibility-open`\*, `compatibility-form` |

The entrances live in each module's `Tests/<module>Tests/Fuzz` folder, and `Packages/TorrentKit/Fuzz`
links them into one program; Swirl Server's live in `Server/Tests/<module>Tests/Fuzz`, and `Server/ServerFuzz` links them into
one of its own with the same driver (FuzzKit), so that the engine's attack tests need nothing of the server's:

```sh
Packages/TorrentKit/Fuzz/run.sh list                     # the targets
Packages/TorrentKit/Fuzz/run.sh fuzz peer-sequence 600   # the built-in driver, with Address- and UndefinedBehaviorSanitizer and coverage
Packages/TorrentKit/Fuzz/run.sh libfuzzer bencode 600    # libFuzzer, with a swift.org toolchain (TOOLCHAINS=…)
Packages/TorrentKit/Fuzz/run.sh coverage bencode         # llvm-cov's report of what the inputs reach
Packages/TorrentKit/Fuzz/run.sh check                    # what pull requests run
Packages/TorrentKit/Fuzz/run.sh keep build/kept          # what broke something, laid out as Regressions is
Server/ServerFuzz/run.sh fuzz transmission-rpc 600       # the server's, with the same commands, in build/fuzz-server
```

swift.org's toolchains for macOS and Linux have libFuzzer (`-sanitize=fuzzer`); Xcode's doesn't, so `fuzz` uses a driver of
its own, with coverage from `-sanitize-coverage=edge,inline-8bit-counters`. On a Mac it fuzzes with that driver, and on Linux,
in the toolchain's image, with libFuzzer. Findings go to `build/fuzz/findings`. Once one is fixed, put its file into
`Packages/TorrentKit/Fuzz/Regressions/<target>`, or `Server/ServerFuzz/Regressions/<target>` for the server's, under a name that
says what it does: each module's `FuzzRegressionTests` replays those and every entrance's seeds with every test run. The
bridge's arguments are read by the bridge's own `Arguments` (`Android/Bridge/Sources/SwirlBridge/Arguments.swift`), which the
engine's tests and `bridge-arguments` link as it is, with `App/Model/SaveLocation.swift`, so it needs nothing else of the
bridge. A new entrance is a
function and a line in its folder's list; a new module also links its file in `Fuzz/Sources/FuzzTargets` and adds a line to
`Registry.swift`. `.github/workflows/fuzz.yml` fuzzes each area every night, on a Mac and with libFuzzer on Linux (every target
that the Linux build lists: all but cloud storage's, whose entrances need Apple's frameworks), for at most 220 minutes an area,
with Swirl Server's entrances as one more area (`SwirlServer`), and runs the engine's tests with ThreadSanitizer and
AddressSanitizer. Each area keeps its inputs from one night to the next in the Actions cache, under a key of each night that
falls back to the newest one before it, and `run.sh keep` adds every input that broke something to that cache and to the
night's artifact, laid out as `Regressions` is. No night has run yet, so no entrance has a result to show.

### Reliability
`CrashTests` crash the engine on purpose at every step of writing, moving, uploading and saving (`CrashPoint`), and start it
again from what the disk had at that moment. `MoveFilesTests` does that half-way through moving 200 transfers to another
drive, and quits normally later on. `SurroundingsTests` give it a full, stuck or read-only drive, clocks that jump ten
years either way, web seeds without a name service or that answer nonsense, and a device that's too hot. Both run with the
engine's tests. The long run is a set of its own, which only runs when it's asked for:

```sh
cd Packages/TorrentKit
TEST_RUNNER_SWIRL_LONG_RUN=300 xcodebuild test -scheme TorrentKit-Package -destination platform=macOS,arch=arm64 \
  -only-testing:TorrentEngineTests/LongRunTests                      # five minutes; 259200 is three days
SWIRL_LONG_RUN=300 SWIRL_LONG_RUN_SEED=20260105 swift test --filter LongRunTests   # the same with SwiftPM, repeating a night
```

`SWIRL_LONG_RUN_REPORT=<file>.json` keeps its summary: the seed, what it did, and threads, open files and memory over time.
`.github/workflows/reliability.yml` runs it for four hours every night, on a Mac and on Linux in the toolchain's image, and shows
the last seven nights of each in its summary, with their seeds (`Scripts/long-run-history.py`); from Friday night it runs for
three days on a machine of its own, if one is registered (the repository variable
`SWIRL_LONG_RUNNER` set to `yes`, and a runner with the label `swirl-long-run`).

The memory run is a set of its own too: ten transfers at once that move data from a seed to a destination like the
cloud, for every piece size from 16 KB to 256 MB, while the memory the system counts for the process is read twenty times a
second. It has to stay within what the process had before, both sessions' budgets and a fixed amount of 64 MB
(`MemoryRunTests.fixedAmount`, see [PERFORMANCE.md](PERFORMANCE.md)). It moves about 10 GB of zeros, which take no room on the
disk, and needs a few GB free for the pieces too large for memory. The reliability workflow runs it every night, and its summary
has a line for each piece size:

```sh
TEST_RUNNER_SWIRL_MEMORY_RUN=1 TEST_RUNNER_SWIRL_MEMORY_RUN_REPORT=/tmp/memory.jsonl xcodebuild test -scheme TorrentKit-Package \
  -destination platform=macOS,arch=arm64 -only-testing:TorrentEngineTests/MemoryRunTests
SWIRL_MEMORY_RUN=1 swift test --filter MemoryRunTests                # the same with SwiftPM, also on Linux
```

On real devices, each with a torrent that a computer on the same network seeds:

- **iPhone or iPad:** `BackgroundTests` in `iOS/UITests` adds its magnet link, leaves Swirl in the background for hours, and keeps
  what iOS did meanwhile as an attachment: in Xcode's test plan or with `xcodebuild test`, set
  `TEST_RUNNER_SWIRL_BACKGROUND_LINK` (the magnet link), `TEST_RUNNER_SWIRL_BACKGROUND_NAME` (the name it shows) and
  `TEST_RUNNER_SWIRL_BACKGROUND_HOURS` (2 if not given). It's skipped on the simulator. Keep the device on a charger.
- **Android:** `PowerSavingTest` (Doze, battery saver and the strictest standby bucket) and `FoldingTest` (a foldable folded in the
  middle, then flat, closed and open again; skipped on others), with the real engine (`Android/Bridge/build.sh`):
  `./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.swirl.link='magnet:?…'`. They change the
  device's power state with the shell and put it back afterwards. Makers' own power saving (Samsung, Xiaomi, Huawei, OnePlus and
  others) can't be switched from a test: on such a phone, leave a transfer running with the screen off for an hour, and read the
  diagnostics report's device line, which names the maker and whether Swirl is exempt from battery optimization.

## Verify Apple Silicon
```sh
Scripts/verify-arm64.sh path/to/Swirl.app
```
Every Mach-O binary in the bundle (app, extension, frameworks) must be `arm64` only.

## Linux
The engine (`Packages/TorrentKit`), the shared model and the bridge's calls (`Android/Bridge` without JNI) build on Linux with
glibc, for x86_64 and arm64. That's the first step of Swirl Server: a program hosts them as Android's app does.

```sh
swift build --package-path Packages/TorrentKit --build-tests
swift test --package-path Packages/TorrentKit --skip-build
swift build --package-path Android/Bridge
```

- Swift 6.4.4 from swift.org, or its image `swift:6.4.4-noble`, which has everything else and is what the `linux` job of
  `check.yml` uses on both processors, with OpenSSL's headers added (`apt-get install libssl-dev`). Elsewhere: libcurl, libxml2
  and OpenSSL 3 with their headers (`libcurl4-openssl-dev`, `libxml2-dev`, `libssl-dev`), and glibc 2.29 or later; from 2.34 on,
  the tools Swirl starts inherit nothing that's open. OpenSSL is for remote control's TLS (`Linux/COpenSSL`, a small shim
  that Swift calls instead of OpenSSL's macros), whose tests (`SocketTLSTests`) run over loopback with every Linux run, and for
  TLS to HTTPS proxies (`Android/CTLS`, the same shim as on Android), whose `TLSHandshakeTests` run in memory against
  `COpenSSL`'s server side with authorities and certificates they make.
- On a Linux machine `Package.swift` takes its Linux part by itself, and `SWIRL_LINUX=1` takes it where the manifest runs on
  another system, as with a Swift SDK for Linux on a Mac. It adds the stand-ins of `Packages/TorrentKit/Android` (Network,
  OSLog, SQLite3, UniformTypeIdentifiers, AndroidSupport), swift-crypto, swift-toolchain-sqlite, the system's libcurl for
  `CCurl`, and `Packages/TorrentKit/Linux/CLinux`: the calls that glibc only declares for `_GNU_SOURCE`, which Swift's Glibc
  module is built without, and netlink. Apple's builds and `SWIRL_ANDROID` don't change.
- Without `SWIRL_ANDROID`, `Android/Bridge` builds `SwirlBridge` as an ordinary library, without `SwirlJNI`. A program hosts the
  engine with `EngineHost` (`Sources/SwirlBridge/Host.swift`): Android's start options as JSON, the same calls and events
  (`MOBILE.md`), and a `KeyWrapper` of its own for the key of the saved passwords, which are not saved without one.
- The network is watched with netlink, and read from `getifaddrs`, `/proc/net/route`, `/proc/net/ipv6_route` and
  `/sys/class/net`. Where a container doesn't allow netlink, it's read every five seconds.
- Binding to one interface, such as the VPN's, is `SO_BINDTODEVICE`, which needs Linux 5.7 or later, or `CAP_NET_RAW`.
  Names for bound connections are asked of the system's name servers through that interface (`LinuxNameLookup`):
  `/etc/hosts` first, then `/etc/resolv.conf`, and the servers systemd-resolved uses when that names only 127.0.0.53. Name
  servers on the computer itself can't be reached that way, and then bound lookups fail rather than go another way.
- Logs go to standard error from notices on, and in debug builds from the first trace, with the same values left out as on
  Apple's systems. `LogOutput.use(minimum:writer:)` in the OSLog stand-in lets the host choose.
- Video and audio: the tools folder (`libraryDir`) holds `yt-dlp/yt-dlp_linux`, or `yt-dlp/yt-dlp_linux_aarch64` on arm64, with
  `yt-dlp/version`, then `ffmpeg` and `js/qjs`. Newer yt-dlp releases come as on a Mac, checked the same way. FFmpeg encodes with
  libx264 and libx265. Swirl Server starts yt-dlp, FFmpeg and QuickJS only through Swirl's guard (`Packages/TorrentKit/Linux/CLinux/ToolGuard.c`),
  which `Server/package.sh` puts in that folder as `ytdlp`, `ffmpeg` and `js/qjs` (below).

### Swirl Server
`Server` is the program for Linux, with its own tests, which need no engine and no network:

```sh
swift build --package-path Server --build-tests
swift test --package-path Server --skip-build
swift run --package-path Server swirl-server check --config Server/server.toml
```

`SwirlServerTests` tests the program itself without starting an engine: its exit codes for wrong use, the start message an
engine reads, the status address and playing's secrets and limits before any engine runs, and what a call gets when none does.
When an engine that ended starts again, and when it doesn't, is `RestartPlan` in `ServerCoreTests`, which runs on the Mac too.

- `Server/package.sh <version> <folder>` builds the package as a release has it, with yt-dlp checked against its signature
  (`Server/tools.sh`, needs `gpg`), QuickJS against the SHA-256 that `Server/tools.sh` pins for each processor, and Swirl's guard
  for yt-dlp, FFmpeg and QuickJS built with clang from `Packages/TorrentKit/Linux/CLinux/ToolGuard.c` (`-DSWIRL_TOOL_GUARD_MAIN`, as
  `tools/ytdlp`, `tools/ffmpeg` and `tools/js/qjs`); `docker buildx build -f Server/Dockerfile .` builds the image from the repository's root and
  starts them through the guard once. `ToolGuardTests` and `YTDLPGuardTests` (in the engine's tests, on Linux) try the guard's decisions on hostile
  command lines and yt-dlp's policy and environment; `tools/ffmpeg --swirl-isolation` says which of the kernel's limits this machine gives them.
- To try it without installing: a settings file with `[server] data`, `downloads` and `cache` in a folder of yours, then
  `swift run --package-path Server swirl-server run --config that.toml`. `curl localhost:8471/metrics` shows the numbers.
- Without systemd it logs to standard error; with `JOURNAL_STREAM` set, as systemd does, with the journal's levels in front.
- Remote control: `[remote] enabled = true` in that file, then `swift run --package-path Server swirl-server pair --config that.toml`
  in a second terminal while it runs. `RemoteControlTests` checks the `[remote]` section, the QR code, the pairing prompt and which
  person a connection goes to.
- Passkeys of the web page: `ServerWebTests` makes P-256, Ed25519 and RSA keys of its own, signs in with them as an authenticator
  would, and sends damaged CBOR, authenticator data and client data, with neither an engine nor the network:
  `swift test --package-path Server --filter 'PasskeyTests|HostilePasskeyTests|Base64URLTests'`.
- The web page's other parts that are only data (TOTP, Base32, the socket's frames, requests, cookies, sealed sign-ins, the files,
  invitations, challenges and waits) run on the Mac as well: `swift test --package-path Server --filter 'TOTPTests|Base32Tests|
  WebSocketTests|WebRulesTests|WebCookieTests|WebSealTests|WebFilesTests|WebInvitationTests|WebChallengeTests|WebWaitTests|
  WebNameTests'` (one line, without the breaks). To try the page against a server: `[web] enabled = true` and
  `files = "<the repository>/Server/Web"` in that file, then `swift run --package-path Server swirl-server invite <name> --config
  that.toml` while it runs, and open the link; browsers warn about the server's own certificate.
- The command line `swirl` builds on the Mac as well: `swift build --package-path Server --product swirl`, and
  `swift run --package-path Server swirl help`. Its tests (`CommandLineTests`) and those of the interfaces for Transmission and
  qBittorrent (`CompatibilityTests`) need neither an engine nor the network: `swift test --package-path Server --filter
  'CompatibilityTests|CommandLineTests'`. The interfaces' tests use requests as the programs send them, written from Transmission's
  rpc-spec.md and qBittorrent's WebUI API description. The Mac app's releases carry it inside (see "The command line on a Mac").

### The web page

`Server/Web` has no build step: its files are served as they are. Two things keep it in order, and both run without installing
anything:

```sh
python3 Scripts/web-strings.py          # makes Server/Web/i18n/<language>.json from the apps' catalogs
python3 Scripts/web-strings.py --check  # fails for a word without every translation, or a file that isn't up to date
node --test Server/Web/tests/*.test.js  # Node 20 or later; Node 21 and later want the files named
```

- A new word on the page is written as `t('English text')` (or `N('…')` in a table, `data-t="…"` in HTML), added to the catalogs
  in all 11 languages, and then the script is run again.
- To look at it without a server, any static server for the folder shows the sign-in; the rest needs the server's `/api/` (REMOTE.md,
  "The web page").

## Safari's extension
The Mac project's `Swirl Safari Extension` and the iPhone project's `Swirl Safari` are Safari web extensions, embedded in the apps
like the Share extensions. Both build from `Safari Web Extension/` (the manifest, the script, the icons and `_locales`, which keeps
its folders) and `Safari Extension/SafariWebExtensionHandler.swift`, and use the shared folder: the Mac's through the same sandbox
exception as the Share extension (`Safari Extension/Safari Extension.entitlements`), the iPhone's through the App Group
(`iOS/Swirl.entitlements`). After a build, turn it on in Safari's settings under Extensions on the Mac (for a build that isn't
signed, Safari's Developer settings have to allow unsigned extensions first), or in Settings › Apps › Safari › Extensions on an
iPhone or iPad.

## iPhone, iPad and Android
See `iOS/README.md`, `Android/README.md` and `MOBILE.md`. `Scripts/mobile-tools/prepare.sh ios|sim|android` prepares Python, yt-dlp and
FFmpeg for them, `Scripts/build-curl.sh` libcurl with OpenSSL for FTP on iOS (see **Build**), and `Scripts/setup-android-build.sh`
installs what Android needs besides a JDK and its SDK. For Android it also
builds `libffmpegsandbox.so` and `libtoolsandbox.so`, which run FFmpeg in an isolated process, and `libytdlpsandbox.so`, which runs
yt-dlp in one (with `swirl_isolated.py` in `libmodules.so`), and patches FFmpeg so that it finds
the files and connections they hand it (`ffmpeg-sandbox.patch.py`). On a phone or an emulator with arm64,
`./gradlew :app:connectedDebugAndroidTest` in `Android` shows that these processes reach none of the app's files, keys or network.
None of GitHub's machines can start an emulator with arm64, so `integration.yml` runs these every night only on a machine of the
owner's with such a phone or emulator attached (the repository variable `ANDROID_DEVICE_RUNNER`, its labels as JSON, with
`ANDROID_HOME` set for the runner, and `ANDROID_TEST_LINK` for `PowerSavingTest`'s magnet link); otherwise they're in RELEASE.md's
checklist.

TLS to HTTPS proxies on Android (`Android/CTLS`) links the BoringSSL that Swift's Android SDK brings for its libcurl, `libssl.a`
and `libcrypto.a` (the version is in the SDK's `sbom.spdx.json`), as `CCurl` does. The SDK has no headers for it, so
`Android/CTLS/boringssl.h` declares the few functions the shim uses, as `CCurl/curl_android.h` does for curl: with a new SDK,
compare both with what it brings.

Android's unit tests (`./gradlew :app:testDebugUnitTest` in `Android`) run on the computer. `EngineSwitchTest` checks the switch
between this phone's engine and a paired server's: which settings stay this phone's, where each call goes while a server is
shown, and that a call ends with why, within the connection's 20 seconds, when the server goes away for good while it waits.

`iOS/UITests` touch the app as people do, with sample data, on the simulator. `integration.yml` runs them every night on an iPhone,
an iPad and, where Xcode has one, an iPhone that folds, with the app's own tests and without the ones that need the public network,
a video in Photos or a machine of their own for measuring. By hand, with an iPhone simulator of this Xcode:

```sh
xcodebuild test -project iOS/Swirl.xcodeproj -scheme Swirl -destination 'platform=iOS Simulator,name=<an iPhone>' SWIRL_VIDEO_TOOLS=NO \
  -skip-testing:"Swirl UI Tests/VideoTests" -skip-testing:"Swirl UI Tests/PerformanceTests"
```

What the phones get is kept small, because on iOS it runs inside the app: Python's official build for each system (version and
checksum in `fetch.sh`) without its tests, its tools for programmers, the terminal, its databases, subinterpreters and statistics
(`modules.py`, and the C parts left out in `pack-ios.sh` and `pack-android.sh`); yt-dlp's release, the same as the Mac's; and FFmpeg
from source with the Mac's formats, only the encoders that Swirl offers, and no `ffprobe`, `ffplay`, devices or network protocols
beyond HTTP(S), TLS, TCP and HLS (`build-ffmpeg.sh`). To update one, change its version and checksum there.

## Automatic builds
GitHub Actions tests, builds and publishes all three apps for every push to `main`. See RELEASE.md. Pull requests get `check.yml`:
the tests, and the Mac app as it's released, the iPhone app for the simulator and the engine for Android, so that what only the
whole build finds shows before it's published. `integration.yml` runs, every night, the tests that need servers, the simulator's
screens or a phone.

Each release comes with a list of everything inside it and a signed proof of where it was built. On a Mac, without a build:

```sh
python3 Scripts/make-sbom.py --output sbom.cdx.json   # every part, with version, licence and checksum (CycloneDX)
python3 Scripts/check-sbom.py sbom.cdx.json           # compares them with OSV's known weaknesses
Scripts/compare-builds.sh first.apk second.apk         # two builds, file by file, apart from their signatures
```

## Debug-only tools
Debug builds include a **Developer** menu (Memory, Preview Dock Progress) and Darwin-notification hooks for
interface review, for example:

```sh
notifyutil -p app.bitrig.swirl.debug.samples    # load sample transfers
notifyutil -p app.bitrig.swirl.debug.snapshot   # write window snapshots to the app's tmp folder
```

Both are compiled out of Release builds. **Memory** shows who's using how much of the memory budget, by use and by
transfer, and plays the system's warnings. On iPhone and iPad it's under Settings › Advanced in debug builds, and on
Android it's an activity of debug builds: `adb shell am start -n app.bitrig.swirl/.MemoryPage`.

## Profiling
Use Instruments (or `xctrace`) with the Time Profiler, Allocations, File Activity and Network
templates. Expect near-zero CPU while idle; during transfers, hashing and disk writes dominate.

## Measuring
`Packages/TorrentKit/Benchmarks/run.sh` measures the engine in fixed scenarios against peers simulated on the Mac, and
compares it with a baseline and with qBittorrent and Transmission. See [PERFORMANCE.md](PERFORMANCE.md). Pull requests build it and
run its own tests, which measure nothing: `xcrun swift build --package-path Packages/TorrentKit/Benchmarks --build-tests`, and `swirl-internals` with
`-Xswiftc -enable-testing -Xswiftc -DSWIRL_INTERNALS` in a build folder of its own.

The roadmap's targets are pass or fail: `run.sh utp-speed web-download web-network-change` measures uTP beside TCP, a web
download beside aria2 (`brew install aria2`, or `--aria2 PATH`) and through a change of network, and the small measurements
include a blocklist of a million entries. A target that's missed makes `run.sh` exit with 4. On an Android phone, the
blocklist's load is measured by the app's own test: `./gradlew :app:installDebug :app:installDebugAndroidTest` in `Android`, then
`Packages/TorrentKit/Benchmarks/Scripts/android-measure.sh --blocklist`, or the test alone with
`./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.swirl.only=BlocklistLoadTest`.
