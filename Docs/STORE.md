# Pictures for the stores

Everything is in [`Store Pictures`](../Store%20Pictures), sorted by store and device.

| Where | Size | Folder |
| --- | --- | --- |
| iPhone 6.9″ · 9 | 1320 × 2868 | `App Store/iPhone/6.9 inch` |
| iPhone 6.3″ · 9 | 1206 × 2622 | `App Store/iPhone/6.3 inch` |
| iPhone Duo, open · 7 | 2853 × 2007 | `App Store/iPhone Foldable/Inner Screen` |
| iPhone Duo, closed · 3 | 1398 × 2034 | `App Store/iPhone Foldable/Outer Screen` |
| iPad · 8 | 2752 × 2064 | `App Store/iPad` |
| Mac · 7 | 2880 × 1800 | `App Store/Mac` |
| Android phone · 8 | 1440 × 2560 | `Play Store/Phone` |
| 7-inch tablet · 8 | 2560 × 1440 | `Play Store/Tablet/7 inch` |
| 10-inch tablet · 8 | 2560 × 1440 | `Play Store/Tablet/10 inch` |
| Foldables, 1:1 · 3 | 2106 × 2106 | `Play Store/Foldable/Inner Screen` |
| Foldables, 4:3 · 2 | 2688 × 2016 | `Play Store/Foldable/Both Screens` |
| Foldables, 10:16 · 3 | 1260 × 2016 | `Play Store/Foldable/Outer Screen` |
| Google Play's banner and icon | 1024 × 500, 512 × 512 | `Play Store/Banner and Icon` |

Drag them into App Store Connect and Play Console in the order of their numbers. Both stores ask for the ones of foldables from April 2027.
App Store Connect makes the pictures for smaller iPhones and iPads from these.

## Making them again
1. Take the screens. Debug builds have tidy samples for this (`-store`, or `--ez store true` on Android).
   - iPhone and iPad: `xcrun simctl launch booted app.bitrig.swirl.ios -demo -store -screen overview`, and for the iPad on its side the UI
     test `LandscapeTests` with `TEST_RUNNER_SWIRL_STORE=ipad`. Set the status bar with `simctl status_bar` to 9:41, full signal and a full battery.
     `SystemTests` takes the Lock Screen (`testLiveActivity`) and the widgets (`testWidgets`)
     to `build/screens/ios/system`; copy them to `live.png` and `widgets.png` in the set's folder in `build/store`. Give a simulator time to settle first: iOS stops what
     draws them if it's too slow.
   - iPhone Duo: the UI test `FoldTests` in the same way. StandBy is set up by hand: phone half open and upright, on the Lock Screen, then
     `xcrun devicectl device settings standby --device <udid> --show --duration 300`. Hold a widget to choose others, and take the picture with
     `simctl io <udid> screenshot --display=3 build/store/iphone-duo/standby.png`. The outer display has no StandBy in the simulator.
   - Android: `Android/tools/store-shots.sh`, and for foldables `AVD=<one with a hinge> Android/tools/store-shots.sh Android/tools/scenes-store-fold.txt`
   - Mac: `Scripts/store/mac-screens.sh <debug build of Swirl.app>`
2. `Scripts/store/devices.sh` gets the pictures of the devices from their makers. Apple's come with a licence to agree to, and none of them may be
   passed on, so they stay out of the repository.
3. `Scripts/store/render.sh` puts the screens into the devices and on their background with the words from `Scripts/store/listing.json`. It fails if the words don't have a
   contrast of 4.5 to 1, or a screen doesn't have the shape of its device's display.
4. `Scripts/store/readme.sh` makes small copies of some of them for [the README](../README.md), in `Docs/Images/store`. The ones for the stores stay as they are.

## Rules they follow
- **Apple:** real screens of the app in use; exact sizes, PNG, no transparency; no prices, rankings or claims; nothing from other mobile platforms;
  made-up data; suitable for all ages. The iPhone 18 Pro, iPhone Duo and iPad Pro (M5) are Apple's own
  [product bezels](https://developer.apple.com/design/resources/#product-bezels), upright and whole as its
  [marketing guidelines](https://developer.apple.com/app-store/marketing/guidelines/) ask, with nothing over the screen. In the last picture one
  device covers part of another, and for StandBy the iPhone Duo is bent at its fold (`bend`), which both go further than they do. If Apple objects, take
  `behind` or `bend` out of `listing.json` and render again.
  ([Sizes](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/),
  [App Review Guidelines 2.3](https://developer.apple.com/app-store/review/guidelines/#accurate-metadata))
- **Google:** 16:9 or 9:16 with at least 1080 pixels, which lets them be used for recommendations; words on less than a fifth of the picture; no “best”,
  “new” or “free”, and no calls to action; full battery and signal, no notifications; alt text. The Pixel 10 Pro, Pixel 10 Pro Fold and Pixel Tablet are
  Android Studio's own pictures of them. Google allows devices but advises against them, since they go out of date: when a newer one
  is in Android Studio, change it in `Scripts/store/devices.sh` and `listing.json`.
  ([Preview assets](https://support.google.com/googleplay/android-developer/answer/9866151),
  [sizes for foldables](https://developer.android.com/google/play/requirements/screenshots-android-cli))
- **Design:** a set is one picture. Sheets of matte paper in the warm colours from the middle of Swirl's arrow go through it from the first part to
  the last, where the paper turns light. The app is dark, and light once at the end. Every picture shows one whole screen: no pop-ups, no outlines, no
  glows, no gradients in words. Words are aligned left, in two tones, with one idea each. StandBy has none: there it's only the iPhone. The colours in the screens are the app's own: the Mac app has the
  standard accent colour of macOS, and Android shows Swirl's own look, which is the default there. Its wallpaper is the same paper.
- **Beyond the app:** each set has the widgets, and the ones for phones and tablets have the lock screen. A Mac's lock screen shows nothing from apps.
  Google takes at most 8 pictures for each kind of device, and Apple 10.
  Studied for it: the store pictures of Linear, Things, Mela, Arc Search and Halide,
  [Dribbble](https://dribbble.com/tags/app-store-screenshots) and [app-store-screenshots](https://github.com/ParthJadhav/app-store-screenshots).

## Before submitting
- **App Store:** Apple usually rejects apps that share files over BitTorrent or save media from other services without permission (guideline 5.2.3).
  The Mac app also needs the changes in [Releasing](RELEASE.md), section 5.
- **Google Play:** its policies don't allow apps that download from YouTube, and it asks why an app uses the “special use” foreground service.
  Apps there may not update themselves either: build with `-Pswirl.store=true` (see RELEASE.md).

## Credit
The pictures show stills from *Big Buck Bunny* (© Blender Foundation, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/)), *Sprite Fright* and *Spring*
(© Blender Foundation, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)). Name them in the description in each store.

## Alt text
For Play Console, and for the web.

| Picture | Text |
| --- | --- |
| iPhone 1 | List of transfers with progress rings, speeds and the time that is left |
| iPhone 2 | A transfer’s page with a map of the pieces that have arrived |
| iPhone 3 | Choosing a format and a quality for a video before downloading it |
| iPhone 4 | Overview with total progress, a speed chart and everything that’s moving |
| iPhone 5 | Folders, films and music in a connected cloud storage |
| iPhone 6 | Lock screen with a download’s progress, speed and buttons |
| iPhone 7 | Swirl’s widgets in several sizes, with speeds, progress and buttons |
| iPhone 8 | Items from two feeds, each with a download button |
| iPhone 9 | The app in light colours, and in dark ones behind it |
| iPhone Duo, open 1 | The list of transfers on one half, and the details of one of them on the other |
| iPhone Duo, open 2 | Downloaded videos and music, with a field for links |
| iPhone Duo, open 3 | Folders, films and music in a connected cloud storage |
| iPhone Duo, open 4 | A transfer’s page with a map of the pieces that have arrived |
| iPhone Duo, open 5 | Items from two feeds, each with a download button |
| iPhone Duo, open 6 | StandBy on a black display, with the progress, the speeds and the time that is left |
| iPhone Duo, open 7 | The app in light colours, and in dark ones behind it |
| iPhone Duo, closed 1 | List of transfers with progress rings, speeds and the time that is left |
| iPhone Duo, closed 2 | A transfer’s page with a map of the pieces that have arrived |
| iPhone Duo, closed 3 | Overview with total progress, a speed chart and everything that’s moving |
| iPad 1 | Lists, transfers and the details of one of them beside each other |
| iPad 2 | Downloaded videos and music, with a field for links above them |
| iPad 3 | Folders, films and music in a connected cloud storage |
| iPad 4 | Overview with total progress, a speed chart and everything that’s moving |
| iPad 5 | Lock screen with a download’s progress, speed and buttons |
| iPad 6 | Swirl’s widgets in several sizes, with speeds, progress and buttons |
| iPad 7 | Items from two feeds, each with a download button |
| iPad 8 | The app in light colours, and in dark ones behind it |
| Mac 1 | Lists, transfers and the details of one of them beside each other |
| Mac 2 | Downloaded videos and music, with a field for links above them |
| Mac 3 | Folders, films and music in a connected cloud storage |
| Mac 4 | Details of a transfer with a map of the pieces that have arrived |
| Mac 5 | Swirl’s widgets in several sizes, with speeds, progress and buttons |
| Mac 6 | Items from two feeds, each with a download button |
| Mac 7 | The app in light colours, and in dark ones behind it |
| Android phone 1 | List of transfers with progress rings, speeds and the time that is left |
| Android phone 2 | A transfer’s page with a map of the pieces that have arrived |
| Android phone 3 | Choosing a format and a quality for a video before downloading it |
| Android phone 4 | Folders, films and music in a connected cloud storage |
| Android phone 5 | Lock screen with a download’s progress, speed and buttons |
| Android phone 6 | Swirl’s widgets in several sizes, with speeds, progress and buttons |
| Android phone 7 | Items from two feeds, each with a download button |
| Android phone 8 | The app in light colours, and in dark ones behind it |
| 7-inch tablet 1 | Lists, transfers and the details of one of them beside each other |
| 7-inch tablet 2 | Downloaded videos and music, with a field for links above them |
| 7-inch tablet 3 | Folders, films and music in a connected cloud storage |
| 7-inch tablet 4 | A transfer’s page with a map of the pieces that have arrived |
| 7-inch tablet 5 | Lock screen with a download’s progress, speed and buttons |
| 7-inch tablet 6 | Swirl’s widgets in several sizes, with speeds, progress and buttons |
| 7-inch tablet 7 | Items from two feeds, each with a download button |
| 7-inch tablet 8 | The app in light colours, and in dark ones behind it |
| 10-inch tablet 1 | Lists, transfers and the details of one of them beside each other |
| 10-inch tablet 2 | Downloaded videos and music, with a field for links above them |
| 10-inch tablet 3 | Folders, films and music in a connected cloud storage |
| 10-inch tablet 4 | A transfer’s page with a map of the pieces that have arrived |
| 10-inch tablet 5 | Lock screen with a download’s progress, speed and buttons |
| 10-inch tablet 6 | Swirl’s widgets in several sizes, with speeds, progress and buttons |
| 10-inch tablet 7 | Items from two feeds, each with a download button |
| 10-inch tablet 8 | The app in light colours, and in dark ones behind it |
| Foldable 1:1 1 | The list of transfers on one half, and the details of one of them on the other |
| Foldable 1:1 2 | Downloaded videos and music, with a field for links |
| Foldable 1:1 3 | A transfer’s page with a map of the pieces that have arrived |
| Foldable 4:3 1 | The same transfers on a closed foldable and beside it on the open one |
| Foldable 4:3 2 | Items from two feeds, each with a download button |
| Foldable 10:16 1 | List of transfers with progress rings, speeds and the time that is left |
| Foldable 10:16 2 | A transfer’s page with a map of the pieces that have arrived |
| Foldable 10:16 3 | The app in light colours, and in dark ones behind it |
| Google Play's banner | Layers of brown and orange paper around the words “Torrents, video and music in one place” |
