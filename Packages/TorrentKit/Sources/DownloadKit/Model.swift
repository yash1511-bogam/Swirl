import Foundation

// MARK: What to download

/// Names one download for as long as it's in the list.
public struct DownloadID: Hashable, Sendable, Codable, CustomStringConvertible {
  public let rawValue: String

  public init(_ rawValue: String) { self.rawValue = rawValue }
  /// A new one that nothing else has.
  public init() { rawValue = UUID().uuidString }

  public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  public var description: String { rawValue }

  /// The name of its saved state. IDs come from the app, so only letters, digits and a few marks are kept.
  var fileName: String {
    let kept = rawValue.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" }
    let name = String(String.UnicodeScalarView(kept)).prefix(80)
    return name.isEmpty || name.count != rawValue.count ? "download-" + DownloadNames.stableHash(rawValue) : String(name)
  }
}

/// One place a file can be loaded from.
public struct DownloadMirror: Sendable, Codable, Hashable {
  public var url: URL
  /// Lower is better, as in Metalink files (1 to 999999). Nil for an address without one.
  public var priority: Int?
  /// The country it's in, as two letters, where a Metalink file says so.
  public var location: String?

  public init(_ url: URL, priority: Int? = nil, location: String? = nil) {
    self.url = url
    self.priority = priority.map { min(max($0, 1), 999_999) }
    self.location = location
  }
}

/// Where a download's bytes go.
public enum DownloadDestination: Sendable, Codable, Hashable {
  /// A folder on this device. The file's name is decided once the server has said what it suggests.
  case folder(URL)
  /// Something that takes the file from its first byte to its last, such as cloud storage. The text is the caller's own
  /// and comes back when the stream is opened (`DownloadStreams`).
  case stream(String)
}

/// What a file's bytes must add up to.
public struct DownloadDigest: Sendable, Codable, Hashable {
  public enum Algorithm: String, Sendable, Codable, CaseIterable {
    case sha256 = "sha-256"
    case sha512 = "sha-512"
    case sha384 = "sha-384"
    case sha1 = "sha-1"
    case md5 = "md5"

    /// How long its hashes are, in bytes.
    public var byteCount: Int {
      switch self {
      case .sha256: 32
      case .sha512: 64
      case .sha384: 48
      case .sha1: 20
      case .md5: 16
      }
    }

    /// Whether someone could make another file with the same hash on purpose. Such a hash still finds accidents.
    public var isWeak: Bool { self == .sha1 || self == .md5 }

    /// The name people know it by.
    public var label: String {
      switch self {
      case .sha256: "SHA-256"
      case .sha512: "SHA-512"
      case .sha384: "SHA-384"
      case .sha1: "SHA-1"
      case .md5: "MD5"
      }
    }

    /// The better of two comes first.
    var rank: Int {
      switch self {
      case .sha512: 0
      case .sha384: 1
      case .sha256: 2
      case .sha1: 3
      case .md5: 4
      }
    }

    /// Reads the names that servers, Metalink files and people use: "sha-256", "SHA256", "sha".
    public init?(name: String) {
      guard name.utf8.count <= 16 else { return nil }
      switch name.lowercased().filter({ $0 != "-" && $0 != "_" && $0 != " " }) {
      case "sha256", "sha2256": self = .sha256
      case "sha512", "sha2512": self = .sha512
      case "sha384", "sha2384": self = .sha384
      case "sha1", "sha": self = .sha1
      case "md5": self = .md5
      default: return nil
      }
    }
  }

  /// Who said so.
  public enum Origin: String, Sendable, Codable, CaseIterable {
    case byHand, metalink, server, checksumFile
  }

  public var algorithm: Algorithm
  /// The hash itself, as bytes.
  public var value: Data
  public var origin: Origin

  public init(_ algorithm: Algorithm, _ value: Data, from origin: Origin) {
    self.algorithm = algorithm
    self.value = value
    self.origin = origin
  }

  /// Reads what people paste: a hash in hexadecimal or Base64, with or without its kind in front ("sha256:…", "SHA-512=…").
  /// Without a kind, the length decides.
  public init?(text: String, from origin: Origin = .byHand) {
    guard let (algorithm, bytes) = Self.read(text) else { return nil }
    self.init(algorithm, bytes, from: origin)
  }

  /// Like `init(text:)`, for a hash whose kind is known already, such as one from a file called `SHA256SUMS`. No two
  /// kinds have hashes of the same length, so one of another length is refused.
  init?(text: String, as algorithm: Algorithm, from origin: Origin) {
    guard let (found, bytes) = Self.read(text), found == algorithm else { return nil }
    self.init(algorithm, bytes, from: origin)
  }

  private static func read(_ text: String) -> (Algorithm, Data)? {
    var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.utf8.count <= 400 else { return nil }
    var kind: Algorithm?
    if let mark = text.firstIndex(where: { $0 == ":" || $0 == "=" }), let algorithm = Algorithm(name: String(text[..<mark])) {
      kind = algorithm
      text = String(text[text.index(after: mark)...])
    } else if let mark = text.firstIndex(of: "-"), text[..<mark].lowercased().hasPrefix("sha"), let algorithm = Algorithm(name: String(text[..<mark])) {
      // The form browsers use for scripts: "sha256-" and then Base64.
      kind = algorithm
      text = String(text[text.index(after: mark)...])
    }
    // Some pages group the digits with spaces.
    text = text.filter { !$0.isWhitespace }.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    for bytes in [Data(hex: text), Data(base64Encoded: text)].compactMap({ $0 }) {
      if let kind {
        if bytes.count == kind.byteCount { return (kind, bytes) }
      } else if let algorithm = Algorithm.allCases.first(where: { $0.byteCount == bytes.count }) {
        return (algorithm, bytes)
      }
    }
    return nil
  }

  /// The hash the way checksum files write it.
  public var hex: String { value.map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined() }
}

/// Hashes of a file's parts, one after the other, so that only a damaged part has to be loaded again.
public struct DownloadPieces: Sendable, Codable, Hashable {
  public var algorithm: DownloadDigest.Algorithm
  /// How long each part is. The last one is as long as what's left.
  public var length: Int64
  public var hashes: [Data]

  public init(algorithm: DownloadDigest.Algorithm, length: Int64, hashes: [Data]) {
    self.algorithm = algorithm
    self.length = length
    self.hashes = hashes
  }

  /// Whether they can be the parts of a file of this size.
  public func fits(size: Int64) -> Bool {
    // Both within what a file can be, so that the sum below can't overflow, whatever a saved or a stranger's length says.
    guard length > 0, length <= DownloadLimits.largestFile, size >= 0, size <= DownloadLimits.largestFile, hashes.allSatisfy({ $0.count == algorithm.byteCount })
    else { return false }
    return Int64(hashes.count) == (size + length - 1) / length
  }

  /// The bytes of part `index` of a file that's `size` long.
  func range(_ index: Int, size: Int64) -> Range<Int64> {
    let start = min(Int64(index) * length, size)
    return start..<min(start + length, size)
  }

  /// The parts that `range` touches, in a file that's `size` long.
  func touched(by range: Range<Int64>, size: Int64) -> ClosedRange<Int>? {
    guard length > 0, !hashes.isEmpty, !range.isEmpty, range.lowerBound >= 0, range.lowerBound < size else { return nil }
    let first = Int(range.lowerBound / length), last = Int((min(range.upperBound, size) - 1) / length)
    guard first < hashes.count else { return nil }
    return first...min(last, hashes.count - 1)
  }
}

/// A name and password for a site, and what a browser would send it. The caller keeps these, in its encrypted store:
/// nothing here writes them anywhere, and they only ever go to the site they're for.
public struct DownloadSignIn: Sendable, Codable, Hashable {
  public var user: String?
  public var password: String?
  /// What a browser would send as `Cookie`.
  public var cookies: String?
  /// Other headers the person supplied, such as a token.
  public var headers: [String: String]

  public init(user: String? = nil, password: String? = nil, cookies: String? = nil, headers: [String: String] = [:]) {
    self.user = user
    self.password = password
    self.cookies = cookies
    self.headers = headers
  }

  public var isEmpty: Bool { (user ?? "").isEmpty && (password ?? "").isEmpty && (cookies ?? "").isEmpty && headers.isEmpty }

  /// Takes a name and password out of an address like `https://name:password@host/file`. The address that comes back
  /// has neither, so that it can be saved and shown.
  public static func split(_ url: URL) -> (url: URL, signIn: DownloadSignIn?) {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.user != nil || parts.password != nil else { return (url, nil) }
    let signIn = DownloadSignIn(user: parts.user, password: parts.password)
    parts.user = nil
    parts.password = nil
    return (parts.url ?? url, signIn.isEmpty ? nil : signIn)
  }

  /// Headers that change how a request itself works can't be given this way.
  private static let reservedHeaders: Set<String> = [
    "host", "range", "if-range", "if-match", "if-none-match", "if-modified-since", "if-unmodified-since", "content-length", "content-type",
    "transfer-encoding", "connection", "upgrade", "te", "trailer", "keep-alive", "expect", "accept-encoding", "cookie", "want-repr-digest",
    "want-content-digest", "user-agent", "referer",
  ]

  /// The person's headers that may be sent: proper names, values without line breaks, not too many and not too long.
  var usableHeaders: [(name: String, value: String)] {
    headers.sorted { $0.key < $1.key }.prefix(32).compactMap { name, value in
      let lower = name.lowercased()
      guard !name.isEmpty, name.utf8.count <= 64, name.utf8.allSatisfy(HTTPText.isToken), !Self.reservedHeaders.contains(lower),
        !lower.hasPrefix("proxy-"), !lower.hasPrefix("sec-"), let value = HTTPText.fieldValue(value, limit: 8_192)
      else { return nil }
      return (name, value)
    }
  }

  /// The cookies, if they can be sent as they are.
  var usableCookies: String? { cookies.flatMap { HTTPText.fieldValue($0, limit: 16_384) } }

  /// A name and password, for servers that ask for them.
  var hasPassword: Bool { !(user ?? "").isEmpty }
}

/// One file to download.
public struct DownloadRequest: Sendable, Codable, Hashable {
  public var id: DownloadID
  /// Where the file is. The first is the address that was given. The others have the same file.
  public var mirrors: [DownloadMirror]
  public var destination: DownloadDestination
  /// The name the person wants. Nil for what the server suggests. It may lead into folders, like "Debian/netinst.iso",
  /// which are made inside the destination.
  public var name: String?
  /// What the file must add up to, given by hand or by a Metalink file.
  public var digests: [DownloadDigest]
  /// Hashes of its parts, from a Metalink file.
  public var pieces: DownloadPieces?
  /// Its size, where something other than the server said so.
  public var size: Int64?
  /// Whether the person typed the address themselves. Only then may it be on this device or in the same home.
  public var allowsLocalAddresses: Bool
  /// The most connections one server gets. Nil for the standard.
  public var connections: Int?
  /// The page the link was on, which some servers want to hear.
  public var referrer: URL?
  /// Whether to look for a checksum file next to the file when nothing else says what it must add up to.
  public var looksForChecksumFile: Bool
  /// The most bytes per second this download may use, besides the limit for everything. Nil for none of its own.
  public var speedLimit: Int?
  /// For a stream destination that can load files from an address itself: let it, so the bytes never pass through this
  /// device. Then they can't be checked here either.
  public var letsDestinationFetch: Bool
  public var added: Date

  public init(
    id: DownloadID = DownloadID(), url: URL, mirrors: [DownloadMirror] = [], destination: DownloadDestination, name: String? = nil,
    digests: [DownloadDigest] = [], pieces: DownloadPieces? = nil, size: Int64? = nil, allowsLocalAddresses: Bool = false,
    connections: Int? = nil, referrer: URL? = nil, looksForChecksumFile: Bool = true, speedLimit: Int? = nil, letsDestinationFetch: Bool = false,
    added: Date = Date()
  ) {
    self.id = id
    self.mirrors = [DownloadMirror(url)] + mirrors.filter { $0.url != url }
    self.destination = destination
    self.name = name
    self.digests = digests
    self.pieces = pieces
    self.size = size
    self.allowsLocalAddresses = allowsLocalAddresses
    self.connections = connections
    self.referrer = referrer
    self.looksForChecksumFile = looksForChecksumFile
    self.speedLimit = speedLimit
    self.letsDestinationFetch = letsDestinationFetch
    self.added = added
  }

  /// The address that was given.
  public var url: URL? { mirrors.first?.url }

  private enum CodingKeys: String, CodingKey {
    case id, mirrors, destination, name, digests, pieces, size, allowsLocalAddresses, connections, referrer, looksForChecksumFile, speedLimit
    case letsDestinationFetch, added
  }

  /// Everything but the ID, the addresses and the destination may be missing, so that lists saved by earlier versions open.
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(DownloadID.self, forKey: .id)
    mirrors = try values.decode([DownloadMirror].self, forKey: .mirrors)
    destination = try values.decode(DownloadDestination.self, forKey: .destination)
    name = try values.decodeIfPresent(String.self, forKey: .name)
    digests = try values.decodeIfPresent([DownloadDigest].self, forKey: .digests) ?? []
    pieces = try values.decodeIfPresent(DownloadPieces.self, forKey: .pieces)
    size = try values.decodeIfPresent(Int64.self, forKey: .size)
    allowsLocalAddresses = try values.decodeIfPresent(Bool.self, forKey: .allowsLocalAddresses) ?? false
    connections = try values.decodeIfPresent(Int.self, forKey: .connections)
    referrer = try values.decodeIfPresent(URL.self, forKey: .referrer)
    looksForChecksumFile = try values.decodeIfPresent(Bool.self, forKey: .looksForChecksumFile) ?? true
    speedLimit = try values.decodeIfPresent(Int.self, forKey: .speedLimit)
    letsDestinationFetch = try values.decodeIfPresent(Bool.self, forKey: .letsDestinationFetch) ?? false
    added = try values.decodeIfPresent(Date.self, forKey: .added) ?? Date()
  }
}

/// Sizes beyond what any real file has. Strangers can write any number, and these keep arithmetic far from overflowing.
enum DownloadLimits {
  /// 1 PiB.
  static let largestFile: Int64 = 1 << 50
  static let mirrors = 64
}

// MARK: How it's going

public enum DownloadState: String, Sendable, Codable, CaseIterable {
  /// Waiting for its turn.
  case queued
  /// Asking the server, or waiting for the network.
  case connecting
  case downloading
  case paused
  /// Comparing the file with its checksum.
  case checking
  case done
  case failed

  /// Whether it's using the network or the disk right now.
  public var isRunning: Bool { self == .connecting || self == .downloading || self == .checking }
}

/// One connection of a download.
public struct DownloadConnection: Sendable, Codable, Hashable, Identifiable {
  public var id: Int
  /// The server it goes to.
  public var host: String
  /// Bytes per second.
  public var speed: Double
  /// Where in the file it is, and where its part ends.
  public var position: Int64
  public var end: Int64?
  /// "h3", "h2" or "http/1.1", once that's known.
  public var transport: String?

  public init(id: Int, host: String, speed: Double = 0, position: Int64 = 0, end: Int64? = nil, transport: String? = nil) {
    self.id = id
    self.host = host
    self.speed = speed
    self.position = position
    self.end = end
    self.transport = transport
  }
}

/// One of the places a download comes from, for the details.
public struct DownloadSourceStatus: Sendable, Codable, Hashable {
  public enum State: String, Sendable, Codable {
    /// Not needed so far.
    case unused
    case inUse
    /// It had problems, and is tried again later.
    case waiting
    /// It sent something wrong, or can't send this file, so it isn't asked again.
    case dropped
  }

  public var host: String
  public var state: State
  public var connections: Int
  /// Bytes per second while it's in use.
  public var speed: Double
  public var received: Int64
  public var errors: Int
  /// What went wrong last.
  public var problem: DownloadError?
  /// What a web server said proves its file is still the same one, for the details. Nil until it answered, and for other servers.
  public var validator: DownloadValidator?

  public init(
    host: String, state: State = .unused, connections: Int = 0, speed: Double = 0, received: Int64 = 0, errors: Int = 0, problem: DownloadError? = nil,
    validator: DownloadValidator? = nil
  ) {
    self.host = host
    self.state = state
    self.connections = connections
    self.speed = speed
    self.received = received
    self.errors = errors
    self.problem = problem
    self.validator = validator
  }
}

/// Whether a finished file is what it should be.
public struct DownloadCheck: Sendable, Codable, Hashable {
  public enum Result: String, Sendable, Codable {
    /// Not looked at yet.
    case pending
    /// The file adds up to what was expected.
    case matched
    /// Nothing said what the file must add up to, so nobody knows whether it's whole.
    case nothingToCheck
    /// The destination loaded the file from its address itself, so its bytes never came here to be checked.
    case fetchedByDestination
  }

  public var result: Result
  public var algorithm: DownloadDigest.Algorithm?
  public var origin: DownloadDigest.Origin?

  public init(_ result: Result = .pending, algorithm: DownloadDigest.Algorithm? = nil, origin: DownloadDigest.Origin? = nil) {
    self.result = result
    self.algorithm = algorithm
    self.origin = origin
  }

  /// In words for people.
  public var message: String? {
    switch result {
    case .pending: return nil
    case .nothingToCheck: return String(localized: "There was nothing to check this file against, so it could be damaged without anyone knowing.")
    case .fetchedByDestination: return String(localized: "The service downloaded this file itself, so it couldn’t be checked here.")
    case .matched:
      let kind = algorithm?.label ?? ""
      switch origin {
      case .byHand: return String(localized: "The file matches the \(kind) checksum you entered.")
      case .metalink: return String(localized: "The file matches the \(kind) checksum from its Metalink file.")
      case .checksumFile: return String(localized: "The file matches the \(kind) checksum that’s published next to it.")
      case .server, nil: return String(localized: "The file matches the \(kind) checksum the server sent.")
      }
    }
  }
}

/// Something about a download that the person should know, though it went on.
public enum DownloadWarning: Sendable, Codable, Hashable {
  /// The server can't send part of a file, or can't prove that it's still the same one. Pausing starts over.
  case cannotContinue
  /// The file changed on the server halfway, so it was loaded again from the start.
  case startedOver
  /// The name's ending says one thing and the content another.
  case contentDoesNotFit(ContentKind)
  /// The only checksum there was is of a kind that finds accidents, but not tampering.
  case weakCheck(DownloadDigest.Algorithm)
  /// Part of the file had left for its destination before the check could start, so the whole of it wasn't checked.
  case notChecked
  /// A mirror sent data that didn't fit the file, so it isn't used for this download any more.
  case sourceDropped(host: String)

  public var message: String {
    switch self {
    case .cannotContinue: String(localized: "This server can’t continue a download. If you pause it, it starts over.")
    case .startedOver: String(localized: "The file changed on the server, so the download started over.")
    case .contentDoesNotFit(let kind):
      String(localized: "The file’s name doesn’t fit what’s in it. It looks like \(kind.label). Be careful when you open it.")
    case .weakCheck(let algorithm): String(localized: "The only checksum for this file is \(algorithm.label), which finds accidents but not tampering.")
    case .notChecked: String(localized: "Part of this file was sent on before it could be checked, so only the rest was.")
    case .sourceDropped(let host): String(localized: "“\(host)” sent data that didn’t fit the file, so the rest came from elsewhere.")
    }
  }
}

/// A download as the apps show it.
public struct DownloadStatus: Sendable, Codable, Hashable, Identifiable {
  public var id: DownloadID
  /// The address that was given.
  public var url: URL
  /// The file's name: the final one, or the best guess so far.
  public var name: String
  public var state: DownloadState
  /// The file's size in bytes, where that's known.
  public var size: Int64?
  /// The bytes that have safely arrived.
  public var received: Int64
  /// Bytes per second, over the last few seconds.
  public var speed: Double
  /// Seconds until it's done at this speed.
  public var timeLeft: TimeInterval?
  /// One for each connection that's open, with its speed.
  public var connections: [DownloadConnection]
  /// Each place the file comes from.
  public var sources: [DownloadSourceStatus]
  /// Progress of the check, 0 to 1, while it's checking.
  public var checked: Double?
  /// Whether what's there survives a pause, a crash or a lost connection.
  public var canContinue: Bool
  /// The file on this device: the unfinished one while it loads, the finished one afterwards.
  public var file: URL?
  /// Where the file is going instead of this device, in the destination's own words.
  public var place: String?
  public var destination: DownloadDestination
  /// What the server calls its kind, such as "application/zip".
  public var type: String?
  public var check: DownloadCheck
  public var warnings: [DownloadWarning]
  /// Why it failed.
  public var error: DownloadError?
  /// Why nothing is moving, when that's expected to pass by itself.
  public var notice: String?
  public var added: Date
  public var finished: Date?
  /// Its place in the queue, from 0.
  public var queuePosition: Int
  /// A speed limit of its own in bytes per second, besides the limits for everything. Nil for none.
  public var speedLimit: Int?

  /// 0 to 1, where the size is known.
  public var progress: Double? {
    guard let size else { return nil }
    return size > 0 ? min(Double(received) / Double(size), 1) : (state == .done ? 1 : 0)
  }

  /// Why it failed, in plain words.
  public var message: String? { error?.errorDescription }

  public init(
    id: DownloadID, url: URL, name: String, state: DownloadState = .queued, size: Int64? = nil, received: Int64 = 0, speed: Double = 0,
    timeLeft: TimeInterval? = nil, connections: [DownloadConnection] = [], sources: [DownloadSourceStatus] = [], checked: Double? = nil,
    canContinue: Bool = true, file: URL? = nil, place: String? = nil, destination: DownloadDestination, type: String? = nil,
    check: DownloadCheck = DownloadCheck(), warnings: [DownloadWarning] = [], error: DownloadError? = nil, notice: String? = nil,
    added: Date = Date(), finished: Date? = nil, queuePosition: Int = 0, speedLimit: Int? = nil
  ) {
    self.id = id
    self.url = url
    self.name = name
    self.state = state
    self.size = size
    self.received = received
    self.speed = speed
    self.timeLeft = timeLeft
    self.connections = connections
    self.sources = sources
    self.checked = checked
    self.canContinue = canContinue
    self.file = file
    self.place = place
    self.destination = destination
    self.type = type
    self.check = check
    self.warnings = warnings
    self.error = error
    self.notice = notice
    self.added = added
    self.finished = finished
    self.queuePosition = queuePosition
    self.speedLimit = speedLimit
  }
}

/// What happened in the list of downloads.
public enum DownloadEvent: Sendable {
  case changed(DownloadStatus)
  case removed(DownloadID)
}

// MARK: What can go wrong

/// Why a download failed, sorted by what the person can do about it.
public enum DownloadError: Error, Codable, Sendable, Hashable {
  /// Not an http or https address, or not an address at all.
  case notWebAddress
  /// A kind of address that nothing here can load, such as "ftp" without the app's help.
  case unsupported(scheme: String)
  /// The address is on this device or in the same network, and the person didn't type it themselves.
  case localAddress(host: String)
  /// A port that belongs to another kind of service, such as mail, in an address the person didn't type.
  case blockedPort(Int)
  case tooManyRedirects
  case notFound
  case forbidden
  case needsSignIn(host: String)
  case signInRefused(host: String)
  /// Any other answer that isn't a success.
  case server(status: Int)
  /// The server said to come back later, more often than is worth waiting for.
  case busy
  /// A link that only worked for a while, and nobody had a new one.
  case expired
  /// The file kept changing on the server.
  case changed
  /// The answer wasn't what was asked for: another part of the file, or one that makes no sense.
  case wrongAnswer
  /// The server sends whole files when it's asked for parts of them.
  case ignoresRanges
  case tooMuch
  /// The connection broke again and again, and the server can't continue where it stopped.
  case cutOff
  /// The whole file doesn't add up to its checksum.
  case checksum(DownloadDigest.Algorithm)
  /// Parts of it arrived damaged, also when they were loaded again.
  case damaged
  case noSpace(needed: Int64, free: Int64)
  case diskFull
  /// The file couldn't be written, for the reason the system gives.
  case file(reason: String)
  /// The destination that isn't this device refused it, for the reason it gives.
  case destination(reason: String)
  case offline
  /// The privacy settings' route doesn't let downloads go now, for this reason in its own words, such as while the VPN they
  /// have to take is down. It's waited for like a lost connection.
  case waitingForRoute(reason: String)
  case timedOut
  case hostNotFound(host: String)
  case refused(host: String)
  case untrustedCertificate
  /// The network failed in a way the system describes.
  case network(reason: String)
  /// A server that can't wait sends faster than the bytes can be passed on, and there's no memory to keep them.
  case cannotKeepUp
  /// What a parser of a Metalink file, a page or a list of checksums found wrong.
  case unreadable(what: String)

  /// Problems that pass by themselves, so it's worth trying again without asking.
  public var isTemporary: Bool {
    switch self {
    case .offline, .waitingForRoute, .timedOut, .hostNotFound, .refused, .busy, .network: true
    default: false
    }
  }

  /// Whether the network itself is missing, which is worth waiting for however long it takes.
  var isOffline: Bool { self == .offline }

  /// What the system's loader calls it becomes one of ours.
  static func from(_ error: any Error, host: String = "") -> any Error {
    if let error = error as? DownloadError { return error }
    if error is CancellationError { return error }
    if let error = error as? URLError {
      let host = error.failingURL?.host() ?? host
      switch error.code {
      case .cancelled: return CancellationError()
      case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return DownloadError.offline
      // A connection that broke says nothing about the network as a whole: the next one may well work.
      case .networkConnectionLost: return DownloadError.network(reason: error.localizedDescription)
      case .timedOut: return DownloadError.timedOut
      case .cannotFindHost, .dnsLookupFailed: return DownloadError.hostNotFound(host: host)
      case .cannotConnectToHost: return DownloadError.refused(host: host)
      case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid:
        return DownloadError.untrustedCertificate
      case .httpTooManyRedirects: return DownloadError.tooManyRedirects
      case .dataLengthExceedsMaximum: return DownloadError.tooMuch
      case .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData: return DownloadError.wrongAnswer
      default: return DownloadError.network(reason: error.localizedDescription)
      }
    }
    return error
  }

  /// Any error as one of these, for showing and saving.
  static func known(_ error: any Error, host: String = "") -> DownloadError {
    switch from(error, host: host) {
    case let known as DownloadError: known
    case is CancellationError: .network(reason: String(localized: "The download was stopped."))
    case let other: .network(reason: other.localizedDescription)
    }
  }

  /// Whether the connection broke on the way, which says nothing about the file.
  var isConnectionTrouble: Bool {
    switch self {
    case .offline, .waitingForRoute, .timedOut, .network, .refused, .hostNotFound: true
    default: false
    }
  }
}

extension DownloadError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .notWebAddress: String(localized: "That isn’t a web address.")
    case .unsupported(let scheme): String(localized: "Addresses that begin with “\(scheme)” can’t be downloaded here.")
    case .localAddress(let host):
      String(localized: "This link leads to “\(host)”, which is on this device or in your own network. Links from elsewhere may not go there. If you trust it, type the address yourself.")
    case .blockedPort(let port): String(localized: "Links from elsewhere can’t lead to port \(port), which belongs to another kind of service.")
    case .tooManyRedirects: String(localized: "The server kept sending the download on to other addresses.")
    case .notFound: String(localized: "The server doesn’t have this file. Check the link.")
    case .forbidden: String(localized: "The server doesn’t allow this download. You may have to sign in on its website first.")
    case .needsSignIn(let host): String(localized: "“\(host)” wants a name and password for this file.")
    case .signInRefused(let host): String(localized: "“\(host)” didn’t accept the name and password.")
    case .server(let status): String(localized: "The server answered with an error (\(status)).")
    case .busy: String(localized: "The server is too busy right now. Try again later.")
    case .expired: String(localized: "This link has expired. Get a new one from the website, and use Replace Link to go on where the download stopped.")
    case .changed: String(localized: "The file on the server keeps changing, so it can’t be downloaded in one piece.")
    case .wrongAnswer: String(localized: "The server sent something other than what was asked for.")
    case .ignoresRanges: String(localized: "The server can’t send parts of files.")
    case .tooMuch: String(localized: "The server sent much more than expected.")
    case .cutOff: String(localized: "The connection kept breaking, and this server can’t continue where it stopped.")
    case .checksum(let algorithm):
      String(localized: "The file doesn’t match its \(algorithm.label) checksum. It’s damaged, or it isn’t the original.")
    case .damaged: String(localized: "Parts of the file kept arriving damaged.")
    case .noSpace(let needed, let free):
      String(localized: "There isn’t enough room for this file. It needs \(Self.size(needed)), and \(Self.size(free)) is free.")
    case .diskFull: String(localized: "There’s no room left where this file is saved.")
    case .file(let reason): String(localized: "The file couldn’t be saved: \(reason)")
    case .destination(let reason): reason
    case .offline: String(localized: "The internet connection was lost.")
    case .waitingForRoute(let reason): reason
    case .timedOut: String(localized: "The server took too long to answer.")
    case .hostNotFound(let host): String(localized: "The server “\(host)” couldn’t be found. Check the address and your internet connection.")
    case .refused(let host): String(localized: "“\(host)” isn’t accepting connections. Check the address and port.")
    case .untrustedCertificate:
      String(localized: "The server’s identity couldn’t be verified, so nothing was sent. Its certificate may be expired or self-signed.")
    case .network(let reason): reason
    case .cannotKeepUp:
      String(localized: "This server sends the file faster than it can be passed on, and it can’t wait. Save the file on this device instead.")
    case .unreadable(let what): what
    }
  }

  /// A size the way people read it, such as "1.2 GB".
  static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

extension Data {
  /// Reads hexadecimal text. Nil if it's anything else.
  init?(hex: String) {
    let digits = Array(hex.utf8)
    guard !digits.isEmpty, digits.count % 2 == 0 else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(digits.count / 2)
    func value(_ digit: UInt8) -> UInt8? {
      switch digit {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
      case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
      case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
      default: nil
      }
    }
    for index in stride(from: 0, to: digits.count, by: 2) {
      guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
      bytes.append(high << 4 | low)
    }
    self.init(bytes)
  }
}
