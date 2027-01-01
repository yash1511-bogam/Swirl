import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Checking a torrent's files (D2): several pieces at once or one after the other with the same result, going on after a
/// restart from where it was, after a crash only the files that changed, buffers within the memory budget, slower on
/// battery and when hot, and saved checks that survive damage.
@Suite("Checking files", .serialized)
struct CheckingTests {
  /// Three files of an album in a folder of their own, with a torrent made of them.
  struct Album {
    static let names = ["a.bin", "b.bin", "c.bin"]
    let root: URL
    let info: TorrentInfo
    let storage: DiskStorage

    init(format: TorrentCreator.Format = .v1, pieceLength: Int = 64 << 10, sizes: [Int] = [300 << 10, (1 << 20) + 123, 70 << 10]) throws {
      root = FileManager.default.temporaryDirectory.appending(path: "SwirlChecks-\(UUID().uuidString)", directoryHint: .isDirectory)
      let folder = root.appending(path: "Album", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      for (n, size) in sizes.enumerated() { try Self.bytes(size, seed: UInt64(n + 1)).write(to: folder.appending(path: Self.names[n])) }
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = pieceLength
      info = try Metainfo(data: TorrentCreator().create(from: folder, options: options)).info
      storage = DiskStorage(info: info, saveDirectory: root)
    }

    static func bytes(_ count: Int, seed: UInt64) -> Data {
      var state = seed &* 0x9E37_79B9_7F4A_7C15
      var data = Data(count: count)
      data.withUnsafeMutableBytes { raw in
        for index in 0..<count {
          state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
          raw[index] = UInt8(truncatingIfNeeded: state >> 33)
        }
      }
      return data
    }

    func url(_ name: String) -> URL { root.appending(path: "Album").appending(path: name) }
    func index(_ name: String) -> Int { info.files.firstIndex { !$0.isPadding && $0.path.last == name } ?? -1 }
    var layout: StorageLayout { StorageLayout(info: info) }

    func change(_ name: String, at offset: UInt64, to byte: UInt8) throws {
      let handle = try FileHandle(forWritingTo: url(name))
      try handle.seek(toOffset: offset)
      try handle.write(contentsOf: Data([byte]))
      try handle.close()
    }

    /// What the storage's own check says of every piece.
    func expected() async -> Bitfield {
      var have = Bitfield(count: info.pieceCount)
      for piece in 0..<info.pieceCount where await storage.verify(piece: piece, info: info) { have[piece] = true }
      return have
    }

    func check(_ run: CheckRun, rotational: Bool, memory: MemoryBudget = MemoryBudget(limit: 64 << 20)) async -> (Bool, CheckReader) {
      let reader = await storage.checkReader(info: info)
      let drive = Drive(id: UInt64.random(in: 1_000_000...UInt64.max), isRotational: rotational)
      let isDone = await run.perform(reader, on: drive, pace: CheckPace(followsSystem: false), memory: memory, gates: CheckGates()) {}
      return (isDone, reader)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  @Test(arguments: [TorrentCreator.Format.v1, .hybrid])
  func severalAtOnceFindTheSameAsOneByOne(format: TorrentCreator.Format) async throws {
    let album = try Album(format: format)
    defer { album.remove() }
    try album.change("b.bin", at: 200_000, to: 0x5A)
    let expected = await album.expected()
    #expect(!expected.isComplete)
    #expect(expected.setCount > 0)
    let all = Bitfield(count: album.info.pieceCount, allSet: true)
    let serial = CheckRun(kind: .full, layout: album.layout, wanted: all)
    let parallel = CheckRun(kind: .full, layout: album.layout, wanted: all)
    let (serialDone, serialReader) = await album.check(serial, rotational: true)
    let (parallelDone, parallelReader) = await album.check(parallel, rotational: false)
    #expect(serialDone && parallelDone)
    #expect(serial.passed == expected)
    #expect(parallel.passed == expected)
    // Every piece was read exactly once either way.
    #expect(serialReader.piecesRead.count == album.info.pieceCount && serialReader.piecesRead.values.allSatisfy { $0 == 1 })
    #expect(parallelReader.piecesRead.count == album.info.pieceCount && parallelReader.piecesRead.values.allSatisfy { $0 == 1 })
    #expect(serial.status(isPaused: false).progress == 1)
  }

  /// A check that stopped after some pieces goes on with the rest after a restart, and finds what one check would.
  @Test func goesOnAfterARestart() async throws {
    let album = try Album()
    defer { album.remove() }
    try album.change("c.bin", at: 10, to: 0xA5)
    let expected = await album.expected()
    let count = album.info.pieceCount, stop = count / 2
    // The first part, as a check that was paused there or ended with Swirl, and what it saved.
    var first = Bitfield(count: count)
    for piece in 0..<stop { first[piece] = true }
    let before = CheckRun(kind: .full, layout: album.layout, wanted: first)
    _ = await album.check(before, rotational: true)
    let saved = SavedCheck(kind: .full, next: stop, passed: before.passed.bytes, isPaused: true, pieceCount: count, progress: 0.5)
    // Through the library and back.
    let stored = try JSONEncoder().encode(saved)
    let restored = try JSONDecoder().decode(SavedCheck.self, from: stored)
    #expect(restored == saved)

    let after = CheckRun(kind: .full, layout: album.layout, wanted: Bitfield(count: count, allSet: true), from: restored)
    #expect(after.status(isPaused: false).progress > 0)
    let (isDone, reader) = await album.check(after, rotational: false)
    #expect(isDone)
    #expect(after.passed == expected)
    // Only what was left was read again.
    #expect(Set(reader.piecesRead.keys) == Set(stop..<count))
    #expect(after.saved(isPaused: false).next == count)
  }

  /// After a crash, only pieces in files that look different from the last safe point are read.
  @Test func quickCheckReadsOnlyChangedFiles() async throws {
    let album = try Album()
    defer { album.remove() }
    let layout = album.layout
    let past = Date(timeIntervalSinceNow: -7_200)
    for name in Album.names { try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: album.url(name).path) }
    // One piece missing inside each file.
    var have = Bitfield(count: album.info.pieceCount, allSet: true)
    var missing: [Int: Int] = [:]
    for name in Album.names {
      let file = album.index(name)
      let inside = layout.pieceRange(ofFile: file).map { Array($0) }?.first { piece in layout.slices(piece: piece).allSatisfy { $0.fileIndex == file } }
      let piece = try #require(inside)
      have[piece] = false
      missing[file] = piece
    }
    let stamps = await album.storage.stamps(have: have, settled: Date())
    #expect(Set(stamps.files.keys) == Set(Album.names.map(album.index)))
    // Through the library and back.
    let restored = try JSONDecoder().decode(FileStamps.self, from: JSONEncoder().encode(stamps))
    #expect(restored == stamps)

    // The same byte again: the content is the same, but the file was written after the safe point.
    let original = try Data(contentsOf: album.url("b.bin"))[0]
    try album.change("b.bin", at: 0, to: original)
    let b = album.index("b.bin")
    #expect(await album.storage.changedFiles(since: restored) == [b])
    let quick = await album.storage.recoveryCandidates(have: have, stamps: restored)
    #expect(quick.setIndices == [missing[b]!])
    // Without anything noted, every missing piece is read, as before.
    let everything = await album.storage.recoveryCandidates(have: have, stamps: nil)
    #expect(Set(everything.setIndices) == Set(missing.values))
    // Files that changed just before the safe point aren't trusted.
    let fresh = await album.storage.stamps(have: have, settled: Date(timeIntervalSinceNow: -7_200 + 30))
    #expect(fresh.files[b] == nil)
  }

  /// Each reader's chunk is counted in the memory budget, and nothing stays counted afterwards.
  @Test func buffersStayWithinTheBudget() async throws {
    let album = try Album(pieceLength: 1 << 20, sizes: [3 << 20, (2 << 20) + 5, 100])
    defer { album.remove() }
    let budget = MemoryBudget(limit: (1 << 20) + (512 << 10))
    let run = CheckRun(kind: .full, layout: album.layout, wanted: Bitfield(count: album.info.pieceCount, allSet: true))
    let (isDone, _) = await album.check(run, rotational: false, memory: budget)
    #expect(isDone)
    #expect(run.passed.isComplete)
    #expect(budget.usage.peak >= 1 << 20)
    #expect(budget.usage.peak <= budget.limit)
    #expect((budget.reserved(by: CheckRun.account) ?? 0) == 0)
  }

  @Test func goesSlowerOnBatteryAndWhenHot() {
    let mains = CheckPace.plan(isCharging: true, isSavingPower: false, heat: .nominal, parallel: 4)
    #expect(mains == CheckPace.Plan(workers: 4, share: 1, isHalted: false, allowsRegularChecks: true))
    // A Mac without a battery doesn't say.
    #expect(CheckPace.plan(isCharging: nil, isSavingPower: false, heat: nil, parallel: 4).allowsRegularChecks)
    let battery = CheckPace.plan(isCharging: false, isSavingPower: false, heat: .fair, parallel: 4)
    #expect(battery.workers == 2 && battery.share == 0.5 && !battery.allowsRegularChecks)
    let saving = CheckPace.plan(isCharging: true, isSavingPower: true, heat: .nominal, parallel: 4)
    #expect(saving.workers == 1 && saving.share == 0.25 && !saving.allowsRegularChecks)
    let warm = CheckPace.plan(isCharging: true, isSavingPower: false, heat: .serious, parallel: 4)
    #expect(warm.workers == 1 && !warm.isHalted)
    #expect(CheckPace.plan(isCharging: true, isSavingPower: false, heat: .critical, parallel: 4).isHalted)
    let pace = CheckPace(followsSystem: false)
    pace.update(device: DeviceState(isCharging: false, heat: .nominal))
    #expect(pace.plan(parallel: 2).workers == 1)
  }

  /// A hard disk gets one check at a time, and one that holds a transfer up goes before a regular one.
  @Test func checksTakeTurnsOnADrive() async throws {
    let gates = CheckGates()
    #expect(await gates.enter(7, limit: 1, isUrgent: false))
    let regular = Task { await gates.enter(7, limit: 1, isUrgent: false) }
    try await Self.until { gates.waiting(7) == 1 }
    let urgent = Task { await gates.enter(7, limit: 1, isUrgent: true) }
    try await Self.until { gates.waiting(7) == 2 }
    #expect(gates.isWanted(7))
    gates.leave(7, limit: 1)
    #expect(await urgent.value)
    #expect(gates.waiting(7) == 1)
    regular.cancel()
    #expect(await regular.value == false)
    gates.leave(7, limit: 1)
    #expect(await gates.enter(7, limit: 1, isUrgent: false))
  }

  static func until(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
  }

  /// A damaged record of a check, or of the files at a safe point, never makes a transfer unreadable.
  @Test(arguments: [
    #"{"kind":"evil","next":-5,"passed":"AAAA","pieceCount":3}"#, #"{"next":"x"}"#, "[]", "\"text\"", "17",
    #"{"kind":"full","next":99,"pieceCount":10,"passed":"AA=="}"#, #"{"kind":"regular","next":2,"pieceCount":10,"passed":"AAA=","progress":7}"#,
    #"{"kind":"full","next":9223372036854775807,"pieceCount":9223372036854775807,"passed":"AA=="}"#,
  ])
  func damagedRecordsAreHarmless(text: String) throws {
    let check = try JSONDecoder().decode(SavedCheck.self, from: Data(text.utf8))
    #expect(check.next >= 0 && check.next <= check.pieceCount)
    #expect(check.progress >= 0 && check.progress <= 1)
    #expect(check.passed == nil || check.passed?.count == (check.pieceCount + 7) / 8)
    let stamps = try JSONDecoder().decode(FileStamps.self, from: Data(text.utf8))
    #expect(stamps.files.isEmpty)
    for files in [#"{"files":{"1":[1,2]}}"#, #"{"files":{"-1":[1,2,3]}}"#, #"{"files":"x"}"#] {
      #expect(try JSONDecoder().decode(FileStamps.self, from: Data(files.utf8)).files.isEmpty)
    }
    // The transfer's record opens with it, and only the check is lost.
    let resume = ResumeState(name: "Album", savePath: "/tmp")
    var object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(resume)) as? [String: Any])
    object["check"] = try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    object["fileStamps"] = ["files": ["0": ["x"]]]
    let opened = try JSONDecoder().decode(ResumeState.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(opened.name == "Album")
    #expect(opened.fileStamps?.files.isEmpty ?? true)
  }

  @Test func regularChecksAreDueAfterTheirInterval() {
    let added = Date(timeIntervalSince1970: 1_000_000)
    let completed = added.addingTimeInterval(3_600)
    #expect(CheckSchedule.due(lastChecked: nil, completed: completed, added: added, intervalDays: 30) == completed.addingTimeInterval(30 * 86_400))
    #expect(CheckSchedule.due(lastChecked: completed, completed: nil, added: added, intervalDays: 7) == completed.addingTimeInterval(7 * 86_400))
    // Never more often than daily, and never less than yearly.
    #expect(CheckSchedule.due(lastChecked: nil, completed: nil, added: added, intervalDays: 0) == added.addingTimeInterval(86_400))
    #expect(CheckSettings(isRegular: true, intervalDays: 5_000).tidied.intervalDays == 365)
    let decoded = try? JSONDecoder().decode(CheckSettings.self, from: Data(#"{"isRegular":"yes"}"#.utf8))
    #expect(decoded == CheckSettings())
  }
}
