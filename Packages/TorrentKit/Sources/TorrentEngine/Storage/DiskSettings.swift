import Foundation

/// How the space for a download's files is secured before their data arrives.
public enum SpaceReservation: String, Sendable, Codable, CaseIterable {
  /// Files grow as their data arrives.
  case off
  /// The drive sets the space aside at once, without anything being written: `F_PREALLOCATE` on Apple's systems,
  /// `fallocate` on Android. Drives that can't, such as exFAT ones and some of Android's folders, go on without.
  case quick
  /// Zeros are written over all of it before anything is downloaded, which takes as long as writing the files does.
  case full
}

/// How downloads are written to disk: reserving their space, what's kept free on every drive, a folder for unfinished
/// downloads and an ending for files that aren't complete. See DiskStorage+Writing.swift and DiskStorage+Space.swift.
public struct DiskSettings: Sendable, Codable, Hashable {
  public var reservation: SpaceReservation
  /// What stays free on every drive, in bytes. A download only starts where it fits next to it, together with what the
  /// others on the same drive still write, and pauses when less is left. It goes on by itself once there's room again.
  public var reserve: Int64
  /// Where downloads stay until they're finished, when that's another folder than their own. They're moved there then
  /// (`Relocation`), and between drives copied, compared and only then deleted. Nil keeps them in their folder.
  public var unfinishedFolder: String?
  /// What's added to the names of files that aren't complete yet, such as ".part", so that other apps leave them alone.
  /// Nil for nothing. Both only apply to transfers added afterwards.
  public var partEnding: String?

  public static let standardReserve: Int64 = 1 << 30
  public static let standardEnding = ".part"
  /// The most that can be kept free, which is more than any drive needs.
  public static let largestReserve: Int64 = 1 << 40

  public init(reservation: SpaceReservation = .quick, reserve: Int64 = standardReserve, unfinishedFolder: String? = nil, partEnding: String? = nil) {
    self.reservation = reservation
    self.reserve = reserve
    self.unfinishedFolder = unfinishedFolder
    self.partEnding = partEnding
  }

  /// The engine's setting before there were three ways, `preallocateFiles`, which nothing used: on is the quick way.
  public init(preallocating: Bool) {
    self.init(reservation: preallocating ? .quick : .off)
  }

  /// Whatever can't be read keeps its usual value, so that settings of other versions still open.
  public init(from decoder: any Decoder) throws {
    let usual = DiskSettings()
    guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
      self = usual
      return
    }
    reservation = (try? c.decodeIfPresent(SpaceReservation.self, forKey: .reservation)) ?? usual.reservation
    reserve = (try? c.decodeIfPresent(Int64.self, forKey: .reserve)) ?? usual.reserve
    unfinishedFolder = try? c.decodeIfPresent(String.self, forKey: .unfinishedFolder)
    partEnding = try? c.decodeIfPresent(String.self, forKey: .partEnding)
  }

  private enum CodingKeys: String, CodingKey { case reservation, reserve, unfinishedFolder, partEnding }

  /// The same, with values that can be used: a reserve between nothing and a terabyte, a folder that's a path, and an
  /// ending that's safe in a file name.
  public var tidied: DiskSettings {
    var settings = self
    settings.reserve = min(max(reserve, 0), Self.largestReserve)
    let folder = unfinishedFolder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    settings.unfinishedFolder = folder.hasPrefix("/") && !folder.contains("\0") ? folder : nil
    settings.partEnding = Self.cleanEnding(partEnding)
    return settings
  }

  /// An ending that's safe as the end of a file name: a dot, then up to 15 letters, digits, "!", "-", "_" or "~". Nil for
  /// anything else, so that no ending can lead to another folder or hide a file.
  public static func cleanEnding(_ text: String?) -> String? {
    guard let text, text.count >= 2, text.count <= 16, text.hasPrefix(".") else { return nil }
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!-_~")
    return text.dropFirst().allSatisfy { allowed.contains($0) } ? text : nil
  }
}
