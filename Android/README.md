# Swirl for Android

Jetpack Compose on top of the same Swift engine as the Mac app. `Docs/MOBILE.md` has the plan, the look and the messages
between the two.

```
app/src/main/kotlin/app/bitrig/swirl/
  engine/    what the engine says, as Kotlin types; engine/demo has sample transfers for trying the app without it, and
             engine/remote is a paired server's engine, which the same screens show
  store/     the engine, settings and lists that the whole app shares
  service/   transfers in the background, notifications, tiles, and when transfers may run
  system/    what Android itself has: folders, links, updates, the app lock, keys in the Keystore, the route's networks
  glass/     liquid glass: captures what's behind it, blurs and bends it, and lights its rim
  feel/      springs, haptics, swiping, reordering, pages that grow out of their cards
  ui/        the screens
  player/    films and music
  widget/    home screen widgets
Bridge/      the Swift library, see Bridge/README.md
tools/       makes the texts, icons and artwork, and takes pictures of every screen
```

## Building
JDK 21 and the Android SDK are needed. `Bridge/build.sh` builds the engine; without it the app runs with sample transfers.

```
./gradlew :app:assembleDebug
./gradlew :app:testDebugUnitTest :app:lintDebug :app:assembleRelease
```

Release builds are shrunk and write nothing to the log. `../Scripts/package-android-ci.sh <number>` makes them the way GitHub does. They're
signed with the real key where it's given, and with this computer's debug key otherwise: see “Android's signing key” in
`../Docs/RELEASE.md`.

## Texts, icons and artwork
- Texts are in `tools/strings`. Run `python3 tools/strings.py` after changing them. Translations that the Mac app already has
  come from there.
- `tools/artwork.py` draws the launcher, notification and shortcut icons from the arrows in `Shared/LayeredArrow.swift`.
- `tools/icons` takes the Material icons the app uses out of Google's library.

## Pictures of every screen
`tools/shots.sh tools/scenes.txt` starts the emulator without a window, goes through the scenes and shuts it down again.
`tools/scenes-around.txt` has what's outside the app and other shapes, `scenes-film.txt` the welcome and the player, and
`SCENES=scenes-main.txt tools/shots-all.sh` the main screens in every shape. The app says when a screen stands still, so a
picture shows what its name says.
Debug builds open any screen with sample transfers:

```
adb shell am start -n app.bitrig.swirl/.MainActivity --ez demo true --es tab media --es page transfer/0 --es sheet overview
```
