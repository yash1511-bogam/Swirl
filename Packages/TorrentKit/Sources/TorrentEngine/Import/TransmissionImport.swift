import Foundation

/// Transmission's list: torrent files in `torrents` and bencoded resume files in `resume`, both named after the info hash
/// since 4.0 (`<hash>.torrent`, `<hash>.resume`, and `<hash>.magnet` for a link without its files yet) and after the name
/// and part of the hash before (`<name>.<16 digits>.torrent`). Its progress is a bitfield of 16 KB blocks. Its keys were
/// written with hyphens and, in later versions, with underscores; both are read.
enum TransmissionImport {
  static func scan(_ picked: URL) throws -> ImportScan {
    let base = configFolder(picked)
    // A Mac's Transmission names them with capitals, which matters on drives that tell them apart.
    let torrentFolder = subfolder(of: base, "torrents", "Torrents")
    let resumeFolder = subfolder(of: base, "resume", "Resume")
    let torrents = ImportFiles.files(in: torrentFolder, ending: ["torrent", "magnet"])
    let resumes = ImportFiles.files(in: resumeFolder, ending: ["resume"])
    guard !torrents.isEmpty || !resumes.isEmpty else { throw ImportError.notFound(.transmission) }
    let partEnding = renamesPartialFiles(base) ? ".part" : nil
    var resumeByName: [String: URL] = [:]
    for url in resumes { resumeByName[url.deletingPathExtension().lastPathComponent.lowercased()] = url }
    var scan = ImportScan(client: .transmission, folder: base)
    var used = Set<URL>()
    var total = 0
    for url in torrents {
      let stem = url.deletingPathExtension().lastPathComponent.lowercased()
      do {
        let isLink = url.pathExtension.lowercased() == "magnet"
        let file = try ImportFiles.read(url, limit: isLink ? 64 << 10 : ImportFiles.maximumFile)
        total += file.count
        guard total <= ImportFiles.maximumTotal else { throw ImportError.tooLarge(url.lastPathComponent) }
        var metainfo: Metainfo?
        var link: MagnetLink?
        if isLink {
          guard let text = String(data: file, encoding: .utf8), let parsed = try? MagnetLink(text) else { throw ImportError.unreadable(url.lastPathComponent) }
          link = parsed
        } else {
          guard let parsed = try? Metainfo(data: file) else { throw ImportError.unreadable(url.lastPathComponent) }
          metainfo = parsed
        }
        let hashes = metainfo?.info.infoHashes ?? link!.infoHashes
        // 4.0 names both after the hash, earlier versions after the torrent file's own name.
        let resumeURL = resumeByName[stem] ?? hashes.v1.flatMap { resumeByName[$0.hexString] }
        var resume: BencodeValue?
        if let resumeURL {
          used.insert(resumeURL)
          resume = try? ImportFiles.bencode(try ImportFiles.read(resumeURL))
          if resume?.dictionary == nil {
            resume = nil
            scan.problems.append(ImportError.unreadable(resumeURL.lastPathComponent).localizedDescription)
          }
        }
        scan.transfers.append(transfer(metainfo: metainfo.map { _ in file }, info: metainfo?.info, link: link, resume: resume, partEnding: partEnding))
      } catch {
        scan.problems.append(error.localizedDescription)
      }
    }
    for url in resumes where !used.contains(url) {
      scan.problems.append(String(localized: "“\(url.deletingPathExtension().lastPathComponent)” has no torrent file, so it was left out."))
    }
    scan.transfers.sort { ($0.added ?? .distantPast) < ($1.added ?? .distantPast) }
    return scan
  }

  /// The folder that has `resume` and `torrents`, which can also be the one that was picked inside it.
  static func configFolder(_ picked: URL) -> URL {
    let name = picked.lastPathComponent.lowercased()
    return name == "resume" || name == "torrents" ? picked.deletingLastPathComponent() : picked
  }

  static func subfolder(of base: URL, _ name: String, _ capitalized: String) -> URL {
    let folder = base.appending(path: name, directoryHint: .isDirectory), other = base.appending(path: capitalized, directoryHint: .isDirectory)
    let files = FileManager.default
    return !files.fileExists(atPath: folder.path) && files.fileExists(atPath: other.path) ? other : folder
  }

  /// Whether Transmission adds ".part" to the names of files that aren't complete yet, as it does unless its settings say no.
  static func renamesPartialFiles(_ base: URL) -> Bool {
    guard let data = try? ImportFiles.read(base.appending(path: "settings.json"), limit: 1 << 20),
      let settings = try? JSONDecoder().decode(PartialFiles.self, from: data)
    else { return true }
    return settings.dashed ?? settings.underscored ?? true
  }

  /// The one setting of Transmission's `settings.json` that matters here, under its older and its newer name.
  private struct PartialFiles: Decodable {
    var dashed: Bool?
    var underscored: Bool?

    enum CodingKeys: String, CodingKey {
      case dashed = "rename-partial-files"
      case underscored = "rename_partial_files"
    }
  }

  static func transfer(metainfo: Data?, info: TorrentInfo?, link: MagnetLink?, resume: BencodeValue?, partEnding: String? = nil) -> ImportedTransfer {
    let id = info?.infoHashes.id ?? link!.infoHashes.id
    let r = resume ?? .dictionary([:])
    let destination = r.any("destination")?.anyText ?? ""
    let incomplete = r.any("incomplete-dir", "incomplete_dir")?.anyText
    var transfer = ImportedTransfer(id: id, name: info?.name ?? link?.displayName ?? id.rawValue, folder: destination)
    transfer.metainfo = metainfo
    transfer.magnet = info == nil ? link?.uri : nil
    if resume == nil { transfer.notes.append(String(localized: "Transmission had nothing more about it, so it comes as the torrent file has it.")) }

    if let info {
      transfer.size = info.totalSize
      transfer.isPrivate = info.isPrivate
      transfer.isMultiFile = info.isMultiFile
      transfer.partEnding = partEnding
      var fits = true
      if let files = r["files"]?.list, !files.isEmpty {
        if let layout = ImportLayout.layout(files.map { ImportFiles.parts($0.anyText ?? "") }, info: info) {
          transfer.folderName = layout.folderName
          transfer.renames = layout.renames
        } else {
          fits = false
          transfer.notes.append(String(localized: "Its files aren’t in a folder of their own, so it starts again in one."))
        }
      } else if let name = r["name"]?.anyText.flatMap(PathSanitizer.component), name != info.name {
        if info.isMultiFile { transfer.folderName = name } else { transfer.renames[0] = [name] }
      }
      if fits, let progress = r["progress"] { transfer.have = have(progress, info: info) }
      transfer.filePriorities = priorities(r, info: info)
      if transfer.filePriorities == nil, r["priority"] != nil || r["dnd"] != nil {
        transfer.notes.append(String(localized: "Its choice of files didn’t fit the torrent, so all of them are chosen."))
      }
    }

    let isComplete = transfer.have?.isComplete == true
    // Unfinished files can be in the folder for them, and move once they're finished.
    if !isComplete, let incomplete, !incomplete.isEmpty, contentExists(in: incomplete, transfer, info) || !destination.isEmpty && !contentExists(in: destination, transfer, info) {
      transfer.folder = incomplete
      if !destination.isEmpty { transfer.finishedFolder = destination }
    }
    if transfer.folder.isEmpty { transfer.folder = incomplete ?? "" }
    transfer.state = r["paused"]?.integer == 1 ? .paused : .active
    transfer.isSequential = r.any("sequential_download", "sequentialDownload", "sequential-download")?.integer == 1
    switch r.any("bandwidth-priority", "bandwidth_priority")?.integer {
    case let value? where value < 0: transfer.priority = .low
    case let value? where value > 0: transfer.priority = .high
    default: break
    }
    transfer.downloadLimit = speed(r.any("speed-limit-down", "speed_limit_down"))
    transfer.uploadLimit = speed(r.any("speed-limit-up", "speed_limit_up"))
    if let ratio = r.any("ratio-limit", "ratio_limit", "seed_ratio_limit", "seed-ratio-limit") {
      switch ratio.any("ratio-mode", "ratio_mode")?.integer {
      case 1:
        transfer.ratioLimit = ratio.any("ratio-limit", "ratio_limit", "seed_ratio_limit", "seed-ratio-limit")?.looseNumber
          .map { ImportedLimit.value(min(max($0, 0), 1_000_000)) } ?? .general
      case 2: transfer.ratioLimit = .unlimited
      default: transfer.ratioLimit = .general
      }
    }
    transfer.added = ImportFiles.date(r.any("added-date", "added_date")?.integer)
    if isComplete { transfer.completed = ImportFiles.date(r.any("done-date", "done_date")?.integer) }
    transfer.downloaded = ImportFiles.amount(r["downloaded"]?.integer)
    transfer.uploaded = ImportFiles.amount(r["uploaded"]?.integer)
    let seeding = Double(ImportFiles.amount(r.any("seeding-time-seconds", "seeding_time_seconds")?.integer))
    transfer.seedingSeconds = seeding
    transfer.activeSeconds = seeding + Double(ImportFiles.amount(r.any("downloading-time-seconds", "downloading_time_seconds")?.integer))
    transfer.labels = ImportFiles.labels((r["labels"]?.list ?? []).compactMap(\.anyText))
    return transfer
  }

  /// "all", "none", the blocks as bits, or the oldest way: a bitfield of blocks.
  static func have(_ progress: BencodeValue, info: TorrentInfo) -> Bitfield? {
    func words(_ value: BencodeValue?) -> String? { value?.data.flatMap { $0.count <= 4 ? String(data: $0, encoding: .utf8) : nil } }
    if let blocks = progress["blocks"] {
      switch words(blocks) {
      case "all": return Bitfield(count: info.pieceCount, allSet: true)
      case "none": return Bitfield(count: info.pieceCount)
      default: return blocks.data.flatMap { PieceBits.blocks($0, info: info) }
      }
    }
    if words(progress["have"]) == "all" { return Bitfield(count: info.pieceCount, allSet: true) }
    if let bits = progress["bitfield"]?.data { return PieceBits.blocks(bits, info: info) }
    return nil
  }

  /// One value for each file: -1 low, 0 normal, 1 high, and those that aren't wanted left out.
  static func priorities(_ resume: BencodeValue, info: TorrentInfo) -> [FilePriority]? {
    let levels = resume["priority"]?.list?.map { $0.integer ?? 0 }
    let unwanted = resume["dnd"]?.list?.map { ($0.integer ?? 0) != 0 }
    guard levels != nil || unwanted != nil else { return nil }
    let count = max(levels?.count ?? 0, unwanted?.count ?? 0)
    guard levels == nil || levels?.count == count, unwanted == nil || unwanted?.count == count else { return nil }
    let values = (0..<count).map { index -> FilePriority in
      if unwanted?[index] == true { return .skip }
      switch levels?[index] ?? 0 {
      case ..<0: return .low
      case 1...: return .high
      default: return .normal
      }
    }
    return ImportLayout.priorities(values, info: info)
  }

  /// Bytes per second, when the limit is on.
  static func speed(_ limit: BencodeValue?) -> Int? {
    guard let limit, limit.any("use-speed-limit", "use_speed_limit")?.integer == 1 else { return nil }
    if let bytes = limit.any("speed-Bps", "speed_Bps", "speed_bps")?.integer { return ImportFiles.speed(bytes) }
    return limit["speed"]?.integer.flatMap { ImportFiles.speed(max(0, min($0, 1 << 40)) * 1000) }
  }

  /// Whether the transfer's folder or file is in a folder, a file also under its unfinished name.
  static func contentExists(in folder: String, _ transfer: ImportedTransfer, _ info: TorrentInfo?) -> Bool {
    guard !folder.isEmpty, let info else { return false }
    let name = info.isMultiFile ? (transfer.folderName ?? info.name) : (transfer.renames[0]?.joined(separator: "/") ?? info.name)
    let path = URL(filePath: folder, directoryHint: .isDirectory).appending(path: name).path
    let files = FileManager.default
    return files.fileExists(atPath: path) || !info.isMultiFile && transfer.partEnding.map { files.fileExists(atPath: path + $0) } == true
  }
}
