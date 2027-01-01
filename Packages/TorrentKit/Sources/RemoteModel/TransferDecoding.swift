import Foundation
import RemoteKit
import TorrentCore
import TorrentEngine

/// A server's transfers as its `update` state has them (Docs/MOBILE.md), in this device's engine's own types.
public struct TransferList: Sendable, Hashable {
  public var torrents: [TorrentSnapshot]
  public var statistics: SessionStatistics
  /// Transfers that couldn't be read, which are left out rather than shown wrong.
  public var unreadable: Int

  public init(torrents: [TorrentSnapshot], statistics: SessionStatistics, unreadable: Int = 0) {
    self.torrents = torrents
    self.statistics = statistics
    self.unreadable = unreadable
  }
}

/// Reads the JSON of the Android bridge's encoders (Android/Bridge/Sources/SwirlBridge/JSON*.swift) as a server sends it. Every
/// member is checked for its kind, and lists for their length, before anything is used: a paired server is the person's own,
/// but whatever it sends still crossed a network.
public enum RemoteDecoding {
  /// More than any library has. A larger list isn't read at all.
  public static let maximumTransfers = 100_000
  static let maximumFiles = 1_000_000
  static let maximumPeers = 10_000
  static let maximumTrackers = 2_000
  static let maximumEvents = 10_000
  static let maximumSamples = 20_000
  static let maximumWebSeeds = 1_000
  static let maximumLabels = 1_000
  /// A piece map larger than this isn't shown. Torrents have far fewer pieces.
  static let maximumPieces = 16_000_000

  /// The `update` state: `torrents`, `statistics`, and the counts of labels and trackers, which the app counts itself.
  public static func transfers(_ update: JSONValue) throws -> TransferList {
    let members = try Members(update, at: "")
    let items = try members.list("torrents", limit: maximumTransfers) ?? []
    var torrents: [TorrentSnapshot] = []
    torrents.reserveCapacity(items.count)
    var seen = Set<TorrentID>()
    var unreadable = 0
    for item in items {
      // One that can't be read doesn't take the others with it.
      guard let torrent = try? snapshot(item), seen.insert(torrent.id).inserted else {
        unreadable += 1
        continue
      }
      torrents.append(torrent)
    }
    let statistics = try members.member("statistics").map { try self.statistics($0) } ?? SessionStatistics()
    return TransferList(torrents: torrents, statistics: statistics, unreadable: unreadable)
  }

  /// One transfer, as `JSON.torrent` writes it.
  public static func snapshot(_ value: JSONValue) throws -> TorrentSnapshot {
    let m = try Members(value, at: "torrent")
    let id = try m.needText("id")
    guard isTransferID(id) else { throw m.fail("id") }
    var t = TorrentSnapshot(described: TorrentID(rawValue: id), name: try m.needText("name"), addedDate: try m.needDate("addedDate"))
    // A state that a newer server has and this version doesn't know is shown as stopped, rather than hiding the transfer.
    t.activity = TorrentActivity(rawValue: try m.needText("activity")) ?? .stopped
    t.hasMetadata = try m.needFlag("hasMetadata")
    t.progress = fraction(try m.needDouble("progress"))
    t.checkProgress = try m.double("checkProgress").map(fraction)
    t.wantedSize = max(try m.needInt64("wantedSize"), 0)
    t.totalSize = max(try m.needInt64("totalSize"), 0)
    t.completedSize = max(try m.needInt64("completedSize"), 0)
    t.downloadRate = max(try m.needDouble("downloadRate"), 0)
    t.uploadRate = max(try m.needDouble("uploadRate"), 0)
    t.eta = try m.double("eta").flatMap { $0 >= 0 ? $0 : nil }
    t.connectedSeeds = max(try m.needInt("connectedSeeds"), 0)
    t.connectedPeers = max(try m.needInt("connectedPeers"), 0)
    t.swarmSeeds = try m.int("swarmSeeds")
    t.swarmLeechers = try m.int("swarmLeechers")
    if let estimate = try m.object("swarmEstimate") {
      t.swarmEstimate = SwarmEstimate(seeds: try estimate.needInt("seeds"), peers: try estimate.needInt("peers"))
    }
    t.uploadedTotal = max(try m.needInt64("uploadedTotal"), 0)
    t.downloadedTotal = max(try m.needInt64("downloadedTotal"), 0)
    t.ratio = max(try m.needDouble("ratio"), 0)
    t.completedDate = try m.date("completedDate")
    t.savePath = try m.needText("savePath")
    t.errorMessage = try m.text("errorMessage")
    t.isPrivate = try m.needFlag("isPrivate")
    t.labels = try m.texts("labels", limit: maximumLabels) ?? []
    t.trackerHosts = try m.texts("trackerHosts", limit: maximumTrackers) ?? []
    t.isSequential = try m.needFlag("isSequential")
    t.isForceStarted = try m.needFlag("isForceStarted")
    t.queuePosition = try m.needInt("queuePosition")
    t.availability = max(try m.double("availability") ?? 0, 0)
    t.infoHashV1 = try m.text("infoHashV1")
    t.infoHashV2 = try m.text("infoHashV2")
    t.version = try m.text("version").flatMap(TorrentVersion.init(rawValue:))
    t.downloadLimit = try m.int("downloadLimit")
    t.uploadLimit = try m.int("uploadLimit")
    t.magnetURI = try m.needText("magnetURI")
    t.priority = try m.int("priority").flatMap(TransferPriority.init(rawValue:)) ?? .normal
    t.ratioLimit = try m.double("ratioLimit")
    // An older server doesn't send it; then saving goals from here keeps what it has by not knowing better.
    t.seedTimeLimitMinutes = try m.int("seedTimeLimitMinutes").map { max($0, 0) }
    t.destination = try m.text("destination")
    t.notice = try m.text("notice")
    t.category = try m.text("category")
    t.afterwards = try m.object("afterwards").map(afterwards)
    t.waitReason = try m.object("waitReason").flatMap(waitReason)
    t.check = try m.object("check").flatMap(check)
    t.sending = try m.object("sending").map(sending)
    t.cloudSeeding = try m.object("cloudSeeding").map(cloudSeeding)
    t.isSuperSeeding = try m.flag("isSuperSeeding") ?? false
    t.superSeeds = try m.flag("superSeeds") ?? false
    t.connectedPartialSeeds = max(try m.int("connectedPartialSeeds") ?? 0, 0)
    return t
  }

  /// `JSON.statistics`. What only the settings pages show (port forwarding, blocklists, uTP, holepunching, the route and
  /// reachability) is read too, with the server's own words in it (`serverWide`).
  public static func statistics(_ value: JSONValue) throws -> SessionStatistics {
    let m = try Members(value, at: "statistics")
    var s = SessionStatistics()
    s.downloadRate = max(try m.double("downloadRate") ?? 0, 0)
    s.uploadRate = max(try m.double("uploadRate") ?? 0, 0)
    s.sessionDownloaded = try m.int64("sessionDownloaded") ?? 0
    s.sessionUploaded = try m.int64("sessionUploaded") ?? 0
    s.allTimeDownloaded = try m.int64("allTimeDownloaded") ?? 0
    s.allTimeUploaded = try m.int64("allTimeUploaded") ?? 0
    s.dhtNodes = try m.int("dhtNodes") ?? 0
    s.dhtNodesIPv4 = try m.int("dhtNodesIPv4") ?? 0
    s.dhtNodesIPv6 = try m.int("dhtNodesIPv6") ?? 0
    s.dhtReadOnly = try m.flag("dhtReadOnly") ?? false
    s.listenPort = UInt16(clamping: try m.int("listenPort") ?? 0)
    s.isListening = try m.flag("isListening") ?? false
    s.alternativeSpeedsActive = try m.flag("alternativeSpeedsActive") ?? false
    s.isScheduleActive = try m.flag("isScheduleActive") ?? false
    s.connectedPeers = try m.int("connectedPeers") ?? 0
    s.waiting = try m.object("waiting").flatMap(waitReason)
    s.activePlans = try m.texts("activePlans", limit: 1_000) ?? []
    s.nextPlanChange = try m.date("nextPlanChange")
    // Values that the bridge writes with their own Codable form.
    s.mobileData = try m.member("mobileData").map { try coded(MobileDataUse.self, $0, at: "statistics.mobileData") }
    s.uploadSpeed = try m.member("uploadSpeed").map { try coded(UploadSpeedStatus.self, $0, at: "statistics.uploadSpeed") }
    serverWide(m, into: &s)
    return s
  }

  /// `torrent.details`: `JSON.details`.
  public static func details(_ value: JSONValue) throws -> TorrentDetails {
    let m = try Members(value, at: "details")
    var d = TorrentDetails(described: try snapshot(m.member("snapshot") ?? .null))
    d.files = try (m.list("files", limit: maximumFiles) ?? []).map(file)
    d.peers = try (m.list("peers", limit: maximumPeers) ?? []).compactMap(peer)
    d.trackers = try (m.list("trackers", limit: maximumTrackers) ?? []).map(tracker)
    // A piece map that doesn't add up is left out; the rest of the details still help.
    d.pieces = try? m.object("pieces").flatMap(pieces)
    d.events = try (m.list("events", limit: maximumEvents) ?? []).map(event)
    d.speedHistory = try (m.list("speedHistory", limit: maximumSamples) ?? []).map(sample)
    d.comment = try m.text("comment")
    d.createdBy = try m.text("createdBy")
    d.creationDate = try m.date("creationDate")
    d.pieceLength = try m.int("pieceLength")
    // Its files are on the server: a path there is no file here, so nothing tries to open it.
    d.contentURL = nil
    d.wastedBytes = max(try m.int64("wastedBytes") ?? 0, 0)
    d.hashFailures = max(try m.int("hashFailures") ?? 0, 0)
    d.webSeeds = try (m.list("webSeeds", limit: maximumWebSeeds) ?? []).compactMap(webSeed)
    d.webSeedsAreOff = try m.flag("webSeedsAreOff") ?? false
    return d
  }

  // MARK: Parts

  /// 40 or 64 hexadecimal digits, the IDs the engine makes from info hashes.
  static func isTransferID(_ text: String) -> Bool {
    (text.utf8.count == 40 || text.utf8.count == 64) && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) || (0x41...0x46).contains($0) }
  }

  static func fraction(_ value: Double) -> Double { min(max(value, 0), 1) }

  static func file(_ value: JSONValue) throws -> FileSnapshot {
    let m = try Members(value, at: "files")
    let index = try m.needInt("index")
    guard index >= 0 else { throw m.fail("index") }
    let path = try m.texts("path", limit: 512) ?? []
    var file = FileSnapshot(
      index: index, path: path, length: max(try m.needInt64("length"), 0), progress: fraction(try m.needDouble("progress")),
      priority: try m.int("priority").flatMap(FilePriority.init(rawValue:)) ?? .normal)
    file.check = try m.text("check").flatMap(FileCheck.init(rawValue:))
    return file
  }

  /// A peer, or nil for an address that can't be one.
  static func peer(_ value: JSONValue) throws -> PeerSnapshot? {
    let m = try Members(value, at: "peers")
    guard let address = peerAddress(try m.needText("address")) else { return nil }
    var p = PeerSnapshot(described: address, client: try m.text("client") ?? "", connectedSince: try m.date("connectedSince") ?? Date())
    p.progress = fraction(try m.double("progress") ?? 0)
    p.downloadRate = max(try m.double("downloadRate") ?? 0, 0)
    p.uploadRate = max(try m.double("uploadRate") ?? 0, 0)
    p.downloaded = max(try m.int64("downloaded") ?? 0, 0)
    p.uploaded = max(try m.int64("uploaded") ?? 0, 0)
    p.isEncrypted = try m.flag("isEncrypted") ?? false
    p.isIncoming = try m.flag("isIncoming") ?? false
    p.source = try m.text("source").flatMap(PeerSource.init(rawValue:)) ?? .manual
    p.isSnubbed = try m.flag("isSnubbed") ?? false
    p.isSeed = try m.flag("isSeed") ?? false
    p.isPartialSeed = try m.flag("isPartialSeed") ?? false
    p.transport = try m.flag("isUTP") == true ? .utp : .tcp
    // Who's interested and who chokes travel only as the letters of `flags`, which `PeerSnapshot.flags` makes from them.
    let flags = try m.text("flags") ?? ""
    p.amInterested = flags.contains("D") || flags.contains("d")
    p.isChokingUs = !flags.contains("D")
    p.isInterestedInUs = flags.contains("U") || flags.contains("u")
    p.amChoking = !flags.contains("U")
    return p
  }

  /// "1.2.3.4:5678" or "[2001:db8::1]:5678", as `PeerAddress.description` writes it.
  static func peerAddress(_ text: String) -> PeerAddress? {
    guard text.utf8.count <= 300 else { return nil }
    let host: Substring, port: Substring
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":") else { return nil }
      host = text[text.index(after: text.startIndex)..<close]
      port = text[text.index(close, offsetBy: 2)...]
    } else {
      guard let colon = text.lastIndex(of: ":"), !text[..<colon].contains(":") else { return nil }
      host = text[..<colon]
      port = text[text.index(after: colon)...]
    }
    guard !host.isEmpty, let number = UInt16(port), number > 0 else { return nil }
    return PeerAddress(host: String(host), port: number)
  }

  /// `TrackerStatus` in its Codable form, which the bridge sends as it is.
  static func tracker(_ value: JSONValue) throws -> TrackerStatus {
    let m = try Members(value, at: "trackers")
    var t = TrackerStatus(url: try m.needText("url"), tier: try m.int("tier") ?? 0)
    t.state = try m.text("state").flatMap(TrackerStatus.State.init(rawValue:)) ?? .notContacted
    t.seeders = try m.int("seeders")
    t.leechers = try m.int("leechers")
    t.peersReceived = try m.int("peersReceived") ?? 0
    t.lastAnnounce = try m.date("lastAnnounce")
    t.nextAnnounce = try m.date("nextAnnounce")
    t.responseTime = try m.double("responseTime")
    t.message = try m.text("message")
    t.warning = try m.text("warning")
    t.hasLogin = try m.flag("hasLogin") ?? false
    t.downloaded = try m.int("downloaded")
    t.countedAt = try m.date("countedAt")
    t.families = try (m.list("families", limit: 8) ?? []).map { item in
      let f = try Members(item, at: "trackers.families")
      var family = TrackerStatus.Family(family: try f.text("family").flatMap(AddressFamily.init(rawValue:)))
      family.state = try f.text("state").flatMap(TrackerStatus.State.init(rawValue:)) ?? .notContacted
      family.seeders = try f.int("seeders")
      family.leechers = try f.int("leechers")
      family.peersReceived = try f.int("peersReceived") ?? 0
      family.lastAnnounce = try f.date("lastAnnounce")
      family.nextAnnounce = try f.date("nextAnnounce")
      family.responseTime = try f.double("responseTime")
      family.message = try f.text("message")
      return family
    }
    return t
  }

  /// {pieceCount, pieceLength, verified, have (base64), availability, downloading {"index": fraction}}.
  static func pieces(_ m: Members) throws -> PieceMapSnapshot? {
    let count = try m.needInt("pieceCount"), length = try m.needInt("pieceLength")
    guard count > 0, count <= maximumPieces, length > 0 else { return nil }
    guard let bytes = Data(base64Encoded: try m.needText("have")), let have = Bitfield(bytes: bytes, count: count) else { throw m.fail("have") }
    let availability = try (m.list("availability", limit: count) ?? []).map { item -> UInt16 in
      guard case .integer(let number) = item else { throw m.fail("availability") }
      return UInt16(clamping: number)
    }
    // The map draws one number for each piece, or none.
    guard availability.isEmpty || availability.count == count else { throw m.fail("availability") }
    var downloading: [Int: Double] = [:]
    if let parts = try m.object("downloading") {
      guard parts.members.count <= count else { throw m.fail("downloading") }
      for (key, _) in parts.members {
        guard let piece = Int(key), (0..<count).contains(piece), let progress = try parts.double(key) else { throw m.fail("downloading") }
        downloading[piece] = fraction(progress)
      }
    }
    return PieceMapSnapshot(described: count, length: length, have: have, downloading: downloading, availability: availability)
  }

  static func event(_ value: JSONValue) throws -> ActivityEvent {
    let m = try Members(value, at: "events")
    return ActivityEvent(
      described: try m.needDate("date"), kind: try m.text("kind").flatMap(ActivityEvent.Kind.init(rawValue:)) ?? .info, message: try m.needText("message"))
  }

  static func sample(_ value: JSONValue) throws -> SpeedSample {
    let m = try Members(value, at: "speedHistory")
    return SpeedSample(described: try m.needDate("date"), download: max(try m.needDouble("download"), 0), upload: max(try m.needDouble("upload"), 0))
  }

  /// A web seed, or nil for a kind this version doesn't know.
  static func webSeed(_ value: JSONValue) throws -> WebSeedStatus? {
    let m = try Members(value, at: "webSeeds")
    guard let kind = WebSeedAddress.Kind(rawValue: try m.needText("kind")) else { return nil }
    var s = WebSeedStatus(
      described: try m.needText("url"), kind: kind, origin: try m.text("origin").flatMap(WebSeedOrigin.init(rawValue:)) ?? .torrent,
      isEnabled: try m.flag("isEnabled") ?? true, state: try m.text("state").flatMap(WebSeedStatus.State.init(rawValue:)) ?? .idle)
    s.downloadRate = max(try m.double("downloadRate") ?? 0, 0)
    s.downloaded = max(try m.int64("downloaded") ?? 0, 0)
    s.connections = max(try m.int("connections") ?? 0, 0)
    s.message = try m.text("message")
    s.retryDate = try m.date("retryDate")
    return s
  }

  static func afterwards(_ m: Members) throws -> AfterwardsStatus {
    AfterwardsStatus(
      described: try m.text("step").flatMap(AfterwardsStatus.Step.init(rawValue:)), done: try m.int("done") ?? 0, total: try m.int("total") ?? 0,
      progress: try m.double("progress").map(fraction), isWaiting: try m.flag("isWaiting") ?? false, problems: try m.texts("problems", limit: 100) ?? [],
      results: try m.texts("results", limit: 100) ?? [])
  }

  /// `WaitReason` in its Codable form, with `message` next to it. A kind that this version doesn't know is nil.
  static func waitReason(_ m: Members) throws -> WaitReason? {
    switch try m.needText("kind") {
    case "queue":
      guard let slot = try m.text("slot").flatMap(QueueSlot.init(rawValue:)) else { return nil }
      return .queue(slot, limit: try m.needInt("limit"))
    case "timePlan": return .timePlan(until: try m.date("until"))
    case "heat": return .heat
    case "lowBattery": return .lowBattery
    case "notCharging": return .notCharging
    case "roaming": return .roaming
    case "mobileData": return .mobileData
    case "dataLimit": return .dataLimit(resets: try m.needDate("resets"))
    case "otherNetwork": return .otherNetwork
    case "avoidedNetwork": return .avoidedNetwork
    case "networkNameUnknown": return .networkNameUnknown
    case "inUse": return .inUse
    default: return nil
    }
  }

  static func check(_ m: Members) throws -> CheckStatus? {
    guard let kind = CheckKind(rawValue: try m.needText("kind")) else { return nil }
    return CheckStatus(
      kind: kind, progress: fraction(try m.needDouble("progress")), remaining: try m.double("remaining"), rate: try m.double("rate"),
      isPaused: try m.flag("isPaused") ?? false, isWaiting: try m.flag("isWaiting") ?? false)
  }

  static func sending(_ m: Members) throws -> SendingProgress {
    SendingProgress(
      sentSize: max(try m.needInt64("sentSize"), 0), totalSize: max(try m.needInt64("totalSize"), 0), rate: max(try m.double("rate") ?? 0, 0),
      eta: try m.double("eta"), places: try m.int("places") ?? 1, keepsCopy: try m.flag("keepsCopy") ?? false, waiting: try m.int64("waiting") ?? 0,
      capacity: try m.int64("capacity") ?? 0, bufferSize: try m.int64("bufferSize"), pace: try m.int("pace"),
      problem: try m.text("problem").flatMap(DestinationProblem.init(rawValue:)), retryAt: try m.date("retryAt"))
  }

  static func cloudSeeding(_ m: Members) throws -> CloudSeedingStatus {
    CloudSeedingStatus(
      isOn: try m.flag("isOn") ?? false, canRead: try m.flag("canRead") ?? false, offered: try m.int("offered") ?? 0, pieces: try m.int("pieces") ?? 0,
      fromDevice: try m.int("fromDevice") ?? 0, readThisMonth: try m.int64("readThisMonth") ?? 0, monthlyLimit: try m.int64("monthlyLimit"),
      changedFiles: try m.int("changedFiles") ?? 0, notice: try m.text("notice"))
  }

  /// A value that the bridge writes with the engine's Codable form (`JSON.encode`), read the same way.
  static func coded<T: Decodable>(_ type: T.Type, _ value: JSONValue, at path: String) throws -> T {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    do { return try decoder.decode(type, from: value.serialized) } catch { throw RemoteDecodingError(path: path) }
  }
}
