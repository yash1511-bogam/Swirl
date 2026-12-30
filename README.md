<div align="center">

<img src="Docs/Images/store/banner.webp" width="100%" alt="Swirl: torrents, video and music in one place, and straight to your own cloud storage">

# Swirl

**A native BitTorrent client and media downloader for Mac, iPhone, iPad and Android.**

One engine in Swift, and an app made for each system. No Electron, no web views.

[![Latest version](https://img.shields.io/github/v/release/yash1511-bogam/Swirl?label=version&color=d2803a)](https://github.com/yash1511-bogam/Swirl/releases/latest)
[![Build](https://github.com/yash1511-bogam/Swirl/actions/workflows/build.yml/badge.svg)](https://github.com/yash1511-bogam/Swirl/actions/workflows/build.yml)
![macOS 26 or later](https://img.shields.io/badge/macOS-26%20or%20later-1f6feb)
![iOS 26 or later](https://img.shields.io/badge/iOS-26%20or%20later-1f6feb)
![Android 10 or later](https://img.shields.io/badge/Android-10%20or%20later-3ddc84)
![Swift 6](https://img.shields.io/badge/Swift-6-f05138)

### [Download the latest version](https://github.com/yash1511-bogam/Swirl/releases/latest)

[A look inside](#a-look-inside) · [Features](#features) · [Install](#install) · [Security](#security) · [Build from source](#build-from-source) · [Contributing](#contributing)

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
- **Complete protocol support** — BitTorrent v1, v2 and hybrid torrents, magnet links, HTTP(S) and UDP
  trackers, DHT, peer exchange, Local Peer Discovery and encrypted connections.
- **Play while downloading** — start watching before a transfer finishes.
- **Priorities** — Highest, High, Medium and Low, for whole transfers and for single files.
- **Speed limits** — global, per transfer, alternative and on a schedule.
- **Safe restarts** — progress is saved as it goes and recovered after an interruption.
- **RSS feeds** — with rules that download new items automatically.

### Video and audio
- Paste one or more links, then choose a format and a quality the site offers.
- Or choose **Share › Swirl** in any other app, for links as well as for video and audio files.
- **Video** — MP4, MOV, MKV, WebM, AVI and FLV.
- **Audio** — MP3, M4A, AAC, WAV, FLAC, ALAC, Opus and OGG.

### Cloud storage
- Download directly to your own storage, without keeping a copy on your device.
- Browse files and play them. The player only fetches the parts it plays.
- Credentials are encrypted on disk with post-quantum cryptography (ML-KEM-1024 and AES-256-GCM).

| Object storage | Servers | Business drives |
| --- | --- | --- |
| Amazon S3, Backblaze B2, Cloudflare R2, Google Cloud Storage, Azure Blob Storage | SFTP, FTP and FTPS | Box, OneDrive for Business |

### Made for macOS
- **Liquid Glass interface** with Light Mode, Dark Mode and Increase Contrast.
- **Dock and menu bar** — the Dock icon fills up as transfers progress, and a menu bar item shows them at
  a glance.
- **Live Activity** — a ring in the menu bar with the progress; point at it for the time left, click it for more.
- **Notifications, Shortcuts, widgets and Control Center controls.**
- **11 languages** — English, German, Spanish, French, Hindi, Italian, Japanese, Korean, Brazilian
  Portuguese, Russian and Simplified Chinese.

### Made for phones and tablets
- **Everything the Mac app does**, laid out for touch: swipe a transfer, hold it for more, or drag two fingers down
  the list to select.
- **iPhone and iPad** — Liquid Glass, Live Activities on the Lock Screen and in the Dynamic Island, widgets, Control
  Center controls and Shortcuts.
- **Android** — the same look as on the iPhone, or Material You in the colours of your wallpaper if you turn it on, a live update on the lock screen and in the status bar, widgets
  and Quick Settings tiles. With Material You, the app icon has the colours of your wallpaper, too.
- **Haptics** that answer your touch, with a strength and kinds you choose.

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

## Security

Whatever comes from peers, trackers, feeds and links can be made to do harm, so Swirl doesn't trust any of it.

- **Everything is checked** — no piece of a download counts before its hash is right, and unusual torrents, links and files can't
  crash the app or fill its memory.
- **Few rights** — on a Mac, FFmpeg and scripts from websites each run in a sandbox of their own.
- **Your files stay yours** — a download never replaces a file with the same name, and deleting one only deletes what it downloaded.
- **Your keys stay on your device** — they're encrypted, and a new SFTP server is only used after you've confirmed its fingerprint.
- **Signed updates** — the Mac and Android apps only install a version with Swirl's own signature. The build tools are pinned
  by checksum.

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

To run the tests:

```sh
cd Packages/TorrentKit
xcodebuild test -scheme TorrentKit-Package -destination platform=macOS,arch=arm64
```

## Project structure

| Folder | Contents |
| --- | --- |
| `App` | The Mac app: its interface and the parts that connect to macOS |
| `iOS` | The app for iPhone and iPad, with its widgets and Share sheet |
| `Android` | The app for Android, and the bridge between it and the engine |
| `Packages/TorrentKit` | The torrent engine, media downloads and cloud storage, with their tests |
| `Media Service` | The separate process that runs yt-dlp and FFmpeg |
| `Widget Extension` | Widgets and Control Center controls |
| `Share Extension` | Swirl in the Mac's Share menu |
| `Shared` | Code used by both the app and its widgets |
| `Scripts` | Building, packaging and releasing |

## Contributing

Issues and pull requests are welcome. For something larger, open an issue first, so we can agree on how it should work.

- Every pull request needs the owner's approval before it's merged, and again after new commits.
- Workflows from forks only run once they've been approved.
- Everything that reaches `main` is released to all three systems, so please run the tests first and keep each change small.

## Documentation

- [Architecture](Docs/ARCHITECTURE.md) — how the engine, interface and services fit together
- [iPhone, iPad and Android](Docs/MOBILE.md) — what the phone apps do, how they feel and how they talk to the engine
- [Building and testing](Docs/BUILDING.md) — requirements, tests, debugging and profiling
- [Pictures for the stores](Docs/STORE.md) — sizes, rules, words and how to make them again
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
