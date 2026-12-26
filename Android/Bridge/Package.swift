// swift-tools-version: 6.2
import PackageDescription

// The engine and the Mac app's model as one library for Android. build.sh builds it.
let package = Package(
  name: "SwirlBridge",
  products: [.library(name: "SwirlBridge", type: .dynamic, targets: ["SwirlBridge"])],
  dependencies: [.package(path: "../../Packages/TorrentKit")],
  targets: [
    .target(name: "SwirlJNI"),
    // Stand-ins for the few parts of UIKit that the shared model touches.
    .target(name: "UIKit"),
    .target(
      name: "SwirlBridge",
      dependencies: [
        "SwirlJNI", "UIKit", .product(name: "TorrentKit", package: "TorrentKit"), .product(name: "MediaKit", package: "TorrentKit"),
        .product(name: "CloudStorage", package: "TorrentKit"),
      ],
      linkerSettings: [.linkedLibrary("log")]),
  ],
  swiftLanguageModes: [.v6]
)
