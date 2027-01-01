// swift-tools-version: 6.2
import Foundation
import PackageDescription

let package = Package(
  name: "TorrentKit",
  platforms: [.macOS(.v26), .iOS(.v26)],
  products: [
    // The apps link this one, so everything they share comes with it.
    .library(name: "TorrentKit", targets: ["TorrentCore", "TorrentEngine", "NetworkRoute", "DownloadKit", "RemoteKit", "RemoteModel"]),
    .library(name: "MediaKit", targets: ["MediaKit"]),
    .library(name: "CloudStorage", targets: ["CloudStorage"]),
    // Remote control alone, for programs that only talk to a server, such as the command line `swirl` (Server/CommandLine).
    .library(name: "RemoteKit", targets: ["RemoteKit"]),
  ],
  // Messages people can see use `String(localized:)`, which looks them up in the app's String Catalog
  // (App/Localizable.xcstrings). Add new ones there too.
  targets: [
    // Pure protocol and data model code: bencode, metainfo, magnet links, piece selection,
    // hashing and verification. No networking, no file I/O beyond torrent creation.
    .target(name: "TorrentCore"),
    // Which way traffic takes: direct, through a proxy, through one network interface, or not at all. Everything that
    // connects asks it first, so it knows nothing about the others.
    .target(name: "NetworkRoute"),
    // Ordinary web downloads: several connections for one file, mirrors and checks.
    .target(name: "DownloadKit", dependencies: ["NetworkRoute"]),
    // Remote control: pairing, the encrypted connection and its messages, for both sides. Its connections, listener and search
    // for servers go remote control's way in the route, as everything else that connects does.
    .target(name: "RemoteKit", dependencies: ["NetworkRoute"]),
    // A paired server's engine as the apps use it instead of their own: its states in the engine's types, changes shown at
    // once and taken back when the server refuses, and its last states kept for the next start.
    .target(name: "RemoteModel", dependencies: ["RemoteKit", "TorrentEngine", "TorrentCore"]),
    // Networking, peer wire protocol, trackers, DHT, discovery, storage and the session.
    .target(
      name: "TorrentEngine",
      dependencies: ["TorrentCore", "NetworkRoute", "DownloadKit"],
      linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    // Video and audio downloads: options, yt-dlp's arguments and output, and the tools it needs.
    .target(name: "MediaKit", dependencies: ["NetworkRoute"]),
    // Cloud storage: a driver for each service, and the encrypted file that holds their keys.
    .target(name: "CloudStorage", dependencies: ["CCurl", "NetworkRoute"]),
    // libcurl, for FTP everywhere: macOS's own, the one Android's Swift SDK brings, and on iOS the one Scripts/build-curl.sh
    // builds with OpenSSL (see below). iOS checks its certificates itself, with Security.
    .target(
      name: "CCurl",
      linkerSettings: [
        .linkedLibrary("curl", .when(platforms: [.macOS])), .linkedFramework("Security", .when(platforms: [.iOS])),
        .linkedFramework("CoreFoundation", .when(platforms: [.iOS])), .linkedFramework("SystemConfiguration", .when(platforms: [.iOS])),
      ]),
    .testTarget(name: "CloudStorageTests", dependencies: ["CloudStorage", "NetworkRoute"]),
    .testTarget(name: "MediaKitTests", dependencies: ["MediaKit", "NetworkRoute"]),
    .testTarget(name: "TorrentCoreTests", dependencies: ["TorrentCore"]),
    .testTarget(name: "TorrentEngineTests", dependencies: ["TorrentEngine", "TorrentCore", "NetworkRoute", "DownloadKit"]),
    .testTarget(name: "NetworkRouteTests", dependencies: ["NetworkRoute"]),
    .testTarget(name: "DownloadKitTests", dependencies: ["DownloadKit", "NetworkRoute"]),
    .testTarget(name: "RemoteKitTests", dependencies: ["RemoteKit", "NetworkRoute"]),
    .testTarget(name: "RemoteModelTests", dependencies: ["RemoteModel", "RemoteKit", "TorrentEngine", "TorrentCore"]),
  ],
  swiftLanguageModes: [.v6]
)

// libcurl and OpenSSL for iOS, which Scripts/build-curl.sh puts in Vendor/Curl. Without them the Mac and Android build as
// they are, and on iOS ccurl.c says to run the script. SWIRL_CURL_OPENSSL=1 has the tests on a Mac use them too, for what
// macOS's libcurl can't do, such as continuing TLS 1.3 sessions.
let curlForIOS = "../../Vendor/Curl/Curl.xcframework"
if Context.environment["SWIRL_ANDROID"] == nil, FileManager.default.fileExists(atPath: Context.packageDirectory + "/" + curlForIOS) {
  let isOnMacToo = Context.environment["SWIRL_CURL_OPENSSL"] != nil
  package.targets.append(.binaryTarget(name: "Curl", path: curlForIOS))
  for target in package.targets where target.name == "CCurl" {
    target.dependencies.append(.target(name: "Curl", condition: .when(platforms: isOnMacToo ? [.iOS, .macOS] : [.iOS])))
    if isOnMacToo {
      target.linkerSettings = ["Security", "CoreFoundation", "CoreServices", "SystemConfiguration"].map { .linkedFramework($0, .when(platforms: [.macOS])) }
        + ["Security", "CoreFoundation", "SystemConfiguration"].map { .linkedFramework($0, .when(platforms: [.iOS])) }
    }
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
  // HTTP trackers over each kind of address by itself go through curl there, which has the TLS the stand-ins lack.
  for target in package.targets where target.name == "TorrentEngine" { target.dependencies.append("CCurl") }
  // TLS to HTTPS proxies (Docs/ARCHITECTURE.md, "Proxies"): a small shim over the BoringSSL that the SDK brings for its libcurl.
  package.targets.append(.target(name: "CTLS", path: "Android/CTLS", linkerSettings: [.linkedLibrary("ssl"), .linkedLibrary("crypto")]))
  for target in package.targets where target.name == "NetworkRoute" { target.dependencies.append("CTLS") }
}

// Linux, for Swirl Server: the same stand-ins as Android, a few calls of glibc that Swift's Glibc module leaves out
// (Linux/CLinux), the system's libcurl, which Foundation's URLSession there uses as well, and its OpenSSL for remote control's
// TLS (Linux/COpenSSL). A Linux machine picks this by itself, and SWIRL_LINUX where the manifest runs on another system, as
// with a Swift SDK for Linux on a Mac.
#if os(Linux)
let isLinuxHost = true
#else
let isLinuxHost = false
#endif
if Context.environment["SWIRL_ANDROID"] == nil, isLinuxHost || Context.environment["SWIRL_LINUX"] != nil {
  package.dependencies += [
    .package(url: "https://github.com/apple/swift-crypto", exact: "5.4.0"),
    .package(url: "https://github.com/swiftlang/swift-toolchain-sqlite", exact: "1.0.13"),
  ]
  // These start programs that only a Mac has.
  package.targets.removeAll { $0.name == "CloudStorageTests" }
  // Only iOS links a framework of its own for libcurl.
  package.targets.removeAll { $0.type == .binary }
  let standIns = ["Network", "OSLog", "SQLite3", "UniformTypeIdentifiers", "AndroidSupport"]
  // The tests too, which import swift-crypto and the stand-ins there.
  for target in package.targets where target.name != "CCurl" {
    target.dependencies += (standIns + ["CLinux"]).map { .target(name: $0) }
    target.dependencies += ["Crypto", "CryptoExtras"].map { .product(name: $0, package: "swift-crypto") }
    if !target.isTest { target.linkerSettings = nil }
  }
  package.targets += standIns.map { name -> Target in
    var dependencies: [Target.Dependency] = name == "Network" ? ["CLinux"] : []
    if name == "SQLite3" { dependencies.append(.product(name: "SwiftToolchainCSQLite", package: "swift-toolchain-sqlite")) }
    return .target(name: name, dependencies: dependencies, path: "Android/\(name)")
  }
  package.targets.append(.target(name: "CLinux", path: "Linux/CLinux"))
  for target in package.targets where target.name == "CCurl" {
    target.dependencies = []
    target.linkerSettings = [.linkedLibrary("curl")]
  }
  // As on Android, HTTP trackers over each kind of address by itself go through curl.
  for target in package.targets where target.name == "TorrentEngine" { target.dependencies.append("CCurl") }
  // Remote control's TLS 1.3 (Docs/REMOTE.md, "Linux"): a small shim over the system's OpenSSL 3, which Swirl Server links.
  package.targets.append(
    .target(name: "COpenSSL", path: "Linux/COpenSSL", linkerSettings: [.linkedLibrary("ssl"), .linkedLibrary("crypto")]))
  for target in package.targets where target.name == "RemoteKit" || target.name == "RemoteKitTests" { target.dependencies.append("COpenSSL") }
  // TLS to HTTPS proxies: the same shim as on Android, over this OpenSSL. The route's tests answer it with remote control's server.
  package.targets.append(.target(name: "CTLS", path: "Android/CTLS", linkerSettings: [.linkedLibrary("ssl"), .linkedLibrary("crypto")]))
  for target in package.targets where target.name == "NetworkRoute" { target.dependencies.append("CTLS") }
  for target in package.targets where target.name == "NetworkRouteTests" { target.dependencies.append("COpenSSL") }
}
