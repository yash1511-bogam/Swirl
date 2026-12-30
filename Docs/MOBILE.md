# Swirl on iPhone, iPad and Android

One engine, three apps. `Packages/TorrentKit` does the torrents, cloud storage and video downloads on every
platform. Each app has its own interface, made for its own system.

```
iOS/       Swirl for iPhone and iPad: SwiftUI, reuses App/Model and Shared
Android/   Swirl for Android: Jetpack Compose on top of
           Android/Bridge, a Swift library (libSwirlBridge.so) built with the Swift SDK for Android
Packages/TorrentKit   the shared engine
```

Every push to `main` builds and publishes all three apps with the same version: see `RELEASE.md`.

## Feel
Every control behaves like an object.
- **It follows the finger, 1:1.** Rows, sheets, cards, the tab bar's lens and the player move with the touch, from
  wherever they are. Nothing waits for a gesture to finish before it moves.
- **It has weight.** Motion is a spring that starts with the finger's velocity. Bigger things are slower and heavier.
  No fixed-duration easing for anything a person moves. Any motion can be caught and reversed halfway.
- **It resists, then gives.** Past an edge things stretch with increasing resistance and come back. A swipe action
  clicks when it's armed and clicks back when it isn't.
- **It answers the touch.** Pressing sinks (scale 0.97) and lights the glass under the finger. Haptics match what
  happens: a light tick for a detent, a soft thud for landing, success or failure when something ends.
- **It's personal.** The welcome uses the time of day and what's going on ("Two downloads finished while you were away").
  Swipe actions, the first tab and haptics can be chosen in Settings.
- **It's considerate.** With Reduce Motion things fade instead of moving. Targets are at least 44 pt / 48 dp. Text
  follows the system size, and every control has a name for VoiceOver and TalkBack.

### Haptics
Settings has a **Haptics** page: on or off, a strength (Subtle, Standard, Strong) that's felt the moment it's chosen, and a
switch for each kind, which are Controls, Gestures and Results. Every row can be tried by touching it. A device that can't vibrate, such as an
iPad, doesn't show the page. On an iPhone the phone's own setting always wins. On Android it doesn't: many phones have touch feedback off, and Swirl would be silent
without a word. So it plays as media, for which only Battery Saver and the phone's strength for media count, with what the motor has: its clicks, its effects, or plain pushes.

| Kind | When | Feels like |
| --- | --- | --- |
| Controls | another tab, segment, chip or filter; a slider or time passing a step; a switch | a light tick |
| Gestures | a swipe or pull that's armed, and no longer; something lifted; a row changing places; something dropped or a sheet landing | click, softer click, lift, tick, thud |
| Results | added, finished, copied, connected; a mistake or failure; before something that can't be undone | success, failure, warning |

- One touch gives one answer. A system control that already has its own gets none from us.
- It happens with what's seen, at the same moment, and it's prepared when the finger comes down, so it's never late.
- Never for scrolling, for values that change by themselves, for opening a screen, or while the app isn't in front. Several things finishing
  together are felt once.

### Spacing
One scale everywhere: 4, 8, 12, 16, 20, 24. Content starts right below its title and ends right above the tab bar and capsule, with
only the safe area between. No empty bands, double insets, rows that are taller than what's in them, or cards of different widths on one screen.
Empty states are centred in the space that's really free. Checked on a small phone, a large one and a tablet, in light and dark.

## Look
Liquid glass on both: a translucent, refracting layer for what floats (tab bar, action capsule, sheets, menus), over
plain content. Glass never sits on glass, and never behind long text. iOS uses the system's own glass. Android draws it
with a shader (blur, edge refraction, highlight that follows the device's tilt) from Android 13, with plain blur on 12
and a solid tint before that or with reduced transparency.
Colours: the accent for downloads, green for uploads and seeding, purple for checking, orange for warnings, red for errors.
The mark is the six layered arrows (`Shared/LayeredArrow.swift`), also as the filling progress icon.

### Two looks on Android
The app looks the way it does on an iPhone and iPad (`ui/theme/Look.kt`): the same colours, text styles, cards, rows and bars, with Inter in place of the
iPhone's typeface, which only Apple's devices may use. In Settings › Appearance, and on the last card of the welcome, it can be changed to **Material You**
on Android 12 and later (`isMaterial`): colours from the wallpaper, Material 3 Expressive controls, and settings in grouped rounded containers.

Pages don't have to know which one it is. They use the controls in `ui/parts`, which have Material's names and both looks: `Controls.kt` (buttons, chips,
menus, alerts, fields), `Group.kt` (cards and rows) and `Pages.kt` (titles and sheets). In both looks:
- progress bars and rings are Material's wavy ones, which move while something is being downloaded;
- predictive back, edge to edge, per-app language, a themed (monochrome) launcher icon, and notifications in the system's own templates. The arrow on a
  notification's progress points the way the bar goes;
- widgets follow the look that's chosen in the app.
- the app icon has the colours of the wallpaper with Material You (`AppIcon.kt`): each of the two icons belongs to a name of its own for the same
  activity in the manifest. It changes when the app is left, since some home screens close an app whose icon changes.

### Foldables
Nothing asks which device it is or which way it's turned: only how large the window is, and where a fold runs through it. The shapes it's made for,
in the units of each system:

| Shape | Such as | Window | What it gets |
| --- | --- | --- | --- |
| Tall outside, or an open flip phone | Galaxy Z Fold8 Ultra, Z Flip8, Pixel 11 Pro Fold | 360–446 × 840–1047 | the phone's layout |
| Wide outside | Galaxy Z Fold8, iPhone Duo | 445–482 × 652–751 | the phone's layout; on its side, low tabs |
| Nearly square inside | Z Fold8 Ultra, Z Fold7, Pixel 11 Pro Fold, OnePlus and Oppo, Honor, Vivo, Motorola | 744–881 × 827–954 | a transfer beside the list, with the tabs upright in the lower corner |
| Wide inside | Galaxy Z Fold8, iPhone Duo | 933 × 704, 951 × 669 | the same; upright, one page at a time |
| Folds twice | Galaxy Z TriFold | 1080 × 792 | the sidebar, the list and the transfer on a part each |
| Outside of a flip phone | Z Flip8, Razr | about 350–495 each way | the phone's layout with a low tab bar |

On Android (`ui/theme/Folds.kt`, with Jetpack WindowManager):
- the list and the transfer beside it meet exactly on the fold;
- the tabs are an upright bar in the lower corner on the side of the hand, and everything else at the bottom is one row beside them, described below. The player's
  buttons are low in the second half. Nothing that's touched is on the fold or nearer than 24 dp to it;
- where everything goes is worked out in one place that knows only sizes, folds and the hand (`ui/shell/Plan.kt`), so it can be tested without a device;
- standing like a laptop, dialogs open below the fold, and the player shows the film above it and everything that's touched below it. Held like a book, dialogs and sheets open on the second page;
- folding, turning and resizing keep the open page, how far it was scrolled, what was typed, and the film's position, because the activity isn't started
  again for them;
- everything that's touched is at least 48 dp large (44 pt on the iPhone).

On the iPhone Duo (`iOS/App/Look/Fold.swift`, `TwoSides.swift`) the same holds. The system puts the tabs beside the camera. Where that isn't the side of the hand,
they're in our row instead; with the camera at the bottom they stay where iOS has them.

**Half folded**, every page has two sides, on both systems. Like a book: the list on the left and what's chosen in it on the right. Like a laptop: the list above
the fold, and what's chosen, with everything that's touched, below it. If nothing was chosen, the first one opens by itself, so that no side is empty.

**The hand.** The tabs and the buttons used most are at the lower right, whichever way the device is turned. "Left-Handed Mode" (Settings, Gestures, only on
devices that fold) mirrors that. It's about the hand and not about the language, so Arabic and Hebrew don't change it.

### The row at the bottom
There's only ever one, never a bar above another (`iOS/App/Look/BottomRow.swift`, `ui/shell/BottomRow.kt`):
- everything in it is 52 high (48 on the Mac), round buttons are 52 wide, with 8 between them and 16 to the edges;
- under the list are the speeds and the + button; under a transfer beside it are that transfer's buttons;
- a transfer's buttons are, towards the hand: remove, share, verify, files, pause. So the thumb finds Pause, and Remove is the furthest away;
- cards in a grid are all the same size, whatever they say. What doesn't fit on their one line of details is left out, least important first.

### StandBy
What's shown while the phone charges on its side, or stands half open, is made for a dark room (`Night` in `iOS/Widgets/TransferActivityWidget.swift`): black, with
warm amber and cream, no blue and no green, dimmer still when the system asks for it, and large enough to read from a bed.
- There are three widgets for it: transfers, speeds and the time that remains (`MoreWidgets.swift`). They follow the colour that's chosen in StandBy. With
  "Smart Rotate" on in a stack, iOS brings Swirl's forward while something moves.
- The Live Activity comes by itself as soon as something moves, small in the corner. Touching it opens the large page. On the inner display of an iPhone Duo, iOS
  draws a grey panel behind that page. It's the same whatever the app asks for (41, 41, 41 with four different backgrounds), so it can't be changed.
- The simulator opens StandBy only half open and upright: `xcrun devicectl device settings standby --show`.

## Navigation
Tabs: **Transfers · Video & Audio · Cloud · Feeds · Settings**, with a round + button that opens into its choices.
iPad and large Android screens use a sidebar. A capsule above the tab bar shows total speeds and progress while something
moves; it opens into the session overview, and into actions while selecting.

## Everything the Mac app has
| Mac | iPhone and iPad | Android |
| --- | --- | --- |
| Transfers table, columns, sort, search | Cards or compact rows; sort menu; pull down to search | the same |
| Filters, labels, trackers (sidebar) | Filter chips and a filter sheet with counts; iPad sidebar | the same |
| Context menu, shortcuts, multiple selection | Swipe, long-press menu, two-finger drag to select, action capsule | swipe, long press to select, action capsule |
| Add torrent file, magnet link; options before adding (files, priorities, folder, paused, sequential, labels) | + menu, Paste, Share extension, Files, `magnet:` and .torrent | + menu, Paste, share target, `magnet:` and .torrent |
| Resume, pause, stop, force start, resume all, pause all | all | all |
| Verify data, ask trackers, move files, rename, copy magnet link, share, show in Finder → open in Files | all | all |
| Remove, remove and delete data, with confirmation | all | all |
| Priority, limits per transfer, seeding goals, sequential, queue order | all; queue by dragging | the same |
| Create torrent | file or folder | file or folder |
| Inspector: General, Files (tree, priority, rename, play), Peers, Trackers (add, remove), Pieces, Activity (speed chart, events) | full screen page with the same six sections | the same |
| Play while downloading; Open With | player with gestures, Picture in Picture, AirPlay; share/open in | Media3 player with gestures, Picture in Picture; open with |
| Video & Audio: several links, formats, qualities, playlists, thumbnails, play early, pause, retry | all | all |
| Cloud: nine services, add/edit/remove, browse, new folder, delete, play, download target | all | all |
| Feeds: add, filter, auto-download, read state | all | all |
| Settings: every option (see `App/Model/AppSettings.swift`) except the Mac-only ones below | all | all |
| Alternative speeds and schedule | all | all |
| Welcome film and permissions | touch version; plays once | the same |
| Help, open-source licences, 11 languages | all | all |
| Dock progress, menu bar | App badge; Live Activity | Live Update chip |
| Live Activity | Lock Screen, Dynamic Island, StandBy | Live Update (Android 16+): lock screen, status bar chip beside the camera, a bar in the arrow's colours and the icon filling up; a rich progress notification before that |
| Widgets small/medium/large with buttons | + extra large (iPad), Lock Screen accessories, speeds, time remaining; a look of their own in StandBy | Glance: 2×2, 4×2, 4×4, resizable, themed |
| Control Center: alternative speeds, pause all | + resume all, add from clipboard | Quick Settings tiles: the same four |
| Shortcuts | App Intents, Siri, Spotlight, Action button | app shortcuts |
| Notifications: finished, failed, sound | with actions (Play, Open, Share) and thumbnails | channels, the same actions |
| Updates | checks GitHub; hands over to AltStore, SideStore or the release's page | checks GitHub, downloads and verifies in the app; Android asks and installs |
| Sleep, quitting | Continues in the background with a `BGContinuedProcessingTask` while iOS allows | foreground service |

Mac only, with no phone equivalent: windows and their grouping, menu bar item, Dock tile, open at login, sidebar and
inspector toggles, default torrent app (both phones ask by themselves).
Phone only: use mobile data or only Wi-Fi, pause on low battery, haptics, swipe actions, keep the screen on while playing.

## What phones can't do
- iOS suspends apps. A download continues in the background while its `BGContinuedProcessingTask` runs, which iOS may
  end. Then it continues the next time Swirl opens. Seeding only happens while Swirl is open.
- iOS doesn't start other programs, so SSH, curl, Python and FFmpeg run inside the app (`CloudStorage/SecureShell`, `CCurl/ftp.c`, `Scripts/mobile-tools`).

## Android bridge
`app.swirl.bridge.SwirlNative` (Kotlin) ↔ `Android/Bridge` (Swift). All JSON is UTF-8, camelCase; dates are seconds since
1970 (Double), sizes and rates are bytes, enums are the Swift raw values, missing values are left out.

```kotlin
object SwirlNative {
  val isAvailable: Boolean                             // the first use loads the library
  fun start(options: String, listener: Listener)       // {dataDir,cacheDir,downloadDir,caBundle,language,timeZone,libraryDir,strings:{key:value}}
  fun call(method: String, arguments: String): String  // blocks: call off the main thread. {"ok":…} or {"error":{"message":…,"code":…}}
  fun stop()                                           // saves everything, then returns
  interface Listener { fun onEvent(name: String, json: String) } // on a background thread
}
```

**Events** — `update` {torrents:[Torrent],statistics:SessionStatistics,labels:[{name,count}],trackers:[{host,count}]} (at most once a
second) · `completed` {id,name} · `failed` {id,name,message} · `metadata` {id,name} · `media` {items:[MediaItem]} ·
`mediaCompleted` {…MediaItem} ·
`mediaFailed` {id,name,message} · `uploads` {items:[…],finished} · `problem` {title,message} · `creating` {path,progress} · `reveal` {path} · `feeds` {feeds:[Feed],items:{feedID:[FeedItem]},isRefreshing} · `cloud` {accounts:[CloudAccountInfo]} · `settings` {…all settings}

**Types** — `Torrent` is `TorrentSnapshot` plus `isComplete`, `isStalled`. `Details` is `TorrentDetails` with `snapshot`,
`files`, `peers` (plus `flags`), `trackers`, `events`, `speedHistory`, and `pieces` {pieceCount,pieceLength,verified,have:"base64 bitfield",
availability:[Int],downloading:{piece:fraction}}. `CloudAccountInfo` {id,provider,name,added,shown:{field:value}} never has credentials.
`Save` is {folder:"/path"} or {cloud:{account,path}}.

**Methods**
- `app.samples` · `app.network` {available,metered} · `settings.get` · `settings.set` {key:value,…}
- `torrent.inspect` {path}|{base64} → {token,name,totalSize,files:[{index,path,length}],comment,isPrivate,trackers,infoHash}
- `torrent.add` {token,save,paused,sequential,priority,labels,filePriorities:{index:priority},skipHashCheck} → {id} · `torrent.addMagnet` {uri,…same} → {id}
- `torrent.resume|pause|stop|forceStart|recheck|reannounce` {ids} · `torrent.remove` {ids,deleteData} or {ids,deleteFiles} for those in the cloud, too · `torrent.resumeAll|pauseAll`
- `torrent.setLabels` {ids,labels} · `setPriority` {ids,priority} · `setSequential` {ids,on} · `setLimits` {id,download,upload} · `setSeedingGoals` {id,ratio,minutes}
- `torrent.setFilePriorities` {id,priorities} · `rename` {id,name} · `renameFile` {id,index,name} · `move` {id,folder} · `moveInQueue` {ids,to}
- `torrent.addTracker|removeTracker` {id,url} · `addPeer` {id,host,port} · `details` {id} → Details · `streamURL` {id,index} → {url} · `create` {path,format,pieceLength,trackers,comment,isPrivate,output} → {path}
- `feed.add` {url,filter} · `feed.remove|refresh|markAllRead` {id} · `feed.refreshAll` · `feed.setFilter` {id,filter} · `feed.markRead` {feedID,itemID} · `feed.download` {feedID,itemID}
- `cloud.accounts` · `cloud.connect` {id?,provider,name,values} → CloudAccountInfo · `cloud.remove` {id} · `cloud.list` {id,path} → {items} · `cloud.createFolder|delete` {id,path} · `cloud.playURL` {id,path} → {url,type} · `cloud.trust` {id,hostKey} · `cloud.upload` {id,path,files} · `cloud.retryUpload|cancelUpload` {id} · `cloud.stopPlaying` {url}
- `media.info` {url} → MediaInfo · `media.add` {url,info,options,save} · `media.pause|resume|retry|playURL` {id} · `media.remove` {id,deleteFile?} · `media.removeFinished` · `media.cancelLookups`

Debug builds without the library use `DemoEngine`, which implements the same interface with sample data. A release says that its engine is missing.

## What's checked, and how
- **Engine:** its tests on a Mac and on an Android emulator; torrents, FTP and SFTP against real servers.
- **Video & Audio:** whole downloads, pausing, resuming, playing and converting in both apps.
- **Every screen:** by eye, on a small and a large phone, on tablets upright and on their side, in light and dark, in German and at the
  largest text size. `Android/tools/shots.sh` and the launch arguments of the iPhone app make the pictures again.
- **What needs a real phone:** how haptics feel, how long iOS lets downloads go on in the background, and converting with the phone's own
  video hardware. Simulators and emulators have none of these.

## What's shown outside the app

What a widget, a notification or the system's own player says has to be true.

- **Widgets** list torrents, videos and music. On Android they're drawn directly, every two seconds while the home screen can be seen (`Widgets.kt`), and not
  in one of Glance's sessions, which only show what there was when they began. On Apple's devices the system decides how often a widget may be drawn anew, so each
  time it gets the next ten minutes as well: the bars move and the time goes down (`SharedTransferState.timeline`). The app speaks up when something starts, stops
  or finishes, and when what's shown would be noticeably wrong (`WidgetPace`).
- **What's deleted stops playing**, and its notifications go: a file that's open could be read on after it was deleted (`Playing.kt`, `PlayerModel.isListed`,
  `PlayerView`).

## The welcome's cards, and the terms

- The cards of the setup lie on top of each other (`CardStack.swift`, `CardStack.kt`). The one on top follows the finger, leans the way it's pulled and is
  thrown aside. All of them are the same size, and their signs, words and buttons are on the same lines.
- `CardShape` decides what they look like from the room there is: tall on a phone, wide with the sign beside the words where there's more width than height,
  and with larger words and signs on a tablet. On the inner screen of a foldable, the greeting has one side of the fold and the cards the other, as large as
  each other. The outer screen has a small greeting above the cards.
- A finger that starts on a slider or a switch, or a little beside it, never moves the card (`holdsCard`).
- The terms and the privacy policy are in `App/Resources/Legal`, one file for each language, and all apps read the same ones. After a change, change the date in
  every file. `LegalTest.kt` checks that no language has less than the others.

## Known on the iPhone Duo

Seen with iOS 27.3 in the simulator. Neither happens on other iPhones.

- Half folded like a book, the search field above the transfers ends before the cards do. iOS keeps room in that bar for the strip with the tabs, although the open
  transfer is between them. `FieldEdges` sets the margins, but not that room.
- Closed and on its side, the page Settings › Bandwidth doesn't turn back upright. The app is idle: iOS waits for the end of an animation. `FoldTests.testMainScreens`
  shows it, and `TEST_RUNNER_SWIRL_SCREENS=bandwidth` runs only that page.

## Shared from other apps

Swirl is in the share menu for films, songs, web addresses, torrent files and magnet links, on every device.

- A **file** from another app is copied and gets a link of its own kind, `swirl-shared://…` (`SharedMedia.swift`). From then on it's treated like a link from
  the web: it's looked at, its format can be chosen, and the downloader reads it from a server that only this device can reach (`LocalFile`, `CloudPlayback`). The
  copy goes once it's saved, or when nobody wanted it. A name alone isn't enough: the file has to begin like audio or video, or an error says why not.
- **Android** opens the app right away (`AppModel.receive`). The **Mac's** extension does, too. An **iPhone** doesn't let a share extension open its app, so it's added
  at once, and a tap on a notification goes on with it.
