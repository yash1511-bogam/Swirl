// swift-tools-version: 6.2
import PackageDescription

// Swirl Server's own attack tests (fuzzing): the readers of what browsers and other programs send to the server, fed damaged
// input millions of times with the engine's driver (Packages/TorrentKit/Fuzz, FuzzKit). run.sh builds and runs them with the
// same commands as the engine's. The entrances live beside the server's tests, which replay everything that ever broke one:
// see Docs/BUILDING.md. A package of its own, so that the server's builds and the engine's attack tests stay as they are.
let package = Package(
  name: "SwirlServerFuzz",
  platforms: [.macOS(.v26)],
  products: [.executable(name: "swirl-server-fuzz", targets: ["swirl-server-fuzz"])],
  dependencies: [
    .package(path: ".."), .package(path: "../../Packages/TorrentKit/Fuzz"), .package(path: "../../Packages/TorrentKit"),
    // The server's, for its passkeys' keys.
    .package(url: "https://github.com/apple/swift-crypto", exact: "5.4.0"),
  ],
  targets: [
    // The entrances, linked from the server's test folders, and the list of them. They use what the server keeps internal, so
    // run.sh builds with `-enable-testing`.
    .target(
      name: "ServerFuzzTargets",
      dependencies: [
        .product(name: "FuzzKit", package: "Fuzz"), .product(name: "ServerCore", package: "Server"), .product(name: "ServerWeb", package: "Server"),
        .product(name: "Compatibility", package: "Server"), .product(name: "RemoteKit", package: "TorrentKit"),
        .product(name: "Crypto", package: "swift-crypto"),
      ],
      swiftSettings: [.enableUpcomingFeature("MemberImportVisibility")]),
    // One program for all of them: the built-in driver, or libFuzzer's entry point when built with SWIRL_LIBFUZZER.
    .executableTarget(name: "swirl-server-fuzz", dependencies: [.product(name: "FuzzKit", package: "Fuzz"), "ServerFuzzTargets"]),
  ],
  swiftLanguageModes: [.v6]
)
