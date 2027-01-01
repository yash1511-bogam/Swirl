import Foundation

/// What a torrent is doing right now.
public enum TorrentActivity: String, Sendable, Codable, CaseIterable {
  case checking
  case fetchingMetadata
  case downloading
  case seeding
  case paused
  case stopped
  case queuedForDownload
  case queuedForSeeding
  case error

  public var isActive: Bool {
    switch self {
    case .checking, .fetchingMetadata, .downloading, .seeding: true
    default: false
    }
  }

  public var isQueued: Bool { self == .queuedForDownload || self == .queuedForSeeding }
}

/// How a transfer competes with other transfers for queue slots, bandwidth and peers.
public enum TransferPriority: Int, Sendable, Codable, CaseIterable, Comparable, Identifiable {
  case low = 1
  case normal = 2
  case high = 4
  case highest = 8

  public var id: Int { rawValue }
  /// Relative share of limited bandwidth (8 : 4 : 2 : 1).
  public var weight: Double { Double(rawValue) }
  /// Scales connection and upload-slot limits.
  public var connectionScale: Double {
    switch self {
    case .low: 0.6
    case .normal: 1
    case .high: 1.25
    case .highest: 1.5
    }
  }

  public static func < (lhs: TransferPriority, rhs: TransferPriority) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum PeerSource: String, Sendable, Codable {
  case tracker, dht, pex, lpd, incoming, manual, resume
}

public enum EncryptionMode: String, Sendable, Codable, CaseIterable {
  /// Prefer encrypted connections but accept plaintext peers.
  case prefer
  /// Only encrypted connections.
  case require
  /// Plaintext only.
  case disabled
}

/// A lightweight, frequently refreshed summary used by lists, widgets and the menu bar.
public struct TorrentSnapshot: Sendable, Identifiable, Hashable {
  public var id: TorrentID
  public var name: String
  public var activity: TorrentActivity
  public var hasMetadata: Bool
  /// Progress of the wanted data, 0…1.
  public var progress: Double
  /// Progress of a recheck, when checking.
  public var checkProgress: Double?
  /// Size of the wanted files.
  public var wantedSize: Int64
  /// Size of every file in the torrent.
  public var totalSize: Int64
  public var completedSize: Int64
  public var downloadRate: Double
  public var uploadRate: Double
  public var eta: TimeInterval?
  public var connectedSeeds: Int
  public var connectedPeers: Int
  public var swarmSeeds: Int?
  public var swarmLeechers: Int?
  /// The DHT's estimate of the swarm (BEP 33), for torrents whose trackers don't count it.
  public var swarmEstimate: SwarmEstimate?
  public var uploadedTotal: Int64
  public var downloadedTotal: Int64
  public var ratio: Double
  public var addedDate: Date
  public var completedDate: Date?
  public var savePath: String
  public var errorMessage: String?
  public var isPrivate: Bool
  public var labels: [String]
  public var trackerHosts: [String]
  public var isSequential: Bool
  public var isForceStarted: Bool
  public var queuePosition: Int
  public var availability: Double
  public var infoHashV1: String?
  public var infoHashV2: String?
  public var version: TorrentVersion?
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  public var magnetURI: String
  public var priority: TransferPriority
  /// The upload ratio at which seeding stops, if the transfer has one.
  public var ratioLimit: Double?
  /// The minutes of seeding after which it stops, if the transfer has a goal of its own, so that changing the ratio keeps it.
  public var seedTimeLimitMinutes: Int?

  public var isComplete: Bool { hasMetadata && progress >= 1 }
  /// Where files go instead of this Mac.
  public var destination: String?
  /// Why nothing is moving, when that's expected to pass by itself.
  public var notice: String?
  public var isStalled: Bool { activity == .downloading && downloadRate < 1 && connectedPeers + connectedSeeds == 0 }
  /// The ID of its category in `SessionConfiguration.categories`, if it's in one.
  public var category: String?
  /// What happens now that it's finished, such as unpacking, while that's under way or if something went wrong.
  public var afterwards: AfterwardsStatus?
  /// Why it waits in the queue, when `notice` says that for the queue: see `WaitReason`.
  public var waitReason: WaitReason?
  /// The check of its files that's under way or paused, also a regular one while it seeds: see TorrentController+Checking.swift.
  public var check: CheckStatus?
  /// For files that go to the cloud, how far the upload got next to the download: see CloudTransfers.swift.
  public var sending: SendingProgress?
  /// For files that go to the cloud, what peers are offered of them, from this device and from the cloud: see CloudSeeding.swift.
  public var cloudSeeding: CloudSeedingStatus?
  /// Super seeding (BEP 16) now, and whether it super seeds while it's the only seed here: the person's choice for this
  /// transfer, or else the automatic rule. Peers that said they're upload only but lack something (BEP 21) are counted
  /// apart from seeds, and among `connectedPeers`: see TorrentController+Seeding.swift.
  public var isSuperSeeding = false
  public var superSeeds = false
  public var connectedPartialSeeds = 0
}

public struct FileSnapshot: Sendable, Identifiable, Hashable {
  public var id: Int { index }
  public var index: Int
  public var path: [String]
  public var length: Int64
  public var progress: Double
  public var priority: FilePriority
  /// For a file that arrived at a destination, how sure it is that it arrived whole. Nil on this device, and before.
  public var check: FileCheck?
  public var name: String { path.last ?? "" }

  public init(index: Int, path: [String], length: Int64, progress: Double, priority: FilePriority) {
    self.index = index
    self.path = path
    self.length = length
    self.progress = progress
    self.priority = priority
  }
}

public struct PeerSnapshot: Sendable, Identifiable, Hashable {
  public var id: String { address.description }
  public var address: PeerAddress
  public var client: String
  public var progress: Double
  public var downloadRate: Double
  public var uploadRate: Double
  public var downloaded: Int64
  public var uploaded: Int64
  public var isEncrypted: Bool
  public var isIncoming: Bool
  public var source: PeerSource
  public var isChokingUs: Bool
  public var isInterestedInUs: Bool
  public var amChoking: Bool
  public var amInterested: Bool
  public var isSnubbed: Bool
  public var isSeed: Bool
  public var connectedSince: Date
  /// TCP, uTP, or TCP through a proxy.
  public var transport: PeerChannelKind = .tcp
  /// It said it's upload only and lacks something: it skipped files and has all the others (BEP 21).
  public var isPartialSeed = false

  /// The compact status flags shown in the peers table (similar to other clients).
  public var flags: String {
    var f = ""
    if amInterested && !isChokingUs { f += "D" } else if amInterested { f += "d" }
    if isInterestedInUs && !amChoking { f += "U" } else if isInterestedInUs { f += "u" }
    if isEncrypted { f += "E" }
    if isIncoming { f += "I" }
    if isSnubbed { f += "S" }
    switch source {
    case .dht: f += "H"
    case .pex: f += "X"
    case .lpd: f += "L"
    default: break
    }
    return f
  }
}

public struct PieceMapSnapshot: Sendable, Hashable {
  public var pieceCount: Int
  public var pieceLength: Int
  public var have: Bitfield
  public var downloading: [Int: Double]
  public var availability: [UInt16]
  public var verifiedCount: Int { have.setCount }
}

public struct ActivityEvent: Sendable, Identifiable, Hashable {
  public enum Kind: String, Sendable { case info, warning, error }
  public var id = UUID()
  public var date: Date
  public var kind: Kind
  public var message: String
}

public struct SpeedSample: Sendable, Hashable {
  public var date: Date
  public var download: Double
  public var upload: Double
}

/// The full detail of one torrent, fetched on demand by the inspector.
public struct TorrentDetails: Sendable {
  public var snapshot: TorrentSnapshot
  public var files: [FileSnapshot]
  public var peers: [PeerSnapshot]
  public var trackers: [TrackerStatus]
  public var pieces: PieceMapSnapshot?
  public var events: [ActivityEvent]
  public var speedHistory: [SpeedSample]
  public var comment: String?
  public var createdBy: String?
  public var creationDate: Date?
  public var pieceLength: Int?
  public var contentURL: URL?
  public var wastedBytes: Int64
  public var hashFailures: Int
  /// Its web seeds, with their state: see TorrentController+WebSeeds.swift.
  public var webSeeds: [WebSeedStatus] = []
  /// Whether the person turned web seeds off for this transfer.
  public var webSeedsAreOff = false
}

public struct SessionStatistics: Sendable, Hashable {
  public var downloadRate: Double = 0
  public var uploadRate: Double = 0
  public var sessionDownloaded: Int64 = 0
  public var sessionUploaded: Int64 = 0
  public var allTimeDownloaded: Int64 = 0
  public var allTimeUploaded: Int64 = 0
  public var dhtNodes = 0
  /// The DHT's nodes for IPv4 and for IPv6, which `dhtNodes` adds up.
  public var dhtNodesIPv4 = 0
  public var dhtNodesIPv6 = 0
  /// The DHT only asks now and answers no one (BEP 43): on mobile data, while data is saved, or in battery saving mode.
  public var dhtReadOnly = false
  public var listenPort: UInt16 = 0
  public var isListening = false
  public var alternativeSpeedsActive = false
  /// Whether a time plan with the alternative limits applies now, as the schedule before time plans did.
  public var isScheduleActive = false
  public var connectedPeers = 0
  /// What holds back every transfer now, if anything does: a condition, or a time plan that pauses them all.
  public var waiting: WaitReason?
  /// The time plans that apply now, by their IDs, and when that changes next.
  public var activePlans: [String] = []
  public var nextPlanChange: Date?
  /// The mobile data that Swirl used in this month of the data plan.
  public var mobileData: MobileDataUse?
  /// Whether the router keeps the listening port open, and how.
  public var portMapping = PortMappingStatus()
  /// What the route lets the session do now, and what waits or is off: see TorrentSession+Route.swift.
  public var route = SessionRoute()
  /// What the blocklists and bans do now: see Network/AddressFilter.swift.
  public var blocklist = BlocklistStatus()
  /// Whether uTP can be used now, why not, and whether TCP gives way to it: see UTP/PeerTransports.swift.
  public var utp = UTPStatus()
  /// Whether peers behind closed routers can be met with another peer's help, and why not: see Peer/Holepunch.swift.
  public var holepunch = HolepunchStatus()
  /// What the automatic upload speed does now, or nil while it's off: see TorrentSession+Seeding.swift.
  public var uploadSpeed: UploadSpeedStatus?
  /// Whether others can reach this device, line by line, and the check from outside: see Session/Reachability.swift.
  public var reachability = Reachability()
  public init() {}
}

public enum SessionEvent: Sendable {
  case added(TorrentID)
  case removed(TorrentID)
  case metadataReceived(TorrentID, name: String)
  case completed(TorrentID, name: String)
  case failed(TorrentID, name: String, message: String)
  /// The device is online again.
  case networkRestored
  /// The device went straight to another network, such as from Wi-Fi to mobile data. Connections made over the one before
  /// may be gone without a word, so what's on its way, such as web downloads and uploads, starts again at once.
  case networkMoved
  /// The list of transfers, or how far they are, couldn't be read or saved. Sent once, until saving works again.
  case libraryFailed(message: String)
}

/// The one schedule for the alternative limits from before time plans. `TimePlans.converting(_:isEnabled:)` turns it into
/// plans that apply at the same times.
public struct SpeedSchedule: Sendable, Codable, Hashable {
  /// Minutes after midnight.
  public var start: Int
  public var end: Int
  /// Weekdays (1 = Sunday … 7 = Saturday) when the schedule applies.
  public var days: Set<Int>

  public init(start: Int = 9 * 60, end: Int = 17 * 60, days: Set<Int> = [2, 3, 4, 5, 6]) {
    self.start = start
    self.end = end
    self.days = days
  }

  public func isActive(at date: Date, calendar: Calendar = .current) -> Bool {
    let components = calendar.dateComponents([.weekday, .hour, .minute], from: date)
    guard let weekday = components.weekday, days.contains(weekday) else { return false }
    let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
    return start <= end ? (minute >= start && minute < end) : (minute >= start || minute < end)
  }
}

/// Engine settings. The app owns persistence (UserDefaults) and pushes changes in.
public struct SessionConfiguration: Sendable, Codable, Hashable {
  public var listenPort: UInt16 = 51413
  public var randomizePortOnLaunch = false
  public var downloadDirectory: URL
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  public var alternativeDownloadLimit: Int? = 512 * 1024
  public var alternativeUploadLimit: Int? = 64 * 1024
  public var alternativeSpeedsEnabled = false
  /// Slow transfers, the order of seeds, time plans and conditions: see TorrentSession+Queue.swift.
  public var queue = QueueRules()
  public var maxActiveDownloads = 5
  public var maxActiveSeeds = 10
  public var maxActiveTorrents = 15
  public var maxConnections = 400
  public var maxConnectionsPerTorrent = 80
  public var uploadSlotsPerTorrent = 6
  /// Automatic: more upload slots than `uploadSlotsPerTorrent` while the line has room for them, and back once they don't
  /// make uploads faster. Otherwise that number is the most. See UploadSlots.swift.
  public var uploadSlotsAutomatic = true
  public var encryption: EncryptionMode = .prefer
  public var dhtEnabled = true
  public var pexEnabled = true
  public var lpdEnabled = true
  public var announceToAllTiers = true
  public var defaultRatioLimit: Double?
  public var defaultSeedTimeLimitMinutes: Int?
  public var startTorrentsAutomatically = true
  /// Reserving space, what's kept free, the folder for unfinished downloads and their ending: see DiskSettings.swift.
  public var disk = DiskSettings()
  public var memory = MemorySettings()
  public var categories = CategorySettings()
  /// Opening the listening port on the router: see PortMapping/PortMapper.swift.
  public var portMapping = PortMappingSettings()
  /// How much Swirl tells others about itself: see TorrentController+Identity.swift.
  public var privacy = PrivacySettings()
  /// Regular checks of finished downloads: see TorrentSession+Checking.swift.
  public var checking = CheckSettings()
  /// Blocklists, how often they're loaded, and the rules for clients that only take: see Network/AddressFilter.swift.
  public var blocklists = BlocklistSettings()
  /// Extra trackers for new public transfers, and numbers for transfers that don't run: see Trackers/ExtraTrackers.swift.
  public var trackers = TrackerSettings()
  /// TCP, uTP or both side by side: see UTP/PeerTransports.swift.
  public var transports = PeerTransportSettings()
  /// The buffer between downloading and uploading to the cloud, and the limit for uploads there: see CloudTransfers.swift.
  public var cloud = CloudTransferSettings()
  /// Super seeding by itself, and the upload speed that Swirl finds: see SeedingSettings.swift.
  public var seeding = SeedingSettings()
  /// Seeding from the cloud once a transfer's files arrived there, and the monthly limit for reading: see CloudSeeding.swift.
  public var cloudSeeding = CloudSeedingSettings()

  public init(downloadDirectory: URL) {
    self.downloadDirectory = downloadDirectory
  }

  public var effectiveDownloadLimit: Int? { alternativeSpeedsEnabled ? alternativeDownloadLimit : downloadLimit }
  public var effectiveUploadLimit: Int? { alternativeSpeedsEnabled ? alternativeUploadLimit : uploadLimit }

  /// The setting from before there were three ways to reserve space: on is the quick way.
  public var preallocateFiles: Bool {
    get { disk.reservation != .off }
    set { disk.reservation = DiskSettings(preallocating: newValue).reservation }
  }
}

/// Options when adding a torrent.
public struct AddTorrentOptions: Sendable {
  public var saveDirectory: URL?
  /// Somewhere other than this Mac, which `TorrentSession.setDestinations` knows how to reach. Nothing is
  /// saved here then.
  public var destination: String?
  /// More places for the files. With `destination` they get the same files straight from the download; without it,
  /// a copy of what's saved on this device.
  public var alsoSendTo: [String] = []
  public var startPaused = false
  public var sequential = false
  public var filePriorities: [Int: FilePriority] = [:]
  public var labels: [String] = []
  public var priority: TransferPriority = .normal
  public var skipHashCheck = false
  /// `.automatic` lets the rules of `SessionConfiguration.categories` choose.
  public var category: CategoryChoice = .automatic
  /// Who adds it, which rules can ask about.
  public var source: TransferSource = .person
  /// The person chose its place, so a category doesn't change it.
  public var placeIsChosen = false
  /// Its files may be at its `destination` already: they're read and checked there first, and only what's missing or
  /// different is sent.
  public var usesFilesThere = false
  /// A paired device that doesn't manage this one added it from afar: the trackers of its torrent or link, and the peers its
  /// link names, may only be on the internet (TorrentSession+FromAfar.swift).
  public var keepsToTheInternet = false
  /// Web seeds from where the torrent was found, such as the mirrors a Metalink file lists for its file (BEP 19). Like a
  /// link's own, they may not be in the same network, and a private torrent doesn't take them (TorrentSession+Metalink.swift).
  public var webSeeds: [String] = []
  public init() {}
}
