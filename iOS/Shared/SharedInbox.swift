import Foundation

/// Hands things from the Share sheet to the app. On an iPhone a share extension can't open its app, so it leaves them here,
/// and the app takes them the next time it's in front, or at once if it's running. The Mac's opens the app right away.
enum SharedInbox {
  enum Item: Codable, Sendable {
    case torrent(Data, name: String)
    case link(String)
    /// A film or song, which lies beside this in a folder of its own.
    case file(folder: String, name: String)
    /// What Safari's "Download with Swirl" handed over: an address, and the page it was on.
    case download(String, page: String?)
  }

  /// Whether a paired server could take it: torrent files and magnet links. Films, songs and web downloads stay this device's own.
  static func canGoToServer(_ item: Item) -> Bool {
    switch item {
    case .torrent: true
    case .link(let link): link.lowercased().hasPrefix("magnet:")
    case .file, .download: false
    }
  }

  /// One thing that was shared, and where it goes.
  struct Parcel: Codable, Sendable {
    var item: Item
    /// What the person chose in the Share sheet: "device", a paired server's ID, or nil for what Swirl shows (SharedSource).
    /// The app holds the connection to a server, so it's the app that sends it there.
    var target: String?
  }

  /// Whether adding something may be felt, as chosen in the app.
  static let hapticsKey = "playsResults"

  /// The largest torrent file that's handed over: the engine's own limit (`LimitedLoader.torrentLimit`), which the extensions can't see.
  static let torrentLimit = 64 << 20

  private static var folder: URL { inbox(in: SharedFolder.url) }
  /// Where parcels wait, in the shared folder or another one with the same parts, such as a test's.
  static func inbox(in root: URL) -> URL { root.appending(path: "Inbox", directoryHint: .isDirectory) }

  static func add(_ item: Item, for target: String? = nil) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let name = "\(Int(Date.now.timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8))"
    try JSONEncoder().encode(Parcel(item: item, target: target)).write(to: folder.appending(path: name), options: .atomic)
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

  private static var files: URL { films(in: SharedFolder.url) }
  /// Where films and songs wait, each in a folder of its own, beside `inbox(in:)`.
  static func films(in root: URL) -> URL { root.appending(path: "Shared Files", directoryHint: .isDirectory) }

  /// A film stays behind if the Share sheet is closed while it's copied. Nothing waits here for a day, but what a parcel names.
  private static func tidy(keeping kept: Set<String>, in files: URL) {
    for item in (try? FileManager.default.contentsOfDirectory(at: files, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    where !kept.contains(item.lastPathComponent)
      && ((try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .now).timeIntervalSinceNow < -86_400 {
      try? FileManager.default.removeItem(at: item)
    }
  }

  /// Everything that's waiting, oldest first. It's gone from here afterwards.
  /// - Parameter root: The shared folder, or another one with the same parts, such as a test's.
  static func take(in root: URL = SharedFolder.url) -> [Parcel] {
    let folder = inbox(in: root)
    // What an extension still writes has a hidden name until it's whole.
    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
    let parcels = files.compactMap { file -> Parcel? in
      defer { try? FileManager.default.removeItem(at: file) }
      // Larger than a torrent file can be, as base64, is damaged.
      guard let data = SharedFolder.data(at: file, limit: torrentLimit / 2 * 3) else { return nil }
      // What an earlier version's extension left is the item alone, for what Swirl shows.
      return (try? JSONDecoder().decode(Parcel.self, from: data)) ?? (try? JSONDecoder().decode(Item.self, from: data)).map { Parcel(item: $0) }
    }
    // A film or song waits for the app however long it isn't opened.
    tidy(keeping: Set(parcels.compactMap { parcel -> String? in
      if case .file(let folder, _) = parcel.item { return folder }
      return nil
    }), in: films(in: root))
    return parcels
  }
}
