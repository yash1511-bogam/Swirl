<div align="center">

<img src="Docs/Images/store/banner.webp" width="100%" alt="Swirl: torrents, video and music in one place, and straight to your own cloud storage">

# Swirl

**A native BitTorrent client and media downloader for Mac, iPhone, iPad and Android, with a server for Linux.**

One engine in Swift, and an app made for each system. No Electron, no web views.

[![Latest version](https://img.shields.io/github/v/release/yash1511-bogam/Swirl?label=version&color=d2803a)](https://github.com/yash1511-bogam/Swirl/releases/latest)
[![Build](https://github.com/yash1511-bogam/Swirl/actions/workflows/build.yml/badge.svg)](https://github.com/yash1511-bogam/Swirl/actions/workflows/build.yml)
![macOS 26 or later](https://img.shields.io/badge/macOS-26%20or%20later-1f6feb)
![iOS 26 or later](https://img.shields.io/badge/iOS-26%20or%20later-1f6feb)
![Android 10 or later](https://img.shields.io/badge/Android-10%20or%20later-3ddc84)
![Linux server](https://img.shields.io/badge/Linux-server-f2b134)
![Swift 6](https://img.shields.io/badge/Swift-6-f05138)

### [Download the latest version](https://github.com/yash1511-bogam/Swirl/releases/latest)

[A look inside](#a-look-inside) · [Features](#features) · [Install](#install) · [Linux server](#linux-server) · [Security](#security) · [Build from source](#build-from-source) · [Contributing](#contributing)

</div>

---

Swirl downloads torrents, and video and audio from the web, in an app that looks and behaves like the
rest of your system. Files can go to your device or straight to your own cloud storage. Everything it needs is
inside the app, so there's nothing else to install.

## A look inside

### Mac

<img src="Docs/Images/store/mac-transfers.webp" width="100%" alt="The Mac app: a table of transfers with progress and speeds, and an inspector with the details of one of them">

<p><img src="Docs/Images/store/mac-video.webp" width="49.9%" alt="Downloaded videos and music in the Mac app, with a field for links"><img src="Docs/Images/store/mac-cloud.webp" width="49.9%" alt="Folders, films and music in a connected cloud storage"></p>

### iPhone and iPad

<p><img src="Docs/Images/store/iphone-transfers.webp" width="19.9%" alt="List of transfers with progress rings, speeds and the time that is left"><img src="Docs/Images/store/iphone-details.webp" width="19.9%" alt="A transfer’s page with a map of the pieces that have arrived"><img src="Docs/Images/store/iphone-video.webp" width="19.9%" alt="Choosing a format and a quality for a video before downloading it"><img src="Docs/Images/store/iphone-overview.webp" width="19.9%" alt="Overview with total progress, a speed chart and everything that’s moving"><img src="Docs/Images/store/iphone-cloud.webp" width="19.9%" alt="Folders, films and music in a connected cloud storage"></p>

<p><img src="Docs/Images/store/ipad-transfers.webp" width="49.9%" alt="On an iPad: sections, transfers and the details of one of them, side by side"><img src="Docs/Images/store/ipad-video.webp" width="49.9%" alt="Downloaded videos and music on an iPad, with a field for links"></p>

### iPhone Duo

Open it, and the details move beside your list. Stand it half open, and StandBy shows how far everything is.

<p><img src="Docs/Images/store/duo-transfers.webp" width="49.9%" alt="An open iPhone Duo: the list of transfers on one half, and the details of one of them on the other"><img src="Docs/Images/store/duo-video.webp" width="49.9%" alt="An open iPhone Duo: choosing a format on one half, and the downloads on the other"></p>

<p><img src="Docs/Images/store/duo-feeds.webp" width="49.9%" alt="An open iPhone Duo with new items from two feeds"><img src="Docs/Images/store/duo-standby.webp" width="49.9%" alt="An iPhone Duo standing half open in StandBy, with Swirl’s widgets in red: 48 percent, speeds and the time that is left"></p>

<p><img src="Docs/Images/store/duo-closed-transfers.webp" width="33.2%" alt="A closed iPhone Duo with the list of transfers"><img src="Docs/Images/store/duo-closed-details.webp" width="33.2%" alt="A closed iPhone Duo with a map of the pieces of a transfer"><img src="Docs/Images/store/duo-closed-overview.webp" width="33.2%" alt="A closed iPhone Duo with the overview: total progress and a speed chart"></p>

### Android phones and tablets

<p><img src="Docs/Images/store/android-transfers.webp" width="19.9%" alt="List of transfers with progress rings and speeds on an Android phone"><img src="Docs/Images/store/android-details.webp" width="19.9%" alt="A transfer’s page with a map of the pieces that have arrived"><img src="Docs/Images/store/android-video.webp" width="19.9%" alt="Choosing a format and a quality for a video before downloading it"><img src="Docs/Images/store/android-cloud.webp" width="19.9%" alt="Folders, films and music in a connected cloud storage"><img src="Docs/Images/store/android-live.webp" width="19.9%" alt="Lock screen with the progress of all downloads, and buttons to pause or slow them down"></p>

<p><img src="Docs/Images/store/tablet-transfers.webp" width="49.9%" alt="On an Android tablet: sections, transfers and the details of one of them, side by side"><img src="Docs/Images/store/tablet-video.webp" width="49.9%" alt="Downloaded videos and music on an Android tablet, with a field for links"></p>

### Android foldables

Close it and it's a phone, open it and there's room for everything. The app carries on where it was.

<p><img src="Docs/Images/store/foldable-open.webp" width="49.9%" alt="A foldable, closed and open: the same transfers, with the details beside them when it’s open"><img src="Docs/Images/store/foldable-feeds.webp" width="49.9%" alt="A foldable, closed and open, with new items from feeds"></p>

<p><img src="Docs/Images/store/foldable-inner-transfers.webp" width="33.2%" alt="An open foldable: the list of transfers beside the details of one of them"><img src="Docs/Images/store/foldable-inner-video.webp" width="33.2%" alt="An open foldable: choosing a format beside the downloads"><img src="Docs/Images/store/foldable-inner-details.webp" width="33.2%" alt="An open foldable: the list of transfers beside a map of the pieces of one of them"></p>

## Features

### Transfers
- **BitTorrent** — v1, v2 and hybrid torrents, magnet links, HTTP(S) and UDP trackers, DHT, peer exchange,
  Local Peer Discovery and encrypted connections, which hide BitTorrent from simple filters but don't make anyone anonymous.
  The DHT and Local Peer Discovery work over IPv4 and IPv6. The DHT starts from the nodes it knew last time, makes it hard for
  one network of strangers to take over a search, only asks on mobile data and while saving power, and estimates the swarm of
  torrents whose trackers don't count it.
- **Smaller parts of the protocol** — new peers get a few pieces while they wait their turn and Swirl asks for those that others
  allow it (BEP 6), each peer gets as many requests as its speed and delay call for, the last blocks are asked twice only where
  that's quicker, and only the peer that sent wrong blocks is banned. A file that another transfer has already is taken from
  there and checked instead of downloaded, on Apple's file system as a clone that takes no space (BEP 38). A magnet link copied
  from a transfer with files left out is for the files you chose (BEP 53).
- **Trackers** — tiers in a sensible order where one tracker that doesn't answer holds up nothing, HTTP(S) and UDP trackers
  over IPv4 and IPv6 each by itself, and a thousand transfers spread out so that no tracker is overwhelmed. Seeds and leechers also for paused
  and queued transfers, asked for many at once and never on mobile data. Trackers with a name and password in their address get
  them, and nobody else: they're never shown, shared or exported. Extra trackers for new public transfers, from a list of your
  own and one fetched from an address every day, and one tracker's new address in every transfer at once.
- **uTP** — connections to peers over UDP that give way to everything else at home (BEP 29, with LEDBAT), side by side with
  TCP: both are tried, the faster one stays, and Swirl remembers what worked with each peer. While uTP gives way on a full
  line, TCP's uploads are held to their share, so it can't push uTP aside. On the Advanced page: "TCP and uTP", "Prefer uTP"
  or "Only TCP"; the lists of peers say which each connection is.
- **Holepunching** — two peers that are both behind closed routers meet when a third, connected to both, introduces them
  (BEP 55): when a peer that peer exchange brought doesn't answer, Swirl asks the peer that passed it on, and both open a uTP
  connection to each other at once. Swirl introduces others the same way, and answers when it's introduced. Never for private
  torrents, never to this device or to a home network at a stranger's word, and off through a proxy, which the Advanced page
  says; through a VPN it goes through the VPN. The Advanced page counts the peers met this way.
- **Web seeds** — a torrent's web servers (BEP 19, `url-list`) and scripts that hand out pieces (BEP 17, `httpseeds`) are
  sources of their own that have everything and take no place meant for peers. They get long stretches that follow each other,
  where few peers have the pieces and of large files, and a player's next bytes; a few connections each, more while that makes
  them faster, within the speed limits and the memory everything shares. Everything they send is checked; one that sends wrong
  data, can't send parts or leads to this device or your network isn't used for that transfer anymore, and a busy one is
  waited for as long as it asks. Add, remove and turn them off in the Trackers part of the details, and give them to torrents
  you create. Private torrents only use their own.
- **Port forwarding** — opens the listening port on the router by PCP, NAT-PMP or UPnP while a transfer runs, for TCP and UDP,
  and the router's IPv6 firewall where it can. Trackers, the DHT and peers hear the port that reaches Swirl their way: the
  router's over IPv4, which can be another one when the usual one was taken there, and Swirl's own over IPv6. It says when
  another router sits in front, and closes everything again when Swirl quits. Nothing is opened on the router while Swirl
  may only use a proxy or the VPN; an option asks the VPN's own server instead, as some VPN services allow.
- **Can others reach Swirl?** — the Connection page answers it line by line, for the port, the router, IPv4, IPv6, the DHT,
  uTP and a proxy or VPN: good, limited or not working, with why and what to do, and the port it listens on. Only what Swirl saw
  counts as shown: strangers who connected by themselves, what DHT nodes, peers and trackers agree Swirl's address is, and what
  the router says. Builds that name a check service also have "Check from Outside", which asks it to connect back over IPv4
  and IPv6; it tests only the address that asks and keeps no records.
- **Proxy and VPN** — peers, trackers and the DHT can go through a SOCKS5, HTTP or HTTPS proxy, with names looked up there and UDP
  through SOCKS5, or only through the VPN, and stop at once when it goes away. Cloud services, SFTP, FTP and the video tools
  take the same way, the tools through a proxy of Swirl's own on the device. So do the apps themselves: players that stream from
  the web, preview pictures, links looked at before adding, and looking for app updates. The Mac's updater can't be sent another
  way, so it only checks and downloads while app updates go directly; otherwise Swirl looks for new versions itself and you get
  them in the browser. A proxy doesn't make anyone anonymous; a separate option tells others less about Swirl and this device.
- **One page for the way** — on the Privacy page of every device: one choice for everything, or another for each kind of
  traffic, "Only through the VPN" as one switch, the proxy with its sign-in (the password only in the encrypted store), devices
  that always go directly such as a NAS at home, and a Test that shows the delay, the address others see and whether UDP gets
  through. When the VPN goes away, Swirl says so with a notification and goes on by itself once it's back. On Android, the page
  also leads to the system's "Always-on VPN".
- **Blocklists and bans** — lists of addresses in the P2P, DAT or CIDR form, as text or packed with gzip, xz or ZIP, from the
  web (the way you chose for the web, loaded again every day or when you ask) or from a file. A million ranges take little
  memory: they're compiled into a table that's read from disk. They keep peers and DHT nodes away both ways, and trackers if you
  like, and a list that arrives damaged changes nothing. "Ban for a Day" and "Ban for Good" in the list of peers; peers that send
  wrong data are banned for longer each time, but only briefly when many people share the address; and an option bans clients
  for what they do: taking without giving, or lying about what they have. Such lists don't protect anyone from being watched.
- **Play while downloading** — start watching before a transfer finishes.
- **Priorities** — Highest, High, Medium and Low, for whole transfers and for single files.
- **Speed limits** — global, per transfer, alternative and on a schedule. As an option, Swirl finds the upload speed at which
  uploads start to slow your downloads down by itself, and keeps uploads just below it, never above your own limit.
- **Seeding that spreads well** — upload slots follow what your line carries, and unless you set a fixed number, Swirl opens
  more of them while the line has room and closes them again once they don't make uploads faster. While seeding, peers take turns, those that
  pass pieces on quickly and those that lack rare pieces a little sooner. When Swirl is the only seed of a public torrent, super
  seeding (BEP 16) shows each peer one piece at a time and the next once it has passed it on, so the first full copy leaves your
  device about once instead of twice or three times; it ends by itself once there are other seeds, and each transfer's menu has
  a switch for it, also for private torrents. Peers that skipped files and have the rest are shown as partial seeds and stay
  connected (BEP 21), and so is Swirl when you skip files: trackers hear what's missing and that it's a partial seed, not that
  it completed the torrent. Peers are chosen so that swarms stay well connected (BEP 40).
- **Safe restarts** — progress is saved as it goes and recovered after an interruption, reading only the files that changed since
  the last safe point.
- **Checking that's quick and polite** — local data is checked several pieces at once on SSDs and in order on hard disks, without
  pushing other apps' data out of memory. A check can be paused, shows the time left, goes on after a restart from where it was,
  and goes slower on battery or when the device is warm. Uploads read ahead what peers asked for, and pieces that many peers want
  come from memory. Finished downloads can be checked regularly, and what's damaged is downloaded again.
- **Room on the disk** — space is set aside before data arrives, and a download only starts where it fits next to the space
  you keep free. When a drive fills up, transfers pause and go on by themselves once there's room. Unfinished downloads can
  wait in a folder of their own and end in ".part"; when they move to another drive, the copy is compared with the original
  before the original goes. Blocks are written together and checked as they arrive, with a queue for every drive, so a slow
  USB disk doesn't hold up the others.
- **Categories** — each with its own place (a folder or the cloud), a folder for unfinished files, limits, seeding goals,
  priority and what happens at the end: a new name from a pattern, a move, unpacking ZIP, tar, gzip and xz archives, a copy
  in the cloud, removal at the seeding goal, a notification, and a Shortcut or a broadcast for Tasker on Android. Rules choose
  a category by tracker, name, size, kind of file, feed or watched folder, with a preview of what they'd do. Samples and
  files with chosen endings can be left out. Swirl never runs a program that a torrent brings along, and RAR and 7z aren't unpacked.
- **Many at once** — move, relabel or recategorize hundreds of transfers together, with progress and undo. A move goes on
  after Swirl was closed in the middle of it, also Move Files To… for one transfer or many, on every device and on a server
  from afar; to another drive the files are copied and compared before the originals go. On the Mac, choose Transfers ›
  Category › Move to Category or Edit Transfers, and Edit › Undo puts them back. On the iPhone, iPad and Android, Edit Transfers
  is in the menus of the chosen transfers: it says first what would change and for how many, follows the change with Stop, and
  then lists what didn't change and why, with Undo.
- **Watched folders** — several folders, each with a category, its subfolders or not, and what happens to a file once it's
  added: it stays, goes to the Trash where there is one, or moves to a folder without replacing anything. Torrent files count,
  and text files with magnet links, one per line. A file is only read once it's complete, nothing is added twice, also after a
  restart, and a damaged file goes aside once, with a note that says why. The Mac looks at once, also on network drives; iPhone
  and iPad look when Swirl opens, while it's open and at background refreshes, because iOS lets no app watch folders; Android
  looks while Swirl is open and about every 15 minutes in the background.
- **A queue that says why** — a transfer that waits says what for: its place in the queue, a time plan, or this device, such
  as mobile data, a low battery or heat. On a Mac, iPhone and iPad, transfers can be kept to the Wi-Fi networks you name, or away
  from some. On a Mac, Swirl can quit, sleep or shut the Mac down once everything is done, after a countdown you can cancel,
  wait while someone uses it, keep to a monthly amount of mobile data over a hotspot, follow several time plans shown as a week,
  and show what moved by day, category and tracker as a chart. On iPhone and iPad, each card says why its transfer waits, the
  time plans are a week on the Bandwidth page, mobile data has a monthly limit with what was used, and Settings › Statistics
  has the chart. Android has the same, also the Wi-Fi networks you name, for which it asks for the location only once a name is
  added, and whether transfers go on while roaming; its chart is on the Queue page.
- **RSS feeds** — rules apart from feeds, for one or several of them: words, patterns, size, age, the feed's category and seeds.
  Series rules take each episode once, from the one you choose, wait a while for the quality you prefer and take PROPER and
  REPACK releases if you want. A rule can choose the category, the folder or cloud, paused or not, priority and limits, and a
  preview says for every item whether and why it fits. An item that has too few seeds, or no size yet, is looked at again
  while the feed lists it, for up to a week, and taken once when it fits. Feeds are asked only for what changed, at their own pace, and logins
  stay in the encrypted store. Feeds move in and out as OPML, and rules as files, also qBittorrent's. On a Mac the Feeds view
  has the items, the rules with their preview, and the history, and a rule can start from any item. On iPhone and iPad the Feeds
  tab leads to the rules, their preview and the history, and feeds and rules come from the Files app and go to the share sheet.
  On Android the Feeds page has the items, the rules, dragged into their order, and the history, a rule can start from any item,
  and feeds and rules go through the system's file picker or the share sheet.
- **Backups and moving in** — one file with the transfers and their progress, the categories with their rules, the queue's plans,
  the feeds and every setting. With a password of its own it's encrypted and also keeps the cloud connections, the feeds' logins
  and the proxy's password, which a backup without one leaves out; it still has the torrents and the feeds' addresses, with any
  keys of private trackers in them. Automatic copies every few days when something changed, the last few of them, and a restore
  on another device or system with its own folders, after the whole file was checked. Transfers
  move in from qBittorrent, Transmission, Deluge and µTorrent with their folders, labels, ratios, file choices and progress,
  after a preview, and their files are only read. Moving out writes torrent files, a list for a spreadsheet and the magnet links,
  and a damaged library is rebuilt from what's left of it, the automatic copies and torrent files. On the Mac it's in Settings ›
  Backup & Moving and the File menu; on iPhone, iPad and Android in Settings › Backup & Moving.

### Video and audio
- Paste one or more links, then choose a format and a quality the site offers.
- Or choose **Share › Swirl** in any other app, for links as well as for video and audio files.
- **Video** — MP4, MOV, MKV, WebM, AVI and FLV.
- **Audio** — MP3, M4A, AAC, WAV, FLAC, ALAC, Opus and OGG.

### Web downloads
- Ordinary files from the web, the third kind of transfer next to torrents and video: one link, a list of links, numbered series
  like `photo[001-120].jpg`, the files a page links to chosen by kind, or the files of a Metalink file with their mirrors and
  checksums. Addresses on SFTP and FTP servers you've connected load through those connections.
- A file of a Metalink file that's also a torrent goes to your transfers and loads from peers and its mirrors at once: the mirrors
  are the torrent's web seeds, and every piece is checked with the torrent's hashes.
- One place decides what a link is, asking its server first: a torrent, a magnet link, a page with a video, another page or a file.
  Pasting and opening links use it on every device, and you can take a link as something else it can be.
- Several connections per file and several mirrors at once, going on after pauses, crashes, forced quits and network changes,
  also straight from Wi-Fi to mobile data within a few seconds, as cloud uploads do. On the Mac, iPhone and iPad, HTTP/3 where a
  server says it has it and Swirl's traffic goes direct; Android and Linux have none. A
  checksum by hand, from a Metalink file, the server or a checksum file next to it, and Swirl says when there was nothing to check.
- Straight to a folder in the cloud without using the disk, or, with Azure, the service loads the file itself, so it never passes
  through the device: the card for links offers **Let the service fetch it** where the place is such a connection, and says what
  it means (the link has to work from anywhere without a sign-in, and the checksum is only checked where the service allows).
- The same speed limits, memory and queue as torrents: they wait while a condition or a time plan holds everything back, count
  toward mobile data, follow the way you chose for Swirl's traffic, and the Mac stays awake for them. Categories decide where they
  go and what happens when they're done. Names and passwords stay in the encrypted store and only go to the server they're for,
  never after a redirect.
- Unfinished files wait in the folder for unfinished downloads and move once they're done, named by their category's pattern.
  More mirrors can be added to a download later, and web downloads are in backups. When a link expires and its page has no new one,
  **Replace Link…** in the download's menu takes the new address from the website: Swirl compares it with what's there (the size,
  and the server's version or checksum, or the first and last bytes) and goes on where it stopped, or says why it's another file.
- A page that isn't a video page offers the files it links to, by kind, with how many there are of each.
- **Downloads** (the area that was Video & Audio) has both kinds in one list, filtered by All, Video & Audio or Files. A file's card
  shows its progress, speed, connections and mirrors, what it was checked with ("Checked with SHA-256 from the server", "Nothing to
  check against"), warnings such as a name that doesn't fit the content, the quarantine mark on the Mac, and why it waits. Pause,
  resume, try again, start over, show in Finder or Files, copy the link, and remove it with or without its file. Its details show
  every connection with its speed, the mirrors, the check, the server's ETag and Last-Modified, and on iPhone, iPad and Android
  whether the system goes on with it while Swirl isn't open.
- Pasting links there shows what they were found to be, which you can change; lists and numbered series show what they become.
  A single file can get another name, mirrors and a checksum by hand, any file a sign-in (a name and password, or cookies and
  headers you paste), a place and a category. The sheet for magnet links sends links to the web there.
- **In the background:** on iPhone and iPad, what's missing of a large download goes to iOS's own downloads as you leave Swirl, and
  they go on while Swirl is suspended or ended; back in Swirl, its faster connections take over without loading anything twice.
  iOS can only do that for web servers, without a sign-in, and while web downloads go straight to the internet rather than through
  Swirl's proxy or VPN; closing Swirl in the app switcher stops it. On Android 14 and later, downloads of a known size run as a data
  transfer job you started, with its own notification, and before that in Swirl's transfer service.
- **From the browser:** **Share › Swirl** takes links on every device, and Safari on the Mac and on iPhone and iPad has **Download
  with Swirl**: in the menu of a link, picture, film or page on the Mac, and as a button for the page that's open. It hands over the
  address and the page it's on, never cookies. Turn it on in Safari's settings under Extensions. Swirl reads the clipboard only when
  you paste.

### Cloud storage
- Download directly to your own storage, without keeping a copy on your device.
- Your device does the downloading and the uploading itself. When the upload is slower, checked pieces wait on your device,
  encrypted, in a buffer you can turn off or size on the Downloads page, so the download keeps its speed until the buffer is
  nearly full and then follows the upload smoothly. On iPhone and iPad, iOS may stop work in the background at any time.
- A torrent's files go side by side where the service takes that (three at once to S3-compatible storage and Azure, two to
  SFTP), so one slow file doesn't hold up the others, as far as the memory on your device leaves room for them.
- While a torrent goes to the cloud, others get the checked pieces that wait on your device on their way, and hear as soon as
  one has left. With **seeding from the cloud** (off unless you turn it on, because services may charge for reading and it
  goes through your connection twice) the transfer doesn't end once everything has arrived: Swirl reads the pieces others ask
  for from the service, checks each one first, and seeds until the transfer's goals are reached, within a monthly limit for
  each connection that you choose and that the settings estimate before you turn it on. Files that changed or were removed
  there, also one replaced by another of the same size, aren't offered anymore, and the transfer says so. "Check Files in
  the Cloud" reads what's there against the torrent and sends again what isn't right, and a torrent whose files are already
  in the folder can use them instead of sending them again. You can play a transfer's files while they're uploaded: from your
  device while they're there, and from the cloud once they've arrived. Adding a private torrent to the cloud says first that
  nothing is given back while seeding from the cloud is off.
- A service that's down is tried again with growing breaks for days, and nothing that arrived is lost. Expired credentials, full
  storage and missing rights wait for you and say what to do. Every transfer shows how far its upload got next to its download.
- Send one download to two clouds at once, or keep it on your device and send a copy to the cloud as well, with a limit of its
  own for uploads to the cloud, which uploaded files, copies, folders kept in step, web downloads and videos share with the
  transfers. A video that goes to the cloud while it's converted goes on where it stopped after an interruption, where the
  service can do that, and keeps trying for two days; while it waits to try again, its card only says "Waiting".
- **Uploads that go on in the background** — on iPhone and iPad, iOS itself sends your files to S3, R2, Backblaze, Google Cloud
  Storage and Azure, also while the device is locked and after Swirl was closed by the system, and Swirl puts them
  together and checks them when iOS wakes it. When iOS ends a torrent's time in the background, the parts that are ready still
  go. iOS can only do that while cloud traffic goes straight to the internet, not through a proxy and not kept to one network
  such as the VPN, over mobile data only when you've set no limit for it, and closing Swirl in the app switcher stops it.
  On Android 14 and later, uploads run as a data transfer job that has no daily limit. Uploads follow the same conditions as
  transfers, such as Wi-Fi only or only while charging, and a notification says when everything arrived.
- Browse files and play them. The player only fetches the parts it plays.
- In the browser, search every folder inside the one you're in, rename, move, copy to another folder or to another connection,
  and make a link to share, for as long as you choose where the service lets links end. The free space shows where the
  service says it, and each service only offers what it can do. Copies between connections go through your device as
  uploads, and are compared with what arrived like every upload.
- **Keep a folder in step** with a cloud folder, in one direction: from your device to the cloud or the other way, by hand or
  every hour, six hours or day while Swirl is open and the queue's conditions let transfers go. A preview shows what would
  be copied, replaced or left, and only what changed goes. Files are only replaced when you turn that on and say yes, never one
  that changed at the other end, and deletions only follow when you turn that on, to the service's bin where it has one.
- Every file is compared with what was sent, with the service's own checksum where it states one, and shows **Checked**,
  **Size matches** or **Not checked**. One that arrived damaged is deleted and sent again. Nothing that's there is replaced,
  also not a file that appears while yours is on its way: yours gets the next free name.
- Several files and parts go at once, as many as each service takes: more while that makes it faster, fewer when the service
  is busy. When the network or the service is away, uploads try again by themselves for up to two days. Expired credentials, a
  full storage and missing rights are told apart, with what to do.
- **Unfinished uploads** that services keep, and may charge for, are listed and removed with one button: S3's, Azure's and WebDAV's.
- Credentials are encrypted on disk with post-quantum cryptography (ML-KEM-1024 and AES-256-GCM).

| Object storage (with keys you paste) | Servers (address and password) |
| --- | --- |
| Amazon S3, Backblaze B2, Cloudflare R2, Google Cloud Storage, Azure Blob Storage | SFTP, FTP and FTPS, WebDAV, SMB |

- **Box and OneDrive** are gone from Swirl, since both only let in apps that are registered with them. A connection to one of them
  that an earlier version saved still opens: it's shown as no longer supported and can only be removed, and Swirl never contacts
  the service. A transfer that was set to send there stops and says so.

- **SMB** reaches shared folders on computers and NAS devices at home, with Swirl's own client: SMB 2 and 3, signed in with
  NTLMv2, every message signed, and encrypted whenever the server has SMB 3. You can require encryption, and a guest share
  without a password is only used when you choose it. Files are written as ".part" until they're complete, continue after an
  interruption, and their size is compared. SMB is meant for the home network: from elsewhere, connect through a VPN.
- **WebDAV** reaches Nextcloud, ownCloud and most NAS devices. For Nextcloud and ownCloud the server's address is enough, and
  an app password from their security settings. Files go to them in parts that continue after an interruption, and Nextcloud's
  own checksum of each part and of the whole file is compared. Other servers get each file in one go, under a name that ends
  in ".part" until it's complete, and an interrupted one starts again. A NAS's own certificate is only used after you've
  confirmed its fingerprint, and plain http only within your own network, with a warning first.
- **FTP and FTPS** go through libcurl on every device, with TLS 1.3 on iPhones, iPads and Android (1.2 on the Mac, and with
  servers that refuse 1.3 for the files), and the encrypted session
  continued for the files, as most servers insist on. Swirl asks before it sends a password over FTP without encryption.
- **Encryption before uploading**, a switch for each connection: Swirl encrypts the contents and names of files on your device,
  so the service sees neither, in rclone's crypt format (XSalsa20-Poly1305 in chunks of 64 KiB, names with EME and AES-256, keys
  from scrypt). rclone reads what Swirl uploads with a crypt remote that has the same passwords and settings, and Swirl reads
  what rclone uploaded. Names can be encrypted, obfuscated or left as they are, folder names too or not, in a folder of their
  own at the service. Playing, seeking, continuing uploads, renaming, moving and searching work as before. The passwords stay
  in the encrypted store, and nobody can help if they're lost. The service still sees how large the files are, how many there
  are and how folders are nested.

### Made for macOS
- **Liquid Glass interface** with Light Mode, Dark Mode and Increase Contrast.
- **Dock and menu bar** — the Dock icon fills up as transfers progress, and a menu bar item shows them at
  a glance.
- **Live Activity** — a ring in the menu bar with the progress; point at it for the time left, click it for more.
- **Awake while it works** — the Mac doesn't fall asleep in the middle of a download, an upload, a sync with the cloud,
  unpacking or moving files, and may again as soon as nothing moves. "When everything is done" waits for the same work. On
  battery only down to a level you choose. Closing the lid still puts it to sleep.
- **Keeps working after you quit, if you like** — with "Keep working in the background" on (Settings › General), transfers,
  feeds, watched folders and uploads go on without a window from login to logout, with nothing in the Dock or the menu bar.
  Opening Swirl takes everything back in a few seconds. System Settings › General › Login Items & Extensions shows it, and
  switches it off.
- **Remote control, if you turn it on** (Settings › Remote Control) — pair an iPhone, iPad or another Mac with a QR code or an
  eight-digit code, and choose for each one whether it may only look, add, control transfers or manage everything. Only paired
  devices get in, over TLS 1.3, and at first only from your home network; from outside, Tailscale is the safe way. Remove a
  device and it's out at once. Videos, trackers and peers that a device which doesn't manage names have to be on the internet:
  it can't have the server visit itself or your home network, by a name or a redirect either. On Android, Settings › Remote Control pairs the phone with a Mac or Swirl Server from Android 12 on,
  by the code or the QR code's link, which the system's camera opens, and a switch above
  the transfers shows this phone or a server, with the same screens. On the Mac, iPhone and iPad, the switch is at the top of the
  sidebar or the Transfers tab: pair by typing the server's code, by scanning its QR code on iPhone and iPad, or by pasting its
  pairing link on the Mac, and its transfers show with the same
  list, cards, menus and details. Its feeds and their rules, videos and songs, web downloads, cloud connections and uploads, its
  categories, unfinished uploads and folders kept in step, and its settings show on the same pages too, on every system, and its files,
  videos and cloud files play here with seeking, read through the connection, also a video it's still converting. On the Mac, iPhone,
  iPad and Android, so do its own pages: its time plans and conditions, its route with the Test, its watched folders, its backups and moving
  in from another app there, its bans, blocklists and extra trackers, its history and its diagnostics report, as far as your rights there
  allow; on Android, the page of the phone's network and battery stays the phone's own. A backup made from
  another device always has a password, and the proxy's password goes to the server and is never shown again. What a device
  can't play as it is, or a smaller quality for a slow or mobile network, the server converts while it plays, in the quality chosen
  in the player: Swirl Server, and a Mac with remote control on, also videos and songs that have finished downloading there. Its cloud
  connections are browsed, searched, renamed, moved, copied and shared there as far as their service and your rights allow, and what
  you add can go straight into one of them. A device
  that manages the server sees the others paired with it, when each was last used, and removes them, and adds, changes and tests the
  server's cloud connections with the same forms, whose passwords and keys stay on the server; what
  finishes there tells you while Swirl is open. What you change shows at once and goes back if the server says no, its last state shows right
  away when it can't be reached, marked with how old it is, and "Send To" hands a transfer to another of your Swirls, with its torrent
  file and how it runs, and keeps seeding it until the server has it. How each
  device looks and tells, and its own folders, stay on each device.
- **Notifications, Shortcuts, widgets and Control Center controls**, for this device or a paired server: each widget and control
  shows what Swirl shows, this device or the server you choose for it, with only the buttons that device may use there, and
  Shortcuts pause, resume, add a magnet link, switch the speed limits and tell what's running on either. A server that isn't
  shown is as of when it last was, and says so. The Live Activity follows the shown server while Swirl reaches it, the Share
  sheet asks where a torrent goes, and on Android the widgets, Quick Settings tiles and shortcuts do the same.
- **11 languages** — English, German, Spanish, French, Hindi, Italian, Japanese, Korean, Brazilian
  Portuguese, Russian and Simplified Chinese.

### Made for phones and tablets
- **What the Mac app does**, laid out for touch, apart from what a phone's system doesn't allow, which the app says where it
  matters (Docs/MOBILE.md lists it): swipe a transfer, hold it for more, or drag two fingers down
  the list to select.
- **iPhone and iPad** — Liquid Glass, Live Activities on the Lock Screen and in the Dynamic Island, widgets, Control
  Center controls and Shortcuts.
- **Android** — the same look as on the iPhone, or Material You in the colours of your wallpaper if you turn it on, a live update on the lock screen and in the status bar, widgets
  and Quick Settings tiles. With Material You, the app icon has the colours of your wallpaper, too.
- **Haptics** that answer your touch, with a strength and kinds you choose.
- **Awake only while it works** — on Android, transfers go on with the screen off while data moves, and the phone sleeps
  again when nothing does. On iPhone and iPad, the screen can stay on while something moves.

## Install

Every [release](https://github.com/yash1511-bogam/Swirl/releases/latest) has the same version of Swirl for each system,
with a SHA-256 checksum for each file.

### Mac
You need Apple silicon (M1 or later) and macOS 26 or later. Intel Macs aren't supported.

1. Download the file that ends in `.dmg`.
2. Open it and drag Swirl into Applications.
3. Open Swirl. These builds aren't notarized by Apple, so macOS blocks the first launch. Go to
   **System Settings › Privacy & Security** and click **Open Anyway**. You only need to do this once.

**Updates** — Swirl looks for new versions when it opens and every hour after that. When there is one, it
appears at the bottom of the sidebar. Click **Update…**: it shows how much has arrived, and then asks whether to install it
and open again. Choose **Later** and it's installed when you quit. Every update's signature is checked first.

### Android
You need Android 10 or later and a 64-bit phone, which almost all are.

1. Download the file that ends in `.apk` on your phone, and open it.
2. Android asks whether your browser may install apps. Allow it, then tap **Install**.

**Updates** — Swirl tells you in Settings when there's a new version. Tap **Update…**: it shows how much has arrived, checks the
file, and then Android asks whether to install it. The first time, Android also asks you to allow Swirl to install apps. It
only accepts a version that's signed with the same key as the one you have.

### iPhone and iPad
You need iOS 26 or later. Apple only lets an iPhone open apps that are signed for it, so the file in the release has to be
signed with your own Apple Account:

1. Download the file that ends in `.ipa`.
2. Install it with [AltStore](https://altstore.io) or [Sideloadly](https://sideloadly.io). With a free account it has to be
   renewed every 7 days, which they can do for you.

With Xcode you can also [build it](#build-from-source) and run it on your iPhone.

### Linux server
**Swirl Server** is Swirl without windows, for a computer that's always on: a home server, a NAS or a rented server with Linux on
x86_64 or arm64. You control it from Swirl on your other devices, from any browser, or with the command `swirl`.

There are two ways to install it. Take the first one unless you'd rather not use Docker.

| | Works on |
| --- | --- |
| **1. With Docker** | Every Linux with [Docker](https://docs.docker.com/engine/install/), and NAS devices that run containers |
| **2. As a system service** | Ubuntu 22.04 and 24.04, Debian 12 and 13, Fedora 45. Not Ubuntu 26.04, which no longer has a library it needs: use Docker there |

#### 1. With Docker
Put in your server's own address instead of `192.168.1.20` (`hostname -I` shows it), and run this on the server:

```sh
address=192.168.1.20

sudo mkdir -p /srv/swirl/data /srv/swirl/downloads
sudo tee /srv/swirl/server.toml > /dev/null <<END
[server]
data = "/data"
downloads = "/downloads"
cache = "/data/cache"

[keys]
file = "/data/keys/vault.key"

[remote]
enabled = true
addresses = ["$address:7443"]

[web]
enabled = true
names = ["$address"]
END
sudo chown -R 10001:10001 /srv/swirl

sudo docker run -d --name swirl --restart unless-stopped --read-only --tmpfs /tmp \
  -v /srv/swirl/data:/data -v /srv/swirl/downloads:/downloads \
  -v /srv/swirl/server.toml:/etc/swirl/server.toml:ro \
  -p 51413:51413 -p 51413:51413/udp -p 7443:7443 -p 7444:7444 \
  ghcr.io/yash1511-bogam/swirl-server:latest
```

Your downloads are in `/srv/swirl/downloads`. `sudo docker logs swirl` shows what the server says. Go on with
[Connect to your server](#connect-to-your-server).

#### 2. As a system service
First what it needs from the system. On Ubuntu and Debian:

```sh
sudo apt update && sudo apt install -y curl libcurl4 libxml2 libssl3 ffmpeg
```

On Fedora 45:

```sh
sudo dnf install -y curl libcurl libxml2_2.13 openssl3-libs
sudo dnf install -y ffmpeg-free
```

FFmpeg is for converting video and audio. Everything else works without it, and you can add it later.

Then download the newest version, check it and install it:

```sh
latest=$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/yash1511-bogam/Swirl/releases/latest)
name=swirl-server-${latest##*/v}-linux-$(uname -m | sed s/aarch64/arm64/)
curl -fLO "${latest/tag/download}/$name.tar.gz"
curl -fLO "${latest/tag/download}/$name.tar.gz.sha256"
sha256sum -c "$name.tar.gz.sha256" && tar -xzf "$name.tar.gz" && sudo "./$name/install.sh"
```

Turn on the web page and the control from your devices, and start it:

```sh
sudo sed -i -e '/^\[remote\]/,/^\[/ s/^#enabled = true/enabled = true/' \
  -e '/^\[web\]/,/^\[/ s/^#enabled = true/enabled = true/' /etc/swirl/server.toml
sudo systemctl enable --now swirl
```

Your downloads are in `/var/lib/swirl/downloads`, the settings in `/etc/swirl/server.toml`. `sudo journalctl -u swirl` shows what
the server says.

#### Connect to your server
Each command shows a QR code, a link or eight digits, which work once and for five minutes.

| To connect | With Docker | As a system service |
| --- | --- | --- |
| **A browser** | `sudo docker exec swirl swirl-server invite owner --rights manage` | `sudo -u swirl /opt/swirl/current/bin/swirl-server invite owner --rights manage` |
| **Swirl on a phone, tablet or Mac** | `sudo docker exec -it swirl swirl-server pair` | `sudo -u swirl /opt/swirl/current/bin/swirl-server pair` |

- **Browser:** open the link. The server makes its own certificate, so the browser warns you the first time; go on anyway. Then
  choose a password and scan the code with an authenticator app.
- **Swirl:** point the camera of the phone or tablet at the QR code. Or type the address and the digits: on iPhone and iPad, tap
  **This iPhone** or **This iPad** at the top of Transfers, on the Mac click **This Mac** at the top of the sidebar, and choose
  **Pair with a Server…**. On Android, it's **Settings › Remote Control › Add a Server…**.
- **Terminal:** `sudo swirl status` and `sudo swirl add <link>` work on the server itself, with Docker as `sudo docker exec swirl swirl status`.

`--rights manage` also lets a browser change the settings. Without it, it can add and control downloads.

#### If it doesn't connect
- **Firewall:** let your home network reach ports 7443 and 7444, and everyone reach 51413. With ufw:
  ```sh
  sudo ufw allow from 192.168.0.0/16 to any port 7443,7444 proto tcp
  sudo ufw allow 51413
  ```
- **A rented server, or from outside your home:** Swirl only answers your home network unless you say otherwise. The safe way is
  [Tailscale](https://tailscale.com) on the server and on your devices: add `reach = "homeAndVPN"` under `[remote]`, use the
  server's Tailscale address in the steps above, and start the server again.

#### Updating and removing
| | With Docker | As a system service |
| --- | --- | --- |
| **Update** | `sudo docker pull ghcr.io/yash1511-bogam/swirl-server:latest`, `sudo docker rm -f swirl`, then the `docker run` from above | Download and install the newest version as above. `sudo /opt/swirl/current/install.sh rollback` goes back |
| **Remove** | `sudo docker rm -f swirl` | `sudo systemctl disable --now swirl` |

Your downloads and settings stay both times. Everything else, such as several people, HTTPS with a name of your own and every
setting, is in [Swirl Server](Docs/SERVER.md).

#### What it can do
It keeps downloading, seeding and uploading to the cloud while your phone is off, with transfers, folders, limits and space of their
own for each person, a status address with numbers for Prometheus, and films that play on other devices while they download. The
apps control it from the home network or through Tailscale, each person's devices with rights of their own.

Programs made for **Transmission or qBittorrent**, such as Sonarr, Radarr, browser extensions and phone apps, can control Swirl
Server too, through the same interfaces those clients have. They're off until you turn them on, answer only your home network
or an HTTPS address you set up in front, always want a password, and may add and control transfers but never manage the server.
The command line **`swirl`** lists, adds, pauses, resumes and removes transfers, changes speed limits, categories, feeds and
settings, makes and restores backups, moves in transfers from qBittorrent, Transmission, Deluge and µTorrent, sets the proxy's
password without it ever being an argument, adds, changes, tests and removes the server's cloud connections, asking for their
passwords and keys without showing them, and pairs devices, on the server itself or from a Linux computer or Mac paired with it,
with `--json` for scripts. It comes with Swirl Server's packages and image, and inside the Mac app.

Any other device gets **Swirl's web page** from the server (`Server/Web`): transfers with sorting, filters, search and several
chosen at once; adding magnet links, torrent files and links from the web; each transfer's details with files, peers, trackers,
web seeds, pieces and its activity; feeds with their rules and a live preview; video and audio; the cloud; playing files in the
browser, which the server converts where the browser can't play them as they are, finished ones too; the settings a device may change,
with the server's own pages for its time plans, route, watched folders, backups, bans and blocklists, statistics and diagnostics
report; and the paired devices and cloud connections for those who manage. It signs in with a passkey, or a
password and a code from an authenticator app, loads nothing from other addresses, can be installed like an app, works with the
keyboard and screen readers, and speaks the 11 languages. It shows the last known state at once while it connects, and what you
change at once, taken back if the server says no. Turn it on with `[web]` in the settings file, and invite a browser with
`swirl-server invite <name>`, or from a device that manages: a link and a code that work once, for five minutes. Each browser
is a device in the list, with its own rights, and removing it signs it out at once ([The web page](Docs/SERVER.md#the-web-page)).

## Security

Whatever comes from peers, trackers, feeds and links can be made to do harm, so Swirl doesn't trust any of it.

- **Everything is checked** — no piece of a download counts before its hash is right, and unusual torrents, links and files can't
  crash the app or fill its memory. Pieces are checked a megabyte at a time, so one of 256 MB takes no more memory than one of 16 KB.
- **Memory has a limit** — what's on its way to the cloud or to peers shares one budget: 96 MB on a phone, 192 MB on a tablet,
  384 MB on a Mac, or less when the system has little left. A transfer to the cloud starts once there's room for it, and when
  the system runs short of memory, Swirl gives back what it can. Pieces too large for memory are never held there whole: they
  wait on the device, encrypted, until they're checked, or pass a block at a time, each block checked by itself, so torrents
  with pieces of 256 MB reach the cloud from a phone too.
- **Few rights** — on a Mac, FFmpeg and scripts from websites each run in a sandbox of their own. On Android, FFmpeg and yt-dlp run
  in processes that Android isolates, one for each job, without the app's files, its saved passwords or a network of their own:
  yt-dlp gets only its download's files and connections to Swirl's relay, and scripts from websites run in Android's JavaScript
  sandbox. On Swirl Server, a guard of Swirl's starts yt-dlp, FFmpeg and QuickJS with the kernel's limits (Landlock, seccomp, no
  new privileges): only their own download's folder, and the web only through Swirl's relay, or no network at all. Older kernels
  hold less: before Linux 5.13 they can read what the server's user can, and before 6.7 yt-dlp and FFmpeg can reach the web past
  the relay ([threat model](Docs/SECURITY-MODEL.md)).
- **A lock if you want one** — on the Privacy page, Swirl can ask for Face ID, Touch ID, a fingerprint or the device's code before
  it shows anything: it covers Swirl's own screens, while notifications, widgets and the Live Activity stay visible, and on Android
  the player too. Its library and buffers are kept with the system's file protection and out of iCloud and Android backups,
  unless you include the library in the iPhone's or iPad's backups on the Privacy page.
- **Players only on this device** — the servers that hand a film to a player listen only on this device, and every address has a
  random part for that one file, new at each start, that other apps can't guess.
- **Your files stay yours** — a download never replaces a file with the same name, and deleting one only deletes what it downloaded.
- **Strangers can't keep Swirl busy** — encrypted connections that are started and never finished are let go after a few
  kilobytes and 10 seconds, and Swirl computes their keys only so often, so a crowd of them can't slow it down or keep it from
  its own peers.
- **Your keys stay on your device** — they're encrypted, and a new SFTP server, or a WebDAV server with a certificate of its own,
  is only used after you've confirmed its fingerprint. You can paste the one you were given and Swirl compares them. For SFTP,
  Swirl can also make a key in your device's Secure Enclave or Keystore that never leaves it, sign in with OpenSSH certificates,
  trust servers whose host certificate an authority you added signed, answer a server's second factor such as a one-time code,
  and reach a server through another one, each with its own key checked. An SFTP
  server whose key changed is stopped before anything is sent, with what that can mean, and keys it announces ahead are learned.
- **Signed updates, never older ones** — the Mac and Android apps only install a version with Swirl's own signature, and no app takes
  a version that isn't newer than the one you have. Every release lists everything inside it, with versions, licences and checksums,
  and carries a signed proof of where it was built, which `gh attestation verify` checks. The build tools are pinned by checksum.
- **Nothing about you in logs** — what Swirl writes to the system's log, and what a crash report says, has no names, addresses,
  links or passwords.
- **Help without giving yourself away** — when you ask someone for help, the Advanced page or Help makes a diagnostics report: the
  app's version, the system, the settings, the memory Swirl uses, why transfers wait, the network and the kinds of recent errors.
  You see all of it before you share it yourself, it has no names, addresses or links, and Swirl never sends it.

What Swirl protects, from whom, and what it can't prevent, such as peers and trackers seeing your IP address, is in the
[threat model](Docs/SECURITY-MODEL.md). No independent experts have examined Swirl's security yet. To report a problem, see
[SECURITY.md](SECURITY.md).

## Build from source

You need Xcode 27.2 or later. Clone the repository, open the project and run the **Swirl** scheme:

```sh
git clone https://github.com/yash1511-bogam/Swirl.git
cd Swirl
open Swirl.xcodeproj
```

The first build also prepares FFmpeg, yt-dlp and QuickJS, which takes about five minutes, once.

**iPhone and iPad** — run `Scripts/mobile-tools/prepare.sh ios` (or `sim` for the simulator) once, then open
`iOS/Swirl.xcodeproj`, choose your team and run it. See [`iOS/README.md`](iOS/README.md).

**Android** — run `Scripts/setup-android-build.sh`, `Scripts/mobile-tools/prepare.sh android` and `Android/Bridge/build.sh` once,
then `./gradlew :app:installDebug` in `Android`. See [`Android/README.md`](Android/README.md).

**Linux** — the engine, the shared model and the bridge's calls build with Swift 6.4.4 on Linux (x86_64 and arm64), and so does
Swirl Server: `swift build --package-path Server`, or `docker buildx build -f Server/Dockerfile .` for its image. See
[`Docs/BUILDING.md`](Docs/BUILDING.md#linux).

To run the tests:

```sh
cd Packages/TorrentKit
xcodebuild test -scheme TorrentKit-Package -destination platform=macOS,arch=arm64
```

## Project structure

| Folder | Contents |
| --- | --- |
| `App` | The Mac app: its interface and the parts that connect to macOS |
| `iOS` | The app for iPhone and iPad, with its widgets, Share sheet and Safari extension |
| `Android` | The app for Android, and the bridge between it and the engine |
| `Server` | Swirl Server for Linux: the program, its service and its container image; `Server/Web` is the web page it offers browsers |
| `Packages/TorrentKit` | The torrent engine, media downloads and cloud storage, with their tests |
| `Media Service` | The separate process that runs yt-dlp and FFmpeg |
| `Background` | The launchd job that runs Swirl without windows, for "Keep working in the background" |
| `Widget Extension` | Widgets and Control Center controls |
| `Share Extension` | Swirl in the Mac's Share menu |
| `Safari Extension`, `Safari Web Extension` | "Download with Swirl" in Safari, on the Mac and on iPhone and iPad |
| `Shared` | Code that the apps share with their widgets and extensions |
| `Scripts` | Building, packaging and releasing |
| `Store Pictures` | The pictures for the App Store and Google Play, by store and device |

## Contributing

Issues and pull requests are welcome. For something larger, open an issue first, so we can agree on how it should work.

- Every pull request needs the owner's approval before it's merged, and again after new commits.
- Workflows from forks only run once they've been approved.
- Everything that reaches `main` is released to all three systems, so please run the tests first and keep each change small.

## Documentation

- [Architecture](Docs/ARCHITECTURE.md) — how the engine, interface and services fit together
- [iPhone, iPad and Android](Docs/MOBILE.md) — what the phone apps do, how they feel and how they talk to the engine
- [Building and testing](Docs/BUILDING.md) — requirements, tests, debugging and profiling
- [Compatibility](Docs/COMPATIBILITY.md) — how Swirl is tested with qBittorrent, Transmission, Deluge, rTorrent, BiglyBT and aria2, and the results once a run has taken place
- [Performance](Docs/PERFORMANCE.md) — the speed and costs Swirl aims for, beside qBittorrent and Transmission, and how to measure them; nothing is measured yet
- [Swirl Server](Docs/SERVER.md) — installing, configuring, monitoring, updating and going back, for whoever runs one
- [Remote control](Docs/REMOTE.md) — how devices pair with a Mac or a Swirl server, prove who they are and talk to it, and how the apps show a server's transfers
- [Threat model](Docs/SECURITY-MODEL.md) — what Swirl protects, from whom, and what it can't prevent
- [Releasing](Docs/RELEASE.md) — signing, notarization, updates and automatic builds

## Acknowledgements

What Swirl may be used for, and what it does with your data, is in the app under **Settings › Legal** and in
[`App/Resources/Legal`](App/Resources/Legal), in all of its languages. You alone are responsible for what you download and share.

Swirl includes these open-source projects. Their licences are in the app under **Settings › Open Source**
and in [`App/Resources/Licenses`](App/Resources/Licenses).

- [Sparkle](https://sparkle-project.org) — app updates
- [yt-dlp](https://github.com/yt-dlp/yt-dlp) — video and audio from websites
- [FFmpeg](https://ffmpeg.org) — media conversion
- [QuickJS](https://github.com/quickjs-ng/quickjs) — the JavaScript engine yt-dlp uses

The pictures show stills from *Big Buck Bunny* (© Blender Foundation, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/)), *Sprite Fright* and
*Spring* (© Blender Foundation, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)).

## Responsible use

Only download and share content you have the right to, and follow the terms of the sites and services you use.
