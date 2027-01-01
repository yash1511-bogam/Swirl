import Foundation
import Synchronization

/// What happens between the download and the upload of transfers that go to the cloud: whether checked pieces may
/// wait on this device when the upload is slower than the download, how much room they get there, and how fast the
/// uploads may go together.
public struct CloudTransferSettings: Sendable, Codable, Hashable {
  /// Whether checked pieces may wait on this device on their way to the cloud.
  public enum Buffer: String, Sendable, Codable, CaseIterable {
    /// Only memory: the download waits for the upload as soon as the window in memory is full.
    case off
    /// A quarter of what's free next to what's kept free, up to `automaticLimit`, when that's enough to be of use.
    case automatic
    /// `size`, or less when there isn't that much room.
    case size
  }

  public var buffer = Buffer.automatic
  /// How large the buffer of one transfer may be with `.size`, in bytes.
  public var size: Int64 = 2 << 30
  /// How fast the uploads of all transfers to the cloud may go together, in bytes per second. Nil for no limit.
  public var uploadLimit: Int?

  /// The sizes people can choose from.
  public static let sizes: [Int64] = [256 << 20, 512 << 20, 1 << 30, 2 << 30, 5 << 30, 10 << 30, 20 << 30, 50 << 30]
  /// The limits people can choose from for uploads to the cloud, in bytes per second.
  public static let uploadLimits = [128 << 10, 256 << 10, 512 << 10, 1 << 20, 2 << 20, 5 << 20, 10 << 20, 25 << 20, 50 << 20]
  /// The most an automatic buffer takes.
  public static let automaticLimit: Int64 = 4 << 30
  /// Less than this is of no use next to memory, so memory is used alone then.
  public static let smallest: Int64 = 64 << 20

  public init() {}

  public init(buffer: Buffer, size: Int64 = 2 << 30, uploadLimit: Int? = nil) {
    self.buffer = buffer
    self.size = size
    self.uploadLimit = uploadLimit
  }

  /// What a later version wrote and this one doesn't know is left at its standard, so the rest can still be read.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let mode: String? = try? container.decodeIfPresent(String.self, forKey: .buffer)
    buffer = mode.flatMap(Buffer.init(rawValue:)) ?? .automatic
    let size: Int64? = try? container.decodeIfPresent(Int64.self, forKey: .size)
    self.size = size ?? 2 << 30
    uploadLimit = try? container.decodeIfPresent(Int.self, forKey: .uploadLimit)
  }

  /// Within the limits that make sense, whatever another device or an older version saved.
  public var tidied: CloudTransferSettings {
    var copy = self
    copy.size = min(max(size, Self.smallest), 1 << 40)
    copy.uploadLimit = uploadLimit.flatMap { $0 > 0 ? $0 : nil }
    return copy
  }

  /// How large one transfer's buffer can be now. Nil if it has none, and pieces only wait in memory.
  /// - Parameters:
  ///   - available: What's free where the buffer is kept, less what other transfers were promised there. Nil if the
  ///     system doesn't say, which allows no buffer.
  ///   - keepFree: What always stays free on that drive (`DiskSettings.reserve`).
  public func bufferSize(available: Int64?, keepFree: Int64) -> Int64? {
    guard buffer != .off, let available else { return nil }
    let room = available - max(keepFree, 0)
    let wanted: Int64
    switch buffer {
    case .off: return nil
    case .automatic: wanted = min(room / 4, Self.automaticLimit)
    case .size: wanted = min(size, room)
    }
    return wanted >= Self.smallest ? wanted : nil
  }
}

/// Seals the keys of buffers that are kept between launches with the device's own key store, so that what waits on this
/// device can only ever be read on it, and only by Swirl. Without it, a buffer is removed whenever its transfer stops, as
/// large pieces in the encrypted spill always are.
public struct KeySealing: Sendable {
  public var seal: @Sendable (Data) throws -> Data
  public var open: @Sendable (Data) throws -> Data

  public init(seal: @escaping @Sendable (Data) throws -> Data, open: @escaping @Sendable (Data) throws -> Data) {
    self.seal = seal
    self.open = open
  }

  /// The one the app gave. It's the device's, so there's one for the whole process.
  static let shared = Mutex<KeySealing?>(nil)
  static var current: KeySealing? { shared.withLock { $0 } }
}

extension TorrentSession {
  /// Lets buffers of transfers to the cloud be kept between launches, sealed with the device's key store. Call it before
  /// `start`. Nil keeps them only while their transfer runs.
  public nonisolated func setKeySealing(_ sealing: KeySealing?) { KeySealing.shared.withLock { $0 = sealing } }

  /// Applies the cloud's settings while running: the uploads' limit at once, and the buffer the next time a transfer starts.
  func cloudSettingsChanged(from old: CloudTransferSettings, to new: CloudTransferSettings) {
    if old.uploadLimit != new.uploadLimit { cloudUpload.setRate(new.uploadLimit) }
  }
}

/// What stopped a transfer on its way to a destination, which decides what happens next. The engine doesn't know the
/// services, so each destination sorts its own errors (`TorrentDestination.problem(with:)`).
public enum DestinationProblem: String, Sendable, Codable, Hashable, CaseIterable {
  /// It passes by itself: the network, or a service that's down or busy. It's tried again with growing breaks, for days.
  case temporary
  /// The sign-in expired or was withdrawn. It goes on once the connection is renewed.
  case signIn
  /// There's no room left at the destination.
  case full
  /// The connection isn't allowed to save there.
  case rights
  /// What was sent of the unfinished file is gone. The file starts again at once.
  case lost
  /// Waiting won't change anything.
  case permanent

  /// Whether someone has to do something before it can go on.
  public var needsPerson: Bool { self == .signIn || self == .full || self == .rights }

  /// One that a later version knows, and this one doesn't, is taken as one that passes by itself.
  public init(from decoder: any Decoder) throws {
    self = DestinationProblem(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .temporary
  }

  /// What to do about it, in the words people see, for problems that wait for someone.
  public var advice: String? {
    switch self {
    case .signIn: String(localized: "Connect the cloud service again in Cloud Storage. The transfer goes on where it stopped.")
    case .full: String(localized: "Make room in the cloud storage. The transfer goes on where it stopped.")
    case .rights: String(localized: "Allow the cloud connection to save files there. The transfer goes on where it stopped.")
    case .temporary, .lost, .permanent: nil
    }
  }

  /// Sorts an error of a destination: what its sink threw, or what it threw while opening a file.
  static func of(_ error: any Error, at destination: any TorrentDestination, isTemporary: (any Error) -> Bool) -> DestinationProblem {
    if error is UnfinishedFileIsGone { return .lost }
    if let known = destination.problem(with: error) { return known }
    return isTemporary(error) ? .temporary : .permanent
  }
}

extension TorrentDestination {
  /// Nil leaves it to the `isTemporary` the destination was given with.
  public func problem(with error: any Error) -> DestinationProblem? { nil }
}

/// How far a transfer's files got on their way to the cloud, next to how far its download got. The snapshot's own
/// progress and speeds are the download's.
public struct SendingProgress: Sendable, Hashable {
  /// What arrived at every place it goes to, of the wanted files.
  public var sentSize: Int64
  public var totalSize: Int64
  /// What reaches the destinations now, in bytes per second.
  public var rate: Double
  /// How long the upload still takes at this speed, if it moves.
  public var eta: TimeInterval?
  /// How many places the files go to, the files on this device not counted.
  public var places: Int
  /// Whether a copy of the files stays on this device too, and the cloud gets its copy from there.
  public var keepsCopy: Bool
  /// Checked pieces that wait for the upload, in memory and on this device, and how much may wait at most.
  public var waiting: Int64
  public var capacity: Int64
  /// How large its buffer on this device is. Nil without one.
  public var bufferSize: Int64?
  /// Bytes per second the download is held to so that it follows the upload. Nil while it isn't held back.
  public var pace: Int?
  /// What keeps it from going on, if anything, and when it's tried again.
  public var problem: DestinationProblem?
  public var retryAt: Date?

  public var progress: Double { totalSize > 0 ? min(Double(sentSize) / Double(totalSize), 1) : 1 }
  public var isDone: Bool { sentSize >= totalSize }

  public init(
    sentSize: Int64, totalSize: Int64, rate: Double = 0, eta: TimeInterval? = nil, places: Int = 1, keepsCopy: Bool = false, waiting: Int64 = 0,
    capacity: Int64 = 0, bufferSize: Int64? = nil, pace: Int? = nil, problem: DestinationProblem? = nil, retryAt: Date? = nil
  ) {
    self.sentSize = sentSize
    self.totalSize = totalSize
    self.rate = rate
    self.eta = eta
    self.places = places
    self.keepsCopy = keepsCopy
    self.waiting = waiting
    self.capacity = capacity
    self.bufferSize = bufferSize
    self.pace = pace
    self.problem = problem
    self.retryAt = retryAt
  }
}

extension TorrentSession {
  /// The places that get the files next to `destination`, or that get a copy of what's saved here, without repeats and
  /// no more than a group takes.
  static func copies(of options: AddTorrentOptions) -> [String]? {
    var seen = Set(options.destination.map { [$0] } ?? [])
    let copies = options.alsoSendTo.filter { !$0.isEmpty && seen.insert($0).inserted }
    let room = DestinationGroup.most - (options.destination == nil ? 0 : 1)
    return copies.isEmpty ? nil : Array(copies.prefix(room))
  }
}
