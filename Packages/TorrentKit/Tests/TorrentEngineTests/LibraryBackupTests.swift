import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// A library goes into a backup and comes back out of it, on the same device and on another one with other folders, and
/// what's damaged, wrong or missing changes nothing it shouldn't.
@Suite("Library backups", .serialized, .timeLimit(.minutes(10)))
struct LibraryBackupTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private let cost = BackupKeyCost(logN: 10, r: 8, p: 1)
  private var data: URL { workspace.root.appending(path: "data", directoryHint: .isDirectory) }

  private func open(_ name: String, downloads: URL? = nil) async -> TorrentSession {
    let session = workspace.session(name, directory: downloads ?? data, encryption: .disabled)
    // Running transfers would ask the real router for a port.
    var configuration = await session.configuration
    configuration.portMapping.isEnabled = false
    await session.updateConfiguration(configuration)
    await session.start()
    return session
  }

  /// Small torrents of one file each, all in the same folder.
  private func makeTorrents(_ count: Int) throws -> [Data] {
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    var options = TorrentCreator.Options()
    options.pieceLength = 16 * 1024
    var torrents: [Data] = []
    for index in 0..<count {
      let file = data.appending(path: String(format: "item-%04d.bin", index))
      try Data((0..<(1_000 + index)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) }).write(to: file)
      torrents.append(try TorrentCreator().create(from: file, options: options))
    }
    return torrents
  }

  /// Every transfer as it is now, by its ID.
  private func snapshots(_ session: TorrentSession) async -> [TorrentID: TorrentSnapshot] {
    var result: [TorrentID: TorrentSnapshot] = [:]
    for id in await session.order {
      if let snapshot = await session.details(for: id)?.snapshot { result[id] = snapshot }
    }
    return result
  }

  /// Waits until no transfer is being checked any more.
  private func settle(_ session: TorrentSession, ids: [TorrentID]) async throws {
    for _ in 0..<1_200 {
      var busy = false
      for id in ids {
        if let snapshot = await session.details(for: id)?.snapshot, snapshot.activity == .checking {
          busy = true
          break
        }
      }
      if !busy { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("Checks never finished")
  }

  private func stored(_ name: String) async -> [StoredTorrent] {
    let database = ResumeDatabase(url: workspace.root.appending(path: "\(name).sqlite"))
    let rows = (try? await database.loadAll()) ?? []
    await database.close()
    return rows
  }

  @Test func thousandTransfersComeBack() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(1_000)
    let original = await open("original")
    defer { Task { await original.shutdown() } }
    var ids: [TorrentID] = []
    for (index, torrent) in torrents.enumerated() {
      var options = AddTorrentOptions()
      options.startPaused = true
      options.labels = index.isMultiple(of: 3) ? ["third"] : (index.isMultiple(of: 5) ? ["fifth", "odd one"] : [])
      options.priority = TransferPriority.allCases[index % TransferPriority.allCases.count]
      options.sequential = index.isMultiple(of: 7)
      ids.append(try await original.add(torrentFile: torrent, options: options))
    }
    try await settle(original, ids: ids)
    for (index, id) in ids.enumerated() where index.isMultiple(of: 4) {
      await original.setSeedingGoals(id, ratio: Double(index) / 100, minutes: index)
      await original.setLimits(id, download: 10_000 + index, upload: nil)
    }
    await original.moveInQueue([ids[999], ids[500]], to: 0)
    let queue = await original.order
    #expect(Array(queue.prefix(2)) == [ids[500], ids[999]])
    let before = await snapshots(original)
    #expect(before.count == 1_000)
    #expect(before.values.filter(\.isComplete).count == 1_000, "Every one was found complete when it was added")

    let url = workspace.root.appending(path: "Library.swirlbackup")
    let sections = [BackupSection(name: "settings.1", data: Data("the settings".utf8)), BackupSection(name: "secrets.cloud.1", data: Data("keys".utf8))]
    let summary = try await original.makeBackup(
      at: url, about: BackupAbout(system: "macOS", appVersion: "1.0"), password: "a good one", cost: cost, sections: sections)
    #expect(summary.transfers == 1_000)
    #expect(summary.isEncrypted)
    await original.shutdown()

    let inspection = try await TorrentSession.inspectBackup(try BackupReader(url: url, password: "a good one"))
    #expect(inspection.transfers.count == 1_000)
    #expect(inspection.section("settings.1") == Data("the settings".utf8))
    #expect(inspection.section("secrets.cloud.1") == Data("keys".utf8))
    #expect(inspection.folders == [data.path])

    let restored = await open("restored")
    defer { Task { await restored.shutdown() } }
    let report = try await restored.restoreBackup(inspection, options: RestoreOptions())
    #expect(report.added == 1_000)
    #expect(report.problems.isEmpty)
    #expect(report.withoutFiles == 0)
    let after = await snapshots(restored)
    #expect(after.count == 1_000)
    for (id, old) in before {
      guard let new = after[id] else {
        Issue.record("\(old.name) didn't come back")
        continue
      }
      #expect(new.name == old.name)
      #expect(new.labels == old.labels)
      #expect(new.priority == old.priority)
      #expect(new.isSequential == old.isSequential)
      #expect(new.ratioLimit == old.ratioLimit)
      #expect(new.downloadLimit == old.downloadLimit)
      #expect(new.savePath == old.savePath)
      #expect(new.isComplete, "\(old.name) lost its progress")
      #expect(new.addedDate == old.addedDate)
      #expect(new.activity == .paused)
    }
    // The queue's order is as it was.
    #expect(await restored.order == queue)
    await restored.shutdown()
    #expect(await stored("restored").count == 1_000)
  }

  @Test func wrongPasswordChangesNothing() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(3)
    let original = await open("original")
    defer { Task { await original.shutdown() } }
    for torrent in torrents { _ = try await original.add(torrentFile: torrent) }
    let url = workspace.root.appending(path: "Locked.swirlbackup")
    _ = try await original.makeBackup(at: url, about: BackupAbout(system: "Android", appVersion: nil), password: "right", cost: cost, sections: [])
    await original.shutdown()
    let bytes = try Data(contentsOf: url)

    let other = await open("other")
    defer { Task { await other.shutdown() } }
    let existing = try TorrentCreator().create(from: data.appending(path: "item-0000.bin"), options: TorrentCreator.Options())
    let kept = try await other.add(torrentFile: existing)
    await other.shutdown()
    let rowsBefore = await stored("other").map { $0.resume.name }

    #expect(throws: BackupError.wrongPassword) { try BackupReader(url: url, password: "wrong") }
    #expect(throws: BackupError.wrongPassword) { try BackupReader(url: url, password: "Right") }
    #expect(try Data(contentsOf: url) == bytes, "The backup itself is as it was")
    #expect(await stored("other").map { $0.resume.name } == rowsBefore, "The library is as it was")
    let reopened = await open("other")
    defer { Task { await reopened.shutdown() } }
    #expect(await reopened.details(for: kept) != nil)
    #expect(await snapshots(reopened).count == 1)
    await reopened.shutdown()
  }

  @Test func damagedBackupChangesNothing() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(5)
    let original = await open("original")
    defer { Task { await original.shutdown() } }
    for torrent in torrents { _ = try await original.add(torrentFile: torrent) }
    let url = workspace.root.appending(path: "Damaged.swirlbackup")
    _ = try await original.makeBackup(at: url, about: BackupAbout(system: "iOS", appVersion: nil), password: nil, sections: [])
    await original.shutdown()
    var bytes = try Data(contentsOf: url)
    bytes[bytes.count - 40] ^= 0xFF
    try bytes.write(to: url)
    await #expect(throws: BackupError.damaged) { _ = try await TorrentSession.inspectBackup(try BackupReader(url: url, password: nil)) }
    #expect(await stored("restored").isEmpty)
  }

  /// On another device, the folders are somewhere else, and files that aren't there start over, paused.
  @Test func otherDeviceWithOtherFolders() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(4)
    let original = await open("original")
    defer { Task { await original.shutdown() } }
    var ids: [TorrentID] = []
    for torrent in torrents { ids.append(try await original.add(torrentFile: torrent)) }
    try await settle(original, ids: ids)
    await original.resume(ids)
    let url = workspace.root.appending(path: "Moving.swirlbackup")
    _ = try await original.makeBackup(at: url, about: BackupAbout(system: "macOS", appVersion: nil), password: nil, sections: [])
    await original.shutdown()

    // Half of the files came along, to another folder.
    let elsewhere = workspace.root.appending(path: "elsewhere", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    for index in 0..<2 {
      let name = String(format: "item-%04d.bin", index)
      try FileManager.default.copyItem(at: data.appending(path: name), to: elsewhere.appending(path: name))
    }
    try FileManager.default.removeItem(at: data)
    let inspection = try await TorrentSession.inspectBackup(try BackupReader(url: url, password: nil))
    let suggestions = FolderMap.suggestions(for: inspection.folders, downloads: elsewhere, sourceDownloads: inspection.downloadFolder)
    #expect(suggestions.contains(FolderMapping(from: data.path, to: elsewhere.path)))

    let restored = await open("restored", downloads: elsewhere)
    defer { Task { await restored.shutdown() } }
    var options = RestoreOptions()
    options.folders = suggestions
    let report = try await restored.restoreBackup(inspection, options: options)
    #expect(report.added == 4)
    #expect(report.withoutFiles == 2)
    let after = await snapshots(restored)
    for (index, id) in ids.enumerated() {
      let snapshot = try #require(after[id])
      #expect(snapshot.savePath == elsewhere.path)
      if index < 2 {
        #expect(snapshot.isComplete, "Its files came along")
      } else {
        #expect(!snapshot.isComplete)
        #expect(snapshot.activity == .paused, "Nothing is downloaded again without asking")
      }
    }
    await restored.shutdown()
  }

  /// A file that's there under the right name but with other content isn't taken for the transfer's own.
  @Test func changedFilesAreCheckedInFull() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(1)
    let original = await open("original")
    defer { Task { await original.shutdown() } }
    let id = try await original.add(torrentFile: torrents[0])
    try await settle(original, ids: [id])
    let url = workspace.root.appending(path: "Changed.swirlbackup")
    _ = try await original.makeBackup(at: url, about: BackupAbout(system: "macOS", appVersion: nil), password: nil, sections: [])
    await original.shutdown()
    let file = data.appending(path: "item-0000.bin")
    try Data(repeating: 0x55, count: 1_000).write(to: file)
    let restored = await open("restored")
    defer { Task { await restored.shutdown() } }
    let report = try await restored.restoreBackup(try await TorrentSession.inspectBackup(try BackupReader(url: url, password: nil)), options: RestoreOptions())
    #expect(report.checking == 1)
    try await settle(restored, ids: [id])
    let snapshot = try #require(await snapshots(restored)[id])
    #expect(!snapshot.isComplete)
    // Not a byte of what was there was taken for the torrent's, and it's left alone.
    #expect(try Data(contentsOf: file) == Data(repeating: 0x55, count: 1_000))
    await restored.shutdown()
  }

  @Test func transfersAlreadyHereStay() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(2)
    let original = await open("original")
    defer { Task { await original.shutdown() } }
    var options = AddTorrentOptions()
    options.labels = ["from the backup"]
    let id = try await original.add(torrentFile: torrents[0], options: options)
    let url = workspace.root.appending(path: "Twice.swirlbackup")
    _ = try await original.makeBackup(at: url, about: BackupAbout(system: "macOS", appVersion: nil), password: nil, sections: [])
    await original.setLabels(id, ["changed since"])
    let inspection = try await TorrentSession.inspectBackup(try BackupReader(url: url, password: nil))
    let report = try await original.restoreBackup(inspection, options: RestoreOptions())
    #expect(report.alreadyHere == 1)
    #expect(await original.details(for: id)?.snapshot.labels == ["changed since"])
    var replacing = RestoreOptions()
    replacing.replacesExisting = true
    let second = try await original.restoreBackup(inspection, options: replacing)
    #expect(second.replaced == 1)
    #expect(await original.details(for: id)?.snapshot.labels == ["from the backup"])
    await original.shutdown()
  }

  @Test func movingOut() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(3)
    let session = await open("original")
    defer { Task { await session.shutdown() } }
    var ids: [TorrentID] = []
    for torrent in torrents { ids.append(try await session.add(torrentFile: torrent)) }
    let link = try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "cd", count: 20))&dn=%3DHYPERLINK(1)")
    let out = workspace.root.appending(path: "out", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let first = try await session.exportTransfers(to: out)
    let second = try await session.exportTransfers(to: out)
    #expect(first.folder != second.folder, "Nothing that was there is replaced")
    #expect(first.torrentFiles == 3)
    #expect(first.linksOnly == 1)
    let names = try FileManager.default.contentsOfDirectory(atPath: first.folder.path)
    #expect(names.filter { $0.hasSuffix(".torrent") }.count == 3)
    for name in names where name.hasSuffix(".torrent") {
      let metainfo = try Metainfo(data: try Data(contentsOf: first.folder.appending(path: name)))
      #expect(ids.contains(metainfo.info.infoHashes.id))
    }
    let list = try #require(names.first { $0.hasSuffix(".csv") })
    let text = try String(contentsOf: first.folder.appending(path: list), encoding: .utf8)
    #expect(text.hasPrefix("Name,Info hash v1"))
    #expect(text.components(separatedBy: "\r\n").filter { !$0.isEmpty }.count == 5)
    // A name that looks like a formula stays text.
    #expect(text.contains("'=HYPERLINK(1)"))
    let links = try String(contentsOf: first.folder.appending(path: try #require(names.first { $0.hasSuffix(".txt") })), encoding: .utf8)
    #expect(links.contains(link.rawValue))
    await session.shutdown()
  }

  /// A library that can't be read is put aside, and comes back from a backup and from torrent files.
  @Test func repairsADamagedLibrary() async throws {
    defer { workspace.cleanup() }
    let torrents = try makeTorrents(4)
    let original = await open("library")
    defer { Task { await original.shutdown() } }
    var ids: [TorrentID] = []
    for torrent in torrents.prefix(2) { ids.append(try await original.add(torrentFile: torrent)) }
    try await settle(original, ids: ids)
    let url = workspace.root.appending(path: "Automatic.swirlbackup")
    _ = try await original.makeBackup(at: url, about: BackupAbout(system: "macOS", appVersion: nil), password: nil, sections: [])
    await original.shutdown()
    let saved = workspace.root.appending(path: "torrents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
    for (index, torrent) in torrents.enumerated().dropFirst(2) { try torrent.write(to: saved.appending(path: "\(index).torrent")) }
    try Data(repeating: 0xEE, count: 64 * 1024).write(to: workspace.root.appending(path: "library.sqlite"))
    for ending in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: workspace.root.appending(path: "library.sqlite\(ending)")) }

    let broken = await open("library")
    defer { Task { await broken.shutdown() } }
    #expect(await !broken.libraryIsHealthy())
    var sources = RepairSources()
    sources.backups = [try await TorrentSession.inspectBackup(try BackupReader(url: url, password: nil))]
    sources.torrentFolders = [saved]
    sources.dataFolders = [data]
    let report = try await broken.repairLibrary(sources)
    #expect(report.wasDamaged)
    #expect(report.setAside.map { FileManager.default.fileExists(atPath: $0.path) } == true)
    #expect(report.fromBackups == 2)
    #expect(report.fromTorrentFiles == 2)
    #expect(await broken.libraryIsHealthy())
    let all = await snapshots(broken)
    #expect(all.count == 4)
    try await settle(broken, ids: Array(all.keys))
    let checked = await snapshots(broken)
    #expect(checked.values.allSatisfy { $0.isComplete }, "Their files were found and checked")
    await broken.shutdown()
    #expect(await stored("library").count == 4)
  }
}
