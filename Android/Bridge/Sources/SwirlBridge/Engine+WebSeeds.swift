import Foundation
import TorrentEngine

extension Engine {
  /// Web seeds of one transfer:
  /// - `torrent.addWebSeed` {id, url, kind?} → nil: adds a web server with the torrent's files, or with `kind` "script" a
  ///   script that hands out pieces (BEP 17). Throws with words people read, such as for a private torrent.
  /// - `torrent.removeWebSeed` {id, url} → nil
  /// - `torrent.setWebSeedEnabled` {id, url, on} → nil: turning one on lets one that wasn't used anymore try again.
  /// - `torrent.setWebSeedsEnabled` {id, on} → nil: all of a transfer's web seeds.
  /// Their state is `webSeeds` and `webSeedsAreOff` in `torrent.details`.
  static func isWebSeedMethod(_ name: String) -> Bool {
    ["torrent.addWebSeed", "torrent.removeWebSeed", "torrent.setWebSeedEnabled", "torrent.setWebSeedsEnabled"].contains(name)
  }

  func webSeedCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "torrent.addWebSeed":
      let kind = a.optionalText("kind").flatMap(WebSeedAddress.Kind.init(rawValue:)) ?? .files
      try await session.addWebSeed(try a.torrent(), url: try a.text("url"), kind: kind)
    case "torrent.removeWebSeed": await session.removeWebSeed(try a.torrent(), url: try a.text("url"))
    case "torrent.setWebSeedEnabled": await session.setWebSeedEnabled(try a.torrent(), url: try a.text("url"), enabled: a.flag("on"))
    case "torrent.setWebSeedsEnabled": await session.setWebSeedsEnabled(try a.torrent(), enabled: a.flag("on"))
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }
}

extension JSON {
  /// A web seed as the Trackers part shows it. `stateText` and `message` are in the person's language.
  static func webSeed(_ s: WebSeedStatus) -> Object {
    object([
      "url": s.url, "host": s.host, "kind": s.kind.rawValue, "origin": s.origin.rawValue, "isEnabled": s.isEnabled, "state": s.state.rawValue,
      "stateText": s.state.label, "downloadRate": s.downloadRate, "downloaded": s.downloaded, "connections": s.connections, "message": s.message,
      "retryDate": s.retryDate?.timeIntervalSince1970,
    ])
  }
}
