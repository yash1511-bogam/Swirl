# Measuring Swirl

How fast Swirl's engine is, what it costs in processor time, memory, disk and threads, and how that compares with
qBittorrent and Transmission on the same Mac and the same line. Every number here can be repeated with one command, and a
machine of its own raises an alarm when one of them gets worse.

```sh
Packages/TorrentKit/Benchmarks/run.sh                       # every scenario three times, and the small measurements
Packages/TorrentKit/Benchmarks/run.sh --size quick          # smaller, shorter and once, for trying a change
Packages/TorrentKit/Benchmarks/run.sh --others qbittorrent,transmission   # with the comparison
Packages/TorrentKit/Benchmarks/run.sh --compare             # against this Mac's baseline: exits with 1 if something got worse
Packages/TorrentKit/Benchmarks/run.sh fast-seed check       # only some scenarios
```

The results are in `build/benchmarks/results.md` and `results.json`, with the logs of runs that didn't finish in
`build/benchmarks/logs`. `swirl-bench scenarios` lists the scenarios, `swirl-bench help` every option.

You need a Mac with Apple silicon and the Xcode of [BUILDING.md](BUILDING.md). Content and libraries are made once and kept in
`~/Library/Caches/SwirlBenchmarks` (or `$SWIRL_BENCH_WORK`), which needs up to 20 GB, and 120 GB more with
`--check-data random`. Nothing reaches the public network: every peer, the tracker and the cloud are simulated on the Mac,
on its loopback interface, with data Swirl makes itself.

## What runs

Each run is three processes, so that what the simulated peers cost never counts for the engine:

- **The conductor** (`swirl-bench run`) starts the others, reads their counters from outside and writes the results.
- **The engine** (`swirl-bench subject`) is Swirl's `TorrentSession` with the apps' settings, used only through its public
  interface. The settings that differ: no DHT and no Local Peer Discovery, which would reach other computers, a random
  listening port, TCP alone, because the simulated peers speak nothing else, no automatic super seeding, which waits for
  leechers to pass pieces on to each other and the simulated ones never do, and for some scenarios more connections or
  active transfers (`Catalog.swift`). Each results file has the settings that every scenario starts from.
- **The simulated peers** (`swirl-bench swarm`) are seeds and leechers written from BEP 3 and Message Stream Encryption,
  separately from the engine, so that a misreading of a standard in the engine shows up as a failed run. They can be slow,
  far away, partial or encrypted, and a tracker of their own tells other clients where they are. For the comparison they
  share one line, of 1 Gbit/s with 5 ms of delay for what seeds send, unless `--line` says otherwise; Swirl's own scenarios
  go as fast as the Mac does.

`utp-speed` has a second engine process that seeds in place of the simulated peers, because they don't speak uTP. The web
downloads have a web server in the conductor's process, on the loopback interface, and `web-download` runs aria2 in a process of
its own after Swirl, against the same server; both files are checked against the server's SHA-256.

Libraries that take long to make (1,000 seeds, 5,000 transfers, a torrent to check) are made by the engine itself in a
process of its own, once for every commit, and copied for each run.

## The scenarios

| Scenario | What happens | Full size (quick) |
| --- | --- | --- |
| `fast-seed` | Downloads one file from one seed that's as fast as the Mac | 4 GiB (512 MiB) |
| `fast-seed-encrypted` | The same with encryption required: RC4 both ways | 1 GiB (256 MiB) |
| `slow-peers` | Downloads from 200 seeds of 32 to 96 KB/s, 40 to 250 ms away, most of them with only a part, half of them encrypted | 768 MiB (128 MiB) |
| `idle-seeds` | Opens a library of 1,000 complete torrents, all of them seeding with nobody to seed to, and sits still for a minute after 30 seconds | 1,000 (200) |
| `seeding-to-100` | Seeds one torrent to 100 leechers that want it as fast as they can get it, measured over 45 seconds | 4 GiB (1 GiB) |
| `small-files` | Downloads 10,000 files of 1 to 64 KB in 100 folders from one fast seed | 10,000 (2,000) |
| `playback` | Plays a film from the stream server while it downloads from a seed of 12 MiB/s that's 30 ms away: 4 MiB before it begins, then 1 MiB/s, a jump to 60 %, and on | 2 GiB (512 MiB) |
| `cloud` | Downloads four files straight to a simulated cloud that takes 32 MiB/s, so the engine has to hold back | 2 GiB (512 MiB) |
| `check` | Checks a torrent of 100 GiB. `sparse` reads files that take no room, which measures hashing and reading through the system; `--check-data random` writes real data once and reads it from the drive | 100 GiB (8 GiB) |
| `cold-start` | Starts the engine with a library of 5,000 paused transfers of 100 MB to 40 GB, a quarter with many files, and waits until all of them are there | 5,000 (1,000) |
| `utp-speed` | Downloads one file twice from a seeding Swirl engine in a process of its own, once by TCP alone and once by uTP alone, with the downloading engine held to 1 Gbit/s | 2 GiB (512 MiB) |
| `web-download` | Downloads one file with DownloadKit and 8 connections from a web server on the Mac that gives each connection 8 MiB/s, then the same with aria2 (`--split` and `--max-connection-per-server` of 8) | 1 GiB (256 MiB) |
| `web-network-change` | The same download without aria2; at 40 % the server sends nothing more on any open connection, as a network that's gone, and the engine hears that the network changed, as the apps tell it | 512 MiB (128 MiB) |

Every scenario runs three times in full size and once in quick (`--repeat`), and every number is the median of the runs.

## The numbers

| Number | What it is | Alarm |
| --- | --- | --- |
| `speed` | Bytes per second, from the first block to the engine's own word that it's done. For seeding, what the leechers received in the window; for the cloud, what arrived there; for a check, what was checked | 5 % slower |
| `duration`, `timeToOpen`, `timeToStart` | Seconds from adding to done; from the process's start until every transfer is there, and until `start()` returned | 5 % longer |
| `timeToFirstByte` | From adding until the first block left the peers, or for seeding reached them. For playback, from asking the stream server until its first byte | 5 % longer |
| `timeToPlayback`, `seekToFirstByte`, `seekToPlayback` | Until 4 MiB arrived from the beginning, and the same after the jump | 5 % longer |
| `cpuPerGB` | Processor seconds, user and system, for each gigabyte moved or checked | 5 % more |
| `cpuToOpen` | Processor seconds the engine used from its start until every transfer was there | 5 % more |
| `cpuPercent` | Processor time over the window as a share of one core: 1,000 idle seeds should stay under 1 % | 5 % more |
| `memoryPeak` | The most memory the process ever had (`phys_footprint`, what Activity Monitor calls Memory) | 10 % more |
| `memoryLasting` | The median memory in the second half of the time after the work (10 seconds, 5 in quick), or over the window of a steady state | 10 % more |
| `diskRead`, `diskWritten` | Bytes that really went to or came from a drive, not the system's cache | shown |
| `threadsPeak`, `threadsLasting`, `openFilesPeak` | Threads and open files, at the most and lasting | shown |
| `wakeupsPerSecond`, `energy` | How often the processor was woken for the process, and the energy the system attributes to it where it says | shown |
| `stalled`, `peersConnected`, `filesPerSecond` | Seconds the picture stood still; peers that were connected at once; files per second | shown |
| `speedTCP`, `speedUTP`, `cpuPerGBTCP`, `cpuPerGBUTP` | `utp-speed`: bytes per second from adding the torrent to the engine's word that it's done, and processor seconds for each gigabyte, by each kind | 5 % slower |
| `utpShare` | `utp-speed`: uTP's speed as a share of TCP's | target |
| `aria2Speed`, `shareOfAria2` | `web-download`: aria2's speed from its start until it ended with the whole file, and Swirl's speed as a share of it | target |
| `networkChangeCost` | `web-network-change`: seconds from the change until the server sends at half the speed again that it had in the two seconds before, over a quarter of a second | target |
| `checkDuration`, `requests` | The web downloads: the check against the file's SHA-256 after the last byte, which the speed leaves out, and the requests the server answered | shown |
| `loadTime` | `android.blocklist`: seconds the app's own test on the phone took to import a blocklist of a million ranges | target |

The counters come from the kernel (`proc_pid_rusage`, `proc_pidinfo`), read from outside five times a second, and at
the moments the engine reports itself. Times are on one clock for all processes (`CLOCK_UPTIME_RAW`).

## Small measurements

Each is repeated until a sample lasts 50 ms, 15 times; the median counts, and the spread is shown.

- **Through the public interface** (`swirl-bench micro`): SHA-1 of 16 KiB, 1 MiB and 16 MiB; SHA-256 of 16 KiB; checking a
  piece of 1 MiB of a v1 and a v2 torrent; `PieceHasher` in blocks, as large pieces are checked; a Merkle root of 4,096
  leaves; decoding and encoding a torrent of 2,000 pieces; decoding a DHT answer; reading a torrent with 2,000 pieces and
  one with 10,000 files; a magnet link; 200 compact peers; the piece picker on 10,000 pieces, rarest first, in order and
  while streaming; and the bitfield check for interest.
- **The engine's internals** (`swirl-internals`, built on its own with `-enable-testing`): RC4 on 16 KiB and setting it up;
  the Diffie-Hellman key and secret of Message Stream Encryption; decoding and encoding a piece message, and decoding a
  request and a handshake; reading the DHT's compact nodes; and in a full routing table (`RoutingTable`), the search for the
  8 nodes nearest to a target and a known node that's heard from again; and a blocklist of a million ranges: importing
  it (reading the list, merging its ranges, writing its table and opening it), opening the table that's prepared already, as
  every start does, and one lookup of an address given as text, as each connection asks.

## The comparison with qBittorrent and Transmission

`--others qbittorrent,transmission` runs `fast-seed`, `slow-peers`, `small-files` and `seeding-to-100` once more for
Swirl and once for each of them, against the same simulated peers on the same line: `--line 1gbit` (the target below),
`unlimited`, or both. They're programs on the same Mac, started with a profile of their own and driven through their own
interfaces the way the interoperability tests' drivers do (`Packages/TorrentKit/Interop`), with the same settings: no DHT, peer exchange or local
discovery, TCP only, several connections from one address allowed, no queue, and Swirl's limits on connections. Those tests run
them in containers; here they must share the machine and the line with Swirl, which a virtual machine in between wouldn't.
Everyone finds the peers through the tracker, because the others can't be given them directly.

- qBittorrent: `qbittorrent-nox`, or the app's own program (`/Applications/qBittorrent.app/Contents/MacOS/qbittorrent`,
  which opens a window) with `--qbittorrent PATH`. The interoperability tests use 5.3.2.
- Transmission: `transmission-daemon` (`brew install transmission-cli`), or `--transmission PATH`. The interoperability tests use 4.1.5.

Their versions, libtorrent's version and the settings that matter are written into every results file and the table. Their
completion is asked for ten times a second, so it's known within a tenth of a second; Swirl's comes from its own event.
The other scenarios aren't compared: idle seeds and a cold start would need their libraries made through their interfaces
without checking, playing works differently in each, and only Swirl sends to a cloud.

## The alarm

`run.sh --compare` compares the medians with `Packages/TorrentKit/Benchmarks/Baselines/<machine>.json` (`<machine>-quick.json`
for quick runs). A number that takes more than 5 % longer (for speeds, the time the same bytes take) or memory that's more
than 10 % larger raises the alarm, and so does a run that didn't finish or a number that's missing. Every repetition of it
has to be worse than the baseline's median as well: a number that varies from run to run by more than the change can't
show it, and the table calls it "not every time". What looks worse is measured once more, and only what's worse
twice counts. Only numbers from the same kind of Mac and the same size are compared, and only Swirl's: the other clients are
there to be compared with, not watched.

`.github/workflows/benchmarks.yml` does this every night and when it's started by hand, on the self-hosted runner with the
label `swirl-benchmarks`. The owner decides on the machine; a small Mac is enough. It should do nothing
else, stay on its power adapter, have Low Power Mode off, and keep its caches folder out of Spotlight and Time Machine. A
machine of its own is what makes 5 % meaningful: on a shared one, runs vary by more than that. Every pull request builds
the package and its tests as `run.sh` builds them, and runs those tests, which measure nothing (`check.yml`, "Benchmarks, built"), so that a change
to the engine can't break them unnoticed.

To keep the results of a run as the baseline, on the machine itself:

```sh
Packages/TorrentKit/Benchmarks/run.sh --record
git add Packages/TorrentKit/Benchmarks/Baselines
```

or take `results.json` from the workflow's artifact. `<machine>` is the Mac's model (`sysctl -n hw.model`), or
`$SWIRL_BENCH_MACHINE` if that's set, and then the runner needs the same in its environment. Without a baseline, a run
says so and compares nothing. A new baseline is needed when the machine or its system changes, and
when something got faster on purpose.

## Targets

Set before the first measurement, to be corrected once with real numbers and then kept.

| Target | Where it's measured | Now |
| --- | --- | --- |
| Within 10 % of libtorrent's speed on a 1 Gbit/s line | `fast-seed (line 1gbit, tracker)`, `speed`, Swirl beside qBittorrent | Not measured yet |
| 1,000 idle seeds under 1 % of one core | `idle-seeds`, `cpuPercent` | Not measured yet |
| 1,000 idle seeds under 300 MB on a Mac | `idle-seeds`, `memoryLasting` | Not measured yet |
| The app opens with 5,000 transfers in under two seconds | The engine: `cold-start`, `timeToOpen`. The app around it: `iOS/UITests/PerformanceTests` | Not measured yet |
| uTP reaches at least 80 % of TCP's speed on a good line | `utp-speed (line 1gbit)`, `utpShare` | Not measured yet |
| A web download is at least as fast as aria2 with the same number of connections | `web-download (8 connections)`, `shareOfAria2` at least 95 %: the 5 % that runs of one program vary by | Not measured yet |
| A change of network in the middle of a web download costs less than two seconds | `web-network-change (8 connections)`, `networkChangeCost` | Not measured yet |
| A blocklist of a million entries loads within two seconds on a phone | On Android: `android.blocklist`, `loadTime`. On the Mac: `micro.internal-blocklist-load-1m`, `timePerOperation` | Not measured yet |
| One lookup in it takes less than a hundredth of a millisecond | `micro.internal-blocklist-lookup-1m`, `timePerOperation` | Not measured yet |

The last five are pass or fail: each run that measures them carries its target, the results' table "Targets" says "passed" or
"missed" by the median of the repetitions, and a target that's missed, or that nothing measured, makes `run.sh` and
`swirl-bench android` exit with 4 (with `--compare`, 1 still comes first). Without aria2 on the Mac, `web-download` measures
Swirl alone and misses its target.

Speed isn't all the roadmap asks of these. The proofs that don't depend on the machine run with the engine's tests: that uTP's
queue at a full bottleneck stays within its target of 100 ms, and that connections that start together share it, on a simulated
line with a clock of its own (`UTPSharingTests`); that a web download goes on within two seconds of being told that the
network changed (`EngineTests` of DownloadKit); and that a million entries make a table that's searched, not scanned
(`AddressFilterTests`).

## Memory against the budget

The process's memory as the system counts it, beside the engine's budget, is measured by a test of its own rather than a
scenario, because it needs both sessions in one process: `MemoryRunTests` runs ten transfers at once that move data from a seed
to a destination like the cloud, for every piece size from 16 KB to 256 MB, within a phone's budget of 96 MB and 32 MB for the
seed. The memory is `phys_footprint` on a Mac and `VmRSS` on Linux, read twenty times a second. It may grow by both budgets and
a fixed amount of **64 MB**, set before the first run: what the allocator keeps of memory that was given back, each connection's
few blocks between its socket and their piece, the two libraries' database caches, the threads' stacks, and what the transfers
know of their torrents and peers. The first run's numbers correct it once ([BUILDING.md](BUILDING.md), Reliability; the
reliability workflow's summary has a line for each piece size). Until then it's a target, not a measurement.

## Results

There are no results yet, because the machine for them doesn't exist. Once it does, the table of its first full run with
`--others qbittorrent,transmission` goes here, with the machine, the commit and the versions, and is replaced when the
baseline is. Every number stays in it, also where Swirl is slower than the others: that's where the work is.

## Phones

The engine is the same on every device, and its numbers come from the Mac. What only a phone can show, how smooth the list
is, what starting costs and the battery, is measured in the apps.

**iPhone and iPad.** `iOS/UITests/PerformanceTests` measures starting (`XCTApplicationLaunchMetric`), the time until the first
transfer is on the screen, how late frames are while the list is dragged and slides on (`XCTOSSignpostMetric`), and
processor time, memory and writes while it sits still for 30 seconds. Xcode keeps a baseline of each number for each device. The
time until the list is there also goes to `build/benchmarks/ios-ui.json`, which `swirl-bench report` and `compare` read.

```sh
Packages/TorrentKit/Benchmarks/Scripts/ios-library.sh 5000      # puts 5,000 transfers into the app on the booted simulator
xcodebuild test -project iOS/Swirl.xcodeproj -scheme Swirl -configuration Release \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:'Swirl UI Tests/PerformanceTests' TEST_RUNNER_SWIRL_LIBRARY=5000
```

A simulator shows when these change; the numbers that count come from a Release build on a real device. Energy needs a
device: record it with Instruments' Power Profiler while the app sits on the list or downloads,
`xcrun xctrace record --template 'Power Profiler' --device <UDID> --attach Swirl --time-limit 60s`.

**Android.** `Packages/TorrentKit/Benchmarks/Scripts/android-measure.sh` measures through adb what Macrobenchmark would:
cold starts (`am start -W` for the time to the first frame, and the log's "Fully drawn" line for the time until the list shows
the transfers, which the transfers page reports with `ReportDrawnWhen` once the engine's list is in), frames while the list scrolls (`dumpsys gfxinfo`: janky frames and
the 50th to 99th percentile), memory (`dumpsys meminfo`), the processor while it sits still for a minute (`/proc`), and on a
phone the battery (`dumpsys batterystats`). The results go to `build/benchmarks/android.json` in the same format.
`--library 5000` installs a library of 5,000 transfers first, which only a debuggable build allows. `--blocklist` also runs the
app's own `BlocklistLoadTest` on the device, which imports a blocklist of a million ranges through the same bridge method as the
Privacy page and reports how long it took (`android.blocklist`, `loadTime`); install it first with
`./gradlew :app:installDebug :app:installDebugAndroidTest`. Frames and the battery
need a real phone; an emulator has neither its GPU nor a battery. Macrobenchmark itself would be a Gradle module of its own whose
dependencies have to be added to `gradle/verification-metadata.xml` with their checksums.

An iPhone has no such test of the blocklist yet: the iPhone's tests that run on a device (`iOS/UITests`) only reach the engine
through the app's screens, and importing a list goes through the system's file picker. The engine and its table are the same
code on every device, so the Mac's `micro.internal-blocklist-load-1m` and Android's `loadTime` are what there is.

## What isn't measured

- **A real network.** The line is simulated on the loopback interface; a second Mac with a cable would measure the network
  stack too.
- **uTP against others.** The simulated peers only speak TCP, so every scenario but `utp-speed` measures TCP, and
  `utp-speed` measures uTP between two of Swirl's engines. The interoperability tests run uTP with the other clients.
- **The engine's own count of its memory budget.** Memory is measured from outside, which is what people see.

## Where things are

| Path | What's in it |
| --- | --- |
| `Packages/TorrentKit/Benchmarks/run.sh` | The one command |
| `Packages/TorrentKit/Benchmarks/Sources/BenchKit` | Clocks, the kernel's counters, results, the alarm, reports, small measurements |
| `Packages/TorrentKit/Benchmarks/Sources/BenchSwarm` | The simulated peers and tracker, the content and its torrents |
| `Packages/TorrentKit/Benchmarks/Sources/BenchScenarios` | The scenarios, the engine's process, the conductor, the other clients, the phones |
| `Packages/TorrentKit/Benchmarks/Sources/swirl-internals` | The small measurements of the engine's internals |
| `Packages/TorrentKit/Benchmarks/Baselines` | A baseline for each measuring machine |
| `Packages/TorrentKit/Benchmarks/Tests` | Tests of the measuring itself: `swift test` in that folder |
| `.github/workflows/benchmarks.yml` | The nightly measurement |
| `iOS/UITests/PerformanceTests.swift` | The iPhone and iPad app |
| `Packages/TorrentKit/Tests/TorrentEngineTests/Reliability/MemoryRunTests.swift` | The process's memory beside the budget, run by `.github/workflows/reliability.yml` |
| `Android/app/src/androidTest/kotlin/app/bitrig/swirl/BlocklistLoadTest.kt` | A blocklist of a million ranges on an Android device |
