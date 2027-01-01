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

"Keep working in the background" needs no setup either. Its launch agent, `Background/app.bitrig.swirl.background.plist`, runs
the app's own program, so it's signed, sealed and notarized with the app, with the same entitlements and nothing of its own;
`codesign --verify --deep --strict` covers the property list in `Contents/Library/LaunchAgents`. The build copies the list as it
is, so if you change the app's bundle identifier, change `AssociatedBundleIdentifiers` in it too. Keep its `Label` from release
to release: macOS remembers the person's choice in Login Items by it.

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
3. Builds the command line `swirl` into the app as `Contents/Helpers/swirl` (`Scripts/build-command-line.sh`), signs it with the
   identity Xcode signed the app with, the hardened runtime and a timestamp, and signs the app again around it.
4. Runs `Scripts/verify-arm64.sh`.
5. Builds a compressed disk image, which opens to a window for dragging Swirl into
   Applications, and signs it. `Scripts/dmg` holds that window's design.
6. Submits it with `notarytool submit --wait`, staples the ticket and checks it with `spctl`. Notarizing the image covers the app and
   the command line in it.
7. Writes and signs `appcast.xml`, the update feed, once updates are set up (section 4).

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

**Nothing older replaces a newer version, on any system.** The build number decides, and only a higher one counts: the same one or a
lower one never does, whatever the version says, and a release whose build can't be told isn't offered at all (`SwirlRelease` in the
engine, `Updates.kt` on Android).
- **Mac.** Sparkle only offers an update whose `sparkle:version` is higher than the app's own build, and its installer refuses a bundle
  with a lower one. It checks the download against Swirl's key before it even unpacks it (`SUVerifyUpdateBeforeExtraction`), and it
  installs no installer packages (`SUAllowsPackageUpdates`), only the app.
- **iPhone and iPad.** iOS doesn't let Swirl look inside the `.ipa`, and AltStore installs an older build as readily as a newer one. So
  Swirl only hands over a release with a higher build, and only a file that comes over HTTPS (`UpdateHandOver`).
- **Android.** The downloaded file has to be Swirl, have a higher version code and the same signing certificate when it arrives, and its
  version code is read again right before Android is asked to install it, in case Swirl was updated another way meanwhile. Android itself
  refuses an older version code and another key.
- The engine's tests (`SwirlReleaseTests`, also for Sparkle's settings), `iOS/Tests/UpdateHandOverTests.swift` and
  `Android/app/src/test/…/UpdatesTest.kt` show it, with older, equal, unknown and damaged releases.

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
| Mac | the engine's, in `Packages/TorrentKit` | `Scripts/package-ci.sh` with `Scripts/build-command-line.sh`, `Scripts/sign-feed.sh` | `Swirl-<version>-arm64.dmg`, with the command line `swirl` in the app, and `appcast.xml` |
| iPhone and iPad | `Scripts/test-ios-ci.sh` | `Scripts/build-curl.sh`, `Scripts/package-ios-ci.sh` | `Swirl-<version>-ios.ipa` |
| Android | the app's own and lint, in the script | `Scripts/package-android-ci.sh`, `Scripts/sign-android.sh` | `Swirl-<version>-android.apk` |
| Swirl Server, on Linux for x86_64 and arm64 | `Server/Tests`, in Swift's image | `Server/Dockerfile`, `Server/package.sh` | `swirl-server-<version>-linux-<arch>.tar.gz`, and the image `ghcr.io/<owner>/swirl-server:<version>` |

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
  tests, builds the Mac app as it's released, the iPhone app for the simulator and the engine for Android, has no signing keys and
  publishes nothing.

**libcurl for iPhones and iPads.** FTP there links libcurl with OpenSSL, which `Scripts/build-curl.sh` builds from sources it
pins by checksum, into `Vendor/Curl`. It has to be there before Xcode opens the package, so the iOS job restores it from the cache
`curl-<Xcode>-<the script's checksum>`, or builds and saves it first, which takes about ten minutes. Pull requests do the same in
`check.yml`'s job *Engine for iPhone*, which builds the engine for iPhones with it, so that nothing that only compiles there
reaches `main` broken.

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

### What's inside
Every release has `Swirl-<version>-sbom.cdx.json`: every part of the three apps with its version, licence and checksum, in CycloneDX 1.6.
It lists the Swift packages with their commits, what Gradle puts into the Android app with the checksums of
`Android/gradle/verification-metadata.xml` and the licences of their POM files, yt-dlp, FFmpeg and its codecs, QuickJS and Python with the
versions and checksums the scripts pin, Swirl Server's yt-dlp and QuickJS for each processor (QuickJS with the checksums `Server/tools.sh`
pins, yt-dlp, whose checksum only its makers' signed list has, with that of the file in each package, read from the package), and the
Swift SDK for Android and the NDK, whose runtime libraries are in the Android app. Gradle,
the Python packages that only build, and the actions are in it as well, marked as not in the apps. The three files come with their own
checksums. `Scripts/make-sbom.py` makes it: the Android job writes down what Gradle resolved for the app and the licences from Gradle's
cache, and the release job puts it all together. Made on a Mac without a build, `python3 Scripts/make-sbom.py --output sbom.cdx.json` lists
everything Gradle loads. The same commit and files always give the same list.

### Known weaknesses
- **Dependabot** (`.github/dependabot.yml`) opens a pull request once a week with newer actions, and one with newer versions of what Gradle
  loads, each group in one. Before merging one for Gradle, write the new checksums with the command above, which Dependabot can't, and give
  the commit a message for the people who use Swirl.
- **`.github/workflows/weaknesses.yml`** compares the parts of `main` and of the latest release with [OSV](https://osv.dev) every day
  (`Scripts/check-sbom.py`): Maven, PyPI, Swift packages and actions. A known weakness makes the run fail, and GitHub tells the owner; it
  opens nothing. The run's summary says which part has which weakness, and which version fixes it. One that doesn't apply to Swirl goes into
  `Scripts/accepted-weaknesses.txt`, with the reason. OSV knows nothing of FFmpeg and its codecs, Python, QuickJS, the Swift SDK and the
  NDK: the summary lists them, and their own announcements have to be followed.

### Where each file comes from
The release job signs a proof of origin for every file it publishes (SLSA build provenance, with `actions/attest-build-provenance`): which
repository, workflow, commit and run made it, on GitHub's machines. GitHub keeps it, and Sigstore's public log records it. To check a file,
with the GitHub CLI:

```sh
gh attestation verify Swirl-0.26-android.apk --repo yash1511-bogam/Swirl \
  --signer-workflow yash1511-bogam/Swirl/.github/workflows/build.yml
```

It fails for a file that changed after the build, or that another repository or workflow made. An `.ipa` that AltStore or Sideloadly has
signed again is another file: check the one that was downloaded.

### Swirl Server
The job *Server* builds on each kind of processor natively (`ubuntu-24.04` and `ubuntu-24.04-arm`), in the same run as the apps and
with the same version. It runs `Server/Tests` in `swift:6.4.4-jammy`, then builds `Server/Dockerfile` twice with BuildKit: the stage
`package` gives `swirl-server-<version>-linux-<arch>.tar.gz` with its `.sha256` (`Server/package.sh`: the program with Swift's own
libraries in it, the command line `swirl` with its completions, the engine's messages in each language, yt-dlp, the service and `install.sh`), and the stage `runtime` gives the
image, with BuildKit's list of what's inside (SBOM) and its proof of how it was built (`--sbom=true --provenance=mode=max`). The
image is only pushed by its digest there, which nobody sees in the list of tags.

The release job, once everything succeeded, publishes the two packages with the apps, lists them with their checksums in the list of
parts, and after the release joins both images under one name with the tags `<version>` and `latest`
(`docker buildx imagetools create`) and signs where it comes from with `actions/attest-build-provenance`, kept in the registry:

```sh
gh attestation verify oci://ghcr.io/yash1511-bogam/swirl-server:0.26 --repo yash1511-bogam/Swirl
```

- **Tags stay**, so people go back to a version by its tag; never move or delete them. The package on GitHub's registry is public once
  its visibility is set to public in its settings, the first time.
- yt-dlp comes into the package only when its checksum is in a list that yt-dlp's own key signed (`Server/tools.sh`), the key that
  MediaKit checks too. QuickJS has no signature, so `Server/tools.sh` pins its SHA-256 for each processor. FFmpeg, libcurl and
  libxml2 are the system's, from Ubuntu's signed packages, and FFmpeg only starts through Swirl's guard (`tools/ffmpeg`).
- The images it starts from, `swift:6.4.4-jammy` and `ubuntu:24.04`, and BuildKit's own are taken by their tags. To pin them like the
  rest, set `SWIFT_IMAGE` and `RUNTIME_IMAGE` to `name@sha256:…` (`docker buildx imagetools inspect` says the digests).
- `Scripts/make-sbom.py` lists the two packages with their checksums; the Swift packages inside the program are the same as in
  Android's engine (swift-crypto, swift-toolchain-sqlite), and the image's own list has the system's packages.
- To build it on any computer with Docker: `docker buildx build -f Server/Dockerfile --target package --output out .` for the
  package, and without `--target` for the image.

### Building it again
Anyone can build a release again from its commit and compare it with the published files, as far as signing allows.

| What makes two builds differ | What the project does |
| --- | --- |
| The time of the build, in files and archives | Each job sets `SOURCE_DATE_EPOCH` to the commit's time. The `.ipa` is zipped with that date on every entry, in one order, without anyone else's write permission and without the Mac's users and times. Gradle 9 makes reproducible archives by default, and the Android plugin packs the APK with fixed dates and order |
| The folder it's built in | FFmpeg keeps its configure line, which names its build folder: that folder is named after the scripts' checksum, the same on every Mac. The engine for Android maps the home folder away. Xcode's programs keep their object files' paths in the symbol table: build the Mac and iPhone apps in the same folder as the release, `/Users/runner/work/Swirl/Swirl` |
| The tools | The same Xcode (its version is in the run's log), JDK 21 (Temurin), and the Swift SDK, NDK, Gradle and sources the project pins |
| Signatures | Apple's ad-hoc signatures repeat, but Sparkle's, Android's key and anyone's own signing don't. `Scripts/compare-builds.sh` leaves them out |
| The disk image | `hdiutil` gives every image new identifiers and dates, so the `.dmg` never repeats itself. What's in it is compared |

1. Check out the release's commit: it's in the proof of origin and in the list of parts (`swirl:commit`). Set
   `SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)`.
2. Build with the release's build number, from the last line of its notes, `<!-- build N -->`: `Scripts/package-ci.sh N`,
   `Scripts/package-ios-ci.sh N` and `Scripts/package-android-ci.sh N`.
3. Compare: `Scripts/compare-builds.sh Swirl-0.26-android.apk build/ci-android/output/Swirl-0.26-android.apk`, or two folders with a release's
   files each. It names every file that differs, and fails then.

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

"Keep working in the background" can stay: a sandboxed app may register a launch agent of its own with SMAppService.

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
- [ ] So does `codesign -dv --verbose=4 /Applications/Swirl.app/Contents/Helpers/swirl`, and `swirl version` there says the release's
  version.
- [ ] An older copy of the app finds and installs the new version.
- [ ] A video downloads and plays from the notarized app, which proves the tools are signed correctly.
- [ ] `spctl -a -vv` accepts the app after notarization.
- [ ] Widgets and Control Center controls show live data.
- [ ] With "Keep working in the background" on, a download goes on after quitting Swirl and after logging out and in, Login Items
  lists Swirl, and opening Swirl takes it back within a few seconds, with nothing lost.
- [ ] The first-launch permissions screen appears on a fresh account.
- [ ] `gh attestation verify` accepts each of the release's files, and the release has its `-sbom.cdx.json`.
- [ ] The last run of Weaknesses passed, and nothing in FFmpeg, its codecs, Python or QuickJS has a new security release.
- [ ] The last night of Reliability passed its memory run (`MemoryRunTests`, a line for each piece size in its summary), and the
  last run of Benchmarks says "passed" for every target in its table, or the release's notes for the owner say which is missed
  and why (Docs/PERFORMANCE.md, Targets). Where the benchmarks' machine isn't there yet, run
  `Packages/TorrentKit/Benchmarks/run.sh utp-speed web-download web-network-change` by hand with aria2 installed, and
  `Packages/TorrentKit/Benchmarks/Scripts/android-measure.sh --blocklist` on an Android phone.
- [ ] The last run of Integration (`.github/workflows/integration.yml`) passed, with none of its jobs skipped and no warning that FTP over
  TLS wasn't tested. Where its machines aren't registered (INTEROP_RUNNER, ANDROID_DEVICE_RUNNER), run those parts by hand, from the
  repository's root (Docs/BUILDING.md has what each one shows):
  - SSH and FTP servers, on a Mac with Docker. The FTP servers' test authority has to be trusted once, the first time it's made:
    ```sh
    docker compose -f Packages/TorrentKit/Interop/SSH/compose.yaml up -d --build
    docker compose -f Packages/TorrentKit/Interop/FTP/compose.yaml up -d --build
    SWIRL_SSH_SERVERS=1 FTP_TEST_SERVERS="plain=ftp://swirl:swirl-test@127.0.0.1:2120" \
      swift test --package-path Packages/TorrentKit --filter 'SSHServersTests|FTPServerTests'
    security add-trusted-cert -r trustRoot -p ssl -k ~/Library/Keychains/login.keychain-db Packages/TorrentKit/Interop/FTP/build/certs/ca.pem
    Scripts/build-curl.sh
    SWIRL_CURL_OPENSSL=1 FTP_TEST_SERVERS="vsftpd=ftpes://swirl:swirl-test@127.0.0.1:2121 vsftpd-implicit=ftps://swirl:swirl-test@127.0.0.1:2990 proftpd=ftpes://swirl:swirl-test@127.0.0.1:2122 pure-ftpd=ftpes://swirl:swirl-test@127.0.0.1:2123" \
      swift test --package-path Packages/TorrentKit --filter FTPServerTests
    docker compose -f Packages/TorrentKit/Interop/SSH/compose.yaml down
    docker compose -f Packages/TorrentKit/Interop/FTP/compose.yaml down
    ```
  - Android on an arm64 phone or emulator that `adb` sees, with the engine and the media tools, which MediaSandboxTest needs to show
    that a manipulated video can't read a saved password. Every test passes or says why it was skipped:
    ```sh
    Scripts/setup-android-build.sh && Scripts/mobile-tools/prepare.sh android && Android/Bridge/build.sh release
    (cd Android && ./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.swirl.link='magnet:?…')
    ```
  - Pull requests already run remote control over real TLS with a keychain (`check.yml`). For what was pushed to `main` directly:
    `cd Packages/TorrentKit && TEST_RUNNER_SWIRL_REMOTE_TLS=1 xcodebuild test -scheme TorrentKit-Package -destination platform=macOS,arch=arm64 -only-testing:RemoteKitTests/TLSTests`.
  - `BackgroundTests` on a real iPhone or iPad, and the power saving of Android phones' makers, as Docs/BUILDING.md says under "Reliability".
