import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Other apps' lists

  /// Torrents for the imports: one with two files that the other app's records are about, and one beside the folder that's
  /// read, which nothing may reach.
  struct ImportFixture: Sendable {
    let torrent: Data, v1: Data, hash: String
    let outside: Data, outsideV1: Data, outsideID: TorrentID

    static let shared: ImportFixture = {
      let torrent = Data("d4:infod5:filesld6:lengthi20000e4:pathl5:a.mkveed6:lengthi100e4:pathl3:sub5:b.srteee4:name4:Film12:piece lengthi16384e6:pieces40:".utf8)
        + Data(repeating: 0xAB, count: 40) + Data("ee".utf8)
      let outside = Data("d4:infod6:lengthi5e4:name4:trap12:piece lengthi16384e6:pieces20:".utf8) + Data(repeating: 0xCD, count: 20) + Data("ee".utf8)
      let info = try? Metainfo(data: torrent).info, trap = try? Metainfo(data: outside).info
      let v1 = info?.infoHashes.v1 ?? Data(count: 20)
      return ImportFixture(
        torrent: torrent, v1: v1, hash: v1.map { String(format: "%02x", $0) }.joined(), outside: outside, outsideV1: trap?.infoHashes.v1 ?? Data(count: 20),
        outsideID: trap?.infoHashes.id ?? TorrentID(rawValue: ""))
    }()
  }

  /// Another app's folder, made of the input: qBittorrent's resume data and queue, Transmission's torrents, links and resume
  /// files, µTorrent's resume.dat, or Deluge's pickled state, resume data and labels, the first byte says which. Then the
  /// import reads it as it would read the real one.
  ///
  /// Whatever the files say, a transfer is the torrent it names, its pieces and files are counted as the torrent's, its
  /// files' new names stay inside its folder, numbers are numbers, only trackers that a torrent could have come along, and
  /// nothing is read from outside the folder.
  static func clientImport(_ input: Data) throws {
    var bytes = Bytes(input)
    let fixture = ImportFixture.shared
    let files = FileManager.default
    let base = scratchFile("import")
    try? files.removeItem(at: base)
    defer { try? files.removeItem(at: base) }
    let folder = base.appending(path: "client", directoryHint: .isDirectory)
    func put(_ path: String, _ data: Data) {
      let url = folder.appending(path: path)
      try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? data.write(to: url)
    }
    try? files.createDirectory(at: folder, withIntermediateDirectories: true)
    try? fixture.outside.write(to: base.appending(path: "trap.torrent"))
    let client: TorrentClient
    switch bytes.byte() % 4 {
    case 0:
      client = .qBittorrent
      put("BT_backup/\(fixture.hash).fastresume", bytes.chunk())
      if bytes.bool() { put("BT_backup/\(fixture.hash).torrent", bytes.bool() ? fixture.torrent : bytes.chunk()) }
      put("BT_backup/queue", bytes.chunk())
    case 1:
      client = .transmission
      put("torrents/\(fixture.hash).torrent", bytes.bool() ? fixture.torrent : bytes.chunk())
      put("torrents/link.magnet", bytes.chunk())
      put("resume/\(fixture.hash).resume", bytes.chunk())
      put("resume/link.resume", bytes.chunk())
    case 2:
      client = .uTorrent
      put("resume.dat", bytes.chunk())
      put("Film.torrent", fixture.torrent)
    default:
      client = .deluge
      put("state/torrents.state", bytes.chunk())
      put("state/torrents.fastresume", bytes.chunk())
      put("label.conf", bytes.chunk())
      put("state/\(fixture.hash).torrent", fixture.torrent)
    }
    guard let scan = try? ClientImport.scan(client, at: folder) else { return }
    for transfer in scan.transfers { try check(transfer, outside: fixture.outside) }
  }

  /// What every imported transfer has to be like before it becomes one of Swirl's.
  private static func check(_ transfer: ImportedTransfer, outside: Data) throws {
    // A link may name any torrent, but only a file from outside the folder can bring that one's.
    guard transfer.metainfo != outside else { throw Violation("a torrent file from outside the folder was imported") }
    if let metainfo = transfer.metainfo {
      guard let info = try? Metainfo(data: metainfo).info, info.infoHashes.id == transfer.id else {
        throw Violation("an import's torrent isn't the transfer \(transfer.id)")
      }
      if let have = transfer.have, have.count != info.pieceCount { throw Violation("\(have.count) pieces of \(info.pieceCount) were imported") }
      if let priorities = transfer.filePriorities, priorities.count != info.files.count {
        throw Violation("\(priorities.count) priorities for \(info.files.count) files were imported")
      }
      for (index, path) in transfer.renames where !info.files.indices.contains(index) || path.isEmpty || !path.allSatisfy(isSafeComponent) {
        throw Violation("file \(index) was imported as \(path)")
      }
    } else {
      guard transfer.have == nil, transfer.renames.isEmpty, transfer.filePriorities == nil, let magnet = transfer.magnet,
        (try? MagnetLink(magnet))?.infoHashes.id == transfer.id
      else { throw Violation("a link was imported that isn't the transfer \(transfer.id)") }
    }
    if let name = transfer.folderName, !isSafeComponent(name) { throw Violation("a folder was imported as \"\(name)\"") }
    let amounts = (0...Int64(1 << 60))
    guard amounts.contains(transfer.uploaded), amounts.contains(transfer.downloaded), transfer.seedingSeconds.isFinite, transfer.seedingSeconds >= 0,
      transfer.activeSeconds.isFinite, transfer.activeSeconds >= 0, transfer.downloadLimit.map({ $0 > 0 }) ?? true, transfer.uploadLimit.map({ $0 > 0 }) ?? true,
      transfer.queuePosition.map({ $0 >= 0 }) ?? true
    else { throw Violation("numbers that aren't were imported for \(transfer.id)") }
    for limit in [transfer.ratioLimit, transfer.seedTimeLimit] {
      if case .value(let value) = limit, !value.isFinite || value < 0 { throw Violation("a limit of \(value) was imported") }
    }
    if let tracker = transfer.trackers.joined().first(where: { !TrackerURL.isPublic($0) }) { throw Violation("the tracker \(tracker) was imported") }
    guard transfer.trackers.joined().count <= 100, transfer.labels.count <= 50, transfer.labels.allSatisfy({ !$0.isEmpty && $0.count <= 100 }) else {
      throw Violation("\(transfer.labels.count) labels and \(transfer.trackers.joined().count) trackers were imported")
    }
  }

  /// A name that's used on disk as it is: one that sanitizing leaves alone.
  static func isSafeComponent(_ name: String) -> Bool { PathSanitizer.component(name) == name }

  static var importSeeds: [Data] {
    let fixture = ImportFixture.shared, hash = fixture.hash
    func chunk(_ data: Data) -> Data { FuzzBytes.chunk(data) }
    func text(_ text: String) -> Data { FuzzBytes.chunk(Data(text.utf8)) }
    let qbt: BencodeValue = [
      "info-hash": .bytes(fixture.v1), "mapped_files": ["Film/a.mkv", "Other/sub/b.srt"], "save_path": "/Users/x/Dl", "pieces": .bytes(Data([1, 0])),
      "file_priority": [0, 7], "paused": 1, "auto_managed": 0, "total_uploaded": -5, "qBt-tags": ["one", "one", ""], "qBt-savePath": "/Users/x/Done",
      "trackers": [["udp://tracker.example.org:1337"], ["javascript:x()"]], "qBt-ratioLimit": "-1.0", "qBt-queuePosition": 3,
    ]
    var link: BencodeValue = qbt
    if case .dictionary(var values) = qbt {
      values[Data("info-hash".utf8)] = .bytes(fixture.outsideV1)
      values[Data("name".utf8)] = "../../escape"
      link = .dictionary(values)
    }
    let transmission: BencodeValue = [
      "destination": "/data/tv", "files": ["Film/a.mkv", "Film/sub/b.srt"], "progress": ["blocks": "all"], "name": "Film", "priority": [1, -1],
      "dnd": [0, 1], "ratio-limit": ["ratio-mode": 1, "ratio-limit": "2.5"], "uploaded": 99, "added-date": 1_767_225_600,
    ]
    let magnet = "magnet:?xt=urn:btih:\(hash)&dn=../../escape&tr=http%3A%2F%2Ftracker.example.org%2Fannounce"
    let utorrent = Bencode.encode(.dictionary([
      Data("Film.torrent".utf8): [
        "info": .bytes(fixture.v1), "path": "/Users/x/Film", "targets": [[1, "/Users/x/Film/sub/c.srt"], [0, "/elsewhere"]], "have": .bytes(Data([3])),
      ],
      Data("../trap.torrent".utf8): ["info": .bytes(fixture.outsideV1)], Data(".fileguard".utf8): "abcd", Data("rec".utf8): .dictionary([:]),
    ]))
    let inner = Bencode.encode(["pieces": .bytes(Data([1, 1])), "file-version": 2, "trackers": [["http://tracker.example.org/announce"]]])
    let fastresume = Bencode.encode(.dictionary([Data(hash.utf8): .bytes(inner)]))
    // The parts are a list of stated type: added up in one expression, they're too much for the compiler.
    let pickleParts: [Data] = [
      Data([0x80, 0x02, 0x63]), Data("deluge.core.torrentmanager\nTorrentManagerState\n".utf8),
      Data([0x71, 0x00, 0x29, 0x81, 0x71, 0x01, 0x7D, 0x71, 0x02, 0x58, 0x08, 0, 0, 0]), Data("torrents".utf8), Data([0x71, 0x03, 0x5D, 0x71, 0x04]),
      Data([0x63]), Data("deluge.core.torrentmanager\nTorrentState\n".utf8), Data([0x71, 0x05, 0x29, 0x81, 0x71, 0x06, 0x7D, 0x71, 0x07]),
      Data([0x58, 0x0A, 0, 0, 0]), Data("torrent_id".utf8), Data([0x58, 0x28, 0, 0, 0]), Data(hash.utf8), Data([0x73, 0x62, 0x61, 0x73, 0x62, 0x2E]),
    ]
    let pickle = Data(pickleParts.joined())
    let labels = "{\"file\": 1, \"format\": 1}{\"labels\": {}, \"torrent_labels\": {\"\(hash)\": \"tv\"}}"
    return [
      Data([0]) + chunk(Bencode.encode(qbt)) + Data([1, 1]) + text("\(hash)\n" + String(repeating: "f", count: 40)),
      Data([0]) + chunk(Bencode.encode(link)) + Data([0]) + text(""),
      Data([1, 1]) + text(magnet) + chunk(Bencode.encode(transmission)) + chunk(Bencode.encode(["progress": ["bitfield": .bytes(Data([0xC0]))]])),
      Data([2]) + chunk(utorrent),
      Data([3]) + chunk(pickle) + chunk(fastresume) + text(labels),
    ]
  }

  // MARK: Backups

  /// A backup file (BackupFile.swift) as someone hands it over: the bytes as they are, or a head and entries of the
  /// input's that are framed and hashed as a backup is, so that what's inside is reached; or what the input's entries
  /// become once a backup is written of them. Then each entry as a restore reads it, and the transfers' folders mapped to
  /// this device.
  ///
  /// Whatever it holds, a framed backup gives back exactly the entries it was made of, those of kinds a later version adds
  /// left out; its names and parts keep their limits; and no folder of a backup is mapped to a place outside the folder
  /// it's mapped to.
  static func backup(_ input: Data) throws {
    var bytes = Bytes(input)
    let mode = bytes.byte()
    let url = scratchFile("backup")
    defer { try? FileManager.default.removeItem(at: url) }
    var expected: [BackupEntry]?
    switch mode % 3 {
    case 0:
      guard (try? bytes.rest().write(to: url)) != nil else { return }
    case 1:
      let head = bytes.bool() ? bytes.chunk() : Data("{\"format\":1,\"created\":1767225600,\"system\":\"macOS\",\"app\":\"2.0\"}".utf8)
      var content = Data(), written: [BackupEntry] = [], entries = 0, isWhole = true
      for _ in 0..<Int(bytes.byte() % 16) {
        let raw = bytes.byte(), name = bytes.chunk(), data = bytes.chunk()
        guard raw != BackupEntry.Kind.end.rawValue else { continue }
        content += Data([raw]) + BackupFormat.uint16(name.count) + name + BackupFormat.uint32(data.count) + data
        entries += 1
        // A name that isn't UTF-8, or is too long, makes the backup damaged.
        guard let text = String(data: name, encoding: .utf8), name.count <= BackupFormat.maximumName else {
          isWhole = false
          continue
        }
        if let kind = BackupEntry.Kind(rawValue: raw) { written.append(BackupEntry(kind, name: text, data: data)) }
      }
      let count = Data("{\"entries\":\(entries)}".utf8)
      content += Data([BackupEntry.Kind.end.rawValue]) + BackupFormat.uint16(0) + BackupFormat.uint32(count.count) + count
      let first = BackupFormat.magic + BackupFormat.uint32(head.count)
      let digest = BackupFormat.digest(Hashing.sha256(first + head), 0, true, content)
      let file = first + head + BackupFormat.uint32(Int(UInt32(content.count + 32) | 0x8000_0000)) + content + digest
      guard (try? file.write(to: url)) != nil else { return }
      let isReadable = (try? JSONDecoder().decode(BackupFormat.Head.self, from: head)).map { $0.format == 1 && $0.created.isFinite && $0.lock == nil } ?? false
      if isReadable, isWhole { expected = written }
    default:
      guard let writer = try? BackupWriter(at: url, about: BackupAbout(system: "macOS", appVersion: nil), password: nil) else { return }
      var written: [BackupEntry] = []
      for _ in 0..<Int(bytes.byte() % 16) {
        let kinds: [BackupEntry.Kind] = [.manifest, .section, .transfer, .torrent, .info, .value]
        let kind = kinds[Int(bytes.byte()) % kinds.count], name = String(decoding: bytes.chunk().prefix(BackupFormat.maximumName), as: UTF8.self)
        let data = bytes.chunk()
        guard (try? writer.add(kind, name: name, data: data)) != nil else { return }
        written.append(BackupEntry(kind, name: name, data: data))
      }
      guard (try? writer.finish()) != nil else { return }
      expected = written
    }
    var read: [BackupEntry] = []
    do {
      let reader = try BackupReader(url: url, password: nil)
      guard reader.about.system.count <= 40, (reader.about.appVersion?.count ?? 0) <= 40 else { throw Violation("a backup's head was taken as it came") }
      try reader.forEach { read.append($0) }
    } catch let violation as Violation {
      throw violation
    } catch {
      if let expected { throw Violation("a backup of \(expected.count) entries that should read wasn't read: \(error)") }
      return
    }
    if let expected, read != expected { throw Violation("a backup of \(expected.count) entries gave back \(read.count) others") }
    try restore(read, mapping: bytes.rest())
  }

  /// Every entry as a restore reads it, and the folders of transfers mapped from where the input says.
  private static func restore(_ entries: [BackupEntry], mapping: Data) throws {
    let from = String(decoding: mapping, as: UTF8.self), to = "/Restored/Downloads"
    let map = FolderMap([FolderMapping(from: from.isEmpty ? "/" : from, to: to)])
    let decoder = JSONDecoder()
    var paths = [from, from + "/../../etc", from + "\\..\\x"]
    for entry in entries {
      guard entry.name.utf8.count <= BackupFormat.maximumName, entry.data.count <= BackupFormat.maximumEntry else { throw Violation("an entry of \(entry.data.count) bytes was read") }
      switch entry.kind {
      case .manifest: _ = try? decoder.decode(BackupManifest.self, from: entry.data)
      case .transfer:
        if let resume = try? decoder.decode(ResumeState.self, from: entry.data) {
          paths += [resume.savePath, resume.category?.finalFolder].compactMap { $0 }
        }
      case .torrent: _ = try? Metainfo(data: entry.data)
      case .info: _ = try? TorrentInfo.parse(rawInfo: entry.data)
      case .value:
        _ = try? decoder.decode([Int64].self, from: entry.data)
        _ = try? decoder.decode([HistoryEntry].self, from: entry.data)
      case .section, .end, nil: break
      }
      paths.append(entry.name)
    }
    for path in paths {
      guard let mapped = map.map(path) else { continue }
      guard mapped == to || mapped.hasPrefix(to + "/"), !mapped.split(separator: "/").contains("..") else {
        throw Violation("\(path) was mapped to \(mapped), outside \(to)")
      }
    }
  }

  static var backupSeeds: [Data] {
    func entry(_ kind: UInt8, _ name: String, _ data: String) -> Data { Data([kind]) + FuzzBytes.chunk(Data(name.utf8)) + FuzzBytes.chunk(Data(data.utf8)) }
    let resume = "{\"name\":\"Film\",\"savePath\":\"D:\\\\Torrents\\\\..\\\\..\\\\Windows\",\"category\":{\"finalFolder\":\"/Volumes/Old/../../x\"}}"
    let framed = Data([1, 0, 5]) + entry(1, "manifest", "{\"transfers\":1}") + entry(3, "ab", resume) + entry(4, "ab", "d4:infod6:lengthi1eee")
      + entry(0x42, "later", "kind of a later version") + entry(6, "stats", "[1,2]") + Data("D:\\Torrents".utf8)
    return [
      framed,
      Data([1, 1]) + FuzzBytes.chunk(Data("{\"format\":1,\"created\":0,\"system\":\"\(String(repeating: "x", count: 50))\",\"lock\":null}".utf8)) + Data([1]) + entry(2, "settings", "{}"),
      Data([2, 3]) + entry(0, "manifest", "{}") + entry(2, "transfer", resume) + entry(4, "\u{FFFF}", "") + Data("/Users/old".utf8),
      Data([0]) + Data("SWIRLBAK".utf8) + Data([0, 0, 0, 2]) + Data("{}".utf8) + Data([0x80, 0, 0, 0x20]) + Data(count: 32),
    ]
  }
}
