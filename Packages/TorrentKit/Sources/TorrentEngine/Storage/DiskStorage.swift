#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

public enum StorageError: Error, LocalizedError, Sendable {
  case io(String, path: String)
  case outsideRoot(String)
  case missingData

  static func nameTaken(_ url: URL) -> StorageError {
    .io(String(localized: "An item with that name already exists"), path: url.path)
  }

  public var errorDescription: String? {
    switch self {
    case .io(let why, let path): String(localized: "Couldn’t access “\((path as NSString).lastPathComponent)”: \(why)")
    case .outsideRoot(let path): String(localized: "Refused to use a path outside the download folder: \(path)")
    case .missingData: String(localized: "Downloaded data is missing.")
    }
  }
}

/// Reads and writes a torrent's content on disk.
///
/// Pieces map onto file slices through `StorageLayout`. Padding is never written and reads
/// as zeros. File descriptors are cached in a small LRU so large multi-file torrents don't
/// exhaust the process's descriptor table.
actor DiskStorage {
  let layout: StorageLayout
  /// Its jobs run on the queue of the drive its folder is on (DiskScheduler.swift).
  private(set) var saveDirectory: URL { didSet { executor.follow(saveDirectory) } }
  private(set) var torrentName: String
  private let originalName: String
  let isMultiFile: Bool
  var relativePaths: [[String]]
  private var descriptors: [Int: (fd: Int32, writable: Bool)] = [:]
  private var recentlyUsed: [Int] = []
  private static let maxOpenFiles = 48
  /// Whether something was written since the last `flush`.
  var hasNewData = false
  /// How often written data couldn't be put on the disk, and why it failed last.
  private var syncFailures = 0
  private var syncProblem: StorageError?
  let executor: StorageExecutor
  /// Blocks that wait for their neighbours, and pieces hashed as they arrive (DiskStorage+Writing.swift).
  var writing = PendingWrites()
  /// The ending of files that aren't complete (DiskStorage+Space.swift).
  var endings: PartEndings

  nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

  /// - Parameters:
  ///   - ending: What files have at the end of their names while they aren't complete, such as ".part".
  ///   - scheduler: Which queue each drive has. Tests make their own.
  init(
    info: TorrentInfo, saveDirectory: URL, folder: String? = nil, renames: [Int: [String]] = [:], ending: String? = nil,
    scheduler: DiskScheduler = .shared
  ) {
    layout = StorageLayout(info: info)
    self.saveDirectory = saveDirectory
    originalName = info.name
    torrentName = folder.flatMap(PathSanitizer.component) ?? info.name
    isMultiFile = info.isMultiFile
    relativePaths = info.files.map(\.path)
    for (index, path) in renames where relativePaths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { relativePaths[index] = safe }
    }
    executor = scheduler.executor(for: saveDirectory)
    endings = PartEndings(ending)
  }

  /// The folder (multi-file) or file (single-file) holding the torrent's content.
  var contentURL: URL {
    isMultiFile ? saveDirectory.appending(path: torrentName, directoryHint: .isDirectory) : fileURL(0)
  }

  func fileURL(_ index: Int) -> URL {
    let base = isMultiFile ? saveDirectory.appending(path: torrentName, directoryHint: .isDirectory) : saveDirectory
    return diskPath(index).reduce(base) { $0.appending(path: $1) }
  }

  /// The folder's name, if it was changed.
  var folder: String? { isMultiFile && torrentName != originalName ? torrentName : nil }

  var renames: [Int: [String]] {
    var result: [Int: [String]] = [:]
    for (index, file) in layout.files.enumerated() where relativePaths[index] != file.path {
      result[index] = relativePaths[index]
    }
    return result
  }

  // MARK: Reading and writing

  /// Neighbouring blocks are collected and written together, and pieces are hashed as they arrive (DiskStorage+Writing.swift).
  func write(piece: Int, offset: Int, data: Data) throws {
    try receive(piece: piece, offset: offset, data: data)
  }

  /// Reads bytes of a piece. Returns nil when the data doesn't exist on disk yet.
  func read(piece: Int, offset: Int, length: Int?) throws -> Data? {
    let total = length ?? (layout.pieceSize(piece) - offset)
    var output = Data(count: total)
    var cursor = 0
    for slice in layout.slices(piece: piece, offset: offset, length: total) {
      defer { cursor += slice.length }
      if slice.isPadding { continue }  // already zeros
      guard let fd = try? descriptor(for: slice.fileIndex, writable: false) else { return nil }
      let count = output.withUnsafeMutableBytes { raw in
        pread(fd, raw.baseAddress! + cursor, slice.length, off_t(slice.fileOffset))
      }
      guard count == slice.length else { return nil }
    }
    return output
  }

  /// How much of a piece is read at once while it's checked. That's all the memory a check needs, whatever the size of
  /// the piece, so a piece of 256 MB takes no more than one of 16 KB.
  static let checkChunk = 1 << 20
  /// The most that was read at once to check something.
  private(set) var largestCheckRead = 0

  /// Reads and verifies a piece against the torrent's hashes, a chunk at a time.
  func verify(piece: Int, info: TorrentInfo) -> Bool {
    // A piece that was hashed as it arrived isn't read again.
    if let passed = finishReceived(piece: piece, info: info) { return passed }
    guard var hasher = PieceHasher(info: info, piece: piece) else { return false }
    guard feed(&hasher) else { return false }
    return hasher.finish() == true
  }

  /// The hashes of a piece's 16 KiB blocks as they are on disk, for peers who ask for them (BEP 52). Nil if part of the
  /// piece is missing, if it isn't what the torrent says, or if it isn't part of a v2 file tree.
  func blockHashes(ofPiece piece: Int, info: TorrentInfo) -> [Data]? {
    guard var hasher = PieceHasher(info: info, piece: piece, keepsLeaves: true) else { return nil }
    guard feed(&hasher), hasher.finish() != false, !hasher.leaves.isEmpty else { return nil }
    return hasher.leaves
  }

  /// Hands a piece to a hasher from its first byte to its last, with zeros for padding. False if part of it isn't on disk.
  private func feed(_ hasher: inout PieceHasher) -> Bool {
    let size = hasher.size, chunk = min(Self.checkChunk, size)
    guard chunk > 0 else { return true }
    largestCheckRead = max(largestCheckRead, chunk)
    // One buffer for the whole piece, filled again and again.
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
    defer { buffer.deallocate() }
    var offset = 0
    while offset < size {
      let part = UnsafeMutableRawBufferPointer(rebasing: buffer[..<min(chunk, size - offset)])
      guard read(piece: hasher.piece, offset: offset, into: part) else { return false }
      hasher.update(bytes: UnsafeRawBufferPointer(part))
      offset += part.count
    }
    return true
  }

  /// Reads part of a piece into memory that's there already. Padding reads as zeros. False if part of it isn't on disk.
  private func read(piece: Int, offset: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
    var cursor = 0
    for slice in layout.slices(piece: piece, offset: offset, length: buffer.count) {
      let target = buffer.baseAddress! + cursor
      cursor += slice.length
      if slice.isPadding {
        _ = memset(target, 0, slice.length)
        continue
      }
      guard let fd = try? descriptor(for: slice.fileIndex, writable: false) else { return false }
      var done = 0
      while done < slice.length {
        let count = pread(fd, target + done, slice.length - done, off_t(slice.fileOffset) + off_t(done))
        if count < 0, errno == EINTR { continue }
        // Shorter than it has to be: the rest was never written.
        guard count > 0 else { return false }
        done += count
      }
    }
    return cursor == buffer.count
  }

  /// Checks every piece on disk. `progress` receives the fraction checked.
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield {
    var have = Bitfield(count: layout.pieceCount)
    // Skip pieces whose files don't exist at all; reading them would only fail.
    let missing = Set(layout.files.indices.filter { !layout.files[$0].isPadding && layout.files[$0].length > 0
      && !FileManager.default.fileExists(atPath: fileURL($0).path) })
    var pace = ReportPace()
    for piece in 0..<layout.pieceCount {
      if Task.isCancelled { break }
      let slices = layout.slices(piece: piece)
      if !slices.contains(where: { missing.contains($0.fileIndex) }), verify(piece: piece, info: info) { have[piece] = true }
      if pace.passed(layout.pieceSize(piece)) {
        progress(Double(piece + 1) / Double(max(layout.pieceCount, 1)))
        await Task.yield()
      }
    }
    progress(1)
    return have
  }

  /// Flushes written data to the disk so saved progress never claims data that a power
  /// loss could erase.
  /// - Returns: How often that has failed since the torrent was opened, and why it failed last. Files that were closed in
  ///   the meantime count too. A number that's higher than before means that recent data may not be on the disk.
  func flush() -> SyncResult {
    // What waits in memory goes to the disk first, so that it's synced too.
    writeWaiting()
    guard hasNewData else { return SyncResult(failures: syncFailures, problem: syncProblem) }
    hasNewData = false
    for (index, entry) in descriptors where entry.writable { sync(entry.fd, index) }
    #if canImport(Darwin)
    // `fsync` only hands the data to the drive, which may still keep it in its own memory. This empties that, for every
    // file on the drive at once. Network drives and some others can't do it, and there `fsync` is all there is.
    let folder = open(saveDirectory.path, O_RDONLY | O_CLOEXEC)
    if folder >= 0 {
      if fcntl(folder, F_FULLFSYNC) == -1, errno == EIO { noteSyncFailure(EIO, path: saveDirectory.path) }
      close(folder)
    }
    #endif
    return SyncResult(failures: syncFailures, problem: syncProblem)
  }

  private func sync(_ fd: Int32, _ index: Int) {
    while fsync(fd) == -1 {
      let code = errno
      if code == EINTR { continue }
      return noteSyncFailure(code, path: fileURL(index).path)
    }
    // A disk that was pulled out took its files along. macOS says that `fsync` worked anyway, but knows nothing about the file.
    // A file that's gone from its folder keeps what was written only until it's closed.
    var details = stat()
    if fstat(fd, &details) == -1 || details.st_nlink == 0 { noteSyncFailure(EIO, path: fileURL(index).path) }
  }

  private func noteSyncFailure(_ code: Int32, path: String) {
    syncFailures += 1
    syncProblem = .io(String(cString: strerror(code)), path: path)
  }

  /// Finds pieces that are on disk and valid but missing from `have` (written after the last
  /// progress save before an interruption). Only pieces whose files are long enough are read.
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int] {
    let sizes: [Int64] = layout.files.indices.map { index in
      guard !layout.files[index].isPadding else { return Int64.max }
      return ((try? FileManager.default.attributesOfItem(atPath: fileURL(index).path))?[.size] as? NSNumber)?.int64Value ?? -1
    }
    var recovered: [Int] = []
    let missing = (0..<layout.pieceCount).filter { !have[$0] }
    var pace = ReportPace()
    for (n, piece) in missing.enumerated() {
      if Task.isCancelled { break }
      let present = layout.slices(piece: piece).allSatisfy { slice in
        slice.isPadding || sizes[slice.fileIndex] >= slice.fileOffset + Int64(slice.length)
      }
      if present, verify(piece: piece, info: info) { recovered.append(piece) }
      // Pieces that aren't there take no time.
      if pace.passed(present ? layout.pieceSize(piece) : 0) {
        progress(Double(n + 1) / Double(max(missing.count, 1)))
        await Task.yield()
      }
    }
    progress(1)
    return recovered
  }

  // MARK: File management

  /// Whether any of the torrent's files is there already, from an earlier download or from something else.
  var hasContent: Bool {
    layout.files.indices.contains { !layout.files[$0].isPadding && layout.files[$0].length > 0 && FileManager.default.fileExists(atPath: fileURL($0).path) }
  }

  enum Presence { case complete, incomplete, noFolder }

  /// Whether the files that verified pieces are in are still there, and as long as they have to be. Doesn't read them.
  func presence(of have: Bitfield) -> Presence {
    let fm = FileManager.default
    guard fm.fileExists(atPath: saveDirectory.path) else { return .noFolder }
    for index in layout.files.indices where !layout.files[index].isPadding && layout.files[index].length > 0 {
      guard let range = layout.pieceRange(ofFile: index), let last = range.last(where: { have[$0] }) else { continue }
      let end = min(Int64(last + 1) * Int64(layout.pieceLength) - layout.files[index].offset, layout.files[index].length)
      let size = ((try? fm.attributesOfItem(atPath: fileURL(index).path))?[.size] as? NSNumber)?.int64Value ?? -1
      if size < end { return .incomplete }
    }
    return .complete
  }

  /// Whether at least one piece of the torrent is there.
  func holdsAny(of info: TorrentInfo) -> Bool { hasContent && (0..<layout.pieceCount).contains { verify(piece: $0, info: info) } }

  /// Leaves what has the same name alone and uses another one, like "Name 2".
  func useAnotherName(isFree: @Sendable (URL) -> Bool) {
    closeAll()
    let original = placeURL.lastPathComponent
    let ending = isMultiFile ? "" : (original as NSString).pathExtension
    let base = ending.isEmpty ? original : (original as NSString).deletingPathExtension
    for number in 2...10_000 {
      let name = ending.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ending)"
      let url = saveDirectory.appending(path: name)
      guard !isTaken(url), isFree(url) else { continue }
      if isMultiFile { torrentName = name } else { relativePaths[0] = [name] }
      // What was found under the old name was someone else's.
      endings.isPartial = [:]
      return
    }
  }

  /// Creates empty files for zero-length entries so the folder structure is complete.
  func materializeEmptyFiles(wanted: Set<Int>) {
    for index in layout.files.indices where layout.files[index].length == 0 && !layout.files[index].isPadding {
      guard wanted.contains(index) else { continue }
      if let fd = try? openInside(index, writable: true) { close(fd) }
    }
  }

  func renameFile(_ index: Int, to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    var path = relativePaths[index]
    path[path.count - 1] = safe
    guard path != relativePaths[index] else { return }
    guard !crossesLink(index) else { throw StorageError.outsideRoot(fileURL(index).path) }
    let old = fileURL(index)
    let new = old.deletingLastPathComponent().appending(path: diskName(index, safe))
    // Another file of this torrent can have the name without being on disk yet.
    let wanted = path.joined(separator: "/").lowercased()
    for other in relativePaths.indices where other != index && !layout.files[other].isPadding {
      let taken = relativePaths[other].joined(separator: "/").lowercased()
      if taken == wanted || taken.hasPrefix(wanted + "/") { throw StorageError.nameTaken(new) }
    }
    closeDescriptor(index)
    try relocate(old, to: new)
    // Only now, so that a move that failed changes nothing.
    relativePaths[index] = path
  }

  /// Moves a file or folder if it's there. Never replaces anything, and throws if the name is taken.
  private func relocate(_ old: URL, to new: URL) throws {
    let fm = FileManager.default
    // On most disks "Film" and "film" are the same file, so changing only capital letters isn't a collision.
    let isSameFile = old.path.lowercased() == new.path.lowercased()
    if !isSameFile, fm.fileExists(atPath: new.path) { throw StorageError.nameTaken(new) }
    if fm.fileExists(atPath: old.path) { try fm.moveItem(at: old, to: new) }
  }

  func renameTorrent(to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    let old = contentURL
    guard old.lastPathComponent != safe else { return }
    closeAll()
    try relocate(old, to: saveDirectory.appending(path: isMultiFile ? safe : diskName(0, safe)))
    // Only now, so that a move that failed changes nothing.
    if isMultiFile { torrentName = safe } else { relativePaths[0] = [safe] }
  }

  /// The content was moved to another folder, maybe under another name, while nothing was open (`Relocation`).
  func adopt(_ directory: URL, name: String) {
    closeAll()
    saveDirectory = directory
    guard let safe = PathSanitizer.component(name) else { return }
    if isMultiFile { torrentName = safe } else { relativePaths[0] = [withoutEnding(safe)] }
  }

  /// Deletes the torrent's files (moving them to the Trash when possible). Anything else in its folder stays.
  func deleteData() {
    closeAll(keepingData: false)
    let fm = FileManager.default
    // What's behind a link isn't in the download folder, so it isn't this torrent's to delete.
    let files = layout.files.indices.filter { !layout.files[$0].isPadding && !crossesLink($0) }.map(fileURL)
    if isMultiFile, hasNothingElse { return discard(contentURL) }
    for url in files where fm.fileExists(atPath: url.path) { discard(url) }
    guard isMultiFile else { return }
    // Folders that are empty now, the innermost first.
    let root = contentURL.standardizedFileURL.path
    var folders: Set<String> = []
    for url in files {
      var folder = url.deletingLastPathComponent().standardizedFileURL
      while folder.path.hasPrefix(root), folders.insert(folder.path).inserted { folder = folder.deletingLastPathComponent().standardizedFileURL }
    }
    for folder in folders.sorted(by: { $0.count > $1.count }) {
      guard let rest = try? fm.contentsOfDirectory(atPath: folder), rest.allSatisfy(Self.isByTheSystem) else { continue }
      try? fm.removeItem(atPath: folder)
    }
  }

  private static func isByTheSystem(_ name: String) -> Bool { [".DS_Store", ".localized", ".nomedia"].contains(name) }

  /// Whether the torrent's folder only holds what the torrent put there.
  private var hasNothingElse: Bool {
    let fm = FileManager.default, own = Set(relativePaths.indices.map { diskPath($0).joined(separator: "/") })
    guard let all = try? fm.subpathsOfDirectory(atPath: contentURL.path) else { return false }
    return all.allSatisfy { path in
      if own.contains(path) || Self.isByTheSystem((path as NSString).lastPathComponent) { return true }
      let type = (try? fm.attributesOfItem(atPath: contentURL.appending(path: path).path))?[.type] as? FileAttributeType
      return type == .typeDirectory
    }
  }

  private func discard(_ url: URL) {
    #if os(macOS)
    if (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil { return }
    #endif
    try? FileManager.default.removeItem(at: url)
  }

  func closeAll() { closeAll(keepingData: true) }

  /// - Parameter keepingData: Whether what was written still matters. `flush` can't reach these files afterwards.
  private func closeAll(keepingData: Bool) {
    if keepingData { writeWaiting() } else { dropWaiting() }
    for (index, entry) in descriptors {
      if keepingData, entry.writable { sync(entry.fd, index) }
      close(entry.fd)
    }
    descriptors.removeAll()
    recentlyUsed.removeAll()
  }

  private func closeDescriptor(_ index: Int) {
    if let entry = descriptors.removeValue(forKey: index) {
      // `flush` can't reach it anymore, and its pieces may already count as downloaded.
      if entry.writable { sync(entry.fd, index) }
      close(entry.fd)
    }
    recentlyUsed.removeAll { $0 == index }
  }

  /// The names that lead from the download folder to a file, the file's own last.
  private func steps(to index: Int) -> [String] { (isMultiFile ? [torrentName] : []) + diskPath(index) }

  /// Opens a file by going from folder to folder, starting at the download folder. Each step refuses links, so neither a link
  /// that's there already nor one that's made at the same moment can lead anywhere else.
  private func openInside(_ index: Int, writable: Bool) throws -> Int32 {
    let steps = steps(to: index), path = fileURL(index).path
    func problem(_ code: Int32) -> StorageError {
      code == ELOOP || code == ENOTDIR ? .outsideRoot(path) : .io(String(cString: strerror(code)), path: path)
    }
    #if os(Android)
    // Only passes through, which is also allowed in folders whose contents the app may not list.
    let passing = O_PATH | O_DIRECTORY | O_CLOEXEC
    #else
    let passing = O_RDONLY | O_DIRECTORY | O_CLOEXEC
    #endif
    if writable { try FileManager.default.createDirectory(at: saveDirectory, withIntermediateDirectories: true) }
    // The person chose this folder, so it may be a link itself.
    var folder = open(saveDirectory.path, passing)
    guard folder >= 0 else { throw problem(errno) }
    defer { close(folder) }
    for name in steps.dropLast() {
      if writable, mkdirat(folder, name, 0o755) == -1, errno != EEXIST { throw problem(errno) }
      let next = openat(folder, name, passing | O_NOFOLLOW)
      guard next >= 0 else { throw problem(errno) }
      close(folder)
      folder = next
    }
    let fd = openat(folder, steps[steps.count - 1], (writable ? O_RDWR | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw problem(errno) }
    return fd
  }

  /// Whether one of the folders a file is in is a link, so that the file is really somewhere else.
  func crossesLink(_ index: Int) -> Bool {
    var url = saveDirectory
    for name in steps(to: index).dropLast() {
      url.append(path: name)
      // This looks at a link itself, and not at what it leads to.
      let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
      if type == .typeSymbolicLink { return true }
    }
    return false
  }

  func descriptor(for index: Int, writable: Bool) throws -> Int32 {
    if let entry = descriptors[index], entry.writable || !writable {
      recentlyUsed.removeAll { $0 == index }
      recentlyUsed.append(index)
      return entry.fd
    }
    closeDescriptor(index)
    let url = fileURL(index)
    // Defence in depth: never touch anything outside the save directory.
    let rootPath = saveDirectory.standardizedFileURL.path
    guard url.standardizedFileURL.path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else { throw StorageError.outsideRoot(url.path) }
    let fd = try openInside(index, writable: writable)
    if writable, layout.files[index].isExecutable { fchmod(fd, 0o755) }
    descriptors[index] = (fd, writable)
    recentlyUsed.append(index)
    if recentlyUsed.count > Self.maxOpenFiles, let oldest = recentlyUsed.first {
      closeDescriptor(oldest)
    }
    return fd
  }
}

/// How often a long check says how far it got and lets others in: after a few pieces, or sooner when they're large.
private struct ReportPace {
  private var pieces = 0, bytes = 0

  mutating func passed(_ size: Int) -> Bool {
    pieces += 1
    bytes += size
    guard pieces >= 32 || bytes >= 64 << 20 else { return false }
    pieces = 0
    bytes = 0
    return true
  }
}
