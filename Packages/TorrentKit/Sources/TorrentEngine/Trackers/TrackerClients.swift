import Foundation

// What HTTP and UDP trackers have in common. The clients are in HTTPTrackerClient.swift and UDPTrackerClient.swift, a
// torrent's tiers in TrackerAnnouncer.swift, and what all transfers share, such as when to announce, in TrackerScheduler.swift.

enum TrackerEvent: String, Sendable {
  case none = ""
  case started
  case stopped
  case completed
  /// What a partial seed says instead of nothing, with every regular announcement (BEP 21): it skipped files and has all
  /// the others, so trackers don't count it as one that downloads.
  case paused

  /// BEP 15 has no number for "paused": a UDP tracker hears a regular announcement, 0, and sees from `left` what's missing.
  var udpCode: UInt32 {
    switch self {
    case .none, .paused: 0
    case .completed: 1
    case .started: 2
    case .stopped: 3
    }
  }

  /// Whether it's news that trackers hear at once, past their intervals. "paused" only comes with regular announcements.
  var isNews: Bool {
    switch self {
    case .started, .stopped, .completed: true
    case .none, .paused: false
    }
  }
}

struct AnnounceRequest: Sendable {
  var infoHash: Data
  var peerID: Data
  /// The port peers reach this device on over IPv4, which can be the router's, and over IPv6 unless `ipv6Port` says another.
  var port: UInt16
  var uploaded: Int64
  var downloaded: Int64
  var left: Int64
  var event: TrackerEvent
  var numWant: Int
  var key: UInt32
  /// Less to recognize: HTTP trackers aren't told the app's name either.
  var hidesClient = false
  /// Over which kind of address, for trackers that are announced to over each by itself (BEP 7). Nil: the way the system
  /// chooses.
  var family: AddressFamily?
  /// What the tracker asked to be given back (BEP 3's "tracker id").
  var trackerID: String?
  /// A paired device that doesn't manage this one named the tracker from afar: it's only asked where its addresses are on the
  /// internet, after every lookup and redirect too (TrackerHTTP+Internet.swift).
  var keepsToTheInternet = false
  /// The port for IPv6 where it isn't `port`: the router may forward another port than the local one over IPv4, but over IPv6
  /// it only opens its firewall for the local one.
  var ipv6Port: UInt16?

  /// The port to say in an announcement that goes over `family`. Where that isn't known, IPv4's.
  func port(over family: AddressFamily?) -> UInt16 { family == .ipv6 ? ipv6Port ?? port : port }
}

struct AnnounceResponse: Sendable {
  var interval: Int
  var minInterval: Int?
  var peers: [PeerAddress]
  var seeders: Int?
  var leechers: Int?
  var warning: String?
  /// The tracker's own ID for this client, which goes back with the next announcements (BEP 3).
  var trackerID: String?
  /// How many downloaded it all, which some trackers say with the announcement too.
  var downloaded: Int?
  /// This device's address as the tracker saw it (BEP 24). Only a hint: a tracker can say anything.
  var externalAddress: String?
  /// The kind of address it went over, where that's known.
  var family: AddressFamily?
}

/// What a tracker says about a torrent when it's only asked for numbers (scrape, BEP 48 and BEP 15).
public struct TrackerCounts: Sendable, Hashable, Codable {
  public var seeders: Int?
  public var leechers: Int?
  /// How many downloaded it all.
  public var downloaded: Int?
  public var date: Date

  public init(seeders: Int?, leechers: Int?, downloaded: Int?, date: Date = Date()) {
    self.seeders = seeders
    self.leechers = leechers
    self.downloaded = downloaded
    self.date = date
  }
}

/// A tracker's answer to a scrape: numbers by info hash, without those it doesn't know.
struct ScrapeAnswer: Sendable {
  var counts: [Data: TrackerCounts]
  /// How long the tracker wants between scrapes (BEP 48's `min_request_interval`), in seconds.
  var minInterval: Int?
}

enum TrackerError: Error, LocalizedError, Sendable {
  case failure(String)
  case invalidResponse
  case timedOut
  case network(String)
  /// The tracker doesn't answer this kind of question, such as a scrape.
  case unsupported
  /// It didn't answer other transfers just now either, so it isn't asked again yet.
  case resting
  /// No client can use the address, such as a UDP tracker's without a port.
  case badAddress

  var errorDescription: String? {
    switch self {
    case .failure(let reason): reason
    case .invalidResponse: String(localized: "The tracker sent an invalid response.")
    case .timedOut: String(localized: "The tracker didn’t respond.")
    case .network(let why): why
    case .unsupported: String(localized: "The tracker doesn’t answer this question.")
    case .resting: String(localized: "The tracker didn’t respond to other transfers either. It’s asked again in a while.")
    case .badAddress: String(localized: "The tracker’s address is incomplete.")
    }
  }

  /// Whether the tracker was there at all. One that answered with an error is, and other transfers may still ask it.
  var isSilence: Bool {
    switch self {
    case .timedOut, .network, .resting: true
    case .failure, .invalidResponse, .unsupported, .badAddress: false
    }
  }
}

protocol TrackerClient: Sendable {
  func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse
  /// Numbers for several torrents in one question. Hashes the tracker doesn't know aren't in the answer.
  func scrape(_ infoHashes: [Data]) async throws -> ScrapeAnswer
  /// The kinds of address it's announced to over, each by itself (BEP 7). `[nil]` is once, the way the system chooses.
  func families() async -> [AddressFamily?]
  /// How many torrents one scrape may ask about. None: it can't be asked for numbers only.
  var scrapeLimit: Int { get }
}

extension TrackerClient {
  func scrape(_ infoHashes: [Data]) async throws -> ScrapeAnswer { throw TrackerError.unsupported }
  func families() async -> [AddressFamily?] { [nil] }
  var scrapeLimit: Int { 0 }
}

/// What a tracker says goes to people as it is, but only so much of it, and without control characters.
enum TrackerText {
  static func clean(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar) {
      scalars.append(scalar)
      if scalars.count >= 300 { break }
    }
    return String(scalars).trimmingCharacters(in: .whitespaces)
  }

  /// A tracker's ID for this client, which is sent back as it came: printable and short, or not at all.
  static func trackerID(_ data: Data?) -> String? {
    guard let data, (1...128).contains(data.count), data.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// A count that makes sense: none below zero, and none beyond what any swarm has.
  static func count(_ value: Int?) -> Int? {
    guard let value, (0...50_000_000).contains(value) else { return nil }
    return value
  }
}

// MARK: - Status

public struct TrackerStatus: Sendable, Hashable, Identifiable, Codable {
  public enum State: String, Sendable, Codable {
    case notContacted, updating, working, failed, disabled
  }

  /// How one kind of address fared. UDP and HTTP trackers are announced to over IPv4 and over IPv6, each by itself (BEP 7).
  public struct Family: Sendable, Hashable, Codable {
    /// Nil where the system chose the way, as for HTTP trackers with one kind of address or through a proxy.
    public var family: AddressFamily?
    public var state: State = .notContacted
    public var seeders: Int?
    public var leechers: Int?
    public var peersReceived = 0
    public var lastAnnounce: Date?
    public var nextAnnounce: Date?
    public var responseTime: TimeInterval?
    /// Why it failed.
    public var message: String?

    public init(family: AddressFamily?) { self.family = family }
  }

  public var id: String { url }
  /// Without a login, which is never shown, copied or shared: see `hasLogin`.
  public var url: String
  public var tier: Int
  public var state: State = .notContacted
  public var seeders: Int?
  public var leechers: Int?
  public var peersReceived = 0
  public var lastAnnounce: Date?
  public var nextAnnounce: Date?
  public var responseTime: TimeInterval?
  /// Why it failed.
  public var message: String?
  /// What the tracker warns about while it works.
  public var warning: String?
  /// The address has a name and password, which only the tracker gets.
  public var hasLogin = false
  /// How many downloaded it all, as the tracker says.
  public var downloaded: Int?
  /// When the numbers came from asking for numbers only, such as for a transfer that doesn't run.
  public var countedAt: Date?
  /// Each kind of address by itself, when it's announced to over both.
  public var families: [Family] = []

  public init(url: String, tier: Int) {
    self.url = url
    self.tier = tier
  }
}
