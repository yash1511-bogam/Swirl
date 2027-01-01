import Foundation
import TorrentEngine

#if os(iOS)
import UIKit
#endif

/// The diagnostics report that the person makes and shares themselves, the same on every device: what the app and the
/// device are, and what the engine says about itself (TorrentEngine/Reliability/Diagnostics.swift). It has no names,
/// addresses or links, and nothing sends it: the apps show all of it first, and only the person shares it, or not.
enum AppDiagnostics {
  /// What the app and the device are. On Android, Kotlin says, because it knows.
  struct About: Sendable, Hashable {
    var app: String
    var system: String
    var device: String

    /// What Kotlin hands over is short and on one line.
    init(app: String, system: String, device: String) {
      func tidy(_ text: String) -> String { String(text.replacingOccurrences(of: "\n", with: " ").prefix(160)) }
      self.app = tidy(app)
      self.system = tidy(system)
      self.device = tidy(device)
    }
  }

  @MainActor static func about() -> About {
    let info = Bundle.main.infoDictionary ?? [:]
    let app = "Swirl \(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    let version = ProcessInfo.processInfo.operatingSystemVersion
    let number = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    #if os(macOS)
    let system = "macOS \(number)", kind = "Mac"
    #elseif os(iOS)
    let isPad = UIDevice.current.userInterfaceIdiom == .pad
    let system = "\(isPad ? "iPadOS" : "iOS") \(number)", kind = isPad ? "iPad" : "iPhone"
    #elseif os(Linux)
    // Swirl Server, whose engine is told more about the computer (EngineChild). The number is the kernel's.
    let system = "Linux \(number)", kind = "server"
    #else
    let system = "Android", kind = "phone"
    #endif
    #if arch(arm64)
    let architecture = "arm64"
    #elseif arch(x86_64)
    let architecture = "x86_64"
    #else
    let architecture = "other"
    #endif
    let process = ProcessInfo.processInfo
    var device = "\(kind), \(architecture), \(process.physicalMemory / 1_073_741_824) GB memory, \(process.activeProcessorCount) cores"
    #if canImport(Darwin)
    device += ", heat \(DeviceHeat(process.thermalState).rawValue)"
    device += process.isLowPowerModeEnabled ? ", saving power" : ""
    #endif
    return About(app: app, system: system, device: device)
  }

  /// The whole report, as it's shown and as it's shared.
  @MainActor static func report(store: TorrentStore, about: About, now: Date = Date()) async -> String {
    let made = ISO8601DateFormatter().string(from: now)
    var sections = [
      DiagnosticsReport.Section(
        "Swirl diagnostics report",
        [
          "Made on this device because you asked for it. It has no names, addresses or links, and Swirl doesn't send it anywhere.",
          "Made: \(made)", "App: \(about.app)", "System: \(about.system)", "Device: \(about.device)",
        ])
    ]
    sections += await store.session.diagnostics(now: now)
    return DiagnosticsReport(sections: sections).text
  }
}
