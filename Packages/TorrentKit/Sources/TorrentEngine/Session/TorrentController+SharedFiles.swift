#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// What a transfer asks the others on this device for (BEP 38): the files it still needs.
struct SharedFileQuery: Sendable {
  struct Wanted: Sendable, Hashable {
    var index: Int
    var length: Int64
    /// Its v2 root, which says exactly what's in it.
    var root: Data?
    var name: String
  }

  var asker: TorrentID
  var hashes: [Data]
  var hints: ReuseHints
  var files: [Wanted]
}

/// A complete file of another transfer that one of the asker's files may be.
struct SharedFileSource: Sendable, Hashable {
  /// The asker's file.
  var file: Int
  var url: URL
  var torrent: TorrentID
  var torrentName: String
  /// Whether its v2 root is the same, and not only its name and size in a related torrent.
  var isExact: Bool
}

/// What a transfer keeps about files shared with others.
struct SharedFileState {
  /// Files that were looked for already, each once until it's wanted again.
  var looked: Set<Int> = []
  var task: Task<Void, Never>?
  /// Its own files by v2 root and by name, for others that look, made the first time someone does.
  var byRoot: [Data: [Int]]?
  var byName: [String: [Int]]?
}

/// Files that several torrents have (BEP 38). Before a file is downloaded, the other transfers on this device are asked
/// whether one has it complete and checked: by its v2 root, which only the same file has, or by name and size in a torrent
/// that the hints relate to this one (`similar`, `collections`). It's copied into this transfer's place — on Apple's file
/// system as a clone that takes no space — and then each of its pieces is checked against this torrent's own hashes. Only
/// what passes counts; the rest is downloaded as usual. Nothing is ever taken from outside the places of Swirl's transfers.
extension TorrentController {
  /// The least a file has to have to be looked for by name. Smaller ones download quickly, and names are only a guess.
  static let smallestNamedFile: Int64 = 1 << 20

  /// What this transfer's hints say, inside the info dictionary and outside it.
  var reuseHints: ReuseHints { (info?.hints ?? ReuseHints()).merged(with: trackersFromMetainfo?.hints) }

  var ownHashes: [Data] { [infoHashes.v1, infoHashes.v2].compactMap { $0 } }

  // MARK: Asking

  /// Looks in the other transfers for wanted files that aren't here yet, once for each file. Called when the transfer
  /// starts and its place is known, and when files are wanted again.
  func lookForSharedFiles() {
    guard isRunning, parts.shared.task == nil, let info, let picker, hasPlace, checkProgress == nil, !isLooking, storage is DiskStorage,
      resume.destination == nil, filePriorities.count == info.files.count
    else { return }
    let inProgress = picker.piecesInProgress
    let layout = StorageLayout(info: info)
    var files: [SharedFileQuery.Wanted] = []
    for file in info.files where !file.isPadding && file.length > 0 && filePriorities[file.index] != .skip && !parts.shared.looked.contains(file.index) {
      guard let range = layout.pieceRange(ofFile: file.index), !range.allSatisfy({ picker.have[$0] }) else { continue }
      guard !range.contains(where: { inProgress.contains($0) }), file.piecesRoot != nil || file.length >= Self.smallestNamedFile else { continue }
      parts.shared.looked.insert(file.index)
      files.append(SharedFileQuery.Wanted(index: file.index, length: file.length, root: file.piecesRoot, name: file.name))
    }
    guard !files.isEmpty else { return }
    let query = SharedFileQuery(asker: id, hashes: ownHashes, hints: reuseHints, files: files)
    let find = environment.sharedFiles
    parts.shared.task = Task { [weak self] in
      let sources = await find(query)
      await self?.useSharedFiles(sources, asked: query.files.map { $0.index })
    }
  }

  /// Files that are wanted again are looked for again.
  func sharedFilesWanted(_ indices: some Sequence<Int>) {
    for index in indices where filePriorities.indices.contains(index) && filePriorities[index] != .skip { parts.shared.looked.remove(index) }
    lookForSharedFiles()
  }

  func useSharedFiles(_ sources: [SharedFileSource], asked: [Int]) async {
    for source in sources where isRunning && !Task.isCancelled { await adopt(source) }
    parts.shared.task = nil
    // It stopped meanwhile: what wasn't taken is looked for again, now if it runs again already, or when it starts.
    if Task.isCancelled {
      parts.shared.looked.subtract(asked)
      lookForSharedFiles()
    }
  }

  /// Copies another transfer's file into this one's place, and counts the pieces that pass their check.
  func adopt(_ source: SharedFileSource) async {
    guard let info, info.files.indices.contains(source.file), let disk = storage as? DiskStorage, hasPlace, checkProgress == nil, !isLooking,
      let range = StorageLayout(info: info).pieceRange(ofFile: source.file), let picker
    else { return }
    let file = info.files[source.file], pieces = Array(range)
    // Again, now that it's known where from: nothing of it may be on its way, and a guess by name only goes where nothing of
    // it was checked yet, so that it can't spoil anything.
    let inProgress = picker.piecesInProgress
    guard !pieces.contains(where: { inProgress.contains($0) }), !pieces.allSatisfy({ picker.have[$0] }) else { return }
    if !source.isExact, pieces.contains(where: { picker.have[$0] }) { return }
    // Nobody is asked for its pieces meanwhile.
    self.picker?.held.formUnion(pieces)
    defer { self.picker?.held.subtract(pieces) }
    guard let target = await disk.prepareShared(source.file) else { return }
    let copy = target.deletingLastPathComponent().appending(path: ".swirl-\(UUID().uuidString)")
    let making = Task.detached(priority: .utility) { SharedCopy.make(from: source.url, to: copy, length: file.length) }
    let isMade = await withTaskCancellationHandler { await making.value } onCancel: { making.cancel() }
    guard isMade, isRunning, !Task.isCancelled, (storage as? DiskStorage) === disk, hasPlace, checkProgress == nil else {
      if isMade { unlink(copy.path) }
      return
    }
    guard await disk.adopt(copy, asFile: source.file) else { return }
    // Only what passes this torrent's own check counts.
    var passed = 0
    for piece in pieces where self.picker?.have[piece] == false {
      guard await disk.verify(piece: piece, info: info), isRunning, self.picker?.have[piece] == false else { continue }
      self.picker?.setHave(piece, true)
      passed += 1
      guard offers(piece) else { continue }
      for peer in peers.values {
        peer.send(.have(piece))
        peer.wire.heardPieces = true
      }
    }
    guard passed > 0 else { return }
    recomputeWanted()
    resumeDirty = true
    log(.info, String(localized: "Took “\(file.name)” from “\(source.torrentName)” instead of downloading it"))
    for peer in peers.values { updateInterest(peer) }
    if picker.isFinished == false, self.picker?.isFinished == true, stream == nil { finished() }
    environment.stateChanged()
  }

  // MARK: Answering

  /// Files of this transfer that another one could use: complete and checked, on this device, under their final name inside
  /// this transfer's own place, and the same by v2 root, or by name and size in a related torrent.
  func sharedFileSources(for query: SharedFileQuery) async -> [SharedFileSource] {
    guard query.asker != id, let info, let picker, let disk = storage as? DiskStorage, resume.destination == nil, hasPlace, checkProgress == nil,
      !isLooking, errorMessage == nil
    else { return [] }
    if parts.shared.byRoot == nil || parts.shared.byName == nil {
      var byRoot: [Data: [Int]] = [:], byName: [String: [Int]] = [:]
      for file in info.files where !file.isPadding && file.length > 0 {
        if let root = file.piecesRoot { byRoot[root, default: []].append(file.index) }
        byName[file.name, default: []].append(file.index)
      }
      parts.shared.byRoot = byRoot
      parts.shared.byName = byName
    }
    let isRelated = reuseHints.relates(ownHashes, to: query.hints, query.hashes)
    let layout = StorageLayout(info: info)
    var found: [SharedFileSource] = []
    for wanted in query.files {
      var candidates = (wanted.root.flatMap { parts.shared.byRoot?[$0] } ?? []).map { (index: $0, isExact: true) }
      if isRelated, wanted.length >= Self.smallestNamedFile {
        candidates += (parts.shared.byName?[wanted.name] ?? []).map { (index: $0, isExact: false) }
      }
      for candidate in candidates where info.files[candidate.index].length == wanted.length {
        guard let range = layout.pieceRange(ofFile: candidate.index), range.allSatisfy({ picker.have[$0] }) else { continue }
        guard let url = await disk.sharedURL(candidate.index) else { continue }
        found.append(SharedFileSource(file: wanted.index, url: url, torrent: id, torrentName: resume.name, isExact: candidate.isExact))
        break
      }
    }
    return found
  }
}

/// Copies a file to a new name in the folder where it's needed, before it takes the place of what's there.
enum SharedCopy {
  /// What has to stay free on a drive besides a copy.
  static let spare: Int64 = 64 << 20
  static let chunk = 1 << 20

  /// A clone that takes no space where the file system makes one (APFS), and otherwise a copy, if the drive has room. Links
  /// aren't followed. The copy is on the disk before it's used. False if it couldn't be made, and then nothing is left.
  static func make(from source: URL, to target: URL, length: Int64) -> Bool {
    #if canImport(Darwin)
    if clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 {
      guard isFile(target, length: length), sync(target) else {
        unlink(target.path)
        return false
      }
      return true
    }
    #endif
    if let space = DriveSpace.of(target.deletingLastPathComponent()), space.free < length + spare { return false }
    let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard input >= 0 else { return false }
    defer { close(input) }
    var details = stat()
    guard fstat(input, &details) == 0, details.st_mode & 0o170000 == 0o100000, Int64(details.st_size) == length else { return false }
    let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard output >= 0 else { return false }
    var isDone = false
    defer {
      close(output)
      if !isDone { unlink(target.path) }
    }
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
    defer { buffer.deallocate() }
    var offset: Int64 = 0
    while offset < length {
      // The transfer stopped: what was copied goes.
      if Task.isCancelled { return false }
      let count = pread(input, buffer, Int(min(Int64(chunk), length - offset)), off_t(offset))
      guard count > 0 else { return false }
      var written = 0
      while written < count {
        let step = pwrite(output, buffer + written, count - written, off_t(offset) + off_t(written))
        guard step > 0 else { return false }
        written += step
      }
      offset += Int64(count)
    }
    guard fullSync(output) else { return false }
    isDone = true
    return true
  }

  static func isFile(_ url: URL, length: Int64) -> Bool {
    var details = stat()
    return lstat(url.path, &details) == 0 && details.st_mode & 0o170000 == 0o100000 && Int64(details.st_size) == length
  }

  static func sync(_ url: URL) -> Bool {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return fullSync(fd)
  }

  /// Puts a file on the disk itself, not only in the drive's own memory, where the system can.
  static func fullSync(_ fd: Int32) -> Bool {
    #if os(Android) || os(Linux)
    return fsync(fd) == 0
    #else
    return fcntl(fd, F_FULLFSYNC) != -1 || fsync(fd) == 0
    #endif
  }
}

extension DiskStorage {
  /// Where a complete file of this transfer is, for another transfer to copy: under its final name inside this transfer's
  /// place, with no link on the way, and a plain file of its size. Nil otherwise.
  func sharedURL(_ index: Int) -> URL? {
    guard layout.files.indices.contains(index), !layout.files[index].isPadding, !isPartial(index), !crossesLink(index) else { return nil }
    let url = fileURL(index)
    return SharedCopy.isFile(url, length: layout.files[index].length) ? url : nil
  }

  /// Makes a file ready to be replaced by a copy (`adopt`): it's there, with its folders, inside the transfer's place.
  func prepareShared(_ index: Int) -> URL? {
    guard layout.files.indices.contains(index), !layout.files[index].isPadding, !crossesLink(index),
      (try? descriptor(for: index, writable: true)) != nil
    else { return nil }
    return fileURL(index)
  }

  /// Puts a copy that was made in the file's folder in its place, in one step. Nothing this storage has open refers to the
  /// old file afterwards. False if it couldn't, and then the copy is gone.
  func adopt(_ copy: URL, asFile index: Int) -> Bool {
    closeAll()
    let target = fileURL(index)
    guard !crossesLink(index), rename(copy.path, target.path) == 0 else {
      unlink(copy.path)
      return false
    }
    VerifiedCopy.syncFolder(target.deletingLastPathComponent())
    return true
  }
}
