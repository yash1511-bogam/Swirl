import Foundation
import TorrentEngine

extension Engine {
  /// `cloudSeeding.estimate`: what seeding from the cloud would read from the services, for the page that turns it on.
  /// The setting itself is "cloudSeeding"; what each transfer offers and has read this month comes with every `update`, as
  /// a transfer's `cloudSeeding`, and `torrent.recheck` checks a transfer's files in the cloud.
  func cloudSeedingCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "cloudSeeding.estimate": return JSON.encode(await store.session.cloudSeedingEstimate())
    default: throw BridgeError.unknownMethod(method)
    }
  }
}
