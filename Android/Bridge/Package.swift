// swift-tools-version: 6.2
import PackageDescription

// The engine and the Mac app's model as one library for Android, which build.sh builds. Without SWIRL_ANDROID it's the same
// library, without JNI, for a program that hosts the engine itself, such as Swirl Server on Linux (`EngineHost`, Host.swift).
let isAndroid = Context.environment["SWIRL_ANDROID"] != nil

let package = Package(
  name: "SwirlBridge",
  // TorrentKit's own, which also counts where this builds on a Mac, such as for Swirl Server's tools there.
  platforms: [.macOS(.v26), .iOS(.v26)],
  products: [.library(name: "SwirlBridge", type: isAndroid ? .dynamic : nil, targets: ["SwirlBridge"])],
  dependencies: [.package(path: "../../Packages/TorrentKit")],
  targets: [
    // Stand-ins for the few parts of UIKit that the shared model touches.
    .target(name: "UIKit"),
    .target(
      name: "SwirlBridge",
      dependencies: [
        "UIKit", .product(name: "TorrentKit", package: "TorrentKit"), .product(name: "MediaKit", package: "TorrentKit"),
        .product(name: "CloudStorage", package: "TorrentKit"),
      ],
      linkerSettings: isAndroid ? [.linkedLibrary("log")] : nil),
  ],
  swiftLanguageModes: [.v6]
)

if isAndroid {
  package.targets.append(.target(name: "SwirlJNI"))
  for target in package.targets where target.name == "SwirlBridge" { target.dependencies.insert("SwirlJNI", at: 0) }
}
