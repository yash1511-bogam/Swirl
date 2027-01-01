# Swirl Architecture

Swirl is a native BitTorrent client and media downloader for Mac (Apple silicon only), iPhone, iPad and Android.
All of them share one engine, `Packages/TorrentKit`, written in Swift 6 with strict concurrency. This document is about the
engine and the Mac app. For the phone apps, see [MOBILE.md](MOBILE.md).

In the Mac app, the only third-party code that's linked is [Sparkle](https://sparkle-project.org), which installs app updates.

```
Swirl.app ─────────────── SwiftUI + AppKit interface, system integrations
 ├─ links TorrentKit (local Swift package)
 │   ├─ TorrentCore ──────────── pure protocol & data model (no networking)
 │   └─ TorrentEngine ────────── networking, peers, trackers, DHT, storage, session
 └─ embeds Swirl Widget Extension.appex ─ widgets + Control Center controls
       └─ shares only /Shared (snapshot model, intents, glyph) — never the engine
 └─ embeds Contents/Library/LaunchAgents/app.bitrig.swirl.background.plist ─ Swirl itself without windows (--background)
       └─ runs the same engine and stores while the app is closed — never at the same time as the app
```

## Targets and folders

| Folder | Target | Purpose |
| --- | --- | --- |
| `Packages/TorrentKit/Sources/TorrentCore` | Swift package | Bencode, metainfo (v1/v2/hybrid), magnet links, bitfields, storage layout, Merkle verification, piece picker, bandwidth primitives, torrent creation |
| `Packages/TorrentKit/Sources/TorrentEngine` | Swift package | Network transport, peer wire protocol, encryption, trackers, DHT, Local Peer Discovery, disk storage, resume database, torrent controllers, session, streaming server |
| `Packages/TorrentKit/Sources/NetworkRoute` | Swift package | Which way traffic takes: rules for each kind of traffic, binding to the VPN, SOCKS5, HTTP and HTTPS proxies, and a relay on this device for programs that can't follow the rules themselves |
| `Packages/TorrentKit/Sources/DownloadKit` | Swift package | Web downloads: several connections per file, mirrors and Metalink, checksums, continuing, safe names, stream destinations, web seeds |
| `Packages/TorrentKit/Sources/MediaKit` | Swift package | Video and audio downloads: options, yt-dlp's arguments and output, running the tools, the media service's protocol |
| `Packages/TorrentKit/Sources/RemoteKit` | Swift package | Remote control, both sides: pairing, TLS 1.3 with pinned keys, rights, the bridge's language between devices ([REMOTE.md](REMOTE.md)) |
| `Packages/TorrentKit/Sources/RemoteModel` | Swift package | The apps' side of a paired server: its states read strictly into the engine's types, changes shown before the server confirms them, and its last states kept for the next start ([REMOTE.md](REMOTE.md)) |
| `Packages/TorrentKit/Sources/CloudStorage` | Swift package | Cloud services, SFTP with Swirl's own SSH, FTP, WebDAV and SMB, connections to services that are gone, encryption before uploading, and the encrypted store for passwords ("Cloud storage" below) |
| `Packages/TorrentKit/Sources/CCurl` | C | libcurl for FTP and FTPS on every system, and for HTTP trackers on Android and Linux (`tracker.c`) |
| `Packages/TorrentKit/Android` | Swift package, Android and Linux only | Stand-ins for Apple's frameworks: Network (sockets, the network in use, binding to one interface), OSLog, SQLite3, UniformTypeIdentifiers, and translated messages; and `CTLS`, a C shim for TLS as a client (HTTPS proxies) over Android's BoringSSL or Linux's OpenSSL |
| `Packages/TorrentKit/Linux/CLinux` | C, Linux only | glibc's calls that Swift's Glibc module leaves out (`accept4`, `fallocate`, `renameat2`, `posix_spawn`'s folder and closing), `SO_BINDTODEVICE` and netlink; and `ToolGuard.c`, Swirl Server's guard for yt-dlp, FFmpeg and QuickJS ([SERVER.md](SERVER.md), "Video and audio") |
| `Packages/TorrentKit/Linux/COpenSSL` | C, Linux only | A small shim that Swift calls for remote control's TLS instead of OpenSSL's macros |
| `Android/Bridge` | Swift package | The engine and `App/Model` for Android through JNI, and for a program on Linux through `EngineHost` |
| `Server` | Swift package, Linux (the command line `swirl` also on the Mac) | Swirl Server: an engine process for each person, the settings file, status, numbers and streaming for other devices, the web page, the command line and the interfaces for Transmission and qBittorrent, its service and image ([SERVER.md](SERVER.md)) |
| `Packages/TorrentKit/Interop` | Swift package of its own | Tests of the engine against other clients in a closed network of containers: the engine for Linux inside it, in a container behind a router where a cell needs one, or the Mac's beside it ([COMPATIBILITY.md](COMPATIBILITY.md)) |
| `Packages/TorrentKit/Fuzz` | Swift package of its own | The attack tests: the entrances for strangers' bytes as targets, which BUILDING.md lists, with a driver of its own on a Mac and libFuzzer on Linux ([BUILDING.md](BUILDING.md)) |
| `Server/ServerFuzz` | Swift package of its own | Swirl Server's attack tests: its own readers as targets, with the same driver ([BUILDING.md](BUILDING.md)) |
| `Packages/TorrentKit/Benchmarks` | Swift package of its own | Measurements of speed and resources, beside qBittorrent and Transmission ([PERFORMANCE.md](PERFORMANCE.md)) |
| `Media Service/` | XPC service | Runs yt-dlp and FFmpeg for the app |
| `Background/` | Launch agent (in Swirl) | The launchd job of "Keep working in the background": Swirl's own program started with `--background`, which SMAppService registers |
| `App/` | Swirl | Interface, models, integrations (Dock, menu bar, notifications, widgets bridge), App Intents |
| `Widget Extension/` | Widget extension | Small/medium/large widgets, Control Center controls |
| `Share Extension/` | Share extension | Leaves films, songs, links and torrent files in the shared folder and opens the app with them |
| `Safari Extension/`, `Safari Web Extension/` | Safari web extension | "Download with Swirl" in the menu of links, pictures, films and pages, and a toolbar button for the page: leaves the address and its page in the shared folder and opens the app (the iPhone's target uses the same files) |
| `Shared/` | App + extension | Shared folder, transfer snapshot, command queue, shared intents, formatting, brand glyph, and the paired servers as widgets, controls, Shortcuts and the Share sheet know them (`SharedServers.swift`, `ServerIntents.swift`) |

## Platforms

The engine and `App/Model` build for macOS, iOS, Android and Linux (glibc, x86_64 and arm64); `Package.swift` adds the stand-ins
for Android (`SWIRL_ANDROID`) and Linux (by itself there, or `SWIRL_LINUX`). Conditions say what they mean:
`canImport(Darwin)` for what only Apple's systems have; `os(Android) || os(Linux)` for the others, which share swift-crypto,
Foundation's open-source build (URLSession on libcurl, no file coordination, no Trash) and the Linux kernel; and `os(Android)`
or `os(Linux)` alone for one system's own calls: bionic's network handles, Android's log and its folders on the one side;
glibc, `SO_BINDTODEVICE`, netlink and standard error on the other. Where Android's app reports the network from Kotlin, Linux
watches it itself (`LinuxPaths`), and `NetworkRouter` reads the interfaces as on Apple's systems (`InterfaceWatcher`).

## Engine

### TorrentCore (pure, fully unit-tested)
- **Bencode** — strict decoder with depth/element limits for untrusted input; captures the raw `info`
  bytes so info hashes are computed byte-for-byte.
- **Metainfo** — BEP 3 (v1), BEP 52 (v2 file trees, piece layers, Merkle roots) and hybrid torrents
  with BEP 47 padding files. Untrusted path components are sanitized (no `..`, separators, control
  characters, over-long names).
- **MagnetLink** — `urn:btih` (hex and base32), `urn:btmh` (v2 multihash), trackers, peers, BEP 53 `so=` read and written. Files
  count as the torrent lists them, padding files included, as in libtorrent.
- **PiecePicker** — priority tiers (Highest → Low, Don't Download), rarest-first or sequential order,
  a streaming deadline window, pieces a peer suggested (BEP 6), held pieces that nobody is asked for, failed pieces asked of one
  peer at a time, and an end-game whose duplicate requests the controller chooses (`outstandingBlocks`, `duplicate`).
  `PiecePicker+Stretches.swift` gives sources that read long runs best, web seeds, blocks that follow each other across pieces
  (`nextStretch`): what a destination or a player needs next, otherwise BEP 19's "pretty rare with biggest gap", looked at a
  stretch apart, with pieces of small files counted as shorter; never what peers were asked for, until nothing else is left.
- **WebSeedAddress** — web seeds' addresses (BEP 19 `url-list`, BEP 17 `httpseeds`): only http and https, without logins, 100
  per torrent; a file's address built from the torrent's own names (`WebSeedNames`), each percent-encoded by itself.
- **AllowedFast** — BEP 6's canonical allowed-fast set, from the peer's network (IPv4's first three bytes, IPv6's first six).
- **ReuseHints** — BEP 38's `similar` and `collections`, inside and outside the info dictionary, a few of the right shape each.
- **TorrentCreator** — v1, v2 and hybrid `.torrent` creation.

### TorrentEngine
- **Transport** — one layer underneath everything (`TorrentEngine/Network`). `NetworkFactory` makes every connection, listener
  and socket of the engine and asks its `NetworkPolicy` first, also about each datagram, name and arriving connection. The
  answer is direct, bound to one interface, through someone else who makes the connection (a `PeerChannelMaker`, such as a
  proxy), refused, or wait; nothing goes out directly "just this once". A session's policy is the route's
  (`RoutedNetworkPolicy`, see below), a policy alone only lets everything go straight there. When an answer could change, connections that went another way are closed and the session builds its listener and
  sockets again. A connection to a peer is a `PeerChannel`: TCP over Network.framework, or uTP (below). Encryption (`PeerTransport`,
  MSE) works over any of them, outgoing and incoming. One UDP socket per address family on the listening port
  (`UDPMultiplexer`, a non-blocking BSD socket with a dispatch read source) serves the DHT, UDP trackers and uTP. Its
  sorter tells datagrams apart by their first bytes (a tracker's answer with a transaction that's waited for from that
  address, a uTP header with a registered connection ID or a new connection, a bencoded DHT message), drops the rest and
  anything over 8 KB, and counts what arrives for the connection check (`NetworkSignals`), such as when a stranger last
  reached the device. The IPv6 one asks the system which of this device's addresses each datagram came to
  (`IPV6_RECVPKTINFO`) and answers each sender from that address (`IPV6_PKTINFO` with `sendmsg`, `PacketInfo`), so that a
  device with a temporary and a lasting address doesn't answer from the other one; at most 2,048 senders are remembered,
  and an address that's gone lets the system choose again. Local Peer Discovery has a multicast socket of its own for each kind of address. Names are looked up a few at a time, with a time
  limit (`NameResolver`). Changing the port or a setting rebuilds the listener and sockets while transfers go on; transfers
  reach the DHT through `SessionNetwork`, so they use the new one. `NetworkMonitor` notices another network, other
  addresses or a VPN going on or off (on Android from what Kotlin reports with `app.network`); trackers are told again and
  the DHT asks around from the new address.
- **uTP** — BEP 29 in `TorrentEngine/UTP`, written from the BEP and RFC 6817. `UTPChannel` is the second kind of `PeerChannel`;
  `UTPManager` holds every connection of a session behind one lock and runs them all on one timer, which sleeps until the earliest
  deadline and rounds those that can wait (keep-alives, idle limits) up to the next second, so that hundreds of idle connections
  wake the device about once a second at most, and not at all when nothing is due.
  Packets (`UTPPacket`) are parsed strictly: version 1, known types, extensions that fit, selective acknowledgements in steps of
  4 bytes, payload only on data. Sequence numbers are compared by distance, so they may start over anywhere. Losses are found by
  three later packets acknowledged selectively or three duplicate acknowledgements, and timeouts follow RFC 6298 with Karn's rule
  and a 500 ms floor. Congestion control is LEDBAT (`UTPCongestion`): the queuing delay of our packets from the delays the peer
  reports, against a base that's the lowest of the last ten minutes, aiming at 100 ms; a quick start until half of that; growth of
  at most a packet per round trip below the target and a shrink by a share of the window above it, so connections that start
  together on a queue converge to the same share, while one that starts on a line that's full already doesn't: it counts the
  queue that's there as the line's own delay, so it can take more than its share (RFC 6817's latecomer advantage, which no
  test covers yet); and a correction for the peer's clock running ahead, which our own measurements of its
  packets reveal. Packets are paced over the round trip. Their size is searched for (`UTPPathSize`, as RFC 8899 does): from
  1200 bytes (1232 on IPv6) up to a full Ethernet frame, with empty data packets padded by zeroed selective acknowledgements,
  so a lost probe loses no data and isn't taken for congestion; packets that are lost again and again at a larger size, or a
  new route, send it back down. Strangers get limits: connections in all and per host, half-open ones, answers to new
  connections per second, out-of-order packets; an incoming connection answers its `syn` and nothing else until the opener
  acknowledges that answer, never with more than three times what it received, and only then reaches the session. Send and
  receive buffers count in the memory budget as `MemoryUse.utp`; writers wait while there's no room. Datagrams go through the
  multiplexer, so the policy decides about each one, and `NetworkFactory.utpChannel` asks it before connecting. Probes go with
  the don't-fragment bit (`IP_DONTFRAG`/`IPV6_DONTFRAG` on Apple devices, `IP_MTU_DISCOVER` with `IP_PMTUDISC_PROBE` on
  Android), set for that one datagram under the socket's send lock, so the DHT's messages never carry it; through a proxy's
  relay the proxy decides.
- **TCP and uTP side by side** — `PeerTransports` (in `SessionNetwork`) holds the session's `UTPManager`, made at start with the
  session's memory budget; `SessionNetwork.replaceMultiplexer` hands it every new shared socket, so uTP follows the port, the
  network and the route, and it's closed last at shutdown. Incoming uTP connections take TCP's way (`acceptIncoming`: doorway,
  connection budget, MSE, handshake); with "Only TCP" no `syn` is answered. Outgoing ones race (`ConnectionRace`, a state
  machine without clocks, driven by `ConnectionRacer`): the plan (`ConnectionPlan`) starts uTP first and TCP 300 ms later
  (1.5 s with "Prefer uTP"), or TCP first where TCP won before or where nothing has answered uTP on this network; one that
  fails sooner starts the next at once, the first that opens stays, and a loser that opens anyway closes itself. What happened
  goes into `TransportBook`, per address for 30 minutes and at most 8,192 addresses: the winner, uTP that got no answer (twice
  means TCP alone for a while), and peer exchange's flag 0x04. Encryption, speed limits and the memory budget apply to the
  winner as on TCP. A peer connected both ways keeps one connection, the same on both sides (`TwinRule`: the one opened by the
  side with the smaller peer ID; the older of two in the same direction). `MixedModeRule` keeps TCP from pushing uTP aside:
  while uTP connections that send wait at three quarters of their target delay and both kinds upload, TCP's and proxied
  peers' uploads take `PeerTransports.tcpUpload`, set each second with `BandwidthAllocator` to TCP's share of what the line
  carries by the number of peers each kind serves, never below a tenth or 8 KB/s, falling by half a second at most and raised
  by half each second once there's room. Peer exchange sends BEP 11's flags (encryption preferred from the peer's `e`, seed,
  uTP, holepunch, reachable) and learns uTP from them. `UTPStatus` in the session's statistics says whether uTP can be used
  and, through a proxy without UDP, a route that's off or a UDP port that couldn't be opened, why.
- **Holepunching** (BEP 55, `Peer/Holepunch.swift`, `Session/TorrentController+Holepunch.swift`) — `ut_holepunch` is message
  ID 4 of the extension handshake, said only while the transfer isn't private, uTP is used and peers' datagrams go straight or
  through one interface (`HolepunchConditions`); through a proxy it's off, and `HolepunchStatus` says why. `HolepunchMessage`
  reads strictly: a known kind and kind of address, the whole endpoint, the code in errors, and without it in rendezvous and
  connect as libtorrent writes them; nothing longer than 24 bytes is looked at, and an error repeats its rendezvous's address
  bytes exactly. Peer exchange tells each transfer who passed whom on (`ControllerHolepunch.learn`: only from peers that speak
  it, for peers with flag 0x08, at most 2,048 addresses and 4 relays each, gone with the relay's connection or its `dropped`).
  A connection from here that got no answer at all (`ChannelError.timedOut`, or uTP unanswered in `TransportBook`) asks the
  relay that passed it on last for a rendezvous, while strangers haven't reached this device lately (`NetworkSignals`) or
  peer exchange didn't flag the target reachable; one rendezvous per address every 10 minutes, at most 8 waiting per transfer,
  each over after 20 seconds. `HolepunchRelay.decide` introduces only a connected peer that speaks it, and answers NoSuchPeer
  (no valid address, or a private network's at the word of a peer that isn't on one), NoSelf (this device, or the asker),
  NotConnected and NoSupport. The target is told where the asker's uTP comes from, or where it listens. A connect starts a
  uTP-only connection through `openOutgoing` with 15 seconds for its answer, so that all four `syn`s go; one that's connected
  or connecting already is ignored without a word, as BEP 55 says, and both ends' connections meet `TwinRule`. Each peer may
  have 4 rendezvous answered and start 4 punches, then one every 10 seconds; `SessionNetwork.holepunches` (`HolepunchGate`)
  holds every transfer together to 8 rendezvous, 16 introductions and 8 unasked punches at once, refilled at one every 2
  seconds, two a second and one every 2 seconds, and 8 punched connections running.
- **Route** — every session follows a `NetworkRouter`: `NetworkRouter.shared`, the one the apps configure, or the one
  handed over with `TorrentSession.useRouter`, which applies while transfers go on. `RoutedNetworkPolicy` turns each request into
  the router's kind of traffic (connections to and from peers, DHT, trackers, Local Peer Discovery, port forwarding) and its answer
  into the factory's: bound sockets of both kinds of address for TCP, UDP, multicast and the listener, with the router's own
  interfaces; names only through the bound interface's name servers (`NetworkPolicy.lookUp`, which `NameResolver` calls a few at a
  time); refusals in words people can read; and wait while a required way isn't there. The router's `changes()` reach the factory
  at once, which closes what went another way, the emergency stop. While outgoing peers wait, transfers don't try, so they keep
  the peers they know; once the way is back, the session rebuilds its sockets, and trackers and the DHT hear from it again
  (`TorrentSession+Route.swift`). Policies combine (`NetworkPolicies`): each may say no or not yet, the first that names a way
  decides it, so a blocklist is one more element. Private torrents keep to their own trackers whichever way that goes.
- **Blocklists and bans** — `AddressFilter` is the first element of the session's policies (`TorrentSession.policy(for:filter:)`):
  peers by TCP and uTP both ways and DHT nodes are refused when they're banned or on a list, trackers too with
  `BlocklistSettings.appliesToServers` (HTTP ones through `refusal(forServer:)`, which checks every address of a name the way the
  route looks it up), and so are web seeds, whose network (`BlocklistedNetwork`) answers DownloadKit's `refusal(of:)` with
  `refusal(forServerAddress:)` for every address in numbers or that a name leads to, before every request and after every
  redirect, and for the one a connection went to; a refused seed waits and tries again like one that's offline. While
  the lists are made ready at the start, they wait. This device, the local networks and the
  addresses of examples are never on a list, so the route's own question and the home network aren't cut off.
  `BlocklistParser` reads P2P, DAT (a level above 127 allows the range), CIDR, plain ranges and single addresses, IPv4 and IPv6,
  packed with gzip, xz or ZIP by the unpackers of categories, within limits (64 MB as it comes, 512 MB unpacked, 1 KB a line,
  4 million entries, nothing broader than an IPv4 /8 or an IPv6 /16), and refuses a list that's mostly unreadable. Each list is
  merged and compiled into an `AddressTable`, `Blocklists/<id>.table` next to the library: the sorted starts and ends of its
  ranges for each kind of address with a CRC-64, checked whole when it's opened; several lists make `combined.table`. Tables are
  mapped into memory, and a lookup is a binary search there with nothing made on the heap (`AddressKey` reads the address from
  the host's bytes). The last good version of each list stays as `<id>.list`: downloads go through `LimitedLoader` as `.web`
  with `If-None-Match`, by themselves only on a network that isn't mobile data unless the list was never loaded, and replace
  nothing until they were read. Bans (`AddressBan`) are kept in the library under `addressBans`: by hand from a list of peers,
  or by themselves for a transfer's bad data (`TorrentController+Bans.swift`), for a day and twice as long each time within a
  month, an hour at most for an address that many share (the carriers' 100.64/10, or several peer IDs within a day). With
  `BlocklistSettings.bansTakers`, peers are banned for taking 32 MB (8 MB with the peer ID of a client made to take) while the
  transfer wanted something of them for ten minutes and got nothing, for asking for pieces they said they have, and for taking
  more than the whole transfer while saying they aren't done. A new list or ban closes what's open through the factory's
  `reconsider`, and `BlocklistStatus` in the statistics says what the lists do.
- **Proxy** — through a proxy, `ProxyChannelMaker` makes `ProxiedChannel`s, which open SOCKS5 or HTTP CONNECT tunnels through
  exactly the proxy that was decided on, and close when the route changes. Names are never looked up on the device then
  (`NetworkRefusal.namesAtProxy`): UDP trackers and the DHT's first nodes are asked by name, and the sorter takes their answers by
  transaction from wherever the proxy found them. Nothing listens through a proxy (`NetworkFactory.isListeningAllowed`), the
  extension handshake gives no port, and `portMappingPermission()` tells port forwarding not to open one, also not on the router at
  home while everything goes through the VPN. The DHT and UDP trackers share one relay of the proxy's (SOCKS5's UDP, as a
  `UDPMultiplexer` without a port of its own); if the proxy refuses UDP, the router turns them off and `SessionStatistics.route`
  says why, and if it can't be reached or closes it, it's tried again every 30 seconds. Feeds and torrent files from links load
  through a `RoutedURLSession` for their kind (`LimitedLoader`), and so do HTTP trackers through a proxy or with one kind of
  address; otherwise those are asked over each kind by itself on the factory's own connections (`TrackerHTTP`).
- **Port forwarding** — `PortMapper` (`TorrentEngine/PortMapping`, an actor in `SessionNetwork`) opens the listening port on the
  router while a transfer runs, for TCP and UDP: PCP first (RFC 6887: MAP with a nonce that's remembered per network, so a later
  run renews or removes its own), then NAT-PMP (RFC 6886) when the router answers PCP in NAT-PMP's words or not at all, then UPnP
  IGD 2 and 1 (WANIPConnection 2 and 1, WANPPPConnection 1). It asks for two hours and renews at half of what it got. Every five
  minutes, and at once when the router announces a restart on 5350, it asks for the epoch (PCP's ANNOUNCE, NAT-PMP's address) or
  for the mapping (UPnP), and maps everything again when the router forgot it. The router is the default route of the network in
  use (`Gateways`: Apple's routing table read with `sysctl`, Android's from Kotlin's `app.network`), and only one with an address
  from RFC 1918. UPnP is searched with SSDP by multicast and at the router itself (which needs no multicast permission on iOS),
  then at a few usual description addresses; only the router's own answer counts, descriptions and control addresses must be on
  it, redirects aren't followed, and `RouterHTTP` and `RouterXML` have size and time limits and refuse DOCTYPEs and entities.
  Another device's mapping is never replaced, nor one of this device's that isn't Swirl's, such as one made by hand: IGD 2's
  `AddAnyPortMapping`, and for IGD 1 a look at the entry first, then other
  ports; Swirl's own leftovers (its name and this device's address) are removed. Routers that only keep mappings for good get one
  until Swirl quits. IPv6 needs no forwarding, only a firewall that lets others in: PCP to the IPv6 router, or IGD 2's pinholes.
  The outside port is what trackers, DHT searches, the extension handshake, the DHT's PORT message and the connection check
  say over IPv4; over IPv6, where the router only opens its firewall for the local port, they say that one. Each takes the
  port of the kind of address it goes over, such as the connection's for the extension handshake (`announcedPort(_:over:local:)`,
  `AnnounceRequest.port(over:)`); Local Peer Discovery says the local one. An outside address that's private, or from
  100.64.0.0/10, is said as a notice (`PortMappingNotice`). It opens nothing while `portMappingPermission()` says no, on mobile
  data, or while only the VPN may be used, unless the person allows asking the VPN's server by NAT-PMP; Swirl then moves to the
  port the VPN opened (`NetworkRebuild.follow`). Everything goes when the port changes, the last transfer has stopped for two
  minutes, the feature is turned off, the network changes, and when Swirl quits, which waits for it at most a second.
  `SessionStatistics.portMapping` says what it does, in words for every app. A shared outside address's notice says what the
  router told about IPv6 (`PortMappingNotice.sharedAddress(_:ipv6:)`), so it never promises IPv6 where there's none.
- **Connection check** — `SessionStatistics.reachability` (`Session/Reachability.swift`) answers "can others reach me?" with one
  line each for the port, the router, IPv4, IPv6, the DHT, uTP and a proxy or VPN: good, limited or not working, a reason and a
  next step, and one sentence for all. `Reachability.judge` is pure: it judges `ReachabilitySigns`, which the session gathers
  with every refresh (`TorrentSession+Reachability.swift`): when strangers last reached the device by TCP, uTP and the DHT, for
  IPv4 and IPv6 apart (`NetworkSignals`; a datagram only counts if nothing was sent to its host for five minutes), the listener
  and UDP sockets, port forwarding's status, the way the factory's policy sends peers (direct, one interface, the VPN, a proxy,
  off), a VPN the system uses by itself, the device's addresses (a public IPv4, one behind a router, a provider's shared one,
  one through a NAT64 translator, a global IPv6), the DHT, uTP, and every 15 seconds what DHT nodes (BEP 42's `ip`), peers (BEP
  10's `yourip`) and trackers (BEP 24) say the address is, counted by /24 or /64 networks. An address counts as Swirl's outside
  one when two independent kinds of source agree on it; the router saying one public address while others agree on another
  means a device between them. Only what was seen counts as shown: a router that opened the port makes it likely, and after
  transfers ran ten minutes without anyone coming in, that counts too. Signs from before the port, the network or the route
  changed don't count, and those older than half an hour neither.
- **Check from outside** — the optional active test, behind a button, only in builds that name a service: the build setting
  `CONNECTION_CHECK_SERVICE` (Info.plist's `ConnectionCheckService`; on Android Gradle's `CONNECTION_CHECK`, handed over as the
  engine's start option `connectionCheck`), a plain HTTP address. Nothing is configured by default, and without one the button
  isn't shown. Protocol version 1, for whoever runs the service (`Session/ConnectionCheck.swift`):
  - Swirl sends `POST <address>/v1/check` with `Host`, `Content-Type: application/json`, `Content-Length` and `Connection: close`,
    no user agent, and the body `{"version":1,"token":"<40 hex digits>","tcp":<port>,"udp":<port>,"tests":["tcp","utp","dht"]}`:
    the ports others are told (the router's while it forwards one), a new random token of 20 bytes for every question, and the
    tests, "utp" only while uTP is on and "dht" only while the DHT answers others.
  - The service tests only the address the question came from, never another, and none that's private, local, shared, loopback,
    multicast or reserved, and only ports from 1024 to 65535. It tries each test once, within ten seconds in all: "tcp" connects
    to that address and port and sends a plaintext BitTorrent handshake (68 bytes: 19, "BitTorrent protocol", eight zero bytes,
    the token as the info hash, any peer ID) and waits up to five seconds for a handshake with the same info hash; "utp" does
    the same over a uTP connection (BEP 29) to the UDP port; "dht" sends a KRPC `ping` (BEP 5) there and waits for its answer.
  - It answers `200` with `Content-Length` and `{"version":1,"address":"<the address it saw>","tcp":"…","utp":"…","dht":"…"}`,
    each `reached`, `noAnswer`, `refused`, `wrongAnswer` (something else answered) or `notTested`; `429` or `503` with
    `Retry-After` when it's asked too often or is busy. It keeps no records: no addresses, ports or tokens in logs, and limits
    by address only in memory.
  - Swirl asks over IPv4 and over IPv6 apart, each to the service's address of that kind and only where the device has one,
    the way connections to peers go, so that the service sees the address peers see, and never through a proxy, where nothing
    could reach it anyway. It reads at most 16 KB of head and 4 KB of body, refuses a body in pieces, and gives up after 30
    seconds. "Reached" counts only when Swirl's own listener got the service's handshake with that question's token, over that
    transport and kind of address; the listener answers it with the token, even where encryption is required, and closes. The
    service's word is enough for "not reached", never for "reached", so the answer needs no TLS, which the engine has no way
    of its own for on Android. One check at a time, and the next 30 seconds after the last at the earliest, or later if the
    service asked for that. A result counts for half an hour, while the port, the network and the route stay the same.
- **Less to recognize** — `SessionConfiguration.privacy.lessToRecognize`: no app name or version in the extension handshake, to DHT
  nodes and in HTTP trackers' user agent, no port in the extension handshake, no Local Peer Discovery, and a peer ID of its own
  for each torrent (`PeerIdentity.neutral`), derived from a secret of this run. Private torrents keep Swirl's name, because private
  trackers only let apps in that they know.
- **Peer wire** — BEP 3 messages, BEP 6 Fast extension, BEP 10 extension protocol, BEP 9 metadata exchange (magnet links), BEP 11
  peer exchange, BEP 54 `lt_donthave`. Writes are serialized per peer through an outbox so ordering is preserved; reads run
  off-actor. What follows is in `Peer/PeerWire.swift` and `Session/TorrentController+Fast.swift`, `+Requests.swift`,
  `+BadData.swift`, `+SharedFiles.swift` and `+Selection.swift`:
  - *Fast extension.* A peer that's starting (fewer than ten pieces) is told its allowed-fast pieces that are here, and may have
    them while it's choked, at most the whole set and 32 MB; choking it refuses everything else it asked for. Pieces a peer allows
    are asked for while it chokes us, and pieces it suggests are started first once those in progress have their blocks. Pieces
    in the upload cache are suggested to peers that get something (`ReadCache.cachedPieces`). Have all, have none, suggest,
    reject and allowed fast from a peer without the Fast extension end the connection, as does a reject for something that was
    never asked for and, from a peer with it, a block that nobody asked for (requests answered late after a cancel or a timeout
    are only wasted: each peer keeps the pieces it was asked for lately).
  - *Pieces that are withdrawn* (`TorrentController.withdraw`, `TorrentSession.withdrawPieces`) aren't offered anymore: peers that
    heard of them get `lt_donthave`, what they asked for of them is refused, and `offerAgain` sends `have` once they're back. A
    peer's own `lt_donthave` takes the piece from its bitfield, and without the Fast extension its requests for it are dropped.
  - *Requests.* `RequestPacing` keeps enough on its way to cover twice the least time a peer took to answer lately plus half a
    second, between one and three seconds at the speed it sends now, never more than its `reqq`, 250 if it doesn't say, or 500.
    At the end, a second peer is asked only for blocks that it would likely send sooner than the peer that has them, the latest
    first, and the other request is cancelled when one arrives. Requests that time out are cancelled too.
  - *Bad data.* Each block's sender is noted as it's written. When a piece fails, the SHA-1 of each block on the disk is kept
    (`BadDataLedger`, at most 64 pieces and 4 MB) before it's asked for again, from one peer at a time. When it passes, the
    failed copies are compared with it and only who sent blocks that differ is banned, for the transfer and lastingly as the
    address filter says. A computer that sent all of two pieces that failed is banned too. Pieces that went to the cloud, whose
    blocks can't be read back, are counted per contributor as before.
  - *Web seeds* (BEP 19 and 17, `WebSeeds/` and `TorrentController+WebSeeds.swift`). Each web seed is a source with a key of its
    own from the top of the picker's range (`PiecePicker.firstStretchKey`), so it never takes a peer's place and is never sent
    anything. Its connections (`WebSeedFetch`, one at first and up to four while each one more makes it faster, eight per
    transfer) ask the controller for a stretch, turn it into ranges of each file it touches and zeros for padding, or into a
    script's pieces, and hand each block to the controller as it arrives, which writes and checks it like a peer's and notes
    the seed as its sender for the ledger. They load through `WebRangeLoader` with the transfer's and the global limits
    (`WebSeedBandwidth`) and the transfer's memory (`MemoryUse.webSeeds`), the way `.webSeeds` goes (`WebSeedLoaders`: direct
    only while the route is, otherwise through the relay; a direct way that ends ends what's on its way). A seed that sent all
    of a piece that failed, or whose blocks the ledger finds wrong, isn't used for that transfer anymore, nor one that can't
    send parts, leads to this device or the network, refuses, sends more than it says or answers wrongly twice; a missing or changed file is left to peers; a busy
    one waits as long as it asks, others 30 s three times and then twice as long each time. What the person chose is kept in
    the resume state (`WebSeedList`), with the reason a seed isn't used; private torrents only use their own.
  - *Same files in several torrents* (BEP 38). Once a transfer's place is known, each wanted file that isn't here is looked for
    once in the session's other transfers (`TorrentSession.sharedFiles`): one with the same v2 root, or, in a torrent the hints
    relate, the same name and size (1 MB or more, and only where nothing of the file was checked yet). Only complete, checked
    files of transfers on this device, under their final name inside their own place and with no link on the way, are taken.
    The copy is made beside the file (`clonefile` on APFS, which takes no space; a copy elsewhere, if the drive has room), put
    on the disk, put in place in one step, and each of its pieces is checked against the torrent's own hashes. Only what passes
    counts.
  - *Links to part of a torrent* (BEP 53). `currentMagnet` names the wanted files with `so=` when some are left out, so "Copy
    Magnet Link" on every device gives a link to the same part. Opening a link to a torrent that's there already wants the files
    it names, at normal priority.
- **Encryption** — Message Stream Encryption (`Crypto/MSE.swift`: 768-bit Diffie-Hellman via a small Montgomery
  implementation, RC4 with discard), incoming and outgoing over any `PeerChannel`; modes Prefer / Require / Disabled. It hides
  BitTorrent from simple filters, but doesn't make anyone anonymous or prove who the other side is: anyone who knows the torrent
  can be that side. With Prefer, the other side may choose plaintext after the handshake, and a connection whose encrypted start
  fails is tried again without it. Strangers can't make it expensive: PadA to PadD have at most 512 bytes, HASH('req1', S) is
  looked for only in the 532 bytes after Ya and ENCRYPT(VC) in the 520 after Yb, the initial payload has at most 4 KB, nothing
  is read before a step needs it, the whole exchange has 10 seconds, and every failure closes the connection. Public keys of 0,
  1, p − 1 and p or more are refused before the shared secret is computed, and private exponents have 160 bits, the top one set,
  from the system's random numbers. The synchronization hashes, the verification constant and the proof of the torrent are
  compared in constant time, the proof against every torrent of the session (`MSE.torrent(provenBy:among:)`). The
  Diffie-Hellman step is the only costly part and comes before the other side has shown that it knows a torrent, so it takes a
  token of the session's `HandshakeBudget` (`SessionNetwork.handshakes`): 30 a second and 60 at once for both directions, of which
  strangers can't take the last 15, and for each stranger's address or IPv6 /64 6 at once and then one every 10 seconds (this
  device and the local network only count in the shared bucket). A stranger who finds none is let go right after its key
  (`TorrentSession+Encryption.swift`); an outgoing connection waits up to 5 seconds for one and, with Prefer, goes on without
  encryption if none comes. The tests check the arithmetic against schoolbook arithmetic, and so does the `montgomery` attack
  test, which `fuzz.yml` is set to run every night. See [SECURITY-MODEL.md](SECURITY-MODEL.md).
- **Trackers** — HTTP(S) with compact IPv4/IPv6 peers (BEP 3/7/23) and UDP (BEP 15) with
  connection-ID caching and retransmission, and the address's path and query as the request string (BEP 41)
  (`Trackers/HTTPTrackerClient.swift`, `UDPTrackerClient.swift`). Each transfer's
  `TrackerAnnouncer` follows BEP 12: the trackers of each tier are shuffled when it reads them, every tier is announced at once (or one after
  the other until one works, with "Announce to every tracker tier" off), and a tracker that answers moves to the front. A tracker
  that doesn't answer delays nothing: after five seconds the next one in its tier is asked as well. UDP and HTTP(S) trackers are
  announced to over IPv4 and IPv6 each by itself, with a result for each (BEP 7), and with no `ipv4=` or `ipv6=` in the query,
  which BEP 7 now discourages. URL loading can't be told a family on Apple's systems or Android, so an HTTP tracker whose name has
  both kinds of address, on a device with both (IPv6 only with a global address, and those of the route's interface when it's
  bound), goes over the engine's own connections (`Trackers/TrackerHTTP.swift`): its name is looked up the route's way, the
  connection goes to an address of that kind, straight there or bound, with Network.framework's TLS on Apple's systems and curl's
  on Android (`CCurl/tracker.c`, which gets the address instead of looking it up and binds its socket to the route's network), and
  a strict HTTP/1.1 reader takes the answer (`HTTPResponseReader`: CR LF only, 16 KB of head, 2 MB of body also after gzip,
  chunks, 45 seconds in all). Redirects go only to the same scheme or from HTTP to HTTPS, five at most, and from a tracker on the
  internet never to this device or the local network, by name or by the addresses it has; a login stays with its server. Through
  a proxy, which looks names up itself, with one kind of address, or without a session, an HTTP tracker loads once the system's
  way, and the address it saw (BEP 24) says which kind that was. Scrapes go once, over IPv4 first. Every tracker keeps its interval, minimum interval (also for "Ask Trackers"), warning and tracker ID; failures wait longer each time
  (2 minutes up to an hour, spread a little). The session's `TrackerScheduler` is shared by all transfers: at most 20
  announcements a second start to one tracker after a first 20, at most 64 questions are under way at once, and what the person
  asked for goes first; a tracker that two transfers in a row heard nothing from rests for a while, so the others don't each wait
  for it; one client per tracker keeps UDP's connection IDs for all; the key (BEP 7) comes from a secret kept in the library and
  the info hash, the same for a torrent in every run, another for every torrent, never zero (with less to recognize, one of this
  run only). Every minute the session asks for numbers (scrape, BEP 48 for HTTP, BEP 15 for UDP), 40 or 64 torrents in one
  question, for transfers whose numbers are older than half an hour, and for paused and queued ones only once the person turns
  that on (trackers learn that this device still has them), never on mobile data or while data is saved; a tracker that refuses many at once gets them one by one. Logins in a tracker's address
  (`https://name:password@…`) go to the tracker as a Basic header and nowhere else: `TrackerStatus.url`, magnet links, the
  library export and the bridge have the address without them (`TrackerURL.withoutLogin`). Extra trackers from the Advanced page
  and a list fetched from an address every day (through the route for trackers, at most 256 KB in 30 seconds, only public
  addresses without logins) are added to new public torrents, each as a tier of its own; magnet links get them once their metadata
  says they're public, private torrents never. `replaceTracker` gives one tracker another address in every transfer that has
  it. While a server is shown, the apps ask the server for both (`trackers.replace`, `trackers.updateExtraList`). `NSAllowsArbitraryLoads` lets the app reach `http://` trackers.
- **DHT** — `MainlineDHT` runs two BEP 5 nodes (`DHT/DHTNode.swift`), one for IPv4 and one for IPv6 (BEP 32), each on the
  shared UDP socket of its kind, with its own routing table, tokens, stored peers and ID (BEP 45: one per address). Its parts have
  files of their own: messages (`KRPC.swift`, everything from strangers checked as it's read, answers kept to 1024 bytes), the
  routing table (`RoutingTable.swift`: 160 buckets of 8, at most one node per /24 or /64 in a bucket and one per address in the
  table, spares that replace nodes that stop answering, nearest nodes found without sorting the table, refreshes after 15 quiet
  minutes), searches (`DHTSearch.swift`), stored peers and BEP 33's bloom filters (`PeerStore.swift`), and IDs, votes, limits
  and tokens (`NodeSecurity.swift`). A torrent's own nodes from a device that may only reach the internet are asked only where
  they're on the internet (`DHTNode+Internet.swift`). Searches run on both kinds of address at once and hand peers over as either finds them;
  each node announces for its own kind with that kind's port (`MainlineDHT.search(infoHash:announcing:)`: the router's over
  IPv4 while it forwards one, the local one over IPv6), with BEP 5's `implied_port` while uTP is on, the DHT shares its socket
  with the listening port and the router doesn't say which port it forwards (`dhtImpliesPort(_:)`), so that nodes keep the port they
  see; a forwarded port is announced as it is. A search asks at most two nodes of one small network and counts one of each among the
  nearest; it ends once the 8 nearest nodes whose IDs fit their address (BEP 42) answered, or the nearest stopped changing, and
  announces to those, plus at most half as many nearer ones whose IDs don't fit. The ID is made from the outside address that
  at least 8 networks report in BEP 42's `ip` (two thirds of the votes), from the router's outside address, or from the
  device's own public IPv6 address, at most every ten minutes; local addresses are exempt. Questions are limited per address
  and in total, tokens last five to ten minutes, and stored peers have limits per torrent, per address and in total and last 30
  minutes. A question that `want`s the other kind gets the other node's contacts, and bootstrapping asks for both. Nodes come
  from what was saved (`dht.state` in the resume database: ID and nodes with their IDs for both kinds; the bare addresses that
  `dht.nodes` held before are still read), go into the table at once so that searches start from them, and only if too few of
  them answer from the public entry points; also from peers' PORT messages and torrents' own `nodes`, never for private
  torrents. On mobile data, with Low Data Mode and in battery saving mode the DHT is read-only (BEP 43): it asks with `ro` and
  answers no one. Torrents whose trackers don't count the swarm get BEP 33's estimate from the same search
  (`TorrentSnapshot.swarmEstimate`).
- **Local Peer Discovery** — BEP 14 multicast announcements for public torrents, over IPv4 (239.192.152.143) and IPv6
  (ff15::efc0:988f), joined and sent on every network interface that takes multicast, or only the one the route keeps traffic
  to, and joined again when the device's networks change. Announcements only count from local addresses or the device's own
  networks.
- **Storage** — `pread`/`pwrite` with a bounded descriptor cache; padding never touches disk; moves,
  renames, deletion to Trash, recheck, and `fsync` before progress is recorded. A name is only changed after the file was
  moved, and links inside the download folder are never followed. Pieces are checked a megabyte at a time (`PieceHasher`:
  SHA-1 for v1 and hybrid, the hashes of 16 KB blocks folded into the piece's node for v2), so a check takes the same memory
  for pieces of 16 KB and of 256 MB.
- **Checking and reading** — a check reads beside the storage's actor (`CheckRun`, `CheckReader` in Session/Checking.swift and
  Storage/DiskStorage+Checking.swift), with descriptors of its own that refuse links like the storage's and keep what's read
  out of the system's cache (`F_NOCACHE` with read-ahead on Apple's systems, `POSIX_FADV_DONTNEED` on Android). On drives
  that don't spin up to four pieces are read at once, on concurrent queues; on a drive that spins one piece at a time, on its
  `DiskScheduler` queue between its writes, and only one check per drive (`CheckGates`), with checks that hold a transfer up
  before regular ones, which make way between pieces. Each reader's chunk of at most 1 MB is counted in the budget's
  `Checks` account. `CheckPace` halves the readers and rests half the time on battery, keeps one and rests three quarters in
  Low Power Mode or when it's warm, and waits while it's critically hot. Where a check got to is saved with the transfer
  (`ResumeState.check`, everything before the earliest piece still being read), so a paused check, or one that Swirl closed,
  goes on from there, also after a restart. At every safe point the size and time of change of the files that can still
  change are noted (`fileStamps`, at most 4096, not those changed in the last minute); after a crash only missing pieces in
  files that look different now are read. Regular checks of finished downloads (`CheckSettings`) start one at a time, the
  most overdue first, while the device is charging and cool, read while seeding goes on, and forget what's damaged, so that
  it's downloaded again; what failed in a file that was renamed meanwhile is read again where it is now.
- **Uploads** — blocks for peers come through the session's `ReadCache`: when a peer has asked for the next blocks of a piece
  already, its whole extent of 256 KB is read at once, and a read that another peer waits for is done once for both. New
  extents wait in a small queue, those another peer came back for move on to the main one, and those nobody came back for
  leave first (S3-FIFO). It keeps at most a quarter of the memory budget, only what's free right now, gives half back while
  others wait for memory, and lets go of everything at the first warning.
- **Writing to disk** — every drive has one queue (`DiskScheduler`, by the device number of the volume a folder is on), and
  every storage on it is an actor whose executor runs there, a few jobs at a time, so a slow USB drive only holds up what's on
  it and no blocking write or sync takes a thread from the pool. Blocks wait in memory, counted as `writes` in the transfer's
  account, until their neighbours join them (1 MB, or 4 MB on drives the system says spin) or their piece is complete, and
  are then written in one go; more than 32 MB (64 MB) waiting goes out at once, the largest pieces first, or on drives that
  spin in the order of their place there. Each piece is hashed
  as its bytes arrive (`PieceHasher`, in order, padding as zeros), so a complete piece isn't read again; what had to be
  written before its turn is read back when it's checked. A piece is only checked once all of it is written, and `flush`
  writes what waits before it syncs, so progress still never counts anything that isn't on the disk. Blocks that couldn't be
  written are dropped and their pieces asked for again (`DiskWriteFailure`), and a file that vanished with its drive counts
  as a failed sync.
- **Room on the drive** — `DiskSettings` in the engine's settings: space is reserved off, quickly (`F_PREALLOCATE` on
  Apple's systems, `fallocate` on Android, the standard) or fully (zeros, while nothing downloads), and drives that can't, such
  as exFAT ones, go on without. The queue only starts a download where what its wanted files still take fits next to the
  reserve that's kept free (1 GB unless changed) and what the others on the same drive still write, and says how much is
  missing. A full drive, or one with less than the reserve left, pauses the transfer the same way, and the queue starts it
  again once there's room. A folder for unfinished downloads and an ending such as ".part" for files that aren't complete
  apply to transfers added afterwards: an ending goes once a file is complete in what was recorded, and never by replacing
  anything. Finished downloads and Move Files To… move with the categories' `Relocation`; between drives `VerifiedCopy` copies, puts the copy
  on the disk, reads it back and compares size and hash of every file, and only then is the original deleted.
- **Very large pieces** — v1 pieces that don't fit in memory on their way to the cloud wait in `PieceSpill`: a file for
  each piece in a folder of its own among the caches, every 16 KB block sealed with AES-GCM under a key that only exists in
  memory, hashed while it arrives, readable only after its check, and deleted once sent. Stopping, failing, removing and
  finishing the transfer delete its folder at once; what a forced quit leaves is removed when the engine starts. Blocks of v2
  and hybrid pieces are proven one by one instead (`BlockCheck`, `BlockProofs`): the controller asks peers for the hashes of
  a piece's blocks with the hashes beside the way up to the piece's own, and a block is right once its hash matches. Swirl
  answers such requests for every layer of a file's tree too, from disk, with limits per peer and per second. The add sheets
  say how much temporary space a torrent needs for the chosen files, and don't add it if that isn't free. A magnet link the
  person sends to the cloud says the same once its metadata has arrived (`TorrentStore+TemporarySpace.swift`, with
  `TorrentSession.temporarySpace(of:)`), as the alert "Very Large Pieces"; links that feeds and watched folders add don't. The queue doesn't
  start one without that room either (counting what running spills may still write), says how much is missing, and starts
  it once there's room; if the disk fills while it runs, it goes back to the queue the same way.
- **Destinations** — a torrent can go somewhere other than this Mac (`TorrentDestination`).
  `StreamingStorage` then sends files from first byte to last, only asks peers for the pieces that come next, so a slow
  upload slows the download, and sends nothing that wasn't checked. Where the destination takes several files at once
  (`TorrentDestination.filesAtOnce`, from `CloudDrive.filesAtOnce`: 3 for S3 and Azure, 2 for SFTP, 1 for the others; a group
  takes as many as its slowest member, and never more than 4), that many go side by side, each to its own sink, and their pieces
  take turns in the window, one of each at a time, with one piece for each file also when the window is full, so a slow file
  never holds up the others. The first file waits until what its sink needs is promised; one beside it only opens while that
  can be promised at once next to room for another transfer like it (`MemoryBudget.open(leaving:)`), and while the system
  isn't short of memory. A file that was opened and then gets no room is given up, and only opened again once its sink has
  ended, because services remove what a sink sent by the file's name. The same holds across attempts and streams: a file
  that's being opened when sending stops, also one that waits for memory, which ends then, gives up what it opened before
  it's opened again, and a new stream in the place of one (`TorrentController.openStream`) waits for what the old one still
  ends (`StreamingStorage.stillEnding`) before it opens anything; only the latest of two starts at once goes on. A stream that
  was closed stays closed: a call that reaches it late, as when hashes arrive just as it's replaced, opens nothing.
  `StreamProgress` keeps the first one's checkpoint as
  `current` and the others' as `alongside`, so
  each goes on from where it got to. Room is always taken in the order the pieces are needed,
  never for one after a piece that didn't get any, so what's kept can always be sent and transfers never wait for each
  other. `StreamingStorage.route` decides by the largest piece of the files still to send how pieces pass. Those that fit in
  memory (a sixth of the budget) are asked for once room for all of a piece is reserved; a piece is kept in one part for each
  file it belongs to, and each part goes to its file's sink as it is, with its room, which goes back once the destination
  has it. Larger v1 pieces wait in the spill, the one being sent and the next one, and go out a megabyte at a time once their
  SHA-1 is right. Larger v2 and hybrid pieces pass block by block: room is taken for runs of 64 blocks, the picker only asks
  for blocks with room (`PiecePicker.blockWindows`), each block is checked against its proven hash as it arrives, waiting up
  to 30 seconds for the proof, and goes to the sink as soon as it's its turn. A wrong block is dropped, asked for again, and
  its sender blamed like a piece that only it sent. Hybrid pieces whose blocks no peer that speaks v2 can prove go through
  the spill with their SHA-1. Either way a transfer needs a few megabytes of memory next to what its sink keeps, whatever the
  piece size; only when not even that fits does it wait in the queue and say why. Bookmarks let it continue after an
  interruption. With no local copy, these torrents send nothing to other peers, not even while they download.
- **Between download and upload** — with a buffer (`CloudTransferSettings`: off, automatic, which is a quarter of
  what's free next to the disk's reserve and at most 4 GB, or a set size), the spill of a transfer is as large as the buffer:
  a checked whole piece that has to wait while memory's window is half full moves there (`park`, hashed again as it's
  written) and gives its memory back, so the window reaches further ahead; large v1 pieces get more places there too.
  A block of a piece that passes one by one moves there once it's proven, the same way (`parkBlock`, `PieceSpill.storeChecked`),
  and is read back with fresh room when it's its turn; such blocks are asked for again after a failure or a stop, because
  what proved them isn't kept. The buffer holds as many pieces as its size allows, but at most 4096 (`PieceSpill.mostKept`),
  so that all of it can be kept for the next start. `UploadPace` holds the download, through its share of the global
  limit, once what waits passes 90 % of what may wait, from its own speed down to the upload's measured one as it fills, never
  below 16 KB/s while there's room. A failure keeps what waits; `DestinationRetry` tries again after 5 seconds, doubling up
  to an hour, for as long as it takes, and every half hour for problems that wait for the person (`DestinationProblem`:
  `signIn`, `full`, `rights`, which a destination sorts with `problem(with:)`), at once when the connection changes; the same
  stream goes on (`reconnect`). When the transfer stops, a buffer whose key the device's key store can seal (`KeySealing`,
  `SecretData` in the apps) is kept: `PieceSpill.Saved` in `StreamProgress` names its folder and each piece's file and key,
  every piece is read and hashed again before it counts at the next start, a new key seals what's written then, and
  `removeLeftovers(keeping:)` removes kept folders no transfer knows once the library is read. A file the service forgot
  starts again (`UnfinishedFileIsGone`, also when opening one that's continued). More places for the files (`copies` in
  `ResumeState`, `alsoSendTo` in `AddTorrentOptions`; earlier libraries read as one place): straight to several clouds, a
  `DestinationGroup` sends each file to all of them side by side, each with its own checkpoint and place, so one that forgot
  a file starts only that one again; saved on this device, a `DestinationMirror` for each copy reads checked pieces from the
  disk a megabyte at a time at its own pace, retries the same way, and a seeding goal waits until the copies arrived.
  Uploads to the cloud share `cloudUpload`, their own limit, and everything else this device sends to the cloud takes from it
  too (`TorrentSession.takeCloudUpload`, which the apps hand to CloudStorage as a `CloudBandwidth`): uploaded files, copies
  through this device, folders kept in step, web downloads and videos. All of them take it in the same steps
  (`LimiterChain.acquire`: at most half of the lowest limit, and 64 KB), so no amount can hang and each gets about the same share
  while others wait too. The snapshot's `sending` (`SendingProgress`) has the upload
  half's progress, speed, remaining time, what waits, the pace and the next try; a transfer straight to the cloud takes the
  slower half's remaining time.
- **Sharing and seeding from the cloud** — a transfer to a destination offers peers what it can really send
  (`ControllerCloudSeed.offerable`, which `offeredPieces` and `offers` use): the checked pieces its stream holds whole in
  memory or in the buffer (`StreamingStorage.offerable`, not the one being sent), told once a second so that a piece that
  leaves at once isn't offered for nothing, and withdrawn with `lt_donthave` (BEP 54) as soon as it left. Uploads read
  through `uploadSource`. A destination that can give files back is a `ReadableTorrentDestination` (`look`, exact `read`
  with the `DestinationVersion` the service said, `readingAccount`; `CloudTorrentDestination+Reading.swift` in the apps, the
  first readable member of a `DestinationGroup`).
  With `CloudSeedingSettings.isOn` (off by default) the stream's `.finished` no longer stops the transfer, `start` accepts
  a finished one, and seeding goals apply as for any seed. `CloudReadStorage` serves pieces of arrived files: one request
  for each file a piece has bytes in, the whole piece checked against its hash before anything of it is sent, then held for
  30 seconds or until all of its blocks went (`fresh`, at most 32 MB, counted in the transfer's account) so that the
  session's `ReadCache` takes its extents without asking the service twice; pieces over 16 MB are proven in 4 MB steps
  first. Every read says the version it's from where the service says one (`CloudDrive.readVersioned`, `CloudVersion`: the
  ETag, S3's or Azure's version id, the time of the last change and the size in Content-Range, SMB's
  size and time from opening the file), and the first one a file's reads say is what its proofs are tied to: a later read
  that says another is of a file that changed there, and nothing of it is sent. Where the service says none (FTP, SFTP),
  a proof keeps 16 bytes of each 16 KiB block's SHA-256 instead (1 MB at most, the proofs used longest ago go first), and
  each later read of a proven piece is compared with them before anything of it is sent. What's read counts in
  `CloudReadLedger` per account and calendar month, kept in the library under "cloudReads";
  at the limit nothing more is read for peers until the month ends. A piece that isn't right, a file that's gone, of
  another size or of another version, found when reading or by the look at the arrived files every 30 minutes (64 a round), stops its files'
  pieces (`CloudSeedState.changed` in `ResumeState`) and the snapshot's `cloudSeeding` (`CloudSeedingStatus`) says so.
  `recheck` of a transfer to the cloud runs `CloudCheck`: it stops the transfer, reads the files where their sinks said or
  where they'd be put, a stretch of pieces at a time in 4 MB requests counted in the memory budget, and files whose pieces
  all pass count as arrived, while arrived ones that fail are sent again under a free name. `usesFilesThere` in
  `AddTorrentOptions` runs it before anything is sent (`looksFirst`). Players read a cloud transfer's file through
  `CloudReadStorage.fileBytes`: from the stream while it holds the piece, from the service once the file arrived, 4 MB at a
  time with the next step read ahead; what was sent already but can't be read there yet is fetched again from peers into
  `ReplayPieces` (24 MB at most, checked like any piece, asked for next to the stream's window with the deadline window
  on it, and let go a minute after the player stopped).
- **Memory** — `MemoryBudget` counts what's on its way: pieces for destinations, what their sinks keep until the service
  has it, and blocks waiting for peers, as the copies that are sent. `PeerOutbox` gives each peer a queue of about two
  seconds of what it really takes, from 128 KB to 8 MB. The budget is 96 MB on phones, 192 MB on tablets and 384 MB on a Mac
  (`MemorySettings`, which each app sets). What the system says is left is read when the session starts, every 30 seconds
  and when the app comes to the front (`TorrentSession.appCameToFront`): iOS's `os_proc_available_memory`, `MemAvailable` in
  Android's `/proc/meminfo`. A Mac compresses and swaps instead of saying, and its pressure events are what count there;
  Swirl Server gives each engine a share of its own and watches the pressure itself (`PressureWatch`), so neither reads.
  While a quarter of it, with what the budget counts added back, is below the budget, half may be used, and below half
  of it a quarter, with an eighth to spare before it's more again (`MemoryBudget.noteFree`). A reading only stops more from
  being given out, and nobody is asked to let go of anything. Every running transfer has an account
  that's promised what it needs at least, room for its peers and, for a destination, one piece and what its sink needs;
  the rest is shared, and nothing is promised that doesn't fit next to what's shared out. A transfer to a destination
  only starts once its promise fits, and otherwise waits in the queue with a notice. Stopping, failing or removing a
  transfer closes its account, which gives everything back at once. When the system is short of memory (Apple's memory
  pressure events, iOS's memory warning, Android's `onTrimMemory`, all through `TorrentSession.memoryPressure`), the
  limit drops to a half or a quarter and grows back by a tenth every ten seconds. At a warning, pieces that nothing was
  asked for give their room back; at a serious one, everything that wasn't checked does, only what's sent next stays, and
  only one transfer to a destination goes on. While the limit is lower than what's promised, whoever waited longest gets
  room first, also within its promise. When the lowered limit can't hold a whole piece next to what the sink needs, pieces
  with a SHA-1 that don't get room wait in a spill made for the moment and pass through memory a megabyte at a time, and
  less is promised until there's room again, so that a transfer can start and get on within a quarter of the budget. A
  transfer that stops gives up a file that can't be continued, so that its sink doesn't keep memory nobody counts.
  `memoryUsage()` says who uses how much, for the developer tools' Memory page
  and for diagnostics (`MemoryReport.lines`).
- **Resume database** — SQLite (the system's on Apple devices) in Application Support. If it can't be read or saved, the session
  sends `libraryFailed` and the app shows why.
- **TorrentController** (one actor per torrent) — connections, choking, request pipelining sized to throughput, hash
  verification, peer banning, uploads, metadata, PEX, announces, streaming focus, resume data and crash recovery. A peer says
  what it has once (`toldAvailability`): a second bitfield, have all or have none is ignored. A magnet link whose metadata turns
  out private drops the peers that the DHT, peer exchange and local discovery brought, also those still on their way
  (`leavePublicSwarm`, BEP 27). A torrent file or link added again gives its trackers to the transfer that's there, but not
  to a private one; a link's wait until its metadata says whether it's public (`mergeTrackers`). They wait only in memory, so a
  restart before the metadata arrives forgets them.
- **Choking and seeding** (`Choker`, `SuperSeeder`, `PeerRank`, TorrentController+Seeding.swift) — every ten seconds the
  slots follow the line: going down last round's upload rates, the n-th peer has to reach n KiB/s to count, one more slot
  for growing, never more than the setting while it's a fixed number. Automatic, the standard (`UploadSlotTuner`,
  TorrentController+UploadSlots.swift), also goes above it: while every slot is busy, someone waits, each slot reached its
  mark and no limit or full line held the transfer back (85% of its own limit, its share or the global one; uTP at its
  target delay), one more slot opens, and stays if the next round sent at least half a slot's share more; one that doesn't
  closes, and the next try waits twice as long, 30 seconds up to ten minutes. After three rounds held back, slots above the
  setting close one a round while uploads stay as fast without them. At most four times the setting, or 50, and none above
  it on mobile data or while the system saves data; earlier versions' numbers that the person set stay fixed
  (`AppSettings.uploadSlotsAutomatic`). While downloading, tit-for-tat; while seeding, turns of a minute or four pieces
  (4 MiB at least), where waiting counts for more for peers that pass on quickly what they got (other peers announce those
  pieces soon after) and for those that lack the rarest pieces; one optimistic slot goes to whoever had it longest ago, new
  peers first. Super seeding (BEP 16) shows a peer one piece at a time and the next once another peer announced it, never a
  piece someone else is shown or two peers have, so the first copy leaves the seed about once; it starts by itself while a
  public torrent's only seed is this device and two peers could pass pieces to each other, ends once another seed is
  connected or counted, and stays off for private torrents unless the person switches it on in the transfer's menu
  (`ResumeState.superSeeding`). A peer that can't pass its piece on gets the next after a minute. Upload only (BEP 21) is
  said in the extension handshake and again whenever it changes, with libtorrent's `upload_only` message or another
  handshake; partial seeds are counted apart and not disconnected like seeds. A download that skipped files tells trackers
  what's missing of the whole torrent (`left`), says `event=paused` with its regular announcements (0 over UDP, which has no
  number for it), and sends "completed" and the DHT's seed flag (BEP 33) only once every piece is here. Some HTTP trackers may not
  know `paused` and refuse such an announcement. Candidates are tried by BEP 40's canonical
  priority (CRC32-C of the masked addresses, with this device's address from the router or from peers' `yourip`), and
  once a minute, while every place is taken, an idle peer gives its place to a candidate with a higher priority.
- **Automatic upload speed** (`UploadTuner`, TorrentSession+Seeding.swift, off unless turned on) — while something downloads,
  uploads are held to 60% for 15 seconds every three minutes, sooner when uTP sees packets wait in the router; if downloads
  get 20% faster, uploads are held to 80% of the speed that hurt, never below a speed found harmless. After ten minutes
  without harm the limit grows again step by step. It's one more upload limit in `plannedLimits`, so it's never above the
  person's own.
- **TorrentSession** (actor) — public API, queue manager (priority, then position; force start;
  seeding goals), global/alternative/scheduled limits divided between transfers by priority with a
  work-conserving water-filling allocator, incoming listener, network-path monitoring, updates stream.
- **StreamServer** — loopback HTTP with byte ranges; each read moves the picker's deadline window,
  so playback and seeking fetch the needed pieces first. It listens on 127.0.0.1 only, every address has a secret for that one
  file, made from a key that's new each time the server starts (`LocalSecret`, an HMAC with SHA-256 cut to 128 bits), and a
  request has to name 127.0.0.1, so other apps and web pages can find the port but get nothing from it. Secrets are compared
  in constant time, and once a few wrong ones came in, every request waits a second before it's looked at (`GuessLimit`).
  Cloud playback, live playback on the Mac and the relay's addresses for players do the same.
- **Strangers** — whatever comes from peers, trackers, feeds, links and torrent files can be made to do harm.
  Numbers are compared before they're calculated with, everything that's kept has a limit (`Doorway`,
  `PeerOutbox`, `LimitedLoader`, `TorrentInfo.maximumPieces`), and no piece counts without a check: for v2
  magnet links, `PieceLayers` gets the missing hashes from peers, with proof. Tests are in `HostileInputTests`
  and `HostilePeerTests`. What strangers can still do is in [SECURITY-MODEL.md](SECURITY-MODEL.md).
- **Places on disk** — a torrent only writes to files that are its own. If something else has its name, it gets
  another one (`findPlace`), and if its files are gone, it says so or loads them again (`lookedForFiles`).
- **Categories** — `CategorySettings` (in `SessionConfiguration`, saved by the apps as JSON with a version) has the categories,
  the rules in their order and the files to leave out. `add` sorts what's added (`sortIntoCategory`): the first rule that fits
  chooses, by tracker, name (with `*` and `?`, matched without going back further than the last `*`), size, kind of file
  (`FileKinds`, by bytes), feed, watched folder or privacy. A rule that asks about files a link doesn't know yet makes the
  decision wait until its metadata is there (`categoryMetadataArrived`), before anything is written, so its folder, limits,
  seeding goals, priority and skipped files (`FileSkipRules`: samples, endings, words, never everything) apply from the first
  byte. The category's ID is saved with the transfer (`TransferCategoryState`) and is in every snapshot. `categoryPreview` and
  `namePreview` say what rules and patterns would do, and `queueRules(for:)` gives the queue a category's own limits.
- **After finishing** — `planAfterwards` notes the steps of a transfer's category when it first finishes; `runAfterwards` does them
  one at a time and notes each one, so they go on after a restart. Renaming (`NamePattern`: name, category, tracker and dates, with
  folders, never over an existing file) and moving go through `relocate`, which notes the move in the library first
  (`Relocation`): on the same disk it's a rename, between disks a copy under a hidden name that gets its real name once it's whole
  and on the disk, and only then is the original removed. `startCategories` finishes or forgets an interrupted move before any
  transfer runs. Unpacking (`Unpacker`) reads ZIP (with ZIP64), tar (ustar, pax, GNU), gzip and xz (LZMA2) with Swirl's own DEFLATE
  and LZMA decoders, the same on every system, and checks every CRC and size. It writes into a hidden folder by going from folder
  to folder with `O_NOFOLLOW`, never makes links or anything executable, leaves out paths that lead outside, limits the total
  size, the free space, the number of files, the ratio of what comes out to what was read, and the time, refuses ZIP entries that
  share their data, and keeps the result only once all of it was checked. RAR, 7z, bzip2 and Zstandard are named and left alone.
  What only an app can do comes as an `AfterwardsRequest` in `categoryEvents` (a copy in the cloud, which counts once
  `CloudUploads` has nothing of it left, a notification, a Shortcut or a broadcast), answered with `answerAfterwards`. A category
  can remove its transfers, with their files (to the Trash on a Mac), once their seeding goal is reached and everything is done.
- **Many at once** — `change(_:_:)` applies a `TransferChange` (category, labels, priority, limits, seeding goals, sequential, folder)
  to many transfers one after another, with `BatchStatus` in `categoryEvents`. The batch is saved in the library as it goes
  (`BatchJournal`) and goes on after a restart; what each transfer was like before is kept, so `undoBatch` puts it back, files too.
  On the Mac (`App/Views/Categories`), the sidebar, a column, the inspector, the add sheets' suggestion and Settings › Categories
  show them; Move to Category and Edit Transfers start batches through `CategoryBatches`, which registers each with the
  window's `UndoManager` (Redo starts it again), and `BatchCapsule` under the list shows the progress, Stop and Undo. The iPhone, iPad
  (`iOS/App/Categories/EditTransfers.swift`, from `TorrentStore.categorySheet`) and Android (`ui/categories/EditTransfers.kt`) have
  Edit Transfers too: a preview of what each part would change and for how many, then the batch's progress with Stop, what failed and
  why, and Undo in the sheet, which hands the batch to the toast or the notice when it's closed early. On a server that's shown, the
  change goes to its `category.change`, which needs the right to control.
- **Move Files To…** — every move of a transfer's files is such a batch (`TorrentSession+Moving.swift`): `move(_:to:)` on
  every device, the Android bridge's `torrent.move` and `category.moveTransfers`, and a server's move from afar
  (`TorrentStore.moveOnServer`, and the Transmission and qBittorrent interfaces), so nothing moves from a loop that forgets
  where it was. The batch notes what each transfer was like before its files move, so undoing it after a restart puts the
  files back too. A transfer with nothing on the disk yet takes its place there and lets its check decide whose files that
  name has, so files that were moved by hand are found. Shutting down stops a batch after the transfer it's at (`stopBatches`).
- **The queue** — `QueueRules` (in `SessionConfiguration`, saved by the apps as JSON with a version) has the rules for slow
  transfers, the order of seeds, the time plans and the conditions. `manageQueue` asks every controller for its `QueueFacts` at
  once and lets `QueuePlanner` decide in the order of `ranked`: priority, then the place in the queue, where seeds by need
  (`SeedingOrder.need`) swap places among themselves (goal not reached, the furthest from it first; then the fewest seeds in the
  swarm; then the longest without uploading), and one that started in the last ten minutes keeps its place. Downloads, seeds,
  all transfers and categories have places of their own; force start goes past them but takes its place. `PaceWatch` notes a
  running transfer that stays below its threshold for the patience: it runs on without a place, as many besides as there are
  places, and takes its place again as soon as it's faster; one that had to stop lets the others of its priority go first for
  ten times the patience. Before anything starts, `memoryAllowsStart` still asks for memory and for the temporary space of
  large pieces. `TimePlans` works out what several plans mean together (alternative or own limits, the strictest of each;
  pausing everything or some categories; limits that categories share, which `BandwidthAllocator` fills like the global one)
  and when that changes next, by the device's own clock: on the day the clocks go forward the hour that doesn't exist never
  applies, and the hour that comes twice applies both times. The schedule from before is converted into plans
  (`TimePlans.converting`) that apply at the same minutes. `RunConditions` holds back every transfer, also those that were
  started at once, with what the apps measure (`deviceChanged`) and the network the engine sees: Wi-Fi by name, mobile data
  never or up to a monthly limit from a reset day (counted in the library, with what videos and uploads moved,
  `noteOtherTraffic`), roaming, charging, battery level, heat and time without use. What the device can't tell holds nothing
  back. Whatever waits says why (`WaitReason`, in `TorrentSnapshot.waitReason` and `notice`), and what holds back everything is
  `SessionStatistics.waiting`. A timer wakes the queue at the next change of a plan, of the month of mobile data, or of the time
  without use. What moved is added up per day, category and tracker (`HistoryRecorder`, saved once a minute into the library's
  `history` table: at most 500 rows a day and the last 400 days), on the device only, with `history`, `exportHistory` (CSV whose
  cells can't become formulas, or JSON) and `deleteHistory`. On the Mac, Settings › Queue has slow transfers, the order of seeds,
  the conditions and what happens when everything is done (`QueueSections.swift`), Bandwidth the time plans with a week to see
  them in (`TimePlansSection.swift`), and Advanced the history as a chart (`TransferHistorySection.swift`); a bar above the
  transfers says what holds back all of them (`WaitingBanner`).
- **Feeds** — `TorrentEngine/Feeds` reads and decides; `App/Model/FeedStore.swift` looks at feeds and `App/Model/FeedRules.swift`
  (`FeedRuleStore`) keeps the rules, both on every device. `FeedDocument.parse` reads RSS 2.0, RSS 1.0 and Atom with the fields of
  torrent sites, Torznab and Nyaa (at most 1,000 entries, texts cut short; bare `&` and HTML's names for characters are made
  readable first, UTF-16 becomes UTF-8, an encoding in which markup isn't ASCII, such as UTF-7, is refused, and so is a
  document that declares entities of its own, wherever the declaration is). `ReleaseName` finds the series, the season,
  episode, date or part in the ways scene groups, fansubs and sites in many languages write them, and the quality. Patterns are
  `TitlePattern`, an automaton of its own (Thompson's construction, matched like RE2) whose work grows only with the title's
  length, with a budget of steps, a deadline and the task's cancelling on top; back-references and lookaround are refused when
  a pattern is made. `FeedRuleEngine` is a value that the store runs away from the main thread, one pass at a time: rules are
  tried in their order, the first that fits decides, and series rules note in `SeriesLedger` what they take (claimed, then
  confirmed once the transfer is there or given back when it couldn't be added; claims that were never confirmed expire after
  two days), what waits for a preferred quality, and corrections (PROPER, REPACK, v2) of the same resolution. An item that no
  rule took only because of what its feed can still change (too few seeds, or a size the feed didn't give yet) is noted in
  `SeriesLedger.undecided` and judged again with each look at the feed that still lists it, for a week after Swirl first saw
  it and at most 2,000 items; what a rule took is never judged again, and a series rule that waited with it forgets it. A rule's action
  becomes `AddTorrentOptions` with its category's ID and `TransferSource.feed`. On the Mac (`App/Views/Feeds`) the Feeds view
  has Items, Rules and History (`FeedsTab`); the rule editor shows `FeedStore.preview` a moment after each change, and the
  File menu moves feeds and rules in and out (`FeedCommands`). Watched folders (`TorrentEngine/Watching`)
  are decided in one value per folder, `FolderWatch`, the same on every system: which files count (`.torrent`, `.magnet`, and
  `.txt` with magnet links; not hidden ones, a browser's unfinished ones, paths that lead out, or Swirl's own folders "Added to
  Swirl" and "Not Added to Swirl", whose names it notes in every language); when one is complete (the same size and time for 2
  seconds, and parsing, or 30 seconds more for one that may still be written; a text file whose last line has no end waits 10);
  what was added before (by path, size and time, and by the SHA-256 of what's in it, so a copy or a touched file isn't added
  again; a file that's gone is forgotten, so it comes in again when it comes back); and what happens then (`WatchAction`:
  leave, delete, move, or set aside with a note). Adding that fails for a reason that may pass is tried three times. Text
  files are read up to 1 MB, 20,000 lines and 1,000 links (`WatchedContents`). `WatchMemory` is saved as "Watched
  Folders.json" with a version, which backups keep; a damaged one is set aside and the next look only notes what was there.
  `FolderWatching` keeps them, runs a whole look into a folder with a path (`LocalWatchedFolder`: listing up to 10,000 files,
  8 folders deep, reading a file whole only while it stays as listed, moving with `NSFileCoordinator` and never over another
  file) with blocking calls on threads of their own and time limits, and answers Android's steps one by one. On Linux, Swirl
  Server's folders have plain paths, which `PathFolderLooks` looks into by itself: at once when a folder is added or
  changed, every 10 seconds, and when files that weren't complete may be; backups bring folders with paths there too. The apps add with
  the usual place, the folder's category or the rules, and `TransferSource.watchedFolder` (`WatchedFolderStore`).
  `FeedSchedule` keeps each feed to its pace:
  the person's interval or the usual 30 minutes, not sooner than the feed's `ttl`, `sy:updatePeriod` or `max-age` (up to 6
  hours), never before `Retry-After` (up to a day), twice as long after each error, outside `skipHours` and `skipDays`; it asks
  with `If-None-Match` and `If-Modified-Since`, up to four servers at once and one feed of a server after the other. Logins
  (`FeedLogin`) are in "Feed Logins.vault" (`SecretFile`), go only over HTTPS or inside the network and only to the feed's site,
  and a redirect to another server loses them (`LimitedLoader.withoutLogin`). `OPML` and `FeedRuleFile` (Swirl's own, and
  qBittorrent's rules) move feeds and rules; the word filter of an earlier version becomes a rule (`Feed.filterRule`) at the
  first start, and the screens of earlier versions go on showing and changing it.
- **Backups** — `TorrentEngine/Backup` writes and reads one file (`BackupFormat`): "SWIRLBAK", the length of the head, the head
  (JSON with the format's version, the date, the system, the app's version and, with a password, the lock), then chunks of at
  most 1 MB, each with its length (the top bit for the last one), its content and a 16-byte tag or a 32-byte hash. With a
  password the key comes from scrypt (`Scrypt.swift`, RFC 7914, after the password is normalized to NFC) with the cost and salt
  in the head, `BackupKeyCost.standard` N = 2^16, r = 8, p = 2 (64 MB); a file that asks for more than 256 MB or N·r·p above
  2^22 is refused unopened (`tooDemanding`). Every chunk is sealed with AES-256-GCM, its nonce the head's eight random bytes
  and the chunk's number, and it authenticates the head's hash and whether it's the last, so chunks can't be swapped, left out
  or cut off; 16 bytes of an HMAC with the rest of the key tell a wrong password from damage. Without a password a chunk ends
  in a SHA-256 hash of the head, its number, whether it's the last and its content, which finds damage and protects nothing.
  The content is entries (kind, name, data): a manifest, the app's sections (`BackupSection`, named with a version), each
  transfer's resume state with its torrent file or info dictionary, the library's totals and history, and an end that counts
  them. Kinds a later version
  adds are skipped, a later format is refused (`newerFormat`), and the head (64 KB), names (4 KB), entries (96 MB) and their
  number (2 million) have limits. `BackupWriter` writes beside the file (".….partial", mode 0600), syncs and renames it once
  it's whole, and refuses sections whose names start with "secrets." without a password (the torrent files and the feeds'
  addresses are in every backup, with any keys of private trackers in them; logins in trackers' addresses only with a
  password). `TorrentSession.makeBackup` writes
  the library off the actor in batches; `inspectBackup` reads everything once and changes nothing; `restoreBackup` reads it
  again and puts the transfers after the ones there with `RestoreOptions`: `FolderMapping`s from the other device's folders
  (Windows' too) to this one's, a fallback folder, cloud connections by ID or "" for this device, a choice of transfers,
  whether ones that are here take the backup's state, and `ImportCheck` (`quick`: the files are there and as long as they
  should be and a few pieces check out, otherwise the full check). The totals only go into a library that has none, and
  the history's days that are missing are added. `App/Model/Backup.swift` (`BackupStore`, on every device) adds the app's
  sections: `settings.1`, every value `AppSettings` reads (found by letting it read through `ReadingDefaults`, so a new
  setting comes along by itself) without the device's own; `platform.1`, PhoneSettings on iPhone and iPad and the Android
  app's own choices (`backup.platform`); `files.1`, "Feeds.json" and "Feed Rules.json"; and only with a password
  `secrets.cloud.1`, `secrets.feeds.1` and `secrets.route.1` for the connections, the feeds' logins and the proxy's password.
  A restore brings the transfers and the connections back at once (`CloudStore.restore` adds the ones that aren't here,
  untried, and leaves the others alone). Settings and feeds belong to stores that are open, so they wait in the library's
  "Restore" folder, the secrets encrypted with this device's keys, and `applyPending` puts them in place at the next start
  before anything reads them: only keys this version reads, folders (the download folder, the folder for unfinished files,
  the categories' and the backups') only where they are on this device after mapping, cloud places only for connections
  that are here, and the stores' files they replace kept as "….before-restore.json", the values of the settings they replace
  in "Settings.before-restore.plist" (in the form of the pending restore, so that it can be put back the same way). Automatic copies are "Swirl Automatic
  Backup <UTC date>.swirlbackup" in "Backups" or `backupFolderPath`, made every `backupInterval` days when a fingerprint of
  the library, settings and stores changed, the newest `backupCopies` kept; only files with that name are ever removed, and
  with a password from "Backup Password.vault" they're encrypted and have the secrets. On iPhone and iPad they're left out
  of the device's own backup. A restore or an import that a paired device asks for carries the folders it may name
  (`RestoreChoices.inside`, `App/Model/Backup+FromAfar.swift`): every folder of the transfers and the other app's list goes to one
  inside them (as it is, as the device mapped it, or to the fallback folder), web downloads and settings outside them are left
  out or go to the usual folder, and so are the watched folders and the places of feeds' rules.
- **Moving in and out** — `TorrentEngine/Import` reads other apps' lists and writes nothing of theirs: qBittorrent's
  `BT_backup` (libtorrent's fastresume files with qBittorrent's "qBt-…" values, the torrent files and `queue`; its SQLite list
  isn't read, and the error says how to switch qBittorrent to files), Transmission's `torrents` and `resume` (named by hash
  since 4.0, by name and part of the hash before, keys with hyphens or underscores), Deluge's `state` (`torrents.state` is a
  Python pickle of protocol 0 or 2, read by `PickleReader`, which runs nothing, makes only Deluge's two classes and has
  limits on values, depth and sharing; `torrents.fastresume`; the `.bak` copies; `label.conf`) and µTorrent's `resume.dat`.
  Files that the other app names with an ending while they aren't complete (qBittorrent's ".!qB" in libtorrent's
  `mapped_files`, Transmission's ".part" unless its `settings.json` turned that off, µTorrent's ".!ut") are found under
  either name, as `ResumeState.partEnding`.
  Every file has a size limit (64 MB, 256 MB for a list of all transfers, 4 GB of torrent files together, 200,000 names in
  a folder), only plain files are read, never links, and their bencoding has a depth of 32. `previewImport` says what's
  new and whether its files are found;
  `importTransfers` brings them in with folders, categories or labels, limits, ratios, file choices, progress and the
  `ImportCheck`, paused unless `keepsStates`, so that two apps never write the same files. `exportTransfers` writes the
  torrent files (with the trackers they have now), "Transfers.csv" (cells that a spreadsheet would run stay text) and
  "Magnet Links.txt" into a new folder, replacing nothing. `repairLibrary` keeps every row of a damaged library that can be
  read (`ResumeDatabase+Backup.swift`), puts the file aside, and takes what's missing from the newest three automatic copies
  and from torrent files in chosen folders, whose files it looks for in other chosen folders and the usual download folder.
  On the Mac, Settings › Backup & Moving (`App/Views/Backup`) and the File menu (`BackupRequests`) do all of it; a backup is
  written in the app's temporary folder and then moved to the place the save panel chose, which is all the sandbox opens.

### NetworkRoute (which way traffic takes)
- **One question before every connection** — `NetworkRouter.decide(for:host:transport:)` answers for each `TrafficKind` (peers both
  ways, DHT, Local Peer Discovery, trackers, feeds and links, cloud, SFTP, FTP, the media tools and their updates, playback,
  preview pictures, app updates, link previews, port forwarding, web seeds, web downloads, remote control): direct, only through one
  interface, through the proxy, or not at all. `RouteRules` has one choice for everything and others for some kinds, the proxy
  (whose password comes from the encrypted store and is never saved or logged with it), the VPN the person picked, and destinations
  that may always go direct, such as a NAS at home. Traffic to this device itself is always direct.
- **Closed by default** — while what a rule needs isn't there (the networks aren't known yet, no VPN, the picked interface is gone,
  no proxy), the answer is to wait: `route(for:)` waits until it is, until a time limit, or until it's cancelled, and nothing goes
  another way meanwhile. A proxy can't carry incoming peers, port forwarding or Local Peer Discovery, so they're off then, and so is
  Local Peer Discovery while everything goes through the VPN.
- **Generations** — every change of a kind's way is a new generation, and `watch(_:onChange:)` closes what was made under an older
  one at once, before waiters wake and listeners of `changes()` hear about it. When the VPN goes away, that's the emergency stop
  (`RouteChange.isEmergency`). Sockets are bound to the interface itself (`InterfaceBinding`: `requiredInterface` for
  Network.framework, `IP_BOUND_IF` and `IPV6_BOUND_IF` for BSD sockets, `android_setsocknetwork` on Android, loaded at run time), so
  nothing leaks in the moment before that.
- **Which interface is the VPN** — Android says so, and Kotlin hands the networks with their handles to `updateInterfaces`. Apple's
  systems call tunnels `.other`, so `InterfaceWatcher` (`NWPathMonitor` and `getifaddrs`) takes a tunnel with an address beyond its
  link, prefers the one the system sends everything through, and waits with `unclearVPN` when several could be it. A picked
  interface is remembered by its kind of name, its medium and the networks of its addresses (`InterfaceIdentity`), so the same VPN
  under another number is still found.
- **Proxies** — SOCKS5 (RFC 1928, with RFC 1929 sign-in, IPv4, IPv6 and names, which the proxy looks up) and HTTP CONNECT
  (RFC 9110, Basic sign-in), also over TLS, are the engine's own (`SOCKS5`, `HTTPConnect`). TLS to an HTTPS proxy is
  Network.framework's on Apple's systems; on Android and Linux, whose stand-in has none, `TLSStream` puts it on top of the
  connection, with `Android/CTLS` over the BoringSSL of Swift's Android SDK or the system's OpenSSL 3. It looks at every record
  before the library does (`TLSRecords`), and checks the certificate against the system's authorities only (`TLSAuthorities`: on
  Android the ones apps may trust, never those the person added), for the proxy's name or address, with TLS 1.2 at least. What
  reaches the proxy through the relay, such as curl's requests and Android's remote control, gets the same, and so do the relay's
  players for their web addresses there. UDP goes through
  SOCKS5's UDP ASSOCIATE (`ProxyDatagrams`); when a proxy refuses it, the router turns off what needs UDP and says why. Answers are
  read strictly, with limits on size and time (`HTTPHead`). `NetworkRouter.connect` opens a routed TCP connection
  (`RoutedStream`), and `resolve` looks names up at the proxy, through the bound interface's own name servers, or, only when the way
  is direct, the usual way.
- **Waiting on Android and Linux** — FoundationNetworking begins a request again from its first byte when a task is held and let go on.
  So a delegate that can't take more for now (`HoldingDelegate`) holds the connection itself with its session's `HoldingQueue`,
  ten seconds at a time at most, and every byte comes once.
- **The relay** — `LocalRelay` listens on 127.0.0.1 only, refuses everyone else, and wants a password made at each start. It speaks
  SOCKS5 and HTTP (CONNECT and plain requests) and applies the route of the kind of traffic the name says. `RelayAccess` gives yt-dlp
  and FFmpeg proxy variables (`--proxy` for yt-dlp inside the app on iOS), the Mac's media sandbox only the relay's address, curl a
  `socks5h` address, and players addresses of the relay whose playlists it rewrites (`Playlist`). macOS's ssh gets a one-time
  `RelayTicket` in its environment and a ProxyCommand that hands it to `nc`. Once it stops, or the system ends it, as iOS can while the
  app is suspended, nothing it gave out works anymore, and the next start has a new port and password. It looks names up once more,
  so for the kinds whose callers keep links from elsewhere away from this device and the same network (`keepsToTheInternet`: web
  downloads and web seeds) it refuses what isn't on the internet (`NumericAddress.isPublic`) or is this device's own: an address in
  numbers before connecting, a name by where the connection went, before a byte goes through. Only DownloadKit's finding that the
  person typed the place lets one through (`expect`, said inside the app before every request, for two minutes); on Android, where
  `URLSession` comes as one, those findings say which places keep to the internet. Through the person's proxy the proxy looks names
  up and only its own network is reachable, so that's left to it. An access that keeps to the internet in any case
  (`access(for:keepingToTheInternet:)`, signed in as `<kind>-internet`, without `no_proxy`) is what yt-dlp and FFmpeg get for a video
  that a paired device without the right to manage added from afar (`Nearby`, Docs/REMOTE.md, "Rights").
- **URLSession** — `RoutedURLSession` makes each task in a session for the way its kind goes now: without anything in between while
  that's direct, otherwise with the relay as its proxy and no failing over. A direct session ends with its tasks once the way changes.
  On Android, where `URLSession` has no proxy of its own, the relay becomes the whole process's proxy the first time it's needed, keeps
  running from then on, and decides for everything `URLSession` loads together the most careful way (`decide(forAll:host:)`).
- **Test** — `RouteProbe` measures the time to connect, asks an echo server which address others see and a STUN server whether UDP
  goes through. Both are outside Swirl, so it only runs when the person asks.
- **Forgotten places** — `ForgottenPlacesTests` reads the apps' and the engine's sources and fails when something connects, listens,
  looks a name up or starts another program without the route and isn't on its list. The list counts single places: each entry is
  one pattern in one file, as many times as it's there, with how it follows the route, so one more in a listed file fails too. It
  looks for sockets, name lookups, `URLSession`, Java's connections, players (AVFoundation, ExoPlayer and its data sources), image
  loaders (`AsyncImage`, Coil, Glide), started programs (`Process`, `posix_spawn`, `fork` and `exec`, Kotlin's `ProcessBuilder`, and
  the starters `Command`, `ProcessChild` and Swirl Server's `Posix.spawn`, whose callers each say what the program gets) and, in
  Safari's extensions, `fetch`, `XMLHttpRequest`, `WebSocket` and `EventSource`. The engine's own primitives (`TCPChannel`,
  `UDPSocket`, `PeerListener`) stay on it: only `NetworkFactory` makes them, after `RoutedNetworkPolicy`. So do remote control's
  connection, listener and search, after `RemoteRoute`, the servers on 127.0.0.1 for the player, Sparkle, and the one place on each
  system that the apps' own web connections and players come from.
- **The apps' own connections** — players get what they open from one place: `PlayerAsset` on the Mac and the iPhone, with
  `LocalRelay.playerAddress(for:)`, which opens files and the app's servers on 127.0.0.1 as they are and anything else only as one of
  the relay's player addresses for `.playback`, once the route says it may go (otherwise it throws why, which the player shows).
  On Android, `PlaybackService`'s data source (`player/RoutedDataSource.kt`) uses the relay as its proxy instead, so that the
  player keeps Android's own TLS to the server. Preview pictures load with `LimitedLoader` as `.thumbnails`, Swirl's releases as `.appUpdates` (`ReleaseChecker`).
  Kotlin opens web connections only in `system/RoutedHttp.kt`: on the `Network` the engine names (names are looked up there too),
  through the relay as an HTTP proxy, or not at all (`RouteClosed`, which says why). Files, `localhost` itself, and 127.0.0.0/8 and ::1
  written as numbers are opened as they are; a name under `.localhost` takes the route like any other, because the network's name
  server looks it up and may answer with any address (`RouteHost.isLoopback` does the same). Java's `Authenticator` gives the relay's password
  only to the relay, and only for the connection being made on that thread, so it goes in the tunnel's CONNECT and never inside it.
  What's open closes when its kind's decision changes. Sparkle loads by itself and can't be bound to an interface or sent through a
  proxy, so `UpdateController` lets it check and download only while `.appUpdates` goes directly: its delegate refuses every check
  otherwise (`updater(_:mayPerform:)`, which also covers the checks Sparkle starts by itself), a download stops when the way
  changes, and meanwhile Swirl looks at the releases itself through the route and opens the download in the browser. Settings and
  the update window say why.
- **Settings** — the apps keep what the person chose as `RouteRules` (`AppSettings.route`, JSON under `routeRules`; settings from
  before there was a route are direct, and what can't be read at all is off). `Settings.swift` has what the pages change: "Only
  through the VPN" (`isOnlyVPN`, which also reaches a proxy only through the VPN), kinds that Advanced sends around the VPN,
  exceptions as people type them (at most 64, never a network of every address), and `RouteOverview`, what each group of traffic
  does now and which interface is the VPN. `RouteStore` (App/Model) configures `NetworkRouter.shared` before the session is made and
  whenever a setting changes; a proxy's password lives only in its own `SecretFile` ("Proxy Passwords.vault"), by the proxy's ID,
  and until that's open, what needs it waits. It runs the Test on request, and when a change is an emergency it shows why and
  posts a notification (on Android, Kotlin does, from the bridge's `route` event), which goes away once the way is back. Apple's
  systems read the interfaces themselves (`watchInterfaces`, also while the page shows them); on Android, `system/RouteNetwork.kt`
  reports every network with its handle (`route.networks`) and tells Kotlin's own connections which `Network` or relay to use.

### DownloadKit (web downloads)
- **One file, several connections** — `DownloadEngine` (an actor) keeps the list, the queue and the saved state; each download is a
  `FileDownload` actor whose connections read and write off it. The first answer says the name, the size and whether parts can be
  joined: only a 206 with a strong ETag, or a `Last-Modified` at least a second older than its `Date` (RFC 9110), or a checksum that
  will tell. Then connections are added one at a time while each makes it at least 12 % faster (`ConnectionController`), up to 8 per
  server, and take the second part of the stretch that would take longest (`StretchPlanner`). Every later request has `If-Range`.
- **Servers that object or can't** — one that answers 429 or 503, breaks off connections or sends parts that don't fit keeps one
  connection, for every download while the app runs (`ServerNotes`). One that ignores ranges, says no size, packs its answers or
  sends wrong `Content-Range`s is asked for the whole file, and the person is told that a pause starts over. A file that changed on
  the server starts over, with a warning.
- **Mirrors** — from the request, a Metalink file (RFC 5854 and 3.0) or the server's `Link: rel=duplicate` (RFC 6249). A new
  connection goes where one more helps most (`SourceChoice`), and errors count against a place. Bytes of different places are only
  joined when a checksum will show they belong together. A part that fails its hash drops the place that alone sent it; without part
  hashes, a file that fails its checksum has what other places sent loaded again from the address the person gave, and compared.
- **A file that's also a torrent** — a Metalink file's `metaurl` of the media type "torrent" (or a version 3 `url` of the type
  "bittorrent") makes the file a torrent transfer: `WebDownloadStore+Torrents.swift` loads the torrent file
  (`LinkInspector.torrentFile`: a stranger's address, at most 64 MB, a bencoded dictionary), and `TorrentSession.add(torrentFile:of:from:)`
  adds it with the file's http and https mirrors as its web seeds (`AddTorrentOptions.webSeeds`, origin `.link`, never in the same
  network), so one transfer loads from the swarm and the mirrors at once, every piece is checked with the torrent's hashes and the
  file is on disk once. `Metalink.File.torrentPlan` decides what fits (`TorrentLayout`, what the torrent says about its files): the
  only file of a torrent of one file, whose mirror is the file's address; in a torrent of several, the file at the `metaurl`'s `name`,
  or else the one with the file's name, which alone is wanted then, and the mirror's address without the torrent's name and the
  file's path at its end, which BEP 19 adds again. A size that differs, a torrent without the file, or a private torrent while
  there are mirrors (it may use none of them, BEP 27) leaves the torrent out. A file whose torrent doesn't fit or can't be loaded,
  or whose mirrors are all FTP or SFTP servers, goes on as a web download; one with nothing but a torrent goes as that torrent, or
  fails with why. Adding a torrent that's there already gives it the mirrors it lacks, but never turns one back on.
- **HTTP/3** — every connection has a session of its own, so the `Alt-Svc` an answer has (RFC 7838) is kept in `HTTP3Servers`
  (same host and port only, at most a week, 512 servers), and the next requests to that server set `assumesHTTP3Capable`: QUIC from
  the first request on, with the system's fall back to HTTP/2 or 1.1. Only while `.webDownloads` goes direct for TCP and UDP
  (`DownloadNetwork.allowsHTTP3`, which other networks, such as the web seeds', leave off), and a request that lands in a session
  through the relay, or while UDP doesn't go straight there, has it taken away again, as the relay carries TCP only. A direct
  session ends when UDP's way changes as well as TCP's (`RoutedURLSession`), so an open QUIC connection stops with it and the next
  request asks again. The version a connection used is what the task's
  metrics say (`networkProtocolName`), per connection in the details. On Android and Linux, FoundationNetworking (libcurl) has
  neither HTTP/3 nor these metrics, so the details name no version there.
- **Checks** — by hand, from Metalink, from the server (`Repr-Digest`, `Content-Digest`, `Digest`) or from a checksum file next to
  the file (`ChecksumFile`: GNU, BSD and PGP-signed lists). A finished file says what it matched, or that there was nothing to check.
- **Going on** — one JSON file per download, written after the bytes reached the drive, says which bytes are there, who sent them
  and what proved the file. Downloads go on after a pause, a crash, a network change (`networkChanged` restarts quiet connections
  where they were) and an expired link: `DownloadLinkRenewal` asks the app for a new address, which has to prove the same file, and
  what proved it moves with the address, so that it goes on there after a pause too. The person can give one too
  (`DownloadEngine.replaceLink`, `LinkReplacement.swift`): it's only taken once it shows the same file before anything is used, by the
  size and the same ETag or modification time, a checksum its server sends, or the first and last 64 KB of what's on the disk asked
  for again and compared (`LinkComparison`); what went to a stream can't be read back, so there only the server's word counts. A
  server that proves nothing from one request to the next is refused too, since the download would start over with it.
- **Strangers' addresses** — `AddressGuard` checks every address before each request and after every redirect, with a new name
  lookup: http and https only, no ports of other services, never this device or the same network unless the person typed it,
  also in the IPv6 form of one of the device's IPv4 addresses. A blocklist is asked about an address in its usual form, however
  the link wrote the number, and an SFTP or FTP link is checked the same way before `LinkInspector` asks its server (`checkServer`),
  as is an SFTP or FTP mirror before every request.
  `WebClient` follows redirects itself, keeps no cookies, and sends a sign-in only to the origin of the address the person gave.
- **Files** — a `.part` file in the destination, opened with `O_EXCL` and `O_NOFOLLOW`, is renamed at the end without replacing
  anything (`PartFile`). Names from servers are cleaned, also of invisible characters and runs of spaces that could hide a second
  ending, and numbered like Finder's (`DownloadNames`), files on a Mac get the
  quarantine mark, and `ContentSniffer` warns when a file's start doesn't fit its name.
- **Streams** — a `.stream` destination such as cloud storage gets the file in order without the disk (`StreamFeeder`): bytes that
  arrive early wait in the app's counted memory, the connection with the next bytes never needs any, and none loads more than 32 MB
  ahead. A destination that loads addresses itself (`DownloadFetcher`) can be given the address instead, and takes away a file it
  loaded that doesn't match its checksum.
- **What the app hands over** — `DownloadNetwork` (its route), `DownloadMemory`, `DownloadBandwidth`, `DownloadSignIns`,
  `DownloadStreams`, `DownloadSource` (SFTP and FTP through CloudStorage) and the link renewal. Each has a plain version of its own.
- **The route** — `RoutedDownloadNetwork` is the network when the app hands over none: every connection is a `RoutedURLSession`
  of `.webDownloads`, straight there while the way is direct and through the relay otherwise, and names are looked up with
  `NetworkRouter.resolve`, by the proxy where there is one. A way that isn't ready or is off is waited for like a lost connection
  (`DownloadError.waitingForRoute`, whose notice is the route's own reason, such as the VPN it waits for), and never held against a
  server. The relay hears what each check found (`willConnect`), so that it keeps to it when it looks the name up again.
- **Adding** — `DownloadPlanner` turns what the person asks for (`DownloadOrder`) into requests: a list keeps its order without
  repeats, a name, a checksum and mirrors only go with a single file, a sign-in only to its own site (scheme, host and port) and
  never to a mirror, a name and password in an address are taken out of it, and a service is never handed an address that needs
  a sign-in. `LinkBatch` sorts pasted text into magnet links and the rest, and the first of those says where all go
  (`LinkHandler`). `DownloadHolding` decides what waits while the queue's conditions hold back every transfer.
- **Links and web seeds** — `LinkInspector` says what a link is (magnet, torrent, Metalink, a video page, a page or a file),
  `PageLinks` lists a page's files by kind, `DownloadLinks` finds addresses in text and writes out series like `file[001-100].zip`.
  `WebRangeLoader` loads parts for BEP 19 and 17 with the same checks, without sign-ins or cookies. A person's own web seed may be
  in the same network (`allowsLocal`), and a busy script's wait in the body of its 503 counts like `Retry-After`.
- **Lending to the system** — `DownloadEngine.handOff` lends what's missing of a running or waiting download to iOS's background
  downloads (`HandOff.swift`), in at most 256 parts of at least 16 MB, each a request with `Range`, `If-Range`, no sign-in and the
  address where the download's own connections were last answered after the redirects they checked. The connections finish what
  they hold and leave lent bytes alone (`SavedDownload.lent`, saved before the system has any of it); a run that has nothing else
  to do waits for them. `takeBack` joins a part only if it's the 206 of that stretch, of the same file by its validator, from an
  address that may be visited, and gives it back otherwise; `giveBack` returns what the system won't load. Only a download in a
  folder, of a known size, that can continue, without a sign-in, with at least 8 MB missing, whose bytes come from one place or have
  a strong checksum, can be lent. The whole file is checked as always once every part is in it.
- **Later changes** — `addMirror` adds a place to a download that's in the list, `relocate` follows a finished file the app moved,
  and `adopt` adds a download as a backup had it (`Changes.swift`).
- **Tests** — whole downloads against `TestServer`, a server inside the test that URLSession reaches as its proxy, so that it can be
  any number of sites: good ones, and ones that ignore ranges, cut off, stall, change the file, lie, are busy, expire or lead to
  local addresses, with files from 0 bytes to 100 GB (that one to a stream, checked byte by byte and never stored).

### RemoteKit (remote control)
- **Both sides** — `RemoteServer` (an actor) greets connections, pairs devices, checks every call against the device's rights and
  the allowed folders, hands it to the same dispatcher as the Android bridge, and sends states as merge patches. `RemoteConnection`
  and `RemoteClient` are the device's side, and `RemotePairing` pairs by QR code or by a typed code with CPace (X25519, SHA-512 and
  Elligator 2, checked against the draft's test vectors).
- **TLS 1.3** with Network.framework on Apple's systems: both sides show a self-made certificate whose key stays in the keychain,
  and each pins the other's key (`TLSConnector`, `RemoteListener`, `RemoteIdentity`). `RemoteBrowser` finds servers with Bonjour.
- **The route** — RemoteKit depends on NetworkRoute. On Apple's systems its connections, its listener and its search ask for
  `remoteControl`'s way before they start (`RemoteRoute`): straight there, bound to the route's interface, through the relay with
  HTTP's CONNECT, or not at all; nothing listens or looks through the proxy. Each keeps a `RouteWatch`, so all of it ends at once
  when the way changes, and the Mac listens again the new way. Android does the same in Kotlin.
- **The rest doesn't know TLS**, so Linux and Android only add a link of their own. [REMOTE.md](REMOTE.md) describes all of it.
- **The device's side in the apps** (`RemoteModel`): `ServerSession` keeps one paired server connected and reads its `update`
  into the engine's own types, with this device's changes on top until the server shows them; `RemoteStates` reads its other
  states (feeds and their rules, video and audio, uploads, cloud connections without credentials; in `ServerLists.swift` its
  categories, unfinished uploads, folders kept in step and paired devices, never with a key; in `ServerWebDownloads.swift` its web
  downloads and the answers about links, in plain values, since the module doesn't know DownloadKit; in `ServerPages.swift` its
  route, backups and watched folders, and what its bans, history, diagnostics, backups and moving in answer) and `RemoteSettings` says
  which settings are the server's: all but how the device looks, tells and keeps working, since the app shows the server that's shown,
  with its queue, route, watched folders and automatic backups. In `App/Model`, `RemoteServers` follows the paired servers, and `ServerMirror` gives the
  screens copies of `FeedStore`, `MediaStore`, `CloudStore`, `CloudUploads` and `AppSettings` that show the server that's shown,
  keep nothing on the device and send every action there, with this device's changes shown at once until the server shows them
  (`ShownChanges` in RemoteModel, the same rules as `PendingChanges` for transfers), and `ServerMirrorLists` (`ServerMirror+Lists.swift`) copies of
  `CategoryStore`, `CloudSync` and the cloud's `UnfinishedUploadList` (`TorrentStore.shownCategories` is the one the screens about
  transfers use), and `ServerMirrorWeb` (`ServerMirror+Web.swift`) a copy of `WebDownloadStore` whose every action is a `web.*`
  method there, with a page's offer kept on the device; a server's connection is a `ServerDrive`, which renames, moves, copies, makes
  links, searches and tells its free space with the server's `cloud.` methods where its service can (`cloud.capabilities`, kept by
  `ServerCloudAbilities`) and the rights allow (`ServerMirror+Cloud.swift`), and the sheet for adding there offers a folder of its
  connections (`ServerAddDraft`), for which the server looks at a torrent file and says the temporary space its pieces need there
  for the files that are chosen (`torrent.inspect`, `torrent.space`); what it plays reaches the player through `CloudPlayback` from
  `stream.read`, a playlist that it still converts with its parts too (`CloudPlayback+Playlists.swift`). Each stream there is
  closed when its player stops or the server stops being shown (`stream.close`), and a feed rule's patterns are checked on the
  device before the rule goes there, as for this device's own rules. `ServerMirrorPages` (`ServerMirror+Pages.swift`) holds the
  server's own pages for the Mac, iPhone and iPad, whose views both apps compile (`App/Views/Remote/Server*Page.swift` and
  `ServerPageParts.swift`): its route with the Test, watched folders, backups and moving in, bans, history and diagnostics report,
  each call by the rights; the store's bans and history go there while a server is shown.
- **The engine behind it** is the same on every host: `RemoteEngine` joins a `RemoteServer` to the bridge's JSON dispatcher
  (`{"ok": …}` or `{"error": …}`), reads the engine's events only while a device is connected, and turns what the engine plays from
  127.0.0.1 or a file into a stream with a secret of its own for one device, read through the connection in pieces
  (`RemoteStreams`, `stream.read`).
- **A server's cloud connections** are added, changed and tested from afar with `cloud.connect`, which only a device that
  manages may call: `RemoteConnectionForm` (`ConnectionForm.swift`) is what the apps' forms and the command line `swirl` send, what
  `RemoteEngine` checks before the engine reads it, and what the device reads of the answer, the SFTP server's fingerprint and the
  `cloud` state. The apps' side is `ServerMirror+Connections.swift` in `App/Model`, with `ServerShellDraft` for an SFTP
  connection's options there; the web page's is `Server/Web/js/screens/connection.js`.
- **The Mac** answers paired devices from the app and from its background part: `RemoteControl`
  (`App/Integration/Remote`) is a `HostedService` of `SwirlHost`, with the keychain's key, Bonjour, the person's choices and the
  folders Swirl uses. The Mac target compiles the Android bridge's dispatcher (`Android/Bridge/Sources/SwirlBridge`, without the
  files that are Android's and Linux's), and `Engine.host(_:)` lends it `SwirlHost`'s stores, so there's one set of methods and
  events for Android, Linux and the Mac. `SwirlHost`'s hooks tell its services what they heard (`HostEvent`).

### Concurrency model
All mutable engine state is isolated to actors (`TorrentSession`, `TorrentController`,
`DiskStorage`, `DHTNode`, `TrackerAnnouncer`, `ResumeDatabase`). Network reads and disk I/O run
off-actor and hop back with results. Rate limiting is non-blocking: request scheduling asks how many
bytes are available now and defers the rest to the next tick. The session's update loop ticks once
per second only while something is active and otherwise sleeps until woken.

### Logs
What the engine and the apps write to the system's log says nothing of anyone: every value in a message says what it may show, names,
addresses, links, paths and errors' descriptions are private, a hash (`privacy: .private(mask: .hash)`) stands for a torrent or a peer
where lines about it have to be told apart, and an error is logged by its domain and code, `kindForLog` (`TorrentCore/LogKind.swift`).
On Android, the stand-in for Apple's `Logger` (`Packages/TorrentKit/Android/OSLog`) writes only in debug builds and leaves out the same,
and Kotlin logs only kinds of error. `QuietLogsTests` reads every source that ships and fails on a value that could say more, and lists
the few public ones, such as ports and counts, with the reason. On Linux the stand-in writes in every build, through Swirl Server's
writer (`LogOutput.use`): with the journal's `<N>` levels under systemd, and engines' lines say "user 2" rather than whose they are.

### Reliability
- Progress is saved every few seconds while it changes, always after `fsync`, and on Apple devices also `F_FULLFSYNC`, which
  empties the drive's own memory. If `fsync` fails, the last safe progress is kept and the transfer stops with a message. Some
  drives, such as network drives, can't promise that data survives a power loss.
- A torrent found running at launch was interrupted; pieces written after the last save are
  recovered by verifying only what's missing (`recoversDownloadedDataAfterAnInterruption` test). `DiskWritingTests` cut the
  power between writes and the record, fill a drive, make it read-only and pull it out, and nothing that was recorded is lost.
- Network loss pauses connection attempts; when the path is restored, peers are retried, back-off
  is reset and every transfer re-announces. When the device's address changes, such as from Wi-Fi to mobile data, every
  transfer re-announces too, and the session sends `networkMoved`: the apps' web downloads start the connections that went
  quiet again at once, and watch those that were open for five seconds, so that one quiet for a second goes again too
  (`FileDownload.networkChanged`); cloud uploads whose bytes stopped moving stop where they are, keeping what arrived, and
  go again (`CloudUploads.networkMoved`).
- Crashes on purpose: `Reliability/CrashPoints.swift` names every step of writing, moving, uploading and saving
  (`CrashPoint`), from blocks that are in their files but not synced to a move whose note is still in the library. In debug
  builds a test makes one of them the crash: everything in its folder is copied aside at that moment, while writes there wait
  (`CrashPoints.writing` in `DiskStorage.writeAll`, `ResumeDatabase.run` and `Relocation.perform`), and the engine starts again
  from that copy. Release builds have empty calls there. `CrashTests` crash at each step and check that nothing that was
  confirmed is lost, nothing is counted twice, every move is finished or undone, and every file reaches the cloud once and whole.
- Broken surroundings (`SurroundingsTests`): a full drive, a stuck one and a folder without rights stop only what goes there and
  lose nothing that was recorded; clocks that jump ten years either way don't make bans last for years (`AddressBan.isActive`)
  or forget the month's mobile data (`noteMobileData` keeps the month it left); web seeds without a name service or that answer
  nonsense don't hold up a transfer; a device that's too hot holds transfers back until it has cooled down.
- Long runs (`LongRunTests`, only with `SWIRL_LONG_RUN`): hours or days of random changes from a seed, measured with the system's
  own counters (`ProcessResources`: `proc_pid_rusage` and `proc_pidinfo` on macOS, `/proc` on Linux and Android, what iOS still
  allows), which fail if threads, open files or resident memory grow, or the memory budget is exceeded.
- The diagnostics report: `TorrentSession.diagnostics()` gives the memory budget and what the process holds, transfers counted
  by state and by why they wait, the network and the route, the settings, and the kinds of recent errors. `DiagnosticsRedaction`
  keeps only the numbers, switches and choices of the settings and the network's state, by their structure, so that what they
  get later is safe too, and `ProblemLog` only the domain and code of errors from the library, the disk, trackers and the cloud,
  in memory. `App/Model/Diagnostics.swift` adds the app and the device. The apps show all of it, and only the person shares it.
  A paired device may ask a server for its report (Docs/REMOTE.md, "Rights"): the server describes itself, and RemoteKit's
  `Redaction.withoutAddresses` takes every web, e-mail and IP address and path out of what comes back.

## Swirl Server

`Server/` (Linux only) runs the engine without the apps, for whoever has a computer that's always on ([SERVER.md](SERVER.md)
for owners). It adds no engine of its own: each person's engine is the Android bridge's (`EngineHost`), with `App/Model`.

- **A process for each person.** The bridge's `Engine` is one per process (its settings are the process's `UserDefaults`), so
  `swirl-server run` starts itself again as `swirl-server engine` for each `[[users]]` entry, with only the descriptors it's given:
  standard error for the log, 3 for messages from the server and 4 for those back, as four bytes of length and JSON (`Frame`). The
  first message has `EngineHost.start`'s options (the person's folders, language, `deviceClass: "server"`), their settings, their
  key and their limits; then come `call` and `answer`, `numbers`, `watch` and `event`, `settings` and `stop`. The server
  (`Supervisor`, an actor) starts an engine that ended again after 1, 2, 4 … 60 seconds, but not one whose settings were wrong
  or that couldn't read its start message (`RestartPlan` in ServerCore decides, so its tests need no process).
  Engines get a small environment of their own, without the system's proxies, which libcurl would follow around Swirl's rules.
- **Settings** (`ServerSettings`, from TOML with a reader of its own, `TOML`) are checked before anything starts: the server's own
  sections by the reader, and the engine's settings with `EngineHost.settingKinds()` and `checkSettings(_:)`, which try them on
  settings of their own in a domain that's thrown away. An engine applies what's new or changed in the file since last time
  (`FileSettings`, `Server Settings.json`) with `applyBeforeStart(_:downloadFolder:)` before its session exists, so nothing connects
  with older settings, and with `settings.set` after a reload (SIGHUP).
- **Memory:** `MemoryClass.server` allows 512 MB. The server shares a quarter of what's free (or of its cgroup's `memory.max`) between
  its engines, as `AppSettings.memoryLimit` (`MemorySettings.limit`), and each engine reads the cgroup's use and PSI every five seconds
  (`MemoryPressureRule`) and calls `app.memoryPressure`, as Android's `onTrimMemory` does.
- **Keys:** `ServerKeys` (`CloudStorage/SecretFile+Server.swift`) is the third `KeyWrapper`, beside Android's Keystore: AES-256-GCM
  under a person's key, which is HKDF of the server's key and a salt in their folder. The server's key comes from a key file
  (`KeyFile`, checked on the open descriptor), systemd's credentials, or scrypt of a password; `keys/check.json` holds an HMAC
  that refuses another key before anything is put aside.
- **Space:** `SpaceWatch` measures a person's folders (`FolderSpace`) and, at their `space`, pauses their unfinished downloads
  and refuses new ones (`SpaceRule`), until a few percent are free again.
- **Status and numbers:** `Listener` gives each connection a thread with time limits, `HTTPRequestHead` reads requests with limits,
  and `MetricsText` writes Prometheus's format from `EngineNumbers`, which an engine counts from its events: speeds, totals, states,
  DHT, the memory budget, errors by kind and failed calls by code, never a name, an address or a message.
- **Watching from the server:** `Supervisor.call` turns the engine's addresses for playing (`torrent.streamURL`, `media.playURL`,
  `cloud.playURL`), which only work on 127.0.0.1, into `/play/<secret>/<name>` (`PlayLinks`), and `PlayServer` passes the player's
  requests with their ranges to the engine, or has FFmpeg convert the file to fragmented MP4 as it goes, through Swirl's guard with
  that one address (`SWIRL_ADDRESS`; see "Video and audio downloads").
- **Stopping** (`StopPlan`): every engine is asked at once, gets SIGTERM after three quarters of `stop-within`, and is ended half a
  second before the end; `KillMode=mixed` leaves this to the server. `Reaper` collects every ended process, as a container's first
  process has to, and keeps the end of one nobody asked about yet.
- **Remote control** (`RemoteControl` behind `RemoteAttachment`, with `[remote]` on): a `RemoteServer` for each person with
  their own devices, rights and downloads as folders, joined to their engine by RemoteKit's `RemoteEngine` through
  `ServerHost.engineCall`, so streams through the connection work as on the Mac. One TLS listener with the server's key serves
  them all: TLS 1.3 through the system's OpenSSL (RemoteKit's `Linux/`, over `Packages/TorrentKit/Linux/COpenSSL`), each connection
  on a queue of its own with a non-blocking socket, the device's key judged in the handshake, and `RemoteRoutes` handing it to its
  person, or to the one who pairs. `RemoteGates` makes a failed try wait on every person's server. The engines' events reach it in
  their order from the threads that read them; `PersonEngine` tells an engine that starts again what's watched, and `EventRelay`
  gives a new watcher the states it has. The key is `RemoteKeyFile`, sealed with the key of the saved passwords. `ServiceAnnouncer`
  is a Multicast DNS responder of Swirl's own for `_swirl._tcp`, and `swirl-server pair` and `devices` reach the server through
  `ControlSocket` (`<data>/remote/control.sock`), where `PairingPrompt` draws the QR code (`QRCode`) in the terminal.
- **Other programs' interfaces** (`Server/Compatibility`): `TransmissionService` and `QBittorrentService` are actors that
  take a request's head first (`open`: who may connect by `Gate`, the Host against DNS rebinding, growing waits, the rate, the
  password and the session) and only then its body (`handle`). Every call goes through `EngineAccess`, which checks the
  interface's rights and folders (RemoteKit's `FolderRule`) before the engine's dispatcher sees it; what's read comes from the
  person's `update`, `settings`, `categories` and `feeds` events. `EventTaps` sends the engine what remote control and these
  watch together, keeps their newest states, and stops them ten minutes after the last request. `Password` is scrypt with
  `$scrypt$…` hashes in the settings file, checked one at a time on a queue of its own.
- **Passkeys for the web page** (`Server/Sources/ServerWeb`, REMOTE.md "Signing in"): `WebAuthn.register` and `signIn` follow
  WebAuthn's sections 7.1 and 7.2 with readers of their own for CBOR (`CBORReader`) and JSON (`JSONReader`), which take only what
  WebAuthn uses, with limits on size and depth, and throw instead of trapping. `COSEKey` turns ES256, Ed25519 and RS256 keys into
  swift-crypto's, which checks the signatures (RSA with `CryptoExtras`); nothing in the target needs the engine.
- **The web page's server half** (`[web]`, `WebPage` in `Server/Sources/SwirlServer`, its pure parts in `ServerWeb`): HTTPS on a port
  of its own through RemoteKit's `SocketListener(web:)` and `SocketWebContext` (the owner's PEM files, or a certificate of remote
  control's key), for whom remote control's reach lets in, at most 32 connections from an address and 256 in all. `WebConnection`
  reads HTTP/1.1 with `HTTPRequestHead`'s limits (8 KB, 64 headers), bodies of one `Content-Length` up to 64 KB, ten seconds for a
  head or a body and 30 between requests; `WebRules` checks the Host, `Origin`, `Sec-Fetch-Site` and `Content-Type`, and every
  answer has `WebGuard.pageHeaders`. `WebFiles` reads the page once and makes `/files.json`. A web device is a paired device of its
  person's `RemoteServer` (`addDevice`, `system` "web", a random key); its passkeys, its password (scrypt, `WebPasswordHash`) with
  the authenticator's secret (`TOTP`), and its sessions by the SHA-256 of their cookie are in `<their data>/Web Sign-ins.json`,
  sealed with AES-256-GCM under a key from the key of the saved passwords (`WebSeal`). `WebInvitations`, `WebChallenges` and
  `WebWaits` keep invitations, challenges and growing waits. The socket (`WebSocket`, `WebSocketReader`) is a `RemoteLink`,
  `WebSocketLink`, whose facts name the web device's key, so `RemoteServer` serves it as it serves the apps. `WebPage.handler` answers
  `remote.invite`, and gives web devices `/play/` addresses relative to the page, which `WebPlay` passes through `PlayServer` for a
  session with that person's secret. RemoteControl runs for `[remote]`, `[web]` or both; the apps' TLS listener only for `[remote]`.
- **The command line** (`Server/CommandLine`): `swirl` is `SwirlCLI` (words, output, connections) and a start. On the server it
  speaks frames to `CommandLineSocket` (`<data>/control.sock`, 0660), which answers `call`, `state`, `status` and `people` for any
  person; `pair` and `devices` go to remote control's socket. Elsewhere it's a paired device, with `RemoteConnection` over
  `SocketConnector` on Linux and `TLSConnector` on the Mac. The Mac app carries it as `Contents/Helpers/swirl`
  (`Scripts/build-command-line.sh`), signed with the app, and `Version` reads the app's version from there.
- **Going back:** an engine keeps a copy of its library and settings from the version before (`Rollback`, "Earlier Versions"), which
  `swirl-server restore` puts back; packages keep versions side by side in `/opt/swirl` (`Server/install.sh`), and images keep their tags.
- The service (`Server/systemd/swirl.service`) runs as `swirl` with `ProtectSystem=strict`, no capabilities, `NoNewPrivileges`,
  `Type=notify` and the watchdog (`SystemNotify`). The image (`Server/Dockerfile`) is built in Swift's image on Ubuntu 22.04, so the
  package needs glibc 2.35, and runs on Ubuntu 24.04 as user 10001 with libcurl, libxml2 and FFmpeg from the system, which only
  starts through Swirl's guard (`tools/ffmpeg`), as QuickJS (`tools/js/qjs`) and yt-dlp (`tools/ytdlp`) do.

### The web page (`Server/Web`)

The page that the server offers browsers, in plain HTML, CSS and JavaScript modules: no framework, no build step, nothing
from other addresses, and nothing that a strict policy refuses (no inline scripts or styles, no `eval`, Trusted Types for every
place that could turn text into code). Its contract with the server, from files and sign-in to the socket and the headers, is
"The web page" in [REMOTE.md](REMOTE.md#the-web-page).

- **The language is the bridge's.** `js/connection.js` speaks REMOTE.md's messages over a WebSocket, one JSON object in each text
  message: `hello` and `welcome`, calls with ids that only go up, a `once` key for every call that changes something (sent again
  on the next connection for nine minutes, so a lost connection never does anything twice), `watch`, `state`, `change`, `resync`,
  pings, and connecting again after 1, 2, 4 … 60 seconds. Calls and arguments are those of the Android bridge (MOBILE.md), and
  the methods the welcome lists decide what each screen offers.
- **States.** `js/patch.js` applies merge patches as `MergePatch` does and turns lists by id (`@items`, `@order`) back into the
  bridge's lists, keeping what didn't change as it was, so `js/store.js` and the screens know what changed by comparing
  references. The store keeps each topic with its number, asks again for a topic whose change doesn't fit, and lays the
  person's own changes over the server's state until the server confirms them, or takes them back when it refuses.
- **The last known state** of each topic is kept in IndexedDB (`js/keep.js`) and shown at once, marked as older, until the
  server sends it again; signing out, an ended session and a removed browser delete it.
- **Screens** (`js/screens`): transfers (cards kept by id with only their changed text touched, `content-visibility` for long
  lists, sorting, filters by state, label, category and tracker, search, choosing several with the keyboard), a transfer's
  details (asked every two seconds while they're open), adding, video and audio, the cloud, feeds with the rule editor and its
  preview, and settings with the devices. Players are the browser's own, with the server converting what the browser can't play;
  a server that hands out streams (`stream.read`) is played through the service worker, which asks the page for each range.
- **Signing in** (`js/auth.js`, `js/signin.js`): WebAuthn with the server's challenges, including passkeys offered in the name
  field where the browser can, or a name, a password and a TOTP code; invitations set either up, with the authenticator's QR code
  drawn by the page itself (`js/qr.js`).
- **Installable:** `manifest.webmanifest` with the app's own icons, a share target and handlers for `magnet:` links and torrent
  files; `sw.js` keeps only the page's own files from `/files.json`, each checked by its SHA-256, and never an answer.
- **Words:** `Scripts/web-strings.py` makes `i18n/<language>.json` from the apps' catalogs for every key the page names; the
  page's own words are in `App/Localizable.xcstrings` with a comment that they're the web page's.
- **Look:** the colours, spacing and rows of the apps (MOBILE.md, "Look"), light and dark, more contrast, forced colours and
  reduced motion; at least 44 points for everything that's touched, visible focus, and names and live regions for screen readers.
- **Tests:** `Server/Web/tests` with Node's own test runner (`node --test Server/Web/tests`), for merge patches, the connection,
  the store, the words, WebAuthn's forms and QR codes, a move of files that's said until the server's batch ends, the route's
  emergency said once, and a preview of moving in that changes nothing on the server.

## Interface

- **Window** — native unified toolbar over a neutral canvas (near-black / soft grey, pure black/white
  with Increase Contrast). Floating Liquid Glass panels: the sidebar (source list) and the
  inspector, both reaching the top edge; toolbar controls align with the panels. A floating glass
  overview capsule; a contextual action capsule morphs out of it on selection.
- **Transfers** — a native `Table` with sortable, customizable columns, context menus, keyboard
  shortcuts, drag and drop, paste and multi-selection.
- **Inspector** — General (also its category, limits and seeding goals), Files (hierarchy, per-file priority, rename, play), Peers, Trackers,
  Pieces (availability map) and Activity (speed chart, events).
- **Colours** — the system accent colour (selection, downloads), system green (uploads/seeding),
  purple (checking) and red (errors); no custom accent overrides the person's setting.
- **Help** — a window opened from the Help menu, the sidebar's ? button, Settings › General or the menu
  bar icon's menu.
- **Where downloads go** — the downloads folder, or a question each time (Settings › Downloads). RSS
  rules and Shortcuts never ask.
- **Colours in Light Mode** — a soft grey canvas with white panels and cards (`Palette.swift`). Glass
  follows the tint chosen in System Settings in both modes.
- **Downloads** (`App/Views/Media`) — a link bar for one or more links, and below it videos, songs and files in one list, the newest
  first, filtered by kind (`DownloadEntry`). What the links are is found out first (`LinkDraft`, shared with iOS): magnet links are
  torrents, a page of a well-known video site goes to yt-dlp at once (`LinkFacts.videoSite`), and otherwise `WebDownloadStore.inspect`
  asks the first link's server. `LinkKindBar` shows the answer and what else they can be taken as. Video and audio are looked up a few
  at a time with format and quality choices, as before; files get `WebLinkCard` (name, mirrors, checksum, sign-in, place, category,
  or the preview of a list or series), a page its files by kind, torrents a button that adds them. `WebDownloadRow` is a file's row,
  with the quarantine mark macOS checks, and `WebDownloadDetails` its connections, mirrors, check and the server's validators
  (`DownloadSourceStatus.validator`), with its own speed limit in `WebDownloadLimitSection` (iOS has one of the same name, and both
  keep what was asked for in `WebLimitDraft` until the download shows it). Links that are found to be video or audio elsewhere come
  through `TorrentStore.mediaDraft`
  unchanged; links to look at first, such as from the sheet for magnet links, through `downloadLinks`. A page whose files wait to be
  chosen (`pageOffer`) brings the window to Downloads wherever it was opened (`showsPageOffers`).
- **Settings** — a window with the same glass sidebar as the main one, in five groups: App
  (General, Appearance, Notifications, Widgets), Transfers (Downloads, Queue, Bandwidth), Network
  (Connection, Privacy, Advanced), About (Open Source) and Legal (Terms, Privacy Policy). It shares its state with the main window, so
  changes show in both. `WindowGrouping` attaches Settings, Help and Software Update to the main window:
  Mission Control shows them as one, and the front one keeps the focus until it closes.
- **Updates** — Sparkle checks GitHub Releases, verifies and installs. What people see of it is Swirl's own:
  `UpdateController` is Sparkle's user driver, so a newer version, its download, and the question whether to
  install it appear in one place each time: above the storage bar in the sidebar, in Settings › General, in the
  menus and in `UpdateWindow`. Sparkle's own silent downloads stay off, because nothing can be shown of
  them. "Automatically download updates" does the same as pressing Update, without being asked. See RELEASE.md.
  Which release is newer is decided by `SwirlRelease` in the engine (`TorrentEngine/Updates`), which the iPhone app uses too, as
  `AppRelease`: only a higher build, never the same or a lower one, whatever the version says, and a release without a build is left
  out. Sparkle checks each download against Swirl's key before it unpacks it, takes no installer packages, and refuses a lower build.
- **Language** — follows the system language, or the one chosen for Swirl in System Settings ›
  General › Language & Region. String Catalogs hold English, German, Spanish, French, Hindi, Italian,
  Japanese, Korean, Brazilian Portuguese, Russian and Simplified Chinese; other languages show
  English. Engine messages live in the app's catalog too, marked as manually managed, because Xcode
  doesn't extract them from the package.
- **First launch** — a permissions screen (notifications, download folder, local network, default
  app, open at login, menu bar), revisitable from Settings › General.

## Video and audio downloads

The app is sandboxed, which rules out running tools like yt-dlp and FFmpeg freely, so an XPC service
without a sandbox runs them. macOS starts it with the first lookup, and it quits 15 seconds after the
last one finishes, so it uses no memory otherwise.

- **Tools** — `Scripts/fetch-media-tools.sh` prepares pinned, checksummed versions in
  `Vendor/MediaTools`. `Scripts/build-ffmpeg.sh` builds FFmpeg from source with the formats that sites and
  people's files really use, and only the encoders the app offers. `Scripts/media-tools/shrink.py`
  repacks yt-dlp's Python modules. Together they take 53 MB instead of 113.
  `Scripts/embed-media-tools.sh` (a build phase) puts them inside the service.
  Sites change often, so when a download fails in a way a newer yt-dlp might fix, `MediaTools` fetches
  the latest release and tries once more. It has to match the release's list of checksums, and that list has to be
  signed with yt-dlp's key, which is part of the app (`ReleaseSignature`).
- **FFmpeg's own sandbox** — it takes apart files from anyone, so on a Mac it's only started through `js/ffmpeg`,
  with the rights in `js/ffmpeg.sb`: the one folder of a download and Swirl's relay, or the one local address of a
  film that's played, or nothing but the pipes it's handed. iOS doesn't let apps start other programs, so there
  it runs inside the app, and leaving out rare formats is what protects it. On Android, `Scripts/mobile-tools/sandbox.c`
  stands in for FFmpeg and has the real one run in a process that Android isolates, one for each job: it gets the files on
  its command line and the pipes as descriptors, and connections only to the relay (Docs/MOBILE.md, "FFmpeg in its own process").
  yt-dlp runs in such a process too, and `Scripts/mobile-tools/ytdlp-sandbox.c` does for it what it may: files in its run's
  folders, connections to the relay, and FFmpeg and QuickJS (Docs/MOBILE.md, "yt-dlp in its own process").
  On Swirl Server, `tools/ffmpeg` is Swirl's guard (`Packages/TorrentKit/Linux/CLinux/ToolGuard.c`, a C program that
  `Server/package.sh` builds), which yt-dlp gets as `--ffmpeg-location` and the server's conversions use too. It reads FFmpeg's
  command line the way FFmpeg does: inputs from the web only as http and https, each through the relay with a
  `-protocol_whitelist` for what it leads to, this device only as the one address it's given in `SWIRL_ADDRESS` (the exact name
  `localhost` or a loopback number, never `*.localhost`), files only in `SWIRL_FOLDER`, and every other protocol, network output,
  option that writes elsewhere or listens, and filter that opens addresses is refused. Then it starts the system's FFmpeg with no
  new privileges, resource limits, a network namespace for runs without network where user namespaces are allowed, Landlock
  (files from ABI 1, TCP to the one port from ABI 4), and a seccomp filter (no UDP, raw, packet, netlink or Unix sockets, no
  io_uring, namespaces or tracing). `MediaRunner.environment(_:)` gives it the same variables as the Mac's sandbox, and yt-dlp
  passes them on; `ToolGuardTests` tries its decisions, and `--swirl-isolation` says what the kernel allowed, which the server logs.
  yt-dlp starts through the same guard, as `tools/ytdlp` (`MediaTools.safeYTDLP`), with a policy of its own from
  `MediaRunner.ytdlpEnvironment`: a folder of the run's own (`Media/Scratch`), the download's, the cache and one lookup, TCP only to
  the relay, and limits on processor time and processes (`YTDLPGuardTests`).
- **The way out** — yt-dlp and FFmpeg can't be told the route, so they always go through the relay, which applies the way
  of `.mediaTools` to each connection and looks names up that way (`MediaWay`; see NetworkRoute). yt-dlp gets its proxy
  variables and hands them on to FFmpeg, which takes them for HTTP, HTTPS, HLS and DASH, and on a Mac its sandbox lets it
  reach the relay and nothing else, not even the name service. Inside
  the app on iOS, nothing may change the environment, so yt-dlp gets `--proxy`, and `Scripts/mobile-tools/inside.py` gives
  FFmpeg the relay as `-http_proxy` for each input from the web and refuses inputs that the relay can't carry. The Mac's
  service has no route of its own: the app makes the way and hands it over with each job, and newer versions of yt-dlp load
  through a relay of the service's that only knows the app's (`ReleaseLoader`). While the way isn't there, nothing starts
  (`MediaError.route`), and a download that waits for it goes on by itself.
- **YouTube** needs a JavaScript engine. `js/qjs` runs macOS's own, about ten times faster than
  QuickJS, which is the fallback. Those scripts can open only themselves and the tools' own folder, and reach no network and
  no other program (`js/script.sb`). yt-dlp itself runs in the service, outside any sandbox, with the rights of whoever uses
  the Mac. On Swirl Server, `js/qjs` is the same guard, which runs quickjs-ng's own build (`tools/quickjs`, pinned by version and
  SHA-256 in `Server/tools.sh`) without any network, with only its script to read.
- **Lookups** are saved for an hour, so a download starts without asking the site again.
- **Files** are finished in the service's folder and handed over as an open file. The app saves them
  with its own access, cloning instead of copying on the same disk, so the service never needs access
  to people's folders.
- **Playing early** is possible once a tenth of the file is there (`MediaStore.enough`). What has already
  arrived is played from this device (`PartialMedia`, `GrowingFile`), if picture and sound come in one file
  that says first where everything is. Otherwise the site's own stream is used (HLS, or a file with picture
  and sound) while the download continues separately. Without either, it can be played once it's done.

## Web downloads in the apps

`App/Model/WebDownloadStore.swift` is the third kind of transfer, the same on every device (the Android bridge reads it as JSON).
It owns a `DownloadEngine` in `Web Downloads/Engine` of the library and hands it what the app has:

- **What it shares with torrents** — `TorrentSession.webDownloadBandwidth` counts every byte against the session's global limit,
  so the normal and the alternative limits hold for everything together, and `webDownloadMemory` keeps what's on its way in the
  memory budget as `MemoryUse.webDownloads` (`TorrentSession+WebDownloads.swift`). The route is `RoutedDownloadNetwork`.
- **The queue** — as many run at once as the queue lets downloads run (`maxActiveDownloads`). While the queue's conditions or a
  time plan hold back every transfer (`SessionStatistics.waiting`), `DownloadHolding` pauses them and they say why, also across
  launches (`WebDownloadNote.isHeld`), and they go on afterwards. What they receive is handed to `noteOtherTraffic`, which counts
  it while the device uses mobile data; what a service loads itself isn't.
- **Categories** — the person's choice, or the rules with the file's name, server, size and kind (`TransferFacts`): its place, its
  speed limit and whether it starts paused. Once it's done: unpacking with `Unpacker`, a copy to the cloud through `CloudUploads`,
  a notification, and a Shortcut or Android's broadcast. What they did is kept in the note.
- **Sign-ins** — `WebSignIns` keeps names, passwords, cookies and headers by download in `Web Downloads/Sign-ins.vault`, a
  `SecretFile`; the saved requests have none (`DownloadPlanner`). A link that's replaced (`WebDownloadStore.replaceLink`) keeps its
  sign-in only on the same site; a name and password written into the new address take the old one's place.
- **The cloud** — `CloudDownloadPlaces` (`WebDownloadStore+Places.swift`) is the stream destination: a file goes to a free name in
  the folder while it arrives, and continues there after an interruption from the writer's checkpoint. A service whose drive is
  `CloudAddressFetching` loads the address itself: Azure copies the file in blocks with "Put Block From URL", a few at once, and
  makes them the file with "Put Block List" only where nothing has the name (`AzureDrive+Fetch.swift`). The cards for links offer it
  as "Let the service fetch it" where the place is such a connection (`CloudStore.fetchingService`, `ServiceFetchToggle`), and the
  store lets only such a destination fetch, whatever was asked. One that encrypts its files gets the bytes, since the service would
  keep what it loaded unencrypted, and the cards don't offer it there, also for a paired server's connection, of which the mirror
  keeps only that it encrypts, never a password (`CloudAccount.isEncryptedOnServer`, Android's `ServiceFetchRow`). `CloudDownloadSource`
  lets `sftp://` and `ftp://` addresses load through a saved connection to that server.
- **What's what** — `TorrentStore.open` and `paste` hand web, FTP and SFTP links to `WebDownloadStore.open`, which asks
  `LinkInspector` and gives the link to the torrents, the media downloader or itself. A page that isn't a video page becomes a
  `PageOffer` with the files it links to, to be chosen by kind (`WebDownloadStore+Pages.swift`), where a screen shows offers
  (`showsPageOffers`); otherwise, or when it links to no files, the media downloader looks at it. Mirrors can be added later.
- **Folders and names** — a download into a folder on this device is loaded into its category's folder for unfinished downloads,
  or the general one, and moves once it's done, without replacing anything; a category's naming pattern (`NamePattern`) names it and
  makes its folders (`WebDownloadStore+Changes.swift`). A move that an ended app left undone is finished at the next start.
- **Backups** — the `web.1` part of a backup has every download's request, note and state, and `secrets.web.1` their sign-ins, only
  with a password (`WebDownloadStore+Backup.swift`). Restoring brings back the ones that aren't there: unfinished ones wait paused,
  finished ones come back with their file where it's still found, in the folders and connections of this device.
- **From the browser** — the Share menu's and Safari's extensions leave links in the shared folder (`SharedInbox`): a shared link as
  `.link`, which goes where `paste` sends it, and Safari's "Download with Swirl" as `.download` with the page it was on, which
  `WebDownloadStore.open(shared:page:)` hands to `open` with the page as referrer. The extension's script (`Safari Web Extension/`,
  manifest version 3, permissions `contextMenus`, `nativeMessaging` and `activeTab` only, which gives it the open page's address
  only when the person uses its button or menu) sends the address to `SafariWebExtensionHandler`,
  which checks it; it reads no cookies and nothing else of the page. iOS has no menus for links in Safari, so there it's the button.
- **iOS in the background** — `BackgroundDownloads` (`iOS/App/Integration`) lends what's missing to a background `URLSession` as
  Swirl leaves the screen, while it's still in front, since iOS starts later requests at its own discretion. It keeps a record of the
  parts (`Download Parts/Parts.json`), moves each finished file out of the system's hands at once, and offers it to the download,
  also when iOS starts Swirl in the background for it (`handleEventsForBackgroundURLSession`); while the device is locked it waits.
  Back in front, parts iOS hasn't begun, or hasn't moved on for two minutes, come back to Swirl's connections; the ones it's loading
  go on, so nothing is loaded twice. Only while the route for web downloads is direct, since iOS goes by itself past Swirl's relay;
  when it isn't, the parts come back and `systemNotice` says why downloads wait. Mobile data only while the conditions allow it
  without a limit. A forced quit makes iOS cancel the parts, and the next launch gives them back (`tidy`). Apple's resume data isn't
  used: it doesn't say how a request for a stretch goes on, so a part that broke off is loaded by Swirl instead.
- **Telling the person** — completion and failure go through each app's notifier like video and audio, `WorkMonitor` counts
  running ones as `.web`, and finished ones while they're put in their folder and unpacked (`finishing`), so that the Mac stays awake
  and "When everything is done" waits, and Pause All, Resume All, the Dock and the Live Activity include them. The
  Mac's wiring is `App/Integration/WebDownloads.swift`, the iPhone's `iOS/App/Integration/WebDownloads.swift`.

## System integration

| Feature | Implementation |
| --- | --- |
| Dock | `NSDockTile` content view only while transferring: the system-rendered icon for the current icon style, dimmed and filling with its own colours from bottom to top. `ActiveTransfers` combines every download by size, or every upload toward its seeding goal (or a ratio of 1) when nothing is downloading. Idle → native icon. |
| Menu bar | `NSStatusItem` showing only the arrow from the app icon: click for a SwiftUI popover, right-click for a command menu. Optional. |
| Notifications | `UNUserNotificationCenter` with a Show in Finder action; provisional first, optional sound. |
| Widgets | WidgetKit small/medium/large with interactive pause/resume and an alternative-speeds toggle, and small ones for the speeds and the time remaining (`Shared/MoreWidgets.swift`, the iPhone's too), each for what Swirl shows, this Mac or a paired server (`AppIntentConfiguration`). |
| Control Center | `ControlWidgetToggle` (alternative speeds) and `ControlWidgetButton` (pause all, resume all), macOS 26+, each for the same choice (`AppIntentControlConfiguration`), and one that adds the copied link (`AddFromClipboardIntent`). |
| App Intents | Status, pause/resume all, toggle speeds, add magnet link, pause/resume a transfer entity. |
| Floating panel | A floating mini transfers window (`.windowLevel(.floating)`). |
| Watched folders | `FolderWatcher` (`App/Integration/System`): one FSEvents stream for every open folder, with file events and the folder itself, so a look follows any change after 0.4 seconds; a folder that moved or was renamed is opened again from its security-scoped bookmark. Network drives only report this Mac's changes, so they, and folders without events, are looked into every 30 seconds, and every folder every five minutes; after waking and when a drive is connected, all of them. The looks themselves are `WatchedFolderStore`'s and the engine's. |
| Live Activity | A pill in the menu bar while something moves (`App/Integration/LiveActivity`): a ring and the percentage. With the pointer over it the arrow falls through the ring and the time left shows; a click opens a card, and the pill shows an arrow that closes it. Both are dark glass, also in Light Mode. Swirl draws it itself, because activities of ActivityKit can't tell when the pointer is over them, keep still, and only start while the app is in front. |
| Sleep | `SleepPrevention` (`App/Integration/System`) holds one IOKit assertion against idle sleep (`PreventUserIdleSystemSleep`, so the display can still turn off) while `WorkMonitor` (`App/Model`) says something really moves: torrents by `TransferWork`, which counts one for two minutes after its last data or after it started (fifteen on its way to a cloud), checks also while a transfer seeds, and what the engine does with files besides (`SessionUpdate.work`: moves, also between drives, unpacking and batches, which each note their start and end in `BusyWork` and say about once a minute that they go on, so a long copy counts and an engine that stopped answering doesn't for ever), what happens after a transfer finished while the engine does it, video and audio, web downloads also while a finished one is put in its folder and unpacked, files on their way to the cloud (not while the conditions hold every upload back), folders kept in step (`CloudSync.syncing`), and more kinds through `watch`. A kind counts once, and a step that hands work on, such as a copy to the cloud after finishing, counts with the uploads. Also while seeding or never, if chosen, and on battery only above the chosen level (`PowerSupply`, from IOPowerSources and its notifications). The decision is `KeepAwake.holds`, which the tests reach. "When everything is done" (`WhenDone`) reads the same `WorkMonitor`: `WorkState.isDone` also waits for what's left without moving (`waiting`: queued, stalled or held back), and not for seeding. The assertion is named and explained for `pmset -g assertions`, goes at once with pausing, errors and quitting, and runs out after ten minutes unless it's renewed, so a Swirl that hangs can't keep it. After `NSWorkspace.didWakeNotification`, `TorrentSession.deviceWoke()` goes the way of a network that came back: every known peer is tried again, and trackers and the DHT are asked again. Closing the lid or choosing Sleep can't be prevented, and the settings say so. |
| Background | "Keep working in the background" (General page, off by default): once the app has quit, Swirl goes on without windows from login to logout. A launchd agent (`Background/app.bitrig.swirl.background.plist`, copied to `Contents/Library/LaunchAgents`) that `SMAppService.agent(plistName:)` registers, with `RunAtLoad` and `KeepAlive`, so System Settings › General › Login Items & Extensions lists it and can switch it off. Its program is Swirl's own, `Contents/MacOS/Swirl --background`: a helper would have a sandbox container, settings, keychain items and folder bookmarks of its own, and on the Mac Swirl has no App Group to share them. `SwirlLauncher` (`App/Integration/Background`) decides at the start. The background part (`BackgroundAgent`) never makes an `NSApplication`, so it has no Dock icon, menu bar item or windows, and Launch Services doesn't take it for a running Swirl. Both run the same `SwirlHost`: the engine, every store, notifications, widget snapshots, keeping awake and the command queue; the app adds the Dock, the menu bar, the Live Activity and updates. They never use the library at once: `LibraryHandOver` (`TorrentEngine/Storage/LibraryLock.swift`) keeps two `flock`s in the library's folder, `Library.lock` for whoever runs the engine and `App.lock` for an open app. An app takes `App.lock`, asks with the Darwin notification `app.bitrig.swirl.background.handOver`, and waits before SwiftUI starts, with a small window (`HandOverPanel`) while the background part saves, lets go and ends; one that doesn't answer within 20 seconds gets SIGTERM, then SIGKILL. The background part only waits while `App.lock` is held and learns of an open app from it, so a request it missed changes nothing; launchd starts it again, and it takes over once the app has quit. The system lets go of the locks of a holder that crashed. Notifications and widgets that ask for a window open the app, which finds the request in the command queue. After an update, the old program ends and launchd starts the new one. Remote control's server is a `HostedService` (`RemoteControl`), so that whichever of the two holds the library answers paired devices; pairing only opens in the app. |

The first launch of a new install opens with a film over the whole screen (`App/Views/Intro`), on every system. A gold arrow hangs there until it's
thrown down, by a finger, two fingers on the trackpad, a click or a key, or falls by itself after a while. `ArrowThrow` moves it by one
simulation of weight and springs, so it never jumps, at any frame rate. The film is drawn with `Canvas` for any moment in time, waits until
the app has finished opening behind it, and then shrinks into the main window. There are dozens of arrows as large as the screen in some pictures, so only what
can be seen of each is painted (`rim`). Someone who reduces motion sees its last frame. To look at it again: `open -a Swirl --args -playIntro YES`.

Widgets and controls never run the engine. They read a small JSON snapshot in a folder that both
have an entitlement for (`SharedFolder`) and send commands through a file-locked queue plus a Darwin notification that wakes the
app.

Widgets, controls and Shortcuts can also be about a paired server (Docs/REMOTE.md). Each one's configuration
(`TransfersSourceIntent`, `ControlSourceIntent`) names what Swirl shows, this Mac or a server. The extension never holds the Mac's
key: the app (`ServerWidgets`, `App/Model/ServerWidgets.swift`) writes the servers with names and rights only
(`SharedServers`), and each server's summary, current for the shown one and otherwise marked with when it was known. An order for a
server goes through its own queue (`ServerOrders`), which only the app takes, not the background part: the app is the device of its
servers. The Live Activity follows the shown server while the app's connection is current, and the Share menu hands torrents to the
app with the server chosen for them (`SharedInbox.Parcel`).

## Performance notes
- Quitting hides the windows at once, waits for every save, and gives trackers at most 0.3 seconds.
- No timers while idle: the session loop, Dock tile and menu bar only change on events.
- The Dock tile redraws in half-percent steps; widgets reload on meaningful changes, and
  carry on by themselves in between (`WidgetPace`, `SharedTransferState.timeline`).
- Bounded resources: connection budget, per-torrent peers, request queues, file descriptors,
  message sizes, DHT tables and stored peers.
- Measured in fixed scenarios, in processes of their own and from outside, with an alarm for anything that gets slower or
  larger (`Packages/TorrentKit/Benchmarks`, [PERFORMANCE.md](PERFORMANCE.md)).

## Cloud storage
`CloudStorage` in the package has a driver for each service (`CloudDrive`); the app adds the interface.

- **Services** — S3's protocol covers Amazon S3, Backblaze B2, Cloudflare R2 and Google Cloud Storage.
  Azure uses its own API with the account's key. All of these take keys that the person pastes, and so do the servers (SFTP, FTP,
  WebDAV, SMB, with an address and a password); no service needs an app registration of whoever builds Swirl. Box, OneDrive,
  Google Drive and Dropbox, which did, are gone (see **Connections to services that are gone** below). On a Mac, FTP uses macOS's
  libcurl, and SFTP macOS's `ssh`, which gets passwords through a pipe and keys through an agent of its
  own. Phones use Swirl's own SSH client (`SecureShell`). FTP is libcurl on all three (`CCurl/ccurl.c`): macOS's, the Swift SDK's on Android, and on iOS one with OpenSSL from `Scripts/build-curl.sh`, linked as `Vendor/Curl/Curl.xcframework`. FTPS speaks TLS 1.3 where the TLS library continues the command connection's session on each data connection, as servers want (`ccurl_resumes_tls13`: OpenSSL and BoringSSL), and 1.2 otherwise; a server that refuses a TLS 1.3 session for data (425 or 522) gets 1.2 from then on (`FTPServer.onlyTLS12`). Names go in UTF-8 (`OPTS UTF8 ON` once on each connection), listings and answers stop at 32 MB, and a plain connection asks before it first sends a password (`asksBeforePlainFTP`). Before anything is sent to a new SFTP server, the person confirms its key's fingerprint (`ServerKey`).
- **Encryption before uploading** (`CloudStorage/Crypt`) — `makeDrive` wraps the service's drive in a `CryptDrive` when the
  account has `encryption` (`CloudEncryption`: the passwords, the name mode, folder names, the name encoding and the folder at
  the service, all only in the vault). It's rclone's crypt format, written after its documentation, with no code of rclone's:
  scrypt (N = 16384, r = 8, p = 1, `Scrypt.swift` with PBKDF2-HMAC-SHA256) makes 80 bytes from the password and the second
  password as salt, or rclone's own salt: the data key, the name key and the name tweak. A file is "RCLONE\0\0", a random
  24-byte nonce, and chunks of 64 KiB, each NaCl's secretbox (`SecretBox.swift`: XSalsa20 and Poly1305 by hand, `Salsa20.swift`,
  `Poly1305.swift`) under the nonce plus its number; only the last chunk is shorter, an empty file is only its header, and the
  sizes map exactly both ways (`CryptCipher.encryptedSize`, `decryptedSize`). Names are encrypted one part of the path at a
  time with EME (`WideBlock.swift`, Halevi and Rogaway's wide-block mode, AES-256 by CommonCrypto's ECB on Apple's systems and
  swift-crypto's `AES.permute` on Android) after PKCS#7, in lowercase base32hex or URL-safe base64 without padding; "obfuscate"
  is rclone's rotation, "off" adds ".bin", and a version suffix of the last part stays readable as rclone keeps it. Listing
  decrypts each name and leaves out, with a note in the log (`hiddenCount(in:)`), what doesn't decrypt or isn't a name that works
  everywhere, and each app's browser says how many it left out ("Items that couldn't be decrypted", `hidden` of `cloud.list` on
  Android); the list of unfinished uploads shows their decrypted names (`UnfinishedUpload.shownPath`) while removing them uses
  the service's; a name that decrypts but isn't the one it would be given now, such as a file on its way as ".part", is
  remembered with its place at the service. Reading a range fetches only the chunks that hold it, the header once per file,
  and a chunk that doesn't open is `CloudError.damaged`. `CryptWriter` encrypts while it sends, through the service's own
  writer, whose checks compare what was sent, which is what's encrypted; a checkpoint keeps that writer's checkpoint with the
  nonce, and continuing encrypts the chunk it stopped in again and leaves out what had arrived. A name that the service gave
  the file at the end, which wouldn't decrypt, becomes the encrypted form of a free one. `validate()` first runs `checkKeys()`,
  which opens a file's first chunk, so a mistyped password is `CryptError.wrongPassword` before anything is saved. Links aren't
  offered, and search walks through the folders.
- **SSH** (`CloudStorage/SecureShell`, RFC 4251–4254) — what Swirl's own client offers, best first, is in `SSHAlgorithms`, with
  nothing outdated: no SHA-1, CBC, 3DES, RC4, Blowfish, DSA, short MAC tags or compression, and RSA only with SHA-2 and 2048
  bits or more.
  - Key exchange: `mlkem768x25519-sha256` (ML-KEM-768 next to X25519, safe against quantum computers while either holds),
    `curve25519-sha256` and its older name `@libssh.org` (RFC 8731), and `ecdh-sha2-nistp256/384/521` (RFC 5656) for servers
    that may only use NIST curves, each with its own hash. sntrup761x25519 isn't offered: ML-KEM is the standardized method
    (FIPS 203) and the system has it. Finite-field Diffie-Hellman isn't either: the system has no arithmetic for its numbers.
  - Host keys: `ssh-ed25519` (RFC 8709), `ecdsa-sha2-nistp256/384/521`, `rsa-sha2-512` and `rsa-sha2-256` (RFC 8332). Keys and
    signatures are read exactly, with nothing after them, and the curve in an ECDSA key has to be its kind's.
  - Encryption: `aes256-gcm@openssh.com` and `aes128-gcm@openssh.com` (RFC 5647's framing), then `chacha20-poly1305@openssh.com`
    with Swirl's own ChaCha20 and Poly1305 (`ChaChaPoly.swift`, since CryptoKit only has RFC 8439's AEAD), then `aes256-ctr`
    and `aes128-ctr` with `hmac-sha2-256/512-etm@openssh.com` or, for servers such as older Dropbear, `hmac-sha2-256/512` over
    the plaintext. Where the server isn't strict (below), ChaCha20-Poly1305 moves after AES-CTR. Compression: `none`.
  - The client waits up to 3 seconds for the server's offer, which servers send at once, so that its own can fit it. Strict key
    exchange (`kex-strict-c-v00@openssh.com`, OpenSSH's answer to Terrapin) numbers packets from zero after every new key and
    ends the connection on anything that isn't part of the first exchange, also before the server's offer. `ext-info-c` is
    offered once, and `server-sig-algs` decides which RSA signatures are tried for signing in.
  - New keys after 1 GB either way, an hour, or 2^28 packets (`SecureShell.Limits`); a server's rekeying is answered at any
    time, and what's sent meanwhile waits. The server's key may not change in a later exchange.
  - Limits: packets up to 256 KB, data within the window the client gave and in pieces of 32 KB, at most 64 extensions,
    128 names in a list and 32 announced keys. A MAC, tag or Poly1305 that doesn't match, or a signature over the exchange
    that doesn't, is `CloudError.tampered`.
  - Server keys: `CloudAccount.hostKey` holds lines of OpenSSH's known_hosts, one for each key (`KnownKeys`). A server whose
    key isn't one of them is `unknownServer`, or `serverKeyChanged` if it has others saved, before anything about the person is
    sent. The trust step takes the fingerprint shown, or one the person types: OpenSSH's form, hexadecimal SHA-256 or MD5, or a
    line of `ssh-keygen -l`; if it's another of the server's keys, each kind is looked at in a connection of its own, and
    `wrongFingerprint` says that none matched (`CloudAccount.confirmedServerKey`). After signing in, OpenSSH announces all its
    keys (`hostkeys-00@openssh.com`): new ones are kept once the server signed them with the connection's identifier
    (`hostkeys-prove-00@openssh.com`, RSA only with SHA-2), ones it no longer has are forgotten, and `LearnedServerKeys` hands
    them to `CloudStore`, which saves them while the connection still has the keys it started with. A Mac's `ssh` gets the same
    rules: `StrictHostKeyChecking=yes` with the saved lines only, `UpdateHostKeys=yes`, no SHA-1, `umac-64`, DSA or CBC
    (`SSHSession.algorithms`), and `RekeyLimit=1G 1h`; when it says the key changed, `CloudAccount.explaining` looks up the new
    key so the form can show it.
  - Host certificates (OpenSSH's PROTOCOL.certkeys, `SSHCertificate.swift`): `SSHOptions.authorities` holds authorities the
    person trusts, as `@cert-authority` lines of known_hosts with their name patterns (`HostPatterns`: `*`, `?`, `!`, `[host]:port`)
    or as bare keys for the connection's own server. Where one vouches for the server, the `*-cert-v01@openssh.com` algorithms are
    offered first, and the certificate's key has to sign the exchange as itself. It's taken only as a host certificate of a
    trusted authority, signed with a kind Swirl checks (never SHA-1), valid now, with the server's name among its principals
    (one without principals isn't taken, unlike OpenSSH), and with no critical options, as none are defined for servers. A
    certificate for a saved key counts as that key; anything else is `untrustedHostCertificate` before anything is sent. With an
    authority, the trust step (`CloudAccount.confirmingServers`, `SecureShell.certify`) saves no key, and a Mac's `ssh` gets the
    same as `@cert-authority` lines.
  - Signing in (`SSHSignIn.swift`, RFC 4252, 4256): keys first, certificates before their bare keys, then the password, then the
    server's questions (keyboard-interactive), for as long as the server wants more: partial success, as `AuthenticationMethods
    publickey,keyboard-interactive` asks, goes on with the methods still allowed, at most 32 tries. A user certificate (`UserCertificate`)
    is sent with the cert algorithm and signed by its key with the plain one; one that's for neither key is `invalidCertificate`, and
    one that isn't valid now is left out and becomes `certificateExpired` if nothing else works. A server's questions go to the
    person (`ShellQuestions`): at most 10 prompts a round and 16 rounds, their text cleaned of control and direction marks and cut
    to length, three minutes to answer while the 40 seconds for opening stop (`OpeningLimit`). One hidden prompt that asks for the
    password in one of 18 languages' words gets the saved one, once; without an app that shows questions, such as in the background,
    hidden prompts get it once, as before. `questionUnanswered`, `passwordExpired` (SSH_MSG_USERAUTH_PASSWD_CHANGEREQ) and
    `invalidCredentials` say how it ended.
  - Keys in secure hardware (`DeviceKey`, ecdsa-sha2-nistp256): the Secure Enclave's, made with the access control the person
    chooses (`none` also signs after the first unlock, for the background; `presence`; `biometry`, only the current set), kept as
    its encrypted form that only this device opens; Android's Keystore's, in StrongBox where there is one, made and used by Kotlin
    (`DeviceKeys.kt`) and asked through the bridge (`DeviceKeySigner`, `ssh.sign`). The server is asked whether it takes the key
    before anything signs, so nobody is asked for nothing, and each signature is checked against the public key before it's sent.
    Another device's key is `deviceKeyMissing`, one nobody confirmed `deviceKeyLocked`.
  - A server in between (`SSHOptions.jumpHost`, like ProxyJump): `SecureShell` opens a `direct-tcpip` channel there
    (`Purpose.forward`) and runs the server's own connection through it (`ForwardedLink`, `SSHLink`), end to end. Each server's key
    is checked against its own list, the one in between first, and a refusal names both (`jumpRefused`). The trust step says yes
    to one after the other, and remembers the first yes for 15 minutes while the second waits (`ServerKeyConsent`). There's one
    server in between at most, and the route goes to it.
  - A Mac's `ssh` (`SSHHop.swift`): each server gets its own known_hosts, agent, password and questions. Imported keys go to the
    system's `ssh-agent` through `ssh-add` as before, with `CertificateFile` for a certificate; a Secure Enclave key goes to Swirl's
    own agent (`SSHAgent`), on a socket in the private folder, which answers only this user's processes, at most 256 KB a message,
    and signs only requests to sign in with its keys (also `publickey-hostbound-v00@openssh.com`). `ssh-askpass.sh` hands ssh's
    question to Swirl through one named pipe and reads the answer from another (`AskPass`). The server in between is reached the
    way ProxyJump does it, `ssh -W '[%h]:%p'` as the ProxyCommand, with a settings file of its own and the relay's ticket where
    the route says so.
  - Secrets: session keys are CryptoKit's `SymmetricKey`, which clears itself, and so is an RSA private key; shared secrets,
    the exchange transcript, derived keys, decrypted private keys, bcrypt's state and messages with a password are overwritten
    once used (`SSHSecrets.swift`), and tags and check numbers are compared in constant time. Strings that the person typed
    and copies inside the system's cryptography are out of reach.
- **SMB** (`SMBDrive`, MS-SMB2) — Swirl's own client in `CloudStorage/SMB`, like `SecureShell` for SSH, on every system:
  dialects 2.0.2 to 3.1.1 (`SMBConnection.negotiate`), with 3.1.1's negotiate contexts and its SHA-512 hash of everything said
  before the keys, and `FSCTL_VALIDATE_NEGOTIATE_INFO` before 3.1.1, so the dialect can't be lowered on the way. Signing in is
  NTLMv2 inside SPNEGO (`NTLM.swift`, MS-NLMP; never LM or NTLMv1), with NTLM's MIC over its three messages, `cifs/<server>` as
  the target, and SPNEGO's MIC both ways. A guest or anonymous session is refused unless the person chose a guest share
  (`SMBSecurity.guest`), which isn't signed. Everything else is signed (HMAC-SHA256 for 2.x, AES-CMAC for 3.0, AES-GMAC,
  AES-CMAC or HMAC-SHA256 as agreed for 3.1.1), and encrypted whenever the server can (AES-128-GCM and -CCM, AES-256-GCM and
  -CCM; `SMBSealer`), which `SMBSecurity.encrypted` requires. An answer that isn't signed or encrypted as its request was ends
  the connection. CMAC and CCM are made of AES-CBC (`SMBCrypto.swift`), and MD4 and RC4 exist only for NTLM. Requests go out
  with rising message numbers as far as the server's credits allow, reads and writes of up to 1 MB with large MTU, one at a
  time on the wire and four on their way; answers come back in any order, interim ones extend the wait, and one that takes too
  long ends the connection, which the drive opens again for what only reads. Every answer is checked before use: its frame at
  most 1.1 MB, no compounds, offsets and lengths inside it, listings at most 200,000 entries. Names that Windows can't keep get
  the full-width characters that look the same (`SMBName`). Uploads create the `.part` with `FILE_CREATE`, write at offsets,
  continue from a checkpoint 4 MB early, flush, compare the size ("Size matches") and rename without replacing; copies stay on
  the server with `FSCTL_SRV_COPYCHUNK_WRITE` where it can.
- **WebDAV** (`WebDAVDrive`, RFC 4918) — one address field. Nextcloud and ownCloud are recognized by their paths
  (`remote.php/dav/files/<user>`, `remote.php/webdav`) or by `status.php` at the address, which needs no sign-in; then the user's
  identifier comes from `current-user-principal`, and the capabilities say whether there are uploads in parts (`dav.chunking`),
  their largest part and how many at once, and the bin. Everything else is WebDAV at the address as it was entered, whose top
  folder has to answer `PROPFIND` (`CloudError.notWebDAV` otherwise). Listings are `PROPFIND` with `Depth: 1`, read by `DAVXML`: its
  own XML reader without document types, so without entities of a server's own and without loading anything, UTF-8 only, at most
  32 levels deep, 64 KB of text in an element and 200,000 responses, and only responses right inside the folder, with names that
  work everywhere (`WebDAVDrive.items`). Reading is `GET` with `Range`, folders `MKCOL` one level at a time, renaming, moving and
  copying `MOVE` and `COPY` with `Overwrite: F` at the server, free space RFC 4331's quota, and search Nextcloud's `SEARCH` (RFC
  5323) or a walk through the folders. Signing in (`WebDAVSignIn`) is Basic over TLS and Digest (RFC 7616: MD5, SHA-256 and their
  `-sess` forms, `qop=auth`) where the server asks for it. Plain http is only taken for addresses in the person's own network
  (private, link-local and unique-local addresses, names without a dot or ending in `.local`, `.lan`, `.home`, `.home.arpa`,
  `.internal` or `.localdomain`), the forms warn before, and the password only goes as Basic there once the server said it takes
  nothing else. A certificate that the system doesn't trust, as a NAS has, fails the first time with `CloudError.unknownServer`
  and its SHA-256 fingerprint; once the person said yes to it, it's pinned in `CloudAccount.hostKey` (`ServerTrust`, through the
  delegate of `HTTPClient`), and another one later is `serverChanged`. Foundation on Android (and on Linux, for Swirl Server) can't be told about
  certificates, so there the requests to a server with a pinned certificate go through libcurl (`PinnedHTTP`): its certificate is fetched first
  without sending anything, and when it's the trusted one, only its key is taken (`CURLOPT_PINNEDPUBLICKEY`), on connections
  that go the route's way like FTP's (`FTPWay`, `.cloud`). One the system trusts goes through Foundation, and when that refuses
  one, libcurl tells its fingerprint.
- **The way out** — cloud traffic follows the route: the services' requests go through `RoutedURLSession(.cloud)`
  (`HTTPClient`), SFTP on phones through `NetworkRouter.connect(.sftp, …)` and SMB everywhere through `.connect(.smb, …)`, which
  bind to the VPN or let the proxy look the name up. FTP goes straight there only while `.ftp`'s way is direct; otherwise curl gets the relay as a
  SOCKS5 proxy that looks names up itself (`FTPWay`). macOS's `ssh` gets a `RelayTicket` and a ProxyCommand unless SFTP goes
  direct, and so does the look at an older server's key, where `ssh-keyscan` only runs while the way is direct. While the
  way isn't there, everything waits and nothing goes another way; a connection that went a way that changed ends, and the
  next one takes the new way. The cloud pages say why in the route's words (`CloudError.route`), and what waits for the way
  goes on by itself.
- **Keys** — connections are only ever written to disk in a `SecretFile`: ML-KEM-1024 with the private key
  in the Secure Enclave, and AES-256-GCM. On Android, a key in the Keystore encrypts the private key instead. There's no fallback to anything weaker.
  Fields that are part of signing in (`CloudField.isCredential`) are never shown again after connecting.
- **Connections to services that are gone** (`CloudStorage/RetiredService.swift`) — Box, OneDrive, Google Drive and Dropbox only let
  in apps that are registered with them, which Swirl gave up, and with them the whole sign-in through the system's window (OAuth,
  PKCE). A connection that 0.25 or a later build saved for one still decodes, so the list never fails because of it: it reads as
  `CloudProvider.retired` with `CloudAccount.retired` (`RetiredService`: the kind it was saved with, the name and the words
  that say Swirl no longer works with it). It's shown as no longer supported and can only be removed. `makeDrive` gives it a
  `RetiredDrive`, which never contacts anyone and refuses everything with `CloudError.retired(name)`, and a torrent whose
  destination is one stops with those words (`TorrentDestinationResult.unavailable`). What it saved, its keys and an earlier
  sign-in's tokens, is written again unchanged, with the kind it was saved with, until the person removes it. Notes of
  unfinished uploads at those services are left out when `UploadLedger.Saved` is read. A paired server's retired connection is
  shown the same way (`CloudAccount(retired:id:name:added:)`), and the bridge's `cloud.connect` refuses the provider "retired".
- **Managing files** — `CloudDrive` has `rename`, `move`, `copy`, `space`, `shareLink` and `search`, and `capabilities` says
  which of them a service has; the others throw `CloudError.unsupported` (`CloudManagement.swift`). None replaces anything: Swirl
  looks first (`isTaken`, which also counts names that only differ in case and uploads still on their way), and the service's own
  condition holds where it has one. S3 copies with CopyObject under `If-None-Match: *` where the service takes that (above 5 GB
  with UploadPartCopy in parts of at least 512 MB, noted in the `UploadLedger`), checks the copy's size, and moves by copying and
  then deleting; a folder is every name below it, and what was copied before a failure is deleted again. Its links are presigned
  GETs for at most a week. Azure uses Copy Blob under `If-None-Match: *`, waits while it's pending (ten minutes at most, then
  aborts it), and links with a service SAS (read only, at most 30 days). Nextcloud and
  ownCloud make public links with their sharing API (`ocs/v2.php/apps/files_sharing/api/v1/shares`, read only), with an
  `expireDate` where an end is chosen: they end links at the start of a day, so it's the day after the time is up (UTC), a link
  that's there is only used again if it ends on the same day, and a server that enforces an end (`files_sharing.public.expire_date`)
  offers no lifetime longer than its days and none without an end. SFTP renames with
  version 3's rename, which refuses a taken name, through a temporary name when only the case changes; it copies with OpenSSH's
  `copy-data` into a `.part`, and tells its space with `statvfs@openssh.com`; servers without them throw `unsupported`. FTP renames
  with RNFR and RNTO after looking. SFTP and FTP search by walking through the folders (`searchByWalking`: 500 results, 2,000
  folders or 90 seconds at most). Copies between connections, and where the service can't copy, go through the device as uploads
  (`CloudUploads+Copy.swift`): `UploadSource` reads a file here, or one in the cloud with `CloudFileReader`, 4 MB at a time with the
  next block on its way, counted in the app's memory and exactly as large as it was listed (`CloudError.changedMeanwhile`
  otherwise), and the writer at the other end compares what arrived as for any upload.
- **One-way sync** — `SyncPlanner` (pure, in CloudStorage) decides from both sides and the `SyncState` of the last run: what's
  new or missing at the destination is copied; what changed at the source replaces its copy only with `replacesChanged`, and only
  if the copy is unchanged; what changed at the destination, or was there before and differs, is left; deletions only follow with
  `mirrorsDeletions`, and only of files this sync put there. Sizes count, and times that differ by more than two seconds;
  destinations that ignore case have one file for both; hidden files and `.part` are left out. `CloudSync` (`App/Model`) keeps the
  pairs and their states in `Sync.json`, makes the previews, and runs by hand or every hour, six hours or day while
  `TorrentStore.waitReason` is nil. By hand it only replaces and deletes once the person said yes to what the preview shows; on a
  schedule, what they turned on. A replacement is uploaded next to the old file under a free name, and once it arrived whole the
  old one is deleted (to the service's bin where `capabilities` has `trash`) and the new one renamed into place. Right before a file
  at the destination is replaced or deleted, it's looked at once more: one that changed since the plan, such as on another device
  during a long run, is left for the next run (`CloudError.changedMeanwhile`). Downloads go to a
  hidden `.part` that's moved into place, never over another file; an old one goes to the Trash on the Mac and is deleted on phones,
  which have none for an app's files. After a run the destination is listed once more, so that the services' own times are noted.
- **Writing** — a `CloudWriter` takes a file while it's still being made. `PartWriter` sends parts side by
  side, tries again after errors and remembers which ones arrived. On servers that would show a file before it's
  complete, its name ends in `.part` until then.
- **Pace** — how many parts go at once is decided for each service, for all of its files together (`PartPace`): it starts with
  two and takes one more after each round of parts that made the service take more bytes per second, goes back one when that made
  it slower, and halves when the service answers 408, 429, 503 or 504 or doesn't answer in time (`HTTPClient` tells the
  `PartPace.current` of the part's task), then waits 30 seconds before it grows again. The most is 8 for S3 and Azure and 4 for
  WebDAV. Uploads from this device go several files at once (`CloudDrive.filesAtOnce`: 3 for S3 and Azure, 2 for SFTP, 1 for
  the others, 4 in all).
- **Files of unknown size** — no service has to know a file's size before it goes in parts, so a converted video goes while it's
  made, and nothing of it waits on the device.
- **Unfinished uploads** — `UploadLedger` notes every upload in parts Swirl begins at S3, Azure and Nextcloud or ownCloud (WebDAV), from its first part
  until it's put together or cancelled, encrypted in `Unfinished Uploads.vault`, and which ones a writer of this process is sending.
  `CloudDrive.unfinishedUploads()` adds what the service lists: S3's ListMultipartUploads (with ListParts for how much the oldest 100
  keep), and Azure's blobs that only exist with `include=uncommittedblobs` (with their uncommitted block list), and WebDAV's the
  folders of numbered parts under the server's uploads folder (one is gone after a day, `uploadsKept`). `remove(_:)` aborts the S3
  upload, deletes that folder at a WebDAV server, or for Azure puts an empty block list together under `If-None-Match: *` and deletes the empty blob, but only when all of the
  blocks are the upload's own, so that another upload of the same name keeps its blocks. Cancelling an Azure upload does the same.
  Those on their way now can't be removed, and those another app began are marked, as it may still be sending them.
- **Parts that the system sends** — `PartService.prepare` makes a part into a request that needs nothing more from Swirl
  (`PreparedRequest`): S3 presigned for a week (`S3Signer.presigned`, with `content-md5` and the part's SHA-256 signed), and Azure with a
  shared access signature for writing that one blob for a week (`AzureDrive.signature`). `PartService.accept` judges the answer
  exactly as the drive judges its own parts. Where the app has a `PartTransport` (`CloudHandOver.use`, only iOS's `BackgroundUploads`), and it
  takes the writer's source (`CloudHandOver.source`: `.file` for files on the device whenever it can, `.stream` for a transfer's
  files only once Swirl is about to be suspended), `PartWriter` hands each part over: the transport writes it to a file and gives the
  system the request, the part's memory goes back at once, and up to 64 parts of a file are on their way. The answer comes through `CloudHandOver.answered`; damage, a signature that ran out or a failed network make it go
  again with a request prepared anew, up to six times; a part the transport took back (`TakenBack`, when the route stops going
  direct) stops the writer with a problem that passes, so it goes on Swirl's own way. A small file goes as an upload of one part.
  The whole file's checksums are worked out as parts go, in order, whichever way each goes, and a checkpoint keeps those that can
  be continued as they were after its last part. What the system answered while no writer waited is noted, encrypted, in
  `Upload Parts.vault` with the part's size and MD5 (at most 4,096, for 8 days); a writer of a later launch that reaches the same part
  of the same upload with the same bytes takes that answer instead of sending it again, and waits for a part iOS still sends
  (`CloudHandOver.stillSending`). Answers are kept to 64 kB and 100 headers.
- **Memory** — writers count what they keep in the engine's `MemoryBudget`, which `BudgetMemory` (`App/Model/CloudMemoryBudget.swift`)
  hands to CloudStorage as a `CloudMemory`. A writer for a torrent's file counts in the transfer's account (`CloudMemoryScope.current`),
  every other one in an account of its own. `PartWriter` counts a part before it fills it and gives the count back once the service has
  confirmed it, and fewer parts go at once when there's little room, down to one. Bytes that whoever made them counted already, such as a
  torrent's pieces, come with `write(_:counted:)`: whole parts of them go as they are, under that count, so nothing is counted twice.
  The copy that Android's Foundation makes of each request is counted too (`HTTPClient.bodyCopies`).
  SFTP counts its blocks on their way as one room, FTP each chunk until the connection took it, and uploads from this device
  and FFmpeg's output each chunk before it's read. All of it goes back when a writer finishes, fails or is cancelled.
- **Arrival** — writers work out checksums while they send (`Checksums`: MD5, SHA-1, SHA-256, CRC32 and CRC32C), so nothing is read twice. Of a whole file in parts, MD5, SHA-1 and SHA-256 are Swirl's own (`ResumableDigest`,
  after RFC 1321 and FIPS 180-4, used once they agree with the system's at the start), whose state a checkpoint keeps where a part
  ends with one of their 64-byte blocks: after a relaunch a continued file is compared like any other.
  They compare them and the size with what the service states: S3 the SHA-256 of each part
  and the composite of the whole (`x-amz-checksum-sha256`, where the service has it), the ETag where it's an MD5 (Amazon's rule for
  files in parts), and Google's CRC32C and MD5 (`x-goog-hash`); Azure the MD5 of each block and of a blob sent at once; Nextcloud the SHA-256 it works out of each part and of the whole file when it's
  asked with `X-Hash` (Nextcloud's `oc:checksums` are only what clients stored, so they aren't compared; Swirl stores its SHA-1 there
  with `OC-Checksum` for other clients, and ownCloud compares it with what it got); SFTP the server's `check-file`, and FTP `HASH`, `XSHA256`, `XSHA1`, `XMD5` or
  `XCRC`, where they offer them. A part that arrived differently is sent again. A file that did is deleted, and `finish()` throws
  `CloudError.damaged`, so it starts again. The `CloudReceipt` has the result as a `CloudVerification`: "Checked", "Size matches" or "Not checked",
  which shows with each upload from this device (`CloudUploads.done`) and each of a torrent's files (`FileCheck`, kept in
  `StreamProgress.checks`). Where nothing could be compared, the receipt's SHA-256 lets the person read the file back (`readBack`).
- **Never replacing** — nothing that's there is replaced, also not what appears while a file is on its way: S3 and R2 save with
  `If-None-Match: *`, Google a file sent at once with `x-goog-if-generation-match: 0`, Azure the blob and its block list with
  `If-None-Match: *`, and SFTP opens the `.part` only if nothing has its name. WebDAV
  sends with `If-None-Match: *` and names with `Overwrite: F`; Nextcloud's and ownCloud's uploads in parts (a folder of numbered
  parts under `remote.php/dav/uploads/<user>`, put together by moving its `.file`) can be put together under another free name,
  and other servers get the `.part`, which is looked at again right before the request starts because nginx ignores the
  condition, and then a free name. Where
  there's no condition (Backblaze, which refuses it, Google's uploads in parts and FTP), Swirl looks right before, which leaves a
  moment. New names avoid those of files that are still on their way (`CloudPath.taken`). A file that's in memory as a whole goes again
  under another free name. SFTP and FTP give the `.part`
  a free one; S3 and Azure can't, so `finish()` throws `CloudError.alreadyExists` and the file starts again under another name.
- **From this device** — `CloudUploads` keeps its list and how far each file got, so it goes on after the app was
  closed, in all three apps. When the network or the service is away (`CloudProblem.waiting`), it tries again by itself after 15
  seconds, then twice as long each time up to half an hour, for two days from the first error (`CloudRetry`). Credentials that
  aren't accepted (`signIn`), a full storage (`storageFull`) and missing rights (`permission`) say so and what to do, and wait for
  the person; editing the connection lets those of `signIn` and `permission` go on by themselves. Each file's bytes take their turn
  in the limit for uploads to the cloud before they go to its writer (`CloudWriter.limited(by:)`, `CloudStore.uploadLimit`), and so
  do those of folders kept in step (`upload(_:to:within:progress:)`), web downloads to the cloud and videos.
- **Web downloads** — `MediaPipeline` passes yt-dlp's output through FFmpeg straight to a writer with pipes. After an interruption
  the video is made again from its start, and `ReplayingWriter` goes on with its upload where the service got to: what the service
  has is only read, and the beginning that was noted (`ReplayingWriter.Note`: the writer's checkpoint, how much had been made, and
  its SHA-256) has to come out the same, or the upload is removed there and starts again. A note is kept whenever the service got
  4 MB further, or after 16 MB in any case, sealed with the device's key in `Media Uploads.json` (`MediaCloudNotes`), apart from
  the list that Android's screens and paired devices get. What the service has beyond the last note, as after a forced quit, is
  taken on trust for up to 16 MB; beyond that, the video starts again too. Pausing and quitting keep what arrived, and problems
  that pass by themselves are tried again like uploads (`CloudRetry`), for two days, also across launches. Where a writer has no
  checkpoint (WebDAV without parts), the video starts again from its beginning.
- **Playing** — `CloudPlayback` serves a file to a player on this Mac in 2 MB chunks with read-ahead.
  Fragmented MP4s, which streaming produces, get an HLS playlist made from the index at their end.
- **Other formats** — what macOS's player can't open, such as an MKV, goes through `LivePlayback` in MediaKit, for torrents too.
  FFmpeg, in the media service, puts the same picture and sound into fragmented MP4, a few seconds at a time and only a little
  ahead. `MatroskaIndex` finds where pictures can start, `SegmentSorter` makes the parts of an HLS playlist, and nothing is saved.
  Only what no Mac can decode is converted (`PlaybackPlan`), and `ConversionQuestion` asks first.
- **Converting for paired devices** — a Mac with remote control on converts for devices while they play, as Swirl Server does
  (Docs/REMOTE.md, "Converting while it plays"). `MacConverter` looks into the film, the media service's FFmpeg makes Swirl Server's
  qualities with the Mac's H.264 encoder (`PlaybackFit`), RemoteKit's `PipedConversionRun` reads its pipe, and `RemoteConversion`
  cuts that into a playlist that grows. A finished file is read from the engine's own address for it (`forConverting`), never as a file.
- **Deleting** — removing a transfer or download can delete its files from the cloud, too. `StreamProgress.places` says where each
  file went, since a taken name gets a number. Backblaze only hides a file that's deleted by its name, so `S3Drive` deletes every
  version of it there.
- **Logos** — `Assets.xcassets/Cloud-*` holds each company's own artwork, from its website or icon package,
  only placed on a square. They're trademarks of their owners, so don't recolour or redraw them.
- **WebDAV without parts** — `WebDAVStreamWriter` keeps the first 4 MB. A file that's complete by then goes as a whole and is
  tried again by itself; a larger one goes in one request while it's made, through `BodyPipe` (a bound pair of streams on
  Apple's systems, and on Android a stream that waits for its bytes, in a session of its own, because Foundation there reads
  bodies on the thread of all of the session's requests). It can't be continued: `checkpoint()` is nil, so an interrupted file
  starts again, and a file that's made more slowly than the server waits for its next bytes (often a minute) does too.
- **Tests** — the web services are simulated in the test process, and SFTP uses macOS's `sftp-server`
  without a network. SMB talks to `SimulatedSMB`, a server in the test process with every dialect, cipher and way of signing,
  which can change an answer, leave its signature out, lie about a size or drop the connection; `SMBTests` also checks the
  pieces against RFC 1320, RFC 4493, RFC 3610 and MS-NLMP 4.2.4, and damaged answers. `CLOUD_TEST_PUBLIC=1 swift test --filter PublicServerTests` also signs in to a public
  FTP and SFTP test server. In `ArrivalTests`, every kind of service changes a byte, loses a part or cuts a file on purpose, gets a
  file with the same name from someone else meanwhile, and counts memory that has to be back to zero at the end.
