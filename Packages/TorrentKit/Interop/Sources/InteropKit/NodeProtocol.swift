import Foundation

/// What the driver and `swirl-node` say to each other: one JSON object per line, after a marker, so that anything else the
/// engine happens to print (traces) can't be taken for a message.
public enum NodeProtocol {
  public static let marker = "@swirl-node "
  /// Longer lines aren't messages. A status with a few hundred peers is far below this.
  public static let maximumLine = 4 << 20

  public static func encode<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return marker + String(decoding: try encoder.encode(value), as: UTF8.self)
  }

  /// The message in a line, or nil if the line is something else.
  public static func decode<T: Decodable>(_ type: T.Type, from line: String) throws -> T? {
    guard line.hasPrefix(marker), line.utf8.count <= maximumLine else { return nil }
    return try JSONDecoder().decode(type, from: Data(line.dropFirst(marker.count).utf8))
  }
}

public struct NodeConfiguration: Sendable, Codable, Hashable {
  public var listenPort: UInt16
  public var encryption: Encryption
  public var dht: Bool
  public var pex: Bool
  public var lpd: Bool
  /// Where transfers go unless a request says otherwise, and where the engine keeps its database.
  public var directory: String
  /// Connections to peers only by uTP, or only by TCP when false or missing, so that a cell knows which kind it measures.
  public var utp: Bool?
  /// The proxy that everything goes through, or nil for none.
  public var proxy: NodeProxy?

  public init(
    listenPort: UInt16, encryption: Encryption, dht: Bool, pex: Bool, lpd: Bool, directory: String, utp: Bool? = nil, proxy: NodeProxy? = nil
  ) {
    self.listenPort = listenPort
    self.encryption = encryption
    self.dht = dht
    self.pex = pex
    self.lpd = lpd
    self.directory = directory
    self.utp = utp
    self.proxy = proxy
  }
}

/// A proxy for all of Swirl's traffic, as the privacy settings' "Everything" sets it.
public struct NodeProxy: Sendable, Codable, Hashable {
  /// `ProxyServer.Kind`'s name: socks5, http or https.
  public var kind: String
  public var host: String
  public var port: UInt16
  public var username: String?
  public var password: String?
  /// For an HTTPS proxy, a file with the only authorities whose certificates Swirl takes, where it checks them itself (Linux).
  public var authorities: String?

  public init(kind: String, host: String, port: UInt16, username: String? = nil, password: String? = nil, authorities: String? = nil) {
    self.kind = kind
    self.host = host
    self.port = port
    self.username = username
    self.password = password
    self.authorities = authorities
  }
}

public struct NodeRequest: Sendable, Codable {
  public enum Command: String, Sendable, Codable {
    case start, addTorrent, addMagnet, addPeer, addTracker, addWebSeed, pause, resume, status, shutdown
    /// A web download of `url` into `savePath`, as the app makes one, the way the route says.
    case download
  }

  public var id: Int
  public var command: Command
  public var configuration: NodeConfiguration?
  public var torrent: Data?
  public var magnet: String?
  public var torrentID: String?
  public var savePath: String?
  public var paused: Bool?
  public var host: String?
  public var port: UInt16?
  public var url: String?

  public init(id: Int, command: Command) {
    self.id = id
    self.command = command
  }
}

public struct NodePeer: Sendable, Codable, Hashable {
  public var address: String
  public var client: String
  public var isEncrypted: Bool
  public var isIncoming: Bool
  public var source: String
  public var progress: Double
  /// The connection is uTP, or nil from a node that doesn't say.
  public var isUTP: Bool?

  public init(address: String, client: String, isEncrypted: Bool, isIncoming: Bool, source: String, progress: Double, isUTP: Bool? = nil) {
    self.address = address
    self.client = client
    self.isEncrypted = isEncrypted
    self.isIncoming = isIncoming
    self.source = source
    self.progress = progress
    self.isUTP = isUTP
  }
}

public struct NodeTracker: Sendable, Codable, Hashable {
  public var url: String
  /// The engine's word: notContacted, updating, working, failed or disabled.
  public var state: String
  public var message: String?
  public var peersReceived: Int

  public init(url: String, state: String, message: String?, peersReceived: Int) {
    self.url = url
    self.state = state
    self.message = message
    self.peersReceived = peersReceived
  }
}

public struct NodeStatus: Sendable, Codable, Hashable {
  public var activity: String
  public var hasMetadata: Bool
  public var progress: Double
  public var isComplete: Bool
  public var errorMessage: String?
  public var downloaded: Int64
  public var uploaded: Int64
  public var hashFailures: Int
  public var peers: [NodePeer]
  public var trackers: [NodeTracker]
  /// The newest messages of the transfer's activity log.
  public var events: [String]

  public init(
    activity: String, hasMetadata: Bool, progress: Double, isComplete: Bool, errorMessage: String?, downloaded: Int64, uploaded: Int64,
    hashFailures: Int, peers: [NodePeer], trackers: [NodeTracker], events: [String]
  ) {
    self.activity = activity
    self.hasMetadata = hasMetadata
    self.progress = progress
    self.isComplete = isComplete
    self.errorMessage = errorMessage
    self.downloaded = downloaded
    self.uploaded = uploaded
    self.hashFailures = hashFailures
    self.peers = peers
    self.trackers = trackers
    self.events = events
  }
}

public struct NodeResponse: Sendable, Codable {
  public var id: Int
  public var error: String?
  public var torrentID: String?
  public var listenPort: UInt16?
  public var status: NodeStatus?
  /// The file a download made, as Swirl sees its path.
  public var file: String?

  public init(id: Int, error: String? = nil) {
    self.id = id
    self.error = error
  }
}
