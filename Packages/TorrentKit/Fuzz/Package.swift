// swift-tools-version: 6.2
import PackageDescription

// Automatic attack tests (fuzzing): every entrance of the engine is fed damaged input, millions of times, with memory checks
// on. `run.sh` builds and runs them, with the small driver in FuzzKit or with libFuzzer where a toolchain has it. The entrances
// themselves live beside the engine's tests, which replay everything that ever broke one: see Docs/BUILDING.md.

// Cloud storage's entrances use what only Apple's systems have (CryptoKit, and the services its tests simulate), as its tests
// do, which Linux leaves out too. Everything else builds there, for libFuzzer.
#if os(Linux)
let cloud: [Target.Dependency] = []
let cloudless = ["Cloud"]
let cloudSettings: [SwiftSetting] = []
#else
let cloud: [Target.Dependency] = [.product(name: "CloudStorage", package: "TorrentKit")]
let cloudless: [String] = []
let cloudSettings: [SwiftSetting] = [.define("SWIRL_FUZZ_CLOUD")]
#endif

let package = Package(
  name: "SwirlFuzz",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "swirl-fuzz", targets: ["swirl-fuzz"]),
    // Swirl Server's attack tests use the same driver, from a package of their own (Server/ServerFuzz).
    .library(name: "FuzzKit", targets: ["FuzzKit"]),
  ],
  dependencies: [.package(path: "..")],
  targets: [
    // Corpora, mutations, coverage, and what happens when an input breaks something. It knows nothing about Swirl. It's
    // optimized even in debug builds, because it runs for every input.
    .target(name: "FuzzKit", swiftSettings: [.unsafeFlags(["-O"])]),
    // The entrances, linked from the engine's test folders, and the list of them. They use what the engine keeps internal,
    // so run.sh builds with `-enable-testing`. Each file sees the members of what it imports only: two modules have a
    // `hexString` of their own, which the test targets never see together.
    .target(
      name: "FuzzTargets",
      dependencies: ["FuzzKit", .product(name: "TorrentKit", package: "TorrentKit")] + cloud, exclude: cloudless,
      swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")] + cloudSettings),
    // One program for all of them: the built-in driver, or libFuzzer's entry point when built with SWIRL_LIBFUZZER.
    .executableTarget(name: "swirl-fuzz", dependencies: ["FuzzKit", "FuzzTargets"]),
  ],
  swiftLanguageModes: [.v6]
)
