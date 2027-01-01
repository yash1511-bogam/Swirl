import Foundation

/// Another BitTorrent app whose transfers Swirl can take over. Its files are only read, never changed.
public enum TorrentClient: String, Sendable, Codable, CaseIterable, Identifiable {
  case qBittorrent
  case transmission
  case deluge
  case uTorrent

  public var id: String { rawValue }

  public var name: String {
    switch self {
    case .qBittorrent: "qBittorrent"
    case .transmission: "Transmission"
    case .deluge: "Deluge"
    case .uTorrent: "µTorrent"
    }
  }

  /// Where it keeps its list, from the home folder, on macOS, Linux and Windows, for starting the search there.
  public var usualFolders: [String] {
    switch self {
    case .qBittorrent:
      ["Library/Application Support/qBittorrent/BT_backup", ".local/share/qBittorrent/BT_backup", ".local/share/data/qBittorrent/BT_backup", "AppData/Local/qBittorrent/BT_backup"]
    case .transmission:
      ["Library/Application Support/Transmission", ".config/transmission", ".config/transmission-daemon", "AppData/Local/transmission"]
    case .deluge: [".config/deluge", "Library/Application Support/deluge", "AppData/Roaming/deluge"]
    case .uTorrent: ["Library/Application Support/uTorrent", "AppData/Roaming/uTorrent", "AppData/Roaming/BitTorrent"]
    }
  }

  /// Which app's list a folder holds, from what's in it: the folder itself or the usual one inside it.
  public static func detect(_ folder: URL) -> TorrentClient? {
    let files = FileManager.default
    func has(_ path: String) -> Bool { files.fileExists(atPath: folder.appending(path: path).path) }
    if has("resume.dat") { return .uTorrent }
    if has("torrents.state") || has("state/torrents.state") || has("torrents.fastresume") || has("state/torrents.fastresume") { return .deluge }
    if has("resume"), has("torrents") { return .transmission }
    // A Mac's Transmission writes them with capitals.
    if has("Resume"), has("Torrents") { return .transmission }
    if has("BT_backup") { return .qBittorrent }
    let names = (try? files.contentsOfDirectory(atPath: folder.path).prefix(ImportFiles.maximumFiles)) ?? []
    if names.contains(where: { $0.lowercased().hasSuffix(".fastresume") }) { return .qBittorrent }
    if names.contains(where: { $0.lowercased().hasSuffix(".resume") }) { return .transmission }
    return nil
  }
}

/// What a transfer was doing in the other app.
public enum ImportedState: String, Sendable, Codable, Hashable {
  /// Running, or waiting in its queue.
  case active
  /// Running outside the queue.
  case forced
  case paused
  case stopped
}

/// A limit that the other app had for one transfer.
public enum ImportedLimit: Sendable, Hashable {
  /// The general one, which is Swirl's own then.
  case general
  case unlimited
  case value(Double)
}

/// One transfer as another app kept it, put in Swirl's terms.
public struct ImportedTransfer: Sendable, Hashable, Identifiable {
  public var id: TorrentID
  /// The torrent's own name, or the link's.
  public var name: String
  /// The torrent file, or nil for a link whose files the other app didn't know yet.
  public var metainfo: Data?
  /// For a transfer without a torrent file.
  public var magnet: String?
  /// The folder its files are in, as the other app wrote it.
  public var folder: String
  /// The name of its folder on disk, when the torrent has several files and the folder isn't called like the torrent.
  public var folderName: String?
  /// Files with other paths than the torrent's, by their index, inside the torrent's folder (or the file's new name).
  public var renames: [Int: [String]] = [:]
  /// Whether the torrent has several files, in a folder of their own. Only known with its torrent file.
  public var isMultiFile = false
  /// What the other app adds to the names of files that aren't complete yet, such as Transmission's ".part".
  public var partEnding: String?
  /// Where its files go once they're finished, when the other app moves them there.
  public var finishedFolder: String?
  /// The pieces it had, numbered like the torrent's.
  public var have: Bitfield?
  /// One for each file of the torrent, padding included.
  public var filePriorities: [FilePriority]?
  public var category: String?
  public var labels: [String] = []
  public var state: ImportedState = .active
  public var isSequential = false
  public var priority: TransferPriority = .normal
  public var added: Date?
  public var completed: Date?
  public var uploaded: Int64 = 0
  public var downloaded: Int64 = 0
  public var seedingSeconds: Double = 0
  public var activeSeconds: Double = 0
  /// Bytes per second.
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  public var ratioLimit: ImportedLimit = .general
  /// Minutes of seeding.
  public var seedTimeLimit: ImportedLimit = .general
  /// Tiers of trackers that the other app had, besides the torrent's own.
  public var trackers: [[String]] = []
  /// Its place in the other app's queue, when it said.
  public var queuePosition: Int?
  /// Of every file, or 0 when they aren't known.
  public var size: Int64 = 0
  public var isPrivate = false
  /// What couldn't be taken over as it was, in words.
  public var notes: [String] = []

  public init(id: TorrentID, name: String, folder: String) {
    self.id = id
    self.name = name
    self.folder = folder
  }

  /// Of the pieces, 0…1.
  public var progress: Double { have.map { $0.fraction } ?? 0 }
}

/// Everything that was read of another app's list.
public struct ImportScan: Sendable {
  public var client: TorrentClient
  public var folder: URL
  public var transfers: [ImportedTransfer] = []
  /// Files that couldn't be read, with why, in words.
  public var problems: [String] = []

  public init(client: TorrentClient, folder: URL) {
    self.client = client
    self.folder = folder
  }

  /// The other app's categories, with how many transfers each has, in the order they first appear.
  public var categories: [(name: String, count: Int)] {
    var counts: [String: Int] = [:]
    var order: [String] = []
    for name in transfers.compactMap(\.category) where !name.isEmpty {
      if counts[name] == nil { order.append(name) }
      counts[name, default: 0] += 1
    }
    return order.map { ($0, counts[$0] ?? 0) }
  }

  /// Every folder its transfers name.
  public var folders: [String] {
    var seen = Set<String>()
    return transfers.flatMap { [$0.folder] + ($0.finishedFolder.map { [$0] } ?? []) }.filter { seen.insert($0).inserted }
  }
}

/// How another app's transfers come in.
public struct ImportOptions: Sendable, Hashable {
  /// Where the other app's folders are on this device.
  public var folders: [FolderMapping] = []
  /// For transfers whose folder isn't on this device and isn't mapped. Nil keeps the folder as it was.
  public var fallbackFolder: String?
  /// The other app's categories by name, and the IDs of Swirl's categories they go into. Swirl's own category of the
  /// same name is taken otherwise.
  public var categories: [String: String] = [:]
  /// A category that doesn't go into one of Swirl's becomes a label.
  public var categoriesBecomeLabels = true
  /// Runs, pauses and stops them as the other app had them. Otherwise everything comes paused, so that the other app
  /// can be closed first: two apps must never write the same files.
  public var keepsStates = false
  public var check: ImportCheck = .quick
  /// Only these, or all of them.
  public var only: Set<TorrentID>?

  public init() {}
}

/// One transfer of an import, before it's done: whether it's new, and whether its files are where they'd be looked for.
public struct ImportPreviewItem: Sendable, Hashable, Identifiable {
  public var id: TorrentID
  public var name: String
  /// Where its files are looked for on this device.
  public var folder: String
  public var isAlreadyHere: Bool
  /// Something with its name is there. Whether it's really its files, the check finds out.
  public var filesFound: Bool
  public var size: Int64
  public var progress: Double
  /// Swirl's category it goes into, by its ID.
  public var category: String?
  public var labels: [String]
  public var notes: [String]
}

/// What went wrong reading another app's list.
public enum ImportError: Error, LocalizedError, Sendable, Equatable {
  case notFound(TorrentClient)
  case tooLarge(String)
  case unreadable(String)
  /// qBittorrent keeps its list in a database there, which isn't read.
  case qBittorrentDatabase

  public var errorDescription: String? {
    switch self {
    case .notFound(let client): String(localized: "This folder doesn’t have \(client.name)’s list of transfers.")
    case .tooLarge(let name): String(localized: "“\(name)” is too large to be a list of transfers.")
    case .unreadable(let name): String(localized: "“\(name)” couldn’t be read.")
    case .qBittorrentDatabase:
      // On one line, so that Android's list of the engine's words finds it.
      String(localized: "qBittorrent keeps its list in a database here. In qBittorrent, set Tools › Options › Advanced › Resume data storage type to Fastresume files, open it once more, and try again.")
    }
  }
}

/// Reads other apps' lists. Their files are strangers' too, so every one has a size limit and is checked before use.
public enum ClientImport {
  /// Reads another app's list from its folder. Nothing there is changed.
  public static func scan(_ client: TorrentClient, at folder: URL) throws -> ImportScan {
    switch client {
    case .qBittorrent: try QBittorrentImport.scan(folder)
    case .transmission: try TransmissionImport.scan(folder)
    case .deluge: try DelugeImport.scan(folder)
    case .uTorrent: try MicroTorrentImport.scan(folder)
    }
  }
}
