// swift-tools-version: 6.2
import PackageDescription

// Measurements of Swirl's engine: fixed scenarios against peers and destinations simulated on this Mac, small measurements of
// the parts that cost most, the same scenarios with qBittorrent and Transmission, and the comparison with a stored baseline
// that raises the alarm. `run.sh` builds and runs all of it; Docs/PERFORMANCE.md explains the numbers.
let package = Package(
  name: "SwirlBenchmarks",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "swirl-bench", targets: ["swirl-bench"]),
    .executable(name: "swirl-internals", targets: ["swirl-internals"]),
  ],
  dependencies: [.package(path: "..")],
  targets: [
    // Clocks, what a process uses, results, baselines, the comparison that raises the alarm, and small measurements.
    .target(name: "BenchKit"),
    // Peers, a tracker and content that are simulated on this Mac, and the torrents for that content. Only self-made data,
    // and only the loopback interface.
    .target(name: "BenchSwarm", dependencies: ["BenchKit", .product(name: "TorrentKit", package: "TorrentKit")]),
    // What each scenario is, the side of it that runs Swirl's engine, the other clients, and the phones.
    .target(name: "BenchScenarios", dependencies: ["BenchKit", "BenchSwarm", .product(name: "TorrentKit", package: "TorrentKit")]),
    .executableTarget(name: "swirl-bench", dependencies: ["BenchKit", "BenchSwarm", "BenchScenarios"]),
    // Small measurements of what the engine keeps internal. run.sh builds it on its own with `-enable-testing`, so that the
    // scenarios still measure the engine as the apps build it.
    .executableTarget(name: "swirl-internals", dependencies: ["BenchKit", .product(name: "TorrentKit", package: "TorrentKit")]),
    .testTarget(
      name: "BenchmarkTests", dependencies: ["BenchKit", "BenchSwarm", "BenchScenarios", .product(name: "TorrentKit", package: "TorrentKit")]),
  ],
  swiftLanguageModes: [.v6]
)
