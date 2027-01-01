import Foundation

/// The other clients in the test network.
public enum ClientKind: String, Sendable, Codable, CaseIterable, Comparable {
  case qbittorrent, transmission, deluge, rtorrent, biglybt, aria2

  public var displayName: String {
    switch self {
    case .qbittorrent: "qBittorrent"
    case .transmission: "Transmission"
    case .deluge: "Deluge"
    case .rtorrent: "rTorrent"
    case .biglybt: "BiglyBT"
    case .aria2: "aria2"
    }
  }

  public static func < (lhs: ClientKind, rhs: ClientKind) -> Bool {
    allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
  }
}

/// Which way the data goes.
public enum Direction: String, Sendable, Codable, CaseIterable {
  case swirlSends = "sends"
  case swirlReceives = "receives"
}

public enum TorrentFormat: String, Sendable, Codable, CaseIterable {
  case v1, v2, hybrid
}

/// How the receiver learns about the torrent.
public enum StartKind: String, Sendable, Codable, CaseIterable {
  case torrentFile = "file"
  case magnet
  /// A magnet link that names some of the files (BEP 53): only those arrive.
  case magnetPart = "magnet-part"
}

/// Both sides use the same mode. "Off" is the plainest each client offers.
public enum Encryption: String, Sendable, Codable, CaseIterable {
  case off, preferred, required
}

public enum IPFamily: String, Sendable, Codable, CaseIterable {
  case v4, v6
}

public enum Transport: String, Sendable, Codable, CaseIterable {
  case tcp, utp
}

/// How the two find each other. `direct` means that the driver hands one the other's address.
public enum Discovery: String, Sendable, Codable, CaseIterable {
  case direct, tracker
  case udpTracker = "udp-tracker"
  case dht, pex, lpd
  case webSeed = "web-seed"
  case holepunch
  /// A private torrent (BEP 27) through the HTTP tracker, with the DHT, peer exchange and Local Peer Discovery on, which it
  /// mustn't use.
  case privateTracker = "private-tracker"
}

/// Something that happens in the middle of a transfer.
public enum Interruption: String, Sendable, Codable, CaseIterable {
  case none
  /// The receiver pauses at about a third and continues.
  case receiverPauses = "receiver-pauses"
  /// The sender pauses at about a third and continues.
  case senderPauses = "sender-pauses"
}

public enum FileLayout: String, Sendable, Codable, CaseIterable {
  /// A single file.
  case one
  /// 10,000 files in folders.
  case many
}

/// The line between the two, made with `tc netem` on the other client's side.
public enum Line: String, Sendable, Codable, CaseIterable {
  case clean, loss, delay, reorder, slow, breaks
}

/// A deliberate error in what Swirl sends, made by the relay between Swirl and the other client. A run with one must fail.
public enum Corruption: String, Sendable, Codable, CaseIterable {
  case none
  /// One byte of the info hash in Swirl's handshake.
  case handshake
  /// The length of Swirl's first message after the handshake.
  case length
  /// One bit in every block that Swirl sends.
  case pieceData = "piece-data"
  /// Every request that Swirl sends asks for far too much.
  case request
  /// One byte in every 4 KiB after the first one, which breaks encrypted connections too.
  case stream

  /// Whether the relay has to read the messages, which it can only do without encryption.
  public var needsPlaintext: Bool { self != .none && self != .stream }

  /// Which direction it makes sense for: a sender doesn't request, a receiver sends no blocks.
  public func applies(to direction: Direction) -> Bool {
    switch self {
    case .none, .handshake, .length, .stream: true
    case .pieceData: direction == .swirlSends
    case .request: direction == .swirlReceives
    }
  }
}

/// The proxy that all of Swirl's traffic goes through, as the privacy settings' "Everything" sets it. The other client
/// knows nothing of it, and Swirl connects out to it by TCP, since nothing comes in through a proxy.
public enum ProxyChoice: String, Sendable, Codable, CaseIterable {
  /// SOCKS5 with a name and password: Dante.
  case socks5
  /// HTTP CONNECT with a name and password: tinyproxy.
  case http
  /// HTTP CONNECT inside TLS, with the network's own test authority: Squid.
  case https
  /// The SOCKS5 proxy, stopped: nothing may go around it, so nothing may arrive.
  case stopped
}

/// One combination to run.
public struct Cell: Sendable, Codable, Hashable, Identifiable {
  public var client: ClientKind
  public var direction: Direction
  public var format: TorrentFormat
  public var start: StartKind
  public var encryption: Encryption
  /// Swirl's own mode, where it differs from the other client's, or nil: see `Matrix.mixedEncryption`.
  public var swirlEncryption: Encryption?
  public var family: IPFamily
  public var transport: Transport
  public var discovery: Discovery
  public var interruption: Interruption
  public var pieceLength: Int
  public var layout: FileLayout
  public var line: Line
  public var corruption: Corruption
  /// The proxy Swirl goes through, or nil for none. Results of runs before there were proxies have none.
  public var proxy: ProxyChoice?

  public init(
    client: ClientKind, direction: Direction, format: TorrentFormat = .hybrid, start: StartKind = .torrentFile,
    encryption: Encryption = .preferred, swirlEncryption: Encryption? = nil, family: IPFamily = .v4, transport: Transport = .tcp,
    discovery: Discovery = .direct, interruption: Interruption = .none, pieceLength: Int = Matrix.basePieceLength,
    layout: FileLayout = .one, line: Line = .clean, corruption: Corruption = .none, proxy: ProxyChoice? = nil
  ) {
    self.client = client
    self.direction = direction
    self.format = format
    self.start = start
    self.encryption = encryption
    self.swirlEncryption = swirlEncryption
    self.family = family
    self.transport = transport
    self.discovery = discovery
    self.interruption = interruption
    self.pieceLength = pieceLength
    self.layout = layout
    self.line = line
    self.corruption = corruption
    self.proxy = proxy
  }

  /// Stable and readable, so that results of different runs can be compared, and safe as a folder name.
  public var id: String {
    [
      client.rawValue, direction.rawValue, format.rawValue, start.rawValue, encryption.rawValue, family.rawValue, transport.rawValue,
      discovery.rawValue, interruption.rawValue, Matrix.label(pieceLength: pieceLength), layout.rawValue, line.rawValue,
      corruption.rawValue,
    ].joined(separator: ".") + (swirlEncryption.map { ".swirl-\($0.rawValue)" } ?? "") + (proxy.map { ".proxy-\($0.rawValue)" } ?? "")
  }

  /// A run with a deliberate error has to fail. If it passes, the harness doesn't notice errors.
  public var expectsFailure: Bool { corruption != .none }

  /// What differs from the base cell, for tables.
  public var variation: String {
    var parts: [String] = []
    if format != .hybrid { parts.append(format.rawValue) }
    if start != .torrentFile { parts.append(start.rawValue) }
    if encryption != .preferred { parts.append("encryption \(encryption.rawValue)") }
    if let swirlEncryption { parts.append("Swirl's encryption \(swirlEncryption.rawValue)") }
    if family != .v4 { parts.append("IPv6") }
    if transport != .tcp { parts.append("uTP") }
    if discovery != .direct { parts.append(discovery.rawValue) }
    if interruption != .none { parts.append(interruption.rawValue) }
    if pieceLength != Matrix.basePieceLength { parts.append("pieces \(Matrix.label(pieceLength: pieceLength))") }
    if layout != .one { parts.append("10,000 files") }
    if line != .clean { parts.append("line \(line.rawValue)") }
    if corruption != .none { parts.append("corrupt \(corruption.rawValue)") }
    if let proxy { parts.append(proxy == .stopped ? "proxy stopped" : "\(proxy.rawValue) proxy") }
    return parts.isEmpty ? "base" : parts.joined(separator: ", ")
  }
}

/// Which cells a run has.
public enum TestSet: String, Sendable, Codable, CaseIterable {
  /// A few minutes, for every change.
  case quick
  /// Everything, at night.
  case nightly
}

public enum Matrix {
  public static let basePieceLength = 256 * 1024
  /// From 16 KiB, the smallest that BitTorrent v2 allows, to 64 MiB.
  public static let pieceLengths = [16, 32, 64, 256, 1024, 4096, 16384, 65536].map { $0 * 1024 }
  public static let manyFileCount = 10_000

  /// Swirl's mode against the other client's, where they differ and the two can still connect: each has to work. Off against
  /// required can't, and against a client whose "off" refuses encryption, neither can required against off.
  public static let mixedEncryption: [(swirl: Encryption, other: Encryption)] = [
    (.required, .preferred), (.preferred, .required), (.preferred, .off), (.off, .preferred),
  ]

  public static func label(pieceLength: Int) -> String {
    pieceLength >= 1 << 20 && pieceLength % (1 << 20) == 0 ? "\(pieceLength >> 20)m" : "\(pieceLength >> 10)k"
  }

  public static func cells(_ set: TestSet, clients: [ClientKind] = ClientKind.allCases) -> [Cell] {
    var cells: [Cell] = []
    func add(_ cell: Cell) { if !cells.contains(cell) { cells.append(cell) } }
    switch set {
    case .quick:
      for client in clients {
        for direction in Direction.allCases { add(Cell(client: client, direction: direction)) }
      }
      for direction in Direction.allCases {
        for client in clients where [.qbittorrent, .transmission].contains(client) {
          add(Cell(client: client, direction: direction, start: .magnet))
        }
        for client in clients where client == .qbittorrent {
          add(Cell(client: client, direction: direction, format: .v2))
          add(Cell(client: client, direction: direction, format: .v1))
          add(Cell(client: client, direction: direction, discovery: .tracker))
          add(Cell(client: client, direction: direction, discovery: .privateTracker))
        }
        for client in clients where client == .deluge { add(Cell(client: client, direction: direction, encryption: .required)) }
        for client in clients where client == .qbittorrent { add(Cell(client: client, direction: direction, swirlEncryption: .required)) }
      }
      for client in clients where client == .qbittorrent { add(Cell(client: client, direction: .swirlReceives, proxy: .socks5)) }
      cells += canaries(clients: clients.filter { $0 == .qbittorrent }, kinds: [.pieceData, .request])
    case .nightly:
      for client in clients {
        for direction in Direction.allCases {
          for format in TorrentFormat.allCases {
            for start in StartKind.allCases where start != .magnetPart {
              for encryption in Encryption.allCases {
                add(Cell(client: client, direction: direction, format: format, start: start, encryption: encryption))
              }
            }
          }
          let base = Cell(client: client, direction: direction)
          for (swirl, other) in mixedEncryption { add(base.with { $0.encryption = other; $0.swirlEncryption = swirl }) }
          add(base.with { $0.family = .v6 })
          add(base.with { $0.transport = .utp })
          // Holepunching meets over uTP only (BEP 55).
          for discovery in Discovery.allCases where discovery != .direct {
            add(base.with { $0.discovery = discovery; if discovery == .holepunch { $0.transport = .utp } })
          }
          add(base.with { $0.discovery = .tracker; $0.family = .v6 })
          // The DHT over IPv6 (BEP 32), with Swirl at its IPv6 address alone inside the network (NodeSite.ipv6Only).
          add(base.with { $0.discovery = .dht; $0.family = .v6 })
          for interruption in Interruption.allCases where interruption != .none { add(base.with { $0.interruption = interruption }) }
          for pieceLength in pieceLengths {
            for format in [TorrentFormat.v1, .v2, .hybrid] { add(base.with { $0.pieceLength = pieceLength; $0.format = format }) }
          }
          for format in TorrentFormat.allCases {
            add(base.with { $0.layout = .many; $0.format = format })
            add(base.with { $0.layout = .many; $0.format = format; $0.start = .magnet })
            // A link to some of the files, which only makes sense with many of them (BEP 53).
            add(base.with { $0.layout = .many; $0.format = format; $0.start = .magnetPart })
          }
          for line in Line.allCases where line != .clean { add(base.with { $0.line = line }) }
        }
      }
      cells += canaries(clients: clients, kinds: Corruption.allCases)
      cells += proxied(clients: clients)
    }
    return cells
  }

  /// Through each proxy in both directions, and once with the proxy stopped, with qBittorrent, since a proxy is between Swirl
  /// and everyone alike. Each also loads a file from the web server through the proxy.
  static func proxied(clients: [ClientKind]) -> [Cell] {
    guard clients.contains(.qbittorrent) else { return [] }
    var cells: [Cell] = []
    for proxy in [ProxyChoice.socks5, .http, .https] {
      for direction in Direction.allCases { cells.append(Cell(client: .qbittorrent, direction: direction, proxy: proxy)) }
    }
    cells.append(Cell(client: .qbittorrent, direction: .swirlReceives, proxy: .stopped))
    return cells
  }

  /// Runs with a deliberate error: a plain connection, so that the relay can read the messages, except for `stream`.
  static func canaries(clients: [ClientKind], kinds: [Corruption]) -> [Cell] {
    var cells: [Cell] = []
    for client in clients {
      for direction in Direction.allCases {
        for kind in kinds where kind != .none && kind.applies(to: direction) {
          cells.append(
            Cell(client: client, direction: direction, encryption: kind.needsPlaintext ? .off : .required, corruption: kind))
        }
      }
    }
    return cells
  }
}

extension Cell {
  func with(_ change: (inout Cell) -> Void) -> Cell {
    var copy = self
    change(&copy)
    return copy
  }
}
