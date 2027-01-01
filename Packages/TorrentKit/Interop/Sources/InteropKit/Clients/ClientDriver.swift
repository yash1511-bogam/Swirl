import Foundation
import TorrentCore

/// The other client's settings for a cell.
public struct ClientSettings: Sendable, Hashable {
  public var encryption: Encryption
  public var dht: Bool
  public var pex: Bool
  public var lpd: Bool
  /// Whether it may use uTP. TCP is always allowed: some clients can't be kept from it.
  public var utp: Bool

  public init(encryption: Encryption, dht: Bool, pex: Bool, lpd: Bool, utp: Bool) {
    self.encryption = encryption
    self.dht = dht
    self.pex = pex
    self.lpd = lpd
    self.utp = utp
  }

  public init(for cell: Cell) {
    // Holepunching finds whom to ask by peer exchange. A private torrent has everything else on, which it mustn't use.
    let isPrivate = cell.discovery == .privateTracker
    self.init(
      encryption: cell.encryption, dht: cell.discovery == .dht || isPrivate,
      pex: cell.discovery == .pex || cell.discovery == .holepunch || isPrivate, lpd: cell.discovery == .lpd || isPrivate,
      utp: cell.transport == .utp)
  }
}

public enum TorrentSource: Sendable {
  case file(Data)
  case magnet(String)
}

public struct ClientPeer: Sendable, Codable, Hashable {
  public var address: String
  public var client: String?
  /// Nil where the client doesn't say.
  public var isEncrypted: Bool?
  public var isUTP: Bool?

  public init(address: String, client: String? = nil, isEncrypted: Bool? = nil, isUTP: Bool? = nil) {
    self.address = address
    self.client = client
    self.isEncrypted = isEncrypted
    self.isUTP = isUTP
  }
}

public struct ClientTorrent: Sendable, Hashable {
  /// 0…1 of the wanted data, verified.
  public var progress: Double
  /// Everything is there and checked.
  public var isComplete: Bool
  public var isChecking: Bool
  public var isPaused: Bool
  /// A problem that stops the transfer.
  public var error: String?
  public var peers: [ClientPeer]
  /// The client's own word for the state, for the log.
  public var state: String

  public init(
    progress: Double, isComplete: Bool, isChecking: Bool = false, isPaused: Bool = false, error: String? = nil, peers: [ClientPeer] = [],
    state: String
  ) {
    self.progress = progress
    self.isComplete = isComplete
    self.isChecking = isChecking
    self.isPaused = isPaused
    self.error = error
    self.peers = peers
    self.state = state
  }
}

/// One client, driven through its own interface.
public protocol ClientDriver: Sendable {
  var kind: ClientKind { get }
  /// Waits until the interface answers.
  func waitUntilReady(timeout: Duration) async throws
  /// The client's version and, where it says, its BitTorrent library's.
  func version() async throws -> String
  func apply(_ settings: ClientSettings) async throws
  func add(_ source: TorrentSource, id: TorrentKey, savePath: String, paused: Bool) async throws
  /// Nil while the client doesn't know the torrent.
  func status(_ id: TorrentKey) async throws -> ClientTorrent?
  func pause(_ id: TorrentKey) async throws
  func resume(_ id: TorrentKey) async throws
  /// Lets others have a torrent whose data is complete, for clients that would wait with it.
  func share(_ id: TorrentKey) async throws
  /// Asks the client to connect to `address` ("host:port", "[v6]:port"). Only for clients that can.
  func connect(_ id: TorrentKey, to address: String) async throws
  /// Checks the data that's there again, for a sender that didn't check it by itself.
  func verify(_ id: TorrentKey) async throws
  /// Announces to the trackers now, rather than when the tracker's interval says.
  func reannounce(_ id: TorrentKey) async throws
  /// Removes every torrent, so that the next cell starts with nothing. Data is left to the driver.
  func removeAll() async throws
}

/// How the clients name a torrent: the 20 bytes used on the wire (the v1 hash, or the v2 hash cut short).
public struct TorrentKey: Sendable, Hashable, CustomStringConvertible {
  public var hashes: InfoHashes
  public var hex: String { hashes.wire.hexString }
  /// How libtorrent 2.0 names it, and so qBittorrent's and Deluge's interfaces (`info_hash_t::get_best`): the v2 hash cut
  /// short wherever there is one, which for a hybrid torrent isn't the hash on the wire.
  public var libtorrentHex: String { (hashes.v2Truncated ?? hashes.wire).hexString }
  /// Every name a client may know it by, for asking without knowing which one it took.
  public var names: [String] { libtorrentHex == hex ? [hex] : [libtorrentHex, hex] }
  public var description: String { hex }

  public init(_ hashes: InfoHashes) { self.hashes = hashes }
}

extension ClientDriver {
  /// Most clients share what they have as soon as they've checked it.
  public func share(_ id: TorrentKey) async throws {}

  func poll(_ what: String, timeout: Duration, every interval: Duration = .milliseconds(500), _ attempt: () async throws -> Bool)
    async throws
  {
    let deadline = ContinuousClock.now + timeout
    var last: (any Error)?
    while ContinuousClock.now < deadline {
      do {
        if try await attempt() { return }
      } catch {
        last = error
      }
      try await Task.sleep(for: interval)
    }
    throw InteropError.timedOut("\(kind.displayName): \(what)\(last.map { " (\($0))" } ?? "")")
  }
}

/// Reads values from what `JSONSerialization` makes.
enum JSON {
  static func object(_ data: Data) throws -> [String: Any] {
    guard data.count <= HTTPClient.maximumBody,
      let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any]
    else { throw InteropError.client("Not a JSON object: \(String(decoding: data.prefix(200), as: UTF8.self))") }
    return value
  }

  static func data(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }

  static func double(_ value: Any?) -> Double? {
    if let number = value as? NSNumber { return number.doubleValue }
    if let text = value as? String { return Double(text) }
    return nil
  }

  static func int(_ value: Any?) -> Int64? {
    if let number = value as? NSNumber { return number.int64Value }
    if let text = value as? String { return Int64(text) }
    return nil
  }

  static func bool(_ value: Any?) -> Bool? {
    if let flag = value as? Bool { return flag }
    if let number = value as? NSNumber { return number.boolValue }
    if let text = value as? String { return text == "true" || text == "1" }
    return nil
  }

  static func string(_ value: Any?) -> String? {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
  }
}

/// Where a client can be reached: its interface from the driver, and its peer port from Swirl and from inside the network.
public struct ClientEndpoint: Sendable, Hashable {
  public var kind: ClientKind
  /// Host and port of the interface, as the driver reaches it.
  public var apiHost: String
  public var apiPort: UInt16
  /// The client's addresses inside the network.
  public var addressV4: String
  public var addressV6: String
  public var peerPort: UInt16

  public var apiBase: URL { URL(string: "http://\(apiHost.contains(":") ? "[\(apiHost)]" : apiHost):\(apiPort)")! }
}

public enum Clients {
  public static func driver(for endpoint: ClientEndpoint, http: HTTPClient = HTTPClient()) -> any ClientDriver {
    switch endpoint.kind {
    case .qbittorrent: QBittorrent(endpoint: endpoint, http: http)
    case .transmission: TransmissionRPC(kind: .transmission, endpoint: endpoint, http: http)
    case .biglybt: TransmissionRPC(kind: .biglybt, endpoint: endpoint, http: http)
    case .deluge: Deluge(endpoint: endpoint, http: http)
    case .rtorrent: RTorrent(endpoint: endpoint)
    case .aria2: Aria2(endpoint: endpoint, http: http)
    }
  }
}
