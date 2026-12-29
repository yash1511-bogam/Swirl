import Foundation

/// Hands things from the Share sheet to the app. On an iPhone a share extension can't open its app, so it leaves them here,
/// and the app takes them the next time it's in front, or at once if it's running. The Mac's opens the app right away.
enum SharedInbox {
  enum Item: Codable, Sendable {
    case torrent(Data, name: String)
    case link(String)
    /// A film or song, which lies beside this in a folder of its own.
    case file(folder: String, name: String)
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

  /// Copies a film or song, which the other app only lends for a moment.
  static func keep(_ file: URL, named name: String) throws -> Item {
    let own = UUID().uuidString, place = files.appending(path: own, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
    do { try FileManager.default.copyItem(at: file, to: place.appending(path: name)) } catch {
      try? FileManager.default.removeItem(at: place)
      throw error
    }
    return .file(folder: own, name: name)
  }

  static func location(folder: String, name: String) -> URL { files.appending(path: folder, directoryHint: .isDirectory).appending(path: name) }

  private static var files: URL { SharedFolder.url.appending(path: "Shared Files", directoryHint: .isDirectory) }

  /// A film stays behind if the Share sheet is closed while it's copied. Nothing waits here for a day.
  private static func tidy() {
    for item in (try? FileManager.default.contentsOfDirectory(at: files, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    where ((try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .now).timeIntervalSinceNow < -86_400 {
      try? FileManager.default.removeItem(at: item)
    }
  }

  /// Everything that's waiting, oldest first. It's gone from here afterwards.
  static func take() -> [Item] {
    tidy()
    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    return files.compactMap { file in
      defer { try? FileManager.default.removeItem(at: file) }
      return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Item.self, from: $0) }
    }
  }
}
