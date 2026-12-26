// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "TorrentKit",
  platforms: [.macOS(.v26), .iOS(.v26)],
  products: [
    .library(name: "TorrentKit", targets: ["TorrentCore", "TorrentEngine"]),
    .library(name: "MediaKit", targets: ["MediaKit"]),
    .library(name: "CloudStorage", targets: ["CloudStorage"]),
  ],
  // Messages people can see use `String(localized:)`, which looks them up in the app's String Catalog
  // (App/Localizable.xcstrings). Add new ones there too.
  targets: [
    // Pure protocol and data model code: bencode, metainfo, magnet links, piece selection,
    // hashing and verification. No networking, no file I/O beyond torrent creation.
    .target(name: "TorrentCore"),
    // Networking, peer wire protocol, trackers, DHT, discovery, storage and the session.
    .target(
      name: "TorrentEngine",
      dependencies: ["TorrentCore"],
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    // Video and audio downloads: options, yt-dlp's arguments and output, and the tools it needs.
    .target(name: "MediaKit"),
    // Cloud storage: a driver for each service, and the encrypted file that holds their keys.
    .target(name: "CloudStorage", dependencies: ["CCurl"]),
    // FTP, with macOS's libcurl or, on iOS, a client of its own on top of Secure Transport.
    .target(
      name: "CCurl",
      linkerSettings: [
        .linkedLibrary("curl", .when(platforms: [.macOS])), .linkedFramework("Security", .when(platforms: [.iOS])),
        .linkedFramework("CoreFoundation", .when(platforms: [.iOS])),
      ]),
    .testTarget(name: "CloudStorageTests", dependencies: ["CloudStorage"]),
    .testTarget(name: "MediaKitTests", dependencies: ["MediaKit"]),
    .testTarget(name: "TorrentCoreTests", dependencies: ["TorrentCore"]),
    .testTarget(name: "TorrentEngineTests", dependencies: ["TorrentEngine", "TorrentCore"]),
  ],
  swiftLanguageModes: [.v6]
)

// Lets the tests on a Mac use the FTP client that's meant for iOS.
if Context.environment["SWIRL_OWN_FTP"] != nil {
  for target in package.targets where target.name == "CCurl" {
    target.cSettings = [.define("CCURL_OWN")]
    target.linkerSettings = [.linkedFramework("Security"), .linkedFramework("CoreFoundation")]
  }
}

// Android has none of Apple's frameworks, so small stand-ins take their place. See Android/README.md.
if Context.environment["SWIRL_ANDROID"] != nil {
  package.dependencies += [
    .package(url: "https://github.com/apple/swift-crypto", exact: "5.4.0"),
    .package(url: "https://github.com/swiftlang/swift-toolchain-sqlite", exact: "1.0.13"),
  ]
  // These start programs that only a Mac has.
  package.targets.removeAll { $0.name == "CloudStorageTests" }
  let standIns = ["Network", "OSLog", "SQLite3", "UniformTypeIdentifiers", "AndroidSupport"]
  for target in package.targets where !target.isTest && target.name != "CCurl" {
    target.dependencies += standIns.map { .target(name: $0) }
    target.dependencies += ["Crypto", "CryptoExtras"].map { .product(name: $0, package: "swift-crypto") }
    target.linkerSettings = nil
  }
  package.targets += standIns.map { name in
    .target(
      name: name, dependencies: name == "SQLite3" ? [.product(name: "SwiftToolchainCSQLite", package: "swift-toolchain-sqlite")] : [],
      path: "Android/\(name)", linkerSettings: name == "OSLog" ? [.linkedLibrary("log")] : [])
  }
  for target in package.targets where target.name == "CCurl" {
    target.linkerSettings = ["ssl", "crypto", "z"].map { .linkedLibrary($0) }
  }
}
