# The engine on Android

`libSwirlBridge.so` is the shared engine (`Packages/TorrentKit`) and the Mac app's own model (`App/Model`, linked into
`Sources/SwirlBridge/Model`), built with the Swift SDK for Android. The app talks to it in JSON: see "Android bridge" in
`Docs/MOBILE.md`.

| Folder | What it is |
| --- | --- |
| `Sources/SwirlBridge` | wires the model together, answers calls and sends events |
| `Sources/SwirlJNI` | the part in C that speaks JNI |
| `Sources/UIKit` | stand-ins for the few parts of UIKit the shared model touches |
| `kotlin` | the app's side: loads the library, keeps the Keystore key, runs scripts for Video & Audio |

The thread that loads the library becomes Swift's main thread, because Android's own is busy with the interface.

## Building

1. Swift 6.4.4 from swift.org, installed for just you: `installer -pkg swift-6.4.4-RELEASE-osx.pkg -target CurrentUserHomeDirectory`.
   Xcode's Swift can't build for Android, and the versions have to match.
2. The Swift SDK for Android 6.4.4, installed with that toolchain's `swift sdk install`, then its `scripts/setup-android-sdk.sh`.
3. Android's NDK r30 in `~/Library/Android/ndk/android-ndk-r30`, or wherever `ANDROID_NDK_HOME` says.
4. `Android/Bridge/build.sh` puts the library into `Android/app/src/main/jniLibs`, which git ignores.
5. For Video & Audio, `Scripts/mobile-tools/prepare.sh android` puts Python, yt-dlp and FFmpeg beside it.
