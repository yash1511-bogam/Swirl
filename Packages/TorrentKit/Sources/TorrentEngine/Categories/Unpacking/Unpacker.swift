#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// How much an archive may unpack to, and for how long. Archives come from strangers, and some are made to fill a
/// disk or to never end.
public struct UnpackLimits: Sendable, Hashable {
  /// At most this much, and never more than leaves `reserve` free on the disk.
  public var maximumBytes: Int64 = 256 << 30
  public var maximumFiles = 20_000
  /// What comes out may be at most this many times what was read, once more than `allowance` came out.
  public var maximumRatio: Int64 = 200
  public var allowance: Int64 = 64 << 20
  public var timeLimit: Duration = .seconds(6 * 3600)
  public var reserve: Int64 = 1 << 30
  /// Folders inside folders.
  public var maximumDepth = 32

  public init() {}
}

/// What one archive became.
public struct UnpackResult: Sendable, Hashable, Codable {
  /// The folder that has what came out of it.
  public var folder: String
  public var files: Int
  public var bytes: Int64
  /// What wasn't unpacked, by `LeftOut`'s names.
  public var leftOut: [String: Int]
}

/// The kinds of archive Swirl unpacks.
public enum ArchiveFormat: String, Sendable, Hashable, Codable {
  case zip, tar, tarGzip, gzip, tarXZ, xz
}

/// What a file is, for unpacking.
public enum ArchiveKind: Sendable, Hashable {
  case archive(ArchiveFormat)
  /// An archive Swirl can't read, and why, in the words that follow "Swirl can't unpack …".
  case unsupported(String)
  /// Not an archive, or a later part of one that's split, which comes with its first part.
  case notAnArchive
}

/// Unpacks ZIP, tar, gzip and xz archives with what Swirl has written itself, the same on every system. Nothing that's
/// unpacked can be a link or lead outside of its folder, nothing is ever made executable, and nothing replaces a file.
/// What comes out of an archive is only kept once all of it was checked.
public enum Unpacker {
  public static func kind(of name: String) -> ArchiveKind {
    let lower = name.lowercased()
    func ends(_ endings: String...) -> Bool { endings.contains { lower.hasSuffix($0) } }
    if ends(".tar.gz", ".tgz") { return .archive(.tarGzip) }
    if ends(".tar.xz", ".txz") { return .archive(.tarXZ) }
    if ends(".zip") { return .archive(.zip) }
    if ends(".tar") { return .archive(.tar) }
    if ends(".gz") { return .archive(.gzip) }
    if ends(".xz") { return .archive(.xz) }
    if ends(".rar") {
      // A set has one name for all its parts, and is said once: "Film.part01.rar".
      if let range = lower.range(of: #"\.part0*([0-9]+)\.rar$"#, options: .regularExpression) {
        let number = lower[range].drop { !$0.isNumber }.prefix { $0.isNumber }
        return Int(number) == 1 ? .unsupported(UnpackError.rar) : .notAnArchive
      }
      return .unsupported(UnpackError.rar)
    }
    if ends(".7z", ".7z.001") { return .unsupported(UnpackError.sevenZip) }
    if ends(".bz2", ".tbz", ".tbz2", ".zst", ".tzst", ".lz", ".lzma", ".z") { return .unsupported(UnpackError.otherKind) }
    if ends(".zip.001") { return .unsupported(UnpackError.split) }
    return .notAnArchive
  }

  /// Unpacks one archive into a new folder in `parent`, named like `name` or with a number if that's taken.
  /// - Parameters:
  ///   - work: Where it's unpacked first. It's removed if anything goes wrong, so it has to be a place of its own that
  ///     isn't there yet. Whoever calls this notes it, to remove what an interruption left.
  ///   - progress: How much of the archive was read, from 0 to 1.
  public static func unpack(
    _ archive: URL, as format: ArchiveFormat, into parent: URL, named name: String, work: URL, limits: UnpackLimits = UnpackLimits(),
    progress: @escaping @Sendable (Double) -> Void = { _ in }
  ) throws -> UnpackResult {
    let title = archive.lastPathComponent
    func problem(_ error: any Error) -> any Error {
      switch error {
      case ArchiveProblem.damaged: UnpackError.damaged(title)
      case ArchiveProblem.unsupported(let kind): UnpackError.unsupported(title, kind: kind)
      case ArchiveProblem.suspicious: UnpackError.suspicious(title)
      case ArchiveProblem.tooManyFiles: UnpackError.tooManyFiles(title)
      case ArchiveProblem.limit(let error): error
      case is UnpackError, is CancellationError: error
      default: UnpackError.cantWrite(title, reason: error.localizedDescription)
      }
    }
    let fd = open(archive.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw UnpackError.cantWrite(title, reason: String(cString: strerror(errno))) }
    defer { close(fd) }
    var details = stat()
    guard fstat(fd, &details) == 0, Int(details.st_mode) & 0o170000 == 0o100000 else { throw UnpackError.damaged(title) }
    let size = Int64(details.st_size)
    do {
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      // Never into something that's there: that would mix what's new with what isn't.
      guard !FileManager.default.fileExists(atPath: work.path) else { throw UnpackError.cantWrite(title, reason: String(cString: strerror(EEXIST))) }
      try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
    } catch {
      throw problem(error)
    }
    do {
      let free = freeSpace(at: parent).map { max($0 - limits.reserve, 0) } ?? limits.maximumBytes
      let writer = try UnpackWriter(name: title, root: work, limits: limits, budget: min(limits.maximumBytes, free))
      var reported = -1
      let note: (Int64) -> Void = { read in
        let percent = size > 0 ? Int(read * 100 / size) : 100
        if percent != reported {
          reported = percent
          progress(Double(min(percent, 100)) / 100)
        }
      }
      try decode(fd: fd, size: size, format: format, writer: writer, note: note)
      writer.finish()
      progress(1)
      let final = try place(work, in: parent, named: name)
      return UnpackResult(
        folder: final.path, files: writer.files, bytes: writer.written,
        leftOut: Dictionary(uniqueKeysWithValues: writer.leftOut.map { ($0.key.rawValue, $0.value) }))
    } catch {
      try? FileManager.default.removeItem(at: work)
      throw problem(error)
    }
  }

  private static func decode(fd: Int32, size: Int64, format: ArchiveFormat, writer: UnpackWriter, note: @escaping (Int64) -> Void) throws {
    switch format {
    case .zip: return try unzip(fd: fd, size: size, writer: writer, note: note)
    default: break
    }
    let reader = ByteReader(fd: fd, offset: 0, length: size)
    writer.consumed = { reader.consumed }
    var start = try reader.bytes(min(6, Int(size)))
    reader.giveBack(start)
    if start.count < 6 { start += [UInt8](repeating: 0, count: 6 - start.count) }
    switch format {
    case .gzip, .tarGzip: guard Array(start[0..<2]) == Gzip.magic else { throw ArchiveProblem.damaged }
    case .xz, .tarXZ: guard start == XZ.magic else { throw ArchiveProblem.damaged }
    case .tar, .zip: break
    }
    let pass: (UnsafeRawBufferPointer) throws -> Void
    var parser: TarParser?
    switch format {
    case .tar, .tarGzip, .tarXZ:
      let tar = TarParser(sink: writer)
      parser = tar
      pass = { part in
        try writer.decoded(part.count)
        try tar.feed(part)
        note(reader.consumed)
      }
    default:
      // One file, named like the archive without its ending. The name inside a gzip header is a stranger's.
      guard try writer.beginFile(writer.singleName, size: nil) else { throw ArchiveProblem.damaged }
      pass = { part in
        try writer.write(part)
        note(reader.consumed)
      }
    }
    switch format {
    case .tar:
      let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: ByteReader.bufferSize, alignment: 16)
      defer { buffer.deallocate() }
      while true {
        let count = try reader.read(into: buffer)
        if count == 0 { break }
        try pass(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
      }
    case .gzip, .tarGzip: try Gzip.decode(reader, output: pass)
    case .xz, .tarXZ: try XZ.decode(reader, output: pass)
    case .zip: break
    }
    if let parser {
      try parser.finish()
    } else {
      try writer.endFile()
    }
  }

  private static func unzip(fd: Int32, size: Int64, writer: UnpackWriter, note: @escaping (Int64) -> Void) throws {
    let head = try Zip.read(fd, at: 0, count: Int(min(size, 4)))
    guard head == Zip.magic || head == Zip.emptyMagic else {
      // A first part of a split archive starts like this.
      if head == [0x50, 0x4B, 0x07, 0x08] { throw ArchiveProblem.unsupported(UnpackError.split) }
      throw ArchiveProblem.damaged
    }
    let (entries, directory) = try Zip.entries(fd: fd, size: size, maximumEntries: writer.limits.maximumFiles)
    let starts = entries.map(\.localOffset).sorted()
    var done: Int64 = 0
    var current: ByteReader?
    writer.consumed = { done + (current?.consumed ?? 0) }
    var encrypted = 0
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: ByteReader.bufferSize, alignment: 16)
    defer { buffer.deallocate() }
    for entry in entries {
      if entry.isDirectory {
        try writer.directory(entry.name)
        continue
      }
      if entry.isLink {
        writer.leaveOut(.link)
        continue
      }
      guard !entry.isEncrypted, entry.method == 0 || entry.method == 8 else {
        if entry.isEncrypted { encrypted += 1 }
        writer.leaveOut(.unreadable)
        continue
      }
      let start = try Zip.dataStart(fd: fd, of: entry)
      // Its data has to end before the next entry starts.
      let boundary = starts.first { $0 > entry.localOffset } ?? directory
      guard start >= entry.localOffset + 30, start + entry.compressedSize <= boundary else { throw ArchiveProblem.suspicious }
      guard try writer.beginFile(entry.name, size: entry.size) else { continue }
      let reader = ByteReader(fd: fd, offset: start, length: entry.compressedSize)
      current = reader
      var crc = CRC32()
      var produced: Int64 = 0
      let take: (UnsafeRawBufferPointer) throws -> Void = { part in
        crc.update(part)
        produced += Int64(part.count)
        // An entry that holds more than it says is lying.
        guard produced <= entry.size else { throw ArchiveProblem.damaged }
        try writer.write(part)
        note(done + reader.consumed)
      }
      if entry.method == 0 {
        guard entry.compressedSize == entry.size else { throw ArchiveProblem.damaged }
        while true {
          let count = try reader.read(into: buffer)
          if count == 0 { break }
          try take(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
        }
      } else {
        try Inflater(reader: reader, output: take).run()
      }
      guard produced == entry.size, crc.value == entry.crc else { throw ArchiveProblem.damaged }
      try writer.endFile()
      done += entry.compressedSize
      current = nil
    }
    if writer.files == 0, encrypted > 0 { throw ArchiveProblem.unsupported(UnpackError.password) }
  }

  /// Moves what was unpacked to its own name, which nothing has yet.
  private static func place(_ work: URL, in parent: URL, named name: String) throws -> URL {
    let wanted = PathSanitizer.component(name) ?? String(localized: "Unpacked")
    for _ in 0..<5 {
      guard let free = NamePattern.freeName(wanted, isFile: false, isTaken: { FileManager.default.fileExists(atPath: parent.appending(path: $0).path) })
      else { break }
      let target = parent.appending(path: free, directoryHint: .isDirectory)
      // Fails instead of replacing what something else put there meanwhile.
      do {
        try FileManager.default.moveItem(at: work, to: target)
        return target
      } catch where FileManager.default.fileExists(atPath: target.path) {
        continue
      }
    }
    throw UnpackError.cantWrite(name, reason: String(cString: strerror(EEXIST)))
  }

  /// What's free on the disk for this folder.
  static func freeSpace(at folder: URL) -> Int64? {
    #if canImport(Darwin)
    if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0 {
      return free
    }
    #endif
    return ((try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? NSNumber)?.int64Value
  }
}

/// Writes what comes out of an archive into its folder, and keeps to the limits. Every file is opened by going from
/// folder to folder below the one it's unpacked into, and every step refuses links, so nothing can be written elsewhere.
final class UnpackWriter: EntrySink {
  let name: String
  let limits: UnpackLimits
  /// How much may be written at most.
  let budget: Int64
  /// How much of the archive was read so far, for comparing it with what came out.
  var consumed: () -> Int64 = { 0 }
  private let root: Int32
  private let deadline: ContinuousClock.Instant
  private(set) var written: Int64 = 0
  private(set) var files = 0
  private(set) var leftOut: [LeftOut: Int] = [:]
  private var entries = 0
  private var current: Int32 = -1
  private var writes = 0
  private var decodedBytes: Int64 = 0
  private var passes = 0

  init(name: String, root: URL, limits: UnpackLimits, budget: Int64) throws {
    self.name = name
    self.limits = limits
    self.budget = budget
    deadline = .now + limits.timeLimit
    #if os(Android)
    let passing = O_PATH | O_DIRECTORY | O_CLOEXEC
    #else
    let passing = O_RDONLY | O_DIRECTORY | O_CLOEXEC
    #endif
    self.root = open(root.path, passing | O_NOFOLLOW)
    guard self.root >= 0 else { throw UnpackError.cantWrite(name, reason: String(cString: strerror(errno))) }
  }

  deinit {
    if current >= 0 { close(current) }
    close(root)
  }

  /// "Film" for "Film.mkv.gz", for archives that hold one file.
  var singleName: String {
    let base = (name as NSString).deletingPathExtension
    return base.isEmpty || base == name ? String(localized: "Unpacked") : base
  }

  func finish() {
    if current >= 0 { close(current) }
    current = -1
  }

  func beginFile(_ path: String, size: Int64?) throws -> Bool {
    try countEntry()
    guard let parts = Self.parts(of: path, maximumDepth: limits.maximumDepth) else {
      leaveOut(.outside)
      return false
    }
    if let size, size > budget - written { throw ArchiveProblem.limit(.tooLarge(name)) }
    guard let folder = try openFolders(parts.dropLast()) else { return false }
    defer { close(folder) }
    let wanted = parts[parts.count - 1]
    // Two entries with the same name both come out: the second gets a number.
    var candidate = wanted
    for _ in 0..<100 {
      let fd = openat(folder, candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
      if fd >= 0 {
        current = fd
        files += 1
        return true
      }
      guard errno == EEXIST else { throw ArchiveProblem.limit(.cantWrite(name, reason: String(cString: strerror(errno)))) }
      guard let free = NamePattern.freeName(wanted, isFile: true, isTaken: { Self.exists($0, in: folder) }) else { break }
      candidate = free
    }
    leaveOut(.unreadable)
    return false
  }

  func write(_ bytes: UnsafeRawBufferPointer) throws {
    guard current >= 0, !bytes.isEmpty else { return }
    let after = written + Int64(bytes.count)
    guard after <= budget else { throw ArchiveProblem.limit(.tooLarge(name)) }
    let (allowed, overflow) = consumed().multipliedReportingOverflow(by: limits.maximumRatio)
    guard after <= max(overflow ? .max : allowed, limits.allowance) else { throw ArchiveProblem.suspicious }
    writes += 1
    if writes % 16 == 0 { try checkTime() }
    var done = 0
    while done < bytes.count {
      let count = writeBytes(current, bytes.baseAddress! + done, bytes.count - done)
      if count < 0 {
        if errno == EINTR { continue }
        if errno == ENOSPC { throw ArchiveProblem.limit(.tooLarge(name)) }
        throw ArchiveProblem.limit(.cantWrite(name, reason: String(cString: strerror(errno))))
      }
      done += count
    }
    written = after
  }

  func endFile() throws {
    guard current >= 0 else { return }
    let fd = current
    current = -1
    guard close(fd) == 0 else { throw ArchiveProblem.limit(.cantWrite(name, reason: String(cString: strerror(errno)))) }
  }

  /// What a decoder made of a tar archive so far. What's never written, such as what an entry that's left out holds, keeps
  /// to the same limits as what is, so that an archive of nothing but that can't keep Swirl busy for hours.
  func decoded(_ count: Int) throws {
    decodedBytes += Int64(count)
    let (allowed, overflow) = consumed().multipliedReportingOverflow(by: limits.maximumRatio)
    guard decodedBytes <= max(overflow ? .max : allowed, limits.allowance) else { throw ArchiveProblem.suspicious }
    passes += 1
    if passes % 16 == 0 { try checkTime() }
  }

  func directory(_ path: String) throws {
    try countEntry()
    guard let parts = Self.parts(of: path, maximumDepth: limits.maximumDepth) else { return leaveOut(.outside) }
    if let folder = try openFolders(parts[...]) { close(folder) }
  }

  func leaveOut(_ reason: LeftOut) { leftOut[reason, default: 0] += 1 }

  private func countEntry() throws {
    entries += 1
    guard entries <= limits.maximumFiles else { throw ArchiveProblem.tooManyFiles }
    try checkTime()
  }

  private func checkTime() throws {
    try Task.checkCancellation()
    guard ContinuousClock.now < deadline else { throw ArchiveProblem.limit(.tooSlow(name)) }
  }

  /// Opens or makes the folders, one inside the other. Nil if one of them is a file, and then the entry is left out.
  private func openFolders(_ names: ArraySlice<String>) throws -> Int32? {
    #if os(Android)
    let passing = O_PATH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    #else
    let passing = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    #endif
    var folder = openat(root, ".", passing)
    guard folder >= 0 else { throw ArchiveProblem.limit(.cantWrite(name, reason: String(cString: strerror(errno)))) }
    for step in names {
      if mkdirat(folder, step, 0o755) == -1, errno != EEXIST {
        let code = errno
        close(folder)
        throw ArchiveProblem.limit(.cantWrite(name, reason: String(cString: strerror(code))))
      }
      let next = openat(folder, step, passing)
      close(folder)
      guard next >= 0 else {
        // A file or a link has that name.
        leaveOut(.unreadable)
        return nil
      }
      folder = next
    }
    return folder
  }

  private static func exists(_ name: String, in folder: Int32) -> Bool {
    var details = stat()
    return fstatat(folder, name, &details, AT_SYMLINK_NOFOLLOW) == 0
  }

  /// The parts of a path from an archive, made safe. Nil for a path that leads outside, which isn't unpacked.
  static func parts(of path: String, maximumDepth: Int) -> [String]? {
    let text = path.replacingOccurrences(of: "\\", with: "/")
    if text.hasPrefix("/") { return nil }
    // "C:" at the start is a drive on Windows.
    if text.count >= 2, text[text.index(after: text.startIndex)] == ":", text.first?.isLetter == true { return nil }
    let raw = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
    guard !raw.contains("..") else { return nil }
    let safe = raw.compactMap(PathSanitizer.component)
    guard !safe.isEmpty, safe.count <= maximumDepth else { return nil }
    return safe
  }
}

/// The system's `write`, which the writer's own method of that name would hide.
private func writeBytes(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { write(fd, bytes, count) }
