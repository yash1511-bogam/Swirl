import Foundation

/// qBittorrent's list: a folder `BT_backup` with libtorrent's resume data for each transfer (`<hash>.fastresume`), its
/// torrent file beside it (`<hash>.torrent`, without trackers, which are in the resume data), and the order of the queue
/// (`queue`, one hash on each line). qBittorrent adds its own values to the resume data, named "qBt-…": the category, tags,
/// name, where finished files go, and the limits for seeding.
enum QBittorrentImport {
  static func scan(_ picked: URL) throws -> ImportScan {
    let folder = backupFolder(picked)
    let resumes = ImportFiles.files(in: folder, ending: ["fastresume"])
    guard !resumes.isEmpty else {
      let files = FileManager.default
      for candidate in [picked, folder.deletingLastPathComponent()] where files.fileExists(atPath: candidate.appending(path: "torrents.db").path) {
        throw ImportError.qBittorrentDatabase
      }
      throw ImportError.notFound(.qBittorrent)
    }
    var scan = ImportScan(client: .qBittorrent, folder: folder)
    let queue = readQueue(folder)
    var total = 0
    for url in resumes {
      let hash = url.deletingPathExtension().lastPathComponent.lowercased()
      do {
        var transfer = try read(url, hash: hash, folder: folder, total: &total)
        if let position = queue[hash] { transfer.queuePosition = position }
        scan.transfers.append(transfer)
      } catch {
        scan.problems.append(error.localizedDescription)
      }
    }
    scan.transfers = ordered(scan.transfers)
    return scan
  }

  /// BT_backup itself, or the folder that has it.
  static func backupFolder(_ picked: URL) -> URL {
    if picked.lastPathComponent.lowercased() == "bt_backup" { return picked }
    let inside = picked.appending(path: "BT_backup", directoryHint: .isDirectory)
    return FileManager.default.fileExists(atPath: inside.path) ? inside : picked
  }

  /// The queue's order, by hash.
  static func readQueue(_ folder: URL) -> [String: Int] {
    guard let data = try? ImportFiles.read(folder.appending(path: "queue"), limit: 16 << 20), let text = String(data: data, encoding: .utf8) else { return [:] }
    var order: [String: Int] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
      let hash = line.trimmingCharacters(in: .whitespaces).lowercased()
      if hash.count == 40, Data(hexString: hash) != nil, order[hash] == nil { order[hash] = order.count }
    }
    return order
  }

  /// Those with a place in the queue first, in its order, and the others in the order they were added.
  static func ordered(_ transfers: [ImportedTransfer]) -> [ImportedTransfer] {
    transfers.enumerated().sorted { a, b in
      switch (a.element.queuePosition, b.element.queuePosition) {
      case let (x?, y?): x != y ? x < y : a.offset < b.offset
      case (.some, nil): true
      case (nil, .some): false
      case (nil, nil): (a.element.added ?? .distantPast, a.offset) < (b.element.added ?? .distantPast, b.offset)
      }
    }.map(\.element)
  }

  static func read(_ url: URL, hash: String, folder: URL, total: inout Int) throws -> ImportedTransfer {
    let data = try ImportFiles.read(url)
    let decoded: (value: BencodeValue, raw: Data?)
    do {
      decoded = try Bencode.decode(data, capturingRawValueOf: "info", limits: Bencode.Limits(maxDepth: 32, maxElements: 4_000_000))
    } catch {
      throw ImportError.unreadable(url.lastPathComponent)
    }
    let resume = decoded.value
    guard resume.dictionary != nil else { throw ImportError.unreadable(url.lastPathComponent) }
    let v1 = resume["info-hash"]?.data.flatMap { $0.count == 20 && $0.contains { $0 != 0 } ? $0 : nil }
    let v2 = resume["info-hash2"]?.data.flatMap { $0.count == 32 && $0.contains { $0 != 0 } ? $0 : nil }
    let tiers = ImportFiles.trackers((resume["trackers"]?.list ?? []).map { ($0.list ?? []).compactMap(\.anyText) })

    // The torrent file beside it, or the info that older versions kept in the resume data.
    var metainfo: Data?
    var info: TorrentInfo?
    let torrentURL = folder.appending(path: "\(hash).torrent", directoryHint: .notDirectory)
    if FileManager.default.fileExists(atPath: torrentURL.path) {
      let file = try ImportFiles.read(torrentURL)
      total += file.count
      guard total <= ImportFiles.maximumTotal else { throw ImportError.tooLarge(torrentURL.lastPathComponent) }
      guard let parsed = try? Metainfo(data: file) else { throw ImportError.unreadable(torrentURL.lastPathComponent) }
      metainfo = file
      info = parsed.info
    } else if let raw = decoded.raw, let parsed = try? TorrentInfo.parse(rawInfo: raw) {
      info = parsed
      metainfo = Metainfo(info: parsed, trackerTiers: tiers).encoded()
    }
    if let info {
      // What the resume data says it's for has to be what the torrent file is.
      guard v1 == nil || v1 == info.infoHashes.v1, v2 == nil || v2 == info.infoHashes.v2 else {
        throw ImportError.unreadable(url.lastPathComponent)
      }
    }
    let id: TorrentID
    var magnet: String?
    if let info {
      id = info.infoHashes.id
    } else {
      guard v1 != nil || v2 != nil else { throw ImportError.unreadable(url.lastPathComponent) }
      let hashes = InfoHashes(v1: v1, v2: v2)
      id = hashes.id
      var link = try MagnetLink("magnet:?xt=urn:btih:\(String(repeating: "0", count: 40))")
      link.infoHashes = hashes
      link.displayName = resume["name"]?.anyText ?? resume["qBt-name"]?.anyText
      link.trackers = tiers.flatMap { $0 }
      magnet = link.uri
    }
    let savePath = resume["save_path"]?.anyText ?? resume["qBt-savePath"]?.anyText ?? ""
    guard !savePath.isEmpty else { throw ImportError.unreadable(url.lastPathComponent) }
    let name = info?.name ?? resume["name"]?.anyText ?? resume["qBt-name"]?.anyText ?? id.rawValue
    var transfer = ImportedTransfer(id: id, name: name, folder: savePath)
    transfer.metainfo = metainfo
    transfer.magnet = magnet
    transfer.trackers = tiers

    if let info {
      transfer.size = info.totalSize
      transfer.isPrivate = info.isPrivate
      transfer.isMultiFile = info.isMultiFile
      var fits = true
      if let mapped = resume["mapped_files"]?.list, !mapped.isEmpty {
        // qBittorrent can add ".!qB" to the names of files that aren't complete yet, and takes it off once they are.
        let named = ImportLayout.libtorrentPaths(mapped, info: info, ending: ".!qB")
        if let named, let layout = ImportLayout.layout(named.paths, info: info) {
          transfer.folderName = layout.folderName
          transfer.renames = layout.renames
          if named.hadEnding { transfer.partEnding = ".!qB" }
        } else {
          fits = false
          transfer.notes.append(String(localized: "Its files aren’t in a folder of their own, so it starts again in one."))
        }
      }
      if fits, let pieces = resume["pieces"]?.data {
        transfer.have = PieceBits.libtorrent(pieces, count: info.pieceCount, fileVersion: resume["file-version"]?.integer)
      }
      if let list = resume["file_priority"]?.list, !list.isEmpty {
        let values = list.map { ImportLayout.libtorrentPriority($0.integer ?? 4) }
        // libtorrent leaves out the files after the last one that was changed: they're normal.
        let padded = values.count < info.files.count && values.count != info.contentFiles.count
          ? values + Array(repeating: FilePriority.normal, count: info.files.count - values.count) : values
        transfer.filePriorities = ImportLayout.priorities(padded, info: info)
        if transfer.filePriorities == nil { transfer.notes.append(String(localized: "Its choice of files didn’t fit the torrent, so all of them are chosen.")) }
      }
    }

    let isPaused = resume["paused"]?.integer == 1, isManaged = resume["auto_managed"]?.integer == 1
    transfer.state = isPaused && !isManaged ? .paused : (!isPaused && !isManaged ? .forced : .active)
    transfer.isSequential = resume["sequential_download"]?.integer == 1
    transfer.downloadLimit = ImportFiles.speed(resume["download_rate_limit"]?.integer)
    transfer.uploadLimit = ImportFiles.speed(resume["upload_rate_limit"]?.integer)
    transfer.added = ImportFiles.date(resume["added_time"]?.integer)
    transfer.uploaded = ImportFiles.amount(resume["total_uploaded"]?.integer)
    transfer.downloaded = ImportFiles.amount(resume["total_downloaded"]?.integer)
    transfer.seedingSeconds = Double(ImportFiles.amount(resume["seeding_time"]?.integer))
    transfer.activeSeconds = Double(ImportFiles.amount(resume["active_time"]?.integer))
    let isComplete = transfer.have?.isComplete == true || resume["qBt-seedStatus"]?.integer == 1
    if isComplete { transfer.completed = ImportFiles.date(resume["completed_time"]?.integer) }
    transfer.category = resume["qBt-category"]?.anyText.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
    transfer.labels = ImportFiles.labels((resume["qBt-tags"]?.list ?? []).compactMap(\.anyText))
    if let position = resume["qBt-queuePosition"]?.integer, position >= 0 { transfer.queuePosition = Int(clamping: position) }

    // A number a thousand times the ratio, or the ratio as text in newer versions. -2 is the general limit, -1 none.
    if let ratio = resume["qBt-ratioLimit"] {
      let value = ratio.string.flatMap { Double($0) } ?? ratio.integer.map { Double($0) / 1000 }
      transfer.ratioLimit = limit(value)
    }
    if let minutes = resume["qBt-seedingTimeLimit"]?.integer { transfer.seedTimeLimit = limit(Double(minutes)) }

    // Where finished files go, when they download into another folder first.
    if !isComplete, let final = resume["qBt-savePath"]?.anyText, !final.isEmpty,
      FolderMap.components(final).map({ $0.lowercased() }) != FolderMap.components(savePath).map({ $0.lowercased() })
    {
      transfer.finishedFolder = final
    }
    return transfer
  }

  /// -2 means the general limit, -1 and other numbers below zero none, as qBittorrent writes them.
  static func limit(_ value: Double?) -> ImportedLimit {
    guard let value, value.isFinite else { return .general }
    if value <= -1.5 { return .general }
    if value < 0 { return .unlimited }
    return .value(min(value, 1_000_000))
  }
}
