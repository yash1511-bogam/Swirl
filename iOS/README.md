# Swirl for iPhone and iPad

Open `Swirl.xcodeproj` with Xcode 27.2 or later. It needs iOS 26. The engine is `../Packages/TorrentKit`, and the stores
are the Mac app's own (`../App/Model`), with `#if os(macOS)` where the systems differ.

| Folder | What's in it |
| --- | --- |
| `App/Feel` | Springs, haptics, press style, pans and swipe rows. Everything that moves uses these. |
| `App/Look` | Colours, cards, the progress dial and other pieces. |
| `App/Store` | What only a phone has: `Navigator`, `PhoneSettings`, and stores the Mac keeps beside AppKit views. |
| `App/Transfers`, `Detail`, `Add`, `Media`, `Cloud`, `Feeds`, `Categories`, `Backup`, `Settings`, `Player`, `Welcome` | The screens. |
| `App/Remote` | A paired server's screens: pairing with the camera or the code, its devices and folders. |
| `App/Integration` | Live Activity, background time, background uploads and downloads, notifications, widgets' data, Wi-Fi and battery conditions, updates. |
| `Widgets` | Home and Lock Screen widgets, Control Center controls, the Live Activity and Dynamic Island. |
| `Share` | The Share sheet. It leaves things in the App Group (`Shared/SharedInbox.swift`), and the app takes them. |
| `Safari` | Safari's "Download with Swirl" button: the target's `Info.plist` and words. Its script and handler are the Mac's (`../Safari Web Extension`, `../Safari Extension/SafariWebExtensionHandler.swift`), and it leaves the page in the App Group too. |
| `Tools` | yt-dlp and FFmpeg inside the app. |
| `UITests` | Real touches on the simulator, with sample data. |

**Looking at a screen.** Debug builds take launch arguments (`App/Developer/Demo.swift`):

```sh
xcrun simctl launch booted app.bitrig.swirl.ios -demo -screen detail -section files -dark
```

**iPhones that fold.** `App/Look/Fold.swift` knows where the display bends, on which side the clock and the tabs are, and when two
columns fit. `FoldTests` opens, bends and closes the simulator on every main screen. It needs Xcode 27.3, the first one that can move
the hinge, and an iPhone Duo.

**The row at the bottom.** Except on a phone that's held upright, everything at the bottom of a page is one row, 52 points high
(`App/Look/BottomRow.swift`): what's moving, the +, and under an open transfer its buttons. On a closed iPhone that folds, those stand
in the strip beside the page. `LandscapeTests.testRow` and `FoldTests` read the frames, compare them, and write them to
`build/screens/ios/measures.txt`.

**Words.** After adding text, build once: Xcode adds the new keys to `App/Localizable.xcstrings`. Give each of them all 11
languages there; messages of the package and of `../App/Model` are added by hand, marked
`"extractionState" : "manual"`, because Xcode doesn't find them.

**Paths.** iOS moves the app's folder with every update, so `AppContainer` corrects saved paths before the engine starts.
