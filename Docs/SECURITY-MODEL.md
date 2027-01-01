# Threat model

What Swirl protects, from whom, what it does about each of them, and what it can't prevent. This page describes the code as it
is today, on the Mac, iPhone, iPad and Android. Where something is missing, it says so.

Nobody outside the project has examined Swirl's security yet. [The independent audit](#the-independent-audit) at the end says
what's planned. To report a problem, see [SECURITY.md](../SECURITY.md).

Paths that start with a module's name, such as `TorrentEngine/…`, are in `Packages/TorrentKit/Sources`.

## What's protected

- **Your device.** Nothing a stranger sends may run code on it, or read, change or delete a file that isn't a download's own.
- **Your saved passwords and keys**, for cloud services and servers.
- **What you download.** It's what the torrent describes, piece by piece, or it doesn't count.
- **Updates.** Only Swirl's own signed versions are installed, and only yt-dlp's own releases replace the one inside the app.
- **Your privacy, as far as BitTorrent allows.** Swirl collects no analytics and sends nothing anywhere except where your
  transfers, feeds and services go. What BitTorrent shows of you anyway is said in each section.
- **The app keeps working.** Strangers can't use up its memory, disk, connections or computing time.

## Who, and what they can do

| Who | What they can do |
| --- | --- |
| [A peer](#a-peer) | Send anything at any time, connect and say nothing, ask for a lot and read nothing, and see your address |
| [A tracker](#a-tracker) | Learn what you download, name any address as a peer, and answer with anything |
| [Someone in the same Wi-Fi](#someone-in-the-same-wi-fi) | Watch and change whatever isn't encrypted, and connect to the device |
| [A hostile server](#a-hostile-server) | Send whatever it likes, as a website, a feed, a cloud service or an SFTP or FTP server |
| [A stolen phone or Mac](#a-stolen-phone-or-mac) | Hold the device, locked or unlocked |
| [Another app](#another-app) | Run on the same device, beside Swirl |
| [A manipulated update](#a-manipulated-update) | Offer a changed version of Swirl or of its tools |

### A peer

Anyone in a swarm, and anyone who connects to Swirl's port.

**What Swirl does**

- **No piece counts before its hash is right**: SHA-1 for v1 and hybrid torrents, the SHA-256 hash tree for v2. Hashes that a v2
  magnet link doesn't bring come from peers only with their proof (`PieceLayers`). A peer that sent parts of 3 pieces that failed,
  or of 2 that it sent alone, is banned from that transfer.
- **Everything has a size limit before it's read.** A message has at most 4 MB (`PeerMessage.maximumLength`). Bencoded messages,
  such as the extension handshake and peer exchange, have at most 16 levels and 20,000 elements (`Bencode.Limits.message`). Peer
  exchange brings at most 200 addresses at a time, and the metadata of a magnet link's torrent has to be under 64 MB. A torrent
  file has at most 64 levels, 4,000,000 elements and 2,097,152 pieces.
- **Whoever doesn't speak is let go.** At most 60 connections may wait to say which torrent they want, 6 of them from one address
  (`Doorway`). An incoming one has 15 seconds for that, an outgoing one 10. The start of an encrypted connection may have 512 bytes
  of padding, looked for in no more than 532 bytes, and a first message of 4 KB; it has 10 seconds in all, Swirl reads nothing
  before a step needs it, and a failure closes the connection.
- **Starting encryption costs strangers more than Swirl.** Its Diffie-Hellman step, the only costly part, comes before the other
  side has shown that it knows a torrent here, so the session computes at most 30 a second and 60 at once, for incoming and
  outgoing connections together, and strangers can't take the last 15 (`HandshakeBudget`). One address, or one IPv6 /64, gets 6 at
  once and then one every 10 seconds. A stranger who finds no token, or sends a key of 0, 1, p − 1 or p or more, is let go before
  anything is computed. So strangers who start and never finish, however many, cost at most 30 of these steps a second, 60
  connections that wait, and a few kilobytes each.
- **Whoever asks for a lot and reads nothing is cut off.** What waits for one peer is about two seconds of what it really takes,
  from 128 KB to 8 MB (`PeerOutbox`). More blocks wait until there's room, and a peer that lets more than 9 MB pile up is
  disconnected.
- **Connections have budgets**: the totals on the Connection page, and at most 4 to one address in a transfer, except this
  device's own.
- **Files stay in their folder.** Names from a torrent lose separators, `..`, control characters and whatever is over 255 bytes
  (`PathSanitizer`). Files are opened one folder at a time without following links (`O_NOFOLLOW` in `DiskStorage`), and a name
  that something else has gets another one (`findPlace`).
- **Private torrents** (BEP 27) only use their own trackers: no DHT, peer exchange or Local Peer Discovery.

**What Swirl can't prevent**

- **Peers see you.** They see your IP address and port, your client, which torrents you share and which pieces you have. That's how
  BitTorrent works.
- **Peer encryption isn't privacy.** Message Stream Encryption (768-bit Diffie-Hellman and RC4) hides BitTorrent from simple
  filters that look for its handshake. It doesn't make anyone anonymous, and it doesn't prove who the other side is: anyone who
  knows the torrent can be that side, also someone in the middle. RC4 is broken, the lengths and timing of the traffic still show
  that it's BitTorrent, and anyone can connect and see whether Swirl answers. With "Prefer Encrypted", the other side may choose
  to go on without encryption, and "Require Encryption" only means fewer peers. The Diffie-Hellman step is still computed before
  the other side has shown that it knows the torrent, which no client can change alone; Swirl only limits how often (above).
- **A peer can send Swirl elsewhere.** Addresses from peer exchange, trackers and the DHT aren't checked against your own network.
  A stranger can make Swirl connect to any address, also one in your home or on the device itself, and send a BitTorrent
  handshake there.
- **Bans follow addresses.** A peer that sends bad data is banned for every transfer, for a day and twice as long each time within a
  month, but only for an hour at an address that many people share. From another address it's a new peer, and costs
  bandwidth again until it's caught again.
- **A magnet link doesn't say whether its torrent is private.** Until its metadata has arrived, Swirl may look for peers with the
  DHT, peer exchange and Local Peer Discovery, if they're on.

### A tracker

**What Swirl does**

- Answers over HTTP and HTTPS have at most 2 MB and 45 seconds (`LimitedLoader`), and the same limits for bencoded data as peers'
  messages. An answer from a UDP tracker only counts if Swirl is waiting for its transaction, from that address, and datagrams
  over 8 KB are dropped (`UDPMultiplexer`).
- Trackers that a torrent file or a link names must have a public address, as it's written: no `localhost`, no `.local` names, no
  private ranges, and no more than 100 of them (`TrackerURL.isPublic`). You can still add such a tracker yourself.
- Private torrents only use their own trackers.

**What Swirl can't prevent**

- A tracker learns your IP address and port, which torrents you use and how much you've sent and received. Over plain HTTP and
  UDP, so does everyone on the way.
- A tracker can name any address as a peer, as above. A tracker's name that leads to a private address also gets past the check
  on trackers' addresses.

### Someone in the same Wi-Fi

Or anyone else on the way: whoever runs the network, a hotel, your provider.

**What Swirl does**

- **Local servers answer only this device.** The servers that hand torrents and cloud files to a player (`StreamServer`,
  `CloudPlayback`, and on a Mac `LivePlayback`) listen on 127.0.0.1, and an address only works with its random part: 128 bits for
  that one file, from a key that's new at each start (`LocalSecret`). They also want the request to name 127.0.0.1, so a web page
  that gives itself this device's address gets nothing.
- **Cloud services** are reached with HTTPS, and the system checks their certificates. FTPS uses TLS 1.3 where the TLS library
  continues the session on the connection for data (OpenSSL on iPhones and iPads, BoringSSL on Android) and TLS 1.2 on a Mac,
  whose libcurl can't, always with the certificate checked by the system. Plain FTP shows a warning, and asks before the first
  password goes to a server. A WebDAV server's own certificate, such as a NAS's, is only taken once you've confirmed its
  fingerprint, and then only its key: on Android through libcurl, which compares it before anything is sent.
- **SFTP servers** are only used once you've confirmed the fingerprint of their key, by eye or by pasting the one you were given,
  and a key that changed stops the connection before anything about you is sent, says what that can mean, and asks you to compare
  the new one. Keys the server proves after signing in are kept, so a key change it announced ahead isn't alarming.
- **Local Peer Discovery** only starts after the local network step of the setup, and never for private torrents.
- Incoming connections get the same limits as any peer.

**What Swirl can't prevent**

- **What you download can be seen.** Trackers over HTTP and UDP, the DHT and Local Peer Discovery aren't encrypted, so the network
  sees the info hashes of your torrents, also with "Require Encryption".
- Encrypted peer connections can be read by someone in the middle who knows the torrent, and the traffic's pattern shows that it's
  BitTorrent.
- On plain FTP, the network sees your password and your files.

### A hostile server

A website you download video or audio from, a feed, a server with torrent files, a cloud service, an SFTP or FTP server, or one
that pretends to be one of these.

**What Swirl does**

- **Small files from strangers have limits**: torrent files 64 MB, feeds 16 MB and tracker answers 2 MB, also when a few bytes
  unpack to many (`LimitedLoader`). A load that's silent for 30 seconds, or takes longer than 2 minutes, stops. Feeds are read
  without loading anything they point to (no external XML entities), and the newest 300 items of a feed are kept.
- **Answers from cloud services** have at most 32 MB, except parts of files, which have their own limit, and a request that's
  silent for a minute stops (`CloudStorage/HTTPClient.swift`).
- **A server out there can't send Swirl home.** A redirect from a public address to this device or to the local network is
  refused, and the automatic downloads of a public feed can't point there either (`LimitedLoader`, `FeedStore`). As with
  trackers, this goes by the address as it's written.
- **SFTP.** On phones Swirl speaks SSH itself (`CloudStorage/SecureShell`) and offers only current methods, each for a reason
  (Docs/ARCHITECTURE.md, Cloud storage, SSH):

  | Part | Offered | Not offered, and why |
  | --- | --- | --- |
  | Key exchange | `mlkem768x25519-sha256` (post-quantum hybrid), `curve25519-sha256`, `ecdh-sha2-nistp256/384/521` | Diffie-Hellman groups (no arithmetic for them in the system), sntrup761 (ML-KEM is the standard), anything with SHA-1 |
  | Server keys | Ed25519, ECDSA, RSA with SHA-2 and at least 2048 bits | `ssh-rsa` with SHA-1, DSA |
  | Encryption | AES-GCM, ChaCha20-Poly1305, AES-CTR with HMAC-SHA2 | CBC, 3DES, RC4, Blowfish |
  | MACs | HMAC-SHA2 over what's sent, then over the plaintext for older servers | HMAC-SHA1, MD5, UMAC-64 |
  | Compression | none | zlib: how much something shrinks tells about it, and it unpacks a server's data |

  The key exchange is strict where the server offers it (`kex-strict-c-v00@openssh.com`), which stops the Terrapin attack:
  packets are numbered from zero after every new key, and anything extra in the first exchange ends it. With a server that isn't
  strict, ChaCha20-Poly1305 comes last; there, Terrapin could only remove the message that lists the server's RSA signatures, and
  Swirl never falls back to SHA-1 because of that. Keys are new after 1 GB, an hour or 2^28 packets, and a packet that was changed
  on the way ends the connection with a warning that someone may be interfering. On a Mac, macOS's own `ssh` runs with a list of
  known servers of its own, `StrictHostKeyChecking=yes`, `UpdateHostKeys=yes`, the same new keys, and nothing with SHA-1, DSA or
  64-bit MACs; it also takes 2048-bit Diffie-Hellman groups for servers that have nothing else.
- **Server keys.** Before anything about you is sent to a new server, you confirm its fingerprint, as OpenSSH shows it, by eye or
  by pasting the one the server's owner gave you, which may also be in hexadecimal, MD5, or of another of the server's keys. A
  server with another key than the saved ones is stopped, nothing is sent, and the form explains that the server may have been set
  up again or that someone may be pretending to be it, and asks you to compare the new fingerprint with its owner's. Keys that
  OpenSSH announces after signing in are kept once the server proved it has them (`hostkeys-prove-00@openssh.com`), and keys it no
  longer has are forgotten, as OpenSSH's `UpdateHostKeys` does.
- **Host certificates.** An authority you add vouches for servers with host certificates instead of each key's fingerprint.
  Swirl takes a certificate only for the name you typed, while it's valid, from an authority you trust, signed without SHA-1, and
  without critical options; one without names, which OpenSSH would take for any server, is refused. Whoever holds the authority's
  private key can vouch for any server it's trusted for, so an authority should be one you'd trust with that, limited to its names.
- **What a server asks while you sign in** (a code, or anything else) is its own text, which a hostile server could word to look
  like Swirl's. The question shows the server's name in Swirl's words above it, says that the words are the server's, removes
  control characters and the marks that turn the direction of text, and cuts it to length. Answers only go to that server, through
  the encrypted connection, and are never saved. Only a lone hidden prompt that asks for the password gets the saved password.
- **Keys in this device's secure hardware** (the Secure Enclave, or Android's Keystore in StrongBox where there is one) can't be
  copied off it, so a stolen backup or a copied vault is no use with them. Someone with the unlocked device can use one unless it
  asks for Face ID, Touch ID, a fingerprint or the screen lock each time, which you choose when it's made. On a Mac, macOS's `ssh`
  reaches it only through Swirl's own agent, which answers only your own processes and signs only requests to sign in.
- **A server in between** (like ProxyJump) only passes the connection on, encrypted end to end, and can't read or change it; each
  server's key is checked on its own, the one in between first. It can see where you connect, and when, and it can refuse to.
- **Secrets in memory.** Session keys, shared secrets, private keys, bcrypt's state and messages with a password are overwritten
  once they're used, and tags are compared in the same time whether they match or not. A password as you typed it stays in the saved
  connection, which only the app can open.
- **Video and audio from websites.** yt-dlp reads the site, FFmpeg takes its files apart, and scripts from the site, such as
  YouTube's, run in a JavaScript engine. How far they're kept apart depends on the system:

| | yt-dlp (Python) | FFmpeg | Scripts from sites |
| --- | --- | --- | --- |
| Mac | In the media service, which runs outside the App Sandbox, with your rights | In a sandbox of its own (`ffmpeg.sb`): the one folder of a download and the web, or the one local address of a film that's played, or only the pipes it's handed | In a sandbox of its own (`script.sb`): it can open only the script and the tools' own folder, and reaches no network and no other program |
| iPhone and iPad | Inside the app, with the app's rights | Inside the app, with the app's rights | JavaScriptCore inside the app, which gives it nothing but a way to print |
| Android | In a process that Android isolates, one for each run (`ytdlp-sandbox.c`): no permissions, none of the app's files and no connections of its own. The program that starts it does for it only what the run may: files in the run's own folder, the download's and the cache, reading the one lookup it's given, connections only to the relay, and FFmpeg and QuickJS in their own sandboxes. The device's certificates and a newer yt-dlp come open, only for reading | In a process that Android isolates, one for each job: only the files and pipes it's handed, no permissions, and connections only to the relay, and only when it reads from the web (`ToolSandbox.kt`) | Android's JavaScript sandbox, a process of its own without network or files |
| Swirl Server (Linux) | Started by Swirl's guard (`ToolGuard.c`, as `tools/ytdlp`) with what the kernel has: no new privileges; Landlock, so only the system's files and its own program to read, a folder of the run's own, the download's and the cache to write, the one lookup to read, and over TCP only the relay (Linux 6.7); the same seccomp filter, with signals only to processes by their number, never to the engine (only to its own from Linux 6.12); limits on processor time, processes and memory; and an environment with nothing of the engine's | Started by Swirl's guard (`ToolGuard.c`), each run with what the kernel has: no new privileges; Landlock, so only the system's files to read and the one folder of a download to write, and over TCP only the relay, or the one local address of a film that's converted (Linux 6.7); a seccomp filter without UDP, raw, packet, netlink or Unix sockets; no network at all when it reads only pipes and files; and resource limits. Its command line is checked first: the web only as http and https through the relay | QuickJS through the same guard: only its script to read, and no network |

**What Swirl can't prevent**

- **yt-dlp has your rights on a Mac.** A flaw in yt-dlp that a website can use reaches whatever you can reach, outside the app's
  sandbox. On iPhone and iPad it has the app's rights: its library, the network, and the saved connections, which the app can open;
  there, where apps can't start programs, FFmpeg runs inside the app too, with only the formats people use.
- **What yt-dlp can still reach on Android and Swirl Server.** A yt-dlp that a site took over can do whatever its run may: read and
  change the files of that download and yt-dlp's cache, which the other runs share, so it can spoil what they find there, and send
  anything it reads to anyone through the relay, as any download can. On Android the program that starts it with the app's rights
  carries out its requests, so a flaw in that program's checks would reach further, and its connections are only to the relay. On
  Swirl Server, before Linux 5.13 there's no Landlock, so it can read what the server's user can; before 6.7 it can open TCP
  connections anywhere; and before 6.12 it can end other programs of the server's user by their number.
- **FFmpeg on Swirl Server is only as contained as the kernel allows.** Before Linux 5.13 there's no Landlock, so a video that
  takes FFmpeg over can read what the server's user can; before 6.7 Landlock doesn't limit TCP, so only the check of FFmpeg's command
  line keeps its connections to the relay, and that check can't see into a playlist: a hostile one can name its parts as
  `httpproxy://host/…`, which FFmpeg then fetches from that host past the relay; and from 6.7 it limits ports, not addresses, so the relay's port on another computer is
  reachable too. One that reads from the web reaches the web through the relay. The program that loads FFmpeg can load others
  without executing them. `swirl-server check` says what this system has (Docs/SERVER.md, "Video and audio").
- **Cloud services see what you store**, unless encryption before uploading is on for that connection ("A cloud service that
  looks inside", below). Without it a service can read, change or delete the files; with it, it can still delete them and see
  how large they are.
- **Players take files apart.** Videos are played by AVFoundation on Apple's devices, and by Media3 with the system's decoders on
  Android. A file that's made to attack them is only as safe as they are.
- A file is checked to be what the torrent or the site describes, not to be harmless. A program or a document with macros does
  what it does when you open it.

### A cloud service that looks inside

The service a connection saves to, someone who works there, or someone who got into the account, reading what's stored.

**What Swirl does**

- **Encryption before uploading**, where it's switched on for a connection (`CloudStorage/Crypt`): every file is encrypted on
  the device in rclone's crypt format before any of it leaves. The contents go in chunks of 64 KiB, each sealed with
  XSalsa20-Poly1305 under the file's random nonce plus the chunk's number, so a chunk that's changed, moved, swapped with another
  or cut short doesn't open, and reading it fails instead of handing on something else. Names are encrypted with EME and
  AES-256, so names that start alike don't look alike, folder names too unless that's turned off.
- **The keys** come from the password with scrypt (N = 16384, r = 8, p = 1, as rclone makes them), with the second password as
  salt, or rclone's fixed salt without one. The passwords are only in the encrypted store (above), never in an answer of the
  bridge, a log or a backup without its own password. Nobody, Swirl's makers included, can open the files without them.
- **A wrong password** is noticed before it's saved: the first chunk of a file that's there has to open, so a mistyped one
  doesn't show an empty folder and start a second set of files beside the first.
- **Names from the service** are only shown if they decrypt to a name that works everywhere, without slashes or control
  characters; anything else is left out.

**What it doesn't protect**

- The service still sees **how large each file is** (to within the 16 bytes of each chunk), how many files there are, how
  folders are nested, and when files are uploaded, changed and read. Encrypted names are longer, so their length says roughly
  how long the name is.
- **"Obfuscate"** only hides names from a glance, and **"off"** doesn't hide them at all.
- The same name always gives the same encrypted name, in every folder, so the service sees which files and folders have the
  same names. A copy at the service is the same bytes as its original.
- Nothing ties a file's contents to its name: the service could **swap two whole files**, give back an older version of one, or
  cut one exactly at a chunk's end, and only the last is noticed, by its size. Its checksums are of what's encrypted, so
  "Checked" says the service has exactly the bytes that were sent.
- A **weak password** can be guessed by someone who has the files, with as much computing as they like. The format is rclone's,
  so its cost can't be raised: use a long passphrase.
- On the device, the keys are in memory while the connection is open, and files are as readable as any other there.

### A stolen phone or Mac

**What Swirl does**

- **Saved connections are one encrypted file** (`CloudStorage/SecretFile.swift`). Each save agrees on a new key with ML-KEM-1024 and
  encrypts with AES-256-GCM. On Apple's devices the private key is kept by the Secure Enclave. On Android it's wrapped by an
  AES-256 key in the Keystore, in StrongBox where the phone has it. A copy of the file, in a backup or on another device, can't be
  opened. There's no weaker fallback: without the Secure Enclave or the Keystore, nothing is saved.
- Passwords and keys are never shown again after connecting (`CloudField.isCredential`).
- **Android's backups** have only the simple settings. The library and the saved connections stay on the device, in the app's own
  storage, which Android encrypts with the device's code (credential-encrypted storage).
- **On iPhone and iPad**, the library with its history, media on its way and the caches with the buffers can only be read after the
  device was unlocked once since it started (`completeUntilFirstUserAuthentication`, which transfers in the background need), and
  they stay out of iCloud and computer backups (`iOS/App/Integration/DataAtRest.swift`). Whoever wants a copy makes one in Backup,
  or turns on "Include in iCloud and Computer Backups" on the Privacy page (off by default, `AppSettings.includesInDeviceBackups`),
  which puts the library there; media on its way and the caches stay out, and saved passwords only open on this device.
- **A lock if you want it.** On the Privacy page, "Lock Swirl" asks for Face ID, Touch ID, a fingerprint or the device's code
  before Swirl shows anything: at the start, after 30 seconds away on a phone, and after the Mac's screen was locked or it slept.
  Turning it on asks first, so it can't lock you out, and the app switcher shows nothing of Swirl meanwhile (on Android from
  version 13). It covers Swirl's screens only, and each lock's page says what stays visible: on the Mac the menu bar item, the
  Dock, notifications, widgets and the Live Activity; on iPhone and iPad notifications, widgets, the Live Activity and Picture
  in Picture; on Android the player, widgets and notifications.

**What Swirl can't prevent**

- **Whoever can unlock the device can use Swirl**, with its connections, unless the lock is on. The lock covers the screens. It
  doesn't encrypt anything more, and Swirl doesn't ask for it before it uses its key, so transfers, uploads and widgets go on.
- **Downloads are ordinary files** in the folders you chose, protected by the device's own lock and encryption.
- On a Mac, Swirl's library is protected by FileVault, and Time Machine has it. The buffers stay out of Time Machine.

### Another app

**What Swirl does**

- **The Mac app runs in the App Sandbox.** It reaches the network, the Downloads folder, the folders you choose, and a folder of its
  own that it shares with its widgets. iOS and Android keep each app's data apart.
- **Links and files from other apps**, such as `magnet:` links, torrent files and whatever comes from the Share menu, show their
  options before anything starts, unless you turn that off.
- **The local servers** only answer an address with its random part, which is different for each file and new at each start.
  Any app on the device can reach their ports, but not what's behind them: the parts are compared in a time that says nothing
  about them, and once a few wrong ones came in, every request waits a second, so guessing gets nowhere.
- **On Android**, other apps can only reach the main screen (for links, torrent files and shared files), the Quick Settings tiles,
  which only the system can use, and the widgets. The sockets that run scripts for sites and FFmpeg answer only Swirl's own
  processes, and a file that another app shares from Swirl's own folders is refused.

**What Swirl can't prevent**

- **Programs that run as you, or with more rights.** On a Mac, a program outside a sandbox can read Swirl's files as far as macOS
  lets it. It can also put commands into the folder Swirl shares with its widgets: pause, resume, alternative speeds, and adding a
  magnet link without a question, as a shortcut can. On Android, an app with root or with accessibility rights can see and do
  what you can.
- The vault protects the saved connections against copies, not against what already runs on the device, because Swirl doesn't ask
  before it uses its key.
- **A player that has an address** can share it. The relay's addresses for players are for a kind of traffic, not for one file,
  because a player works out the addresses of a stream's parts from the first one.

### A manipulated update

**What Swirl does**

- **Only a higher build replaces this one, on every system.** The same build or a lower one never counts as newer, whatever its
  version says, and a release whose build can't be told isn't offered at all (`TorrentEngine/Updates/SwirlRelease.swift`, and
  `Updates.kt` on Android). Tests try older, equal, unknown and damaged releases on all three.
- **Mac.** Sparkle only installs an update whose signature (EdDSA) matches the public key that's built into the app, checks it
  before it unpacks anything (`SUVerifyUpdateBeforeExtraction`), installs no installer packages, and refuses a bundle with a lower
  build than the app's own. A test checks these settings, and that nothing in the app changes how Sparkle compares versions.
- **Android.** Swirl's own updater checks the file's SHA-256 against the one GitHub lists for it, when it lists one, and that it's
  Swirl, has a higher version code and is signed with the same certificate. Right before Android is asked to install it, the version
  code is read again, in case Swirl was updated another way since. Android itself refuses another key and an older version code. The
  certificate's fingerprint is in `Android/release-certificate.sha256`.
- **iPhone and iPad.** iOS lets no app replace itself. Swirl only leads to the new version, in AltStore or SideStore or on the
  release's page, and that tool signs it again with your own Apple Account. It hands over only a release with a higher build, and
  only a file that comes over HTTPS (`iOS/App/Integration/UpdateHandOver.swift`), because AltStore would install an older one too.
- **yt-dlp.** When a download fails in a way that a newer yt-dlp might fix, Swirl fetches the newest release. Its list of checksums
  has to be signed with yt-dlp's own key, which is part of the app (`MediaKit/ReleaseSignature.swift`), the signature can't be
  older than the version, so an old release can't be passed off as new, and the file has to match its checksum. The list and its
  signature may have 64 KB at most. The app or the server installs it; yt-dlp's own runs only read and run it: on Android it's
  handed to the isolated process open only for reading, and on Swirl Server Landlock lets a run read and run that one file.
- **The build.** Everything the build downloads has a checksum in the project, the actions are pinned to commits, only the owner
  can change `main`, release tags can't be moved, and only the two steps that sign get the signing keys ([RELEASE.md](RELEASE.md)).
- **What's inside, and where it comes from.** Every release lists every part of the apps with its version, licence and checksum
  (`Swirl-<version>-sbom.cdx.json`), and carries a signed proof of the workflow and commit each file was built from, which
  `gh attestation verify` checks. A workflow compares the parts with OSV's known weaknesses every day and fails when one has a weakness,
  and Dependabot offers newer actions and Android libraries every week. Others can build a release again from its commit and compare
  it with `Scripts/compare-builds.sh`, apart from the signatures.

**What Swirl can't prevent**

- **The first download isn't checked by the app.** The Mac's builds aren't notarized, and the `.ipa` is signed by your sideloading
  tool. Compare the file's SHA-256 with the one in the release.
- Whoever controls the owner's GitHub account and the signing keys can publish an update that every copy accepts.
- **On iPhone and iPad, the file itself isn't checked by Swirl.** iOS doesn't let it look inside the `.ipa` before AltStore or
  SideStore installs it. Swirl trusts the build number in the release's notes, which the release workflow writes.
- **Not every part is checked for known weaknesses automatically.** OSV has no entries by version for FFmpeg and its codecs, Python,
  QuickJS, the Swift SDK and the NDK, so their announcements have to be followed by hand.
- Nobody has built a release again and compared it yet. Until someone has, a matching proof of origin says where a file was built,
  not that its sources alone give it.

### On every device

- **The system's log and crash reports say nothing of anyone.** Every value in what Swirl writes to the log says what it may show:
  names, addresses, links, paths and errors' descriptions are private, and where lines about one torrent or peer have to be told
  apart, only a hash of it appears, different in every run. Errors appear by their kind and number. On Android, the engine's log only
  exists in debug builds and leaves out the same, and a crash is reported with the kinds of error and lines of code, but without what
  the errors say (`system/CrashReports.kt`). A test reads every source that ships and fails on a log line that could carry such a
  value, or a crash message with one; the few values that may be public, such as ports and counts, are listed with the reason
  (`NetworkRouteTests/QuietLogsTests.swift`).
- Swirl relies on the system for TLS, the Secure Enclave and the Keystore, and the sandboxes. A flaw in one of them is the
  system's.

## The newer parts

They're in the apps on every system. Each has its part here: who can attack it, what Swirl does about that, and what it can't
prevent.

### Port forwarding and the connection check

Both are in the apps.

- **Who can attack it:** the router, and anyone on the local network who answers in its place or sends announcements from its
  address.
- **What Swirl does:** it asks only the default router of the network in use, with an address from RFC 1918, never one on the
  provider's side or the internet. UPnP answers count only from that router, its description and control addresses have to be
  on it, names aren't looked up, redirects aren't followed, and every answer has a size and time limit. The XML reader refuses
  DOCTYPEs and entities, and limits elements, depth and text. PCP and NAT-PMP answers have to come from the router's port and
  repeat what was asked (PCP's nonce, the protocol, the port). Announcements of a restart only make Swirl ask the router again,
  at most every ten seconds. Another device's mapping is never replaced. Nothing is opened while Swirl may only use a proxy or
  the VPN, or on mobile data, and everything is removed when Swirl quits.
- **What it can't prevent:** an open port lets anyone on the internet connect to Swirl's listener, as with any port forwarding.
  A router that lies can say a port is open when it isn't, or forward it elsewhere; the connection check tells, because it
  only counts what Swirl's own listener saw.

The connection check:

- **Who can attack it:** peers, DHT nodes and trackers, who say what they like about Swirl's address; the check service, if a
  build names one; and anyone on the way to it, because it speaks plain HTTP.
- **What Swirl does:** an address counts only when two independent kinds of source agree on it, counted by /24 or /64
  networks, so that one network can't decide it. "Reached" counts only when Swirl's own listener got a connection: from a
  stranger who wasn't sent anything first, or the service's handshake with a random token of that check, which nobody on the
  way could have guessed beforehand. The service's answer has size and time limits, a strict reader, and can only make
  Swirl say less, never that others get through. The listener answers only that token, only during the check, with nothing but
  the token, and then closes. The check runs only when the person presses the button, at most every 30 seconds, never
  through a proxy, and the way connections to peers go, so it reveals nothing that peers don't see.
- **What it can't prevent:** whoever runs the service, or watches the way to it, learns that this address runs Swirl on that
  port, as every peer and tracker does. Lying sources can make the lines say less than is true.

### uTP and holepunching

Both are in the apps.

- **Who can attack it:** anyone who can send datagrams to Swirl's UDP port, any peer, and any peer that offers to introduce
  others.
- **What Swirl does:** uTP limits strangers: connections in all, per address and half-open, answers to new connections a second,
  and data out of order. A new connection sends nothing but the answer to its `syn` until its opener shows that it got it, and
  never more than a few times what it received, so Swirl can't be used to flood someone else. Holepunching reads its messages
  strictly and never looks at more than 24 bytes. It introduces only peers that are connected and say they speak it, and never
  passes on this device's addresses, or a private network's to a peer that isn't on one. A connect never makes Swirl send to
  this device, to a home network at a stranger's word, or to a blocked or banned address. Each peer may ask four times and then
  once every ten seconds; all transfers together introduce at most two peers a second, start at most one punch that nobody
  here asked for every two seconds, and run at most eight at once. Never for private torrents, and off through a proxy.
- **What it can't prevent:** a peer that introduces tells both sides each other's address, as peer exchange does, and a punched
  connection shows this device's address to the peer it meets, as every connection does. A lying peer can make Swirl send a
  few small packets to an address on the internet.

### The network route: proxy, VPN binding and the emergency stop

All three are in the apps.

- **Who can attack it:** the proxy and whoever runs it; anyone on the way to a proxy that's reached without TLS; a VPN that
  drops; and other programs on the same device, which can reach the relay on 127.0.0.1.
- **What Swirl does:** every connection asks `NetworkRouter` first. While what a rule needs isn't there (no VPN, the chosen
  interface is gone, no proxy), nothing goes another way: it waits. Sockets are bound to the VPN's interface itself, and when
  the way changes, what was opened the old way closes at once, also when the VPN goes away (the emergency stop), which a
  notification tells. Through a proxy, names are looked up there, nothing listens, and port forwarding, Local Peer Discovery and
  holepunching are off. Answers of proxies are read strictly, with limits on size and time, and the proxy's password is only in
  the encrypted store. The relay for the video tools and players listens only on 127.0.0.1, wants a password made at each
  start, and, for web downloads and web seeds, refuses this device and the same network unless the person typed the address.
  `ForgottenPlacesTests` fails when a source connects, listens, looks a name up or starts a program without the route, place by place.
- **What it can't prevent:** a proxy sees where everything that goes through it goes, and can read and change what isn't
  encrypted; peers still see what's shared, so a proxy doesn't make anyone anonymous. SOCKS5's sign-in and HTTP CONNECT
  without TLS cross the network as they are; an HTTPS proxy's certificate is checked everywhere, on Android and Swirl Server by
  Swirl itself against the system's authorities only (`TLSStream`, TLS 1.2 at least). The Mac's updater can't be sent another way, so it
  only works while app updates go directly, and iOS's own downloads and uploads in the background only while their way is
  direct.

### Blocklists and lasting bans

Both are in the apps.

- **Who can attack it:** whoever publishes a list, or changes it on the way when it's loaded over plain http; a peer that sends
  bad data or only takes; and the people who share one address with such a peer.
- **What Swirl does:** a list has limits (64 MB as it comes, 512 MB unpacked, 1 KB a line, 4 million entries, nothing broader than
  an IPv4 /8 or an IPv6 /16); one that's mostly unreadable is refused, a damaged download changes nothing, and the last good
  version stays. This device, the local networks and the addresses of examples are never blocked, so a list can't cut Swirl off
  from itself or the home network. The compiled tables are checked whole when they're opened. A ban for bad data lasts a day,
  and twice as long each time within a month, but at most an hour for an address that many share (the carriers' 100.64/10, or
  several peer IDs within a day). Bans for only taking are an option, and go by what a peer does, never by the name it gives.
- **What it can't prevent:** a list only names addresses. Whoever watches a swarm from an address that isn't on it sees this
  device as every peer does, so lists don't protect anyone from being watched. A wrong list keeps away peers and servers that
  would have been fine.

### Web seeds and web downloads

Both are in the apps.

- **Who can attack it:** the web servers that a torrent, a link, a page, a Metalink file or a redirect names, and anyone on the
  way to one over plain http.
- **What Swirl does:** web seeds' addresses are http and https only, without logins, at most 100 a torrent. Every address is
  checked before each request and after every redirect, with a new name lookup: http and https only, no ports of other
  services, never this device or the same network unless the person typed it or added the web seed, and blocklists count.
  Everything a web seed sends is checked like a peer's blocks, and one that sends wrong data, sends more than it says, can't send
  parts or leads to this device or the network isn't used for that transfer anymore. Private torrents only use their own.
  Web downloads follow redirects themselves, keep no cookies, send a sign-in only to the origin of the address the person gave,
  never after a redirect or to a mirror, and join bytes of different places only where a checksum will show they belong
  together. Files are written as `.part`, opened without following links and renamed without replacing anything; names from
  servers are cleaned, a file on a Mac gets the quarantine mark, and Swirl warns when a file's start doesn't fit its name.
- **What it can't prevent:** a server learns this device's address (or the proxy's), what's loaded and when, and a web seed's
  server which torrent it's for; over plain http, so does everyone on the way, who can also change a file that no checksum covers.
  A checksum only shows that a file is the one the server or the Metalink file named, not that it's harmless.

### IPv6 for the DHT, and node IDs that fit their addresses

Both are in the apps.

- **Who can attack it:** every DHT node, which can lie about peers, other nodes and this device's address, and anyone who runs
  many nodes to take over the searches for a torrent.
- **What Swirl does:** a node each for IPv4 and IPv6 (BEP 32), each with its own table. Messages are checked as they're read,
  and answers are kept to 1024 bytes. A table holds at most one node per /24 or /64 in a bucket and one per address. A search asks
  at most two nodes of one small network, ends once the 8 nearest nodes whose IDs fit their address (BEP 42) answered, and
  announces to those and at most half as many nearer ones whose IDs don't fit. Swirl's own ID fits the outside address that at
  least 8 networks agree on, that the router names, or that the device has as public IPv6. Questions are limited per address and
  in total, tokens last five to ten minutes, and stored peers have limits. On mobile data, with Low Data Mode and while saving
  power, the DHT only asks (BEP 43). Never for private torrents.
- **What it can't prevent:** nodes learn this device's address and which torrents it looks for and shares, as on any DHT.
  BEP 42 makes placing many nodes near a torrent costly, not impossible, for someone with addresses in many networks, and a node
  can still name any address as a peer (above).

## Remote control

On the Mac: the app and its background part answer paired devices while the person has it on (Settings › Remote Control).
[REMOTE.md](REMOTE.md) describes the connection that `RemoteKit` builds. iPhone, iPad and Android don't answer devices; they
only connect to servers.

- **Who can attack it:** anyone in the home network, who sees the Bonjour announcement and can connect to the port; with
  "Home network and Tailscale", the person's Tailscale network; with "Anywhere", everyone on the internet who finds the port. A
  website that someone has open in the same network. Someone who sees the QR code or the typed code. A paired device that's lost
  or stolen, and anyone who uses it.
- **What Swirl does:** off until the person turns it on, and then only private and link-local addresses and the Mac's own IPv6
  networks; going further is a choice, with Tailscale first and a warning before "Anywhere". TLS 1.3 only, without resumption or
  tickets, with a client certificate and the protocol name `swirl-remote`, which browsers can't send; the Mac's key stays in its
  keychain. An unknown key gets through TLS only while a pairing code is open, and for five minutes after one was used. The QR
  code's secret and the typed code (CPace) work once, for five minutes, and are bound to their connection; three wrong codes end
  the code, and every failed try makes its address wait longer, up to 15 minutes. Every call is checked against the device's
  rights and its arguments (deleting data needs `manage`) before the engine sees it, and every path, also inside the settings
  (categories, watched folders, unfinished files, backups), has to be in one of the folders Swirl uses on this Mac. Answers,
  states and events lose every member that looks like a password, and the password of every address. The engine is the Android
  bridge's dispatcher with the Mac's own stores, so there's no second set of rules to get wrong. What a device plays is a stream
  with a random secret of its own that only that device can read, in pieces of at most 1 MB, two at a time; the Mac's own
  addresses on 127.0.0.1 and its paths never leave it. A removed device's connections end when it's removed, and its key and
  streams with them.
- **What it can't prevent:** a paired device with `manage` can do what the person can, in the folders Swirl uses: delete
  transfers with their data, change settings, connect cloud accounts. A device that's stolen while it's unlocked can do what its
  rights allow until it's removed on the Mac. Everyone in the home network learns from Bonjour that this Mac runs Swirl, and its
  name, unless remote control only goes through the VPN or one interface in the privacy settings: then the Mac listens there
  alone and doesn't announce itself, and through the proxy it doesn't listen at all (`RemoteRoute`). Tracker addresses go to
  devices as they are, and those of private torrents hold a key of their own. With "Anywhere", only
  pairing and the keys stand between the internet and Swirl, which is why the app warns. The relay isn't built.

### On Swirl Server

Swirl Server on Linux answers devices the same way, with `RemoteServer` and `RemoteEngine` unchanged, once `[remote] enabled`
turns it on (Docs/SERVER.md, "Remote control").

- **Who else can attack it:** the people of the same server, each with their own devices; whoever can read the server's data
  folder, such as a backup; and anyone in the network the server announces itself to.
- **What Swirl does:** TLS 1.3 through the system's OpenSSL with the same rules as on the Mac: no tickets, no session cache, no
  early data, `swirl-remote` required, a client certificate required, and Swirl's own check of the key in place of OpenSSL's, which
  takes only a P-256 key in its usual form and decides by its SHA-256 before the handshake finishes. The server's key is sealed
  with the key of the saved passwords, so it's as protected as they are with each `[keys] kind`. Each person has a server of their
  own: their devices, their rights, only their downloads as folders and only their engine, so one person's device can't reach
  another's transfers. A failed try from an address makes it wait on every person's server. The responder that announces the
  server reads every packet with limits, answers only on interfaces with a home network's address and only senders on the same
  link, and sends nothing more than once a second for the same question. Pairing and the list of devices go through a socket that
  only the server's user and root may use, in a folder only that user can enter.
- **What it can't prevent:** whoever runs as the server's user or root can pair devices and read the keys. With `kind = "none"`
  or `"file"`, whoever reads the data folder with the key file can take the server's key and pretend to be the server to its
  devices, as long as they're in the same network. The announcement tells the home network that a Swirl server runs there, its
  name, and the start of its key's fingerprint. Behind a proxy that hides the devices' addresses, they all seem to come from one,
  so waits after failed tries hold for all of them together.

### On Swirl Server's web page

The page for browsers (`Server/Web`, with the server's half in `Server/Sources/ServerWeb` and `WebPage.swift`) is off until `[web]`
turns it on ([REMOTE.md](REMOTE.md), "The web page").

- **Who else can attack it:** anyone who reaches its port; other websites open in the same browser; whoever sees an invitation's
  link or code; and whoever gets hold of a session's cookie or the computer it's on.
- **What Swirl does:** the same rule for addresses as remote control, HTTPS with TLS 1.3 only and nothing over plain HTTP, and a
  Host header that has to be one of the server's own. An invitation works once, for five minutes; its secret stays in the
  address's fragment, and three wrong codes end it. Sign-ins are passkeys, checked as WebAuthn says (the origin exactly, a
  challenge used once, a person verified, a signature counter that may not go back), or a password of at least 10 characters,
  kept only as scrypt, with a TOTP code that works once. Every failed try makes the next one from that address and for that
  name wait longer, up to 15 minutes, and every wrong answer is the same and takes the same time. A session is a `__Host-` cookie
  with `Secure`, `HttpOnly` and `SameSite=Strict`, of which the server keeps only a hash, for 7 days without use and 30 at most.
  Everything that changes something needs the page's own `Origin` and JSON, and no answer allows another origin. The
  Content-Security-Policy, with Trusted Types, lets the page load nothing from elsewhere, and its service worker uses only files
  whose hashes the server lists. Each browser is a device with rights of its own, checked on every call as for the apps, and
  removing it ends its sessions at once.
- **What it can't prevent:** with a bare address or the server's own certificate, the browser warns and passkeys don't work, and
  whoever clicks past a wrong certificate can be fooled by someone in the middle. A password and a code typed into a fake page
  can be passed on at once. Whoever uses the browser while a session lasts has its rights. There are no recovery codes: a lost
  authenticator needs a new invitation.

## The independent audit

**Not done yet.** Until its report is public, nothing in the project may say that outsiders have checked Swirl's security.

**What it covers, in this order**

1. **SSH**: `CloudStorage/SecureShell`, `CloudStorage/Drives/SFTPDrive.swift` and `SSHSession.swift`, which runs macOS's `ssh`.
2. **The start of encrypted connections between peers**: `TorrentEngine/Crypto` and the incoming side in
   `TorrentEngine/Session/TorrentSession+Network.swift`.
3. **Reading strangers' data**: `TorrentCore` (bencode, torrent files, magnet links), `TorrentEngine/Peer`, `DHT`, `Trackers`,
   `Discovery`, the local servers, feeds (`App/Model/FeedStore.swift`), the answers of cloud services (`CloudStorage/Drives`) and the
   Android bridge's messages.
4. **Remote control**: `RemoteKit`, and Swirl Server's web page (`Server/Sources/ServerWeb`, `WebPage.swift`, `Server/Web`),
   before they're offered to everyone.
5. **The password store**: `CloudStorage/SecretFile.swift`, and on Android `Android/Bridge/kotlin/app/swirl/bridge/SwirlNative.kt`
   with `Android/Bridge/Sources/SwirlBridge/Exports.swift`.
6. **Updates**: `App/Integration/Updates` with Sparkle, `Android/app/src/main/kotlin/app/bitrig/swirl/system/Updates.kt`,
   `iOS/App/Integration/AppUpdates.swift`, `MediaKit/MediaTools.swift` and `MediaKit/ReleaseSignature.swift`, and the release
   workflow with its signing scripts.
7. **The media tools' isolation**: `Media Service`, `Scripts/media-tools` (`ffmpeg`, `ffmpeg.sb`, `qjs`, `script.sb`),
   `MediaKit/MediaRunner.swift`, Android's `ScriptRunner.kt` with `Scripts/mobile-tools/javascript.c`, Android's `ToolSandbox.kt` and
   `ToolService.kt` with `Scripts/mobile-tools/sandbox.c`, `toolsandbox.c` and `ffmpeg-sandbox.patch.py`, iOS's
   `Scripts/mobile-tools/inside.c`, and Swirl Server's guard, `Packages/TorrentKit/Linux/CLinux/ToolGuard.c`.
8. **FTP**: `CCurl/ccurl.c` over libcurl, with OpenSSL on iOS (`Scripts/build-curl.sh`), and `CloudStorage/Drives/FTPDrive.swift`;
   Android's pinned WebDAV in `CloudStorage/PinnedHTTP.swift`.

**What the auditors get**: this page; the results of the automatic attack tests (`Packages/TorrentKit/Fuzz` and `Server/ServerFuzz`) with their
coverage; builds of every app they can test, also debug builds; the owner's answers to their questions; and, agreed before they
begin, that their report will be published.

**Afterwards**: findings are fixed by their severity, each with a test that fails without the fix. The auditors check the fixes,
and the report is published with its dates and linked from the README and SECURITY.md. The audit is repeated after large changes
to these parts, and at least every two years.

## Where it is in the code

| What | Where |
| --- | --- |
| Limits for bencoded data | `TorrentCore/Bencode.swift` (`Limits`) |
| Names, paths and trackers from torrents and links | `TorrentCore/Metainfo.swift` (`PathSanitizer`, `TrackerURL`, `maximumPieces`), `TorrentCore/MagnetLink.swift` |
| Checks of pieces, bans | `TorrentEngine/Session/TorrentController.swift`, `TorrentEngine/Peer/PieceLayers.swift` |
| Waiting connections, budgets, what waits for a peer | `TorrentEngine/Session/PeerSession.swift` (`Doorway`, `ConnectionBudget`, `PeerOutbox`) |
| Peer encryption | `TorrentEngine/Crypto` (`MSE.swift`, `HandshakeBudget.swift`, `Montgomery.swift`), `TorrentEngine/Session/TorrentSession+Network.swift` and `TorrentSession+Encryption.swift` |
| Small files from servers | `TorrentEngine/Network/LimitedLoader.swift`, `CloudStorage/HTTPClient.swift` |
| Local servers | `TorrentEngine/Streaming/StreamServer.swift`, `CloudStorage/CloudPlayback.swift`, `MediaKit/Playback/LivePlayback.swift`, `NetworkRoute/LocalSecret.swift`, `NetworkRoute/Relay.swift` |
| Files at rest, the app lock | `iOS/App/Integration/DataAtRest.swift`, `App/Model/AppLock.swift`, `Android/app/src/main/kotlin/app/bitrig/swirl/system/AppLock.kt`, `Android/app/src/main/res/xml/backup_rules.xml` |
| Files on disk | `TorrentEngine/Storage/DiskStorage.swift` |
| Saved connections | `CloudStorage/SecretFile.swift`, `Android/Bridge/kotlin/app/swirl/bridge/SwirlNative.kt` |
| SSH | `CloudStorage/SecureShell`, `CloudStorage/Drives/SSHSession.swift` |
| The route, proxies and the relay | `NetworkRoute` (`Router.swift`, `Rules.swift`, `SOCKS5.swift`, `HTTPConnect.swift`, `Binding.swift`, `Relay.swift`, `RelayAccess.swift`), `TorrentEngine/Network/RoutedNetworkPolicy.swift`, `NetworkRouteTests/ForgottenPlacesTests.swift` |
| Blocklists and bans | `TorrentEngine/Network/AddressFilter.swift`, `BlocklistParser.swift`, `AddressTable.swift`, `AddressBans.swift`, `TorrentEngine/Session/TorrentController+Bans.swift` |
| Web seeds and web downloads | `TorrentCore/WebSeedAddress.swift`, `TorrentEngine/WebSeeds`, `TorrentEngine/Session/TorrentController+WebSeeds.swift`, `DownloadKit` (`Addresses.swift`, `WebClient.swift`, `PartFile.swift`, `FileNames.swift`, `Sniffer.swift`) |
| The DHT's defences | `TorrentEngine/DHT` (`NodeSecurity.swift`, `RoutingTable.swift`, `DHTSearch.swift`, `KRPC.swift`) |
| Encryption before uploading | `CloudStorage/Crypt` |
| Remote control | `RemoteKit` (`RemoteServer.swift`, `Rights.swift`, `Streams.swift`, `RemoteEngine.swift`, `Apple/TLS.swift`), `App/Integration/Remote/RemoteControl.swift`, `Android/Bridge/Sources/SwirlBridge/Engine+Hosted.swift` |
| Swirl Server's web page | `Server/Sources/ServerWeb` (`WebAuthn.swift`, `TOTP.swift`, `WebSession.swift`, `WebSocket.swift`, `WebFiles.swift`), `Server/Sources/SwirlServer/WebPage.swift` and `WebSignIns.swift`, `RemoteKit/WebGuard.swift`, `Server/Web` |
| Media tools | `Media Service`, `Scripts/media-tools`, `MediaKit/MediaRunner.swift`, `Android/Bridge/kotlin/app/swirl/bridge/ScriptRunner.kt`, `ToolSandbox.kt` and `ToolService.kt` beside it, `Scripts/mobile-tools/sandbox.c`, `Android/app/src/androidTest/kotlin/app/bitrig/swirl/MediaSandboxTest.kt`, and on Swirl Server `Packages/TorrentKit/Linux/CLinux/ToolGuard.c` with `MediaKitTests/ToolGuardTests.swift` |
| Updates | `TorrentEngine/Updates/SwirlRelease.swift`, `App/Integration/Updates`, `iOS/App/Integration/UpdateHandOver.swift`, `Android/app/src/main/kotlin/app/bitrig/swirl/system/Updates.kt`, `MediaKit/MediaTools.swift` |
| What's inside a release, its origin, known weaknesses | `Scripts/make-sbom.py`, `Scripts/check-sbom.py`, `Scripts/compare-builds.sh`, `.github/workflows/build.yml` and `weaknesses.yml`, `.github/dependabot.yml` |
| The log and crash reports | `TorrentCore/LogKind.swift`, `Packages/TorrentKit/Android/OSLog`, `Android/app/src/main/kotlin/app/bitrig/swirl/system/CrashReports.kt`, `NetworkRouteTests/QuietLogsTests.swift` |
| Tests with damaged input | `Packages/TorrentKit/Tests/TorrentCoreTests/HostileInputTests.swift`, `TorrentEngineTests/HostilePeerTests.swift`, `HostileArchiveTests.swift` and `HostileDiscoveryTests.swift`, and Swirl Server's `Server/Tests/ServerWebTests/HostilePasskeyTests.swift` and `CompatibilityTests/HostileRequestTests.swift` |
| Attack tests (fuzzing) | `Packages/TorrentKit/Fuzz` (`run.sh list` names every target), the entrances in each module's `Tests/<module>Tests/Fuzz`, and `Fuzz/Regressions`, which the tests replay; Swirl Server's own in `Server/ServerFuzz`, with its entrances in `Server/Tests/<module>Tests/Fuzz`. They cover what peers, trackers, the DHT, routers (UPnP, PCP, NAT-PMP), STUN and name servers, proxies, web servers and web seeds, cloud services (also SMB and encrypted folders), SSH and FTP servers, feeds, blocklists, other apps' folders, backups, pairing and the web page's requests send, the archives that categories unpack, Local Peer Discovery and Multicast DNS from the home network, uTP and the peer wire played as whole connections, the reports and redaction that must leave names and passwords out, and on Swirl Server the heads of requests, passkeys, the web page's socket, and the calls of programs made for Transmission and qBittorrent. `.github/workflows/fuzz.yml` runs each of them every night and keeps its inputs between nights; no night has run yet, so none of them has a result |
