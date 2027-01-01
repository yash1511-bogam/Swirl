import Foundation

/// How much Swirl tells others about itself, as the separate option "less to recognize".
public struct PrivacySettings: Sendable, Codable, Hashable {
  /// No app name or version in handshakes, to DHT nodes and to HTTP trackers; no port of this device in the extension
  /// handshake; no Local Peer Discovery; and an ID of its own for each transfer, so that transfers can't be told to belong
  /// together. Private torrents still say they're Swirl, because private trackers only let apps in that they know. A proxy
  /// doesn't make anyone anonymous, and neither does this.
  public var lessToRecognize: Bool

  public init(lessToRecognize: Bool = false) { self.lessToRecognize = lessToRecognize }

  private enum CodingKeys: String, CodingKey { case lessToRecognize }

  /// What's missing is off, as it was before there was a choice.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    lessToRecognize = try container.decodeIfPresent(Bool.self, forKey: .lessToRecognize) ?? false
  }
}

extension PeerIdentity {
  /// For this run of the app only, so that a transfer's ID says nothing about another's, or about an earlier run's.
  private static let neutralSecret = Data.random(count: 32)

  /// What HTTP trackers are told instead of Swirl's name: the beginning that nearly every program sends.
  static let neutralAgent = "Mozilla/5.0"

  /// An ID of 20 letters and digits with no app's name or version in it: the same for one torrent while the app runs, and
  /// another one for each torrent.
  static func neutral(for infoHash: Data) -> Data {
    let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
    let digest = Hashing.sha1(neutralSecret + infoHash)
    return Data(digest.prefix(20).map { alphabet[Int($0) % alphabet.count] })
  }
}

/// What a transfer tells others about Swirl and this device.
extension TorrentController {
  /// Whether this transfer keeps the app's name and version to itself.
  var hidesClient: Bool { environment.configuration().privacy.lessToRecognize && !isPrivate }

  /// The ID this transfer goes by: the session's, or with less to recognize one of its own.
  var ourPeerID: Data { hidesClient ? PeerIdentity.neutral(for: infoHashes.wire) : environment.peerID }

  /// What the extension handshake calls the app, if anything.
  var advertisedClient: String? { hidesClient ? nil : PeerIdentity.clientVersion }

  /// The port the extension handshake gives a peer connected over `family`: the one that reaches this device from there, which
  /// over IPv4 can be the router's. None while nobody may connect to this device, such as through a proxy, and none with
  /// less to recognize.
  func advertisedPort(over family: AddressFamily) -> UInt16? {
    guard !environment.configuration().privacy.lessToRecognize, environment.network.factory.isListeningAllowed else { return nil }
    return environment.announcedPort(.tcp, family)
  }

  /// The port the DHT is told to tell others over each kind of address, the one peers of that kind reach: none while nobody
  /// may connect, so that it only looks for peers then.
  var dhtAnnouncePorts: [AddressFamily: UInt16] {
    guard environment.network.factory.isListeningAllowed else { return [:] }
    var ports: [AddressFamily: UInt16] = [:]
    for family in AddressFamily.allCases { ports[family] = environment.announcedPort(.tcp, family) }
    return ports
  }

  /// Whether DHT nodes of `family` are asked to take the port the announcement comes from instead (BEP 5's `implied_port`).
  /// That's right with uTP, which takes peers on the DHT's own socket, while the router doesn't say which port it forwards:
  /// the port the nodes see is then the one that reaches this device, whatever a router made of it. A port that the router
  /// forwards over IPv4 is announced as it is, and through a proxy the packets come from its relay.
  func dhtImpliesPort(_ family: AddressFamily) -> Bool {
    let network = environment.network
    guard environment.configuration().transports.mode.usesUTP, network.transports.manager != nil, let socket = network.multiplexer(family),
      !socket.isThroughProxy
    else { return false }
    // Over IPv6 the router changes no port: what it opens there is the local one.
    return socket.port == environment.announcedPort(.tcp, family) && (family == .ipv6 || !network.portMapper.isForwarding(local: socket.port))
  }

  /// Whether peers may hear which port the DHT answers on: not through a proxy, whose relay answers on another one.
  var sharesDHTPort: Bool { environment.network.multiplexer(.ipv4)?.isThroughProxy != true }
}
