import AppKit
import MediaKit
import SwiftUI
import TorrentEngine
import UserNotifications
import WidgetKit

/// Opens app windows from AppKit contexts (menu bar, notifications, intents).
@MainActor
final class WindowRouter {
  var openWindow: OpenWindowAction?

  var hasMainWindow: Bool { NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("main") == true } }

  func showMainWindow() {
    NSApp.activate()
    WindowGrouping.dismissCompanions()
    if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true }) {
      window.makeKeyAndOrderFront(nil)
    } else if let openWindow {
      openWindow(id: "main")
    } else {
      // Before any SwiftUI view has appeared there's no `openWindow` action yet; the scene's
      // own Window menu item opens it the same way.
      openScene(titled: "Swirl")
    }
  }

  private func openScene(titled title: String) {
    guard let menu = NSApp.windowsMenu, let index = menu.items.firstIndex(where: { $0.title == title }) else { return }
    menu.performActionForItem(at: index)
  }

  func showMiniPanel() {
    openWindow?(id: "mini")
  }

  func showHelp() {
    NSApp.activate()
    openWindow?(id: "help")
  }

  func showSettings() {
    NSApp.activate()
    if let openWindow {
      openWindow(id: "settings")
    } else if let menu = NSApp.mainMenu?.items.first?.submenu, let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
      // Before the main window has appeared, use the app menu's own Settings item.
      menu.performActionForItem(at: index)
    }
  }
}

/// Whether Swirl opens torrent files and magnet links, as chosen in Settings or at setup.
@MainActor
enum DefaultTorrentApp {
  static var isDefault: Bool {
    NSWorkspace.shared.urlForApplication(toOpen: .torrent)?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
  }

  static func makeDefault() async {
    let app = Bundle.main.bundleURL
    try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: .torrent)
    try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "magnet")
  }
}

/// Publishes the shared transfer summary for widgets, the control and Shortcuts. See `WidgetPace` for when.
@MainActor
final class WidgetBridge {
  private let pace = WidgetPace()

  func publish(_ update: SessionUpdate, media: [MediaItem], active: ActiveTransfers, alternativeSpeeds: Bool, includeCompleted: Bool) {
    let state = SharedTransferState(update, media: media, active: active, alternativeSpeeds: alternativeSpeeds, includeCompleted: includeCompleted)
    // They can lie on the desktop beside the app, where everyone sees whether both say the same.
    guard pace.publish(state, pause: 15) else { return }
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadAllControls()
  }

  /// Ends a widget process left over from before an update, then has the new one draw every widget again.
  func appDidLaunch() {
    WidgetProcess.announceLaunch()
    Task {
      try? await Task.sleep(for: .seconds(2))
      WidgetCenter.shared.reloadAllTimelines()
      ControlCenter.shared.reloadAllControls()
    }
  }

  func appWillTerminate() {
    SharedTransferState.modify { $0.stop() }
    WidgetCenter.shared.reloadAllTimelines()
  }
}

/// Receives commands from widgets, controls and intents via a Darwin notification.
@MainActor
final class CommandObserver {
  private let handler: ([SharedCommand]) -> Void
  private var isClosed = false

  init(handler: @escaping ([SharedCommand]) -> Void) {
    self.handler = handler
    for name in [SharedCommands.notificationName, SharedCommands.formerNotificationName] {
      CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
        { _, observer, _, _, _ in
          guard let observer else { return }
          let instance = Unmanaged<CommandObserver>.fromOpaque(observer).takeUnretainedValue()
          Task { @MainActor in instance.drain() }
        },
        name as CFString, nil, .deliverImmediately)
    }
  }

  deinit {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
  }

  /// Takes no more commands, once the engine ends: what comes then waits in the queue for whoever runs next.
  func close() {
    guard !isClosed else { return }
    isClosed = true
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
  }

  func drain() {
    guard !isClosed else { return }
    let commands = SharedCommands.drain()
    if !commands.isEmpty { handler(commands) }
  }
}

/// Native notifications for finished and failed transfers.
@MainActor
final class CompletionNotifier: NSObject, UNUserNotificationCenterDelegate {
  static let completedCategory = "TRANSFER_COMPLETE"
  static let revealAction = "REVEAL"
  var onOpen: ((TorrentID?) -> Void)?
  var onReveal: ((TorrentID) -> Void)?
  var onOpenMedia: (() -> Void)?
  var onRevealMedia: ((String) -> Void)?
  private let center = UNUserNotificationCenter.current()

  func configure() {
    center.delegate = self
    let reveal = UNNotificationAction(identifier: Self.revealAction, title: String(localized: "Show in Finder"), options: [.foreground])
    center.setNotificationCategories([
      UNNotificationCategory(identifier: Self.completedCategory, actions: [reveal], intentIdentifiers: [])
    ])
  }

  /// Asks for permission when the person turns notifications on in Settings.
  func requestAuthorization() async -> Bool {
    (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
  }

  var authorizationStatus: UNAuthorizationStatus {
    get async { await center.notificationSettings().authorizationStatus }
  }

  /// Takes away what was said about downloads that aren't there any more: there's nothing left to play, open or share.
  func tidy(_ ids: Set<String>) {
    center.getDeliveredNotifications { shown in
      let gone = shown.filter { note in
        let info = note.request.content.userInfo
        guard let id = info["torrent"] as? String ?? info["media"] as? String else { return false }
        return !ids.contains(id)
      }
      if !gone.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: gone.map(\.request.identifier)) }
    }
  }

  func post(title: String, body: String, id: TorrentID, sound: Bool, category: String? = nil) {
    post(title: title, body: body, info: ["torrent": id.rawValue], sound: sound, category: category)
  }

  func post(title: String, body: String, mediaID: String, sound: Bool) {
    post(title: title, body: body, info: ["media": mediaID], sound: sound, category: Self.completedCategory)
  }

  /// About uploads to the cloud, which have nothing to show in Finder.
  func post(title: String, body: String, sound: Bool) {
    post(title: title, body: body, info: [:], sound: sound, category: nil)
  }

  private func post(title: String, body: String, info: [String: String], sound: Bool, category: String?) {
    Task {
      var status = await center.notificationSettings().authorizationStatus
      if status == .notDetermined {
        // First event: deliver quietly to Notification Center without interrupting.
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .provisional])
        status = await center.notificationSettings().authorizationStatus
      }
      guard status == .authorized || status == .provisional else { return }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.userInfo = info
      content.threadIdentifier = "transfers"
      if let category { content.categoryIdentifier = category }
      if sound { content.sound = .default }
      try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    let raw = response.notification.request.content.userInfo["torrent"] as? String
    let media = response.notification.request.content.userInfo["media"] as? String
    let action = response.actionIdentifier
    await MainActor.run {
      if let media {
        if action == Self.revealAction { onRevealMedia?(media) } else { onOpenMedia?() }
        return
      }
      let id = raw.map { TorrentID(rawValue: $0) }
      if action == Self.revealAction, let id {
        onReveal?(id)
      } else {
        onOpen?(id)
      }
    }
  }
}
