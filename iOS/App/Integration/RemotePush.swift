import Foundation
import RemoteKit
import RemoteModel
import TorrentEngine
import UIKit

/// Notifications from a paired server while Swirl is closed. iOS only allows them through Apple's push service, which
/// only takes them from the app's publisher, so they need a service of the owner's and stay off in this build: the
/// compilation condition `SWIRL_REMOTE_PUSH` turns them on once there is one. A push says nothing but which server has news, never
/// a name; Swirl then asks that server itself and compares with what it last knew. While Swirl runs, the servers' events tell it
/// directly (`ServerNotice`).
enum RemotePush {
  /// Whether this build asks for pushes at all.
  static var isOn: Bool {
    #if SWIRL_REMOTE_PUSH
    true
    #else
    false
    #endif
  }

  /// Where the token is kept for the publisher's service, which hands it to the servers that should wake this device.
  static let tokenKey = "remotePushToken"
  /// How long a push may keep Swirl awake: iOS gives about half a minute.
  static let patience: Duration = .seconds(20)

  /// Asks iOS for this device's token, where this build has a push service. It needs the `aps-environment` entitlement too.
  @MainActor
  static func register() {
    #if SWIRL_REMOTE_PUSH
    UIApplication.shared.registerForRemoteNotifications()
    #endif
  }

  /// All a push may say: the beginning of a server's fingerprint, in hexadecimal.
  static func server(in payload: [AnyHashable: Any]) -> String? {
    guard let text = (payload["server"] as? String)?.lowercased(), (16...64).contains(text.utf8.count),
      text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
    else { return nil }
    return text
  }

  /// Transfers that finished between two values of the `update` state, by id with their names.
  static func finished(before: TransferList?, after: TransferList) -> [(id: String, name: String)] {
    guard let before else { return [] }
    let known = Dictionary(before.torrents.map { ($0.id, $0.isComplete) }, uniquingKeysWith: { first, _ in first })
    return after.torrents.filter { $0.isComplete && known[$0.id] == false }.map { ($0.id.rawValue, $0.name) }
  }

  /// Asks the server that a push named what finished there since the state this device kept, and tells of each one.
  /// - Returns: Whether the server could be asked.
  @MainActor
  static func catchUp(_ prefix: String, servers: RemoteServers, tell: @escaping @MainActor (_ name: String) -> Void) async -> Bool {
    guard let link = servers.links.first(where: { $0.id.hasPrefix(prefix) }), let connector = servers.connector else { return false }
    let before = servers.cache(for: link.id)?.load()?.states["update"].flatMap { try? RemoteDecoding.transfers($0) }
    let session = ServerSession(server: link.server, as: RemoteServers.me, using: connector, topics: ["update"])
    await session.start()
    let fresh = await withTaskGroup(of: TransferList?.self) { group -> TransferList? in
      group.addTask {
        for await view in session.views where view.isCurrent {
          if let transfers = view.transfers { return transfers }
        }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: patience)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    await session.stop()
    guard let fresh else { return false }
    for done in finished(before: before, after: fresh) { tell(String(localized: "\(done.name) on “\(link.name)”")) }
    return true
  }
}

#if SWIRL_REMOTE_PUSH
extension AppDelegate {
  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    // For the publisher's service, which alone can send to it. Servers never see it.
    UserDefaults.standard.set(deviceToken.map { String(format: "%02x", $0) }.joined(), forKey: RemotePush.tokenKey)
  }

  func application(
    _ application: UIApplication, didReceiveRemoteNotification payload: [AnyHashable: Any], fetchCompletionHandler done: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    guard let prefix = RemotePush.server(in: payload), let servers = AppModel.shared.store.servers else { return done(.noData) }
    let app = AppModel.shared
    Task { @MainActor in
      let didAsk = await RemotePush.catchUp(prefix, servers: servers) { name in
        if app.settings.notifyOnCompletion { app.notifier.finished(name, subject: .open, file: nil, isPlayable: false, sound: app.settings.playCompletionSound) }
      }
      done(didAsk ? .newData : .failed)
    }
  }
}
#endif
