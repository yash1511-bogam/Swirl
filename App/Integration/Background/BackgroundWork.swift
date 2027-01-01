import AppKit
import OSLog
import ServiceManagement
import TorrentEngine
import notify

/// "Keep working in the background": once the app has quit, Swirl goes on without windows, from login to logout. It's a
/// launchd agent, `Background/app.bitrig.swirl.background.plist` in `Contents/Library/LaunchAgents`, which SMAppService registers
/// and System Settings › General › Login Items & Extensions lists, where the person can see it and switch it off.
///
/// Its program is Swirl's own, started with `--background` (BackgroundAgent.swift). A helper of its own would have a sandbox
/// container, settings, keychain items and folder permissions of its own, and on a Mac Swirl has no App Group to share them.
enum BackgroundWork {
  static let label = "app.bitrig.swirl.background"
  static let argument = "--background"
  /// The person's choice, which `AppSettings` keeps. The background part reads it before it makes the settings.
  static let settingKey = "keepsWorkingInBackground"
  /// Asks the background part to give the library back, because an app opened.
  static let handOverNotification = "app.bitrig.swirl.background.handOver"
  static let logger = Logger(subsystem: "Swirl", category: "Background")

  private static var service: SMAppService { .agent(plistName: label + ".plist") }

  /// What macOS says about it.
  enum Status: Equatable {
    case off
    case on
    /// Switched off in Login Items, or waiting for the person to allow it there.
    case needsApproval
    /// This copy has no agent that macOS can use.
    case unavailable
  }

  static var status: Status {
    switch service.status {
    case .enabled: .on
    case .requiresApproval: .needsApproval
    case .notFound: .unavailable
    case .notRegistered: .off
    @unknown default: .off
    }
  }

  /// Registers the agent or takes it away. Returns what went wrong, in words, or nil.
  static func turn(_ on: Bool) -> String? {
    do {
      if on { try service.register() } else { try service.unregister() }
      return nil
    } catch {
      // Registered already, or waiting for the person's approval: both are what was asked for.
      let now = status
      if on && (now == .on || now == .needsApproval) || !on && now == .off { return nil }
      logger.error("Couldn't change the background part: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")
      return on ? misplacedWords : stillOnWords
    }
  }

  /// When macOS can't run the agent of this copy, as from a disk image or a folder it moved Swirl out of.
  static var misplacedWords: String {
    String(localized: "Swirl can’t work in the background from where it is now. Move it to the Applications folder, open it from there and try again.")
  }

  static var stillOnWords: String {
    String(localized: "Swirl couldn’t stop working in the background. Switch it off in System Settings › General › Login Items & Extensions.")
  }

  /// Makes macOS's registration follow the person's choice again where macOS forgot it, as after Swirl moved. A no in Login
  /// Items stays the person's. Backups leave this choice out, so a restore on another Mac registers nothing.
  @MainActor
  static func reconcile(with settings: AppSettings) {
    switch (settings.keepsWorkingInBackground, status) {
    case (true, .off): _ = turn(true)
    case (false, .on), (false, .needsApproval): _ = turn(false)
    default: break
    }
  }

  /// Asks a background part that runs the library to save and give it back.
  static func askToHandOver() { _ = notify_post(handOverNotification) }

  static func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}
