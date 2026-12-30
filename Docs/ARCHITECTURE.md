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
```

## Targets and folders

| Folder | Target | Purpose |
| --- | --- | --- |
| `Packages/TorrentKit/Sources/TorrentCore` | Swift package | Bencode, metainfo (v1/v2/hybrid), magnet links, bitfields, storage layout, Merkle verification, piece picker, bandwidth primitives, torrent creation |
| `Packages/TorrentKit/Sources/TorrentEngine` | Swift package | Network transport, peer wire protocol, encryption, trackers, DHT, Local Peer Discovery, disk storage, resume database, torrent controllers, session, streaming server |
| `Packages/TorrentKit/Sources/MediaKit` | Swift package | Video and audio downloads: options, yt-dlp's arguments and output, running the tools, the media service's protocol |
| `Media Service/` | XPC service | Runs yt-dlp and FFmpeg for the app |
| `App/` | Swirl | Interface, models, integrations (Dock, menu bar, notifications, widgets bridge), App Intents |
| `Widget Extension/` | Widget extension | Small/medium/large widgets, Control Center controls |
| `Share Extension/` | Share extension | Leaves films, songs, links and torrent files in the shared folder and opens the app with them |
| `Shared/` | App + extension | Shared folder, transfer snapshot, command queue, shared intents, formatting, brand glyph |

## Engine

### TorrentCore (pure, fully unit-tested)
- **Bencode** — strict decoder with depth/element limits for untrusted input; captures the raw `info`
  bytes so info hashes are computed byte-for-byte.
- **Metainfo** — BEP 3 (v1), BEP 52 (v2 file trees, piece layers, Merkle roots) and hybrid torrents
  with BEP 47 padding files. Untrusted path components are sanitized (no `..`, separators, control
  characters, over-long names).
- **MagnetLink** — `urn:btih` (hex and base32), `urn:btmh` (v2 multihash), trackers, peers, BEP 53 `so=`.
- **PiecePicker** — priority tiers (Highest → Low, Don't Download), rarest-first or sequential order,
  a streaming deadline window, end-game, and contributor tracking for banning peers that send bad data.
- **TorrentCreator** — v1, v2 and hybrid `.torrent` creation.

### TorrentEngine
- **Transport** — Network.framework `NWConnection`/`NWListener` for TCP; a BSD datagram socket with a
  dispatch read source for the DHT and multicast discovery (event-driven, zero idle CPU).
- **Peer wire** — BEP 3 messages, BEP 6 Fast extension, BEP 10 extension protocol, BEP 9 metadata
  exchange (magnet links), BEP 11 peer exchange. Writes are serialized per peer through an outbox so
  ordering is preserved; reads run off-actor.
- **Encryption** — Message Stream Encryption (768-bit Diffie-Hellman via a small Montgomery
  implementation, RC4 with discard), incoming and outgoing; modes Prefer / Require / Disabled.
- **Trackers** — HTTP(S) with compact IPv4/IPv6 peers (BEP 3/7/23) and UDP (BEP 15) with
  connection-ID caching and retransmission; BEP 12 tiers announced in parallel with back-off. Peers are
  used as each tracker answers, and `NSAllowsArbitraryLoads` lets the app reach `http://` trackers.
- **DHT** — BEP 5 node: XOR routing table, iterative `get_peers` lookups that hand peers over as they're found, token-validated
  `announce_peer`, responses to incoming queries, routing table persisted across launches.
- **Local Peer Discovery** — BEP 14 multicast announcements for public torrents.
- **Storage** — `pread`/`pwrite` with a bounded descriptor cache; padding never touches disk; moves,
  renames, deletion to Trash, recheck, and `fsync` before progress is recorded. A name is only changed after the file was
  moved, and links inside the download folder are never followed.
- **Destinations** — a torrent can go somewhere other than this Mac (`TorrentDestination`).
  `StreamingStorage` then keeps verified pieces in memory (48 MB at most), sends files from first byte to
  last, and only asks peers for the pieces that come next, so a slow upload slows the download. Bookmarks
  let it continue after an interruption. With no local copy, these torrents don't seed.
- **Resume database** — SQLite (the system's on Apple devices) in Application Support. If it can't be read or saved, the session
  sends `libraryFailed` and the app shows why.
- **TorrentController** (one actor per torrent) — connections, choking (tit-for-tat + optimistic),
  request pipelining sized to throughput, hash verification, peer banning, uploads, metadata,
  PEX, announces, streaming focus, resume data and crash recovery.
- **TorrentSession** (actor) — public API, queue manager (priority, then position; force start;
  seeding goals), global/alternative/scheduled limits divided between transfers by priority with a
  work-conserving water-filling allocator, incoming listener, network-path monitoring, updates stream.
- **StreamServer** — loopback HTTP with byte ranges; each read moves the picker's deadline window,
  so playback and seeking fetch the needed pieces first. Every address has a secret in it, so only the player it
  was given to can use it.
- **Strangers** — whatever comes from peers, trackers, feeds, links and torrent files can be made to do harm.
  Numbers are compared before they're calculated with, everything that's kept has a limit (`Doorway`,
  `PeerOutbox`, `LimitedLoader`, `TorrentInfo.maximumPieces`), and no piece counts without a check: for v2
  magnet links, `PieceLayers` gets the missing hashes from peers, with proof. Tests are in `HostileInputTests`
  and `HostilePeerTests`.
- **Places on disk** — a torrent only writes to files that are its own. If something else has its name, it gets
  another one (`findPlace`), and if its files are gone, it says so or loads them again (`lookedForFiles`).

### Concurrency model
All mutable engine state is isolated to actors (`TorrentSession`, `TorrentController`,
`DiskStorage`, `DHTNode`, `TrackerAnnouncer`, `ResumeDatabase`). Network reads and disk I/O run
off-actor and hop back with results. Rate limiting is non-blocking: request scheduling asks how many
bytes are available now and defers the rest to the next tick. The session's update loop ticks once
per second only while something is active and otherwise sleeps until woken.

### Reliability
- Progress is saved every few seconds while it changes, always after `fsync`, and on Apple devices also `F_FULLFSYNC`, which
  empties the drive's own memory. If `fsync` fails, the last safe progress is kept and the transfer stops with a message. Some
  drives, such as network drives, can't promise that data survives a power loss.
- A torrent found running at launch was interrupted; pieces written after the last save are
  recovered by verifying only what's missing (`recoversDownloadedDataAfterAnInterruption` test).
- Network loss pauses connection attempts; when the path is restored, peers are retried, back-off
  is reset and every transfer re-announces.

## Interface

- **Window** — native unified toolbar over a neutral canvas (near-black / soft grey, pure black/white
  with Increase Contrast). Floating Liquid Glass panels: the sidebar (source list) and the
  inspector, both reaching the top edge; toolbar controls align with the panels. A floating glass
  overview capsule; a contextual action capsule morphs out of it on selection.
- **Transfers** — a native `Table` with sortable, customizable columns, context menus, keyboard
  shortcuts, drag and drop, paste and multi-selection.
- **Inspector** — General, Files (hierarchy, per-file priority, rename, play), Peers, Trackers,
  Pieces (availability map) and Activity (speed chart, events).
- **Colours** — the system accent colour (selection, downloads), system green (uploads/seeding),
  purple (checking) and red (errors); no custom accent overrides the person's setting.
- **Help** — a window opened from the Help menu, the sidebar's ? button, Settings › General or the menu
  bar icon's menu.
- **Where downloads go** — the downloads folder, or a question each time (Settings › Downloads). RSS
  rules and Shortcuts never ask.
- **Colours in Light Mode** — a soft grey canvas with white panels and cards (`Palette.swift`). Glass
  follows the tint chosen in System Settings in both modes.
- **Video & Audio** — a link bar for one or more links, format and quality choices, and the downloads.
  Links are looked up a few at a time, each with its own result or error.
- **Settings** — a window with the same glass sidebar as the main one, in four groups: App
  (General, Appearance, Notifications, Widgets), Transfers (Downloads, Queue, Bandwidth), Network
  (Connection, Privacy, Advanced), About (Open Source) and Legal (Terms, Privacy Policy). It shares its state with the main window, so
  changes show in both. `WindowGrouping` attaches Settings, Help and Software Update to the main window:
  Mission Control shows them as one, and the front one keeps the focus until it closes.
- **Updates** — Sparkle checks GitHub Releases, verifies and installs. What people see of it is Swirl's own:
  `UpdateController` is Sparkle's user driver, so a newer version, its download, and the question whether to
  install it appear in one place each time: above the storage bar in the sidebar, in Settings › General, in the
  menus and in `UpdateWindow`. Sparkle's own silent downloads stay off, because nothing can be shown of
  them. "Automatically download updates" does the same as pressing Update, without being asked. See RELEASE.md.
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
  with the rights in `js/ffmpeg.sb`: the one folder of a download and the web, or the one local address of a
  film that's played, or nothing but the pipes it's handed. iOS doesn't let apps start other programs, so there
  it runs inside the app, and leaving out rare formats is what protects it.
- **YouTube** needs a JavaScript engine. `js/qjs` runs macOS's own, about ten times faster than
  QuickJS, which is the fallback. Those scripts can read themselves and nothing else, and reach no network, no
  other program and none of the system's services (`js/script.sb`).
- **Lookups** are saved for an hour, so a download starts without asking the site again.
- **Files** are finished in the service's folder and handed over as an open file. The app saves them
  with its own access, cloning instead of copying on the same disk, so the service never needs access
  to people's folders.
- **Playing early** is possible once a tenth of the file is there (`MediaStore.enough`). What has already
  arrived is played from this device (`PartialMedia`, `GrowingFile`), if picture and sound come in one file
  that says first where everything is. Otherwise the site's own stream is used (HLS, or a file with picture
  and sound) while the download continues separately. Without either, it can be played once it's done.

## System integration

| Feature | Implementation |
| --- | --- |
| Dock | `NSDockTile` content view only while transferring: the system-rendered icon for the current icon style, dimmed and filling with its own colours from bottom to top. `ActiveTransfers` combines every download by size, or every upload toward its seeding goal (or a ratio of 1) when nothing is downloading. Idle → native icon. |
| Menu bar | `NSStatusItem` showing only the arrow from the app icon: click for a SwiftUI popover, right-click for a command menu. Optional. |
| Notifications | `UNUserNotificationCenter` with a Show in Finder action; provisional first, optional sound. |
| Widgets | WidgetKit small/medium/large with interactive pause/resume and an alternative-speeds toggle. |
| Control Center | `ControlWidgetToggle` (alternative speeds) and `ControlWidgetButton` (pause all), macOS 26+. |
| App Intents | Status, pause/resume all, toggle speeds, add magnet link, pause/resume a transfer entity. |
| Floating panel | A floating mini transfers window (`.windowLevel(.floating)`). |
| Live Activity | A pill in the menu bar while something moves (`App/Integration/LiveActivity`): a ring and the percentage. With the pointer over it the arrow falls through the ring and the time left shows; a click opens a card. Swirl draws it itself, because activities of ActivityKit can't tell when the pointer is over them, keep still, and only start while the app is in front. |

The first launch of a new install opens with a film over the whole screen (`App/Views/Intro`), on every system. A gold arrow hangs there until it's
thrown down, by a finger, two fingers on the trackpad, a click or a key, or falls by itself after a while. `ArrowThrow` moves it by one
simulation of weight and springs, so it never jumps, at any frame rate. The film is drawn with `Canvas` for any moment in time, waits until
the app has finished opening behind it, and then shrinks into the main window. There are dozens of arrows as large as the screen in some pictures, so only what
can be seen of each is painted (`rim`). Someone who reduces motion sees its last frame. To look at it again: `open -a Swirl --args -playIntro YES`.

Widgets and controls never run the engine. They read a small JSON snapshot in a folder that both
have an entitlement for (`SharedFolder`) and send commands through a file-locked queue plus a Darwin notification that wakes the
app.

## Performance notes
- Quitting hides the windows at once, waits for every save, and gives trackers at most 0.3 seconds.
- No timers while idle: the session loop, Dock tile and menu bar only change on events.
- The Dock tile redraws in half-percent steps; widgets reload on meaningful changes, and
  carry on by themselves in between (`WidgetPace`, `SharedTransferState.timeline`).
- Bounded resources: connection budget, per-torrent peers, request queues, file descriptors,
  message sizes, DHT tables and stored peers.

## Cloud storage
`CloudStorage` in the package has a driver for each service (`CloudDrive`); the app adds the interface.

- **Services** — S3's protocol covers Amazon S3, Backblaze B2, Cloudflare R2 and Google Cloud Storage.
  Azure, Box and OneDrive for Business use their own APIs with an app's credentials. On a Mac, FTP uses macOS's
  libcurl, and SFTP macOS's `ssh`, which gets passwords through a pipe and keys through an agent of its
  own. Phones use Swirl's own SSH client (`SecureShell`). For FTP, Android has libcurl and iOS a client of its own (`ftp.c`). Before anything is sent to a new SFTP server, the person confirms its key's fingerprint (`ServerKey`). Services that need a sign-in page aren't supported.
- **Keys** — connections are only ever written to disk in a `SecretFile`: ML-KEM-1024 with the private key
  in the Secure Enclave, and AES-256-GCM. On Android, a key in the Keystore encrypts the private key instead. There's no fallback to anything weaker.
  Fields that are part of signing in (`CloudField.isCredential`) are never shown again after connecting.
- **Writing** — a `CloudWriter` takes a file while it's still being made. `PartWriter` sends parts side by
  side, tries again after errors and remembers which ones arrived. On servers that would show a file before it's
  complete, its name ends in `.part` until then.
- **From this device** — `CloudUploads` keeps its list and how far each file got, so it goes on after the app was
  closed, in all three apps.
- **Web downloads** — `MediaPipeline` passes yt-dlp's output through FFmpeg straight to a writer with pipes.
- **Playing** — `CloudPlayback` serves a file to a player on this Mac in 2 MB chunks with read-ahead.
  Fragmented MP4s, which streaming produces, get an HLS playlist made from the index at their end.
- **Other formats** — what macOS's player can't open, such as an MKV, goes through `LivePlayback` in MediaKit, for torrents too.
  FFmpeg, in the media service, puts the same picture and sound into fragmented MP4, a few seconds at a time and only a little
  ahead. `MatroskaIndex` finds where pictures can start, `SegmentSorter` makes the parts of an HLS playlist, and nothing is saved.
  Only what no Mac can decode is converted (`PlaybackPlan`), and `ConversionQuestion` asks first.
- **Deleting** — removing a transfer or download can delete its files from the cloud, too. `StreamProgress.places` says where each
  file went, since a taken name gets a number. Backblaze only hides a file that's deleted by its name, so `S3Drive` deletes every
  version of it there.
- **Logos** — `Assets.xcassets/Cloud-*` holds each company's own artwork, from its website or icon package,
  only placed on a square. They're trademarks of their owners, so don't recolour or redraw them.
- **Tests** — the web services are simulated in the test process, and SFTP uses macOS's `sftp-server`
  without a network. `CLOUD_TEST_PUBLIC=1 swift test --filter PublicServerTests` also signs in to a public
  FTP and SFTP test server.
