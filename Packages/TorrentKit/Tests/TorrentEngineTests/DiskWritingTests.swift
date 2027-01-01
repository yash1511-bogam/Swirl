import Foundation
import Testing
@testable import TorrentEngine

/// Writing to disk: neighbours written together, pieces hashed as they arrive, a queue per drive, full, read-only and
/// pulled-out drives, power lost in the middle, reserved space, endings of unfinished files and the safe move.
@Suite("Disk writing and space", .timeLimit(.minutes(2)))
struct DiskWritingTests {
  /// A torrent's content, of bytes that differ everywhere, so that a block written in the wrong place can't pass.
  struct Content {
    let info: TorrentInfo
    let bytes: Data
    let pieceLength: Int

    init(lengths: [Int], pieceLength: Int, names: [String]? = nil) throws {
      let total = lengths.reduce(0, +)
      var bytes = Data(capacity: total)
      var seed: UInt32 = 0x9E37_79B9
      for _ in 0..<total {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        bytes.append(UInt8(truncatingIfNeeded: seed >> 24))
      }
      self.bytes = bytes
      self.pieceLength = pieceLength
      var hashes = Data()
      for start in stride(from: 0, to: total, by: pieceLength) { hashes += Hashing.sha1(bytes[start..<min(start + pieceLength, total)]) }
      let names = names ?? lengths.indices.map { "file\($0).bin" }
      let raw: BencodeValue
      if lengths.count == 1 {
        raw = ["name": .string(names[0]), "piece length": .int(pieceLength), "length": .int(lengths[0]), "pieces": .bytes(hashes)]
      } else {
        let files = zip(names, lengths).map { name, length -> BencodeValue in ["length": .int(length), "path": [.string(name)]] }
        raw = ["name": "Folder", "piece length": .int(pieceLength), "pieces": .bytes(hashes), "files": .list(files)]
      }
      info = try TorrentInfo.parse(rawInfo: Bencode.encode(raw))
    }

    func block(_ piece: Int, _ offset: Int) -> Data {
      let start = piece * pieceLength + offset
      return bytes.subdata(in: start..<min(start + Merkle.blockSize, piece * pieceLength + info.pieceSize(piece)))
    }

    func offsets(_ piece: Int) -> [Int] { Array(stride(from: 0, to: info.pieceSize(piece), by: Merkle.blockSize)) }
  }

  actor Flag {
    var isSet = false
    func set() { isSet = true }
  }

  static func folder(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "SwirlDisk-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  /// Writes a piece's blocks, maybe from its end to its start, and maybe with one of them changed.
  static func write(_ content: Content, piece: Int, to storage: DiskStorage, reversed: Bool = false, changing: Int? = nil) async throws {
    let offsets = content.offsets(piece)
    for offset in reversed ? Array(offsets.reversed()) : offsets {
      var block = content.block(piece, offset)
      if offset == changing { block[block.startIndex] ^= 0xFF }
      try await storage.write(piece: piece, offset: offset, data: block)
    }
  }

  static func account(_ budget: MemoryBudget) -> TransferMemory {
    budget.open("transfer", guaranteed: 0)
    return TransferMemory(budget: budget, owner: "transfer")
  }

  // MARK: Writing together, hashing as it arrives

  @Test func neighboursAreWrittenTogether() async throws {
    let folder = Self.folder("together")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [2 << 20], pieceLength: 1 << 20)
    let budget = MemoryBudget(limit: 64 << 20)
    let storage = DiskStorage(info: content.info, saveDirectory: folder)
    await storage.prepareWriting(info: content.info, memory: Self.account(budget))

    try await Self.write(content, piece: 0, to: storage)
    // The whole piece at once, when its last block came, and nothing is counted any more.
    #expect(await storage.writeStatistics.writes == 1)
    #expect(budget.reserved(by: "transfer") == 0)

    // Half of the next one waits in memory, counted as writes.
    for offset in content.offsets(1).prefix(32) { try await storage.write(piece: 1, offset: offset, data: content.block(1, offset)) }
    #expect(await storage.writeStatistics.writes == 1)
    #expect(budget.usage.byUse[.writes] == 32 * Merkle.blockSize)
    // Before progress is recorded, what waits goes to the disk.
    #expect(await storage.flush().failures == 0)
    #expect(await storage.writeStatistics.writes == 2)
    #expect(budget.reserved(by: "transfer") == 0)
    for offset in content.offsets(1).dropFirst(32) { try await storage.write(piece: 1, offset: offset, data: content.block(1, offset)) }

    #expect(await storage.verify(piece: 0, info: content.info))
    #expect(await storage.verify(piece: 1, info: content.info))
    // Neither had to be read again.
    let statistics = await storage.writeStatistics
    #expect(statistics.checkedInMemory == 2)
    #expect(statistics.readBack == 0)
    await storage.closeAll()
    #expect(try Data(contentsOf: folder.appending(path: "file0.bin")) == content.bytes)

    // Without an account in the memory budget, every block goes at once.
    let other = Self.folder("one-by-one")
    defer { try? FileManager.default.removeItem(at: other) }
    let plain = DiskStorage(info: content.info, saveDirectory: other)
    try await Self.write(content, piece: 0, to: plain)
    #expect(await plain.writeStatistics.writes == content.offsets(0).count)
    #expect(await plain.verify(piece: 0, info: content.info))
    await plain.closeAll()
  }

  @Test func blocksOutOfOrderAreReadBackAndWrongOnesFail() async throws {
    let folder = Self.folder("order")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [3 << 20], pieceLength: 1 << 20)
    let storage = DiskStorage(info: content.info, saveDirectory: folder)
    // Hashing, but no room to keep anything: whatever comes before its turn is written at once.
    await storage.prepareWriting(info: content.info, memory: nil)

    try await Self.write(content, piece: 0, to: storage, reversed: true)
    #expect(await storage.verify(piece: 0, info: content.info))
    #expect(await storage.writeStatistics.readBack == 1)

    // In order it's hashed as it comes, also without room.
    try await Self.write(content, piece: 1, to: storage)
    #expect(await storage.verify(piece: 1, info: content.info))
    #expect(await storage.writeStatistics.checkedInMemory == 1)

    // A changed block fails, whichever way it was checked.
    try await Self.write(content, piece: 2, to: storage, changing: 5 * Merkle.blockSize)
    #expect(await !storage.verify(piece: 2, info: content.info))
    try await Self.write(content, piece: 2, to: storage, reversed: true, changing: 7 * Merkle.blockSize)
    #expect(await !storage.verify(piece: 2, info: content.info))
    // And the right one passes once it came again.
    try await Self.write(content, piece: 2, to: storage)
    #expect(await storage.verify(piece: 2, info: content.info))
    await storage.closeAll()
  }

  // MARK: What can go wrong

  @Test func powerLossLosesNothingThatWasRecorded() async throws {
    let folder = Self.folder("power")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [96 << 10], pieceLength: 32 << 10)
    let budget = MemoryBudget(limit: 64 << 20)
    var storage: DiskStorage? = DiskStorage(info: content.info, saveDirectory: folder)
    await storage?.prepareWriting(info: content.info, memory: Self.account(budget))
    try await Self.write(content, piece: 0, to: storage!)
    #expect(await storage!.verify(piece: 0, info: content.info))
    // Recorded: it's on the disk.
    #expect(await storage!.flush().failures == 0)
    // Checked and written, but neither synced nor recorded.
    try await Self.write(content, piece: 1, to: storage!)
    #expect(await storage!.verify(piece: 1, info: content.info))
    // Half of the last one waits in memory when the power goes.
    try await storage!.write(piece: 2, offset: 0, data: content.block(2, 0))
    #expect(await storage!.writeStatistics.waiting == Merkle.blockSize)
    storage = nil

    let after = DiskStorage(info: content.info, saveDirectory: folder)
    var recorded = Bitfield(count: content.info.pieceCount)
    recorded[0] = true
    #expect(await after.verify(piece: 0, info: content.info))
    // What reached the disk after the record is found again, and the half piece isn't taken for anything.
    let recovered = await after.recoverMissing(info: content.info, have: recorded) { _ in }
    #expect(recovered == [1])
    await after.closeAll()
  }

  @Test func aFullDriveLosesNothingThatWasRecorded() async throws {
    let folder = Self.folder("full")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [64 << 10], pieceLength: 32 << 10)
    let storage = DiskStorage(info: content.info, saveDirectory: folder)
    await storage.prepareWriting(info: content.info, memory: Self.account(MemoryBudget(limit: 64 << 20)))
    try await Self.write(content, piece: 0, to: storage)
    #expect(await storage.verify(piece: 0, info: content.info))
    #expect(await storage.flush().failures == 0)

    await storage.simulate(DiskFaults(fullAfter: 0))
    do {
      try await Self.write(content, piece: 1, to: storage)
      Issue.record("A full drive took everything")
    } catch let failure as DiskWriteFailure {
      #expect(failure.isFull)
      // Only what waited of the piece that couldn't be written is gone, and it's asked for again.
      #expect(failure.lost == [1])
    }
    #expect(await storage.writeStatistics.waiting == 0)
    #expect(await storage.flush().failures == 0)
    #expect(await storage.verify(piece: 0, info: content.info))

    // Once there's room again, the piece comes again from its start.
    await storage.simulate(DiskFaults())
    try await Self.write(content, piece: 1, to: storage)
    #expect(await storage.verify(piece: 1, info: content.info))
    await storage.closeAll()
  }

  @Test func aReadOnlyDriveLosesNothingThatWasRecorded() async throws {
    let folder = Self.folder("read-only")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [64 << 10], pieceLength: 32 << 10)
    let storage = DiskStorage(info: content.info, saveDirectory: folder)
    try await Self.write(content, piece: 0, to: storage)
    #expect(await storage.verify(piece: 0, info: content.info))
    #expect(await storage.flush().failures == 0)

    await storage.simulate(DiskFaults(isReadOnly: true))
    do {
      try await Self.write(content, piece: 1, to: storage)
      Issue.record("A read-only drive took a block")
    } catch let failure as DiskWriteFailure {
      #expect(!failure.isFull)
      #expect(failure.underlying is StorageError)
      #expect(failure.lost == [1])
    }
    #expect(await storage.verify(piece: 0, info: content.info))
    await storage.closeAll()
  }

  @Test func aDriveThatIsPulledOutIsNoticed() async throws {
    let folder = Self.folder("pulled")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [64 << 10], pieceLength: 32 << 10)
    let storage = DiskStorage(info: content.info, saveDirectory: folder)
    try await Self.write(content, piece: 0, to: storage)
    #expect(await storage.verify(piece: 0, info: content.info))
    #expect(await storage.flush().failures == 0)

    // The drive went, with the file that was open.
    try FileManager.default.removeItem(at: folder)
    try await Self.write(content, piece: 1, to: storage)
    // What was written since can't be on any disk, so it doesn't count.
    #expect(await storage.flush().failures > 0)
    var have = Bitfield(count: content.info.pieceCount)
    have[0] = true
    #expect(await storage.presence(of: have) == .noFolder)
    await storage.closeAll()
  }

  // MARK: One queue per drive

  @Test func aSlowDriveOnlyHoldsUpItself() async throws {
    let root = Self.folder("drives")
    defer { try? FileManager.default.removeItem(at: root) }
    let slowFolder = root.appending(path: "slow", directoryHint: .isDirectory), fastFolder = root.appending(path: "fast", directoryHint: .isDirectory)
    // Two folders on the same disk, taken for two drives.
    let scheduler = DiskScheduler(identify: { $0.path.contains("/slow") ? 1 : 2 }, spins: { _ in false })
    let content = try Content(lengths: [64 << 10], pieceLength: 32 << 10)
    let slow = DiskStorage(info: content.info, saveDirectory: slowFolder, scheduler: scheduler)
    let fast = DiskStorage(info: content.info, saveDirectory: fastFolder, scheduler: scheduler)
    #expect(await slow.drive == 1)
    #expect(await fast.drive == 2)

    // The slow drive is stuck until the gate opens.
    let gate = DispatchSemaphore(value: 0)
    scheduler.drive(for: slowFolder).queue.async { gate.wait() }
    let slowWrote = Flag()
    let writing = Task {
      try await Self.write(content, piece: 0, to: slow)
      await slowWrote.set()
    }
    try await Self.write(content, piece: 0, to: fast)
    #expect(await fast.verify(piece: 0, info: content.info))
    #expect(await !slowWrote.isSet)
    gate.signal()
    try await writing.value
    #expect(await slow.verify(piece: 0, info: content.info))
    await slow.closeAll()
    await fast.closeAll()
  }

  // MARK: Endings and room

  @Test func unfinishedFilesHaveTheirEndingUntilTheyAreComplete() async throws {
    let folder = Self.folder("endings")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [32 << 10, 32 << 10], pieceLength: 32 << 10, names: ["a.bin", "b.bin"])
    let storage = DiskStorage(info: content.info, saveDirectory: folder, ending: ".part")
    let a = folder.appending(path: "Folder/a.bin"), b = folder.appending(path: "Folder/b.bin")
    let fm = FileManager.default
    try await Self.write(content, piece: 0, to: storage)
    #expect(await storage.verify(piece: 0, info: content.info))
    #expect(fm.fileExists(atPath: a.path + ".part") && !fm.fileExists(atPath: a.path))
    var have = Bitfield(count: 2)
    have[0] = true
    await storage.removeEndings(complete: have.bytes)
    #expect(fm.fileExists(atPath: a.path) && !fm.fileExists(atPath: a.path + ".part"))
    #expect(await storage.fileURL(1).lastPathComponent == "b.bin.part")
    #expect(await storage.placeURL.lastPathComponent == "Folder")

    // Something else has the second one's name: its ending stays, and nothing is replaced.
    try Data("someone else's".utf8).write(to: b)
    try await Self.write(content, piece: 1, to: storage)
    #expect(await storage.verify(piece: 1, info: content.info))
    have[1] = true
    await storage.removeEndings(complete: have.bytes)
    #expect(try Data(contentsOf: b) == Data("someone else's".utf8))
    #expect(fm.fileExists(atPath: b.path + ".part"))
    await storage.closeAll()

    // After a restart, the files are found under the names they have.
    let again = DiskStorage(info: content.info, saveDirectory: folder, ending: ".part")
    #expect(await again.fileURL(0).lastPathComponent == "a.bin")
    #expect(await again.fileURL(1).lastPathComponent == "b.bin.part")
    #expect(await again.verify(piece: 0, info: content.info))
    #expect(await again.verify(piece: 1, info: content.info))
    await again.closeAll()

    // A single file: its place is its name without the ending.
    let single = try Content(lengths: [32 << 10], pieceLength: 32 << 10, names: ["film.mkv"])
    let one = DiskStorage(info: single.info, saveDirectory: folder.appending(path: "single"), ending: ".part")
    #expect(await one.contentURL.lastPathComponent == "film.mkv.part")
    #expect(await one.placeURL.lastPathComponent == "film.mkv")
  }

  @Test func spaceIsReservedQuicklyOrFully() async throws {
    let folder = Self.folder("reserve")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [4 << 20], pieceLength: 1 << 20)

    let quick = DiskStorage(info: content.info, saveDirectory: folder.appending(path: "quick"))
    let step = try await quick.reserveQuickly([0])
    // Some drives can't, and then files grow as they download.
    #expect(step == .done || step == .unsupported)
    if step == .done { #expect(await quick.spaceEstimate(wanted: [0])?.need == 0) }
    await quick.closeAll()

    let full = DiskStorage(info: content.info, saveDirectory: folder.appending(path: "full"))
    var parts = 0
    while true {
      guard case .more = try await full.reserveFully([0], budget: 1 << 20) else { break }
      parts += 1
    }
    #expect(parts == 4)
    #expect(await full.spaceEstimate(wanted: [0])?.need == 0)
    let file = folder.appending(path: "full/file0.bin")
    #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue == 4 << 20)
    // Data goes over the zeros as usual.
    try await Self.write(content, piece: 2, to: full)
    #expect(await full.verify(piece: 2, info: content.info))
    await full.closeAll()
  }

  @Test func whatIsMissingOnTheDriveIsCounted() async throws {
    let folder = Self.folder("estimate")
    defer { try? FileManager.default.removeItem(at: folder) }
    let content = try Content(lengths: [1 << 20, 1 << 20], pieceLength: 256 << 10)
    let scheduler = DiskScheduler(measure: { _ in DriveSpace(free: 10 << 20, total: 100 << 20, name: "Stick", isReadOnly: false) })
    let storage = DiskStorage(info: content.info, saveDirectory: folder, scheduler: scheduler)
    let before = try #require(await storage.spaceEstimate(wanted: [0, 1]))
    #expect(before.need == 2 << 20)
    #expect(before.free == 10 << 20 && before.driveName == "Stick")
    // A file that's left out takes nothing.
    #expect(await storage.spaceEstimate(wanted: [1])?.need == 1 << 20)
    try await Self.write(content, piece: 0, to: storage)
    _ = await storage.flush()
    let after = try #require(await storage.spaceEstimate(wanted: [0, 1]))
    #expect(after.need <= (2 << 20) - (256 << 10))
    await storage.closeAll()
  }

  // MARK: The safe move

  /// An album with a larger file in a folder and a link, as torrents have them.
  static func album(in root: URL) throws -> (folder: URL, small: Data, large: Data) {
    let folder = root.appending(path: "from/Album", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder.appending(path: "Disc 2"), withIntermediateDirectories: true)
    let small = try Content(lengths: [200 << 10], pieceLength: 64 << 10).bytes
    let large = try Content(lengths: [(3 << 20) + 17], pieceLength: 1 << 20).bytes
    try small.write(to: folder.appending(path: "cover.jpg"))
    try large.write(to: folder.appending(path: "Disc 2/track.flac"))
    try FileManager.default.createSymbolicLink(atPath: folder.appending(path: "front.jpg").path, withDestinationPath: "cover.jpg")
    try FileManager.default.createDirectory(at: root.appending(path: "to"), withIntermediateDirectories: true)
    return (folder, small, large)
  }

  @Test func aCopyIsComparedWithItsOriginal() throws {
    let root = Self.folder("copy")
    defer { try? FileManager.default.removeItem(at: root) }
    let album = try Self.album(in: root)
    let target = root.appending(path: "to/Album", directoryHint: .isDirectory)
    try VerifiedCopy.copy(album.folder, to: target)
    #expect(try Data(contentsOf: target.appending(path: "cover.jpg")) == album.small)
    #expect(try Data(contentsOf: target.appending(path: "Disc 2/track.flac")) == album.large)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.appending(path: "front.jpg").path) == "cover.jpg")
    // Nothing that's there is replaced.
    #expect(throws: (any Error).self) { try VerifiedCopy.copy(album.folder, to: target) }
  }

  @Test func aMoveThatStopsInTheMiddleLeavesTheOriginal() throws {
    let root = Self.folder("stopped")
    defer { try? FileManager.default.removeItem(at: root) }
    let album = try Self.album(in: root)
    let move = Relocation(
      id: TorrentID(rawValue: "abc"), from: album.folder.deletingLastPathComponent(), name: "Album", to: root.appending(path: "to"), newName: "Album")
    // The app ends in the middle of the larger file.
    #expect(throws: CancellationError.self) {
      try VerifiedCopy.copy(move.source, to: move.workURL) { stage in
        if case .writing("track.flac", let done) = stage, done > 0 { throw CancellationError() }
      }
    }
    #expect(Relocation.exists(move.workURL))
    // At the next start, what was copied goes, and the original is as it was.
    #expect(move.recover(isRecorded: false) == .notMoved)
    #expect(!Relocation.exists(move.workURL) && !Relocation.exists(move.target))
    #expect(try Data(contentsOf: album.folder.appending(path: "Disc 2/track.flac")) == album.large)
  }

  @Test func aCopyThatIsntTheSameIsRefused() throws {
    let root = Self.folder("different")
    defer { try? FileManager.default.removeItem(at: root) }
    let album = try Self.album(in: root)
    let target = root.appending(path: "to/Album", directoryHint: .isDirectory)
    do {
      try VerifiedCopy.copy(album.folder, to: target) { stage in
        guard case .checking("cover.jpg") = stage else { return }
        // The drive gives back something else than it was given.
        let handle = try FileHandle(forWritingTo: target.appending(path: "cover.jpg"))
        try handle.seek(toOffset: 10)
        try handle.write(contentsOf: Data([album.small[10] ^ 0xFF]))
        try handle.close()
      }
      Issue.record("A copy that differs was taken")
    } catch is VerifiedCopy.Mismatch {}
    #expect(try Data(contentsOf: album.folder.appending(path: "cover.jpg")) == album.small)
  }

  // MARK: Settings

  @Test func settingsOfOtherVersionsOpen() throws {
    #expect(try JSONDecoder().decode(DiskSettings.self, from: Data("{}".utf8)) == DiskSettings())
    let damaged = try JSONDecoder().decode(
      DiskSettings.self, from: Data(#"{"reservation":"sideways","reserve":"lots","partEnding":"/../x","unfinishedFolder":7}"#.utf8))
    #expect(damaged.reservation == .quick && damaged.reserve == DiskSettings.standardReserve && damaged.unfinishedFolder == nil)
    #expect(damaged.tidied.partEnding == nil)
    #expect(DiskSettings.cleanEnding(".part") == ".part")
    for bad in ["part", ".", "./x", ".a/b", ".pa\0rt", ".a-much-too-long-one", ".pärt", ""] { #expect(DiskSettings.cleanEnding(bad) == nil) }
    #expect(DiskSettings(reserve: -5).tidied.reserve == 0)
    #expect(DiskSettings(unfinishedFolder: "relative/folder").tidied.unfinishedFolder == nil)
    // The setting from before three ways.
    var configuration = SessionConfiguration(downloadDirectory: URL(filePath: "/tmp"))
    configuration.preallocateFiles = false
    #expect(configuration.disk.reservation == .off)
    configuration.preallocateFiles = true
    #expect(configuration.disk.reservation == .quick)
  }

  @Test func unfinishedDownloadsWaitInTheirOwnFolder() throws {
    let root = Self.folder("unfinished")
    defer { try? FileManager.default.removeItem(at: root) }
    let downloads = root.appending(path: "Downloads", directoryHint: .isDirectory), unfinished = root.appending(path: "Unfinished", directoryHint: .isDirectory)
    var configuration = SessionConfiguration(downloadDirectory: downloads)
    configuration.disk.unfinishedFolder = unfinished.path
    var resume = ResumeState(name: "Film", savePath: downloads.path)
    TorrentSession.useUnfinishedFolder(&resume, configuration: configuration)
    #expect(resume.savePath == unfinished.path)
    #expect(resume.category?.finalFolder == downloads.path)

    // Something of its name in its own folder may be an earlier download of it, which is then found there.
    try FileManager.default.createDirectory(at: downloads.appending(path: "Film"), withIntermediateDirectories: true)
    var again = ResumeState(name: "Film", savePath: downloads.path)
    TorrentSession.useUnfinishedFolder(&again, configuration: configuration)
    #expect(again.savePath == downloads.path && again.category == nil)

    // What goes to the cloud isn't saved here at all.
    var cloud = ResumeState(name: "Other", savePath: downloads.path)
    cloud.destination = "account/folder"
    TorrentSession.useUnfinishedFolder(&cloud, configuration: configuration)
    #expect(cloud.savePath == downloads.path && cloud.category == nil)
  }
}
