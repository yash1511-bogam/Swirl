import Foundation

/// Hands things from the Share sheet to the app. A share extension can't open its app, so it leaves them here,
/// and the app takes them the next time it's in front, or at once if it's running.
enum SharedInbox {
  enum Item: Codable, Sendable {
    case torrent(Data, name: String)
    case link(String)
  }

  /// Whether adding something may be felt, as chosen in the app.
  static let hapticsKey = "playsResults"

  private static var folder: URL { SharedFolder.url.appending(path: "Inbox", directoryHint: .isDirectory) }

  static func add(_ item: Item) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let name = "\(Int(Date.now.timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8))"
    try JSONEncoder().encode(item).write(to: folder.appending(path: name), options: .atomic)
    SharedCommands.send(.open(nil))
  }

  /// Everything that's waiting, oldest first. It's gone from here afterwards.
  static func take() -> [Item] {
    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    return files.compactMap { file in
      defer { try? FileManager.default.removeItem(at: file) }
      return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Item.self, from: $0) }
    }
  }
}
