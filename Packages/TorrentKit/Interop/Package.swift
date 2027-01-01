// swift-tools-version: 6.2
import PackageDescription

// Tests Swirl's engine against other BitTorrent clients in a closed network of containers. See Docs/COMPATIBILITY.md.
let package = Package(
  name: "Interop",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "interop", targets: ["interop"]),
    .executable(name: "swirl-node", targets: ["SwirlNode"]),
  ],
  dependencies: [.package(path: "..")],
  targets: [
    // The matrix, the other clients' interfaces, the containers, the data and the reports. It only needs TorrentCore, for
    // making and reading torrents, so it doesn't change when Swirl moves into the network.
    .target(name: "InteropKit", dependencies: [.product(name: "TorrentKit", package: "TorrentKit")]),
    // Swirl's engine in a process of its own, driven with one JSON message per line on standard input and output. It runs
    // on the Mac beside the containers until the engine runs on Linux, and then in a container of the network.
    .executableTarget(name: "SwirlNode", dependencies: ["InteropKit", .product(name: "TorrentKit", package: "TorrentKit")]),
    .executableTarget(name: "interop", dependencies: ["InteropKit"]),
    .testTarget(name: "InteropKitTests", dependencies: ["InteropKit", .product(name: "TorrentKit", package: "TorrentKit")]),
  ],
  swiftLanguageModes: [.v6]
)
