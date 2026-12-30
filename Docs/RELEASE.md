# Releasing Swirl

## 1. Prerequisites
1. An Apple Developer Program membership.
2. Sign in to Xcode › Settings › Apple Accounts with an account on that team.
3. A permanent bundle identifier (the project currently uses a development placeholder).

## 2. Widgets and controls
They need no setup and no certificate. The app and the widget extension share one folder,
`~/Library/Application Support/<bundle identifier>/`, through the
`temporary-exception.files.home-relative-path.read-write` entitlement in `App/Swirl.entitlements` and
`Widget Extension/Widget Extension.entitlements`. If you change the app's bundle identifier, change the
folder in the extension's entitlements to match.

## 3. Distribution outside the Mac App Store (Developer ID + notarization)
Store notarization credentials once:

```sh
xcrun notarytool store-credentials SwirlNotary \
  --apple-id "<apple id>" --team-id "<TEAMID>" --password "<app-specific password>"
```

Then archive, sign, verify, package, notarize and staple in one step:

```sh
DEVELOPMENT_TEAM=<TEAMID> NOTARY_PROFILE=SwirlNotary Scripts/package-release.sh
```

The script:
1. Archives the Release configuration for `arm64` only, and removes the Intel code that Sparkle
   ships with (`Scripts/thin-arm64.sh`).
2. Exports with the Developer ID method. The hardened runtime turns on when a team is set. Without one, Xcode leaves
   it out, and `package-ci.sh` turns it on when it signs, with permission to load the ad-hoc signed Sparkle framework.
3. Runs `Scripts/verify-arm64.sh`.
4. Builds a compressed disk image, which opens to a window for dragging Swirl into
   Applications, and signs it. `Scripts/dmg` holds that window's design.
5. Submits it with `notarytool submit --wait`, staples the ticket and checks it with `spctl`.
6. Writes and signs `appcast.xml`, the update feed, once updates are set up (section 4).

It doesn't publish anything.

## 4. Updates
The Mac app updates itself with [Sparkle](https://sparkle-project.org). It reads `appcast.xml` from the
newest GitHub release, shows the download as it arrives, checks it against a public key built into the app, and
asks before it installs it and opens again. Whoever chooses Later gets it when they quit. Every push to `main`
publishes such a release (see Automatic builds).

| | Finds it | Downloads it | Installs it |
| --- | --- | --- | --- |
| Mac | `appcast.xml` | in the app, with progress | in the app, after asking |
| Android | GitHub's list of releases | in the app, with progress; the checksum, the package and its signature are checked | Android asks, installs it and offers to open it |
| iPhone and iPad | GitHub's list of releases | AltStore or SideStore if one of them is there, otherwise the release's page | whatever installed Swirl: iOS lets no app replace itself |

Stores install updates themselves and don't allow apps to do it. For Google Play, build Android with `-Pswirl.store=true`: it
then neither looks for updates nor has the permission to install apps. For the App Store, empty
`UPDATE_GITHUB_REPOSITORY` in `iOS/Swirl.xcodeproj` and take `LSApplicationQueriesSchemes` out of `iOS/App/Info.plist`.

Without a public key in the project, Check for Updates only compares the build number with the
releases of `UPDATE_GITHUB_REPOSITORY`, and Update downloads the newest disk image in the browser. Builds 5 to 8 were
made that way, so people who have one of them install the next version by hand once.

### Set up once
Run `Scripts/setup-update-key.sh` on your own Mac, with the GitHub CLI signed in. It makes a key pair,
keeps the private key in your login keychain (as “SwiftTorrent”), saves it as the repository's encrypted
secret `SPARKLE_PRIVATE_KEY`, and sets `UPDATE_PUBLIC_KEY` in the build settings. Commit that change.

- **Back up the private key**: `generate_keys --account SwiftTorrent -x <file>`, and keep the file somewhere
  safe, not in the project. Without the key, installed copies can't be updated anymore. `generate_keys` is
  in `build/packages/artifacts/sparkle/Sparkle/bin`.
- Whoever can push to `main` can publish an update that every copy installs. That's only the owner: see *Who can release*.
- `UPDATE_GITHUB_REPOSITORY` must be public, so that the app can download releases without signing in.

### For each notarized release
1. Raise `MARKETING_VERSION` (what people see) and `CURRENT_PROJECT_VERSION` (what Sparkle compares)
   for both targets. An update whose build number isn't higher is ignored.
2. Run `Scripts/package-release.sh`.
3. Create a GitHub release tagged `v<version>`, for example `v0.20`, and attach
   `build/release/updates/Swirl.dmg` and `build/release/updates/appcast.xml`. Don't mark it as
   a pre-release: the app only looks at the latest full release.

Every later release needs its own `appcast.xml`, because the app always reads the newest one.

### yt-dlp, FFmpeg and QuickJS
They ship inside the media service. With a Developer ID, the build signs each of their programs and
libraries with it and the hardened runtime, which notarization requires. yt-dlp's build is covered
by the GPL and FFmpeg by the LGPL, so releases must keep their licences (Settings › Open Source) and
the links to their source code. Before a release, check for a newer yt-dlp.

### Automatic builds
Every push to `main` runs `.github/workflows/build.yml`. It builds the three apps beside each other, each on an Apple
silicon Mac, and publishes them together as one release when all of them have succeeded:

| App | Tests | Script | File |
| --- | --- | --- | --- |
| Mac | the engine's, in `Packages/TorrentKit` | `Scripts/package-ci.sh`, `Scripts/sign-feed.sh` | `Swirl-<version>-arm64.dmg`, `appcast.xml` |
| iPhone and iPad | `Scripts/test-ios-ci.sh` | `Scripts/package-ios-ci.sh` | `Swirl-<version>-ios.ipa` |
| Android | the app's own and lint, in the script | `Scripts/package-android-ci.sh`, `Scripts/sign-android.sh` | `Swirl-<version>-android.apk` |

**What goes into a release can't be exchanged unnoticed.** Everything that's downloaded to make the apps has a checksum in the
project: the tools' and codecs' sources in the scripts, Python packages in `Scripts/requirements`, Gradle and all it loads in
`Android/gradle`, and the actions, which are pinned to a commit. The signing keys are only there in the two scripts that sign,
after everything else has run. To take a newer version of something, change its checksum along with it. For Android that's
`GRADLE_USER_HOME=$(mktemp -d) ./gradlew --write-verification-metadata sha256 help :app:testDebugUnitTest :app:lintRelease
:app:assembleRelease :app:assembleDebug`. The empty folder matters: Gradle leaves out what it has loaded before, and then the build
only works on your computer.

**Who can release.** Everything that reaches `main` is published, so only the owner decides what does. The repository is public, and
anyone can open a pull request, but these settings on GitHub keep it at that:
- The ruleset *Only the owner approves changes to main*: a pull request needs the owner's approval (`.github/CODEOWNERS`), again after
  every new commit. Nobody else can push to `main`, rewrite it or delete it. The owner can push directly.
- The ruleset *Released versions stay as they are*: tags of releases can't be moved or deleted.
- Workflows from forks only run after the owner allowed them, every time, and never get the signing keys.
- The workflow that releases only runs for `main`, so a pull request can't start a release. Pull requests get `check.yml`, which runs
  tests, has no signing keys and publishes nothing.

**All three or nothing.** If the tests or the build of one app fail, the run stops the others and publishes nothing. Fix it and push
again, or use *Re-run failed jobs* if it wasn't Swirl's fault.

**One version for all three.** `Scripts/version.sh` says which one: the projects' own `MARKETING_VERSION`, such as 1.0.0 or
0.21.001, until that's published, and after that its first part and the number of the run, such as 0.23 or 1.30. To choose the
next version, set `MARKETING_VERSION` in `Swirl.xcodeproj` and `iOS/Swirl.xcodeproj` (Android takes it from the Mac's), and
`CURRENT_PROJECT_VERSION` to the number of the next run, which builds that aren't a release have. The scripts check that the
version is in the finished app, and the release stops if the three differ.

**The build number decides what's newer**, never the version, on every system. Macs find it in `appcast.xml`. Phones find it in the
last line of the release's notes, `<!-- build N -->`, which GitHub doesn't show, so don't remove it when you edit them
(`ReleaseChecker` and `Updates.kt`). Swirl 0.21.001 and older don't know that line and take the second part of the version for the
build: for them to find a release, call it 0.N, with N as the build number.

The Mac's builds are for Apple silicon only and aren't notarized, so macOS asks people to
allow them in System Settings › Privacy & Security. That's only needed the first time: updates that the app
installs itself open right away.

Each one becomes the latest release and carries a signed `appcast.xml`, which installed copies update from.
The message of the last commit is shown in the Mac's update window, and on phones and tablets under What's New in Settings
(`AppRelease.changes` and `Change.all`): a title, text, and points with `- `. Write it for the people who use Swirl. The run fails before
publishing if the secret is missing or belongs to another key.

Compiled code, packages and the media tools are cached between runs, so a push only compiles what
changed. For Android, the engine, Python and FFmpeg are kept as they are until something they're made of changes, and then the tools
for building them aren't downloaded either. To start over, delete the caches under Actions › Caches.

To try it on your Mac, without the keys: `Scripts/package-ci.sh 1`, `Scripts/package-ios-ci.sh 1` and `Scripts/package-android-ci.sh 1`.

### Android's signing key
Android only installs an update that's signed with the same key as the version before. `Scripts/setup-android-key.sh` makes that
key once, keeps it in your login keychain as “Swirl for Android”, and saves it as the repository's encrypted secrets
`ANDROID_KEYSTORE` and `ANDROID_KEYSTORE_PASSWORD`. The fingerprint of its certificate is in `Android/release-certificate.sha256`, and
a release signed with any other key fails.

**Back it up.** Without it, everyone has to remove Swirl and install it again. In Keychain Access, search for “Swirl Android” and
keep both items somewhere safe, not in the project. On another Mac, add them to the login keychain with the same names
and account, and run the script again.

### iPhone and iPad without a developer account
The `.ipa` is signed ad hoc: no iPhone accepts that, but AltStore, Sideloadly and similar tools find the entitlements in it when
they sign it again with a person's own Apple Account. With an Apple Developer Program membership, set `DEVELOPMENT_TEAM` in
`iOS/Swirl.xcodeproj`, archive in Xcode and distribute with TestFlight or the App Store.

## 5. Mac App Store
The App Store installs updates itself and doesn't accept apps with their own updater, or programs that
run outside the sandbox. Before archiving for it, remove:
- the Sparkle package, `App/Integration/Updates`, the `SU…` and `UpdateRepository` keys in `App/Info.plist` and the
  `-spks`/`-spki` exceptions in `App/Swirl.entitlements`;
- the Swirl Media Service target, and Video & Audio with it.

The app is sandboxed with only the entitlements it needs: outgoing and incoming network access,
the Downloads folder, folders the person chooses (security-scoped bookmarks) and
the folder shared with the widgets. App Review may ask to replace that folder with an App Group.
Archive in Xcode (Product › Archive) and distribute with the App Store Connect method. Review
notes should mention that Swirl is a BitTorrent client for legally distributable content
and accepts incoming peer connections.

## 6. Checklist
- [ ] `xcodebuild test` passes in `Packages/TorrentKit`.
- [ ] `Scripts/verify-arm64.sh` reports arm64-only binaries.
- [ ] `codesign -dv --verbose=4` shows a Developer ID signature with the hardened runtime.
- [ ] An older copy of the app finds and installs the new version.
- [ ] A video downloads and plays from the notarized app, which proves the tools are signed correctly.
- [ ] `spctl -a -vv` accepts the app after notarization.
- [ ] Widgets and Control Center controls show live data.
- [ ] The first-launch permissions screen appears on a fresh account.
