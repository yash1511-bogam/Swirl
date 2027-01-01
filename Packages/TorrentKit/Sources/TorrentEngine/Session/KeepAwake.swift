import Foundation

/// What keeps a device busy now: what really moves, what's left without moving, and whether torrents are offered to others.
/// One list for every kind of work, which keeping a device awake and "When everything is done" both go by.
public struct WorkState: Sendable, Hashable {
  /// The kinds of work, each from where it's done.
  public enum Kind: String, Sendable, CaseIterable {
    /// Torrents get data.
    case download
    /// Torrents give data to others.
    case upload
    /// Torrents are being checked.
    case check
    /// Video and audio from websites.
    case media
    /// Files on their way to the cloud.
    case cloud
    /// Ordinary downloads from the web.
    case web
    /// Folders kept in step with folders in the cloud.
    case sync
    /// Archives are unpacked, once a transfer or a web download is finished.
    case unpack
    /// Files go to another folder or drive, or get another name.
    case move
    /// Many transfers are changed at once.
    case batch
  }

  /// What really moves now. A device is kept awake for it.
  public var moving: Set<Kind>
  /// What's left to do without moving now: it waits for its turn, has got nothing for a while, or is held back by the
  /// conditions. Nothing is kept awake for it, but "When everything is done" waits for it.
  public var waiting: Set<Kind>
  public var isSeeding: Bool

  public init(moving: Set<Kind> = [], waiting: Set<Kind> = [], isSeeding: Bool = false) {
    self.moving = moving
    self.waiting = waiting
    self.isSeeding = isSeeding
  }

  public var isMoving: Bool { !moving.isEmpty }

  /// Nothing is left to do but seeding: nothing moves, waits for its turn or is held back. Giving to others never ends by
  /// itself, so it doesn't count. "When everything is done" goes by this.
  public var isDone: Bool { moving.subtracting([.upload]).isEmpty && waiting.isEmpty }

  /// Adds a part of the app's work: whether something of it moves now, and whether something of it is left without moving.
  public mutating func add(_ kind: Kind, moving isMoving: Bool, waiting isWaiting: Bool = false) {
    if isMoving { moving.insert(kind) }
    if isWaiting { waiting.insert(kind) }
  }
}

/// Where a device's power comes from now.
public struct PowerState: Sendable, Hashable {
  /// It has a battery at all: its own, or a UPS it's plugged into.
  public var hasBattery: Bool
  /// It runs on that battery now, rather than from the mains.
  public var isOnBattery: Bool
  /// How full its battery is, from 0 to 100, if that's known. On battery, the one it runs on.
  public var batteryLevel: Int?

  public init(hasBattery: Bool, isOnBattery: Bool, batteryLevel: Int?) {
    self.hasBattery = hasBattery
    self.isOnBattery = isOnBattery
    self.batteryLevel = batteryLevel.map { min(max($0, 0), 100) }
  }

  /// From the mains, with no battery to look after.
  public static let mains = PowerState(hasBattery: false, isOnBattery: false, batteryLevel: nil)
}

/// When a device is kept from going to sleep by itself: a Mac, Android's processor, or the screen of an iPhone or iPad,
/// which is all that iOS lets an app keep awake. Saved by its raw value, on every device.
public enum KeepAwake: String, Sendable, CaseIterable {
  /// While something really moves: torrents, video and audio, files on their way to the cloud, web downloads, folders kept
  /// in step, a check, or files that are moved or unpacked. Not while everything only waits or seeds.
  case whileTransferring = "transferring"
  /// Also while torrents are offered to others.
  case alsoWhileSeeding = "seeding"
  case never

  /// On battery, a device is kept awake only while more than this much of it is left, in percent. 0 is down to the end,
  /// 100 is never on battery.
  public static let batteryLevels = [0, 10, 20, 50, 100]
  public static let standardBatteryLevel = 20

  /// Whether the device is to be kept awake now.
  /// - Parameter minimum: How much of the battery has to be left, in percent, while it runs on one.
  public func holds(_ work: WorkState, power: PowerState, batteryLevel minimum: Int) -> Bool {
    let isWanted =
      switch self {
      case .whileTransferring: work.isMoving
      case .alsoWhileSeeding: work.isMoving || work.isSeeding
      case .never: false
      }
    guard isWanted, power.isOnBattery else { return isWanted }
    // Some UPSs don't say how full they are. Then only someone who doesn't mind how far it runs down gets it.
    guard let level = power.batteryLevel else { return minimum <= 0 }
    return level > minimum
  }

  /// The offered level nearest to one that was saved, so that a choice is shown even for a value that came some other way.
  public static func batteryLevel(near level: Int) -> Int {
    batteryLevels.min { abs($0 - level) < abs($1 - level) } ?? standardBatteryLevel
  }
}
