import CryptoKit
import Darwin
import Foundation

/// Where measurements keep what they make: content and libraries that take long to make are kept between runs, everything a
/// run writes is thrown away after it.
public struct Workspace: Sendable {
  public let root: URL

  /// `SWIRL_BENCH_WORK`, or the user's caches. Not the repository: content can be a hundred gigabytes.
  public static func standard() -> Workspace {
    if let path = ProcessInfo.processInfo.environment["SWIRL_BENCH_WORK"], !path.isEmpty { return Workspace(root: URL(filePath: path)) }
    return Workspace(root: URL.cachesDirectory.appending(path: "SwirlBenchmarks", directoryHint: .isDirectory))
  }

  public init(root: URL) { self.root = root.standardizedFileURL }

  /// Content and libraries, by what they're made from.
  public var cache: URL { root.appending(path: "cache", directoryHint: .isDirectory) }
  /// What one run writes.
  public var runs: URL { root.appending(path: "runs", directoryHint: .isDirectory) }

  /// A new, empty folder for one run.
  public func runFolder(_ name: String) throws -> URL {
    let folder = runs.appending(path: "\(name)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// Bytes free on the disk the workspace is on.
  public func freeSpace() -> Int64? {
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    if let important = values?.volumeAvailableCapacityForImportantUsage { return important }
    return values?.volumeAvailableCapacity.map(Int64.init)
  }

  /// Stops early with a clear reason instead of filling the disk halfway through a run.
  public func requireSpace(_ bytes: Int64, for purpose: String) throws {
    guard let free = freeSpace() else { return }
    // Some room is left for everything else on the Mac.
    let needed = bytes + (2 << 30)
    if free < needed {
      throw WorkspaceProblem.noSpace("\(purpose) needs \(Report.format(Double(needed), unit: "B")) on the disk of \(root.path), "
        + "and \(Report.format(Double(free), unit: "B")) are free. Free some space, or point SWIRL_BENCH_WORK at another disk.")
    }
  }

  /// A name for something made from `spec`: the same spec, the same name.
  public static func key<T: Encodable>(_ spec: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = (try? encoder.encode(spec)) ?? Data()
    return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
  }

  /// Copies a file or folder. On APFS that's a clone, which is instant and takes no space until either side changes.
  public static func copy(_ source: URL, to destination: URL) throws {
    let manager = FileManager.default
    if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
    try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    let status = copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE))
    guard status == 0 else { throw WorkspaceProblem.io("copying \(source.lastPathComponent)", errno) }
  }

  /// A file of `length` zeros that takes no room on the disk: reading it costs the system no disk access.
  public static func makeSparseFile(at url: URL, length: Int64) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
    guard descriptor >= 0 else { throw WorkspaceProblem.io("creating \(url.lastPathComponent)", errno) }
    defer { close(descriptor) }
    guard ftruncate(descriptor, off_t(length)) == 0 else { throw WorkspaceProblem.io("sizing \(url.lastPathComponent)", errno) }
  }

  /// Something made in the cache is only used once it's complete: a run that was stopped halfway leaves no marker.
  public static func isComplete(_ folder: URL) -> Bool { FileManager.default.fileExists(atPath: folder.appending(path: ".complete").path) }

  public static func markComplete(_ folder: URL) throws {
    try Data().write(to: folder.appending(path: ".complete"), options: .atomic)
  }

  public static func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

public enum WorkspaceProblem: Error, CustomStringConvertible {
  case noSpace(String)
  case io(String, Int32)

  public var description: String {
    switch self {
    case .noSpace(let why): why
    case .io(let what, let code): "Failed \(what): \(String(cString: strerror(code)))"
    }
  }
}
