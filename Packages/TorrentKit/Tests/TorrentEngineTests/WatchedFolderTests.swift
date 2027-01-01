import Foundation
import Testing
import TorrentCore
@testable import TorrentEngine

/// Watched folders: every file is added exactly once, nothing is read before it's complete, damaged files go aside once,
/// and a restart adds nothing twice. Time is the tests' own, so nothing waits and nothing depends on the machine's speed.
@Suite("Watched folders")
struct WatchedFolderTests {
  /// A small torrent of one byte, with a name of its own.
  static func torrent(_ name: String) -> Data {
    func key(_ text: String) -> Data { Data(text.utf8) }
    let info: BencodeValue = .dictionary([
      key("length"): .integer(1), key("name"): .bytes(Data(name.utf8)), key("piece length"): .integer(16_384),
      key("pieces"): .bytes(Data(repeating: 7, count: 20)),
    ])
    return Bencode.encode(.dictionary([key("info"): info]))
  }

  static func folder(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlWatched-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  static func link(_ number: Int) -> String {
    let hex = String(number, radix: 16)
    return "magnet:?xt=urn:btih:" + String(repeating: "0", count: 40 - hex.count) + hex
  }

  /// The tests' clock, and what was added.
  final class Fixture: Sendable {
    let clock = Locked(Date().timeIntervalSince1970)
    let added = Locked<[String]>([])
    var now: @Sendable () -> Double { { [clock] in clock.withLock { $0 } } }
    func wait(_ seconds: Double) { clock.withLock { $0 += seconds } }
    var adding: FolderWatching.Adding {
      { [added] contents, _ in
        added.withLock { $0.append(contents.title ?? "?") }
        return .taken
      }
    }
  }

  // MARK: Whole looks into real folders

  @Test func fiveHundredFilesDroppedAtOnceAreAllAddedExactlyOnce() async throws {
    let root = try Self.folder("Drop")
    defer { try? FileManager.default.removeItem(at: root) }
    for number in 1...500 { try Self.torrent("Film \(number)").write(to: root.appending(path: "film-\(number).torrent")) }
    let storage = root.appending(path: WatchMemory.fileName)
    let folder = WatchedFolder(id: "drop", name: "Drop", path: root.path)
    let local = LocalWatchedFolder(root: root)
    let test = Fixture()
    let watching = FolderWatching(storage: storage)
    await watching.start(known: [folder.id])

    // Seen once, nothing is read: it may still be being written.
    var report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.added.isEmpty)
    #expect(report.waiting == 500)
    test.wait(5)
    report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.added.count == 500)
    #expect(Set(test.added.withLock { $0 }) == Set((1...500).map { "Film \($0)" }))
    test.wait(60)
    report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.added.isEmpty)

    // After a restart, what's left in the folder is known.
    let restarted = FolderWatching(storage: storage)
    await restarted.start(known: [folder.id])
    for _ in 0..<3 {
      test.wait(5)
      report = await restarted.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
      #expect(report.added.isEmpty)
    }
    #expect(test.added.withLock { $0.count } == 500)
  }

  @Test func damagedFilesGoAsideOnceWithANote() async throws {
    let root = try Self.folder("Damaged")
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("this isn't a torrent".utf8).write(to: root.appending(path: "broken.torrent"))
    try Data("Milk, eggs, bread\n".utf8).write(to: root.appending(path: "shopping.txt"))
    let folder = WatchedFolder(id: "damaged", name: "Damaged", path: root.path)
    let local = LocalWatchedFolder(root: root)
    let test = Fixture()
    let watching = FolderWatching(storage: root.appending(path: WatchMemory.fileName))

    _ = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    test.wait(5)
    // It might still be being written: it waits.
    var report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.setAside.isEmpty)
    #expect(report.waiting == 1)
    test.wait(40)
    report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.setAside.map(\.name) == ["broken.torrent"])
    let aside = root.appending(path: FolderWatch.notAddedFolderName, directoryHint: .isDirectory)
    #expect(FileManager.default.fileExists(atPath: aside.appending(path: "broken.torrent").path))
    let note = try String(contentsOf: aside.appending(path: "broken.torrent.txt"), encoding: .utf8)
    #expect(note.contains("broken.torrent"))
    // A text without links isn't Swirl's, and stays.
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "shopping.txt").path))
    for _ in 0..<3 {
      test.wait(60)
      report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
      #expect(report.setAside.isEmpty && report.added.isEmpty && report.waiting == 0)
    }
    #expect(test.added.withLock { $0.isEmpty })
  }

  @Test func movedFilesNeverReplaceOthers() async throws {
    let root = try Self.folder("Move")
    defer { try? FileManager.default.removeItem(at: root) }
    let added = root.appending(path: FolderWatch.addedFolderName, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: added, withIntermediateDirectories: true)
    try Data("someone else's".utf8).write(to: added.appending(path: "a.torrent"))
    try Self.torrent("A").write(to: root.appending(path: "a.torrent"))
    var folder = WatchedFolder(id: "move", name: "Move", path: root.path)
    folder.afterwards = .move
    folder.includesSubfolders = true
    let test = Fixture()
    let watching = FolderWatching(storage: root.appending(path: WatchMemory.fileName))
    let local = LocalWatchedFolder(root: root)
    _ = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    test.wait(5)
    let report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.added == ["A"])
    #expect(try Data(contentsOf: added.appending(path: "a.torrent")) == Data("someone else's".utf8))
    #expect(try Data(contentsOf: added.appending(path: "a 2.torrent")) == Self.torrent("A"))
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "a.torrent").path))
  }

  @Test func aDamagedMemoryAddsNothingThatWasThereBefore() async throws {
    let root = try Self.folder("Relearn")
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = root.appending(path: WatchMemory.fileName)
    try Data("{ not json".utf8).write(to: storage)
    let old = root.appending(path: "old.torrent")
    try Self.torrent("Old").write(to: old)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600)], ofItemAtPath: old.path)
    let folder = WatchedFolder(id: "relearn", name: "Relearn", path: root.path)
    let test = Fixture()
    let watching = FolderWatching(storage: storage)
    await watching.start(known: [folder.id])
    let local = LocalWatchedFolder(root: root)
    _ = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    test.wait(5)
    var report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.added.isEmpty)
    // What comes afterwards is new.
    let new = root.appending(path: "new.torrent")
    try Self.torrent("New").write(to: new)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 600)], ofItemAtPath: new.path)
    test.wait(700)
    _ = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    test.wait(5)
    report = await watching.look(folder, at: local, target: nil, now: test.now, adding: test.adding)
    #expect(report.added == ["New"])
    let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
    #expect(names.contains { $0.hasPrefix("Watched Folders.damaged-") })
  }

  // MARK: The decisions themselves

  static func listing(_ entries: [WatchedEntry]) -> WatchedListing { WatchedListing(entries: entries, isComplete: true) }

  @Test func aFileThatIsStillBeingWrittenIsNotReadEarly() {
    var watch = FolderWatch()
    let folder = WatchedFolder(id: "f", name: "F", path: "/f")
    func entry(_ size: Int64, _ modified: Double) -> WatchedListing { Self.listing([WatchedEntry(path: "a.torrent", size: size, modified: modified)]) }
    #expect(watch.plan(entry(100, 1_000), for: folder, now: 1_000).read.isEmpty)
    // It grew.
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_001.5).read.isEmpty)
    // The same, but not for long enough.
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_002.5).read.isEmpty)
    let plan = watch.plan(entry(200, 1_001), for: folder, now: 1_004)
    #expect(plan.read.map(\.path) == ["a.torrent"])
    // What was read is only the start, and may still grow: it waits rather than going aside.
    let start = Data(Self.torrent("A").prefix(40))
    #expect(watch.take(plan.read[0], .data(start), for: folder, now: 1_004) == .wait)
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_010).read.isEmpty)
    // It changed while it was read: it starts again.
    let next = watch.plan(entry(200, 1_001), for: folder, now: 1_040)
    #expect(next.read.count == 1)
    #expect(watch.take(next.read[0], .changed, for: folder, now: 1_040) == .wait)
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_041).read.isEmpty)
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_042).read.isEmpty)
    // Unchanged for half a minute and still not a torrent: it goes aside, once.
    let last = watch.plan(entry(200, 1_001), for: folder, now: 1_080)
    #expect(last.read.count == 1)
    let step = watch.take(last.read[0], .data(start), for: folder, now: 1_080)
    guard case .act(.setAside(let name, _)) = step else {
      Issue.record("Expected it to go aside, got \(step)")
      return
    }
    #expect(name == FolderWatch.notAddedFolderName)
    // It couldn't be moved, such as in a folder that's read-only: it's remembered and not tried again until it changes.
    watch.finished(last.read[0], .setAside(folder: name, reason: ""), succeeded: false)
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_200).read.isEmpty)
    #expect(watch.plan(entry(200, 1_001), for: folder, now: 1_300).read.isEmpty)
  }

  @Test func filesLeftInPlaceAndTheirCopiesAreNotAddedAgain() throws {
    var watch = FolderWatch()
    let folder = WatchedFolder(id: "f", name: "F", path: "/f")
    let data = Self.torrent("A")
    let a = WatchedEntry(path: "a.torrent", size: Int64(data.count), modified: 500)
    let copy = WatchedEntry(path: "copy of a.torrent", size: Int64(data.count), modified: 600)
    _ = watch.plan(Self.listing([a, copy]), for: folder, now: 1_000)
    let plan = watch.plan(Self.listing([a, copy]), for: folder, now: 1_003)
    #expect(plan.read.count == 2)
    guard case .add(let contents, let hash) = watch.take(a, .data(data), for: folder, now: 1_003) else {
      Issue.record("Expected it to be added")
      return
    }
    #expect(contents == .torrent(data, name: "A"))
    #expect(watch.added(a, hash: hash, .taken, for: folder, now: 1_003) == .act(.leave))
    watch.finished(a, .leave, succeeded: true)
    // The copy has the same in it.
    #expect(watch.take(copy, .data(data), for: folder, now: 1_003) == .act(.leave))
    #expect(watch.plan(Self.listing([a, copy]), for: folder, now: 1_100).read.isEmpty)

    // After a restart, nothing that's there is read again.
    let saved = try JSONEncoder().encode(watch.memory)
    var restarted = FolderWatch(memory: try JSONDecoder().decode(FolderMemory.self, from: saved))
    #expect(restarted.plan(Self.listing([a, copy]), for: folder, now: 2_000).read.isEmpty)
    #expect(restarted.plan(Self.listing([a, copy]), for: folder, now: 2_010).read.isEmpty)
    // The same file touched again is looked at, and isn't added.
    let touched = WatchedEntry(path: "a.torrent", size: a.size, modified: 2_100)
    _ = restarted.plan(Self.listing([touched, copy]), for: folder, now: 2_200)
    #expect(restarted.plan(Self.listing([touched, copy]), for: folder, now: 2_203).read == [touched])
    #expect(restarted.take(touched, .data(data), for: folder, now: 2_203) == .act(.leave))
    // Another torrent under the same name is new.
    let other = Self.torrent("B")
    let replaced = WatchedEntry(path: "a.torrent", size: Int64(other.count), modified: 2_300)
    _ = restarted.plan(Self.listing([replaced, copy]), for: folder, now: 2_400)
    #expect(restarted.plan(Self.listing([replaced, copy]), for: folder, now: 2_403).read == [replaced])
    guard case .add(.torrent(_, let name), _) = restarted.take(replaced, .data(other), for: folder, now: 2_403) else {
      Issue.record("Expected the new torrent to be added")
      return
    }
    #expect(name == "B")
  }

  @Test func aFileThatWasDeletedAndComesBackIsAddedAgain() {
    var watch = FolderWatch()
    var folder = WatchedFolder(id: "f", name: "F", path: "/f")
    folder.afterwards = .delete
    let data = Self.torrent("A")
    let a = WatchedEntry(path: "a.torrent", size: Int64(data.count), modified: 500)
    _ = watch.plan(Self.listing([a]), for: folder, now: 1_000)
    _ = watch.plan(Self.listing([a]), for: folder, now: 1_003)
    guard case .add(_, let hash) = watch.take(a, .data(data), for: folder, now: 1_003) else {
      Issue.record("Expected it to be added")
      return
    }
    #expect(watch.added(a, hash: hash, .taken, for: folder, now: 1_003) == .act(.delete))
    watch.finished(a, .delete, succeeded: true)
    #expect(watch.memory.files.isEmpty)
    let back = WatchedEntry(path: "a.torrent", size: a.size, modified: 5_000)
    _ = watch.plan(Self.listing([back]), for: folder, now: 5_000)
    #expect(watch.plan(Self.listing([back]), for: folder, now: 5_003).read == [back])
    guard case .add = watch.take(back, .data(data), for: folder, now: 5_003) else {
      Issue.record("Expected it to be added again")
      return
    }
  }

  @Test func addingThatFailsIsTriedAFewTimesThenSetAside() {
    var watch = FolderWatch()
    let folder = WatchedFolder(id: "f", name: "F", path: "/f")
    let data = Self.torrent("A")
    let a = WatchedEntry(path: "a.torrent", size: Int64(data.count), modified: 500)
    var now = 1_000.0
    _ = watch.plan(Self.listing([a]), for: folder, now: now)
    var steps: [WatchStep] = []
    for _ in 0..<FolderWatch.maximumTries {
      now += 3_600
      guard watch.plan(Self.listing([a]), for: folder, now: now).read == [a], case .add(_, let hash) = watch.take(a, .data(data), for: folder, now: now) else {
        Issue.record("Expected it to be tried again")
        return
      }
      steps.append(watch.added(a, hash: hash, .failed("The drive isn’t there."), for: folder, now: now))
    }
    #expect(steps.dropLast().allSatisfy { $0 == .wait })
    guard case .act(.setAside) = steps.last else {
      Issue.record("Expected it to go aside at last")
      return
    }
  }

  @Test func onlyPlainPathsInsideTheFolderCount() {
    var folder = WatchedFolder(id: "f", name: "F", path: "/f")
    let own = FolderWatch().ownFolders
    func kind(_ path: String) -> WatchedFileKind? { FolderWatch.kind(of: path, in: folder, own: own) }
    #expect(kind("a.torrent") == .torrent)
    #expect(kind("A.TORRENT") == .torrent)
    #expect(kind("list.txt") == .text)
    #expect(kind("links.magnet") == .magnets)
    #expect(kind("sub/a.torrent") == nil)
    folder.includesSubfolders = true
    #expect(kind("sub/a.torrent") == .torrent)
    for path in ["../a.torrent", "sub/../../a.torrent", "/etc/a.torrent", "sub//a.torrent", "./a.torrent", ".hidden/a.torrent", ".a.torrent",
      "a.torrent.crdownload", "a.torrent.part", "~$a.txt", "\(FolderWatch.notAddedFolderName)/a.torrent", "\(FolderWatch.addedFolderName)/a.torrent",
      String(repeating: "deep/", count: 20) + "a.torrent"]
    {
      #expect(kind(path) == nil, "\(path)")
    }
  }

  @Test func textFromStrangersIsReadWithLimits() {
    let valid = Self.link(1)
    // Bytes that aren't text, and text without links, aren't for Swirl.
    #expect(WatchedContents.read(Data((0..<4_096).map { UInt8($0 % 256) }), kind: .text) == .nothing)
    #expect(WatchedContents.read(Data("Milk, eggs\n".utf8), kind: .text) == .nothing)
    #expect(WatchedContents.read(Data(), kind: .text) == .nothing)
    // A line that's far too long is passed over; Windows' line ends and links twice are fine.
    let long = Self.link(2) + "&dn=" + String(repeating: "x", count: 70_000)
    #expect(WatchedContents.read(Data((long + "\r\n" + valid + "\r\n" + valid + "\r\n").utf8), kind: .magnets) == .links([valid]))
    // Only so many lines are read, and only so many links taken.
    let lines = Array(repeating: "hello", count: WatchedContents.lineLimit + 10).joined(separator: "\n") + "\n" + valid + "\n"
    #expect(WatchedContents.read(Data(lines.utf8), kind: .text) == .nothing)
    let many = (0..<1_200).map(Self.link).joined(separator: "\n") + "\n"
    guard case .links(let links) = WatchedContents.read(Data(many.utf8), kind: .text) else {
      Issue.record("Expected links")
      return
    }
    #expect(links.count == WatchedContents.linkLimit)
    // Too large: a text file is somebody else's, a ".magnet" file is damaged.
    #expect(WatchedContents.read(Data(count: WatchedContents.textLimit + 1), kind: .text) == .nothing)
    #expect(WatchedContents.read(Data(count: WatchedContents.textLimit + 1), kind: .magnets) == .damaged(.tooLarge))
    // Links that were meant for Swirl and can't be read.
    #expect(WatchedContents.read(Data("magnet:?xt=urn:btih:zz\n".utf8), kind: .text) == .damaged(.noLinks))
    #expect(WatchedContents.read(Data(), kind: .magnets) == .damaged(.empty))
    #expect(WatchedContents.read(Data("d4:infoi1ee".utf8), kind: .torrent) == .damaged(.notATorrent))
    #expect(WatchedContents.read(Data(), kind: .torrent) == .damaged(.empty))
    #expect(WatchedContents.read(Data(count: LimitedLoader.torrentLimit + 1), kind: .torrent) == .damaged(.tooLarge))
  }

  @Test func settingsOfLaterVersionsAndDamagedOnesAreReadSafely() throws {
    let json = """
      {"version": 7, "folders": [
        {"id": "a", "name": "A", "path": "/a", "afterwards": "shred", "future": 1},
        {"id": "a", "name": "Twice", "path": "/a"},
        {"id": "b", "name": "Nowhere"},
        {"name": "No ID", "path": "/c"},
        {"id": "d", "name": "D", "tree": "content://x", "afterwards": "delete", "includesSubfolders": true, "moveTo": 5}
      ]}
      """
    let settings = try JSONDecoder().decode(WatchedFolderSettings.self, from: Data(json.utf8)).tidied
    #expect(settings.folders.map(\.id) == ["a", "d"])
    // An unknown action never deletes.
    #expect(settings.folders[0].afterwards == .leave)
    #expect(settings.folders[1].afterwards == .delete)
    #expect(settings.folders[1].includesSubfolders)
    let many = WatchedFolderSettings(folders: (0..<80).map { WatchedFolder(id: "\($0)", name: "\($0)", path: "/\($0)") })
    #expect(many.tidied.folders.count == WatchedFolderSettings.maximumFolders)
    let again = try JSONDecoder().decode(WatchedFolderSettings.self, from: JSONEncoder().encode(settings))
    #expect(again == settings)
  }
}
