#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation

/// How much a person's folders take on disk, for the space they have.
public enum FolderSpace {
  /// The bytes that files and folders under `folders` take on their disks: what's allocated, so a file that's only reserved
  /// counts whole. Each file counts once, links aren't followed and other disks mounted inside aren't entered.
  /// - Returns: The bytes, and whether everything was counted before `limit` entries.
  public static func measure(_ folders: [String], limit: Int = 2_000_000) -> (bytes: Int64, isComplete: Bool) {
    var total: Int64 = 0
    var entries = 0
    var seen: Set<[UInt64]> = []
    for folder in folders {
      var root = stat()
      guard lstat(folder, &root) == 0, UInt32(root.st_mode) & 0o170000 == 0o040000 else { continue }
      let device = UInt64(truncatingIfNeeded: root.st_dev)
      // A folder that's inside another one already counted.
      guard seen.insert([device, UInt64(root.st_ino), 1]).inserted else { continue }
      total += Int64(root.st_blocks) * 512
      var pending = [folder]
      while let path = pending.popLast() {
        guard let directory = opendir(path) else { continue }
        defer { closedir(directory) }
        while let entry = readdir(directory) {
          let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
          if name == "." || name == ".." { continue }
          entries += 1
          guard entries <= limit else { return (total, false) }
          let child = path == "/" ? "/" + name : path + "/" + name
          var info = stat()
          guard lstat(child, &info) == 0, UInt64(truncatingIfNeeded: info.st_dev) == device else { continue }
          let kind = UInt32(info.st_mode) & 0o170000
          if kind == 0o040000 {
            guard seen.insert([device, UInt64(info.st_ino), 1]).inserted else { continue }
            pending.append(child)
          } else if Int(info.st_nlink) > 1 {
            guard seen.insert([device, UInt64(info.st_ino), 0]).inserted else { continue }
          }
          total += Int64(info.st_blocks) * 512
        }
      }
    }
    return (total, true)
  }
}

/// Whether a person's space is full: from when it's reached, until a few percent are free again, so that downloads don't
/// start and stop at the edge.
public struct SpaceRule: Sendable, Equatable {
  public enum Change: Sendable, Equatable { case full, free }

  public let limit: Int64
  public private(set) var isFull = false

  public init(limit: Int64) { self.limit = limit }

  /// Below this, it's free again.
  public var freeBelow: Int64 { limit - max(limit / 33, 1 << 30) }

  public mutating func update(used: Int64) -> Change? {
    if !isFull, used >= limit {
      isFull = true
      return .full
    }
    if isFull, used < freeBelow {
      isFull = false
      return .free
    }
    return nil
  }

  /// Whether something new of `size` bytes may still begin: not while it's full, and not if it can't fit.
  public func allows(adding size: Int64?, used: Int64) -> Bool {
    guard !isFull else { return false }
    guard let size else { return used < limit }
    return used + size <= limit
  }
}

/// How often to measure: about fifty times as long as measuring took, between one and fifteen minutes, so that a large
/// library doesn't keep the disk busy.
public func spaceInterval(lastMeasureTook seconds: Double) -> Double { min(max(seconds * 50, 60), 900) }

/// When the engine is told that memory is short: by the service's own limit (cgroup v2's memory.max and memory.current) and
/// by how long processes waited for memory lately (PSI), so that a server with 1 GB gives memory back before the kernel takes it.
/// A level goes down only after half a minute without reason for it.
public struct MemoryPressureRule: Sendable, Equatable {
  public enum Level: String, Sendable, Equatable, Comparable {
    case normal, warning, critical

    var rank: Int { self == .normal ? 0 : self == .warning ? 1 : 2 }
    public static func < (a: Level, b: Level) -> Bool { a.rank < b.rank }
  }

  public private(set) var level = Level.normal
  private var lowerSince: Double?

  public init() {}

  /// The new level when it changes.
  /// - Parameters:
  ///   - used: memory.current, in bytes.
  ///   - limit: memory.max, or nil for none.
  ///   - some: PSI's "some avg10", the share of the last ten seconds in which something waited for memory, in percent.
  ///   - full: PSI's "full avg10", in which everything waited.
  public mutating func update(used: Int?, limit: Int?, some: Double?, full: Double?, now: Double) -> Level? {
    var wanted = Level.normal
    if let used, let limit, limit > 0 {
      let share = Double(used) / Double(limit)
      if share >= 0.95 { wanted = .critical } else if share >= 0.85 { wanted = .warning }
    }
    if let full, full >= 10 { wanted = .critical }
    if let some, some >= 20, wanted < .warning { wanted = .warning }
    if wanted > level {
      level = wanted
      lowerSince = nil
      return wanted
    }
    guard wanted < level else {
      lowerSince = nil
      return nil
    }
    guard let since = lowerSince else {
      lowerSince = now
      return nil
    }
    guard now - since >= 30 else { return nil }
    level = wanted
    lowerSince = nil
    return wanted
  }

  /// "some avg10=1.23 avg60=…" and "full avg10=…", as /proc/pressure/memory and memory.pressure have them.
  public static func averages(_ text: String) -> (some: Double?, full: Double?) {
    var some: Double?, full: Double?
    for line in text.split(separator: "\n") {
      let fields = line.split(separator: " ")
      guard let kind = fields.first, let average = fields.first(where: { $0.hasPrefix("avg10=") }) else { continue }
      let value = Double(average.dropFirst(6)).flatMap { $0.isFinite ? $0 : nil }
      if kind == "some" { some = value } else if kind == "full" { full = value }
    }
    return (some, full)
  }

  /// The service's own folder under /sys/fs/cgroup, from /proc/self/cgroup's line "0::/system.slice/swirl.service".
  public static func cgroupFolder(_ text: String) -> String? {
    for line in text.split(separator: "\n") where line.hasPrefix("0::") {
      let path = line.dropFirst(3)
      guard path.hasPrefix("/"), !path.contains(".."), path.utf8.count < 1024 else { return nil }
      return "/sys/fs/cgroup" + (path == "/" ? "" : path)
    }
    return nil
  }
}
