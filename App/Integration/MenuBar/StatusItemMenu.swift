import AppKit
import TorrentEngine

/// The menu shown by right-clicking or Control-clicking the menu bar item.
@MainActor
final class StatusItemMenu: NSObject {
  private let store: TorrentStore
  private let settings: AppSettings
  private let router: WindowRouter
  private let updates: UpdateController

  init(store: TorrentStore, settings: AppSettings, router: WindowRouter, updates: UpdateController) {
    self.store = store
    self.settings = settings
    self.router = router
    self.updates = updates
  }

  /// Built each time it opens, so titles, checkmarks and availability are current.
  func makeMenu() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false

    menu.addItem(.sectionHeader(title: summary))
    menu.addItem(command(String(localized: "Open Swirl"), "macwindow", #selector(openMainWindow)))
    menu.addItem(command(String(localized: "Mini Transfers"), "pip", #selector(openMiniPanel)))
    menu.addItem(.separator())

    menu.addItem(command(String(localized: "Open Torrent File…"), "document.badge.plus", #selector(openTorrentFile)))
    menu.addItem(command(String(localized: "Add Magnet Link…"), "link.badge.plus", #selector(addMagnetLink)))
    menu.addItem(command(String(localized: "Download Video or Audio…"), "play.rectangle.on.rectangle", #selector(downloadMedia)))
    menu.addItem(.separator())

    menu.addItem(command(String(localized: "Resume All"), "play.fill", #selector(resumeAll), enabled: store.canResumeAnyHere))
    menu.addItem(command(String(localized: "Pause All"), "pause.fill", #selector(pauseAll), enabled: store.canPauseAnyHere))
    let speeds = command(String(localized: "Alternative Speed Limits"), "tortoise", #selector(toggleAlternativeSpeeds))
    speeds.state = settings.alternativeSpeedsEnabled ? .on : .off
    menu.addItem(speeds)
    menu.addItem(.separator())

    if let update = updates.available {
      let title = switch update.stage {
      case .found: String(localized: "Update to Version \(update.version)…")
      case .ready: String(localized: "Install Update and Restart")
      case .downloading, .preparing, .installing: update.fraction.map { "\(update.title) – \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? update.title
      }
      menu.addItem(command(title, "arrow.down.circle", #selector(updateSwirl)))
    } else {
      menu.addItem(
        command(String(localized: "Check for Updates…"), "arrow.triangle.2.circlepath", #selector(checkForUpdates), enabled: !updates.isChecking))
    }
    menu.addItem(command(String(localized: "Settings…"), "gear", #selector(openSettings)))
    menu.addItem(command(String(localized: "Swirl Help"), "questionmark.circle", #selector(openHelp)))
    menu.addItem(command(String(localized: "Quit Swirl"), "power", #selector(quit)))
    return menu
  }

  /// This Mac's own, also while the window shows a paired server's: the menu bar is this Mac's.
  private var summary: String {
    let downloading = store.countHere(.downloading)
    let seeding = store.countHere(.seeding)
    switch (downloading, seeding) {
    case (0, 0): return String(localized: "No Active Transfers")
    case (_, 0): return String(localized: "\(downloading) Downloading")
    case (0, _): return String(localized: "\(seeding) Seeding")
    default:
      return [String(localized: "\(downloading) Downloading"), String(localized: "\(seeding) Seeding")].formatted(.list(type: .and, width: .narrow))
    }
  }

  private func command(_ title: String, _ symbol: String, _ action: Selector, enabled: Bool = true) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    item.isEnabled = enabled
    return item
  }

  @objc private func openMainWindow() { router.showMainWindow() }
  @objc private func openMiniPanel() { router.showMiniPanel() }
  @objc private func openTorrentFile() {
    router.showMainWindow()
    store.isImportingTorrentFile = true
  }
  @objc private func addMagnetLink() {
    router.showMainWindow()
    store.isAddingMagnet = true
  }
  @objc private func downloadMedia() {
    router.showMainWindow()
    store.downloadMedia()
  }
  @objc private func resumeAll() { store.resumeAllHere() }
  @objc private func pauseAll() { store.pauseAllHere() }
  @objc private func toggleAlternativeSpeeds() { store.toggleAlternativeSpeeds() }
  @objc private func checkForUpdates() { updates.checkForUpdates() }
  @objc private func updateSwirl() {
    updates.update()
    // There's nothing else to see it on.
    if updates.available?.isMoving == true { updates.showWindow() }
  }
  @objc private func openSettings() { router.showSettings() }
  @objc private func openHelp() { router.showHelp() }
  @objc private func quit() { NSApp.terminate(nil) }
}
