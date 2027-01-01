# Compatibility with other clients

Swirl's own tests connect Swirl to itself. A standard that Swirl misreads the same way on both sides passes them. So
`Packages/TorrentKit/Interop` runs Swirl's engine against qBittorrent, Transmission, Deluge, rTorrent, BiglyBT and aria2
in a closed network of containers, and this page shows the results. How to run it is in [BUILDING.md](BUILDING.md).

## The network

`Packages/TorrentKit/Interop/Network/compose.yaml` describes it. Every image is pinned by its digest, and everything that's
downloaded to build one by its checksum or its package version.

| Part | What it is |
| --- | --- |
| Clients | qBittorrent 5.3.2 (libtorrent 2.0), Transmission 4.1.5, Deluge 2.2.0 (libtorrent 2.0), rTorrent 0.16.12, BiglyBT 4.2.0.0 with its Web Remote plugin, aria2 1.37.0 |
| Introducer | A second qBittorrent, without data and with hardly any bandwidth, that tells two peers about each other for peer exchange |
| Trackers | opentracker, once for IPv4 and once for IPv6, HTTP and UDP |
| DHT | A router node of the harness's own. The well-known router names point to it inside the network, so every client finds it by itself |
| Web seeds | nginx, with byte ranges |
| Proxy | Dante, SOCKS5 with CONNECT, BIND and UDP ASSOCIATE (profile `proxy`) |
| More proxies | tinyproxy, HTTP CONNECT with Basic sign-in, and Squid as an HTTPS proxy (CONNECT inside TLS, with a test authority its container makes at each start), profile `proxy` |
| Routers | Two home routers with NAT and miniupnpd (UPnP IGD 2, NAT-PMP, PCP), which drop what comes from outside unasked without an answer, and a copy of qBittorrent behind the second (`qbittorrent-home`, profile `routers`) |
| Swirl | Its engine for Linux in a container of the lane's own (`images/swirl`), with `--placement network` |
| Bad lines | `tc netem` beside each client: loss, delay, reordering, little bandwidth, and sudden breaks |
| Gateway | The only way in, and the relay that makes deliberate errors |

The network is internal: it has no route out, and the driver checks that before every run. Only the gateway is also on a
second network, and only it publishes ports, on the computer's loopback. Each client's line shaper gives it a default route to
an address that nobody has, because libtorrent starts no DHT where there's no route to the internet; nothing leaves that way
either. Names that aren't the network's own are asked of an address that nobody has too, so no question leaves where Docker
would pass it on to the computer's name servers, and the gateway forwards nothing, so it's no way out. The data is made by the
harness from a fixed seed:
a single file, or 10,000 files in folders, a few of them with names that aren't plain ASCII.

## What runs

Every cell has Swirl on one side and one of the clients on the other, and checks every file that arrived by its SHA-256.

- **Both ways:** Swirl sends, Swirl receives.
- **Every combination of** BitTorrent v1, v2 and hybrid; torrent file and magnet link; encryption off, preferred and required.
- **Each side with an encryption mode of its own:** Swirl requiring it against a client that prefers it, preferring it against
  one that requires it or has it off, and off against one that prefers it (`Matrix.mixedEncryption`). Each has to work, encrypted
  wherever one side requires it and plain wherever Swirl has it off. Off against required can't connect, so it's no cell. The
  quick set has Swirl requiring it against qBittorrent.
- **One thing different each:** IPv6; uTP; an HTTP tracker, a UDP tracker, the DHT, peer exchange, Local Peer Discovery, web
  seeds and holepunching; a pause and continue on either side; pieces of 16 KiB to 64 MiB; 10,000 files; each bad line. The
  HTTP tracker and the DHT also over IPv6.
- **A private torrent** (BEP 27), with qBittorrent each way: its tracker only. Swirl and the other client have the DHT, peer
  exchange and Local Peer Discovery turned on, and the cell fails if Swirl takes a peer from any of them, or if the network's DHT
  router saw Swirl ask about the torrent. Only with Swirl inside the network, since on the Mac those would reach past it.
- **A link to part of a torrent** (BEP 53): with 10,000 files, a magnet link that names every seventh of them, counted as the
  torrent lists them with its padding files. Only those have to arrive, and no file that shares no piece with them may arrive
  whole. qBittorrent and Deluge take such links; the other clients are skipped.
- **One kind of connection at a time:** in a uTP cell Swirl connects only by uTP; in every other cell only by TCP, and then
  it answers no uTP either, so that a cell measures what it says. A connection of the wrong kind from Swirl fails the cell;
  one that the other client made by TCP is noted.
- **The torrent comes from the sender:** Swirl's own when Swirl sends, libtorrent's (through qBittorrent) when Swirl receives,
  so that each side reads what the other made.
- **Deliberate errors:** the gateway changes what Swirl sends, in one of five ways: a byte of the info hash in the
  handshake, the length of a message, a bit in every block, a request for far too much, or a byte in every 4 KiB of an
  encrypted connection. Each of these runs has to fail. If one passes, the harness doesn't notice errors, and the whole run
  fails.
- **Through a proxy**, with qBittorrent each way: everything of Swirl's goes through Dante (SOCKS5, signed in),
  tinyproxy (HTTP CONNECT, signed in) or Squid (HTTPS), as the privacy settings' "Everything" sets it, and Swirl connects out
  by TCP to qBittorrent's own address, which only the proxy reaches from the Mac. Each also loads the shared file from the web
  server with Swirl's web downloads, through the same proxy, and compares it byte for byte. Once more with the SOCKS5 proxy
  stopped: then Swirl may connect to nobody and receive nothing for 45 seconds, inside the network, where going around the
  proxy would work. The HTTPS cells run inside the network, where Swirl checks the proxy's certificate itself, with the test
  authority. The programs are the targets; what passed is in the results below.

A small set runs with every change to the engine, everything at night (`.github/workflows/interop.yml`). GitHub's own Linux
machines start the network, check it, and run the cells with Swirl inside it; at night as a job for each client and direction,
put together into one table afterwards. The Mac's own build of the engine runs them beside the network on a Mac with Docker
that's registered as a runner.

## Where Swirl runs

`swirl-node` is Swirl's engine in a process of its own, which the driver tells what to do. It runs in one of two places.

**Inside the network** (`--placement network`, the default on Linux). The engine for Linux runs in a container of the lane's
own (`Network/images/swirl`), with addresses of its own (`Addresses.swirlInside`), so it reaches every address it learns. Where
a cell puts it (`NodeSite`):

- **On the network,** like the other clients, for most cells. The DHT finds the network's router by its well-known names,
  and Local Peer Discovery's multicast reaches every container on the network.
- **At its IPv6 address alone,** for the DHT over IPv6: its IPv4 address is taken away before the engine starts, so the other
  client can only have been found over IPv6 (BEP 32).
- **Behind the first router,** for holepunching, with qBittorrent's copy behind the second one. Neither router lets anything
  in unasked, and they drop it without an answer, as most home routers do. Both sides reach only the helper, which tells each
  about the other by peer exchange and introduces them when one asks (BEP 55); then both send uTP at once. The cell passes
  when the data arrived and Swirl was connected to the other client at its router's address, which only a punch can open;
  Swirl connects by uTP alone in it. Only qBittorrent has a copy there, so Deluge's cell is skipped.

With the DHT, peer exchange, Local Peer Discovery and trackers, a cell only passes if Swirl was connected to the other client
itself; with a web seed as the only source, only if it had no peer at all.

**On the Mac beside the containers** (`--placement host`, the default on a Mac). This tests the Mac's own build of the engine.
The gateway relays its connections, and gives it a face inside the network: peers that learn about Swirl from a tracker
connect to the gateway, which leads to Swirl. Where macOS has `sandbox-exec`, it keeps the process to the loopback, so it
can't reach anything else; the results say whether it did. This has limits, which the table says:

- Addresses that Swirl learns inside the network, from the DHT, peer exchange or Local Peer Discovery, lead nowhere from the
  Mac. These cells only run inside the network.
- With a tracker, the other client connects to Swirl, not the other way around.
- With IPv6, the gateway speaks IPv6 with the other client; Swirl reaches the gateway over IPv4.
- uTP takes the same ways as datagrams: the gateway relays UDP on the same ports, each sender with a socket of its own.

## Results

The part below is made from a run's `results.json` by `interop report --docs` (or `interop run --docs`). The nightly run
leaves an updated copy of this page with its artifacts.

<!-- interop: generated from a run; `interop report --docs` replaces everything until the end mark -->

Last run: 2027-01-01, the quick set, Swirl e64d81c61ebe with changes, inside the network. 29 passed, 0 failed, 2 deliberate errors caught, 0 missed, 0 not run.

| Client | Version | Swirl sends | Swirl receives |
| --- | --- | --- | --- |
| qBittorrent | qBittorrent v5.3.2 (libtorrent 2.1.3.0) | 7 of 7 pass | 8 of 8 pass |
| Transmission | Transmission 4.1.5 (004527f8d1) | 2 of 2 pass | 2 of 2 pass |
| Deluge | Deluge 2.2.0 | 2 of 2 pass | 2 of 2 pass |
| rTorrent | rTorrent 0.16.12 (libtorrent 0.16.12) | 1 of 1 pass | 1 of 1 pass |
| BiglyBT | BiglyBT 4.2.0.0 (Web Remote 1.3.3) | 1 of 1 pass | 1 of 1 pass |
| aria2 | aria2 1.37.0 | 1 of 1 pass | 1 of 1 pass |

### qBittorrent

| Combination | Swirl sends | Swirl receives |
| --- | --- | --- |
| base | pass | pass |
| magnet | pass | pass |
| v2 | pass | pass |
| v1 | pass | pass |
| tracker | pass | pass |
| private-tracker | pass | pass |
| Swirl's encryption required | pass | pass |
| socks5 proxy | – | pass |
| encryption off, corrupt piece-data | caught | – |
| encryption off, corrupt request | – | caught |

### Transmission

| Combination | Swirl sends | Swirl receives |
| --- | --- | --- |
| base | pass | pass |
| magnet | pass | pass |

### Deluge

| Combination | Swirl sends | Swirl receives |
| --- | --- | --- |
| base | pass | pass |
| encryption required | pass | pass |

### rTorrent

| Combination | Swirl sends | Swirl receives |
| --- | --- | --- |
| base | pass | pass |

### BiglyBT

| Combination | Swirl sends | Swirl receives |
| --- | --- | --- |
| base | pass | pass |

### aria2

| Combination | Swirl sends | Swirl receives |
| --- | --- | --- |
| base | pass | pass |

**Images**

- swirl-interop-aria2-1: `swirl-interop/aria2:local sha256:7a452ef2d068177e5e2635e4b01cdeb61fffe81424a774495eafc4234e92ff18`
- swirl-interop-biglybt-1: `swirl-interop/biglybt:local sha256:14a827eb0207090db2b86fcc7ee208b22750e09b98b324059939b7a355fd0ec7`
- swirl-interop-deluge-1: `linuxserver/deluge: sha256:be7e2533d8dab5dca054352016393033a333c7162e7a3e5fb2c84104af21dae3`
- swirl-interop-dht-router-1: `swirl-interop/relay:local sha256:a84081ea5b46490b788d2b502b329626034fd545f7e4855aa12a714ac3ec4877`
- swirl-interop-gateway-1: `swirl-interop/relay:local sha256:a84081ea5b46490b788d2b502b329626034fd545f7e4855aa12a714ac3ec4877`
- swirl-interop-httpsproxy-1: `swirl-interop/httpsproxy:local sha256:791ffe477f293a68f3149190eae89e76e12d4a61ea48c73254b69af97b146a0e`
- swirl-interop-link-aria2-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-link-biglybt-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-link-deluge-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-link-qbittorrent-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-link-qbittorrent-home-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-link-rtorrent-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-link-transmission-1: `swirl-interop/link:local sha256:b6028ba86ce3526fc35f3b911bca38d1caa16ecf63fb8dcb0e8b9e81343d934a`
- swirl-interop-qbittorrent-1: `qbittorrentofficial/qbittorrent-nox: sha256:6b5e82f11632e54ac0392b666f5592cdedfe2d4372eb55a02dcf35f906a12643`
- swirl-interop-qbittorrent-helper-1: `qbittorrentofficial/qbittorrent-nox: sha256:6b5e82f11632e54ac0392b666f5592cdedfe2d4372eb55a02dcf35f906a12643`
- swirl-interop-qbittorrent-home-1: `qbittorrentofficial/qbittorrent-nox: sha256:6b5e82f11632e54ac0392b666f5592cdedfe2d4372eb55a02dcf35f906a12643`
- swirl-interop-router1-1: `swirl-interop/router:local sha256:26b938107e6928ce4ad41d899bf45b1cbac2248c7f95ae3117157c74629bbde7`
- swirl-interop-router2-1: `swirl-interop/router:local sha256:26b938107e6928ce4ad41d899bf45b1cbac2248c7f95ae3117157c74629bbde7`
- swirl-interop-rtorrent-1: `swirl-interop/rtorrent:local sha256:745a01a9367341ec986409ca6eff39024e915cda7e75118e8db25358547f852d`
- swirl-interop-socks-1: `swirl-interop/socks:local sha256:48d90c08d13550af26bd78681f9bb8bb867e391fb161d09c6ac2c13e7c7c6353`
- swirl-interop-tracker4-1: `swirl-interop/tracker:local sha256:6f094f49970e8dfd81e60333f0340f7cb3faa190eec19d2853af16afe2436fb3`
- swirl-interop-tracker6-1: `swirl-interop/tracker:local sha256:6f094f49970e8dfd81e60333f0340f7cb3faa190eec19d2853af16afe2436fb3`
- swirl-interop-transmission-1: `linuxserver/transmission: sha256:53e08c2847a9208e8b94c554d92c115b1b4f0c72a74918b980ed8e6b1471ed62`
- swirl-interop-webproxy-1: `swirl-interop/webproxy:local sha256:bba3a1b643d83ec83ffdecf0036c7b3a47c0b9ecadeb9493f5a096c57f06e35e`
- swirl-interop-webseed-1: `nginx: sha256:83cc137be6094da4a311e2882a048eb15d463ff06250f4c05dd611d27468bdce`

<!-- interop: end -->
