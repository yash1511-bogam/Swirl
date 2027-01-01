import BenchKit
import BenchSwarm
import Foundation
import TorrentEngine

/// The engine's settings that a scenario changes. Everything else stays as the apps have it.
public struct EngineSettings: Codable, Sendable, Hashable {
  public var encryption: String = EncryptionMode.prefer.rawValue
  public var maxConnections: Int?
  public var maxConnectionsPerTorrent: Int?
  public var maxActiveDownloads: Int?
  public var maxActiveSeeds: Int?
  public var maxActiveTorrents: Int?
  public var startTorrentsAutomatically = true
  /// How the engine connects to peers, `PeerTransportSettings.Mode`'s raw value. Nil for TCP alone, which the simulated peers need.
  public var transports: String?
  /// Bytes per second for all downloads together: a line of that speed. Nil for none.
  public var downloadLimit: Int?

  public init() {}

  /// The apps' defaults, with what's needed to stay on this Mac: no DHT and no Local Peer Discovery, which would reach other
  /// computers, and a port of its own so that a Swirl app on the same Mac doesn't matter. And what the simulated peers need:
  /// they only speak TCP, so uTP's head start would hold up every connection, and their leechers never pass pieces on,
  /// which automatic super seeding (BEP 16) would wait for.
  public func configuration(downloads: URL) -> SessionConfiguration {
    var configuration = SessionConfiguration(downloadDirectory: downloads)
    configuration.listenPort = 0
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.transports = PeerTransportSettings(mode: transports.flatMap(PeerTransportSettings.Mode.init(rawValue:)) ?? .onlyTCP)
    configuration.seeding.superSeedsAutomatically = false
    configuration.encryption = EncryptionMode(rawValue: encryption) ?? .prefer
    if let maxConnections { configuration.maxConnections = maxConnections }
    if let maxConnectionsPerTorrent { configuration.maxConnectionsPerTorrent = maxConnectionsPerTorrent }
    if let maxActiveDownloads { configuration.maxActiveDownloads = maxActiveDownloads }
    if let maxActiveSeeds { configuration.maxActiveSeeds = maxActiveSeeds }
    if let maxActiveTorrents { configuration.maxActiveTorrents = maxActiveTorrents }
    configuration.startTorrentsAutomatically = startTorrentsAutomatically
    if let downloadLimit { configuration.downloadLimit = downloadLimit }
    return configuration
  }
}

/// A library that takes long to make, made once by a process of its own and copied for every run.
public enum LibraryKind: Codable, Sendable, Hashable {
  /// Complete torrents of empty files, seeding.
  case idleSeeds(count: Int)
  /// One complete torrent, to seed from.
  case seed(FixtureSpec)
  /// One torrent whose files are there but not checked yet.
  case check(FixtureSpec)
  /// Paused transfers of every size, as a library of years looks.
  case transfers(count: Int)

  public var name: String {
    switch self {
    case .idleSeeds(let count): "\(count) seeds"
    case .seed(let spec): "seeding \(spec.torrentName)"
    case .check(let spec): "checking \(spec.torrentName)"
    case .transfers(let count): "\(count) transfers"
    }
  }
}

/// What the process that runs Swirl's engine does in one run.
public struct SubjectPlan: Codable, Sendable {
  public enum Role: String, Codable, Sendable {
    /// Adds torrents, connects to the simulated peers and says when everything arrived.
    case download
    /// Opens a library with a complete torrent and connects to leechers.
    case seed
    /// Opens a library and does nothing else.
    case idle
    /// Adds a torrent and gives an address to play it from.
    case playback
    /// Adds a torrent that goes to a simulated cloud destination.
    case cloud
    /// Opens a library and checks its torrent.
    case check
    /// Opens a library and says when every transfer is in it.
    case open
    /// Makes a library, then ends.
    case prepare
    /// Downloads a file from a web server with DownloadKit, and says when every byte was there (`WebPlan`).
    case web
  }

  public var role: Role
  /// The library, `Library.sqlite` like the apps'.
  public var database: String
  public var downloads: String
  public var torrents: [String] = []
  public var peers: [UInt16] = []
  public var trackers: [String] = []
  public var engine = EngineSettings()
  /// How many transfers an opened library has.
  public var expected: Int?
  /// Bytes per second the simulated cloud takes. Nil for as fast as it can.
  public var cloudRate: Int?
  /// What to make, for `prepare`.
  public var library: LibraryKind?
  /// Where made content is kept, for `prepare`.
  public var workspace: String?
  /// The file to download, for `web`.
  public var web: WebPlan?
  /// Gives up after this long.
  public var timeout: Double

  public init(role: Role, database: String, downloads: String, timeout: Double) {
    self.role = role
    self.database = database
    self.downloads = downloads
    self.timeout = timeout
  }
}

/// Plans are files, written by the conductor and read by the processes it starts.
public enum PlanFile {
  public static func write<T: Encodable>(_ plan: T, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(plan).write(to: url, options: .atomic)
  }

  public static func read<T: Decodable>(_ type: T.Type, from path: String) throws -> T {
    let url = URL(filePath: path)
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    guard size <= 64 << 20 else { throw BenchResults.Problem.tooLarge(size) }
    return try JSONDecoder().decode(type, from: try Data(contentsOf: url))
  }
}
