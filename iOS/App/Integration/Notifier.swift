import QuickLookThumbnailing
import TorrentEngine
import UIKit
import UserNotifications

/// Notifications for finished and failed transfers, with what the person probably wants to do next.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
  enum Subject: Equatable {
    case torrent(TorrentID)
    case media(String)
    case open
  }
  enum Action: String { case play = "PLAY", files = "FILES", share = "SHARE", retry = "RETRY", open = "OPEN" }

  private static let finished = "TRANSFER_COMPLETE", playable = "TRANSFER_COMPLETE_PLAYABLE", failed = "TRANSFER_FAILED"
  var onAction: ((Subject, Action) -> Void)?
  private let center = UNUserNotificationCenter.current()

  func configure() {
    center.delegate = self
    func action(_ action: Action, _ title: String, _ symbol: String) -> UNNotificationAction {
      UNNotificationAction(identifier: action.rawValue, title: title, options: [.foreground], icon: .init(systemImageName: symbol))
    }
    let files = action(.files, String(localized: "Show in Files"), "folder")
    let share = action(.share, String(localized: "Share"), "square.and.arrow.up")
    center.setNotificationCategories([
      UNNotificationCategory(
        identifier: Self.playable, actions: [action(.play, String(localized: "Play"), "play.fill"), files, share], intentIdentifiers: []),
      UNNotificationCategory(identifier: Self.finished, actions: [files, share], intentIdentifiers: []),
      UNNotificationCategory(
        identifier: Self.failed,
        actions: [
          UNNotificationAction(
            identifier: Action.retry.rawValue, title: String(localized: "Try Again"), options: [.foreground],
            icon: .init(systemImageName: "arrow.clockwise"))
        ], intentIdentifiers: []),
    ])
  }

  func requestAuthorization() async -> Bool {
    (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
  }

  var status: UNAuthorizationStatus {
    get async { await center.notificationSettings().authorizationStatus }
  }

  /// How many downloads finished while nobody was looking.
  func setBadge(_ count: Int) { center.setBadgeCount(count) }

  func clearDelivered() { center.removeAllDeliveredNotifications() }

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

  /// - Parameter file: What was downloaded, for a picture of it.
  func finished(_ name: String, subject: Subject, file: URL?, isPlayable: Bool, sound: Bool) {
    Task {
      await post(
        title: String(localized: "Download Complete"), body: name, subject: subject, category: isPlayable ? Self.playable : Self.finished,
        sound: sound, picture: await Self.picture(of: file))
    }
  }

  /// What a category did once a transfer was finished.
  func afterwards(_ title: String, body: String, subject: Subject) {
    Task { await post(title: title, body: body, subject: subject, category: Self.finished, sound: false, picture: nil) }
  }

  /// Everything on its way to the cloud arrived.
  func uploaded(_ count: Int, name: String, sound: Bool) {
    Task { await post(title: UploadNotice.title(count: count), body: UploadNotice.body(count: count, name: name), subject: .open, category: "", sound: sound, picture: nil) }
  }

  /// The same for a paired server's uploads, in words that name the server (`ServerNotice`).
  func uploaded(title: String, body: String, sound: Bool) {
    Task { await post(title: title, body: body, subject: .open, category: "", sound: sound, picture: nil) }
  }

  func failed(_ name: String, reason: String, subject: Subject) {
    Task { await post(title: String(localized: "“\(name)” Stopped"), body: reason, subject: subject, category: Self.failed, sound: false, picture: nil) }
  }

  private func post(title: String, body: String, subject: Subject, category: String, sound: Bool, picture: URL?) async {
    var status = await self.status
    if status == .notDetermined {
      // First event: deliver quietly, without interrupting anyone with a question.
      _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge, .provisional])
      status = await self.status
    }
    guard status == .authorized || status == .provisional else { return }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.threadIdentifier = "transfers"
    content.categoryIdentifier = category
    switch subject {
    case .torrent(let id): content.userInfo = ["torrent": id.rawValue]
    case .media(let id): content.userInfo = ["media": id]
    case .open: break
    }
    if sound { content.sound = .default }
    if let picture, let attachment = try? UNNotificationAttachment(identifier: "picture", url: picture) { content.attachments = [attachment] }
    try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
  }

  /// A frame of the video, the cover, or the picture itself. Files without one get none.
  private static func picture(of file: URL?) async -> URL? {
    guard let file, FileManager.default.fileExists(atPath: file.path) else { return nil }
    let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 320, height: 320), scale: 2, representationTypes: .thumbnail)
    guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage, let data = image.jpegData(compressionQuality: 0.8)
    else { return nil }
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
    return (try? data.write(to: url)) == nil ? nil : url
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .list, .sound]
  }

  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
    let info = response.notification.request.content.userInfo
    let subject: Subject =
      if let id = info["torrent"] as? String { .torrent(TorrentID(rawValue: id)) }
      else if let id = info["media"] as? String { .media(id) }
      else { .open }
    let action = Action(rawValue: response.actionIdentifier) ?? .open
    await MainActor.run { onAction?(subject, action) }
  }
}
