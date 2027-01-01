import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Moving in from qBittorrent, Transmission, Deluge and µTorrent, with lists made the way their current versions write them,
/// and with lists that are damaged or made to harm.
@Suite("Moving in from other apps", .serialized, .timeLimit(.minutes(5)))
struct ClientImportTests {
  private let workspace = LoopbackTransferTests.Workspace()
  private var downloads: URL { workspace.root.appending(path: "downloads", directoryHint: .isDirectory) }

  private struct Made {
    var content: URL
    var data: Data
    var metainfo: Metainfo
    var hash: String { metainfo.info.infoHashes.v1!.hexString }
    var pieces: Int { metainfo.info.pieceCount }
  }

  private func random(_ count: Int, seed: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 7 &+ seed) }) }

  /// "Album" with two files, in the download folder.
  private func album(format: TorrentCreator.Format = .v1, in folder: URL? = nil) throws -> Made {
    let content = (folder ?? downloads).appending(path: "Album", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
    try random(40_000, seed: 1).write(to: content.appending(path: "a.flac"))
    try random(30_000, seed: 2).write(to: content.appending(path: "b.flac"))
    var options = TorrentCreator.Options()
    options.format = format
    options.pieceLength = 16 * 1024
    options.trackerTiers = [["https://tracker.example.org/announce"]]
    let data = try TorrentCreator().create(from: content, options: options)
    return Made(content: content, data: data, metainfo: try Metainfo(data: data))
  }

  /// One file of 50,000 bytes: four pieces, and four blocks of 16 KB.
  private func single(in folder: URL? = nil) throws -> Made {
    let target = folder ?? downloads
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let file = target.appending(path: "single.iso")
    try random(50_000, seed: 3).write(to: file)
    var options = TorrentCreator.Options()
    options.format = .v1
    options.pieceLength = 16 * 1024
    let data = try TorrentCreator().create(from: file, options: options)
    return Made(content: file, data: data, metainfo: try Metainfo(data: data))
  }

  private func write(_ value: BencodeValue, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Bencode.encode(value).write(to: url)
  }

  private func open(categories: [TransferCategory] = []) async -> TorrentSession {
    let session = workspace.session("library", directory: downloads, encryption: .disabled)
    // Running transfers would ask the real router for a port.
    var configuration = await session.configuration
    configuration.portMapping.isEnabled = false
    configuration.categories.categories = categories
    await session.updateConfiguration(configuration)
    await session.start()
    return session
  }

  private func settle(_ session: TorrentSession) async throws {
    for _ in 0..<600 {
      var busy = false
      for id in await session.order {
        let activity = await session.details(for: id)?.snapshot.activity
        if activity == .checking { busy = true }
      }
      if !busy { return }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  // MARK: qBittorrent

  private func qBittorrent() throws -> (folder: URL, album: Made, linkHash: String) {
    let album = try album()
    let folder = workspace.root.appending(path: "qBittorrent/BT_backup", directoryHint: .isDirectory)
    // qBittorrent keeps the info alone in the torrent file, and the trackers in the resume data.
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Metainfo(info: album.metainfo.info).encoded().write(to: folder.appending(path: "\(album.hash).torrent"))
    let resume: BencodeValue = [
      "file-format": "libtorrent resume file", "file-version": 1, "info-hash": .bytes(album.metainfo.info.infoHashes.v1!), "name": "Album",
      "save_path": .string(downloads.path), "pieces": .bytes(Data(repeating: 1, count: album.pieces)), "file_priority": [4, 0],
      "total_uploaded": 123_456, "total_downloaded": 70_000, "added_time": 1_700_000_000, "completed_time": 1_700_000_600, "seeding_time": 3_600,
      "active_time": 4_000, "paused": 1, "auto_managed": 0, "sequential_download": 1, "upload_rate_limit": 50_000, "download_rate_limit": -1,
      "trackers": [["https://tracker.example.org/announce"], ["udp://tracker.example.net:6969/announce"]], "qBt-category": "Music",
      "qBt-tags": ["flac", "2024"], "qBt-ratioLimit": 1_500, "qBt-seedingTimeLimit": -2, "qBt-name": "", "qBt-savePath": .string(downloads.path),
      "qBt-seedStatus": 1, "qBt-contentLayout": "Original", "qBt-firstLastPiecePriority": 0,
    ]
    try write(resume, to: folder.appending(path: "\(album.hash).fastresume"))
    let linkHash = String(repeating: "ab", count: 20)
    let link: BencodeValue = [
      "file-format": "libtorrent resume file", "file-version": 1, "info-hash": .bytes(Data(hexString: linkHash)!), "name": "Linux ISO",
      "save_path": #"C:\Users\me\Downloads"#, "paused": 0, "auto_managed": 1, "trackers": [["udp://tracker.example.net:6969/announce"]],
      "qBt-category": "Linux", "qBt-tags": ["iso"], "qBt-ratioLimit": "-1", "qBt-seedingTimeLimit": 600,
    ]
    try write(link, to: folder.appending(path: "\(linkHash).fastresume"))
    // One that's damaged, and one whose torrent file is another torrent's.
    try Data("not bencode".utf8).write(to: folder.appending(path: "\(String(repeating: "11", count: 20)).fastresume"))
    let wrong = String(repeating: "22", count: 20)
    try write(["info-hash": .bytes(Data(hexString: wrong)!), "save_path": "/x"], to: folder.appending(path: "\(wrong).fastresume"))
    try album.data.write(to: folder.appending(path: "\(wrong).torrent"))
    try Data("\(linkHash)\n\(album.hash)\n".utf8).write(to: folder.appending(path: "queue"))
    return (folder, album, linkHash)
  }

  @Test func qBittorrentList() throws {
    defer { workspace.cleanup() }
    let (folder, album, linkHash) = try qBittorrent()
    #expect(TorrentClient.detect(folder.deletingLastPathComponent()) == .qBittorrent)
    let scan = try ClientImport.scan(.qBittorrent, at: folder.deletingLastPathComponent())
    #expect(scan.transfers.count == 2)
    #expect(scan.problems.count == 2)
    #expect(scan.transfers.map(\.id.rawValue) == [linkHash, album.hash], "In the queue's order")
    let music = scan.transfers[1]
    #expect(music.category == "Music")
    #expect(music.labels == ["flac", "2024"])
    #expect(music.ratioLimit == .value(1.5))
    #expect(music.seedTimeLimit == .general)
    #expect(music.state == .paused)
    #expect(music.isSequential)
    #expect(music.uploadLimit == 50_000)
    #expect(music.downloadLimit == nil)
    #expect(music.uploaded == 123_456)
    #expect(music.added == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(music.completed == Date(timeIntervalSince1970: 1_700_000_600))
    #expect(music.have?.isComplete == true)
    #expect(music.filePriorities == [.normal, .skip])
    #expect(music.trackers.count == 2)
    #expect(music.folder == downloads.path)
    #expect(music.metainfo != nil)
    let linux = scan.transfers[0]
    #expect(linux.metainfo == nil)
    #expect(linux.magnet?.contains("xt=urn:btih:\(linkHash)") == true)
    #expect(linux.folder == #"C:\Users\me\Downloads"#)
    #expect(linux.ratioLimit == .unlimited)
    #expect(linux.seedTimeLimit == .value(600))
    #expect(linux.state == .active)
  }

  @Test func qBittorrentMovesIn() async throws {
    defer { workspace.cleanup() }
    let (folder, album, linkHash) = try qBittorrent()
    let scan = try await TorrentSession.scanImport(.qBittorrent, at: folder)
    let session = await open(categories: [TransferCategory(id: "music", name: "Music")])
    defer { Task { await session.shutdown() } }
    var options = ImportOptions()
    options.folders = [FolderMapping(from: #"C:\Users\me\Downloads"#, to: downloads.path)]
    let preview = await session.previewImport(scan, options: options)
    #expect(preview.first { $0.id.rawValue == album.hash }?.filesFound == true)
    #expect(preview.first { $0.id.rawValue == linkHash }?.filesFound == false)
    #expect(preview.allSatisfy { $0.folder == downloads.path })
    let report = await session.importTransfers(scan, options: options)
    #expect(report.added == 2)
    #expect(report.checking == 0, "The quick check found its pieces")
    try await settle(session)
    let music = try #require(await session.details(for: album.metainfo.info.infoHashes.id))
    #expect(music.snapshot.isComplete)
    #expect(music.snapshot.category == "music")
    #expect(music.snapshot.labels == ["flac", "2024"])
    #expect(music.snapshot.activity == .paused, "Nothing runs until the other app is closed")
    #expect(music.snapshot.uploadedTotal == 123_456)
    #expect(music.snapshot.ratioLimit == 1.5)
    #expect(music.files.first { $0.name == "b.flac" }?.priority == .skip)
    let linux = try #require(await session.details(for: TorrentID(rawValue: linkHash)))
    #expect(!linux.snapshot.hasMetadata)
    #expect(linux.snapshot.labels == ["Linux", "iso"], "A category Swirl doesn't have becomes a label")
    // Moving in twice adds nothing.
    let again = await session.importTransfers(scan, options: options)
    #expect(again.added == 0)
    #expect(again.alreadyHere == 2)
    await session.shutdown()
    // The other app's files are only read.
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 7)
  }

  /// Renamed files, the bits of a later libtorrent, and padding that libtorrent counts like any file.
  @Test func qBittorrentLayouts() throws {
    defer { workspace.cleanup() }
    let album = try album(format: .hybrid)
    #expect(album.metainfo.info.files.count == 3, "a.flac, padding, b.flac")
    let folder = workspace.root.appending(path: "BT_backup", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try album.data.write(to: folder.appending(path: "\(album.hash).torrent"))
    var bits = Bitfield(count: album.pieces)
    bits[0] = true
    bits[album.pieces - 1] = true
    let resume: BencodeValue = [
      "file-format": "libtorrent resume file", "file-version": 2, "info-hash": .bytes(album.metainfo.info.infoHashes.v1!),
      "info-hash2": .bytes(album.metainfo.info.infoHashes.v2!), "save_path": .string(downloads.path), "pieces": .bytes(bits.bytes),
      "file_priority": [1, 0, 7], "mapped_files": ["Album (2024)/a.flac", "Album (2024)/.pad/9152", "Album (2024)/CD/b.flac"], "paused": 0,
      "auto_managed": 0, "qBt-ratioLimit": -2_000, "qBt-seedingTimeLimit": -1,
    ]
    try write(resume, to: folder.appending(path: "\(album.hash).fastresume"))
    let transfer = try #require(try ClientImport.scan(.qBittorrent, at: folder).transfers.first)
    #expect(transfer.folderName == "Album (2024)")
    #expect(transfer.renames == [2: ["CD", "b.flac"]])
    #expect(transfer.have == bits)
    #expect(transfer.filePriorities == [.low, .skip, .highest])
    #expect(transfer.state == .forced)
    #expect(transfer.ratioLimit == .general)
    #expect(transfer.seedTimeLimit == .unlimited)
  }

  /// libtorrent lists new names only up to the last file that has one, with an empty one for each file before it that has
  /// none, and qBittorrent can add ".!qB" to the names of files that aren't complete yet.
  @Test func qBittorrentPartlyRenamed() async throws {
    defer { workspace.cleanup() }
    let album = try album()
    let folder = workspace.root.appending(path: "BT_backup", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try album.data.write(to: folder.appending(path: "\(album.hash).torrent"))
    func scan(_ mapped: BencodeValue) throws -> ImportedTransfer {
      let resume: BencodeValue = [
        "file-format": "libtorrent resume file", "file-version": 1, "info-hash": .bytes(album.metainfo.info.infoHashes.v1!),
        "save_path": .string(downloads.path), "pieces": .bytes(Data(repeating: 1, count: album.pieces)), "mapped_files": mapped,
      ]
      try write(resume, to: folder.appending(path: "\(album.hash).fastresume"))
      return try #require(try ClientImport.scan(.qBittorrent, at: folder).transfers.first)
    }
    let first = try scan(["Album/a (live).flac"])
    #expect(first.renames == [0: ["a (live).flac"]])
    #expect(first.folderName == nil)
    #expect(first.have?.isComplete == true)
    let second = try scan(["", "Album/CD 2/b.flac"])
    #expect(second.renames == [1: ["CD 2", "b.flac"]])
    #expect(second.have?.isComplete == true)
    let unfinished = try scan(["Album/a.flac.!qB", "Album/b.flac.!qB"])
    #expect(unfinished.renames.isEmpty)
    #expect(unfinished.partEnding == ".!qB")
    #expect(unfinished.have?.isComplete == true)
    // More names than files don't fit, and then nothing it had counts.
    #expect(try scan(["Album/a.flac", "Album/b.flac", "Album/c.flac"]).have == nil)

    // A torrent with several files is named after its folder, also when its first file has a new name.
    let session = await open()
    let arrival = await session.arrival(first, options: ImportOptions(), map: FolderMap([]))
    #expect(arrival.resume.name == "Album")
    #expect(TorrentSession.hasContent(arrival))
    await session.shutdown()
  }

  // MARK: Transmission

  @Test func transmissionList() throws {
    defer { workspace.cleanup() }
    let album = try album()
    let incomplete = workspace.root.appending(path: "incomplete", directoryHint: .isDirectory)
    let single = try single(in: incomplete)
    let config = workspace.root.appending(path: "transmission", directoryHint: .isDirectory)
    let torrents = config.appending(path: "torrents"), resumes = config.appending(path: "resume")
    try FileManager.default.createDirectory(at: torrents, withIntermediateDirectories: true)
    // 4.0 names both after the hash.
    try album.data.write(to: torrents.appending(path: "\(album.hash).torrent"))
    try write(
      [
        "destination": .string(downloads.path), "incomplete-dir": .string(incomplete.path), "added-date": 1_700_000_000, "done-date": 1_700_000_900,
        "downloaded": 70_000, "uploaded": 5_000, "paused": 1, "bandwidth-priority": 1, "dnd": [0, 1], "priority": [1, 0], "max-peers": 50,
        "progress": ["blocks": "all", "mtimes": [0, 0], "pieces": "all"], "ratio-limit": ["ratio-limit": "2.500000", "ratio-mode": 1],
        "speed-limit-down": ["speed-Bps": 100_000, "use-speed-limit": 1, "use-global-speed-limit": 1],
        "speed-limit-up": ["speed-Bps": 0, "use-speed-limit": 0, "use-global-speed-limit": 1], "labels": ["linux", "music"], "name": "Album",
        "files": ["Album/a.flac", "Album/b.flac"], "seeding-time-seconds": 100, "downloading-time-seconds": 50, "idle-limit": ["idle-limit": 30, "idle-mode": 0],
        "sequential_download": 1, "corrupt": 0, "activity-date": 1_700_001_000,
      ], to: resumes.appending(path: "\(album.hash).resume"))
    // Earlier versions named them after the torrent, and later ones write their keys with underscores.
    let old = "single.iso.\(single.hash.prefix(16))"
    try single.data.write(to: torrents.appending(path: "\(old).torrent"))
    try write(
      [
        "destination": .string(downloads.path), "incomplete_dir": .string(incomplete.path), "added_date": 1_700_000_000, "done_date": 0,
        "downloaded": 32_768, "uploaded": 0, "paused": 0, "progress": ["blocks": .bytes(Data([0xC0]))],
        "seed_ratio_limit": ["seed_ratio_limit": 0, "ratio_mode": 2], "speed_limit_down": ["speed_Bps": 0, "use_speed_limit": 0],
      ], to: resumes.appending(path: "\(old).resume"))
    let linkHash = String(repeating: "cd", count: 20)
    try Data("magnet:?xt=urn:btih:\(linkHash)&dn=Waiting".utf8).write(to: torrents.appending(path: "\(linkHash).magnet"))
    try write(["destination": "/x"], to: resumes.appending(path: "lonely.0123456789abcdef.resume"))

    #expect(TorrentClient.detect(config) == .transmission)
    let scan = try ClientImport.scan(.transmission, at: config)
    #expect(scan.transfers.count == 3)
    #expect(scan.problems.count == 1)
    let music = try #require(scan.transfers.first { $0.id.rawValue == album.hash })
    #expect(music.folder == downloads.path, "Finished files are in the destination")
    #expect(music.have?.isComplete == true)
    #expect(music.labels == ["linux", "music"])
    #expect(music.ratioLimit == .value(2.5))
    #expect(music.downloadLimit == 100_000)
    #expect(music.uploadLimit == nil)
    #expect(music.priority == .high)
    #expect(music.filePriorities == [.high, .skip])
    #expect(music.isSequential)
    #expect(music.state == .paused)
    #expect(music.activeSeconds == 150)
    #expect(music.folderName == nil)
    let iso = try #require(scan.transfers.first { $0.id.rawValue == single.hash })
    #expect(iso.have.map { $0.setIndices } == [0, 1])
    #expect(iso.folder == incomplete.path, "Unfinished files are in the folder for them")
    #expect(iso.finishedFolder == downloads.path)
    #expect(iso.ratioLimit == .unlimited)
    #expect(iso.completed == nil)
    let waiting = try #require(scan.transfers.first { $0.id.rawValue == linkHash })
    #expect(waiting.metainfo == nil)
    #expect(waiting.name == "Waiting")
    // Unfinished files end with ".part", unless Transmission's settings say otherwise.
    #expect(music.partEnding == ".part")
    try Data(#"{"rename-partial-files": false, "download-dir": "/x"}"#.utf8).write(to: config.appending(path: "settings.json"))
    #expect(try ClientImport.scan(.transmission, at: config).transfers.allSatisfy { $0.partEnding == nil })
  }

  // MARK: Deluge

  @Test func delugeList() async throws {
    defer { workspace.cleanup() }
    let album = try album()
    let config = workspace.root.appending(path: "deluge", directoryHint: .isDirectory)
    let state = config.appending(path: "state", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    try album.data.write(to: state.appending(path: "\(album.hash).torrent"))
    let linkHash = String(repeating: "ef", count: 20)
    let first = PickleReaderTests.torrentState(id: album.hash, savePath: downloads.path)
    let second = PickleReaderTests.torrentState(id: linkHash, savePath: "/home/me/Downloads", magnet: "magnet:?xt=urn:btih:\(linkHash)&dn=Later")
    try Py.object(PickleReaderTests.manager, [("torrents", .list([first, second]))]).protocol2.write(to: state.appending(path: "torrents.state"))
    let resume: BencodeValue = [
      "file-format": "libtorrent resume file", "file-version": 1, "info-hash": .bytes(album.metainfo.info.infoHashes.v1!),
      "pieces": .bytes(Data(repeating: 1, count: album.pieces)), "added_time": 1_690_000_000, "completed_time": 1_690_000_500,
      "total_uploaded": 900, "total_downloaded": 70_000, "seeding_time": 60, "active_time": 120, "save_path": .string(downloads.path),
    ]
    let all: BencodeValue = .dictionary([Data(album.hash.utf8): .bytes(Bencode.encode(resume))])
    try write(all, to: state.appending(path: "torrents.fastresume"))
    try Data(#"{"file": 1, "format": 1}{"labels": {"music": {"apply_max": false}}, "torrent_labels": {"\#(album.hash)": "music"}}"#.utf8)
      .write(to: config.appending(path: "label.conf"))

    #expect(TorrentClient.detect(config) == .deluge)
    let scan = try ClientImport.scan(.deluge, at: config)
    #expect(scan.problems.isEmpty)
    #expect(scan.transfers.count == 2)
    let music = try #require(scan.transfers.first { $0.id.rawValue == album.hash })
    #expect(music.category == "music")
    #expect(music.state == .paused)
    #expect(music.isSequential)
    #expect(music.downloadLimit == 256_000)
    #expect(music.uploadLimit == nil)
    #expect(music.ratioLimit == .value(2.5))
    #expect(music.have?.isComplete == true)
    #expect(music.filePriorities == nil, "Three priorities don't fit two files")
    #expect(music.trackers == [["https://tracker.example.org/announce"]])
    #expect(music.uploaded == 900)
    #expect(music.added == Date(timeIntervalSince1970: 1_690_000_000))
    #expect(music.finishedFolder == nil, "It's finished already")
    let later = try #require(scan.transfers.first { $0.id.rawValue == linkHash })
    #expect(later.magnet != nil)
    #expect(later.finishedFolder == "/home/me/Finished")

    let session = await open()
    defer { Task { await session.shutdown() } }
    let report = await session.importTransfers(scan, options: ImportOptions())
    #expect(report.added == 2)
    try await settle(session)
    #expect(await session.details(for: album.metainfo.info.infoHashes.id)?.snapshot.isComplete == true)
    await session.shutdown()
  }

  @Test func delugeOne() throws {
    defer { workspace.cleanup() }
    let single = try single()
    let state = workspace.root.appending(path: "deluge/state", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    try single.data.write(to: state.appending(path: "\(single.hash).torrent"))
    try PickleReaderTests.delugeOneState(id: single.hash, savePath: #"C:\\Downloads\\Films"#).write(to: state.appending(path: "torrents.state"))
    let scan = try ClientImport.scan(.deluge, at: state)
    let transfer = try #require(scan.transfers.first)
    #expect(transfer.folder == #"C:\Downloads\Films"#)
    #expect(transfer.state == .paused)
    #expect(transfer.uploadLimit == 51_200)
    #expect(transfer.ratioLimit == .unlimited)
    #expect(transfer.filePriorities == nil, "Two priorities don't fit one file")
    // Deluge 1.3 counted 1 as normal.
    let album = try album()
    try album.data.write(to: state.appending(path: "\(album.hash).torrent"))
    try PickleReaderTests.delugeOneState(id: album.hash, savePath: downloads.path).write(to: state.appending(path: "torrents.state"))
    #expect(try ClientImport.scan(.deluge, at: state).transfers.first?.filePriorities == [.normal, .normal])
  }

  // MARK: µTorrent

  @Test func microTorrentList() throws {
    defer { workspace.cleanup() }
    let album = try album()
    let folder = workspace.root.appending(path: "uTorrent", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try album.data.write(to: folder.appending(path: "Album.torrent"))
    // Outside µTorrent's folder, where no name in its list may lead.
    try album.data.write(to: workspace.root.appending(path: "evil.torrent"))
    let entry: BencodeValue = [
      "caption": "Album", "path": #"D:\Music\Album"#, "info": .bytes(album.metainfo.info.infoHashes.v1!), "have": .bytes(Data([0x05])),
      "prio": .bytes(Data([8, 0])), "added_on": 1_700_000_000, "completed_on": 0, "downloaded": 32_768, "uploaded": 1_000, "started": 2,
      "label": "Music", "labels": ["Music", "lossless"], "trackers": ["https://tracker.example.org/announce"], "order": 3, "runtime": 500,
      "seedtime": 300, "upspeed": 20_000, "downspeed": 0, "targets": [[1, #"D:\Music\Album\Disc 2\b.flac"#]], "blocksize": 16_384,
    ]
    let resume: BencodeValue = [
      ".fileguard": "8F0C3A", "rec": ["x": 1], "Album.torrent": entry,
      #"sub\..\..\evil.torrent"#: ["path": "/x", "info": .bytes(album.metainfo.info.infoHashes.v1!)],
    ]
    try write(resume, to: folder.appending(path: "resume.dat"))
    #expect(TorrentClient.detect(folder) == .uTorrent)
    let scan = try ClientImport.scan(.uTorrent, at: folder)
    #expect(scan.transfers.count == 1)
    #expect(scan.problems.count == 1, "The name that leads outside isn't followed")
    let music = try #require(scan.transfers.first)
    #expect(music.folder == "D:/Music")
    #expect(music.folderName == nil)
    #expect(music.renames == [1: ["Disc 2", "b.flac"]])
    #expect(music.have.map { $0.setIndices } == [0, 2], "The first piece is in the lowest bit")
    #expect(music.filePriorities == [.normal, .skip])
    #expect(music.state == .active)
    #expect(music.category == "Music")
    #expect(music.labels == ["lossless"])
    #expect(music.queuePosition == 3)
    #expect(music.uploadLimit == 20_000)
    #expect(music.downloadLimit == nil)
    #expect(music.completed == nil)
  }

  // MARK: Lists that are damaged or made to harm

  @Test func hostileLists() throws {
    defer { workspace.cleanup() }
    let album = try album()
    // A torrent file far larger than any is refused before it's read.
    let qbt = workspace.root.appending(path: "q/BT_backup", directoryHint: .isDirectory)
    try write(["info-hash": .bytes(album.metainfo.info.infoHashes.v1!), "save_path": "/x"], to: qbt.appending(path: "\(album.hash).fastresume"))
    let huge = qbt.appending(path: "\(album.hash).torrent")
    #expect(FileManager.default.createFile(atPath: huge.path, contents: nil))
    let handle = try FileHandle(forWritingTo: huge)
    try handle.truncate(atOffset: UInt64(ImportFiles.maximumFile) + 1)
    try handle.close()
    let qbtScan = try ClientImport.scan(.qBittorrent, at: qbt)
    #expect(qbtScan.transfers.isEmpty)
    #expect(qbtScan.problems.count == 1)
    // Resume data nested deeper than anything real.
    let deep = Data(String(repeating: "l", count: 10_000).utf8) + Data(String(repeating: "e", count: 10_000).utf8)
    try deep.write(to: qbt.appending(path: "\(String(repeating: "33", count: 20)).fastresume"))
    #expect(try ClientImport.scan(.qBittorrent, at: qbt).problems.count == 2)

    // A state that isn't a pickle, one that names something that would run, and one that's cut off.
    let state = workspace.root.appending(path: "d/state", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    for bytes in [Data("garbage".utf8), Data("cos\nsystem\n(S'rm -rf /'\ntR.".utf8), Data([0x80, 0x02, 0x63])] {
      try bytes.write(to: state.appending(path: "torrents.state"))
      #expect(throws: ImportError.self) { try ClientImport.scan(.deluge, at: state) }
    }
    // Something else than Deluge's manager at the top.
    try Py.list([.str("x")]).protocol2.write(to: state.appending(path: "torrents.state"))
    #expect(throws: ImportError.self) { try ClientImport.scan(.deluge, at: state) }

    // Progress and choices of files that don't fit, which lose them, and an info hash that isn't the torrent's.
    let micro = workspace.root.appending(path: "u", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: micro, withIntermediateDirectories: true)
    try album.data.write(to: micro.appending(path: "a.torrent"))
    try album.data.write(to: micro.appending(path: "b.torrent"))
    try write(
      [
        "a.torrent": ["path": "/x/Album", "info": .bytes(album.metainfo.info.infoHashes.v1!), "have": .bytes(Data([1, 2, 3])), "prio": .bytes(Data([8]))],
        "b.torrent": ["path": "/x/Album", "info": .bytes(Data(repeating: 9, count: 20))],
      ], to: micro.appending(path: "resume.dat"))
    let microScan = try ClientImport.scan(.uTorrent, at: micro)
    #expect(microScan.transfers.count == 1)
    #expect(microScan.problems.count == 1)
    #expect(microScan.transfers.first?.have == nil)
    #expect(microScan.transfers.first?.filePriorities == nil)

    // Transmission's blocks of the wrong length, and limits and dates that make no sense.
    let transmission = workspace.root.appending(path: "t", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: transmission.appending(path: "torrents"), withIntermediateDirectories: true)
    try album.data.write(to: transmission.appending(path: "torrents/\(album.hash).torrent"))
    try write(
      [
        "destination": "/x", "progress": ["blocks": .bytes(Data(repeating: 0xFF, count: 99))], "added-date": -5, "uploaded": -10,
        "speed-limit-down": ["speed-Bps": -1, "use-speed-limit": 1], "ratio-limit": ["ratio-limit": "nan", "ratio-mode": 1],
      ], to: transmission.appending(path: "resume/\(album.hash).resume"))
    let transfer = try #require(try ClientImport.scan(.transmission, at: transmission).transfers.first)
    #expect(transfer.have == nil)
    #expect(transfer.added == nil)
    #expect(transfer.uploaded == 0)
    #expect(transfer.downloadLimit == nil)
    #expect(transfer.ratioLimit == .general)

    // An empty folder is nobody's list.
    let empty = workspace.root.appending(path: "empty", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    #expect(TorrentClient.detect(empty) == nil)
    for client in TorrentClient.allCases {
      #expect(throws: ImportError.notFound(client)) { try ClientImport.scan(client, at: empty) }
    }
  }

  /// Bytes from anywhere in the other apps' files never crash a scan.
  @Test func randomResumeData() throws {
    defer { workspace.cleanup() }
    let album = try album()
    var generator = SystemRandomNumberGenerator()
    let folder = workspace.root.appending(path: "fuzz/BT_backup", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try album.data.write(to: folder.appending(path: "\(album.hash).torrent"))
    let valid = Bencode.encode([
      "info-hash": .bytes(album.metainfo.info.infoHashes.v1!), "save_path": "/x", "pieces": .bytes(Data(repeating: 1, count: album.pieces)),
      "file_priority": [4, 4], "mapped_files": ["Album/a.flac", "Album/b.flac"], "qBt-tags": ["a"], "trackers": [["https://t.example/a"]],
    ])
    for round in 0..<500 {
      var bytes = [UInt8](valid)
      for _ in 0..<(1 + round % 4) { bytes[Int.random(in: 0..<bytes.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
      try Data(bytes).write(to: folder.appending(path: "\(album.hash).fastresume"))
      _ = try? ClientImport.scan(.qBittorrent, at: folder)
    }
  }
}
