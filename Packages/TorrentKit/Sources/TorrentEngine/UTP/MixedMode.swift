import Foundation

/// Keeps TCP from pushing uTP aside.
///
/// uTP gives way as soon as packets start to wait in the router (LEDBAT), and TCP doesn't: on a full line TCP soon carries
/// nearly everything, and the peers on uTP get next to nothing. So while uTP connections upload and wait at their target
/// delay, TCP's uploads are held to the share that its peers would have if every peer counted the same: what the line
/// carries now, divided by the peers each kind uploads to (`BandwidthAllocator`). TCP always keeps a little, the limit only
/// falls by half in a second, and once the line has room it's raised step by step until it's gone.
///
/// The session runs it once a second (TorrentSession+UTP.swift), and `PeerTransports.tcpUpload` applies it to every TCP
/// and proxied peer's uploads, next to the transfer's and the global limits.
struct MixedModeRule: Sendable, Equatable {
  /// One second of uploading, across the session.
  struct Load: Sendable, Equatable {
    /// Bytes a second over TCP (and through a proxy), and over uTP.
    var tcpRate = 0.0
    var utpRate = 0.0
    /// Peers each kind uploads to now.
    var tcpPeers = 0
    var utpPeers = 0
    /// uTP connections with data on the way, and those of them whose packets wait in the router as long as LEDBAT allows.
    var utpSending = 0
    var utpAtTarget = 0

    init(tcpRate: Double = 0, utpRate: Double = 0, tcpPeers: Int = 0, utpPeers: Int = 0, utpSending: Int = 0, utpAtTarget: Int = 0) {
      self.tcpRate = tcpRate
      self.utpRate = utpRate
      self.tcpPeers = tcpPeers
      self.utpPeers = utpPeers
      self.utpSending = utpSending
      self.utpAtTarget = utpAtTarget
    }

    mutating func add(_ other: Load) {
      tcpRate += other.tcpRate
      utpRate += other.utpRate
      tcpPeers += other.tcpPeers
      utpPeers += other.utpPeers
      utpSending += other.utpSending
      utpAtTarget += other.utpAtTarget
    }
  }

  /// Seconds in a row the line has to be full before TCP is held back, and to have room before the limit is raised.
  static let engageAfter = 2
  static let releaseAfter = 3
  /// TCP keeps at least this part of what the line carries, and never less than this many bytes a second.
  static let floorShare = 0.1
  static let floorRate = 8.0 * 1024
  /// The limit grows by this each second the line has room, and goes once it's well above what the line carries.
  static let raise = 1.5

  /// TCP's uploads at most, in bytes a second, or nil for no limit.
  private(set) var limit: Double?
  private var fullFor = 0
  private var roomFor = 0

  init() {}

  /// The limit for the next second.
  mutating func next(_ load: Load) -> Double? {
    // Nothing to share: one kind alone uploads, or none does.
    guard load.tcpPeers > 0, load.utpPeers > 0 else {
      limit = nil
      fullFor = 0
      roomFor = 0
      return nil
    }
    let carried = max(load.tcpRate, 0) + max(load.utpRate, 0)
    let isFull = load.utpSending > 0 && load.utpAtTarget > 0
    if isFull {
      fullFor += 1
      roomFor = 0
    } else {
      roomFor += 1
      fullFor = 0
    }
    if isFull, limit != nil || fullFor >= Self.engageAfter {
      let claims = [
        BandwidthAllocator.Claim(weight: Double(load.tcpPeers), demand: .infinity),
        BandwidthAllocator.Claim(weight: Double(load.utpPeers), demand: .infinity),
      ]
      let share = max(BandwidthAllocator.allocate(limit: carried, claims: claims).first ?? 0, carried * Self.floorShare, Self.floorRate)
      limit = limit.map { max(share, $0 / 2) } ?? share
    } else if let current = limit, roomFor >= Self.releaseAfter {
      let raised = current * Self.raise
      limit = raised > max(carried, Self.floorRate) * 2 ? nil : raised
    }
    return limit
  }
}
