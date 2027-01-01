// swift-tools-version: 6.2
import PackageDescription

// Swirl Server: the engine, the shared model and the Android bridge's calls as one program for Linux, with an engine for
// each person, a status address, numbers for monitoring and playing on other devices. It builds on Linux only, where
// Packages/TorrentKit takes its Linux part by itself. Docs/SERVER.md is for owners, Docs/ARCHITECTURE.md says how it works.
// The command line `swirl` builds on the Mac as well: `swift build --product swirl`.
let package = Package(
  name: "SwirlServer",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "swirl-server", targets: ["SwirlServer"]), .executable(name: "swirl", targets: ["SwirlCommand"]),
    // For the server's attack tests (Server/ServerFuzz), a package of its own that feeds these readers damaged input.
    .library(name: "ServerCore", targets: ["ServerCore"]), .library(name: "ServerWeb", targets: ["ServerWeb"]),
    .library(name: "Compatibility", targets: ["Compatibility"]),
  ],
  dependencies: [
    .package(path: "../Android/Bridge"), .package(path: "../Packages/TorrentKit"),
    // The same as Packages/TorrentKit's on Linux, for SHA-256 and HMAC where there's no CryptoKit.
    .package(url: "https://github.com/apple/swift-crypto", exact: "5.4.0"),
  ],
  targets: [
    // What needs no engine: the settings file, the numbers, messages between the processes, stopping, keys and space. It
    // only needs Foundation, so its tests check all of it without starting anything.
    .target(name: "ServerCore"),
    // Transmission's RPC and qBittorrent's WebUI API, as calls of the bridge's dispatcher: only the engine's calls and
    // states come from outside, so its tests need no engine either.
    .target(
      name: "Compatibility",
      dependencies: [
        "ServerCore", .product(name: "RemoteKit", package: "TorrentKit"),
        .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
      ],
      path: "Compatibility"),
    // The server's half of the web page that's only data: WebAuthn's checks, with a CBOR and a JSON reader of their own,
    // and what else signing in and the socket need. swift-crypto on every system, for RSA and Ed25519 keys, so its tests run
    // on a Mac as well.
    .target(
      name: "ServerWeb",
      dependencies: [.product(name: "Crypto", package: "swift-crypto"), .product(name: "CryptoExtras", package: "swift-crypto")]),
    .executableTarget(
      name: "SwirlServer",
      dependencies: [
        "ServerCore", "Compatibility", "ServerWeb", .product(name: "SwirlBridge", package: "Bridge"), .product(name: "TorrentKit", package: "TorrentKit"),
        .product(name: "CloudStorage", package: "TorrentKit"),
      ]),
    // The command line `swirl`: commands, their words and output, and the connections to a server on this computer or a
    // paired one. The program itself is only its start.
    .target(name: "SwirlCLI", dependencies: ["ServerCore", "Compatibility", .product(name: "RemoteKit", package: "TorrentKit")], path: "CommandLine/SwirlCLI"),
    .executableTarget(name: "SwirlCommand", dependencies: ["SwirlCLI"], path: "CommandLine/swirl"),
    .testTarget(name: "ServerCoreTests", dependencies: ["ServerCore"]),
    // The program's own parts that need no process and no network: its answers to wrong use, the start message an engine
    // reads, the status address and playing before any engine is there, and what a call to an engine that isn't running
    // gets. Only on Linux, where the program builds.
    .testTarget(name: "SwirlServerTests", dependencies: [.target(name: "SwirlServer", condition: .when(platforms: [.linux])), "ServerCore"]),
    .testTarget(name: "CompatibilityTests", dependencies: ["Compatibility", "ServerCore", .product(name: "RemoteKit", package: "TorrentKit")]),
    .testTarget(name: "CommandLineTests", dependencies: ["SwirlCLI", "ServerCore", .product(name: "RemoteKit", package: "TorrentKit")]),
    .testTarget(
      name: "ServerWebTests",
      dependencies: ["ServerWeb", .product(name: "Crypto", package: "swift-crypto"), .product(name: "CryptoExtras", package: "swift-crypto")]),
  ],
  swiftLanguageModes: [.v6]
)
