import Foundation
import Testing
@testable import CloudStorage

/// What a one-way sync decides to do, from both sides and what it knew the last time.
@Suite("Planning a one-way sync")
struct SyncPlannerTests {
  private func entry(_ path: String, _ size: Int64, at seconds: TimeInterval = 0) -> SyncEntry {
    SyncEntry(path: path, size: size, modified: Date(timeIntervalSince1970: 1_700_000_000 + seconds))
  }

  private func record(_ path: String, _ size: Int64, at seconds: TimeInterval = 0) -> SyncRecord {
    SyncRecord(source: entry(path, size, at: seconds), destination: entry(path, size, at: seconds + 100))
  }

  private func step(_ plan: SyncPlan, _ path: String) -> SyncStep? { plan.steps.first { $0.path == path } }

  @Test func replacingAndDeletingAreOffUnlessTurnedOn() {
    let options = SyncOptions()
    #expect(!options.replacesChanged)
    #expect(!options.mirrorsDeletions)
    #expect(!options.includesHidden)
  }

  @Test func newFilesAreCopiedAndUnchangedOnesLeft() {
    var state = SyncState()
    state["Old.txt"] = record("Old.txt", 10)
    let plan = SyncPlanner.plan(
      source: [entry("New.txt", 5), entry("Old.txt", 10)], destination: [entry("Old.txt", 10, at: 100)], state: state, options: SyncOptions())
    #expect(step(plan, "New.txt")?.action == .copy)
    #expect(step(plan, "Old.txt")?.action == .leave)
    #expect(step(plan, "Old.txt")?.reason == .unchanged)
    #expect(plan.bytes == 5)
    #expect(plan.unchanged == 1)
  }

  @Test func changedFilesAreReplacedOnlyWhenThatIsOn() {
    var state = SyncState()
    state["Film.mkv"] = record("Film.mkv", 10)
    let source = [entry("Film.mkv", 12, at: 50)], destination = [entry("Film.mkv", 10, at: 100)]
    let off = SyncPlanner.plan(source: source, destination: destination, state: state, options: SyncOptions())
    #expect(step(off, "Film.mkv")?.action == .leave)
    #expect(step(off, "Film.mkv")?.reason == .replacingOff)
    let on = SyncPlanner.plan(source: source, destination: destination, state: state, options: SyncOptions(replacesChanged: true))
    #expect(step(on, "Film.mkv")?.action == .replace)
    #expect(on.replacements.count == 1)
  }

  @Test func whatChangedAtTheDestinationIsNeverReplaced() {
    var state = SyncState()
    state["Notes.txt"] = record("Notes.txt", 10)
    // Both changed: the destination's change wins, and the file is left alone.
    let plan = SyncPlanner.plan(
      source: [entry("Notes.txt", 11, at: 60)], destination: [entry("Notes.txt", 14, at: 200)], state: state,
      options: SyncOptions(replacesChanged: true, mirrorsDeletions: true))
    #expect(step(plan, "Notes.txt")?.action == .leave)
    #expect(step(plan, "Notes.txt")?.reason == .changedThere)
    #expect(!plan.hasWork)
  }

  @Test func filesFromBeforeAreKeptOrLeftButNeverReplaced() {
    let plan = SyncPlanner.plan(
      source: [entry("Same.bin", 42), entry("Other.bin", 42)], destination: [entry("Same.bin", 42, at: 999), entry("Other.bin", 7)], state: SyncState(),
      options: SyncOptions(replacesChanged: true))
    #expect(step(plan, "Same.bin")?.reason == .alreadyThere)
    #expect(step(plan, "Other.bin")?.action == .leave)
    #expect(step(plan, "Other.bin")?.reason == .changedThere)
  }

  @Test func deletionsGoAlongOnlyWhenThatIsOn() {
    var state = SyncState()
    state["Gone.txt"] = record("Gone.txt", 3)
    state["Edited.txt"] = record("Edited.txt", 3)
    let destination = [entry("Gone.txt", 3, at: 100), entry("Edited.txt", 9, at: 500), entry("Theirs.txt", 1)]
    let off = SyncPlanner.plan(source: [], destination: destination, state: state, options: SyncOptions())
    #expect(step(off, "Gone.txt")?.reason == .deletingOff)
    #expect(off.deletions.isEmpty)
    let on = SyncPlanner.plan(source: [], destination: destination, state: state, options: SyncOptions(mirrorsDeletions: true))
    #expect(step(on, "Gone.txt")?.action == .delete)
    // Changed at the destination since, so it stays.
    #expect(step(on, "Edited.txt")?.reason == .changedThere)
    // What the sync never put there isn't its business.
    #expect(step(on, "Theirs.txt") == nil)
  }

  @Test func hiddenFilesAndUnfinishedUploadsAreLeftOut() {
    let source = [entry(".hidden", 1), entry("Folder/.DS_Store", 1), entry(".config/settings.json", 1), entry("Visible.txt", 1)]
    let usual = SyncPlanner.plan(source: source, destination: [entry("Visible.txt.part", 1)], state: SyncState(), options: SyncOptions())
    #expect(usual.steps.map(\.path) == ["Visible.txt"])
    #expect(step(usual, "Visible.txt")?.action == .copy)
    let hidden = SyncPlanner.plan(source: source, destination: [], state: SyncState(), options: SyncOptions(includesHidden: true))
    #expect(Set(hidden.steps.map(\.path)) == [".hidden", ".config/settings.json", "Visible.txt"])
  }

  @Test func destinationsThatIgnoreCaseHaveOneFileForBoth() {
    let plan = SyncPlanner.plan(source: [entry("Film.MP4", 8)], destination: [entry("film.mp4", 8)], state: SyncState(), options: SyncOptions())
    #expect(step(plan, "Film.MP4")?.reason == .alreadyThere)
    #expect(step(plan, "Film.MP4")?.destination?.path == "film.mp4")
  }

  @Test func timesThatDifferByTwoSecondsAreTheSame() {
    let known = entry("a", 1)
    #expect(!SyncPlanner.isChanged(entry("a", 1, at: 2), since: known))
    #expect(SyncPlanner.isChanged(entry("a", 1, at: 3), since: known))
    #expect(SyncPlanner.isChanged(entry("a", 2), since: known))
    #expect(!SyncPlanner.isChanged(SyncEntry(path: "a", size: 1), since: known))
  }

  @Test func settlingRemembersWhatIsInStep() {
    var state = SyncState()
    let copy = SyncStep(action: .copy, source: entry("A.txt", 4))
    SyncPlanner.settle(copy, arrived: entry("A.txt", 4, at: 300), in: &state)
    #expect(state["a.txt"]?.destination.size == 4)
    let delete = SyncStep(action: .delete, destination: entry("A.txt", 4, at: 300))
    SyncPlanner.settle(delete, arrived: nil, in: &state)
    #expect(state.records.isEmpty)
    state["Lost.txt"] = record("Lost.txt", 1)
    SyncPlanner.tidy(&state, source: [], destination: [])
    #expect(state.records.isEmpty)
  }
}

/// Renaming, moving and copying at the service, links and searching, on a simulated S3, and copying between two services
/// through this device.
@Suite("Managing files in the cloud", .serialized, .timeLimit(.minutes(2)))
struct ManageTests {
  private static let service = SimulatedS3(host: "manage.test")
  private static let other = SimulatedS3(host: "manage-other.test")
  private static let ready: Void = {
    SimulatedServices.add(service, at: "manage.test")
    SimulatedServices.add(other, at: "manage-other.test")
  }()

  private static func drive(_ host: String = "manage.test") -> S3Drive {
    _ = ready
    return S3Drive(
      CloudAccount(provider: .s3, name: "", values: [.keyID: "key", .secretKey: "good"]), bucket: "films", endpoint: EndpointFinder(host: host, region: "auto"),
      partSize: 5 * 1_048_576)
  }

  private static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

  private static func item(_ path: String, on drive: any CloudDrive) async throws -> CloudItem {
    try #require(try await drive.list(CloudPath.parent(path)).first { $0.path == path })
  }

  @Test func renamingNeverReplacesAnything() async throws {
    let drive = Self.drive(), a = Self.random(1_000), b = Self.random(2_000)
    Self.service.put("Rename/a.txt", a)
    Self.service.put("Rename/b.txt", b)
    let renamed = try await drive.rename(try await Self.item("Rename/a.txt", on: drive), to: "c.txt")
    #expect(renamed.path == "Rename/c.txt")
    #expect(Self.service.file("Rename/c.txt") == a)
    #expect(Self.service.file("Rename/a.txt") == nil)
    await #expect(throws: CloudError.alreadyExists("b.txt")) { try await drive.rename(renamed, to: "b.txt") }
    // Also when only the case differs: some services don't tell them apart.
    await #expect(throws: CloudError.alreadyExists("B.TXT")) { try await drive.rename(renamed, to: "B.TXT") }
    #expect(Self.service.file("Rename/b.txt") == b)
    #expect(Self.service.file("Rename/c.txt") == a)
    await #expect(throws: CloudError.invalidName) { try await drive.rename(renamed, to: "with/slash") }
  }

  @Test func foldersMoveAndCopyAtTheServiceButNeverIntoThemselves() async throws {
    let drive = Self.drive(), one = Self.random(3_000), two = Self.random(4_000)
    Self.service.put("Shows/S1/e1.mkv", one)
    Self.service.put("Shows/S1/e2.mkv", two)
    Self.service.put("Archive/", Data())
    let season = try await Self.item("Shows/S1", on: drive)
    #expect(season.isFolder)
    _ = try await drive.copy(season, to: "Archive")
    #expect(Self.service.file("Archive/S1/e1.mkv") == one)
    #expect(Self.service.file("Archive/S1/e2.mkv") == two)
    #expect(Self.service.file("Shows/S1/e1.mkv") == one)
    await #expect(throws: CloudError.alreadyExists("S1")) { try await drive.copy(season, to: "Archive") }
    await #expect(throws: CloudError.alreadyExists("S1")) { try await drive.copy(season, to: "Shows") }
    await #expect(throws: CloudError.intoItself) { try await drive.move(season, to: "Shows/S1/Inside") }
    let shows = try await Self.item("Shows", on: drive)
    let moved = try await drive.move(shows, to: "Archive")
    #expect(moved.path == "Archive/Shows")
    #expect(Self.service.file("Archive/Shows/S1/e2.mkv") == two)
    #expect(Self.service.file("Shows/S1/e2.mkv") == nil)
  }

  @Test func linksAreSignedReadOnlyAndEnd() async throws {
    let drive = Self.drive(), data = Self.random(5_000)
    Self.service.put("Links/clip.mp4", data)
    let item = try await Self.item("Links/clip.mp4", on: drive)
    let link = try await drive.shareLink(for: item, lasting: .hour)
    let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(query["X-Amz-Expires"] == "3600")
    #expect(query["X-Amz-Signature"]?.count == 64)
    #expect(link.path() == "/films/Links/clip.mp4")
    // Whoever gets it reads the file without any key.
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SimulatedServices.self]
    let (body, response) = try await URLSession(configuration: configuration).data(from: link)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(body == data)
    // S3 signs a week at most, and has no links to folders.
    let longest = try await drive.shareLink(for: item, lasting: .unlimited)
    #expect(longest.absoluteString.contains("X-Amz-Expires=604800"))
    await #expect(throws: CloudError.unsupported) { try await drive.shareLink(for: CloudItem(path: "Links", isFolder: true)) }
  }

  /// The worked example of a presigned address in Amazon's documentation. Links sign this way, and so do the parts that the
  /// system sends, which the simulated services can only check against the signer itself.
  @Test func presignsLikeAmazon() throws {
    let request = try S3Signer(keyID: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", region: "us-east-1").presigned(
      "GET", endpoint: #require(URL(string: "https://examplebucket.s3.amazonaws.com")), path: "test.txt", lifetime: 86_400,
      date: Date(timeIntervalSince1970: 1_369_353_600))
    #expect(
      request.url?.absoluteString
        == "https://examplebucket.s3.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20130524T000000Z&X-Amz-Expires=86400&X-Amz-SignedHeaders=host&X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
    )
  }

  @Test func searchingFindsNamesInEveryFolderInside() async throws {
    let drive = Self.drive()
    Self.service.put("Music/Álbum/Song One.mp3", Self.random(10))
    Self.service.put("Music/Other/song two.flac", Self.random(10))
    Self.service.put("Video/song.mkv", Self.random(10))
    let found = try await drive.search("SONG", in: "Music")
    #expect(Set(found.map(\.path)) == ["Music/Álbum/Song One.mp3", "Music/Other/song two.flac"])
    let folders = try await drive.search("album", in: "Music")
    #expect(folders.map(\.path) == ["Music/Álbum"])
    #expect(folders.first?.isFolder == true)
    #expect(try await drive.search("   ", in: "").isEmpty)
  }

  @Test func capabilitiesSayWhatEachServiceCanDo() async throws {
    let s3 = Self.drive()
    #expect(s3.capabilities.isSuperset(of: [.rename, .move, .copy, .share, .search]))
    #expect(!s3.capabilities.contains(.space))
    await #expect(throws: CloudError.unsupported) { try await s3.space() }
    let ftp = FTPDrive(CloudAccount(provider: .ftp, name: "", values: [.host: "ftp.invalid", .username: "me", .password: "secret"]))
    #expect(ftp.capabilities == [.rename, .move, .search])
    await #expect(throws: CloudError.unsupported) { try await ftp.shareLink(for: CloudItem(path: "a", isFolder: false)) }
    #expect(CloudCapabilities(names: CloudCapabilities([.copy, .trash]).names) == [.copy, .trash])
  }

  @Test func copiesBetweenServicesNoticeADamagedByte() async throws {
    let source = Self.drive(), target = Self.drive("manage-other.test"), data = Self.random(1_500_000)
    Self.service.put("Films/big.bin", data)
    let item = try await Self.item("Films/big.bin", on: source)
    func copy() async throws {
      let reader = CloudFileReader(item, on: source, size: try #require(item.size), block: 256 << 10)
      let writer = try await target.write(to: "Copies/big.bin", size: item.size, resuming: nil) { _ in }
      do {
        while true {
          let chunk = try await reader.read(upTo: 100_000)
          if chunk.isEmpty { break }
          try await writer.write(chunk)
        }
        try await writer.finish()
        await reader.close()
      } catch {
        await reader.close()
        await writer.cancel()
        throw error
      }
    }
    Self.other.faults.set(.changesByte)
    await #expect(throws: CloudError.damaged("big.bin")) { try await copy() }
    // What arrived damaged is removed again, and nothing was left at the source's side.
    #expect(Self.other.file("Copies/big.bin") == nil)
    #expect(Self.service.file("Films/big.bin") == data)
    Self.other.faults.reset()
    try await copy()
    #expect(Self.other.file("Copies/big.bin") == data)
  }

  @Test func aFileThatShrinksWhileItIsReadStopsTheCopy() async throws {
    let drive = Self.drive(), data = Self.random(300_000)
    Self.service.put("Changing/file.bin", data)
    let item = try await Self.item("Changing/file.bin", on: drive)
    Self.service.put("Changing/file.bin", Data(data.prefix(1_000)))
    let reader = CloudFileReader(item, on: drive, size: Int64(data.count), block: 64 << 10)
    await #expect(throws: CloudError.changedMeanwhile("file.bin")) {
      while true {
        let chunk = try await reader.read(upTo: 50_000)
        if chunk.isEmpty { break }
      }
    }
    await reader.close()
  }

  @Test func pathsAreCheckedBeforeAnythingIsSent() throws {
    let drive = Self.drive(), file = CloudItem(path: "A/b.txt", isFolder: false), folder = CloudItem(path: "A", isFolder: true)
    #expect(try drive.renamedPath(file, to: "b.txt") == nil)
    #expect(try drive.renamedPath(file, to: "c.txt") == "A/c.txt")
    #expect(throws: CloudError.invalidName) { try drive.renamedPath(file, to: " c.txt") }
    #expect(throws: CloudError.invalidName) { try drive.renamedPath(file, to: "..") }
    #expect(try drive.movedPath(file, into: "A") == nil)
    #expect(try drive.movedPath(file, into: "") == "b.txt")
    #expect(throws: CloudError.intoItself) { try drive.movedPath(folder, into: "A/B") }
    #expect(throws: CloudError.alreadyExists("b.txt")) { try drive.copiedPath(file, into: "A") }
    #expect(CloudSearch.matches("Ça Va.mp3", "ca va"))
    #expect(CloudSearch.query("  \n ") == nil)
  }

  #if os(macOS)
  /// OpenSSH's own server, through a pipe: renaming, space, and copying at the server where it can.
  @Test func sftpRenamesCopiesAndSaysItsSpace() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "sftp-manage-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let drive = SFTPDrive(CloudAccount(provider: .sftp, name: "")) { _ in
      try SSHSession.direct(URL(filePath: "/usr/libexec/sftp-server"), ["-d", root.path])
    }
    defer { Task { await drive.close() } }
    func put(_ path: String, _ data: Data) async throws {
      let writer = try await drive.write(to: path, size: Int64(data.count), resuming: nil) { _ in }
      try await writer.write(data)
      try await writer.finish()
    }
    let a = Self.random(10_000), b = Self.random(20_000)
    try await put("Box/a.bin", a)
    try await put("Box/b.bin", b)
    let first = try await Self.item("Box/a.bin", on: drive)
    await #expect(throws: CloudError.alreadyExists("b.bin")) { try await drive.rename(first, to: "b.bin") }
    let renamed = try await drive.rename(first, to: "A.bin")
    #expect(try Data(contentsOf: root.appending(path: "Box/A.bin")) == a)
    try await drive.createFolder("Other")
    let moved = try await drive.move(renamed, to: "Other")
    #expect(moved.path == "Other/A.bin")
    do {
      _ = try await drive.copy(moved, to: "Box")
      #expect(try Data(contentsOf: root.appending(path: "Box/A.bin")) == a)
      #expect(try Data(contentsOf: root.appending(path: "Other/A.bin")) == a)
    } catch CloudError.unsupported {
      // Older servers have no "copy-data". The apps copy through the device then.
    }
    let space = try await drive.space()
    #expect((space.total ?? 0) > 0)
    #expect((space.available ?? 0) <= (space.total ?? 0))
    let found = try await drive.search("b.b", in: "")
    #expect(found.map(\.path) == ["Box/b.bin"])
  }
  #endif
}
